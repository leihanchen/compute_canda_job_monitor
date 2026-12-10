import Foundation

/// A pending job (or whole pending array) that has waited long enough to move.
public struct EligibleJob: Equatable, Sendable {
    public var cluster: ClusterConfig
    public var masterJobID: String
    public var jobName: String
    public var isArray: Bool
    public var tasks: [ActiveJob]
}

/// One cluster in the manual **Move to…** menu; `unavailableReason` is set when it cannot be chosen right now.
public struct MoveDestination: Equatable, Sendable {
    public var cluster: ClusterConfig
    public var unavailableReason: String?

    public var displayLabel: String {
        unavailableReason.map { "\(cluster.name) — \($0)" } ?? cluster.name
    }
}

/// Decides which pending jobs may start a cross-cluster move.
public enum ResubmitEligibility {
    /// `"123"`, `"123_5"`, and `"123_[0-9%2]"` map to `"123"`; heterogeneous (`+`) or non-numeric IDs map to `nil`.
    public static func masterID(of jobID: String) -> String? {
        let digits = jobID.prefix(while: \.isNumber)
        guard !digits.isEmpty else { return nil }
        let rest = jobID.dropFirst(digits.count)
        guard rest.isEmpty || rest.hasPrefix("_") else { return nil }
        return String(digits)
    }

    /// Every visible active row of `masterJobID` on `view`.
    public static func tasks(of masterJobID: String, in view: ClusterView) -> [ActiveJob] {
        (view.snapshot?.active ?? []).filter { masterID(of: $0.id) == masterJobID }
    }

    /// The other enabled clusters for the manual menu. Path, account and headroom problems are only known after
    /// the repository is inspected, so they surface as a failed move rather than here.
    public static func moveDestinations(
        from source: ClusterConfig,
        clusters: [ClusterView],
        collections: GlobusCollections
    ) -> [MoveDestination] {
        clusters.filter { $0.config.enabled && $0.config.id != source.id }.map { view in
            let reason: String?
            if view.status != .live {
                reason = "not logged in"
            } else if collections.collectionID(forCluster: view.config.name) == nil {
                reason = "no Globus collection configured"
            } else {
                reason = nil
            }
            return MoveDestination(cluster: view.config, unavailableReason: reason)
        }
    }

    /// The exact Slurm id to pass to `scancel` for this Jobs-tab card. Array subset cards such as
    /// `27766987_[3-5]` or `27897095_[1]` are cancelled as written, never reduced to the master id.
    public static func scancelJobID(for job: ActiveJob) -> String {
        job.id
    }

    /// `true` when the Jobs-tab **Cancel job** control may run `scancel` (cluster live, job not finished).
    public static func canCancelJob(state: JobState, clusterStatus: ClusterStatus) -> Bool {
        !state.isTerminal && clusterStatus == .live
    }

    public static func canCancelMove(step: ResubmitStep, jobState: JobState?) -> Bool {
        step.isCancellable && (step != .racing || jobState == .pending)
    }

    /// `true` when a job is held for a cluster-local predecessor (`squeue` reason, `--dependency`/`-d`, or scontrol).
    public static func hasDependency(reason: String? = nil, submitLine: String? = nil, scontrolDependency: String? = nil) -> Bool {
        if let reason, reason.range(of: "dependency", options: .caseInsensitive) != nil {
            return true
        }
        if let submitLine {
            let tokens = ShellQuoting.tokenize(submitLine)
            for token in tokens {
                if token == "--dependency" || token == "-d" { return true }
                if token.hasPrefix("--dependency=") || token.hasPrefix("-d=") { return true }
            }
        }
        if let raw = scontrolDependency {
            let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !value.isEmpty, value != "(null)", value.uppercased() != "N/A", value != "*" {
                return true
            }
        }
        return false
    }

    /// `true` when the user may start a move by hand: every visible task is pending, none is an app-made copy,
    /// and no move for it is active or finished (a failed or cancelled one without a copy may be retried).
    public static func canMoveManually(masterJobID: String, in view: ClusterView, moves: [ResubmitMove]) -> Bool {
        guard view.config.enabled, view.status == .live else { return false }
        let tasks = tasks(of: masterJobID, in: view)
        guard !tasks.isEmpty, tasks.allSatisfy({ $0.state == .pending }),
              !tasks.contains(where: { $0.comment?.contains(ResubmitMove.commentTagPrefix) == true })
        else { return false }
        return !moves.contains { move in
            move.involves(clusterID: view.config.id, masterJobID: masterJobID)
                && !((move.step == .failed || move.step == .cancelled) && move.copyJobID == nil)
        }
    }

