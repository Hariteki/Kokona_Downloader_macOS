import XCTest
@testable import KokonaCore

/// 冷启动时系统打开的磁力链接不得丢失，也不能因未就绪或重复到达而误展示、重复确认。
final class OpenURLHandoffTests: XCTestCase {
    private let magnetA = URL(string: "magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567&dn=a")!
    private let magnetB = URL(string: "magnet:?xt=urn:btih:89abcdef0123456789abcdef0123456789abcdef&dn=b")!
    private let magnetC = URL(string: "magnet:?xt=urn:btih:abcdef0123456789abcdef0123456789abcdef01&dn=c")!

    // MARK: - AppDelegate URL 转发缓存

    @MainActor
    func testColdStartURLsAreBufferedBeforeAttachAndReplayedInOrderOnce() {
        let relay = OpenURLRelay()
        var received: [URL] = []

        relay.receive(magnetA)
        relay.receive(magnetB)
        XCTAssertEqual(relay.pendingCount, 2, "state 注入前到达的 URL 应被缓存，不得丢弃")

        relay.attach { received.append($0) }
        XCTAssertEqual(received, [magnetA, magnetB], "attach 后应按到达顺序重放全部缓存 URL")
        XCTAssertEqual(relay.pendingCount, 0, "重放后缓存必须清空")

        relay.attach { received.append($0) }
        XCTAssertEqual(received, [magnetA, magnetB], "重复 attach 不得重复重放已清空的缓存")

        relay.receive(magnetC)
        XCTAssertEqual(received, [magnetA, magnetB, magnetC], "attach 后到达的 URL 应直接转发")
        XCTAssertEqual(relay.pendingCount, 0, "已转发 URL 不应再次进入缓存")
    }

    // MARK: - AppState 磁力确认闸门

    /// 未就绪时暂存磁力，就绪后只展示一次。
    func testMagnetBeforeHostReadyIsBufferedAndPresentedOnceWhenReady() {
        let gate = MagnetConfirmationGate()
        let magnet = magnetA.absoluteString

        XCTAssertNil(gate.receive(magnet), "host 未就绪时不得直接展示确认窗")
        XCTAssertFalse(gate.isReady)
        XCTAssertEqual(gate.pendingMagnets, [magnet], "未就绪时收到的磁力应被暂存")
        XCTAssertNil(gate.receive(magnet), "暂存期间重复到达的同一磁力不得重复暂存")
        XCTAssertEqual(gate.pendingMagnets, [magnet])

        XCTAssertEqual(gate.markReady()?.magnet, magnet, "host 就绪后应展示暂存的磁力确认窗")
        XCTAssertTrue(gate.isReady)
        XCTAssertTrue(gate.pendingMagnets.isEmpty, "展示后暂存区应清空")
        XCTAssertEqual(gate.activeMagnet, magnet)
        XCTAssertNil(gate.receive(magnet), "同一磁力确认窗未结束前重复到达不得再次触发确认")
        XCTAssertNil(gate.markReady(), "重复 markReady 不得再次展示已展示的磁力")
    }

    func testMagnetAfterHostReadyIsForwardedDirectly() {
        let gate = MagnetConfirmationGate()
        let magnet = magnetA.absoluteString

        XCTAssertNil(gate.markReady())
        XCTAssertEqual(gate.receive(magnet)?.magnet, magnet, "host 就绪后收到的磁力应直接展示")
        XCTAssertNil(gate.receive(magnet), "确认窗未结束前重复到达不得重复确认")
        XCTAssertNil(gate.finishActive(), "无后续暂存磁力时结束当前确认不应产生新展示")
        XCTAssertNil(gate.activeMagnet)
        XCTAssertEqual(gate.receive(magnet)?.magnet, magnet, "当前确认结束后同一磁力可再次发起确认")
    }

    func testMagnetKeepsDirectoryAndSpeedThroughQueueAndIgnoresDuplicateOptions() {
        let gate = MagnetConfirmationGate()
        let a = magnetA.absoluteString
        let b = magnetB.absoluteString
        XCTAssertNil(gate.receive(a, directory: "/one", speedLimit: 524288))
        XCTAssertNil(gate.receive(b, directory: "/two", speedLimit: 1048576))
        XCTAssertNil(gate.receive(b, directory: "/duplicate", speedLimit: 2))
        let first = gate.markReady()
        XCTAssertEqual(first?.directory, "/one")
        XCTAssertEqual(first?.speedLimit, 524288)
        let second = gate.finishActive()
        XCTAssertEqual(second?.directory, "/two")
        XCTAssertEqual(second?.speedLimit, 1048576)
        XCTAssertNil(gate.finishActive())
        XCTAssertEqual(gate.receive(a)?.speedLimit, 0, "外部链接不能继承同一磁力上次的限速")
    }

