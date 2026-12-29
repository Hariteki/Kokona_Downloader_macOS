import Foundation

/// 内置分段引擎的任务池：把分段下载器包装成 DownloadEngine 认识的任务信息，gid 统一带固定前缀。
/// 只接管 HTTP/HTTPS/FTP；BT/磁力仍走 aria2。
public final class SegmentTaskManager: @unchecked Sendable {
    private final class Entry: @unchecked Sendable {
        var gid: String
        var info: DownloadTaskInfo
        var downloader: SegmentHttpDownloader?
        var cts: CancellationToken?
        /// 已被 remove 摘除（在任务池的锁内读写）：start() 见到即放弃启动。
        var removed = false
        /// 让出下载名额后，等原 runner 释放断点文件才可重新排队。
        var requeueAfterCancel = false
        var partOpened = false
        /// runner 单独用一把小锁：remove 要无锁读它，而赋值发生在 start() 的另一临界区。
        private let runnerLock = NSLock()
        private var runnerStorage: Task<Void, Never>?

        func getRunner() -> Task<Void, Never>? {
            runnerLock.lock(); defer { runnerLock.unlock() }
            return runnerStorage
        }

        func setRunner(_ runner: Task<Void, Never>?) {
            runnerLock.lock(); defer { runnerLock.unlock() }
            runnerStorage = runner
        }

        var state: SegmentTaskState = .waiting
        var speed: Int64 = 0
        var connections: Int = 0
        var completed: Int64 = 0
        var total: Int64 = 0
        var taskLimit: Int64 = 0
        var error: String?
        var headers: [String]?
        var req: NewTaskRequest
        /// 本任务真正落盘的目标文件（改名成功后才有值）；删除任务只能删它，不能按 info.filePath 删。
        var ownedTargetPath: String?

        init(gid: String, info: DownloadTaskInfo, req: NewTaskRequest, headers: [String]?) {
            self.gid = gid
            self.info = info
            self.req = req
            self.headers = headers
        }
    }

    private var tasks: [String: Entry] = [:]
    private var pending: [String] = []
    /// 已认领启动、尚未进入 start() 的票据（锁内访问）。
    /// 以票据对象身份判有效：pause / pauseAll 移除即作废，避免同 gid 重新认领后旧认领误生效。
    private var starting: [String: StartTicket] = [:]
    /// dispose 闸门：置位后不再接受任何新启动。
    private var disposing = false
    private let lock = NSLock()

    private final class StartTicket: @unchecked Sendable {
        let entry: Entry
        var reserved: Bool
        init(_ entry: Entry, reserved: Bool) {
            self.entry = entry
            self.reserved = reserved
        }
    }

    private func locked(_ body: () -> Void) {
        lock.lock()
        body()
        lock.unlock()
    }

    private let defaultDir: String
    private var defaultConnections: Int
    private let log: (@Sendable (String) -> Void)?
    private let partsDir: String
    private var budget: DownloadBudget
    private var maxConcurrent: Int { budget.segmentSlots }
    private let http2: Bool
    private let onStarted: (@Sendable (String) -> Void)?
    private var defaultDirOverride: String?

    public init(defaultDir: String, defaultConnections: Int, log: (@Sendable (String) -> Void)? = nil,
                maxConcurrent: Int = 3, partsDir: String? = nil, http2: Bool = false,
                onStarted: (@Sendable (String) -> Void)? = nil) {
        self.onStarted = onStarted
        self.defaultDir = defaultDir
        self.defaultConnections = TaskParameterLimits.clampConnections(defaultConnections, fallback: 8)
        self.log = log.map { LogSanitizer.wrapSink($0) }
        self.budget = DownloadBudget(concurrent: max(1, maxConcurrent))
        self.partsDir = partsDir ?? defaultDir
        self.http2 = http2
    }

    public static func handles(_ url: String) -> Bool {
        let lower = url.lowercased()
        return lower.hasPrefix("http://") || lower.hasPrefix("https://") || lower.hasPrefix("ftp://")
    }

    public static func isSegmentGid(_ gid: String) -> Bool { gid.hasPrefix("seg-") }

    /// 设置全局限速，按当前活动任务数平分。
    public func setGlobalLimit(bytesPerSecond: Int64) {
        lock.lock()
        budget.bytesPerSecond = max(0, bytesPerSecond)
        lock.unlock()
        applyFairShare()
    }

    /// 设置单任务限速：与全局平分取较小值，并写回任务信息。
    public func setTaskLimit(_ gid: String, bytesPerSecond: Int64) {
        lock.lock()
        guard let e = tasks[gid] else { lock.unlock(); return }
        let v = max(0, bytesPerSecond)
        e.taskLimit = v
        e.info.speedLimit = v
        lock.unlock()
        applyFairShare()
    }

