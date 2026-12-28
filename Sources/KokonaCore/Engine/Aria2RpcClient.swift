import Foundation

/// aria2 JSON-RPC 2.0 客户端：HTTP POST 通信，短轮询 + multicall 批量查询。
public struct Aria2RpcException: Error, Sendable {
    public let code: Int
    public let message: String
    public init(_ code: Int, _ message: String) { self.code = code; self.message = message }
}

/// URLSession 任务取消句柄：任务创建前就被取消时，挂载后立即 cancel。
private final class RpcTaskCanceller: @unchecked Sendable {
    private let lock = NSLock()
    private var task: URLSessionDataTask?
    private var cancelled = false

    func attach(_ task: URLSessionDataTask) {
        lock.lock()
        self.task = task
        let alreadyCancelled = cancelled
        lock.unlock()
        if alreadyCancelled { task.cancel() }
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let task = self.task
        lock.unlock()
        task?.cancel()
    }
}

public final class Aria2RpcClient: @unchecked Sendable {
    private let port: Int
    private let secret: String
    private let log: (@Sendable (String) -> Void)?
    private let lock = NSLock()
    private var idSeq: Int64 = 0
    private var session: URLSession
    private var sessionInvalidated = false

    public init(port: Int, secret: String, log: (@Sendable (String) -> Void)? = nil) {
        self.port = port
        self.secret = secret
        self.log = log.map { LogSanitizer.wrapSink($0) }
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 10
        cfg.timeoutIntervalForResource = 10
        cfg.httpShouldSetCookies = false
        self.session = URLSession(configuration: cfg)
    }

    private var token: String { "token:\(secret)" }
    private var endpoint: URL { URL(string: "http://127.0.0.1:\(port)/jsonrpc")! }

    private func nextId() -> String {
        lock.lock()
        idSeq += 1
        let v = idSeq
        lock.unlock()
        return String(v)
    }

    public func call(_ method: String, args: [Any]? = nil, ct: CancellationToken = CancellationToken()) async throws -> Any {
        let payload = buildPayload(method: method, args: args ?? [], includeToken: true)
        let data = try await post(payload, ct: ct)
        return try extractResult(data)
    }

    private func postRaw(_ payload: [String: Any], ct: CancellationToken) async throws -> Any {
        let data = try await post(payload, ct: ct)
        return try extractResult(data)
    }

    private func post(_ payload: [String: Any], ct: CancellationToken) async throws -> Data {
        let json = try serialize(payload)
        do {
            return try await sendOnce(json, ct: ct)
        } catch let e as Aria2RpcException where e.code == 404 || e.code == 502 || e.code == 503 {
            try ensureNotCancelled(ct)
            log?("[aria2] RPC 瞬时失败，重试一次: \(e.message)")
            try? await Task.sleep(nanoseconds: 150_000_000)
            try ensureNotCancelled(ct)
            return try await sendOnce(json, ct: ct)
        } catch let e as KokonaError where isTransient(e) {
            try ensureNotCancelled(ct)
            log?("[aria2] RPC 瞬时失败，重试一次: \(e.localizedDescription)")
            try? await Task.sleep(nanoseconds: 150_000_000)
            try ensureNotCancelled(ct)
            return try await sendOnce(json, ct: ct)
        }
    }

    private func ensureNotCancelled(_ ct: CancellationToken) throws {
        if ct.isCancellationRequested || Task.isCancelled { throw KokonaError.cancelled }
    }

    private func isTransient(_ e: KokonaError) -> Bool {
        if case .io = e { return true }
        if case .http = e { return true }
        return false
    }

