import Foundation

/// 统一文件名解析：把显式文件名、Content-Disposition、最终 URL、查询参数提示按可信度排序，选出最像用户期望的文件名。
/// URL/查询来源的名字都会解码、取 basename 并净化，避免把 `file_redirect.fcg`、`download.php` 这类端点名落盘。
public enum FileNameResolver {

    // MARK: - 内部类型

    private struct QueryHint {
        var name: String
        var strong: Bool
        var plausible: Bool
    }

    private struct RawQueryItem {
        var key: String
        var value: String
    }

    // MARK: - 常量

    /// 下载端点常用的脚本扩展名，带这些扩展名的 URL 末段不是真实文件名。
    private static let endpointExtensions: Set<String> = [
        "php", "php3", "php4", "php5", "phtml", "asp", "aspx", "ashx", "asmx",
        "jsp", "jspx", "do", "action", "cgi", "fcg", "cfm", "cfc", "pl"
    ]

    private static let genericNames: Set<String> = [
        "download", "downloads", "dl", "file", "files", "get", "fetch", "index",
        "default", "redirect", "link", "url", "go", "out", "stream", "play",
        "media", "open", "view", "api", "data", "token", "attachment", "attach"
    ]

    /// 强查询参数：值明确表示文件名（如 `file=`、`response-content-disposition`）。
    private static let strongQueryKeys: Set<String> = [
        "file", "filename", "filename*", "fn", "response-content-disposition", "rscd",
        "attname", "download_name"
    ]

    private static let weakQueryKeys: Set<String> = [
        "name", "download", "out", "target", "title", "save"
    ]

    // MARK: - 对外入口

    /// 选出最终落盘文件名。优先级：显式文件名 > 最终响应 Content-Disposition > 重定向响应 Content-Disposition >
    /// 各 URL/查询提示里的真实名字 > 可信的预解析建议名 > 兜底 "download"。建议名只作兜底，端点名和无扩展名 token 一律忽略。
    public static func pick(explicit: String? = nil,
                            suggested: String? = nil,
                            url: String? = nil,
                            finalURL: String? = nil,
                            contentDisposition: String? = nil,
                            redirectContentDispositions: [String] = [],
                            intermediateURLs: [String] = [],
                            contentLocation: String? = nil) -> String {
        if let explicit = ContentDispositionParser.sanitizeExplicit(explicit) { return explicit }
        if let name = ContentDispositionParser.parseFileName(contentDisposition) { return name }
        for cd in redirectContentDispositions.reversed() {
            if let name = ContentDispositionParser.parseFileName(cd) { return name }
        }
        var knownURLs: [String] = []
        if let url { knownURLs.append(url) }
        if let finalURL { knownURLs.append(finalURL) }
        knownURLs.append(contentsOf: intermediateURLs)
        if let contentLocation { knownURLs.append(contentLocation) }
        let urlName = resolveFromURLs(url: url, finalURL: finalURL,
                                      intermediateURLs: intermediateURLs,
                                      contentLocation: contentLocation)
        if let name = urlName, isTrustedRealName(name, urls: knownURLs) { return name }
        if let suggested = ContentDispositionParser.sanitize(suggested),
           isTrustedRealName(suggested, urls: knownURLs) {
            return suggested
        }
        if let name = urlName { return name }
        return "download"
    }

    /// 建议名是否可信到能当兜底名：必须是带非端点扩展名的真实文件名，排除兜底名、端点名和临时路径末段。
    internal static func isTrustedRealName(_ name: String?, urls: [String] = []) -> Bool {
        guard let name = cleaned(name), let sanitized = ContentDispositionParser.sanitize(name) else { return false }
        if sanitized.caseInsensitiveCompare("download") == .orderedSame { return false }
        if isEndpointLike(sanitized) { return false }
        if !urls.isEmpty, isTemporaryName(sanitized, urls: urls) { return false }
        return !(sanitized as NSString).pathExtension.isEmpty
    }

    public static func urlName(_ url: String?) -> String? {
        resolveFromURLs(url: url, finalURL: nil, intermediateURLs: [], contentLocation: nil)
    }

    public static func guessName(_ url: String?) -> String {
        urlName(url) ?? "download"
    }

    public static func hasQueryNameHint(_ url: String?) -> Bool {
        for item in queryItems(url) {
            let key = item.key.lowercased()
            if strongQueryKeys.contains(key) || weakQueryKeys.contains(key) { return true }
        }
        return false
    }

