import Foundation
import Testing
@testable import SlurmMonitorCore

private final class LockedValue<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: T

    init(_ value: T) {
        self._value = value
    }

    var value: T {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _value
        }
        set {
            lock.lock()
            _value = newValue
            lock.unlock()
        }
    }
}

private final class MutableClock: @unchecked Sendable {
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

    func set(_ date: Date) {
        lock.lock()
        _now = date
        lock.unlock()
    }

    func advance(by seconds: TimeInterval) {
        lock.lock()
        _now = _now.addingTimeInterval(seconds)
        lock.unlock()
    }
}

private final class FakeSummaryMailer: SummaryMailer, @unchecked Sendable {
    struct SentCall: Equatable, Sendable {
        let recipient: String
        let subject: String
        let body: String
    }

    private let lock = NSLock()
    private var _stubRemoteDeliveryConfig: RemoteSMTPDeliveryConfig?
    private var _nextResult: Result<Void, MailerError>
    private var _sentCalls: [SentCall] = []
    private var _sendGate: AsyncStream<Void>?
    private var sendContinuation: AsyncStream<Void>.Continuation?
    private var sendEnteredContinuation: AsyncStream<Void>.Continuation?

    init(
        stubRemoteDeliveryConfig: RemoteSMTPDeliveryConfig? = nil,
        nextResult: Result<Void, MailerError> = .success(())
    ) {
        self._stubRemoteDeliveryConfig = stubRemoteDeliveryConfig
        self._nextResult = nextResult
    }

    var stubRemoteDeliveryConfig: RemoteSMTPDeliveryConfig? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _stubRemoteDeliveryConfig
        }
        set {
            lock.lock()
            _stubRemoteDeliveryConfig = newValue
            lock.unlock()
        }
    }

    var sentCalls: [SentCall] {
        lock.lock()
        defer { lock.unlock() }
        return _sentCalls
    }

    var nextResult: Result<Void, MailerError> {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _nextResult
        }
        set {
            lock.lock()
            _nextResult = newValue
            lock.unlock()
        }
    }

    func armSendGate() -> AsyncStream<Void> {
        let (enteredStream, enteredCont) = AsyncStream<Void>.makeStream()
        let (gateStream, gateCont) = AsyncStream<Void>.makeStream()
        lock.lock()
        _sendGate = gateStream
        sendContinuation = gateCont
        sendEnteredContinuation = enteredCont
        lock.unlock()
        return enteredStream
    }

    func releaseSendGate() {
        lock.lock()
        let cont = sendContinuation
        _sendGate = nil
        sendContinuation = nil
        sendEnteredContinuation = nil
        lock.unlock()
        cont?.yield()
        cont?.finish()
    }

    func remoteDeliveryConfig(for settings: AppSettings) -> RemoteSMTPDeliveryConfig? {
        guard settings.emailNotificationsEnabled else { return nil }
        lock.lock()
        defer { lock.unlock() }
        return _stubRemoteDeliveryConfig
    }

    func send(
        to recipient: String,
        settings: AppSettings,
        subject: String,
        body: String
    ) async -> Result<Void, MailerError> {
        _ = settings
        let (gate, enteredCont): (AsyncStream<Void>?, AsyncStream<Void>.Continuation?) = {
            lock.lock()
            defer { lock.unlock() }
            let g = _sendGate
            let e = sendEnteredContinuation
            sendEnteredContinuation = nil
            return (g, e)
        }()
        enteredCont?.yield()
        enteredCont?.finish()
        if let gate {
            for await _ in gate { break }
        }
        return recordAndPopResult(recipient: recipient, subject: subject, body: body)
    }

    private func recordAndPopResult(
        recipient: String,
        subject: String,
        body: String
    ) -> Result<Void, MailerError> {
        lock.lock()
        defer { lock.unlock() }
        _sentCalls.append(SentCall(recipient: recipient, subject: subject, body: body))
        return _nextResult
    }
}

private final class NotificationRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var _items: [AutoDebugNotification] = []

    var items: [AutoDebugNotification] {
        lock.lock()
        defer { lock.unlock() }
        return _items
    }

    func record(_ item: AutoDebugNotification) {
        lock.lock()
        _items.append(item)
        lock.unlock()
    }
}

private struct MockJobInspectionRecord: Sendable {
    let jobID: String
    let jobName: String
    let workDir: String
    let canonicalScriptPath: String
    let editRoot: String
    let submitLine: String
    let submitTime: Date?
    let startTime: Date?
    let logPath: String
    let logTail: String

    init(
        jobID: String,
        jobName: String = "train",
        workDir: String = "/scratch/exp",
        canonicalScriptPath: String = "/project/repo/train.slurm",
        editRoot: String = "/project/repo",
        submitLine: String? = nil,
        submitTime: Date? = nil,
        startTime: Date? = nil,
        logPath: String? = nil,
        logTail: String = "ZeroDivisionError: division by zero"
    ) {
        self.jobID = jobID
        self.jobName = jobName
        self.workDir = workDir
        self.canonicalScriptPath = canonicalScriptPath
        self.editRoot = editRoot
        self.submitLine = submitLine ?? "sbatch \(canonicalScriptPath)"
        self.submitTime = submitTime
        self.startTime = startTime
        self.logPath = logPath ?? "\(workDir)/slurm-\(jobID).out"
        self.logTail = logTail
    }
}

private func formatSlurmTimestamp(_ date: Date?) -> String {
    guard let date else { return "Unknown" }
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.calendar = Calendar(identifier: .gregorian)
    formatter.timeZone = .current
    formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
    return formatter.string(from: date)
}

private func buildMetadataResponse(for records: [MockJobInspectionRecord]) -> String {
    var lines: [String] = ["@@SCONTROL"]
    for record in records {
        lines.append(
            "JobId=\(record.jobID) JobName=\(record.jobName) WorkDir=\(record.workDir) Command=\(record.canonicalScriptPath) SubmitTime=\(formatSlurmTimestamp(record.submitTime)) StartTime=\(formatSlurmTimestamp(record.startTime)) SubmitLine=\(record.submitLine)"
        )
    }
    lines.append("@@SACCT_META")
    for record in records {
        lines.append(
            "\(record.jobID)|\(formatSlurmTimestamp(record.submitTime))|\(formatSlurmTimestamp(record.startTime))|\(record.workDir)"
        )
    }
    lines.append("@@SUBMITLINE")
    for record in records {
        lines.append("\(record.jobID)|\(record.submitLine)")
    }
    lines.append("@@END")
    return lines.joined(separator: "\n")
}

private func buildContextResponse(for records: [MockJobInspectionRecord]) -> String {
    var lines: [String] = []
    for record in records {
        let tailB64 = Data(record.logTail.utf8).base64EncodedString()
        lines.append(contentsOf: [
            "@@CTX_START \(record.jobID)",
            "SCRIPT=\(record.canonicalScriptPath)",
            "EXISTS=1",
            "EDIT_ROOT=\(record.editRoot)",
            "LOG_PATH=\(record.logPath)",
            "TAIL_B64=\(tailB64)",
            "@@CTX_END"
        ])
    }
    lines.append("@@END")
    return lines.joined(separator: "\n")
}

private func encodePollResponse(_ items: [(sessionID: UUID, jsonPayload: [String: Any])]) throws -> String {
    var lines: [String] = []
    for item in items {
        let data = try JSONSerialization.data(withJSONObject: item.jsonPayload, options: [.sortedKeys])
        let b64 = data.base64EncodedString()
        lines.append(contentsOf: [
            "@@POLL_ITEM \(item.sessionID.uuidString)",
            "STATUS_B64=\(b64)",
            "@@POLL_ITEM_END"
        ])
    }
    lines.append("@@POLL_END")
    return lines.joined(separator: "\n")
}

private func makeTempStore(fileManager: FileManager = .default) -> (dir: URL, store: DebugSessionStore) {
    let dir = fileManager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let store = DebugSessionStore(fileURL: dir.appendingPathComponent("debug-sessions.json"))
    return (dir, store)
}

private func makeCluster(name: String = "rorqual") -> ClusterConfig {
    ClusterConfig(name: name, host: "\(name).alliancecan.ca", username: "tester")
}

@MainActor
@Test func baselineSeedingIgnoresHistoricalFailuresAndNodeFail() async {
    let (dir, store) = makeTempStore()
    defer { try? FileManager.default.removeItem(at: dir) }

    let cluster = makeCluster()
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    let clock = MutableClock(t0)
    let notifications = NotificationRecorder()
    let mailer = FakeSummaryMailer()

    let records: [String: MockJobInspectionRecord] = [
        "102": MockJobInspectionRecord(jobID: "102", canonicalScriptPath: "/project/repo/manual.slurm", submitTime: t0.addingTimeInterval(5)),
        "103": MockJobInspectionRecord(jobID: "103", canonicalScriptPath: "/project/repo/auto.slurm", submitTime: t0.addingTimeInterval(15))
    ]
    let transport = FakeTransport(runHandler: { script, _ in
        if script.contains("@@SCONTROL") {
            return buildMetadataResponse(for: inspectMatches(records: records, script: script))
        }
        if script.contains("_slurm_inspect_target") {
            return buildContextResponse(for: inspectMatches(records: records, script: script))
        }
        if script.contains("command -v codex") {
            return "@@PREFLIGHT_OK codex\n"
        }
        if script.contains("nohup bash") {
            return "PID=8801\nDIR=/home/tester/.slurm-monitor-agent/sessions/hash103/round-1\n"
        }
        return ""
    })

    let coordinator = AutoDebugCoordinator(
        store: store,
        mailer: mailer,
        transports: { _ in [transport] },
        notifier: { notifications.record($0) },
        now: { clock.now }
    )

    // 1. First snapshot seeds existing FAILED + NODE_FAIL jobs without launching or alerting.
    let snap1 = ClusterSnapshot(
        clusterID: cluster.id,
        fetchedAt: t0,
        ended: [
            EndedJob(id: "100", name: "hist", state: .failed, exitCode: "1:0", endTime: t0, rawState: "FAILED"),
            EndedJob(id: "101", name: "hw", state: .failed, exitCode: "1:0", endTime: t0, rawState: "NODE_FAIL")
        ]
    )
    await coordinator.reconcile(
        clusters: [ClusterView(config: cluster, status: .live, snapshot: snap1)],
        settings: AppSettings(autoDebugEnabled: false)
    )
    #expect(coordinator.sessions.isEmpty)
    #expect(notifications.items.isEmpty)
    #expect(transport.runCount == 0)

    // 2. Subsequent snapshot with autoDebugEnabled == false detects new FAILED "102" + NODE_FAIL "104":
    // opens interactive prompt session (no countdown, no auto-launch) and notifies both cleanly.
    clock.advance(by: 5)
    let snap2 = ClusterSnapshot(
        clusterID: cluster.id,
        fetchedAt: clock.now,
        ended: snap1.ended + [
            EndedJob(id: "102", name: "bug_off", state: .failed, exitCode: "2:0", endTime: clock.now, rawState: "FAILED"),
            EndedJob(id: "104", name: "hw2", state: .failed, exitCode: "1:0", endTime: clock.now, rawState: "NODE_FAIL")
        ]
    )
    await coordinator.reconcile(
        clusters: [ClusterView(config: cluster, status: .live, snapshot: snap2)],
        settings: AppSettings(autoDebugEnabled: false)
    )
    #expect(coordinator.sessions.count == 1)
    #expect(coordinator.sessions[0].attachedTasks.map(\.jobID) == ["102"])
    #expect(coordinator.sessions[0].phase == .awaitingUserChoice(deadline: nil, isManual: false))
    #expect(coordinator.hasPendingCountdowns == false)
    #expect(!transport.scripts.contains(where: { $0.contains("104") || $0.contains("nohup bash") }))
    #expect(notifications.items.count == 2)
    #expect(notifications.items.contains(where: { $0.sessionID == nil && !$0.promptsToDebug && $0.body.contains("104") && $0.body.contains("automatic debugging not triggered") }))
    #expect(notifications.items.contains(where: { $0.sessionID == coordinator.sessions[0].id && $0.promptsToDebug && $0.body.contains("automatic debugging not triggered") }))

    // 3. With autoDebugEnabled == true, new FAILED "103" immediately launches Codex (no countdown) while BOOT_FAIL "105" notifies without inspection.
    clock.advance(by: 10)
    let snap3 = ClusterSnapshot(
        clusterID: cluster.id,
        fetchedAt: clock.now,
        ended: snap2.ended + [
            EndedJob(id: "103", name: "bug", state: .failed, exitCode: "1:0", endTime: clock.now, rawState: "FAILED"),
            EndedJob(id: "105", name: "boot", state: .failed, exitCode: "1:0", endTime: clock.now, rawState: "BOOT_FAIL")
        ]
    )
    await coordinator.reconcile(
        clusters: [ClusterView(config: cluster, status: .live, snapshot: snap3)],
        settings: AppSettings(autoDebugEnabled: true, defaultCodingAgent: .codex)
    )

    #expect(coordinator.sessions.count == 2)
    let session103 = coordinator.sessions[1]
    #expect(session103.attachedTasks.map(\.jobID) == ["103"])
    if case .debugging(let agent, let round, _, let pid, _) = session103.phase {
        #expect(agent == .codex)
        #expect(round == 1)
        #expect(pid == 8801)
    } else {
        Issue.record("Expected immediate .debugging(.codex) for 103, got \(session103.phase)")
    }
    #expect(coordinator.hasPendingCountdowns == false)
    #expect(!transport.scripts.contains(where: { $0.contains("105") }))
    #expect(notifications.items.count == 4)
    #expect(notifications.items.contains(where: { $0.sessionID == nil && !$0.promptsToDebug && $0.body.contains("105") && $0.body.contains("automatic debugging not triggered") }))
    #expect(notifications.items.contains(where: { $0.sessionID == session103.id && !$0.promptsToDebug && $0.body.contains("automatic debugging triggered with Codex") }))
}

@MainActor
@Test func groupsSameScriptTasksUncheckedAndImmediateAutoLaunch() async {
    let (dir, store) = makeTempStore()
    defer { try? FileManager.default.removeItem(at: dir) }

    let cluster = makeCluster()
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    let clock = MutableClock(t0)
    let notifications = NotificationRecorder()
    let mailer = FakeSummaryMailer()

    let records: [String: MockJobInspectionRecord] = [
        "500_0": MockJobInspectionRecord(jobID: "500_0", submitLine: "sbatch --array=0-2 /project/repo/train.slurm", submitTime: t0.addingTimeInterval(-30)),
        "500_1": MockJobInspectionRecord(jobID: "500_1", submitLine: "sbatch --array=0-2 /project/repo/train.slurm", submitTime: t0.addingTimeInterval(-30)),
        "500_2": MockJobInspectionRecord(jobID: "500_2", submitLine: "sbatch --array=0-2 /project/repo/train.slurm", submitTime: t0.addingTimeInterval(-30)),
        "600_0": MockJobInspectionRecord(jobID: "600_0", canonicalScriptPath: "/project/repo/sweep.slurm", submitLine: "sbatch --array=0-1 /project/repo/sweep.slurm", submitTime: t0.addingTimeInterval(20)),
        "600_1": MockJobInspectionRecord(jobID: "600_1", canonicalScriptPath: "/project/repo/sweep.slurm", submitLine: "sbatch --array=0-1 /project/repo/sweep.slurm", submitTime: t0.addingTimeInterval(20))
    ]
    let transport = FakeTransport(runHandler: { script, _ in
        if script.contains("@@SCONTROL") {
            let matching = records.values.filter { script.contains("'\($0.jobID)'") }
            return buildMetadataResponse(for: matching)
        }
        if script.contains("_slurm_inspect_target") {
            let matching = records.values.filter { script.contains("'\($0.jobID)'") }
            return buildContextResponse(for: matching)
        }
        if script.contains("command -v codex") {
            return "@@PREFLIGHT_OK codex\n"
        }
        if script.contains("nohup bash") {
            return "PID=9002\nDIR=/home/tester/.slurm-monitor-agent/sessions/hash600/round-1\n"
        }
        return ""
    })

    let coordinator = AutoDebugCoordinator(
        store: store,
        mailer: mailer,
        transports: { _ in [transport] },
        notifier: { notifications.record($0) },
        now: { clock.now }
    )
    let offSettings = AppSettings(autoDebugEnabled: false)

    // Seed empty first snapshot.
    await coordinator.reconcile(
        clusters: [ClusterView(config: cluster, status: .live, snapshot: ClusterSnapshot(clusterID: cluster.id, fetchedAt: t0))],
        settings: offSettings
    )

    // 1. With autoDebugEnabled == false, 500_0 opens a prompt session without countdown or launch; 500_1 & 500_2 attach without extra notifications.
    let snap1 = ClusterSnapshot(
        clusterID: cluster.id,
        fetchedAt: t0,
        ended: [EndedJob(id: "500_0", name: "train", state: .failed, exitCode: "1:0", endTime: t0, rawState: "FAILED")]
    )
    await coordinator.reconcile(clusters: [ClusterView(config: cluster, status: .live, snapshot: snap1)], settings: offSettings)

    clock.advance(by: 45)
    let snap2 = ClusterSnapshot(
        clusterID: cluster.id,
        fetchedAt: clock.now,
        ended: snap1.ended + [
            EndedJob(id: "500_1", name: "train", state: .failed, exitCode: "1:0", endTime: clock.now, rawState: "FAILED"),
            EndedJob(id: "500_2", name: "train", state: .failed, exitCode: "1:0", endTime: clock.now, rawState: "FAILED")
        ]
    )
    await coordinator.reconcile(clusters: [ClusterView(config: cluster, status: .live, snapshot: snap2)], settings: offSettings)

    clock.advance(by: 300)
    await coordinator.tick(clusters: [ClusterView(config: cluster, status: .live, snapshot: snap2)], settings: offSettings)

    #expect(coordinator.sessions.count == 1)
    #expect(coordinator.sessions[0].attachedTasks.count == 3)
    #expect(Set(coordinator.sessions[0].attachedTasks.map(\.jobID)) == Set(["500_0", "500_1", "500_2"]))
    #expect(coordinator.sessions[0].phase == .awaitingUserChoice(deadline: nil, isManual: false))
    #expect(coordinator.hasPendingCountdowns == false)
    #expect(notifications.items.count == 1)
    #expect(notifications.items[0].promptsToDebug == true)

    // 2. With autoDebugEnabled == true, multiple same-script tasks in one batch attach before one immediate launch + one notification.
    let onSettings = AppSettings(autoDebugEnabled: true, defaultCodingAgent: .codex)
    let snap3 = ClusterSnapshot(
        clusterID: cluster.id,
        fetchedAt: clock.now.addingTimeInterval(10),
        ended: snap2.ended + [
            EndedJob(id: "600_0", name: "sweep", state: .failed, exitCode: "1:0", endTime: clock.now.addingTimeInterval(10), rawState: "FAILED"),
            EndedJob(id: "600_1", name: "sweep", state: .failed, exitCode: "1:0", endTime: clock.now.addingTimeInterval(10), rawState: "FAILED")
        ]
    )
    await coordinator.reconcile(clusters: [ClusterView(config: cluster, status: .live, snapshot: snap3)], settings: onSettings)

    #expect(coordinator.sessions.count == 2)
    let sweepSession = coordinator.sessions[1]
    #expect(Set(sweepSession.attachedTasks.map(\.jobID)) == Set(["600_0", "600_1"]))
    #expect(Set(sweepSession.launchedTaskIDs) == Set(["600_0", "600_1"]))
    if case .debugging(let agent, _, _, let pid, _) = sweepSession.phase {
        #expect(agent == .codex)
        #expect(pid == 9002)
    } else {
        Issue.record("Expected immediate .debugging for sweep session, got \(sweepSession.phase)")
    }
    #expect(notifications.items.count == 2)
    #expect(notifications.items[1].promptsToDebug == false)
    #expect(notifications.items[1].body.contains("2 tasks"))
    #expect(notifications.items[1].body.contains("automatic debugging triggered with Codex"))
}

