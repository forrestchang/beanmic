// SPDX-License-Identifier: Apache-2.0

import AppKit
import Carbon
import AVFoundation
import OpenBeanKit

protocol FollowAudioOutput: AnyObject {
    var isRunning: Bool { get }
    func ensureRunning() throws
    func ensureDeviceUnmutedAndFullVolume()
    func clearBuffer()
    func feed(_ pcm: AVAudioPCMBuffer, gain: Float) -> Float
}

extension AudioBridge: FollowAudioOutput {}

/// Owns a single paired connection. Only a receiver decodes incoming frames.
/// The peer can request one fixed dictation shortcut, never arbitrary key events.
@MainActor
final class FollowSession {
    let config: FollowConfig
    private let audio: FollowAudioOutput
    private let readIdle: @MainActor () -> UInt32
    private let canTrigger: () -> Bool
    private var lastStatus = ""
    private let network: FollowLink
    private var router = FollowRouter()
    var recorderPreferences: RecorderPreferences?
    private var peerWantsSerial = false
    private var requestedSerial = false
    private(set) var peerReceipt: SerialReceipt?
    var canSyncSerial: Bool { connected && network.supportsSerialSync }

    // Only the capability is public. Exchange the serial inside the paired link,
    // and only after the receiver opts in. Old clients never see a new packet.
    func updateSerialSubscription() {
        guard config.role == .receiver, canSyncSerial, let recorderPreferences else { return }
        let enabled = recorderPreferences.syncEnabled
        guard requestedSerial != enabled else { return }
        requestedSerial = enabled
        network.send(.serialSubscription(enabled))
    }

    func recorderChanged() {
        guard connected, let recorderPreferences else { return }
        if config.role == .host && peerWantsSerial {
            peerReceipt = nil
            network.send(.serialUpdate(recorderPreferences.local))
        } else if config.role == .receiver && requestedSerial {
            network.send(.serialReceipt(recorderPreferences.receipt))
        }
    }

    private var sourceOpen = false
    private let builtIn = BuiltInMicrophone()
    var usingBuiltIn: Bool { turns?.usingBuiltIn == true && config.role == .receiver }

    func toggleBuiltIn() {
        guard let turns, config.role == .receiver else { return }
        turns.builtInEnabled.toggle()
        UserDefaults.standard.set(!turns.builtInEnabled, forKey: "disableBuiltInFallback")
        if !turns.builtInEnabled && usingBuiltIn { turns.interrupt() }
        reportReceiverMode()
        onChange?()
    }
    private var manualReceiverActive = false
    private var localListening = false
    private var routeRevision = 0
    private(set) var preserveRecording = false
    private var decoder: OpusDecoder?
    private var dictation: DictationShortcut
    private var generation = 0
    private var finishing = false
    private var tick: DispatchSourceTimer?
    private var observers: [NSObjectProtocol] = []
    var onChange: (() -> Void)?
    var onLocalInterrupt: (() -> Void)?
    var onBluetoothChange: ((Bool) -> Void)?
    var bluetoothBusy: () -> Bool = { false }
    private var handoff = SmartStandalone()
    private var hostHandoff = HostHandoff()
    private lazy var hostLAN = HostLAN()
    var handoffPending: Bool { !connected && hostHandoff.pending }
    var canYieldBluetooth: () -> Bool = { true }
    var hostReleased: Bool { hostHandoff.released }
    private var turnTimer: DispatchSourceTimer?
    private(set) var turns: DictationCoordinator?
    private var lastFocus: (TimeInterval, Bool)?
    var tapReady: () -> Bool = { true }
    private var sleeping = false
    private var releasedForSleep = false
    var direct: Bool { handoff.direct }
    private var smart: Bool { config.role == .receiver && config.smartStandalone }

    var target: FollowRouter.Target { router.target }
    var receiving: Bool { decoder != nil || finishing }
    var connected: Bool { network.ready }
    var directStatus: String {
        guard connected else { return "智能独立 · 蓝牙直连" }
        return bluetoothBusy() ? "主机已恢复 · 本次结束后交还" : "主机已恢复 · 准备交还"
    }

