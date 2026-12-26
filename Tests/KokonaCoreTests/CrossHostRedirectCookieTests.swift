import XCTest
@testable import KokonaCore

/// 站点 Cookie/Authorization 只发给原站点；跨源重定向必须剥离，同源保持原样（用端口不同模拟跨源）。
final class CrossHostRedirectCookieTests: XCTestCase {
    private let cookieValue = "session=abc123"
    private let authValue = "Bearer token-xyz"

    // MARK: - 辅助

    private func tempDir() -> String {
        let dir = NSTemporaryDirectory() + "kokona_c46_" + UUID().uuidString
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir
    }

    private func payload(_ size: Int) -> Data {
        var buf = [UInt8](repeating: 0, count: size)
        var state = UInt64(20261220)
        for i in 0..<size {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            buf[i] = UInt8((state >> 33) & 0xFF)
        }
        return Data(buf)
    }

    private func makeOpts(url: String, workDir: String, name: String, partKey: String) -> SegmentDownloadOptions {
        let dl = workDir + "/dl"
        try? FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        var opts = SegmentDownloadOptions(url: url, directory: dl)
        opts.fileName = name
        opts.fileNameIsExplicit = true
        opts.partsDirectory = workDir + "/parts"
        opts.partKey = partKey
        opts.maxConnections = 2
        opts.headers = ["Cookie: \(cookieValue)", "Authorization: \(authValue)"]
        return opts
    }

    private func assertNoSecrets(_ headers: [[String: String]], _ label: String,
                                 file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(headers.isEmpty, "\(label) 必须收到请求", file: file, line: line)
        for h in headers {
            XCTAssertNil(h["cookie"], "\(label) 收到了被转发的 Cookie：\(h)", file: file, line: line)
            XCTAssertNil(h["authorization"], "\(label) 收到了被转发的 Authorization：\(h)", file: file, line: line)
            XCTAssertNil(h["proxy-authorization"], "\(label) 收到了被转发的 Proxy-Authorization：\(h)",
                         file: file, line: line)
        }
    }

    // MARK: - 真实下载：跨主机 302

