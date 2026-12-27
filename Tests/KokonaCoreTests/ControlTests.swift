import XCTest
@testable import KokonaCore

/// 全部暂停/继续全部与最大同时下载数测试。
final class ControlTests: XCTestCase {
    private func tempDir() -> String {
        let dir = NSTemporaryDirectory() + "kokona_m2_" + UUID().uuidString
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeEngine(_ workDir: String, _ dl: String, maxConcurrent: Int = 3, connections: Int = 4) -> DownloadEngine {
        var cfg = EngineConfig(aria2Path: TestAria2.path, workDir: workDir,
                               defaultDownloadDir: dl, rpcSecret: "seg-test-secret")
        cfg.useSegmentProtocol = true
        cfg.maxConcurrentDownloads = maxConcurrent
        cfg.defaultConnections = connections
        cfg.segmentPartsDir = workDir + "/parts"
        cfg.btEnabled = false
        return DownloadEngine(config: cfg, store: TaskStore(filePath: workDir + "/tasks.json"))
    }

    private func waitTasks(_ engine: DownloadEngine, condition: @escaping ([DownloadTaskInfo]) -> Bool,
                           timeoutMs: Int, because: String) async throws -> [DownloadTaskInfo] {
        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000)
        var last: [DownloadTaskInfo] = []
        while Date() < deadline {
            last = await engine.getAllTasks()
            if condition(last) { return last }
            try? await Task.sleep(nanoseconds: 150_000_000)
        }
        XCTFail("\(because)；最后状态：[\(last.map { "\($0.gid):\($0.state):\($0.errorMessage ?? "")" }.joined(separator: ","))]")
        throw KokonaError.io("等待超时")
    }

    /// 条件轮询：要求在指定窗口内持续满足条件，中途违背立即失败。
    @discardableResult
    private func waitTaskStateStable(_ engine: DownloadEngine,
                                     condition: @escaping ([DownloadTaskInfo]) -> Bool,
                                     durationMs: Int,
                                     because: String) async throws -> [DownloadTaskInfo] {
        let required = Double(durationMs) / 1000
        let deadline = Date().addingTimeInterval(required + 15)
        var steadySince: Date?
        var last: [DownloadTaskInfo] = []
        while Date() < deadline {
            last = await engine.getAllTasks()
            if condition(last) {
                if steadySince == nil { steadySince = Date() }
                if let steadySince, Date().timeIntervalSince(steadySince) >= required {
                    return last
                }
            } else {
                XCTFail("\(because)；观测到违背条件的状态：[\(last.map { "\($0.gid):\($0.state):\($0.completedLength)/\($0.totalLength)" }.joined(separator: ","))]")
                throw KokonaError.io("状态稳定性断言失败")
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTFail("\(because)；\(durationMs)ms 内未完成稳定观测，最后状态：[\(last.map { "\($0.gid):\($0.state)" }.joined(separator: ","))]")
        throw KokonaError.io("等待状态稳定超时")
    }

    func testPauseAllStopsSegmentTasksResumeAllRestartsThem() async throws {
        let workDir = tempDir()
        let dl = workDir + "/dl"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workDir) }

        let server = try TestFileServer()
        defer { server.dispose() }
        server.addFile("a.bin", Data(repeating: 1, count: 2 * 1024 * 1024), chunkBytes: 8 * 1024, chunkDelayMs: 100)
        server.addFile("b.bin", Data(repeating: 2, count: 2 * 1024 * 1024), chunkBytes: 8 * 1024, chunkDelayMs: 100)

        let engine = makeEngine(workDir, dl)
        defer { Task { await engine.dispose() } }
        try await engine.start()
        await engine.setMaxConcurrent(1)

        _ = try await engine.addTask(NewTaskRequest(urls: [server.url("a.bin")], directory: dl))
        _ = try await engine.addTask(NewTaskRequest(urls: [server.url("b.bin")], directory: dl))

        _ = try await waitTasks(engine, condition: { $0.filter { $0.state == .active }.count == 1 },
                                timeoutMs: 25000, because: "并发上限没有生效：没有出现「一个在跑」的稳态")

        let stable = try await waitTaskStateStable(
            engine,
            condition: { tasks in
                tasks.count == 2
                    && tasks.filter { $0.state == .active }.count == 1
                    && tasks.filter { $0.state == .waiting }.count == 1
            },
            durationMs: 1500,
            because: "并发上限没有持续生效（稳定观测窗口内应始终保持 1 active + 1 waiting）")
        let states = stable.map { $0.state }
        XCTAssertEqual(states.count, 2)
        XCTAssertEqual(states.filter { $0 == .active }.count, 1)
        XCTAssertEqual(states.filter { $0 == .waiting }.count, 1)

        _ = await engine.pauseAll()
        _ = try await waitTasks(engine, condition: { $0.count == 2 && $0.allSatisfy { $0.state == .paused } },
                                timeoutMs: 20000, because: "[seg] 全部暂停无效")

        _ = await engine.resumeAll()
        _ = try await waitTasks(engine, condition: { $0.filter { $0.state == .active }.count == 1 },
                                timeoutMs: 25000, because: "继续全部之后没有恢复到「一个在跑」的状态")
    }

