import XCTest
import Network
@testable import KokonaCore

/// 暂停/恢复必须保留创建时的原始参数（Referer、自定义 headers、connections、覆盖策略），同会话恢复和重启恢复都要生效。
final class PauseResumeParametersTests: XCTestCase {
    private func tempDir(_ tag: String) -> String {
        let dir = NSTemporaryDirectory() + "kokona_c35_\(tag)_" + UUID().uuidString
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir
    }

    private func payload(_ size: Int) -> Data {
        var buf = [UInt8](repeating: 0, count: size)
        var state = UInt64(20261221)
        for i in 0..<size {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            buf[i] = UInt8((state >> 33) & 0xFF)
        }
        return Data(buf)
    }

    private func freePort() -> Int {
        let l = try! NWListener(using: .tcp, on: NWEndpoint.Port(rawValue: 0)!)
        l.newConnectionHandler = { conn in conn.cancel() }
        let sem = DispatchSemaphore(value: 0)
        let portBox = AtomicBox<Int>(0)
        l.stateUpdateHandler = { st in
            if case .ready = st { portBox.set(Int(l.port!.rawValue)); sem.signal() }
        }
        l.start(queue: .global())
        _ = sem.wait(timeout: .now() + 3)
        l.cancel()
        return portBox.get()
    }

    private func makeEngine(workDir: String, dl: String, store: TaskStore,
                            defaultConnections: Int = 1) -> DownloadEngine {
        var cfg = EngineConfig(aria2Path: TestAria2.path, workDir: workDir,
                               defaultDownloadDir: dl, rpcSecret: "c35-test-secret")
        cfg.useSegmentProtocol = true
        cfg.rpcPort = freePort()
        cfg.maxConcurrentDownloads = 3
        cfg.defaultConnections = defaultConnections
        cfg.segmentPartsDir = workDir + "/parts"
        cfg.btEnabled = false
        cfg.pollIntervalMs = 200
        return DownloadEngine(config: cfg, store: store)
    }

    @discardableResult
    private func waitTask(_ engine: DownloadEngine, gid: String, timeoutMs: Int,
                          _ predicate: (DownloadTaskInfo) -> Bool) async -> DownloadTaskInfo? {
        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000)
        while Date() < deadline {
            if let t = await engine.getTask(gid), predicate(t) { return t }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return nil
    }

    private func pauseAfterProgress(_ engine: DownloadEngine, gid: String) async throws {
        let active = await waitTask(engine, gid: gid, timeoutMs: 20_000) {
            $0.state == .active && $0.completedLength > 0
        }
        XCTAssertNotNil(active, "\(gid) 没有进入 active 并产生进度")
        try await engine.pause(gid)
        let paused = await waitTask(engine, gid: gid, timeoutMs: 10_000) { $0.state == .paused }
        XCTAssertNotNil(paused, "\(gid) 暂停后状态没有落到 paused")
        // 给旧 runner 留收尾时间，保存断点并关闭句柄。
        try? await Task.sleep(nanoseconds: 300_000_000)
    }

