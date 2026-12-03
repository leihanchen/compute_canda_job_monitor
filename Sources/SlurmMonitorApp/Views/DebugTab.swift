import SlurmMonitorCore
import SwiftUI

/// Shared Auto-Debug display formatting helpers used across `OverviewTab` and `DebugTab`.
enum AutoDebugDisplay {
    static func countdownText(until deadline: Date, now: Date) -> String {
        let remaining = max(0, Int(ceil(deadline.timeIntervalSince(now))))
        return String(format: "%02d:%02d", remaining / 60, remaining % 60)
    }

    static func attachedJobsSummary(for session: DebugSession) -> String {
        let tasks = session.attachedTasks
        guard !tasks.isEmpty else { return "No attached tasks" }
        if tasks.count == 1, let first = tasks.first {
            return "Job \(first.jobID) (exit \(first.exitCode))"
        }
        let preview = tasks.prefix(3).map(\.jobID).joined(separator: ", ")
        let extra = tasks.count - 3
        return extra > 0
            ? "\(tasks.count) tasks: \(preview) +\(extra)"
            : "\(tasks.count) tasks: \(preview)"
    }

    static func agentName(for session: DebugSession) -> String? {
        switch session.phase {
        case .waitingForClusterLogin(let agent),
             .preflightChecking(let agent),
             .debugging(let agent, _, _, _, _),
             .awaitingBatchApproval(let agent, _, _, _):
            return agent.displayName
        case .agentUnavailable(let info):
            return info.agent.displayName
        case .awaitingUserChoice, .watchingResubmitted, .completed, .skipped, .needsHumanAttention:
            return session.rounds.last?.agent.displayName
        }
    }

    static func agentAndRoundTag(for session: DebugSession) -> String {
        let roundLabel = "R\(session.currentRound)/\(session.maxRounds)"
        if let agent = agentName(for: session) {
            return "\(agent) · \(roundLabel)"
        }
        return roundLabel
    }

    static func isRevertible(_ session: DebugSession) -> Bool {
        switch session.phase {
        case .awaitingBatchApproval(_, _, let remoteRoundDir, _):
            return !remoteRoundDir.isEmpty || session.rounds.contains { !($0.remoteRoundDir ?? "").isEmpty }
        case .watchingResubmitted, .needsHumanAttention, .completed:
            return session.rounds.contains { !($0.remoteRoundDir ?? "").isEmpty }
        case .awaitingUserChoice, .waitingForClusterLogin, .preflightChecking, .agentUnavailable, .debugging, .skipped:
            return false
        }
    }

    static func emailStatusPresentation(for state: EmailDeliveryState, now: Date) -> (text: String, color: Color) {
        switch state {
        case .pending:
            return ("Email pending", .secondary)
        case .sent(let sentAt):
            return ("Email sent \(SlurmDisplayFormatter.ageText(sentAt, now: now))", .green)
        case .failed(let message):
            return ("Email failed: \(message)", .red)
        case .skippedNoEmail:
            return ("Email skipped", .secondary)
        }
    }

    static func shouldShowResendEmail(for session: DebugSession, settings: AppSettings) -> Bool {
        guard settings.emailNotificationsEnabled else { return false }
        if case .failed = session.emailState {
            return true
        }
        let hasRecipient = !settings.notificationEmail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        guard hasRecipient else { return false }
        switch session.phase {
        case .watchingResubmitted, .completed, .needsHumanAttention:
            return !session.rounds.isEmpty || session.emailState != .pending
        case .awaitingBatchApproval, .awaitingUserChoice, .waitingForClusterLogin, .preflightChecking, .agentUnavailable, .debugging, .skipped:
            return false
        }
    }
}

/// Compact capsule pill describing a `DebugSessionPhase`.
struct DebugPhasePill: View {
    let phase: DebugSessionPhase

    var body: some View {
        Text(label)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(
                Capsule(style: .continuous)
                    .fill(tint.opacity(0.15))
            )
            .lineLimit(1)
    }

    private var label: String {
        switch phase {
        case .awaitingUserChoice:
            return "CHOICE"
        case .waitingForClusterLogin:
            return "LOGIN"
        case .preflightChecking:
            return "PREFLIGHT"
        case .agentUnavailable:
            return "UNAVAILABLE"
        case .debugging:
            return "DEBUGGING"
        case .awaitingBatchApproval:
            return "APPROVAL"
        case .watchingResubmitted:
            return "WATCHING"
        case .completed:
            return "FIXED"
        case .skipped:
            return "SKIPPED"
        case .needsHumanAttention:
            return "ATTENTION"
        }
    }

