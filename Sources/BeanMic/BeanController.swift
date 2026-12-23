// SPDX-License-Identifier: Apache-2.0

import AVFoundation
import CoreBluetooth
import Foundation
import OpenBeanKit

/// 仅在 BLE 串行队列上访问的解码状态封装，异常时自动重建 OpusDecoder，避免单帧损坏导致整条流静默
private final class StreamDecoderBox: @unchecked Sendable {
    private var decoder: OpusDecoder?
    private var consecutiveErrors = 0

    init() {
        decoder = try? OpusDecoder()
    }

    var isReady: Bool { decoder != nil }

    func decode(_ frame: [UInt8]) -> AVAudioPCMBuffer? {
        if let dec = decoder, let pcm = try? dec.decode(frame) {
            consecutiveErrors = 0
            return pcm
        }
        consecutiveErrors += 1
        if consecutiveErrors == 1 || consecutiveErrors % 25 == 0 {
            Log.write(String(format: "Opus 解码失败（连续 %d 次，TOC=0x%02X），重置解码器", consecutiveErrors, frame.first ?? 0))
            decoder = try? OpusDecoder()
        }
        return nil
    }
}

@MainActor
final class BeanController {
    enum ConnectionState: Equatable {
        case idle
        case searching
        case readingSerial(Int, Int)
        case connecting
        case ready
        case failed(String)
    }

    enum StreamPhase: Equatable {
        case idle
        case startingByKeyboard
        case streaming(fileId: UInt32, byKeyboard: Bool)
        case stopping
    }

    private(set) var connectionState: ConnectionState = .idle { didSet { onChange?() } }
    private(set) var streamPhase: StreamPhase = .idle { didSet { onChange?() } }
    private(set) var deviceName: String = "soundcore Work"
    private(set) var battery: Int? { didSet { onChange?() } }
    private(set) var isCharging: Bool = false { didSet { onChange?() } }
    private(set) var caseBattery: Int? { didSet { onChange?() } }
    private(set) var caseCharging: Bool = false { didSet { onChange?() } }
    private(set) var freeKB: UInt32 = 0 { didSet { onChange?() } }
    private(set) var totalKB: UInt32 = 0 { didSet { onChange?() } }
    private(set) var firmware: String? { didSet { onChange?() } }
    private(set) var audioDeviceReady: Bool = false { didSet { onChange?() } }
    private(set) var lastStatusNote: String = "" { didSet { onChange?() } }
    private(set) var authStatusSummary: String? { didSet { onChange?() } }
    private(set) var streamRefusedNote: String? { didSet { onChange?() } }

    /// 按官方单次连续录音约 8 小时续航估算剩余可用时长
    var estimatedRemainingHours: Double? {
        guard let bat = battery else { return nil }
        return Double(bat) / 100.0 * 8.0
    }

    var shortcutMode: ShortcutMode {
        didSet {
            if oldValue == .dictation && shortcutMode != .dictation { dictation.finish() }
            UserDefaults.standard.set(shortcutMode.rawValue, forKey: "shortcutMode")
            updateFnWatcher()
            onChange?()
        }
    }

    var syncKeyboardFn: Bool {
        didSet {
            UserDefaults.standard.set(syncKeyboardFn, forKey: "syncKeyboardFn")
            updateFnWatcher()
            onChange?()
        }
    }

    var autoDeleteTempRecording: Bool {
        didSet {
            UserDefaults.standard.set(autoDeleteTempRecording, forKey: "autoDeleteTempRecording")
            onChange?()
        }
    }

    var onChange: (() -> Void)?

    // Keep the network session alive across independent Bluetooth lifetimes.
    private var link: Link?
    private var pendingCleanup = 0
    private var stopped = true
    private var streamGeneration = 0
    let follow: FollowSession?
    var receiverOnly: Bool { follow?.config.role == .receiver && follow?.direct != true }
    var busy: Bool { streamPhase != .idle || follow?.receiving == true || follow?.turns?.busy == true }
    var tapEnabled: Bool { dictationKeys.enabled }
    var bridgeReady: Bool { audio.isRunning }
    private var session: D3200Session?
    private let audio = AudioBridge(targetName: "BlackHole 2ch")
    private let hotkey = HotkeyManager()
    private var dictation = DictationShortcut()
    private let dictationKeys = DictationKeys()
    private var attachedRecording = false
    private var stream: RealtimeStream?
    private var connectTask: Task<Void, Never>?

    private var sessionStartedAt: Date?
    private var notifiedFileIds: Set<UInt32> = []
    private var frameCount = 0
    private var sessionMaxPeak: Float = 0
    private var firstFrameTOC: UInt8?
    private var lastAudioFrameAt: Date?
    private var lastWatchdogRxBytes: Int = 0
    private var watchdogTask: Task<Void, Never>?
    private var batteryPollTask: Task<Void, Never>?
    private var recoveringStream = false
    private var streamRefusedCode: UInt8?
    private(set) var streamStalled: Bool = false { didSet { onChange?() } }

