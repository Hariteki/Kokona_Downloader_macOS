import Foundation

public struct EngineEvent: Sendable {
    public enum Kind: String, Sendable {
        case taskChanged, taskRemoved, statsUpdated, engineError
    }
    public var kind: Kind
    public var task: DownloadTaskInfo?
    public var stats: GlobalStat?
    public var tasks: [DownloadTaskInfo]?
    public var message: String?
    /// 该任务是否为本会话新建（UI 据此决定是否弹进度小窗）。
    public var isNewTask: Bool

    public init(kind: Kind, task: DownloadTaskInfo? = nil, stats: GlobalStat? = nil,
                tasks: [DownloadTaskInfo]? = nil, message: String? = nil, isNewTask: Bool = false) {
        self.kind = kind
        self.task = task
        self.stats = stats
        self.tasks = tasks
        self.message = message
        self.isNewTask = isNewTask
    }
}

/// 下载引擎门面：任务路由、快照缓存、历史记录、事件流。
public final class DownloadEngine: @unchecked Sendable {
    private let config: EngineConfig
    private let log: (@Sendable (String) -> Void)?
    private let seg: SegmentTaskManager
    private let store: TaskStore?
    private let tombstones: TombstoneStore?
    private let nameResolver: RemoteNameResolver
    private let aria2Process: Aria2Process
    private let aria2Client: Aria2RpcClient
    private let ariaBudget = AriaBudgetWriter()
    private let aria2StateLock = NSLock()
    private var aria2StartedFlag = false
    private var aria2Started: Bool {
        get { aria2StateLock.lock(); defer { aria2StateLock.unlock() }; return aria2StartedFlag }
        set { aria2StateLock.lock(); defer { aria2StateLock.unlock() }; aria2StartedFlag = newValue }
    }
    private var aria2RestartAttempts = 0
    private var nextAria2RestartAt: Date?
    private var aria2RestartInFlight = false
    private var btHashIndex: [String: (gid: String, name: String)] = [:]
    private var pendingMagnetAdds: [String: (magnet: String, taskNumber: Int64, addedAt: Date)] = [:]
    /// 本次运行内 aria2 任务创建时的原始地址（可能带账号密码），只用于同一次运行的重新下载；重启/清空/删除即失效。
    private var aria2OriginalURLs: [String: [String]] = [:]
    private var magnetMetaSince: [String: Date] = [:]
    private var aria2MetaGids: Set<String> = []

    private let lock = NSLock()
    private var latestSnapshot: [DownloadTaskInfo] = []
    private var latestStats: GlobalStat?
    private var latestSnapshotAt: Date = Date.distantPast
    private var aria2CachedTasks: [DownloadTaskInfo] = []
    private var aria2CachedStats: GlobalStat?
    private var snapshotGeneration: Int = 0
    private var history: [String: DownloadTaskInfo] = [:]
    private var historySuppressedUntil: [String: Date] = [:]
    private var newTaskGids: Set<String> = []
    private var lastStates: [String: TaskState] = [:]
    private var lastTaskNumber: Int64 = 0
    private var eventHandlers: [(EngineEvent) -> Void] = []
    private var replayEvents: [EngineEvent] = []
    private var pollWakeRequested = false
    private var pollTask: Task<Void, Never>?
    /// 取消标记被轮询、forceStop/dispose 与提交路径并发读写，单独用锁保护。
    private let pollCancelLock = NSLock()
    private var pollCancelledFlag = false
    private var pollCancelled: Bool {
        get { pollCancelLock.lock(); defer { pollCancelLock.unlock() }; return pollCancelledFlag }
        set { pollCancelLock.lock(); pollCancelledFlag = newValue; pollCancelLock.unlock() }
    }
    private var started = false

    private let runtimeLock = NSLock()
    private var runtimeDefaultDir: String
    private var runtimeDefaultConnections: Int

    private static let maxHistoryRows = 200
    private static let readSnapshotMaxAgeMs = 1200

    public init(config: EngineConfig, store: TaskStore? = nil, tombstones: TombstoneStore? = nil,
                log: (@Sendable (String) -> Void)? = nil) {
        let safeLog: (@Sendable (String) -> Void)? = log.map { LogSanitizer.wrapSink($0) }
        self.config = config
        self.log = safeLog
        self.store = store
        self.tombstones = tombstones
        self.runtimeDefaultDir = config.defaultDownloadDir
        self.runtimeDefaultConnections = TaskParameterLimits.clampConnections(config.defaultConnections, fallback: 8)
        self.nameResolver = RemoteNameResolver(log: safeLog)
        self.aria2Process = Aria2Process(config: config, tombstones: tombstones, log: safeLog)
        self.aria2Client = Aria2RpcClient(port: config.rpcPort, secret: config.rpcSecret, log: safeLog)
        self.seg = SegmentTaskManager(defaultDir: config.defaultDownloadDir,
                                  defaultConnections: config.defaultConnections,
                                  log: safeLog,
                                  maxConcurrent: config.maxConcurrentDownloads,
                                  partsDir: config.segmentPartsDir ?? config.defaultDownloadDir,
                                  http2: config.http2Enabled,
                                  onStarted: { gid in store?.markSegmentStarted(gid) })
        self.seg.setGlobalLimit(bytesPerSecond: max(0, config.globalSpeedLimit))
        if let store {
            if store.recoveryWriteBlocked {
                safeLog?("[store] 无法备份损坏的恢复文件，已暂停任务表写入和断点清理，请检查 tasks.json 和 tasks.json.recovery。")
            } else if store.loadIncomplete {
                safeLog?("[store] 任务表读取不完整，已保留原文件并暂停清理断点。新记录保存在 tasks.json.recovery，修复任务表后会合并。")
            }
            let maxNum = store.all().map { $0.taskNumber }.max() ?? 0
            lastTaskNumber = maxNum
        }
    }

    public func onEvent(_ handler: @escaping (EngineEvent) -> Void) {
        lock.lock()
        let replay: [EngineEvent]
        if eventHandlers.isEmpty {
            replay = replayEvents
            replayEvents.removeAll()
        } else {
            replay = []
        }
        eventHandlers.append(handler)
        lock.unlock()
        for e in replay { handler(e) }
    }

    private func emit(_ event: EngineEvent) {
        lock.lock()
        let handlers = eventHandlers
        if handlers.isEmpty && (event.kind == .taskChanged || event.kind == .taskRemoved) {
            replayEvents.append(event)
            if replayEvents.count > 120 {
                replayEvents.removeFirst(replayEvents.count - 120)
            }
        }
        lock.unlock()
        for h in handlers { h(event) }
    }

    public func isSegmentTask(_ gid: String) -> Bool {
        SegmentTaskManager.isSegmentGid(gid) && seg.contains(gid)
    }

    public func start() async throws {
        guard !started else { return }
        started = true
        try? sweepOrphanParts()
        // BT/磁力靠 aria2；分段引擎路径下也启动它，保持事件链一致。
        do {
            try aria2Process.start()
            try await aria2Process.waitForReady(client: aria2Client, timeoutMs: 15000)
            aria2Started = true
            aria2StateLock.withLock {
                aria2RestartAttempts = 0
                nextAria2RestartAt = nil
            }
            log?("[engine] aria2 已就绪（端口 \(config.rpcPort)）")
        } catch {
            log?("[engine] aria2 启动失败（内置分段引擎路径仍可工作）: \(error.localizedDescription)")
        }
        if let store {
            let canCleanup = store.canSweepOrphanParts && !store.loadIncomplete && !store.recoveryWriteBlocked
            let restored = seg.restore(store.all(), cleanupStaleState: canCleanup)
            if restored > 0 { log?("[seg] 已恢复 \(restored) 个未完成任务（状态：已暂停）") }
        }
        await restoreSeedingTasks()
        await restoreHistoryFromStore()
        pollTask = Task.detached { [weak self] in
            while !(self?.pollCancelled ?? true) {
                guard let self else { return }
                await self.pollOnce()
                if self.pollCancelled { break }
                // 等待间隔可被本地任务变更唤醒，不必空等整个 pollInterval。
                let startedAt = DispatchTime.now().uptimeNanoseconds
                let interval = UInt64(max(20, self.config.pollIntervalMs)) * 1_000_000
                while !self.pollCancelled {
                    if self.consumePollWake() { break }
                    let elapsed = DispatchTime.now().uptimeNanoseconds - startedAt
                    if elapsed >= interval { break }
                    try? await Task.sleep(nanoseconds: 20_000_000)
                }
            }
        }
    }

    private enum Aria2EnsureOutcome {
        case ready
        case deferred
        case failed(Error)
    }

    private enum Aria2RestartClaim {
        case claimed
        case retry
        case deferred
    }

    private enum Aria2CacheUpdate {
        case none
        case tasksOnly([DownloadTaskInfo])
        case tasksAndStats(tasks: [DownloadTaskInfo], stats: GlobalStat)
    }

    private struct PollCommitOutcome {
        var taskChangedEvents: [EngineEvent]
        var taskRemovedEvents: [EngineEvent]
        var finishedUpdates: [DownloadTaskInfo]
        var seedingUpdates: [DownloadTaskInfo]
        var droppedHistoryGids: [String]
    }

    /// 重启退避：首次立即，之后 1s、2s、4s…上限 30s。
    private func aria2BackoffDelay(attempts: Int) -> TimeInterval {
        guard attempts > 0 else { return 0 }
        return min(pow(2.0, Double(attempts - 1)), 30)
    }