@MainActor
@Test func immediateAutoLaunchWaitsWhenClusterOfflineAndStartsWhenLive() async {
    let (dir, store) = makeTempStore()
    defer { try? FileManager.default.removeItem(at: dir) }

    let cluster = makeCluster(name: "nibi")
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    let clock = MutableClock(t0)
    let notifications = NotificationRecorder()
    let mailer = FakeSummaryMailer()

    let record = MockJobInspectionRecord(jobID: "600", canonicalScriptPath: "/project/repo/run_job.slurm", submitTime: t0.addingTimeInterval(-10))
    let failPreflight = LockedValue(false)
    let transport = FakeTransport(runHandler: { script, _ in
        if script.contains("@@SCONTROL") {
            return buildMetadataResponse(for: [record])
        }
        if script.contains("_slurm_inspect_target") {
            return buildContextResponse(for: [record])
        }
        if script.contains("command -v codex") {
            if failPreflight.value {
                throw ClusterError.slurmFailed("control socket gone")
            }
            return "@@PREFLIGHT_OK codex\n"
        }
        if script.contains("nohup bash") {
            return "PID=9001\nDIR=/home/tester/.slurm-monitor-agent/sessions/hash/round-1\n"
        }
        return ""
    })

    let coordinator = AutoDebugCoordinator(
        store: store,
        mailer: mailer,
        transports: { _ in [transport] },
        notifier: { notifications.record($0) },
        now: { clock.now }
    )
    let settings = AppSettings(autoDebugEnabled: true, defaultCodingAgent: .codex)

    await coordinator.reconcile(
        clusters: [ClusterView(config: cluster, status: .live, snapshot: ClusterSnapshot(clusterID: cluster.id, fetchedAt: t0))],
        settings: settings
    )
    // Disconnect preflight during immediate launch -> queues `.waitingForClusterLogin(.codex)` cleanly.
    failPreflight.value = true
    let snap = ClusterSnapshot(
        clusterID: cluster.id,
        fetchedAt: t0,
        ended: [EndedJob(id: "600", name: "train", state: .failed, exitCode: "1:0", endTime: t0, rawState: "FAILED")]
    )
    await coordinator.reconcile(clusters: [ClusterView(config: cluster, status: .live, snapshot: snap)], settings: settings)

    #expect(coordinator.sessions[0].phase == .waitingForClusterLogin(selectedAgent: .codex))
    #expect(notifications.items.last?.body == "Auto-debug queued for run_job.slurm — log in to nibi to start")

    // Tick while .stale does not hit SSH; once .live, preflight + launch run automatically.
    let runsBeforeStaleTick = transport.runCount
    await coordinator.tick(clusters: [ClusterView(config: cluster, status: .stale, snapshot: snap)], settings: settings)
    #expect(transport.runCount == runsBeforeStaleTick)

    failPreflight.value = false
    let liveView = ClusterView(config: cluster, status: .live, snapshot: snap)
    await coordinator.reconcile(clusters: [liveView], settings: settings)

    #expect(transport.runCount == runsBeforeStaleTick + 2)
    if case .debugging(let agent, let round, let dirPath, let pid, _) = coordinator.sessions[0].phase {
        #expect(agent == .codex)
        #expect(round == 1)
        #expect(dirPath == "/home/tester/.slurm-monitor-agent/sessions/hash/round-1")
        #expect(pid == 9001)
    } else {
        Issue.record("Expected .debugging after cluster returned .live, got \(coordinator.sessions[0].phase)")
    }
}

@MainActor
@Test func preflightFailureSurfacesUnavailableAndAllowsSwitch() async {
    let (dir, store) = makeTempStore()
    defer { try? FileManager.default.removeItem(at: dir) }

    let cluster = makeCluster(name: "trillium")
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    let clock = MutableClock(t0)
    let notifications = NotificationRecorder()
    let mailer = FakeSummaryMailer()

    let record = MockJobInspectionRecord(jobID: "700")
    let transport = FakeTransport(runHandler: { script, _ in
        if script.contains("@@SCONTROL") {
            return buildMetadataResponse(for: [record])
        }
        if script.contains("_slurm_inspect_target") {
            return buildContextResponse(for: [record])
        }
        if script.contains("command -v codex") {
            return "@@PREFLIGHT_MISSING codex\n"
        }
        if script.contains("command -v grok") {
            return "@@PREFLIGHT_OK grok\n"
        }
        if script.contains("nohup bash") {
            return "PID=4242\nDIR=/home/tester/.slurm-monitor-agent/sessions/hash/round-1\n"
        }
        return ""
    })

    let coordinator = AutoDebugCoordinator(
        store: store,
        mailer: mailer,
        transports: { _ in [transport] },
        notifier: { notifications.record($0) },
        now: { clock.now }
    )
    let settings = AppSettings(autoDebugEnabled: true)
    let emptySnap = ClusterSnapshot(clusterID: cluster.id, fetchedAt: t0)
    let snap = ClusterSnapshot(
        clusterID: cluster.id,
        fetchedAt: t0,
        ended: [EndedJob(id: "700", name: "train", state: .failed, exitCode: "1:0", endTime: t0, rawState: "FAILED")]
    )
    await coordinator.reconcile(clusters: [ClusterView(config: cluster, status: .live, snapshot: emptySnap)], settings: settings)
    // Immediate preflight for Codex runs during reconcile; missing Codex must NOT auto-fallback to Grok.
    await coordinator.reconcile(clusters: [ClusterView(config: cluster, status: .live, snapshot: snap)], settings: settings)

    let sessionID = coordinator.sessions[0].id
    if case .agentUnavailable(let info) = coordinator.sessions[0].phase {
        #expect(info.agent == .codex)
        #expect(info.clusterName == "trillium")
        #expect(info.remediation.contains("codex"))
    } else {
        Issue.record("Expected .agentUnavailable for codex, got \(coordinator.sessions[0].phase)")
    }

    let firstAlert = coordinator.pendingAgentUnavailableAlert
    #expect(firstAlert?.sessionID == sessionID)
    #expect(firstAlert?.scriptDisplayName == coordinator.sessions[0].key.scriptDisplayName)
    #expect(firstAlert?.info.agent == .codex)
    #expect(firstAlert?.info.clusterName == "trillium")
    #expect(firstAlert?.info.remediation.contains("codex") == true)

    coordinator.dismissAgentUnavailableAlert()
    #expect(coordinator.pendingAgentUnavailableAlert == nil)

    // Retrying while still missing re-populates pendingAgentUnavailableAlert with a new alert ID.
    await coordinator.chooseAgent(sessionID, agent: .codex, clusters: [ClusterView(config: cluster, status: .live, snapshot: snap)], settings: settings)
    let retriedAlert = coordinator.pendingAgentUnavailableAlert
    #expect(retriedAlert != nil)
    #expect(retriedAlert?.id != firstAlert?.id)
    #expect(retriedAlert?.sessionID == sessionID)

    // Explicit switch to Grok Build clears pendingAgentUnavailableAlert and launches.
    await coordinator.chooseAgent(sessionID, agent: .grokBuild, clusters: [ClusterView(config: cluster, status: .live, snapshot: snap)], settings: settings)
    #expect(coordinator.pendingAgentUnavailableAlert == nil)
    if case .debugging(let agent, let round, _, let pid, _) = coordinator.sessions[0].phase {
        #expect(agent == .grokBuild)
        #expect(round == 1)
        #expect(pid == 4242)
    } else {
        Issue.record("Expected .debugging with grokBuild, got \(coordinator.sessions[0].phase)")
    }
}

@MainActor
@Test func pollFixedSendsEmailOnceAndTracksCompletion() async throws {
    let (dir, store) = makeTempStore()
    defer { try? FileManager.default.removeItem(at: dir) }

    let cluster = makeCluster()
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    let clock = MutableClock(t0)
    let mailer = FakeSummaryMailer()

    let sessionID = UUID()
    let key = SessionKey(clusterID: cluster.id, canonicalScriptPath: "/project/repo/train.slurm")
    let initialSession = DebugSession(
        id: sessionID,
        key: key,
        clusterName: cluster.name,
        clusterUsername: cluster.username,
        workDir: "/scratch/exp",
        editRoot: "/project/repo",
        currentRound: 1,
        maxRounds: 2,
        phase: .debugging(
            agent: .codex,
            round: 1,
            remoteRoundDir: "/home/tester/.slurm-monitor-agent/sessions/h/round-1",
            pid: 555,
            progress: nil
        ),
        attachedTasks: [
            FailedTaskSpec(
                jobID: "770",
                jobName: "train",
                rawState: "FAILED",
                exitCode: "1:0",
                workDir: "/scratch/exp",
                canonicalScriptPath: "/project/repo/train.slurm",
                editRoot: "/project/repo"
            )
        ],
        createdAt: t0,
        updatedAt: t0
    )
    try store.save(PersistedDebugState(seenEndedJobIDs: [cluster.id: ["770"]], sessions: [initialSession]), now: t0)

    let pollPayload = try encodePollResponse([
        (
            sessionID: sessionID,
            jsonPayload: [
                "state": "fixed",
                "round": 1,
                "agent": "codex",
                "verdict": "fixed",
                "rootCause": "Fixed typo in batch flag",
                "summary": "Updated train.slurm",
                "filesModified": ["train.slurm"],
                "verificationNotes": "bash -n ok",
                "scriptModified": true,
                "resubmittedJobIDs": ["779"],
                "agentSessionID": "thread-fixed-1"
            ]
        )
    ])
    let transport = FakeTransport(runHandler: { script, _ in
        if script.contains("@@POLL_ITEM") {
            return pollPayload
        }
        return ""
    })

    let notifications = NotificationRecorder()
    let coordinator = AutoDebugCoordinator(
        store: store,
        mailer: mailer,
        transports: { _ in [transport] },
        notifier: { notifications.record($0) },
        now: { clock.now }
    )
    let settings = AppSettings(
        autoDebugEnabled: true,
        notificationEmail: "researcher@example.com"
    )
    let snap = ClusterSnapshot(clusterID: cluster.id, fetchedAt: t0, ended: [])
    let liveCluster = ClusterView(config: cluster, status: .live, snapshot: snap)

    clock.advance(by: 10)
    await coordinator.pollActiveRuns(clusters: [liveCluster], settings: settings)
    await coordinator.pollActiveRuns(clusters: [liveCluster], settings: settings)

    #expect(coordinator.sessions[0].phase == .watchingResubmitted)
    #expect(coordinator.sessions[0].resubmittedJobIDs == ["779"])
    #expect(coordinator.sessions[0].scriptModified == true)
    #expect(coordinator.sessions[0].agentSessionID == "thread-fixed-1")
    #expect(mailer.sentCalls.count == 1)
    #expect(mailer.sentCalls[0].recipient == "researcher@example.com")
    #expect(mailer.sentCalls[0].body.contains("779"))
    #expect(notifications.items.count == 1)
    #expect(notifications.items[0].title == "Fixed & resubmitted on \(cluster.name)")
    #expect(notifications.items[0].body.contains("train.slurm"))
    #expect(notifications.items[0].body.contains("779"))
    #expect(notifications.items[0].promptsToDebug == false)
    if case .sent(let sentDate) = coordinator.sessions[0].emailState {
        #expect(sentDate == clock.now)
    } else {
        Issue.record("Expected .sent emailState, got \(coordinator.sessions[0].emailState)")
    }

    // Subsequent snapshot reporting "779" COMPLETED transitions session to .completed and emits one completion notification.
    clock.advance(by: 60)
    let completedSnap = ClusterSnapshot(
        clusterID: cluster.id,
        fetchedAt: clock.now,
        ended: [
            EndedJob(id: "779", name: "train", state: .completed, exitCode: "0:0", endTime: clock.now, rawState: "COMPLETED")
        ]
    )
    await coordinator.reconcile(clusters: [ClusterView(config: cluster, status: .live, snapshot: completedSnap)], settings: settings)
    await coordinator.reconcile(clusters: [ClusterView(config: cluster, status: .live, snapshot: completedSnap)], settings: settings)
    #expect(coordinator.sessions[0].phase == .completed)
    #expect(notifications.items.count == 2)
    #expect(notifications.items[1].title == "Auto-debug completed on \(cluster.name)")
    #expect(notifications.items[1].body.contains("train.slurm"))
    #expect(notifications.items[1].body.contains("779"))
    #expect(notifications.items[1].promptsToDebug == false)
}

@MainActor
@Test func sbatchSpoolingLineageDistinguishesPreFixFromPostFix() async throws {
    let (dir, store) = makeTempStore()
    defer { try? FileManager.default.removeItem(at: dir) }

    let cluster = makeCluster()
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    let tFix = t0.addingTimeInterval(200)
    let clock = MutableClock(tFix)
    let mailer = FakeSummaryMailer()
    let notifications = NotificationRecorder()

    let sessionID = UUID()
    let key = SessionKey(clusterID: cluster.id, canonicalScriptPath: "/project/repo/train.slurm")
    let fixedSession = DebugSession(
        id: sessionID,
        key: key,
        clusterName: cluster.name,
        clusterUsername: cluster.username,
        workDir: "/scratch/exp",
        editRoot: "/project/repo",
        currentRound: 1,
        maxRounds: 2,
        phase: .watchingResubmitted,
        attachedTasks: [
            FailedTaskSpec(
                jobID: "123_0",
                jobName: "train",
                rawState: "FAILED",
                exitCode: "1:0",
                submitTime: t0,
                startTime: t0.addingTimeInterval(10),
                endTime: t0.addingTimeInterval(20),
                workDir: "/scratch/exp",
                canonicalScriptPath: "/project/repo/train.slurm",
                editRoot: "/project/repo",
                submitLine: "sbatch --array=0-1 /project/repo/train.slurm",
                arrayMasterID: "123",
                arrayTaskIndex: "0"
            )
        ],
        agentSessionID: "codex-thread-r1",
        resubmittedJobIDs: ["779"],
        fixCompletedAt: tFix,
        scriptModified: true,
        rounds: [
            DebugRoundSummary(
                round: 1,
                agent: .codex,
                verdict: "fixed",
                rootCause: "bad flag in script",
                summary: "fixed script",
                completedAt: tFix
            )
        ],
        emailState: .sent(tFix),
        createdAt: t0,
        updatedAt: tFix
    )
    try store.save(PersistedDebugState(seenEndedJobIDs: [cluster.id: ["123_0"]], sessions: [fixedSession]), now: tFix)

    // Pre-fix sibling 123_1: submitted BEFORE tFix, started AFTER tFix (ran spooled pre-fix .sbatch).
    // Post-fix resubmitted job 779: fails after tFix -> triggers Round 2 resuming agentSessionID.
    // Round 2 resubmitted job 881: fails again -> enters .needsHumanAttention.
    let inspectRecords: [String: MockJobInspectionRecord] = [
        "123_1": MockJobInspectionRecord(
            jobID: "123_1",
            submitLine: "sbatch --array=0-1 /project/repo/train.slurm",
            submitTime: tFix.addingTimeInterval(-100),
            startTime: tFix.addingTimeInterval(10)
        ),
        "779": MockJobInspectionRecord(
            jobID: "779",
            submitLine: "sbatch /project/repo/train.slurm",
            submitTime: tFix.addingTimeInterval(5),
            startTime: tFix.addingTimeInterval(15)
        ),
        "881": MockJobInspectionRecord(
            jobID: "881",
            submitLine: "sbatch /project/repo/train.slurm",
            submitTime: tFix.addingTimeInterval(300),
            startTime: tFix.addingTimeInterval(310)
        )
    ]

    let round2PollPayload = try encodePollResponse([
        (
            sessionID: sessionID,
            jsonPayload: [
                "state": "fixed",
                "round": 2,
                "agent": "codex",
                "verdict": "fixed",
                "rootCause": "second bug",
                "summary": "fixed second bug",
                "filesModified": ["train.py"],
                "verificationNotes": "ok",
                "scriptModified": false,
                "resubmittedJobIDs": ["881"],
                "agentSessionID": "codex-thread-r1"
            ]
        )
    ])

    let transport = FakeTransport(runHandler: { script, _ in
        if script.contains("@@SCONTROL") {
            let matching = inspectRecords.values.filter { script.contains("'\($0.jobID)'") }
            return buildMetadataResponse(for: matching)
        }
        if script.contains("_slurm_inspect_target") {
            let matching = inspectRecords.values.filter { script.contains("'\($0.jobID)'") }
            return buildContextResponse(for: matching)
        }
        if script.contains("@@BATCH_SUBMIT_START") {
            return "@@BATCH_SUBMIT_START\n780\n@@BATCH_SUBMIT_END\n"
        }
        if script.contains("command -v codex") {
            return "@@PREFLIGHT_OK codex\n"
        }
        if script.contains("nohup bash") {
            return "PID=9999\nDIR=/home/tester/.slurm-monitor-agent/sessions/h/round-2\n"
        }
        if script.contains("@@POLL_ITEM") {
            return round2PollPayload
        }
        return ""
    })

    let coordinator = AutoDebugCoordinator(
        store: store,
        mailer: mailer,
        transports: { _ in [transport] },
        notifier: { notifications.record($0) },
        now: { clock.now }
    )
    let settings = AppSettings(autoDebugEnabled: true, maxAutoDebugRounds: 2, notificationEmail: "user@example.com")

    // 1. Pre-fix sibling 123_1 attaches and triggers direct sbatch without advancing round.
    clock.set(tFix.addingTimeInterval(30))
    let snapPreFix = ClusterSnapshot(
        clusterID: cluster.id,
        fetchedAt: clock.now,
        ended: [EndedJob(id: "123_1", name: "train", state: .failed, exitCode: "1:0", endTime: clock.now, rawState: "FAILED")]
    )
    await coordinator.reconcile(clusters: [ClusterView(config: cluster, status: .live, snapshot: snapPreFix)], settings: settings)

    #expect(coordinator.sessions[0].currentRound == 1)
    #expect(coordinator.sessions[0].phase == .watchingResubmitted)
    #expect(coordinator.sessions[0].attachedTasks.map(\.jobID) == ["123_0", "123_1"])
    #expect(coordinator.sessions[0].resubmittedJobIDs == ["779", "780"])
    #expect(transport.scripts.contains(where: { $0.contains("@@BATCH_SUBMIT_START") && $0.contains("--array=1") }))

    // 2. Resubmitted job 779 fails -> immediately opens and launches Round 2 resuming agentSessionID.
    clock.set(tFix.addingTimeInterval(60))
    let snapPostFix1 = ClusterSnapshot(
        clusterID: cluster.id,
        fetchedAt: clock.now,
        ended: snapPreFix.ended + [EndedJob(id: "779", name: "train", state: .failed, exitCode: "1:0", endTime: clock.now, rawState: "FAILED")]
    )
    await coordinator.reconcile(clusters: [ClusterView(config: cluster, status: .live, snapshot: snapPostFix1)], settings: settings)

    #expect(coordinator.sessions[0].currentRound == 2)
    if case .debugging(let agent, let round, _, _, _) = coordinator.sessions[0].phase {
        #expect(agent == .codex)
        #expect(round == 2)
    } else {
        Issue.record("Expected immediate Round 2 .debugging(.codex), got \(coordinator.sessions[0].phase)")
    }
    #expect(transport.scripts.contains(where: { $0.contains("codex exec resume 'codex-thread-r1'") }))
    #expect(notifications.items.contains(where: { $0.sessionID == sessionID && !$0.promptsToDebug && $0.body.contains("Round 2/2 automatic debugging triggered with Codex") }))

    // 3. Round 2 polls fixed with job 881 (scriptModified == false), then 881 fails -> enters .needsHumanAttention.
    clock.set(tFix.addingTimeInterval(300))
    await coordinator.pollActiveRuns(clusters: [ClusterView(config: cluster, status: .live, snapshot: snapPostFix1)], settings: settings)
    #expect(coordinator.sessions[0].phase == .watchingResubmitted)

    clock.set(tFix.addingTimeInterval(360))
    let snapPostFix2 = ClusterSnapshot(
        clusterID: cluster.id,
        fetchedAt: clock.now,
        ended: snapPostFix1.ended + [EndedJob(id: "881", name: "train", state: .failed, exitCode: "1:0", endTime: clock.now, rawState: "FAILED")]
    )
    await coordinator.reconcile(clusters: [ClusterView(config: cluster, status: .live, snapshot: snapPostFix2)], settings: settings)

    if case .needsHumanAttention = coordinator.sessions[0].phase {
    } else {
        Issue.record("Expected .needsHumanAttention after Round 2 failure, got \(coordinator.sessions[0].phase)")
    }
    #expect(mailer.sentCalls.count == 2)
    #expect(mailer.sentCalls[1].subject.contains("needs human attention"))
}

