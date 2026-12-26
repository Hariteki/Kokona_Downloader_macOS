import XCTest
import Network
@testable import KokonaCore

/// FTP 命令注入与路径二次解码测试：含 CR/LF 的参数不得拼出注入命令，字面 %XX 只解码一次。
final class FtpInjectionTests: XCTestCase {

    // MARK: - 记录型 FTP 服务器

    final class RecordingFtpServer: @unchecked Sendable {
        /// 每条控制连接独占一个会话，避免连接地址被复用后串到旧状态。
        final class Session: @unchecked Sendable {
            let conn: NWConnection
            var lineBuf: [UInt8] = []
            var rest: Int64 = 0
            var pendingRetr: (path: String, offset: Int64)?
            var served = false
            var dataConn: NWConnection?
            var dataConnReady = false
            var dataListener: NWListener?
            var pasvReplied = false
            var closed = false

            init(conn: NWConnection) { self.conn = conn }
        }

        private let listener: NWListener
        private let queue: DispatchQueue
        private let files: [String: Data]
        private let lock = NSLock()
        private var commands: [String] = []
        private var retrArgs: [String] = []
        private var sessions: [Session] = []
        private var dataListeners: [NWListener] = []
        private var dataConnections: [NWConnection] = []
        public private(set) var port = 0

        init(files: [String: Data]) throws {
            self.files = files
            let q = DispatchQueue(label: "recordftp-" + UUID().uuidString)
            self.queue = q
            let l = try NWListener(using: .tcp, on: NWEndpoint.Port(rawValue: 0)!)
            self.listener = l
            l.newConnectionHandler = { [weak self] conn in self?.handleControl(conn) }
            let sem = DispatchSemaphore(value: 0)
            l.stateUpdateHandler = { [weak self] state in
                if case .ready = state {
                    self?.port = Int(l.port?.rawValue ?? 0)
                    sem.signal()
                }
            }
            l.start(queue: q)
            _ = sem.wait(timeout: .now() + 3)
            guard port > 0 else { throw KokonaError.io("记录型 FTP 测试服务器未能启动") }
        }

        var commandsSnapshot: [String] {
            lock.lock(); defer { lock.unlock() }
            return commands
        }

        var retrArgumentsSnapshot: [String] {
            lock.lock(); defer { lock.unlock() }
            return retrArgs
        }

        func dispose() {
            listener.cancel()
            lock.lock()
            let ss = sessions
            let dls = dataListeners
            let dcs = dataConnections
            sessions = []
            dataListeners = []
            dataConnections = []
            for s in ss { s.closed = true }
            lock.unlock()
            for s in ss { s.conn.cancel() }
            for l in dls { l.cancel() }
            for c in dcs { c.cancel() }
        }

        private func handleControl(_ conn: NWConnection) {
            let session = Session(conn: conn)
            lock.lock(); sessions.append(session); lock.unlock()
            conn.stateUpdateHandler = { [weak self, weak session] st in
                guard let self, let session else { return }
                switch st {
                case .failed, .cancelled:
                    self.cleanupSession(session)
                default:
                    break
                }
            }
            conn.start(queue: queue)
            send(conn, "220 RecordingFTP ready\r\n")
            readLine(session)
        }

        private func send(_ conn: NWConnection, _ text: String) {
            conn.send(content: Data(text.utf8), completion: .contentProcessed { _ in })
        }

        /// 控制连接关闭时回收该会话的数据监听和数据连接。
        private func cleanupSession(_ session: Session) {
            lock.lock()
            if session.closed { lock.unlock(); return }
            session.closed = true
            let dl = session.dataListener
            let dc = session.dataConn
            session.dataListener = nil
            session.dataConn = nil
            session.dataConnReady = false
            session.pendingRetr = nil
            if let dl { dataListeners.removeAll { $0 === dl } }
            if let dc { dataConnections.removeAll { $0 === dc } }
            lock.unlock()
            if let dl {
                dl.stateUpdateHandler = nil
                dl.newConnectionHandler = nil
                dl.cancel()
            }
            dc?.cancel()
        }

        private func readLine(_ session: Session) {
            let conn = session.conn
            conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, isComplete, error in
                guard let self else { conn.cancel(); return }
                if let data, !data.isEmpty {
                    var lines: [String] = []
                    self.lock.lock()
                    var buf = session.lineBuf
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
                    session.lineBuf = buf
                    self.lock.unlock()
                    for line in lines { self.processLine(line, session) }
                }
                if error != nil || isComplete {
                    self.cleanupSession(session)
                    conn.cancel()
                    return
                }
                self.readLine(session)
            }
        }

