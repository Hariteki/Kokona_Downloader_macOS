import XCTest
@testable import KokonaCore

/// 断点续传与 Range 测试：暂停 → 恢复 → 206 续传至完成，内容逐字节一致；多连接确实使用 Range。
final class ResumeRangeTests: XCTestCase {
    private func tempDir() -> String {
        let dir = NSTemporaryDirectory() + "kokona_m1_" + UUID().uuidString
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir
    }

    func testPauseThenResumeWith206CompletesAndContentMatches() async throws {
        let workDir = tempDir()
        let dl = workDir + "/downloads"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workDir) }

        let total = 4 * 1024 * 1024
        var content = [UInt8](repeating: 0, count: total)
        var state = UInt64(7)
        for i in 0..<total {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            content[i] = UInt8((state >> 33) & 0xFF)
        }
        let payload = Data(content)

        let server = try TestFileServer()
        defer { server.dispose() }
        // 64KB / 100ms ≈ 640KB/s，4MB 约 6s，便于在下载中暂停
        server.addFile("drip.bin", payload, chunkBytes: 64 * 1024, chunkDelayMs: 100)

        var opts = SegmentDownloadOptions(url: server.url("drip.bin"), directory: dl)
        opts.maxConnections = 1
        opts.fileName = "drip.bin"
        opts.partKey = "resume-drip"

        let d1 = SegmentHttpDownloader()
        let ct1 = CancellationToken()
        let pausedBox = AtomicBox<Int64>(0)
        let progress: @Sendable (SegmentProgress) -> Void = { p in
            if p.completedLength > 0 && p.completedLength < Int64(total) {
                pausedBox.set(p.completedLength)
                ct1.cancel()
            }
        }
        do {
            _ = try await d1.download(opts, progress: progress, ct: ct1)
        } catch KokonaError.cancelled { /* 预期 */ }
        d1.dispose()

        let pausedBytes = pausedBox.get()
        XCTAssertGreaterThan(pausedBytes, 0, "暂停前应已有部分进度")
        XCTAssertLessThan(pausedBytes, Int64(total), "暂停前不应已完成")

        let partsDir = dl
        let part = partsDir + "/resume-drip.kdpart"
        XCTAssertTrue(FileManager.default.fileExists(atPath: part))
        let st = SegmentHttpDownloader.tryLoadState(part + ".state.json")
        XCTAssertNotNil(st)
        XCTAssertEqual(st!.totalLength, Int64(total))

        let rangesBefore = server.rangeRequestCount

        // 第二次下载：续传
        let d2 = SegmentHttpDownloader()
        defer { d2.dispose() }
        let result = try await d2.download(opts, ct: CancellationToken())
        XCTAssertEqual(result.state, .completed)
        XCTAssertEqual(result.completedLength, Int64(total))
        XCTAssertGreaterThan(server.rangeRequestCount, rangesBefore, "续传应使用 Range")

        let written = try Data(contentsOf: URL(fileURLWithPath: dl + "/drip.bin"))
        XCTAssertEqual(written, payload)
    }

    func testMultiConnectionSegmentedDownloadUsesRangeAndContentComplete() async throws {
        let workDir = tempDir()
        let dl = workDir + "/downloads"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workDir) }

        let total = 2 * 1024 * 1024
        var content = [UInt8](repeating: 0, count: total)
        var state = UInt64(11)
        for i in 0..<total {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            content[i] = UInt8((state >> 33) & 0xFF)
        }
        let payload = Data(content)

        let server = try TestFileServer()
        defer { server.dispose() }
        server.addFile("multi.bin", payload, chunkBytes: 16 * 1024, chunkDelayMs: 2)

        var opts = SegmentDownloadOptions(url: server.url("multi.bin"), directory: dl)
        opts.maxConnections = 4
        opts.minSplitSize = 64 * 1024
        opts.fileName = "multi.bin"
        opts.partKey = "resume-multi"

        let d = SegmentHttpDownloader()
        defer { d.dispose() }
        let result = try await d.download(opts, ct: CancellationToken())
        XCTAssertEqual(result.state, .completed)
        XCTAssertEqual(result.completedLength, Int64(total))
        XCTAssertGreaterThan(server.rangeRequestCount, 1, "多连接分段应发多个 Range 请求")

        let written = try Data(contentsOf: URL(fileURLWithPath: dl + "/multi.bin"))
        XCTAssertEqual(written, payload)
    }
}
