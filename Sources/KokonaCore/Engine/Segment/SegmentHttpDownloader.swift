import Foundation
import Darwin
import CryptoKit

/// 内置分段下载器（HTTP/HTTPS）。起步按连接数均分区间，新连接把剩余最多那一大段的剩余区间对半切；
/// 每条连接只下一个区间，切点取剩余区间中点而不是当前写入位置。
public enum SegmentTaskState: String, Sendable {
    case waiting, active, paused, completed, failed
}

/// 内部信号：改名时目标已存在，用来触发 " (n)" 重名候选，不能当普通 I/O 错误吞掉。
private struct SegmentTargetExistsError: Error {}

/// 内部信号：下载期间远端版本变了；上层据此丢弃旧断点重新下载，绝不按旧分段偏移拼接。
private struct SegmentRemoteChangedError: Error {
    let reason: String
}

/// 内部信号：写盘/目录等致命 I/O 错误；由 worker 立即终止整个下载并原样上抛给用户。
struct SegmentFatalError: Error {
    let underlying: KokonaError
}

/// 把 POSIX errno 翻成用户能看懂的中文提示（写文件/落盘场景）。
enum LocalIOErrorText {
    static func describe(_ code: Int32, action: String) -> KokonaError {
        switch code {
        case ENOSPC, EDQUOT:
            return .diskSpace("磁盘空间不足，\(action)失败（No space left on device）。请清理磁盘空间后点“继续”恢复下载（断点已保留）")
        case EROFS:
            return .io("磁盘为只读，\(action)失败（Read-only file system）。请改到可写目录或恢复磁盘可写后重试（断点已保留）")
        case EACCES, EPERM:
            return .io("没有写入权限，\(action)失败（Permission denied）。请恢复保存目录的写入权限后点“继续”恢复下载（断点已保留）")
        case ENOENT:
            return .io("保存目录不存在或已被删除，\(action)失败（No such file or directory）。请重建目录后点“继续”恢复下载")
        default:
            return .io("\(action)失败（\(String(cString: strerror(code)))，错误码 \(code)）")
        }
    }

    static func renameError(_ code: Int32, dst: String) -> KokonaError {
        let dir = (dst as NSString).deletingLastPathComponent
        let name = (dst as NSString).lastPathComponent
        switch code {
        case ENOENT:
            return .io("保存目录不存在或已被删除（\(dir)），无法保存「\(name)」。请重建目录后点“继续”恢复下载（断点已保留）")
        case EACCES, EPERM:
            return .io("没有写入权限，无法保存到「\(dir)」。请恢复保存目录的写入权限后点“继续”恢复下载（断点已保留）")
        case ENOSPC, EDQUOT:
            return .diskSpace("磁盘空间不足，无法保存「\(name)」（No space left on device）。请清理磁盘空间后点“继续”恢复下载（断点已保留）")
        case EROFS:
            return .io("磁盘为只读，无法保存「\(name)」（Read-only file system）。请改到可写目录或恢复磁盘可写后重试（断点已保留）")
        default:
            return .io("保存文件失败（\(String(cString: strerror(code)))，错误码 \(code)）。断点已保留，可稍后点“继续”重试")
        }
    }

    static func describeCocoa(_ error: Error, action: String) -> KokonaError {
        let ns = error as NSError
        if ns.domain == NSCocoaErrorDomain {
            switch ns.code {
            case NSFileWriteOutOfSpaceError: return describe(ENOSPC, action: action)
            case NSFileWriteVolumeReadOnlyError: return describe(EROFS, action: action)
            case NSFileWriteNoPermissionError: return describe(EACCES, action: action)
            case NSFileNoSuchFileError, NSFileWriteInvalidFileNameError: return describe(ENOENT, action: action)
            default: break
            }
        }
        return .io("\(action)失败：\(error.localizedDescription)")
    }
}

public struct SegmentDownloadOptions: Sendable {
    public var url: String
    /// 镜像地址：主地址失败或不支持 206 时切换；只接受同协议条目。
    public var mirrors: [String]?
    public var directory: String
    public var fileName: String?
    /// fileName 是否已是最终名字（false 表示只是建议名，可被响应头覆盖）。
    public var fileNameIsExplicit: Bool = true
    /// 断点目录；为空时用 directory。
    public var partsDirectory: String?
    /// 断点文件主键（通常是 gid）；为空时用净化后的文件名。
    public var partKey: String?
    /// 断点成功打开后才算真正启动，排队让位可能早于 open。
    var onPartOpened: (@Sendable () -> Void)?
    public var maxConnections: Int = 8
    public var minSplitSize: Int64 = 256 * 1024
    public var userAgent: String = "Mozilla/5.0 (Windows NT 6.1; Trident/7.0; rv:11.0) like Gecko"
    public var referer: String?
    public var cookies: String?
    /// 额外请求头，每项形如 "Name: Value"（与 aria2 的 header 选项一致）。
    public var headers: [String]?
    public var speedLimit: Int64 = 0
    /// 目标已存在时是否覆盖；false 则自动改名 "name (1).ext"。
    public var overwriteTarget: Bool = false
    /// 期望的 HTTP 版本；nil 表示自动（https 试 2.0，http 用 1.1）。
    public var requestVersion: String?
    public var versionPolicy: String = "negotiate-or-lower"
    public var sparsePreallocation: Bool = true
    public var stallTimeout: TimeInterval?
    public var maxRetries: Int = 12

    public init(url: String, directory: String) {
        self.url = url
        self.directory = directory
    }
}

public struct SegmentProgress: Sendable {
    public var totalLength: Int64
    public var completedLength: Int64
    public var connections: Int
    public var speed: Int64
    public var state: SegmentTaskState
    public var segments: Int
    public var filePath: String?

    public init(totalLength: Int64, completedLength: Int64, connections: Int,
                speed: Int64, state: SegmentTaskState, segments: Int, filePath: String?) {
        self.totalLength = totalLength
        self.completedLength = completedLength
        self.connections = connections
        self.speed = speed
        self.state = state
        self.segments = segments
        self.filePath = filePath
    }
}

/// 续传状态，落盘为 .kdpart.state.json，分段区间原样保存。
public struct SegmentStateFile: Codable, Sendable {
    public var url: String = ""
    public var filePath: String = ""
    public var totalLength: Int64 = 0
    public var rangesSupported: Bool = false
    public var etag: String?
    public var lastModified: String?
    public var segments: [ChunkTable.Segment] = []
    /// 服务端没有任何版本校验器（ETag/Last-Modified）时，记录断点开头一段的 SHA-256，续传前用它确认远端内容未被替换。
    public var headDigest: String?
    public var headDigestLength: Int64?

    public init() {}
}

enum HeadDigest {
    static let prefixBytes: Int64 = 64 * 1024
    static func hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

/// 取消令牌：线程安全，可注册取消回调（用来中断在途请求）。
public final class CancellationToken: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled: Bool
    private var handlers: [(id: Int, handler: () -> Void)] = []
    private var nextHandlerId = 0

    public init() { self.cancelled = false }
    public init(isCancellationRequested: Bool) { self.cancelled = isCancellationRequested }

    public var isCancellationRequested: Bool {
        lock.lock(); defer { lock.unlock() }
        return cancelled
    }

    public func cancel() {
        lock.lock()
        cancelled = true
        let hs = handlers
        handlers = []
        lock.unlock()
        for h in hs { h.handler() }
    }

    public func onCancel(_ handler: @escaping () -> Void) {
        _ = addCancelObserver(handler)
    }

    /// 注册可注销的取消回调，避免长生命周期令牌越积越多。
    func addCancelObserver(_ handler: @escaping () -> Void) -> Int {
        lock.lock()
        if cancelled {
            lock.unlock()
            handler()
            return 0
        }
        nextHandlerId += 1
        let id = nextHandlerId
        handlers.append((id: id, handler: handler))
        lock.unlock()
        return id
    }

    func removeCancelObserver(_ id: Int) {
        guard id > 0 else { return }
        lock.lock()
        handlers.removeAll { $0.id == id }
        lock.unlock()
    }
}

public final class SegmentHttpDownloader: @unchecked Sendable {
    public private(set) var negotiatedProtocol: String?
    public private(set) var totalLength: Int64 = 0
    private let progressLock = NSLock()
    private var _completedLength: Int64 = 0
    /// 多连接并发累加必须加锁，否则会丢更新、完成时少算字节。
    public var completedLength: Int64 {
        progressLock.lock(); defer { progressLock.unlock() }
        return _completedLength
    }
    private func setCompletedLength(_ value: Int64) {
        progressLock.lock(); _completedLength = value; meter.reset(total: value, now: DispatchTime.now().uptimeNanoseconds); progressLock.unlock()
    }
    private func addCompletedLength(_ value: Int64) {
        guard value > 0 else { return }
        progressLock.lock(); _completedLength += value; meter.add(bytes: value); progressLock.unlock()
    }
    private let connLock = NSLock()
    private var _connections: Int = 0
    public var connections: Int {
        connLock.lock(); defer { connLock.unlock() }
        return _connections
    }
    public private(set) var filePath: String?

    private let chunks = ChunkTable()
    private let log: (@Sendable (String) -> Void)?
    private let limiter: AsyncRateLimiter

    // 运行期共享状态由 runtimeLock 保护；访问器都是同步的，持锁期间不得 await 或嵌套 ioQueue.sync。
    private let runtimeLock = NSLock()
    private var hasRuntimeLimit = false
    private var urls: [String] = []
    private var _rangesSupported = false
    private var _mirrorIndex: Int = 0
    private var _etag: String?
    private var _lastModified: String?
    private var _unknownLength = false
    private var _reachedEof = false
    private var _dropUserAgent = false
    private var _consecutiveFailures = 0
    private var _stalled = false
    private var _failError: Error?
    private var _workerErrors: [Error] = []
    private var _remoteChanged: SegmentRemoteChangedError?
    /// 正在等限速器的 worker 数；看门狗据此区分主动限速与卡死。
    private var _activeThrottles = 0
    /// 瞬时 HTTP 错误（408/429/5xx）的退避闸门：同一轮内各连接等待到 gateUntil，不放大小计数。
    private var _backoffGateUntil: UInt64 = 0
    private var _backoffWaiters = 0
    private var _backoffRounds = 0
    /// 无校验器续传的头部内容指纹（缓存在内存，随状态文件落盘）。
    private var _headDigest: String?
    private var _headDigestLength: Int64 = 0
    private let workerLock = NSLock()
    private var workerTasks: [Task<Void, Never>] = []
    private var fd: Int32 = -1
    /// fd 关闭前已 fsync 过（改名失败时仍要把已落盘的进度写成状态）。
    private var dataSyncedAndClosed = false
    private var statePath: String?
    private var _finished = false
    private var meter = SpeedMeter()
    private let ioQueue = DispatchQueue(label: "kokona.seg.io", qos: .utility)
    private var flushTimer: DispatchSourceTimer?
    private var stateTimer: DispatchSourceTimer?
    private let disposeLock = NSLock()
    private var disposed = false
    /// 测试注入：替换落盘用的 fsync；nil 时用系统实现。
    var fsyncHook: (@Sendable (Int32) -> Int32)?
    /// 测试注入：让下一次/每次写入返回指定 errno（模拟磁盘写满等），返回 nil 表示正常写入。
    var writeErrorHook: (@Sendable () -> Int32)?  // 返回 0 表示正常写入，非 0 表示写入失败的 errno
    private let splitLock = NSLock()

    public init(log: (@Sendable (String) -> Void)? = nil) {
        self.log = log.map { LogSanitizer.wrapSink($0) }
        self.limiter = AsyncRateLimiter(bytesPerSecond: 0)
    }

    public func updateLimit(bytesPerSecond: Int64) {
        runtimeLock.withLock {
            hasRuntimeLimit = true
            limiter.updateRate(bytesPerSecond)
        }
    }

    public var chunkTable: ChunkTable { chunks }

    public func dispose() {
        disposeLock.lock()
        if disposed {
            disposeLock.unlock()
            return
        }
        disposed = true
        disposeLock.unlock()
        stopPeriodicFlush()
        ioQueue.sync {
            if fd >= 0 { _ = close(fd); fd = -1 }
        }
    }

    private func reserveConnection() {
        connLock.lock(); _connections += 1; connLock.unlock()
    }

    private func releaseConnection() {
        connLock.lock(); _connections = max(0, _connections - 1); connLock.unlock()
    }

    // MARK: - 运行期状态访问器（runtimeLock 保护）

    /// 安装地址列表；只能在没有 worker 运行时调用。
    private func installUrls(_ list: [String]) {
        runtimeLock.lock()
        urls = list
        runtimeLock.unlock()
        resetMirrorIndex()
    }

    /// 把指定地址提到首位并切过去（续传优先用状态里记录的地址）。
    private func promoteUrl(at index: Int) {
        runtimeLock.lock()
        defer { runtimeLock.unlock() }
        guard urls.indices.contains(index) else { return }
        let preferred = urls.remove(at: index)
        urls.insert(preferred, at: 0)
        _mirrorIndex = 0
    }

    private var currentUrl: String {
        runtimeLock.lock(); defer { runtimeLock.unlock() }
        return urls.isEmpty ? "" : urls[abs(_mirrorIndex) % urls.count]
    }

    private func rotateMirror(_ reason: String?) {
        runtimeLock.lock()
        let count = urls.count
        guard count > 1 else { runtimeLock.unlock(); return }
        _mirrorIndex += 1
        let next = urls[abs(_mirrorIndex) % count]
        runtimeLock.unlock()
        log?("[seg] 切换到镜像 \(LogSanitizer.redactURL(next))" + (reason.map { "（原因：\($0)）" } ?? ""))
    }

