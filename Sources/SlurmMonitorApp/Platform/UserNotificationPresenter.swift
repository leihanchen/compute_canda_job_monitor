import AppKit
import Foundation
import SlurmMonitorCore
import UserNotifications

/// User response actions forwarded from macOS notification banners.
enum NotificationUserAction: Sendable {
    case chooseAgent(UUID, CodingAgentKind)
    case skip(UUID)
    case openApp
}

/// Delivers macOS local notifications for failed jobs and auto-debug prompts when running inside a `.app` bundle.
enum UserNotificationPresenter {
    private static let choiceCategoryID = "AUTO_DEBUG_CHOICE"
    private static let fixCodexActionID = "FIX_WITH_CODEX"
    private static let fixGrokActionID = "FIX_WITH_GROK"
    private static let skipActionID = "SKIP_AUTO_DEBUG"
    private static let sessionIDUserInfoKey = "sessionID"

    private final class NotificationDelegate: NSObject, UNUserNotificationCenterDelegate, @unchecked Sendable {
        let actionHandler: @Sendable (NotificationUserAction) -> Void

        init(actionHandler: @escaping @Sendable (NotificationUserAction) -> Void) {
            self.actionHandler = actionHandler
        }

        func userNotificationCenter(
            _ center: UNUserNotificationCenter,
            willPresent notification: UNNotification,
            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
        ) {
            completionHandler([.banner, .list, .sound])
        }

        func userNotificationCenter(
            _ center: UNUserNotificationCenter,
            didReceive response: UNNotificationResponse,
            withCompletionHandler completionHandler: @escaping () -> Void
        ) {
            let actionIdentifier = response.actionIdentifier
            let sessionIDString = response.notification.request.content.userInfo[sessionIDUserInfoKey] as? String
            let sessionID = sessionIDString.flatMap(UUID.init(uuidString:))
            let handler = actionHandler

            switch actionIdentifier {
            case fixCodexActionID:
                if let sessionID {
                    handler(.chooseAgent(sessionID, .codex))
                }
            case fixGrokActionID:
                if let sessionID {
                    handler(.chooseAgent(sessionID, .grokBuild))
                }
            case skipActionID:
                if let sessionID {
                    handler(.skip(sessionID))
                }
            case UNNotificationDefaultActionIdentifier:
                handler(.openApp)
            default:
                break
            }
            completionHandler()
        }
    }

    @MainActor
    private static var delegateStorage: NotificationDelegate?

    private static var isBundledApp: Bool {
        Bundle.main.bundleURL.pathExtension == "app" && Bundle.main.bundleIdentifier != nil
    }

    /// Registers notification categories and delegate callbacks when running inside the signed `.app` bundle.
    @MainActor
    static func configure(actionHandler: @escaping @Sendable (NotificationUserAction) -> Void) {
        guard isBundledApp else { return }

        let center = UNUserNotificationCenter.current()
        let codexAction = UNNotificationAction(
            identifier: fixCodexActionID,
            title: "Fix with Codex",
            options: [.foreground]
        )
        let grokAction = UNNotificationAction(
            identifier: fixGrokActionID,
            title: "Fix with Grok Build",
            options: [.foreground]
        )
        let skipAction = UNNotificationAction(
            identifier: skipActionID,
            title: "Skip",
            options: [.destructive]
        )
        let category = UNNotificationCategory(
            identifier: choiceCategoryID,
            actions: [codexAction, grokAction, skipAction],
            intentIdentifiers: [],
            options: []
        )
        center.setNotificationCategories([category])

        let delegate = NotificationDelegate(actionHandler: actionHandler)
        delegateStorage = delegate
        center.delegate = delegate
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
        if notification.promptsToDebug, let sessionID = notification.sessionID {
            content.categoryIdentifier = choiceCategoryID
            content.userInfo = [sessionIDUserInfoKey: sessionID.uuidString]
        }

        let scope = notification.sessionID?.uuidString ?? "general"
        let identifier = "auto-debug-\(scope)-\(UUID().uuidString)"
        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { _ in }
    }
}
