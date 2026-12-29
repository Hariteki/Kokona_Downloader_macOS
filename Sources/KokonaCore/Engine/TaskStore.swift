import Foundation
import CryptoKit

/// 任务元数据持久化：单文件 JSON，线程安全，变更后防抖写盘；先写临时文件再原子替换，避免写坏。
public final class TaskStore: @unchecked Sendable {
    private let filePath: String
    private var metas: [String: TaskMeta] = [:]
    private let lock = NSLock()
    private let writeLock = NSLock()
    private let debounceLock = NSLock()
    private var debounceTask: Task<Void, Never>?
    private var debounceGeneration: UInt64 = 0

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .iso8601
        return e
    }()
    private static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    private var primaryRows: [TaskMeta] = []
    private var recoveryRows: [TaskMeta] = []
    private var primaryMissing = false
    private var primaryDamaged = false
    private var recoveryMissing = false
    private var recoveryDamaged = false
    private var primaryHadCredentials = false
    private var recoveryHadCredentials = false

    public init(filePath: String) {
        self.filePath = filePath
        load()
        tightenFilePermissions()
        migrateLegacyCredentialsIfNeeded()
    }

    /// 敏感请求头只从落盘副本剔除，内存里仍保留（续传/重试要用）；按第一个冒号切头名，防止 `Cookie : v` 绕过。
    private static func isSensitiveHeaderLine(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let colon = trimmed.firstIndex(of: ":") else { return false }
        let name = trimmed[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
        return name == "cookie" || name == "authorization" || name == "proxy-authorization"
    }

    /// 任务记录里的地址一律去掉账号密码（内存与落盘副本都不保留）；来源页地址同样处理。
    private static func sanitizedURLs(_ meta: TaskMeta) -> TaskMeta {
        var copy = meta
        copy.urls = meta.urls.map { URLUserInfo.strippingCredentials($0) }
        if let referer = meta.referer {
            copy.referer = URLUserInfo.strippingCredentials(referer)
        }
        return copy
    }

    private static func persistedMeta(_ m: TaskMeta) -> TaskMeta {
        var copy = sanitizedURLs(m)
        if let headers = m.headers {
            let kept = headers.filter { !isSensitiveHeaderLine($0) }
            copy.headers = kept.isEmpty ? nil : kept
        }
        return copy
    }

    /// 启动时把过宽的文件权限收紧到 0600。
    private func tightenFilePermissions() {
        guard FileManager.default.fileExists(atPath: filePath),
              let attrs = try? FileManager.default.attributesOfItem(atPath: filePath),
              let current = (attrs[.posixPermissions] as? NSNumber)?.intValue,
              current & 0o077 != 0 else { return }
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: filePath)
    }

    // 只有完整读取的任务表才可用于判断断点是否无主。首次启动也保留来历不明的旧文件。
    private(set) var canSweepOrphanParts = false
    private(set) var loadIncomplete = false
    private var mergeRecovery = false
    private(set) var recoveryWriteBlocked = false
    private var recoveryPath: String { filePath + ".recovery" }

    /// 单行字段类型错误时只跳过该行，仍能恢复其余任务。
    private struct Row: Decodable {
        let meta: TaskMeta?

        init(from decoder: Decoder) {
            meta = try? TaskMeta(from: decoder)
        }
    }

    private static func readRows(_ path: String) -> (rows: [TaskMeta], missing: Bool, damaged: Bool, hadCredentials: Bool) {
        do {
            let data = try Data(contentsOf: URL(fileURLWithPath: path))
            let list = try decoder.decode([Row].self, from: data)
            let rows = list.compactMap { $0.meta }.filter { !$0.gid.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            let hadCredentials = rows.contains { $0.urls.contains(where: URLUserInfo.hasCredentials) }
            return (rows.map { sanitizedURLs($0) }, false, rows.count != list.count, hadCredentials)
        } catch CocoaError.fileReadNoSuchFile {
            return ([], true, false, false)
        } catch {
            return ([], false, true, false)
        }
    }

    private func load() {
        let primary = Self.readRows(filePath)
        let recovery = Self.readRows(recoveryPath)
        primaryRows = primary.rows
        recoveryRows = recovery.rows
        primaryMissing = primary.missing
        primaryDamaged = primary.damaged
        recoveryMissing = recovery.missing
        recoveryDamaged = recovery.damaged
        primaryHadCredentials = primary.hadCredentials
        recoveryHadCredentials = recovery.hadCredentials
        loadIncomplete = primary.damaged || recovery.damaged
        canSweepOrphanParts = !loadIncomplete && !primary.missing
        // 主表仍有损坏时，以隔离期间的快照为准，避免恢复已删除的任务。
        for m in recovery.rows { metas[m.gid] = m }
        if !primary.damaged || recovery.missing || recovery.damaged {
            for m in primary.rows { metas[m.gid] = m }
            mergeRecovery = !loadIncomplete && !recovery.missing
        }
        if recovery.damaged {
            do {
                try FileManager.default.copyItem(atPath: recoveryPath, toPath: recoveryPath + ".corrupt-" + UUID().uuidString)
            } catch {
                recoveryWriteBlocked = true
            }
        }
    }

    /// 旧版本可能把带账号密码的地址写进任务表：启动时把“完整可读且含凭据”的那个文件就地脱敏重写。
    /// 主表与 recovery 各自独立判断：一个文件损坏不阻止另一个完好文件的迁移，且绝不动损坏文件。
    private func migrateLegacyCredentialsIfNeeded() {
        guard !recoveryWriteBlocked else { return }
        if !primaryDamaged && !primaryMissing && primaryHadCredentials {
            Self.rewriteSanitized(primaryRows, to: filePath)
        }
        if (primaryDamaged || primaryMissing) && !recoveryDamaged && !recoveryMissing && recoveryHadCredentials {
            Self.rewriteSanitized(recoveryRows, to: recoveryPath)
        }
    }

    private static func rewriteSanitized(_ rows: [TaskMeta], to path: String) {
        do {
            let dir = (path as NSString).deletingLastPathComponent
            if !dir.isEmpty { try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true) }
            let data = try encoder.encode(rows.map { sanitizedURLs($0) })
            let tmp = path + ".tmp"
            try data.write(to: URL(fileURLWithPath: tmp))
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tmp)
            _ = try FileManager.default.replaceItemAt(URL(fileURLWithPath: path), withItemAt: URL(fileURLWithPath: tmp))
        } catch { /* 重写失败不致命：内存中的地址已脱敏，下次正常保存会覆盖 */ }
    }

    public func getMeta(_ gid: String) -> TaskMeta? {
        lock.lock(); defer { lock.unlock() }
        return metas[gid]
    }

    public func all() -> [TaskMeta] {
        lock.lock(); defer { lock.unlock() }
        return Array(metas.values)
    }

    public func addMeta(_ gid: String, meta: TaskMeta) {
        let clean = TaskStore.sanitizedURLs(meta)
        lock.lock()
        metas[gid] = clean
        lock.unlock()
        scheduleSave()
    }

    func markSegmentStarted(_ gid: String) {
        lock.lock()
        guard metas[gid]?.awaitingFirstStart == true else { lock.unlock(); return }
        metas[gid]?.awaitingFirstStart = nil
        lock.unlock()
        scheduleSave()
    }

    public func updateSpeedLimit(_ gid: String, _ limit: Int64) {
        lock.lock()
        guard var m = metas[gid] else { lock.unlock(); return }
        m.speedLimit = max(0, limit)
        metas[gid] = m
        lock.unlock()
        scheduleSave()
    }

    public func updateFinished(_ task: DownloadTaskInfo) {
        lock.lock()
        guard var m = metas[task.gid] else { lock.unlock(); return }
        m.finishedAt = Date()
        m.finalState = task.state.rawValue
        if !task.name.isEmpty { m.name = task.name }
        m.totalLength = task.totalLength
        if task.totalLength > 0 {
            m.completedLength = task.state == .completed ? task.totalLength : min(task.totalLength, max(0, task.completedLength))
        } else {
            m.completedLength = max(0, task.completedLength)
        }
        if let fp = task.filePath, !fp.isEmpty { m.filePath = fp }
        if let dir = task.dir, !dir.isEmpty { m.dir = dir }
        m.errorCode = task.errorCode
        m.errorMessage = task.errorMessage
        if task.isBt { m.isBt = true }
        if let ih = task.infoHash, !ih.isEmpty { m.infoHash = ih.lowercased() }
        if m.urls.isEmpty { m.urls = task.urls.map { URLUserInfo.strippingCredentials($0) } }
        metas[task.gid] = m
        lock.unlock()
        scheduleSave()
    }

    /// 记录 BT 做种中的任务：做种不是终态，finishedAt 保持 nil，用 finalState=seeding 作恢复标记。
    public func updateSeeding(_ task: DownloadTaskInfo) {
        lock.lock()
        guard var m = metas[task.gid] else { lock.unlock(); return }
        m.finalState = TaskState.seeding.rawValue
        m.finishedAt = nil
        if !task.name.isEmpty { m.name = task.name }
        m.totalLength = task.totalLength
        m.completedLength = task.completedLength
        if let fp = task.filePath, !fp.isEmpty { m.filePath = fp }
        if let dir = task.dir, !dir.isEmpty { m.dir = dir }
        if let ih = task.infoHash, !ih.isEmpty { m.infoHash = ih.lowercased() }
        if task.isBt { m.isBt = true }
        m.errorCode = 0
        m.errorMessage = nil
        if m.urls.isEmpty { m.urls = task.urls.map { URLUserInfo.strippingCredentials($0) } }
        metas[task.gid] = m
        lock.unlock()
        scheduleSave()
    }

    /// 已留下终态快照的元数据（本地历史数据源），按完成时间倒序。
    public func finished() -> [TaskMeta] {
        lock.lock(); defer { lock.unlock() }
        return metas.values
            .filter { $0.finishedAt != nil && !($0.finalState ?? "").isEmpty }
            .sorted { ($0.finishedAt ?? Date.distantPast) > ($1.finishedAt ?? Date.distantPast) }
    }

    public func removeMany(_ gids: [String]) -> Int {
        lock.lock()
        var n = 0
        for g in gids {
            if metas.removeValue(forKey: g) != nil { n += 1 }
        }
        lock.unlock()
        if n > 0 { scheduleSave() }
        return n
    }

    public func removeMeta(_ gid: String) {
        lock.lock()
        metas.removeValue(forKey: gid)
        lock.unlock()
        scheduleSave()
    }

    /// 防抖保存：500ms 内多次变更只写一次盘。
    private func scheduleSave() {
        debounceLock.lock()
        debounceGeneration &+= 1
        let generation = debounceGeneration
        debounceTask?.cancel()
        debounceTask = Task.detached { [weak self] in
            do { try await Task.sleep(nanoseconds: 500_000_000) } catch { return }
            guard let self, self.isCurrentDebounce(generation) else { return }
            self.saveNow()
        }
        debounceLock.unlock()
    }

    private func isCurrentDebounce(_ generation: UInt64) -> Bool {
        debounceLock.lock()
        defer { debounceLock.unlock() }
        return debounceGeneration == generation
    }

    public func saveNow() {
        guard !recoveryWriteBlocked else { return }
        writeLock.lock()
        defer { writeLock.unlock() }
        do {
            let destination = loadIncomplete ? recoveryPath : filePath
            let dir = (destination as NSString).deletingLastPathComponent
            if !dir.isEmpty { try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true) }
            lock.lock()
            let ordered = metas.values.sorted { $0.addedAt < $1.addedAt }
            lock.unlock()
            // 落盘一律剥离 Cookie / Authorization（内存里的 metas 保留），地址里的账号密码连内存副本也不保留
            let data = try TaskStore.encoder.encode(ordered.map { TaskStore.persistedMeta($0) })
            let tmp = destination + ".tmp"
            try data.write(to: URL(fileURLWithPath: tmp))
            // tasks.json 含下载历史和请求头，权限收到仅本人可读写
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tmp)
            _ = try FileManager.default.replaceItemAt(URL(fileURLWithPath: destination), withItemAt: URL(fileURLWithPath: tmp))
            if mergeRecovery {
                try FileManager.default.removeItem(atPath: recoveryPath)
                mergeRecovery = false
            }
        } catch { /* 写盘失败不致命，下次再试 */ }
    }
}