@MainActor
@Test func nonScriptFixClassifiesPostFixByStartTime() async throws {
    let (dir, store) = makeTempStore()
    defer { try? FileManager.default.removeItem(at: dir) }

    let cluster = makeCluster()
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    let tFix = t0.addingTimeInterval(200)
    let clock = MutableClock(tFix)
    let mailer = FakeSummaryMailer()

    let sessionID = UUID()
    let session = DebugSession(
        id: sessionID,
        key: SessionKey(clusterID: cluster.id, canonicalScriptPath: "/project/repo/train.slurm"),
        clusterName: cluster.name,
        clusterUsername: cluster.username,
        workDir: "/scratch/exp",
        editRoot: "/project/repo",
        currentRound: 1,
        maxRounds: 2,
        phase: .watchingResubmitted,
        attachedTasks: [],
        resubmittedJobIDs: ["779"],
        fixCompletedAt: tFix,
        scriptModified: false,
        createdAt: t0,
        updatedAt: tFix
    )
    try store.save(PersistedDebugState(seenEndedJobIDs: [cluster.id: ["100"]], sessions: [session]), now: tFix)

    // Submitted BEFORE fix, started AFTER fix, with scriptModified == false -> Python code loaded post-fix,
    // so this failure counts as post-fix and advances to Round 2.
    let record = MockJobInspectionRecord(
        jobID: "123_1",
        submitTime: tFix.addingTimeInterval(-50),
        startTime: tFix.addingTimeInterval(5)
    )
    let transport = FakeTransport(runHandler: { script, _ in
        if script.contains("@@SCONTROL") {
            return buildMetadataResponse(for: [record])
        }
        if script.contains("_slurm_inspect_target") {
            return buildContextResponse(for: [record])
        }
        return ""
    })

    let coordinator = AutoDebugCoordinator(
        store: store,
        mailer: mailer,
        transports: { _ in [transport] },
        now: { clock.now }
    )
    let snap = ClusterSnapshot(
        clusterID: cluster.id,
        fetchedAt: tFix.addingTimeInterval(20),
        ended: [EndedJob(id: "123_1", name: "train", state: .failed, exitCode: "1:0", endTime: tFix.addingTimeInterval(20), rawState: "FAILED")]
    )
    await coordinator.reconcile(
        clusters: [ClusterView(config: cluster, status: .live, snapshot: snap)],
        settings: AppSettings(autoDebugEnabled: false, maxAutoDebugRounds: 2)
    )

    #expect(coordinator.sessions[0].currentRound == 2)
    #expect(coordinator.sessions[0].phase == .awaitingUserChoice(deadline: nil, isManual: false))
}

@MainActor
@Test func skipSuppressesRemainingArrayTasksWhileAllowingNewSubmission() async {
    let (dir, store) = makeTempStore()
    defer { try? FileManager.default.removeItem(at: dir) }

    let cluster = makeCluster()
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    let clock = MutableClock(t0)
    let mailer = FakeSummaryMailer()

    let records: [String: MockJobInspectionRecord] = [
        "123_0": MockJobInspectionRecord(jobID: "123_0", submitLine: "sbatch --array=0-2 /project/repo/train.slurm", submitTime: t0.addingTimeInterval(-30)),
        "123_1": MockJobInspectionRecord(jobID: "123_1", submitLine: "sbatch --array=0-2 /project/repo/train.slurm", submitTime: t0.addingTimeInterval(-30)),
        "200": MockJobInspectionRecord(jobID: "200", submitLine: "sbatch /project/repo/train.slurm", submitTime: t0.addingTimeInterval(300))
    ]
    let transport = FakeTransport(runHandler: { script, _ in
        if script.contains("@@SCONTROL") {
            let matching = records.values.filter { script.contains("'\($0.jobID)'") }
            return buildMetadataResponse(for: matching)
        }
        if script.contains("_slurm_inspect_target") {
            let matching = inspectMatches(records: records, script: script)
            return buildContextResponse(for: matching)
        }
        return ""
    })

    let coordinator = AutoDebugCoordinator(
        store: store,
        mailer: mailer,
        transports: { _ in [transport] },
        now: { clock.now }
    )
    let settings = AppSettings(autoDebugEnabled: false)

    await coordinator.reconcile(
        clusters: [ClusterView(config: cluster, status: .live, snapshot: ClusterSnapshot(clusterID: cluster.id, fetchedAt: t0))],
        settings: settings
    )

    let snap1 = ClusterSnapshot(
        clusterID: cluster.id,
        fetchedAt: t0,
        ended: [EndedJob(id: "123_0", name: "train", state: .failed, exitCode: "1:0", endTime: t0, rawState: "FAILED")]
    )
    await coordinator.reconcile(clusters: [ClusterView(config: cluster, status: .live, snapshot: snap1)], settings: settings)
    #expect(coordinator.sessions.count == 1)

    let skippedSessionID = coordinator.sessions[0].id
    clock.advance(by: 10)
    coordinator.skip(skippedSessionID)
    #expect(coordinator.sessions[0].isArchived == false)
    #expect(coordinator.sessions[0].suppressedArrayMasterIDs == ["123"])

    // Sibling 123_1 fails -> suppressed cleanly without opening a second session.
    clock.advance(by: 20)
    let snap2 = ClusterSnapshot(
        clusterID: cluster.id,
        fetchedAt: clock.now,
        ended: snap1.ended + [EndedJob(id: "123_1", name: "train", state: .failed, exitCode: "1:0", endTime: clock.now, rawState: "FAILED")]
    )
    await coordinator.reconcile(clusters: [ClusterView(config: cluster, status: .live, snapshot: snap2)], settings: settings)

    #expect(coordinator.sessions.count == 1)
    #expect(coordinator.sessions[0].suppressedCount == 1)

    // New submission 200 (submitTime > suppressedBeforeSubmitTime) opens a fresh Round 1 session.
    clock.set(t0.addingTimeInterval(350))
    let snap3 = ClusterSnapshot(
        clusterID: cluster.id,
        fetchedAt: clock.now,
        ended: snap2.ended + [EndedJob(id: "200", name: "train", state: .failed, exitCode: "1:0", endTime: clock.now, rawState: "FAILED")]
    )
    await coordinator.reconcile(clusters: [ClusterView(config: cluster, status: .live, snapshot: snap3)], settings: settings)

    #expect(coordinator.activeSessions.count == 1)
    #expect(coordinator.activeSessions[0].id != skippedSessionID)
    #expect(coordinator.activeSessions[0].currentRound == 1)
    #expect(coordinator.activeSessions[0].attachedTasks.map(\.jobID) == ["200"])
    if case .awaitingUserChoice = coordinator.activeSessions[0].phase {
    } else {
        Issue.record("Expected fresh .awaitingUserChoice session for job 200")
    }
}

private func inspectMatches(records: [String: MockJobInspectionRecord], script: String) -> [MockJobInspectionRecord] {
    records.values.filter { script.contains("'\($0.jobID)'") }
}

@MainActor
@Test func manualDebugAllowsTimeoutAndOomWithNoCountdown() async {
    let (dir, store) = makeTempStore()
    defer { try? FileManager.default.removeItem(at: dir) }

    let cluster = makeCluster()
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    let clock = MutableClock(t0)
    let mailer = FakeSummaryMailer()

    let records: [String: MockJobInspectionRecord] = [
        "901": MockJobInspectionRecord(jobID: "901", canonicalScriptPath: "/project/repo/timeout.slurm"),
        "902": MockJobInspectionRecord(jobID: "902", canonicalScriptPath: "/project/repo/oom.slurm")
    ]
    let transport = FakeTransport(runHandler: { script, _ in
        if script.contains("@@SCONTROL") {
            return buildMetadataResponse(for: inspectMatches(records: records, script: script))
        }
        if script.contains("_slurm_inspect_target") {
            return buildContextResponse(for: inspectMatches(records: records, script: script))
        }
        return ""
    })

    let coordinator = AutoDebugCoordinator(
        store: store,
        mailer: mailer,
        transports: { _ in [transport] },
        now: { clock.now }
    )
    let settings = AppSettings(autoDebugEnabled: false)
    let timeoutJob = EndedJob(id: "901", name: "to", state: .timeout, exitCode: "0:15", endTime: t0, rawState: "TIMEOUT")
    let oomJob = EndedJob(id: "902", name: "oom", state: .outOfMemory, exitCode: "0:9", endTime: t0, rawState: "OUT_OF_MEMORY")
    let clusterView = ClusterView(config: cluster, status: .live, snapshot: ClusterSnapshot(clusterID: cluster.id, fetchedAt: t0, ended: [timeoutJob, oomJob]))

    await coordinator.startManualDebug(cluster: cluster, job: timeoutJob, clusters: [clusterView], settings: settings)
    await coordinator.startManualDebug(cluster: cluster, job: oomJob, clusters: [clusterView], settings: settings)

    #expect(coordinator.sessions.count == 2)
    #expect(coordinator.sessions.allSatisfy { $0.phase == .awaitingUserChoice(deadline: nil, isManual: true) })
    #expect(coordinator.hasPendingCountdowns == false)

    // Advancing clock and ticking must NOT auto-launch manual sessions.
    clock.advance(by: 1_000)
    await coordinator.tick(clusters: [clusterView], settings: settings)
    #expect(coordinator.sessions.allSatisfy { $0.phase == .awaitingUserChoice(deadline: nil, isManual: true) })
}

@MainActor
@Test func skippedNoEmailCancelApproveRevertDismissAndTransportFailureDegradeSafely() async throws {
    let (dir, store) = makeTempStore()
    defer { try? FileManager.default.removeItem(at: dir) }

    let cluster = makeCluster()
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    let clock = MutableClock(t0)
    let mailer = FakeSummaryMailer()

    let sessionID = UUID()
    let key = SessionKey(clusterID: cluster.id, canonicalScriptPath: "/project/repo/big_array.slurm")
    let debuggingSession = DebugSession(
        id: sessionID,
        key: key,
        clusterName: cluster.name,
        clusterUsername: cluster.username,
        workDir: "/scratch/exp",
        editRoot: "/project/repo",
        currentRound: 1,
        maxRounds: 2,
        phase: .debugging(
            agent: .grokBuild,
            round: 1,
            remoteRoundDir: "/home/tester/.slurm-monitor-agent/sessions/h/round-1",
            pid: 3001,
            progress: "Inspecting logs"
        ),
        attachedTasks: [
            FailedTaskSpec(
                jobID: "300_0",
                jobName: "arr",
                rawState: "FAILED",
                exitCode: "1:0",
                submitTime: t0,
                workDir: "/scratch/exp",
                canonicalScriptPath: "/project/repo/big_array.slurm",
                editRoot: "/project/repo",
                arrayMasterID: "300",
                arrayTaskIndex: "0"
            )
        ],
        createdAt: t0,
        updatedAt: t0
    )
    try store.save(PersistedDebugState(seenEndedJobIDs: [cluster.id: ["300_0"]], sessions: [debuggingSession]), now: t0)

    let batchPollPayload = try encodePollResponse([
        (
            sessionID: sessionID,
            jsonPayload: [
                "state": "awaiting_batch_approval",
                "round": 1,
                "agent": "grokBuild",
                "verdict": "fixed",
                "rootCause": "bad memory limit",
                "summary": "updated sbatch mem",
                "filesModified": ["big_array.slurm"],
                "verificationNotes": "ok",
                "scriptModified": true
            ]
        )
    ])

    let transport = FakeTransport(runHandler: { script, _ in
        if script.contains("@@POLL_ITEM") {
            return batchPollPayload
        }
        if script.contains("mark_approved") {
            return "@@BATCH_SUBMIT_START\n301\n@@BATCH_SUBMIT_END\n"
        }
        if script.contains("revert_fix") {
            return "@@REVERT_OK\n"
        }
        return ""
    })

    let coordinator = AutoDebugCoordinator(
        store: store,
        mailer: mailer,
        transports: { _ in [transport] },
        now: { clock.now }
    )
    let noEmailSettings = AppSettings(autoDebugEnabled: true, notificationEmail: "   ")
    let clusterView = ClusterView(config: cluster, status: .live, snapshot: ClusterSnapshot(clusterID: cluster.id, fetchedAt: t0))

    // Transient poll error preserves .debugging state safely.
    transport.runResult = .failure(ClusterError.slurmFailed("timeout"))
    let savedHandler = transport.runHandler
    transport.runHandler = nil
    await coordinator.pollActiveRuns(clusters: [clusterView], settings: noEmailSettings)
    if case .debugging = coordinator.sessions[0].phase {
    } else {
        Issue.record("Transient poll failure must preserve .debugging phase")
    }

    // Restore handler -> moves to .awaitingBatchApproval -> approveBatchResubmit -> .skippedNoEmail.
    transport.runHandler = savedHandler
    await coordinator.pollActiveRuns(clusters: [clusterView], settings: noEmailSettings)
    if case .awaitingBatchApproval = coordinator.sessions[0].phase {
    } else {
        Issue.record("Expected .awaitingBatchApproval, got \(coordinator.sessions[0].phase)")
    }

    await coordinator.approveBatchResubmit(sessionID, clusters: [clusterView], settings: noEmailSettings)
    #expect(coordinator.sessions[0].phase == .watchingResubmitted)
    #expect(coordinator.sessions[0].resubmittedJobIDs == ["301"])
    #expect(coordinator.sessions[0].emailState == .skippedNoEmail)
    #expect(mailer.sentCalls.isEmpty)

    // Resend email with valid recipient sends once; revertFix rolls back and sets .skipped; dismiss hides from UI while preserving suppression.
    let emailSettings = AppSettings(autoDebugEnabled: true, notificationEmail: "dev@example.com")
    await coordinator.resendEmail(sessionID, settings: emailSettings)
    #expect(mailer.sentCalls.count == 1)
    if case .sent = coordinator.sessions[0].emailState {
    } else {
        Issue.record("Expected .sent after resendEmail")
    }

    await coordinator.revertFix(sessionID, clusters: [clusterView])
    if case .skipped = coordinator.sessions[0].phase {
    } else {
        Issue.record("Expected .skipped after revertFix")
    }
    #expect(coordinator.historySessions.count == 1)

    coordinator.dismiss(sessionID)
    #expect(coordinator.sessions[0].isArchived == true)
    #expect(coordinator.activeSessions.isEmpty)
    #expect(coordinator.historySessions.isEmpty)

    // Test email helper feedback.
    await coordinator.sendTestEmail(settings: noEmailSettings)
    #expect(coordinator.testEmailStatus?.contains("Enter") == true)
    await coordinator.sendTestEmail(settings: emailSettings)
    #expect(coordinator.testEmailStatus?.contains("dev@example.com") == true)
    #expect(mailer.sentCalls.count == 2)
}

@MainActor
@Test func midRunLatePreFixTaskSubmitsBeforeSingleEmail() async throws {
    let (dir, store) = makeTempStore()
    defer { try? FileManager.default.removeItem(at: dir) }

    let cluster = makeCluster()
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    let clock = MutableClock(t0)
    let mailer = FakeSummaryMailer()

    let records: [String: MockJobInspectionRecord] = [
        "123_0": MockJobInspectionRecord(jobID: "123_0", submitLine: "sbatch --array=0-1 /project/repo/train.slurm", submitTime: t0.addingTimeInterval(-30)),
        "123_1": MockJobInspectionRecord(jobID: "123_1", submitLine: "sbatch --array=0-1 /project/repo/train.slurm", submitTime: t0.addingTimeInterval(-30))
    ]
    let pollResponse = LockedValue("")
    let transport = FakeTransport(runHandler: { script, _ in
        if script.contains("@@SCONTROL") {
            return buildMetadataResponse(for: inspectMatches(records: records, script: script))
        }
        if script.contains("_slurm_inspect_target") {
            return buildContextResponse(for: inspectMatches(records: records, script: script))
        }
        if script.contains("command -v codex") {
            return "@@PREFLIGHT_OK codex\n"
        }
        if script.contains("nohup bash") {
            return "PID=7001\nDIR=/home/tester/.slurm-monitor-agent/sessions/h/round-1\n"
        }
        if script.contains("@@POLL_ITEM") {
            return pollResponse.value
        }
        if script.contains("@@BATCH_SUBMIT_START") {
            return "@@BATCH_SUBMIT_START\n781\n@@BATCH_SUBMIT_END\n"
        }
        return ""
    })

    let coordinator = AutoDebugCoordinator(
        store: store,
        mailer: mailer,
        transports: { _ in [transport] },
        now: { clock.now }
    )
    let settings = AppSettings(autoDebugEnabled: true, notificationEmail: "user@example.com")

    await coordinator.reconcile(
        clusters: [ClusterView(config: cluster, status: .live, snapshot: ClusterSnapshot(clusterID: cluster.id, fetchedAt: t0))],
        settings: settings
    )

    let snap1 = ClusterSnapshot(
        clusterID: cluster.id,
        fetchedAt: t0,
        ended: [EndedJob(id: "123_0", name: "train", state: .failed, exitCode: "1:0", endTime: t0, rawState: "FAILED")]
    )
    await coordinator.reconcile(clusters: [ClusterView(config: cluster, status: .live, snapshot: snap1)], settings: settings)
    let sessionID = coordinator.sessions[0].id
    if case .debugging = coordinator.sessions[0].phase {
    } else {
        Issue.record("Expected immediate .debugging, got \(coordinator.sessions[0].phase)")
    }

    // Sibling 123_1 arrives mid-run while Round 1 is .debugging.
    clock.advance(by: 15)
    let snap2 = ClusterSnapshot(
        clusterID: cluster.id,
        fetchedAt: clock.now,
        ended: snap1.ended + [EndedJob(id: "123_1", name: "train", state: .failed, exitCode: "1:0", endTime: clock.now, rawState: "FAILED")]
    )
    await coordinator.reconcile(clusters: [ClusterView(config: cluster, status: .live, snapshot: snap2)], settings: settings)
    #expect(coordinator.sessions[0].attachedTasks.map(\.jobID) == ["123_0", "123_1"])

    // Remote runner finishes Round 1 (submitted 780 for 123_0); poll submits late 123_1 -> 781 BEFORE sending email once.
    pollResponse.value = try encodePollResponse([
        (
            sessionID: sessionID,
            jsonPayload: [
                "state": "fixed",
                "round": 1,
                "agent": "codex",
                "verdict": "fixed",
                "rootCause": "bad arg",
                "summary": "fixed arg",
                "filesModified": ["train.slurm"],
                "verificationNotes": "ok",
                "scriptModified": true,
                "resubmittedJobIDs": ["780"]
            ]
        )
    ])
    clock.advance(by: 20)
    await coordinator.pollActiveRuns(clusters: [ClusterView(config: cluster, status: .live, snapshot: snap2)], settings: settings)

    #expect(coordinator.sessions[0].phase == .watchingResubmitted)
    #expect(coordinator.sessions[0].resubmittedJobIDs == ["780", "781"])
    #expect(mailer.sentCalls.count == 1)
    #expect(mailer.sentCalls[0].body.contains("780"))
    #expect(mailer.sentCalls[0].body.contains("781"))
}

