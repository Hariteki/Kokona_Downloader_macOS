import Foundation

/// 一次重定向响应的元数据（最终响应没有文件名时用来回溯）。
public struct ProbeRedirect: Sendable {
    public var statusCode: Int
    public var url: String
    public var location: String?
    public var contentDisposition: String?
    public var headers: [String: String]

    public init(statusCode: Int, url: String, location: String? = nil,
                contentDisposition: String? = nil, headers: [String: String] = [:]) {
        self.statusCode = statusCode
        self.url = url
        self.location = location
        self.contentDisposition = contentDisposition
        self.headers = headers
    }
}

/// 响应头探测结果（只读头、不读正文）。
public struct ProbeResult: Sendable {
    public var statusCode: Int
    public var contentLength: Int64?
    public var acceptsRanges: Bool
    public var etag: String?
    public var lastModified: String?
    public var contentDisposition: String?
    public var httpVersion: String?
    public var finalURL: String
    public var headers: [String: String]
    public var redirects: [ProbeRedirect]

    public init(statusCode: Int) {
        self.statusCode = statusCode
        self.acceptsRanges = false
        self.finalURL = ""
        self.headers = [:]
        self.redirects = []
    }

    public var isSuccess: Bool { statusCode >= 200 && statusCode < 300 }
    public var isTransient: Bool {
        statusCode == 408 || statusCode == 429 || statusCode == 500 || statusCode == 502
            || statusCode == 503 || statusCode == 504
    }
}

/// 在途探测任务的取消句柄：任务还没创建就被取消时，挂载后立即 cancel。
private final class ProbeTaskCanceller: @unchecked Sendable {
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

/// 只读响应头的探测会话：在 didReceive response 里拿头，立刻通过 completionHandler(.cancel) 取消正文。
final class HeaderOnlyDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var resumed = false
    private var continuation: CheckedContinuation<ProbeResult, Error>?
    private var onResponse: ((URLResponse) -> Void)?
    private var onComplete: ((Error?) -> Void)?
    private var redirects: [ProbeRedirect] = []

    func attach(continuation: CheckedContinuation<ProbeResult, Error>,
                onResponse: @escaping (URLResponse) -> Void,
                onComplete: @escaping (Error?) -> Void) {
        lock.lock()
        self.continuation = continuation
        self.onResponse = onResponse
        self.onComplete = onComplete
        lock.unlock()
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        completionHandler(.cancel)
        lock.lock()
        let cb = onResponse
        lock.unlock()
        cb?(response)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {}

    /// 记下每跳重定向的响应头（有的服务器把 Content-Disposition 挂在 302 上），并剥离跨源跳的 Cookie/Authorization。
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        let headers = HttpProbe.normalizedHeaders(response)
        let info = ProbeRedirect(statusCode: response.statusCode,
                                 url: response.url?.absoluteString ?? task.currentRequest?.url?.absoluteString ?? "",
                                 location: headers["location"],
                                 contentDisposition: headers["content-disposition"],
                                 headers: headers)
        lock.lock()
        redirects.append(info)
        lock.unlock()
        completionHandler(RedirectHeaderPolicy.sanitize(request, origin: task.originalRequest?.url))
    }

    func currentRedirects() -> [ProbeRedirect] {
        lock.lock(); defer { lock.unlock() }
        return redirects
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let cb = onComplete
        let cont = continuation
        let already = resumed
        lock.unlock()
        if already { return }
        cb?(error)
        if let cont, error != nil {
            lock.lock()
            resumed = true
            continuation = nil
            lock.unlock()
            cont.resume(throwing: error!)
        }
    }

    func resumeOnce(_ result: ProbeResult) -> Bool {
        lock.lock()
        if resumed { lock.unlock(); return false }
        resumed = true
        let cont = continuation
        continuation = nil
        lock.unlock()
        cont?.resume(returning: result)
        return true
    }
}

/// 重定向的敏感请求头策略：URLSession 会把原请求头（含 Cookie）原样带到新 URL，跨源跳必须自己剥离，避免凭据泄露。
enum RedirectHeaderPolicy {
    static let sensitiveHeaders = ["Cookie", "Authorization", "Proxy-Authorization"]

    static func sanitize(_ request: URLRequest, origin: URL?) -> URLRequest {
        guard let origin, let target = request.url, !isSameOrigin(origin, target) else { return request }
        var out = request
        for name in sensitiveHeaders { out.setValue(nil, forHTTPHeaderField: name) }
        return out
    }

