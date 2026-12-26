import XCTest
@testable import KokonaCore

/// 受控时钟：记录每次休眠并推进虚拟时间，不依赖真实墙钟。
private final class ManualRateClock: @unchecked Sendable {
    private let lock = NSLock()
    private var now: UInt64 = 0
    private var sleeps: [UInt64] = []

    func currentNanos() -> UInt64 {
        lock.lock(); defer { lock.unlock() }
        return now
    }

    func sleep(_ nanos: UInt64) {
        lock.lock()
        sleeps.append(nanos)
        now += nanos
        lock.unlock()
    }

    func snapshot() -> (total: UInt64, sleeps: [UInt64]) {
        lock.lock(); defer { lock.unlock() }
        return (sleeps.reduce(0, +), sleeps)
    }
}

final class RateLimiterTests: XCTestCase {
    func testLowRateSleepsInLoopUntilQuotaIsMet() async {
        let clock = ManualRateClock()
        let limiter = AsyncRateLimiter(bytesPerSecond: 100,
                                       nowNanos: { clock.currentNanos() },
                                       sleepNanos: { nanos in clock.sleep(nanos) })
        await limiter.throttle(100) // 应虚拟等待 1.0s，按 ≤500ms 分两段
        let (total, sleeps) = clock.snapshot()
        XCTAssertGreaterThanOrEqual(total, 1_000_000_000,
                                    "低速率被 500ms 封顶提前放行，virtualElapsed=\(Double(total) / 1_000_000_000)s, slices=\(sleeps)")
        XCTAssertLessThanOrEqual(total, 1_500_000_000,
                                 "低速率等待异常过长，virtualElapsed=\(Double(total) / 1_000_000_000)s, slices=\(sleeps)")
        XCTAssertGreaterThanOrEqual(sleeps.count, 2, "应按 ≤500ms 分段循环休眠，实际 slices=\(sleeps)")
        XCTAssertTrue(sleeps.allSatisfy { $0 <= 500_000_000 }, "单片休眠不应超过 500ms，实际 slices=\(sleeps)")
    }

    func testDisabledIsNoop() async {
        let r = AsyncRateLimiter(bytesPerSecond: 0)
        XCTAssertFalse(r.enabled)
        await r.throttle(1000)
    }

    func testUpdateRateResetsBaseline() async {
        let r = AsyncRateLimiter(bytesPerSecond: 0)
        r.updateRate(1_000_000)
        XCTAssertTrue(r.enabled)
        r.updateRate(0)
        XCTAssertFalse(r.enabled)
    }
}
