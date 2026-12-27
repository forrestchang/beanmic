// SPDX-License-Identifier: Apache-2.0

import AudioToolbox
import Foundation
import Testing
@testable import BeanMic

// MARK: - 模拟：录音豆一阵一阵推流，HAL 每 512 样本拉一次

/// HAL 回调用的 2 声道非交错输出缓冲
private final class OutputBuffers {
    let frames: Int
    let left: UnsafeMutablePointer<Float>
    let right: UnsafeMutablePointer<Float>
    let list: UnsafeMutableAudioBufferListPointer

    init(frames: Int) {
        self.frames = frames
        left = .allocate(capacity: frames)
        right = .allocate(capacity: frames)
        list = AudioBufferList.allocate(maximumBuffers: 2)
        list[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(frames * 4), mData: left)
        list[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(frames * 4), mData: right)
    }

    deinit {
        left.deallocate()
        right.deallocate()
        free(list.unsafeMutablePointer)
    }
}

private struct Delivery {
    let atMs: Double
    let frames: Int
}

private struct SimResult {
    var pushedSamples = 0
    /// 预热期之后、推流结束之前，输出里精确为 0 的样本数（插进去的静音）
    var zerosAfterWarmup = 0
    /// 预热期之后相邻输出样本的最大跳变（断点会表现为大跳变，也就是「咔哒」）
    var maxStepAfterWarmup: Float = 0
}

/// 每个 20 ms 帧 960 个样本；`signal(i)` 给出第 i 个原始样本（放大前）。
private func simulate(
    _ ring: AudioRingBuffer,
    deliveries: [Delivery],
    seconds: Double,
    warmupMs: Double,
    signal: (Int) -> Float = { _ in 0.1 },
    callbackFrames: Int = 512,
    onTick: ((Double) -> Void)? = nil
) -> SimResult {
    var result = SimResult()
    let out = OutputBuffers(frames: callbackFrames)
    let callbackMs = Double(callbackFrames) / 48.0
    let endMs = seconds * 1000
    let callbacks = Int((endMs / callbackMs).rounded(.down))
    var nextDelivery = 0
    var sampleIndex = 0
    var frame = [Float](repeating: 0, count: 960)
    var previous: Float?

    for c in 0..<callbacks {
        let t = Double(c) * callbackMs
        onTick?(t)
        while nextDelivery < deliveries.count, deliveries[nextDelivery].atMs <= t {
            for _ in 0..<deliveries[nextDelivery].frames {
                for i in 0..<960 { frame[i] = signal(sampleIndex + i) }
                sampleIndex += 960
                frame.withUnsafeBufferPointer { _ = ring.push($0, gain: 2.0) }
                result.pushedSamples += 960
            }
            nextDelivery += 1
        }
        ring.pop(into: out.list.unsafeMutablePointer, frameCount: callbackFrames)
        for i in 0..<callbackFrames {
            let s = out.left[i]
            if t >= warmupMs {
                if s == 0 { result.zerosAfterWarmup += 1 }
                if let previous { result.maxStepAfterWarmup = max(result.maxStepAfterWarmup, abs(s - previous)) }
            }
            previous = s
        }
    }
    return result
}

/// 固定节奏：每 `periodMs` 送来这段时间里录到的 `burstFrames` 帧
private func periodicBursts(burstFrames: Int, periodMs: Double, seconds: Double) -> [Delivery] {
    stride(from: periodMs, to: seconds * 1000, by: periodMs).map { Delivery(atMs: $0, frames: burstFrames) }
}

/// 不规则节奏：设备每 20 ms 录一帧，蓝牙随机攒 1~15 帧一起送，再随机晚到 0~40 ms（确定性伪随机）
private func jitteredBursts(seconds: Double, seed: UInt64) -> [Delivery] {
    var state = seed
    func next(_ range: ClosedRange<Int>) -> Int {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return range.lowerBound + Int((state >> 33) % UInt64(range.count))
    }
    var out: [Delivery] = []
    var produced = 0
    var lastAt = 0.0
    while Double(produced) * 20 < seconds * 1000 {
        let size = next(1...15)
        produced += size
        let at = max(lastAt, Double(produced) * 20 + Double(next(0...40)))
        out.append(Delivery(atMs: at, frames: size))
        lastAt = at
    }
    return out
}

// MARK: - 复现：一阵一阵到的声音不能被砍掉、不能插静音

@Test func burstyDeliveryPlaysWithoutGapsOrClicks() {
    // 每 300 ms 一阵（上游 issue #3 在固件 04.73 上测到约 290 ms）
    let ring = AudioRingBuffer()
    let r = simulate(ring, deliveries: periodicBursts(burstFrames: 15, periodMs: 300, seconds: 20),
                     seconds: 20, warmupMs: 3000)
    #expect(r.zerosAfterWarmup == 0, "预热后仍插了 \(r.zerosAfterWarmup) 个静音样本")
    #expect(r.maxStepAfterWarmup < 0.01, "预热后最大跳变 \(r.maxStepAfterWarmup)，有断点")
}

@Test func jitteredDeliveryPlaysWithoutGapsOrClicks() {
    let ring = AudioRingBuffer()
    let r = simulate(ring, deliveries: jitteredBursts(seconds: 40, seed: 42),
                     seconds: 40, warmupMs: 10_000)
    #expect(r.zerosAfterWarmup == 0, "预热后仍插了 \(r.zerosAfterWarmup) 个静音样本")
    #expect(r.maxStepAfterWarmup < 0.01, "预热后最大跳变 \(r.maxStepAfterWarmup)，有断点")
}

// MARK: - 新行为

