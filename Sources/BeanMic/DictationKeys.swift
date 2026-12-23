// SPDX-License-Identifier: Apache-2.0

import AppKit
import Carbon

/// Keep only the modifier gesture and the key whose matching release is due.
/// No text, key history or pointer coordinates are forwarded to the peer.
struct DictationGesture {
    enum Action: Equatable { case pass, suppress, commit, local, remote }
    private var swallowed: CGKeyCode?
    private var pendingCommit = false
    private var left = Set<CGKeyCode>()
    private var dirty = false
    private var remote: Bool?
    private static let option = CGKeyCode(kVK_Option), command = CGKeyCode(kVK_Command)
    private static let modifiers: CGEventFlags = [.maskAlternate, .maskCommand, .maskControl, .maskShift, .maskSecondaryFn]

    mutating func ended() { pendingCommit = false }

    // ANSI/ISO letters, digits, punctuation, space and printable keypad keys.
    static func printable(_ key: CGKeyCode) -> Bool {
        switch Int(key) {
        case 0...35, 37...47, 49...50, 65, 67, 69, 75, 78, 81...89, 91...95: return true
        default: return false
        }
    }

    mutating func handle(_ type: CGEventType, key: CGKeyCode, flags: CGEventFlags,
                         repeatKey: Bool, listening: Bool, preferRemote: () -> Bool) -> Action {
        if type == .keyUp {
            guard swallowed == key else { return .pass }
            swallowed = nil
            return .suppress
        }
        let mods = flags.intersection(Self.modifiers)
        if type == .keyDown {
            if !left.isEmpty { dirty = true }
            if swallowed == key && repeatKey { return .suppress }
            guard listening, !pendingCommit, mods.isEmpty, !repeatKey, Self.printable(key) else { return .pass }
            pendingCommit = true
            swallowed = key
            return .commit
        }
        if type == .leftMouseDown || type == .rightMouseDown || type == .otherMouseDown {
            if !left.isEmpty { dirty = true }
            return .pass
        }
        guard type == .flagsChanged else { return .pass }
        guard key == Self.option || key == Self.command else {
            if mods.isEmpty {
                left.removeAll()
                remote = nil
                dirty = false
            } else if !left.isEmpty { dirty = true }
            return .pass
        }
        if mods.contains(key == Self.option ? .maskAlternate : .maskCommand) {
            if left.isEmpty && mods != [.maskAlternate, .maskCommand] { dirty = false }
            left.insert(key)
        } else {
            left.remove(key)
        }
        if mods.isEmpty {
            let choice = dirty ? nil : remote
            left.removeAll()
            dirty = false
            remote = nil
            return choice.map { $0 ? .remote : .local } ?? .pass
        }
        if !mods.subtracting([.maskAlternate, .maskCommand]).isEmpty { dirty = true }
        if !dirty, left.count == 2, mods == [.maskAlternate, .maskCommand] {
            remote = preferRemote()
            // Hide the completing flagsChanged from the source IME. Actual
            // keyDown events still carry both flags for e.g. Option-Cmd-Esc.
            if remote == true { return .suppress }
        }
        return .pass
    }
}

/// Either the microphone or the final modifier release can arrive first.
/// Report a late match once, on the next positive Core Audio sample.
struct DictationStart {
    private(set) var listening = false
    private var pendingUntil: TimeInterval?
    private var unmatchedUntil: TimeInterval?

    mutating func shortcut(now: TimeInterval) {
        if !listening || (unmatchedUntil ?? 0) > now { pendingUntil = now + 1.5 }
    }

    mutating func observe(_ active: Bool, now: TimeInterval) -> Bool? {
        let manual = active && (pendingUntil ?? 0) > now
        guard active != listening || manual else { return nil }
        listening = active
        pendingUntil = nil
        unmatchedUntil = active && !manual ? now + 1.5 : nil
        return manual
    }
}

