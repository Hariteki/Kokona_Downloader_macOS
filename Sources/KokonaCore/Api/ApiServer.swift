import Foundation
import Network

/// API DTO（扩展 ↔ 客户端通信契约），字段名要和客户端 JSON 的 camelCase 一致。
public struct ApiDownloadRequest: Codable, Sendable {
    public var urls: [String] = []
    public var url: String?
    public var filename: String?
    public var dir: String?
    public var connections: Int = 0
    public var speedLimit: Int64 = 0
    public var referer: String?
    public var headers: [String]?

    private enum CodingKeys: String, CodingKey {
        case urls, url, filename, dir, connections, speedLimit, referer, headers
    }

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.urls = try c.decodeIfPresent([String].self, forKey: .urls) ?? []
        self.url = try c.decodeIfPresent(String.self, forKey: .url)
        self.filename = try c.decodeIfPresent(String.self, forKey: .filename)
        self.dir = try c.decodeIfPresent(String.self, forKey: .dir)
        self.connections = try c.decodeIfPresent(Int.self, forKey: .connections) ?? 0
        self.speedLimit = try c.decodeIfPresent(Int64.self, forKey: .speedLimit) ?? 0
        self.referer = try c.decodeIfPresent(String.self, forKey: .referer)
        self.headers = try c.decodeIfPresent([String].self, forKey: .headers)
    }

    public func allUrls() -> [String] {
        var list: [String] = []
        if let u = url, !u.trimmingCharacters(in: .whitespaces).isEmpty {
            list.append(u.trimmingCharacters(in: .whitespaces))
        }
        list.append(contentsOf: urls.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            .map { $0.trimmingCharacters(in: .whitespaces) })
        // 去重时忽略网址里的账号密码：同一地址不同凭据不应被当成多个镜像
        var seen = Set<String>()
        return list.filter { seen.insert(URLUserInfo.strippingCredentials($0)).inserted }
    }
}

public struct ApiTaskDto: Codable, Sendable {
    public var gid: String = ""
    public var taskNumber: Int64 = 0
    public var name: String = ""
    public var state: String = ""
    public var totalLength: Int64 = 0
    public var completedLength: Int64 = 0
    public var progress: Double = 0
    public var downloadSpeed: Int64 = 0
    public var uploadSpeed: Int64 = 0
    public var isBt: Bool = false
    public var isVerifying: Bool = false
    public var verifiedLength: Int64 = 0
    public var etaSeconds: Int64?
    public var filePath: String?
    public var dir: String?
    public var urls: [String] = []
    public var errorMessage: String?

    private enum CodingKeys: String, CodingKey {
        case gid, taskNumber, name, state, totalLength, completedLength, progress,
             downloadSpeed, uploadSpeed, isBt, isVerifying, verifiedLength,
             etaSeconds, filePath, dir, urls, errorMessage
    }

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.gid = try c.decodeIfPresent(String.self, forKey: .gid) ?? ""
        self.taskNumber = try c.decodeIfPresent(Int64.self, forKey: .taskNumber) ?? 0
        self.name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        self.state = try c.decodeIfPresent(String.self, forKey: .state) ?? ""
        self.totalLength = try c.decodeIfPresent(Int64.self, forKey: .totalLength) ?? 0
        self.completedLength = try c.decodeIfPresent(Int64.self, forKey: .completedLength) ?? 0
        self.progress = try c.decodeIfPresent(Double.self, forKey: .progress) ?? 0
        self.downloadSpeed = try c.decodeIfPresent(Int64.self, forKey: .downloadSpeed) ?? 0
        self.uploadSpeed = try c.decodeIfPresent(Int64.self, forKey: .uploadSpeed) ?? 0
        self.isBt = try c.decodeIfPresent(Bool.self, forKey: .isBt) ?? false
        self.isVerifying = try c.decodeIfPresent(Bool.self, forKey: .isVerifying) ?? false
        self.verifiedLength = try c.decodeIfPresent(Int64.self, forKey: .verifiedLength) ?? 0
        self.etaSeconds = try c.decodeIfPresent(Int64.self, forKey: .etaSeconds)
        self.filePath = try c.decodeIfPresent(String.self, forKey: .filePath)
        self.dir = try c.decodeIfPresent(String.self, forKey: .dir)
        self.urls = try c.decodeIfPresent([String].self, forKey: .urls) ?? []
        self.errorMessage = try c.decodeIfPresent(String.self, forKey: .errorMessage)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(gid, forKey: .gid)
        try c.encode(taskNumber, forKey: .taskNumber)
        try c.encode(name, forKey: .name)
        try c.encode(state, forKey: .state)
        try c.encode(totalLength, forKey: .totalLength)
        try c.encode(completedLength, forKey: .completedLength)
        try c.encode(progress, forKey: .progress)
        try c.encode(downloadSpeed, forKey: .downloadSpeed)
        try c.encode(uploadSpeed, forKey: .uploadSpeed)
        try c.encode(isBt, forKey: .isBt)
        try c.encode(isVerifying, forKey: .isVerifying)
        try c.encode(verifiedLength, forKey: .verifiedLength)
        // 空字段不输出，与客户端约定一致
        try c.encodeIfPresent(etaSeconds, forKey: .etaSeconds)
        try c.encodeIfPresent(filePath, forKey: .filePath)
        try c.encodeIfPresent(dir, forKey: .dir)
        try c.encode(urls, forKey: .urls)
        try c.encodeIfPresent(errorMessage, forKey: .errorMessage)
    }

    public static func from(_ t: DownloadTaskInfo) -> ApiTaskDto {
        var dto = ApiTaskDto()
        dto.gid = t.gid
        dto.taskNumber = t.taskNumber
        dto.name = t.name
        dto.state = t.state.rawValue
        dto.totalLength = t.totalLength
        dto.completedLength = t.completedLength
        dto.progress = (t.progress * 100).rounded(toPlaces: 2)
        dto.downloadSpeed = t.downloadSpeed
        dto.uploadSpeed = t.uploadSpeed
        dto.isBt = t.isBt
        dto.isVerifying = t.isVerifying
        dto.verifiedLength = t.verifiedLength
        dto.etaSeconds = t.eta.map { Int64($0) }
        dto.filePath = t.filePath
        dto.dir = t.dir
        // 本地接口返回前再兜底剥离一次账号密码，保证任何来源的任务对象都不会把凭据带出去
        dto.urls = t.urls.map { URLUserInfo.strippingCredentials($0) }
        dto.errorMessage = t.errorMessage
        return dto
    }
}

