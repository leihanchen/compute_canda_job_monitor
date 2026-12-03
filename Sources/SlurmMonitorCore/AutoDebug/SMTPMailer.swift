import Foundation

/// Persists the local SMTP password in a `0600` file outside `UserDefaults` to avoid Keychain prompts on ad-hoc builds.
public final class SMTPSecretStore: Sendable {
    public let fileURL: URL

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    /// Reads the stored SMTP password, stripping only trailing CR/LF characters while preserving internal characters.
    public func loadPassword() -> String {
        guard FileManager.default.fileExists(atPath: fileURL.path),
              let raw = try? String(contentsOf: fileURL, encoding: .utf8)
        else {
            return ""
        }
        return Self.stripTrailingLineBreaks(raw)
    }

    /// Saves `password` atomically with `0600` permissions, or removes the secret file when empty.
    public func savePassword(_ password: String) throws {
        let cleaned = Self.stripTrailingLineBreaks(password)
        let fm = FileManager.default

        if cleaned.isEmpty {
            if fm.fileExists(atPath: fileURL.path) {
                try fm.removeItem(at: fileURL)
            }
            return
        }

        let parentDir = fileURL.deletingLastPathComponent()
        try fm.createDirectory(
            at: parentDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )

        let tmpURL = parentDir.appendingPathComponent(".smtp-secret.\(UUID().uuidString).tmp", isDirectory: false)
        let data = Data(cleaned.utf8)
        guard fm.createFile(
            atPath: tmpURL.path,
            contents: data,
            attributes: [.posixPermissions: 0o600]
        ) else {
            throw CocoaError(.fileWriteUnknown)
        }
        defer { try? fm.removeItem(at: tmpURL) }

        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tmpURL.path)
        if fm.fileExists(atPath: fileURL.path) {
            _ = try fm.replaceItemAt(fileURL, withItemAt: tmpURL)
        } else {
            try fm.moveItem(at: tmpURL, to: fileURL)
        }
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
    }

    private static func stripTrailingLineBreaks(_ value: String) -> String {
        var result = value
        while let last = result.unicodeScalars.last, last.value == 0x0A || last.value == 0x0D {
            result.unicodeScalars.removeLast()
        }
        return result
    }
}

/// Complete validated SMTP delivery parameters passed to remote rounds and local fallback sends.
public struct RemoteSMTPDeliveryConfig: Codable, Equatable, Sendable {
    public var recipient: String
    public var sender: String
    public var host: String
    public var port: Int
    public var security: SMTPSecurity
    public var username: String
    public var password: String

    public init(
        recipient: String,
        sender: String,
        host: String,
        port: Int,
        security: SMTPSecurity,
        username: String,
        password: String
    ) {
        self.recipient = recipient
        self.sender = sender
        self.host = host
        self.port = port
        self.security = security
        self.username = username
        self.password = password
    }
}

/// Errors raised while validating or delivering a summary notification email via SMTP.
public enum MailerError: Error, Equatable, Sendable {
    case smtpNotConfigured(String)
    case invalidRecipient
    case invalidSender
    case commandFailed(String)
}

/// Sends auto-debug summary emails and exposes validated SMTP credentials for remote cluster delivery.
public protocol SummaryMailer: Sendable {
    func remoteDeliveryConfig(for settings: AppSettings) -> RemoteSMTPDeliveryConfig?
    func send(
        to recipient: String,
        settings: AppSettings,
        subject: String,
        body: String
    ) async -> Result<Void, MailerError>
}

/// Delivers auto-debug notification emails directly via `/usr/bin/curl` SMTP/SMTPS using an ephemeral `0600` config.
public struct SMTPMailer: SummaryMailer {
    public static let commandTimeout: TimeInterval = 20

    private let runner: any CommandRunner
    private let secretStore: SMTPSecretStore
    private let curlExecutablePath: String
    private let fileExists: @Sendable (String) -> Bool

