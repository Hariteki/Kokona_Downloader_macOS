import XCTest
@testable import KokonaCore

/// 文件名解析测试：纯函数优先级、本地 HTTP 站点、引擎端到端落盘。
final class FileNameResolutionTests: XCTestCase {
    private func tempDir() -> String {
        let dir = NSTemporaryDirectory() + "kokona_name_" + UUID().uuidString
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir
    }

    // MARK: - 1. 纯函数：URL 路径与查询提示

    func testURLNameExtractionCases() {
        let cases: [(String?, String?)] = [
            ("https://cdn.example.com/files/archive.zip", "archive.zip"),
            ("https://cdn.example.com/files/%E5%AD%A3%E5%BA%A6%E6%8A%A5%E5%91%8A%20final.pdf", "季度报告 final.pdf"),
            ("https://cdn.example.com/files/photo.jpg?w=800&sig=x", "photo.jpg"),
            ("https://cdn.example.com/files/a.mp4#t=10", "a.mp4"),
            ("https://cdn.example.com/files/a%2Fb.zip", "b.zip"),
            ("https://cdn.example.com/dl/", nil),
            ("https://c.y.qq.com/cgi-bin/file_redirect.fcg?bid=dldir&file=ecosfile%2Fmusic%2Fmac%2FQQMusicMac11.12.0Build01.dmg&sign=abc",
             "QQMusicMac11.12.0Build01.dmg"),
            ("https://example.com/download.php?file=..%2F..%2Fevil.zip", "evil.zip"),
            ("https://example.com/download?filename=My+File.pdf", "My File.pdf"),
            ("https://example.com/download?name=John", "download"),
            ("https://example.com/download?name=video.mp4", "video.mp4"),
            ("https://example.com/dl/abc123?file=https%3A%2F%2Fcdn.example.com%2Fp%2Fnested-real.tar.gz",
             "nested-real.tar.gz"),
            ("https://example.com/dl/abc123?file=ecosfile%252Fdir%252Fdouble.apk", "double.apk"),
            // 查询值里的字面 %XX 不能无条件二次解码，只有路径分隔符编码才兼容双重解码
            ("https://example.com/dl/abc123?filename=100%2520done.zip", "100%20done.zip"),
            ("https://example.com/dl/abc123?file=report%2520v2.pdf", "report%20v2.pdf"),
            ("https://example.com/dl/abc123?file=a%252Fb.txt", "b.txt"),
            ("https://example.com/download?response-content-disposition=attachment%3B%20filename%3D%22s3-real.pdf%22&X-Amz-Signature=x",
             "s3-real.pdf"),
            ("https://example.com/download?fname=x.zip&file=", "download"),
            ("https://example.com/files/path-name.zip?filename=query-other.zip", "path-name.zip"),
            ("", nil),
            (nil, nil),
        ]
        for (url, expected) in cases {
            XCTAssertEqual(FileNameResolver.urlName(url), expected, "url=\(url ?? "nil")")
        }
        XCTAssertEqual(FileNameResolver.guessName("https://x/dl/"), "download")
    }

