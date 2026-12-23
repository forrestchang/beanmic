// SPDX-License-Identifier: Apache-2.0

import AVFoundation
import Foundation
import Network
import Testing
@testable import BeanMic

@Test @MainActor func encryptedFollowLoopback() async throws {
    let key = PairingKey()
    let server = FollowLink(role: .host, key: key)
    let client = FollowLink(role: .receiver, key: key)
    let params = key.parameters()
    params.requiredInterfaceType = .loopback
    let listener = try NWListener(using: params)
    defer { listener.cancel(); server.stop(); client.stop() }
    var received: [FollowPacket] = []
    var idle: UInt32?
    listener.newConnectionHandler = { peer in MainActor.assumeIsolated { server.attach(peer) } }
    server.onPacket = { if case .activity(let value) = $0 { idle = value } }
    client.activity = { 123 }
    client.onPacket = { if $0 != .heartbeat { received.append($0) } }
    listener.start(queue: .main)
    for _ in 0..<100 where (listener.port?.rawValue ?? 0) == 0 { try await Task.sleep(for: .milliseconds(20)) }
    let port = try #require(listener.port)
    client.attach(NWConnection(host: "127.0.0.1", port: port, using: key.parameters()))
    for _ in 0..<150 where idle == nil { try await Task.sleep(for: .milliseconds(20)) }
    try #require(idle == 123)
    let messages: [FollowPacket] = [.start, .opus(Data(repeating: 0x31, count: 160)), .stop]
    messages.forEach { server.send($0) }
    for _ in 0..<100 where received.count < 3 { try await Task.sleep(for: .milliseconds(20)) }
    #expect(received == messages)
}

@Test @MainActor func wrongPairingKeyCannotJoin() async throws {
    let key = PairingKey()
    let server = FollowLink(role: .host, key: key)
    let other = PairingKey()
    let client = FollowLink(role: .receiver, key: other)
    let params = key.parameters()
    params.requiredInterfaceType = .loopback
    let listener = try NWListener(using: params)
    defer { listener.cancel(); server.stop(); client.stop() }
    var reachedServer = false
    var accepted = false
    server.onPacket = { _ in accepted = true }
    client.onPacket = { _ in accepted = true }
    listener.newConnectionHandler = { peer in
        MainActor.assumeIsolated {
            reachedServer = true
            server.attach(peer)
        }
    }
    listener.start(queue: .main)
    for _ in 0..<100 where (listener.port?.rawValue ?? 0) == 0 { try await Task.sleep(for: .milliseconds(20)) }
    let port = try #require(listener.port)
    client.attach(NWConnection(host: "127.0.0.1", port: port, using: other.parameters()))
    for _ in 0..<100 where client.status == "等待配对连接" { try await Task.sleep(for: .milliseconds(20)) }
    #expect(reachedServer)
    #expect(!client.ready && !server.ready)
    #expect(!accepted)
    #expect(client.status != "等待配对连接")
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["BEANMIC_TEST_BONJOUR"] == "1"))
@MainActor func discoverAndReconnect() async throws {
    let key = PairingKey()
    let server = FollowLink(role: .host, key: key)
    let client = FollowLink(role: .receiver, key: key)
    defer { server.stop(); client.stop() }
    var reports = 0
    server.onPacket = { if case .activity(42) = $0 { reports += 1 } }
    client.activity = { 42 }
    server.start()
    client.start()
    for _ in 0..<120 where reports < 2 { try await Task.sleep(for: .milliseconds(100)) }
    try #require(reports >= 2)
    client.stop()
    for _ in 0..<40 where server.ready { try await Task.sleep(for: .milliseconds(100)) }
    try #require(!server.ready)
    reports = 0
    client.start()
    for _ in 0..<120 where reports < 2 { try await Task.sleep(for: .milliseconds(100)) }
    #expect(reports >= 2)
}

private final class SampleSink: FollowAudioOutput {
    var isRunning = true
    var samples = 0
    func ensureRunning() throws {}
    func ensureDeviceUnmutedAndFullVolume() {}
    func clearBuffer() {}
    func feed(_ pcm: AVAudioPCMBuffer, gain: Float) -> Float {
        samples += Int(pcm.frameLength)
        return 0
    }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["BEANMIC_TEST_BONJOUR"] == "1"))
