// SPDX-License-Identifier: Apache-2.0

import AudioToolbox
import AVFoundation
import CoreAudio
import Foundation
import os.lock

/// 实时音频抖动缓冲（48 kHz 单声道 Float32，音频回调里零内存分配）
///
/// 录音豆的 BLE 实时流是一阵一阵到的（上游 issue #3 在固件 04.73 上测到约每 290 ms 一阵）。
/// 旧实现超过 250 ms 就一刀裁回 100 ms、缓冲一空就补 0：一边扔掉真声音，一边插静音，
/// 接缝处就是「噼啪」杂音（固件 04.92 上两次长时间收音实测都丢了约 11%）。现在：
/// - 容量 2 s，不按瞬时水位裁剪；
/// - 开头和每次欠载后先攒够「预缓冲目标」再播，每欠载一次目标加 100 ms（最多 800 ms）；
/// - 欠载和恢复处做 5 ms 淡出 / 淡入，不再从声音直接跳到 0；
/// - 一个 6 s 窗口里的最低水位都高于 350 ms（真积压，不是一阵刚到）才追赶：
///   优先整帧跳过安静的帧，接缝处交叉淡化，直到最低水位回到约 120 ms；欠载后 30 s 内不追赶；
/// - 放大后用软膝限幅（0.8 以上平滑压到 1 以内），不再硬削波。
final class AudioRingBuffer {
    /// 自上次 `clear()` 起的累计数（样本均为 48 kHz 单声道）
    struct Totals: Equatable {
        var frames = 0       // 收到的帧
        var pulled = 0       // 真正送出去的样本（不含补的静音）
        var silence = 0      // 推流进行中补的静音样本（预缓冲 + 欠载）
        var underruns = 0    // 播放中缓冲用光的次数
        var dropped = 0      // 追赶积压时跳过的样本
        var overflow = 0     // 超过容量被挤掉的样本
        var wouldClip = 0    // 放大后超过 1.0 的样本（旧实现会在这里硬削波）
        var seqGaps = 0      // 帧序号缺口（设备或蓝牙丢帧）
    }

    /// 一段时间里的极值
    struct Extremes: Equatable {
        var minLevel = Int.max           // 播放中的最低水位（样本）
        var maxLevel = 0                 // 最高水位（样本）
        var maxArrivalGapNs: UInt64 = 0  // 相邻两帧到达的最大间隔
    }

    struct Snapshot {
        var totals: Totals
        var window: Extremes   // 上次 snapshot(resetWindow: true) 以来
        var session: Extremes  // 上次 clear() 以来
        var buffered: Int
        var primeTarget: Int
    }

    static let samplesPerMs = 48
    static let fadeLength = 240  // 5 ms
    static let knee: Float = 0.8

    private var lock = os_unfair_lock()
    private let clock: () -> UInt64
    private let capacity: Int
    private var storage: [Float]
    private var readIndex = 0
    private var writeIndex = 0
    private var count = 0

    // 播放状态
    private var playing = false
    private var draining = false
    private var fadeInDone = Int.max
    private let primeInitial: Int
    private let primeStep: Int
    private let primeMax: Int
    private var primeTarget: Int

    // 追赶积压
    private let windowNs: UInt64
    private let holdoffNs: UInt64
    private let forceDropNs: UInt64
    private let excessThreshold: Int
    private let cushion: Int
    private var windowStart: UInt64 = 0
    private var windowMin = Int.max
    private var lastUnderrunNs: UInt64 = 0
    private var pendingDrop = 0
    private var pendingSince: UInt64 = 0
    private var joinFade = false
    private var rmsAverage: Float = -1

    // 统计
    private var totals = Totals()
    private var windowExtremes = Extremes()
    private var sessionExtremes = Extremes()
    private var lastPushNs: UInt64 = 0
    private var lastSequence: UInt32?

