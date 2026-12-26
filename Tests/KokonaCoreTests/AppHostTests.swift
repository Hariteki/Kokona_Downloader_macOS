import XCTest
import Network
@testable import KokonaCore

/// 应用编排层测试：AppHost 组装、设置热更新、API 启停。
final class AppHostTests: XCTestCase {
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

    func testSettingsHotUpdateReachesEngineAndAPIResponds() async throws {
        let workDir = "/tmp/kokona_host_" + UUID().uuidString
        let dl1 = workDir + "/dl1"
        let dl2 = workDir + "/dl2"
        try FileManager.default.createDirectory(atPath: dl1, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: workDir + "/engine", withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(atPath: workDir)
        }

        let settings = SettingsStore(filePath: workDir + "/settings.json")
        settings.update { s in
            s.apiSecret = "host-test-secret"
            s.apiPort = 0
            s.rpcPort = freePort()
            s.defaultDownloadDir = dl1
            s.maxConcurrentDownloads = 3
            s.defaultConnections = 8
            s.btEnabled = false
            return true
        }

        let server = try TestFileServer()
        defer { server.dispose() }
        let payload = Data(repeating: 0x6A, count: 128 * 1024)
        server.addFile("hot.bin", payload)

        let host = AppHost(
            aria2Path: try TestAria2.requirePath(),
            settings: settings,
            taskStore: TaskStore(filePath: workDir + "/tasks.json"),
            tombstones: TombstoneStore(filePath: workDir + "/engine/tombstones.json"),
            partsDir: workDir + "/parts",
            engineWorkDir: workDir + "/engine",
            trackersFile: workDir + "/trackers.json",
            log: { _ in })
        defer { Task { await host.shutdown() } }
        try await host.start()
        XCTAssertTrue(host.api.isListening)
        let port = host.api.port
        XCTAssertGreaterThan(port, 0)

        let sessionCfg = URLSessionConfiguration.ephemeral
        sessionCfg.timeoutIntervalForRequest = 10
        let session = URLSession(configuration: sessionCfg)
        defer { session.invalidateAndCancel() }

        // ping 免鉴权可访问
        let (pingData, pingResp) = try await session.data(from: URL(string: "http://127.0.0.1:\(port)/api/ping")!)
        XCTAssertEqual((pingResp as? HTTPURLResponse)?.statusCode, 200)
        let pingObj = (try? JSONSerialization.jsonObject(with: pingData)) as? [String: Any]
        XCTAssertEqual(pingObj?["ok"] as? Bool, true)

        // 通过 API 改设置，验证热更新能到达引擎
        var req = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/settings")!)
        req.httpMethod = "POST"
        req.setValue("host-test-secret", forHTTPHeaderField: "X-Kokona-Secret")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: [
            "defaultDownloadDir": dl2,
            "defaultConnections": 2,
            "maxConcurrentDownloads": 2,
            "globalSpeedLimit": 512 * 1024
        ])
        let (_, setResp) = try await session.data(for: req)
        XCTAssertEqual((setResp as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual(settings.currentSettings.defaultDownloadDir, dl2)
        XCTAssertEqual(settings.currentSettings.defaultConnections, 2)
        XCTAssertEqual(settings.currentSettings.maxConcurrentDownloads, 2)

        // 新任务应落到新目录并使用新连接数
        let task = try await host.addTask(urls: [server.url("hot.bin")])
        XCTAssertEqual(task.dir, dl2, "默认下载目录热更新未生效")
        XCTAssertEqual(task.split, 2, "默认连接数热更新未生效")

        // 确认任务落盘到新目录
        let deadline = Date().addingTimeInterval(20)
        var finished: DownloadTaskInfo?
        while Date() < deadline {
            if let t = await host.engine.getTask(task.gid), t.state == .completed || t.state == .failed {
                finished = t
                break
            }
            try? await Task.sleep(nanoseconds: 150_000_000)
        }
        XCTAssertEqual(finished?.state, .completed)
        let path = finished?.filePath ?? ""
        XCTAssertTrue(path.hasPrefix(dl2), "文件未落到热更新后的目录: \(path)")
        XCTAssertEqual((try? Data(contentsOf: URL(fileURLWithPath: path)))?.count, payload.count)

        // 单任务限速必须保留到任务信息
        let limited = try await host.addTask(urls: [server.url("hot.bin")], fileName: "limited-hot.bin",
                                             connections: 1, speedLimit: 256 * 1024)
        XCTAssertEqual(limited.speedLimit, 256 * 1024)
        XCTAssertEqual(limited.split, 1)
        _ = try? await host.engine.remove(limited.gid)

        var tasksReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/tasks")!)
        tasksReq.setValue("host-test-secret", forHTTPHeaderField: "X-Kokona-Secret")
        let (tasksData, _) = try await session.data(for: tasksReq)
        let tasks = (try? JSONSerialization.jsonObject(with: tasksData)) as? [[String: Any]] ?? []
        XCTAssertTrue(tasks.contains { ($0["gid"] as? String) == task.gid && ($0["state"] as? String) == "completed" })

        await host.shutdown()
        XCTAssertFalse(host.api.isListening)
    }
}
