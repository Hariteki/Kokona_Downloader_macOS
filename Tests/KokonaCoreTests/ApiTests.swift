import XCTest
import Network
@testable import KokonaCore

private let testSecret = "api-test-secret"

/// API 测试环境：真实分段引擎 + 本地文件服务器 + 真实 ApiServer。
private final class ApiTestEnv: @unchecked Sendable {
    let workDir: String
    let downloadDir: String
    let settings: SettingsStore
    let engine: DownloadEngine
    let api: ApiServer
    let fileServer: TestFileServer
    let session: URLSession
    let port: Int

    init(workDir: String, downloadDir: String, settings: SettingsStore, engine: DownloadEngine,
         api: ApiServer, fileServer: TestFileServer, session: URLSession, port: Int) {
        self.workDir = workDir
        self.downloadDir = downloadDir
        self.settings = settings
        self.engine = engine
        self.api = api
        self.fileServer = fileServer
        self.session = session
        self.port = port
    }

    var base: String { "http://127.0.0.1:\(port)" }

    func send(_ method: String, _ path: String, headers: [String: String] = [:],
              body: Data? = nil) async throws -> (status: Int, data: Data, response: HTTPURLResponse) {
        var req = URLRequest(url: URL(string: base + path)!)
        req.httpMethod = method
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        if let body {
            req.httpBody = body
            if headers["Content-Type"] == nil { req.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        }
        let (data, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse else {
            throw KokonaError.io("非 HTTP 响应")
        }
        return (http.statusCode, data, http)
    }

    func sendJSON(_ method: String, _ path: String, _ obj: Any, authed: Bool = true,
                  extraHeaders: [String: String] = [:]) async throws -> (status: Int, data: Data, response: HTTPURLResponse) {
        var headers = extraHeaders
        if authed { headers["X-Kokona-Secret"] = testSecret }
        let data = try JSONSerialization.data(withJSONObject: obj)
        return try await send(method, path, headers: headers, body: data)
    }

    var authed: [String: String] { ["X-Kokona-Secret": testSecret] }

    func jsonDict(_ data: Data) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
    }

    func jsonList(_ data: Data) -> [[String: Any]] {
        (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] ?? []
    }

    func waitTasks(_ timeout: TimeInterval = 15, _ predicate: ([DownloadTaskInfo]) -> Bool) async -> [DownloadTaskInfo]? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let tasks = await engine.getAllTasks()
            if predicate(tasks) { return tasks }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return nil
    }

    func waitAPITasks(_ timeout: TimeInterval = 15, _ predicate: ([[String: Any]]) -> Bool) async throws -> [[String: Any]]? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let r = try await send("GET", "/api/tasks", headers: authed)
            let list = jsonList(r.data)
            if predicate(list) { return list }
            try? await Task.sleep(nanoseconds: 150_000_000)
        }
        return nil
    }

    func teardown() async {
        api.stop()
        await engine.dispose()
        fileServer.dispose()
        session.invalidateAndCancel()
        try? FileManager.default.removeItem(atPath: workDir)
    }
}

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

private func makeApiEnv(startEngine: Bool = true, maxConcurrentRequests: Int = 64,
                        pairConfirm: (@Sendable (String) async -> Bool)? = { _ in true }) async throws -> ApiTestEnv {
    let workDir = "/tmp/kokona_api_" + UUID().uuidString
    let dl = workDir + "/downloads"
    try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)

    let settings = SettingsStore(filePath: workDir + "/settings.json")
    settings.update { s in
        s.apiSecret = testSecret
        s.defaultDownloadDir = dl
        s.maxConcurrentDownloads = 3
        s.defaultConnections = 8
        return true
    }

    var cfg = EngineConfig(aria2Path: try TestAria2.requirePath(), workDir: workDir + "/engine",
                           defaultDownloadDir: dl, rpcSecret: "api-engine-secret")
    cfg.useSegmentProtocol = true
    cfg.rpcPort = freePort()
    cfg.pollIntervalMs = 200
    cfg.btEnabled = false
    cfg.segmentPartsDir = workDir + "/parts"
    let engine = DownloadEngine(config: cfg, store: TaskStore(filePath: workDir + "/tasks.json"))
    if startEngine { try await engine.start() }

    let api = ApiServer(engine: engine, settings: settings, port: 0, log: { _ in },
                        maxConcurrentRequests: maxConcurrentRequests)
    api.onPairConfirmRequested = pairConfirm
    try api.start()

    let fileServer = try TestFileServer()
    let sessionCfg = URLSessionConfiguration.ephemeral
    sessionCfg.timeoutIntervalForRequest = 15
    sessionCfg.timeoutIntervalForResource = 30
    let session = URLSession(configuration: sessionCfg)
    return ApiTestEnv(workDir: workDir, downloadDir: dl, settings: settings, engine: engine,
                      api: api, fileServer: fileServer, session: session, port: api.port)
}

private func withApiEnv(startEngine: Bool = true, maxConcurrentRequests: Int = 64,
                        pairConfirm: (@Sendable (String) async -> Bool)? = { _ in true },
                        _ body: (ApiTestEnv) async throws -> Void) async throws {
    let env = try await makeApiEnv(startEngine: startEngine, maxConcurrentRequests: maxConcurrentRequests,
                                   pairConfirm: pairConfirm)
    do {
        try await body(env)
    } catch {
        await env.teardown()
        throw error
    }
    await env.teardown()
}

private func encodeSorted<T: Encodable>(_ value: T) -> Data {
    let e = JSONEncoder()
    e.outputFormatting = [.sortedKeys]
    return (try? e.encode(value)) ?? Data()
}

// MARK: - API 服务测试

