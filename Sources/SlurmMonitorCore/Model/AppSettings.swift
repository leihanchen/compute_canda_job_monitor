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

/// TLS transport mode for outbound SMTP summary emails.
public enum SMTPSecurity: String, Codable, CaseIterable, Identifiable, Sendable {
    case startTLS
    case sslTLS

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .startTLS:
            return "STARTTLS (587)"
        case .sslTLS:
            return "SSL/TLS (465)"
        }
    }

    public var shortLabel: String {
        switch self {
        case .startTLS:
            return "STARTTLS"
        case .sslTLS:
            return "SSL/TLS"
        }
    }

    public var defaultPort: Int {
        switch self {
        case .startTLS:
            return 587
        case .sslTLS:
            return 465
        }
    }
}

/// How long a job may sit pending on one cluster before automatic cross-cluster resubmission starts.
public enum ResubmitWaitInterval: Int, Codable, CaseIterable, Identifiable, Sendable {
    case hours12 = 12
    case hours18 = 18
    case hours24 = 24
    case hours36 = 36
    case hours48 = 48

    public var id: Int { rawValue }

    public var seconds: TimeInterval {
        TimeInterval(rawValue) * 3_600
    }

    public var displayName: String {
        "\(rawValue) hours"
    }
}

/// One allocation that carries a different project group name on each cluster,
/// for example `["nibi": "def-wangcs", "tamia": "aip-wangcs"]`.
public struct ProjectGroupPairing: Codable, Equatable, Sendable {
    /// Cluster name → project group.
    public var groupsByCluster: [String: String]

    public init(_ groupsByCluster: [String: String] = [:]) {
        self.groupsByCluster = groupsByCluster
    }

    /// The group on `destination` that names the same allocation as `group` on `source`, if this pairing says so.
    /// Cluster names compare case-insensitively.
    public func pairedGroup(for group: String, from source: String, to destination: String) -> String? {
        func entry(_ cluster: String) -> String? {
            groupsByCluster.first { $0.key.caseInsensitiveCompare(cluster) == .orderedSame }?.value
        }
        guard entry(source) == group else { return nil }
        return entry(destination)
    }

    /// Parses the Settings text `nibi=def-wangcs, tamia=aip-wangcs`: at least two entries, distinct clusters, no empty side.
    public init?(parsing text: String) {
        var groups: [String: String] = [:]
        for entry in text.split(separator: ",") {
            let sides = entry.split(separator: "=", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespaces) }
            guard sides.count == 2, !sides[0].isEmpty, !sides[1].isEmpty,
                  !groups.keys.contains(where: { $0.caseInsensitiveCompare(sides[0]) == .orderedSame })
            else {
                return nil
            }
            groups[sides[0]] = sides[1]
        }
        guard groups.count >= 2 else { return nil }
        self.init(groups)
    }

    /// The Settings text, entries sorted by cluster name.
    public var text: String {
        groupsByCluster.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ", ")
    }
}

/// Slurm account names on Alliance clusters: a plain project group (`aip-wangcs`) or the group with a
/// `_cpu`/`_gpu` suffix (`def-wangcs_gpu`), depending on the cluster.
public enum SlurmAccount {
    private static let suffixes = ["_cpu", "_gpu"]

    /// `def-wangcs_gpu` → `def-wangcs`; a plain account is its own group.
    public static func group(of account: String) -> String {
        for suffix in suffixes where account.hasSuffix(suffix) {
            return String(account.dropLast(suffix.count))
        }
        return account
    }

