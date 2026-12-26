import XCTest
@testable import KokonaCore

final class ChunkTableTests: XCTestCase {
    func testInitializeSingleSegment() {
        let t = ChunkTable()
        t.initialize(totalLength: 1000)
        XCTAssertEqual(t.totalLengthValue, 1000)
        XCTAssertEqual(t.headIdValue, 0)
        XCTAssertEqual(t.segment(0)?.start, 0)
        XCTAssertEqual(t.segment(0)?.end, 1000)
        XCTAssertEqual(t.segment(0)?.nextId, -1)
        XCTAssertEqual(t.activeCount, 0)
        XCTAssertFalse(t.isComplete)
    }

    func testInitializeWithEqualPartsCoversWholeRange() {
        let t = ChunkTable()
        t.initialize(totalLength: 1000, parts: 4)
        XCTAssertEqual(t.snapshot().count, 4)
        XCTAssertEqual(t.segment(0)?.start, 0)
        XCTAssertEqual(t.segment(0)?.end, 250)
        XCTAssertEqual(t.segment(0)?.nextId, 1)
        XCTAssertEqual(t.segment(3)?.start, 750)
        XCTAssertEqual(t.segment(3)?.end, 1000)
        XCTAssertEqual(t.segment(3)?.nextId, -1)
        XCTAssertEqual(t.segment(0)?.owned, false)
        let total = t.snapshot().reduce(Int64(0)) { $0 + ($1.end - $1.start) }
        XCTAssertEqual(total, 1000)
    }

    func testSplitAtMidpointCreatesTail() {
        let t = ChunkTable()
        t.initialize(totalLength: 1000)
        t.claim(0)
        t.advance(0, by: 100)
        let tail = t.split(segmentId: 0, pos: 550)
        XCTAssertNotNil(tail)
        XCTAssertEqual(t.segment(0)?.end, 550)
        XCTAssertEqual(t.segment(0)?.nextId, tail!.id)
        XCTAssertEqual(tail!.start, 550)
        XCTAssertEqual(tail!.end, 1000)
        XCTAssertEqual(tail!.id, 1)
    }

    func testPickSplittablePrefersMostRemaining() {
        let t = ChunkTable()
        t.initialize(totalLength: 1000)
        t.claim(0)
        t.advance(0, by: 10)
        let picked = t.pickSplittable(minTailBytes: 64 * 1024)
        XCTAssertNil(picked) // 剩余不足 minTail
        let t2 = ChunkTable()
        t2.initialize(totalLength: 1_000_000)
        t2.claim(0)
        t2.advance(0, by: 100_000)
        let picked2 = t2.pickSplittable(minTailBytes: 64 * 1024)
        XCTAssertEqual(picked2?.id, 0)
    }

    func testRestoreAndComplete() {
        let t = ChunkTable()
        t.restore(totalLength: 100, segments: [
            ChunkTable.Segment(id: 0, start: 0, end: 50, written: 50, nextId: 1),
            ChunkTable.Segment(id: 1, start: 50, end: 100, written: 50, nextId: -1)
        ])
        XCTAssertTrue(t.isComplete)
        XCTAssertEqual(t.completedLength, 100)
    }

    func testClaimNextUnfinished() {
        let t = ChunkTable()
        t.restore(totalLength: 100, segments: [
            ChunkTable.Segment(id: 0, start: 0, end: 50, written: 50, nextId: 1),
            ChunkTable.Segment(id: 1, start: 50, end: 100, written: 0, nextId: -1)
        ])
        let s = t.claimNextUnfinished()
        XCTAssertEqual(s?.id, 1)
        XCTAssertTrue(t.segment(1)?.owned == true)
    }
}
