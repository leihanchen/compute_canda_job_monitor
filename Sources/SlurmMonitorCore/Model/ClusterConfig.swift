import Foundation

/// Transport method used to query Slurm status on a cluster.
public enum ConnectionMethodKind: String, Codable, Hashable, Sendable {
    case sharedSSH
}

/// Configuration for a monitored Slurm cluster.
public struct ClusterConfig: Codable, Identifiable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var host: String
    public var username: String
    public var sshAlias: String?
    public var identityFile: String?
    public var enabled: Bool
    public var methods: [ConnectionMethodKind]
    public var requiresKey: Bool

    public init(
        id: UUID = UUID(),
        name: String,
        host: String,
        username: String,
        sshAlias: String? = nil,
        identityFile: String? = nil,
        enabled: Bool = true,
        methods: [ConnectionMethodKind] = [.sharedSSH],
        requiresKey: Bool = false
    ) {
        self.id = id
        self.name = name
        self.host = host
        self.username = username
        self.sshAlias = sshAlias
        self.identityFile = identityFile
        self.enabled = enabled
        self.methods = methods
        self.requiresKey = requiresKey
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        // Keep the cluster and any supported methods when loading retired method IDs.
        let methods = try container.decode([String].self, forKey: .methods)
            .compactMap(ConnectionMethodKind.init(rawValue:))
        self.init(
            id: try container.decode(UUID.self, forKey: .id),
            name: try container.decode(String.self, forKey: .name),
            host: try container.decode(String.self, forKey: .host),
            username: try container.decode(String.self, forKey: .username),
            sshAlias: try container.decodeIfPresent(String.self, forKey: .sshAlias),
            identityFile: try container.decodeIfPresent(String.self, forKey: .identityFile),
            enabled: try container.decode(Bool.self, forKey: .enabled),
            methods: methods,
            requiresKey: try container.decode(Bool.self, forKey: .requiresKey)
        )
    }

    /// SSH destination passed to `ssh` invocations, preferring `sshAlias` when configured.
    public var sshTarget: String {
        sshAlias ?? "\(username)@\(host)"
    }

    /// Deterministic SSH config alias derived from the cluster name.
    public var generatedAlias: String {
        let sanitized = name
            .lowercased()
            .replacingOccurrences(of: "[^a-z0-9-]", with: "-", options: .regularExpression)
        return "smon-\(sanitized)"
    }

    /// Returns `true` when any connection-defining property differs from `other`.
    public func hasConnectionChange(comparedTo other: ClusterConfig) -> Bool {
        sshTarget != other.sshTarget
            || generatedAlias != other.generatedAlias
            || host != other.host
            || username != other.username
            || identityFile != other.identityFile
            || methods != other.methods
            || requiresKey != other.requiresKey
    }
}
