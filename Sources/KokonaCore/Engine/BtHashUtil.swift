import Foundation
import CommonCrypto

/// BT infohash 提取，用于添加任务前的重复预检：info 字典的 SHA1，支持 40 位 hex / 32 位 base32。
public enum BtHashUtil {
    /// 从磁力链接的 xt / xt.N 参数提取 infohash（小写 hex），解析不了返回 nil。
    public static func fromMagnet(_ magnet: String?) -> String? {
        guard let magnet, !magnet.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        guard let question = magnet.firstIndex(of: "?") else { return nil }
        let queryStart = magnet.index(after: question)
        let queryEnd = magnet[queryStart...].firstIndex(of: "#") ?? magnet.endIndex
        var cursor = queryStart
        while cursor < queryEnd {
            let nextAmp = magnet[cursor..<queryEnd].firstIndex(of: "&") ?? queryEnd
            let pair = magnet[cursor..<nextAmp]
            if nextAmp < queryEnd {
                cursor = magnet.index(after: nextAmp)
            } else {
                cursor = queryEnd
            }
            guard let eq = pair.firstIndex(of: "=") else { continue }
            let name = pair[pair.startIndex..<eq].lowercased()
            guard name == "xt" || (name.hasPrefix("xt.") && name.count > 3
                && name.dropFirst(3).allSatisfy({ $0.isASCII && $0.isNumber })) else { continue }
            let rawValue = String(pair[pair.index(after: eq)...])
            let value = percentDecodeOnce(rawValue)
            guard value.lowercased().hasPrefix("urn:btih:") else { continue }
            let hash = String(value.dropFirst("urn:btih:".count))
            if hash.count == 40 && isHex(hash) { return hash.lowercased() }
            if hash.count == 32, let hex = base32ToHex(hash) { return hex }
        }
        return nil
    }

    /// 从 .torrent 原始字节算出 infohash（小写 hex），失败返回 nil。
    public static func fromTorrent(_ data: Data?) -> String? {
        guard let data, data.count >= 12, data[0] == UInt8(ascii: "d") else { return nil }
        var pos = 1
        while pos < data.count && data[pos] != UInt8(ascii: "e") {
            var ks = 0, kl = 0
            guard readString(data, &pos, &ks, &kl) else { return nil }
            let valueStart = pos
            guard skipValue(data, &pos) else { return nil }
            if kl == 4 && data[ks] == UInt8(ascii: "i") && data[ks + 1] == UInt8(ascii: "n")
                && data[ks + 2] == UInt8(ascii: "f") && data[ks + 3] == UInt8(ascii: "o") {
                let len = pos - valueStart
                if len <= 0 { return nil }
                let info = data.subdata(in: valueStart..<pos)
                return sha1Hex(info)
            }
        }
        return nil
    }

    private static func sha1Hex(_ data: Data) -> String {
        var out = [UInt8](repeating: 0, count: 20)
        data.withUnsafeBytes { ptr in
            _ = CC_SHA1(ptr.baseAddress, CC_LONG(data.count), &out)
        }
        return out.map { String(format: "%02x", $0) }.joined()
    }

    private static func isHex(_ s: String) -> Bool {
        for c in s {
            guard c.isASCII, ("0"..."9").contains(c) || ("a"..."f").contains(c) || ("A"..."F").contains(c) else { return false }
        }
        return true
    }

    private static func base32ToHex(_ b32: String) -> String? {
        let alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZ234567"
        var bytes = [UInt8](repeating: 0, count: 20)
        var bits = 0
        var value = 0
        var idx = 0
        for ch in b32.uppercased() {
            guard let v = alphabet.firstIndex(of: ch) else { return nil }
            let pos = alphabet.distance(from: alphabet.startIndex, to: v)
            value = (value << 5) | pos
            bits += 5
            if bits >= 8 {
                bits -= 8
                bytes[idx] = UInt8((value >> bits) & 0xFF)
                idx += 1
            }
        }
        guard idx == 20 else { return nil }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    private static func readString(_ d: Data, _ pos: inout Int, _ start: inout Int, _ len: inout Int) -> Bool {
        start = -1; len = 0
        var p = pos
        while p < d.count && d[p] >= UInt8(ascii: "0") && d[p] <= UInt8(ascii: "9") { p += 1 }
        guard p < d.count, p != pos, d[p] == UInt8(ascii: ":") else { return false }
        let digits = String(decoding: d[pos..<p], as: UTF8.self)
        guard let l = Int(digits), l >= 0 else { return false }
        start = p + 1
        len = l
        guard l <= d.count - start else { return false }
        pos = start + l
        return true
    }

    /// 只做一次百分号解码（重复解码会出错）；非法转义保持原样。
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

    /// bencode 嵌套深度上限，正常种子远低于此，防止恶意深层嵌套。
    private static let maxSkipDepth = 64

    /// 跳过一个 bencode 值：显式栈迭代，限制深度与步数，防止爆栈或死循环。
    private static func skipValue(_ d: Data, _ pos: inout Int) -> Bool {
        guard pos < d.count else { return false }
        let maxSteps = d.count + 1
        var steps = 0
        var stack: [UInt8] = []
        stack.reserveCapacity(8)
        while true {
            steps += 1
            guard steps <= maxSteps, pos < d.count else { return false }
            let c = d[pos]
            if c == UInt8(ascii: "i") {
                guard let e = d[pos..<d.count].firstIndex(of: UInt8(ascii: "e")) else { return false }
                pos = e + 1
            } else if c == UInt8(ascii: "d") || c == UInt8(ascii: "l") {
                guard stack.count < maxSkipDepth else { return false }
                pos += 1
                if pos < d.count && d[pos] == UInt8(ascii: "e") {
                    pos += 1
                } else {
                    stack.append(c)
                    continue
                }
            } else {
                var s = 0, l = 0
                guard readString(d, &pos, &s, &l) else { return false }
            }
            // 一个值完成，逐层闭合已到末尾的容器
            while !stack.isEmpty {
                guard pos < d.count else { return false }
                if d[pos] == UInt8(ascii: "e") {
                    pos += 1
                    stack.removeLast()
                } else {
                    break
                }
            }
            if stack.isEmpty { return true }
        }
    }
}
