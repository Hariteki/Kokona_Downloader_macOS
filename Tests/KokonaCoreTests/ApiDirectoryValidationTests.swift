import XCTest
import Network
@testable import KokonaCore

private let dirTestSecret = "api-dir-secret"

/// 目录校验测试环境：真实 ApiServer + 真实分段引擎，不启动 aria2。
private final class DirValidationEnv: @unchecked Sendable {
    let workDir: String
    let downloadDir: String
    let settings: SettingsStore
    let engine: DownloadEngine
    let api: ApiServer
    let session: URLSession

    init(workDir: String, downloadDir: String, settings: SettingsStore,
         engine: DownloadEngine, api: ApiServer, session: URLSession) {
        self.workDir = workDir
        self.downloadDir = downloadDir
        self.settings = settings
        self.engine = engine
        self.api = api
        self.session = session
    }

    var base: String { "http://127.0.0.1:\(api.port)" }

    var authed: [String: String] { ["X-Kokona-Secret": dirTestSecret] }

    func sendJSON(_ method: String, _ path: String, _ obj: Any) async throws -> (status: Int, data: Data) {
        var req = URLRequest(url: URL(string: base + path)!)
        req.httpMethod = method
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        for (k, v) in authed { req.setValue(v, forHTTPHeaderField: k) }
        req.httpBody = try JSONSerialization.data(withJSONObject: obj)
        let (data, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse else { throw KokonaError.io("非 HTTP 响应") }
        return (http.statusCode, data)
    }

    func jsonDict(_ data: Data) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
    }

    /// 构造下载请求：显式给文件名，跳过远端文件名预解析。
    func downloadBody(dir: String?, name: String) -> [String: Any] {
        var body: [String: Any] = ["urls": ["http://127.0.0.1:1/\(name)"], "filename": name]
        if let dir { body["dir"] = dir }
        return body
    }

    func tasks() async -> [DownloadTaskInfo] {
        await engine.getAllTasks()
    }

    func teardown() async {
        api.stop()
        await engine.dispose()
        session.invalidateAndCancel()
        try? FileManager.default.removeItem(atPath: workDir)
    }
}

private func normalized(_ path: String) -> String {
    (path as NSString).standardizingPath
}

private func makeDirEnv() async throws -> DirValidationEnv {
    let workDir = "/tmp/kokona_api_dir_" + UUID().uuidString
    let dl = workDir + "/downloads"
    try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)

    let settings = SettingsStore(filePath: workDir + "/settings.json")
    settings.update { s in
        s.apiSecret = dirTestSecret
        s.defaultDownloadDir = dl
        s.btEnabled = false
        return true
    }

    var cfg = EngineConfig(aria2Path: try TestAria2.requirePath(), workDir: workDir + "/engine",
                           defaultDownloadDir: dl, rpcSecret: "api-dir-engine-secret")
    cfg.useSegmentProtocol = true
    cfg.btEnabled = false
    cfg.segmentPartsDir = workDir + "/parts"
    let engine = DownloadEngine(config: cfg, store: TaskStore(filePath: workDir + "/tasks.json"))

    let api = ApiServer(engine: engine, settings: settings, port: 0, log: { _ in })
    api.onPairConfirmRequested = { _ in true }
    try api.start()

    let sessionCfg = URLSessionConfiguration.ephemeral
    sessionCfg.timeoutIntervalForRequest = 15
    sessionCfg.timeoutIntervalForResource = 30
    let session = URLSession(configuration: sessionCfg)
    return DirValidationEnv(workDir: workDir, downloadDir: dl, settings: settings,
                            engine: engine, api: api, session: session)
}

private func withDirEnv(_ body: (DirValidationEnv) async throws -> Void) async throws {
    let env = try await makeDirEnv()
    do {
        try await body(env)
    } catch {
        await env.teardown()
        throw error
    }
    await env.teardown()
}

/// 下载目录必须合法可写，系统目录和相对路径一律拒绝。
final class ApiDirectoryValidationTests: XCTestCase {

