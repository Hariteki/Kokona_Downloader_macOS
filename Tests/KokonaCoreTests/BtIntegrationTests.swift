import XCTest
import Network
import CommonCrypto
@testable import KokonaCore

/// BT/磁力集成测试：本地 MiniTracker + aria2 做种，做种开启时完成后是 Seeding，否则 Completed。
final class BtIntegrationTests: XCTestCase {
    private var aria2Path = ""

    override func setUpWithError() throws {
        aria2Path = try TestAria2.requirePath()
    }

    private func tempDir() -> String {
        let dir = "/tmp/kokona_m3_bt_" + UUID().uuidString
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir
    }

    private func freePort() -> Int {
        let l = try! NWListener(using: .tcp, on: NWEndpoint.Port(rawValue: 0)!)
        l.newConnectionHandler = { conn in conn.cancel() }
        let sem = DispatchSemaphore(value: 0)
        let portBox = AtomicBox<Int>(0)
        l.stateUpdateHandler = { st in
            if case .ready = st { portBox.set(Int(l.port!.rawValue)); sem.signal() }
        }
        l.start(queue: .global())
        _ = sem.wait(timeout: .now() + 3)
        l.cancel()
        return portBox.get()
    }

    // ---- 极简 bencode 编码器 ----
    private enum Bencode {
        static func encode(_ value: Int64) -> [UInt8] { Array("i\(value)e".utf8) }
        static func encode(_ s: String) -> [UInt8] { encodeBytes(Array(s.utf8)) }
        static func encodeBytes(_ bytes: [UInt8]) -> [UInt8] {
            Array(String(bytes.count).utf8) + Array(":".utf8) + bytes
        }
        static func encodeDict(_ pairs: [(String, [UInt8])]) -> [UInt8] {
            var out = Array("d".utf8)
            for (k, v) in pairs.sorted(by: { $0.0 < $1.0 }) {
                out += encode(k)
                out += v
            }
            out += Array("e".utf8)
            return out
        }
    }

    private func bencodeString(_ s: String) -> [UInt8] { Bencode.encode(s) }
    private func bencodeBytes(_ b: [UInt8]) -> [UInt8] { Bencode.encodeBytes(b) }
    private func bencodeInt(_ n: Int64) -> [UInt8] { Bencode.encode(n) }

    // ---- TorrentBuilder ----
    private struct TorrentFixture {
        var name: String
        var content: Data
        var pieceLength: Int
        var torrentBytes: Data
        var numPieces: Int
        var infoHashHex: String
    }

    private func buildTorrent(name: String, content: Data, pieceLength: Int = 256 * 1024,
                              announceUrl: String? = nil) -> TorrentFixture {
        let numPieces = (content.count + pieceLength - 1) / pieceLength
        var pieces = [UInt8](repeating: 0, count: numPieces * 20)
        for i in 0..<numPieces {
            let offset = i * pieceLength
            let len = min(pieceLength, content.count - offset)
            let slice = content.subdata(in: offset..<offset + len)
            let digest = sha1Bytes(Array(slice))
            for j in 0..<20 { pieces[i * 20 + j] = digest[j] }
        }
        let info = Bencode.encodeDict([
            ("length", bencodeInt(Int64(content.count))),
            ("name", bencodeString(name)),
            ("piece length", bencodeInt(Int64(pieceLength))),
            ("pieces", bencodeBytes(pieces))
        ])
        let torrent = Bencode.encodeDict([
            ("announce", bencodeString(announceUrl ?? "http://tracker.invalid/announce")),
            ("info", info)
        ])
        let hash = sha1Bytes(info).map { String(format: "%02x", $0) }.joined()
        return TorrentFixture(name: name, content: content, pieceLength: pieceLength,
                              torrentBytes: Data(torrent), numPieces: numPieces, infoHashHex: hash)
    }

