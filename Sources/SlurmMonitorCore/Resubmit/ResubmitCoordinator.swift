#if os(Linux)
import OpenCombine
#else
import Combine
#endif
import Foundation

/// `@MainActor` orchestrator that moves long-pending jobs to another cluster: inspect, pick, transfer, submit, race.
@MainActor
public final class ResubmitCoordinator: ObservableObject {
    private static let remoteTimeout: TimeInterval = 30
    private static let probeTimeout: TimeInterval = 120

    @Published public private(set) var moves: [ResubmitMove] = []
    @Published public private(set) var globusStatus: GlobusSessionStatus?

    private let store: ResubmitStore
    private let globus: GlobusTransferring
    private let collections: @Sendable () -> GlobusCollections
    private let mailer: SummaryMailer
    private let transports: @Sendable (ClusterConfig) -> [ClusterTransport]
    private let notifier: @Sendable (AutoDebugNotification) -> Void
    private let now: @Sendable () -> Date
    private let waitOverride: TimeInterval?
    private let stallWindow: TimeInterval
    private let rootsCache = StorageRootsCache()

    private var settings = AppSettings()
    private var isReconciling = false
    private var rerunRequested = false
    private var lastGlobusIssue: GlobusSessionStatus?
    /// Latest job lists from `reconcile` (or from dismiss/clear). Used so dismissal does not need a remote probe.
    private var lastClusters: [ClusterView] = []

    /// `true` while a Globus transfer is polling or a losing-side `scancel` is being retried.
    public var hasActiveWork: Bool {
        moves.contains { $0.step == .transferring || $0.step == .cancellingLoser }
    }

    public init(
        store: ResubmitStore,
        globus: GlobusTransferring,
        collections: @escaping @Sendable () -> GlobusCollections,
        mailer: SummaryMailer,
        transports: @escaping @Sendable (ClusterConfig) -> [ClusterTransport],
        notifier: @escaping @Sendable (AutoDebugNotification) -> Void = { _ in },
        now: @escaping @Sendable () -> Date = { Date() },
        waitOverride: TimeInterval? = nil,
        stallWindow: TimeInterval = 1_800
    ) {
        self.store = store
        self.globus = globus
        self.collections = collections
        self.mailer = mailer
        self.transports = transports
        self.notifier = notifier
        self.now = now
        self.waitOverride = waitOverride
        self.stallWindow = stallWindow
        self.moves = (try? store.load().moves) ?? []
    }

    /// The move (and which side) that `jobID` on `clusterID` belongs to, for the Jobs-tab badge.
    public func move(forClusterID clusterID: UUID, jobID: String) -> (move: ResubmitMove, side: ResubmitSide)? {
        guard let master = ResubmitEligibility.masterID(of: jobID) else { return nil }
        guard let move = moves.last(where: { $0.involves(clusterID: clusterID, masterJobID: master) }) else {
            return nil
        }
        return (move, move.sourceClusterID == clusterID && move.originalJobID == master ? .original : .copy)
    }

    /// Refreshes `globusStatus` for the Settings row; works while the feature is off.
    public func refreshGlobusStatus() async {
        globusStatus = await globus.sessionStatus()
    }

    /// Runs `globus login` (opens the browser), then refreshes `globusStatus`.
    public func signInToGlobus() async -> Result<Void, GlobusError> {
        let result = await globus.login()
        await refreshGlobusStatus()
        return result
    }

    // MARK: - Reconcile

    public func reconcile(clusters: [ClusterView], settings: AppSettings) async {
        guard !isReconciling else { return }
        isReconciling = true
        defer { isReconciling = false }
        // A manual move started during a pass is picked up by one more pass instead of waiting for the next refresh.
        repeat {
            rerunRequested = false
            await reconcilePass(clusters: clusters, settings: settings)
        } while rerunRequested
    }