@MainActor
final class DictationKeys {
    var unifiedRequest: (() -> Void)?
    var unifiedCommit: (() -> Void)?
    var remoteListening: () -> Bool = { false }
    var enabled: Bool { tap != nil }
    var preferRemote: () -> Bool = { false }
    var onRemoteShortcut: () -> Void = {}
    var onListening: (Bool, Bool) -> Void = { _, _ in }
    private var tap: CFMachPort?
    private var timer: DispatchSourceTimer?
    private var gesture = DictationGesture()
    private var detection = DictationStart()
    private var listening: Bool { detection.listening }
    private var lastSample: TimeInterval = 0
    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    func start() {
        guard tap == nil else { return }
        let mask = [CGEventType.flagsChanged, .keyDown, .keyUp, .leftMouseDown, .rightMouseDown, .otherMouseDown].reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
        guard let port = CGEvent.tapCreate(tap: .cghidEventTap, place: .headInsertEventTap,
            options: .defaultTap, eventsOfInterest: mask, callback: { _, type, event, context in
                let owner = Unmanaged<DictationKeys>.fromOpaque(context!).takeUnretainedValue()
                let consume = MainActor.assumeIsolated { owner.consume(type, event) }
                return consume ? nil : Unmanaged.passUnretained(event)
            }, userInfo: Unmanaged.passUnretained(self).toOpaque()) else {
            Log.write("听写按键监听失败，请检查辅助功能权限")
            return
        }
        tap = port
        let source = CFMachPortCreateRunLoopSource(nil, port, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
        let poll = DispatchSource.makeTimerSource(queue: .main)
        poll.schedule(deadline: .now(), repeating: .milliseconds(100), leeway: .milliseconds(10))
        poll.setEventHandler { [weak self] in self?.sample() }
        timer = poll
        poll.resume()
        Log.write("听写按键监听已启用")
    }

    func stop() {
        timer?.cancel()
        timer = nil
        if let tap { CFMachPortInvalidate(tap) }
        tap = nil
        gesture = DictationGesture()
        detection = DictationStart()
    }

    private func sample() {
        guard let active = DictationShortcut.isListening else { return }
        lastSample = now
        guard let manual = detection.observe(active, now: lastSample) else { return }
        if !active { gesture.ended() }
        onListening(active, manual)
    }

    private func consume(_ type: CGEventType, _ event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            gesture = DictationGesture()
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return false
        }
        guard event.getIntegerValueField(.eventSourceUserData) != HotkeyManager.syntheticTag else { return false }
        if type == .leftMouseDown || type == .rightMouseDown || type == .otherMouseDown {
            _ = gesture.handle(type, key: 0, flags: event.flags, repeatKey: false, listening: false, preferRemote: { false })
            return false
        }
        let key = CGKeyCode(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode))
        let unified = unifiedRequest != nil
        let remoteSpace = unified && key == CGKeyCode(kVK_Space) && remoteListening()
        let action = gesture.handle(type, key: key, flags: event.flags,
            repeatKey: event.getIntegerValueField(.keyboardEventAutorepeat) != 0,
            listening: (remoteSpace || (listening && now - lastSample < 0.25)) && !IsSecureEventInputEnabled(),
            preferRemote: unified ? { false } : preferRemote)
        switch action {
        case .pass: return false
        case .suppress: return true
        case .local:
            if let unifiedRequest {
                if !IsSecureEventInputEnabled() { DispatchQueue.main.async { unifiedRequest() } }
                return false
            }
            detection.shortcut(now: now)
            return false
        case .remote:
            onRemoteShortcut()
            return false
        case .commit:
            if let unifiedCommit {
                DispatchQueue.main.async { unifiedCommit() }
                DispatchQueue.main.asyncAfter(deadline: .now()+0.75) { [weak self] in self?.gesture.ended() }
                return true
            }
            // Never toggle a closed IME back on. Do Core Audio work outside the HID callback.
            let flags = event.flags
            DispatchQueue.main.async { [weak self] in
                guard let self, self.tap != nil else { return }
                guard self.listening, MacActivity.unlocked, DictationShortcut.isListening == true,
                      DictationShortcut.commit(plainKeyFlags: flags) else {
                    self.gesture.ended()
                    return
                }
                // If the input method did not accept the chord, let the user retry.
                // Never retry automatically, as that can reopen the IME.
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                    self?.gesture.ended()
                }
            }
            return true
        }
    }
}
