import XCTest
import Network
@testable import KokonaCore

/// aria2 子进程异常退出后要按退避重启，添加任务时也要立即拉起。
final class Aria2RestartTests: XCTestCase {
    private var realAria2 = ""

    override func setUpWithError() throws {
        realAria2 = try TestAria2.requirePath()
    }

    private func tempDir() -> String {
        let dir = "/tmp/kokona_c30_" + UUID().uuidString
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeEngine(_ workDir: String, _ dl: String, rpcPort: Int,
                            aria2Path: String? = nil, pollIntervalMs: Int = 300,
                            log: (@Sendable (String) -> Void)? = nil) -> DownloadEngine {
        var cfg = EngineConfig(aria2Path: aria2Path ?? realAria2, workDir: workDir,
                               defaultDownloadDir: dl, rpcSecret: "test-secret-123")
        cfg.rpcPort = rpcPort
        cfg.maxConcurrentDownloads = 3
        cfg.defaultConnections = 4
        cfg.pollIntervalMs = pollIntervalMs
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

    private func readPid(_ workDir: String) -> Int32? {
        guard let text = try? String(contentsOfFile: workDir + "/aria2.pid", encoding: .utf8) else { return nil }
        return Int32(text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private func waitTask(_ engine: DownloadEngine, gid: String,
                          timeoutMs: Int = 20000) async throws -> DownloadTaskInfo? {
        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000)
        var last: DownloadTaskInfo?
        while Date() < deadline {
            let t = await engine.getTask(gid)
            if let t, t.state == .completed || t.state == .failed { return t }
            last = t
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        return last
    }

    /// 轮询到进程真正消失，最多 3 秒。
    private func waitForPidGone(_ pid: Int32, timeout: TimeInterval = 3) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if kill(pid, 0) != 0 { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return kill(pid, 0) != 0
    }

    /// 轮询到出现存活的新 pid，最多 10 秒。
    private func waitForNewPid(_ workDir: String, oldPid: Int32, timeout: TimeInterval = 10) async -> Int32? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let pid = readPid(workDir), pid > 0, pid != oldPid, kill(pid, 0) == 0 {
                return pid
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return nil
    }

    func testAria2ExitIsDetectedAndRestarted() async throws {
        let workDir = tempDir()
        let dl = workDir + "/downloads"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workDir) }

        let server = try TestFileServer()
        defer { server.dispose() }
        server.addFile("first.bin", Data(repeating: 1, count: 64 * 1024))
        server.addFile("after.bin", Data(repeating: 2, count: 96 * 1024))

        let rpcPort = freePort()
        let engine = makeEngine(workDir, dl, rpcPort: rpcPort)
        var disposed = false
        defer { if !disposed { Task { await engine.dispose() } } }
        try await engine.start()

        let first = try await engine.addTask(NewTaskRequest(urls: [server.url("first.bin")]))
        let firstInfo = try await waitTask(engine, gid: first.gid)
        XCTAssertEqual(firstInfo?.state, .completed, "首个 aria2 下载应完成")
        await engine.setMaxConcurrent(2)
        await engine.setGlobalSpeedLimit(200_000)

        guard let pid1 = readPid(workDir), pid1 > 0 else {
            await engine.dispose(); disposed = true
            return XCTFail("未读取到 aria2.pid")
        }
        XCTAssertEqual(kill(pid1, SIGKILL), 0, "应能 SIGKILL aria2 进程")

        let pid2 = await waitForNewPid(workDir, oldPid: pid1, timeout: 10)
        XCTAssertNotNil(pid2, "aria2 退出后 10 秒内应被检测并重启（pid 文件应更新为存活的新进程）")
        XCTAssertNotEqual(pid2, pid1)

        let after = try await engine.addTask(NewTaskRequest(urls: [server.url("after.bin")]))
        let afterInfo = try await waitTask(engine, gid: after.gid, timeoutMs: 20000)
        XCTAssertEqual(afterInfo?.state, .completed, "aria2 重启后新任务应能完成")

        let rpc = Aria2RpcClient(port: rpcPort, secret: "test-secret-123")
        defer { rpc.dispose() }
        let opts = try await rpc.call("aria2.getGlobalOption") as? [String: Any]
        XCTAssertEqual(opts?["max-concurrent-downloads"] as? String, "2")
        XCTAssertEqual(opts?["max-overall-download-limit"] as? String, "200000")

        await engine.dispose(); disposed = true
    }

    func testAddTaskAfterAria2CrashRestartsBeforeAdd() async throws {
        let workDir = tempDir()
        let dl = workDir + "/downloads"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workDir) }

        let server = try TestFileServer()
        defer { server.dispose() }
        server.addFile("after.bin", Data(repeating: 3, count: 80 * 1024))

        // 拉长轮询间隔，确保添加任务先于轮询检测到退出
        let engine = makeEngine(workDir, dl, rpcPort: freePort(), pollIntervalMs: 5000)
        var disposed = false
        defer { if !disposed { Task { await engine.dispose() } } }
        try await engine.start()

        guard let pid1 = readPid(workDir), pid1 > 0 else {
            await engine.dispose(); disposed = true
            return XCTFail("未读取到 aria2.pid")
        }
        XCTAssertEqual(kill(pid1, SIGKILL), 0, "应能 SIGKILL aria2 进程")
        // 先等 pid 真正消失，避免和 SIGKILL 投递时序竞态
        let gone = await waitForPidGone(pid1)
        XCTAssertTrue(gone, "SIGKILL 后 aria2 进程应在 3 秒内退出")

        // 不等待轮询立刻添加任务，应在 addUri 前主动重启 aria2
        let task = try await engine.addTask(NewTaskRequest(urls: [server.url("after.bin")]))
        XCTAssertFalse(task.gid.isEmpty)
        let info = try await waitTask(engine, gid: task.gid, timeoutMs: 15000)
        XCTAssertEqual(info?.state, .completed, "崩溃后立即添加的任务应在 15 秒内完成")

        await engine.dispose(); disposed = true
    }

