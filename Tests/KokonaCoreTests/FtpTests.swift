import XCTest
import Network
@testable import KokonaCore

/// FTP 分段测试：进程内 FTP 服务器，验证多连接分段和 REST 断点续传。
final class FtpTests: XCTestCase {
        /// 最小 FTP 服务器：支持 USER/PASS/TYPE/SIZE/PASV/REST/RETR，数据按块慢速下发。
    final class MiniFtpServer: @unchecked Sendable {
        private let listener: NWListener
        private let queue = DispatchQueue(label: "miniftp")
        private let payload: Data
        private let chunkBytes: Int
        private let chunkDelayMs: Int
        /// REST 偏移 > 0 的 RETR 延迟多少毫秒才回 150。
        private let delayedRetrOffsetMs: Int
        /// 227 响应里回报的主机地址。
        private let pasvHost: String
        private let lock = NSLock()
        private var restOffsets: [Int64] = []
        private var activeRetr = 0
        public private(set) var maxConcurrentRetr = 0
        public private(set) var port = 0
        private var connections: [NWConnection] = []
        private var dataConnByConn: [ObjectIdentifier: NWConnection] = [:]
        private var dataListenerByConn: [ObjectIdentifier: NWListener] = [:]
        private var restOffsetByConn: [ObjectIdentifier: Int64] = [:]
        private var retrReadyByConn: [ObjectIdentifier: Bool] = [:]
        private var retrOffsetByConn: [ObjectIdentifier: Int64] = [:]
        private var servedByConn: [ObjectIdentifier: Bool] = [:]

        init(payload: Data, chunkBytes: Int = 8 * 1024, chunkDelayMs: Int = 40,
             delayedRetrOffsetMs: Int = 0, pasvHost: String = "127.0.0.1") throws {
            self.payload = payload
            self.chunkBytes = chunkBytes
            self.chunkDelayMs = chunkDelayMs
            self.delayedRetrOffsetMs = delayedRetrOffsetMs
            self.pasvHost = pasvHost
            let l = try NWListener(using: .tcp, on: NWEndpoint.Port(rawValue: 0)!)
            self.listener = l
            l.newConnectionHandler = { conn in self.handleControl(conn) }
            let sem = DispatchSemaphore(value: 0)
            l.stateUpdateHandler = { state in
                if case .ready = state {
                    self.port = Int(l.port?.rawValue ?? 0)
                    sem.signal()
                }
            }
            l.start(queue: queue)
            _ = sem.wait(timeout: .now() + 3)
            guard port > 0 else { throw KokonaError.io("FTP 测试服务器未能启动") }
        }

        func url(_ name: String) -> String { "ftp://127.0.0.1:\(port)/\(name)" }

        var restOffsetsSnapshot: [Int64] {
            lock.lock(); defer { lock.unlock() }
            return restOffsets
        }

        func dispose() {
            listener.cancel()
            lock.lock()
            let conns = connections
            connections = []
            let dl = Array(dataListenerByConn.values)
            dataListenerByConn = [:]
            dataConnByConn = [:]
            lock.unlock()
            for c in conns { c.cancel() }
            for l in dl { l.cancel() }
        }

        private func handleControl(_ conn: NWConnection) {
            lock.lock(); connections.append(conn); lock.unlock()
            conn.start(queue: queue)
            send(conn, "220 MiniFTP ready\r\n")
            readLine(conn)
        }

        private func send(_ conn: NWConnection, _ text: String) {
            conn.send(content: Data(text.utf8), completion: .contentProcessed { _ in })
        }

        private var lineBuf: [UInt8] = []

        private func readLine(_ conn: NWConnection) {
            conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, isComplete, error in
                guard let self else { conn.cancel(); return }
                if let data, !data.isEmpty {
                    for b in data {
                        if b == 0x0A {
                            var line = String(decoding: self.lineBuf, as: UTF8.self)
                            if line.hasSuffix("\r") { line.removeLast() }
                            self.lineBuf = []
                            self.processLine(line, conn)
                        } else {
                            self.lineBuf.append(b)
                        }
                    }
                }
                if error != nil || isComplete { conn.cancel(); return }
                self.readLine(conn)
            }
        }

