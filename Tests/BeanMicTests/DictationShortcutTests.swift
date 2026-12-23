// SPDX-License-Identifier: Apache-2.0

import Testing
import Carbon
import IOKit.hidsystem
@testable import BeanMic

@Test func weTypeLeftModifiersOnly() throws {
    let source = try #require(CGEventSource(stateID: .privateState))
    let base: CGEventFlags = .maskAlphaShift
    let chord = DictationShortcut.events(source: source, base: base)
    #expect(chord.count == 4)
    #expect(chord.allSatisfy { $0.type == .flagsChanged })
    #expect(chord.map { $0.getIntegerValueField(.keyboardEventKeycode) } == [58, 55, 55, 58])
    #expect(chord.allSatisfy { $0.getIntegerValueField(.eventSourceUserData) == HotkeyManager.syntheticTag })
    let opt = base.rawValue | CGEventFlags.maskAlternate.rawValue | UInt64(NX_DEVICELALTKEYMASK)
    let both = opt | CGEventFlags.maskCommand.rawValue | UInt64(NX_DEVICELCMDKEYMASK)
    #expect(chord.map { $0.flags.rawValue } == [opt, both, opt, base.rawValue])
}

@Test func weTypePairsOnlyItsOwnStartsAndStops() {
    var listening: Bool? = false
    var count = 0
    var shortcut = DictationShortcut(listening: { listening }, post: { _ in count += 1; return true })
    shortcut.finish() // A recording that predates BeanMic.
    #expect(count == 0)
    shortcut.start()
    shortcut.start()
    #expect(count == 1)
    listening = true
    shortcut.finish()
    shortcut.finish()
    #expect(count == 2)
    shortcut.start() // WeType already listening independently.
    shortcut.finish()
    #expect(count == 2)
    listening = nil // No per-process audio status available.
    shortcut.start()
    shortcut.finish()
    #expect(count == 4)
}

@Test func weTypeDoesNotRestartAfterManualStopOrFailedStart() {
    var count = 0
    var shortcut = DictationShortcut(listening: { false }, post: { _ in count += 1; return true })
    shortcut.start()
    shortcut.finish() // Already stopped with the keyboard.
    #expect(count == 1)
    var denied = DictationShortcut(listening: { nil }, post: { _ in count += 1; return false })
    denied.start()
    denied.finish()
    #expect(count == 2)
}

@Test func swallowOnlyFirstOrdinaryKeyAndItsRepeats() {
    var keys = DictationGesture()
    func press(_ key: Int, flags: CGEventFlags = [], active: Bool = true, repeated: Bool = false) -> DictationGesture.Action {
        keys.handle(.keyDown, key: CGKeyCode(key), flags: flags, repeatKey: repeated,
                    listening: active, preferRemote: { false })
    }
    #expect(press(kVK_ANSI_A, active: false) == .pass)
    #expect(press(kVK_ANSI_A, flags: .maskCommand) == .pass)
    #expect(press(kVK_ANSI_A, repeated: true) == .pass)
    for code in [kVK_Return, kVK_Escape, kVK_Tab, kVK_Delete, kVK_LeftArrow, kVK_F1] {
        #expect(press(code) == .pass)
    }
    #expect(press(kVK_Space) == .commit)
    #expect(press(kVK_Space, repeated: true) == .suppress)
    #expect(press(kVK_ANSI_B) == .pass)
    keys.ended()
    #expect(press(kVK_Space, active: false, repeated: true) == .suppress)
    #expect(keys.handle(.keyUp, key: CGKeyCode(kVK_Space), flags: [], repeatKey: false,
                        listening: false, preferRemote: { false }) == .suppress)
    #expect(press(kVK_ANSI_B) == .commit)
}

