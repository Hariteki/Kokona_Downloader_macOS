import XCTest
@testable import KokonaCore

/// 续传前要校验远端是否变化：文件被换成"同长度、不同内容"时，拿旧断点拼下去会静默损坏。
final class RemoteChangeTests: XCTestCase {
    private static func payload(_ size: Int, seed: Int) -> Data {
        var buf = [UInt8](repeating: 0, count: size)
        var rng = SystemRandomNumberGenerator()
        var state = UInt64(seed)
        for i in 0..<size {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            buf[i] = UInt8((state >> 33) & 0xFF)
        }
        return Data(buf)
    }

    private func options(_ server: TestFileServer, _ dir: String, _ parts: String, _ key: String) -> SegmentDownloadOptions {
        var o = SegmentDownloadOptions(url: server.url("v.bin"), directory: dir)
        o.fileName = "v.bin"
        o.partsDirectory = parts
        o.partKey = key
        o.maxConnections = 1
        return o
    }

    private func partialDownload(_ opts: SegmentDownloadOptions, stopAt: Int64) async throws {
        let d = SegmentHttpDownloader()
        let ct = CancellationToken()
        let progress: @Sendable (SegmentProgress) -> Void = { p in
            if p.completedLength > stopAt { ct.cancel() }
        }
        do {
            _ = try await d.download(opts, progress: progress, ct: ct)
        } catch KokonaError.cancelled { /* 预期 */ }
        d.dispose()
    }

    func testSameLengthDifferentEtagRestartsInsteadOfSplicing() async throws {
        let workDir = tempDir()
        let dl = workDir + "/dl"
        let parts = workDir + "/parts"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workDir) }

        let size = 512 * 1024
        let oldContent = RemoteChangeTests.payload(size, seed: 1)
        let newContent = RemoteChangeTests.payload(size, seed: 2)

        let server = try TestFileServer()
        defer { server.dispose() }
        server.addFile("v.bin", oldContent, headers: ["ETag": "\"v1\""], chunkBytes: 8 * 1024, chunkDelayMs: 40)

        let opts = options(server, dl, parts, "seg-remote1")
        try await partialDownload(opts, stopAt: 128 * 1024)

        server.addFile("v.bin", newContent, headers: ["ETag": "\"v2\""], chunkBytes: 8 * 1024, chunkDelayMs: 40)

        let d = SegmentHttpDownloader()
        defer { d.dispose() }
        let ct = CancellationToken()
        let result = try await d.download(opts, ct: ct)
        XCTAssertEqual(result.state, .completed)
        let written = try Data(contentsOf: URL(fileURLWithPath: dl + "/v.bin"))
        XCTAssertEqual(written, newContent)
    }

    func testChangedLengthDetectedEvenWithoutEtag() async throws {
        let workDir = tempDir()
        let dl = workDir + "/dl"
        let parts = workDir + "/parts"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workDir) }

        let oldContent = RemoteChangeTests.payload(512 * 1024, seed: 3)
        let newContent = RemoteChangeTests.payload(768 * 1024, seed: 4)

        let server = try TestFileServer()
        defer { server.dispose() }
        server.addFile("v.bin", oldContent, chunkBytes: 8 * 1024, chunkDelayMs: 40)

        let opts = options(server, dl, parts, "seg-remote2")
        try await partialDownload(opts, stopAt: 128 * 1024)

        server.addFile("v.bin", newContent, chunkBytes: 8 * 1024, chunkDelayMs: 40)

        let d = SegmentHttpDownloader()
        defer { d.dispose() }
        let result = try await d.download(opts, ct: CancellationToken())
        XCTAssertEqual(result.state, .completed)
        let written = try Data(contentsOf: URL(fileURLWithPath: dl + "/v.bin"))
        XCTAssertEqual(written, newContent)
    }

    func testValidatorsChangedLogic() {
        var state = SegmentStateFile()
        state.totalLength = 1000
        state.etag = "\"v1\""
        state.lastModified = "Wed, 01 Jan 2025 00:00:00 GMT"

        XCTAssertTrue(SegmentHttpDownloader.validatorsChanged(state, now: (etag: nil, lastModified: nil, total: 2000)))
        XCTAssertTrue(SegmentHttpDownloader.validatorsChanged(state, now: (etag: "\"v2\"", lastModified: nil, total: 1000)))
        XCTAssertTrue(SegmentHttpDownloader.validatorsChanged(state, now: (etag: nil, lastModified: "Thu, 02 Jan 2025 00:00:00 GMT", total: 1000)))
        XCTAssertFalse(SegmentHttpDownloader.validatorsChanged(state, now: (etag: "\"v1\"", lastModified: "Wed, 01 Jan 2025 00:00:00 GMT", total: 1000)))
        // 服务器不给校验器时无法判断，按原断点继续
        XCTAssertFalse(SegmentHttpDownloader.validatorsChanged(state, now: (etag: nil, lastModified: nil, total: 1000)))
    }

    private func tempDir() -> String {
        let dir = NSTemporaryDirectory() + "kokona_m1_" + UUID().uuidString
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir
    }
}