    /// 检查 aria2 状态并按退避重启；force 跳过退避。锁内只碰内存状态，启动与等待都在锁外（不持锁 await）。
    private func ensureAria2Started(force: Bool = false) async -> Aria2EnsureOutcome {
        if pollCancelled { return .deferred }
        restartLoop: while true {
            if pollCancelled { return .deferred }
            let started = aria2StateLock.withLock { aria2StartedFlag }
            if started {
                if aria2Process.isRunning { return .ready }
                let exitCode = aria2Process.exitCode.map(String.init) ?? "unknown"
                aria2StateLock.withLock { aria2StartedFlag = false }
                seg.setAriaActive(0)
                log?("[engine] aria2 进程已退出 (exit=\(exitCode))")
            }

            let claim: Aria2RestartClaim = aria2StateLock.withLock {
                if aria2RestartInFlight || aria2StartedFlag { return .retry }
                if !force, let next = nextAria2RestartAt, Date() < next { return .deferred }
                aria2RestartInFlight = true
                return .claimed
            }
            switch claim {
            case .claimed:
                break restartLoop
            case .deferred:
                return .deferred
            case .retry:
                if aria2StateLock.withLock({ aria2RestartInFlight }) {
                    try? await Task.sleep(nanoseconds: 100_000_000)
                }
            }
        }

        // 认领后、启动前再查一次销毁标记：dispose 并发推进时释放认领并放弃本次重启。
        if pollCancelled {
            aria2StateLock.withLock { aria2RestartInFlight = false }
            return .deferred
        }

        do {
            try aria2Process.start()
            try await aria2Process.waitForReady(client: aria2Client, timeoutMs: 15000)
            await ariaBudget.reset()
            aria2StateLock.withLock {
                aria2StartedFlag = true
                aria2RestartAttempts = 0
                nextAria2RestartAt = nil
                aria2RestartInFlight = false
            }
            await syncAriaBudget()
            log?("[engine] aria2 重启成功（端口 \(config.rpcPort)）")
            await restoreSeedingTasks()
            return .ready
        } catch {
            let (attempts, delay): (Int, TimeInterval) = aria2StateLock.withLock {
                aria2RestartAttempts += 1
                let attempts = aria2RestartAttempts
                let delay = aria2BackoffDelay(attempts: attempts)
                nextAria2RestartAt = Date().addingTimeInterval(delay)
                aria2RestartInFlight = false
                return (attempts, delay)
            }
            log?("[engine] aria2 重启失败（第 \(attempts) 次，\(String(format: "%.1f", delay))s 后重试）: \(error.localizedDescription)")
            return .failed(error)
        }
    }

    /// 一轮轮询：合并两个引擎的快照与统计，做状态迁移、发事件、发布快照。
    private func pollOnce() async {
        _ = await ensureAria2Started()
        let genAtRead = snapshotGen()

        var ariaTasks: [DownloadTaskInfo] = []
        var ariaStats = GlobalStat()
        var ariaMetaGidsToRemove: Set<String> = []
        var polledAriaTasks: [DownloadTaskInfo]?
        var polledAriaStats: GlobalStat?
        var pendingStoreMetaAdds: [String: TaskMeta] = [:]
        var pendingNewTaskGids: Set<String> = []
        var pendingAria2Removals: [String] = []
        var pendingAria2RemoveResults: [String] = []
        var pendingPendingMagnetRemovals: Set<String> = []
        var pendingHistoryAdds: [DownloadTaskInfo] = []
        var pendingLogs: [String] = []
        var pendingBtHashIndex: [String: (gid: String, name: String)]?
        if aria2Started {
            do {
                let (active, waiting, stopped) = try await aria2Client.tellAll(ct: CancellationToken())
                if let gstat = try? await aria2Client.getGlobalStat(ct: CancellationToken()) {
                    ariaStats.downloadSpeed = Int64(gstat["downloadSpeed"] as? String ?? "0") ?? 0
                    ariaStats.uploadSpeed = Int64(gstat["uploadSpeed"] as? String ?? "0") ?? 0
                    ariaStats.numActive = Int(gstat["numActive"] as? String ?? "0") ?? 0
                    ariaStats.numWaiting = Int(gstat["numWaiting"] as? String ?? "0") ?? 0
                    ariaStats.numStopped = Int(gstat["numStopped"] as? String ?? "0") ?? 0
                    polledAriaStats = ariaStats
                } else {
                    log?("[engine] aria2 统计轮询失败，沿用上一轮统计")
                }

                var rawAll: [[String: Any]] = []
                rawAll.append(contentsOf: active)
                rawAll.append(contentsOf: waiting)
                rawAll.append(contentsOf: stopped)

                // 磁力两阶段：followedBy 派生真实任务。
                var metaGids: Set<String> = []
                for raw in rawAll {
                    let gid = raw["gid"] as? String ?? ""
                    if let followed = raw["followedBy"] as? [String], !followed.isEmpty {
                        metaGids.insert(gid)
                        let mMeta = store?.getMeta(gid) ?? pendingStoreMetaAdds[gid]
                        let magnet = mMeta?.sourceMagnet ?? mMeta?.urls.first { $0.lowercased().hasPrefix("magnet:") } ?? mMeta?.urls.first ?? ""
                        for fg in followed {
                            if store?.getMeta(fg) == nil && pendingStoreMetaAdds[fg] == nil {
                                let num = mMeta?.taskNumber ?? nextTaskNumber()
                                let ih = (mMeta?.infoHash ?? (raw["infoHash"] as? String))?.lowercased()
                                pendingStoreMetaAdds[fg] = TaskMeta(gid: fg, taskNumber: num,
                                                                    name: mMeta?.name ?? "", urls: mMeta?.urls ?? [],
                                                                    addedAt: mMeta?.addedAt ?? Date(), isBt: true,
                                                                    sourceMagnet: magnet, dir: mMeta?.dir,
                                                                    infoHash: ih)
                                pendingNewTaskGids.insert(fg)
                            }
                        }
                        pendingAria2RemoveResults.append(gid)
                        // 元数据任务已被派生任务取代，从待观察表移除，否则 6 秒后存活校验会误报。
                        pendingPendingMagnetRemovals.insert(gid)
                    }
                }
                ariaMetaGidsToRemove = metaGids

                var idx: [String: (gid: String, name: String)] = [:]
                for raw in rawAll {
                    guard let ih = raw["infoHash"] as? String, !ih.isEmpty else { continue }
                    let st = raw["status"] as? String ?? ""
                    guard st == "active" || st == "waiting" || st == "paused" else { continue }
                    let pathName = ((raw["files"] as? [[String: Any]])?.first?["path"] as? String).map { ($0 as NSString).lastPathComponent }
                    let btName = (raw["bittorrent"] as? [String: Any])?["info"] as? [String: Any]
                    let btInfoName = btName?["name"] as? String
                    let rawGid = raw["gid"] as? String ?? ""
                    let metaName = store?.getMeta(rawGid)?.name ?? pendingStoreMetaAdds[rawGid]?.name
                    let name = pathName ?? btInfoName ?? metaName ?? ""
                    idx[ih.lowercased()] = (raw["gid"] as? String ?? "", name)
                }
                pendingBtHashIndex = idx

                let now = Date()
                let pendingSnapshot = pendingMagnetSnapshot()
                let presentGids = Set(rawAll.compactMap { $0["gid"] as? String })
                for (gid, pending) in pendingSnapshot where !presentGids.contains(gid) && !metaGids.contains(gid) {
                    if now.timeIntervalSince(pending.addedAt) > 6 {
                        pendingPendingMagnetRemovals.insert(gid)
                        pendingLogs.append("[engine] 磁力 \(gid) 被 aria2 静默丢弃（同 infohash 已在注册），标失败")
                    }
                }

                let dupFailGids = Set(rawAll.filter { ($0["status"] as? String ?? "") == "error"
                    && (($0["errorMessage"] as? String ?? "").lowercased().contains("already registered")) }
                    .compactMap { $0["gid"] as? String })
                for g in dupFailGids { pendingAria2RemoveResults.append(g) }

                // 磁力元数据阶段 bittorrent 段存在但 info 为空，不能用 bittorrent == nil 判定。
                let metaStage = rawAll.filter { raw in
                    let st = (raw["status"] as? String ?? "").lowercased()
                    let btInfo = (raw["bittorrent"] as? [String: Any])?["info"] as? [String: Any]
                    return st == "active" && btInfo == nil
                        && !((raw["infoHash"] as? String ?? "").isEmpty)
                }.compactMap { $0["gid"] as? String }
                let timedOutMeta = magnetMetaTimeouts(active: metaStage, now: now)
                for gid in timedOutMeta {
                    let mMeta = store?.getMeta(gid) ?? pendingStoreMetaAdds[gid]
                    var failed = DownloadTaskInfo()
                    failed.gid = gid
                    failed.taskNumber = mMeta?.taskNumber ?? nextTaskNumber()
                    if let m = mMeta?.sourceMagnet, !m.isEmpty {
                        failed.name = magnetDisplayName(m)
                    } else if let n = mMeta?.name, !n.isEmpty {
                        failed.name = n
                    } else {
                        failed.name = "磁力任务"
                    }
                    failed.state = .failed
                    failed.isBt = true
                    failed.dir = mMeta?.dir
                    failed.addedAt = mMeta?.addedAt ?? now
                    failed.finishedAt = now
                    failed.errorMessage = "获取种子元数据超时（2 分钟）：没有找到可连接的 Peer。请确认磁力链接有效，或稍后重试"
                    pendingPendingMagnetRemovals.insert(gid)
                    pendingHistoryAdds.append(failed)
                    ariaTasks.append(failed)
                    pendingAria2Removals.append(gid)
                    pendingAria2RemoveResults.append(gid)
                    pendingLogs.append("[engine] 磁力 \(gid) 元数据超时，已标失败")
                }

                let filtered = rawAll.filter { raw in
                    let gid = raw["gid"] as? String ?? ""
                    return !metaGids.contains(gid) && !dupFailGids.contains(gid) && !timedOutMeta.contains(gid)
                }
                for raw in filtered {
                    let gid = raw["gid"] as? String ?? ""
                    // 派生任务元数据还没落 store，要同时查待提交映射，避免重复分配 taskNumber。
                    let meta = store?.getMeta(gid) ?? pendingStoreMetaAdds[gid]
                    let num = meta?.taskNumber ?? nextTaskNumber()
                    var rawWithBit = raw
                    // bitField 只在 tellStatus 里返回，BT 任务补查一次。
                    if raw["bittorrent"] != nil || raw["infoHash"] != nil {
                        if let st = (try? await aria2Client.tellStatus(gid, ct: CancellationToken())) ?? nil {
                            if let bf = (st["bitfield"] as? String) ?? (st["bitField"] as? String) { rawWithBit["bitField"] = bf }
                            if let np = st["numPieces"] { rawWithBit["numPieces"] = np }
                            if let vl = st["verifiedLength"] { rawWithBit["verifiedLength"] = vl }
                            if let vip = st["verifyIntegrityPending"] { rawWithBit["verifyIntegrityPending"] = vip }
                        }
                    }
                    if let info = toTaskInfo(rawWithBit, gid: gid, number: num) { ariaTasks.append(info) }
                }
                polledAriaTasks = ariaTasks
            } catch {
                log?("[engine] aria2 轮询失败: \(error.localizedDescription)")
            }
        }
        if let freshTasks = polledAriaTasks {
            ariaTasks = freshTasks
            if let freshStats = polledAriaStats {
                ariaStats = freshStats
            } else {
                ariaStats = cachedAria2State().stats ?? GlobalStat()
            }
        } else {
            let cached = cachedAria2State()
            ariaTasks = cached.tasks
            ariaStats = cached.stats ?? GlobalStat()
        }

        let segmentTasks = seg.snapshot()
        var tasks = segmentTasks
        tasks.append(contentsOf: ariaTasks)
        tasks.append(contentsOf: historyRowsNotIn(tasks))

        var stats = GlobalStat()
        stats.downloadSpeed = ariaStats.downloadSpeed + seg.totalSpeed
        stats.uploadSpeed = ariaStats.uploadSpeed
        stats.numActive = ariaStats.numActive + segmentTasks.filter { $0.state == .active }.count
        stats.numWaiting = ariaStats.numWaiting + segmentTasks.filter { $0.state == .waiting }.count
        stats.numStopped = ariaStats.numStopped + segmentTasks.filter { $0.state == .completed || $0.state == .failed }.count

        let ariaCacheUpdate: Aria2CacheUpdate
        if let freshTasks = polledAriaTasks {
            if let freshStats = polledAriaStats {
                ariaCacheUpdate = .tasksAndStats(tasks: freshTasks, stats: freshStats)
            } else {
                ariaCacheUpdate = .tasksOnly(freshTasks)
            }
        } else {
            ariaCacheUpdate = .none
        }

        // 校验 generation 后在同一临界区原子提交，拒绝则零副作用放弃本轮。
        guard let commit = commitPollIfUnchanged(
            genAtRead: genAtRead,
            tasks: tasks,
            stats: stats,
            ariaCache: ariaCacheUpdate,
            ariaMetaGidsToRemove: ariaMetaGidsToRemove,
            pendingNewTaskGids: pendingNewTaskGids,
            pendingPendingMagnetRemovals: pendingPendingMagnetRemovals,
            pendingHistoryAdds: pendingHistoryAdds,
            pendingBtHashIndex: pendingBtHashIndex
        ) else { return }

        for (gid, meta) in pendingStoreMetaAdds { store?.addMeta(gid, meta: meta) }
        for t in commit.finishedUpdates { store?.updateFinished(t) }
        for t in commit.seedingUpdates { store?.updateSeeding(t) }
        if !commit.droppedHistoryGids.isEmpty { _ = store?.removeMany(commit.droppedHistoryGids) }
        if let freshTasks = polledAriaTasks {
            // 仅在新快照成功提交后调整。做种、暂停和历史任务不占下载名额。
            seg.setAriaActive(freshTasks.filter { $0.state == .active }.count)
            captureTorrentMetadata(for: freshTasks)
        }
        for msg in pendingLogs { log?(msg) }
        for event in commit.taskChangedEvents { emit(event) }
        for event in commit.taskRemovedEvents { emit(event) }
        emit(EngineEvent(kind: .statsUpdated, stats: stats, tasks: tasks.map { $0.copy() }))
        for gid in pendingAria2Removals { try? await aria2Client.remove(gid, ct: CancellationToken()) }
        for gid in pendingAria2RemoveResults { try? await aria2Client.removeDownloadResult(gid, ct: CancellationToken()) }
        if polledAriaTasks != nil { await syncAriaBudget() }
    }