    func testDownloadStripsSecretsOnCrossHostRedirect() async throws {
        let workDir = tempDir()
        defer { try? FileManager.default.removeItem(atPath: workDir) }
        let payloadData = payload(256 * 1024)

        let origin = try TestFileServer()
        defer { origin.dispose() }
        let target = try TestFileServer()
        defer { target.dispose() }

        target.addFile("payload.bin", payloadData)
        origin.addRedirect("hop", to: target.url("payload.bin"))

        let opts = makeOpts(url: origin.url("hop"), workDir: workDir, name: "payload.bin", partKey: "c46-cross")
        let d = SegmentHttpDownloader()
        defer { d.dispose() }
        let result = try await d.download(opts, ct: CancellationToken())
        XCTAssertEqual(result.state, .completed)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: opts.directory + "/payload.bin")), payloadData)

        let originSeen = origin.requestHeaders
        XCTAssertFalse(originSeen.isEmpty, "原站点必须收到请求")
        for h in originSeen {
            XCTAssertEqual(h["cookie"], cookieValue, "首跳丢了 Cookie：\(h)")
            XCTAssertEqual(h["authorization"], authValue, "首跳丢了 Authorization：\(h)")
        }

        assertNoSecrets(target.requestHeaders, "跨主机重定向目标")
    }

    // MARK: - 真实下载：同源 302

    func testDownloadKeepsSecretsOnSameOriginRedirect() async throws {
        let workDir = tempDir()
        defer { try? FileManager.default.removeItem(atPath: workDir) }
        let payloadData = payload(128 * 1024)

        let origin = try TestFileServer()
        defer { origin.dispose() }
        origin.addFile("payload.bin", payloadData)
        origin.addRedirect("hop", to: origin.url("payload.bin"))

        let opts = makeOpts(url: origin.url("hop"), workDir: workDir, name: "payload.bin", partKey: "c46-same")
        let d = SegmentHttpDownloader()
        defer { d.dispose() }
        let result = try await d.download(opts, ct: CancellationToken())
        XCTAssertEqual(result.state, .completed)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: opts.directory + "/payload.bin")), payloadData)
        XCTAssertGreaterThanOrEqual(origin.requestCount(for: "payload.bin"), 1, "同源第二跳必须真的发生")

        for h in origin.requestHeaders {
            XCTAssertEqual(h["cookie"], cookieValue, "同源重定向被误剥离 Cookie：\(h)")
        }
        // CFNetwork 在重定向时会自己丢掉 Authorization，这里只断言首跳带上它
        XCTAssertTrue(origin.requestHeaders.contains { $0["authorization"] == authValue }, "首跳必须带 Authorization")
    }

    // MARK: - 策略本体：同源保留、跨源剥离

    func testRedirectHeaderPolicyOriginComparison() {
        func request(_ url: String) -> URLRequest {
            var r = URLRequest(url: URL(string: url)!)
            r.setValue(cookieValue, forHTTPHeaderField: "Cookie")
            r.setValue(authValue, forHTTPHeaderField: "Authorization")
            r.setValue("Basic cHJveHk=", forHTTPHeaderField: "Proxy-Authorization")
            r.setValue("https://ref.example/page", forHTTPHeaderField: "Referer")
            r.setValue("Agent/1.0", forHTTPHeaderField: "User-Agent")
            return r
        }
        func origin(_ url: String) -> URL { URL(string: url)! }

        // 同源：scheme/host/端口一致就保留；http(80)→https(443) 默认端口升级也算同源
        let sameOriginCases: [(target: String, origin: String)] = [
            ("http://example.com/b", "http://example.com/a"),
            ("http://example.com/b", "http://example.com:80/a"),
            ("http://example.com:80/b", "http://example.com/a"),
            ("http://example.com/b", "HTTP://Example.COM/a"),
            ("https://example.com/b", "https://example.com:443/a"),
            ("https://example.com/y", "http://example.com/x"),
        ]
        for c in sameOriginCases {
            let out = RedirectHeaderPolicy.sanitize(request(c.target), origin: origin(c.origin))
            XCTAssertEqual(out.value(forHTTPHeaderField: "Cookie"), cookieValue, "target=\(c.target) origin=\(c.origin)")
            XCTAssertEqual(out.value(forHTTPHeaderField: "Authorization"), authValue, "target=\(c.target)")
            XCTAssertEqual(out.value(forHTTPHeaderField: "Proxy-Authorization"), "Basic cHJveHk=", "target=\(c.target)")
        }

        // 跨源：端口 / host / scheme 任一不同 → 剥离敏感头，其它头不动
        let crossOriginCases: [(target: String, origin: String)] = [
            ("http://example.com:8080/b", "http://example.com/a"),
            ("http://cdn.example.net/b", "http://example.com/a"),
            ("https://example.com:8443/b", "http://example.com/a"),  // 非默认端口的 https 升级，不算默认端口升级
            ("https://example.com:80/b", "http://example.com/a"),
            ("http://example.com/y", "https://example.com/x"),      // https → http 降级一律跨源
            ("http://example.com:443/y", "https://example.com/x"),  // 降级到 443 端口也一样
        ]
        for c in crossOriginCases {
            let out = RedirectHeaderPolicy.sanitize(request(c.target), origin: origin(c.origin))
            XCTAssertNil(out.value(forHTTPHeaderField: "Cookie"), "target=\(c.target) origin=\(c.origin)")
            XCTAssertNil(out.value(forHTTPHeaderField: "Authorization"), "target=\(c.target) origin=\(c.origin)")
            XCTAssertNil(out.value(forHTTPHeaderField: "Proxy-Authorization"), "target=\(c.target) origin=\(c.origin)")
            XCTAssertEqual(out.value(forHTTPHeaderField: "Referer"), "https://ref.example/page", "无关头不得被改：\(c.target)")
            XCTAssertEqual(out.value(forHTTPHeaderField: "User-Agent"), "Agent/1.0", "无关头不得被改：\(c.target)")
        }
    }

    // MARK: - 探测：跨主机 302

    func testProbeStripsSecretsOnCrossHostRedirect() async throws {
        let origin = try TestFileServer()
        defer { origin.dispose() }
        let target = try TestFileServer()
        defer { target.dispose() }

        target.addFile("payload.bin", payload(4096))
        origin.addRedirect("hop", to: target.url("payload.bin"))

        var req = URLRequest(url: URL(string: origin.url("hop"))!)
        req.setValue(cookieValue, forHTTPHeaderField: "Cookie")
        req.setValue(authValue, forHTTPHeaderField: "Authorization")

        let result = try await HttpProbe.probeHeaders(req, timeoutSeconds: 15)
        XCTAssertEqual(result.statusCode, 200)
        XCTAssertEqual(result.redirects.count, 1, "仍要记录跨源重定向这一跳")

        XCTAssertTrue(origin.requestHeaders.contains { $0["cookie"] == cookieValue }, "首跳必须带 Cookie")
        assertNoSecrets(target.requestHeaders, "探测的跨主机重定向目标")
    }

    // MARK: - 远端文件名解析：跨主机 302

    func testRemoteNameResolveStripsSecretsOnCrossHostRedirect() async throws {
        let origin = try TestFileServer()
        defer { origin.dispose() }
        let target = try TestFileServer()
        defer { target.dispose() }

        target.addFile("real-name.bin", payload(2048))
        origin.addRedirect("name-hop", to: target.url("real-name.bin"))

        let resolver = RemoteNameResolver()
        let name = await resolver.resolve(url: origin.url("name-hop"),
                                          headers: ["Cookie: \(cookieValue)", "Authorization: \(authValue)"])
        XCTAssertEqual(name, "real-name.bin", "预解析结果不受本次修复影响")

        XCTAssertTrue(origin.requestHeaders.contains { $0["cookie"] == cookieValue }, "首跳必须带 Cookie")
        assertNoSecrets(target.requestHeaders, "预解析的跨主机重定向目标")
    }
}
