import Foundation
@testable import SlurmMonitorCore

final class ResubmitClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(_ start: Date) {
        current = start
    }

    var now: Date {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    func advance(by seconds: TimeInterval) {
        lock.lock()
        current = current.addingTimeInterval(seconds)
        lock.unlock()
    }
}

final class ResubmitNotes: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [AutoDebugNotification] = []

    var items: [AutoDebugNotification] {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }

    func record(_ item: AutoDebugNotification) {
        lock.lock()
        stored.append(item)
        lock.unlock()
    }
}

final class ResubmitMailer: SummaryMailer, @unchecked Sendable {
    struct Sent: Equatable, Sendable {
        let recipient: String
        let subject: String
        let body: String
    }

    private let lock = NSLock()
    private var stored: [Sent] = []

    var sent: [Sent] {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }

    func remoteDeliveryConfig(for settings: AppSettings) -> RemoteSMTPDeliveryConfig? { nil }

    func send(to recipient: String, settings: AppSettings, subject: String, body: String) async -> Result<Void, MailerError> {
        lock.lock()
        stored.append(Sent(recipient: recipient, subject: subject, body: body))
        lock.unlock()
        return .success(())
    }
}

final class ResubmitGlobus: GlobusTransferring, @unchecked Sendable {
    struct Start: Equatable, Sendable {
        let source: GlobusEndpointPath
        let destination: GlobusEndpointPath
        let label: String
    }

    private let lock = NSLock()
    private var _session: GlobusSessionStatus = .signedIn
    private var _startResult: Result<String, GlobusError> = .success("task-1")
    private var _taskResult: Result<GlobusTaskStatus, GlobusError> = .success(.active(progress: 0))
    private var _cancelResult: Result<Void, GlobusError> = .success(())
    private var _loginResult: Result<Void, GlobusError> = .success(())
    private var _starts: [Start] = []
    private var _cancelled: [String] = []
    private var _sessionChecks = 0

    var session: GlobusSessionStatus {
        get { locked { _session } }
        set { locked { _session = newValue } }
    }

    var startResult: Result<String, GlobusError> {
        get { locked { _startResult } }
        set { locked { _startResult = newValue } }
    }

    var taskResult: Result<GlobusTaskStatus, GlobusError> {
        get { locked { _taskResult } }
        set { locked { _taskResult = newValue } }
    }

    var cancelResult: Result<Void, GlobusError> {
        get { locked { _cancelResult } }
        set { locked { _cancelResult = newValue } }
    }

    var loginResult: Result<Void, GlobusError> {
        get { locked { _loginResult } }
        set { locked { _loginResult = newValue } }
    }

    var starts: [Start] { locked { _starts } }
    var cancelled: [String] { locked { _cancelled } }
    var sessionChecks: Int { locked { _sessionChecks } }

    func sessionStatus() async -> GlobusSessionStatus {
        locked {
            _sessionChecks += 1
            return _session
        }
    }

    func login() async -> Result<Void, GlobusError> {
        locked {
            if case .success = _loginResult { _session = .signedIn }
            return _loginResult
        }
    }

    func startTransfer(source: GlobusEndpointPath, destination: GlobusEndpointPath, label: String) async -> Result<String, GlobusError> {
        locked {
            _starts.append(Start(source: source, destination: destination, label: label))
            return _startResult
        }
    }

    func taskStatus(_ taskID: String) async -> Result<GlobusTaskStatus, GlobusError> {
        locked { _taskResult }
    }

    func cancel(_ taskID: String) async -> Result<Void, GlobusError> {
        locked {
            _cancelled.append(taskID)
            return _cancelResult
        }
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }
}

/// Scripted remote world behind the source and destination `FakeTransport`s.
final class ResubmitWorld: @unchecked Sendable {
    private let lock = NSLock()
    private var values = Values()

    struct Values {
        var sourceSide = "100_[0-99%10]|PENDING|N/A"
        var destinationSide = "555_[0-99%10]|PENDING|N/A"
        var scancelOutput = "@@OK"
        var submitOutput = "@@JOB 555"
        var testOnly = "sbatch: Job 1 to start at 2026-12-05T12:00:00 using 1 processors on nodes n1 in partition p"
        var scriptText = "#!/bin/bash\npython /project/def-pi/repo/train.py\n"
        var sourceRoots = "home|/home/tester|/home/tester\nproject/def-pi|/project/def-pi|/lustre/project/123"
        var destinationRoots = "home|/home/t/tester|/home/t/tester\nproject/def-pi|/project/def-pi|/lustre/project/456"
        var destinationDisk = "/project (group def-pi)   100GB/1TB   10/1000k"
        var inspectSubmitLine = "sbatch -J train --array=0-99%10 /lustre/project/123/repo/train.slurm --lr 1e-4"
        var scancels: [String] = []
        var submitScripts: [String] = []
    }

    func read<T>(_ keyPath: KeyPath<Values, T>) -> T {
        lock.lock()
        defer { lock.unlock() }
        return values[keyPath: keyPath]
    }

    func set<T>(_ keyPath: WritableKeyPath<Values, T>, _ value: T) {
        lock.lock()
        values[keyPath: keyPath] = value
        lock.unlock()
    }

    func recordScancel(_ entry: String) {
        lock.lock()
        values.scancels.append(entry)
        lock.unlock()
    }

    func recordSubmit(_ script: String) {
        lock.lock()
        values.submitScripts.append(script)
        lock.unlock()
    }
}

private func inspectorMetadata(_ submitLine: String) -> String {
    """
    @@SCONTROL
    JobId=100 JobName=train WorkDir=/project/def-pi/repo/run Command=/lustre/project/123/repo/train.slurm SubmitTime=Unknown StartTime=Unknown SubmitLine=\(submitLine)
    @@SACCT_META
    100|Unknown|Unknown|/project/def-pi/repo/run
    @@SUBMITLINE
    100|\(submitLine)
    @@END
    """
}

