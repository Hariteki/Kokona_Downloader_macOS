import Foundation

/// UI 快照刷新串行器：轮询和手动刷新共用一条 FIFO 链，旧快照不会晚于新快照应用。
final class SnapshotRefreshCoordinator: @unchecked Sendable {
    private let lock = NSLock()
    private var tail: Task<Void, Never>?
    private var closed = false

    /// 队列是否已关闭（在途刷新 apply 前会复查）。
    var isClosed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return closed
    }

    /// 排入一次刷新，等前一次完成后才执行；队列已关闭则跳过。返回的任务在本次刷新结束时完成。
    @discardableResult
    func enqueue(_ operation: @escaping @Sendable () async -> Void) -> Task<Void, Never> {
        lock.lock()
        let previous = tail
        let task = Task { [weak self] in
            if let previous { await previous.value }
            guard let self, !self.isClosed else { return }
            await operation()
        }
        tail = task
        lock.unlock()
        return task
    }

    func close() {
        lock.lock()
        closed = true
        lock.unlock()
    }
}
