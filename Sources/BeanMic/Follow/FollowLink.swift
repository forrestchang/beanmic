// SPDX-License-Identifier: Apache-2.0

import Foundation
import Network

/// A single ordered stream carries both control messages and bounded Opus packets.
/// All callbacks and writes run on the main queue, never on the Core Audio callback.
@MainActor
final class FollowLink {
    static let serviceType = "_beanmic._tcp"
    private let role: FollowRole
    private let key: PairingKey
    private var listener: NWListener?
    private var browser: NWBrowser?
    private var connection: NWConnection?
    private var timer: DispatchSourceTimer?
    private var endpoint: NWEndpoint?
    private(set) var supportsSerialSync = false
    private(set) var supportsBuiltIn = false
    private(set) var supportsHandoff = false
    private(set) var supportsTurns = false
    private(set) var supportsDictation = false
    private var nextAttempt = Date.distantPast
    private var expires = Date.distantPast
    private var queued = 0

    private(set) var ready = false
    private(set) var status = "等待配对连接" {
        didSet { if oldValue != status { onChange?() } }
    }
    var onChange: (() -> Void)?
    var onDisconnect: (() -> Void)?
    var onPacket: ((FollowPacket) -> Void)?
    var activity: () -> UInt32 = { .max }

    init(role: FollowRole, key: PairingKey) {
        self.role = role
        self.key = key
    }

