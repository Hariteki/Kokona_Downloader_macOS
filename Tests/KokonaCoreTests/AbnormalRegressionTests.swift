import XCTest
import Darwin
import Network
@testable import KokonaCore

/// 2026-12-28 异常/打断专项实测问题的回归测试：
/// R-02 瞬时 503 退避、R-03 写满磁盘中文提示、R-04 断点丢失恢复、R-06 进行中禁止重下、
/// R-07 连接数上限、R-08 目录异常中文提示与尽早发现、R-09 非法磁力拒绝、R-10 无校验器头部指纹。
final class AbnormalRegressionTests: XCTestCase {
    private func tempDir(_ tag: String) -> String {
        let dir = NSTemporaryDirectory() + "kokona_abn_\(tag)_" + UUID().uuidString
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir
    }

    private func payload(_ size: Int, seed: UInt64 = 99) -> Data {
        var buf = [UInt8](repeating: 0, count: size)
        var state = seed
        for i in 0..<size {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            buf[i] = UInt8((state >> 33) & 0xFF)
        }
        return Data(buf)
    }

    // MARK: R-02 续传遇短暂 503 退避后恢复

    func testResumeWithTransient503BackoffRecovers() async throws {
        let workDir = tempDir("r02")
        defer { try? FileManager.default.removeItem(atPath: workDir) }
        let dl = workDir + "/dl"
        let parts = workDir + "/parts"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: parts, withIntermediateDirectories: true)

        let total = 1024 * 1024
        let data = payload(total)
        let server = try TestFileServer()
        defer { server.dispose() }
        let path = "resume-503-\(UUID().uuidString).bin"
        server.addFile(path, data, chunkBytes: 32 * 1024, chunkDelayMs: 2)

        var opts = SegmentDownloadOptions(url: server.url(path), directory: dl)
        opts.fileName = "out.bin"
        opts.partsDirectory = parts
        opts.partKey = "abn-r02"
        opts.maxConnections = 4
        opts.maxRetries = 6
        opts.stallTimeout = 10

        // 先下到一部分然后取消（模拟暂停）
        let d1 = SegmentHttpDownloader()
        let ct1 = CancellationToken()
        let cancelled = AtomicBox(false)
        let progress: @Sendable (SegmentProgress) -> Void = { p in
            if p.completedLength >= 64 * 1024 && !cancelled.get() {
                cancelled.set(true)
                ct1.cancel()
            }
        }
        do { _ = try await d1.download(opts, progress: progress, ct: ct1) } catch KokonaError.cancelled {}
        d1.dispose()

        // 续传阶段：从下一次请求起先连续 503 约 0.8 秒，再恢复
        let current = server.requestCount(for: path)
        server.failRequestsFrom(path, from: current + 1, status: 503, body: Data("busy".utf8))
        Task {
            try? await Task.sleep(nanoseconds: 800_000_000)
            server.failRequestsFrom(path, from: Int.max, status: 503, body: Data())
        }

