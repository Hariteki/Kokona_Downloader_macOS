import Foundation

/// URL 账号密码（userinfo）处理：从地址里移除 `user:password@`，其余部分原样保留。
/// 只处理 `scheme://authority...` 形式；路径、查询、片段里的 `@` 以及磁力链接不受影响。
public enum URLUserInfo {
    /// 去掉 authority 里的 userinfo，保留其余内容（编码、大小写、查询参数等都不动）；首尾空白顺手去掉。
    public static func strippingCredentials(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parts = splitAuthority(trimmed), let at = parts.authority.lastIndex(of: "@") else {
            return trimmed.isEmpty ? raw : trimmed
        }
        let hostPart = parts.authority[parts.authority.index(after: at)...]
        return parts.prefix + String(hostPart) + String(parts.rest)
    }

    public static func hasCredentials(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parts = splitAuthority(trimmed) else { return false }
        return parts.authority.contains("@")
    }

    /// 比较两个地址时忽略账号密码（续传匹配状态文件里的地址、任务去重用）。
    public static func sameIgnoringCredentials(_ a: String, _ b: String) -> Bool {
        strippingCredentials(a) == strippingCredentials(b)
    }

    private static func splitAuthority(_ raw: String) -> (prefix: String, authority: Substring, rest: Substring)? {
        guard !raw.isEmpty, let sep = raw.range(of: "://") else { return nil }
        let scheme = raw[..<sep.lowerBound]
        guard !scheme.isEmpty, scheme.allSatisfy(isSchemeChar) else { return nil }
        let afterScheme = raw[sep.upperBound...]
        let authorityEnd = afterScheme.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) ?? afterScheme.endIndex
        return (String(raw[..<sep.upperBound]), afterScheme[..<authorityEnd], afterScheme[authorityEnd...])
    }

    private static func isSchemeChar(_ c: Character) -> Bool {
        c.isASCII && (c.isLetter || c.isNumber || c == "+" || c == "-" || c == ".")
    }
}