    init(capacityMs: Int = 2_000,
         primeMs: Int = 200, primeStepMs: Int = 100, primeMaxMs: Int = 800,
         catchUpWindowMs: Int = 6_000, catchUpHoldoffMs: Int = 30_000,
         excessMs: Int = 350, cushionMs: Int = 120, forceDropMs: Int = 2_000,
         clock: @escaping () -> UInt64 = { DispatchTime.now().uptimeNanoseconds }) {
        let ms = Self.samplesPerMs
        capacity = capacityMs * ms
        storage = [Float](repeating: 0, count: capacity)
        primeInitial = primeMs * ms
        primeStep = primeStepMs * ms
        primeMax = primeMaxMs * ms
        primeTarget = primeInitial
        windowNs = UInt64(catchUpWindowMs) * 1_000_000
        holdoffNs = UInt64(catchUpHoldoffMs) * 1_000_000
        forceDropNs = UInt64(forceDropMs) * 1_000_000
        excessThreshold = excessMs * ms
        cushion = cushionMs * ms
        self.clock = clock
    }

    func clear() {
        os_unfair_lock_lock(&lock)
        readIndex = 0
        writeIndex = 0
        count = 0
        playing = false
        draining = false
        fadeInDone = Int.max
        primeTarget = primeInitial
        windowStart = 0
        windowMin = Int.max
        lastUnderrunNs = 0
        pendingDrop = 0
        pendingSince = 0
        joinFade = false
        rmsAverage = -1
        totals = Totals()
        windowExtremes = Extremes()
        sessionExtremes = Extremes()
        lastPushNs = 0
        lastSequence = nil
        os_unfair_lock_unlock(&lock)
    }

    /// 推流结束：不再等预缓冲，把剩下的声音放完
    func drain() {
        os_unfair_lock_lock(&lock)
        draining = true
        os_unfair_lock_unlock(&lock)
    }

    var bufferedMs: Double {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        return Double(count) / Double(Self.samplesPerMs)
    }

