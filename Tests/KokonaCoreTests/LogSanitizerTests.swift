import XCTest
@testable import KokonaCore

/// 日志脱敏规则单测：URL 凭证/query/fragment、磁力、畸形输入，以及不误伤本地路径和普通文本。
final class LogSanitizerTests: XCTestCase {
    // MARK: - URL

    func testRedactURLStripsUserInfoQueryAndFragment() {
        XCTAssertEqual(
            LogSanitizer.redactURL("https://alice:secret@example.com:8443/path/file.bin?token=abc&sig=xyz#frag"),
            "https://example.com:8443/path/file.bin")
        XCTAssertEqual(
            LogSanitizer.redactURL("https://user:p%40ss@example.com/a%20b/c?x=1"),
            "https://example.com/a%20b/c")
        XCTAssertEqual(
            LogSanitizer.redactURL("http://example.com?token=abc"),
            "http://example.com")
        XCTAssertEqual(
            LogSanitizer.redactURL("ftp://user:pass@ftp.example.com/pub/file.iso;type=i?k=v"),
            "ftp://ftp.example.com/pub/file.iso;type=i")
        XCTAssertEqual(
            LogSanitizer.redactURL("http://127.0.0.1:8080/download/file.bin#top"),
            "http://127.0.0.1:8080/download/file.bin")
    }

    func testRedactURLHandlesEncodedAndUppercaseSchemes() {
        let out = LogSanitizer.redactURL("HTTPS://User:Pa%3Ass@Example.com/Path/File?Token=Leak#Frag")
        XCTAssertFalse(out.lowercased().contains("user"), "不应残留 userinfo：\(out)")
        XCTAssertFalse(out.lowercased().contains("pa%3ass"), "不应残留 userinfo：\(out)")
        XCTAssertFalse(out.lowercased().contains("token"), "不应残留 query：\(out)")
        XCTAssertFalse(out.lowercased().contains("frag"), "不应残留 fragment：\(out)")
        XCTAssertTrue(out.lowercased().contains("example.com/path/file"), "应保留 scheme/host/path：\(out)")
    }

    func testRedactURLMalformedAndControlInputDoesNotCrashOrLeak() {
        XCTAssertEqual(LogSanitizer.redactURL(""), "")
        XCTAssertEqual(LogSanitizer.redactURL("https://"), "https://")

        let malformedUserInfo = LogSanitizer.redactURL("https://user:pass@")
        XCTAssertFalse(malformedUserInfo.contains("user"), "畸形 URL 不应泄露用户名：\(malformedUserInfo)")
        XCTAssertFalse(malformedUserInfo.contains("pass"), "畸形 URL 不应泄露密码：\(malformedUserInfo)")
        XCTAssertTrue(malformedUserInfo.hasPrefix("https://"))

        let withSpace = LogSanitizer.redactURL("https://user:p ass@host.test/a b?token=LEAK#f")
        XCTAssertFalse(withSpace.contains("p ass"), "含空格畸形 URL 不应泄露密码：\(withSpace)")
        XCTAssertFalse(withSpace.contains("LEAK"), "含空格畸形 URL 不应泄露 query：\(withSpace)")
        XCTAssertTrue(withSpace.contains("host.test"), "应保留 host：\(withSpace)")

        let ipv6 = LogSanitizer.redactURL("http://user:pw@[::1]:8080/a?token=LEAK")
        XCTAssertFalse(ipv6.contains("user"), "IPv6 URL 不应泄露 userinfo：\(ipv6)")
        XCTAssertFalse(ipv6.contains("pw"), "IPv6 URL 不应泄露密码：\(ipv6)")
        XCTAssertFalse(ipv6.contains("LEAK"), "IPv6 URL 不应泄露 query：\(ipv6)")
        XCTAssertTrue(ipv6.contains("[::1]:8080/a"), "应保留 host/port/path：\(ipv6)")

        let malformedBracket = LogSanitizer.redactURL("http://[::1/path?token=LEAK")
        XCTAssertFalse(malformedBracket.contains("LEAK"), "非法 IPv6 URL 不应泄露 query：\(malformedBracket)")

        let injected = LogSanitizer.redactURL("https://u:sec\nret@host.test/a?t=LEAK")
        XCTAssertFalse(injected.contains("sec"), "控制字符 URL 不应泄露密码：\(injected)")
        XCTAssertFalse(injected.contains("ret"), "控制字符 URL 不应泄露密码：\(injected)")
        XCTAssertFalse(injected.contains("LEAK"), "控制字符 URL 不应泄露 query：\(injected)")
        XCTAssertFalse(injected.contains("\n"), "输出不得含换行：\(injected)")
    }