@MainActor func routeAndDecodeOverBonjour() async throws {
    let key = PairingKey()
    var hostIdle: UInt32 = 10_000
    var receiverIdle: UInt32 = 50
    var shortcutCount = 0
    let sink = SampleSink()
    let host = try #require(FollowSession(config: .init(role: .host, key: key), audio: SampleSink(),
                                          readIdle: { hostIdle }, canTrigger: { true }))
    let receiver = try #require(FollowSession(config: .init(role: .receiver, key: key), audio: sink,
        readIdle: { receiverIdle }, canTrigger: { true },
        dictation: DictationShortcut(listening: { nil }, post: { _ in shortcutCount += 1; return true })))
    host.start()
    receiver.start()
    defer { host.stop(); receiver.stop() }
    for _ in 0..<120 where host.status != "下次输入 · 接收端" { try await Task.sleep(for: .milliseconds(100)) }
    host.begin()
    try #require(host.target == .remote)
    hostIdle = 1
    receiverIdle = 6000
    // A standard 20 ms Opus silence packet, decoded through the production AudioToolbox path.
    for _ in 0..<5 { host.forward([0xf8, 0xff, 0xfe]) }
    for _ in 0..<50 where sink.samples == 0 { try await Task.sleep(for: .milliseconds(20)) }
    #expect(sink.samples > 0)
    #expect(shortcutCount == 1)
    #expect(host.target == .remote)
    host.end()
    for _ in 0..<50 where shortcutCount < 2 { try await Task.sleep(for: .milliseconds(20)) }
    #expect(shortcutCount == 2)
    #expect(!receiver.receiving)
    host.begin()
    #expect(host.target == .local)
    host.end()
    #expect(shortcutCount == 2)

    // Lock the receiver during an active session. Both sides must stop,
    // and the host must not transfer this session to the local input field.
    hostIdle = 10_000
    receiverIdle = 1
    for _ in 0..<40 where host.status != "下次输入 · 接收端" { try await Task.sleep(for: .milliseconds(50)) }
    host.begin()
    for _ in 0..<40 where !receiver.receiving { try await Task.sleep(for: .milliseconds(50)) }
    try #require(receiver.receiving)
    receiverIdle = .max
    for _ in 0..<60 where receiver.receiving || host.target != .interrupted {
        try await Task.sleep(for: .milliseconds(50))
    }
    #expect(!receiver.receiving)
    #expect(host.target == .interrupted)
    #expect(shortcutCount == 4)
    host.end()
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["BEANMIC_TEST_BONJOUR"] == "1"))
@MainActor func smartReceiverSurvivesHostSleepAndDefersHandoff() async throws {
    let key = PairingKey()
    var hostChanges: [Bool] = [], receiverChanges: [Bool] = []
    var pendingCleanup = false
    var shortcuts = 0
    let host = try #require(FollowSession(config: .init(role: .host, key: key), audio: SampleSink(),
                                          readIdle: { 3000 }, canTrigger: { true }))
    let config = FollowConfig(role: .receiver, key: key, smartStandalone: true)
    let receiver = try #require(FollowSession(config: config, audio: SampleSink(),
        readIdle: { 10 }, canTrigger: { true },
        dictation: DictationShortcut(listening: { nil }, post: { _ in shortcuts += 1; return true })))
    host.onBluetoothChange = { hostChanges.append($0) }
    receiver.onBluetoothChange = { receiverChanges.append($0) }
    receiver.bluetoothBusy = { pendingCleanup }
    host.start()
    receiver.start()
    defer { receiver.stop(); host.stop() }
    for _ in 0..<100 where host.status != "下次输入 · 接收端" { try await Task.sleep(for: .milliseconds(100)) }
    try #require(host.status == "下次输入 · 接收端")
    host.sleep()
    #expect(hostChanges == [false])
    for _ in 0..<115 where !receiver.direct { try await Task.sleep(for: .milliseconds(100)) }
    try #require(receiver.direct)
    #expect(receiverChanges == [true])
    receiver.begin()
    try #require(receiver.target == .local)
    host.wake()
    #expect(hostChanges == [false, true])
    for _ in 0..<100 where !receiver.connected { try await Task.sleep(for: .milliseconds(100)) }
    try #require(receiver.connected)
    try await Task.sleep(for: .milliseconds(4200))
    #expect(receiver.direct)
    #expect(host.status == "下次输入 · 本机")
    #expect(shortcuts == 0)
    pendingCleanup = true
    receiver.end()
    try await Task.sleep(for: .milliseconds(1200))
    #expect(receiver.direct)
    pendingCleanup = false
    for _ in 0..<40 where host.status != "下次输入 · 接收端" { try await Task.sleep(for: .milliseconds(100)) }
    #expect(!receiver.direct)
    #expect(receiverChanges == [true, false])
    #expect(host.status == "下次输入 · 接收端")
    #expect(receiver.config.key == key)
    #expect(shortcuts == 0)
}

