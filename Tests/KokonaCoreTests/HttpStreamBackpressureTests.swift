import XCTest
@testable import KokonaCore

/// AsyncStream 背压（有界缓冲、挂起底层任务）和早退取消测试。
final class HttpStreamBackpressureTests: XCTestCase {
    private func makeRequest(_ server: TestFileServer, _ path: String) -> URLRequest {
        var req = URLRequest(url: URL(string: server.url(path))!)
        req.cachePolicy = .reloadIgnoringLocalCacheData
        req.httpMethod = "GET"
        return req
    }

    private func waitUntil(_ timeout: TimeInterval = 3, _ predicate: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate() { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return predicate()
    }

        /// 消费暂停时背压要阻止底层继续拉取，恢复后完整无损送达并正常 EOF。
    func testPausedConsumerBackpressuresBufferedDataAndResumes() async throws {
        let server = try TestFileServer()
        defer { server.dispose() }
        let size = 16 * 1024 * 1024
        let content = Data(repeating: 0x3C, count: size)
        let path = "c21-bp-\(UUID().uuidString).bin"
        server.addFile(path, content, headers: ["Cache-Control": "no-store"],
                       chunkBytes: 64 * 1024, chunkDelayMs: 0)

        let session = try await openStream(makeRequest(server, path), timeoutSeconds: 10)
        defer { session.finish() }

        // 暂停消费约 1.2 秒，观察服务器已发送字节数
        try? await Task.sleep(nanoseconds: 1_200_000_000)
        let sentWhilePaused = server.sentBytes(for: path)

        XCTAssertLessThan(sentWhilePaused, size * 3 / 4,
                          "消费暂停时应通过背压阻止继续拉取，服务器不应把整份 \(size) 字节发完；实际已发送 \(sentWhilePaused)")

        var received = Data()
        received.reserveCapacity(size)
        for await chunk in session.stream {
            received.append(chunk)
            if received.count > size { break }
        }
        XCTAssertEqual(received.count, size, "背压恢复后应收到完整正文")
        XCTAssertEqual(received, content, "背压恢复后正文内容应与服务器发送一致")
        XCTAssertNil(session.completionError, "正常 EOF 时 completionError 应为 nil")
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertNil(session.completionError, "正常 EOF 后 completionError 仍应为 nil")
    }

    /// 早退后调用 finish()：底层任务必须被取消，completionError 为 cancelled，流也要结束。
    func testFinishAfterEarlyBreakCancelsUnderlyingTask() async throws {
        let server = try TestFileServer()
        defer { server.dispose() }
        let size = 8 * 1024 * 1024
        let content = Data(repeating: 0x5A, count: size)
        let path = "c21-early-\(UUID().uuidString).bin"
        server.addFile(path, content, headers: ["Cache-Control": "no-store"],
                       chunkBytes: 64 * 1024, chunkDelayMs: 5)

        let session = try await openStream(makeRequest(server, path), timeoutSeconds: 10)
        defer { session.finish() }
        var iterator = session.stream.makeAsyncIterator()
        let first = await iterator.next()
        XCTAssertNotNil(first, "应至少消费到首个数据块")

        session.finish()

        let cancelled = await waitUntil(3) {
            if let e = session.completionError as NSError?, e.code == NSURLErrorCancelled { return true }
            return false
        }
        let err = session.completionError as NSError?
        XCTAssertTrue(cancelled, "早退 finish() 后底层任务应被取消并上报 NSURLErrorCancelled，实际 completionError=\(String(describing: session.completionError))")
        XCTAssertEqual(err?.domain, NSURLErrorDomain)
        XCTAssertEqual(err?.code, NSURLErrorCancelled)

        let rest = await iterator.next()
        XCTAssertNil(rest, "早退 finish() 后数据流应结束")

        try? await Task.sleep(nanoseconds: 300_000_000)
        let sentAfterCancel = server.sentBytes(for: path)
        XCTAssertLessThan(sentAfterCancel, size, "早退取消后服务器不应继续发送完整正文；已发送 \(sentAfterCancel) / \(size)")
    }

    /// 背压挂起后调用 cancel()：任务要取消、流要结束并上报 cancelled。
    func testCancelWhileSuspendedEndsStreamAndReportsCancelled() async throws {
        let server = try TestFileServer()
        defer { server.dispose() }
        let size = 6 * 1024 * 1024
        let content = Data(repeating: 0x77, count: size)
        let path = "c21-cancel-\(UUID().uuidString).bin"
        server.addFile(path, content, headers: ["Cache-Control": "no-store"],
                       chunkBytes: 64 * 1024, chunkDelayMs: 0)

        let session = try await openStream(makeRequest(server, path), timeoutSeconds: 10)
        defer { session.finish() }
        // 不消费，让背压把任务挂起
        try? await Task.sleep(nanoseconds: 500_000_000)

        session.cancel()
        let cancelled = await waitUntil(3) {
            if let e = session.completionError as NSError?, e.code == NSURLErrorCancelled { return true }
            return false
        }
        XCTAssertTrue(cancelled, "挂起状态下 cancel() 也应取消任务并上报 NSURLErrorCancelled，实际 completionError=\(String(describing: session.completionError))")

        var iterator = session.stream.makeAsyncIterator()
        let rest = await iterator.next()
        XCTAssertNil(rest, "cancel() 后数据流应结束")
    }
}
