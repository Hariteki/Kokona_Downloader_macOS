import XCTest
import Network
@testable import KokonaCore

/// 集成测试：真实 aria2 + 本地文件服务器，走 aria2 路径验证启动、RPC、轮询和事件。
final class EngineIntegrationTests: XCTestCase {
    private var aria2Path = ""

    override func setUpWithError() throws {
        aria2Path = try TestAria2.requirePath()
    }

    private func tempDir() -> String {
        let dir = "/tmp/kokona_m3_" + UUID().uuidString
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeEngine(_ workDir: String, _ dl: String, rpcPort: Int,
                            log: (@Sendable (String) -> Void)? = nil) -> DownloadEngine {
        var cfg = EngineConfig(aria2Path: aria2Path, workDir: workDir,
                               defaultDownloadDir: dl, rpcSecret: "test-secret-123")
        cfg.rpcPort = rpcPort
        cfg.maxConcurrentDownloads = 3
        cfg.defaultConnections = 4
        cfg.pollIntervalMs = 300
        cfg.btEnabled = false
        return DownloadEngine(config: cfg, store: TaskStore(filePath: workDir + "/tasks.json"), log: log)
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

    private func waitTask(_ engine: DownloadEngine, gid: String, timeoutMs: Int = 30000) async throws -> DownloadTaskInfo {
        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000)
        var last: DownloadTaskInfo?
        while Date() < deadline {
            let t = await engine.getTask(gid)
            if let t, t.state == .completed || t.state == .failed { return t }
            last = t
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
        XCTFail("任务 \(gid) 未在超时前完成；最后状态 \(last?.state.rawValue ?? "nil")")
        throw KokonaError.io("等待超时")
    }

    func testEngineStartsAndPingSucceeds() async throws {
        let workDir = tempDir()
        let dl = workDir + "/downloads"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workDir) }
        let logs = AtomicBox<[String]>([])
        let port = freePort()
        let engine = makeEngine(workDir, dl, rpcPort: port, log: { line in
            logs.mutate { $0.append(line) }
        })
        var disposed = false
        defer { if !disposed { Task { await engine.dispose() } } }
        try await engine.start()

        let joined = logs.get().joined(separator: "\n")
        XCTAssertTrue(joined.contains("[engine] aria2 已就绪（端口 \(port)）"),
                      "随包 aria2 应成功启动并进入就绪状态；日志：\(joined)")
        XCTAssertFalse(joined.contains("aria2 启动失败"), "不应出现 aria2 启动失败日志：\(joined)")

        let client = Aria2RpcClient(port: port, secret: "test-secret-123", log: nil)
        defer { client.dispose() }
        let version = try await client.getVersion()
        XCTAssertTrue(version.contains("1.37.0"), "随包 aria2 RPC 应返回 1.37.0，实际: \(version)")
        let gstat = try await client.getGlobalStat()
        XCTAssertEqual(gstat["numActive"] as? String, "0", "空引擎不应有活动任务：\(gstat)")
        XCTAssertEqual(gstat["numWaiting"] as? String, "0", "空引擎不应有等待任务：\(gstat)")

        let stat = await engine.getGlobalStat()
        XCTAssertEqual(stat.numActive, 0, "无任务时活动下载数应为 0：\(stat)")
        XCTAssertEqual(stat.numWaiting, 0, "无任务时等待下载数应为 0：\(stat)")

        await engine.dispose()
        disposed = true
    }

