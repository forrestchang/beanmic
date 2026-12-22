// SPDX-License-Identifier: Apache-2.0

import AVFoundation
import Foundation
import Testing
@testable import BeanMic

private func render(_ ring: AudioRingBuffer, _ count: Int) throws -> [Float] {
    let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)))
    buffer.frameLength = buffer.frameCapacity
    ring.pop(into: buffer.mutableAudioBufferList, frameCount: count)
    let channels = try #require(buffer.floatChannelData)
    let left = Array(UnsafeBufferPointer(start: channels[0], count: count))
    #expect(left.elementsEqual(UnsafeBufferPointer(start: channels[1], count: count)))
    return left
}

@Test func bluetoothBurstKeepsEveryFrameInOrder() throws {
    // 首帧 840 个采样，之后每帧 960。以 BlackHole 的 512 帧回调读出。
    for frames in [1, 13, 15] {
        let ring = AudioRingBuffer()
        var expected: [Float] = []
        for i in 0..<frames {
            let frame = [Float](repeating: Float(i + 1) / 64, count: i == 0 ? 840 : 960)
            _ = frame.withUnsafeBufferPointer { ring.push($0) }
            expected += frame.map { $0 * 2 }
        }
        var output: [Float] = []
        while output.count < expected.count {
            output += try render(ring, 512)
        }
        #expect(output.prefix(expected.count).elementsEqual(expected))
        #expect(output.dropFirst(expected.count).allSatisfy { $0 == 0 })
        let stats = ring.snapshot()
        #expect(stats.trimmed == 0)
        #expect(stats.pulled == expected.count)
    }
}

@Test func shortBurstKeepsNormalSpeedAndExtremeOverloadStaysBounded() throws {
    let ring = AudioRingBuffer()
    let frame = [Float](repeating: 0.125, count: 960)
    for _ in 0..<20 { _ = frame.withUnsafeBufferPointer { ring.push($0) } }
    #expect(ring.snapshot().bufferedMs == 400)
    #expect(ring.snapshot().shortened == 0)
    #expect(ring.snapshot().trimmed == 0)

    // 输出完全暂停时仍有上限。最后一帧必须保留，溢出与变速分别记账。
    for _ in 0..<99 { _ = frame.withUnsafeBufferPointer { ring.push($0) } }
    let tail = [Float](repeating: -0.125, count: 960)
    _ = tail.withUnsafeBufferPointer { ring.push($0) }
    let full = ring.snapshot()
    #expect(full.bufferedMs == 960)
    #expect(full.trimmed > 0)
    #expect(full.shortened > 0)
    #expect(full.trimmed + full.shortened + full.buffered == 120 * 960)
    let loss = String(format: "估算损失=%.1fms（%.3f%%）", Double(full.trimmed) / 48, 100 * Double(full.trimmed) / (120 * 960))
    #expect(full.summary().contains(loss))
    let output = try render(ring, 48 * 1000)
    #expect(output.first == 0.25)
    #expect(output[48 * 960 - 1] == -0.25)
    #expect(output.suffix(48 * 40).allSatisfy { $0 == 0 })
    #expect(ring.snapshot().trimmed == full.trimmed)
    ring.clear()
    #expect(ring.snapshot().shortened == 0)
}

