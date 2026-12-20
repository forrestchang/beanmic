// SPDX-License-Identifier: Apache-2.0

import AVFoundation
import CoreAudio
import Foundation
import os.lock

/// 线程安全低延迟环形缓冲区（音频回调零内存分配）
/// 常驻收音模式下，设备重连或 BLE 突发包可能一次性送来多帧历史音频；
/// 通过设置紧致的高水位上限（120ms），一旦积压超过阈值立刻丢弃最旧样本回落到 60ms，
/// 彻底避免缓冲区长期滞后 1~2 秒导致语音输入「吞掉最后一句」。
final class AudioRingBuffer {
    private var lock = os_unfair_lock()
    private var storage: [Float]
    private var readIndex = 0
    private var writeIndex = 0
    private var count = 0
    private let capacity: Int
    private let highWaterMark: Int
    private let trimTarget: Int
    private var pulledNonZeroSamples: Int = 0
    private var trimmedSamplesTotal: Int = 0

    /// 48kHz 单声道：capacity=300ms (14400)，超过 250ms (12000) 自动裁回 100ms (4800)
    /// 既给 BLE 抖动留足缓冲（不卡顿丢字），又防止重连突发包或长时间时钟漂移把延迟堆到 1~2 秒。
    init(capacity: Int = 14_400, highWaterMark: Int = 12_000, trimTarget: Int = 4_800) {
        self.capacity = capacity
        self.highWaterMark = min(highWaterMark, capacity)
        self.trimTarget = min(trimTarget, self.highWaterMark)
        self.storage = [Float](repeating: 0, count: capacity)
    }

    func clear() {
        os_unfair_lock_lock(&lock)
        readIndex = 0
        writeIndex = 0
        count = 0
        pulledNonZeroSamples = 0
        trimmedSamplesTotal = 0
        os_unfair_lock_unlock(&lock)
    }

    func consumeStats() -> (pulled: Int, trimmed: Int, bufferedMs: Double) {
        os_unfair_lock_lock(&lock)
        let pulled = pulledNonZeroSamples
        let trimmed = trimmedSamplesTotal
        let ms = Double(count) / 48.0
        pulledNonZeroSamples = 0
        trimmedSamplesTotal = 0
        os_unfair_lock_unlock(&lock)
        return (pulled, trimmed, ms)
    }

    func push(_ samples: UnsafeBufferPointer<Float>, gain: Float = 2.0) -> Float {
        var rawPeak: Float = 0
        os_unfair_lock_lock(&lock)
        for s in samples {
            let a = abs(s)
            if a > rawPeak { rawPeak = a }
            if count == capacity {
                readIndex = (readIndex + 1) % capacity
                count -= 1
                trimmedSamplesTotal += 1
            }
            let boosted = max(-1.0, min(1.0, s * gain))
            storage[writeIndex] = boosted
            writeIndex = (writeIndex + 1) % capacity
            count += 1
        }
        // 超过高水位（120ms）立刻跳到最新前沿（保留 60ms 抗抖动），防止突发包/时钟漂移导致持续滞后
        if count > highWaterMark {
            let drop = count - trimTarget
            readIndex = (readIndex + drop) % capacity
            count = trimTarget
            trimmedSamplesTotal += drop
        }
        os_unfair_lock_unlock(&lock)
        return rawPeak
    }

    func pop(into dest: UnsafeMutablePointer<Float>, frameCount: Int) {
        os_unfair_lock_lock(&lock)
        let available = min(frameCount, count)
        for i in 0..<available {
            dest[i] = storage[readIndex]
            readIndex = (readIndex + 1) % capacity
        }
        count -= available
        pulledNonZeroSamples += available
        os_unfair_lock_unlock(&lock)
        if available < frameCount {
            for i in available..<frameCount {
                dest[i] = 0
            }
        }
    }
}

/// 将录音豆解码后的 48kHz 单声道 Float32 PCM 实时路由到 BlackHole 2ch 输出端，
/// 自动监听系统音频路由变化（AVAudioEngineConfigurationChange）并重建引擎，确保永不静默断流。
final class AudioBridge {
    let targetName: String
    private var engine = AVAudioEngine()
    private let ring = AudioRingBuffer()
    private var sourceNode: AVAudioSourceNode?
    private var configObserver: NSObjectProtocol?
    private var currentDeviceID: AudioDeviceID?
    private var ignoreConfigChangeUntil: Date = .distantPast
    private var pendingRecoverWork: DispatchWorkItem?
    private(set) var deviceName: String?

    var isRunning: Bool {
        engine.isRunning
    }

    init(targetName: String = "BlackHole 2ch") {
        self.targetName = targetName
    }

