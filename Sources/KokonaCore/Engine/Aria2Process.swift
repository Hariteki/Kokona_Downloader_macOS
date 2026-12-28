import Foundation

/// aria2c 子进程管理：启动、健康检查、优雅退出；会话文件让重启后任务能恢复。
public final class Aria2Process: @unchecked Sendable {
    private let config: EngineConfig
    private let log: (@Sendable (String) -> Void)?
    private let tombstones: TombstoneStore?
    private var process: Process?
    private let lock = NSLock()
    private var forceStopped = false
    private var isForceStopped: Bool {
        lock.lock(); defer { lock.unlock() }
        return forceStopped
    }
    private var outputPipes: [OutputPipeBox] = []

    /// 管道封装：读写句柄只在串行队列上操作，避免清理与在途读取并发访问同一句柄。
    private final class OutputPipeBox: @unchecked Sendable {
        let pipe: Pipe
        private let queue: DispatchQueue
        private var closed = false
        private var lineBuffer = Data()

        init(pipe: Pipe) {
            self.pipe = pipe
            self.queue = DispatchQueue(label: "kokona.aria2.output")
        }

        func scheduleRead(handle: FileHandle,
                          onLine: @escaping @Sendable (String) -> Void,
                          onEOF: @escaping @Sendable () -> Void) {
            queue.async { [self] in
                guard !closed else { return }
                let data = handle.availableData
                if data.isEmpty {
                    flushLineBuffer(onLine)
                    closeOnQueue()
                    onEOF()
                } else {
                    appendAndEmitLines(data, onLine)
                }
            }
        }

        private func appendAndEmitLines(_ data: Data, _ onLine: @escaping @Sendable (String) -> Void) {
            lineBuffer.append(data)
            while let nl = lineBuffer.firstIndex(of: 0x0A) {
                let lineData = lineBuffer.subdata(in: lineBuffer.startIndex..<nl)
                lineBuffer.removeSubrange(lineBuffer.startIndex...nl)
                emitLine(lineData, onLine)
            }
        }

        private func flushLineBuffer(_ onLine: @escaping @Sendable (String) -> Void) {
            guard !lineBuffer.isEmpty else { return }
            emitLine(lineBuffer, onLine)
            lineBuffer.removeAll()
        }

        private func emitLine(_ bytes: Data, _ onLine: @escaping @Sendable (String) -> Void) {
            var line = bytes
            if line.last == 0x0D { line.removeLast() }
            let text = String(decoding: line, as: UTF8.self)
            guard !text.trimmingCharacters(in: .whitespaces).isEmpty else { return }
            onLine(text)
        }

        func close() {
            queue.async { [self] in closeOnQueue() }
        }

        private func closeOnQueue() {
            guard !closed else { return }
            closed = true
            pipe.fileHandleForReading.readabilityHandler = nil
            try? pipe.fileHandleForReading.close()
            try? pipe.fileHandleForWriting.close()
        }
    }
    private var pidFile: String { config.workDir + "/aria2.pid" }
    /// RPC 密钥走 0600 配置文件，避免出现在进程命令行。
    private var rpcConfigFile: String { config.workDir + "/aria2-rpc.conf" }

    private func writeRPCConfig() throws {
        let path = rpcConfigFile
        try? FileManager.default.removeItem(atPath: path)
        let content = Data("rpc-secret=\(config.rpcSecret)\n".utf8)
        guard FileManager.default.createFile(atPath: path, contents: content,
                                             attributes: [.posixPermissions: 0o600]) else {
            throw KokonaError.io("无法写入 aria2 RPC 配置文件")
        }
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
    }

    public init(config: EngineConfig, tombstones: TombstoneStore? = nil, log: (@Sendable (String) -> Void)? = nil) {
        self.config = config
        self.tombstones = tombstones
        self.log = log.map { LogSanitizer.wrapSink($0) }
    }

    public var isRunning: Bool {
        lock.lock(); defer { lock.unlock() }
        guard let p = process else { return false }
        return p.isRunning
    }

    public var exitCode: Int32? {
        lock.lock(); defer { lock.unlock() }
        guard let p = process, !p.isRunning else { return nil }
        return p.terminationStatus
    }