        private func processLine(_ line: String, _ session: Session) {
            lock.lock(); commands.append(line); lock.unlock()
            let conn = session.conn
            let parts = line.split(separator: " ", maxSplits: 1)
            let cmd = String(parts.first ?? "").uppercased()
            let arg = parts.count > 1 ? String(parts[1]) : ""
            switch cmd {
            case "USER": send(conn, "331 need password\r\n")
            case "PASS": send(conn, "230 logged in\r\n")
            case "TYPE": send(conn, "200 type set\r\n")
            case "SIZE":
                if let data = files[arg] {
                    send(conn, "213 \(data.count)\r\n")
                } else {
                    send(conn, "550 no such file\r\n")
                }
            case "PASV":
                startPassiveListener(session)
            case "REST":
                let off = Int64(arg.trimmingCharacters(in: .whitespaces)) ?? 0
                lock.lock(); session.rest = off; lock.unlock()
                send(conn, "350 restarting at \(off)\r\n")
            case "RETR":
                lock.lock()
                retrArgs.append(arg)
                let offset = session.rest
                session.pendingRetr = (arg, offset)
                lock.unlock()
                send(conn, "150 opening data connection\r\n")
                maybeServeData(session)
            case "QUIT":
                send(conn, "221 bye\r\n")
                cleanupSession(session)
                conn.cancel()
            default:
                send(conn, "502 not implemented\r\n")
            }
        }

        /// PASV：创建数据监听并只回一次 227；失败或 1.5 秒未 ready 则回 425 并取消。
        private func startPassiveListener(_ session: Session) {
            let conn = session.conn
            let dl: NWListener
            do {
                dl = try NWListener(using: .tcp, on: NWEndpoint.Port(rawValue: 0)!)
            } catch {
                send(conn, "425 no PASV\r\n")
                return
            }
            lock.lock()
            let oldDL = session.dataListener
            let oldDC = session.dataConn
            let closed = session.closed
            if let oldDL { dataListeners.removeAll { $0 === oldDL } }
            if let oldDC { dataConnections.removeAll { $0 === oldDC } }
            session.dataListener = dl
            session.dataConn = nil
            session.dataConnReady = false
            session.pendingRetr = nil
            session.served = false
            session.pasvReplied = false
            if !closed { dataListeners.append(dl) }
            lock.unlock()
            oldDL?.cancel()
            oldDC?.cancel()
            if closed {
                dl.cancel()
                return
            }
            dl.newConnectionHandler = { [weak self, weak session] dataConn in
                guard let self, let session else { dataConn.cancel(); return }
                self.acceptDataConnection(dataConn, session: session)
            }
            dl.stateUpdateHandler = { [weak self, weak session, weak dl] st in
                guard let self, let session, let dl else { return }
                self.handlePassiveListenerState(st, dl: dl, session: session)
            }
            dl.start(queue: queue)
            let watchdog = DispatchWorkItem { [weak self, weak session, weak dl] in
                guard let self, let session, let dl else { return }
                self.failPassiveListener(dl: dl, session: session)
            }
            queue.asyncAfter(deadline: .now() + .milliseconds(1500), execute: watchdog)
        }

        private func handlePassiveListenerState(_ st: NWListener.State, dl: NWListener, session: Session) {
            switch st {
            case .ready:
                guard let p = dl.port?.rawValue else {
                    failPassiveListener(dl: dl, session: session)
                    return
                }
                lock.lock()
                let shouldReply = !session.closed && !session.pasvReplied && session.dataListener === dl
                if shouldReply { session.pasvReplied = true }
                lock.unlock()
                guard shouldReply else { return }
                send(session.conn, "227 Entering Passive Mode (127,0,0,1,\(p / 256),\(p % 256))\r\n")
            case .failed:
                failPassiveListener(dl: dl, session: session)
            default:
                break
            }
        }

        private func failPassiveListener(dl: NWListener, session: Session) {
            lock.lock()
            // 只有监听器仍属于当前会话且尚未回 227 时才判失败回 425
            let shouldFail = !session.closed && !session.pasvReplied && session.dataListener === dl
            guard shouldFail else {
                lock.unlock()
                return
            }
            session.pasvReplied = true
            session.dataListener = nil
            dataListeners.removeAll { $0 === dl }
            lock.unlock()
            dl.stateUpdateHandler = nil
            dl.newConnectionHandler = nil
            dl.cancel()
            send(session.conn, "425 can't open data connection\r\n")
        }