@Test @MainActor func reattachDeliversRealSamplesWithoutANewDictation() throws {
    var idle: UInt32 = 0
    let sink = SampleSink()
    let session = try #require(FollowSession(config: .init(role: .host, key: PairingKey()), audio: sink,
        readIdle: { idle }, canTrigger: { true }))
    let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1))
    let pcm = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 960))
    pcm.frameLength = 960
    session.restoreAudio()
    #expect(session.target == .local)
    #expect(session.preserveRecording)
    _ = session.deliver([], pcm: pcm)
    #expect(sink.samples == 960)
    session.detachBluetooth()
    session.restoreAudio()
    _ = session.deliver([], pcm: pcm)
    #expect(sink.samples == 1920)
    session.detachBluetooth()
    idle = .max
    session.restoreAudio()
    #expect(session.target == .interrupted)
    idle = 1
    session.listeningChanged(true, manual: false)
    session.restoreAudio() // watchdog cannot undo privacy interruption
    _ = session.deliver([], pcm: pcm)
    #expect(sink.samples == 1920)
    session.listeningChanged(true, manual: true)
    _ = session.deliver([], pcm: pcm)
    #expect(sink.samples == 2880)
    session.end()
    session.begin()
    #expect(!session.preserveRecording)
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["BEANMIC_TEST_BONJOUR"] == "1"))
@MainActor func independentDictationsWithinOneRecorderStream() async throws {
    let key = PairingKey()
    var count = 0
    var listening = true
    var hostIdle: UInt32 = 5000
    let localSink = SampleSink()
    let host = try #require(FollowSession(config: .init(role: .host, key: key), audio: localSink,
        readIdle: { hostIdle }, canTrigger: { true }))
    let receiver = try #require(FollowSession(config: .init(role: .receiver, key: key), audio: SampleSink(),
        readIdle: { 10 }, canTrigger: { true },
        dictation: DictationShortcut(listening: { listening }, post: { _ in count += 1; return true })))
    host.start()
    receiver.start()
    defer { host.stop(); receiver.stop() }
    for _ in 0..<120 where !host.prefersRemote { try await Task.sleep(for: .milliseconds(100)) }
    try #require(host.prefersRemote)
    receiver.listeningChanged(true, manual: true)
    try await Task.sleep(for: .milliseconds(150))
    #expect(host.target == .idle)
    host.restoreAudio()
    #expect(host.target == .local)
    #expect(!receiver.receiving)
    host.remoteShortcut()
    receiver.listeningChanged(true, manual: true) // same UC gesture, native WeType started
    try await Task.sleep(for: .milliseconds(500))
    try #require(host.target == .remote && receiver.receiving)
    #expect(count == 0)
    listening = false
    receiver.listeningChanged(false, manual: false)
    try await Task.sleep(for: .milliseconds(450))
    #expect(host.target == .idle)
    #expect(!receiver.receiving)
    #expect(count == 0)
    // A shadow activation on the source Mac must not steal remote focus.
    host.listeningChanged(true, manual: false)
    #expect(host.target == .idle)
    host.listeningChanged(false, manual: false)
    hostIdle = 0
    // WeType opens before key release, or a key-up never arrives.
    host.listeningChanged(true, manual: false)
    #expect(host.target == .local)
    let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1))
    let pcm = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 960))
    pcm.frameLength = 960
    _ = host.deliver([], pcm: pcm)
    #expect(localSink.samples == 960)
    #expect(count == 0)
    host.listeningChanged(false, manual: false)
    hostIdle = 5000
    host.remoteShortcut() // only host saw the shared keyboard
    try await Task.sleep(for: .milliseconds(550))
    #expect(host.target == .remote)
    #expect(count == 1)
    hostIdle = 0
    host.listeningChanged(true, manual: false)
    #expect(host.target == .remote)
    host.listeningChanged(true, manual: true)
    #expect(host.target == .local)
    #expect(host.preserveRecording)
    host.end()
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["BEANMIC_TEST_BONJOUR"] == "1"))
@MainActor func v2DualGestureAndAudioOverTLS() async throws {
    let key = PairingKey()
    let a = SampleSink(), b = SampleSink()
    let host = try #require(FollowSession(config:.init(role:.host,key:key), audio:a,
        readIdle:{ 5000 }, canTrigger:{ true }, preset:.nine))
    let guest = try #require(FollowSession(config:.init(role:.receiver,key:key), audio:b,
        readIdle:{ 100 }, canTrigger:{ true }, preset:.eight))
    let h = try #require(host.turns), g = try #require(guest.turns)
    var hMic = false, gMic = false, hPosts = 0, gPosts = 0
    var focus: Owner = .receiver
    h.local = { Presence(idle:5,click:focus == .host ? 1 : 8000,focus:true,ready:true,listening:hMic) }
    g.local = { Presence(idle:5,click:focus == .host ? 8000 : 1,focus:true,ready:true,listening:gMic) }
    h.mic = { hMic }
    g.mic = { gMic }
    h.toggle = { _ in hPosts += 1; hMic.toggle(); return true }
    g.toggle = { _ in gPosts += 1; gMic.toggle(); return true }
    host.start()
    guest.start()
    defer { host.stop(); guest.stop() }
    for _ in 0..<140 where !h.compatible || !g.compatible { try await Task.sleep(for:.milliseconds(80)) }
    try #require(h.compatible && g.compatible)
    host.restoreAudio()
    let format = try #require(AVAudioFormat(standardFormatWithSampleRate:48000,channels:1))
    let pcm = try #require(AVAudioPCMBuffer(pcmFormat:format,frameCapacity:960))
    pcm.frameLength = 960
    for i in 0..<10 {
        let useGuest = i.isMultiple(of:2)
        focus = useGuest ? .receiver : .host
        let previousA = a.samples, previousB = b.samples
        if i != 2 { h.request() }
        g.request()
        for _ in 0..<80 where h.phase != .active { try await Task.sleep(for:.milliseconds(25)) }
        try #require(h.phase == .active && h.owner == focus)
        #expect(gMic == useGuest && hMic != gMic)
        focus = useGuest ? .host : .receiver
        _ = host.deliver([0xf8,0xff,0xfe],pcm:pcm)
        if useGuest {
            for _ in 0..<40 where b.samples == previousB { try await Task.sleep(for:.milliseconds(20)) }
            #expect(b.samples > previousB && a.samples == previousA)
        } else { #expect(a.samples > previousA && b.samples == previousB) }
        #expect(hPosts + gPosts == 2*i+1)
        if useGuest { g.space() } else { h.space() }
        for _ in 0..<80 where h.busy || g.busy { try await Task.sleep(for:.milliseconds(25)) }
        #expect(!h.busy && !g.busy && !hMic && !gMic)
        #expect(hPosts + gPosts == 2*i+2)
        try await Task.sleep(for:.milliseconds(300))
    }
    host.end()
    var frame: (() -> Bool)?
    var stopped = 0
    g.startBuiltIn = { frame = $0; return true }
    g.stopBuiltIn = { stopped += 1 }
    focus = .receiver
    g.request()
    h.request()
    for _ in 0..<80 where frame == nil { try await Task.sleep(for:.milliseconds(25)) }
    try #require(h.usingBuiltIn && guest.usingBuiltIn && !gMic && !hMic)
    #expect(host.target == .idle && !guest.receiving)
    try #require(frame?() == true)
    for _ in 0..<80 where h.phase != .active { try await Task.sleep(for:.milliseconds(25)) }
    try #require(gMic && h.phase == .active)
    host.begin()
    for _ in 0..<80 where !guest.receiving { try await Task.sleep(for:.milliseconds(25)) }
    #expect(stopped == 1 && frame?() == false && !guest.usingBuiltIn)
    #expect(host.target == .remote && guest.receiving && gMic && gPosts + hPosts == 21)
    let old = b.samples
    _ = host.deliver([0xf8,0xff,0xfe],pcm:pcm)
    for _ in 0..<40 where b.samples == old { try await Task.sleep(for:.milliseconds(20)) }
    #expect(b.samples > old)
    host.end()
    for _ in 0..<80 where h.busy || g.busy { try await Task.sleep(for:.milliseconds(25)) }
    #expect(!gMic && !hMic && gPosts + hPosts == 22)
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["BEANMIC_TEST_BONJOUR"] == "1"))
@MainActor func offlineReceiverRoutesActualPCMAndReopensAfterSpace() async throws {
    let sink = SampleSink()
    let receiver = try #require(FollowSession(
        config: .init(role: .receiver, key: PairingKey(), smartStandalone: true),
        audio: sink, readIdle: { 10 }, canTrigger: { true }, preset: .eight))
    let g = try #require(receiver.turns)
    var mic = false, posts = 0
    g.local = { Presence(idle: 0, click: 1, focus: true, ready: true, listening: mic) }
    g.mic = { mic }
    g.toggle = { _ in mic.toggle(); posts += 1; return true }
    receiver.start()
    defer { receiver.stop() }
    for _ in 0..<90 where !receiver.direct { try await Task.sleep(for: .milliseconds(100)) }
    try #require(receiver.direct && !receiver.connected)
    try await Task.sleep(for: .milliseconds(450))
    let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1))
    let pcm = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 960))
    pcm.frameLength = 960
    g.builtInEnabled = false // Users can keep the recorder-only workflow.
    g.request()
    g.tick()
    #expect(!g.busy && !g.sourceOpen && posts == 0)
    receiver.restoreAudio()
    #expect(posts == 0)
    for i in 1...3 {
        if i == 3 { receiver.end(); receiver.begin() } else { g.request() }
        if i == 2 { g.connect(supported: true); g.disconnect() }
        g.tick()
        try #require(g.phase == .active && g.owner == .receiver && mic)
        #expect(receiver.target == .local)
        _ = receiver.deliver([], pcm: pcm)
        #expect(sink.samples == 960 * i)
        g.space()
        g.tick()
        #expect(!mic && g.sourceOpen && posts == 2 * i)
        #expect(receiver.target == .idle)
        try await Task.sleep(for: .milliseconds(300))
    }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["BEANMIC_TEST_BONJOUR"] == "1"))
