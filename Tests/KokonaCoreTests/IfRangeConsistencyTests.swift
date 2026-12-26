import XCTest
@testable import KokonaCore

/// Range 请求必须带 If-Range（强 ETag 优先，弱 ETag 回退 Last-Modified），远端版本变化时不能按旧偏移拼接。
final class IfRangeConsistencyTests: XCTestCase {
    private func tempDir() -> String {
        let dir = NSTemporaryDirectory() + "kokona_c23_" + UUID().uuidString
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

    private func makeOptions(server: TestFileServer, path: String, workDir: String, key: String) throws -> SegmentDownloadOptions {
        let dl = workDir + "/dl"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        var opts = SegmentDownloadOptions(url: server.url(path), directory: dl)
        opts.fileName = "out.bin"
        opts.partsDirectory = workDir + "/parts"
        opts.partKey = key
        opts.maxConnections = 1
        opts.minSplitSize = 128 * 1024
        opts.maxRetries = 2
        opts.stallTimeout = 5
        return opts
    }

    private func assertEveryRangeRequestCarriesIfRange(_ server: TestFileServer, expected: String,
                                                       file: StaticString = #filePath, line: UInt = #line) {
        let rangeRequests = server.requestHeaders.filter { $0["range"] != nil }
        XCTAssertFalse(rangeRequests.isEmpty, "应至少发出一次 Range 请求", file: file, line: line)
        for h in rangeRequests {
            XCTAssertEqual(h["if-range"], expected,
                           "Range 请求必须携带 If-Range: \(expected)，实际请求头=\(h)", file: file, line: line)
        }
    }

    /// 强 ETag：Range 请求都带 If-Range，不带 Range 的探测不带。
    func testRangeRequestsCarryStrongETagAsIfRange() async throws {
        let workDir = tempDir()
        defer { try? FileManager.default.removeItem(atPath: workDir) }
        let data = payload(512 * 1024, seed: 1)
        let server = try TestFileServer()
        defer { server.dispose() }
        let path = "strong-\(UUID().uuidString).bin"
        let etag = "\"c23-strong-v1\""
        server.addFile(path, data, headers: ["ETag": etag, "Cache-Control": "no-store"])

        let opts = try makeOptions(server: server, path: path, workDir: workDir, key: "c23-strong")
        let d = SegmentHttpDownloader()
        defer { d.dispose() }
        let result = try await d.download(opts, ct: CancellationToken())
        XCTAssertEqual(result.state, .completed)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: opts.directory + "/out.bin")), data)

        assertEveryRangeRequestCarriesIfRange(server, expected: etag)
        let nonRange = server.requestHeaders.filter { $0["range"] == nil }
        XCTAssertFalse(nonRange.isEmpty, "应有初始裸 GET 探测请求")
        for h in nonRange {
            XCTAssertNil(h["if-range"], "不带 Range 的探测请求不应携带 If-Range，实际=\(h)")
        }
    }

    /// 弱 ETag 不能用于 If-Range，应回退到 Last-Modified。
    func testWeakETagFallsBackToLastModifiedForIfRange() async throws {
        let workDir = tempDir()
        defer { try? FileManager.default.removeItem(atPath: workDir) }
        let data = payload(512 * 1024, seed: 2)
        let server = try TestFileServer()
        defer { server.dispose() }
        let path = "weak-lm-\(UUID().uuidString).bin"
        let lastModified = "Wed, 01 Jan 2025 00:00:00 GMT"
        server.addFile(path, data, headers: [
            "ETag": "W/\"c23-weak-v1\"",
            "Last-Modified": lastModified,
            "Cache-Control": "no-store"
        ])

        let opts = try makeOptions(server: server, path: path, workDir: workDir, key: "c23-weak-lm")
        let d = SegmentHttpDownloader()
        defer { d.dispose() }
        let result = try await d.download(opts, ct: CancellationToken())
        XCTAssertEqual(result.state, .completed)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: opts.directory + "/out.bin")), data)

        assertEveryRangeRequestCarriesIfRange(server, expected: lastModified)
    }

    /// 只有弱 ETag 没有 Last-Modified 时，If-Range 应省略。
    func testWeakETagWithoutLastModifiedIsNotSentAsIfRange() async throws {
        let workDir = tempDir()
        defer { try? FileManager.default.removeItem(atPath: workDir) }
        let data = payload(512 * 1024, seed: 3)
        let server = try TestFileServer()
        defer { server.dispose() }
        let path = "weak-only-\(UUID().uuidString).bin"
        server.addFile(path, data, headers: ["ETag": "W/\"c23-weak-only\"", "Cache-Control": "no-store"])

        let opts = try makeOptions(server: server, path: path, workDir: workDir, key: "c23-weak-only")
        let d = SegmentHttpDownloader()
        defer { d.dispose() }
        let result = try await d.download(opts, ct: CancellationToken())
        XCTAssertEqual(result.state, .completed)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: opts.directory + "/out.bin")), data)

        let rangeRequests = server.requestHeaders.filter { $0["range"] != nil }
        XCTAssertFalse(rangeRequests.isEmpty)
        for h in rangeRequests {
            XCTAssertNil(h["if-range"], "弱 ETag 不能用于 If-Range，实际请求头=\(h)")
        }
    }

    /// 续传期间远端被替换：必须检测到变化并重下完整 v2，不能与旧断点拼接。
    func testResumeDetectsReplacementViaIfRangeAndDownloadsSingleNewVersion() async throws {
        let workDir = tempDir()
        defer { try? FileManager.default.removeItem(atPath: workDir) }
        let total = 512 * 1024
        let oldContent = payload(total, seed: 11)
        let newContent = payload(total, seed: 12)
        let server = try TestFileServer()
        defer { server.dispose() }
        let path = "replace-\(UUID().uuidString).bin"
        let headersV1 = ["ETag": "\"c23-v1\"", "Cache-Control": "no-store"]
        let headersV2 = ["ETag": "\"c23-v2\"", "Cache-Control": "no-store"]
        server.addFile(path, oldContent, headers: headersV1, chunkBytes: 16 * 1024, chunkDelayMs: 20)

        var opts = try makeOptions(server: server, path: path, workDir: workDir, key: "c23-resume-replace")
        opts.maxConnections = 1

        let d1 = SegmentHttpDownloader()
        let ct1 = CancellationToken()
        let cancelled = AtomicBox(false)
        do {
            _ = try await d1.download(opts, progress: { p in
                if p.completedLength >= 64 * 1024 && !cancelled.get() {
                    cancelled.set(true)
                    ct1.cancel()
                }
            }, ct: ct1)
        } catch KokonaError.cancelled {
        }
        d1.dispose()

        let part = workDir + "/parts/c23-resume-replace.kdpart"
        let saved = try XCTUnwrap(SegmentHttpDownloader.tryLoadState(part + ".state.json"), "取消后应保留断点状态")
        XCTAssertEqual(saved.etag, "\"c23-v1\"")
        let partialBytes = saved.segments.reduce(Int64(0)) { $0 + $1.written }
        XCTAssertGreaterThan(partialBytes, 0, "断点应有部分进度")
        XCTAssertLessThan(partialBytes, Int64(total), "断点不应已下载完成")

        // 第二轮：推测仍返回 v1，实际 Range 请求时远端已是 v2。
        let probeRequestNumber = server.requestCount(for: path) + 1
        server.replaceFileFromRequest(path, requestNumber: probeRequestNumber + 1,
                                      content: newContent, headers: headersV2, honorIfRange: true)
        let headersBefore = server.requestHeaders.count

        let d2 = SegmentHttpDownloader()
        defer { d2.dispose() }
        do {
            let result = try await d2.download(opts, ct: CancellationToken())
            XCTAssertEqual(result.state, .completed)
            let written = try Data(contentsOf: URL(fileURLWithPath: opts.directory + "/out.bin"))
            XCTAssertEqual(written, newContent, "远端替换后最终文件必须是完整的新版本，不能与旧断点拼接")
        } catch {
            XCTFail("续传期间远端被替换后应检测到变化并从头下载新版本，实际抛出: \(error)")
        }

        let resumeRequests = Array(server.requestHeaders.dropFirst(headersBefore))
        let resumeRange = resumeRequests.filter { $0["range"] != nil }
        XCTAssertFalse(resumeRange.isEmpty, "续传应发出 Range 请求")
        XCTAssertEqual(resumeRange.first?["if-range"], "\"c23-v1\"",
                       "续传的 Range 请求应携带断点固定版本的 If-Range，实际=\(String(describing: resumeRange.first))")
    }

    /// 首次多连接下载期间远端被替换：必须整体重下 v2，不能按旧偏移写入。
    func testFreshMultiConnectionReplacementRestartsWithSingleVersion() async throws {
        let workDir = tempDir()
        defer { try? FileManager.default.removeItem(atPath: workDir) }
        let total = 1024 * 1024
        let oldContent = payload(total, seed: 21)
        let newContent = payload(total, seed: 22)
        let server = try TestFileServer()
        defer { server.dispose() }
        let path = "fresh-replace-\(UUID().uuidString).bin"
        let headersV1 = ["ETag": "\"c23-fresh-v1\"", "Cache-Control": "no-store"]
        let headersV2 = ["ETag": "\"c23-fresh-v2\"", "Cache-Control": "no-store"]
        server.addFile(path, oldContent, headers: headersV1, chunkBytes: 16 * 1024, chunkDelayMs: 5)
        // 前两次请求（探测 + Range 校验）仍是 v1，从请求 3 起切换为 v2。
        server.replaceFileFromRequest(path, requestNumber: 3,
                                      content: newContent, headers: headersV2, honorIfRange: true)

        var opts = try makeOptions(server: server, path: path, workDir: workDir, key: "c23-fresh-replace")
        opts.maxConnections = 4
        opts.minSplitSize = 128 * 1024

        let d = SegmentHttpDownloader()
        defer { d.dispose() }
        do {
            let result = try await d.download(opts, ct: CancellationToken())
            XCTAssertEqual(result.state, .completed)
            let written = try Data(contentsOf: URL(fileURLWithPath: opts.directory + "/out.bin"))
            XCTAssertEqual(written, newContent, "多连接下载期间远端替换后最终文件必须是完整的新版本，不能新旧混合")
        } catch {
            XCTFail("多连接下载期间远端被替换后应检测到变化并重新下载新版本，实际抛出: \(error)")
        }

        let rangeRequests = server.requestHeaders.filter { $0["range"] != nil }
        XCTAssertFalse(rangeRequests.isEmpty)
        for h in rangeRequests {
            XCTAssertNotNil(h["if-range"], "带固定版本时每个 Range 请求都必须携带 If-Range，实际=\(h)")
        }
        XCTAssertTrue(rangeRequests.contains { $0["if-range"] == "\"c23-fresh-v1\"" },
                      "首次正文 Range 请求应携带固定版本 v1 的 If-Range")
    }

    /// 服务器忽略 Range 但版本未变时，续传靠 200 整包兜底仍能完成。
    func testResumeWithServerIgnoringRangeAndSameVersionStillCompletes() async throws {
        let workDir = tempDir()
        defer { try? FileManager.default.removeItem(atPath: workDir) }
        let total = 512 * 1024
        let data = payload(total, seed: 31)
        let server = try TestFileServer()
        defer { server.dispose() }
        let path = "ignore-range-\(UUID().uuidString).bin"
        server.addFile(path, data, headers: ["ETag": "\"c23-ignore-v1\"", "Cache-Control": "no-store"],
                       chunkBytes: 16 * 1024, chunkDelayMs: 20, ignoreRange: true)

        var opts = try makeOptions(server: server, path: path, workDir: workDir, key: "c23-ignore-range")
        opts.maxConnections = 1

        let d1 = SegmentHttpDownloader()
        let ct1 = CancellationToken()
        let cancelled = AtomicBox(false)
        do {
            _ = try await d1.download(opts, progress: { p in
                if p.completedLength >= 64 * 1024 && !cancelled.get() {
                    cancelled.set(true)
                    ct1.cancel()
                }
            }, ct: ct1)
        } catch KokonaError.cancelled {
        }
        d1.dispose()

        let part = workDir + "/parts/c23-ignore-range.kdpart"
        let saved = try XCTUnwrap(SegmentHttpDownloader.tryLoadState(part + ".state.json"), "应保留断点状态")
        XCTAssertEqual(saved.etag, "\"c23-ignore-v1\"")
        XCTAssertLessThan(saved.segments.reduce(Int64(0)) { $0 + $1.written }, Int64(total))

        let d2 = SegmentHttpDownloader()
        defer { d2.dispose() }
        let result = try await d2.download(opts, ct: CancellationToken())
        XCTAssertEqual(result.state, .completed)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: opts.directory + "/out.bin")), data,
                       "服务器忽略 Range 但版本未变时，200 整包兜底仍应产出正确文件")
    }
}