@MainActor
@Test func dismissPreservesSuppressionAndCancelAndInspectFailureDegradeSafely() async throws {
    let (dir, store) = makeTempStore()
    defer { try? FileManager.default.removeItem(at: dir) }

    let cluster = makeCluster()
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    let clock = MutableClock(t0)
    let mailer = FakeSummaryMailer()

    let records: [String: MockJobInspectionRecord] = [
        "123_0": MockJobInspectionRecord(jobID: "123_0", submitLine: "sbatch --array=0-2 /project/repo/train.slurm", submitTime: t0.addingTimeInterval(-30)),
        "123_1": MockJobInspectionRecord(jobID: "123_1", submitLine: "sbatch --array=0-2 /project/repo/train.slurm", submitTime: t0.addingTimeInterval(-30)),
        "400": MockJobInspectionRecord(jobID: "400", canonicalScriptPath: "/project/repo/other.slurm", submitTime: t0.addingTimeInterval(50))
    ]
    let failInspection = LockedValue(false)
    let transport = FakeTransport(runHandler: { script, _ in
        if script.contains("@@SCONTROL") {
            if failInspection.value {
                throw ClusterError.slurmFailed("transient ssh failure")
            }
            return buildMetadataResponse(for: inspectMatches(records: records, script: script))
        }
        if script.contains("_slurm_inspect_target") {
            return buildContextResponse(for: inspectMatches(records: records, script: script))
        }
        if script.contains("command -v codex") {
            return "@@PREFLIGHT_OK codex\n"
        }
        if script.contains("nohup bash") {
            return "PID=8080\nDIR=/home/tester/.slurm-monitor-agent/sessions/other/round-1\n"
        }
        if script.contains("@@CANCEL_OK") || script.contains("cancel.requested") {
            return "@@CANCEL_OK\n"
        }
        return ""
    })

    let coordinator = AutoDebugCoordinator(
        store: store,
        mailer: mailer,
        transports: { _ in [transport] },
        now: { clock.now }
    )
    let settings = AppSettings(autoDebugEnabled: false, notificationEmail: "dev@example.com")

    await coordinator.reconcile(
        clusters: [ClusterView(config: cluster, status: .live, snapshot: ClusterSnapshot(clusterID: cluster.id, fetchedAt: t0))],
        settings: settings
    )

    // Skip and then dismiss 123_0 -> hidden from UI, yet 123_1 stays suppressed!
    let snap1 = ClusterSnapshot(
        clusterID: cluster.id,
        fetchedAt: t0,
        ended: [EndedJob(id: "123_0", name: "train", state: .failed, exitCode: "1:0", endTime: t0, rawState: "FAILED")]
    )
    await coordinator.reconcile(clusters: [ClusterView(config: cluster, status: .live, snapshot: snap1)], settings: settings)
    let firstID = coordinator.sessions[0].id
    coordinator.skip(firstID)
    coordinator.dismiss(firstID)
    #expect(coordinator.activeSessions.isEmpty)
    #expect(coordinator.historySessions.isEmpty)

    let snap2 = ClusterSnapshot(
        clusterID: cluster.id,
        fetchedAt: t0.addingTimeInterval(10),
        ended: snap1.ended + [EndedJob(id: "123_1", name: "train", state: .failed, exitCode: "1:0", endTime: t0.addingTimeInterval(10), rawState: "FAILED")]
    )
    await coordinator.reconcile(clusters: [ClusterView(config: cluster, status: .live, snapshot: snap2)], settings: settings)
    #expect(coordinator.sessions.count == 1)
    #expect(coordinator.sessions[0].suppressedCount == 1)

    // Transient inspection failure on job 400 leaves it unseen so the next live reconcile retries cleanly.
    failInspection.value = true
    let snap3 = ClusterSnapshot(
        clusterID: cluster.id,
        fetchedAt: t0.addingTimeInterval(60),
        ended: snap2.ended + [EndedJob(id: "400", name: "other", state: .failed, exitCode: "1:0", endTime: t0.addingTimeInterval(60), rawState: "FAILED")]
    )
    await coordinator.reconcile(clusters: [ClusterView(config: cluster, status: .live, snapshot: snap3)], settings: settings)
    #expect(coordinator.sessions.count == 1)

    failInspection.value = false
    await coordinator.reconcile(clusters: [ClusterView(config: cluster, status: .live, snapshot: snap3)], settings: settings)
    #expect(coordinator.sessions.count == 2)
    let secondID = coordinator.activeSessions[0].id

    await coordinator.chooseAgent(secondID, agent: .codex, clusters: [ClusterView(config: cluster, status: .live, snapshot: snap3)], settings: settings)

    // Cancel while cluster is stale must NOT run SSH or leave .debugging.
    let runsBeforeStaleCancel = transport.runCount
    await coordinator.cancelRun(secondID, clusters: [ClusterView(config: cluster, status: .stale, snapshot: snap3)])
    #expect(transport.runCount == runsBeforeStaleCancel)
    if case .debugging = coordinator.activeSessions[0].phase {
    } else {
        Issue.record("Stale cancel must preserve .debugging")
    }

    // Cancel while cluster is live executes cancelScript and sets .skipped.
    await coordinator.cancelRun(secondID, clusters: [ClusterView(config: cluster, status: .live, snapshot: snap3)])
    #expect(transport.runCount == runsBeforeStaleCancel + 1)
    if case .skipped = coordinator.sessions[1].phase {
    } else {
        Issue.record("Expected .skipped after live cancelRun, got \(coordinator.sessions[1].phase)")
    }
}

@MainActor
@Test func pollSandboxErrorAndUnfixableAndRestartPreflightRecovery() async throws {
    let (dir, store) = makeTempStore()
    defer { try? FileManager.default.removeItem(at: dir) }

    let cluster = makeCluster(name: "trillium")
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    let clock = MutableClock(t0)
    let mailer = FakeSummaryMailer()

    let sandboxSessionID = UUID()
    let unfixableSessionID = UUID()
    let preflightSessionID = UUID()

    let persisted = PersistedDebugState(
        seenEndedJobIDs: [cluster.id: ["1", "2", "3"]],
        sessions: [
            DebugSession(
                id: sandboxSessionID,
                key: SessionKey(clusterID: cluster.id, canonicalScriptPath: "/project/s1.slurm"),
                clusterName: cluster.name,
                clusterUsername: cluster.username,
                workDir: "/scratch",
                editRoot: "/project",
                phase: .debugging(agent: .codex, round: 1, remoteRoundDir: "/tmp/r1", pid: 101, progress: nil),
                createdAt: t0,
                updatedAt: t0
            ),
            DebugSession(
                id: unfixableSessionID,
                key: SessionKey(clusterID: cluster.id, canonicalScriptPath: "/project/s2.slurm"),
                clusterName: cluster.name,
                clusterUsername: cluster.username,
                workDir: "/scratch",
                editRoot: "/project",
                phase: .debugging(agent: .grokBuild, round: 1, remoteRoundDir: "/tmp/r2", pid: 102, progress: nil),
                createdAt: t0,
                updatedAt: t0
            ),
            DebugSession(
                id: preflightSessionID,
                key: SessionKey(clusterID: cluster.id, canonicalScriptPath: "/project/s3.slurm"),
                clusterName: cluster.name,
                clusterUsername: cluster.username,
                workDir: "/scratch",
                editRoot: "/project",
                phase: .preflightChecking(agent: .codex),
                createdAt: t0,
                updatedAt: t0
            )
        ]
    )
    try store.save(persisted, now: t0)

    let pollPayload = try encodePollResponse([
        (
            sessionID: sandboxSessionID,
            jsonPayload: [
                "state": "failed",
                "round": 1,
                "agent": "codex",
                "error": "Codex workspace-write sandbox was blocked on cluster."
            ]
        ),
        (
            sessionID: unfixableSessionID,
            jsonPayload: [
                "state": "unfixable",
                "round": 1,
                "agent": "grokBuild",
                "verdict": "unfixable",
                "rootCause": "Missing external checkpoint",
                "summary": "Cannot proceed without weights",
                "filesModified": [],
                "verificationNotes": "checked"
            ]
        )
    ])

    let transport = FakeTransport(runHandler: { script, _ in
        if script.contains("@@POLL_ITEM") {
            return pollPayload
        }
        return ""
    })

    let coordinator = AutoDebugCoordinator(
        store: store,
        mailer: mailer,
        transports: { _ in [transport] },
        now: { clock.now }
    )
    // Persisted .preflightChecking recovers cleanly on init to .waitingForClusterLogin.
    #expect(coordinator.sessions[2].phase == .waitingForClusterLogin(selectedAgent: .codex))

    let settings = AppSettings(autoDebugEnabled: true, notificationEmail: "user@example.com")
    let clusterView = ClusterView(config: cluster, status: .live, snapshot: ClusterSnapshot(clusterID: cluster.id, fetchedAt: t0))
    await coordinator.pollActiveRuns(clusters: [clusterView], settings: settings)

    if case .agentUnavailable(let info) = coordinator.sessions[0].phase {
        #expect(info.isSandboxRestriction == true)
        #expect(info.agent == .codex)
    } else {
        Issue.record("Expected .agentUnavailable for sandbox error, got \(coordinator.sessions[0].phase)")
    }

    #expect(coordinator.pendingAgentUnavailableAlert?.sessionID == sandboxSessionID)
    #expect(coordinator.pendingAgentUnavailableAlert?.scriptDisplayName == "s1.slurm")
    #expect(coordinator.pendingAgentUnavailableAlert?.info.agent == .codex)
    #expect(coordinator.pendingAgentUnavailableAlert?.info.isSandboxRestriction == true)

    coordinator.skip(sandboxSessionID)
    #expect(coordinator.pendingAgentUnavailableAlert == nil)

    if case .needsHumanAttention(let reason) = coordinator.sessions[1].phase {
        #expect(reason == "Missing external checkpoint")
    } else {
        Issue.record("Expected .needsHumanAttention for unfixable, got \(coordinator.sessions[1].phase)")
    }
    #expect(mailer.sentCalls.count == 1)
    #expect(mailer.sentCalls[0].subject.contains("s2.slurm"))
}

@MainActor
@Test func roundTwoCompletionSucceedsEvenWhileRoundOneFailureRemainsInSacct() async throws {
    let (dir, store) = makeTempStore()
    defer { try? FileManager.default.removeItem(at: dir) }

    let cluster = makeCluster()
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    let tFix = t0.addingTimeInterval(200)
    let clock = MutableClock(tFix)
    let mailer = FakeSummaryMailer()

    let sessionID = UUID()
    let initialSession = DebugSession(
        id: sessionID,
        key: SessionKey(clusterID: cluster.id, canonicalScriptPath: "/project/repo/train.slurm"),
        clusterName: cluster.name,
        clusterUsername: cluster.username,
        workDir: "/scratch/exp",
        editRoot: "/project/repo",
        currentRound: 1,
        maxRounds: 2,
        phase: .watchingResubmitted,
        attachedTasks: [
            FailedTaskSpec(
                jobID: "123_0",
                jobName: "train",
                rawState: "FAILED",
                exitCode: "1:0",
                submitTime: t0,
                workDir: "/scratch/exp",
                canonicalScriptPath: "/project/repo/train.slurm",
                editRoot: "/project/repo"
            )
        ],
        agentSessionID: "thread-r1",
        resubmittedJobIDs: ["779"],
        fixCompletedAt: tFix,
        scriptModified: false,
        emailState: .sent(tFix),
        createdAt: t0,
        updatedAt: tFix
    )
    try store.save(PersistedDebugState(seenEndedJobIDs: [cluster.id: ["123_0"]], sessions: [initialSession]), now: tFix)

    let inspectRecord = MockJobInspectionRecord(
        jobID: "779",
        submitLine: "sbatch /project/repo/train.slurm",
        submitTime: tFix.addingTimeInterval(5),
        startTime: tFix.addingTimeInterval(10)
    )
    let pollPayload = try encodePollResponse([
        (
            sessionID: sessionID,
            jsonPayload: [
                "state": "fixed",
                "round": 2,
                "agent": "codex",
                "verdict": "fixed",
                "rootCause": "round 2 fix",
                "summary": "resolved",
                "filesModified": ["train.py"],
                "verificationNotes": "ok",
                "scriptModified": false,
                "resubmittedJobIDs": ["881"],
                "agentSessionID": "thread-r1"
            ]
        )
    ])

    let transport = FakeTransport(runHandler: { script, _ in
        if script.contains("@@SCONTROL") {
            return buildMetadataResponse(for: [inspectRecord])
        }
        if script.contains("_slurm_inspect_target") {
            return buildContextResponse(for: [inspectRecord])
        }
        if script.contains("command -v codex") {
            return "@@PREFLIGHT_OK codex\n"
        }
        if script.contains("nohup bash") {
            return "PID=6002\nDIR=/home/tester/.slurm-monitor-agent/sessions/h/round-2\n"
        }
        if script.contains("@@POLL_ITEM") {
            return pollPayload
        }
        return ""
    })

    let coordinator = AutoDebugCoordinator(
        store: store,
        mailer: mailer,
        transports: { _ in [transport] },
        now: { clock.now }
    )
    let settings = AppSettings(autoDebugEnabled: true, maxAutoDebugRounds: 2, notificationEmail: "user@example.com")

    // Round 1's 779 fails -> enters Round 2 and immediately launches Codex, then polls fixed with 881.
    let snapRound1Failed = ClusterSnapshot(
        clusterID: cluster.id,
        fetchedAt: tFix.addingTimeInterval(20),
        ended: [EndedJob(id: "779", name: "train", state: .failed, exitCode: "1:0", endTime: tFix.addingTimeInterval(20), rawState: "FAILED")]
    )
    await coordinator.reconcile(clusters: [ClusterView(config: cluster, status: .live, snapshot: snapRound1Failed)], settings: settings)
    if case .debugging(let agent, let round, _, _, _) = coordinator.sessions[0].phase {
        #expect(agent == .codex)
        #expect(round == 2)
    } else {
        Issue.record("Expected immediate Round 2 .debugging(.codex), got \(coordinator.sessions[0].phase)")
    }

    clock.advance(by: 60)
    await coordinator.pollActiveRuns(clusters: [ClusterView(config: cluster, status: .live, snapshot: snapRound1Failed)], settings: settings)
    #expect(coordinator.sessions[0].phase == .watchingResubmitted)
    #expect(coordinator.sessions[0].resubmittedJobIDs == ["779", "881"])

    // Round 2 job 881 completes while Round 1's failed 779 is STILL in 7-day sacct `snapshot.ended`.
    clock.advance(by: 120)
    let snapRound2Completed = ClusterSnapshot(
        clusterID: cluster.id,
        fetchedAt: clock.now,
        ended: snapRound1Failed.ended + [
            EndedJob(id: "881", name: "train", state: .completed, exitCode: "0:0", endTime: clock.now, rawState: "COMPLETED")
        ]
    )
    await coordinator.reconcile(clusters: [ClusterView(config: cluster, status: .live, snapshot: snapRound2Completed)], settings: settings)

    #expect(coordinator.sessions[0].phase == .completed)
}

@MainActor
@Test func midRunLateOverflowApprovalSkipsReExecutingInitialTasksScript() async throws {
    let (dir, store) = makeTempStore()
    defer { try? FileManager.default.removeItem(at: dir) }

    let cluster = makeCluster()
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    let clock = MutableClock(t0)
    let mailer = FakeSummaryMailer()

    let records: [String: MockJobInspectionRecord] = [
        "123_0": MockJobInspectionRecord(jobID: "123_0", submitLine: "sbatch --array=0-2 /project/repo/train.slurm", submitTime: t0.addingTimeInterval(-30)),
        "123_1": MockJobInspectionRecord(jobID: "123_1", submitLine: "sbatch --array=0-2 /project/repo/train.slurm", submitTime: t0.addingTimeInterval(-30)),
        "123_2": MockJobInspectionRecord(jobID: "123_2", submitLine: "sbatch --array=0-2 /project/repo/train.slurm", submitTime: t0.addingTimeInterval(-30))
    ]
    let pollResponse = LockedValue("")
    let transport = FakeTransport(runHandler: { script, _ in
        if script.contains("@@SCONTROL") {
            return buildMetadataResponse(for: inspectMatches(records: records, script: script))
        }
        if script.contains("_slurm_inspect_target") {
            return buildContextResponse(for: inspectMatches(records: records, script: script))
        }
        if script.contains("command -v codex") {
            return "@@PREFLIGHT_OK codex\n"
        }
        if script.contains("nohup bash") {
            return "PID=7100\nDIR=/home/tester/.slurm-monitor-agent/sessions/h/round-1\n"
        }
        if script.contains("@@POLL_ITEM") {
            return pollResponse.value
        }
        if script.contains("@@BATCH_SUBMIT_START") && !script.contains("mark_approved") {
            return "@@BATCH_SUBMIT_START\n781\n@@BATCH_SUBMIT_END\n"
        }
        return ""
    })

    let coordinator = AutoDebugCoordinator(
        store: store,
        mailer: mailer,
        transports: { _ in [transport] },
        now: { clock.now },
        maxResubmitsPerRound: 2
    )
    let settings = AppSettings(autoDebugEnabled: true, notificationEmail: "user@example.com")

    await coordinator.reconcile(
        clusters: [ClusterView(config: cluster, status: .live, snapshot: ClusterSnapshot(clusterID: cluster.id, fetchedAt: t0))],
        settings: settings
    )

    let snap1 = ClusterSnapshot(
        clusterID: cluster.id,
        fetchedAt: t0,
        ended: [EndedJob(id: "123_0", name: "train", state: .failed, exitCode: "1:0", endTime: t0, rawState: "FAILED")]
    )
    await coordinator.reconcile(clusters: [ClusterView(config: cluster, status: .live, snapshot: snap1)], settings: settings)
    let sessionID = coordinator.sessions[0].id
    if case .debugging = coordinator.sessions[0].phase {
    } else {
        Issue.record("Expected immediate .debugging, got \(coordinator.sessions[0].phase)")
    }

    // 2 late siblings attach mid-run -> total 3 > maxResubmitsPerRound (2).
    clock.advance(by: 15)
    let snap2 = ClusterSnapshot(
        clusterID: cluster.id,
        fetchedAt: clock.now,
        ended: snap1.ended + [
            EndedJob(id: "123_1", name: "train", state: .failed, exitCode: "1:0", endTime: clock.now, rawState: "FAILED"),
            EndedJob(id: "123_2", name: "train", state: .failed, exitCode: "1:0", endTime: clock.now, rawState: "FAILED")
        ]
    )
    await coordinator.reconcile(clusters: [ClusterView(config: cluster, status: .live, snapshot: snap2)], settings: settings)

    pollResponse.value = try encodePollResponse([
        (
            sessionID: sessionID,
            jsonPayload: [
                "state": "fixed",
                "round": 1,
                "agent": "codex",
                "verdict": "fixed",
                "rootCause": "bad arg",
                "summary": "fixed arg",
                "filesModified": ["train.slurm"],
                "verificationNotes": "ok",
                "scriptModified": true,
                "resubmittedJobIDs": ["780"]
            ]
        )
    ])
    clock.advance(by: 20)
    await coordinator.pollActiveRuns(clusters: [ClusterView(config: cluster, status: .live, snapshot: snap2)], settings: settings)

    if case .awaitingBatchApproval = coordinator.sessions[0].phase {
    } else {
        Issue.record("Expected .awaitingBatchApproval when late tasks overflow threshold")
    }
    #expect(coordinator.sessions[0].resubmittedJobIDs == ["780"])
    #expect(mailer.sentCalls.isEmpty)

    let scriptsBeforeApprove = transport.scripts.count
    await coordinator.approveBatchResubmit(sessionID, clusters: [ClusterView(config: cluster, status: .live, snapshot: snap2)], settings: settings)

    let approveScripts = Array(transport.scripts.dropFirst(scriptsBeforeApprove))
    #expect(!approveScripts.contains(where: { $0.contains("mark_approved") || $0.contains("tasks.sh") }))
    #expect(approveScripts.contains(where: { $0.contains("--array=1,2") }))
    #expect(coordinator.sessions[0].phase == .watchingResubmitted)
    #expect(coordinator.sessions[0].resubmittedJobIDs == ["780", "781"])
    #expect(mailer.sentCalls.count == 1)
    #expect(mailer.sentCalls[0].body.contains("780"))
    #expect(mailer.sentCalls[0].body.contains("781"))
}

