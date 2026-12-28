import XCTest
@testable import KokonaCore

final class QueuedRestartTests: XCTestCase {
    func testRestartKeepsNeverStartedTasksButNotMissingCheckpoints() async throws {
        let work = NSTemporaryDirectory() + "kokona-queue-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: work) }
        let server = try TestFileServer()
        defer { server.dispose() }
        let bytes = Data(repeating: 1, count: 1024 * 1024)
        server.addFile("slow.bin", bytes, chunkBytes: 8192, chunkDelayMs: 100)
        var cfg = EngineConfig(aria2Path: work + "/unused", workDir: work, defaultDownloadDir: work, rpcSecret: "test")
        cfg.useSegmentProtocol = true
        cfg.segmentPartsDir = work + "/parts"
        cfg.maxConcurrentDownloads = 1
        cfg.btEnabled = false
        let path = work + "/tasks.json"
        let store = TaskStore(filePath: path)
        let engine = DownloadEngine(config: cfg, store: store)
        try await engine.start()
        let urls = [server.url("slow.bin")]
        _ = try await engine.addTask(NewTaskRequest(urls: urls, connections: 1))
        let task = try await engine.addTask(NewTaskRequest(urls: urls, fileName: "queued.bin", connections: 1))
        let part = work + "/parts/" + task.gid + ".kdpart"
        XCTAssertEqual(task.state, .waiting)
        XCTAssertEqual(store.getMeta(task.gid)?.awaitingFirstStart, true)
        await engine.dispose()
        store.saveNow()
        XCTAssertFalse(FileManager.default.fileExists(atPath: part))

        let reopened = TaskStore(filePath: path)
        let restarted = DownloadEngine(config: cfg, store: reopened)
        try await restarted.start()
        let restored = await restarted.getTask(task.gid)
        XCTAssertEqual(restored?.state, .paused)
        XCTAssertEqual(restored?.name, "queued.bin")
        XCTAssertEqual(restored?.split, 1)
        try await restarted.resume(task.gid)
        let deadline = Date().addingTimeInterval(5)
        while reopened.getMeta(task.gid)?.awaitingFirstStart == true, Date() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertNil(reopened.getMeta(task.gid)?.awaitingFirstStart)
        XCTAssertTrue(FileManager.default.fileExists(atPath: part))
        await restarted.dispose()
        reopened.saveNow()

        // 启动过的任务若丢失断点，不能再当作未开始的排队项：恢复为已暂停并给出提示，而不是消失。
        try FileManager.default.removeItem(atPath: part)
        let last = DownloadEngine(config: cfg, store: TaskStore(filePath: path))
        try await last.start()
        let recovered = await last.getTask(task.gid)
        XCTAssertEqual(recovered?.state, .paused)
        XCTAssertEqual(recovered?.errorMessage, "断点文件已丢失（可能被误删或磁盘清理），点“继续”将从头下载")
        await last.dispose()
    }
}
