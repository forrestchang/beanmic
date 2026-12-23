// SPDX-License-Identifier: Apache-2.0

import AppKit

// A menu-bar app has no Edit menu to handle Command-V.
private final class PairingField: NSSecureTextField {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
           let editor = currentEditor() {
            switch event.charactersIgnoringModifiers {
            case "v": editor.paste(nil); return true
            case "a": editor.selectAll(nil); return true
            default: break
            }
        }
        return super.performKeyEquivalent(with: event)
    }
}

@MainActor
enum FollowSetup {
    private static var text: (String, String) -> String { InterfaceLanguage.selected().text }

    static func configure(_ role: FollowRole) -> FollowConfig? {
        let alert = NSAlert()
        switch role {
        case .standalone:
            alert.messageText = text("关闭自动跟随并删除本机配对码？", "Turn off Auto Follow and forget the pairing code?")
            alert.informativeText = text("BeanMic 将恢复原来的快捷键设置并直接连接录音豆。", "BeanMic will restore the previous shortcuts and connect directly to the recorder.")
            alert.addButton(withTitle: text("关闭并忘记配对", "Turn Off and Forget"))
        case .host:
            alert.messageText = text("将这台 Mac 设为主机？", "Use this Mac as the host?")
            alert.informativeText = text("主机通过蓝牙连接录音豆。每次开始录音时，最近操作的 Mac 会收到音频并触发所选的语音输入法。配对码会重新生成，旧配对将失效。", "The host connects to the recorder over Bluetooth. The most recently used Mac receives audio and starts the selected voice input method. A new pairing code will replace the old one.")
            alert.addButton(withTitle: text("生成配对码", "Generate Pairing Code"))
        case .receiver:
            alert.messageText = text("输入主机上的配对码", "Enter the host’s pairing code")
            alert.informativeText = text("请只与自己的主机配对。此 Mac 会发送键鼠空闲时长，接收音频并调用所选的语音输入法。两台 Mac 都需要 BlackHole 2ch。", "Only pair with your own host. This Mac shares activity timing, receives audio, and starts the selected voice input method. Both Macs need BlackHole 2ch.")
            let field = PairingField(frame: NSRect(x: 0, y: 0, width: 380, height: 26))
            field.placeholderString = text("粘贴 32 位配对码，可包含连字符", "Paste a 32-digit code with or without hyphens")
            let smart = NSButton(checkboxWithTitle: text("智能独立模式 · 主机离线时用蓝牙直连录音豆", "Smart Standalone · Use Bluetooth when the host is offline"), target: nil, action: nil)
            smart.state = .on
            let stack = NSStackView(views: [field, smart])
            stack.orientation = .vertical
            stack.alignment = .leading
            stack.spacing = 10
            field.widthAnchor.constraint(equalToConstant: 380).isActive = true
            stack.frame.size = stack.fittingSize
            alert.accessoryView = stack
            alert.window.initialFirstResponder = field
            alert.addButton(withTitle: text("连接", "Connect"))
            alert.addButton(withTitle: text("取消", "Cancel"))
            while alert.runModal() == .alertFirstButtonReturn {
                if let key = PairingKey(code: field.stringValue) {
                    return FollowConfig(role: role, key: key, smartStandalone: smart.state == .on)
                }
                alert.messageText = text("配对码格式不正确，请重新输入", "Invalid pairing code. Try again.")
            }
            return nil
        }
        alert.addButton(withTitle: text("取消", "Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        if role == .standalone { return .off }
        let key = PairingKey()
        show(key)
        return FollowConfig(role: role, key: key)
    }

    static func show(_ key: PairingKey) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = text("在另一台 Mac 上选择「接收端」", "Select Receiver on your other Mac")
        alert.informativeText = text("输入下方配对码即可在同一局域网自动连接。请妥善保管，复制后记得清除剪贴板。", "Enter this code on the other Mac to connect over the same local network. Keep it private and clear the clipboard after use.")
        let field = NSTextField(labelWithString: key.code)
        field.font = .monospacedSystemFont(ofSize: 15, weight: .medium)
        field.isSelectable = true
        field.sizeToFit()
        alert.accessoryView = field
        alert.addButton(withTitle: text("完成", "Done"))
        alert.addButton(withTitle: text("复制配对码", "Copy Pairing Code"))
        if alert.runModal() == .alertSecondButtonReturn {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(key.code, forType: .string)
        }
    }
}