    private func resetMirrorIndex() {
        runtimeLock.lock(); _mirrorIndex = 0; runtimeLock.unlock()
    }

    @discardableResult
    private func recordConnectionFailure() -> Int {
        runtimeLock.lock(); defer { runtimeLock.unlock() }
        _consecutiveFailures += 1
        return _consecutiveFailures
    }

    private func resetConnectionFailures() {
        runtimeLock.lock()
        _consecutiveFailures = 0
        // 有真实数据进展才清退避计数与闸门；否则瞬时错误的重试轮次会被任意进展清零而永不放弃
        if _backoffWaiters == 0 {
            _backoffRounds = 0
            _backoffGateUntil = 0
        }
        runtimeLock.unlock()
    }

    /// 看门狗一次加锁取失败数与完成标志，避免两次读之间状态变化。
    private func watchdogState() -> (failures: Int, complete: Bool) {
        runtimeLock.lock()
        let failures = _consecutiveFailures
        let unknown = _unknownLength
        let eof = _reachedEof
        runtimeLock.unlock()
        return (failures, unknown ? eof : chunks.isComplete)
    }

    private func beginThrottle() {
        runtimeLock.lock(); _activeThrottles += 1; runtimeLock.unlock()
    }

    private func endThrottle() {
        runtimeLock.lock(); _activeThrottles = max(0, _activeThrottles - 1); runtimeLock.unlock()
    }

    private var isThrottling: Bool {
        runtimeLock.lock(); defer { runtimeLock.unlock() }
        return _activeThrottles > 0
    }

    private var isBackoffWaiting: Bool {
        runtimeLock.lock(); defer { runtimeLock.unlock() }
        return _backoffWaiters > 0
    }

    private enum TransientBackoffOutcome {
        case retry
        case giveUp(Int)
        case cancelled
    }

    /// 判断 HTTP 状态是否属于“服务器临时不可用，可稍后重试”。
    static func isTransientStatus(_ code: Int) -> Bool {
        code == 408 || code == 429 || code == 500 || code == 502 || code == 503 || code == 504
    }

    /// 续传/下载中遇到瞬时 HTTP 错误：整轮共用一次退避（默认 250ms 起倍增，上限 2 秒，或按 Retry-After≤10s）。
    /// 同一轮里并发的多条连接只等闸门，不重复累加失败数；达到 maxRetries 才放弃。
    private enum BackoffDecision {
        case giveUp(Int)
        case planned(round: Int, delay: TimeInterval, waitNanos: UInt64)
    }

    private func waitTransientBackoff(_ status: Int, retryAfter: String?, opts: SegmentDownloadOptions,
                                      ct: CancellationToken) async -> TransientBackoffOutcome {
        let limit = opts.maxRetries > 0 ? opts.maxRetries : 12
        let now = DispatchTime.now().uptimeNanoseconds
        // 锁内只做决策，不跨 await 持锁
        let decision: BackoffDecision = runtimeLock.withLock {
            _backoffWaiters += 1
            if _backoffGateUntil > now {
                return .planned(round: _backoffRounds, delay: 0, waitNanos: _backoffGateUntil - now)
            }
            _backoffRounds += 1
            let round = _backoffRounds
            if round >= limit { return .giveUp(round) }
            let delay = Self.transientRetryDelay(retryAfter: retryAfter, round: round)
            let nanos = UInt64(delay * 1_000_000_000)
            _backoffGateUntil = now &+ nanos
            return .planned(round: round, delay: delay, waitNanos: nanos)
        }
        let deadline: UInt64
        switch decision {
        case .giveUp(let rounds):
            runtimeLock.withLock { _backoffWaiters = max(0, _backoffWaiters - 1) }
            return .giveUp(rounds)
        case .planned(let round, let delay, let waitNanos):
            if delay > 0 {
                log?("[seg] 服务器暂时不可用（HTTP \(status)），第 \(round) 轮重试，\(Int(delay * 1000)) ms 后再试")
            }
            deadline = now &+ waitNanos
        }
        defer { runtimeLock.withLock { _backoffWaiters = max(0, _backoffWaiters - 1) } }
        while DispatchTime.now().uptimeNanoseconds < deadline {
            if ct.isCancellationRequested { return .cancelled }
            let now = DispatchTime.now().uptimeNanoseconds
            guard now < deadline else { break }
            try? await Task.sleep(nanoseconds: min(100_000_000, deadline - now))
        }
        if ct.isCancellationRequested { return .cancelled }
        return .retry
    }

    private static func transientRetryDelay(retryAfter: String?, round: Int) -> TimeInterval {
        if let ra = retryAfter?.trimmingCharacters(in: .whitespaces), let v = Double(ra), v > 0, v <= 10 { return v }
        let exponent = max(0, min(round - 1, 4))
        return min(2.0, 0.25 * pow(2.0, Double(exponent)))
    }

    /// 瞬时错误的重试耗尽：统一的可读提示。
    private func abortTransient(_ status: Int, rounds: Int, ct: CancellationToken) {
        let message = "服务器暂时不可用（HTTP \(status)），连续 \(rounds) 次重试失败，已停止（断点已保留）"
        markStalled(KokonaError.http(message))
        ct.cancel()
    }

    private func markStalled(_ error: Error?) {
        runtimeLock.lock()
        if !_stalled {
            _stalled = true
            if _failError == nil { _failError = error }
        }
        runtimeLock.unlock()
    }

    private func clearStall() {
        runtimeLock.lock()
        _stalled = false
        _failError = nil
        runtimeLock.unlock()
    }

    private var isStalled: Bool {
        runtimeLock.lock(); defer { runtimeLock.unlock() }
        return _stalled
    }

    private func stallError() -> Error? {
        runtimeLock.lock(); defer { runtimeLock.unlock() }
        return _failError
    }

    private var unknownLength: Bool {
        get { runtimeLock.lock(); defer { runtimeLock.unlock() }; return _unknownLength }
        set { runtimeLock.lock(); _unknownLength = newValue; runtimeLock.unlock() }
    }

    private var reachedEof: Bool {
        get { runtimeLock.lock(); defer { runtimeLock.unlock() }; return _reachedEof }
        set { runtimeLock.lock(); _reachedEof = newValue; runtimeLock.unlock() }
    }

    private var dropUserAgent: Bool {
        get { runtimeLock.lock(); defer { runtimeLock.unlock() }; return _dropUserAgent }
        set { runtimeLock.lock(); _dropUserAgent = newValue; runtimeLock.unlock() }
    }

    /// 服务器是否真的支持 Range；worker 遇到 200 回退时会改成 false，多处并发读写。
    private var rangesSupported: Bool {
        get { runtimeLock.lock(); defer { runtimeLock.unlock() }; return _rangesSupported }
        set { runtimeLock.lock(); _rangesSupported = newValue; runtimeLock.unlock() }
    }

    /// 收尾标记：置位后状态检查点不再落盘。
    private var finished: Bool {
        get { runtimeLock.lock(); defer { runtimeLock.unlock() }; return _finished }
        set { runtimeLock.lock(); _finished = newValue; runtimeLock.unlock() }
    }

    private func setValidators(etag: String?, lastModified: String?) {
        runtimeLock.lock()
        _etag = etag
        _lastModified = lastModified
        runtimeLock.unlock()
    }

    private func validators() -> (etag: String?, lastModified: String?) {
        runtimeLock.lock(); defer { runtimeLock.unlock() }
        return (_etag, _lastModified)
    }

    private func clearValidators() { setValidators(etag: nil, lastModified: nil) }

    private func matchesPinnedVersion(_ headers: [String: String]) -> Bool {
        let pinned = validators()
        return SegmentHttpDownloader.matchesPinnedVersion(headers, etag: pinned.etag, lastModified: pinned.lastModified)
    }

    // MARK: - 探测与校验

    /// 探测全新任务的首个可用地址：服务器无视 Accept-Encoding 返回压缩内容时先换镜像，所有地址都压缩才报错。
    private func probeFreshPreferringIdentity(_ opts: SegmentDownloadOptions, ct: CancellationToken) async throws -> ProbeResult {
        let maxTries = max(1, urls.count)
        var tried = Set<String>()
        var lastCompressed: KokonaError?
        for _ in 0..<maxTries {
            let url = currentUrl
            if !tried.insert(url.lowercased()).inserted { break }
            let resp = try await probeFresh(opts, ct: ct)
            // 只有成功响应才按压缩拒绝；4xx/5xx 即使带 Content-Encoding 也按原状态码报错（如 403 提示登录）
            if resp.isSuccess, let compressed = SegmentHttpDownloader.compressedResponseError(resp.headers) {
                lastCompressed = compressed
                let hasNext = urls.count > 1
                log?("[seg] \(LogSanitizer.redactURL(url)) 无视 Accept-Encoding 返回压缩内容（\(resp.headers["content-encoding"] ?? "")）" + (hasNext ? "，尝试下一个地址" : ""))
                if hasNext {
                    rotateMirror("返回压缩内容")
                    continue
                }
                throw compressed
            }
            // 换到未压缩的镜像后把它提到首位，后续分段/重试都优先用它，不再反复碰压缩地址
            let chosen = currentUrl
            if urls.count > 1, let first = urls.first, first.lowercased() != chosen.lowercased() {
                installUrls([chosen] + urls.filter { $0.lowercased() != chosen.lowercased() })
            }
            return resp
        }
        if let lastCompressed { throw lastCompressed }
        return try await probeFresh(opts, ct: ct)
    }

    /// 裸 GET 探测（不带 Range）：临时 5xx 退避重试，连接中途断开也在同地址重试，多镜像逐个轮转。
    private func probeFresh(_ opts: SegmentDownloadOptions, ct: CancellationToken) async throws -> ProbeResult {
        var lastError: Error?
        var lastResult: ProbeResult?
        let urlCount = max(1, urls.count)
        let attemptsPerURL = urlCount > 1 ? 2 : 3
        for _ in 0..<urlCount {
            for attempt in 0..<attemptsPerURL {
                do {
                    let result = try await probeOnce(opts, ct: ct)
                    if !result.isSuccess, urlCount > 1 {
                        lastResult = result
                        rotateMirror("HTTP \(result.statusCode)")
                        break
                    }
                    return result
                } catch {
                    if ct.isCancellationRequested { throw KokonaError.cancelled }
                    lastError = error
                    if attempt + 1 < attemptsPerURL {
                        log?("[seg] 探测连接中途断开，重试（\(attempt + 1)/\(attemptsPerURL - 1)）: \(error.localizedDescription)")
                        try? await sleep(ct, seconds: 0.25)
                        continue
                    }
                    rotateMirror(error.localizedDescription)
                }
            }
        }
        if let lastResult { return lastResult }
        throw lastError ?? KokonaError.http("所有下载地址都不可用")
    }

    /// 探测单个地址：处理 5xx 退避与 403 去 UA 重试；传输层错误交给上层。
    private func probeOnce(_ opts: SegmentDownloadOptions, ct: CancellationToken) async throws -> ProbeResult {
        var retry = 0
        while true {
            var req = buildRequest(opts, currentUrl, range: nil, useRange: false)
            req.httpMethod = "GET"
            let result = try await HttpProbe.probeHeaders(req, timeoutSeconds: 20, ct: ct)
            if result.statusCode == 403 && !dropUserAgent && hasUserAgentHeader(opts) {
                log?("[seg] 403：去掉自定义 User-Agent 重试一次")
                dropUserAgent = true
                req = buildRequest(opts, currentUrl, range: nil, useRange: false)
                req.httpMethod = "GET"
                return try await HttpProbe.probeHeaders(req, timeoutSeconds: 20, ct: ct)
            }
            if result.statusCode == 404 || result.statusCode == 403 || result.statusCode == 401 {
                return result
            }
            if !result.isTransient || retry >= 3 { return result }
            let wait = retryDelay(result, retry: retry)
            log?("[seg] 探测收到 \(result.statusCode)，\(Int(wait * 1000)) ms 后重试（第 \(retry + 1) 次）")
            try await sleep(ct, seconds: wait)
            retry += 1
        }
    }

    /// 用 Range: bytes=0-0 确认服务器真的支持区间（只认 206 且响应头正确）。
    private func verifyRange(_ opts: SegmentDownloadOptions, total: Int64, ct: CancellationToken) async throws -> Bool {
        do {
            var req = buildRequest(opts, currentUrl, range: (0, 0), useRange: true)
            req.httpMethod = "GET"
            let result = try await HttpProbe.probeHeaders(req, timeoutSeconds: 20, ct: ct)
            if result.statusCode == 206 {
                // 206 带压缩编码：isValidPartialHeaders 会判为无效，按"不支持分段"回退单连接 200
                let valid = SegmentHttpDownloader.isValidPartialHeaders(result.headers, start: 0, endExclusive: 1, total: total)
                let sameVersion = matchesPinnedVersion(result.headers)
                if valid && sameVersion { return true }
                if valid && !sameVersion {
                    throw SegmentRemoteChangedError(reason: "Range 能力校验 206 的版本标识与固定版本不一致")
                }
                return false
            }
            if result.statusCode == 200 {
                // 服务器忽略 Range 回整包：压缩内容按“不可分段”处理（单连接 200 若仍压缩会在普通下载里明确报错）
                if !HttpProbe.isIdentityEncoded(result.headers) { return false }
                // 总长与版本仍一致才允许退回单连接，否则按远端变化处理。
                if fullResponseCanReusePrefix(result.headers, total: total) {
                    return false
                }
                throw SegmentRemoteChangedError(reason: "Range 能力校验收到 200，响应版本或总长与固定版本不一致")
            }
            if result.statusCode == 416 { return false }
            return !result.isTransient
        } catch let changed as SegmentRemoteChangedError {
            throw changed
        } catch {
            if ct.isCancellationRequested { throw KokonaError.cancelled }
            log?("[seg] Range 能力校验失败，按不可分段处理: \(error.localizedDescription)")
            return false
        }
    }