final class ApiServiceTests: XCTestCase {
    // MARK: - BitTorrent 开关与 DTO

    func testMagnetDownloadRejectedWhenBtDisabled() async throws {
        try await withApiEnv { env in
            env.settings.update { s in
                s.btEnabled = false
                return true
            }
            let magnet = "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567&dn=x.bin"
            let body: [String: Any] = ["urls": [magnet, env.fileServer.url("reject.bin")],
                                       "dir": env.downloadDir]
            let r = try await env.sendJSON("POST", "/api/download", body)
            XCTAssertEqual(r.status, 400)
            XCTAssertEqual(env.jsonDict(r.data)["error"] as? String, "bt_disabled")
        }
    }

    func testTaskDtoEncodesBtFields() {
        var t = DownloadTaskInfo()
        t.gid = "g-bt"
        t.name = "seed.bin"
        t.state = .seeding
        t.totalLength = 100
        t.completedLength = 100
        t.uploadSpeed = 4096
        t.isBt = true
        t.isVerifying = true
        t.verifiedLength = 64
        let dto = ApiTaskDto.from(t)
        let data = (try? JSONEncoder().encode(dto)) ?? Data()
        let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        XCTAssertEqual(obj["isBt"] as? Bool, true)
        XCTAssertEqual(obj["isVerifying"] as? Bool, true)
        XCTAssertEqual((obj["verifiedLength"] as? NSNumber)?.int64Value, 64)
        XCTAssertEqual((obj["uploadSpeed"] as? NSNumber)?.int64Value, 4096)
        XCTAssertEqual((obj["downloadSpeed"] as? NSNumber)?.int64Value, 0)
        XCTAssertEqual(obj["state"] as? String, "seeding")
    }

    // MARK: - 浏览器扩展自动配对

    private func pairBody(_ installId: String) -> Data {
        (try? JSONSerialization.data(withJSONObject: ["installId": installId])) ?? Data()
    }

    private func pairHeaders(origin: String?) -> [String: String] {
        var h = ["Content-Type": "application/json"]
        if let origin { h["Origin"] = origin }
        return h
    }

    private var officialOrigin: String { "chrome-extension://\(ExtensionPairingStore.officialExtensionId)" }

    func testPairWithOfficialOriginIssuesUsableToken() async throws {
        try await withApiEnv { env in
            let r = try await env.send("POST", "/api/pair",
                                       headers: pairHeaders(origin: officialOrigin),
                                       body: pairBody("install-1"))
            XCTAssertEqual(r.status, 200)
            let body = env.jsonDict(r.data)
            XCTAssertEqual(body["ok"] as? Bool, true)
            let token = try XCTUnwrap(body["token"] as? String)
            XCTAssertEqual(token.count, 64)
            XCTAssertEqual(body["host"] as? String, "127.0.0.1")
            XCTAssertEqual(body["port"] as? Int, env.port)
            XCTAssertEqual(body["version"] as? String, ApiServer.resolvedAppVersion)
            XCTAssertEqual(body["version"] as? String, "1.0.4")

            let stats = try await env.send("GET", "/api/stats", headers: ["X-Kokona-Secret": token])
            XCTAssertEqual(stats.status, 200)
            let statsBearer = try await env.send("GET", "/api/stats", headers: ["Authorization": "Bearer \(token)"])
            XCTAssertEqual(statsBearer.status, 200)

            let legacy = try await env.send("GET", "/api/stats", headers: env.authed)
            XCTAssertEqual(legacy.status, 200)

            // 解除配对后扩展令牌立即失效，全局密钥不受影响
            env.api.pairing.revokeAll()
            let afterRevoke = try await env.send("GET", "/api/stats", headers: ["X-Kokona-Secret": token])
            XCTAssertEqual(afterRevoke.status, 401)
            let legacyAfter = try await env.send("GET", "/api/stats", headers: env.authed)
            XCTAssertEqual(legacyAfter.status, 200)
        }
    }

    func testPairKeyedByUserConfirmationAndStaticHeaderCannotBypass() async throws {
        // 未配置用户确认时，伪造扩展请求头也拿不到令牌
        try await withApiEnv(pairConfirm: nil) { env in
            let forged = try await env.send("POST", "/api/pair",
                                            headers: ["Content-Type": "application/json",
                                                      "X-Kokona-Extension-Id": ExtensionPairingStore.officialExtensionId],
                                            body: pairBody("install-forged"))
            XCTAssertEqual(forged.status, 403)
            XCTAssertEqual(env.jsonDict(forged.data)["error"] as? String, "pair_denied")
            XCTAssertEqual(env.api.pairing.count, 0)
            let forgedOrigin = try await env.send("POST", "/api/pair",
                                                  headers: pairHeaders(origin: officialOrigin),
                                                  body: pairBody("install-forged-origin"))
            XCTAssertEqual(forgedOrigin.status, 403)
            XCTAssertEqual(env.api.pairing.count, 0)
        }
        try await withApiEnv(pairConfirm: { _ in false }) { env in
            let denied = try await env.send("POST", "/api/pair",
                                            headers: pairHeaders(origin: officialOrigin),
                                            body: pairBody("install-denied"))
            XCTAssertEqual(denied.status, 403)
            XCTAssertEqual(env.jsonDict(denied.data)["error"] as? String, "pair_denied")
            XCTAssertEqual(env.api.pairing.count, 0)
        }
        let approved = AtomicBox(false)
        try await withApiEnv(pairConfirm: { _ in
            approved.set(true)
            return true
        }) { env in
            let ok = try await env.send("POST", "/api/pair",
                                        headers: ["Content-Type": "application/json",
                                                  "X-Kokona-Extension-Id": ExtensionPairingStore.officialExtensionId],
                                        body: pairBody("install-approved"))
            XCTAssertEqual(ok.status, 200)
            let token = try XCTUnwrap(env.jsonDict(ok.data)["token"] as? String)
            XCTAssertTrue(env.api.pairing.validate(token))
            XCTAssertTrue(approved.get())
        }
        // 已有全局密钥时无需再确认即可续签
        try await withApiEnv(pairConfirm: nil) { env in
            let renew = try await env.send("POST", "/api/pair",
                                           headers: ["Content-Type": "application/json",
                                                     "X-Kokona-Secret": testSecret],
                                           body: pairBody("install-renew"))
            XCTAssertEqual(renew.status, 200)
            let token = try XCTUnwrap(env.jsonDict(renew.data)["token"] as? String)
            XCTAssertTrue(env.api.pairing.validate(token))
        }
    }