    public func setMaxConcurrent(_ value: Int) {
        updateCapacity { $0.concurrent = max(1, value) }
    }

    func setAriaActive(_ count: Int) {
        updateCapacity { $0.ariaActive = max(0, count) }
    }

    func ariaLimits() -> DownloadBudget.AriaLimits {
        lock.lock(); defer { lock.unlock() }
        return budget.allocation(segmentActive: activeCountLocked()).aria
    }

    private func updateCapacity(_ change: (inout DownloadBudget) -> Void) {
        lock.lock()
        let old = budget
        change(&budget)
        guard !disposing, old.concurrent != budget.concurrent || old.ariaActive != budget.ariaActive else {
            lock.unlock()
            return
        }

        var cancellations: [CancellationToken] = []
        if activeCountLocked() > maxConcurrent {
            let active = tasks.values.filter { $0.state == .active }
                .sorted { $0.info.taskNumber < $1.info.taskNumber }
            for entry in active.dropFirst(maxConcurrent) {
                entry.state = .waiting
                entry.info.state = .waiting
                if let ticket = starting[entry.gid] {
                    // 继续操作还在等旧 runner 退出，由 finishClaim 重新判断余量。
                    ticket.reserved = false
                } else if entry.downloader != nil, let ct = entry.cts {
                    entry.requeueAfterCancel = true
                    cancellations.append(ct)
                } else {
                    // add 或 pumpQueue 已占位，尚未登记 runner。
                    pending.append(entry.gid)
                }
            }
        }
        lock.unlock()
        for token in cancellations { token.cancel() }
        pumpQueue()
        applyFairShare()
    }

    public func updateDefaults(dir: String? = nil, connections: Int? = nil) {
        lock.lock()
        if let dir, !dir.isEmpty { defaultDirOverride = dir }
        if let connections, connections > 0 {
            defaultConnections = TaskParameterLimits.clampConnections(connections, fallback: defaultConnections)
        }
        lock.unlock()
    }

    private func applyFairShare() {
        lock.lock(); defer { lock.unlock() }
        let active = tasks.values.filter { $0.state == .active }
        let share = budget.allocation(segmentActive: active.count).perSegment
        for e in active {
            e.downloader?.updateLimit(bytesPerSecond: effectiveLimit(e, share: share))
        }
    }

    private func effectiveLimit(_ e: Entry, share: Int64) -> Int64 {
        if e.taskLimit == 0 { return share }
        return share > 0 ? min(e.taskLimit, share) : e.taskLimit
    }

    public func currentLimit(for gid: String) -> Int64? {
        lock.lock(); defer { lock.unlock() }
        guard let e = tasks[gid] else { return nil }
        return effectiveLimit(e, share: budget.allocation(segmentActive: activeCountLocked()).perSegment)
    }

    private func activeCountLocked() -> Int {
        // 已认领但还没 start 的任务也占并发槽位：旧 runner 收尾可能把状态写回 paused，只看 state 会超额。
        tasks.values.filter { $0.state == .active || starting[$0.gid]?.reserved == true }.count
    }

    /// 调用方须持锁：容量足够就把任务占位为 active。占位与容量判定在同一临界区，真实启动放在解锁后。
    private func reserveActiveLocked(_ e: Entry) -> Bool {
        guard activeCountLocked() < maxConcurrent else { return false }
        e.state = .active
        e.info.state = .active
        return true
    }

    private enum ResumeResult { case started, queued, rejected }

    /// 单条和批量继续都先认领同一任务。没有名额时等待旧 runner 收尾后再入队，
    /// 避免它在退出时把 waiting 改回 paused，或在旧句柄关闭前就被补位启动。
    private func claimStart(_ gid: String) -> StartTicket? {
        lock.lock(); defer { lock.unlock() }
        guard !disposing, let e = tasks[gid], starting[gid] == nil,
              e.state == .paused || e.state == .failed else { return nil }
        let ticket = StartTicket(e, reserved: reserveActiveLocked(e))
        if !ticket.reserved {
            e.state = .waiting
            e.info.state = .waiting
        }
        starting[gid] = ticket
        return ticket
    }

    private func finishClaim(_ ticket: StartTicket, req: NewTaskRequest) -> ResumeResult {
        lock.lock(); defer { lock.unlock() }
        let e = ticket.entry
        guard starting[e.gid] === ticket else { return .rejected }
        starting.removeValue(forKey: e.gid)
        guard tasks[e.gid] === e, !disposing, e.state != .completed else { return .rejected }
        if !ticket.reserved && !reserveActiveLocked(e) {
            e.req = Self.mergedRequest(incoming: req, saved: e.req)
            e.state = .waiting
            e.info.state = .waiting
            e.error = nil
            e.info.errorMessage = nil
            e.info.errorCode = 0
            if !pending.contains(e.gid) { pending.append(e.gid) }
            return .queued
        }
        e.state = .active
        e.info.state = .active
        return .started
    }

