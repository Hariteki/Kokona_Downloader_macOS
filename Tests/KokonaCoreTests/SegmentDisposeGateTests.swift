import XCTest
@testable import KokonaCore

/// dispose 测试：销毁期间有闸门阻断新任务，返回前所有 runner 已退出，不再写盘。
final class SegmentDisposeGateTests: XCTestCase {
    private final class InfoBox: @unchecked Sendable {
        var info: DownloadTaskInfo?
    }

    private func tempDir(_ tag: String) -> String {
        let dir = NSTemporaryDirectory() + "kokona_c39_\(tag)_" + UUID().uuidString
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir
    }

    private func payload(_ size: Int) -> Data {
        var buf = [UInt8](repeating: 0, count: size)
        for i in 0..<size { buf[i] = UInt8((i * 53 + 17) & 0xFF) }
        return Data(buf)
    }

    /// 轮询等待任务信息满足条件，超时返回 nil。
    private func waitUntil(_ manager: SegmentTaskManager, gid: String, timeoutMs: Int,
                           _ predicate: (DownloadTaskInfo) -> Bool) async -> DownloadTaskInfo? {
        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000)
        while Date() < deadline {
            if let info = manager.get(gid), predicate(info) { return info }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return nil
    }

    /// 目录指纹（路径+大小+修改时间），用来判断 dispose 后是否还有写入。
    private func diskFingerprint(_ dir: String) -> String {
        let fm = FileManager.default
        guard let en = fm.enumerator(atPath: dir) else { return "" }
        var rows: [String] = []
        for case let rel as String in en {
            let full = dir + "/" + rel
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: full, isDirectory: &isDir), !isDir.boolValue else { continue }
            let attrs = try? fm.attributesOfItem(atPath: full)
            let size = (attrs?[.size] as? Int64) ?? 0
            let mtime = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            rows.append("\(rel)|\(size)|\(String(format: "%.3f", mtime))")
        }
        return rows.sorted().joined(separator: "\n")
    }

    /// dispose 期间不补位，返回后不再有 runner 启动或写盘。
    func testDisposeReturnsAfterAllRunnersExitAndNoNewStarts() async throws {
        let dir = tempDir("a")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let server = try TestFileServer()
        defer { server.dispose() }

        let content = payload(1024 * 1024)
        let runningNames = (0..<3).map { "run\($0).bin" }
        let queuedNames = (0..<2).map { "queue\($0).bin" }
        for n in runningNames + queuedNames {
            server.addFile(n, content, chunkBytes: 16 * 1024, chunkDelayMs: 20)
        }

        let manager = SegmentTaskManager(defaultDir: dir, defaultConnections: 1, maxConcurrent: 3, partsDir: dir)
        for (i, n) in runningNames.enumerated() {
            _ = manager.add("seg-c39-run-\(i)", taskNumber: Int64(i + 1),
                            req: NewTaskRequest(urls: [server.url(n)], directory: dir, connections: 1))
        }
        for i in 0..<runningNames.count {
            let info = await waitUntil(manager, gid: "seg-c39-run-\(i)", timeoutMs: 30_000) {
                $0.state == .active && $0.completedLength > 0
            }
            XCTAssertNotNil(info, "运行组任务 \(i) 没有进入 active 并产生进度")
        }

        for (i, n) in queuedNames.enumerated() {
            let info = manager.add("seg-c39-queue-\(i)", taskNumber: Int64(100 + i),
                                   req: NewTaskRequest(urls: [server.url(n)], directory: dir, connections: 1))
            XCTAssertEqual(info.state, .waiting, "排队任务 \(i) 应处于 waiting")
            XCTAssertEqual(server.requestCount(for: n), 0, "排队任务 \(i) 在 dispose 之前不应产生请求")
        }

        await manager.dispose()

        XCTAssertTrue(manager.snapshot().isEmpty, "dispose 返回后任务池应为空")
        let queuedCountsAtReturn = queuedNames.map { server.requestCount(for: $0) }
        let diskAtReturn = diskFingerprint(dir)
        try? await Task.sleep(nanoseconds: 300_000_000)
        let queuedCountsLater = queuedNames.map { server.requestCount(for: $0) }
        let diskLater = diskFingerprint(dir)

        XCTAssertEqual(queuedCountsAtReturn, [0, 0],
                       "dispose 期间不应补位启动排队任务（请求次数 \(queuedCountsAtReturn)）")
        XCTAssertEqual(queuedCountsLater, queuedCountsAtReturn,
                       "dispose 返回后不应再有新请求（\(queuedCountsAtReturn) → \(queuedCountsLater)）")
        XCTAssertEqual(diskLater, diskAtReturn, "dispose 返回后 300ms 内临时目录不应再有写入")
    }

    /// dispose 期间 add 不启动下载：仍返回 info，状态为 paused。
    func testAddDuringDisposeDoesNotStart() async throws {
        let dir = tempDir("b")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let server = try TestFileServer()
        defer { server.dispose() }

        let content = payload(1024 * 1024)
        server.addFile("busy.bin", content, chunkBytes: 16 * 1024, chunkDelayMs: 20)
        server.addFile("late.bin", content, chunkBytes: 16 * 1024, chunkDelayMs: 20)

        let manager = SegmentTaskManager(defaultDir: dir, defaultConnections: 1, maxConcurrent: 2, partsDir: dir)
        let busyGid = "seg-c39-busy"
        _ = manager.add(busyGid, taskNumber: 1,
                        req: NewTaskRequest(urls: [server.url("busy.bin")], directory: dir, connections: 1))
        let running = await waitUntil(manager, gid: busyGid, timeoutMs: 30_000) {
            $0.state == .active && $0.completedLength > 0
        }
        XCTAssertNotNil(running, "busy 任务没有进入 active 并产生进度")

        let lateGid = "seg-c39-late"
        let lateReq = NewTaskRequest(urls: [server.url("late.bin")], directory: dir, connections: 1)
        let box = InfoBox()

        await withTaskGroup(of: Void.self) { group in
            group.addTask { await manager.dispose() }
            group.addTask {
                // 等到 busy 落回 paused（dispose 已过闸门）或任务池已清空再 add，确保 add 落在 dispose 期间或之后
                let deadline = Date().addingTimeInterval(30)
                while Date() < deadline {
                    if let info = manager.get(busyGid) {
                        if info.state == .paused { break }
                    } else {
                        break
                    }
                    try? await Task.sleep(nanoseconds: 1_000_000)
                }
                box.info = manager.add(lateGid, taskNumber: 2, req: lateReq)
            }
        }

        try? await Task.sleep(nanoseconds: 300_000_000)
        let info = box.info
        XCTAssertNotNil(info, "dispose 期间调用 add 仍应返回任务信息")
        XCTAssertEqual(info?.state, .paused,
                       "dispose 期间 add 的任务状态应为 paused，实际 \(String(describing: info?.state))")
        XCTAssertEqual(server.requestCount(for: "late.bin"), 0,
                       "dispose 期间/之后 add 的任务不应产生任何网络请求")
        XCTAssertFalse(diskFingerprint(dir).contains(lateGid),
                       "dispose 期间/之后 add 的任务不应产生任何断点写入")
        if let left = manager.snapshot().first(where: { $0.gid == lateGid }) {
            XCTAssertEqual(left.state, .paused, "残留条目必须处于 paused，实际 \(left.state)")
        }
    }
}
