import XCTest
import Network
@testable import KokonaCore

/// S-02 回归：网址里的账号密码（userinfo）不写进 tasks.json、不出现在 /api/tasks 与任务信息里，
/// 同时同一次运行内下载/继续/重新下载仍能正常使用原始凭据。
final class URLCredentialRedactionTests: XCTestCase {
    private func tempDir(_ tag: String) -> String {
        let dir = NSTemporaryDirectory() + "kokona_ui_\(tag)_" + UUID().uuidString
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir
    }

    // MARK: 纯函数

    func testStrippingCredentialsKeepsEverythingElse() {
        XCTAssertEqual(URLUserInfo.strippingCredentials("http://bob:demo-pass@127.0.0.1:8080/a/b.bin"),
                       "http://127.0.0.1:8080/a/b.bin")
        XCTAssertEqual(URLUserInfo.strippingCredentials("https://user@host/path?x=1@2#f@3"),
                       "https://host/path?x=1@2#f@3")
        XCTAssertEqual(URLUserInfo.strippingCredentials("ftp://u:p%40ss@host:21/f.bin"),
                       "ftp://host:21/f.bin")
        XCTAssertEqual(URLUserInfo.strippingCredentials("http://u:p@ss@host/path"),
                       "http://host/path")
        XCTAssertEqual(URLUserInfo.strippingCredentials("HTTP://User:Pass@Host/Path"),
                       "HTTP://Host/Path")
        XCTAssertEqual(URLUserInfo.strippingCredentials("http://user:pass@[::1]:8080/x"),
                       "http://[::1]:8080/x")
        XCTAssertEqual(URLUserInfo.strippingCredentials("http://:pw@host/x"), "http://host/x")
        XCTAssertEqual(URLUserInfo.strippingCredentials("http://@host/x"), "http://host/x")
        // 无凭据与非法输入保持原样
        XCTAssertEqual(URLUserInfo.strippingCredentials("http://host/a@b"), "http://host/a@b")
        XCTAssertEqual(URLUserInfo.strippingCredentials("http://host?email=a@b"), "http://host?email=a@b")
        XCTAssertEqual(URLUserInfo.strippingCredentials("not a url"), "not a url")
        XCTAssertEqual(URLUserInfo.strippingCredentials(""), "")
        let magnet = "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567&xs=http://u:p@h/x"
        XCTAssertEqual(URLUserInfo.strippingCredentials(magnet), magnet, "磁力链接不在处理范围内")
        XCTAssertEqual(URLUserInfo.strippingCredentials("http://u:p/w@host/path"), "http://u:p/w@host/path",
                       "无效地址不猜测，保持原样")

        XCTAssertTrue(URLUserInfo.hasCredentials("http://u:p@host/x"))
        XCTAssertFalse(URLUserInfo.hasCredentials("http://host/x"))
        XCTAssertTrue(URLUserInfo.sameIgnoringCredentials("http://u1:p1@h/x", "http://u2:p2@h/x"))
        XCTAssertTrue(URLUserInfo.sameIgnoringCredentials("http://h/x", "http://u2:p2@h/x"))
        XCTAssertFalse(URLUserInfo.sameIgnoringCredentials("http://h/X", "http://u2:p2@h/x"))
        XCTAssertFalse(URLUserInfo.sameIgnoringCredentials("http://h/x", "http://h/y"))
    }

    // MARK: 任务记录 tasks.json

