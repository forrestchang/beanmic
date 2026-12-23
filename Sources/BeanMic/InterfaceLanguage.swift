// SPDX-License-Identifier: Apache-2.0
import Foundation

/// Keep the UI preference local. It must not change the input method,
/// the recorder's state, or the strings used in logs and on the wire.
enum InterfaceLanguage: String, CaseIterable {
    case chinese = "zh-Hans"
    case english = "en"

    private static let preference = "interfaceLanguage"

    static func selected(in defaults: UserDefaults = .standard,
                         preferred: [String] = Locale.preferredLanguages) -> Self {
        if let raw = defaults.string(forKey: preference), let saved = Self(rawValue: raw) { return saved }
        // Existing installations keep the interface they already use.
        if defaults.bool(forKey: "didChooseFollowRole") { return .chinese }
        for tag in preferred {
            switch Locale(identifier: tag).language.languageCode?.identifier {
            case "zh": return .chinese
            case "en": return .english
            default: continue
            }
        }
        return .english
    }

    func save(in defaults: UserDefaults = .standard) {
        defaults.set(rawValue, forKey: Self.preference)
    }

    var name: String { self == .english ? "English" : "简体中文" }

    func text(_ chinese: String, _ english: String) -> String {
        self == .english ? english : chinese
    }
}

extension InterfaceLanguage {
    /// Translate at the presentation boundary so changing language also
    /// updates the current connection state without restarting Bluetooth.
    func status(_ value: String) -> String {
        guard self == .english else { return value }
        if let translation = Self.labels[value] { return translation }
        for separator in [" · ", " → "] where value.contains(separator) {
            return value.components(separatedBy: separator).map(status).joined(separator: separator)
        }
        for (prefix, translation) in Self.numbered where value.hasPrefix(prefix) {
            let number = value.dropFirst(prefix.count)
            if !number.isEmpty && number.allSatisfy(\.isNumber) { return translation + number }
        }
        if value.hasPrefix("蓝牙不可用：没有蓝牙权限") { return "Allow Bluetooth in Privacy & Security" }
        if value.hasPrefix("蓝牙不可用：") { return "Bluetooth unavailable" }
        if value.hasPrefix("超时：") { return "Connection timed out" }
        if value.hasPrefix("没找到 ") { return "Recorder unavailable. Check power and range." }
        if value.hasPrefix("设备授权：0B/8B 返回 ") { return "Device authorization · " + value.suffix(4) }
        if value.hasPrefix("1A/07 实时流被拒") || value.hasPrefix("0B/8B 已通过但") {
            return "Recorder declined live audio. See the log for details."
        }
        return value
    }

    private static let numbered = [
        "接收端请求 ": "Receiver request ", "接收端 ": "Receiver ",
        "重复请求 ": "Duplicate request ", "丢弃过期请求 ": "Ignored stale request "
    ]