        private func processLine(_ line: String, _ conn: NWConnection) {
            let parts = line.split(separator: " ", maxSplits: 1)
            let cmd = String(parts.first ?? "").uppercased()
            let arg = parts.count > 1 ? String(parts[1]) : ""
            let connId = ObjectIdentifier(conn)
            switch cmd {
            case "USER": send(conn, "331 need password\r\n")
            case "PASS": send(conn, "230 logged in\r\n")
            case "TYPE": send(conn, "200 type set\r\n")
            case "SIZE": send(conn, "213 \(payload.count)\r\n")
            case "PASV":
                do {
                    let dl = try NWListener(using: .tcp, on: NWEndpoint.Port(rawValue: 0)!)
                    dl.newConnectionHandler = { [weak self] dataConn in
                        guard let self else { dataConn.cancel(); return }
                        self.lock.lock()
                        self.dataConnByConn[connId] = dataConn
                        let ready = self.retrReadyByConn[connId] ?? false
                        let off = self.retrOffsetByConn[connId] ?? 0
                        let already = self.servedByConn[connId] ?? false
                        if ready && !already { self.servedByConn[connId] = true }
                        self.lock.unlock()
                        dataConn.start(queue: self.queue)
                        if ready && !already { self.serveData(dataConn, offset: off) }
                    }
                    dl.stateUpdateHandler = { [weak self] st in
                        if case .ready = st, let self, let dlp = dl.port?.rawValue {
                            // 227 的主机地址用逗号分隔
                            let h = self.pasvHost.replacingOccurrences(of: ".", with: ",")
                            self.send(conn, "227 Entering Passive Mode (\(h),\(dlp / 256),\(dlp % 256))\r\n")
                        }
                    }
                    dl.start(queue: queue)
                    lock.lock(); dataListenerByConn[connId] = dl; lock.unlock()
                } catch { send(conn, "425 no PASV\r\n") }
            case "REST":
                let off = Int64(arg.trimmingCharacters(in: .whitespaces)) ?? 0
                lock.lock(); restOffsets.append(off); restOffsetByConn[connId] = off; lock.unlock()
                send(conn, "350 restarting at \(off)\r\n")
            case "RETR":
                let offset = restOffsetByConn[connId] ?? 0
                lock.lock()
                retrReadyByConn[connId] = true
                retrOffsetByConn[connId] = offset
                let dataConn = dataConnByConn[connId]
                let already = servedByConn[connId] ?? false
                if dataConn != nil && !already { servedByConn[connId] = true }
                lock.unlock()
                let respond: @Sendable () -> Void = {
                    self.send(conn, "150 opening data connection\r\n")
                    if let dataConn, !already {
                        self.serveData(dataConn, offset: offset)
                    }
                    self.send(conn, "226 transfer complete\r\n")
                }
                if offset > 0 && self.delayedRetrOffsetMs > 0 {
                    let delayMs = self.delayedRetrOffsetMs
                    DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(delayMs)) {
                        respond()
                    }
                } else {
                    respond()
                }
            case "QUIT":
                send(conn, "221 bye\r\n")
                conn.cancel()
            default:
                send(conn, "502 not implemented\r\n")
            }
        }

        private func serveData(_ dataConn: NWConnection, offset: Int64) {
            lock.lock()
            activeRetr += 1
            if activeRetr > maxConcurrentRetr { maxConcurrentRetr = activeRetr }
            lock.unlock()
            var pos = Int64(min(max(0, offset), Int64(payload.count)))
            func pump() {
                if pos >= Int64(payload.count) {
                    self.lock.lock(); self.activeRetr -= 1; self.lock.unlock()
                    dataConn.cancel()
                    return
                }
                let take = min(Int64(self.chunkBytes), Int64(self.payload.count) - pos)
                let slice = self.payload.subdata(in: Int(pos)..<Int(pos + take))
                dataConn.send(content: slice, completion: .contentProcessed { err in
                    if err != nil { self.lock.lock(); self.activeRetr -= 1; self.lock.unlock(); return }
                    pos += take
                    if self.chunkDelayMs > 0 { Thread.sleep(forTimeInterval: Double(self.chunkDelayMs) / 1000) }
                    pump()
                })
            }
            pump()
        }
    }

    private func tempDir() -> String {
        let dir = "/tmp/kokona_m3_" + UUID().uuidString
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir
    }

    private func payload(_ size: Int) -> Data {
        var buf = [UInt8](repeating: 0, count: size)
        var state = UInt64(4242)
        for i in 0..<size {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            buf[i] = UInt8((state >> 33) & 0xFF)
        }
        return Data(buf)
    }

    func testFtpDownloadSplitsIntoMultipleConnectionsAndIsByteExact() async throws {
        let workDir = tempDir()
        let dl = workDir + "/dl"
        let parts = workDir + "/parts"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workDir) }

        let payloadData = payload(2 * 1024 * 1024)
        let server = try MiniFtpServer(payload: payloadData)
        defer { server.dispose() }

        var opts = SegmentDownloadOptions(url: server.url("file.bin"), directory: dl)
        opts.fileName = "file.bin"
        opts.partsDirectory = parts
        opts.partKey = "seg-ftp1"
        opts.maxConnections = 4
        opts.minSplitSize = 64 * 1024

        let d = SegmentHttpDownloader()
        defer { d.dispose() }
        let result = try await d.download(opts, ct: CancellationToken())
        XCTAssertEqual(result.state, .completed)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: dl + "/file.bin")), payloadData)

        // 真·分段：至少两条数据连接同时开着
        XCTAssertGreaterThanOrEqual(server.maxConcurrentRetr, 2,
                                    "并发数据连接峰值 \(server.maxConcurrentRetr)，FTP 分段没生效")
        let offsets = server.restOffsetsSnapshot.filter { $0 > 0 }
        XCTAssertGreaterThanOrEqual(offsets.count, 2,
                                    "只出现了 \(offsets.count) 个非零 REST 偏移，说明只有一条连接在搬数据")
    }

    // MARK: - FTP 暂停后继续 / 重启续传

    /// 单连接取消后重启续传，必须走 FTP REST 断点续传。
    func testFtpPauseThenResumeContinuesFromBreakpointAndIsByteExact() async throws {
        let workDir = tempDir()
        let dl = workDir + "/dl"
        let parts = workDir + "/parts"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: parts, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workDir) }

        let payloadData = payload(512 * 1024)
        let server = try MiniFtpServer(payload: payloadData, chunkBytes: 16 * 1024, chunkDelayMs: 15)
        defer { server.dispose() }

        var opts = SegmentDownloadOptions(url: server.url("resume-single.bin"), directory: dl)
        opts.fileName = "resume-single.bin"
        opts.partsDirectory = parts
        opts.partKey = "c18-ftp-single"
        opts.maxConnections = 1
        opts.minSplitSize = 64 * 1024

        let d1 = SegmentHttpDownloader()
        let ct1 = CancellationToken()
        let pausedBox = AtomicBox<Int64>(0)
        let total = Int64(payloadData.count)
        let progress: @Sendable (SegmentProgress) -> Void = { p in
            if p.completedLength > 0 && p.completedLength < total {
                pausedBox.set(p.completedLength)
                ct1.cancel()
            }
        }
        do {
            _ = try await d1.download(opts, progress: progress, ct: ct1)
            XCTFail("取消后首次下载应抛出 cancelled")
        } catch KokonaError.cancelled {
        }
        d1.dispose()

        let pausedBytes = pausedBox.get()
        XCTAssertGreaterThan(pausedBytes, 0, "暂停前应已有部分进度")
        XCTAssertLessThan(pausedBytes, total, "暂停前不应已完成")

        let part = parts + "/c18-ftp-single.kdpart"
        let statePath = part + ".state.json"
        XCTAssertTrue(FileManager.default.fileExists(atPath: part), "暂停后应保留 .kdpart")
        let st = try XCTUnwrap(SegmentHttpDownloader.tryLoadState(statePath), "暂停后应保留可解析的状态文件")
        XCTAssertEqual(st.totalLength, total)
        let unfinished = st.segments.filter { $0.written < $0.end - $0.start }
        XCTAssertFalse(unfinished.isEmpty, "暂停时应存在未完成分段")
        let expectedOffsets = Set(unfinished.map { $0.start + $0.written })
        XCTAssertFalse(expectedOffsets.contains(0), "断点偏移应大于 0，续传须从已写位置继续")

        let restBefore = server.restOffsetsSnapshot
        XCTAssertTrue(restBefore.filter { $0 > 0 }.isEmpty, "单连接首次下载不应出现非零 REST")

        // 新建 downloader 模拟重启后恢复
        let d2 = SegmentHttpDownloader()
        defer { d2.dispose() }
        let result = try await d2.download(opts, ct: CancellationToken())
        XCTAssertEqual(result.state, .completed)
        XCTAssertEqual(result.completedLength, total)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: dl + "/resume-single.bin")), payloadData)

        let newOffsets = server.restOffsetsSnapshot.dropFirst(restBefore.count).filter { $0 > 0 }
        XCTAssertFalse(newOffsets.isEmpty, "续传阶段必须通过 REST 断点偏移继续，而不是从头重下")
        XCTAssertTrue(Set(newOffsets).isSuperset(of: expectedOffsets),
                      "续传阶段 REST 偏移 \(Array(newOffsets)) 应覆盖断点偏移 \(expectedOffsets.sorted())")
    }

    /// 多连接取消后续传，要为每个未完成分段分别拉起 FTP worker。
    func testFtpResumeMultiConnectionSpawnsFtpWorkersViaMonitor() async throws {
        let workDir = tempDir()
        let dl = workDir + "/dl"
        let parts = workDir + "/parts"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: parts, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workDir) }

        let payloadData = payload(1024 * 1024)
        let server = try MiniFtpServer(payload: payloadData, chunkBytes: 16 * 1024, chunkDelayMs: 25)
        defer { server.dispose() }

        var opts = SegmentDownloadOptions(url: server.url("resume-multi.bin"), directory: dl)
        opts.fileName = "resume-multi.bin"
        opts.partsDirectory = parts
        opts.partKey = "c18-ftp-multi"
        opts.maxConnections = 3
        opts.minSplitSize = 64 * 1024

        let d1 = SegmentHttpDownloader()
        let ct1 = CancellationToken()
        let pausedBox = AtomicBox<Int64>(0)
        let total = Int64(payloadData.count)
        let threshold: Int64 = 96 * 1024
        let progress: @Sendable (SegmentProgress) -> Void = { p in
            if p.completedLength >= threshold && p.completedLength < total {
                pausedBox.set(p.completedLength)
                ct1.cancel()
            }
        }
        do {
            _ = try await d1.download(opts, progress: progress, ct: ct1)
            XCTFail("取消后首次下载应抛出 cancelled")
        } catch KokonaError.cancelled {
        }
        d1.dispose()

        let pausedBytes = pausedBox.get()
        XCTAssertGreaterThanOrEqual(pausedBytes, threshold)
        XCTAssertLessThan(pausedBytes, total, "暂停前不应已完成")

        let part = parts + "/c18-ftp-multi.kdpart"
        let statePath = part + ".state.json"
        XCTAssertTrue(FileManager.default.fileExists(atPath: part), "暂停后应保留 .kdpart")
        let st = try XCTUnwrap(SegmentHttpDownloader.tryLoadState(statePath), "暂停后应保留可解析的状态文件")
        let unfinished = st.segments.filter { $0.written < $0.end - $0.start }
        XCTAssertGreaterThanOrEqual(unfinished.count, 2, "多连接首次下载暂停后应保留至少两个未完成分段")
        let expectedOffsets = Set(unfinished.map { $0.start + $0.written })
        XCTAssertFalse(expectedOffsets.contains(0), "断点偏移应大于 0，续传须从已写位置继续")

        let restBefore = server.restOffsetsSnapshot

        let d2 = SegmentHttpDownloader()
        defer { d2.dispose() }
        let result = try await d2.download(opts, ct: CancellationToken())
        XCTAssertEqual(result.state, .completed)
        XCTAssertEqual(result.completedLength, total)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: dl + "/resume-multi.bin")), payloadData)

        let newOffsets = Set(server.restOffsetsSnapshot.dropFirst(restBefore.count).filter { $0 > 0 })
        let covered = newOffsets.intersection(expectedOffsets)
        XCTAssertEqual(covered.count, expectedOffsets.count,
                       "续传阶段应分别为每个未完成分段拉起 FTP worker；新 REST 偏移 \(newOffsets.sorted())，期望覆盖 \(expectedOffsets.sorted())")
    }

    /// 续传前重新 SIZE 校验：总长不一致时拒绝续传，保留断点不动。
    func testFtpResumeRejectsSizeMismatchAndKeepsBreakpoint() async throws {
        let workDir = tempDir()
        let dl = workDir + "/dl"
        let parts = workDir + "/parts"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: parts, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workDir) }

        let payloadData = payload(64 * 1024)
        let server = try MiniFtpServer(payload: payloadData, chunkBytes: 16 * 1024, chunkDelayMs: 0)
        defer { server.dispose() }

        let url = server.url("changed.bin")
        let stateTotal = Int64(payloadData.count + 4096)
        let written: Int64 = 4096
        let part = parts + "/c18-ftp-size.kdpart"
        var partData = Data(count: Int(stateTotal))
        partData.replaceSubrange(0..<Int(written), with: payloadData.prefix(Int(written)))
        try partData.write(to: URL(fileURLWithPath: part))

        var st = SegmentStateFile()
        st.url = url
        st.filePath = dl + "/changed.bin"
        st.totalLength = stateTotal
        st.rangesSupported = true
        st.segments = [ChunkTable.Segment(id: 0, start: 0, end: stateTotal, written: written, nextId: -1)]
        try JSONEncoder().encode(st).write(to: URL(fileURLWithPath: part + ".state.json"))

        var opts = SegmentDownloadOptions(url: url, directory: dl)
        opts.fileName = "changed.bin"
        opts.partsDirectory = parts
        opts.partKey = "c18-ftp-size"
        opts.maxConnections = 1
        opts.minSplitSize = 64 * 1024

        let d = SegmentHttpDownloader()
        defer { d.dispose() }
        do {
            _ = try await d.download(opts, ct: CancellationToken())
            XCTFail("远端 SIZE 与断点总长不一致时必须拒绝续传")
        } catch KokonaError.io(let message) {
            XCTAssertTrue(message.contains("SIZE"), "错误信息应明确说明 FTP SIZE 校验失败，实际: \(message)")
        } catch {
            XCTFail("应抛出 KokonaError.io，实际为 \(error)")
        }

        XCTAssertFalse(FileManager.default.fileExists(atPath: dl + "/changed.bin"), "拒绝续传时不得写出目标文件")
        XCTAssertTrue(FileManager.default.fileExists(atPath: part), "拒绝续传时应保留 .kdpart")
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: part)), partData, "拒绝续传时不得改写断点文件")
        let kept = try XCTUnwrap(SegmentHttpDownloader.tryLoadState(part + ".state.json"), "拒绝续传时应保留状态文件")
        XCTAssertEqual(kept.totalLength, stateTotal)
        XCTAssertEqual(kept.segments.count, 1)
        XCTAssertEqual(kept.segments[0].written, written)
        XCTAssertTrue(server.restOffsetsSnapshot.isEmpty, "SIZE 校验失败前不得发起 REST")
        XCTAssertEqual(server.maxConcurrentRetr, 0, "SIZE 校验失败前不得建立数据连接")
    }

    func testParsePasvParsesHostAndPort() throws {
        let (host, port) = try FtpConnection.parsePasv("Entering Passive Mode (127,0,0,1,195,80)")
        XCTAssertEqual(host, "127.0.0.1")
        XCTAssertEqual(port, 195 * 256 + 80)
    }

    func testPasvZeroHostFallsBackToControlHost() {
        XCTAssertEqual(FtpConnection.resolveDataHost("0.0.0.0", controlHost: "ftp.gnu.org"), "ftp.gnu.org")
        XCTAssertEqual(FtpConnection.resolveDataHost("", controlHost: "ftp.example.com"), "ftp.example.com")
        XCTAssertEqual(FtpConnection.resolveDataHost("127.0.0.1", controlHost: "ftp.gnu.org"), "ftp.gnu.org")
    }
}
