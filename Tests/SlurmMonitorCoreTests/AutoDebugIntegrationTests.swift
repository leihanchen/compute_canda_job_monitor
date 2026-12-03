import Foundation
import Testing
@testable import SlurmMonitorCore

private final class IntegrationClock: @unchecked Sendable {
    private let lock = NSLock()
    private var _now: Date

    init(_ initial: Date) {
        self._now = initial
    }

    var now: Date {
        lock.lock()
        defer { lock.unlock() }
        return _now
    }

    func advance(by seconds: TimeInterval) {
        lock.lock()
        _now = _now.addingTimeInterval(seconds)
        lock.unlock()
    }
}

private final class IntegrationNotificationRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _items: [AutoDebugNotification] = []

    var items: [AutoDebugNotification] {
        lock.lock()
        defer { lock.unlock() }
        return _items
    }

    func record(_ notification: AutoDebugNotification) {
        lock.lock()
        _items.append(notification)
        lock.unlock()
    }
}

private final class StagedSlurmScriptResponder: @unchecked Sendable {
    private let lock = NSLock()
    private var _slurmOutput: String

    init(initialOutput: String) {
        self._slurmOutput = initialOutput
    }

    var slurmOutput: String {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _slurmOutput
        }
        set {
            lock.lock()
            _slurmOutput = newValue
            lock.unlock()
        }
    }
}

private func formatLocalSlurmTimestamp(_ date: Date) -> String {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.calendar = Calendar(identifier: .gregorian)
    formatter.timeZone = .current
    formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
    return formatter.string(from: date)
}

