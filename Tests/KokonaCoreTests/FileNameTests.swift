import XCTest
@testable import KokonaCore

/// 文件名解析：Content-Disposition 解析、续行参数、字符集与预解析触发条件。
final class FileNameTests: XCTestCase {
    // ---- 1. 宽容版 Content-Disposition 解析 ----

    func testFilenameStarTolerantCases() {
        let cases: [(String, String)] = [
            ("attachment; filename*=UTF-8''%E6%8A%A5%E5%91%8A%20%281%29.pdf", "报告 (1).pdf"),
            ("attachment; filename*=UTF-8''%E6%8A%A5%E5%91%8A%20(1).pdf", "报告 (1).pdf"),
            ("attachment; filename=\"fallback.bin\"; filename*=UTF-8''%E6%8A%A5%E5%91%8A%20(1).pdf", "报告 (1).pdf"),
            ("filename*=UTF-8''%E6%97%A0%E7%B1%BB%E5%9E%8B.pdf", "无类型.pdf"),
            ("inline; filename*=utf-8''report.pdf", "report.pdf"),
            ("attachment; filename*=UTF-8'zh-cn'%E4%B8%AD%E6%96%87.pdf", "中文.pdf"),
            ("attachment; filename*=''a.pdf", "a.pdf"),
            ("attachment; filename*=UTF-8''100%25_done.pdf", "100%_done.pdf"),
            ("attachment; filename*=UTF-8''%E2%80%8B%E6%8A%A5%E5%91%8A.pdf", "报告.pdf"),
            ("attachment; filename*=UTF-8''report%20%281%29.pdf", "report (1).pdf"),
        ]
        for (header, expected) in cases {
            XCTAssertEqual(ContentDispositionParser.parseFileName(header), expected, "header=\(header)")
        }
    }

    func testPlainFilenameCases() {
        let cases: [(String, String)] = [
            ("attachment; filename=\"%E6%8A%A5%E5%91%8A.pdf\"", "%E6%8A%A5%E5%91%8A.pdf"),
            ("attachment; filename=\"a;b.pdf\"", "a;b.pdf"),
            ("attachment; filename=\"plain name.zip\"", "plain name.zip"),
        ]
        for (header, expected) in cases {
            XCTAssertEqual(ContentDispositionParser.parseFileName(header), expected, "header=\(header)")
        }
    }

    func testRawUtf8BytesInFilenameAreRepaired() {
        // 服务器直接写 UTF-8 裸字节：按 Latin-1 读是乱码，必须还原
        let utf8Bytes = Array("中文 报告.pdf".utf8)
        let latin1 = utf8Bytes.map { Character(UnicodeScalar($0)) }.map(String.init).joined()
        XCTAssertFalse(latin1.contains("中"), "前置条件：裸字节读进来应是乱码")
        let header = "attachment; filename=\"\(latin1)\""
        XCTAssertEqual(ContentDispositionParser.parseFileName(header), "中文 报告.pdf")
    }

    func testUnusableNamesReturnNil() {
        let cases: [(String?, String?)] = [
            ("attachment", nil),
            ("attachment; filename=\"\"", nil),
            ("attachment; filename=\"   \"", nil),
            ("attachment; filename=\"a<b.pdf\"", nil),
            ("attachment; filename=\"CON.txt\"", nil),
            ("attachment; filename=\"COM2.log\"", nil),
            ("attachment; filename*=UTF-8''%00bad.pdf", nil),
            (nil, nil),
        ]
        for (header, expected) in cases {
            XCTAssertEqual(ContentDispositionParser.parseFileName(header), expected, "header=\(header ?? "nil")")
        }
    }

    func testPathTraversalOnlyBasename() {
        XCTAssertEqual(ContentDispositionParser.parseFileName("attachment; filename*=UTF-8''..%2F..%2Fevil.txt"), "evil.txt")
        XCTAssertEqual(ContentDispositionParser.parseFileName("attachment; filename=\"..\\..\\evil.txt\""), "evil.txt")
    }

    func testOverlongNameTruncatedKeepingExtension() {
        let header = "attachment; filename=\"" + String(repeating: "a", count: 300) + ".zip\""
        let name = ContentDispositionParser.parseFileName(header)
        XCTAssertNotNil(name)
        XCTAssertLessThanOrEqual(name!.count, 200)
        XCTAssertTrue(name!.hasSuffix(".zip"))
    }

