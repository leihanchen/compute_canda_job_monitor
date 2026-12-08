#if os(Linux)
import Crypto
#else
import CryptoKit
#endif
import Foundation

/// Identifies a unique debug session ownership scope per cluster and canonical job script.
public struct SessionKey: Codable, Hashable, Sendable {
    public var clusterID: UUID
    public var canonicalScriptPath: String

    public init(clusterID: UUID, canonicalScriptPath: String) {
        self.clusterID = clusterID
        self.canonicalScriptPath = canonicalScriptPath
    }

    /// Lowercase 32-character SHA-256 hex prefix of `canonicalScriptPath` used for remote directory naming.
    public var scriptHash: String {
        let digest = SHA256.hash(data: Data(canonicalScriptPath.utf8))
        let hex = digest.prefix(16).map { byte in
            let str = String(byte, radix: 16, uppercase: false)
            return str.count == 1 ? "0" + str : str
        }.joined()
        return hex
    }

    /// Filename component of `canonicalScriptPath` for display in UI and notifications.
    public var scriptDisplayName: String {
        let name = (canonicalScriptPath as NSString).lastPathComponent
        return name.isEmpty ? canonicalScriptPath : name
    }

    /// Stable key (`"<clusterID>:<scriptHash>"`) used to persist shared agent session IDs per script.
    public var persistenceKey: String {
        "\(clusterID.uuidString.lowercased()):\(scriptHash)"
    }
}

/// Inspected metadata and log tail for a single failed Slurm job or array task.
public struct FailedTaskSpec: Codable, Identifiable, Hashable, Sendable {
    public var id: String { jobID }

    public var jobID: String
    public var jobName: String
    public var rawState: String
    public var exitCode: String
    public var submitTime: Date?
    public var startTime: Date?
    public var endTime: Date?
    public var workDir: String
    public var canonicalScriptPath: String
    public var editRoot: String
    public var submitLine: String?
    public var scriptArgs: [String]
    public var logPaths: [String]
    public var logTail: String
    public var arrayMasterID: String?
    public var arrayTaskIndex: String?

    public init(
        jobID: String,
        jobName: String,
        rawState: String,
        exitCode: String,
        submitTime: Date? = nil,
        startTime: Date? = nil,
        endTime: Date? = nil,
        workDir: String,
        canonicalScriptPath: String,
        editRoot: String,
        submitLine: String? = nil,
        scriptArgs: [String] = [],
        logPaths: [String] = [],
        logTail: String = "",
        arrayMasterID: String? = nil,
        arrayTaskIndex: String? = nil
    ) {
        self.jobID = jobID
        self.jobName = jobName
        self.rawState = rawState
        self.exitCode = exitCode
        self.submitTime = submitTime
        self.startTime = startTime
        self.endTime = endTime
        self.workDir = workDir
        self.canonicalScriptPath = canonicalScriptPath
        self.editRoot = editRoot
        self.submitLine = submitLine
        self.scriptArgs = scriptArgs
        self.logPaths = logPaths
        self.logTail = logTail
        self.arrayMasterID = arrayMasterID
        self.arrayTaskIndex = arrayTaskIndex
    }
}

/// Delivery state of the summary notification email.
public enum EmailDeliveryState: Codable, Hashable, Sendable {
    case pending
    case sent(Date)
    case failed(String)
    case skippedNoEmail
}

/// Details explaining why a remote coding agent failed preflight or runtime checks.
public struct AgentUnavailableInfo: Error, Codable, Hashable, Sendable {
    public var agent: CodingAgentKind
    public var clusterName: String
    public var reason: String
    public var remediation: String
    public var isSandboxRestriction: Bool

    public init(
        agent: CodingAgentKind,
        clusterName: String,
        reason: String,
        remediation: String,
        isSandboxRestriction: Bool = false
    ) {
        self.agent = agent
        self.clusterName = clusterName
        self.reason = reason
        self.remediation = remediation
        self.isSandboxRestriction = isSandboxRestriction
    }
}

/// Transient in-app UI error prompt surfaced when a remote coding agent fails preflight or runtime availability checks.
public struct AgentUnavailableAlert: Identifiable, Equatable, Sendable {
    public var id: UUID
    public var sessionID: UUID
    public var scriptDisplayName: String
    public var info: AgentUnavailableInfo

