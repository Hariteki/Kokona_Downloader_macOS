import Foundation

/// 新建下载弹窗按行提交。格式错误时保留原文，提交后重试只保留未受理的地址。
public enum NewDownloadBatch {
    @MainActor
    public static func submit(_ text: String, confirmMagnet: (String) -> Void,
                              add: (String) async throws -> Void) async -> (message: String, retryText: String?)? {
        var seen = Set<String>()
        var normal: [String] = []
        var magnets: [String] = []
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty, seen.insert(line).inserted else { continue }
            if line.lowercased().hasPrefix("magnet:") {
                guard BtHashUtil.fromMagnet(line) != nil else {
                    // 磁力参数里可能有 tracker 密钥或内嵌凭据，错误提示只保留 infohash
                    return ("无效的磁力链接：\(LogSanitizer.redactMagnet(line))", nil)
                }
                magnets.append(line)
                continue
            }
            guard let url = URL(string: line), let scheme = url.scheme?.lowercased(),
                  scheme == "http" || scheme == "https" || scheme == "ftp",
                  let host = url.host, !host.isEmpty else {
                // 不回显原始输入：畸形地址里形如 user:pass 的内容无法可靠剥离
                return ("不支持的下载地址（仅支持 http / https / ftp 链接和磁力链接）", nil)
            }
            normal.append(line)
        }

        guard !seen.isEmpty else { return ("请输入至少一个下载地址", nil) }
        if magnets.count == 1 && normal.isEmpty {
            confirmMagnet(magnets[0])
            return nil
        }

        var failed: [String] = []
        var errors: [String] = []
        for line in normal + magnets {
            do {
                try await add(line)
            } catch {
                failed.append(line)
                errors.append(error.localizedDescription)
            }
        }
        guard !failed.isEmpty else { return nil }
        let count = seen.count - failed.count
        let prefix = count > 0 ? "已添加 \(count) 条，仅保留添加失败的地址。\n" : ""
        return (prefix + errors.joined(separator: "\n"), failed.joined(separator: "\n"))
    }
}