    private func findRangeCapableMirror(_ opts: SegmentDownloadOptions, total: Int64, ct: CancellationToken) async throws -> String? {
        for url in urls where url.lowercased() != currentUrl.lowercased() {
            do {
                var req = buildRequest(opts, url, range: (0, 0), useRange: true)
                req.httpMethod = "GET"
                let result = try await HttpProbe.probeHeaders(req, timeoutSeconds: 20, ct: ct)
                if result.statusCode == 206,
                   SegmentHttpDownloader.isValidPartialHeaders(result.headers, start: 0, endExclusive: 1, total: total),
                   matchesPinnedVersion(result.headers) {
                    return url
                }
            } catch {
                if ct.isCancellationRequested { throw KokonaError.cancelled }
                log?("[seg] 镜像 \(LogSanitizer.redactURL(url)) Range 能力校验失败: \(error.localizedDescription)")
            }
        }
        return nil
    }

    /// 续传头部指纹校验：true=一致，false=内容已变，nil=无法判断（网络错误/响应不支持，按原断点继续）。
    private func verifyResumeHeadDigest(opts: SegmentDownloadOptions, length: Int64, expected: String,
                                        ct: CancellationToken) async -> Bool? {
        guard length > 0, length <= Int64(Int32.max) else { return nil }
        do {
            var req = buildRequest(opts, currentUrl, range: (0, length - 1), useRange: true)
            req.httpMethod = "GET"
            let session = try await openStream(req, timeoutSeconds: 20, ct: ct)
            let cancelObs = ct.addCancelObserver { session.cancel() }
            defer { ct.removeCancelObserver(cancelObs); session.finish() }
            let headers = session.headers
            guard HttpProbe.isIdentityEncoded(headers) else { return nil }
            if session.statusCode == 206 {
                guard SegmentHttpDownloader.isValidPartialHeaders(headers, start: 0, endExclusive: length, total: chunks.totalLengthValue),
                      matchesPinnedVersion(headers) else { return nil }
            } else if session.statusCode == 200 {
                guard fullResponseCanReusePrefix(headers, total: chunks.totalLengthValue) else { return nil }
            } else {
                return nil
            }
            var data = Data()
            data.reserveCapacity(Int(length))
            for await chunk in session.stream {
                if ct.isCancellationRequested { return nil }
                data.append(chunk)
                if Int64(data.count) >= length { break }
            }
            session.cancel()
            guard Int64(data.count) >= length else { return nil }
            let actual = HeadDigest.hex(data.prefix(Int(length)))
            return actual == expected
        } catch {
            if ct.isCancellationRequested { return nil }
            log?("[seg] 续传头部指纹校验失败，按原断点继续: \(error.localizedDescription)")
            return nil
        }
    }

    private func probeValidators(_ opts: SegmentDownloadOptions, ct: CancellationToken) async throws -> ProbeResult {
        var req = buildRequest(opts, currentUrl, range: (0, 0), useRange: true)
        req.httpMethod = "GET"
        return try await HttpProbe.probeHeaders(req, timeoutSeconds: 20, ct: ct)
    }

    /// 整理续传探测结果：206 要求响应头自洽，200 把 Content-Length 当总长；其它状态返回 nil，别把错误页长度当新总长。
    private static func resumeProbeSummary(_ probe: ProbeResult) -> (etag: String?, lastModified: String?, total: Int64)? {
        guard HttpProbe.isIdentityEncoded(probe.headers) else { return nil }
        switch probe.statusCode {
        case 206:
            guard let total = parseContentRangeLength(probe.headers["content-range"]), total > 0,
                  isValidPartialHeaders(probe.headers, start: 0, endExclusive: 1, total: total) else { return nil }
            return (probe.etag, probe.lastModified, total)
        case 200:
            return (probe.etag, probe.lastModified, probe.contentLength ?? -1)
        default:
            return nil
        }
    }

    internal static func validatorsChanged(_ state: SegmentStateFile, now: (etag: String?, lastModified: String?, total: Int64)) -> Bool {
        if now.total > 0 && state.totalLength > 0 && now.total != state.totalLength { return true }
        if let s = state.etag, !s.isEmpty, let n = now.etag, !n.isEmpty, s != n { return true }
        if let s = state.lastModified, !s.isEmpty, let n = now.lastModified, !n.isEmpty, s != n { return true }
        return false
    }

    /// 只接受未压缩的原始响应：我们按偏移写盘，任何压缩编码都会让长度与解压后的正文对不上。
    static func compressedResponseError(_ headers: [String: String]) -> KokonaError? {
        guard !HttpProbe.isIdentityEncoded(headers) else { return nil }
        let encoding = headers["content-encoding"]?.trimmingCharacters(in: .whitespaces) ?? ""
        return KokonaError.http("服务器没有按请求返回原始内容，而是返回了压缩内容（Content-Encoding: \(encoding)），为避免文件被截断已停止下载。请更换下载源或联系站点管理员")
    }

    /// 响应里的 ETag / Last-Modified 要与初始探测固定的一致；初始没提供的校验器不参与比较。
    private static func matchesPinnedVersion(_ headers: [String: String], etag: String?, lastModified: String?) -> Bool {
        if let pinned = etag?.trimmingCharacters(in: .whitespaces), !pinned.isEmpty {
            let got = headers["etag"]?.trimmingCharacters(in: .whitespaces) ?? ""
            if got != pinned { return false }
        }
        if let pinned = lastModified?.trimmingCharacters(in: .whitespaces), !pinned.isEmpty {
            let got = headers["last-modified"]?.trimmingCharacters(in: .whitespaces) ?? ""
            if got != pinned { return false }
        }
        return true
    }

    private static func fullResponseMatchesTotal(_ headers: [String: String], total: Int64) -> Bool {
        if let raw = headers["content-length"], let length = Int64(raw.trimmingCharacters(in: .whitespaces)) {
            return length == total
        }
        return true
    }

    /// 200 整包能否沿用旧前缀：必须是未压缩内容，总长与版本要匹配，且至少有一个可信证据（Content-Length 或固定过校验器），防止把错误页写进断点。
    private func fullResponseCanReusePrefix(_ headers: [String: String], total: Int64) -> Bool {
        guard HttpProbe.isIdentityEncoded(headers),
              SegmentHttpDownloader.fullResponseMatchesTotal(headers, total: total), matchesPinnedVersion(headers) else { return false }
        let hasLength = !(headers["content-length"]?.trimmingCharacters(in: .whitespaces).isEmpty ?? true)
        let pinned = validators()
        let hasEtag = !((pinned.etag ?? "").trimmingCharacters(in: .whitespaces).isEmpty)
        let hasModified = !((pinned.lastModified ?? "").trimmingCharacters(in: .whitespaces).isEmpty)
        return hasLength || hasEtag || hasModified
    }

    /// If-Range 只能用强 ETag 或 Last-Modified；弱 ETag（W/ 前缀）不能用，回退到 Last-Modified。
    static func ifRangeValue(etag: String?, lastModified: String?) -> String? {
        if let raw = etag?.trimmingCharacters(in: .whitespaces), !raw.isEmpty {
            let isWeak = raw.hasPrefix("W/") || raw.hasPrefix("w/")
            if !isWeak && raw.hasPrefix("\"") && raw.hasSuffix("\"") && raw.count >= 2 { return raw }
        }
        if let lm = lastModified?.trimmingCharacters(in: .whitespaces), !lm.isEmpty { return lm }
        return nil
    }

    private func markRemoteChanged(_ reason: String, ct: CancellationToken) {
        runtimeLock.lock()
        if _remoteChanged == nil { _remoteChanged = SegmentRemoteChangedError(reason: reason) }
        runtimeLock.unlock()
        log?("[seg] 远端文件在下载期间已变化：\(reason)")
        ct.cancel()
    }

    private func hasRemoteChanged() -> Bool {
        runtimeLock.lock(); defer { runtimeLock.unlock() }
        return _remoteChanged != nil
    }

    private func takeRemoteChange() -> SegmentRemoteChangedError? {
        runtimeLock.lock(); defer { runtimeLock.unlock() }
        let changed = _remoteChanged
        _remoteChanged = nil
        return changed
    }

    private func takeWorkerErrors() -> [Error] {
        runtimeLock.lock(); defer { runtimeLock.unlock() }
        let errors = _workerErrors
        _workerErrors = []
        return errors
    }

    private var _fatalError: KokonaError?

    private func resetRunErrors() {
        runtimeLock.lock()
        _workerErrors.removeAll()
        _remoteChanged = nil
        _fatalError = nil
        _backoffRounds = 0
        _backoffGateUntil = 0
        runtimeLock.unlock()
    }

    /// 致命 I/O 错误：记下第一条并取消所有 worker。
    private func recordFatal(_ error: KokonaError, ct: CancellationToken) {
        runtimeLock.lock()
        if _fatalError == nil { _fatalError = error }
        runtimeLock.unlock()
        log?("[seg] 致命错误: \(error.localizedDescription)")
        ct.cancel()
    }

    private func takeFatalError() -> KokonaError? {
        runtimeLock.lock(); defer { runtimeLock.unlock() }
        return _fatalError
    }

    /// worker 统一收尾：致命写盘错误走立即失败通道，其余仍记普通 worker 错误。
    private func failWorker(_ error: Error, ct: CancellationToken) {
        if let fatal = error as? SegmentFatalError {
            recordFatal(fatal.underlying, ct: ct)
        } else if let k = error as? KokonaError, case .diskSpace = k {
            recordFatal(k, ct: ct)
        } else {
            recordWorkerError(error)
        }
    }

    // MARK: - 下载主流程

