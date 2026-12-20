// SPDX-License-Identifier: Apache-2.0

import CryptoKit
import Foundation
@testable import OpenBeanKit
import Testing

@Suite("Binding Auth & Firmware Compatibility Tests")
struct BindingAuthTests {
    private let account = String(repeating: "ab", count: 20)

    @Test("0B/8B payload layout, AES-256-CTR round-trip, and frame checksum")
    func authPayloadLayoutAndRoundTrip() throws {
        let key = (0..<32).map { UInt8($0) }
        let c = BindingCredentials(accountId: account, key: key)
        let nonce = (0..<16).map { UInt8(0xA0 + $0) }
        let payload = try RecorderBinding.authPayload(c, timestamp: 0x6B13_30C7, nonce: nonce)

        #expect(payload.count == 62)
        #expect(payload[0] == 0x2C)
        #expect(payload[45] == 0x10)
        #expect(Array(payload[46...]) == nonce)

        let plain = try AESCTR.apply(key: key, iv: nonce, data: Array(payload[1..<45]))
        #expect(Array(plain[..<40]) == Array(account.utf8))
        #expect(Array(plain[40...]) == [0xC7, 0x30, 0x13, 0x6B])

        let frame = Cmd.authenticate(payload: payload)
        #expect(Array(frame[0..<5]) == Frame.txMagic)
        #expect(frame[5] == 0x0B)
        #expect(frame[6] == 0x8B)
        #expect(readU16(frame, 7) == frame.count)
        #expect(frame.last == Frame.checksum(frame[0..<(frame.count - 1)]))
    }

    @Test("Optional 0B/03 account email frame encoding")
    func optionalAccountEmailFrame() {
        let payload = RecorderBinding.accountEmailPayload("user@example.com")
        #expect(payload.first == UInt8("user@example.com".utf8.count))
        #expect(Array(payload.dropFirst()) == Array("user@example.com".utf8))

        let frame = Cmd.accountEmail("user@example.com")
        #expect(frame[5] == 0x0B)
        #expect(frame[6] == 0x03)
        #expect(frame.last == Frame.checksum(frame[0..<(frame.count - 1)]))
    }

    @Test("0B/8B result byte mapping")
    func authResultCodes() {
        #expect(RecorderBinding.AuthResult(code: 0x00) == .ok)
        #expect(RecorderBinding.AuthResult(code: 0xFF) == .rejected)
        #expect(RecorderBinding.AuthResult(code: 0xFD) == .noKeyOnDevice)
        #expect(RecorderBinding.AuthResult(code: 0xFE) == .other(0xFE))
    }

    @Test("Credentials file loading, priority, and safe malformed-input rejection")
    func credentialsLoadValidationAndPriority() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("beanmic-auth-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let missing1 = dir.appendingPathComponent("missing1.json")
        let missing2 = dir.appendingPathComponent("missing2.json")
        if case let .missing(searched) = BindingCredentials.loadFirst(from: [missing1, missing2]) {
            #expect(searched == [missing1, missing2])
        } else {
            Issue.record("Expected .missing when no credentials file exists")
        }

        // Valid uppercase hex + optional email
        let key = (0..<32).map { UInt8(($0 * 7) & 0xFF) }
        let hexUpper = key.map { String(format: "%02X", $0) }.joined()
        let openbeanURL = dir.appendingPathComponent("openbean.json")
        let openbeanJSON: [String: Any] = [
            "accountId": account,
            "bindingKeyHex": hexUpper,
            "email": "test@example.com",
        ]
        try JSONSerialization.data(withJSONObject: openbeanJSON).write(to: openbeanURL)

        switch BindingCredentials.loadFirst(from: [missing1, openbeanURL]) {
        case let .loaded(creds, source):
            #expect(source == openbeanURL)
            #expect(creds.accountId == account)
            #expect(creds.key == key)
            #expect(creds.email == "test@example.com")
        default:
            Issue.record("Expected .loaded from fallback openbean path")
        }

        // Higher-priority BeanMic path wins over OpenBean path
        let beanmicURL = dir.appendingPathComponent("beanmic.json")
        let key2 = (0..<32).map { UInt8(255 - $0) }
        let beanmicJSON: [String: Any] = [
            "accountId": String(repeating: "cd", count: 20),
            "bindingKeyHex": key2.map { String(format: "%02x", $0) }.joined(),
        ]
        try JSONSerialization.data(withJSONObject: beanmicJSON).write(to: beanmicURL)

        switch BindingCredentials.loadFirst(from: [beanmicURL, openbeanURL]) {
        case let .loaded(creds, source):
            #expect(source == beanmicURL)
            #expect(creds.key == key2)
            #expect(creds.email == nil)
        default:
            Issue.record("Expected .loaded from higher-priority beanmic path")
        }

        // Malformed inputs (including 64 UTF-8 bytes with multi-byte char) must return .invalid without crashing
        for badHex in [
            String(repeating: "a", count: 62) + "é",
            String(repeating: "a", count: 62) + "+f",
            String(repeating: "a", count: 63),
            String(repeating: "g", count: 64),
        ] {
            let badURL = dir.appendingPathComponent("\(UUID().uuidString).json")
            try JSONSerialization.data(withJSONObject: ["accountId": account, "bindingKeyHex": badHex]).write(to: badURL)
            #expect(BindingCredentials.load(from: badURL) == nil)
            if case let .invalid(source, _) = BindingCredentials.loadFirst(from: [badURL]) {
                #expect(source == badURL)
            } else {
                Issue.record("Expected .invalid for malformed hex: \(badHex)")
            }
        }
    }

