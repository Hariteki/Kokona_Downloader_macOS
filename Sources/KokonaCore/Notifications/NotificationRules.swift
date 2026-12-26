import Foundation

public enum NotificationRules {
    /// 只通知窗口期内完成的任务：重启后 aria2 会重新上报历史任务，据此避免通知回放。
    public static func shouldNotify(finishedAt: Date?, now: Date = Date(), window: TimeInterval = 30) -> Bool {
        guard let finishedAt else { return false }
        return now.timeIntervalSince(finishedAt) <= window
    }
}
