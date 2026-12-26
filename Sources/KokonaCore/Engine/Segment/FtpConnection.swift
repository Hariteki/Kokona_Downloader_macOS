import Foundation
import Network

/// 最小 FTP 客户端：只实现分段下载用的几个动词。
/// FTP 没有 Range，用 REST（设偏移）+ RETR 代替；每条连接一条控制连接，取够本段字节就断开。
public struct FtpException: Error, Sendable, LocalizedError {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

/// 保证 continuation 只恢复一次（超时定时器与连接回调会并发竞争）。
private final class FtpOnceResume<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?

    init(_ continuation: CheckedContinuation<T, Error>) {
        self.continuation = continuation
    }

    func take() -> CheckedContinuation<T, Error>? {
        lock.lock()
        defer { lock.unlock() }
        let c = continuation
        continuation = nil
        return c
    }
}

/// 超时任务句柄，包一层 Sendable 便于在连接回调里取消；已开始执行的超时由 FtpOnceResume 兜底只恢复一次。
private final class FtpTimeoutHandle: @unchecked Sendable {
    private let lock = NSLock()
    private var work: DispatchWorkItem?

    init(_ work: DispatchWorkItem) {
        self.work = work
    }

    func cancel() {
        lock.lock()
        let w = work
        work = nil
        lock.unlock()
        w?.cancel()
    }
}

private func scheduleFtpTimeout<T>(on queue: DispatchQueue, after seconds: TimeInterval,
                                   once: FtpOnceResume<T>, connection: NWConnection,
                                   message: String) -> FtpTimeoutHandle {
    let work = DispatchWorkItem {
        if let cont = once.take() {
            connection.cancel()
            cont.resume(throwing: FtpException(message))
        }
    }
    queue.asyncAfter(deadline: .now() + seconds, execute: work)
    return FtpTimeoutHandle(work)
}

public final class FtpConnection: @unchecked Sendable {
    private let control: NWConnection
    private let queue: DispatchQueue
    private let controlHost: String
    private var buffer: [UInt8] = []
    private var bufPos = 0
    private var closed = false

    private static let defaultControlTimeoutSeconds: TimeInterval = 15
    nonisolated(unsafe) static var testControlTimeoutSeconds: TimeInterval?

    private static var controlTimeoutSeconds: TimeInterval {
        testControlTimeoutSeconds ?? defaultControlTimeoutSeconds
    }

    private init(control: NWConnection, queue: DispatchQueue, controlHost: String) {
        self.control = control
        self.queue = queue
        self.controlHost = controlHost
    }


    /// 连接并握手（220 → USER/PASS → TYPE I）。
    public static func connect(uri: URL, ct: CancellationToken = CancellationToken()) async throws -> FtpConnection {
        let host = uri.host ?? ""
        let rawPort = uri.port ?? 21
        guard !host.isEmpty else { throw FtpException("FTP 地址缺少主机") }
        guard rawPort >= 1, rawPort <= 65535, let port = UInt16(exactly: rawPort),
              let endpointPort = NWEndpoint.Port(rawValue: port) else {
            throw FtpException("FTP 端口无效: \(rawPort)")
        }
        let queue = DispatchQueue(label: "ftp.control")
        let conn = NWConnection(host: NWEndpoint.Host(host), port: endpointPort, using: .tcp)
        ct.onCancel { conn.cancel() }
        conn.start(queue: queue)
        let c = FtpConnection(control: conn, queue: queue, controlHost: host)

        do {
            let timeout = controlTimeoutSeconds
            let (code, text) = try await c.readResponse(ct, deadline: DispatchTime.now() + timeout)
            if code != 220 { throw FtpException("FTP 握手失败: \(code) \(text)") }

            // URL.user/password 已由 Foundation 解码一次，不能再解；换行/NUL 拼进命令会被当成额外命令执行，必须拒绝。
            let user = uri.user ?? "anonymous"
            let pass = uri.password ?? "anonymous@"
            guard !FtpConnection.containsIllegalCommandChar(user) else {
                throw FtpException("FTP 用户名包含非法字符")
            }
            guard !FtpConnection.containsIllegalCommandChar(pass) else {
                throw FtpException("FTP 密码包含非法字符")
            }
            var code2 = try await c.sendCommand("USER \(user)", ct).code
            if code2 == 331 {
                code2 = try await c.sendCommand("PASS \(pass)", ct).code
            }
            if code2 != 230 && code2 != 202 { throw FtpException("FTP 登录失败: \(code2)") }

            // 二进制模式：分段偏移依赖字节精确，ASCII 模式会被行尾转换破坏
            _ = try await c.sendCommand("TYPE I", ct)
            return c
        } catch {
            conn.cancel()
            throw error
        }
    }

