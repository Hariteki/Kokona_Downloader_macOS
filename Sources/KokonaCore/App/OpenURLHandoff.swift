import Foundation

/// 打开链接转发器：AppState 还没注入时先缓存 open URL，注入后按顺序重放。
final class OpenURLRelay: @unchecked Sendable {
    typealias Handler = @MainActor (URL) -> Void

    private let lock = NSLock()
    private var handler: Handler?
    private var pending: [URL] = []

    var pendingCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return pending.count
    }

    @MainActor
    func attach(_ handler: @escaping Handler) {
        lock.lock()
        self.handler = handler
        let queued = pending
        pending.removeAll()
        lock.unlock()
        for url in queued {
            handler(url)
        }
    }

    @MainActor
    func receive(_ url: URL) {
        lock.lock()
        let handler = self.handler
        if handler == nil {
            pending.append(url)
        }
        lock.unlock()
        handler?(url)
    }
}

/// 确认时可以改目录，限速始终沿用提交该链接时的选择。
struct MagnetRequest: Identifiable {
    let id = UUID()
    let magnet: String
    let directory: String
    let speedLimit: Int64

    var name: String {
        if let comps = URLComponents(string: magnet),
           let dn = comps.queryItems?.first(where: { $0.name == "dn" })?.value,
           !dn.isEmpty {
            return dn
        }
        return "磁力链接"
    }
}

/// 磁力确认闸门：host 未就绪或已有确认窗时先把磁力按到达顺序暂存，逐个展示，不丢弃。
final class MagnetConfirmationGate {
    private var ready = false
    private var pending: [MagnetRequest] = []
    private var active: String?

    var isReady: Bool { ready }
    var pendingMagnets: [String] { pending.map(\.magnet) }
    var activeMagnet: String? { active }
    var hasPending: Bool { !pending.isEmpty }

    /// 收到磁力：可立即展示时返回它，暂存或重复时返回 nil。
    @discardableResult
    func receive(_ magnet: String, directory: String = "", speedLimit: Int64 = 0) -> MagnetRequest? {
        guard magnet != active, !pending.contains(where: { $0.magnet == magnet }) else { return nil }
        let request = MagnetRequest(magnet: magnet, directory: directory, speedLimit: speedLimit)
        guard ready, active == nil else {
            pending.append(request)
            return nil
        }
        active = magnet
        return request
    }

    func markReady() -> MagnetRequest? {
        ready = true
        return takeNext()
    }

    func markNotReady() {
        ready = false
    }

    func finishActive() -> MagnetRequest? {
        active = nil
        return takeNext()
    }

    private func takeNext() -> MagnetRequest? {
        guard ready, active == nil, !pending.isEmpty else { return nil }
        let request = pending.removeFirst()
        active = request.magnet
        return request
    }
}
