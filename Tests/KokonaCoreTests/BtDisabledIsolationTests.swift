import XCTest
import Network
import Darwin
@testable import KokonaCore

/// 关闭 BT 后要显式关掉 DHT/PEX/LPD，并过滤旧会话里的 BT 条目，避免仍有 P2P 流量。
final class BtDisabledIsolationTests: XCTestCase {
    private var realAria2: String { TestAria2.path }

    private func tempDir() -> String {
        let dir = "/tmp/kokona_c33_" + UUID().uuidString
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

    private func makeConfig(workDir: String, dl: String, btEnabled: Bool, rpcPort: Int = 16801) -> EngineConfig {
        var cfg = EngineConfig(aria2Path: realAria2, workDir: workDir,
                               defaultDownloadDir: dl, rpcSecret: "test-secret-123")
        cfg.rpcPort = rpcPort
        cfg.btEnabled = btEnabled
        return cfg
    }

    // MARK: - buildArgs

    func testBuildArgsDisablesBtAndPinsDhtWhenBtDisabled() {
        let cfg = makeConfig(workDir: "/tmp/c33-w", dl: "/tmp/c33-d", btEnabled: false)
        let args = Aria2Process.buildArgs(config: cfg,
                                         sessionFile: "/tmp/c33-w/aria2.session",
                                         logFile: "/tmp/c33-w/aria2.log")
        XCTAssertTrue(args.contains("--enable-dht=false"), "关闭 BT 后必须显式关闭 DHT：\(args)")
        XCTAssertTrue(args.contains("--enable-dht6=false"), "关闭 BT 后必须显式关闭 DHT6：\(args)")
        XCTAssertTrue(args.contains("--enable-peer-exchange=false"), "关闭 BT 后必须显式关闭 PEX：\(args)")
        XCTAssertTrue(args.contains("--bt-enable-lpd=false"), "关闭 BT 后必须显式关闭 LPD：\(args)")
        XCTAssertTrue(args.contains("--follow-torrent=false"), "关闭 BT 后不得把 .torrent 下载转成 BT 任务：\(args)")
        XCTAssertTrue(args.contains("--dht-file-path=/tmp/c33-w/dht.dat"),
                      "DHT 文件路径必须固定到工作目录：\(args)")

        let forbidden = ["--enable-dht=true", "--enable-dht6=true", "--enable-peer-exchange=true",
                         "--bt-enable-lpd=true", "--follow-torrent=mem"]
        for flag in forbidden {
            XCTAssertFalse(args.contains(flag), "btEnabled=false 时不得下发 \(flag)：\(args)")
        }
        for prefix in ["--listen-port=", "--dht-listen-port=", "--bt-max-peers=",
                       "--seed-ratio=", "--seed-time=", "--bt-tracker=", "--dht-entry-point="] {
            XCTAssertFalse(args.contains(where: { $0.hasPrefix(prefix) }),
                           "btEnabled=false 时不得下发 \(prefix)*：\(args)")
        }
    }

    func testBuildArgsKeepsBtFlagsWhenBtEnabled() {
        var cfg = makeConfig(workDir: "/tmp/c33-w", dl: "/tmp/c33-d", btEnabled: true)
        cfg.btListenPort = 51413
        cfg.btSeedEnabled = false
        let args = Aria2Process.buildArgs(config: cfg,
                                         sessionFile: "/tmp/c33-w/aria2.session",
                                         logFile: "/tmp/c33-w/aria2.log")
        XCTAssertTrue(args.contains("--enable-dht=true"))
        XCTAssertTrue(args.contains("--enable-peer-exchange=true"))
        XCTAssertTrue(args.contains("--bt-enable-lpd=true"))
        XCTAssertTrue(args.contains("--listen-port=51413"))
        XCTAssertTrue(args.contains("--dht-listen-port=51413"))
        XCTAssertTrue(args.contains("--dht-file-path=/tmp/c33-w/dht.dat"))
        XCTAssertTrue(args.contains("--dht-entry-point=router.bittorrent.com:6881"))
        XCTAssertTrue(args.contains("--follow-torrent=mem"))
        XCTAssertTrue(args.contains("--seed-time=0"))
        XCTAssertFalse(args.contains("--enable-dht=false"))
        XCTAssertFalse(args.contains("--enable-peer-exchange=false"))
        XCTAssertFalse(args.contains("--bt-enable-lpd=false"))
        XCTAssertFalse(args.contains("--follow-torrent=false"))
    }

    // MARK: - 会话过滤（纯函数）

    func testIsBtSessionURI() {
        XCTAssertTrue(Aria2Process.isBtSessionURI("magnet:?xt=urn:btih:abc"))
        XCTAssertTrue(Aria2Process.isBtSessionURI("MAGNET:?xt=urn:btih:abc"))
        XCTAssertTrue(Aria2Process.isBtSessionURI("/tmp/dl/abc123.torrent"))
        XCTAssertTrue(Aria2Process.isBtSessionURI("file:///tmp/dl/ABC.TORRENT"))
        XCTAssertFalse(Aria2Process.isBtSessionURI("http://example.com/file.bin"))
        XCTAssertFalse(Aria2Process.isBtSessionURI("https://example.com/file.torrent"))
        XCTAssertFalse(Aria2Process.isBtSessionURI("ftp://example.com/file.bin"))
        XCTAssertFalse(Aria2Process.isBtSessionURI(""))

        // TAB 分隔多个 URI 时，任一项是 BT 就整条过滤
        XCTAssertTrue(Aria2Process.isBtSessionURI("http://example.com/a.bin\t/tmp/dl/b.torrent"))
        XCTAssertTrue(Aria2Process.isBtSessionURI("http://example.com/a.bin\tmagnet:?xt=urn:btih:abc\t"))
        XCTAssertFalse(Aria2Process.isBtSessionURI("http://example.com/a.bin\t\n"))
        XCTAssertFalse(Aria2Process.isBtSessionURI("http://example.com/a.bin\tftp://example.com/b.bin\t"))

        // 引号路径、# 号、query/fragment 尾巴和大写后缀
        XCTAssertTrue(Aria2Process.isBtSessionURI("\"/tmp/dl/abc.torrent\""))
        XCTAssertTrue(Aria2Process.isBtSessionURI("'/tmp/dl/abc.torrent'"))
        XCTAssertTrue(Aria2Process.isBtSessionURI("/tmp/dl/a#b.torrent"), "路径中 # 在 .torrent 之前仍应识别")
        XCTAssertTrue(Aria2Process.isBtSessionURI("/tmp/dl/a.torrent?x=1"))
        XCTAssertTrue(Aria2Process.isBtSessionURI("/tmp/dl/a.torrent#y"))
        XCTAssertTrue(Aria2Process.isBtSessionURI("/tmp/dl/A.TORRENT"))
        XCTAssertFalse(Aria2Process.isBtSessionURI("/tmp/dl/a#b.txt"))
        XCTAssertFalse(Aria2Process.isBtSessionURI("\"/tmp/dl/a.bin\""))
    }

    func testPurgeBtSessionEntriesKeepsHttpFtpAndPreservesOptions() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let sessionFile = dir + "/aria2.session"
        let httpBlock = "http://example.invalid/plain.bin\t\n gid=1111111111111111\n dir=\(dir)\n enable-peer-exchange=true"
        let ftpBlock = "ftp://example.invalid/plain2.bin\n gid=2222222222222222\n dir=\(dir)"
        let magnetBlock = "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567&dn=x\n gid=3333333333333333\n dir=\(dir)"
        let torrentBlock = "\(dir)/abcdef.torrent\n gid=4444444444444444\n dir=\(dir)"
        let fileURLTorrentBlock = "file://\(dir)/ABCDEF.TORRENT\n gid=5555555555555555\n dir=\(dir)"
        let input = [httpBlock, magnetBlock, ftpBlock, torrentBlock, fileURLTorrentBlock]
            .joined(separator: "\n\n") + "\n"
        try input.write(toFile: sessionFile, atomically: true, encoding: .utf8)

        // 不依赖墓碑，直接过滤
        let removed = Aria2Process.purgeBtSessionEntries(sessionFile)
        XCTAssertEqual(removed, .filtered(3), "应移除磁力与本地 .torrent 条目（含 file:// 与大写后缀）")

        let after = try String(contentsOfFile: sessionFile, encoding: .utf8)
        XCTAssertTrue(after.contains(httpBlock), "普通 HTTP 条目及其选项行应原样保留：\(after)")
        XCTAssertTrue(after.contains(ftpBlock), "普通 FTP 条目及其选项行应原样保留：\(after)")
        XCTAssertFalse(after.lowercased().contains("magnet:"), "磁力条目应被移除：\(after)")
        XCTAssertFalse(after.lowercased().contains(".torrent"), "种子条目应被移除：\(after)")
        XCTAssertFalse(FileManager.default.fileExists(atPath: sessionFile + ".tmp"), "不应残留临时文件")

        let again = Aria2Process.purgeBtSessionEntries(sessionFile)
        XCTAssertEqual(again, .unchanged)
        XCTAssertEqual(try String(contentsOfFile: sessionFile, encoding: .utf8), after)
    }