private final class GateTransport: ClusterTransport, @unchecked Sendable {
    let kind: ConnectionMethodKind = .sharedSSH
    private let lock = NSLock()
    private var _probeGate: AsyncStream<Void>?
    private var probeContinuation: AsyncStream<Void>.Continuation?
    private var probeStarted: AsyncStream<Void>.Continuation?
    private let runHandler: @Sendable (String, TimeInterval) async throws -> String
    private var _scripts: [String] = []

    init(runHandler: @escaping @Sendable (String, TimeInterval) async throws -> String) {
        self.runHandler = runHandler
    }

    var scripts: [String] {
        lock.lock()
        defer { lock.unlock() }
        return _scripts
    }

    @discardableResult
    func armProbeGate() -> AsyncStream<Void> {
        let (gate, release) = AsyncStream<Void>.makeStream()
        let (started, signalStart) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        lock.withLock {
            _probeGate = gate
            probeContinuation = release
            probeStarted = signalStart
        }
        return started
    }

    func releaseProbeGate() {
        let (release, signalStart) = lock.withLock {
            let continuations = (probeContinuation, probeStarted)
            _probeGate = nil
            probeContinuation = nil
            probeStarted = nil
            return continuations
        }
        signalStart?.finish()
        release?.yield()
        release?.finish()
    }

    func probe() async -> TransportState {
        let (gate, signalStart) = lock.withLock { (_probeGate, probeStarted) }
        signalStart?.yield()
        signalStart?.finish()
        if let gate {
            for await _ in gate { break }
        }
        return .usable
    }

    func run(_ script: String, timeout: TimeInterval) async throws -> String {
        lock.withLock { _scripts.append(script) }
        return try await runHandler(script, timeout)
    }
}

@MainActor
@Test func concurrentApproveBatchResubmitAndRevertFixRaceGuards() async throws {
    let (dir, store) = makeTempStore()
    defer { try? FileManager.default.removeItem(at: dir) }

    let cluster = makeCluster()
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    let clock = MutableClock(t0)
    let mailer = FakeSummaryMailer()

    let approveSessionID = UUID()
    let persisted = PersistedDebugState(
        seenEndedJobIDs: [cluster.id: ["1"]],
        sessions: [
            DebugSession(
                id: approveSessionID,
                key: SessionKey(clusterID: cluster.id, canonicalScriptPath: "/project/a.slurm"),
                clusterName: cluster.name,
                clusterUsername: cluster.username,
                workDir: "/scratch",
                editRoot: "/project",
                phase: .awaitingBatchApproval(
                    agent: .codex,
                    round: 1,
                    remoteRoundDir: "/tmp/ra",
                    summary: DebugRoundSummary(round: 1, agent: .codex, verdict: "fixed", rootCause: "bug", summary: "ok", remoteRoundDir: "/tmp/ra")
                ),
                rounds: [
                    DebugRoundSummary(round: 1, agent: .codex, verdict: "fixed", rootCause: "bug", summary: "ok", remoteRoundDir: "/tmp/ra")
                ],
                createdAt: t0,
                updatedAt: t0
            )
        ]
    )
    try store.save(persisted, now: t0)

    let approveTransport = GateTransport(runHandler: { script, _ in
        if script.contains("mark_approved") {
            return "@@BATCH_SUBMIT_START\n950\n@@BATCH_SUBMIT_END\n"
        }
        if script.contains("revert_fix") {
            return "@@REVERT_OK\n"
        }
        return ""
    })

    let coordinator = AutoDebugCoordinator(
        store: store,
        mailer: mailer,
        transports: { _ in [approveTransport] },
        now: { clock.now }
    )
    let settings = AppSettings(autoDebugEnabled: true, notificationEmail: "user@example.com")
    let clusterView = ClusterView(config: cluster, status: .live, snapshot: ClusterSnapshot(clusterID: cluster.id, fetchedAt: t0))

    // Two concurrent approveBatchResubmit calls while probe() is suspended -> only one runs approveBatchScript.
    approveTransport.armProbeGate()
    async let firstApprove: Void = coordinator.approveBatchResubmit(approveSessionID, clusters: [clusterView], settings: settings)
    async let secondApprove: Void = coordinator.approveBatchResubmit(approveSessionID, clusters: [clusterView], settings: settings)
    await Task.yield()
    approveTransport.releaseProbeGate()
    _ = await (firstApprove, secondApprove)

    let approveRuns = approveTransport.scripts.filter { $0.contains("mark_approved") }
    #expect(approveRuns.count == 1)
    #expect(coordinator.sessions[0].phase == .watchingResubmitted)

    // Two concurrent revertFix calls while probe() is suspended -> only one executes revert_fix.
    approveTransport.armProbeGate()
    async let firstRevert: Void = coordinator.revertFix(approveSessionID, clusters: [clusterView])
    async let secondRevert: Void = coordinator.revertFix(approveSessionID, clusters: [clusterView])
    await Task.yield()
    approveTransport.releaseProbeGate()
    _ = await (firstRevert, secondRevert)

    let revertRuns = approveTransport.scripts.filter { $0.contains("revert_fix") }
    #expect(revertRuns.count == 1)
    if case .skipped = coordinator.sessions[0].phase {
    } else {
        Issue.record("Expected .skipped after revertFix")
    }
}

@MainActor
@Test func cancelRunDoesNotOverwriteFixedSessionWhenPollFinishesDuringProbe() async throws {
    let (dir, store) = makeTempStore()
    defer { try? FileManager.default.removeItem(at: dir) }

    let cluster = makeCluster()
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    let clock = MutableClock(t0)
    let mailer = FakeSummaryMailer()
    let sessionID = UUID()

    let session = DebugSession(
        id: sessionID,
        key: SessionKey(clusterID: cluster.id, canonicalScriptPath: "/project/b.slurm"),
        clusterName: cluster.name,
        clusterUsername: cluster.username,
        workDir: "/scratch",
        editRoot: "/project",
        phase: .debugging(agent: .codex, round: 1, remoteRoundDir: "/tmp/rb", pid: 44, progress: nil),
        createdAt: t0,
        updatedAt: t0
    )
    try store.save(PersistedDebugState(seenEndedJobIDs: [cluster.id: ["2"]], sessions: [session]), now: t0)

    let pollPayload = try encodePollResponse([
        (
            sessionID: sessionID,
            jsonPayload: [
                "state": "fixed",
                "round": 1,
                "agent": "codex",
                "verdict": "fixed",
                "rootCause": "bug",
                "summary": "fixed",
                "filesModified": ["b.slurm"],
                "verificationNotes": "ok",
                "scriptModified": true,
                "resubmittedJobIDs": ["990"]
            ]
        )
    ])

    let cancelGate = GateTransport(runHandler: { script, _ in
        script.contains("cancel.requested") ? "@@CANCEL_OK\n" : ""
    })
    let pollTransport = FakeTransport(runHandler: { script, _ in
        script.contains("@@POLL_ITEM") ? pollPayload : ""
    })
    let useCancelGate = LockedValue(true)

    let coordinator = AutoDebugCoordinator(
        store: store,
        mailer: mailer,
        transports: { _ in useCancelGate.value ? [cancelGate] : [pollTransport] },
        now: { clock.now }
    )
    let settings = AppSettings(autoDebugEnabled: true, notificationEmail: "user@example.com")
    let clusterView = ClusterView(config: cluster, status: .live, snapshot: ClusterSnapshot(clusterID: cluster.id, fetchedAt: t0))

    var probeStarted = cancelGate.armProbeGate().makeAsyncIterator()
    async let pendingCancel: Void = coordinator.cancelRun(sessionID, clusters: [clusterView])
    _ = try #require(await probeStarted.next())

    useCancelGate.value = false
    await coordinator.pollActiveRuns(clusters: [clusterView], settings: settings)
    #expect(coordinator.sessions[0].phase == .watchingResubmitted)

    cancelGate.releaseProbeGate()
    await pendingCancel

    #expect(cancelGate.scripts.isEmpty)
    #expect(coordinator.sessions[0].phase == .watchingResubmitted)
}

@MainActor
@Test func staleSnapshotPreservesWatchingResubmittedUntilLiveInspectionRunsRoundTwo() async throws {
    let (dir, store) = makeTempStore()
    defer { try? FileManager.default.removeItem(at: dir) }

    let cluster = makeCluster()
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    let tFix = t0.addingTimeInterval(200)
    let clock = MutableClock(tFix)
    let mailer = FakeSummaryMailer()

    let sessionID = UUID()
    let session = DebugSession(
        id: sessionID,
        key: SessionKey(clusterID: cluster.id, canonicalScriptPath: "/project/repo/train.slurm"),
        clusterName: cluster.name,
        clusterUsername: cluster.username,
        workDir: "/scratch/exp",
        editRoot: "/project/repo",
        currentRound: 1,
        maxRounds: 2,
        phase: .watchingResubmitted,
        attachedTasks: [
            FailedTaskSpec(
                jobID: "123_0",
                jobName: "train",
                rawState: "FAILED",
                exitCode: "1:0",
                submitTime: t0,
                workDir: "/scratch/exp",
                canonicalScriptPath: "/project/repo/train.slurm",
                editRoot: "/project/repo"
            )
        ],
        resubmittedJobIDs: ["779"],
        fixCompletedAt: tFix,
        scriptModified: true,
        emailState: .sent(tFix),
        createdAt: t0,
        updatedAt: tFix
    )
    try store.save(PersistedDebugState(seenEndedJobIDs: [cluster.id: ["123_0"]], sessions: [session]), now: tFix)

    let record = MockJobInspectionRecord(
        jobID: "779",
        submitLine: "sbatch /project/repo/train.slurm",
        submitTime: tFix.addingTimeInterval(5),
        startTime: tFix.addingTimeInterval(10)
    )
    let transport = FakeTransport(runHandler: { script, _ in
        if script.contains("@@SCONTROL") {
            return buildMetadataResponse(for: [record])
        }
        if script.contains("_slurm_inspect_target") {
            return buildContextResponse(for: [record])
        }
        return ""
    })

    let coordinator = AutoDebugCoordinator(
        store: store,
        mailer: mailer,
        transports: { _ in [transport] },
        now: { clock.now }
    )

    // 1. Stale cached snapshot on startup contains FAILED 779 -> must NOT kill `.watchingResubmitted`.
    let failedSnap = ClusterSnapshot(
        clusterID: cluster.id,
        fetchedAt: tFix.addingTimeInterval(30),
        ended: [EndedJob(id: "779", name: "train", state: .failed, exitCode: "1:0", endTime: tFix.addingTimeInterval(30), rawState: "FAILED")]
    )
    await coordinator.reconcile(
        clusters: [ClusterView(config: cluster, status: .stale, snapshot: failedSnap)],
        settings: AppSettings(autoDebugEnabled: false)
    )
    #expect(coordinator.sessions[0].phase == .watchingResubmitted)
    #expect(transport.runCount == 0)

    // 2. Cluster returns .live with autoDebugEnabled == false -> inspects 779 and opens Round 2 prompt without launching.
    await coordinator.reconcile(
        clusters: [ClusterView(config: cluster, status: .live, snapshot: failedSnap)],
        settings: AppSettings(autoDebugEnabled: false)
    )
    #expect(coordinator.sessions[0].currentRound == 2)
    #expect(coordinator.sessions[0].phase == .awaitingUserChoice(deadline: nil, isManual: false))
}

@MainActor
@Test func concurrentReconcileDoesNotDoubleInspectDuringProbe() async {
    let (dir, store) = makeTempStore()
    defer { try? FileManager.default.removeItem(at: dir) }

    let cluster = makeCluster()
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    let clock = MutableClock(t0)
    let mailer = FakeSummaryMailer()
    let record = MockJobInspectionRecord(jobID: "450", submitTime: t0)

    let gateTransport = GateTransport(runHandler: { script, _ in
        if script.contains("@@SCONTROL") {
            return buildMetadataResponse(for: [record])
        }
        if script.contains("_slurm_inspect_target") {
            return buildContextResponse(for: [record])
        }
        return ""
    })

    let coordinator = AutoDebugCoordinator(
        store: store,
        mailer: mailer,
        transports: { _ in [gateTransport] },
        now: { clock.now }
    )
    let settings = AppSettings(autoDebugEnabled: false)
    await coordinator.reconcile(
        clusters: [ClusterView(config: cluster, status: .live, snapshot: ClusterSnapshot(clusterID: cluster.id, fetchedAt: t0))],
        settings: settings
    )

    let snap = ClusterSnapshot(
        clusterID: cluster.id,
        fetchedAt: t0.addingTimeInterval(10),
        ended: [EndedJob(id: "450", name: "train", state: .failed, exitCode: "1:0", endTime: t0.addingTimeInterval(10), rawState: "FAILED")]
    )
    gateTransport.armProbeGate()
    async let firstReconcile: Void = coordinator.reconcile(clusters: [ClusterView(config: cluster, status: .live, snapshot: snap)], settings: settings)
    async let secondReconcile: Void = coordinator.reconcile(clusters: [ClusterView(config: cluster, status: .live, snapshot: snap)], settings: settings)
    await Task.yield()
    gateTransport.releaseProbeGate()
    _ = await (firstReconcile, secondReconcile)

    let metadataCalls = gateTransport.scripts.filter { $0.contains("@@SCONTROL") }
    #expect(metadataCalls.count == 1)
    #expect(coordinator.sessions.count == 1)
}

@MainActor
@Test func roundTwoAwaitingBatchApprovalAfterRoundOnePartialCompletionExecutesApproveScript() async throws {
    let (dir, store) = makeTempStore()
    defer { try? FileManager.default.removeItem(at: dir) }

    let cluster = makeCluster()
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    let tFix = t0.addingTimeInterval(200)
    let clock = MutableClock(tFix)
    let mailer = FakeSummaryMailer()

    let sessionID = UUID()
    let initialSession = DebugSession(
        id: sessionID,
        key: SessionKey(clusterID: cluster.id, canonicalScriptPath: "/project/repo/train.slurm"),
        clusterName: cluster.name,
        clusterUsername: cluster.username,
        workDir: "/scratch/exp",
        editRoot: "/project/repo",
        currentRound: 1,
        maxRounds: 2,
        phase: .watchingResubmitted,
        attachedTasks: [
            FailedTaskSpec(
                jobID: "123_0",
                jobName: "train",
                rawState: "FAILED",
                exitCode: "1:0",
                submitTime: t0,
                workDir: "/scratch/exp",
                canonicalScriptPath: "/project/repo/train.slurm",
                editRoot: "/project/repo"
            )
        ],
        agentSessionID: "thread-r1",
        resubmittedJobIDs: ["779_0", "779_1"],
        fixCompletedAt: tFix,
        scriptModified: false,
        rounds: [
            DebugRoundSummary(
                round: 1,
                agent: .codex,
                verdict: "fixed",
                rootCause: "r1 fix",
                summary: "fixed",
                remoteRoundDir: "/tmp/r1",
                completedAt: tFix,
                resubmittedJobIDs: ["779_0", "779_1"]
            )
        ],
        emailState: .sent(tFix),
        createdAt: t0,
        updatedAt: tFix
    )
    try store.save(PersistedDebugState(seenEndedJobIDs: [cluster.id: ["123_0"]], sessions: [initialSession]), now: tFix)

    let inspectRecord = MockJobInspectionRecord(
        jobID: "779_1",
        submitLine: "sbatch /project/repo/train.slurm",
        submitTime: tFix.addingTimeInterval(5),
        startTime: tFix.addingTimeInterval(10)
    )
    let round2ApprovalPoll = try encodePollResponse([
        (
            sessionID: sessionID,
            jsonPayload: [
                "state": "awaiting_batch_approval",
                "round": 2,
                "agent": "codex",
                "verdict": "fixed",
                "rootCause": "round 2 fix",
                "summary": "fixed >50 tasks",
                "filesModified": ["train.py"],
                "verificationNotes": "ok",
                "scriptModified": false,
                "agentSessionID": "thread-r1"
            ]
        )
    ])

    let transport = FakeTransport(runHandler: { script, _ in
        if script.contains("@@SCONTROL") {
            return buildMetadataResponse(for: [inspectRecord])
        }
        if script.contains("_slurm_inspect_target") {
            return buildContextResponse(for: [inspectRecord])
        }
        if script.contains("command -v codex") {
            return "@@PREFLIGHT_OK codex\n"
        }
        if script.contains("nohup bash") {
            return "PID=7200\nDIR=/home/tester/.slurm-monitor-agent/sessions/h/round-2\n"
        }
        if script.contains("@@POLL_ITEM") {
            return round2ApprovalPoll
        }
        if script.contains("mark_approved") {
            return "@@BATCH_SUBMIT_START\n881\n@@BATCH_SUBMIT_END\n"
        }
        return ""
    })

    let coordinator = AutoDebugCoordinator(
        store: store,
        mailer: mailer,
        transports: { _ in [transport] },
        now: { clock.now }
    )
    let settings = AppSettings(autoDebugEnabled: true, maxAutoDebugRounds: 2, notificationEmail: "user@example.com")

    // Round 1 submits 779_0 (COMPLETED) and 779_1 (FAILED).
    let snapRound1Partial = ClusterSnapshot(
        clusterID: cluster.id,
        fetchedAt: tFix.addingTimeInterval(20),
        ended: [
            EndedJob(id: "779_0", name: "train", state: .completed, exitCode: "0:0", endTime: tFix.addingTimeInterval(15), rawState: "COMPLETED"),
            EndedJob(id: "779_1", name: "train", state: .failed, exitCode: "1:0", endTime: tFix.addingTimeInterval(20), rawState: "FAILED")
        ]
    )
    await coordinator.reconcile(clusters: [ClusterView(config: cluster, status: .live, snapshot: snapRound1Partial)], settings: settings)
    #expect(coordinator.sessions[0].currentRound == 2)
    if case .debugging(let agent, let round, _, _, _) = coordinator.sessions[0].phase {
        #expect(agent == .codex)
        #expect(round == 2)
    } else {
        Issue.record("Expected immediate Round 2 .debugging(.codex), got \(coordinator.sessions[0].phase)")
    }

    clock.advance(by: 30)
    await coordinator.pollActiveRuns(clusters: [ClusterView(config: cluster, status: .live, snapshot: snapRound1Partial)], settings: settings)
    if case .awaitingBatchApproval = coordinator.sessions[0].phase {
    } else {
        Issue.record("Expected Round 2 .awaitingBatchApproval, got \(coordinator.sessions[0].phase)")
    }

    // Reload from persisted store to verify zero reliance on in-memory heuristics across restart.
    let reloaded = AutoDebugCoordinator(
        store: store,
        mailer: mailer,
        transports: { _ in [transport] },
        now: { clock.now }
    )

    let scriptsBeforeApprove = transport.scripts.count
    await reloaded.approveBatchResubmit(
        sessionID,
        clusters: [ClusterView(config: cluster, status: .live, snapshot: snapRound1Partial)],
        settings: settings
    )

    let approveScripts = Array(transport.scripts.dropFirst(scriptsBeforeApprove))
    #expect(approveScripts.contains(where: { $0.contains("mark_approved") }))
    #expect(reloaded.sessions[0].phase == .watchingResubmitted)
    #expect(reloaded.sessions[0].resubmittedJobIDs == ["779_0", "779_1", "881"])
    #expect(reloaded.sessions[0].rounds.last(where: { $0.round == 2 })?.resubmittedJobIDs == ["881"])

    // Reconcile while 779_0 COMPLETED and 779_1 FAILED remain in sacct, with 881 still active -> stays .watchingResubmitted.
    let snapRound2Running = ClusterSnapshot(
        clusterID: cluster.id,
        fetchedAt: clock.now.addingTimeInterval(10),
        active: [ActiveJob(id: "881", name: "train", state: .running, partition: "g", account: "a", reasonOrNodes: "n1")],
        ended: snapRound1Partial.ended
    )
    await reloaded.reconcile(clusters: [ClusterView(config: cluster, status: .live, snapshot: snapRound2Running)], settings: settings)
    #expect(reloaded.sessions[0].phase == .watchingResubmitted)

    // Once 881 finishes COMPLETED -> transitions to .completed.
    let snapRound2Done = ClusterSnapshot(
        clusterID: cluster.id,
        fetchedAt: clock.now.addingTimeInterval(60),
        ended: snapRound1Partial.ended + [
            EndedJob(id: "881", name: "train", state: .completed, exitCode: "0:0", endTime: clock.now.addingTimeInterval(60), rawState: "COMPLETED")
        ]
    )
    await reloaded.reconcile(clusters: [ClusterView(config: cluster, status: .live, snapshot: snapRound2Done)], settings: settings)
    #expect(reloaded.sessions[0].phase == .completed)
}