    func snapshot(resetWindow: Bool = false) -> Snapshot {
        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }
        let snap = Snapshot(totals: totals, window: windowExtremes, session: sessionExtremes,
                            buffered: count, primeTarget: primeTarget)
        if resetWindow { windowExtremes = Extremes() }
        return snap
    }

    /// 0.8 以内原样输出；以上用 tanh 平滑压到 1 以内（在拐点处连续且斜率连续）
    @inline(__always)
    static func softClip(_ x: Float) -> Float {
        let a = abs(x)
        guard a > knee else { return x }
        let y = knee + (1 - knee) * tanh((a - knee) / (1 - knee))
        return x < 0 ? -y : y
    }

    @inline(__always)
    private static func shape(_ raw: Float, gain: Float) -> Float {
        softClip(raw.isFinite ? raw * gain : 0)
    }

    /// BLE 队列上调用：送入一帧解码后的样本，返回放大前的峰值
    @discardableResult
    func push(_ samples: UnsafeBufferPointer<Float>, gain: Float = 2.0, sequence: UInt32? = nil) -> Float {
        let n = samples.count
        guard n > 0 else { return 0 }
        var rawPeak: Float = 0
        var sumSquares: Float = 0
        for s in samples where s.isFinite {
            rawPeak = max(rawPeak, abs(s))
            sumSquares += s * s
        }
        let rms = (sumSquares / Float(n)).squareRoot()
        let now = clock()

        os_unfair_lock_lock(&lock)
        defer { os_unfair_lock_unlock(&lock) }

        totals.frames += 1
        if lastPushNs != 0, now > lastPushNs {
            let gap = now - lastPushNs
            windowExtremes.maxArrivalGapNs = max(windowExtremes.maxArrivalGapNs, gap)
            sessionExtremes.maxArrivalGapNs = max(sessionExtremes.maxArrivalGapNs, gap)
        }
        lastPushNs = now
        if let sequence {
            // 上游已去掉重复和轻微乱序；序号回退说明是新分段，不算缺口
            if let last = lastSequence, sequence > last { totals.seqGaps += Int(sequence - last - 1) }
            lastSequence = sequence
        }

        evaluateCatchUp(now: now)
        rmsAverage = rmsAverage < 0 ? rms : rmsAverage + 0.02 * (rms - rmsAverage)

        // 追赶积压：整帧跳过（优先挑安静的帧），下一帧开头和缓冲尾部交叉淡化
        if pendingDrop > 0 {
            if pendingDrop < n + Self.fadeLength || count < cushion + n + Self.fadeLength {
                pendingDrop = 0
            } else if rms <= rmsAverage * 0.6 || now &- pendingSince >= forceDropNs {
                pendingDrop -= n + Self.fadeLength
                totals.dropped += n
                joinFade = true
                return rawPeak
            }
        }

        var start = 0
        if joinFade {
            joinFade = false
            let f = min(Self.fadeLength, n, count)  // 尾部这 f 个样本还没被播放
            for k in 0..<f {
                var idx = writeIndex - f + k
                if idx < 0 { idx += capacity }
                let w = Float(k + 1) / Float(f + 1)
                storage[idx] = storage[idx] * (1 - w) + Self.shape(samples[k], gain: gain) * w
            }
            start = f
            totals.dropped += f
        }
        for i in start..<n {
            let boosted = samples[i].isFinite ? samples[i] * gain : 0
            if abs(boosted) > 1 { totals.wouldClip += 1 }
            if count == capacity {
                readIndex += 1
                if readIndex == capacity { readIndex = 0 }
                count -= 1
                totals.overflow += 1
            }
            storage[writeIndex] = Self.softClip(boosted)
            writeIndex += 1
            if writeIndex == capacity { writeIndex = 0 }
            count += 1
        }
        windowExtremes.maxLevel = max(windowExtremes.maxLevel, count)
        sessionExtremes.maxLevel = max(sessionExtremes.maxLevel, count)
        return rawPeak
    }

    /// 已持锁。窗口到期时：最低水位一直很高才安排追赶（追到约 `cushion`）
    private func evaluateCatchUp(now: UInt64) {
        if windowStart == 0 {
            windowStart = now
            return
        }
        guard now >= windowStart, now - windowStart >= windowNs else { return }
        let recentUnderrun = lastUnderrunNs != 0 && now &- lastUnderrunNs < holdoffNs
        if playing, !recentUnderrun, windowMin != Int.max, windowMin > excessThreshold, pendingDrop == 0 {
            pendingDrop = windowMin - cushion
            pendingSince = now
        }
        windowMin = Int.max
        windowStart = now
    }

    /// 音频回调里调用：取出单声道样本，镜像写入所有输出声道（零内存分配）
    func pop(into audioBufferList: UnsafeMutablePointer<AudioBufferList>, frameCount: Int) {
        let abl = UnsafeMutableAudioBufferListPointer(audioBufferList)
        guard !abl.isEmpty, let out = abl[0].mData?.assumingMemoryBound(to: Float.self) else { return }
        let now = clock()
        var produced = 0

        os_unfair_lock_lock(&lock)
        if !playing, count > 0, count >= primeTarget || draining {
            playing = true
            fadeInDone = 0
        }
        if playing {
            let available = min(frameCount, count)
            let underrun = available < frameCount
            let fadeOutLength = underrun ? min(available, Self.fadeLength) : 0
            let fadeOutStart = available - fadeOutLength
            for i in 0..<available {
                var s = storage[readIndex]
                readIndex += 1
                if readIndex == capacity { readIndex = 0 }
                if fadeInDone < Self.fadeLength {
                    fadeInDone += 1
                    s *= Float(fadeInDone) / Float(Self.fadeLength + 1)
                }
                if i >= fadeOutStart {
                    s *= Float(available - i) / Float(fadeOutLength + 1)
                }
                out[i] = s
            }
            count -= available
            produced = available
            totals.pulled += available
            if underrun {
                playing = false
                if !draining {
                    totals.underruns += 1
                    primeTarget = min(primeTarget + primeStep, primeMax)
                    lastUnderrunNs = now
                }
                windowMin = Int.max
                windowStart = now
            } else {
                windowMin = min(windowMin, count)
                windowExtremes.minLevel = min(windowExtremes.minLevel, count)
                sessionExtremes.minLevel = min(sessionExtremes.minLevel, count)
            }
        }
        if produced < frameCount, !draining, lastPushNs != 0, now >= lastPushNs, now - lastPushNs < 1_000_000_000 {
            totals.silence += frameCount - produced
        }
        os_unfair_lock_unlock(&lock)

        if produced < frameCount {
            for i in produced..<frameCount { out[i] = 0 }
        }
        // 把左声道复制到其余声道，确保 BlackHole 2ch 双声道一致
        for ch in 1..<abl.count {
            if let chData = abl[ch].mData?.assumingMemoryBound(to: Float.self) {
                memcpy(chData, out, frameCount * MemoryLayout<Float>.size)
            }
        }
    }
}