    func testPairRejectsForeignOriginsAndBadRequests() async throws {
        try await withApiEnv { env in
            let otherExt = try await env.send("POST", "/api/pair",
                                              headers: pairHeaders(origin: "chrome-extension://evil-extension-id"),
                                              body: pairBody("install-evil"))
            XCTAssertEqual(otherExt.status, 403)

            let web = try await env.send("POST", "/api/pair",
                                         headers: pairHeaders(origin: "https://evil.example.com"),
                                         body: pairBody("install-web"))
            XCTAssertEqual(web.status, 403)

            let badBody = try await env.send("POST", "/api/pair",
                                             headers: pairHeaders(origin: officialOrigin),
                                             body: Data("{}".utf8))
            XCTAssertEqual(badBody.status, 400)

            let emptyInstall = try await env.send("POST", "/api/pair",
                                                  headers: pairHeaders(origin: officialOrigin),
                                                  body: pairBody("   "))
            XCTAssertEqual(emptyInstall.status, 400)

            let get = try await env.send("GET", "/api/pair")
            XCTAssertEqual(get.status, 405)
            XCTAssertEqual(env.api.pairing.count, 0)
        }
    }

    func testPairRateLimit() async throws {
        try await withApiEnv { env in
            var lastStatus = 0
            for i in 0..<11 {
                let r = try await env.send("POST", "/api/pair",
                                           headers: pairHeaders(origin: officialOrigin),
                                           body: pairBody("install-rate-\(i)"))
                lastStatus = r.status
            }
            XCTAssertEqual(lastStatus, 429, "短时间大量配对请求应被限流")
        }
    }

    func testPingNoAuthAndUnknownPaths() async throws {
        try await withApiEnv { env in
            let ping = try await env.send("GET", "/api/ping")
            XCTAssertEqual(ping.status, 200)
            let body = env.jsonDict(ping.data)
            XCTAssertEqual(body["ok"] as? Bool, true)
            XCTAssertEqual(body["app"] as? String, "KokonaDownloader")
            XCTAssertEqual(body["version"] as? String, ApiServer.resolvedAppVersion)
            XCTAssertEqual(body["version"] as? String, "1.0.4")

            let nope = try await env.send("GET", "/api/nope", headers: env.authed)
            XCTAssertEqual(nope.status, 404)
            XCTAssertEqual(env.jsonDict(nope.data)["error"] as? String, "not_found")

            let getDownload = try await env.send("GET", "/api/download", headers: env.authed)
            XCTAssertEqual(getDownload.status, 404)

            let badGid = try await env.send("POST", "/api/tasks/not-a-gid/pause",
                                            headers: env.authed, body: Data("{}".utf8))
            XCTAssertEqual(badGid.status, 404)
        }
    }

    func testAuthVariants() async throws {
        try await withApiEnv { env in
            let missing = try await env.send("GET", "/api/tasks")
            XCTAssertEqual(missing.status, 401)

            let wrong = try await env.send("GET", "/api/tasks", headers: ["X-Kokona-Secret": "wrong-secret"])
            XCTAssertEqual(wrong.status, 401)

            let empty = try await env.send("GET", "/api/tasks", headers: ["X-Kokona-Secret": ""])
            XCTAssertEqual(empty.status, 401)

            let good = try await env.send("GET", "/api/tasks", headers: env.authed)
            XCTAssertEqual(good.status, 200)

            let bearer = try await env.send("GET", "/api/tasks", headers: ["Authorization": "Bearer \(testSecret)"])
            XCTAssertEqual(bearer.status, 200)

            let lowerBearer = try await env.send("GET", "/api/tasks", headers: ["Authorization": "bearer \(testSecret)"])
            XCTAssertEqual(lowerBearer.status, 200)
        }
    }

