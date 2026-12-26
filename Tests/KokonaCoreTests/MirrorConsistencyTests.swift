import XCTest
@testable import KokonaCore

/// 多镜像下载必须固定版本（总长 / ETag / Last-Modified），不能把不同版本的段拼进同一文件。
final class MirrorConsistencyTests: XCTestCase {
    private func tempDir() -> String {
        let dir = NSTemporaryDirectory() + "kokona_c15_" + UUID().uuidString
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

    func testProbe503RotatesToHealthyMirror() async throws {
        let workDir = tempDir()
        let dl = workDir + "/dl"
        let parts = workDir + "/parts"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workDir) }

        let data = payload(512 * 1024, seed: 11)
        let server = try TestFileServer()
        defer { server.dispose() }
        server.addFile("primary.bin", data, headers: ["ETag": "\"v1\""], status: 503)
        server.addFile("mirror.bin", data, headers: ["ETag": "\"v1\""])

        var opts = SegmentDownloadOptions(url: server.url("primary.bin"), directory: dl)
        opts.mirrors = [server.url("mirror.bin")]
        opts.fileName = "out.bin"
        opts.partsDirectory = parts
        opts.partKey = "c15-probe503"
        opts.maxConnections = 4

        let d = SegmentHttpDownloader()
        defer { d.dispose() }
        let result = try await d.download(opts, ct: CancellationToken())
        XCTAssertEqual(result.state, .completed)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: dl + "/out.bin")), data)
        XCTAssertGreaterThanOrEqual(server.requestCount(for: "primary.bin"), 1, "主地址应被探测过")
        XCTAssertGreaterThanOrEqual(server.requestCount(for: "mirror.bin"), 1, "应轮转到备用镜像")
    }

    /// 主地址忽略 Range、镜像 ETag 又不一致时，不能拿镜像替换整份文件。
    func testMirrorWithDifferentEtagIsNotUsedForRange() async throws {
        let workDir = tempDir()
        let dl = workDir + "/dl"
        let parts = workDir + "/parts"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workDir) }

        let a = payload(1024 * 1024, seed: 21)
        let b = payload(1024 * 1024, seed: 22)
        let server = try TestFileServer()
        defer { server.dispose() }
        server.addFile("primary.bin", a, headers: ["ETag": "\"v1\""], ignoreRange: true)
        server.addFile("mirror.bin", b, headers: ["ETag": "\"v2\""], chunkBytes: 16 * 1024)

        var opts = SegmentDownloadOptions(url: server.url("primary.bin"), directory: dl)
        opts.mirrors = [server.url("mirror.bin")]
        opts.fileName = "out.bin"
        opts.partsDirectory = parts
        opts.partKey = "c15-etag"
        opts.maxConnections = 4
        opts.minSplitSize = 256 * 1024

        let d = SegmentHttpDownloader()
        defer { d.dispose() }
        let result = try await d.download(opts, ct: CancellationToken())
        XCTAssertEqual(result.state, .completed)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: dl + "/out.bin")), a,
                       "镜像版本与初始探测不一致时不应替换为镜像内容")
    }

    /// Range 中途断开后回退到 ETag 不同的镜像：不能把两个版本的段拼进同一文件。
    func testDifferentEtagMirrorIsNotSplicedAfterRangeDrop() async throws {
        let workDir = tempDir()
        let dl = workDir + "/dl"
        let parts = workDir + "/parts"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workDir) }

        let a = payload(1024 * 1024, seed: 31)
        let b = payload(1024 * 1024, seed: 32)
        let server = try TestFileServer()
        defer { server.dispose() }
        server.addFile("primary.bin", a, headers: ["ETag": "\"v1\""],
                       chunkBytes: 16 * 1024, chunkDelayMs: 20)
        server.addFile("mirror.bin", b, headers: ["ETag": "\"v2\""], chunkBytes: 16 * 1024)
        server.dropFirstBodyAfterBytes("primary.bin", bytes: 512 * 1024)

        var opts = SegmentDownloadOptions(url: server.url("primary.bin"), directory: dl)
        opts.mirrors = [server.url("mirror.bin")]
        opts.fileName = "out.bin"
        opts.partsDirectory = parts
        opts.partKey = "c15-splice"
        opts.maxConnections = 1
        opts.maxRetries = 2
        opts.stallTimeout = 10

        let switched = AtomicBox(false)
        let progress: @Sendable (SegmentProgress) -> Void = { p in
            if p.completedLength >= 64 * 1024 && !switched.get() {
                switched.set(true)
                server.addFile("primary.bin", a, headers: ["ETag": "\"v1\""], status: 503)
            }
        }

        let d = SegmentHttpDownloader()
        defer { d.dispose() }
        do {
            let result = try await d.download(opts, progress: progress, ct: CancellationToken())
            let written = try Data(contentsOf: URL(fileURLWithPath: result.filePath ?? (dl + "/out.bin")))
            XCTAssertEqual(written, a, "镜像版本不一致时不得把不同版本拼进同一文件")
        } catch {
            XCTAssertFalse(FileManager.default.fileExists(atPath: dl + "/out.bin"),
                           "版本不一致失败时不应产出正式文件")
        }
    }

    func testMirrorWithDifferentLastModifiedIsNotUsedForRange() async throws {
        let workDir = tempDir()
        let dl = workDir + "/dl"
        let parts = workDir + "/parts"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workDir) }

        let a = payload(1024 * 1024, seed: 41)
        let b = payload(1024 * 1024, seed: 42)
        let t1 = "Wed, 01 Jan 2025 00:00:00 GMT"
        let t2 = "Thu, 02 Jan 2025 00:00:00 GMT"
        let server = try TestFileServer()
        defer { server.dispose() }
        server.addFile("primary.bin", a, headers: ["Last-Modified": t1], ignoreRange: true)
        server.addFile("mirror.bin", b, headers: ["Last-Modified": t2], chunkBytes: 16 * 1024)

        var opts = SegmentDownloadOptions(url: server.url("primary.bin"), directory: dl)
        opts.mirrors = [server.url("mirror.bin")]
        opts.fileName = "out.bin"
        opts.partsDirectory = parts
        opts.partKey = "c15-lastmod"
        opts.maxConnections = 4
        opts.minSplitSize = 256 * 1024

        let d = SegmentHttpDownloader()
        defer { d.dispose() }
        let result = try await d.download(opts, ct: CancellationToken())
        XCTAssertEqual(result.state, .completed)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: dl + "/out.bin")), a,
                       "镜像 Last-Modified 与初始探测不一致时不应替换为镜像内容")
    }
}
