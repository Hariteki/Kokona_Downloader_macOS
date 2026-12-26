import XCTest
@testable import KokonaCore

/// remove 必须等运行中的 runner 退出后再删文件，否则状态会被写回、文件残留。
final class SegmentRemoveRaceTests: XCTestCase {
    /// 哨兵文件：防止空目录被整个删掉，掩盖"写回"问题。
    private static let sentinel = ".keep"

    private func tempDir(_ tag: String) -> String {
        let dir = NSTemporaryDirectory() + "kokona_c40_\(tag)_" + UUID().uuidString
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try? Data("keep".utf8).write(to: URL(fileURLWithPath: dir + "/" + SegmentRemoveRaceTests.sentinel))
        return dir
    }

    private func payload(_ size: Int) -> Data {
        var buf = [UInt8](repeating: 0, count: size)
        for i in 0..<size { buf[i] = UInt8((i * 41 + 13) & 0xFF) }
        return Data(buf)
    }

    private func waitForActive(_ manager: SegmentTaskManager, gid: String, timeoutMs: Int,
                               progress: Bool) async -> DownloadTaskInfo? {
        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000)
        while Date() < deadline {
            if let info = manager.get(gid), info.state == .active, !progress || info.completedLength > 0 {
                return info
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return nil
    }

    /// 等待这些路径持续不存在至少 stabilityMs，确认不是被写回前的短暂消失。
    private func waitForStableAbsence(_ paths: [String], timeoutMs: Int, stabilityMs: Int) async -> Bool {
        let fm = FileManager.default
        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000)
        var absentSince: Date?
        while Date() < deadline {
            if paths.allSatisfy({ !fm.fileExists(atPath: $0) }) {
                if let since = absentSince {
                    if Date().timeIntervalSince(since) * 1000 >= Double(stabilityMs) { return true }
                } else {
                    absentSince = Date()
                }
            } else {
                absentSince = nil
            }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return false
    }

    private func waitForAbsence(_ paths: [String], timeoutMs: Int) async -> Bool {
        let fm = FileManager.default
        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000)
        while Date() < deadline {
            if paths.allSatisfy({ !fm.fileExists(atPath: $0) }) { return true }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return paths.allSatisfy { !fm.fileExists(atPath: $0) }
    }

    private func files(_ dir: String) -> [String] {
        let fm = FileManager.default
        guard let en = fm.enumerator(atPath: dir) else { return [] }
        var rows: [String] = []
        for case let rel as String in en {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: dir + "/" + rel, isDirectory: &isDir), !isDir.boolValue else { continue }
            rows.append(rel)
        }
        return rows.sorted()
    }

    private func partPaths(_ gid: String, _ dir: String) -> (part: String, state: String) {
        let part = dir + "/" + gid + ".kdpart"
        return (part, part + ".state.json")
    }

    /// add 后立刻 remove：断点和状态文件不得残留或被重建，也不得再发网络请求。
    func testRemoveImmediatelyAfterAddLeavesNoPartFile() async throws {
        let dir = tempDir("add")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let server = try TestFileServer()
        defer { server.dispose() }

        server.addFile("race.bin", payload(512 * 1024), chunkBytes: 16 * 1024,
                       chunkDelayMs: 20, headerDelayMs: 200)

        let manager = SegmentTaskManager(defaultDir: dir, defaultConnections: 1, maxConcurrent: 1, partsDir: dir)
        let gid = "seg-c40-add-race"
        _ = manager.add(gid, taskNumber: 1,
                        req: NewTaskRequest(urls: [server.url("race.bin")], directory: dir, connections: 1))
        let removed = manager.remove(gid, deleteFile: true)
        XCTAssertTrue(removed, "add 之后立刻 remove 应成功摘除任务")

        let p = partPaths(gid, dir)
        let stable = await waitForStableAbsence([p.part, p.state], timeoutMs: 3000, stabilityMs: 500)
        XCTAssertTrue(stable, "remove 之后断点与状态文件应被删除且不再重建（残留：\(files(dir))）")
        XCTAssertEqual(files(dir), [Self.sentinel], "remove(deleteFile:) 后目标目录不应有任何残留文件")

        let countsAtClean = server.requestCount(for: "race.bin")
        try? await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertEqual(files(dir), [Self.sentinel], "remove 完成后 500ms 内目录不应再出现写入（\(files(dir))）")
        XCTAssertEqual(server.requestCount(for: "race.bin"), countsAtClean,
                       "remove 之后不应再产生新的网络请求（\(countsAtClean) → \(server.requestCount(for: "race.bin"))）")
    }

