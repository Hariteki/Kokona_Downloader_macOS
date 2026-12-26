import Foundation
@testable import KokonaCore

/// 文件名测试站点：本地 HTTP 服务器，覆盖 URL 路径、重定向、Content-Disposition、查询参数等文件名来源。
final class FileNameTestSite: @unchecked Sendable {
    let server: TestFileServer
    let payload: Data

    init() throws {
        server = try TestFileServer()
        payload = Data(repeating: 0x5A, count: 64 * 1024)
        setUpRoutes()
    }

    deinit { server.dispose() }

    func dispose() { server.dispose() }

    func url(_ path: String) -> String { server.url(path) }

    /// 仿 QQ 音乐链接：file_redirect.fcg 重定向后才是真实文件名。
    var qqURL: String {
        url("cgi-bin/file_redirect.fcg?bid=dldir&file=ecosfile%2Fmusic_clntupate%2Fmac%2Fother%2FQQMusicMac11.12.0Build01.dmg&sign=1-0c58d5cc333cbb8768a0b6329cf28434a3ea19671274a416d1f3e64a8f27d73f-6b24d923")
    }
    let qqRealName = "QQMusicMac11.12.0Build01.dmg"

    /// 带签名参数的直链，301 到另一个文件名。
    var signedRedirectURL: String { url("signed/a.zip?sign=abc") }
    let signedRealName = "real-signed.bin"

    var fileURL: String { url("signed/real-signed.bin") }

    private func setUpRoutes() {
        // ---- 1. 基础 URL 路径 ----
        server.addFile("files/archive.zip", payload)
        server.addFile("files/%E5%AD%A3%E5%BA%A6%E6%8A%A5%E5%91%8A%20final.pdf", payload)
        server.addFile("files/photo.jpg", payload)
        server.addFile("files/a.mp4", payload)
        server.addFile("files/path-name.zip", payload)
        server.addFile("dl/", payload)

        // ---- 2. QQ 音乐：最终 URL 才是真实文件名 ----
        server.addFile("ecosfile/music_clntupate/mac/other/QQMusicMac11.12.0Build01.dmg", payload)
        server.addRedirect("cgi-bin/file_redirect.fcg",
                           to: url("ecosfile/music_clntupate/mac/other/QQMusicMac11.12.0Build01.dmg?sign=1-0c58d5cc333cbb8768a0b6329cf28434a3ea19671274a416d1f3e64a8f27d73f-6b24d923"))

        // ---- 3. 多跳重定向：301 → 302 → 307 ----
        server.addRedirect("start.php", to: url("redir/hop1"), status: 301)
        server.addRedirect("redir/hop1", to: url("redir/hop2"), status: 302)
        server.addRedirect("redir/hop2", to: url("files/final-multi.mp4"), status: 307)
        server.addFile("files/final-multi.mp4", payload)

        // ---- 4. 重定向到无扩展名 CDN 对象，原始 URL 路径才有真实名 ----
        server.addRedirect("releases/App-1.2.3.dmg", to: url("objects/8f3a2c1b"))
        server.addFile("objects/8f3a2c1b", payload)

        // ---- 5. 脚本端点 → 真实文件 ----
        server.addRedirect("download.php", to: url("files/real-from-redirect.mp4"))
        server.addFile("files/real-from-redirect.mp4", payload)

        // ---- 6. 302 响应自带 Content-Disposition ----
        server.addRedirect("redir/with-cd", to: url("objects/opaque-token"), status: 302,
                           headers: ["Content-Disposition": "attachment; filename=\"redirect-declared.zip\""])
        server.addFile("objects/opaque-token", payload)

        // ---- 7. 相对 Location ----
        server.addRedirect("redir/relative", to: "/files/relative-final.txt")
        server.addFile("files/relative-final.txt", payload)

        // ---- 8. 重定向到错误页：错误响应的文件名不得采用 ----
        server.addRedirect("redir/to-404", to: url("errors/missing.html"))
        server.addFile("errors/missing.html", Data("not found".utf8),
                       headers: ["Content-Disposition": "attachment; filename=\"error-page.html\""], status: 404)
        server.addFile("error-direct.php", Data("not found".utf8),
                       headers: ["Content-Disposition": "attachment; filename=\"error-page-direct.html\""], status: 404)

        // ---- 9. Content-Disposition 各种形态 ----
        server.addFile("cd/star", payload,
                       headers: ["Content-Disposition": "attachment; filename*=UTF-8''%E6%8A%A5%E5%91%8A%20%281%29.pdf"])
        server.addFile("cd/star-and-plain", payload,
                       headers: ["Content-Disposition": "attachment; filename=\"fallback.bin\"; filename*=UTF-8''real.pdf"])
        server.addFile("cd/malformed-star.pdf", payload,
                       headers: ["Content-Disposition": "attachment; filename=\"fallback-good.pdf\"; filename*=UTF-8''%00bad.pdf"])
        server.addFile("cd/semicolon", payload,
                       headers: ["Content-Disposition": "attachment; filename=\"a;b.pdf\""])
        server.addFile("cd/traversal", payload,
                       headers: ["Content-Disposition": "attachment; filename=\"../../evil.txt\""])
        server.addFile("cd/illegal.pdf", payload,
                       headers: ["Content-Disposition": "attachment; filename=\"bad<name>.pdf\""])
        server.addFile("cd/inline", payload,
                       headers: ["Content-Disposition": "inline; filename=\"inline-name.txt\""])
        server.addFile("cd/unquoted", payload,
                       headers: ["Content-Disposition": "attachment; filename=plain-unquoted.txt"])
        server.addFile("cd/quoted-star", payload,
                       headers: ["Content-Disposition": "attachment; filename*=\"UTF-8''quoted-star.txt\""])
        server.addFile("cd/empty.pdf", payload,
                       headers: ["Content-Disposition": "attachment; filename=\"\""])
        server.addFile("cd/size-before", payload,
                       headers: ["Content-Disposition": "attachment; size=123; filename=\"size-before.pdf\"; creation-date=\"today\""])

        // ---- 10. 查询参数文件名提示 ----
        server.addFile("query/file.php", payload)
        server.addFile("query/s3", payload)
        server.addFile("query/nested", payload)
        server.addFile("query/weak", payload)
        server.addFile("query/weak-bad", payload)
        server.addFile("query/traversal.php", payload)
        server.addFile("query/plus", payload)
        server.addFile("query/double.php", payload)
        server.addFile("query/unicode.php", payload)

        // ---- 11. 签名直链：按最终 URL 命名 ----
        server.addRedirect("signed/a.zip", to: url("files/real-signed.bin"))
        server.addFile("files/real-signed.bin", payload)

        // ---- 12. 忽略 Range 且正文卡住：预解析要立刻返回 ----
        server.addFile("big/stall.bin", Data(repeating: 0x33, count: 256 * 1024),
                       headers: ["Content-Disposition": "attachment; filename=\"stalled-still-named.bin\""],
                       chunkBytes: 1024, ignoreRange: true, stallAfterBytes: 1)

        // ---- 13. 预解析透传请求头 ----
        server.addFile("auth/needs-header.php", payload,
                       headers: ["Content-Disposition": "attachment; filename=\"auth-header.pdf\""])
    }
}