    public func download(_ opts: SegmentDownloadOptions,
                         progress: (@Sendable (SegmentProgress) -> Void)? = nil,
                         ct: CancellationToken = CancellationToken()) async throws -> SegmentProgress {
        do {
            try FileManager.default.createDirectory(atPath: opts.directory, withIntermediateDirectories: true)
        } catch {
            throw LocalIOErrorText.describeCocoa(error, action: "创建保存目录「\(opts.directory)」")
        }
        installUrls(buildUrlList(opts))

        var target: String?
        let explicitName = (opts.fileName ?? "").trimmingCharacters(in: .whitespaces)
        if opts.fileNameIsExplicit, !explicitName.isEmpty, let name = opts.fileName {
            target = opts.directory + "/" + SegmentHttpDownloader.sanitize(name)
        }
        let key = SegmentHttpDownloader.sanitize(opts.partKey ?? opts.fileName ?? SegmentHttpDownloader.guessName(opts.url))
        let preferredParts = opts.partsDirectory ?? opts.directory
        let partsDir = SegmentHttpDownloader.resolvePartsDirectory(opts.partsDirectory, opts.directory)
        let relocatedParts = partsDir != preferredParts
        try FileManager.default.createDirectory(atPath: partsDir, withIntermediateDirectories: true)
        if relocatedParts { tryHideDirectory(partsDir) }
        let part = partsDir + "/" + key + ".kdpart"
        let statePath = part + ".state.json"

        var state: SegmentStateFile?
        var total: Int64 = 0
        var fresh = true

        if let loaded = SegmentHttpDownloader.tryLoadState(statePath), FileManager.default.fileExists(atPath: part),
           urls.contains(where: { URLUserInfo.sameIgnoringCredentials($0.lowercased(), loaded.url.lowercased()) }), loaded.totalLength > 0 {
            state = loaded
            // 续传优先沿用状态里的地址，免得失效主地址的错误页被当成远端变化而清掉断点。
            if let idx = urls.firstIndex(where: { URLUserInfo.sameIgnoringCredentials($0.lowercased(), loaded.url.lowercased()) }), idx > 0 {
                promoteUrl(at: idx)
            }
            total = loaded.totalLength
            rangesSupported = loaded.rangesSupported
            chunks.restore(totalLength: total, segments: loaded.segments)
            fresh = false
            setValidators(etag: loaded.etag, lastModified: loaded.lastModified)
            if let d = loaded.headDigest, let l = loaded.headDigestLength, l > 0 {
                runtimeLock.withLock { _headDigest = d; _headDigestLength = l }
            }
            if !loaded.filePath.isEmpty {
                let loadedName = (loaded.filePath as NSString).lastPathComponent
                // 旧状态里可能是临时文件名，续传时不再沿用。
                if !FileNameResolver.isTemporaryName(loadedName, urls: urls) {
                    target = loaded.filePath
                }
            }
        }

        // 旧版本的状态文件可能残留带账号密码的地址：继续/续传时顺手原地脱敏
        if FileManager.default.fileExists(atPath: statePath) {
            SegmentHttpDownloader.scrubCredentialsInStateFile(statePath)
        }

        // 已取消就别再打开断点文件，免得销毁流程之外又占用 fd 和定时器。
        if ct.isCancellationRequested { throw KokonaError.cancelled }
        fd = open(part, O_RDWR | O_CREAT, 0o644)  // 续传指纹校验需要回读头部，用可读可写
        guard fd >= 0 else { throw KokonaError.io("无法打开断点文件 \(part)") }
        opts.onPartOpened?()
        dataSyncedAndClosed = false

        if chunks.totalLengthValue <= 0 {
            if ftruncate(fd, 0) != 0 {
                throw KokonaError.io("初始化断点文件失败: \(SegmentHttpDownloader.posixError())")
            }
        }
        if !fresh {
            reconcileResumeSegments()
        }

        if !fresh && !currentUrl.lowercased().hasPrefix("ftp://") {
            do {
                let now = try await probeValidators(opts, ct: ct)
                if let observed = SegmentHttpDownloader.resumeProbeSummary(now) {
                    let hasValidators = !(state!.etag ?? "").isEmpty || !(state!.lastModified ?? "").isEmpty
                    var digestMismatch = false
                    if SegmentHttpDownloader.validatorsChanged(state!, now: observed) {
                        log?("[seg] 远端文件已变化（ETag/Last-Modified/总长度），丢弃断点重新下载")
                    } else if !hasValidators, let cachedDigest = runtimeLock.withLock({ _headDigest }),
                              let cachedLen = runtimeLock.withLock({ Optional(_headDigestLength) }), cachedLen > 0,
                              rangesSupported {
                        // 服务端不提供任何版本校验器：用开头一段内容的指纹判断远端是否被同大小替换。
                        let verdict = await verifyResumeHeadDigest(opts: opts, length: cachedLen, expected: cachedDigest, ct: ct)
                        if verdict == false {
                            log?("[seg] 远端文件内容已变化（头部指纹不一致），丢弃断点重新下载")
                            digestMismatch = true
                        }
                    }
                    if SegmentHttpDownloader.validatorsChanged(state!, now: observed) || digestMismatch {
                        fresh = true
                        clearValidators()
                        refreshHeadDigestAfterRewrite()
                        setCompletedLength(0)
                        chunks.initialize(totalLength: 0)
                        if ftruncate(fd, 0) != 0 {
                            throw KokonaError.io("重置断点文件失败: \(SegmentHttpDownloader.posixError())")
                        }
                        tryDelete(statePath)
                        setValidators(etag: now.etag, lastModified: now.lastModified)
                    } else if target == nil || FileNameResolver.isTemporaryName((target! as NSString).lastPathComponent, urls: urls) {
                        // 断点仍有效，但还缺真实文件名（或旧状态是临时名）：用这次探测结果补全。
                        target = opts.directory + "/" + SegmentHttpDownloader.sanitize(pickName(opts, currentUrl, now))
                    }
                } else {
                    // 探测结果不可信（错误页或 206 响应头不合法），不能据此清断点，按原断点继续。
                    log?("[seg] 续传前校验探测返回 HTTP \(now.statusCode)（非成功或响应头无效），忽略本次探测并按原断点继续")
                }
            } catch {
                if ct.isCancellationRequested { throw KokonaError.cancelled }
                log?("[seg] 续传前校验失败，按原断点继续: \(error.localizedDescription)")
            }
        }

        filePath = target
        // 续传探测期间任务池可能已重分额度，显式更新（包括取消限速）优先。
        runtimeLock.withLock {
            if !hasRuntimeLimit { limiter.updateRate(opts.speedLimit) }
        }
        self.statePath = statePath
        finished = false
        setCompletedLength(0)
        unknownLength = false
        reachedEof = false
        resetConnectionFailures()
        dropUserAgent = false
        clearStall()

        // 周期检查点放在专用串行 I/O 队列：不占并发线程池，fsync / 写状态与下载解耦。
        let flushMs = Int(ProcessInfo.processInfo.environment["KOKONA_FLUSH_MS"] ?? "2000") ?? 2000
        func startPeriodicTasks() {
            if flushMs > 0 {
                let timer = DispatchSource.makeTimerSource(queue: ioQueue)
                timer.schedule(deadline: .now() + .milliseconds(flushMs), repeating: .milliseconds(flushMs))
                timer.setEventHandler { [weak self] in
                    guard let self, self.fd >= 0 else { return }
                    _ = fsync(self.fd)
                }
                timer.resume()
                flushTimer = timer
            }
            let sTimer = DispatchSource.makeTimerSource(queue: ioQueue)
            sTimer.schedule(deadline: .now() + .seconds(2), repeating: .seconds(2))
            sTimer.setEventHandler { [weak self] in
                self?.writeStateFileNow()
            }
            sTimer.resume()
            stateTimer = sTimer
        }
        startPeriodicTasks()
        defer { stopPeriodicFlush() }

        var restarts = 0
        let maxRestarts = 2
        while true {
            resetWorkerTasks()
            resetRunErrors()
            let runCt = CancellationToken()
            let runCancelObs = ct.addCancelObserver { runCt.cancel() }
            defer { ct.removeCancelObserver(runCancelObs) }
            do {
                if ct.isCancellationRequested { throw KokonaError.cancelled }
                if fresh {
                    try await runFresh(opts, part: part, statePath: statePath, progress: progress, ct: runCt)
                } else {
                    try await runResume(opts, part: part, statePath: statePath, progress: progress, ct: runCt)
                }
                if ct.isCancellationRequested { throw KokonaError.cancelled }
                if isStalled {
                    throw stallError() ?? KokonaError.stalled("超过 \((opts.stallTimeout ?? 60)) 秒没有收到任何数据，已停止（断点已保留）")
                }
                if !isReallyComplete {
                    throw KokonaError.io(unknownLength
                        ? "下载未完成（已收到 \(completedLength) 字节），断点已丢弃"
                        : "下载未完成（\(chunks.completedLength) / \(chunks.totalLengthValue) 字节），断点已保留")
                }
                // 收尾：先停周期 I/O 并排空队列，免得删掉的状态文件又被写回；任一步失败都抛错并保留断点供重试。
                stopPeriodicFlush()
                await drainIOQueue()
                do {
                    if !unknownLength && fd >= 0 {
                        if ftruncate(fd, chunks.totalLengthValue) != 0 {
                            throw LocalIOErrorText.describe(errno, action: "写入最终文件大小")
                        }
                    }
                    if fd >= 0 {
                        if fsync(fd) != 0 {
                            throw LocalIOErrorText.describe(errno, action: "数据落盘")
                        }
                        if close(fd) != 0 {
                            let message = SegmentHttpDownloader.posixError()
                            fd = -1
                            throw KokonaError.io("关闭文件失败：\(message)（断点已保留）")
                        }
                        fd = -1
                        dataSyncedAndClosed = true
                    }
                    let desired = filePath ?? (opts.directory + "/" + SegmentHttpDownloader.sanitize(opts.fileName ?? SegmentHttpDownloader.guessName(currentUrl)))
                    let finalPath = try claimTargetPath(part: part, desired: desired, overwrite: opts.overwriteTarget)
                    finished = true
                    filePath = finalPath
                    tryDelete(statePath)
                    if relocatedParts { SegmentHttpDownloader.tryRemoveEmptyDirectory(partsDir) }
                    return SegmentProgress(totalLength: totalLengthValue, completedLength: completedLength, connections: 0,
                                       speed: 0, state: .completed, segments: chunks.snapshot().count, filePath: finalPath)
                } catch {
                    if fd >= 0 {
                        _ = close(fd)
                        fd = -1
                    }
                    throw error
                }
            } catch let changed as SegmentRemoteChangedError {
                // 远端版本变了：丢弃旧断点从头下载，绝不按旧分段偏移拼接。
                stopPeriodicFlush()
                await drainIOQueue()
                restarts += 1
                if restarts > maxRestarts {
                    setCompletedLength(0)
                    chunks.initialize(totalLength: 0)
                    if fd >= 0 { _ = ftruncate(fd, 0) }
                    tryDelete(statePath)
                    throw KokonaError.io("远端文件在下载期间多次变化（\(changed.reason)），已停止并清理断点")
                }
                log?("[seg] 远端文件已变化（\(changed.reason)），丢弃旧断点并从头重新下载")
                fresh = true
                clearValidators()
                refreshHeadDigestAfterRewrite()
                setCompletedLength(0)
                chunks.initialize(totalLength: 0)
                if ftruncate(fd, 0) != 0 {
                    throw KokonaError.io("重置断点文件失败: \(SegmentHttpDownloader.posixError())")
                }
                tryDelete(statePath)
                clearStall()
                resetConnectionFailures()
                reachedEof = false
                unknownLength = false
                resetSpeedBaseline(0)
                startPeriodicTasks()
                continue
            } catch KokonaError.cancelled {
                stopPeriodicFlush()
                await saveState()
                if let fatal = takeFatalError() { throw fatal }
                if isStalled {
                    if let f = stallError() { throw f }
                    throw KokonaError.stalled("超过 \((opts.stallTimeout ?? 60)) 秒没有收到任何数据，已停止（断点已保留）")
                }
                throw KokonaError.cancelled
            } catch let fatal as SegmentFatalError {
                stopPeriodicFlush()
                await saveState()
                throw fatal.underlying
            } catch {
                stopPeriodicFlush()
                if let fatal = takeFatalError() {
                    await saveState()
                    throw fatal
                }
                if let k = error as? KokonaError, case .diskSpace = k {
                    await saveState()
                    throw k
                }
                if isStalled {
                    await saveState()
                    if let f = stallError() { throw f }
                    throw KokonaError.stalled("超过 \((opts.stallTimeout ?? 60)) 秒没有收到任何数据，已停止（断点已保留）")
                }
                await saveState()
                throw error
            }
        }
    }

    private func runFtpAsync(_ opts: SegmentDownloadOptions, part: String, statePath: String,
                             progress: (@Sendable (SegmentProgress) -> Void)?, ct: CancellationToken) async throws {
        guard let uri = URL(string: currentUrl) else { throw KokonaError.http("FTP 地址无法解析") }
        // URL.path 已解码过一次，别再解，否则字面 %XX 会被误当转义序列。
        let remotePath = uri.path
        if filePath == nil {
            filePath = opts.directory + "/" + SegmentHttpDownloader.sanitize(opts.fileName ?? SegmentHttpDownloader.guessName(currentUrl))
        }
        let probe = try await FtpConnection.connect(uri: uri, ct: ct)
        defer { probe.dispose() }
        let total = try await probe.size(path: remotePath, ct: ct)
        if total <= 0 { throw KokonaError.io("FTP SIZE 返回 0，无法分段") }
        try ensureFreeSpace(opts.directory, needed: total)
        chunks.initialize(totalLength: total)
        try preparePartFile(total: total, sparse: opts.sparsePreallocation)
        rangesSupported = true
        chunks.claim(0)

        reserveConnection()
        let worker0 = Task { () async -> Void in
            do { try await runFtpWorker(opts, uri: uri, remotePath: remotePath, segId: 0, progress: progress, ct: ct) }
            catch { failWorker(error, ct: ct) }
        }
        registerWorker(worker0)
        let spawnFtp: @Sendable (Int) -> Void = { segId in
            let t = Task { () async -> Void in
                do { try await self.runFtpWorker(opts, uri: uri, remotePath: remotePath, segId: segId, progress: progress, ct: ct) }
                catch { self.failWorker(error, ct: ct) }
            }
            self.registerWorker(t)
        }
        let monitor = Task { () async -> Void in
            do { try await runMonitor(opts, statePath: statePath, total: total, progress: progress, ct: ct, spawn: spawnFtp) }
            catch { failWorker(error, ct: ct) }
        }
        _ = await monitor.value
        await awaitAllWorkers()
        try throwIfWorkerError()
    }

    private func runFtpWorker(_ opts: SegmentDownloadOptions, uri: URL, remotePath: String, segId: Int,
                              progress: (@Sendable (SegmentProgress) -> Void)?, ct: CancellationToken) async throws {
        defer { releaseConnection() }
        guard let seg = chunks.segment(segId) else { return }
        let offset = seg.start + seg.written
        do {
            let conn = try await FtpConnection.connect(uri: uri, ct: ct)
            defer { conn.dispose() }
            let data = try await conn.openRead(path: remotePath, offset: offset, ct: ct)
            let cancelObs = ct.addCancelObserver { data.cancel() }
            defer { ct.removeCancelObserver(cancelObs); data.dispose() }
            try await pumpFtp(data, segId: segId, progress: progress, ct: ct)
            chunks.release(segId)
        } catch KokonaError.cancelled {
            throw KokonaError.cancelled
        } catch let fatal as SegmentFatalError {
            recordFatal(fatal.underlying, ct: ct)
            chunks.release(segId)
        } catch {
            log?("[seg/ftp] 段 \(segId) 连接失败: \(error.localizedDescription)")
            countIfIncomplete(segId)
            chunks.release(segId)
        }
    }

    private func pumpFtp(_ data: FtpDataConnection, segId: Int,
                         progress: (@Sendable (SegmentProgress) -> Void)?, ct: CancellationToken) async throws {
        var lastReport = DispatchTime.now().uptimeNanoseconds
        while true {
            if ct.isCancellationRequested { throw KokonaError.cancelled }
            guard let seg = chunks.segment(segId) else { break }
            let pos = seg.start + seg.written
            let room = seg.end - pos
            if room <= 0 { break }
            guard let chunk = try await data.readChunk(ct) else { break }
            let take = min(Int64(chunk.count), room)
            let slice = Data(chunk.prefix(Int(take)))
            try writeAll(slice, at: pos)
            chunks.advance(segId, by: take)
            addCompletedLength(take)
            beginThrottle()
            await limiter.throttle(slice.count, ct: ct)
            endThrottle()
            let now = DispatchTime.now().uptimeNanoseconds
            if now - lastReport >= 250_000_000 {
                lastReport = now
                report(progress)
            }
        }
    }

