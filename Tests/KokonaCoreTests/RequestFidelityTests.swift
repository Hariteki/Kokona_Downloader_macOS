import XCTest
@testable import KokonaCore

/// 请求保真验收：扩展传来的请求头必须原样发出，并按 Content-Disposition 决定落盘名。
final class RequestFidelityTests: XCTestCase {
    private func tempDir() -> String {
        let dir = NSTemporaryDirectory() + "kokona_m2_" + UUID().uuidString
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir
    }

    private func payload(_ size: Int) -> Data {
        var buf = [UInt8](repeating: 0, count: size)
        var state = UInt64(20261101)
        for i in 0..<size {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            buf[i] = UInt8((state >> 33) & 0xFF)
        }
        return Data(buf)
    }

    func testCustomHeadersAreSentOnEveryRequestIncludingRange() async throws {
        let workDir = tempDir()
        let dl = workDir + "/dl"
        let parts = workDir + "/parts"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workDir) }

        let payloadData = payload(1024 * 1024)
        let server = try TestFileServer()
        defer { server.dispose() }
        // 慢一点，保证 250ms 的切分 tick 一定发生
        server.addFile("h.bin", payloadData, chunkBytes: 16 * 1024, chunkDelayMs: 30)

        var opts = SegmentDownloadOptions(url: server.url("h.bin"), directory: dl)
        opts.fileName = "h.bin"
        opts.partsDirectory = parts
        opts.partKey = "seg-h1"
        opts.maxConnections = 3
        opts.headers = [
            "Cookie: session=abc123",
            "Authorization: Bearer token-xyz",
            "User-Agent: MyAgent/1.0",
            "Accept-Encoding: gzip"   // 必须被忽略：压缩会破坏按偏移写盘
        ]

        let d = SegmentHttpDownloader()
        defer { d.dispose() }
        let result = try await d.download(opts, ct: CancellationToken())
        XCTAssertEqual(result.state, .completed)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: dl + "/h.bin")), payloadData)

        let seen = server.requestHeaders
        XCTAssertFalse(seen.isEmpty)
        for h in seen {
            XCTAssertEqual(h["cookie"], "session=abc123")
            XCTAssertEqual(h["authorization"], "Bearer token-xyz")
            XCTAssertEqual(h["user-agent"], "MyAgent/1.0")
            XCTAssertEqual(h["accept-encoding"], "identity", "我们自己强制 identity，不能被扩展传的 gzip 顶掉")
        }
        XCTAssertTrue(seen.contains(where: { $0["range"] != nil }), "分片仍然正常：至少有一条带 Range 的请求")
    }

    func testContentDispositionDecidesNameWhenUrlHasNoFileName() async throws {
        let workDir = tempDir()
        let dl = workDir + "/dl"
        let parts = workDir + "/parts"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workDir) }

        let payloadData = payload(256 * 1024)
        let server = try TestFileServer()
        defer { server.dispose() }
        server.addFile("download", payloadData, headers: [
            "Content-Disposition": "attachment; filename*=UTF-8''%E5%AD%A3%E5%BA%A6%E6%8A%A5%E5%91%8A.pdf"
        ])

        var opts = SegmentDownloadOptions(url: server.url("download"), directory: dl)
        opts.partsDirectory = parts
        opts.partKey = "seg-cd1"

        let d = SegmentHttpDownloader()
        defer { d.dispose() }
        let result = try await d.download(opts, ct: CancellationToken())
        XCTAssertEqual(result.state, .completed)
        XCTAssertTrue(result.filePath!.hasSuffix("季度报告.pdf"), "filePath=\(result.filePath!)")
        XCTAssertTrue(FileManager.default.fileExists(atPath: dl + "/季度报告.pdf"), "落盘名没有按 Content-Disposition 取")
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: dl + "/季度报告.pdf")), payloadData)
    }

    func testContentDispositionPathTraversalIsStripped() async throws {
        let workDir = tempDir()
        let dl = workDir + "/dl"
        let parts = workDir + "/parts"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workDir) }

        let server = try TestFileServer()
        defer { server.dispose() }
        server.addFile("evil", payload(64 * 1024), headers: [
            "Content-Disposition": "attachment; filename=\"../../evil.txt\""
        ])

        var opts = SegmentDownloadOptions(url: server.url("evil"), directory: dl)
        opts.partsDirectory = parts
        opts.partKey = "seg-cd2"

        let d = SegmentHttpDownloader()
        defer { d.dispose() }
        let result = try await d.download(opts, ct: CancellationToken())
        XCTAssertEqual(result.state, .completed)
        XCTAssertEqual(result.filePath, dl + "/evil.txt")
        XCTAssertTrue(FileManager.default.fileExists(atPath: dl + "/evil.txt"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: workDir + "/evil.txt"), "文件被写到下载目录之外了")
    }

    func testResumeKeepsResolvedNameInsteadOfFallingBackToUrl() async throws {
        let workDir = tempDir()
        let dl = workDir + "/dl"
        let parts = workDir + "/parts"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workDir) }

        let payloadData = payload(1024 * 1024)
        let server = try TestFileServer()
        defer { server.dispose() }
        server.addFile("dl", payloadData, headers: ["Content-Disposition": "attachment; filename=\"movie.bin\""],
                       chunkBytes: 8 * 1024, chunkDelayMs: 40)

        var opts = SegmentDownloadOptions(url: server.url("dl"), directory: dl)
        opts.partsDirectory = parts
        opts.partKey = "seg-resume-name"
        opts.maxConnections = 1

        let d1 = SegmentHttpDownloader()
        let ct1 = CancellationToken()
        let progress: @Sendable (SegmentProgress) -> Void = { p in
            if p.completedLength > 128 * 1024 { ct1.cancel() }
        }
        do { _ = try await d1.download(opts, progress: progress, ct: ct1) }
        catch KokonaError.cancelled { /* 预期 */ }
        d1.dispose()

        // 第二轮：续传，名字必须沿用第一轮解析出的 movie.bin
        let d2 = SegmentHttpDownloader()
        defer { d2.dispose() }
        let result = try await d2.download(opts, ct: CancellationToken())
        XCTAssertEqual(result.state, .completed)
        XCTAssertEqual(result.filePath, dl + "/movie.bin")
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: dl + "/movie.bin")), payloadData)
    }
}