    func testOriginWhitelistAndPreflight() async throws {
        try await withApiEnv { env in
            let pre = try await env.send("OPTIONS", "/api/download", headers: [
                "Origin": "chrome-extension://abcdefghijklmnop",
                "Access-Control-Request-Method": "POST"
            ])
            XCTAssertEqual(pre.status, 204)
            XCTAssertEqual(pre.response.value(forHTTPHeaderField: "Access-Control-Allow-Origin"),
                           "chrome-extension://abcdefghijklmnop")
            XCTAssertEqual(pre.response.value(forHTTPHeaderField: "Vary"), "Origin")
            XCTAssertTrue((pre.response.value(forHTTPHeaderField: "Access-Control-Allow-Headers") ?? "")
                .contains("X-Kokona-Secret"))

            // 不受信任的网页来源必须在鉴权前被挡掉，且不回 CORS 头
            let origins = ["https://evil.example", "http://evil.example", "http://127.0.0.1.evil.com"]
            for origin in origins {
                let resp = try await env.sendJSON("POST", "/api/download",
                                                  ["url": "http://127.0.0.1:1/x.bin"],
                                                  extraHeaders: ["Origin": origin])
                XCTAssertEqual(resp.status, 403, "origin=\(origin)")
                XCTAssertNil(resp.response.value(forHTTPHeaderField: "Access-Control-Allow-Origin"))

                let opt = try await env.send("OPTIONS", "/api/download", headers: [
                    "Origin": origin,
                    "Access-Control-Request-Headers": "x-kokona-secret"
                ])
                XCTAssertEqual(opt.status, 403)
                XCTAssertNil(opt.response.value(forHTTPHeaderField: "Access-Control-Allow-Origin"))

                let ping = try await env.send("GET", "/api/ping", headers: ["Origin": origin])
                XCTAssertEqual(ping.status, 403)
            }

            // 无 Origin（脚本/curl）和回环来源放行，并回显 Origin
            let noOrigin = try await env.send("GET", "/api/tasks", headers: env.authed)
            XCTAssertEqual(noOrigin.status, 200)

            let loopbackOrigin = "http://localhost:8080"
            let loop = try await env.send("GET", "/api/tasks",
                                          headers: env.authed.merging(["Origin": loopbackOrigin]) { _, new in new })
            XCTAssertEqual(loop.status, 200)
            XCTAssertEqual(loop.response.value(forHTTPHeaderField: "Access-Control-Allow-Origin"), loopbackOrigin)
        }
    }

    func testSettingsGetPatchValidationAndNoChangeEvents() async throws {
        try await withApiEnv { env in
            let fired = AtomicBox<Int>(0)
            env.settings.onChanged { _ in fired.set(fired.get() + 1) }

            let defaults = env.settings.currentSettings
            let snapshot: [String: Any] = [
                "defaultDownloadDir": defaults.defaultDownloadDir,
                "maxConcurrentDownloads": defaults.maxConcurrentDownloads,
                "defaultConnections": defaults.defaultConnections,
                "notificationsEnabled": defaults.notificationsEnabled,
                "globalSpeedLimit": defaults.globalSpeedLimit
            ]
            for _ in 0..<3 {
                let r = try await env.sendJSON("POST", "/api/settings", snapshot)
                XCTAssertEqual(r.status, 200)
            }
            XCTAssertEqual(fired.get(), 0, "内容相同的设置 PATCH 不应触发变更事件")

            let changed = try await env.sendJSON("POST", "/api/settings",
                                                 ["maxConcurrentDownloads": defaults.maxConcurrentDownloads + 1])
            XCTAssertEqual(changed.status, 200)
            XCTAssertEqual(fired.get(), 1, "真正修改设置才触发一次变更事件")

            _ = try await env.sendJSON("POST", "/api/settings", ["maxConcurrentDownloads": 999])
            XCTAssertEqual(env.settings.currentSettings.maxConcurrentDownloads, defaults.maxConcurrentDownloads + 1)

            let newDir = env.workDir + "/new-downloads"
            let multi = try await env.sendJSON("POST", "/api/settings", [
                "defaultDownloadDir": newDir,
                "defaultConnections": 12,
                "notificationsEnabled": false,
                "theme": "light",
                "globalSpeedLimit": 12345,
                "interceptBrowserDownloads": false,
                "minimizeToTrayOnClose": false
            ])
            XCTAssertEqual(multi.status, 200)
            let s = env.settings.currentSettings
            XCTAssertEqual(s.defaultDownloadDir, newDir)
            XCTAssertEqual(s.defaultConnections, 12)
            XCTAssertFalse(s.notificationsEnabled)
            XCTAssertEqual(s.theme, .light)
            XCTAssertEqual(s.globalSpeedLimit, 12345)
            XCTAssertFalse(s.interceptBrowserDownloads)
            XCTAssertFalse(s.minimizeToTrayOnClose)

            let unknown = try await env.sendJSON("POST", "/api/settings",
                                                 ["unknownField": 123, "maxConcurrentDownloads": 4])
            XCTAssertEqual(unknown.status, 200)
            XCTAssertEqual(env.settings.currentSettings.maxConcurrentDownloads, 4)

            let before = encodeSorted(env.settings.currentSettings)
            let empty = try await env.sendJSON("POST", "/api/settings", [String: Any]())
            XCTAssertEqual(empty.status, 200)
            XCTAssertEqual(encodeSorted(env.settings.currentSettings), before)

            let got = try await env.send("GET", "/api/settings", headers: env.authed)
            XCTAssertEqual(got.status, 200)
            let body = env.jsonDict(got.data)
            XCTAssertEqual(body["defaultDownloadDir"] as? String, newDir)
            XCTAssertEqual(body["maxConcurrentDownloads"] as? Int, 4)
            XCTAssertEqual(body["defaultConnections"] as? Int, 12)
            XCTAssertEqual(body["notificationsEnabled"] as? Bool, false)
            XCTAssertEqual(body["theme"] as? String, "Light")
            XCTAssertEqual(body["globalSpeedLimit"] as? Int64, 12345)
            XCTAssertEqual(body["interceptBrowserDownloads"] as? Bool, false)
            XCTAssertEqual(body["minimizeToTrayOnClose"] as? Bool, false)
        }
    }