    private func runFresh(_ opts: SegmentDownloadOptions, part: String, statePath: String,
                          progress: (@Sendable (SegmentProgress) -> Void)?, ct: CancellationToken) async throws {
        if currentUrl.lowercased().hasPrefix("ftp://") {
            try await runFtpAsync(opts, part: part, statePath: statePath, progress: progress, ct: ct)
            return
        }
        // 服务器无视 Accept-Encoding: identity 仍返回压缩内容时，这里会先换镜像，全部压缩则直接报错：
        // 系统会自动解压，压缩长度与正文对不上，宁可停下也绝不能把截断的文件当成功（见实测 S-01）。
        let resp = try await probeFreshPreferringIdentity(opts, ct: ct)
        guard resp.isSuccess else {
            let needsLogin = (resp.statusCode == 401 || resp.statusCode == 403) && !hasCookieHeader(opts)
            let hint = needsLogin ? "（该站点可能需要登录。若这是浏览器扩展接管的下载：请点扩展图标 →「授权访问网站」，否则转发时不会带上登录 Cookie）" : ""
            throw KokonaError.http("HTTP \(resp.statusCode)\(hint)")
        }
        let total = resp.contentLength ?? -1
        rangesSupported = total > 0 && resp.acceptsRanges
        setValidators(etag: resp.etag, lastModified: resp.lastModified)
        if filePath == nil {
            filePath = opts.directory + "/" + SegmentHttpDownloader.sanitize(pickName(opts, currentUrl, resp))
        }

        if total <= 0 {
            unknownLength = true
            rangesSupported = false
            log?("[seg] 服务器未提供 Content-Length，改为单连接顺序下载（不支持断点续传）")
            try await runUnknownLength(opts, resp: resp, progress: progress, ct: ct)
            return
        }
        try ensureFreeSpace(opts.directory, needed: total)

        if rangesSupported && opts.maxConnections > 1 && total >= opts.minSplitSize * 2 {
            let ok = try await verifyRange(opts, total: total, ct: ct)
            if !ok {
                if let capable = try await findRangeCapableMirror(opts, total: total, ct: ct) {
                    let reordered = [capable] + urls.filter { $0.lowercased() != capable.lowercased() }
                    installUrls(reordered)
                    log?("[seg] 主地址忽略 Range，分段改走镜像: \(LogSanitizer.redactURL(capable))")
                } else {
                    rangesSupported = false
                    log?("[seg] 服务器声明 Accept-Ranges 但忽略 Range 请求，改为单连接顺序下载")
                }
            }
        }

        // 起步按目标连接数均分 [0,total)，避免逐次对半切导致爬坡慢。
        let initialParts = rangesSupported
            ? SegmentHttpDownloader.initialPartCount(totalLength: total, maxConnections: opts.maxConnections,
                                                 minSplitSize: opts.minSplitSize)
            : 1
        chunks.initialize(totalLength: total, parts: initialParts)
        try preparePartFile(total: total, sparse: opts.sparsePreallocation)
        chunks.claim(0)

        // 第 0 段：不支持 Range 时用裸 GET 读整份并跳过前缀；支持时用带 Range 的请求，其余均分段由监视器补领。
        reserveConnection()
        let worker0 = Task { () async -> Void in
            do {
                if rangesSupported {
                    try await runRangeWorker(opts, segId: 0, progress: progress, ct: ct)
                } else {
                    try await runPlainWorker(opts, segId: 0, progress: progress, ct: ct)
                }
            } catch { failWorker(error, ct: ct) }
        }
        registerWorker(worker0)
        let monitor = Task { () async -> Void in
            do { try await runMonitor(opts, statePath: statePath, total: total, progress: progress, ct: ct) }
            catch { failWorker(error, ct: ct) }
        }
        _ = await monitor.value
        await awaitAllWorkers()
        try throwIfWorkerError()
    }

    private func runUnknownLength(_ opts: SegmentDownloadOptions, resp: ProbeResult,
                                  progress: (@Sendable (SegmentProgress) -> Void)?, ct: CancellationToken) async throws {
        reserveConnection()
        defer { releaseConnection() }
        var session: StreamingSession
        while true {
            var req = buildRequest(opts, currentUrl, range: nil, useRange: false)
            req.httpMethod = "GET"
            let s = try await openStream(req, timeoutSeconds: 60, ct: ct)
            if s.statusCode != 200 && SegmentHttpDownloader.isTransientStatus(s.statusCode) {
                let status = s.statusCode
                let ra = s.headers["retry-after"]
                s.cancel()
                let outcome = await waitTransientBackoff(status, retryAfter: ra, opts: opts, ct: ct)
                switch outcome {
                case .retry: continue
                case .giveUp(let rounds):
                    abortTransient(status, rounds: rounds, ct: ct)
                    throw KokonaError.http("服务器暂时不可用（HTTP \(status)），连续 \(rounds) 次重试失败，已停止（断点已保留）")
                case .cancelled: throw KokonaError.cancelled
                }
            }
            session = s
            break
        }
        let cancelObs = ct.addCancelObserver { session.cancel() }
        defer { ct.removeCancelObserver(cancelObs); session.finish() }
        // 未知总长时正文还没读，要复核第二次 GET：非 200、版本或长度与首次探测不符都拒绝写入。
        guard session.statusCode == 200 else {
            session.cancel()
            throw KokonaError.http("HTTP \(session.statusCode)")
        }
        if let compressed = SegmentHttpDownloader.compressedResponseError(session.headers) {
            session.cancel()
            throw compressed
        }
        guard matchesPinnedVersion(session.headers) else {
            session.cancel()
            throw KokonaError.http("HTTP 200 但响应版本标识与初始探测不一致")
        }
        if let expected = resp.contentLength,
           let got = HttpProbe.contentLength(session.headers), expected != got {
            session.cancel()
            throw KokonaError.http("HTTP 200 但 Content-Length \(got) 与初始探测 \(expected) 不一致")
        }
        var pos: Int64 = 0
        var lastReport = DispatchTime.now().uptimeNanoseconds
        for await chunk in session.stream {
            if ct.isCancellationRequested { session.cancel(); throw KokonaError.cancelled }
            try writeAll(chunk, at: pos)
            pos += Int64(chunk.count)
            addCompletedLength(Int64(chunk.count))
            beginThrottle()
            await limiter.throttle(chunk.count, ct: ct)
            endThrottle()
            let now = DispatchTime.now().uptimeNanoseconds
            if now - lastReport >= 250_000_000 {
                lastReport = now
                speedTick()
                report(progress)
            }
        }
        if ct.isCancellationRequested { throw KokonaError.cancelled }
        if let err = session.completionError {
            // 连接中途断流不能当成正常 EOF，否则会把截断文件当成功
            throw KokonaError.io("连接中途断开（已收到 \(completedLength) 字节）: \(err.localizedDescription)")
        }
        reachedEof = true
        totalLength = completedLength
        speedTick()
        report(progress)
    }

    private func runResume(_ opts: SegmentDownloadOptions, part: String, statePath: String,
                           progress: (@Sendable (SegmentProgress) -> Void)?, ct: CancellationToken) async throws {
        if currentUrl.lowercased().hasPrefix("ftp://") {
            try await runFtpResume(opts, part: part, statePath: statePath, progress: progress, ct: ct)
            return
        }
        try preparePartFile(total: chunks.totalLengthValue, sparse: opts.sparsePreallocation)
        setCompletedLength(chunks.completedLength)
        for seg in chunks.snapshot() where !seg.isComplete { chunks.release(seg.id) }
        if let first = chunks.claimNextUnfinished() {
            reserveConnection()
            let firstWorker = Task { () async -> Void in
                do { try await runRangeWorker(opts, segId: first.id, progress: progress, ct: ct) }
                catch { failWorker(error, ct: ct) }
            }
            registerWorker(firstWorker)
        }
        let monitor = Task { () async -> Void in
            do { try await runMonitor(opts, statePath: statePath, total: chunks.totalLengthValue, progress: progress, ct: ct) }
            catch { failWorker(error, ct: ct) }
        }
        _ = await monitor.value
        await awaitAllWorkers()
        try throwIfWorkerError()
    }

    /// FTP 续传：先重新 SIZE 确认远端总长没变，再从各段已写位置继续；不一致就拒绝续传并保留断点。
    private func runFtpResume(_ opts: SegmentDownloadOptions, part: String, statePath: String,
                              progress: (@Sendable (SegmentProgress) -> Void)?, ct: CancellationToken) async throws {
        guard let uri = URL(string: currentUrl) else { throw KokonaError.http("FTP 地址无法解析") }
        let remotePath = uri.path
        if filePath == nil {
            filePath = opts.directory + "/" + SegmentHttpDownloader.sanitize(opts.fileName ?? SegmentHttpDownloader.guessName(currentUrl))
        }
        let remoteTotal: Int64
        do {
            let probe = try await FtpConnection.connect(uri: uri, ct: ct)
            defer { probe.dispose() }
            remoteTotal = try await probe.size(path: remotePath, ct: ct)
        }
        let localTotal = chunks.totalLengthValue
        guard remoteTotal == localTotal else {
            throw KokonaError.io("FTP 续传校验失败：远端 SIZE \(remoteTotal) 与断点总长 \(localTotal) 不一致，已保留断点")
        }
        try preparePartFile(total: localTotal, sparse: opts.sparsePreallocation)
        setCompletedLength(chunks.completedLength)
        rangesSupported = true
        for seg in chunks.snapshot() where !seg.isComplete { chunks.release(seg.id) }
        if let first = chunks.claimNextUnfinished() {
            reserveConnection()
            let firstWorker = Task { () async -> Void in
                do { try await runFtpWorker(opts, uri: uri, remotePath: remotePath, segId: first.id, progress: progress, ct: ct) }
                catch { failWorker(error, ct: ct) }
            }
            registerWorker(firstWorker)
        }
        let spawnFtp: @Sendable (Int) -> Void = { segId in
            let t = Task { () async -> Void in
                do { try await self.runFtpWorker(opts, uri: uri, remotePath: remotePath, segId: segId, progress: progress, ct: ct) }
                catch { self.failWorker(error, ct: ct) }
            }
            self.registerWorker(t)
        }
        let monitor = Task { () async -> Void in
            do { try await runMonitor(opts, statePath: statePath, total: localTotal, progress: progress, ct: ct, spawn: spawnFtp) }
            catch { failWorker(error, ct: ct) }
        }
        _ = await monitor.value
        await awaitAllWorkers()
        try throwIfWorkerError()
    }

    private func recordWorkerError(_ error: Error) {
        runtimeLock.lock()
        _workerErrors.append(error)
        runtimeLock.unlock()
    }

    /// 登记所有 worker（含 monitor 拉起的），供 monitor 结束后统一等待，避免它们在关闭 fd 后还在跑。
    private func registerWorker(_ task: Task<Void, Never>) {
        workerLock.lock()
        workerTasks.append(task)
        workerLock.unlock()
    }

    private func resetWorkerTasks() {
        workerLock.lock()
        workerTasks.removeAll()
        workerLock.unlock()
    }

    private func takeWorkerTasks() -> [Task<Void, Never>] {
        workerLock.lock()
        defer { workerLock.unlock() }
        let tasks = workerTasks
        workerTasks.removeAll()
        return tasks
    }

    /// 等所有已登记 worker 退出（调用方保证此时不会再有新 worker）。
    private func awaitAllWorkers() async {
        let tasks = takeWorkerTasks()
        for task in tasks { _ = await task.value }
    }

    private func throwIfWorkerError() throws {
        if let fatal = takeFatalError() { throw fatal }
        let errs = takeWorkerErrors()
        let changed = takeRemoteChange()
        if let changed { throw changed }
        if let first = errs.first { throw first }
    }

    private func splitOne(_ minSplitSize: Int64) -> ChunkTable.Segment? {
        splitLock.lock()
        defer { splitLock.unlock() }
        guard let candidate = chunks.pickSplittable(minTailBytes: minSplitSize) else { return nil }
        let cursor = candidate.start + candidate.written
        let pos = cursor + (candidate.end - cursor) / 2
        guard pos < candidate.end else { return nil }
        return chunks.split(segmentId: candidate.id, pos: pos)
    }

    static func initialPartCount(totalLength: Int64, maxConnections: Int, minSplitSize: Int64) -> Int {
        let capped = min(maxConnections, TaskParameterLimits.maxConnections)
        guard totalLength > 0, capped > 1 else { return 1 }
        let minTail = max(64 * 1024, minSplitSize)
        let affordable = totalLength / minTail
        guard affordable >= 2 else { return 1 }
        return max(1, min(capped, Int(min(affordable, Int64(Int32.max)))))
    }

