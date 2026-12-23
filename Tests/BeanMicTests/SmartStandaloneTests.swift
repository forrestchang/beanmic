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

@Test func directModeUsesOnlyOneRecorder() throws {
    let serial = "0123456789abcdef"
    let first = try #require(RecorderIdentity(id: UUID(), serial: serial))
    let changed = try #require(RecorderIdentity(id: UUID(), serial: serial.uppercased()))
    let other = try #require(RecorderIdentity(id: first.id, serial: "0023456789abcdef"))
    #expect(first.id != changed.id)
    #expect(changed.matches(first.serial))
    #expect(!other.matches(first.serial))
    #expect(!first.matches(nil))
    #expect(!first.matches("abcdef"))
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

@Test @MainActor func pickerRequiresAnExplicitCurrentSelection() throws {
    let a = try #require(RecorderIdentity(id: UUID(), serial: "0123456789abcdef"))
    let b = try #require(RecorderIdentity(id: UUID(), serial: "1123456789abcdef"))
    let picker = RecorderPicker(found: [b,a], unavailable: 1)
    #expect(picker.selection == nil)
    picker.select(-1)
    picker.select(2)
    #expect(picker.selection == nil)
    picker.select(1)
    #expect(picker.selection == b)
    picker.select(0)
    #expect(picker.selection == a)
    let single = RecorderPicker(found: [b], unavailable: 0)
    #expect(single.selection == nil)
    let missing = RecorderPicker(found: [], unavailable: 2)
    missing.select(0)
    #expect(missing.selection == nil)
}

@Test func onlyDistinctFullSerialNumbersAreOffered() throws {
    let a = try #require(RecorderIdentity(id: UUID(), serial: "0123456789abcdef"))
    let duplicate = try #require(RecorderIdentity(id: UUID(), serial: "0123456789ABCDEF"))
    let b = try #require(RecorderIdentity(id: UUID(), serial: "1123456789abcdef"))
    #expect(RecorderIdentity.choices([b,a,duplicate]) == [a,b])
    #expect(RecorderIdentity.choices([]).isEmpty)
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

@Test @MainActor func newlyDiscoveredRecorderCanTakeThirteenSecondsToConnect() {
    #expect(RecorderProbe.connectionTimeout(cached: false) > 13)
    #expect(RecorderProbe.connectionTimeout(cached: true) < 8)
}
