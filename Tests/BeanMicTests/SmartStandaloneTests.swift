// SPDX-License-Identifier: Apache-2.0

import Foundation
import Testing
@testable import BeanMic

@Test func waitForStableHostAbsence() {
    var mode = SmartStandalone()
    mode.observe(connected: false, now: 0)
    #expect(mode.update(connected: false, unlocked: true, busy: false, now: 5.9) == nil)
    mode.observe(connected: true, now: 5.95)
    mode.observe(connected: false, now: 6)
    #expect(mode.update(connected: false, unlocked: true, busy: false, now: 10) == nil)
    #expect(mode.update(connected: false, unlocked: false, busy: false, now: 12) == nil)
    #expect(mode.update(connected: false, unlocked: true, busy: true, now: 15) == nil)
    #expect(mode.update(connected: false, unlocked: true, busy: false, now: 16) == true)
    #expect(mode.direct)
    #expect(mode.update(connected: false, unlocked: true, busy: false, now: 30) == nil)
}

@Test func waitForStableReturnAndFinishedRecording() {
    var mode = SmartStandalone()
    mode.observe(connected: false, now: 0)
    #expect(mode.update(connected: false, unlocked: true, busy: false, now: 6) == true)
    mode.observe(connected: true, now: 7)
    #expect(mode.update(connected: true, unlocked: true, busy: false, now: 9.9) == nil)
    mode.observe(connected: false, now: 10)
    mode.observe(connected: true, now: 11)
    #expect(mode.update(connected: true, unlocked: true, busy: false, now: 13) == nil)
    #expect(mode.update(connected: true, unlocked: true, busy: true, now: 28) == nil)
    #expect(mode.direct)
    #expect(mode.update(connected: true, unlocked: false, busy: false, now: 29) == false)
    #expect(!mode.direct)
    #expect(mode.update(connected: true, unlocked: true, busy: false, now: 35) == nil)
}

@Test func directModeUsesOnlyOneRecorder() {
    let recorder = UUID(), other = UUID()
    #expect(DirectRecorder.select(known: nil, candidates: []) == nil)
    #expect(DirectRecorder.select(known: nil, candidates: [recorder]) == recorder)
    #expect(DirectRecorder.select(known: nil, candidates: [other, recorder]) == nil)
    #expect(DirectRecorder.select(known: recorder, candidates: [other, recorder]) == recorder)
    #expect(DirectRecorder.select(known: recorder, candidates: [other]) == nil)
}

@Test func toggleSmartModeWithoutLosingPairing() throws {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: file) }
    let key = PairingKey()
    try JSONEncoder().encode(["role": "receiver", "key": key.code]).write(to: file)
    var config = FollowConfig.load(from: file)
    #expect(!config.smartStandalone)
    for enabled in [true, false, true] {
        config.smartStandalone = enabled
        try config.save(to: file)
        config = FollowConfig.load(from: file)
        #expect(config.smartStandalone == enabled)
        #expect(config.role == .receiver)
        #expect(config.key == key)
    }
    config.role = .host
    try config.save(to: file)
    #expect(!FollowConfig.load(from: file).smartStandalone)
}
