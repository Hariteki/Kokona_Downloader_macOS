import XCTest
import Darwin
@testable import KokonaCore

/// 收尾、Range 回退、文件名净化、FTP 端口、线程安全、限速输入等测试。
final class AuditP0Tests: XCTestCase {
    private func tempDir() -> String {
        let dir = NSTemporaryDirectory() + "kokona_p0_" + UUID().uuidString
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir
    }

    // MARK: - 文件名长度与净化

    func testLongExplicitAndHeaderNamesTruncatedByUTF8BytesKeepingExtension() {
        let longCJK = String(repeating: "汉", count: 200) + ".dmg"
        let sanitized = SegmentHttpDownloader.sanitize(longCJK)
        XCTAssertLessThanOrEqual(sanitized.utf8.count, ContentDispositionParser.maxFileNameBytes)
        XCTAssertTrue(sanitized.hasSuffix(".dmg"))
        XCTAssertFalse(sanitized.isEmpty)

        let picked = FileNameResolver.pick(explicit: longCJK, url: "http://x/a.zip")
        XCTAssertLessThanOrEqual(picked.utf8.count, ContentDispositionParser.maxFileNameBytes)
        XCTAssertTrue(picked.hasSuffix(".dmg"))

        let emoji = String(repeating: "👨‍👩‍👧‍👦", count: 80) + ".zip"
        let s2 = ContentDispositionParser.sanitizeExplicit(emoji)
        XCTAssertNotNil(s2)
        XCTAssertLessThanOrEqual(s2!.utf8.count, ContentDispositionParser.maxFileNameBytes)
        XCTAssertTrue(s2!.hasSuffix(".zip"))

        let header = "attachment; filename=\"" + String(repeating: "中", count: 200) + ".pdf\""
        let fromHeader = ContentDispositionParser.parseFileName(header)
        XCTAssertNotNil(fromHeader)
        XCTAssertLessThanOrEqual(fromHeader!.utf8.count, ContentDispositionParser.maxFileNameBytes)
        XCTAssertTrue(fromHeader!.hasSuffix(".pdf"))
    }

    func testBidiAndZeroWidthCharactersRemovedEverywhere() {
        let crafted = "invoice\u{202E}fdp.exe\u{200B}"
        XCTAssertEqual(SegmentHttpDownloader.sanitize(crafted), "invoicefdp.exe")
        XCTAssertEqual(ContentDispositionParser.sanitizeExplicit("a\u{200B}b\u{202E}c.txt"), "abc.txt")
        XCTAssertEqual(ContentDispositionParser.parseFileName("attachment; filename=\"a\u{202E}b\u{200B}.pdf\""), "ab.pdf")
        XCTAssertEqual(ContentDispositionParser.parseFileName("attachment; filename*=UTF-8''%E2%80%AEevil.pdf"), "evil.pdf")
        XCTAssertEqual(ContentDispositionParser.parseFileName("attachment; filename=\"safe.pdf\"; filename*=UTF-8''%E2%80%AE%E2%80%8Bbad.pdf"), "bad.pdf")
    }

    // MARK: - 落盘收尾失败处理

    func testFinalizeRenameFailurePreservesPartAndState() async throws {
        let workDir = tempDir()
        let dl = workDir + "/dl"
        let parts = workDir + "/parts"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: parts, withIntermediateDirectories: true)
        defer {
            chmod(dl, 0o755)
            try? FileManager.default.removeItem(atPath: workDir)
        }

        let server = try TestFileServer()
        defer { server.dispose() }
        let payload = Data(repeating: 0x5A, count: 4096)
        server.addFile("blocked.bin", payload)

        var opts = SegmentDownloadOptions(url: server.url("blocked.bin"), directory: dl)
        opts.fileName = "blocked.bin"
        opts.partsDirectory = parts
        opts.partKey = "c01-blocked"
        opts.maxConnections = 1