    private var currentProbe: RecorderProbe?
    private var currentPicker: RecorderPicker?
    private var pendingChoice: RecorderIdentity?
    private func cancelDiscovery() {
        currentPicker?.dismiss()
        currentPicker = nil
        currentProbe?.link.retire()
        currentProbe = nil
        pendingChoice = nil
    }

    let recorders: RecorderPreferences
    var pinnedSerial: String? { recorders.selected }

    func toggleSerialSync() {
        guard !busy, follow?.config.role == .receiver else { return }
        let before = pinnedSerial
        recorders.setSyncEnabled(!recorders.syncEnabled)
        follow?.updateSerialSubscription()
        if before != pinnedSerial { reconnectNow() }
        onChange?()
    }

    func forgetRecorderIdentity() {
        guard !busy else { return }
        recorders.forgetLocal()
        follow?.recorderChanged()
        reconnectNow()
        onChange?()
    }

    private let lastDeviceURL = Log.dir.appendingPathComponent("last-device.txt")

    init(config: FollowConfig = .load()) {
        recorders = RecorderPreferences(config: config)
        follow = FollowSession(config: config, audio: audio, preset: InternalTrigger.current)
        let savedMode = UserDefaults.standard.string(forKey: "shortcutMode")
        shortcutMode = follow == nil ? (savedMode.flatMap(ShortcutMode.init(rawValue:)) ?? .none) : .dictation
        if UserDefaults.standard.object(forKey: "syncKeyboardFn") == nil {
            syncKeyboardFn = true
        } else {
            syncKeyboardFn = UserDefaults.standard.bool(forKey: "syncKeyboardFn")
        }
        if UserDefaults.standard.object(forKey: "autoDeleteTempRecording") == nil {
            autoDeleteTempRecording = true
        } else {
            autoDeleteTempRecording = UserDefaults.standard.bool(forKey: "autoDeleteTempRecording")
        }

        hotkey.onPhysicalFnTap = { [weak self] in
            self?.handlePhysicalFnTap()
        }
    }

    func start() {
        stopped = false
        setupAudioBridge()
        follow?.onChange = { [weak self] in self?.onChange?() }
        follow?.onLocalInterrupt = { [weak self] in self?.dictation.finish() }
        follow?.bluetoothBusy = { [weak self] in
            guard let self else { return false }
            return self.busy || self.pendingCleanup > 0
        }
        follow?.canYieldBluetooth = { [weak self] in
            guard let self else { return false }
            return self.pendingCleanup == 0 && self.streamPhase != .startingByKeyboard &&
                self.streamPhase != .stopping && DictationProvider.allCases.allSatisfy { $0.isListening == false }
        }
        follow?.onBluetoothChange = { [weak self] enabled in
            guard let self, !self.stopped else { return }
            if enabled { self.startBluetooth() } else { self.releaseBluetooth() }
        }
        follow?.tapReady = { [weak self] in self?.tapEnabled == true }
        if let turns = follow?.turns {
            dictationKeys.unifiedRequest = { [weak turns] in turns?.request() }
            dictationKeys.remoteListening = { [weak turns] in turns?.remoteActive == true }
            dictationKeys.unifiedCommit = { [weak turns] in
                if turns?.owner != nil { turns?.space() }
                else if DictationShortcut.isListening == true { _ = DictationShortcut.commit(plainKeyFlags: []) }
            }
        } else if follow == nil && InternalTrigger.current != .legacy {
            dictationKeys.unifiedRequest = { [weak self] in
                guard let self, self.stream != nil, MacActivity.unlocked else { return }
                _ = DictationShortcut.commit(plainKeyFlags: [], intent: .toggle)
            }
        }
        dictationKeys.preferRemote = { [weak self] in self?.follow?.prefersRemote == true }
        dictationKeys.onRemoteShortcut = { [weak self] in self?.follow?.remoteShortcut() }
        dictationKeys.onListening = { [weak self] active, manual in
            guard let self else { return }
            if !active || (manual && self.stream != nil) { self.dictation.observeListening(active) }
            self.follow?.listeningChanged(active, manual: manual)
        }
        updateFnWatcher()
        follow?.recorderPreferences = recorders
        follow?.start()
        if !receiverOnly { startBluetooth() }
    }

    private func startBluetooth() {
        guard link == nil, !stopped, !receiverOnly else { return }
        let link = Link()
        self.link = link
        Log.write("开始本机蓝牙连接")
        updateFnWatcher()
        startConnectLoop()
    }

    private func watchConnection(_ link: Link) {
        link.sync {
            link.logHandler = { Log.write("BLE: \($0)") }
            link.onDisconnect = { [weak self, weak link] in
                Task { @MainActor in
                    guard let self, let link, self.link === link else { return }
                    self.handleDisconnect()
                }
            }
        }
    }

