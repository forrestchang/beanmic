// SPDX-License-Identifier: Apache-2.0

import AudioToolbox
import AVFoundation
import CoreAudio
import Foundation
import OpenBeanKit
import os.lock

/// 每次拉流从首个序号开始计数。推算范围仅限相邻回调之间，不推测断线期间的帧数。
struct AudioStreamStats {
    fileprivate(set) var pulled = 0
    fileprivate(set) var trimmed = 0
    fileprivate(set) var shortened = 0
    fileprivate(set) var buffered = 0
    fileprivate(set) var missingFrames = 0
    fileprivate(set) var decodeFailures = 0
    private var lastSequence: UInt32?

    var bufferedMs: Double { Double(buffered) / 48 }

    fileprivate mutating func observe(_ sequence: UInt32) {
        // 上游已过滤重复和轻微乱序。序号回退表示新分段或计数器回绕。
        if let lastSequence, sequence > lastSequence {
            missingFrames += Int(sequence - lastSequence - 1)
        }
        lastSequence = sequence
    }

    func summary(since previous: Self = .init()) -> String {
        let gaps = missingFrames - previous.missingFrames
        let failures = decodeFailures - previous.decodeFailures
        let dropped = trimmed - previous.trimmed
        let lost = (gaps + failures) * Int(OggOpus.samplesPerFrame) + dropped
        let compressed = shortened - previous.shortened
        // 按变速前的音频时长计算，包含前一窗口留在队列里的音频。
        let total = pulled - previous.pulled + compressed + lost + buffered
        guard total > 0 else { return "无可统计的音频帧" }
        let percent = 100 * Double(lost) / Double(total)
        return String(format: "序号缺帧=%ld，解码失败=%ld，缓冲丢弃=%.1fms，变速缩短=%.1fms，待播放=%.1fms，估算损失=%.1fms（%.3f%%）",
                      gaps, failures, Double(dropped) / 48, Double(compressed) / 48, bufferedMs, Double(lost) / 48, percent)
    }
}

/// 48 kHz 单声道，随到随播。只在积压时缩短后续帧，避免持续增加听写延迟。
final class AudioRingBuffer {
    private var lock = os_unfair_lock()
    private static let catchUpThreshold = 48 * 400
    private static let capacity = 48 * 960
    private var storage = [Float](repeating: 0, count: capacity)
    private var readIndex = 0
    private var writeIndex = 0
    private var count = 0
    private var stats = AudioStreamStats()
    private static let maxGain: Float = 2
    private static let releaseStep = maxGain / (48 * 250)
    private var gain = maxGain

    func clear(preservingStats: Bool = false) {
        os_unfair_lock_lock(&lock)
        if preservingStats {
            stats.trimmed += count
        } else {
            stats = AudioStreamStats()
        }
        readIndex = 0
        writeIndex = 0
        count = 0
        gain = Self.maxGain
        os_unfair_lock_unlock(&lock)
    }

    func snapshot() -> AudioStreamStats {
        os_unfair_lock_lock(&lock)
        var result = stats
        result.buffered = count
        os_unfair_lock_unlock(&lock)
        return result
    }

    func noteDecodeFailure(sequence: UInt32) {
        os_unfair_lock_lock(&lock)
        stats.observe(sequence)
        stats.decodeFailures += 1
        os_unfair_lock_unlock(&lock)
    }

    // 20 ms 帧的首尾各保留至少 1 ms。找两段波形最接近的 8 ms 音频，交叉淡化拼接。
    // 只在 BLE 队列上搜索，不持有音频回调的锁。
    private static let overlap = 48 * 8
    private static func bestOverlapShift(_ samples: UnsafeBufferPointer<Float>, excess: Int) -> Int {
        // 超出阈值的部分分摊到后续 60 帧，最少缩短量从 2.5 ms 增至一帧的 1/3。
        let minimum = min(320, 120 + excess / 60)
        var best = minimum
        var bestError = Float.infinity
        for shift in minimum...480 {
            var error: Float = 0
            for i in stride(from: 48, to: 48 + overlap, by: 4) {
                let difference = samples[i] - samples[i + shift]
                error += difference * difference
                if error >= bestError { break }
            }
            if error < bestError {
                best = shift
                bestError = error
                if error == 0 { break }
            }
        }
        return best
    }