    private func reconcilePass(clusters: [ClusterView], settings: AppSettings) async {
        self.settings = settings
        lastClusters = clusters

        // A submit that actually queued a copy but failed to parse the id leaves the move failed; look it up by tag.
        for id in moves.filter({
            $0.step == .failed && $0.copyJobID == nil && $0.destinationClusterID != nil
                && $0.lastError?.contains("unparseable job id") == true
        }).map(\.id) {
            await recoverTaggedCopy(id, clusters: clusters)
        }

        for id in moves.filter({ !$0.step.isTerminal }).map(\.id) {
            await advance(id, clusters: clusters)
        }

        guard settings.autoResubmitEnabled else {
            lastGlobusIssue = nil
            return
        }

        let status = await globus.sessionStatus()
        globusStatus = status
        guard status == .signedIn else {
            notifyGlobusIssue(status)
            return
        }
        lastGlobusIssue = nil

        let interval = waitOverride ?? settings.autoResubmitWaitInterval.seconds
        let eligible = ResubmitEligibility.eligibleJobs(
            clusters: clusters,
            moves: moves,
            waitInterval: interval,
            now: now()
        )
        for job in eligible {
            let move = ResubmitMove(
                sourceClusterID: job.cluster.id,
                sourceClusterName: job.cluster.name,
                originalJobID: job.masterJobID,
                jobName: job.jobName,
                isArray: job.isArray,
                createdAt: now()
            )
            moves.append(move)
            persist()
            await advance(move.id, clusters: clusters)
        }
    }

    // MARK: - Manual move

    /// The other clusters offered by **Move to…**, each with the reason it is unavailable (if any).
    public func moveDestinations(from source: ClusterConfig, clusters: [ClusterView]) -> [MoveDestination] {
        ResubmitEligibility.moveDestinations(from: source, clusters: clusters, collections: collections())
    }

    public func canMoveManually(masterJobID: String, in view: ClusterView) -> Bool {
        ResubmitEligibility.canMoveManually(masterJobID: masterJobID, in: view, moves: moves)
    }

    /// `waitOverride` (from `SLURM_MONITOR_RESUBMIT_WAIT_SECONDS`) if set, otherwise the Settings interval.
    public func effectiveWaitInterval(settings: AppSettings? = nil) -> TimeInterval {
        if let settings { self.settings = settings }
        return waitOverride ?? self.settings.autoResubmitWaitInterval.seconds
    }

    /// Seconds still needed before a manual move may start; `0` when ready, `nil` when submit time is unknown.
    public func remainingWait(masterJobID: String, in view: ClusterView, settings: AppSettings? = nil) -> TimeInterval? {
        ResubmitEligibility.remainingWait(
            masterJobID: masterJobID,
            in: view,
            waitInterval: effectiveWaitInterval(settings: settings),
            now: now()
        )
    }

    /// Records a move to `destinationClusterID` for a pending job; the normal reconcile pass then inspects, checks
    /// headroom, transfers, submits and races exactly as for an automatic move. Works with automatic resubmission off.
    public func startManualMove(
        masterJobID: String,
        sourceClusterID: UUID,
        destinationClusterID: UUID,
        clusters: [ClusterView]
    ) async -> Result<Void, ManualMoveError> {
        guard let source = clusters.first(where: { $0.config.id == sourceClusterID }),
              canMoveManually(masterJobID: masterJobID, in: source)
        else {
            return .failure(ManualMoveError(message: "\(masterJobID) can no longer be moved (not pending, or already moved)"))
        }
        guard let destination = moveDestinations(from: source.config, clusters: clusters)
            .first(where: { $0.cluster.id == destinationClusterID })
        else {
            return .failure(ManualMoveError(message: "Destination cluster is not configured"))
        }
        if let reason = destination.unavailableReason {
            return .failure(ManualMoveError(message: "\(destination.cluster.name): \(reason)"))
        }
        guard collections().collectionID(forCluster: source.config.name) != nil else {
            return .failure(ManualMoveError(message: GlobusError.noCollection(source.config.name).message))
        }
        let status = await globus.sessionStatus()
        globusStatus = status
        guard status == .signedIn else {
            let cause: GlobusError = status == .cliMissing ? .cliMissing : .notSignedIn
            return .failure(ManualMoveError(message: cause.message))
        }
        // The session check suspended; another tap may have started a move meanwhile.
        guard canMoveManually(masterJobID: masterJobID, in: source) else {
            return .failure(ManualMoveError(message: "\(masterJobID) can no longer be moved (not pending, or already moved)"))
        }
        if ResubmitEligibility.tasks(of: masterJobID, in: source).contains(where: { ResubmitEligibility.hasDependency(reason: $0.reasonOrNodes) }) {
            return .failure(ManualMoveError(message: "has a dependency"))
        }
        let interval = effectiveWaitInterval()
        switch ResubmitEligibility.remainingWait(masterJobID: masterJobID, in: source, waitInterval: interval, now: now()) {
        case nil:
            return .failure(ManualMoveError(message: "Submit time is unknown, so the wait cannot be checked"))
        case let remaining? where remaining > 0:
            return .failure(ManualMoveError(message: ResubmitEligibility.manualMoveWaitHint(waitInterval: interval, remaining: remaining)))
        default:
            break
        }

        let tasks = ResubmitEligibility.tasks(of: masterJobID, in: source)
        var move = ResubmitMove(
            sourceClusterID: source.config.id,
            sourceClusterName: source.config.name,
            originalJobID: masterJobID,
            jobName: tasks.first?.name ?? masterJobID,
            isArray: tasks.contains { $0.id.contains("_") },
            createdAt: now()
        )
        move.forcedDestinationID = destinationClusterID
        moves.append(move)
        persist()
        if isReconciling { rerunRequested = true }
        return .success(())
    }