    // MARK: - 磁力

    func testRedactMagnetKeepsOnlyInfoHash() {
        let hash = "0123456789abcdef0123456789abcdef01234567"
        let magnet = "magnet:?xt=urn:btih:\(hash)&dn=Secret%20Name&tr=http%3A%2F%2Ftracker.test%2FpassKey"
            + "&xs=https%3A%2F%2Fuser%3Apw%40x.test%2Fm"
        XCTAssertEqual(LogSanitizer.redactMagnet(magnet), "magnet:?xt=urn:btih:\(hash)")
    }

    func testRedactMagnetSupportsBase32BtmhAndPercentEncodedXt() {
        let base32 = "ABCDEFGHIJKLMNOPQRSTUVWXYZ234567"
        XCTAssertEqual(
            LogSanitizer.redactMagnet("magnet:?xt=urn:btih:\(base32)&dn=secret"),
            "magnet:?xt=urn:btih:\(base32)")

        let btmh = "1220abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789"
        XCTAssertEqual(
            LogSanitizer.redactMagnet("magnet:?xt=urn:btmh:\(btmh)&tr=http://t.test"),
            "magnet:?xt=urn:btmh:\(btmh)")

        let hash = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
        XCTAssertEqual(
            LogSanitizer.redactMagnet("magnet:?dn=secret&xt=urn%3Abtih%3A\(hash)&tr=http://t.test"),
            "magnet:?xt=urn:btih:\(hash)")
    }

    func testRedactMagnetWithoutValidXtDropsAllParameters() {
        XCTAssertEqual(LogSanitizer.redactMagnet("magnet:?dn=secret&tr=http://tracker/PassKey"), "magnet:<redacted>")
        XCTAssertEqual(LogSanitizer.redactMagnet("magnet:?xt=urn:btih:short&dn=secret"), "magnet:<redacted>")
        XCTAssertEqual(LogSanitizer.redactMagnet("magnet:?xt=urn:btih:zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz&dn=s"),
                       "magnet:<redacted>")
        XCTAssertEqual(LogSanitizer.redactMagnet("magnet:"), "magnet:")
        let malformed = LogSanitizer.redactMagnet("magnet:?xt=urn:btih:\n&dn=secret")
        XCTAssertFalse(malformed.contains("secret"))
        XCTAssertFalse(malformed.contains("\n"))
    }

    // MARK: - 整行兜底

    func testRedactLineScansMultipleURLsAndMagnetsInText() {
        let hash = "00112233445566778899aabbccddeeff00112233"
        let line = "API 新建任务: gid-1 <- https://u:p@host.test/a?token=T1, "
            + "magnet:?xt=urn:btih:\(hash)&dn=Secret&tr=http://t.test/PassKey"
        let out = LogSanitizer.redactLine(line)
        XCTAssertTrue(out.hasPrefix("API 新建任务: gid-1 <- "), "应保留普通文本：\(out)")
        XCTAssertTrue(out.contains("https://host.test/a"), "应保留 URL 定位信息：\(out)")
        XCTAssertTrue(out.contains("magnet:?xt=urn:btih:\(hash)"), "应保留 infohash：\(out)")
        XCTAssertFalse(out.contains("u:p"), "不应残留 userinfo：\(out)")
        XCTAssertFalse(out.contains("T1"), "不应残留 query：\(out)")
        XCTAssertFalse(out.contains("Secret"), "不应残留 dn：\(out)")
        XCTAssertFalse(out.contains("PassKey"), "不应残留 tracker 密钥：\(out)")
        XCTAssertFalse(out.contains("http://t.test"), "不应残留 tr：\(out)")
        XCTAssertFalse(out.contains("tr="), "不应残留 tr：\(out)")
        XCTAssertFalse(out.contains("token="), "不应残留 query：\(out)")

        // 幂等：二次脱敏结果不变
        XCTAssertEqual(LogSanitizer.redactLine(out), out)
    }

    func testRedactLinePreservesChinesePunctuationAndBrackets() {
        let hash = "abcdefabcdefabcdefabcdefabcdefabcdefabcd"
        let line = "等待确认: magnet:?xt=urn:btih:\(hash)&dn=机密）"
        let out = LogSanitizer.redactLine(line)
        XCTAssertEqual(out, "等待确认: magnet:?xt=urn:btih:\(hash)）")

        let bracket = "最终 URL=(https://u:p@h.test/x?token=T)"
        let out2 = LogSanitizer.redactLine(bracket)
        XCTAssertEqual(out2, "最终 URL=(https://h.test/x)")

        let err = "连接失败: https://u:p@h.test/x?token=T，请重试"
        let out3 = LogSanitizer.redactLine(err)
        XCTAssertEqual(out3, "连接失败: https://h.test/x，请重试")
    }

