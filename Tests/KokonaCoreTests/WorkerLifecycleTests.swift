import XCTest
@testable import KokonaCore

/// 取消/失败时 `download` 必须在关 fd、存状态、返回之前等所有 worker 退出，不能留后台 worker。
final class WorkerLifecycleTests: XCTestCase {
    private func tempDir() -> String {
        let dir = NSTemporaryDirectory() + "kokona_c20_" + UUID().uuidString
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

    private func waitUntil(_ timeout: TimeInterval = 5, _ predicate: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return predicate()
    }

    private func isCancelledError(_ error: Error?) -> Bool {
        guard let error else { return false }
        if let k = error as? KokonaError, case .cancelled = k { return true }
        return error is CancellationError
    }

    /// HTTP 续传：首 worker 卡在等响应头（不感知 ct），`download` 返回前仍须等它退出（connections 归零）。
    func testHttpResumeCancelWaitsForFirstRangeWorkerBeforeReturning() async throws {
        let workDir = tempDir()
        let dl = workDir + "/dl"
        let parts = workDir + "/parts"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: parts, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workDir) }

        let total = 512 * 1024
        let content = payload(total)
        let server = try TestFileServer()
        defer { server.dispose() }
        server.addFile("resume.bin", content, headerDelayMs: 800)

        let url = server.url("resume.bin")
        let part = parts + "/c20-http-resume.kdpart"
        try Data(count: total).write(to: URL(fileURLWithPath: part))
        var st = SegmentStateFile()
        st.url = url
        st.filePath = dl + "/resume.bin"
        st.totalLength = Int64(total)
        st.rangesSupported = true
        st.segments = [ChunkTable.Segment(id: 0, start: 0, end: Int64(total), written: 0, nextId: -1)]
        try JSONEncoder().encode(st).write(to: URL(fileURLWithPath: part + ".state.json"))

        var opts = SegmentDownloadOptions(url: url, directory: dl)
        opts.fileName = "resume.bin"
        opts.partsDirectory = parts
        opts.partKey = "c20-http-resume"
        opts.maxConnections = 1
        opts.minSplitSize = 64 * 1024

        let d = SegmentHttpDownloader()
        defer { d.dispose() }
        let ct = CancellationToken()
        let connectionsAtReturn = AtomicBox<Int>(-1)
        let errorAtReturn = AtomicBox<Error?>(nil)
        let downloadTask = Task {
            do {
                _ = try await d.download(opts, ct: ct)
                connectionsAtReturn.set(d.connections)
            } catch {
                connectionsAtReturn.set(d.connections)
                errorAtReturn.set(error)
            }
        }

        // 请求 1 是续传前的 Range 0-0 探测；请求 2 是首个续传 worker 的 Range 请求（响应头延迟 800ms）
        let gotWorkerRequest = await waitUntil(5) { server.requestCount(for: "resume.bin") >= 2 }
        XCTAssertTrue(gotWorkerRequest, "续传 worker 未发出 Range 请求")
        try? await Task.sleep(nanoseconds: 80_000_000)
        ct.cancel()
        await downloadTask.value

        let observed = connectionsAtReturn.get()
        // 给残留 worker 自行退出的时间，避免影响后续测试
        _ = await waitUntil(3) { d.connections == 0 }