    public func start(finishedSessionEntries: [(url: String, dir: String?)]? = nil) throws {
        lock.lock()
        if forceStopped { lock.unlock(); throw KokonaError.cancelled }
        if let p = process, p.isRunning { lock.unlock(); return }
        lock.unlock()
        cleanupOutputPipes()

        try FileManager.default.createDirectory(atPath: config.workDir, withIntermediateDirectories: true)
        try writeRPCConfig()
        cleanupOrphan()
        let sessionFile = config.workDir + "/aria2.session"
        let logFile = config.workDir + "/aria2.log"
        try? FileManager.default.removeItem(atPath: logFile)
        if !FileManager.default.fileExists(atPath: sessionFile) {
            try Data().write(to: URL(fileURLWithPath: sessionFile))
        }
        let purged = tombstones?.purgeSessionFile(sessionFile, extra: finishedSessionEntries) ?? 0
        if purged > 0 { log?("已从会话文件过滤 \(purged) 条（已删除或早已下载完成）") }
        var skipInputFile = false
        if !config.btEnabled {
            switch Aria2Process.purgeBtSessionEntries(sessionFile) {
            case .filtered(let btPurged):
                log?("已从会话文件过滤 \(btPurged) 条 BitTorrent 任务（BitTorrent 已关闭）")
            case .unchanged:
                break
            case .failed:
                if Aria2Process.replaceSessionWithEmpty(sessionFile) {
                    log?("BitTorrent 会话过滤失败，已改用空会话启动 aria2")
                } else {
                    skipInputFile = true
                    log?("BitTorrent 会话过滤失败且无法清空会话文件，已跳过 --input-file 启动 aria2")
                }
            }
        }

        var args = Aria2Process.buildArgs(config: config, sessionFile: sessionFile, logFile: logFile)
        if skipInputFile {
            args.removeAll { $0.hasPrefix("--input-file=") }
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: config.aria2Path)
        p.arguments = args
        p.currentDirectoryURL = URL(fileURLWithPath: config.workDir)
        // 随包 OpenSSL 的 legacy provider 在 lib/ossl-modules，需用环境变量告知。
        let aria2Dir = (config.aria2Path as NSString).deletingLastPathComponent
        let modulesDir = aria2Dir + "/lib/ossl-modules"
        if FileManager.default.fileExists(atPath: modulesDir) {
            var env = ProcessInfo.processInfo.environment
            env["OPENSSL_MODULES"] = modulesDir
            p.environment = env
        }
        let pipeOut = Pipe()
        let pipeErr = Pipe()
        p.standardOutput = pipeOut
        p.standardError = pipeErr
        let outBox = OutputPipeBox(pipe: pipeOut)
        let errBox = OutputPipeBox(pipe: pipeErr)
        lock.lock()
        outputPipes.append(contentsOf: [outBox, errBox])
        lock.unlock()

        // 弱引用 self 避免引用环；EOF 时在串行队列卸载 handler，否则 readabilityHandler 会空转占满 CPU。
        // 拼成完整行再脱敏，避免 URL 被截断后残余 query 逃过 LogSanitizer。
        func installHandler(_ box: OutputPipeBox, _ tag: String) {
            box.pipe.fileHandleForReading.readabilityHandler = { [weak self, weak box] handle in
                guard let self, let box else { return }
                box.scheduleRead(handle: handle, onLine: { line in
                    self.log?("[\(tag)] \(line)")
                }, onEOF: { [weak self] in
                    self?.removeOutputPipe(box)
                })
            }
        }
        installHandler(outBox, "aria2")
        installHandler(errBox, "aria2!err")

        do {
            try p.run()
        } catch {
            lock.lock(); process = nil; lock.unlock()
            cleanupOutputPipes()
            try? FileManager.default.removeItem(atPath: rpcConfigFile)
            throw error
        }
        lock.lock()
        if forceStopped {
            lock.unlock()
            Aria2Process.terminate(p)
            cleanupOutputPipes()
            try? FileManager.default.removeItem(atPath: pidFile)
            throw KokonaError.cancelled
        }
        process = p
        // 登记进程与写 pid 文件同锁（forceStop 也在锁内清 pid），避免留下指向已亡进程的 pid 文件。
        try? String(p.processIdentifier).write(toFile: pidFile, atomically: true, encoding: .utf8)
        lock.unlock()
        log?("aria2 已启动 PID=\(p.processIdentifier) 端口=\(config.rpcPort)")
    }