    /// 检查保存目录/断点文件是否仍然可用；返回用户可读的中文问题描述（nil 表示正常）。
    private func saveLocationIssue(opts: SegmentDownloadOptions) -> KokonaError? {
        let dir = opts.directory
        var isDir: ObjCBool = false
        if !FileManager.default.fileExists(atPath: dir, isDirectory: &isDir) {
            return .io("保存目录不存在或已被删除：\(dir)。请重新创建该目录后点“继续”恢复下载（断点已保留）")
        }
        if !isDir.boolValue {
            return .io("保存路径不是文件夹：\(dir)。请换一个可写的保存目录后重试")
        }
        // 用实际创建探测文件判断是否可写（比 access 可靠：权限位、只读卷、沙盒限制都能覆盖）
        let probe = dir + "/.kokona-write-check-\(getpid())"
        let pfd = open(probe, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        if pfd < 0 {
            let code = errno
            if code == EEXIST {
                // 极端情况下的探测文件重名：保守视为可写，不删别的文件
            } else if code == ENOSPC || code == EDQUOT {
                return .diskSpace("磁盘空间不足，无法在保存目录写入文件：\(dir)。请清理磁盘空间后点“继续”恢复下载（断点已保留）")
            } else {
                return .io("保存目录不可写（\(String(cString: strerror(code)))）：\(dir)。请恢复权限后点“继续”恢复下载（断点已保留）")
            }
        } else {
            close(pfd)
            unlink(probe)
        }
        if fd >= 0 {
            var st = stat()
            if fstat(fd, &st) == 0 && st.st_nlink == 0 {
                return .io("断点文件已被删除（保存目录可能被移除）：\(dir)。请重新下载该文件")
            }
        }
        return nil
    }

    /// 连接管理员：每 100ms 先补领未完成段，再切分大段开新连接；槽位用 connections 预留，worker 退出才释放。
    private func runMonitor(_ opts: SegmentDownloadOptions, statePath: String, total: Int64,
                            progress: (@Sendable (SegmentProgress) -> Void)?, ct: CancellationToken,
                            spawn: (@Sendable (Int) -> Void)? = nil) async throws {
        var lastWatchdogDone: Int64 = -1
        var lastWatchdogAt = DispatchTime.now().uptimeNanoseconds
        var workers: [Task<Void, Never>] = []
        var lastDirCheck = DispatchTime.now().uptimeNanoseconds
        var dirIssueStreak = 0

        func launch(_ segId: Int) {
            reserveConnection()
            if let spawn {
                spawn(segId)
            } else {
                workers.append(Task { () async -> Void in
                    do { try await runRangeWorker(opts, segId: segId, progress: progress, ct: ct) }
                    catch { failWorker(error, ct: ct) }
                })
            }
        }

        while !ct.isCancellationRequested && !chunks.isComplete && !hasRemoteChanged() {
            speedTick()

            // 目录/断点文件健康检查（每 0.5 秒一次，连续两次异常才中止，避免误伤瞬时状态）
            let nowNanos = DispatchTime.now().uptimeNanoseconds
            if nowNanos &- lastDirCheck >= 500_000_000 {
                lastDirCheck = nowNanos
                if let issue = saveLocationIssue(opts: opts) {
                    dirIssueStreak += 1
                    if dirIssueStreak >= 2 {
                        recordFatal(issue, ct: ct)
                        break
                    }
                } else {
                    dirIssueStreak = 0
                }
            }

            let done = completedLength
            if done != lastWatchdogDone {
                lastWatchdogDone = done
                lastWatchdogAt = DispatchTime.now().uptimeNanoseconds
                resetConnectionFailures()
            } else if isThrottling || isBackoffWaiting {
                // 限速睡眠或瞬时错误退避都可能超过 stallTimeout，属主动等待不算卡死，刷新看门狗时间。
                lastWatchdogAt = DispatchTime.now().uptimeNanoseconds
            } else {
                let snapshot = watchdogState()
                if connections == 0 && !snapshot.complete && !isBackoffWaiting,
                   snapshot.failures >= (opts.maxRetries > 0 ? opts.maxRetries : 12) {
                    markStalled(KokonaError.io("连续 \(snapshot.failures) 次连接失败，已停止（断点已保留）"))
                    log?("[seg] 连续 \(snapshot.failures) 次连接失败，停止重试")
                    ct.cancel()
                    break
                }
                let elapsed = Double(DispatchTime.now().uptimeNanoseconds - lastWatchdogAt) / 1_000_000_000
                if elapsed > (opts.stallTimeout ?? 60) {
                    markStalled(nil)
                    log?("[seg] 超过 \(opts.stallTimeout ?? 60) 秒没有收到任何数据，判定卡死并停止")
                    ct.cancel()
                    break
                }
            }
            if ct.isCancellationRequested { break }

            if rangesSupported {
                let cap = max(1, min(TaskParameterLimits.maxConnections, opts.maxConnections))
                while connections < cap {
                    // 先补领未完成段（起步均分或失败释放的），都领完了再切分
                    if let next = chunks.claimNextUnfinished() {
                        launch(next.id)
                        continue
                    }
                    guard let tail = splitOne(opts.minSplitSize) else { break }
                    chunks.claim(tail.id)
                    launch(tail.id)
                }
            } else if connections == 0 && !chunks.isComplete {
                // 不支持 Range：断流后回收未完成段继续下
                if let orphan = chunks.claimNextUnfinished() {
                    launch(orphan.id)
                }
            }

            report(progress)
            if chunks.isComplete || ct.isCancellationRequested { break }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        for w in workers { _ = await w.value }
        if hasRemoteChanged() { return }
        if isStalled { throw stallError() ?? KokonaError.stalled("超过 \(opts.stallTimeout ?? 60) 秒没有收到任何数据，已停止（断点已保留）") }
        if ct.isCancellationRequested { throw KokonaError.cancelled }
    }

    private func runPlainWorker(_ opts: SegmentDownloadOptions, segId: Int,
                                progress: (@Sendable (SegmentProgress) -> Void)?, ct: CancellationToken) async throws {
        defer { releaseConnection() }
        while true {
            guard let seg = chunks.segment(segId) else { return }
            let start = seg.start + seg.written
            var req = buildRequest(opts, currentUrl, range: nil, useRange: false)
            req.httpMethod = "GET"
            let session = try await openStream(req, timeoutSeconds: 60, ct: ct)
            let cancelObs = ct.addCancelObserver { session.cancel() }
            if session.statusCode != 200 {
                let status = session.statusCode
                let retryAfter = session.headers["retry-after"]
                ct.removeCancelObserver(cancelObs)
                session.finish()
                if SegmentHttpDownloader.isTransientStatus(status) {
                    // 临时错误保持本段占用，整轮共用退避闸门；不再重复注册取消回调
                    let outcome = await waitTransientBackoff(status, retryAfter: retryAfter, opts: opts, ct: ct)
                    switch outcome {
                    case .retry: continue
                    case .giveUp(let rounds): abortTransient(status, rounds: rounds, ct: ct); chunks.release(segId); return
                    case .cancelled: chunks.release(segId); throw KokonaError.cancelled
                    }
                }
                countIfIncomplete(segId)
                chunks.release(segId)
                return
            }
            if let compressed = SegmentHttpDownloader.compressedResponseError(session.headers) {
                ct.removeCancelObserver(cancelObs)
                session.cancel()
                session.finish()
                chunks.release(segId)
                recordFatal(compressed, ct: ct)
                return
            }
            // 已知长度的普通 GET 也会重新发起请求，不能按探测时的旧分段边界截取新正文。
            guard HttpProbe.contentLength(session.headers) == chunks.totalLengthValue,
                  matchesPinnedVersion(session.headers) else {
                ct.removeCancelObserver(cancelObs)
                session.finish()
                chunks.release(segId)
                markRemoteChanged("普通下载响应的长度或版本与探测结果不符", ct: ct)
                return
            }
            defer { ct.removeCancelObserver(cancelObs); session.finish() }
            let leftover = try await skipPrefix(session.stream, start, ct: ct)
            try await pump(session: session, segId: segId, initialData: leftover, progress: progress, ct: ct)
            chunks.release(segId)
            return
        }
    }

    /// 每段连接：从已写位置发 Range（带固定版本的 If-Range），只认 206，否则换地址；
    /// 200 仅在版本与总长一致时允许跳过前缀退回单连接，版本不符交给上层重启，绝不拼接。
    private func runRangeWorker(_ opts: SegmentDownloadOptions, segId: Int,
                                progress: (@Sendable (SegmentProgress) -> Void)?, ct: CancellationToken) async throws {
        defer { releaseConnection() }
        let count = max(1, urls.count)
        for i in 0..<count {
            let url = urls.isEmpty ? opts.url : urls[i]
            let lastTry = i + 1 >= count
            let isPinnedURL = url.lowercased() == currentUrl.lowercased()
            do {
                guard let seg = chunks.segment(segId) else { return }
                let start = seg.start + seg.written
                let endExclusive = seg.end
                if start >= endExclusive { return }
                var req = buildRequest(opts, url, range: (start, endExclusive - 1), useRange: true)
                req.httpMethod = "GET"
                let session = try await openStream(req, timeoutSeconds: 60, ct: ct)
                let cancelObs = ct.addCancelObserver { session.cancel() }
                defer { ct.removeCancelObserver(cancelObs); session.finish() }
                if session.statusCode == 206 {
                    let compressed = SegmentHttpDownloader.compressedResponseError(session.headers)
                    let headersValid = SegmentHttpDownloader.isValidPartialHeaders(session.headers, start: start,
                                                                                endExclusive: endExclusive,
                                                                                total: chunks.totalLengthValue)
                    let versionMatches = matchesPinnedVersion(session.headers)
                    if headersValid && versionMatches {
                        try await pump(session: session, segId: segId, progress: progress, ct: ct)
                        chunks.release(segId)
                        return
                    }
                    if headersValid && !versionMatches && isPinnedURL {
                        // 同一地址 206 的版本标识变了：远端文件被替换。
                        log?("[seg] \(LogSanitizer.redactURL(url)) 返回 206 但版本标识与固定版本不一致，按远端变化处理")
                        chunks.release(segId)
                        markRemoteChanged("206 响应版本标识与固定版本不一致", ct: ct)
                        return
                    }
                    if let compressed {
                        // 当前固定地址（正在用的主地址）返回压缩内容：立即报明确错误，绝不写入
                        if isPinnedURL {
                            session.cancel()
                            chunks.release(segId)
                            recordFatal(compressed, ct: ct)
                            return
                        }
                        // 其它镜像返回压缩只是坏镜像：还有别的地址就换下一个，不误杀本来正常的下载
                        log?("[seg] 镜像 \(LogSanitizer.redactURL(url)) 返回 206 带压缩编码，换下一个地址")
                        if !lastTry { continue }
                        countIfIncomplete(segId)
                        chunks.release(segId)
                        return
                    }
                    log?("[seg] \(LogSanitizer.redactURL(url)) 返回 206 但 Content-Range/Content-Length/Content-Encoding 或版本标识与请求不符")
                    if !lastTry { continue }
                    countIfIncomplete(segId)
                    chunks.release(segId)
                    return
                }
                if !lastTry {
                    log?("[seg] \(LogSanitizer.redactURL(url)) 返回 \(session.statusCode) 而非 206，换下一个地址")
                    continue
                }
                if SegmentHttpDownloader.isTransientStatus(session.statusCode) {
                    // 最后一站遇到 5xx/429 等临时错误：整轮共用退避闸门，不消耗普通失败计数
                    session.cancel()
                    let status = session.statusCode
                    let retryAfter = session.headers["retry-after"]
                    chunks.release(segId)
                    let outcome = await waitTransientBackoff(status, retryAfter: retryAfter, opts: opts, ct: ct)
                    switch outcome {
                    case .retry:
                        // 本段已释放：离开后由监视器重新补领（退避闸门到点才会真正再发请求）
                        return
                    case .giveUp(let rounds): abortTransient(status, rounds: rounds, ct: ct); return
                    case .cancelled: throw KokonaError.cancelled
                    }
                }
                if session.statusCode == 200 {
                    if let compressed = SegmentHttpDownloader.compressedResponseError(session.headers) {
                        if isPinnedURL {
                            session.cancel()
                            chunks.release(segId)
                            recordFatal(compressed, ct: ct)
                            return
                        }
                        log?("[seg] 镜像 \(LogSanitizer.redactURL(url)) 返回 200 带压缩编码，换下一个地址")
                        if !lastTry { continue }
                        countIfIncomplete(segId)
                        chunks.release(segId)
                        return
                    }
                    if fullResponseCanReusePrefix(session.headers, total: chunks.totalLengthValue) {
                        // 服务器忽略 Range 但仍是同一版本：跳过已写前缀，回退为单连接。
                        rangesSupported = false
                        let leftover = try await skipPrefix(session.stream, start, ct: ct)
                        try await pump(session: session, segId: segId, initialData: leftover, progress: progress, ct: ct)
                        chunks.release(segId)
                        return
                    }
                    if isPinnedURL {
                        // Range 请求收到 200 且版本/总长不符：绝不能按旧偏移拼接，交给上层丢弃断点重下。
                        log?("[seg] \(LogSanitizer.redactURL(url)) 对 Range 请求返回 200 且版本或总长与固定版本不一致，按远端变化处理")
                        chunks.release(segId)
                        markRemoteChanged("Range 请求收到 200 且响应版本或总长与固定版本不一致", ct: ct)
                        return
                    }
                }
                countIfIncomplete(segId)
                chunks.release(segId)
                return
            } catch KokonaError.cancelled {
                throw KokonaError.cancelled
            } catch let fatal as SegmentFatalError {
                recordFatal(fatal.underlying, ct: ct)
                chunks.release(segId)
                return
            } catch {
                if lastTry {
                    countIfIncomplete(segId)
                    chunks.release(segId)
                    return
                }
                log?("[seg] \(LogSanitizer.redactURL(url)) 连接失败，换下一个地址：\(error.localizedDescription)")
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
        }
    }

    private func countIfIncomplete(_ segId: Int) {
        if let seg = chunks.segment(segId), !seg.isComplete {
            recordConnectionFailure()
        }
    }

    /// 把数据完整写到指定偏移，处理短写与 EINTR；失败立即抛错。
    private func writeAll(_ data: Data, at offset: Int64) throws {
        guard fd >= 0 else { throw SegmentFatalError(underlying: KokonaError.io("断点文件未打开")) }
        guard !data.isEmpty else { return }
        if let hook = writeErrorHook {
            let code = hook()
            if code != 0 {
                throw SegmentFatalError(underlying: LocalIOErrorText.describe(code, action: "写入下载文件"))
            }
        }
        do {
            try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
                var written = 0
                while written < data.count {
                    let n = pwrite(fd, base.advanced(by: written), data.count - written, off_t(offset) + off_t(written))
                    if n < 0 {
                        if errno == EINTR { continue }
                        throw SegmentFatalError(underlying: LocalIOErrorText.describe(errno, action: "写入下载文件"))
                    }
                    if n == 0 {
                        throw SegmentFatalError(underlying: KokonaError.io("写入失败：磁盘写入返回 0"))
                    }
                    written += n
                }
            }
        } catch let fatal as SegmentFatalError {
            throw fatal
        }
    }

    private static func posixError() -> String {
        String(cString: strerror(errno))
    }

    /// 消费正文流。中途断流不抛错，直接返回让调用方释放本段、由监视器补领续传；
    /// initialData 是 skipPrefix 跨边界剩下的正文残片，必须先写盘以免数据错位。
    private func pump(session: StreamingSession, segId: Int, initialData: Data? = nil,
                      progress: (@Sendable (SegmentProgress) -> Void)?, ct: CancellationToken) async throws {
        var lastReport = DispatchTime.now().uptimeNanoseconds
        func consume(_ chunk: Data) async throws -> Bool {
            if ct.isCancellationRequested { throw KokonaError.cancelled }
            if isStalled { throw KokonaError.cancelled }
            guard let seg = chunks.segment(segId) else { return true }
            let pos = seg.start + seg.written
            let room = seg.end - pos
            if room <= 0 { return true }
            let take = min(Int64(chunk.count), room)
            if take <= 0 { return false }
            let slice = Data(chunk.prefix(Int(take)))
            try writeAll(slice, at: pos)
            chunks.advance(segId, by: take)
            addCompletedLength(take)
            beginThrottle()
            await limiter.throttle(slice.count, ct: ct)
            endThrottle()
            let now = DispatchTime.now().uptimeNanoseconds
            if now - lastReport >= 250_000_000 {
                lastReport = now
                report(progress)
            }
            return false
        }
        if let initialData, !initialData.isEmpty {
            if try await consume(initialData) { return }
        }
        for await chunk in session.stream {
            if try await consume(chunk) { break }
        }
        if ct.isCancellationRequested || isStalled { throw KokonaError.cancelled }
        if let err = session.completionError {
            log?("[seg] 段 \(segId) 连接中途断开，释放段落等待 Range 续传: \(err.localizedDescription)")
        }
    }

    private func skipPrefix(_ stream: AsyncStream<Data>, _ n: Int64, ct: CancellationToken) async throws -> Data? {
        if n <= 0 { return nil }
        var left = n
        for await chunk in stream {
            if ct.isCancellationRequested { throw KokonaError.cancelled }
            let count = Int64(chunk.count)
            if left > count {
                left -= count
                continue
            }
            let skip = Int(left)
            left = 0
            if skip < chunk.count {
                return Data(chunk.dropFirst(skip))
            }
            return nil
        }
        if left > 0 { throw KokonaError.io("响应体短于分段起点，无法对齐") }
        return nil
    }

    // MARK: - 请求构造

    private func buildRequest(_ opts: SegmentDownloadOptions, _ url: String, range: (Int64, Int64)?, useRange: Bool) -> URLRequest {
        guard let uri = URL(string: url) else { return URLRequest(url: URL(string: "about:blank")!) }
        var req = URLRequest(url: uri)
        if let headers = opts.headers {
            for raw in headers {
                let trimmed = raw.trimmingCharacters(in: .whitespaces)
                guard !trimmed.isEmpty else { continue }
                guard let colon = trimmed.firstIndex(of: ":") else { continue }
                let name = trimmed[..<colon].trimmingCharacters(in: .whitespaces)
                let value = trimmed[trimmed.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                guard !name.isEmpty, !value.isEmpty else { continue }
                let lower = name.lowercased()
                if dropUserAgent && lower == "user-agent" { continue }
                if lower == "range" || lower == "host" || lower == "content-length"
                    || lower == "accept-encoding" || lower == "connection" { continue }
                req.setValue(value, forHTTPHeaderField: name)
            }
        }
        if req.value(forHTTPHeaderField: "User-Agent") == nil {
            req.setValue(opts.userAgent, forHTTPHeaderField: "User-Agent")
        }
        if req.value(forHTTPHeaderField: "Accept") == nil {
            req.setValue("*/*", forHTTPHeaderField: "Accept")
        }
        req.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if let referer = opts.referer, !referer.isEmpty, req.value(forHTTPHeaderField: "Referer") == nil {
            req.setValue(referer, forHTTPHeaderField: "Referer")
        }
        if let cookies = opts.cookies, !cookies.isEmpty, req.value(forHTTPHeaderField: "Cookie") == nil {
            req.setValue(cookies, forHTTPHeaderField: "Cookie")
        }
        if useRange, let (from, to) = range {
            req.setValue("bytes=\(from)-\(to)", forHTTPHeaderField: "Range")
            let pinned = validators()
            if let ifRange = SegmentHttpDownloader.ifRangeValue(etag: pinned.etag, lastModified: pinned.lastModified) {
                req.setValue(ifRange, forHTTPHeaderField: "If-Range")
            }
        }
        return req
    }

    // MARK: - 状态与持久化

    private func resetSpeedBaseline(_ value: Int64) {
        progressLock.withLock { meter.reset(total: value, now: DispatchTime.now().uptimeNanoseconds) }
    }

    private func speedTick() {
        progressLock.lock(); defer { progressLock.unlock() }
        meter.record(now: DispatchTime.now().uptimeNanoseconds)
    }

    private var speedValue: Int64 {
        progressLock.lock(); defer { progressLock.unlock() }
        return meter.speed(now: DispatchTime.now().uptimeNanoseconds)
    }

    private func report(_ progress: (@Sendable (SegmentProgress) -> Void)?) {
        let p = SegmentProgress(totalLength: totalLengthValue, completedLength: completedLength,
                            connections: connections, speed: speedValue,
                            state: isReallyComplete ? .completed : .active,
                            segments: chunks.snapshot().count, filePath: filePath)
        progress?(p)
    }

    private var totalLengthValue: Int64 {
        runtimeLock.lock()
        let unknown = _unknownLength
        let eof = _reachedEof
        runtimeLock.unlock()
        if unknown { return eof ? completedLength : 0 }
        return chunks.totalLengthValue
    }

    private var isReallyComplete: Bool {
        runtimeLock.lock()
        let unknown = _unknownLength
        let eof = _reachedEof
        runtimeLock.unlock()
        return unknown ? eof : chunks.isComplete
    }

    /// 在 I/O 队列上原子写状态文件。只记录已落盘的数据：先 fsync 数据，再写状态并 fsync 文件和父目录。
    private func writeStateFileNow() {
        guard !finished, let statePath else { return }
        guard fd >= 0 || dataSyncedAndClosed else {
            log?("[seg] 断点文件句柄不可用，跳过状态文件写入")
            return
        }
        // 先取快照再 fsync 数据：反过来做，并发 worker 可能在两步之间推进，状态就会记下没落盘的区间。
        let snapshot = chunks.snapshot()
        if fd >= 0 && syncFD(fd) != 0 {
            log?("[seg] 断点数据落盘失败，跳过状态文件写入: \(SegmentHttpDownloader.posixError())")
            return
        }
        let needDigest = runtimeLock.withLock { _headDigest == nil }
        if needDigest, fd >= 0, prefixCovered(snapshot, bytes: HeadDigest.prefixBytes),
           let digest = computeHeadDigest(length: HeadDigest.prefixBytes) {
            runtimeLock.withLock { _headDigest = digest; _headDigestLength = HeadDigest.prefixBytes }
        }
        var st = SegmentStateFile()
        // 断点状态文件只记脱敏后的地址，账号密码不落盘；续传匹配时忽略凭据
        st.url = URLUserInfo.strippingCredentials(currentUrl)
        st.filePath = filePath ?? ""
        st.totalLength = chunks.totalLengthValue
        st.rangesSupported = rangesSupported
        let pinned = validators()
        st.etag = pinned.etag
        st.lastModified = pinned.lastModified
        st.segments = snapshot
        let cachedDigest = runtimeLock.withLock { (_headDigest, _headDigestLength) }
        if let d = cachedDigest.0, cachedDigest.1 > 0 {
            st.headDigest = d
            st.headDigestLength = cachedDigest.1
        }
        do {
            let data = try JSONEncoder().encode(st)
            try data.write(to: URL(fileURLWithPath: statePath), options: .atomic)
        } catch {
            log?("[seg] 写入状态文件失败: \(error.localizedDescription)")
            return
        }
        syncStateFile(at: statePath)
    }

    /// 分段是否已连续覆盖 [0, bytes)。
    private func prefixCovered(_ snapshot: [ChunkTable.Segment], bytes: Int64) -> Bool {
        guard chunks.totalLengthValue >= bytes, bytes > 0 else { return false }
        var covered: Int64 = 0
        for s in snapshot where s.start == covered {
            let end = s.start + min(s.written, max(0, s.end - s.start))
            covered = max(covered, end)
            if covered >= bytes { return true }
        }
        return covered >= bytes
    }

    /// 从断点文件读取开头 length 字节计算 SHA-256（调用方须保证数据已 fsync）。
    private func computeHeadDigest(length: Int64) -> String? {
        guard fd >= 0, length > 0, length <= 1024 * 1024 else { return nil }
        var buf = [UInt8](repeating: 0, count: Int(length))
        var readTotal = 0
        let want = Int(length)
        while readTotal < want {
            let n = pread(fd, &buf[readTotal], want - readTotal, off_t(readTotal))
            if n < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if n == 0 { break }
            readTotal += n
        }
        guard readTotal == want else { return nil }
        return HeadDigest.hex(Data(buf))
    }

    private func refreshHeadDigestAfterRewrite() {
        runtimeLock.withLock { _headDigest = nil; _headDigestLength = 0 }
    }

    private func syncFD(_ handle: Int32) -> Int32 {
        if let hook = fsyncHook { return hook(handle) }
        return fsync(handle)
    }

    /// 同步状态文件与父目录，确保 rename 后的内容和目录项落盘；失败只记日志。
    private func syncStateFile(at path: String) {
        let fileFD = open(path, O_RDONLY)
        if fileFD >= 0 {
            if syncFD(fileFD) != 0 {
                log?("[seg] 状态文件落盘失败: \(SegmentHttpDownloader.posixError())")
            }
            _ = close(fileFD)
        } else {
            log?("[seg] 无法打开状态文件以落盘: \(SegmentHttpDownloader.posixError())")
        }
        let dir = (path as NSString).deletingLastPathComponent
        let dirFD = open(dir.isEmpty ? "." : dir, O_RDONLY)
        if dirFD >= 0 {
            _ = fsync(dirFD)
            _ = close(dirFD)
        }
    }

    private func saveState() async {
        guard !finished, statePath != nil else { return }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            ioQueue.async {
                self.writeStateFileNow()
                cont.resume()
            }
        }
    }

    func writeStateCheckpointForTesting() {
        ioQueue.sync { self.writeStateFileNow() }
    }

    /// 排空 I/O 队列：确保已排队的写盘先完成，免得删掉的断点文件又被写回。
    private func drainIOQueue() async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            ioQueue.async { cont.resume() }
        }
    }

