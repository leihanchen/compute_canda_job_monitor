import SlurmMonitorCore
import SwiftUI

/// Overview tab showing auto-debug alerts, cross-cluster totals, ending-soon jobs, waiting jobs, recent completions, and cluster status grid.
struct OverviewTab: View {
    @EnvironmentObject private var env: AppEnvironment

    let now: Date
    let onSelectJobsTab: () -> Void
    var onSelectDebugTab: () -> Void = {}
    var onSelectClustersTab: () -> Void = {}

    private static let sectionPreviewLimit = 5

    private let gridColumns = [
        GridItem(.flexible(), spacing: 8),
        GridItem(.flexible(), spacing: 8),
    ]

    var body: some View {
        let liveNow = max(now, env.countdownNow)
        let dashboard = Dashboard(clusters: env.model.clusters, now: liveNow)
        let enabledClusters = env.model.clusters.filter(\.config.enabled)

        VStack(alignment: .leading, spacing: 10) {
            if !env.autoDebug.bannerSessions.isEmpty {
                AutoDebugOverviewBanner(
                    sessions: env.autoDebug.bannerSessions,
                    now: liveNow,
                    onSelectDebugTab: onSelectDebugTab,
                    onSelectClustersTab: onSelectClustersTab
                )
            }

            totalsCard(dashboard: dashboard)
            endingSoonCard(jobs: dashboard.endingSoon)
            waitingCard(jobs: dashboard.waiting)
            recentlyEndedCard(jobs: dashboard.recentlyEnded)
            clusterGrid(clusters: enabledClusters)
        }
    }

    private func totalsCard(dashboard: Dashboard) -> some View {
        Card {
            HStack(spacing: 12) {
                metricItem(
                    symbol: "▶",
                    symbolColor: .green,
                    value: "\(dashboard.runningCount)",
                    label: "Running"
                )
                Divider()
                    .frame(height: 22)
                metricItem(
                    symbol: "⏸",
                    symbolColor: .orange,
                    value: "\(dashboard.pendingCount)",
                    label: "Pending"
                )
                Divider()
                    .frame(height: 22)
                metricItem(
                    symbol: nil,
                    symbolColor: .blue,
                    value: "\(dashboard.gpusInUse)",
                    label: "GPUs in use"
                )
            }
            .frame(maxWidth: .infinity)
        }
    }

    private func metricItem(
        symbol: String?,
        symbolColor: Color,
        value: String,
        label: String
    ) -> some View {
        HStack(spacing: 4) {
            if let symbol {
                Text(symbol)
                    .font(.caption.weight(.bold))
                    .foregroundStyle(symbolColor)
            }
            Text(value)
                .font(.callout.weight(.semibold).monospacedDigit())
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity)
    }