@MainActor
@Test func revertFixDoesNotRunWhenSessionMovesToSkippedDuringProbe() async throws {
    let (dir, store) = makeTempStore()
    defer { try? FileManager.default.removeItem(at: dir) }

    let cluster = makeCluster()
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    let clock = MutableClock(t0)
    let mailer = FakeSummaryMailer()
    let sessionID = UUID()

    let session = DebugSession(
        id: sessionID,
        key: SessionKey(clusterID: cluster.id, canonicalScriptPath: "/project/r.slurm"),
        clusterName: cluster.name,
        clusterUsername: cluster.username,
        workDir: "/scratch",
        editRoot: "/project",
        phase: .watchingResubmitted,
        resubmittedJobIDs: ["500"],
        rounds: [
            DebugRoundSummary(round: 1, agent: .codex, verdict: "fixed", rootCause: "bug", summary: "ok", remoteRoundDir: "/tmp/rr", resubmittedJobIDs: ["500"])
        ],
        createdAt: t0,
        updatedAt: t0
    )
    try store.save(PersistedDebugState(seenEndedJobIDs: [cluster.id: ["1"]], sessions: [session]), now: t0)

    let gateTransport = GateTransport(runHandler: { script, _ in
        script.contains("revert_fix") ? "@@REVERT_OK\n" : ""
    })
    let coordinator = AutoDebugCoordinator(
        store: store,
        mailer: mailer,
        transports: { _ in [gateTransport] },
        now: { clock.now }
    )
    let clusterView = ClusterView(config: cluster, status: .live, snapshot: ClusterSnapshot(clusterID: cluster.id, fetchedAt: t0))

    gateTransport.armProbeGate()
    async let pendingRevert: Void = coordinator.revertFix(sessionID, clusters: [clusterView])
    await Task.yield()

    coordinator.skip(sessionID)
    gateTransport.releaseProbeGate()
    await pendingRevert

    #expect(gateTransport.scripts.isEmpty)
    if case .skipped(let reason) = coordinator.sessions[0].phase {
        #expect(reason == "Skipped by user")
    } else {
        Issue.record("Expected .skipped by user, got \(coordinator.sessions[0].phase)")
    }
}

@MainActor
@Test func largeSnapshotOverThousandEndedJobsDoesNotReTriggerInspect() async throws {
    let (dir, store) = makeTempStore()
    defer { try? FileManager.default.removeItem(at: dir) }

    let cluster = makeCluster()
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    let clock = MutableClock(t0)
    let mailer = FakeSummaryMailer()
    let transport = FakeTransport(runHandler: { _, _ in "" })

    var endedJobs: [EndedJob] = (1...1_199).map { idx in
        EndedJob(
            id: "\(idx)",
            name: "ok_\(idx)",
            state: .completed,
            exitCode: "0:0",
            endTime: t0.addingTimeInterval(TimeInterval(-idx)),
            rawState: "COMPLETED"
        )
    }
    endedJobs.append(
        EndedJob(
            id: "1200",
            name: "old_fail",
            state: .failed,
            exitCode: "1:0",
            endTime: t0.addingTimeInterval(-1_200),
            rawState: "FAILED"
        )
    )

    let coordinator = AutoDebugCoordinator(
        store: store,
        mailer: mailer,
        transports: { _ in [transport] },
        now: { clock.now }
    )
    let settings = AppSettings(autoDebugEnabled: true)
    let snapshot = ClusterSnapshot(clusterID: cluster.id, fetchedAt: t0, ended: endedJobs)
    let liveView = ClusterView(config: cluster, status: .live, snapshot: snapshot)

    // Initial baseline seed + 3 subsequent refreshes with 1,200 ended jobs.
    await coordinator.reconcile(clusters: [liveView], settings: settings)
    for step in 1...3 {
        clock.advance(by: 60)
        let refreshedSnap = ClusterSnapshot(clusterID: cluster.id, fetchedAt: clock.now, ended: endedJobs)
        await coordinator.reconcile(
            clusters: [ClusterView(config: cluster, status: .live, snapshot: refreshedSnap)],
            settings: settings
        )
        _ = step
    }

    let persisted = try store.load()
    #expect(persisted.seenEndedJobIDs[cluster.id]?.count == 1_200)
    #expect(persisted.seenEndedJobIDs[cluster.id]?.contains("1") == true)
    #expect(persisted.seenEndedJobIDs[cluster.id]?.contains("1200") == true)
    #expect(transport.runCount == 0)
    #expect(coordinator.sessions.isEmpty)
}

@MainActor
@Test func crossAgentGrokRoundOneToCodexRoundTwoStartsFreshWhileSameAgentResumes() async throws {
    let (dir, store) = makeTempStore()
    defer { try? FileManager.default.removeItem(at: dir) }

    let cluster = makeCluster()
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    let clock = MutableClock(t0)
    let mailer = FakeSummaryMailer()

    let inspectRecords: [String: MockJobInspectionRecord] = [
        "100": MockJobInspectionRecord(jobID: "100", submitTime: t0),
        "200": MockJobInspectionRecord(jobID: "200", submitTime: t0.addingTimeInterval(30)),
        "300": MockJobInspectionRecord(jobID: "300", canonicalScriptPath: "/project/repo/same.slurm", submitTime: t0),
        "400": MockJobInspectionRecord(jobID: "400", canonicalScriptPath: "/project/repo/same.slurm", submitTime: t0.addingTimeInterval(30))
    ]
    let nextPollPayload = LockedValue("")
    let transport = FakeTransport(runHandler: { script, _ in
        if script.contains("@@SCONTROL") {
            return buildMetadataResponse(for: inspectMatches(records: inspectRecords, script: script))
        }
        if script.contains("_slurm_inspect_target") {
            return buildContextResponse(for: inspectMatches(records: inspectRecords, script: script))
        }
        if script.contains("command -v grok") {
            return "@@PREFLIGHT_OK grok\n"
        }
        if script.contains("command -v codex") {
            return "@@PREFLIGHT_OK codex\n"
        }
        if script.contains("nohup bash") {
            return "PID=5100\nDIR=/home/tester/.slurm-monitor-agent/sessions/h/round-x\n"
        }
        if script.contains("@@POLL_ITEM") {
            return nextPollPayload.value
        }
        return ""
    })

    let coordinator = AutoDebugCoordinator(
        store: store,
        mailer: mailer,
        transports: { _ in [transport] },
        now: { clock.now }
    )
    let settings = AppSettings(autoDebugEnabled: false, maxAutoDebugRounds: 2, notificationEmail: "user@example.com")

    // Baseline seed
    await coordinator.reconcile(
        clusters: [ClusterView(config: cluster, status: .live, snapshot: ClusterSnapshot(clusterID: cluster.id, fetchedAt: t0))],
        settings: settings
    )

    // Scenario A: Round 1 .grokBuild ("smon-r1") -> 200 fails -> Round 2 .codex must use `codex exec` (not resume).
    let snapA1 = ClusterSnapshot(
        clusterID: cluster.id,
        fetchedAt: t0.addingTimeInterval(5),
        ended: [EndedJob(id: "100", name: "train", state: .failed, exitCode: "1:0", endTime: t0.addingTimeInterval(5), rawState: "FAILED")]
    )
    await coordinator.reconcile(clusters: [ClusterView(config: cluster, status: .live, snapshot: snapA1)], settings: settings)
    let sessionAID = coordinator.sessions[0].id
    await coordinator.chooseAgent(sessionAID, agent: .grokBuild, clusters: [ClusterView(config: cluster, status: .live, snapshot: snapA1)], settings: settings)

    nextPollPayload.value = try encodePollResponse([
        (
            sessionID: sessionAID,
            jsonPayload: [
                "state": "fixed",
                "round": 1,
                "agent": "grokBuild",
                "verdict": "fixed",
                "rootCause": "grok r1",
                "summary": "fixed",
                "filesModified": ["train.py"],
                "verificationNotes": "ok",
                "scriptModified": false,
                "resubmittedJobIDs": ["200"],
                "agentSessionID": "smon-grok-r1"
            ]
        )
    ])
    clock.advance(by: 20)
    await coordinator.pollActiveRuns(clusters: [ClusterView(config: cluster, status: .live, snapshot: snapA1)], settings: settings)
    #expect(coordinator.sessions[0].agentSessionID(for: .grokBuild) == "smon-grok-r1")
    #expect(coordinator.sessions[0].agentSessionID(for: .codex) == nil)

    clock.advance(by: 15)
    let snapA2 = ClusterSnapshot(
        clusterID: cluster.id,
        fetchedAt: clock.now,
        ended: snapA1.ended + [EndedJob(id: "200", name: "train", state: .failed, exitCode: "1:0", endTime: clock.now, rawState: "FAILED")]
    )
    await coordinator.reconcile(clusters: [ClusterView(config: cluster, status: .live, snapshot: snapA2)], settings: settings)
    #expect(coordinator.sessions[0].currentRound == 2)

    let scriptsBeforeCodexR2 = transport.scripts.count
    await coordinator.chooseAgent(sessionAID, agent: .codex, clusters: [ClusterView(config: cluster, status: .live, snapshot: snapA2)], settings: settings)
    let codexR2Launch = try #require(
        Array(transport.scripts.dropFirst(scriptsBeforeCodexR2)).first(where: { $0.contains("nohup bash") })
    )
    #expect(codexR2Launch.contains("codex exec -C"))
    #expect(!codexR2Launch.contains("codex exec resume"))
    #expect(!codexR2Launch.contains("'smon-grok-r1'"))
    #expect(!codexR2Launch.contains("\"codex\":\"smon-grok-r1\""))

    nextPollPayload.value = try encodePollResponse([
        (
            sessionID: sessionAID,
            jsonPayload: [
                "state": "fixed",
                "round": 2,
                "agent": "codex",
                "verdict": "fixed",
                "rootCause": "codex r2",
                "summary": "fixed",
                "filesModified": ["train.py"],
                "verificationNotes": "ok",
                "scriptModified": false,
                "resubmittedJobIDs": ["201"],
                "agentSessionID": "thread-codex-r2"
            ]
        )
    ])
    clock.advance(by: 20)
    await coordinator.pollActiveRuns(clusters: [ClusterView(config: cluster, status: .live, snapshot: snapA2)], settings: settings)
    #expect(coordinator.sessions[0].phase == .watchingResubmitted)
    #expect(coordinator.sessions[0].agentSessionID(for: .codex) == "thread-codex-r2")
    #expect(coordinator.sessions[0].agentSessionID(for: .grokBuild) == "smon-grok-r1")

    // Scenario B: Round 1 .codex ("thread-123") -> 400 fails -> Round 2 .codex STILL uses `codex exec resume 'thread-123'`.
    let snapB1 = ClusterSnapshot(
        clusterID: cluster.id,
        fetchedAt: clock.now.addingTimeInterval(5),
        ended: snapA2.ended + [EndedJob(id: "300", name: "same", state: .failed, exitCode: "1:0", endTime: clock.now.addingTimeInterval(5), rawState: "FAILED")]
    )
    await coordinator.reconcile(clusters: [ClusterView(config: cluster, status: .live, snapshot: snapB1)], settings: settings)
    let sessionBID = try #require(coordinator.sessions.first(where: { $0.key.canonicalScriptPath == "/project/repo/same.slurm" })?.id)
    await coordinator.chooseAgent(sessionBID, agent: .codex, clusters: [ClusterView(config: cluster, status: .live, snapshot: snapB1)], settings: settings)

    nextPollPayload.value = try encodePollResponse([
        (
            sessionID: sessionBID,
            jsonPayload: [
                "state": "fixed",
                "round": 1,
                "agent": "codex",
                "verdict": "fixed",
                "rootCause": "r1",
                "summary": "fixed",
                "filesModified": ["same.slurm"],
                "verificationNotes": "ok",
                "scriptModified": false,
                "resubmittedJobIDs": ["400"],
                "agentSessionID": "thread-123"
            ]
        )
    ])
    clock.advance(by: 20)
    await coordinator.pollActiveRuns(clusters: [ClusterView(config: cluster, status: .live, snapshot: snapB1)], settings: settings)

    clock.advance(by: 15)
    let snapB2 = ClusterSnapshot(
        clusterID: cluster.id,
        fetchedAt: clock.now,
        ended: snapB1.ended + [EndedJob(id: "400", name: "same", state: .failed, exitCode: "1:0", endTime: clock.now, rawState: "FAILED")]
    )
    await coordinator.reconcile(clusters: [ClusterView(config: cluster, status: .live, snapshot: snapB2)], settings: settings)

    let scriptsBeforeSameAgentR2 = transport.scripts.count
    await coordinator.chooseAgent(sessionBID, agent: .codex, clusters: [ClusterView(config: cluster, status: .live, snapshot: snapB2)], settings: settings)
    let sameAgentLaunch = try #require(
        Array(transport.scripts.dropFirst(scriptsBeforeSameAgentR2)).first(where: { $0.contains("nohup bash") })
    )
    #expect(sameAgentLaunch.contains("codex exec resume 'thread-123'"))
}

@MainActor
@Test func cancelRunDuringInFlightLaunchScriptCancelsOrphanedRemoteRunner() async throws {
    let (dir, store) = makeTempStore()
    defer { try? FileManager.default.removeItem(at: dir) }

    let cluster = makeCluster()
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    let clock = MutableClock(t0)
    let mailer = FakeSummaryMailer()
    let sessionID = UUID()

    let session = DebugSession(
        id: sessionID,
        key: SessionKey(clusterID: cluster.id, canonicalScriptPath: "/project/c.slurm"),
        clusterName: cluster.name,
        clusterUsername: cluster.username,
        workDir: "/scratch",
        editRoot: "/project",
        phase: .awaitingUserChoice(deadline: nil, isManual: true),
        createdAt: t0,
        updatedAt: t0
    )
    try store.save(PersistedDebugState(seenEndedJobIDs: [cluster.id: ["1"]], sessions: [session]), now: t0)

    let (launchEnteredStream, launchEnteredCont) = AsyncStream<Void>.makeStream()
    let (launchGateStream, launchGateCont) = AsyncStream<Void>.makeStream()
    let remoteRoundDir = "/home/tester/.slurm-monitor-agent/sessions/hash-c/round-1"

    let transport = FakeTransport(runHandler: { script, _ in
        if script.contains("command -v codex") {
            return "@@PREFLIGHT_OK codex\n"
        }
        if script.contains("nohup bash") {
            launchEnteredCont.yield()
            launchEnteredCont.finish()
            for await _ in launchGateStream { break }
            return "PID=4321\nDIR=\(remoteRoundDir)\n"
        }
        if script.contains("cancel.requested") {
            return "@@CANCEL_OK\n"
        }
        return ""
    })

    let coordinator = AutoDebugCoordinator(
        store: store,
        mailer: mailer,
        transports: { _ in [transport] },
        now: { clock.now }
    )
    let clusterView = ClusterView(config: cluster, status: .live, snapshot: ClusterSnapshot(clusterID: cluster.id, fetchedAt: t0))
    let settings = AppSettings(autoDebugEnabled: false)

    let chooseTask = Task { @MainActor in
        await coordinator.chooseAgent(sessionID, agent: .codex, clusters: [clusterView], settings: settings)
    }
    for await _ in launchEnteredStream { break }

    if case .preflightChecking(let agent) = coordinator.sessions[0].phase {
        #expect(agent == .codex)
    } else {
        Issue.record("Expected .preflightChecking while launchScript is in flight")
    }

    await coordinator.cancelRun(sessionID, clusters: [clusterView])
    if case .skipped(let reason) = coordinator.sessions[0].phase {
        #expect(reason == "Cancelled by user")
    } else {
        Issue.record("Expected .skipped immediately after cancelRun, got \(coordinator.sessions[0].phase)")
    }

    launchGateCont.yield()
    launchGateCont.finish()
    await chooseTask.value

    #expect(transport.scripts.contains(where: { $0.contains("cancel.requested") && $0.contains(remoteRoundDir) }))
    if case .skipped(let reason) = coordinator.sessions[0].phase {
        #expect(reason == "Cancelled by user")
    } else {
        Issue.record("Expected session to stay .skipped, got \(coordinator.sessions[0].phase)")
    }
}

