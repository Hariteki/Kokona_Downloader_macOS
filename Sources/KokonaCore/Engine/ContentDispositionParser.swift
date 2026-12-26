import Foundation

/// Content-Disposition 文件名解析（RFC 6266）。比 aria2 宽容：优先用 filename*，ext-value 有非法字符也尽量收下；
/// 解析不出返回 nil，由调用方退回 URL 末段。
public enum ContentDispositionParser {
    private static let forbidden: [Character] = ["<", ">", ":", "\"", "|", "?", "*"]

    public static let maxNameLength = 200
    public static let maxFileNameBytes = 200

    /// 从 Content-Disposition 头取文件名，取不到或不安全返回 nil。
    /// 优先级：`filename*<n>*` 续行 > `filename*` > 普通续行 > `filename`，某种形式失败就回退到下一种。
    public static func parseFileName(_ header: String?) -> String? {
        guard let header, !header.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }

        var stars: [String] = []
        var plains: [String] = []
        var sections: [Int: (value: String, extended: Bool)] = [:]
        for (key, value) in splitParameters(header) {
            let lower = key.lowercased()
            if lower == "filename*" { stars.append(value) }
            else if lower == "filename" { plains.append(value) }
            else if let parsed = parseContinuationKey(lower), sections[parsed.index] == nil {
                // 同一序号重复出现只保留第一段，保证结果确定
                sections[parsed.index] = (value, parsed.extended)
            }
        }
        // ext 续行优先于 filename*；纯 plain 续行排在 filename* 之后
        let hasExtendedSection = sections.values.contains(where: { $0.extended })
        if hasExtendedSection, let decoded = decodeContinuation(sections), let name = sanitize(decoded) { return name }
        for star in stars {
            if let decoded = decodeExtValue(star), let name = sanitize(decoded) { return name }
        }
        if !hasExtendedSection, let decoded = decodeContinuation(sections), let name = sanitize(decoded) { return name }
        for plain in plains {
            if let decoded = decodePlainValue(plain), let name = sanitize(decoded) { return name }
        }
        return nil
    }

    /// 识别续行参数名 `filename*<n>*` / `filename*<n>` / `filename<n>`；尾随 * 表示 ext 段，序号必须是非负整数。
    private static func parseContinuationKey(_ lowerKey: String) -> (index: Int, extended: Bool)? {
        let rest: Substring
        if lowerKey.hasPrefix("filename*") {
            rest = lowerKey.dropFirst("filename*".count)
        } else if lowerKey.hasPrefix("filename") {
            rest = lowerKey.dropFirst("filename".count)
        } else {
            return nil
        }
        var digits = rest
        var extended = false
        if digits.hasSuffix("*") {
            extended = true
            digits = digits.dropLast()
        }
        guard !digits.isEmpty, digits.allSatisfy({ $0.isASCII && $0 >= "0" && $0 <= "9" }),
              let index = Int(digits) else { return nil }
        return (index, extended)
    }

    /// 拼接续行段：序号必须从 0 开始连续，否则视为损坏返回 nil，不拿半截段拼名字。
    /// 有 ext 段时，先把所有 ext 段的编码串拼起来再整体百分号解码（还原跨段截断的多字节字符），charset 只取第 0 段；
    /// 夹杂的 plain 段按字面追加。纯 plain 段则逐段去引号拼接后统一修复乱码。
    private static func decodeContinuation(_ sections: [Int: (value: String, extended: Bool)]) -> String? {
        guard !sections.isEmpty, let maxIndex = sections.keys.max(), maxIndex == sections.count - 1 else { return nil }
        guard sections.values.contains(where: { $0.extended }) else {
            var joined = ""
            for i in 0...maxIndex {
                guard let section = sections[i] else { return nil }
                joined += stripWrappingQuotes(section.value)
            }
            return joined.isEmpty ? nil : repairMojibake(joined)
        }
        guard let firstSection = sections[0] else { return nil }
        var firstValue = stripWrappingQuotes(firstSection.value)
        var encoding = Charset.utf8
        if firstSection.extended {
            let parsed = splitExtPrefix(firstValue)
            firstValue = parsed.body.trimmingCharacters(in: .whitespaces)
            encoding = parsed.encoding
        }
        var out = ""
        var pending = ""
        for i in 0...maxIndex {
            guard let section = sections[i] else { return nil }
            let value = i == 0 ? firstValue : stripWrappingQuotes(section.value)
            if section.extended {
                pending += value
            } else {
                if !pending.isEmpty {
                    guard let decoded = percentDecode(pending, encoding: encoding) else { return nil }
                    out += decoded
                    pending = ""
                }
                out += repairMojibake(value)
            }
        }
        if !pending.isEmpty {
            guard let decoded = percentDecode(pending, encoding: encoding) else { return nil }
            out += decoded
        }
        guard !out.isEmpty, !out.contains("\u{FFFD}") else { return nil }
        return out
    }

    /// 拆出 (参数名, 原始值)；按分号切分时跳过引号内部（合法文件名里常有分号）。
    private static func splitParameters(_ header: String) -> [(String, String)] {
        var pieces: [String] = []
        var start = 0
        var inQuotes = false
        var escaped = false
        let chars = Array(header)
        for i in 0...chars.count {
            let c: Character = i < chars.count ? chars[i] : ";"
            if escaped { escaped = false; continue }
            if c == "\\" && inQuotes { escaped = true; continue }
            if c == "\"" { inQuotes.toggle() }
            else if c == ";" && !inQuotes {
                pieces.append(String(chars[start..<i]))
                start = i + 1
            }
        }
        var out: [(String, String)] = []
        for piece in pieces {
            guard let eq = piece.firstIndex(of: "="), eq != piece.startIndex else { continue }
            let key = piece[..<eq].trimmingCharacters(in: .whitespaces)
            let value = piece[piece.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            if key.isEmpty { continue }
            out.append((key, value))
        }
        return out
    }

    /// ext-value = charset'lang' 编码串；缺 charset 或不认识时一律按 UTF-8 尽力解码。
    private static func decodeExtValue(_ extValue: String) -> String? {
        let raw = stripWrappingQuotes(extValue)
        let parsed = splitExtPrefix(raw)
        return percentDecode(parsed.body.trimmingCharacters(in: .whitespaces), encoding: parsed.encoding)
    }

    /// 去掉两侧空白和外层引号（个别服务器给 filename*/各段也套引号）。
    private static func stripWrappingQuotes(_ value: String) -> String {
        var raw = value.trimmingCharacters(in: .whitespaces)
        if raw.count >= 2, raw.first == "\"", raw.last == "\"" {
            raw = String(raw.dropFirst().dropLast())
        }
        return raw
    }

    private static func splitExtPrefix(_ raw: String) -> (body: String, encoding: Charset) {
        var body = raw
        var encoding = Charset.utf8
        if let first = raw.firstIndex(of: "'") {
            let searchStart = raw.index(after: first)
            if let second = raw[searchStart...].firstIndex(of: "'") {
                let charset = raw[..<first].trimmingCharacters(in: .whitespaces)
                body = String(raw[raw.index(after: second)...])
                encoding = resolveCharset(charset)
            }
        }
        return (body, encoding)
    }

    /// 普通 filename 是原样字节串，不做百分号解码；按 Latin-1 读入的 UTF-8 字节在这里还原。
    private static func decodePlainValue(_ plainValue: String) -> String? {
        let s = stripWrappingQuotes(plainValue)
        if s.isEmpty { return nil }
        return repairMojibake(s)
    }

    internal enum Charset {
        case utf8, latin1, iso2022jp, shiftJIS, gb18030, eucJP, eucKR
    }

    private static func resolveCharset(_ charset: String) -> Charset {
        let key = charset.trimmingCharacters(in: .whitespaces).lowercased()
        switch key {
        case "utf-8", "utf8", "us-ascii", "ascii", "":
            return .utf8
        case "iso-8859-1", "latin1", "latin-1":
            return .latin1
        case "iso-2022-jp":
            return .iso2022jp
        case "shift_jis", "shift-jis", "sjis":
            return .shiftJIS
        case "gb18030", "gbk", "gb2312":
            return .gb18030
        case "euc-jp":
            return .eucJP
        case "euc-kr":
            return .eucKR
        default:
            return .utf8
        }
    }

    /// 把按 Latin-1 读入的 UTF-8 字节还原成真字符；已经是正常文本就原样返回。
    internal static func repairMojibake(_ s: String) -> String {
        if s.allSatisfy({ $0.isASCII }) { return s }
        let looksLatin1 = s.contains { c in
            let v = c.unicodeScalars.first!.value
            return v >= 0x80 && v <= 0xFF
        }
        if !looksLatin1 { return s }
        var bytes: [UInt8] = []
        for c in s {
            let v = c.unicodeScalars.first!.value
            if v <= 0xFF { bytes.append(UInt8(v)) } else { return s }
        }
        let repaired = String(decoding: bytes, as: UTF8.self)
        return repaired.contains("\u{FFFD}") ? s : repaired
    }

    /// 百分号解码（按字符集处理多字节），非法转义按字面保留。字面 ASCII 与 %XX 合并解码，
    /// 字面非 ASCII 字符按原 Unicode 保留，避免混排（如 `中文%20文件.txt`）时被截断。非法字节序列返回 nil。
    internal static func percentDecode(_ s: String, encoding: Charset = .utf8) -> String? {
        guard !s.contains("\u{FFFD}") else { return nil }
        guard s.contains("%") else { return s }
        var out = ""
        var bytes: [UInt8] = []
        let scalars = Array(s.unicodeScalars)
        var i = 0
        while i < scalars.count {
            let scalar = scalars[i]
            if scalar.value == 0x25, i + 2 < scalars.count,
               let hi = hexValue(scalars[i + 1]), let lo = hexValue(scalars[i + 2]) {
                bytes.append(UInt8(hi << 4 | lo))
                i += 3
            } else if scalar.value <= 0x7F {
                bytes.append(UInt8(scalar.value))
                i += 1
            } else {
                guard let decoded = decodeByteRun(bytes, encoding: encoding) else { return nil }
                out += decoded
                bytes.removeAll(keepingCapacity: true)
                out.unicodeScalars.append(scalar)
                i += 1
            }
        }
        guard let tail = decodeByteRun(bytes, encoding: encoding) else { return nil }
        out += tail
        guard !out.contains("\u{FFFD}") else { return nil }
        return out
    }

    private static func decodeByteRun(_ bytes: [UInt8], encoding: Charset) -> String? {
        if bytes.isEmpty { return "" }
        let decoded: String?
        switch encoding {
        case .utf8:
            decoded = String(bytes: bytes, encoding: .utf8)
        case .latin1:
            decoded = String(bytes.map { Character(UnicodeScalar($0)) })
        case .iso2022jp:
            decoded = decodeWithCF(bytes, CFStringEncodings.ISO_2022_JP.rawValue)
        case .shiftJIS:
            decoded = decodeWithCF(bytes, CFStringEncodings.shiftJIS.rawValue)
        case .gb18030:
            decoded = decodeWithCF(bytes, CFStringEncodings.GB_18030_2000.rawValue)
        case .eucJP:
            decoded = decodeWithCF(bytes, CFStringEncodings.EUC_JP.rawValue)
        case .eucKR:
            decoded = decodeWithCF(bytes, CFStringEncodings.EUC_KR.rawValue)
        }
        guard let result = decoded, !result.contains("\u{FFFD}") else { return nil }
        return result
    }

    private static func decodeWithCF(_ bytes: [UInt8], _ cfEncoding: Int) -> String? {
        let nsEnc = CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(cfEncoding))
        let enc = String.Encoding(rawValue: nsEnc)
        return String(data: Data(bytes), encoding: enc)
    }

    private static func hexValue(_ scalar: Unicode.Scalar) -> Int? {
        switch scalar.value {
        case 0x30...0x39: return Int(scalar.value) - 0x30
        case 0x61...0x66: return Int(scalar.value) - 0x61 + 10
        case 0x41...0x46: return Int(scalar.value) - 0x41 + 10
        default: return nil
        }
    }

    /// 去掉格式控制/双向控制/零宽字符，避免文件名视觉伪装和去重失效。
    internal static func stripFormatCharacters(_ s: String) -> String {
        var out = String.UnicodeScalarView()
        for scalar in s.unicodeScalars where scalar.properties.generalCategory != .format {
            out.append(scalar)
        }
        return String(out)
    }

    /// 按 UTF-8 字节截断并尽量保留扩展名，避免超过 APFS 255 字节上限。
    internal static func truncateToByteLimit(_ s: String, limit: Int = maxFileNameBytes) -> String {
        guard s.utf8.count > limit else { return s }
        let ns = s as NSString
        let extName = ns.pathExtension
        var ext = ""
        if !extName.isEmpty {
            let candidate = "." + extName
            if candidate.utf8.count <= 32 && candidate.utf8.count < limit {
                ext = candidate
            }
        }
        let stemSource = ext.isEmpty ? s : ns.deletingPathExtension
        let budget = max(0, limit - ext.utf8.count)
        var stem = ""
        var used = 0
        for ch in stemSource {
            let n = String(ch).utf8.count
            if used + n > budget { break }
            stem.append(ch)
            used += n
        }
        stem = stem.trimmingCharacters(in: .whitespacesAndNewlines)
        while stem.hasSuffix(".") || stem.hasSuffix(" ") { stem = String(stem.dropLast()) }
        if stem.isEmpty {
            // 极端情况下保留一个安全的兜底名，仍然带扩展名
            stem = "download"
            if (stem + ext).utf8.count > limit {
                return String(stem.prefix(limit))
            }
        }
        return stem + ext
    }

    /// 只取 basename，拒绝空名/点号/控制字符/Windows 非法字符和保留名，过长按字节截断。
    internal static func sanitize(_ name: String?) -> String? {
        guard let name, !name.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        var s = name.replacingOccurrences(of: "\\", with: "/")
        if let slash = s.lastIndex(of: "/") { s = String(s[s.index(after: slash)...]) }
        // 控制字符先判（含 NUL）：必须在 Trim 之前，否则 "%00bad.pdf" 会被 Trim 洗成无害的 "bad.pdf"
        if s.contains(where: { c in c.unicodeScalars.first!.value < 32 || c.unicodeScalars.first!.value == 127 }) { return nil }
        s = stripFormatCharacters(s).trimmingCharacters(in: .whitespacesAndNewlines)
        if s.isEmpty || s == "." || s == ".." { return nil }
        if s.contains(where: { forbidden.contains($0) }) { return nil }
        // Windows 保留名（CON/PRN/AUX/NUL/COM1…）会让 CreateFile 直接失败
        let stem = (s as NSString).deletingPathExtension
        if stem.count >= 3 && stem.count <= 4 {
            let prefix = String(stem.prefix(3))
            let suffix = String(stem.dropFirst(3))
            if (prefix == "COM" || prefix == "LPT"), Int(suffix) != nil { return nil }
        }
        let upper = stem.uppercased()
        if upper == "CON" || upper == "PRN" || upper == "AUX" || upper == "NUL" { return nil }
        s = truncateToByteLimit(s)
        return s.isEmpty ? nil : s
    }

    /// 显式文件名（用户输入/API/任务恢复）统一净化：非法字符换成下划线，删掉格式控制字符，限制字节长度。
    public static func sanitizeExplicit(_ name: String?) -> String? {
        guard let raw = name else { return nil }
        var s = stripFormatCharacters(raw)
        let separators: Set<Character> = ["/", "\\"]
        var out = ""
        out.reserveCapacity(s.count)
        for ch in s {
            let scalars = ch.unicodeScalars
            let hasControl = scalars.contains { $0.value < 32 || $0.value == 127 }
            if separators.contains(ch) || forbidden.contains(ch) || hasControl {
                out.append("_")
            } else {
                out.append(ch)
            }
        }
        s = out.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasSuffix(".") || s.hasSuffix(" ") { s = String(s.dropLast()) }
        if s.isEmpty || s == "." || s == ".." { return nil }
        s = truncateToByteLimit(s)
        return s.isEmpty ? nil : s
    }
}
