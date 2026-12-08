#if os(Linux)
import OpenCombine
#else
import Combine
#endif
import Foundation

/// User-facing notification payload emitted by `AutoDebugCoordinator` for macOS alert presentation.
public struct AutoDebugNotification: Equatable, Sendable {
    public var title: String
    public var body: String
    public var sessionID: UUID?
    public var promptsToDebug: Bool

    public init(
        title: String,
        body: String,
        sessionID: UUID? = nil,
        promptsToDebug: Bool = false
    ) {
        self.title = title
        self.body = body
        self.sessionID = sessionID
        self.promptsToDebug = promptsToDebug
    }
}

/// `@MainActor` orchestrator driving failed-job detection, immediate automatic debugging or user prompts,
/// remote coding agent runs, Slurm `.sbatch` lineage tracking, `[Skip]` suppression, and SMTP emails.
@MainActor
public final class AutoDebugCoordinator: ObservableObject {
    private static let remoteCommandTimeout: TimeInterval = 20
    private static let remoteTestEmailTimeout: TimeInterval = 25
    private static let batchApproveTimeout: TimeInterval = 30

    @Published public private(set) var sessions: [DebugSession] = []
    @Published public private(set) var testEmailStatus: String?
    @Published public private(set) var pendingAgentUnavailableAlert: AgentUnavailableAlert?

    public let mailer: SummaryMailer

    private let store: DebugSessionStore
    private let transports: @Sendable (ClusterConfig) -> [ClusterTransport]
    private let notifier: @Sendable (AutoDebugNotification) -> Void
    private let now: @Sendable () -> Date
    private let maxResubmitsPerRound: Int

    private var seenEndedJobIDs: [UUID: [String]] = [:]
    private var scriptAgentSessions: [String: [CodingAgentKind: String]] = [:]
    private var activeSnapshotEndedIDs: [UUID: Set<String>] = [:]
    private var hasCompletedInitialReconcile = false
    private var inFlightInspectionJobIDs: [UUID: Set<String>] = [:]
    private var inFlightSessionIDs: Set<UUID> = []
    private var inFlightEmailSessionIDs: Set<UUID> = []
    private var sessionGenerations: [UUID: UInt64] = [:]
    private var currentRoundWatchedJobIDsBySession: [UUID: [String]] = [:]
    private var initialBatchAlreadySubmittedRoundBySession: [UUID: Int] = [:]
    private var isPollingActiveRuns = false

    /// Active (non-archived, non-terminal) debug sessions ordered most recently updated first.
    public var activeSessions: [DebugSession] {
        sessions
            .filter { !$0.isArchived && !$0.phase.isTerminal }
            .sorted(by: Self.compareSessionsNewestFirst)
    }

    /// Completed or skipped un-archived sessions displayed in history, ordered most recently updated first.
    public var historySessions: [DebugSession] {
        sessions
            .filter { !$0.isArchived && $0.phase.isTerminal }
            .sorted(by: Self.compareSessionsNewestFirst)
    }

    /// Active sessions surfaced in the `Overview` top banner (excludes passive `.watchingResubmitted`).
    public var bannerSessions: [DebugSession] {
        activeSessions.filter { session in
            if case .watchingResubmitted = session.phase {
                return false
            }
            return true
        }
    }

    /// Count of un-archived sessions requiring attention or actively running.
    public var attentionCount: Int {
        bannerSessions.count
    }

    /// `true` when at least one un-archived session has an active countdown deadline.
    public var hasPendingCountdowns: Bool {
        sessions.contains { session in
            guard !session.isArchived else { return false }
            if case .awaitingUserChoice(let deadline, _) = session.phase {
                return deadline != nil
            }
            return false
        }
    }

    /// `true` when at least one un-archived session has a detached remote debugging round running.
    public var hasActiveRemoteRuns: Bool {
        sessions.contains { session in
            guard !session.isArchived else { return false }
            if case .debugging = session.phase {
                return true
            }
            return false
        }
    }

    public init(
        store: DebugSessionStore,
        mailer: SummaryMailer,
        transports: @escaping @Sendable (ClusterConfig) -> [ClusterTransport],
        notifier: @escaping @Sendable (AutoDebugNotification) -> Void = { _ in },
        now: @escaping @Sendable () -> Date = { Date() },
        maxResubmitsPerRound: Int = 50
    ) {
        self.store = store
        self.mailer = mailer
        self.transports = transports
        self.notifier = notifier
        self.now = now
        self.maxResubmitsPerRound = max(1, maxResubmitsPerRound)

        let loaded = (try? store.load()) ?? PersistedDebugState()
        self.seenEndedJobIDs = loaded.seenEndedJobIDs
        var seededScriptSessions = loaded.scriptAgentSessions
        for session in loaded.sessions.sorted(by: { $0.updatedAt < $1.updatedAt }) {
            let persistenceKey = session.key.persistenceKey
            for agentKind in CodingAgentKind.allCases {
                guard loaded.scriptAgentSessions[persistenceKey]?[agentKind] == nil,
                      let id = session.agentSessionID(for: agentKind),
                      !id.isEmpty
                else {
                    continue
                }
                seededScriptSessions[persistenceKey, default: [:]][agentKind] = id
            }
        }
        self.scriptAgentSessions = seededScriptSessions
        // Recover transient `.preflightChecking` interrupted by restart and strip any legacy countdown deadlines.
        self.sessions = loaded.sessions.map { session in
            guard !session.isArchived else { return session }
            switch session.phase {
            case .preflightChecking(let agent):
                var recovered = session
                recovered.phase = .waitingForClusterLogin(selectedAgent: agent)
                return recovered
            case .awaitingUserChoice(let deadline, let isManual) where deadline != nil:
                var recovered = session
                recovered.phase = .awaitingUserChoice(deadline: nil, isManual: isManual)
                return recovered
            default:
                return session
            }
        }
    }

    // MARK: - Polling & Lifecycle Entry Points

    /// Reconciles cluster snapshots with baseline seeding, failure inspection, lineage routing, and completions.
    public func reconcile(clusters: [ClusterView], settings: AppSettings) async {
        var didMutate = false

        for view in clusters where view.config.enabled {
            if let snapshot = view.snapshot {
                activeSnapshotEndedIDs[view.config.id] = Set(snapshot.ended.map(\.id))
            }
        }

        if clearAnyLegacyCountdowns() {
            didMutate = true
        }

        let isInitialReconcile = !hasCompletedInitialReconcile
        hasCompletedInitialReconcile = true

        for view in clusters where view.config.enabled {
            guard let snapshot = view.snapshot else { continue }
            let clusterID = view.config.id
            let isFirstSnapshot = (seenEndedJobIDs[clusterID] == nil)
            let isLive = (view.status == .live)
            let isStartupStaleSeed = (isInitialReconcile && !isLive)

            if isFirstSnapshot || isStartupStaleSeed {
                let idsToSeed = seedableEndedIDs(
                    in: snapshot,
                    clusterID: clusterID,
                    isLive: isLive
                )
                if seedSeenEndedIDs(idsToSeed, for: clusterID, initializeIfAbsent: true) {
                    didMutate = true
                }
            } else if isLive {
                if await inspectNewLiveFailures(in: snapshot, clusterView: view, settings: settings) {
                    didMutate = true
                }
            }

            if await checkWatchingCompletions(
                for: clusterID,
                snapshot: snapshot,
                isLive: isLive,
                settings: settings
            ) {
                didMutate = true
            }
        }

        if await resumeWaitingForClusterLogin(clusters: clusters, settings: settings) {
            didMutate = true
        }

        if didMutate {
            persistState()
        }
    }

    /// Clears any legacy choice deadlines and launches waiting sessions when clusters become `.live`.
    public func tick(clusters: [ClusterView], settings: AppSettings) async {
        var didMutate = false
        if clearAnyLegacyCountdowns() {
            didMutate = true
        }
        if await resumeWaitingForClusterLogin(clusters: clusters, settings: settings) {
            didMutate = true
        }
        if didMutate {
            persistState()
        }
    }

