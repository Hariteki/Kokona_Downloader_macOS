import XCTest
@testable import KokonaCore

/// 分段引擎运行期共享状态会在多个 worker、monitor、定时器之间并发读写，必须加锁；
/// 这里压测多连接、镜像失败、校验器中途变化下的结果字节精确性。
final class SegmentRuntimeStateTests: XCTestCase {
    private func tempDir(_ tag: String) -> String {
        let dir = NSTemporaryDirectory() + "kokona_\(tag)_" + UUID().uuidString
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir
    }

    private func payload(_ size: Int, seed: UInt64) -> Data {
        var buf = [UInt8](repeating: 0, count: size)
        var state = seed
        for i in 0..<size {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            buf[i] = UInt8((state >> 33) & 0xFF)
        }
        return Data(buf)
    }

    /// 8 连接 + 主地址 Range 全失败 + 一个 ETag 不符的诱饵镜像：应轮转到正确镜像补齐，字节一致且无残留。
    func testMultiConnectionMirrorFailuresStayByteExact() async throws {
        let workDir = tempDir("c19_mirror")
        let dl = workDir + "/dl"
        let parts = workDir + "/parts"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workDir) }

        let size = 3 * 1024 * 1024
        let good = payload(size, seed: 61)
        let decoy = payload(size, seed: 62)

        let server = try TestFileServer()
        defer { server.dispose() }
        // 主地址：探测和 Range 校验通过后，Range 请求一律 503，逼 worker 轮转镜像。
        server.addFile("primary.bin", good, headers: ["ETag": "\"v1\""], chunkBytes: 32 * 1024)
        server.failRequestsFrom("primary.bin", from: 3, status: 503, body: Data("busy".utf8))
        // 诱饵镜像：206 合法但 ETag 不符，校验必然失败。
        server.addFile("decoy.bin", decoy, headers: ["ETag": "\"v2\""], chunkBytes: 32 * 1024)
        // 正确镜像：先来几次 503 制造失败计数，再正常供给。
        server.addFile("mirror.bin", good, headers: ["ETag": "\"v1\""],
                       chunkBytes: 32 * 1024, chunkDelayMs: 4)
        server.failFirstRequests("mirror.bin", count: 10, status: 503)

        var opts = SegmentDownloadOptions(url: server.url("primary.bin"), directory: dl)
        opts.mirrors = [server.url("decoy.bin"), server.url("mirror.bin")]
        opts.fileName = "out.bin"
        opts.partsDirectory = parts
        opts.partKey = "c19-mirror"
        opts.maxConnections = 8
        opts.minSplitSize = 256 * 1024
        opts.maxRetries = 12
        opts.stallTimeout = 30

        let d = SegmentHttpDownloader()
        defer { d.dispose() }
        let result = try await d.download(opts, ct: CancellationToken())

        XCTAssertEqual(result.state, .completed)
        let written = try Data(contentsOf: URL(fileURLWithPath: dl + "/out.bin"))
        XCTAssertEqual(written.count, good.count)
        XCTAssertEqual(written, good, "多连接 + 镜像失败 + 206 校验失败后落盘字节必须与源逐字节一致")
        XCTAssertGreaterThanOrEqual(server.requestCount(for: "decoy.bin"), 1, "诱饵镜像应被 206 校验拒绝")
        XCTAssertGreaterThanOrEqual(server.requestCount(for: "mirror.bin"), 1, "应轮转到正确镜像")
        let leftovers = ((try? FileManager.default.contentsOfDirectory(atPath: parts)) ?? [])
            .filter { $0.hasSuffix(".kdpart") || $0.hasSuffix(".kdpart.state.json") }
        XCTAssertTrue(leftovers.isEmpty, "完成后不应残留断点文件：\(leftovers)")
    }

    /// 下载中远端换成同长度新版本（新 ETag）：必须整体重下新版本，不能新旧拼接。
    func testConcurrentValidatorMismatchStopsAndRetriesFromScratch() async throws {
        let workDir = tempDir("c19_validator")
        let dl = workDir + "/dl"
        let parts = workDir + "/parts"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workDir) }

        let size = 2 * 1024 * 1024
        let old = payload(size, seed: 71)
        let new = payload(size, seed: 72)

        let server = try TestFileServer()
        defer { server.dispose() }
        server.addFile("v.bin", old, headers: ["ETag": "\"v1\""], chunkBytes: 32 * 1024, chunkDelayMs: 4)
        // 第 8 次请求起（多连接并行下载中）换成新版本。
        server.replaceFileFromRequest("v.bin", requestNumber: 8, content: new,
                                      headers: ["ETag": "\"v2\""], honorIfRange: true)

        var opts = SegmentDownloadOptions(url: server.url("v.bin"), directory: dl)
        opts.fileName = "out.bin"
        opts.partsDirectory = parts
        opts.partKey = "c19-validator"
        opts.maxConnections = 8
        opts.maxRetries = 12
        opts.stallTimeout = 30

        let d = SegmentHttpDownloader()
        defer { d.dispose() }
        let result = try await d.download(opts, ct: CancellationToken())

        XCTAssertEqual(result.state, .completed)
        let written = try Data(contentsOf: URL(fileURLWithPath: dl + "/out.bin"))
        XCTAssertEqual(written.count, size)
        XCTAssertEqual(written, new, "远端版本变化后必须是同一版本的完整字节，不能是两版拼接")
    }
}