    func testDownloadFullFlowValidationAndRedownload() async throws {
        try await withApiEnv { env in
            let content = Data(repeating: 0x5A, count: 64 * 1024)
            env.fileServer.addFile("api-dl.bin", content)
            let url = env.fileServer.url("api-dl.bin")

            let empty = try await env.send("POST", "/api/download", headers: env.authed)
            XCTAssertEqual(empty.status, 400)
            let noUrl = try await env.sendJSON("POST", "/api/download", [String: Any]())
            XCTAssertEqual(noUrl.status, 400)
            let badUrl = try await env.sendJSON("POST", "/api/download", ["url": "javascript:alert(1)"])
            XCTAssertEqual(badUrl.status, 400)
            let blobUrl = try await env.sendJSON("POST", "/api/download", ["urls": ["blob:https://example.com/u"]])
            XCTAssertEqual(blobUrl.status, 400)
            let broken = try await env.send("POST", "/api/download", headers: env.authed, body: Data("{broken".utf8))
            XCTAssertEqual(broken.status, 400)
            XCTAssertEqual(env.jsonDict(broken.data)["error"] as? String, "bad_request")

            let add = try await env.sendJSON("POST", "/api/download", ["url": url, "connections": 4])
            XCTAssertEqual(add.status, 200)
            let addBody = env.jsonDict(add.data)
            XCTAssertEqual(addBody["ok"] as? Bool, true)
            let gid = addBody["gid"] as? String ?? ""
            XCTAssertFalse(gid.isEmpty)

            let list = try await env.waitAPITasks { list in
                list.contains { $0["gid"] as? String == gid && $0["state"] as? String == "completed" }
            }
            XCTAssertNotNil(list, "API 下载未完成")
            let task = list?.first { $0["gid"] as? String == gid }
            XCTAssertEqual(task?["progress"] as? Double, 100)
            XCTAssertEqual(task?["totalLength"] as? Int64, Int64(content.count))
            XCTAssertEqual(task?["completedLength"] as? Int64, Int64(content.count))
            XCTAssertEqual(task?["name"] as? String, "api-dl.bin")

            let redl = try await env.send("POST", "/api/tasks/\(gid)/redownload", headers: env.authed,
                                          body: Data("{}".utf8))
            XCTAssertEqual(redl.status, 200)
            let gid2 = env.jsonDict(redl.data)["gid"] as? String ?? ""
            XCTAssertFalse(gid2.isEmpty)
            XCTAssertNotEqual(gid2, gid)
            let list2 = try await env.waitAPITasks { list in
                list.contains { $0["gid"] as? String == gid2 && $0["state"] as? String == "completed" }
            }
            XCTAssertNotNil(list2, "重下载任务未完成")
        }
    }

    // MARK: - 2026-12-28 异常实测回归：参数边界 / 非法磁力 / 进行中重下

    func testDownloadRejectsOutOfRangeConnectionsAndNegativeSpeedLimit() async throws {
        try await withApiEnv { env in
            env.fileServer.addFile("bounds.bin", Data(repeating: 0x33, count: 64 * 1024))
            let url = env.fileServer.url("bounds.bin")
            for bad in [-5, 65, 99999] {
                let r = try await env.sendJSON("POST", "/api/download", ["url": url, "connections": bad, "dir": env.downloadDir])
                XCTAssertEqual(r.status, 400, "connections=\(bad) 应被拒绝")
                XCTAssertEqual(env.jsonDict(r.data)["error"] as? String, "bad_request")
                XCTAssertTrue((env.jsonDict(r.data)["message"] as? String ?? "").contains("连接"), "\(r)")
            }
            let negLimit = try await env.sendJSON("POST", "/api/download", ["url": url, "speedLimit": -1, "dir": env.downloadDir])
            XCTAssertEqual(negLimit.status, 400)
            let list = env.jsonList(try await env.send("GET", "/api/tasks", headers: env.authed).data)
            XCTAssertTrue(list.isEmpty, "被拒绝的请求不应创建任何任务：\(list)")

            // 合法值：0（默认）与 64 上限都接受
            for good in [0, 64] {
                let ok = try await env.sendJSON("POST", "/api/download",
                                                ["url": url + "?g=\(good)", "connections": good, "dir": env.downloadDir,
                                                 "filename": "bounds_\(good).bin"])
                XCTAssertEqual(ok.status, 200, "connections=\(good) 应被接受：\(String(data: ok.data, encoding: .utf8) ?? "")")
            }
            let created = await env.waitTasks(15) { tasks in tasks.filter { $0.name.hasPrefix("bounds_") }.allSatisfy { $0.state == .completed } }
            XCTAssertNotNil(created)
        }
    }

    func testDownloadRejectsInvalidMagnetWithoutConfirm() async throws {
        try await withApiEnv { env in
            let confirmed = AtomicBox<Int>(0)
            env.api.onMagnetDownloadRequested = { _ in confirmed.set(confirmed.get() + 1) }
            env.api.onMagnetConfirmRequested = { _ in confirmed.set(confirmed.get() + 1) }
            let bad = try await env.sendJSON("POST", "/api/download", ["url": "magnet:?xt=urn:btih:zz", "dir": env.downloadDir])
            XCTAssertEqual(bad.status, 400)
            let msg = env.jsonDict(bad.data)["message"] as? String ?? ""
            XCTAssertTrue(msg.contains("无效的磁力链接"), msg)
            XCTAssertEqual(confirmed.get(), 0, "非法磁力不应触发确认窗")
            // 混入普通地址一起提交时，整个请求拒绝且不创建普通任务
            env.fileServer.addFile("mixm.bin", Data(repeating: 1, count: 64 * 1024))
            let mixed = try await env.sendJSON("POST", "/api/download",
                                               ["urls": [env.fileServer.url("mixm.bin"), "magnet:?xt=urn:btih:zz"], "dir": env.downloadDir])
            XCTAssertEqual(mixed.status, 400)
            let list = env.jsonList(try await env.send("GET", "/api/tasks", headers: env.authed).data)
            XCTAssertTrue(list.isEmpty, "混合请求中有非法磁力时不应部分创建任务：\(list)")

            // 合法磁力仍走确认
            let goodMagnet = "magnet:?xt=urn:btih:" + String(repeating: "ab", count: 20)
            let good = try await env.sendJSON("POST", "/api/download", ["url": goodMagnet, "dir": env.downloadDir])
            XCTAssertEqual(good.status, 200)
            XCTAssertEqual(env.jsonDict(good.data)["confirm"] as? Bool, true)
        }
    }

