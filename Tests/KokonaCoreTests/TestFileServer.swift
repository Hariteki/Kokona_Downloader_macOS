import Foundation
import Network
@testable import KokonaCore

/// 测试用本地 HTTP 文件服务器（NWListener）：支持自定义响应头、302 重定向、Range/206、
/// 忽略 Range、chunked、中途断流、forbid-UA、失败状态码等模拟。
final class TestFileServer: @unchecked Sendable {
    struct FileSpec {
        var content: Data
        var headers: [String: String] = [:]
        var chunkBytes: Int = 64 * 1024
        var chunkDelayMs: Int = 0
        /// 发送响应头前的延迟（毫秒）。
        var headerDelayMs: Int = 0
        var ignoreRange: Bool = false
        var failRangeStatus: Int = 0
        var stallAfterBytes: Int = 0
        var chunked: Bool = false
        var forbidUa: String? = nil
        /// 请求必须携带的头（键为小写头名），缺失或不匹配返回 403。
        var requiredHeaders: [String: String] = [:]
        /// 需要 HTTP Basic 认证时的期望 Authorization 值（如 "Basic Ym9iOnB3"）；缺失/不符回 401 挑战。
        var requiredAuthorization: String? = nil
        var status: Int = 200
        var ignoreRangeStart: Bool = false
        var rangeTotalOverride: Int? = nil
        var rangeHeaders: [String: String] = [:]
        /// 模拟 RFC 7233 的 If-Range：与当前 ETag / Last-Modified 不匹配时改回 200 整包。
        var honorIfRange: Bool = false
    }

    struct RedirectSpec {
        var target: String
        var status: Int = 302
        var headers: [String: String] = [:]
    }

    private var files: [String: FileSpec] = [:]
    private var redirects: [String: RedirectSpec] = [:]
    /// 仅对不带 Range 的请求生效的重定向（带 Range 的预解析探测仍命中同名文件）。
    private var redirectsWithoutRange: [String: RedirectSpec] = [:]

    private let listener: NWListener
    private let queue = DispatchQueue(label: "testfileserver")
    private var rangeRequests = 0
    private var requestCounts: [String: Int] = [:]
    private var connections: [NWConnection] = []
    private var failFirst: [String: (remaining: Int, status: Int)] = [:]
    private var failFromRequest: [String: (from: Int, status: Int, headers: [String: String], body: Data)] = [:]
    private var replaceFromRequest: [String: (from: Int, content: Data, headers: [String: String], honorIfRange: Bool)] = [:]
    private var dropBeforeResponse: Set<String> = []
    private var dropBodyOnceAfterBytes: [String: Int] = [:]
    private var activeNow = 0
    private var sentBytesByPath: [String: Int] = [:]
    public private(set) var maxConcurrent = 0
    public private(set) var requestHeaders: [[String: String]] = []
    private let lock = NSLock()

    public private(set) var port: Int = 0

    init() throws {
        let l = try NWListener(using: .tcp, on: NWEndpoint.Port(rawValue: 0)!)
        self.listener = l
        l.newConnectionHandler = { [weak self] conn in self?.handleConnection(conn) }
        l.stateUpdateHandler = { [weak self] state in
            if case .ready = state, let self {
                self.port = Int(l.port?.rawValue ?? 0)
            }
        }
        l.start(queue: queue)
        let deadline = Date().addingTimeInterval(3)
        while port == 0 && Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
        guard port > 0 else { throw KokonaError.io("测试服务器未能启动") }
    }

    func url(_ path: String) -> String {
        "http://127.0.0.1:\(port)/\(path)"
    }