    public init(
        id: UUID = UUID(),
        sessionID: UUID,
        scriptDisplayName: String,
        info: AgentUnavailableInfo
    ) {
        self.id = id
        self.sessionID = sessionID
        self.scriptDisplayName = scriptDisplayName
        self.info = info
    }
}

/// Structured outcome summary produced by a completed or failed debugging round.
public struct DebugRoundSummary: Codable, Hashable, Sendable {
    public var round: Int
    public var agent: CodingAgentKind
    public var verdict: String
    public var rootCause: String
    public var summary: String
    public var filesModified: [String]
    public var verificationNotes: String
    public var diffStat: String?
    public var diffExcerpt: String?
    public var remoteRoundDir: String?
    public var completedAt: Date
    public var resubmittedJobIDs: [String]

    public init(
        round: Int,
        agent: CodingAgentKind,
        verdict: String,
        rootCause: String,
        summary: String,
        filesModified: [String] = [],
        verificationNotes: String = "",
        diffStat: String? = nil,
        diffExcerpt: String? = nil,
        remoteRoundDir: String? = nil,
        completedAt: Date = Date(),
        resubmittedJobIDs: [String] = []
    ) {
        self.round = round
        self.agent = agent
        self.verdict = verdict
        self.rootCause = rootCause
        self.summary = summary
        self.filesModified = filesModified
        self.verificationNotes = verificationNotes
        self.diffStat = diffStat
        self.diffExcerpt = diffExcerpt
        self.remoteRoundDir = remoteRoundDir
        self.completedAt = completedAt
        self.resubmittedJobIDs = resubmittedJobIDs
    }

    private enum CodingKeys: String, CodingKey {
        case round
        case agent
        case verdict
        case rootCause
        case summary
        case filesModified
        case verificationNotes
        case diffStat
        case diffExcerpt
        case remoteRoundDir
        case completedAt
        case resubmittedJobIDs
    }

    /// Decodes `DebugRoundSummary` while defaulting `resubmittedJobIDs` to `[]` for older persisted sessions.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        round = try c.decode(Int.self, forKey: .round)
        agent = try c.decode(CodingAgentKind.self, forKey: .agent)
        verdict = try c.decode(String.self, forKey: .verdict)
        rootCause = try c.decode(String.self, forKey: .rootCause)
        summary = try c.decode(String.self, forKey: .summary)
        filesModified = try c.decodeIfPresent([String].self, forKey: .filesModified) ?? []
        verificationNotes = try c.decodeIfPresent(String.self, forKey: .verificationNotes) ?? ""
        diffStat = try c.decodeIfPresent(String.self, forKey: .diffStat)
        diffExcerpt = try c.decodeIfPresent(String.self, forKey: .diffExcerpt)
        remoteRoundDir = try c.decodeIfPresent(String.self, forKey: .remoteRoundDir)
        completedAt = try c.decode(Date.self, forKey: .completedAt)
        resubmittedJobIDs = try c.decodeIfPresent([String].self, forKey: .resubmittedJobIDs) ?? []
    }
}

/// Lifecycle phase of a per-script `DebugSession`.
public enum DebugSessionPhase: Codable, Hashable, Sendable {
    case awaitingUserChoice(deadline: Date?, isManual: Bool)
    case waitingForClusterLogin(selectedAgent: CodingAgentKind)
    case preflightChecking(agent: CodingAgentKind)
    case agentUnavailable(AgentUnavailableInfo)
    case debugging(agent: CodingAgentKind, round: Int, remoteRoundDir: String, pid: Int?, progress: String?)
    case awaitingBatchApproval(agent: CodingAgentKind, round: Int, remoteRoundDir: String, summary: DebugRoundSummary)
    case watchingResubmitted
    case completed
    case skipped(reason: String)
    case needsHumanAttention(reason: String)

    /// `true` only for terminal resolved/skipped states eligible for history pruning.
    public var isTerminal: Bool {
        switch self {
        case .completed, .skipped:
            return true
        case .awaitingUserChoice,
             .waitingForClusterLogin,
             .preflightChecking,
             .agentUnavailable,
             .debugging,
             .awaitingBatchApproval,
             .watchingResubmitted,
             .needsHumanAttention:
            return false
        }
    }
}