    /// 带 BT 选项或多 URI 含种子的条目要过滤，follow-torrent=false 的保留。
    func testPurgeBtSessionEntriesFiltersBtOptionLinesAndMultiUriBlocks() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let sessionFile = dir + "/aria2.session"
        let keepOptFalse = "http://example.invalid/keep-opt.bin\n gid=1000000000000001\n dir=\(dir)\n follow-torrent=false"
        let keepMetaFalse = "http://example.invalid/keep-meta.bin\n gid=1000000000000002\n dir=\(dir)\n bt-metadata-only=false"
        let keepMultiHttp = "http://example.invalid/m1.bin\thttp://example.invalid/m2.bin\t\n gid=1000000000000003\n dir=\(dir)"
        let dropFollowMem = "http://example.invalid/drop-follow.bin\n gid=2000000000000001\n dir=\(dir)\n follow-torrent=mem"
        let dropFollowTrue = "http://example.invalid/drop-follow2.bin\n gid=2000000000000002\n dir=\(dir)\n follow-torrent=true"
        let dropMetaOnly = "http://example.invalid/drop-meta.bin\n gid=2000000000000003\n dir=\(dir)\n bt-metadata-only=true"
        let dropMultiUri = "http://example.invalid/mixed.bin\t/tmp/mixed.torrent\n gid=2000000000000004\n dir=\(dir)"
        let dropQuotedTorrent = "\"/tmp/quoted path.torrent\"\n gid=2000000000000005\n dir=\(dir)"
        let input = [keepOptFalse, keepMetaFalse, keepMultiHttp,
                     dropFollowMem, dropFollowTrue, dropMetaOnly, dropMultiUri, dropQuotedTorrent]
            .joined(separator: "\n\n") + "\n"
        try input.write(toFile: sessionFile, atomically: true, encoding: .utf8)

