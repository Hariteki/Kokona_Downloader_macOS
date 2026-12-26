import XCTest
@testable import KokonaCore

/// 401/403 且无 Cookie 时给出"可能需要登录"提示。
final class NeedLoginHintTests: XCTestCase {
    func test403WithoutCookieGivesLoginHint() async throws {
        let server = try TestFileServer()
        defer { server.dispose() }
        server.addFile("secret.bin", Data("x".utf8), forbidUa: "Mozilla")

        let dir = NSTemporaryDirectory() + "kokona_login_" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }

        var opts = SegmentDownloadOptions(url: server.url("secret.bin"), directory: dir)
        opts.maxConnections = 1
        opts.userAgent = "Mozilla/5.0 (Windows NT 6.1; Trident/7.0; rv:11.0) like Gecko"

        let d = SegmentHttpDownloader()
        defer { d.dispose() }
        do {
            _ = try await d.download(opts, ct: CancellationToken())
            XCTFail("应抛错")
        } catch KokonaError.http(let msg) {
            XCTAssertTrue(msg.contains("403"), "msg=\(msg)")
            XCTAssertTrue(msg.contains("可能需要登录"), "msg=\(msg)")
        }
    }
}