    func testPickPriorityAndFallbacks() {
        XCTAssertEqual(FileNameResolver.pick(explicit: "user.bin", url: "http://x/a.zip",
                                             contentDisposition: "attachment; filename=\"cd.bin\""),
                       "user.bin")
        XCTAssertEqual(FileNameResolver.pick(url: "http://x/a.zip",
                                             contentDisposition: "attachment; filename=\"cd.bin\""),
                       "cd.bin")
        XCTAssertEqual(FileNameResolver.pick(url: "http://x/a.zip",
                                             redirectContentDispositions: [
                                                "attachment; filename=\"redirect.bin\"",
                                                "attachment; filename=\"final-redirect.bin\""
                                             ]),
                       "final-redirect.bin")
        XCTAssertEqual(FileNameResolver.pick(url: "http://x/files/a.zip",
                                             finalURL: "http://cdn/files/b.zip"),
                       "b.zip")
        XCTAssertEqual(FileNameResolver.pick(url: "http://x/download.php?file=from-query.zip"),
                       "from-query.zip")
        // 重定向到 opaque 对象时，用原始 URL 路径里的真实名兜底
        XCTAssertEqual(FileNameResolver.pick(url: "http://x/releases/App-1.2.3.dmg",
                                             finalURL: "http://cdn/objects/8f3a2c1b"),
                       "App-1.2.3.dmg")
        XCTAssertEqual(FileNameResolver.pick(url: "http://x/start",
                                             finalURL: "http://cdn/objects/opaque",
                                             intermediateURLs: ["http://x/start", "http://x/files/mid-real.zip"]),
                       "mid-real.zip")
        XCTAssertEqual(FileNameResolver.pick(url: "http://x/download.php",
                                             contentLocation: "http://x/files/loc-name.pdf"),
                       "loc-name.pdf")
        XCTAssertEqual(FileNameResolver.pick(suggested: "resolved.dmg",
                                             url: "http://x/file_redirect.fcg?file=resolved.dmg&sign=1"),
                       "resolved.dmg")
        XCTAssertEqual(FileNameResolver.pick(url: "http://x/"), "download")
    }

    // MARK: - 1b. 预解析兜底名不得压过真实解析

    func testSuggestedFallbackOrTemporaryNameNeverOverridesRealURL() {
        let untrusted = ["download", "download.php", "file_redirect.fcg", "tok_abc123", "dl", "api"]
        for suggested in untrusted {
            XCTAssertEqual(FileNameResolver.pick(suggested: suggested,
                                                 url: "http://x/start",
                                                 finalURL: "http://cdn/files/real-name.bin"),
                           "real-name.bin", "suggested=\(suggested) 不得压过最终 URL 真实名")
            XCTAssertEqual(FileNameResolver.pick(suggested: suggested,
                                                 url: "http://x/start",
                                                 finalURL: "http://cdn/objects/opaque",
                                                 contentDisposition: "attachment; filename=\"real-from-cd.bin\""),
                           "real-from-cd.bin", "suggested=\(suggested) 不得压过 Content-Disposition")
        }
        // 即使 suggested 像真实文件名，最终 URL / 响应头仍优先
        XCTAssertEqual(FileNameResolver.pick(suggested: "preresolved.zip",
                                             url: "http://x/start",
                                             finalURL: "http://cdn/files/real-name.bin"),
                       "real-name.bin")
        // URL 和响应头都拿不到名字时，可信建议名可兜底
        XCTAssertEqual(FileNameResolver.pick(suggested: "preresolved.zip", url: "http://x/"),
                       "preresolved.zip")
        XCTAssertEqual(FileNameResolver.pick(suggested: "resolved.zip", url: "http://x/download.php"),
                       "resolved.zip")
        XCTAssertEqual(FileNameResolver.pick(suggested: "download", url: "http://x/download.php"),
                       "download.php")
    }

    func testResolveReturnsNilForFallbackEndpointAndTokenNames() async throws {
        let site = try FileNameTestSite()
        defer { site.dispose() }
        site.server.addFile("probe-only/dl/", site.payload)
        site.server.addFile("probe-only/download.php", site.payload)
        site.server.addFile("probe-only/tok_abc123", site.payload)
        let resolver = RemoteNameResolver()
        let fallback = await resolver.resolve(url: site.url("probe-only/dl/"))
        let endpoint = await resolver.resolve(url: site.url("probe-only/download.php"))
        let token = await resolver.resolve(url: site.url("probe-only/tok_abc123"))
        XCTAssertNil(fallback, "只有兜底 download 时预解析不得钉死该名")
        XCTAssertNil(endpoint, "脚本端点名不得作为预解析结果")
        XCTAssertNil(token, "无扩展名 token 兜底不得作为预解析结果")
    }