    func testFilenameStarFallsBackToPlainWhenUnusable() {
        XCTAssertEqual(ContentDispositionParser.parseFileName("attachment; filename=\"fallback-good.pdf\"; filename*=UTF-8''%00bad.pdf"),
                       "fallback-good.pdf")
        XCTAssertEqual(ContentDispositionParser.parseFileName("attachment; filename=\"fallback.bin\"; filename*="),
                       "fallback.bin")
        XCTAssertEqual(ContentDispositionParser.parseFileName("attachment; filename*=\"UTF-8''quoted-star.txt\""),
                       "quoted-star.txt")
        XCTAssertEqual(ContentDispositionParser.parseFileName("attachment; size=123; filename=\"size-before.pdf\"; creation-date=\"today\""),
                       "size-before.pdf")
    }

    func testEscapedQuoteInsideQuotedFilenameDoesNotBreakSplit() {
        // 含转义引号时，后面的分号参数不能被误当成文件名
        let header = "attachment; filename=\"a\\\";b.pdf\"; size=1"
        XCTAssertNil(ContentDispositionParser.parseFileName(header))
    }

    // ---- RFC 2231/6266 续行参数 ----

    func testFilenameContinuationExtendedSegments() {
        // 先拼接各段编码串再统一百分号解码，跨段截断的多字节字符也能还原
        let cases: [(String, String?)] = [
            ("attachment; filename*0*=UTF-8''%E4%B8%AD%E6%96%87; filename*1*=%E6%96%87%E4%BB%B6.txt", "中文文件.txt"),
            // "文" 被截断在两段之间
            ("attachment; filename*0*=UTF-8''%E4%B8%AD%E6; filename*1*=%96%87.txt", "中文.txt"),
            ("attachment; FILENAME*2* =%E6%96%87 ; fileNAME*0*=UTF-8'zh-cn'%E4%B8%AD; Filename*3*=%E4%BB%B6.txt; filename*1*=%E6%96%87", "中文文件.txt"),
            ("attachment; filename*0*=\"UTF-8''%E4%B8%AD\"; filename*1*=\"%E6%96%87.txt\"", "中文.txt"),
            ("attachment; filename*0*=ISO-8859-1''caf%E9; filename*1*=.txt", "café.txt"),
            ("attachment; filename*0*=UTF-8''%E4%B8%AD; filename*1=\".txt\"", "中.txt"),
        ]
        for (header, expected) in cases {
            XCTAssertEqual(ContentDispositionParser.parseFileName(header), expected, "header=\(header)")
        }
        let overlong = ContentDispositionParser.parseFileName("attachment; filename*0*=UTF-8''" + String(repeating: "a", count: 300) + "; filename*1*=.zip")
        XCTAssertNotNil(overlong)
        XCTAssertLessThanOrEqual(overlong!.count, 200)
        XCTAssertTrue(overlong!.hasSuffix(".zip"))
    }

    func testFilenameContinuationExtendedPrefersAndFallsBack() {
        XCTAssertEqual(
            ContentDispositionParser.parseFileName("attachment; filename=\"fallback.bin\"; filename*0*=UTF-8''%E4%B8%AD%E6%96%87; filename*1*=%E6%96%87%E4%BB%B6.txt"),
            "中文文件.txt")
        // 续行结果也要 sanitize：路径穿越只留文件名
        XCTAssertEqual(
            ContentDispositionParser.parseFileName("attachment; filename*0*=UTF-8''..%2F..%2F; filename*1*=evil.txt"),
            "evil.txt")
        // 续行结果含控制字符被拒时回退普通 filename
        XCTAssertEqual(
            ContentDispositionParser.parseFileName("attachment; filename=\"fallback-good.pdf\"; filename*0*=UTF-8''%00bad; filename*1*=.pdf"),
            "fallback-good.pdf")
        // 缺段时不拿半截拼接，回退普通 filename
        XCTAssertEqual(
            ContentDispositionParser.parseFileName("attachment; filename=\"fallback.bin\"; filename*0*=UTF-8''%E4%B8%AD; filename*2*=%E6%96%87.txt"),
            "fallback.bin")
        XCTAssertNil(ContentDispositionParser.parseFileName("attachment; filename*0*=UTF-8''%E4%B8%AD; filename*2*=%E6%96%87.txt"))
        XCTAssertNil(ContentDispositionParser.parseFileName("attachment; filename*1*=abc; filename*2*=def"))
        XCTAssertNil(ContentDispositionParser.parseFileName("attachment; filename*abc*=x; filename*-1*=y"))
        XCTAssertEqual(
            ContentDispositionParser.parseFileName("attachment; filename=\"ok.txt\"; filename*abc*=%E4%B8%AD; filename*-1*=%E6%96%87"),
            "ok.txt")
        XCTAssertEqual(
            ContentDispositionParser.parseFileName("attachment; filename*0*=UTF-8''first; filename*0*=UTF-8''second; filename*1*=.txt"),
            "first.txt")
    }