    deinit {
        if let obs = configObserver {
            NotificationCenter.default.removeObserver(obs)
        }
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

    /// 防止系统或输入法的 audio ducking 把 BlackHole 2ch 输出静音/压低
    func ensureDeviceUnmutedAndFullVolume() {
        guard let devID = currentDeviceID ?? Self.findOutputDevice(named: targetName)?.id else { return }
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
        if engine.isRunning {
            ensureDeviceUnmutedAndFullVolume()
            return
        }
        Log.write("检测到音频引擎未运行，正在重建并启动 → \(targetName)")
        try rebuildAndStart()
    }

    func start() throws {
        try rebuildAndStart()
    }

    private func rebuildAndStart() throws {
        if let obs = configObserver {
            NotificationCenter.default.removeObserver(obs)
            configObserver = nil
        }
        pendingRecoverWork?.cancel()
        pendingRecoverWork = nil
        engine.stop()
        if let src = sourceNode {
            engine.detach(src)
            sourceNode = nil
        }

        guard let found = Self.findOutputDevice(named: targetName) else {
            throw NSError(domain: "BeanMic.AudioBridge", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "未找到虚拟声卡 \(targetName)"])
        }

        // 重建全新 AVAudioEngine，避免系统音频配置变更后残留旧设备绑定状态
        let newEngine = AVAudioEngine()
        let outputNode = newEngine.outputNode
        guard let audioUnit = outputNode.audioUnit else {
            throw NSError(domain: "BeanMic.AudioBridge", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "无法获取音频输出单元"])
        }
        var devID = found.id
        let err = AudioUnitSetProperty(
            audioUnit,
            kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global,
            0,
            &devID,
            UInt32(MemoryLayout<AudioDeviceID>.size)
        )
        guard err == noErr else {
            throw NSError(domain: "BeanMic.AudioBridge", code: Int(err),
                          userInfo: [NSLocalizedDescriptionKey: "绑定 \(found.name) 失败 (OSStatus \(err))"])
        }

        let mono48k = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false)!
        let ringRef = ring
        let src = AVAudioSourceNode(format: mono48k) { _, _, frameCount, audioBufferList -> OSStatus in
            let abl = UnsafeMutableAudioBufferListPointer(audioBufferList)
            if let first = abl.first, let mData = first.mData {
                let ptr = mData.assumingMemoryBound(to: Float.self)
                ringRef.pop(into: ptr, frameCount: Int(frameCount))
            }
            return noErr
        }

        newEngine.attach(src)
        newEngine.connect(src, to: newEngine.mainMixerNode, format: mono48k)
        newEngine.connect(newEngine.mainMixerNode, to: outputNode, format: nil)
        newEngine.prepare()
        try newEngine.start()

        engine = newEngine
        sourceNode = src
        currentDeviceID = found.id
        deviceName = found.name
        // 绑定 CurrentDevice 后系统会在 ~80ms 后异步补发一次 ConfigurationChange，
        // 忽略启动后 1.5 秒内的自触发回声，避免无限重建循环。
        ignoreConfigChangeUntil = Date().addingTimeInterval(1.5)
        ensureDeviceUnmutedAndFullVolume()

        // 监听真实系统音频配置变更（如切默认设备、插拔外设）：防抖并优先原引擎轻量重启，不盲目重建
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: newEngine,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            if Date() < self.ignoreConfigChangeUntil { return }
            self.pendingRecoverWork?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                if self.engine.isRunning { return }
                Log.write("系统音频配置变更导致引擎暂停，尝试轻量恢复…")
                do {
                    try self.engine.start()
                    self.ensureDeviceUnmutedAndFullVolume()
                    Log.write("音频桥接已轻量恢复 (isRunning=\(self.engine.isRunning))")
                } catch {
                    Log.write("轻量恢复失败（\(error.localizedDescription)），执行重建…")
                    do {
                        try self.rebuildAndStart()
                    } catch {
                        Log.write("音频桥接重建失败：\(error.localizedDescription)")
                    }
                }
            }
            self.pendingRecoverWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
        }

        Log.write("音频桥接已启动 → \(found.name) (deviceID=\(found.id), isRunning=\(newEngine.isRunning))")
    }

    func stop() {
        if let obs = configObserver {
            NotificationCenter.default.removeObserver(obs)
            configObserver = nil
        }
        pendingRecoverWork?.cancel()
        pendingRecoverWork = nil
        engine.stop()
        if let src = sourceNode {
            engine.detach(src)
            sourceNode = nil
        }
        ring.clear()
        Log.write("音频桥接已停止")
    }

    func clearBuffer() {
        ring.clear()
    }

    func consumePulledCount() -> Int {
        ring.consumeStats().pulled
    }

    func consumeStats() -> (pulled: Int, trimmed: Int, bufferedMs: Double) {
        ring.consumeStats()
    }

    @discardableResult
    func feed(_ pcm: AVAudioPCMBuffer, gain: Float = 2.0) -> Float {
        guard let ch = pcm.floatChannelData?[0] else { return 0 }
        let frames = Int(pcm.frameLength)
        guard frames > 0 else { return 0 }
        return ring.push(UnsafeBufferPointer(start: ch, count: frames), gain: gain)
    }
}