    func testTemporaryNameAndEndpointDetection() {
        let qq = "https://c.y.qq.com/cgi-bin/file_redirect.fcg?bid=dldir&file=ecosfile%2FQQMusicMac11.12.0Build01.dmg&sign=1-abc"
        XCTAssertTrue(FileNameResolver.isEndpointLike("file_redirect.fcg"))
        XCTAssertTrue(FileNameResolver.isEndpointLike("download.php"))
        XCTAssertTrue(FileNameResolver.isEndpointLike("download"))
        XCTAssertFalse(FileNameResolver.isEndpointLike("archive.zip"))
        XCTAssertFalse(FileNameResolver.isEndpointLike("abc123"))

        XCTAssertTrue(FileNameResolver.isTemporaryName("file_redirect.fcg", urls: [qq]))
        XCTAssertTrue(FileNameResolver.isTemporaryName("file_redirect (2).fcg", urls: [qq]))
        XCTAssertTrue(FileNameResolver.isTemporaryName("file_redirect (1) (1).fcg", urls: [qq]))
        XCTAssertFalse(FileNameResolver.isTemporaryName("QQMusicMac11.12.0Build01.dmg", urls: [qq]))
        XCTAssertTrue(FileNameResolver.isTemporaryName("tok_123", urls: ["https://x/tok_123"]))
        XCTAssertTrue(FileNameResolver.isTemporaryName("tok_123 (2)", urls: ["https://x/tok_123"]))
        XCTAssertFalse(FileNameResolver.isTemporaryName("a.zip", urls: ["https://x/a.zip"]))
        XCTAssertFalse(FileNameResolver.isTemporaryName("a (1).zip", urls: ["https://x/a.zip"]))
        XCTAssertTrue(FileNameResolver.isTemporaryName("download", urls: ["https://x/dl/"]))

        XCTAssertTrue(FileNameResolver.isURLPathDerived("file_redirect.fcg", urls: [qq]))
        XCTAssertTrue(FileNameResolver.isURLPathDerived("file_redirect (2).fcg", urls: [qq]))
        XCTAssertTrue(FileNameResolver.isURLPathDerived("archive.zip", urls: ["https://x/files/archive.zip"]))
        XCTAssertFalse(FileNameResolver.isURLPathDerived("QQMusicMac11.12.0Build01.dmg", urls: [qq]))

        XCTAssertTrue(FileNameResolver.hasQueryNameHint("http://x/a.zip?file=real.zip"))
        XCTAssertFalse(FileNameResolver.hasQueryNameHint("http://x/a.zip?sign=abc"))
    }

    // MARK: - 2. 测试站点：预解析行为

