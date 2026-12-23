// SPDX-License-Identifier: Apache-2.0

import AppKit
import AVFoundation
import Carbon
import Foundation
import ServiceManagement

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private var controller = BeanController()
    private var permTimer: Timer?
    private var language = InterfaceLanguage.selected()
    private var text: (String, String) -> String { language.text }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        Log.write("=== BeanMic 启动 ===")

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if controller.follow == nil && !UserDefaults.standard.bool(forKey: "didChooseFollowRole") {
            let prompt = NSAlert()
            prompt.messageText = text("这台 Mac 如何使用录音豆？", "How will you use the recorder on this Mac?")
            prompt.informativeText = text("仅本机和主机会通过蓝牙连接录音豆。接收端可启用智能独立模式，在主机离线时通过蓝牙直连。之后可以在菜单栏的「自动跟随」中更改。", "Local and Host connect over Bluetooth. A Receiver can connect directly when the host is offline if Smart Standalone is on. You can change this later under Auto Follow.")
            prompt.addButton(withTitle: text("仅本机", "Local Only"))
            prompt.addButton(withTitle: text("设为主机", "Set Up as Host"))
            prompt.addButton(withTitle: text("设为接收端", "Set Up as Receiver"))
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
            language.save()
            UserDefaults.standard.set(true, forKey: "didChooseFollowRole")
        }
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(inputSourceChanged),
            name: Notification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String), object: nil)
        startController()
    }

    @objc private func inputSourceChanged() { refreshUI() }

    private func triggerTitle(_ trigger: InternalTrigger) -> String {
        if trigger == .legacy { return language.status(trigger.title) }
        return text("微信 ", "WeType ") + trigger.title + text(" · 豆包 ", " · Doubao ") + trigger.title(for: .doubao)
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
            if controller.follow?.usingBuiltIn == true {
                symbol = "mic.fill"
                tint = .systemRed
            } else if controller.receiverOnly {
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
        if controller.follow?.usingBuiltIn == true {
            statusTitle = text("内置麦克风 · ", "Built-in microphone · ") + language.status(controller.follow?.turns?.phase.rawValue ?? "")
        } else if controller.receiverOnly {
            statusTitle = controller.follow.map { language.status($0.status) } ?? text("等待主机连接", "Waiting for host")
        } else {
            switch (controller.connectionState, controller.streamPhase) {
            case (_, .streaming) where controller.streamRefusedNote != nil:
                statusTitle = text("实时收音被设备拒绝（0 帧）", "Recorder declined live audio")
            case (_, .streaming) where controller.streamStalled:
                statusTitle = text("音频流中断，正在自动恢复…", "Audio interrupted. Reconnecting…")
            case (_, .streaming):
                if let follow = controller.follow {
                    if follow.handoffPending { statusTitle = language.status(follow.status) }
                    else if let turns = follow.turns, !follow.direct, follow.connected && !turns.compatible {
                        statusTitle = text("录音豆录音中 · ", "Recording · ") + language.status(turns.peerStatus)
                    } else {
                        statusTitle = follow.target == .idle ? text("录音豆收音中 · 等待下一次听写", "Recording · Ready for the next sentence") : language.status(follow.status)
                    }
                } else {
                    statusTitle = text("正在收音 · BlackHole 2ch", "Streaming to BlackHole 2ch")
                }
            case (.ready, _):
                statusTitle = text("已连接 · \(controller.deviceName)", "Connected · \(controller.deviceName)")
            case (.connecting, _):
                statusTitle = text("正在连接录音豆…", "Connecting to recorder…")
            case let (.readingSerial(index, total), _):
                statusTitle = text("正在读取录音豆序列号", "Reading recorder serial numbers") + " · \(index)/\(total)"
            case (.searching, _):
                statusTitle = text("正在搜索录音豆…", "Looking for recorder…")
            case let (.failed(msg), _):
                statusTitle = text("连接失败：\(msg.prefix(36))", "Connection failed · \(language.status(msg).prefix(55))")
            case (.idle, _):
                statusTitle = controller.follow?.hostReleased == true ? text("已让出录音豆 · 等待交还", "Bluetooth released · Waiting for handoff") : text("初始化中…", "Starting…")
            }
        }
        let statusEntry = NSMenuItem(title: statusTitle, action: nil, keyEquivalent: "")
        statusEntry.isEnabled = false
        menu.addItem(statusEntry)
        let recorders = controller.recorders
        if let serial = controller.pinnedSerial {
            let origin = recorders.local == nil ? text("已同步主机录音豆", "Synced from Host")
                : text("本机已确认的录音豆", "Recorder Confirmed on This Mac")
            let identity = menu.addItem(withTitle: origin + " · SN " + serial, action: nil, keyEquivalent: "")
            if recorders.local != nil {
                let submenu = NSMenu()
                let title = recorders.remote.map { text("改用主机录音豆…", "Use Host Recorder…") + " · SN " + $0 }
                    ?? text("忘记本机序列号…", "Forget Serial Number on This Mac…")
                let forget = submenu.addItem(withTitle: title, action: #selector(forgetSerial), keyEquivalent: "")
                forget.target = self
                identity.submenu = submenu
            }
        }

        if let follow = controller.follow, follow.direct {
            menu.addItem(withTitle: language.status(follow.directStatus), action: nil, keyEquivalent: "")
        } else if let follow = controller.follow, !controller.receiverOnly, controller.streamPhase == .idle {
            menu.addItem(withTitle: language.status(follow.status), action: nil, keyEquivalent: "")
        }

        // 2. 电量与预计续航（合并为一行）
        if controller.connectionState == .ready, let bat = controller.battery {
            var parts: [String] = []
            if controller.isCharging {
                parts.append(text("电量 \(bat)%（充电中）", "Battery \(bat)% (charging)"))
            } else if let hrs = controller.estimatedRemainingHours {
                parts.append(String(format: text("电量 %d%%（约 %.1f 小时）", "Battery %d%% (about %.1f hr)"), bat, hrs))
            } else {
                parts.append(text("电量 \(bat)%", "Battery \(bat)%"))
            }
            if let boxBat = controller.caseBattery {
                parts.append(text("充电盒 \(boxBat)%", "Case \(boxBat)%") +
                    (controller.caseCharging ? text(" 充电中", " (charging)") : ""))
            }
            let batEntry = NSMenuItem(title: parts.joined(separator: " · "), action: nil, keyEquivalent: "")
            batEntry.isEnabled = false
            menu.addItem(batEntry)
        }

        if let authLine = controller.authStatusSummary, controller.connectionState == .ready {
            let authEntry = NSMenuItem(title: language.status(authLine), action: nil, keyEquivalent: "")
            authEntry.isEnabled = false
            menu.addItem(authEntry)
        }

        if let refusedLine = controller.streamRefusedNote {
            let refusedEntry = NSMenuItem(title: language.status(refusedLine), action: nil, keyEquivalent: "")
            refusedEntry.isEnabled = false
            menu.addItem(refusedEntry)
        }

        if !controller.audioDeviceReady && !controller.receiverOnly {
            let audioEntry = NSMenuItem(title: text("未检测到虚拟声卡 BlackHole 2ch", "BlackHole 2ch not found"), action: nil, keyEquivalent: "")
            audioEntry.isEnabled = false
            menu.addItem(audioEntry)
        }

        if controller.shortcutMode != .none && !HotkeyManager.isAccessibilityTrusted {
            let axEntry = NSMenuItem(title: text("授权辅助功能以启用快捷键…", "Allow Accessibility for Shortcuts…"), action: #selector(openAccessibility), keyEquivalent: "")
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
            title: isStreaming ? text("停止收音", "Stop Recording") : text("开始收音", "Start Recording"),
            action: controller.connectionState == .ready ? #selector(toggleRecording) : nil,
            keyEquivalent: ""
        )
        recToggleItem.target = self
        if !controller.receiverOnly { menu.addItem(recToggleItem) }

        let role = controller.follow?.config.role ?? .standalone
        let label = controller.follow?.direct == true ? text("接收端 · 智能独立", "Receiver · Smart Standalone") : language.status(role.label)
        let followItem = NSMenuItem(title: text("自动跟随：", "Auto Follow · ") + label, action: nil, keyEquivalent: "")
        let roles = NSMenu()
        for choice: FollowRole in [.standalone, .host, .receiver] {
            let item = roles.addItem(withTitle: language.status(choice.label), action: #selector(changeRole(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = choice.rawValue
            item.state = choice == role ? .on : .off
        }
        if role == .receiver {
            roles.addItem(.separator())
            let smart = roles.addItem(withTitle: text("智能独立模式 · 主机离线时蓝牙直连", "Smart Standalone · Use Bluetooth when host is offline"),
                                      action: #selector(toggleSmartStandalone), keyEquivalent: "")
            smart.target = self
            smart.state = controller.follow?.config.smartStandalone == true ? .on : .off
            let sync = roles.addItem(withTitle: text("自动同步主机录音豆 SN", "Sync Recorder SN from Host"),
                                     action: #selector(toggleSerialSync), keyEquivalent: "")
            sync.target = self
            sync.state = recorders.syncEnabled ? .on : .off
            if recorders.syncEnabled && controller.follow?.connected == true && controller.follow?.canSyncSerial == false {
                roles.addItem(withTitle: text("请将主机升级到支持同步录音豆 SN 的版本", "Update the host to enable recorder serial sync"), action: nil, keyEquivalent: "")
            }
            if let turns = controller.follow?.turns {
                let mic = roles.addItem(withTitle: text("录音豆停录时使用内置麦克风", "Use Built-in Microphone When Recorder Is Off"),
                                        action: #selector(toggleBuiltIn), keyEquivalent: "")
                mic.target = self
                mic.state = turns.builtInEnabled ? .on : .off
                if turns.builtInEnabled {
                    switch AVCaptureDevice.authorizationStatus(for: .audio) {
                    case .authorized: break
                    case .notDetermined:
                        roles.addItem(withTitle: text("首次允许麦克风后，请再按一次 ⌥⌘", "Press ⌥⌘ again after allowing microphone access"), action: nil, keyEquivalent: "")
                    default:
                        roles.addItem(withTitle: text("请在隐私与安全性 → 麦克风中允许 BeanMic", "Allow BeanMic in Privacy & Security → Microphone"), action: nil, keyEquivalent: "")
                    }
                }
            }
        }
        if role != .standalone {
            roles.addItem(.separator())
            if role == .host {
                roles.addItem(withTitle: text("查看配对码…", "Show Pairing Code…"), action: #selector(showCode), keyEquivalent: "").target = self
            }
            let reset = roles.addItem(withTitle: role == .host ? text("更换配对码…", "Replace Pairing Code…") : text("重新配对…", "Pair Again…"),
                                      action: #selector(changeRole(_:)), keyEquivalent: "")
            reset.representedObject = role.rawValue
            reset.target = self
        }
        followItem.submenu = roles
        menu.addItem(followItem)

        if controller.shortcutMode == .dictation {
            let current = InternalTrigger.current
            let entry = menu.addItem(withTitle: text("内部键 · ", "Shortcuts · ") + triggerTitle(current), action: nil, keyEquivalent: "")
            let choices = NSMenu()
            for key in InternalTrigger.allCases {
                let item = choices.addItem(withTitle: triggerTitle(key), action: #selector(selectTrigger(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = Int(key.rawValue)
                item.state = current == key ? .on : .off
            }
            entry.submenu = choices
            let details = NSMenu()
            let diagnostic = menu.addItem(withTitle: text("听写状态 · 左 ⌥ + 左 ⌘", "Dictation Status · Left ⌥ + Left ⌘"), action: nil, keyEquivalent: "")
            diagnostic.submenu = details
            let selected = DictationProvider.current
            let target = selected?.name(language) ?? text("请切换到微信或豆包", "Select WeType or Doubao")
            var lines = [
                text("角色：", "Role · ") + label,
                text("主机与接收端：", "Host and receiver · ") + (controller.follow?.connected == true ? text("已连接", "Connected") : text("未连接", "Disconnected")),
                text("统一接管：", "Coordinated shortcut · ") + (current != .legacy && controller.tapEnabled ? text("开启", "On") : text("关闭", "Off")),
                (current == .legacy ? text("兼容模式 · ", "Compatibility · ") : text("跟随本机输入法 · ", "Follow Input Source · ")) + target,
                text("本机录音豆：", "Local recorder · ") + (controller.receiverOnly ? text("由主机管理", "Managed by host") : isStreaming ? text("录音中", "Recording") : text("未开流", "No stream")),
                text("BlackHole：", "BlackHole · ") + (controller.bridgeReady ? text("就绪", "Ready") : text("不可用", "Unavailable"))
            ]
            for provider in DictationProvider.allCases {
                let state = provider.running ? (provider.isListening.map { $0 ? text("使用中", "In use") : text("空闲", "Idle") } ?? text("状态未知", "Unknown")) : text("未运行", "Not running")
                lines.append(provider.name(language) + text("麦克风 · ", " microphone · ") + state)
            }
            if let turns = controller.follow?.turns {
                lines += [text("对端：", "Peer · ") + language.status(turns.peerStatus), text("预计目标：", "Next target · ") + language.status(turns.expected),
                          text("实际目标：", "Current target · ") + (turns.owner.map { language.status($0.title) } ?? text("无", "None")) + " · " + language.status(turns.phase.rawValue),
                          text("上次执行：", "Last target · ") + (turns.last.map { language.status($0.title) } ?? text("无", "None")), language.status(turns.lastEvent)]
            }
            if role == .host, let receipt = controller.follow?.peerReceipt {
                switch receipt {
                case .saved: lines.append(text("接收端已同步录音豆 SN", "Receiver synced the recorder SN"))
                case .localOverride: lines.append(text("接收端保留了另一颗本机录音豆", "Receiver kept a different local recorder"))
                case .cleared: lines.append(text("接收端已清除同步的 SN", "Receiver cleared the synced SN"))
                }
            }
            for line in lines { details.addItem(withTitle: line, action: nil, keyEquivalent: "") }
        }

        let binding = controller.follow?.turns == nil ? language.status(controller.shortcutMode.label) : text("统一听写", "Coordinated dictation")
        let shortcutItem = NSMenuItem(title: text("按钮绑定：\(binding)", "Recorder Button · \(binding)"), action: nil, keyEquivalent: "")
        let sub = NSMenu()
        for mode in ShortcutMode.allCases {
            let item = NSMenuItem(title: language.status(mode.label), action: #selector(selectShortcut(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = mode.rawValue
            item.state = (mode == controller.shortcutMode) ? .on : .off
            sub.addItem(item)
        }
        if controller.follow == nil { shortcutItem.submenu = sub }
        menu.addItem(shortcutItem)

        if controller.shortcutMode.supportsFnSync {
            let syncFnItem = NSMenuItem(title: text("键盘 fn 同步拉起录音豆", "Start Recorder with Fn"), action: #selector(toggleSyncFn), keyEquivalent: "")
            syncFnItem.target = self
            syncFnItem.state = controller.syncKeyboardFn ? .on : .off
            menu.addItem(syncFnItem)
        }

        let autoDelItem = NSMenuItem(title: text("结束后清理临时录音", "Delete Temporary Recordings After Use"), action: #selector(toggleAutoDelete), keyEquivalent: "")
        autoDelItem.target = self
        autoDelItem.state = controller.autoDeleteTempRecording ? .on : .off
        if !controller.receiverOnly { menu.addItem(autoDelItem) }

        let loginItem = NSMenuItem(title: text("开机自动启动", "Open at Login"), action: #selector(toggleLaunchAtLogin), keyEquivalent: "")
        loginItem.target = self
        loginItem.state = (SMAppService.mainApp.status == .enabled) ? .on : .off
        menu.addItem(loginItem)

        let languageItem = menu.addItem(withTitle: "Language / 语言", action: nil, keyEquivalent: "")
        let languages = NSMenu()
        for choice in InterfaceLanguage.allCases {
            let item = languages.addItem(withTitle: choice.name, action: #selector(selectLanguage(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = choice.rawValue
            item.state = choice == language ? .on : .off
        }
        languageItem.submenu = languages

        menu.addItem(.separator())

        if controller.shortcutMode != .none {
            let testItem = NSMenuItem(title: text("测试快捷键（\(controller.shortcutMode.label)）", "Test Shortcut (\(language.status(controller.shortcutMode.label)))"), action: #selector(testShortcut), keyEquivalent: "")
            testItem.target = self
            menu.addItem(testItem)
        }

        let reconnectItem = NSMenuItem(title: text("重新连接", "Reconnect"), action: #selector(reconnect), keyEquivalent: "r")
        reconnectItem.target = self
        if !controller.receiverOnly && controller.follow?.hostReleased != true { menu.addItem(reconnectItem) }

        let logItem = NSMenuItem(title: text("查看日志", "Show Log"), action: #selector(openLog), keyEquivalent: "l")
        logItem.target = self
        menu.addItem(logItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: text("退出 BeanMic", "Quit BeanMic"), action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        statusItem.menu = menu
    }

    @objc private func selectLanguage(_ item: NSMenuItem) {
        guard let raw = item.representedObject as? String,
              let chosen = InterfaceLanguage(rawValue: raw), chosen != language else { return }
        language = chosen
        chosen.save()
        refreshUI()
    }

    @objc private func showCode() {
        if let key = controller.follow?.config.key { FollowSetup.show(key) }
    }

    private func persist(_ config: FollowConfig) -> Bool {
        do { try config.save(); return true }
        catch { NSAlert(error: error).runModal(); return false }
    }

    @objc private func forgetSerial() {
        guard canChangeRole() else { return }
        let alert = NSAlert()
        let remote = controller.recorders.remote
        if let remote {
            alert.messageText = text("忘记本机选择，改用主机的录音豆？", "Forget the local choice and use the host recorder?")
            alert.informativeText = "SN " + remote
            alert.addButton(withTitle: text("改用主机录音豆", "Use Host Recorder")).keyEquivalent = ""
        } else {
            alert.messageText = text("忘记本机确认的序列号？", "Forget the confirmed serial number?")
            alert.informativeText = text("下次蓝牙连接需要重新核对序列号。保留双机配对和录音。", "Verify the serial number again on the next Bluetooth connection. Mac pairing and recordings are preserved.")
            alert.addButton(withTitle: text("忘记", "Forget")).keyEquivalent = ""
        }
        alert.addButton(withTitle: text("取消", "Cancel"))
        if alert.runModal() == .alertFirstButtonReturn, remote == controller.recorders.remote {
            controller.forgetRecorderIdentity()
        }
    }

    @objc private func toggleSerialSync() {
        guard canChangeRole() else { return }
        controller.toggleSerialSync()
    }

    @objc private func toggleBuiltIn() { controller.follow?.toggleBuiltIn() }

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
        alert.messageText = text("请先结束本次收音，再更改自动跟随设置。", "Stop recording before changing Auto Follow settings.")
        alert.runModal()
        return false
    }

    private func applyRole(_ config: FollowConfig) {
        guard canChangeRole(), persist(config) else { return }
        permTimer?.invalidate()
        permTimer = nil
        controller.stop()
        if controller.follow?.config.key != config.key || config.role != .receiver { controller.recorders.clearRemote() }
        controller = BeanController(config: config)
        startController()
    }

    @objc private func selectTrigger(_ sender: NSMenuItem) {
        guard let n = sender.representedObject as? Int, let key = InternalTrigger(rawValue: UInt8(n)),
              key != InternalTrigger.current, canChangeRole(), DictationProvider.allCases.allSatisfy({ $0.isListening == false }) else { return }
        let alert = NSAlert()
        alert.messageText = triggerTitle(key)
        alert.informativeText = key == .legacy
            ? text("兼容模式只支持微信。请先把微信语音快捷键恢复为左 ⌥ + 左 ⌘。", "Compatibility mode supports WeType only. Restore its shortcut to Left ⌥ + Left ⌘ first.")
            : text("在使用的输入法中分别设置上方内部键，麦克风选 BlackHole 2ch。微信关闭按住说话，豆包使用免按模式，清空长按键。请将左 ⌥ + 左 ⌘ 留给 BeanMic。两台 Mac 选择不同组。", "Set the shortcuts above in the IMEs you use. Choose BlackHole 2ch. Use toggle mode in WeType and hands-free mode in Doubao with no hold shortcut. Reserve Left ⌥ + Left ⌘ for BeanMic. Choose different sets on the two Macs.")
        alert.addButton(withTitle: text("已设置，切换", "Confirm and Switch"))
        alert.addButton(withTitle: text("取消", "Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn, canChangeRole() else { return }
        controller.stop()
        UserDefaults.standard.set(n, forKey: InternalTrigger.preference)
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