    func testSingleFileDownloadFullFlow() async throws {
        let workDir = tempDir()
        let dl = workDir + "/downloads"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workDir) }

        let content = Data(repeating: 42, count: 2 * 1024 * 1024)
        let server = try TestFileServer()
        defer { server.dispose() }
        server.addFile("big.bin", content)

        let engine = makeEngine(workDir, dl, rpcPort: freePort())
        defer { Task { await engine.dispose() } }
        try await engine.start()

        let task = try await engine.addTask(NewTaskRequest(urls: [server.url("big.bin")], connections: 4))
        XCTAssertFalse(task.gid.isEmpty)
        let info = try await waitTask(engine, gid: task.gid)
        XCTAssertEqual(info.state, .completed)
        XCTAssertEqual(info.totalLength, Int64(content.count))
        XCTAssertNotNil(info.filePath)
        XCTAssertTrue(FileManager.default.fileExists(atPath: info.filePath!))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: info.filePath!)).count, content.count)
    }

    func testPauseAndResume() async throws {
        let workDir = tempDir()
        let dl = workDir + "/downloads"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workDir) }

        let content = Data(repeating: 7, count: 5 * 1024 * 1024)
        let server = try TestFileServer()
        defer { server.dispose() }
        server.addFile("pause.bin", content, chunkBytes: 32 * 1024, chunkDelayMs: 20)

        let engine = makeEngine(workDir, dl, rpcPort: freePort())
        defer { Task { await engine.dispose() } }
        try await engine.start()

        let task = try await engine.addTask(NewTaskRequest(urls: [server.url("pause.bin")], connections: 1))
        try? await Task.sleep(nanoseconds: 800_000_000)
        try await engine.pause(task.gid)
        try? await Task.sleep(nanoseconds: 500_000_000)
        let paused = await engine.getTask(task.gid)
        XCTAssertEqual(paused?.state, .paused)

        try await engine.resume(task.gid)
        try? await Task.sleep(nanoseconds: 500_000_000)
        let resumed = await engine.getTask(task.gid)
        XCTAssertTrue(resumed?.state == .active || resumed?.state == .waiting || resumed?.state == .completed,
                      "恢复后状态异常: \(resumed?.state.rawValue ?? "nil")")
    }

    func testRemoveTask() async throws {
        let workDir = tempDir()
        let dl = workDir + "/downloads"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workDir) }

        let server = try TestFileServer()
        defer { server.dispose() }
        server.addFile("del.bin", Data(repeating: 1, count: 1024))

        let engine = makeEngine(workDir, dl, rpcPort: freePort())
        defer { Task { await engine.dispose() } }
        try await engine.start()

        let task = try await engine.addTask(NewTaskRequest(urls: [server.url("del.bin")]))
        try? await Task.sleep(nanoseconds: 800_000_000)
        _ = try await engine.remove(task.gid, deleteFile: true)
        try? await Task.sleep(nanoseconds: 500_000_000)
        let all = await engine.getAllTasks()
        XCTAssertFalse(all.contains { $0.gid == task.gid })
    }

    func testFailedTaskStateIsFailed() async throws {
        let workDir = tempDir()
        let dl = workDir + "/downloads"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workDir) }

        let server = try TestFileServer()
        defer { server.dispose() }
        let engine = makeEngine(workDir, dl, rpcPort: freePort())
        defer { Task { await engine.dispose() } }
        try await engine.start()

        let task = try await engine.addTask(NewTaskRequest(urls: [server.url("not-exist-404.bin")]))
        let info = try await waitTask(engine, gid: task.gid, timeoutMs: 20000)
        XCTAssertEqual(info.state, .failed)
        XCTAssertNotEqual(info.errorCode, 0)
    }

    func testBatchAddAndGlobalSpeedLimit() async throws {
        let workDir = tempDir()
        let dl = workDir + "/downloads"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workDir) }

        let server = try TestFileServer()
        defer { server.dispose() }
        server.addFile("batch1.bin", Data(repeating: 2, count: 64 * 1024))
        server.addFile("batch2.bin", Data(repeating: 3, count: 64 * 1024))

        let engine = makeEngine(workDir, dl, rpcPort: freePort())
        defer { Task { await engine.dispose() } }
        try await engine.start()

        let tasks = try await engine.addTasks([
            NewTaskRequest(urls: [server.url("batch1.bin")]),
            NewTaskRequest(urls: [server.url("batch2.bin")])
        ])
        XCTAssertEqual(tasks.count, 2)
        await engine.setGlobalSpeedLimit(10 * 1024 * 1024)
        await engine.setGlobalSpeedLimit(0)

        let deadline = Date().addingTimeInterval(30)
        while Date() < deadline {
            let all = await engine.getAllTasks()
            let mine = all.filter { t in tasks.contains(where: { $0.gid == t.gid }) }
            if mine.count == 2 && mine.allSatisfy({ $0.state == .completed }) { return }
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
        XCTFail("批量任务未在时限内完成")
    }

    func testRedownload() async throws {
        let workDir = tempDir()
        let dl = workDir + "/downloads"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workDir) }

        let server = try TestFileServer()
        defer { server.dispose() }
        server.addFile("redl.bin", Data(repeating: 5, count: 32 * 1024))

        let engine = makeEngine(workDir, dl, rpcPort: freePort())
        defer { Task { await engine.dispose() } }
        try await engine.start()

        let task = try await engine.addTask(NewTaskRequest(urls: [server.url("redl.bin")]))
        _ = try await waitTask(engine, gid: task.gid, timeoutMs: 20000)
        let newTask = try await engine.redownload(task.gid)
        XCTAssertNotEqual(task.gid, newTask.gid)
        _ = try await waitTask(engine, gid: newTask.gid, timeoutMs: 20000)
    }

    func testEventPushTaskStateChange() async throws {
        let workDir = tempDir()
        let dl = workDir + "/downloads"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workDir) }

        let server = try TestFileServer()
        defer { server.dispose() }
        server.addFile("evt.bin", Data(repeating: 9, count: 128 * 1024))

        let engine = makeEngine(workDir, dl, rpcPort: freePort())
        defer { Task { await engine.dispose() } }
        let eventsBox = AtomicBox<[EngineEvent]>([])
        engine.onEvent { e in
            var cur = eventsBox.get()
            cur.append(e)
            eventsBox.set(cur)
        }
        try await engine.start()
        _ = try await engine.addTask(NewTaskRequest(urls: [server.url("evt.bin")]))

        let deadline = Date().addingTimeInterval(20)
        while Date() < deadline {
            if eventsBox.get().contains(where: { $0.kind == .taskChanged && $0.task?.state == .completed }) { return }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        XCTFail("未收到任务完成事件")
    }
}
