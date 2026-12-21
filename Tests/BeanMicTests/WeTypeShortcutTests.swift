// SPDX-License-Identifier: Apache-2.0

import Testing
import Carbon
import IOKit.hidsystem
@testable import BeanMic

@Test func weTypeLeftModifiersOnly() throws {
    let source = try #require(CGEventSource(stateID: .privateState))
    let base: CGEventFlags = .maskAlphaShift
    let chord = WeTypeShortcut.events(source: source, base: base)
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
    var shortcut = WeTypeShortcut(listening: { listening }, post: { count += 1; return true })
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
    var shortcut = WeTypeShortcut(listening: { false }, post: { count += 1; return true })
    shortcut.start()
    shortcut.finish() // Already stopped with the keyboard.
    #expect(count == 1)
    var denied = WeTypeShortcut(listening: { nil }, post: { count += 1; return false })
    denied.start()
    denied.finish()
    #expect(count == 2)
}