@Test func loudFramesKeepTheirShapeAndQuietGainRecovers() throws {
    let ring = AudioRingBuffer()
    let loud: [Float] = [0.33, -0.66, 0.99, -1.32]
    let peak = loud.withUnsafeBufferPointer { ring.push($0) }
    #expect(peak == 1.32)
    let output = try render(ring, loud.count)
    #expect(output.allSatisfy { abs($0) < 1 })
    #expect(abs(output[1] + 2 * output[0]) < 0.0001)
    #expect(abs(output[3] + 4 * output[0]) < 0.0001)
    let quiet = [Float](repeating: 0.125, count: 960)
    for i in 0..<16 {
        _ = quiet.withUnsafeBufferPointer { ring.push($0) }
        let recovered = try render(ring, quiet.count)
        if i == 0 { #expect(recovered[0] < 0.125) }
        if i == 15 { #expect(recovered.last == 0.25) }
    }
    _ = loud.withUnsafeBufferPointer { ring.push($0) }
    ring.clear()
    _ = quiet.withUnsafeBufferPointer { ring.push($0) }
    let fresh = try render(ring, 1)
    #expect(fresh == [0.25])
}

@Test func audioLossSeparatesGapsDecodingAndQueuedFrames() throws {
    let ring = AudioRingBuffer()
    let frame = [Float](repeating: 0, count: 960)
    _ = frame.withUnsafeBufferPointer { ring.push($0, sequence: 99) }
    _ = try render(ring, 960)
    _ = frame.withUnsafeBufferPointer { ring.push($0, sequence: 100) }
    let first = ring.snapshot()
    #expect(first.missingFrames == 0)
    #expect(first.bufferedMs == 20)
    #expect(first.summary().contains("估算损失=0.0ms（0.000%）"))

    // 101 未到，102 到达但解码失败。103 起的 18 帧都在扩容后的正常范围内。
    ring.noteDecodeFailure(sequence: 102)
    for seq in UInt32(103)...120 {
        _ = frame.withUnsafeBufferPointer { ring.push($0, sequence: seq) }
    }
    let total = ring.snapshot()
    #expect(total.missingFrames == 1)
    #expect(total.decodeFailures == 1)
    #expect(total.trimmed == 0)
    #expect(total.summary(since: first).contains("估算损失=40.0ms（9.524%）"))
    #expect(total.summary().contains("估算损失=40.0ms（9.091%）"))
    #expect(total.summary(since: total).contains("估算损失=0.0ms（0.000%）"))

    _ = try render(ring, 19 * 960 + 512)
    let drained = ring.snapshot()
    #expect(drained.pulled == 20 * 960)
    #expect(drained.trimmed == 0)
    #expect(drained.bufferedMs == 0)
}

@Test func sequenceResetAndAudioRestartDoNotInventLoss() {
    let ring = AudioRingBuffer()
    let frame = [Float](repeating: 0, count: 840)
    for seq in [UInt32.max, 0, 1, 2_000, 0, 1] {
        _ = frame.withUnsafeBufferPointer { ring.push($0, sequence: seq) }
    }
    #expect(ring.snapshot().missingFrames == 1_998)
    ring.clear()
    _ = frame.withUnsafeBufferPointer { ring.push($0, sequence: 370) }
    #expect(ring.snapshot().missingFrames == 0)
    #expect(ring.snapshot().bufferedMs == 17.5)
    ring.clear(preservingStats: true)
    let stats = ring.snapshot()
    #expect(stats.trimmed == 840)
    #expect(stats.bufferedMs == 0)
    #expect(stats.summary().contains("估算损失=17.5ms（100.000%）"))
}

@Test func noFramesAndOnlyFailedFramesAreDifferent() {
    let ring = AudioRingBuffer()
    #expect(ring.snapshot().summary() == "无可统计的音频帧")
    ring.noteDecodeFailure(sequence: 600)
    let failed = ring.snapshot()
    #expect(failed.summary().contains("序号缺帧=0，解码失败=1"))
    #expect(failed.summary().contains("估算损失=20.0ms（100.000%）"))
    #expect(failed.summary(since: failed) == "无可统计的音频帧")
}

@Test func sustainedBurstCatchesUpWithoutDroppingWholeFrames() throws {
    // 模拟日志中约 31.4 秒内收到 46.4 秒音频。只知道汇总量，以均匀到达作对照。
    let ring = AudioRingBuffer()
    let period = (0..<240).map { Float(sin(Double($0) * 2 * .pi / 240)) * 0.2 }
    let frame = (0..<960).map { period[$0 % 240] }
    var received = 0
    var output: [Float] = []
    for tick in 1...1570 {
        while received < tick * 2320 / 1570 {
            _ = frame.withUnsafeBufferPointer { ring.push($0, sequence: UInt32(received)) }
            received += 1
        }
        output += try render(ring, 960)
    }
    let burst = ring.snapshot()
    #expect(burst.trimmed == 0)
    #expect(burst.bufferedMs <= 960)
    // 恢复正常到达频率后，积压应自行消退，不能一直拖着近一秒的延迟。
    for _ in 0..<150 {
        _ = frame.withUnsafeBufferPointer { ring.push($0) }
        output += try render(ring, 960)
    }
    let after = ring.snapshot()
    #expect(after.bufferedMs <= 400)
    #expect(after.trimmed == 0)
    #expect(after.pulled == output.count)
    #expect(after.pulled + after.buffered + after.shortened == (2320 + 150) * 960)
    #expect(after.summary().contains("估算损失=0.0ms"))
    #expect(after.summary().contains("变速缩短="))
    #expect(after.summary(since: after).contains("变速缩短=0.0ms"))
    // 对 200 Hz 周期波，接缝应对齐到完整周期，避免直接升调。
    #expect(output.indices.allSatisfy { abs(output[$0] - period[$0 % 240] * 2) < 0.0001 })
}