        let d2 = SegmentHttpDownloader()
        defer { d2.dispose() }
        let result = try await d2.download(opts, ct: CancellationToken())
        XCTAssertEqual(result.state, .completed, "短暂 503 后应退避恢复而不是立即失败")
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: dl + "/out.bin")), data)
    }

    // MARK: R-03 写满磁盘给出中文提示并保留断点

    func testDiskFullReportsChineseMessageAndKeepsPart() async throws {
        let workDir = tempDir("r03")
        defer { try? FileManager.default.removeItem(atPath: workDir) }
        let dl = workDir + "/dl"
        let parts = workDir + "/parts"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: parts, withIntermediateDirectories: true)

        let data = payload(1024 * 1024)
        let server = try TestFileServer()
        defer { server.dispose() }
        let path = "enospc-\(UUID().uuidString).bin"
        server.addFile(path, data, chunkBytes: 16 * 1024)

        var opts = SegmentDownloadOptions(url: server.url(path), directory: dl)
        opts.fileName = "out.bin"
        opts.partsDirectory = parts
        opts.partKey = "abn-r03"
        opts.maxConnections = 1
        opts.maxRetries = 12
        opts.stallTimeout = 10

        let d = SegmentHttpDownloader()
        defer { d.dispose() }
        // 模拟写入首块数据时磁盘写满：必须抛中文“磁盘空间不足”并保留断点，而不是变成“连续连接失败”
        let wrote = AtomicBox(false)
        d.writeErrorHook = {
            if wrote.get() { return 0 }
            wrote.set(true)
            return ENOSPC
        }
        do {
            _ = try await d.download(opts, ct: CancellationToken())
            XCTFail("写满磁盘应失败")
        } catch let e as KokonaError {
            guard case .diskSpace(let msg) = e else { return XCTFail("应抛 diskSpace 而不是 \(e)") }
            XCTAssertTrue(msg.contains("磁盘空间不足"), msg)
            XCTAssertTrue(msg.contains("断点已保留"), msg)
            XCTAssertFalse(msg.contains("连接失败"), msg)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: parts + "/abn-r03.kdpart"), "失败后应保留断点")
        XCTAssertFalse(FileManager.default.fileExists(atPath: dl + "/out.bin"), "不应产出正式文件")

        // 写满磁盘的错误文案（纯函数）必须包含中文关键提示且不是连接失败
        let text = LocalIOErrorText.describe(ENOSPC, action: "写入下载文件")
        guard case KokonaError.diskSpace(let msg) = text else {
            return XCTFail("ENOSPC 应映射为 diskSpace")
        }
        XCTAssertTrue(msg.contains("磁盘空间不足"), msg)
        XCTAssertTrue(msg.contains("断点已保留"), msg)
        XCTAssertFalse(msg.contains("连接失败"), msg)
        // 只读/权限/目录不存在
        if case KokonaError.io(let ro) = LocalIOErrorText.describe(EROFS, action: "写入下载文件") {
            XCTAssertTrue(ro.contains("只读"), ro)
        } else { XCTFail("EROFS 应映射为 io") }
        if case KokonaError.io(let perm) = LocalIOErrorText.describe(EACCES, action: "写入下载文件") {
            XCTAssertTrue(perm.contains("权限"), perm)
        } else { XCTFail("EACCES 应映射为 io") }
        if case KokonaError.io(let nf) = LocalIOErrorText.describe(ENOENT, action: "写入下载文件") {
            XCTAssertTrue(nf.contains("目录"), nf)
        } else { XCTFail("ENOENT 应映射为 io") }
    }

    // MARK: R-04 断点文件丢失但 task 还在：恢复为已暂停并给提示

    func testRestoreMissingPartKeepsTaskPausedWithHint() throws {
        let workDir = tempDir("r04")
        defer { try? FileManager.default.removeItem(atPath: workDir) }
        let dl = workDir + "/dl"
        let parts = workDir + "/parts"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: parts, withIntermediateDirectories: true)

        let gid = "seg-20261228000000001"
        // 断点文件缺失、但遗留 state.json 的情况
        try Data("{\"broken\":true}".utf8).write(to: URL(fileURLWithPath: parts + "/\(gid).kdpart.state.json"))
        let meta = TaskMeta(gid: gid, taskNumber: 1, name: "lost.bin", urls: ["http://127.0.0.1:1/lost.bin"],
                            addedAt: Date(), dir: dl)
        let manager = SegmentTaskManager(defaultDir: dl, defaultConnections: 4, maxConcurrent: 3, partsDir: parts)
        XCTAssertEqual(manager.restore([meta]), 1, "断点丢失的未完成任务不应消失")
        let task = manager.snapshot().first { $0.gid == gid }
        XCTAssertEqual(task?.state, .paused)
        XCTAssertEqual(task?.errorMessage, "断点文件已丢失（可能被误删或磁盘清理），点“继续”将从头下载")
        XCTAssertFalse(FileManager.default.fileExists(atPath: parts + "/\(gid).kdpart.state.json"),
                       "可清理时应删除无主的 state.json")
    }

    func testRestoreMissingPartWithMissingDirHintsMountAndKeepsFiles() throws {
        let workDir = tempDir("r04b")
        defer { try? FileManager.default.removeItem(atPath: workDir) }
        let parts = workDir + "/parts"
        try FileManager.default.createDirectory(atPath: parts, withIntermediateDirectories: true)
        let gid = "seg-20261228000000002"
        // 目录不存在（外接盘未挂载）
        let missingDir = workDir + "/unmounted"
        let meta = TaskMeta(gid: gid, taskNumber: 2, name: "ext.bin", urls: ["http://127.0.0.1:1/ext.bin"],
                            addedAt: Date(), dir: missingDir)
        let manager = SegmentTaskManager(defaultDir: workDir, defaultConnections: 4, maxConcurrent: 3, partsDir: parts)
        XCTAssertEqual(manager.restore([meta], cleanupStaleState: false), 1)
        let task = manager.snapshot().first { $0.gid == gid }
        XCTAssertEqual(task?.state, .paused)
        XCTAssertTrue(task?.errorMessage?.contains("挂载") == true, "\(task?.errorMessage ?? "nil")")
    }

    // MARK: R-06 进行中的任务不能重新下载

    func testRedownloadRejectsActiveTask() async throws {
        let workDir = tempDir("r06")
        defer { try? FileManager.default.removeItem(atPath: workDir) }
        let dl = workDir + "/dl"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        let server = try TestFileServer()
        defer { server.dispose() }
        server.addFile("slow-redl.bin", payload(1024 * 1024), chunkBytes: 16 * 1024, chunkDelayMs: 40)
        let engine = makeEngine(workDir, dl, rpcPort: freePort(), enabled: false)
        defer { Task { await engine.dispose() } }
        try await engine.start()
        let task = try await engine.addTask(NewTaskRequest(urls: [server.url("slow-redl.bin")], directory: dl,
                                                           fileName: "slow.bin", connections: 1))
        defer { Task { await engine.dispose() } }
        // 等它进入 active
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if let t = await engine.getTask(task.gid), t.state == .active { break }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        do {
            _ = try await engine.redownload(task.gid)
            XCTFail("进行中的任务不应允许重新下载")
        } catch let e as KokonaError {
            if case .io(let m) = e { XCTAssertTrue(m.contains("无法重新下载"), m) } else { XCTFail("错误类型不对: \(e)") }
        }
        let all = await engine.getAllTasks()
        XCTAssertEqual(all.filter { $0.state == .active || $0.state == .waiting }.count, 1, "不应多出一个并行任务")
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

    private func makeEngine(_ workDir: String, _ dl: String, rpcPort: Int, enabled: Bool) -> DownloadEngine {
        var cfg = EngineConfig(aria2Path: TestAria2.path, workDir: workDir, defaultDownloadDir: dl, rpcSecret: "abn-test")
        cfg.useSegmentProtocol = true
        cfg.rpcPort = rpcPort
        cfg.maxConcurrentDownloads = 3
        cfg.defaultConnections = 2
        cfg.segmentPartsDir = workDir + "/parts"
        cfg.btEnabled = enabled
        cfg.pollIntervalMs = 100
        return DownloadEngine(config: cfg, store: TaskStore(filePath: workDir + "/tasks.json"))
    }

    // MARK: R-07 连接数上限 64

    func testConnectionLimitClampedTo64() {
        XCTAssertEqual(TaskParameterLimits.clampConnections(99999, fallback: 8), 64)
        XCTAssertEqual(TaskParameterLimits.clampConnections(64, fallback: 8), 64)
        XCTAssertEqual(TaskParameterLimits.clampConnections(65, fallback: 8), 64)
        XCTAssertEqual(TaskParameterLimits.clampConnections(0, fallback: 8), 8)
        XCTAssertEqual(TaskParameterLimits.clampConnections(-5, fallback: 8), 8)
        XCTAssertEqual(SegmentHttpDownloader.initialPartCount(totalLength: 1024 * 1024 * 1024, maxConnections: 99999, minSplitSize: 256 * 1024), 64)
    }

    // MARK: R-08 目录被删/只读时尽早给出中文提示

    func testDirectoryRemovedMidDownloadFailsFastWithChineseHint() async throws {
        let workDir = tempDir("r08")
        defer { try? FileManager.default.removeItem(atPath: workDir) }
        let dl = workDir + "/dl"
        let parts = workDir + "/parts"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: parts, withIntermediateDirectories: true)
        let server = try TestFileServer()
        defer { server.dispose() }
        server.addFile("dirslow.bin", payload(2 * 1024 * 1024), chunkBytes: 16 * 1024, chunkDelayMs: 30)
        var opts = SegmentDownloadOptions(url: server.url("dirslow.bin"), directory: dl)
        opts.fileName = "dirslow.bin"
        opts.partsDirectory = parts
        opts.partKey = "abn-r08"
        opts.maxConnections = 1
        opts.maxRetries = 12
        opts.stallTimeout = 30

        let d = SegmentHttpDownloader()
        defer { d.dispose() }
        let start = Date()
        let task = Task {
            do {
                _ = try await d.download(opts, ct: CancellationToken())
                return "completed"
            } catch {
                return error.localizedDescription
            }
        }
        try await Task.sleep(nanoseconds: 400_000_000)
        try FileManager.default.removeItem(atPath: dl)  // 删掉保存目录；断点在独立 parts 目录仍可用
        let message = await task.value
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertNotEqual(message, "completed")
        XCTAssertTrue(message.contains("目录") && message.contains("继续"), "提示应中文可操作，实际：\(message)")
        XCTAssertLessThan(elapsed, 8, "应在下载中途尽早发现，而不是等全部下完，实际 \(elapsed)s")
        XCTAssertTrue(FileManager.default.fileExists(atPath: parts + "/abn-r08.kdpart"), "断点应保留")
    }

    // MARK: R-09 非法磁力拒绝

    func testInvalidMagnetRejectedByEngine() async throws {
        let workDir = tempDir("r09")
        defer { try? FileManager.default.removeItem(atPath: workDir) }
        let dl = workDir + "/dl"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        let engine = makeEngine(workDir, dl, rpcPort: freePort(), enabled: true)
        defer { Task { await engine.dispose() } }
        // 不需要真正启动 aria2：校验发生在前
        do {
            _ = try await engine.addTask(NewTaskRequest(urls: ["magnet:?xt=urn:btih:zz"], directory: dl))
            XCTFail("非法磁力应被拒绝")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("无效的磁力链接"), error.localizedDescription)
        }
    }

    // MARK: R-10 无校验器服务器同大小替换 → 头部指纹发现变化并从头下载新内容

    func testValidatorlessResumeDetectsSameSizeContentChange() async throws {
        let workDir = tempDir("r10")
        defer { try? FileManager.default.removeItem(atPath: workDir) }
        let dl = workDir + "/dl"
        let parts = workDir + "/parts"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: parts, withIntermediateDirectories: true)
        let total = 512 * 1024
        let oldData = payload(total, seed: 1)
        let newData = payload(total, seed: 2)
        let suffix = UUID().uuidString
        let path = "noetag-\(suffix).bin"
        let server = try TestFileServer()
        defer { server.dispose() }
        // 无 ETag / Last-Modified（不设这两个头），慢速便于中途取消
        server.addFile(path, oldData, headers: ["Cache-Control": "no-store"], chunkBytes: 16 * 1024, chunkDelayMs: 15)

        var opts = SegmentDownloadOptions(url: server.url(path), directory: dl)
        opts.fileName = "out.bin"
        opts.partsDirectory = parts
        opts.partKey = "abn-r10"
        opts.maxConnections = 1
        opts.maxRetries = 3
        opts.stallTimeout = 10

        let d1 = SegmentHttpDownloader()
        let ct = CancellationToken()
        let cancelled = AtomicBox(false)
        let progress: @Sendable (SegmentProgress) -> Void = { p in
            if p.completedLength >= 128 * 1024 && !cancelled.get() {
                cancelled.set(true)
                ct.cancel()
            }
        }
        do { _ = try await d1.download(opts, progress: progress, ct: ct) } catch KokonaError.cancelled {}
        d1.dispose()

        let statePath = parts + "/abn-r10.kdpart.state.json"
        let saved = try XCTUnwrap(SegmentHttpDownloader.tryLoadState(statePath))
        XCTAssertNotNil(saved.headDigest, "无校验器断点应记录头部内容指纹")
        XCTAssertEqual(saved.headDigestLength, 64 * 1024)

        // 服务端换成同大小但不同内容的新文件，仍不提供校验器
        server.addFile(path, newData, headers: ["Cache-Control": "no-store"], chunkBytes: 16 * 1024)

        let d2 = SegmentHttpDownloader()
        defer { d2.dispose() }
        let result = try await d2.download(opts, ct: CancellationToken())
        XCTAssertEqual(result.state, .completed)
        let written = try Data(contentsOf: URL(fileURLWithPath: dl + "/out.bin"))
        XCTAssertEqual(written, newData, "头部指纹不一致必须丢弃断点重下，不得新旧混合")
    }
}
