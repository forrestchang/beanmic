// SPDX-License-Identifier: Apache-2.0

import Foundation
import Testing
@testable import BeanMic

@Test func chooseOncePerRecording() {
    var r = FollowRouter()
    r.report(10, now: 0)
    r.begin(local: 2400, now: 0.1)
    #expect(r.target == .remote)
    r.report(600, now: 0.6)
    r.begin(local: 1, now: 0.7)
    #expect(r.target == .remote)
    r.end()
    r.begin(local: 1, now: 0.8)
    #expect(r.target == .local)
    r.disconnected()
    #expect(r.target == .local)
}

@Test func losePeerMidSentence() {
    var r = FollowRouter()
    r.report(50, now: 5)
    r.begin(local: 1100, now: 5.05)
    r.disconnected()
    #expect(r.target == .interrupted)
    r.report(0, now: 5.2)
    r.begin(local: 1000, now: 5.3)
    #expect(r.target == .interrupted)
    r.end()
    r.disconnected()
    r.begin(local: 1000, now: 6)
    #expect(r.target == .local)
}

@Test func staleReportsLockedScreensAndNearTies() {
    var r = FollowRouter()
    r.report(20, now: 10)
    #expect(r.preferred(local: 20, now: 10) == .local)
    #expect(r.preferred(local: 125, now: 10.1) == .local)
    #expect(r.preferred(local: 300, now: 10.1) == .remote)
    #expect(r.preferred(local: .max, now: 10.1) == .remote)
    #expect(r.preferred(local: 9000, now: 12) == .local)
    r.report(.max, now: 13)
    #expect(r.preferred(local: 6000, now: 13) == .local)
    #expect(r.preferred(local: .max, now: 13) == .interrupted)
    r.begin(local: 1, now: 13)
    r.interrupt()
    #expect(r.target == .interrupted)
}

@Test func packetRolesAndBounds() {
    #expect(FollowPacket(payload: Data([3]), for: .host) == nil)
    #expect(FollowPacket(payload: Data([2, 0, 0, 0, 1]), for: .receiver) == nil)
    #expect(FollowPacket(payload: Data([2, 0, 0]), for: .host) == nil)
    #expect(FollowPacket(payload: Data([5]), for: .receiver) == nil)
    #expect(FollowPacket(payload: Data(repeating: 5, count: 1277), for: .receiver) == nil)
    #expect(FollowPacket(payload: Data([0xff]), for: .receiver) == nil)
    #expect(FollowPacket(payload: Data([2, 255, 255, 255, 255]), for: .host) == .activity(.max))
}

@Test func storingAndRevokingPairing() throws {
    let key = PairingKey()
    #expect(PairingKey(code: key.code.lowercased()) == key)
    #expect(PairingKey(code: "12345") == nil)
    #expect(PairingKey(code: String(repeating: "z", count: 32)) == nil)
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: file) }
    try FollowConfig(role: .host, key: key).save(to: file)
    #expect(FollowConfig.load(from: file).role == .host)
    #expect(FollowConfig.load(from: file).key == key)
    let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
    #expect(attributes[.posixPermissions] as? Int == 0o600)
    try FollowConfig(role: .receiver, key: PairingKey()).save(to: file)
    #expect(FollowConfig.load(from: file).key != key)
    try FollowConfig.off.save(to: file)
    #expect(!FileManager.default.fileExists(atPath: file.path))
}

@Test func dictationReportRequiresReceiverToHostDirectionAndABoolean() {
    for active in [false, true] {
        let packet = FollowPacket.dictation(active)
        let payload = packet.wire.dropFirst(2)
        #expect(FollowPacket(payload: payload, for: .host) == packet)
        #expect(FollowPacket(payload: payload, for: .receiver) == nil)
    }
    for malformed in [[6], [6, 2], [6, 1, 0]] as [[UInt8]] {
        #expect(FollowPacket(payload: Data(malformed), for: .host) == nil)
    }
}

@Test func reattachDoesNotRedirectLostRemoteAudioToLocalInput() {
    var router = FollowRouter()
    router.report(0, now: 0)
    router.begin(local: 1500, now: 0.1)
    #expect(router.target == .remote)
    router.disconnected()
    router.restoreAudio(unlocked: true)
    #expect(router.target == .interrupted)
}