    /// Seconds still needed after the earliest task `submitTime` (the same clock `eligibleJobs` uses) to reach
    /// `waitInterval`. `0` when the wait has elapsed; `nil` when no submit time is known.
    public static func remainingWait(
        masterJobID: String,
        in view: ClusterView,
        waitInterval: TimeInterval,
        now: Date
    ) -> TimeInterval? {
        let tasks = tasks(of: masterJobID, in: view)
        guard let submitted = tasks.compactMap(\.submitTime).min() else { return nil }
        return max(0, waitInterval - now.timeIntervalSince(submitted))
    }

    /// Caption under a greyed **Move to…** menu, for example `Move available after 12h pending (≈3h left)`.
    public static func manualMoveWaitHint(waitInterval: TimeInterval, remaining: TimeInterval) -> String {
        "Move available after \(compactDuration(waitInterval)) pending (≈\(compactDuration(remaining)) left)"
    }

    /// Short duration for the wait hint: `12h`, `3h 20m`, `2m`, `1m 30s`, `45s`.
    public static func compactDuration(_ interval: TimeInterval) -> String {
        let seconds = max(0, Int(interval.rounded(.up)))
        let hours = seconds / 3_600
        let minutes = (seconds % 3_600) / 60
        let remainder = seconds % 60
        if hours > 0 {
            return minutes == 0 ? "\(hours)h" : "\(hours)h \(minutes)m"
        }
        if minutes > 0 {
            return remainder == 0 ? "\(minutes)m" : "\(minutes)m \(remainder)s"
        }
        return "\(max(seconds, 1))s"
    }

    public static func eligibleJobs(
        clusters: [ClusterView],
        moves: [ResubmitMove],
        waitInterval: TimeInterval,
        now: Date
    ) -> [EligibleJob] {
        var result: [EligibleJob] = []

        for view in clusters where view.config.enabled && view.status == .live {
            guard let active = view.snapshot?.active else { continue }

            var order: [String] = []
            var groups: [String: [ActiveJob]] = [:]
            for job in active {
                guard let master = masterID(of: job.id) else { continue }
                if groups[master] == nil { order.append(master) }
                groups[master, default: []].append(job)
            }

            for master in order {
                guard let tasks = groups[master], tasks.allSatisfy({ $0.state == .pending }) else { continue }
                guard !moves.contains(where: { $0.involves(clusterID: view.config.id, masterJobID: master) }) else { continue }
                // A copy this app submitted keeps its tag after the move record is pruned, so it never moves twice.
                guard !tasks.contains(where: { $0.comment?.contains(ResubmitMove.commentTagPrefix) == true }) else { continue }
                guard !tasks.contains(where: { hasDependency(reason: $0.reasonOrNodes) }) else { continue }
                guard let submitted = tasks.compactMap(\.submitTime).min() else { continue }
                guard now.timeIntervalSince(submitted) >= waitInterval else { continue }
                result.append(
                    EligibleJob(
                        cluster: view.config,
                        masterJobID: master,
                        jobName: tasks[0].name,
                        isArray: tasks.contains { $0.id.contains("_") },
                        tasks: tasks
                    )
                )
            }
        }
        return result
    }
}

/// What to do next when both copies of a job are queued.
public enum RaceAction: Equatable, Sendable {
    case wait
    case cancel(loser: ResubmitSide)
    case finish
}

/// First-started wins; a tie or unknown start time keeps the original.
public enum RaceDecision {
    public static func decide(original: SideState, copy: SideState) -> RaceAction {
        switch (original, copy) {
        case (.started(let originalStart), .started(let copyStart)):
            if let originalStart, let copyStart, copyStart < originalStart {
                return .cancel(loser: .original)
            }
            return .cancel(loser: .copy)
        case (.started, .gone), (.gone, .started):
            return .finish
        case (.started, .pending):
            return .cancel(loser: .copy)
        case (.pending, .started):
            return .cancel(loser: .original)
        case (.gone, _), (_, .gone):
            return .finish
        case (.pending, .pending):
            return .wait
        }
    }
}
