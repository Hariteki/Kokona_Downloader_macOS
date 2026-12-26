import XCTest
@testable import KokonaCore

/// resume / resumeAll 必须原子认领"启动中"，否则同一 gid 会被并发启动多个 runner、共用 .kdpart，还会绕过 maxConcurrent。
final class SegmentResumeAtomicityTests: XCTestCase {
    private func tempDir(_ tag: String) -> String {
        let dir = NSTemporaryDirectory() + "kokona_c38_\(tag)_" + UUID().uuidString
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir
    }

    private func payload(_ size: Int) -> Data {
        var buf = [UInt8](repeating: 0, count: size)
        for i in 0..<size { buf[i] = UInt8((i * 53 + 17) & 0xFF) }
        return Data(buf)
    }

    /// 轮询等待任务满足条件，超时返回 nil。
    @discardableResult
    private func waitUntil(_ manager: SegmentTaskManager, gid: String, timeoutMs: Int,
                           _ predicate: (DownloadTaskInfo) -> Bool) async -> DownloadTaskInfo? {
        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000)
        while Date() < deadline {
            if let info = manager.get(gid), predicate(info) { return info }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return nil
    }

    /// 跑到有进度后暂停，并给旧 runner 留收尾时间。
    private func pauseAfterProgress(_ manager: SegmentTaskManager, gid: String) async {
        let started = await waitUntil(manager, gid: gid, timeoutMs: 20_000) {
            $0.state == .active && $0.completedLength > 0
        }
        XCTAssertNotNil(started, "\(gid) 没有进入 active 并产生进度")
        _ = manager.pauseAll()
        let paused = await waitUntil(manager, gid: gid, timeoutMs: 10_000) { $0.state == .paused }
        XCTAssertNotNil(paused, "\(gid) 暂停后状态没有落到 paused")
        // 旧 runner 退出前仍持有 .kdpart 句柄，留点收尾时间。
        try? await Task.sleep(nanoseconds: 300_000_000)
    }

    func testConcurrentResumeStartsOnlyOnce() async throws {
        let dir = tempDir("once")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let server = try TestFileServer()
        defer { server.dispose() }

        let content = payload(512 * 1024)
        server.addFile("once.bin", content, chunkBytes: 16 * 1024, chunkDelayMs: 40)

        let manager = SegmentTaskManager(defaultDir: dir, defaultConnections: 1, maxConcurrent: 2, partsDir: dir)
        let gid = "seg-c38-once"
        let req = NewTaskRequest(urls: [server.url("once.bin")], directory: dir, connections: 1)
        _ = manager.add(gid, taskNumber: 1, req: req)

        await pauseAfterProgress(manager, gid: gid)

        let startedCount = await withTaskGroup(of: Int.self) { group -> Int in
            for _ in 0..<5 {
                group.addTask { await manager.resume(gid, req: req) ? 1 : 0 }
            }
            var n = 0
            for await ok in group { n += ok }
            return n
        }

        let finished = await waitUntil(manager, gid: gid, timeoutMs: 60_000) { $0.state == .completed }
        let filePath = finished?.filePath ?? manager.get(gid)?.filePath ?? (dir + "/once.bin")
        let bytes = try? Data(contentsOf: URL(fileURLWithPath: filePath))
        _ = manager.pauseAll()
        await manager.dispose()

        XCTAssertEqual(startedCount, 1, "同一 gid 的并发 resume 只应有一次真正启动（实测 \(startedCount) 次）")
        XCTAssertEqual(finished?.state, .completed, "并发 resume 之后任务没有完成")
        XCTAssertEqual(bytes, content, "并发 resume 之后目标文件字节应与源文件一致")
    }