    /// 添加任务：超出并发上限时排队。
    public func add(_ gid: String, taskNumber: Int64, req: NewTaskRequest) -> DownloadTaskInfo {
        let url = req.urls.first ?? ""
        var info = DownloadTaskInfo()
        info.gid = gid
        info.taskNumber = taskNumber
        info.name = req.fileName ?? SegmentHttpDownloader.guessName(url)
        info.dir = req.directory ?? defaultDirOverride ?? defaultDir
        // 对外的任务信息（界面、接口、历史）只放脱敏地址；带账号密码的原始地址仅留在 Entry.req 里供本次下载使用
        info.urls = req.urls.map { URLUserInfo.strippingCredentials($0) }
        info.referer = req.referer
        info.state = .waiting
        info.addedAt = Date()
        info.isBt = false
        info.split = TaskParameterLimits.clampConnections(req.connections > 0 ? req.connections : defaultConnections, fallback: defaultConnections)
        info.speedLimit = max(0, req.speedLimit)
        let entry = Entry(gid: gid, info: info, req: req, headers: req.headers)
        entry.taskLimit = max(0, req.speedLimit)
        lock.lock()
        tasks[gid] = entry
        // 正在销毁：不占位也不排队，置 paused 后照常返回信息。
        let blocked = disposing
        if blocked {
            entry.state = .paused
            entry.info.state = .paused
        }
        let reserved = !blocked && reserveActiveLocked(entry)
        if !reserved && !blocked {
            entry.state = .waiting
            entry.info.state = .waiting
            pending.append(gid)
        }
        let activeNow = activeCountLocked()
        let limit = maxConcurrent
        lock.unlock()
        if reserved {
            start(entry, req)
        } else if blocked {
            log?("[seg] \(gid) 引擎正在销毁，不启动")
        } else {
            log?("[seg] \(gid) 排队中（当前活动 \(activeNow)/\(limit)）")
        }
        lock.lock()
        let result = copyInfoLocked(entry)
        lock.unlock()
        return result
    }

    /// 调用方须持锁；返回拷贝，不能把 Entry.info 的引用直接发出去。
    private func copyInfoLocked(_ e: Entry) -> DownloadTaskInfo {
        let copy = e.info.copy()
        copy.totalLength = e.total
        copy.completedLength = e.completed
        copy.downloadSpeed = e.speed
        copy.connections = e.connections
        return copy
    }