@MainActor func pairedSmartReceiverNegotiatesHostReleaseAndReturn() async throws {
    let key = PairingKey()
    let host = try #require(FollowSession(config: .init(role: .host, key: key),
        audio: SampleSink(), readIdle: { 1000 }, canTrigger: { true }, preset: .nine))
    let guest = try #require(FollowSession(config: .init(role: .receiver, key: key, smartStandalone: true),
        audio: SampleSink(), readIdle: { 1 }, canTrigger: { true }, preset: .eight))
    let h = try #require(host.turns), g = try #require(guest.turns)
    let sample = Presence(idle: 10, click: 0, focus: true, ready: true, listening: false)
    g.local = { sample }
    h.local = { sample }
    var changes: [Bool] = []
    host.onBluetoothChange = { changes.append($0) }
    host.start()
    guest.start()
    defer { guest.stop(); host.stop() }
    for _ in 0..<120 where !g.compatible { try await Task.sleep(for: .milliseconds(80)) }
    try #require(h.compatible && g.compatible)
    try await Task.sleep(for: .milliseconds(300))
    host.restoreAudio()
    guest.sleep()
    for _ in 0..<60 where host.connected { try await Task.sleep(for: .milliseconds(50)) }
    try #require(!host.connected)
    let time = ProcessInfo.processInfo.systemUptime
    var posts = 0
    h.toggle = { _ in posts += 1; return true }
    h.mic = { false }
    host.checkHostHandoff(networkAvailable: false, at: time)
    #expect(host.handoffPending)
    h.request()
    h.tick()
    #expect(!h.busy && posts == 0)
    host.checkHostHandoff(networkAvailable: false, at: time + 7)
    #expect(changes == [false])
    #expect(!h.sourceOpen && host.target == .idle && host.preserveRecording)
    guest.wake()
    for _ in 0..<100 where changes.count < 2 { try await Task.sleep(for: .milliseconds(80)) }
    #expect(changes == [false, true])
    #expect(g.compatible && h.compatible)
    #expect(!h.sourceOpen && !g.busy && !h.busy)
}