public struct ApiStatsDto: Codable, Sendable {
    public var downloadSpeed: Int64 = 0
    public var numActive: Int = 0
    public var numWaiting: Int = 0
    public var numStopped: Int = 0
    public var globalSpeedLimit: Int64 = 0

    public init() {}
}

public struct ApiSettingsPatch: Codable, Sendable {
    public var defaultDownloadDir: String?
    public var maxConcurrentDownloads: Int?
    public var defaultConnections: Int?
    public var notificationsEnabled: Bool?
    public var theme: String?
    public var globalSpeedLimit: Int64?
    public var interceptBrowserDownloads: Bool?
    public var minimizeToTrayOnClose: Bool?

    public init() {}
}

/// 本地 HTTP API 服务：只绑定 127.0.0.1，供浏览器扩展和外部调用。除 /api/ping 外都要密钥（X-Kokona-Secret 或 Bearer）。
/// 无 Origin 放行，扩展 scheme 放行，http/https 只放行 loopback；并发闸门 64 槽，饱和返回 503，每个连接只处理一个请求。
public final class ApiServer: @unchecked Sendable {
    public static let defaultMaxConcurrentRequests = 64
    public static let appVersion = "1.0.5"

    static func resolvedVersion(in bundle: Bundle) -> String {
        guard let raw = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String else {
            return appVersion
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? appVersion : trimmed
    }

    static var resolvedAppVersion: String {
        let main = Bundle.main
        guard main.bundleURL.pathExtension == "app" else { return appVersion }
        return resolvedVersion(in: main)
    }

    private static let maxActiveConnections = 128
    /// 连接级 I/O 超时（读头/读体/写响应）；不覆盖 handler 里的用户确认、预解析等耗时操作。
    private static let connectionTimeoutSeconds: UInt64 = 10

    private let engine: DownloadEngine
    private let settings: SettingsStore
    private let log: ((String) -> Void)?
    public private(set) var port: Int
    private let gate: DispatchSemaphore
    private let queue = DispatchQueue(label: "kokona.api.listener")

    private let lock = NSLock()
    private var listener: NWListener?
    private var running = false
    private var activeConnections: [ObjectIdentifier: NWConnection] = [:]
    private var magnetConfirmHandler: ((String) -> Void)?
    private var magnetDownloadHandler: ((NewTaskRequest) -> Void)?
    private var duplicateNoticeHandler: ((String) -> Void)?
    private var pairConfirmHandler: (@Sendable (String) async -> Bool)?
    public let pairing: ExtensionPairingStore
    private let pairLock = NSLock()
    private var pairAttemptTimes: [Date] = []
    private var pairConfirmInFlight = false

    public var onPairConfirmRequested: (@Sendable (String) async -> Bool)? {
        get {
            lock.lock(); defer { lock.unlock() }
            return pairConfirmHandler
        }
        set {
            lock.lock(); pairConfirmHandler = newValue; lock.unlock()
        }
    }

    /// 需要保留目录和限速的确认入口。未订阅时兼容只接收链接的回调。
    public var onMagnetDownloadRequested: ((NewTaskRequest) -> Void)? {
        get {
            lock.lock(); defer { lock.unlock() }
            return magnetDownloadHandler
        }
        set {
            lock.lock(); magnetDownloadHandler = newValue; lock.unlock()
        }
    }

    /// 收到单条磁力（扩展/系统协议转发）：UI 订阅后弹独立确认窗，由用户决定是否下载。
    public var onMagnetConfirmRequested: ((String) -> Void)? {
        get {
            lock.lock(); defer { lock.unlock() }
            return magnetConfirmHandler
        }
        set {
            lock.lock(); magnetConfirmHandler = newValue; lock.unlock()
        }
    }

    /// 扩展送来的链接命中已有任务被跳过：UI 订阅后弹窗提醒。
    public var onDuplicateTaskNoticeRequested: ((String) -> Void)? {
        get {
            lock.lock(); defer { lock.unlock() }
            return duplicateNoticeHandler
        }
        set {
            lock.lock(); duplicateNoticeHandler = newValue; lock.unlock()
        }
    }

    public init(engine: DownloadEngine, settings: SettingsStore, port: Int,
                pairing: ExtensionPairingStore? = nil,
                log: ((String) -> Void)? = nil, maxConcurrentRequests: Int = defaultMaxConcurrentRequests) {
        precondition(maxConcurrentRequests > 0, "maxConcurrentRequests 必须大于 0")
        self.engine = engine
        self.settings = settings
        self.port = port
        self.pairing = pairing ?? ExtensionPairingStore(filePath: nil)
        self.log = log.map { LogSanitizer.wrapPlainSink($0) }
        self.gate = DispatchSemaphore(value: maxConcurrentRequests)
    }

    deinit {
        stop()
    }

    public var isListening: Bool {
        lock.lock(); defer { lock.unlock() }
        return running
    }

    public var version: String { ApiServer.resolvedAppVersion }

    public func start() throws {
        lock.lock()
        if running {
            lock.unlock()
            return
        }
        lock.unlock()

        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(port)) else {
            throw KokonaError.io("API 端口无效: \(port)")
        }
        params.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host("127.0.0.1"), port: nwPort)
        let l: NWListener
        do {
            l = try NWListener(using: params)
        } catch {
            throw KokonaError.io("API 监听启动失败: \(error.localizedDescription)")
        }