    private func advance(_ id: UUID, clusters: [ClusterView]) async {
        guard let move = move(id), !move.step.isTerminal else { return }
        switch move.step {
        case .inspecting, .picking:
            await runStart(id, clusters: clusters)
        case .transferring:
            await runTransfer(id, clusters: clusters)
        case .submitting:
            await runSubmit(id, clusters: clusters)
        case .racing, .cancellingLoser:
            await runRace(id, clusters: clusters)
        case .succeeded, .failed, .cancelled:
            break
        }
    }

    // MARK: - Inspect, pick, start transfer

    private func runStart(_ id: UUID, clusters: [ClusterView]) async {
        guard let move = move(id) else { return }
        guard let source = clusters.first(where: { $0.config.id == move.sourceClusterID }) else {
            await fail(id, step: "inspect", error: "Source cluster is no longer configured")
            return
        }
        guard source.status == .live else { return }

        let tasks = ResubmitEligibility.tasks(of: move.originalJobID, in: source)
        guard let representative = tasks.first, tasks.allSatisfy({ $0.state == .pending }) else {
            update(id) { $0.step = .cancelled; $0.lastError = "Job started before the move began" }
            return
        }
        guard let sourceTransport = await usableTransport(for: source.config) else { return }
        guard let sourceCollection = collections().collectionID(forCluster: source.config.name) else {
            await fail(id, step: "inspect", error: GlobusError.noCollection(source.config.name).message)
            return
        }

        // 1. Inspect the script, its repository root, and the repository size.
        let wrapped = EndedJob(
            id: move.originalJobID,
            name: move.jobName,
            state: .failed,
            exitCode: "0:0",
            rawState: "PENDING"
        )
        let spec: FailedTaskSpec
        let probe: RepoProbe
        do {
            let inspected = try await SlurmJobInspector.inspect(
                jobs: [wrapped],
                username: source.config.username,
                transport: sourceTransport,
                timeout: Self.remoteTimeout
            )
            switch inspected.first {
            case .eligible(let found):
                spec = found
            case .ineligible(_, let reason):
                await fail(id, step: "inspect", error: reason)
                return
            case nil:
                await fail(id, step: "inspect", error: "Slurm returned no job metadata")
                return
            }
            let output = try await sourceTransport.run(
                ResubmitRemote.repoProbeScript(
                    editRoot: spec.editRoot,
                    workDir: spec.workDir,
                    scriptPath: spec.canonicalScriptPath
                ),
                timeout: Self.probeTimeout
            )
            guard let parsed = ResubmitRemote.parseRepoProbe(output) else {
                await fail(id, step: "inspect", error: "Repository size probe returned incomplete output")
                return
            }
            probe = parsed
        } catch is ClusterError {
            return
        } catch {
            await fail(id, step: "inspect", error: "\(error)")
            return
        }

        let logicalRoot = probe.logicalRoot ?? spec.editRoot

        // Only a repository under the home, project or scratch storage can be mapped onto another cluster.
        let sourceRoots: StorageRoots
        do {
            guard let found = try await rootsCache.roots(for: source.config, transport: sourceTransport, timeout: Self.remoteTimeout) else {
                await fail(id, step: "inspect", error: "Storage locations on \(source.config.name) could not be read")
                return
            }
            sourceRoots = found
        } catch is ClusterError {
            return
        } catch {
            await fail(id, step: "inspect", error: "\(error)")
            return
        }
        guard sourceRoots.root(containing: logicalRoot) != nil else {
            let outside = PathMappingError.outsideKnownRoots(logicalRoot).message
            await fail(id, step: "inspect", error: "\(outside) of \(source.config.name), so the job is not resubmitted")
            return
        }

        update(id) {
            $0.editRoot = logicalRoot
            $0.workDir = spec.workDir
            $0.scriptPath = ResubmitPaths.logicalScriptPath(
                canonicalScript: spec.canonicalScriptPath,
                physicalRoot: spec.editRoot,
                logicalRoot: logicalRoot
            )
            $0.submitLine = spec.submitLine
            $0.scriptArgs = spec.scriptArgs
            $0.arrayRange = ResubmitPaths.arrayRange(fromSubmitLine: spec.submitLine)
            $0.step = .picking
        }

        if ResubmitEligibility.hasDependency(reason: representative.reasonOrNodes, submitLine: spec.submitLine) {
            await fail(id, step: "inspect", error: "has a dependency")
            return
        }

        // 2. Pick the destination cluster (a manual move offers the picker only the cluster the user chose).
        var candidates = clusters
        if let forced = move.forcedDestinationID {
            candidates = clusters.filter { $0.config.id == forced }
            if candidates.isEmpty {
                await fail(id, step: "choose cluster", error: "Destination cluster is no longer configured")
                return
            }
        }
        let picker = TargetPicker(transports: transports, collections: collections(), rootsCache: rootsCache, now: now)
        let selection: TargetSelection
        switch await picker.pick(
            request: PickRequest(
                sourcePath: logicalRoot,
                sourceRoots: sourceRoots,
                repoBytes: probe.bytes,
                repoFiles: probe.fileCount,
                test: TestOnlyRequest(job: representative),
                pairings: settings.projectGroupPairings
            ),
            source: source.config,
            clusters: candidates
        ) {
        case .success(let chosen):
            selection = chosen
        case .failure(let error):
            await fail(id, step: "choose cluster", error: error.summary)
            return
        }

        // Script bodies are not rewritten: absolute paths the mapping would change, or outside the repository, may not exist there.
        let unchanged = selection.mapping.apply(logicalRoot) == logicalRoot
        var warnings = ResubmitPaths.outsidePaths(inScript: probe.scriptText, roots: unchanged ? [spec.editRoot, logicalRoot] : [])
        let workDirOutside = !(spec.workDir == logicalRoot || spec.workDir.hasPrefix(logicalRoot + "/")
            || spec.workDir == spec.editRoot || spec.workDir.hasPrefix(spec.editRoot + "/"))
        if workDirOutside { warnings.append(spec.workDir) }

        update(id) {
            $0.destinationClusterID = selection.cluster.id
            $0.destinationClusterName = selection.cluster.name
            $0.pathMapping = selection.mapping
            $0.destinationAccount = selection.account
            if !warnings.isEmpty {
                $0.warning = "Script paths are not rewritten; these may not exist on \(selection.cluster.name): " + warnings.joined(separator: ", ")
            }
        }
        if let warning = self.move(id)?.warning {
            notifier(AutoDebugNotification(title: "Resubmission: script paths may not exist on the destination", body: "\(move.jobName): \(warning)"))
        }

        // Two moves for the same destination tree must not run Globus tasks at the same time; wait for the other one.
        let destinationBusy = moves.contains {
            $0.id != id && $0.step == .transferring
                && $0.destinationClusterID == selection.cluster.id
                && $0.pathMapping?.apply($0.editRoot ?? "") == selection.destinationPath
        }
        if destinationBusy { return }

        // 3. Create the mapped directory, then start exactly one Globus transfer.
        guard let destTransport = await usableTransport(for: selection.cluster) else {
            await fail(id, step: "prepare destination", error: "\(selection.cluster.name) became unreachable")
            return
        }
        do {
            let output = try await destTransport.run(ResubmitRemote.mkdirScript(path: selection.destinationPath), timeout: Self.remoteTimeout)
            if case .failure(let error) = ResubmitRemote.parseOK(output) {
                await fail(id, step: "prepare destination", error: error.message)
                return
            }
        } catch {
            await fail(id, step: "prepare destination", error: "\(error)")
            return
        }

        let label = "smon-\(move.id.uuidString.lowercased())"
        switch await globus.startTransfer(
            source: GlobusEndpointPath(collectionID: sourceCollection, path: logicalRoot),
            destination: GlobusEndpointPath(collectionID: selection.collectionID, path: selection.destinationPath),
            label: label
        ) {
        case .success(let taskID):
            update(id) {
                $0.globusTaskID = taskID
                $0.step = .transferring
                $0.progressMarker = nil
                $0.progressAt = now()
            }
        case .failure(let error):
            await fail(id, step: "start transfer", error: error.message)
        }
    }