    /// 运行中删除：必须等 runner 退出后再删文件，返回后 1s 内断点和目标文件都不在。
    func testRemoveDuringActiveDownloadDeletesAfterWorkerExits() async throws {
        let dir = tempDir("active")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let server = try TestFileServer()
        defer { server.dispose() }

        // 每块 30ms，保证删除时 runner 仍在写盘。
        server.addFile("slow.bin", payload(4 * 1024 * 1024), chunkBytes: 16 * 1024, chunkDelayMs: 30)

        let manager = SegmentTaskManager(defaultDir: dir, defaultConnections: 1, maxConcurrent: 1, partsDir: dir)
        let gid = "seg-c40-active"
        _ = manager.add(gid, taskNumber: 1,
                        req: NewTaskRequest(urls: [server.url("slow.bin")], directory: dir, connections: 1))
        let running = await waitForActive(manager, gid: gid, timeoutMs: 30_000, progress: true)
        XCTAssertNotNil(running, "任务没有进入 active 并产生进度")

        XCTAssertTrue(manager.remove(gid, deleteFile: true), "运行中删除应返回 true")

        let p = partPaths(gid, dir)
        let target = dir + "/slow.bin"
        let gone = await waitForAbsence([p.part, p.state], timeoutMs: 1000)
        XCTAssertTrue(gone, "删除后 1s 内断点与状态文件应被删除（残留：\(files(dir))）")
        XCTAssertFalse(FileManager.default.fileExists(atPath: target), "删除后目标文件不应存在")
        XCTAssertEqual(files(dir), [Self.sentinel], "删除后目标目录不应有任何残留文件（\(files(dir))）")

        let filesAtClean = files(dir)
        let countsAtClean = server.requestCount(for: "slow.bin")
        try? await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertEqual(files(dir), filesAtClean, "删除完成后目录不应继续增长（\(filesAtClean) → \(files(dir))）")
        XCTAssertEqual(server.requestCount(for: "slow.bin"), countsAtClean, "删除后不应再产生新的网络请求")
    }

    /// 下载中 remove(deleteFile: true) 不得删掉目录里预先存在的同名用户文件。
    func testRemoveDuringActiveDownloadDoesNotDeletePreexistingTarget() async throws {
        let dir = tempDir("c41")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let server = try TestFileServer()
        defer { server.dispose() }

        server.addFile("preexisting.bin", payload(2 * 1024 * 1024), chunkBytes: 16 * 1024, chunkDelayMs: 30)
        let target = dir + "/preexisting.bin"
        let userData = Data("user-owned-file".utf8)
        try userData.write(to: URL(fileURLWithPath: target))

        let manager = SegmentTaskManager(defaultDir: dir, defaultConnections: 1, maxConcurrent: 1, partsDir: dir)
        let gid = "seg-c41-active"
        _ = manager.add(gid, taskNumber: 1,
                        req: NewTaskRequest(urls: [server.url("preexisting.bin")], directory: dir, connections: 1))
        let running = await waitForActive(manager, gid: gid, timeoutMs: 30_000, progress: true)
        XCTAssertNotNil(running, "任务没有进入 active 并产生进度")

        XCTAssertTrue(manager.remove(gid, deleteFile: true), "运行中删除应返回 true")
        let p = partPaths(gid, dir)
        let gone = await waitForAbsence([p.part, p.state], timeoutMs: 3000)
        XCTAssertTrue(gone, "删除后断点与状态文件应被删除")
        XCTAssertTrue(FileManager.default.fileExists(atPath: target), "预先存在的同名用户文件不得被删除")
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: target)), userData,
                       "预先存在的同名用户文件内容不得被改写")
        await manager.dispose()
    }

    /// pauseAll 后立刻 remove：状态文件不得被收尾中的 runner 写回。
    func testRemoveAfterPauseAllDoesNotResurrectFiles() async throws {
        let dir = tempDir("pause")
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let server = try TestFileServer()
        defer { server.dispose() }

        server.addFile("paused.bin", payload(4 * 1024 * 1024), chunkBytes: 16 * 1024, chunkDelayMs: 30)

        let manager = SegmentTaskManager(defaultDir: dir, defaultConnections: 1, maxConcurrent: 1, partsDir: dir)
        let gid = "seg-c40-pause-remove"
        _ = manager.add(gid, taskNumber: 1,
                        req: NewTaskRequest(urls: [server.url("paused.bin")], directory: dir, connections: 1))
        let running = await waitForActive(manager, gid: gid, timeoutMs: 30_000, progress: true)
        XCTAssertNotNil(running, "任务没有进入 active 并产生进度")

        XCTAssertEqual(manager.pauseAll(), 1, "pauseAll 应暂停 1 个任务")
        XCTAssertTrue(manager.remove(gid, deleteFile: true), "pauseAll 之后 remove 应返回 true")

        let p = partPaths(gid, dir)
        let stable = await waitForStableAbsence([p.part, p.state], timeoutMs: 3000, stabilityMs: 500)
        XCTAssertTrue(stable, "remove 之后断点与状态文件应被删除且不再重建（残留：\(files(dir))）")
        XCTAssertEqual(files(dir), [Self.sentinel], "remove 之后目标目录不应有任何残留文件（\(files(dir))）")
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir + "/paused.bin"), "remove 之后目标文件不应存在")

        let countsAtClean = server.requestCount(for: "paused.bin")
        try? await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertEqual(files(dir), [Self.sentinel], "remove 完成后目录不应再出现写入（\(files(dir))）")
        XCTAssertEqual(server.requestCount(for: "paused.bin"), countsAtClean, "remove 之后不应再产生新的网络请求")
    }
}
