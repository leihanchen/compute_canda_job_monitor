import Foundation
import Testing
@testable import SlurmMonitorCore

private final class CapturedCurlInvocation: @unchecked Sendable {
    private let lock = NSLock()
    private var _configPath: String?
    private var _configContents: String?
    private var _configPermissions: Int?

    func capture(args: [String]) {
        guard let idx = args.firstIndex(of: "--config"), idx + 1 < args.count else { return }
        let path = args[idx + 1]
        let contents = try? String(contentsOfFile: path, encoding: .utf8)
        let perms = (try? FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? NSNumber)?.intValue
        lock.lock()
        _configPath = path
        _configContents = contents
        _configPermissions = perms
        lock.unlock()
    }

    var configPath: String? {
        lock.lock()
        defer { lock.unlock() }
        return _configPath
    }

    var configContents: String? {
        lock.lock()
        defer { lock.unlock() }
        return _configContents
    }

    var configPermissions: Int? {
        lock.lock()
        defer { lock.unlock() }
        return _configPermissions
    }
}

@Test func secretStoreSavesWith0600PreservesSpacesTrimsLineBreaksAndDeletesWhenEmpty() throws {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("SMTPSecretStoreTests-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let secretURL = dir.appendingPathComponent("smtp-secret", isDirectory: false)
    let store = SMTPSecretStore(fileURL: secretURL)

    #expect(store.loadPassword() == "")

    try store.savePassword("abcd efgh ijkl mnop\r\n")
    #expect(store.loadPassword() == "abcd efgh ijkl mnop")

    let attrs = try FileManager.default.attributesOfItem(atPath: secretURL.path)
    let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue
    #expect(perms == 0o600)

    try store.savePassword("updated\"secret\\1\n")
    #expect(store.loadPassword() == "updated\"secret\\1")

    try store.savePassword("")
    #expect(!FileManager.default.fileExists(atPath: secretURL.path))
    #expect(store.loadPassword() == "")
}

@Test func sendUsesEphemeral0600CurlConfigSupportsSTARTTLSAndSSLTLSAndDeletesConfig() async throws {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("SMTPMailerTests-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let store = SMTPSecretStore(fileURL: dir.appendingPathComponent("smtp-secret"))
    try store.savePassword("app\"pass\\secret")

    let fake = FakeRunner()
    let capturedStartTLS = CapturedCurlInvocation()
    fake.enqueue(
        where: { _, args, _ in
            capturedStartTLS.capture(args: args)
            return true
        },
        result: CommandResult(exitCode: 0, stdout: "", stderr: "", timedOut: false)
    )

    let mailer = SMTPMailer(
        runner: fake,
        secretStore: store,
        curlExecutablePath: "/usr/bin/curl",
        fileExists: { $0 == "/usr/bin/curl" }
    )

    let startTLSSettings = AppSettings(
        notificationEmail: "user@example.com",
        smtpHost: "smtp.gmail.com",
        smtpPort: 587,
        smtpSecurity: .startTLS,
        smtpUsername: "sender@gmail.com",
        smtpFromAddress: ""
    )
    let r1 = await mailer.send(
        to: "user@example.com",
        settings: startTLSSettings,
        subject: "[Slurm Monitor] fixed: train.slurm",
        body: "Line 1\nLine 2"
    )
    #expect(r1.failureValue == nil)
    #expect(fake.calls.count == 1)
    #expect(fake.calls[0].executable == "/usr/bin/curl")
    #expect(fake.calls[0].args.contains("--config"))
    #expect(fake.calls[0].args.contains("--upload-file"))
    #expect(fake.calls[0].args.contains("-"))
    #expect(!fake.calls[0].args.joined(separator: " ").contains("app\"pass\\secret"))
    #expect(fake.timeouts == [20])

    let cfgPath1 = try #require(capturedStartTLS.configPath)
    let cfgText1 = try #require(capturedStartTLS.configContents)
    #expect(capturedStartTLS.configPermissions == 0o600)
    #expect(cfgText1.contains(#"url = "smtp://smtp.gmail.com:587""#))
    #expect(cfgText1.contains("ssl-reqd"))
    #expect(cfgText1.contains(#"mail-from = "sender@gmail.com""#))
    #expect(cfgText1.contains(#"mail-rcpt = "user@example.com""#))
    #expect(cfgText1.contains(#"user = "sender@gmail.com:app\"pass\\secret""#))
    #expect(!FileManager.default.fileExists(atPath: cfgPath1))

    let message = try #require(fake.calls[0].stdin)
    #expect(message.contains("From: sender@gmail.com\r\n"))
    #expect(message.contains("To: user@example.com\r\n"))
    #expect(message.contains("Subject: [Slurm Monitor] fixed: train.slurm\r\n"))
    #expect(message.contains("MIME-Version: 1.0\r\n"))
    #expect(message.contains("\r\n\r\nLine 1\r\nLine 2\r\n"))

    let capturedSSLTLS = CapturedCurlInvocation()
    fake.enqueue(
        where: { _, args, _ in
            capturedSSLTLS.capture(args: args)
            return true
        },
        result: CommandResult(exitCode: 0, stdout: "", stderr: "", timedOut: false)
    )
    let sslSettings = AppSettings(
        notificationEmail: "user@example.com",
        smtpHost: "smtp.fastmail.com",
        smtpPort: 465,
        smtpSecurity: .sslTLS,
        smtpUsername: "acct@fastmail.com",
        smtpFromAddress: "alerts@lab.org"
    )
    let r2 = await mailer.send(
        to: "user@example.com",
        settings: sslSettings,
        subject: "Subject",
        body: "Body"
    )
    #expect(r2.failureValue == nil)
    let cfgPath2 = try #require(capturedSSLTLS.configPath)
    let cfgText2 = try #require(capturedSSLTLS.configContents)
    #expect(cfgText2.contains(#"url = "smtps://smtp.fastmail.com:465""#))
    #expect(cfgText2.contains(#"mail-from = "alerts@lab.org""#))
    #expect(!FileManager.default.fileExists(atPath: cfgPath2))
}

@Test func sendRejectsInvalidRecipientSenderUnconfiguredAndRedactsPasswordOnError() async throws {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("SMTPMailerErrorTests-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let store = SMTPSecretStore(fileURL: dir.appendingPathComponent("smtp-secret"))
    let fake = FakeRunner()
    let mailer = SMTPMailer(
        runner: fake,
        secretStore: store,
        curlExecutablePath: "/usr/bin/curl",
        fileExists: { $0 == "/usr/bin/curl" }
    )

    let validSettings = AppSettings(
        notificationEmail: "user@example.com",
        smtpHost: "smtp.gmail.com",
        smtpPort: 587,
        smtpSecurity: .startTLS,
        smtpUsername: "sender@gmail.com"
    )

    // Missing password -> smtpNotConfigured
    #expect(mailer.remoteDeliveryConfig(for: validSettings) == nil)
    let noPass = await mailer.send(to: "user@example.com", settings: validSettings, subject: "S", body: "B")
    guard case .failure(.smtpNotConfigured) = noPass else {
        Issue.record("Expected smtpNotConfigured when password missing, got \(noPass)")
        return
    }

    try store.savePassword("super-secret-pw")
    #expect(mailer.remoteDeliveryConfig(for: validSettings)?.password == "super-secret-pw")

    var disabledSettings = validSettings
    disabledSettings.emailNotificationsEnabled = false
    #expect(mailer.remoteDeliveryConfig(for: disabledSettings) == nil)
    disabledSettings.emailNotificationsEnabled = true
    #expect(mailer.remoteDeliveryConfig(for: disabledSettings)?.password == "super-secret-pw")

    // Invalid recipients
    let invalidRecipients = [
        "",
        "   \t ",
        "not-an-email",
        "@example.com",
        "user@",
        "user@example.com\nBcc: evil@example.com",
        "user@example.com\rBcc: evil@example.com"
    ]
    for recipient in invalidRecipients {
        let res = await mailer.send(to: recipient, settings: validSettings, subject: "S", body: "B")
        #expect(res.failureValue == .invalidRecipient)
    }

    // Invalid sender From
    var badFromSettings = validSettings
    badFromSettings.smtpFromAddress = "bad-sender\nBcc: evil@example.com"
    let badFrom = await mailer.send(to: "user@example.com", settings: badFromSettings, subject: "S", body: "B")
    #expect(badFrom.failureValue == .invalidSender)

    // Missing SMTP host
    var missingHost = validSettings
    missingHost.smtpHost = "  "
    let noHost = await mailer.send(to: "user@example.com", settings: missingHost, subject: "S", body: "B")
    guard case .failure(.smtpNotConfigured) = noHost else {
        Issue.record("Expected smtpNotConfigured for blank host, got \(noHost)")
        return
    }
    #expect(fake.calls.isEmpty)

    // CRLF stripped from subject & non-ASCII subject RFC 2047 encoded
    fake.enqueue(
        where: { _, _, _ in true },
        result: CommandResult(exitCode: 0, stdout: "", stderr: "", timedOut: false)
    )
    let crlfRes = await mailer.send(
        to: "  user@example.com  ",
        settings: validSettings,
        subject: "Fixed\r\nBcc: attacker@example.com",
        body: "Hello"
    )
    #expect(crlfRes.failureValue == nil)
    let sentMsg = try #require(fake.calls.last?.stdin)
    #expect(sentMsg.contains("Subject: FixedBcc: attacker@example.com\r\n"))
    #expect(!sentMsg.contains("\r\nBcc:"))

    // Password redacted on curl error
    fake.enqueue(
        where: { _, _, _ in true },
        result: CommandResult(exitCode: 67, stdout: "", stderr: "auth failed for super-secret-pw", timedOut: false)
    )
    let failRes = await mailer.send(to: "user@example.com", settings: validSettings, subject: "S", body: "B")
    guard case .failure(.commandFailed(let errMsg)) = failRes else {
        Issue.record("Expected commandFailed, got \(failRes)")
        return
    }
    #expect(!errMsg.contains("super-secret-pw"))
    #expect(errMsg.contains("<redacted>"))

    // Timeout
    fake.enqueue(
        where: { _, _, _ in true },
        result: CommandResult(exitCode: -1, stdout: "", stderr: "", timedOut: true)
    )
    let timeoutRes = await mailer.send(to: "user@example.com", settings: validSettings, subject: "S", body: "B")
    guard case .failure(.commandFailed(let timeoutMsg)) = timeoutRes else {
        Issue.record("Expected commandFailed on timeout, got \(timeoutRes)")
        return
    }
    #expect(timeoutMsg.localizedCaseInsensitiveContains("timed out"))
}

@Test func formatNotificationEmailIncludesSummaryAndSessionDetails() {
    let timestamp = Date(timeIntervalSince1970: 1_764_537_332)
    let key = SessionKey(clusterID: UUID(), canonicalScriptPath: "/scratch/user/proj/train.slurm")
    let tasks = [
        FailedTaskSpec(
            jobID: "1001_0",
            jobName: "train",
            rawState: "FAILED",
            exitCode: "1:0",
            workDir: "/scratch/user/proj",
            canonicalScriptPath: "/scratch/user/proj/train.slurm",
            editRoot: "/scratch/user/proj"
        ),
        FailedTaskSpec(
            jobID: "1001_1",
            jobName: "train",
            rawState: "OUT_OF_MEMORY",
            exitCode: "0:125",
            workDir: "/scratch/user/proj",
            canonicalScriptPath: "/scratch/user/proj/train.slurm",
            editRoot: "/scratch/user/proj"
        )
    ]
    let summary = DebugRoundSummary(
        round: 1,
        agent: .codex,
        verdict: "fixed",
        rootCause: "ZeroDivisionError in lr scheduler",
        summary: "Guarded warmup_steps == 0 in train.py",
        filesModified: ["train.py", "train.slurm"],
        verificationNotes: "Syntax and unit test passed",
        diffStat: " 2 files changed, 4 insertions(+), 1 deletion(-)",
        diffExcerpt: "+ if warmup_steps > 0:",
        remoteRoundDir: "/scratch/user/.slurm-monitor-debug/abc/round-1",
        completedAt: timestamp
    )
    let session = DebugSession(
        key: key,
        clusterName: "narval",
        clusterUsername: "alice",
        workDir: "/scratch/user/proj",
        editRoot: "/scratch/user/proj",
        currentRound: 1,
        maxRounds: 2,
        phase: .completed,
        attachedTasks: tasks,
        resubmittedJobIDs: ["2002", "2003"],
        fixCompletedAt: timestamp,
        scriptModified: true,
        rounds: [summary],
        updatedAt: timestamp
    )

    let email = SMTPMailer.formatNotificationEmail(
        session: session,
        summary: summary,
        outcomeLabel: "fixed"
    )

    #expect(email.subject.contains("fixed"))
    #expect(email.subject.contains("train.slurm"))
    #expect(email.body.contains("narval"))
    #expect(email.body.contains("/scratch/user/proj/train.slurm"))
    #expect(email.body.contains("1001_0"))
    #expect(email.body.contains("1:0"))
    #expect(email.body.contains("1001_1"))
    #expect(email.body.contains("0:125"))
    #expect(email.body.contains("Codex"))
    #expect(email.body.contains("1/2"))
    #expect(email.body.contains("fixed"))
    #expect(email.body.contains("ZeroDivisionError in lr scheduler"))
    #expect(email.body.contains("Guarded warmup_steps == 0 in train.py"))
    #expect(email.body.contains("train.py"))
    #expect(email.body.contains("2 files changed"))
    #expect(email.body.contains("+ if warmup_steps > 0:"))
    #expect(email.body.contains("2002"))
    #expect(email.body.contains("2003"))
    #expect(email.body.contains(timestamp.formatted(.iso8601)))
}

@Test func formatNotificationEmailHandlesNilSummaryGracefully() {
    let timestamp = Date(timeIntervalSince1970: 1_764_537_332)
    let key = SessionKey(clusterID: UUID(), canonicalScriptPath: "/scratch/user/proj/eval.slurm")
    let session = DebugSession(
        key: key,
        clusterName: "rorqual",
        clusterUsername: "bob",
        workDir: "/scratch/user/proj",
        editRoot: "/scratch/user/proj",
        currentRound: 2,
        maxRounds: 2,
        phase: .needsHumanAttention(reason: "Max rounds reached"),
        attachedTasks: [
            FailedTaskSpec(
                jobID: "555",
                jobName: "eval",
                rawState: "FAILED",
                exitCode: "2:0",
                workDir: "/scratch/user/proj",
                canonicalScriptPath: "/scratch/user/proj/eval.slurm",
                editRoot: "/scratch/user/proj"
            )
        ],
        resubmittedJobIDs: [],
        updatedAt: timestamp
    )

    let email = SMTPMailer.formatNotificationEmail(
        session: session,
        summary: nil,
        outcomeLabel: "needs-human-attention"
    )

    #expect(email.subject.contains("needs-human-attention"))
    #expect(email.subject.contains("eval.slurm"))
    #expect(email.body.contains("rorqual"))
    #expect(email.body.contains("/scratch/user/proj/eval.slurm"))
    #expect(email.body.contains("555"))
    #expect(email.body.contains("2:0"))
    #expect(email.body.contains("2/2"))
    #expect(email.body.contains("Max rounds reached"))
    #expect(email.body.contains("Resubmitted Slurm Jobs: None"))
    #expect(email.body.contains(timestamp.formatted(.iso8601)))
}
