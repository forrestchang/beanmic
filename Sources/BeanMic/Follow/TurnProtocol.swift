// SPDX-License-Identifier: Apache-2.0
import AppKit
import Carbon

struct Presence: Equatable {
    let idle: UInt32
    let click: UInt32
    let focus: Bool
    let ready: Bool
    let listening: Bool

    // Inspect only role and editability, never copy the value of a field.
    @MainActor static func editableFocus() -> Bool {
        guard !IsSecureEventInputEnabled(), let app = NSWorkspace.shared.frontmostApplication else { return false }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 0.06)
        var item: CFTypeRef?
        guard AXUIElementCopyAttributeValue(root, kAXFocusedUIElementAttribute as CFString, &item) == .success,
              let item, CFGetTypeID(item) == AXUIElementGetTypeID() else { return false }
        let element = item as! AXUIElement
        var role: CFTypeRef?
        AXUIElementSetMessagingTimeout(element, 0.06)
        _ = AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &role)
        var editable = DarwinBoolean(false)
        _ = AXUIElementIsAttributeSettable(element, kAXValueAttribute as CFString, &editable)
        return editable.boolValue || ["AXTextField","AXTextArea","AXComboBox","AXSearchField"].contains(role as? String ?? "")
    }

    static var clickAge: UInt32 {
        let age = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .leftMouseDown)
        return age.isFinite && age >= 0 ? UInt32(min(age * 1000, Double(UInt32.max))) : .max
    }

    func aged(_ elapsed: TimeInterval) -> Presence {
        func age(_ n: UInt32) -> UInt32 { UInt32(clamping: UInt64(n) + UInt64(max(0,elapsed) * 1000)) }
        return Presence(idle: age(idle), click: age(click), focus: focus, ready: ready, listening: listening)
    }

    static func choose(_ a: Presence, _ b: Presence?, last: Owner?) -> (Owner?, String) {
        guard let b else { return (a.ready ? .host : nil, "本机模式") }
        guard !a.listening && !b.listening else { return (nil,"输入法正在收音") }
        guard a.ready || b.ready else { return (nil,"均未就绪") }
        if a.ready != b.ready { return (a.ready ? .host : .receiver,"唯一就绪端") }
        // Ignore keyboard echoes when one screen has the newest actual click.
        if min(a.click,b.click) < 12000 && abs(Int64(a.click)-Int64(b.click)) > 65 {
            return (a.click < b.click ? .host : .receiver,"最近点击")
        }
        if a.focus != b.focus { return (a.focus ? .host : .receiver,"可编辑焦点") }
        if abs(Int64(a.idle)-Int64(b.idle)) > 65 { return (a.idle < b.idle ? .host : .receiver,"指针或键盘活动") }
        return (last ?? .host,"最近目标或主机")
    }
}

enum Owner: UInt8 { case host = 1, receiver
    var title: String { self == .host ? "主机" : "接收端" }
}
enum TurnResult: UInt8 { case listening = 1, ended, failed }

/// V2 is negotiated inside the existing ordered TLS connection. No wire
/// command accepts an arbitrary key, process, file, or string.
enum TurnPacket: Equatable {
    case hello(UInt8) // 1.3.0, local preset identifier, never a key to execute
    case presence(Presence)
    case bluetooth(ReceiverMode)
    case builtInAvailable(Bool), grantBuiltIn(UInt64), switchToRecorder(UInt64)
    case state(UInt64, Owner?)
    case request(UInt64, UInt64) // receiver request sequence, last seen host revision
    case grant(UInt64), finish(UInt64), space(UInt64)
    case result(UInt64,TurnResult)

    var body: Data {
        func bytes<T: FixedWidthInteger>(_ n: T) -> Data { withUnsafeBytes(of: n.bigEndian) { Data($0) } }
        switch self {
        case .hello(let code): return Data([10,2,1,3,0,code])
        case .bluetooth(let mode): return Data([18,mode.rawValue])
        case .builtInAvailable(let enabled): return Data([19,enabled ? 1 : 0])
        case .grantBuiltIn(let n): return Data([20]) + bytes(n)
        case .switchToRecorder(let n): return Data([21]) + bytes(n)
        case .presence(let p):
            let flags: UInt8 = (p.focus ? 1 : 0) | (p.ready ? 2 : 0) | (p.listening ? 4 : 0)
            return Data([11,flags]) + bytes(p.idle) + bytes(p.click)
        case .state(let n,let owner): return Data([12,owner?.rawValue ?? 0]) + bytes(n)
        case .request(let n,let epoch): return Data([13]) + bytes(n) + bytes(epoch)
        case .grant(let n): return Data([14]) + bytes(n)
        case .finish(let n): return Data([15]) + bytes(n)
        case .space(let n): return Data([16]) + bytes(n)
        case .result(let n,let outcome): return Data([17,outcome.rawValue]) + bytes(n)
        }
    }

    init?(_ data: Data, role: FollowRole) {
        guard role != .standalone else { return nil }
        let b = Array(data)
        func number(_ offset: Int, _ size: Int = 8) -> UInt64 {
            b[offset..<(offset+size)].reduce(0) { ($0 << 8) | UInt64($1) }
        }
        switch (role,b.first,b.count) {
        case (_,10,6) where b[1...4].elementsEqual([2,1,3,0]) && InternalTrigger(rawValue: b[5]) != nil: self = .hello(b[5])
        case (.host,19,2) where b[1] < 2: self = .builtInAvailable(b[1] == 1)
        case (.receiver,20,9): self = .grantBuiltIn(number(1))
        case (.receiver,21,9): self = .switchToRecorder(number(1))
        case (.host,18,2):
            guard let mode = ReceiverMode(rawValue: b[1]) else { return nil }
            self = .bluetooth(mode)
        case (.host,11,10) where b[1] < 8:
            self = .presence(Presence(idle: UInt32(number(2,4)), click: UInt32(number(6,4)),
                focus: b[1]&1 != 0, ready: b[1]&2 != 0, listening: b[1]&4 != 0))
        case (.receiver,12,10) where b[1] <= 2: self = .state(number(2),Owner(rawValue:b[1]))
        case (.host,13,17): self = .request(number(1),number(9))
        case (.receiver,14,9): self = .grant(number(1))
        case (.receiver,15,9): self = .finish(number(1))
        case (.host,16,9): self = .space(number(1))
        case (.host,17,10):
            guard let outcome = TurnResult(rawValue:b[1]) else { return nil }
            self = .result(number(2),outcome)
        default: return nil
        }
    }
}
