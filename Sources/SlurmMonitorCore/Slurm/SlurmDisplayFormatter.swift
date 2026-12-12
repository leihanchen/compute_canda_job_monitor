import Foundation

/// Shared formatting helpers for Slurm durations, timestamps, resources, and cluster status text.
public enum SlurmDisplayFormatter {
    public static func compactDuration(_ seconds: TimeInterval) -> String {
        let clamped = seconds.isFinite ? max(0, Int(seconds)) : 0
        if clamped < 60 {
            return "\(clamped)s"
        }
        if clamped < 3_600 {
            return "\(clamped / 60)m"
        }
        if clamped <= 86_400 {
            let hours = clamped / 3_600
            let mins = (clamped % 3_600) / 60
            if hours < 10 && mins > 0 {
                return "\(hours)h\(mins)m"
            }
            return "\(hours)h"
        }
        let days = clamped / 86_400
        let remHours = (clamped % 86_400) / 3_600
        return remHours > 0 ? "\(days)d\(remHours)h" : "\(days)d"
    }

    public static func estimatedStartText(_ date: Date?, now: Date) -> String {
        guard let date else { return "~starts —" }
        let delta = date.timeIntervalSince(now)
        if delta <= 0 {
            return "~starts soon"
        }
        if delta < 60 {
            return "~starts <1m"
        }
        return "~starts \(compactDuration(delta))"
    }

    public static func ageText(_ date: Date?, now: Date) -> String {
        guard let date else { return "—" }
        return Dashboard.ageText(now.timeIntervalSince(date))
    }

    public static func timestamp(_ date: Date?) -> String {
        guard let date else { return "—" }
        return date.formatted(date: .abbreviated, time: .shortened)
    }

    public static func resources(for job: ActiveJob) -> String? {
        var parts: [String] = []
        if let gpus = job.gpus, gpus > 0 {
            parts.append("\(gpus)×GPU")
        }
        if let cpus = job.cpus {
            parts.append("\(cpus) CPU")
        }
        if let memory = job.memory, !memory.isEmpty {
            parts.append(memory)
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    public static func progressRatio(elapsed: TimeInterval?, limit: TimeInterval?) -> Double? {
        guard let elapsed, let limit, elapsed.isFinite, limit.isFinite, limit > 0 else { return nil }
        return min(1.0, max(0.0, elapsed / limit))
    }

    public static func timeText(elapsed: TimeInterval?, limit: TimeInterval?) -> String {
        switch (elapsed, limit) {
        case let (e?, l?):
            return "\(SlurmDisplayFormatter.compactDuration(e))/\(SlurmDisplayFormatter.compactDuration(l))"
        case let (e?, nil):
            return "\(SlurmDisplayFormatter.compactDuration(e))/—"
        case let (nil, l?):
            return "—/\(SlurmDisplayFormatter.compactDuration(l))"
        case (nil, nil):
            return "—"
        }
    }

    public struct RunningTiming {
        public let startTime: String
        public let summary: String
    }

    /// Timing from the latest Slurm snapshot. Pending start estimates are displayed separately.
    public static func runningTiming(for job: ActiveJob) -> RunningTiming? {
        guard job.state == .running else { return nil }

        let running = job.elapsed.flatMap(timingSeconds)
        let limit = job.timeLimit.flatMap(timingSeconds)
        let remaining = running.flatMap { elapsed in limit.map { max(0, $0 - elapsed) } }
        let runningText = running.map(compactDuration) ?? "—"
        let remainingText = remaining.map(compactDuration) ?? "—"
        return RunningTiming(
            startTime: timestamp(job.startTime),
            summary: "Running time: \(runningText) · Remaining time: \(remainingText)"
        )
    }

    private static func timingSeconds(_ seconds: TimeInterval) -> TimeInterval? {
        guard seconds >= 0, seconds < Double(Int.max) else { return nil }
        return seconds
    }

    public static func nodesText(for job: ActiveJob) -> String {
        let countText = job.nodes.map(String.init)
        let nodeList = job.reasonOrNodes.trimmingCharacters(in: .whitespacesAndNewlines)
        if job.state != .pending, !nodeList.isEmpty {
            if let countText {
                return "\(countText) (\(nodeList))"
            }
            return nodeList
        }
        return countText ?? "—"
    }

    public struct JobGroup {
        public let cluster: ClusterView
        public let jobs: [ActiveJob]

        public func headerSummary(now: Date) -> String {
            if cluster.status == .stale, let fetchedAt = cluster.snapshot?.fetchedAt {
                return "\(jobs.count) · cached \(Dashboard.ageText(now.timeIntervalSince(fetchedAt)))"
            }
            return "\(jobs.count) job\(jobs.count == 1 ? "" : "s")"
        }
    }

    public static func activeJobGroups(_ clusters: [ClusterView]) -> [JobGroup] {
        clusters.compactMap { view in
            guard view.config.enabled, let active = view.snapshot?.active, !active.isEmpty else {
                return nil
            }
            return JobGroup(cluster: view, jobs: sortedJobs(active))
        }
    }

    public static func emptyJobsHint(_ clusters: [ClusterView]) -> String {
        let nonLive = clusters.filter { $0.config.enabled && $0.status != .live && $0.status != .loggingIn }.count
        if nonLive > 0 {
            return "\(nonLive) cluster(s) are not live yet — check Clusters to log in."
        }
        return "Active and queued Slurm jobs will appear here after refresh."
    }

    public static func jobKey(clusterID: UUID, jobID: String) -> String {
        "\(clusterID.uuidString)-\(jobID)"
    }

    public static func pendingReason(for job: ActiveJob) -> String {
        let reason = job.reasonOrNodes.trimmingCharacters(in: .whitespacesAndNewlines)
        return reason.isEmpty ? "Pending" : reason
    }

    public static func sortedJobs(_ jobs: [ActiveJob]) -> [ActiveJob] {
        jobs.sorted { lhs, rhs in
            let lhsRank = stateSortRank(lhs.state)
            let rhsRank = stateSortRank(rhs.state)
            if lhsRank != rhsRank {
                return lhsRank < rhsRank
            }
            return lhs.id.localizedStandardCompare(rhs.id) == .orderedAscending
        }
    }

    private static func stateSortRank(_ state: JobState) -> Int {
        switch state {
        case .running, .completing:
            return 0
        case .pending:
            return 1
        default:
            return 2
        }
    }
}

extension JobState {
    public var shortBadgeLabel: String {
        switch self {
        case .running:
            return "RUN"
        case .pending:
            return "PEND"
        case .completing:
            return "FIN"
        case .completed:
            return "DONE"
        case .failed:
            return "FAIL"
        case .timeout:
            return "TIME"
        case .outOfMemory:
            return "OOM"
        case .cancelled:
            return "CANC"
        case .other:
            return "OTHER"
        }
    }
}
