import Foundation

/// Progress of one cross-cluster move; persisted so a restart resumes at the same step.
public enum ResubmitStep: String, Codable, CaseIterable, Equatable, Sendable {
    case inspecting
    case picking
    case transferring
    case submitting
    case racing
    case cancellingLoser
    case succeeded
    case failed
    case cancelled

    public var isTerminal: Bool {
        switch self {
        case .succeeded, .failed, .cancelled:
            return true
        case .inspecting, .picking, .transferring, .submitting, .racing, .cancellingLoser:
            return false
        }
    }

    /// Short label shown on the Jobs-tab badge.
    public var displayName: String {
        switch self {
        case .inspecting: return "inspecting"
        case .picking: return "choosing cluster"
        case .transferring: return "transferring"
        case .submitting: return "submitting"
        case .racing: return "queued on both"
        case .cancellingLoser: return "cancelling loser"
        case .succeeded: return "done"
        case .failed: return "failed"
        case .cancelled: return "cancelled"
        }
    }

    /// `true` while the user can still cancel the move (no job has started yet).
    public var isCancellable: Bool {
        switch self {
        case .inspecting, .picking, .transferring, .racing:
            return true
        case .submitting, .cancellingLoser, .succeeded, .failed, .cancelled:
            return false
        }
    }
}

/// Which side of a move a job belongs to.
public enum ResubmitSide: String, Codable, Equatable, Sendable {
    case original
    case copy
}

/// One job (or array) moved from `sourceClusterName` to `destinationClusterName`.
public struct ResubmitMove: Codable, Identifiable, Equatable, Sendable {
    public var id: UUID
    public var sourceClusterID: UUID
    public var sourceClusterName: String
    public var destinationClusterID: UUID?
    public var destinationClusterName: String?
    /// Set by a manual **Move to…**: the only cluster the picker may consider (no ranking).
    public var forcedDestinationID: UUID?
    /// Master job ID on the source cluster (`ArrayJobId` for arrays, otherwise the plain job ID).
    public var originalJobID: String
    public var jobName: String
    public var isArray: Bool
    /// Value of `--array` from the original submit line (for example `0-99%10`), when present.
    public var arrayRange: String?
    public var submitLine: String?
    /// Script path under the logical repository root on the source cluster.
    public var scriptPath: String?
    public var scriptArgs: [String]
    /// Logical repository root on the source cluster.
    public var editRoot: String?
    public var workDir: String?
    /// Re-roots source paths onto the destination cluster's matching storage root; set once a destination is chosen.
    public var pathMapping: PathMapping?
    /// Slurm account for the copy on the destination (`SlurmAccount.translate`); `nil` keeps the submit line's own.
    public var destinationAccount: String?
    public var globusTaskID: String?
    public var copyJobID: String?
    public var loser: ResubmitSide?
    public var step: ResubmitStep
    public var lastError: String?
    /// Last error text already shown to the user, so repeated identical `scancel` failures stay quiet.
    public var lastNotifiedError: String?
    public var warning: String?
    public var emailStatus: String?
    /// Last Globus byte+file counter seen, and when it last changed (stall detection).
    public var progressMarker: Int64?
    public var progressAt: Date?
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        id: UUID = UUID(),
        sourceClusterID: UUID,
        sourceClusterName: String,
        originalJobID: String,
        jobName: String,
        isArray: Bool,
        step: ResubmitStep = .inspecting,
        createdAt: Date,
        updatedAt: Date? = nil
    ) {
        self.id = id
        self.sourceClusterID = sourceClusterID
        self.sourceClusterName = sourceClusterName
        self.destinationClusterID = nil
        self.destinationClusterName = nil
        self.forcedDestinationID = nil
        self.originalJobID = originalJobID
        self.jobName = jobName
        self.isArray = isArray
        self.arrayRange = nil
        self.submitLine = nil
        self.scriptPath = nil
        self.scriptArgs = []
        self.editRoot = nil
        self.workDir = nil
        self.pathMapping = nil
        self.destinationAccount = nil
        self.globusTaskID = nil
        self.copyJobID = nil
        self.loser = nil
        self.step = step
        self.lastError = nil
        self.lastNotifiedError = nil
        self.warning = nil
        self.emailStatus = nil
        self.progressMarker = nil
        self.progressAt = nil
        self.createdAt = createdAt
        self.updatedAt = updatedAt ?? createdAt
    }

    /// Start of every `commentTag`; a pending job whose comment carries it is a copy and never moves again.
    public static let commentTagPrefix = "smon-move:"

    /// `sbatch --comment` value that tags the copy so a restart can find an already-accepted submission.
    public var commentTag: String {
        "\(Self.commentTagPrefix)\(id.uuidString.lowercased())"
    }

    /// One-line Jobs-tab badge for the job on `side` of this move.
    public func badgeText(side: ResubmitSide) -> String {
        switch step {
        case .failed:
            return "Move failed: \(lastError ?? "unknown error")"
        case .cancelled:
            return "Move cancelled"
        case .succeeded:
            return "Move finished"
        case .inspecting, .picking, .transferring, .submitting, .racing, .cancellingLoser:
            switch side {
            case .original:
                return "Moving to \(destinationClusterName ?? "another cluster") · \(step.displayName)"
            case .copy:
                return "Copy of \(originalJobID) from \(sourceClusterName) · \(step.displayName)"
            }
        }
    }

    /// `true` when `jobID` on `clusterID` is this move's original or its copy (one-move rule).
    public func involves(clusterID: UUID, masterJobID: String) -> Bool {
        if clusterID == sourceClusterID, masterJobID == originalJobID {
            return true
        }
        if let destinationClusterID, clusterID == destinationClusterID, let copyJobID, masterJobID == copyJobID {
            return true
        }
        return false
    }
}

/// On-disk shape of `resubmit-moves.json`.
public struct PersistedResubmitState: Codable, Equatable, Sendable {
    public var moves: [ResubmitMove]

    public init(moves: [ResubmitMove] = []) {
        self.moves = moves
    }

    private enum CodingKeys: String, CodingKey {
        case moves
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        moves = try c.decodeIfPresent([ResubmitMove].self, forKey: .moves) ?? []
    }
}

/// Atomic JSON store for `PersistedResubmitState` with bounded history retention.
public final class ResubmitStore: Sendable {
    public static let maxTerminalMoves = 30
    public static let terminalRetentionDays: TimeInterval = 14 * 86_400

    private let fileURL: URL

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    /// Loads persisted moves from disk, returning empty state when absent.
    public func load() throws -> PersistedResubmitState {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return PersistedResubmitState()
        }
        let data = try Data(contentsOf: fileURL)
        return try JSONDecoder().decode(PersistedResubmitState.self, from: data)
    }

    /// Prunes old terminal moves, then atomically writes the state.
    public func save(_ state: PersistedResubmitState, now: Date = Date()) throws {
        let pruned = Self.pruned(state, now: now)
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(pruned).write(to: fileURL, options: .atomic)
    }

    static func pruned(_ state: PersistedResubmitState, now: Date) -> PersistedResubmitState {
        let cutoff = now.addingTimeInterval(-terminalRetentionDays)
        let recentTerminal = state.moves
            .filter { $0.step.isTerminal && $0.updatedAt >= cutoff }
            .sorted { $0.updatedAt > $1.updatedAt }
            .prefix(maxTerminalMoves)
        let keptTerminalIDs = Set(recentTerminal.map(\.id))
        let kept = state.moves.filter { !$0.step.isTerminal || keptTerminalIDs.contains($0.id) }
        return PersistedResubmitState(moves: kept)
    }
}