    /// 单次 HTTP POST：取消令牌和所在 Task 的取消都会立即 cancel 在途请求，不干等超时。
    private func sendOnce(_ json: Data, ct: CancellationToken) async throws -> Data {
        try ensureNotCancelled(ct)
        let (invalidated, session) = lock.withLock { (sessionInvalidated, self.session) }
        if invalidated { throw KokonaError.cancelled }
        var req = URLRequest(url: endpoint)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = json
        let canceller = RpcTaskCanceller()
        let observer = ct.addCancelObserver { canceller.cancel() }
        defer { ct.removeCancelObserver(observer) }
        do {
            let (data, resp) = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (cont: CheckedContinuation<(Data, URLResponse), Error>) in
                    let task = session.dataTask(with: req) { data, response, error in
                        if let error {
                            if let urlError = error as? URLError, urlError.code == .cancelled {
                                cont.resume(throwing: KokonaError.cancelled)
                            } else if ct.isCancellationRequested {
                                cont.resume(throwing: KokonaError.cancelled)
                            } else {
                                cont.resume(throwing: error)
                            }
                            return
                        }
                        guard let data, let response else {
                            cont.resume(throwing: KokonaError.http("空响应"))
                            return
                        }
                        cont.resume(returning: (data, response))
                    }
                    canceller.attach(task)
                    task.resume()
                }
            } onCancel: {
                canceller.cancel()
            }
            guard let http = resp as? HTTPURLResponse else { throw KokonaError.http("非 HTTP 响应") }
            if http.statusCode >= 400 {
                let text = String(decoding: data, as: UTF8.self)
                throw Aria2RpcException(http.statusCode, "HTTP \(http.statusCode): \(truncate(text))")
            }
            return data
        } catch let e as URLError where e.code == .cancelled {
            throw KokonaError.cancelled
        }
    }

    private func serialize(_ payload: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: payload, options: [])
    }

    private func extractResult(_ data: Data) throws -> Any {
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw KokonaError.http("RPC 响应不是 JSON 对象")
        }
        if let err = obj["error"] as? [String: Any] {
            let code = err["code"] as? Int ?? -1
            let msg = err["message"] as? String ?? "未知错误"
            throw Aria2RpcException(code, msg)
        }
        if let result = obj["result"] { return result }
        return NSNull()
    }

    private func buildPayload(method: String, args: [Any], includeToken: Bool) -> [String: Any] {
        var params: [Any] = []
        if includeToken { params.append(token) }
        params.append(contentsOf: args)
        return ["jsonrpc": "2.0", "id": nextId(), "method": method, "params": params]
    }

    private func buildMultiCallPayload(_ calls: [(method: String, args: [Any])]) -> [String: Any] {
        var list: [[String: Any]] = []
        for c in calls {
            var params: [Any] = [token]
            params.append(contentsOf: c.args)
            list.append(["methodName": c.method, "params": params])
        }
        return ["jsonrpc": "2.0", "id": nextId(), "method": "system.multicall", "params": [list]]
    }

    /// 批量调用（system.multicall），返回每个子调用的 result（tellAll 靠它一次拿齐三份列表）。
    public func multiCall(_ calls: [(method: String, args: [Any])], ct: CancellationToken = CancellationToken()) async throws -> [Any] {
        let payload = buildMultiCallPayload(calls)
        let result = try await postRaw(payload, ct: ct)
        var out: [Any] = []
        if let arr = result as? [Any] {
            for item in arr {
                if let inner = item as? [Any] { out.append(inner.first ?? NSNull()) }
                else { out.append(item) }
            }
        }
        return out
    }

    public func ping(ct: CancellationToken = CancellationToken()) async -> Bool {
        do {
            let v = try await call("aria2.getVersion", ct: ct)
            return !(v is NSNull)
        } catch { return false }
    }

    public func getVersion(ct: CancellationToken = CancellationToken()) async throws -> String {
        let v = try await call("aria2.getVersion", ct: ct)
        if let dict = v as? [String: Any], let ver = dict["version"] as? String { return ver }
        return ""
    }

    public func addUri(_ urls: [String], options: [String: Any], ct: CancellationToken = CancellationToken()) async throws -> String {
        let gid = try await call("aria2.addUri", args: [urls, options], ct: ct)
        guard let s = gid as? String else { throw Aria2RpcException(-1, "addUri 未返回 gid") }
        return s
    }

    public func addTorrent(_ base64: String, options: [String: Any], ct: CancellationToken = CancellationToken()) async throws -> String {
        let gid = try await call("aria2.addTorrent", args: [base64, [String](), options], ct: ct)
        guard let s = gid as? String else { throw Aria2RpcException(-1, "addTorrent 未返回 gid") }
        return s
    }

    public func pause(_ gid: String, ct: CancellationToken = CancellationToken()) async throws {
        _ = try await call("aria2.pause", args: [gid], ct: ct)
    }
    public func unpause(_ gid: String, ct: CancellationToken = CancellationToken()) async throws {
        _ = try await call("aria2.unpause", args: [gid], ct: ct)
    }
    public func pauseAll(ct: CancellationToken = CancellationToken()) async throws {
        _ = try await call("aria2.pauseAll", ct: ct)
    }
    public func unpauseAll(ct: CancellationToken = CancellationToken()) async throws {
        _ = try await call("aria2.unpauseAll", ct: ct)
    }
    public func remove(_ gid: String, ct: CancellationToken = CancellationToken()) async throws {
        _ = try await call("aria2.remove", args: [gid], ct: ct)
    }
    public func purgeDownloadResult(ct: CancellationToken = CancellationToken()) async throws {
        _ = try await call("aria2.purgeDownloadResult", ct: ct)
    }
    public func removeDownloadResult(_ gid: String, ct: CancellationToken = CancellationToken()) async throws {
        _ = try await call("aria2.removeDownloadResult", args: [gid], ct: ct)
    }

    public func tellStatus(_ gid: String, ct: CancellationToken = CancellationToken()) async throws -> [String: Any]? {
        let v = try await call("aria2.tellStatus", args: [gid], ct: ct)
        return v as? [String: Any]
    }
    public func tellActive(ct: CancellationToken = CancellationToken()) async throws -> [[String: Any]] {
        let v = try await call("aria2.tellActive", ct: ct)
        return (v as? [[String: Any]]) ?? []
    }
    public func tellWaiting(offset: Int = 0, num: Int = 1000, ct: CancellationToken = CancellationToken()) async throws -> [[String: Any]] {
        let v = try await call("aria2.tellWaiting", args: [offset, num], ct: ct)
        return (v as? [[String: Any]]) ?? []
    }
    public func tellStopped(offset: Int = 0, num: Int = 1000, ct: CancellationToken = CancellationToken()) async throws -> [[String: Any]] {
        let v = try await call("aria2.tellStopped", args: [offset, num], ct: ct)
        return (v as? [[String: Any]]) ?? []
    }

    public func tellAll(offset: Int = 0, num: Int = 1000, ct: CancellationToken = CancellationToken()) async throws -> (active: [[String: Any]], waiting: [[String: Any]], stopped: [[String: Any]]) {
        let results = try await multiCall([
            ("aria2.tellActive", []),
            ("aria2.tellWaiting", [offset, num]),
            ("aria2.tellStopped", [offset, num])
        ], ct: ct)
        // 子调用失败时不能当作空列表，否则会错误释放 aria2 占用的下载名额。
        guard results.count == 3, let active = results[0] as? [[String: Any]],
              let waiting = results[1] as? [[String: Any]],
              let stopped = results[2] as? [[String: Any]] else {
            throw KokonaError.http("aria2 任务快照不完整")
        }
        return (active, waiting, stopped)
    }

    public func getGlobalStat(ct: CancellationToken = CancellationToken()) async throws -> [String: Any] {
        let v = try await call("aria2.getGlobalStat", ct: ct)
        return (v as? [String: Any]) ?? [:]
    }

    public func changeGlobalOption(_ options: [String: Any], ct: CancellationToken = CancellationToken()) async throws {
        _ = try await call("aria2.changeGlobalOption", args: [options], ct: ct)
    }

    public func changeOption(_ gid: String, options: [String: Any], ct: CancellationToken = CancellationToken()) async throws {
        _ = try await call("aria2.changeOption", args: [gid, options], ct: ct)
    }

    public func saveSession(ct: CancellationToken = CancellationToken()) async throws {
        _ = try await call("aria2.saveSession", ct: ct)
    }
    public func shutdown(ct: CancellationToken = CancellationToken()) async throws {
        _ = try await call("aria2.shutdown", ct: ct)
    }

    /// 把 NewTaskRequest 翻成 aria2 的 options 对象。
    public static func buildOptions(_ req: NewTaskRequest) -> [String: Any] {
        var options: [String: Any] = [:]
        if let dir = req.directory, !dir.trimmingCharacters(in: .whitespaces).isEmpty { options["dir"] = dir }
        if let fn = req.fileName, !fn.trimmingCharacters(in: .whitespaces).isEmpty { options["out"] = fn }
        if req.connections > 0 {
            options["split"] = String(TaskParameterLimits.clampConnections(req.connections, fallback: req.connections))
            options["min-split-size"] = "1M"
        }
        if req.speedLimit > 0 { options["max-download-limit"] = String(req.speedLimit) }
        if let ref = req.referer, !ref.trimmingCharacters(in: .whitespaces).isEmpty { options["referer"] = ref }
        if let headers = req.headers, !headers.isEmpty { options["header"] = headers }
        options["continue"] = "false"
        options["allow-overwrite"] = req.allowOverwriteExisting ? "true" : "false"
        if let extra = req.extraOptions {
            for (k, v) in extra { options[k] = v }
        }
        return options
    }

    private func truncate(_ s: String) -> String {
        s.count > 200 ? String(s.prefix(200)) : s
    }

    public func dispose() {
        invalidateSession()
    }

    func forceStop() {
        invalidateSession()
    }

    private func invalidateSession() {
        lock.lock()
        if sessionInvalidated {
            lock.unlock()
            return
        }
        sessionInvalidated = true
        let s = session
        lock.unlock()
        s.invalidateAndCancel()
    }
}
