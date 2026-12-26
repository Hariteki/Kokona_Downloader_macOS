import XCTest
@testable import KokonaCore

/// 多地址（镜像）验收：主地址 404 或半路挂掉都要能切到备用地址，且落盘内容正确。
final class MirrorTests: XCTestCase {
    private func tempDir() -> String {
        let dir = NSTemporaryDirectory() + "kokona_m2_" + UUID().uuidString
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir
    }

    private func payload(_ size: Int) -> Data {
        var buf = [UInt8](repeating: 0, count: size)
        var state = UInt64(20261102)
        for i in 0..<size {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            buf[i] = UInt8((state >> 33) & 0xFF)
        }
        return Data(buf)
    }

    func testPrimaryFailsProbeFallsBackToMirror() async throws {
        let workDir = tempDir()
        let dl = workDir + "/dl"
        let parts = workDir + "/parts"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workDir) }

        let payloadData = payload(512 * 1024)
        let server = try TestFileServer()
        defer { server.dispose() }
        server.addFile("real.bin", payloadData)

        var opts = SegmentDownloadOptions(url: server.url("missing.bin"), directory: dl)
        opts.mirrors = [server.url("real.bin")]
        opts.fileName = "real.bin"
        opts.partsDirectory = parts
        opts.partKey = "seg-mir1"

        let d = SegmentHttpDownloader()
        defer { d.dispose() }
        let result = try await d.download(opts, ct: CancellationToken())
        XCTAssertEqual(result.state, .completed)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: dl + "/real.bin")), payloadData)
        XCTAssertGreaterThanOrEqual(server.requestCount(for: "missing.bin"), 1, "主地址根本没被尝试")
    }

    func testPrimaryIgnoresRangeRangeWorkerSwitchesToMirror() async throws {
        let workDir = tempDir()
        let dl = workDir + "/dl"
        let parts = workDir + "/parts"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workDir) }

        let payloadData = payload(1024 * 1024)
        let server = try TestFileServer()
        defer { server.dispose() }
        // 主地址：收到 Range 也回整份 200（等于不支持分段）
        server.addFile("primary.bin", payloadData, chunkBytes: 16 * 1024, chunkDelayMs: 20, ignoreRange: true)
        server.addFile("mirror.bin", payloadData, chunkBytes: 16 * 1024, chunkDelayMs: 20)

        var opts = SegmentDownloadOptions(url: server.url("primary.bin"), directory: dl)
        opts.mirrors = [server.url("mirror.bin")]
        opts.fileName = "p.bin"
        opts.partsDirectory = parts
        opts.partKey = "seg-mir2"
        opts.maxConnections = 4

        let d = SegmentHttpDownloader()
        defer { d.dispose() }
        let result = try await d.download(opts, ct: CancellationToken())
        XCTAssertEqual(result.state, .completed)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: dl + "/p.bin")), payloadData)
        XCTAssertGreaterThanOrEqual(server.requestCount(for: "mirror.bin"), 2,
                                    "镜像只被请求 \(server.requestCount(for: "mirror.bin")) 次，分段没有切过去")
    }

    func testEnginePassesAllUrlsAsMirrors() async throws {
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

        let payloadData = payload(256 * 1024)
        let server = try TestFileServer()
        defer { server.dispose() }
        server.addFile("m.bin", payloadData)

        try await engine.start()
        let task = try await engine.addTask(NewTaskRequest(urls: [server.url("nope.bin"), server.url("m.bin")], directory: dl))

        let deadline = Date().addingTimeInterval(30)
        var done: DownloadTaskInfo?
        while Date() < deadline {
            let t = await engine.getTask(task.gid)
            if t?.state == .completed { done = t; break }
            if t?.state == .failed { XCTFail("任务失败：\(t?.errorMessage ?? "")"); break }
            try? await Task.sleep(nanoseconds: 150_000_000)
        }
        XCTAssertNotNil(done)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: dl + "/m.bin")), payloadData)
    }
}
