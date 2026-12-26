import XCTest
@testable import KokonaCore

/// 轮询与手动刷新并发时，快照刷新必须按发起顺序串行 fetch+apply，旧快照不得晚于新快照应用；关闭后不再应用。
final class SnapshotRefreshCoordinatorTests: XCTestCase {
    private final class AsyncGate: @unchecked Sendable {
        private let lock = NSLock()
        private var continuations: [CheckedContinuation<Void, Never>] = []
        private var open = false

        func wait() async {
            await withCheckedContinuation { cont in
                lock.lock()
                if open {
                    lock.unlock()
                    cont.resume()
                } else {
                    continuations.append(cont)
                    lock.unlock()
                }
            }
        }

        func openGate() {
            lock.lock()
            open = true
            let pending = continuations
            continuations.removeAll()
            lock.unlock()
            for cont in pending { cont.resume() }
        }
    }

    private final class EventLog: @unchecked Sendable {
        private let lock = NSLock()
        private var events: [String] = []
        private var state: String = "initial"

        func append(_ event: String) {
            lock.lock()
            events.append(event)
            lock.unlock()
        }

        func setState(_ newState: String) {
            lock.lock()
            state = newState
            lock.unlock()
        }

        func contains(_ event: String) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            return events.contains(event)
        }

        func snapshot() -> (events: [String], state: String) {
            lock.lock()
            defer { lock.unlock() }
            return (events, state)
        }
    }

    private func waitUntil(_ condition: @escaping @Sendable () -> Bool,
                           timeout: TimeInterval) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return condition()
    }

    /// 旧刷新 fetch 慢、新刷新快：旧快照不得晚于新快照应用，最终是新快照。
    func testSlowEarlierRefreshCannotApplyAfterLaterRefresh() async {
        let coordinator = SnapshotRefreshCoordinator()
        let log = EventLog()
        let firstGate = AsyncGate()

        // 旧刷新：发起早、读到旧状态，apply 被卡住
        let first = coordinator.enqueue {
            log.append("fetch1-start")
            await firstGate.wait()
            log.append("apply1:active")
            log.setState("active")
        }
        let started = await waitUntil({ log.contains("fetch1-start") }, timeout: 1)
        XCTAssertTrue(started, "第一轮刷新应已开始")

        let second = coordinator.enqueue {
            log.append("fetch2-start")
            log.append("apply2:completed")
            log.setState("completed")
        }

        // 串行实现下第二轮不会开始；不串行的话旧实现会在此窗口先应用
        _ = await waitUntil({ log.contains("fetch2-start") }, timeout: 0.15)
        firstGate.openGate()

        await first.value
        await second.value

        let snap = log.snapshot()
        XCTAssertEqual(snap.events,
                       ["fetch1-start", "apply1:active", "fetch2-start", "apply2:completed"],
                       "apply 顺序必须与发起顺序一致，旧快照不能晚于新快照应用")
        XCTAssertEqual(snap.state, "completed", "最终状态必须是新快照，不得回退为旧状态")
    }

    func testAwaitingRefreshWaitsForEarlierAndOwnApply() async {
        let coordinator = SnapshotRefreshCoordinator()
        let log = EventLog()
        let firstGate = AsyncGate()

        let first = coordinator.enqueue {
            log.append("start1")
            await firstGate.wait()
            log.append("apply1")
        }
        let started = await waitUntil({ log.contains("start1") }, timeout: 1)
        XCTAssertTrue(started, "第一轮刷新应已开始")

        let second = coordinator.enqueue {
            log.append("apply2")
        }

        let waiter = Task {
            await second.value
            log.append("second-returned")
        }

        let returnedEarly = await waitUntil({ log.contains("second-returned") }, timeout: 0.15)
        XCTAssertFalse(returnedEarly, "前序刷新未完成时，后续刷新不得提前返回")
        XCTAssertFalse(log.contains("apply2"), "前序刷新未完成前不得开始本轮 apply")

        firstGate.openGate()
        await first.value
        await waiter.value

        let snap = log.snapshot()
        XCTAssertEqual(snap.events, ["start1", "apply1", "apply2", "second-returned"],
                       "后续刷新必须在前序刷新结束、自身 apply 完成后才返回")
    }

    func testCloseSkipsQueuedAndGuardsInFlightApply() async {
        let coordinator = SnapshotRefreshCoordinator()
        let log = EventLog()
        let gate = AsyncGate()

        let inFlight = coordinator.enqueue {
            log.append("in-flight-start")
            await gate.wait()
            if !coordinator.isClosed {
                log.append("stale-apply")
            }
        }
        let started = await waitUntil({ log.contains("in-flight-start") }, timeout: 1)
        XCTAssertTrue(started, "在途刷新应已开始")

        let queued = coordinator.enqueue {
            log.append("queued-ran")
        }
        coordinator.close()
        XCTAssertTrue(coordinator.isClosed)

        let afterClose = coordinator.enqueue {
            log.append("after-close-ran")
        }
        gate.openGate()

        await inFlight.value
        await queued.value
        await afterClose.value

        XCTAssertFalse(log.contains("stale-apply"), "关闭后不得继续应用在途旧快照")
        XCTAssertFalse(log.contains("queued-ran"), "关闭后尚未开始的已排入刷新必须跳过")
        XCTAssertFalse(log.contains("after-close-ran"), "关闭后新排入的刷新必须跳过")
    }
}
