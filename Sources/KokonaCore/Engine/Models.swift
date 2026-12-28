import Foundation

public enum KokonaError: Error, Sendable {
    case notImplemented(String)
    case io(String)
    case http(String)
    case stalled(String)
    case diskSpace(String)
    case cancelled
}

extension KokonaError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .notImplemented(let m), .io(let m), .http(let m), .stalled(let m), .diskSpace(let m):
            return m
        case .cancelled:
            return "已取消"
        }
    }
}

/// 重复任务错误：同一 URL/种子已存在时抛出，API 据此返回 duplicate:true。
public struct DuplicateTaskError: Error, Sendable, LocalizedError {
    public let message: String
    public let existingGid: String

    public init(_ message: String, existingGid: String = "") {
        self.message = message
        self.existingGid = existingGid
    }

    public var errorDescription: String? { message }
}

/// 任务状态（对上层屏蔽 aria2 原始状态）。API 输出小写字符串。
public enum TaskState: String, Sendable, CaseIterable {
    case active
    case waiting
    case paused
    case completed
    case failed
    case removed
    case seeding
}

/// 下载参数的上下界：界面与本地 API 共用，引擎/分段/aria2 内部也按此兜底钳制。
public enum TaskParameterLimits {
    /// 单任务最多连接数（线程数）。
    public static let maxConnections = 64
    /// 0 表示使用默认值的语义下，把任意输入钳到合法范围（≤0 → fallback，上限 maxConnections）。
    public static func clampConnections(_ value: Int, fallback: Int) -> Int {
        if value <= 0 { return max(1, min(maxConnections, fallback)) }
        return max(1, min(maxConnections, value))
    }
}

/// 把限速的 MB/s 文本转成字节/秒，非法或溢出的值返回 nil。
public enum SpeedLimitParser {
    public static func bytesPerSecond(fromMBText text: String) -> Int64? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return 0 }
        guard let v = Double(trimmed), v >= 0, v.isFinite else { return nil }
        // 上界必须先整除再转 Double：Int64.max 会舍入成 2^63，导致下方的 Int64() 直接 trap
        let maxMB = Double(Int64.max / (1024 * 1024))
        guard v <= maxMB else { return nil }
        let bytes = (v * 1024 * 1024).rounded()
        guard bytes.isFinite, bytes < 9223372036854775808.0 else { return nil }
        return Int64(bytes)
    }
}

public final class DownloadTaskInfo: @unchecked Sendable {
    public var gid: String = ""
    public var taskNumber: Int64 = 0
    public var name: String = ""
    public var dir: String?
    public var filePath: String?
    public var urls: [String] = []
    public var referer: String?
    public var state: TaskState = .waiting
    public var totalLength: Int64 = 0
    public var completedLength: Int64 = 0
    public var downloadSpeed: Int64 = 0
    public var uploadSpeed: Int64 = 0
    public var connections: Int = 0
    public var numSeeders: Int = 0
    public var errorCode: Int = 0
    public var errorMessage: String?
    public var speedLimit: Int64 = 0
    public var split: Int = 0
    public var addedAt: Date = Date()
    public var finishedAt: Date?

    // ---- BitTorrent 专属 ----
    public var isBt: Bool = false
    public var infoHash: String?
    public var bitField: String?
    public var numPieces: Int = 0
    /// BT 完整性校验中：状态仍为 active，但没有下载/上传速度。
    public var isVerifying: Bool = false
    public var verifiedLength: Int64 = 0

    public init() {}

    /// 浅拷贝快照：跨线程发布前返回副本，避免与进度回调无锁并发读写。
    public func copy() -> DownloadTaskInfo {
        let c = DownloadTaskInfo()
        c.gid = gid
        c.taskNumber = taskNumber
        c.name = name
        c.dir = dir
        c.filePath = filePath
        c.urls = urls
        c.referer = referer
        c.state = state
        c.totalLength = totalLength
        c.completedLength = completedLength
        c.downloadSpeed = downloadSpeed
        c.uploadSpeed = uploadSpeed
        c.connections = connections
        c.numSeeders = numSeeders
        c.errorCode = errorCode
        c.errorMessage = errorMessage
        c.speedLimit = speedLimit
        c.split = split
        c.addedAt = addedAt
        c.finishedAt = finishedAt
        c.isBt = isBt
        c.infoHash = infoHash
        c.bitField = bitField
        c.numPieces = numPieces
        c.isVerifying = isVerifying
        c.verifiedLength = verifiedLength
        return c
    }