    private func sha1(_ data: Data) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: 20)
        data.withUnsafeBytes { ptr in
            _ = CC_SHA1(ptr.baseAddress, CC_LONG(data.count), &out)
        }
        return out
    }

    private func sha1Bytes(_ bytes: [UInt8]) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: 20)
        bytes.withUnsafeBytes { ptr in
            _ = CC_SHA1(ptr.baseAddress, CC_LONG(bytes.count), &out)
        }
        return out
    }

    // ---- MiniTracker ----
    private final class MiniTracker: @unchecked Sendable {
        private let listener: NWListener
        private let queue = DispatchQueue(label: "minitracker")
        private let lock = NSLock()
        private var swarms: [String: [(peerId: [UInt8], port: Int)]] = [:]
        public private(set) var port = 0

        init() throws {
            let l = try NWListener(using: .tcp, on: NWEndpoint.Port(rawValue: 0)!)
            self.listener = l
            l.newConnectionHandler = { conn in self.handle(conn) }
            l.stateUpdateHandler = { st in
                if case .ready = st { self.port = Int(l.port?.rawValue ?? 0) }
            }
            l.start(queue: queue)
            let deadline = Date().addingTimeInterval(3)
            while port == 0 && Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
            guard port > 0 else { throw KokonaError.io("MiniTracker 未能启动") }
        }

        var announceUrl: String { "http://127.0.0.1:\(port)/announce" }

        func waitForPeer(_ infoHashHex: String, timeoutMs: Int) async -> Bool {
            let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000)
            while Date() < deadline {
                if hasPeer(infoHashHex) { return true }
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
            return false
        }

        private func hasPeer(_ infoHashHex: String) -> Bool {
            lock.lock(); defer { lock.unlock() }
            return swarms[infoHashHex.lowercased()]?.isEmpty == false
        }

        func dispose() { listener.cancel() }

        private func handle(_ conn: NWConnection) {
            conn.start(queue: queue)
            conn.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, _, err in
                guard let self, let data, !data.isEmpty else { conn.cancel(); return }
                let raw = String(decoding: data, as: UTF8.self)
                let lines = raw.split(separator: "\r\n", omittingEmptySubsequences: true)
                guard let first = lines.first else { conn.cancel(); return }
                let parts = first.split(separator: " ")
                guard parts.count >= 3 else { conn.cancel(); return }
                let target = String(parts[1])
                let query = target.contains("?") ? String(target.split(separator: "?", maxSplits: 1).last ?? "") : ""
                let q = self.parseQuery(query)
                let infoHash = q["info_hash"]?.map { String(format: "%02x", $0) }.joined() ?? ""
                let peerId = q["peer_id"] ?? []
                let port = q["port"].flatMap { Int(String(decoding: $0, as: UTF8.self)) } ?? 0
                let evt = q["event"].map { String(decoding: $0, as: UTF8.self) } ?? ""
                self.lock.lock()
                var peers = self.swarms[infoHash.lowercased()] ?? []
                peers.removeAll { $0.peerId == peerId }
                if evt != "stopped" && port > 0 { peers.append((peerId: peerId, port: port)) }
                self.swarms[infoHash.lowercased()] = peers
                var peersBin: [UInt8] = []
                for peer in peers where peer.peerId != peerId {
                    peersBin += [127, 0, 0, 1, UInt8(peer.port >> 8), UInt8(peer.port & 0xFF)]
                }
                self.lock.unlock()
                let body = Bencode.encodeDict([
                    ("complete", Bencode.encode(Int64(1))),
                    ("incomplete", Bencode.encode(Int64(0))),
                    ("interval", Bencode.encode(Int64(1))),
                    ("min interval", Bencode.encode(Int64(1))),
                    ("peers", Bencode.encodeBytes(peersBin))
                ])
                var head = "HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nContent-Length: \(body.count)\r\n\r\n"
                conn.send(content: Data(head.utf8) + Data(body), completion: .contentProcessed { _ in conn.cancel() })
            }
        }

        private func parseQuery(_ query: String) -> [String: [UInt8]] {
            var result: [String: [UInt8]] = [:]
            for pair in query.split(separator: "&", omittingEmptySubsequences: true) {
                guard let eq = pair.firstIndex(of: "="), eq != pair.startIndex else { continue }
                let key = String(pair[..<eq]).removingPercentEncoding ?? String(pair[..<eq])
                let value = percentDecode(String(pair[pair.index(after: eq)...]))
                result[key] = value
            }
            return result
        }

        private func percentDecode(_ s: String) -> [UInt8] {
            var out: [UInt8] = []
            let chars = Array(s)
            var i = 0
            while i < chars.count {
                let c = chars[i]
                if c == "+" { out.append(UInt8(ascii: " ")); i += 1; continue }
                if c == "%", i + 2 < chars.count, let hi = hex(chars[i + 1]), let lo = hex(chars[i + 2]) {
                    out.append(UInt8(hi << 4 | lo)); i += 3; continue
                }
                out.append(UInt8(c.asciiValue ?? 0)); i += 1
            }
            return out
        }

        private func hex(_ c: Character) -> Int? {
            switch c {
            case "0"..."9": return Int(c.asciiValue!) - 48
            case "a"..."f": return Int(c.asciiValue!) - 97 + 10
            case "A"..."F": return Int(c.asciiValue!) - 65 + 10
            default: return nil
            }
        }
    }

    // ---- Aria2Seeder ----
    private final class Aria2Seeder: @unchecked Sendable {
        private let process: Process
        private let logPath: String

        init(process: Process, logPath: String) { self.process = process; self.logPath = logPath }

        static func start(aria2Path: String, torrentPath: String, dataDir: String,
                          announceUrl: String, listenPort: Int, logPath: String) throws -> Aria2Seeder {
            let args = [
                "--enable-dht=false", "--bt-enable-lpd=false", "--enable-peer-exchange=false",
                "--listen-port=\(listenPort)", "--bt-tracker=\(announceUrl)",
                "--seed-ratio=0.0", "--seed-time=525600", "--check-integrity=true", "--file-allocation=none",
                "--console-log-level=warn", "--summary-interval=0",
                "--log=\(logPath)", "--log-level=info", "--dir=\(dataDir)", torrentPath
            ]
            let p = Process()
            p.executableURL = URL(fileURLWithPath: aria2Path)
            p.arguments = args
            p.currentDirectoryURL = URL(fileURLWithPath: dataDir)
            // 直接拉起 aria2c 要指向同目录 lib/ossl-modules，否则 OpenSSL legacy provider 加载失败
            let modulesDir = (aria2Path as NSString).deletingLastPathComponent + "/lib/ossl-modules"
            if FileManager.default.fileExists(atPath: modulesDir) {
                var env = ProcessInfo.processInfo.environment
                env["OPENSSL_MODULES"] = modulesDir
                p.environment = env
            }
            p.standardOutput = Pipe(); p.standardError = Pipe()
            try p.run()
            return Aria2Seeder(process: p, logPath: logPath)
        }

        func readLog() -> String {
            (try? String(contentsOfFile: logPath, encoding: .utf8)) ?? ""
        }

        func dispose() {
            if process.isRunning { process.terminate() }
        }
    }

    private func buildMagnet(_ fx: TorrentFixture, announceUrl: String) -> String {
        "magnet:?xt=urn:btih:\(fx.infoHashHex)&dn=\(fx.name)&tr=\(announceUrl)"
    }

    private func startEngine(_ workDir: String, _ dl: String, seedEnabled: Bool, btPort: Int, rpcPort: Int,
                             store: TaskStore? = nil) async throws -> DownloadEngine {
        var cfg = EngineConfig(aria2Path: aria2Path, workDir: workDir,
                               defaultDownloadDir: dl, rpcSecret: "test-secret-123")
        cfg.rpcPort = rpcPort
        cfg.maxConcurrentDownloads = 3
        cfg.defaultConnections = 4
        cfg.pollIntervalMs = 300
        cfg.btEnabled = true
        cfg.btListenPort = btPort
        cfg.btSeedEnabled = seedEnabled
        cfg.seedRatio = seedEnabled ? 9999 : 1.0
        let engine = DownloadEngine(config: cfg, store: store ?? TaskStore(filePath: workDir + "/tasks.json"))
        try await engine.start()
        return engine
    }

    func testMagnetTwoPhaseDownloadAndSeeding() async throws {
        let workDir = tempDir()
        let dl = workDir + "/downloads"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workDir) }

        let content = Data(repeating: 0xAB, count: 512 * 1024)
        let tracker = try MiniTracker()
        defer { tracker.dispose() }
        let fx = buildTorrent(name: "kokona-magnet-test.bin", content: content, announceUrl: tracker.announceUrl)
        let torrentPath = workDir + "/\(fx.name).torrent"
        try fx.torrentBytes.write(to: URL(fileURLWithPath: torrentPath))
        let dataDir = workDir + "/seeder"
        try FileManager.default.createDirectory(atPath: dataDir, withIntermediateDirectories: true)
        try content.write(to: URL(fileURLWithPath: dataDir + "/\(fx.name)"))

        let seederPort = freePort()
        let seeder = try Aria2Seeder.start(aria2Path: aria2Path, torrentPath: torrentPath,
                                           dataDir: dataDir, announceUrl: tracker.announceUrl,
                                           listenPort: seederPort, logPath: workDir + "/seeder.log")
        defer { seeder.dispose() }
        let peerOk = await tracker.waitForPeer(fx.infoHashHex, timeoutMs: 20000)
        XCTAssertTrue(peerOk, "做种进程 20s 内未注册到 tracker。日志:\n\(seeder.readLog())")

        let store = TaskStore(filePath: workDir + "/tasks.json")
        let engine = try await startEngine(workDir, dl, seedEnabled: true, btPort: freePort(), rpcPort: freePort(),
                                           store: store)
        defer { Task { await engine.dispose() } }

        let eventsBox = AtomicBox<[EngineEvent]>([])
        engine.onEvent { e in
            var cur = eventsBox.get(); cur.append(e); eventsBox.set(cur)
        }

        let magnet = buildMagnet(fx, announceUrl: tracker.announceUrl)
        let added = try await engine.addTask(NewTaskRequest(urls: [magnet], directory: dl))
        XCTAssertTrue(added.isBt)

        // 等派生的真实任务进入 Seeding
        let deadline = Date().addingTimeInterval(90)
        var final: DownloadTaskInfo?
        while Date() < deadline {
            let all = await engine.getAllTasks()
            if let t = all.first(where: { $0.name == fx.name && $0.state == .seeding }) { final = t; break }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        let allTasks = await engine.getAllTasks()
        XCTAssertNotNil(final, "磁力未进入 Seeding；最后任务: \(allTasks.map { "\($0.gid):\($0.state):\($0.name)" })")
        XCTAssertEqual(final!.state, .seeding)
        XCTAssertTrue(final!.isBt)
        XCTAssertNotEqual(added.gid, final!.gid)
        XCTAssertEqual(final!.numPieces, fx.numPieces)
        XCTAssertEqual(final!.totalLength, Int64(content.count))
        XCTAssertEqual(final!.bitField, fullBitField(fx.numPieces))

        let newTaskEvent = eventsBox.get().first { $0.kind == .taskChanged && $0.isNewTask && $0.task?.gid == final!.gid }
        XCTAssertNotNil(newTaskEvent, "派生任务应产生 isNewTask 事件")
        XCTAssertEqual(newTaskEvent?.task?.taskNumber, final!.taskNumber,
                       "首次快照的派生任务 taskNumber 应与首次事件一致")
        XCTAssertEqual(store.getMeta(final!.gid)?.taskNumber, final!.taskNumber,
                       "首次快照的派生任务 taskNumber 应与持久化 TaskMeta 一致")

        XCTAssertTrue(eventsBox.get().contains(where: { $0.kind == .taskRemoved && $0.task?.gid == added.gid }))

        try? await Task.sleep(nanoseconds: 800_000_000)
        let polledAgain = await engine.getTask(final!.gid)
        XCTAssertEqual(polledAgain?.taskNumber, final!.taskNumber, "后续轮询不应改变派生任务 taskNumber")

        let downloaded = try Data(contentsOf: URL(fileURLWithPath: dl + "/\(fx.name)"))
        XCTAssertEqual(downloaded, content)
    }

    func testTorrentDirectAddSeedDisabledCompletes() async throws {
        let workDir = tempDir()
        let dl = workDir + "/downloads"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workDir) }

        let content = Data(repeating: 0xCD, count: 256 * 1024 + 777)
        let tracker = try MiniTracker()
        defer { tracker.dispose() }
        let fx = buildTorrent(name: "kokona-torrent-test.bin", content: content, announceUrl: tracker.announceUrl)
        let torrentPath = workDir + "/\(fx.name).torrent"
        try fx.torrentBytes.write(to: URL(fileURLWithPath: torrentPath))
        let dataDir = workDir + "/seeder"
        try FileManager.default.createDirectory(atPath: dataDir, withIntermediateDirectories: true)
        try content.write(to: URL(fileURLWithPath: dataDir + "/\(fx.name)"))

        let seeder = try Aria2Seeder.start(aria2Path: aria2Path, torrentPath: torrentPath,
                                           dataDir: dataDir, announceUrl: tracker.announceUrl,
                                           listenPort: freePort(), logPath: workDir + "/seeder.log")
        defer { seeder.dispose() }
        let peerOk = await tracker.waitForPeer(fx.infoHashHex, timeoutMs: 20000)
        XCTAssertTrue(peerOk, "做种进程未注册 tracker")

        let engine = try await startEngine(workDir, dl, seedEnabled: false, btPort: freePort(), rpcPort: freePort())
        defer { Task { await engine.dispose() } }

        let added = try await engine.addTorrent(fx.torrentBytes, req: NewTaskRequest(urls: [torrentPath], directory: dl))
        XCTAssertTrue(added.isBt)

        let deadline = Date().addingTimeInterval(90)
        var final: DownloadTaskInfo?
        while Date() < deadline {
            let t = await engine.getTask(added.gid)
            if let t, t.state == TaskState.completed { final = t; break }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        XCTAssertNotNil(final, "种子未完成")
        XCTAssertEqual(final!.state, .completed)
        XCTAssertTrue(final!.isBt)
        XCTAssertEqual(final!.numPieces, fx.numPieces)
        XCTAssertEqual(final!.totalLength, Int64(content.count))
        let downloaded = try Data(contentsOf: URL(fileURLWithPath: dl + "/\(fx.name)"))
        XCTAssertEqual(downloaded, content)
    }

    /// 做种任务跨重启保留：重启后自动恢复做种，做种文件被删则标失败。
    func testSeedingTaskSurvivesRestart() async throws {
        let workDir = tempDir()
        let dl = workDir + "/downloads"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workDir) }

        let content = Data(repeating: 0x5A, count: 512 * 1024)
        let tracker = try MiniTracker()
        defer { tracker.dispose() }
        let fx = buildTorrent(name: "kokona-seed-restart.bin", content: content, announceUrl: tracker.announceUrl)
        let torrentPath = workDir + "/\(fx.name).torrent"
        try fx.torrentBytes.write(to: URL(fileURLWithPath: torrentPath))
        let dataDir = workDir + "/seeder"
        try FileManager.default.createDirectory(atPath: dataDir, withIntermediateDirectories: true)
        try content.write(to: URL(fileURLWithPath: dataDir + "/\(fx.name)"))

        let seeder = try Aria2Seeder.start(aria2Path: aria2Path, torrentPath: torrentPath,
                                           dataDir: dataDir, announceUrl: tracker.announceUrl,
                                           listenPort: freePort(), logPath: workDir + "/seeder.log")
        defer { seeder.dispose() }
        let peerOk = await tracker.waitForPeer(fx.infoHashHex, timeoutMs: 20000)
        XCTAssertTrue(peerOk, "做种进程未注册 tracker")

        let storePath = workDir + "/tasks.json"
        let store1 = TaskStore(filePath: storePath)
        let engine1 = try await startEngine(workDir, dl, seedEnabled: true, btPort: freePort(),
                                            rpcPort: freePort(), store: store1)
        let magnet = buildMagnet(fx, announceUrl: tracker.announceUrl)
        _ = try await engine1.addTask(NewTaskRequest(urls: [magnet], directory: dl))

        var first: DownloadTaskInfo?
        let deadline1 = Date().addingTimeInterval(90)
        while Date() < deadline1 {
            let all = await engine1.getAllTasks()
            if let t = all.first(where: { $0.name == fx.name && $0.state == .seeding }) { first = t; break }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        XCTAssertNotNil(first, "首次启动未进入做种")
        guard let first else { return }
        let firstNum = first.taskNumber
        let cachedTorrent = workDir + "/torrents/\(fx.infoHashHex.lowercased()).torrent"
        XCTAssertTrue(FileManager.default.fileExists(atPath: cachedTorrent), "种子元数据应缓存到引擎目录")
        XCTAssertFalse(FileManager.default.fileExists(atPath: dl + "/\(fx.infoHashHex).torrent"),
                       "下载目录不应残留 .torrent 文件")
        store1.saveNow()
        await engine1.dispose()

        let store2 = TaskStore(filePath: storePath)
        let engine2 = try await startEngine(workDir, dl, seedEnabled: true, btPort: freePort(),
                                            rpcPort: freePort(), store: store2)
        var restored: DownloadTaskInfo?
        let deadline2 = Date().addingTimeInterval(60)
        while Date() < deadline2 {
            let all = await engine2.getAllTasks()
            if let t = all.first(where: { $0.name == fx.name && $0.state == .seeding }) { restored = t; break }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        if restored == nil {
            let all = await engine2.getAllTasks()
            XCTFail("重启后未恢复做种；当前任务: \(all.map { "\($0.gid):\($0.state):\($0.name):\($0.progress)" })")
        }
        if let restored {
            XCTAssertEqual(restored.taskNumber, firstNum, "恢复后应沿用原任务编号")
            XCTAssertTrue(restored.isBt)
            XCTAssertEqual(restored.totalLength, Int64(content.count))
            XCTAssertEqual(restored.completedLength, Int64(content.count))
            XCTAssertEqual(restored.progress, 1.0)
            XCTAssertEqual(restored.infoHash?.lowercased(), fx.infoHashHex.lowercased())
        }
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: dl + "/\(fx.name)")), content)
        store2.saveNow()
        await engine2.dispose()

        // 第三次启动前删掉做种文件：应标失败，不重新下载
        try FileManager.default.removeItem(atPath: dl + "/\(fx.name)")
        let store3 = TaskStore(filePath: storePath)
        let engine3 = try await startEngine(workDir, dl, seedEnabled: true, btPort: freePort(),
                                            rpcPort: freePort(), store: store3)
        defer { Task { await engine3.dispose() } }
        var failed: DownloadTaskInfo?
        let deadline3 = Date().addingTimeInterval(30)
        while Date() < deadline3 {
            let all = await engine3.getAllTasks()
            if let t = all.first(where: { $0.name == fx.name && $0.state == .failed }) { failed = t; break }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        XCTAssertNotNil(failed, "做种文件缺失时应标失败")
        XCTAssertTrue(failed?.errorMessage?.contains("做种文件已不存在") == true,
                      "msg=\(failed?.errorMessage ?? "nil")")
        XCTAssertFalse(FileManager.default.fileExists(atPath: dl + "/\(fx.name)"), "文件缺失时不应重新下载")
    }

    /// 恢复做种校验期间要暴露 isVerifying / verifiedLength。
    func testRestoreSeedingExposesVerificationProgress() async throws {
        let workDir = tempDir()
        let dl = workDir + "/downloads"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workDir) }

        // 2GB 稀疏全零文件，校验够慢又不占磁盘
        let size: Int64 = 2 * 1024 * 1024 * 1024
        let pieceLength = 1024 * 1024
        let name = "verify-restore.bin"
        let filePath = dl + "/" + name
        FileManager.default.createFile(atPath: filePath, contents: nil)
        let fh = try FileHandle(forWritingTo: URL(fileURLWithPath: filePath))
        try fh.truncate(atOffset: UInt64(size))
        try fh.close()

        let zeroPiece = Data(repeating: 0, count: pieceLength)
        let digest = sha1Bytes([UInt8](zeroPiece))
        let pieceCount = Int(size) / pieceLength
        var pieces: [UInt8] = []
        pieces.reserveCapacity(pieceCount * 20)
        for _ in 0..<pieceCount { pieces += digest }
        let info = Bencode.encodeDict([
            ("length", bencodeInt(size)),
            ("name", bencodeString(name)),
            ("piece length", bencodeInt(Int64(pieceLength))),
            ("pieces", bencodeBytes(pieces))
        ])
        let torrent = Bencode.encodeDict([
            ("announce", bencodeString("http://127.0.0.1:9/announce")),
            ("info", info)
        ])
        let hash = sha1Bytes(info).map { String(format: "%02x", $0) }.joined()

        let torrentDir = workDir + "/torrents"
        try FileManager.default.createDirectory(atPath: torrentDir, withIntermediateDirectories: true)
        try Data(torrent).write(to: URL(fileURLWithPath: torrentDir + "/" + hash + ".torrent"))
        let storePath = workDir + "/tasks.json"
        let seedStore = TaskStore(filePath: storePath)
        seedStore.addMeta("old-seeding-gid", meta: TaskMeta(
            gid: "old-seeding-gid", taskNumber: 424242, name: name, urls: [],
            addedAt: Date(), finishedAt: nil, finalState: TaskState.seeding.rawValue,
            isBt: true, sourceMagnet: nil, totalLength: size, completedLength: size,
            filePath: filePath, dir: dl, infoHash: hash))
        seedStore.saveNow()

        let engine = try await startEngine(workDir, dl, seedEnabled: true, btPort: freePort(),
                                           rpcPort: freePort(), store: TaskStore(filePath: storePath))
        defer { Task { await engine.dispose() } }

        var sawVerifying = false
        var maxVerified: Int64 = 0
        var final: DownloadTaskInfo?
        let deadline = Date().addingTimeInterval(40)
        while Date() < deadline {
            let all = await engine.getAllTasks()
            for t in all where t.name == name {
                if t.isVerifying {
                    sawVerifying = true
                    maxVerified = max(maxVerified, t.verifiedLength)
                }
                if t.state == .seeding { final = t }
            }
            if final != nil { break }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTAssertTrue(sawVerifying, "校验期间应能观察到 isVerifying")
        XCTAssertGreaterThan(maxVerified, 0, "校验期间应上报 verifiedLength")
        XCTAssertNotNil(final, "校验完成后应进入做种")
        XCTAssertEqual(final?.taskNumber, 424242)
        XCTAssertFalse(final?.isVerifying ?? true, "进入做种后不应再标记校验中")
    }

    func testSetBtTrackersHotUpdateAppliesToAria2() async throws {
        let workDir = tempDir()
        let dl = workDir + "/downloads"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workDir) }

        let rpcPort = freePort()
        let engine = try await startEngine(workDir, dl, seedEnabled: false, btPort: freePort(), rpcPort: rpcPort)
        defer { Task { await engine.dispose() } }

        let client = Aria2RpcClient(port: rpcPort, secret: "test-secret-123", log: nil)
        defer { client.dispose() }

        let tracker = "http://127.0.0.1:9/announce"
        await engine.setBtTrackers(tracker)

        var applied = ""
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if let opts = try? await client.call("aria2.getGlobalOption", ct: CancellationToken()) as? [String: Any],
               let value = opts["bt-tracker"] as? String {
                applied = value
                if value.contains(tracker) { break }
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTAssertTrue(applied.contains(tracker),
                      "setBtTrackers 应通过 aria2.changeGlobalOption 热更新 bt-tracker，实际: \(applied)")

        // 传入 nil 应清空 tracker
        await engine.setBtTrackers(nil)
        var cleared: String?
        let clearDeadline = Date().addingTimeInterval(5)
        while Date() < clearDeadline {
            if let opts = try? await client.call("aria2.getGlobalOption", ct: CancellationToken()) as? [String: Any],
               let value = opts["bt-tracker"] as? String, value.isEmpty {
                cleared = value
                break
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTAssertEqual(cleared, "", "setBtTrackers(nil) 应清空 aria2 的 bt-tracker 配置")
    }

    private func fullBitField(_ numPieces: Int) -> String {
        // 每片 1 bit，高位在前，按字节对齐
        let bytes = (numPieces + 7) / 8
        var out = [UInt8](repeating: 0, count: bytes)
        for i in 0..<numPieces {
            out[i / 8] |= UInt8(0x80 >> (i % 8))
        }
        return out.map { String(format: "%02x", $0) }.joined()
    }
}
