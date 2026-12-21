// SPDX-License-Identifier: Apache-2.0

import ApplicationServices
import Carbon
import CoreGraphics
import Foundation

enum ShortcutMode: String, CaseIterable {
    case none = "none"
    case fn = "fn"
    case weType = "wetype_left_option_command"
    case optionSpace = "option_space"
    case controlSpace = "control_space"
    case custom = "custom"

    var supportsFnSync: Bool { self != .none && self != .weType }

    var label: String {
        switch self {
        case .fn: return "fn（单击开关）"
        case .weType: return "左 ⌥ + 左 ⌘（微信输入法）"
        case .optionSpace: return "⌥ Space"
        case .controlSpace: return "⌃ Space"
        case .custom: return "自定义快捷键…"
        case .none: return "仅麦克风（不触发快捷键）"
        }
    }
}

final class HotkeyManager {
    static let syntheticTag: Int64 = 0x4245_414E // "BEAN"

    var onPhysicalFnTap: (() -> Void)?

    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var fnDownAt: Date?
    private var fnDirty = false

    static var isAccessibilityTrusted: Bool {
        AXIsProcessTrusted()
    }

    static func requestAccessibilityPrompt() {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
    }

    func trigger(_ mode: ShortcutMode, custom: CustomShortcut?) {
        guard mode != .none else { return }
        guard Self.isAccessibilityTrusted else {
            Log.write("未授予辅助功能权限，无法发送快捷键 \(mode.rawValue)")
            return
        }

        switch mode {
        case .fn:
            sendModifierTap(CGKeyCode(kVK_Function), flags: .maskSecondaryFn)
        case .weType:
            WeTypeShortcut.send()
        case .optionSpace:
            sendCombo(keyCode: CGKeyCode(kVK_Space), flags: .maskAlternate)
        case .controlSpace:
            sendCombo(keyCode: CGKeyCode(kVK_Space), flags: .maskControl)
        case .custom:
            if let custom { sendCustomTap(custom) }
        case .none:
            break
        }
    }

    private func postKey(_ code: CGKeyCode, down: Bool, flags: CGEventFlags, modifier: Bool = false) {
        let source = CGEventSource(stateID: .hidSystemState)
        guard let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down) else { return }
        if modifier { event.type = .flagsChanged }
        event.flags = flags
        event.setIntegerValueField(.eventSourceUserData, value: Self.syntheticTag)
        event.post(tap: .cghidEventTap)
    }

    private func sendModifierTap(_ code: CGKeyCode, flags: CGEventFlags) {
        postKey(code, down: true, flags: flags, modifier: true)
        DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + 0.02) {
            self.postKey(code, down: false, flags: [], modifier: true)
            if code == kVK_Function { Log.write("已触发快捷键：fn") }
        }
    }

    private func sendCombo(keyCode: CGKeyCode, flags: CGEventFlags, modifier: CGKeyCode? = nil) {
        postKey(keyCode, down: true, flags: flags)
        DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + 0.05) {
            self.postKey(keyCode, down: false, flags: flags)
            if let modifier {
                self.postKey(modifier, down: false, flags: [], modifier: true)
            }
            Log.write("已触发组合快捷键：keyCode=\(keyCode)")
        }
    }

    private func sendCustomTap(_ shortcut: CustomShortcut) {
        let flags = shortcut.cgFlags
        if shortcut.isModifierOnly {
            sendModifierTap(shortcut.keyCode, flags: flags)
        } else if let modifier = CustomShortcut.primaryModifierKeyCode(for: flags) {
            // 先按修饰键，再点按主键，最后释放修饰键（包括 Fn）。
            postKey(modifier, down: true, flags: flags, modifier: true)
            DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + 0.02) {
                self.sendCombo(keyCode: shortcut.keyCode, flags: flags, modifier: modifier)
            }
        } else {
            sendCombo(keyCode: shortcut.keyCode, flags: flags)
        }
    }

    // MARK: 被动监听实体键盘 fn 单击（用于在合盖外接键盘上按 fn 时也能同步拉起录音豆）

    func startFnWatcher() {
        guard eventTap == nil else { return }
        guard Self.isAccessibilityTrusted else {
            Log.write("辅助功能未授权，暂不启动键盘 fn 监听")
            return
        }
        let mask: CGEventMask = (1 << CGEventType.flagsChanged.rawValue) | (1 << CGEventType.keyDown.rawValue)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .tailAppendEventTap,
            options: .listenOnly,
            eventsOfInterest: mask,
            callback: { _, type, event, refcon -> Unmanaged<CGEvent>? in
                guard let refcon else { return Unmanaged.passUnretained(event) }
                let mgr = Unmanaged<HotkeyManager>.fromOpaque(refcon).takeUnretainedValue()
                mgr.handleEvent(type: type, event: event)
                return Unmanaged.passUnretained(event)
            },
            userInfo: refcon
        ) else {
            Log.write("创建键盘 fn 监听失败")
            return
        }
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        eventTap = tap
        runLoopSource = source
        Log.write("已启动键盘 fn 同步监听")
    }

    func stopFnWatcher() {
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
        }
        if let src = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), src, .commonModes)
        }
        eventTap = nil
        runLoopSource = nil
        fnDownAt = nil
        fnDirty = false
    }

    private func handleEvent(type: CGEventType, event: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = eventTap { CGEvent.tapEnable(tap: tap, enable: true) }
            return
        }
        // 忽略我们自己发出的合成事件，杜绝死循环
        if event.getIntegerValueField(.eventSourceUserData) == Self.syntheticTag {
            return
        }
        if type == .keyDown {
            if fnDownAt != nil { fnDirty = true }
            return
        }
        guard type == .flagsChanged else { return }

        let flags = event.flags
        let fnPressed = flags.contains(.maskSecondaryFn)
        let otherMods: CGEventFlags = [.maskCommand, .maskControl, .maskAlternate, .maskShift]
        let hasOtherMod = !flags.intersection(otherMods).isEmpty

        if fnPressed {
            if hasOtherMod {
                fnDirty = true
            } else if fnDownAt == nil {
                fnDownAt = Date()
                fnDirty = false
            }
        } else if let downAt = fnDownAt {
            let elapsed = Date().timeIntervalSince(downAt)
            let wasClean = !fnDirty && !hasOtherMod && elapsed >= 0.01 && elapsed <= 0.65
            fnDownAt = nil
            fnDirty = false
            if wasClean {
                DispatchQueue.main.async { [weak self] in
                    self?.onPhysicalFnTap?()
                }
            }
        }
    }
}
