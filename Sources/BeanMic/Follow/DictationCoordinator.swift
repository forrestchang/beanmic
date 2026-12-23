// SPDX-License-Identifier: Apache-2.0
import Foundation

/// One host revision covers exactly one start and its eventual stop.
/// Receiver requests cite the revision visible BEFORE the physical gesture.
/// TLS/TCP ordering bounds the replay memory to two high-water marks.
@MainActor
final class DictationCoordinator {
    enum Phase: String { case idle = "待机", starting = "等待麦克风", active = "听写中", stopping = "等待结束", blocked = "等待对端确认" }
    let role: FollowRole
    let preset: InternalTrigger
    var clock: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    var send: (TurnPacket) -> Void = { _ in }
    var changed: () -> Void = {}
    var local: () -> Presence
    var route: (Owner?) -> Bool = { _ in true }
    var toggle: (DictationRoute.Intent) -> Bool
    var mic: () -> Bool?
    private(set) var direct = false
    private var pairedRevision: UInt64 = 0
    func setDirect(_ value: Bool) {
        guard value != direct else { return }
        interrupt()
        direct = value
        if !value { epoch = pairedRevision }
        cooldown = clock()+0.35
    }
    var remoteActive: Bool { owner != nil && owner != here && phase == .active }
    var sourceOpen = false
    var builtInEnabled = false
    var startBuiltIn: (@escaping () -> Bool) -> Bool = { _ in false }
    var stopBuiltIn: () -> Void = {}
    private var peerBuiltIn = false
    private(set) var usingBuiltIn = false
    private var frameDeadline = Double.infinity
    private var localBuiltIn: Bool { usingBuiltIn && owner == here }
    var deferStart: () -> Bool = { false }
    private var peerPreset: UInt8?
    private var peer: (Presence,TimeInterval)?
    private var online = false
    private var lastPresence = -Double.infinity
    private var epoch: UInt64 = 0
    private var sequence: UInt64 = 0
    private var lastRequest: UInt64 = 0
    private var lastGrant: UInt64 = 0
    private var pending: (at:TimeInterval, source:String)?
    private var cooldown = -Double.infinity
    private var deadline = Double.infinity
    private var postedStop = false
    private var ownsTrigger = false
    private var cancelStart = false
    private var orphanUntil: TimeInterval = 0
    private(set) var phase: Phase = .idle
    private(set) var owner: Owner?
    private(set) var last: Owner?
    private(set) var lastEvent = "等待请求"
    var busy: Bool { owner != nil || pending != nil }
    var leader: Bool { role == .host || direct }
    private var here: Owner { role == .host ? .host : .receiver }
    var compatible: Bool { peerPreset != nil && peerPreset != 0 && peerPreset != preset.rawValue }
    var peerStatus: String {
        if !online { return "离线" }
        guard let peerPreset else { return "未协商 · 请两端升级并开启接管" }
        return "v2 · " + (compatible ? "兼容" : peerPreset == 0 ? "对端未开启" : "内部键冲突")
    }
    var expected: String {
        guard leader else { return "由主机决定" }
        if direct { return here.title }
        if online && !compatible { return "等待配套版本" }
        return Presence.choose(local(), remotePresence, last:last).0?.title ?? "暂不可用"
    }
    private var remotePresence: Presence? {
        guard let (sample,t) = peer, clock()-t < 1.2 else { return nil }
        return sample.aged(clock()-t)
    }

    init(role: FollowRole, preset: InternalTrigger, local: @escaping () -> Presence,
         mic: @escaping () -> Bool? = { DictationShortcut.isListening },
         toggle: @escaping (DictationRoute.Intent) -> Bool = { DictationShortcut.commit(plainKeyFlags: [], intent: $0) }) {
        self.role = role
        if role == .host { epoch = UInt64.random(in: 1..<(1 << 48)) }
        self.preset = preset
        self.local = local
        self.mic = mic
        self.toggle = toggle
    }

    private func log(_ message: String) {
        lastEvent = message
        Log.write("听写 #\(epoch) \(message)")
        changed()
    }

    func connect(supported: Bool) {
        guard !online else { return }
        online = true
        if role == .receiver && supported { send(.hello(preset.rawValue)) }
    }

    func disconnect() {
        online = false
        peerPreset = nil
        peerBuiltIn = false
        peer = nil
        lastGrant = 0
        lastRequest = 0
        if !direct { pending = nil }
        if !direct && (owner == .receiver || role == .receiver) {
            interrupt()
            cooldown = clock() + 3
        }
        pairedRevision = 0
        if role == .receiver && !direct { epoch = 0 }
    }

