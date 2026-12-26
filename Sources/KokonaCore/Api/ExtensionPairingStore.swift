import Foundation
import CryptoKit

/// 浏览器扩展配对令牌存储：只存令牌哈希和元数据，落盘为 0600 的 extension_tokens.json。
public final class ExtensionPairingStore: @unchecked Sendable {
    /// 官方扩展的固定 ID（由 manifest.json 的 key 推导）。
    public static let officialExtensionId = "oppjgcopibccjaoahhmbjogfknfbdoad"
    public static let maxTokens = 8

    public struct TokenRecord: Codable, Sendable, Equatable {
        public var tokenHash: String
        public var extensionId: String
        public var installId: String
        public var createdAt: Date
        public var lastSeen: Date

        public init(tokenHash: String, extensionId: String, installId: String,
                    createdAt: Date, lastSeen: Date) {
            self.tokenHash = tokenHash
            self.extensionId = extensionId
            self.installId = installId
            self.createdAt = createdAt
            self.lastSeen = lastSeen
        }
    }

    private let filePath: String?
    private let lock = NSLock()
    private var records: [TokenRecord] = []

    public init(filePath: String?) {
        self.filePath = filePath
        self.records = Self.load(filePath)
    }

    /// 签发新令牌；同一扩展安装重复配对时替换旧令牌。
    public func issue(extensionId: String, installId: String) -> String {
        let raw = Self.randomToken()
        let now = Date()
        let record = TokenRecord(tokenHash: Self.hash(raw), extensionId: extensionId,
                                 installId: installId, createdAt: now, lastSeen: now)
        lock.lock()
        records.removeAll { $0.extensionId == extensionId && $0.installId == installId }
        records.append(record)
        if records.count > Self.maxTokens {
            records.sort { $0.lastSeen < $1.lastSeen }
            records.removeFirst(records.count - Self.maxTokens)
        }
        saveLocked()
        lock.unlock()
        return raw
    }

    /// 校验令牌，有效时更新 lastSeen（30 秒内不重复写盘）。
    public func validate(_ token: String) -> Bool {
        guard !token.isEmpty else { return false }
        let hash = Self.hash(token)
        lock.lock()
        guard let index = records.firstIndex(where: { Self.constantTimeEquals($0.tokenHash, hash) }) else {
            lock.unlock()
            return false
        }
        let now = Date()
        if now.timeIntervalSince(records[index].lastSeen) > 30 {
            records[index].lastSeen = now
            saveLocked()
        }
        lock.unlock()
        return true
    }

    /// 解除全部已配对扩展，扩展下次请求收到 401 后会重新配对。
    public func revokeAll() {
        lock.lock()
        records.removeAll()
        saveLocked()
        lock.unlock()
    }

    public var count: Int {
        lock.lock(); defer { lock.unlock() }
        return records.count
    }

    public func snapshot() -> [TokenRecord] {
        lock.lock(); defer { lock.unlock() }
        return records.sorted { $0.lastSeen > $1.lastSeen }
    }

    public var lastSeen: Date? {
        snapshot().first?.lastSeen
    }

    // MARK: - 持久化

    private static func load(_ filePath: String?) -> [TokenRecord] {
        guard let filePath,
              let data = try? Data(contentsOf: URL(fileURLWithPath: filePath)),
              let decoded = try? JSONDecoder().decode([TokenRecord].self, from: data) else {
            return []
        }
        return decoded
    }

    private func saveLocked() {
        guard let filePath else { return }
        do {
            let dir = (filePath as NSString).deletingLastPathComponent
            if !dir.isEmpty {
                try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            }
            let data = try JSONEncoder().encode(records)
            let tmp = filePath + ".tmp"
            try data.write(to: URL(fileURLWithPath: tmp))
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tmp)
            _ = try FileManager.default.replaceItemAt(URL(fileURLWithPath: filePath), withItemAt: URL(fileURLWithPath: tmp))
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: filePath)
        } catch {
            /* 写盘失败不阻断内存中的配对 */
        }
    }

    // MARK: - 工具

    private static func randomToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        var rng = SystemRandomNumberGenerator()
        for i in bytes.indices {
            bytes[i] = UInt8.random(in: 0...UInt8.max, using: &rng)
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    private static func hash(_ token: String) -> String {
        let digest = SHA256.hash(data: Data(token.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func constantTimeEquals(_ a: String, _ b: String) -> Bool {
        let ab = Array(a.utf8), bb = Array(b.utf8)
        if ab.count != bb.count { return false }
        var diff = 0
        for i in 0..<ab.count { diff |= Int(ab[i]) ^ Int(bb[i]) }
        return diff == 0
    }
}