    /// host 启动失败时保留暂存磁力，下次启动成功再展示。
    func testHostStartFailureRetainsPendingMagnetUntilNextReady() {
        let gate = MagnetConfirmationGate()
        let magnet = magnetA.absoluteString

        XCTAssertNil(gate.receive(magnet))
        gate.markNotReady()
        XCTAssertFalse(gate.isReady)
        XCTAssertEqual(gate.pendingMagnets, [magnet], "启动失败不得丢弃已暂存的磁力")
        XCTAssertNil(gate.receive(magnet), "启动失败后仍应暂存且不重复")
        XCTAssertEqual(gate.pendingMagnets, [magnet])

        XCTAssertEqual(gate.markReady()?.magnet, magnet, "后续启动成功后应展示此前保留的磁力")
        XCTAssertTrue(gate.pendingMagnets.isEmpty)
    }

    func testMultiplePendingMagnetsPresentedInArrivalOrder() {
        let gate = MagnetConfirmationGate()
        let a = magnetA.absoluteString
        let b = magnetB.absoluteString

        XCTAssertNil(gate.receive(a))
        XCTAssertNil(gate.receive(b))
        XCTAssertNil(gate.receive(a), "暂存区内的重复磁力不得重复加入")
        XCTAssertEqual(gate.pendingMagnets, [a, b])

        XCTAssertEqual(gate.markReady()?.magnet, a, "就绪后先展示最早到达的磁力")
        XCTAssertEqual(gate.pendingMagnets, [b])
        XCTAssertEqual(gate.finishActive()?.magnet, b, "当前确认结束后展示下一个暂存磁力")
        XCTAssertNil(gate.finishActive(), "全部展示完毕后不再产生新展示")
        XCTAssertTrue(gate.pendingMagnets.isEmpty)
    }

    /// 展示 A 时又收到 B：B 排队，确认 A 后自动展示 B。
    func testMagnetArrivingWhileAnotherIsActiveIsQueuedNotDropped() {
        let gate = MagnetConfirmationGate()
        let a = magnetA.absoluteString
        let b = magnetB.absoluteString
        let c = magnetC.absoluteString

        XCTAssertNil(gate.markReady())
        XCTAssertEqual(gate.receive(a)?.magnet, a, "首个磁力应立即展示")
        XCTAssertNil(gate.receive(b), "A 正在确认时 B 不得直接覆盖展示")
        XCTAssertNil(gate.receive(c), "A 正在确认时 C 应进入暂存")
        XCTAssertEqual(gate.pendingMagnets, [b, c], "B、C 应按到达顺序暂存")
        XCTAssertEqual(gate.activeMagnet, a, "当前活动磁力仍应是 A")

        XCTAssertEqual(gate.finishActive()?.magnet, b, "确认 A 后应展示排队中的 B")
        XCTAssertEqual(gate.activeMagnet, b)
        XCTAssertEqual(gate.finishActive()?.magnet, c, "确认 B 后应展示排队中的 C")
        XCTAssertNil(gate.finishActive(), "全部展示完毕后不再产生新展示")
    }

    @MainActor
    func testReplayAndSwiftUIOnOpenURLRaceDoesNotDoubleConfirm() {
        let relay = OpenURLRelay()
        let gate = MagnetConfirmationGate()
        let magnet = magnetA.absoluteString
        var presented: [String] = []

        let deliver: (URL) -> Void = { url in
            guard url.scheme?.lowercased() == "magnet" else { return }
            if let request = gate.receive(url.absoluteString) {
                presented.append(request.magnet)
            }
        }

        // 冷启动：delegate 先收到并缓存，SwiftUI onOpenURL 也在就绪前到达。
        relay.receive(magnetA)
        deliver(magnetA)
        relay.attach { deliver($0) }
        XCTAssertTrue(presented.isEmpty, "host 未就绪前任何来源都不得展示确认窗")
        XCTAssertEqual(gate.pendingMagnets, [magnet])

        if let first = gate.markReady() { presented.append(first.magnet) }
        // 迟到的重复 onOpenURL 不得再次确认。
        deliver(magnetA)

        XCTAssertEqual(presented, [magnet], "同一磁力只应确认一次")
        XCTAssertEqual(relay.pendingCount, 0)
        XCTAssertTrue(gate.pendingMagnets.isEmpty)
    }
}