    /// 返回文件字节数；服务器不支持时抛错。
    public func size(path: String, ct: CancellationToken = CancellationToken()) async throws -> Int64 {
        let (code, text) = try await sendCommand("SIZE \(path)", ct)
        if code != 213 { throw FtpException("SIZE 不支持: \(code) \(text)") }
        let digits = text.trimmingCharacters(in: .whitespaces)
        guard let size = Int64(digits) else { throw FtpException("SIZE 返回值无法解析: \(text)") }
        return size
    }

    /// REST 设偏移 + RETR 取数据，返回数据连接。
    public func openRead(path: String, offset: Int64, ct: CancellationToken = CancellationToken()) async throws -> FtpDataConnection {
        let (pasvCode, pasvText) = try await sendCommand("PASV", ct)
        if pasvCode != 227 { throw FtpException("PASV 失败: \(pasvCode) \(pasvText)") }
        var (host, port) = try FtpConnection.parsePasv(pasvText)
        // 不信任 PASV 回报的主机，一律连控制连接的对端地址（防 SSRF / 数据被导向第三方）。
        host = FtpConnection.resolveDataHost(host, controlHost: controlHost)
        guard port >= 1, port <= 65535, let dataPort = UInt16(exactly: port),
              let endpointPort = NWEndpoint.Port(rawValue: dataPort) else {
            throw FtpException("PASV 端口无效: \(port)")
        }

        let data = NWConnection(host: NWEndpoint.Host(host), port: endpointPort, using: .tcp)
        data.start(queue: queue)

        do {
            if offset > 0 {
                let (restCode, restText) = try await sendCommand("REST \(offset)", ct)
                if restCode != 350 { throw FtpException("REST 失败: \(restCode) \(restText)") }
            }
            let (retrCode, retrText) = try await sendCommand("RETR \(path)", ct)
            if retrCode != 125 && retrCode != 150 {
                throw FtpException("RETR 失败: \(retrCode) \(retrText)")
            }
        } catch {
            data.cancel()
            throw error
        }
        return FtpDataConnection(conn: data, queue: queue, ct: ct)
    }

    /// 数据连接一律走控制连接的对端地址：PASV 里的主机由服务器控制，信它会被引去连内网或第三方（盲 SSRF）；对端地址为空时才退回 pasvHost。
    public static func resolveDataHost(_ pasvHost: String, controlHost: String) -> String {
        if controlHost.isEmpty { return pasvHost }
        return controlHost
    }

    public static func parsePasv(_ text: String) throws -> (host: String, port: Int) {
        guard let l = text.firstIndex(of: "("), let r = text.firstIndex(of: ")"), r > l else {
            throw FtpException("PASV 响应无法解析: \(text)")
        }
        let inner = text[text.index(after: l)..<r]
        let parts = inner.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count >= 6 else { throw FtpException("PASV 响应字段不足: \(text)") }
        var octets: [Int] = []
        for i in 0..<4 {
            guard let v = Int(parts[i]), v >= 0, v <= 255 else {
                throw FtpException("PASV 主机地址无效: \(text)")
            }
            octets.append(v)
        }
        guard let p1 = Int(parts[4]), let p2 = Int(parts[5]),
              p1 >= 0, p1 <= 255, p2 >= 0, p2 <= 255 else {
            throw FtpException("PASV 端口无效: \(text)")
        }
        let port = p1 * 256 + p2
        guard port >= 1, port <= 65535 else {
            throw FtpException("PASV 端口超出范围: \(text)")
        }
        let host = octets.map(String.init).joined(separator: ".")
        return (host, port)
    }

    /// 参数里混入 \r、\n、\0 会被服务器拆成额外命令（命令注入），必须拒绝。
    private static func containsIllegalCommandChar(_ text: String) -> Bool {
        text.utf8.contains { $0 == 0x0D || $0 == 0x0A || $0 == 0x00 }
    }

    private func sendCommand(_ command: String, _ ct: CancellationToken) async throws -> (code: Int, text: String) {
        guard !FtpConnection.containsIllegalCommandChar(command) else {
            throw FtpException("FTP 命令包含非法字符")
        }
        let bytes = Data((command + "\r\n").utf8)
        let deadline = DispatchTime.now() + FtpConnection.controlTimeoutSeconds
        try await send(bytes, ct, deadline: deadline)
        return try await readResponse(ct, deadline: deadline)
    }

