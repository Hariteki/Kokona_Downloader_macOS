import Foundation

/// 日志脱敏：URL / 磁力链接写日志前只保留定位信息。
/// URL 保留 scheme/host/port/path，去掉 userinfo、query、fragment；磁力只留 xt=urn:btih(btmh)；无 scheme 的文本原样返回。
/// 整行用配对括号/引号状态机扫描：IPv6、路径 `(1)`、查询 `filter[]`、未编码空格和 userinfo 空格都算 URL 内部字符，
/// 不会提前截断露出 query；相邻 URL 按逗号/空格切分，只剥离行尾未配对的装饰性标点。
enum LogSanitizer {
    private enum LinkKind { case url, magnet }

    private static let urlSchemes = ["http", "https", "ftp", "ftps", "sftp", "ws", "wss", "file", "chrome-extension"]
    /// 中文/全角标点与 HTML/反引号边界：遇到即结束当前 URL，保留日志可读性。
    private static let hardTerminators: Set<Character> = [
        "，", "。", "；", "：", "！", "？", "、", "（", "）", "【", "】", "《", "》",
        "「", "」", "『", "』", "“", "”", "‘", "’", "<", ">", "`"
    ]

    static func redactURL(_ raw: String) -> String {
        guard !raw.isEmpty else { return raw }
        if raw.lowercased().hasPrefix("magnet:") { return redactMagnet(raw) }
        let cleaned = sanitizeControl(raw)
        guard let sep = cleaned.range(of: "://") else { return raw }
        let scheme = cleaned[..<sep.lowerBound]
        guard !scheme.isEmpty, scheme.allSatisfy({ isSchemeChar($0) }) else { return raw }
        // 手工解析而非 URLComponents：原样保留 path 里的括号/引号/空格，同时确保 query/fragment/userinfo 一定被剥离
        var base = cleaned
        if let hash = base.firstIndex(of: "#") { base = String(base[..<hash]) }
        if let question = base.firstIndex(of: "?") { base = String(base[..<question]) }
        guard let schemeSep = base.range(of: "://") else { return base }
        let afterScheme = base[schemeSep.upperBound...]
        let schemePrefix = String(base[..<schemeSep.lowerBound]) + "://"
        if let slash = afterScheme.firstIndex(of: "/") {
            var authority = afterScheme[..<slash]
            let path = afterScheme[slash...]
            if let at = authority.lastIndex(of: "@") {
                authority = authority[authority.index(after: at)...]
            }
            return sanitizeControl(schemePrefix + String(authority) + String(path))
        }
        var authority = afterScheme[...]
        if let at = authority.lastIndex(of: "@") {
            authority = authority[authority.index(after: at)...]
        }
        return sanitizeControl(schemePrefix + String(authority))
    }

    /// 脱敏磁力链接：只保留 infohash（btih/btmh），不保留 dn/tr/xs 等参数。
    static func redactMagnet(_ raw: String) -> String {
        let s = sanitizeControl(raw)
        guard let colon = s.firstIndex(of: ":"), s[..<colon].lowercased() == "magnet" else { return raw }
        guard let question = s.firstIndex(of: "?") else { return "magnet:" }
        var query = s[s.index(after: question)...]
        if let hash = query.firstIndex(of: "#") { query = query[..<hash] }
        for pair in query.split(separator: "&", omittingEmptySubsequences: true) {
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { continue }
            let name = parts[0].lowercased()
            let isXt = name == "xt" || (name.hasPrefix("xt.") && name.count > 3
                && name.dropFirst(3).allSatisfy({ $0.isASCII && $0.isNumber }))
            guard isXt else { continue }
            let value = percentDecodeOnce(String(parts[1])).trimmingCharacters(in: .whitespacesAndNewlines)
            let lower = value.lowercased()
            if lower.hasPrefix("urn:btih:") {
                let hash = String(value.dropFirst("urn:btih:".count))
                if isValidBtih(hash) { return "magnet:?xt=urn:btih:\(hash)" }
            } else if lower.hasPrefix("urn:btmh:") {
                let hash = String(value.dropFirst("urn:btmh:".count))
                if !hash.isEmpty, hash.count <= 128, hash.allSatisfy({ $0.isASCII && $0.isHexDigit }) {
                    return "magnet:?xt=urn:btmh:\(hash)"
                }
            }
        }
        return "magnet:<redacted>"
    }