/// Persistent auto-debug session grouping all failed tasks sharing `(clusterID, canonicalScriptPath)`.
public struct DebugSession: Codable, Identifiable, Hashable, Sendable {
    public var id: UUID
    public var key: SessionKey
    public var clusterName: String
    public var clusterUsername: String
    public var workDir: String
    public var editRoot: String
    public var currentRound: Int
    public var maxRounds: Int
    public var phase: DebugSessionPhase
    public var attachedTasks: [FailedTaskSpec]
    public var agentSessionID: String?
    public var agentSessionIDsByAgent: [CodingAgentKind: String]
    public var launchedTaskIDs: [String]
    public var resubmittedSourceJobIDs: [String]
    public var resubmittedJobIDs: [String]
    public var fixCompletedAt: Date?
    public var scriptModified: Bool
    public var rounds: [DebugRoundSummary]
    public var emailState: EmailDeliveryState
    public var suppressedBeforeSubmitTime: Date?
    public var suppressedArrayMasterIDs: [String]
    public var suppressedCount: Int
    public var createdAt: Date
    public var updatedAt: Date
    public var isArchived: Bool

    public init(
        id: UUID = UUID(),
        key: SessionKey,
        clusterName: String,
        clusterUsername: String,
        workDir: String,
        editRoot: String,
        currentRound: Int = 1,
        maxRounds: Int = 2,
        phase: DebugSessionPhase,
        attachedTasks: [FailedTaskSpec] = [],
        agentSessionID: String? = nil,
        agentSessionIDsByAgent: [CodingAgentKind: String] = [:],
        launchedTaskIDs: [String] = [],
        resubmittedSourceJobIDs: [String] = [],
        resubmittedJobIDs: [String] = [],
        fixCompletedAt: Date? = nil,
        scriptModified: Bool = false,
        rounds: [DebugRoundSummary] = [],
        emailState: EmailDeliveryState = .pending,
        suppressedBeforeSubmitTime: Date? = nil,
        suppressedArrayMasterIDs: [String] = [],
        suppressedCount: Int = 0,
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        isArchived: Bool = false
    ) {
        self.id = id
        self.key = key
        self.clusterName = clusterName
        self.clusterUsername = clusterUsername
        self.workDir = workDir
        self.editRoot = editRoot
        self.currentRound = currentRound
        self.maxRounds = maxRounds
        self.phase = phase
        self.attachedTasks = attachedTasks
        self.agentSessionID = agentSessionID
        var seededIDsByAgent = agentSessionIDsByAgent
        if seededIDsByAgent.isEmpty,
           let legacy = agentSessionID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !legacy.isEmpty,
           let lastAgent = rounds.last?.agent {
            seededIDsByAgent[lastAgent] = legacy
        }
        self.agentSessionIDsByAgent = seededIDsByAgent
        self.launchedTaskIDs = launchedTaskIDs
        self.resubmittedSourceJobIDs = resubmittedSourceJobIDs
        self.resubmittedJobIDs = resubmittedJobIDs
        self.fixCompletedAt = fixCompletedAt
        self.scriptModified = scriptModified
        self.rounds = rounds
        self.emailState = emailState
        self.suppressedBeforeSubmitTime = suppressedBeforeSubmitTime
        self.suppressedArrayMasterIDs = suppressedArrayMasterIDs
        self.suppressedCount = suppressedCount
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.isArchived = isArchived
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case key
        case clusterName
        case clusterUsername
        case workDir
        case editRoot
        case currentRound
        case maxRounds
        case phase
        case attachedTasks
        case agentSessionID
        case agentSessionIDsByAgent
        case launchedTaskIDs
        case resubmittedSourceJobIDs
        case resubmittedJobIDs
        case fixCompletedAt
        case scriptModified
        case rounds
        case emailState
        case suppressedBeforeSubmitTime
        case suppressedArrayMasterIDs
        case suppressedCount
        case createdAt
        case updatedAt
        case isArchived
    }