@Test @MainActor func hardwareOffStopsAudioAndNextPhysicalStartStillWorks() throws {
    let sink = SampleSink()
    let host = try #require(FollowSession(config: .init(role: .host, key: PairingKey()),
        audio: sink, readIdle: { 0 }, canTrigger: { true }, preset: .nine))
    let turns = try #require(host.turns)
    var mic = false, posts = 0, time = 1.0
    turns.local = { Presence(idle: 0, click: 0, focus: true, ready: true, listening: mic) }
    turns.clock = { time }
    turns.mic = { mic }
    turns.toggle = { _ in posts += 1; mic.toggle(); return true }
    let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1))
    let pcm = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 960))
    pcm.frameLength = 960
    host.begin()
    turns.tick()
    try #require(mic && host.target == .local)
    _ = host.deliver([], pcm: pcm)
    host.end()
    turns.tick()
    #expect(!mic && !turns.busy && !turns.sourceOpen)
    time += 2
    turns.request()
    turns.tick()
    _ = host.deliver([], pcm: pcm)
    #expect(posts == 2 && !mic && host.target == .idle)
    #expect(sink.samples == 960)
    time += 2
    host.begin()
    turns.tick()
    #expect(posts == 3 && mic && host.target == .local)
    host.detachBluetooth()
    turns.tick()
    #expect(!mic && !turns.sourceOpen && !turns.busy)
    time += 2
    turns.request()
    turns.tick()
    #expect(!mic && posts == 4)
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["BEANMIC_TEST_BONJOUR"] == "1"))
@MainActor func serialSyncOverPairedLinkPersistsOfflineAndRefreshesWithoutRestart() async throws {
    let key = PairingKey()
    let hostConfig = FollowConfig(role: .host, key: key)
    let guestConfig = FollowConfig(role: .receiver, key: key, smartStandalone: true)
    let host = try #require(FollowSession(config: hostConfig, audio: SampleSink()))
    let guest = try #require(FollowSession(config: guestConfig, audio: SampleSink()))
    let a = UUID().uuidString, b = UUID().uuidString
    let left = try #require(UserDefaults(suiteName: a)), right = try #require(UserDefaults(suiteName: b))
    defer { left.removePersistentDomain(forName: a); right.removePersistentDomain(forName: b) }
    let first = "0123456789abcdef", second = "fedcba9876543210"
    left.set(first, forKey: RecorderIdentity.preference)
    let prefs = RecorderPreferences(config: guestConfig, defaults: right)
    host.recorderPreferences = RecorderPreferences(config: hostConfig, defaults: left)
    guest.recorderPreferences = prefs
    host.start()
    guest.start()
    defer { guest.stop(); host.stop() }
    for _ in 0..<150 where host.peerReceipt != .saved { try await Task.sleep(for: .milliseconds(80)) }
    try #require(host.peerReceipt == .saved && prefs.selected == first)
    #expect(prefs.local == nil)
    guest.sleep()
    for _ in 0..<80 where host.connected { try await Task.sleep(for: .milliseconds(40)) }
    #expect(!host.connected && host.peerReceipt == nil)
    #expect(RecorderPreferences(config: guestConfig, defaults: right).selected == first)
    left.set(second, forKey: RecorderIdentity.preference)
    guest.wake()
    for _ in 0..<150 where host.peerReceipt != .saved { try await Task.sleep(for: .milliseconds(80)) }
    try #require(host.peerReceipt == .saved && prefs.selected == second)
    right.set(first, forKey: RecorderIdentity.preference)
    guest.recorderChanged()
    for _ in 0..<50 where host.peerReceipt != .localOverride { try await Task.sleep(for: .milliseconds(40)) }
    #expect(host.peerReceipt == .localOverride && prefs.selected == first)
    host.recorderPreferences?.forgetLocal()
    host.recorderChanged()
    for _ in 0..<50 where host.peerReceipt != .cleared { try await Task.sleep(for: .milliseconds(40)) }
    #expect(host.peerReceipt == .cleared && prefs.remote == nil && prefs.local == first)
    prefs.forgetLocal()
    prefs.setSyncEnabled(false)
    guest.updateSerialSubscription()
    for _ in 0..<50 where host.peerReceipt != nil { try await Task.sleep(for: .milliseconds(40)) }
    left.set(second, forKey: RecorderIdentity.preference)
    host.recorderChanged()
    try await Task.sleep(for: .milliseconds(200))
    #expect(host.peerReceipt == nil && prefs.selected == nil)
    prefs.setSyncEnabled(true)
    guest.updateSerialSubscription()
    for _ in 0..<50 where host.peerReceipt != .saved { try await Task.sleep(for: .milliseconds(40)) }
    #expect(host.peerReceipt == .saved && prefs.selected == second)
}