    private func releaseBluetooth() {
        guard let link else { return }
        self.link = nil
        cancelDiscovery()
        streamGeneration += 1
        stopWatchdog()
        batteryPollTask?.cancel()
        batteryPollTask = nil
        hotkey.stopFnWatcher()
        connectTask?.cancel()
        connectTask = nil
        stream?.stop()
        stream = nil
        session = nil
        link.retire()
        notifiedFileIds.removeAll()
        sessionStartedAt = nil
        streamRefusedNote = nil
        authStatusSummary = nil
        battery = nil
        caseBattery = nil
        streamPhase = .idle
        connectionState = .idle
        Log.write("已释放本机蓝牙连接")
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        onChange = nil
        dictationKeys.stop()
        follow?.stop()
        releaseBluetooth()
        audio.stop()
    }

    func reconnectNow() {
        guard let link, !receiverOnly, !stopped else { return }
        interruptFollow()
        Log.write("用户触发手动重连")
        stopWatchdog()
        batteryPollTask?.cancel()
        batteryPollTask = nil
        stream?.stop()
        stream = nil
        streamPhase = .idle
        streamStalled = false
        streamRefusedCode = nil
        streamRefusedNote = nil
        authStatusSummary = nil
        session = nil
        cancelDiscovery()
        link.retire()
        self.link = Link()
        connectTask?.cancel()
        connectTask = nil
        startConnectLoop()
    }

    func testShortcut() {
        Log.write("用户触发快捷键测试：\(shortcutMode.rawValue)")
        if let turns = follow?.turns { turns.request() }
        else { hotkey.trigger(shortcutMode) }
    }

    func refreshPermissions() {
        if !HotkeyManager.isAccessibilityTrusted {
            HotkeyManager.requestAccessibilityPrompt()
        }
        updateFnWatcher()
        setupAudioBridge()
        onChange?()
    }

    private func setupAudioBridge() {
        do {
            try audio.start()
            audioDeviceReady = true
        } catch {
            audioDeviceReady = false
            lastStatusNote = error.localizedDescription
            Log.write("启动音频桥接失败：\(error.localizedDescription)")
        }
    }

    private func updateFnWatcher() {
        if !stopped && shortcutMode == .dictation && HotkeyManager.isAccessibilityTrusted {
            dictationKeys.start()
        } else {
            dictationKeys.stop()
        }
        if shortcutMode.supportsFnSync && syncKeyboardFn && HotkeyManager.isAccessibilityTrusted {
            hotkey.startFnWatcher()
        } else {
            hotkey.stopFnWatcher()
        }
    }

    /// 听写模式下，菜单栏与实体键都能开始和结束输入。
    func toggleRecordingFromMac() {
        guard connectionState == .ready, let s = session else { return }
        switch streamPhase {
        case .idle:
            Log.write("用户从菜单栏启动录音豆收音")
            streamPhase = .startingByKeyboard
            sessionStartedAt = Date()
            notifiedFileIds = []
            Task { @MainActor [weak self] in
                guard let self else { return }
                do {
                    try await s.startRecording()
                    for _ in 0..<12 {
                        if case .streaming = self.streamPhase { return }
                        if self.streamPhase != .startingByKeyboard { return }
                        try? await Task.sleep(nanoseconds: 50_000_000)
                    }
                    guard self.streamPhase == .startingByKeyboard else { return }
                    if let newest = try? await s.listFiles().first?.id {
                        self.openLiveAudio(fileId: newest, byKeyboard: true)
                    } else {
                        self.streamPhase = .idle
                    }
                } catch {
                    Log.write("菜单栏启动收音失败：\(error)")
                    self.streamPhase = .idle
                }
            }
        case let .streaming(fileId, byKeyboard):
            Log.write("用户从菜单栏停止录音豆收音")
            finishSession(fileId: fileId, triggeredByBeanButton: false, startedByKeyboard: byKeyboard)
        case .startingByKeyboard, .stopping:
            break
        }
    }

    // MARK: BLE 连接循环

    private func startConnectLoop() {
        guard let link, !stopped, !receiverOnly, connectTask == nil else { return }
        connectTask = Task { [weak self] in
            guard let self else { return }
            var backoff: UInt64 = 2
            while !Task.isCancelled {
                do {
                    try await link.waitPoweredOn()
                    try Task.checkCancellation()
                    try await self.connectOnce(using: link)
                    try Task.checkCancellation()
                    return
                } catch is CancellationError {
                    return
                } catch {
                    guard !Task.isCancelled else { return }
                    self.connectionState = .failed("\(error)")
                    Log.write("连接失败（\(backoff)s 后重试）：\(error)")
                    try? await Task.sleep(nanoseconds: backoff * 1_000_000_000)
                    backoff = min(backoff * 2, 15)
                }
            }
        }
    }