        XCTAssertTrue(isCancelledError(errorAtReturn.get()), "取消后应抛出 cancelled，实际: \(String(describing: errorAtReturn.get()))")
        XCTAssertEqual(observed, 0, "HTTP 续传取消：download 返回时首个 Range worker 仍在运行（connections=\(observed)），未等待其退出")
    }

    /// FTP 续传：`spawnFtp` 起的 worker 卡在 RETR 应答（不感知 ct），取消后 `download` 返回前须等它们退出。
    func testFtpResumeCancelWaitsForSpawnedWorkersBeforeReturning() async throws {
        let workDir = tempDir()
        let dl = workDir + "/dl"
        let parts = workDir + "/parts"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: parts, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workDir) }

        let total = 3 * 160 * 1024
        let content = payload(total)
        let server = try FtpTests.MiniFtpServer(payload: content, chunkBytes: 16 * 1024, chunkDelayMs: 20,
                                       delayedRetrOffsetMs: 1500)
        defer { server.dispose() }

        let url = server.url("resume-ftp.bin")
        let part = parts + "/c20-ftp-resume.kdpart"
        try Data(count: total).write(to: URL(fileURLWithPath: part))
        let segLen = Int64(total / 3)
        var st = SegmentStateFile()
        st.url = url
        st.filePath = dl + "/resume-ftp.bin"
        st.totalLength = Int64(total)
        st.rangesSupported = true
        st.segments = [
            ChunkTable.Segment(id: 0, start: 0, end: segLen, written: 0, nextId: 1),
            ChunkTable.Segment(id: 1, start: segLen, end: segLen * 2, written: 0, nextId: 2),
            ChunkTable.Segment(id: 2, start: segLen * 2, end: Int64(total), written: 0, nextId: -1)
        ]
        try JSONEncoder().encode(st).write(to: URL(fileURLWithPath: part + ".state.json"))

        var opts = SegmentDownloadOptions(url: url, directory: dl)
        opts.fileName = "resume-ftp.bin"
        opts.partsDirectory = parts
        opts.partKey = "c20-ftp-resume"
        opts.maxConnections = 3
        opts.minSplitSize = 64 * 1024

        let d = SegmentHttpDownloader()
        defer { d.dispose() }
        let ct = CancellationToken()
        let connectionsAtReturn = AtomicBox<Int>(-1)
        let errorAtReturn = AtomicBox<Error?>(nil)
        let downloadTask = Task {
            do {
                _ = try await d.download(opts, ct: ct)
                connectionsAtReturn.set(d.connections)
            } catch {
                connectionsAtReturn.set(d.connections)
                errorAtReturn.set(error)
            }
        }

        // 段 0 从偏移 0 开始（无 REST）；其余两段由 monitor 通过 spawnFtp 拉起，发 REST(>0) 后卡在 RETR 应答
        let gotSpawned = await waitUntil(5) { server.restOffsetsSnapshot.filter { $0 > 0 }.count >= 2 }
        XCTAssertTrue(gotSpawned, "monitor 未为其余分段拉起 FTP worker，REST 偏移=\(server.restOffsetsSnapshot)")
        try? await Task.sleep(nanoseconds: 80_000_000)
        ct.cancel()
        await downloadTask.value

        let observed = connectionsAtReturn.get()
        _ = await waitUntil(3) { d.connections == 0 }

        XCTAssertTrue(isCancelledError(errorAtReturn.get()), "取消后应抛出 cancelled，实际: \(String(describing: errorAtReturn.get()))")
        XCTAssertEqual(observed, 0, "FTP 续传取消：download 返回时被 spawn 的 FTP worker 仍在运行（connections=\(observed)），未等待其退出")
    }

    /// FTP 首次下载：`spawnFtp` 起的 worker 取消时同样要被等待退出。
    func testFtpFreshCancelWaitsForSpawnedWorkersBeforeReturning() async throws {
        let workDir = tempDir()
        let dl = workDir + "/dl"
        let parts = workDir + "/parts"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: parts, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workDir) }

        let total = 512 * 1024
        let content = payload(total)
        let server = try FtpTests.MiniFtpServer(payload: content, chunkBytes: 16 * 1024, chunkDelayMs: 25,
                                       delayedRetrOffsetMs: 1500)
        defer { server.dispose() }

        var opts = SegmentDownloadOptions(url: server.url("fresh-ftp.bin"), directory: dl)
        opts.fileName = "fresh-ftp.bin"
        opts.partsDirectory = parts
        opts.partKey = "c20-ftp-fresh"
        opts.maxConnections = 3
        opts.minSplitSize = 64 * 1024

        let d = SegmentHttpDownloader()
        defer { d.dispose() }
        let ct = CancellationToken()
        let connectionsAtReturn = AtomicBox<Int>(-1)
        let errorAtReturn = AtomicBox<Error?>(nil)
        let downloadTask = Task {
            do {
                _ = try await d.download(opts, ct: ct)
                connectionsAtReturn.set(d.connections)
            } catch {
                connectionsAtReturn.set(d.connections)
                errorAtReturn.set(error)
            }
        }

        let gotSpawned = await waitUntil(5) { server.restOffsetsSnapshot.filter { $0 > 0 }.count >= 2 }
        XCTAssertTrue(gotSpawned, "monitor 切段后未为尾段拉起 FTP worker，REST 偏移=\(server.restOffsetsSnapshot)")
        try? await Task.sleep(nanoseconds: 80_000_000)
        ct.cancel()
        await downloadTask.value

        let observed = connectionsAtReturn.get()
        _ = await waitUntil(3) { d.connections == 0 }

        XCTAssertTrue(isCancelledError(errorAtReturn.get()), "取消后应抛出 cancelled，实际: \(String(describing: errorAtReturn.get()))")
        XCTAssertEqual(observed, 0, "FTP 首次下载取消：download 返回时被 spawn 的 FTP worker 仍在运行（connections=\(observed)），未等待其退出")
    }
}
