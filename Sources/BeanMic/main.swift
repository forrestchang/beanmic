// SPDX-License-Identifier: Apache-2.0

import AppKit
import Foundation
import ServiceManagement

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private let controller = BeanController()
    private var permTimer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        Log.write("=== BeanMic 启动 ===")

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        controller.onChange = { [weak self] in self?.refreshUI() }

        refreshUI()
        controller.start()

        // 仅当启用了快捷键触发模式且未授予辅助功能权限时提示授权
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
                    Log.write("检测到辅助功能权限已授予，自动启用快捷键与 fn 同步")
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
            switch (controller.connectionState, controller.streamPhase) {
            case (_, .streaming):
                symbol = "mic.circle.fill"
            case (.ready, _):
                symbol = "mic.fill"
            default:
                symbol = "mic.slash"
            }
            let img = NSImage(systemSymbolName: symbol, accessibilityDescription: "BeanMic")
            img?.isTemplate = (controller.streamPhase == .idle)
            btn.image = img
            btn.imagePosition = .imageLeading

            if controller.connectionState == .ready, controller.showBatteryInMenuBar, let bat = controller.battery {
                let prefix = controller.isCharging ? "⚡" : ""
                let text = " \(prefix)\(bat)%"
                var attrs: [NSAttributedString.Key: Any] = [
                    .font: NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
                ]
                if bat <= 20 && !controller.isCharging {
                    attrs[.foregroundColor] = NSColor.systemOrange
                }
                btn.attributedTitle = NSAttributedString(string: text, attributes: attrs)
            } else {
                btn.title = ""
            }

            if case .streaming = controller.streamPhase {
                btn.contentTintColor = controller.streamStalled ? .systemOrange : .systemRed
            } else if controller.connectionState == .ready, let bat = controller.battery, bat <= 20, !controller.isCharging {
                btn.contentTintColor = .systemOrange
            } else {
                btn.contentTintColor = nil
            }
        }

        let menu = NSMenu()

        // 状态摘要
        let statusTitle: String
        switch (controller.connectionState, controller.streamPhase) {
        case (_, .streaming) where controller.streamStalled:
            statusTitle = "⚠️ 音频流中断，正在自动恢复…"
        case (_, .streaming):
            statusTitle = "🎙️ 正在收音 → BlackHole 2ch"
        case (.ready, _):
            let fw = controller.firmware.map { " (\($0))" } ?? ""
            statusTitle = "已连接：\(controller.deviceName)\(fw)"
        case (.connecting, _):
            statusTitle = "正在连接录音豆…"
        case (.searching, _):
            statusTitle = "正在搜索录音豆…"
        case let (.failed(msg), _):
            statusTitle = "连接失败：\(msg.prefix(40))"
        case (.idle, _):
            statusTitle = "初始化中…"
        }
        let statusEntry = NSMenuItem(title: statusTitle, action: nil, keyEquivalent: "")
        statusEntry.isEnabled = false
        menu.addItem(statusEntry)

        // 电池续航与设备存储详情
        if controller.connectionState == .ready, let bat = controller.battery {
            let batText: String
            if controller.isCharging {
                batText = "电池电量：\(bat)% · 充电中 ⚡"
            } else if let hrs = controller.estimatedRemainingHours {
                batText = String(format: "电池电量：%d%%（预计续航 ~%.1f 小时）", bat, hrs)
            } else {
                batText = "电池电量：\(bat)%"
            }
            let batEntry = NSMenuItem(title: batText, action: nil, keyEquivalent: "")
            batEntry.isEnabled = false
            menu.addItem(batEntry)

            if let boxBat = controller.caseBattery {
                let boxText = "充电盒电量：\(boxBat)%\(controller.caseCharging ? " · 充电中 ⚡" : "")"
                let boxEntry = NSMenuItem(title: boxText, action: nil, keyEquivalent: "")
                boxEntry.isEnabled = false
                menu.addItem(boxEntry)
            }

            if controller.totalKB > 0 {
                let freeGB = Double(controller.freeKB) / 1024.0 / 1024.0
                let totalGB = Double(controller.totalKB) / 1024.0 / 1024.0
                let storageEntry = NSMenuItem(
                    title: String(format: "剩余存储：%.1f GB / %.1f GB", freeGB, totalGB),
                    action: nil,
                    keyEquivalent: ""
                )
                storageEntry.isEnabled = false
                menu.addItem(storageEntry)
            }
        }

        let audioEntry = NSMenuItem(
            title: controller.audioDeviceReady ? "虚拟麦克风：BlackHole 2ch ✓" : "⚠️ 未检测到 BlackHole 2ch",
            action: nil,
            keyEquivalent: ""
        )
        audioEntry.isEnabled = false
        menu.addItem(audioEntry)

        if controller.shortcutMode != .none {
            let axEntry = NSMenuItem(
                title: HotkeyManager.isAccessibilityTrusted ? "快捷键权限（辅助功能）：已授权 ✓" : "⚠️ 需授权「辅助功能」才能自动触发快捷键",
                action: HotkeyManager.isAccessibilityTrusted ? nil : #selector(openAccessibility),
                keyEquivalent: ""
            )
            if HotkeyManager.isAccessibilityTrusted { axEntry.isEnabled = false }
            axEntry.target = self
            menu.addItem(axEntry)
        }

        menu.addItem(.separator())

        // 主动开关录音豆收音（常驻麦模式可以直接在菜单栏一键开/关）
        let isStreaming: Bool = {
            if case .streaming = controller.streamPhase { return true }
            return false
        }()
        let recToggleItem = NSMenuItem(
            title: isStreaming ? "停止录音豆收音" : "立即开启录音豆收音",
            action: controller.connectionState == .ready ? #selector(toggleRecording) : nil,
            keyEquivalent: ""
        )
        recToggleItem.target = self
        menu.addItem(recToggleItem)

        // 快捷键选择子菜单
        let shortcutItem = NSMenuItem(title: "录音豆按钮绑定：\(controller.shortcutMode.label)", action: nil, keyEquivalent: "")
        let sub = NSMenu()
        for mode in ShortcutMode.allCases {
            let item = NSMenuItem(title: mode.label, action: #selector(selectShortcut(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = mode.rawValue
            item.state = (mode == controller.shortcutMode) ? .on : .off
            sub.addItem(item)
        }
        shortcutItem.submenu = sub
        menu.addItem(shortcutItem)

        // 键盘 fn 同步开关（仅在绑定了快捷键模式下显示，避免与常驻外置麦模式冲突）
        if controller.shortcutMode != .none {
            let syncFnItem = NSMenuItem(title: "键盘按 fn 时也同步拉起录音豆", action: #selector(toggleSyncFn), keyEquivalent: "")
            syncFnItem.target = self
            syncFnItem.state = controller.syncKeyboardFn ? .on : .off
            menu.addItem(syncFnItem)
        }

        // 自动清理临时录音开关
        let autoDelItem = NSMenuItem(title: "结束后自动清理设备临时录音", action: #selector(toggleAutoDelete), keyEquivalent: "")
        autoDelItem.target = self
        autoDelItem.state = controller.autoDeleteTempRecording ? .on : .off
        menu.addItem(autoDelItem)

        // 菜单栏显示电量开关
        let showBatItem = NSMenuItem(title: "在菜单栏显示电量百分比", action: #selector(toggleShowBattery), keyEquivalent: "")
        showBatItem.target = self
        showBatItem.state = controller.showBatteryInMenuBar ? .on : .off
        menu.addItem(showBatItem)

        // 开机自启
        let loginItem = NSMenuItem(title: "开机自动启动 BeanMic", action: #selector(toggleLaunchAtLogin), keyEquivalent: "")
        loginItem.target = self
        loginItem.state = (SMAppService.mainApp.status == .enabled) ? .on : .off
        menu.addItem(loginItem)

        menu.addItem(.separator())

        if controller.shortcutMode != .none {
            let testItem = NSMenuItem(title: "测试触发快捷键（\(controller.shortcutMode.label)）", action: #selector(testShortcut), keyEquivalent: "")
            testItem.target = self
            menu.addItem(testItem)
        }

        let reconnectItem = NSMenuItem(title: "重新连接录音豆", action: #selector(reconnect), keyEquivalent: "r")
        reconnectItem.target = self
        menu.addItem(reconnectItem)

        let logItem = NSMenuItem(title: "查看运行日志", action: #selector(openLog), keyEquivalent: "l")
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

    @objc private func toggleShowBattery() {
        controller.showBatteryInMenuBar.toggle()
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
