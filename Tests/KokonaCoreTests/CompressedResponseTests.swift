import XCTest
import zlib
@testable import KokonaCore

/// S-01 回归：服务器无视 `Accept-Encoding: identity`、强行返回压缩内容时，必须明确失败，
/// 不得把系统自动解压后的截断内容当成完整文件落盘；有未压缩镜像时改用镜像。
final class CompressedResponseTests: XCTestCase {
    private func tempDir(_ tag: String) -> String {
        let dir = NSTemporaryDirectory() + "kokona_gz_\(tag)_" + UUID().uuidString
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir
    }

    private func payload(_ size: Int, seed: UInt64 = 7) -> Data {
        var buf = [UInt8](repeating: 0, count: size)
        var state = seed
        for i in 0..<size {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            buf[i] = UInt8((state >> 33) & 0xFF)
        }
        return Data(buf)
    }

    private func gzip(_ data: Data) -> Data {
        var strm = z_stream()
        let rc = deflateInit2_(&strm, Z_DEFAULT_COMPRESSION, Z_DEFLATED, 15 + 16, 8,
                               Z_DEFAULT_STRATEGY, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        guard rc == Z_OK else { return data }
        defer { deflateEnd(&strm) }
        var out = Data()
        let chunk = 64 * 1024
        var buf = [UInt8](repeating: 0, count: chunk)
        let status: Int32 = data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Int32 in
            strm.next_in = UnsafeMutablePointer<Bytef>(mutating: raw.bindMemory(to: Bytef.self).baseAddress)
            strm.avail_in = uInt(data.count)
            var st: Int32 = Z_OK
            repeat {
                let produced: Int = buf.withUnsafeMutableBufferPointer { bp in
                    strm.next_out = bp.baseAddress
                    strm.avail_out = uInt(chunk)
                    st = deflate(&strm, Z_FINISH)
                    return chunk - Int(strm.avail_out)
                }
                out.append(contentsOf: buf[0..<produced])
            } while st == Z_OK
            return st
        }
        return status == Z_STREAM_END ? out : data
    }

    private func makeOptions(serverURL: String, workDir: String, key: String) throws -> SegmentDownloadOptions {
        let dl = workDir + "/dl"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        var opts = SegmentDownloadOptions(url: serverURL, directory: dl)
        opts.fileName = "out.bin"
        opts.partsDirectory = workDir + "/parts"
        opts.partKey = key
        opts.maxConnections = 4
        opts.maxRetries = 2
        opts.stallTimeout = 4
        return opts
    }

    // MARK: 编码判定

    func testIdentityEncodingClassification() {
        XCTAssertTrue(HttpProbe.isIdentityEncoded([:]))
        XCTAssertTrue(HttpProbe.isIdentityEncoded(["content-encoding": "identity"]))
        XCTAssertTrue(HttpProbe.isIdentityEncoded(["content-encoding": " Identity "]))
        XCTAssertFalse(HttpProbe.isIdentityEncoded(["content-encoding": "gzip"]))
        XCTAssertFalse(HttpProbe.isIdentityEncoded(["content-encoding": "deflate"]))
        XCTAssertFalse(HttpProbe.isIdentityEncoded(["content-encoding": "br"]))
        XCTAssertFalse(HttpProbe.isIdentityEncoded(["content-encoding": "gzip, identity"]))
        XCTAssertFalse(HttpProbe.isIdentityEncoded(["content-encoding": "identity, gzip"]))

        let error = SegmentHttpDownloader.compressedResponseError(["content-encoding": "gzip"])
        guard case KokonaError.http(let message)? = error else {
            return XCTFail("压缩响应应返回可读错误")
        }
        XCTAssertTrue(message.contains("压缩"), message)
        XCTAssertTrue(message.contains("gzip"), message)
        XCTAssertNil(SegmentHttpDownloader.compressedResponseError(["content-encoding": "identity"]))
        XCTAssertNil(SegmentHttpDownloader.compressedResponseError([:]))
    }

