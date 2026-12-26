import XCTest
@testable import KokonaCore

/// tasks.json 不得明文落 Cookie / Authorization 等敏感请求头，权限应为 0600。
final class TaskStoreSensitiveHeaderTests: XCTestCase {
    private func tempDir() -> String {
        let dir = NSTemporaryDirectory() + "kokona_c49_" + UUID().uuidString
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir
    }

    private func readRaw(_ path: String) throws -> String {
        try String(contentsOfFile: path, encoding: .utf8)
    }

    private func perms(_ path: String) throws -> Int {
        let attrs = try FileManager.default.attributesOfItem(atPath: path)
        return (attrs[.posixPermissions] as? NSNumber)?.intValue ?? -1
    }

    private func makeMeta(gid: String, headers: [String]?) -> TaskMeta {
        TaskMeta(gid: gid, taskNumber: 1, name: "敏感头测试.bin",
                 urls: ["https://x.test/sensitive.bin"],
                 referer: "https://x.test/page", headers: headers,
                 addedAt: Date(timeIntervalSince1970: 1_767_000_000))
    }

    func testSensitiveHeadersAreNotWrittenToDisk() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let path = dir + "/tasks.json"
        let store = TaskStore(filePath: path)

        let headers = ["Cookie: session=abc", "Authorization: Bearer x", "User-Agent: UA1"]
        store.addMeta("g-sensitive", meta: makeMeta(gid: "g-sensitive", headers: headers))
        store.saveNow()

        let raw = try readRaw(path)
        XCTAssertFalse(raw.contains("Cookie:"), "磁盘上不应出现 Cookie 头：\(raw)")
        XCTAssertFalse(raw.contains("Authorization:"), "磁盘上不应出现 Authorization 头：\(raw)")
        XCTAssertTrue(raw.contains("User-Agent: UA1"), "非敏感头应保留：\(raw)")

        let inMemory = store.getMeta("g-sensitive")
        XCTAssertEqual(inMemory?.headers, headers, "内存中的 headers 不应被剥离")
    }

    func testTasksFilePermissionsAre0600() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let path = dir + "/tasks.json"
        let store = TaskStore(filePath: path)

        store.addMeta("g-perm", meta: makeMeta(gid: "g-perm", headers: ["Cookie: a=1"]))
        store.saveNow()

        XCTAssertEqual(try perms(path), 0o600, "tasks.json 应为 0600")
    }

    func testLegacyTasksFileWithSensitiveHeadersIsSanitizedAndTightened() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let path = dir + "/tasks.json"

        let legacy = """
        [
          {
            "gid" : "legacy-1",
            "taskNumber" : 7,
            "name" : "legacy.bin",
            "urls" : ["https://legacy.test/f.bin"],
            "referer" : "https://legacy.test/page",
            "headers" : ["Cookie: sid=secret", "User-Agent: UA-Legacy"],
            "addedAt" : "2026-01-02T03:04:05Z",
            "isBt" : false,
            "totalLength" : 100,
            "completedLength" : 100,
            "errorCode" : 0
          }
        ]
        """
        try legacy.write(toFile: path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path)
        XCTAssertEqual(try perms(path), 0o644, "前置条件：旧文件是 0644")

        let store = TaskStore(filePath: path)
        XCTAssertEqual(try perms(path), 0o600, "初始化后应把过宽的权限收紧到 0600")
        XCTAssertEqual(store.getMeta("legacy-1")?.headers?.count, 2, "旧文件应能正常解码")

        store.saveNow()
        XCTAssertEqual(try perms(path), 0o600, "覆盖保存后权限仍应为 0600")
        let raw = try readRaw(path)
        XCTAssertFalse(raw.contains("Cookie:"), "保存后磁盘上不应再有 Cookie：\(raw)")

        let reloaded = TaskStore(filePath: path).getMeta("legacy-1")
        XCTAssertEqual(reloaded?.name, "legacy.bin")
        XCTAssertEqual(reloaded?.urls, ["https://legacy.test/f.bin"])
        XCTAssertEqual(reloaded?.referer, "https://legacy.test/page")
        XCTAssertEqual(reloaded?.headers, ["User-Agent: UA-Legacy"], "非敏感头应保留")
    }

    func testRemovedTaskLeavesNoResidue() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let path = dir + "/tasks.json"
        let store = TaskStore(filePath: path)

        store.addMeta("g-del", meta: makeMeta(gid: "g-del", headers: ["Cookie: keep=no"]))
        store.saveNow()
        XCTAssertEqual(store.removeMany(["g-del"]), 1)
        store.saveNow()

        let raw = try readRaw(path)
        XCTAssertFalse(raw.contains("g-del"))
        XCTAssertFalse(raw.contains("Cookie:"))
    }

    /// 冒号前带空白/制表符的敏感头也要剥离（下载器会 trim 头名）。
    func testSensitiveHeadersWithWhitespaceBeforeColonAreStripped() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let path = dir + "/tasks.json"
        let store = TaskStore(filePath: path)

        let headers = [
            "Cookie : sid=secret-1",
            "Authorization\t: Bearer secret-2",
            "Proxy-Authorization : Basic secret-3",
            "User-Agent: UA-Keep"
        ]
        store.addMeta("g-ws", meta: makeMeta(gid: "g-ws", headers: headers))
        store.saveNow()

        let raw = try readRaw(path)
        XCTAssertFalse(raw.contains("secret-1"), "Cookie : 不应落盘：\(raw)")
        XCTAssertFalse(raw.contains("secret-2"), "Authorization\\t: 不应落盘：\(raw)")
        XCTAssertFalse(raw.contains("secret-3"), "Proxy-Authorization : 不应落盘：\(raw)")
        XCTAssertTrue(raw.contains("UA-Keep"), "非敏感头应保留：\(raw)")
        XCTAssertEqual(store.getMeta("g-ws")?.headers, headers, "内存中的 headers 不应被剥离")
    }

    func testConcurrentMetadataChangesPersistAll() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let path = dir + "/tasks.json"
        let store = TaskStore(filePath: path)
        let count = 48
        let metas = (0..<count).map { i in
            makeMeta(gid: "g-conc-\(i)", headers: ["User-Agent: UA-\(i)"])
        }

        DispatchQueue.concurrentPerform(iterations: count) { i in
            store.addMeta("g-conc-\(i)", meta: metas[i])
        }

        let deadline = Date().addingTimeInterval(3)
        var decoded: [TaskMeta] = []
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        while Date() < deadline {
            if let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
               let list = try? decoder.decode([TaskMeta].self, from: data) {
                decoded = list
                if list.count == count { break }
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        XCTAssertEqual(decoded.count, count, "防抖保存后应包含全部 \(count) 条元数据，实际 \(decoded.count)")
        XCTAssertEqual(Set(decoded.map { $0.gid }).count, count)
    }
}