        let sem = DispatchSemaphore(value: 0)
        let startup = StartupState()
        l.stateUpdateHandler = { [weak self, weak l] state in
            switch state {
            case .ready:
                guard let self, let l else { return }
                let actualPort = Int(l.port?.rawValue ?? 0)
                self.lock.lock()
                if actualPort > 0 { self.port = actualPort }
                self.listener = l
                self.running = true
                self.lock.unlock()
                startup.finish(error: nil)
                sem.signal()
            case .failed(let err):
                startup.finish(error: "API 监听失败: \(err)")
                sem.signal()
            default:
                break
            }
        }
        l.newConnectionHandler = { [weak self] conn in
            guard let self else { conn.cancel(); return }
            let connection = HttpConnection(conn)
            Task { await self.serve(connection) }
        }
        l.start(queue: queue)
        if sem.wait(timeout: .now() + 5) == .timedOut {
            l.cancel()
            throw KokonaError.io("API 服务启动超时")
        }
        if let err = startup.error {
            l.cancel()
            throw KokonaError.io(err)
        }
        log?("API 服务已启动: http://127.0.0.1:\(port)/")
    }

    public func stop() {
        lock.lock()
        let l = listener
        listener = nil
        running = false
        let conns = Array(activeConnections.values)
        activeConnections.removeAll()
        lock.unlock()
        l?.stateUpdateHandler = nil
        l?.newConnectionHandler = nil
        l?.cancel()
        for c in conns { c.cancel() }
    }

    // MARK: - 连接处理

    private func acquireGate() -> Bool {
        gate.wait(timeout: .now()) == .success
    }

    private func trackConnection(_ conn: NWConnection) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard running else { return false }
        guard activeConnections.count < ApiServer.maxActiveConnections else { return false }
        activeConnections[ObjectIdentifier(conn)] = conn
        return true
    }

    private func untrackConnection(_ conn: NWConnection) {
        lock.lock()
        activeConnections.removeValue(forKey: ObjectIdentifier(conn))
        lock.unlock()
    }

    /// 到点关闭连接的看门狗；I/O 正常结束时会取消任务，不会误杀 handler。
    private func startIODeadline(_ connection: HttpConnection) -> Task<Void, Never> {
        Task {
            do {
                try await Task.sleep(nanoseconds: ApiServer.connectionTimeoutSeconds * 1_000_000_000)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            connection.cancel()
        }
    }

    private func serve(_ connection: HttpConnection) async {
        guard trackConnection(connection.raw) else {
            connection.cancel()
            return
        }
        connection.start()

        // 读阶段看门狗：覆盖 503 发送、读头、读体，进入 handler 前停掉；连接关闭会让挂起的 receive 以错误返回
        let readWatchdog = startIODeadline(connection)
        defer {
            readWatchdog.cancel()
            untrackConnection(connection.raw)
            connection.cancel()
        }

        // 并发闸门要在读头之前拿：只连不发的半截连接也占槽位，饱和立即 503，不排队
        guard acquireGate() else {
            try? await connection.sendFinal(HttpResponse(status: 503, body: nil).serialize())
            return
        }
        defer { gate.signal() }

        let request: HttpRequest
        do {
            guard let (head, initialBody) = try await readHead(connection) else { return }
            guard let parsed = try await readBody(connection, head: head, prefix: initialBody) else { return }
            request = parsed
        } catch {
            return
        }
        // 请求已读完：停掉读看门狗，handler 里的用户确认、预解析不受连接超时约束
        readWatchdog.cancel()

        let response = await handle(request)

        // 写阶段看门狗：只包住写响应，避免客户端不读长期占住槽位
        let writeWatchdog = startIODeadline(connection)
        defer { writeWatchdog.cancel() }
        try? await connection.sendFinal(response.serialize())
    }

    private struct ParsedHead {
        var method: String
        var path: String
        var headers: [String: String]
    }

    private func readHead(_ connection: HttpConnection) async throws -> (ParsedHead, Data)? {
        let delimiter = Data("\r\n\r\n".utf8)
        var buffer = Data()
        while true {
            if let r = buffer.range(of: delimiter) {
                let headData = buffer.subdata(in: buffer.startIndex..<r.lowerBound)
                let rest = buffer.subdata(in: r.upperBound..<buffer.endIndex)
                guard let head = ApiServer.parseHead(headData) else {
                    try? await connection.sendFinal(HttpResponse(status: 400, body: nil).serialize())
                    return nil
                }
                return (head, rest)
            }
            if buffer.count > 64 * 1024 { return nil }
            let (chunk, complete) = try await connection.receive()
            if let chunk, !chunk.isEmpty { buffer.append(chunk) }
            if complete && buffer.range(of: delimiter) == nil { return nil }
        }
    }

    private func readBody(_ connection: HttpConnection, head: ParsedHead, prefix: Data) async throws -> HttpRequest? {
        let lengthText = head.headers["content-length"] ?? "0"
        guard let contentLength = Int(lengthText), contentLength >= 0, contentLength <= 32 * 1024 * 1024 else {
            try? await connection.sendFinal(HttpResponse(status: 400, body: nil).serialize())
            return nil
        }
        if let expect = head.headers["expect"], expect.lowercased().contains("100-continue") {
            try? await connection.sendInterim(Data("HTTP/1.1 100 Continue\r\n\r\n".utf8))
        }
        var body = prefix
        while body.count < contentLength {
            let (chunk, complete) = try await connection.receive()
            if let chunk, !chunk.isEmpty { body.append(chunk) }
            if complete && body.count < contentLength { return nil }
        }
        if body.count > contentLength {
            body = body.subdata(in: body.startIndex..<(body.startIndex + contentLength))
        }
        return HttpRequest(method: head.method, path: head.path, headers: head.headers, body: body)
    }

    private static func parseHead(_ data: Data) -> ParsedHead? {
        let text = String(decoding: data, as: UTF8.self)
        let lines = text.components(separatedBy: "\r\n")
        guard let first = lines.first else { return nil }
        let parts = first.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
        guard parts.count >= 2 else { return nil }
        let method = parts[0].uppercased()
        let target = String(parts[1])
        var headers: [String: String] = [:]
        for line in lines.dropFirst() where !line.isEmpty {
            guard let idx = line.firstIndex(of: ":") else { continue }
            let name = line[..<idx].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: idx)...].trimmingCharacters(in: .whitespaces)
            if let old = headers[name] {
                headers[name] = old + ", " + value
            } else {
                headers[name] = value
            }
        }
        return ParsedHead(method: method, path: normalizePath(target), headers: headers)
    }

    private static func normalizePath(_ target: String) -> String {
        var raw = target
        if raw.hasPrefix("http://") || raw.hasPrefix("https://") {
            if let u = URL(string: raw) {
                raw = u.path
            }
        }
        if let cut = raw.firstIndex(where: { $0 == "?" || $0 == "#" }) {
            raw = String(raw[..<cut])
        }
        if !raw.hasPrefix("/") { raw = "/" + raw }
        while raw.count > 1 && raw.hasSuffix("/") { raw.removeLast() }
        return raw
    }

    // MARK: - 请求处理

    private struct HttpRequest {
        var method: String
        var path: String
        var headers: [String: String]
        var body: Data
    }

    private struct HttpResponse {
        var status: Int
        var body: Data?
        var extraHeaders: [String: String] = [:]

        private var reason: String {
            switch status {
            case 200: return "OK"
            case 204: return "No Content"
            case 400: return "Bad Request"
            case 401: return "Unauthorized"
            case 403: return "Forbidden"
            case 404: return "Not Found"
            case 413: return "Payload Too Large"
            case 500: return "Internal Server Error"
            case 503: return "Service Unavailable"
            default: return "OK"
            }
        }

        func serialize() -> Data {
            var head = "HTTP/1.1 \(status) \(reason)\r\n"
            if let body {
                head += "Content-Type: application/json; charset=utf-8\r\n"
                head += "Content-Length: \(body.count)\r\n"
            } else if status != 204 {
                head += "Content-Length: 0\r\n"
            }
            for (k, v) in extraHeaders {
                head += "\(k): \(v)\r\n"
            }
            head += "Connection: close\r\n\r\n"
            var data = Data(head.utf8)
            if let body { data.append(body) }
            return data
        }
    }

    private func handle(_ request: HttpRequest) async -> HttpResponse {
        let origin = request.headers["origin"]
        if !ApiServer.isTrustedOrigin(origin) {
            log?("API 拒绝不受信任的来源: \(LogSanitizer.redactURL(origin ?? "")) \(request.method) \(request.path)")
            return HttpResponse(status: 403, body: nil)
        }
        let cors = ApiServer.corsHeaders(origin: origin)
        if request.method == "OPTIONS" {
            return HttpResponse(status: 204, body: nil, extraHeaders: cors)
        }
        do {
            return try await route(request, cors: cors)
        } catch {
            log?("API 处理异常: \(ApiServer.errorMessage(error))")
            return jsonResponse(500, ErrorPayload(error: ApiServer.errorMessage(error)), headers: cors)
        }
    }

    private func route(_ request: HttpRequest, cors: [String: String]) async throws -> HttpResponse {
        let path = request.path
        if path == "/api/pair" {
            return await handlePair(request, cors: cors)
        }
        if path == "/api/ping" {
            return jsonResponse(200, PingPayload(app: "KokonaDownloader", version: ApiServer.resolvedAppVersion), headers: cors)
        }
        guard isAuthorized(request) else {
            return jsonResponse(401, ErrorPayload(error: "unauthorized", message: "密钥缺失或错误"), headers: cors)
        }

        switch (request.method, path) {
        case ("GET", "/api/tasks"):
            let tasks = await engine.getAllTasks()
            return jsonResponse(200, tasks.map { ApiTaskDto.from($0) }, headers: cors)
        case ("GET", "/api/stats"):
            let stat = await engine.getGlobalStat()
            var dto = ApiStatsDto()
            dto.downloadSpeed = stat.downloadSpeed
            dto.numActive = stat.numActive
            dto.numWaiting = stat.numWaiting
            dto.numStopped = stat.numStopped
            dto.globalSpeedLimit = settings.currentSettings.globalSpeedLimit
            return jsonResponse(200, dto, headers: cors)
        case ("GET", "/api/settings"):
            let s = settings.currentSettings
            return jsonResponse(200, SettingsPayload(
                defaultDownloadDir: s.defaultDownloadDir,
                maxConcurrentDownloads: s.maxConcurrentDownloads,
                defaultConnections: s.defaultConnections,
                notificationsEnabled: s.notificationsEnabled,
                theme: s.theme.rawValue.capitalized,
                globalSpeedLimit: s.globalSpeedLimit,
                interceptBrowserDownloads: s.interceptBrowserDownloads,
                minimizeToTrayOnClose: s.minimizeToTrayOnClose), headers: cors)
        case ("POST", "/api/download"):
            return try await handleDownload(request, cors: cors)
        case ("POST", "/api/settings"):
            return handleSettingsPatch(request, cors: cors)
        case ("POST", "/api/tasks/clear"):
            let removed = await engine.clearAll()
            return jsonResponse(200, ClearPayload(removed: removed), headers: cors)
        default:
            break
        }

        if request.method == "POST", let match = ApiServer.matchTaskAction(path) {
            return await handleTaskAction(gid: match.gid, action: match.action, cors: cors)
        }
        return jsonResponse(404, ErrorPayload(error: "not_found"), headers: cors)
    }

    private func handleDownload(_ request: HttpRequest, cors: [String: String]) async throws -> HttpResponse {
        if request.body.isEmpty {
            return jsonResponse(400, ErrorPayload(error: "bad_request", message: "请求体为空"), headers: cors)
        }
        let dlReq: ApiDownloadRequest
        do {
            dlReq = try JSONDecoder().decode(ApiDownloadRequest.self, from: request.body)
        } catch {
            return jsonResponse(400, ErrorPayload(error: "bad_request", message: "请求体不是合法 JSON"), headers: cors)
        }
        let urls = dlReq.allUrls()
        if urls.isEmpty {
            return jsonResponse(400, ErrorPayload(error: "bad_request", message: "未提供下载地址"), headers: cors)
        }
        for u in urls {
            if u.lowercased().hasPrefix("magnet:") {
                guard BtHashUtil.fromMagnet(u) != nil else {
                    let safe = LogSanitizer.redactMagnet(u)
                    return jsonResponse(400, ErrorPayload(error: "bad_request", message: "无效的磁力链接：\(safe)"), headers: cors)
                }
                continue
            }
            if !ApiServer.isSupportedURL(u) {
                // 不回显原始输入：畸形地址里的账号密码无法可靠剥离
                return jsonResponse(400, ErrorPayload(error: "bad_request", message: "不支持的下载地址（仅支持 http / https / ftp 链接和磁力链接）"), headers: cors)
            }
        }
        if dlReq.connections < 0 || dlReq.connections > TaskParameterLimits.maxConnections {
            return jsonResponse(400, ErrorPayload(error: "bad_request",
                                                  message: "连接数需为 1–\(TaskParameterLimits.maxConnections)（0 表示使用默认值）"), headers: cors)
        }
        if dlReq.speedLimit < 0 {
            return jsonResponse(400, ErrorPayload(error: "bad_request", message: "限速不能为负数（0 表示不限速）"), headers: cors)
        }

        // 只对未结束的任务（下载中/排队/暂停/做种）查重，历史任务不算重复
        let dups = await engine.findActiveDuplicates(urls)
        if !dups.isEmpty {
            log?("API 跳过重复任务（客户端已存在）: \(LogSanitizer.redactURLList(urls))")
            let names = dups.map { t -> String in
                let label = t.name.isEmpty ? (t.urls.first ?? t.gid) : t.name
                return "• " + label
            }.joined(separator: "\n")
            notifyDuplicateTask(names)
            return jsonResponse(200, DownloadPayload(duplicate: true), headers: cors)
        }

        let dir: String?
        switch ApiServer.validatedDirectory(dlReq.dir) {
        case .defaultDir:
            dir = nil
        case .path(let p):
            dir = p
        case .invalid:
            return jsonResponse(400, ErrorPayload(error: "bad_request",
                                                  message: "下载目录不可用: \(dlReq.dir ?? "")"), headers: cors)
        }
        let limit = dlReq.speedLimit

        let magnets = urls.filter { $0.lowercased().hasPrefix("magnet:") }
        let normal = urls.filter { !$0.lowercased().hasPrefix("magnet:") }
        if !magnets.isEmpty && !settings.currentSettings.btEnabled {
            return jsonResponse(400, ErrorPayload(error: "bt_disabled", message: "BitTorrent 功能已在设置中关闭"), headers: cors)
        }

        // 单条磁力不静默建任务，交给 UI 确认窗口
        if magnets.count == 1 && normal.isEmpty {
            log?("API 收到磁力链接，等待用户在确认窗口确认: \(LogSanitizer.redactMagnet(magnets[0]))")
            if let handler = onMagnetDownloadRequested {
                handler(NewTaskRequest(urls: magnets, directory: dir, speedLimit: max(0, limit)))
            } else {
                onMagnetConfirmRequested?(magnets[0])
            }
            return jsonResponse(200, DownloadPayload(confirm: true), headers: cors)
        }

        var gid = ""
        do {
            for m in magnets {
                let t = try await engine.addTask(NewTaskRequest(urls: [m], directory: dir, speedLimit: limit))
                if gid.isEmpty { gid = t.gid }
            }
            if !normal.isEmpty {
                let trimmedName = dlReq.filename?.trimmingCharacters(in: .whitespaces) ?? ""
                let fileName = trimmedName.isEmpty ? nil : ApiServer.sanitizeFileName(dlReq.filename ?? "")
                let req = NewTaskRequest(urls: normal, directory: dir, fileName: fileName,
                                         connections: dlReq.connections, speedLimit: limit,
                                         referer: dlReq.referer, headers: dlReq.headers)
                let task = try await engine.addTask(req)
                if gid.isEmpty { gid = task.gid }
            }
        } catch let dup as DuplicateTaskError {
            log?("API 跳过重复种子任务: \(LogSanitizer.redactLine(dup.message))")
            return jsonResponse(200, DownloadPayload(duplicate: true, message: dup.message), headers: cors)
        } catch {
            throw error
        }

        log?("API 新建任务: \(gid) <- \(LogSanitizer.redactURLList(urls))")
        return jsonResponse(200, DownloadPayload(gid: gid), headers: cors)
    }

    private func handleTaskAction(gid: String, action: String, cors: [String: String]) async -> HttpResponse {
        do {
            switch action {
            case "pause":
                try await engine.pause(gid)
            case "resume":
                try await engine.resume(gid)
            case "remove":
                _ = try await engine.remove(gid)
            case "redownload":
                let t = try await engine.redownload(gid)
                return jsonResponse(200, RedownloadPayload(gid: t.gid), headers: cors)
            default:
                break
            }
            return jsonResponse(200, OkPayload(), headers: cors)
        } catch {
            return jsonResponse(400, ErrorPayload(error: "task_action_failed", message: ApiServer.errorMessage(error)), headers: cors)
        }
    }

    private func handleSettingsPatch(_ request: HttpRequest, cors: [String: String]) -> HttpResponse {
        if request.body.isEmpty {
            return jsonResponse(400, ErrorPayload(error: "bad_request"), headers: cors)
        }
        let patch: ApiSettingsPatch
        do {
            patch = try JSONDecoder().decode(ApiSettingsPatch.self, from: request.body)
        } catch {
            return jsonResponse(400, ErrorPayload(error: "bad_request"), headers: cors)
        }
        var newDefaultDir: String?
        if let raw = patch.defaultDownloadDir {
            switch ApiServer.validatedDirectory(raw) {
            case .defaultDir:
                return jsonResponse(400, ErrorPayload(error: "bad_request",
                                                      message: "默认下载目录不能为空"), headers: cors)
            case .invalid:
                return jsonResponse(400, ErrorPayload(error: "bad_request",
                                                      message: "默认下载目录不可用: \(raw)"), headers: cors)
            case .path(let p):
                newDefaultDir = p
            }
        }
        settings.update { s in
            var changed = false
            if let v = newDefaultDir, s.defaultDownloadDir != v {
                s.defaultDownloadDir = v
                changed = true
            }
            if let v = patch.maxConcurrentDownloads, v > 0, v <= 32, s.maxConcurrentDownloads != v {
                s.maxConcurrentDownloads = v
                changed = true
            }
            if let v = patch.defaultConnections, v > 0, v <= 64, s.defaultConnections != v {
                s.defaultConnections = v
                changed = true
            }
            if let v = patch.notificationsEnabled, s.notificationsEnabled != v {
                s.notificationsEnabled = v
                changed = true
            }
            if let v = patch.theme, let theme = ThemeMode(rawValue: v.lowercased()), s.theme != theme {
                s.theme = theme
                changed = true
            }
            if let v = patch.globalSpeedLimit, v >= 0, s.globalSpeedLimit != v {
                s.globalSpeedLimit = v
                changed = true
            }
            if let v = patch.interceptBrowserDownloads, s.interceptBrowserDownloads != v {
                s.interceptBrowserDownloads = v
                changed = true
            }
            if let v = patch.minimizeToTrayOnClose, s.minimizeToTrayOnClose != v {
                s.minimizeToTrayOnClose = v
                changed = true
            }
            return changed
        }
        return jsonResponse(200, OkPayload(), headers: cors)
    }

    // MARK: - 浏览器扩展配对

    /// 扩展配对：已有有效密钥直接换发新令牌，否则要用户在客户端确认；公开的扩展 ID/Origin 不能当凭据（本机进程都能伪造）。
    /// 返回扩展专用令牌（客户端只存哈希），之后可访问全部 API，也能单独吊销。
    private func handlePair(_ request: HttpRequest, cors: [String: String]) async -> HttpResponse {
        guard request.method == "POST" else {
            return jsonResponse(405, ErrorPayload(error: "method_not_allowed", message: "仅支持 POST"), headers: cors)
        }
        let alreadyAuthorized = isAuthorized(request)
        if !alreadyAuthorized {
            // 带 Origin 的请求先做来源过滤；无 Origin 的本机请求或扩展 Service Worker 需要用户确认
            if let origin = request.headers["origin"], !origin.isEmpty {
                let officialOrigin = "chrome-extension://\(ExtensionPairingStore.officialExtensionId)"
                guard origin == officialOrigin else {
                    log?("API 拒绝非官方扩展配对请求")
                    return jsonResponse(403, ErrorPayload(error: "forbidden_origin", message: "仅允许官方浏览器扩展发起配对"), headers: cors)
                }
            }
        }
        guard allowPairAttempt() else {
            return jsonResponse(429, ErrorPayload(error: "too_many_requests", message: "配对请求过于频繁，请稍后再试"), headers: cors)
        }

        struct PairRequest: Decodable {
            let installId: String?
            let extensionVersion: String?
        }
        let decoded = try? JSONDecoder().decode(PairRequest.self, from: request.body)
        guard let installId = decoded?.installId?.trimmingCharacters(in: .whitespacesAndNewlines),
              !installId.isEmpty, installId.count <= 128 else {
            return jsonResponse(400, ErrorPayload(error: "bad_request", message: "缺少有效的 installId"), headers: cors)
        }

        if !alreadyAuthorized {
            guard let handler = onPairConfirmRequested else {
                log?("API 配对请求被拒绝：未配置用户确认")
                return jsonResponse(403, ErrorPayload(error: "pair_denied", message: "扩展配对需要用户在客户端确认"), headers: cors)
            }
            guard beginPairConfirmation() else {
                return jsonResponse(429, ErrorPayload(error: "pair_pending", message: "已有配对请求等待确认，请稍后再试"), headers: cors)
            }
            let approved = await handler(installId)
            endPairConfirmation()
            guard approved else {
                log?("用户拒绝浏览器扩展配对: installId=\(String(installId.prefix(8)))…")
                return jsonResponse(403, ErrorPayload(error: "pair_denied", message: "用户拒绝了扩展配对"), headers: cors)
            }
        }
        let token = pairing.issue(extensionId: ExtensionPairingStore.officialExtensionId, installId: installId)
        log?("浏览器扩展已配对: installId=\(String(installId.prefix(8)))…")
        return jsonResponse(200, PairResponse(ok: true, app: "KokonaDownloader", token: token, host: "127.0.0.1", port: port, version: ApiServer.resolvedAppVersion), headers: cors)
    }

    private func allowPairAttempt() -> Bool {
        pairLock.lock(); defer { pairLock.unlock() }
        let now = Date()
        pairAttemptTimes.removeAll { now.timeIntervalSince($0) > 10 }
        guard pairAttemptTimes.count < 10 else { return false }
        pairAttemptTimes.append(now)
        return true
    }

    private func beginPairConfirmation() -> Bool {
        pairLock.lock(); defer { pairLock.unlock() }
        if pairConfirmInFlight { return false }
        pairConfirmInFlight = true
        return true
    }

    private func endPairConfirmation() {
        pairLock.lock()
        pairConfirmInFlight = false
        pairLock.unlock()
    }

    // MARK: - 鉴权 / 来源 / 工具

    private func isAuthorized(_ request: HttpRequest) -> Bool {
        let token: String?
        if let header = request.headers["x-kokona-secret"], !header.isEmpty {
            token = header
        } else if let auth = request.headers["authorization"], auth.lowercased().hasPrefix("bearer ") {
            token = String(auth.dropFirst("Bearer ".count)).trimmingCharacters(in: .whitespaces)
        } else {
            token = nil
        }
        guard let token, !token.isEmpty else { return false }
        if ApiServer.fixedTimeEquals(token, settings.currentSettings.apiSecret) { return true }
        // 扩展专用令牌：权限同全局密钥，但可单独吊销
        return pairing.validate(token)
    }

    private func notifyDuplicateTask(_ names: String) {
        let handler = onDuplicateTaskNoticeRequested
        handler?(names)
    }

    private static func corsHeaders(origin: String?) -> [String: String] {
        guard let origin, !origin.isEmpty else { return [:] }
        return [
            "Access-Control-Allow-Origin": origin,
            "Vary": "Origin",
            "Access-Control-Allow-Methods": "GET, POST, OPTIONS",
            "Access-Control-Allow-Headers": "Content-Type, X-Kokona-Secret, Authorization, X-Kokona-Extension-Id",
            "Access-Control-Max-Age": "600"
        ]
    }

    private static func isSupportedURL(_ s: String) -> Bool {
        guard let comps = URLComponents(string: s), let scheme = comps.scheme?.lowercased(),
              scheme == "http" || scheme == "https" || scheme == "ftp" else { return false }
        guard let host = comps.host, !host.isEmpty else { return false }
        return true
    }

    private static func sanitizeFileName(_ name: String) -> String {
        ContentDispositionParser.sanitizeExplicit(name) ?? "download"
    }

    private enum DirectoryValidation {
        case defaultDir
        case path(String)
        case invalid
    }

    /// 系统目录：本身及其子目录都不能当下载目录。
    private static let deniedDirectoryRoots = [
        "/", "/System", "/usr", "/bin", "/sbin", "/etc", "/private/etc",
        "/dev", "/var/db", "/private/var/db", "/Library/Apple"
    ]

    /// 目录校验：空白用默认目录；否则须是绝对路径、不在系统目录内，且目标（或其父目录）存在、是目录、可写。
    private static func validatedDirectory(_ raw: String?) -> DirectoryValidation {
        guard let raw else { return .defaultDir }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return .defaultDir }
        guard trimmed.hasPrefix("/"), !trimmed.contains("\0") else { return .invalid }

        let path = (trimmed as NSString).standardizingPath
        for root in deniedDirectoryRoots {
            if path == root { return .invalid }
            // 前缀 + 分隔符，避免 /systematic 被误判
            if root != "/" && path.hasPrefix(root + "/") { return .invalid }
        }

        let fm = FileManager.default
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: path, isDirectory: &isDir) {
            guard isDir.boolValue, fm.isWritableFile(atPath: path) else { return .invalid }
            return .path(path)
        }
        let parent = (path as NSString).deletingLastPathComponent
        guard !parent.isEmpty, parent != path,
              fm.fileExists(atPath: parent, isDirectory: &isDir), isDir.boolValue,
              fm.isWritableFile(atPath: parent) else { return .invalid }
        return .path(path)
    }

    private static func errorMessage(_ error: Error) -> String {
        if let le = error as? LocalizedError, let desc = le.errorDescription, !desc.isEmpty {
            return desc
        }
        return error.localizedDescription
    }

    private static let taskActionRegex = try! NSRegularExpression(
        pattern: "^/api/tasks/([0-9a-fA-F]+|seg-[0-9]+)/(pause|resume|remove|redownload)$")

    private static func matchTaskAction(_ path: String) -> (gid: String, action: String)? {
        let ns = path as NSString
        let full = NSRange(location: 0, length: ns.length)
        guard let m = taskActionRegex.firstMatch(in: path, options: [], range: full), m.numberOfRanges == 3 else {
            return nil
        }
        return (ns.substring(with: m.range(at: 1)), ns.substring(with: m.range(at: 2)))
    }

    private func jsonResponse<T: Encodable>(_ status: Int, _ value: T, headers: [String: String]) -> HttpResponse {
        let data = (try? JSONEncoder().encode(value)) ?? Data()
        return HttpResponse(status: status, body: data, extraHeaders: headers)
    }

    /// 常量时间比较，避免时序侧信道。
    public static func fixedTimeEquals(_ a: String, _ b: String) -> Bool {
        let ab = Array(a.utf8), bb = Array(b.utf8)
        if ab.count != bb.count { return false }
        var diff = 0
        for i in 0..<ab.count { diff |= Int(ab[i]) ^ Int(bb[i]) }
        return diff == 0
    }

    /// Origin 白名单：无 Origin、扩展 scheme、loopback 的 http/https 放行。
    public static func isTrustedOrigin(_ origin: String?) -> Bool {
        guard let origin, !origin.isEmpty else { return true }
        guard let uri = URL(string: origin), let scheme = uri.scheme?.lowercased() else { return false }
        if scheme == "chrome-extension" || scheme == "extension" || scheme == "moz-extension" { return true }
        guard scheme == "http" || scheme == "https" else { return false }
        let host = uri.host ?? ""
        return host == "127.0.0.1" || host == "localhost" || host == "::1"
    }
}

