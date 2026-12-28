// SPDX-License-Identifier: Apache-2.0

import CoreGraphics
import Foundation

/// macOS 设备相关修饰键位（区分左右修饰键，微信输入法等会按左右匹配快捷键）
enum ShortcutDeviceBits {
    static let rightShift: UInt64 = 0x0004
    static let rightCommand: UInt64 = 0x0010
    static let rightOption: UInt64 = 0x0040
    static let rightControl: UInt64 = 0x2000
}

/// 录音豆侧键绑定的 Mac 快捷键。
struct CustomShortcut: Codable, Equatable {
    /// 触发键的虚拟键码（修饰键单独成键时为 54…63，如 60 = 右 Shift、63 = Fn）
    let keyCode: UInt16
    /// 按下时的 CGEventFlags rawValue（含区分左右修饰键的低 16 位）
    let flags: UInt64

    static let defaultsKey = "customShortcut"

    /// 修饰键键码：右⌘ 54、左⌘ 55、左⇧ 56、⇪ 57、左⌥ 58、左⌃ 59、右⇧ 60、右⌥ 61、右⌃ 62、Fn 63
    static let modifierKeyCodes: Set<UInt16> = [54, 55, 56, 57, 58, 59, 60, 61, 62, 63]

    var isModifierOnly: Bool { Self.modifierKeyCodes.contains(keyCode) }
    var cgFlags: CGEventFlags { CGEventFlags(rawValue: flags) }

    static func load() -> CustomShortcut? {
        guard let data = UserDefaults.standard.data(forKey: defaultsKey),
              let c = try? JSONDecoder().decode(CustomShortcut.self, from: data) else { return nil }
        return c
    }

    func save() {
        if let data = try? JSONEncoder().encode(self) {
            UserDefaults.standard.set(data, forKey: Self.defaultsKey)
        }
    }

    /// 保留标准修饰键位 + 低 16 位设备相关位（忽略大小写锁定等状态位）
    static func sanitize(_ raw: UInt64) -> UInt64 {
        let mask = CGEventFlags.maskShift.rawValue
            | CGEventFlags.maskControl.rawValue
            | CGEventFlags.maskAlternate.rawValue
            | CGEventFlags.maskCommand.rawValue
            | CGEventFlags.maskSecondaryFn.rawValue
            | 0xFFFF
        return raw & mask
    }

    /// 修饰键对应的设备无关标志位
    static func modifierFlagMask(for keyCode: UInt16) -> UInt64? {
        switch keyCode {
        case 54, 55: return CGEventFlags.maskCommand.rawValue
        case 56, 60: return CGEventFlags.maskShift.rawValue
        case 57: return CGEventFlags.maskAlphaShift.rawValue
        case 58, 61: return CGEventFlags.maskAlternate.rawValue
        case 59, 62: return CGEventFlags.maskControl.rawValue
        case 63: return CGEventFlags.maskSecondaryFn.rawValue
        default: return nil
        }
    }

    /// 组合键中用于发 flagsChanged 的代表性修饰键
    static func primaryModifierKeyCode(for flags: CGEventFlags) -> UInt16? {
        let raw = flags.rawValue
        if flags.contains(.maskSecondaryFn) { return 63 }
        if flags.contains(.maskAlternate) {
            return (raw & ShortcutDeviceBits.rightOption) != 0 ? 61 : 58
        }
        if flags.contains(.maskControl) {
            return (raw & ShortcutDeviceBits.rightControl) != 0 ? 62 : 59
        }
        if flags.contains(.maskShift) {
            return (raw & ShortcutDeviceBits.rightShift) != 0 ? 60 : 56
        }
        if flags.contains(.maskCommand) {
            return (raw & ShortcutDeviceBits.rightCommand) != 0 ? 54 : 55
        }
        return nil
    }

    static func symbol(for flags: CGEventFlags, keyCode: UInt16) -> String {
        var parts: [String] = []
        let raw = flags.rawValue
        if flags.contains(.maskSecondaryFn) { parts.append("fn") }
        if flags.contains(.maskControl) {
            parts.append((raw & ShortcutDeviceBits.rightControl) != 0 ? "右⌃" : "⌃")
        }
        if flags.contains(.maskAlternate) {
            parts.append((raw & ShortcutDeviceBits.rightOption) != 0 ? "右⌥" : "⌥")
        }
        if flags.contains(.maskCommand) {
            parts.append((raw & ShortcutDeviceBits.rightCommand) != 0 ? "右⌘" : "⌘")
        }
        if flags.contains(.maskShift) {
            parts.append((raw & ShortcutDeviceBits.rightShift) != 0 ? "右⇧" : "⇧")
        }
        if modifierKeyCodes.contains(keyCode), let modifier = modifierSymbol(for: keyCode) {
            parts.removeAll()
            parts.append(modifier)
        } else {
            parts.append(keyName(for: keyCode))
        }
        return parts.joined(separator: " ")
    }

    private static func modifierSymbol(for keyCode: UInt16) -> String? {
        switch keyCode {
        case 54: return "右⌘"
        case 55: return "⌘"
        case 56: return "⇧"
        case 57: return "⇪"
        case 58: return "⌥"
        case 59: return "⌃"
        case 60: return "右⇧"
        case 61: return "右⌥"
        case 62: return "右⌃"
        case 63: return "fn"
        default: return nil
        }
    }

    static func keyName(for keyCode: UInt16) -> String {
        switch keyCode {
        case 0: return "A"
        case 1: return "S"
        case 2: return "D"
        case 3: return "F"
        case 4: return "H"
        case 5: return "G"
        case 6: return "Z"
        case 7: return "X"
        case 8: return "C"
        case 9: return "V"
        case 11: return "B"
        case 12: return "Q"
        case 13: return "W"
        case 14: return "E"
        case 15: return "R"
        case 16: return "Y"
        case 17: return "T"
        case 18: return "1"
        case 19: return "2"
        case 20: return "3"
        case 21: return "4"
        case 22: return "6"
        case 23: return "5"
        case 24: return "="
        case 25: return "9"
        case 26: return "7"
        case 27: return "-"
        case 28: return "8"
        case 29: return "0"
        case 30: return "]"
        case 31: return "O"
        case 32: return "U"
        case 33: return "["
        case 35: return "P"
        case 36: return "↩"
        case 37: return "L"
        case 38: return "J"
        case 39: return "'"
        case 40: return "K"
        case 41: return ";"
        case 42: return "\\"
        case 43: return ","
        case 44: return "/"
        case 45: return "N"
        case 46: return "M"
        case 47: return "."
        case 48: return "⇥"
        case 49: return "Space"
        case 50: return "`"
        case 51: return "⌫"
        case 53: return "⎋"
        case 96: return "F5"
        case 97: return "F6"
        case 98: return "F7"
        case 99: return "F3"
        case 100: return "F8"
        case 101: return "F9"
        case 103: return "F11"
        case 109: return "F10"
        case 111: return "F12"
        case 117: return "⌦"
        case 118: return "F4"
        case 120: return "F2"
        case 122: return "F1"
        case 123: return "←"
        case 124: return "→"
        case 125: return "↓"
        case 126: return "↑"
        default: return "键\(keyCode)"
        }
    }

    var displayName: String {
        Self.symbol(for: cgFlags, keyCode: keyCode)
    }
}
