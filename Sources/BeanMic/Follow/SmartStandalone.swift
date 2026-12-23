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
    static func select(known: UUID?, candidates: [UUID]) -> UUID? {
        if let known { return candidates.contains(known) ? known : nil }
        return candidates.count == 1 ? candidates.first : nil
    }
}