    func testFilenameContinuationPlainSegments() {
        // plain 续行不做百分号解码
        let cases: [(String, String?)] = [
            ("attachment; filename*0=\"very long \"; filename*1=\"name.bin\"", "very long name.bin"),
            ("attachment; filename0=\"very long \"; filename1=\"name.bin\"", "very long name.bin"),
            ("attachment; filename0=hello; filename1=.txt", "hello.txt"),
            ("attachment; FILENAME*1=\".bin\"; filename*0=\"a;b\"", "a;b.bin"),
            ("attachment; filename*0=\"%E4%B8%AD\"; filename*1=\".txt\"", "%E4%B8%AD.txt"),
            ("attachment; filename=\"fallback.bin\"; filename*0=\"real\"; filename*1=\".pdf\"", "real.pdf"),
            ("attachment; filename=\"fallback.bin\"; filename*0=\"real\"; filename*2=\".pdf\"", "fallback.bin"),
            ("attachment; filename*0=\"\"; filename*1=\"a<b.bin\"", nil),
            // 普通 filename* 单值优先于 plain 续行
            ("attachment; filename*0=\"plain\"; filename*1=\".bin\"; filename*=UTF-8''star.txt", "star.txt"),
        ]
        for (header, expected) in cases {
            XCTAssertEqual(ContentDispositionParser.parseFileName(header), expected, "header=\(header)")
        }
        // plain 续行拼完再做乱码修复，被切开的多字节字符也能还原
        let utf8 = Array("中文.txt".utf8)
        let latin1 = utf8.map { Character(UnicodeScalar($0)) }.map(String.init)
        let split = latin1.count / 2
        let head = latin1[..<split].joined()
        let tail = latin1[split...].joined()
        let header = "attachment; filename*0=\"\(head)\"; filename*1=\"\(tail)\""
        XCTAssertEqual(ContentDispositionParser.parseFileName(header), "中文.txt", "header=\(header)")
    }

    // ---- 解码失败或含 U+FFFD 时拒绝并回退 ----

    func testFilenameStarInvalidDecodingFallsBackInsteadOfReplacementChar() {
        let invalidStars = [
            "filename*=UTF-8''%FF%FE",
            "filename*=UTF-8''%C3%28",
            "filename*=UTF-8''%E4%B8%AD%FF.txt",
            "filename*=UTF-8''%EF%BF%BDbad.txt",
            "filename*=UTF-8''%E4%B8%AD%EF%BF%BD.txt",
            "filename*=UTF-8''bad\u{FFFD}.txt",
            "filename*=UTF-8''bad\u{FFFD}%20ok.txt",
            "filename*=ISO-8859-1''bad\u{FFFD}%E9.txt",
            "filename*=Shift_JIS''%FF%FF",
            "filename*=GB18030''%FF%FF",
        ]
        for star in invalidStars {
            XCTAssertEqual(ContentDispositionParser.parseFileName("attachment; filename=\"fallback.txt\"; \(star)"),
                           "fallback.txt", "star=\(star)")
            XCTAssertNil(ContentDispositionParser.parseFileName("attachment; \(star)"), "star=\(star)")
        }
        XCTAssertEqual(
            ContentDispositionParser.parseFileName("attachment; filename*=UTF-8''%FF%FE; filename*=UTF-8''good.txt"),
            "good.txt")
    }

    func testFilenameContinuationInvalidExtBytesFallBack() {
        let invalidContinuations = [
            "filename*0*=UTF-8''%FF%FE; filename*1*=.txt",
            "filename*0*=UTF-8''%E4%B8%AD; filename*1*=%FF%FE.txt",
            "filename*0*=UTF-8''%C3%28; filename*1*=.txt",
            "filename*0*=UTF-8''%EF%BF%BDbad; filename*1*=.txt",
            "filename*0*=Shift_JIS''%FF%FF; filename*1*=.txt",
        ]
        for continuation in invalidContinuations {
            XCTAssertNil(ContentDispositionParser.parseFileName("attachment; \(continuation)"), "continuation=\(continuation)")
            XCTAssertEqual(
                ContentDispositionParser.parseFileName("attachment; filename=\"fallback.bin\"; \(continuation)"),
                "fallback.bin", "continuation=\(continuation)")
        }
        XCTAssertEqual(
            ContentDispositionParser.parseFileName("attachment; filename*0*=UTF-8''%FF%FE; filename*1*=.txt; filename*=UTF-8''good.pdf"),
            "good.pdf")
    }

