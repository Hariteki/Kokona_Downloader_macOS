import XCTest
import Darwin
@testable import KokonaCore

/// 断点完整性：.kdpart 被截断、清空或稀疏零洞时续传要回退重下；写状态前要先 fsync 数据。
final class CheckpointIntegrityTests: XCTestCase {
    private func tempDir() -> String {
        let dir = NSTemporaryDirectory() + "kokona_c24_" + UUID().uuidString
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

    private func makeOptions(server: TestFileServer, path: String, dl: String, parts: String,
                             key: String) -> SegmentDownloadOptions {
        var opts = SegmentDownloadOptions(url: server.url(path), directory: dl)
        opts.fileName = "out.bin"
        opts.partsDirectory = parts
        opts.partKey = key
        opts.maxConnections = 1
        opts.minSplitSize = 64 * 1024
        opts.maxRetries = 3
        opts.stallTimeout = 10
        return opts
    }

    private func claimedState(url: String, filePath: String, total: Int) -> SegmentStateFile {
        var st = SegmentStateFile()
        st.url = url
        st.filePath = filePath
        st.totalLength = Int64(total)
        st.rangesSupported = true
        st.etag = "\"c24-v1\""
        st.segments = [
            ChunkTable.Segment(id: 0, start: 0, end: Int64(total / 2), written: Int64(total / 2), nextId: 1),
            ChunkTable.Segment(id: 1, start: Int64(total / 2), end: Int64(total), written: 0, nextId: -1)
        ]
        return st
    }

    private func runCorruptedResume(_ setupPart: (String, Data, Int) throws -> Void,
                                    check: String, file: StaticString = #filePath, line: UInt = #line) async throws {
        let workDir = tempDir()
        defer { try? FileManager.default.removeItem(atPath: workDir) }
        let dl = workDir + "/dl"
        let parts = workDir + "/parts"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: parts, withIntermediateDirectories: true)

        let total = 512 * 1024
        let data = payload(total, seed: 20261220)
        let server = try TestFileServer()
        defer { server.dispose() }
        let path = "c24-data-\(UUID().uuidString).bin"
        server.addFile(path, data, headers: ["ETag": "\"c24-v1\"", "Cache-Control": "no-store"],
                       chunkBytes: 16 * 1024, chunkDelayMs: 2)

        let key = "c24-corrupt-\(UUID().uuidString)"
        let part = parts + "/\(key).kdpart"
        let statePath = part + ".state.json"
        try setupPart(part, data, total)
        let state = claimedState(url: server.url(path), filePath: dl + "/out.bin", total: total)
        try JSONEncoder().encode(state).write(to: URL(fileURLWithPath: statePath))

        var opts = SegmentDownloadOptions(url: server.url(path), directory: dl)
        opts.fileName = "out.bin"
        opts.partsDirectory = parts
        opts.partKey = key
        opts.maxConnections = 2
        opts.minSplitSize = 64 * 1024
        opts.maxRetries = 3
        opts.stallTimeout = 10

        let d = SegmentHttpDownloader()
        defer { d.dispose() }
        let result = try await d.download(opts, ct: CancellationToken())
        XCTAssertEqual(result.state, .completed, check, file: file, line: line)
        XCTAssertEqual(result.completedLength, Int64(total), check, file: file, line: line)
        let written = try Data(contentsOf: URL(fileURLWithPath: dl + "/out.bin"))
        XCTAssertEqual(written.count, total, check, file: file, line: line)
        XCTAssertEqual(written, data, check, file: file, line: line)
    }

    // MARK: - 续传前断点完整性校验

    /// .kdpart 被截断到 64KB，但状态声称已写 256KB：必须回退重下。
    func testResumeRebuildsTruncatedPartFileInsteadOfSkippingMissingRange() async throws {
        try await runCorruptedResume({ part, data, _ in
            try Data(data.prefix(256 * 1024)).write(to: URL(fileURLWithPath: part))
            let fd = open(part, O_WRONLY)
            XCTAssertGreaterThanOrEqual(fd, 0)
            XCTAssertEqual(ftruncate(fd, 64 * 1024), 0)
            close(fd)
        }, check: "截断的 .kdpart 必须回退受影响分段并重下缺失区间，最终文件必须逐字节等于源内容")
    }

