import XCTest
@testable import KokonaCore

/// 并发上限测试：判定与占位必须在同一临界区，不能超发。
final class SegmentConcurrencyLimitTests: XCTestCase {
    private func tempDir(_ tag: String) -> String {
        let dir = NSTemporaryDirectory() + "kokona_c37_\(tag)_" + UUID().uuidString
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir
    }

    private func payload(_ size: Int) -> Data {
        var buf = [UInt8](repeating: 0, count: size)
        for i in 0..<size { buf[i] = UInt8((i * 37 + 11) & 0xFF) }
        return Data(buf)
    }

    /// 每 10ms 采样一次，返回 active 任务数峰值。
    private func peakActive(_ manager: SegmentTaskManager, seconds: Double) async -> Int {
        var peak = 0
        let start = Date()
        while Date().timeIntervalSince(start) < seconds {
            let active = manager.snapshot().reduce(0) { $0 + ($1.state == .active ? 1 : 0) }
            if active > peak { peak = active }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return peak
    }

    /// 并发 add：判定通过到 start 置 active 之间的窗口不能读到陈旧计数。
    func testConcurrentAddNeverExceedsMaxConcurrent() async throws {
        let dir = tempDir("add")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let server = try TestFileServer()
        defer { server.dispose() }

        let count = 8
        let data = payload(512 * 1024)
        for i in 0..<count {
            // 每个任务跑满约 0.6 秒，确保超发能被采到
            server.addFile("add\(i).bin", data, chunkBytes: 32 * 1024, chunkDelayMs: 40)
        }

        let manager = SegmentTaskManager(defaultDir: dir, defaultConnections: 1, maxConcurrent: 1, partsDir: dir)

        DispatchQueue.concurrentPerform(iterations: count) { i in
            _ = manager.add("seg-c37-add-\(i)", taskNumber: Int64(i + 1),
                            req: NewTaskRequest(urls: [server.url("add\(i).bin")],
                                                directory: dir, connections: 1))
        }

        let peak = await peakActive(manager, seconds: 1.5)
        _ = manager.pauseAll()
        await manager.dispose()
        XCTAssertLessThanOrEqual(peak, 1, "maxConcurrent = 1 时同时 active 的任务数不应超过 1（实测峰值 \(peak)）")
    }

        /// 暂停 A 后立刻恢复、B 在排队时，A/B 也不能同时 active。
    func testPauseThenImmediateResumeWithQueuedTaskNeverExceedsMaxConcurrent() async throws {
        let dir = tempDir("pause-resume")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let server = try TestFileServer()
        defer { server.dispose() }

        server.addFile("a.bin", payload(2 * 1024 * 1024), chunkBytes: 16 * 1024, chunkDelayMs: 30)
        server.addFile("b.bin", payload(1024 * 1024), chunkBytes: 16 * 1024, chunkDelayMs: 30)

        let manager = SegmentTaskManager(defaultDir: dir, defaultConnections: 1, maxConcurrent: 1, partsDir: dir)
        let gidA = "seg-c37-pause-a"
        let gidB = "seg-c37-pause-b"
        let reqA = NewTaskRequest(urls: [server.url("a.bin")], directory: dir, connections: 1)
        _ = manager.add(gidA, taskNumber: 1, req: reqA)
        _ = manager.add(gidB, taskNumber: 2,
                        req: NewTaskRequest(urls: [server.url("b.bin")], directory: dir, connections: 1))

        let deadline = Date().addingTimeInterval(20)
        var started = false
        while Date() < deadline {
            if let info = manager.get(gidA), info.state == .active, info.completedLength > 0 {
                started = true
                break
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(started, "A 未进入 active 并产生进度")

        manager.pause(gidA)
        let resumeTask = Task { await manager.resume(gidA, req: reqA) }
        let peak = await peakActive(manager, seconds: 1.5)
        let resumed = await resumeTask.value
        _ = manager.pauseAll()
        await manager.dispose()

        XCTAssertTrue(resumed, "A 的恢复应成功")
        XCTAssertLessThanOrEqual(peak, 1,
                                 "maxConcurrent = 1 时暂停后立刻恢复不得与排队任务同时 active（实测峰值 \(peak)）")
    }

    /// pumpQueue 补位：多个任务同时结束时不能各自超额启动。
    func testPumpQueueNeverExceedsMaxConcurrent() async throws {
        let server = try TestFileServer()
        defer { server.dispose() }

        let fast = payload(256 * 1024)
        let slow = payload(1024 * 1024)
        let rounds = 20
        for round in 0..<rounds {
            for i in 0..<2 {
                server.addFile("r\(round)-fast\(i).bin", fast, chunkBytes: 64 * 1024)
            }
            for i in 0..<4 {
                server.addFile("r\(round)-queued\(i).bin", slow, chunkBytes: 32 * 1024, chunkDelayMs: 50)
            }
        }

        var peak = 0
        for round in 0..<rounds {
            let dir = tempDir("pump\(round)")
            let manager = SegmentTaskManager(defaultDir: dir, defaultConnections: 1, maxConcurrent: 2, partsDir: dir)
            // 两个任务同时起跑并很快结束，几乎同时触发 pumpQueue
            DispatchQueue.concurrentPerform(iterations: 2) { i in
                _ = manager.add("seg-c37-pump-\(round)-\(i)", taskNumber: Int64(i + 1),
                                req: NewTaskRequest(urls: [server.url("r\(round)-fast\(i).bin")],
                                                    directory: dir, connections: 1))
            }
            for i in 0..<4 {
                _ = manager.add("seg-c37-queued-\(round)-\(i)", taskNumber: Int64(i + 3),
                                req: NewTaskRequest(urls: [server.url("r\(round)-queued\(i).bin")],
                                                    directory: dir, connections: 1))
            }
            let p = await peakActive(manager, seconds: 0.25)
            if p > peak { peak = p }
            _ = manager.pauseAll()
            await manager.dispose()
            try? FileManager.default.removeItem(atPath: dir)
        }
        XCTAssertLessThanOrEqual(peak, 2, "maxConcurrent = 2 时同时 active 的任务数不应超过 2（实测峰值 \(peak)）")
    }
}