    private func start(_ entry: Entry, _ req: NewTaskRequest) {
        // 从校验、登记 downloader 到登记 runner 都在同一临界区：
        // dispose 要么先落下（直接放弃启动），要么之后能看到 runner 并等它退出，避免 fd 泄漏。
        let ct = CancellationToken()
        let downloader = SegmentHttpDownloader(log: log)

        lock.lock()
        // 锁内复查：已被 remove 或状态不再是 active 就放弃启动（容量判定已在锁内做过）。
        let startable = !disposing && !entry.removed && tasks[entry.gid] === entry && entry.state == .active
        guard startable, entry.downloader == nil, starting[entry.gid] == nil else {
            lock.unlock()
            downloader.dispose()
            return
        }
        let limit = effectiveLimit(entry, share: budget.allocation(segmentActive: activeCountLocked()).perSegment)
        downloader.updateLimit(bytesPerSecond: limit)
        entry.cts?.cancel()
        let existingHeaders = entry.headers
        // 恢复时调用方可能只给精简请求：其余参数用原 req 补齐；urls/directory/fileName 以调用方为准，避免找回已过滤的临时端点名。
        let mergedReq = SegmentTaskManager.mergedRequest(incoming: req, saved: entry.req)
        entry.cts = ct
        entry.downloader = downloader
        entry.req = mergedReq
        entry.ownedTargetPath = nil
        if entry.headers == nil { entry.headers = mergedReq.headers }
        entry.state = .active
        entry.info.state = .active
        entry.error = nil
        entry.info.errorMessage = nil
        entry.info.errorCode = 0

        var opts = SegmentDownloadOptions(url: mergedReq.urls.first ?? "", directory: mergedReq.directory ?? defaultDirOverride ?? defaultDir)
        opts.mirrors = mergedReq.urls.count > 1 ? Array(mergedReq.urls.dropFirst()) : nil
        opts.fileName = mergedReq.fileName
        opts.fileNameIsExplicit = mergedReq.fileNameIsExplicit
        opts.maxConnections = TaskParameterLimits.clampConnections(mergedReq.connections > 0 ? mergedReq.connections : defaultConnections, fallback: defaultConnections)
        opts.referer = mergedReq.referer
        opts.speedLimit = limit
        opts.partsDirectory = partsDir
        opts.partKey = entry.gid
        opts.onPartOpened = { [weak self, weak entry] in
            guard let self, let entry else { return }
            self.locked { entry.partOpened = true }
            self.onStarted?(entry.gid)
        }
        opts.overwriteTarget = mergedReq.allowOverwriteExisting
        opts.requestVersion = http2 ? "2.0" : nil
        opts.headers = mergedReq.headers ?? existingHeaders
        let entryRef = entry

        // 多个 worker 并发回调进度，Entry 的读写都必须在锁内，否则并发写 String? 会触发释放竞态崩溃。
        let progress: @Sendable (SegmentProgress) -> Void = { [weak self] p in
            guard let self else { return }
            self.locked {
                let entry = entryRef
                entry.total = p.totalLength
                entry.completed = p.completedLength
                entry.speed = p.speed
                entry.connections = p.connections
                // 进度要同步写进 info：界面读的是它
                entry.info.totalLength = p.totalLength
                entry.info.completedLength = p.completedLength
                entry.info.downloadSpeed = p.speed
                entry.info.connections = p.connections
                entry.info.filePath = p.filePath
                if let fp = p.filePath, !fp.isEmpty {
                    entry.info.name = (fp as NSString).lastPathComponent
                }
            }
        }

        let runner = Task { [weak self] () async -> Void in
            guard let self else {
                downloader.dispose()
                return
            }
            do {
                let result = try await downloader.download(opts, progress: progress, ct: ct)
                // 终态要以返回值为准写回 entry 字段：snapshot() 会用 entry 覆盖 info，只写 info 会被旧进度盖掉。
                self.locked {
                    entry.total = result.totalLength
                    entry.completed = result.completedLength
                    entry.speed = 0
                    entry.connections = 0
                    entry.state = .completed
                    entry.info.state = .completed
                    entry.info.finishedAt = Date()
                    entry.ownedTargetPath = result.filePath
                    entry.info.filePath = result.filePath
                    entry.info.totalLength = result.totalLength
                    entry.info.completedLength = result.completedLength
                    entry.info.downloadSpeed = 0
                    entry.info.connections = 0
                    if let fp = result.filePath, !fp.isEmpty {
                        entry.info.name = (fp as NSString).lastPathComponent
                    }
                }
            } catch KokonaError.cancelled {
                self.locked {
                    self.syncInfoFromEntryLocked(entry)
                    // 暂停后马上恢复时新票据仍有效：旧 runner 不能把状态写回 paused，否则会突破并发上限。
                    if !entry.requeueAfterCancel && self.starting[entry.gid] == nil {
                        entry.state = .paused
                        entry.info.state = .paused
                    }
                }
            } catch {
                self.locked {
                    self.syncInfoFromEntryLocked(entry)
                    entry.state = .failed
                    entry.info.state = .failed
                    entry.error = error.localizedDescription
                    entry.info.errorMessage = error.localizedDescription
                    entry.info.errorCode = 1
                }
                log?("[seg] 任务 \(entry.gid) 失败: \(error.localizedDescription)")
            }
            downloader.dispose()
            self.locked {
                entry.speed = 0
                entry.connections = 0
                entry.downloader = nil
                if entry.requeueAfterCancel && !self.disposing && !entry.removed && entry.state == .waiting {
                    self.pending.append(entry.gid)
                }
                entry.requeueAfterCancel = false
            }
            self.pumpQueue()
            self.applyFairShare()
        }
        entry.setRunner(runner)
        lock.unlock()
        applyFairShare()
    }

    private func syncInfoFromEntryLocked(_ e: Entry) {
        e.info.totalLength = e.total
        e.info.completedLength = e.completed
        e.info.downloadSpeed = e.speed
        e.info.connections = e.connections
        if let fp = e.info.filePath, !fp.isEmpty {
            e.info.name = (fp as NSString).lastPathComponent
        }
    }

    /// 有任务结束时补位：判定与占位在锁内完成，启动放锁外，避免多个 runner 同时补位时超限。
    private func pumpQueue() {
        var toStart: [(Entry, NewTaskRequest)] = []
        lock.lock()
        guard !disposing else { lock.unlock(); return }
        while activeCountLocked() < maxConcurrent, !pending.isEmpty {
            let gid = pending.removeFirst()
            guard let e = tasks[gid], e.state == .waiting else { continue }
            guard reserveActiveLocked(e) else { break }
            toStart.append((e, e.req))
        }
        lock.unlock()
        for (e, req) in toStart { start(e, req) }
    }

