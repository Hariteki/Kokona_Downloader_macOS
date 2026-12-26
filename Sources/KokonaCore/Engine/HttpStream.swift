import Foundation

/// 正文交接状态：解耦 URLSession 回调和消费者，并做背压。待消费字节超过高水位就挂起任务，
/// 回落到低水位再恢复；提前结束则取消任务，避免内存随文件大小无界增长。
final class StreamState: @unchecked Sendable {
    static let highWaterBytes = 1 << 20
    static let lowWaterBytes = 512 << 10

    private let lock = NSLock()
    private var pending: [Data] = []
    private var pendingBytes = 0
    private var waiter: CheckedContinuation<Data?, Never>?
    private var streamFinished = false
    private var taskCompleted = false
    private var suspended = false
    private var task: URLSessionDataTask?

    private var _completionError: Error?
    private var _statusCode = 0
    private var _headers: [String: String] = [:]
    private var responseCont: CheckedContinuation<HTTPURLResponse, Error>?
    private var responseResumed = false

    var statusCode: Int {
        lock.lock(); defer { lock.unlock() }
        return _statusCode
    }

    var headers: [String: String] {
        lock.lock(); defer { lock.unlock() }
        return _headers
    }

    var completionError: Error? {
        lock.lock(); defer { lock.unlock() }
        return _completionError
    }

    func attach(task: URLSessionDataTask) {
        lock.lock()
        self.task = task
        lock.unlock()
    }

    func attachResponse(_ continuation: CheckedContinuation<HTTPURLResponse, Error>) {
        lock.lock()
        responseCont = continuation
        lock.unlock()
    }

    func responseReceived(_ http: HTTPURLResponse) -> CheckedContinuation<HTTPURLResponse, Error>? {
        lock.lock()
        _statusCode = http.statusCode
        _headers = HttpProbe.normalizedHeaders(http)
        let c = responseResumed ? nil : responseCont
        responseCont = nil
        responseResumed = true
        lock.unlock()
        return c
    }

    func responseFailed() -> CheckedContinuation<HTTPURLResponse, Error>? {
        lock.lock()
        let c = responseResumed ? nil : responseCont
        responseCont = nil
        responseResumed = true
        lock.unlock()
        return c
    }

    /// 收到正文块：优先直接交给等待中的消费者，否则入队，超过高水位时挂起任务。
    func receive(_ data: Data) {
        lock.lock()
        if streamFinished || taskCompleted {
            lock.unlock()
            return
        }
        if let w = waiter {
            waiter = nil
            lock.unlock()
            w.resume(returning: data)
            return
        }
        pending.append(data)
        pendingBytes += data.count
        if pendingBytes >= StreamState.highWaterBytes && !suspended {
            suspended = true
            task?.suspend()
        }
        lock.unlock()
    }

    /// 取下一块正文，队列为空且流未结束时挂起等待；消费到低水位以下就恢复被挂起的任务。
    func next() async -> Data? {
        await withCheckedContinuation { (cont: CheckedContinuation<Data?, Never>) in
            lock.lock()
            if !pending.isEmpty {
                let data = pending.removeFirst()
                pendingBytes -= data.count
                if suspended && pendingBytes <= StreamState.lowWaterBytes && !taskCompleted {
                    suspended = false
                    task?.resume()
                }
                lock.unlock()
                cont.resume(returning: data)
                return
            }
            if streamFinished || taskCompleted {
                lock.unlock()
                cont.resume(returning: nil)
                return
            }
            waiter = cont
            lock.unlock()
        }
    }

    /// 任务结束：保留尚未消费的已收数据，让消费者先消费完再返回 nil。
    func didComplete(error: Error?) -> (waiter: CheckedContinuation<Data?, Never>?,
                                         response: CheckedContinuation<HTTPURLResponse, Error>?) {
        lock.lock()
        _completionError = error
        taskCompleted = true
        streamFinished = true
        // 取消时丢弃未消费的缓冲并立刻结束流；正常 EOF 或断流则保留已收数据
        if let ns = error as NSError?, ns.domain == NSURLErrorDomain, ns.code == NSURLErrorCancelled {
            pending.removeAll()
            pendingBytes = 0
        }
        let w = waiter
        waiter = nil
        suspended = false
        let c = responseResumed ? nil : responseCont
        responseCont = nil
        responseResumed = true
        lock.unlock()
        return (w, c)
    }

