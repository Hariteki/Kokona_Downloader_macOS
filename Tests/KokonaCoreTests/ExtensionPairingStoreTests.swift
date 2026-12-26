import XCTest
@testable import KokonaCore

final class ExtensionPairingStoreTests: XCTestCase {
    private let extId = ExtensionPairingStore.officialExtensionId

    func testIssueValidateAndRevoke() {
        let store = ExtensionPairingStore(filePath: nil)
        let token = store.issue(extensionId: extId, installId: "install-a")
        XCTAssertEqual(token.count, 64)
        XCTAssertTrue(store.validate(token))
        XCTAssertFalse(store.validate("not-a-token"))
        XCTAssertFalse(store.validate(""))
        XCTAssertEqual(store.count, 1)

        store.revokeAll()
        XCTAssertEqual(store.count, 0)
        XCTAssertFalse(store.validate(token))
    }

    func testReissueReplacesOldTokenForSameInstall() {
        let store = ExtensionPairingStore(filePath: nil)
        let first = store.issue(extensionId: extId, installId: "install-a")
        let second = store.issue(extensionId: extId, installId: "install-a")
        XCTAssertNotEqual(first, second)
        XCTAssertFalse(store.validate(first), "同一安装重新配对后旧令牌应失效")
        XCTAssertTrue(store.validate(second))
        XCTAssertEqual(store.count, 1)
    }

    func testTokenCapEvictsLeastRecentlyUsed() {
        let store = ExtensionPairingStore(filePath: nil)
        var tokens: [String] = []
        for i in 0..<(ExtensionPairingStore.maxTokens + 2) {
            tokens.append(store.issue(extensionId: extId, installId: "install-\(i)"))
        }
        XCTAssertEqual(store.count, ExtensionPairingStore.maxTokens)
        XCTAssertFalse(store.validate(tokens[0]), "最旧的令牌应被淘汰")
        XCTAssertFalse(store.validate(tokens[1]), "最旧的令牌应被淘汰")
        XCTAssertTrue(store.validate(tokens.last!))
    }

    func testPersistenceHashesTokenAndReloads() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("kokona-pair-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let file = dir + "/extension_tokens.json"

        let store = ExtensionPairingStore(filePath: file)
        let token = store.issue(extensionId: extId, installId: "install-persist")
        let raw = try String(contentsOfFile: file, encoding: .utf8)
        XCTAssertFalse(raw.contains(token), "落盘文件不应包含明文令牌")
        let attrs = try FileManager.default.attributesOfItem(atPath: file)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue ?? 0
        XCTAssertEqual(perms & 0o777, 0o600, "令牌文件权限应为 0600")

        let reloaded = ExtensionPairingStore(filePath: file)
        XCTAssertTrue(reloaded.validate(token), "重启后应能恢复已配对令牌")
        XCTAssertEqual(reloaded.count, 1)

        reloaded.revokeAll()
        let afterRevoke = ExtensionPairingStore(filePath: file)
        XCTAssertEqual(afterRevoke.count, 0)
        XCTAssertFalse(afterRevoke.validate(token))
    }
}