private func inspectorContext() -> String {
    """
    @@CTX_START 100
    SCRIPT=/lustre/project/123/repo/train.slurm
    EXISTS=1
    EDIT_ROOT=/lustre/project/123/repo
    LOG_PATH=/project/def-pi/repo/run/slurm-100.out
    TAIL_B64=
    @@CTX_END
    @@END
    """
}

private func repoProbe(_ scriptText: String) -> String {
    """
    @@REPO
    BYTES=1000000
    FILES=100
    LOGICAL_ROOT=/project/def-pi/repo
    @@SCRIPT_B64
    \(Data(scriptText.utf8).base64EncodedString())
    @@END
    """
}

@MainActor
final class ResubmitRig {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let clock = ResubmitClock(Date(timeIntervalSince1970: 1_800_000_000))
    let globus = ResubmitGlobus()
    let mailer = ResubmitMailer()
    let notes = ResubmitNotes()
    let world = ResubmitWorld()
    let source = ClusterConfig(name: "rorqual", host: "rorqual.example.org", username: "tester")
    let destination = ClusterConfig(name: "nibi", host: "nibi.example.org", username: "tester")
    let sourceTransport: FakeTransport
    let destinationTransport: FakeTransport
    var stallWindow: TimeInterval = 1_800

    init() {
        let world = self.world
        let sourceName = source.name
        let destinationName = destination.name
        sourceTransport = FakeTransport(runHandler: { script, _ in
            if script.contains("@@ROOTS") { return "@@ROOTS\n\(world.read(\.sourceRoots))\n@@END\n" }
            if script.contains("@@SCONTROL") { return inspectorMetadata(world.read(\.inspectSubmitLine)) }
            if script.contains("_slurm_inspect_target") { return inspectorContext() }
            if script.contains("@@REPO") { return repoProbe(world.read(\.scriptText)) }
            if script.contains("@@SQUEUE") { return "@@SQUEUE\n\(world.read(\.sourceSide))\n@@SACCT\n@@END\n" }
            if script.contains("scancel") {
                world.recordScancel("\(sourceName):\(script)")
                return world.read(\.scancelOutput) + "\n@@END\n"
            }
            return ""
        })
        destinationTransport = FakeTransport(runHandler: { script, _ in
            if script.contains("@@ROOTS") { return "@@ROOTS\n\(world.read(\.destinationRoots))\n@@END\n" }
            if script.contains("@@TESTONLY") {
                return "@@NOW\n2026-12-05T10:00:00\n@@PATH\nCREATABLE\n@@DISK\n\(world.read(\.destinationDisk))\n@@TESTONLY\n\(world.read(\.testOnly))\n@@END\n"
            }
            if script.contains("mkdir -p") { return "@@OK\n@@END\n" }
            if script.contains("smon-move:") {
                world.recordSubmit(script)
                return world.read(\.submitOutput) + "\n@@END\n"
            }
            if script.contains("@@SQUEUE") { return "@@SQUEUE\n\(world.read(\.destinationSide))\n@@SACCT\n@@END\n" }
            if script.contains("scancel") {
                world.recordScancel("\(destinationName):\(script)")
                return world.read(\.scancelOutput) + "\n@@END\n"
            }
            return ""
        })
    }

    var store: ResubmitStore {
        ResubmitStore(fileURL: directory.appendingPathComponent("resubmit-moves.json"))
    }

    /// A fresh coordinator over the same on-disk store (also used to simulate an app restart).
    func makeCoordinator(waitOverride: TimeInterval? = nil) -> ResubmitCoordinator {
        let clock = self.clock
        let notes = self.notes
        let source = self.source
        let destination = self.destination
        let sourceTransport = self.sourceTransport
        let destinationTransport = self.destinationTransport
        return ResubmitCoordinator(
            store: store,
            globus: globus,
            collections: { GlobusCollections(["rorqual": "col-rorqual", "nibi": "col-nibi"]) },
            mailer: mailer,
            transports: { config in
                if config.id == source.id { return [sourceTransport] }
                if config.id == destination.id { return [destinationTransport] }
                return []
            },
            notifier: { notes.record($0) },
            now: { clock.now },
            waitOverride: waitOverride,
            stallWindow: stallWindow
        )
    }

    /// Cluster views with `jobs` visible on the source; the destination is live with an empty queue.
    func views(jobs: [ActiveJob]? = nil, destinationStatus: ClusterStatus = .live) -> [ClusterView] {
        let pending = jobs ?? [pendingArray()]
        return [
            ClusterView(
                config: source,
                status: .live,
                snapshot: ClusterSnapshot(clusterID: source.id, fetchedAt: clock.now, active: pending)
            ),
            ClusterView(
                config: destination,
                status: destinationStatus,
                snapshot: ClusterSnapshot(clusterID: destination.id, fetchedAt: clock.now, active: [])
            )
        ]
    }

    func pendingArray(submittedHoursAgo: Double = 30) -> ActiveJob {
        ActiveJob(
            id: "100_[0-99%10]",
            name: "train",
            state: .pending,
            partition: "p",
            account: "def-pi",
            timeLimit: 3_600,
            nodes: 1,
            cpus: 4,
            memory: "4000M",
            reasonOrNodes: "Priority",
            submitTime: clock.now.addingTimeInterval(-submittedHoursAgo * 3_600)
        )
    }

    func cleanUp() {
        try? FileManager.default.removeItem(at: directory)
    }
}

let resubmitOn = AppSettings(autoResubmitEnabled: true)