    func testRedownloadRejectsActiveTaskViaAPI() async throws {
        try await withApiEnv { env in
            env.fileServer.addFile("redl-active.bin", Data(repeating: 0x44, count: 1024 * 1024),
                                   chunkBytes: 16 * 1024, chunkDelayMs: 30)
            let add = try await env.sendJSON("POST", "/api/download",
                                             ["url": env.fileServer.url("redl-active.bin"),
                                              "dir": env.downloadDir, "connections": 1])
            XCTAssertEqual(add.status, 200)
            let gid = env.jsonDict(add.data)["gid"] as? String ?? ""
            let active = await env.waitTasks(10) { tasks in
                tasks.contains { $0.gid == gid && $0.state == .active }
            }
            XCTAssertNotNil(active, "任务应进入下载中")
            let redl = try await env.send("POST", "/api/tasks/\(gid)/redownload", headers: env.authed, body: Data("{}".utf8))
            XCTAssertEqual(redl.status, 400)
            XCTAssertTrue((env.jsonDict(redl.data)["message"] as? String ?? "").contains("无法重新下载"))
            let tasks = await env.waitTasks(10) { tasks in tasks.filter { $0.state == .active || $0.state == .waiting }.count == 1 }
            XCTAssertNotNil(tasks, "不应多出并行任务")
        }
    }

    func testDuplicateDownloadReturnsDuplicateAndSkipsCreating() async throws {
        try await withApiEnv { env in
            let content = Data(repeating: 0x11, count: 2 * 1024 * 1024)
            env.fileServer.addFile("dup.bin", content, chunkBytes: 32 * 1024, chunkDelayMs: 60)
            let url = env.fileServer.url("dup.bin")

            let notices = AtomicBox<[String]>([])
            env.api.onDuplicateTaskNoticeRequested = { names in
                var list = notices.get(); list.append(names); notices.set(list)
            }

            let first = try await env.sendJSON("POST", "/api/download", ["urls": [url], "connections": 1])
            XCTAssertEqual(first.status, 200)
            let gid = env.jsonDict(first.data)["gid"] as? String ?? ""
            XCTAssertFalse(gid.isEmpty)

            let active = await env.waitTasks(15) { tasks in
                tasks.contains { $0.gid == gid && $0.state == .active }
            }
            XCTAssertNotNil(active, "首个任务未进入 active")

            let second = try await env.sendJSON("POST", "/api/download", ["urls": [url]])
            XCTAssertEqual(second.status, 200)
            let body = env.jsonDict(second.data)
            XCTAssertEqual(body["duplicate"] as? Bool, true, "同一 URL 且任务未结束时应返回 duplicate=true")
            XCTAssertFalse(notices.get().isEmpty, "重复任务提醒回调必须触发")
            XCTAssertTrue(notices.get().first?.contains("dup.bin") ?? false)

            let list = env.jsonList(try await env.send("GET", "/api/tasks", headers: env.authed).data)
            let sameUrl = list.filter { t in
                (t["urls"] as? [String] ?? []).contains(url)
            }
            XCTAssertEqual(sameUrl.count, 1, "不得重复建任务")

            _ = try await env.send("POST", "/api/tasks/\(gid)/remove", headers: env.authed, body: Data("{}".utf8))
        }
    }

    func testSingleMagnetConfirmationRetainsDirectoryAndRate() async throws {
        try await withApiEnv { env in
            let magnet = "magnet:?xt=urn:btih:" + String(repeating: "a", count: 40)
            let seen = AtomicBox<NewTaskRequest?>(nil)
            env.api.onMagnetDownloadRequested = { seen.set($0) }
            let resp = try await env.sendJSON("POST", "/api/download",
                                               ["url": magnet, "dir": env.downloadDir, "speedLimit": 262144])
            XCTAssertEqual(resp.status, 200)
            XCTAssertEqual(env.jsonDict(resp.data)["confirm"] as? Bool, true)
            let request = try XCTUnwrap(seen.get())
            XCTAssertEqual(request.urls, [magnet])
            XCTAssertEqual(request.speedLimit, 262144)
            let directory = try XCTUnwrap(request.directory)
            XCTAssertEqual(URL(fileURLWithPath: directory).resolvingSymlinksInPath().path,
                           URL(fileURLWithPath: env.downloadDir).resolvingSymlinksInPath().path)
        }
    }

    func testSingleMagnetReturnsConfirmWithoutCreatingTask() async throws {
        try await withApiEnv { env in
            let magnet = "magnet:?xt=urn:btih:" + String(repeating: "a", count: 40) + "&dn=confirm-test"
            let seen = AtomicBox<String?>(nil)
            env.api.onMagnetConfirmRequested = { seen.set($0) }

            let resp = try await env.sendJSON("POST", "/api/download", ["urls": [magnet]])
            XCTAssertEqual(resp.status, 200)
            XCTAssertEqual(env.jsonDict(resp.data)["confirm"] as? Bool, true)
            XCTAssertEqual(seen.get(), magnet)

            let list = env.jsonList(try await env.send("GET", "/api/tasks", headers: env.authed).data)
            XCTAssertFalse(list.contains { ($0["urls"] as? [String] ?? []).contains(magnet) },
                           "确认前不得静默建任务")
        }
    }