@MainActor
@Test func disablingAutoDebugClearsAutomaticCountdownAndPreventsAutoLaunch() async throws {
    let (dir, store) = makeTempStore()
    defer { try? FileManager.default.removeItem(at: dir) }

    let cluster = makeCluster()
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    let clock = MutableClock(t0)
    let mailer = FakeSummaryMailer()
    let sessionID = UUID()

    let session = DebugSession(
        id: sessionID,
        key: SessionKey(clusterID: cluster.id, canonicalScriptPath: "/project/train.slurm"),
        clusterName: cluster.name,
        clusterUsername: cluster.username,
        workDir: "/scratch",
        editRoot: "/project",
        phase: .awaitingUserChoice(deadline: t0.addingTimeInterval(180), isManual: false),
        createdAt: t0,
        updatedAt: t0
    )
    try store.save(PersistedDebugState(seenEndedJobIDs: [cluster.id: ["1"]], sessions: [session]), now: t0)

    let transport = FakeTransport(runHandler: { _, _ in "" })
    let coordinator = AutoDebugCoordinator(
        store: store,
        mailer: mailer,
        transports: { _ in [transport] },
        now: { clock.now }
    )
    let clusterView = ClusterView(config: cluster, status: .live, snapshot: ClusterSnapshot(clusterID: cluster.id, fetchedAt: t0))

    // Persisted legacy deadline is stripped immediately on init and stays non-auto-launching across reconcile/tick.
    #expect(coordinator.hasPendingCountdowns == false)
    #expect(coordinator.sessions[0].phase == .awaitingUserChoice(deadline: nil, isManual: false))

    clock.advance(by: 200)
    await coordinator.reconcile(clusters: [clusterView], settings: AppSettings(autoDebugEnabled: false))
    await coordinator.tick(clusters: [clusterView], settings: AppSettings(autoDebugEnabled: false))

    #expect(transport.runCount == 0)
    #expect(coordinator.hasPendingCountdowns == false)
    #expect(coordinator.sessions[0].phase == .awaitingUserChoice(deadline: nil, isManual: false))
}

@MainActor
@Test func reloadedCoordinatorPreservesLaunchedTaskIDsAndResubmitsLatePreFixSibling() async throws {
    let (dir, store) = makeTempStore()
    defer { try? FileManager.default.removeItem(at: dir) }

    let cluster = makeCluster()
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    let clock = MutableClock(t0)
    let mailer = FakeSummaryMailer()

    let records: [String: MockJobInspectionRecord] = [
        "100_0": MockJobInspectionRecord(jobID: "100_0", submitLine: "sbatch --array=0-1 /project/repo/train.slurm", submitTime: t0.addingTimeInterval(-60)),
        "100_1": MockJobInspectionRecord(jobID: "100_1", submitLine: "sbatch --array=0-1 /project/repo/train.slurm", submitTime: t0.addingTimeInterval(-60))
    ]
    let pollResponse = LockedValue("")
    let transport = FakeTransport(runHandler: { script, _ in
        if script.contains("@@SCONTROL") {
            return buildMetadataResponse(for: inspectMatches(records: records, script: script))
        }
        if script.contains("_slurm_inspect_target") {
            return buildContextResponse(for: inspectMatches(records: records, script: script))
        }
        if script.contains("command -v codex") {
            return "@@PREFLIGHT_OK codex\n"
        }
        if script.contains("nohup bash") {
            return "PID=6200\nDIR=/home/tester/.slurm-monitor-agent/sessions/h/round-1\n"
        }
        if script.contains("@@POLL_ITEM") {
            return pollResponse.value
        }
        if script.contains("@@BATCH_SUBMIT_START") {
            return "@@BATCH_SUBMIT_START\n201\n@@BATCH_SUBMIT_END\n"
        }
        return ""
    })

    let coordinator = AutoDebugCoordinator(
        store: store,
        mailer: mailer,
        transports: { _ in [transport] },
        now: { clock.now }
    )
    let settings = AppSettings(autoDebugEnabled: true, notificationEmail: "user@example.com")

    await coordinator.reconcile(
        clusters: [ClusterView(config: cluster, status: .live, snapshot: ClusterSnapshot(clusterID: cluster.id, fetchedAt: t0))],
        settings: settings
    )

    // 1. Fail 100_0 -> immediately launches Round 1 cleanly.
    let snap1 = ClusterSnapshot(
        clusterID: cluster.id,
        fetchedAt: t0.addingTimeInterval(5),
        ended: [EndedJob(id: "100_0", name: "train", state: .failed, exitCode: "1:0", endTime: t0.addingTimeInterval(5), rawState: "FAILED")]
    )
    await coordinator.reconcile(clusters: [ClusterView(config: cluster, status: .live, snapshot: snap1)], settings: settings)
    let sessionID = coordinator.sessions[0].id
    #expect(coordinator.sessions[0].launchedTaskIDs == ["100_0"])

    // 2. Simulate app restart by reloading fresh coordinator from DebugSessionStore.
    let reloaded = AutoDebugCoordinator(
        store: store,
        mailer: mailer,
        transports: { _ in [transport] },
        now: { clock.now }
    )
    #expect(reloaded.sessions[0].launchedTaskIDs == ["100_0"])

    // 3. Pre-fix sibling 100_1 attaches while .debugging on the reloaded coordinator.
    clock.advance(by: 15)
    let snap2 = ClusterSnapshot(
        clusterID: cluster.id,
        fetchedAt: clock.now,
        ended: snap1.ended + [EndedJob(id: "100_1", name: "train", state: .failed, exitCode: "1:0", endTime: clock.now, rawState: "FAILED")]
    )
    await reloaded.reconcile(clusters: [ClusterView(config: cluster, status: .live, snapshot: snap2)], settings: settings)
    #expect(reloaded.sessions[0].attachedTasks.map(\.jobID) == ["100_0", "100_1"])

    // 4. Poll .fixed -> 100_1 must be submitted via submitCommandsScript even after restart.
    pollResponse.value = try encodePollResponse([
        (
            sessionID: sessionID,
            jsonPayload: [
                "state": "fixed",
                "round": 1,
                "agent": "codex",
                "verdict": "fixed",
                "rootCause": "fixed",
                "summary": "fixed",
                "filesModified": ["train.py"],
                "verificationNotes": "ok",
                "scriptModified": false,
                "resubmittedJobIDs": ["200"]
            ]
        )
    ])
    clock.advance(by: 20)
    await reloaded.pollActiveRuns(clusters: [ClusterView(config: cluster, status: .live, snapshot: snap2)], settings: settings)

    #expect(transport.scripts.contains(where: { $0.contains("@@BATCH_SUBMIT_START") && $0.contains("--array=1") }))
    #expect(reloaded.sessions[0].resubmittedJobIDs == ["200", "201"])
    #expect(reloaded.sessions[0].resubmittedSourceJobIDs == ["100_0", "100_1"])
    #expect(reloaded.sessions[0].phase == .watchingResubmitted)
}

@MainActor
@Test func slowRoundOneEmailDoesNotOverwriteRoundTwoPendingStateAndResendUsesNeedsAttentionLabel() async throws {
    let (dir, store) = makeTempStore()
    defer { try? FileManager.default.removeItem(at: dir) }

    let cluster = makeCluster()
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    let clock = MutableClock(t0)
    let mailer = FakeSummaryMailer()
    let sessionID = UUID()

    let session = DebugSession(
        id: sessionID,
        key: SessionKey(clusterID: cluster.id, canonicalScriptPath: "/project/repo/train.slurm"),
        clusterName: cluster.name,
        clusterUsername: cluster.username,
        workDir: "/scratch/exp",
        editRoot: "/project/repo",
        currentRound: 1,
        maxRounds: 2,
        phase: .debugging(agent: .codex, round: 1, remoteRoundDir: "/tmp/r1", pid: 77, progress: nil),
        attachedTasks: [
            FailedTaskSpec(
                jobID: "100",
                jobName: "train",
                rawState: "FAILED",
                exitCode: "1:0",
                submitTime: t0,
                workDir: "/scratch/exp",
                canonicalScriptPath: "/project/repo/train.slurm",
                editRoot: "/project/repo"
            )
        ],
        launchedTaskIDs: ["100"],
        createdAt: t0,
        updatedAt: t0
    )
    try store.save(PersistedDebugState(seenEndedJobIDs: [cluster.id: ["100"]], sessions: [session]), now: t0)

    let inspectRecord = MockJobInspectionRecord(
        jobID: "200",
        submitLine: "sbatch /project/repo/train.slurm",
        submitTime: t0.addingTimeInterval(25),
        startTime: t0.addingTimeInterval(30)
    )
    let pollResponse = LockedValue(try encodePollResponse([
        (
            sessionID: sessionID,
            jsonPayload: [
                "state": "fixed",
                "round": 1,
                "agent": "codex",
                "verdict": "fixed",
                "rootCause": "r1",
                "summary": "r1 fixed",
                "filesModified": ["train.py"],
                "verificationNotes": "ok",
                "scriptModified": false,
                "resubmittedJobIDs": ["200"],
                "agentSessionID": "thread-1"
            ]
        )
    ]))

    let transport = FakeTransport(runHandler: { script, _ in
        if script.contains("@@SCONTROL") {
            return buildMetadataResponse(for: [inspectRecord])
        }
        if script.contains("_slurm_inspect_target") {
            return buildContextResponse(for: [inspectRecord])
        }
        if script.contains("command -v codex") {
            return "@@PREFLIGHT_OK codex\n"
        }
        if script.contains("nohup bash") {
            return "PID=88\nDIR=/tmp/r2\n"
        }
        if script.contains("@@POLL_ITEM") {
            return pollResponse.value
        }
        return ""
    })

    let coordinator = AutoDebugCoordinator(
        store: store,
        mailer: mailer,
        transports: { _ in [transport] },
        now: { clock.now }
    )
    let settings = AppSettings(autoDebugEnabled: true, maxAutoDebugRounds: 2, notificationEmail: "user@example.com")
    let snap1 = ClusterSnapshot(clusterID: cluster.id, fetchedAt: t0, ended: [])

    // 1. Arm mail gate so Round 1 mail suspends in flight during pollActiveRuns.
    let mailEntered = mailer.armSendGate()
    clock.set(t0.addingTimeInterval(20))
    let pollTask = Task { @MainActor in
        await coordinator.pollActiveRuns(clusters: [ClusterView(config: cluster, status: .live, snapshot: snap1)], settings: settings)
    }
    for await _ in mailEntered { break }

    // 2. While Round 1 email is still in flight, resubmitted job 200 fails -> transitions into Round 2 (.pending).
    clock.set(t0.addingTimeInterval(40))
    let snap2 = ClusterSnapshot(
        clusterID: cluster.id,
        fetchedAt: clock.now,
        ended: [EndedJob(id: "200", name: "train", state: .failed, exitCode: "1:0", endTime: clock.now, rawState: "FAILED")]
    )
    await coordinator.reconcile(clusters: [ClusterView(config: cluster, status: .live, snapshot: snap2)], settings: settings)
    #expect(coordinator.sessions[0].currentRound == 2)
    #expect(coordinator.sessions[0].emailState == .pending)

    // 3. Resolve Round 1 email -> Round 2 emailState must remain .pending!
    mailer.releaseSendGate()
    await pollTask.value
    #expect(coordinator.sessions[0].currentRound == 2)
    #expect(coordinator.sessions[0].emailState == .pending)

    // 4. Round 2 already launched immediately on reconcile -> polls fixed, sends Round 2 email cleanly, and resendEmail uses "needs human attention".
    pollResponse.value = try encodePollResponse([
        (
            sessionID: sessionID,
            jsonPayload: [
                "state": "fixed",
                "round": 2,
                "agent": "codex",
                "verdict": "fixed",
                "rootCause": "r2",
                "summary": "r2 fixed",
                "filesModified": ["train.py"],
                "verificationNotes": "ok",
                "scriptModified": false,
                "resubmittedJobIDs": ["300"]
            ]
        )
    ])
    clock.advance(by: 20)
    await coordinator.pollActiveRuns(clusters: [ClusterView(config: cluster, status: .live, snapshot: snap2)], settings: settings)
    #expect(mailer.sentCalls.count == 2)
    if case .sent = coordinator.sessions[0].emailState {
    } else {
        Issue.record("Expected Round 2 email to send cleanly, got \(coordinator.sessions[0].emailState)")
    }

    // Simulate post-Round-2 failure -> .needsHumanAttention while rounds.last?.verdict == "fixed".
    clock.advance(by: 20)
    let snap3 = ClusterSnapshot(
        clusterID: cluster.id,
        fetchedAt: clock.now,
        ended: snap2.ended + [EndedJob(id: "300", name: "train", state: .failed, exitCode: "1:0", endTime: clock.now, rawState: "FAILED")]
    )
    await coordinator.reconcile(clusters: [ClusterView(config: cluster, status: .live, snapshot: snap3)], settings: settings)
    if case .needsHumanAttention = coordinator.sessions[0].phase {
    } else {
        Issue.record("Expected .needsHumanAttention, got \(coordinator.sessions[0].phase)")
    }

    await coordinator.resendEmail(sessionID, settings: settings)
    #expect(mailer.sentCalls.last?.subject.contains("needs human attention") == true)
    #expect(mailer.sentCalls.last?.subject.contains("fixed:") == false)
}

@MainActor
@Test func nonBugAndIneligibleFailuresEmitCoalescedNotTriggeredNotifications() async {
    let (dir, store) = makeTempStore()
    defer { try? FileManager.default.removeItem(at: dir) }

    let cluster = makeCluster(name: "fir")
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    let clock = MutableClock(t0)
    let notifications = NotificationRecorder()
    let mailer = FakeSummaryMailer()

    let wrapRecord = MockJobInspectionRecord(
        jobID: "801",
        jobName: "wrap_job",
        submitLine: "sbatch --wrap 'python run.py'",
        submitTime: t0
    )
    let transport = FakeTransport(runHandler: { script, _ in
        if script.contains("@@SCONTROL") {
            return buildMetadataResponse(for: [wrapRecord])
        }
        return ""
    })

    let coordinator = AutoDebugCoordinator(
        store: store,
        mailer: mailer,
        transports: { _ in [transport] },
        notifier: { notifications.record($0) },
        now: { clock.now }
    )
    let settings = AppSettings(autoDebugEnabled: true)

    await coordinator.reconcile(
        clusters: [ClusterView(config: cluster, status: .live, snapshot: ClusterSnapshot(clusterID: cluster.id, fetchedAt: t0))],
        settings: settings
    )

    clock.advance(by: 20)
    let snap = ClusterSnapshot(
        clusterID: cluster.id,
        fetchedAt: clock.now,
        ended: [
            EndedJob(id: "801", name: "wrap_job", state: .failed, exitCode: "1:0", endTime: clock.now, rawState: "FAILED"),
            EndedJob(id: "802", name: "to_job", state: .timeout, exitCode: "0:15", endTime: clock.now, rawState: "TIMEOUT"),
            EndedJob(id: "803", name: "oom_job", state: .outOfMemory, exitCode: "0:9", endTime: clock.now, rawState: "OUT_OF_MEMORY"),
            EndedJob(id: "804", name: "cancel_job", state: .cancelled, exitCode: "0:15", endTime: clock.now, rawState: "CANCELLED by 100"),
            EndedJob(id: "805", name: "zero_fail", state: .failed, exitCode: "0:0", endTime: clock.now, rawState: "FAILED")
        ]
    )
    await coordinator.reconcile(clusters: [ClusterView(config: cluster, status: .live, snapshot: snap)], settings: settings)

    #expect(coordinator.sessions.isEmpty)
    // 1 coalesced notification for (802 TIMEOUT, 803 OUT_OF_MEMORY), and 1 notification for ineligible --wrap 801;
    // 804 CANCELLED and 805 FAILED(0:0) must NOT notify.
    #expect(notifications.items.count == 2)
    #expect(notifications.items.contains(where: { $0.title == "2 jobs failed on fir" && !$0.promptsToDebug && $0.body.contains("automatic debugging not triggered") }))
    #expect(notifications.items.contains(where: { $0.title == "Job failed on fir" && !$0.promptsToDebug && $0.body.contains("wrap_job (801, exit 1:0)") && $0.body.contains("automatic debugging not triggered") }))
}


@MainActor
@Test func remoteSentEmailSuppressesDuplicateLocalSendAcrossOutcomes() async throws {
    let (dir, store) = makeTempStore()
    defer { try? FileManager.default.removeItem(at: dir) }

    let cluster = makeCluster(name: "tamia")
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    let clock = MutableClock(t0)
    let remoteSentISO = "2026-12-02T15:00:00Z"
    let expectedSentDate = try Date(remoteSentISO, strategy: .iso8601)

    let fixedID = UUID()
    let unfixableID = UUID()
    let timedOutID = UUID()
    let failedID = UUID()

    let makeDebugging = { (id: UUID, script: String) in
        DebugSession(
            id: id,
            key: SessionKey(clusterID: cluster.id, canonicalScriptPath: script),
            clusterName: cluster.name,
            clusterUsername: cluster.username,
            workDir: "/scratch",
            editRoot: "/project",
            phase: .debugging(agent: .codex, round: 1, remoteRoundDir: "/tmp/\(id.uuidString)", pid: 100, progress: "Running"),
            createdAt: t0,
            updatedAt: t0
        )
    }

    try store.save(
        PersistedDebugState(
            seenEndedJobIDs: [cluster.id: []],
            sessions: [
                makeDebugging(fixedID, "/project/a.slurm"),
                makeDebugging(unfixableID, "/project/b.slurm"),
                makeDebugging(timedOutID, "/project/c.slurm"),
                makeDebugging(failedID, "/project/d.slurm")
            ]
        ),
        now: t0
    )

    let pollPayload = try encodePollResponse([
        (
            sessionID: fixedID,
            jsonPayload: [
                "state": "fixed",
                "round": 1,
                "agent": "codex",
                "verdict": "fixed",
                "rootCause": "fixed bug",
                "summary": "patched",
                "filesModified": ["a.slurm"],
                "verificationNotes": "ok",
                "resubmittedJobIDs": ["901"],
                "emailSent": true,
                "emailSentAt": remoteSentISO
            ]
        ),
        (
            sessionID: unfixableID,
            jsonPayload: [
                "state": "unfixable",
                "round": 1,
                "agent": "codex",
                "verdict": "unfixable",
                "rootCause": "missing data",
                "summary": "cannot fabricate",
                "filesModified": [],
                "verificationNotes": "checked",
                "emailSent": true,
                "emailSentAt": remoteSentISO
            ]
        ),
        (
            sessionID: timedOutID,
            jsonPayload: [
                "state": "timed_out",
                "round": 1,
                "agent": "codex",
                "error": "Timed out",
                "emailSent": true,
                "emailSentAt": remoteSentISO
            ]
        ),
        (
            sessionID: failedID,
            jsonPayload: [
                "state": "failed",
                "round": 1,
                "agent": "codex",
                "error": "Agent crashed",
                "emailSent": true,
                "emailSentAt": remoteSentISO
            ]
        )
    ])

    let mailer = FakeSummaryMailer()
    let transport = FakeTransport(runHandler: { script, _ in
        if script.contains("@@POLL_ITEM") {
            return pollPayload
        }
        return ""
    })
    let coordinator = AutoDebugCoordinator(
        store: store,
        mailer: mailer,
        transports: { _ in [transport] },
        now: { clock.now }
    )
    let settings = AppSettings(autoDebugEnabled: true, notificationEmail: "user@example.com")
    let clusterView = ClusterView(config: cluster, status: .live, snapshot: ClusterSnapshot(clusterID: cluster.id, fetchedAt: t0))

    clock.advance(by: 15)
    await coordinator.pollActiveRuns(clusters: [clusterView], settings: settings)

    #expect(mailer.sentCalls.isEmpty)
    for id in [fixedID, unfixableID, timedOutID, failedID] {
        let session = try #require(coordinator.sessions.first(where: { $0.id == id }))
        #expect(session.emailState == .sent(expectedSentDate))
    }
}