    /// 原子提交轮询结果：generation 没变才在同一锁内更新状态与快照，返回锁外副作用清单。
    private func commitPollIfUnchanged(
        genAtRead: Int,
        tasks: [DownloadTaskInfo],
        stats: GlobalStat,
        ariaCache: Aria2CacheUpdate,
        ariaMetaGidsToRemove: Set<String>,
        pendingNewTaskGids: Set<String>,
        pendingPendingMagnetRemovals: Set<String>,
        pendingHistoryAdds: [DownloadTaskInfo],
        pendingBtHashIndex: [String: (gid: String, name: String)]?
    ) -> PollCommitOutcome? {
        var taskChangedEvents: [EngineEvent] = []
        var taskRemovedEvents: [EngineEvent] = []
        var finishedUpdates: [DownloadTaskInfo] = []
        var seedingUpdates: [DownloadTaskInfo] = []
        var droppedHistoryGids: Set<String> = []

        lock.lock()
        guard genAtRead == snapshotGeneration, !pollCancelled else {
            lock.unlock()
            return nil
        }
        if let idx = pendingBtHashIndex { btHashIndex = idx }
        for gid in pendingPendingMagnetRemovals { pendingMagnetAdds.removeValue(forKey: gid) }
        for gid in pendingNewTaskGids {
            newTaskGids.insert(gid)
            historySuppressedUntil.removeValue(forKey: gid)
        }
        for t in pendingHistoryAdds {
            for dropped in rememberHistoryLocked(t) { droppedHistoryGids.insert(dropped) }
        }
        for var t in tasks {
            let prev = lastStates[t.gid]
            if let prev, prev == t.state { continue }
            lastStates[t.gid] = t.state
            if t.state == .completed || t.state == .failed || t.state == .removed {
                let justFinished = prev != nil ? !(prev == .completed || prev == .failed || prev == .removed) : t.finishedAt == nil
                if justFinished { t.finishedAt = Date() }
                finishedUpdates.append(t)
                if t.state == .completed || t.state == .failed {
                    for dropped in rememberHistoryLocked(t) { droppedHistoryGids.insert(dropped) }
                }
            } else if t.state == .seeding {
                seedingUpdates.append(t)
            }
            let isNew = newTaskGids.remove(t.gid) != nil
            taskChangedEvents.append(EngineEvent(kind: .taskChanged, task: t.copy(), isNewTask: isNew))
        }
        for gid in ariaMetaGidsToRemove {
            lastStates.removeValue(forKey: gid)
            var removedInfo = DownloadTaskInfo()
            removedInfo.gid = gid
            removedInfo.state = .removed
            taskRemovedEvents.append(EngineEvent(kind: .taskRemoved, task: removedInfo))
        }
        // 快照与 aria2 缓存同锁提交，保存副本避免调用方拿到同一可变对象。
        latestSnapshot = tasks.map { $0.copy() }
        latestStats = stats
        latestSnapshotAt = Date()
        applyAria2CacheUpdateLocked(ariaCache)
        lock.unlock()

        return PollCommitOutcome(
            taskChangedEvents: taskChangedEvents,
            taskRemovedEvents: taskRemovedEvents,
            finishedUpdates: finishedUpdates,
            seedingUpdates: seedingUpdates,
            droppedHistoryGids: Array(droppedHistoryGids)
        )
    }

    /// 重启恢复：把已完成/失败的任务补回内存历史，排除仍存活的分段引擎任务池与 aria2 活动任务，只留最新 maxHistoryRows 条。
    private func restoreHistoryFromStore() async {
        guard let store else { return }
        var liveGids = Set(seg.snapshot().map { $0.gid })
        if aria2Started, let all = try? await aria2Client.tellAll(ct: CancellationToken()) {
            for raw in all.active + all.waiting {
                if let gid = raw["gid"] as? String, !gid.isEmpty { liveGids.insert(gid) }
            }
            for raw in all.stopped where (raw["status"] as? String ?? "").lowercased() == "paused" {
                if let gid = raw["gid"] as? String, !gid.isEmpty { liveGids.insert(gid) }
            }
        }

        var merged = historySnapshot()
        for meta in store.finished() {
            guard let state = TaskState(rawValue: meta.finalState ?? ""),
                  state == .completed || state == .failed else { continue }
            guard !liveGids.contains(meta.gid) else { continue }
            if merged[meta.gid] != nil { continue }
            merged[meta.gid] = historyRow(from: meta, state: state)
        }
        let ordered = merged.values.sorted {
            ($0.finishedAt ?? Date.distantPast) > ($1.finishedAt ?? Date.distantPast)
        }
        let kept = Array(ordered.prefix(DownloadEngine.maxHistoryRows))
        let dropped = ordered.dropFirst(kept.count).map { $0.gid }

        installRestoredHistory(kept, dropping: dropped)
        if !dropped.isEmpty {
            _ = store.removeMany(dropped)
            store.saveNow()
        }
    }

    private func historySnapshot() -> [String: DownloadTaskInfo] {
        lock.lock(); defer { lock.unlock() }
        return history
    }

    private func installRestoredHistory(_ kept: [DownloadTaskInfo], dropping dropped: [String]) {
        lock.lock(); defer { lock.unlock() }
        for gid in dropped {
            history.removeValue(forKey: gid)
            lastStates.removeValue(forKey: gid)
        }
        for row in kept {
            if history[row.gid] == nil { history[row.gid] = row }
            // 预填 lastStates，避免首轮轮询把恢复的历史行误判成状态迁移。
            if lastStates[row.gid] == nil { lastStates[row.gid] = row.state }
        }
    }

    private func historyRow(from meta: TaskMeta, state: TaskState) -> DownloadTaskInfo {
        let row = DownloadTaskInfo()
        row.gid = meta.gid
        row.taskNumber = meta.taskNumber
        row.name = meta.name
        row.dir = meta.dir
        row.filePath = meta.filePath
        row.urls = meta.urls
        row.referer = meta.referer
        row.state = state
        row.totalLength = meta.totalLength
        row.completedLength = meta.completedLength
        row.errorCode = meta.errorCode
        row.errorMessage = meta.errorMessage
        row.speedLimit = max(0, meta.speedLimit ?? 0)
        row.addedAt = meta.addedAt
        row.finishedAt = meta.finishedAt
        row.isBt = meta.isBt
        row.infoHash = meta.infoHash
        return row
    }

    private func rememberHistory(_ t: DownloadTaskInfo) {
        lock.lock()
        let dropped = rememberHistoryLocked(t)
        lock.unlock()
        if !dropped.isEmpty { _ = store?.removeMany(dropped) }
    }

