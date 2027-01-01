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

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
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
            let icon: RecorderIcon
            switch (controller.connectionState, controller.streamPhase) {
            case (_, .streaming): icon = controller.streamStalled ? .interrupted : .active
            case (.ready, _): icon = .ready
            default: icon = .disconnected
            }
            let hint = controller.connectionState == .ready ? RecorderIcon.batteryHint(
                recorder: controller.battery, recorderCharging: controller.isCharging,
                chargingCase: controller.caseBattery, caseCharging: controller.caseCharging
            ) : nil
            statusItem.length = hint == nil ? NSStatusItem.squareLength : NSStatusItem.variableLength
            btn.image = icon.image(batteryHint: hint)
            btn.imagePosition = .imageOnly
            btn.toolTip = hint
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

        let shortcutItem = NSMenuItem(title: "按钮绑定：\(controller.shortcutMode.label)", action: nil, keyEquivalent: "")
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
            let testItem = NSMenuItem(title: "测试快捷键（\(controller.shortcutMode.label)）", action: #selector(testShortcut), keyEquivalent: "")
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