    private func endingSoonCard(jobs: [JobRef<ActiveJob>]) -> some View {
        let visible = Array(jobs.prefix(Self.sectionPreviewLimit))
        let overflowCount = max(0, jobs.count - visible.count)

        return Card("Ending soon") {
            if visible.isEmpty {
                emptyRow("No running jobs")
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(visible, id: \.uniqueKey) { ref in
                        HStack(spacing: 8) {
                            ClusterBadgeTag(name: ref.cluster.name)
                            Text(ref.job.name)
                                .font(.caption.weight(.medium))
                                .lineLimit(1)
                                .truncationMode(.tail)
                            Spacer(minLength: 4)
                            TimeBar(elapsed: ref.job.elapsed, limit: ref.job.timeLimit)
                        }
                    }

                    if overflowCount > 0 {
                        moreInJobsButton(extraCount: overflowCount)
                    }
                }
            }
        }
    }

    private func waitingCard(jobs: [JobRef<ActiveJob>]) -> some View {
        let visible = Array(jobs.prefix(Self.sectionPreviewLimit))
        let overflowCount = max(0, jobs.count - visible.count)

        return Card("Waiting") {
            if visible.isEmpty {
                emptyRow("No pending jobs")
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(visible, id: \.uniqueKey) { ref in
                        HStack(spacing: 8) {
                            ClusterBadgeTag(name: ref.cluster.name)
                            Text(ref.job.name)
                                .font(.caption.weight(.medium))
                                .lineLimit(1)
                                .truncationMode(.tail)
                            Spacer(minLength: 4)
                            Text(pendingReason(ref.job))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            Text(SlurmDisplayFormatter.estimatedStartText(ref.job.estimatedStart, now: now))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.orange)
                                .lineLimit(1)
                        }
                    }

                    if overflowCount > 0 {
                        moreInJobsButton(extraCount: overflowCount)
                    }
                }
            }
        }
    }

    private func recentlyEndedCard(jobs: [JobRef<EndedJob>]) -> some View {
        Card("Recently ended (last 3)") {
            if jobs.isEmpty {
                emptyRow("No recently ended jobs")
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(jobs, id: \.uniqueKey) { ref in
                        let summary = SlurmDisplayFormatter.endedSummary(for: ref.job)
                        HStack(spacing: 8) {
                            ClusterBadgeTag(name: ref.cluster.name)
                            Text(ref.job.name)
                                .font(.caption.weight(.medium))
                                .lineLimit(1)
                                .truncationMode(.tail)
                            Spacer(minLength: 4)
                            Text("\(summary.symbol) \(summary.label)")
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(summary.color)
                                .lineLimit(1)
                            Text(SlurmDisplayFormatter.ageText(ref.job.endTime, now: now))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            if ref.job.isManualDebugEligible {
                                ManualDebugButton(cluster: ref.cluster, job: ref.job)
                            }
                        }
                    }
                }
            }
        }
    }

    private func clusterGrid(clusters: [ClusterView]) -> some View {
        Group {
            if clusters.isEmpty {
                Card {
                    emptyRow("All clusters are disabled — enable one in Clusters.")
                }
            } else {
                LazyVGrid(columns: gridColumns, spacing: 8) {
                    ForEach(clusters, id: \.config.id) { view in
                        clusterTile(view)
                    }
                }
            }
        }
    }

    private func clusterTile(_ view: ClusterView) -> some View {
        let status = env.effectiveStatus(for: view)
        return HStack(spacing: 6) {
            StatusDot(status: status, enabled: view.config.enabled)
            Text(view.config.name)
                .font(.caption.weight(.medium))
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 4)
            Text(tileDetail(for: view, effectiveStatus: status))
                .font(.caption2.monospacedDigit())
                .foregroundStyle(status == .live ? .primary : .secondary)
                .lineLimit(1)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor).opacity(0.75))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75)
        )
    }

    private func emptyRow(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
    }

    private func moreInJobsButton(extraCount: Int) -> some View {
        Button {
            onSelectJobsTab()
        } label: {
            Text("+\(extraCount) more in Jobs")
                .font(.caption2.weight(.medium))
                .foregroundStyle(Color.accentColor)
        }
        .buttonStyle(.plain)
    }

    private func pendingReason(_ job: ActiveJob) -> String {
        let trimmed = job.reasonOrNodes.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Pending" : trimmed
    }

    private func tileDetail(for view: ClusterView, effectiveStatus: ClusterStatus) -> String {
        switch effectiveStatus {
        case .live:
            let active = view.snapshot?.active ?? []
            let running = active.filter { $0.state == .running || $0.state == .completing }.count
            let pending = active.filter { $0.state == .pending }.count
            return "\(running)▶ \(pending)⏸"
        case .stale:
            return SlurmDisplayFormatter.ageText(view.snapshot?.fetchedAt, now: now)
        case .needsLogin:
            return ClusterError.needsLogin.shortLabel
        case .loggingIn:
            return "logging in"
        case .error(let error):
            return error.shortLabel
        }
    }
}

private struct AutoDebugOverviewBanner: View {
    @EnvironmentObject private var env: AppEnvironment