    public static func isURLPathDerived(_ name: String, urls: [String]) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        for url in urls {
            guard let base = pathName(url) else { continue }
            if trimmed == base { return true }
            if matchesIndexedVariant(trimmed, of: base) { return true }
        }
        return false
    }

    /// 是否为历史遗留的临时名/端点名（恢复/续传时用来纠正被固化的假文件名）；正常的 `a.zip` 不会被误判。
    public static func isTemporaryName(_ name: String?, urls: [String]) -> Bool {
        guard let name = cleaned(name) else { return false }
        for url in urls {
            guard let base = pathName(url) else { continue }
            let baseExt = (base as NSString).pathExtension
            let tempLike = isEndpointLike(base) || baseExt.isEmpty
            guard tempLike else { continue }
            if name == base || matchesIndexedVariant(name, of: base) { return true }
        }
        for url in urls where pathName(url) == nil {
            if name.lowercased() == "download" { return true }
        }
        return false
    }

    public static func isEndpointLike(_ name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        let ext = (trimmed as NSString).pathExtension.lowercased()
        let stem = (trimmed as NSString).deletingPathExtension.lowercased()
        if !ext.isEmpty {
            if endpointExtensions.contains(ext) { return true }
            if genericNames.contains(stem) && ["html", "htm", "xhtml", "shtml"].contains(ext) { return true }
            return false
        }
        return genericNames.contains(trimmed.lowercased())
    }

    // MARK: - 内部：URL 候选

    private static func resolveFromURLs(url: String?, finalURL: String?,
                                        intermediateURLs: [String],
                                        contentLocation: String?) -> String? {
        let origPath = pathName(url)
        let finalPath = pathName(finalURL)
        let intermediatePaths = intermediateURLs.reversed().compactMap { pathName($0) }
        let finalQuery = queryHints(finalURL)
        let origQuery = queryHints(url)

        if let finalPath, isMeaningfulName(finalPath) { return finalPath }

        for p in intermediatePaths where isMeaningfulName(p) { return p }

        if let hint = finalQuery.first(where: { $0.strong && $0.plausible }) { return hint.name }

        if let origPath, isMeaningfulName(origPath) { return origPath }

        if let hint = origQuery.first(where: { $0.strong && $0.plausible }) { return hint.name }

        if let locPath = pathName(contentLocation), isMeaningfulName(locPath) { return locPath }

        // 弱查询参数只在值带真实扩展名时才采用
        if let hint = finalQuery.first(where: { !$0.strong && $0.plausible }) { return hint.name }
        if let hint = origQuery.first(where: { !$0.strong && $0.plausible }) { return hint.name }

        // 非端点路径兜底（无扩展名对象 / opaque token）
        if let finalPath, !isEndpointLike(finalPath) { return finalPath }
        for p in intermediatePaths where !isEndpointLike(p) { return p }
        if let origPath, !isEndpointLike(origPath) { return origPath }

        // 强查询参数就算像端点名，也优先于把脚本端点名落盘
        if let hint = finalQuery.first(where: { $0.strong }) { return hint.name }
        if let hint = origQuery.first(where: { $0.strong }) { return hint.name }

        if let finalPath { return finalPath }
        if let p = intermediatePaths.first { return p }
        if let origPath { return origPath }
        return nil
    }

    private static func pathName(_ rawURL: String?) -> String? {
        guard let rawURL = cleaned(rawURL), let path = rawPath(rawURL) else { return nil }
        guard !path.isEmpty, !path.hasSuffix("/") else { return nil }
        guard let rawSegment = path.split(separator: "/", omittingEmptySubsequences: true).last else { return nil }
        var segment = String(rawSegment)
        if let decoded = segment.removingPercentEncoding { segment = decoded }
        return ContentDispositionParser.sanitize(segment)
    }

    private static func rawPath(_ rawURL: String) -> String? {
        if let comps = URLComponents(string: rawURL) {
            return comps.percentEncodedPath
        }
        guard let uri = URL(string: rawURL) else { return nil }
        var s = uri.absoluteString
        if let schemeRange = s.range(of: "://") {
            s = String(s[schemeRange.upperBound...])
            if let slash = s.firstIndex(of: "/") { s = String(s[slash...]) } else { s = "/" }
        }
        if let cut = s.firstIndex(where: { $0 == "?" || $0 == "#" }) { s = String(s[..<cut]) }
        return s
    }

    private static func isMeaningfulName(_ name: String) -> Bool {
        let ext = (name as NSString).pathExtension
        return !ext.isEmpty && !isEndpointLike(name)
    }

    private static func cleaned(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    // MARK: - 内部：查询参数

    private static func queryItems(_ rawURL: String?) -> [RawQueryItem] {
        guard let rawURL = cleaned(rawURL), let comps = URLComponents(string: rawURL),
              let rawQuery = comps.percentEncodedQuery, !rawQuery.isEmpty else { return [] }
        var out: [RawQueryItem] = []
        for pair in rawQuery.split(separator: "&", omittingEmptySubsequences: true) {
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let rawKey = String(parts[0])
            let rawValue = parts.count > 1 ? String(parts[1]) : ""
            out.append(RawQueryItem(key: decodeQueryComponent(rawKey),
                                    value: decodeQueryComponent(rawValue)))
        }
        return out
    }

    private static func decodeQueryComponent(_ raw: String) -> String {
        // 按表单惯例：'+' 表示空格，%XX 再解码
        let spaced = raw.replacingOccurrences(of: "+", with: " ")
        return spaced.removingPercentEncoding ?? spaced
    }

    private static func queryHints(_ rawURL: String?) -> [QueryHint] {
        var out: [QueryHint] = []
        for item in queryItems(rawURL) {
            let key = item.key.lowercased()
            let isStrong = strongQueryKeys.contains(key)
            let isWeak = weakQueryKeys.contains(key)
            guard isStrong || isWeak else { continue }
            var name: String?
            if key == "response-content-disposition" || key == "rscd" {
                name = parseDispositionHint(item.value)
            }
            if name == nil {
                name = candidateFromQueryValue(item.value)
            }
            guard let candidate = name, !candidate.isEmpty else { continue }
            let plausible = !isEndpointLike(candidate)
            if isStrong {
                out.append(QueryHint(name: candidate, strong: true, plausible: plausible))
            } else if plausible && !(candidate as NSString).pathExtension.isEmpty {
                out.append(QueryHint(name: candidate, strong: false, plausible: true))
            }
        }
        return out
    }

    private static func parseDispositionHint(_ raw: String) -> String? {
        if let n = ContentDispositionParser.parseFileName(raw) { return n }
        if let decoded = raw.removingPercentEncoding, decoded != raw,
           let n = ContentDispositionParser.parseFileName(decoded) { return n }
        return nil
    }

    private static func candidateFromQueryValue(_ raw: String) -> String? {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return nil }
        // 兼容双重编码：只对仍含 %2F/%5C 的值再解一次，否则字面文件名 100%20done.zip 会被改写成 100 done.zip
        if value.contains("%"), let once = value.removingPercentEncoding,
           !once.isEmpty, !once.contains("\u{FFFD}") {
            let lower = value.lowercased()
            if lower.contains("%2f") || lower.contains("%5c") {
                value = once
            }
        }
        // 有些站点把完整 URL 塞进 file= 参数
        if let uri = URL(string: value), let scheme = uri.scheme?.lowercased(),
           scheme == "http" || scheme == "https" {
            if let nested = pathName(value) { return nested }
        }
        if value.lowercased().contains("filename") && value.contains("=") {
            if let parsed = ContentDispositionParser.parseFileName(value) { return parsed }
        }
        let normalized = value.replacingOccurrences(of: "\\", with: "/")
        guard let last = normalized.split(separator: "/", omittingEmptySubsequences: true).last else { return nil }
        return ContentDispositionParser.sanitize(String(last))
    }

    // MARK: - 内部：临时名判定

    private static func matchesIndexedVariant(_ name: String, of base: String) -> Bool {
        let baseExt = (base as NSString).pathExtension.lowercased()
        let nameExt = (name as NSString).pathExtension.lowercased()
        guard nameExt == baseExt else { return false }
        let baseStem = (base as NSString).deletingPathExtension
        var stem = (name as NSString).deletingPathExtension
        guard stem.hasPrefix(baseStem + " (") else { return false }
        while let range = stem.range(of: #" \(\d+\)$"#, options: .regularExpression) {
            stem.removeSubrange(range)
            if stem == baseStem { return true }
        }
        return false
    }
}