    func testResolveAcrossRealWorldScenarios() async throws {
        let site = try FileNameTestSite()
        defer { site.dispose() }
        let resolver = RemoteNameResolver()

        let cases: [(String, String?)] = [
            (site.url("files/archive.zip"), "archive.zip"),
            (site.url("files/%E5%AD%A3%E5%BA%A6%E6%8A%A5%E5%91%8A%20final.pdf"), "季度报告 final.pdf"),
            (site.url("files/photo.jpg?w=800&sig=x"), "photo.jpg"),
            (site.url("files/a.mp4#frag"), "a.mp4"),
            (site.url("files/path-name.zip?filename=query-other.zip"), "path-name.zip"),
            (site.qqURL, site.qqRealName),
            (site.url("start.php?id=1"), "final-multi.mp4"),
            (site.url("releases/App-1.2.3.dmg"), "App-1.2.3.dmg"),
            (site.url("download.php?id=1"), "real-from-redirect.mp4"),
            (site.url("redir/with-cd"), "redirect-declared.zip"),
            (site.url("redir/relative"), "relative-final.txt"),
            (site.url("cd/star"), "报告 (1).pdf"),
            (site.url("cd/star-and-plain"), "real.pdf"),
            (site.url("cd/malformed-star.pdf"), "fallback-good.pdf"),
            (site.url("cd/semicolon"), "a;b.pdf"),
            (site.url("cd/traversal"), "evil.txt"),
            (site.url("cd/illegal.pdf"), "illegal.pdf"),
            (site.url("cd/inline"), "inline-name.txt"),
            (site.url("cd/unquoted"), "plain-unquoted.txt"),
            (site.url("cd/quoted-star"), "quoted-star.txt"),
            (site.url("cd/empty.pdf"), "empty.pdf"),
            (site.url("cd/size-before"), "size-before.pdf"),
            (site.url("query/file.php?file=ecosfile%2Fdir%2Fquery-real.apk&sign=x"), "query-real.apk"),
            (site.url("query/unicode.php?filename=%E4%B8%AD%E6%96%87%E6%96%87%E4%BB%B6.zip"), "中文文件.zip"),
            (site.url("query/s3?response-content-disposition=attachment%3B%20filename%3D%22s3-real.pdf%22&X-Amz-Signature=abc"),
             "s3-real.pdf"),
            (site.url("query/nested?file=https%3A%2F%2Fcdn.example.com%2Fp%2Fnested-real.tar.gz"), "nested-real.tar.gz"),
            (site.url("query/weak?name=video.mp4"), "video.mp4"),
            (site.url("query/traversal.php?file=..%2F..%2Fevil.zip"), "evil.zip"),
            (site.url("query/plus?filename=My+File.pdf"), "My File.pdf"),
            (site.url("query/double.php?file=ecosfile%252Fdir%252Fdouble-real.apk"), "double-real.apk"),
            (site.url("dl/?file=trailing-real.bin"), "trailing-real.bin"),
            // 只有兜底 download 或无扩展名 token 时，预解析返回 nil
            (site.url("dl/"), nil),
            (site.url("query/weak-bad?name=John"), nil),
        ]
        for (url, expected) in cases {
            let got = await resolver.resolve(url: url)
            XCTAssertEqual(got, expected, "url=\(url)")
        }
    }

    func testResolveIgnoresErrorRespondsContentDisposition() async throws {
        let site = try FileNameTestSite()
        defer { site.dispose() }
        let resolver = RemoteNameResolver()
        let viaRedirect = await resolver.resolve(url: site.url("redir/to-404"))
        let direct = await resolver.resolve(url: site.url("error-direct.php"))
        XCTAssertNil(viaRedirect, "重定向后的 404 错误页不得当文件名")
        XCTAssertNil(direct, "404 错误页的 Content-Disposition 不得当文件名")
    }

    func testResolveForwardsRefererAndHeaders() async throws {
        let site = try FileNameTestSite()
        defer { site.dispose() }
        let resolver = RemoteNameResolver()
        let name = await resolver.resolve(
            url: site.url("auth/needs-header.php"),
            referer: "https://example.com/page",
            headers: [
                "Cookie: session=abc",
                "Authorization: Bearer tok",
                "User-Agent: Evil/1.0",
                "Range: bytes=5-9",
            ]
        )
        XCTAssertEqual(name, "auth-header.pdf")
        let h = site.server.requestHeaders.last ?? [:]
        XCTAssertEqual(h["referer"], "https://example.com/page")
        XCTAssertEqual(h["cookie"], "session=abc")
        XCTAssertEqual(h["authorization"], "Bearer tok")
        XCTAssertEqual(h["user-agent"], RemoteNameResolver.agentHeader, "调用方 UA 不能覆盖探测 UA")
        XCTAssertEqual(h["range"], RemoteNameResolver.probeRange, "调用方 Range 不能覆盖探测 Range")
    }

    func testResolveDoesNotWaitForBodyWhenRangeIsIgnoredAndStalled() async throws {
        let site = try FileNameTestSite()
        defer { site.dispose() }
        let resolver = RemoteNameResolver()
        let start = Date()
        let name = await resolver.resolve(url: site.url("big/stall.bin"))
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertEqual(name, "stalled-still-named.bin")
        XCTAssertLessThan(elapsed, 2.0, "预解析只读响应头后应立即返回，不能等被卡住的正文（耗时 \(elapsed)s）")
    }

