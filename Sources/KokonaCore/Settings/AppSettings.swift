import Foundation
import Darwin

public enum ThemeMode: String, Codable, Sendable {
    case system, light, dark
}

public struct AppSettings: Codable, Sendable {
    public var defaultDownloadDir: String = AppPaths.defaultDownloadDir
    public var maxConcurrentDownloads: Int = 3
    public var defaultConnections: Int = 8
    public var apiPort: Int = 16800
    public var rpcPort: Int = 16801
    public var apiSecret: String = EngineConfig.generateSecret()
    public var notificationsEnabled: Bool = true
    public var theme: ThemeMode = .dark
    public var themeColorId: String = "system"
    public var globalSpeedLimit: Int64 = 0
    public var launchAtStartup: Bool = false
    public var minimizeToTrayOnClose: Bool = true
    public var interceptBrowserDownloads: Bool = true
    /// HTTPS 是否尝试 HTTP/2（默认关，重启引擎生效）。
    public var http2Enabled: Bool = false

    // ---- BitTorrent / 磁力 ----
    public var btEnabled: Bool = true
    public var btPort: Int = 51413
    public var btSeedEnabled: Bool = true
    public var seedRatio: Double = 1.0
    public var seedTimeMinutes: Double = 0
    public var btTrackersEnabled: Bool = true
    public var btTrackersUpdatedAt: Date?

    public init() {}
}

/// 设置存储：读写、保存和变更通知；内部加锁，变更回调在锁外触发，避免重入死锁。
public final class SettingsStore: @unchecked Sendable {
    public let filePath: String
    private let lock = NSLock()
    private var current: AppSettings
    private var changedHandlers: [(AppSettings) -> Void] = []

    public init(filePath: String) {
        self.filePath = filePath
        self.current = SettingsStore.load(filePath)
        tightenFilePermissions()
    }

    /// settings.json 含 apiSecret，启动时把过宽权限收紧到 0600。
    private func tightenFilePermissions() {
        guard FileManager.default.fileExists(atPath: filePath),
              let attrs = try? FileManager.default.attributesOfItem(atPath: filePath),
              let current = (attrs[.posixPermissions] as? NSNumber)?.intValue,
              current & 0o077 != 0 else { return }
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: filePath)
    }

    public var currentSettings: AppSettings {
        lock.lock(); defer { lock.unlock() }
        return current
    }

    public func update(_ modifier: (inout AppSettings) -> Bool) {
        lock.lock()
        var copy = current
        if !modifier(&copy) {
            lock.unlock()
            return
        }
        current = copy
        saveLocked()
        let handlers = changedHandlers
        let snapshot = copy
        lock.unlock()
        for h in handlers { h(snapshot) }
    }

    public func onChanged(_ handler: @escaping (AppSettings) -> Void) {
        lock.lock()
        changedHandlers.append(handler)
        lock.unlock()
    }

    public func save() {
        lock.lock()
        defer { lock.unlock() }
        saveLocked()
    }

    private func saveLocked() {
        do {
            let dir = (filePath as NSString).deletingLastPathComponent
            if !dir.isEmpty { try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true) }
            let tmp = filePath + ".tmp"
            let data = try JSONEncoder().encode(current)
            // 含 apiSecret，临时文件创建即 0600，避免默认 0644 的瞬时窗口
            try SettingsStore.writePrivate(data, to: tmp)
            _ = try FileManager.default.replaceItemAt(URL(fileURLWithPath: filePath), withItemAt: URL(fileURLWithPath: tmp))
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: filePath)
        } catch { /* 保存失败不影响主流程 */ }
    }

    /// 以 0600 写入文件（POSIX open + fchmod），避免默认 0644 的瞬时窗口。
    private static func writePrivate(_ data: Data, to path: String) throws {
        let fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        _ = fchmod(fd, 0o600)
        var writeFailed = false
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            var written = 0
            while written < data.count {
                let n = write(fd, base.advanced(by: written), data.count - written)
                if n < 0 {
                    if errno == EINTR { continue }
                    writeFailed = true
                    break
                }
                written += n
            }
        }
        if !writeFailed { _ = fsync(fd) }
        close(fd)
        if writeFailed { throw CocoaError(.fileWriteUnknown) }
    }

    private static func load(_ filePath: String) -> AppSettings {
        do {
            let data = try Data(contentsOf: URL(fileURLWithPath: filePath))
            let decoded = try JSONDecoder().decode(AppSettings.self, from: data)
            return decoded
        } catch {
            return AppSettings()
        }
    }
}

/// 应用数据目录（~/Library/Application Support/KokonaDownloader）。
public enum AppPaths {
    public static var dataDir: String {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory() + "/Library/Application Support")
        return base.appendingPathComponent("KokonaDownloader").path
    }

    public static var defaultDownloadDir: String {
        FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first?.path
            ?? NSHomeDirectory() + "/Downloads"
    }

    public static var settingsFile: String { dataDir + "/settings.json" }
    public static var extensionTokensFile: String { dataDir + "/extension_tokens.json" }
    public static var tasksFile: String { dataDir + "/tasks.json" }
    public static var notifiedFile: String { dataDir + "/notified.json" }
    public static var engineWorkDir: String { dataDir + "/engine" }
    /// 内置分段引擎的断点文件目录。
    public static var partsDir: String { dataDir + "/parts" }
    public static var logFile: String { dataDir + "/app.log" }
    public static var trackersFile: String { dataDir + "/trackers.json" }
}
