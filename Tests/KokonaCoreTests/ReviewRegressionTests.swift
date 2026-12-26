import XCTest
import Darwin
@testable import KokonaCore

/// 覆盖几类容易复发的坑：低限速被看门狗误判卡死、等响应头时不可取消、
/// 无校验器且无 Content-Length 的 chunked 200 污染断点。
final class ReviewRegressionTests: XCTestCase {
    private func tempDir(_ tag: String) -> String {
        let dir = NSTemporaryDirectory() + "kokona_review_\(tag)_" + UUID().uuidString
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

    /// 单块限速睡眠超过 stallTimeout 时，看门狗必须把主动节流视为有进展，不能判为卡死。
    func testLowSpeedDownloadIsNotKilledByWatchdog() async throws {
        let workDir = tempDir("slow")
        defer { try? FileManager.default.removeItem(atPath: workDir) }
        let dl = workDir + "/dl"
        let parts = workDir + "/parts"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: parts, withIntermediateDirectories: true)

        let data = payload(8, seed: 1)
        let server = try TestFileServer()
        defer { server.dispose() }
        server.addFile("slow.bin", data, headers: ["Cache-Control": "no-store"],
                       chunkBytes: 8, chunkDelayMs: 0)

        var opts = SegmentDownloadOptions(url: server.url("slow.bin"), directory: dl)
        opts.fileName = "slow.bin"
        opts.partsDirectory = parts
        opts.partKey = "review-slow"
        opts.maxConnections = 1
        opts.maxRetries = 3
        opts.stallTimeout = 0.4
        opts.speedLimit = 8 // 8 字节 / 8 B/s = 1s 限速睡眠 > stallTimeout

        let d = SegmentHttpDownloader()
        defer { d.dispose() }
        let start = Date()
        let result = try await d.download(opts, ct: CancellationToken())
        let elapsed = Date().timeIntervalSince(start)

        XCTAssertEqual(result.state, .completed, "低限速下载不应被看门狗判死")
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: dl + "/slow.bin")), data)
        XCTAssertGreaterThanOrEqual(elapsed, 0.7, "限速应真实生效（约 1s）")
        XCTAssertLessThan(elapsed, 6, "限速后应在合理时间内完成，实际 \(elapsed)s")
    }

    func testOpenStreamHonorsCancellationBeforeResponseHeaders() async throws {
        let server = try TestFileServer()
        defer { server.dispose() }
        server.addFile("slow-headers.bin", Data(repeating: 0x11, count: 1024),
                       headers: ["Cache-Control": "no-store"], headerDelayMs: 5000)

        var req = URLRequest(url: URL(string: server.url("slow-headers.bin"))!)
        req.httpMethod = "GET"
        req.cachePolicy = .reloadIgnoringLocalCacheData
        let ct = CancellationToken()
        let start = Date()
        Task {
            try? await Task.sleep(nanoseconds: 120_000_000)
            ct.cancel()
        }
        do {
            _ = try await openStream(req, timeoutSeconds: 10, ct: ct)
            XCTFail("取消后 openStream 不应成功返回")
        } catch KokonaError.cancelled {
        } catch {
            XCTFail("应抛出 KokonaError.cancelled，实际: \(error)")
        }
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertLessThan(elapsed, 2.0, "取消应在响应头到达前立即生效，实际耗时 \(elapsed)s")
    }

    /// 统计本进程打开的 .kdpart 文件 fd 数，检查句柄泄漏。
    private func openFDCount(suffix: String) -> Int {
        var count = 0
        for fd in 0..<2048 {
            var buf = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
            if fcntl(Int32(fd), F_GETPATH, &buf) == 0 {
                let length = buf.firstIndex(of: 0) ?? buf.count
                let path = String(decoding: buf[..<length].map { UInt8(bitPattern: $0) }, as: UTF8.self)
                if path.hasSuffix(suffix) { count += 1 }
            }
        }
        return count
    }

    /// 添加后立刻销毁：start 登记 runner 与 downloader 要在同一临界区，dispose 不能在 runner 启动前关 fd。
    func testImmediateDisposeAfterAddLeavesNoOpenPartFDs() async throws {
        let workDir = tempDir("dispose")
        defer { try? FileManager.default.removeItem(atPath: workDir) }
        let dl = workDir + "/dl"
        let parts = workDir + "/parts"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: parts, withIntermediateDirectories: true)

        let server = try TestFileServer()
        defer { server.dispose() }
        server.addFile("race.bin", payload(1024 * 1024, seed: 9),
                       headers: ["Cache-Control": "no-store"], chunkBytes: 16 * 1024, chunkDelayMs: 10)

        for i in 0..<15 {
            let manager = SegmentTaskManager(defaultDir: dl, defaultConnections: 1, maxConcurrent: 1, partsDir: parts)
            _ = manager.add("seg-review-race-\(i)", taskNumber: Int64(i + 1),
                            req: NewTaskRequest(urls: [server.url("race.bin")], directory: dl,
                                                connections: 1, speedLimit: 0))
            await manager.dispose()
            try? await Task.sleep(nanoseconds: 30_000_000)
            XCTAssertEqual(openFDCount(suffix: ".kdpart"), 0, "第 \(i) 轮立即销毁后不应残留打开的 .kdpart fd")
        }
    }

    /// 无校验器时服务器对 Range 返回 chunked 200：不能把错误页按旧前缀拼进断点，必须重下。
    func testResumeChunked200WithoutValidatorsDoesNotMixOldPrefix() async throws {
        let workDir = tempDir("fallback")
        defer { try? FileManager.default.removeItem(atPath: workDir) }
        let dl = workDir + "/dl"
        let parts = workDir + "/parts"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: parts, withIntermediateDirectories: true)

        let total = 512 * 1024
        let oldPrefix = payload(total, seed: 11)
        let errorBody = payload(total, seed: 22)
        let server = try TestFileServer()
        defer { server.dispose() }
        // 服务器忽略 Range、无 Content-Length、无校验器。
        server.addFile("login.bin", errorBody, headers: ["Cache-Control": "no-store"],
                       chunkBytes: 16 * 1024, ignoreRange: true, chunked: true)

        let key = "review-fallback"
        let part = parts + "/\(key).kdpart"
        let statePath = part + ".state.json"
        let prefixLen = 128 * 1024
        try Data(oldPrefix.prefix(prefixLen)).write(to: URL(fileURLWithPath: part))
        var st = SegmentStateFile()
        st.url = server.url("login.bin")
        st.filePath = dl + "/out.bin"
        st.totalLength = Int64(total)
        st.rangesSupported = true
        st.segments = [ChunkTable.Segment(id: 0, start: 0, end: Int64(total), written: Int64(prefixLen), nextId: -1)]
        try JSONEncoder().encode(st).write(to: URL(fileURLWithPath: statePath))

        var opts = SegmentDownloadOptions(url: server.url("login.bin"), directory: dl)
        opts.fileName = "out.bin"
        opts.partsDirectory = parts
        opts.partKey = key
        opts.maxConnections = 1
        opts.maxRetries = 3
        opts.stallTimeout = 10

        let d = SegmentHttpDownloader()
        defer { d.dispose() }
        let result = try await d.download(opts, ct: CancellationToken())

        XCTAssertEqual(result.state, .completed)
        let written = try Data(contentsOf: URL(fileURLWithPath: dl + "/out.bin"))
        XCTAssertEqual(written, errorBody, "缺失版本校验器与 Content-Length 时不得把错误页拼到旧前缀之后")
        XCTAssertNotEqual(written, oldPrefix.prefix(prefixLen) + errorBody.dropFirst(prefixLen))
    }
}