    public var progress: Double {
        totalLength > 0 ? Double(completedLength) / Double(totalLength) : 0
    }

    public var eta: TimeInterval? {
        guard downloadSpeed > 0, totalLength > completedLength else { return nil }
        return Double(totalLength - completedLength) / Double(downloadSpeed)
    }
}

public struct GlobalStat: Sendable {
    public var downloadSpeed: Int64 = 0
    public var uploadSpeed: Int64 = 0
    public var numActive: Int = 0
    public var numWaiting: Int = 0
    public var numStopped: Int = 0

    public init() {}
}

public struct NewTaskRequest: Sendable {
    public var urls: [String]
    public var directory: String?
    public var fileName: String?
    /// fileName 是否已最终确定；true 时响应头或 URL 不能覆盖它。
    public var fileNameIsExplicit: Bool
    public var connections: Int
    public var speedLimit: Int64
    public var referer: String?
    public var headers: [String]?
    public var extraOptions: [String: String]?
    public var allowOverwriteExisting: Bool

    public init(urls: [String], directory: String? = nil, fileName: String? = nil,
                connections: Int = 0, speedLimit: Int64 = 0, referer: String? = nil,
                headers: [String]? = nil, extraOptions: [String: String]? = nil,
                allowOverwriteExisting: Bool = false,
                fileNameIsExplicit: Bool? = nil) {
        self.urls = urls
        self.directory = directory
        self.fileName = fileName
        let hasName = !(fileName ?? "").trimmingCharacters(in: .whitespaces).isEmpty
        self.fileNameIsExplicit = fileNameIsExplicit ?? hasName
        self.connections = connections
        self.speedLimit = speedLimit
        self.referer = referer
        self.headers = headers
        self.extraOptions = extraOptions
        self.allowOverwriteExisting = allowOverwriteExisting
    }

    public func withFileName(_ fileName: String) -> NewTaskRequest {
        withResolvedFileName(fileName)
    }

    /// 注入预解析得到的建议文件名，真正下载时仍可被响应头覆盖。
    public func withResolvedFileName(_ fileName: String) -> NewTaskRequest {
        var copy = self
        copy.fileName = fileName
        copy.fileNameIsExplicit = false
        return copy
    }
}

public struct EngineConfig: Sendable {
    public var aria2Path: String
    public var workDir: String
    public var defaultDownloadDir: String
    public var rpcPort: Int = 16801
    public var rpcSecret: String
    public var maxConcurrentDownloads: Int = 3
    public var defaultConnections: Int = 8
    public var globalSpeedLimit: Int64 = 0
    public var pollIntervalMs: Int = 800
    /// HTTP/HTTPS/FTP 是否使用内置分段引擎。
    public var useSegmentProtocol: Bool = false
    /// 内置分段引擎的断点目录。
    public var segmentPartsDir: String?
    public var http2Enabled: Bool = false

    // ---- BitTorrent ----
    public var btEnabled: Bool = true
    public var btListenPort: Int = 51413
    public var btSeedEnabled: Bool = true
    public var seedRatio: Double = 1.0
    public var seedTimeMinutes: Double = 0
    public var btMaxPeers: Int = 80
    public var btTrackers: String?

    public init(aria2Path: String, workDir: String, defaultDownloadDir: String, rpcSecret: String) {
        self.aria2Path = aria2Path
        self.workDir = workDir
        self.defaultDownloadDir = defaultDownloadDir
        self.rpcSecret = rpcSecret
    }

    /// 生成 16 字节随机密钥（小写 hex）。
    public static func generateSecret() -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        for i in 0..<bytes.count {
            bytes[i] = UInt8.random(in: 0...255)
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }
}