    func push(_ samples: UnsafeBufferPointer<Float>, sequence: UInt32? = nil) -> Float {
        // 在 BLE 队列上先看完整帧的峰值，整帧降增益，避免逐样本硬削波。
        var rawPeak: Float = 0
        for sample in samples where sample.isFinite {
            rawPeak = max(rawPeak, abs(sample))
        }
        let ceiling = rawPeak > 0 ? min(Self.maxGain, 0.95 / rawPeak) : Self.maxGain
        os_unfair_lock_lock(&lock)
        var shift = 0
        if count > Self.catchUpThreshold && samples.count == 960 {
            let excess = count - Self.catchUpThreshold
            os_unfair_lock_unlock(&lock)
            shift = Self.bestOverlapShift(samples, excess: excess)
            os_unfair_lock_lock(&lock)
            stats.shortened += shift
        }
        if let sequence { stats.observe(sequence) }
        for i in 0..<(samples.count - shift) {
            var s = samples[i]
            if shift > 0 && i >= 48 {
                let later = samples[i + shift]
                let mix = Float(i - 48) / Float(Self.overlap)
                s = mix < 1 ? s + (later - s) * mix : later
            }
            if count == Self.capacity {
                // 只淘汰溢出的旧样本，保留其余语音。
                readIndex = (readIndex + 1) % Self.capacity
                count -= 1
                stats.trimmed += 1
            }
            // 峰值过后用最多 250 ms 平滑恢复，避免音量逐帧跳变。
            gain = min(ceiling, gain + Self.releaseStep)
            storage[writeIndex] = s.isFinite ? s * gain : 0
            writeIndex = (writeIndex + 1) % Self.capacity
            count += 1
        }
        os_unfair_lock_unlock(&lock)
        return rawPeak
    }

    /// 弹出单声道样本并镜像写入立体声所有输出声道（零内存分配）
    func pop(into audioBufferList: UnsafeMutablePointer<AudioBufferList>, frameCount: Int) {
        let abl = UnsafeMutableAudioBufferListPointer(audioBufferList)
        guard !abl.isEmpty else { return }

        os_unfair_lock_lock(&lock)
        let available = min(frameCount, count)
        if let firstData = abl[0].mData?.assumingMemoryBound(to: Float.self) {
            for i in 0..<available {
                firstData[i] = storage[readIndex]
                readIndex = (readIndex + 1) % Self.capacity
            }
            count -= available
            stats.pulled += available
            os_unfair_lock_unlock(&lock)

            if available < frameCount {
                for i in available..<frameCount {
                    firstData[i] = 0
                }
            }
            // 将左声道复制到右声道（以及其余声道），确保 BlackHole 2ch 双声道一致
            for ch in 1..<abl.count {
                if let chData = abl[ch].mData?.assumingMemoryBound(to: Float.self) {
                    memcpy(chData, firstData, frameCount * MemoryLayout<Float>.size)
                }
            }
        } else {
            os_unfair_lock_unlock(&lock)
        }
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
        stopInternal(rebuilding: true)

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
        stopInternal(rebuilding: false)
    }

    private func stopInternal(rebuilding: Bool) {
        if let au = audioUnit {
            AudioOutputUnitStop(au)
            AudioUnitUninitialize(au)
            AudioComponentInstanceDispose(au)
            audioUnit = nil
        }
        runningFlag = false
        ring.clear(preservingStats: rebuilding)
        if !rebuilding {
            Log.write("HAL 音频桥接已停止")
        }
    }

    func clearBuffer() {
        ring.clear()
    }

    func snapshot() -> AudioStreamStats {
        ring.snapshot()
    }

    func feed(_ pcm: AVAudioPCMBuffer?, sequence: UInt32) -> Float? {
        guard let pcm, pcm.frameLength > 0, let ch = pcm.floatChannelData?[0] else {
            ring.noteDecodeFailure(sequence: sequence)
            return nil
        }
        return ring.push(UnsafeBufferPointer(start: ch, count: Int(pcm.frameLength)), sequence: sequence)
    }
}
