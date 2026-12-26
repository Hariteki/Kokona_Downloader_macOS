import XCTest
@testable import KokonaCore

/// 内置分段任务要走和 aria2 相同的状态迁移：新建发 isNewTask，完成带新鲜的 finishedAt。
final class EventFlowTests: XCTestCase {
    private func tempDir() -> String {
        let dir = NSTemporaryDirectory() + "kokona_m2_" + UUID().uuidString
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir
    }

    func testSegmentTaskRaisesNewTaskEventOnceAndCompletedWithFreshFinishedAt() async throws {
        let workDir = tempDir()
        let dl = workDir + "/dl"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workDir) }

        var cfg = EngineConfig(aria2Path: try TestAria2.requirePath(), workDir: workDir,
                               defaultDownloadDir: dl, rpcSecret: "seg-test-secret")
        cfg.useSegmentProtocol = true
        cfg.segmentPartsDir = workDir + "/parts"
        cfg.btEnabled = false
        cfg.pollIntervalMs = 200
        let engine = DownloadEngine(config: cfg, store: TaskStore(filePath: workDir + "/tasks.json"))
        defer { Task { await engine.dispose() } }

        let eventsBox = AtomicBox<[EngineEvent]>([])
        engine.onEvent { e in
            var cur = eventsBox.get()
            cur.append(e)
            eventsBox.set(cur)
        }

        let server = try TestFileServer()
        defer { server.dispose() }
        server.addFile("evt.bin", Data(repeating: 6, count: 256 * 1024), chunkBytes: 16 * 1024, chunkDelayMs: 40)

        try await engine.start()
        let task = try await engine.addTask(NewTaskRequest(urls: [server.url("evt.bin")], directory: dl))
        XCTAssertTrue(task.gid.hasPrefix("seg-"))

        let deadline1 = Date().addingTimeInterval(15)
        while Date() < deadline1 {
            let evs = eventsBox.get()
            if evs.contains(where: { $0.kind == .taskChanged && $0.task?.gid == task.gid && $0.isNewTask }) { break }
            try? await Task.sleep(nanoseconds: 80_000_000)
        }
        XCTAssertTrue(eventsBox.get().contains(where: { $0.kind == .taskChanged && $0.task?.gid == task.gid && $0.isNewTask }),
                      "未收到 isNewTask 的 taskChanged（进度浮窗不会弹）")

        let deadline2 = Date().addingTimeInterval(30)
        while Date() < deadline2 {
            let evs = eventsBox.get()
            if evs.contains(where: { $0.kind == .taskChanged && $0.task?.gid == task.gid && $0.task?.state == .completed }) { break }
            try? await Task.sleep(nanoseconds: 80_000_000)
        }
        let done = eventsBox.get().first { $0.kind == .taskChanged && $0.task?.gid == task.gid && $0.task?.state == .completed }?.task
        XCTAssertNotNil(done, "未收到 completed 的 taskChanged（完成通知不会弹）")
        XCTAssertNotNil(done!.finishedAt)
        XCTAssertLessThan(Date().timeIntervalSince(done!.finishedAt!), 10, "finishedAt 不新鲜，NotificationRules 会丢弃该通知")

        let newCount = eventsBox.get().filter { $0.kind == .taskChanged && $0.task?.gid == task.gid && $0.isNewTask }.count
        XCTAssertEqual(newCount, 1, "isNewTask 只能消费一次，否则浮窗会被反复创建")

        // 分段引擎速度不能重复计数：完成后速度应为 0
        let stats = await engine.getGlobalStat()
        XCTAssertEqual(stats.numActive, 0, "任务完成后不应仍计入活动任务（否则速度会被重复计数）：\(stats)")
        XCTAssertEqual(stats.downloadSpeed, 0, "任务完成后无活动下载，下载速度应为 0：\(stats)")
    }
}