    func testFilenameStarValidCharsetsStillDecode() {
        let cases: [(String, String)] = [
            ("attachment; filename*=UTF-8''%E6%8A%A5%E5%91%8A-%F0%9F%93%84.pdf", "报告-📄.pdf"),
            ("attachment; filename*0*=UTF-8''%E4%B8%AD%E6; filename*1*=%96%87.txt", "中文.txt"),
            ("attachment; filename*=ISO-8859-1''caf%E9.txt", "café.txt"),
            ("attachment; filename*=Shift_JIS''%82%A0.txt", "あ.txt"),
            ("attachment; filename*=GB18030''%D6%D0%CE%C4.txt", "中文.txt"),
            ("attachment; filename*=EUC-JP''%A4%A2.txt", "あ.txt"),
        ]
        for (header, expected) in cases {
            XCTAssertEqual(ContentDispositionParser.parseFileName(header), expected, "header=\(header)")
        }
    }

    // ---- 字面非 ASCII 与 %XX 混排不丢失、不产生 U+FFFD ----

    func testFilenameStarLiteralUnicodeMixedWithPercentEncoding() {
        let cases: [(String, String?)] = [
            // 字面中文 + %20：中文不能丢
            ("attachment; filename*=UTF-8''中文%20文件.txt", "中文 文件.txt"),
            ("attachment; filename*=UTF-8''中文%2Epdf", "中文.pdf"),
            ("attachment; filename*=UTF-8''报告.final%20v2.pdf", "报告.final v2.pdf"),
            ("attachment; filename*=UTF-8''季度报告%20(终稿).pdf", "季度报告 (终稿).pdf"),
            ("attachment; filename*=UTF-8''café%20(1).txt", "café (1).txt"),
            ("attachment; filename*=UTF-8''café%C3%A9.txt", "caféé.txt"),
            ("attachment; filename*=UTF-8''报告📄%20(1).pdf", "报告📄 (1).pdf"),
            ("attachment; filename*=UTF-8''📄%F0%9F%93%84.txt", "📄📄.txt"),
            ("attachment; filename*=UTF-8''%E4%B8%AD文.txt", "中文.txt"),
            ("attachment; filename*=UTF-8''中%E6%96%87.txt", "中文.txt"),
            ("attachment; filename*=UTF-8''%E4%B8%AD文%E6%96%87%E4%BB%B6.txt", "中文文件.txt"),
            ("attachment; filename*=UTF-8''中文%GG.txt", "中文%GG.txt"),
            ("attachment; filename*=UTF-8''中文%2.txt", "中文%2.txt"),
            ("attachment; filename*=UTF-8''中文%", "中文%"),
            ("attachment; filename*=UTF-8''中文%25.txt", "中文%.txt"),
        ]
        for (header, expected) in cases {
            XCTAssertEqual(ContentDispositionParser.parseFileName(header), expected, "header=\(header)")
        }
        let report = ContentDispositionParser.parseFileName("attachment; filename*=UTF-8''报告.final%20v2.pdf")
        XCTAssertEqual(report, "报告.final v2.pdf")
        XCTAssertFalse(report?.hasPrefix(".") ?? true, "result=\(report ?? "nil")")
    }

    func testFilenameStarLiteralUnicodeInvalidBytesStillFallBack() {
        let invalidStars = [
            "filename*=UTF-8''中文%FF.txt",
            "filename*=UTF-8''café%FF.txt",
            "filename*=UTF-8''%E4%B8%AD文%FF.txt",
            "filename*=UTF-8''中文%C3%28.txt",
        ]
        for star in invalidStars {
            XCTAssertEqual(ContentDispositionParser.parseFileName("attachment; filename=\"fallback.pdf\"; \(star)"),
                           "fallback.pdf", "star=\(star)")
            XCTAssertNil(ContentDispositionParser.parseFileName("attachment; \(star)"), "star=\(star)")
        }
        XCTAssertNil(ContentDispositionParser.parseFileName("attachment; filename*=UTF-8''中文\u{FFFD}%20ok.txt"))
    }