    // MARK: - Poll transfer

    private func runTransfer(_ id: UUID, clusters: [ClusterView]) async {
        guard let move = move(id) else { return }
        guard let taskID = move.globusTaskID else {
            update(id) { $0.step = .picking }
            await runStart(id, clusters: clusters)
            return
        }

        switch await globus.taskStatus(taskID) {
        case .success(.succeeded):
            update(id) { $0.step = .submitting }
            await runSubmit(id, clusters: clusters)
        case .success(.failed(let message)):
            await fail(id, step: "transfer", error: message)
        case .success(.active(let progress)):
            await recordProgress(id, taskID: taskID, progress: progress, note: "no progress")
        case .success(.inactive(let reason, let progress)):
            await recordProgress(id, taskID: taskID, progress: progress, note: reason)
        case .failure(let error):
            let session = await globus.sessionStatus()
            if session != .signedIn {
                let cause: GlobusError = session == .cliMissing ? .cliMissing : .notSignedIn
                await fail(id, step: "transfer", error: cause.message)
            } else {
                await recordProgress(id, taskID: taskID, progress: move.progressMarker ?? 0, note: error.message)
            }
        }
    }

    private func recordProgress(_ id: UUID, taskID: String, progress: Int64, note: String) async {
        guard let move = move(id) else { return }
        if move.progressMarker != progress {
            update(id) { $0.progressMarker = progress; $0.progressAt = now() }
            return
        }
        let since = move.progressAt ?? now()
        if now().timeIntervalSince(since) >= stallWindow {
            _ = await globus.cancel(taskID)
            await fail(id, step: "transfer", error: "Transfer stalled for \(Int(stallWindow / 60)) minutes (\(note))")
        }
    }