    static func redactURLList(_ urls: [String], separator: String = ", ") -> String {
        urls.map { redactURL($0) }.joined(separator: separator)
    }

    static func wrapSink(_ sink: @escaping @Sendable (String) -> Void) -> @Sendable (String) -> Void {
        { line in sink(redactLine(line)) }
    }

    static func wrapPlainSink(_ sink: @escaping (String) -> Void) -> (String) -> Void {
        { line in sink(redactLine(line)) }
    }

    /// 整行脱敏：按换行拆开逐段扫描，避免通过 URL 注入伪造日志行。
    static func redactLine(_ line: String) -> String {
        guard !line.isEmpty else { return line }
        let segments = line.split(omittingEmptySubsequences: false, whereSeparator: { $0.isNewline })
        return segments.map { redactSingleLine(sanitizeControl(String($0))) }.joined(separator: " ")
    }

    private static func redactSingleLine(_ normalized: String) -> String {
        guard !normalized.isEmpty else { return normalized }
        let chars = Array(normalized)
        var out = String()
        out.reserveCapacity(normalized.count)
        var outerStack: [Character] = []
        var i = 0
        while i < chars.count {
            if let kind = linkKind(chars, at: i) {
                let result: (redacted: String, next: Int)
                switch kind {
                case .url:
                    result = scanURL(chars, from: i, outerStack: outerStack)
                case .magnet:
                    result = scanMagnet(chars, from: i, outerStack: outerStack)
                }
                out.append(result.redacted)
                i = result.next
            } else {
                updateOuterStack(&outerStack, with: chars[i])
                out.append(chars[i])
                i += 1
            }
        }
        return out
    }

    // MARK: - URL / 磁力 扫描

    private static func scanURL(_ chars: [Character], from start: Int, outerStack: [Character]) -> (redacted: String, next: Int) {
        var i = start
        while i < chars.count {
            if chars[i] == ":", i + 2 < chars.count, chars[i + 1] == "/", chars[i + 2] == "/" {
                i += 3
                break
            }
            i += 1
        }
        var end = i
        var localStack: [Character] = []
        while i < chars.count {
            let c = chars[i]
            if hardTerminators.contains(c) {
                if shouldContinueLinkAcrossHardTerminator(chars, at: i, linkStart: start) {
                    i += 1; end = i
                    continue
                }
                break
            }
            if isWhitespace(c) {
                if shouldContinueURLAcrossSpace(chars, at: i, urlStart: start, outerStack: outerStack) {
                    i += 1
                    end = i
                    continue
                }
                break
            }
            if isOpener(c) {
                localStack.append(c)
                i += 1; end = i
                continue
            }
            if isCloser(c) {
                if let top = localStack.last, matches(top, c) {
                    localStack.removeLast()
                    i += 1; end = i
                    continue
                }
                if localStack.isEmpty, outerStack.contains(where: { matches($0, c) }),
                   isBoundaryAfterCloser(chars, at: i) {
                    break
                }
                // 未配对的 closer 当 URL 内部字符继续吞，避免后面 query 泄露；行尾再由装饰裁剪剥离
                i += 1; end = i
                continue
            }
            // 引号不截断 URL 内的 query，只在行尾按未配对装饰剥离
            if c == "," {
                if isCommaSeparator(chars, at: i, outerStack: outerStack) { break }
                i += 1; end = i
                continue
            }
            i += 1
            end = i
        }
        let rawToken = String(chars[start..<end])
        let (core, trailing) = splitTrailingDecoration(rawToken)
        return (redactURL(core) + trailing, end)
    }