    private var tint: Color {
        switch phase {
        case .awaitingUserChoice, .waitingForClusterLogin, .awaitingBatchApproval:
            return .orange
        case .preflightChecking, .debugging:
            return .blue
        case .watchingResubmitted:
            return .teal
        case .completed:
            return .green
        case .agentUnavailable, .needsHumanAttention:
            return .red
        case .skipped:
            return .secondary
        }
    }
}

/// Shared cluster badge pill matching `OverviewTab` styling.
struct ClusterBadgeTag: View {
    let name: String

    var body: some View {
        Text(name)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(Color.primary.opacity(0.06))
            )
            .lineLimit(1)
    }
}

/// Shared button for launching debugging with `agent`, styled prominently when it is the auto-start default.
struct AutoDebugChoiceButton: View {
    @EnvironmentObject private var env: AppEnvironment

    let sessionID: UUID
    let agent: CodingAgentKind
    let isDefault: Bool
    let isBusy: Bool

    var body: some View {
        let title = agent == .codex ? "Fix with Codex" : "Fix with Grok"
        if isDefault {
            Button(title) {
                env.chooseAutoDebugAgent(sessionID, agent: agent)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .disabled(isBusy)
        } else {
            Button(title) {
                env.chooseAutoDebugAgent(sessionID, agent: agent)
            }
            .controlSize(.small)
            .disabled(isBusy)
        }
    }
}

/// Manual `Debug…` trigger button for failed, timed-out, or OOM ended jobs.
struct ManualDebugButton: View {
    @EnvironmentObject private var env: AppEnvironment

    let cluster: ClusterConfig
    let job: EndedJob

    var body: some View {
        let isInspecting = env.isManualDebugInspecting(clusterID: cluster.id, jobID: job.id)
        let isLive = env.isClusterLive(cluster.id)

        if isInspecting {
            ProgressView()
                .controlSize(.mini)
                .frame(width: 16, height: 16)
        } else {
            Button("Debug…") {
                env.startManualAutoDebug(cluster: cluster, job: job)
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)
            .disabled(!isLive)
            .help(
                isLive
                    ? "Inspect logs and choose an agent to debug \(job.id)"
                    : "Log in to \(cluster.name) to inspect and debug \(job.id)"
            )
        }
    }
}

/// Dedicated Auto-Debug tab displaying active/historical sessions, controls, diffs, and recent ended failures.
struct DebugTab: View {
    @EnvironmentObject private var env: AppEnvironment

    let now: Date
    let onSelectClustersTab: () -> Void

    @State private var expandedSessionIDs: Set<UUID> = []
    @State private var isHistoryExpanded = false
    @State private var isRecentFailuresExpanded = true

    var body: some View {
        let liveNow = max(now, env.countdownNow)
        let dashboard = Dashboard(clusters: env.model.clusters, now: liveNow)
        let active = env.autoDebug.activeSessions
        let history = env.autoDebug.historySessions
        let failures = dashboard.recentFailures

        VStack(alignment: .leading, spacing: 10) {
            if active.isEmpty {
                emptyActiveCard(hasHistory: !history.isEmpty)
            } else {
                ForEach(active) { session in
                    DebugSessionCard(
                        session: session,
                        now: liveNow,
                        isExpanded: expandedSessionIDs.contains(session.id),
                        onToggleExpand: { toggleExpanded(session.id) },
                        onSelectClustersTab: onSelectClustersTab
                    )
                }
            }

            if !history.isEmpty {
                collapsibleHistorySection(history: history, liveNow: liveNow)
            }

            collapsibleRecentFailuresSection(failures: failures, liveNow: liveNow)
        }
    }