    @Test("1B/0E vs 1A/0E commands, 0xFF/0xFE refusal classification, and empty fallback")
    func fileListCommandsAndRefusalClassification() {
        let cmd1B = Cmd.listFiles(page: 0)
        #expect(Array(cmd1B[5...6]) == [0x1B, 0x0E])
        let cmd1A = Cmd.listFiles(page: 0, withEndTime: false)
        #expect(Array(cmd1A[5...6]) == [0x1A, 0x0E])

        #expect(D3200Session.classifyFileListReply(type: 0x1B, payload: [0xFF]) == .refused(0xFF))
        #expect(D3200Session.classifyFileListReply(type: 0x1A, payload: [0xFF]) == .refused(0xFF))
        #expect(D3200Session.classifyFileListReply(type: 0x1B, payload: [0xFE]) == .refused(0xFE))
        #expect(D3200Session.classifyFileListReply(type: 0x1B, payload: []) == .emptyFallbackCandidate)

        let payload1A: [UInt8] = [0x01, 0x00, 0xC7, 0x30, 0x13, 0x6B, 0x60, 0x31, 0x00, 0x00] + [UInt8](repeating: 0, count: 8)
        switch D3200Session.classifyFileListReply(type: 0x1A, payload: payload1A) {
        case let .page(page):
            #expect(page.declaredCount == 1)
            #expect(page.files.map(\.id) == [1_796_419_783])
            #expect(page.files.first?.durationMs == 12_640)
            #expect(page.files.first?.endTime == nil)
        default:
            Issue.record("Expected parsed 1A/0E page")
        }
    }

    @Test("1A/07 0xFF single-byte refusal frame triggers onRefused and emits 0 frames")
    func realtimeFileHeadRefusalFFDetected() {
        let raw: [UInt8] = [0x09, 0xFF, 0x00, 0x00, 0x01, 0x1A, 0x07, 0x0B, 0x00, 0xFF, 0x34]
        var assembler = FrameAssembler()
        let packets = assembler.feed(raw)
        #expect(packets.count == 1)

        let st = TransferState(fileId: 1_700_000_000)
        st.discardFrames = true
        var refused: [UInt8] = []
        var receivedFrames = 0
        st.onRefused = { refused.append($0) }
        st.onFrame = { _, _ in receivedFrames += 1 }

        D3200Session.handle(packets[0], st, SessionCrypto())

        #expect(st.refusedCode == 0xFF)
        #expect(refused == [0xFF])
        #expect(st.head == nil)
        #expect(st.decryptor == nil)
        #expect(receivedFrames == 0)
    }

