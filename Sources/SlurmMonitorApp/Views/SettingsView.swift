import AppKit
import ServiceManagement
import SlurmMonitorCore
import SwiftUI

/// Settings popover configuring refresh interval, power, Dock, launch-at-login, and Auto-Debug options.
struct SettingsView: View {
    @EnvironmentObject private var env: AppEnvironment

    @State private var launchAtLoginMessage: String?
    @State private var himalayaExecutablePath: String?
    @State private var isSendingTestEmail = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text("Settings")
                    .font(.headline)

                Stepper(value: $env.settings.refreshIntervalMinutes, in: 1...30) {
                    HStack {
                        Text("Refresh interval")
                        Spacer()
                        Text("\(env.settings.refreshIntervalMinutes) min")
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                }

                Divider()

                VStack(alignment: .leading, spacing: 4) {
                    Toggle("Stay awake while plugged in", isOn: $env.settings.stayAwakeWhilePluggedIn)
                    Text(
                        "Prevents idle sleep on AC power while ≥1 connection is live. Long sleep, closed lid, and Wi-Fi/VPN changes still drop shared connections; only the future robot path survives those."
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                }

                Divider()

                VStack(alignment: .leading, spacing: 4) {
                    Toggle("Show in Dock", isOn: $env.settings.showInDock)
                    Text("Clicking the Dock icon opens this panel. The menu bar item is always shown.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Divider()

                VStack(alignment: .leading, spacing: 4) {
                    Toggle(
                        "Launch at login",
                        isOn: Binding(
                            get: { env.settings.launchAtLogin },
                            set: { updateLaunchAtLogin($0) }
                        )
                    )
                    if let launchAtLoginMessage {
                        Text(launchAtLoginMessage)
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                Divider()

                autoDebugSection
            }
            .padding(14)
        }
        .frame(width: 324, height: popoverHeight)
        .onAppear {
            syncLaunchAtLoginIfBundled()
            himalayaExecutablePath = env.autoDebug.mailer.resolvedExecutablePath()
        }
    }

    private var popoverHeight: Double {
        let screenHeight = Double(NSScreen.main?.visibleFrame.height ?? 900)
        return min(480, max(280, screenHeight - 180))
    }

    private var autoDebugSection: some View {
        let trimmedEmail = env.settings.notificationEmail.trimmingCharacters(in: .whitespacesAndNewlines)

        return VStack(alignment: .leading, spacing: 10) {
            Text("Auto-Debug")
                .font(.subheadline.weight(.semibold))

            VStack(alignment: .leading, spacing: 4) {
                Toggle("Auto-debug failed jobs", isOn: $env.settings.autoDebugEnabled)
                Text(
                    "Detects new non-hardware job failures, prompts for Codex or Grok Build, and auto-runs on the cluster after the timeout."
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Text("Default agent")
                Spacer()
                Picker("Default agent", selection: $env.settings.defaultCodingAgent) {
                    ForEach(CodingAgentKind.allCases) { agent in
                        Text(agent.displayName).tag(agent)
                    }
                }
                .labelsHidden()
                .frame(width: 130)
            }

            Stepper(value: choiceTimeoutMinutesBinding, in: 1...10) {
                HStack {
                    Text("Choice timeout")
                    Spacer()
                    Text("\(choiceTimeoutMinutesBinding.wrappedValue) min")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }

            Stepper(value: maxRoundsBinding, in: 1...3) {
                HStack {
                    Text("Max rounds")
                    Spacer()
                    Text("\(maxRoundsBinding.wrappedValue)")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                Toggle("Allow unsandboxed Codex on restricted clusters", isOn: $env.settings.allowUnsandboxedCodex)
                Text(
                    "Off by default. Enable only if a cluster kernel blocks Codex's workspace-write sandbox."
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Notification email")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField("you@example.com", text: $env.settings.notificationEmail)
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled()
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Himalaya account")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField("Default account (optional)", text: $env.settings.himalayaAccount)
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled()
            }

            HStack(spacing: 6) {
                Image(systemName: himalayaExecutablePath == nil ? "exclamationmark.triangle" : "checkmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(himalayaExecutablePath == nil ? .orange : .green)
                if let himalayaExecutablePath {
                    Text("himalaya: \(himalayaExecutablePath)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                } else {
                    Text("himalaya CLI not found (install via Homebrew)")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            HStack(spacing: 8) {
                Button(isSendingTestEmail ? "Sending…" : "Send Test Email") {
                    sendTestEmail()
                }
                .controlSize(.small)
                .disabled(isSendingTestEmail || trimmedEmail.isEmpty)

                Spacer()
            }

            if let status = env.autoDebug.testEmailStatus {
                Text(status)
                    .font(.caption2)
                    .foregroundStyle(status.hasPrefix("Failed:") ? .red : .secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var choiceTimeoutMinutesBinding: Binding<Int> {
        Binding(
            get: {
                max(1, min(10, Int((Double(env.settings.autoStartDelaySeconds) / 60.0).rounded())))
            },
            set: { newMinutes in
                env.settings.autoStartDelaySeconds = max(1, min(10, newMinutes)) * 60
            }
        )
    }

    private var maxRoundsBinding: Binding<Int> {
        Binding(
            get: {
                max(1, min(3, env.settings.maxAutoDebugRounds))
            },
            set: { newRounds in
                env.settings.maxAutoDebugRounds = max(1, min(3, newRounds))
            }
        )
    }

    private func sendTestEmail() {
        guard !isSendingTestEmail else { return }
        isSendingTestEmail = true
        Task {
            defer { isSendingTestEmail = false }
            await env.autoDebug.sendTestEmail(settings: env.settings)
            himalayaExecutablePath = env.autoDebug.mailer.resolvedExecutablePath()
        }
    }

    private func syncLaunchAtLoginIfBundled() {
        guard Bundle.main.bundleURL.pathExtension == "app" else { return }
        applyServiceStatus(SMAppService.mainApp.status)
    }

    private func updateLaunchAtLogin(_ enabled: Bool) {
        launchAtLoginMessage = nil
        do {
            if enabled {
                try SMAppService.mainApp.register()
                let status = SMAppService.mainApp.status
                if status == .requiresApproval {
                    applyServiceStatus(status)
                } else {
                    env.settings.launchAtLogin = true
                }
            } else {
                try SMAppService.mainApp.unregister()
                env.settings.launchAtLogin = false
            }
        } catch {
            env.settings.launchAtLogin = !enabled
            launchAtLoginMessage = "Could not update Login Items in this build: \(error.localizedDescription)"
        }
    }

    private func applyServiceStatus(_ status: SMAppService.Status) {
        switch status {
        case .enabled:
            if !env.settings.launchAtLogin {
                env.settings.launchAtLogin = true
            }
            launchAtLoginMessage = nil
        case .requiresApproval:
            if !env.settings.launchAtLogin {
                env.settings.launchAtLogin = true
            }
            launchAtLoginMessage = "Waiting for approval in System Settings → Login Items"
        case .notRegistered, .notFound:
            if env.settings.launchAtLogin {
                env.settings.launchAtLogin = false
            }
            launchAtLoginMessage = nil
        @unknown default:
            break
        }
    }
}