    func interrupt() {
        pending = nil
        if owner == here && ownsTrigger && !postedStop {
            if mic() == true { _ = toggle(.finish) }
            else if phase == .starting || cancelStart {
                // An asynchronously posted chord may complete after a transport loss.
                orphanUntil = clock()+2
            }
        }
        if owner == .receiver && role == .host && online { send(.finish(epoch)) }
        if owner == .receiver && !leader && online { send(.result(epoch,.failed)) }
        if owner != nil { reset("中断，禁止自动改投") }
    }

    func request(hardware: Bool = false) {
        if !leader {
            guard online, compatible, epoch > 0 else { log("等待兼容主机"); return }
            sequence &+= 1
            send(.presence(local()))
            send(.request(sequence,epoch))
            log("接收端请求 \(sequence)")
            return
        }
        receiveIntent(hardware ? "录音豆" : here.title)
    }

    private func receiveIntent(_ source: String) {
        guard clock() >= orphanUntil else { log("等待前一次触发收尾"); return }
        guard clock() >= cooldown, pending == nil else { log("合并重复请求 · " + source); return }
        if owner != nil {
            if phase == .active { finish() }
            else { log("忽略重复请求 · " + source) }
            return
        }
        guard sourceOpen || (direct ? builtInEnabled : peerBuiltIn) else { log("请先开启录音豆"); return }
        guard !deferStart() else { log("等待主机让出蓝牙，暂不启动新听写"); return }
        guard direct || !online || compatible else { log("双机接管未就绪，禁止触发"); return }
        pending = (clock(),source)
        log("收到请求 · " + source)
    }

    func space() {
        guard owner != nil else { return }
        if !leader && owner == .host { send(.space(epoch)); return }
        finish()
    }

    func finish() {
        pending = nil
        guard let owner, phase == .active || phase == .starting else { return }
        if localBuiltIn && !ownsTrigger { complete(.failed); return }
        let starting = phase == .starting
        phase = .stopping
        deadline = clock()+2
        if owner == here {
            cancelStart = starting
            stopLocal()
        } else if leader {
            send(.finish(epoch))
        }
        log("请求结束 · " + owner.title)
    }

    private func stopLocal() {
        guard !postedStop, ownsTrigger, mic() == true else { return }
        postedStop = true
        _ = toggle(.finish)
    }

    func packet(_ p: TurnPacket) {
        guard online else { return }
        if case .hello(let code) = p {
            guard peerPreset == nil else { return }
            peerPreset = code
            if role == .host {
                send(.hello(preset.rawValue))
                if compatible && (owner != .host || phase == .active) { send(.state(epoch,owner)) }
            }
            log(peerStatus)
            return
        }
        guard compatible else { return }
        if case .state(let n,_) = p { pairedRevision = n }
        if direct { return }
        switch p {
        case .builtInAvailable(let enabled) where role == .host: peerBuiltIn = enabled
        case .presence(let value) where leader: peer = (value,clock())
        case .request(let n,let seen) where leader:
            guard n > lastRequest else { log("重复请求 \(n)"); return }
            lastRequest = n
            guard seen == epoch else { log("丢弃过期请求 \(n)"); return }
            receiveIntent("接收端 \(n)")
        case .space(let id) where leader && id == epoch && owner == .host: finish()
        case .state(let n,let target) where !leader && n >= epoch:
            guard n != epoch || owner == target || epoch == 0 else { return }
            if n == epoch && owner != nil { return }
            if (ownsTrigger || localBuiltIn) && n > epoch { interrupt() }
            epoch = n
            owner = target
            phase = target == nil ? .idle : .starting
            if target == .host { phase = .active; last = target }
            changed()
        case .grant(let n) where !leader && n == epoch && n > lastGrant && owner == .receiver:
            lastGrant = n
            execute()
        case .grantBuiltIn(let n) where !leader && n == epoch && n > lastGrant && owner == .receiver:
            lastGrant = n
            usingBuiltIn = true
            execute()
        case .switchToRecorder(let n) where !leader && n == epoch:
            _ = recorderStarted()
        case .finish(let n) where !leader && n == epoch && owner == .receiver: finish()
        case .result(let id,let result) where leader && id == epoch && owner == .receiver:
            switch result {
            case .listening:
                guard phase == .starting else { return }
                phase = .active
                last = owner
                log("接收端已确认麦克风")
            case .ended,.failed: reset(result == .ended ? "接收端结束" : "接收端启动失败")
            }
        default: break
        }
    }