        private func acceptDataConnection(_ dataConn: NWConnection, session: Session) {
            lock.lock()
            if session.closed {
                lock.unlock()
                dataConn.cancel()
                return
            }
            dataConnections.append(dataConn)
            session.dataConn = dataConn
            session.dataConnReady = false
            lock.unlock()

            // 数据连接 ready 后才发数据，避免 start 完成前发送
            dataConn.stateUpdateHandler = { [weak self, weak session, weak dataConn] st in
                guard let self, let session, let dataConn else { return }
                switch st {
                case .ready:
                    self.lock.lock()
                    let current = !session.closed && session.dataConn === dataConn
                    if current { session.dataConnReady = true }
                    self.lock.unlock()
                    if current { self.maybeServeData(session) }
                case .failed, .cancelled:
                    self.lock.lock()
                    if session.dataConn === dataConn { session.dataConnReady = false }
                    self.lock.unlock()
                default:
                    break
                }
            }
            dataConn.start(queue: queue)
        }

        private func maybeServeData(_ session: Session) {
            lock.lock()
            guard !session.closed, !session.served, session.dataConnReady,
                  let dc = session.dataConn, let pending = session.pendingRetr else {
                lock.unlock()
                return
            }
            session.served = true
            lock.unlock()
            serveData(dc, path: pending.path, offset: pending.offset)
        }