        // 目标目录只读，改名必失败：不得谎报完成，要保留断点和状态
        XCTAssertEqual(chmod(dl, 0o555), 0)
        let d = SegmentHttpDownloader()
        defer { d.dispose() }
        do {
            _ = try await d.download(opts, ct: CancellationToken())
            XCTFail("改名到只读目录应失败")
        } catch {
        }
        let part = parts + "/c01-blocked.kdpart"
        XCTAssertTrue(FileManager.default.fileExists(atPath: part), "失败后应保留 .kdpart")
        XCTAssertTrue(FileManager.default.fileExists(atPath: part + ".state.json"), "失败后应保留状态文件")
        let leftover = (try? FileManager.default.contentsOfDirectory(atPath: dl)) ?? []
        XCTAssertFalse(leftover.contains("blocked.bin"), "不得留下看似已完成的文件")
    }

    func testMoveByCopyFailureDoesNotDeleteExistingTarget() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let src = dir + "/src.kdpart"
        let dst = dir + "/existing.bin"
        try Data("new".utf8).write(to: URL(fileURLWithPath: src))
        try Data("precious".utf8).write(to: URL(fileURLWithPath: dst))

        XCTAssertThrowsError(try SegmentHttpDownloader.moveByCopy(src, dst, overwrite: false))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: dst)), Data("precious".utf8), "已存在的目标文件不得被删除")
        XCTAssertTrue(FileManager.default.fileExists(atPath: src))

        try SegmentHttpDownloader.moveByCopy(src, dst, overwrite: true)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: dst)), Data("new".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: src))
    }

    func testMoveFileAtomicThrowsNonExistsErrors() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let src = dir + "/src.kdpart"
        let blocker = dir + "/not-a-directory"
        try Data("data".utf8).write(to: URL(fileURLWithPath: src))
        try Data("x".utf8).write(to: URL(fileURLWithPath: blocker))

        do {
            try SegmentHttpDownloader.moveFileAtomic(src, blocker + "/out.bin", overwrite: false)
            XCTFail("目标父路径是文件时应抛错")
        } catch {
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: src))
    }

    // MARK: - 显式同名不被丢弃

    func testExplicitFileNameSameAsUrlIsPreservedOverContentDisposition() async throws {
        let workDir = tempDir()
        let dl = workDir + "/dl"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workDir) }

        let server = try TestFileServer()
        defer { server.dispose() }
        let payload = Data("explicit-body".utf8)
        server.addFile("files/same.bin", payload,
                       headers: ["Content-Disposition": "attachment; filename=\"server-other.bin\""])

        var opts = SegmentDownloadOptions(url: server.url("files/same.bin"), directory: dl)
        opts.fileName = "same.bin"
        opts.fileNameIsExplicit = true
        opts.partKey = "explicit-same"
        opts.maxConnections = 1

        let d = SegmentHttpDownloader()
        defer { d.dispose() }
        let result = try await d.download(opts, ct: CancellationToken())
        XCTAssertEqual(result.state, .completed)
        XCTAssertEqual(result.filePath, dl + "/same.bin")
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: dl + "/same.bin")), payload)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dl + "/server-other.bin"))
    }

    // MARK: - 200 回退数据对齐

    func testResumeWith200FallbackPreservesBytesAcrossChunkBoundary() async throws {
        let workDir = tempDir()
        let dl = workDir + "/dl"
        let parts = workDir + "/parts"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: parts, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workDir) }

        let total = 200 * 1024
        var bytes = [UInt8](repeating: 0, count: total)
        var state: UInt64 = 12345
        for i in 0..<total {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            bytes[i] = UInt8((state >> 33) & 0xFF)
        }
        let payload = Data(bytes)

        let server = try TestFileServer()
        defer { server.dispose() }
        // 服务端忽略 Range 返回 200，续传起点落在 16KB 块中间
        server.addFile("fallback.bin", payload, chunkBytes: 16 * 1024, ignoreRange: true)

        let url = server.url("fallback.bin")
        let start: Int64 = 50_000
        let part = parts + "/c12-fallback.kdpart"
        // 前 start 字节已就绪，后面留空
        var fileData = Data(count: total)
        fileData.replaceSubrange(0..<Int(start), with: payload.prefix(Int(start)))
        try fileData.write(to: URL(fileURLWithPath: part))

        var st = SegmentStateFile()
        st.url = url
        st.filePath = dl + "/fallback.bin"
        st.totalLength = Int64(total)
        st.rangesSupported = false
        st.segments = [ChunkTable.Segment(id: 0, start: 0, end: Int64(total), written: start, nextId: -1)]
        let stateData = try JSONEncoder().encode(st)
        try stateData.write(to: URL(fileURLWithPath: part + ".state.json"))

        var opts = SegmentDownloadOptions(url: url, directory: dl)
        opts.partsDirectory = parts
        opts.partKey = "c12-fallback"
        opts.fileName = "fallback.bin"
        opts.maxConnections = 1
        opts.minSplitSize = Int64.max

        let d = SegmentHttpDownloader()
        defer { d.dispose() }
        let result = try await d.download(opts, ct: CancellationToken())
        XCTAssertEqual(result.state, .completed)
        XCTAssertEqual(result.filePath, dl + "/fallback.bin")
        let written = try Data(contentsOf: URL(fileURLWithPath: dl + "/fallback.bin"))
        XCTAssertEqual(written.count, payload.count)
        XCTAssertEqual(written, payload, "200 回退跳过前缀后必须逐字节一致，不得丢失跨块剩余字节")
    }

    // MARK: - FTP 端口与 PASV 字段校验

    func testFtpPasvMalformedFieldsThrowInsteadOfCrashing() {
        XCTAssertThrowsError(try FtpConnection.parsePasv("227 Entering Passive Mode (999,0,0,1,1,1)"))
        XCTAssertThrowsError(try FtpConnection.parsePasv("227 Entering Passive Mode (127,0,0,1,999,1)"))
        XCTAssertThrowsError(try FtpConnection.parsePasv("227 Entering Passive Mode (127,0,0,1,0,0)"))
        XCTAssertThrowsError(try FtpConnection.parsePasv("227 Entering Passive Mode (127,0,0,1,-1,1)"))
        let parsed = try? FtpConnection.parsePasv("227 Entering Passive Mode (127,0,0,1,195,80)")
        XCTAssertEqual(parsed?.host, "127.0.0.1")
        XCTAssertEqual(parsed?.port, 195 * 256 + 80)
    }

    func testFtpConnectWithOutOfRangePortThrows() async {
        guard let uri = URL(string: "ftp://127.0.0.1:99999/file.bin") else {
            // Foundation 直接拒绝该 URL 也属于安全路径
            return
        }
        do {
            let c = try await FtpConnection.connect(uri: uri)
            c.dispose()
            XCTFail("端口越界应抛出 FtpException")
        } catch is FtpException {
        } catch {
            XCTFail("应抛出 FtpException，实际为 \(error)")
        }
    }

    // MARK: - 任务对象发布副本

    func testTaskManagerSnapshotAndAddReturnCopies() async {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let manager = SegmentTaskManager(defaultDir: dir, defaultConnections: 1, maxConcurrent: 2)
        let gid = "seg-copy-test"
        let info = manager.add(gid, taskNumber: 1,
                               req: NewTaskRequest(urls: ["http://127.0.0.1:1/a.bin"], directory: dir,
                                                   fileName: "a.bin", connections: 1))
        info.name = "MUTATED-BY-CALLER"
        info.state = .failed
        let got = manager.get(gid)
        XCTAssertNotNil(got)
        XCTAssertEqual(got?.name, "a.bin", "add 返回值必须与内部对象隔离")
        XCTAssertNotEqual(got?.state, .failed)

        got?.name = "MUTATED-AGAIN"
        let snap = manager.snapshot().first
        XCTAssertEqual(snap?.name, "a.bin", "snapshot/get 返回值必须为锁内副本")
        await manager.dispose()
    }

    // MARK: - 随包 aria2 兼容性

    func testBundledAria2RunsWithLegacyProviderAndTargetsMacOS13() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let aria2 = root.appendingPathComponent("vendor/aria2/aria2c").path
        XCTAssertTrue(FileManager.default.isExecutableFile(atPath: aria2))
        XCTAssertTrue(AppHost.isAria2Executable(aria2), "随包 aria2 必须可实际启动（含 legacy provider 模块）")
        XCTAssertFalse(AppHost.isAria2Executable("/nonexistent/aria2c"))

        let otool = Process()
        otool.executableURL = URL(fileURLWithPath: "/usr/bin/otool")
        otool.arguments = ["-l", aria2]
        let pipe = Pipe()
        otool.standardOutput = pipe
        otool.standardError = FileHandle.nullDevice
        try otool.run()
        otool.waitUntilExit()
        let text = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        let minos = text.split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { $0.hasPrefix("minos ") }
            .map { String($0.dropFirst("minos ".count)) }
        let version = try XCTUnwrap(minos)
        let parts = version.split(separator: ".").compactMap { Int($0) }
        XCTAssertFalse(parts.isEmpty)
        XCTAssertLessThanOrEqual(parts[0], 13, "随包 aria2 的最低系统版本不得高于 macOS 13（实际 \(version)）")
    }

    // MARK: - 孤儿断点年龄 / 暂停排队任务

    func testSweepOrphanPartsOnlyRemovesOldFiles() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let fresh = dir + "/seg-fresh.kdpart"
        let old = dir + "/seg-old.kdpart"
        try Data([1, 2, 3]).write(to: URL(fileURLWithPath: fresh))
        try Data([1, 2, 3]).write(to: URL(fileURLWithPath: old))
        let oldDate = Date().addingTimeInterval(-48 * 3600)
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: old)

        let manager = SegmentTaskManager(defaultDir: dir, defaultConnections: 1, partsDir: dir)
        let removed = manager.sweepOrphanParts(known: [], minAge: 24 * 3600)
        XCTAssertEqual(removed, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fresh), "24h 内的新断点不应被清理")
        XCTAssertFalse(FileManager.default.fileExists(atPath: old), "超过 24h 的旧断点应被清理")
    }

    func testPauseWaitingTaskRemovesFromPending() async throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let server = try TestFileServer()
        defer { server.dispose() }
        server.addFile("slow.bin", Data(repeating: 1, count: 1024 * 1024), chunkBytes: 32 * 1024, chunkDelayMs: 60)

        let manager = SegmentTaskManager(defaultDir: dir, defaultConnections: 1, maxConcurrent: 1, partsDir: dir)
        _ = manager.add("seg-run", taskNumber: 1,
                        req: NewTaskRequest(urls: [server.url("slow.bin")], directory: dir, connections: 1))
        _ = manager.add("seg-queued", taskNumber: 2,
                        req: NewTaskRequest(urls: [server.url("slow.bin?q=2")], directory: dir, connections: 1))
        manager.pause("seg-queued")
        XCTAssertEqual(manager.get("seg-queued")?.state, .paused)

        // 触发 pumpQueue 后，被暂停的排队任务不得自动启动
        manager.pause("seg-run")
        try? await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertEqual(manager.get("seg-queued")?.state, .paused)
        await manager.dispose()
    }

    // MARK: - 限速输入溢出

    func testSpeedLimitParserRejectsOverflowAndInvalidValues() {
        XCTAssertNil(SpeedLimitParser.bytesPerSecond(fromMBText: "1e20"))
        XCTAssertNil(SpeedLimitParser.bytesPerSecond(fromMBText: "1e300"))
        XCTAssertNil(SpeedLimitParser.bytesPerSecond(fromMBText: "-1"))
        XCTAssertNil(SpeedLimitParser.bytesPerSecond(fromMBText: "nan"))
        XCTAssertNil(SpeedLimitParser.bytesPerSecond(fromMBText: "inf"))
        XCTAssertEqual(SpeedLimitParser.bytesPerSecond(fromMBText: ""), 0)
        XCTAssertEqual(SpeedLimitParser.bytesPerSecond(fromMBText: "0"), 0)
        XCTAssertEqual(SpeedLimitParser.bytesPerSecond(fromMBText: "1"), 1024 * 1024)
        XCTAssertEqual(SpeedLimitParser.bytesPerSecond(fromMBText: "1.5"), Int64((1.5 * 1024 * 1024).rounded()))
        // 2^43 MB 是 Int64 舍入边界，必须拒绝，不能溢出 trap
        XCTAssertNil(SpeedLimitParser.bytesPerSecond(fromMBText: "8796093022208"))
        XCTAssertNil(SpeedLimitParser.bytesPerSecond(fromMBText: "8796093022207.9999"))
        XCTAssertEqual(SpeedLimitParser.bytesPerSecond(fromMBText: "8796093022207"),
                       Int64(8796093022207) * 1024 * 1024)
    }
}
