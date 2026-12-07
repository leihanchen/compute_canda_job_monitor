import SlurmMonitorCore
import SwiftUI

/// Jobs tab grouping active and pending jobs by cluster with expandable details. Actions: **Cancel job** on
/// live-cluster cards, **Cancel move** on a resubmission, **Clear finished moves** for terminal badges, and,
/// while automatic resubmission is off, **Move to…**.
struct JobsTab: View {
    @EnvironmentObject private var env: AppEnvironment

    let now: Date

    @State private var expandedJobKeys: Set<String> = []
    @State private var confirmingMove: ManualMoveChoice?
    @State private var confirmingCancelKey: String?
    @State private var moveErrors: [String: String] = [:]
    @State private var cancelErrors: [String: String] = [:]

    private struct ManualMoveChoice {
        let key: String
        let destination: ClusterConfig
    }

    var body: some View {
        let clusterGroups = enabledClustersWithJobs()

        VStack(alignment: .leading, spacing: 10) {
            if env.hasFinishedResubmitMoves {
                Button(action: env.clearFinishedResubmitMoves) {
                    resubmitLine("Clear finished moves", icon: "xmark.circle", iconColor: .secondary) { EmptyView() }
                }
                .buttonStyle(.plain)
            }
            if clusterGroups.isEmpty {
                emptyStateCard
            } else {
                ForEach(clusterGroups, id: \.cluster.config.id) { group in
                    clusterGroupCard(view: group.cluster, jobs: group.jobs)
                }
            }
        }
    }

