import XCTest
import Network
@testable import KokonaCore

/// aria2 RPC 密钥必须和本地 API 密钥解耦，每次运行随机生成。
final class Aria2RPCSecretTests: XCTestCase {
    private static let knownAPISecret = "api-secret-known-value"

    /// 构造不启动的 AppHost，aria2 路径故意不存在。
    private func makeHost(apiSecret: String = Aria2RPCSecretTests.knownAPISecret) throws -> (AppHost, SettingsStore, String) {
        let workDir = "/tmp/kokona_rpc_secret_" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: workDir + "/engine", withIntermediateDirectories: true)
        let settings = SettingsStore(filePath: workDir + "/settings.json")
        settings.update { s in
            s.apiSecret = apiSecret
            s.apiPort = 0
            s.rpcPort = 16801
            s.defaultDownloadDir = workDir + "/dl"
            s.btEnabled = false
            return true
        }
        let host = AppHost(aria2Path: "/nonexistent/aria2c",
                           settings: settings,
                           taskStore: TaskStore(filePath: workDir + "/tasks.json"),
                           tombstones: TombstoneStore(filePath: workDir + "/engine/tombstones.json"),
                           partsDir: workDir + "/parts",
                           engineWorkDir: workDir + "/engine",
                           trackersFile: workDir + "/trackers.json",
                           log: { _ in })
        return (host, settings, workDir)
    }

    /// 用反射取内部 EngineConfig，避免为测试扩大公开接口。
    private func engineConfig(of host: AppHost) -> EngineConfig? {
        var mirror: Mirror? = Mirror(reflecting: host.engine)
        while let m = mirror {
            for child in m.children where child.label == "config" {
                if let cfg = child.value as? EngineConfig { return cfg }
            }
            mirror = m.superclassMirror
        }
        return nil
    }

    private func rpcClientSecret(of host: AppHost) -> String? {
        var mirror: Mirror? = Mirror(reflecting: host.engine)
        while let m = mirror {
            for child in m.children where child.label == "aria2Client" {
                let clientMirror = Mirror(reflecting: child.value)
                for c in clientMirror.children where c.label == "secret" {
                    return c.value as? String
                }
            }
            mirror = m.superclassMirror
        }
        return nil
    }

    private func rpcSecret(of host: AppHost) -> String {
        host.rpcSecret
    }

    func testHostRPCSecretDiffersFromAPISecret() throws {
        let (host, settings, workDir) = try makeHost()
        defer { try? FileManager.default.removeItem(atPath: workDir) }

        XCTAssertEqual(settings.currentSettings.apiSecret, Aria2RPCSecretTests.knownAPISecret)
        let secret = rpcSecret(of: host)
        XCTAssertNotEqual(secret, settings.currentSettings.apiSecret,
                          "aria2 RPC 密钥不得复用本地 API 密钥")
        XCTAssertGreaterThanOrEqual(secret.count, 32, "RPC 密钥强度不足（应 ≥ 32 字符）")
    }

    func testRPCSecretIsRandomPerInstance() throws {
        let (a, _, dirA) = try makeHost()
        let (b, _, dirB) = try makeHost()
        defer {
            try? FileManager.default.removeItem(atPath: dirA)
            try? FileManager.default.removeItem(atPath: dirB)
        }
        XCTAssertNotEqual(rpcSecret(of: a), rpcSecret(of: b),
                          "不同实例（不同次运行）必须使用不同 RPC 密钥")
    }

    func testAria2ArgsUseGeneratedRPCSecret() throws {
        let (host, settings, workDir) = try makeHost()
        defer { try? FileManager.default.removeItem(atPath: workDir) }

        guard let cfg = engineConfig(of: host) else {
            return XCTFail("无法取得引擎持有的 EngineConfig")
        }
        XCTAssertEqual(cfg.rpcSecret, rpcSecret(of: host),
                       "引擎配置必须使用 AppHost 生成的 RPC 密钥")
        let args = Aria2Process.buildArgs(config: cfg,
                                         sessionFile: workDir + "/engine/aria2.session",
                                         logFile: workDir + "/engine/aria2.log")
        // 密钥走 0600 配置文件，不得出现在命令行
        XCTAssertFalse(args.contains(where: { $0.hasPrefix("--rpc-secret=") }),
                       "RPC 密钥不得出现在 aria2 命令行：\(args)")
        XCTAssertFalse(args.contains(where: { $0.contains(rpcSecret(of: host)) }),
                       "命令行不得包含 RPC 密钥明文")
        XCTAssertFalse(args.contains(where: { $0.contains(settings.currentSettings.apiSecret) }),
                       "API 密钥不得出现在 aria2 命令行")
        XCTAssertTrue(args.contains("--conf-path=\(cfg.workDir)/aria2-rpc.conf"),
                      "应通过 --conf-path 指向 0600 RPC 配置文件：\(args)")
        XCTAssertEqual(rpcClientSecret(of: host), rpcSecret(of: host),
                       "RPC 客户端必须使用与 aria2 进程相同的密钥")
    }

    /// 真实启动 aria2：配置文件 0600，强停后删除。
    func testRPCConfigFileIsPrivateAndRemovedOnForceStop() throws {
        let workDir = "/tmp/kokona_rpc_conf_" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: workDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: workDir) }
        let l = try NWListener(using: .tcp, on: NWEndpoint.Port(rawValue: 0)!)
        l.newConnectionHandler = { conn in conn.cancel() }
        let sem = DispatchSemaphore(value: 0)
        let portBox = AtomicBox<Int>(0)
        l.stateUpdateHandler = { st in
            if case .ready = st { portBox.set(Int(l.port?.rawValue ?? 0)); sem.signal() }
        }
        l.start(queue: .global())
        _ = sem.wait(timeout: .now() + 3)
        l.cancel()
        let port = portBox.get()
        XCTAssertGreaterThan(port, 0)

        let secret = "rpc-conf-secret-" + UUID().uuidString
        var cfg = EngineConfig(aria2Path: try TestAria2.requirePath(), workDir: workDir,
                               defaultDownloadDir: workDir + "/dl", rpcSecret: secret)
        cfg.rpcPort = port
        cfg.btEnabled = false
        let process = Aria2Process(config: cfg)
        defer { process.forceStop() }
        try process.start()

        let confPath = workDir + "/aria2-rpc.conf"
        let attrs = try FileManager.default.attributesOfItem(atPath: confPath)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue ?? 0
        XCTAssertEqual(perms & 0o077, 0, "RPC 配置文件权限过宽：\(String(perms, radix: 8))")
        let content = try String(contentsOfFile: confPath, encoding: .utf8)
        XCTAssertTrue(content.contains("rpc-secret=\(secret)"), "配置文件应包含本次 RPC 密钥")

        process.forceStop()
        XCTAssertFalse(FileManager.default.fileExists(atPath: confPath), "强停后应删除 RPC 配置文件")
    }
}
