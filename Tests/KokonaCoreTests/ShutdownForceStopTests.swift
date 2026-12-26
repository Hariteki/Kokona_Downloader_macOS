import XCTest
import Network
import Darwin
@testable import KokonaCore

/// 假 RPC 服务：收下请求但永不响应，用来模拟卡死的 aria2。
private final class SilentTCPServer: @unchecked Sendable {
    private final class State: @unchecked Sendable {
        let lock = NSLock()
        var connections: [NWConnection] = []
        var count = 0
    }

    private let listener: NWListener
    private let queue: DispatchQueue
    private let state: State
    let port: Int

    init() throws {
        let q = DispatchQueue(label: "kokona.c52.silent-server")
        let st = State()
        let l = try NWListener(using: .tcp, on: NWEndpoint.Port(rawValue: 0)!)
        l.newConnectionHandler = { conn in
            conn.start(queue: q)
            st.lock.lock()
            st.connections.append(conn)
            st.count += 1
            st.lock.unlock()
            conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { _, _, _, _ in }
        }
        let sem = DispatchSemaphore(value: 0)
        let portBox = AtomicBox<Int>(0)
        l.stateUpdateHandler = { s in
            if case .ready = s {
                portBox.set(Int(l.port?.rawValue ?? 0))
                sem.signal()
            }
        }
        self.queue = q
        self.state = st
        self.listener = l
        l.start(queue: q)
        _ = sem.wait(timeout: .now() + 3)
        let bound = portBox.get()
        guard bound > 0 else { throw KokonaError.io("静默 TCP 服务启动失败") }
        self.port = bound
    }

    var connectionCount: Int {
        state.lock.lock(); defer { state.lock.unlock() }
        return state.count
    }

    func dispose() {
        listener.cancel()
        state.lock.lock()
        let conns = state.connections
        state.connections = []
        state.lock.unlock()
        for c in conns { c.cancel() }
    }
}

/// 退出/强停链路不得被无响应 RPC 或探测卡住；强停必须终止 aria2、停 API、落盘数据。
final class ShutdownForceStopTests: XCTestCase {
    /// 统计本进程打开的指定后缀 fd 数，验证强停后句柄会关闭。
    private func openFDCount(suffix: String) -> Int {
        var count = 0
        for fd in 0..<2048 {
            var buf = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
            if fcntl(Int32(fd), F_GETPATH, &buf) == 0 {
                let length = buf.firstIndex(of: 0) ?? buf.count
                let path = String(decoding: buf[..<length].map { UInt8(bitPattern: $0) }, as: UTF8.self)
                if path.hasSuffix(suffix) { count += 1 }
            }
        }
        return count
    }

    private func freePort() -> Int {
        let l = try! NWListener(using: .tcp, on: NWEndpoint.Port(rawValue: 0)!)
        l.newConnectionHandler = { conn in conn.cancel() }
        let sem = DispatchSemaphore(value: 0)
        let box = AtomicBox<Int>(0)
        l.stateUpdateHandler = { st in
            if case .ready = st {
                box.set(Int(l.port!.rawValue))
                sem.signal()
            }
        }
        l.start(queue: .global())
        _ = sem.wait(timeout: .now() + 3)
        l.cancel()
        return box.get()
    }