    private var emptyStateCard: some View {
        let nonLiveCount = env.staleOrErrorEnabledClusterIDs.count
        return Card {
            VStack(alignment: .leading, spacing: 4) {
                Text("No running or pending jobs")
                    .font(.callout.weight(.medium))
                if nonLiveCount > 0 {
                    Text("\(nonLiveCount) cluster(s) are not live yet — check Clusters to log in.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Text("Active and queued Slurm jobs will appear here after refresh.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func clusterGroupCard(view: ClusterView, jobs: [ActiveJob]) -> some View {
        let trailing: String = {
            if view.status == .stale, let fetchedAt = view.snapshot?.fetchedAt {
                return "\(jobs.count) · cached \(Dashboard.ageText(now.timeIntervalSince(fetchedAt)))"
            }
            return "\(jobs.count) job\(jobs.count == 1 ? "" : "s")"
        }()

        return Card(nil, trailing: nil) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    StatusDot(status: env.effectiveStatus(for: view), enabled: view.config.enabled)
                    Text(view.config.name)
                        .font(.caption.weight(.semibold))
                    Spacer(minLength: 4)
                    Text(trailing)
                        .font(.caption2)
                        .foregroundStyle(view.status == .stale ? .orange : .secondary)
                }

                Divider()

                ForEach(Array(jobs.enumerated()), id: \.offset) { index, job in
                    if index > 0 {
                        Divider()
                            .opacity(0.6)
                    }
                    jobRow(view: view, job: job)
                }
            }
        }
    }

    private func jobRow(view: ClusterView, job: ActiveJob) -> some View {
        let cluster = view.config
        let key = "\(cluster.id.uuidString)-\(job.id)"
        let isExpanded = expandedJobKeys.contains(key)

        return VStack(alignment: .leading, spacing: 6) {
            Button {
                withAnimation(.easeInOut(duration: 0.15)) {
                    if isExpanded {
                        expandedJobKeys.remove(key)
                    } else {
                        expandedJobKeys.insert(key)
                    }
                }
            } label: {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        StatePill(state: job.state)
                        Text(job.name)
                            .font(.callout.weight(.medium))
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Spacer(minLength: 4)
                        Text(job.id)
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                        Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.tertiary)
                    }

                    HStack(spacing: 8) {
                        if job.state == .pending {
                            pendingMeta(for: job)
                        } else {
                            TimeBar(elapsed: job.elapsed, limit: job.timeLimit)
                        }

                        Spacer(minLength: 4)

                        if let resources = SlurmDisplayFormatter.resources(for: job) {
                            Text(resources)
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if let link = env.resubmit.move(forClusterID: cluster.id, jobID: job.id) {
                resubmitRow(link.move, side: link.side, jobState: job.state)
            }

            if env.canOfferManualMove(job, on: view) {
                manualMoveRow(view: view, job: job, key: key)
            }

            if !job.state.isTerminal {
                cancelJobRow(view: view, job: job, key: key)
            }

            if isExpanded {
                expandedDetails(for: job)
            }
        }
    }

    /// Shared typography for the move-status line and the **Move to…** control.
    private func resubmitLine<Trailing: View, Style: ShapeStyle>(
        _ text: String,
        icon: String = "arrow.left.arrow.right",
        iconColor: Color = .blue,
        color: Style = HierarchicalShapeStyle.secondary,
        @ViewBuilder trailing: () -> Trailing
    ) -> some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(iconColor)
            Text(text)
                .font(.caption2)
                .foregroundStyle(color)
                .lineLimit(2)
            Spacer(minLength: 4)
            trailing()
        }
    }

    private func resubmitRow(_ move: ResubmitMove, side: ResubmitSide, jobState: JobState) -> some View {
        let canCancel = move.step.isCancellable && (move.step != .racing || jobState == .pending)
        return VStack(alignment: .leading, spacing: 2) {
            resubmitLine(move.badgeText(side: side), color: move.step == .failed ? .red : .secondary) {
                if canCancel {
                    Button("Cancel move") {
                        env.cancelResubmitMove(move.id)
                    }
                    .controlSize(.mini)
                } else if move.step == .failed, env.canDismissFailedResubmitMove(move.id) {
                    Button("Dismiss") {
                        env.dismissFailedResubmitMove(move.id)
                    }
                    .controlSize(.mini)
                }
            }
            if move.step == .failed, !env.canDismissFailedResubmitMove(move.id) {
                Text("Can't dismiss: the copy is still queued")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            if let warning = move.warning {
                Text(warning)
                    .font(.caption2)
                    .foregroundStyle(.orange)
                    .lineLimit(3)
            }
        }
    }

    private func manualMoveRow(view: ClusterView, job: ActiveJob, key: String) -> some View {
        let destinations = env.manualMoveDestinations(from: view.config)
        let waitHint = env.manualMoveWaitHint(job, on: view)
        let isWaiting = waitHint != nil
        return VStack(alignment: .leading, spacing: 2) {
            if let choice = confirmingMove, choice.key == key, !isWaiting {
                Text(
                    "Copy this job's repository to \(choice.destination.name) with Globus and submit a real job there? The original stays queued; whichever starts first wins and the other is cancelled."
                )
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 6) {
                    Button("Move and submit") {
                        confirmingMove = nil
                        moveErrors[key] = nil
                        Task {
                            moveErrors[key] = await env.startManualResubmit(
                                job: job,
                                source: view.config,
                                destination: choice.destination
                            )
                        }
                    }
                    Button("Cancel") {
                        confirmingMove = nil
                    }
                }
                .controlSize(.mini)
            } else if isWaiting {
                resubmitLine("Move to…", color: .tertiary) { EmptyView() }
                if let waitHint {
                    Text(waitHint)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .lineLimit(2)
                }
            } else {
                Menu {
                    ForEach(destinations, id: \.cluster.id) { destination in
                        Button(destination.unavailableReason.map { "\(destination.cluster.name) — \($0)" } ?? destination.cluster.name) {
                            moveErrors[key] = nil
                            confirmingMove = ManualMoveChoice(key: key, destination: destination.cluster)
                        }
                        .disabled(destination.unavailableReason != nil)
                    }
                    if destinations.isEmpty {
                        Text("No other clusters")
                    }
                } label: {
                    resubmitLine("Move to…") {
                        Image(systemName: "chevron.down")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.tertiary)
                    }
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .buttonStyle(.plain)
                .controlSize(.mini)
            }
            if let message = moveErrors[key] {
                Text(message)
                    .font(.caption2)
                    .foregroundStyle(.red)
                    .lineLimit(3)
            }
        }
    }

    private func cancelJobRow(view: ClusterView, job: ActiveJob, key: String) -> some View {
        let enabled = env.canCancelJob(job, on: view)
        return VStack(alignment: .leading, spacing: 2) {
            if confirmingCancelKey == key, enabled {
                Text("Cancel \(job.id) on \(view.config.name)?")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 6) {
                    Button("Cancel job", role: .destructive) {
                        confirmingCancelKey = nil
                        cancelErrors[key] = nil
                        Task {
                            cancelErrors[key] = await env.cancelJob(job, on: view.config)
                        }
                    }
                    Button("Keep") {
                        confirmingCancelKey = nil
                    }
                }
                .controlSize(.mini)
            } else {
                Button {
                    guard enabled else { return }
                    confirmingCancelKey = key
                    cancelErrors[key] = nil
                } label: {
                    resubmitLine(
                        "Cancel job",
                        icon: "xmark.circle",
                        iconColor: enabled ? .secondary : Color.secondary.opacity(0.5),
                        color: enabled ? HierarchicalShapeStyle.secondary : HierarchicalShapeStyle.tertiary
                    ) {
                        if let hint = env.cancelJobHint(on: view) {
                            Text(hint)
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                    }
                }
                .buttonStyle(.plain)
                .disabled(!enabled)
            }
            if let message = cancelErrors[key] {
                Text(message)
                    .font(.caption2)
                    .foregroundStyle(.red)
                    .lineLimit(3)
            }
        }
    }

    private func pendingMeta(for job: ActiveJob) -> some View {
        let reason = job.reasonOrNodes.trimmingCharacters(in: .whitespacesAndNewlines)
        return HStack(spacing: 6) {
            Text(reason.isEmpty ? "Pending" : reason)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Text(SlurmDisplayFormatter.estimatedStartText(job.estimatedStart, now: now))
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.orange)
                .lineLimit(1)
        }
    }