    func testRefererPreservedAcrossPauseAndResume() async throws {
        let workDir = tempDir("referer")
        let dl = workDir + "/dl"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workDir) }

        let server = try TestFileServer()
        defer { server.dispose() }
        let content = payload(768 * 1024)
        let referer = "https://ref.example.test/guard/page"
        server.addFile("protected.bin", content, chunkBytes: 4 * 1024, chunkDelayMs: 25,
                       requiredHeaders: ["referer": referer])

        let engine = makeEngine(workDir: workDir, dl: dl, store: TaskStore(filePath: workDir + "/tasks.json"))
        defer { Task { await engine.dispose() } }
        try await engine.start()

        let task = try await engine.addTask(NewTaskRequest(urls: [server.url("protected.bin")],
                                                           directory: dl, fileName: "protected.bin",
                                                           connections: 2, referer: referer))
        XCTAssertTrue(task.gid.hasPrefix("seg-"))
        try await pauseAfterProgress(engine, gid: task.gid)

        let beforeRequests = server.requestHeaders.count
        try await engine.resume(task.gid)
        let done = await waitTask(engine, gid: task.gid, timeoutMs: 60_000) {
            $0.state == .completed || $0.state == .failed
        }
        XCTAssertEqual(done?.state, .completed,
                       "恢复后应完成；实际状态 \(done?.state.rawValue ?? "nil")，错误 \(done?.errorMessage ?? "nil")")
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: dl + "/protected.bin")), content)

        let resumedRequests = Array(server.requestHeaders.dropFirst(beforeRequests))
        XCTAssertFalse(resumedRequests.isEmpty, "恢复后应有新的 HTTP 请求")
        for h in resumedRequests {
            XCTAssertEqual(h["referer"], referer, "恢复后的每个请求都必须带原 Referer：\(h)")
        }
    }

    func testCustomHeadersPreservedAcrossPauseAndResume() async throws {
        let workDir = tempDir("headers")
        let dl = workDir + "/dl"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workDir) }

        let server = try TestFileServer()
        defer { server.dispose() }
        let content = payload(768 * 1024)
        let token = "c35-token-abc"
        server.addFile("secret.bin", content, chunkBytes: 4 * 1024, chunkDelayMs: 25,
                       requiredHeaders: ["x-kokona-token": token])

        let engine = makeEngine(workDir: workDir, dl: dl, store: TaskStore(filePath: workDir + "/tasks.json"))
        defer { Task { await engine.dispose() } }
        try await engine.start()

        let task = try await engine.addTask(NewTaskRequest(urls: [server.url("secret.bin")],
                                                           directory: dl, fileName: "secret.bin",
                                                           connections: 2,
                                                           headers: ["X-Kokona-Token: \(token)"]))
        try await pauseAfterProgress(engine, gid: task.gid)

        let beforeRequests = server.requestHeaders.count
        try await engine.resume(task.gid)
        let done = await waitTask(engine, gid: task.gid, timeoutMs: 60_000) {
            $0.state == .completed || $0.state == .failed
        }
        XCTAssertEqual(done?.state, .completed,
                       "恢复后应完成；实际状态 \(done?.state.rawValue ?? "nil")，错误 \(done?.errorMessage ?? "nil")")
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: dl + "/secret.bin")), content)

        let resumedRequests = Array(server.requestHeaders.dropFirst(beforeRequests))
        XCTAssertFalse(resumedRequests.isEmpty, "恢复后应有新的 HTTP 请求")
        for h in resumedRequests {
            XCTAssertEqual(h["x-kokona-token"], token, "恢复后的每个请求都必须带原自定义头：\(h)")
        }
    }

    /// allowOverwriteExisting=true：恢复时同名目标已存在，应覆盖而不是改名。
    func testAllowOverwriteExistingPreservedAcrossPauseAndResume() async throws {
        let workDir = tempDir("overwrite")
        let dl = workDir + "/dl"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workDir) }

        let server = try TestFileServer()
        defer { server.dispose() }
        let content = payload(768 * 1024)
        server.addFile("same.bin", content, chunkBytes: 4 * 1024, chunkDelayMs: 25)

        let engine = makeEngine(workDir: workDir, dl: dl, store: TaskStore(filePath: workDir + "/tasks.json"))
        defer { Task { await engine.dispose() } }
        try await engine.start()

        let task = try await engine.addTask(NewTaskRequest(urls: [server.url("same.bin")],
                                                           directory: dl, fileName: "same.bin",
                                                           connections: 2, allowOverwriteExisting: true))
        try await pauseAfterProgress(engine, gid: task.gid)

        try Data("existing old content".utf8).write(to: URL(fileURLWithPath: dl + "/same.bin"))

        try await engine.resume(task.gid)
        let done = await waitTask(engine, gid: task.gid, timeoutMs: 60_000) {
            $0.state == .completed || $0.state == .failed
        }
        XCTAssertEqual(done?.state, .completed,
                       "恢复后应完成；实际状态 \(done?.state.rawValue ?? "nil")，错误 \(done?.errorMessage ?? "nil")")
        XCTAssertEqual(done?.filePath, dl + "/same.bin",
                       "应按创建时的覆盖策略写到原目标文件，而不是改名（实际 \(done?.filePath ?? "nil")）")
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: dl + "/same.bin")), content,
                       "原同名文件应被覆盖为下载内容")
        XCTAssertFalse(FileManager.default.fileExists(atPath: dl + "/same (1).bin"),
                       "allowOverwriteExisting=true 时不应改名生成副本")
    }

    /// 重启恢复：dispose 后新建 engine，任务恢复为 paused，resume 后 Referer 与覆盖策略仍生效。
    func testRestartRestorePauseThenResumeKeepsRefererAndOverwrite() async throws {
        let workDir = tempDir("restart")
        let dl = workDir + "/dl"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workDir) }

        let server = try TestFileServer()
        defer { server.dispose() }
        let content = payload(768 * 1024)
        let referer = "https://ref.example.test/restart"
        server.addFile("restart.bin", content, chunkBytes: 4 * 1024, chunkDelayMs: 25,
                       requiredHeaders: ["referer": referer])

        let storePath = workDir + "/tasks.json"
        let store1 = TaskStore(filePath: storePath)
        let engine1 = makeEngine(workDir: workDir, dl: dl, store: store1)
        try await engine1.start()
        let task = try await engine1.addTask(NewTaskRequest(urls: [server.url("restart.bin")],
                                                            directory: dl, fileName: "restart.bin",
                                                            connections: 3, referer: referer,
                                                            allowOverwriteExisting: true))
        try await pauseAfterProgress(engine1, gid: task.gid)
        await engine1.dispose()
        store1.saveNow()

        let persisted = TaskStore(filePath: storePath).getMeta(task.gid)
        XCTAssertEqual(persisted?.referer, referer, "重启恢复所需的 Referer 应已落盘")
        XCTAssertEqual(persisted?.segmentConnections, 3,
                       "connections 应作为内部可选字段跨重启保留（实际 \(persisted?.segmentConnections.map(String.init) ?? "nil")）")
        XCTAssertEqual(persisted?.segmentAllowOverwriteExisting, true,
                       "allowOverwriteExisting 应作为内部可选字段跨重启保留")

        try Data("old target before restart".utf8).write(to: URL(fileURLWithPath: dl + "/restart.bin"))

        let beforeRequests = server.requestHeaders.count
        let engine2 = makeEngine(workDir: workDir, dl: dl, store: TaskStore(filePath: storePath))
        defer { Task { await engine2.dispose() } }
        try await engine2.start()
        let restored = await engine2.getTask(task.gid)
        XCTAssertEqual(restored?.state, .paused, "重启后未完成任务应恢复为 paused")

        try await engine2.resume(task.gid)
        let done = await waitTask(engine2, gid: task.gid, timeoutMs: 60_000) {
            $0.state == .completed || $0.state == .failed
        }
        XCTAssertEqual(done?.state, .completed,
                       "重启恢复后继续应完成；实际状态 \(done?.state.rawValue ?? "nil")，错误 \(done?.errorMessage ?? "nil")")
        XCTAssertEqual(done?.filePath, dl + "/restart.bin",
                       "重启恢复后应保留覆盖策略写到原目标文件（实际 \(done?.filePath ?? "nil")）")
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: dl + "/restart.bin")), content)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dl + "/restart (1).bin"),
                       "重启恢复后不应改名生成副本")

        let resumedRequests = Array(server.requestHeaders.dropFirst(beforeRequests))
        XCTAssertFalse(resumedRequests.isEmpty, "重启恢复后应有新的 HTTP 请求")
        for h in resumedRequests {
            XCTAssertEqual(h["referer"], referer, "重启恢复后的每个请求都必须带原 Referer：\(h)")
        }
    }

    // MARK: - 管理器级参数合并 / 兼容性

    @discardableResult
    private func waitManager(_ manager: SegmentTaskManager, gid: String, timeoutMs: Int,
                             _ predicate: (DownloadTaskInfo) -> Bool) async -> DownloadTaskInfo? {
        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000)
        while Date() < deadline {
            if let info = manager.get(gid), predicate(info) { return info }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return nil
    }

    /// 管理器合并参数：referer/headers/connections 等从原 req 补齐，fileName、urls、directory 以调用方为准。
    func testResumeMergesOriginalParamsAndHonorsFilteredFileName() async throws {
        let dir = tempDir("merge")
        defer { try? FileManager.default.removeItem(atPath: dir) }

        let server = try TestFileServer()
        defer { server.dispose() }
        server.addFile("file_redirect.fcg", payload(512 * 1024), chunkBytes: 4 * 1024, chunkDelayMs: 30)

        let manager = SegmentTaskManager(defaultDir: dir, defaultConnections: 1, maxConcurrent: 2, partsDir: dir)
        let gid = "seg-c35-merge"
        var original = NewTaskRequest(urls: [server.url("file_redirect.fcg")], directory: dir,
                                      fileName: "file_redirect.fcg", connections: 6,
                                      speedLimit: 128 * 1024,
                                      referer: "https://ref.example.test/merge",
                                      headers: ["X-Kokona-Token: merge-token"],
                                      allowOverwriteExisting: true)
        original.extraOptions = ["custom-extra": "keep-me"]
        _ = manager.add(gid, taskNumber: 7, req: original)

        let active = await waitManager(manager, gid: gid, timeoutMs: 20_000) {
            $0.state == .active && $0.completedLength > 0
        }
        XCTAssertNotNil(active, "任务没有进入 active 并产生进度")
        manager.pause(gid)
        let paused = await waitManager(manager, gid: gid, timeoutMs: 10_000) { $0.state == .paused }
        XCTAssertNotNil(paused, "暂停后状态没有落到 paused")
        try? await Task.sleep(nanoseconds: 300_000_000)

        // 模拟 DownloadEngine.resume：只带 urls/dir，临时端点名已被过滤成 nil
        let stripped = NewTaskRequest(urls: original.urls, directory: dir, fileName: nil)
        let resumed = await manager.resume(gid, req: stripped)
        XCTAssertTrue(resumed, "resume 应成功认领并启动")
        let merged = manager.currentRequest(for: gid)
        XCTAssertNotNil(merged)
        XCTAssertEqual(merged?.urls, original.urls)
        XCTAssertEqual(merged?.directory, dir)
        XCTAssertNil(merged?.fileName, "调用方过滤掉的临时端点名不得从旧 req 找回来")
        XCTAssertEqual(merged?.fileNameIsExplicit, false)
        XCTAssertEqual(merged?.referer, original.referer)
        XCTAssertEqual(merged?.headers, original.headers)
        XCTAssertEqual(merged?.connections, 6, "恢复后连接数应与创建时一致（而不是回落默认值 1）")
        XCTAssertEqual(merged?.speedLimit, original.speedLimit)
        XCTAssertEqual(merged?.extraOptions, original.extraOptions)
        XCTAssertEqual(merged?.allowOverwriteExisting, true)

        _ = manager.pauseAll()
        await manager.dispose()
    }

    /// 旧 tasks.json 没有新增内部键也能正常解码，恢复参数回退默认值。
    func testLegacyTaskMetaJSONWithoutNewFieldsDecodes() throws {
        let dir = tempDir("legacy")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let path = dir + "/tasks.json"
        let legacy = """
        [
          {
            "gid" : "seg-1700000000000",
            "taskNumber" : 1700000000000,
            "name" : "legacy.bin",
            "urls" : ["https://legacy.test/legacy.bin"],
            "referer" : "https://legacy.test/page",
            "headers" : ["X-Legacy: 1"],
            "addedAt" : "2026-01-02T03:04:05Z",
            "isBt" : false,
            "totalLength" : 100,
            "completedLength" : 40,
            "dir" : "/tmp/legacy",
            "errorCode" : 0,
            "speedLimit" : 2048
          }
        ]
        """
        try legacy.write(toFile: path, atomically: true, encoding: .utf8)

        let store = TaskStore(filePath: path)
        let meta = store.getMeta("seg-1700000000000")
        XCTAssertNotNil(meta, "旧 tasks.json 应能正常解码")
        XCTAssertEqual(meta?.referer, "https://legacy.test/page")
        XCTAssertEqual(meta?.headers, ["X-Legacy: 1"])
        XCTAssertEqual(meta?.speedLimit, 2048)
        XCTAssertNil(meta?.segmentConnections, "旧数据无新键时应为 nil（恢复时回退默认连接数）")
        XCTAssertNil(meta?.segmentAllowOverwriteExisting, "旧数据无新键时应为 nil（恢复时按默认 false 处理）")

        store.saveNow()
        let reloaded = TaskStore(filePath: path).getMeta("seg-1700000000000")
        XCTAssertEqual(reloaded?.name, "legacy.bin")
        XCTAssertEqual(reloaded?.urls, ["https://legacy.test/legacy.bin"])
        XCTAssertNil(reloaded?.segmentConnections)
        XCTAssertNil(reloaded?.segmentAllowOverwriteExisting)
    }

    /// 新内部字段能经 tasks.json 往返保留，public init 默认 nil。
    func testTaskMetaPersistsSegmentConnectionsAndOverwriteRoundTrip() throws {
        let dir = tempDir("roundtrip")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let path = dir + "/tasks.json"
        let store = TaskStore(filePath: path)

        var meta = TaskMeta(gid: "seg-456", taskNumber: 456, name: "rt.bin",
                            urls: ["https://rt.test/rt.bin"],
                            referer: "https://rt.test/page",
                            headers: ["X-Roundtrip: 1"],
                            addedAt: Date(timeIntervalSince1970: 1_767_000_000))
        meta.segmentConnections = 6
        meta.segmentAllowOverwriteExisting = true
        store.addMeta("seg-456", meta: meta)
        store.saveNow()

        let reloaded = TaskStore(filePath: path).getMeta("seg-456")
        XCTAssertEqual(reloaded?.segmentConnections, 6)
        XCTAssertEqual(reloaded?.segmentAllowOverwriteExisting, true)
        XCTAssertEqual(reloaded?.referer, "https://rt.test/page")
        XCTAssertEqual(reloaded?.headers, ["X-Roundtrip: 1"])

        let plain = TaskMeta(gid: "seg-789", taskNumber: 789, name: "plain.bin",
                             urls: ["https://rt.test/plain.bin"])
        XCTAssertNil(plain.segmentConnections)
        XCTAssertNil(plain.segmentAllowOverwriteExisting)
    }
}