@MainActor
@Test func remoteEmailFailureFallsBackToMacAndCombinesErrorsIfBothFail() async throws {
    let (dir, store) = makeTempStore()
    defer { try? FileManager.default.removeItem(at: dir) }

    let cluster = makeCluster(name: "nibi")
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    let clock = MutableClock(t0)

    let s1 = UUID()
    let s2 = UUID()
    try store.save(
        PersistedDebugState(
            seenEndedJobIDs: [cluster.id: []],
            sessions: [
                DebugSession(
                    id: s1,
                    key: SessionKey(clusterID: cluster.id, canonicalScriptPath: "/project/s1.slurm"),
                    clusterName: cluster.name,
                    clusterUsername: cluster.username,
                    workDir: "/scratch",
                    editRoot: "/project",
                    phase: .debugging(agent: .codex, round: 1, remoteRoundDir: "/tmp/s1", pid: 10, progress: "Run"),
                    createdAt: t0,
                    updatedAt: t0
                ),
                DebugSession(
                    id: s2,
                    key: SessionKey(clusterID: cluster.id, canonicalScriptPath: "/project/s2.slurm"),
                    clusterName: cluster.name,
                    clusterUsername: cluster.username,
                    workDir: "/scratch",
                    editRoot: "/project",
                    phase: .debugging(agent: .codex, round: 1, remoteRoundDir: "/tmp/s2", pid: 11, progress: "Run"),
                    createdAt: t0,
                    updatedAt: t0
                )
            ]
        ),
        now: t0
    )

    let pollPayload = try encodePollResponse([
        (
            sessionID: s1,
            jsonPayload: [
                "state": "fixed",
                "round": 1,
                "agent": "codex",
                "verdict": "fixed",
                "rootCause": "bug",
                "summary": "fixed",
                "filesModified": ["s1.slurm"],
                "verificationNotes": "ok",
                "resubmittedJobIDs": ["401"],
                "emailSent": false,
                "emailError": "Connection timed out"
            ]
        ),
        (
            sessionID: s2,
            jsonPayload: [
                "state": "unfixable",
                "round": 1,
                "agent": "codex",
                "verdict": "unfixable",
                "rootCause": "missing file",
                "summary": "unfixable",
                "filesModified": [],
                "verificationNotes": "checked",
                "emailSent": false,
                "emailError": "SMTP port blocked"
            ]
        )
    ])

    let mailer = FakeSummaryMailer()
    let transport = FakeTransport(runHandler: { script, _ in
        if script.contains("@@POLL_ITEM") {
            return pollPayload
        }
        return ""
    })
    let coordinator = AutoDebugCoordinator(
        store: store,
        mailer: mailer,
        transports: { _ in [transport] },
        now: { clock.now }
    )
    let settings = AppSettings(autoDebugEnabled: true, notificationEmail: "user@example.com")
    let clusterView = ClusterView(config: cluster, status: .live, snapshot: ClusterSnapshot(clusterID: cluster.id, fetchedAt: t0))

    // Poll 1: s1 succeeds via Mac fallback while s2 fails local fallback too (using nextResult).
    // Verify s1 succeeds first.
    clock.advance(by: 10)
    await coordinator.pollActiveRuns(clusters: [clusterView], settings: settings)
    #expect(mailer.sentCalls.count == 2)

    let session1 = try #require(coordinator.sessions.first(where: { $0.id == s1 }))
    #expect(session1.emailState == .sent(clock.now))

    // Now test combined error message when both remote and Mac fallback fail via resend / fresh poll.
    let s3 = UUID()
    try store.save(
        PersistedDebugState(
            seenEndedJobIDs: [cluster.id: []],
            sessions: [
                DebugSession(
                    id: s3,
                    key: SessionKey(clusterID: cluster.id, canonicalScriptPath: "/project/s3.slurm"),
                    clusterName: cluster.name,
                    clusterUsername: cluster.username,
                    workDir: "/scratch",
                    editRoot: "/project",
                    phase: .debugging(agent: .codex, round: 1, remoteRoundDir: "/tmp/s3", pid: 12, progress: "Run"),
                    createdAt: t0,
                    updatedAt: t0
                )
            ]
        ),
        now: t0
    )
    let failPollPayload = try encodePollResponse([
        (
            sessionID: s3,
            jsonPayload: [
                "state": "fixed",
                "round": 1,
                "agent": "codex",
                "verdict": "fixed",
                "rootCause": "bug",
                "summary": "fixed",
                "filesModified": ["s3.slurm"],
                "verificationNotes": "ok",
                "resubmittedJobIDs": ["402"],
                "emailSent": false,
                "emailError": "Connection timed out"
            ]
        )
    ])
    let failMailer = FakeSummaryMailer(nextResult: .failure(.commandFailed("Auth rejected")))
    let failTransport = FakeTransport(runHandler: { script, _ in
        script.contains("@@POLL_ITEM") ? failPollPayload : ""
    })
    let failCoord = AutoDebugCoordinator(
        store: store,
        mailer: failMailer,
        transports: { _ in [failTransport] },
        now: { clock.now }
    )
    await failCoord.pollActiveRuns(clusters: [clusterView], settings: settings)
    #expect(failCoord.sessions[0].emailState == .failed("Remote (Connection timed out); Mac fallback (Auth rejected)"))
}

@MainActor
@Test func sendTestEmailUsesLiveClusterAndFallsBackToMacOnRemoteFailure() async {
    let (dir, store) = makeTempStore()
    defer { try? FileManager.default.removeItem(at: dir) }

    let cluster = makeCluster(name: "tamia")
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    let remoteConfig = RemoteSMTPDeliveryConfig(
        recipient: "user@example.com",
        sender: "sender@gmail.com",
        host: "smtp.gmail.com",
        port: 587,
        security: .startTLS,
        username: "sender@gmail.com",
        password: "pw"
    )
    let mailer = FakeSummaryMailer(stubRemoteDeliveryConfig: remoteConfig)
    let remoteResponse = LockedValue("@@EMAIL_OK\n")
    let transport = FakeTransport(runHandler: { script, _ in
        if script.contains("@@EMAIL_OK") {
            return remoteResponse.value
        }
        return ""
    })
    let coordinator = AutoDebugCoordinator(
        store: store,
        mailer: mailer,
        transports: { _ in [transport] },
        now: { t0 }
    )
    let settings = AppSettings(
        notificationEmail: "user@example.com",
        smtpHost: "smtp.gmail.com",
        smtpPort: 587,
        smtpUsername: "sender@gmail.com"
    )
    let liveCluster = ClusterView(config: cluster, status: .live, snapshot: ClusterSnapshot(clusterID: cluster.id, fetchedAt: t0))

    // 1. Live cluster succeeds remotely with zero local mailer calls.
    await coordinator.sendTestEmail(clusters: [liveCluster], settings: settings)
    #expect(coordinator.testEmailStatus == "Test email sent from tamia to user@example.com.")
    #expect(mailer.sentCalls.isEmpty)

    // 2. Remote failure falls back to Mac SMTP and reports fallback status.
    remoteResponse.value = "@@EMAIL_ERR [Errno 110] Connection timed out\n"
    await coordinator.sendTestEmail(clusters: [liveCluster], settings: settings)
    #expect(coordinator.testEmailStatus == "Remote send on tamia failed ([Errno 110] Connection timed out); sent via Mac fallback to user@example.com.")
    #expect(mailer.sentCalls.count == 1)

    // 3. Both remote and Mac fallback fail -> surfaces Failed on cluster message.
    mailer.nextResult = .failure(.commandFailed("curl auth failed"))
    await coordinator.sendTestEmail(clusters: [liveCluster], settings: settings)
    #expect(coordinator.testEmailStatus == "Failed on tamia: [Errno 110] Connection timed out")
}

@MainActor
@Test func disabledEmailNotificationsOmitRemoteMailConfigAndSkipOutcomeEmail() async throws {
    let (dir, store) = makeTempStore()
    defer { try? FileManager.default.removeItem(at: dir) }

    let cluster = makeCluster(name: "nibi")
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    let clock = MutableClock(t0)

    let remoteConfig = RemoteSMTPDeliveryConfig(
        recipient: "user@example.com",
        sender: "sender@gmail.com",
        host: "smtp.gmail.com",
        port: 587,
        security: .startTLS,
        username: "sender@gmail.com",
        password: "pw"
    )
    let mailer = FakeSummaryMailer(stubRemoteDeliveryConfig: remoteConfig)
    let record = MockJobInspectionRecord(
        jobID: "600",
        canonicalScriptPath: "/project/repo/run_job.slurm",
        submitTime: t0.addingTimeInterval(-10)
    )
    let launchScripts = LockedValue<[String]>([])
    let pollResponse = LockedValue("")

    let transport = FakeTransport(runHandler: { script, _ in
        if script.contains("@@SCONTROL") {
            return buildMetadataResponse(for: [record])
        }
        if script.contains("_slurm_inspect_target") {
            return buildContextResponse(for: [record])
        }
        if script.contains("command -v codex") {
            return "@@PREFLIGHT_OK codex\n"
        }
        if script.contains("nohup bash") {
            launchScripts.value.append(script)
            return "PID=9001\nDIR=/home/tester/.slurm-monitor-agent/sessions/hash/round-1\n"
        }
        if script.contains("@@POLL_ITEM") {
            return pollResponse.value
        }
        return ""
    })

    let coordinator = AutoDebugCoordinator(
        store: store,
        mailer: mailer,
        transports: { _ in [transport] },
        now: { clock.now }
    )
    let settings = AppSettings(
        autoDebugEnabled: true,
        defaultCodingAgent: .codex,
        emailNotificationsEnabled: false,
        notificationEmail: "user@example.com",
        smtpHost: "smtp.gmail.com",
        smtpPort: 587,
        smtpSecurity: .startTLS,
        smtpUsername: "sender@gmail.com"
    )

    // Baseline seed.
    await coordinator.reconcile(
        clusters: [ClusterView(config: cluster, status: .live, snapshot: ClusterSnapshot(clusterID: cluster.id, fetchedAt: t0))],
        settings: settings
    )

    // Trigger failure round with emailNotificationsEnabled == false -> launch script omits mail.json payload.
    clock.advance(by: 10)
    let snap = ClusterSnapshot(
        clusterID: cluster.id,
        fetchedAt: clock.now,
        ended: [EndedJob(id: "600", name: "train", state: .failed, exitCode: "1:0", endTime: clock.now, rawState: "FAILED")]
    )
    await coordinator.reconcile(clusters: [ClusterView(config: cluster, status: .live, snapshot: snap)], settings: settings)

    #expect(launchScripts.value.count == 1)
    #expect(!launchScripts.value[0].contains("__SMON_MAIL_EOF__"))
    #expect(!launchScripts.value[0].contains("> \"$ROUND_DIR/mail.json\""))
    #expect(!launchScripts.value[0].contains("smtp.gmail.com"))
    #expect(coordinator.sessions.count == 1)
    let sessionID = coordinator.sessions[0].id

    // Poll completion -> records .skippedNoEmail with zero local mailer sends even though notificationEmail is populated.
    pollResponse.value = try encodePollResponse([
        (
            sessionID: sessionID,
            jsonPayload: [
                "state": "fixed",
                "round": 1,
                "agent": "codex",
                "verdict": "fixed",
                "rootCause": "typo",
                "summary": "fixed typo",
                "filesModified": ["run_job.slurm"],
                "verificationNotes": "ok",
                "resubmittedJobIDs": ["601"]
            ]
        )
    ])
    clock.advance(by: 15)
    await coordinator.pollActiveRuns(clusters: [ClusterView(config: cluster, status: .live, snapshot: snap)], settings: settings)

    #expect(coordinator.sessions[0].emailState == .skippedNoEmail)
    #expect(mailer.sentCalls.isEmpty)
}

@MainActor
@Test func shareSessionPerScriptReusesAgentSessionAcrossSeparateRunsAndRespectsToggle() async throws {
    let (dir, store) = makeTempStore()
    defer { try? FileManager.default.removeItem(at: dir) }

    let cluster = makeCluster(name: "nibi")
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    let clock = MutableClock(t0)
    let mailer = FakeSummaryMailer()

    let r1Record = MockJobInspectionRecord(
        jobID: "100",
        workDir: "/scratch/run1",
        canonicalScriptPath: "/project/repo/train.slurm",
        editRoot: "/project/repo",
        submitTime: t0.addingTimeInterval(-10)
    )
    let r2Record = MockJobInspectionRecord(
        jobID: "200",
        workDir: "/scratch/run2",
        canonicalScriptPath: "/project/repo/train.slurm",
        editRoot: "/project/repo",
        submitTime: t0.addingTimeInterval(200)
    )
    let r3Record = MockJobInspectionRecord(
        jobID: "300",
        workDir: "/scratch/run3",
        canonicalScriptPath: "/project/repo/train.slurm",
        editRoot: "/project/repo",
        submitTime: t0.addingTimeInterval(400)
    )
    let recordsByID: [String: MockJobInspectionRecord] = [
        "100": r1Record,
        "200": r2Record,
        "300": r3Record
    ]

    let pollResponse = LockedValue("")
    let launchCounter = LockedValue(0)
    let transport = FakeTransport(runHandler: { script, _ in
        if script.contains("@@SCONTROL") {
            let matched = recordsByID.compactMap { jobID, record in
                script.contains("'\(jobID)'") ? record : nil
            }
            return buildMetadataResponse(for: matched)
        }
        if script.contains("_slurm_inspect_target") {
            let matched = recordsByID.compactMap { jobID, record in
                script.contains("'\(jobID)'") ? record : nil
            }
            return buildContextResponse(for: matched)
        }
        if script.contains("command -v codex") {
            return "@@PREFLIGHT_OK codex\n"
        }
        if script.contains("nohup bash") {
            launchCounter.value += 1
            return "PID=\(9000 + launchCounter.value)\nDIR=/home/tester/.slurm-monitor-agent/sessions/hash/round-\(launchCounter.value)\n"
        }
        if script.contains("@@POLL_ITEM") {
            return pollResponse.value
        }
        return ""
    })

    let coordinator = AutoDebugCoordinator(
        store: store,
        mailer: mailer,
        transports: { _ in [transport] },
        now: { clock.now }
    )
    let sharedSettings = AppSettings(autoDebugEnabled: true, defaultCodingAgent: .codex)

    // Baseline seed.
    await coordinator.reconcile(
        clusters: [ClusterView(config: cluster, status: .live, snapshot: ClusterSnapshot(clusterID: cluster.id, fetchedAt: t0))],
        settings: sharedSettings
    )

    // Run 1: job 100 in /scratch/run1 launches fresh in EDIT_ROOT=/project/repo and learns "thread-shared-1".
    clock.advance(by: 10)
    let snap1 = ClusterSnapshot(
        clusterID: cluster.id,
        fetchedAt: clock.now,
        ended: [EndedJob(id: "100", name: "train", state: .failed, exitCode: "1:0", endTime: clock.now, rawState: "FAILED")]
    )
    await coordinator.reconcile(clusters: [ClusterView(config: cluster, status: .live, snapshot: snap1)], settings: sharedSettings)

    let run1Launch = try #require(transport.scripts.last(where: { $0.contains("nohup bash") }))
    #expect(run1Launch.contains("codex exec -C \"$EDIT_ROOT\" --add-dir \"$WORKDIR\""))
    #expect(run1Launch.contains("EDIT_ROOT='/project/repo'"))
    #expect(run1Launch.contains("WORKDIR='/scratch/run1'"))
    #expect(coordinator.sessions.count == 1)
    let run1ID = coordinator.sessions[0].id

    pollResponse.value = try encodePollResponse([
        (
            sessionID: run1ID,
            jsonPayload: [
                "state": "fixed",
                "round": 1,
                "agent": "codex",
                "verdict": "fixed",
                "rootCause": "bug 1",
                "summary": "fixed 1",
                "filesModified": ["train.slurm"],
                "verificationNotes": "ok",
                "resubmittedJobIDs": ["101"],
                "agentSessionID": "thread-shared-1"
            ]
        )
    ])
    clock.advance(by: 15)
    await coordinator.pollActiveRuns(clusters: [ClusterView(config: cluster, status: .live, snapshot: snap1)], settings: sharedSettings)

    clock.advance(by: 60)
    let snap1Done = ClusterSnapshot(
        clusterID: cluster.id,
        fetchedAt: clock.now,
        ended: snap1.ended + [EndedJob(id: "101", name: "train", state: .completed, exitCode: "0:0", endTime: clock.now, rawState: "COMPLETED")]
    )
    await coordinator.reconcile(clusters: [ClusterView(config: cluster, status: .live, snapshot: snap1Done)], settings: sharedSettings)
    #expect(coordinator.sessions[0].phase == .completed)
    #expect((try store.load()).scriptAgentSessions[coordinator.sessions[0].key.persistenceKey]?[.codex] == "thread-shared-1")

    // Run 2: later failure job 200 in /scratch/run2 archives Run 1 and resumes "thread-shared-1" at Round 1.
    clock.set(t0.addingTimeInterval(220))
    let launchCountBeforeR2 = transport.scripts.count
    let snap2 = ClusterSnapshot(
        clusterID: cluster.id,
        fetchedAt: clock.now,
        ended: snap1Done.ended + [EndedJob(id: "200", name: "train", state: .failed, exitCode: "1:0", endTime: clock.now, rawState: "FAILED")]
    )
    await coordinator.reconcile(clusters: [ClusterView(config: cluster, status: .live, snapshot: snap2)], settings: sharedSettings)

    let run2Session = try #require(coordinator.sessions.first(where: { !$0.isArchived && $0.id != run1ID }))
    let run2Launch = try #require(
        Array(transport.scripts.dropFirst(launchCountBeforeR2)).first(where: { $0.contains("nohup bash") })
    )
    #expect(run2Session.currentRound == 1)
    #expect(run2Launch.contains("codex exec resume 'thread-shared-1'"))
    #expect(run2Launch.contains("EDIT_ROOT='/project/repo'"))
    #expect(run2Launch.contains("WORKDIR='/scratch/run2'"))

    pollResponse.value = try encodePollResponse([
        (
            sessionID: run2Session.id,
            jsonPayload: [
                "state": "fixed",
                "round": 1,
                "agent": "codex",
                "verdict": "fixed",
                "rootCause": "bug 2",
                "summary": "fixed 2",
                "filesModified": ["train.slurm"],
                "verificationNotes": "ok",
                "resubmittedJobIDs": ["201"],
                "agentSessionID": "thread-shared-1"
            ]
        )
    ])
    clock.advance(by: 15)
    await coordinator.pollActiveRuns(clusters: [ClusterView(config: cluster, status: .live, snapshot: snap2)], settings: sharedSettings)

    clock.advance(by: 60)
    let snap2Done = ClusterSnapshot(
        clusterID: cluster.id,
        fetchedAt: clock.now,
        ended: snap2.ended + [EndedJob(id: "201", name: "train", state: .completed, exitCode: "0:0", endTime: clock.now, rawState: "COMPLETED")]
    )
    await coordinator.reconcile(clusters: [ClusterView(config: cluster, status: .live, snapshot: snap2Done)], settings: sharedSettings)

    // Run 3: disabling shareSessionPerScript starts Round 1 fresh without resuming thread-shared-1.
    var unsharedSettings = sharedSettings
    unsharedSettings.shareSessionPerScript = false
    clock.set(t0.addingTimeInterval(420))
    let launchCountBeforeR3 = transport.scripts.count
    let snap3 = ClusterSnapshot(
        clusterID: cluster.id,
        fetchedAt: clock.now,
        ended: snap2Done.ended + [EndedJob(id: "300", name: "train", state: .failed, exitCode: "1:0", endTime: clock.now, rawState: "FAILED")]
    )
    await coordinator.reconcile(clusters: [ClusterView(config: cluster, status: .live, snapshot: snap3)], settings: unsharedSettings)

    let run3Launch = try #require(
        Array(transport.scripts.dropFirst(launchCountBeforeR3)).first(where: { $0.contains("nohup bash") })
    )
    #expect(run3Launch.contains("codex exec -C \"$EDIT_ROOT\" --add-dir \"$WORKDIR\""))
    #expect(!run3Launch.contains("codex exec resume"))
    #expect(!run3Launch.contains("'thread-shared-1'"))
}