    func testRedactLineCollapsesInjectedNewlines() {
        let out = LogSanitizer.redactLine("line1\nhttps://u:p@h.test/x?token=T\r\nline3")
        XCTAssertFalse(out.contains("\n"), "输出不得含换行：\(out)")
        XCTAssertFalse(out.contains("\r"), "输出不得含回车：\(out)")
        XCTAssertFalse(out.contains("u:p"), "不应残留 userinfo：\(out)")
        XCTAssertFalse(out.contains("token=T"), "不应残留 query：\(out)")
        XCTAssertTrue(out.contains("line1") && out.contains("line3"))
    }

    // MARK: - 不误伤本地路径/普通文本

    func testRedactDoesNotAlterLocalPathsOrPlainText() {
        let localPath = "/Users/alice/Movies/foo?bar.bin"
        XCTAssertEqual(LogSanitizer.redactURL(localPath), localPath)
        XCTAssertEqual(LogSanitizer.redactLine("已保存到 \(localPath)"), "已保存到 \(localPath)")

        let winPath = #"C:\Users\me\file?x=1"#
        XCTAssertEqual(LogSanitizer.redactURL(winPath), winPath)

        XCTAssertEqual(LogSanitizer.redactLine("普通日志：文件名 100% 完成（HTTP 200）"),
                       "普通日志：文件名 100% 完成（HTTP 200）")
        XCTAssertEqual(LogSanitizer.redactLine("httpbin.org/path?x=1"), "httpbin.org/path?x=1")
        XCTAssertEqual(LogSanitizer.redactLine("预解析文件名：file.bin（HTTP 206）"),
                       "预解析文件名：file.bin（HTTP 206）")
    }

    func testRedactURLListJoinsRedactedURLs() {
        let joined = LogSanitizer.redactURLList([
            "https://u1:p1@a.test/1?token=t1",
            "http://u2:p2@b.test:81/2?sig=t2#f"
        ])
        XCTAssertEqual(joined, "https://a.test/1, http://b.test:81/2")
    }

    func testRedactLineOnLocalizedErrorWithURL() {
        let out = LogSanitizer.redactLine("[seg] 连接失败: https://user:pass@example.com/file.bin?token=secret")
        XCTAssertTrue(out.hasPrefix("[seg] 连接失败: "))
        XCTAssertFalse(out.contains("user"))
        XCTAssertFalse(out.contains("pass"))
        XCTAssertFalse(out.contains("secret"))
        XCTAssertTrue(out.contains("https://example.com/file.bin"))
    }

    // MARK: - URL 内含括号/引号/空格/IPv6 不得提前截断

    func testRedactLineHandlesIPv6UserInfoAndQueryWithoutTruncation() {
        let line = "连接失败: http://alice:s3cr3t@[::1]:8080/a?token=SECRET&sig=SIG（重试）"
        let out = LogSanitizer.redactLine(line)
        XCTAssertTrue(out.contains("http://[::1]:8080/a"), "IPv6 保留 host/path：\(out)")
        XCTAssertFalse(out.contains("alice"), "不应残留 userinfo：\(out)")
        XCTAssertFalse(out.contains("s3cr3t"), "不应残留密码：\(out)")
        XCTAssertFalse(out.contains("SECRET"), "不应残留 query token：\(out)")
        XCTAssertFalse(out.contains("SIG"), "不应残留 query 签名：\(out)")
        XCTAssertTrue(out.hasSuffix("（重试）"), "中文上下文应保留：\(out)")
    }

    func testRedactLineHandlesParenthesesAndSingleQuoteInsideURL() {
        let line = "URL: https://u:p@host.test/download(1)/it's?token=SECRET&x=1 完成"
        let out = LogSanitizer.redactLine(line)
        XCTAssertTrue(out.contains("https://host.test/download(1)/it's"), "路径括号/单引号应保留：\(out)")
        XCTAssertFalse(out.contains("u:p"), "不应残留 userinfo：\(out)")
        XCTAssertFalse(out.contains("SECRET"), "括号/单引号不得导致 query 截断泄露：\(out)")
        XCTAssertFalse(out.contains("token="), "不应残留 query：\(out)")
        XCTAssertTrue(out.hasSuffix(" 完成"), "后续日志文案应保留：\(out)")
    }

