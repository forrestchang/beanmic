// SPDX-License-Identifier: Apache-2.0

import AppKit
import Foundation
import ServiceManagement

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private let controller = BeanController()
    private var permTimer: Timer?
    private var shortcutRecorder: ShortcutRecorderWindowController?
    private var quickStartPanel: NSPanel?
    private let guidePages = NSView()
    private lazy var guideTabs = NSSegmentedControl(labels: ["首次连接", "使用方法"], trackingMode: .selectOne,
                                                    target: self, action: #selector(selectGuidePage(_:)))
    private let quickStartStatus = NSTextField(labelWithString: "")
    private lazy var connectButton = NSButton(title: "连接", target: self, action: #selector(connectFromGuide))

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        Log.write("=== BeanMic 启动 ===")

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        controller.onChange = { [weak self] in self?.refreshUI() }

        refreshUI()
        controller.start()

        if controller.shortcutMode != .none && !HotkeyManager.isAccessibilityTrusted {
            startPermissionPolling()
        }

        if !UserDefaults.standard.bool(forKey: "didShowQuickStart") {
            DispatchQueue.main.async { [weak self] in self?.showQuickStart() }
        }
    }

    private func startPermissionPolling() {
        HotkeyManager.requestAccessibilityPrompt()
        guard permTimer == nil else { return }
        permTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] t in
            Task { @MainActor in
                if HotkeyManager.isAccessibilityTrusted {
                    t.invalidate()
                    self?.permTimer = nil
                    self?.controller.refreshPermissions()
                    Log.write("检测到辅助功能权限已授予，已启用按钮快捷键")
                }
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        controller.stop()
        Log.write("=== BeanMic 退出 ===")
    }

    private func refreshUI() {
        if let btn = statusItem.button {
            let symbol: String
            let tint: NSColor?
            switch (controller.connectionState, controller.streamPhase) {
            case (_, .streaming) where controller.streamStalled:
                symbol = "mic.fill"
                tint = .systemOrange
            case (_, .streaming):
                symbol = "mic.fill"
                tint = .systemRed
            case (.ready, _):
                symbol = "mic"
                tint = nil
            default:
                symbol = "mic.slash"
                tint = nil
            }
            let img = NSImage(systemSymbolName: symbol, accessibilityDescription: "BeanMic")
            img?.isTemplate = (tint == nil)
            btn.image = img
            btn.title = ""
            btn.contentTintColor = tint
        }

        let menu = NSMenu()

        // 1. 连接与收音状态（简洁纯文本，无 emoji）
        let statusTitle: String
        switch (controller.connectionState, controller.streamPhase) {
        case (_, .streaming) where controller.streamRefusedNote != nil:
            statusTitle = "实时收音被设备拒绝（0 帧）"
        case (_, .streaming) where controller.streamStalled:
            statusTitle = "音频流中断，正在自动恢复…"
        case (_, .streaming):
            statusTitle = "正在收音 · BlackHole 2ch"
        case (.ready, _):
            statusTitle = "已连接 · \(controller.deviceName)"
        case (.connecting, _):
            statusTitle = "正在连接录音豆…"
        case (.searching, _):
            statusTitle = "正在搜索录音豆…"
        case let (.failed(msg), _):
            statusTitle = "连接失败：\(msg.prefix(36))"
        case (.idle, _):
            statusTitle = "初始化中…"
        }
        quickStartStatus.stringValue = statusTitle
        switch controller.connectionState {
        case .ready:
            if case .streaming = controller.streamPhase {
                quickStartStatus.stringValue = "已连接 · \(statusTitle)"
            }
            connectButton.title = "完成"
            connectButton.isEnabled = true
        case .connecting:
            connectButton.title = "连接中…"
            connectButton.isEnabled = false
        case .searching where !connectButton.isEnabled:
            break // 用户已点击连接，等待当前扫描结束。
        default:
            connectButton.title = "连接"
            connectButton.isEnabled = true
        }
        let statusEntry = NSMenuItem(title: statusTitle, action: nil, keyEquivalent: "")
        statusEntry.isEnabled = false
        menu.addItem(statusEntry)

        // 2. 电量与预计续航（合并为一行）
        if controller.connectionState == .ready, let bat = controller.battery {
            var parts: [String] = []
            if controller.isCharging {
                parts.append("电量 \(bat)%（充电中）")
            } else if let hrs = controller.estimatedRemainingHours {
                parts.append(String(format: "电量 %d%%（约 %.1f 小时）", bat, hrs))
            } else {
                parts.append("电量 \(bat)%")
            }
            if let boxBat = controller.caseBattery {
                parts.append("充电盒 \(boxBat)%\(controller.caseCharging ? " 充电中" : "")")
            }
            let batEntry = NSMenuItem(title: parts.joined(separator: " · "), action: nil, keyEquivalent: "")
            batEntry.isEnabled = false
            menu.addItem(batEntry)
        }

        if let authLine = controller.authStatusSummary, controller.connectionState == .ready {
            let authEntry = NSMenuItem(title: authLine, action: nil, keyEquivalent: "")
            authEntry.isEnabled = false
            menu.addItem(authEntry)
        }

        if let refusedLine = controller.streamRefusedNote {
            let refusedEntry = NSMenuItem(title: refusedLine, action: nil, keyEquivalent: "")
            refusedEntry.isEnabled = false
            menu.addItem(refusedEntry)
        }

        if !controller.audioDeviceReady {
            let audioEntry = NSMenuItem(title: "未检测到虚拟声卡 BlackHole 2ch", action: nil, keyEquivalent: "")
            audioEntry.isEnabled = false
            menu.addItem(audioEntry)
        }

        if controller.shortcutMode != .none && !HotkeyManager.isAccessibilityTrusted {
            let axEntry = NSMenuItem(title: "授权辅助功能以启用快捷键…", action: #selector(openAccessibility), keyEquivalent: "")
            axEntry.target = self
            menu.addItem(axEntry)
        }

        let quickStartItem = NSMenuItem(title: "快速上手…", action: #selector(showQuickStart), keyEquivalent: "")
        quickStartItem.target = self
        menu.addItem(quickStartItem)

        menu.addItem(.separator())

        // 3. 核心控制与配置
        let isStreaming: Bool = {
            if case .streaming = controller.streamPhase { return true }
            return false
        }()
        let recToggleItem = NSMenuItem(
            title: isStreaming ? "停止收音" : "开始收音",
            action: controller.connectionState == .ready ? #selector(toggleRecording) : nil,
            keyEquivalent: ""
        )
        recToggleItem.target = self
        menu.addItem(recToggleItem)

        let shortcutItem = NSMenuItem(title: "按钮绑定：\(controller.shortcutTitle)", action: nil, keyEquivalent: "")
        let sub = NSMenu()
        for mode in ShortcutMode.allCases {
            let title: String
            if mode == .custom, let shortcut = controller.customShortcut {
                title = "自定义：\(shortcut.displayName)…"
            } else {
                title = mode.label
            }
            let item = NSMenuItem(title: title, action: #selector(selectShortcut(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = mode.rawValue
            item.state = (mode == controller.shortcutMode) ? .on : .off
            sub.addItem(item)
        }
        shortcutItem.submenu = sub
        menu.addItem(shortcutItem)

        if controller.shortcutMode.supportsFnSync {
            let syncFnItem = NSMenuItem(title: "键盘 fn 同步拉起录音豆", action: #selector(toggleSyncFn), keyEquivalent: "")
            syncFnItem.target = self
            syncFnItem.state = controller.syncKeyboardFn ? .on : .off
            menu.addItem(syncFnItem)
        }

        let autoDelItem = NSMenuItem(title: "结束后清理临时录音", action: #selector(toggleAutoDelete), keyEquivalent: "")
        autoDelItem.target = self
        autoDelItem.state = controller.autoDeleteTempRecording ? .on : .off
        menu.addItem(autoDelItem)

        let loginItem = NSMenuItem(title: "开机自动启动", action: #selector(toggleLaunchAtLogin), keyEquivalent: "")
        loginItem.target = self
        loginItem.state = (SMAppService.mainApp.status == .enabled) ? .on : .off
        menu.addItem(loginItem)

        menu.addItem(.separator())

        if controller.shortcutMode != .none {
            let testItem = NSMenuItem(title: "测试快捷键（\(controller.shortcutTitle)）", action: #selector(testShortcut), keyEquivalent: "")
            testItem.target = self
            menu.addItem(testItem)
        }

        let reconnectItem = NSMenuItem(title: "重新连接", action: #selector(reconnect), keyEquivalent: "r")
        reconnectItem.target = self
        menu.addItem(reconnectItem)

        let logItem = NSMenuItem(title: "查看日志", action: #selector(openLog), keyEquivalent: "l")
        logItem.target = self
        menu.addItem(logItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "退出 BeanMic", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        statusItem.menu = menu
    }

    @objc private func toggleRecording() {
        controller.toggleRecordingFromMac()
    }

    @objc private func toggleLaunchAtLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
                Log.write("已关闭开机自动启动")
            } else {
                try SMAppService.mainApp.register()
                Log.write("已开启开机自动启动")
            }
        } catch {
            Log.write("切换开机自启失败：\(error.localizedDescription)")
        }
        refreshUI()
    }

    @objc private func selectShortcut(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let mode = ShortcutMode(rawValue: raw) else { return }
        if mode == .custom {
            openCustomShortcut()
            return
        }
        controller.shortcutMode = mode
        if mode != .none && !HotkeyManager.isAccessibilityTrusted {
            startPermissionPolling()
        }
    }

    private func openCustomShortcut() {
        if shortcutRecorder == nil {
            let recorder = ShortcutRecorderWindowController()
            recorder.onRecordingChanged = { [weak self] active in
                self?.controller.isRecordingShortcut = active
            }
            recorder.onSave = { [weak self] shortcut in
                guard let self else { return }
                self.controller.applyCustomShortcut(shortcut)
                if !HotkeyManager.isAccessibilityTrusted {
                    self.startPermissionPolling()
                }
            }
            shortcutRecorder = recorder
        }
        shortcutRecorder?.show(existing: controller.customShortcut)
    }

    @objc private func showQuickStart() {
        // 保持主队列可用，让自动连接和状态更新在阅读引导时继续。
        if quickStartPanel == nil {
            let panel = NSPanel(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: false)
            panel.title = "BeanMic 快速上手"
            panel.isReleasedWhenClosed = false
            panel.hidesOnDeactivate = false

            let instructions = "允许 BeanMic 使用蓝牙后，未休眠的录音豆会自动连接。若已休眠，按一下录音豆侧键，盒内也能按，不用按充电盒功能键。指示灯亮起后，点击「连接」。"
            let guide: NSView
            if let image = NSImage(data: Data(PackageResources.quickstart_svg)) {
                let view = NSImageView(image: image)
                view.setAccessibilityLabel(instructions)
                guide = view
            } else {
                guide = NSTextField(wrappingLabelWithString: instructions)
            }
            let size = NSSize(width: 560, height: 238)
            for page in [guide, makeUsageGuide(size: size)] {
                page.frame = NSRect(origin: .zero, size: size)
                guidePages.addSubview(page)
            }
            guidePages.widthAnchor.constraint(equalToConstant: size.width).isActive = true
            guidePages.heightAnchor.constraint(equalToConstant: size.height).isActive = true

            quickStartStatus.lineBreakMode = .byTruncatingTail
            quickStartStatus.setContentHuggingPriority(.defaultLow, for: .horizontal)
            connectButton.keyEquivalent = "\r"
            connectButton.widthAnchor.constraint(equalToConstant: 88).isActive = true
            let footer = NSStackView(views: [quickStartStatus, connectButton])
            footer.distribution = .fill
            footer.widthAnchor.constraint(equalToConstant: size.width).isActive = true
            let stack = NSStackView(views: [guideTabs, guidePages, footer])
            stack.orientation = .vertical
            stack.spacing = 16
            stack.edgeInsets = NSEdgeInsets(top: 12, left: 20, bottom: 18, right: 20)
            panel.setContentSize(NSSize(width: size.width + 40, height: stack.fittingSize.height))
            panel.contentView = stack
            panel.center()
            quickStartPanel = panel
        }
        guideTabs.selectedSegment = 0
        selectGuidePage(guideTabs)
        NSApp.activate()
        quickStartPanel?.makeKeyAndOrderFront(nil)
        UserDefaults.standard.set(true, forKey: "didShowQuickStart")
    }

    private func makeUsageGuide(size: NSSize) -> NSView {
        let setup = NSTextField(labelWithString: "先在语音输入法中将麦克风设为 BlackHole 2ch。")
        setup.font = .systemFont(ofSize: 13, weight: .medium)
        let page = NSStackView(views: [setup])
        page.orientation = .vertical
        page.distribution = .equalSpacing
        page.widthAnchor.constraint(equalToConstant: size.width).isActive = true
        page.heightAnchor.constraint(equalToConstant: size.height).isActive = true

        func addRow(_ symbol: String, _ title: String, _ actions: String..., setting: String) {
            let divider = NSBox()
            divider.boxType = .separator
            page.addArrangedSubview(divider)

            let icon = NSImageView()
            icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            icon.contentTintColor = .controlAccentColor
            icon.widthAnchor.constraint(equalToConstant: 20).isActive = true
            let heading = NSTextField(labelWithString: title)
            heading.font = .systemFont(ofSize: 13, weight: .semibold)
            heading.widthAnchor.constraint(equalToConstant: 98).isActive = true

            let hint = NSTextField(labelWithString: setting)
            hint.textColor = .secondaryLabelColor
            hint.font = .systemFont(ofSize: 12)
            let detail = NSStackView(views: actions.map(NSTextField.init(labelWithString:)) + [hint])
            detail.orientation = .vertical
            detail.alignment = .leading
            detail.spacing = 4
            let row = NSStackView(views: [icon, heading, detail])
            page.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: page.widthAnchor, constant: -16).isActive = true
            divider.widthAnchor.constraint(equalTo: row.widthAnchor).isActive = true
        }

        addRow("mic", "只用作麦克风",
               "常驻使用时，在菜单点「开始收音」，用完点「停止收音」。",
               "临时使用时，按一下侧键开始收音，再按一下停止。",
               setting: "「按钮绑定」选「仅麦克风」，用输入法自己的快捷键听写。")
        addRow("record.circle", "用侧键听写",
               "按一下录音豆侧键开始收音和听写，再按一下同时结束。",
               setting: "在「按钮绑定」中选输入法的听写快捷键，并授权「辅助功能」。")
        addRow("keyboard", "用 fn 控制录音",
               "按一下键盘上的 fn，录音豆开始录音，再按一下停止。",
               setting: "勾选「键盘 fn 同步拉起录音豆」。仅麦克风和微信预设不支持。")
        return page
    }

    @objc private func selectGuidePage(_ sender: NSSegmentedControl) {
        for (index, page) in guidePages.subviews.enumerated() {
            page.isHidden = index != sender.selectedSegment
        }
    }

    @objc private func connectFromGuide() {
        if controller.connectionState == .ready {
            quickStartPanel?.close()
        } else {
            controller.connectIfNeeded()
            connectButton.title = "连接中…"
            connectButton.isEnabled = false
        }
    }

    @objc private func toggleSyncFn() {
        controller.syncKeyboardFn.toggle()
    }

    @objc private func toggleAutoDelete() {
        controller.autoDeleteTempRecording.toggle()
    }

    @objc private func testShortcut() {
        controller.testShortcut()
    }

    @objc private func reconnect() {
        controller.reconnectNow()
    }

    @objc private func openAccessibility() {
        controller.refreshPermissions()
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func openLog() {
        NSWorkspace.shared.open(Log.fileURL)
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.run()
}
