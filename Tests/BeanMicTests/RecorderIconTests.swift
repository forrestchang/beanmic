// SPDX-License-Identifier: Apache-2.0
import AppKit
import Testing
@testable import BeanMic

@MainActor
@Test func menuBarMasksAreDistinctAtBothDisplayScales() throws {
    for scale in [1, 2] {
        var masks = Set<Data>()
        for state in RecorderIcon.allCases {
            let image = state.image()
            #expect(image.isTemplate)
            #expect(image.size == NSSize(width: 18, height: 18))
            #expect(image.accessibilityDescription?.hasPrefix("BeanMic · ") == true)
            let size = 18 * scale
            let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size,
                pixelsHigh: size, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: size * 4, bitsPerPixel: 32))
            let context = try #require(NSGraphicsContext(bitmapImageRep: bitmap))
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = context
            image.draw(in: NSRect(x: 0, y: 0, width: size, height: size))
            NSGraphicsContext.restoreGraphicsState()
            let pixels = try #require(bitmap.bitmapData)
            let mask = Data((0..<(size * size)).map { pixels[$0 * 4 + 3] })
            #expect(mask.contains(255))
            #expect(mask.first == 0)
            masks.insert(mask)
        }
        #expect(masks.count == RecorderIcon.allCases.count)
    }
}

@MainActor
@Test func batteryBadgePreservesAudioStatusAndIdentifiesTheLowComponent() {
    let hint = RecorderIcon.batteryHint(recorder: 10, recorderCharging: true, chargingCase: 15, caseCharging: false)
    for icon in [RecorderIcon.ready, .active, .interrupted] {
        let image = icon.image(batteryHint: hint)
        #expect(image.isTemplate)
        #expect(image.size == NSSize(width: 28, height: 18))
        let description = image.accessibilityDescription ?? ""
        #expect(description.hasPrefix(icon.image().accessibilityDescription ?? ""))
        #expect(description.contains("充电盒 15%"))
        #expect(!description.contains("10%"))
    }
}

@Test func menuBatteryThresholdAndChargingAreIndependent() {
    func hint(_ recorder: Int?, _ box: Int?, micCharging: Bool = false, caseCharging: Bool = false) -> String? {
        RecorderIcon.batteryHint(recorder: recorder, recorderCharging: micCharging,
                                 chargingCase: box, caseCharging: caseCharging)
    }
    #expect(hint(nil, nil) == nil)
    #expect(hint(-1, 255) == nil)
    #expect(hint(20, 20) == nil)
    #expect(hint(19, 0) == "电量不足 · 录音豆 19% · 充电盒 0%")
    #expect(hint(10, 5, caseCharging: true) == "电量不足 · 录音豆 10%")
    #expect(hint(nil, 5) == "电量不足 · 充电盒 5%")
    #expect(hint(0, 5, micCharging: true, caseCharging: true) == nil)
}