    public init(
        runner: CommandRunner = ProcessCommandRunner(),
        secretStore: SMTPSecretStore,
        curlExecutablePath: String = "/usr/bin/curl",
        fileExists: @escaping @Sendable (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
    ) {
        self.runner = runner
        self.secretStore = secretStore
        self.curlExecutablePath = curlExecutablePath
        self.fileExists = fileExists
    }

    public func remoteDeliveryConfig(for settings: AppSettings) -> RemoteSMTPDeliveryConfig? {
        guard settings.emailNotificationsEnabled else { return nil }
        return try? resolveSenderConfig(
            recipient: settings.notificationEmail,
            settings: settings,
            password: secretStore.loadPassword()
        ).get()
    }

    public func send(
        to recipient: String,
        settings: AppSettings,
        subject: String,
        body: String
    ) async -> Result<Void, MailerError> {
        let config: RemoteSMTPDeliveryConfig
        switch resolveSenderConfig(recipient: recipient, settings: settings, password: secretStore.loadPassword()) {
        case .success(let resolved):
            config = resolved
        case .failure(let error):
            return .failure(error)
        }

        guard fileExists(curlExecutablePath) else {
            return .failure(.commandFailed("curl binary not found at \(curlExecutablePath)"))
        }

        let cfgURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("smon-smtp-\(UUID().uuidString).cfg", isDirectory: false)
        let cfgContents = Self.buildCurlConfig(config: config)
        guard FileManager.default.createFile(
            atPath: cfgURL.path,
            contents: Data(cfgContents.utf8),
            attributes: [.posixPermissions: 0o600]
        ) else {
            return .failure(.commandFailed("Failed to create temporary SMTP config file"))
        }
        defer { try? FileManager.default.removeItem(at: cfgURL) }

        let message = Self.buildRFC5322Message(
            from: config.sender,
            to: config.recipient,
            subject: subject,
            body: body
        )

        let result = await runner.run(
            curlExecutablePath,
            ["--silent", "--show-error", "--config", cfgURL.path, "--upload-file", "-"],
            stdin: message,
            timeout: Self.commandTimeout
        )

        if result.timedOut || result.exitCode != 0 {
            return .failure(.commandFailed(Self.formatCommandError(result: result, password: config.password)))
        }

        return .success(())
    }

    /// Validates an email address without CRLF characters or whitespace.
    public static func isValidEmailAddress(_ raw: String) -> Bool {
        guard !containsCRLF(raw) else { return false }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains(where: \.isWhitespace) else { return false }
        let parts = trimmed.split(separator: "@", omittingEmptySubsequences: false)
        return parts.count == 2 && !parts[0].isEmpty && !parts[1].isEmpty
    }

    /// Formats a plain-text notification subject and body summarizing an auto-debug session outcome.
    public static func formatNotificationEmail(
        session: DebugSession,
        summary: DebugRoundSummary?,
        outcomeLabel: String
    ) -> (subject: String, body: String) {
        let cleanOutcome = stripCRLF(outcomeLabel).trimmingCharacters(in: .whitespacesAndNewlines)
        let scriptName = stripCRLF(session.key.scriptDisplayName)
        let clusterName = stripCRLF(session.clusterName)
        let subject = "[Slurm Monitor] \(cleanOutcome): \(scriptName) (\(clusterName))"

        let timestamp = (summary?.completedAt ?? session.fixCompletedAt ?? session.updatedAt).formatted(.iso8601)
        let agentName = resolvedAgentName(session: session, summary: summary)
        let roundNumber = summary?.round ?? session.currentRound
        let roundDisplay = "\(roundNumber)/\(session.maxRounds)"

        let failedJobsBlock: String
        if session.attachedTasks.isEmpty {
            failedJobsBlock = "- None"
        } else {
            failedJobsBlock = session.attachedTasks.map { task in
                "- \(task.jobID) (\(task.jobName), state: \(task.rawState), exit: \(task.exitCode))"
            }.joined(separator: "\n")
        }

        let modifiedFilesBlock: String
        if let files = summary?.filesModified, !files.isEmpty {
            modifiedFilesBlock = files.map { "- \($0)" }.joined(separator: "\n")
        } else {
            modifiedFilesBlock = "- None"
        }

        let resubmittedDisplay = session.resubmittedJobIDs.isEmpty
            ? "None"
            : session.resubmittedJobIDs.joined(separator: ", ")

        let verdict = summary?.verdict ?? cleanOutcome
        let rootCause = summary?.rootCause ?? fallbackReason(for: session.phase)
        let summaryText = summary?.summary ?? "No round summary recorded."

        var lines = [
            "Cluster: \(session.clusterName)",
            "Script: \(session.key.canonicalScriptPath)",
            "Outcome: \(cleanOutcome)",
            "Verdict: \(verdict)",
            "Agent: \(agentName)",
            "Round: \(roundDisplay)",
            "Timestamp: \(timestamp)",
            "Resubmitted Slurm Jobs: \(resubmittedDisplay)",
            "",
            "Failed Jobs:",
            failedJobsBlock,
            "",
            "Root Cause:",
            rootCause,
            "",
            "Summary:",
            summaryText,
            "",
            "Modified Files:",
            modifiedFilesBlock
        ]

        if let verificationNotes = summary?.verificationNotes.trimmingCharacters(in: .whitespacesAndNewlines),
           !verificationNotes.isEmpty {
            lines.append("")
            lines.append("Verification Notes:")
            lines.append(verificationNotes)
        }

        if let diffStat = summary?.diffStat?.trimmingCharacters(in: .whitespacesAndNewlines),
           !diffStat.isEmpty {
            lines.append("")
            lines.append("Diff Stat:")
            lines.append(diffStat)
        }

        if let diffExcerpt = summary?.diffExcerpt?.trimmingCharacters(in: .whitespacesAndNewlines),
           !diffExcerpt.isEmpty {
            lines.append("")
            lines.append("Diff Excerpt:")
            lines.append(diffExcerpt)
        }

        return (subject: subject, body: lines.joined(separator: "\n"))
    }

    // MARK: - Private Helpers

    private func resolveSenderConfig(
        recipient: String,
        settings: AppSettings,
        password: String
    ) -> Result<RemoteSMTPDeliveryConfig, MailerError> {
        guard Self.isValidEmailAddress(recipient) else {
            return .failure(.invalidRecipient)
        }
        let trimmedRecipient = recipient.trimmingCharacters(in: .whitespacesAndNewlines)

        let host = settings.smtpHost.trimmingCharacters(in: .whitespacesAndNewlines)
        let username = settings.smtpUsername.trimmingCharacters(in: .whitespacesAndNewlines)
        let fromRaw = settings.smtpFromAddress.trimmingCharacters(in: .whitespacesAndNewlines)

        guard !host.isEmpty,
              !host.contains(where: \.isWhitespace),
              !Self.containsCRLF(host),
              (1...65535).contains(settings.smtpPort),
              !username.isEmpty,
              !Self.containsCRLF(username),
              !password.isEmpty,
              !Self.containsCRLF(password)
        else {
            return .failure(.smtpNotConfigured("Configure SMTP host, port, username, and password in Settings."))
        }

        let sender = fromRaw.isEmpty ? username : fromRaw
        guard Self.isValidEmailAddress(sender) else {
            return .failure(.invalidSender)
        }

        return .success(
            RemoteSMTPDeliveryConfig(
                recipient: trimmedRecipient,
                sender: sender,
                host: host,
                port: settings.smtpPort,
                security: settings.smtpSecurity,
                username: username,
                password: password
            )
        )
    }

    private static func buildCurlConfig(config: RemoteSMTPDeliveryConfig) -> String {
        let scheme = config.security == .sslTLS ? "smtps" : "smtp"
        let url = "\(scheme)://\(config.host):\(config.port)"
        return [
            "url = \"\(escapeCurlQuoted(url))\"",
            "ssl-reqd",
            "mail-from = \"\(escapeCurlQuoted(config.sender))\"",
            "mail-rcpt = \"\(escapeCurlQuoted(config.recipient))\"",
            "user = \"\(escapeCurlQuoted("\(config.username):\(config.password)"))\"",
            ""
        ].joined(separator: "\n")
    }

    private static func escapeCurlQuoted(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }

    private static func buildRFC5322Message(
        from: String,
        to: String,
        subject: String,
        body: String
    ) -> String {
        let cleanFrom = stripCRLF(from)
        let cleanTo = stripCRLF(to)
        let cleanSubject = stripCRLF(subject)
        let encodedSubject: String
        if cleanSubject.allSatisfy(\.isASCII) {
            encodedSubject = cleanSubject
        } else {
            encodedSubject = "=?UTF-8?B?\(Data(cleanSubject.utf8).base64EncodedString())?="
        }

        let normalizedBody = body
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\n", with: "\r\n")

        let headers = [
            "From: \(cleanFrom)",
            "To: \(cleanTo)",
            "Subject: \(encodedSubject)",
            "Date: \(formatRFC2822Date(Date()))",
            "Message-ID: <\(UUID().uuidString.lowercased())@slurm-monitor>",
            "MIME-Version: 1.0",
            "Content-Type: text/plain; charset=utf-8",
            "Content-Transfer-Encoding: 8bit"
        ].joined(separator: "\r\n")

        return "\(headers)\r\n\r\n\(normalizedBody)\r\n"
    }

    private static func formatRFC2822Date(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss Z"
        return formatter.string(from: date)
    }

    private static func containsCRLF(_ value: String) -> Bool {
        // Inspect Unicode scalars so CRLF pairs ("\r\n") are caught rather than treated as a single Character.
        value.unicodeScalars.contains { $0.value == 0x0D || $0.value == 0x0A }
    }

    private static func stripCRLF(_ value: String) -> String {
        String(value.unicodeScalars.filter { $0.value != 0x0D && $0.value != 0x0A })
    }

    private static func formatCommandError(result: CommandResult, password: String) -> String {
        let redact: (String) -> String = { text in
            guard !password.isEmpty else { return text }
            return text.replacingOccurrences(of: password, with: "<redacted>")
        }
        if result.timedOut {
            return "SMTP send timed out after \(Int(commandTimeout))s"
        }
        let stderr = redact(result.stderr.trimmingCharacters(in: .whitespacesAndNewlines))
        if !stderr.isEmpty {
            return "SMTP send failed (exit \(result.exitCode)): \(stderr)"
        }
        let stdout = redact(result.stdout.trimmingCharacters(in: .whitespacesAndNewlines))
        if !stdout.isEmpty {
            return "SMTP send failed (exit \(result.exitCode)): \(stdout)"
        }
        return "SMTP send failed with exit code \(result.exitCode)"
    }

    private static func resolvedAgentName(session: DebugSession, summary: DebugRoundSummary?) -> String {
        if let summary {
            return summary.agent.displayName
        }
        if let lastRound = session.rounds.last {
            return lastRound.agent.displayName
        }
        switch session.phase {
        case .waitingForClusterLogin(let agent),
             .preflightChecking(let agent),
             .debugging(let agent, _, _, _, _),
             .awaitingBatchApproval(let agent, _, _, _):
            return agent.displayName
        case .agentUnavailable(let info):
            return info.agent.displayName
        case .awaitingUserChoice, .watchingResubmitted, .completed, .skipped, .needsHumanAttention:
            return "N/A"
        }
    }

    private static func fallbackReason(for phase: DebugSessionPhase) -> String {
        switch phase {
        case .agentUnavailable(let info):
            return info.reason
        case .skipped(let reason), .needsHumanAttention(let reason):
            return reason
        default:
            return "N/A"
        }
    }
}
