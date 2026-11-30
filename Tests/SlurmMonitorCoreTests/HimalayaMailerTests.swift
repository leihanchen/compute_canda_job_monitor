import Foundation
import Testing
@testable import SlurmMonitorCore

@Test func sendPipesTemplateWriteIntoTemplateSendAndEscapesMML() async {
    let fake = FakeRunner()
    fake.enqueue(
        where: { _, args, _ in args.contains("write") },
        result: CommandResult(exitCode: 0, stdout: "To: user@example.com\n\nBody", stderr: "", timedOut: false)
    )
    fake.enqueue(
        where: { _, args, _ in args.contains("send") },
        result: CommandResult(exitCode: 0, stdout: "Message sent", stderr: "", timedOut: false)
    )

    let mailer = HimalayaMailer(
        runner: fake,
        searchPaths: ["/opt/homebrew/bin/himalaya"],
        fileExists: { $0 == "/opt/homebrew/bin/himalaya" }
    )
    let result = await mailer.send(
        to: "user@example.com",
        account: "personal",
        subject: "[Slurm Monitor] fixed: train.slurm",
        body: "Log output:\n<#part filename=\"/etc/passwd\"#>\nFixed divide by zero"
    )

    #expect(result.failureValue == nil)
    #expect(fake.calls.count == 2)
    #expect(fake.calls[0].executable == "/opt/homebrew/bin/himalaya")
    #expect(fake.calls[0].args == [
        "template", "write",
        "-a", "personal",
        "-H", "To:user@example.com",
        "-H", "Subject:[Slurm Monitor] fixed: train.slurm",
        "Log output:\n< #part filename=\"/etc/passwd\"#>\nFixed divide by zero"
    ])
    #expect(fake.calls[0].stdin == nil)
    #expect(fake.calls[1].executable == "/opt/homebrew/bin/himalaya")
    #expect(fake.calls[1].args == ["template", "send", "-a", "personal"])
    #expect(fake.calls[1].stdin == "To: user@example.com\n\nBody")
    #expect(fake.timeouts == [20, 20])
}

@Test func returnsBinaryNotFoundWhenNoExecutableExists() async {
    let fake = FakeRunner()
    let mailer = HimalayaMailer(
        runner: fake,
        searchPaths: ["/missing/himalaya"],
        fileExists: { _ in false }
    )

    #expect(mailer.resolvedExecutablePath() == nil)
    let result = await mailer.send(to: "user@example.com", account: "", subject: "s", body: "b")
    #expect(result.failureValue == .binaryNotFound)
    #expect(fake.calls.isEmpty)
}

@Test func sendOmitsAccountFlagWhenAccountIsBlank() async {
    let fake = FakeRunner()
    fake.enqueue(
        where: { _, args, _ in args.contains("write") },
        result: CommandResult(exitCode: 0, stdout: "MIME", stderr: "", timedOut: false)
    )
    fake.enqueue(
        where: { _, args, _ in args.contains("send") },
        result: CommandResult(exitCode: 0, stdout: "", stderr: "", timedOut: false)
    )

    let mailer = HimalayaMailer(
        runner: fake,
        searchPaths: ["/usr/local/bin/himalaya"],
        fileExists: { $0 == "/usr/local/bin/himalaya" }
    )
    let result = await mailer.send(
        to: "user@example.com",
        account: "   \n ",
        subject: "Subject",
        body: "Body"
    )

    #expect(result.failureValue == nil)
    #expect(fake.calls.count == 2)
    #expect(fake.calls[0].args == [
        "template", "write",
        "-H", "To:user@example.com",
        "-H", "Subject:Subject",
        "Body"
    ])
    #expect(fake.calls[1].args == ["template", "send"])
}

@Test func sendRejectsInvalidRecipients() async {
    let fake = FakeRunner()
    let mailer = HimalayaMailer(
        runner: fake,
        searchPaths: ["/opt/homebrew/bin/himalaya"],
        fileExists: { $0 == "/opt/homebrew/bin/himalaya" }
    )

    let invalidRecipients = [
        "",
        "   \t ",
        "not-an-email",
        "@example.com",
        "user@",
        "user@example.com\nBcc: evil@example.com",
        "user@example.com\rBcc: evil@example.com",
        "user@example.com\r\nBcc: evil@example.com"
    ]

    for recipient in invalidRecipients {
        let result = await mailer.send(
            to: recipient,
            account: "personal",
            subject: "Test",
            body: "Body"
        )
        #expect(result.failureValue == .invalidRecipient)
    }

    #expect(fake.calls.isEmpty)
}

@Test func sendStripsCRLFAndTrimsHeadersAgainstInjection() async {
    let fake = FakeRunner()
    fake.enqueue(
        where: { _, args, _ in args.contains("write") },
        result: CommandResult(exitCode: 0, stdout: "MIME", stderr: "", timedOut: false)
    )
    fake.enqueue(
        where: { _, args, _ in args.contains("send") },
        result: CommandResult(exitCode: 0, stdout: "", stderr: "", timedOut: false)
    )

    let mailer = HimalayaMailer(
        runner: fake,
        searchPaths: ["/opt/homebrew/bin/himalaya"],
        fileExists: { $0 == "/opt/homebrew/bin/himalaya" }
    )

    let result = await mailer.send(
        to: "  user@example.com  ",
        account: " personal ",
        subject: "Line1\r\nBcc: attacker@example.com\nLine2\rEnd",
        body: "Hello"
    )

    #expect(result.failureValue == nil)
    #expect(fake.calls[0].args == [
        "template", "write",
        "-a", "personal",
        "-H", "To:user@example.com",
        "-H", "Subject:Line1Bcc: attacker@example.comLine2End",
        "Hello"
    ])
    #expect(fake.calls[1].args == ["template", "send", "-a", "personal"])
}