    private static func terminate(_ p: Process) {
        guard p.isRunning else { return }
        p.terminate()
        let deadline = Date().addingTimeInterval(0.3)
        while p.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.02)
        }
        if p.isRunning {
            kill(p.processIdentifier, SIGKILL)
            let killDeadline = Date().addingTimeInterval(0.2)
            while p.isRunning && Date() < killDeadline {
                Thread.sleep(forTimeInterval: 0.02)
            }
        }
    }

    deinit {
        cleanupOutputPipes()
    }

    private func removeOutputPipe(_ box: OutputPipeBox) {
        lock.lock()
        outputPipes.removeAll { $0 === box }
        lock.unlock()
    }

    private func cleanupOutputPipes() {
        lock.lock()
        let pipes = outputPipes
        outputPipes.removeAll()
        lock.unlock()
        for box in pipes { box.close() }
    }

    private func cleanupOrphan() {
        guard FileManager.default.fileExists(atPath: pidFile) else { return }
        let pidText = (try? String(contentsOfFile: pidFile, encoding: .utf8))?.trimmingCharacters(in: .whitespaces) ?? ""
        try? FileManager.default.removeItem(atPath: pidFile)
        guard let pid = Int32(pidText) else { return }
        guard pid > 0 else { return }
        let alive = kill(pid, 0) == 0
        guard alive else { return }
        let name = processName(pid)
        guard let name, name.lowercased().contains("aria2") else { return }
        log?("清理孤儿 aria2 进程 PID=\(pid)")
        kill(pid, SIGTERM)
        Thread.sleep(forTimeInterval: 0.3)
        if kill(pid, 0) == 0 { kill(pid, SIGKILL) }
    }

    private func processName(_ pid: Int32) -> String? {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/ps")
        task.arguments = ["-p", String(pid), "-o", "comm="]
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = Pipe()
        do { try task.run() } catch { return nil }
        task.waitUntilExit()
        let data = (try? pipe.fileHandleForReading.readToEnd()) ?? Data()
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 组装 aria2c 命令行；公开只为单测能断言参数。
    public static func buildArgs(config: EngineConfig, sessionFile: String, logFile: String) -> [String] {
        var args: [String] = [
            "--enable-rpc",
            "--conf-path=\(config.workDir)/aria2-rpc.conf",
            "--rpc-listen-all=false",
            "--rpc-listen-port=\(config.rpcPort)",
            "--dir=\(config.defaultDownloadDir)",
            "--input-file=\(sessionFile)",
            "--save-session=\(sessionFile)",
            "--save-session-interval=10",
            "--max-concurrent-downloads=\(config.maxConcurrentDownloads)",
            "--split=\(TaskParameterLimits.clampConnections(config.defaultConnections, fallback: 8))",
            "--min-split-size=1M",
            "--max-connection-per-server=16",
            "--continue=true",
            "--retry-wait=2",
            "--max-tries=5",
            "--auto-save-interval=10",
            "--allow-overwrite=true",
            "--enable-mmap=true",
            "--content-disposition-default-utf8=true",
            // 不写文件日志（会绕过脱敏），告警走 stdout 管道统一脱敏。
            "--summary-interval=0",
            "--console-log-level=warn",
            "--quiet=false",
            "--show-console-readout=false"
        ]
        if config.globalSpeedLimit > 0 {
            args.append("--max-overall-download-limit=\(config.globalSpeedLimit)")
        }
        if config.btEnabled {
            args.append("--enable-dht=true")
            args.append("--enable-peer-exchange=true")
            args.append("--bt-enable-lpd=true")
            args.append("--listen-port=\(config.btListenPort)")
            args.append("--dht-listen-port=\(config.btListenPort)")
            args.append("--dht-file-path=\(config.workDir)/dht.dat")
            args.append("--dht-entry-point=router.bittorrent.com:6881")
            args.append("--follow-torrent=mem")
            args.append("--bt-detach-seed-only=true")
            args.append("--bt-max-peers=\(config.btMaxPeers)")
            args.append("--user-agent=Transmission/2.92")
            args.append("--peer-id-prefix=-TR2920-")
            if !config.btSeedEnabled {
                args.append("--seed-time=0")
            } else {
                if config.seedRatio > 0 { args.append("--seed-ratio=\(config.seedRatio)") }
                if config.seedTimeMinutes > 0 { args.append("--seed-time=\(config.seedTimeMinutes)") }
            }
            if let trackers = config.btTrackers, !trackers.isEmpty {
                args.append("--bt-tracker=\(trackers)")
            }
        } else {
            args.append("--enable-dht=false")
            args.append("--enable-dht6=false")
            args.append("--enable-peer-exchange=false")
            args.append("--bt-enable-lpd=false")
            args.append("--dht-file-path=\(config.workDir)/dht.dat")
            args.append("--follow-torrent=false")
        }
        return args
    }

    enum BtSessionFilterResult: Equatable {
        case unchanged
        case filtered(Int)
        case failed
    }

    /// 会话条目首行是否 BT/磁力：TAB 分隔的多个 URI 里任一是 BT 就整条过滤；磁力与 .torrent 路径算 BT。
    static func isBtSessionURI(_ uriLine: String) -> Bool {
        for raw in uriLine.split(separator: "\t", omittingEmptySubsequences: false) {
            let token = unquoted(String(raw))
            if token.isEmpty { continue }
            if isBtSingleURI(token) { return true }
        }
        return false
    }

    private static func unquoted(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.count >= 2 {
            let first = trimmed.first!, last = trimmed.last!
            if (first == "\"" && last == "\"") || (first == "'" && last == "'") {
                return String(trimmed.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return trimmed
    }

    private static func isBtSingleURI(_ token: String) -> Bool {
        let lower = token.lowercased()
        if lower.hasPrefix("magnet:") { return true }
        if lower.hasPrefix("http://") || lower.hasPrefix("https://")
            || lower.hasPrefix("ftp://") || lower.hasPrefix("sftp://") {
            return false
        }
        if lower.hasSuffix(".torrent") { return true }
        for (idx, ch) in lower.enumerated() where ch == "?" || ch == "#" {
            if lower.prefix(idx).hasSuffix(".torrent") { return true }
        }
        return false
    }

    private static func hasBtSessionOption(_ optionLines: ArraySlice<String>) -> Bool {
        for line in optionLines {
            let opt = line.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if opt.hasPrefix("follow-torrent=") {
                let val = unquoted(String(opt.dropFirst("follow-torrent=".count)))
                if val != "false" && val != "0" { return true }
            } else if opt.hasPrefix("bt-metadata-only=") {
                let val = unquoted(String(opt.dropFirst("bt-metadata-only=".count)))
                if val == "true" || val == "1" { return true }
            }
        }
        return false
    }

    /// 关闭 BT 时过滤会话文件：移除磁力/.torrent 条目及带 BT 选项的条目，保留普通条目并原子落盘。
    static func purgeBtSessionEntries(_ sessionFile: String) -> BtSessionFilterResult {
        guard FileManager.default.fileExists(atPath: sessionFile) else { return .unchanged }
        guard let raw = try? String(contentsOfFile: sessionFile, encoding: .utf8) else { return .failed }
        let lines = raw.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        var kept: [String] = []
        var removed = 0
        var i = 0
        while i < lines.count {
            var block = [lines[i]]
            i += 1
            while i < lines.count && (lines[i].hasPrefix(" ") || lines[i].hasPrefix("\t")) {
                block.append(lines[i])
                i += 1
            }
            let uri = block[0].trimmingCharacters(in: .whitespacesAndNewlines)
            let isBt = (!uri.isEmpty && !uri.hasPrefix("#") && isBtSessionURI(uri))
                || hasBtSessionOption(block.dropFirst())
            if isBt {
                removed += 1
                continue
            }
            kept.append(contentsOf: block)
        }
        guard removed > 0 else { return .unchanged }
        var text = kept.joined(separator: "\n")
        if !text.isEmpty && !text.hasSuffix("\n") { text += "\n" }
        let tmp = sessionFile + ".tmp"
        do {
            try text.write(to: URL(fileURLWithPath: tmp), atomically: true, encoding: .utf8)
            _ = try FileManager.default.replaceItemAt(URL(fileURLWithPath: sessionFile), withItemAt: URL(fileURLWithPath: tmp))
            return .filtered(removed)
        } catch {
            try? FileManager.default.removeItem(atPath: tmp)
            return .failed
        }
    }

    static func replaceSessionWithEmpty(_ sessionFile: String) -> Bool {
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: sessionFile, isDirectory: &isDir), isDir.boolValue {
            return false
        }
        let tmp = sessionFile + ".tmp"
        do {
            try Data().write(to: URL(fileURLWithPath: tmp), options: .atomic)
            _ = try FileManager.default.replaceItemAt(URL(fileURLWithPath: sessionFile), withItemAt: URL(fileURLWithPath: tmp))
            return true
        } catch {
            try? FileManager.default.removeItem(atPath: tmp)
            return false
        }
    }

    /// 轮询等待 RPC 就绪，超时抛错。
    public func waitForReady(client: Aria2RpcClient, timeoutMs: Int = 15000, ct: CancellationToken = CancellationToken()) async throws {
        let start = Date()
        while Date().timeIntervalSince(start) < Double(timeoutMs) / 1000 {
            if ct.isCancellationRequested || Task.isCancelled { throw KokonaError.cancelled }
            if isForceStopped { throw KokonaError.cancelled }
            if !isRunning { throw KokonaError.io("aria2 进程意外退出 (exit=\(exitCode ?? 0))") }
            if await client.ping(ct: ct) { return }
            if ct.isCancellationRequested || Task.isCancelled { throw KokonaError.cancelled }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        throw KokonaError.io("aria2 RPC 在 \(timeoutMs)ms 内未就绪")
    }

    /// 优雅停止：shutdown → 等退出 → 兜底 Kill。
    public func stop(client: Aria2RpcClient?, waitMs: Int = 5000) async {
        guard let p = runningProcess() else {
            cleanupOutputPipes()
            return
        }
        if let client {
            let cts = CancellationToken()
            let timer = Task.detached { () async -> Void in
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                cts.cancel()
            }
            _ = timer
            do {
                try await client.saveSession(ct: cts)
                try await client.shutdown(ct: cts)
            } catch { /* 进程可能已半死，忽略走兜底 */ }
        }
        try? FileManager.default.removeItem(atPath: pidFile)
        let deadline = Date().addingTimeInterval(Double(waitMs) / 1000)
        while Date() < deadline && p.isRunning { try? await Task.sleep(nanoseconds: 100_000_000) }
        if p.isRunning {
            p.terminate()
            log?("aria2 进程被强制终止")
            try? await Task.sleep(nanoseconds: 500_000_000)
            if p.isRunning { kill(p.processIdentifier, SIGKILL) }
        }
        clearProcess()
        cleanupOutputPipes()
        try? FileManager.default.removeItem(atPath: rpcConfigFile)
    }

    private func runningProcess() -> Process? {
        lock.lock(); defer { lock.unlock() }
        guard let p = process, p.isRunning else { return nil }
        return p
    }

    private func clearProcess() {
        lock.lock(); defer { lock.unlock() }
        process = nil
    }

    /// 快速退出用：立即强杀 aria2 进程。
    public func killNow() {
        forceStop()
    }

    func forceStop() {
        lock.lock()
        forceStopped = true
        let p = process
        process = nil
        // 与 start() 的 pid 写入同锁，保证强停后不残留 pid 文件。
        try? FileManager.default.removeItem(atPath: pidFile)
        lock.unlock()
        if let p { Aria2Process.terminate(p) }
        cleanupOutputPipes()
        try? FileManager.default.removeItem(atPath: rpcConfigFile)
    }

    public func dispose() {
        killNow()
    }
}
