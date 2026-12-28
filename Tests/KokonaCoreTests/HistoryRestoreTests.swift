import XCTest
import Network
@testable import KokonaCore

/// 已完成/失败历史要跨重启恢复，按上限裁剪旧行，且不覆盖 live 任务。
final class HistoryRestoreTests: XCTestCase {
    private func tempDir() -> String {
        let dir = "/tmp/kokona_c42_" + UUID().uuidString
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir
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

    private func makeEngine(workDir: String, dl: String, store: TaskStore) -> DownloadEngine {
        var cfg = EngineConfig(aria2Path: "/nonexistent/kokona-c42-aria2c", workDir: workDir,
                               defaultDownloadDir: dl, rpcSecret: "test-secret-c42")
        cfg.rpcPort = freePort()
        cfg.useSegmentProtocol = true
        cfg.segmentPartsDir = workDir + "/parts"
        cfg.btEnabled = false
        cfg.pollIntervalMs = 100
        return DownloadEngine(config: cfg, store: store)
    }

    private func waitForFirstPoll(_ events: AtomicBox<[EngineEvent]>, timeout: TimeInterval = 5) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if events.get().contains(where: { $0.kind == .statsUpdated }) { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return false
    }

    func testFinishedSnapshotOnlyFillsMissingBytesOnSuccess() async throws {
        let workDir = tempDir()
        defer { try? FileManager.default.removeItem(atPath: workDir) }
        let path = workDir + "/tasks.json"
        let store = TaskStore(filePath: path)
        for state in [TaskState.failed, .completed] {
            let task = DownloadTaskInfo()
            task.gid = state.rawValue
            task.state = state
            task.totalLength = 2048
            task.completedLength = 512
            store.addMeta(task.gid, meta: TaskMeta(gid: task.gid, taskNumber: 1, name: "sample", urls: []))
            store.updateFinished(task)
        }
        store.saveNow()
        let engine = makeEngine(workDir: workDir, dl: workDir, store: TaskStore(filePath: path))
        try await engine.start()
        let failed = await engine.getTask(TaskState.failed.rawValue)
        let completed = await engine.getTask(TaskState.completed.rawValue)
        XCTAssertEqual(failed?.completedLength, 512)
        XCTAssertEqual(failed?.progress, 0.25)
        XCTAssertEqual(completed?.completedLength, 2048)
        await engine.dispose()
    }

    func testCompletedAndFailedHistoryRestoredAfterRestart() async throws {
        let workDir = tempDir()
        let dl = workDir + "/dl"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workDir) }
        let storePath = workDir + "/tasks.json"
        let store1 = TaskStore(filePath: storePath)

        let base = Date(timeIntervalSince1970: 1_800_000_000)
        let doneGid = "seg-17000000000000001"
        let failedGid = "c42failed00000001"
        store1.addMeta(doneGid, meta: TaskMeta(
            gid: doneGid, taskNumber: 17_000_000_000_000_001, name: "done.bin",
            urls: ["http://example.invalid/done.bin"], referer: "http://example.invalid/",
            addedAt: base.addingTimeInterval(-300), finishedAt: base.addingTimeInterval(-200),
            finalState: TaskState.completed.rawValue, isBt: false,
            totalLength: 4096, completedLength: 4096,
            filePath: dl + "/done.bin", dir: dl, errorCode: 0, errorMessage: nil,
            speedLimit: 1024))
        store1.addMeta(failedGid, meta: TaskMeta(
            gid: failedGid, taskNumber: 17_000_000_000_000_002, name: "fail.bin",
            urls: ["http://example.invalid/fail.bin"],
            addedAt: base.addingTimeInterval(-150), finishedAt: base.addingTimeInterval(-100),
            finalState: TaskState.failed.rawValue, isBt: true,
            totalLength: 2048, completedLength: 512,
            filePath: dl + "/fail.bin", dir: dl, errorCode: 3, errorMessage: "network reset",
            speedLimit: 2048, infoHash: "ABCDEF0123456789"))
        store1.saveNow()

        let store2 = TaskStore(filePath: storePath)
        let engine = makeEngine(workDir: workDir, dl: dl, store: store2)
        defer { Task { await engine.dispose() } }
        let events = AtomicBox<[EngineEvent]>([])
        engine.onEvent { e in
            var cur = events.get()
            cur.append(e)
            events.set(cur)
        }
        try await engine.start()