    let sessions: [DebugSession]
    let now: Date
    let onSelectDebugTab: () -> Void
    let onSelectClustersTab: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(sessions) { session in
                bannerCard(for: session)
            }
        }
    }

    private func bannerCard(for session: DebugSession) -> some View {
        let isBusy = env.isAutoDebugSessionBusy(session.id)
        let isLive = env.isClusterLive(session.key.clusterID)

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                DebugPhasePill(phase: session.phase)
                ClusterBadgeTag(name: session.clusterName)
                Text(session.key.scriptDisplayName)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 4)
                Text(AutoDebugDisplay.attachedJobsSummary(for: session))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            bannerBody(for: session, isBusy: isBusy, isLive: isLive)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(bannerAccentColor(for: session.phase).opacity(0.10))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(bannerAccentColor(for: session.phase).opacity(0.32), lineWidth: 0.9)
        )
    }

    @ViewBuilder
    private func bannerBody(for session: DebugSession, isBusy: Bool, isLive: Bool) -> some View {
        switch session.phase {
        case .awaitingUserChoice(let deadline, let isManual):
            if let deadline, !isManual {
                Text(
                    "Auto-starting \(env.settings.defaultCodingAgent.displayName) in \(AutoDebugDisplay.countdownText(until: deadline, now: now))"
                )
                .font(.caption.weight(.medium).monospacedDigit())
                .foregroundStyle(.orange)
            } else if isManual {
                Text("Manual debug ready — choose an agent.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Text("Automatic debugging is off — choose an agent to debug, or skip.")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            HStack(spacing: 6) {
                AutoDebugChoiceButton(
                    sessionID: session.id,
                    agent: .codex,
                    isDefault: !isManual && env.settings.defaultCodingAgent == .codex,
                    isBusy: isBusy
                )
                AutoDebugChoiceButton(
                    sessionID: session.id,
                    agent: .grokBuild,
                    isDefault: !isManual && env.settings.defaultCodingAgent == .grokBuild,
                    isBusy: isBusy
                )

                Button("Skip") {
                    env.skipAutoDebug(session.id)
                }
                .controlSize(.small)
                .disabled(isBusy)

                Spacer(minLength: 0)
            }

        case .waitingForClusterLogin(let agent):
            Text("Waiting for \(session.clusterName) login to start \(agent.displayName).")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 6) {
                Button("Log in") {
                    let clusterID = session.key.clusterID
                    if env.model.clusters.contains(where: { $0.config.id == clusterID && $0.config.enabled }) {
                        env.login([clusterID])
                    } else {
                        onSelectClustersTab()
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                Button("Skip") {
                    env.skipAutoDebug(session.id)
                }
                .controlSize(.small)
                Spacer(minLength: 0)
            }

        case .preflightChecking(let agent):
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini)
                Text("Checking \(agent.displayName) on \(session.clusterName)…")
                    .font(.caption)
                Spacer(minLength: 4)
                Button("Cancel") {
                    env.cancelAutoDebug(session.id)
                }
                .controlSize(.mini)
            }

        case .agentUnavailable(let info):
            let other: CodingAgentKind = (info.agent == .codex) ? .grokBuild : .codex
            Text("Coding agent unavailable on \(info.clusterName): \(info.reason)")
                .font(.caption.weight(.medium))
                .foregroundStyle(.red)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            Text(info.remediation)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 6) {
                Button("Switch to \(other.displayName)") {
                    env.chooseAutoDebugAgent(session.id, agent: other)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(isBusy)

                if info.isSandboxRestriction && !env.settings.allowUnsandboxedCodex {
                    Button("Enable Unsandboxed") {
                        env.enableUnsandboxedCodexAndRetry(session.id)
                    }
                    .controlSize(.small)
                    .disabled(isBusy)
                }

                Button("Retry") {
                    env.chooseAutoDebugAgent(session.id, agent: info.agent)
                }
                .controlSize(.small)
                .disabled(isBusy)

                Button("Skip") {
                    env.skipAutoDebug(session.id)
                }
                .controlSize(.small)
                .disabled(isBusy)

                Spacer(minLength: 0)
            }

        case .debugging(let agent, let round, _, _, let progress):
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini)
                Text(
                    "\(agent.displayName) · Round \(round)/\(session.maxRounds)"
                        + (progress?.isEmpty == false ? " — \(progress!)" : "")
                )
                .font(.caption)
                .lineLimit(2)
                Spacer(minLength: 4)
                Button("Details") {
                    onSelectDebugTab()
                }
                .controlSize(.mini)
                Button("Cancel", role: .destructive) {
                    env.cancelAutoDebug(session.id)
                }
                .controlSize(.mini)
                .disabled(!isLive || isBusy)
            }

        case .awaitingBatchApproval(let agent, let round, _, let summary):
            Text("\(agent.displayName) Round \(round) fix ready for \(session.attachedTasks.count) tasks.")
                .font(.caption.weight(.medium))
                .foregroundStyle(.orange)
            if !summary.rootCause.isEmpty {
                Text(summary.rootCause)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            HStack(spacing: 6) {
                Button("Approve Resubmit") {
                    env.approveAutoDebugBatchResubmit(session.id)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(!isLive || isBusy)

                Button("Revert Fix", role: .destructive) {
                    env.revertAutoDebugFix(session.id)
                }
                .controlSize(.small)
                .disabled(!isLive || isBusy)

                Button("Details") {
                    onSelectDebugTab()
                }
                .controlSize(.small)

                Spacer(minLength: 0)
            }

        case .needsHumanAttention(let reason):
            Text(reason)
                .font(.caption)
                .foregroundStyle(.red)
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 6) {
                Button("Details") {
                    onSelectDebugTab()
                }
                .controlSize(.small)
                Button("Dismiss") {
                    env.dismissAutoDebug(session.id)
                }
                .controlSize(.small)
                Spacer(minLength: 0)
            }

        case .watchingResubmitted, .completed, .skipped:
            EmptyView()
        }
    }

    private func bannerAccentColor(for phase: DebugSessionPhase) -> Color {
        switch phase {
        case .awaitingUserChoice, .waitingForClusterLogin, .awaitingBatchApproval:
            return .orange
        case .preflightChecking, .debugging:
            return .blue
        case .agentUnavailable, .needsHumanAttention:
            return .red
        case .watchingResubmitted:
            return .teal
        case .completed:
            return .green
        case .skipped:
            return .secondary
        }
    }
}
