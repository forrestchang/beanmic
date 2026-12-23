// SPDX-License-Identifier: Apache-2.0

import AppKit
import Foundation
import ServiceManagement

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private var controller = BeanController()
    private var permTimer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        Log.write("=== BeanMic 启动 ===")

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if controller.follow == nil && !UserDefaults.standard.bool(forKey: "didChooseFollowRole") {
            let prompt = NSAlert()
            prompt.messageText = "这台 Mac 如何使用录音豆？"
            prompt.informativeText = "仅本机和主机会通过蓝牙连接录音豆。接收端可启用智能独立模式，在主机离线时通过蓝牙直连。之后可以在菜单栏的「自动跟随」中更改。"
            prompt.addButton(withTitle: "仅本机")
            prompt.addButton(withTitle: "设为主机")
            prompt.addButton(withTitle: "设为接收端")
            NSApp.activate(ignoringOtherApps: true)
            let choice = prompt.runModal()
            if choice != .alertFirstButtonReturn {
                let role: FollowRole = choice == .alertSecondButtonReturn ? .host : .receiver
                guard let config = FollowSetup.configure(role), persist(config) else {
                    NSApp.terminate(nil)
                    return
                }
                controller = BeanController(config: config)
            }
            UserDefaults.standard.set(true, forKey: "didChooseFollowRole")
        }
        startController()
    }

    private func startController() {
        controller.onChange = { [weak self] in self?.refreshUI() }

        refreshUI()
        controller.start()

        if controller.shortcutMode != .none && !HotkeyManager.isAccessibilityTrusted {
            startPermissionPolling()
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
            if controller.receiverOnly {
                let active = controller.follow?.receiving == true
                symbol = active ? "mic.fill" : (controller.follow?.connected == true ? "mic" : "mic.slash")
                tint = active ? .systemRed : nil
            } else {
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
        if controller.receiverOnly {
            statusTitle = controller.follow?.status ?? "等待主机连接"
        } else {
            switch (controller.connectionState, controller.streamPhase) {
            case (_, .streaming) where controller.streamRefusedNote != nil:
                statusTitle = "实时收音被设备拒绝（0 帧）"
            case (_, .streaming) where controller.streamStalled:
                statusTitle = "音频流中断，正在自动恢复…"
            case (_, .streaming):
                if let follow = controller.follow {
                    if follow.handoffPending { statusTitle = follow.status }
                    else if let turns = follow.turns, !follow.direct, follow.connected && !turns.compatible {
                        statusTitle = "录音豆录音中 · " + turns.peerStatus
                    } else {
                        statusTitle = follow.target == .idle ? "录音豆收音中 · 等待下一次听写" : follow.status
                    }
                } else {
                    statusTitle = "正在收音 · BlackHole 2ch"
                }
            case (.ready, _):
                statusTitle = "已连接 · \(controller.deviceName)"
            case (.connecting, _):
                statusTitle = "正在连接录音豆…"
            case (.searching, _):
                statusTitle = "正在搜索录音豆…"
            case let (.failed(msg), _):
                statusTitle = "连接失败：\(msg.prefix(36))"
            case (.idle, _):
                statusTitle = controller.follow?.hostReleased == true ? "已让出录音豆 · 等待交还" : "初始化中…"
            }
        }
        let statusEntry = NSMenuItem(title: statusTitle, action: nil, keyEquivalent: "")
        statusEntry.isEnabled = false
        menu.addItem(statusEntry)

        if let follow = controller.follow, follow.direct {
            menu.addItem(withTitle: follow.directStatus, action: nil, keyEquivalent: "")
        } else if let follow = controller.follow, !controller.receiverOnly, controller.streamPhase == .idle {
            menu.addItem(withTitle: follow.status, action: nil, keyEquivalent: "")
        }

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

        if !controller.audioDeviceReady && !controller.receiverOnly {
            let audioEntry = NSMenuItem(title: "未检测到虚拟声卡 BlackHole 2ch", action: nil, keyEquivalent: "")
            audioEntry.isEnabled = false
            menu.addItem(audioEntry)
        }

        if controller.shortcutMode != .none && !HotkeyManager.isAccessibilityTrusted {
            let axEntry = NSMenuItem(title: "授权辅助功能以启用快捷键…", action: #selector(openAccessibility), keyEquivalent: "")
            axEntry.target = self
            menu.addItem(axEntry)
        }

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
        if !controller.receiverOnly { menu.addItem(recToggleItem) }

        let role = controller.follow?.config.role ?? .standalone
        let label = controller.follow?.direct == true ? "接收端 · 智能独立" : role.label
        let followItem = NSMenuItem(title: "自动跟随：" + label, action: nil, keyEquivalent: "")
        let roles = NSMenu()
        for choice: FollowRole in [.standalone, .host, .receiver] {
            let item = roles.addItem(withTitle: choice.label, action: #selector(changeRole(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = choice.rawValue
            item.state = choice == role ? .on : .off
        }
        if role == .receiver {
            roles.addItem(.separator())
            let smart = roles.addItem(withTitle: "智能独立模式 · 主机离线时蓝牙直连",
                                      action: #selector(toggleSmartStandalone), keyEquivalent: "")
            smart.target = self
            smart.state = controller.follow?.config.smartStandalone == true ? .on : .off
        }
        if role != .standalone {
            roles.addItem(.separator())
            if role == .host {
                roles.addItem(withTitle: "查看配对码…", action: #selector(showCode), keyEquivalent: "").target = self
            }
            let reset = roles.addItem(withTitle: role == .host ? "更换配对码…" : "重新配对…",
                                      action: #selector(changeRole(_:)), keyEquivalent: "")
            reset.representedObject = role.rawValue
            reset.target = self
        }
        followItem.submenu = roles
        menu.addItem(followItem)

        if controller.shortcutMode == .weType {
            let current = InternalTrigger.current
            let entry = menu.addItem(withTitle: "微信内部键：" + current.title, action: nil, keyEquivalent: "")
            let choices = NSMenu()
            for key in InternalTrigger.allCases {
                let item = choices.addItem(withTitle: key.title, action: #selector(selectTrigger(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = Int(key.rawValue)
                item.state = current == key ? .on : .off
            }
            entry.submenu = choices
            let details = NSMenu()
            let diagnostic = menu.addItem(withTitle: "听写状态 · 左 ⌥ + 左 ⌘", action: nil, keyEquivalent: "")
            diagnostic.submenu = details
            var lines = [
                "角色：" + label,
                "主机与接收端：" + (controller.follow?.connected == true ? "已连接" : "未连接"),
                "统一接管：" + (current != .legacy && controller.tapEnabled ? "开启" : "关闭"),
                "微信麦克风：" + (WeTypeShortcut.isListening.map { $0 ? "使用中" : "空闲" } ?? "状态未知"),
                "本机录音豆：" + (controller.receiverOnly ? "由主机管理" : isStreaming ? "录音中" : "未开流"),
                "BlackHole：" + (controller.bridgeReady ? "就绪" : "不可用")
            ]
            if let turns = controller.follow?.turns {
                lines += ["对端：" + turns.peerStatus, "预计目标：" + turns.expected,
                          "实际目标：" + (turns.owner?.title ?? "无") + " · " + turns.phase.rawValue,
                          "上次执行：" + (turns.last?.title ?? "无"), turns.lastEvent]
            }
            for line in lines { details.addItem(withTitle: line, action: nil, keyEquivalent: "") }
        }

        let binding = controller.follow?.turns == nil ? controller.shortcutMode.label : "统一听写"
        let shortcutItem = NSMenuItem(title: "按钮绑定：\(binding)", action: nil, keyEquivalent: "")
        let sub = NSMenu()
        for mode in ShortcutMode.allCases {
            let item = NSMenuItem(title: mode.label, action: #selector(selectShortcut(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = mode.rawValue
            item.state = (mode == controller.shortcutMode) ? .on : .off
            sub.addItem(item)
        }
        if controller.follow == nil { shortcutItem.submenu = sub }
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
        if !controller.receiverOnly { menu.addItem(autoDelItem) }

        let loginItem = NSMenuItem(title: "开机自动启动", action: #selector(toggleLaunchAtLogin), keyEquivalent: "")
        loginItem.target = self
        loginItem.state = (SMAppService.mainApp.status == .enabled) ? .on : .off
        menu.addItem(loginItem)

        menu.addItem(.separator())

        if controller.shortcutMode != .none {
            let testItem = NSMenuItem(title: "测试快捷键（\(controller.shortcutMode.label)）", action: #selector(testShortcut), keyEquivalent: "")
            testItem.target = self
            menu.addItem(testItem)
        }

        let reconnectItem = NSMenuItem(title: "重新连接", action: #selector(reconnect), keyEquivalent: "r")
        reconnectItem.target = self
        if !controller.receiverOnly && controller.follow?.hostReleased != true { menu.addItem(reconnectItem) }

        let logItem = NSMenuItem(title: "查看日志", action: #selector(openLog), keyEquivalent: "l")
        logItem.target = self
        menu.addItem(logItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "退出 BeanMic", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        statusItem.menu = menu
    }

    @objc private func showCode() {
        if let key = controller.follow?.config.key { FollowSetup.show(key) }
    }

    private func persist(_ config: FollowConfig) -> Bool {
        do { try config.save(); return true }
        catch { NSAlert(error: error).runModal(); return false }
    }

    @objc private func toggleSmartStandalone() {
        guard var config = controller.follow?.config, config.role == .receiver else { return }
        config.smartStandalone.toggle()
        applyRole(config)
    }

    @objc private func changeRole(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let role = FollowRole(rawValue: raw),
              sender.state != .on else { return }
        NSApp.activate(ignoringOtherApps: true)
        guard canChangeRole(), let config = FollowSetup.configure(role) else { return }
        applyRole(config)
    }

    private func canChangeRole() -> Bool {
        guard controller.busy else { return true }
        let alert = NSAlert()
        alert.messageText = "请先结束本次收音，再更改自动跟随设置。"
        alert.runModal()
        return false
    }

    private func applyRole(_ config: FollowConfig) {
        guard canChangeRole(), persist(config) else { return }
        permTimer?.invalidate()
        permTimer = nil
        controller.stop()
        controller = BeanController(config: config)
        startController()
    }

    @objc private func selectTrigger(_ sender: NSMenuItem) {
        guard let n = sender.representedObject as? Int, let key = InternalTrigger(rawValue: UInt8(n)),
              key != InternalTrigger.current, canChangeRole(), WeTypeShortcut.isListening == false else { return }
        let alert = NSAlert()
        alert.messageText = "微信输入法已设置为「" + key.title + "」？"
        alert.informativeText = "请先在微信输入法的语音输入设置中录入同一组左侧按键。统一接管时两台 Mac 必须用不同的内部键。兼容模式需恢复左 ⌥ + 左 ⌘。"
        alert.addButton(withTitle: "已设置，切换")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn, canChangeRole() else { return }
        UserDefaults.standard.set(n, forKey: InternalTrigger.preference)
        controller.stop()
        controller = BeanController()
        startController()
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
        if let raw = sender.representedObject as? String, let mode = ShortcutMode(rawValue: raw) {
            controller.shortcutMode = mode
            if mode != .none && !HotkeyManager.isAccessibilityTrusted {
                startPermissionPolling()
            }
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
