import SlurmMonitorCore
import SwiftUI

/// Rounded Zest-style card container supporting both Light and Dark appearances.
struct Card<Content: View>: View {
    let title: String?
    let trailing: String?
    @ViewBuilder let content: () -> Content

    init(
        _ title: String? = nil,
        trailing: String? = nil,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.title = title
        self.trailing = trailing
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if title != nil || trailing != nil {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    if let title {
                        Text(title)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 4)
                    if let trailing {
                        Text(trailing)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            content()
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor).opacity(0.75))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75)
        )
    }
}

/// Compact status dot reflecting live (`●`), stale (`◐`), logging-in, or disconnected (`○`) cluster state.
struct StatusDot: View {
    let status: ClusterStatus
    var enabled: Bool = true

    var body: some View {
        Group {
            if !enabled {
                Image(systemName: "circle")
                    .foregroundStyle(.tertiary)
            } else {
                switch status {
                case .live:
                    Image(systemName: "circle.fill")
                        .foregroundStyle(.green)
                case .stale:
                    Image(systemName: "circle.lefthalf.filled")
                        .foregroundStyle(.orange)
                case .needsLogin:
                    Image(systemName: "circle")
                        .foregroundStyle(.secondary)
                case .loggingIn:
                    ProgressView()
                        .controlSize(.mini)
                case .error(let error):
                    Image(systemName: "circle")
                        .foregroundStyle(errorColor(for: error))
                }
            }
        }
        .font(.system(size: 9, weight: .semibold))
        .frame(width: 11, height: 11)
        .accessibilityLabel(accessibilityText)
    }

    private func errorColor(for error: ClusterError) -> Color {
        switch error {
        case .needsLogin:
            return .secondary
        case .needsSSHKey, .mfaFailed, .unreachable:
            return .orange
        case .noAccess, .slurmFailed:
            return .red
        }
    }

    private var accessibilityText: String {
        guard enabled else { return "Disabled" }
        switch status {
        case .live:
            return "Live"
        case .stale:
            return "Stale"
        case .needsLogin:
            return ClusterError.needsLogin.shortLabel
        case .loggingIn:
            return "Logging in"
        case .error(let error):
            return error.shortLabel
        }
    }
}

/// Coloured rounded badge representing a `JobState`.
struct StatePill: View {
    let state: JobState

    var body: some View {
        Text(state.shortBadgeLabel)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(
                Capsule(style: .continuous)
                    .fill(tint.opacity(0.15))
            )
    }

    private var tint: Color {
        switch state {
        case .running, .completed:
            return .green
        case .completing:
            return .teal
        case .pending, .timeout:
            return .orange
        case .failed, .outOfMemory:
            return .red
        case .cancelled, .other:
            return .secondary
        }
    }
}

/// Horizontal elapsed-versus-limit bar with compact time labels.
struct TimeBar: View {
    let elapsed: TimeInterval?
    let limit: TimeInterval?
    var summary: String? = nil

    var body: some View {
        HStack(spacing: 6) {
            if let ratio = SlurmDisplayFormatter.progressRatio(elapsed: elapsed, limit: limit) {
                GeometryReader { proxy in
                    ZStack(alignment: .leading) {
                        Capsule(style: .continuous)
                            .fill(Color.primary.opacity(0.10))
                        Capsule(style: .continuous)
                            .fill(barColor(for: ratio))
                            .frame(width: max(2, proxy.size.width * ratio))
                    }
                }
                .frame(width: 58, height: 5)
            }

            Text(summary ?? SlurmDisplayFormatter.timeText(elapsed: elapsed, limit: limit))
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(summary == nil ? 1 : nil)
                .fixedSize(horizontal: false, vertical: summary != nil)
        }
    }

    private func barColor(for ratio: Double) -> Color {
        if ratio >= 0.95 { return .red }
        if ratio >= 0.80 { return .orange }
        return .blue
    }
}

extension SlurmDisplayFormatter {
    static func endedSummary(for job: EndedJob) -> (symbol: String, label: String, color: Color) {
        switch job.state {
        case .completed:
            return ("✓", "Completed", .green)
        case .failed:
            let code = formattedExitCode(job.exitCode)
            return ("✗", code.isEmpty ? "Failed" : "Failed (\(code))", .red)
        case .timeout:
            return ("✗", "Timeout", .orange)
        case .outOfMemory:
            return ("✗", "Out of memory", .red)
        case .cancelled:
            return ("✗", "Cancelled", .secondary)
        case .running, .pending, .completing, .other:
            return ("•", job.state.displayLabel, .secondary)
        }
    }

    private static func formattedExitCode(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let parts = trimmed.split(separator: ":", omittingEmptySubsequences: false)
        if parts.count == 2, parts[1] == "0" {
            return String(parts[0])
        }
        return trimmed
    }
}

extension JobState {
    var displayLabel: String {
        switch self {
        case .running:
            return "Running"
        case .pending:
            return "Pending"
        case .completing:
            return "Completing"
        case .completed:
            return "Completed"
        case .failed:
            return "Failed"
        case .timeout:
            return "Timeout"
        case .outOfMemory:
            return "Out of memory"
        case .cancelled:
            return "Cancelled"
        case .other:
            return "Other"
        }
    }
}
