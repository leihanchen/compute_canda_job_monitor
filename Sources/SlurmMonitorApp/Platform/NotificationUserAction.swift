import Foundation
import SlurmMonitorCore

/// User response actions forwarded from desktop notification banners.
enum NotificationUserAction: Sendable {
    case chooseAgent(UUID, CodingAgentKind)
    case skip(UUID)
    case openApp
}
