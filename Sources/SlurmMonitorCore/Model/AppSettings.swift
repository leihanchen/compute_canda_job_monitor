import Foundation

/// Coding agent CLI selectable for automated failed-job debugging.
public enum CodingAgentKind: String, Codable, CaseIterable, Identifiable, CodingKeyRepresentable, Sendable {
    case codex
    case grokBuild

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .codex:
            return "Codex"
        case .grokBuild:
            return "Grok Build"
        }
    }
}

/// Global application preferences persisted in `UserDefaults`.
public struct AppSettings: Codable, Equatable, Sendable {
    private static let storageKey = "appSettings"

    public var refreshIntervalMinutes: Int
    public var stayAwakeWhilePluggedIn: Bool
    public var launchAtLogin: Bool
    /// Shows the app icon in the Dock (in addition to the menu bar item).
    public var showInDock: Bool
    public var autoDebugEnabled: Bool
    public var defaultCodingAgent: CodingAgentKind
    public var autoStartDelaySeconds: Int
    public var maxAutoDebugRounds: Int
    public var allowUnsandboxedCodex: Bool
    public var notificationEmail: String
    public var himalayaAccount: String

    public init(
        refreshIntervalMinutes: Int = 5,
        stayAwakeWhilePluggedIn: Bool = false,
        launchAtLogin: Bool = false,
        showInDock: Bool = true,
        autoDebugEnabled: Bool = false,
        defaultCodingAgent: CodingAgentKind = .codex,
        autoStartDelaySeconds: Int = 180,
        maxAutoDebugRounds: Int = 2,
        allowUnsandboxedCodex: Bool = false,
        notificationEmail: String = "",
        himalayaAccount: String = ""
    ) {
        self.refreshIntervalMinutes = refreshIntervalMinutes
        self.stayAwakeWhilePluggedIn = stayAwakeWhilePluggedIn
        self.launchAtLogin = launchAtLogin
        self.showInDock = showInDock
        self.autoDebugEnabled = autoDebugEnabled
        self.defaultCodingAgent = defaultCodingAgent
        self.autoStartDelaySeconds = autoStartDelaySeconds
        self.maxAutoDebugRounds = maxAutoDebugRounds
        self.allowUnsandboxedCodex = allowUnsandboxedCodex
        self.notificationEmail = notificationEmail
        self.himalayaAccount = himalayaAccount
    }

    private enum CodingKeys: String, CodingKey {
        case refreshIntervalMinutes
        case stayAwakeWhilePluggedIn
        case launchAtLogin
        case showInDock
        case autoDebugEnabled
        case defaultCodingAgent
        case autoStartDelaySeconds
        case maxAutoDebugRounds
        case allowUnsandboxedCodex
        case notificationEmail
        case himalayaAccount
    }

    /// Missing keys fall back to defaults so settings saved by older versions still load.
    public init(from decoder: Decoder) throws {
        let defaults = AppSettings()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        refreshIntervalMinutes = try c.decodeIfPresent(Int.self, forKey: .refreshIntervalMinutes)
            ?? defaults.refreshIntervalMinutes
        stayAwakeWhilePluggedIn = try c.decodeIfPresent(Bool.self, forKey: .stayAwakeWhilePluggedIn)
            ?? defaults.stayAwakeWhilePluggedIn
        launchAtLogin = try c.decodeIfPresent(Bool.self, forKey: .launchAtLogin) ?? defaults.launchAtLogin
        showInDock = try c.decodeIfPresent(Bool.self, forKey: .showInDock) ?? defaults.showInDock
        autoDebugEnabled = try c.decodeIfPresent(Bool.self, forKey: .autoDebugEnabled)
            ?? defaults.autoDebugEnabled
        defaultCodingAgent = try c.decodeIfPresent(CodingAgentKind.self, forKey: .defaultCodingAgent)
            ?? defaults.defaultCodingAgent
        autoStartDelaySeconds = try c.decodeIfPresent(Int.self, forKey: .autoStartDelaySeconds)
            ?? defaults.autoStartDelaySeconds
        maxAutoDebugRounds = try c.decodeIfPresent(Int.self, forKey: .maxAutoDebugRounds)
            ?? defaults.maxAutoDebugRounds
        allowUnsandboxedCodex = try c.decodeIfPresent(Bool.self, forKey: .allowUnsandboxedCodex)
            ?? defaults.allowUnsandboxedCodex
        notificationEmail = try c.decodeIfPresent(String.self, forKey: .notificationEmail)
            ?? defaults.notificationEmail
        himalayaAccount = try c.decodeIfPresent(String.self, forKey: .himalayaAccount)
            ?? defaults.himalayaAccount
    }

    /// Loads saved settings from `defaults`, returning defaults when absent or unreadable.
    public static func load(from defaults: UserDefaults = .standard) -> AppSettings {
        guard let data = defaults.data(forKey: storageKey),
              let decoded = try? JSONDecoder().decode(AppSettings.self, from: data) else {
            return AppSettings()
        }
        return decoded
    }

    /// Persists settings to `defaults` under the `"appSettings"` key.
    public func save(to defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(self) {
            defaults.set(data, forKey: Self.storageKey)
        }
    }
}