        private func serveData(_ dataConn: NWConnection, path: String, offset: Int64) {
            guard let data = files[path] else {
                send(dataConn, "550 no such file\r\n")
                dataConn.cancel()
                return
            }
            let start = Int(min(max(0, offset), Int64(data.count)))
            let slice = data.subdata(in: start..<data.count)
            dataConn.send(content: slice, isComplete: true, completion: .contentProcessed { _ in
                dataConn.cancel()
            })
        }
    }

    private func tempDir() -> String {
        let dir = "/tmp/kokona_c27_" + UUID().uuidString
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir
    }

    private func hasDeleCommand(_ commands: [String]) -> Bool {
        commands.contains { $0.uppercased().hasPrefix("DELE") }
    }

    // MARK: - 用例

    /// user 里的 CR/LF 要在发 USER 之前拒绝，服务器不能收到 DELE。
    func testUserInfoWithCRLFIsRejectedBeforeSending() async throws {
        let server = try RecordingFtpServer(files: ["/f.bin": Data("okay".utf8)])
        defer { server.dispose() }
        let uri = try XCTUnwrap(URL(string: "ftp://evil%0d%0aDELE%20important@127.0.0.1:\(server.port)/f.bin"))
        XCTAssertEqual(uri.user, "evil\r\nDELE important", "前置条件：Foundation 已把 %0d%0a 解码为 CR/LF")

        do {
            let conn = try await FtpConnection.connect(uri: uri)
            conn.dispose()
            XCTFail("含 CR/LF 的 user 必须在发送 USER 之前被拒绝")
        } catch let error as FtpException {
            XCTAssertTrue(error.message.contains("非法字符"),
                          "错误信息应说明命令参数含非法字符，实际: \(error.message)")
        } catch {
            XCTFail("应抛出 FtpException，实际为 \(error)")
        }

        let cmds = server.commandsSnapshot
        XCTAssertFalse(hasDeleCommand(cmds), "服务器不得收到注入命令 DELE，实际命令: \(cmds)")
        XCTAssertFalse(cmds.contains { $0.hasPrefix("USER") || $0.hasPrefix("PASS") },
                       "校验失败前不得发送 USER/PASS，实际命令: \(cmds)")
    }

    /// 路径里的 CR/LF 在 size、openRead、download 三条路径都要拒绝。
    func testPathWithCRLFIsRejectedForSizeAndOpenRead() async throws {
        do {
            let server = try RecordingFtpServer(files: ["/ok.bin": Data("okay".utf8)])
            defer { server.dispose() }
            let uri = try XCTUnwrap(URL(string: "ftp://127.0.0.1:\(server.port)/ok.bin"))
            let conn = try await FtpConnection.connect(uri: uri)
            defer { conn.dispose() }

            let badPath = "/ok.bin\r\nDELE important"
            do {
                _ = try await conn.size(path: badPath)
                XCTFail("含 CR/LF 的路径调用 size 必须被拒绝")
            } catch let error as FtpException {
                XCTAssertTrue(error.message.contains("非法字符"),
                              "size 错误信息应说明命令参数含非法字符，实际: \(error.message)")
            } catch {
                XCTFail("size 应抛出 FtpException，实际为 \(error)")
            }
            do {
                _ = try await conn.openRead(path: badPath, offset: 0)
                XCTFail("含 CR/LF 的路径调用 openRead 必须被拒绝")
            } catch let error as FtpException {
                XCTAssertTrue(error.message.contains("非法字符"),
                              "openRead 错误信息应说明命令参数含非法字符，实际: \(error.message)")
            } catch {
                XCTFail("openRead 应抛出 FtpException，实际为 \(error)")
            }

            let cmds = server.commandsSnapshot
            XCTAssertFalse(hasDeleCommand(cmds), "服务器不得收到注入命令 DELE，实际命令: \(cmds)")
        }

        do {
            let workDir = tempDir()
            let dl = workDir + "/dl"
            let parts = workDir + "/parts"
            try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(atPath: parts, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(atPath: workDir) }

            let server = try RecordingFtpServer(files: ["/ok.bin": Data("okay".utf8)])
            defer { server.dispose() }

            var opts = SegmentDownloadOptions(url: "ftp://127.0.0.1:\(server.port)/ok%0d%0aDELE%20important.bin",
                                          directory: dl)
            opts.fileName = "inj.bin"
            opts.partsDirectory = parts
            opts.partKey = "c27-inject"
            opts.maxConnections = 1
            opts.minSplitSize = 64 * 1024

            let d = SegmentHttpDownloader()
            defer { d.dispose() }
            do {
                _ = try await d.download(opts, ct: CancellationToken())
                XCTFail("含 CR/LF 的路径下载必须失败")
            } catch {
            }

            let cmds = server.commandsSnapshot
            XCTAssertFalse(hasDeleCommand(cmds), "download 路径不得向服务器发出 DELE 注入命令，实际命令: \(cmds)")
        }
    }

    /// 字面 %XX 只解码一次：/a%2541.bin 应请求 /a%41.bin，而不是 /aA.bin。
    func testLiteralPercentPathIsDecodedOnlyOnce() async throws {
        let workDir = tempDir()
        let dl = workDir + "/dl"
        let parts = workDir + "/parts"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: parts, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workDir) }

        let payload = Data([0x41, 0x42, 0x43, 0x44])
        let server = try RecordingFtpServer(files: [
            "/a%41.bin": payload,
            "/aA.bin": Data([0x00, 0x00, 0x00, 0x00]),
        ])
        defer { server.dispose() }

        var opts = SegmentDownloadOptions(url: "ftp://127.0.0.1:\(server.port)/a%2541.bin", directory: dl)
        opts.fileName = "literal-percent.bin"
        opts.partsDirectory = parts
        opts.partKey = "c27-literal-percent"
        opts.maxConnections = 1
        opts.minSplitSize = 64 * 1024

        let d = SegmentHttpDownloader()
        defer { d.dispose() }
        let result = try await d.download(opts, ct: CancellationToken())
        XCTAssertEqual(result.state, .completed)
        XCTAssertEqual(server.retrArgumentsSnapshot, ["/a%41.bin"],
                       "路径只能解码一次，RETR 参数应为字面 /a%41.bin")
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: dl + "/literal-percent.bin")), payload)
    }

    /// 百分号编码的中文路径解码一次后发到 RETR。
    func testPercentEncodedChinesePathIsDecodedOnce() async throws {
        let workDir = tempDir()
        let dl = workDir + "/dl"
        let parts = workDir + "/parts"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: parts, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workDir) }

        let payload = Data([0x31, 0x32, 0x33, 0x34])
        let fileName = "季度报告.bin"
        let server = try RecordingFtpServer(files: ["/" + fileName: payload])
        defer { server.dispose() }

        var opts = SegmentDownloadOptions(
            url: "ftp://127.0.0.1:\(server.port)/%E5%AD%A3%E5%BA%A6%E6%8A%A5%E5%91%8A.bin",
            directory: dl)
        opts.fileName = "quarterly.bin"
        opts.partsDirectory = parts
        opts.partKey = "c27-chinese"
        opts.maxConnections = 1
        opts.minSplitSize = 64 * 1024

        let d = SegmentHttpDownloader()
        defer { d.dispose() }
        let result = try await d.download(opts, ct: CancellationToken())
        XCTAssertEqual(result.state, .completed)
        XCTAssertEqual(server.retrArgumentsSnapshot, ["/" + fileName],
                       "UTF-8 中文路径应正确解码一次后作为 RETR 参数")
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: dl + "/quarterly.bin")), payload)
    }
}