    // MARK: - Submit on destination

    private func runSubmit(_ id: UUID, clusters: [ClusterView]) async {
        guard let move = move(id) else { return }
        guard let destination = clusters.first(where: { $0.config.id == move.destinationClusterID }) else {
            await fail(id, step: "submit", error: "Destination cluster is no longer configured")
            return
        }
        guard let transport = await usableTransport(for: destination.config) else { return }
        guard let command = ResubmitPaths.submitCommand(for: move), let workDir = move.workDir,
              let mapping = move.pathMapping
        else {
            await fail(id, step: "submit", error: "Could not rebuild the sbatch command")
            return
        }

        let script = ResubmitRemote.submitScript(workDir: mapping.rewrite(workDir), command: command, commentTag: move.commentTag)
        let output: String
        do {
            output = try await transport.run(script, timeout: Self.remoteTimeout)
        } catch {
            update(id) { $0.lastError = "\(error)" }
            return
        }
        switch ResubmitRemote.parseSubmit(output) {
        case .job(let jobID):
            update(id) { $0.copyJobID = jobID; $0.step = .racing; $0.lastError = nil }
        case .error(let message):
            if let jobID = await taggedCopyID(of: move, on: destination.config) {
                update(id) { $0.copyJobID = jobID; $0.step = .racing; $0.lastError = nil }
            } else {
                await fail(id, step: "submit", error: message)
            }
        case nil:
            update(id) { $0.lastError = "Incomplete sbatch output" }
        }
    }

