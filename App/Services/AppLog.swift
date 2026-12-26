import Foundation
import KokonaCore

/// 应用日志：写入 app.log，超过 5MB 自动轮转。
final class AppLog: @unchecked Sendable {
    static let shared = AppLog()
    private let lock = NSLock()
    private let filePath: String
    private let maxBytes: UInt64 = 5 * 1024 * 1024
    private let formatter: ISO8601DateFormatter

    private init() {
        self.filePath = AppPaths.logFile
        self.formatter = ISO8601DateFormatter()
        self.formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        tightenFilePermissions()
    }

    private func tightenFilePermissions() {
        guard FileManager.default.fileExists(atPath: filePath),
              let attrs = try? FileManager.default.attributesOfItem(atPath: filePath),
              let current = (attrs[.posixPermissions] as? NSNumber)?.intValue,
              current & 0o077 != 0 else { return }
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: filePath)
    }

    static func write(_ line: String) {
        shared.append(line)
    }

    private func append(_ line: String) {
        lock.lock()
        defer { lock.unlock() }
        let dir = (filePath as NSString).deletingLastPathComponent
        if !dir.isEmpty { try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true) }
        rotateIfNeeded()
        // 落盘前兜底脱敏，去掉凭证与查询参数
        let text = "[\(formatter.string(from: Date()))] \(LogSanitizer.redactLine(line))\n"
        guard let data = text.data(using: .utf8) else { return }
        if FileManager.default.fileExists(atPath: filePath) {
            tightenFilePermissions()
            if let handle = try? FileHandle(forWritingTo: URL(fileURLWithPath: filePath)) {
                do {
                    try handle.seekToEnd()
                    try handle.write(contentsOf: data)
                    try handle.close()
                } catch {
                    try? handle.close()
                }
            }
        } else {
            if !FileManager.default.createFile(atPath: filePath, contents: data,
                                               attributes: [.posixPermissions: 0o600]) {
                try? data.write(to: URL(fileURLWithPath: filePath), options: .atomic)
            }
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: filePath)
        }
    }

    private func rotateIfNeeded() {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: filePath),
              let size = attrs[.size] as? UInt64, size > maxBytes else { return }
        let old = filePath + ".1"
        try? FileManager.default.removeItem(atPath: old)
        try? FileManager.default.moveItem(atPath: filePath, toPath: old)
    }
}
