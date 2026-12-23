// SPDX-License-Identifier: Apache-2.0

import ApplicationServices
import Carbon
import Foundation

enum ShortcutMode: String, CaseIterable {
    case fn = "fn"
    case dictation = "wetype_left_option_command"
    case optionSpace = "option_space"
    case controlSpace = "control_space"
    case none = "none"

    var supportsFnSync: Bool { self != .none && self != .dictation }

    var label: String {
        switch self {
        case .fn: return "fn（单击开关）"
        case .dictation: return "左 ⌥ + 左 ⌘（语音输入）"
        case .optionSpace: return "⌥ Space"
        case .controlSpace: return "⌃ Space"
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

    func trigger(_ mode: ShortcutMode) {
        guard mode != .none else { return }
        guard Self.isAccessibilityTrusted else {
            Log.write("未授予辅助功能权限，无法发送快捷键 \(mode.rawValue)")
            return
        }

        switch mode {
        case .fn:
            sendFnTap()
        case .dictation:
            DictationShortcut.send()
        case .optionSpace:
            sendCombo(keyCode: CGKeyCode(kVK_Space), flags: .maskAlternate)
        case .controlSpace:
            sendCombo(keyCode: CGKeyCode(kVK_Space), flags: .maskControl)
        case .none:
            break
        }
    }

    private func sendFnTap() {
        let srcDown = CGEventSource(stateID: .hidSystemState)
        if let down = CGEvent(keyboardEventSource: srcDown, virtualKey: CGKeyCode(kVK_Function), keyDown: true) {
            down.type = .flagsChanged
            down.flags = .maskSecondaryFn
            down.setIntegerValueField(.eventSourceUserData, value: Self.syntheticTag)
            down.post(tap: .cghidEventTap)
        }
        DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + 0.02) {
            let srcUp = CGEventSource(stateID: .hidSystemState)
            if let up = CGEvent(keyboardEventSource: srcUp, virtualKey: CGKeyCode(kVK_Function), keyDown: false) {
                up.type = .flagsChanged
                up.flags = []
                up.setIntegerValueField(.eventSourceUserData, value: Self.syntheticTag)
                up.post(tap: .cghidEventTap)
            }
            Log.write("已触发快捷键：fn")
        }
    }

    private func sendCombo(keyCode: CGKeyCode, flags: CGEventFlags) {
        let src = CGEventSource(stateID: .hidSystemState)
        if let down = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: true) {
            down.flags = flags
            down.setIntegerValueField(.eventSourceUserData, value: Self.syntheticTag)
            down.post(tap: .cghidEventTap)
        }
        DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + 0.05) {
            let srcUp = CGEventSource(stateID: .hidSystemState)
            if let up = CGEvent(keyboardEventSource: srcUp, virtualKey: keyCode, keyDown: false) {
                up.flags = flags
                up.setIntegerValueField(.eventSourceUserData, value: Self.syntheticTag)
                up.post(tap: .cghidEventTap)
            }
            Log.write("已触发组合快捷键：keyCode=\(keyCode)")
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
