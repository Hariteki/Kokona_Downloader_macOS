import XCTest
@testable import KokonaCore

final class TaskStoreRecoveryTests: XCTestCase {
    private let root = NSTemporaryDirectory() + "kokona-restore-" + UUID().uuidString
    private var path: String { root + "/tasks.json" }
    private var part: String { root + "/parts/seg-2.kdpart" }

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(atPath: root + "/parts", withIntermediateDirectories: true)
        for file in [part, part + ".state.json"] {
            try Data("preserve".utf8).write(to: URL(fileURLWithPath: file))
            try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-25 * 3600)],
                                                  ofItemAtPath: file)
        }
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(atPath: root)
    }

    private func runEngine(_ store: TaskStore) async throws {
        var config = EngineConfig(aria2Path: root + "/unused", workDir: root,
                                  defaultDownloadDir: root, rpcSecret: "test")
        config.useSegmentProtocol = true
        config.segmentPartsDir = root + "/parts"
        config.btEnabled = false
        let engine = DownloadEngine(config: config, store: store)
        try await engine.start()
        await engine.dispose()
        store.saveNow()
    }

    func testDamagedRowPreservesOriginalAndUnmatchedPartsAcrossRestarts() async throws {
        let url = URL(fileURLWithPath: path)
        let row = TaskMeta(gid: "valid", taskNumber: 1, name: "test", urls: [])
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let original = Data(("[ " + String(decoding: try encoder.encode(row), as: UTF8.self) + ", {} ]").utf8)
        try original.write(to: url)
        let store = TaskStore(filePath: path)
        XCTAssertNotNil(store.getMeta("valid"))
        store.addMeta("new", meta: TaskMeta(gid: "new", taskNumber: 3, name: "new", urls: []))
        try await runEngine(store)
        XCTAssertEqual(try Data(contentsOf: url), original)
        for file in [part, part + ".state.json"] {
            XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: file)), Data("preserve".utf8))
        }
        let reopened = TaskStore(filePath: path)
        XCTAssertTrue(reopened.loadIncomplete)
        XCTAssertNotNil(reopened.getMeta("new"))
        try encoder.encode([row, TaskMeta(gid: "seg-2", taskNumber: 2, name: "old", urls: [])]).write(to: url)
        let repaired = TaskStore(filePath: path)
        repaired.saveNow()
        XCTAssertFalse(FileManager.default.fileExists(atPath: path + ".recovery"))
        XCTAssertEqual(TaskStore(filePath: path).all().count, 3)
    }

    func testMissingStoreAndInvalidJSONDoNotAuthorizeCleanup() async throws {
        let url = URL(fileURLWithPath: path)
        try await runEngine(TaskStore(filePath: path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: part))
        let broken = Data("[".utf8)
        try broken.write(to: url)
        try await runEngine(TaskStore(filePath: path))
        XCTAssertEqual(try Data(contentsOf: url), broken)
        XCTAssertTrue(FileManager.default.fileExists(atPath: part))
        XCTAssertTrue(FileManager.default.fileExists(atPath: part + ".state.json"))
    }

    func testValidEmptyStoreStillCleansOldOrphanParts() async throws {
        try Data("[]".utf8).write(to: URL(fileURLWithPath: path))
        try await runEngine(TaskStore(filePath: path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: part))
        XCTAssertFalse(FileManager.default.fileExists(atPath: part + ".state.json"))
    }
}
