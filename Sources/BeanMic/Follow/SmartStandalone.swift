// SPDX-License-Identifier: Apache-2.0

import Foundation

/// The receiver keeps browsing even while it owns Bluetooth. Only an authenticated
/// connection counts as an online host. The caller supplies monotonic time.
struct SmartStandalone {
    private(set) var direct = false
    private var online: Bool?
    private var since: TimeInterval = 0

    mutating func observe(connected: Bool, now: TimeInterval) {
        if connected != online {
            online = connected
            since = now
        }
    }

    /// Return a command only on a transition. Busy includes starting, stopping
    /// and the recorder's pending file cleanup, not just live audio.
    mutating func update(connected: Bool, unlocked: Bool, busy: Bool, now: TimeInterval) -> Bool? {
        observe(connected: connected, now: now)
        guard !busy else { return nil }
        if direct {
            guard connected, now - since >= 3 else { return nil }
        } else {
            guard !connected, unlocked, now - since >= 6 else { return nil }
        }
        direct.toggle()
        return direct
    }
}

/// A CoreBluetooth identifier belongs to this Mac. Never take the host's UUID
/// or silently switch to another recorder when the remembered one is absent.
enum DirectRecorder {
    static func select(known: UUID?, candidates: [UUID], approve: () -> UUID? = { nil }) -> UUID? {
        if let known, candidates.contains(known) { return known }
        guard !candidates.isEmpty, let id = approve(), candidates.contains(id) else { return nil }
        return id
    }
}

/// Reported over the paired connection. A network-only receiver cannot take BLE.
enum ReceiverMode: UInt8 { case networkOnly, smart, direct }

/// Losing the laptop alone must never disable a functioning desktop microphone.
struct HostHandoff {
    private(set) var released = false
    var pending: Bool { offlineSince != nil && !released }
    var needsObservation: Bool { released || lostSmartPeer != nil }
    private var peer: ReceiverMode?
    private var lostSmartPeer: TimeInterval?
    private var offlineSince: TimeInterval?
    private var recoveredSince: TimeInterval?

    mutating func report(_ mode: ReceiverMode) {
        peer = mode
        lostSmartPeer = nil
        offlineSince = nil
    }

    mutating func disconnect(now: TimeInterval) {
        lostSmartPeer = peer == .smart || peer == .direct ? now : nil
        peer = nil
        offlineSince = nil
        recoveredSince = nil
    }

    mutating func update(connected: Bool, networkAvailable: Bool, busy: Bool,
                         now: TimeInterval) -> Bool? {
        if released {
            guard connected || networkAvailable else { recoveredSince = nil; return nil }
            // Wait for a confirmed return even if the receiver stays busy for hours.
            // Allow standalone use again if only the host's network came back.
            if connected {
                recoveredSince = nil
                guard peer == .smart || peer == .networkOnly else { return nil }
            } else {
                guard let recoveredSince else { recoveredSince = now; return nil }
                guard now - recoveredSince >= 12 else { return nil }
            }
            released = false
            recoveredSince = nil
            lostSmartPeer = nil
            return true
        }
        guard let lostSmartPeer else { return nil }
        if connected || networkAvailable {
            offlineSince = nil
            if connected || now - lostSmartPeer > 10 { self.lostSmartPeer = nil }
            return nil
        }
        if offlineSince == nil {
            guard now - lostSmartPeer <= 10 else { self.lostSmartPeer = nil; return nil }
            offlineSince = now
        }
        guard let offlineSince, now - offlineSince >= 6, !busy else { return nil }
        released = true
        self.offlineSince = nil
        return false
    }
}