// MARK: - 响应体

private struct PingPayload: Encodable {
    let ok = true
    let app: String
    let version: String
}

private struct OkPayload: Encodable {
    let ok = true
}

private struct PairResponse: Encodable {
    let ok: Bool
    let app: String
    let token: String
    let host: String
    let port: Int
    let version: String
}

private struct ErrorPayload: Encodable {
    let error: String
    var message: String?

    init(error: String, message: String? = nil) {
        self.error = error
        self.message = message
    }
}

private struct DownloadPayload: Encodable {
    let ok = true
    var gid: String?
    var duplicate: Bool?
    var confirm: Bool?
    var message: String?

    init(gid: String? = nil, duplicate: Bool? = nil, confirm: Bool? = nil, message: String? = nil) {
        self.gid = gid
        self.duplicate = duplicate
        self.confirm = confirm
        self.message = message
    }
}

private struct ClearPayload: Encodable {
    let ok = true
    let removed: Int
}

private struct RedownloadPayload: Encodable {
    let ok = true
    let gid: String
}

private struct SettingsPayload: Encodable {
    let defaultDownloadDir: String
    let maxConcurrentDownloads: Int
    let defaultConnections: Int
    let notificationsEnabled: Bool
    let theme: String
    let globalSpeedLimit: Int64
    let interceptBrowserDownloads: Bool
    let minimizeToTrayOnClose: Bool
}

