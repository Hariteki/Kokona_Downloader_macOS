import XCTest
@testable import KokonaCore

/// 内置分段引擎端到端测试：落盘逐字节一致，且服务端确实收到多区间并发请求。
final class HttpDownloaderTests: XCTestCase {
    private func tempDir() -> String {
        let dir = NSTemporaryDirectory() + "kokona_m2_" + UUID().uuidString
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir
    }

    private func payload(_ size: Int) -> Data {
        var buf = [UInt8](repeating: 0, count: size)
        var state = UInt64(12345)
        for i in 0..<size {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            buf[i] = UInt8((state >> 33) & 0xFF)
        }
        return Data(buf)
    }

    func testDownloadsCorrectBytesAndSplitsIntoMultipleRanges() async throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }

        let payloadData = payload(3 * 1024 * 1024)
        let server = try TestFileServer()
        defer { server.dispose() }
        // 每 64KB 停 12ms，让单连接够慢以触发多次切分
        server.addFile("file.bin", payloadData, chunkBytes: 64 * 1024, chunkDelayMs: 12)

        var opts = SegmentDownloadOptions(url: server.url("file.bin"), directory: dir)
        opts.fileName = "out.bin"
        opts.maxConnections = 4
        opts.minSplitSize = 128 * 1024

        let d = SegmentHttpDownloader()
        defer { d.dispose() }
        let result = try await d.download(opts, ct: CancellationToken())

        XCTAssertEqual(result.state, .completed)
        XCTAssertEqual(result.totalLength, Int64(payloadData.count))
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir + "/out.bin"), "下载产物不存在")
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: dir + "/out.bin")), payloadData, "落盘内容与源文件不一致")

        // 至少要出现过一次 Range 请求
        let seen = server.requestHeaders
        let rangeReqs = seen.filter { $0["range"] != nil }
        XCTAssertGreaterThanOrEqual(rangeReqs.count, 1,
                                    "未观察到 Range 请求，实际请求数=\(seen.count)，说明没有发生多线程分段切分")
        XCTAssertNil(seen.first?["range"], "首条连接应当是裸 GET")

        // 必须真的发生过并行
        XCTAssertGreaterThanOrEqual(server.maxConcurrent, 2,
                                    "并发连接峰值只有 \(server.maxConcurrent)，分段没有产生真正的并行下载")
    }

    func testPlainDownloadReprobesWhenBodyDiffersFromProbe() async throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let server = try TestFileServer()
        defer { server.dispose() }
        let old = Data(repeating: 65, count: 65536)
        let headers = ["Accept-Ranges": "none", "Cache-Control": "no-store"]
        // 长度变化时不提供校验器，等长换版只改 ETag，同时检查正常响应无需额外请求。
        for (name, size, version) in [("grow", 131072, false), ("shrink", 32768, false),
                                      ("replace", 65536, true), ("same", 65536, false)] {
            let path = name + ".bin"
            let expected = name == "same" ? old : Data(repeating: 66, count: size)
            var probe = headers
            var body = headers
            if version {
                probe["ETag"] = "\"v1\""
                body["ETag"] = "\"v2\""
            }
            server.addFile(path, old, headers: probe, ignoreRange: true)
            server.replaceFileFromRequest(path, requestNumber: 2, content: expected, headers: body)
            let d = SegmentHttpDownloader()
            defer { d.dispose() }
            let opts = SegmentDownloadOptions(url: server.url(path), directory: dir)
            let result = try await d.download(opts)
            XCTAssertEqual(result.state, .completed)
            XCTAssertEqual(result.totalLength, Int64(size))
            XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: XCTUnwrap(result.filePath))), expected)
            XCTAssertEqual(server.requestCount(for: path), name == "same" ? 2 : 4)
        }
        XCTAssertFalse(server.requestHeaders.contains { $0["range"] != nil })
    }

    func testChunkTableSplitAtGivenPositionAndLinksSuccessor() {
        let table = ChunkTable()
        table.initialize(totalLength: 10_000_000)
        table.claim(0)
        table.advance(0, by: 400_000)

        let tail = table.split(segmentId: 0, pos: 400_000)
        XCTAssertNotNil(tail)
        XCTAssertEqual(table.segment(0)?.start, 0)
        XCTAssertEqual(table.segment(0)?.end, 400_000)
        XCTAssertEqual(table.segment(0)?.nextId, tail!.id)
        XCTAssertEqual(tail!.start, 400_000)
        XCTAssertEqual(tail!.end, 10_000_000)
        XCTAssertEqual(tail!.nextId, -1)
    }

    func testChunkTableRefusesToSplitWithoutProgress() {
        let table = ChunkTable()
        table.initialize(totalLength: 10_000_000)
        table.claim(0)
        // Written = 0：切点未知，分段引擎也不会在这里切
        XCTAssertNil(table.pickSplittable(minTailBytes: 128 * 1024))
    }
}
