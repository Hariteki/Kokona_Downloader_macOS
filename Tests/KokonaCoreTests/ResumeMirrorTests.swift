import XCTest
@testable import KokonaCore

/// 续传探测必须请求状态文件保存的地址；失败或响应头不合法时不能参与校验，
/// 否则错误页的 Content-Length 会被当成新总长，清空断点。
final class ResumeMirrorTests: XCTestCase {
    private func tempDir() -> String {
        let dir = NSTemporaryDirectory() + "kokona_c17_" + UUID().uuidString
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

    /// 构造真实镜像断点：主地址 404 → 轮转到镜像下一部分后取消；之后主地址改成带 Content-Length 的错误页，
    /// 验证续传保留断点、内容正确。
    private func assertResumeKeepsMirrorCheckpoint(errorStatus: Int, key: String,
                                                   file: StaticString = #filePath,
                                                   line: UInt = #line) async throws {
        let workDir = tempDir()
        defer { try? FileManager.default.removeItem(atPath: workDir) }
        let dl = workDir + "/dl"
        let parts = workDir + "/parts"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)

        let total = 512 * 1024
        let data = payload(total, seed: 20261220)
        let server = try TestFileServer()
        defer { server.dispose() }
        // 唯一路径 + no-store：避免旧 URLSession 缓存干扰本次请求
        let suffix = UUID().uuidString
        let primaryPath = "primary-\(suffix).bin"
        let mirrorPath = "mirror-\(suffix).bin"
        server.addFile(primaryPath, Data("not found".utf8),
                       headers: ["Cache-Control": "no-store"], status: 404)
        server.addFile(mirrorPath, data,
                       headers: ["ETag": "\"v1\"", "Cache-Control": "no-store"],
                       chunkBytes: 16 * 1024, chunkDelayMs: 30)

        var opts = SegmentDownloadOptions(url: server.url(primaryPath), directory: dl)
        opts.mirrors = [server.url(mirrorPath)]
        opts.fileName = "out.bin"
        opts.partsDirectory = parts
        opts.partKey = key
        opts.maxConnections = 1
        opts.maxRetries = 3
        opts.stallTimeout = 10

        let d1 = SegmentHttpDownloader()
        let ct = CancellationToken()
        let cancelled = AtomicBox(false)
        let progress: @Sendable (SegmentProgress) -> Void = { p in
            if p.completedLength >= 64 * 1024 && !cancelled.get() {
                cancelled.set(true)
                ct.cancel()
            }
        }
        do {
            _ = try await d1.download(opts, progress: progress, ct: ct)
        } catch KokonaError.cancelled {
        }
        d1.dispose()

        let part = parts + "/\(key).kdpart"
        let statePath = part + ".state.json"
        let saved = try XCTUnwrap(SegmentHttpDownloader.tryLoadState(statePath),
                                  "取消后应保留可续传的状态文件", file: file, line: line)
        XCTAssertEqual(saved.url.lowercased(), server.url(mirrorPath).lowercased(),
                       "状态文件应记录首次下载实际使用的镜像地址", file: file, line: line)
        let written = saved.segments.reduce(Int64(0)) { $0 + $1.written }
        XCTAssertGreaterThan(written, 0, "断点应已有部分进度", file: file, line: line)
        XCTAssertLessThan(written, Int64(total), "断点不应已下载完成", file: file, line: line)

        // 续传阶段：主地址改成返回带 Content-Length 的错误页
        let errorBody = Data("<html><body>\(errorStatus) upstream error page</body></html>".utf8)
        let errorHeaders: [String: String] = [
            "Content-Type": "text/html; charset=utf-8",
            "Cache-Control": "no-store",
            "Content-Length": String(errorBody.count)
        ]
        server.addFile(primaryPath, errorBody, headers: errorHeaders, status: errorStatus)

        let headersBefore = server.requestHeaders.count
        let primaryHitsBefore = server.requestCount(for: primaryPath)

        let d2 = SegmentHttpDownloader()
        defer { d2.dispose() }
        let result = try await d2.download(opts, ct: CancellationToken())
        XCTAssertEqual(result.state, .completed, file: file, line: line)
        XCTAssertEqual(result.completedLength, Int64(total), file: file, line: line)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: dl + "/out.bin")), data,
                       "续传完成后文件必须与原文件逐字节一致", file: file, line: line)

        // 断点必须保留，不得从偏移 0 重新拉取整份文件
        let resumeRequests = Array(server.requestHeaders.dropFirst(headersBefore))
        var sawContinuationRange = false
        for h in resumeRequests {
            guard let range = h["range"], range.lowercased().hasPrefix("bytes=") else { continue }
            let bounds = range.dropFirst(6).split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
            let from = bounds.first.map(String.init) ?? ""
            let to = bounds.count > 1 ? String(bounds[1]) : ""
            if from == "0" && to != "0" {
                XCTFail("续传不应从偏移 0 重新下载整份文件（Range: \(range)）", file: file, line: line)
            }
            if let start = Int64(from), start > 0 { sawContinuationRange = true }
        }
        XCTAssertTrue(sawContinuationRange, "续传应从断点偏移继续请求", file: file, line: line)
        XCTAssertEqual(server.requestCount(for: primaryPath), primaryHitsBefore,
                       "续传探测与分段应沿用状态保存的镜像地址，不应再请求已失效的主地址",
                       file: file, line: line)
    }

    func testResumeProbesSavedMirrorWhenPrimaryReturns404ErrorPageWithContentLength() async throws {
        try await assertResumeKeepsMirrorCheckpoint(errorStatus: 404, key: "c17-404")
    }

    func testResumeProbesSavedMirrorWhenPrimaryReturns403ErrorPageWithContentLength() async throws {
        try await assertResumeKeepsMirrorCheckpoint(errorStatus: 403, key: "c17-403")
    }

    func testResumeProbesSavedMirrorWhenPrimaryReturns503ErrorPageWithContentLength() async throws {
        try await assertResumeKeepsMirrorCheckpoint(errorStatus: 503, key: "c17-503")
    }
}