    func testTaskActionsPauseResumeRemoveAndNonexistent() async throws {
        try await withApiEnv { env in
            let content = Data(repeating: 0x22, count: 2 * 1024 * 1024)
            env.fileServer.addFile("api-op.bin", content, chunkBytes: 32 * 1024, chunkDelayMs: 50)
            let url = env.fileServer.url("api-op.bin")

            let add = try await env.sendJSON("POST", "/api/download",
                                             ["url": url, "connections": 1, "speedLimit": 200 * 1024])
            XCTAssertEqual(add.status, 200)
            let gid = env.jsonDict(add.data)["gid"] as? String ?? ""
            XCTAssertFalse(gid.isEmpty)

            let active = await env.waitTasks(15) { tasks in tasks.contains { $0.gid == gid && $0.state == .active } }
            XCTAssertNotNil(active)

            let pause = try await env.send("POST", "/api/tasks/\(gid)/pause", headers: env.authed, body: Data("{}".utf8))
            XCTAssertEqual(pause.status, 200)
            let paused = await env.waitTasks(10) { tasks in tasks.contains { $0.gid == gid && $0.state == .paused } }
            XCTAssertNotNil(paused, "暂停未生效")

            let resume = try await env.send("POST", "/api/tasks/\(gid)/resume", headers: env.authed, body: Data("{}".utf8))
            XCTAssertEqual(resume.status, 200)
            let resumed = await env.waitTasks(10) { tasks in
                tasks.contains { $0.gid == gid && ($0.state == .active || $0.state == .completed) }
            }
            XCTAssertNotNil(resumed, "继续未生效")

            let remove = try await env.send("POST", "/api/tasks/\(gid)/remove", headers: env.authed, body: Data("{}".utf8))
            XCTAssertEqual(remove.status, 200)
            let gone = await env.waitTasks(10) { tasks in !tasks.contains { $0.gid == gid } }
            XCTAssertNotNil(gone, "删除未生效")

            // 不存在的任务仍返回 400 + task_action_failed
            let missing = try await env.send("POST", "/api/tasks/seg-19700101000000001/remove",
                                             headers: env.authed, body: Data("{}".utf8))
            XCTAssertEqual(missing.status, 400)
            let body = env.jsonDict(missing.data)
            XCTAssertEqual(body["error"] as? String, "task_action_failed")
            XCTAssertTrue((body["message"] as? String ?? "").contains("不存在"))
        }
    }

    func testStatsClearAndMirrorURLs() async throws {
        try await withApiEnv { env in
            let stats = try await env.send("GET", "/api/stats", headers: env.authed)
            XCTAssertEqual(stats.status, 200)
            let s = env.jsonDict(stats.data)
            XCTAssertNotNil(s["downloadSpeed"])
            XCTAssertNotNil(s["numActive"])
            XCTAssertNotNil(s["numWaiting"])
            XCTAssertNotNil(s["numStopped"])
            XCTAssertEqual(s["globalSpeedLimit"] as? Int64, 0)

            env.fileServer.addFile("mirror-a.bin", Data(repeating: 1, count: 64 * 1024))
            env.fileServer.addFile("mirror-b.bin", Data(repeating: 2, count: 64 * 1024))
            let a = env.fileServer.url("mirror-a.bin")
            let b = env.fileServer.url("mirror-b.bin")
            let resp = try await env.sendJSON("POST", "/api/download", ["urls": [a, b]])
            XCTAssertEqual(resp.status, 200)
            let gid = env.jsonDict(resp.data)["gid"] as? String ?? ""
            XCTAssertFalse(gid.isEmpty)

            let list = try await env.waitAPITasks(10) { list in
                list.contains { $0["gid"] as? String == gid }
            }
            let task = list?.first { $0["gid"] as? String == gid }
            let urls = task?["urls"] as? [String] ?? []
            XCTAssertEqual(urls.count, 2, "一次请求里的多个地址应合并为一个任务的多个镜像")
            XCTAssertTrue(urls.contains(a))
            XCTAssertTrue(urls.contains(b))

            env.fileServer.addFile("clear.bin", Data(repeating: 3, count: 4096))
            let add = try await env.sendJSON("POST", "/api/download", ["url": env.fileServer.url("clear.bin")])
            XCTAssertEqual(add.status, 200)
            _ = await env.waitTasks(10) { tasks in tasks.contains { $0.name.contains("clear.bin") } }

            let clear = try await env.send("POST", "/api/tasks/clear", headers: env.authed, body: Data("{}".utf8))
            XCTAssertEqual(clear.status, 200)
            let cb = env.jsonDict(clear.data)
            XCTAssertEqual(cb["ok"] as? Bool, true)
            XCTAssertGreaterThanOrEqual(cb["removed"] as? Int ?? 0, 1)

            let after = env.jsonList(try await env.send("GET", "/api/tasks", headers: env.authed).data)
            XCTAssertFalse(after.contains { ($0["name"] as? String ?? "").contains("clear.bin") || ($0["name"] as? String ?? "").contains("mirror-") })
        }
    }