    func testRedactLineHandlesQueryArrayBrackets() {
        let line = "GET https://u:p@example.com/api?filter[]=SECRET&token=TOK&arr[0]=1"
        let out = LogSanitizer.redactLine(line)
        XCTAssertTrue(out.contains("GET https://example.com/api"), "保留请求前缀与 URL 定位：\(out)")
        XCTAssertFalse(out.contains("SECRET"), "查询数组 [] 不得提前截断：\(out)")
        XCTAssertFalse(out.contains("TOK"), "不应残留 query token：\(out)")
        XCTAssertFalse(out.contains("filter"), "不应残留 query：\(out)")
    }

    func testRedactLineHandlesSpacesInsideURLAndUserInfo() {
        let line1 = "下载 https://example.com/a b/file.bin?token=SECRET 完成"
        let out1 = LogSanitizer.redactLine(line1)
        XCTAssertTrue(out1.contains("https://example.com/a b/file.bin"), "路径内空格应保留：\(out1)")
        XCTAssertFalse(out1.contains("SECRET"), "空格不得导致 query 截断：\(out1)")
        XCTAssertTrue(out1.hasSuffix(" 完成"), "后续中文文案应保留：\(out1)")

        let line2 = "代理 https://user name:pa ss@example.com/a?token=SECRET 后继续"
        let out2 = LogSanitizer.redactLine(line2)
        XCTAssertTrue(out2.contains("https://example.com/a"), "应保留真正 host/path：\(out2)")
        XCTAssertFalse(out2.contains("user name"), "不应残留 userinfo 用户名：\(out2)")
        XCTAssertFalse(out2.contains("pa ss"), "不应残留 userinfo 密码：\(out2)")
        XCTAssertFalse(out2.contains("SECRET"), "不应残留 query token：\(out2)")
        XCTAssertTrue(out2.hasSuffix(" 后继续"), "后续中文文案应保留：\(out2)")

        let line3 = "https://host.test/a?token=SECRET PART2 结束"
        let out3 = LogSanitizer.redactLine(line3)
        XCTAssertFalse(out3.contains("SECRET"), "空格分隔的 query 值不得残留：\(out3)")
        XCTAssertFalse(out3.contains("PART2"), "query 值空格后的片段不得残留：\(out3)")
        XCTAssertTrue(out3.hasSuffix(" 结束"), "后续中文文案应保留：\(out3)")
    }

    func testRedactLineSplitsAdjacentURLs() {
        let line = "https://u1:p1@a.test/1?token=T1,https://u2:p2@b.test/2?token=T2 "
            + "https://u3:p3@c.test/3?token=T3"
        let out = LogSanitizer.redactLine(line)
        XCTAssertTrue(out.contains("https://a.test/1"), "相邻 URL 1 应保留：\(out)")
        XCTAssertTrue(out.contains("https://b.test/2"), "逗号相邻 URL 2 应保留：\(out)")
        XCTAssertTrue(out.contains("https://c.test/3"), "空格相邻 URL 3 应保留：\(out)")
        XCTAssertFalse(out.contains("T1") || out.contains("T2") || out.contains("T3"), "不应残留 query：\(out)")
        XCTAssertFalse(out.contains("u1") || out.contains("u2") || out.contains("u3"), "不应残留 userinfo：\(out)")
    }

    func testRedactLineHandlesMalformedMagnetWithSpaces() {
        let hash = "00112233445566778899aabbccddeeff00112233"
        let line = "收到: magnet:?xt=urn:btih:\(hash)&dn=Secret Name&tr=http://tracker.test/pass Key"
            + "&xs=https://u:p@x.test/m 完成"
        let out = LogSanitizer.redactLine(line)
        XCTAssertTrue(out.contains("magnet:?xt=urn:btih:\(hash)"), "应保留 infohash：\(out)")
        XCTAssertFalse(out.contains("Secret"), "不应残留 dn：\(out)")
        XCTAssertFalse(out.contains("Name"), "含空格 dn 片段不应残留：\(out)")
        XCTAssertFalse(out.contains("tracker.test"), "不应残留 tr：\(out)")
        XCTAssertFalse(out.contains("pass Key"), "不应残留 tr 密钥：\(out)")
        XCTAssertFalse(out.contains("xs="), "不应残留 xs：\(out)")
        XCTAssertFalse(out.contains("tr="), "不应残留 tr 参数：\(out)")
        XCTAssertTrue(out.hasSuffix(" 完成"), "后续中文文案应保留：\(out)")

        let line2 = "magnet:?xt=urn:btih:\(hash)&dn=Secret Name"
        let out2 = LogSanitizer.redactLine(line2)
        XCTAssertEqual(out2, "magnet:?xt=urn:btih:\(hash)", "行尾含空格 dn 也应整体脱敏：\(out2)")
    }

