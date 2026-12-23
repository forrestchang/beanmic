// SPDX-License-Identifier: Apache-2.0
import Foundation
import Testing
@testable import BeanMic

@Test func serialPacketsAreStrictAndDirectional() {
    let serial = "001122334455abcd"
    let requests: [FollowPacket] = [.serialSubscription(true), .serialSubscription(false),
                                    .serialReceipt(.saved), .serialReceipt(.localOverride), .serialReceipt(.cleared)]
    let replies: [FollowPacket] = [.serialUpdate(serial), .serialUpdate(nil)]
    for packet in requests + replies {
        let role: FollowRole = requests.contains(packet) ? .host : .receiver
        let body = packet.wire.dropFirst(2)
        #expect(FollowPacket(payload: body, for: role) == packet)
        #expect(FollowPacket(payload: body, for: role == .host ? .receiver : .host) == nil)
        #expect(FollowPacket(payload: body, for: .standalone) == nil)
        #expect(FollowPacket(payload: body.dropLast(), for: role) == nil)
        #expect(FollowPacket(payload: body + Data([0]), for: role) == nil)
    }
    #expect(FollowPacket(payload: Data([7,2]), for: .host) == nil)
    #expect(FollowPacket(payload: Data([9,0]), for: .host) == nil)
    #expect(FollowPacket(payload: Data([8]) + Data(repeating: 0xff, count: 16), for: .receiver) == nil)
    #expect(FollowPacket(payload: Data([8]) + Data("001122334455ab!!".utf8), for: .receiver) == nil)
}

@Test func hostSerialIsScopedToPairingAndNeverOverwritesManualSelection() throws {
    let suite = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let config = FollowConfig(role: .receiver, key: PairingKey())
    let receiver = RecorderPreferences(config: config, defaults: defaults)
    let first = "001122334455abcd", second = "ffeeddccbbaa9988"
    #expect(receiver.selected == nil)
    #expect(receiver.receive(first) == .saved)
    #expect(RecorderPreferences(config: config, defaults: defaults).selected == first)
    #expect(receiver.receive("invalid") == nil)
    #expect(receiver.selected == first)
    #expect(receiver.receive(second) == .saved)
    #expect(receiver.selected == second)
    #expect(RecorderPreferences(config: .init(role: .receiver, key: PairingKey()), defaults: defaults).selected == nil)
    #expect(RecorderPreferences(config: .init(role: .host, key: config.key), defaults: defaults).selected == nil)
    #expect(RecorderPreferences(config: .off, defaults: defaults).selected == nil)
    defaults.set(first, forKey: RecorderIdentity.preference)
    #expect(receiver.receive(second) == .localOverride)
    #expect(receiver.selected == first && receiver.remote == second)
    #expect(receiver.receive(nil) == .cleared)
    #expect(receiver.selected == first && receiver.remote == nil)
    #expect(receiver.receive(second) == .localOverride)
    receiver.forgetLocal()
    #expect(receiver.selected == second)
    receiver.setSyncEnabled(false)
    #expect(receiver.selected == nil && receiver.receive(first) == nil)
    receiver.setSyncEnabled(true)
    #expect(receiver.selected == nil)
}
