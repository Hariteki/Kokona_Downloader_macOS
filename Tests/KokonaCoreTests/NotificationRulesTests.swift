import XCTest
@testable import KokonaCore

final class NotificationRulesTests: XCTestCase {
    func testRecentFinishedNotifies() {
        let now = Date()
        XCTAssertTrue(NotificationRules.shouldNotify(finishedAt: now.addingTimeInterval(-5), now: now))
        XCTAssertFalse(NotificationRules.shouldNotify(finishedAt: now.addingTimeInterval(-60), now: now))
        XCTAssertFalse(NotificationRules.shouldNotify(finishedAt: nil, now: now))
    }

    // MARK: - 汇总通知（全部下载完成 / 下载任务已结束）

    func testAllCompletedSummary() {
        let prev: [String: TaskState] = ["a": .active, "b": .active]
        let cur: [(gid: String, state: TaskState)] = [("a", .completed), ("b", .completed)]
        let summary = NotificationRules.finishSummary(previous: prev, current: cur)
        XCTAssertEqual(summary?.title, "全部下载完成")
        XCTAssertEqual(summary?.body, "共 2 个任务已完成")
    }

    func testMixedSuccessAndFailureSaysEndedNotAllCompleted() {
        let prev: [String: TaskState] = ["a": .active, "b": .active]
        let cur: [(gid: String, state: TaskState)] = [("a", .completed), ("b", .failed)]
        let summary = NotificationRules.finishSummary(previous: prev, current: cur)
        XCTAssertEqual(summary?.title, "下载任务已结束")
        XCTAssertEqual(summary?.body, "共 2 个任务：1 个完成，1 个失败")
    }

    func testHistoryCompletedNotCounted() {
        // hist 上一轮就已完成，不应计入本轮新结算
        let prev: [String: TaskState] = ["hist": .completed, "a": .active, "b": .active]
        let cur: [(gid: String, state: TaskState)] = [("hist", .completed), ("a", .completed), ("b", .completed)]
        let summary = NotificationRules.finishSummary(previous: prev, current: cur)
        XCTAssertEqual(summary?.body, "共 2 个任务已完成")
    }

    func testSingleTaskFinishingDoesNotSendSummary() {
        let prev: [String: TaskState] = ["a": .active]
        let cur: [(gid: String, state: TaskState)] = [("a", .completed)]
        XCTAssertNil(NotificationRules.finishSummary(previous: prev, current: cur))
    }

    func testPausedTaskStillPendingBlocksSummary() {
        let prev: [String: TaskState] = ["a": .active, "b": .active]
        let cur: [(gid: String, state: TaskState)] = [("a", .completed), ("b", .paused)]
        XCTAssertNil(NotificationRules.finishSummary(previous: prev, current: cur))
    }

    func testStillActiveBlocksSummary() {
        let prev: [String: TaskState] = ["a": .active, "b": .active]
        let cur: [(gid: String, state: TaskState)] = [("a", .completed), ("b", .active)]
        XCTAssertNil(NotificationRules.finishSummary(previous: prev, current: cur))
    }

    func testNoPreviousActiveBlocksSummary() {
        // 冷启动时直接看到两条已完成历史，不应补发汇总通知
        let prev: [String: TaskState] = [:]
        let cur: [(gid: String, state: TaskState)] = [("a", .completed), ("b", .completed)]
        XCTAssertNil(NotificationRules.finishSummary(previous: prev, current: cur))
    }
}
