import Foundation
import KokonaCore

enum Format {
    static func bytes(_ value: Int64) -> String {
        let v = Double(max(0, value))
        if v < 1024 { return "\(Int(v)) B" }
        let kb = v / 1024
        if kb < 1024 { return String(format: "%.1f KB", kb) }
        let mb = kb / 1024
        if mb < 1024 { return String(format: "%.1f MB", mb) }
        let gb = mb / 1024
        return String(format: "%.2f GB", gb)
    }

    static func speed(_ bytesPerSecond: Int64) -> String {
        guard bytesPerSecond > 0 else { return "0 B/s" }
        return bytes(bytesPerSecond) + "/s"
    }

    static func eta(_ seconds: TimeInterval?) -> String {
        guard let seconds, seconds.isFinite, seconds >= 0 else { return "--" }
        // 极端大 ETA 钳制，避免 Double→Int 越界
        let clamped = min(seconds, Double(Int.max / 2))
        let total = Int(clamped.rounded())
        if total < 60 { return "\(total) 秒" }
        if total < 3600 {
            return String(format: "%d 分 %02d 秒", total / 60, total % 60)
        }
        if total >= 86400 {
            return String(format: "%d 天 %d 小时", total / 86400, (total % 86400) / 3600)
        }
        return String(format: "%d 小时 %02d 分", total / 3600, (total % 3600) / 60)
    }

    static func percent(_ progress: Double) -> String {
        "\(Int((max(0, min(1, progress)) * 100).rounded()))%"
    }

    static func mbPerSecond(from text: String) -> Int64? {
        SpeedLimitParser.bytesPerSecond(fromMBText: text)
    }

    static func mbText(fromBytes bytes: Int64) -> String {
        guard bytes > 0 else { return "" }
        let mb = Double(bytes) / (1024 * 1024)
        if mb == mb.rounded() { return String(format: "%.0f", mb) }
        return String(format: "%.2f", mb)
    }
}
