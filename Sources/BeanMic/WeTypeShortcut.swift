// SPDX-License-Identifier: Apache-2.0

import AppKit
import Carbon
import CoreAudio
import IOKit.hidsystem

/// 微信输入法「启动语音输入」区分左右修饰键。不能加空格，否则可能触发其他应用。
struct WeTypeShortcut {
    private var startedHere = false
    private let listening: () -> Bool?
    private let post: () -> Bool

    init(listening: @escaping () -> Bool? = { WeTypeShortcut.isListening },
         post: @escaping () -> Bool = WeTypeShortcut.send) {
        self.listening = listening
        self.post = post
    }

    // 没有进程音频状态时按成对的开始和停止事件工作。
    mutating func start() {
        guard !startedHere, listening() != true else { return }
        startedHere = post()
    }

    mutating func finish() {
        guard startedHere else { return }
        startedHere = false
        // 用户可能已用键盘结束输入，此时再次发送组合键会开启新的听写。
        guard listening() != false else { return }
        _ = post()
    }

    mutating func observeListening(_ active: Bool) {
        startedHere = active
    }

    private static let bundleID = "com.tencent.inputmethod.wetype"

    // 只查询微信输入法是否正在使用麦克风，不读取它的音频或文本。
    static var isListening: Bool? {
        guard #available(macOS 14.2, *) else { return nil }
        let apps = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
        guard !apps.isEmpty else { return false }
        for app in apps {
            var pid = app.processIdentifier
            var proc = AudioObjectID(kAudioObjectUnknown)
            var size = UInt32(MemoryLayout.size(ofValue: proc))
            var address = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
                mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address,
                UInt32(MemoryLayout<pid_t>.size), &pid, &size, &proc) == noErr else { return nil }
            guard proc != kAudioObjectUnknown else { continue }
            address.mSelector = kAudioProcessPropertyIsRunningInput
            var active: UInt32 = 0
            guard AudioObjectGetPropertyData(proc, &address, 0, nil, &size, &active) == noErr else { return nil }
            if active != 0 { return true }
        }
        return false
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

    private static let queue = DispatchQueue(label: "BeanMic.WeTypeChord", qos: .userInteractive)

    @discardableResult
    static func send() -> Bool {
        postChord(base: CGEventSource.flagsState(.combinedSessionState))
    }

    // A swallowed keyDown never updates the combined session state. WeType
    // can have swallowed the preceding Cmd release there too. Use the flags
    // from the actual plain key, retaining Caps Lock but no key-specific bits.
    static func commitBase(for flags: CGEventFlags) -> CGEventFlags? {
        guard flags.intersection([.maskAlternate, .maskCommand, .maskControl, .maskShift, .maskSecondaryFn]).isEmpty
            else { return nil }
        return flags.intersection(.maskAlphaShift)
    }

    static func commit(plainKeyFlags: CGEventFlags) -> Bool {
        guard let base = commitBase(for: plainKeyFlags) else { return false }
        return postChord(base: base)
    }

    private static func postChord(base: CGEventFlags) -> Bool {
        guard HotkeyManager.isAccessibilityTrusted else {
            Log.write("微信快捷键需要在系统设置中授权 BeanMic 辅助功能")
            return false
        }
        guard base.intersection([.maskAlternate, .maskCommand, .maskControl, .maskShift, .maskSecondaryFn]).isEmpty,
              let source = CGEventSource(stateID: .hidSystemState) else {
            Log.write("已有修饰键按下或无法创建事件源，跳过微信快捷键")
            return false
        }
        let trigger = InternalTrigger.current
        let chord = trigger.events(source: source, base: base)
        guard chord.count == (trigger == .legacy ? 4 : 6) else { return false }
        queue.async {
            let delays = trigger == .legacy ? [0.0, 0.025, 0.075, 0.025] : Array(repeating: 0.035, count: 6)
            for (event, delay) in zip(chord, delays) {
                if delay > 0 { Thread.sleep(forTimeInterval: delay) }
                event.timestamp = DispatchTime.now().uptimeNanoseconds
                event.post(tap: .cghidEventTap)
            }
            Log.write("已发送微信语音快捷键：\(trigger.title)")
        }
        return true
    }
}