    /// 读取并校验续传状态；任何越界、空洞或版本不兼容都返回 nil，当作全新下载。
    public static func tryLoadState(_ path: String) -> SegmentStateFile? {
        do {
            guard FileManager.default.fileExists(atPath: path) else { return nil }
            let data = try Data(contentsOf: URL(fileURLWithPath: path))
            var st = try JSONDecoder().decode(SegmentStateFile.self, from: data)
            guard st.totalLength > 0, !st.segments.isEmpty else { return nil }
            guard ChunkTable.validateSegments(st.segments, totalLength: st.totalLength) else { return nil }
            st.url = URLUserInfo.strippingCredentials(st.url)
            return st
        } catch { return nil }
    }

    /// 旧版本可能把带账号密码的地址写进了状态文件：读到就原地脱敏重写，其余字段原样保留；损坏/非法文件不动。
    public static func scrubCredentialsInStateFile(_ path: String) {
        guard FileManager.default.fileExists(atPath: path) else { return }
        do {
            let data = try Data(contentsOf: URL(fileURLWithPath: path))
            var st = try JSONDecoder().decode(SegmentStateFile.self, from: data)
            guard URLUserInfo.hasCredentials(st.url) else { return }
            guard st.totalLength > 0, !st.segments.isEmpty,
                  ChunkTable.validateSegments(st.segments, totalLength: st.totalLength) else { return }
            st.url = URLUserInfo.strippingCredentials(st.url)
            let out = try JSONEncoder().encode(st)
            try out.write(to: URL(fileURLWithPath: path), options: .atomic)
        } catch { /* 文件损坏或不完整就保持原样 */ }
    }

    private func stopPeriodicFlush() {
        flushTimer?.cancel()
        flushTimer = nil
        stateTimer?.cancel()
        stateTimer = nil
    }

    // MARK: - 收尾改名与防覆盖

    /// 把断点文件原子地落到目标路径并返回最终路径；目标已存在就换名（name (1).ext），其他错误抛给上层保留断点。
    private func claimTargetPath(part: String, desired: String, overwrite: Bool) throws -> String {
        if overwrite {
            try SegmentHttpDownloader.moveFileAtomic(part, desired, overwrite: true)
            return desired
        }
        for i in 0..<1000 {
            let candidate = i == 0 ? desired : SegmentHttpDownloader.namedCandidate(desired, i)
            do {
                try SegmentHttpDownloader.moveFileAtomic(part, candidate, overwrite: false)
                if i > 0 { log?("[seg] 目标文件已存在，自动重命名: \((desired as NSString).lastPathComponent) → \((candidate as NSString).lastPathComponent)") }
                return candidate
            } catch is SegmentTargetExistsError {
                continue
            } catch {
                log?("[seg] 改名失败: \(error.localizedDescription)")
                throw error
            }
        }
        throw KokonaError.io("目标目录中存在过多同名文件，无法保存 \((desired as NSString).lastPathComponent)")
    }

