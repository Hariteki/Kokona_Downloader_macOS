import XCTest
@testable import KokonaCore

/// 断点文件落位与重启恢复验收。
final class PartsRestoreTests: XCTestCase {
    private func tempDir() -> String {
        let dir = NSTemporaryDirectory() + "kokona_m2_" + UUID().uuidString
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir
    }

    private func payload(_ size: Int = 2 * 1024 * 1024) -> Data {
        var buf = [UInt8](repeating: 0, count: size)
        var state = UInt64(20261030)
        for i in 0..<size {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            buf[i] = UInt8((state >> 33) & 0xFF)
        }
        return Data(buf)
    }

    func testPartFileLivesInPartsDirAndDisappearsAfterCompletion() async throws {
        let workDir = tempDir()
        let dl = workDir + "/dl"
        let parts = workDir + "/parts"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workDir) }

        let payloadData = payload()
        let server = try TestFileServer()
        defer { server.dispose() }
        server.addFile("p.bin", payloadData, chunkBytes: 16 * 1024, chunkDelayMs: 25)

        var opts = SegmentDownloadOptions(url: server.url("p.bin"), directory: dl)
        opts.fileName = "p.bin"
        opts.partsDirectory = parts
        opts.partKey = "seg-20261030120000001"
        opts.maxConnections = 4
        opts.minSplitSize = 64 * 1024

        let d = SegmentHttpDownloader()
        defer { d.dispose() }
        let part = parts + "/seg-20261030120000001.kdpart"

        let task = Task { () async -> SegmentProgress in
            do { return try await d.download(opts, ct: CancellationToken()) }
            catch { return SegmentProgress(totalLength: 0, completedLength: 0, connections: 0, speed: 0, state: .failed, segments: 0, filePath: nil) }
        }

        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline && !FileManager.default.fileExists(atPath: part) {
            try? await Task.sleep(nanoseconds: 80_000_000)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: part), "断点没有落在 parts 目录")
        XCTAssertFalse(FileManager.default.fileExists(atPath: dl + "/p.bin.kdpart"), "下载目录里出现了 .kdpart —— 用户会看到中间文件")
        XCTAssertFalse(FileManager.default.fileExists(atPath: dl + "/p.bin"), "下载未完成时不该在下载目录里出现目标文件")

        let result = await task.value
        XCTAssertEqual(result.state, .completed)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dl + "/p.bin"), "完成后目标文件应出现在下载目录")
        XCTAssertFalse(FileManager.default.fileExists(atPath: part), "完成后断点文件必须被清理")
        XCTAssertFalse(FileManager.default.fileExists(atPath: part + ".state.json"), "完成后状态文件必须被清理")
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: dl + "/p.bin")), payloadData)
    }

    func testRestartRestoresUnfinishedTaskAsPausedThenResumeCompletes() async throws {
        let workDir = tempDir()
        let dl = workDir + "/dl"
        let storePath = workDir + "/tasks.json"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workDir) }

        let payloadData = payload()
        let server = try TestFileServer()
        defer { server.dispose() }
        // 慢速下载，才有稳定的"下到一半"窗口可供暂停
        server.addFile("r.bin", payloadData, chunkBytes: 16 * 1024, chunkDelayMs: 40)

        var cfg = EngineConfig(aria2Path: try TestAria2.requirePath(), workDir: workDir,
                               defaultDownloadDir: dl, rpcSecret: "seg-test-secret")
        cfg.useSegmentProtocol = true
        cfg.segmentPartsDir = workDir + "/parts"
        cfg.defaultConnections = 1
        cfg.btEnabled = false

        var gid: String
        var progressAtPause: Int64 = 0

        // ---- 第一次运行：下一部分后暂停，模拟用户关掉应用 ----
        do {
            let store = TaskStore(filePath: storePath)
            let engine = DownloadEngine(config: cfg, store: store)
            defer { Task { await engine.dispose() } }
            try await engine.start()
            let task = try await engine.addTask(NewTaskRequest(urls: [server.url("r.bin")], directory: dl))
            gid = task.gid
            XCTAssertTrue(gid.hasPrefix("seg-"))

            let deadline = Date().addingTimeInterval(30)
            var mid: DownloadTaskInfo?
            while Date() < deadline {
                let t = await engine.getTask(gid)
                if let t, t.completedLength > 256 * 1024 && t.totalLength == Int64(payloadData.count) { mid = t; break }
                try? await Task.sleep(nanoseconds: 80_000_000)
            }
            XCTAssertNotNil(mid, "没等到下了一部分")
            progressAtPause = mid!.completedLength

            try await engine.pause(gid)
            let deadline2 = Date().addingTimeInterval(20)
            var paused: DownloadTaskInfo?
            while Date() < deadline2 {
                let t = await engine.getTask(gid)
                if let t, t.state == .paused { paused = t; break }
                try? await Task.sleep(nanoseconds: 80_000_000)
            }
            XCTAssertNotNil(paused, "暂停未生效")
            store.saveNow()   // 防抖写盘 500ms，退出前手动落盘
            let deadlineState = Date().addingTimeInterval(10)
            while Date() < deadlineState && !FileManager.default.fileExists(atPath: workDir + "/parts/" + gid + ".kdpart.state.json") {
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
        }

        // ---- 第二次运行：全新引擎 + store，真正从磁盘恢复 ----
        let store2 = TaskStore(filePath: storePath)
        let engine2 = DownloadEngine(config: cfg, store: store2)
        defer { Task { await engine2.dispose() } }
        try await engine2.start()

        let restored = await engine2.getTask(gid)
        XCTAssertNotNil(restored)
        XCTAssertEqual(restored!.state, .paused)
        XCTAssertEqual(restored!.totalLength, Int64(payloadData.count))
        XCTAssertGreaterThanOrEqual(restored!.completedLength, progressAtPause,
                                    "恢复后进度丢失：暂停时 \(progressAtPause)，恢复后 \(restored!.completedLength)")

        try await engine2.resume(gid)
        let deadline3 = Date().addingTimeInterval(60)
        var done: DownloadTaskInfo?
        while Date() < deadline3 {
            let t = await engine2.getTask(gid)
            if let t, t.state == .completed { done = t; break }
            try? await Task.sleep(nanoseconds: 150_000_000)
        }
        XCTAssertNotNil(done, "续传未完成")
        XCTAssertTrue(FileManager.default.fileExists(atPath: dl + "/r.bin"), "续传完成后目标文件不存在")
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: dl + "/r.bin")), payloadData)
    }

    func testRestartWithoutPartFileRestoresPausedTaskWithHint() async throws {
        let workDir = tempDir()
        let dl = workDir + "/dl"
        let storePath = workDir + "/tasks.json"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workDir) }

        // 造一条"元数据在、断点没了"的残留
        let store = TaskStore(filePath: storePath)
        store.addMeta("seg-20261030120000009", meta: TaskMeta(
            gid: "seg-20261030120000009", taskNumber: 20261030120000009, name: "ghost.bin",
            urls: ["http://127.0.0.1:1/ghost.bin"], addedAt: Date().addingTimeInterval(-3600), dir: dl))
        store.saveNow()

        var cfg = EngineConfig(aria2Path: try TestAria2.requirePath(), workDir: workDir,
                               defaultDownloadDir: dl, rpcSecret: "seg-test-secret")
        cfg.useSegmentProtocol = true
        cfg.segmentPartsDir = workDir + "/parts"
        cfg.btEnabled = false
        let engine = DownloadEngine(config: cfg, store: TaskStore(filePath: storePath))
        defer { Task { await engine.dispose() } }
        try await engine.start()

        let recovered = await engine.getTask("seg-20261030120000009")
        XCTAssertNotNil(recovered, "断点丢失的未完成任务不应从列表消失")
        XCTAssertEqual(recovered?.state, .paused)
        XCTAssertEqual(recovered?.errorMessage, "断点文件缺失，点“继续”将从头下载")
        let all = await engine.getAllTasks()
        XCTAssertEqual(all.count, 1)
    }

    func testChunkTableSnapshotSurvivesJsonRoundTrip() throws {
        // 续传区间经 JSON 往返后必须不变，否则恢复后所有段会被判"已完成"。
        let table = ChunkTable()
        table.initialize(totalLength: 1000)
        table.claim(0)
        _ = table.split(segmentId: 0, pos: 400)

        let json = try JSONEncoder().encode(table.snapshot())
        let back = try JSONDecoder().decode([ChunkTable.Segment].self, from: json)

        XCTAssertEqual(back.count, 2)
        XCTAssertEqual(back.first { $0.id == 0 }?.end, 400)
        XCTAssertEqual(back.first { $0.id == 1 }?.end, 1000)
        XCTAssertEqual(back.first { $0.id == 1 }?.length, 600)
    }
}
