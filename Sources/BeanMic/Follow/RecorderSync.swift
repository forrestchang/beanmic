// SPDX-License-Identifier: Apache-2.0
import Foundation

enum SerialReceipt: UInt8 {
    case saved = 1, localOverride, cleared
}

/// Keep a manual selection independent of the paired host. The Bluetooth UUID
/// always belongs to this Mac and is never imported from the other computer.
struct RecorderPreferences {
    private let defaults: UserDefaults
    private let service: String?
    private static let cache = "pairedHostRecorder"

    init(config: FollowConfig, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        service = config.role == .receiver ? config.key?.service : nil
    }

    var local: String? {
        defaults.string(forKey: RecorderIdentity.preference).flatMap(RecorderIdentity.normalized)
    }
    var syncEnabled: Bool {
        service != nil && !defaults.bool(forKey: "disableHostRecorderSync")
    }
    var remote: String? {
        guard syncEnabled, let service,
              let saved = defaults.dictionary(forKey: Self.cache) as? [String:String],
              saved["service"] == service, let value = saved["serial"] else { return nil }
        return RecorderIdentity.normalized(value)
    }
    var selected: String? { local ?? remote }
    var receipt: SerialReceipt {
        guard let remote else { return .cleared }
        return local == nil || local == remote ? .saved : .localOverride
    }

    func receive(_ serial: String?) -> SerialReceipt? {
        guard syncEnabled, let service else { return nil }
        if let serial {
            guard let normalized = RecorderIdentity.normalized(serial) else { return nil }
            if remote != normalized {
                defaults.set(["service":service, "serial":normalized], forKey: Self.cache)
            }
        } else { clearRemote() }
        return receipt
    }

    func clearRemote() { defaults.removeObject(forKey: Self.cache) }

    func setSyncEnabled(_ enabled: Bool) {
        guard service != nil else { return }
        defaults.set(!enabled, forKey: "disableHostRecorderSync")
        if !enabled { clearRemote() }
    }

    func forgetLocal() { defaults.removeObject(forKey: RecorderIdentity.preference) }
}
