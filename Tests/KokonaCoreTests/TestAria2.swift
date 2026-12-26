import XCTest
@testable import KokonaCore

/// 测试用 aria2c 定位：默认用随包的 `vendor/aria2/aria2c`，可用环境变量 `KOKONA_TEST_ARIA2` 覆盖。
enum TestAria2 {
    static let overrideEnvKey = "KOKONA_TEST_ARIA2"

    enum LocateError: Error, CustomStringConvertible {
        case repositoryRootNotFound(expected: String)
        case invalidOverride(path: String)

        var description: String {
            switch self {
            case .repositoryRootNotFound(let root):
                return "无法定位仓库根目录（未找到 Package.swift）: \(root)"
            case .invalidOverride(let path):
                return "环境变量 \(TestAria2.overrideEnvKey) 指向的 aria2c 不存在或不可执行: \(path)"
            }
        }
    }

    static var repositoryRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private static var overridePath: String {
        ProcessInfo.processInfo.environment[overrideEnvKey]?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    static var path: String {
        let override = overridePath
        if !override.isEmpty { return override }
        return repositoryRoot.appendingPathComponent("vendor/aria2/aria2c").path
    }

    /// 获取可执行的测试 aria2c 路径；环境变量无效或定位失败时抛错，二进制缺失/不可执行时 XCTSkip。
    static func requirePath() throws -> String {
        let override = overridePath
        if !override.isEmpty {
            guard FileManager.default.isExecutableFile(atPath: override) else {
                throw LocateError.invalidOverride(path: override)
            }
            return override
        }
        let root = repositoryRoot
        guard FileManager.default.fileExists(atPath: root.appendingPathComponent("Package.swift").path) else {
            throw LocateError.repositoryRootNotFound(expected: root.path)
        }
        let bundled = root.appendingPathComponent("vendor/aria2/aria2c").path
        guard FileManager.default.fileExists(atPath: bundled) else {
            throw XCTSkip("未找到随包 aria2c: \(bundled)（可用 \(overrideEnvKey) 指定测试用二进制）")
        }
        guard FileManager.default.isExecutableFile(atPath: bundled) else {
            throw XCTSkip("随包 aria2c 不可执行: \(bundled)")
        }
        return bundled
    }
}