    /// 按扩展 background.js 的请求格式访问真实 API，验证两端契约。
    func testExtensionContractDownloadWithCookieAndReferer() async throws {
        try await withApiEnv { env in
            let payloadData = Data(repeating: 0x33, count: 32 * 1024)
            env.fileServer.addFile("ext-file.bin", payloadData)
            let url = env.fileServer.url("ext-file.bin")

            // 扩展构造的请求体：{ urls, filename, referer, headers }
            let payload: [String: Any] = [
                "urls": [url],
                "filename": "renamed-ext.bin",
                "referer": "https://example.com/page",
                "headers": [
                    "Cookie: session=abc123",
                    "User-Agent: ExtUA/1.0",
                    "Accept-Language: zh-CN"
                ]
            ]
            let resp = try await env.sendJSON("POST", "/api/download", payload)
            XCTAssertEqual(resp.status, 200)
            let body = env.jsonDict(resp.data)
            XCTAssertEqual(body["ok"] as? Bool, true)
            let gid = body["gid"] as? String ?? ""
            XCTAssertFalse(gid.isEmpty)

            let list = try await env.waitAPITasks(20) { list in
                list.contains { $0["gid"] as? String == gid && $0["state"] as? String == "completed" }
            }
            XCTAssertNotNil(list, "扩展转发的下载未完成")
            let task = list?.first { $0["gid"] as? String == gid }
            XCTAssertEqual(task?["name"] as? String, "renamed-ext.bin")
            XCTAssertEqual(task?["progress"] as? Double, 100)
            let filePath = task?["filePath"] as? String ?? ""
            XCTAssertTrue(FileManager.default.fileExists(atPath: filePath), "落盘文件不存在: \(filePath)")
            XCTAssertEqual((try? Data(contentsOf: URL(fileURLWithPath: filePath)))?.count, payloadData.count)

            // Cookie / UA / Referer 必须透传到文件服务器
            let headers = env.fileServer.requestHeaders
            XCTAssertTrue(headers.contains { ($0["cookie"] ?? "").contains("session=abc123") },
                          "Cookie 未透传")
            XCTAssertTrue(headers.contains { ($0["referer"] ?? "") == "https://example.com/page" },
                          "Referer 未透传")
            XCTAssertTrue(headers.contains { ($0["user-agent"] ?? "").contains("ExtUA/1.0") },
                          "User-Agent 未透传")

            let blob = try await env.sendJSON("POST", "/api/download", ["urls": ["blob:https://example.com/uuid"]])
            XCTAssertEqual(blob.status, 400)

            let wrong = try await env.sendJSON("POST", "/api/download",
                                               ["urls": ["http://127.0.0.1/x"]], authed: false,
                                               extraHeaders: ["X-Kokona-Secret": "wrong-secret"])
            XCTAssertEqual(wrong.status, 401)
            let emptyKey = try await env.sendJSON("POST", "/api/download",
                                                  ["urls": ["http://127.0.0.1/x"]], authed: false,
                                                  extraHeaders: ["X-Kokona-Secret": ""])
            XCTAssertEqual(emptyKey.status, 401)
        }
    }
}

// MARK: - 并发闸门测试

/// 只发请求头、不发完请求体的 TCP 连接，占住一个闸门槽位直到被关闭。
private final class RawHanger: @unchecked Sendable {
    private let conn: NWConnection

    init(port: Int, secret: String) throws {
        conn = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: UInt16(port))!, using: .tcp)
        let ready = DispatchSemaphore(value: 0)
        let failure = AtomicBox<String?>(nil)
        conn.stateUpdateHandler = { st in
            switch st {
            case .ready:
                ready.signal()
            case .failed(let e):
                failure.set("\(e)"); ready.signal()
            case .waiting(let e):
                failure.set("\(e)"); ready.signal()
            default:
                break
            }
        }
        conn.start(queue: DispatchQueue(label: "rawhanger"))
        if ready.wait(timeout: .now() + 3) == .timedOut {
            conn.cancel()
            throw KokonaError.io("raw 连接超时")
        }
        if let err = failure.get() {
            conn.cancel()
            throw KokonaError.io("raw 连接失败: \(err)")
        }
        let head = "POST /api/download HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\n" +
            "X-Kokona-Secret: \(secret)\r\nContent-Type: application/json\r\n" +
            "Content-Length: 100000\r\n\r\n{\"urls\":[\"http://127.0.0.1:1/x\"]}"
        let sent = DispatchSemaphore(value: 0)
        conn.send(content: Data(head.utf8), completion: .contentProcessed { _ in sent.signal() })
        _ = sent.wait(timeout: .now() + 3)
    }

    func close() {
        conn.cancel()
    }
}

final class ApiConcurrencyGateTests: XCTestCase {
    func testGateSaturatesThenRecoversAfterClose() async throws {
        try await withApiEnv(startEngine: false, maxConcurrentRequests: 2) { env in
            var hangers: [RawHanger] = []
            defer { for h in hangers { h.close() } }

            for _ in 0..<2 {
                hangers.append(try RawHanger(port: env.port, secret: testSecret))
            }

            // 两个槽位占满后，第三个请求应立即 503
            var status = 0
            let deadline = Date().addingTimeInterval(5)
            while Date() < deadline {
                let r = try await env.send("GET", "/api/ping")
                status = r.status
                if status == 503 { break }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            XCTAssertEqual(status, 503, "并发闸门满员时应立即返回 503")

            for h in hangers { h.close() }
            hangers.removeAll()

            // 关闭挂起连接后槽位要归还，恢复 200
            var recovered = 0
            let recoverDeadline = Date().addingTimeInterval(10)
            while Date() < recoverDeadline {
                do {
                    let r = try await env.send("GET", "/api/ping")
                    recovered = r.status
                    if recovered == 200 { break }
                } catch {
                    // 关闭连接瞬间可能有短暂错误
                }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            XCTAssertEqual(recovered, 200, "请求结束后闸门槽位必须归还")
        }
    }

    func testUnsaturatedRequestsNotAffected() async throws {
        try await withApiEnv(startEngine: false, maxConcurrentRequests: 2) { env in
            for _ in 0..<20 {
                let r = try await env.send("GET", "/api/ping")
                XCTAssertEqual(r.status, 200)
            }
        }
    }
}