    private func verifyDiscovery(_ scanner: Link) throws {
        try Task.checkCancellation()
        guard self.link === scanner, !stopped, !receiverOnly else { throw CancellationError() }
        guard MacActivity.unlocked, follow?.direct != true || follow?.connected == false else {
            throw LinkError.missing("等待独立连接")
        }
    }

    /// Read status only. Keep a connection exclusively when the serial matches
    /// the user's choice. Release every other candidate before showing the picker.
    private func identify(_ id: UUID, expected: String?, scanner: Link, cached: Bool = false) async throws -> RecorderIdentity? {
        try verifyDiscovery(scanner)
        let probe = RecorderProbe()
        currentProbe = probe
        var retained = false
        defer {
            if !retained {
                probe.link.retire()
                if currentProbe === probe { currentProbe = nil }
            }
        }
        let result = try? await probe.identify(id, cached: cached)
        try verifyDiscovery(scanner)
        retained = result?.matches(expected) == true
        return result
    }

    private func findRecorder(using scanner: Link) async throws -> RecorderIdentity {
        let known = (try? String(contentsOf: lastDeviceURL, encoding: .utf8))
            .flatMap { UUID(uuidString: $0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        let wanted = pendingChoice?.serial ?? pinnedSerial
        if let wanted, let hint = pendingChoice?.id ?? known {
            connectionState = .connecting
            if let match = try await identify(hint, expected: wanted, scanner: scanner, cached: true), match.matches(wanted) {
                return match
            }
        }

        while true {
            try verifyDiscovery(scanner)
            connectionState = .searching
            let nearby = await scanner.scan(seconds: 9)
            try verifyDiscovery(scanner)
            // Some firmware advertises the service in service data only.
            // Filter the results after scanning to include those advertisements.
            var ids = scanner.retrieveConnected().map(\.identifier)
            ids += nearby.filter(\.serviceMatch).map { $0.peripheral.identifier }
            var seen = Set<UUID>()
            var found: [RecorderIdentity] = []
            var unavailable = 0
            let unique = ids.filter { seen.insert($0).inserted }
            for (index, id) in unique.enumerated() {
                connectionState = .readingSerial(index + 1, unique.count)
                guard let device = try await identify(id, expected: wanted, scanner: scanner) else {
                    unavailable += 1
                    continue
                }
                if device.matches(wanted) { return device }
                found.append(device)
            }
            if wanted != nil {
                // Never replace a saved recorder just because another one is nearby.
                throw LinkError.missing("已选择的录音豆")
            }
            guard !ids.isEmpty else { throw LinkError.missing("录音豆") }
            try verifyDiscovery(scanner)
            let picker = RecorderPicker(found: found, unavailable: unavailable)
            currentPicker = picker
            let choice = picker.show()
            if currentPicker === picker { currentPicker = nil }
            try verifyDiscovery(scanner)
            switch choice {
            case .refresh: continue
            case .cancel:
                connectionState = .failed("未确认录音豆，点「重新连接」重试")
                throw CancellationError()
            case .selected(let device):
                pendingChoice = device
                connectionState = .connecting
                // The device might have changed address while the dialog was open.
                guard let verified = try await identify(device.id, expected: device.serial, scanner: scanner),
                      verified.matches(device.serial) else { throw LinkError.missing("已选择的录音豆") }
                return verified
            }
        }
    }

    private func connectOnce(using scanner: Link) async throws {
        let selected = try await findRecorder(using: scanner)
        guard let probe = currentProbe else { throw CancellationError() }
        let link = probe.link
        defer {
            if currentProbe === probe {
                currentProbe = nil
                link.retire()
            }
        }
        _ = await link.waitForWriteLimit(timeout: 2)
        try verifyDiscovery(scanner)
        guard selected.matches(pendingChoice?.serial ?? pinnedSerial), link.sync({ link.isConnected }) else {
            throw LinkError.disconnected
        }
        let s = D3200Session(link: link)
        Log.write("序列号已核对，开始 ECDH 握手…")
        try await s.handshake()
        try verifyDiscovery(scanner)
        watchConnection(link)
        guard link.sync({ link.isConnected }) else { throw LinkError.disconnected }
        currentProbe = nil
        self.link = link
        scanner.retire()
        Log.write("ECDH 握手成功")
        if pendingChoice != nil {
            UserDefaults.standard.set(selected.serial, forKey: RecorderIdentity.preference)
            pendingChoice = nil
            follow?.recorderChanged()
        }
        try? selected.id.uuidString.write(to: lastDeviceURL, atomically: true, encoding: .utf8)
        if let name = link.retrieve(selected.id)?.name, !name.isEmpty { deviceName = name }
        recordAuthStatus(from: s)

        if s.authResult == .ok {
            do {
                try await s.syncTime()
                Log.write("认证后校时（01/A6）成功")
            } catch {
                Log.write("认证后校时（01/A6）未通过：\(error)")
            }
        }

        try Task.checkCancellation()
        let info = try? await s.deviceInfo()
        try Task.checkCancellation()
        if let info {
            applyDeviceInfo(info)
            Log.write("设备信息：firmware=\(info.firmware) battery=\(info.micBattery.map(String.init) ?? "?")% case=\(info.caseBattery.map(String.init) ?? "?")% recording=\(info.recording.map(String.init) ?? "?")")
        }

        s.observeEvents { [weak self, weak s] event in
            Task { @MainActor in
                guard let self, let s, self.session === s else { return }
                self.handleDeviceEvent(event)
            }
        }
        // 记录所有非音频分片的设备主动帧，用于排查按键响应延迟与固件事件
        link.sync {
            let prev = link.onEvent
            link.onEvent = { pkt in
                if !(Rx.isTransport(pkt) && (pkt.id == Rx.fileSlice || pkt.id == Rx.fileSliceMark)) {
                    Log.write(String(format: "BLE RX frame %02X/%02X st=%02X len=%d", pkt.type, pkt.id, pkt.status, pkt.payload.count))
                }
                prev?(pkt)
            }
        }

        session = s
        connectionState = .ready
        lastStatusNote = ""
        startBatteryPolling()

        // 常驻麦模式断线重连 / 重启自动续接：若录音豆本身已经在录音中，直接接管实时流
        if info?.recording == true {
            Log.write("检测到录音豆已在录音状态，自动接管实时音频流…")
            if let newest = try? await s.listFiles().first?.id {
                try Task.checkCancellation()
                guard session === s, streamPhase == .idle else { return }
                openLiveAudio(fileId: newest, byKeyboard: false)
            } else {
                Log.write("自动接管失败：未读取到最新文件 id")
            }
        } else {
            follow?.end()
            dictation.finish()
            Log.write("录音豆就绪，等待按键触发")
        }
    }

    private func applyDeviceInfo(_ info: DeviceInfo) {
        if let b = info.micBattery { battery = b }
        isCharging = info.micCharging
        if let cb = info.caseBattery { caseBattery = cb }
        caseCharging = info.caseCharging
        freeKB = info.freeKB
        totalKB = info.totalKB
        if !info.firmware.isEmpty { firmware = info.firmware }
    }

    /// 每 5 分钟主动拉一次设备信息，确保电量、充电状态和剩余存储始终最新
    private func startBatteryPolling() {
        batteryPollTask?.cancel()
        batteryPollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 300_000_000_000)
                guard !Task.isCancelled, let self, let s = self.session, self.connectionState == .ready else { return }
                if let info = try? await s.deviceInfo(), !Task.isCancelled, self.session === s {
                    self.applyDeviceInfo(info)
                }
            }
        }
    }

    private func interruptFollow() {
        streamGeneration += 1
        notifiedFileIds.removeAll()
        sessionStartedAt = nil
        if follow != nil {
            follow?.detachBluetooth()
            dictation.finish()
        }
    }

    private func handleDisconnect() {
        guard !stopped else { return }
        interruptFollow()
        Log.write("录音豆连接断开，2 秒后自动重连")
        stopWatchdog()
        batteryPollTask?.cancel()
        batteryPollTask = nil
        stream?.stop()
        stream = nil
        streamPhase = .idle
        streamStalled = false
        streamRefusedCode = nil
        streamRefusedNote = nil
        authStatusSummary = nil
        session = nil
        link?.retire()
        link = Link()
        connectionState = .searching
        connectTask?.cancel()
        connectTask = nil
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            self?.startConnectLoop()
        }
    }

    // MARK: 设备事件处理（按录音豆实体按键）

    private func handleDeviceEvent(_ event: DeviceEvent) {
        guard !stopped else { return }
        switch event {
        case let .battery(rec, box):
            if let rec { battery = rec }
            if let box { caseBattery = box }
        case let .charging(rec, box):
            isCharging = rec
            caseCharging = box
        case let .recordingStarted(fileId):
            Log.write("收到设备事件：recordingStarted fileId=\(fileId)，当前阶段=\(streamPhase)")
            notifiedFileIds.insert(fileId)
            switch streamPhase {
            case .idle:
                // 用户直接按了录音豆上的物理按键：开实时流成功后再触发 Mac 快捷键
                openLiveAudio(fileId: fileId, byKeyboard: false, fromButton: true)
            case .startingByKeyboard:
                // 键盘 fn 主动拉起的录音：只开实时流，不再发合成 fn
                openLiveAudio(fileId: fileId, byKeyboard: true)
            case .streaming, .stopping:
                break
            }
        case .recordingStopped:
            Log.write("收到设备事件：recordingStopped，当前阶段=\(streamPhase)")
            switch streamPhase {
            case let .streaming(fileId, byKeyboard):
                // 用户按录音豆按键结束录音
                finishSession(fileId: fileId, triggeredByBeanButton: true, startedByKeyboard: byKeyboard)
            case .startingByKeyboard:
                streamPhase = .idle
            case .idle, .stopping:
                break
            }
        }
    }

    // MARK: 键盘 fn 同步触发（可选，方便合盖用外接键盘时直接按 fn）

    private func handlePhysicalFnTap() {
        guard shortcutMode.supportsFnSync, syncKeyboardFn, connectionState == .ready, let s = session else { return }

        switch streamPhase {
        case .idle:
            Log.write("检测到实体键盘 fn 单击 → 拉起录音豆实时收音")
            streamPhase = .startingByKeyboard
            sessionStartedAt = Date()
            notifiedFileIds = []
            Task { @MainActor [weak self] in
                guard let self else { return }
                do {
                    try await s.startRecording()
                    // 等待 1A/06 通知（正常 0.1~0.4s 到）；没等到则兜底取最新文件号
                    for _ in 0..<12 {
                        if case .streaming = self.streamPhase { return }
                        if self.streamPhase != .startingByKeyboard { return }
                        try? await Task.sleep(nanoseconds: 50_000_000)
                    }
                    guard self.streamPhase == .startingByKeyboard else { return }
                    if let newest = try? await s.listFiles().first?.id {
                        Log.write("未等到 1A/06，兜底使用最新文件 id=\(newest)")
                        self.openLiveAudio(fileId: newest, byKeyboard: true)
                    } else {
                        Log.write("键盘 fn 拉起失败：未获取到录音文件 id")
                        self.streamPhase = .idle
                    }
                } catch {
                    Log.write("键盘 fn 拉起录音豆失败：\(error)")
                    self.streamPhase = .idle
                }
            }

        case let .streaming(fileId, byKeyboard):
            Log.write("检测到实体键盘 fn 再次单击 → 停止录音豆")
            finishSession(fileId: fileId, triggeredByBeanButton: false, startedByKeyboard: byKeyboard)

        case .startingByKeyboard, .stopping:
            break
        }
    }

    // MARK: 实时音频流 → BlackHole 2ch

    private func openLiveAudio(fileId: UInt32, byKeyboard: Bool, fromButton: Bool = false) {
        guard !stopped, let link, let s = session else { return }
        do {
            try audio.ensureRunning()
            audioDeviceReady = true
        } catch {
            audioDeviceReady = false
            Log.write("确保音频桥接运行失败：\(error.localizedDescription)")
        }
        // 每次开流都使用全新解码器，防止上一次流的异常帧污染 AudioConverter 内部状态
        let decBox = StreamDecoderBox()
        guard decBox.isReady else {
            Log.write("OpusDecoder 不可用")
            streamPhase = .idle
            return
        }

        audio.clearBuffer()
        frameCount = 0
        sessionMaxPeak = 0
        firstFrameTOC = nil
        lastAudioFrameAt = Date()
        lastWatchdogRxBytes = link.rxBytes
        streamStalled = false
        streamRefusedCode = nil
        streamRefusedNote = nil
        if sessionStartedAt == nil { sessionStartedAt = Date() }

        let freshStart = streamPhase == .startingByKeyboard || fromButton
        if freshStart { attachedRecording = false }
        else if streamPhase == .idle {
            attachedRecording = true
            notifiedFileIds.removeAll()
        }
        streamGeneration += 1
        let generation = streamGeneration
        let following = follow != nil
        do {
            let audioRef = audio
            let st = try s.startRealtime(
                fileId: fileId,
                discardFrames: true,
                onRefused: { [weak self] code in
                    Task { @MainActor [weak self] in
                        guard let self, self.streamGeneration == generation else { return }
                        self.handleRealtimeStreamRefused(fileId: fileId, code: code)
                    }
                },
                onFrame: { [weak self] _, frame in
                    let toc = frame.first
                    guard let pcm = decBox.decode(frame) else { return }
                    // Leave the original standalone audio path on the BLE queue. In follow
                    // mode serialize target selection and delivery with start/stop events.
                    let localPeak = following ? 0 : audioRef.feed(pcm, gain: 2.0)
                    let now = Date()
                    Task { @MainActor [weak self] in
                        guard let self, generation == self.streamGeneration else { return }
                        var peak = localPeak
                        if let follow = self.follow {
                            peak = follow.deliver(frame, pcm: pcm)
                        }
                        self.lastAudioFrameAt = now
                        if self.streamStalled { self.streamStalled = false }
                        if self.streamRefusedNote != nil { self.streamRefusedNote = nil }
                        self.frameCount += 1
                        if peak > self.sessionMaxPeak { self.sessionMaxPeak = peak }
                        if self.frameCount == 1 {
                            self.firstFrameTOC = toc
                            Log.write(String(format: "已收到首帧实时音频 (TOC=0x%02X, samples=%d, peak=%.4f, engineRunning=%@)",
                                             toc ?? 0, pcm.frameLength, peak, self.audio.isRunning ? "true" : "false"))
                        }
                    }
                }
            )
            stream = st
            if freshStart { follow?.begin() }
            else { follow?.restoreAudio() }
            streamPhase = .streaming(fileId: fileId, byKeyboard: byKeyboard)
            // 断线续接和看门狗重启只恢复音频，不能再次切换听写。
            if freshStart && shortcutMode == .dictation {
                if follow == nil || (follow?.turns == nil && follow?.target == .local) { dictation.start() }
            } else if fromButton {
                hotkey.trigger(shortcutMode)
            }
            startWatchdog()
            Log.write("实时音频流已开启 fileId=\(fileId) byKeyboard=\(byKeyboard)")
        } catch {
            follow?.end()
            dictation.finish()
            Log.write("开启实时流失败：\(error)")
            streamPhase = .idle
        }
    }

    private func recordAuthStatus(from s: D3200Session) {
        switch s.authLoadStatus {
        case let .loaded(_, source):
            if let result = s.authResult {
                Log.write("绑定密钥认证 0B/8B：\(result)（来源：\(source.path)）")
                switch result {
                case .ok:
                    authStatusSummary = "设备授权：0B/8B 已通过"
                case .rejected:
                    authStatusSummary = "设备授权：0B/8B 被拒 (0xFF，密钥不匹配或时钟偏差)"
                case .noKeyOnDevice:
                    authStatusSummary = "设备授权：设备无绑定密钥 (0xFD)"
                case let .other(code):
                    authStatusSummary = String(format: "设备授权：0B/8B 返回 0x%02X", code)
                }
            } else {
                Log.write("绑定密钥认证 0B/8B：无回包或超时（来源：\(source.path)）")
                authStatusSummary = "设备授权：0B/8B 无回包或超时"
            }
        case let .invalid(source, reason):
            Log.write("绑定密钥认证 0B/8B：跳过（授权文件无效：\(source.path)，原因：\(reason)）")
            authStatusSummary = "设备授权：配置文件格式无效"
        case .missing:
            Log.write("绑定密钥认证 0B/8B：未配置 d3200-auth.json，跳过")
            authStatusSummary = nil
        case nil:
            authStatusSummary = nil
        }
    }

    private func handleRealtimeStreamRefused(fileId: UInt32, code: UInt8) {
        let alreadyReported = (streamRefusedCode == code)
        interruptFollow()
        streamRefusedCode = code
        stopWatchdog()
        streamStalled = true

        let note: String
        switch session?.authResult {
        case .ok:
            note = String(format: "0B/8B 已通过但 1A/07 实时流仍被拒 (0x%02X)", code)
        case .rejected:
            note = String(format: "1A/07 实时流被拒 (0x%02X)：0B/8B 密钥不匹配或时钟偏差", code)
        case .noKeyOnDevice:
            note = String(format: "1A/07 实时流被拒 (0x%02X)：设备无绑定密钥 (0xFD)", code)
        case let .other(authCode):
            note = String(format: "1A/07 实时流被拒 (0x%02X)：0B/8B 返回 0x%02X", code, authCode)
        case nil:
            note = String(format: "1A/07 实时流被拒 (0x%02X)：未配置已有绑定授权", code)
        }
        streamRefusedNote = note
        if !alreadyReported {
            Log.write("⚠️ 实时音频流请求被设备拒绝（fileId=\(fileId)）：\(note)；已停止看门狗重复拉流")
        }
    }

    // MARK: 实时流自愈看门狗（解决长时间常开后蓝牙静默断流 / 设备分片 / 引擎暂停）

    private func startWatchdog() {
        watchdogTask?.cancel()
        watchdogTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                guard !Task.isCancelled, let self else { return }
                await self.checkStreamHealth()
            }
        }
    }

    private func stopWatchdog() {
        watchdogTask?.cancel()
        watchdogTask = nil
        recoveringStream = false
        streamStalled = false
    }

    private func checkStreamHealth() async {
        guard let link, case let .streaming(fileId, byKeyboard) = streamPhase, !recoveringStream else { return }

        // 1. 确保 BlackHole 输出引擎未暂停且未被输入法 ducking 静音
        if !audio.isRunning {
            Log.write("看门狗：检测到音频引擎暂停，自动重启 → BlackHole 2ch")
            try? audio.ensureRunning()
        } else {
            audio.ensureDeviceUnmutedAndFullVolume()
        }

        // 2. 检测是否超过 3.5 秒未收到任何解码音频帧
        guard let lastAt = lastAudioFrameAt else { return }
        let silenceAge = Date().timeIntervalSince(lastAt)
        guard silenceAge >= 3.5 else {
            lastWatchdogRxBytes = link.rxBytes
            return
        }

        let rxDelta = link.rxBytes - lastWatchdogRxBytes
        lastWatchdogRxBytes = link.rxBytes
        recoveringStream = true
        streamStalled = true
        defer { recoveringStream = false }

        Log.write(String(format: "⚠️ 看门狗：已 %.1fs 未收到有效音频帧（BLE 新增字节=%d，engineRunning=%@），尝试自动恢复…",
                         silenceAge, rxDelta, audio.isRunning ? "true" : "false"))

        guard let s = session else {
            reconnectNow()
            return
        }

        // 探活：查询设备真实状态
        let info = try? await s.deviceInfo()
        guard !Task.isCancelled, self.session === s else { return }
        if let info {
            battery = info.micBattery
            if info.recording == true {
                // 设备仍在录音，只是停止推流或自动切了新文件：立刻重新发 1A/07 拉流
                let newest = (try? await s.listFiles().first?.id) ?? fileId
                guard !Task.isCancelled, self.session === s else { return }
                Log.write("看门狗：设备仍在录音（fileId=\(newest)），重新拉起实时音频流…")
                stream?.stop()
                stream = nil
                openLiveAudio(fileId: newest, byKeyboard: byKeyboard)
                return
            } else {
                follow?.end()
                dictation.finish()
                // 设备已经停止录音（例如自动关机、放回充电盒或漏收了 18/82）
                Log.write("看门狗：设备已停止录音（charging=\(info.micCharging)），同步状态为空闲")
                stream?.stop()
                stream = nil
                stopWatchdog()
                streamPhase = .idle
                return
            }
        }

        // deviceInfo 超时/报错：BLE 连接已假死，强制重连并自动续接
        Log.write("看门狗：设备探活无响应，蓝牙连接已假死，强制重连…")
        reconnectNow()
    }

    private func finishSession(fileId: UInt32, triggeredByBeanButton: Bool, startedByKeyboard: Bool) {
        stopWatchdog()
        guard let s = session else {
            stream?.stop()
            stream = nil
            streamPhase = .idle
            return
        }
        let duration = sessionStartedAt.map { Date().timeIntervalSince($0) } ?? 0
        let provenNew = !attachedRecording && notifiedFileIds.contains(fileId)
        streamPhase = .stopping

        Task { @MainActor [weak self] in
            guard let self else { return }
            // 给最后几百毫秒的尾音留足缓冲送进 BlackHole，避免吞掉最后一个字
            try? await Task.sleep(nanoseconds: 380_000_000)

            guard self.streamPhase == .stopping, self.session === s else { return }
            self.streamGeneration += 1
            // Keep the original if forwarding was interrupted or this recording was
            // already in progress when the host attached.
            let routed = self.follow.map { !$0.preserveRecording && $0.target != .interrupted } ?? true
            self.follow?.end()
            if self.shortcutMode == .dictation {
                self.dictation.finish()
            } else if triggeredByBeanButton {
                self.hotkey.trigger(self.shortcutMode)
            }
            if !triggeredByBeanButton {
                // 如果是由键盘 fn 停的，发命令让录音豆暂停并收尾文件
                _ = try? await s.pauseRecording()
                _ = try? await s.stopRecording(fileDoneTimeout: 2.5)
            }

            let frames = self.frameCount
            let maxPeak = self.sessionMaxPeak
            let pulled = self.audio.consumePulledCount()
            let toc = self.firstFrameTOC ?? 0
            self.stream?.stop()
            self.stream = nil
            self.sessionStartedAt = nil
            self.streamPhase = .idle
            Log.write(String(format: "本次收音结束：fileId=%u，时长=%.1fs，总帧数=%d，TOC=0x%02X，峰值=%.4f，已送出样本=%d，engineRunning=%@",
                             fileId, duration, frames, toc, maxPeak, pulled, self.audio.isRunning ? "true" : "false"))

            // 自动清理本次产生的临时语音输入录音（只删明确属于本次新建的短录音）
            if self.autoDeleteTempRecording && provenNew && routed && !self.stopped {
                self.pendingCleanup += 1
                defer { self.pendingCleanup -= 1 }
                try? await Task.sleep(nanoseconds: 1_200_000_000)
                guard !self.stopped, self.session === s, self.streamPhase == .idle else { return }
                do {
                    _ = try await s.deleteFile(id: fileId) { file in
                        if file.durationSeconds > duration + 8.0 {
                            throw NSError(domain: "BeanMic.Delete", code: 1,
                                          userInfo: [NSLocalizedDescriptionKey: "文件时长(\(file.durationSeconds)s)明显大于本次会话(\(duration)s)，跳过删除以保安全"])
                        }
                    }
                    Log.write("已自动清理临时录音 fileId=\(fileId)")
                } catch {
                    Log.write("跳过自动清理 fileId=\(fileId)：\(error.localizedDescription)")
                }
            }
        }
    }
}