@Test func universalControlChordIsRoutedOnceAndShortcutsArePreserved() {
    for remote in [false, true] {
        var keys = DictationGesture()
        func step(_ key: Int, _ flags: CGEventFlags, _ type: CGEventType = .flagsChanged) -> DictationGesture.Action {
            keys.handle(type, key: CGKeyCode(key), flags: flags, repeatKey: false,
                        listening: false, preferRemote: { remote })
        }
        #expect(step(kVK_Command, .maskCommand) == .pass)
        #expect(step(kVK_Option, [.maskCommand, .maskAlternate]) == (remote ? .suppress : .pass))
        #expect(step(kVK_Option, .maskCommand) == .pass)
        #expect(step(kVK_Command, []) == (remote ? .remote : .local))
        #expect(step(kVK_Option, .maskAlternate) == .pass)
        _ = step(kVK_Command, [.maskCommand, .maskAlternate])
        #expect(step(kVK_ANSI_I, [.maskCommand, .maskAlternate], .keyDown) == .pass)
        #expect(step(kVK_Command, .maskAlternate) == .pass)
        #expect(step(kVK_Option, []) == .pass)
        #expect(step(kVK_RightOption, .maskAlternate) == .pass)
        #expect(step(kVK_Command, [.maskCommand, .maskAlternate]) == .pass)
        #expect(step(kVK_Command, .maskAlternate) == .pass)
        #expect(step(kVK_RightOption, []) == .pass)
    }
}

@Test func spaceCommitUsesKeyEventEvenWithStaleSessionCommand() throws {
    let staleSession: CGEventFlags = [.maskCommand, CGEventFlags(rawValue: UInt64(NX_DEVICELCMDKEYMASK))]
    let spaceFlags: CGEventFlags = [.maskNonCoalesced, .maskAlphaShift]
    #expect(DictationShortcut.commitBase(for: staleSession) == nil)
    var keys = DictationGesture()
    let action = keys.handle(.keyDown, key: CGKeyCode(kVK_Space), flags: spaceFlags,
                             repeatKey: false, listening: true, preferRemote: { false })
    #expect(action == .commit)
    let base = try #require(DictationShortcut.commitBase(for: spaceFlags))
    #expect(base == .maskAlphaShift)
    let source = try #require(CGEventSource(stateID: .privateState))
    let events = DictationShortcut.events(source: source, base: base)
    #expect(events.map { $0.getIntegerValueField(.keyboardEventKeycode) } == [58, 55, 55, 58])
    #expect(events.last?.flags == .maskAlphaShift)
    for flag: CGEventFlags in [.maskCommand, .maskControl, .maskShift, .maskAlternate, .maskSecondaryFn] {
        #expect(DictationShortcut.commitBase(for: flag) == nil)
    }
}

@Test func weTypeMicCanOpenBeforeOrAfterKeyRelease() {
    var start = DictationStart()
    #expect(start.observe(true, now: 2) == false)
    start.shortcut(now: 2.2)
    #expect(start.observe(true, now: 2.3) == true)
    #expect(start.observe(true, now: 2.4) == nil)
    #expect(start.observe(false, now: 4) == false)
    start.shortcut(now: 5)
    #expect(start.observe(false, now: 5.1) == nil)
    #expect(start.observe(true, now: 5.2) == true)
    #expect(start.observe(true, now: 5.3) == nil)
}

@Test func lateReleaseCannotClaimUnrelatedListening() {
    var start = DictationStart()
    _ = start.observe(true, now: 1)
    start.shortcut(now: 4)
    #expect(start.observe(true, now: 4.1) == nil)
    _ = start.observe(false, now: 5)
    start.shortcut(now: 6)
    #expect(start.observe(true, now: 8) == false)
    start.shortcut(now: 8.1)
    #expect(start.observe(false, now: 8.2) == false)
    #expect(start.observe(true, now: 8.3) == false)
}

