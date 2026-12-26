import XCTest
@testable import KokonaCore

/// 断点恢复与状态校验测试。
final class PartsAndRestoreTests: XCTestCase {
    func testTryLoadStateRejectsBadStates() throws {
        let dir = NSTemporaryDirectory() + "kokona_state_" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }

        var good = SegmentStateFile()
        good.totalLength = 1000
        good.segments = [
            ChunkTable.Segment(id: 0, start: 0, end: 500, written: 500, nextId: 1),
            ChunkTable.Segment(id: 1, start: 500, end: 1000, written: 0, nextId: -1)
        ]
        let goodPath = dir + "/good.state.json"
        try JSONEncoder().encode(good).write(to: URL(fileURLWithPath: goodPath))
        XCTAssertNotNil(SegmentHttpDownloader.tryLoadState(goodPath))

        // 空洞：分段没铺满 [0, total)
        var hole = SegmentStateFile()
        hole.totalLength = 1000
        hole.segments = [ChunkTable.Segment(id: 0, start: 0, end: 400, written: 400, nextId: -1)]
        let holePath = dir + "/hole.state.json"
        try JSONEncoder().encode(hole).write(to: URL(fileURLWithPath: holePath))
        XCTAssertNil(SegmentHttpDownloader.tryLoadState(holePath))

        var over = SegmentStateFile()
        over.totalLength = 1000
        over.segments = [ChunkTable.Segment(id: 0, start: 0, end: 1200, written: 0, nextId: -1)]
        let overPath = dir + "/over.state.json"
        try JSONEncoder().encode(over).write(to: URL(fileURLWithPath: overPath))
        XCTAssertNil(SegmentHttpDownloader.tryLoadState(overPath))

        // Written 超出段长度
        var badWritten = SegmentStateFile()
        badWritten.totalLength = 1000
        badWritten.segments = [ChunkTable.Segment(id: 0, start: 0, end: 1000, written: 1500, nextId: -1)]
        let bwPath = dir + "/bw.state.json"
        try JSONEncoder().encode(badWritten).write(to: URL(fileURLWithPath: bwPath))
        XCTAssertNil(SegmentHttpDownloader.tryLoadState(bwPath))

        let badJson = dir + "/bad.json"
        try Data("not json".utf8).write(to: URL(fileURLWithPath: badJson))
        XCTAssertNil(SegmentHttpDownloader.tryLoadState(badJson))
    }

    func testValidateSegments() {
        XCTAssertTrue(ChunkTable.validateSegments([
            ChunkTable.Segment(id: 0, start: 0, end: 50, written: 50, nextId: 1),
            ChunkTable.Segment(id: 1, start: 50, end: 100, written: 0, nextId: -1)
        ], totalLength: 100))
        XCTAssertFalse(ChunkTable.validateSegments([
            ChunkTable.Segment(id: 0, start: 0, end: 50, written: 50, nextId: -1)
        ], totalLength: 100))
        XCTAssertFalse(ChunkTable.validateSegments([], totalLength: 100))
    }
}
