import XCTest
@testable import KokonaCore

/// 卡死与"永不失败"场景验收：该失败的必须失败，该退避重试的不能直接判死。
final class RobustnessTests: XCTestCase {
    private func tempDir() -> String {
        let dir = NSTemporaryDirectory() + "kokona_m2_" + UUID().uuidString
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir
    }

    private func payload(_ size: Int) -> Data {
        var buf = [UInt8](repeating: 0, count: size)
        var state = UInt64(20261102)
        for i in 0..<size {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            buf[i] = UInt8((state >> 33) & 0xFF)
        }
        return Data(buf)
    }

    private func partsIn(_ dir: String) -> [String] {
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []
        return entries.filter { $0.hasSuffix(".kdpart") }
    }

    func testStalledServerFailsInsteadOfHangingForever() async throws {
        let workDir = tempDir()
        let dl = workDir + "/dl"
        let parts = workDir + "/parts"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workDir) }

        let server = try TestFileServer()
        defer { server.dispose() }
        server.addFile("stall.bin", payload(1024 * 1024), chunkBytes: 32 * 1024, chunkDelayMs: 0, stallAfterBytes: 64 * 1024)

        var opts = SegmentDownloadOptions(url: server.url("stall.bin"), directory: dl)
        opts.partsDirectory = parts
        opts.partKey = "stall-1"
        opts.maxConnections = 4
        opts.stallTimeout = 1

        let d = SegmentHttpDownloader()
        defer { d.dispose() }
        let start = Date()
        do {
            _ = try await d.download(opts, ct: CancellationToken())
            XCTFail("应抛错")
        } catch let e as KokonaError {
            if case .stalled(let msg) = e {
                XCTAssertTrue(msg.contains("没有收到任何数据"), "msg=\(msg)")
            } else {
                XCTFail("错误类型不对: \(e)")
            }
        }
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertLessThan(elapsed, 10, "看门狗没有生效，等了 \(elapsed)s")
        XCTAssertFalse(partsIn(parts).isEmpty, "失败但断点要留着")
        XCTAssertFalse(FileManager.default.fileExists(atPath: dl + "/stall.bin"), "未完成的下载不该产出正式文件")
    }

    func testRangeRequestsAlwaysRejectedFailsInsteadOfRetryingForever() async throws {
        let workDir = tempDir()
        let dl = workDir + "/dl"
        let parts = workDir + "/parts"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workDir) }

        let server = try TestFileServer()
        defer { server.dispose() }
        server.addFile("expired.bin", payload(4 * 1024 * 1024), chunkBytes: 32 * 1024, chunkDelayMs: 5, failRangeStatus: 403)

        var opts = SegmentDownloadOptions(url: server.url("expired.bin"), directory: dl)
        opts.partsDirectory = parts
        opts.partKey = "expired-1"
        opts.maxConnections = 4
        opts.maxRetries = 3
        opts.stallTimeout = 30

        let d = SegmentHttpDownloader()
        defer { d.dispose() }
        let start = Date()
        do {
            _ = try await d.download(opts, ct: CancellationToken())
            XCTFail("应抛错")
        } catch let e as KokonaError {
            if case .io(let msg) = e {
                XCTAssertTrue(msg.contains("连续"), "msg=\(msg)")
                XCTAssertTrue(msg.contains("连接失败"), "msg=\(msg)")
            } else {
                XCTFail("错误类型不对: \(e)")
            }
        }
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertLessThan(elapsed, 10, "一直在重试，没有停下：\(elapsed)s")
        XCTAssertGreaterThan(server.rangeRequestCount, 0, "应该真的发过 Range 请求")
        XCTAssertFalse(partsIn(parts).isEmpty)
    }

    func testTransient503OnProbeIsRetriedInsteadOfFailingImmediately() async throws {
        let workDir = tempDir()
        let dl = workDir + "/dl"
        let parts = workDir + "/parts"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workDir) }

        let payloadData = payload(256 * 1024)
        let server = try TestFileServer()
        defer { server.dispose() }
        server.addFile("flaky.bin", payloadData)
        server.failFirstRequests("flaky.bin", count: 3, status: 503)

        var opts = SegmentDownloadOptions(url: server.url("flaky.bin"), directory: dl)
        opts.partsDirectory = parts
        opts.partKey = "flaky-1"
        opts.maxConnections = 4

        let d = SegmentHttpDownloader()
        defer { d.dispose() }
        let result = try await d.download(opts, ct: CancellationToken())
        XCTAssertEqual(result.state, .completed)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: result.filePath!)), payloadData)
        XCTAssertGreaterThanOrEqual(server.requestCount(for: "flaky.bin"), 3,
                                    "应该重试过 503，实际只发了 \(server.requestCount(for: "flaky.bin")) 次请求")
    }

    func testPermanent404IsNotRetried() async throws {
        let workDir = tempDir()
        let dl = workDir + "/dl"
        let parts = workDir + "/parts"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workDir) }

        let server = try TestFileServer()
        defer { server.dispose() }
        var opts = SegmentDownloadOptions(url: server.url("missing.bin"), directory: dl)
        opts.partsDirectory = parts
        opts.partKey = "404-1"

        let d = SegmentHttpDownloader()
        defer { d.dispose() }
        do {
            _ = try await d.download(opts, ct: CancellationToken())
            XCTFail("应抛错")
        } catch { /* 预期 */ }
        XCTAssertEqual(server.requestCount(for: "missing.bin"), 1, "404 是永久错误：重试只会白等")
    }

    func testServerAdvertisesRangeButIgnoresItFallsBackToSingleConnection() async throws {
        let workDir = tempDir()
        let dl = workDir + "/dl"
        let parts = workDir + "/parts"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workDir) }

        let payloadData = payload(4 * 1024 * 1024)
        let server = try TestFileServer()
        defer { server.dispose() }
        server.addFile("lying.bin", payloadData, chunkBytes: 32 * 1024, chunkDelayMs: 1, ignoreRange: true)

        var opts = SegmentDownloadOptions(url: server.url("lying.bin"), directory: dl)
        opts.partsDirectory = parts
        opts.partKey = "lying-1"
        opts.maxConnections = 8

        let d = SegmentHttpDownloader()
        defer { d.dispose() }
        let result = try await d.download(opts, ct: CancellationToken())
        XCTAssertEqual(result.state, .completed)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: result.filePath!)), payloadData)
        XCTAssertEqual(server.rangeRequestCount, 1, "Range 只出现在那一次能力校验里")
        XCTAssertLessThanOrEqual(server.maxConcurrent, 2, "实际开了 \(server.maxConcurrent) 条并发连接")
    }

    func testServerWithoutContentLengthDownloadsSequentially() async throws {
        let workDir = tempDir()
        let dl = workDir + "/dl"
        let parts = workDir + "/parts"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workDir) }

        let payloadData = payload(512 * 1024)
        let server = try TestFileServer()
        defer { server.dispose() }
        server.addFile("dynamic.bin", payloadData, chunked: true)

        var opts = SegmentDownloadOptions(url: server.url("dynamic.bin"), directory: dl)
        opts.partsDirectory = parts
        opts.partKey = "nolength-1"
        opts.maxConnections = 8

        let d = SegmentHttpDownloader()
        defer { d.dispose() }
        let result = try await d.download(opts, ct: CancellationToken())
        XCTAssertEqual(result.state, .completed)
        XCTAssertEqual(result.totalLength, Int64(payloadData.count), "完成后必须回填总长")
        XCTAssertEqual(result.completedLength, Int64(payloadData.count))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: result.filePath!)), payloadData)
        XCTAssertLessThanOrEqual(result.connections, 1, "顺序写只有 1 条连接")
    }

    func testLowDiskSpaceFailsFastWithActionableMessage() {
        // 注入探针模拟"只剩 100MB，但要下 4GB"
        let ex = SegmentHttpDownloader.ensureFreeSpace(dir: "/tmp", needed: 4 * 1024 * 1024 * 1024, probe: { _ in 100 * 1024 * 1024 })
        XCTAssertNotNil(ex)
        XCTAssertTrue(ex!.contains("磁盘空间不足"), "msg=\(ex!)")
        XCTAssertTrue(ex!.contains("GB"), "msg=\(ex!)")
        XCTAssertNil(SegmentHttpDownloader.ensureFreeSpace(dir: "/tmp", needed: 1024, probe: { _ in 10 * 1024 * 1024 }))
        // 取不到容量（网络盘/配额/权限）时不阻断下载
        XCTAssertNil(SegmentHttpDownloader.ensureFreeSpace(dir: "/tmp", needed: Int64.max / 2, probe: { _ in nil }))
    }

    func testResolvePartsDirectoryRelocatesOnlyAcrossVolumes() {
        let same = SegmentHttpDownloader.resolvePartsDirectory("/tmp/parts", "/tmp/dl")
        XCTAssertEqual(same, "/tmp/parts")
        XCTAssertEqual(SegmentHttpDownloader.resolvePartsDirectory(nil, "/tmp/dl"), "/tmp/dl")
    }

    func testLongPathStillSaves() async throws {
        let workDir = tempDir()
        let deep = workDir + "/" + String(repeating: "a", count: 120) + "/" + String(repeating: "b", count: 120)
        try FileManager.default.createDirectory(atPath: deep, withIntermediateDirectories: true)
        let parts = workDir + "/parts"
        defer { try? FileManager.default.removeItem(atPath: workDir) }

        let payloadData = payload(64 * 1024)
        let server = try TestFileServer()
        defer { server.dispose() }
        server.addFile("deep.bin", payloadData)

        var opts = SegmentDownloadOptions(url: server.url("deep.bin"), directory: deep)
        opts.partsDirectory = parts
        opts.partKey = "longpath-1"

        let d = SegmentHttpDownloader()
        defer { d.dispose() }
        let result = try await d.download(opts, ct: CancellationToken())
        XCTAssertGreaterThan(result.filePath!.count, 260, "路径不够长，测不到目标场景：\(result.filePath!.count)")
        XCTAssertTrue(FileManager.default.fileExists(atPath: result.filePath!))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: result.filePath!)), payloadData)
    }

    /// 首次探测连接中途断流：不应直接判失败，同一地址退避重试后完成。
    func testProbeConnectionDropRetriesInsteadOfFailing() async throws {
        let workDir = tempDir()
        let dl = workDir + "/dl"
        let parts = workDir + "/parts"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workDir) }

        let server = try TestFileServer()
        defer { server.dispose() }
        let data = payload(256 * 1024)
        server.addFile("drop-probe.bin", data, chunkBytes: 32 * 1024, chunkDelayMs: 1)
        server.dropFirstRequestBeforeResponse("drop-probe.bin")

        var opts = SegmentDownloadOptions(url: server.url("drop-probe.bin"), directory: dl)
        opts.partsDirectory = parts
        opts.partKey = "drop-probe-1"
        opts.maxConnections = 2
        opts.stallTimeout = 15

        let d = SegmentHttpDownloader()
        defer { d.dispose() }
        let result = try await d.download(opts, ct: CancellationToken())
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: result.filePath!)), data)
        XCTAssertGreaterThanOrEqual(server.requestCount(for: "drop-probe.bin"), 2, "首包断流后应重试")
    }

    /// 首条正文连接中途断流：释放段落，从已写偏移发新 Range 续传，最终字节一致。
    func testMidStreamDropResumesFromWrittenOffset() async throws {
        let workDir = tempDir()
        let dl = workDir + "/dl"
        let parts = workDir + "/parts"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workDir) }

        let server = try TestFileServer()
        defer { server.dispose() }
        let data = payload(384 * 1024)
        server.addFile("drop-once.bin", data, chunkBytes: 16 * 1024, chunkDelayMs: 2)
        server.dropFirstBodyAfterBytes("drop-once.bin", bytes: 32 * 1024)

        var opts = SegmentDownloadOptions(url: server.url("drop-once.bin"), directory: dl)
        opts.partsDirectory = parts
        opts.partKey = "drop-once-1"
        opts.maxConnections = 1
        opts.stallTimeout = 15

        let d = SegmentHttpDownloader()
        defer { d.dispose() }
        let result = try await d.download(opts, ct: CancellationToken())
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: result.filePath!)), data)

        let ranges = server.requestHeaders.compactMap { $0["range"] }
        XCTAssertGreaterThanOrEqual(ranges.count, 2, "断流后应从已写偏移发新的 Range 请求")
        let resumedFromNonZero = ranges.contains { r in
            guard r.hasPrefix("bytes=") else { return false }
            let startStr = r.dropFirst("bytes=".count).split(separator: "-").first ?? ""
            return (Int(startStr) ?? 0) > 0
        }
        XCTAssertTrue(resumedFromNonZero, "应出现起点 > 0 的续传 Range，实际：\(ranges)")
    }
}
