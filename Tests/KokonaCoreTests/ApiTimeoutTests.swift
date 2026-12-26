import XCTest
import Network
@testable import KokonaCore

private let timeoutTestSecret = "api-timeout-secret"

/// 原始 TCP 客户端：模拟半截请求和只连不发的慢连接。
private final class RawTCPClient: @unchecked Sendable {
    private let conn: NWConnection
    private let queue = DispatchQueue(label: "kokona.api.timeout.raw")

    init(port: Int) throws {
        guard let nwPort = NWEndpoint.Port(rawValue: UInt16(port)) else {
            throw KokonaError.io("端口无效: \(port)")
        }
        // 回环连接偶尔瞬时 EADDRINUSE，重试几次再判失败
        var lastError = "raw 连接失败"
        for attempt in 0..<6 {
            let candidate = NWConnection(host: "127.0.0.1", port: nwPort, using: .tcp)
            let ready = DispatchSemaphore(value: 0)
            let failure = AtomicBox<String?>(nil)
            candidate.stateUpdateHandler = { state in
                switch state {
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
            candidate.start(queue: queue)
            let waitResult = ready.wait(timeout: .now() + 3)
            if waitResult != .timedOut, failure.get() == nil {
                conn = candidate
                return
            }
            if waitResult == .timedOut {
                lastError = "raw 连接超时"
            } else if let err = failure.get() {
                lastError = "raw 连接失败: \(err)"
            }
            candidate.stateUpdateHandler = nil
            candidate.cancel()
            if attempt < 5 {
                Thread.sleep(forTimeInterval: 0.05 * Double(attempt + 1))
            }
        }
        throw KokonaError.io(lastError)
    }

    func send(_ text: String) {
        let sem = DispatchSemaphore(value: 0)
        conn.send(content: Data(text.utf8), completion: .contentProcessed { _ in sem.signal() })
        _ = sem.wait(timeout: .now() + 3)
    }

    func readUntilClose(timeout: TimeInterval) -> (data: Data, closed: Bool) {
        var data = Data()
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 { break }
            let sem = DispatchSemaphore(value: 0)
            let result = AtomicBox<(Data?, Bool, String?)>((nil, false, nil))
            conn.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { chunk, _, isComplete, error in
                result.set((chunk, isComplete, error.map { "\($0)" }))
                sem.signal()
            }
            if sem.wait(timeout: .now() + remaining) == .timedOut {
                return (data, false)
            }
            let r = result.get()
            if let chunk = r.0 { data.append(chunk) }
            if r.1 || r.2 != nil { return (data, true) }
        }
        return (data, false)
    }

    func close() {
        conn.stateUpdateHandler = nil
        conn.cancel()
    }
}

/// 最小 API 环境：不启动引擎，仅验证传输层行为。
private final class TimeoutApiEnv: @unchecked Sendable {
    let workDir: String
    let settings: SettingsStore
    let engine: DownloadEngine
    let api: ApiServer

    init(workDir: String, settings: SettingsStore, engine: DownloadEngine, api: ApiServer) {
        self.workDir = workDir
        self.settings = settings
        self.engine = engine
        self.api = api
    }

    var port: Int { api.port }

    func teardown() async {
        api.stop()
        await engine.dispose()
        try? FileManager.default.removeItem(atPath: workDir)
    }
}

private func makeTimeoutEnv(maxConcurrentRequests: Int = ApiServer.defaultMaxConcurrentRequests,
                            pairConfirm: (@Sendable (String) async -> Bool)? = { _ in true }) async throws -> TimeoutApiEnv {
    let workDir = "/tmp/kokona_api_timeout_" + UUID().uuidString
    let dl = workDir + "/downloads"
    try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)

    let settings = SettingsStore(filePath: workDir + "/settings.json")
    settings.update { s in
        s.apiSecret = timeoutTestSecret
        s.defaultDownloadDir = dl
        s.btEnabled = false
        return true
    }

    var cfg = EngineConfig(aria2Path: try TestAria2.requirePath(), workDir: workDir + "/engine",
                           defaultDownloadDir: dl, rpcSecret: "api-timeout-engine-secret")
    cfg.useSegmentProtocol = true
    cfg.btEnabled = false
    let engine = DownloadEngine(config: cfg, store: TaskStore(filePath: workDir + "/tasks.json"))

    let api = ApiServer(engine: engine, settings: settings, port: 0, log: { _ in },
                        maxConcurrentRequests: maxConcurrentRequests)
    api.onPairConfirmRequested = pairConfirm
    try api.start()
    return TimeoutApiEnv(workDir: workDir, settings: settings, engine: engine, api: api)
}