    private func send(_ data: Data, _ ct: CancellationToken, deadline: DispatchTime) async throws {
        guard !ct.isCancellationRequested else { throw KokonaError.cancelled }
        let remaining = FtpConnection.remainingSeconds(until: deadline)
        guard remaining > 0 else {
            control.cancel()
            throw FtpException("FTP 控制连接超时")
        }
        let conn = control
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let once = FtpOnceResume<Void>(cont)
            let timeoutWork = scheduleFtpTimeout(on: queue, after: remaining, once: once,
                                                 connection: conn, message: "FTP 控制连接超时")
            conn.send(content: data, completion: .contentProcessed { error in
                timeoutWork.cancel()
                guard let c = once.take() else { return }
                if ct.isCancellationRequested { c.resume(throwing: KokonaError.cancelled); return }
                if let error { c.resume(throwing: error); return }
                c.resume()
            })
        }
    }

    private func readResponse(_ ct: CancellationToken, deadline: DispatchTime) async throws -> (code: Int, text: String) {
        while true {
            guard !ct.isCancellationRequested else { throw KokonaError.cancelled }
            guard let line = try await readLine(ct, deadline: deadline) else { throw FtpException("FTP 控制连接被关闭") }
            if line.count < 3 { continue }
            // 多行响应：状态码后紧跟 '-'，后续行继续读
            if line.count > 3 && line[line.index(line.startIndex, offsetBy: 3)] == "-" { continue }
            if let code = Int(line.prefix(3)) {
                let text = line.count > 4 ? String(line.dropFirst(4)) : ""
                return (code, text)
            }
            return (0, line)
        }
    }

    private func readLine(_ ct: CancellationToken, deadline: DispatchTime) async throws -> String? {
        var sb: [UInt8] = []
        while true {
            if bufPos >= buffer.count {
                guard !ct.isCancellationRequested else { throw KokonaError.cancelled }
                let chunk = try await receiveOnce(ct, deadline: deadline)
                if chunk.isEmpty { return sb.isEmpty ? nil : String(decoding: sb, as: UTF8.self) }
                buffer = chunk
                bufPos = 0
            }
            let b = buffer[bufPos]
            bufPos += 1
            if b == 0x0A {
                if !sb.isEmpty && sb.last == 0x0D { sb.removeLast() }
                return String(decoding: sb, as: UTF8.self)
            }
            sb.append(b)
            if sb.count > 8192 { return String(decoding: sb, as: UTF8.self) }
        }
    }

    private func receiveOnce(_ ct: CancellationToken, deadline: DispatchTime) async throws -> [UInt8] {
        let remaining = FtpConnection.remainingSeconds(until: deadline)
        guard remaining > 0 else {
            control.cancel()
            throw FtpException("FTP 控制连接超时")
        }
        let conn = control
        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<[UInt8], Error>) in
            let once = FtpOnceResume<[UInt8]>(cont)
            let timeoutWork = scheduleFtpTimeout(on: queue, after: remaining, once: once,
                                                 connection: conn, message: "FTP 控制连接超时")
            conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, isComplete, error in
                timeoutWork.cancel()
                guard let c = once.take() else { return }
                if ct.isCancellationRequested { c.resume(throwing: KokonaError.cancelled); return }
                if let error { c.resume(throwing: error); return }
                if let data, !data.isEmpty { c.resume(returning: Array(data)); return }
                if isComplete { c.resume(returning: []); return }
                c.resume(returning: [])
            }
        }
    }

    private static func remainingSeconds(until deadline: DispatchTime) -> TimeInterval {
        let now = DispatchTime.now().uptimeNanoseconds
        let end = deadline.uptimeNanoseconds
        guard end > now else { return 0 }
        return Double(end - now) / 1_000_000_000
    }

    public func dispose() {
        closed = true
        control.cancel()
    }
}

/// FTP 数据连接：按块读取，直到取够本段字节数或 EOF。
public final class FtpDataConnection: @unchecked Sendable {
    private let conn: NWConnection
    private let queue: DispatchQueue
    private var closed = false

    private static let defaultDataTimeoutSeconds: TimeInterval = 30
    nonisolated(unsafe) static var testDataTimeoutSeconds: TimeInterval?

    private static var dataTimeoutSeconds: TimeInterval {
        testDataTimeoutSeconds ?? defaultDataTimeoutSeconds
    }

    init(conn: NWConnection, queue: DispatchQueue, ct: CancellationToken) {
        self.conn = conn
        self.queue = queue
        ct.onCancel { [conn] in conn.cancel() }
    }

    /// 读一块数据，nil 表示 EOF。
    public func readChunk(_ ct: CancellationToken = CancellationToken()) async throws -> [UInt8]? {
        guard !ct.isCancellationRequested else { throw KokonaError.cancelled }
        let conn = self.conn
        let timeout = FtpDataConnection.dataTimeoutSeconds
        let result: ([UInt8]?, Bool) = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<([UInt8]?, Bool), Error>) in
            let once = FtpOnceResume<([UInt8]?, Bool)>(cont)
            let timeoutWork = scheduleFtpTimeout(on: queue, after: timeout, once: once,
                                                 connection: conn, message: "FTP 数据连接超时")
            conn.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { data, _, isComplete, error in
                timeoutWork.cancel()
                guard let c = once.take() else { return }
                if ct.isCancellationRequested { c.resume(throwing: KokonaError.cancelled); return }
                if let error { c.resume(throwing: error); return }
                if let data, !data.isEmpty { c.resume(returning: (Array(data), isComplete)); return }
                c.resume(returning: (nil, true))
            }
        }
        if let chunk = result.0 { return chunk }
        return nil
    }

    public func cancel() {
        closed = true
        conn.cancel()
    }

    public func dispose() { cancel() }
}