    private func emptyActiveCard(hasHistory: Bool) -> some View {
        Card("Auto-Debug", trailing: env.settings.autoDebugEnabled ? "Enabled" : "Off") {
            VStack(alignment: .leading, spacing: 4) {
                Text("No active debug sessions")
                    .font(.callout.weight(.medium))
                if env.settings.autoDebugEnabled {
                    Text(
                        hasHistory
                            ? "Automatic debugging is on — new script failures immediately start \(env.settings.defaultCodingAgent.displayName) on the cluster and notify you. You can also trigger Debug… below."
                            : "Automatic debugging is on — new script failures immediately start \(env.settings.defaultCodingAgent.displayName) on the cluster and notify you. You can also trigger Debug… manually below."
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text(
                        "Automatic debugging is off — Slurm Monitor will notify you when a job fails so you can choose whether to debug, or trigger Debug… below."
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func collapsibleHistorySection(history: [DebugSession], liveNow: Date) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Card {
                Button {
                    withAnimation(.easeInOut(duration: 0.15)) {
                        isHistoryExpanded.toggle()
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: isHistoryExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.secondary)
                        Text("History")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text("\(history.count)")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if isHistoryExpanded {
                    Divider()
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(history) { session in
                            DebugSessionCard(
                                session: session,
                                now: liveNow,
                                isExpanded: expandedSessionIDs.contains(session.id),
                                onToggleExpand: { toggleExpanded(session.id) },
                                onSelectClustersTab: onSelectClustersTab
                            )
                        }
                    }
                }
            }
        }
    }

    private func collapsibleRecentFailuresSection(failures: [JobRef<EndedJob>], liveNow: Date) -> some View {
        Card {
            Button {
                withAnimation(.easeInOut(duration: 0.15)) {
                    isRecentFailuresExpanded.toggle()
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: isRecentFailuresExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Text("Recent ended failures (7d)")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("\(failures.count)")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isRecentFailuresExpanded {
                Divider()
                if failures.isEmpty {
                    Text("No failed, timed-out, or out-of-memory jobs in the last 7 days.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    VStack(alignment: .leading, spacing: 6) {
                        let firstKey = failures.first?.uniqueKey
                        ForEach(failures, id: \.uniqueKey) { ref in
                            if ref.uniqueKey != firstKey {
                                Divider().opacity(0.5)
                            }
                            recentFailureRow(ref, liveNow: liveNow)
                        }
                    }
                }
            }
        }
    }

    private func recentFailureRow(_ ref: JobRef<EndedJob>, liveNow: Date) -> some View {
        let summary = SlurmDisplayFormatter.endedSummary(for: ref.job)
        return HStack(spacing: 6) {
            ClusterBadgeTag(name: ref.cluster.name)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 4) {
                    Text(ref.job.name)
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Text("(\(ref.job.id))")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                HStack(spacing: 6) {
                    Text("\(summary.symbol) \(summary.label)")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(summary.color)
                        .lineLimit(1)
                    Text(SlurmDisplayFormatter.ageText(ref.job.endTime, now: liveNow))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            ManualDebugButton(cluster: ref.cluster, job: ref.job)
        }
    }

    private func toggleExpanded(_ id: UUID) {
        withAnimation(.easeInOut(duration: 0.15)) {
            if expandedSessionIDs.contains(id) {
                expandedSessionIDs.remove(id)
            } else {
                expandedSessionIDs.insert(id)
            }
        }
    }
}

private struct DebugSessionCard: View {
    @EnvironmentObject private var env: AppEnvironment

    let session: DebugSession
    let now: Date
    let isExpanded: Bool
    let onToggleExpand: () -> Void
    let onSelectClustersTab: () -> Void

    var body: some View {
        let isBusy = env.isAutoDebugSessionBusy(session.id)
        let isLive = env.isClusterLive(session.key.clusterID)

        Card {
            VStack(alignment: .leading, spacing: 7) {
                headerRow
                taskSummaryRow
                phaseStatusContent
                if shouldShowEmailLine {
                    emailStatusRow
                }
                actionButtons(isBusy: isBusy, isLive: isLive)
                if isExpanded {
                    expandedDetails
                }
            }
        }
    }

    private var headerRow: some View {
        Button(action: onToggleExpand) {
            HStack(spacing: 6) {
                DebugPhasePill(phase: session.phase)
                ClusterBadgeTag(name: session.clusterName)
                Text(session.key.scriptDisplayName)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 4)
                Text(AutoDebugDisplay.agentAndRoundTag(for: session))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var taskSummaryRow: some View {
        HStack(spacing: 6) {
            Text(AutoDebugDisplay.attachedJobsSummary(for: session))
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            if session.suppressedCount > 0 {
                Text("· \(session.suppressedCount) suppressed")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            Text(SlurmDisplayFormatter.ageText(session.updatedAt, now: now))
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.tertiary)
        }
    }

    @ViewBuilder
    private var phaseStatusContent: some View {
        switch session.phase {
        case .awaitingUserChoice(let deadline, let isManual):
            if let deadline, !isManual {
                Text(
                    "Auto-starting \(env.settings.defaultCodingAgent.displayName) in \(AutoDebugDisplay.countdownText(until: deadline, now: now))"
                )
                .font(.caption.monospacedDigit())
                .foregroundStyle(.orange)
            } else if isManual {
                Text("Manual debug — choose Codex or Grok Build.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Text("Automatic debugging is off — choose Codex or Grok Build, or skip.")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

        case .waitingForClusterLogin(let agent):
            Text("Waiting for \(session.clusterName) login to run \(agent.displayName).")
                .font(.caption)
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)

        case .preflightChecking(let agent):
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.mini)
                Text("Checking \(agent.displayName) on \(session.clusterName)…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

        case .agentUnavailable(let info):
            VStack(alignment: .leading, spacing: 3) {
                Text("Coding agent unavailable on \(info.clusterName): \(info.reason)")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
                Text(info.remediation)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }

        case .debugging(let agent, let round, _, let pid, let progress):
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.mini)
                Text(
                    progress?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
                        ? progress!
                        : "Running \(agent.displayName) (Round \(round)/\(session.maxRounds))…"
                )
                .font(.caption)
                .foregroundStyle(.primary)
                .lineLimit(2)
                Spacer(minLength: 4)
                if let pid {
                    Text("PID \(pid)")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
            }

        case .awaitingBatchApproval(_, _, _, let summary):
            VStack(alignment: .leading, spacing: 2) {
                Text("Fix ready for \(session.attachedTasks.count) tasks — approve resubmission.")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                if !summary.rootCause.isEmpty {
                    Text(summary.rootCause)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }

        case .watchingResubmitted:
            VStack(alignment: .leading, spacing: 2) {
                Text(
                    "Watching resubmitted job(s): \(session.resubmittedJobIDs.isEmpty ? "—" : session.resubmittedJobIDs.joined(separator: ", "))"
                )
                .font(.caption)
                .foregroundStyle(.teal)
                .fixedSize(horizontal: false, vertical: true)
                if let rootCause = session.rounds.last?.rootCause, !rootCause.isEmpty {
                    Text(rootCause)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }

        case .completed:
            VStack(alignment: .leading, spacing: 2) {
                Text(
                    "Resubmitted job(s) completed: \(session.resubmittedJobIDs.isEmpty ? "—" : session.resubmittedJobIDs.joined(separator: ", "))"
                )
                .font(.caption)
                .foregroundStyle(.green)
                if let rootCause = session.rounds.last?.rootCause, !rootCause.isEmpty {
                    Text(rootCause)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }

        case .skipped(let reason):
            Text(reason)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

        case .needsHumanAttention(let reason):
            Text(reason)
                .font(.caption)
                .foregroundStyle(.red)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var shouldShowEmailLine: Bool {
        if !env.settings.emailNotificationsEnabled {
            switch session.emailState {
            case .sent, .failed:
                return true
            case .pending, .skippedNoEmail:
                return false
            }
        }
        if !session.rounds.isEmpty {
            return true
        }
        if case .needsHumanAttention = session.phase {
            return true
        }
        return session.emailState != .pending
    }

    private var emailStatusRow: some View {
        let presentation = AutoDebugDisplay.emailStatusPresentation(for: session.emailState, now: now)
        return HStack(spacing: 4) {
            Image(systemName: "envelope")
                .font(.system(size: 9))
                .foregroundStyle(presentation.color)
            Text(presentation.text)
                .font(.caption2)
                .foregroundStyle(presentation.color)
                .lineLimit(2)
        }
    }

    @ViewBuilder
    private func actionButtons(isBusy: Bool, isLive: Bool) -> some View {
        let showResend = AutoDebugDisplay.shouldShowResendEmail(
            for: session,
            settings: env.settings
        )

        HStack(spacing: 6) {
            switch session.phase {
            case .awaitingUserChoice(_, let isManual):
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

            case .waitingForClusterLogin:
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

            case .preflightChecking:
                Button("Cancel") {
                    env.cancelAutoDebug(session.id)
                }
                .controlSize(.small)

            case .agentUnavailable(let info):
                let other: CodingAgentKind = (info.agent == .codex) ? .grokBuild : .codex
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

            case .debugging:
                Button("Cancel", role: .destructive) {
                    env.cancelAutoDebug(session.id)
                }
                .controlSize(.small)
                .disabled(!isLive || isBusy)
                .help(isLive ? "Stop remote agent and restore backup" : "Log in to \(session.clusterName) to cancel")

            case .awaitingBatchApproval:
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

            case .watchingResubmitted:
                if AutoDebugDisplay.isRevertible(session) {
                    Button("Revert Fix", role: .destructive) {
                        env.revertAutoDebugFix(session.id)
                    }
                    .controlSize(.small)
                    .disabled(!isLive || isBusy)
                }

            case .needsHumanAttention, .completed:
                if AutoDebugDisplay.isRevertible(session) {
                    Button("Revert Fix", role: .destructive) {
                        env.revertAutoDebugFix(session.id)
                    }
                    .controlSize(.small)
                    .disabled(!isLive || isBusy)
                }
                Button("Dismiss") {
                    env.dismissAutoDebug(session.id)
                }
                .controlSize(.small)
                .disabled(isBusy)

            case .skipped:
                Button("Dismiss") {
                    env.dismissAutoDebug(session.id)
                }
                .controlSize(.small)
                .disabled(isBusy)
            }

            if showResend {
                Button("Resend Email") {
                    env.resendAutoDebugEmail(session.id)
                }
                .controlSize(.small)
                .disabled(
                    isBusy
                        || !env.settings.emailNotificationsEnabled
                        || env.settings.notificationEmail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                )
            }

            Spacer(minLength: 0)
        }
    }

    private var expandedDetails: some View {
        VStack(alignment: .leading, spacing: 6) {
            detailField("Script", session.key.canonicalScriptPath, monospaced: true)
            if !session.editRoot.isEmpty {
                detailField("Project folder", session.editRoot, monospaced: true)
            }
            if !session.workDir.isEmpty, session.workDir != session.editRoot {
                detailField("Job work dir", session.workDir, monospaced: true)
            }
            if !session.resubmittedJobIDs.isEmpty {
                detailField("Resubmitted", session.resubmittedJobIDs.joined(separator: ", "), monospaced: true)
            }

            if !session.attachedTasks.isEmpty {
                Divider().opacity(0.5)
                Text("Attached failed jobs (\(session.attachedTasks.count))")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                ForEach(session.attachedTasks) { task in
                    VStack(alignment: .leading, spacing: 1) {
                        Text("\(task.jobID) · \(task.jobName) · \(task.rawState) (\(task.exitCode))")
                            .font(.caption2.monospacedDigit())
                        if let submitLine = task.submitLine, !submitLine.isEmpty {
                            Text(submitLine)
                                .font(.system(.caption2, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                                .textSelection(.enabled)
                        }
                    }
                }
            }

            if !session.rounds.isEmpty {
                Divider().opacity(0.5)
                ForEach(Array(session.rounds.enumerated()), id: \.offset) { _, round in
                    roundDetails(round)
                }
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(Color.primary.opacity(0.04))
        )
    }

    private func roundDetails(_ round: DebugRoundSummary) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text("Round \(round.round) · \(round.agent.displayName) · \(round.verdict)")
                    .font(.caption2.weight(.semibold))
                Spacer()
                Text(SlurmDisplayFormatter.timestamp(round.completedAt))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
            if !round.rootCause.isEmpty {
                detailField("Root cause", round.rootCause, monospaced: false)
            }
            if !round.summary.isEmpty {
                detailField("Summary", round.summary, monospaced: false)
            }
            if !round.filesModified.isEmpty {
                detailField("Files", round.filesModified.joined(separator: ", "), monospaced: true)
            }
            if !round.verificationNotes.isEmpty {
                detailField("Checks", round.verificationNotes, monospaced: false)
            }
            if !round.resubmittedJobIDs.isEmpty {
                detailField("Jobs", round.resubmittedJobIDs.joined(separator: ", "), monospaced: true)
            }
            if let diffStat = round.diffStat?.trimmingCharacters(in: .whitespacesAndNewlines), !diffStat.isEmpty {
                Text(diffStat)
                    .font(.system(.caption2, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            if let diffExcerpt = round.diffExcerpt?.trimmingCharacters(in: .whitespacesAndNewlines), !diffExcerpt.isEmpty {
                ScrollView(.horizontal) {
                    Text(diffExcerpt)
                        .font(.system(size: 10, design: .monospaced))
                        .textSelection(.enabled)
                }
                .padding(6)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(Color.primary.opacity(0.04))
                )
            }
        }
    }

    private func detailField(_ label: String, _ value: String, monospaced: Bool) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .frame(width: 62, alignment: .leading)
            Text(value)
                .font(monospaced ? .system(.caption2, design: .monospaced) : .caption2)
                .foregroundStyle(.primary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
    }
}