    var status: String {
        if hostReleased { return connected ? "等待接收端结束录音并交还" : "本机离线 · 等待网络恢复" }
        if handoffPending { return "主机局域网已断开 · 等待让出录音豆" }
        if receiving { return "正在接收 · BlackHole 2ch" }
        switch target {
        case .remote: return "正在转发到接收端"
        case .interrupted: return "本次输入已中断，请结束后重试"
        case .local: return "正在本机收音"
        case .idle: break
        }
        if direct { return directStatus }
        if connected, let turns, !turns.compatible { return turns.peerStatus }
        guard connected else {
            if smart { return "智能独立 · 等待主机或转为直连" }
            return network.status
        }
        if config.role == .receiver {
            if !audio.isRunning { return "已连接 · 等待 BlackHole 2ch" }
            if !canTrigger() { return "已连接 · 请检查语音输入法和辅助功能" }
            return "已连接主机 · 等待输入"
        }
        switch router.preferred(local: readIdle(), now: now) {
        case .remote: return "下次输入 · 接收端"
        case .local: return "下次输入 · 本机"
        default: return "等待电脑解锁"
        }
    }

    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }
    private var activity: UInt32 {
        !direct && !sleeping && audio.isRunning && canTrigger() ? readIdle() : .max
    }

    init?(config: FollowConfig, audio: FollowAudioOutput,
          readIdle: @escaping @MainActor () -> UInt32 = { MacActivity.idle },
          canTrigger: @escaping () -> Bool = {
              HotkeyManager.isAccessibilityTrusted &&
                  (InternalTrigger.current != .legacy || DictationProvider.weType.running)
          }, dictation: DictationShortcut = DictationShortcut(), preset: InternalTrigger = .legacy) {
        guard let key = config.key, config.role != .standalone else { return nil }
        self.readIdle = readIdle
        self.canTrigger = canTrigger
        self.dictation = dictation
        self.audio = audio
        self.config = config
        network = FollowLink(role: config.role, key: key)
        if preset != .legacy {
            let coordinator = DictationCoordinator(role: config.role, preset: preset, local: { [weak self] in
                self?.presence() ?? Presence(idle: .max, click: .max, focus: false, ready: false, listening: false)
            })
            turns = coordinator
            if config.role == .receiver {
                coordinator.builtInEnabled = !UserDefaults.standard.bool(forKey: "disableBuiltInFallback")
                coordinator.startBuiltIn = { [weak self] accept in
                    guard let self, !self.sourceOpen, !self.receiving else { return false }
                    self.audio.clearBuffer()
                    self.audio.ensureDeviceUnmutedAndFullVolume()
                    return self.builtIn.start { [weak self] pcm in
                        guard let self, accept() else { return }
                        _ = self.audio.feed(pcm, gain: 1)
                    }
                }
                coordinator.stopBuiltIn = { [weak self] in self?.builtIn.stop() }
            }
            coordinator.deferStart = { [weak self] in self?.handoffPending == true }
            coordinator.route = { [weak self] in self?.assign($0) ?? false }
            coordinator.send = { [weak self] in self?.network.send(.turn($0)) }
            coordinator.changed = { [weak self] in self?.onChange?() }
        }
    }

    // Choose the computer before resolving its IME. Marking a Mac with
    // ABC selected as offline would incorrectly trigger the other Mac.
    private func presence() -> Presence {
        if lastFocus == nil || now - (lastFocus?.0 ?? 0) > 0.18 {
            lastFocus = (now, Presence.editableFocus())
        }
        let idle = readIdle()
        let listening = DictationShortcut.isListening
        let ready = !sleeping && idle != .max && !IsSecureEventInputEnabled() && tapReady() &&
            audio.isRunning && canTrigger() && listening != nil
        return Presence(idle: idle, click: Presence.clickAge, focus: lastFocus?.1 == true,
                        ready: ready, listening: listening == true)
    }

    private func assign(_ owner: Owner?) -> Bool {
        if config.role == .receiver && !direct {
            if owner == .receiver {
                guard activity != .max, let fresh = try? OpusDecoder() else { return false }
                decoder = fresh
            } else { decoder = nil }
        } else {
            // The coordinator keeps the receiver identity in direct mode.
            // Resolve its physical output before checking the network path.
            let destination: Owner? = direct && owner == .receiver ? .host : owner
            guard destination == nil || (sourceOpen && (destination != .receiver || connected)) else { return false }
            router.assign(destination)
        }
        audio.clearBuffer()
        onChange?()
        return true
    }

    func start() {
        network.activity = { [weak self] in self?.activity ?? .max }
        if let turns {
            let poll = DispatchSource.makeTimerSource(queue: .main)
            poll.schedule(deadline: .now(), repeating: .milliseconds(65), leeway: .milliseconds(5))
            poll.setEventHandler { [weak self, weak turns] in
                guard let self, let turns, !self.sleeping else { return }
                if self.connected { turns.connect(supported: self.network.supportsTurns) }
                turns.tick()
            }
            turnTimer = poll
            poll.resume()
        }
        network.onPacket = { [weak self] packet in self?.process(packet) }
        network.onChange = { [weak self] in
            guard let self else { return }
            if self.connected { self.turns?.connect(supported: self.network.supportsTurns) }
            self.updateSerialSubscription()
            self.handoff.observe(connected: self.connected, now: self.now)
            self.onChange?()
        }
        network.onDisconnect = { [weak self] in
            guard let self else { return }
            self.peerWantsSerial = false
            self.requestedSerial = false
            self.peerReceipt = nil
            if self.target == .remote { self.preserveRecording = true }
            if self.config.role == .host { self.hostHandoff.disconnect(now: self.now) }
            self.turns?.disconnect()
            if self.config.role == .host { self.checkHandoff() }
            self.manualReceiverActive = false
            self.handoff.observe(connected: false, now: self.now)
            self.routeRevision += 1
            self.router.disconnected()
            self.finishReceiving()
            self.onChange?()
        }
        handoff.observe(connected: false, now: now)
        network.start()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            if self.config.role == .receiver {
                self.updateSerialSubscription()
                if !self.audio.isRunning { try? self.audio.ensureRunning() }
                if self.receiving { self.audio.ensureDeviceUnmutedAndFullVolume() }
            }
            if self.readIdle() == .max { self.interruptLocal() }
            else if self.target == .idle { self.recoverWaitingInput() }
            self.checkHandoff()
            self.refreshStatus()
        }
        tick = timer
        timer.resume()
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification,
                     NSWorkspace.sessionDidResignActiveNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    if name == NSWorkspace.didWakeNotification { self?.wake() }
                    else if name == NSWorkspace.willSleepNotification { self?.sleep() }
                    else { self?.interruptLocal() }
                }
            })
        }
    }

    private func reportReceiverMode() {
        guard config.role == .receiver, network.supportsHandoff, turns?.compatible == true else { return }
        let mode: ReceiverMode = direct ? .direct : (smart ? .smart : .networkOnly)
        network.send(.turn(.bluetooth(mode)))
        if network.supportsBuiltIn {
            network.send(.turn(.builtInAvailable(!direct && turns?.builtInEnabled == true)))
        }
    }

    private func checkHandoff() {
        guard !sleeping else { return }
        if config.role == .host, turns != nil {
            // A live authenticated connection always takes precedence. Only poll
            // system interfaces around a potential handoff, never on audio frames.
            guard hostHandoff.needsObservation else { return }
            if connected { checkHostHandoff(networkAvailable: true, at: now) }
            else if let available = hostLAN.available() {
                checkHostHandoff(networkAvailable: available, at: now)
            }
            return
        }
        guard smart else { return }
        let busy = receiving || bluetoothBusy() || target == .local || turns?.busy == true
        guard let enable = handoff.update(connected: connected, unlocked: readIdle() != .max,
                                          busy: busy, now: now) else { return }
        // Request BLE cancellation before the next activity report can
        // make this receiver a network target again.
        if !enable { router.end() }
        turns?.setDirect(enable)
        onBluetoothChange?(enable)
        reportReceiverMode()
        onChange?()
    }

    func checkHostHandoff(networkAvailable: Bool, at time: TimeInterval) {
        guard config.role == .host, !sleeping else { return }
        let mayRelease = !connected && !networkAvailable && !hostReleased
        let blocked = turns?.busy == true || (mayRelease && !canYieldBluetooth())
        let wasPending = hostHandoff.pending
        let command = hostHandoff.update(connected: connected, networkAvailable: networkAvailable,
                                         busy: blocked, now: time)
        if !wasPending && hostHandoff.pending {
            Log.write("主机局域网已断开，等待空闲后让出蓝牙")
        }
        guard let enable = command else { return }
        if !enable {
            // Detach only the BLE stream. No recorder stop or file commands.
            detachBluetooth()
            router.end()
            audio.clearBuffer()
        }
        Log.write(enable ? "主机恢复蓝牙连接" : "主机网络离线，释放蓝牙供智能独立使用")
        onBluetoothChange?(enable)
        onChange?()
    }

    func sleep() {
        guard !sleeping else { return }
        sleeping = true
        interruptLocal()
        network.stop()
        // Release an idle recorder before sleep, even if macOS keeps BLE alive.
        guard !hostReleased, (config.role == .host || direct), !bluetoothBusy() else { return }
        releasedForSleep = config.role == .host
        if direct {
            handoff = SmartStandalone()
            turns?.setDirect(false)
            router.end()
        }
        onBluetoothChange?(false)
    }

    func wake() {
        guard sleeping else { return }
        sleeping = false
        if !direct { handoff = SmartStandalone() }
        handoff.observe(connected: false, now: now)
        network.start()
        if releasedForSleep {
            releasedForSleep = false
            onBluetoothChange?(true)
        }
    }

    func stop() {
        turnTimer?.cancel()
        turnTimer = nil
        turns?.interrupt()
        observers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
        observers = []
        tick?.cancel()
        tick = nil
        network.stop()
        finishReceiving()
    }

    func begin() {
        guard !sourceOpen else { return }
        sourceOpen = true
        preserveRecording = false
        router.end()
        if let turns {
            turns.sourceOpen = true
            if !turns.recorderStarted() { turns.request(hardware: true) }
            onChange?()
            return
        }
        router.begin(local: readIdle(), now: now)
        if target == .remote { network.send(.start) }
        onChange?()
    }

    func restoreAudio() {
        guard !sourceOpen else { return } // watchdog restart keeps the current route
        sourceOpen = true
        turns?.sourceOpen = true
        preserveRecording = true
        if turns?.recorderStarted() != true {
            router.restoreAudio(unlocked: !sleeping && readIdle() != .max)
        }
        onChange?()
    }

    var prefersRemote: Bool {
        config.role == .host && connected && router.preferred(local: readIdle(), now: now) == .remote
    }

    // Physical modifiers may reach both Macs via Universal Control. Give
    // the receiver's native shortcut a chance to acknowledge the same press.
    func remoteShortcut() {
        guard sourceOpen, prefersRemote else { return }
        let revision = routeRevision
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(260))
            guard let self, self.routeRevision == revision, self.sourceOpen, self.prefersRemote else { return }
            if self.target == .remote {
                self.pauseRemote()
            } else {
                self.routeRemote()
            }
        }
    }

    private func pauseRemote() {
        guard target == .remote else { return }
        routeRevision += 1
        router.end()
        network.send(.stop)
        Log.write("接收端听写结束，录音豆等待下一次听写")
        onChange?()
    }

    private func routeRemote() {
        guard sourceOpen, !sleeping, connected, config.role == .host,
              router.preferred(local: .max, now: now) == .remote else { return }
        routeRevision += 1
        guard target != .remote else { return }
        if target == .local { onLocalInterrupt?() }
        audio.clearBuffer()
        router.end()
        router.begin(local: .max, now: now)
        network.send(.start)
        onChange?()
    }

    // The receiver has finished and the recorder is still streaming. The input method
    // can open the local microphone before the final modifier release or
    // without a complete HID gesture. Recover only an unassigned stream.
    private func recoverWaitingInput() {
        guard sourceOpen, target == .idle, localListening, !sleeping,
              config.role == .host, readIdle() != .max, !prefersRemote else { return }
        routeLocal()
    }

    private func routeLocal() {
        routeRevision += 1
        if target == .remote { pauseRemote() }
        guard target != .local else { return }
        audio.clearBuffer()
        router.end()
        router.restoreAudio(unlocked: true)
        Log.write("检测到本机输入法收音，已恢复录音豆 → BlackHole 2ch")
        onChange?()
    }

    func listeningChanged(_ active: Bool, manual: Bool) {
        guard !sleeping else { return }
        if let turns {
            Log.write(active ? "输入法麦克风开启" : "输入法麦克风关闭")
            turns.tick()
            if active && !turns.busy && target == .idle && sourceOpen && config.role == .host && !prefersRemote {
                localListening = true
                recoverWaitingInput()
                localListening = false
            }
            return
        }
        if config.role == .receiver && !direct {
            guard receiving || manual || manualReceiverActive else { return }
            manualReceiverActive = active && manual
            if receiving { dictation.observeListening(active) }
            if network.supportsDictation && (!active || (manual && activity != .max)) {
                network.send(.dictation(active))
            }
        } else {
            localListening = active && sourceOpen && readIdle() != .max
            guard localListening else { return }
            if manual { routeLocal() }
            else { recoverWaitingInput() }
        }
    }

    func deliver(_ frame: [UInt8], pcm: AVAudioPCMBuffer) -> Float {
        switch target {
        case .local: return audio.feed(pcm, gain: 2.0)
        case .remote: forward(frame)
        case .idle, .interrupted: break
        }
        return 0
    }

    func forward(_ frame: [UInt8]) {
        guard target == .remote, frame.count <= 1275, !frame.isEmpty else { return }
        network.send(.opus(Data(frame)))
    }

    func end() {
        guard sourceOpen else { return }
        turns?.sourceOpen = false
        turns?.finish()
        sourceOpen = false
        localListening = false
        routeRevision += 1
        if turns == nil && target == .remote { network.send(.stop) }
        router.end()
        onChange?()
    }

    func interruptStream() {
        turns?.interrupt()
        preserveRecording = true
        routeRevision += 1
        if turns == nil && target == .remote { network.send(.stop) }
        router.interrupt()
        onChange?()
    }

    func detachBluetooth() {
        guard sourceOpen else { return }
        turns?.sourceOpen = false
        turns?.interrupt()
        sourceOpen = false
        localListening = false
        if target == .local { router.end(); onChange?() }
        else { interruptStream() }
    }

    private func interruptLocal() {
        if let turns, turns.busy && (target == .local || receiving || sleeping || usingBuiltIn) {
            preserveRecording = true
            turns.interrupt()
            router.interrupt()
        }
        localListening = false
        manualReceiverActive = false
        if receiving {
            network.send(.activity(.max))
            finishReceiving()
        }
        if target == .local {
            preserveRecording = true
            routeRevision += 1
            router.interrupt()
            onLocalInterrupt?()
            onChange?()
        }
    }

    private func process(_ packet: FollowPacket) {
        switch packet {
        case .serialSubscription(let enabled):
            guard config.role == .host else { return }
            peerWantsSerial = enabled
            peerReceipt = nil
            if enabled { recorderChanged() }
            onChange?()
        case .serialUpdate(let serial):
            guard config.role == .receiver, requestedSerial,
                  let receipt = recorderPreferences?.receive(serial) else { return }
            network.send(.serialReceipt(receipt))
            onChange?()
        case .serialReceipt(let receipt):
            guard config.role == .host, peerWantsSerial else { return }
            peerReceipt = receipt
            Log.write("接收端序列号同步结果：\(receipt)")
            onChange?()
        case .turn(let message):
            if let turns {
                turns.connect(supported: network.supportsTurns)
                turns.packet(message)
                if case .hello = message { reportReceiverMode() }
                if case .bluetooth(let mode) = message, turns.compatible {
                    hostHandoff.report(mode)
                    Log.write("接收端蓝牙模式：\(mode)")
                }
            } else if case .hello = message, config.role == .host { network.send(.turn(.hello(0))) }
        case .activity(let idle):
            router.report(idle, now: now)
            if idle == .max && target == .remote { interruptStream() }
            refreshStatus()
        case .dictation(let active):
            guard turns == nil else { return }
            if active { routeRemote() }
            else { pauseRemote() }
        case .start:
            guard turns == nil else { network.send(.activity(.max)); return }
            guard activity != .max, decoder == nil, let newDecoder = try? OpusDecoder() else {
                network.send(.activity(.max))
                return
            }
            if finishing { finishReceiving() }
            generation += 1
            decoder = newDecoder
            audio.clearBuffer()
            if manualReceiverActive { dictation.observeListening(true) }
            else { dictation.start() }
            onChange?()
        case .opus(let data):
            guard let decoder, let pcm = try? decoder.decode(Array(data)) else { return }
            _ = audio.feed(pcm, gain: 2.0)
        case .stop:
            guard turns == nil else { return }
            guard decoder != nil else { return }
            decoder = nil
            finishing = true
            let token = generation
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(180))
                guard let self, self.generation == token else { return }
                self.finishReceiving()
            }
        case .heartbeat: break
        }
    }

    private func refreshStatus() {
        let value = status
        guard value != lastStatus else { return }
        lastStatus = value
        onChange?()
    }

    private func finishReceiving() {
        guard receiving else { return }
        generation += 1
        decoder = nil
        finishing = false
        audio.clearBuffer()
        dictation.finish()
        onChange?()
    }
}