    func terminate() {
        lock.lock()
        if streamFinished {
            lock.unlock()
            return
        }
        streamFinished = true
        let w = waiter
        waiter = nil
        pending.removeAll()
        pendingBytes = 0
        if suspended {
            suspended = false
            task?.resume()
        }
        if !taskCompleted {
            task?.cancel()
        }
        lock.unlock()
        w?.resume(returning: nil)
    }
}

/// 流式下载会话：用 URLSessionDataDelegate 拿响应头和逐块正文。
final class StreamDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    let state: StreamState
    public let stream: AsyncStream<Data>

    public override init() {
        let st = StreamState()
        state = st
        stream = AsyncStream(unfolding: { await st.next() }, onCancel: { st.terminate() })
        super.init()
    }

    public func attachResponse(_ continuation: CheckedContinuation<HTTPURLResponse, Error>) {
        state.attachResponse(continuation)
    }

    public func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                           didReceive response: URLResponse,
                           completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse else {
            completionHandler(.cancel)
            if let c = state.responseFailed() {
                c.resume(throwing: KokonaError.http("非 HTTP 响应"))
            }
            return
        }
        if let c = state.responseReceived(http) {
            c.resume(returning: http)
        }
        completionHandler(.allow)
    }

    public func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        state.receive(data)
    }

    /// 真正下载（分段、未知长度、续传）也跟随重定向：跨源跳剥离 Cookie/Authorization，避免凭据泄露。
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(RedirectHeaderPolicy.sanitize(request, origin: task.originalRequest?.url))
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let done = state.didComplete(error: error)
        done.waiter?.resume(returning: nil)
        if let c = done.response {
            c.resume(throwing: error ?? KokonaError.io("连接未返回响应"))
        }
    }

    var completionError: Error? { state.completionError }
    var statusCode: Int { state.statusCode }
    var headers: [String: String] { state.headers }
}

public final class StreamingSession: @unchecked Sendable {
    let delegate: StreamDelegate
    public let response: HTTPURLResponse
    private let task: URLSessionDataTask
    private let session: URLSession
    private let lock = NSLock()
    private var finished = false

    init(delegate: StreamDelegate, response: HTTPURLResponse, task: URLSessionDataTask, session: URLSession) {
        self.delegate = delegate
        self.response = response
        self.task = task
        self.session = session
    }

    public var statusCode: Int { response.statusCode }
    public var completionError: Error? { delegate.completionError }
    public var headers: [String: String] { delegate.headers }
    public var stream: AsyncStream<Data> { delegate.stream }

    public func cancel() { task.cancel() }

    public func finish() {
        lock.lock()
        if finished { lock.unlock(); return }
        finished = true
        lock.unlock()
        // 提前结束时取消任务，避免继续收包占用带宽和内存
        delegate.state.terminate()
        session.finishTasksAndInvalidate()
    }
}

public func openStream(_ request: URLRequest, timeoutSeconds: TimeInterval = 60) async throws -> StreamingSession {
    try await openStream(request, timeoutSeconds: timeoutSeconds, ct: CancellationToken())
}

/// 可取消版本：等响应头阶段也响应 ct（暂停/删除/退出不用等 60 秒超时），失败路径都会取消任务并使会话失效。
func openStream(_ request: URLRequest, timeoutSeconds: TimeInterval = 60,
                ct: CancellationToken) async throws -> StreamingSession {
    if ct.isCancellationRequested { throw KokonaError.cancelled }
    let config = URLSessionConfiguration.default
    config.timeoutIntervalForRequest = timeoutSeconds
    config.httpShouldSetCookies = false
    config.httpCookieAcceptPolicy = .never
    let delegate = StreamDelegate()
    let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
    let task = session.dataTask(with: request)
    delegate.state.attach(task: task)
    let observerId = ct.addCancelObserver {
        delegate.state.terminate()
    }
    defer { ct.removeCancelObserver(observerId) }
    let http: HTTPURLResponse
    do {
        http = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<HTTPURLResponse, Error>) in
            delegate.attachResponse(cont)
            task.resume()
        }
    } catch {
        task.cancel()
        delegate.state.terminate()
        session.finishTasksAndInvalidate()
        if ct.isCancellationRequested { throw KokonaError.cancelled }
        throw error
    }
    if ct.isCancellationRequested {
        task.cancel()
        delegate.state.terminate()
        session.finishTasksAndInvalidate()
        throw KokonaError.cancelled
    }
    return StreamingSession(delegate: delegate, response: http, task: task, session: session)
}
