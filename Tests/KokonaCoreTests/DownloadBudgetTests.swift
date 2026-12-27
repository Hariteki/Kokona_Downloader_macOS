import XCTest
import Network
@testable import KokonaCore

final class DownloadBudgetTests: XCTestCase {
    func testBudgetSplitsByRunningCountAndNeverRoundsToUnlimited() {
        var budget = DownloadBudget(concurrent: 5, bytesPerSecond: 120_000)
        XCTAssertEqual(budget.segmentSlots, 5)
        XCTAssertEqual(budget.allocation(segmentActive: 2).perSegment, 60_000)
        budget.ariaActive = 2
        XCTAssertEqual(budget.segmentSlots, 3)
        XCTAssertEqual(budget.allocation(segmentActive: 0).aria.bytesPerSecond, 120_000)
        let mixed = budget.allocation(segmentActive: 1)
        XCTAssertEqual(mixed.perSegment, 40_000)
        XCTAssertEqual(mixed.aria, .init(concurrent: 4, bytesPerSecond: 80_000))

        budget.concurrent = 1
        XCTAssertEqual(budget.segmentSlots, 0)
        XCTAssertEqual(budget.allocation(segmentActive: 1).aria.bytesPerSecond, 120_000)
        budget.concurrent = 4
        budget.bytesPerSecond = 1
        let small = budget.allocation(segmentActive: 2)
        XCTAssertEqual(small.aria, .init(concurrent: 2, bytesPerSecond: 1))
        XCTAssertEqual(small.perSegment, 1)
        budget.bytesPerSecond = 0
        XCTAssertEqual(budget.allocation(segmentActive: 1).aria.bytesPerSecond, 0)
        XCTAssertEqual(budget.allocation(segmentActive: 1).perSegment, 0)
        budget.bytesPerSecond = .max
        let large = budget.allocation(segmentActive: 1)
        XCTAssertEqual(large.perSegment + large.aria.bytesPerSecond, .max)
    }

    private func wait(_ reason: String, until predicate: () async throws -> Bool) async throws {
        let end = Date().addingTimeInterval(8)
        while Date() < end {
            if try await predicate() { return }
            try await Task.sleep(nanoseconds: 30_000_000)
        }
        throw KokonaError.io(reason)
    }

    private func makeDir() throws -> String {
        let path = NSTemporaryDirectory() + "kokona_budget_" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        return path
    }

