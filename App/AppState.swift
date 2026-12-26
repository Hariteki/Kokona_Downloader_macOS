import AppKit
import Combine
import Foundation
import SwiftUI
import KokonaCore

struct TaskItem: Identifiable, Equatable {
    let id: String
    let gid: String
    let taskNumber: Int64
    let name: String
    let state: TaskState
    let totalLength: Int64
    let completedLength: Int64
    let progress: Double
    let downloadSpeed: Int64
    let uploadSpeed: Int64
    let eta: TimeInterval?
    let connections: Int
    let isBt: Bool
    let isVerifying: Bool
    let verifiedLength: Int64
    let numSeeders: Int
    let filePath: String?
    let dir: String?
    let urls: [String]
    let referer: String?
    let errorMessage: String?
    let addedAt: Date
    let finishedAt: Date?
    let split: Int

    init(_ t: DownloadTaskInfo) {
        self.id = t.gid
        self.gid = t.gid
        self.taskNumber = t.taskNumber
        self.name = t.name
        self.state = t.state
        self.totalLength = t.totalLength
        self.completedLength = t.completedLength
        self.progress = t.progress
        self.downloadSpeed = t.downloadSpeed
        self.uploadSpeed = t.uploadSpeed
        self.eta = t.eta
        self.connections = t.connections
        self.isBt = t.isBt
        self.isVerifying = t.isVerifying
        self.verifiedLength = t.verifiedLength
        self.numSeeders = t.numSeeders
        self.filePath = t.filePath
        self.dir = t.dir
        self.urls = t.urls
        self.referer = t.referer
        self.errorMessage = t.errorMessage
        self.addedAt = t.addedAt
        self.finishedAt = t.finishedAt
        self.split = t.split
    }

    /// 校验中显示校验进度，其余显示下载进度。
    var displayProgress: Double {
        if isVerifying && totalLength > 0 {
            return min(1, Double(verifiedLength) / Double(totalLength))
        }
        return progress
    }

    var displayCompletedLength: Int64 {
        isVerifying ? verifiedLength : completedLength
    }
}

struct UserAlert: Identifiable {
    let id = UUID()
    let title: String
    let message: String
}

struct MagnetRequest: Identifiable {
    let id = UUID()
    let magnet: String
    let name: String
    let directory: String
}

enum TaskFilter: String, CaseIterable, Identifiable {
    case all, active, paused, completed, failed

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: return "全部"
        case .active: return "下载中"
        case .paused: return "已暂停"
        case .completed: return "已完成"
        case .failed: return "已失败"
        }
    }

    func matches(_ task: TaskItem) -> Bool {
        switch self {
        case .all: return true
        case .active: return task.state == .active || task.state == .waiting || task.state == .seeding
        case .paused: return task.state == .paused
        case .completed: return task.state == .completed
        case .failed: return task.state == .failed
        }
    }
}

/// 主界面状态：封装 AppHost、轮询快照与各类界面操作。
@MainActor
final class AppState: ObservableObject {
    let host: AppHost

    @Published var settings: AppSettings
    @Published var tasks: [TaskItem] = []
    @Published var filter: TaskFilter = .all
    @Published var searchText: String = ""
    @Published var selectedGid: String?
    @Published var totalSpeed: Int64 = 0
    @Published var activeCount: Int = 0
    @Published var waitingCount: Int = 0
    @Published var stoppedCount: Int = 0
    @Published var isRunning: Bool = false
    @Published var showNewDownload: Bool = false
    @Published var magnetRequest: MagnetRequest?
    @Published var alert: UserAlert?

    var showMainWindowHandler: (() -> Void)?
    var openSettingsHandler: (() -> Void)?

    private var started = false
    private var pollTask: Task<Void, Never>?
    private let refreshCoordinator = SnapshotRefreshCoordinator()
    private var customOrder: [String] = []
    private var previousTasksByGid: [String: TaskItem] = [:]
    private var previousActiveLike: Int = 0
    private var snapshotInitialized = false
    private let magnetGate = MagnetConfirmationGate()
    private var magnetDirectories: [String: String] = [:]
    private var tray: TrayController?
    private var floating: FloatingProgressController?
    private let notifications = NotificationService()
    private static let orderDefaultsKey = "kokona.taskOrder.v1"