    func addFile(_ path: String, _ content: Data, headers: [String: String]? = nil,
                 chunkBytes: Int = 64 * 1024, chunkDelayMs: Int = 0, headerDelayMs: Int = 0,
                 ignoreRange: Bool = false, failRangeStatus: Int = 0,
                 stallAfterBytes: Int = 0, chunked: Bool = false, forbidUa: String? = nil,
                 status: Int = 200, ignoreRangeStart: Bool = false,
                 rangeTotalOverride: Int? = nil, rangeHeaders: [String: String] = [:],
                 honorIfRange: Bool = false, requiredHeaders: [String: String] = [:],
                 requiredAuthorization: String? = nil) {
        lock.lock()
        files[path] = FileSpec(content: content, headers: headers ?? [:],
                               chunkBytes: chunkBytes, chunkDelayMs: chunkDelayMs,
                               headerDelayMs: headerDelayMs,
                               ignoreRange: ignoreRange, failRangeStatus: failRangeStatus,
                               stallAfterBytes: stallAfterBytes, chunked: chunked, forbidUa: forbidUa,
                               requiredHeaders: requiredHeaders,
                               requiredAuthorization: requiredAuthorization,
                               status: status, ignoreRangeStart: ignoreRangeStart,
                               rangeTotalOverride: rangeTotalOverride, rangeHeaders: rangeHeaders,
                               honorIfRange: honorIfRange)
        lock.unlock()
    }

    /// 从第 N 次请求起把该路径切换为新内容/响应头，模拟远端文件被替换。
    func replaceFileFromRequest(_ path: String, requestNumber: Int, content: Data,
                                headers: [String: String], honorIfRange: Bool = true) {
        lock.lock()
        replaceFromRequest[path] = (from: requestNumber, content: content,
                                    headers: headers, honorIfRange: honorIfRange)
        lock.unlock()
    }

    func addRedirect(_ path: String, to target: String, status: Int = 302,
                     headers: [String: String] = [:]) {
        lock.lock()
        redirects[path] = RedirectSpec(target: target, status: status, headers: headers)
        lock.unlock()
    }

    /// 只有不带 Range 的请求才重定向，模拟"预解析只拿到临时名，真实下载却重定向"。
    func addRedirectWithoutRange(_ path: String, to target: String, status: Int = 302,
                                 headers: [String: String] = [:]) {
        lock.lock()
        redirectsWithoutRange[path] = RedirectSpec(target: target, status: status, headers: headers)
        lock.unlock()
    }

    func failFirstRequests(_ path: String, count: Int, status: Int) {
        lock.lock(); failFirst[path] = (remaining: count, status: status); lock.unlock()
    }

    /// 从第 N 次请求起返回指定状态码/响应头/正文，模拟探测成功后出错。
    func failRequestsFrom(_ path: String, from: Int, status: Int,
                          headers: [String: String] = [:], body: Data) {
        lock.lock()
        failFromRequest[path] = (from: from, status: status, headers: headers, body: body)
        lock.unlock()
    }

    /// 首次请求直接断开，模拟探测首包中途断流。
    func dropFirstRequestBeforeResponse(_ path: String) {
        lock.lock(); dropBeforeResponse.insert(path); lock.unlock()
    }

    /// 首次 Range 正文请求发完 headers + 前 N 字节后断开，模拟下载中段断流。
    func dropFirstBodyAfterBytes(_ path: String, bytes: Int) {
        lock.lock(); dropBodyOnceAfterBytes[path] = bytes; lock.unlock()
    }

    var rangeRequestCount: Int {
        lock.lock(); defer { lock.unlock() }
        return rangeRequests
    }

    func requestCount(for path: String) -> Int {
        lock.lock(); defer { lock.unlock() }
        return requestCounts[path] ?? 0
    }

    /// 已写入连接的响应正文字节数，用于观察客户端取消后服务器是否还在发。
    func sentBytes(for path: String) -> Int {
        lock.lock(); defer { lock.unlock() }
        return sentBytesByPath[path] ?? 0
    }

    private func recordSent(_ bytes: Int, for path: String) {
        lock.lock()
        sentBytesByPath[path, default: 0] += bytes
        lock.unlock()
    }

    func dispose() {
        listener.cancel()
        lock.lock()
        let conns = connections
        connections = []
        lock.unlock()
        for c in conns { c.cancel() }
    }

    private func handleConnection(_ conn: NWConnection) {
        lock.lock(); connections.append(conn); lock.unlock()
        conn.start(queue: queue)
        readRequest(conn)
    }