@MainActor
@Test func endToEndMonitorPollTriggersChoiceAutoLaunchEmailAndCompletion() async throws {
    let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("AutoDebugIntegrationTests-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let cluster = ClusterConfig(name: "rorqual", host: "rorqual.alliancecan.ca", username: "tester")
    let clusterStore = ClusterStore(fileURL: tempDir.appendingPathComponent("clusters.json"))
    try clusterStore.save([cluster])

    let snapshotCache = SnapshotCache(directory: tempDir.appendingPathComponent("cache", isDirectory: true))
    let debugStore = DebugSessionStore(fileURL: tempDir.appendingPathComponent("debug-sessions.json"))

    let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    let clock = IntegrationClock(t0)
    let notifications = IntegrationNotificationRecorder()

    let secretStore = SMTPSecretStore(fileURL: tempDir.appendingPathComponent("smtp-secret"))
    try secretStore.savePassword("app-secret-pw")

    let fakeRunner = FakeRunner()
    fakeRunner.enqueue(
        where: { executable, args, _ in executable == "/usr/bin/curl" && args.contains("--upload-file") },
        result: CommandResult(exitCode: 0, stdout: "", stderr: "", timedOut: false)
    )
    let mailer = SMTPMailer(
        runner: fakeRunner,
        secretStore: secretStore,
        curlExecutablePath: "/usr/bin/curl",
        fileExists: { $0 == "/usr/bin/curl" }
    )

    let stage1Slurm = """
    @@ACTIVE
    @@START
    @@ENDED
    700|baseline|FAILED|1:0|\(formatLocalSlurmTimestamp(t0.addingTimeInterval(-300)))|00:05:00
    @@DONE
    """
    let slurmResponder = StagedSlurmScriptResponder(initialOutput: stage1Slurm)

    let remoteRoundDir = "/home/tester/.slurm-monitor-agent/sessions/hash777/round-1"
    let fixedPayloadJSON: [String: Any] = [
        "state": "fixed",
        "round": 1,
        "agent": "codex",
        "verdict": "fixed",
        "rootCause": "Fixed division by zero in train.py",
        "summary": "Added epsilon guard in loss denominator and verified syntax.",
        "filesModified": ["train.py"],
        "verificationNotes": "python3 -m py_compile train.py passed",
        "scriptModified": false,
        "resubmittedJobIDs": ["779"],
        "agentSessionID": "thread-e2e-1",
        "emailSent": false,
        "emailError": "Connection timed out"
    ]

    let transport = FakeTransport(runHandler: { script, _ in
        if script.contains("@@ACTIVE") && script.contains("@@ENDED") {
            return slurmResponder.slurmOutput
        }
        if script.contains("@@SCONTROL") {
            let ts = formatLocalSlurmTimestamp(t0)
            return """
            @@SCONTROL
            JobId=777_0 JobName=train WorkDir=/scratch/exp Command=/project/repo/train.slurm SubmitTime=\(ts) StartTime=\(ts) SubmitLine=sbatch --array=0-3 /project/repo/train.slurm
            @@SACCT_META
            777_0|\(ts)|\(ts)|/scratch/exp
            @@SUBMITLINE
            777_0|sbatch --array=0-3 /project/repo/train.slurm
            @@END
            """
        }
        if script.contains("_slurm_inspect_target") {
            let tailB64 = Data("ZeroDivisionError: float division by zero".utf8).base64EncodedString()
            return """
            @@CTX_START 777_0
            SCRIPT=/project/repo/train.slurm
            EXISTS=1
            EDIT_ROOT=/project/repo
            LOG_PATH=/scratch/exp/slurm-777_0.out
            TAIL_B64=\(tailB64)
            @@CTX_END
            @@END
            """
        }
        if script.contains("command -v codex") {
            return "@@PREFLIGHT_OK codex\n"
        }
        if script.contains("nohup bash") {
            return "PID=8123\nDIR=\(remoteRoundDir)\n"
        }
        if script.contains("@@POLL_ITEM") {
            var lines: [String] = []
            let sessionUUIDs = script
                .split(whereSeparator: \.isNewline)
                .compactMap { line -> String? in
                    guard let range = line.range(of: "@@POLL_ITEM ") else { return nil }
                    let rest = line[range.upperBound...]
                    let token = String(rest.prefix(36))
                    return UUID(uuidString: token)?.uuidString
                }
            let data = try JSONSerialization.data(withJSONObject: fixedPayloadJSON, options: [.sortedKeys])
            let b64 = data.base64EncodedString()
            for idString in sessionUUIDs {
                lines.append("@@POLL_ITEM \(idString)")
                lines.append("STATUS_B64=\(b64)")
                lines.append("@@POLL_ITEM_END")
            }
            lines.append("@@POLL_END")
            return lines.joined(separator: "\n")
        }
        return ""
    })

    let model = MonitorModel(
        store: clusterStore,
        cache: snapshotCache,
        transports: { _ in [transport] },
        now: { clock.now }
    )
    let coordinator = AutoDebugCoordinator(
        store: debugStore,
        mailer: mailer,
        transports: { _ in [transport] },
        notifier: { notifications.record($0) },
        now: { clock.now }
    )
    let settings = AppSettings(
        autoDebugEnabled: true,
        defaultCodingAgent: .codex,
        autoStartDelaySeconds: 180,
        maxAutoDebugRounds: 2,
        notificationEmail: "researcher@example.com",
        smtpHost: "smtp.gmail.com",
        smtpPort: 587,
        smtpSecurity: .startTLS,
        smtpUsername: "sender@gmail.com"
    )

    // 1. Refresh 1 returns initial failed job "700" -> baseline seeded.
    await model.refreshAll(.background)
    await coordinator.reconcile(clusters: model.clusters, settings: settings)
    #expect(coordinator.sessions.isEmpty)
    #expect(notifications.items.isEmpty)

    // 2. Refresh 2 adds FAILED "777_0" + NODE_FAIL "778".
    // With autoDebugEnabled == true, "777_0" immediately launches Codex (no countdown) and emits a triggered notification,
    // while "778" (NODE_FAIL) emits an "automatic debugging not triggered" notification.
    clock.advance(by: 60)
    slurmResponder.slurmOutput = """
    @@ACTIVE
    @@START
    @@ENDED
    700|baseline|FAILED|1:0|\(formatLocalSlurmTimestamp(t0.addingTimeInterval(-300)))|00:05:00
    777_0|train|FAILED|1:0|\(formatLocalSlurmTimestamp(clock.now))|00:02:00
    778|node_fail|NODE_FAIL|1:0|\(formatLocalSlurmTimestamp(clock.now))|00:01:00
    @@DONE
    """
    await model.refreshAll(.background)
    await coordinator.reconcile(clusters: model.clusters, settings: settings)

    #expect(coordinator.sessions.count == 1)
    #expect(coordinator.sessions[0].attachedTasks.map(\.jobID) == ["777_0"])
    #expect(notifications.items.count == 2)
    #expect(notifications.items.contains(where: { $0.sessionID == nil && !$0.promptsToDebug && $0.body.contains("778") && $0.body.contains("automatic debugging not triggered") }))
    #expect(notifications.items.contains(where: { $0.sessionID == coordinator.sessions[0].id && !$0.promptsToDebug && $0.body.contains("automatic debugging triggered with Codex") }))
    #expect(transport.scripts.contains(where: { $0.contains("command -v codex") }))
    #expect(transport.scripts.contains(where: { $0.contains("nohup bash") }))
    #expect(transport.scripts.contains(where: { $0.contains("mail.json") }))
    #expect(coordinator.hasPendingCountdowns == false)
    #expect(coordinator.hasActiveRemoteRuns == true)
    #expect(coordinator.attentionCount == 1)
    #expect(!transport.scripts.contains(where: { $0.contains("778") }))
    if case .debugging(let agent, let round, let dir, let pid, _) = coordinator.sessions[0].phase {
        #expect(agent == .codex)
        #expect(round == 1)
        #expect(dir == remoteRoundDir)
        #expect(pid == 8123)
    } else {
        Issue.record("Expected .debugging(.codex, round: 1), got \(coordinator.sessions[0].phase)")
    }

    // 4. Poll active runs with status.json state="fixed" + emailSent=false -> falls back to local curl SMTP.
    clock.advance(by: 10)
    await coordinator.pollActiveRuns(clusters: model.clusters, settings: settings)

    #expect(fakeRunner.calls.count == 1)
    #expect(fakeRunner.calls[0].executable == "/usr/bin/curl")
    #expect(fakeRunner.calls[0].args.contains("--upload-file"))
    let mailStdin = try #require(fakeRunner.calls[0].stdin)
    #expect(mailStdin.contains("To: researcher@example.com"))
    #expect(mailStdin.contains("779"))
    #expect(coordinator.sessions[0].resubmittedJobIDs == ["779"])
    #expect(coordinator.sessions[0].phase == .watchingResubmitted)
    #expect(coordinator.hasActiveRemoteRuns == false)
    #expect(coordinator.bannerSessions.isEmpty)
    #expect(notifications.items.contains(where: {
        $0.sessionID == coordinator.sessions[0].id
            && $0.title.hasPrefix("Fixed & resubmitted on ")
            && $0.body.contains("779")
    }))
    if case .sent = coordinator.sessions[0].emailState {
        // Expected sent email state
    } else {
        Issue.record("Expected .sent email state, got \(coordinator.sessions[0].emailState)")
    }

    // 5. Refresh 3 reports "779" COMPLETED -> session completes and persists.
    clock.advance(by: 60)
    slurmResponder.slurmOutput = """
    @@ACTIVE
    @@START
    @@ENDED
    700|baseline|FAILED|1:0|\(formatLocalSlurmTimestamp(t0.addingTimeInterval(-300)))|00:05:00
    777_0|train|FAILED|1:0|\(formatLocalSlurmTimestamp(t0.addingTimeInterval(60)))|00:02:00
    778|node_fail|NODE_FAIL|1:0|\(formatLocalSlurmTimestamp(t0.addingTimeInterval(60)))|00:01:00
    779|train|COMPLETED|0:0|\(formatLocalSlurmTimestamp(clock.now))|00:10:00
    @@DONE
    """
    await model.refreshAll(.background)
    await coordinator.reconcile(clusters: model.clusters, settings: settings)

    #expect(coordinator.sessions[0].phase == .completed)
    #expect(coordinator.activeSessions.isEmpty)
    #expect(coordinator.historySessions.count == 1)
    #expect(notifications.items.contains(where: {
        $0.sessionID == coordinator.sessions[0].id
            && $0.title.hasPrefix("Auto-debug completed on ")
            && $0.body.contains("779")
    }))

    let reloaded = AutoDebugCoordinator(
        store: debugStore,
        mailer: mailer,
        transports: { _ in [transport] }
    )
    #expect(reloaded.sessions.count == 1)
    #expect(reloaded.sessions[0].phase == .completed)
    #expect(reloaded.sessions[0].resubmittedJobIDs == ["779"])
}

