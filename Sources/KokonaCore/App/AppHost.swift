import Foundation

/// 应用编排层：把引擎、设置、任务存储和本地 API 服务组装成一个整体。
public final class AppHost: @unchecked Sendable {
    public let settings: SettingsStore
    public let taskStore: TaskStore
    public let tombstones: TombstoneStore
    public let engine: DownloadEngine
    public let api: ApiServer
    /// 扩展配对令牌存储。
    public let pairing: ExtensionPairingStore
    public let log: @Sendable (String) -> Void
    public let aria2Path: String
    /// aria2 RPC 临时密钥：每次运行随机生成，只经 0600 配置文件传给 aria2，不复用 `/api/*` 的密钥。
    let rpcSecret: String

    private let lock = NSLock()
    private var started = false
    private var cachedTrackers: String?
    private var appliedSpeedLimit: Int64
    private var appliedTrackers: String = ""
    private var appliedDefaultDir: String = ""
    private var appliedConnections: Int = 0
    private var appliedMaxConcurrent: Int = 0
    private let trackersFile: String

    /// aria2 查找顺序：app 内置 → vendor → Homebrew → /usr/local；每个都要实际能跑 `--version`。
    public static var defaultAria2Path: String {
        var candidates: [String] = []
        if let res = Bundle.main.resourceURL?.path {
            candidates.append(res + "/aria2/aria2c")
            candidates.append(res + "/aria2c")
        }
        candidates.append(FileManager.default.currentDirectoryPath + "/vendor/aria2/aria2c")
        candidates.append("/opt/homebrew/bin/aria2c")
        candidates.append("/usr/local/bin/aria2c")
        return candidates.first(where: isAria2Executable) ?? candidates.last ?? "/opt/homebrew/bin/aria2c"
    }

