import XCTest
@testable import KokonaCore

final class ApiContractTests: XCTestCase {
    func testFixedTimeEquals() {
        XCTAssertTrue(ApiServer.fixedTimeEquals("abc", "abc"))
        XCTAssertFalse(ApiServer.fixedTimeEquals("abc", "abd"))
        XCTAssertFalse(ApiServer.fixedTimeEquals("abc", "abcd"))
    }

    func testTrustedOrigins() {
        XCTAssertTrue(ApiServer.isTrustedOrigin(nil))
        XCTAssertTrue(ApiServer.isTrustedOrigin(""))
        XCTAssertTrue(ApiServer.isTrustedOrigin("chrome-extension://abcdef"))
        XCTAssertTrue(ApiServer.isTrustedOrigin("moz-extension://abcdef"))
        XCTAssertTrue(ApiServer.isTrustedOrigin("http://127.0.0.1:16800"))
        XCTAssertTrue(ApiServer.isTrustedOrigin("http://localhost:16800"))
        XCTAssertFalse(ApiServer.isTrustedOrigin("https://evil.example.com"))
        XCTAssertFalse(ApiServer.isTrustedOrigin("http://127.0.0.1.evil.com"))
    }

    private func makeVersionBundle(plist: [String: Any]) throws -> Bundle {
        let dir = NSTemporaryDirectory() + "/kokona-version-\(UUID().uuidString).app"
        let contents = dir + "/Contents"
        try FileManager.default.createDirectory(atPath: contents, withIntermediateDirectories: true)
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try data.write(to: URL(fileURLWithPath: contents + "/Info.plist"))
        addTeardownBlock { try? FileManager.default.removeItem(atPath: dir) }
        return try XCTUnwrap(Bundle(path: dir))
    }

    func testResolvedVersionReadsBundleShortVersionString() throws {
        let bundle = try makeVersionBundle(plist: ["CFBundleShortVersionString": "9.8.7"])
        XCTAssertEqual(ApiServer.resolvedVersion(in: bundle), "9.8.7")

        let padded = try makeVersionBundle(plist: ["CFBundleShortVersionString": "  2.3.4  "])
        XCTAssertEqual(ApiServer.resolvedVersion(in: padded), "2.3.4")
    }

    func testResolvedVersionFallsBackWhenMissingOrEmpty() throws {
        let missing = try makeVersionBundle(plist: ["CFBundleName": "NoVersion"])
        XCTAssertEqual(ApiServer.resolvedVersion(in: missing), ApiServer.appVersion)
        let empty = try makeVersionBundle(plist: ["CFBundleShortVersionString": ""])
        XCTAssertEqual(ApiServer.resolvedVersion(in: empty), ApiServer.appVersion)
        let blank = try makeVersionBundle(plist: ["CFBundleShortVersionString": "   "])
        XCTAssertEqual(ApiServer.resolvedVersion(in: blank), ApiServer.appVersion)
        XCTAssertEqual(ApiServer.appVersion, "1.0.3")
    }

    func testResolvedAppVersionFallsBackOutsideAppBundle() {
        // 测试宿主不是 .app 包，必须回退到构建常量
        XCTAssertEqual(ApiServer.resolvedAppVersion, "1.0.3")
    }

    func testApiTaskDtoFrom() {
        var t = DownloadTaskInfo()
        t.gid = "seg-123"
        t.name = "a.bin"
        t.state = .active
        t.totalLength = 1000
        t.completedLength = 250
        t.downloadSpeed = 100
        let dto = ApiTaskDto.from(t)
        XCTAssertEqual(dto.state, "active")
        XCTAssertEqual(dto.progress, 25.0)
        XCTAssertEqual(dto.gid, "seg-123")
    }

    func testAllUrlsDedup() {
        var req = ApiDownloadRequest()
        req.url = "https://a.example/x"
        req.urls = ["https://a.example/x", "https://b.example/y"]
        XCTAssertEqual(req.allUrls(), ["https://a.example/x", "https://b.example/y"])
    }
}
