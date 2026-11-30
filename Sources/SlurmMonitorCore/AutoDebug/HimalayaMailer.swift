import Foundation

/// Errors raised while validating or delivering a summary notification email via `himalaya`.
public enum MailerError: Error, Equatable, Sendable {
    case binaryNotFound
    case invalidRecipient
    case commandFailed(String)
}

/// Sends auto-debug summary emails using a local mail CLI.
public protocol SummaryMailer: Sendable {
    func resolvedExecutablePath() -> String?
    func send(to recipient: String, account: String, subject: String, body: String) async -> Result<Void, MailerError>
}

/// Delivers auto-debug notification emails through the local `himalaya` CLI (`template write` -> `template send`).
public struct HimalayaMailer: SummaryMailer {
    public static let commandTimeout: TimeInterval = 20

    public static var defaultSearchPaths: [String] {
        var paths = [
            "/opt/homebrew/bin/himalaya",
            "/usr/local/bin/himalaya",
            (NSHomeDirectory() as NSString).appendingPathComponent(".cargo/bin/himalaya")
        ]
        if let pathEnv = ProcessInfo.processInfo.environment["PATH"] {
            for directory in pathEnv.split(separator: ":").map(String.init) where !directory.isEmpty {
                let candidate = (directory as NSString).appendingPathComponent("himalaya")
                if !paths.contains(candidate) {
                    paths.append(candidate)
                }
            }
        }
        return paths
    }

    private let runner: any CommandRunner
    private let searchPaths: [String]
    private let fileExists: @Sendable (String) -> Bool

    public init(
        runner: CommandRunner = ProcessCommandRunner(),
        searchPaths: [String] = Self.defaultSearchPaths,
        fileExists: @escaping @Sendable (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
    ) {
        self.runner = runner
        self.searchPaths = searchPaths
        self.fileExists = fileExists
    }

    public func resolvedExecutablePath() -> String? {
        searchPaths.first(where: fileExists)
    }

    public func send(
        to recipient: String,
        account: String,
        subject: String,
        body: String
    ) async -> Result<Void, MailerError> {
        guard !Self.containsCRLF(recipient) else {
            return .failure(.invalidRecipient)
        }
        let trimmedRecipient = recipient.trimmingCharacters(in: .whitespacesAndNewlines)
        let recipientParts = trimmedRecipient.split(separator: "@", omittingEmptySubsequences: false)
        guard !trimmedRecipient.isEmpty,
              recipientParts.count == 2,
              !recipientParts[0].isEmpty,
              !recipientParts[1].isEmpty else {
            return .failure(.invalidRecipient)
        }

        guard let executable = resolvedExecutablePath() else {
            return .failure(.binaryNotFound)
        }

        let sanitizedSubject = Self.stripCRLF(subject)
        let trimmedAccount = Self.stripCRLF(account).trimmingCharacters(in: .whitespacesAndNewlines)
        let escapedBody = Self.escapeMML(body)

        var writeArgs = ["template", "write"]
        if !trimmedAccount.isEmpty {
            writeArgs.append(contentsOf: ["-a", trimmedAccount])
        }
        writeArgs.append(contentsOf: [
            "-H", "To:\(trimmedRecipient)",
            "-H", "Subject:\(sanitizedSubject)",
            escapedBody
        ])

        let writeResult = await runner.run(executable, writeArgs, stdin: nil, timeout: Self.commandTimeout)
        if writeResult.timedOut || writeResult.exitCode != 0 {
            return .failure(.commandFailed(Self.formatCommandError(subcommand: "template write", result: writeResult)))
        }

        var sendArgs = ["template", "send"]
        if !trimmedAccount.isEmpty {
            sendArgs.append(contentsOf: ["-a", trimmedAccount])
        }

        let sendResult = await runner.run(executable, sendArgs, stdin: writeResult.stdout, timeout: Self.commandTimeout)
        if sendResult.timedOut || sendResult.exitCode != 0 {
            return .failure(.commandFailed(Self.formatCommandError(subcommand: "template send", result: sendResult)))
        }

        return .success(())
    }

    /// Neutralizes MML attachment/part directives (`<#...#>`) in untrusted log or agent text.
    public static func escapeMML(_ body: String) -> String {
        body.replacingOccurrences(of: "<#", with: "< #")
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

    private static func containsCRLF(_ value: String) -> Bool {
        // Inspect Unicode scalars so CRLF pairs ("\r\n") are caught rather than treated as a single Character.
        value.unicodeScalars.contains { $0.value == 0x0D || $0.value == 0x0A }
    }

    private static func stripCRLF(_ value: String) -> String {
        String(value.unicodeScalars.filter { $0.value != 0x0D && $0.value != 0x0A })
    }

    private static func formatCommandError(subcommand: String, result: CommandResult) -> String {
        if result.timedOut {
            return "himalaya \(subcommand) timed out after \(Int(commandTimeout))s"
        }
        let stderr = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        if !stderr.isEmpty {
            return "himalaya \(subcommand) failed (exit \(result.exitCode)): \(stderr)"
        }
        let stdout = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        if !stdout.isEmpty {
            return "himalaya \(subcommand) failed (exit \(result.exitCode)): \(stdout)"
        }
        return "himalaya \(subcommand) failed with exit code \(result.exitCode)"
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
