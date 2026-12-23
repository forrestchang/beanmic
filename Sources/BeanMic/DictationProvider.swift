// SPDX-License-Identifier: Apache-2.0
import AppKit
import Carbon
import CoreAudio

enum DictationProvider: String, CaseIterable {
    case weType = "com.tencent.inputmethod.wetype"
    case doubao = "com.bytedance.inputmethod.doubaoime"

    func name(_ language: InterfaceLanguage) -> String {
        switch self {
        case .weType: return language.text("微信输入法", "WeType")
        case .doubao: return language.text("豆包输入法", "Doubao IME")
        }
    }

    // Resolve the keyboard input source on the target Mac. A keyboard layout
    // or the list of running applications cannot identify the active IME.
    static var selected: Self? {
        guard let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
              let value = TISGetInputSourceProperty(source, kTISPropertyBundleID) else { return nil }
        return Self(rawValue: Unmanaged<CFString>.fromOpaque(value).takeUnretainedValue() as String)
    }

    static func target(for preset: InternalTrigger, selected: Self?) -> Self? {
        preset == .legacy ? .weType : selected
    }

    static var current: Self? { target(for: .current, selected: selected) }
    var apps: [NSRunningApplication] { NSRunningApplication.runningApplications(withBundleIdentifier: rawValue) }
    var running: Bool { !apps.isEmpty }

    var isListening: Bool? {
        guard #available(macOS 14.2, *) else { return nil }
        let apps = self.apps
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

}

/// Keep the original IME through a delayed microphone open or an input
/// source change. A late stop must never turn into a start on the new IME.
struct DictationRoute {
    enum Intent { case start, finish, toggle }
    private(set) var owner: DictationProvider?
    private var openingUntil: TimeInterval = 0
    private var closingUntil: TimeInterval = 0

    mutating func observe(_ provider: DictationProvider, active: Bool?, now: TimeInterval) {
        guard provider == owner || owner == nil else { return }
        if active == true {
            owner = provider
            openingUntil = 0
        } else if active == false && now >= openingUntil {
            owner = nil
            closingUntil = 0
        }
    }

    func permits(_ intent: Intent, selected: DictationProvider?, active: Bool?,
                 otherBusy: Bool, legacy: Bool, now: TimeInterval) -> Bool {
        guard now >= closingUntil, !otherBusy || legacy else { return false }
        if active == true { return intent != .start && (owner != nil || selected != nil) }
        if active == nil && legacy { return true }
        return active == false && intent != .finish && selected != nil && owner == nil
    }

    mutating func posted(_ provider: DictationProvider, stopping: Bool, now: TimeInterval) {
        owner = provider
        openingUntil = stopping ? 0 : now + 1.6
        closingUntil = stopping ? now + 1.2 : 0
    }
}