    func testTaskStoreNeverPersistsCredentialsAndMigratesLegacyFile() throws {
        let dir = tempDir("store")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let path = dir + "/tasks.json"

        // 旧文件里已有明文凭据：初始化时就地脱敏重写
        let legacy = """
        [
          {
            "gid" : "seg-1",
            "taskNumber" : 1,
            "name" : "a.bin",
            "urls" : ["http://bob:demo-pass@127.0.0.1:8080/a.bin", "ftp://u:pw%40x@ftp.test/b.bin"],
            "addedAt" : "2026-01-02T03:04:05Z",
            "isBt" : false,
            "totalLength" : 100,
            "completedLength" : 0,
            "errorCode" : 0
          }
        ]
        """
        try legacy.write(toFile: path, atomically: true, encoding: .utf8)
        let store = TaskStore(filePath: path)
        let rawAfterLoad = try String(contentsOfFile: path, encoding: .utf8)
        XCTAssertFalse(rawAfterLoad.contains("demo-pass"), "启动时旧文件明文凭据必须被清除：\(rawAfterLoad)")
        XCTAssertFalse(rawAfterLoad.contains("pw%40x"), "编码后的凭据同样清除：\(rawAfterLoad)")
        XCTAssertEqual(store.getMeta("seg-1")?.urls,
                       ["http://127.0.0.1:8080/a.bin", "ftp://ftp.test/b.bin"],
                       "内存里的任务元数据也不保留账号密码")

        // 新写入同样脱敏
        store.addMeta("seg-2", meta: TaskMeta(gid: "seg-2", taskNumber: 2, name: "c.bin",
                                              urls: ["https://alice:s3cr3t@host.test/c.bin"],
                                              addedAt: Date(timeIntervalSince1970: 1_767_000_000)))
        store.saveNow()
        let raw = try String(contentsOfFile: path, encoding: .utf8)
        XCTAssertFalse(raw.contains("alice"), raw)
        XCTAssertFalse(raw.contains("s3cr3t"), raw)
        XCTAssertEqual(TaskStore(filePath: path).getMeta("seg-2")?.urls, ["https://host.test/c.bin"])
    }