        let restored = await engine.getAllTasks()
        XCTAssertEqual(restored.count, 2, "重启后历史任务未恢复：\(restored.map { $0.gid })")
        XCTAssertEqual(restored.map { $0.gid }, [failedGid, doneGid],
                       "终态历史应按 addedAt 倒序/终态优先返回")
        let done = try XCTUnwrap(restored.first { $0.gid == doneGid })
        XCTAssertEqual(done.state, .completed)
        XCTAssertEqual(done.name, "done.bin")
        XCTAssertEqual(done.dir, dl)
        XCTAssertEqual(done.filePath, dl + "/done.bin")
        XCTAssertEqual(done.urls, ["http://example.invalid/done.bin"])
        XCTAssertEqual(done.referer, "http://example.invalid/")
        XCTAssertEqual(done.totalLength, 4096)
        XCTAssertEqual(done.completedLength, 4096)
        XCTAssertEqual(done.speedLimit, 1024)
        XCTAssertEqual(done.addedAt, base.addingTimeInterval(-300))
        XCTAssertEqual(done.finishedAt, base.addingTimeInterval(-200))
        XCTAssertEqual(done.taskNumber, 17_000_000_000_000_001)

        let failed = try XCTUnwrap(restored.first { $0.gid == failedGid })
        XCTAssertEqual(failed.state, .failed)
        XCTAssertEqual(failed.errorCode, 3)
        XCTAssertEqual(failed.errorMessage, "network reset")
        XCTAssertTrue(failed.isBt)
        XCTAssertEqual(failed.infoHash?.lowercased(), "abcdef0123456789")
        XCTAssertEqual(failed.finishedAt, base.addingTimeInterval(-100))

        let doneViaGet = await engine.getTask(doneGid)
        XCTAssertEqual(doneViaGet?.gid, doneGid)
        XCTAssertEqual(doneViaGet?.state, .completed)
        let failedViaGet = await engine.getTask(failedGid)
        XCTAssertEqual(failedViaGet?.state, .failed)
        XCTAssertEqual(failedViaGet?.errorMessage, "network reset")

        let polled = await waitForFirstPoll(events)
        XCTAssertTrue(polled, "首轮轮询未发生")
        try? await Task.sleep(nanoseconds: 250_000_000)

        let changedRestored = events.get().filter {
            $0.kind == .taskChanged && ($0.task?.gid == doneGid || $0.task?.gid == failedGid)
        }
        XCTAssertTrue(changedRestored.isEmpty, "恢复的历史行不应在重启后产生假的状态迁移事件")