        let result = Aria2Process.purgeBtSessionEntries(sessionFile)
        XCTAssertEqual(result, .filtered(5), "应过滤 5 条 BT 语义条目（follow-torrent 未关闭 / bt-metadata-only=true / 多 URI 含种子 / 带引号种子）")
        let after = try String(contentsOfFile: sessionFile, encoding: .utf8)
        XCTAssertTrue(after.contains(keepOptFalse), "follow-torrent=false 的普通条目应保留：\(after)")
        XCTAssertTrue(after.contains(keepMetaFalse), "bt-metadata-only=false 的普通条目应保留：\(after)")
        XCTAssertTrue(after.contains(keepMultiHttp), "全为 HTTP 的多 URI 条目应保留：\(after)")
        XCTAssertFalse(after.contains("drop-follow.bin"), "follow-torrent=mem 条目应被过滤：\(after)")
        XCTAssertFalse(after.contains("drop-follow2.bin"), "follow-torrent=true 条目应被过滤：\(after)")
        XCTAssertFalse(after.contains("drop-meta.bin"), "bt-metadata-only=true 条目应被过滤：\(after)")
        XCTAssertFalse(after.contains("mixed.bin"), "多 URI 中含种子的条目应整条过滤：\(after)")
        XCTAssertFalse(after.contains("quoted path"), "带引号的种子路径应被过滤：\(after)")
        XCTAssertFalse(after.lowercased().contains(".torrent"), "所有种子条目应移除：\(after)")
    }

    // MARK: - 真实 aria2 不加载 BT 条目

    func testStartWithBtDisabledDoesNotLoadBtSessionEntries() async throws {
        _ = try TestAria2.requirePath()
        let workDir = tempDir()
        let dl = workDir + "/downloads"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workDir) }

        let server = try TestFileServer()
        defer { server.dispose() }
        // 卡住正文让任务保持 active，便于观察
        server.addFile("keep.bin", Data(repeating: 7, count: 64 * 1024), chunkBytes: 1, stallAfterBytes: 1)
        let httpURL = server.url("keep.bin")

        // 模拟旧会话：HTTP、磁力、.torrent 混合
        let sessionFile = workDir + "/aria2.session"
        let legacyTorrent = workDir + "/legacy.torrent"
        try Data("d4:infod4:name4:x12:piece lengthi1e6:lengthi0e4:pieces20:00000000000000000000ee".utf8)
            .write(to: URL(fileURLWithPath: legacyTorrent))
        let sessionText = """
        \(httpURL)\t
         gid=a1b2c3d4e5f60001
         dir=\(dl)

        magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567&dn=legacy-magnet
         gid=a1b2c3d4e5f60002
         dir=\(dl)

        \(legacyTorrent)
         gid=a1b2c3d4e5f60003
         dir=\(dl)
        """ + "\n"
        try sessionText.write(toFile: sessionFile, atomically: true, encoding: .utf8)

        let logs = AtomicBox<[String]>([])
        var cfg = makeConfig(workDir: workDir, dl: dl, btEnabled: false, rpcPort: freePort())
        cfg.pollIntervalMs = 100
        let proc = Aria2Process(config: cfg, log: { line in
            var cur = logs.get(); cur.append(line); logs.set(cur)
        })
        defer { proc.killNow() }
        try proc.start()
        let client = Aria2RpcClient(port: cfg.rpcPort, secret: cfg.rpcSecret, log: nil)
        try await proc.waitForReady(client: client)

        var loaded: [[String: Any]] = []
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            let all = (try? await client.tellAll(ct: CancellationToken())) ?? (active: [], waiting: [], stopped: [])
            loaded = all.active + all.waiting + all.stopped
            if !loaded.isEmpty { break }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        let urisFlat = loaded.flatMap { raw -> [String] in
            let files = raw["files"] as? [[String: Any]] ?? []
            return files.flatMap { f in
                ((f["uris"] as? [[String: Any]]) ?? []).compactMap { $0["uri"] as? String }
            }
        }
        XCTAssertTrue(urisFlat.contains(where: { $0.contains("keep.bin") || $0.contains("127.0.0.1:\(server.port)") }),
                      "普通 HTTP 条目应被加载，实际任务: \(loaded)")
        for raw in loaded {
            let infoHash = raw["infoHash"] as? String ?? ""
            XCTAssertTrue(infoHash.isEmpty, "btEnabled=false 时不应加载任何 BT/磁力任务：\(raw)")
            XCTAssertNil(raw["bittorrent"], "btEnabled=false 时不应出现 bittorrent 任务：\(raw)")
            XCTAssertFalse((raw["status"] as? String ?? "") == "error",
                           "被过滤掉的旧 BT 条目不应以失败任务形式出现：\(raw)")
        }
        XCTAssertEqual(loaded.count, 1, "会话中仅普通 HTTP 条目应被加载：\(urisFlat)")

        let afterSession = (try? String(contentsOfFile: sessionFile, encoding: .utf8)) ?? ""
        XCTAssertTrue(afterSession.contains("keep.bin"), "普通 HTTP 条目应保留在会话文件：\(afterSession)")
        XCTAssertFalse(afterSession.lowercased().contains("magnet:"), "磁力条目应被过滤：\(afterSession)")
        XCTAssertFalse(afterSession.contains(legacyTorrent), "本地 .torrent 条目应被过滤：\(afterSession)")
        XCTAssertFalse(FileManager.default.fileExists(atPath: sessionFile + ".tmp"), "原子落盘不应残留临时文件")

        let joinedLogs = logs.get().joined(separator: "\n")
        XCTAssertTrue(joinedLogs.contains("BitTorrent"), "应记录过滤日志：\(joinedLogs)")
        await proc.stop(client: client)
        client.dispose()
    }

    // MARK: - 过滤失败 fail-closed

    /// 会话文件无法解码时返回 failed，改用空会话启动，旧条目不会被加载。
    func testStartWithUndecodableSessionFailsClosedByEmptySession() async throws {
        _ = try TestAria2.requirePath()
        let workDir = tempDir()
        let dl = workDir + "/downloads"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        let sessionFile = workDir + "/aria2.session"
        var sessionBytes = Data(("magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567&dn=legacy-magnet\n"
            + " gid=a1b2c3d4e5f60101\n dir=\(dl)\n").utf8)
        sessionBytes.append(contentsOf: [0xFF, 0xFE, 0x0A])
        try sessionBytes.write(to: URL(fileURLWithPath: sessionFile))
        defer { try? FileManager.default.removeItem(atPath: workDir) }

        XCTAssertEqual(Aria2Process.purgeBtSessionEntries(sessionFile), .failed,
                       "会话文件无法解码时必须返回 failed（不能与无 BT 条目混淆）")

        let logs = AtomicBox<[String]>([])
        let cfg = makeConfig(workDir: workDir, dl: dl, btEnabled: false, rpcPort: freePort())
        let proc = Aria2Process(config: cfg, log: { line in
            var cur = logs.get(); cur.append(line); logs.set(cur)
        })
        defer { proc.killNow() }
        try proc.start()
        let client = Aria2RpcClient(port: cfg.rpcPort, secret: cfg.rpcSecret, log: nil)
        try await proc.waitForReady(client: client)

        let all = (try? await client.tellAll(ct: CancellationToken())) ?? (active: [], waiting: [], stopped: [])
        let loaded = all.active + all.waiting + all.stopped
        XCTAssertTrue(loaded.isEmpty, "过滤失败后不得加载旧 BT/磁力会话：\(loaded)")
        for raw in loaded {
            XCTAssertTrue((raw["infoHash"] as? String ?? "").isEmpty)
            XCTAssertNil(raw["bittorrent"])
        }
        let after = (try? String(contentsOfFile: sessionFile, encoding: .utf8)) ?? "<unreadable>"
        XCTAssertEqual(after, "", "过滤失败时应改用空会话文件启动 aria2，实际: \(after)")
        let joinedLogs = logs.get().joined(separator: "\n")
        XCTAssertTrue(joinedLogs.contains("过滤失败") && joinedLogs.contains("改用空会话"),
                      "失败应记录改用空会话的日志：\(joinedLogs)")
        await proc.stop(client: client)
        client.dispose()
    }

    /// 会话文件不可覆盖时无法置空，跳过 --input-file 启动，旧会话不会被加载。
    func testStartWithUnreplaceableSessionSkipsInputFile() async throws {
        _ = try TestAria2.requirePath()
        try XCTSkipIf(geteuid() == 0, "root 可覆盖 immutable/mode 000 文件，跳过该场景")
        let workDir = tempDir()
        let dl = workDir + "/downloads"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        let sessionFile = workDir + "/aria2.session"
        let sessionText = """
        magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567&dn=legacy-magnet
         gid=a1b2c3d4e5f60201
         dir=\(dl)
        """ + "\n"
        try sessionText.write(toFile: sessionFile, atomically: true, encoding: .utf8)
        XCTAssertEqual(chmod(sessionFile, 0), 0)
        XCTAssertEqual(chflags(sessionFile, UInt32(UF_IMMUTABLE)), 0, "应能将会话文件设为不可修改")
        defer {
            _ = chflags(sessionFile, 0)
            _ = chmod(sessionFile, 0o600)
            try? FileManager.default.removeItem(atPath: workDir)
        }

        XCTAssertEqual(Aria2Process.purgeBtSessionEntries(sessionFile), .failed)
        XCTAssertFalse(Aria2Process.replaceSessionWithEmpty(sessionFile),
                       "不可覆盖的会话文件无法置空，调用方应跳过 --input-file")

        let logs = AtomicBox<[String]>([])
        let cfg = makeConfig(workDir: workDir, dl: dl, btEnabled: false, rpcPort: freePort())
        let proc = Aria2Process(config: cfg, log: { line in
            var cur = logs.get(); cur.append(line); logs.set(cur)
        })
        defer { proc.killNow() }
        try proc.start()
        let client = Aria2RpcClient(port: cfg.rpcPort, secret: cfg.rpcSecret, log: nil)
        try await proc.waitForReady(client: client)

        let all = (try? await client.tellAll(ct: CancellationToken())) ?? (active: [], waiting: [], stopped: [])
        let loaded = all.active + all.waiting + all.stopped
        XCTAssertTrue(loaded.isEmpty, "跳过 --input-file 后不得加载旧 BT/磁力会话：\(loaded)")
        for raw in loaded {
            XCTAssertTrue((raw["infoHash"] as? String ?? "").isEmpty)
            XCTAssertNil(raw["bittorrent"])
        }
        let attrs = try FileManager.default.attributesOfItem(atPath: sessionFile)
        let size = (attrs[.size] as? NSNumber)?.intValue ?? -1
        XCTAssertEqual(size, sessionText.utf8.count, "旧会话文件应保持原样（未被 aria2 加载/清空）")
        let joinedLogs = logs.get().joined(separator: "\n")
        XCTAssertTrue(joinedLogs.contains("过滤失败") && joinedLogs.contains("跳过 --input-file"),
                      "应记录过滤失败并跳过 --input-file 的日志：\(joinedLogs)")
        await proc.stop(client: client)
        client.dispose()
    }
}