    /// 同源判定：scheme/host/有效端口都一致才算同源；同主机 http(80)→https(443) 视为同源以保留登录态，
    /// 任何 https→http 降级一律算跨源，避免凭据走明文。
    static func isSameOrigin(_ a: URL, _ b: URL) -> Bool {
        guard let aScheme = a.scheme?.lowercased(), let bScheme = b.scheme?.lowercased(),
              let aHost = a.host?.lowercased(), let bHost = b.host?.lowercased(), aHost == bHost else { return false }
        let aPort = effectivePort(a, scheme: aScheme)
        let bPort = effectivePort(b, scheme: bScheme)
        if aScheme == bScheme { return aPort == bPort }
        return aScheme == "http" && bScheme == "https" && aPort == 80 && bPort == 443
    }

    private static func effectivePort(_ url: URL, scheme: String) -> Int? {
        if let port = url.port { return port }
        switch scheme {
        case "http", "ws": return 80
        case "https", "wss": return 443
        default: return nil
        }
    }
}

public enum HttpProbe {
    public static func normalizedHeaders(_ http: HTTPURLResponse) -> [String: String] {
        var out: [String: String] = [:]
        for (key, value) in http.allHeaderFields {
            let k = (key as? String ?? String(describing: key)).lowercased()
            let v = value as? String ?? String(describing: value)
            out[k] = v
        }
        return out
    }

    public static func contentLength(_ headers: [String: String]) -> Int64? {
        guard let raw = headers["content-length"], let n = Int64(raw.trimmingCharacters(in: .whitespaces)) else { return nil }
        return n
    }

    public static func acceptsRanges(_ headers: [String: String]) -> Bool {
        guard let v = headers["accept-ranges"] else { return false }
        return v.lowercased().contains("bytes")
    }

    /// 响应正文是否为未压缩的原始内容。我们只按偏移写盘，任何压缩编码（gzip/deflate/br 等）都会让
    /// Content-Length 与系统解压后的字节数对不上，必须拒绝而不是写入可能截断的文件。
    public static func isIdentityEncoded(_ headers: [String: String]) -> Bool {
        guard let raw = headers["content-encoding"] else { return true }
        let codings = raw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }.filter { !$0.isEmpty }
        return codings.allSatisfy { $0 == "identity" }
    }

    public static func probeHeaders(_ request: URLRequest, timeoutSeconds: TimeInterval = 20) async throws -> ProbeResult {
        try await probeHeaders(request, timeoutSeconds: timeoutSeconds, ct: nil)
    }

    /// 带取消令牌的探测：ct 或 Task 取消时立刻 cancel 在途任务并抛 cancelled。
    static func probeHeaders(_ request: URLRequest, timeoutSeconds: TimeInterval,
                             ct: CancellationToken?) async throws -> ProbeResult {
        if let ct, ct.isCancellationRequested || Task.isCancelled { throw KokonaError.cancelled }
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = timeoutSeconds
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        let delegate = HeaderOnlyDelegate()
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        let canceller = ProbeTaskCanceller()
        let observer = ct?.addCancelObserver { canceller.cancel() } ?? 0
        defer {
            session.finishTasksAndInvalidate()
            if let ct { ct.removeCancelObserver(observer) }
        }

        do {
            let result: ProbeResult = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { cont in
                    delegate.attach(continuation: cont,
                                    onResponse: { response in
                                        guard let http = response as? HTTPURLResponse else {
                                            delegate.resumeOnce(ProbeResult(statusCode: 0))
                                            return
                                        }
                                        var r = ProbeResult(statusCode: http.statusCode)
                                        r.headers = normalizedHeaders(http)
                                        r.contentLength = contentLength(r.headers)
                                        r.acceptsRanges = acceptsRanges(r.headers)
                                        r.etag = r.headers["etag"]
                                        r.lastModified = r.headers["last-modified"]
                                        r.contentDisposition = r.headers["content-disposition"]
                                        r.httpVersion = "\(http.versionString ?? "")"
                                        r.finalURL = http.url?.absoluteString ?? request.url?.absoluteString ?? ""
                                        r.redirects = delegate.currentRedirects()
                                        delegate.resumeOnce(r)
                                    },
                                    onComplete: { error in
                                        if let error, error as? URLError != nil {
                                            // 取消导致的 URLError.cancelled 不算失败（已 resume 时不会走到这里）
                                        }
                                    })
                    let task = session.dataTask(with: request)
                    canceller.attach(task)
                    task.resume()
                }
            } onCancel: {
                canceller.cancel()
            }
            return result
        } catch let e as URLError where e.code == .cancelled {
            throw KokonaError.cancelled
        } catch {
            if let ct, ct.isCancellationRequested || Task.isCancelled { throw KokonaError.cancelled }
            throw error
        }
    }
}

private extension HTTPURLResponse {
    var versionString: String {
        // HTTPURLResponse 不直接暴露版本，这里固定返回 1.1
        return "1.1"
    }
}