    func start() {
        guard timer == nil, role != .standalone else { return }
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now(), repeating: .milliseconds(100), leeway: .milliseconds(10))
        timer.setEventHandler { [weak self] in self?.tick() }
        self.timer = timer
        timer.resume()
    }

    func stop() {
        timer?.cancel()
        timer = nil
        browser?.cancel()
        browser = nil
        listener?.cancel()
        listener = nil
        endpoint = nil
        disconnect()
    }

    private func tick() {
        if connection != nil {
            if Date() > expires { disconnect(); return }
            if ready {
                MacActivity.samplePointer()
                send(role == .host ? .heartbeat : .activity(activity()))
            }
        }
        guard Date() >= nextAttempt else { return }
        if role == .host && listener == nil { advertise() }
        if role == .receiver {
            if browser == nil { discover() }
            if connection == nil, let endpoint {
                attach(NWConnection(to: endpoint, using: key.parameters()))
            }
        }
    }

    private func advertise() {
        do {
            let server = try NWListener(using: key.parameters())
            listener = server
            server.service = NWListener.Service(name: key.service, type: Self.serviceType, txtRecord: NWTXTRecord(["dictation": "1", "turn": "2", "handoff": "1", "builtin": "1", "serial": "1"]))
            server.stateUpdateHandler = { [weak self, weak server] state in
                MainActor.assumeIsolated {
                    guard let self, let server, self.listener === server else { return }
                    switch state {
                    case .failed:
                        server.cancel()
                        self.listener = nil
                        self.nextAttempt = Date().addingTimeInterval(3)
                        self.status = "无法发布主机，请检查本地网络权限"
                    case .waiting: self.status = "等待本地网络权限"
                    case .ready: if !self.ready { self.status = "等待接收端连接" }
                    default: break
                    }
                }
            }
            server.newConnectionHandler = { [weak self, weak server] peer in
                MainActor.assumeIsolated {
                    guard let self, let server, self.listener === server, self.connection == nil else {
                        peer.cancel()
                        return
                    }
                    self.attach(peer)
                }
            }
            server.start(queue: .main)
        } catch {
            status = "启动监听失败，正在重试"
            nextAttempt = Date().addingTimeInterval(3)
        }
    }

    private func discover() {
        let scanner = NWBrowser(for: .bonjourWithTXTRecord(type: Self.serviceType, domain: "local."), using: .tcp)
        browser = scanner
        scanner.stateUpdateHandler = { [weak self, weak scanner] state in
            MainActor.assumeIsolated {
                guard let self, let scanner, self.browser === scanner else { return }
                switch state {
                case .failed:
                    scanner.cancel()
                    self.endpoint = nil
                    self.browser = nil
                    self.nextAttempt = Date().addingTimeInterval(3)
                    self.status = "搜索失败，请检查本地网络权限"
                case .waiting: self.status = "等待本地网络权限"
                case .ready: if !self.ready { self.status = "正在搜索配对主机…" }
                default: break
                }
            }
        }
        scanner.browseResultsChangedHandler = { [weak self, weak scanner] results, _ in
            MainActor.assumeIsolated {
                guard let self, let scanner, self.browser === scanner else { return }
                let match = results.first {
                    guard case .service(let name, _, _, _) = $0.endpoint else { return false }
                    return name == self.key.service
                }
                self.endpoint = match?.endpoint
                if case .bonjour(let txt) = match?.metadata {
                    self.supportsSerialSync = txt.dictionary["serial"] == "1"
                    self.supportsBuiltIn = txt.dictionary["builtin"] == "1"
                    self.supportsHandoff = txt.dictionary["handoff"] == "1"
                    self.supportsTurns = txt.dictionary["turn"] == "2"
                    self.supportsDictation = txt.dictionary["dictation"] == "1"
                } else {
                    self.supportsSerialSync = false
                    self.supportsBuiltIn = false
                    self.supportsHandoff = false
                    self.supportsTurns = false
                    self.supportsDictation = false
                }
            }
        }
        scanner.start(queue: .main)
    }

    func attach(_ peer: NWConnection) {
        connection = peer
        expires = Date().addingTimeInterval(6)
        peer.stateUpdateHandler = { [weak self, weak peer] state in
            MainActor.assumeIsolated {
                guard let self, let peer, self.connection === peer else { return }
                switch state {
                case .ready:
                    self.ready = true
                    self.expires = Date().addingTimeInterval(2)
                    self.status = "加密连接已建立"
                    self.receive(peer, bodySize: nil)
                    self.send(self.role == .host ? .heartbeat : .activity(self.activity()))
                case .failed, .cancelled, .waiting: self.disconnect()
                default: break
                }
            }
        }
        peer.start(queue: .main)
    }

    private func disconnect() {
        let wasReady = ready
        ready = false
        let peer = connection
        connection = nil
        queued = 0
        peer?.cancel()
        nextAttempt = Date().addingTimeInterval(1)
        if wasReady { onDisconnect?() }
        status = role == .host ? "等待接收端连接" : "正在搜索配对主机…"
    }

    func send(_ packet: FollowPacket) {
        guard ready, let peer = connection else { return }
        // Do not accumulate stale audio on a congested network. Never drop a stop in isolation.
        guard queued < 25 else { disconnect(); return }
        queued += 1
        peer.send(content: packet.wire, completion: .contentProcessed { [weak self, weak peer] error in
            MainActor.assumeIsolated {
                guard let self, let peer, self.connection === peer else { return }
                self.queued -= 1
                if error != nil { self.disconnect() }
            }
        })
    }

    private func receive(_ peer: NWConnection, bodySize: Int?) {
        let length = bodySize ?? 2
        peer.receive(minimumIncompleteLength: length, maximumLength: length) { [weak self, weak peer] data, _, done, error in
            MainActor.assumeIsolated {
                guard let self, let peer, self.connection === peer else { return }
                guard error == nil, let data, data.count == length else { self.disconnect(); return }
                if bodySize == nil {
                    let size = data.reduce(0) { ($0 << 8) | Int($1) }
                    guard (1...FollowPacket.maxPayload).contains(size) else { self.disconnect(); return }
                    self.receive(peer, bodySize: size)
                } else {
                    guard let packet = FollowPacket(payload: data, for: self.role) else { self.disconnect(); return }
                    self.expires = Date().addingTimeInterval(2)
                    self.onPacket?(packet)
                    if done { self.disconnect() } else { self.receive(peer, bodySize: nil) }
                }
            }
        }
    }
}