    /// 锁内写入历史并返回被裁掉的 gid；store 清理由调用方解锁后做，避免持引擎锁访问 store。
    private func rememberHistoryLocked(_ t: DownloadTaskInfo) -> [String] {
        if let until = historySuppressedUntil[t.gid], Date() < until { return [] }
        var snapshot = DownloadTaskInfo()
        snapshot.gid = t.gid
        snapshot.taskNumber = t.taskNumber
        snapshot.name = t.name
        snapshot.dir = t.dir
        snapshot.filePath = t.filePath
        snapshot.urls = t.urls
        snapshot.referer = t.referer
        snapshot.state = t.state
        snapshot.totalLength = t.totalLength
        snapshot.completedLength = t.completedLength
        snapshot.downloadSpeed = 0
        snapshot.errorCode = t.errorCode
        snapshot.errorMessage = t.errorMessage
        snapshot.addedAt = t.addedAt
        snapshot.finishedAt = t.finishedAt
        snapshot.isBt = t.isBt
        history[t.gid] = snapshot
        guard history.count > DownloadEngine.maxHistoryRows else { return [] }
        let drop = history.values.sorted { ($0.finishedAt ?? Date.distantPast) < ($1.finishedAt ?? Date.distantPast) }
            .prefix(history.count - DownloadEngine.maxHistoryRows)
        for d in drop { history.removeValue(forKey: d.gid) }
        return drop.map { $0.gid }
    }

    private func suppressHistory(_ gid: String) {
        lock.lock()
        historySuppressedUntil[gid] = Date().addingTimeInterval(10)
        lock.unlock()
    }

    /// 只把快照标记为失效，保留 aria2 缓存供回退；删任务时缓存的剔除也要在同一临界区完成。
    private func invalidateSnapshot(dropAria2Gid: String? = nil, clearAria2Cache: Bool = false) {
        lock.lock(); defer { lock.unlock() }
        snapshotGeneration += 1
        latestSnapshotAt = Date.distantPast
        pollWakeRequested = true
        if clearAria2Cache {
            aria2CachedTasks = []
            aria2CachedStats = nil
        } else if let gid = dropAria2Gid {
            dropAria2CachedTaskLocked(gid)
        }
    }

    /// 锁内从 aria2 缓存剔除单个任务并重算计数；速度无法按任务拆分，直接清零。
    private func dropAria2CachedTaskLocked(_ gid: String) {
        let before = aria2CachedTasks.count
        aria2CachedTasks.removeAll { $0.gid == gid }
        guard aria2CachedTasks.count != before, var stats = aria2CachedStats else { return }
        let counts = ariaTaskStateCounts(aria2CachedTasks)
        stats.numActive = counts.active
        stats.numWaiting = counts.waiting
        stats.numStopped = counts.stopped
        stats.downloadSpeed = 0
        stats.uploadSpeed = 0
        aria2CachedStats = stats
    }

    private func ariaTaskStateCounts(_ tasks: [DownloadTaskInfo]) -> (active: Int, waiting: Int, stopped: Int) {
        var active = 0, waiting = 0, stopped = 0
        for t in tasks {
            switch t.state {
            case .active, .seeding: active += 1
            case .waiting, .paused: waiting += 1
            case .completed, .failed, .removed: stopped += 1
            }
        }
        return (active, waiting, stopped)
    }

    private func applyAria2CacheUpdateLocked(_ update: Aria2CacheUpdate) {
        switch update {
        case .none:
            break
        case .tasksOnly(let freshTasks):
            aria2CachedTasks = freshTasks.map { $0.copy() }
            var stats = aria2CachedStats ?? GlobalStat()
            let counts = ariaTaskStateCounts(freshTasks)
            stats.numActive = counts.active
            stats.numWaiting = counts.waiting
            stats.numStopped = counts.stopped
            if counts.active == 0 {
                stats.downloadSpeed = 0
                stats.uploadSpeed = 0
            }
            aria2CachedStats = stats
        case .tasksAndStats(let freshTasks, let freshStats):
            aria2CachedTasks = freshTasks.map { $0.copy() }
            aria2CachedStats = freshStats
        }
    }

    private func cachedAria2State() -> (tasks: [DownloadTaskInfo], stats: GlobalStat?) {
        lock.lock(); defer { lock.unlock() }
        return (aria2CachedTasks.map { $0.copy() }, aria2CachedStats)
    }

    private func cachedAria2Task(_ gid: String) -> DownloadTaskInfo? {
        lock.lock(); defer { lock.unlock() }
        return aria2CachedTasks.first { $0.gid == gid }?.copy()
    }

    private func consumePollWake() -> Bool {
        lock.lock(); defer { lock.unlock() }
        let wake = pollWakeRequested
        pollWakeRequested = false
        return wake
    }

    internal var pendingReplayEventCount: Int {
        lock.lock(); defer { lock.unlock() }
        return replayEvents.count
    }

    // MARK: - 任务编号

    private func nextTaskNumber() -> Int64 {
        lock.lock()
        let f = DateFormatter()
        f.dateFormat = "yyyyMMddHHmmssSSS"
        f.locale = Locale(identifier: "en_US_POSIX")
        let ts = Int64(f.string(from: Date())) ?? 0
        let candidate = ts > lastTaskNumber ? ts : lastTaskNumber + 1
        lastTaskNumber = candidate
        lock.unlock()
        return candidate
    }

    // MARK: - 文件名辅助

    private func applyUniqueFileName(_ req: NewTaskRequest) -> NewTaskRequest {
        guard !req.urls.contains(where: { $0.lowercased().hasPrefix("magnet:") }) else { return req }
        guard let fileName = req.fileName, !fileName.trimmingCharacters(in: .whitespaces).isEmpty else { return req }
        let dir = req.directory ?? currentDefaultDir()
        let target = dir + "/" + fileName
        if !FileManager.default.fileExists(atPath: target) { return req }
        let stem = (fileName as NSString).deletingPathExtension
        let ext = (fileName as NSString).pathExtension
        var unique: String?
        for i in 1..<1000 {
            let candidate = stem + " (\(i))" + (ext.isEmpty ? "" : "." + ext)
            if !FileManager.default.fileExists(atPath: dir + "/" + candidate) { unique = candidate; break }
        }
        let finalName = unique ?? (stem + " (\(DownloadEngine.timestamp()))" + (ext.isEmpty ? "" : "." + ext))
        log?("目标文件已存在，自动重命名: \(fileName) → \(finalName)")
        var copy = req
        copy.fileName = finalName
        copy.fileNameIsExplicit = req.fileNameIsExplicit
        return copy
    }