extension AudioRingBuffer.Snapshot {
    /// 一行中文统计：`previous` 是上一份累计数（相减得到这段时间的数），`extremes` 选窗口或整场
    func summary(since previous: AudioRingBuffer.Totals = .init(), extremes: AudioRingBuffer.Extremes) -> String {
        let ms = Double(AudioRingBuffer.samplesPerMs)
        let minText = extremes.minLevel == Int.max ? "—" : String(format: "%.0fms", Double(extremes.minLevel) / ms)
        return String(
            format: "收到 %ld 帧（序号缺口 %ld），缓冲 当前 %.0fms / 最低 %@ / 最高 %.0fms，欠载 %ld 次，补静音 %.0fms，追赶跳过 %.0fms，溢出 %.0fms，最大到达间隔 %.0fms，原会削波 %ld 样本，预缓冲目标 %.0fms",
            totals.frames - previous.frames, totals.seqGaps - previous.seqGaps,
            Double(buffered) / ms, minText, Double(extremes.maxLevel) / ms,
            totals.underruns - previous.underruns, Double(totals.silence - previous.silence) / ms,
            Double(totals.dropped - previous.dropped) / ms, Double(totals.overflow - previous.overflow) / ms,
            Double(extremes.maxArrivalGapNs) / 1_000_000, totals.wouldClip - previous.wouldClip,
            Double(primeTarget) / ms
        )
    }
}

/// 直接使用 CoreAudio HALOutput AudioUnit（而非 AVAudioEngine / DefaultOutput）
/// 将音频硬绑定到 BlackHole 2ch：系统切换默认扬声器、插拔显示器或耳机时，
/// 物理上绝不可能误切到 MacBook 扬声器导致外放啸叫回环。
final class AudioBridge {
    let targetName: String
    private let ring = AudioRingBuffer()
    private var audioUnit: AudioComponentInstance?
    private var currentDeviceID: AudioDeviceID?
    private(set) var deviceName: String?
    private var runningFlag = false

    var isRunning: Bool {
        guard runningFlag, let au = audioUnit else { return false }
        var isRun: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let err = AudioUnitGetProperty(
            au,
            kAudioOutputUnitProperty_IsRunning,
            kAudioUnitScope_Global,
            0,
            &isRun,
            &size
        )
        return err == noErr && isRun != 0 && isPinnedToTargetDevice()
    }

    init(targetName: String = "BlackHole 2ch") {
        self.targetName = targetName
    }

    deinit {
        stop()
    }

    static func findOutputDevice(named target: String) -> (id: AudioDeviceID, name: String)? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr,
              size > 0 else { return nil }