    // MARK: - Race

    private func runRace(_ id: UUID, clusters: [ClusterView]) async {
        guard let move = move(id), let copyJobID = move.copyJobID else { return }
        guard let source = clusters.first(where: { $0.config.id == move.sourceClusterID }),
              let destination = clusters.first(where: { $0.config.id == move.destinationClusterID })
        else {
            return
        }

        let action: RaceAction
        var states: (original: SideState, copy: SideState)?
        if move.step == .cancellingLoser, let loser = move.loser {
            action = .cancel(loser: loser)
        } else {
            guard let originalState = await sideState(of: source.config, jobID: move.originalJobID),
                  let copyState = await sideState(of: destination.config, jobID: copyJobID)
            else {
                return
            }
            states = (originalState, copyState)
            action = RaceDecision.decide(original: originalState, copy: copyState)
        }

        switch action {
        case .wait:
            return
        case .finish:
            update(id) { $0.step = .succeeded; $0.lastError = nil }
            // A side that disappeared without starting (often a manual scancel) leaves the other one queued: say so.
            let original = "original \(move.originalJobID) on \(source.config.name)"
            let copy = "copy \(copyJobID) on \(destination.config.name)"
            switch states {
            case (.gone, .pending)?:
                noteVanished(id, "The \(original) disappeared before it started; the \(copy) is still queued. Cancel it yourself if you no longer want it.")
            case (.pending, .gone)?:
                noteVanished(id, "The \(copy) disappeared before it started; the \(original) is still queued.")
            default:
                break
            }
        case .cancel(let loser):
            update(id) { $0.loser = loser; $0.step = .cancellingLoser }
            let target = loser == .original ? source.config : destination.config
            let jobID = loser == .original ? move.originalJobID : copyJobID
            switch await scancel(jobID, on: target) {
            case .ok:
                update(id) { $0.step = .succeeded; $0.lastError = nil }
            case .error(let message):
                update(id) { $0.lastError = message }
                if self.move(id)?.lastNotifiedError != message {
                    update(id) { $0.lastNotifiedError = message }
                    await report(id, step: "cancel \(loser.rawValue) job", error: message)
                }
            }
        }
    }

    private func noteVanished(_ id: UUID, _ message: String) {
        update(id) { $0.warning = message }
        guard let move = move(id) else { return }
        notifier(AutoDebugNotification(title: "Resubmission: one side disappeared before starting", body: "\(move.jobName): \(message)"))
    }

    /// Adopts a copy that was accepted but whose job id was not parsed, so the move can race instead of staying failed.
    private func recoverTaggedCopy(_ id: UUID, clusters: [ClusterView]) async {
        guard let move = move(id),
              let destination = clusters.first(where: { $0.config.id == move.destinationClusterID }),
              let jobID = await taggedCopyID(of: move, on: destination.config)
        else { return }
        update(id) { $0.copyJobID = jobID; $0.step = .racing; $0.lastError = nil }
    }

    private func taggedCopyID(of move: ResubmitMove, on config: ClusterConfig) async -> String? {
        guard let transport = await usableTransport(for: config),
              let output = try? await transport.run(
                  ResubmitRemote.lookupTaggedJobScript(commentTag: move.commentTag),
                  timeout: Self.remoteTimeout
              ),
              case .job(let jobID) = ResubmitRemote.parseSubmit(output)
        else { return nil }
        return jobID
    }

    // MARK: - Cancel job

    /// Cancels the Jobs-tab card `jobID` on `clusterID`. If that job belongs to an active move, the move is
    /// cleaned up first (pending copy or in-flight transfer) so nothing is left orphaned, then this job is cancelled.
    /// Removes a failed move from the local store. No remote action. A failed move that still holds the
    /// one-move lock (a submitted copy, and the original still on the source snapshot) is left alone.
    public func dismissFailedMove(_ id: UUID, clusters: [ClusterView]? = nil) {
        let views = remember(clusters)
        guard let move = move(id), move.step == .failed, !mustKeepTerminalMove(move, clusters: views) else { return }
        moves.removeAll { $0.id == id }
        persist()
    }

