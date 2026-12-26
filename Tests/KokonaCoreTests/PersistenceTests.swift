import XCTest
@testable import KokonaCore

/// 内置分段任务的 gid 与编号跟 aria2 路径同源，且元数据会写进 tasks.json。
final class PersistenceTests: XCTestCase {
    private func tempDir() -> String {
        let dir = NSTemporaryDirectory() + "kokona_m2_" + UUID().uuidString
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir
    }

    func testAddTaskWritesMetadataAndUsesMonotonicTaskNumber() async throws {
        let workDir = tempDir()
        let dl = workDir + "/dl"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workDir) }

        var cfg = EngineConfig(aria2Path: try TestAria2.requirePath(), workDir: workDir,
                               defaultDownloadDir: dl, rpcSecret: "seg-test-secret")
        cfg.useSegmentProtocol = true
        cfg.segmentPartsDir = workDir + "/parts"
        cfg.btEnabled = false
        let store = TaskStore(filePath: workDir + "/tasks.json")
        let engine = DownloadEngine(config: cfg, store: store)
        defer { Task { await engine.dispose() } }

        let server = try TestFileServer()
        defer { server.dispose() }
        server.addFile("p1-a.bin", Data(repeating: 1, count: 64 * 1024))
        server.addFile("p1-b.bin", Data(repeating: 2, count: 64 * 1024))

        try await engine.start()
        let base = "http://127.0.0.1:\(server.port)"
        let t1 = try await engine.addTask(NewTaskRequest(urls: ["\(base)/p1-a.bin"], directory: dl))
        let t2 = try await engine.addTask(NewTaskRequest(urls: ["\(base)/p1-b.bin"], directory: dl))

        XCTAssertTrue(t1.gid.hasPrefix("seg-"))
        XCTAssertEqual(t1.gid, "seg-\(t1.taskNumber)")
        XCTAssertEqual(t2.gid, "seg-\(t2.taskNumber)")
        XCTAssertGreaterThan(t2.taskNumber, t1.taskNumber, "taskNumber 未递增：\(t1.taskNumber) → \(t2.taskNumber)")

        let meta = store.getMeta(t1.gid)
        XCTAssertNotNil(meta)
        XCTAssertEqual(meta!.taskNumber, t1.taskNumber)
        XCTAssertFalse(meta!.isBt)
        XCTAssertEqual(meta!.urls[0], "\(base)/p1-a.bin")
        XCTAssertTrue(engine.isSegmentTask(t1.gid), "引擎门面不认识刚创建的 seg gid")
    }

    func testUnknownSegmentGidThrowsInsteadOfSilentlySucceeding() async throws {
        let workDir = tempDir()
        let dl = workDir + "/dl"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workDir) }

        var cfg = EngineConfig(aria2Path: try TestAria2.requirePath(), workDir: workDir,
                               defaultDownloadDir: dl, rpcSecret: "seg-test-secret")
        cfg.useSegmentProtocol = true
        cfg.segmentPartsDir = workDir + "/parts"
        cfg.btEnabled = false
        let engine = DownloadEngine(config: cfg, store: TaskStore(filePath: workDir + "/tasks.json"))
        defer { Task { await engine.dispose() } }
        try await engine.start()

        do {
            try await engine.pause("seg-99999999999999999")
            XCTFail("应抛错")
        } catch { /* 预期 */ }
        do {
            _ = try await engine.remove("seg-99999999999999999")
            XCTFail("应抛错")
        } catch { /* 预期 */ }
    }
}
