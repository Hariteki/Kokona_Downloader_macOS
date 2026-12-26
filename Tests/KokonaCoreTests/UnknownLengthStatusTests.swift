import XCTest
@testable import KokonaCore

/// 未知长度模式下第二次 GET 必须校验状态码 200 并复核响应头版本；错误页不得写入断点，也不能报完成。
final class UnknownLengthStatusTests: XCTestCase {
    private func tempDir() -> String {
        let dir = NSTemporaryDirectory() + "kokona_c16_" + UUID().uuidString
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

    private func makeOptions(server: TestFileServer, path: String, workDir: String,
                             key: String) throws -> SegmentDownloadOptions {
        let dl = workDir + "/dl"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        var opts = SegmentDownloadOptions(url: server.url(path), directory: dl)
        opts.fileName = "out.bin"
        opts.partsDirectory = workDir + "/parts"
        opts.partKey = key
        opts.maxConnections = 4
        opts.maxRetries = 2
        opts.stallTimeout = 3
        return opts
    }

    /// 首次 GET 为 chunked 200，第二次 GET 返回指定状态码的错误页：必须抛 KokonaError.http，错误页不得进 .kdpart。
    private func assertErrorPageRejected(status: Int, html: String, key: String,
                                         file: StaticString = #filePath, line: UInt = #line) async throws {
        let workDir = tempDir()
        defer { try? FileManager.default.removeItem(atPath: workDir) }
        let server = try TestFileServer()
        defer { server.dispose() }
        // 唯一路径 + no-store：避免旧 URLSession 缓存干扰
        let path = "dynamic-\(UUID().uuidString).bin"
        let data = payload(64 * 1024)
        server.addFile(path, data, headers: ["Cache-Control": "no-store"], chunked: true)
        let errorBody = Data(html.utf8)
        server.failRequestsFrom(path, from: 2, status: status,
                                headers: ["Content-Type": "text/html; charset=utf-8",
                                          "Cache-Control": "no-store"],
                                body: errorBody)

        let opts = try makeOptions(server: server, path: path, workDir: workDir, key: key)
        let states = AtomicBox<[SegmentTaskState]>([])
        let progress: @Sendable (SegmentProgress) -> Void = { p in
            var list = states.get()
            list.append(p.state)
            states.set(list)
        }
        let d = SegmentHttpDownloader()
        defer { d.dispose() }
        do {
            _ = try await d.download(opts, progress: progress, ct: CancellationToken())
            XCTFail("HTTP \(status) 错误页不应被当作下载完成", file: file, line: line)
        } catch KokonaError.http(let msg) {
            XCTAssertTrue(msg.contains("\(status)"),
                          "错误信息应包含状态码 \(status)，实际 msg=\(msg)", file: file, line: line)
        } catch {
            XCTFail("应抛出 KokonaError.http（HTTP \(status)），实际: \(error)", file: file, line: line)
        }
        XCTAssertGreaterThanOrEqual(server.requestCount(for: path), 2,
                                    "应发生探测请求与正文请求至少各一次", file: file, line: line)
        XCTAssertFalse(FileManager.default.fileExists(atPath: opts.directory + "/out.bin"),
                       "HTTP \(status) 错误页不应落盘为正式文件", file: file, line: line)
        let part = workDir + "/parts/\(key).kdpart"
        if let partData = try? Data(contentsOf: URL(fileURLWithPath: part)) {
            XCTAssertFalse(partData == errorBody,
                           "HTTP \(status) 错误页不应写入 .kdpart", file: file, line: line)
            XCTAssertTrue(partData.isEmpty,
                          "HTTP \(status) 错误页不应有任何字节写入 .kdpart，实际 \(partData.count) 字节",
                          file: file, line: line)
        }
        XCTAssertFalse(states.get().contains(.completed), "不应报告任务完成", file: file, line: line)
    }

    func testSecondGET404ErrorPageIsRejected() async throws {
        try await assertErrorPageRejected(status: 404,
                                          html: "<html><body>404 Not Found</body></html>",
                                          key: "c16-404")
    }

    func testSecondGET403ErrorPageIsRejected() async throws {
        try await assertErrorPageRejected(status: 403,
                                          html: "<html><body>403 Forbidden</body></html>",
                                          key: "c16-403")
    }

    func testSecondGET503ErrorPageIsRejected() async throws {
        try await assertErrorPageRejected(status: 503,
                                          html: "<html><body>503 Service Unavailable</body></html>",
                                          key: "c16-503")
    }

    /// 第二次 GET 虽是 200，但 ETag/Last-Modified 与固定版本不一致：不得写入断点或报告完成。
    private func assertChangedVersionRejected(name: String,
                                              probeHeaders: [String: String],
                                              secondHeaders: [String: String],
                                              file: StaticString = #filePath, line: UInt = #line) async throws {
        let workDir = tempDir()
        defer { try? FileManager.default.removeItem(atPath: workDir) }
        let server = try TestFileServer()
        defer { server.dispose() }
        // 唯一路径 + no-store：避免旧 URLSession 缓存干扰
        let path = "dynamic-\(UUID().uuidString).bin"
        let data = payload(64 * 1024)
        var probe = probeHeaders
        probe["Cache-Control"] = "no-store"
        server.addFile(path, data, headers: probe, chunked: true)
        let changedBody = Data("<html><body>changed</body></html>".utf8)
        var second = secondHeaders
        second["Cache-Control"] = "no-store"
        server.failRequestsFrom(path, from: 2, status: 200, headers: second, body: changedBody)

        let key = "c16-\(name)"
        let opts = try makeOptions(server: server, path: path, workDir: workDir, key: key)
        let states = AtomicBox<[SegmentTaskState]>([])
        let progress: @Sendable (SegmentProgress) -> Void = { p in
            var list = states.get()
            list.append(p.state)
            states.set(list)
        }
        let d = SegmentHttpDownloader()
        defer { d.dispose() }
        do {
            _ = try await d.download(opts, progress: progress, ct: CancellationToken())
            XCTFail("\(name) 与首次探测不一致的响应不应被当作下载完成", file: file, line: line)
        } catch KokonaError.http {
        } catch {
            XCTFail("应抛出 KokonaError.http，实际: \(error)", file: file, line: line)
        }
        XCTAssertGreaterThanOrEqual(server.requestCount(for: path), 2,
                                    "应发生探测请求与正文请求至少各一次", file: file, line: line)
        XCTAssertFalse(FileManager.default.fileExists(atPath: opts.directory + "/out.bin"),
                       "版本不一致的响应不应落盘为正式文件", file: file, line: line)
        let part = workDir + "/parts/\(key).kdpart"
        if let partData = try? Data(contentsOf: URL(fileURLWithPath: part)) {
            XCTAssertTrue(partData.isEmpty,
                          "版本不一致的正文不应写入 .kdpart，实际 \(partData.count) 字节",
                          file: file, line: line)
        }
        XCTAssertFalse(states.get().contains(.completed), "不应报告任务完成", file: file, line: line)
    }

    func testSecondGETWithChangedETagIsRejected() async throws {
        try await assertChangedVersionRejected(name: "etag",
                                               probeHeaders: ["ETag": "\"v1\""],
                                               secondHeaders: ["ETag": "\"v2\""])
    }

    func testSecondGETWithChangedLastModifiedIsRejected() async throws {
        try await assertChangedVersionRejected(name: "lastmod",
                                               probeHeaders: ["Last-Modified": "Wed, 01 Jan 2025 00:00:00 GMT"],
                                               secondHeaders: ["Last-Modified": "Thu, 02 Jan 2025 00:00:00 GMT"])
    }
}
