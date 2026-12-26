import XCTest
import Network
@testable import KokonaCore

/// FTP 控制/数据连接的超时与取消测试：服务器卡住时，超时能打断等待，取消能立刻中止连接。
final class FtpTimeoutTests: XCTestCase {

    override func tearDown() {
        FtpConnection.testControlTimeoutSeconds = nil
        FtpDataConnection.testDataTimeoutSeconds = nil
        super.tearDown()
    }

    // MARK: - 挂起 FTP 服务器

    enum StallMode {
        /// 接受 TCP 后什么都不发（不返回 220）。
        case silent
        /// 220 / USER / PASS / TYPE 正常，收到 SIZE 不回应。
        case stallOnSize
        /// 控制通道完整走到 150，数据连接接受后不发送任何字节。
        case stallOnData
    }

    final class StallingFtpServer: @unchecked Sendable {
        private let listener: NWListener
        private let queue = DispatchQueue(label: "stallftp")
        private let mode: StallMode
        private let lock = NSLock()
        private var connections: [NWConnection] = []
        private var dataListeners: [NWListener] = []
        private var dataConnections: [NWConnection] = []
        private var lineBufs: [ObjectIdentifier: [UInt8]] = [:]
        public private(set) var port = 0

        init(mode: StallMode) throws {
            self.mode = mode
            let l = try NWListener(using: .tcp, on: NWEndpoint.Port(rawValue: 0)!)
            self.listener = l
            l.newConnectionHandler = { [weak self] conn in self?.handleControl(conn) }
            let sem = DispatchSemaphore(value: 0)
            l.stateUpdateHandler = { state in
                if case .ready = state {
                    self.port = Int(l.port?.rawValue ?? 0)
                    sem.signal()
                }
            }
            l.start(queue: queue)
            _ = sem.wait(timeout: .now() + 3)
            guard port > 0 else { throw KokonaError.io("挂起 FTP 测试服务器未能启动") }
        }

        func dispose() {
            listener.cancel()
            lock.lock()
            let cs = connections
            let dls = dataListeners
            let dcs = dataConnections
            connections = []
            dataListeners = []
            dataConnections = []
            lineBufs = [:]
            lock.unlock()
            for c in cs { c.cancel() }
            for l in dls { l.cancel() }
            for c in dcs { c.cancel() }
        }

        private func handleControl(_ conn: NWConnection) {
            lock.lock(); connections.append(conn); lock.unlock()
            conn.start(queue: queue)
            if mode == .silent {
                conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { _, _, _, _ in }
                return
            }
            send(conn, "220 StallFTP ready\r\n")
            readLine(conn)
        }

        private func send(_ conn: NWConnection, _ text: String) {
            conn.send(content: Data(text.utf8), completion: .contentProcessed { _ in })
        }

        private func readLine(_ conn: NWConnection) {
            conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, isComplete, error in
                guard let self else { conn.cancel(); return }
                if let data, !data.isEmpty {
                    let id = ObjectIdentifier(conn)
                    self.lock.lock()
                    var buf = self.lineBufs[id] ?? []
                    self.lock.unlock()
                    var lines: [String] = []
                    for b in data {
                        if b == 0x0A {
                            var line = String(decoding: buf, as: UTF8.self)
                            if line.hasSuffix("\r") { line.removeLast() }
                            lines.append(line)
                            buf = []
                        } else {
                            buf.append(b)
                        }
                    }
                    self.lock.lock(); self.lineBufs[id] = buf; self.lock.unlock()
                    for line in lines { self.processLine(line, conn) }
                }
                if error != nil || isComplete {
                    conn.cancel()
                    return
                }
                self.readLine(conn)
            }
        }

