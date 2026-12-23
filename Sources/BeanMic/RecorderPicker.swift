// SPDX-License-Identifier: Apache-2.0
import AppKit
import CoreBluetooth
import OpenBeanKit

/// The ID is a temporary lookup hint for this Mac. Only the full serial is trusted.
struct RecorderIdentity: Equatable {
    static let preference = "confirmedRecorderSerial"
    let id: UUID
    let serial: String

    static func normalized(_ serial: String) -> String? {
        guard serial.utf8.count == 16,
              serial.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else { return nil }
        return serial.lowercased()
    }

    init?(id: UUID, serial: String) {
        guard let normalized = Self.normalized(serial) else { return nil }
        self.id = id
        self.serial = normalized
    }

    static func choices(_ found: [Self]) -> [Self] {
        var seen = Set<String>()
        return found.filter { seen.insert($0.serial).inserted }.sorted { $0.serial < $1.serial }
    }

    func matches(_ expected: String?) -> Bool { serial == expected }
}

/// Use a fresh central for each read. A timed-out connection, an old notification
/// or a disconnect from another candidate must never satisfy a later check.
@MainActor
final class RecorderProbe {
    let link = Link()
    init() { link.logHandler = { _ in } }

    // A stale cached ID should fall through to scanning quickly. A nearby
    // recorder can take over 12 seconds to establish GATT between broadcasts.
    static func connectionTimeout(cached: Bool) -> TimeInterval { cached ? 6 : 22 }

    func identify(_ id: UUID, cached: Bool = false) async throws -> RecorderIdentity? {
        try await link.waitPoweredOn()
        try Task.checkCancellation()
        guard let device = link.retrieve(id) else { return nil }
        try await link.connect(device, timeout: Self.connectionTimeout(cached: cached), scanAssist: true)
        try Task.checkCancellation()
        let reply = try await link.request(Cmd.getDeviceInfo(), timeout: 3, label: "设备信息") {
            $0.type == 1 && $0.id == 1
        }
        guard reply.isSuccess, let info = DeviceInfo(frame: reply.raw) else { return nil }
        return RecorderIdentity(id: id, serial: info.serial)
    }
}

@MainActor
final class RecorderPicker: NSObject {
    enum Result { case selected(RecorderIdentity), refresh, cancel }
    private let alert = NSAlert()
    private let choices: [RecorderIdentity]
    private(set) var selection: RecorderIdentity?
    private var buttons: [NSButton] = []
    private let confirm: NSButton

    init(found: [RecorderIdentity], unavailable: Int) {
        choices = RecorderIdentity.choices(found)
        let text = InterfaceLanguage.selected().text
        alert.messageText = text("按序列号选择录音豆", "Choose a recorder by serial number")
        alert.informativeText = text("请核对录音豆的 SN。如果只看到 12 位，请对照末 12 位。连接成功后，这台 Mac 会记住你的选择。",
                                     "Check the SN on your recorder. If it shows 12 characters, compare the last 12. This Mac remembers your choice after connecting.")
        if unavailable > 0 {
            alert.informativeText += "\n" + text("有 \(unavailable) 颗未读到 SN，请唤醒设备后重新扫描。",
                                                   "Couldn't read \(unavailable) serial number(s). Wake the recorder and scan again.")
        }
        confirm = alert.addButton(withTitle: text("连接并记住", "Connect and Remember"))
        super.init()
        confirm.isEnabled = false
        alert.addButton(withTitle: text("重新扫描", "Scan Again"))
        alert.addButton(withTitle: text("取消", "Cancel")).keyEquivalent = "\u{1b}"
        guard !choices.isEmpty else { return }
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        for (i, choice) in choices.enumerated() {
            let button = NSButton(radioButtonWithTitle: "SN  " + choice.serial, target: self, action: #selector(selectRow(_:)))
            button.font = .monospacedSystemFont(ofSize: 14, weight: .medium)
            button.state = .off
            button.tag = i
            buttons.append(button)
            stack.addArrangedSubview(button)
        }
        stack.setFrameSize(NSSize(width: 350, height: stack.fittingSize.height))
        if stack.frame.height > 200 {
            let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 350, height: 200))
            scroll.hasVerticalScroller = true
            scroll.documentView = stack
            alert.accessoryView = scroll
        } else { alert.accessoryView = stack }
    }

    @objc private func selectRow(_ button: NSButton) { select(button.tag) }

    func select(_ row: Int) {
        guard choices.indices.contains(row) else { return }
        for button in buttons { button.state = button.tag == row ? .on : .off }
        selection = choices[row]
        confirm.isEnabled = true
    }

    func show() -> Result {
        NSApp.activate(ignoringOtherApps: true)
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            guard let selection else { return .cancel }
            return .selected(selection)
        case .alertSecondButtonReturn: return .refresh
        default: return .cancel
        }
    }

    func dismiss() {
        if NSApp.modalWindow === alert.window { NSApp.abortModal() }
    }
}
