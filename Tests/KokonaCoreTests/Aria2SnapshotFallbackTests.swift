import XCTest
import Network
@testable import KokonaCore

/// 快照失效或 aria2 轮询失败时，回退路径不能丢掉任务和统计，已删任务也不能复活。
final class Aria2SnapshotFallbackTests: XCTestCase {
    private var realAria2 = ""

    override func setUpWithError() throws {
        realAria2 = try TestAria2.requirePath()
    }

    private func tempDir() -> String {
        let dir = "/tmp/kokona_c43_" + UUID().uuidString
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

    private func makeEngine(_ workDir: String, _ dl: String, rpcPort: Int,
                            store: TaskStore,
                            aria2Path: String? = nil,
                            pollIntervalMs: Int = 200,
                            log: (@Sendable (String) -> Void)? = nil) -> DownloadEngine {
        var cfg = EngineConfig(aria2Path: aria2Path ?? realAria2, workDir: workDir,
                               defaultDownloadDir: dl, rpcSecret: "test-secret-c43")
        cfg.rpcPort = rpcPort
        cfg.maxConcurrentDownloads = 3
        cfg.defaultConnections = 4
        cfg.pollIntervalMs = pollIntervalMs
        cfg.useSegmentProtocol = false
        cfg.btEnabled = false
        return DownloadEngine(config: cfg, store: store, log: log)
    }

    private func readPid(_ workDir: String) -> Int32? {
        guard let text = try? String(contentsOfFile: workDir + "/aria2.pid", encoding: .utf8) else { return nil }
        return Int32(text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private func waitForPidGone(_ pid: Int32, timeout: TimeInterval = 3) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if kill(pid, 0) != 0 { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return kill(pid, 0) != 0
    }

    private func waitForFileNonEmpty(_ path: String, timeout: TimeInterval) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let text = try? String(contentsOfFile: path, encoding: .utf8),
               !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return true
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return false
    }

    /// 等慢速任务进入快照，统计里有 active 计数和下载速度。
    private func waitForActiveAria2Snapshot(_ engine: DownloadEngine, gid: String,
                                            timeout: TimeInterval = 20) async -> (DownloadTaskInfo?, GlobalStat) {
        let deadline = Date().addingTimeInterval(timeout)
        var task: DownloadTaskInfo?
        var stat = GlobalStat()
        while Date() < deadline {
            let all = await engine.getAllTasks()
            task = all.first { $0.gid == gid }
            stat = await engine.getGlobalStat()
            if let t = task, t.state == .active, t.completedLength > 0,
               stat.numActive >= 1, stat.downloadSpeed > 0 {
                return (t, stat)
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return (task, stat)
    }

    func testInvalidateSnapshotFallbackKeepsAria2TaskAndStats() async throws {
        let workDir = tempDir()
        let dl = workDir + "/downloads"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workDir) }

        let server = try TestFileServer()
        defer { server.dispose() }
        server.addFile("slow.bin", Data(repeating: 4, count: 8 * 1024 * 1024),
                       chunkBytes: 16 * 1024, chunkDelayMs: 20)

        let store = TaskStore(filePath: workDir + "/tasks.json")
        let engine = makeEngine(workDir, dl, rpcPort: freePort(), store: store, pollIntervalMs: 200)
        var disposed = false
        var stoppedPid: Int32?
        defer {
            if let p = stoppedPid { kill(p, SIGCONT) }
            if !disposed { Task { await engine.dispose() } }
        }
        try await engine.start()

        guard let ariaPid = readPid(workDir), ariaPid > 0 else {
            await engine.dispose(); disposed = true
            return XCTFail("未读取到 aria2.pid")
        }

        let added = try await engine.addTask(NewTaskRequest(urls: [server.url("slow.bin")],
                                                            directory: dl, connections: 1))
        let (active, beforeStat) = await waitForActiveAria2Snapshot(engine, gid: added.gid)
        XCTAssertEqual(active?.state, .active, "测试前提：aria2 任务应处于 active 并进入快照")
        XCTAssertGreaterThan(beforeStat.numActive, 0, "测试前提：统计应包含 aria2 active 计数")
        XCTAssertGreaterThan(beforeStat.downloadSpeed, 0, "测试前提：统计应包含 aria2 下载速度")

        // 暂停 aria2 进程，确定性验证快照失效后的回退分支
        XCTAssertEqual(kill(ariaPid, SIGSTOP), 0, "应能暂停 aria2 进程")
        stoppedPid = ariaPid
        engine.updateRuntimeDefaults(maxConcurrent: 2)

        let tasksAfterInvalidate = await engine.getAllTasks()
        XCTAssertTrue(tasksAfterInvalidate.contains { $0.gid == added.gid },
                      "快照失效回退后 getAllTasks 丢失 aria2 任务：\(tasksAfterInvalidate.map { $0.gid })")
        let statAfterInvalidate = await engine.getGlobalStat()
        XCTAssertGreaterThanOrEqual(statAfterInvalidate.numActive, 1,
                                    "快照失效回退后 getGlobalStat 丢失 aria2 active 计数：\(statAfterInvalidate)")
        XCTAssertGreaterThan(statAfterInvalidate.downloadSpeed, 0,
                             "快照失效回退后 getGlobalStat 丢失 aria2 下载速度：\(statAfterInvalidate)")
        let taskAfterInvalidate = await engine.getTask(added.gid)
        XCTAssertEqual(taskAfterInvalidate?.gid, added.gid, "快照失效回退后 getTask 应仍能查到 aria2 任务")

        XCTAssertEqual(kill(ariaPid, SIGCONT), 0, "应能恢复 aria2 进程")
        stoppedPid = nil
        try? await Task.sleep(nanoseconds: 300_000_000)

        // pause/resume 触发的快照失效也不能丢任务
        try await engine.pause(added.gid)
        let pauseTasks = await engine.getAllTasks()
        XCTAssertTrue(pauseTasks.contains { $0.gid == added.gid }, "pause 失效后 getAllTasks 丢失 aria2 任务")
        let pauseTask = await engine.getTask(added.gid)
        XCTAssertEqual(pauseTask?.gid, added.gid, "pause 失效后 getTask 应仍能查到 aria2 任务")

        try await engine.resume(added.gid)
        let resumeTasks = await engine.getAllTasks()
        XCTAssertTrue(resumeTasks.contains { $0.gid == added.gid }, "resume 失效后 getAllTasks 丢失 aria2 任务")
        let resumeTask = await engine.getTask(added.gid)
        XCTAssertEqual(resumeTask?.gid, added.gid, "resume 失效后 getTask 应仍能查到 aria2 任务")

        await engine.dispose(); disposed = true
    }

    func testPollingFailureKeepsLastAria2TasksAndStats() async throws {
        let workDir = tempDir()
        let dl = workDir + "/downloads"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workDir) }

        // 包装脚本：首次跑真 aria2，之后每次都 exit 1，模拟重启持续失败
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

        let server = try TestFileServer()
        defer { server.dispose() }
        server.addFile("slow.bin", Data(repeating: 5, count: 8 * 1024 * 1024),
                       chunkBytes: 16 * 1024, chunkDelayMs: 20)

        let store = TaskStore(filePath: workDir + "/tasks.json")
        let engine = makeEngine(workDir, dl, rpcPort: freePort(), store: store,
                                aria2Path: scriptPath, pollIntervalMs: 100)
        var disposed = false
        defer { if !disposed { Task { await engine.dispose() } } }
        let events = AtomicBox<[EngineEvent]>([])
        engine.onEvent { e in
            var cur = events.get()
            cur.append(e)
            events.set(cur)
        }
        try await engine.start()

        guard let ariaPid = readPid(workDir), ariaPid > 0 else {
            await engine.dispose(); disposed = true
            return XCTFail("未读取到 aria2.pid")
        }

        let added = try await engine.addTask(NewTaskRequest(urls: [server.url("slow.bin")],
                                                            directory: dl, connections: 1))
        let (active, beforeStat) = await waitForActiveAria2Snapshot(engine, gid: added.gid)
        XCTAssertEqual(active?.state, .active, "测试前提：aria2 任务应处于 active 并进入快照")
        XCTAssertGreaterThan(beforeStat.numActive, 0, "测试前提：统计应包含 aria2 active 计数")
        XCTAssertGreaterThan(beforeStat.downloadSpeed, 0, "测试前提：统计应包含 aria2 下载速度")

        XCTAssertEqual(kill(ariaPid, SIGKILL), 0, "应能 SIGKILL aria2 进程")
        let gone = await waitForPidGone(ariaPid)
        XCTAssertTrue(gone, "SIGKILL 后 aria2 进程应在 3 秒内退出")

        let attempted = await waitForFileNonEmpty(counterPath, timeout: 8)
        XCTAssertTrue(attempted, "aria2 退出后轮询应尝试重启（包装脚本应被再次调用）")
        try? await Task.sleep(nanoseconds: 500_000_000)

        let tasksAfter = await engine.getAllTasks()
        let kept = tasksAfter.first { $0.gid == added.gid }
        XCTAssertNotNil(kept, "aria2 轮询失败后 getAllTasks 丢失 aria2 任务：\(tasksAfter.map { $0.gid })")
        XCTAssertEqual(kept?.state, .active, "轮询失败应沿用上一轮状态，不应出现假终态")
        let statAfter = await engine.getGlobalStat()
        XCTAssertGreaterThanOrEqual(statAfter.numActive, 1,
                                    "轮询失败后 getGlobalStat 丢失 aria2 active 计数：\(statAfter)")
        XCTAssertGreaterThan(statAfter.downloadSpeed, 0,
                             "轮询失败后 getGlobalStat 丢失 aria2 下载速度：\(statAfter)")
        let viaGet = await engine.getTask(added.gid)
        XCTAssertEqual(viaGet?.gid, added.gid, "轮询失败后 getTask 应仍能查到 aria2 任务")
        XCTAssertEqual(viaGet?.state, .active, "轮询失败后 getTask 不应返回假终态")

        let fakeTerminalEvents = events.get().filter { e in
            if e.kind == .taskChanged, e.task?.gid == added.gid {
                let s = e.task?.state
                return s == .completed || s == .failed || s == .removed
            }
            if e.kind == .taskRemoved, e.task?.gid == added.gid { return true }
            return false
        }
        XCTAssertTrue(fakeTerminalEvents.isEmpty, "轮询失败不应产生假终态/移除事件")
        XCTAssertNil(store.getMeta(added.gid)?.finalState, "轮询失败不应把进行中的 aria2 任务写入历史终态")

        try? await Task.sleep(nanoseconds: 1_500_000_000)
        let later = await engine.getAllTasks()
        XCTAssertTrue(later.contains { $0.gid == added.gid }, "持续轮询失败后 aria2 任务不应消失")
        let laterStat = await engine.getGlobalStat()
        XCTAssertGreaterThanOrEqual(laterStat.numActive, 1, "持续轮询失败后统计不应丢失 aria2 计数")
        let laterTask = await engine.getTask(added.gid)
        XCTAssertEqual(laterTask?.state, .active, "持续轮询失败后不应出现假终态")

        await engine.dispose(); disposed = true
    }

