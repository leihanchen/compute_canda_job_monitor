import AppKit
import ServiceManagement
import SlurmMonitorCore
import SwiftUI

/// Settings popover configuring refresh interval, power, Dock, launch-at-login, and Auto-Debug options.
struct SettingsView: View {
    @EnvironmentObject private var env: AppEnvironment

    @State private var launchAtLoginMessage: String?
    @State private var smtpPassword: String = ""
    @State private var isSendingTestEmail = false
    @State private var isEditingEmailConfig = false
    @State private var isSigningInToGlobus = false
    @State private var pairingDrafts: [String] = []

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

                Divider()

                resubmitSection
            }
            .padding(14)
        }
        .frame(width: 324, height: popoverHeight)
        .onAppear {
            syncLaunchAtLoginIfBundled()
            smtpPassword = env.loadSMTPPassword()
            isEditingEmailConfig = !isEmailConfigComplete
            pairingDrafts = env.settings.projectGroupPairings.map(\.text)
            Task { await env.refreshGlobusStatus() }
        }
    }

    private var popoverHeight: Double {
        let screenHeight = Double(NSScreen.main?.visibleFrame.height ?? 900)
        return min(480, max(280, screenHeight - 180))
    }

    private var isEmailConfigComplete: Bool {
        let trimmedEmail = env.settings.notificationEmail.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedHost = env.settings.smtpHost.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedUser = env.settings.smtpUsername.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawFrom = env.settings.smtpFromAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveFrom = rawFrom.isEmpty ? trimmedUser : rawFrom
        return SMTPMailer.isValidEmailAddress(trimmedEmail)
            && SMTPMailer.isValidEmailAddress(effectiveFrom)
            && !trimmedHost.isEmpty
            && !trimmedUser.isEmpty
            && !smtpPassword.isEmpty
            && (1...65535).contains(env.settings.smtpPort)
    }

    private var autoDebugSection: some View {
        let trimmedEmail = env.settings.notificationEmail.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedHost = env.settings.smtpHost.trimmingCharacters(in: .whitespacesAndNewlines)
        let isEmailReady = isEmailConfigComplete

        return VStack(alignment: .leading, spacing: 10) {
            Text("Auto-Debug")
                .font(.subheadline.weight(.semibold))

            VStack(alignment: .leading, spacing: 4) {
                Toggle("Automatic debugging", isOn: $env.settings.autoDebugEnabled)
                Text(
                    "When checked, failed scripts immediately trigger your default coding agent on the cluster (no countdown). When unchecked, Slurm Monitor notifies you when a job fails so you can choose whether to debug."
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
                Toggle("Share agent session per job script", isOn: $env.settings.shareSessionPerScript)
                Text(
                    "On by default. Jobs with the same batch script reuse one persistent Codex or Grok Build session across runs, using the script's project/repo folder as primary context."
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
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
                Toggle("Send summary email", isOn: emailEnabledBinding)
                Text(
                    "Optional. Send an outcome summary directly from the cluster login node when an auto-debug round finishes (even while your Mac sleeps)."
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }

            if env.settings.emailNotificationsEnabled {
                if !isEditingEmailConfig && isEmailReady {
                    savedEmailConfigCard(trimmedEmail: trimmedEmail, trimmedHost: trimmedHost)
                } else {
                    editableEmailConfigForm(trimmedHost: trimmedHost, isEmailReady: isEmailReady)
                }

                if let status = env.autoDebug.testEmailStatus {
                    Text(status)
                        .font(.caption2)
                        .foregroundStyle(status.hasPrefix("Failed") ? .red : .secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private var resubmitSection: some View {
        let hasEmailAddress = !env.settings.notificationEmail
            .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        return VStack(alignment: .leading, spacing: 10) {
            Text("Cross-cluster resubmission")
                .font(.subheadline.weight(.semibold))

            VStack(alignment: .leading, spacing: 4) {
                Toggle("Automatic job resubmission", isOn: $env.settings.autoResubmitEnabled)
                Text(
                    "Off by default. When a job stays pending longer than the wait time, its repository is copied to another logged-in cluster with Globus and the same job is submitted there. Both stay queued; the one still waiting is cancelled when the other starts."
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Text("Wait before moving")
                Spacer()
                Picker("Wait before moving", selection: $env.settings.autoResubmitWaitInterval) {
                    ForEach(ResubmitWaitInterval.allCases) { interval in
                        Text(interval.displayName).tag(interval)
                    }
                }
                .labelsHidden()
                .frame(width: 110)
            }
            .disabled(!env.settings.autoResubmitEnabled)

            VStack(alignment: .leading, spacing: 4) {
                Text("Project group pairing")
                ForEach(Array(pairingDrafts.indices), id: \.self) { index in
                    pairingRow(index)
                }
                Button("Add pairing") {
                    pairingDrafts.append("")
                }
                .controlSize(.small)
                Text(
                    "Needed when the same allocation has a different project group name on each cluster, otherwise project repositories are skipped for the other cluster."
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }

            VStack(alignment: .leading, spacing: 4) {
                Toggle("Email me when a resubmission fails", isOn: $env.settings.emailResubmitFailuresEnabled)
                    .disabled(!hasEmailAddress)
                Text(
                    hasEmailAddress
                        ? "Uses the address and SMTP settings from Auto-Debug above."
                        : "Save an email address under Auto-Debug first (turn on Send summary email)."
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }

            globusRow
        }
    }

    private var globusRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text("Globus")
                Spacer()
                Text(globusStatusText)
                    .font(.caption)
                    .foregroundStyle(globusStatusColor)
                Button(isSigningInToGlobus ? "Signing in…" : "Sign in") {
                    signInToGlobus()
                }
                .controlSize(.small)
                .disabled(isSigningInToGlobus || env.resubmit.globusStatus == .cliMissing)
            }
            Text("Collection IDs: ~/.slurm-monitor/globus-collections.json")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }

    private var globusStatusText: String {
        switch env.resubmit.globusStatus {
        case .some(.signedIn):
            return "Signed in"
        case .some(.signedOut):
            return "Not signed in"
        case .some(.cliMissing):
            return "globus CLI not found"
        case .none:
            return "Checking…"
        }
    }

    private var globusStatusColor: Color {
        switch env.resubmit.globusStatus {
        case .some(.signedIn):
            return .green
        case .some(.signedOut), .some(.cliMissing):
            return .orange
        case .none:
            return .secondary
        }
    }

    private func signInToGlobus() {
        isSigningInToGlobus = true
        Task {
            await env.signInToGlobus()
            isSigningInToGlobus = false
        }
    }

    private func pairingRow(_ index: Int) -> some View {
        let draft = Binding(
            get: { index < pairingDrafts.count ? pairingDrafts[index] : "" },
            set: { newValue in
                guard index < pairingDrafts.count else { return }
                pairingDrafts[index] = newValue
                commitPairings()
            }
        )
        let text = draft.wrappedValue.trimmingCharacters(in: .whitespaces)
        return VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                TextField("nibi=def-wangcs, tamia=aip-wangcs", text: draft)
                    .textFieldStyle(.roundedBorder)
                Button {
                    guard index < pairingDrafts.count else { return }
                    pairingDrafts.remove(at: index)
                    commitPairings()
                } label: {
                    Image(systemName: "minus.circle")
                }
                .buttonStyle(.borderless)
                .help("Remove this pairing")
            }
            if !text.isEmpty, ProjectGroupPairing(parsing: text) == nil {
                Text("Use nibi=def-wangcs, tamia=aip-wangcs")
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
    }

    /// Saves every draft that parses; an empty or unfinished field is simply not saved yet.
    private func commitPairings() {
        env.settings.projectGroupPairings = pairingDrafts.compactMap { ProjectGroupPairing(parsing: $0) }
    }

    private func savedEmailConfigCard(trimmedEmail: String, trimmedHost: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.green)
                Text("Saved")
                    .font(.caption.weight(.semibold))
                Spacer()
                Button("Edit") {
                    isEditingEmailConfig = true
                }
                .controlSize(.small)
            }

            Text("To: \(trimmedEmail)")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)

            Text("SMTP: \(trimmedHost):\(env.settings.smtpPort) (\(env.settings.smtpSecurity.shortLabel))")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)

            HStack(spacing: 8) {
                Button(isSendingTestEmail ? "Sending…" : "Send Test Email") {
                    sendTestEmail()
                }
                .controlSize(.small)
                .disabled(isSendingTestEmail)

                Spacer()
            }
        }
        .padding(8)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Color.secondary.opacity(0.08))
        )
    }

    private func editableEmailConfigForm(trimmedHost: String, isEmailReady: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Send summary to (recipient email)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField("you@example.com", text: $env.settings.notificationEmail)
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled()
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("SMTP Sender (remote cluster & test email)")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)

                HStack(spacing: 6) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Host")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        TextField("smtp.gmail.com", text: $env.settings.smtpHost)
                            .textFieldStyle(.roundedBorder)
                            .autocorrectionDisabled()
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Port")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        TextField("587", value: smtpPortBinding, format: .number.grouping(.never))
                            .textFieldStyle(.roundedBorder)
                            .monospacedDigit()
                            .frame(width: 62)
                    }
                }

                HStack {
                    Text("Security")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Picker("Security", selection: smtpSecurityBinding) {
                        ForEach(SMTPSecurity.allCases) { security in
                            Text(security.displayName).tag(security)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 150)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text("Username")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    TextField("sender@gmail.com", text: $env.settings.smtpUsername)
                        .textFieldStyle(.roundedBorder)
                        .autocorrectionDisabled()
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text("Password")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    SecureField("App password", text: smtpPasswordBinding)
                        .textFieldStyle(.roundedBorder)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text("From address (optional)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    TextField("Defaults to SMTP username", text: $env.settings.smtpFromAddress)
                        .textFieldStyle(.roundedBorder)
                        .autocorrectionDisabled()
                }
            }

            HStack(spacing: 6) {
                Image(systemName: isEmailReady ? "checkmark.circle.fill" : "info.circle")
                    .font(.caption)
                    .foregroundStyle(isEmailReady ? .green : .secondary)
                if isEmailReady {
                    Text("Ready: \(trimmedHost):\(env.settings.smtpPort) (\(env.settings.smtpSecurity.shortLabel))")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                } else {
                    Text("Enter valid recipient email and SMTP sender credentials")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            HStack(spacing: 8) {
                Button("Save") {
                    env.saveEmailSettings(password: smtpPassword)
                    isEditingEmailConfig = false
                }
                .controlSize(.small)
                .buttonStyle(.borderedProminent)
                .disabled(!isEmailReady)

                Button(isSendingTestEmail ? "Sending…" : "Send Test Email") {
                    env.saveEmailSettings(password: smtpPassword)
                    sendTestEmail()
                }
                .controlSize(.small)
                .disabled(isSendingTestEmail || !isEmailReady)

                Spacer()
            }
        }
    }

    private var emailEnabledBinding: Binding<Bool> {
        Binding(
            get: { env.settings.emailNotificationsEnabled },
            set: { newValue in
                env.settings.emailNotificationsEnabled = newValue
                isEditingEmailConfig = newValue ? !isEmailConfigComplete : false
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

    private var smtpPortBinding: Binding<Int> {
        Binding(
            get: {
                max(1, min(65535, env.settings.smtpPort))
            },
            set: { newPort in
                env.settings.smtpPort = max(1, min(65535, newPort))
            }
        )
    }

    private var smtpSecurityBinding: Binding<SMTPSecurity> {
        Binding(
            get: { env.settings.smtpSecurity },
            set: { newSecurity in
                let oldSecurity = env.settings.smtpSecurity
                env.settings.smtpSecurity = newSecurity
                if env.settings.smtpPort == oldSecurity.defaultPort {
                    env.settings.smtpPort = newSecurity.defaultPort
                }
            }
        )
    }

    private var smtpPasswordBinding: Binding<String> {
        Binding(
            get: { smtpPassword },
            set: { newPassword in
                smtpPassword = newPassword
                env.saveSMTPPassword(newPassword)
            }
        )
    }

    private func sendTestEmail() {
        guard !isSendingTestEmail else { return }
        isSendingTestEmail = true
        Task {
            defer { isSendingTestEmail = false }
            await env.sendAutoDebugTestEmail()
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