        let after = await engine.getAllTasks()
        XCTAssertEqual(after.first { $0.gid == doneGid }?.finishedAt, base.addingTimeInterval(-200),
                       "首次轮询改写了已完成任务的 finishedAt")
        XCTAssertEqual(after.first { $0.gid == failedGid }?.finishedAt, base.addingTimeInterval(-100),
                       "首次轮询改写了失败任务的 finishedAt")
        XCTAssertEqual(store2.getMeta(doneGid)?.finishedAt, base.addingTimeInterval(-200),
                       "tasks.json 中的 finishedAt 被改写为启动时刻")
        XCTAssertEqual(store2.getMeta(doneGid)?.finalState, TaskState.completed.rawValue)
        XCTAssertEqual(store2.all().count, 2)
    }

    /// 返回的任务对象必须是副本，调用方修改不能污染内部快照。
    func testReturnedTaskObjectsAreCopies() async throws {
        let workDir = tempDir()
        let dl = workDir + "/dl"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workDir) }
        let store = TaskStore(filePath: workDir + "/tasks.json")
        let gid = "seg-17000000000000009"
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        store.addMeta(gid, meta: TaskMeta(
            gid: gid, taskNumber: 17_000_000_000_000_009, name: "copy.bin",
            urls: ["http://example.invalid/copy.bin"], addedAt: base,
            finishedAt: base.addingTimeInterval(10), finalState: TaskState.completed.rawValue,
            totalLength: 10, completedLength: 10, filePath: dl + "/copy.bin", dir: dl))
        store.saveNow()

        let engine = makeEngine(workDir: workDir, dl: dl, store: store)
        defer { Task { await engine.dispose() } }
        try await engine.start()

        let first = await engine.getTask(gid)
        XCTAssertEqual(first?.name, "copy.bin")
        first?.name = "mutated.bin"
        let second = await engine.getTask(gid)
        XCTAssertEqual(second?.name, "copy.bin", "修改 getTask 返回值不得污染内部历史")

        let list = await engine.getAllTasks()
        list.first?.name = "mutated-list.bin"
        let again = await engine.getAllTasks()
        XCTAssertEqual(again.first?.name, "copy.bin", "修改 getAllTasks 返回值不得污染内部快照")
    }

    func testUnfinishedAndSeedingTasksAreNotTreatedAsFinishedHistory() async throws {
        let workDir = tempDir()
        let dl = workDir + "/dl"
        let parts = workDir + "/parts"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: parts, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workDir) }

        let store = TaskStore(filePath: workDir + "/tasks.json")
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        let liveGid = "seg-20000000000000001"
        try Data([1, 2, 3]).write(to: URL(fileURLWithPath: parts + "/" + liveGid + ".kdpart"))
        store.addMeta(liveGid, meta: TaskMeta(
            gid: liveGid, taskNumber: 20_000_000_000_000_001, name: "unfinished.bin",
            urls: ["http://example.invalid/unfinished.bin"], addedAt: base, dir: dl))
        let seedingGid = "seedc42000000001"
        store.addMeta(seedingGid, meta: TaskMeta(
            gid: seedingGid, taskNumber: 20_000_000_000_000_002, name: "seed.bin",
            urls: ["magnet:?xt=urn:btih:0123456789abcdef0123456789abcdef01234567"], addedAt: base,
            finishedAt: nil, finalState: TaskState.seeding.rawValue, isBt: true,
            totalLength: 1024, completedLength: 1024,
            filePath: dl + "/seed.bin", dir: dl, infoHash: "0123456789abcdef0123456789abcdef01234567"))
        let legacySeedingGid = "seedc42000000002"
        store.addMeta(legacySeedingGid, meta: TaskMeta(
            gid: legacySeedingGid, taskNumber: 20_000_000_000_000_003, name: "legacy-seed.bin",
            urls: [], addedAt: base, finishedAt: base.addingTimeInterval(-10),
            finalState: TaskState.seeding.rawValue, isBt: true,
            filePath: dl + "/legacy-seed.bin", dir: dl))
        let removedGid = "removedc42000001"
        store.addMeta(removedGid, meta: TaskMeta(
            gid: removedGid, taskNumber: 20_000_000_000_000_004, name: "removed.bin",
            urls: [], addedAt: base, finishedAt: base.addingTimeInterval(-5),
            finalState: TaskState.removed.rawValue, dir: dl))
        store.saveNow()

        let engine = makeEngine(workDir: workDir, dl: dl, store: store)
        defer { Task { await engine.dispose() } }
        try await engine.start()

        let all = await engine.getAllTasks()
        XCTAssertEqual(all.count, 1,
                       "只应恢复未完成的 paused 任务，历史不应包含未完成/做种/removed：\(all.map { "\($0.gid):\($0.state)" })")
        let live = try XCTUnwrap(all.first { $0.gid == liveGid })
        XCTAssertEqual(live.state, .paused)
        let seeded = await engine.getTask(seedingGid)
        XCTAssertNil(seeded)
        let legacySeeded = await engine.getTask(legacySeedingGid)
        XCTAssertNil(legacySeeded)
        let removed = await engine.getTask(removedGid)
        XCTAssertNil(removed)
        // 做种元数据必须保留在 tasks.json，供下次做种恢复
        XCTAssertNotNil(store.getMeta(seedingGid))
        XCTAssertEqual(store.getMeta(seedingGid)?.finalState, TaskState.seeding.rawValue)
        XCTAssertNotNil(store.getMeta(legacySeedingGid))
    }

    func testStartupRestoresAtMost200HistoryRowsAndCleansOlderStoreRows() async throws {
        let workDir = tempDir()
        let dl = workDir + "/dl"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workDir) }
        let storePath = workDir + "/tasks.json"
        let store = TaskStore(filePath: storePath)
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        let total = 250
        var gids: [String] = []
        for i in 0..<total {
            let gid = String(format: "c42old%04d", i)
            gids.append(gid)
            store.addMeta(gid, meta: TaskMeta(
                gid: gid, taskNumber: 3_000_000_000_000_000_000 + Int64(i), name: "old-\(i).bin",
                urls: ["http://example.invalid/old-\(i).bin"],
                addedAt: base.addingTimeInterval(Double(i)),
                finishedAt: base.addingTimeInterval(Double(i)),
                finalState: i % 2 == 0 ? TaskState.completed.rawValue : TaskState.failed.rawValue,
                totalLength: 100, completedLength: 100, filePath: dl + "/old-\(i).bin", dir: dl))
        }
        let unfinishedGid = "seg-30000000000000001"
        store.addMeta(unfinishedGid, meta: TaskMeta(
            gid: unfinishedGid, taskNumber: 30_000_000_000_000_001, name: "still-running.bin",
            urls: ["http://example.invalid/still.bin"], addedAt: base, dir: dl))
        store.saveNow()

        let engine = makeEngine(workDir: workDir, dl: dl, store: store)
        defer { Task { await engine.dispose() } }
        try await engine.start()

        let all = await engine.getAllTasks()
        // 200 条历史 + 1 条断点丢失的未完成任务（恢复为已暂停并带提示）
        let historyRows = all.filter { $0.gid != unfinishedGid }
        XCTAssertEqual(historyRows.count, 200, "内存历史应只保留最新 200 条，实际 \(historyRows.count)")
        let keptGids = Set(historyRows.map { $0.gid })
        for i in (total - 200)..<total {
            XCTAssertTrue(keptGids.contains(gids[i]), "应保留较新的历史行 \(gids[i])")
        }
        for i in 0..<(total - 200) {
            XCTAssertFalse(keptGids.contains(gids[i]), "超限旧历史行 \(gids[i]) 不应恢复")
            XCTAssertNil(store.getMeta(gids[i]), "超限旧历史行 \(gids[i]) 应从 store 清理")
        }
        let unfinished = all.first { $0.gid == unfinishedGid }
        XCTAssertEqual(unfinished?.state, .paused, "断点丢失的未完成任务应恢复为已暂停而不是消失")
        XCTAssertEqual(unfinished?.errorMessage, "断点文件缺失，点“继续”将从头下载")
        XCTAssertNotNil(store.getMeta(unfinishedGid), "未完成任务元数据不应被历史裁剪删除")
        XCTAssertEqual(store.all().count, 201, "store 应为 200 条历史 + 1 条未完成任务")

        let disk = TaskStore(filePath: storePath)
        XCTAssertEqual(disk.all().count, 201, "tasks.json 磁盘文件应同步清理超限旧行")
        XCTAssertNil(disk.getMeta(gids[0]), "tasks.json 中旧历史行未清理")
        XCTAssertNotNil(disk.getMeta(gids[total - 1]))
        XCTAssertNotNil(disk.getMeta(unfinishedGid))
    }

    func testLiveTaskWithCollidingHistoryGidWinsWithoutDuplicateOrOverwrite() async throws {
        let workDir = tempDir()
        let dl = workDir + "/dl"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workDir) }

        let server = try TestFileServer()
        defer { server.dispose() }
        server.addFile("collision.bin", Data(repeating: 9, count: 2 * 1024 * 1024),
                       chunkBytes: 8 * 1024, chunkDelayMs: 80)

        let store = TaskStore(filePath: workDir + "/tasks.json")
        let historyGid = "seg-100000000000000000"
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        store.addMeta(historyGid, meta: TaskMeta(
            gid: historyGid, taskNumber: 99_999_999_999_999_999, name: "old-completed.bin",
            urls: ["http://example.invalid/old.bin"], addedAt: base,
            finishedAt: base.addingTimeInterval(10), finalState: TaskState.completed.rawValue,
            totalLength: 4096, completedLength: 4096,
            filePath: dl + "/old-completed.bin", dir: dl))
        store.saveNow()

        let engine = makeEngine(workDir: workDir, dl: dl, store: store)
        defer { Task { await engine.dispose() } }
        try await engine.start()

        let before = await engine.getAllTasks()
        XCTAssertEqual(before.count, 1)
        XCTAssertEqual(before.first?.gid, historyGid)
        XCTAssertEqual(before.first?.state, .completed)

        let live = try await engine.addTask(NewTaskRequest(urls: [server.url("collision.bin")], directory: dl))
        XCTAssertEqual(live.gid, historyGid, "测试前提：新任务 gid 与历史行冲突")
        try? await engine.pause(live.gid)

        let deadline = Date().addingTimeInterval(5)
        var snapshot: [DownloadTaskInfo] = []
        while Date() < deadline {
            snapshot = await engine.getAllTasks()
            if let t = snapshot.first(where: { $0.gid == historyGid }), t.state != .completed { break }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        let rows = snapshot.filter { $0.gid == historyGid }
        XCTAssertEqual(rows.count, 1, "live 任务与历史同 gid 时不应重复返回")
        XCTAssertEqual(rows.first?.state, .paused, "历史行不应覆盖 live 任务")
        let viaGet = await engine.getTask(historyGid)
        XCTAssertEqual(viaGet?.state, .paused)
        XCTAssertNotEqual(viaGet?.name, "old-completed.bin")
        XCTAssertNil(store.getMeta(historyGid)?.finishedAt, "新 live 任务落盘的 meta 不应被历史行覆盖")
    }
}