    /// Decodes `DebugSession` while keeping backward compatibility with older persisted snapshots.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        key = try c.decode(SessionKey.self, forKey: .key)
        clusterName = try c.decode(String.self, forKey: .clusterName)
        clusterUsername = try c.decode(String.self, forKey: .clusterUsername)
        workDir = try c.decodeIfPresent(String.self, forKey: .workDir) ?? ""
        editRoot = try c.decodeIfPresent(String.self, forKey: .editRoot) ?? ""
        currentRound = try c.decodeIfPresent(Int.self, forKey: .currentRound) ?? 1
        maxRounds = try c.decodeIfPresent(Int.self, forKey: .maxRounds) ?? 2
        phase = try c.decode(DebugSessionPhase.self, forKey: .phase)
        attachedTasks = try c.decodeIfPresent([FailedTaskSpec].self, forKey: .attachedTasks) ?? []
        agentSessionID = try c.decodeIfPresent(String.self, forKey: .agentSessionID)
        var decodedIDsByAgent = try c.decodeIfPresent([CodingAgentKind: String].self, forKey: .agentSessionIDsByAgent) ?? [:]
        launchedTaskIDs = try c.decodeIfPresent([String].self, forKey: .launchedTaskIDs) ?? []
        resubmittedSourceJobIDs = try c.decodeIfPresent([String].self, forKey: .resubmittedSourceJobIDs) ?? []
        resubmittedJobIDs = try c.decodeIfPresent([String].self, forKey: .resubmittedJobIDs) ?? []
        fixCompletedAt = try c.decodeIfPresent(Date.self, forKey: .fixCompletedAt)
        scriptModified = try c.decodeIfPresent(Bool.self, forKey: .scriptModified) ?? false
        rounds = try c.decodeIfPresent([DebugRoundSummary].self, forKey: .rounds) ?? []
        emailState = try c.decodeIfPresent(EmailDeliveryState.self, forKey: .emailState) ?? .pending
        suppressedBeforeSubmitTime = try c.decodeIfPresent(Date.self, forKey: .suppressedBeforeSubmitTime)
        suppressedArrayMasterIDs = try c.decodeIfPresent([String].self, forKey: .suppressedArrayMasterIDs) ?? []
        suppressedCount = try c.decodeIfPresent(Int.self, forKey: .suppressedCount) ?? 0
        createdAt = try c.decode(Date.self, forKey: .createdAt)
        updatedAt = try c.decode(Date.self, forKey: .updatedAt)
        isArchived = try c.decodeIfPresent(Bool.self, forKey: .isArchived) ?? false

        if decodedIDsByAgent.isEmpty,
           let legacy = agentSessionID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !legacy.isEmpty,
           let lastAgent = rounds.last?.agent {
            decodedIDsByAgent[lastAgent] = legacy
        }
        agentSessionIDsByAgent = decodedIDsByAgent
    }

    /// Returns the stored conversation/thread ID scoped to `agent`, falling back to legacy `agentSessionID` when safe.
    public func agentSessionID(for agent: CodingAgentKind) -> String? {
        if let specific = agentSessionIDsByAgent[agent]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !specific.isEmpty {
            return specific
        }
        if agentSessionIDsByAgent.isEmpty,
           let legacy = agentSessionID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !legacy.isEmpty {
            if let lastAgent = rounds.last?.agent {
                return lastAgent == agent ? legacy : nil
            }
            if agent == .codex && legacy.hasPrefix("smon-") {
                return nil
            }
            return legacy
        }
        return nil
    }
}

/// On-disk snapshot of seen ended job IDs and auto-debug sessions.
public struct PersistedDebugState: Codable, Equatable, Sendable {
    public var seenEndedJobIDs: [UUID: [String]]
    public var sessions: [DebugSession]
    public var scriptAgentSessions: [String: [CodingAgentKind: String]]

    public init(
        seenEndedJobIDs: [UUID: [String]] = [:],
        sessions: [DebugSession] = [],
        scriptAgentSessions: [String: [CodingAgentKind: String]] = [:]
    ) {
        self.seenEndedJobIDs = seenEndedJobIDs
        self.sessions = sessions
        self.scriptAgentSessions = scriptAgentSessions
    }

    private enum CodingKeys: String, CodingKey {
        case seenEndedJobIDs
        case sessions
        case scriptAgentSessions
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        seenEndedJobIDs = try c.decodeIfPresent([UUID: [String]].self, forKey: .seenEndedJobIDs) ?? [:]
        sessions = try c.decodeIfPresent([DebugSession].self, forKey: .sessions) ?? []
        scriptAgentSessions = try c.decodeIfPresent([String: [CodingAgentKind: String]].self, forKey: .scriptAgentSessions) ?? [:]
    }
}