        let count = Int(size) / MemoryLayout<AudioDeviceID>.size
        var ids = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids) == noErr else {
            return nil
        }

        for id in ids {
            guard let name = devicePropertyName(id),
                  name.localizedCaseInsensitiveContains(target),
                  hasOutputChannels(id) else { continue }
            return (id, name)
        }
        return nil
    }

    private static func devicePropertyName(_ id: AudioDeviceID) -> String? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioObjectPropertyName,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var name: CFString = "" as CFString
        var size = UInt32(MemoryLayout<CFString>.size)
        let status = withUnsafeMutablePointer(to: &name) { ptr in
            AudioObjectGetPropertyData(id, &addr, 0, nil, &size, ptr)
        }
        return status == noErr ? (name as String) : nil
    }

    private static func hasOutputChannels(_ id: AudioDeviceID) -> Bool {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr, size > 0 else { return false }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, raw) == noErr else { return false }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) } > 0
    }

    /// 校验当前 AudioUnit 绑定的输出设备依然是目标虚拟声卡（绝对不是物理扬声器）
    private func isPinnedToTargetDevice() -> Bool {
        guard let au = audioUnit else { return false }
        var actualID: AudioDeviceID = 0
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let err = AudioUnitGetProperty(
            au,
            kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global,
            0,
            &actualID,
            &size
        )
        guard err == noErr,
              let name = Self.devicePropertyName(actualID),
              name.localizedCaseInsensitiveContains(targetName) else {
            return false
        }
        return true
    }

    /// 确保 BlackHole 2ch 输出端没有被静音或压低（仅操作 BlackHole，不碰任何物理扬声器）
    func ensureDeviceUnmutedAndFullVolume() {
        guard let devID = currentDeviceID,
              let name = Self.devicePropertyName(devID),
              name.localizedCaseInsensitiveContains(targetName) else { return }

        var mute: UInt32 = 0
        var mAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        _ = AudioObjectSetPropertyData(devID, &mAddr, 0, nil, UInt32(MemoryLayout<UInt32>.size), &mute)

        var vol: Float32 = 1.0
        var vAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyVolumeScalar,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        _ = AudioObjectSetPropertyData(devID, &vAddr, 0, nil, UInt32(MemoryLayout<Float32>.size), &vol)
    }

    func ensureRunning() throws {
        if isRunning {
            ensureDeviceUnmutedAndFullVolume()
            return
        }
        Log.write("检测到 HAL 音频桥接未运行或设备偏移，正在重新绑定 → \(targetName)")
        try rebuildAndStart()
    }

    func start() throws {
        try rebuildAndStart()
    }

    private func rebuildAndStart() throws {
        stopInternal(logStop: false)

        guard let found = Self.findOutputDevice(named: targetName) else {
            throw NSError(domain: "BeanMic.AudioBridge", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "未找到虚拟声卡 \(targetName)"])
        }

        var desc = AudioComponentDescription(
            componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )
        guard let comp = AudioComponentFindNext(nil, &desc) else {
            throw NSError(domain: "BeanMic.AudioBridge", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "系统未找到 HALOutput AudioComponent"])
        }

        var auOpt: AudioComponentInstance?
        var err = AudioComponentInstanceNew(comp, &auOpt)
        guard err == noErr, let au = auOpt else {
            throw NSError(domain: "BeanMic.AudioBridge", code: Int(err),
                          userInfo: [NSLocalizedDescriptionKey: "创建 HALOutput 失败 (OSStatus \(err))"])
        }

        func fail(_ step: String, _ status: OSStatus) -> NSError {
            AudioComponentInstanceDispose(au)
            return NSError(domain: "BeanMic.AudioBridge", code: Int(status),
                           userInfo: [NSLocalizedDescriptionKey: "\(step) 失败 (OSStatus \(status))"])
        }

        // 只开启输出（bus 0），关闭输入（bus 1）
        var enableOut: UInt32 = 1
        err = AudioUnitSetProperty(au, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0,
                                   &enableOut, UInt32(MemoryLayout<UInt32>.size))
        guard err == noErr else { throw fail("EnableIO(output)", err) }

        var enableIn: UInt32 = 0
        err = AudioUnitSetProperty(au, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1,
                                   &enableIn, UInt32(MemoryLayout<UInt32>.size))
        guard err == noErr else { throw fail("EnableIO(input)", err) }

        // 硬绑定到 BlackHole 2ch（HALOutput 绝不会跟随系统默认输出切到扬声器）
        var devID = found.id
        err = AudioUnitSetProperty(au, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                   &devID, UInt32(MemoryLayout<AudioDeviceID>.size))
        guard err == noErr else { throw fail("绑定 \(found.name)", err) }

        // 二次校验：确认实际绑定的就是 BlackHole 2ch
        var verifyID: AudioDeviceID = 0
        var verifySize = UInt32(MemoryLayout<AudioDeviceID>.size)
        err = AudioUnitGetProperty(au, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                   &verifyID, &verifySize)
        guard err == noErr,
              let verifyName = Self.devicePropertyName(verifyID),
              verifyName.localizedCaseInsensitiveContains(targetName) else {
            throw fail("校验目标设备为 \(targetName)", err)
        }

        // 输入给 HALOutput 的渲染格式：48kHz 2ch Float32 非交错
        var asbd = AudioStreamBasicDescription(
            mSampleRate: 48_000,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        err = AudioUnitSetProperty(au, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0,
                                   &asbd, UInt32(MemoryLayout<AudioStreamBasicDescription>.size))
        guard err == noErr else { throw fail("设置 48kHz 音频格式", err) }

        // 注册零分配实时渲染回调
        let ringPtr = Unmanaged.passUnretained(ring).toOpaque()
        var cb = AURenderCallbackStruct(
            inputProc: { inRefCon, _, _, _, inNumberFrames, ioData -> OSStatus in
                guard let ioData else { return noErr }
                let ringBuf = Unmanaged<AudioRingBuffer>.fromOpaque(inRefCon).takeUnretainedValue()
                ringBuf.pop(into: ioData, frameCount: Int(inNumberFrames))
                return noErr
            },
            inputProcRefCon: ringPtr
        )
        err = AudioUnitSetProperty(au, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0,
                                   &cb, UInt32(MemoryLayout<AURenderCallbackStruct>.size))
        guard err == noErr else { throw fail("设置音频渲染回调", err) }

        err = AudioUnitInitialize(au)
        guard err == noErr else { throw fail("初始化 HALOutput", err) }

        err = AudioOutputUnitStart(au)
        guard err == noErr else {
            AudioUnitUninitialize(au)
            throw fail("启动 HALOutput", err)
        }

        audioUnit = au
        currentDeviceID = verifyID
        deviceName = verifyName
        runningFlag = true
        ensureDeviceUnmutedAndFullVolume()

        Log.write("HAL 音频桥接已硬绑定 → \(verifyName) (deviceID=\(verifyID), isRunning=\(isRunning))")
    }

    func stop() {
        stopInternal(logStop: true)
    }

    private func stopInternal(logStop: Bool) {
        if let au = audioUnit {
            AudioOutputUnitStop(au)
            AudioUnitUninitialize(au)
            AudioComponentInstanceDispose(au)
            audioUnit = nil
        }
        runningFlag = false
        ring.clear()
        if logStop {
            Log.write("HAL 音频桥接已停止")
        }
    }

    func clearBuffer() {
        ring.clear()
    }

    /// 推流结束：剩下的声音不等预缓冲，直接放完
    func drain() {
        ring.drain()
    }

    var bufferedMs: Double {
        ring.bufferedMs
    }

    func audioStats(resetWindow: Bool = false) -> AudioRingBuffer.Snapshot {
        ring.snapshot(resetWindow: resetWindow)
    }

    @discardableResult
    func feed(_ pcm: AVAudioPCMBuffer, gain: Float = 2.0, sequence: UInt32? = nil) -> Float {
        guard let ch = pcm.floatChannelData?[0] else { return 0 }
        let frames = Int(pcm.frameLength)
        guard frames > 0 else { return 0 }
        return ring.push(UnsafeBufferPointer(start: ch, count: frames), gain: gain, sequence: sequence)
    }
}