@MainActor
@Test func manualDebugFromRecentFailuresGrokBuildAndRevertFlow() async throws {
    let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("AutoDebugManualIntegration-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let cluster = ClusterConfig(name: "trillium", host: "trillium.alliancecan.ca", username: "tester")
    let clusterStore = ClusterStore(fileURL: tempDir.appendingPathComponent("clusters.json"))
    try clusterStore.save([cluster])

    let snapshotCache = SnapshotCache(directory: tempDir.appendingPathComponent("cache", isDirectory: true))
    let debugStore = DebugSessionStore(fileURL: tempDir.appendingPathComponent("debug-sessions.json"))

    let t0 = Date(timeIntervalSince1970: 1_800_050_000)
    let clock = IntegrationClock(t0)
    let notifications = IntegrationNotificationRecorder()

    let secretStore = SMTPSecretStore(fileURL: tempDir.appendingPathComponent("smtp-secret"))
    try secretStore.savePassword("app-secret-pw")

    let fakeRunner = FakeRunner()
    let mailer = SMTPMailer(
        runner: fakeRunner,
        secretStore: secretStore,
        curlExecutablePath: "/usr/bin/curl",
        fileExists: { $0 == "/usr/bin/curl" }
    )

    let remoteRoundDir = "/home/tester/.slurm-monitor-agent/sessions/hash901/round-1"
    let fixedPayloadJSON: [String: Any] = [
        "state": "fixed",
        "round": 1,
        "agent": "grokBuild",
        "verdict": "fixed",
        "rootCause": "Increased --time wallclock limit in job script",
        "summary": "Adjusted SBATCH time from 00:30:00 to 02:00:00.",
        "filesModified": ["eval.slurm"],
        "verificationNotes": "bash -n eval.slurm passed",
        "diffStat": " eval.slurm | 2 +-",
        "diffExcerpt": "-#SBATCH --time=00:30:00\n+#SBATCH --time=02:00:00",
        "scriptModified": true,
        "resubmittedJobIDs": ["902"],
        "agentSessionID": "smon-grok-1",
        "emailSent": true,
        "emailSentAt": "2026-12-01T12:00:00Z"
    ]

    let transport = FakeTransport(runHandler: { script, _ in
        if script.contains("@@ACTIVE") && script.contains("@@ENDED") {
            return """
            @@ACTIVE
            @@START
            @@ENDED
            901|eval_timeout|TIMEOUT|0:15|\(formatLocalSlurmTimestamp(t0))|00:30:00
            @@DONE
            """
        }
        if script.contains("@@SCONTROL") {
            let ts = formatLocalSlurmTimestamp(t0.addingTimeInterval(-1800))
            return """
            @@SCONTROL
            JobId=901 JobName=eval_timeout WorkDir=/scratch/eval Command=/project/eval/eval.slurm SubmitTime=\(ts) StartTime=\(ts) SubmitLine=sbatch /project/eval/eval.slurm
            @@SACCT_META
            901|\(ts)|\(ts)|/scratch/eval
            @@SUBMITLINE
            901|sbatch /project/eval/eval.slurm
            @@END
            """
        }
        if script.contains("_slurm_inspect_target") {
            let tailB64 = Data("DUE TO TIME LIMIT".utf8).base64EncodedString()
            return """
            @@CTX_START 901
            SCRIPT=/project/eval/eval.slurm
            EXISTS=1
            EDIT_ROOT=/project/eval
            LOG_PATH=/scratch/eval/slurm-901.out
            TAIL_B64=\(tailB64)
            @@CTX_END
            @@END
            """
        }
        if script.contains("command -v grok") {
            return "@@PREFLIGHT_OK grok\n"
        }
        if script.contains("nohup bash") {
            return "PID=9555\nDIR=\(remoteRoundDir)\n"
        }
        if script.contains("@@POLL_ITEM") {
            let sessionUUIDs = script
                .split(whereSeparator: \.isNewline)
                .compactMap { line -> String? in
                    guard let range = line.range(of: "@@POLL_ITEM ") else { return nil }
                    let token = String(line[range.upperBound...].prefix(36))
                    return UUID(uuidString: token)?.uuidString
                }
            let data = try JSONSerialization.data(withJSONObject: fixedPayloadJSON, options: [.sortedKeys])
            let b64 = data.base64EncodedString()
            var lines: [String] = []
            for idString in sessionUUIDs {
                lines.append("@@POLL_ITEM \(idString)")
                lines.append("STATUS_B64=\(b64)")
                lines.append("@@POLL_ITEM_END")
            }
            lines.append("@@POLL_END")
            return lines.joined(separator: "\n")
        }
        if script.contains("@@EMAIL_OK") {
            return "@@EMAIL_OK\n"
        }
        if script.contains("@@REVERT_OK") {
            return "@@REVERT_OK\n"
        }
        return ""
    })

    let model = MonitorModel(
        store: clusterStore,
        cache: snapshotCache,
        transports: { _ in [transport] },
        now: { clock.now }
    )
    let coordinator = AutoDebugCoordinator(
        store: debugStore,
        mailer: mailer,
        transports: { _ in [transport] },
        notifier: { notifications.record($0) },
        now: { clock.now }
    )
    let settings = AppSettings(
        autoDebugEnabled: false,
        defaultCodingAgent: .codex,
        notificationEmail: "you@example.com",
        smtpHost: "smtp.gmail.com",
        smtpPort: 587,
        smtpSecurity: .startTLS,
        smtpUsername: "sender@gmail.com"
    )

    await model.refreshAll(.background)
    await coordinator.reconcile(clusters: model.clusters, settings: settings)

    // TIMEOUT is excluded from auto-trigger, but appears in Dashboard.recentFailures for manual Debug...
    #expect(coordinator.sessions.isEmpty)
    #expect(notifications.items.isEmpty)
    let recentFailures = model.dashboard.recentFailures
    #expect(recentFailures.count == 1)
    #expect(recentFailures[0].job.id == "901")
    #expect(recentFailures[0].job.isManualDebugEligible == true)

    await coordinator.startManualDebug(
        cluster: recentFailures[0].cluster,
        job: recentFailures[0].job,
        clusters: model.clusters,
        settings: settings
    )
    #expect(coordinator.sessions.count == 1)
    #expect(coordinator.hasPendingCountdowns == false)
    #expect(coordinator.bannerSessions.count == 1)
    #expect(coordinator.sessions[0].phase == .awaitingUserChoice(deadline: nil, isManual: true))

    let sessionID = coordinator.sessions[0].id
    await coordinator.chooseAgent(sessionID, agent: .grokBuild, clusters: model.clusters, settings: settings)
    #expect(coordinator.hasActiveRemoteRuns == true)

    clock.advance(by: 10)
    await coordinator.pollActiveRuns(clusters: model.clusters, settings: settings)
    #expect(coordinator.sessions[0].phase == .watchingResubmitted)
    #expect(coordinator.sessions[0].resubmittedJobIDs == ["902"])
    #expect(coordinator.sessions[0].rounds.first?.diffStat == " eval.slurm | 2 +-")
    #expect(coordinator.sessions[0].rounds.first?.diffExcerpt?.contains("--time=02:00:00") == true)
    // Remote emailSent == true must avoid any duplicate local curl send.
    #expect(fakeRunner.calls.isEmpty)
    if case .sent = coordinator.sessions[0].emailState {
    } else {
        Issue.record("Expected .sent when remote emailSent is true")
    }

    // Remote test email helper from SettingsView path on live cluster.
    await coordinator.sendTestEmail(clusters: model.clusters, settings: settings)
    #expect(coordinator.testEmailStatus == "Test email sent from trillium to you@example.com.")
    #expect(fakeRunner.calls.isEmpty)

    // Revert fix transitions to .skipped and preserves history until dismissed.
    await coordinator.revertFix(sessionID, clusters: model.clusters)
    #expect(transport.scripts.contains(where: { $0.contains("@@REVERT_OK") }))
    #expect(coordinator.sessions[0].phase == .skipped(reason: "Fix reverted by user"))
    #expect(coordinator.historySessions.count == 1)
}
