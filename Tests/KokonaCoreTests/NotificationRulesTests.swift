import XCTest
@testable import KokonaCore

final class NotificationRulesTests: XCTestCase {
    func testRecentFinishedNotifies() {
        let now = Date()
        XCTAssertTrue(NotificationRules.shouldNotify(finishedAt: now.addingTimeInterval(-5), now: now))
        XCTAssertFalse(NotificationRules.shouldNotify(finishedAt: now.addingTimeInterval(-60), now: now))
        XCTAssertFalse(NotificationRules.shouldNotify(finishedAt: nil, now: now))
    }
}
