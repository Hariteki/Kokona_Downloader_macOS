import Foundation

/// 一批任务结束时的汇总通知（纯逻辑，便于单测）。
public struct FinishSummary: Equatable, Sendable {
    public let title: String
    public let body: String

    public init(title: String, body: String) {
        self.title = title
        self.body = body
    }
}

public enum NotificationRules {
    /// 只通知窗口期内完成的任务：重启后 aria2 会重新上报历史任务，据此避免通知回放。
    public static func shouldNotify(finishedAt: Date?, now: Date = Date(), window: TimeInterval = 30) -> Bool {
        guard let finishedAt else { return false }
        return now.timeIntervalSince(finishedAt) <= window
    }

    /// 汇总通知判定：上一轮还有活跃任务（active/waiting/seeding），这一轮全部结束，且本轮新结算了 ≥2 个任务才发。
    /// - 只统计“本轮新结算”的终态（上一轮非终态 → 这一轮 completed/failed），历史已完成任务不计入。
    /// - 全部成功才叫“全部下载完成”；混有失败时如实说几个完成几个失败。
    public static func finishSummary(previous: [String: TaskState],
                                     current: [(gid: String, state: TaskState)]) -> FinishSummary? {
        let activeStates: Set<TaskState> = [.active, .waiting, .seeding]
        let terminalStates: Set<TaskState> = [.completed, .failed]
        let prevHadActive = previous.values.contains { activeStates.contains($0) }
        let currentHasActive = current.contains { activeStates.contains($0.state) }
        guard prevHadActive, !currentHasActive else { return nil }
        guard current.allSatisfy({ $0.state == .completed || $0.state == .failed }) else { return nil }
        var completed = 0
        var failed = 0
        for item in current {
            guard let prev = previous[item.gid], !terminalStates.contains(prev), prev != item.state else { continue }
            if item.state == .completed { completed += 1 }
            if item.state == .failed { failed += 1 }
        }
        let newlyFinished = completed + failed
        guard newlyFinished >= 2 else { return nil }
        if failed == 0 {
            return FinishSummary(title: "全部下载完成", body: "共 \(newlyFinished) 个任务已完成")
        }
        return FinishSummary(title: "下载任务已结束", body: "共 \(newlyFinished) 个任务：\(completed) 个完成，\(failed) 个失败")
    }
}