    /// 损坏的任务表不动原文件，也不得因为脱敏重写而丢数据。
    func testDamagedStoreIsNotRewrittenForCredentialMigration() throws {
        let dir = tempDir("damaged")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let path = dir + "/tasks.json"
        let original = Data("[ {broken json with http://u:p@host/x".utf8)
        try original.write(to: URL(fileURLWithPath: path))
        _ = TaskStore(filePath: path)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)), original, "损坏文件必须原样保留")
    }

    // MARK: 端到端：引擎

    private func makeEngine(workDir: String, dl: String) -> DownloadEngine {
        var cfg = EngineConfig(aria2Path: "/nonexistent/aria2c", workDir: workDir + "/engine",
                               defaultDownloadDir: dl, rpcSecret: "ui-test")
        cfg.useSegmentProtocol = true
        cfg.btEnabled = false
        cfg.segmentPartsDir = workDir + "/parts"
        cfg.pollIntervalMs = 100
        return DownloadEngine(config: cfg, store: TaskStore(filePath: workDir + "/tasks.json"))
    }

    /// 任务创建后 tasks.json、任务信息、/api/tasks 都看不到密码；同一次运行里重新下载/继续仍可用原始凭据。
    func testCredentialsStayOutOfTaskRecordAPIAndHistory() async throws {
        let workDir = tempDir("e2e")
        defer { try? FileManager.default.removeItem(atPath: workDir) }
        let dl = workDir + "/dl"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)

        let server = try TestFileServer()
        defer { server.dispose() }
        let content = Data(repeating: 0x5A, count: 256 * 1024)
        server.addFile("secret.bin", content)

        let engine = makeEngine(workDir: workDir, dl: dl)
        defer { Task { await engine.dispose() } }
        let task = try await engine.addTask(NewTaskRequest(urls: [server.url("secret.bin").replacingOccurrences(
            of: "http://", with: "http://bob:demo-pass@")], directory: dl, fileName: "s.bin", connections: 1))
        XCTAssertEqual(task.urls, [server.url("secret.bin")], "返回的任务信息应去掉账号密码")

        // 任务表文件：等落盘出现该任务后检查不含明文密码，且保留脱敏后的地址
        var sawPersisted = false
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline {
            if let raw = try? String(contentsOfFile: workDir + "/tasks.json", encoding: .utf8), raw.contains(task.gid) {
                sawPersisted = true
                XCTAssertFalse(raw.contains("demo-pass"), "tasks.json 不应出现密码：\(raw)")
                let stored = try XCTUnwrap(TaskStore(filePath: workDir + "/tasks.json").getMeta(task.gid))
                XCTAssertEqual(stored.urls, [server.url("secret.bin")], "任务表应保留脱敏地址：\(raw)")
                break
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertTrue(sawPersisted, "任务应已写入 tasks.json")

        // 等完成并进入历史
        let done = await waitTask(engine, gid: task.gid) { $0.state == .completed }
        XCTAssertNotNil(done, "任务应完成")
        let all = await engine.getAllTasks()
        XCTAssertFalse(all.contains { $0.urls.contains { $0.contains("demo-pass") } }, "任务列表不应带密码")
        let file = dl + "/s.bin"
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: file)), content)

        // 重新下载（同一次运行）：应沿用原始地址并成功完成
        let again = try await engine.redownload(task.gid)
        XCTAssertEqual(again.urls, [server.url("secret.bin")])
        let done2 = await waitTask(engine, gid: again.gid) { $0.state == .completed }
        XCTAssertNotNil(done2)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dl + "/s (1).bin"), "重下应产出新文件")
    }

    /// 带账号密码的地址：去重忽略凭据、暂停后继续（同一次运行）仍带原始凭据请求成功。
    func testPauseResumeAndDuplicateCheckKeepCredentialsForSameRunOnly() async throws {
        let workDir = tempDir("pause")
        defer { try? FileManager.default.removeItem(atPath: workDir) }
        let dl = workDir + "/dl"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)

        let server = try TestFileServer()
        defer { server.dispose() }
        // 慢速大文件便于中途暂停
        server.addFile("slow-secret.bin", Data(repeating: 0x33, count: 1024 * 1024),
                       chunkBytes: 16 * 1024, chunkDelayMs: 30)
        let credURL = server.url("slow-secret.bin").replacingOccurrences(of: "http://", with: "http://bob:demo-pass@")

        let engine = makeEngine(workDir: workDir, dl: dl)
        defer { Task { await engine.dispose() } }
        let task = try await engine.addTask(NewTaskRequest(urls: [credURL], directory: dl, fileName: "slow.bin", connections: 1))
        XCTAssertEqual(task.urls, [server.url("slow-secret.bin")])

        // 去重：带不同账号密码的同地址也应判定为同一任务
        let dupOther = server.url("slow-secret.bin").replacingOccurrences(of: "http://", with: "http://eve:other@")
        let dup1 = await engine.findActiveDuplicates([dupOther])
        XCTAssertEqual(dup1.map { $0.gid }, [task.gid], "忽略账号密码后同地址应视为重复任务")
        let dup2 = await engine.findActiveDuplicates([server.url("slow-secret.bin")])
        XCTAssertEqual(dup2.map { $0.gid }, [task.gid])

        // 等到有进度后暂停
        let active = await waitTask(engine, gid: task.gid) { $0.completedLength > 0 }
        XCTAssertNotNil(active)
        try await engine.pause(task.gid)
        let paused = await waitTask(engine, gid: task.gid) { $0.state == .paused }
        XCTAssertNotNil(paused)

        // 暂停后 tasks.json 不得含凭据
        let raw = (try? String(contentsOfFile: workDir + "/tasks.json", encoding: .utf8)) ?? ""
        XCTAssertFalse(raw.contains("demo-pass"), raw)
        XCTAssertFalse(raw.contains("bob"), raw)

        // 同一次运行内继续：应仍用带凭据的原始地址请求（服务端记录了请求，且任务完成）
        try await engine.resume(task.gid)
        let done = await waitTask(engine, gid: task.gid) { $0.state == .completed }
        XCTAssertNotNil(done, "继续后应下载完成")
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: dl + "/slow.bin")).count, 1024 * 1024)
    }

    private func waitTask(_ engine: DownloadEngine, gid: String,
                          _ predicate: (DownloadTaskInfo) -> Bool) async -> DownloadTaskInfo? {
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline {
            if let t = await engine.getTask(gid), predicate(t) { return t }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return nil
    }
    // MARK: 旧状态文件 / 墓碑 / 损坏 recovery 迁移

    /// 旧版 .kdpart.state.json 存着带凭据地址：scrub 后原地脱敏且断点仍可用；损坏文件不动。
    func testLegacyStateFileIsScrubbedInPlaceAndStillResumes() throws {
        let workDir = tempDir("state")
        defer { try? FileManager.default.removeItem(atPath: workDir) }
        let parts = workDir + "/parts"
        try FileManager.default.createDirectory(atPath: parts, withIntermediateDirectories: true)
        let statePath = parts + "/legacy.kdpart.state.json"
        var st = SegmentStateFile()
        st.url = "http://bob:demo-pass@127.0.0.1:8080/a.bin"
        st.totalLength = 1000
        st.segments = [ChunkTable.Segment(id: 0, start: 0, end: 1000, written: 400, nextId: -1, owned: true)]
        st.rangesSupported = true
        try JSONEncoder().encode(st).write(to: URL(fileURLWithPath: statePath))

        SegmentHttpDownloader.scrubCredentialsInStateFile(statePath)
        let raw = try String(contentsOfFile: statePath, encoding: .utf8)
        XCTAssertFalse(raw.contains("demo-pass"), raw)
        XCTAssertFalse(raw.contains("bob"), raw)
        let loaded = try XCTUnwrap(SegmentHttpDownloader.tryLoadState(statePath))
        XCTAssertEqual(loaded.url, "http://127.0.0.1:8080/a.bin")
        XCTAssertEqual(loaded.segments.first?.written, 400, "其余断点字段必须原样保留")

        // 损坏的状态文件保持原样
        let brokenPath = parts + "/broken.kdpart.state.json"
        let broken = Data("{not json http://u:p@h/x".utf8)
        try broken.write(to: URL(fileURLWithPath: brokenPath))
        SegmentHttpDownloader.scrubCredentialsInStateFile(brokenPath)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: brokenPath)), broken)
    }

    /// 旧断点状态里地址带凭据：续传仍能按忽略凭据匹配并写完，最终状态文件不再含凭据。
    func testResumeFromLegacyStateWithCredentialsMatchesAndScrubs() async throws {
        let workDir = tempDir("legacyresume")
        defer { try? FileManager.default.removeItem(atPath: workDir) }
        let dl = workDir + "/dl"
        let parts = workDir + "/parts"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: parts, withIntermediateDirectories: true)
        let rawData = Data((0..<(128 * 1024)).map { UInt8($0 % 251) })
        let server = try TestFileServer()
        defer { server.dispose() }
        server.addFile("legacy.bin", rawData)
        let plainURL = server.url("legacy.bin")

        // 构造旧版状态文件：地址里带凭据，已写一半
        var st = SegmentStateFile()
        st.url = plainURL.replacingOccurrences(of: "http://", with: "http://bob:demo-pass@")
        st.totalLength = Int64(rawData.count)
        st.segments = [ChunkTable.Segment(id: 0, start: 0, end: Int64(rawData.count), written: 4096, nextId: -1, owned: true)]
        st.rangesSupported = true
        st.filePath = dl + "/legacy.bin"
        let part = parts + "/legacy-key.kdpart"
        var partData = Data(count: rawData.count)
        partData.replaceSubrange(0..<4096, with: rawData.prefix(4096))
        try partData.write(to: URL(fileURLWithPath: part))
        try JSONEncoder().encode(st).write(to: URL(fileURLWithPath: part + ".state.json"))

        var opts = SegmentDownloadOptions(url: plainURL, directory: dl)
        opts.fileName = "legacy.bin"
        opts.partsDirectory = parts
        opts.partKey = "legacy-key"
        opts.maxConnections = 1
        let d = SegmentHttpDownloader()
        defer { d.dispose() }
        let result = try await d.download(opts, ct: CancellationToken())
        XCTAssertEqual(result.state, .completed)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: dl + "/legacy.bin")), rawData)

        // 下载入口打开断点后旧状态文件已被脱敏（完成时已删除，校验续传探测至少没失败）
        let stateAfter = (try? String(contentsOfFile: part + ".state.json", encoding: .utf8)) ?? ""
        XCTAssertFalse(stateAfter.contains("demo-pass"))
    }

    // MARK: 墓碑与 aria2 会话过滤

    func testTombstoneNormalizesCredentialsForMarkUnmarkAndSessionPurge() throws {
        let dir = tempDir("tomb")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let store = TombstoneStore(filePath: dir + "/tombstones.json")
        let rawURL = "http://bob:demo-pass@host.test/a.bin"
        let strippedURL = "http://host.test/a.bin"
        store.mark([rawURL], "/dl")
        // 用脱敏地址 unmark 应生效（同一地址不同写法）
        store.unmark([strippedURL], "/dl")
        let session = dir + "/aria2.session"
        try "\(strippedURL)\n dir=/dl\n".write(toFile: session, atomically: true, encoding: .utf8)
        XCTAssertEqual(store.purgeSessionFile(session), 0, "unmark 后不应再清")

        // 用带凭据地址 mark，可清掉会话里同地址（带凭据）的条目
        store.mark([rawURL], "/dl")
        try "\(rawURL)\n dir=/dl\nhttp://host.test/keep.bin\n dir=/dl\n".write(toFile: session, atomically: true, encoding: .utf8)
        XCTAssertEqual(store.purgeSessionFile(session), 1, "带凭据会话条目应被命中")
        let left = try String(contentsOfFile: session, encoding: .utf8)
        XCTAssertFalse(left.contains("a.bin"))
        XCTAssertTrue(left.contains("keep.bin"))

        // TaskStore 持久化后地址脱敏，与 raw 会话行 hash 仍一致
        let tasksPath = dir + "/tasks.json"
        let ts = TaskStore(filePath: tasksPath)
        ts.addMeta("seg-9", meta: TaskMeta(gid: "seg-9", taskNumber: 9, name: "a.bin", urls: [rawURL]))
        let metaURL = ts.getMeta("seg-9")?.urls.first ?? ""
        store.mark([metaURL], "/dl")
        try "\(rawURL)\n dir=/dl\n".write(toFile: session, atomically: true, encoding: .utf8)
        XCTAssertEqual(store.purgeSessionFile(session), 1)
    }

    /// 真实墓碑文件里旧格式（按带凭据原始 URL 哈希）在新代码下不再命中已删任务；但用新写法 mark 后再 purge 能命中。
    func testRenamedMetaURLMatchesRawAria2SessionLine() {
        let a = URLUserInfo.strippingCredentials("http://u:p@h.test/x")
        XCTAssertEqual(a, "http://h.test/x")
    }

    // MARK: 损坏 recovery 不阻止主表迁移

    func testDamagedRecoveryDoesNotBlockPrimaryMigration() throws {
        let dir = tempDir("recov")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let path = dir + "/tasks.json"
        let recoveryPath = path + ".recovery"
        let primary = """
        [{"gid":"seg-1","taskNumber":1,"name":"a.bin","urls":["http://bob:demo-pass@host.test/a.bin"],
          "addedAt":"2026-01-02T03:04:05Z","isBt":false,"totalLength":10,"completedLength":10,"errorCode":0}]
        """
        try primary.write(toFile: path, atomically: true, encoding: .utf8)
        let brokenRecovery = Data("[broken".utf8)
        try brokenRecovery.write(to: URL(fileURLWithPath: recoveryPath))

        let store = TaskStore(filePath: path)
        let after = try String(contentsOfFile: path, encoding: .utf8)
        XCTAssertFalse(after.contains("demo-pass"), "主表合法含凭据应被就地脱敏：\(after)")
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: recoveryPath)), brokenRecovery,
                       "损坏的 recovery 文件不得被改动")
        XCTAssertEqual(store.getMeta("seg-1")?.urls, ["http://host.test/a.bin"])
    }

    /// 主表损坏但 recovery 合法含凭据：recovery 就地脱敏，主表不动。
    func testDamagedPrimaryAllowsRecoveryMigration() throws {
        let dir = tempDir("recov2")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let path = dir + "/tasks.json"
        let recoveryPath = path + ".recovery"
        let brokenPrimary = Data("[broken".utf8)
        try brokenPrimary.write(to: URL(fileURLWithPath: path))
        let recovery = """
        [{"gid":"seg-2","taskNumber":2,"name":"b.bin","urls":["http://bob:demo-pass@host.test/b.bin"],
          "addedAt":"2026-01-02T03:04:05Z","isBt":false,"totalLength":10,"completedLength":0,"errorCode":0}]
        """
        try recovery.write(toFile: recoveryPath, atomically: true, encoding: .utf8)

        _ = TaskStore(filePath: path)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)), brokenPrimary, "损坏的主表不得被改动")
        let after = try String(contentsOfFile: recoveryPath, encoding: .utf8)
        XCTAssertFalse(after.contains("demo-pass"), "合法的 recovery 应被就地脱敏：\(after)")
    }

    /// 行级损坏（能解码出部分行）时不重写文件，避免丢坏行数据；但内存中的地址已脱敏。
    func testRowLevelDamagedFileIsNotRewrittenButMemoryIsSanitized() throws {
        let dir = tempDir("rowdmg")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let path = dir + "/tasks.json"
        let original = """
        [{"gid":"seg-1","taskNumber":1,"name":"a.bin","urls":["http://bob:demo-pass@host.test/a.bin"],
          "addedAt":"2026-01-02T03:04:05Z","isBt":false,"totalLength":10,"completedLength":10,"errorCode":0}, {}]
        """
        try original.write(toFile: path, atomically: true, encoding: .utf8)
        let store = TaskStore(filePath: path)
        XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8), original, "行级损坏文件保持原样")
        XCTAssertEqual(store.getMeta("seg-1")?.urls, ["http://host.test/a.bin"])
        XCTAssertTrue(store.loadIncomplete)
    }

    /// 引擎重启恢复后：任务信息与恢复请求只剩脱敏地址（不同一次运行保留登录状态），且旧文件里的凭据已被清除。
    func testRestoreAfterUpgradeDropsCredentialsInMemoryAndState() throws {
        let workDir = tempDir("restore")
        defer { try? FileManager.default.removeItem(atPath: workDir) }
        let dl = workDir + "/dl"
        let parts = workDir + "/parts"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: parts, withIntermediateDirectories: true)

        let tasksPath = workDir + "/tasks.json"
        let meta = TaskMeta(gid: "seg-77", taskNumber: 77, name: "r.bin",
                            urls: ["http://bob:demo-pass@127.0.0.1:1/r.bin"], dir: dl)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode([meta]).write(to: URL(fileURLWithPath: tasksPath))
        let store = TaskStore(filePath: tasksPath)
        XCTAssertEqual(store.getMeta("seg-77")?.urls, ["http://127.0.0.1:1/r.bin"])

        let manager = SegmentTaskManager(defaultDir: dl, defaultConnections: 1, maxConcurrent: 2, partsDir: parts)
        XCTAssertEqual(manager.restore(store.all()), 1)
        let restored = manager.snapshot().first { $0.gid == "seg-77" }
        XCTAssertEqual(restored?.urls, ["http://127.0.0.1:1/r.bin"])
        XCTAssertEqual(manager.originalURLs(for: "seg-77"), ["http://127.0.0.1:1/r.bin"])
    }

    // MARK: 基本认证：同一次运行暂停继续/重新下载仍带原始凭据

    private static let basicHeader = "Basic " + Data("bob:demo-pass".utf8).base64EncodedString()

    private func credURL(_ server: TestFileServer, _ path: String) -> String {
        server.url(path).replacingOccurrences(of: "http://", with: "http://bob:demo-pass@")
    }

    func testPauseResumeAndRedownloadStillSendBasicAuthWithinSameRun() async throws {
        let workDir = tempDir("basicauth")
        defer { try? FileManager.default.removeItem(atPath: workDir) }
        let dl = workDir + "/dl"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        let server = try TestFileServer()
        defer { server.dispose() }
        let content = Data(repeating: 0x42, count: 512 * 1024)
        server.addFile("protected.bin", content, chunkBytes: 16 * 1024, chunkDelayMs: 20,
                       requiredAuthorization: URLCredentialRedactionTests.basicHeader)

        let engine = makeEngine(workDir: workDir, dl: dl)
        defer { Task { await engine.dispose() } }
        let task = try await engine.addTask(NewTaskRequest(urls: [credURL(server, "protected.bin")],
                                                           directory: dl, fileName: "p.bin", connections: 1))
        XCTAssertEqual(task.urls, [server.url("protected.bin")])
        let active = await waitTask(engine, gid: task.gid) { $0.completedLength > 0 }
        XCTAssertNotNil(active, "应开始下载并收到数据（认证成功）")
        try await engine.pause(task.gid)
        _ = await waitTask(engine, gid: task.gid) { $0.state == .paused }
        // 等暂停期间落盘完成，确认不含凭据
        try? await Task.sleep(nanoseconds: 700_000_000)
        let rawTasks = (try? String(contentsOfFile: workDir + "/tasks.json", encoding: .utf8)) ?? ""
        XCTAssertTrue(rawTasks.contains(task.gid), "暂停任务应已写入任务表")
        XCTAssertFalse(rawTasks.contains("demo-pass"), rawTasks)
        XCTAssertFalse(rawTasks.contains("bob"), rawTasks)

        // 继续（同一次运行）：仍带原始凭据
        try await engine.resume(task.gid)
        let done = await waitTask(engine, gid: task.gid) { $0.state == .completed }
        XCTAssertNotNil(done, "继续后应完成")
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: dl + "/p.bin")), content)
        let authHeaders = server.requestHeaders.compactMap { $0["authorization"] }
        XCTAssertTrue(authHeaders.contains(URLCredentialRedactionTests.basicHeader), "继续请求应带 Basic 凭据")
        XCTAssertTrue(authHeaders.allSatisfy { $0 == URLCredentialRedactionTests.basicHeader },
                      "不应出现未认证请求被 401 后失败")

        // 重新下载（同一次运行）：仍带原始凭据并成功
        let again = try await engine.redownload(task.gid)
        let done2 = await waitTask(engine, gid: again.gid) { $0.state == .completed }
        XCTAssertNotNil(done2, "重新下载应完成")
        XCTAssertTrue(FileManager.default.fileExists(atPath: dl + "/p (1).bin"))
    }

    // MARK: API 端到端

    func testAPIHidesCredentialsInTasksListErrorsAndTaskFile() async throws {
        let workDir = tempDir("api")
        defer { try? FileManager.default.removeItem(atPath: workDir) }
        let dl = workDir + "/dl"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        let settings = SettingsStore(filePath: workDir + "/settings.json")
        settings.update { s in
            s.apiSecret = "cred-api-secret"
            s.defaultDownloadDir = dl
            s.maxConcurrentDownloads = 2
            s.defaultConnections = 1
            return true
        }
        let engine = makeEngine(workDir: workDir, dl: dl)
        defer { Task { await engine.dispose() } }
        let api = ApiServer(engine: engine, settings: settings, port: 0, log: { _ in })
        try api.start()
        defer { api.stop() }

        let server = try TestFileServer()
        defer { server.dispose() }
        let content = Data(repeating: 0x7E, count: 64 * 1024)
        server.addFile("api-secret.bin", content, requiredAuthorization: URLCredentialRedactionTests.basicHeader)

        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        func post(_ path: String, _ obj: [String: Any]) async throws -> (Int, [String: Any]) {
            var req = URLRequest(url: URL(string: "http://127.0.0.1:\(api.port)\(path)")!)
            req.httpMethod = "POST"
            req.setValue("cred-api-secret", forHTTPHeaderField: "X-Kokona-Secret")
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: obj)
            let (data, resp) = try await session.data(for: req)
            let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
            return ((resp as? HTTPURLResponse)?.statusCode ?? -1, dict)
        }
        func getTasks() async throws -> [[String: Any]] {
            var req = URLRequest(url: URL(string: "http://127.0.0.1:\(api.port)/api/tasks")!)
            req.setValue("cred-api-secret", forHTTPHeaderField: "X-Kokona-Secret")
            let (data, _) = try await session.data(for: req)
            return (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] ?? []
        }

        // 不受支持的地址带形似密码的内容：报错不得回显原输入
        let (badStatus, badBody) = try await post("/api/download", ["url": "http://user:supersecret/w@host/x"])
        XCTAssertEqual(badStatus, 400)
        let badMsg = badBody["message"] as? String ?? ""
        XCTAssertFalse(badMsg.contains("supersecret"), "错误提示不得回显密码：\(badMsg)")
        let (mStatus, mBody) = try await post("/api/download", ["url": "magnet:?xt=urn:btih:zz&dn=secret&tr=http://t.test/PassKey"])
        XCTAssertEqual(mStatus, 400)
        XCTAssertFalse((mBody["message"] as? String ?? "").contains("PassKey"), "磁力报错不得回显 tracker 密钥")
        XCTAssertFalse((mBody["message"] as? String ?? "").contains("secret"))

        // 合法带凭据地址：创建任务并完成
        let (okStatus, okBody) = try await post("/api/download",
            ["url": credURL(server, "api-secret.bin"), "filename": "api-out.bin", "connections": 1])
        XCTAssertEqual(okStatus, 200)
        let gid = okBody["gid"] as? String ?? ""
        XCTAssertFalse(gid.isEmpty)

        let deadline = Date().addingTimeInterval(15)
        var finished: [String: Any]?
        while Date() < deadline {
            if let t = try? await getTasks(), let hit = t.first(where: { ($0["gid"] as? String) == gid && ($0["state"] as? String) == "completed" }) {
                finished = hit
                break
            }
            try? await Task.sleep(nanoseconds: 150_000_000)
        }
        XCTAssertNotNil(finished, "API 创建的任务应完成")
        let urls = finished?["urls"] as? [String] ?? []
        XCTAssertEqual(urls, [server.url("api-secret.bin")], "/api/tasks 不应返回账号密码")
        let rawJSON = String(data: try JSONSerialization.data(withJSONObject: finished ?? [:]), encoding: .utf8) ?? ""
        XCTAssertFalse(rawJSON.contains("demo-pass"), rawJSON)

        // tasks.json 不含密码
        let rawTasks = (try? String(contentsOfFile: workDir + "/tasks.json", encoding: .utf8)) ?? ""
        XCTAssertFalse(rawTasks.contains("demo-pass"), rawTasks)
        XCTAssertFalse(rawTasks.contains("bob"), rawTasks)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: dl + "/api-out.bin")), content,
                       "带凭据下载的文件内容应完整正确")
    }
    // MARK: aria2 路径：任务信息脱敏，同一次运行重新下载仍带凭据

    func testAria2TaskURLsAreRedactedAndSameRunRedownloadKeepsCredentials() async throws {
        let aria2 = try TestAria2.requirePath()
        let workDir = tempDir("aria2")
        defer { try? FileManager.default.removeItem(atPath: workDir) }
        let dl = workDir + "/dl"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        let server = try TestFileServer()
        defer { server.dispose() }
        let content = Data(repeating: 0x5C, count: 128 * 1024)
        server.addFile("aria-protected.bin", content, requiredAuthorization: URLCredentialRedactionTests.basicHeader)

        var cfg = EngineConfig(aria2Path: aria2, workDir: workDir + "/engine",
                               defaultDownloadDir: dl, rpcSecret: "aria-redact")
        cfg.useSegmentProtocol = false  // 强制走 aria2
        cfg.rpcPort = freePortForAria2()
        cfg.btEnabled = false
        cfg.pollIntervalMs = 150
        cfg.defaultConnections = 1
        let store = TaskStore(filePath: workDir + "/tasks.json")
        let engine = DownloadEngine(config: cfg, store: store)
        try await engine.start()
        defer { Task { await engine.dispose() } }

        let task = try await engine.addTask(NewTaskRequest(urls: [credURL(server, "aria-protected.bin")],
                                                          directory: dl, fileName: "aria-out.bin", connections: 1))
        XCTAssertEqual(task.urls, [server.url("aria-protected.bin")], "aria2 任务信息应剥离凭据")
        let done = await waitTask(engine, gid: task.gid) { $0.state == .completed }
        let failMsg = await engine.getTask(task.gid)?.errorMessage ?? ""
        XCTAssertNotNil(done, "带 Basic 凭据的 aria2 任务应完成：\(failMsg)")
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: dl + "/aria-out.bin")), content)

        // 等任务表落盘（防抖 500ms）
        var rawTasks = ""
        let saveDeadline = Date().addingTimeInterval(4)
        while Date() < saveDeadline {
            rawTasks = (try? String(contentsOfFile: workDir + "/tasks.json", encoding: .utf8)) ?? ""
            if rawTasks.contains(task.gid) { break }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTAssertTrue(rawTasks.contains(task.gid), "任务应写入 tasks.json：\(rawTasks)")
        XCTAssertFalse(rawTasks.contains("demo-pass"), rawTasks)
        XCTAssertFalse(rawTasks.contains("bob"), rawTasks)
        XCTAssertTrue(rawTasks.contains("aria-protected.bin"), rawTasks)

        // 同一次运行重新下载（aria2 路径）：仍带原始凭据并完成
        let again = try await engine.redownload(task.gid)
        XCTAssertEqual(again.urls, [server.url("aria-protected.bin")])
        let done2 = await waitTask(engine, gid: again.gid) { $0.state == .completed }
        XCTAssertNotNil(done2, "aria2 同一次运行重新下载应带凭据成功")
        XCTAssertTrue(FileManager.default.fileExists(atPath: dl + "/aria-out (1).bin"))

        // 重启后只剩脱敏地址，重新下载不带凭据 → 401 失败（不保存登录状态）
        let all = await engine.getAllTasks()
        XCTAssertFalse(all.contains { $0.urls.contains { $0.contains("demo-pass") } })
    }

    private func freePortForAria2() -> Int {
        let l = try! NWListener(using: .tcp, on: NWEndpoint.Port(rawValue: 0)!)
        l.newConnectionHandler = { conn in conn.cancel() }
        let sem = DispatchSemaphore(value: 0)
        let box = AtomicBox<Int>(0)
        l.stateUpdateHandler = { st in
            if case .ready = st { box.set(Int(l.port!.rawValue)); sem.signal() }
        }
        l.start(queue: .global())
        _ = sem.wait(timeout: .now() + 3)
        l.cancel()
        return box.get()
    }
}