/// 删除任务墓碑：记录"用户明确删除过的 URL+目录"哈希。异常退出后 aria2 会话文件会把已删任务重新加载，
/// 引擎启动前用墓碑过滤会话文件阻断回流；同 URL+目录再次添加时撤销。只存哈希，有条目上限。
public final class TombstoneStore: @unchecked Sendable {
    private struct Record: Codable {
        var hash: String = ""
        var removedAt: Date = Date()
    }

    private static let maxRecords = 1000
    private let filePath: String
    private var hashes: [String: Date] = [:]
    private let lock = NSLock()

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .iso8601
        return e
    }()
    private static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    public init(filePath: String) {
        self.filePath = filePath
        load()
    }

    /// 哈希前把地址里的账号密码去掉：任务记录里是脱敏地址，aria2 会话里是原始地址，两边要能对上。
    private static func hashOf(_ url: String, _ dir: String?) -> String {
        let normalized = URLUserInfo.strippingCredentials(url.trimmingCharacters(in: .whitespaces))
        let raw = "\(normalized)|\(dir ?? "")"
        let digest = SHA256.hash(data: Data(raw.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    public func mark(_ urls: [String], _ dir: String?) {
        lock.lock()
        let now = Date()
        var any = false
        for u in urls {
            guard !u.trimmingCharacters(in: .whitespaces).isEmpty else { continue }
            hashes[TombstoneStore.hashOf(u, dir)] = now
            any = true
        }
        if any { trimLocked() }
        lock.unlock()
        if any { save() }
    }

    public func markMany(_ entries: [(urls: [String], dir: String?)]) {
        lock.lock()
        let now = Date()
        var any = false
        for (urls, dir) in entries {
            for u in urls {
                guard !u.trimmingCharacters(in: .whitespaces).isEmpty else { continue }
                hashes[TombstoneStore.hashOf(u, dir)] = now
                any = true
            }
        }
        if any { trimLocked() }
        lock.unlock()
        if any { save() }
    }

    private func trimLocked() {
        if hashes.count <= TombstoneStore.maxRecords { return }
        hashes = Dictionary(hashes.sorted { $0.value > $1.value }.prefix(TombstoneStore.maxRecords).map { ($0.key, $0.value) }, uniquingKeysWith: { _, b in b })
    }

    public func unmark(_ urls: [String], _ dir: String?) {
        var any = false
        lock.lock()
        for u in urls {
            guard !u.trimmingCharacters(in: .whitespaces).isEmpty else { continue }
            if hashes.removeValue(forKey: TombstoneStore.hashOf(u, dir)) != nil { any = true }
        }
        lock.unlock()
        if any { save() }
    }

    /// 过滤 aria2 会话文件（按 URI 首行 + 缩进选项行分块，命中墓碑的块整块移除），返回清除条数。
    public func purgeSessionFile(_ sessionFile: String, extra: [(url: String, dir: String?)]? = nil) -> Int {
        lock.lock()
        defer { lock.unlock() }
        guard FileManager.default.fileExists(atPath: sessionFile) else { return 0 }
        if hashes.isEmpty && (extra == nil || extra!.isEmpty) { return 0 }
        var hits = Set(hashes.keys)
        if let extra {
            for (url, dir) in extra where !url.trimmingCharacters(in: .whitespaces).isEmpty {
                hits.insert(TombstoneStore.hashOf(url, dir))
            }
        }
        do {
            let raw = try String(contentsOfFile: sessionFile, encoding: .utf8)
            let lines = raw.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            var kept: [String] = []
            var purged = 0
            var i = 0
            while i < lines.count {
                var block = [lines[i]]
                i += 1
                while i < lines.count && (lines[i].hasPrefix(" ") || lines[i].hasPrefix("\t")) {
                    block.append(lines[i])
                    i += 1
                }
                let dirLine = block.map { $0.trimmingCharacters(in: .whitespaces) }
                    .first { $0.lowercased().hasPrefix("dir=") }
                let dir = dirLine.map { String($0.dropFirst(4)).trimmingCharacters(in: .whitespaces) }
                if block.contains(where: { matches($0, dir, hits) }) {
                    purged += 1
                    continue
                }
                kept.append(contentsOf: block)
            }
            if purged > 0 {
                let tmp = sessionFile + ".tmp"
                let text = kept.isEmpty ? "" : kept.joined(separator: "\n") + "\n"
                try text.write(to: URL(fileURLWithPath: tmp), atomically: true, encoding: .utf8)
                _ = try FileManager.default.replaceItemAt(URL(fileURLWithPath: sessionFile), withItemAt: URL(fileURLWithPath: tmp))
            }
            return purged
        } catch { return 0 }
    }

    private func matches(_ line: String, _ dir: String?, _ hits: Set<String>) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty || trimmed.hasPrefix("#") { return false }
        for token in trimmed.split(whereSeparator: { $0 == " " || $0 == "\t" }) {
            if hits.contains(TombstoneStore.hashOf(String(token), dir)) { return true }
        }
        return false
    }

    private func load() {
        guard FileManager.default.fileExists(atPath: filePath) else { return }
        do {
            let data = try Data(contentsOf: URL(fileURLWithPath: filePath))
            let list = try TombstoneStore.decoder.decode([Record].self, from: data)
            lock.lock()
            for r in list where !r.hash.isEmpty { hashes[r.hash] = r.removedAt }
            lock.unlock()
        } catch { /* 文件损坏时忽略，重新积累 */ }
    }

    public func save() {
        lock.lock()
        defer { lock.unlock() }
        do {
            let dir = (filePath as NSString).deletingLastPathComponent
            if !dir.isEmpty { try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true) }
            let records = hashes.sorted { $0.value < $1.value }.map { Record(hash: $0.key, removedAt: $0.value) }
            let data = try TombstoneStore.encoder.encode(records)
            let tmp = filePath + ".tmp"
            try data.write(to: URL(fileURLWithPath: tmp))
            _ = try FileManager.default.replaceItemAt(URL(fileURLWithPath: filePath), withItemAt: URL(fileURLWithPath: tmp))
        } catch { /* 写盘失败不致命，下次再试 */ }
    }
}