    /// The account to charge on `destination` for a job charged to `account` on `source`.
    /// The group goes through `pairings`; the destination's associations decide plain or `_gpu`/`_cpu`
    /// (`_gpu` when the job requests GPUs). When neither is known there, the source's naming style is kept.
    public static func translate(
        _ account: String,
        from source: String,
        to destination: String,
        pairings: [ProjectGroupPairing],
        destinationAccounts: [String],
        usesGPUs: Bool
    ) -> String {
        let group = group(of: account)
        let target = pairings.lazy.compactMap { $0.pairedGroup(for: group, from: source, to: destination) }.first ?? group
        let suffixed = target + (usesGPUs ? "_gpu" : "_cpu")
        if destinationAccounts.contains(suffixed) { return suffixed }
        if destinationAccounts.contains(target) { return target }
        return account == group ? target : suffixed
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
    public var shareSessionPerScript: Bool
    public var emailNotificationsEnabled: Bool
    public var notificationEmail: String
    public var smtpHost: String
    public var smtpPort: Int
    public var smtpSecurity: SMTPSecurity
    public var smtpUsername: String
    public var smtpFromAddress: String
    public var autoResubmitEnabled: Bool
    public var autoResubmitWaitInterval: ResubmitWaitInterval
    public var emailResubmitFailuresEnabled: Bool
    /// Project groups that name the same allocation on different clusters; see `ProjectGroupPairing`.
    public var projectGroupPairings: [ProjectGroupPairing]

    /// `true` when a failed resubmission step should also send email (checkbox on and a recipient is saved).
    public var shouldEmailResubmitFailures: Bool {
        emailResubmitFailuresEnabled
            && !notificationEmail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public init(
        refreshIntervalMinutes: Int = 5,
        stayAwakeWhilePluggedIn: Bool = false,
        launchAtLogin: Bool = false,
        showInDock: Bool = true,
        autoDebugEnabled: Bool = false,
        defaultCodingAgent: CodingAgentKind = .codex,
        autoStartDelaySeconds: Int = 0,
        maxAutoDebugRounds: Int = 2,
        allowUnsandboxedCodex: Bool = false,
        shareSessionPerScript: Bool = true,
        emailNotificationsEnabled: Bool? = nil,
        notificationEmail: String = "",
        smtpHost: String = "",
        smtpPort: Int = 587,
        smtpSecurity: SMTPSecurity = .startTLS,
        smtpUsername: String = "",
        smtpFromAddress: String = "",
        autoResubmitEnabled: Bool = false,
        autoResubmitWaitInterval: ResubmitWaitInterval = .hours24,
        emailResubmitFailuresEnabled: Bool = false,
        projectGroupPairings: [ProjectGroupPairing] = []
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
        self.shareSessionPerScript = shareSessionPerScript
        self.emailNotificationsEnabled = emailNotificationsEnabled
            ?? !notificationEmail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        self.notificationEmail = notificationEmail
        self.smtpHost = smtpHost
        self.smtpPort = smtpPort
        self.smtpSecurity = smtpSecurity
        self.smtpUsername = smtpUsername
        self.smtpFromAddress = smtpFromAddress
        self.autoResubmitEnabled = autoResubmitEnabled
        self.autoResubmitWaitInterval = autoResubmitWaitInterval
        self.emailResubmitFailuresEnabled = emailResubmitFailuresEnabled
        self.projectGroupPairings = projectGroupPairings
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
        case shareSessionPerScript
        case emailNotificationsEnabled
        case notificationEmail
        case smtpHost
        case smtpPort
        case smtpSecurity
        case smtpUsername
        case smtpFromAddress
        case autoResubmitEnabled
        case autoResubmitWaitInterval
        case emailResubmitFailuresEnabled
        case projectGroupPairings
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
        shareSessionPerScript = try c.decodeIfPresent(Bool.self, forKey: .shareSessionPerScript)
            ?? defaults.shareSessionPerScript
        let decodedNotificationEmail = try c.decodeIfPresent(String.self, forKey: .notificationEmail)
            ?? defaults.notificationEmail
        emailNotificationsEnabled = try c.decodeIfPresent(Bool.self, forKey: .emailNotificationsEnabled)
            ?? !decodedNotificationEmail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        notificationEmail = decodedNotificationEmail
        smtpHost = try c.decodeIfPresent(String.self, forKey: .smtpHost) ?? defaults.smtpHost
        smtpPort = try c.decodeIfPresent(Int.self, forKey: .smtpPort) ?? defaults.smtpPort
        smtpSecurity = try c.decodeIfPresent(SMTPSecurity.self, forKey: .smtpSecurity) ?? defaults.smtpSecurity
        smtpUsername = try c.decodeIfPresent(String.self, forKey: .smtpUsername) ?? defaults.smtpUsername
        smtpFromAddress = try c.decodeIfPresent(String.self, forKey: .smtpFromAddress) ?? defaults.smtpFromAddress
        autoResubmitEnabled = try c.decodeIfPresent(Bool.self, forKey: .autoResubmitEnabled)
            ?? defaults.autoResubmitEnabled
        autoResubmitWaitInterval = try c.decodeIfPresent(ResubmitWaitInterval.self, forKey: .autoResubmitWaitInterval)
            ?? defaults.autoResubmitWaitInterval
        emailResubmitFailuresEnabled = try c.decodeIfPresent(Bool.self, forKey: .emailResubmitFailuresEnabled)
            ?? defaults.emailResubmitFailuresEnabled
        projectGroupPairings = try c.decodeIfPresent([ProjectGroupPairing].self, forKey: .projectGroupPairings)
            ?? defaults.projectGroupPairings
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