    func testFilenameStarLiteralUnicodePreservedAcrossCharsets() {
        let cases: [(String, String?)] = [
            ("attachment; filename*=ISO-8859-1''中文%20caf%E9.txt", "中文 café.txt"),
            ("attachment; filename*=ISO-8859-1''café%E9%20(1).txt", "caféé (1).txt"),
            ("attachment; filename*=ISO-8859-1''中文%FF.txt", "中文ÿ.txt"),
            ("attachment; filename*=Shift_JIS''日本語%20%82%A0.txt", "日本語 あ.txt"),
            ("attachment; filename*=Shift_JIS''中文%20あ.txt", "中文 あ.txt"),
            ("attachment; filename*=GB18030''中文%20%D6%D0%CE%C4.txt", "中文 中文.txt"),
        ]
        for (header, expected) in cases {
            XCTAssertEqual(ContentDispositionParser.parseFileName(header), expected, "header=\(header)")
        }
        XCTAssertNil(ContentDispositionParser.parseFileName("attachment; filename*=Shift_JIS''日本語%FF.txt"))
        XCTAssertEqual(
            ContentDispositionParser.parseFileName("attachment; filename=\"fallback.bin\"; filename*=Shift_JIS''日本語%FF.txt"),
            "fallback.bin")
    }

    func testFilenameContinuationLiteralUnicodeStillDecodes() {
        let cases: [(String, String?)] = [
            ("attachment; filename*0*=UTF-8''报告%E6; filename*1*=%96%87%20(1).pdf", "报告文 (1).pdf"),
            ("attachment; filename*0*=UTF-8''%E4%B8%AD%E6; filename*1*=%96%87; filename*2*=中.txt", "中文中.txt"),
            ("attachment; filename*0*=UTF-8''中文%20; filename*1=\".txt\"", "中文 .txt"),
            ("attachment; filename*0*=ISO-8859-1''中文%20caf; filename*1*=%E9.txt", "中文 café.txt"),
        ]
        for (header, expected) in cases {
            XCTAssertEqual(ContentDispositionParser.parseFileName(header), expected, "header=\(header)")
        }
        XCTAssertEqual(
            ContentDispositionParser.parseFileName("attachment; filename=\"fallback.bin\"; filename*0*=UTF-8''中文%E4%B8%AD; filename*1*=%FF.txt"),
            "fallback.bin")
        XCTAssertNil(ContentDispositionParser.parseFileName("attachment; filename*0*=UTF-8''中文%E4%B8%AD; filename*1*=%FF.txt"))
    }

    // ---- 2. 预解析触发条件 ----

    func testShouldPreresolveCases() {
        let qqURL = "https://c.y.qq.com/cgi-bin/file_redirect.fcg?bid=dldir&file=ecosfile%2Fmusic%2FQQMusicMac.dmg&sign=1-abc"
        let cases: [(String?, String?, Bool)] = [
            ("http://x/a.zip", "chosen.zip", false),
            ("http://x/tok_123", "chosen.bin", false),
            ("http://x/tok_123", nil, true),
            ("http://x/dl/", nil, true),
            ("http://x/a.zip", nil, true),
            ("http://x/a.bin?response-content-disposition=attachment", nil, true),
            ("http://x/a.zip?sign=abc", nil, false),
            ("http://x/a.zip?X-Amz-Signature=zzz", nil, false),
            ("http://x/tok_123?X-Amz-Signature=zzz", nil, true),
            ("http://x/a.zip?sign=abc&file=real.zip", nil, true),
            ("http://x/a.zip?filename=real.zip&token=zzz", nil, true),
            ("http://x/file_redirect.fcg?sign=abc", nil, true),
            ("http://x/download.php?sign=abc", nil, true),
            (qqURL, nil, true),
            ("magnet:?xt=urn:btih:abc", nil, false),
            ("ftp://x/a", nil, false),
            ("", nil, false),
        ]
        for (url, name, expected) in cases {
            XCTAssertEqual(RemoteNameResolver.shouldPreresolve(url: url, explicitFileName: name), expected,
                           "url=\(url ?? "nil") name=\(name ?? "nil")")
        }
    }

    // ---- 预解析只认 200/206，错误响应的 Content-Disposition 不作数 ----

    func testErrorResponseContentDispositionIgnored() async throws {
        let server = try TestFileServer()
        defer { server.dispose() }
        server.addFile("ok", Data("x".utf8), headers: ["Content-Disposition": "attachment; filename=\"real.bin\""])
        // 404 错误页也挂着 Content-Disposition，绝不能当文件名
        server.addFile("missing.pdf", Data("not found".utf8),
                       headers: ["Content-Disposition": "attachment; filename=\"error-page.html\""],
                       status: 404)

        let resolver = RemoteNameResolver()
        let ok = await resolver.resolve(url: server.url("ok"))
        XCTAssertEqual(ok, "real.bin")
        let missing = await resolver.resolve(url: server.url("missing.pdf"))
        XCTAssertNil(missing)
    }
}