    private static let labels = [
        "关闭 · 仅本机": "Off · Local Only",
        "主机 · 连接录音豆": "Host · Connect to Recorder",
        "接收端 · 通过局域网收音": "Receiver · Receive over LAN",
        "兼容模式 · 左 ⌥ + 左 ⌘": "Compatibility · Left ⌥ + Left ⌘",
        "fn（单击开关）": "Fn (tap to toggle)",
        "左 ⌥ + 左 ⌘（语音输入）": "Left ⌥ + Left ⌘ (Dictation)",
        "仅麦克风（不触发快捷键）": "Microphone Only",
        "智能独立 · 蓝牙直连": "Smart Standalone · Direct Bluetooth",
        "主机已恢复 · 本次结束后交还": "Host online · Waiting for recording to finish",
        "主机已恢复 · 准备交还": "Host online · Preparing handoff",
        "等待接收端结束录音并交还": "Waiting for receiver to finish recording",
        "本机离线 · 等待网络恢复": "Offline · Waiting for network",
        "主机局域网已断开 · 等待让出录音豆": "Host offline · Preparing to release recorder",
        "正在接收 · BlackHole 2ch": "Receiving audio · BlackHole 2ch",
        "正在转发到接收端": "Sending audio to receiver",
        "本次输入已中断，请结束后重试": "Dictation interrupted. End this session and retry.",
        "正在本机收音": "Streaming locally",
        "智能独立 · 等待主机或转为直连": "Smart Standalone · Waiting for host or Bluetooth",
        "已连接 · 等待 BlackHole 2ch": "Connected · Waiting for BlackHole 2ch",
        "已连接 · 请检查语音输入法和辅助功能": "Connected · Check the voice input method and Accessibility",
        "已连接主机 · 等待输入": "Connected to host · Ready",
        "下次输入 · 接收端": "Next sentence · Receiver",
        "下次输入 · 本机": "Next sentence · This Mac",
        "等待电脑解锁": "Waiting for unlock",
        "连接断开": "Disconnected",
        "等待配对连接": "Waiting for paired Mac",
        "无法发布主机，请检查本地网络权限": "Cannot advertise host. Check Local Network access.",
        "等待本地网络权限": "Waiting for Local Network access",
        "等待接收端连接": "Waiting for receiver",
        "启动监听失败，正在重试": "Cannot start listener. Retrying…",
        "搜索失败，请检查本地网络权限": "Discovery failed. Check Local Network access.",
        "正在搜索配对主机…": "Looking for paired host…",
        "加密连接已建立": "Encrypted connection established",
        "没找到 已选择的录音豆": "Waiting for the selected recorder",
        "未确认录音豆，点「重新连接」重试": "Recorder unconfirmed. Choose Reconnect.",
        "设备授权：0B/8B 已通过": "Device authorization · Approved",
        "设备授权：0B/8B 被拒 (0xFF，密钥不匹配或时钟偏差)": "Authorization rejected · Check key and clock",
        "设备授权：设备无绑定密钥 (0xFD)": "Device has no pairing key (0xFD)",
        "设备授权：0B/8B 无回包或超时": "Device authorization timed out",
        "设备授权：配置文件格式无效": "Invalid authorization file",
        "主机": "Host", "接收端": "Receiver", "录音豆": "Recorder", "智能独立": "Smart Standalone",
        "本机模式": "Local mode", "输入法正在收音": "An input method is already listening",
        "均未就绪": "Neither Mac is ready", "唯一就绪端": "Only ready Mac",
        "最近点击": "Last click", "可编辑焦点": "Editable field",
        "指针或键盘活动": "Pointer or keyboard activity", "最近目标或主机": "Last target or host",
        "待机": "Idle", "等待麦克风": "Waiting for microphone", "听写中": "Dictating",
        "等待结束": "Stopping", "等待对端确认": "Waiting for peer",
        "离线": "Offline", "未协商 · 请两端升级并开启接管": "Update both Macs and enable coordination",
        "兼容": "Compatible", "对端未开启": "Disabled on peer", "内部键冲突": "Dictation shortcut conflict",
        "由主机决定": "Chosen by host", "等待配套版本": "Waiting for compatible peer", "暂不可用": "Unavailable",
        "等待请求": "Waiting for request", "中断，禁止自动改投": "Interrupted. No automatic rerouting.",
        "等待兼容主机": "Waiting for a compatible host", "请先开启录音豆": "Start the recorder first",
        "等待前一次触发收尾": "Waiting for previous shortcut to finish",
        "合并重复请求": "Merged duplicate request", "忽略重复请求": "Ignored duplicate request",
        "等待主机让出蓝牙，暂不启动新听写": "Waiting for host to release Bluetooth",
        "双机接管未就绪，禁止触发": "Coordination is not ready", "收到请求": "Request received",
        "请求结束": "Stop requested", "接收端已确认麦克风": "Receiver microphone active",
        "接收端结束": "Receiver stopped", "接收端启动失败": "Receiver could not start",
        "未收到最新活动，放弃本次请求": "Request expired without recent activity",
        "远端音频未就绪": "Remote audio unavailable",
        "本机触发一次，等待输入法收音": "Shortcut sent. Waiting for microphone.",
        "中断后收到迟到的麦克风开启，已请求结束": "Stopping delayed microphone activation",
        "本机麦克风已确认": "Local microphone active",
        "麦克风状态未确认，禁止重发": "Microphone status unknown. No retry.",
        "对端确认超时，禁止改投": "Peer timed out. No rerouting.",
        "麦克风已关闭": "Microphone off", "执行未确认，不重试": "Unconfirmed. No retry."
    ]
}