    private static func scanMagnet(_ chars: [Character], from start: Int, outerStack: [Character]) -> (redacted: String, next: Int) {
        var i = start
        while i < chars.count && chars[i] != ":" { i += 1 }
        if i < chars.count { i += 1 }
        var end = i
        var localStack: [Character] = []
        while i < chars.count {
            let c = chars[i]
            if hardTerminators.contains(c) {
                if shouldContinueLinkAcrossHardTerminator(chars, at: i, linkStart: start) {
                    i += 1; end = i
                    continue
                }
                break
            }
            if isWhitespace(c) {
                if shouldContinueMagnetAcrossSpace(chars, at: i, outerStack: outerStack) {
                    i += 1
                    end = i
                    continue
                }
                break
            }
            if isOpener(c) {
                localStack.append(c)
                i += 1; end = i
                continue
            }
            if isCloser(c) {
                if let top = localStack.last, matches(top, c) {
                    localStack.removeLast()
                    i += 1; end = i
                    continue
                }
                if localStack.isEmpty, outerStack.contains(where: { matches($0, c) }),
                   isBoundaryAfterCloser(chars, at: i) {
                    break
                }
                i += 1; end = i
                continue
            }
            if c == "," {
                if isCommaSeparator(chars, at: i, outerStack: outerStack) { break }
                i += 1; end = i
                continue
            }
            i += 1
            end = i
        }
        let rawToken = String(chars[start..<end])
        let (core, trailing) = splitTrailingDecoration(rawToken)
        return (redactMagnet(core) + trailing, end)
    }

    /// URL 中间有空格时是否仍算同一个 URL：相邻链接、中文标点/文案、外层括号引号都算结束；
    /// 已进入 query 后的 ASCII token 续段，或后文带 `? & = @ # ://` 等信号时，视为 URL 内部字符继续吞。
    private static func shouldContinueURLAcrossSpace(_ chars: [Character], at spaceIndex: Int, urlStart: Int, outerStack: [Character]) -> Bool {
        var j = spaceIndex
        while j < chars.count && isWhitespace(chars[j]) { j += 1 }
        guard j < chars.count else { return false }
        let first = chars[j]
        if hardTerminators.contains(first) || isCloser(first) || isOpener(first) { return false }
        if first == "'" || first == "\"" || first == "," { return false }
        if linkKind(chars, at: j) != nil { return false }
        if isCJK(first) { return false }

        // 已进入 query 后的 token 续段（含大写或全数字，如 PART2/HEX）算 query 值的一部分，避免泄露；普通小写英文词不吞
        var tokenHasQuery = false
        var k = urlStart
        while k < spaceIndex {
            if chars[k] == "?" { tokenHasQuery = true; break }
            k += 1
        }
        if tokenHasQuery, isASCIIURLWordChar(first) {
            var wordEnd = j
            while wordEnd < chars.count, !isWhitespace(chars[wordEnd]), !hardTerminators.contains(chars[wordEnd]),
                  !isCloser(chars[wordEnd]), !isOpener(chars[wordEnd]), chars[wordEnd] != "'", chars[wordEnd] != "\"" {
                wordEnd += 1
            }
            let candidate = chars[j..<wordEnd]
            let hasUpper = candidate.contains { c in
                guard let a = c.asciiValue else { return false }
                return a >= 65 && a <= 90
            }
            let allDigits = !candidate.isEmpty && candidate.allSatisfy { c in
                guard let a = c.asciiValue else { return false }
                return a >= 48 && a <= 57
            }
            if hasUpper || allDigits { return true }
        }

        var p = spaceIndex - 1
        while p >= 0 && isWhitespace(chars[p]) { p -= 1 }
        if p >= 0, "=&?@:#/,+".contains(chars[p]) { return true }

        var wordEnd = j
        while wordEnd < chars.count, !isWhitespace(chars[wordEnd]), !hardTerminators.contains(chars[wordEnd]),
              !isCloser(chars[wordEnd]), !isOpener(chars[wordEnd]), chars[wordEnd] != "'", chars[wordEnd] != "\"" {
            wordEnd += 1
        }
        var word = String(chars[j..<wordEnd])
        while let last = word.last, ",.;:!?)]}".contains(last) { word.removeLast() }
        if !word.isEmpty, word.allSatisfy({ $0.isASCII }) {
            if word.contains(".") || word.contains("/") || word.contains(":") || word.contains("%")
                || word.contains("~") || word.contains("+") || word.contains("?") || word.contains("&")
                || word.contains("=") || word.contains("@") {
                return true
            }
        }

        var run = ""
        var idx = j
        var steps = 0
        while idx < chars.count && steps < 300 {
            let ch = chars[idx]
            if hardTerminators.contains(ch) || isCloser(ch) || ch == "'" || ch == "\"" { break }
            if isWhitespace(ch) {
                run.append(" ")
            } else if linkKind(chars, at: idx) != nil {
                break
            } else if isCJK(ch) {
                break
            } else {
                run.append(ch)
            }
            idx += 1; steps += 1
        }
        if run.contains("?") || run.contains("&") || run.contains("=") || run.contains("@")
            || run.contains("#") || run.contains("://") {
            return true
        }
        return false
    }