    // MARK: 整体压缩响应：拒绝并给出可读错误

    /// 全零大文件压缩后只有几百字节：修复前会被截断成压缩后长度并误报完成（实测 S-01）。
    func testGzipResponseIsRejectedInsteadOfTruncatedCompletion() async throws {
        let workDir = tempDir("zeros")
        defer { try? FileManager.default.removeItem(atPath: workDir) }
        let raw = Data(repeating: 0, count: 2 * 1024 * 1024)
        let gz = gzip(raw)
        XCTAssertLessThan(gz.count, raw.count / 10, "前置：压缩后应明显变小")

        let server = try TestFileServer()
        defer { server.dispose() }
        server.addFile("zeros.bin", gz, headers: ["Content-Encoding": "gzip", "Cache-Control": "no-store"])
        let opts = try makeOptions(serverURL: server.url("zeros.bin"), workDir: workDir, key: "gz-zeros")

        let d = SegmentHttpDownloader()
        defer { d.dispose() }
        do {
            let result = try await d.download(opts, ct: CancellationToken())
            XCTFail("压缩响应不应被当成完成：\(result)")
        } catch KokonaError.http(let msg) {
            XCTAssertTrue(msg.contains("压缩"), "应给出中文原因：\(msg)")
            XCTAssertTrue(msg.contains("gzip"), "应说明服务器返回的编码：\(msg)")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: opts.directory + "/out.bin"),
                       "不得落盘截断的文件")
        XCTAssertEqual(server.requestCount(for: "zeros.bin"), 1,
                       "探测阶段发现压缩后应立即停止，不再发起正文请求")
    }

    /// 不可压缩的随机内容压缩后略大于原文：修复前会卡在 99.97% 直到超时；现在立即失败。
    func testIncompressibleGzipResponseFailsFast() async throws {
        let workDir = tempDir("random")
        defer { try? FileManager.default.removeItem(atPath: workDir) }
        let raw = payload(2 * 1024 * 1024)
        let gz = gzip(raw)
        let server = try TestFileServer()
        defer { server.dispose() }
        server.addFile("rand.bin", gz, headers: ["Content-Encoding": "gzip", "Cache-Control": "no-store"])
        var opts = try makeOptions(serverURL: server.url("rand.bin"), workDir: workDir, key: "gz-rand")
        opts.stallTimeout = 1

        let start = Date()
        let d = SegmentHttpDownloader()
        defer { d.dispose() }
        do {
            _ = try await d.download(opts, ct: CancellationToken())
            XCTFail("压缩响应不应完成")
        } catch KokonaError.http(let msg) {
            XCTAssertTrue(msg.contains("压缩"), msg)
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 1.0, "应在探测阶段立即失败，而不是等看门狗超时")
        XCTAssertFalse(FileManager.default.fileExists(atPath: opts.directory + "/out.bin"))
    }

    /// 分块传输（无 Content-Length）但带 gzip 编码：同样拒绝，不进入未知长度下载。
    func testChunkedGzipResponseIsRejected() async throws {
        let workDir = tempDir("chunked")
        defer { try? FileManager.default.removeItem(atPath: workDir) }
        let raw = payload(256 * 1024, seed: 11)
        let gz = gzip(raw)
        let server = try TestFileServer()
        defer { server.dispose() }
        server.addFile("chunked.bin", gz, headers: ["Content-Encoding": "gzip", "Cache-Control": "no-store"],
                       chunked: true)
        let opts = try makeOptions(serverURL: server.url("chunked.bin"), workDir: workDir, key: "gz-chunked")
        let d = SegmentHttpDownloader()
        defer { d.dispose() }
        do {
            _ = try await d.download(opts, ct: CancellationToken())
            XCTFail("分块压缩响应不应完成")
        } catch KokonaError.http(let msg) {
            XCTAssertTrue(msg.contains("压缩"), msg)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: opts.directory + "/out.bin"))
    }

    // MARK: 多镜像：有未压缩镜像时改用它

    func testCompressedPrimaryIsSkippedInFavorOfIdentityMirror() async throws {
        let workDir = tempDir("mirror")
        defer { try? FileManager.default.removeItem(atPath: workDir) }
        let raw = payload(512 * 1024, seed: 21)
        let gz = gzip(raw)
        let server = try TestFileServer()
        defer { server.dispose() }
        server.addFile("gz-primary.bin", gz, headers: ["Content-Encoding": "gzip", "Cache-Control": "no-store"])
        server.addFile("plain-mirror.bin", raw, headers: ["Cache-Control": "no-store"])

        var opts = try makeOptions(serverURL: server.url("gz-primary.bin"), workDir: workDir, key: "gz-mirror")
        opts.mirrors = [server.url("plain-mirror.bin")]
        let d = SegmentHttpDownloader()
        defer { d.dispose() }
        let result = try await d.download(opts, ct: CancellationToken())
        XCTAssertEqual(result.state, .completed)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: opts.directory + "/out.bin")), raw,
                       "应改用未压缩的镜像并得到完整无误的文件")
        XCTAssertEqual(server.requestCount(for: "gz-primary.bin"), 1, "主地址探测到压缩后应跳过")
    }

    // MARK: 压缩只出现在 206 分段响应

    /// 探测与普通 GET 未压缩、只有 Range 206 带 gzip：回退单连接后正常完成（原有行为保持）。
    func testGzipOnlyOn206FallsBackToPlainSingleConnection() async throws {
        let workDir = tempDir("rangeonly")
        defer { try? FileManager.default.removeItem(atPath: workDir) }
        let raw = payload(1024 * 1024, seed: 31)
        let server = try TestFileServer()
        defer { server.dispose() }
        server.addFile("range-gz.bin", raw, rangeHeaders: ["Content-Encoding": "gzip"])
        let opts = try makeOptions(serverURL: server.url("range-gz.bin"), workDir: workDir, key: "gz-range")
        let d = SegmentHttpDownloader()
        defer { d.dispose() }
        let result = try await d.download(opts, ct: CancellationToken())
        XCTAssertEqual(result.state, .completed)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: opts.directory + "/out.bin")), raw)
    }

    // MARK: 补充场景（对抗式审核）

    /// 所有地址都返回压缩内容：明确报压缩错误，不落盘、不进入正文下载。
    func testAllMirrorsCompressedFailsWithCompressedError() async throws {
        let workDir = tempDir("allmirror")
        defer { try? FileManager.default.removeItem(atPath: workDir) }
        let raw = payload(128 * 1024, seed: 51)
        let gz = gzip(raw)
        let server = try TestFileServer()
        defer { server.dispose() }
        server.addFile("gz-a.bin", gz, headers: ["Content-Encoding": "gzip", "Cache-Control": "no-store"])
        server.addFile("gz-b.bin", gz, headers: ["Content-Encoding": "gzip", "Cache-Control": "no-store"])

        var opts = try makeOptions(serverURL: server.url("gz-a.bin"), workDir: workDir, key: "gz-allmirror")
        opts.mirrors = [server.url("gz-b.bin")]
        let d = SegmentHttpDownloader()
        defer { d.dispose() }
        do {
            _ = try await d.download(opts, ct: CancellationToken())
            XCTFail("全部地址压缩时不应完成")
        } catch KokonaError.http(let msg) {
            XCTAssertTrue(msg.contains("压缩"), msg)
            XCTAssertTrue(msg.contains("gzip"), msg)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: opts.directory + "/out.bin"))
        XCTAssertEqual(server.requestCount(for: "gz-b.bin"), 1, "应尝试过镜像后停止")
    }

    /// 探测正常，但分段开始后（第 3 次请求起）服务器改回 gzip 206：立即失败，不写截断数据，断点保留。
    func testServerSwitchesToGzipMidDownloadOnRangePath() async throws {
        let workDir = tempDir("midrange")
        defer { try? FileManager.default.removeItem(atPath: workDir) }
        let raw = payload(512 * 1024, seed: 61)
        let gz = gzip(raw)
        let suffix = UUID().uuidString
        let path = "mid-range-\(suffix).bin"
        let server = try TestFileServer()
        defer { server.dispose() }
        server.addFile(path, raw, headers: ["Cache-Control": "no-store"])
        // 请求 1 探测、请求 2 verifyRange，之后 Range 206 都带 gzip
        server.replaceFileFromRequest(path, requestNumber: 3, content: gz,
                                      headers: ["Content-Encoding": "gzip", "Cache-Control": "no-store"])

        var opts = try makeOptions(serverURL: server.url(path), workDir: workDir, key: "gz-midrange")
        opts.maxConnections = 2
        let d = SegmentHttpDownloader()
        defer { d.dispose() }
        do {
            _ = try await d.download(opts, ct: CancellationToken())
            XCTFail("中途变成压缩响应不应完成")
        } catch KokonaError.http(let msg) {
            XCTAssertTrue(msg.contains("压缩"), msg)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: opts.directory + "/out.bin"), "不得落盘")
        XCTAssertTrue(FileManager.default.fileExists(atPath: workDir + "/parts/gz-midrange.kdpart"), "断点保留")
    }

    /// 单连接普通 GET 路径：第 2 次请求（正文 GET）起服务器返回 gzip 200：明确失败、不落盘。
    func testServerSwitchesToGzipMidDownloadOnPlain200Path() async throws {
        let workDir = tempDir("midplain")
        defer { try? FileManager.default.removeItem(atPath: workDir) }
        let raw = payload(256 * 1024, seed: 71)
        let gz = gzip(raw)
        let suffix = UUID().uuidString
        let path = "mid-plain-\(suffix).bin"
        let server = try TestFileServer()
        defer { server.dispose() }
        // ignoreRange → 单连接；探测（1）正常，正文 GET（2）起改成 gzip
        server.addFile(path, raw, headers: ["Cache-Control": "no-store"], ignoreRange: true)
        server.replaceFileFromRequest(path, requestNumber: 2, content: gz,
                                      headers: ["Content-Encoding": "gzip", "Cache-Control": "no-store"],
                                      honorIfRange: false)

        var opts = try makeOptions(serverURL: server.url(path), workDir: workDir, key: "gz-midplain")
        opts.maxConnections = 1
        let d = SegmentHttpDownloader()
        defer { d.dispose() }
        do {
            _ = try await d.download(opts, ct: CancellationToken())
            XCTFail("单连接中途变成压缩响应不应完成")
        } catch KokonaError.http(let msg) {
            XCTAssertTrue(msg.contains("压缩"), msg)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: opts.directory + "/out.bin"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: workDir + "/parts/gz-midplain.kdpart"))
    }

    /// 已有断点时服务器变成 gzip：报压缩错误且断点保留；恢复未压缩后继续下载成功。
    func testResumeWhenServerBecomesCompressedKeepsCheckpointThenCompletesAfterRestore() async throws {
        let workDir = tempDir("resumegz")
        defer { try? FileManager.default.removeItem(atPath: workDir) }
        let raw = payload(1024 * 1024, seed: 81)
        let gz = gzip(raw)
        let suffix = UUID().uuidString
        let path = "resume-gz-\(suffix).bin"
        let server = try TestFileServer()
        defer { server.dispose() }
        server.addFile(path, raw, headers: ["Cache-Control": "no-store"], chunkBytes: 16 * 1024, chunkDelayMs: 15)

        var opts = try makeOptions(serverURL: server.url(path), workDir: workDir, key: "gz-resume")
        opts.maxConnections = 1

        // 先下到一部分并取消
        let d1 = SegmentHttpDownloader()
        let ct1 = CancellationToken()
        let cancelled = AtomicBox(false)
        let progress: @Sendable (SegmentProgress) -> Void = { p in
            if p.completedLength >= 128 * 1024 && !cancelled.get() {
                cancelled.set(true)
                ct1.cancel()
            }
        }
        do { _ = try await d1.download(opts, progress: progress, ct: ct1) } catch KokonaError.cancelled {}
        d1.dispose()
        XCTAssertTrue(FileManager.default.fileExists(atPath: workDir + "/parts/gz-resume.kdpart"))

        // 服务端改成 gzip
        server.addFile(path, gz, headers: ["Content-Encoding": "gzip", "Cache-Control": "no-store"])
        let d2 = SegmentHttpDownloader()
        defer { d2.dispose() }
        do {
            _ = try await d2.download(opts, ct: CancellationToken())
            XCTFail("续传遇到压缩响应不应完成")
        } catch KokonaError.http(let msg) {
            XCTAssertTrue(msg.contains("压缩"), msg)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: workDir + "/parts/gz-resume.kdpart"), "断点保留")
        XCTAssertFalse(FileManager.default.fileExists(atPath: opts.directory + "/out.bin"))

        // 服务端恢复未压缩：继续下载成功且内容一致
        server.addFile(path, raw, headers: ["Cache-Control": "no-store"])
        let d3 = SegmentHttpDownloader()
        defer { d3.dispose() }
        let result = try await d3.download(opts, ct: CancellationToken())
        XCTAssertEqual(result.state, .completed)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: opts.directory + "/out.bin")), raw)
    }

    /// 401/403 带 Content-Encoding 仍按原状态码和登录提示报错，不误报为压缩错误。
    func testAuthFailuresWithContentEncodingKeepStatusCodeAndLoginHint() async throws {
        for status in [401, 403] {
            let workDir = tempDir("auth\(status)")
            defer { try? FileManager.default.removeItem(atPath: workDir) }
            let server = try TestFileServer()
            defer { server.dispose() }
            // 错误页是合法 gzip 正文并带 Content-Encoding：仍应按 401/403 报登录提示，而不是误报压缩错误
            server.addFile("auth.bin", gzip(Data("<html>denied</html>".utf8)),
                           headers: ["Content-Encoding": "gzip", "Cache-Control": "no-store"], status: status)
            let opts = try makeOptions(serverURL: server.url("auth.bin"), workDir: workDir, key: "gz-auth\(status)")
            let d = SegmentHttpDownloader()
            defer { d.dispose() }
            do {
                _ = try await d.download(opts, ct: CancellationToken())
                XCTFail("HTTP \(status) 不应完成")
            } catch KokonaError.http(let msg) {
                XCTAssertTrue(msg.contains("\(status)"), msg)
                XCTAssertFalse(msg.contains("压缩"), "不应误报为压缩错误：\(msg)")
                XCTAssertTrue(msg.contains("可能需要登录"), msg)
            }
        }
    }

    /// 显式 Content-Encoding: identity（含重复写法）按未压缩正常下载。
    func testExplicitIdentityEncodingDownloadsNormally() async throws {
        let workDir = tempDir("identity")
        defer { try? FileManager.default.removeItem(atPath: workDir) }
        let raw = payload(256 * 1024, seed: 91)
        let server = try TestFileServer()
        defer { server.dispose() }
        server.addFile("id.bin", raw, headers: ["Content-Encoding": "identity", "Cache-Control": "no-store"],
                       rangeHeaders: ["Content-Encoding": "identity"])
        let opts = try makeOptions(serverURL: server.url("id.bin"), workDir: workDir, key: "gz-identity")
        let d = SegmentHttpDownloader()
        defer { d.dispose() }
        let result = try await d.download(opts, ct: CancellationToken())
        XCTAssertEqual(result.state, .completed)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: opts.directory + "/out.bin")), raw)
    }
}
