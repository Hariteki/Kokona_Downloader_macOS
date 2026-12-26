import XCTest
@testable import KokonaCore

/// 任务状态与进度必须自洽：状态变成"已完成"时，长度必须已经是完整的。
final class StateConsistencyTests: XCTestCase {
    private func tempDir() -> String {
        let dir = NSTemporaryDirectory() + "kokona_m2_" + UUID().uuidString
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir
    }

    private func payload(_ size: Int) -> Data {
        var buf = [UInt8](repeating: 0, count: size)
        for i in 0..<size { buf[i] = UInt8((i * 31 + 7) & 0xFF) }
        return Data(buf)
    }

    func testCompletingTaskReportsFullLengthAtTheMomentStateFlips() async throws {
        let workDir = tempDir()
        let dl = workDir + "/dl"
        let parts = workDir + "/parts"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workDir) }

        let payloadData = payload(3 * 1024 * 1024)
        let server = try TestFileServer()
        defer { server.dispose() }
        // 3MB / 4 连接很快结束，正是"状态先变、进度没跟上"的窗口
        server.addFile("quick.bin", payloadData)

        let manager = SegmentTaskManager(defaultDir: dl, defaultConnections: 4, maxConcurrent: 3, partsDir: parts)
        defer { Task { await manager.dispose() } }
        _ = manager.add("seg-1", taskNumber: 1, req: NewTaskRequest(urls: [server.url("quick.bin")], directory: dl, connections: 4))

        let start = Date()
        var info: DownloadTaskInfo?
        while Date().timeIntervalSince(start) < 30 {
            info = manager.get("seg-1")
            if let info, info.state != .waiting && info.state != .active { break }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        let done = try XCTUnwrap(info)
        XCTAssertEqual(done.state, .completed)
        XCTAssertEqual(done.totalLength, Int64(payloadData.count))
        XCTAssertEqual(done.completedLength, Int64(payloadData.count))
        XCTAssertEqual(done.progress, 1.0, accuracy: 0.001)
        let path = try XCTUnwrap(done.filePath)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)).count, payloadData.count)
    }
}