    init() {
        let settingsStore = SettingsStore(filePath: AppPaths.settingsFile)
        let taskStore = TaskStore(filePath: AppPaths.tasksFile)
        let tombstones = TombstoneStore(filePath: AppPaths.engineWorkDir + "/tombstones.json")
        self.settings = settingsStore.currentSettings
        self.host = AppHost(settings: settingsStore, taskStore: taskStore, tombstones: tombstones,
                            partsDir: AppPaths.partsDir, engineWorkDir: AppPaths.engineWorkDir,
                            log: { line in AppLog.write(line) })
        if let saved = UserDefaults.standard.stringArray(forKey: AppState.orderDefaultsKey) {
            self.customOrder = saved
        }
    }

    // MARK: - 生命周期

    func start() {
        guard !started else { return }
        started = true

        host.settings.onChanged { [weak self] newSettings in
            Task { @MainActor [weak self] in
                self?.settings = newSettings
            }
        }
        host.api.onMagnetConfirmRequested = { [weak self] magnet in
            Task { @MainActor [weak self] in
                self?.handleMagnet(magnet)
            }
        }
        host.api.onDuplicateTaskNoticeRequested = { [weak self] names in
            Task { @MainActor [weak self] in
                self?.alert = UserAlert(title: "客户端已有该任务", message: names)
            }
        }

        notifications.requestAuthorization()
        tray = TrayController(state: self)
        floating = FloatingProgressController(state: self)
        startPolling()

        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.host.start()
                await MainActor.run {
                    self.isRunning = self.host.api.isListening
                    if let magnet = self.magnetGate.markReady() {
                        self.presentNextMagnet(magnet)
                    }
                    self.refreshMenuState()
                }
            } catch {
                await MainActor.run {
                    self.magnetGate.markNotReady()
                    self.isRunning = self.host.api.isListening
                    let retained = self.magnetGate.hasPending
                        ? "\n通过磁力链接打开的请求已暂存，请重新打开应用后再试。"
                        : ""
                    self.alert = UserAlert(title: "启动失败", message: error.localizedDescription + retained)
                    self.refreshMenuState()
                }
            }
            await self.refreshNow()
        }
    }

    func shutdown() async {
        pollTask?.cancel()
        pollTask = nil
        refreshCoordinator.close()
        await host.shutdown()
        isRunning = false
    }

    private func startPolling() {
        pollTask?.cancel()
        pollTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self, !self.refreshCoordinator.isClosed else { return }
                await self.refreshNow()
                try? await Task.sleep(nanoseconds: 180_000_000)
            }
        }
    }

    /// 手动刷新：与轮询共用串行队列，返回时本次刷新已完成。
    func refreshNow() async {
        let host = self.host
        let coordinator = self.refreshCoordinator
        let task = coordinator.enqueue { [weak self, weak coordinator] in
            guard let self, let coordinator, !coordinator.isClosed else { return }
            let raw = await host.engine.getAllTasks()
            let stat = await host.engine.getGlobalStat()
            guard !coordinator.isClosed else { return }
            await MainActor.run {
                self.applySnapshot(raw, stat: stat, settings: host.settings.currentSettings)
            }
        }
        await task.value
    }

    private func applySnapshot(_ raw: [DownloadTaskInfo], stat: GlobalStat, settings: AppSettings) {
        let old = tasks
        let items = raw.map(TaskItem.init)
        let sorted = sortItems(items)
        if sorted != tasks { tasks = sorted }
        totalSpeed = stat.downloadSpeed
        activeCount = stat.numActive
        waitingCount = stat.numWaiting
        stoppedCount = stat.numStopped
        isRunning = host.api.isListening
        handleNotifications(old: old, new: sorted, settings: settings)
        tray?.update(tasks: sorted, running: isRunning)
        floating?.update(tasks: sorted)
    }

    func refreshMenuState() {
        tray?.update(tasks: tasks, running: isRunning)
    }

    // MARK: - 排序

    private func sortItems(_ items: [TaskItem]) -> [TaskItem] {
        guard !customOrder.isEmpty else { return items }
        var order: [String: Int] = [:]
        for (i, gid) in customOrder.enumerated() { order[gid] = i }
        var engineIndex: [String: Int] = [:]
        for (i, item) in items.enumerated() { engineIndex[item.gid] = i }
        return items.sorted { a, b in
            let ai = order[a.gid]
            let bi = order[b.gid]
            if let ai, let bi { return ai < bi }
            if ai != nil { return true }
            if bi != nil { return false }
            return (engineIndex[a.gid] ?? 0) < (engineIndex[b.gid] ?? 0)
        }
    }

    var filteredTasks: [TaskItem] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return tasks.filter { task in
            guard filter.matches(task) else { return false }
            if query.isEmpty { return true }
            if task.name.lowercased().contains(query) { return true }
            return task.urls.contains { $0.lowercased().contains(query) }
        }
    }

    func count(for filter: TaskFilter) -> Int {
        tasks.filter { filter.matches($0) }.count
    }

    func moveTasks(in visible: [TaskItem], from source: IndexSet, to destination: Int) {
        var gids = visible.map(\.gid)
        gids.move(fromOffsets: source, toOffset: destination)
        applyVisibleOrder(visible: visible, gids: gids)
    }

    func moveTaskBy(gid: String, delta: Int) {
        let visible = filteredTasks
        guard let idx = visible.firstIndex(where: { $0.gid == gid }) else { return }
        let target = idx + delta
        guard target >= 0, target < visible.count else { return }
        var gids = visible.map(\.gid)
        gids.swapAt(idx, target)
        applyVisibleOrder(visible: visible, gids: gids)
    }

    private func applyVisibleOrder(visible: [TaskItem], gids: [String]) {
        let visibleSet = Set(visible.map(\.gid))
        let taskSet = Set(tasks.map(\.gid))
        var base = customOrder.filter { taskSet.contains($0) }
        for t in tasks where !base.contains(t.gid) { base.append(t.gid) }
        var iterator = gids.makeIterator()
        var merged: [String] = []
        for gid in base {
            if visibleSet.contains(gid) {
                if let next = iterator.next() { merged.append(next) }
            } else {
                merged.append(gid)
            }
        }
        while let next = iterator.next() { merged.append(next) }
        customOrder = merged
        UserDefaults.standard.set(customOrder, forKey: AppState.orderDefaultsKey)
        tasks = sortItems(tasks)
    }

    // MARK: - 任务操作

    func pause(_ task: TaskItem) async {
        do { try await host.engine.pause(task.gid) }
        catch { alert = UserAlert(title: "暂停失败", message: error.localizedDescription) }
        await refreshNow()
    }

    func resume(_ task: TaskItem) async {
        do { try await host.engine.resume(task.gid) }
        catch { alert = UserAlert(title: "继续失败", message: error.localizedDescription) }
        await refreshNow()
    }

    func remove(_ task: TaskItem) async {
        do {
            _ = try await host.engine.remove(task.gid)
            customOrder.removeAll { $0 == task.gid }
            UserDefaults.standard.set(customOrder, forKey: AppState.orderDefaultsKey)
        } catch {
            alert = UserAlert(title: "删除失败", message: error.localizedDescription)
        }
        await refreshNow()
    }

    func redownload(_ task: TaskItem) async {
        do { _ = try await host.engine.redownload(task.gid) }
        catch { alert = UserAlert(title: "重新下载失败", message: error.localizedDescription) }
        await refreshNow()
    }

    func pauseAll() async {
        _ = await host.engine.pauseAll()
        await refreshNow()
    }

    func resumeAll() async {
        _ = await host.engine.resumeAll()
        await refreshNow()
    }

    func clearAll() async {
        _ = await host.engine.clearAll()
        customOrder.removeAll()
        UserDefaults.standard.removeObject(forKey: AppState.orderDefaultsKey)
        await refreshNow()
    }

    func revealInFinder(_ task: TaskItem) {
        let fm = FileManager.default
        if let path = task.filePath, !path.isEmpty, fm.fileExists(atPath: path) {
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
        } else if let dir = task.dir, !dir.isEmpty, fm.fileExists(atPath: dir) {
            NSWorkspace.shared.open(URL(fileURLWithPath: dir))
        } else {
            alert = UserAlert(title: "找不到文件", message: "任务尚未生成文件，或文件已被移动。")
        }
    }

    func openDownloadFolder() {
        let dir = host.settings.currentSettings.defaultDownloadDir
        if FileManager.default.fileExists(atPath: dir) {
            NSWorkspace.shared.open(URL(fileURLWithPath: dir))
        } else {
            alert = UserAlert(title: "目录不存在", message: dir)
        }
    }

    func copyToPasteboard(_ string: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(string, forType: .string)
    }

    // MARK: - 新建下载

    func addDownloads(urlsText: String, directory: String?, connections: Int, speedLimitMBText: String) async -> String? {
        var seen = Set<String>()
        let lines = urlsText.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .filter { seen.insert($0).inserted }
        guard !lines.isEmpty else { return "请输入至少一个下载地址" }
        guard let speedLimit = Format.mbPerSecond(from: speedLimitMBText) else {
            return "限速格式不正确：请输入 MB/s 数字或留空"
        }
        let trimmedDir = directory?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let dirArg = trimmedDir.isEmpty ? nil : trimmedDir

        var errors: [String] = []
        var normal: [String] = []
        var magnets: [String] = []
        for line in lines {
            if line.lowercased().hasPrefix("magnet:") {
                magnets.append(line)
                continue
            }
            guard let url = URL(string: line), let scheme = url.scheme?.lowercased(),
                  scheme == "http" || scheme == "https" || scheme == "ftp",
                  let host = url.host, !host.isEmpty else {
                errors.append("不支持的下载地址：\(line)")
                continue
            }
            normal.append(line)
        }

        for line in normal {
            do {
                _ = try await host.addTask(urls: [line], directory: dirArg, connections: connections, speedLimit: speedLimit)
            } catch {
                errors.append(error.localizedDescription)
            }
        }
        if magnets.count == 1 && normal.isEmpty && errors.isEmpty {
            // 走确认闸门：并发到达的磁力排队，不覆盖当前确认窗
            handleMagnet(magnets[0], directory: dirArg)
            return nil
        }
        for magnet in magnets {
            do {
                _ = try await host.addMagnet(magnet, directory: dirArg, speedLimit: speedLimit)
            } catch {
                errors.append(error.localizedDescription)
            }
        }
        await refreshNow()
        return errors.isEmpty ? nil : errors.joined(separator: "\n")
    }

    // MARK: - 磁力确认

    func presentMagnetConfirm(_ magnet: String, directory: String? = nil) {
        if magnetRequest?.magnet == magnet { return }
        let dir = directory ?? host.settings.currentSettings.defaultDownloadDir
        magnetRequest = MagnetRequest(magnet: magnet, name: AppState.magnetDisplayName(magnet), directory: dir)
        showMainWindow()
    }

    func confirmMagnet(_ request: MagnetRequest, directory: String) {
        magnetRequest = nil
        let trimmed = directory.trimmingCharacters(in: .whitespacesAndNewlines)
        Task { [weak self] in
            guard let self else { return }
            do {
                _ = try await self.host.addMagnet(request.magnet, directory: trimmed.isEmpty ? nil : trimmed)
                await self.refreshNow()
            } catch {
                self.alert = UserAlert(title: "添加磁力任务失败", message: error.localizedDescription)
            }
        }
        if let next = magnetGate.finishActive() {
            presentNextMagnet(next)
        }
    }

    func cancelMagnet() {
        magnetRequest = nil
        if let next = magnetGate.finishActive() {
            presentNextMagnet(next)
        }
    }

    static func magnetDisplayName(_ magnet: String) -> String {
        if let comps = URLComponents(string: magnet),
           let dn = comps.queryItems?.first(where: { $0.name == "dn" })?.value,
           !dn.isEmpty {
            return dn
        }
        return "磁力链接"
    }

    func handleOpenURL(_ url: URL) {
        guard url.scheme?.lowercased() == "magnet" else { return }
        handleMagnet(url.absoluteString)
    }

    /// 所有磁力入口统一经闸门排队，避免覆盖正在展示的确认窗。
    private func handleMagnet(_ magnet: String, directory: String? = nil) {
        if let directory, !directory.isEmpty {
            magnetDirectories[magnet] = directory
        }
        if let next = magnetGate.receive(magnet) {
            presentNextMagnet(next)
        }
    }

    private func presentNextMagnet(_ magnet: String) {
        let directory = magnetDirectories.removeValue(forKey: magnet)
        presentMagnetConfirm(magnet, directory: directory)
    }

    // MARK: - 设置

    func openSettings() {
        openSettingsHandler?()
    }

    func showMainWindow() {
        showMainWindowHandler?()
    }

    func saveSettings(_ draft: AppSettings) -> String? {
        let dir = draft.defaultDownloadDir.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !dir.isEmpty else { return "默认下载目录不能为空" }
        do {
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        } catch {
            return "无法创建下载目录：\(error.localizedDescription)"
        }
        let maxC = max(1, min(32, draft.maxConcurrentDownloads))
        let conns = max(1, min(64, draft.defaultConnections))
        let speed = max(0, draft.globalSpeedLimit)
        let btPort = max(1024, min(65535, draft.btPort))
        let seedRatio = max(0, draft.seedRatio)
        let seedTime = max(0, draft.seedTimeMinutes)

        let current = host.settings.currentSettings
        var resolvedLaunch = current.launchAtStartup
        if draft.launchAtStartup != current.launchAtStartup {
            if let err = LoginItemService.setEnabled(draft.launchAtStartup) { return err }
            resolvedLaunch = draft.launchAtStartup
        }

        host.settings.update { s in
            var changed = false
            if s.defaultDownloadDir != dir { s.defaultDownloadDir = dir; changed = true }
            if s.maxConcurrentDownloads != maxC { s.maxConcurrentDownloads = maxC; changed = true }
            if s.defaultConnections != conns { s.defaultConnections = conns; changed = true }
            if s.notificationsEnabled != draft.notificationsEnabled { s.notificationsEnabled = draft.notificationsEnabled; changed = true }
            if s.theme != draft.theme { s.theme = draft.theme; changed = true }
            if s.themeColorId != draft.themeColorId { s.themeColorId = draft.themeColorId; changed = true }
            if s.globalSpeedLimit != speed { s.globalSpeedLimit = speed; changed = true }
            if s.interceptBrowserDownloads != draft.interceptBrowserDownloads { s.interceptBrowserDownloads = draft.interceptBrowserDownloads; changed = true }
            if s.minimizeToTrayOnClose != draft.minimizeToTrayOnClose { s.minimizeToTrayOnClose = draft.minimizeToTrayOnClose; changed = true }
            if s.launchAtStartup != resolvedLaunch { s.launchAtStartup = resolvedLaunch; changed = true }
            if s.http2Enabled != draft.http2Enabled { s.http2Enabled = draft.http2Enabled; changed = true }
            if s.btEnabled != draft.btEnabled { s.btEnabled = draft.btEnabled; changed = true }
            if s.btPort != btPort { s.btPort = btPort; changed = true }
            if s.btSeedEnabled != draft.btSeedEnabled { s.btSeedEnabled = draft.btSeedEnabled; changed = true }
            if s.seedRatio != seedRatio { s.seedRatio = seedRatio; changed = true }
            if s.seedTimeMinutes != seedTime { s.seedTimeMinutes = seedTime; changed = true }
            if s.btTrackersEnabled != draft.btTrackersEnabled { s.btTrackersEnabled = draft.btTrackersEnabled; changed = true }
            return changed
        }
        self.settings = host.settings.currentSettings
        return nil
    }

    // MARK: - 通知

    private func handleNotifications(old: [TaskItem], new: [TaskItem], settings: AppSettings) {
        let oldActive = previousActiveLike
        defer {
            previousTasksByGid = Dictionary(uniqueKeysWithValues: new.map { ($0.gid, $0) })
            previousActiveLike = new.filter { $0.state == .active || $0.state == .waiting || $0.state == .seeding }.count
        }
        guard snapshotInitialized else {
            snapshotInitialized = true
            return
        }
        guard settings.notificationsEnabled else { return }
        let oldMap = Dictionary(uniqueKeysWithValues: old.map { ($0.gid, $0) })
        for t in new {
            guard t.state == .completed || t.state == .failed else { continue }
            guard let prev = oldMap[t.gid], prev.state != t.state else { continue }
            guard NotificationRules.shouldNotify(finishedAt: t.finishedAt ?? Date()) else { continue }
            if t.state == .completed {
                notifications.send(title: "下载完成", body: t.name.isEmpty ? t.gid : t.name)
            } else {
                let reason = t.errorMessage ?? "未知错误"
                notifications.send(title: "下载失败", body: "\(t.name)\n\(reason)")
            }
        }
        let newActive = new.filter { $0.state == .active || $0.state == .waiting || $0.state == .seeding }.count
        if oldActive > 0 && newActive == 0 && new.count > 1
            && new.allSatisfy({ $0.state == .completed || $0.state == .failed })
            && new.contains(where: { $0.state == .completed }) {
            notifications.send(title: "全部下载完成", body: "共 \(new.count) 个任务已结束")
        }
    }
}
