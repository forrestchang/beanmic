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
    #expect(DirectRecorder.select(known: nil, candidates: [recorder]) == nil)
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

@Test func hostYieldsOnlyAfterLocalOutageAndDefersDuringDictation() {
    for mode in [ReceiverMode.networkOnly, .smart, .direct] {
        var host = HostHandoff()
        host.report(mode)
        host.disconnect(now: 1)
        #expect(host.update(connected: false, networkAvailable: true, busy: false, now: 2) == nil)
        #expect(host.update(connected: false, networkAvailable: false, busy: false, now: 3) == nil)
        #expect(host.update(connected: false, networkAvailable: false, busy: false, now: 8) == nil)
        #expect(host.update(connected: false, networkAvailable: false, busy: true, now: 12) == nil)
        let release = host.update(connected: false, networkAvailable: false, busy: false, now: 14)
        if mode == .networkOnly { #expect(release == nil); continue }
        #expect(release == false)
        #expect(host.update(connected: false, networkAvailable: false, busy: false, now: 20) == nil)
        host.report(.direct)
        #expect(host.update(connected: true, networkAvailable: true, busy: false, now: 24) == nil)
        #expect(host.update(connected: true, networkAvailable: true, busy: false, now: 54) == nil)
        host.report(.smart)
        #expect(host.update(connected: true, networkAvailable: true, busy: false, now: 55) == true)
        #expect(host.update(connected: true, networkAvailable: true, busy: false, now: 56) == nil)
    }
}

@Test func hostKeepsBluetoothOnFlapsOrWhenLaptopLeavesAlone() {
    var host = HostHandoff()
    host.report(.smart)
    host.disconnect(now: 1)
    #expect(host.update(connected: false, networkAvailable: false, busy: false, now: 2) == nil)
    #expect(host.update(connected: false, networkAvailable: true, busy: false, now: 6) == nil)
    #expect(host.update(connected: false, networkAvailable: true, busy: false, now: 20) == nil)
    #expect(host.update(connected: false, networkAvailable: false, busy: false, now: 21) == nil)
    #expect(host.update(connected: false, networkAvailable: false, busy: false, now: 40) == nil)
    host.report(.smart)
    host.disconnect(now: 41)
    #expect(host.update(connected: false, networkAvailable: false, busy: false, now: 42) == nil)
    #expect(host.update(connected: false, networkAvailable: false, busy: false, now: 48) == false)
    #expect(host.update(connected: false, networkAvailable: true, busy: false, now: 49) == nil)
    #expect(host.update(connected: false, networkAvailable: true, busy: false, now: 61) == true)
}

@Test func changedBluetoothIdentifierRequiresAnExplicitCurrentSelection() {
    let old = UUID(), new = UUID(), other = UUID()
    var prompts = 0
    func choose(_ candidates: [UUID], _ approval: UUID?) -> UUID? {
        DirectRecorder.select(known: old, candidates: candidates) {
            prompts += 1
            return approval
        }
    }
    #expect(choose([other, old], other) == old)
    #expect(choose([], new) == nil)
    #expect(prompts == 0)
    #expect(choose([new], nil) == nil)
    #expect(choose([new], other) == nil)
    #expect(choose([new, other], nil) == nil)
    #expect(choose([other, new], new) == new)
    #expect(choose([new], new) == new)
    #expect(prompts == 5)
}

@Test func vpnAndContinuityLinksDoNotMaskWiFiLoss() {
    let base = "State:/Network/Interface/"
    var snapshot: [String: [String: Any]] = [:]
    #expect(HostLAN.available(in: snapshot) == nil)
    for device in ["lo0", "utun6", "awdl0", "llw0"] {
        snapshot[base + device + "/Link"] = ["Active": true]
        snapshot[base + device + "/IPv6"] = ["Addresses": ["fe80::1"]]
    }
    snapshot[base + "utun6/IPv4"] = ["Addresses": ["192.0.2.1"]]
    snapshot[base + "en0/Link"] = ["Active": false]
    snapshot[base + "en1/Link"] = ["Active": true]
    snapshot[base + "en1/IPv4"] = ["Addresses": ["192.0.2.2"]]
    #expect(HostLAN.available(in: snapshot) == true)
    snapshot[base + "en1/Link"] = ["Active": false] // stale IP after power off
    let available = HostLAN.available(in: snapshot) ?? true
    #expect(!available)
    var host = HostHandoff()
    host.report(.smart)
    host.disconnect(now: 0)
    #expect(host.update(connected: false, networkAvailable: available, busy: false, now: 0) == nil)
    #expect(host.pending)
    #expect(host.update(connected: false, networkAvailable: available, busy: false, now: 6) == false)
    #expect(host.released && !host.pending)
    snapshot[base + "en0/Link"] = ["Active": true]
    #expect(HostLAN.available(in: snapshot) == false)
    snapshot[base + "en0/IPv6"] = ["Addresses": ["2001:db8::2"]]
    #expect(HostLAN.available(in: snapshot) == true)
}

@Test func hostIgnoresUnrelatedNetworkLossAfterReceiverLeaves() {
    var host = HostHandoff()
    host.report(.smart)
    host.disconnect(now: 1)
    #expect(host.needsObservation)
    #expect(host.update(connected: false, networkAvailable: true, busy: false, now: 12) == nil)
    #expect(!host.needsObservation)
    #expect(host.update(connected: false, networkAvailable: false, busy: false, now: 16) == nil)
    #expect(!host.pending)
}
