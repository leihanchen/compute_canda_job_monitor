import AppKit
import SlurmMonitorCore
import SwiftUI

private enum PanelTab: String, CaseIterable, Identifiable {
    case overview = "Overview"
    case jobs = "Jobs"
    case debug = "Debug"
    case clusters = "Clusters"

    var id: String { rawValue }
}

private enum PanelSheet: Identifiable {
    case addCluster
    case login
    case agentUnavailable(AgentUnavailableAlert)

    var id: String {
        switch self {
        case .addCluster:
            return "addCluster"
        case .login:
            return "login"
        case .agentUnavailable(let alert):
            return "agentUnavailable-\(alert.id.uuidString)"
        }
    }
}

/// Floating menu-bar panel hosting Overview, Jobs, Debug, and Clusters tabs plus settings and quit controls.
struct PanelView: View {
    @EnvironmentObject private var env: AppEnvironment

    @State private var selectedTab: PanelTab = .overview
    @State private var showingSettings = false

    // User-adjustable panel size, persisted across launches.
    @AppStorage("panelWidth") private var panelWidth: Double = PanelSize.defaultWidth
    @AppStorage("panelContentHeight") private var contentHeight: Double = PanelSize.defaultContentHeight

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            let now = context.date
            let dashboard = Dashboard(clusters: env.model.clusters, now: now)

            VStack(alignment: .leading, spacing: 10) {
                header(dashboard: dashboard, now: now)

                if env.model.clusters.isEmpty || env.isCompletingOnboarding {
                    WelcomeView(isSheet: false)
                } else {
                    Picker("Section", selection: $selectedTab) {
                        ForEach(PanelTab.allCases) { tab in
                            Text(tabLabel(for: tab)).tag(tab)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()

                    ScrollView {
                        tabContent(now: now)
                            .padding(.vertical, 2)
                    }
                    .frame(height: PanelSize.clampedContentHeight(contentHeight))
                }

                Divider()
                footer
            }
            .padding(12)
            .frame(width: PanelSize.clampedWidth(panelWidth))
        }
        .onAppear {
            Task {
                await env.refreshAll(.panelOpened)
            }
        }
        .sheet(item: activeSheetBinding, onDismiss: {
            env.handleSheetDismissed()
        }) { sheet in
            sheetContent(for: sheet)
                .environmentObject(env)
        }
    }

    private func header(dashboard: Dashboard, now: Date) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                Text("Slurm Jobs · \(env.displayUsername)")
                    .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 4)

                HStack(spacing: 4) {
                    Circle()
                        .fill(liveCountColor(dashboard: dashboard))
                        .frame(width: 7, height: 7)
                    Text("\(dashboard.liveCount)/\(dashboard.enabledCount) live")
                        .font(.caption.weight(.medium).monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }

            HStack(spacing: 8) {
                Text(updatedStatusText(now: now))
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Spacer(minLength: 4)

                Button {
                    Task {
                        await env.refreshAll(.manual)
                    }
                } label: {
                    if env.isRefreshing {
                        ProgressView()
                            .controlSize(.mini)
                    } else {
                        Image(systemName: "arrow.clockwise")
                            .font(.caption.weight(.semibold))
                    }
                }
                .buttonStyle(.borderless)
                .disabled(env.isRefreshing)
                .help("Refresh all clusters now")
                .accessibilityLabel("Refresh all clusters")
            }
        }
    }

    @ViewBuilder
    private func tabContent(now: Date) -> some View {
        switch selectedTab {
        case .overview:
            OverviewTab(
                now: now,
                onSelectJobsTab: { selectedTab = .jobs },
                onSelectDebugTab: { selectedTab = .debug },
                onSelectClustersTab: { selectedTab = .clusters }
            )
        case .jobs:
            JobsTab(now: now)
        case .debug:
            DebugTab(now: now) {
                selectedTab = .clusters
            }
        case .clusters:
            ClustersTab(now: now)
        }
    }

    private func tabLabel(for tab: PanelTab) -> String {
        if tab == .debug, env.autoDebug.attentionCount > 0 {
            return "Debug (\(env.autoDebug.attentionCount))"
        }
        return tab.rawValue
    }

    private var footer: some View {
        HStack(spacing: 12) {
            Spacer()

            Button {
                showingSettings.toggle()
            } label: {
                Image(systemName: "gearshape")
                    .font(.callout)
            }
            .buttonStyle(.borderless)
            .help("Settings")
            .accessibilityLabel("Settings")
            .popover(isPresented: $showingSettings, arrowEdge: .bottom) {
                SettingsView()
                    .environmentObject(env)
            }

            Button {
                env.onStateChange?()
                NSApplication.shared.terminate(nil)
            } label: {
                Image(systemName: "power")
                    .font(.callout)
            }
            .buttonStyle(.borderless)
            .help("Quit Slurm Monitor")
            .accessibilityLabel("Quit")

            ResizeGrip(width: $panelWidth, contentHeight: $contentHeight)
        }
    }

    private var activeSheetBinding: Binding<PanelSheet?> {
        Binding(
            get: {
                if env.isAddingCluster {
                    return .addCluster
                }
                if env.activeLoginState != nil {
                    return .login
                }
                if let alert = env.autoDebug.pendingAgentUnavailableAlert {
                    return .agentUnavailable(alert)
                }
                return nil
            },
            set: { newValue in
                if newValue == nil {
                    if env.isAddingCluster {
                        env.isAddingCluster = false
                    } else if env.activeLoginState != nil {
                        env.cancelLogin()
                    } else {
                        env.dismissAgentUnavailableAlert()
                    }
                }
            }
        )
    }

    @ViewBuilder
    private func sheetContent(for sheet: PanelSheet) -> some View {
        switch sheet {
        case .addCluster:
            WelcomeView(isSheet: true)

        case .login:
            if let state = env.activeLoginState {
                LoginSheet(state: state)
            } else {
                EmptyView()
            }

        case .agentUnavailable(let alert):
            AgentUnavailableSheet(alert: alert)
        }
    }

    private func liveCountColor(dashboard: Dashboard) -> Color {
        if dashboard.enabledCount == 0 || dashboard.liveCount == 0 {
            return dashboard.hasStale ? .orange : .secondary
        }
        if dashboard.liveCount == dashboard.enabledCount {
            return .green
        }
        let hasWarning = dashboard.hasStale || env.model.clusters.contains { view in
            guard view.config.enabled else { return false }
            if case .error = env.effectiveStatus(for: view) { return true }
            return false
        }
        return hasWarning ? .orange : .secondary
    }

    private func updatedStatusText(now: Date) -> String {
        guard let latest = env.latestSnapshotDate else {
            return "Updated —"
        }
        return "Updated \(Dashboard.ageText(now.timeIntervalSince(latest)))"
    }
}