    /// Polls all `.debugging` sessions on `.live` clusters for completion, approval, failure, or progress updates.
    public func pollActiveRuns(clusters: [ClusterView], settings: AppSettings) async {
        guard !isPollingActiveRuns else { return }
        isPollingActiveRuns = true
        defer { isPollingActiveRuns = false }

        let clustersByID = Dictionary(
            clusters.filter(\.config.enabled).map { ($0.config.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )

        var groupedRoundDirs: [UUID: [UUID: String]] = [:]
        for session in sessions where !session.isArchived {
            guard case .debugging(_, _, let remoteRoundDir, _, _) = session.phase else { continue }
            groupedRoundDirs[session.key.clusterID, default: [:]][session.id] = remoteRoundDir
        }

        var didMutate = false

        for (clusterID, roundDirsBySessionID) in groupedRoundDirs {
            guard let clusterView = clustersByID[clusterID], clusterView.status == .live else {
                continue
            }
            guard let transport = await usableTransport(for: clusterView) else {
                continue
            }

            var expectedGenerations: [UUID: UInt64] = [:]
            for sessionID in roundDirsBySessionID.keys {
                expectedGenerations[sessionID] = sessionGenerations[sessionID, default: 0]
            }

            let script = RemoteDebugRunner.pollScript(roundDirsBySessionID: roundDirsBySessionID)
            let output: String
            do {
                output = try await transport.run(script, timeout: Self.remoteCommandTimeout)
            } catch {
                // Transient poll failure/timeout must preserve existing `.debugging` state.
                continue
            }

            let statuses = RemoteDebugRunner.parsePollOutput(output)
            let metadataBySession = Self.parsePollMetadata(output)

            for (sessionID, pollStatus) in statuses {
                guard let index = sessions.firstIndex(where: { $0.id == sessionID }),
                      !sessions[index].isArchived,
                      sessionGenerations[sessionID, default: 0] == expectedGenerations[sessionID]
                else {
                    continue
                }

                if await applyPollStatus(
                    pollStatus,
                    metadata: metadataBySession[sessionID],
                    toSessionAt: index,
                    expectedGeneration: expectedGenerations[sessionID] ?? 0,
                    transport: transport,
                    settings: settings
                ) {
                    didMutate = true
                }
            }
        }

        if didMutate {
            persistState()
        }
    }

    // MARK: - User Actions

    /// Starts preflight and launch for `sessionID` using `agent`, or queues `.waitingForClusterLogin` if not `.live`.
    public func chooseAgent(
        _ sessionID: UUID,
        agent: CodingAgentKind,
        clusters: [ClusterView],
        settings: AppSettings
    ) async {
        guard let index = sessions.firstIndex(where: { $0.id == sessionID }),
              !sessions[index].isArchived,
              !inFlightSessionIDs.contains(sessionID)
        else {
            return
        }

        switch sessions[index].phase {
        case .awaitingUserChoice, .waitingForClusterLogin, .agentUnavailable:
            break
        default:
            return
        }

        clearAgentUnavailableAlertIfMatching(sessionID)

        guard let clusterView = enabledLiveCluster(for: sessions[index].key.clusterID, in: clusters) else {
            transitionToWaitingForClusterLogin(at: index, agent: agent)
            persistState()
            return
        }

        await startAgent(sessionID: sessionID, agent: agent, clusterView: clusterView, settings: settings)
    }

    /// Skips auto-debugging for `sessionID`, keeping it unarchived with batch suppression metadata.
    public func skip(_ sessionID: UUID) {
        guard let index = sessions.firstIndex(where: { $0.id == sessionID }),
              !sessions[index].isArchived
        else {
            return
        }
        clearAgentUnavailableAlertIfMatching(sessionID)
        bumpGeneration(for: sessionID)
        applySuppressionAndPhase(at: index, phase: .skipped(reason: "Skipped by user"))
        persistState()
    }

    /// Cancels an active or pending debug session and kills any detached remote runner when `.live`.
    public func cancelRun(_ sessionID: UUID, clusters: [ClusterView]) async {
        guard let index = sessions.firstIndex(where: { $0.id == sessionID }),
              !sessions[index].isArchived
        else {
            return
        }
        clearAgentUnavailableAlertIfMatching(sessionID)

        switch sessions[index].phase {
        case .awaitingUserChoice, .waitingForClusterLogin, .preflightChecking, .agentUnavailable:
            bumpGeneration(for: sessionID)
            applySuppressionAndPhase(at: index, phase: .skipped(reason: "Cancelled by user"))
            persistState()

        case .debugging:
            guard !inFlightSessionIDs.contains(sessionID),
                  let clusterView = enabledLiveCluster(for: sessions[index].key.clusterID, in: clusters)
            else {
                return
            }

            let expectedGeneration = sessionGenerations[sessionID, default: 0]
            inFlightSessionIDs.insert(sessionID)
            defer { inFlightSessionIDs.remove(sessionID) }

            guard let transport = await usableTransport(for: clusterView),
                  let postProbeIndex = validSessionIndex(sessionID, expectedGeneration: expectedGeneration),
                  case .debugging(_, _, let remoteRoundDir, _, _) = sessions[postProbeIndex].phase
            else {
                return
            }

            let script = RemoteDebugRunner.cancelScript(remoteRoundDir: remoteRoundDir)
            do {
                _ = try await transport.run(script, timeout: Self.remoteCommandTimeout)
            } catch {
                return
            }

            guard let currentIndex = validSessionIndex(sessionID, expectedGeneration: expectedGeneration),
                  case .debugging = sessions[currentIndex].phase
            else {
                return
            }
            bumpGeneration(for: sessionID)
            applySuppressionAndPhase(at: currentIndex, phase: .skipped(reason: "Cancelled by user"))
            persistState()

        case .awaitingBatchApproval, .watchingResubmitted, .completed, .skipped, .needsHumanAttention:
            return
        }
    }

    /// Approves queued batch resubmission (`> maxResubmitsPerRound` tasks), mails summary once, and watches jobs.
    public func approveBatchResubmit(
        _ sessionID: UUID,
        clusters: [ClusterView],
        settings: AppSettings
    ) async {
        guard let index = sessions.firstIndex(where: { $0.id == sessionID }),
              !sessions[index].isArchived,
              !inFlightSessionIDs.contains(sessionID),
              case .awaitingBatchApproval = sessions[index].phase,
              let clusterView = enabledLiveCluster(for: sessions[index].key.clusterID, in: clusters)
        else {
            return
        }

        let expectedGeneration = sessionGenerations[sessionID, default: 0]
        inFlightSessionIDs.insert(sessionID)
        defer { inFlightSessionIDs.remove(sessionID) }

        guard let transport = await usableTransport(for: clusterView),
              let postProbeIndex = validSessionIndex(sessionID, expectedGeneration: expectedGeneration),
              case .awaitingBatchApproval(_, let round, let remoteRoundDir, let summary) = sessions[postProbeIndex].phase
        else {
            return
        }

        let initialAlreadySubmitted = isInitialBatchAlreadySubmitted(
            for: sessions[postProbeIndex],
            round: round,
            summary: summary
        )
        var submittedIDs: [String] = []

        if !initialAlreadySubmitted {
            let approveScript = RemoteDebugRunner.approveBatchScript(remoteRoundDir: remoteRoundDir)
            do {
                let output = try await transport.run(approveScript, timeout: Self.batchApproveTimeout)
                submittedIDs = try RemoteDebugRunner.parseBatchSubmitOutput(output)
            } catch is ClusterError {
                return
            } catch {
                guard let currentIndex = validSessionIndex(sessionID, expectedGeneration: expectedGeneration) else {
                    return
                }
                let reason = "Batch resubmission failed: \(error.localizedDescription)"
                applySuppressionAndPhase(at: currentIndex, phase: .needsHumanAttention(reason: reason))
                await deliverOutcomeEmail(
                    for: currentIndex,
                    summary: summary,
                    outcomeLabel: "failed",
                    settings: settings,
                    allowResendAfterSent: true
                )
                persistState()
                return
            }
        }

        guard var currentIndex = validSessionIndex(sessionID, expectedGeneration: expectedGeneration),
              case .awaitingBatchApproval = sessions[currentIndex].phase
        else {
            return
        }

        let launchedSet: Set<String>
        if !sessions[currentIndex].launchedTaskIDs.isEmpty {
            launchedSet = Set(sessions[currentIndex].launchedTaskIDs)
        } else if initialAlreadySubmitted, let fixCompletedAt = sessions[currentIndex].fixCompletedAt {
            launchedSet = Set(
                sessions[currentIndex].attachedTasks
                    .filter { task in
                        let ts = task.endTime ?? task.submitTime
                        return ts.map { $0 <= fixCompletedAt } ?? false
                    }
                    .map(\.jobID)
            )
        } else if !initialAlreadySubmitted {
            launchedSet = Set(sessions[currentIndex].attachedTasks.map(\.jobID))
        } else {
            launchedSet = []
        }

        let alreadySubmittedSources = Set(sessions[currentIndex].resubmittedSourceJobIDs)
        let lateTasks = sessions[currentIndex].attachedTasks.filter {
            !launchedSet.contains($0.jobID) && !alreadySubmittedSources.contains($0.jobID)
        }

        if !lateTasks.isEmpty {
            let latePlan = SbatchCommandBuilder.buildResubmitPlan(for: lateTasks, maxTasksPerRound: Int.max)
            if !latePlan.commands.isEmpty {
                do {
                    let lateOut = try await transport.run(
                        RemoteDebugRunner.submitCommandsScript(latePlan.commands),
                        timeout: Self.batchApproveTimeout
                    )
                    let lateIDs = try RemoteDebugRunner.parseBatchSubmitOutput(lateOut)
                    submittedIDs.append(contentsOf: lateIDs)
                } catch is ClusterError {
                    return
                } catch {
                    guard let refreshedIndex = validSessionIndex(sessionID, expectedGeneration: expectedGeneration) else {
                        return
                    }
                    seedCurrentRoundWatchedJobIDsIfEmpty(
                        from: sessions[refreshedIndex],
                        round: round,
                        summary: summary
                    )
                    appendResubmittedJobIDs(submittedIDs, at: refreshedIndex)
                    appendRoundResubmittedJobIDs(submittedIDs, round: round, at: refreshedIndex)
                    appendCurrentRoundWatchedJobIDs(submittedIDs, for: sessionID)
                    let reason = "Partial batch resubmission failed on late tasks: \(error.localizedDescription)"
                    applySuppressionAndPhase(at: refreshedIndex, phase: .needsHumanAttention(reason: reason))
                    await deliverOutcomeEmail(
                        for: refreshedIndex,
                        summary: summary,
                        outcomeLabel: "failed",
                        settings: settings,
                        allowResendAfterSent: true
                    )
                    persistState()
                    return
                }
            }
        }

        guard let refreshedIndex = validSessionIndex(sessionID, expectedGeneration: expectedGeneration),
              case .awaitingBatchApproval = sessions[refreshedIndex].phase
        else {
            return
        }
        currentIndex = refreshedIndex

        seedCurrentRoundWatchedJobIDsIfEmpty(
            from: sessions[currentIndex],
            round: round,
            summary: summary
        )
        appendResubmittedJobIDs(submittedIDs, at: currentIndex)
        appendCurrentRoundWatchedJobIDs(submittedIDs, for: sessionID)
        recordResubmittedSourceJobIDs(sessions[currentIndex].attachedTasks.map(\.jobID), at: currentIndex)

        var updatedSummary = summary
        if updatedSummary.remoteRoundDir == nil {
            updatedSummary.remoteRoundDir = remoteRoundDir
        }
        let existingRoundIDs = sessions[currentIndex].rounds.last(where: { $0.round == round })?.resubmittedJobIDs ?? []
        updatedSummary.resubmittedJobIDs = Self.mergingUniqueJobIDs(
            existingRoundIDs + summary.resubmittedJobIDs,
            with: submittedIDs
        )
        upsertRoundSummary(updatedSummary, at: currentIndex)

        sessions[currentIndex].phase = .watchingResubmitted
        sessions[currentIndex].updatedAt = now()
        let fixedNotification = Self.fixedAndResubmittedNotification(
            for: sessions[currentIndex],
            agent: updatedSummary.agent,
            round: round,
            resubmittedJobIDs: updatedSummary.resubmittedJobIDs,
            rootCause: updatedSummary.rootCause
        )

        await deliverOutcomeEmail(
            for: currentIndex,
            summary: updatedSummary,
            outcomeLabel: "fixed",
            settings: settings,
            allowResendAfterSent: true
        )
        notifier(fixedNotification)
        persistState()
    }

    /// Restores the remote backup from the last completed round and moves the session to `.skipped`.
    public func revertFix(_ sessionID: UUID, clusters: [ClusterView]) async {
        guard let index = sessions.firstIndex(where: { $0.id == sessionID }),
              !sessions[index].isArchived,
              !inFlightSessionIDs.contains(sessionID),
              Self.isRevertiblePhase(sessions[index].phase)
        else {
            return
        }

        let roundDir: String?
        if case .awaitingBatchApproval(_, _, let dir, _) = sessions[index].phase {
            roundDir = dir
        } else {
            roundDir = sessions[index].rounds.last(where: { $0.remoteRoundDir?.isEmpty == false })?.remoteRoundDir
        }

        guard let remoteRoundDir = roundDir,
              !remoteRoundDir.isEmpty,
              let clusterView = enabledLiveCluster(for: sessions[index].key.clusterID, in: clusters)
        else {
            return
        }

        let expectedGeneration = sessionGenerations[sessionID, default: 0]
        inFlightSessionIDs.insert(sessionID)
        defer { inFlightSessionIDs.remove(sessionID) }

        guard let transport = await usableTransport(for: clusterView),
              let postProbeIndex = validSessionIndex(sessionID, expectedGeneration: expectedGeneration),
              Self.isRevertiblePhase(sessions[postProbeIndex].phase)
        else {
            return
        }

        do {
            _ = try await transport.run(
                RemoteDebugRunner.revertFixScript(remoteRoundDir: remoteRoundDir),
                timeout: Self.remoteCommandTimeout
            )
        } catch {
            return
        }

        guard let currentIndex = validSessionIndex(sessionID, expectedGeneration: expectedGeneration),
              Self.isRevertiblePhase(sessions[currentIndex].phase)
        else {
            return
        }
        bumpGeneration(for: sessionID)
        applySuppressionAndPhase(at: currentIndex, phase: .skipped(reason: "Fix reverted by user"))
        persistState()
    }

    /// Re-attempts summary email delivery for `sessionID`.
    public func resendEmail(_ sessionID: UUID, settings: AppSettings) async {
        guard let index = sessions.firstIndex(where: { $0.id == sessionID }),
              !inFlightEmailSessionIDs.contains(sessionID)
        else {
            return
        }

        let summary = sessions[index].rounds.last
        let outcomeLabel: String
        if case .needsHumanAttention = sessions[index].phase {
            outcomeLabel = "needs human attention"
        } else {
            outcomeLabel = summary?.verdict ?? Self.fallbackOutcomeLabel(for: sessions[index].phase)
        }
        await deliverOutcomeEmail(
            for: index,
            summary: summary,
            outcomeLabel: outcomeLabel,
            settings: settings,
            allowResendAfterSent: true
        )
        persistState()
    }

    /// Hides `sessionID` from `activeSessions`/`historySessions` while retaining `< 14d` suppression metadata.
    public func dismiss(_ sessionID: UUID) {
        guard let index = sessions.firstIndex(where: { $0.id == sessionID }) else { return }
        clearAgentUnavailableAlertIfMatching(sessionID)
        bumpGeneration(for: sessionID)
        sessions[index].isArchived = true
        sessions[index].updatedAt = now()
        persistState()
    }

    /// Clears the currently displayed in-app agent-unavailable error prompt.
    public func dismissAgentUnavailableAlert() {
        pendingAgentUnavailableAlert = nil
    }

    private func clearAgentUnavailableAlertIfMatching(_ sessionID: UUID) {
        if pendingAgentUnavailableAlert?.sessionID == sessionID {
            pendingAgentUnavailableAlert = nil
        }
    }

    /// Opens a manual no-countdown debug prompt for any `.failed`, `.timeout`, or `.outOfMemory` job.
    public func startManualDebug(
        cluster: ClusterConfig,
        job: EndedJob,
        clusters: [ClusterView],
        settings: AppSettings
    ) async {
        guard job.isManualDebugEligible,
              let clusterView = enabledLiveCluster(for: cluster.id, in: clusters),
              !(inFlightInspectionJobIDs[cluster.id]?.contains(job.id) ?? false)
        else {
            return
        }

        inFlightInspectionJobIDs[cluster.id, default: []].insert(job.id)
        defer { inFlightInspectionJobIDs[cluster.id]?.remove(job.id) }

        guard let transport = await usableTransport(for: clusterView) else {
            return
        }

        let inspected: [InspectedJobResult]
        do {
            inspected = try await SlurmJobInspector.inspect(
                jobs: [job],
                username: cluster.username,
                transport: transport,
                timeout: Self.remoteCommandTimeout
            )
        } catch {
            return
        }

        _ = seedSeenEndedIDs([job.id], for: cluster.id)

        guard let result = inspected.first else { return }
        switch result {
        case .ineligible(_, let reason):
            let ineligibleKey = SessionKey(clusterID: cluster.id, canonicalScriptPath: "(ineligible:\(job.id))")
            let currentNow = now()
            let session = DebugSession(
                key: ineligibleKey,
                clusterName: cluster.name,
                clusterUsername: cluster.username,
                workDir: "",
                editRoot: "",
                currentRound: 1,
                maxRounds: max(1, settings.maxAutoDebugRounds),
                phase: .needsHumanAttention(reason: reason),
                createdAt: currentNow,
                updatedAt: currentNow
            )
            sessions.append(session)
            persistState()

        case .eligible(let task):
            let key = SessionKey(clusterID: cluster.id, canonicalScriptPath: task.canonicalScriptPath)
            clearMatchingSuppression(for: task, key: key)

            if let openIndex = openSessionIndex(for: key) {
                attachTask(task, toSessionAt: openIndex)
                sessions[openIndex].updatedAt = now()
                persistState()
                return
            }

            archivePriorStoppedOrTerminalSessions(for: key)

            let currentNow = now()
            let newSession = DebugSession(
                key: key,
                clusterName: cluster.name,
                clusterUsername: cluster.username,
                workDir: task.workDir,
                editRoot: task.editRoot,
                currentRound: 1,
                maxRounds: max(1, settings.maxAutoDebugRounds),
                phase: .awaitingUserChoice(deadline: nil, isManual: true),
                attachedTasks: [task],
                agentSessionIDsByAgent: settings.shareSessionPerScript ? sharedAgentSessionIDs(for: key) : [:],
                emailState: .pending,
                createdAt: currentNow,
                updatedAt: currentNow
            )
            sessions.append(newSession)
            persistState()
        }
    }

    /// Sends a test summary email via a live cluster login node when available, falling back to local SMTP.
    public func sendTestEmail(clusters: [ClusterView] = [], settings: AppSettings) async {
        let recipient = settings.notificationEmail.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !recipient.isEmpty else {
            testEmailStatus = "Enter a notification email address first."
            return
        }

        testEmailStatus = "Sending test email..."
        let subject = "[Slurm Monitor] Test notification email"
        let body = """
        This is a test notification from Slurm Monitor Auto-Debug.
        Timestamp: \(now().formatted(.iso8601))
        """

        if let remoteConfig = mailer.remoteDeliveryConfig(for: settings) {
            for clusterView in clusters where clusterView.config.enabled && clusterView.status == .live {
                guard let transport = await usableTransport(for: clusterView) else { continue }
                let script = RemoteDebugRunner.remoteTestEmailScript(
                    config: remoteConfig,
                    subject: subject,
                    body: body
                )
                let remoteResult: Result<Void, MailerError>
                do {
                    let output = try await transport.run(script, timeout: Self.remoteTestEmailTimeout)
                    remoteResult = RemoteDebugRunner.parseRemoteTestEmailOutput(output)
                } catch {
                    remoteResult = .failure(.commandFailed(error.localizedDescription))
                }

                switch remoteResult {
                case .success:
                    testEmailStatus = "Test email sent from \(clusterView.config.name) to \(recipient)."
                    return
                case .failure(let remoteError):
                    let remoteReason = Self.describeMailerError(remoteError)
                    let fallbackResult = await mailer.send(
                        to: recipient,
                        settings: settings,
                        subject: subject,
                        body: body
                    )
                    switch fallbackResult {
                    case .success:
                        testEmailStatus = "Remote send on \(clusterView.config.name) failed (\(remoteReason)); sent via Mac fallback to \(recipient)."
                    case .failure:
                        testEmailStatus = "Failed on \(clusterView.config.name): \(remoteReason)"
                    }
                    return
                }
            }
        }

        let result = await mailer.send(
            to: recipient,
            settings: settings,
            subject: subject,
            body: body
        )

        switch result {
        case .success:
            testEmailStatus = "Test email sent to \(recipient)."
        case .failure(let error):
            testEmailStatus = "Failed: \(Self.describeMailerError(error))"
        }
    }

    // MARK: - Private Inspection & Routing

    private func inspectNewLiveFailures(
        in snapshot: ClusterSnapshot,
        clusterView: ClusterView,
        settings: AppSettings
    ) async -> Bool {
        let clusterID = clusterView.config.id
        let seenSet = Set(seenEndedJobIDs[clusterID] ?? [])
        let inFlightSet = inFlightInspectionJobIDs[clusterID] ?? []
        let unseen = snapshot.ended.filter { !seenSet.contains($0.id) && !inFlightSet.contains($0.id) }
        guard !unseen.isEmpty else { return false }

        let eligibleJobs = unseen.filter(\.isAutoDebugEligibleBugFailure)
        let nonEligibleJobs = unseen.filter { !$0.isAutoDebugEligibleBugFailure }
        var didMutate = seedSeenEndedIDs(nonEligibleJobs.map(\.id), for: clusterID)

        let watchedIDs = activeWatchedJobIDs(for: clusterID)
        let nonAutoDebugFailures = nonEligibleJobs.filter { isNonAutoDebugFailure($0, watchedIDs: watchedIDs) }
        if !nonAutoDebugFailures.isEmpty {
            notifyNonAutoDebugFailures(nonAutoDebugFailures, clusterName: clusterView.config.name)
        }

        guard !eligibleJobs.isEmpty else { return didMutate }

        if await inspectAndRoute(jobs: eligibleJobs, clusterView: clusterView, settings: settings) {
            didMutate = true
        }
        return didMutate
    }

    private func inspectAndRoute(
        jobs: [EndedJob],
        clusterView: ClusterView,
        settings: AppSettings
    ) async -> Bool {
        guard !jobs.isEmpty else { return false }

        let clusterID = clusterView.config.id
        let alreadyInFlight = inFlightInspectionJobIDs[clusterID] ?? []
        let jobsToInspect = jobs.filter { !alreadyInFlight.contains($0.id) }
        guard !jobsToInspect.isEmpty else { return false }

        let inspectIDs = jobsToInspect.map(\.id)
        inFlightInspectionJobIDs[clusterID, default: []].formUnion(inspectIDs)
        defer {
            inFlightInspectionJobIDs[clusterID]?.subtract(inspectIDs)
        }

        guard let transport = await usableTransport(for: clusterView) else {
            return false
        }

        let inspected: [InspectedJobResult]
        do {
            inspected = try await SlurmJobInspector.inspect(
                jobs: jobsToInspect,
                username: clusterView.config.username,
                transport: transport,
                timeout: Self.remoteCommandTimeout
            )
        } catch {
            // Preserve unseen IDs for retry on the next `.live` refresh without touching existing sessions.
            return false
        }

        var didMutate = seedSeenEndedIDs(inspectIDs, for: clusterID)
        let jobsByID = Dictionary(jobsToInspect.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let watchedIDs = activeWatchedJobIDs(for: clusterID)

        var eligibleSpecs: [FailedTaskSpec] = []
        var ineligibleFailures: [(job: EndedJob, reason: String)] = []
        for result in inspected {
            switch result {
            case .eligible(let spec):
                eligibleSpecs.append(spec)
            case .ineligible(let jobID, let reason):
                if !Self.jobMatchesAnyResubmittedID(jobID, resubmittedIDs: watchedIDs),
                   let endedJob = jobsByID[jobID] {
                    ineligibleFailures.append((endedJob, reason))
                }
            }
        }

        if !ineligibleFailures.isEmpty {
            notifyIneligibleFailures(ineligibleFailures, clusterName: clusterView.config.name)
        }

        if !eligibleSpecs.isEmpty {
            if await routeFailedTasks(eligibleSpecs, clusterView: clusterView, transport: transport, settings: settings) {
                didMutate = true
            }
        }
        return didMutate
    }

    private func routeFailedTasks(
        _ tasks: [FailedTaskSpec],
        clusterView: ClusterView,
        transport: ClusterTransport,
        settings: AppSettings
    ) async -> Bool {
        var didMutate = false
        var newlyCreatedSessionIDs: [UUID] = []
        var reopenedRoundTwoSessionIDs: [UUID] = []
        var pendingDirectResubmitsBySession: [UUID: [FailedTaskSpec]] = [:]
        var pendingNeedsHumanAttentionEmails: [(sessionID: UUID, reason: String)] = []

        for task in tasks {
            let key = SessionKey(clusterID: clusterView.config.id, canonicalScriptPath: task.canonicalScriptPath)

            let matchesOpenResubmitted: Bool
            if let openIndex = openSessionIndex(for: key) {
                matchesOpenResubmitted = Self.taskMatchesResubmittedIDs(task, session: sessions[openIndex])
            } else {
                matchesOpenResubmitted = false
            }

            if !matchesOpenResubmitted, let suppressedIndex = matchingSuppressedSessionIndex(for: task, key: key) {
                sessions[suppressedIndex].suppressedCount += 1
                sessions[suppressedIndex].updatedAt = now()
                didMutate = true
                continue
            }

            if let openIndex = openSessionIndex(for: key) {
                attachTask(task, toSessionAt: openIndex)
                sessions[openIndex].updatedAt = now()
                didMutate = true

                switch sessions[openIndex].phase {
                case .watchingResubmitted:
                    if isPostFix(task, in: sessions[openIndex]) {
                        if handlePostFixFailure(
                            task,
                            at: openIndex,
                            reopenedRoundTwoSessionIDs: &reopenedRoundTwoSessionIDs
                        ) {
                            let reason: String
                            if case .needsHumanAttention(let r) = sessions[openIndex].phase {
                                reason = r
                            } else {
                                reason = "Needs human attention"
                            }
                            pendingNeedsHumanAttentionEmails.append((sessions[openIndex].id, reason))
                        }
                    } else {
                        pendingDirectResubmitsBySession[sessions[openIndex].id, default: []].append(task)
                    }

                case .awaitingBatchApproval:
                    if isPostFix(task, in: sessions[openIndex]) {
                        if handlePostFixFailure(
                            task,
                            at: openIndex,
                            reopenedRoundTwoSessionIDs: &reopenedRoundTwoSessionIDs
                        ) {
                            let reason: String
                            if case .needsHumanAttention(let r) = sessions[openIndex].phase {
                                reason = r
                            } else {
                                reason = "Needs human attention"
                            }
                            pendingNeedsHumanAttentionEmails.append((sessions[openIndex].id, reason))
                        }
                    }

                case .awaitingUserChoice, .waitingForClusterLogin, .preflightChecking, .agentUnavailable, .debugging:
                    break

                case .completed, .skipped, .needsHumanAttention:
                    break
                }
                continue
            }

            archivePriorStoppedOrTerminalSessions(for: key)

            let currentNow = now()
            let newSession = DebugSession(
                key: key,
                clusterName: clusterView.config.name,
                clusterUsername: clusterView.config.username,
                workDir: task.workDir,
                editRoot: task.editRoot,
                currentRound: 1,
                maxRounds: max(1, settings.maxAutoDebugRounds),
                phase: .awaitingUserChoice(deadline: nil, isManual: false),
                attachedTasks: [task],
                agentSessionIDsByAgent: settings.shareSessionPerScript ? sharedAgentSessionIDs(for: key) : [:],
                emailState: .pending,
                createdAt: currentNow,
                updatedAt: currentNow
            )
            sessions.append(newSession)
            newlyCreatedSessionIDs.append(newSession.id)
            didMutate = true
        }

        for sessionID in newlyCreatedSessionIDs {
            guard let index = sessions.firstIndex(where: { $0.id == sessionID }),
                  !sessions[index].isArchived,
                  case .awaitingUserChoice = sessions[index].phase
            else {
                continue
            }
            let summaryText = Self.taskSummaryText(for: sessions[index])
            if settings.autoDebugEnabled {
                let agent = settings.defaultCodingAgent
                notifier(
                    AutoDebugNotification(
                        title: "Job failed on \(clusterView.config.name)",
                        body: "\(summaryText) — automatic debugging triggered with \(agent.displayName).",
                        sessionID: sessionID,
                        promptsToDebug: false
                    )
                )
                await startAgent(sessionID: sessionID, agent: agent, clusterView: clusterView, settings: settings)
            } else {
                notifier(
                    AutoDebugNotification(
                        title: "Job failed on \(clusterView.config.name)",
                        body: "\(summaryText) — automatic debugging not triggered. Choose Codex or Grok Build to debug.",
                        sessionID: sessionID,
                        promptsToDebug: true
                    )
                )
            }
            didMutate = true
        }

        for sessionID in reopenedRoundTwoSessionIDs {
            guard let index = sessions.firstIndex(where: { $0.id == sessionID }),
                  !sessions[index].isArchived,
                  case .awaitingUserChoice = sessions[index].phase
            else {
                continue
            }
            let round = sessions[index].currentRound
            let maxRounds = sessions[index].maxRounds
            let lastTask = sessions[index].attachedTasks.last
            let jobID = lastTask?.jobID ?? "job"
            let exitCode = lastTask?.exitCode ?? "?"
            if settings.autoDebugEnabled {
                let agent = sessions[index].rounds.last?.agent ?? settings.defaultCodingAgent
                notifier(
                    AutoDebugNotification(
                        title: "Resubmitted job failed on \(sessions[index].clusterName)",
                        body: "\(sessions[index].key.scriptDisplayName) (\(jobID), exit \(exitCode)) — Round \(round)/\(maxRounds) automatic debugging triggered with \(agent.displayName).",
                        sessionID: sessionID,
                        promptsToDebug: false
                    )
                )
                await startAgent(sessionID: sessionID, agent: agent, clusterView: clusterView, settings: settings)
            } else {
                notifier(
                    AutoDebugNotification(
                        title: "Resubmitted job failed on \(sessions[index].clusterName)",
                        body: "\(sessions[index].key.scriptDisplayName) (\(jobID), exit \(exitCode)) — Round \(round)/\(maxRounds) (automatic debugging not triggered). Choose Codex or Grok Build to continue.",
                        sessionID: sessionID,
                        promptsToDebug: true
                    )
                )
            }
            didMutate = true
        }

        for (sessionID, preFixTasks) in pendingDirectResubmitsBySession {
            guard let index = sessions.firstIndex(where: { $0.id == sessionID }),
                  !sessions[index].isArchived,
                  case .watchingResubmitted = sessions[index].phase
            else {
                continue
            }

            let plan = SbatchCommandBuilder.buildResubmitPlan(
                for: preFixTasks,
                maxTasksPerRound: maxResubmitsPerRound
            )

            if plan.requiresManualApproval {
                let fallbackSummary = sessions[index].rounds.last ?? DebugRoundSummary(
                    round: sessions[index].currentRound,
                    agent: .codex,
                    verdict: "fixed",
                    rootCause: "Pre-fix batch requires manual approval",
                    summary: "Additional pre-fix tasks exceed automatic resubmission threshold.",
                    completedAt: now()
                )
                let roundDir = fallbackSummary.remoteRoundDir ?? ""
                sessions[index].phase = .awaitingBatchApproval(
                    agent: fallbackSummary.agent,
                    round: sessions[index].currentRound,
                    remoteRoundDir: roundDir,
                    summary: fallbackSummary
                )
                sessions[index].updatedAt = now()
                didMutate = true
                continue
            }

            guard !plan.commands.isEmpty else { continue }

            let expectedGeneration = sessionGenerations[sessionID, default: 0]
            do {
                let script = RemoteDebugRunner.submitCommandsScript(plan.commands)
                let output = try await transport.run(script, timeout: Self.remoteCommandTimeout)
                let newJobIDs = try RemoteDebugRunner.parseBatchSubmitOutput(output)

                guard let currentIndex = validSessionIndex(sessionID, expectedGeneration: expectedGeneration),
                      case .watchingResubmitted = sessions[currentIndex].phase
                else {
                    continue
                }
                if currentRoundWatchedJobIDsBySession[sessionID]?.isEmpty ?? true {
                    let seed = watchedJobIDsForCurrentRound(of: sessions[currentIndex])
                    currentRoundWatchedJobIDsBySession[sessionID] = seed
                }
                appendResubmittedJobIDs(newJobIDs, at: currentIndex)
                appendRoundResubmittedJobIDs(
                    newJobIDs,
                    round: sessions[currentIndex].currentRound,
                    at: currentIndex
                )
                appendCurrentRoundWatchedJobIDs(newJobIDs, for: sessionID)
                recordResubmittedSourceJobIDs(preFixTasks.map(\.jobID), at: currentIndex)
                sessions[currentIndex].updatedAt = now()
                didMutate = true
            } catch is ClusterError {
                // Transient SSH error leaves `.watchingResubmitted` intact.
                continue
            } catch {
                guard let currentIndex = validSessionIndex(sessionID, expectedGeneration: expectedGeneration) else {
                    continue
                }
                let reason = "Pre-fix sibling resubmission failed: \(error.localizedDescription)"
                applySuppressionAndPhase(at: currentIndex, phase: .needsHumanAttention(reason: reason))
                await deliverOutcomeEmail(
                    for: currentIndex,
                    summary: sessions[currentIndex].rounds.last,
                    outcomeLabel: "failed",
                    settings: settings
                )
                didMutate = true
            }
        }

        for item in pendingNeedsHumanAttentionEmails {
            guard let index = sessions.firstIndex(where: { $0.id == item.sessionID }),
                  !sessions[index].isArchived,
                  case .needsHumanAttention = sessions[index].phase
            else {
                continue
            }
            await deliverOutcomeEmail(
                for: index,
                summary: sessions[index].rounds.last,
                outcomeLabel: "needs human attention",
                settings: settings
            )
            didMutate = true
        }

        return didMutate
    }

    /// Handles a post-fix failure for `watchingResubmitted` / `awaitingBatchApproval`. Returns `true` if transitioned to `.needsHumanAttention`.
    private func handlePostFixFailure(
        _ task: FailedTaskSpec,
        at index: Int,
        reopenedRoundTwoSessionIDs: inout [UUID]
    ) -> Bool {
        let sessionID = sessions[index].id
        if sessions[index].currentRound < sessions[index].maxRounds {
            sessions[index].currentRound += 1
            sessions[index].emailState = .pending
            currentRoundWatchedJobIDsBySession[sessionID] = []
            initialBatchAlreadySubmittedRoundBySession.removeValue(forKey: sessionID)
            sessions[index].phase = .awaitingUserChoice(deadline: nil, isManual: false)
            sessions[index].updatedAt = now()
            if !reopenedRoundTwoSessionIDs.contains(sessionID) {
                reopenedRoundTwoSessionIDs.append(sessionID)
            }
            return false
        }

        let reason = "Failed again after Round \(sessions[index].currentRound) of \(sessions[index].maxRounds) (job \(task.jobID), exit \(task.exitCode))"
        applySuppressionAndPhase(at: index, phase: .needsHumanAttention(reason: reason))
        notifier(
            AutoDebugNotification(
                title: "Needs attention on \(sessions[index].clusterName)",
                body: "\(sessions[index].key.scriptDisplayName): \(reason)",
                sessionID: sessionID
            )
        )
        return true
    }

    private func activeWatchedJobIDs(for clusterID: UUID) -> Set<String> {
        Set(
            sessions
                .filter { !$0.isArchived && $0.key.clusterID == clusterID }
                .flatMap { session -> [String] in
                    guard case .watchingResubmitted = session.phase else { return [] }
                    return watchedJobIDsForCurrentRound(of: session)
                }
        )
    }

    private func isNonAutoDebugFailure(_ job: EndedJob, watchedIDs: Set<String>) -> Bool {
        guard !job.isAutoDebugEligibleBugFailure,
              !Self.jobMatchesAnyResubmittedID(job.id, resubmittedIDs: watchedIDs),
              job.state == .failed || job.state == .timeout || job.state == .outOfMemory
        else {
            return false
        }
        if job.rawStatePrimaryToken == "FAILED"
            && job.exitCode.trimmingCharacters(in: .whitespacesAndNewlines) == "0:0" {
            return false
        }
        return true
    }

    private func notifyNonAutoDebugFailures(_ jobs: [EndedJob], clusterName: String) {
        guard let first = jobs.first else { return }
        let stateLabel = first.rawState ?? first.state.rawValue.uppercased()
        if jobs.count == 1 {
            notifier(
                AutoDebugNotification(
                    title: "Job failed on \(clusterName)",
                    body: "\(first.name) (\(first.id), \(stateLabel)) — automatic debugging not triggered.",
                    sessionID: nil,
                    promptsToDebug: false
                )
            )
        } else {
            notifier(
                AutoDebugNotification(
                    title: "\(jobs.count) jobs failed on \(clusterName)",
                    body: "\(first.name) (\(first.id), \(stateLabel)) and \(jobs.count - 1) more — automatic debugging not triggered.",
                    sessionID: nil,
                    promptsToDebug: false
                )
            )
        }
    }

    private func notifyIneligibleFailures(_ failures: [(job: EndedJob, reason: String)], clusterName: String) {
        guard let first = failures.first else { return }
        if failures.count == 1 {
            notifier(
                AutoDebugNotification(
                    title: "Job failed on \(clusterName)",
                    body: "\(first.job.name) (\(first.job.id), exit \(first.job.exitCode)) — automatic debugging not triggered (\(first.reason)).",
                    sessionID: nil,
                    promptsToDebug: false
                )
            )
        } else {
            notifier(
                AutoDebugNotification(
                    title: "\(failures.count) jobs failed on \(clusterName)",
                    body: "\(first.job.name) (\(first.job.id), exit \(first.job.exitCode)) and \(failures.count - 1) more — automatic debugging not triggered (\(first.reason)).",
                    sessionID: nil,
                    promptsToDebug: false
                )
            )
        }
    }

    private static func taskSummaryText(for session: DebugSession) -> String {
        let name = session.key.scriptDisplayName
        let tasks = session.attachedTasks
        guard let first = tasks.first else {
            return name
        }
        if tasks.count == 1 {
            return "\(name) (\(first.jobID), exit \(first.exitCode))"
        }
        return "\(name) (\(tasks.count) tasks: \(first.jobID)…, exit \(first.exitCode))"
    }

    private static func fixedAndResubmittedNotification(
        for session: DebugSession,
        agent: CodingAgentKind,
        round: Int,
        resubmittedJobIDs: [String],
        rootCause: String
    ) -> AutoDebugNotification {
        let jobsText = resubmittedJobIDs.isEmpty
            ? "resubmitted"
            : "resubmitted job(s) \(resubmittedJobIDs.joined(separator: ", "))"
        let trimmedCause = rootCause.trimmingCharacters(in: .whitespacesAndNewlines)
        let causeSuffix = trimmedCause.isEmpty ? "" : " — \(trimmedCause)"
        return AutoDebugNotification(
            title: "Fixed & resubmitted on \(session.clusterName)",
            body: "\(session.key.scriptDisplayName) (\(agent.displayName) Round \(round)/\(session.maxRounds)): \(jobsText)\(causeSuffix)",
            sessionID: session.id,
            promptsToDebug: false
        )
    }

    private func checkWatchingCompletions(
        for clusterID: UUID,
        snapshot: ClusterSnapshot,
        isLive: Bool,
        settings: AppSettings
    ) async -> Bool {
        var didMutate = false
        let seenSet = Set(seenEndedJobIDs[clusterID] ?? [])
        let inFlightSet = inFlightInspectionJobIDs[clusterID] ?? []
        let candidateIDs = sessions.compactMap { session -> UUID? in
            guard !session.isArchived,
                  session.key.clusterID == clusterID,
                  case .watchingResubmitted = session.phase
            else {
                return nil
            }
            return session.id
        }

        for sessionID in candidateIDs {
            guard let index = sessions.firstIndex(where: { $0.id == sessionID }),
                  !sessions[index].isArchived,
                  sessions[index].key.clusterID == clusterID,
                  case .watchingResubmitted = sessions[index].phase
            else {
                continue
            }

            let watchedIDs = watchedJobIDsForCurrentRound(of: sessions[index])
            guard !watchedIDs.isEmpty else { continue }

            let hasActiveMatch = snapshot.active.contains { activeJob in
                Self.jobMatchesAnyResubmittedID(activeJob.id, resubmittedIDs: Set(watchedIDs))
            }
            if hasActiveMatch { continue }

            var allIDsHaveCompletedMatch = true
            var nonCompletedEndedMatch: EndedJob?

            for rid in watchedIDs {
                let matchingEnded = snapshot.ended.filter {
                    Self.jobMatchesSingleResubmittedID($0.id, resubmittedID: rid)
                }
                if matchingEnded.isEmpty {
                    allIDsHaveCompletedMatch = false
                    break
                }
                if let failedOrAbnormal = matchingEnded.first(where: { $0.state != .completed }) {
                    nonCompletedEndedMatch = failedOrAbnormal
                    break
                }
            }

            if let abnormal = nonCompletedEndedMatch {
                // Never jump straight to `.needsHumanAttention` if cluster isn't live or an eligible
                // bug failure hasn't finished inspection yet (so Round 2 recovery runs once `.live`).
                guard isLive else { continue }
                if abnormal.isAutoDebugEligibleBugFailure,
                   !seenSet.contains(abnormal.id) || inFlightSet.contains(abnormal.id) {
                    continue
                }
                let stateLabel = abnormal.rawState ?? abnormal.state.rawValue.uppercased()
                let reason = "Resubmitted job \(abnormal.id) ended with \(stateLabel)"
                let clusterName = sessions[index].clusterName
                let scriptDisplayName = sessions[index].key.scriptDisplayName
                applySuppressionAndPhase(at: index, phase: .needsHumanAttention(reason: reason))
                notifier(
                    AutoDebugNotification(
                        title: "Needs attention on \(clusterName)",
                        body: "\(scriptDisplayName): \(reason)",
                        sessionID: sessionID
                    )
                )
                await deliverOutcomeEmail(
                    for: index,
                    summary: sessions[index].rounds.last,
                    outcomeLabel: "needs human attention",
                    settings: settings
                )
                if let refreshed = sessions.firstIndex(where: { $0.id == sessionID }) {
                    sessions[refreshed].updatedAt = now()
                }
                didMutate = true
                continue
            }

            if allIDsHaveCompletedMatch {
                sessions[index].phase = .completed
                sessions[index].updatedAt = now()
                let jobsText = watchedIDs.joined(separator: ", ")
                notifier(
                    AutoDebugNotification(
                        title: "Auto-debug completed on \(sessions[index].clusterName)",
                        body: "\(sessions[index].key.scriptDisplayName) — resubmitted job(s) \(jobsText) completed.",
                        sessionID: sessionID,
                        promptsToDebug: false
                    )
                )
                didMutate = true
            }
        }

        return didMutate
    }

    // MARK: - Launch & Recovery Helpers

    private func clearAnyLegacyCountdowns() -> Bool {
        var didMutate = false
        let currentNow = now()
        for index in sessions.indices where !sessions[index].isArchived {
            if case .awaitingUserChoice(let deadline?, let isManual) = sessions[index].phase {
                _ = deadline
                sessions[index].phase = .awaitingUserChoice(deadline: nil, isManual: isManual)
                sessions[index].updatedAt = currentNow
                didMutate = true
            }
        }
        return didMutate
    }

    private func resumeWaitingForClusterLogin(clusters: [ClusterView], settings: AppSettings) async -> Bool {
        let waitingTargets = sessions.compactMap { session -> (UUID, CodingAgentKind)? in
            guard !session.isArchived,
                  !inFlightSessionIDs.contains(session.id),
                  case .waitingForClusterLogin(let agent) = session.phase
            else {
                return nil
            }
            return (session.id, agent)
        }

        var didMutate = false
        for (sessionID, agent) in waitingTargets {
            guard let index = sessions.firstIndex(where: { $0.id == sessionID }),
                  !sessions[index].isArchived,
                  case .waitingForClusterLogin = sessions[index].phase,
                  let clusterView = enabledLiveCluster(for: sessions[index].key.clusterID, in: clusters)
            else {
                continue
            }
            await startAgent(sessionID: sessionID, agent: agent, clusterView: clusterView, settings: settings)
            didMutate = true
        }
        return didMutate
    }

    private func startAgent(
        sessionID: UUID,
        agent: CodingAgentKind,
        clusterView: ClusterView,
        settings: AppSettings
    ) async {
        guard let initialIndex = sessions.firstIndex(where: { $0.id == sessionID }),
              !sessions[initialIndex].isArchived,
              !inFlightSessionIDs.contains(sessionID)
        else {
            return
        }

        let expectedGeneration = sessionGenerations[sessionID, default: 0]
        inFlightSessionIDs.insert(sessionID)
        defer { inFlightSessionIDs.remove(sessionID) }

        sessions[initialIndex].phase = .preflightChecking(agent: agent)
        sessions[initialIndex].updatedAt = now()
        persistState()

        guard let transport = await usableTransport(for: clusterView) else {
            guard let index = validSessionIndex(sessionID, expectedGeneration: expectedGeneration) else { return }
            transitionToWaitingForClusterLogin(at: index, agent: agent)
            persistState()
            return
        }

        guard let postProbeIndex = validSessionIndex(sessionID, expectedGeneration: expectedGeneration) else { return }

        let preflightScript = RemoteDebugRunner.preflightScript(
            agent: agent,
            workDir: sessions[postProbeIndex].workDir,
            allowUnsandboxedCodex: settings.allowUnsandboxedCodex
        )

        let preflightOutput: String
        do {
            preflightOutput = try await transport.run(preflightScript, timeout: Self.remoteCommandTimeout)
        } catch {
            guard let index = validSessionIndex(sessionID, expectedGeneration: expectedGeneration) else { return }
            transitionToWaitingForClusterLogin(at: index, agent: agent)
            persistState()
            return
        }

        guard let postPreflightIndex = validSessionIndex(sessionID, expectedGeneration: expectedGeneration) else { return }

        switch RemoteDebugRunner.parsePreflight(preflightOutput, agent: agent, clusterName: clusterView.config.name) {
        case .failure(let unavailableInfo):
            sessions[postPreflightIndex].phase = .agentUnavailable(unavailableInfo)
            sessions[postPreflightIndex].updatedAt = now()
            pendingAgentUnavailableAlert = AgentUnavailableAlert(
                sessionID: sessionID,
                scriptDisplayName: sessions[postPreflightIndex].key.scriptDisplayName,
                info: unavailableInfo
            )
            notifier(
                AutoDebugNotification(
                    title: "Coding agent unavailable on \(clusterView.config.name)",
                    body: unavailableInfo.reason,
                    sessionID: sessionID
                )
            )
            persistState()
            return

        case .success:
            break
        }

        let currentSession = sessions[postPreflightIndex]
        let tasksForPlan = tasksToResubmit(for: currentSession)
        let plan = SbatchCommandBuilder.buildResubmitPlan(
            for: tasksForPlan,
            maxTasksPerRound: maxResubmitsPerRound
        )
        let previousSummary = currentSession.currentRound > 1 ? currentSession.rounds.last : nil
        var launchSession = currentSession
        if currentSession.currentRound > 1 {
            launchSession.agentSessionID = currentSession.agentSessionID(for: agent)
        } else if settings.shareSessionPerScript {
            let sharedID = currentSession.agentSessionID(for: agent)
                ?? sharedAgentSessionIDs(for: currentSession.key)[agent]
            launchSession.agentSessionID = sharedID
            if let sharedID, !sharedID.isEmpty {
                launchSession.agentSessionIDsByAgent[agent] = sharedID
                sessions[postPreflightIndex].agentSessionIDsByAgent[agent] = sharedID
            }
        } else {
            launchSession.agentSessionID = nil
            launchSession.agentSessionIDsByAgent = [:]
        }
        let launchScript = RemoteDebugRunner.launchRoundScript(
            session: launchSession,
            agent: agent,
            round: currentSession.currentRound,
            plan: plan,
            allowUnsandboxedCodex: settings.allowUnsandboxedCodex,
            previousSummary: previousSummary,
            shareSessionPerScript: settings.shareSessionPerScript,
            mailConfig: mailer.remoteDeliveryConfig(for: settings)
        )

        let launchOutput: String
        do {
            launchOutput = try await transport.run(launchScript, timeout: Self.remoteCommandTimeout)
        } catch is ClusterError {
            guard let index = validSessionIndex(sessionID, expectedGeneration: expectedGeneration) else { return }
            transitionToWaitingForClusterLogin(at: index, agent: agent)
            persistState()
            return
        } catch {
            guard let index = validSessionIndex(sessionID, expectedGeneration: expectedGeneration) else { return }
            let reason = "Failed to launch remote debug runner: \(error.localizedDescription)"
            applySuppressionAndPhase(at: index, phase: .needsHumanAttention(reason: reason))
            persistState()
            return
        }

        guard let postLaunchIndex = validSessionIndex(sessionID, expectedGeneration: expectedGeneration) else {
            if let launched = try? RemoteDebugRunner.parseLaunchOutput(launchOutput) {
                _ = try? await transport.run(
                    RemoteDebugRunner.cancelScript(remoteRoundDir: launched.remoteRoundDir),
                    timeout: Self.remoteCommandTimeout
                )
            }
            return
        }

        do {
            let (pid, remoteRoundDir) = try RemoteDebugRunner.parseLaunchOutput(launchOutput)
            sessions[postLaunchIndex].launchedTaskIDs = tasksForPlan.map(\.jobID)
            sessions[postLaunchIndex].phase = .debugging(
                agent: agent,
                round: sessions[postLaunchIndex].currentRound,
                remoteRoundDir: remoteRoundDir,
                pid: pid,
                progress: "Starting detached runner"
            )
            sessions[postLaunchIndex].updatedAt = now()
            persistState()
        } catch {
            let reason = "Malformed remote launch output from \(clusterView.config.name)"
            applySuppressionAndPhase(at: postLaunchIndex, phase: .needsHumanAttention(reason: reason))
            persistState()
        }
    }

    private func applyPollStatus(
        _ pollStatus: RemotePollStatus,
        metadata: PollStatusMetadata?,
        toSessionAt initialIndex: Int,
        expectedGeneration: UInt64,
        transport: ClusterTransport,
        settings: AppSettings
    ) async -> Bool {
        let sessionID = sessions[initialIndex].id
        guard case .debugging(let agent, let round, let remoteRoundDir, let pid, let oldProgress) = sessions[initialIndex].phase else {
            return false
        }

        if let discoveredAgentSessionID = metadata?.agentSessionID, !discoveredAgentSessionID.isEmpty {
            sessions[initialIndex].agentSessionID = discoveredAgentSessionID
            sessions[initialIndex].agentSessionIDsByAgent[agent] = discoveredAgentSessionID
            scriptAgentSessions[sessions[initialIndex].key.persistenceKey, default: [:]][agent] = discoveredAgentSessionID
        }
        if let modified = metadata?.scriptModified {
            sessions[initialIndex].scriptModified = sessions[initialIndex].scriptModified || modified
        }

        switch pollStatus {
        case .running(let progress):
            guard progress != oldProgress else { return false }
            sessions[initialIndex].phase = .debugging(
                agent: agent,
                round: round,
                remoteRoundDir: remoteRoundDir,
                pid: pid,
                progress: progress
            )
            sessions[initialIndex].updatedAt = now()
            return true

        case .fixed(var summary, let resubmittedJobIDs):
            enrichSummary(&summary, metadata: metadata, remoteRoundDir: remoteRoundDir)
            summary.resubmittedJobIDs = Self.mergingUniqueJobIDs([], with: resubmittedJobIDs)
            upsertRoundSummary(summary, at: initialIndex)
            sessions[initialIndex].fixCompletedAt = summary.completedAt
            appendResubmittedJobIDs(resubmittedJobIDs, at: initialIndex)
            currentRoundWatchedJobIDsBySession[sessionID] = summary.resubmittedJobIDs
            initialBatchAlreadySubmittedRoundBySession[sessionID] = round

            let persistedLaunchedIDs = sessions[initialIndex].launchedTaskIDs
            let launchedSet = persistedLaunchedIDs.isEmpty
                ? Set(sessions[initialIndex].attachedTasks.map(\.jobID))
                : Set(persistedLaunchedIDs)
            let alreadySubmittedSources = Set(sessions[initialIndex].resubmittedSourceJobIDs)
            let latePreFixTasks = sessions[initialIndex].attachedTasks.filter {
                !launchedSet.contains($0.jobID) && !alreadySubmittedSources.contains($0.jobID)
            }
            recordResubmittedSourceJobIDs(Array(launchedSet), at: initialIndex)

            if !latePreFixTasks.isEmpty {
                let latePlan = SbatchCommandBuilder.buildResubmitPlan(
                    for: latePreFixTasks,
                    maxTasksPerRound: maxResubmitsPerRound
                )
                let combinedTaskCount = launchedSet.count + latePlan.totalTaskCount
                if latePlan.requiresManualApproval || combinedTaskCount > maxResubmitsPerRound {
                    sessions[initialIndex].phase = .awaitingBatchApproval(
                        agent: agent,
                        round: round,
                        remoteRoundDir: remoteRoundDir,
                        summary: summary
                    )
                    sessions[initialIndex].updatedAt = now()
                    _ = recordRemoteEmailSentIfPresent(for: initialIndex, metadata: metadata)
                    notifier(
                        AutoDebugNotification(
                            title: "Approval needed on \(sessions[initialIndex].clusterName)",
                            body: "\(sessions[initialIndex].key.scriptDisplayName) fix ready — approve resubmitting \(combinedTaskCount) tasks",
                            sessionID: sessionID
                        )
                    )
                    return true
                }

                if !latePlan.commands.isEmpty {
                    do {
                        let submitOut = try await transport.run(
                            RemoteDebugRunner.submitCommandsScript(latePlan.commands),
                            timeout: Self.remoteCommandTimeout
                        )
                        let lateIDs = try RemoteDebugRunner.parseBatchSubmitOutput(submitOut)
                        guard let refreshedIndex = validSessionIndex(sessionID, expectedGeneration: expectedGeneration) else {
                            return false
                        }
                        appendResubmittedJobIDs(lateIDs, at: refreshedIndex)
                        appendRoundResubmittedJobIDs(lateIDs, round: round, at: refreshedIndex)
                        appendCurrentRoundWatchedJobIDs(lateIDs, for: sessionID)
                        summary.resubmittedJobIDs = Self.mergingUniqueJobIDs(summary.resubmittedJobIDs, with: lateIDs)
                        recordResubmittedSourceJobIDs(latePreFixTasks.map(\.jobID), at: refreshedIndex)
                    } catch {
                        guard let refreshedIndex = validSessionIndex(sessionID, expectedGeneration: expectedGeneration) else {
                            return false
                        }
                        let reason = "Late pre-fix task resubmission failed: \(error.localizedDescription)"
                        applySuppressionAndPhase(at: refreshedIndex, phase: .needsHumanAttention(reason: reason))
                        await deliverOutcomeEmail(
                            for: refreshedIndex,
                            summary: summary,
                            outcomeLabel: "failed",
                            settings: settings,
                            allowResendAfterSent: true
                        )
                        return true
                    }
                }
            }

            guard let refreshedIndex = validSessionIndex(sessionID, expectedGeneration: expectedGeneration) else {
                return false
            }
            sessions[refreshedIndex].phase = .watchingResubmitted
            sessions[refreshedIndex].updatedAt = now()
            let fixedNotification = Self.fixedAndResubmittedNotification(
                for: sessions[refreshedIndex],
                agent: agent,
                round: round,
                resubmittedJobIDs: summary.resubmittedJobIDs,
                rootCause: summary.rootCause
            )
            await recordRemoteEmailOrDeliverFallback(
                for: refreshedIndex,
                metadata: metadata,
                summary: summary,
                outcomeLabel: "fixed",
                settings: settings
            )
            notifier(fixedNotification)
            return true

        case .awaitingBatchApproval(var summary):
            enrichSummary(&summary, metadata: metadata, remoteRoundDir: remoteRoundDir)
            summary.resubmittedJobIDs = []
            initialBatchAlreadySubmittedRoundBySession.removeValue(forKey: sessionID)
            currentRoundWatchedJobIDsBySession[sessionID] = []
            upsertRoundSummary(summary, at: initialIndex)
            sessions[initialIndex].fixCompletedAt = summary.completedAt
            sessions[initialIndex].phase = .awaitingBatchApproval(
                agent: agent,
                round: round,
                remoteRoundDir: remoteRoundDir,
                summary: summary
            )
            sessions[initialIndex].updatedAt = now()
            await recordRemoteEmailOrDeliverFallback(
                for: initialIndex,
                metadata: metadata,
                summary: summary,
                outcomeLabel: "awaiting approval",
                settings: settings
            )
            notifier(
                AutoDebugNotification(
                    title: "Approval needed on \(sessions[initialIndex].clusterName)",
                    body: "\(sessions[initialIndex].key.scriptDisplayName) fix ready — approve resubmitting \(sessions[initialIndex].attachedTasks.count) tasks",
                    sessionID: sessionID
                )
            )
            return true

        case .unfixable(var summary):
            enrichSummary(&summary, metadata: metadata, remoteRoundDir: remoteRoundDir)
            sessions[initialIndex].rounds.append(summary)
            let reason = summary.rootCause.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? "Agent marked failure as unfixable"
                : summary.rootCause
            applySuppressionAndPhase(at: initialIndex, phase: .needsHumanAttention(reason: reason))
            await recordRemoteEmailOrDeliverFallback(
                for: initialIndex,
                metadata: metadata,
                summary: summary,
                outcomeLabel: "unfixable",
                settings: settings
            )
            notifier(
                AutoDebugNotification(
                    title: "Needs attention on \(sessions[initialIndex].clusterName)",
                    body: "\(sessions[initialIndex].key.scriptDisplayName): \(reason)",
                    sessionID: sessionID
                )
            )
            return true

        case .failed(let error):
            if agent == .codex, !settings.allowUnsandboxedCodex, Self.isSandboxErrorMessage(error) {
                let info = AgentUnavailableInfo(
                    agent: .codex,
                    clusterName: sessions[initialIndex].clusterName,
                    reason: error,
                    remediation: "Switch to Grok Build for this session, or enable 'Allow unsandboxed Codex on restricted clusters' in Settings.",
                    isSandboxRestriction: true
                )
                sessions[initialIndex].phase = .agentUnavailable(info)
                sessions[initialIndex].updatedAt = now()
                pendingAgentUnavailableAlert = AgentUnavailableAlert(
                    sessionID: sessionID,
                    scriptDisplayName: sessions[initialIndex].key.scriptDisplayName,
                    info: info
                )
                notifier(
                    AutoDebugNotification(
                        title: "Coding agent unavailable on \(sessions[initialIndex].clusterName)",
                        body: error,
                        sessionID: sessionID
                    )
                )
                return true
            }

            let summary = DebugRoundSummary(
                round: round,
                agent: agent,
                verdict: "failed",
                rootCause: error,
                summary: error,
                remoteRoundDir: remoteRoundDir,
                completedAt: now()
            )
            sessions[initialIndex].rounds.append(summary)
            applySuppressionAndPhase(at: initialIndex, phase: .needsHumanAttention(reason: error))
            await recordRemoteEmailOrDeliverFallback(
                for: initialIndex,
                metadata: metadata,
                summary: summary,
                outcomeLabel: "failed",
                settings: settings
            )
            notifier(
                AutoDebugNotification(
                    title: "Needs attention on \(sessions[initialIndex].clusterName)",
                    body: "\(sessions[initialIndex].key.scriptDisplayName): \(error)",
                    sessionID: sessionID
                )
            )
            return true

        case .timedOut:
            let reason = "Debugging round timed out after \(RemoteDebugRunner.roundTimeoutSeconds)s (edits rolled back)"
            let summary = DebugRoundSummary(
                round: round,
                agent: agent,
                verdict: "timed_out",
                rootCause: reason,
                summary: reason,
                remoteRoundDir: remoteRoundDir,
                completedAt: now()
            )
            sessions[initialIndex].rounds.append(summary)
            applySuppressionAndPhase(at: initialIndex, phase: .needsHumanAttention(reason: reason))
            await recordRemoteEmailOrDeliverFallback(
                for: initialIndex,
                metadata: metadata,
                summary: summary,
                outcomeLabel: "timed out",
                settings: settings
            )
            notifier(
                AutoDebugNotification(
                    title: "Needs attention on \(sessions[initialIndex].clusterName)",
                    body: "\(sessions[initialIndex].key.scriptDisplayName): \(reason)",
                    sessionID: sessionID
                )
            )
            return true

        case .cancelled:
            applySuppressionAndPhase(at: initialIndex, phase: .skipped(reason: "Cancelled"))
            return true

        case .missing:
            let reason = "Remote debug round state is missing on \(sessions[initialIndex].clusterName)"
            applySuppressionAndPhase(at: initialIndex, phase: .needsHumanAttention(reason: reason))
            return true
        }
    }

    // MARK: - Lineage, Suppression, Email, & State Helpers

    private func tasksToResubmit(for session: DebugSession) -> [FailedTaskSpec] {
        if !session.resubmittedSourceJobIDs.isEmpty {
            let alreadyResubmitted = Set(session.resubmittedSourceJobIDs)
            let pending = session.attachedTasks.filter { !alreadyResubmitted.contains($0.jobID) }
            if !pending.isEmpty {
                return pending
            }
        }
        if session.currentRound > 1, session.fixCompletedAt != nil {
            let postFixTasks = session.attachedTasks.filter { isPostFix($0, in: session) }
            if !postFixTasks.isEmpty {
                return postFixTasks
            }
        }
        return session.attachedTasks
    }

    /// Post-fix lineage predicate accounting for Slurm `.sbatch` spooling at submit time.
    private func isPostFix(_ task: FailedTaskSpec, in session: DebugSession) -> Bool {
        if session.resubmittedJobIDs.contains(task.jobID) {
            return true
        }
        if let masterID = task.arrayMasterID, session.resubmittedJobIDs.contains(masterID) {
            return true
        }
        guard let fixCompletedAt = session.fixCompletedAt else {
            return false
        }
        if let submitTime = task.submitTime, submitTime >= fixCompletedAt {
            return true
        }
        if !session.scriptModified, let startTime = task.startTime, startTime >= fixCompletedAt {
            return true
        }
        return false
    }

    private func matchingSuppressedSessionIndex(for task: FailedTaskSpec, key: SessionKey) -> Int? {
        sessions.indices
            .filter { sessions[$0].key == key }
            .sorted { Self.compareSessionsNewestFirst(sessions[$0], sessions[$1]) }
            .first { matchesSuppression(task, session: sessions[$0]) }
    }

    private func matchesSuppression(_ task: FailedTaskSpec, session: DebugSession) -> Bool {
        switch session.phase {
        case .skipped, .needsHumanAttention:
            break
        default:
            return false
        }

        if let masterID = task.arrayMasterID, session.suppressedArrayMasterIDs.contains(masterID) {
            return true
        }
        if let submitTime = task.submitTime,
           let suppressedBefore = session.suppressedBeforeSubmitTime,
           submitTime <= suppressedBefore {
            return true
        }
        return false
    }

    private func clearMatchingSuppression(for task: FailedTaskSpec, key: SessionKey) {
        for index in sessions.indices where sessions[index].key == key {
            guard matchesSuppression(task, session: sessions[index]) else { continue }
            if let masterID = task.arrayMasterID {
                sessions[index].suppressedArrayMasterIDs.removeAll { $0 == masterID }
            }
            if let submitTime = task.submitTime,
               let suppressedBefore = sessions[index].suppressedBeforeSubmitTime,
               submitTime <= suppressedBefore {
                sessions[index].suppressedBeforeSubmitTime = nil
            }
            sessions[index].isArchived = true
            sessions[index].updatedAt = now()
        }
    }

    private func applySuppressionAndPhase(at index: Int, phase: DebugSessionPhase) {
        let currentNow = now()
        let maxSubmit = ([currentNow] + sessions[index].attachedTasks.compactMap(\.submitTime)).max()
        if let existing = sessions[index].suppressedBeforeSubmitTime, let maxSubmit {
            sessions[index].suppressedBeforeSubmitTime = max(existing, maxSubmit)
        } else {
            sessions[index].suppressedBeforeSubmitTime = maxSubmit
        }

        var masterIDs = Set(sessions[index].suppressedArrayMasterIDs)
        for task in sessions[index].attachedTasks {
            if let masterID = task.arrayMasterID, !masterID.isEmpty {
                masterIDs.insert(masterID)
            }
        }
        for rid in sessions[index].resubmittedJobIDs {
            if let masterPart = rid.split(separator: "_", maxSplits: 1, omittingEmptySubsequences: false).first,
               !masterPart.isEmpty {
                masterIDs.insert(String(masterPart))
            }
        }
        sessions[index].suppressedArrayMasterIDs = masterIDs.sorted()
        sessions[index].phase = phase
        if case .needsHumanAttention = phase {
            sessions[index].emailState = .pending
        }
        sessions[index].updatedAt = currentNow
    }

    private func transitionToWaitingForClusterLogin(at index: Int, agent: CodingAgentKind) {
        let alreadyWaitingSameAgent: Bool
        if case .waitingForClusterLogin(let existingAgent) = sessions[index].phase, existingAgent == agent {
            alreadyWaitingSameAgent = true
        } else {
            alreadyWaitingSameAgent = false
        }

        sessions[index].phase = .waitingForClusterLogin(selectedAgent: agent)
        sessions[index].updatedAt = now()

        if !alreadyWaitingSameAgent {
            notifier(
                AutoDebugNotification(
                    title: "Auto-debug queued",
                    body: "Auto-debug queued for \(sessions[index].key.scriptDisplayName) — log in to \(sessions[index].clusterName) to start",
                    sessionID: sessions[index].id
                )
            )
        }
    }

    private func recordRemoteEmailSentIfPresent(
        for index: Int,
        metadata: PollStatusMetadata?
    ) -> Bool {
        guard metadata?.emailSent == true else { return false }
        let sentDate = metadata?.emailSentAt.flatMap { try? Date($0, strategy: .iso8601) } ?? now()
        sessions[index].emailState = .sent(sentDate)
        sessions[index].updatedAt = now()
        return true
    }

    private func recordRemoteEmailOrDeliverFallback(
        for index: Int,
        metadata: PollStatusMetadata?,
        summary: DebugRoundSummary?,
        outcomeLabel: String,
        settings: AppSettings
    ) async {
        if recordRemoteEmailSentIfPresent(for: index, metadata: metadata) {
            return
        }
        await deliverOutcomeEmail(
            for: index,
            summary: summary,
            outcomeLabel: outcomeLabel,
            settings: settings,
            remoteEmailError: metadata?.emailError
        )
    }

    private func deliverOutcomeEmail(
        for index: Int,
        summary: DebugRoundSummary?,
        outcomeLabel: String,
        settings: AppSettings,
        allowResendAfterSent: Bool = false,
        remoteEmailError: String? = nil
    ) async {
        let sessionID = sessions[index].id
        guard !inFlightEmailSessionIDs.contains(sessionID) else { return }

        if !allowResendAfterSent, case .sent = sessions[index].emailState {
            return
        }

        guard settings.emailNotificationsEnabled else {
            sessions[index].emailState = .skippedNoEmail
            sessions[index].updatedAt = now()
            return
        }

        let recipient = settings.notificationEmail.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !recipient.isEmpty else {
            sessions[index].emailState = .skippedNoEmail
            sessions[index].updatedAt = now()
            return
        }

        let expectedRound = sessions[index].currentRound
        let expectedGeneration = sessionGenerations[sessionID, default: 0]

        inFlightEmailSessionIDs.insert(sessionID)
        defer { inFlightEmailSessionIDs.remove(sessionID) }

        let (subject, body) = SMTPMailer.formatNotificationEmail(
            session: sessions[index],
            summary: summary,
            outcomeLabel: outcomeLabel
        )
        let result = await mailer.send(
            to: recipient,
            settings: settings,
            subject: subject,
            body: body
        )

        guard let refreshedIndex = sessions.firstIndex(where: { $0.id == sessionID }),
              !sessions[refreshedIndex].isArchived,
              sessions[refreshedIndex].currentRound == expectedRound,
              sessionGenerations[sessionID, default: 0] == expectedGeneration
        else {
            return
        }
        switch result {
        case .success:
            sessions[refreshedIndex].emailState = .sent(now())
        case .failure(let error):
            let localMsg = Self.describeMailerError(error)
            if let remoteErr = remoteEmailError?.trimmingCharacters(in: .whitespacesAndNewlines),
               !remoteErr.isEmpty {
                sessions[refreshedIndex].emailState = .failed("Remote (\(remoteErr)); Mac fallback (\(localMsg))")
            } else {
                sessions[refreshedIndex].emailState = .failed(localMsg)
            }
        }
        sessions[refreshedIndex].updatedAt = now()
    }

    private func sharedAgentSessionIDs(for key: SessionKey) -> [CodingAgentKind: String] {
        var merged: [CodingAgentKind: String] = [:]
        for session in sessions
            .filter({ $0.key == key })
            .sorted(by: { $0.updatedAt < $1.updatedAt }) {
            for agentKind in CodingAgentKind.allCases {
                if let id = session.agentSessionID(for: agentKind), !id.isEmpty {
                    merged[agentKind] = id
                }
            }
        }
        if let stored = scriptAgentSessions[key.persistenceKey] {
            for (agentKind, id) in stored {
                let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    merged[agentKind] = trimmed
                }
            }
        }
        return merged
    }

    private func openSessionIndex(for key: SessionKey) -> Int? {
        sessions.firstIndex { session in
            guard !session.isArchived, session.key == key else { return false }
            switch session.phase {
            case .completed, .skipped, .needsHumanAttention:
                return false
            case .awaitingUserChoice,
                 .waitingForClusterLogin,
                 .preflightChecking,
                 .agentUnavailable,
                 .debugging,
                 .awaitingBatchApproval,
                 .watchingResubmitted:
                return true
            }
        }
    }

    private func archivePriorStoppedOrTerminalSessions(for key: SessionKey) {
        let currentNow = now()
        for index in sessions.indices where sessions[index].key == key && !sessions[index].isArchived {
            switch sessions[index].phase {
            case .completed, .skipped, .needsHumanAttention:
                sessions[index].isArchived = true
                sessions[index].updatedAt = currentNow
            default:
                break
            }
        }
    }

    private func attachTask(_ task: FailedTaskSpec, toSessionAt index: Int) {
        guard !sessions[index].attachedTasks.contains(where: { $0.jobID == task.jobID }) else {
            return
        }
        sessions[index].attachedTasks.append(task)
    }

    private func appendResubmittedJobIDs(_ newIDs: [String], at index: Int) {
        for jobID in newIDs where !jobID.isEmpty && !sessions[index].resubmittedJobIDs.contains(jobID) {
            sessions[index].resubmittedJobIDs.append(jobID)
        }
    }

    private func appendRoundResubmittedJobIDs(_ newIDs: [String], round: Int, at index: Int) {
        guard let roundIndex = sessions[index].rounds.lastIndex(where: { $0.round == round }) else {
            return
        }
        sessions[index].rounds[roundIndex].resubmittedJobIDs = Self.mergingUniqueJobIDs(
            sessions[index].rounds[roundIndex].resubmittedJobIDs,
            with: newIDs
        )
    }

    private func upsertRoundSummary(_ summary: DebugRoundSummary, at index: Int) {
        if let existingIndex = sessions[index].rounds.lastIndex(where: { $0.round == summary.round }) {
            sessions[index].rounds[existingIndex] = summary
        } else {
            sessions[index].rounds.append(summary)
        }
    }

    private func appendCurrentRoundWatchedJobIDs(_ newIDs: [String], for sessionID: UUID) {
        var existing = currentRoundWatchedJobIDsBySession[sessionID] ?? []
        for jobID in newIDs where !jobID.isEmpty && !existing.contains(jobID) {
            existing.append(jobID)
        }
        currentRoundWatchedJobIDsBySession[sessionID] = existing
    }

    private func seedCurrentRoundWatchedJobIDsIfEmpty(
        from session: DebugSession,
        round: Int,
        summary: DebugRoundSummary
    ) {
        guard currentRoundWatchedJobIDsBySession[session.id]?.isEmpty ?? true else { return }
        let roundIDs = session.rounds.last(where: { $0.round == round })?.resubmittedJobIDs ?? []
        let seed = Self.mergingUniqueJobIDs(roundIDs, with: summary.resubmittedJobIDs)
        if !seed.isEmpty {
            currentRoundWatchedJobIDsBySession[session.id] = seed
        }
    }

    private func watchedJobIDsForCurrentRound(of session: DebugSession) -> [String] {
        if let tracked = currentRoundWatchedJobIDsBySession[session.id], !tracked.isEmpty {
            return tracked
        }
        if let roundSummary = session.rounds.last(where: { $0.round == session.currentRound }),
           !roundSummary.resubmittedJobIDs.isEmpty {
            return roundSummary.resubmittedJobIDs
        }
        return session.currentRound == 1 ? session.resubmittedJobIDs : []
    }

    private func isInitialBatchAlreadySubmitted(
        for session: DebugSession,
        round: Int,
        summary: DebugRoundSummary
    ) -> Bool {
        if initialBatchAlreadySubmittedRoundBySession[session.id] == round {
            return true
        }
        if !summary.resubmittedJobIDs.isEmpty {
            return true
        }
        if let roundSummary = session.rounds.last(where: { $0.round == round }),
           !roundSummary.resubmittedJobIDs.isEmpty {
            return true
        }
        return false
    }

    private static func mergingUniqueJobIDs(_ base: [String], with added: [String]) -> [String] {
        var result: [String] = []
        var seen: Set<String> = []
        for id in base + added where !id.isEmpty && !seen.contains(id) {
            seen.insert(id)
            result.append(id)
        }
        return result
    }

    private static func isRevertiblePhase(_ phase: DebugSessionPhase) -> Bool {
        switch phase {
        case .watchingResubmitted, .awaitingBatchApproval, .needsHumanAttention, .completed:
            return true
        case .awaitingUserChoice, .waitingForClusterLogin, .preflightChecking, .agentUnavailable, .debugging, .skipped:
            return false
        }
    }

    private func recordResubmittedSourceJobIDs(_ jobIDs: [String], at index: Int) {
        sessions[index].resubmittedSourceJobIDs = Self.mergingUniqueJobIDs(
            sessions[index].resubmittedSourceJobIDs,
            with: jobIDs
        )
    }

    private func seedableEndedIDs(
        in snapshot: ClusterSnapshot,
        clusterID: UUID,
        isLive: Bool
    ) -> [String] {
        let allIDs = snapshot.ended.map(\.id)
        guard !isLive else { return allIDs }

        let watchedBugResubmittedIDs = Set(
            sessions
                .filter { !$0.isArchived && $0.key.clusterID == clusterID }
                .flatMap { session -> [String] in
                    guard case .watchingResubmitted = session.phase else { return [] }
                    return watchedJobIDsForCurrentRound(of: session)
                }
        )
        guard !watchedBugResubmittedIDs.isEmpty else { return allIDs }

        // Keep unseen failed resubmitted jobs unseeded while offline so the next `.live` poll can inspect them.
        return snapshot.ended.compactMap { job in
            if job.isAutoDebugEligibleBugFailure,
               Self.jobMatchesAnyResubmittedID(job.id, resubmittedIDs: watchedBugResubmittedIDs) {
                return nil
            }
            return job.id
        }
    }

    private func seedSeenEndedIDs(
        _ newIDs: [String],
        for clusterID: UUID,
        initializeIfAbsent: Bool = true
    ) -> Bool {
        let existing = seenEndedJobIDs[clusterID] ?? []
        let hadEntry = (seenEndedJobIDs[clusterID] != nil)
        guard initializeIfAbsent || hadEntry || !newIDs.isEmpty else {
            return false
        }
        let activeIDs = activeSnapshotEndedIDs[clusterID] ?? (hadEntry ? Set(existing) : [])
        let updated = DebugSessionStore.mergeAndCapSeenIDs(
            existing: existing,
            activeSnapshotIDs: activeIDs,
            additionalIDs: newIDs
        )
        let changed = !hadEntry || updated != existing
        seenEndedJobIDs[clusterID] = updated
        return changed
    }

    private func enabledLiveCluster(for clusterID: UUID, in clusters: [ClusterView]) -> ClusterView? {
        clusters.first { $0.config.id == clusterID && $0.config.enabled && $0.status == .live }
    }

    private func usableTransport(for clusterView: ClusterView) async -> ClusterTransport? {
        guard clusterView.config.enabled, clusterView.status == .live else {
            return nil
        }
        switch await ConnectionChain(transports(clusterView.config)).firstUsable() {
        case .success(let transport):
            return transport
        case .failure:
            return nil
        }
    }

    private func validSessionIndex(_ sessionID: UUID, expectedGeneration: UInt64) -> Int? {
        guard sessionGenerations[sessionID, default: 0] == expectedGeneration,
              let index = sessions.firstIndex(where: { $0.id == sessionID }),
              !sessions[index].isArchived
        else {
            return nil
        }
        return index
    }

    private func bumpGeneration(for sessionID: UUID) {
        sessionGenerations[sessionID, default: 0] &+= 1
    }

    private func enrichSummary(
        _ summary: inout DebugRoundSummary,
        metadata: PollStatusMetadata?,
        remoteRoundDir: String
    ) {
        if summary.remoteRoundDir == nil {
            summary.remoteRoundDir = remoteRoundDir
        }
        if metadata?.completedAt?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true {
            summary.completedAt = now()
        }
    }

    private func protectedEndedIDsForSave() -> [UUID: Set<String>] {
        var result = activeSnapshotEndedIDs
        for (clusterID, ids) in seenEndedJobIDs where result[clusterID] == nil {
            result[clusterID] = Set(ids)
        }
        return result
    }

    private func persistState() {
        let protected = protectedEndedIDsForSave()
        for (clusterID, ids) in seenEndedJobIDs {
            seenEndedJobIDs[clusterID] = DebugSessionStore.mergeAndCapSeenIDs(
                existing: ids,
                activeSnapshotIDs: protected[clusterID] ?? [],
                additionalIDs: []
            )
        }
        let state = PersistedDebugState(
            seenEndedJobIDs: seenEndedJobIDs,
            sessions: sessions,
            scriptAgentSessions: scriptAgentSessions
        )
        try? store.save(state, now: now(), protectedEndedIDs: protected)
    }

    // MARK: - Static Helpers

    private static func compareSessionsNewestFirst(_ lhs: DebugSession, _ rhs: DebugSession) -> Bool {
        if lhs.updatedAt != rhs.updatedAt {
            return lhs.updatedAt > rhs.updatedAt
        }
        if lhs.createdAt != rhs.createdAt {
            return lhs.createdAt > rhs.createdAt
        }
        return lhs.id.uuidString < rhs.id.uuidString
    }

    private static func taskMatchesResubmittedIDs(_ task: FailedTaskSpec, session: DebugSession) -> Bool {
        if session.resubmittedJobIDs.contains(task.jobID) {
            return true
        }
        if let masterID = task.arrayMasterID, session.resubmittedJobIDs.contains(masterID) {
            return true
        }
        return false
    }

    private static func jobMatchesAnyResubmittedID(_ jobID: String, resubmittedIDs: Set<String>) -> Bool {
        resubmittedIDs.contains { jobMatchesSingleResubmittedID(jobID, resubmittedID: $0) }
    }

    private static func jobMatchesSingleResubmittedID(_ jobID: String, resubmittedID: String) -> Bool {
        jobID == resubmittedID || jobID.hasPrefix(resubmittedID + "_")
    }

    private static func isSandboxErrorMessage(_ message: String) -> Bool {
        let lowered = message.lowercased()
        return lowered.contains("sandbox")
            || lowered.contains("landlock")
            || lowered.contains("userns")
            || lowered.contains("bwrap")
            || lowered.contains("bubblewrap")
    }

    private static func describeMailerError(_ error: MailerError) -> String {
        switch error {
        case .smtpNotConfigured(let message):
            return message
        case .invalidRecipient:
            return "Invalid notification email address"
        case .invalidSender:
            return "Invalid SMTP sender address"
        case .commandFailed(let message):
            return message
        }
    }

    private static func fallbackOutcomeLabel(for phase: DebugSessionPhase) -> String {
        switch phase {
        case .watchingResubmitted, .completed:
            return "fixed"
        case .awaitingBatchApproval(_, _, _, let summary):
            return summary.verdict
        case .needsHumanAttention:
            return "needs human attention"
        case .skipped:
            return "skipped"
        case .agentUnavailable:
            return "unavailable"
        case .awaitingUserChoice, .waitingForClusterLogin, .preflightChecking, .debugging:
            return "update"
        }
    }

    private static func parsePollMetadata(_ output: String) -> [UUID: PollStatusMetadata] {
        var metadataByID: [UUID: PollStatusMetadata] = [:]
        var activeID: UUID?
        var statusB64 = ""

        func flush() {
            guard let id = activeID else { return }
            let cleaned = statusB64.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleaned.isEmpty,
               let data = Data(base64Encoded: cleaned, options: .ignoreUnknownCharacters),
               let meta = try? JSONDecoder().decode(PollStatusMetadata.self, from: data)
            {
                metadataByID[id] = meta
            }
            activeID = nil
            statusB64 = ""
        }

        for rawLine in output.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let line = rawLine.last == "\r" ? String(rawLine.dropLast()) : String(rawLine)
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { continue }

            if trimmed == "@@POLL_END" {
                activeID = nil
                statusB64 = ""
                break
            }
            if trimmed.hasPrefix("@@POLL_ITEM ") {
                activeID = UUID(uuidString: String(trimmed.dropFirst("@@POLL_ITEM ".count)).trimmingCharacters(in: .whitespaces))
                statusB64 = ""
                continue
            }
            if trimmed == "@@POLL_ITEM_END" {
                flush()
                continue
            }
            if activeID != nil, trimmed.hasPrefix("STATUS_B64=") {
                statusB64 = String(trimmed.dropFirst("STATUS_B64=".count))
            }
        }

        return metadataByID
    }
}

private struct PollStatusMetadata: Decodable, Sendable {
    let scriptModified: Bool?
    let agentSessionID: String?
    let completedAt: String?
    let emailSent: Bool?
    let emailSentAt: String?
    let emailError: String?
}
