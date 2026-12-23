// SPDX-License-Identifier: Apache-2.0

import CryptoKit
import Foundation
import Network
import Security

enum FollowRole: String, Codable {
    case standalone, host, receiver

    var label: String {
        switch self {
        case .standalone: return "关闭 · 仅本机"
        case .host: return "主机 · 连接录音豆"
        case .receiver: return "接收端 · 通过局域网收音"
        }
    }
}

struct PairingKey: Equatable {
    let bytes: Data

    init() {
        bytes = SymmetricKey(size: .bits128).withUnsafeBytes { Data($0) }
    }

    init?(code: String) {
        let text = code.filter { !$0.isWhitespace && $0 != "-" }
        guard text.count == 32, text.allSatisfy({ $0.isASCII && $0.isHexDigit }) else { return nil }
        var data = Data()
        var rest = text[...]
        while !rest.isEmpty {
            guard let byte = UInt8(rest.prefix(2), radix: 16) else { return nil }
            data.append(byte)
            rest = rest.dropFirst(2)
        }
        bytes = data
    }

    var code: String {
        bytes.enumerated().map { ($0.offset % 2 == 0 && $0.offset > 0 ? "-" : "") + String(format: "%02X", $0.element) }.joined()
    }

    var service: String {
        "BeanMic-" + SHA256.hash(data: bytes).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    func parameters() -> NWParameters {
        let tls = NWProtocolTLS.Options()
        let options = tls.securityProtocolOptions
        let secret = bytes.withUnsafeBytes { DispatchData(bytes: $0) }
        let identity = Data("beanmic-follow-v1".utf8).withUnsafeBytes { DispatchData(bytes: $0) }
        sec_protocol_options_add_pre_shared_key(options, secret as __DispatchData, identity as __DispatchData)
        // Restrict both endpoints to the authenticated PSK suite. No certificate fallback.
        sec_protocol_options_set_min_tls_protocol_version(options, .TLSv12)
        sec_protocol_options_set_max_tls_protocol_version(options, .TLSv12)
        sec_protocol_options_append_tls_ciphersuite(options, tls_ciphersuite_t(rawValue: UInt16(TLS_PSK_WITH_AES_128_GCM_SHA256))!)
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.connectionTimeout = 5
        return NWParameters(tls: tls, tcp: tcp)
    }
}

enum FollowPacket: Equatable {
    case turn(TurnPacket)
    case heartbeat
    case activity(UInt32) // milliseconds idle, .max if locked or unavailable
    case start, stop
    case dictation(Bool) // receiver dictation state, only to an advertising host
    case opus(Data)
    case serialSubscription(Bool), serialUpdate(String?), serialReceipt(SerialReceipt)

    static let maxPayload = 1276

    var wire: Data {
        var body: Data
        switch self {
        case .turn(let t): body = t.body
        case .heartbeat: body = Data([1])
        case .activity(let value): body = Data([2]) + withUnsafeBytes(of: value.bigEndian) { Data($0) }
        case .start: body = Data([3])
        case .stop: body = Data([4])
        case .dictation(let active): body = Data([6, active ? 1 : 0])
        case .opus(let bytes): body = Data([5]) + bytes
        case .serialSubscription(let enabled): body = Data([7, enabled ? 1 : 0])
        case .serialUpdate(let serial): body = Data([8]) + Data((serial ?? "").utf8)
        case .serialReceipt(let receipt): body = Data([9, receipt.rawValue])
        }
        return withUnsafeBytes(of: UInt16(body.count).bigEndian) { Data($0) } + body
    }

    init?(payload: Data, for role: FollowRole) {
        switch (role, payload.first, payload.count) {
        case (.receiver, 1, 1): self = .heartbeat
        case (.host, 2, 5): self = .activity(payload.dropFirst().reduce(UInt32(0)) { ($0 << 8) | UInt32($1) })
        case (.host, 6, 2) where payload.last! <= 1: self = .dictation(payload.last == 1)
        case (.host, 7, 2) where payload.last! <= 1: self = .serialSubscription(payload.last == 1)
        case (.receiver, 8, 1): self = .serialUpdate(nil)
        case (.receiver, 8, 17):
            guard let serial = String(data: payload.dropFirst(), encoding: .ascii),
                  let valid = RecorderIdentity.normalized(serial) else { return nil }
            self = .serialUpdate(valid)
        case (.host, 9, 2):
            guard let receipt = SerialReceipt(rawValue: payload.last!) else { return nil }
            self = .serialReceipt(receipt)
        case (.receiver, 3, 1): self = .start
        case (.receiver, 4, 1): self = .stop
        case (.receiver, 5, 2...Self.maxPayload): self = .opus(Data(payload.dropFirst()))
        default:
            guard let turn = TurnPacket(payload, role: role) else { return nil }
            self = .turn(turn)
        }
    }
}