    /// `true` when at least one failed, cancelled, or succeeded record is still in the store.
    public var hasFinishedMoves: Bool {
        moves.contains { $0.step.isTerminal }
    }

    /// `true` when Clear finished moves would actually remove something.
    public var hasClearableFinishedMoves: Bool {
        hasClearableFinishedMoves(in: lastClusters)
    }

    public func hasClearableFinishedMoves(in clusters: [ClusterView]) -> Bool {
        moves.contains { $0.step.isTerminal && !mustKeepTerminalMove($0, clusters: clusters) }
    }

    /// `true` when the Jobs-tab Dismiss control may remove this failed record.
    public func canDismissFailedMove(_ id: UUID, clusters: [ClusterView]? = nil) -> Bool {
        guard let move = move(id), move.step == .failed else { return false }
        return !mustKeepTerminalMove(move, clusters: clusters ?? lastClusters)
    }

    /// A terminal record with a `copyJobID` still locks auto rematch of the original while that original
    /// is pending or running in the current snapshot. No remote probe: uses `clusters` or the last reconcile list.
    /// If the source cluster is in the list but has no snapshot yet, the lock is kept (the original may still be there).
    public func mustKeepTerminalMove(_ move: ResubmitMove, clusters: [ClusterView]? = nil) -> Bool {
        Self.mustKeepTerminalMove(move, clusters: clusters ?? lastClusters)
    }

    public static func mustKeepTerminalMove(_ move: ResubmitMove, clusters: [ClusterView]) -> Bool {
        guard move.step.isTerminal, move.copyJobID != nil else { return false }
        guard let view = clusters.first(where: { $0.config.id == move.sourceClusterID }) else {
            // Cluster is no longer configured; do not keep the record forever.
            return false
        }
        guard let active = view.snapshot?.active else { return true }
        return active.contains { job in
            !job.state.isTerminal && ResubmitEligibility.masterID(of: job.id) == move.originalJobID
        }
    }

    /// Drops terminal move records that are safe to forget. In-flight records, and terminal ones that still
    /// lock a living original against a submitted copy, are kept. Local store only; no remote action.
    public func clearFinishedMoves(clusters: [ClusterView]? = nil) {
        let views = remember(clusters)
        let remaining = moves.filter { !$0.step.isTerminal || mustKeepTerminalMove($0, clusters: views) }
        guard remaining.count != moves.count else { return }
        moves = remaining
        persist()
    }

    private func remember(_ clusters: [ClusterView]?) -> [ClusterView] {
        if let clusters {
            lastClusters = clusters
            return clusters
        }
        return lastClusters
    }

    public func cancelJob(clusterID: UUID, jobID: String, clusters: [ClusterView]) async -> Result<Void, CancelJobError> {
        guard let view = clusters.first(where: { $0.config.id == clusterID }) else {
            return .failure(CancelJobError(message: "Cluster is no longer configured"))
        }
        guard view.status == .live else {
            return .failure(CancelJobError(message: "\(view.config.name) is not logged in"))
        }

        if let link = move(forClusterID: clusterID, jobID: jobID), !link.move.step.isTerminal, link.move.step.isCancellable {
            let ok = await cancelMove(link.move.id, clusters: clusters)
            if ok, link.side == .copy {
                return .success(())
            }
            if !ok {
                if link.move.step == .transferring {
                    return .failure(CancelJobError(message: "Could not cancel the transfer"))
                }
                if link.move.step == .racing,
                   let destination = clusters.first(where: { $0.config.id == link.move.destinationClusterID }),
                   let copyJobID = link.move.copyJobID,
                   await sideState(of: destination.config, jobID: copyJobID) == .pending
                {
                    return .failure(CancelJobError(message: "Could not cancel the copy on \(destination.config.name)"))
                }
            }
        }

        switch await scancel(jobID, on: view.config) {
        case .ok:
            return .success(())
        case .error(let message):
            return .failure(CancelJobError(message: message))
        }
    }