    private static let maxRequestHeaderBytes = 64 * 1024
    private static let headerTerminator = Data([0x0D, 0x0A, 0x0D, 0x0A])

    private func readRequest(_ conn: NWConnection, buffer: Data = Data()) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, isComplete, error in
            guard let self else { conn.cancel(); return }
            var buffer = buffer
            if let data, !data.isEmpty {
                buffer.append(data)
            }
            // 请求头可能被 TCP 拆成多包，必须累积到 \r\n\r\n 再分发。
            if let headerEnd = buffer.range(of: Self.headerTerminator) {
                let headerLength = buffer.distance(from: buffer.startIndex, to: headerEnd.lowerBound)
                guard headerLength <= Self.maxRequestHeaderBytes else {
                    conn.cancel()
                    return
                }
                let headerData = buffer.subdata(in: buffer.startIndex..<headerEnd.lowerBound)
                self.processRequest(String(decoding: headerData, as: UTF8.self), conn)
                return
            }
            if buffer.count > Self.maxRequestHeaderBytes || error != nil || isComplete {
                conn.cancel()
                return
            }
            self.readRequest(conn, buffer: buffer)
        }
    }

    private func processRequest(_ raw: String, _ conn: NWConnection) {
        let lines = raw.split(separator: "\r\n", omittingEmptySubsequences: true)
        guard let first = lines.first else { conn.cancel(); return }
        let parts = first.split(separator: " ")
        guard parts.count >= 3 else { conn.cancel(); return }
        let method = String(parts[0])
        let target = String(parts[1])
        let path = target.hasPrefix("/") ? String(target.dropFirst()) : target

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let k = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let v = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[k] = v
        }

        lock.lock()
        requestCounts[path, default: 0] += 1
        let requestNumber = requestCounts[path] ?? 0
        requestHeaders.append(headers)
        if dropBeforeResponse.remove(path) != nil {
            lock.unlock()
            conn.forceCancel()
            return
        }
        activeNow += 1
        if activeNow > maxConcurrent { maxConcurrent = activeNow }
        let pathOnly = path.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? path
        if let rep = replaceFromRequest[path] ?? replaceFromRequest[pathOnly], requestNumber >= rep.from {
            let key = files[path] != nil ? path : pathOnly
            if var current = files[key] {
                current.content = rep.content
                current.headers = rep.headers
                current.honorIfRange = rep.honorIfRange
                files[key] = current
            }
            replaceFromRequest.removeValue(forKey: path)
            replaceFromRequest.removeValue(forKey: pathOnly)
        }
        let noRangeRedirect = headers["range"] == nil
            ? (redirectsWithoutRange[path] ?? redirectsWithoutRange[pathOnly])
            : nil
        let redirect = noRangeRedirect ?? redirects[path] ?? redirects[pathOnly]
        let spec = files[path] ?? files[pathOnly]
        var fail = failFirst[path]
        if let f = fail, f.remaining > 0 {
            failFirst[path] = (remaining: f.remaining - 1, status: f.status)
            lock.unlock()
            send(conn, status: f.status, headers: [:], body: Data("fail".utf8))
            self.lock.lock(); self.activeNow -= 1; self.lock.unlock()
            return
        }
        if let f = failFromRequest[path], requestNumber >= f.from {
            lock.unlock()
            send(conn, status: f.status, headers: f.headers, body: f.body)
            self.lock.lock(); self.activeNow -= 1; self.lock.unlock()
            return
        }
        lock.unlock()

        if let redirect {
            var h = redirect.headers
            h["Location"] = redirect.target
            send(conn, status: redirect.status, headers: h, body: Data())
            return
        }
        guard let spec else {
            send(conn, status: 404, headers: [:], body: Data("not found".utf8))
            return
        }
        if let forbid = spec.forbidUa, let ua = headers["user-agent"], ua.contains(forbid) {
            send(conn, status: 403, headers: [:], body: Data("forbidden".utf8))
            return
        }
        for (name, expected) in spec.requiredHeaders where headers[name.lowercased()] != expected {
            send(conn, status: 403, headers: [:], body: Data("forbidden".utf8))
            return
        }
        if let expectedAuth = spec.requiredAuthorization, headers["authorization"] != expectedAuth {
            send(conn, status: 401, headers: ["WWW-Authenticate": "Basic realm=\"test\""],
                 body: Data("auth required".utf8))
            return
        }
        if spec.status != 200 {
            // 错误页也带响应头/正文，验证其 Content-Disposition 不会被当成文件名。
            send(conn, status: spec.status, headers: spec.headers, body: spec.content)
            return
        }

        var respHeaders = spec.headers
        respHeaders["Content-Type"] = "application/octet-stream"
        respHeaders["Accept-Ranges"] = spec.headers["Accept-Ranges"] ?? "bytes"

        let rangeHeader = headers["range"]
        var status = 200
        var body = spec.content
        var start = 0
        var endExclusive = spec.content.count

        if let rangeHeader {
            lock.lock(); rangeRequests += 1; lock.unlock()
        }
        var ignoreRange = spec.ignoreRange
        if rangeHeader != nil, !ignoreRange, spec.honorIfRange {
            // RFC 7233：If-Range 与当前表示不匹配时忽略 Range，返回 200 整包。
            let etag = spec.headers.first { $0.key.lowercased() == "etag" }?.value
            let lastModified = spec.headers.first { $0.key.lowercased() == "last-modified" }?.value
            let ifRange = headers["if-range"]
            let matches = ifRange != nil && ((etag != nil && etag == ifRange) || (lastModified != nil && lastModified == ifRange))
            if !matches { ignoreRange = true }
        }
        if let rangeHeader, !ignoreRange {
            let parsed = parseRange(rangeHeader, total: spec.content.count)
            if spec.failRangeStatus > 0 {
                send(conn, status: spec.failRangeStatus, headers: respHeaders, body: Data())
                return
            }
            if let parsed {
                status = 206
                let requestedLength = parsed.end - parsed.start
                start = spec.ignoreRangeStart ? 0 : parsed.start
                endExclusive = min(spec.content.count, start + requestedLength)
                if endExclusive <= start {
                    send(conn, status: 416, headers: respHeaders, body: Data())
                    return
                }
                respHeaders["Content-Range"] = "bytes \(start)-\(endExclusive - 1)/\(spec.rangeTotalOverride ?? spec.content.count)"
                respHeaders["Content-Length"] = String(endExclusive - start)
                for (k, v) in spec.rangeHeaders { respHeaders[k] = v }
                body = spec.content.subdata(in: start..<endExclusive)
            } else {
                send(conn, status: 416, headers: respHeaders, body: Data())
                return
            }
        } else {
            respHeaders["Content-Length"] = String(spec.content.count)
        }

        if spec.chunked {
            respHeaders["Transfer-Encoding"] = "chunked"
            respHeaders["Content-Length"] = nil
        }

        if rangeHeader != nil, !spec.chunked {
            lock.lock()
            let dropBytes = dropBodyOnceAfterBytes.removeValue(forKey: path)
            lock.unlock()
            if let dropBytes, dropBytes > 0, body.count > 0 {
                sendPartialThenDrop(conn, status: status, headers: respHeaders, body: body, bytes: dropBytes)
                return
            }
        }

        if spec.headerDelayMs > 0 {
            let delay = spec.headerDelayMs
            let delayedConn = conn
            let delayedStatus = status
            let delayedHeaders = respHeaders
            let delayedBody = body
            let delayedSpec = spec
            DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(delay)) {
                self.sendBody(delayedConn, status: delayedStatus, headers: delayedHeaders, body: delayedBody, spec: delayedSpec, path: path)
            }
        } else {
            sendBody(conn, status: status, headers: respHeaders, body: body, spec: spec, path: path)
        }
    }

    private func sendPartialThenDrop(_ conn: NWConnection, status: Int, headers: [String: String],
                                     body: Data, bytes: Int) {
        var head = "HTTP/1.1 \(status) \(statusText(status))\r\n"
        for (k, v) in headers { head += "\(k): \(v)\r\n" }
        head += "\r\n"
        let n = max(1, min(bytes, body.count - 1))
        let prefix = body.subdata(in: 0..<n)
        conn.send(content: Data(head.utf8), completion: .contentProcessed { _ in
            conn.send(content: prefix, completion: .contentProcessed { _ in
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.08) {
                    conn.forceCancel()
                    self.lock.lock(); self.activeNow -= 1; self.lock.unlock()
                }
            })
        })
    }

    private func parseRange(_ header: String, total: Int) -> (start: Int, end: Int)? {
        let lower = header.lowercased()
        guard lower.hasPrefix("bytes=") else { return nil }
        let spec = String(lower.dropFirst(6))
        let parts = spec.split(separator: "-")
        guard parts.count == 2 else { return nil }
        if parts[0].isEmpty {
            guard let n = Int(parts[1]) else { return nil }
            let start = max(0, total - n)
            return (start, total)
        }
        guard let s = Int(parts[0]) else { return nil }
        if parts[1].isEmpty { return (s, total) }
        guard let e = Int(parts[1]) else { return nil }
        let end = min(total, e + 1)
        guard s < end else { return nil }
        return (s, end)
    }

    private func send(_ conn: NWConnection, status: Int, headers: [String: String], body: Data) {
        var head = "HTTP/1.1 \(status) \(statusText(status))\r\n"
        for (k, v) in headers { head += "\(k): \(v)\r\n" }
        head += "\r\n"
        conn.send(content: Data(head.utf8), completion: .contentProcessed { _ in
            if body.isEmpty { conn.cancel() } else {
                conn.send(content: body, completion: .contentProcessed { _ in conn.cancel() })
            }
            self.lock.lock(); self.activeNow -= 1; self.lock.unlock()
        })
    }

    private func sendBody(_ conn: NWConnection, status: Int, headers: [String: String],
                          body: Data, spec: FileSpec, path: String) {
        var head = "HTTP/1.1 \(status) \(statusText(status))\r\n"
        for (k, v) in headers { head += "\(k): \(v)\r\n" }
        head += "\r\n"
        conn.send(content: Data(head.utf8), completion: .contentProcessed { _ in })

        let chunk = max(1, spec.chunkBytes)
        var offset = 0
        var stalled = false
        func pump() {
            if offset >= body.count {
                if spec.chunked { conn.send(content: Data("0\r\n\r\n".utf8), completion: .contentProcessed { _ in conn.cancel() }) }
                else { conn.cancel() }
                self.lock.lock(); self.activeNow -= 1; self.lock.unlock()
                return
            }
            if spec.stallAfterBytes > 0 && offset >= spec.stallAfterBytes && !stalled {
                stalled = true
                return
            }
            let take = min(chunk, body.count - offset)
            let slice = body.subdata(in: offset..<offset + take)
            if spec.chunked {
                let lenLine = String(take, radix: 16) + "\r\n"
                conn.send(content: Data(lenLine.utf8) + slice + Data("\r\n".utf8), completion: .contentProcessed { err in
                    if err != nil { self.lock.lock(); self.activeNow -= 1; self.lock.unlock(); return }
                    offset += take
                    self.recordSent(take, for: path)
                    if spec.chunkDelayMs > 0 { Thread.sleep(forTimeInterval: Double(spec.chunkDelayMs) / 1000) }
                    pump()
                })
            } else {
                conn.send(content: slice, completion: .contentProcessed { err in
                    if err != nil { self.lock.lock(); self.activeNow -= 1; self.lock.unlock(); return }
                    offset += take
                    self.recordSent(take, for: path)
                    if spec.chunkDelayMs > 0 { Thread.sleep(forTimeInterval: Double(spec.chunkDelayMs) / 1000) }
                    pump()
                })
            }
        }
        pump()
    }

    private func statusText(_ status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 206: return "Partial Content"
        case 301: return "Moved Permanently"
        case 302: return "Found"
        case 307: return "Temporary Redirect"
        case 308: return "Permanent Redirect"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 416: return "Range Not Satisfiable"
        case 500: return "Internal Server Error"
        case 503: return "Service Unavailable"
        default: return "Status"
        }
    }
}