    public func snapshot() -> [DownloadTaskInfo] {
        lock.lock(); defer { lock.unlock() }
        return tasks.values.map { copyInfoLocked($0) }
    }

    public var totalSpeed: Int64 {
        lock.lock(); defer { lock.unlock() }
        return tasks.values.reduce(0) { $0 + $1.speed }
    }

    public func contains(_ gid: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return tasks[gid] != nil
    }

    public func get(_ gid: String) -> DownloadTaskInfo? {
        lock.lock(); defer { lock.unlock() }
        guard let e = tasks[gid] else { return nil }
        return copyInfoLocked(e)
    }

    public func pause(_ gid: String) {
        lock.lock()
        guard let e = tasks[gid] else { lock.unlock(); return }
        e.requeueAfterCancel = false
        if e.state == .waiting {
            // 排队中的任务暂停时要移出 pending，否则之后还会被自动启动
            pending.removeAll { $0 == gid }
            starting.removeValue(forKey: gid)
            e.state = .paused
            e.info.state = .paused
            lock.unlock()
            return
        }
        guard e.state == .active else { lock.unlock(); return }
        e.cts?.cancel()
        // 立刻落 paused 并作废未完成的启动认领，这样紧接着的 resume 能认领成功。
        starting.removeValue(forKey: gid)
        e.state = .paused
        e.info.state = .paused
        lock.unlock()
    }

    /// 暂停全部（含排队中的，否则别的任务结束时会把它拉起来）。
    public func pauseAll() -> Int {
        lock.lock()
        var n = 0
        pending.removeAll()
        for e in tasks.values {
            e.requeueAfterCancel = false
            if e.state == .waiting {
                e.state = .paused
                e.info.state = .paused
                n += 1
            }
        }
        for e in tasks.values where e.state == .active {
            e.cts?.cancel()
            e.state = .paused
            e.info.state = .paused
            n += 1
        }
        // 票据一并作废，让进行中的 resume 放弃启动
        starting.removeAll()
        lock.unlock()
        return n
    }

    /// 继续全部暂停任务，超出并发上限的排队；返回实际启动数。
    public func resumeAll() async -> Int {
        let paused = pausedEntries()
        var n = 0
        for e in paused {
            // 容量不足时转排队；已在启动中的跳过
            guard let ticket = claimStart(e.gid) else { continue }
            if await startClaimed(ticket, ticket.entry.req) == .started { n += 1 }
        }
        if n > 0 { log?("[seg] 继续全部：启动 \(n) 个任务") }
        return n
    }

    private func pausedEntries() -> [Entry] {
        lock.lock(); defer { lock.unlock() }
        return tasks.values.filter { $0.state == .paused }.sorted { $0.info.taskNumber < $1.info.taskNumber }
    }

    /// 认领成功后的启动流程：先等上一个 runner 退出（它还握着 .kdpart），再提交认领并启动。
    private func startClaimed(_ ticket: StartTicket, _ req: NewTaskRequest) async -> ResumeResult {
        await settleRunner(ticket.entry)
        let result = finishClaim(ticket, req: req)
        if result == .started { start(ticket.entry, req) }
        return result
    }

    public func resume(_ gid: String, req: NewTaskRequest) async -> Bool {
        guard let ticket = claimStart(gid) else { return false }
        return await startClaimed(ticket, req) != .rejected
    }

    /// 合并恢复请求与保存的请求：urls/directory/fileName 以调用方为准，其余参数未给出时保留原值。
    private static func mergedRequest(incoming: NewTaskRequest, saved: NewTaskRequest) -> NewTaskRequest {
        var merged = saved
        if !incoming.urls.isEmpty { merged.urls = incoming.urls }
        if let dir = incoming.directory, !dir.trimmingCharacters(in: .whitespaces).isEmpty {
            merged.directory = dir
        }
        merged.fileName = incoming.fileName
        merged.fileNameIsExplicit = incoming.fileNameIsExplicit
        if incoming.connections > 0 { merged.connections = incoming.connections }
        if incoming.speedLimit > 0 { merged.speedLimit = incoming.speedLimit }
        if let referer = incoming.referer, !referer.isEmpty { merged.referer = referer }
        if let headers = incoming.headers, !headers.isEmpty { merged.headers = headers }
        if let extra = incoming.extraOptions, !extra.isEmpty { merged.extraOptions = extra }
        if incoming.allowOverwriteExisting { merged.allowOverwriteExisting = true }
        return merged
    }

