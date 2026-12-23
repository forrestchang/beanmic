// SPDX-License-Identifier: Apache-2.0
import AppKit
import Carbon
import IOKit.hidsystem

enum InternalTrigger: UInt8, CaseIterable {
    case legacy = 0, nine = 3, eight = 4

    static let preference = "dictationTrigger"
    static var current: Self {
        Self(rawValue: UInt8(clamping: UserDefaults.standard.integer(forKey: preference))) ?? .legacy
    }
    var title: String {
        switch self {
        case .legacy: return "兼容模式 · 左 ⌥ + 左 ⌘"
        case .nine: return "⌃ ⇧ 9"
        case .eight: return "⌃ ⇧ 8"
        }
    }
    var key: Int {
        switch self {
        case .legacy: return kVK_Command
        case .nine: return kVK_ANSI_9
        case .eight: return kVK_ANSI_8
        }
    }
    func events(source: CGEventSource, base: CGEventFlags) -> [CGEvent] {
        if self == .legacy { return WeTypeShortcut.events(source: source, base: base) }
        let ctrl = base.union([.maskControl, CGEventFlags(rawValue: UInt64(NX_DEVICELCTLKEYMASK))])
        let both = ctrl.union([.maskShift, CGEventFlags(rawValue: UInt64(NX_DEVICELSHIFTKEYMASK))])
        let steps: [(Int, CGEventType, CGEventFlags)]
        steps = [(kVK_Control,.flagsChanged,ctrl), (kVK_Shift,.flagsChanged,both),
                     (key,.keyDown,both), (key,.keyUp,both),
                     (kVK_Shift,.flagsChanged,ctrl), (kVK_Control,.flagsChanged,base)]
        return steps.compactMap { code, type, flags in
            guard let event = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(code), keyDown: type != .keyUp) else { return nil }
            event.type = type
            event.flags = flags
            event.setIntegerValueField(.eventSourceUserData, value: HotkeyManager.syntheticTag)
            return event
        }
    }
}
