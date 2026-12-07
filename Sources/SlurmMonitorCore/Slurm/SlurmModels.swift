import Foundation

/// Normalized Slurm job lifecycle state.
public enum JobState: String, Codable, Hashable, Sendable {
    case running
    case pending
    case completing
    case completed
    case failed
    case timeout
    case outOfMemory
    case cancelled
    case other

    /// Initializes a `JobState` from a raw Slurm state string (e.g. `"CANCELLED by 123"`).
    public init(slurm: String) {
        let firstWord = slurm
            .split(whereSeparator: \.isWhitespace)
            .first
            .map { String($0).uppercased() } ?? ""

        switch firstWord {
        case "RUNNING":
            self = .running
        case "PENDING":
            self = .pending
        case "COMPLETING":
            self = .completing
        case "COMPLETED":
            self = .completed
        case "FAILED", "NODE_FAIL", "BOOT_FAIL":
            self = .failed
        case "TIMEOUT", "DEADLINE":
            self = .timeout
        case "OUT_OF_MEMORY":
            self = .outOfMemory
        case "CANCELLED":
            self = .cancelled
        default:
            self = .other
        }
    }

    /// Returns `true` when the state represents a finished job.
    public var isTerminal: Bool {
        switch self {
        case .completed, .failed, .timeout, .outOfMemory, .cancelled:
            return true
        case .running, .pending, .completing, .other:
            return false
        }
    }
}

/// Active or pending Slurm job parsed from `squeue`.
public struct ActiveJob: Codable, Identifiable, Hashable, Sendable {
    public var id: String
    public var name: String
    public var state: JobState
    public var partition: String
    public var account: String
    public var elapsed: TimeInterval?
    public var timeLimit: TimeInterval?
    public var nodes: Int?
    public var cpus: Int?
    public var memory: String?
    public var gpus: Int?
    public var reasonOrNodes: String
    public var submitTime: Date?
    public var startTime: Date?
    public var workDir: String?
    public var estimatedStart: Date?
    /// Slurm comment, read only when it carries a cross-cluster resubmission tag (`smon-move:<uuid>`).
    public var comment: String?

    public init(
        id: String,
        name: String,
        state: JobState,
        partition: String,
        account: String,
        elapsed: TimeInterval? = nil,
        timeLimit: TimeInterval? = nil,
        nodes: Int? = nil,
        cpus: Int? = nil,
        memory: String? = nil,
        gpus: Int? = nil,
        reasonOrNodes: String,
        submitTime: Date? = nil,
        startTime: Date? = nil,
        workDir: String? = nil,
        estimatedStart: Date? = nil,
        comment: String? = nil
    ) {
        self.id = id
        self.name = name
        self.state = state
        self.partition = partition
        self.account = account
        self.elapsed = elapsed
        self.timeLimit = timeLimit
        self.nodes = nodes
        self.cpus = cpus
        self.memory = memory
        self.gpus = gpus
        self.reasonOrNodes = reasonOrNodes
        self.submitTime = submitTime
        self.startTime = startTime
        self.workDir = workDir
        self.estimatedStart = estimatedStart
        self.comment = comment
    }
}

/// Recently terminated Slurm job parsed from `sacct`.
public struct EndedJob: Codable, Identifiable, Hashable, Sendable {
    public var id: String
    public var name: String
    public var state: JobState
    public var exitCode: String
    public var endTime: Date?
    public var elapsed: TimeInterval?
    public var rawState: String?

    public init(
        id: String,
        name: String,
        state: JobState,
        exitCode: String,
        endTime: Date? = nil,
        elapsed: TimeInterval? = nil,
        rawState: String? = nil
    ) {
        self.id = id
        self.name = name
        self.state = state
        self.exitCode = exitCode
        self.endTime = endTime
        self.elapsed = elapsed
        self.rawState = rawState
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, state, exitCode, endTime, elapsed, rawState
    }

    /// Decodes `EndedJob` while defaulting `rawState` to `nil` for legacy cached snapshots.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        state = try c.decode(JobState.self, forKey: .state)
        exitCode = try c.decode(String.self, forKey: .exitCode)
        endTime = try c.decodeIfPresent(Date.self, forKey: .endTime)
        elapsed = try c.decodeIfPresent(TimeInterval.self, forKey: .elapsed)
        rawState = try c.decodeIfPresent(String.self, forKey: .rawState)
    }

    /// First whitespace-delimited uppercase token of `rawState` (e.g. `"CANCELLED"` from `"CANCELLED by 123"`).
    public var rawStatePrimaryToken: String? {
        guard let rawState else { return nil }
        let token = rawState
            .split(whereSeparator: \.isWhitespace)
            .first
            .map { String($0).uppercased() }
        guard let token, !token.isEmpty else { return nil }
        return token
    }

    /// Returns `true` when the job failed with `"FAILED"` (excluding `NODE_FAIL`, `BOOT_FAIL`, etc.) and a non-zero exit code.
    public var isAutoDebugEligibleBugFailure: Bool {
        let primary = rawStatePrimaryToken ?? (state == .failed ? "FAILED" : "")
        return primary == "FAILED"
            && exitCode.trimmingCharacters(in: .whitespacesAndNewlines) != "0:0"
    }

    /// Returns `true` when the user can manually launch debugging on this ended job (`FAILED`, `TIMEOUT`, `OUT_OF_MEMORY`).
    public var isManualDebugEligible: Bool {
        state == .failed || state == .timeout || state == .outOfMemory
    }

    /// Array master job ID when `id` follows `<master>_<taskIndex>` without heterogeneous `+` suffixes.
    public var arrayMasterID: String? {
        arrayComponents?.master
    }

    /// Array task index when `id` follows `<master>_<taskIndex>` without heterogeneous `+` suffixes.
    public var arrayTaskIndex: String? {
        arrayComponents?.index
    }

    private var arrayComponents: (master: String, index: String)? {
        let parts = id.split(separator: "_", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        let master = String(parts[0])
        let suffix = String(parts[1])
        guard !master.isEmpty, !suffix.isEmpty, !suffix.contains("+") else {
            return nil
        }
        return (master, suffix)
    }
}

/// Point-in-time snapshot of active and recently ended jobs on one cluster.
public struct ClusterSnapshot: Codable, Hashable, Sendable {
    public var clusterID: UUID
    public var fetchedAt: Date
    public var active: [ActiveJob]
    public var ended: [EndedJob]

    public init(
        clusterID: UUID,
        fetchedAt: Date,
        active: [ActiveJob] = [],
        ended: [EndedJob] = []
    ) {
        self.clusterID = clusterID
        self.fetchedAt = fetchedAt
        self.active = active
        self.ended = ended
    }
}