/// 可手动拨动的时钟（纳秒）
private final class ManualClock: @unchecked Sendable {
    var ns: UInt64 = 1_000_000_000
    func set(ms: Double) { ns = 1_000_000_000 + UInt64(ms * 1_000_000) }
}

private func pushFrames(_ ring: AudioRingBuffer, _ count: Int, value: Float = 0.1) {
    let frame = [Float](repeating: value, count: 960)
    for _ in 0..<count { frame.withUnsafeBufferPointer { _ = ring.push($0) } }
}

private func pull(_ ring: AudioRingBuffer, _ out: OutputBuffers) -> [Float] {
    ring.pop(into: out.list.unsafeMutablePointer, frameCount: out.frames)
    return Array(UnsafeBufferPointer(start: out.left, count: out.frames))
}

@Test func underrunFadesOutAndRaisesPrimeTarget() {
    let ring = AudioRingBuffer()
    let out = OutputBuffers(frames: 512)

    pushFrames(ring, 15)                       // 300 ms ≥ 200 ms 预缓冲目标
    var played: [Float] = []
    for _ in 0..<40 { played += pull(ring, out) }  // 放完并欠载
    let maxStep = zip(played, played.dropFirst()).map { abs($0 - $1) }.max() ?? 0
    #expect(maxStep < 0.01, "开头或欠载处有硬跳变 \(maxStep)")
    #expect(played.filter { $0 != 0 }.count == 15 * 960, "声音没有全部放出来")
    #expect(ring.snapshot().totals.underruns == 1)
    #expect(ring.snapshot().primeTarget == 300 * 48)

    pushFrames(ring, 5)                        // 100 ms < 300 ms：继续攒，不出声
    #expect(pull(ring, out).allSatisfy { $0 == 0 })
    pushFrames(ring, 10)                       // 共 300 ms：恢复播放，从小音量淡入
    let resumed = pull(ring, out)
    #expect(resumed[0] > 0 && resumed[0] < 0.01)
    #expect(abs(resumed[511] - 0.2) < 1e-6)
}

@Test func drainPlaysWhatIsLeftBelowPrimeTarget() {
    let ring = AudioRingBuffer()
    let out = OutputBuffers(frames: 512)
    pushFrames(ring, 5)                        // 100 ms，不够预缓冲目标
    #expect(pull(ring, out).allSatisfy { $0 == 0 })
    ring.drain()
    var nonZero = 0
    for _ in 0..<20 { nonZero += pull(ring, out).filter { $0 != 0 }.count }
    #expect(nonZero == 5 * 960, "结束时剩下的声音没放完：\(nonZero)")
}

@Test func backlogIsCaughtUpSmoothlyWithoutGaps() {
    let clock = ManualClock()
    let ring = AudioRingBuffer(clock: { clock.ns })
    // 开头一次性送来 1.5 s 积压，之后每 60 ms 送 3 帧
    var deliveries = [Delivery(atMs: 0, frames: 75)]
    deliveries += stride(from: 60.0, to: 30_000, by: 60).map { Delivery(atMs: $0, frames: 3) }
    // 平滑、永不为 0 的信号：0.05 ± 0.04 的 5 Hz 正弦；波谷附近的帧算「安静」
    let r = simulate(ring, deliveries: deliveries, seconds: 30, warmupMs: 500,
                     signal: { i in 0.05 + 0.04 * Float(sin(2 * Double.pi * 5 * Double(i) / 48_000)) },
                     onTick: { clock.set(ms: $0) })
    let snap = ring.snapshot()
    #expect(r.zerosAfterWarmup == 0, "追赶时插了静音 \(r.zerosAfterWarmup)")
    #expect(r.maxStepAfterWarmup < 0.01, "追赶接缝有硬跳变 \(r.maxStepAfterWarmup)")
    #expect(snap.totals.dropped > 0)
    #expect(snap.totals.underruns == 0)
    #expect(Double(snap.buffered) / 48 < 400, "追赶后仍积压 \(Double(snap.buffered) / 48) ms")
}

@Test func burstsAloneDoNotTriggerCatchUp() {
    // 每 300 ms 一阵属于正常抖动，不是积压：不能为了「追赶」跳掉声音
    let clock = ManualClock()
    let ring = AudioRingBuffer(clock: { clock.ns })
    let r = simulate(ring, deliveries: periodicBursts(burstFrames: 15, periodMs: 300, seconds: 60),
                     seconds: 60, warmupMs: 3000, onTick: { clock.set(ms: $0) })
    let snap = ring.snapshot()
    #expect(r.zerosAfterWarmup == 0)
    #expect(snap.totals.dropped == 0, "把正常的一阵当积压跳掉了 \(snap.totals.dropped) 样本")
}

@Test func loudInputIsSoftLimitedInsteadOfHardClipped() {
    let ring = AudioRingBuffer()
    let out = OutputBuffers(frames: 512)
    pushFrames(ring, 10, value: 0.9)           // 放大 2 倍后是 1.8
    var played: [Float] = []
    for _ in 0..<19 { played += pull(ring, out) }
    let peak = played.map(abs).max() ?? 0
    #expect(peak < 1.0 && peak > 0.99)
    #expect(ring.snapshot().totals.wouldClip == 10 * 960)
    #expect(AudioRingBuffer.softClip(0.2) == 0.2)       // 正常音量原样放大
    #expect(AudioRingBuffer.softClip(-1.8) > -1 && AudioRingBuffer.softClip(-1.8) < -0.99)
}

@Test func sequenceGapsAreCounted() {
    let ring = AudioRingBuffer()
    let frame = [Float](repeating: 0, count: 960)
    for seq: UInt32 in [1, 2, 5, 6, 3, 4] { frame.withUnsafeBufferPointer { _ = ring.push($0, sequence: seq) } }
    #expect(ring.snapshot().totals.seqGaps == 2)
}
