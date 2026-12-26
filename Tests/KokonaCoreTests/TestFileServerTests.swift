import XCTest
import Darwin
@testable import KokonaCore

/// TestFileServer 夹具自检：请求头要按 \r\n\r\n 累积完整再分发，不能因 TCP 分片误判坏请求，也不能无限累积超长头。
final class TestFileServerTests: XCTestCase {
    private final class RawHTTPClient {
        private let fd: Int32

        init(port: Int) throws {
            let s = Darwin.socket(AF_INET, SOCK_STREAM, 0)
            guard s >= 0 else { throw KokonaError.io("socket 失败 errno=\(errno)") }
            var tv = timeval(tv_sec: 5, tv_usec: 0)
            let tvSize = socklen_t(MemoryLayout<timeval>.size)
            setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, &tv, tvSize)
            setsockopt(s, SOL_SOCKET, SO_SNDTIMEO, &tv, tvSize)
            var noSigPipe: Int32 = 1
            setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = in_port_t(UInt16(port).bigEndian)
            addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
            let rc = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    Darwin.connect(s, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard rc == 0 else {
                Darwin.close(s)
                throw KokonaError.io("connect 失败 errno=\(errno)")
            }
            self.fd = s
        }

        deinit { Darwin.close(fd) }

        func send(_ data: Data) throws {
            try data.withUnsafeBytes { raw in
                var offset = 0
                while offset < raw.count {
                    let n = Darwin.send(fd, raw.baseAddress!.advanced(by: offset), raw.count - offset, 0)
                    if n <= 0 { throw KokonaError.io("send 失败 errno=\(errno)") }
                    offset += n
                }
            }
        }

        func receiveAll() -> Data {
            var out = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while true {
                let n = buffer.withUnsafeMutableBytes { raw in
                    Darwin.recv(fd, raw.baseAddress, raw.count, 0)
                }
                if n > 0 {
                    out.append(contentsOf: buffer[0..<n])
                } else {
                    break
                }
            }
            return out
        }
    }

    func testRequestHeaderSplitAcrossPacketsIsAssembled() async throws {
        let server = try TestFileServer()
        defer { server.dispose() }
        let payload = Data(repeating: 0x41, count: 1024)
        server.addFile("split.bin", payload)

        let client = try RawHTTPClient(port: server.port)
        // 请求行、头名、头值、结束符被拆到不同 TCP 包，并带延迟。
        let chunks = [
            "GET /spl",
            "it.bin HT",
            "TP/1.1\r\nHo",
            "st: 127.0.0.1\r\nRange: bytes=0-15\r\n\r",
            "\n"
        ]
        for (idx, chunk) in chunks.enumerated() {
            try? client.send(Data(chunk.utf8))
            if idx < chunks.count - 1 {
                try? await Task.sleep(nanoseconds: 20_000_000)
            }
        }

        let response = client.receiveAll()
        let text = String(decoding: response, as: UTF8.self)
        XCTAssertTrue(text.hasPrefix("HTTP/1.1 206 "), "分片请求头应被完整累积后正常响应，实际响应：\(text.prefix(120))")
        XCTAssertEqual(server.requestCount(for: "split.bin"), 1)
        XCTAssertEqual(server.requestHeaders.last?["range"], "bytes=0-15")
        XCTAssertEqual(response.suffix(16), payload.prefix(16))
    }

    func testPostWithBodyInSamePacketRecordsHeaderOnlyAndResponds() async throws {
        let server = try TestFileServer()
        defer { server.dispose() }
        let payload = Data(repeating: 0x42, count: 512)
        server.addFile("post.bin", payload)

        let client = try RawHTTPClient(port: server.port)
        let body = #"{"a":1}"#
        let request = "POST /post.bin HTTP/1.1\r\nHost: 127.0.0.1\r\n" +
            "Content-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\n\r\n" + body
        try client.send(Data(request.utf8))

        let response = client.receiveAll()
        let text = String(decoding: response, as: UTF8.self)
        XCTAssertTrue(text.hasPrefix("HTTP/1.1 200 "), "带正文的请求应正常响应，实际：\(text.prefix(120))")
        XCTAssertEqual(server.requestCount(for: "post.bin"), 1)
        let headers = try XCTUnwrap(server.requestHeaders.last)
        XCTAssertEqual(headers["content-length"], "\(body.utf8.count)")
        XCTAssertNil(headers[#"{"a""#], "正文不应被当作请求头解析")
        XCTAssertEqual(headers.count, 3, "只应解析请求头行（Host/Content-Type/Content-Length），正文不得混入")
        XCTAssertEqual(response.suffix(payload.count), payload)
    }

    func testPostBodySplitAfterHeaderDoesNotBlockResponse() async throws {
        let server = try TestFileServer()
        defer { server.dispose() }
        let payload = Data(repeating: 0x43, count: 256)
        server.addFile("postsplit.bin", payload)

        let client = try RawHTTPClient(port: server.port)
        let head = "POST /postsplit.bin HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: 3\r\n\r\n"
        try client.send(Data(head.utf8))
        try? await Task.sleep(nanoseconds: 20_000_000)
        try? client.send(Data("abc".utf8))

        let response = client.receiveAll()
        let text = String(decoding: response, as: UTF8.self)
        XCTAssertTrue(text.hasPrefix("HTTP/1.1 200 "), "头完整后应立即响应，不依赖后续正文分包，实际：\(text.prefix(120))")
        XCTAssertEqual(server.requestCount(for: "postsplit.bin"), 1)
        XCTAssertEqual(server.requestHeaders.last?["content-length"], "3")
    }

    func testOversizedRequestHeaderClosesConnectionWithoutDispatching() throws {
        let server = try TestFileServer()
        defer { server.dispose() }
        server.addFile("big.bin", Data(repeating: 0x44, count: 64))

        let client = try RawHTTPClient(port: server.port)
        var request = "GET /big.bin HTTP/1.1\r\nHost: 127.0.0.1\r\nX-Pad: "
        request += String(repeating: "A", count: 70 * 1024)
        try? client.send(Data(request.utf8))

        let response = client.receiveAll()
        XCTAssertTrue(response.isEmpty, "超长请求头应关闭连接而非返回响应，实际 \(response.count) 字节")
        XCTAssertEqual(server.requestCount(for: "big.bin"), 0)
        XCTAssertTrue(server.requestHeaders.isEmpty)
    }
}
