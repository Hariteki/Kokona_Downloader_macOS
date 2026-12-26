import XCTest
@testable import KokonaCore

/// 206 响应要校验 Content-Range 起点、总长、Content-Length 和 Content-Encoding，不符就拒绝。
final class ContentRangeValidationTests: XCTestCase {
    private func tempDir() -> String {
        let dir = NSTemporaryDirectory() + "kokona_c14_" + UUID().uuidString
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir
    }

    private func payload(_ size: Int) -> Data {
        var buf = [UInt8](repeating: 0, count: size)
        var state = UInt64(20261220)
        for i in 0..<size {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            buf[i] = UInt8((state >> 33) & 0xFF)
        }
        return Data(buf)
    }

    private func makeOptions(server: TestFileServer, path: String, workDir: String, key: String) throws -> SegmentDownloadOptions {
        let dl = workDir + "/dl"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        var opts = SegmentDownloadOptions(url: server.url(path), directory: dl)
        opts.fileName = "out.bin"
        opts.partsDirectory = workDir + "/parts"
        opts.partKey = key
        opts.maxConnections = 4
        opts.minSplitSize = 128 * 1024
        opts.maxRetries = 3
        opts.stallTimeout = 3
        return opts
    }

    /// 206 返回的起点和请求不符：必须拒绝，不能写到错误偏移。
    func test206WithWrongStartIsRejectedInsteadOfWrittenAtWrongOffset() async throws {
        let workDir = tempDir()
        defer { try? FileManager.default.removeItem(atPath: workDir) }
        let data = payload(1024 * 1024)
        let server = try TestFileServer()
        defer { server.dispose() }
        server.addFile("shifted.bin", data, ignoreRangeStart: true)

        var opts = try makeOptions(server: server, path: "shifted.bin", workDir: workDir, key: "c14-shift")
        opts.fileName = "shifted.bin"
        let d = SegmentHttpDownloader()
        defer { d.dispose() }

        var completed = false
        do {
            _ = try await d.download(opts, ct: CancellationToken())
            completed = true
        } catch { /* 预期：不匹配的 206 不能完成下载 */ }
        XCTAssertFalse(completed, "Content-Range 起点与请求不符时不应完成下载")
        XCTAssertFalse(FileManager.default.fileExists(atPath: opts.directory + "/shifted.bin"),
                       "错误区间的数据不应被当成完整文件落盘")
    }

    /// 主地址 206 的 Content-Range 不合法时，应判为不可分段并切到合规镜像。
    func testVerifyRangeAndMirrorSelectionRejectMalformed206() async throws {
        let workDir = tempDir()
        defer { try? FileManager.default.removeItem(atPath: workDir) }
        let data = payload(1024 * 1024)
        let server = try TestFileServer()
        defer { server.dispose() }
        server.addFile("primary.bin", data, ignoreRangeStart: true, rangeTotalOverride: data.count + 4096)
        server.addFile("mirror.bin", data)

        var opts = try makeOptions(server: server, path: "primary.bin", workDir: workDir, key: "c14-mirror")
        opts.mirrors = [server.url("mirror.bin")]
        let d = SegmentHttpDownloader()
        defer { d.dispose() }

        let result = try await d.download(opts, ct: CancellationToken())
        XCTAssertEqual(result.state, .completed)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: opts.directory + "/out.bin")), data)
        XCTAssertGreaterThanOrEqual(server.requestCount(for: "mirror.bin"), 2,
                                    "镜像应被校验并用于分段下载，实际请求 \(server.requestCount(for: "mirror.bin")) 次")
    }

    /// 206 带 gzip 编码：应拒绝并回退到单连接 200。
    func test206WithNonIdentityContentEncodingIsRejected() async throws {
        let workDir = tempDir()
        defer { try? FileManager.default.removeItem(atPath: workDir) }
        let data = payload(1024 * 1024)
        let server = try TestFileServer()
        defer { server.dispose() }
        server.addFile("encoded.bin", data, rangeHeaders: ["Content-Encoding": "gzip"])

        let opts = try makeOptions(server: server, path: "encoded.bin", workDir: workDir, key: "c14-enc")
        let d = SegmentHttpDownloader()
        defer { d.dispose() }

        let result = try await d.download(opts, ct: CancellationToken())
        XCTAssertEqual(result.state, .completed)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: opts.directory + "/out.bin")), data)
    }

    /// Content-Range 格式非法的 206：应判无效并回退 200。
    func test206WithMalformedContentRangeIsRejected() async throws {
        let workDir = tempDir()
        defer { try? FileManager.default.removeItem(atPath: workDir) }
        let data = payload(1024 * 1024)
        let server = try TestFileServer()
        defer { server.dispose() }
        server.addFile("badformat.bin", data, ignoreRangeStart: true,
                       rangeHeaders: ["Content-Range": "bytes invalid"])
        let opts = try makeOptions(server: server, path: "badformat.bin", workDir: workDir, key: "c14-fmt")
        let d = SegmentHttpDownloader()
        defer { d.dispose() }

        let result = try await d.download(opts, ct: CancellationToken())
        XCTAssertEqual(result.state, .completed)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: opts.directory + "/out.bin")), data)
    }

    /// Content-Length 与 Content-Range 区间长度不符：应判无效并回退 200。
    func test206WithMismatchedContentLengthIsRejected() async throws {
        let workDir = tempDir()
        defer { try? FileManager.default.removeItem(atPath: workDir) }
        let data = payload(1024 * 1024)
        let server = try TestFileServer()
        defer { server.dispose() }
        server.addFile("badlen.bin", data, rangeHeaders: ["Content-Length": "0"])

        let opts = try makeOptions(server: server, path: "badlen.bin", workDir: workDir, key: "c14-len")
        let d = SegmentHttpDownloader()
        defer { d.dispose() }

        let result = try await d.download(opts, ct: CancellationToken())
        XCTAssertEqual(result.state, .completed)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: opts.directory + "/out.bin")), data)
    }
}