    func awaitingFirstStart(_ gid: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let entry = tasks[gid] else { return false }
        return !entry.partOpened
    }

    func currentRequest(for gid: String) -> NewTaskRequest? {
        lock.lock(); defer { lock.unlock() }
        return tasks[gid]?.req
    }

    /// 任务创建时传入的原始地址（可能带账号密码），只用于同一次运行里的继续/重下；重启后不再保留。
    func originalURLs(for gid: String) -> [String]? {
        lock.lock(); defer { lock.unlock() }
        return tasks[gid]?.req.urls
    }

    private func settleRunner(_ e: Entry) async {
        e.cts?.cancel()
        guard let r = e.getRunner() else { return }
        _ = await r.value
    }

    public func remove(_ gid: String, deleteFile: Bool) -> Bool {
        lock.lock()
        guard let e = tasks.removeValue(forKey: gid) else { lock.unlock(); return false }
        // 作废启动认领，避免票据残留挡住后续同 gid 的认领
        starting.removeValue(forKey: gid)
        // start() 见到此标记即放弃启动（覆盖 add 到 start 之间的窗口）
        e.removed = true
        e.requeueAfterCancel = false
        let runner = e.getRunner()
        let wasActive = e.state == .active || runner != nil
        e.cts?.cancel()
        e.state = .paused
        e.info.state = .paused
        lock.unlock()
        // 先等 runner 真正退出（它还在写断点），再删文件。
        Task { () async -> Void in
            await self.finishRemoval(e, runner: runner, wasActive: wasActive, deleteFile: deleteFile)
        }
        return true
    }

    /// remove 的清理：先等 runner 退出再删文件；runner 尚未登记时做有界轮询等它出现，避免删完文件它又开始写。
    private func finishRemoval(_ e: Entry, runner: Task<Void, Never>?, wasActive: Bool, deleteFile: Bool) async {
        var pending = runner
        if pending == nil, wasActive {
            let deadline = Date().addingTimeInterval(3)
            while pending == nil, Date() < deadline {
                try? await Task.sleep(nanoseconds: 10_000_000)
                pending = e.getRunner()
            }
            if pending == nil { log?("[seg] \(e.gid) 删除时未等到启动中的 runner 登记，直接清理文件") }
        }
        if let pending { _ = await pending.value }
        deleteFilesNow(e, deleteFile: deleteFile)
    }

    private func deleteFilesNow(_ e: Entry, deleteFile: Bool) {
        lock.lock()
        // 只删本任务确认落盘的目标文件；info.filePath 在下载中只是期望路径，按它删会误删用户原有文件。
        let ownedPath = e.ownedTargetPath
        let dir = e.info.dir
        lock.unlock()
        if deleteFile, let fp = ownedPath, !fp.isEmpty {
            try? FileManager.default.removeItem(atPath: fp)
        }
        let part = partPath(e.gid, dir)
        try? FileManager.default.removeItem(atPath: part)
        try? FileManager.default.removeItem(atPath: part + ".state.json")
        SegmentHttpDownloader.tryRemoveEmptyDirectory((part as NSString).deletingLastPathComponent)
    }

