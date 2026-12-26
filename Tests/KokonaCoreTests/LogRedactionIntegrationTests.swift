import XCTest
import Network
@testable import KokonaCore

private final class LockedLines: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []

    func append(_ line: String) {
        lock.lock()
        lines.append(line)
        lock.unlock()
    }

    func joined() -> String {
        lock.lock(); defer { lock.unlock() }
        return lines.joined(separator: "\n")
    }
}

/// 日志不得明文输出 URL 凭证/query/fragment 和磁力敏感参数；settings.json 权限应为 0600。
final class LogRedactionIntegrationTests: XCTestCase {
    private func tempDir(_ tag: String) -> String {
        let dir = NSTemporaryDirectory() + "kokona_c55_\(tag)_" + UUID().uuidString
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir
    }

    private func perms(_ path: String) throws -> Int {
        let attrs = try FileManager.default.attributesOfItem(atPath: path)
        return (attrs[.posixPermissions] as? NSNumber)?.intValue ?? -1
    }

    // MARK: - 引擎日志

    func testEngineAddTaskLogRedactsURLCredentialsAndQuery() async throws {
        let workDir = tempDir("engine")
        defer { try? FileManager.default.removeItem(atPath: workDir) }

        let logs = LockedLines()
        var cfg = EngineConfig(aria2Path: "/nonexistent/aria2c",
                               workDir: workDir + "/engine",
                               defaultDownloadDir: workDir + "/dl",
                               rpcSecret: "c55-rpc-secret")
        cfg.useSegmentProtocol = true
        cfg.btEnabled = false
        cfg.segmentPartsDir = workDir + "/parts"
        let engine = DownloadEngine(config: cfg, log: { line in logs.append(line) })

        let url = "http://alice:s3cr3t@127.0.0.1:9/secret.bin?token=ENGSECRET&sig=SIGSECRET#frag"
        _ = try await engine.addTask(NewTaskRequest(urls: [url], directory: workDir + "/dl",
                                                     fileName: "secret.bin"))
        let joined = logs.joined()
        XCTAssertTrue(joined.contains("接管下载"), "应记录 Segment 接管日志：\(joined)")
        XCTAssertTrue(joined.contains("http://127.0.0.1:9/secret.bin"),
                      "日志应保留 scheme/host/path 便于定位：\(joined)")
        XCTAssertFalse(joined.contains("alice"), "日志不应包含 userinfo 用户名：\(joined)")
        XCTAssertFalse(joined.contains("s3cr3t"), "日志不应包含 userinfo 密码：\(joined)")
        XCTAssertFalse(joined.contains("ENGSECRET"), "日志不应包含 query token：\(joined)")
        XCTAssertFalse(joined.contains("SIGSECRET"), "日志不应包含 query 签名：\(joined)")
        XCTAssertFalse(joined.contains("token="), "日志不应包含 query：\(joined)")
        await engine.dispose()
    }

    // MARK: - 内置下载器镜像切换日志