    /// Cancels a move that has not produced a started job. Returns `false` when it is too late or a command failed.
    public func cancelMove(_ id: UUID, clusters: [ClusterView]) async -> Bool {
        guard let move = move(id) else { return false }
        switch move.step {
        case .inspecting, .picking:
            update(id) { $0.step = .cancelled }
            return true
        case .transferring:
            if let taskID = move.globusTaskID, case .failure = await globus.cancel(taskID) {
                return false
            }
            update(id) { $0.step = .cancelled }
            return true
        case .racing:
            guard let destination = clusters.first(where: { $0.config.id == move.destinationClusterID }),
                  let copyJobID = move.copyJobID,
                  await sideState(of: destination.config, jobID: copyJobID) == .pending
            else {
                return false
            }
            guard case .ok = await scancel(copyJobID, on: destination.config) else { return false }
            update(id) { $0.step = .cancelled }
            return true
        case .submitting, .cancellingLoser, .succeeded, .failed, .cancelled:
            return false
        }
    }

    // MARK: - Remote helpers

    private func usableTransport(for config: ClusterConfig) async -> ClusterTransport? {
        if case .success(let transport) = await ConnectionChain(transports(config)).firstUsable() {
            return transport
        }
        return nil
    }

    private func sideState(of config: ClusterConfig, jobID: String) async -> SideState? {
        guard let transport = await usableTransport(for: config),
              let output = try? await transport.run(
                  ResubmitRemote.sideStateScript(jobID: jobID),
                  timeout: Self.remoteTimeout
              )
        else {
            return nil
        }
        return ResubmitRemote.parseSideState(output)
    }

    private func scancel(_ jobID: String, on config: ClusterConfig) async -> ScancelResult {
        guard let transport = await usableTransport(for: config) else {
            return .error("\(config.name) is not logged in")
        }
        do {
            let output = try await transport.run(ResubmitRemote.scancelScript(jobID: jobID), timeout: Self.remoteTimeout)
            return ResubmitRemote.parseScancel(output) ?? .error("Incomplete scancel output")
        } catch {
            return .error("\(error)")
        }
    }

    // MARK: - Failure reporting

    private func fail(_ id: UUID, step: String, error: String) async {
        update(id) { $0.step = .failed; $0.lastError = error }
        await report(id, step: step, error: error)
    }

    /// Always posts a macOS notification; also emails when the Settings checkbox is on and an address is saved.
    private func report(_ id: UUID, step: String, error: String) async {
        guard let move = move(id) else { return }
        let destination = move.destinationClusterName ?? "no cluster chosen"
        let body = "\(move.jobName) (\(move.originalJobID)) on \(move.sourceClusterName) → \(destination): \(step) failed: \(error)"
        notifier(AutoDebugNotification(title: "Resubmission failed", body: body))

        guard settings.shouldEmailResubmitFailures else { return }
        let result = await mailer.send(
            to: settings.notificationEmail.trimmingCharacters(in: .whitespacesAndNewlines),
            settings: settings,
            subject: "Slurm Monitor: resubmission failed for \(move.jobName)",
            body: body
        )
        switch result {
        case .success:
            update(id) { $0.emailStatus = "sent" }
        case .failure(let mailError):
            update(id) { $0.emailStatus = "email failed: \(mailError)" }
        }
    }

    private func notifyGlobusIssue(_ status: GlobusSessionStatus) {
        guard lastGlobusIssue != status else { return }
        lastGlobusIssue = status
        let error: GlobusError = status == .cliMissing ? .cliMissing : .notSignedIn
        notifier(AutoDebugNotification(title: "Automatic resubmission is paused", body: error.message))
    }

    // MARK: - State

    private func move(_ id: UUID) -> ResubmitMove? {
        moves.first { $0.id == id }
    }

    private func update(_ id: UUID, _ change: (inout ResubmitMove) -> Void) {
        guard let index = moves.firstIndex(where: { $0.id == id }) else { return }
        change(&moves[index])
        moves[index].updatedAt = now()
        persist()
    }

    private func persist() {
        try? store.save(PersistedResubmitState(moves: moves), now: now())
    }
}

/// Why a manual **Move to…** could not be started; `message` is shown to the user.
public struct ManualMoveError: Error, Equatable, Sendable {
    public var message: String
}

/// Why a Jobs-tab **Cancel job** could not be completed; `message` is shown in the row.
public struct CancelJobError: Error, Equatable, Sendable {
    public var message: String
}