    private static func timestamp() -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMddHHmmssSSS"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f.string(from: Date())
    }

    /// 剔除只是复述 URL 末段的伪文件名，交给下载器按响应头/重定向重新解析。
    private func dropUrlDerivedFileName(_ req: NewTaskRequest) -> NewTaskRequest {
        guard let fileName = req.fileName, !fileName.trimmingCharacters(in: .whitespaces).isEmpty else { return req }
        guard FileNameResolver.isURLPathDerived(fileName, urls: req.urls) else { return req }
        // 用户显式指定且与 URL 末段同名的文件名要保留，只丢非显式来源或临时端点名。
        if req.fileNameIsExplicit && !FileNameResolver.isTemporaryName(fileName, urls: req.urls) {
            return req
        }
        log?("忽略 URL 末段派生的伪文件名「\(fileName)」，交由服务端/重定向解析")
        var copy = req
        copy.fileName = nil
        copy.fileNameIsExplicit = false
        return copy
    }

    private func currentDefaultDir() -> String {
        runtimeLock.lock(); defer { runtimeLock.unlock() }
        return runtimeDefaultDir
    }

    private func currentDefaultConnections() -> Int {
        runtimeLock.lock(); defer { runtimeLock.unlock() }
        return runtimeDefaultConnections
    }

    private func withRuntimeDefaults(_ req: NewTaskRequest) -> NewTaskRequest {
        var copy = req
        if copy.directory == nil || (copy.directory ?? "").trimmingCharacters(in: .whitespaces).isEmpty {
            copy.directory = currentDefaultDir()
        }
        copy.connections = TaskParameterLimits.clampConnections(copy.connections, fallback: currentDefaultConnections())
        if copy.speedLimit < 0 { copy.speedLimit = 0 }
        return copy
    }

    private func withPreresolvedFileName(_ req: NewTaskRequest, ct: CancellationToken) async -> NewTaskRequest {
        guard let url = req.urls.first(where: { !$0.lowercased().hasPrefix("magnet:") }) else { return req }
        guard RemoteNameResolver.shouldPreresolve(url: url, explicitFileName: req.fileName) else { return req }
        let name = await nameResolver.resolve(url: url, referer: req.referer, headers: req.headers, ct: ct)
        guard let name, !name.isEmpty else { return req }
        log?("预解析得到文件名「\(name)」，将作为 out 下发")
        return req.withResolvedFileName(name)
    }

    // MARK: - 任务添加

    public func addTask(_ req: NewTaskRequest, ct: CancellationToken = CancellationToken()) async throws -> DownloadTaskInfo {
        let isMagnet = req.urls.contains { $0.lowercased().hasPrefix("magnet:") }
        if config.useSegmentProtocol, !isMagnet, let first = req.urls.first, SegmentTaskManager.handles(first) {
            var r = req
            // 顺序必须是先剔伪名、再预解析、最后去重；否则会把临时端点名固化成 xxx (1) 导致识别不了。
            r = dropUrlDerivedFileName(r)
            r = await withPreresolvedFileName(r, ct: ct)
            r = applyUniqueFileName(r)
            r = withRuntimeDefaults(r)
            let number = nextTaskNumber()
            let gid = "seg-\(number)"
            let task = seg.add(gid, taskNumber: number, req: r)
            markNewTask(gid)
            tombstones?.unmark(r.urls, r.directory ?? currentDefaultDir())
            var meta = TaskMeta(gid: gid, taskNumber: number, name: task.name,
                                urls: r.urls, referer: r.referer, headers: r.headers,
                                addedAt: task.addedAt, isBt: false, dir: task.dir,
                                speedLimit: r.speedLimit)
            meta.awaitingFirstStart = seg.awaitingFirstStart(gid) ? true : nil
            meta.segmentConnections = r.connections
            meta.segmentAllowOverwriteExisting = r.allowOverwriteExisting
            store?.addMeta(gid, meta: meta)
            // 队列可能在检查后、写入元数据前补位，补清启动标记。
            if meta.awaitingFirstStart == true && !seg.awaitingFirstStart(gid) {
                store?.markSegmentStarted(gid)
            }
            log?("[seg] 接管下载 \(LogSanitizer.redactURL(r.urls.first ?? "")) → \(gid) (taskNumber=\(number))")
            invalidateSnapshot()
            return task
        }
        if isMagnet {
            for u in req.urls where u.lowercased().hasPrefix("magnet:") {
                guard BtHashUtil.fromMagnet(u) != nil else {
                    throw KokonaError.io("无效的磁力链接")
                }
            }
            guard config.btEnabled else {
                throw KokonaError.io("BitTorrent 功能已在设置中关闭，无法添加磁力任务")
            }
            let magnet = req.urls.first { $0.lowercased().hasPrefix("magnet:") } ?? ""
            let magnetHash = BtHashUtil.fromMagnet(magnet)?.lowercased()
            if let hash = magnetHash, let existing = existingBtHashIndex(hash) {
                throw DuplicateTaskError("任务\"\(existing.name)\"已存在（同一种子正在下载或做种中），无需重复添加",
                                         existingGid: existing.gid)
            }
            var r = req
            r.fileName = nil
            r.connections = 0
            r = withRuntimeDefaults(r)
            var magnetOpts = btSeedOptions()
            // 把磁力元数据另存为 .torrent，供重启后直接挂载做种。
            magnetOpts["bt-save-metadata"] = "true"
            r.extraOptions = magnetOpts
            let number = nextTaskNumber()
            let gid = try await addUriWithGuard(r, ct: ct)
            log?("addUri 成功 gid=\(gid) 编号=\(number) 磁力=true")
            tombstones?.unmark(r.urls, r.directory ?? currentDefaultDir())
            store?.addMeta(gid, meta: TaskMeta(gid: gid, taskNumber: number, name: r.fileName ?? "",
                                              urls: r.urls, referer: r.referer, addedAt: Date(), isBt: true,
                                              sourceMagnet: magnet, dir: r.directory ?? currentDefaultDir(),
                                              infoHash: magnetHash))
            addPendingMagnet(gid, magnet: magnet, taskNumber: number)
            invalidateSnapshot()
            let status = (try? await aria2Client.tellStatus(gid, ct: ct)) ?? nil
            if let status, let info = toTaskInfo(status, gid: gid, number: number) { return info }
            var fallback = DownloadTaskInfo()
            fallback.gid = gid; fallback.taskNumber = number; fallback.name = magnet; fallback.isBt = true
            return fallback
        }
        var r = req
        r = dropUrlDerivedFileName(r)
        r = await withPreresolvedFileName(r, ct: ct)
        r = applyUniqueFileName(r)
        r = withRuntimeDefaults(r)
        let number = nextTaskNumber()
        let gid = try await addUriWithGuard(r, ct: ct)
        log?("addUri 成功 gid=\(gid) 编号=\(number)")
        rememberOriginalURLs(r.urls, for: gid)
        markNewTask(gid)
        tombstones?.unmark(r.urls, r.directory ?? currentDefaultDir())
        store?.addMeta(gid, meta: TaskMeta(gid: gid, taskNumber: number,
                                          name: r.fileName ?? guessFileNameFromUrl(r.urls.first) ?? "",
                                          urls: r.urls, referer: r.referer, addedAt: Date(), isBt: false,
                                          dir: r.directory ?? currentDefaultDir()))
        invalidateSnapshot()
        let status = (try? await aria2Client.tellStatus(gid, ct: ct)) ?? nil
        if let status, let info = toTaskInfo(status, gid: gid, number: number) { return info }
        var fallback = DownloadTaskInfo()
        fallback.gid = gid; fallback.taskNumber = number
        fallback.name = r.fileName ?? r.urls.first.map { URLUserInfo.strippingCredentials($0) } ?? ""
        return fallback
    }

    public func addTorrent(_ torrentData: Data, req: NewTaskRequest, ct: CancellationToken = CancellationToken()) async throws -> DownloadTaskInfo {
        guard config.btEnabled else {
            throw KokonaError.io("BitTorrent 功能已在设置中关闭，无法添加种子任务")
        }
        let torrentHash = BtHashUtil.fromTorrent(torrentData)?.lowercased()
        if let hash = torrentHash, let existing = existingBtHashIndex(hash) {
            throw DuplicateTaskError("任务\"\(existing.name)\"已存在（同一种子正在下载或做种中），无需重复添加",
                                     existingGid: existing.gid)
        }
        var r = req
        r.fileName = nil
        r = withRuntimeDefaults(r)
        r.extraOptions = btSeedOptions()
        if let hash = torrentHash { saveCachedTorrent(torrentData, infoHash: hash) }
        let base64 = torrentData.base64EncodedString()
        let number = nextTaskNumber()
        let gid = try await addTorrentWithGuard(base64, r, ct: ct)
        log?("addTorrent 成功 gid=\(gid) 编号=\(number)")
        markNewTask(gid)
        tombstones?.unmark(r.urls, r.directory ?? currentDefaultDir())
        store?.addMeta(gid, meta: TaskMeta(gid: gid, taskNumber: number, name: r.fileName ?? "",
                                          urls: r.urls, referer: r.referer, addedAt: Date(), isBt: true,
                                          dir: r.directory ?? currentDefaultDir(), infoHash: torrentHash))
        invalidateSnapshot()
        let status = (try? await aria2Client.tellStatus(gid, ct: ct)) ?? nil
        if let status, let info = toTaskInfo(status, gid: gid, number: number) { return info }
        var fallback = DownloadTaskInfo()
        fallback.gid = gid; fallback.taskNumber = number; fallback.name = r.urls.first ?? ""; fallback.isBt = true
        return fallback
    }

    public func addTasks(_ requests: [NewTaskRequest], ct: CancellationToken = CancellationToken()) async throws -> [DownloadTaskInfo] {
        var out: [DownloadTaskInfo] = []
        for r in requests { out.append(try await addTask(r, ct: ct)) }
        return out
    }

    // MARK: - 查询

    public func getAllTasks() async -> [DownloadTaskInfo] {
        let snap = freshSnapshot()
        if !snap.isEmpty { return orderTasks(snap) }
        var tasks = seg.snapshot()
        var seen = Set(tasks.map { $0.gid })
        // 回退：合并最近的 aria2 缓存，分段引擎任务优先并按 gid 去重。
        for t in cachedAria2State().tasks where !seen.contains(t.gid) {
            tasks.append(t)
            seen.insert(t.gid)
        }
        tasks.append(contentsOf: historyRowsNotIn(tasks))
        return orderTasks(tasks)
    }

    private func freshSnapshot() -> [DownloadTaskInfo] {
        lock.lock(); defer { lock.unlock() }
        let fresh = latestSnapshotAt.timeIntervalSinceNow > -Double(DownloadEngine.readSnapshotMaxAgeMs) / 1000
        return fresh ? latestSnapshot.map { $0.copy() } : []
    }

    private func historyRowsNotIn(_ live: [DownloadTaskInfo]) -> [DownloadTaskInfo] {
        lock.lock(); defer { lock.unlock() }
        let liveIds = Set(live.map { $0.gid })
        return history.values.filter { !liveIds.contains($0.gid) }.map { $0.copy() }
    }

    private func orderTasks(_ all: [DownloadTaskInfo]) -> [DownloadTaskInfo] {
        all.sorted { a, b in
            let aTerminal = a.state == .completed || a.state == .failed
            let bTerminal = b.state == .completed || b.state == .failed
            if aTerminal != bTerminal { return aTerminal ? true : false }
            return a.addedAt > b.addedAt
        }
    }

    public func getGlobalStat() async -> GlobalStat {
        if let cached = freshStats() { return cached }
        let segmentTasks = seg.snapshot()
        let ariaStats = cachedAria2State().stats ?? GlobalStat()
        var stat = GlobalStat()
        stat.downloadSpeed = ariaStats.downloadSpeed + seg.totalSpeed
        stat.uploadSpeed = ariaStats.uploadSpeed
        stat.numActive = ariaStats.numActive + segmentTasks.filter { $0.state == .active }.count
        stat.numWaiting = ariaStats.numWaiting + segmentTasks.filter { $0.state == .waiting }.count
        stat.numStopped = ariaStats.numStopped
            + segmentTasks.filter { $0.state == .completed || $0.state == .failed }.count
        return stat
    }

    private func freshStats() -> GlobalStat? {
        lock.lock(); defer { lock.unlock() }
        let fresh = latestSnapshotAt.timeIntervalSinceNow > -Double(DownloadEngine.readSnapshotMaxAgeMs) / 1000
        return fresh ? latestStats : nil
    }

    public func getTask(_ gid: String) async -> DownloadTaskInfo? {
        if SegmentTaskManager.isSegmentGid(gid) {
            if let live = seg.get(gid) { return live }
            let snap = freshSnapshot()
            if let t = snap.first(where: { $0.gid == gid }) { return t }
            return historyRow(gid)
        }
        let snap = freshSnapshot()
        if let t = snap.first(where: { $0.gid == gid }) { return t }
        if let t = cachedAria2Task(gid) { return t }
        return historyRow(gid)
    }

    private func historyRow(_ gid: String) -> DownloadTaskInfo? {
        lock.lock(); defer { lock.unlock() }
        return history[gid]?.copy()
    }

    // MARK: - 任务操作

    public func pause(_ gid: String) async throws {
        if SegmentTaskManager.isSegmentGid(gid) {
            guard seg.contains(gid) else { throw KokonaError.io("任务 \(gid) 不存在") }
            seg.pause(gid)
            invalidateSnapshot()
            return
        }
        guard !gid.isEmpty else { throw KokonaError.io("任务 \(gid) 不存在") }
        try await aria2Client.pause(gid, ct: CancellationToken())
        invalidateSnapshot()
    }

    public func resume(_ gid: String) async throws {
        if SegmentTaskManager.isSegmentGid(gid) {
            guard seg.contains(gid) else { throw KokonaError.io("任务 \(gid) 不存在") }
            let info = seg.get(gid)
            // 同一次运行里继续任务沿用创建时的原始地址（可能带账号密码）；重启后只剩脱敏地址（不保存登录状态）
            let urls = seg.originalURLs(for: gid) ?? info?.urls ?? []
            // 旧任务可能把临时端点名固化成了任务名，恢复时按临时名处理，交给下载器重新解析。
            let rawName = info?.name
            let fileName = rawName.flatMap { FileNameResolver.isTemporaryName($0, urls: urls) ? nil : $0 }
            let req = NewTaskRequest(urls: urls, directory: info?.dir, fileName: fileName)
            let accepted = await seg.resume(gid, req: req)
            invalidateSnapshot()
            if !accepted { throw KokonaError.io("任务当前无法继续，请刷新任务状态") }
            return
        }
        guard !gid.isEmpty else { throw KokonaError.io("任务 \(gid) 不存在") }
        try await aria2Client.unpause(gid, ct: CancellationToken())
        invalidateSnapshot()
    }

    public func pauseAll() async -> Int {
        let n = seg.pauseAll()
        if n > 0 { log?("[seg] 全部暂停：\(n) 个任务已暂停") }
        if aria2Started { try? await aria2Client.pauseAll(ct: CancellationToken()) }
        invalidateSnapshot()
        return n
    }

    public func resumeAll() async -> Int {
        let n = await seg.resumeAll()
        if aria2Started { try? await aria2Client.unpauseAll(ct: CancellationToken()) }
        invalidateSnapshot()
        return n
    }

    public func remove(_ gid: String, deleteFile: Bool = false) async throws -> Bool {
        if SegmentTaskManager.isSegmentGid(gid) {
            let inPool = seg.remove(gid, deleteFile: deleteFile)
            let meta = store?.getMeta(gid)
            let inHistory = historyRow(gid) != nil
            if !inPool && meta == nil && !inHistory { throw KokonaError.io("任务 \(gid) 不存在") }
            if deleteFile && !inPool {
                // 只有已完成任务的 filePath 才确定是本任务创建的文件；失败/暂停的只是期望路径，删了会误伤同名文件。
                let row = historyRow(gid)
                let finalState = row?.state ?? TaskState(rawValue: meta?.finalState ?? "")
                if finalState == .completed {
                    let path = meta?.filePath ?? row?.filePath
                    if let path, !path.isEmpty { try? FileManager.default.removeItem(atPath: path) }
                }
            }
            suppressHistory(gid)
            store?.removeMeta(gid)
            forgetTask(gid)
            invalidateSnapshot()
            return true
        }
        let meta = store?.getMeta(gid)
        let status = (try? await aria2Client.tellStatus(gid, ct: CancellationToken())) ?? nil
        // 登记删除墓碑：会话文件每 10 秒才落盘，已删任务可能残留并在重启后复活。
        var tombUrls: [String] = []
        if let status {
            if let files = status["files"] as? [[String: Any]] {
                for f in files {
                    if let uris = f["uris"] as? [[String: Any]] {
                        tombUrls.append(contentsOf: uris.compactMap { $0["uri"] as? String }.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty })
                    }
                }
            }
        }
        if let meta { tombUrls.append(contentsOf: meta.urls.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) }
        if let sm = meta?.sourceMagnet { tombUrls.append(sm) }
        if !tombUrls.isEmpty {
            tombstones?.mark(tombUrls, status?["dir"] as? String ?? meta?.dir ?? currentDefaultDir())
        }
        let st = status?["status"] as? String ?? ""
        if st == "active" || st == "waiting" || st == "paused" {
            try? await aria2Client.remove(gid, ct: CancellationToken())
            // aria2.remove 只把任务转入 stopped，还要 removeDownloadResult，稍等重试。
            for _ in 0..<6 {
                try? await Task.sleep(nanoseconds: 250_000_000)
                do { try await aria2Client.removeDownloadResult(gid, ct: CancellationToken()); break }
                catch { continue }
            }
        } else {
            try? await aria2Client.removeDownloadResult(gid, ct: CancellationToken())
        }
        if deleteFile {
            var paths: [String] = []
            if let status, let files = status["files"] as? [[String: Any]] {
                paths = files.compactMap { $0["path"] as? String }.filter { !$0.isEmpty }
            }
            if paths.isEmpty, let fp = meta?.filePath, !fp.isEmpty { paths = [fp] }
            for p in paths where FileManager.default.fileExists(atPath: p) {
                try? FileManager.default.removeItem(atPath: p)
            }
        }
        if let ih = (meta?.infoHash ?? (status?["infoHash"] as? String))?.lowercased(), !ih.isEmpty {
            dropBtHashIndex(ih)
            // aria2 内部按 infohash 注册，残留注册会让重下直接失败，需清掉结果。
            try? await aria2Client.purgeDownloadResult(ct: CancellationToken())
        }
        suppressHistory(gid)
        store?.removeMeta(gid)
        if let h = meta?.infoHash?.lowercased(), !h.isEmpty {
            let stillUsed = (store?.all().contains { $0.infoHash?.lowercased() == h }) ?? false
            if !stillUsed { try? FileManager.default.removeItem(atPath: cachedTorrentPath(h)) }
        }
        forgetTask(gid)
        invalidateSnapshot(dropAria2Gid: gid)
        return true
    }

    public func clearAll() async -> Int {
        let tasks = await getAllTasks()
        var gids = Set(tasks.map { $0.gid })
        if let store { for m in store.all() { gids.insert(m.gid) } }
        gids.formUnion(historyKeys())
        if gids.isEmpty { return 0 }
        var btHashes: Set<String> = []
        for t in tasks where t.isBt {
            if let h = t.infoHash?.lowercased(), !h.isEmpty { btHashes.insert(h) }
        }
        if let store {
            for m in store.all() where gids.contains(m.gid) {
                if let h = m.infoHash?.lowercased(), !h.isEmpty { btHashes.insert(h) }
            }
        }
        for gid in gids { suppressHistory(gid) }
        for gid in gids where SegmentTaskManager.isSegmentGid(gid) { _ = seg.remove(gid, deleteFile: false) }
        var tombEntries: [(urls: [String], dir: String?)] = []
        for t in tasks where !SegmentTaskManager.isSegmentGid(t.gid) && !t.urls.isEmpty {
            tombEntries.append((urls: t.urls, dir: t.dir ?? currentDefaultDir()))
        }
        if let store {
            for m in store.all() where !m.urls.isEmpty {
                tombEntries.append((urls: m.urls, dir: m.dir ?? currentDefaultDir()))
            }
        }
        if !tombEntries.isEmpty { tombstones?.markMany(tombEntries) }
        let ariaGids = gids.filter { !SegmentTaskManager.isSegmentGid($0) }
        if !ariaGids.isEmpty && aria2Started {
            for gid in ariaGids {
                try? await aria2Client.remove(gid, ct: CancellationToken())
            }
            try? await aria2Client.purgeDownloadResult(ct: CancellationToken())
        }
        store?.removeMany(Array(gids))
        for h in btHashes { try? FileManager.default.removeItem(atPath: cachedTorrentPath(h)) }
        forgetTasks(gids)
        clearTrackingState()
        invalidateSnapshot(clearAria2Cache: true)
        log?("[engine] 已清除任务列表：\(gids.count) 条（未删除文件）")
        return gids.count
    }

    public func redownload(_ gid: String) async throws -> DownloadTaskInfo {
        let info = await getTask(gid)
        guard let info else { throw KokonaError.io("任务 \(gid) 不存在") }
        if info.state == .active || info.state == .waiting || info.state == .seeding {
            throw KokonaError.io("任务尚未结束（下载中/排队/做种），无法重新下载；请等待完成或先移除该任务")
        }
        // 同一次运行里的任务仍可用带账号密码的原始地址重新下载；重启/清空后的任务和历史只剩脱敏地址
        let urls: [String]
        if SegmentTaskManager.isSegmentGid(gid) {
            urls = seg.originalURLs(for: gid) ?? info.urls
        } else {
            urls = rememberedOriginalURLs(for: gid) ?? info.urls
        }
        guard !urls.isEmpty else { throw KokonaError.io("任务没有可用的下载链接") }
        let cleanedName = stripPartialSuffix(info.name)
        let fileName = cleanedName.flatMap { FileNameResolver.isTemporaryName($0, urls: urls) ? nil : $0 }
        let req = NewTaskRequest(urls: urls, directory: info.dir,
                                 fileName: fileName,
                                 connections: info.split > 0 ? info.split : currentDefaultConnections(),
                                 speedLimit: info.speedLimit, referer: info.referer)
        return try await addTask(req)
    }

    private func stripPartialSuffix(_ name: String?) -> String? {
        guard let name, let idx = name.range(of: ".partial")?.lowerBound else { return name }
        let suffix = name[name.index(idx, offsetBy: 8)...]
        if suffix.isEmpty || (suffix.first == "." && suffix.dropFirst().allSatisfy { $0.isNumber }) {
            return String(name[..<idx])
        }
        return name
    }

    public func findActiveDuplicates(_ urls: [String]) async -> [DownloadTaskInfo] {
        let all = await getAllTasks()
        let active = all.filter { $0.state == .active || $0.state == .waiting || $0.state == .paused || $0.state == .seeding }
        // 任务信息里是脱敏地址、请求里可能带账号密码：比较时忽略账号密码，避免同一个地址漏判重复
        let targets = urls.map { URLUserInfo.strippingCredentials($0).lowercased() }
        var out: [DownloadTaskInfo] = []
        for t in active where t.urls.contains(where: { taskURL in
            targets.contains(URLUserInfo.strippingCredentials(taskURL).lowercased())
        }) { out.append(t) }
        return out
    }

    // MARK: - 设置热更新

    private func syncAriaBudget() async {
        guard aria2Started, !pollCancelled else { return }
        await ariaBudget.sync(seg, client: aria2Client)
    }

    public func setGlobalSpeedLimit(_ bytesPerSecond: Int64) async {
        seg.setGlobalLimit(bytesPerSecond: bytesPerSecond)
        await syncAriaBudget()
        invalidateSnapshot()
    }

    public func currentSpeedLimit(for gid: String) -> Int64? {
        if SegmentTaskManager.isSegmentGid(gid) { return seg.currentLimit(for: gid) }
        return nil
    }

    public func setTaskLimit(_ gid: String, bytesPerSecond: Int64) async {
        let limit = max(0, bytesPerSecond)
        store?.updateSpeedLimit(gid, limit)
        if SegmentTaskManager.isSegmentGid(gid) { seg.setTaskLimit(gid, bytesPerSecond: limit); invalidateSnapshot(); return }
        if aria2Started {
            try? await aria2Client.changeOption(
                gid, options: ["max-download-limit": limit > 0 ? String(limit) : "0"], ct: CancellationToken())
            invalidateSnapshot()
        }
    }

    public func updateRuntimeDefaults(defaultDownloadDir: String? = nil, connections: Int? = nil, maxConcurrent: Int? = nil) {
        var newDir: String?
        var newConnections: Int?
        runtimeLock.lock()
        if let raw = defaultDownloadDir?.trimmingCharacters(in: .whitespaces), !raw.isEmpty, raw != runtimeDefaultDir {
            runtimeDefaultDir = raw
            newDir = raw
        }
        if let c = connections, c > 0 {
            let clamped = TaskParameterLimits.clampConnections(c, fallback: runtimeDefaultConnections)
            if clamped != runtimeDefaultConnections {
                runtimeDefaultConnections = clamped
                newConnections = clamped
            }
        }
        runtimeLock.unlock()
        if let newDir {
            do {
                try FileManager.default.createDirectory(atPath: newDir, withIntermediateDirectories: true)
                log?("默认下载目录已热更新为 \(newDir)（后续新任务生效，已存在的任务保持原目录）")
            } catch {
                log?("默认下载目录热更新失败（保持原目录）: \(error.localizedDescription)")
            }
        }
        if let newConnections { log?("默认线程数已热更新为 \(newConnections)") }
        if newDir != nil || newConnections != nil {
            seg.updateDefaults(dir: newDir, connections: newConnections)
        }
        if let maxConcurrent {
            seg.setMaxConcurrent(maxConcurrent)
            Task { await self.syncAriaBudget() }
        }
        invalidateSnapshot()
    }

    public func setBtTrackers(_ trackers: String?) async {
        guard aria2Started else { return }
        var opts: [String: Any] = [:]
        opts["bt-tracker"] = trackers ?? ""
        try? await aria2Client.changeGlobalOption(opts, ct: CancellationToken())
    }

    public func setMaxConcurrent(_ value: Int) async {
        seg.setMaxConcurrent(value)
        await syncAriaBudget()
        invalidateSnapshot()
    }

    public func sweepOrphanParts() {
        if let store, store.canSweepOrphanParts {
            let known = store.all().map { $0.gid }
            _ = seg.sweepOrphanParts(known: known)
        }
    }

    public func dispose() async {
        pollCancelled = true
        pollTask?.cancel()
        // 轮询任务真正退出后再收尾，否则它还会继续写快照/落盘。
        if let t = pollTask { _ = await t.value }
        await seg.dispose()
        if aria2Started {
            await aria2Process.stop(client: aria2Client, waitMs: 5000)
            aria2Started = false
        }
        aria2Client.dispose()
        aria2Process.dispose()
    }

    /// 同步强停（快速退出/退出超时兜底）：全程不等待、不持锁 await，幂等。
    func forceStop() {
        pollCancelled = true
        pollTask?.cancel()
        aria2StateLock.withLock {
            aria2StartedFlag = false
            aria2RestartInFlight = false
        }
        aria2Client.forceStop()
        aria2Process.forceStop()
        seg.forceStop()
        // 强停后立刻让快照/aria2 缓存失效，并递增 generation 拒绝在途旧轮询的提交。
        invalidateSnapshot(clearAria2Cache: true)
    }

    private func addPendingMagnet(_ gid: String, magnet: String, taskNumber: Int64) {
        lock.lock(); defer { lock.unlock() }
        pendingMagnetAdds[gid] = (magnet: magnet, taskNumber: taskNumber, addedAt: Date())
    }

    private func btSeedOptions() -> [String: String] {
        var opts: [String: String] = [:]
        opts["bt-detach-seed-only"] = "true"
        // 目标文件已存在时先校验已有 piece 再复用，否则 aria2 会以控制文件缺失直接拒绝。
        opts["check-integrity"] = "true"
        if !config.btSeedEnabled { opts["seed-time"] = "0" }
        else {
            if config.seedRatio > 0 { opts["seed-ratio"] = String(config.seedRatio) }
            if config.seedTimeMinutes > 0 { opts["seed-time"] = String(config.seedTimeMinutes) }
        }
        return opts
    }

    // MARK: - BT 做种跨重启保留

    private var torrentCacheDir: String { config.workDir + "/torrents" }

    private func cachedTorrentPath(_ infoHash: String) -> String {
        torrentCacheDir + "/" + infoHash.lowercased() + ".torrent"
    }

    private func saveCachedTorrent(_ data: Data, infoHash: String) {
        let path = cachedTorrentPath(infoHash)
        if FileManager.default.fileExists(atPath: path) { return }
        do {
            try FileManager.default.createDirectory(atPath: torrentCacheDir, withIntermediateDirectories: true)
            try data.write(to: URL(fileURLWithPath: path), options: .atomic)
        } catch {
            log?("[engine] 写入种子缓存失败: \(error.localizedDescription)")
        }
    }

    /// 把磁力解析出的 <infohash>.torrent 从下载目录移到引擎工作目录：不污染用户目录，也供重启后挂载做种。
    private func captureTorrentMetadata(for tasks: [DownloadTaskInfo]) {
        for t in tasks where t.isBt {
            guard let raw = t.infoHash, !raw.isEmpty else { continue }
            let hash = raw.lowercased()
            let dst = cachedTorrentPath(hash)
            if FileManager.default.fileExists(atPath: dst) { continue }
            guard let dir = t.dir, !dir.isEmpty else { continue }
            let src = dir + "/" + hash + ".torrent"
            guard FileManager.default.fileExists(atPath: src) else { continue }
            do {
                try FileManager.default.createDirectory(atPath: torrentCacheDir, withIntermediateDirectories: true)
                try FileManager.default.moveItem(atPath: src, toPath: dst)
                log?("[engine] 已缓存种子元数据 \(hash).torrent")
            } catch {
                if FileManager.default.fileExists(atPath: dst) {
                    try? FileManager.default.removeItem(atPath: src)
                }
            }
        }
    }

    /// 重新挂载上次做种中的任务：优先用缓存的 .torrent 校验后续种，没有就退回磁力；文件没了则标失败。
    private func restoreSeedingTasks() async {
        guard aria2Started, config.btEnabled, let store else { return }
        let metas = store.all().filter { $0.isBt && ($0.finalState ?? "") == TaskState.seeding.rawValue }
        guard !metas.isEmpty else { return }

        var existing: Set<String> = []
        if let all = try? await aria2Client.tellAll(ct: CancellationToken()) {
            for raw in all.active + all.waiting {
                let st = (raw["status"] as? String ?? "").lowercased()
                guard st == "active" || st == "waiting" || st == "paused" else { continue }
                if let ih = (raw["infoHash"] as? String)?.lowercased(), !ih.isEmpty { existing.insert(ih) }
            }
        }

        for meta in metas {
            let magnet = meta.sourceMagnet ?? meta.urls.first(where: { $0.lowercased().hasPrefix("magnet:") })
            let hash = (meta.infoHash.flatMap { $0.isEmpty ? nil : $0.lowercased() }) ?? BtHashUtil.fromMagnet(magnet)
            if let h = hash, existing.contains(h) { continue }

            let path = meta.filePath ?? ""
            if path.isEmpty || !FileManager.default.fileExists(atPath: path) {
                markSeedingRestoreFailed(meta, message: "做种文件已不存在，无法继续做种")
                continue
            }

            let dir = (meta.dir.flatMap { $0.isEmpty ? nil : $0 }) ?? currentDefaultDir()
            var options: [String: Any] = [:]
            for (k, v) in btSeedOptions() { options[k] = v }
            options["dir"] = dir

            var restoredGid: String?
            if let h = hash, let data = try? Data(contentsOf: URL(fileURLWithPath: cachedTorrentPath(h))) {
                do {
                    restoredGid = try await aria2Client.addTorrent(data.base64EncodedString(), options: options,
                                                                   ct: CancellationToken())
                    log?("[engine] 重启恢复做种（种子直挂）: \(meta.name) gid=\(restoredGid ?? "")")
                } catch {
                    log?("[engine] 重启恢复做种（种子直挂）失败，将尝试磁力: \(error.localizedDescription)")
                }
            }
            if restoredGid == nil, let magnet, !magnet.isEmpty {
                do {
                    var mopts = options
                    mopts["bt-save-metadata"] = "true"
                    restoredGid = try await aria2Client.addUri([magnet], options: mopts, ct: CancellationToken())
                    log?("[engine] 重启恢复做种（磁力重挂）: \(meta.name) gid=\(restoredGid ?? "")")
                } catch {
                    log?("[engine] 重启恢复做种（磁力重挂）失败: \(error.localizedDescription)")
                }
            }
            if let gid = restoredGid {
                adoptRestoredSeeding(meta, newGid: gid, hash: hash)
            } else {
                markSeedingRestoreFailed(meta, message: "重启后无法恢复做种：缺少种子元数据或磁力链接")
            }
        }
        invalidateSnapshot()
    }

    /// 接续恢复后的 gid：沿用任务编号/名称/添加时间，finalState 暂时保留 seeding 标记（下次启动可再次恢复）。
    private func adoptRestoredSeeding(_ old: TaskMeta, newGid: String, hash: String?) {
        guard let store else { return }
        let meta = TaskMeta(gid: newGid, taskNumber: old.taskNumber, name: old.name,
                            urls: old.urls, referer: old.referer, headers: old.headers,
                            addedAt: old.addedAt, finishedAt: nil,
                            finalState: TaskState.seeding.rawValue, isBt: true,
                            sourceMagnet: old.sourceMagnet,
                            totalLength: old.totalLength, completedLength: old.completedLength,
                            filePath: old.filePath, dir: old.dir,
                            speedLimit: old.speedLimit,
                            infoHash: hash ?? old.infoHash)
        if old.gid != newGid { store.removeMeta(old.gid) }
        store.addMeta(newGid, meta: meta)
        tombstones?.unmark(old.urls, old.dir)
    }

    private func markSeedingRestoreFailed(_ meta: TaskMeta, message: String) {
        guard let store else { return }
        var failed = DownloadTaskInfo()
        failed.gid = meta.gid
        failed.taskNumber = meta.taskNumber
        if !meta.name.isEmpty {
            failed.name = meta.name
        } else if let m = meta.sourceMagnet, !m.isEmpty {
            failed.name = magnetDisplayName(m)
        } else {
            failed.name = "种子任务"
        }
        failed.state = .failed
        failed.isBt = true
        failed.totalLength = meta.totalLength
        failed.completedLength = meta.completedLength
        failed.dir = meta.dir
        failed.filePath = meta.filePath
        failed.addedAt = meta.addedAt
        failed.finishedAt = Date()
        failed.infoHash = meta.infoHash
        failed.errorMessage = message
        store.updateFinished(failed)
        rememberHistory(failed)
        if let h = meta.infoHash?.lowercased(), !h.isEmpty {
            try? FileManager.default.removeItem(atPath: cachedTorrentPath(h))
        }
        log?("[engine] 做种任务恢复失败: \(failed.name) - \(message)")
    }

    private func guessFileNameFromUrl(_ url: String?) -> String? {
        guard let url, !url.isEmpty, !url.lowercased().hasPrefix("magnet:") else { return nil }
        return FileNameResolver.urlName(url)
    }

    private func toTaskInfo(_ status: [String: Any], gid: String, number: Int64) -> DownloadTaskInfo? {
        var info = DownloadTaskInfo()
        info.gid = gid
        info.taskNumber = number
        let rawStatus = status["status"] as? String ?? ""
        let seeder = status["seeder"] as? String == "true"
        let btInfo = (status["bittorrent"] as? [String: Any])?["info"] as? [String: Any]
        let firstPath = ((status["files"] as? [[String: Any]])?.first?["path"] as? String) ?? ""
        // 元数据阶段 aria2 会把元数据字节数当总长（进度直接 100%），要归零。
        let isMetaStage = btInfo == nil && firstPath.hasPrefix("[METADATA]")
        info.state = (rawStatus.lowercased() == "active" && seeder) ? .seeding : mapAria2Status(rawStatus)
        info.totalLength = Int64(status["totalLength"] as? String ?? "0") ?? 0
        info.completedLength = Int64(status["completedLength"] as? String ?? "0") ?? 0
        info.downloadSpeed = Int64(status["downloadSpeed"] as? String ?? "0") ?? 0
        // 暂停/做种/已完成时 aria2 可能仍回传旧速率，按 0 处理。
        if info.state == .paused || info.state == .seeding || info.state == .completed {
            info.downloadSpeed = 0
        }
        info.uploadSpeed = Int64(status["uploadSpeed"] as? String ?? "0") ?? 0
        // 完整性校验期间 aria2 显示 active 但没速度，用 verifiedLength / verifyIntegrityPending 识别。
        let verified = Int64(status["verifiedLength"] as? String ?? "0") ?? 0
        let verifyPending = (status["verifyIntegrityPending"] as? String ?? "").lowercased() == "true"
        info.verifiedLength = verified
        info.isVerifying = verified > 0 || verifyPending
        info.connections = Int(status["connections"] as? String ?? "0") ?? 0
        info.numSeeders = Int(status["numSeeders"] as? String ?? "0") ?? 0
        info.errorCode = Int(status["errorCode"] as? String ?? "0") ?? 0
        info.errorMessage = status["errorMessage"] as? String
        info.isBt = status["bittorrent"] != nil
        info.infoHash = status["infoHash"] as? String
        info.bitField = (status["bitfield"] as? String) ?? (status["bitField"] as? String)
        info.numPieces = intValue(status["numPieces"])
        if let bt = status["bittorrent"] as? [String: Any] {
            if info.numPieces == 0 { info.numPieces = intValue(bt["numPieces"]) }
        }
        if let files = status["files"] as? [[String: Any]], let first = files.first {
            if let path = first["path"] as? String, !path.isEmpty {
                var name = (path as NSString).lastPathComponent
                // 元数据阶段 "[METADATA]名字" 只是占位路径，不是真实文件。
                if name.hasPrefix("[METADATA]") {
                    name = String(name.dropFirst("[METADATA]".count))
                    if name.isEmpty { name = "磁力任务" }
                } else {
                    info.filePath = path
                }
                info.name = name
            }
        }
        if let dir = status["dir"] as? String, !dir.isEmpty { info.dir = dir }
        if let files = status["files"] as? [[String: Any]], let first = files.first,
           let uris = first["uris"] as? [[String: Any]] {
            // 任务信息会进界面、接口和历史记录：地址里的账号密码一律剥离（aria2 内部仍用原始地址下载）
            info.urls = uris.compactMap { $0["uri"] as? String }.map { URLUserInfo.strippingCredentials($0) }
        }
        info.finishedAt = parseFinishedAt(status["completedTime"] as? String)
        if isMetaStage {
            info.state = .active
            info.totalLength = 0
            info.completedLength = 0
            info.downloadSpeed = 0
            info.filePath = nil
            info.isVerifying = false
            info.verifiedLength = 0
        }
        return info
    }

    private func intValue(_ v: Any?) -> Int {
        if let s = v as? String { return Int(s) ?? 0 }
        if let n = v as? NSNumber { return n.intValue }
        if let i = v as? Int { return i }
        return 0
    }

    private func mapAria2Status(_ s: String) -> TaskState {
        switch s.lowercased() {
        case "active": return .active
        case "waiting": return .waiting
        case "paused": return .paused
        case "complete": return .completed
        case "error": return .failed
        case "removed": return .removed
        default: return .waiting
        }
    }

    private func parseFinishedAt(_ s: String?) -> Date? {
        guard let s, !s.isEmpty else { return nil }
        if let ms = Int64(s), ms > 0 { return Date(timeIntervalSince1970: Double(ms) / 1000) }
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f.date(from: s)
    }

    /// 添加任务前的就绪检查：aria2 未启动或已退出就立即重启（不受退避限制），失败则抛错。
    private func requireAria2Ready() async throws {
        switch await ensureAria2Started(force: true) {
        case .ready:
            return
        case .failed(let error):
            throw error
        case .deferred:
            throw KokonaError.io("aria2 未就绪")
        }
    }

    private func addUriWithGuard(_ req: NewTaskRequest, ct: CancellationToken) async throws -> String {
        try await requireAria2Ready()
        let options = Aria2RpcClient.buildOptions(req)
        return try await aria2Client.addUri(req.urls, options: options, ct: ct)
    }

    private func addTorrentWithGuard(_ base64: String, _ req: NewTaskRequest, ct: CancellationToken) async throws -> String {
        try await requireAria2Ready()
        let options = Aria2RpcClient.buildOptions(req)
        return try await aria2Client.addTorrent(base64, options: options, ct: ct)
    }

    private func snapshotGen() -> Int {
        lock.lock(); defer { lock.unlock() }
        return snapshotGeneration
    }

    private func existingBtHashIndex(_ hash: String) -> (gid: String, name: String)? {
        lock.lock(); defer { lock.unlock() }
        return btHashIndex[hash.lowercased()]
    }

    private func dropBtHashIndex(_ hash: String) {
        lock.lock(); defer { lock.unlock() }
        btHashIndex.removeValue(forKey: hash.lowercased())
    }

    private func magnetMetaTimeouts(active: [String], now: Date, timeout: TimeInterval = 120) -> Set<String> {
        lock.lock(); defer { lock.unlock() }
        let set = Set(active)
        for g in Array(magnetMetaSince.keys) where !set.contains(g) {
            magnetMetaSince.removeValue(forKey: g)
        }
        var expired: Set<String> = []
        for g in set {
            if let since = magnetMetaSince[g] {
                if now.timeIntervalSince(since) > timeout { expired.insert(g) }
            } else {
                magnetMetaSince[g] = now
            }
        }
        for g in expired { magnetMetaSince.removeValue(forKey: g) }
        return expired
    }

    private func magnetDisplayName(_ magnet: String) -> String {
        if let comps = URLComponents(string: magnet),
           let dn = comps.queryItems?.first(where: { $0.name == "dn" })?.value,
           !dn.isEmpty {
            return dn
        }
        return "磁力任务"
    }

    private func pendingMagnetSnapshot() -> [String: (magnet: String, taskNumber: Int64, addedAt: Date)] {
        lock.lock(); defer { lock.unlock() }
        return pendingMagnetAdds
    }

    private func markNewTask(_ gid: String) {
        lock.lock(); defer { lock.unlock() }
        newTaskGids.insert(gid)
        historySuppressedUntil.removeValue(forKey: gid)
    }

    private func rememberOriginalURLs(_ urls: [String], for gid: String) {
        guard urls.contains(where: URLUserInfo.hasCredentials) else { return }
        lock.lock()
        aria2OriginalURLs[gid] = urls
        lock.unlock()
    }

    private func rememberedOriginalURLs(for gid: String) -> [String]? {
        lock.lock(); defer { lock.unlock() }
        return aria2OriginalURLs[gid]
    }

    private func forgetTask(_ gid: String) {
        lock.lock(); defer { lock.unlock() }
        history.removeValue(forKey: gid)
        lastStates.removeValue(forKey: gid)
        pendingMagnetAdds.removeValue(forKey: gid)
        magnetMetaSince.removeValue(forKey: gid)
        aria2OriginalURLs.removeValue(forKey: gid)
    }

    private func forgetTasks(_ gids: Set<String>) {
        lock.lock(); defer { lock.unlock() }
        for gid in gids {
            history.removeValue(forKey: gid)
            lastStates.removeValue(forKey: gid)
            pendingMagnetAdds.removeValue(forKey: gid)
            magnetMetaSince.removeValue(forKey: gid)
            aria2OriginalURLs.removeValue(forKey: gid)
        }
    }

    /// clearAll 后清空重复预检索引与磁力观察表，避免马上重加同一磁力被误判重复。
    private func clearTrackingState() {
        lock.lock(); defer { lock.unlock() }
        btHashIndex.removeAll()
        pendingMagnetAdds.removeAll()
        magnetMetaSince.removeAll()
        aria2OriginalURLs.removeAll()
    }

    private func historyKeys() -> Set<String> {
        lock.lock(); defer { lock.unlock() }
        return Set(history.keys)
    }
}

private extension NSLock {
    func withLockRead<T>(_ body: () -> T) -> T {
        lock()
        defer { unlock() }
        return body()
    }
}
