import XCTest
@testable import KokonaCore

final class EngineSkeletonTests: XCTestCase {
    func testHandlesOnlyHttpHttpsFtp() {
        XCTAssertTrue(SegmentTaskManager.handles("http://a.example/x"))
        XCTAssertTrue(SegmentTaskManager.handles("https://a.example/x"))
        XCTAssertTrue(SegmentTaskManager.handles("ftp://a.example/x"))
        XCTAssertFalse(SegmentTaskManager.handles("magnet:?xt=urn:btih:abc"))
        XCTAssertFalse(SegmentTaskManager.handles("file:///tmp/x"))
    }

    func testIsSegmentGid() {
        XCTAssertTrue(SegmentTaskManager.isSegmentGid("seg-123"))
        XCTAssertFalse(SegmentTaskManager.isSegmentGid("abc"))
    }

    func testAria2BuildArgsContainsCoreFlags() {
        let cfg = EngineConfig(aria2Path: TestAria2.path,
                               workDir: "/tmp/w", defaultDownloadDir: "/tmp/d",
                               rpcSecret: "secret")
        let args = Aria2Process.buildArgs(config: cfg, sessionFile: "/tmp/w/s.session", logFile: "/tmp/w/s.log")
        XCTAssertTrue(args.contains("--enable-rpc"))
        XCTAssertTrue(args.contains("--rpc-listen-all=false"))
        XCTAssertTrue(args.contains("--rpc-listen-port=16801"))
        XCTAssertTrue(args.contains("--retry-wait=2"))
        XCTAssertTrue(args.contains("--max-tries=5"))
        XCTAssertTrue(args.contains("--content-disposition-default-utf8=true"))
    }

    func testAppPathsMacOSLocation() {
        XCTAssertTrue(AppPaths.dataDir.contains("Application Support"))
        XCTAssertTrue(AppPaths.dataDir.hasSuffix("KokonaDownloader"))
        XCTAssertTrue(AppPaths.defaultDownloadDir.hasSuffix("Downloads"))
    }

    func testEngineRoutesSegmentWhenEnabled() async throws {
        var cfg = EngineConfig(aria2Path: TestAria2.path,
                               workDir: "/tmp/w", defaultDownloadDir: "/tmp/d",
                               rpcSecret: "secret")
        cfg.useSegmentProtocol = true
        let engine = DownloadEngine(config: cfg)
        let req = NewTaskRequest(urls: ["https://a.example/file.bin"])
        let task = try await engine.addTask(req)
        XCTAssertTrue(task.gid.hasPrefix("seg-"))
    }
}
