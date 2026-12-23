// SPDX-License-Identifier: Apache-2.0

import Foundation
import SystemConfiguration

/// A VPN can keep the default route satisfied long after Wi-Fi is switched
/// off. Inspect the local link and address on the same Ethernet/Wi-Fi device.
struct HostLAN {
    private let store = SCDynamicStoreCreate(nil, "BeanMic LAN" as CFString, nil, nil)
    private static let prefix = "State:/Network/Interface/"

    func available() -> Bool? {
        let patterns = ["^" + Self.prefix + "en[0-9]+/(Link|IPv4|IPv6)$"]
        guard let store,
              let values = SCDynamicStoreCopyMultiple(store, nil, patterns as CFArray) as? [String: [String: Any]]
        else { return nil }
        return Self.available(in: values)
    }

    static func available(in values: [String: [String: Any]]) -> Bool? {
        var observedLink = false
        for (key, entry) in values where key.hasPrefix(prefix) && key.hasSuffix("/Link") {
            let name = key.dropFirst(prefix.count).dropLast("/Link".count)
            guard name.hasPrefix("en"), name.count > 2, name.dropFirst(2).allSatisfy(\.isNumber),
                  let active = entry["Active"] as? Bool else { continue }
            observedLink = true
            guard active else { continue }
            for family in ["IPv4", "IPv6"] {
                let addresses = values[prefix + name + "/" + family]?["Addresses"] as? [String]
                if addresses?.isEmpty == false { return true }
            }
        }
        // Missing system data must never be treated as evidence of an outage.
        return observedLink ? false : nil
    }
}
