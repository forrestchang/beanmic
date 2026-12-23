// SPDX-License-Identifier: Apache-2.0

import AppKit
import CoreGraphics

struct FollowRouter {
    enum Target { case idle, local, remote, interrupted }
    private(set) var target: Target = .idle
    private var remoteSample: (idle: UInt32, received: TimeInterval)?

    mutating func report(_ idle: UInt32, now: TimeInterval) {
        remoteSample = idle == .max ? nil : (idle, now)
    }

    // Compare elapsed durations, not the clocks of the two Macs.
    func preferred(local: UInt32, now: TimeInterval) -> Target {
        if let sample = remoteSample {
            let age = now - sample.received
            if age >= 0, age < 1.25,
               local == .max || Double(sample.idle) + age * 1000 + 40 < Double(local) {
                return .remote
            }
        }
        return local == .max ? .interrupted : .local
    }

    mutating func begin(local: UInt32, now: TimeInterval) {
        guard target == .idle else { return }
        target = preferred(local: local, now: now)
    }

    // A reconnect may restore the local audio bridge, but must never start
    // dictation or silently transfer a lost remote session to this Mac.
    mutating func restoreAudio(unlocked: Bool) {
        guard target == .idle else { return }
        target = unlocked ? .local : .interrupted
    }

    mutating func assign(_ owner: Owner?) {
        switch owner {
        case .host: target = .local
        case .receiver: target = .remote
        case nil: target = .idle
        }
    }

    mutating func disconnected() {
        remoteSample = nil
        if target == .remote { target = .interrupted }
    }

    mutating func interrupt() { if target != .idle { target = .interrupted } }

    mutating func end() { target = .idle }
}

enum MacActivity {
    static var unlocked: Bool {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any],
              session[kCGSessionOnConsoleKey as String] as? Bool == true,
              session["CGSSessionScreenIsLocked"] as? Bool != true else { return false }
        return CGDisplayIsAsleep(CGMainDisplayID()) == 0
    }

    // Universal Control can leave the hardware mouse active on the source Mac.
    // Count actual pointer movement in this login session instead.
    @MainActor private static var lastPoint: NSPoint?
    @MainActor private static var movedAt: TimeInterval?
    @MainActor static func samplePointer() {
        let point = NSEvent.mouseLocation
        let now = ProcessInfo.processInfo.systemUptime
        if let lastPoint, lastPoint != point { movedAt = now }
        lastPoint = point
    }

    @MainActor static var idle: UInt32 {
        guard unlocked else { return .max }
        let kinds: [CGEventType] = [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown,
                                   .leftMouseDragged, .rightMouseDragged, .scrollWheel]
        let now = ProcessInfo.processInfo.systemUptime
        let pointerIdle = movedAt.map { now - $0 } ??
            CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .mouseMoved)
        let seconds = min(pointerIdle, kinds.map {
            CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0)
        }.min() ?? .infinity)
        guard seconds.isFinite, seconds >= 0 else { return .max }
        return UInt32(min(seconds * 1000, Double(UInt32.max - 1)))
    }
}

/// Holds one pairing per user. Replacing or forgetting it disconnects the previous peer.
struct FollowConfig {
    var role: FollowRole
    var key: PairingKey?
    // Existing receiver installations keep their original network-only behavior.
    var smartStandalone = false
    static let off = FollowConfig(role: .standalone)
    static let url = Log.dir.appendingPathComponent("auto-follow.json")

    static func load(from file: URL = url) -> FollowConfig {
        guard let data = try? Data(contentsOf: file),
              let values = try? JSONDecoder().decode([String: String].self, from: data),
              let role = FollowRole(rawValue: values["role"] ?? ""), role != .standalone,
              let key = PairingKey(code: values["key"] ?? "") else { return .off }
        return FollowConfig(role: role, key: key,
                            smartStandalone: role == .receiver && values["smartStandalone"] == "1")
    }

    func save(to file: URL = url) throws {
        let fm = FileManager.default
        guard role != .standalone, let key else {
            if fm.fileExists(atPath: file.path) { try fm.removeItem(at: file) }
            return
        }
        let data = try JSONEncoder().encode([
            "role": role.rawValue, "key": key.code,
            "smartStandalone": role == .receiver && smartStandalone ? "1" : "0"
        ])
        let temp = file.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        guard fm.createFile(atPath: temp.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        guard rename(temp.path, file.path) == 0 else {
            try? fm.removeItem(at: temp)
            throw CocoaError(.fileWriteUnknown)
        }
    }
}
