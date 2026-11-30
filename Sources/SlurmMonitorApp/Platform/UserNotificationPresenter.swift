import Foundation
import SlurmMonitorCore
import UserNotifications

/// Delivers macOS local notifications for auto-debug prompts when running inside a `.app` bundle.
enum UserNotificationPresenter {
    private static var isBundledApp: Bool {
        Bundle.main.bundleURL.pathExtension == "app" && Bundle.main.bundleIdentifier != nil
    }

    /// Requests user notification permission once when running inside the signed `.app` bundle.
    static func requestAuthorizationIfBundled() {
        guard isBundledApp else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    /// Posts an alert notification for `notification`, safely no-oping in CLI / `swift test` runs.
    static func post(_ notification: AutoDebugNotification) {
        guard isBundledApp else { return }

        let content = UNMutableNotificationContent()
        content.title = notification.title
        content.body = notification.body
        content.sound = .default

        let identifier = "auto-debug-\(notification.sessionID.uuidString)-\(UUID().uuidString)"
        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { _ in }
    }
}