    // MARK: - 3. 下载器 / 引擎端到端

    func testDownloaderDirectQQMusicUsesRedirectFinalURL() async throws {
        let workDir = tempDir()
        let dl = workDir + "/dl"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workDir) }
        let site = try FileNameTestSite()
        defer { site.dispose() }

        var opts = SegmentDownloadOptions(url: site.qqURL, directory: dl)
        opts.partsDirectory = workDir + "/parts"
        opts.partKey = "name-qq-direct"
        opts.maxConnections = 2

        let downloader = SegmentHttpDownloader()
        defer { downloader.dispose() }
        let result = try await downloader.download(opts, ct: CancellationToken())
        XCTAssertEqual(result.state, .completed)
        XCTAssertEqual(result.filePath, dl + "/" + site.qqRealName)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: dl + "/" + site.qqRealName)), site.payload)
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: dl)) ?? []
        XCTAssertFalse(entries.contains { $0.contains("file_redirect") }, "不应出现临时端点名：\(entries)")
    }

    func testEngineQQMusicRedirectUsesRealName() async throws {
        let workDir = tempDir()
        let dl = workDir + "/dl"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workDir) }
        let site = try FileNameTestSite()
        defer { site.dispose() }
        let engine = try await makeEngine(workDir: workDir, dl: dl)
        defer { Task { await engine.dispose() } }

        let added = try await engine.addTask(NewTaskRequest(urls: [site.qqURL], directory: dl, connections: 2))
        XCTAssertEqual(added.name, site.qqRealName, "任务初始名就应是重定向后的真实文件名")
        let finished = await waitForTerminal(engine, gid: added.gid)
        XCTAssertEqual(finished?.state, .completed)
        XCTAssertEqual(finished?.name, site.qqRealName)
        XCTAssertEqual(finished?.filePath, dl + "/" + site.qqRealName)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: dl + "/" + site.qqRealName)), site.payload)
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: dl)) ?? []
        XCTAssertFalse(entries.contains { $0.contains("file_redirect") }, "不应出现临时端点名：\(entries)")
        await engine.dispose()
    }

    func testEngineQQMusicExistingTargetRenamedToRealName() async throws {
        let workDir = tempDir()
        let dl = workDir + "/dl"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workDir) }
        let site = try FileNameTestSite()
        defer { site.dispose() }
        try Data("old".utf8).write(to: URL(fileURLWithPath: dl + "/" + site.qqRealName))

        let engine = try await makeEngine(workDir: workDir, dl: dl)
        defer { Task { await engine.dispose() } }

        let expectedRenamed = "QQMusicMac11.12.0Build01 (1).dmg"
        let added = try await engine.addTask(NewTaskRequest(urls: [site.qqURL], directory: dl, connections: 2))
        XCTAssertEqual(added.name, expectedRenamed, "重名应基于真实文件名，而不是 file_redirect.fcg")
        let finished = await waitForTerminal(engine, gid: added.gid)
        XCTAssertEqual(finished?.state, .completed)
        XCTAssertEqual(finished?.filePath, dl + "/" + expectedRenamed)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: dl + "/" + expectedRenamed)), site.payload)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: dl + "/" + site.qqRealName)), Data("old".utf8))
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: dl)) ?? []
        XCTAssertFalse(entries.contains { $0.contains("file_redirect") }, "不应出现临时端点名：\(entries)")
        await engine.dispose()
    }

    func testEngineQQMusicDropsExplicitTempFileName() async throws {
        let workDir = tempDir()
        let dl = workDir + "/dl"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workDir) }
        let site = try FileNameTestSite()
        defer { site.dispose() }
        let engine = try await makeEngine(workDir: workDir, dl: dl)
        defer { Task { await engine.dispose() } }

        // 扩展或外部脚本可能把 file_redirect.fcg 当文件名传进来
        let added = try await engine.addTask(NewTaskRequest(urls: [site.qqURL], directory: dl,
                                                           fileName: "file_redirect.fcg", connections: 2))
        XCTAssertEqual(added.name, site.qqRealName)
        let finished = await waitForTerminal(engine, gid: added.gid)
        XCTAssertEqual(finished?.state, .completed)
        XCTAssertEqual(finished?.filePath, dl + "/" + site.qqRealName)
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: dl)) ?? []
        XCTAssertFalse(entries.contains { $0.contains("file_redirect") }, "不应出现临时端点名：\(entries)")
        await engine.dispose()
    }

    func testEngineSignedLinkSkipsPreresolveButUsesFinalURL() async throws {
        let workDir = tempDir()
        let dl = workDir + "/dl"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workDir) }
        let site = try FileNameTestSite()
        defer { site.dispose() }
        XCTAssertFalse(RemoteNameResolver.shouldPreresolve(url: site.signedRedirectURL, explicitFileName: nil))

        let engine = try await makeEngine(workDir: workDir, dl: dl)
        defer { Task { await engine.dispose() } }
        let added = try await engine.addTask(NewTaskRequest(urls: [site.signedRedirectURL], directory: dl))
        let finished = await waitForTerminal(engine, gid: added.gid)
        XCTAssertEqual(finished?.state, .completed)
        XCTAssertEqual(finished?.name, site.signedRealName)
        XCTAssertEqual(finished?.filePath, dl + "/" + site.signedRealName)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dl + "/" + site.signedRealName))
        XCTAssertFalse(FileManager.default.fileExists(atPath: dl + "/a.zip"))
        await engine.dispose()
    }

    func testEngineExplicitUserFileNameWinsOverServerContentDisposition() async throws {
        let workDir = tempDir()
        let dl = workDir + "/dl"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workDir) }
        let site = try FileNameTestSite()
        defer { site.dispose() }
        let engine = try await makeEngine(workDir: workDir, dl: dl)
        defer { Task { await engine.dispose() } }

        let chosen = "用户指定名字.pdf"
        let added = try await engine.addTask(NewTaskRequest(urls: [site.url("cd/star")], directory: dl,
                                                           fileName: chosen))
        XCTAssertEqual(added.name, chosen)
        let finished = await waitForTerminal(engine, gid: added.gid)
        XCTAssertEqual(finished?.state, .completed)
        XCTAssertEqual(finished?.filePath, dl + "/" + chosen)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: dl + "/" + chosen)), site.payload)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dl + "/报告 (1).pdf"))
        await engine.dispose()
    }

    func testEnginePreresolvedFallbackDoesNotOverrideRedirectFinalName() async throws {
        let workDir = tempDir()
        let dl = workDir + "/dl"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workDir) }
        let site = try FileNameTestSite()
        defer { site.dispose() }
        // 预解析只拿到兜底名 download，真实下载才重定向到真实文件名
        let entryPath = "probe-fallback/download/"
        site.server.addFile(entryPath, site.payload)
        site.server.addRedirectWithoutRange(entryPath, to: site.url("files/real-name.bin"))
        site.server.addFile("files/real-name.bin", site.payload)

        let resolver = RemoteNameResolver()
        let preresolved = await resolver.resolve(url: site.url(entryPath))
        XCTAssertNil(preresolved, "预解析只拿到兜底名时应返回 nil（实际 \(preresolved ?? "nil")）")

        let engine = try await makeEngine(workDir: workDir, dl: dl)
        defer { Task { await engine.dispose() } }
        let added = try await engine.addTask(NewTaskRequest(urls: [site.url(entryPath)], directory: dl,
                                                           connections: 2))
        let finished = await waitForTerminal(engine, gid: added.gid)
        XCTAssertEqual(finished?.state, .completed)
        XCTAssertEqual(finished?.name, "real-name.bin")
        XCTAssertEqual(finished?.filePath, dl + "/real-name.bin")
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: dl + "/real-name.bin")), site.payload)
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: dl)) ?? []
        XCTAssertFalse(entries.contains("download"), "不得把兜底名 download 落盘：\(entries)")
        await engine.dispose()
    }

    func testEnginePreresolvedTokenDoesNotOverrideFinalResponseName() async throws {
        let workDir = tempDir()
        let dl = workDir + "/dl"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workDir) }
        let site = try FileNameTestSite()
        defer { site.dispose() }
        // 无扩展名 token 路径：预解析拿不到名，真实下载重定向到真实文件名
        let entryPath = "probe-fallback/tok_abc123"
        site.server.addFile(entryPath, site.payload)
        site.server.addRedirectWithoutRange(entryPath, to: site.url("files/real-from-token.bin"))
        site.server.addFile("files/real-from-token.bin", site.payload)

        let resolver = RemoteNameResolver()
        let preresolved = await resolver.resolve(url: site.url(entryPath))
        XCTAssertNil(preresolved, "无扩展名 token 不应作为预解析结果（实际 \(preresolved ?? "nil")）")

        let engine = try await makeEngine(workDir: workDir, dl: dl)
        defer { Task { await engine.dispose() } }
        let added = try await engine.addTask(NewTaskRequest(urls: [site.url(entryPath)], directory: dl,
                                                           connections: 2))
        let finished = await waitForTerminal(engine, gid: added.gid)
        XCTAssertEqual(finished?.state, .completed)
        XCTAssertEqual(finished?.name, "real-from-token.bin")
        XCTAssertEqual(finished?.filePath, dl + "/real-from-token.bin")
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: dl + "/real-from-token.bin")), site.payload)
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: dl)) ?? []
        XCTAssertFalse(entries.contains("tok_abc123"), "不得把 token 兜底名落盘：\(entries)")
        await engine.dispose()
    }

    func testDownloaderTemporarySuggestedNameDoesNotOverrideRedirectFinalURL() async throws {
        let workDir = tempDir()
        let dl = workDir + "/dl"
        try FileManager.default.createDirectory(atPath: dl, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workDir) }
        let site = try FileNameTestSite()
        defer { site.dispose() }

        var opts = SegmentDownloadOptions(url: site.url("signed/a.zip"), directory: dl)
        opts.partsDirectory = workDir + "/parts"
        opts.partKey = "name-c04-suggested"
        opts.maxConnections = 2
        // 模拟预解析下发兜底建议名 "download"
        opts.fileName = "download"
        opts.fileNameIsExplicit = false

        let downloader = SegmentHttpDownloader()
        defer { downloader.dispose() }
        let result = try await downloader.download(opts, ct: CancellationToken())
        XCTAssertEqual(result.state, .completed)
        XCTAssertEqual(result.filePath, dl + "/real-signed.bin")
        XCTAssertTrue(FileManager.default.fileExists(atPath: dl + "/real-signed.bin"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: dl + "/download"))
    }

    // MARK: - 辅助

    private func makeEngine(workDir: String, dl: String) async throws -> DownloadEngine {
        var cfg = EngineConfig(aria2Path: try TestAria2.requirePath(), workDir: workDir,
                               defaultDownloadDir: dl, rpcSecret: "seg-name-test")
        cfg.useSegmentProtocol = true
        cfg.segmentPartsDir = workDir + "/parts"
        cfg.btEnabled = false
        let engine = DownloadEngine(config: cfg, store: TaskStore(filePath: workDir + "/tasks.json"))
        try await engine.start()
        return engine
    }

    private func waitForTerminal(_ engine: DownloadEngine, gid: String,
                                 timeout: TimeInterval = 10) async -> DownloadTaskInfo? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let task = await engine.getTask(gid), task.state == .completed || task.state == .failed {
                return task
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return await engine.getTask(gid)
    }
}