    /// 清理孤儿断点：磁盘上有 .kdpart 但已无对应任务（默认只清 24h 以前的）。
    public func sweepOrphanParts(known: [String], minAge: TimeInterval? = nil) -> Int {
        lock.lock()
        let alive = Set(known + tasks.keys)
        lock.unlock()
        let cutoff = Date().addingTimeInterval(-(minAge ?? 24 * 3600))
        var removed = 0
        guard FileManager.default.fileExists(atPath: partsDir) else { return 0 }
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: partsDir)) ?? []
        for name in entries where name.contains(".kdpart") {
            let dot = name.firstIndex(of: ".") ?? name.endIndex
            let gid = String(name[..<dot])
            guard !gid.isEmpty, !alive.contains(gid) else { continue }
            let full = partsDir + "/" + name
            // 只清超过 minAge 的旧断点，避免误删正在恢复的文件
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: full),
                  let mod = attrs[.modificationDate] as? Date, mod < cutoff else { continue }
            let size = (attrs[.size] as? Int64) ?? 0
            try? FileManager.default.removeItem(atPath: full)
            if name.hasSuffix(".kdpart") { removed += 1 }
            log?("[seg] 已清理孤儿断点 \(name)（\(size / 1024 / 1024) MB）")
        }
        return removed
    }

    /// 重启恢复：把上次没下完的任务按已暂停重建进任务池。
    /// - Parameter cleanupStaleState: 断点文件已丢失但遗留 .state.json 时是否清理（任务表读取不完整时传 false，避免误删可恢复数据）。
    public func restore(_ metas: [TaskMeta], cleanupStaleState: Bool = true) -> Int {
        var restored = 0
        for m in metas {
            guard m.finishedAt == nil else { continue }
            guard SegmentTaskManager.isSegmentGid(m.gid) else { continue }
            lock.lock()
            guard tasks[m.gid] == nil else { lock.unlock(); continue }
            lock.unlock()

            let dir = m.dir ?? defaultDir
            var part = partPath(m.gid, dir)
            if !FileManager.default.fileExists(atPath: part) {
                // 旧版断点统一在 partsDir，先搬过来
                let legacy = partsDir + "/" + m.gid + ".kdpart"
                if FileManager.default.fileExists(atPath: legacy) {
                    do {
                        try FileManager.default.createDirectory(atPath: (part as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
                        try FileManager.default.moveItem(atPath: legacy, toPath: part)
                        let legacyState = legacy + ".state.json"
                        let newState = part + ".state.json"
                        if FileManager.default.fileExists(atPath: legacyState), !FileManager.default.fileExists(atPath: newState) {
                            try FileManager.default.moveItem(atPath: legacyState, toPath: newState)
                        }
                        log?("[seg] 断点已迁移到目标盘: \(m.gid)")
                    } catch { log?("[seg] 断点迁移失败（该任务将无法续传）: \(error.localizedDescription)") }
                }
            }
            let hasPart = FileManager.default.fileExists(atPath: part)
            var lostPartHint: String?
            if !hasPart {
                let neverStarted = m.awaitingFirstStart == true && m.finalState == nil
                    && (m.urls.first.map { Self.handles($0) } ?? false)
                if !neverStarted {
                    // 已经启动过（或不是能分段的地址）但断点文件没了：
                    // 不能假装没这个任务（否则用户既看不到也删不掉），恢复为已暂停并给出可操作提示；
                    // 目录不存在可能是外接盘未挂载，不删任何文件、不写失败终态。
                    var isDir: ObjCBool = false
                    let dirExists = FileManager.default.fileExists(atPath: dir, isDirectory: &isDir) && isDir.boolValue
                    let statePath = part + ".state.json"
                    let hasState = FileManager.default.fileExists(atPath: statePath)
                    if !dirExists {
                        lostPartHint = "下载目录不可用（外接盘可能未挂载），任务已暂停；请重新挂载后点“继续”"
                    } else if hasState {
                        lostPartHint = "断点文件已丢失（可能被误删或磁盘清理），点“继续”将从头下载"
                        if cleanupStaleState {
                            try? FileManager.default.removeItem(atPath: statePath)
                        }
                    } else {
                        lostPartHint = "断点文件缺失，点“继续”将从头下载"
                    }
                }
            }

            let st = hasPart ? SegmentHttpDownloader.tryLoadState(part + ".state.json") : nil
            // 旧版本的断点状态文件可能还存着带账号密码的地址：恢复时就地脱敏
            if hasPart { SegmentHttpDownloader.scrubCredentialsInStateFile(part + ".state.json") }
            let total = st?.totalLength ?? 0
            let completed = st?.segments.reduce(0) { $0 + min($1.written, max(0, $1.end - $1.start)) } ?? 0

            // 旧记录可能固化了临时端点名：恢复时改用 URL 推导的名字，且不把它当显式文件名。
            let tempName = m.name.isEmpty || FileNameResolver.isTemporaryName(m.name, urls: m.urls)
            var info = DownloadTaskInfo()
            info.gid = m.gid
            info.taskNumber = m.taskNumber
            info.name = tempName ? SegmentHttpDownloader.guessName(m.urls.first ?? "") : m.name
            info.dir = dir
            // 旧任务记录里可能残留带账号密码的地址，恢复时一律脱敏（重启后不再保留凭据）
            let restoredURLs = m.urls.map { URLUserInfo.strippingCredentials($0) }
            info.urls = restoredURLs
            info.referer = m.referer
            info.state = .paused
            info.addedAt = m.addedAt
            info.isBt = false
            let restoredConnections = TaskParameterLimits.clampConnections(m.segmentConnections ?? 0, fallback: defaultConnections)
            info.split = restoredConnections
            info.totalLength = total
            info.completedLength = completed
            info.speedLimit = max(0, m.speedLimit ?? 0)

            var req = NewTaskRequest(urls: restoredURLs, directory: dir, fileName: tempName ? nil : m.name)
            req.referer = m.referer
            req.headers = m.headers
            req.connections = restoredConnections
            req.speedLimit = max(0, m.speedLimit ?? 0)
            req.allowOverwriteExisting = m.segmentAllowOverwriteExisting ?? false

            if let hint = lostPartHint {
                info.errorMessage = hint
            }
            let e = Entry(gid: m.gid, info: info, req: req, headers: m.headers)
            e.state = .paused
            e.partOpened = hasPart
            e.total = total
            e.completed = completed
            e.taskLimit = max(0, m.speedLimit ?? 0)
            if let hint = lostPartHint {
                e.error = hint
                log?("[seg] \(m.gid) 恢复为已暂停（断点文件缺失或目录不可用）：\(hint)")
            }
            lock.lock()
            tasks[m.gid] = e
            lock.unlock()
            restored += 1
        }
        if restored > 0 { log?("[seg] 已恢复 \(restored) 个未完成任务（状态：已暂停）") }
        return restored
    }

    private func partPath(_ gid: String, _ targetDir: String?) -> String {
        let dir = SegmentHttpDownloader.resolvePartsDirectory(partsDir, targetDir ?? defaultDir)
        return dir + "/" + gid + ".kdpart"
    }

    public func dispose() async {
        // 在锁内置闸门并取快照：之后不会再有新启动，等这些 runner 退出即可。
        var entries: [Entry] = []
        locked {
            disposing = true
            pending.removeAll()
            starting.removeAll()
            entries = Array(tasks.values)
        }
        for e in entries {
            e.cts?.cancel()
            if let r = e.getRunner() { _ = await r.value }
            e.downloader?.dispose()
        }
        clearAllEntries()
    }

    /// 同步强停（退出兜底）：关门、清空任务池并取消所有 cts/runner；不在此 dispose downloader（由 runner 收尾释放）。
    /// 不持锁取消，不等待 runner，可重复调用。
    func forceStop() {
        var entries: [Entry] = []
        lock.lock()
        disposing = true
        pending.removeAll()
        starting.removeAll()
        entries = Array(tasks.values)
        for e in tasks.values { e.removed = true }
        tasks.removeAll()
        lock.unlock()
        for e in entries {
            e.cts?.cancel()
            e.getRunner()?.cancel()
        }
    }

    private func clearAllEntries() {
        lock.lock(); defer { lock.unlock() }
        // 清空前先标 removed，防止残留 runner / start() 继续写入。
        for e in tasks.values { e.removed = true }
        tasks.removeAll()
        pending.removeAll()
        // 认领记录一并清空，避免残留 gid 挡住之后的认领
        starting.removeAll()
    }
}

public struct TaskMeta: Codable, Sendable {
    public var gid: String
    public var taskNumber: Int64
    public var name: String
    public var urls: [String]
    public var referer: String?
    public var headers: [String]?
    public var addedAt: Date
    public var finishedAt: Date?
    public var finalState: String?
    public var isBt: Bool
    public var sourceMagnet: String?
    public var totalLength: Int64
    public var completedLength: Int64
    public var filePath: String?
    public var dir: String?
    public var errorCode: Int
    public var errorMessage: String?
    public var speedLimit: Int64?
    public var infoHash: String?
    /// 创建时的连接数，重启恢复用；旧状态文件无此键时为 nil。
    var segmentConnections: Int?
    /// 仅从未启动的分段任务允许在无断点时恢复。旧记录不含此标记。
    var awaitingFirstStart: Bool?
    /// 创建时的覆盖策略；旧状态文件无此键时为 nil，按 false 处理。
    var segmentAllowOverwriteExisting: Bool?

    public init(gid: String, taskNumber: Int64, name: String, urls: [String],
                referer: String? = nil, headers: [String]? = nil, addedAt: Date = Date(),
                finishedAt: Date? = nil, finalState: String? = nil, isBt: Bool = false,
                sourceMagnet: String? = nil, totalLength: Int64 = 0, completedLength: Int64 = 0,
                filePath: String? = nil, dir: String? = nil, errorCode: Int = 0,
                errorMessage: String? = nil, speedLimit: Int64? = nil,
                infoHash: String? = nil) {
        self.gid = gid
        self.taskNumber = taskNumber
        self.name = name
        self.urls = urls
        self.referer = referer
        self.headers = headers
        self.addedAt = addedAt
        self.finishedAt = finishedAt
        self.finalState = finalState
        self.isBt = isBt
        self.sourceMagnet = sourceMagnet
        self.totalLength = totalLength
        self.completedLength = completedLength
        self.filePath = filePath
        self.dir = dir
        self.errorCode = errorCode
        self.errorMessage = errorMessage
        self.speedLimit = speedLimit
        self.infoHash = infoHash
        self.segmentConnections = nil
        self.segmentAllowOverwriteExisting = nil
    }
}
