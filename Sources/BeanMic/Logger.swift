// SPDX-License-Identifier: Apache-2.0

import Foundation

enum Log {
    static let dir: URL = {
        let u = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".local/share/beanmic", isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }()

    static let fileURL: URL = dir.appendingPathComponent("beanmic.log")

    private static let q = DispatchQueue(label: "beanmic.log")
    private static let fmt: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withFullDate, .withTime, .withColonSeparatorInTime, .withFractionalSeconds]
        f.timeZone = .current
        return f
    }()

    static func write(_ message: String) {
        let line = "[\(fmt.string(from: Date()))] \(message)\n"
        q.async {
            if let data = line.data(using: .utf8) {
                if FileManager.default.fileExists(atPath: fileURL.path),
                   let fh = try? FileHandle(forWritingTo: fileURL) {
                    defer { try? fh.close() }
                    _ = try? fh.seekToEnd()
                    try? fh.write(contentsOf: data)
                } else {
                    try? data.write(to: fileURL, options: .atomic)
                }
            }
        }
    }
}