    private func expandedDetails(for job: ActiveJob) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            detailRow("Partition", job.partition.isEmpty ? "—" : job.partition)
            detailRow("Account", job.account.isEmpty ? "—" : job.account)
            detailRow("Nodes", nodesText(for: job))
            detailRow("Submitted", SlurmDisplayFormatter.timestamp(job.submitTime))
            detailRow("Work dir", job.workDir ?? "—", selectable: true)
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(Color.primary.opacity(0.04))
        )
    }

    private func detailRow(_ label: String, _ value: String, selectable: Bool = false) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .frame(width: 62, alignment: .leading)
            if selectable {
                Text(value)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .textSelection(.enabled)
            } else {
                Text(value)
                    .font(.caption2)
                    .foregroundStyle(.primary)
                    .lineLimit(2)
            }
            Spacer(minLength: 0)
        }
    }

    private func nodesText(for job: ActiveJob) -> String {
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

    private func enabledClustersWithJobs() -> [(cluster: ClusterView, jobs: [ActiveJob])] {
        env.model.clusters
            .filter(\.config.enabled)
            .compactMap { view in
                guard let active = view.snapshot?.active, !active.isEmpty else {
                    return nil
                }
                return (view, sortedJobs(active))
            }
    }

    private func sortedJobs(_ jobs: [ActiveJob]) -> [ActiveJob] {
        jobs.sorted { lhs, rhs in
            let lhsRank = stateSortRank(lhs.state)
            let rhsRank = stateSortRank(rhs.state)
            if lhsRank != rhsRank {
                return lhsRank < rhsRank
            }
            return lhs.id.localizedStandardCompare(rhs.id) == .orderedAscending
        }
    }

    private func stateSortRank(_ state: JobState) -> Int {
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