    func testRemovedAria2TaskIsNotResurrectedFromStaleCache() async throws {
        let workDir = tempDir()
        let dl = workDir + "/downloads"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workDir) }

        let server = try TestFileServer()
        defer { server.dispose() }
        server.addFile("slow.bin", Data(repeating: 6, count: 8 * 1024 * 1024),
                       chunkBytes: 16 * 1024, chunkDelayMs: 20)

        let store = TaskStore(filePath: workDir + "/tasks.json")
        let engine = makeEngine(workDir, dl, rpcPort: freePort(), store: store, pollIntervalMs: 200)
        var disposed = false
        var stoppedPid: Int32?
        defer {
            if let p = stoppedPid { kill(p, SIGCONT) }
            if !disposed { Task { await engine.dispose() } }
        }
        try await engine.start()

        guard let ariaPid = readPid(workDir), ariaPid > 0 else {
            await engine.dispose(); disposed = true
            return XCTFail("未读取到 aria2.pid")
        }

        let added = try await engine.addTask(NewTaskRequest(urls: [server.url("slow.bin")],
                                                            directory: dl, connections: 1))
        let (active, beforeStat) = await waitForActiveAria2Snapshot(engine, gid: added.gid)
        XCTAssertEqual(active?.state, .active, "测试前提：aria2 任务应处于 active 并进入快照")
        XCTAssertGreaterThan(beforeStat.numActive, 0, "测试前提：统计应包含 aria2 active 计数")
        XCTAssertGreaterThan(beforeStat.downloadSpeed, 0, "测试前提：统计应包含 aria2 下载速度")

        let removed = try await engine.remove(added.gid, deleteFile: true)
        XCTAssertTrue(removed, "remove 应返回成功")

        // 冻结 aria2 阻止刷新快照，验证回退不会复活已删任务
        XCTAssertEqual(kill(ariaPid, SIGSTOP), 0, "应能暂停 aria2 进程")
        stoppedPid = ariaPid
        let immediately = await engine.getAllTasks()
        XCTAssertFalse(immediately.contains { $0.gid == added.gid },
                       "已删除的 aria2 任务不应从陈旧缓存复活：\(immediately.map { $0.gid })")
        let viaGet = await engine.getTask(added.gid)
        XCTAssertNil(viaGet, "remove 后 getTask 不应再返回已删除的 aria2 任务")
        let statAfterRemove = await engine.getGlobalStat()
        XCTAssertEqual(statAfterRemove.numActive, 0,
                       "删除后回退统计不应继续包含已删任务的 active 计数：\(statAfterRemove)")
        XCTAssertEqual(statAfterRemove.numWaiting, 0,
                       "删除后回退统计不应继续包含已删任务的 waiting 计数：\(statAfterRemove)")
        XCTAssertEqual(statAfterRemove.numStopped, 0,
                       "删除后回退统计不应继续包含已删任务的 stopped 计数：\(statAfterRemove)")
        XCTAssertEqual(statAfterRemove.downloadSpeed, 0,
                       "删除后无剩余 active 任务，回退下载速度应归零：\(statAfterRemove)")
        XCTAssertEqual(statAfterRemove.uploadSpeed, 0,
                       "删除后无剩余 active/做种任务，回退上传速度应归零：\(statAfterRemove)")

        XCTAssertEqual(kill(ariaPid, SIGCONT), 0, "应能恢复 aria2 进程")
        stoppedPid = nil
        try? await Task.sleep(nanoseconds: 600_000_000)
        let later = await engine.getAllTasks()
        XCTAssertFalse(later.contains { $0.gid == added.gid }, "后续轮询后已删任务也不应复活")
        let laterGet = await engine.getTask(added.gid)
        XCTAssertNil(laterGet, "后续轮询后 getTask 仍应返回 nil")
        let laterStat = await engine.getGlobalStat()
        XCTAssertEqual(laterStat.numActive, 0, "后续轮询统计不应残留已删任务计数")
        XCTAssertEqual(laterStat.numWaiting, 0, "后续轮询统计不应残留已删任务计数")
        XCTAssertEqual(laterStat.numStopped, 0, "后续轮询统计不应残留已删任务计数")

        await engine.dispose(); disposed = true
    }
}
