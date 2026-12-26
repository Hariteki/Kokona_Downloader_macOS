import Foundation
import UserNotifications

/// 系统本地通知封装（失败静默，不影响主流程）。
final class NotificationService: @unchecked Sendable {
    private let center = UNUserNotificationCenter.current()

    func requestAuthorization() {
        guard Bundle.main.bundleIdentifier != nil else { return }
        center.requestAuthorization(options: [.alert, .sound]) { granted, error in
            let err = error?.localizedDescription ?? "none"
            AppLog.write("通知授权结果: granted=\(granted) error=\(err)")
        }
    }

    func send(title: String, body: String) {
        guard Bundle.main.bundleIdentifier != nil else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let req = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        center.add(req) { error in
            if let error {
                AppLog.write("通知发送失败: \(title) error=\(error.localizedDescription)")
            } else {
                AppLog.write("通知已发送: \(title) - \(body)")
            }
        }
    }
}