@Test func followOnlyRecognizedKeyboardInputSources() {
    #expect(ShortcutMode(rawValue: "wetype_left_option_command") == .dictation)
    #expect(DictationProvider(rawValue: "com.tencent.inputmethod.wetype") == .weType)
    #expect(DictationProvider(rawValue: "com.bytedance.inputmethod.doubaoime") == .doubao)
    #expect(DictationProvider(rawValue: "com.bytedance.inputmethod.doubaoime.settings") == nil)
    #expect(DictationProvider(rawValue: "com.apple.keylayout.ABC") == nil)
    for slot in [InternalTrigger.nine, .eight] {
        #expect(DictationProvider.target(for: slot, selected: nil) == nil)
        for provider in DictationProvider.allCases {
            #expect(DictationProvider.target(for: slot, selected: provider) == provider)
        }
    }
    #expect(DictationProvider.target(for: .legacy, selected: nil) == .weType)
}

@Test func distinctShortcutsAcrossBothMacsAndBothIMEs() throws {
    let source = try #require(CGEventSource(stateID: .privateState))
    var keys = Set<Int64>()
    for (slot, ime, digit) in [(InternalTrigger.nine, DictationProvider.weType, kVK_ANSI_9),
                               (.nine, .doubao, kVK_ANSI_7), (.eight, .weType, kVK_ANSI_8),
                               (.eight, .doubao, kVK_ANSI_6)] {
        let events = slot.events(source: source, base: [], provider: ime)
        #expect(events.map(\.type) == [.flagsChanged,.flagsChanged,.keyDown,.keyUp,.flagsChanged,.flagsChanged])
        #expect(events.map { Int($0.getIntegerValueField(.keyboardEventKeycode)) } ==
                [kVK_Control, kVK_Shift, digit, digit, kVK_Shift, kVK_Control])
        #expect(events.allSatisfy { $0.getIntegerValueField(.eventSourceUserData) == HotkeyManager.syntheticTag })
        #expect(events.last?.flags == [])
        keys.insert(events[2].getIntegerValueField(.keyboardEventKeycode))
    }
    #expect(keys.count == 4)
    #expect(InternalTrigger.legacy.events(source: source, base: [], provider: .doubao).isEmpty)
}

@Test func oneSentenceKeepsItsProviderThroughSourceSwitch() {
    for ime in DictationProvider.allCases {
        let next: DictationProvider = ime == .weType ? .doubao : .weType
        var route = DictationRoute()
        #expect(route.permits(.start, selected: ime, active: false, otherBusy: false, legacy: false, now: 1))
        route.posted(ime, stopping: false, now: 1)
        route.observe(ime, active: false, now: 1.1)
        #expect(!route.permits(.start, selected: next, active: false, otherBusy: false, legacy: false, now: 1.2))
        route.observe(ime, active: true, now: 1.3)
        route.observe(next, active: false, now: 2)
        #expect(route.owner == ime)
        #expect(route.permits(.finish, selected: next, active: true, otherBusy: false, legacy: false, now: 2))
        route.posted(ime, stopping: true, now: 2)
        #expect(!route.permits(.finish, selected: next, active: true, otherBusy: false, legacy: false, now: 2.1))
        route.observe(ime, active: false, now: 2.3)
        #expect(route.owner == nil)
        #expect(!route.permits(.finish, selected: next, active: false, otherBusy: false, legacy: false, now: 3))
        #expect(route.permits(.start, selected: next, active: false, otherBusy: false, legacy: false, now: 3))
    }
}

@Test func skipConflictsAndReleaseFailedStartWithoutRetry() {
    var route = DictationRoute()
    #expect(!route.permits(.start, selected: nil, active: false, otherBusy: false, legacy: false, now: 0))
    #expect(!route.permits(.start, selected: .doubao, active: false, otherBusy: true, legacy: false, now: 0))
    #expect(!route.permits(.start, selected: .weType, active: nil, otherBusy: false, legacy: false, now: 0))
    route.posted(.doubao, stopping: false, now: 1)
    route.observe(.doubao, active: false, now: 3)
    #expect(route.owner == nil)
    #expect(!route.permits(.finish, selected: .weType, active: false, otherBusy: false, legacy: false, now: 3))
}