/// Atomic JSON store for `PersistedDebugState` with bounded history retention.
public final class DebugSessionStore: Sendable {
    public static let maxSeenIDsPerCluster = 1_000
    public static let maxTerminalSessions = 30
    public static let terminalRetentionDays: TimeInterval = 14 * 86_400

    private let fileURL: URL

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    /// Merges `additionalIDs` into `existing` while preserving all `activeSnapshotIDs` and capping only historical IDs.
    public static func mergeAndCapSeenIDs(
        existing: [String],
        activeSnapshotIDs: Set<String>,
        additionalIDs: [String],
        maxHistoricalNonSnapshot: Int = maxSeenIDsPerCluster
    ) -> [String] {
        var merged: [String] = []
        merged.reserveCapacity(existing.count + additionalIDs.count)
        var seen = Set<String>()
        seen.reserveCapacity(existing.count + additionalIDs.count)

        for id in existing where !id.isEmpty && !seen.contains(id) {
            seen.insert(id)
            merged.append(id)
        }
        for id in additionalIDs where !id.isEmpty && !seen.contains(id) {
            seen.insert(id)
            merged.append(id)
        }

        let limit = max(0, maxHistoricalNonSnapshot)
        let nonSnapshotCount = merged.reduce(0) { count, id in
            activeSnapshotIDs.contains(id) ? count : count + 1
        }
        guard nonSnapshotCount > limit else {
            return merged
        }

        var toDrop = nonSnapshotCount - limit
        var result: [String] = []
        result.reserveCapacity(merged.count - toDrop)
        for id in merged {
            if activeSnapshotIDs.contains(id) {
                result.append(id)
            } else if toDrop > 0 {
                toDrop -= 1
            } else {
                result.append(id)
            }
        }
        return result
    }

    /// Loads persisted debug state from disk, returning empty state when absent.
    public func load() throws -> PersistedDebugState {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return PersistedDebugState()
        }
        let data = try Data(contentsOf: fileURL)
        return try JSONDecoder().decode(PersistedDebugState.self, from: data)
    }

    /// Prunes stale terminal/archived sessions and caps non-active seen IDs before atomically saving.
    public func save(
        _ state: PersistedDebugState,
        now: Date = Date(),
        protectedEndedIDs: [UUID: Set<String>] = [:]
    ) throws {
        let pruned = Self.prunedState(state, now: now, protectedEndedIDs: protectedEndedIDs)
        let parentDirectory = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: parentDirectory,
            withIntermediateDirectories: true
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(pruned)
        try data.write(to: fileURL, options: .atomic)
    }

    private static func prunedState(
        _ state: PersistedDebugState,
        now: Date,
        protectedEndedIDs: [UUID: Set<String>] = [:]
    ) -> PersistedDebugState {
        let cappedSeen = Dictionary(uniqueKeysWithValues: state.seenEndedJobIDs.map { clusterID, ids in
            let protected = protectedEndedIDs[clusterID] ?? []
            let merged = mergeAndCapSeenIDs(
                existing: ids,
                activeSnapshotIDs: protected,
                additionalIDs: [],
                maxHistoricalNonSnapshot: maxSeenIDsPerCluster
            )
            return (clusterID, merged)
        })

        let cutoff = now.addingTimeInterval(-terminalRetentionDays)
        var keptUnprunableIDs = Set<UUID>()
        var prunable: [DebugSession] = []

        for session in state.sessions {
            if !session.isArchived && !session.phase.isTerminal {
                keptUnprunableIDs.insert(session.id)
            } else if session.updatedAt >= cutoff {
                prunable.append(session)
            }
        }

        let keptTerminalIDs = Set(
            prunable
                .sorted { $0.updatedAt > $1.updatedAt }
                .prefix(maxTerminalSessions)
                .map(\.id)
        )

        let keptSessions = state.sessions.filter {
            keptUnprunableIDs.contains($0.id) || keptTerminalIDs.contains($0.id)
        }

        return PersistedDebugState(
            seenEndedJobIDs: cappedSeen,
            sessions: keptSessions,
            scriptAgentSessions: state.scriptAgentSessions
        )
    }
}