        private func processLine(_ line: String, _ conn: NWConnection) {
            let parts = line.split(separator: " ", maxSplits: 1)
            let cmd = String(parts.first ?? "").uppercased()
            switch cmd {
            case "USER": send(conn, "331 need password\r\n")
            case "PASS": send(conn, "230 logged in\r\n")
            case "TYPE": send(conn, "200 type set\r\n")
            case "SIZE":
                if mode == .stallOnSize { return }
                send(conn, "213 1048576\r\n")
            case "PASV":
                do {
                    let dl = try NWListener(using: .tcp, on: NWEndpoint.Port(rawValue: 0)!)
                    dl.newConnectionHandler = { [weak self] dataConn in
                        guard let self else { dataConn.cancel(); return }
                        self.lock.lock(); self.dataConnections.append(dataConn); self.lock.unlock()
                        dataConn.start(queue: self.queue)
                        dataConn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { _, _, _, _ in }
                    }
                    dl.stateUpdateHandler = { [weak self] st in
                        guard let self, case .ready = st, let p = dl.port?.rawValue else { return }
                        self.lock.lock(); self.dataListeners.append(dl); self.lock.unlock()
                        self.send(conn, "227 Entering Passive Mode (127,0,0,1,\(p / 256),\(p % 256))\r\n")
                    }
                    dl.start(queue: queue)
                } catch {
                    send(conn, "425 no PASV\r\n")
                }
            case "REST": send(conn, "350 restarting\r\n")
            case "RETR": send(conn, "150 opening data connection\r\n")
            case "QUIT":
                send(conn, "221 bye\r\n")
                conn.cancel()
            default:
                send(conn, "502 not implemented\r\n")
            }
        }
    }

    // MARK: - 有界等待辅助

    private final class WaitOnce<T: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<T?, Never>?

        init(_ continuation: CheckedContinuation<T?, Never>) {
            self.continuation = continuation
        }

        func finish(_ value: T?) {
            lock.lock()
            let c = continuation
            continuation = nil
            lock.unlock()
            c?.resume(returning: value)
        }
    }

    private func startTask<T: Sendable>(_ operation: @escaping @Sendable () async throws -> T) -> Task<T, Error> {
        Task { try await operation() }
    }

    private func waitForResult<T: Sendable>(_ task: Task<T, Error>, timeout: TimeInterval) async -> Result<T, Error>? {
        await withCheckedContinuation { (cont: CheckedContinuation<Result<T, Error>?, Never>) in
            let once = WaitOnce<Result<T, Error>>(cont)
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { once.finish(nil) }
            Task {
                do { once.finish(.success(try await task.value)) }
                catch { once.finish(.failure(error)) }
            }
        }
    }

    private func elapsedText(_ seconds: TimeInterval) -> String {
        String(format: "%.2fs", seconds)
    }

    // MARK: - 用例

    /// 服务器不返回 220：connect 必须在超时范围内抛错。
    func testConnectTimesOutWhenServerNeverSendsGreeting() async throws {
        FtpConnection.testControlTimeoutSeconds = 1
        defer { FtpConnection.testControlTimeoutSeconds = nil }
        let server = try StallingFtpServer(mode: .silent)
        defer { server.dispose() }
        let uri = try XCTUnwrap(URL(string: "ftp://127.0.0.1:\(server.port)/a.bin"))

        let start = Date()
        let task = startTask { () -> Void in
            let c = try await FtpConnection.connect(uri: uri)
            c.dispose()
        }
        guard let result = await waitForResult(task, timeout: 3) else {
            XCTFail("connect 在 3 秒内未返回（控制连接握手无超时）")
            return
        }
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertLessThanOrEqual(elapsed, 3, "connect 应在 ≤3 秒内超时返回，实际耗时 \(elapsedText(elapsed))")
        switch result {
        case .success:
            XCTFail("挂起服务器下 connect 不应成功")
        case .failure(let error):
            if case KokonaError.cancelled = error {
                XCTFail("应抛超时错误而非 cancelled")
            }
            XCTAssertTrue(error.localizedDescription.contains("超时"),
                          "错误信息应含超时语义，实际: \(error.localizedDescription)")
        }
    }

    /// 握手中途取消令牌：必须 ≤2 秒返回 cancelled。
    func testConnectCancelledByTokenInterruptsPendingReceive() async throws {
        let server = try StallingFtpServer(mode: .silent)
        defer { server.dispose() }
        let uri = try XCTUnwrap(URL(string: "ftp://127.0.0.1:\(server.port)/cancel.bin"))
        let ct = CancellationToken()

        let task = startTask { () -> Void in
            let c = try await FtpConnection.connect(uri: uri, ct: ct)
            c.dispose()
        }
        try await Task.sleep(nanoseconds: 300_000_000)
        let cancelAt = Date()
        ct.cancel()
        guard let result = await waitForResult(task, timeout: 2) else {
            XCTFail("取消后 2 秒内 connect 未返回（控制连接未注册取消）")
            return
        }
        let elapsed = Date().timeIntervalSince(cancelAt)
        XCTAssertLessThanOrEqual(elapsed, 2, "取消后应在 ≤2 秒内返回，实际耗时 \(elapsedText(elapsed))")
        switch result {
        case .success:
            XCTFail("取消后 connect 不应成功")
        case .failure(let error):
            if case KokonaError.cancelled = error {
            } else {
                XCTFail("应抛 KokonaError.cancelled，实际: \(error)")
            }
        }
    }

    /// 服务器对 SIZE 不回应：size 必须在超时范围内抛错。
    func testSizeTimeoutWhenServerStallsAfterLogin() async throws {
        FtpConnection.testControlTimeoutSeconds = 1
        defer { FtpConnection.testControlTimeoutSeconds = nil }
        let server = try StallingFtpServer(mode: .stallOnSize)
        defer { server.dispose() }
        let uri = try XCTUnwrap(URL(string: "ftp://127.0.0.1:\(server.port)/s.bin"))

        let task = startTask { () -> Int64 in
            let c = try await FtpConnection.connect(uri: uri)
            defer { c.dispose() }
            return try await c.size(path: "/s.bin")
        }
        let start = Date()
        guard let result = await waitForResult(task, timeout: 3) else {
            XCTFail("SIZE 在 3 秒内未返回（控制命令无超时）")
            return
        }
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertLessThanOrEqual(elapsed, 3, "SIZE 应在 ≤3 秒内超时返回，实际耗时 \(elapsedText(elapsed))")
        switch result {
        case .success:
            XCTFail("服务器不回应 SIZE 时不应成功")
        case .failure(let error):
            if case KokonaError.cancelled = error {
                XCTFail("应抛超时错误而非 cancelled")
            }
            XCTAssertTrue(error.localizedDescription.contains("超时"),
                          "错误信息应含超时语义，实际: \(error.localizedDescription)")
        }
    }

    /// 数据连接：取消 ≤1 秒打断 readChunk，单次读超时 ≤3 秒抛错。
    func testDataReadChunkObservesCancellationAndTimeout() async throws {
        do {
            let server = try StallingFtpServer(mode: .stallOnData)
            defer { server.dispose() }
            let uri = try XCTUnwrap(URL(string: "ftp://127.0.0.1:\(server.port)/d.bin"))
            let ct = CancellationToken()
            let conn = try await FtpConnection.connect(uri: uri, ct: ct)
            defer { conn.dispose() }
            let data = try await conn.openRead(path: "/d.bin", offset: 0, ct: ct)
            defer { data.dispose() }

            let task = startTask { () -> [UInt8]? in try await data.readChunk(ct) }
            try await Task.sleep(nanoseconds: 300_000_000)
            let cancelAt = Date()
            ct.cancel()
            guard let result = await waitForResult(task, timeout: 1) else {
                XCTFail("取消后 1 秒内 readChunk 未返回（数据连接未注册取消）")
                return
            }
            let elapsed = Date().timeIntervalSince(cancelAt)
            XCTAssertLessThanOrEqual(elapsed, 1, "取消后 readChunk 应在 ≤1 秒返回，实际耗时 \(elapsedText(elapsed))")
            switch result {
            case .success:
                XCTFail("取消后 readChunk 不应成功")
            case .failure(let error):
                if case KokonaError.cancelled = error {
                } else {
                    XCTFail("应抛 KokonaError.cancelled，实际: \(error)")
                }
            }
        }

        do {
            FtpDataConnection.testDataTimeoutSeconds = 1
            defer { FtpDataConnection.testDataTimeoutSeconds = nil }
            let server = try StallingFtpServer(mode: .stallOnData)
            defer { server.dispose() }
            let uri = try XCTUnwrap(URL(string: "ftp://127.0.0.1:\(server.port)/d2.bin"))
            let ct = CancellationToken()
            let conn = try await FtpConnection.connect(uri: uri, ct: ct)
            defer { conn.dispose() }
            let data = try await conn.openRead(path: "/d2.bin", offset: 0, ct: ct)
            defer { data.dispose() }

            let start = Date()
            let task = startTask { () -> [UInt8]? in try await data.readChunk(ct) }
            guard let result = await waitForResult(task, timeout: 3) else {
                XCTFail("数据读取在 3 秒内未返回（数据连接无读超时）")
                return
            }
            let elapsed = Date().timeIntervalSince(start)
            XCTAssertLessThanOrEqual(elapsed, 3, "readChunk 应在 ≤3 秒内超时返回，实际耗时 \(elapsedText(elapsed))")
            switch result {
            case .success:
                XCTFail("服务器不发送数据时 readChunk 不应成功")
            case .failure(let error):
                if case KokonaError.cancelled = error {
                    XCTFail("未取消时应抛超时错误而非 cancelled")
                }
                XCTAssertTrue(error.localizedDescription.contains("超时"),
                              "错误信息应含超时语义，实际: \(error.localizedDescription)")
            }
        }
    }

    /// 下载停在挂起服务器上时取消，download 必须 ≤3 秒返回 cancelled。
    func testCancelDuringFtpDownloadReturnsPromptly() async throws {
        let workDir = "/tmp/kokona_c26_" + UUID().uuidString
        let dl = workDir + "/dl"
        let parts = workDir + "/parts"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: parts, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workDir) }

        let server = try StallingFtpServer(mode: .stallOnSize)
        defer { server.dispose() }

        var opts = SegmentDownloadOptions(url: "ftp://127.0.0.1:\(server.port)/hang.bin", directory: dl)
        opts.fileName = "hang.bin"
        opts.partsDirectory = parts
        opts.partKey = "c26-ftp-cancel"
        opts.maxConnections = 1
        opts.minSplitSize = 64 * 1024
        opts.stallTimeout = 10

        let d = SegmentHttpDownloader()
        defer { d.dispose() }
        let ct = CancellationToken()
        let finalOpts = opts
        let task = startTask { () -> SegmentProgress in try await d.download(finalOpts, ct: ct) }
        try await Task.sleep(nanoseconds: 300_000_000)
        let cancelAt = Date()
        ct.cancel()
        guard let result = await waitForResult(task, timeout: 3) else {
            XCTFail("取消后 download 在 3 秒内未返回（FTP 流程挂死）")
            return
        }
        let elapsed = Date().timeIntervalSince(cancelAt)
        XCTAssertLessThanOrEqual(elapsed, 3, "取消后 download 应在 ≤3 秒内返回，实际耗时 \(elapsedText(elapsed))")
        switch result {
        case .success:
            XCTFail("取消后 download 不应成功")
        case .failure(let error):
            if case KokonaError.cancelled = error {
            } else {
                XCTFail("应抛 KokonaError.cancelled，实际: \(error)")
            }
        }
    }
}