    func testRedactLineKeepsChineseContextAndOuterBracketsWhileRedacting() {
        let hash = "abcdefabcdefabcdefabcdefabcdefabcdefabcd"
        let magnetLine = "等待确认: magnet:?xt=urn:btih:\(hash)&dn=机密）"
        XCTAssertEqual(LogSanitizer.redactLine(magnetLine), "等待确认: magnet:?xt=urn:btih:\(hash)）")

        let bracket = "最终 URL=(https://u:p@h.test/x?token=T)，请重试"
        XCTAssertEqual(LogSanitizer.redactLine(bracket), "最终 URL=(https://h.test/x)，请重试")

        let path = "本地路径 /tmp/a(1)/it's?x=1 保持不变"
        XCTAssertEqual(LogSanitizer.redactLine(path), path)
    }

    func testRedactLineDoesNotOverSwallowNormalLogWordsAndHandlesWrappingQuotes() {
        XCTAssertEqual(LogSanitizer.redactLine("错误: https://h.test/a?token=T failed"),
                       "错误: https://h.test/a failed")
        XCTAssertEqual(LogSanitizer.redactLine("请访问 https://u:p@h.test/a?token=T 后重试"),
                       "请访问 https://h.test/a 后重试")
        XCTAssertEqual(LogSanitizer.redactLine("say \"https://u:p@h.test/a?token=T\" done"),
                       "say \"https://h.test/a\" done")
        // 前文的撇号不能让路径内的单引号被当成外层引号，否则 query 会被截断泄露。
        let apostrophe = "don't https://u:p@h.test/it's?token=SECRET"
        let out = LogSanitizer.redactLine(apostrophe)
        XCTAssertTrue(out.contains("https://h.test/it's"), "路径单引号应保留：\(out)")
        XCTAssertFalse(out.contains("SECRET"), "前文撇号不得导致 query 泄露：\(out)")
        XCTAssertFalse(out.contains("u:p"), "不应残留 userinfo：\(out)")
    }

    func testRedactLineDoesNotLeakQueryOrUserInfoAcrossFullWidthPunctuation() {
        // 全角标点分隔的 query 仍属链接内部，不能原样泄露
        let line1 = "下载失败: https://h.test/a?token=SECRET，leak=LEAK&x=1 结束"
        let out1 = LogSanitizer.redactLine(line1)
        XCTAssertTrue(out1.contains("https://h.test/a"), "应保留 host/path：\(out1)")
        XCTAssertFalse(out1.contains("SECRET"), "全角逗号不得导致 query 截断泄露：\(out1)")
        XCTAssertFalse(out1.contains("LEAK") || out1.contains("leak="), "标点后的 query 参数不得残留：\(out1)")
        XCTAssertTrue(out1.hasSuffix(" 结束"), "后续日志文案应保留：\(out1)")

        let line2 = "代理 https://u:p@h.test，user2:pass2@real.test/a?token=SECRET（重试）"
        let out2 = LogSanitizer.redactLine(line2)
        XCTAssertTrue(out2.contains("https://real.test/a"), "应保留真实 host/path：\(out2)")
        XCTAssertFalse(out2.contains("u:p") || out2.contains("pass2") || out2.contains("user2"),
                       "全角标点后的 userinfo 不得残留：\(out2)")
        XCTAssertFalse(out2.contains("SECRET"), "query 不得残留：\(out2)")
        XCTAssertTrue(out2.hasSuffix("（重试）"), "中文上下文应保留：\(out2)")

        let hash = "00112233445566778899aabbccddeeff00112233"
        let line3 = "收到: magnet:?xt=urn:btih:\(hash)&dn=机密，tr=http://tracker.test/key"
        let out3 = LogSanitizer.redactLine(line3)
        XCTAssertEqual(out3, "收到: magnet:?xt=urn:btih:\(hash)", "只应保留 infohash：\(out3)")

        XCTAssertEqual(LogSanitizer.redactLine("访问 https://h.test/a?token=T，请重试"),
                       "访问 https://h.test/a，请重试")
    }
}