    func testDownloadRejectsRelativeDirWithoutAddingTask() async throws {
        try await withDirEnv { env in
            let before = await env.tasks()
            let r = try await env.sendJSON("POST", "/api/download",
                                           env.downloadBody(dir: "relative/path", name: "rel.bin"))
            XCTAssertEqual(r.status, 400)
            XCTAssertEqual(env.jsonDict(r.data)["error"] as? String, "bad_request")
            let after = await env.tasks()
            XCTAssertEqual(after.count, before.count, "非法目录不得建任务")
        }
    }

    func testDownloadRejectsSystemDirs() async throws {
        try await withDirEnv { env in
            for dir in ["/System", "/usr/local"] {
                let r = try await env.sendJSON("POST", "/api/download",
                                               env.downloadBody(dir: dir, name: "sys.bin"))
                XCTAssertEqual(r.status, 400, "应拒绝系统目录: \(dir)")
                XCTAssertEqual(env.jsonDict(r.data)["error"] as? String, "bad_request")
            }
            let after = await env.tasks()
            XCTAssertTrue(after.isEmpty, "非法目录不得建任务")
        }
    }

    func testDownloadBlankDirKeepsDefaultDirBehaviour() async throws {
        try await withDirEnv { env in
            for (i, dir) in ["", "   "].enumerated() {
                let r = try await env.sendJSON("POST", "/api/download",
                                               env.downloadBody(dir: dir, name: "blank\(i).bin"))
                XCTAssertEqual(r.status, 200, "空白 dir 仍按默认目录建任务")
                let gid = try XCTUnwrap(env.jsonDict(r.data)["gid"] as? String)
                let all = await env.tasks()
                let task = try XCTUnwrap(all.first { $0.gid == gid })
                XCTAssertEqual(task.dir, normalized(env.downloadDir))
            }
        }
    }

    func testDownloadUsesValidatedExistingWritableDir() async throws {
        try await withDirEnv { env in
            let custom = env.workDir + "/custom-dl"
            try FileManager.default.createDirectory(atPath: custom, withIntermediateDirectories: true)
            let r = try await env.sendJSON("POST", "/api/download",
                                           env.downloadBody(dir: custom, name: "custom.bin"))
            XCTAssertEqual(r.status, 200)
            let gid = try XCTUnwrap(env.jsonDict(r.data)["gid"] as? String)
            let all = await env.tasks()
            let task = try XCTUnwrap(all.first { $0.gid == gid })
            XCTAssertEqual(task.dir, normalized(custom))
        }
    }

    func testDownloadAllowsMissingDirWithWritableParent() async throws {
        try await withDirEnv { env in
            let staged = env.workDir + "/staged"
            XCTAssertFalse(FileManager.default.fileExists(atPath: staged))
            let r = try await env.sendJSON("POST", "/api/download",
                                           env.downloadBody(dir: staged, name: "staged.bin"))
            XCTAssertEqual(r.status, 200, "父目录可写时允许新建目录")
            let gid = try XCTUnwrap(env.jsonDict(r.data)["gid"] as? String)
            let all = await env.tasks()
            let task = try XCTUnwrap(all.first { $0.gid == gid })
            XCTAssertEqual(task.dir, normalized(staged))
        }
    }

    func testSettingsPatchRejectsBlankDefaultDir() async throws {
        try await withDirEnv { env in
            let original = env.settings.currentSettings.defaultDownloadDir
            let r = try await env.sendJSON("POST", "/api/settings", ["defaultDownloadDir": ""])
            XCTAssertEqual(r.status, 400)
            XCTAssertEqual(env.jsonDict(r.data)["error"] as? String, "bad_request")
            XCTAssertEqual(env.settings.currentSettings.defaultDownloadDir, original)
        }
    }

    func testSettingsPatchRejectsSystemDefaultDir() async throws {
        try await withDirEnv { env in
            let original = env.settings.currentSettings.defaultDownloadDir
            let r = try await env.sendJSON("POST", "/api/settings",
                                           ["defaultDownloadDir": "/private/etc"])
            XCTAssertEqual(r.status, 400)
            XCTAssertEqual(env.jsonDict(r.data)["error"] as? String, "bad_request")
            XCTAssertEqual(env.settings.currentSettings.defaultDownloadDir, original)
        }
    }
}