    /// .kdpart 是空文件但状态声称已写：必须全部重下。
    func testResumeEmptyPartFileRewritesAllClaimedSegments() async throws {
        try await runCorruptedResume({ part, _, _ in
            XCTAssertTrue(FileManager.default.createFile(atPath: part, contents: Data()))
        }, check: "空 .kdpart 不得跳过状态声称已写区间，最终文件必须逐字节等于源内容")
    }

    /// 稀疏文件逻辑大小正常但无数据块，状态声称的区间是零洞：必须回退。
    func testResumeSparseZeroHolePartFileIsDetectedByAllocatedBlocks() async throws {
        try await runCorruptedResume({ part, _, total in
            let fd = open(part, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
            XCTAssertGreaterThanOrEqual(fd, 0)
            XCTAssertEqual(ftruncate(fd, off_t(total)), 0)
            close(fd)
            var st = stat()
            XCTAssertEqual(stat(part, &st), 0)
            XCTAssertLessThan(Int64(st.st_blocks) * 512, Int64(total / 2),
                              "前置条件：稀疏零洞文件应缺少已分配数据块")
        }, check: "稀疏零洞文件不得把状态声称区间当作已完成，最终文件必须逐字节等于源内容")
    }

    // MARK: - 状态落盘顺序与失败语义

    private func startPartialDownload(
        url: String, dl: String, parts: String, key: String, cancelAt: Int64,
        configure: (SegmentHttpDownloader) -> Void = { _ in }
    ) async throws -> (SegmentHttpDownloader, String) {
        var opts = SegmentDownloadOptions(url: url, directory: dl)
        opts.fileName = "out.bin"
        opts.partsDirectory = parts
        opts.partKey = key
        opts.maxConnections = 1
        opts.minSplitSize = 64 * 1024
        opts.maxRetries = 3
        opts.stallTimeout = 10

        let d = SegmentHttpDownloader()
        configure(d)
        let ct = CancellationToken()
        let cancelled = AtomicBox(false)
        let progress: @Sendable (SegmentProgress) -> Void = { p in
            if p.completedLength >= cancelAt && p.completedLength < p.totalLength && !cancelled.get() {
                cancelled.set(true)
                ct.cancel()
            }
        }
        do {
            _ = try await d.download(opts, progress: progress, ct: ct)
            XCTFail("测试应在下载中途取消")
        } catch KokonaError.cancelled {
        }
        return (d, parts + "/\(key).kdpart")
    }

    private func advanceOneSegment(_ d: SegmentHttpDownloader, by bytes: Int64) -> Bool {
        for seg in d.chunkTable.snapshot() {
            let remaining = seg.end - seg.start - seg.written
            if remaining >= bytes {
                d.chunkTable.advance(seg.id, by: bytes)
                return true
            }
        }
        return false
    }

    /// 数据句柄关闭后触发状态落盘：不能写出声称更多进度的状态。
    func testStateFileIsNotAdvancedAfterDataHandleClosed() async throws {
        let workDir = tempDir()
        defer { try? FileManager.default.removeItem(atPath: workDir) }
        let dl = workDir + "/dl"
        let parts = workDir + "/parts"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: parts, withIntermediateDirectories: true)

        let total = 512 * 1024
        let data = payload(total, seed: 24)
        let server = try TestFileServer()
        defer { server.dispose() }
        let path = "c24-closed-\(UUID().uuidString).bin"
        server.addFile(path, data, headers: ["Cache-Control": "no-store"],
                       chunkBytes: 8 * 1024, chunkDelayMs: 20)

        let key = "c24-closed"
        let (d, part) = try await startPartialDownload(url: server.url(path), dl: dl, parts: parts,
                                                      key: key, cancelAt: 64 * 1024)
        defer { d.dispose() }
        let statePath = part + ".state.json"
        let saved = try XCTUnwrap(SegmentHttpDownloader.tryLoadState(statePath), "取消后应保留状态文件")
        let savedWritten = saved.segments.reduce(Int64(0)) { $0 + $1.written }
        XCTAssertGreaterThan(savedWritten, 0)
        XCTAssertLessThan(savedWritten, Int64(total))
        let before = try Data(contentsOf: URL(fileURLWithPath: statePath))
        XCTAssertTrue(advanceOneSegment(d, by: 1024), "应有一个未完成分段可推进")
        d.dispose()
        d.writeStateCheckpointForTesting()

        let after = try Data(contentsOf: URL(fileURLWithPath: statePath))
        XCTAssertEqual(after, before, "断点文件句柄已关闭时 writeStateFileNow 不得写出声称更多进度的状态")
        let reloaded = try XCTUnwrap(SegmentHttpDownloader.tryLoadState(statePath))
        XCTAssertEqual(reloaded.segments.reduce(Int64(0)) { $0 + $1.written }, savedWritten)
    }