private func withTimeoutEnv(maxConcurrentRequests: Int = ApiServer.defaultMaxConcurrentRequests,
                            pairConfirm: (@Sendable (String) async -> Bool)? = { _ in true },
                            _ body: (TimeoutApiEnv) async throws -> Void) async throws {
    let env = try await makeTimeoutEnv(maxConcurrentRequests: maxConcurrentRequests,
                                       pairConfirm: pairConfirm)

    do {
        try await body(env)
    } catch {
        await env.teardown()
        throw error
    }
    await env.teardown()
}

/// 本地 API 的连接、读头、读体、写响应都要有超时，闸门必须在读头前获取。
final class ApiTimeoutTests: XCTestCase {
    func testPartialRequestHeadIsClosedByTimeout() async throws {
        try await withTimeoutEnv { env in
            let client = try RawTCPClient(port: env.port)
            defer { client.close() }
            client.send("GET /api/ping HTTP/1.1\r\nHost: x\r\n")

            let started = Date()
            let r = client.readUntilClose(timeout: 15)
            let elapsed = Date().timeIntervalSince(started)
            XCTAssertTrue(r.closed, "半截请求头在 15 秒内未被服务端关闭（慢连接可无限占用资源）")
            XCTAssertLessThan(elapsed, 15, "连接级超时过长: \(elapsed)s")
        }
    }

    func testPartialRequestBodyIsClosedByTimeout() async throws {
        try await withTimeoutEnv { env in
            let client = try RawTCPClient(port: env.port)
            defer { client.close() }
            client.send("POST /api/settings HTTP/1.1\r\nHost: x\r\n" +
                        "X-Kokona-Secret: \(timeoutTestSecret)\r\n" +
                        "Content-Type: application/json\r\nContent-Length: 400\r\n\r\n{\"theme\":")

            let started = Date()
            let r = client.readUntilClose(timeout: 15)
            let elapsed = Date().timeIntervalSince(started)
            XCTAssertTrue(r.closed, "半截请求体在 15 秒内未被服务端关闭（慢连接可无限占用闸门槽位）")
            XCTAssertLessThan(elapsed, 15, "连接级超时过长: \(elapsed)s")
        }
    }

    func testGateIsAcquiredBeforeReadingHead() async throws {
        try await withTimeoutEnv(maxConcurrentRequests: 2) { env in
            var silent: [RawTCPClient] = []
            defer { for c in silent { c.close() } }
            for _ in 0..<2 {
                silent.append(try RawTCPClient(port: env.port))
            }
            // 等服务端 accept 并占住两个槽位
            try? await Task.sleep(nanoseconds: 500_000_000)

            var saw503 = false
            var lastResponse = ""
            let deadline = Date().addingTimeInterval(3)
            while Date() < deadline && !saw503 {
                let probe = try RawTCPClient(port: env.port)
                probe.send("GET /api/ping HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n")
                let remaining = max(0.2, deadline.timeIntervalSinceNow)
                let r = probe.readUntilClose(timeout: remaining)
                probe.close()
                lastResponse = String(decoding: r.data, as: UTF8.self)
                if lastResponse.contains("503") { saw503 = true }
            }
            XCTAssertTrue(saw503, "闸门饱和时第三条连接未在 3 秒内收到 503（闸门仍可能在读头之后才获取）；最后响应: \(lastResponse)")
        }
    }

    /// 超时只覆盖 I/O：用户确认配对等 12 秒不能被超时杀掉。
    func testSlowPairConfirmationIsNotKilledByConnectionTimeout() async throws {
        try await withTimeoutEnv(pairConfirm: { _ in
            try? await Task.sleep(nanoseconds: 12_000_000_000)
            return true
        }) { env in
            let client = try RawTCPClient(port: env.port)
            defer { client.close() }
            let body = "{\"installId\":\"slow-pair-install\"}"
            let started = Date()
            client.send("POST /api/pair HTTP/1.1\r\nHost: 127.0.0.1\r\n" +
                        "Content-Type: application/json\r\n" +
                        "Content-Length: \(body.utf8.count)\r\n\r\n" + body)

            let r = client.readUntilClose(timeout: 20)
            let elapsed = Date().timeIntervalSince(started)
            let text = String(decoding: r.data, as: UTF8.self)
            XCTAssertTrue(text.contains("200 OK"), "慢确认配对被连接级超时误杀（\(elapsed)s）：\(text)")
            XCTAssertTrue(text.contains("\"ok\":true"), "配对响应缺少 ok:true：\(text)")
            XCTAssertTrue(text.contains("\"token\""), "配对响应缺少 token：\(text)")
            XCTAssertGreaterThan(elapsed, 10, "配对确认若未真正等待 12s，本用例无法验证超时范围")
        }
    }
}
