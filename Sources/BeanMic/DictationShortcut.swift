// SPDX-License-Identifier: Apache-2.0

import AppKit
import Carbon
import IOKit.hidsystem

/// Toggle a single input method, never inject text or Return.
struct DictationShortcut {
    private var startedHere = false
    private let listening: () -> Bool?
    private let post: (DictationRoute.Intent) -> Bool

    init(listening: @escaping () -> Bool? = { DictationShortcut.isListening },
         post: @escaping (DictationRoute.Intent) -> Bool = DictationShortcut.send) {
        self.listening = listening
        self.post = post
    }

    // 没有进程音频状态时按成对的开始和停止事件工作。
    mutating func start() {
        guard !startedHere, listening() != true else { return }
        startedHere = post(.start)
    }

    mutating func finish() {
        guard startedHere else { return }
        startedHere = false
        // 用户可能已用键盘结束输入，此时再次发送组合键会开启新的听写。
        guard listening() != false else { return }
        _ = post(.finish)
    }

    mutating func observeListening(_ active: Bool) {
        startedHere = active
    }

    // All routing runs on the main run loop, outside the event tap.
    private static var route = DictationRoute()
    private static var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    static var isListening: Bool? {
        let provider = route.owner ?? DictationProvider.current
        guard let provider else { return false }
        let active = provider.isListening
        route.observe(provider, active: active, now: now)
        return active
    }

    static func events(source: CGEventSource, base: CGEventFlags) -> [CGEvent] {
        let option = CGKeyCode(kVK_Option), command = CGKeyCode(kVK_Command)
        let optFlags = base.union([.maskAlternate, CGEventFlags(rawValue: UInt64(NX_DEVICELALTKEYMASK))])
        let both = optFlags.union([.maskCommand, CGEventFlags(rawValue: UInt64(NX_DEVICELCMDKEYMASK))])
        let steps = [(option, true, optFlags), (command, true, both),
                     (command, false, optFlags), (option, false, base)]
        return steps.compactMap { key, pressed, flags in
            guard let event = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: pressed)
                else { return nil }
            event.type = .flagsChanged
            event.flags = flags
            event.setIntegerValueField(.eventSourceUserData, value: HotkeyManager.syntheticTag)
            return event
        }
    }

    private static let queue = DispatchQueue(label: "BeanMic.DictationChord", qos: .userInteractive)

    @discardableResult
    static func send(_ intent: DictationRoute.Intent = .toggle) -> Bool {
        postChord(base: CGEventSource.flagsState(.combinedSessionState), intent: intent)
    }

    // A swallowed keyDown never updates the combined session state. An IME
    // can have swallowed the preceding Cmd release there too. Use the flags
    // from the actual plain key, retaining Caps Lock but no key-specific bits.
    static func commitBase(for flags: CGEventFlags) -> CGEventFlags? {
        guard flags.intersection([.maskAlternate, .maskCommand, .maskControl, .maskShift, .maskSecondaryFn]).isEmpty
            else { return nil }
        return flags.intersection(.maskAlphaShift)
    }

    static func commit(plainKeyFlags: CGEventFlags, intent: DictationRoute.Intent = .finish) -> Bool {
        guard let base = commitBase(for: plainKeyFlags) else { return false }
        return postChord(base: base, intent: intent)
    }

    private static func postChord(base: CGEventFlags, intent: DictationRoute.Intent) -> Bool {
        guard HotkeyManager.isAccessibilityTrusted else {
            Log.write("语音快捷键需要在系统设置中授权 BeanMic 辅助功能")
            return false
        }
        guard base.intersection([.maskAlternate, .maskCommand, .maskControl, .maskShift, .maskSecondaryFn]).isEmpty,
              let source = CGEventSource(stateID: .hidSystemState) else {
            Log.write("已有修饰键按下或无法创建事件源，跳过语音快捷键")
            return false
        }
        let trigger = InternalTrigger.current
        let current = DictationProvider.current
        guard let target = route.owner ?? current, target.running else {
            Log.write("请先切换到微信输入法或豆包输入法")
            return false
        }
        let active = target.isListening
        let otherBusy = DictationProvider.allCases.contains { $0 != target && $0.isListening != false }
        guard route.permits(intent, selected: current, active: active, otherBusy: otherBusy,
                            legacy: trigger == .legacy, now: now) else { return false }
        let chord = trigger.events(source: source, base: base, provider: target)
        guard chord.count == (trigger == .legacy ? 4 : 6) else { return false }
        route.posted(target, stopping: active == true, now: now)
        queue.async {
            let delays = trigger == .legacy ? [0.0, 0.025, 0.075, 0.025] : Array(repeating: 0.035, count: 6)
            for (event, delay) in zip(chord, delays) {
                if delay > 0 { Thread.sleep(forTimeInterval: delay) }
                event.timestamp = DispatchTime.now().uptimeNanoseconds
                event.post(tap: .cghidEventTap)
            }
            Log.write("已发送\(target.name(.chinese))语音快捷键：\(trigger.title(for: target))")
        }
        return true
    }
}