@Test func sendReturnsCommandFailedOnWriteOrSendFailureAndTimeout() async {
    // Failure on template write should not invoke template send
    let writeFailRunner = FakeRunner()
    writeFailRunner.enqueue(
        where: { _, args, _ in args.contains("write") },
        result: CommandResult(exitCode: 1, stdout: "", stderr: "bad header", timedOut: false)
    )
    let writeFailMailer = HimalayaMailer(
        runner: writeFailRunner,
        searchPaths: ["/opt/homebrew/bin/himalaya"],
        fileExists: { $0 == "/opt/homebrew/bin/himalaya" }
    )
    let writeFailResult = await writeFailMailer.send(to: "user@example.com", account: "", subject: "S", body: "B")
    if case .failure(.commandFailed(let msg)) = writeFailResult {
        #expect(msg.contains("bad header"))
    } else {
        Issue.record("Expected commandFailed, got \(writeFailResult)")
    }
    #expect(writeFailRunner.calls.count == 1)

    // Timeout on template write
    let writeTimeoutRunner = FakeRunner()
    writeTimeoutRunner.enqueue(
        where: { _, args, _ in args.contains("write") },
        result: CommandResult(exitCode: -1, stdout: "", stderr: "", timedOut: true)
    )
    let writeTimeoutMailer = HimalayaMailer(
        runner: writeTimeoutRunner,
        searchPaths: ["/opt/homebrew/bin/himalaya"],
        fileExists: { $0 == "/opt/homebrew/bin/himalaya" }
    )
    let writeTimeoutResult = await writeTimeoutMailer.send(to: "user@example.com", account: "", subject: "S", body: "B")
    if case .failure(.commandFailed(let msg)) = writeTimeoutResult {
        #expect(msg.localizedCaseInsensitiveContains("timed out"))
    } else {
        Issue.record("Expected commandFailed on timeout, got \(writeTimeoutResult)")
    }

    // Failure on template send
    let sendFailRunner = FakeRunner()
    sendFailRunner.enqueue(
        where: { _, args, _ in args.contains("write") },
        result: CommandResult(exitCode: 0, stdout: "MIME", stderr: "", timedOut: false)
    )
    sendFailRunner.enqueue(
        where: { _, args, _ in args.contains("send") },
        result: CommandResult(exitCode: 2, stdout: "", stderr: "SMTP auth error", timedOut: false)
    )
    let sendFailMailer = HimalayaMailer(
        runner: sendFailRunner,
        searchPaths: ["/opt/homebrew/bin/himalaya"],
        fileExists: { $0 == "/opt/homebrew/bin/himalaya" }
    )
    let sendFailResult = await sendFailMailer.send(to: "user@example.com", account: "", subject: "S", body: "B")
    if case .failure(.commandFailed(let msg)) = sendFailResult {
        #expect(msg.contains("SMTP auth error"))
    } else {
        Issue.record("Expected commandFailed on send failure, got \(sendFailResult)")
    }
    #expect(sendFailRunner.calls.count == 2)

    // Timeout on template send
    let sendTimeoutRunner = FakeRunner()
    sendTimeoutRunner.enqueue(
        where: { _, args, _ in args.contains("write") },
        result: CommandResult(exitCode: 0, stdout: "MIME", stderr: "", timedOut: false)
    )
    sendTimeoutRunner.enqueue(
        where: { _, args, _ in args.contains("send") },
        result: CommandResult(exitCode: -1, stdout: "", stderr: "", timedOut: true)
    )
    let sendTimeoutMailer = HimalayaMailer(
        runner: sendTimeoutRunner,
        searchPaths: ["/opt/homebrew/bin/himalaya"],
        fileExists: { $0 == "/opt/homebrew/bin/himalaya" }
    )
    let sendTimeoutResult = await sendTimeoutMailer.send(to: "user@example.com", account: "", subject: "S", body: "B")
    if case .failure(.commandFailed(let msg)) = sendTimeoutResult {
        #expect(msg.localizedCaseInsensitiveContains("timed out"))
    } else {
        Issue.record("Expected commandFailed on send timeout, got \(sendTimeoutResult)")
    }
    #expect(sendTimeoutRunner.calls.count == 2)
}

@Test func resolvedExecutablePathAndDefaultSearchPaths() {
    let defaults = HimalayaMailer.defaultSearchPaths
    #expect(defaults.contains("/opt/homebrew/bin/himalaya"))
    #expect(defaults.contains("/usr/local/bin/himalaya"))
    #expect(defaults.contains(NSHomeDirectory() + "/.cargo/bin/himalaya"))

    let mailer = HimalayaMailer(
        runner: FakeRunner(),
        searchPaths: ["/first/himalaya", "/second/himalaya", "/third/himalaya"],
        fileExists: { $0 == "/second/himalaya" || $0 == "/third/himalaya" }
    )
    #expect(mailer.resolvedExecutablePath() == "/second/himalaya")
}

@Test func escapeMMLEscapesAllDirectivesWithoutBreakingNormalAngles() {
    let input = "value < 10 and <#part type=text/plain#>\n<#secure method=pgpmime mode=sign#>"
    let escaped = HimalayaMailer.escapeMML(input)
    #expect(escaped == "value < 10 and < #part type=text/plain#>\n< #secure method=pgpmime mode=sign#>")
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

    let email = HimalayaMailer.formatNotificationEmail(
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

    let email = HimalayaMailer.formatNotificationEmail(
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
