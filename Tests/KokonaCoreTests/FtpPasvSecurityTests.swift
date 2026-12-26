import XCTest
@testable import KokonaCore

/// FTP 数据连接不信任 PASV 响应里的主机地址，一律走控制连接对端，防止被导向内网或第三方。
final class FtpPasvSecurityTests: XCTestCase {

    // MARK: - 单元：主机解析策略

    func testPasvHostDifferentFromControlPeerIsIgnored() {
        XCTAssertEqual(FtpConnection.resolveDataHost("10.1.2.3", controlHost: "192.0.2.9"), "192.0.2.9")
    }

    func testPasvZeroHostUsesControlPeer() {
        XCTAssertEqual(FtpConnection.resolveDataHost("0.0.0.0", controlHost: "192.0.2.9"), "192.0.2.9")
    }

    func testPasvEmptyHostUsesControlPeer() {
        XCTAssertEqual(FtpConnection.resolveDataHost("", controlHost: "192.0.2.9"), "192.0.2.9")
    }

    func testPasvHostEqualToControlPeerStaysControlPeer() {
        XCTAssertEqual(FtpConnection.resolveDataHost("192.0.2.9", controlHost: "192.0.2.9"), "192.0.2.9")
    }

    /// 对端地址为空时退回 PASV 主机。
    func testEmptyControlPeerFallsBackToPasvHost() {
        XCTAssertEqual(FtpConnection.resolveDataHost("10.1.2.3", controlHost: ""), "10.1.2.3")
    }

    // MARK: - 集成：PASV 回报非对端主机时仍从控制连接对端取数据

    /// 227 回报的主机与控制连接对端不一致时，应忽略它并从对端下载成功。
    func testPasvHostMismatchStillDownloadsFromControlPeer() async throws {
        let workDir = "/tmp/kokona_c28_" + UUID().uuidString
        let dl = workDir + "/dl"
        let parts = workDir + "/parts"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: parts, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workDir) }

        var buf = [UInt8](repeating: 0, count: 32 * 1024)
        var state = UInt64(20261220)
        for i in 0..<buf.count {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            buf[i] = UInt8((state >> 33) & 0xFF)
        }
        let payloadData = Data(buf)

        let server = try FtpTests.MiniFtpServer(payload: payloadData, chunkBytes: 8 * 1024, chunkDelayMs: 0,
                                               pasvHost: "127.0.0.2")
        defer { server.dispose() }

        var opts = SegmentDownloadOptions(url: server.url("pasv-ssrf.bin"), directory: dl)
        opts.fileName = "pasv-ssrf.bin"
        opts.partsDirectory = parts
        opts.partKey = "c28-ftp-pasv-host"
        opts.maxConnections = 1
        opts.minSplitSize = 64 * 1024
        // 用较短的看门狗，避免失败时等太久
        opts.stallTimeout = 10

        let d = SegmentHttpDownloader()
        defer { d.dispose() }
        let result = try await d.download(opts, ct: CancellationToken())

        XCTAssertEqual(result.state, .completed)
        XCTAssertEqual(result.completedLength, Int64(payloadData.count))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: dl + "/pasv-ssrf.bin")), payloadData,
                       "数据必须从控制连接对端取回且字节精确")
        XCTAssertFalse(FileManager.default.fileExists(atPath: parts + "/c28-ftp-pasv-host.kdpart"),
                       "下载成功后不应残留 .kdpart")
    }
}
