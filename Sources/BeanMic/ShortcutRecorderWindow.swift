// SPDX-License-Identifier: Apache-2.0

import AppKit
import CoreGraphics
import Foundation

/// 录制单独的修饰键或组合键。
final class ShortcutRecorderWindowController: NSObject, NSWindowDelegate {
    var onSave: ((CustomShortcut) -> Void)?
    var onRecordingChanged: ((Bool) -> Void)?

    private var window: NSWindow?
    private var recordButton: NSButton!
    private var saveButton: NSButton!
    private var monitor: Any?

    private var isRecording = false {
        didSet {
            if oldValue != isRecording { onRecordingChanged?(isRecording) }
        }
    }
    private var captured: CustomShortcut?
    private var pendingModifier: (keyCode: UInt16, flags: UInt64)?

    func show(existing: CustomShortcut?) {
        if window == nil { buildWindow() }
        guard let window else { return }

        captured = existing
        resetCapture()
        installMonitor()
        NSApp.activate()
        window.center()
        window.makeKeyAndOrderFront(nil)
    }

    private func buildWindow() {
        let w = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 160),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        w.title = "自定义快捷键"
        w.isReleasedWhenClosed = false
        w.delegate = self

        let instruction = NSTextField(labelWithString: "录制语音输入法的快捷键，例如右 Shift 或 Fn + Space。")

        let btn = NSButton(title: "点击后按下快捷键…", target: self, action: #selector(toggleRecording))
        btn.bezelStyle = .rounded
        btn.controlSize = .large
        btn.font = .systemFont(ofSize: 15, weight: .medium)
        btn.setContentHuggingPriority(.defaultLow, for: .horizontal)
        recordButton = btn

        let cancel = NSButton(title: "取消", target: self, action: #selector(cancel))
        cancel.bezelStyle = .rounded
        let save = NSButton(title: "保存", target: self, action: #selector(save))
        save.bezelStyle = .rounded
        save.keyEquivalent = "\r"
        saveButton = save

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let buttonsRow = NSStackView(views: [spacer, cancel, save])
        buttonsRow.orientation = .horizontal
        buttonsRow.spacing = 10
        buttonsRow.distribution = .fill

        let stack = NSStackView(views: [instruction, btn, buttonsRow])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
        btn.widthAnchor.constraint(equalToConstant: 360).isActive = true
        buttonsRow.widthAnchor.constraint(equalTo: btn.widthAnchor).isActive = true
        w.setContentSize(stack.fittingSize)
        w.contentView = stack
        window = w
    }

    private func installMonitor() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged]) { [weak self] event in
            guard let self else { return event }
            return self.handle(event)
        }
    }

    private func removeMonitor() {
        if let m = monitor {
            NSEvent.removeMonitor(m)
            monitor = nil
        }
    }

    @objc private func toggleRecording() {
        isRecording = true
        pendingModifier = nil
        recordButton.title = "请按下快捷键…（Esc 取消）"
        saveButton.isEnabled = false
    }

    @objc private func cancel() {
        window?.close()
    }

    @objc private func save() {
        guard let c = captured else { return }
        window?.close()
        onSave?(c)
    }

    func windowWillClose(_ notification: Notification) {
        isRecording = false
        pendingModifier = nil
        removeMonitor()
    }

    func windowDidResignKey(_ notification: Notification) {
        if isRecording { resetCapture() }
    }

    private func resetCapture() {
        isRecording = false
        pendingModifier = nil
        recordButton.title = captured?.displayName ?? "点击后按下快捷键…"
        saveButton.isEnabled = captured != nil
    }

    // MARK: - 快捷键录制

    private func handle(_ event: NSEvent) -> NSEvent? {
        guard isRecording else { return event }
        switch event.type {
        case .flagsChanged:
            return handleFlagsChanged(event)
        case .keyDown:
            let keyCode = event.keyCode
            // Esc 单独按下取消本次录制
            if keyCode == 53 {
                let mods: NSEvent.ModifierFlags = [.shift, .control, .option, .command, .function]
                if event.modifierFlags.intersection(mods).isEmpty {
                    resetCapture()
                    return nil
                }
            }
            var raw = CustomShortcut.sanitize(UInt64(event.modifierFlags.rawValue))
            if let p = pendingModifier {
                raw |= CustomShortcut.sanitize(p.flags)
            }
            if CustomShortcut.modifierKeyCodes.contains(keyCode) {
                return nil
            }
            finishCapture(CustomShortcut(keyCode: keyCode, flags: raw))
            return nil
        case .keyUp:
            return nil
        default:
            return event
        }
    }

    private func handleFlagsChanged(_ event: NSEvent) -> NSEvent? {
        let keyCode = event.keyCode
        // 忽略 CapsLock 等非快捷键修饰键
        guard keyCode != 57, let mask = CustomShortcut.modifierFlagMask(for: keyCode) else { return nil }
        let raw = CustomShortcut.sanitize(UInt64(event.modifierFlags.rawValue))
        let isDown = (raw & mask) != 0
        if isDown {
            pendingModifier = (keyCode, raw)
        } else if let p = pendingModifier, p.keyCode == keyCode {
            pendingModifier = nil
            finishCapture(CustomShortcut(keyCode: p.keyCode, flags: p.flags))
        }
        return nil
    }

    private func finishCapture(_ shortcut: CustomShortcut) {
        captured = shortcut
        resetCapture()
    }
}