    func testCrashLoopBacksOffInsteadOfHotLoop() async throws {
        let workDir = tempDir()
        let dl = workDir + "/downloads"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workDir) }

        // 包装脚本：首次跑真 aria2，之后每次都 exit 1，模拟持续崩溃
        let scriptPath = workDir + "/aria2-wrapper.sh"
        let markerPath = workDir + "/wrapper-first.done"
        let counterPath = workDir + "/wrapper-count.log"
        let modulesDir = (realAria2 as NSString).deletingLastPathComponent + "/lib/ossl-modules"
        let envPrefix = FileManager.default.fileExists(atPath: modulesDir)
            ? "OPENSSL_MODULES=\"\(modulesDir)\" " : ""
        let script = """
        #!/bin/sh
        if [ ! -f "\(markerPath)" ]; then
            : > "\(markerPath)"
            \(envPrefix)exec "\(realAria2)" "$@"
        fi
        date +%s >> "\(counterPath)"
        exit 1
        """
        try script.write(toFile: scriptPath, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptPath)

        let engine = makeEngine(workDir, dl, rpcPort: freePort(), aria2Path: scriptPath, pollIntervalMs: 100)
        var disposed = false
        defer { if !disposed { Task { await engine.dispose() } } }
        try await engine.start()

        guard let pid1 = readPid(workDir), pid1 > 0 else {
            await engine.dispose(); disposed = true
            return XCTFail("首次启动应运行真 aria2 并写入 aria2.pid")
        }
        XCTAssertEqual(kill(pid1, SIGKILL), 0, "应能 SIGKILL aria2 进程")

        try? await Task.sleep(nanoseconds: 3_000_000_000)

        let counterText = (try? String(contentsOfFile: counterPath, encoding: .utf8)) ?? ""
        let lines = counterText.split(separator: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        XCTAssertFalse(lines.isEmpty, "进程退出后应至少尝试过一次重启")
        XCTAssertLessThanOrEqual(lines.count, 4, "重启失败后应退避（3 秒内重启尝试次数应明显受限），实际 \(lines.count) 次")

        let all = await engine.getAllTasks()
        XCTAssertTrue(all.isEmpty, "崩溃循环期间未添加任务，不应产生幽灵任务：\(all.map { "\($0.gid):\($0.state)" })")

        await engine.dispose(); disposed = true
    }
}