    /// resumeAll 同样受 maxConcurrent 约束，容量不足的任务保持 waiting/paused。
    func testResumeAllRespectsMaxConcurrent() async throws {
        let dir = tempDir("all")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let server = try TestFileServer()
        defer { server.dispose() }

        let contentA = payload(512 * 1024)
        let contentB = payload(384 * 1024)
        server.addFile("all-a.bin", contentA, chunkBytes: 16 * 1024, chunkDelayMs: 40)
        server.addFile("all-b.bin", contentB, chunkBytes: 16 * 1024, chunkDelayMs: 40)

        let manager = SegmentTaskManager(defaultDir: dir, defaultConnections: 1, maxConcurrent: 1, partsDir: dir)
        let gidA = "seg-c38-all-a"
        let gidB = "seg-c38-all-b"
        _ = manager.add(gidA, taskNumber: 1,
                        req: NewTaskRequest(urls: [server.url("all-a.bin")], directory: dir, connections: 1))
        _ = manager.add(gidB, taskNumber: 2,
                        req: NewTaskRequest(urls: [server.url("all-b.bin")], directory: dir, connections: 1))

        await pauseAfterProgress(manager, gid: gidA)
        _ = await waitUntil(manager, gid: gidB, timeoutMs: 10_000) { $0.state == .paused }

        let started = await manager.resumeAll()
        // resumeAll 返回时只能有 1 个 active。
        let statesAfterResumeAll = manager.snapshot().map { $0.state }

        var peak = 0
        let begin = Date()
        while Date().timeIntervalSince(begin) < 2.0 {
            let active = manager.snapshot().reduce(0) { $0 + ($1.state == .active ? 1 : 0) }
            if active > peak { peak = active }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        _ = manager.pauseAll()
        await manager.dispose()

        XCTAssertLessThanOrEqual(peak, 1, "maxConcurrent = 1 时 resumeAll 期间 active 峰值不应超过 1（实测 \(peak)）")
        XCTAssertEqual(started, 1, "resumeAll 容量不足时只应启动 1 个（实测 \(started) 个）")
        XCTAssertEqual(statesAfterResumeAll.filter { $0 == .active }.count, 1,
                       "resumeAll 返回时应有且只有 1 个 active，实际状态：\(statesAfterResumeAll)")
        XCTAssertTrue(statesAfterResumeAll.contains(.waiting) || statesAfterResumeAll.contains(.paused),
                      "未启动的任务应处于 waiting/paused，实际状态：\(statesAfterResumeAll)")
    }

    func testResumeAndResumeAllTogetherStartOnce() async throws {
        let rounds = 3
        let content = payload(256 * 1024)
        let server = try TestFileServer()
        defer { server.dispose() }
        for i in 0..<rounds {
            server.addFile("both\(i).bin", content, chunkBytes: 8 * 1024, chunkDelayMs: 30)
        }

        for i in 0..<rounds {
            let dir = tempDir("both\(i)")
            defer { try? FileManager.default.removeItem(atPath: dir) }
            let manager = SegmentTaskManager(defaultDir: dir, defaultConnections: 1, maxConcurrent: 2, partsDir: dir)
            let gid = "seg-c38-both-\(i)"
            let req = NewTaskRequest(urls: [server.url("both\(i).bin")], directory: dir, connections: 1)
            _ = manager.add(gid, taskNumber: Int64(i + 1), req: req)

            await pauseAfterProgress(manager, gid: gid)

            let startedCount = await withTaskGroup(of: Int.self) { group -> Int in
                group.addTask { await manager.resume(gid, req: req) ? 1 : 0 }
                group.addTask { await manager.resumeAll() }
                var n = 0
                for await k in group { n += k }
                return n
            }

            let finished = await waitUntil(manager, gid: gid, timeoutMs: 60_000) { $0.state == .completed }
            let filePath = finished?.filePath ?? manager.get(gid)?.filePath ?? (dir + "/both\(i).bin")
            let bytes = try? Data(contentsOf: URL(fileURLWithPath: filePath))
            await manager.dispose()

            XCTAssertEqual(startedCount, 1, "第 \(i) 轮：resume 与 resumeAll 并发时只应启动一次（实测 \(startedCount) 次）")
            XCTAssertEqual(finished?.state, .completed, "第 \(i) 轮：任务没有完成")
            XCTAssertEqual(bytes, content, "第 \(i) 轮：目标文件字节应与源文件一致")
        }
    }
}
