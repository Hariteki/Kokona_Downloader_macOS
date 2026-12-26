import XCTest
@testable import KokonaCore

/// 防覆盖与原子占位改名测试。
final class OverwriteTests: XCTestCase {
    private func tempDir() -> String {
        let dir = NSTemporaryDirectory() + "kokona_ov_" + UUID().uuidString
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir
    }

    func testExistingTargetRenamedToNumberedCandidate() async throws {
        let workDir = tempDir()
        let dl = workDir + "/dl"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workDir) }

        try Data("existing".utf8).write(to: URL(fileURLWithPath: dl + "/same.bin"))

        let server = try TestFileServer()
        defer { server.dispose() }
        server.addFile("same.bin", Data("new content".utf8))

        var opts = SegmentDownloadOptions(url: server.url("same.bin"), directory: dl)
        opts.fileName = "same.bin"
        opts.partKey = "ov-same"
        opts.maxConnections = 1

        let d = SegmentHttpDownloader()
        defer { d.dispose() }
        let result = try await d.download(opts, ct: CancellationToken())
        XCTAssertEqual(result.state, .completed)
        XCTAssertEqual(result.filePath, dl + "/same (1).bin")
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: dl + "/same.bin")), Data("existing".utf8))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: dl + "/same (1).bin")), Data("new content".utf8))
    }

    func testOverwriteTrueReplacesTarget() async throws {
        let workDir = tempDir()
        let dl = workDir + "/dl"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workDir) }

        try Data("existing".utf8).write(to: URL(fileURLWithPath: dl + "/same.bin"))

        let server = try TestFileServer()
        defer { server.dispose() }
        server.addFile("same.bin", Data("new content".utf8))

        var opts = SegmentDownloadOptions(url: server.url("same.bin"), directory: dl)
        opts.fileName = "same.bin"
        opts.partKey = "ov-over"
        opts.maxConnections = 1
        opts.overwriteTarget = true

        let d = SegmentHttpDownloader()
        defer { d.dispose() }
        let result = try await d.download(opts, ct: CancellationToken())
        XCTAssertEqual(result.state, .completed)
        XCTAssertEqual(result.filePath, dl + "/same.bin")
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: dl + "/same.bin")), Data("new content".utf8))
    }

    func testRenameExclAtomicPlaceholder() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let a = dir + "/a"; let b = dir + "/b"
        try Data([1]).write(to: URL(fileURLWithPath: a))
        try Data([2]).write(to: URL(fileURLWithPath: b))

        // 目标存在 → EEXIST
        let rc = renameatx_np(AT_FDCWD, a, AT_FDCWD, b, UInt32(RENAME_EXCL))
        XCTAssertEqual(rc, -1)
        XCTAssertEqual(errno, EEXIST)

        // 目标不存在 → 成功
        let c = dir + "/c"
        let rc2 = renameatx_np(AT_FDCWD, a, AT_FDCWD, c, UInt32(RENAME_EXCL))
        XCTAssertEqual(rc2, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: c))
    }
}