    public static func isAria2Executable(_ path: String) -> Bool {
        guard FileManager.default.isExecutableFile(atPath: path) else { return false }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = ["--version"]
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        let aria2Dir = (path as NSString).deletingLastPathComponent
        let modulesDir = aria2Dir + "/lib/ossl-modules"
        if FileManager.default.fileExists(atPath: modulesDir) {
            var env = ProcessInfo.processInfo.environment
            env["OPENSSL_MODULES"] = modulesDir
            p.environment = env
        }
        let sem = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in sem.signal() }
        do { try p.run() } catch { return false }
        if sem.wait(timeout: .now() + 2) == .timedOut {
            p.terminate()
            return false
        }
        return p.terminationStatus == 0
    }

    private static func makeRPCSecret() -> String {
        var rng = SystemRandomNumberGenerator()
        var bytes = [UInt8](repeating: 0, count: 32)
        for i in bytes.indices {
            bytes[i] = UInt8.random(in: UInt8.min...UInt8.max, using: &rng)
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    public init(aria2Path: String = AppHost.defaultAria2Path,
                settings: SettingsStore = SettingsStore(filePath: AppPaths.settingsFile),
                taskStore: TaskStore = TaskStore(filePath: AppPaths.tasksFile),
                tombstones: TombstoneStore = TombstoneStore(filePath: AppPaths.engineWorkDir + "/tombstones.json"),
                partsDir: String = AppPaths.partsDir,
                engineWorkDir: String = AppPaths.engineWorkDir,
                trackersFile: String? = nil,
                log: (@Sendable (String) -> Void)? = nil) {
        self.aria2Path = aria2Path
        self.rpcSecret = AppHost.makeRPCSecret()
        self.settings = settings
        self.taskStore = taskStore
        self.tombstones = tombstones
        self.log = LogSanitizer.wrapSink(log ?? { _ in })

        let settingsDir = (settings.filePath as NSString).deletingLastPathComponent
        let resolvedTrackersFile = trackersFile ?? (settingsDir.isEmpty ? AppPaths.trackersFile : settingsDir + "/trackers.json")
        self.trackersFile = resolvedTrackersFile
        let cached = AppHost.loadCachedTrackers(resolvedTrackersFile)
        self.cachedTrackers = cached

        let s = settings.currentSettings
        var cfg = EngineConfig(aria2Path: aria2Path, workDir: engineWorkDir,
                               defaultDownloadDir: s.defaultDownloadDir, rpcSecret: self.rpcSecret)
        cfg.rpcPort = s.rpcPort
        cfg.maxConcurrentDownloads = s.maxConcurrentDownloads
        cfg.defaultConnections = s.defaultConnections
        cfg.globalSpeedLimit = s.globalSpeedLimit
        cfg.useSegmentProtocol = true
        cfg.segmentPartsDir = partsDir
        cfg.http2Enabled = s.http2Enabled
        cfg.btEnabled = s.btEnabled
        cfg.btListenPort = s.btPort
        cfg.btSeedEnabled = s.btSeedEnabled
        cfg.seedRatio = s.seedRatio
        cfg.seedTimeMinutes = s.seedTimeMinutes
        cfg.btTrackers = (s.btEnabled && s.btTrackersEnabled) ? cached : nil

        let engineLogger: @Sendable (String) -> Void = { line in log?(line) }
        let engine = DownloadEngine(config: cfg, store: taskStore, tombstones: tombstones,
                                    log: engineLogger)
        self.engine = engine
        let pairingFile = settingsDir.isEmpty ? AppPaths.extensionTokensFile : settingsDir + "/extension_tokens.json"
        let pairing = ExtensionPairingStore(filePath: pairingFile)
        self.pairing = pairing
        self.api = ApiServer(engine: engine, settings: settings, port: s.apiPort, pairing: pairing, log: log)

        // 记下引擎启动时已拿到的设置，作为"已下发"基线
        self.appliedSpeedLimit = s.globalSpeedLimit
        self.appliedTrackers = cfg.btTrackers ?? ""
        self.appliedDefaultDir = s.defaultDownloadDir
        self.appliedConnections = s.defaultConnections
        self.appliedMaxConcurrent = s.maxConcurrentDownloads

        settings.onChanged { [weak self] newSettings in
            self?.onSettingsChanged(newSettings)
        }
    }

    private func onSettingsChanged(_ s: AppSettings) {
        var actions: [() -> Void] = []

        lock.lock()
        if s.globalSpeedLimit != appliedSpeedLimit {
            let v = s.globalSpeedLimit
            appliedSpeedLimit = v
            actions.append { [weak self] in
                guard let self else { return }
                Task { await self.engine.setGlobalSpeedLimit(v) }
            }
        }
        let dirTrimmed = s.defaultDownloadDir.trimmingCharacters(in: .whitespaces)
        if !dirTrimmed.isEmpty && dirTrimmed != appliedDefaultDir {
            appliedDefaultDir = dirTrimmed
            let dir = dirTrimmed
            actions.append { [weak self] in
                self?.engine.updateRuntimeDefaults(defaultDownloadDir: dir)
            }
        }
        if s.defaultConnections > 0 && s.defaultConnections != appliedConnections {
            appliedConnections = s.defaultConnections
            let conns = s.defaultConnections
            actions.append { [weak self] in
                self?.engine.updateRuntimeDefaults(connections: conns)
            }
        }
        if s.maxConcurrentDownloads > 0 && s.maxConcurrentDownloads != appliedMaxConcurrent {
            appliedMaxConcurrent = s.maxConcurrentDownloads
            let maxC = s.maxConcurrentDownloads
            actions.append { [weak self] in
                guard let self else { return }
                Task { await self.engine.setMaxConcurrent(maxC) }
            }
        }
        let trackers = (s.btEnabled && s.btTrackersEnabled) ? (cachedTrackers ?? "") : ""
        if trackers != appliedTrackers {
            appliedTrackers = trackers
            actions.append { [weak self] in
                guard let self else { return }
                Task { await self.engine.setBtTrackers(trackers) }
            }
        }
        lock.unlock()

        for action in actions { action() }
    }

    private func beginStart() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if started { return false }
        started = true
        return true
    }

    private func failStart() {
        lock.lock(); started = false; lock.unlock()
    }

    private func beginShutdown() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard started else { return false }
        started = false
        return true
    }

    private func applyRefreshedTrackers(_ joined: String, shouldApply: Bool) -> Bool {
        lock.lock(); defer { lock.unlock() }
        cachedTrackers = joined
        if shouldApply { appliedTrackers = joined }
        return shouldApply
    }

    private func shouldApplyRefreshedTrackers() -> Bool {
        let s = settings.currentSettings
        return s.btEnabled && s.btTrackersEnabled
    }

    public func start() async throws {
        guard beginStart() else { return }

        // 启动即保存设置，保证密钥和端口在异常退出后不变
        settings.save()
        let dir = settings.currentSettings.defaultDownloadDir
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        do {
            try await engine.start()
        } catch {
            failStart()
            throw error
        }
        do {
            try api.start()
        } catch {
            await engine.dispose()
            failStart()
            throw error
        }
        log("AppHost 已启动")
        let s = settings.currentSettings
        await engine.setGlobalSpeedLimit(s.globalSpeedLimit)
        await engine.setMaxConcurrent(s.maxConcurrentDownloads)
        if s.btEnabled && s.btTrackersEnabled {
            Task { [weak self] in await self?.refreshTrackersIfNeeded() }
        }
    }

    public func shutdown() async {
        guard beginShutdown() else { return }
        api.stop()
        await engine.dispose()
        taskStore.saveNow()
        settings.save()
        log("AppHost 已停止")
    }

    /// 快速退出：不等优雅关闭，同步强停引擎和 API 并落盘；可重复调用。
    public func fastShutdown() {
        _ = beginShutdown()
        api.stop()
        engine.forceStop()
        taskStore.saveNow()
        settings.save()
        log("AppHost 已快速退出")
    }

    private static func loadCachedTrackers(_ path: String) -> String? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return nil }
        let list: [String]
        if let decoded = try? JSONDecoder().decode([String].self, from: data) {
            list = decoded
        } else if let text = String(data: data, encoding: .utf8) {
            list = text.components(separatedBy: .newlines)
        } else {
            return nil
        }
        let cleaned = list.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        return cleaned.isEmpty ? nil : cleaned.joined(separator: ",")
    }

    /// 更新 BT tracker 列表：超过 24 小时或无缓存才拉取，成功后写缓存并热更新引擎。
    public func refreshTrackersIfNeeded() async {
        let s = settings.currentSettings
        guard s.btEnabled && s.btTrackersEnabled else { return }
        if let updated = s.btTrackersUpdatedAt, Date().timeIntervalSince(updated) < 24 * 3600,
           cachedTrackers != nil {
            return
        }
        let urlString = "https://raw.githubusercontent.com/ngosang/trackerslist/master/trackers_best.txt"
        guard let url = URL(string: urlString) else { return }
        var req = URLRequest(url: url)
        req.timeoutInterval = 15
        req.setValue("Mozilla/5.0 (compatible; KokonaDownloader)", forHTTPHeaderField: "User-Agent")
        do {
            let (data, _) = try await URLSession.shared.data(for: req)
            guard let text = String(data: data, encoding: .utf8) else { return }
            var seen = Set<String>()
            let trackers = text.components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty && !$0.hasPrefix("#") && seen.insert($0).inserted }
            guard !trackers.isEmpty else { return }
            let dir = (trackersFile as NSString).deletingLastPathComponent
            if !dir.isEmpty { try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true) }
            if let encoded = try? JSONEncoder().encode(trackers) {
                try? encoded.write(to: URL(fileURLWithPath: trackersFile))
            }
            let joined = trackers.joined(separator: ",")
            let shouldApply = applyRefreshedTrackers(joined, shouldApply: shouldApplyRefreshedTrackers())
            settings.update { st in
                st.btTrackersUpdatedAt = Date()
                return true
            }
            if shouldApply {
                await engine.setBtTrackers(joined)
                log("BT tracker 列表已更新（\(trackers.count) 条）")
            }
        } catch {
            log("更新 BT tracker 列表失败（使用缓存）: \(error.localizedDescription)")
        }
    }

    // MARK: - 便捷入口

    public func addTask(urls: [String], directory: String? = nil, fileName: String? = nil,
                        connections: Int = 0, speedLimit: Int64 = 0, referer: String? = nil,
                        headers: [String]? = nil) async throws -> DownloadTaskInfo {
        let req = NewTaskRequest(urls: urls, directory: directory, fileName: fileName,
                                 connections: connections, speedLimit: speedLimit,
                                 referer: referer, headers: headers)
        return try await engine.addTask(req)
    }

    public func addMagnet(_ magnet: String, directory: String? = nil, speedLimit: Int64 = 0) async throws -> DownloadTaskInfo {
        return try await engine.addTask(NewTaskRequest(urls: [magnet], directory: directory, speedLimit: speedLimit))
    }
}