    /// 数据 fsync 失败时不得写状态文件；写盘前先 fsync 数据，写完再 fsync 状态文件。
    func testStateCheckpointRequiresDataFsyncBeforeWritingAndFsyncsStateFile() async throws {
        let workDir = tempDir()
        defer { try? FileManager.default.removeItem(atPath: workDir) }
        let dl = workDir + "/dl"
        let parts = workDir + "/parts"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: parts, withIntermediateDirectories: true)

        let total = 512 * 1024
        let data = payload(total, seed: 25)
        let server = try TestFileServer()
        defer { server.dispose() }
        let path = "c24-fsync-\(UUID().uuidString).bin"
        server.addFile(path, data, headers: ["Cache-Control": "no-store"],
                       chunkBytes: 8 * 1024, chunkDelayMs: 20)

        let key = "c24-fsync"
        let (d, part) = try await startPartialDownload(url: server.url(path), dl: dl, parts: parts,
                                                      key: key, cancelAt: 64 * 1024)
        defer { d.dispose() }
        let statePath = part + ".state.json"
        let saved = try XCTUnwrap(SegmentHttpDownloader.tryLoadState(statePath), "取消后应保留状态文件")
        let savedWritten = saved.segments.reduce(Int64(0)) { $0 + $1.written }
        let before = try Data(contentsOf: URL(fileURLWithPath: statePath))
        XCTAssertTrue(advanceOneSegment(d, by: 1024), "应有一个未完成分段可推进")

        let failedCalls = AtomicBox<[Int32]>([])
        d.fsyncHook = { fd in
            failedCalls.set(failedCalls.get() + [fd])
            errno = EIO
            return -1
        }
        d.writeStateCheckpointForTesting()
        let afterFailure = try Data(contentsOf: URL(fileURLWithPath: statePath))
        XCTAssertEqual(afterFailure, before, "数据 fsync 失败时不得写入状态文件")
        XCTAssertFalse(failedCalls.get().isEmpty, "writeStateFileNow 必须先对数据 fd 执行 fsync")

