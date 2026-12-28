import XCTest
@testable import KokonaCore

/// 滑动窗口测速器：限速/慢速/突发/空闲各自表现正确，不再出现尖峰或长期 0。
final class SpeedMeterTests: XCTestCase {
    private let ms: UInt64 = 1_000_000

    func testSteadyRateMatchesWithinTolerance() {
        var m = SpeedMeter(windowSeconds: 3.0, minSpanSeconds: 0.5)
        var now: UInt64 = 0
        m.reset(total: 0, now: now)
        // 512 KB/s，每 125ms 记 64KB
        for i in 1...40 {
            m.add(bytes: 64 * 1024)
            now += 125 * ms
            m.record(now: now)
            if now >= 1000 * ms {
                let speed = m.speed(now: now)
                XCTAssertEqual(Double(speed), 512 * 1024, accuracy: 512 * 1024 * 0.12, "i=\(i) speed=\(speed)")
            }
        }
    }

    func testFourConnectionsNoSpike() {
        var m = SpeedMeter(windowSeconds: 3.0, minSpanSeconds: 0.5)
        var now: UInt64 = 0
        m.reset(total: 0, now: now)
        // 4 条连接交替每 25ms 各写 3.2KB → 总速率约 512KB/s
        for i in 1...160 {
            m.add(bytes: 3277)
            now += 25 * ms
            if i % 4 == 0 { m.record(now: now) }
            if now > 600 * ms {
                let speed = m.speed(now: now)
                XCTAssertLessThanOrEqual(Double(speed), 512 * 1024 * 1.2, "不应出现尖峰 speed=\(speed) i=\(i)")
            }
        }
    }

    func testDripRateDoesNotReadZero() {
        var m = SpeedMeter(windowSeconds: 3.0, minSpanSeconds: 0.5)
        var now: UInt64 = 0
        m.reset(total: 0, now: now)
        // 每 2.2 秒 64KB（约 29KB/s）：旧的 0.4s 采样全是 0，新实现应给出接近真实速度
        for _ in 0..<5 {
            m.add(bytes: 64 * 1024)
            now += 2200 * ms
            m.record(now: now)
        }
        let speed = m.speed(now: now)
        let expected = 64.0 * 1024 / 2.2
        XCTAssertGreaterThan(speed, 0, "慢速滴流不应一直是 0")
        XCTAssertEqual(Double(speed), expected, accuracy: expected * 0.25)
    }

    func testIdleDecaysToZero() {
        var m = SpeedMeter(windowSeconds: 3.0, minSpanSeconds: 0.5)
        var now: UInt64 = 0
        m.reset(total: 0, now: now)
        for _ in 0..<10 {
            m.add(bytes: 64 * 1024)
            now += 100 * ms
            m.record(now: now)
        }
        XCTAssertGreaterThan(m.speed(now: now), 0)
        // 停止写入 4 秒（超过窗口长度）→ 应归零
        now += 4000 * ms
        m.record(now: now)
        XCTAssertEqual(m.speed(now: now), 0, "长时间无数据，速度应归零")
    }

    func testNoSamplesGivesZero() {
        var m = SpeedMeter()
        m.reset(total: 0, now: 0)
        XCTAssertEqual(m.speed(now: 0), 0)
        m.add(bytes: 1024)
        XCTAssertEqual(m.speed(now: 0), 0, "跨度不足 minSpan 时应为 0")
    }
}