    private func decide() {
        guard let intent = pending else { return }
        let age = clock()-intent.at
        if online && !direct {
            guard compatible, let (_,seen) = peer, seen >= intent.at, age >= 0.12 else {
                if age > 1.1 { pending = nil; log("未收到最新活动，放弃本次请求") }
                return
            }
        }
        pending = nil
        guard !deferStart(), age < 1.5 else { return }
        let choice = direct ? (Optional(here),"智能独立") : Presence.choose(local(),remotePresence,last:last)
        guard let selected = choice.0 else { log(choice.1); return }
        if !sourceOpen {
            guard selected == .receiver, direct ? builtInEnabled : peerBuiltIn else {
                log("请先开启录音豆")
                return
            }
            usingBuiltIn = true
        }
        epoch &+= 1
        owner = selected
        cooldown = clock()+0.55
        deadline = clock() + (usingBuiltIn ? 5 : 2.2)
        phase = .starting
        log("\(intent.source) → \(selected.title) · \(choice.1)")
        if online && compatible && !direct && selected == .receiver { send(.state(epoch,selected)) }
        if selected == here { execute() }
        else if usingBuiltIn { send(.grantBuiltIn(epoch)) }
        else if route(.receiver) { send(.grant(epoch)) }
        else { reset("远端音频未就绪") }
    }

    private func execute() {
        guard clock() >= orphanUntil, local().ready, mic() == false else { complete(.failed); return }
        if usingBuiltIn {
            let id = epoch
            frameDeadline = clock() + 2.5
            guard builtInEnabled, startBuiltIn({ [weak self] in
                guard let self, self.epoch == id, self.localBuiltIn, self.clock() < self.frameDeadline else { return false }
                self.frameDeadline = self.clock() + 1.5
                if !self.ownsTrigger {
                    guard self.phase == .starting, self.local().ready, self.mic() == false else {
                        self.complete(.failed)
                        return false
                    }
                    self.trigger()
                }
                return self.ownsTrigger && self.localBuiltIn
            }) else { complete(.failed); return }
            return
        }
        guard route(here) else { complete(.failed); return }
        trigger()
    }

    /// Preserve the existing dictation turn when the recorder starts mid-sentence.
    func recorderStarted() -> Bool {
        guard usingBuiltIn, owner == .receiver else { return false }
        guard phase == .active || phase == .starting else { return true }
        if localBuiltIn { stopBuiltIn() }
        usingBuiltIn = false
        if owner == here && !ownsTrigger { execute() }
        else if !route(.receiver) { interrupt() }
        else if owner != here { send(.switchToRecorder(epoch)) }
        changed()
        return true
    }

    private func trigger() {
        guard toggle(.start) else { complete(.failed); return }
        ownsTrigger = true
        deadline = clock()+1.6
        log("本机触发一次，等待输入法收音")
    }

    func tick() {
        if clock() < orphanUntil && mic() == true {
            orphanUntil = 0
            _ = toggle(.finish)
            log("中断后收到迟到的麦克风开启，已请求结束")
        }
        if role == .receiver && !direct && compatible && clock()-lastPresence >= 0.095 {
            lastPresence = clock()
            send(.presence(local()))
        }
        if leader { decide() }
        guard let owner else { return }
        if localBuiltIn && (clock() >= frameDeadline || !builtInEnabled ||
                            phase == .blocked || (phase == .stopping && clock() > deadline)) {
            interrupt()
            return
        }
        if owner == here && ownsTrigger {
            let value = mic()
            if phase == .starting && value == true {
                phase = .active
                last = here
                if !leader { send(.result(epoch,.listening)) }
                else if online && compatible && !direct { send(.state(epoch,here)) }
                log("本机麦克风已确认")
            } else if phase == .stopping && value == true { stopLocal() }
            if value == false && (phase == .active || (phase == .stopping && (!cancelStart || postedStop))) {
                complete(.ended)
            } else if clock() > deadline && phase != .active && phase != .blocked {
                if value == false { complete(.failed) }
                else { phase = .blocked; log("麦克风状态未确认，禁止重发") }
            } else if phase == .blocked && value == false { complete(.ended) }
        } else if leader && clock() > deadline && (phase == .starting || phase == .stopping) {
            phase = .blocked
            send(.finish(epoch))
            log("对端确认超时，禁止改投")
        }
    }

    private func complete(_ result: TurnResult) {
        if !leader && online { send(.result(epoch,result)) }
        reset(result == .ended ? "麦克风已关闭" : "执行未确认，不重试")
    }

    private func reset(_ message: String) {
        if localBuiltIn { stopBuiltIn() }
        usingBuiltIn = false
        let wasLocal = ownsTrigger || leader || owner == here
        ownsTrigger = false
        cancelStart = false
        postedStop = false
        owner = nil
        phase = .idle
        pending = nil
        cooldown = clock()+0.25
        if wasLocal { _ = route(nil) }
        if leader {
            epoch &+= 1
            if online && compatible && !direct { send(.state(epoch,nil)) }
        }
        log(message)
    }
}