    private static func namedCandidate(_ path: String, _ i: Int) -> String {
        let dir = (path as NSString).deletingLastPathComponent
        let stem = (path as NSString).deletingPathExtension
        let ext = (path as NSString).pathExtension
        let suffix = i < 0 ? timestamp() : String(i)
        let name = (stem as NSString).lastPathComponent
        return dir + "/" + "\(name) (\(suffix))" + (ext.isEmpty ? "" : "." + ext)
    }

    private static func timestamp() -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMddHHmmssSSS"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f.string(from: Date())
    }

    /// 同卷用 rename 原子占位（目标存在返回 EEXIST），跨卷退化为复制后删除；所有返回值都要检查。
    public static func moveFileAtomic(_ src: String, _ dst: String, overwrite: Bool) throws {
        if overwrite {
            let rc = renameatx_np(AT_FDCWD, src, AT_FDCWD, dst, 0)
            if rc == 0 { return }
            let err = errno
            if err == EXDEV || err == ENOTSUP || err == EOPNOTSUPP {
                try SegmentHttpDownloader.moveByCopy(src, dst, overwrite: true)
                return
            }
            throw LocalIOErrorText.renameError(err, dst: dst)
        }
        let rc = renameatx_np(AT_FDCWD, src, AT_FDCWD, dst, UInt32(RENAME_EXCL))
        if rc == 0 { return }
        let err = errno
        if err == EEXIST { throw SegmentTargetExistsError() }
        if err == EXDEV || err == ENOTSUP || err == EOPNOTSUPP {
            try SegmentHttpDownloader.moveByCopy(src, dst, overwrite: false)
            return
        }
        throw LocalIOErrorText.renameError(err, dst: dst)
    }

    public static func moveFile(_ src: String, _ dst: String, overwrite: Bool) throws {
        try SegmentHttpDownloader.moveFileAtomic(src, dst, overwrite: overwrite)
    }

    /// 跨卷复制：先复制到目标目录的临时文件再原子占位/替换；失败只清临时文件，不动已存在的目标。
    public static func moveByCopy(_ src: String, _ dst: String, overwrite: Bool) throws {
        let fm = FileManager.default
        let dir = (dst as NSString).deletingLastPathComponent
        if !dir.isEmpty { try fm.createDirectory(atPath: dir, withIntermediateDirectories: true) }
        if !overwrite && fm.fileExists(atPath: dst) {
            throw SegmentTargetExistsError()
        }
        let tmp = (dir.isEmpty ? "." : dir) + "/.kokona-move-\(UUID().uuidString).tmp"
        defer { try? fm.removeItem(atPath: tmp) }
        do {
            try fm.copyItem(atPath: src, toPath: tmp)
        } catch {
            if !overwrite, (error as NSError).domain == NSCocoaErrorDomain,
               (error as NSError).code == NSFileWriteFileExistsError {
                throw SegmentTargetExistsError()
            }
            throw LocalIOErrorText.describeCocoa(error, action: "写入目标文件")
        }
        let flags: UInt32 = overwrite ? 0 : UInt32(RENAME_EXCL)
        let rc = renameatx_np(AT_FDCWD, tmp, AT_FDCWD, dst, flags)
        if rc != 0 {
            let err = errno
            if !overwrite && err == EEXIST { throw SegmentTargetExistsError() }
            throw LocalIOErrorText.renameError(err, dst: dst)
        }
        // 目标落盘后再删源文件；删失败不影响已完成的下载。
        try? fm.removeItem(atPath: src)
    }

    // MARK: - 文件辅助

    private func preparePartFile(total: Int64, sparse: Bool) throws {
        guard total > 0 else { return }
        if sparse {
            if ftruncate(fd, total) != 0 {
                throw KokonaError.io("预分配断点文件失败: \(SegmentHttpDownloader.posixError())")
            }
        }
    }

    /// 续传前用文件实际大小与已分配块修正分段进度；必须在任何 ftruncate 预分配之前调用，否则空洞会被掩盖。
    private func reconcileResumeSegments() {
        guard fd >= 0 else { return }
        var st = stat()
        var physicalSize: Int64 = 0
        var allocatedBytes: Int64 = 0
        if fstat(fd, &st) == 0 {
            physicalSize = Int64(st.st_size)
            allocatedBytes = Int64(st.st_blocks) * 512
        } else {
            log?("[seg] 无法读取断点文件状态，回退全部已写进度: \(SegmentHttpDownloader.posixError())")
        }
        let original = chunks.snapshot()
        let claimedBefore = original.reduce(Int64(0)) { $0 + $1.written }
        var corrected: [ChunkTable.Segment] = []
        corrected.reserveCapacity(original.count)
        var claimedAfterSize: Int64 = 0
        var sizeClamped = false
        for var seg in original {
            if seg.written > 0 {
                let usable = max(0, physicalSize - seg.start)
                if seg.written > usable {
                    seg.written = usable
                    sizeClamped = true
                }
            }
            claimedAfterSize += seg.written
            corrected.append(seg)
        }
        // 稀疏文件逻辑大小等于总长，但已分配块不够说明有空洞（崩溃/截断/掉电），保守回退全部进度重下。
        let blocksDeficient = claimedAfterSize > 0 && allocatedBytes < claimedAfterSize
        guard sizeClamped || blocksDeficient else { return }
        if blocksDeficient {
            for i in corrected.indices { corrected[i].written = 0 }
        }
        chunks.restore(totalLength: chunks.totalLengthValue, segments: corrected)
        log?("[seg] 断点文件不完整（逻辑大小 \(physicalSize)，已分配 \(allocatedBytes)，状态声称写入 \(claimedBefore)），已回退分段重新下载")
    }

    private func tryHideDirectory(_ dir: String) {
        // 点前缀目录本身就是隐藏的，无需设置属性
    }

    public static func tryRemoveEmptyDirectory(_ dir: String) {
        if let entries = try? FileManager.default.contentsOfDirectory(atPath: dir), entries.isEmpty {
            try? FileManager.default.removeItem(atPath: dir)
        }
    }

    private func tryDelete(_ path: String) {
        try? FileManager.default.removeItem(atPath: path)
    }

    private func ensureFreeSpace(_ dir: String, needed: Int64) throws {
        guard needed > 0 else { return }
        guard let free = SegmentHttpDownloader.freeBytes(dir) else { return }
        if free < needed {
            throw KokonaError.diskSpace("磁盘空间不足：需要 \(SegmentHttpDownloader.sizeText(needed))，目标盘只剩 \(SegmentHttpDownloader.sizeText(free))")
        }
    }

    public static func ensureFreeSpace(dir: String, needed: Int64, probe: ((String) -> Int64?)? = nil) -> String? {
        guard needed > 0 else { return nil }
        let free: Int64?
        if let probe {
            do { free = probe(dir) } catch { return nil }
        } else {
            free = freeBytes(dir)
        }
        guard let f = free, f < needed else { return nil }
        return "磁盘空间不足：需要 \(sizeText(needed))，目标盘只剩 \(sizeText(f))"
    }

    public static func freeBytes(_ dir: String) -> Int64? {
        var st = statfs()
        guard statfs(dir, &st) == 0 else { return nil }
        return Int64(st.f_bavail) * Int64(st.f_bsize)
    }

    private static func sizeText(_ bytes: Int64) -> String {
        if bytes >= 1 << 30 { return String(format: "%.2f GB", Double(bytes) / Double(1 << 30)) }
        return String(format: "%.1f MB", Double(bytes) / Double(1 << 20))
    }

    public static func sameVolume(_ a: String, _ b: String) -> Bool {
        let va = volumeIdentity(a), vb = volumeIdentity(b)
        guard let va, let vb else { return false }
        return va == vb
    }

    private static func volumeIdentity(_ path: String) -> (Int32, Int32)? {
        var cur = path
        while true {
            var st = statfs()
            if statfs(cur, &st) == 0 {
                return (st.f_fsid.val.0, st.f_fsid.val.1)
            }
            let parent = (cur as NSString).deletingLastPathComponent
            if parent.isEmpty || parent == cur { return nil }
            cur = parent
        }
    }

    public static let relocatedPartsDirName = ".kokona-parts"

    public static func resolvePartsDirectory(_ preferred: String?, _ targetDir: String) -> String {
        guard let preferred, !preferred.trimmingCharacters(in: .whitespaces).isEmpty else { return targetDir }
        do {
            return sameVolume(preferred, targetDir) ? preferred : targetDir + "/" + relocatedPartsDirName
        } catch { return preferred }
    }

    public static func longSafe(_ path: String) -> String { path }

    // MARK: - 文件名

    public static func sanitize(_ name: String) -> String {
        ContentDispositionParser.sanitizeExplicit(name) ?? "download"
    }

    public static func guessName(_ url: String) -> String {
        FileNameResolver.guessName(url)
    }

    /// 落盘名优先级：显式 fileName > 响应 Content-Disposition > URL 里的真实名字 > 可信建议名 > "download"。
    private func pickName(_ opts: SegmentDownloadOptions, _ url: String, _ resp: ProbeResult) -> String {
        let explicit = opts.fileNameIsExplicit ? opts.fileName : nil
        let suggested = opts.fileNameIsExplicit ? nil : opts.fileName
        var intermediateURLs: [String] = []
        for r in resp.redirects {
            if !r.url.isEmpty { intermediateURLs.append(r.url) }
            if let loc = r.location, !loc.isEmpty { intermediateURLs.append(loc) }
        }
        return FileNameResolver.pick(
            explicit: explicit,
            suggested: suggested,
            url: url,
            finalURL: resp.finalURL.isEmpty ? nil : resp.finalURL,
            contentDisposition: resp.contentDisposition,
            redirectContentDispositions: resp.redirects.compactMap { $0.contentDisposition },
            intermediateURLs: intermediateURLs,
            contentLocation: resp.headers["content-location"]
        )
    }

    // MARK: - 地址列表与镜像

    private func buildUrlList(_ opts: SegmentDownloadOptions) -> [String] {
        let isFtp = opts.url.lowercased().hasPrefix("ftp://")
        var list: [String] = []
        func add(_ u: String?) {
            guard let u, !u.trimmingCharacters(in: .whitespaces).isEmpty else { return }
            let t = u.trimmingCharacters(in: .whitespaces)
            let lower = t.lowercased()
            let isF = lower.hasPrefix("ftp://")
            let isH = lower.hasPrefix("http://") || lower.hasPrefix("https://")
            if isFtp ? !isF : !isH { return }
            if !list.contains(where: { $0.lowercased() == lower }) { list.append(t) }
        }
        add(opts.url)
        for m in opts.mirrors ?? [] { add(m) }
        return list
    }

    private func hasUserAgentHeader(_ opts: SegmentDownloadOptions) -> Bool {
        opts.headers?.contains { $0.trimmingCharacters(in: .whitespaces).lowercased().hasPrefix("user-agent:") } == true
    }

    private func hasCookieHeader(_ opts: SegmentDownloadOptions) -> Bool {
        opts.headers?.contains { $0.trimmingCharacters(in: .whitespaces).lowercased().hasPrefix("cookie:") } == true
    }

    private func retryDelay(_ result: ProbeResult, retry: Int) -> TimeInterval {
        if let ra = result.headers["retry-after"] {
            if let delta = Double(ra.trimmingCharacters(in: .whitespaces)), delta > 0, delta <= 10 { return delta }
        }
        let ms = min(4000, 500 * (1 << min(retry, 3)))
        return Double(ms) / 1000
    }

    private func sleep(_ ct: CancellationToken, seconds: TimeInterval) async throws {
        let nanos = UInt64(max(0, seconds) * 1_000_000_000)
        let start = DispatchTime.now().uptimeNanoseconds
        while DispatchTime.now().uptimeNanoseconds - start < nanos {
            if ct.isCancellationRequested { throw KokonaError.cancelled }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
    }

    private static func parseContentRange(_ header: String?) -> (start: Int64, end: Int64, total: Int64)? {
        guard let header else { return nil }
        let trimmed = header.trimmingCharacters(in: .whitespaces)
        guard trimmed.lowercased().hasPrefix("bytes ") else { return nil }
        let spec = trimmed.dropFirst(6).trimmingCharacters(in: .whitespaces)
        let halves = spec.split(separator: "/", maxSplits: 1)
        guard halves.count == 2,
              let total = Int64(halves[1].trimmingCharacters(in: .whitespaces)), total > 0 else { return nil }
        let bounds = halves[0].split(separator: "-", maxSplits: 1)
        guard bounds.count == 2,
              let start = Int64(bounds[0]), let end = Int64(bounds[1]),
              start >= 0, end >= start, end < total else { return nil }
        return (start, end, total)
    }

    /// 校验 206 响应头：Content-Range、Content-Length 要与请求一致，Content-Encoding 必须是 identity（或缺省）。
    private static func isValidPartialHeaders(_ headers: [String: String], start: Int64, endExclusive: Int64,
                                              total: Int64) -> Bool {
        guard HttpProbe.isIdentityEncoded(headers) else { return false }
        guard let cr = parseContentRange(headers["content-range"]) else { return false }
        let expectedEnd = endExclusive - 1
        guard expectedEnd >= start, cr.start == start, cr.end == expectedEnd, cr.total == total else { return false }
        let expectedLength = expectedEnd - start + 1
        if let raw = headers["content-length"] {
            guard let length = Int64(raw.trimmingCharacters(in: .whitespaces)), length == expectedLength else { return false }
        }
        return true
    }

    private static func parseContentRangeLength(_ header: String?) -> Int64? {
        guard let header else { return nil }
        guard let slash = header.firstIndex(of: "/") else { return nil }
        let tail = header[header.index(after: slash)...].trimmingCharacters(in: .whitespaces)
        if tail == "*" { return nil }
        return Int64(tail)
    }
}