    @Test("Encrypted 1A/07 head + 1A/08 slice decrypts realtime Opus frame")
    func realtimeEncryptedHeadAndSliceDecryptsNormally() throws {
        let hostCrypto = SessionCrypto()
        let devicePriv = P256.KeyAgreement.PrivateKey()
        let hostPub = try P256.KeyAgreement.PublicKey(x963Representation: hostCrypto.publicKey)
        let shared = try devicePriv.sharedSecretFromKeyAgreement(with: hostPub).withUnsafeBytes { Array($0) }
        try hostCrypto.complete(devicePublicKey: Array(devicePriv.publicKey.x963Representation), deviceShared: shared)
        let sessionKey = try #require(hostCrypto.sessionKey)

        let fileId: UInt32 = 1_700_000_000
        let fileNonce = (0..<16).map { UInt8(0x10 + $0) }
        let fileKey = (0..<32).map { UInt8(0x40 + $0) }
        let sessionNonce = (0..<16).map { UInt8(0x80 + $0) }
        let plainKeyMaterial = Array("soundcored3200".utf8) + fileKey
        let encryptedFileKey = try AESCTR.apply(key: sessionKey, iv: sessionNonce, data: plainKeyMaterial)

        var headPayload: [UInt8] = []
        headPayload += u32le(fileId)
        headPayload += u32le(166)
        headPayload += fileNonce
        headPayload += encryptedFileKey
        headPayload += sessionNonce
        headPayload.append(0x00)

        let headFrame = makeRxFrame(type: 0x1A, id: 0x07, payload: headPayload)

        let expectedOpus = [UInt8(0xFC)] + (1..<160).map { UInt8($0 & 0xFF) }
        let iv0 = Array(fileNonce.prefix(12)) + [0, 0, 0, 0]
        let encryptedOpus = try AESCTR.apply(key: fileKey, iv: iv0, data: expectedOpus)
        let slicePayload = u32le(0) + [0x02] + encryptedOpus + [0x00]
        let sliceFrame = makeRxFrame(type: 0x1A, id: 0x08, payload: slicePayload)

        let st = TransferState(fileId: fileId)
        st.discardFrames = true
        var refused: [UInt8] = []
        var decoded: [(UInt32, [UInt8])] = []
        st.onRefused = { refused.append($0) }
        st.onFrame = { seq, data in decoded.append((seq, data)) }

        D3200Session.handle(Packet(raw: headFrame), st, hostCrypto)
        D3200Session.handle(Packet(raw: sliceFrame), st, hostCrypto)

        #expect(st.refusedCode == nil)
        #expect(refused.isEmpty)
        #expect(st.head != nil)
        #expect(st.decryptor != nil)
        #expect(decoded.count == 1)
        #expect(decoded[0].0 == 0)
        #expect(decoded[0].1 == expectedOpus)
    }

    @Test("Default search path order puts BEANMIC_AUTH_FILE ahead of BeanMic and OpenBean paths")
    func defaultSearchPathOrder() {
        let withEnv = BindingCredentials.defaultSearchURLs(environment: ["BEANMIC_AUTH_FILE": "/tmp/custom-auth.json"])
        #expect(withEnv.count == 3)
        #expect(withEnv[0].path == "/tmp/custom-auth.json")
        #expect(withEnv[1] == BindingCredentials.beanMicURL)
        #expect(withEnv[2] == BindingCredentials.openBeanURL)

        let withoutEnv = BindingCredentials.defaultSearchURLs(environment: [:])
        #expect(withoutEnv == [BindingCredentials.beanMicURL, BindingCredentials.openBeanURL])
    }

    @Test("OggOpus.opusHead() produces valid 19-byte OpusHead")
    func oggOpusHeadRegression() {
        let head = OggOpus.opusHead()
        #expect(head.count == 19)
        #expect(String(decoding: head[0..<8], as: UTF8.self) == "OpusHead")
        #expect(head[8] == 1)
        #expect(head[9] == 1)
    }

    private func makeRxFrame(type: UInt8, id: UInt8, status: UInt8 = 0x01, payload: [UInt8]) -> [UInt8] {
        let total = 9 + payload.count + 1
        var raw: [UInt8] = [0x09, 0xFF, 0x00, 0x00, status, type, id, UInt8(total & 0xFF), UInt8(total >> 8)] + payload
        raw.append(Frame.checksum(raw[...]))
        return raw
    }
}