    func testMirrorSwitchLogRedactsMirrorURLCredentials() async throws {
        let workDir = tempDir("mirror")
        let dl = workDir + "/dl"
        let parts = workDir + "/parts"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workDir) }

        let server = try TestFileServer()
        defer { server.dispose() }
        server.addFile("real.bin", Data(repeating: 0x5A, count: 64 * 1024))

        let primary = server.url("missing.bin") + "?sig=primarySecret"
        let mirror = server.url("real.bin") + "?token=mirrorSecret&sig=mirrorSig"
        var opts = SegmentDownloadOptions(url: primary, directory: dl)
        opts.mirrors = [mirror]
        opts.fileName = "real.bin"
        opts.partsDirectory = parts
        opts.partKey = "c55-mirror"

        let logs = LockedLines()
        let downloader = SegmentHttpDownloader(log: { line in logs.append(line) })
        defer { downloader.dispose() }
        let result = try await downloader.download(opts, ct: CancellationToken())
        XCTAssertEqual(result.state, .completed)

        let joined = logs.joined()
        XCTAssertTrue(joined.contains("切换到镜像"), "应记录镜像切换日志：\(joined)")
        XCTAssertTrue(joined.contains(server.url("real.bin")),
                      "日志应保留镜像的 scheme/host/path：\(joined)")
        XCTAssertFalse(joined.contains("mirrorSecret"), "镜像 query token 不应入日志：\(joined)")
        XCTAssertFalse(joined.contains("mirrorSig"), "镜像 query 签名不应入日志：\(joined)")
        XCTAssertFalse(joined.contains("primarySecret"), "主地址 query token 不应入日志：\(joined)")
        XCTAssertFalse(joined.contains("token="), "日志不应包含 query：\(joined)")
    }

    // MARK: - API 日志

    func testApiDownloadLogRedactsURLAndMagnet() async throws {
        let workDir = tempDir("api")
        defer { try? FileManager.default.removeItem(atPath: workDir) }
        let dl = workDir + "/dl"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)

        let secret = "c55-api-secret"
        let settings = SettingsStore(filePath: workDir + "/settings.json")
        settings.update { s in
            s.apiSecret = secret
            s.defaultDownloadDir = dl
            s.btEnabled = true
            return true
        }
        var cfg = EngineConfig(aria2Path: "/nonexistent/aria2c",
                               workDir: workDir + "/engine",
                               defaultDownloadDir: dl,
                               rpcSecret: "c55-rpc-secret")
        cfg.useSegmentProtocol = true
        cfg.btEnabled = true
        cfg.segmentPartsDir = workDir + "/parts"
        let apiLogs = LockedLines()
        let engine = DownloadEngine(config: cfg, log: { _ in })
        let api = ApiServer(engine: engine, settings: settings, port: 0,
                            log: { line in apiLogs.append(line) })
        var confirmedMagnets: [String] = []
        api.onMagnetConfirmRequested = { magnet in confirmedMagnets.append(magnet) }
        try api.start()
        let port = api.port
        defer { api.stop() }

        let sessionCfg = URLSessionConfiguration.ephemeral
        sessionCfg.timeoutIntervalForRequest = 15
        sessionCfg.timeoutIntervalForResource = 30
        let session = URLSession(configuration: sessionCfg)
        defer { session.invalidateAndCancel() }

        let base = "http://127.0.0.1:\(port)"
        func post(_ path: String, _ obj: [String: Any]) async throws -> (Int, Data) {
            var req = URLRequest(url: URL(string: base + path)!)
            req.httpMethod = "POST"
            req.setValue(secret, forHTTPHeaderField: "X-Kokona-Secret")
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: obj)
            let (data, resp) = try await session.data(for: req)
            return ((resp as? HTTPURLResponse)?.statusCode ?? -1, data)
        }

        let tokenURL = "http://bob:apipass@127.0.0.1:9/file.bin?token=APITOKEN"
        let (status, _) = try await post("/api/download", ["url": tokenURL, "filename": "file.bin"])
        XCTAssertEqual(status, 200)

        let magnet = "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567"
            + "&dn=Secret%20Name&tr=http%3A%2F%2Ftracker.test%2FpassKey&xs=https%3A%2F%2Fuser%3Apw%40x.test%2Fm"
        let (mStatus, _) = try await post("/api/download", ["url": magnet])
        XCTAssertEqual(mStatus, 200)
        XCTAssertEqual(confirmedMagnets.count, 1, "磁力确认回调应仍收到完整磁力（业务语义不变）")
        XCTAssertEqual(confirmedMagnets.first, magnet, "回调收到的原始磁力必须与输入完全一致（含 dn/tr/xs）")

        let joined = apiLogs.joined()
        XCTAssertTrue(joined.contains("API 新建任务"), "应记录新建任务日志：\(joined)")
        XCTAssertTrue(joined.contains("API 收到磁力链接"), "应记录磁力确认日志：\(joined)")
        XCTAssertTrue(joined.contains("http://127.0.0.1:9/file.bin"),
                      "日志应保留 URL 的 scheme/host/path：\(joined)")
        XCTAssertTrue(joined.contains("magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567"),
                      "日志应保留磁力 infohash 供定位：\(joined)")
        XCTAssertFalse(joined.contains("bob"), "API 日志不应包含 userinfo：\(joined)")
        XCTAssertFalse(joined.contains("apipass"), "API 日志不应包含 userinfo 密码：\(joined)")
        XCTAssertFalse(joined.contains("APITOKEN"), "API 日志不应包含 query token：\(joined)")
        XCTAssertFalse(joined.contains("Secret%20Name"), "API 日志不应包含磁力 dn：\(joined)")
        XCTAssertFalse(joined.contains("passKey"), "API 日志不应包含 tracker 密钥：\(joined)")
        XCTAssertFalse(joined.contains("tracker.test"), "API 日志不应包含 tr 参数：\(joined)")
        XCTAssertFalse(joined.contains("xs="), "API 日志不应包含 xs 参数：\(joined)")

        api.stop()
        await engine.dispose()
    }

    // MARK: - settings.json 权限

    func testSettingsSavedWith0600Permissions() throws {
        let dir = tempDir("settings-save")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let path = dir + "/settings.json"
        let store = SettingsStore(filePath: path)
        store.update { s in
            s.apiSecret = "c55-saved-secret"
            s.apiPort = 16999
            return true
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: path), "settings.json 应已落盘")
        XCTAssertEqual(try perms(path), 0o600, "settings.json 含 apiSecret，权限应为 0600")
        let reloaded = SettingsStore(filePath: path).currentSettings
        XCTAssertEqual(reloaded.apiSecret, "c55-saved-secret", "加载行为不变")
        XCTAssertEqual(reloaded.apiPort, 16999, "加载行为不变")
    }

    func testLegacyWideSettingsPermissionsTightenedOnInit() throws {
        let dir = tempDir("settings-legacy")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let path = dir + "/settings.json"

        var legacy = AppSettings()
        legacy.apiSecret = "c55-legacy-secret"
        legacy.apiPort = 16998
        let data = try JSONEncoder().encode(legacy)
        try data.write(to: URL(fileURLWithPath: path))
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path)
        XCTAssertEqual(try perms(path), 0o644, "前置条件：旧 settings.json 为 0644")

        let store = SettingsStore(filePath: path)
        XCTAssertEqual(try perms(path), 0o600, "初始化后应把过宽权限收紧到 0600")
        XCTAssertEqual(store.currentSettings.apiSecret, "c55-legacy-secret", "旧配置应能正常解码")

        store.update { s in
            s.apiPort = 16997
            return true
        }
        XCTAssertEqual(try perms(path), 0o600, "覆盖保存后权限仍应为 0600")
        XCTAssertEqual(SettingsStore(filePath: path).currentSettings.apiPort, 16997, "保存后可正常重载")
    }

    // MARK: - aria2 日志/会话落盘

    private var realAria2: String { TestAria2.path }

    private func freePort() -> Int {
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

    private func allFiles(under root: String) -> [String] {
        guard let enumerator = FileManager.default.enumerator(atPath: root) else { return [] }
        var out: [String] = []
        for case let rel as String in enumerator {
            let full = root + "/" + rel
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: full, isDirectory: &isDir), !isDir.boolValue {
                out.append(full)
            }
        }
        return out
    }

    /// 只扫 `*.log`；会话/任务状态文件按设计可含完整 URL，不在此范围。
    private func logFiles(under root: String) -> [String] {
        allFiles(under: root).filter { ($0 as NSString).pathExtension.lowercased() == "log" }
    }

    private func assertNoSecrets(_ secrets: [String], in paths: [String], file: StaticString = #filePath, line: UInt = #line) throws {
        for path in paths {
            let data = try Data(contentsOf: URL(fileURLWithPath: path))
            let text = String(decoding: data, as: UTF8.self)
            for secret in secrets {
                XCTAssertFalse(text.contains(secret), "\(path) 不应包含敏感串 \(secret)：\(text.prefix(500))",
                               file: file, line: line)
            }
        }
    }

    func testAria2BuildArgsDoesNotConfigurePlaintextLogFile() throws {
        let workDir = tempDir("aria2args")
        defer { try? FileManager.default.removeItem(atPath: workDir) }
        var cfg = EngineConfig(aria2Path: realAria2, workDir: workDir,
                               defaultDownloadDir: workDir + "/dl", rpcSecret: "c55-rpc")
        cfg.btEnabled = false
        let logPath = workDir + "/aria2.log"
        let args = Aria2Process.buildArgs(config: cfg, sessionFile: workDir + "/aria2.session",
                                         logFile: logPath)
        let fileLogArgs = args.filter { $0.hasPrefix("--log=") && $0 != "--log=-" }
        XCTAssertTrue(fileLogArgs.isEmpty, "aria2 不得写明文文件日志（应走已脱敏管道）：\(args)")
        XCTAssertFalse(args.contains("--log=\(logPath)"), "不得下发 --log=<file>：\(args)")
    }

    /// 启动时清理遗留 aria2.log；旧会话文件属于任务状态，不得被破坏。
    func testAria2StartRemovesLegacyLogAndKeepsLegacySession() async throws {
        _ = try TestAria2.requirePath()
        let workDir = tempDir("aria2legacy")
        let dl = workDir + "/dl"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workDir) }

        let logPath = workDir + "/aria2.log"
        try "legacy log URI=http://u:p@h.test/a?token=LEGACYLOGSECRET\n"
            .write(toFile: logPath, atomically: true, encoding: .utf8)
        let sessionPath = workDir + "/aria2.session"
        let sessionText = "http://127.0.0.1:9/x?token=SESSIONSECRET&sig=SIG\n gid=c55legacy0000001\n dir=\(dl)\n"
        try sessionText.write(toFile: sessionPath, atomically: true, encoding: .utf8)

        var cfg = EngineConfig(aria2Path: realAria2, workDir: workDir,
                               defaultDownloadDir: dl, rpcSecret: "c55-rpc")
        cfg.rpcPort = freePort()
        cfg.btEnabled = false
        cfg.pollIntervalMs = 200
        let proc = Aria2Process(config: cfg, log: { _ in })
        defer { proc.killNow() }
        try proc.start()
        let client = Aria2RpcClient(port: cfg.rpcPort, secret: cfg.rpcSecret, log: nil)
        try await proc.waitForReady(client: client, timeoutMs: 10000)

        XCTAssertFalse(FileManager.default.fileExists(atPath: logPath),
                       "启动后不应存在 aria2.log（历史遗留应清理且不再生成）")
        try assertNoSecrets(["LEGACYLOGSECRET"], in: logFiles(under: workDir))
        let afterSession = (try? String(contentsOfFile: sessionPath, encoding: .utf8)) ?? ""
        XCTAssertTrue(afterSession.contains("127.0.0.1:9/x"), "旧会话文件应保持可解析/未被破坏：\(afterSession)")
        XCTAssertTrue(afterSession.contains("gid=c55legacy0000001"), "旧会话条目元数据应保留：\(afterSession)")

        await proc.stop(client: client)
        client.dispose()
        XCTAssertFalse(FileManager.default.fileExists(atPath: logPath), "停止后也不应生成 aria2.log")
        try assertNoSecrets(["LEGACYLOGSECRET"], in: logFiles(under: workDir))
    }

    /// 真实 aria2 下载带 token 的 URL 后，日志文件和管道输出都不得残留 token/签名。
    func testAria2DownloadLeavesNoURLSecretsInLogFilesAndRedactsPipeLogs() async throws {
        _ = try TestAria2.requirePath()
        let workDir = tempDir("aria2dl")
        let dl = workDir + "/dl"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workDir) }

        let server = try TestFileServer()
        defer { server.dispose() }
        server.addFile("ok.bin", Data(repeating: 0x42, count: 64 * 1024))

        var cfg = EngineConfig(aria2Path: realAria2, workDir: workDir,
                               defaultDownloadDir: dl, rpcSecret: "c55-rpc")
        cfg.rpcPort = freePort()
        cfg.btEnabled = false
        cfg.pollIntervalMs = 200
        cfg.defaultConnections = 1

        let logs = LockedLines()
        let proc = Aria2Process(config: cfg, log: { line in logs.append(line) })
        defer { proc.killNow() }
        try proc.start()
        let client = Aria2RpcClient(port: cfg.rpcPort, secret: cfg.rpcSecret, log: nil)
        try await proc.waitForReady(client: client, timeoutMs: 10000)

        let okURL = server.url("ok.bin") + "?token=OKSECRET&sig=OKSIG"
        let okGid = try await client.addUri([okURL], options: ["dir": dl, "split": "1"])
        let deadline = Date().addingTimeInterval(15)
        var completed = false
        while Date() < deadline {
            if let st = try? await client.tellStatus(okGid), (st["status"] as? String) == "complete" {
                completed = true
                break
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTAssertTrue(completed, "真实 aria2 下载应完成")

        // 失败任务让 aria2 向 stdout 打带 URI 的错误日志，用来验证管道脱敏。
        let failURL = "http://127.0.0.1:9/fail.bin?token=PIPESECRET&sig=PIPESIG"
        _ = try await client.addUri([failURL], options: ["dir": dl, "max-tries": "1"])
        let pausedURL = "http://127.0.0.1:9/paused.bin?token=PAUSEDSECRET&sig=PAUSEDSIG"
        _ = try await client.addUri([pausedURL], options: ["dir": dl, "pause": "true"])

        let logDeadline = Date().addingTimeInterval(8)
        while Date() < logDeadline {
            if logs.joined().contains("fail.bin") || logs.joined().contains("ERROR") { break }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        let joined = logs.joined()
        XCTAssertTrue(joined.contains("http://127.0.0.1:9/fail.bin"),
                      "（修复前/管道正常时）应捕获到 aria2 错误输出并保留脱敏后的 URI：\(joined)")
        XCTAssertFalse(joined.contains("PIPESECRET"), "管道日志不得输出 query token：\(joined)")
        XCTAssertFalse(joined.contains("PIPESIG"), "管道日志不得输出签名：\(joined)")

        await proc.stop(client: client)
        client.dispose()

        XCTAssertFalse(FileManager.default.fileExists(atPath: workDir + "/aria2.log"),
                       "不得生成 aria2.log 明文文件")
        try assertNoSecrets(["OKSECRET", "OKSIG", "PIPESECRET", "PIPESIG",
                             "PAUSEDSECRET", "PAUSEDSIG"], in: logFiles(under: workDir))
    }
}