// MARK: - 连接 / 启动锁盒

private final class StartupState: @unchecked Sendable {
    private let lock = NSLock()
    private var finished = false
    private var failure: String?

    func finish(error: String?) {
        lock.lock()
        if !finished {
            finished = true
            failure = error
        }
        lock.unlock()
    }

    var error: String? {
        lock.lock(); defer { lock.unlock() }
        return failure
    }
}

private final class HttpConnection: @unchecked Sendable {
    let raw: NWConnection
    private let queue: DispatchQueue

    init(_ conn: NWConnection) {
        self.raw = conn
        self.queue = DispatchQueue(label: "kokona.api.connection")
    }

    func start() {
        raw.start(queue: queue)
    }

    func cancel() {
        raw.cancel()
    }

    func receive() async throws -> (Data?, Bool) {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<(Data?, Bool), Error>) in
            raw.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { data, _, isComplete, error in
                if let error {
                    cont.resume(throwing: error)
                } else {
                    cont.resume(returning: (data, isComplete))
                }
            }
        }
    }

    func sendInterim(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            raw.send(content: data, completion: .contentProcessed { error in
                if let error { cont.resume(throwing: error) } else { cont.resume() }
            })
        }
    }

    func sendFinal(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            raw.send(content: data, contentContext: .finalMessage, isComplete: true,
                     completion: .contentProcessed { error in
                if let error { cont.resume(throwing: error) } else { cont.resume() }
            })
        }
    }
}

private extension Double {
    func rounded(toPlaces places: Int) -> Double {
        let divisor = pow(10.0, Double(places))
        return (self * divisor).rounded() / divisor
    }
}