        // 恢复成功：验证先 fsync 数据、再写状态、最后 fsync 状态文件
        let events = AtomicBox<[(fd: Int32, state: Data?)]>([])
        d.fsyncHook = { fd in
            let raw = try? Data(contentsOf: URL(fileURLWithPath: statePath))
            var list = events.get()
            list.append((fd, raw))
            events.set(list)
            return 0
        }
        d.writeStateCheckpointForTesting()
        let observed = events.get()
        XCTAssertGreaterThanOrEqual(observed.count, 2, "应先 fsync 数据 fd，再写入状态文件并 fsync 状态文件")
        if let first = observed.first {
            XCTAssertEqual(first.state, before, "第一次 fsync 必须是写入状态文件前的数据 fsync")
        }
        if let last = observed.last {
            XCTAssertNotEqual(last.state, before, "写入状态文件后应对状态文件本身执行 fsync")
        }
        let reloaded = try XCTUnwrap(SegmentHttpDownloader.tryLoadState(statePath))
        XCTAssertEqual(reloaded.segments.reduce(Int64(0)) { $0 + $1.written }, savedWritten + 1024,
                       "数据成功落盘后状态应推进到最新进度")
    }

    /// 状态快照必须在数据 fsync 之前取，否则 fsync 期间并发推进的进度会被误记。
    func testStateSnapshotIsTakenBeforeDataFsync() async throws {
        let workDir = tempDir()
        defer { try? FileManager.default.removeItem(atPath: workDir) }
        let dl = workDir + "/dl"
        let parts = workDir + "/parts"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: parts, withIntermediateDirectories: true)

        let total = 512 * 1024
        let data = payload(total, seed: 27)
        let server = try TestFileServer()
        defer { server.dispose() }
        let path = "c24-order-\(UUID().uuidString).bin"
        server.addFile(path, data, headers: ["Cache-Control": "no-store"],
                       chunkBytes: 8 * 1024, chunkDelayMs: 20)

        let key = "c24-order"
        let (d, part) = try await startPartialDownload(url: server.url(path), dl: dl, parts: parts,
                                                      key: key, cancelAt: 64 * 1024)
        defer { d.dispose() }
        let statePath = part + ".state.json"
        let saved = try XCTUnwrap(SegmentHttpDownloader.tryLoadState(statePath), "取消后应保留状态文件")
        let savedWritten = saved.segments.reduce(Int64(0)) { $0 + $1.written }

        XCTAssertTrue(advanceOneSegment(d, by: 1024))
        let advancedInHook = AtomicBox(false)
        let downloader = d
        d.fsyncHook = { _ in
            if !advancedInHook.get() {
                advancedInHook.set(true)
                for seg in downloader.chunkTable.snapshot() {
                    let remaining = seg.end - seg.start - seg.written
                    if remaining >= 1024 {
                        downloader.chunkTable.advance(seg.id, by: 1024)
                        break
                    }
                }
            }
            return 0
        }
        d.writeStateCheckpointForTesting()

        let reloaded = try XCTUnwrap(SegmentHttpDownloader.tryLoadState(statePath))
        let recorded = reloaded.segments.reduce(Int64(0)) { $0 + $1.written }
        XCTAssertGreaterThanOrEqual(recorded, savedWritten + 1024, "快照前的进度应被记录")
        XCTAssertEqual(recorded, savedWritten + 1024,
                       "fsync 期间并发推进的进度不应写入本次状态快照（应先取快照再 fsync）")
    }

    /// 取消收尾时数据 fsync 失败，也不得写状态。
    func testCancelPathDoesNotPersistCheckpointWhenDataFsyncFails() async throws {
        let workDir = tempDir()
        defer { try? FileManager.default.removeItem(atPath: workDir) }
        let dl = workDir + "/dl"
        let parts = workDir + "/parts"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: parts, withIntermediateDirectories: true)

        let total = 512 * 1024
        let data = payload(total, seed: 26)
        let server = try TestFileServer()
        defer { server.dispose() }
        let path = "c24-cancel-\(UUID().uuidString).bin"
        server.addFile(path, data, headers: ["Cache-Control": "no-store"],
                       chunkBytes: 8 * 1024, chunkDelayMs: 20)

        let key = "c24-cancel"
        let (d, part) = try await startPartialDownload(url: server.url(path), dl: dl, parts: parts,
                                                      key: key, cancelAt: 64 * 1024) { d in
            d.fsyncHook = { _ in
                errno = EIO
                return -1
            }
        }
        defer { d.dispose() }
        let statePath = part + ".state.json"
        XCTAssertNil(SegmentHttpDownloader.tryLoadState(statePath),
                     "数据 fsync 失败时取消收尾不得写出声称有进度的状态文件")
    }
}
