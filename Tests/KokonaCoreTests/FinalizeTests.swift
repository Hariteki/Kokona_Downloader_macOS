import XCTest
@testable import KokonaCore

/// 收尾改名：把断点文件改成最终文件名。
final class FinalizeTests: XCTestCase {
    private func tempDir() -> String {
        let dir = NSTemporaryDirectory() + "kokona_m2_" + UUID().uuidString
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir
    }

    func testSameVolumeIgnoresLongPathPrefix() {
        // 同卷判定按 statfs f_fsid
        XCTAssertTrue(SegmentHttpDownloader.sameVolume("/tmp/a", "/tmp/b"))
    }

    func testMoveFileDoesNotOverwriteWhenNameTaken() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let src = dir + "/dup.kdpart"
        let dst = dir + "/dup.bin"
        try Data("new".utf8).write(to: URL(fileURLWithPath: src))
        try Data("old".utf8).write(to: URL(fileURLWithPath: dst))

        // 目标已存在要抛错交给上层换名，不能在这里覆盖
        do {
            try SegmentHttpDownloader.moveFile(src, dst, overwrite: false)
            XCTFail("应抛错")
        } catch { /* 预期 */ }
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: dst)), Data("old".utf8))
        XCTAssertTrue(FileManager.default.fileExists(atPath: src))
    }

    func testMoveFileOverwriteReplacesTarget() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let src = dir + "/ov.kdpart"
        let dst = dir + "/ov.bin"
        try Data("new".utf8).write(to: URL(fileURLWithPath: src))
        try Data("old".utf8).write(to: URL(fileURLWithPath: dst))

        try SegmentHttpDownloader.moveFile(src, dst, overwrite: true)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: dst)), Data("new".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: src))
    }
}