    func testSingleResumeQueuesUntilActiveSlotIsFree() async throws {
        let workDir = tempDir()
        defer { try? FileManager.default.removeItem(atPath: workDir) }
        let server = try TestFileServer()
        defer { server.dispose() }
        let data = Data(repeating: 7, count: 1024 * 1024)
        server.addFile("first.bin", data, chunkBytes: 8192, chunkDelayMs: 100)
        server.addFile("second.bin", data, chunkBytes: 8192, chunkDelayMs: 100)
        var cfg = EngineConfig(aria2Path: workDir + "/unused", workDir: workDir,
                               defaultDownloadDir: workDir, rpcSecret: "test")
        cfg.useSegmentProtocol = true
        cfg.maxConcurrentDownloads = 1
        cfg.defaultConnections = 1
        cfg.btEnabled = false
        cfg.segmentPartsDir = workDir + "/parts"
        let engine = DownloadEngine(config: cfg)
        try await engine.start()
        let first = try await engine.addTask(NewTaskRequest(urls: [server.url("first.bin")]))
        let second = try await engine.addTask(NewTaskRequest(urls: [server.url("second.bin")]))
        try await engine.pause(second.gid)
        try await engine.resume(second.gid)
        let queued = await engine.getTask(second.gid)
        XCTAssertEqual(queued?.state, .waiting)
        try await engine.pause(first.gid)
        _ = try await waitTasks(engine, condition: {
            $0.contains { $0.gid == second.gid && $0.state == .active && $0.completedLength > 0 }
        }, timeoutMs: 8000, because: "首个任务暂停后，排队继续的任务应自动补位")
        await engine.dispose()
    }

    func testPauseSingleTaskDoesNotBecomeCompleted() async throws {
        let workDir = tempDir()
        let dl = workDir + "/dl"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workDir) }

        let server = try TestFileServer()
        defer { server.dispose() }
        server.addFile("p.bin", Data(repeating: 3, count: 2 * 1024 * 1024), chunkBytes: 8 * 1024, chunkDelayMs: 100)

        let engine = makeEngine(workDir, dl)
        defer { Task { await engine.dispose() } }
        try await engine.start()
        let task = try await engine.addTask(NewTaskRequest(urls: [server.url("p.bin")], directory: dl))

        _ = try await waitTasks(engine, condition: { $0.contains { $0.gid == task.gid && $0.completedLength > 0 } },
                                timeoutMs: 25000, because: "下载没有开始")

        try await engine.pause(task.gid)
        let paused = try await waitTasks(engine, condition: { $0.contains { $0.gid == task.gid && $0.state == .paused } },
                                         timeoutMs: 20000, because: "暂停没有生效")
            .first { $0.gid == task.gid }!
        XCTAssertLessThan(paused.completedLength, paused.totalLength,
                          "暂停时进度异常：\(paused.completedLength)/\(paused.totalLength)")

        try await waitTaskStateStable(
            engine,
            condition: { tasks in
                tasks.contains {
                    $0.gid == task.gid && $0.state == .paused && $0.completedLength < $0.totalLength
                }
            },
            durationMs: 3000,
            because: "暂停后任务未持续保持 paused 或进度异常推进")
        let after = (await engine.getAllTasks()).first { $0.gid == task.gid }!
        XCTAssertEqual(after.state, .paused)
        XCTAssertLessThan(after.completedLength, after.totalLength)
    }

    func testPauseThenResumeContinuesWithoutHandleConflict() async throws {
        let workDir = tempDir()
        let dl = workDir + "/dl"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workDir) }

        let payloadData = Data(repeating: 7, count: 1024 * 1024)
        let server = try TestFileServer()
        defer { server.dispose() }
        server.addFile("pr.bin", payloadData, chunkBytes: 8 * 1024, chunkDelayMs: 60)

        let engine = makeEngine(workDir, dl)
        defer { Task { await engine.dispose() } }
        try await engine.start()
        let task = try await engine.addTask(NewTaskRequest(urls: [server.url("pr.bin")], directory: dl))

        _ = try await waitTasks(engine, condition: { $0.contains { $0.gid == task.gid && $0.completedLength > 0 } },
                                timeoutMs: 25000, because: "下载没有开始")

        try await engine.pause(task.gid)
        _ = try await waitTasks(engine, condition: { $0.contains { $0.gid == task.gid && $0.state == .paused } },
                                timeoutMs: 20000, because: "暂停没有生效")

        try await engine.resume(task.gid)
        let done = try await waitTasks(engine, condition: { $0.contains { $0.gid == task.gid && $0.state == .completed } },
                                       timeoutMs: 90000, because: "继续之后没有完成（可能是断点句柄冲突）")
            .first { $0.gid == task.gid }!
        XCTAssertEqual(done.totalLength, Int64(payloadData.count))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: dl + "/pr.bin")), payloadData)
    }

    func testBatchAddRoutesHttpTasksToSegmentEngine() async throws {
        let workDir = tempDir()
        let dl = workDir + "/dl"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workDir) }

        let server = try TestFileServer()
        defer { server.dispose() }
        server.addFile("b1.bin", Data(repeating: 4, count: 256 * 1024))
        server.addFile("b2.bin", Data(repeating: 5, count: 256 * 1024))

        let engine = makeEngine(workDir, dl)
        defer { Task { await engine.dispose() } }
        try await engine.start()
        let results = try await engine.addTasks([
            NewTaskRequest(urls: [server.url("b1.bin")], directory: dl),
            NewTaskRequest(urls: [server.url("b2.bin")], directory: dl)
        ])
        XCTAssertEqual(results.count, 2)
        XCTAssertTrue(results.allSatisfy { $0.gid.hasPrefix("seg-") })

        _ = try await waitTasks(engine, condition: { $0.count == 2 && $0.allSatisfy { $0.state == .completed } },
                                timeoutMs: 60000, because: "批量任务没有全部完成")
        XCTAssertTrue(FileManager.default.fileExists(atPath: dl + "/b1.bin"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: dl + "/b2.bin"))
    }
}
