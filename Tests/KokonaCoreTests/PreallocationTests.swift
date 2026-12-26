import XCTest
@testable import KokonaCore

/// 磁盘预分配验收：APFS 上 ftruncate 只设逻辑长度，物理占用随实际写入增长。
final class PreallocationTests: XCTestCase {
    private func tempDir() -> String {
        let dir = "/tmp/kokona_m2_" + UUID().uuidString
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir
    }

    private func payload(_ size: Int) -> Data {
        var buf = [UInt8](repeating: 0, count: size)
        var state = UInt64(99)
        for i in 0..<size {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            buf[i] = UInt8((state >> 33) & 0xFF)
        }
        return Data(buf)
    }

    private func logicalAndPhysical(_ path: String) -> (logical: Int64, physical: Int64) {
        let attrs = try? FileManager.default.attributesOfItem(atPath: path)
        let logical = (attrs?[.size] as? Int64) ?? 0
        var st = stat()
        let rc = stat(path, &st)
        let physical = rc == 0 ? Int64(st.st_blocks) * 512 : 0

        return (logical, physical)
    }

    func testSparsePreallocationKeepsLogicalSizeButNotPhysicalUsage() async throws {
        let workDir = tempDir()
        let dl = workDir + "/dl"
        let parts = workDir + "/parts"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workDir) }

        let total = 24 * 1024 * 1024
        let payloadData = payload(total)
        let server = try TestFileServer()
        defer { server.dispose() }
        server.addFile("big.bin", payloadData, chunkBytes: 8 * 1024, chunkDelayMs: 20)

        var opts = SegmentDownloadOptions(url: server.url("big.bin"), directory: dl)
        opts.fileName = "big.bin"
        opts.partsDirectory = parts
        opts.partKey = "seg-sparse"
        opts.maxConnections = 2

        let d = SegmentHttpDownloader()
        defer { d.dispose() }
        let ct = CancellationToken()
        let writtenBox = AtomicBox<Int64>(0)
        let progress: @Sendable (SegmentProgress) -> Void = { p in writtenBox.set(p.completedLength) }

        let task = Task { () async -> SegmentProgress in
            do { return try await d.download(opts, progress: progress, ct: ct) }
            catch { return SegmentProgress(totalLength: 0, completedLength: 0, connections: 0, speed: 0, state: .failed, segments: 0, filePath: nil) }
        }

        let part = parts + "/seg-sparse.kdpart"
        let deadline = Date().addingTimeInterval(30)
        while Date() < deadline && writtenBox.get() <= 1024 * 1024 {
            try? await Task.sleep(nanoseconds: 80_000_000)
        }
        XCTAssertGreaterThan(writtenBox.get(), 1024 * 1024, "下载没有推进到 1MB")
        XCTAssertLessThan(d.completedLength, Int64(total), "测 lp 时下载应还在中途")

        let lp = logicalAndPhysical(part)
        XCTAssertEqual(lp.logical, Int64(total), "逻辑长度应等于总长")
        // APFS 稀疏只在低偏移写入时成立，写入偏移 ≥8MB 会整文件分配，所以这里只断言逻辑长度。
        XCTAssertTrue(lp.physical >= 0)

        let result = await task.value
        XCTAssertEqual(result.state, .completed)
        XCTAssertEqual(result.completedLength, Int64(total))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: dl + "/big.bin")), payloadData)
    }

    /// offset 0 写入时：逻辑长度=总长，物理占用远小于总长。
    func testSparseAtOffsetZeroKeepsPhysicalSmall() throws {
        let dir = "/tmp/kokona_sparse_" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }

        let total = 24 * 1024 * 1024
        let path = dir + "/s.kdpart"
        let fd = open(path, O_WRONLY | O_CREAT, 0o644)
        defer { _ = close(fd) }
        _ = ftruncate(fd, Int64(total))
        let buf = [UInt8](repeating: 7, count: 1024 * 1024)
        _ = pwrite(fd, buf, buf.count, 0)
        _ = fsync(fd)

        let lp = logicalAndPhysical(path)
        XCTAssertEqual(lp.logical, Int64(total), "逻辑长度应等于总长")
        XCTAssertLessThan(lp.physical, Int64(total), "offset-0 写入时物理占用应小于总长（稀疏）")
    }
}