    private func waitUntil(timeout: TimeInterval = 3, interval: TimeInterval = 0.02,
                           _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
        }
        return condition()
    }

    // MARK: - 取消接入

    func testAria2RpcClientRequestCancelsPromptlyOnTokenCancel() async throws {
        let server = try SilentTCPServer()
        defer { server.dispose() }
        let client = Aria2RpcClient(port: server.port, secret: "c52-secret")
        defer { client.dispose() }

        let ct = CancellationToken()
        let start = Date()
        let requestTask = Task { () -> Error? in
            do {
                _ = try await client.getVersion(ct: ct)
                return nil
            } catch {
                return error
            }
        }
        let sent = await waitUntil(timeout: 2) { server.connectionCount > 0 }
        XCTAssertTrue(sent, "RPC 请求应已发出并连接到静默服务")
        ct.cancel()
        let error = await requestTask.value
        let elapsed = Date().timeIntervalSince(start)

        if let error, case KokonaError.cancelled = error {
        } else {
            XCTFail("取消后应返回 KokonaError.cancelled，实际: \(String(describing: error))")
        }
        XCTAssertLessThan(elapsed, 1.5, "取消后 RPC 应立即返回，不应等到 URLSession 超时（实际 \(elapsed)s）")
    }

    func testAria2RpcClientRequestCancelsOnTaskCancel() async throws {
        let server = try SilentTCPServer()
        defer { server.dispose() }
        let client = Aria2RpcClient(port: server.port, secret: "c52-secret")
        defer { client.dispose() }

        let start = Date()
        let requestTask = Task { () -> Error? in
            do {
                _ = try await client.getVersion()
                return nil
            } catch {
                return error
            }
        }
        let sent = await waitUntil(timeout: 2) { server.connectionCount > 0 }
        XCTAssertTrue(sent, "RPC 请求应已发出并连接到静默服务")
        requestTask.cancel()
        let error = await requestTask.value
        let elapsed = Date().timeIntervalSince(start)

        if let error, case KokonaError.cancelled = error {
        } else {
            XCTFail("Task 取消后应返回 KokonaError.cancelled，实际: \(String(describing: error))")
        }
        XCTAssertLessThan(elapsed, 1.5, "Task 取消后 RPC 应立即返回（实际 \(elapsed)s）")
    }

    func testHttpProbeCancelsInFlightRequestPromptly() async throws {
        let server = try SilentTCPServer()
        defer { server.dispose() }
        let req = URLRequest(url: URL(string: "http://127.0.0.1:\(server.port)/probe")!)
        let ct = CancellationToken()
        let start = Date()
        let probeTask = Task { () -> Error? in
            do {
                _ = try await HttpProbe.probeHeaders(req, timeoutSeconds: 20, ct: ct)
                return nil
            } catch {
                return error
            }
        }
        let sent = await waitUntil(timeout: 2) { server.connectionCount > 0 }
        XCTAssertTrue(sent, "探测请求应已发出")
        ct.cancel()
        let error = await probeTask.value
        let elapsed = Date().timeIntervalSince(start)

        if let error, case KokonaError.cancelled = error {
        } else {
            XCTFail("取消后探测应返回 KokonaError.cancelled，实际: \(String(describing: error))")
        }
        XCTAssertLessThan(elapsed, 1.5, "取消后探测应立即结束，不应等 20s 超时（实际 \(elapsed)s）")
    }

    func testRemoteNameResolverCancelsInFlightProbePromptly() async throws {
        let server = try SilentTCPServer()
        defer { server.dispose() }
        let resolver = RemoteNameResolver()
        let url = "http://127.0.0.1:\(server.port)/file_without_ext"
        let ct = CancellationToken()
        let start = Date()
        let resolveTask = Task { await resolver.resolve(url: url, ct: ct) }
        let sent = await waitUntil(timeout: 2) { server.connectionCount > 0 }
        XCTAssertTrue(sent, "预解析探测请求应已发出")
        ct.cancel()
        let name = await resolveTask.value
        let elapsed = Date().timeIntervalSince(start)

        XCTAssertNil(name)
        XCTAssertLessThan(elapsed, 1.5, "取消后预解析应立即结束，不应等探测超时（实际 \(elapsed)s）")
    }

    // MARK: - fastShutdown 强停

    func testAppHostFastShutdownKillsAria2StopsApiAndPersistsData() async throws {
        let aria2Path = AppHost.defaultAria2Path
        try XCTSkipUnless(AppHost.isAria2Executable(aria2Path), "宿主未安装可用的 aria2c（\(aria2Path)）")
        let workDir = "/tmp/kokona_c52_" + UUID().uuidString
        let dl = workDir + "/downloads"
        let engineDir = workDir + "/engine"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: engineDir, withIntermediateDirectories: true)

        let server = try TestFileServer()
        defer { server.dispose() }
        server.addFile("aria2-slow.bin", Data(repeating: 0x33, count: 4 * 1024 * 1024),
                       chunkBytes: 16 * 1024, chunkDelayMs: 40)
        server.addFile("seg-slow.bin", Data(repeating: 0x44, count: 4 * 1024 * 1024),
                       chunkBytes: 16 * 1024, chunkDelayMs: 40)

        let settingsPath = workDir + "/settings.json"
        let tasksPath = workDir + "/tasks.json"
        let settings = SettingsStore(filePath: settingsPath)
        settings.update { s in
            s.apiPort = 0
            s.rpcPort = self.freePort()
            s.defaultDownloadDir = dl
            s.btEnabled = false
            s.maxConcurrentDownloads = 2
            s.defaultConnections = 1
            return true
        }
        let taskStore = TaskStore(filePath: tasksPath)
        let host = AppHost(aria2Path: aria2Path, settings: settings, taskStore: taskStore,
                           tombstones: TombstoneStore(filePath: engineDir + "/tombstones.json"),
                           partsDir: workDir + "/parts", engineWorkDir: engineDir,
                           trackersFile: workDir + "/trackers.json", log: { _ in })
        var spawnedPid: Int32?
        defer {
            if let p = spawnedPid, kill(p, 0) == 0 { kill(p, SIGKILL) }
            host.fastShutdown()
            try? FileManager.default.removeItem(atPath: workDir)
        }
        try await host.start()
        XCTAssertTrue(host.api.isListening)

        let pidFile = engineDir + "/aria2.pid"
        let pidText = try String(contentsOfFile: pidFile, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let ariaPid = Int32(pidText), ariaPid > 0 else {
            return XCTFail("未读取到 aria2.pid")
        }
        spawnedPid = ariaPid
        XCTAssertEqual(kill(ariaPid, 0), 0, "测试前提：aria2 进程应在运行")

        // aria2 直连慢速任务
        let rpcClient = Aria2RpcClient(port: settings.currentSettings.rpcPort, secret: host.rpcSecret)
        defer { rpcClient.dispose() }
        let ariaGid = try await rpcClient.addUri([server.url("aria2-slow.bin")], options: ["dir": dl])
        var ariaActive = false
        let ariaDeadline = Date().addingTimeInterval(6)
        while Date() < ariaDeadline {
            if let all = try? await rpcClient.tellAll(ct: CancellationToken()) {
                let raws = all.active + all.waiting
                if raws.contains(where: {
                    ($0["gid"] as? String) == ariaGid && (($0["completedLength"] as? String) ?? "0") != "0"
                }) {
                    ariaActive = true
                    break
                }
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertTrue(ariaActive, "测试前提：aria2 慢速任务应处于活动下载中")

        // 内置引擎慢速任务
        let segmentTask = try await host.addTask(urls: [server.url("seg-slow.bin")],
                                             fileName: "seg-slow.bin", connections: 1)
        XCTAssertTrue(SegmentTaskManager.isSegmentGid(segmentTask.gid))
        var segmentStarted = false
        let segmentDeadline = Date().addingTimeInterval(5)
        while Date() < segmentDeadline {
            if let t = await host.engine.getTask(segmentTask.gid), t.state == .active, t.completedLength > 0 {
                segmentStarted = true
                break
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertTrue(segmentStarted, "测试前提：内置引擎任务应处于活动下载中")

        // 强停前新增未落盘元数据并删掉磁盘文件，验证 fastShutdown 会同步落盘
        let sentinelMeta = TaskMeta(gid: "seg-sentinel", taskNumber: 999, name: "sentinel.bin",
                                    urls: [server.url("sentinel.bin")], addedAt: Date(), isBt: false,
                                    dir: dl)
        host.taskStore.addMeta("seg-sentinel", meta: sentinelMeta)
        try? FileManager.default.removeItem(atPath: tasksPath)
        settings.update { s in
            s.maxConcurrentDownloads = 5
            return true
        }
        try? FileManager.default.removeItem(atPath: settingsPath)

        let shutdownStart = Date()
        host.fastShutdown()
        let shutdownElapsed = Date().timeIntervalSince(shutdownStart)
        XCTAssertLessThan(shutdownElapsed, 3.0, "fastShutdown 应同步快速返回（实际 \(shutdownElapsed)s）")
        XCTAssertFalse(host.api.isListening, "fastShutdown 应停止本地 API")

        let gone = await waitUntil(timeout: 2) { kill(ariaPid, 0) != 0 }
        XCTAssertTrue(gone, "fastShutdown 后 aria2 进程必须退出，不得遗留孤儿进程")
        XCTAssertFalse(FileManager.default.fileExists(atPath: pidFile), "fastShutdown 后不应残留 aria2.pid")

        // 强停后不得被轮询重新拉起
        try? await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertFalse(FileManager.default.fileExists(atPath: pidFile), "强停后轮询不得重新拉起 aria2")
        var afterSegment = await host.engine.getTask(segmentTask.gid)
        let segmentClearDeadline = Date().addingTimeInterval(1.5)
        while afterSegment != nil && Date() < segmentClearDeadline {
            try? await Task.sleep(nanoseconds: 20_000_000)
            afterSegment = await host.engine.getTask(segmentTask.gid)
        }
        XCTAssertNil(afterSegment, "fastShutdown 后内置引擎任务应已取消并从任务池清除")

        XCTAssertNotNil(TaskStore(filePath: tasksPath).getMeta("seg-sentinel"),
                        "fastShutdown 必须同步落盘 TaskStore")
        XCTAssertEqual(SettingsStore(filePath: settingsPath).currentSettings.maxConcurrentDownloads, 5,
                       "fastShutdown 必须同步落盘设置")

        let secondStart = Date()
        host.fastShutdown()
        XCTAssertLessThan(Date().timeIntervalSince(secondStart), 1.0, "重复 fastShutdown 应幂等快速返回")
        XCTAssertFalse(host.api.isListening)
    }

    func testSegmentTaskManagerForceStopCancelsActiveTasksAndIsIdempotent() async throws {
        let workDir = "/tmp/kokona_c52_seg_" + UUID().uuidString
        let dl = workDir + "/downloads"
        let parts = workDir + "/parts"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: parts, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workDir) }

        let server = try TestFileServer()
        defer { server.dispose() }
        server.addFile("slow-seg.bin", Data(repeating: 0x55, count: 4 * 1024 * 1024),
                       chunkBytes: 16 * 1024, chunkDelayMs: 40)

        let manager = SegmentTaskManager(defaultDir: dl, defaultConnections: 1, maxConcurrent: 1,
                                     partsDir: parts, http2: false)
        let req = NewTaskRequest(urls: [server.url("slow-seg.bin")], directory: dl,
                                 fileName: "slow-seg.bin", connections: 1)
        _ = manager.add("seg-1", taskNumber: 1, req: req)
        var progressed = false
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if let t = manager.get("seg-1"), t.state == .active, t.completedLength > 0 {
                progressed = true
                break
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertTrue(progressed, "测试前提：内置任务应处于活动下载")
        let partSuffix = "/seg-1.kdpart"
        XCTAssertGreaterThan(openFDCount(suffix: partSuffix), 0, "测试前提：下载中的 .kdpart fd 应处于打开状态")

        manager.forceStop()
        XCTAssertTrue(manager.snapshot().isEmpty, "forceStop 后任务池应立即清空")
        // forceStop 不直接 dispose downloader，由 runner 收尾路径关 fd（有界轮询）
        let fdClosed = await waitUntil(timeout: 3, interval: 0.02) {
            openFDCount(suffix: partSuffix) == 0
        }
        XCTAssertTrue(fdClosed, "forceStop 后 runner 收尾必须关闭 .kdpart fd，不得泄漏")
        let secondStart = Date()
        manager.forceStop()
        XCTAssertLessThan(Date().timeIntervalSince(secondStart), 0.5, "重复 forceStop 应幂等快速返回")
        XCTAssertTrue(manager.snapshot().isEmpty)

        let added = manager.add("seg-2", taskNumber: 2, req: req)
        XCTAssertEqual(added.state, .paused, "强停后新任务不得进入活动态")
        try? await Task.sleep(nanoseconds: 200_000_000)
    }
}