private struct AgentUnavailableSheet: View {
    @EnvironmentObject private var env: AppEnvironment

    let alert: AgentUnavailableAlert

    @State private var copiedInstructions = false

    var body: some View {
        let otherAgent: CodingAgentKind = (alert.info.agent == .codex) ? .grokBuild : .codex

        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.title3)
                    .foregroundStyle(.red)
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(alert.info.agent.displayName) Unavailable on \(alert.info.clusterName)")
                        .font(.headline)
                    Text("Script: \(alert.scriptDisplayName)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }

            Text(alert.info.reason)
                .font(.caption)
                .foregroundStyle(.red)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)

            Card("How to fix on \(alert.info.clusterName)") {
                VStack(alignment: .leading, spacing: 8) {
                    Text(alert.info.remediation)
                        .font(.system(.caption2, design: .monospaced))
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)

                    HStack {
                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(alert.info.remediation, forType: .string)
                            copiedInstructions = true
                        } label: {
                            Label(
                                copiedInstructions ? "Copied" : "Copy Instructions",
                                systemImage: copiedInstructions ? "checkmark" : "doc.on.doc"
                            )
                        }
                        .controlSize(.small)
                        Spacer()
                    }
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Button("Switch to \(otherAgent.displayName)") {
                        env.dismissAgentUnavailableAlert()
                        env.chooseAutoDebugAgent(alert.sessionID, agent: otherAgent)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)

                    if alert.info.isSandboxRestriction && !env.settings.allowUnsandboxedCodex {
                        Button("Enable Unsandboxed & Retry") {
                            env.enableUnsandboxedCodexAndRetry(alert.sessionID)
                        }
                        .controlSize(.small)
                    }

                    Spacer(minLength: 0)
                }

                HStack(spacing: 6) {
                    Button("Retry") {
                        env.dismissAgentUnavailableAlert()
                        env.chooseAutoDebugAgent(alert.sessionID, agent: alert.info.agent)
                    }
                    .controlSize(.small)

                    Button("Skip") {
                        env.skipAutoDebug(alert.sessionID)
                    }
                    .controlSize(.small)

                    Spacer()

                    Button("Dismiss", role: .cancel) {
                        env.dismissAgentUnavailableAlert()
                    }
                    .controlSize(.small)
                    .keyboardShortcut(.cancelAction)
                }
            }
        }
        .padding(16)
        .frame(width: 360)
    }
}