    func testPartialMulticallIsNotAnEmptyAriaQueue() async throws {
        let server = try TestFileServer()
        defer { server.dispose() }
        let rpc = Aria2RpcClient(port: server.port, secret: "test")
        defer { rpc.dispose() }
        func respond(_ result: String) {
            server.addFile("jsonrpc", Data(#"{"result":\#(result)}"#.utf8))
        }
        respond("[[[]],[[]],[[]]]")
        let empty = try await rpc.tellAll()
        XCTAssertTrue(empty.active.isEmpty)
        for result in [#"[{"code":1,"message":"fault"},[[]],[[]]]"#, "[[],[[]],[[]]]", "[[[]],[[]]]"] {
            respond(result)
            do {
                _ = try await rpc.tellAll()
                XCTFail("不能把不完整快照当作没有活动任务")
            } catch KokonaError.http { }
        }
    }

    func testOnlyConfirmedAriaLimitsAreCached() async throws {
        let server = try TestFileServer()
        defer { server.dispose() }
        let rpc = Aria2RpcClient(port: server.port, secret: "test")
        defer { rpc.dispose() }
        let pool = SegmentTaskManager(defaultDir: NSTemporaryDirectory(), defaultConnections: 1)
        let writer = AriaBudgetWriter()
        server.addFile("jsonrpc", Data(#"{"result":"OK"}"#.utf8))
        await writer.sync(pool, client: rpc)
        await writer.sync(pool, client: rpc)
        XCTAssertEqual(server.requestCount(for: "jsonrpc"), 1)

        pool.setGlobalLimit(bytesPerSecond: 200_000)
        server.addFile("jsonrpc", Data(#"{"error":{"code":1,"message":"fault"}}"#.utf8))
        await writer.sync(pool, client: rpc)
        XCTAssertEqual(server.requestCount(for: "jsonrpc"), 2)
        server.addFile("jsonrpc", Data(#"{"result":"OK"}"#.utf8))
        pool.setGlobalLimit(bytesPerSecond: 0)
        await writer.sync(pool, client: rpc)
        XCTAssertEqual(server.requestCount(for: "jsonrpc"), 3)
        await writer.reset()
        await writer.sync(pool, client: rpc)
        XCTAssertEqual(server.requestCount(for: "jsonrpc"), 4)
        await pool.dispose()
    }

    func testLiveLimitOverridesOptionsDuringStartup() async throws {
        let dir = try makeDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let server = try TestFileServer()
        defer { server.dispose() }
        server.addFile("live.bin", Data(repeating: 3, count: 32 * 1024))
        let downloader = SegmentHttpDownloader()
        defer { downloader.dispose() }
        let ct = CancellationToken()
        let timeout = Task {
            try await Task.sleep(nanoseconds: 3_000_000_000)
            ct.cancel()
        }
        defer { timeout.cancel() }
        var options = SegmentDownloadOptions(url: server.url("live.bin"), directory: dir)
        options.maxConnections = 1
        options.speedLimit = 1
        options.onPartOpened = { downloader.updateLimit(bytesPerSecond: 0) }
        let result = try await downloader.download(options, ct: ct)
        XCTAssertEqual(result.state, .completed)
    }

    func testStartWithoutOpeningCheckpointKeepsRestartMarker() async throws {
        let dir = try makeDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let invalidDir = dir + "/blocked"
        try Data().write(to: URL(fileURLWithPath: invalidDir))
        let pool = SegmentTaskManager(defaultDir: invalidDir, defaultConnections: 1,
                                      onStarted: { _ in XCTFail("未打开断点时不能通知首启成功") })
        let gid = "seg-no-part"
        _ = pool.add(gid, taskNumber: 1, req: NewTaskRequest(urls: ["http://127.0.0.1/file.bin"]))
        try await wait("准备目录应失败") { pool.get(gid)?.state == .failed }
        XCTAssertTrue(pool.awaitingFirstStart(gid))
        await pool.dispose()
    }

    func testRequeueAfterCancellationRestartsOnceAndPreservesContent() async throws {
        let dir = try makeDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let server = try TestFileServer()
        defer { server.dispose() }
        let content = Data((0..<(384 * 1024)).map { UInt8($0 % 251) })
        server.addFile("data.bin", content, headers: ["ETag": "\"stable\""], chunkBytes: 8192, chunkDelayMs: 30)
        let starts = AtomicBox<Int>(0)
        let pool = SegmentTaskManager(defaultDir: dir, defaultConnections: 1, maxConcurrent: 1,
                                      onStarted: { gid in
            XCTAssertTrue(FileManager.default.fileExists(atPath: dir + "/" + gid + ".kdpart"))
            starts.set(starts.get() + 1)
        })
        let gid = "seg-data"
        pool.setAriaActive(1)
        let added = pool.add(gid, taskNumber: 1, req: NewTaskRequest(urls: [server.url("data.bin")]))
        XCTAssertEqual(added.state, .waiting)
        XCTAssertTrue(pool.awaitingFirstStart(gid))
        XCTAssertEqual(server.requestCount(for: "data.bin"), 0)
        pool.setAriaActive(0)
        try await wait("任务未开始写入") { (pool.get(gid)?.completedLength ?? 0) > 0 }
        pool.setAriaActive(1)
        XCTAssertEqual(pool.get(gid)?.state, .waiting)
        // 旧连接仍在收尾时立即归还名额。不应出现两个 runner 同时写一份断点。
        pool.setAriaActive(0)
        try await wait("释放名额后未完成下载") { pool.get(gid)?.state == .completed }
        XCTAssertEqual(starts.get(), 2)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: dir + "/data.bin")), content)
        await pool.dispose()
    }

    func testRequeueRespectsPauseAllSinglePauseAndRemoval() async throws {
        let dir = try makeDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let server = try TestFileServer()
        defer { server.dispose() }
        let pool = SegmentTaskManager(defaultDir: dir, defaultConnections: 1, maxConcurrent: 3)
        let content = Data(repeating: 7, count: 1024 * 1024)
        func request(_ i: Int) -> NewTaskRequest { NewTaskRequest(urls: [server.url("\(i).bin")]) }
        for i in 1...3 {
            server.addFile("\(i).bin", content, chunkBytes: 8192, chunkDelayMs: 80)
            _ = pool.add("seg-\(i)", taskNumber: Int64(i), req: request(i))
        }
        try await wait("分段任务未开始传输") { pool.snapshot().allSatisfy { $0.completedLength > 0 } }
        pool.setAriaActive(2)
        XCTAssertEqual(pool.snapshot().filter { $0.state == .active }.map(\.gid), ["seg-1"])
        pool.pause("seg-2")
        XCTAssertTrue(pool.remove("seg-3", deleteFile: false))
        pool.setAriaActive(0)
        try await Task.sleep(nanoseconds: 250_000_000)
        XCTAssertEqual(pool.get("seg-2")?.state, .paused)
        XCTAssertNil(pool.get("seg-3"))

        pool.setAriaActive(3)
        let resumed = await pool.resume("seg-2", req: request(2))
        XCTAssertTrue(resumed)
        XCTAssertTrue(pool.snapshot().allSatisfy { $0.state == .waiting })
        XCTAssertEqual(pool.pauseAll(), 2)
        pool.setAriaActive(0)
        try await Task.sleep(nanoseconds: 250_000_000)
        XCTAssertTrue(pool.snapshot().allSatisfy { $0.state == .paused })
        await pool.dispose()
    }

    /// 通过本地 RPC 添加 aria2 下载，不依赖外部种子、Tracker 或公网。
    func testLiveAriaAndSegmentShareRuntimeLimits() async throws {
        let path = try TestAria2.requirePath()
        let dir = try makeDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let server = try TestFileServer()
        defer { server.dispose() }
        for name in ["segment.bin", "aria.bin"] {
            server.addFile(name, Data(repeating: 3, count: 4 * 1024 * 1024), chunkBytes: 8192, chunkDelayMs: 40)
        }
        var config = EngineConfig(aria2Path: path, workDir: dir + "/engine",
                                  defaultDownloadDir: dir, rpcSecret: EngineConfig.generateSecret())
        config.rpcPort = try freePort()
        config.btEnabled = false
        config.useSegmentProtocol = true
        config.globalSpeedLimit = 120_000
        config.pollIntervalMs = 100
        config.maxConcurrentDownloads = 2
        let engine = DownloadEngine(config: config)
        let rpc = Aria2RpcClient(port: config.rpcPort, secret: config.rpcSecret, log: nil)
        defer { rpc.dispose() }
        func hasLimits(_ count: Int, _ limit: Int) async throws -> Bool {
            let opts = try await rpc.call("aria2.getGlobalOption") as? [String: Any]
            return opts?["max-concurrent-downloads"] as? String == String(count)
                && opts?["max-overall-download-limit"] as? String == String(limit)
        }
        do {
            try await engine.start()
            let task = try await engine.addTask(NewTaskRequest(urls: [server.url("segment.bin")], connections: 1))
            let aria = try await rpc.addUri([server.url("aria.bin")], options: ["dir": dir])
            try await wait("两条下载没有平分总限速") {
                guard engine.currentSpeedLimit(for: task.gid) == 60_000 else { return false }
                return try await hasLimits(1, 60_000)
            }
            await engine.setMaxConcurrent(1)
            await engine.setGlobalSpeedLimit(160_000)
            try await wait("降低并发后应让出分段名额并将完整带宽归给 aria2") {
                guard await engine.getTask(task.gid)?.state == .waiting else { return false }
                return try await hasLimits(1, 160_000)
            }
            try await rpc.pause(aria)
            try await wait("aria2 暂停后分段任务应自动补位") {
                guard await engine.getTask(task.gid)?.state == .active else { return false }
                return engine.currentSpeedLimit(for: task.gid) == 160_000
            }
            engine.updateRuntimeDefaults(maxConcurrent: 3)
            try await rpc.unpause(aria)
            try await wait("热更新后 aria2 应获得剩余并发，两边重新均分带宽") {
                guard engine.currentSpeedLimit(for: task.gid) == 80_000 else { return false }
                return try await hasLimits(2, 80_000)
            }
            await engine.setGlobalSpeedLimit(0)
            try await wait("取消限速应对两个引擎同时生效") { try await hasLimits(2, 0) }
            XCTAssertEqual(engine.currentSpeedLimit(for: task.gid), 0)
        } catch {
            await engine.dispose()
            throw error
        }
        await engine.dispose()
    }

    private func freePort() throws -> Int {
        let listener = try NWListener(using: .tcp, on: .any)
        defer { listener.cancel() }
        let ready = DispatchSemaphore(value: 0)
        listener.newConnectionHandler = { $0.cancel() }
        listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
        listener.start(queue: .global())
        guard ready.wait(timeout: .now() + 3) == .success, let port = listener.port else {
            throw KokonaError.io("未能分配测试端口")
        }
        return Int(port.rawValue)
    }
}
