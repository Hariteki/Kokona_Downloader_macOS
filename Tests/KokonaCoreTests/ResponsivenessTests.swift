import XCTest
import Network
@testable import KokonaCore

/// 轮询唤醒、事件补报、限速平分与恢复测试。
final class ResponsivenessTests: XCTestCase {
    private func freePort() -> Int {
        let l = try! NWListener(using: .tcp, on: NWEndpoint.Port(rawValue: 0)!)
        l.newConnectionHandler = { conn in conn.cancel() }
        let sem = DispatchSemaphore(value: 0)
        let box = AtomicBox<Int>(0)
        l.stateUpdateHandler = { st in
            if case .ready = st { box.set(Int(l.port!.rawValue)); sem.signal() }
        }
        l.start(queue: .global())
        _ = sem.wait(timeout: .now() + 3)
        l.cancel()
        return box.get()
    }

    func testLocalTaskChangeWakesPollAndReplaysEventsForLateSubscriber() async throws {
        let workDir = "/tmp/kokona_wake_" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: workDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workDir) }

        let server = try TestFileServer()
        defer { server.dispose() }
        server.addFile("wake.bin", Data(repeating: 0x5A, count: 256 * 1024), chunkBytes: 32 * 1024, chunkDelayMs: 1)

        // pollInterval 远大于等待上界：不唤醒的话事件要等 15s 周期轮询才发出。
        let pollIntervalMs = 15_000
        let wakeTimeout: TimeInterval = 5.0
        var cfg = EngineConfig(aria2Path: try TestAria2.requirePath(), workDir: workDir + "/engine",
                               defaultDownloadDir: workDir, rpcSecret: "wake-rpc")
        cfg.useSegmentProtocol = true
        cfg.rpcPort = freePort()
        cfg.pollIntervalMs = pollIntervalMs
        cfg.btEnabled = false
        cfg.segmentPartsDir = workDir + "/parts"
        let engine = DownloadEngine(config: cfg, store: TaskStore(filePath: workDir + "/tasks.json"))
        defer { Task { await engine.dispose() } }
        try await engine.start()

        let first = try await engine.addTask(NewTaskRequest(urls: [server.url("wake.bin?first")]))
        let buffered = await waitUntil(wakeTimeout) { engine.pendingReplayEventCount > 0 }
        XCTAssertTrue(buffered, "本地任务变更后轮询未被立即唤醒：\(wakeTimeout)s 内未产生待补报事件（pollInterval=\(pollIntervalMs)ms）")

        let events = AtomicBox<[EngineEvent]>([])
        engine.onEvent { e in
            var list = events.get()
            list.append(e)
            events.set(list)
        }
        let replayed = events.get()
        XCTAssertTrue(replayed.contains { $0.kind == .taskChanged && $0.task?.gid == first.gid && $0.isNewTask },
                      "订阅者晚到时应补报新任务事件，实际事件=\(replayed.map { ($0.kind, $0.task?.gid ?? "", $0.isNewTask) })")

        events.set([])
        let started = Date()
        let second = try await engine.addTask(NewTaskRequest(urls: [server.url("wake.bin?second")]))
        let gotSecond = await waitUntil(wakeTimeout) {
            events.get().contains(where: { $0.kind == .taskChanged && $0.task?.gid == second.gid })
        }
        let elapsed = Date().timeIntervalSince(started)
        XCTAssertTrue(gotSecond, "本地任务变更后轮询未被立即唤醒：\(wakeTimeout)s 内未收到事件（pollInterval=\(pollIntervalMs)ms）")
        XCTAssertLessThan(elapsed, wakeTimeout, "唤醒延迟过高: \(elapsed)s（pollInterval=\(pollIntervalMs)ms，上界 \(wakeTimeout)s）")
    }

    private func waitUntil(_ timeout: TimeInterval = 5, _ predicate: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return predicate()
    }

    /// 全局限速按活动任务平分；单任务限速与平分取小；任务暂停/结束后重新分配。
    func testGlobalLimitSharedFairlyAndTaskLimitCombinesWithShare() async throws {
        let workDir = "/tmp/kokona_limit_" + UUID().uuidString
        let dl = workDir + "/dl"
        let parts = workDir + "/parts"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workDir) }

        let server = try TestFileServer()
        defer { server.dispose() }
        server.addFile("slow.bin", Data(repeating: 7, count: 4 * 1024 * 1024), chunkBytes: 32 * 1024, chunkDelayMs: 80)

        let manager = SegmentTaskManager(defaultDir: dl, defaultConnections: 4, maxConcurrent: 3, partsDir: parts)
        defer { Task { await manager.dispose() } }

        let t1 = manager.add("seg-1", taskNumber: 1, req: NewTaskRequest(urls: [server.url("slow.bin?a=1")], directory: dl, connections: 4))
        XCTAssertEqual(t1.gid, "seg-1")
        let active1 = await waitUntil { manager.snapshot().contains { $0.gid == "seg-1" && $0.state == .active } }
        XCTAssertTrue(active1)

        manager.setGlobalLimit(bytesPerSecond: 120_000)
        let t2 = manager.add("seg-2", taskNumber: 2, req: NewTaskRequest(urls: [server.url("slow.bin?a=2")], directory: dl, connections: 4))
        XCTAssertEqual(t2.gid, "seg-2")
        let bothActive = await waitUntil {
            let s = manager.snapshot()
            return s.filter { $0.state == .active }.count == 2
        }
        XCTAssertTrue(bothActive)

        XCTAssertEqual(manager.currentLimit(for: "seg-1"), 60_000, "两个活动任务应平分全局限速")
        XCTAssertEqual(manager.currentLimit(for: "seg-2"), 60_000)

        manager.setTaskLimit("seg-1", bytesPerSecond: 50_000)
        XCTAssertEqual(manager.currentLimit(for: "seg-1"), 50_000)
        XCTAssertEqual(manager.currentLimit(for: "seg-2"), 60_000)
        XCTAssertEqual(manager.snapshot().first { $0.gid == "seg-1" }?.speedLimit, 50_000)

        manager.setTaskLimit("seg-1", bytesPerSecond: 80_000)
        XCTAssertEqual(manager.currentLimit(for: "seg-1"), 60_000)
    }

    /// 起步均分：8 连接时首波直接发 8 段等长 Range，而不是对半切。
    func testInitialSegmentsAreEvenlyPartitionedAcrossConnections() async throws {
        XCTAssertEqual(SegmentHttpDownloader.initialPartCount(totalLength: 4 * 1024 * 1024, maxConnections: 8, minSplitSize: 256 * 1024), 8)
        XCTAssertEqual(SegmentHttpDownloader.initialPartCount(totalLength: 256 * 1024, maxConnections: 8, minSplitSize: 256 * 1024), 1)
        XCTAssertEqual(SegmentHttpDownloader.initialPartCount(totalLength: 0, maxConnections: 8, minSplitSize: 256 * 1024), 1)

        let workDir = "/tmp/kokona_part_" + UUID().uuidString
        let dl = workDir + "/dl"
        let parts = workDir + "/parts"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workDir) }

        let server = try TestFileServer()
        defer { server.dispose() }
        let total = 4 * 1024 * 1024
        let data = Data(repeating: 0x3C, count: total)
        server.addFile("even.bin", data, chunkBytes: 32 * 1024, chunkDelayMs: 4)

        var opts = SegmentDownloadOptions(url: server.url("even.bin"), directory: dl)
        opts.partsDirectory = parts
        opts.partKey = "even-1"
        opts.maxConnections = 8
        opts.minSplitSize = 256 * 1024
        opts.stallTimeout = 15

        let d = SegmentHttpDownloader()
        defer { d.dispose() }
        let result = try await d.download(opts, ct: CancellationToken())
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: result.filePath!)), data)
        XCTAssertGreaterThanOrEqual(server.maxConcurrent, 8, "8 个均分段应全部立即起连（并发爬坡）")

        // 取每段首个 Range，忽略 bytes=0-0 的能力探测
        var firstWave: [String: Int] = [:]
        for h in server.requestHeaders {
            guard let r = h["range"], r.hasPrefix("bytes=") else { continue }
            let body = r.dropFirst("bytes=".count)
            let parts = body.split(separator: "-")
            guard parts.count == 2, let s = Int(parts[0]), let e = Int(parts[1]), e > s else { continue }
            firstWave["\(s)-\(e)"] = e - s + 1
        }
        let desiredPartSize = total / 8
        XCTAssertEqual(firstWave.count, 8, "首个波次应有 8 个分段，实际 \(firstWave.keys.sorted())")
        for (key, size) in firstWave {
            XCTAssertEqual(size, desiredPartSize, "分段 \(key) 大小应均分为 \(desiredPartSize)，实际 \(size)")
        }
        let starts = firstWave.keys.compactMap { Int($0.split(separator: "-").first ?? "") }.sorted()
        XCTAssertEqual(starts, (0..<8).map { $0 * desiredPartSize }, "均分段应首尾相接覆盖整个文件")
    }

    /// 引擎初始化时同步已保存的全局限速，并在活动任务间平分。
    func testEngineInitAppliesSavedGlobalLimitAndSharesAcrossTasks() async throws {
        let workDir = "/tmp/kokona_engine_limit_" + UUID().uuidString
        let dl = workDir + "/dl"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workDir) }

        let server = try TestFileServer()
        defer { server.dispose() }
        server.addFile("slow.bin", Data(repeating: 5, count: 4 * 1024 * 1024), chunkBytes: 32 * 1024, chunkDelayMs: 80)

        var cfg = EngineConfig(aria2Path: try TestAria2.requirePath(), workDir: workDir + "/engine",
                               defaultDownloadDir: dl, rpcSecret: "limit-rpc")
        cfg.useSegmentProtocol = true
        cfg.rpcPort = freePort()
        cfg.pollIntervalMs = 200
        cfg.btEnabled = false
        cfg.globalSpeedLimit = 120_000
        cfg.segmentPartsDir = workDir + "/parts"
        let engine = DownloadEngine(config: cfg, store: TaskStore(filePath: workDir + "/tasks.json"))
        defer { Task { await engine.dispose() } }
        try await engine.start()

        let t1 = try await engine.addTask(NewTaskRequest(urls: [server.url("slow.bin?e=1")], directory: dl, connections: 4))
        let active1 = await waitUntil { engine.currentSpeedLimit(for: t1.gid) == 120_000 }
        XCTAssertTrue(active1, "引擎初始化应同步保存的全局限速，实际 \(String(describing: engine.currentSpeedLimit(for: t1.gid)))")

        let t2 = try await engine.addTask(NewTaskRequest(urls: [server.url("slow.bin?e=2")], directory: dl, connections: 4))
        let shared = await waitUntil {
            engine.currentSpeedLimit(for: t1.gid) == 60_000 && engine.currentSpeedLimit(for: t2.gid) == 60_000
        }
        XCTAssertTrue(shared, "两个活动任务应平分全局限速：t1=\(String(describing: engine.currentSpeedLimit(for: t1.gid))) t2=\(String(describing: engine.currentSpeedLimit(for: t2.gid)))")
    }

    /// 重启恢复后单任务限速仍保留。
    func testRestoreKeepsTaskSpeedLimit() async throws {
        let workDir = "/tmp/kokona_restore_" + UUID().uuidString
        let dl = workDir + "/dl"
        let parts = workDir + "/parts"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: parts, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workDir) }

        // TaskMeta 与断点文件都在，才会被 restore 恢复
        let meta = TaskMeta(gid: "seg-9", taskNumber: 9, name: "restored.bin",
                            urls: ["http://127.0.0.1:1/restored.bin"], addedAt: Date(),
                            isBt: false, dir: dl, speedLimit: 65_536)
        let part = parts + "/seg-9.kdpart"
        try Data(repeating: 0, count: 1024).write(to: URL(fileURLWithPath: part))

        let manager = SegmentTaskManager(defaultDir: dl, defaultConnections: 4, maxConcurrent: 3, partsDir: parts)
        defer { Task { await manager.dispose() } }
        XCTAssertEqual(manager.restore([meta]), 1)
        let snap = manager.snapshot()
        let restored = snap.first { $0.gid == "seg-9" }
        XCTAssertEqual(restored?.state, .paused)
        XCTAssertEqual(restored?.speedLimit, 65_536, "重启后单任务限速应恢复")
        XCTAssertEqual(manager.currentLimit(for: "seg-9"), 65_536)
    }
}