    /// 磁力中间有空格（畸形链接）：后续含参数/URL 信号或纯 ASCII 安全词（如 `dn=Secret Name`）就继续吞，
    /// 中文标点、中文文案或相邻链接则终止。
    private static func shouldContinueMagnetAcrossSpace(_ chars: [Character], at spaceIndex: Int, outerStack: [Character]) -> Bool {
        var j = spaceIndex
        while j < chars.count && isWhitespace(chars[j]) { j += 1 }
        guard j < chars.count else { return false }
        let first = chars[j]
        if hardTerminators.contains(first) || isCloser(first) || isOpener(first) { return false }
        if first == "'" || first == "\"" || first == "," { return false }
        if linkKind(chars, at: j) != nil { return false }

        var p = spaceIndex - 1
        while p >= 0 && isWhitespace(chars[p]) { p -= 1 }
        if p >= 0, "=&?,:@/".contains(chars[p]) { return true }

        var wordEnd = j
        while wordEnd < chars.count, !isWhitespace(chars[wordEnd]), !hardTerminators.contains(chars[wordEnd]),
              !isCloser(chars[wordEnd]), !isOpener(chars[wordEnd]), chars[wordEnd] != "'", chars[wordEnd] != "\"" {
            wordEnd += 1
        }
        let word = String(chars[j..<wordEnd])
        if !word.isEmpty, word.allSatisfy({ $0.isASCII }) {
            if word.contains("&") || word.contains("=") || word.contains("://") || word.contains("%")
                || word.contains("?") || word.contains("#") || word.contains("@") {
                return true
            }
            // 纯 ASCII 词（如 dn 值里的 "Name"）：全是 URL/magnet 安全字符才继续吞
            let safe = "._~-+%"
            if word.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || safe.contains($0)) }) {
                return true
            }
        }
        var idx = j
        var steps = 0
        while idx < chars.count && steps < 300 {
            let ch = chars[idx]
            if hardTerminators.contains(ch) || isCloser(ch) || ch == "'" || ch == "\"" { break }
            if linkKind(chars, at: idx) != nil { break }
            if ch == "&" || ch == "=" { return true }
            idx += 1; steps += 1
        }
        return false
    }

    /// 链接里的中文/全角标点默认结束链接以保留可读性（如 `（重试）`）；但标点后紧跟带 URL 信号的 ASCII 词
    /// （如 `，token=abc`），或已进入 query/fragment 且后文是 ASCII 续段时，视为畸形链接继续吞，避免参数/凭据泄露。
    private static func shouldContinueLinkAcrossHardTerminator(_ chars: [Character], at idx: Int, linkStart: Int) -> Bool {
        let next = idx + 1
        guard next < chars.count else { return false }
        let first = chars[next]
        if isWhitespace(first) || hardTerminators.contains(first) || isCloser(first) || isOpener(first) { return false }
        if first == "'" || first == "\"" || first == "," { return false }
        if linkKind(chars, at: next) != nil { return false }
        if isCJK(first) { return false }
        var wordEnd = next
        while wordEnd < chars.count, !isWhitespace(chars[wordEnd]), !hardTerminators.contains(chars[wordEnd]),
              !isCloser(chars[wordEnd]), !isOpener(chars[wordEnd]), chars[wordEnd] != "'", chars[wordEnd] != "\"" {
            wordEnd += 1
        }
        let word = chars[next..<wordEnd]
        guard !word.isEmpty, word.allSatisfy({ $0.isASCII }) else { return false }
        if word.contains(where: { "=&%@?#:".contains($0) }) { return true }
        var hasQuery = false
        var k = linkStart
        while k < idx {
            if chars[k] == "?" || chars[k] == "#" { hasQuery = true; break }
            k += 1
        }
        guard hasQuery else { return false }
        return word.allSatisfy { c in
            guard let a = c.asciiValue else { return false }
            return (a >= 48 && a <= 57) || (a >= 65 && a <= 90) || (a >= 97 && a <= 122)
                || a == 37 || a == 95 || a == 126 || a == 45 || a == 43 || a == 46
        }
    }

    /// 外层 closer 后是空白/行尾/标点/另一个 closer 才算 URL 结束；紧跟 `?`/`&` 等则更像 URL 内部字符。
    private static func isBoundaryAfterCloser(_ chars: [Character], at idx: Int) -> Bool {
        let next = idx + 1
        guard next < chars.count else { return true }
        let c = chars[next]
        if isWhitespace(c) || hardTerminators.contains(c) || isCloser(c) { return true }
        if c == "'" || c == "\"" || c == "," || c == ";" || c == "." { return true }
        return false
    }

    private static func isCommaSeparator(_ chars: [Character], at idx: Int, outerStack: [Character]) -> Bool {
        var j = idx + 1
        while j < chars.count && isWhitespace(chars[j]) { j += 1 }
        guard j < chars.count else { return true }
        if linkKind(chars, at: j) != nil { return true }
        let c = chars[j]
        if hardTerminators.contains(c) || isCloser(c) || c == "'" || c == "\"" { return true }
        if isCJK(c) { return true }
        if j > idx + 1 { return true } // 逗号 + 空格通常为日志分隔
        return false
    }

    // MARK: - 内部辅助

    private static func linkKind(_ chars: [Character], at i: Int) -> LinkKind? {
        if matchesASCII(chars, at: i, "magnet:") { return .magnet }
        for scheme in urlSchemes {
            if matchesASCII(chars, at: i, scheme + "://") { return .url }
        }
        return nil
    }

    private static func matchesASCII(_ chars: [Character], at i: Int, _ needle: String) -> Bool {
        let needleChars = needle.lowercased().map { $0 }
        guard i + needleChars.count <= chars.count else { return false }
        for (offset, nc) in needleChars.enumerated() {
            guard let c = asciiLower(chars[i + offset]), c == nc else { return false }
        }
        return true
    }

    private static func asciiLower(_ c: Character) -> Character? {
        guard let ascii = c.asciiValue else { return nil }
        if ascii >= 65 && ascii <= 90 {
            return Character(UnicodeScalar(ascii + 32))
        }
        return c
    }

    private static func isSchemeChar(_ c: Character) -> Bool {
        c.isASCII && (c.isLetter || c.isNumber || c == "+" || c == "-" || c == ".")
    }

    private static func isValidBtih(_ hash: String) -> Bool {
        if hash.count == 40 { return hash.allSatisfy { $0.isASCII && $0.isHexDigit } }
        if hash.count == 32 {
            return hash.allSatisfy { c in
                guard let a = c.asciiValue else { return false }
                return (a >= 65 && a <= 90) || (a >= 97 && a <= 122) || (a >= 50 && a <= 55)
            }
        }
        return false
    }

    private static func isWhitespace(_ c: Character) -> Bool { c.isWhitespace }

    private static func isCJK(_ c: Character) -> Bool {
        guard let scalar = c.unicodeScalars.first else { return false }
        return scalar.value >= 0x2E80
    }

    private static func isASCIIURLWordChar(_ c: Character) -> Bool {
        guard let ascii = c.asciiValue else { return false }
        return (ascii >= 48 && ascii <= 57) || (ascii >= 65 && ascii <= 90) || (ascii >= 97 && ascii <= 122)
            || ascii == 37 || ascii == 95 || ascii == 126 || ascii == 45 || ascii == 43 || ascii == 46
    }

    private static func isOpener(_ c: Character) -> Bool { c == "(" || c == "[" || c == "{" }
    private static func isCloser(_ c: Character) -> Bool { c == ")" || c == "]" || c == "}" }

    private static func matches(_ opener: Character, _ closer: Character) -> Bool {
        (opener == "(" && closer == ")")
            || (opener == "[" && closer == "]")
            || (opener == "{" && closer == "}")
    }

    /// 维护普通文本的外层配对栈：URL 内的 closer/quote 只有匹配到 URL 开始前已有的外层配对才结束 URL。
    private static func updateOuterStack(_ stack: inout [Character], with c: Character) {
        if isOpener(c) {
            stack.append(c)
        } else if isCloser(c) {
            if let idx = stack.lastIndex(where: { matches($0, c) }) {
                stack.removeSubrange(idx...)
            }
        } else if c == "'" || c == "\"" {
            if let idx = stack.lastIndex(of: c) {
                stack.removeSubrange(idx...)
            } else {
                stack.append(c)
            }
        }
    }

    /// 剥离行尾的装饰性标点（句读和未配对的 `)` `]` `}` `"` `'`），返回 (核心 URL, 装饰尾串)，尾串原样回写到日志。
    private static func splitTrailingDecoration(_ token: String) -> (String, String) {
        var core = token
        var trailing = ""
        while let last = core.last {
            var trim = false
            if last == "," || last == "." || last == ";" || last == ":" || last == "!" || last == "?" {
                trim = true
            } else if last == ")" || last == "]" || last == "}" {
                let opener: Character = last == ")" ? "(" : (last == "]" ? "[" : "{")
                let openCount = core.reduce(0) { $0 + ($1 == opener ? 1 : 0) }
                let closeCount = core.reduce(0) { $0 + ($1 == last ? 1 : 0) }
                if closeCount > openCount { trim = true }
            } else if last == "\"" || last == "'" {
                let count = core.reduce(0) { $0 + ($1 == last ? 1 : 0) }
                if count % 2 == 1 { trim = true }
            }
            guard trim else { break }
            core.removeLast()
            trailing.insert(last, at: trailing.startIndex)
        }
        return (core, trailing)
    }

    /// 去掉控制字符，换行/制表折叠为空格，避免通过 URL 注入伪造日志行。
    private static func sanitizeControl(_ s: String) -> String {
        guard s.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else { return s }
        var out = String.UnicodeScalarView()
        for scalar in s.unicodeScalars {
            if scalar == "\r" || scalar == "\n" || scalar == "\t" {
                out.append(" ")
            } else if scalar.value < 0x20 || scalar.value == 0x7F {
                continue
            } else {
                out.append(scalar)
            }
        }
        return String(out)
    }

    private static func percentDecodeOnce(_ s: String) -> String {
        let bytes = Array(s.utf8)
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count)
        var i = 0
        while i < bytes.count {
            if bytes[i] == UInt8(ascii: "%"), i + 2 < bytes.count,
               let hi = hexNibble(bytes[i + 1]), let lo = hexNibble(bytes[i + 2]) {
                out.append((hi << 4) | lo)
                i += 3
            } else {
                out.append(bytes[i])
                i += 1
            }
        }
        return String(decoding: out, as: UTF8.self)
    }

    private static func hexNibble(_ b: UInt8) -> UInt8? {
        switch b {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): return b - UInt8(ascii: "0")
        case UInt8(ascii: "a")...UInt8(ascii: "f"): return b - UInt8(ascii: "a") + 10
        case UInt8(ascii: "A")...UInt8(ascii: "F"): return b - UInt8(ascii: "A") + 10
        default: return nil
        }
    }
}
