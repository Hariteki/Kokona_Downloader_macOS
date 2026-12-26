import Foundation

/// 下载前预解析真实文件名：发一次 `Range: bytes=0-0` 探测，跟完重定向后只读响应头，
/// 综合最终 URL、重定向头、Content-Disposition 和查询参数解出文件名。
/// 只在没有显式文件名的 HTTP/HTTPS 任务上尝试，任何失败都返回 nil。
public final class RemoteNameResolver {
    /// 与 aria2 默认 UA 一致，让预解析和真正下载看到同样的响应。
    public static let agentHeader = "aria2/1.37.0"
    public static let probeRange = "bytes=0-0"

    /// 疑似签名/鉴权参数（按参数名判断，避免误伤普通参数）。
    private static let signatureKeys: Set<String> = [
        "sign", "signature", "x-amz-signature", "x-goog-signature", "x-oss-signature",
        "expires", "x-amz-expires", "token", "auth", "pwd", "key", "vkey", "oid",
        "x-amz-credential", "x-amz-security-token", "policy"
    ]

    private let log: ((String) -> Void)?

    public init(log: ((String) -> Void)? = nil) { self.log = log }

    private func writeLog(_ line: String) {
        log?(LogSanitizer.redactLine(line))
    }

    public static func shouldPreresolve(url: String?, explicitFileName: String?) -> Bool {
        if let explicitFileName, !explicitFileName.trimmingCharacters(in: .whitespaces).isEmpty { return false }
        guard let url, !url.trimmingCharacters(in: .whitespaces).isEmpty else { return false }
        guard let comps = URLComponents(string: url), let scheme = comps.scheme?.lowercased() else { return false }
        guard scheme == "http" || scheme == "https" else { return false }
        // 查询参数带文件名提示（file= 等）一律探测
        if FileNameResolver.hasQueryNameHint(url) { return true }
        let encodedPath = comps.percentEncodedPath
        let path = comps.path
        let ext = (path as NSString).pathExtension
        let hasExt = ext.count > 1
        if encodedPath.isEmpty || encodedPath.hasSuffix("/") || !hasExt { return true }
        // 路径末段是脚本端点：即使带签名也要探测，真实文件名通常只在重定向后或响应头里
        let last = (path as NSString).lastPathComponent
        if FileNameResolver.isEndpointLike(last) { return true }
        // 带签名的直链有扩展名兜底，跳过探测，避免触碰一次性签名 URL
        let keys = queryKeys(url)
        if keys.contains(where: { isSignatureKey($0) }) { return false }
        return true
    }

    public func resolve(url: String, referer: String? = nil, headers: [String]? = nil,
                        ct: CancellationToken = CancellationToken()) async -> String? {
        guard let uri = URL(string: url) else { return nil }
        if ct.isCancellationRequested || Task.isCancelled { return nil }
        var req = URLRequest(url: uri)
        req.httpMethod = "GET"
        req.setValue(RemoteNameResolver.probeRange, forHTTPHeaderField: "Range")
        req.setValue(RemoteNameResolver.agentHeader, forHTTPHeaderField: "User-Agent")
        req.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if let referer, !referer.isEmpty { req.setValue(referer, forHTTPHeaderField: "Referer") }
        if let headers {
            for line in headers {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                guard !trimmed.isEmpty else { continue }
                guard let colon = trimmed.firstIndex(of: ":") else { continue }
                let name = trimmed[..<colon].trimmingCharacters(in: .whitespaces)
                let value = trimmed[trimmed.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                guard !name.isEmpty, !value.isEmpty else { continue }
                // 这几个头由我们自己控制，不允许调用方覆盖
                let lower = name.lowercased()
                if lower == "range" || lower == "user-agent" || lower == "content-length" || lower == "host" { continue }
                req.setValue(value, forHTTPHeaderField: name)
            }
        }

        do {
            // 只读响应头，收到响应立刻取消正文：服务器忽略 Range 返回 200 时也不会下载整份文件
            let result = try await HttpProbe.probeHeaders(req, timeoutSeconds: 6, ct: ct)
            // 只认 200/206：错误页也可能挂着 Content-Disposition，不能拿它当落盘名
            guard result.statusCode == 200 || result.statusCode == 206 else {
                writeLog("预解析忽略非成功响应（HTTP \(result.statusCode)）")
                return nil
            }
            if ct.isCancellationRequested { return nil }
            var intermediateURLs: [String] = []
            for r in result.redirects {
                if !r.url.isEmpty { intermediateURLs.append(r.url) }
                if let loc = r.location, !loc.isEmpty { intermediateURLs.append(loc) }
            }
            let picked = FileNameResolver.pick(
                explicit: nil,
                suggested: nil,
                url: url,
                finalURL: result.finalURL.isEmpty ? nil : result.finalURL,
                contentDisposition: result.contentDisposition,
                redirectContentDispositions: result.redirects.compactMap { $0.contentDisposition },
                intermediateURLs: intermediateURLs,
                contentLocation: result.headers["content-location"]
            )
            // 兜底名、端点名或无扩展名 token 不能当最终文件名，返回 nil 交给真正下载时重新解析
            var knownURLs = [url]
            if !result.finalURL.isEmpty { knownURLs.append(result.finalURL) }
            knownURLs.append(contentsOf: intermediateURLs)
            if let loc = result.headers["content-location"], !loc.isEmpty { knownURLs.append(loc) }
            guard FileNameResolver.isTrustedRealName(picked, urls: knownURLs) else {
                writeLog("预解析结果「\(picked)」只是兜底/端点/临时名，忽略（HTTP \(result.statusCode)，最终 URL=\(RemoteNameResolver.trimForLog(result.finalURL))）")
                return nil
            }
            writeLog("预解析文件名：\(picked)（HTTP \(result.statusCode)，最终 URL=\(RemoteNameResolver.trimForLog(result.finalURL))）")
            return picked
        } catch {
            writeLog("预解析文件名失败（忽略）: \(error.localizedDescription)")
            return nil
        }
    }

    // MARK: - 查询参数辅助

    private static func queryKeys(_ url: String) -> Set<String> {
        guard let comps = URLComponents(string: url),
              let rawQuery = comps.percentEncodedQuery, !rawQuery.isEmpty else { return [] }
        var keys = Set<String>()
        for pair in rawQuery.split(separator: "&", omittingEmptySubsequences: true) {
            let rawKey = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                .first.map(String.init) ?? ""
            let spaced = rawKey.replacingOccurrences(of: "+", with: " ")
            let key = (spaced.removingPercentEncoding ?? spaced).lowercased()
            if !key.isEmpty { keys.insert(key) }
        }
        return keys
    }

    private static func isSignatureKey(_ key: String) -> Bool {
        if signatureKeys.contains(key) { return true }
        return key.contains("signature") || key.contains("token") || key.contains("credential") || key.contains("expires")
    }

    private static func trimForLog(_ s: String) -> String {
        let redacted = LogSanitizer.redactURL(s)
        return redacted.count <= 120 ? redacted : String(redacted.prefix(120)) + "…"
    }
}
