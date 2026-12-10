#if os(macOS)
import AppKit
import Combine
import os
#elseif os(Linux)
import OpenCombine
#endif
import Foundation
import SlurmMonitorCore

#if os(macOS)
private typealias SessionLock<Value> = OSAllocatedUnfairLock<Value>
#elseif os(Linux)
private final class SessionLock<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(initialState: Value) {
        value = initialState
    }

    func withLock<Result>(_ body: (inout Value) -> Result) -> Result {
        lock.withLock { body(&value) }
    }
}
#endif

#if os(macOS)

private struct SendableNotificationToken: @unchecked Sendable {
    let value: NSObjectProtocol
}

private final class NotificationObserverToken: @unchecked Sendable {
    private let center: NotificationCenter
    private let tokenLock: OSAllocatedUnfairLock<SendableNotificationToken?>

    init(
        center: NotificationCenter = .default,
        name: Notification.Name,
        handler: @escaping @Sendable () -> Void
    ) {
        self.center = center
        let token = SendableNotificationToken(
            value: center.addObserver(forName: name, object: nil, queue: nil) { _ in
                handler()
            }
        )
        self.tokenLock = OSAllocatedUnfairLock(initialState: token)
    }

    deinit {
        invalidate()
    }

    func invalidate() {
        let token = tokenLock.withLock { current -> SendableNotificationToken? in
            let existing = current
            current = nil
            return existing
        }
        if let token {
            center.removeObserver(token.value)
        }
    }
}

#endif

/// Standard filesystem locations used by Slurm Monitor under `~/.slurm-monitor`.
struct AppPaths: Sendable {
    let root: URL
    let sshDirectory: URL
    let clusters: URL
    let cache: URL
    let sshConfig: URL
    let userSSHConfig: URL
    let debugSessions: URL
    let resubmitMoves: URL
    let globusCollections: URL
    let smtpSecret: URL
    let socketTemplate: String

    static let `default`: AppPaths = AppPaths()

    static var userHome: URL {
        #if os(Linux)
        if let home = ProcessInfo.processInfo.environment["HOME"], home.hasPrefix("/") {
            return URL(fileURLWithPath: home, isDirectory: true)
        }
        #endif
        return FileManager.default.homeDirectoryForCurrentUser
    }

    init(
        root: URL = AppPaths.userHome
            .appendingPathComponent(".slurm-monitor", isDirectory: true),
        sshDirectory: URL? = nil,
        userSSHConfig: URL = AppPaths.userHome
            .appendingPathComponent(".ssh", isDirectory: true)
            .appendingPathComponent("config", isDirectory: false),
        socketTemplate: String = "~/.slurm-monitor/cm-%C"
    ) {
        self.root = root
        self.userSSHConfig = userSSHConfig
        self.sshDirectory = sshDirectory ?? userSSHConfig.deletingLastPathComponent()
        self.clusters = root.appendingPathComponent("clusters.json", isDirectory: false)
        self.cache = root.appendingPathComponent("cache", isDirectory: true)
        self.sshConfig = root.appendingPathComponent("ssh_config", isDirectory: false)
        self.debugSessions = root.appendingPathComponent("debug-sessions.json", isDirectory: false)
        self.resubmitMoves = root.appendingPathComponent("resubmit-moves.json", isDirectory: false)
        self.globusCollections = root.appendingPathComponent("globus-collections.json", isDirectory: false)
        self.smtpSecret = root.appendingPathComponent("smtp-secret", isDirectory: false)
        self.socketTemplate = socketTemplate
    }
}

private enum AutoDebugLoopMode: Equatable {
    case countdown1s
    case remotePoll10s
}

/// Main-actor coordinator binding `MonitorModel`, `AutoDebugCoordinator`, generated SSH config, timers, and UI presentation hooks.
@MainActor
final class AppEnvironment: ObservableObject {
    let model: MonitorModel
    let autoDebug: AutoDebugCoordinator
    let resubmit: ResubmitCoordinator
    let paths: AppPaths
    let runner: CommandRunner
    let smtpSecretStore: SMTPSecretStore

    @Published var settings: AppSettings {
        didSet {
            guard settings != oldValue else { return }
            settings.save(to: userDefaults)
            if settings.refreshIntervalMinutes != oldValue.refreshIntervalMinutes {
                startTimers()
            }
            if settings.stayAwakeWhilePluggedIn != oldValue.stayAwakeWhilePluggedIn {
                notifyStateChanged()
            }
            #if os(macOS)
            if settings.showInDock != oldValue.showInDock {
                DockPresence.apply(showInDock: settings.showInDock)
            }
            #endif
            if settings.autoDebugEnabled != oldValue.autoDebugEnabled {
                Task { @MainActor [weak self] in
                    guard let self, !self.isShuttingDown else { return }
                    await self.autoDebug.reconcile(clusters: self.model.clusters, settings: self.settings)
                    self.countdownNow = Date()
                    self.updateAutoDebugLoop()
                }
            }
            if settings.autoResubmitEnabled != oldValue.autoResubmitEnabled
                || settings.autoResubmitWaitInterval != oldValue.autoResubmitWaitInterval {
                Task { @MainActor [weak self] in
                    await self?.reconcileResubmit()
                }
            }
        }
    }

    @Published private(set) var isRefreshing = false
    @Published private(set) var countdownNow = Date()
    @Published private(set) var inspectingManualJobKeys: Set<String> = []
    @Published private(set) var busyAutoDebugSessionIDs: Set<UUID> = []

    // Presentation hooks for WelcomeView / LoginSheet.
    @Published var isAddingCluster = false
    @Published private(set) var isCompletingOnboarding = false
    @Published var loginQueue: [UUID] = []
    @Published private(set) var activeLoginState: ActiveLoginState?
    @Published private(set) var loginErrors: [UUID: ClusterError] = [:]

    // Platform hook extended in Task 13 (StayAwakeController / SystemEventsMonitor).
    var onStateChange: (@MainActor () -> Void)?

    private let userDefaults: UserDefaults
    private let loginExecutable: String
    #if os(macOS)
    private let stayAwake: StayAwakeController
    private let systemEventsLock = SessionLock<SystemEventsMonitor?>(initialState: nil)
    private let terminationObserver: NotificationObserverToken
    #elseif os(Linux)
    @Published private(set) var launchAtLoginEnabled: Bool
    var onActivateApp: (@MainActor () -> Void)?
    private let autostart = LinuxAutostart()
    private let systemEventsLock = SessionLock<LinuxSystemEventsMonitor?>(initialState: nil)
    private var shutdownTask: Task<Void, Never>?
    private var linuxSessionTasks: [UUID: Task<Void, Never>] = [:]
    #endif
    private let timerTaskLock = SessionLock<Task<Void, Never>?>(initialState: nil)
    private let autoDebugTaskLock = SessionLock<Task<Void, Never>?>(initialState: nil)
    private let resubmitTaskLock = SessionLock<Task<Void, Never>?>(initialState: nil)
    private let bootstrapTaskLock = SessionLock<Task<Void, Never>?>(initialState: nil)
    private var cancellables: Set<AnyCancellable> = []
    private var loginTask: Task<Void, Never>?
    private var loginGeneration: UInt64 = 0
    private var activeSSHConfigTask: Task<Void, Never>?
    private var requestedSSHConfigGeneration: UInt64 = 0
    private var attemptedSSHConfigGeneration: UInt64 = 0
    private var hasGeneratedSSHConfig = false
    private var lastUserSSHConfigMTime: Date?
    private var activeRefreshCount = 0
    private var didBootstrap = false
    private var isShuttingDown = false
    private var autoDebugLoopMode: AutoDebugLoopMode?
    private var isResubmitLoopRunning = false
    private var pendingLoginAfterAddSheet: [UUID] = []
    private var resolvedControlPaths: [UUID: String] = [:]

    init(
        paths: AppPaths = .default,
        runner: CommandRunner = ProcessCommandRunner(),
        userDefaults: UserDefaults = .standard,
        loginExecutable: String = "/usr/bin/ssh",
        autoDebugMailer: SummaryMailer? = nil,
        autoDebugNotifier: (@Sendable (AutoDebugNotification) -> Void)? = nil,
        autoStart: Bool = true
    ) {
        self.paths = paths
        self.runner = runner
        self.userDefaults = userDefaults
        self.loginExecutable = loginExecutable

        var loadedSettings = AppSettings.load(from: userDefaults)
        loadedSettings.refreshIntervalMinutes = Self.clampedIntervalMinutes(loadedSettings.refreshIntervalMinutes)
        self.settings = loadedSettings

        let store = ClusterStore(fileURL: paths.clusters)
        let cache = SnapshotCache(directory: paths.cache)
        let transportFactory = Self.makeTransportFactory(paths: paths, runner: runner)
        self.model = MonitorModel(
            store: store,
            cache: cache,
            transports: transportFactory
        )

        let debugStore = DebugSessionStore(fileURL: paths.debugSessions)
        let secretStore = SMTPSecretStore(fileURL: paths.smtpSecret)
        self.smtpSecretStore = secretStore
        let mailer = autoDebugMailer ?? SMTPMailer(runner: runner, secretStore: secretStore)
        let notifier: @Sendable (AutoDebugNotification) -> Void = autoDebugNotifier ?? { notification in
            Self.postDefaultNotification(notification)
        }
        self.autoDebug = AutoDebugCoordinator(
            store: debugStore,
            mailer: mailer,
            transports: transportFactory,
            notifier: notifier
        )
        let collectionsURL = paths.globusCollections
        let waitOverride = ProcessInfo.processInfo.environment["SLURM_MONITOR_RESUBMIT_WAIT_SECONDS"]
            .flatMap { TimeInterval($0) }
        self.resubmit = ResubmitCoordinator(
            store: ResubmitStore(fileURL: paths.resubmitMoves),
            globus: GlobusTransfer(runner: runner),
            collections: { GlobusCollections.load(from: collectionsURL) },
            mailer: mailer,
            transports: transportFactory,
            notifier: notifier,
            waitOverride: waitOverride
        )

        #if os(macOS)
        let stayAwake = StayAwakeController(observePowerSource: false)
        self.stayAwake = stayAwake

        let systemEventsBox = self.systemEventsLock
        self.terminationObserver = NotificationObserverToken(
            name: NSApplication.willTerminateNotification
        ) { [weak stayAwake] in
            stayAwake?.release()
            let monitor = systemEventsBox.withLock { current -> SystemEventsMonitor? in
                let existing = current
                current = nil
                return existing
            }
            monitor?.stop()
        }

        #elseif os(Linux)
        self.launchAtLoginEnabled = autostart.isEnabled
        #endif

        self.model.objectWillChange
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }
            .store(in: &cancellables)

        self.autoDebug.objectWillChange
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }
            .store(in: &cancellables)

        self.autoDebug.$sessions
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.updateAutoDebugLoop()
                }
            }
            .store(in: &cancellables)

        self.resubmit.objectWillChange
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }
            .store(in: &cancellables)

        self.resubmit.$moves
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.updateResubmitLoop()
                }
            }
            .store(in: &cancellables)

        if autoStart {
            bootstrap()
        }
    }

    deinit {
        stopSystemEvents()
        cancelBackgroundTasks()
    }

    private nonisolated func stopSystemEvents() {
        let monitor = systemEventsLock.withLock { current in
            let existing = current
            current = nil
            return existing
        }
        monitor?.stop()
    }

    @discardableResult
    private nonisolated func cancelBackgroundTasks() -> [Task<Void, Never>] {
        let tasks = [bootstrapTaskLock, timerTaskLock, autoDebugTaskLock, resubmitTaskLock].compactMap { lock in
            lock.withLock { current in
                let existing = current
                current = nil
                return existing
            }
        }
        tasks.forEach { $0.cancel() }
        return tasks
    }

    private nonisolated static func postDefaultNotification(_ notification: AutoDebugNotification) {
        #if os(macOS)
        UserNotificationPresenter.post(notification)
        #endif
    }

    #if os(Linux)
    /// Updates the user-owned XDG autostart entry. Callers can present filesystem failures.
    func setLaunchAtLogin(_ enabled: Bool) throws {
        defer { launchAtLoginEnabled = autostart.isEnabled }
        try autostart.setEnabled(enabled)
    }

    /// Stops periodic work, releases the sleep inhibitor, and closes any active login PTY.
    func shutdown() async {
        if let shutdownTask {
            await shutdownTask.value
            return
        }
        isShuttingDown = true
        let task = Task { await finishShutdown() }
        shutdownTask = task
        await task.value
    }

    private func finishShutdown() async {
        stopSystemEvents()
        cancelLogin()
        let sessionTasks = Array(linuxSessionTasks.values) + [activeSSHConfigTask].compactMap { $0 }
        sessionTasks.forEach { $0.cancel() }
        let tasks = cancelBackgroundTasks() + sessionTasks
        cancellables.removeAll()
        onStateChange = nil
        onActivateApp = nil
        for task in tasks {
            await task.value
        }
    }

    @discardableResult
    private func startLinuxSessionTask(
        _ operation: @escaping @MainActor (AppEnvironment) async -> Void
    ) -> Task<Void, Never>? {
        guard !isShuttingDown else { return nil }
        let id = UUID()
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.linuxSessionTasks[id] = nil }
            guard !Task.isCancelled, !self.isShuttingDown else { return }
            await operation(self)
        }
        linuxSessionTasks[id] = task
        return task
    }

    /// Waits for the initial refresh when a command-line entry point needs deterministic startup.
    func waitForBootstrap() async {
        await bootstrapTaskLock.withLock { $0 }?.value
    }
    #endif

    func handleNotificationAction(_ action: NotificationUserAction) {
        guard !isShuttingDown else { return }
        switch action {
        case .chooseAgent(let sessionID, let agent):
            activateApp()
            chooseAutoDebugAgent(sessionID, agent: agent)
        case .skip(let sessionID):
            skipAutoDebug(sessionID)
        case .openApp:
            activateApp()
        }
    }

    private func activateApp() {
        #if os(macOS)
        NSApp.activate(ignoringOtherApps: true)
        #elseif os(Linux)
        onActivateApp?()
        #endif
    }

    /// Runs initial SSH config generation, background check-in, and starts the periodic refresh timer and platform monitors.
    func bootstrap() {
        guard !didBootstrap, !isShuttingDown else { return }
        didBootstrap = true
        #if os(macOS)
        stayAwake.startObservingPowerSource()
        UserNotificationPresenter.configure { [weak self] action in
            Task { @MainActor [weak self] in
                self?.handleNotificationAction(action)
            }
        }
        UserNotificationPresenter.requestAuthorizationIfBundled()
        #endif

        let onSystemChange: @Sendable () -> Void = { [weak self] in
            Task { @MainActor [weak self] in
                #if os(macOS)
                await self?.refreshAll(.wakeOrNetwork)
                #elseif os(Linux)
                self?.startLinuxSessionTask { await $0.refreshAll(.wakeOrNetwork) }
                #endif
            }
        }
        #if os(macOS)
        let monitor = SystemEventsMonitor(autoStart: true, onChange: onSystemChange)
        #elseif os(Linux)
        let monitor = LinuxSystemEventsMonitor(onChange: onSystemChange)
        #endif
        let previousMonitor = systemEventsLock.withLock { current in
            let old = current
            current = monitor
            return old
        }
        previousMonitor?.stop()

        startTimers()
        let bootstrapTask = Task { [weak self] in
            guard let self else { return }
            // Reconcile cached snapshots immediately to seed baseline IDs and resume persisted timers.
            await self.autoDebug.reconcile(clusters: self.model.clusters, settings: self.settings)
            guard !Task.isCancelled else { return }
            self.countdownNow = Date()
            self.updateAutoDebugLoop()
            await self.regenerateSSHConfig()
            await self.refreshAll(.background)
        }
        bootstrapTaskLock.withLock { $0 = bootstrapTask }
    }

    /// Reads `~/.ssh/config` safely, resolves `ControlPath` per enabled cluster, and writes `~/.slurm-monitor/ssh_config`.
    func regenerateSSHConfig() async {
        guard !isShuttingDown else { return }
        requestedSSHConfigGeneration &+= 1
        let targetGeneration = requestedSSHConfigGeneration

        while attemptedSSHConfigGeneration < targetGeneration, !isShuttingDown {
            if let existing = activeSSHConfigTask {
                await existing.value
            } else {
                let runGeneration = requestedSSHConfigGeneration
                let task = Task { @MainActor [weak self] in
                    guard let self else { return }
                    defer {
                        self.activeSSHConfigTask = nil
                        self.attemptedSSHConfigGeneration = max(self.attemptedSSHConfigGeneration, runGeneration)
                    }
                    await self.performRegenerateSSHConfig()
                }
                activeSSHConfigTask = task
                await task.value
            }
        }
    }

    /// Starts (or restarts) the periodic background refresh and §5.4a keep-alive check-in timer.
    func startTimers() {
        guard !isShuttingDown else { return }
        let intervalMinutes = Self.clampedIntervalMinutes(settings.refreshIntervalMinutes)
        let nextTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(intervalMinutes * 60))
                guard !Task.isCancelled, let self else { break }
                await self.refreshAll(.background)
            }
        }
        let previousTask = timerTaskLock.withLock { current -> Task<Void, Never>? in
            let old = current
            current = nextTask
            return old
        }
        previousTask?.cancel()
    }

    /// Regenerates SSH config if `~/.ssh/config` changed on disk, then refreshes monitored clusters.
    func refreshAll(_ reason: RefreshReason) async {
        guard !isShuttingDown else { return }
        activeRefreshCount += 1
        isRefreshing = true
        defer {
            activeRefreshCount = max(0, activeRefreshCount - 1)
            isRefreshing = activeRefreshCount > 0
            notifyStateChanged()
        }

        await regenerateSSHConfigIfUserConfigChanged()
        guard !isShuttingDown else { return }
        await model.refreshAll(reason)
        guard !isShuttingDown else { return }
        clearResolvedLoginErrors()
        await reconcileAutoDebugAndUpdateLoop()
        // Picking a destination can take minutes and must not hold the refresh spinner.
        #if os(macOS)
        Task { @MainActor [weak self] in
            await self?.reconcileResubmit()
        }
        #elseif os(Linux)
        startLinuxSessionTask { await $0.reconcileResubmit() }
        #endif
    }

    /// Persists updated cluster definitions, regenerates the app SSH config, and refreshes non-interactively.
    func saveClusters(_ configs: [ClusterConfig], refreshTargetID: UUID? = nil) async throws {
        try applyAndSaveClusters(configs)
        if let refreshTargetID {
            loginErrors.removeValue(forKey: refreshTargetID)
        }
        await regenerateSSHConfig()
        if let refreshTargetID {
            await model.refresh(refreshTargetID, .manual)
            syncLoginError(for: refreshTargetID)
        }
        await reconcileAutoDebugAndUpdateLoop()
        notifyStateChanged()
    }

    // MARK: - Auto-Debug Actions

    func isClusterLive(_ clusterID: UUID) -> Bool {
        model.clusters.first(where: { $0.config.id == clusterID })?.status == .live
    }

    func isManualDebugInspecting(clusterID: UUID, jobID: String) -> Bool {
        inspectingManualJobKeys.contains(Self.manualJobKey(clusterID: clusterID, jobID: jobID))
    }

    func isAutoDebugSessionBusy(_ sessionID: UUID) -> Bool {
        busyAutoDebugSessionIDs.contains(sessionID)
    }

    func chooseAutoDebugAgent(_ sessionID: UUID, agent: CodingAgentKind) {
        runBusyAutoDebugAction(sessionID) { [weak self] in
            guard let self else { return }
            await self.autoDebug.chooseAgent(
                sessionID,
                agent: agent,
                clusters: self.model.clusters,
                settings: self.settings
            )
        }
    }

    func skipAutoDebug(_ sessionID: UUID) {
        autoDebug.skip(sessionID)
        countdownNow = Date()
        updateAutoDebugLoop()
    }

    func cancelAutoDebug(_ sessionID: UUID) {
        guard let session = autoDebug.sessions.first(where: { $0.id == sessionID }) else { return }
        switch session.phase {
        case .awaitingUserChoice, .waitingForClusterLogin, .preflightChecking, .agentUnavailable:
            Task { @MainActor [weak self] in
                guard let self else { return }
                await self.autoDebug.cancelRun(sessionID, clusters: self.model.clusters)
                self.countdownNow = Date()
                self.updateAutoDebugLoop()
                self.notifyStateChanged()
            }

        case .debugging:
            runBusyAutoDebugAction(sessionID) { [weak self] in
                guard let self else { return }
                await self.autoDebug.cancelRun(sessionID, clusters: self.model.clusters)
            }

        case .awaitingBatchApproval, .watchingResubmitted, .completed, .skipped, .needsHumanAttention:
            return
        }
    }

    func approveAutoDebugBatchResubmit(_ sessionID: UUID) {
        runBusyAutoDebugAction(sessionID) { [weak self] in
            guard let self else { return }
            await self.autoDebug.approveBatchResubmit(
                sessionID,
                clusters: self.model.clusters,
                settings: self.settings
            )
        }
    }

    func revertAutoDebugFix(_ sessionID: UUID) {
        runBusyAutoDebugAction(sessionID) { [weak self] in
            guard let self else { return }
            await self.autoDebug.revertFix(sessionID, clusters: self.model.clusters)
        }
    }

    #if os(Linux)
    enum ConfirmedDebugAction {
        case approveBatch
        case revert
    }

    /// Runs a confirmed Linux action against the session and cluster displayed in the dialog.
    func performConfirmedDebugAction(
        _ action: ConfirmedDebugAction,
        session: DebugSession,
        cluster: ClusterConfig
    ) async -> Bool {
        let sessionID = session.id
        let clusters = model.clusters
        guard !isShuttingDown, !session.isArchived, !busyAutoDebugSessionIDs.contains(sessionID),
              cluster.id == session.key.clusterID, cluster.enabled,
              clusters.contains(where: { $0.config == cluster && $0.status == .live }),
              autoDebug.sessions.first(where: { $0.id == sessionID }) == session
        else { return false }

        busyAutoDebugSessionIDs.insert(sessionID)
        defer {
            busyAutoDebugSessionIDs.remove(sessionID)
            countdownNow = Date()
            updateAutoDebugLoop()
        }
        switch action {
        case .approveBatch:
            await autoDebug.approveBatchResubmit(sessionID, clusters: clusters, settings: settings)
        case .revert:
            await autoDebug.revertFix(sessionID, clusters: clusters)
        }
        return true
    }
    #endif

    func resendAutoDebugEmail(_ sessionID: UUID) {
        runBusyAutoDebugAction(sessionID) { [weak self] in
            guard let self else { return }
            await self.autoDebug.resendEmail(sessionID, settings: self.settings)
        }
    }

    func loadSMTPPassword() -> String {
        smtpSecretStore.loadPassword()
    }

    func saveSMTPPassword(_ password: String) {
        try? smtpSecretStore.savePassword(password)
    }

    func saveEmailSettings(password: String) {
        settings.save(to: userDefaults)
        saveSMTPPassword(password)
    }

    func sendAutoDebugTestEmail() async {
        await autoDebug.sendTestEmail(clusters: model.clusters, settings: settings)
    }

    func refreshGlobusStatus() async {
        await resubmit.refreshGlobusStatus()
    }

    func signInToGlobus() async {
        _ = await resubmit.signInToGlobus()
        await reconcileResubmit()
    }

    /// The **Move to…** menu is only offered while automatic resubmission is off. It may be greyed until the wait elapses.
    func canOfferManualMove(_ job: ActiveJob, on view: ClusterView) -> Bool {
        guard !settings.autoResubmitEnabled, job.state == .pending,
              let master = ResubmitEligibility.masterID(of: job.id)
        else {
            return false
        }
        return resubmit.canMoveManually(masterJobID: master, in: view)
    }

    /// Caption under a greyed **Move to…**; `nil` when the wait has elapsed and the menu may be used.
    func manualMoveWaitHint(_ job: ActiveJob, on view: ClusterView) -> String? {
        if ResubmitEligibility.hasDependency(reason: job.reasonOrNodes) {
            return "has a dependency"
        }
        guard let master = ResubmitEligibility.masterID(of: job.id) else { return nil }
        let interval = resubmit.effectiveWaitInterval(settings: settings)
        switch resubmit.remainingWait(masterJobID: master, in: view, settings: settings) {
        case nil:
            return "Submit time is unknown, so the wait cannot be checked"
        case let remaining? where remaining > 0:
            return ResubmitEligibility.manualMoveWaitHint(waitInterval: interval, remaining: remaining)
        default:
            return nil
        }
    }

    func manualMoveDestinations(from cluster: ClusterConfig) -> [MoveDestination] {
        resubmit.moveDestinations(from: cluster, clusters: model.clusters)
    }

    /// Records the move and lets the normal reconcile pass run it; returns an error message when it cannot start.
    func startManualResubmit(job: ActiveJob, source: ClusterConfig, destination: ClusterConfig) async -> String? {
        guard let master = ResubmitEligibility.masterID(of: job.id) else { return "Unsupported job id \(job.id)" }
        _ = resubmit.effectiveWaitInterval(settings: settings)
        switch await resubmit.startManualMove(
            masterJobID: master,
            sourceClusterID: source.id,
            destinationClusterID: destination.id,
            clusters: model.clusters
        ) {
        case .failure(let error):
            return error.message
        case .success:
            Task { @MainActor [weak self] in
                await self?.reconcileResubmit()
            }
            return nil
        }
    }

    func canCancelJob(_ job: ActiveJob, on view: ClusterView) -> Bool {
        ResubmitEligibility.canCancelJob(state: job.state, clusterStatus: view.status)
    }

    func cancelJobHint(on view: ClusterView) -> String? {
        view.status == .live ? nil : "— not logged in"
    }

    /// Cleans up an active move if needed, then `scancel`s this card's id. Triggers a refresh on success.
    func cancelJob(_ job: ActiveJob, on cluster: ClusterConfig) async -> String? {
        let jobID = ResubmitEligibility.scancelJobID(for: job)
        switch await resubmit.cancelJob(clusterID: cluster.id, jobID: jobID, clusters: model.clusters) {
        case .failure(let error):
            return error.message
        case .success:
            Task { @MainActor [weak self] in
                await self?.refreshAll(.manual)
            }
            return nil
        }
    }

    func dismissFailedResubmitMove(_ id: UUID) {
        resubmit.dismissFailedMove(id, clusters: model.clusters)
    }

    func canDismissFailedResubmitMove(_ id: UUID) -> Bool {
        resubmit.canDismissFailedMove(id, clusters: model.clusters)
    }

    var hasFinishedResubmitMoves: Bool {
        resubmit.hasClearableFinishedMoves(in: model.clusters)
    }

    func clearFinishedResubmitMoves() {
        resubmit.clearFinishedMoves(clusters: model.clusters)
    }

    func cancelResubmitMove(_ id: UUID) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            _ = await self.resubmit.cancelMove(id, clusters: self.model.clusters)
            self.updateResubmitLoop()
        }
    }

    func dismissAutoDebug(_ sessionID: UUID) {
        autoDebug.dismiss(sessionID)
        countdownNow = Date()
        updateAutoDebugLoop()
    }

    func dismissAgentUnavailableAlert() {
        autoDebug.dismissAgentUnavailableAlert()
    }

    func enableUnsandboxedCodexAndRetry(_ sessionID: UUID) {
        autoDebug.dismissAgentUnavailableAlert()
        settings.allowUnsandboxedCodex = true
        chooseAutoDebugAgent(sessionID, agent: .codex)
    }

    func startManualAutoDebug(cluster: ClusterConfig, job: EndedJob) {
        let key = Self.manualJobKey(clusterID: cluster.id, jobID: job.id)
        guard job.isManualDebugEligible,
              isClusterLive(cluster.id),
              !inspectingManualJobKeys.contains(key)
        else {
            return
        }

        inspectingManualJobKeys.insert(key)
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.inspectingManualJobKeys.remove(key) }
            await self.autoDebug.startManualDebug(
                cluster: cluster,
                job: job,
                clusters: self.model.clusters,
                settings: self.settings
            )
            self.countdownNow = Date()
            self.updateAutoDebugLoop()
        }
    }

    private func runBusyAutoDebugAction(_ sessionID: UUID, operation: @escaping @MainActor () async -> Void) {
        guard !busyAutoDebugSessionIDs.contains(sessionID) else { return }
        busyAutoDebugSessionIDs.insert(sessionID)
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.busyAutoDebugSessionIDs.remove(sessionID)
                self.countdownNow = Date()
                self.updateAutoDebugLoop()
            }
            await operation()
        }
    }

    private static func manualJobKey(clusterID: UUID, jobID: String) -> String {
        "\(clusterID.uuidString)-\(jobID)"
    }

    /// Saves added clusters, regenerates `ssh_config`, and transitions out of onboarding or the add-cluster sheet.
    func completeAddClusters(_ merged: [ClusterConfig], loginIDs: [UUID], isSheet: Bool) async throws {
        if !isSheet {
            isCompletingOnboarding = true
        }
        defer {
            if !isSheet {
                isCompletingOnboarding = false
            }
        }

        try applyAndSaveClusters(merged)
        await regenerateSSHConfig()

        if isSheet {
            if !loginIDs.isEmpty {
                dismissAddClusterSheetAndLogin(loginIDs)
            } else {
                isAddingCluster = false
            }
        } else if !loginIDs.isEmpty {
            login(loginIDs)
        }
        notifyStateChanged()
    }

    private func applyAndSaveClusters(_ configs: [ClusterConfig]) throws {
        let previousByID = Dictionary(
            model.clusters.map { ($0.config.id, $0.config) },
            uniquingKeysWith: { first, _ in first }
        )
        try model.setClusters(configs)

        let validIDs = Set(configs.map(\.id))
        let updatedByID = Dictionary(
            configs.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        loginErrors = loginErrors.filter { id, _ in
            guard let updated = updatedByID[id], updated.enabled else {
                return false
            }
            guard let previous = previousByID[id] else {
                return true
            }
            return !previous.hasConnectionChange(comparedTo: updated)
        }
        resolvedControlPaths = resolvedControlPaths.filter { validIDs.contains($0.key) }
    }

    /// Walks `ids` sequentially, probing existing shared connections and presenting `LoginSheet` only when login is required.
    func login(_ ids: [UUID]) {
        guard !isShuttingDown else { return }
        var seen = Set<UUID>()
        let validIDs = Set(model.clusters.filter(\.config.enabled).map(\.config.id))
        let filtered = ids.filter { validIDs.contains($0) && seen.insert($0).inserted }

        cancelLogin()
        guard !filtered.isEmpty else { return }

        loginGeneration &+= 1
        let generation = loginGeneration
        loginQueue = filtered
        #if os(macOS)
        loginTask = Task { @MainActor [weak self] in
            await self?.runLoginQueue(filtered, generation: generation)
        }
        #elseif os(Linux)
        loginTask = startLinuxSessionTask { await $0.runLoginQueue(filtered, generation: generation) }
        #endif
    }

    /// Closes the add-cluster sheet and launches `login(_:)` once sheet dismissal completes.
    func dismissAddClusterSheetAndLogin(_ ids: [UUID]) {
        pendingLoginAfterAddSheet = ids
        isAddingCluster = false
    }

    /// Runs any deferred login queue after the add-cluster sheet finishes dismissing.
    func handleSheetDismissed() {
        guard !isAddingCluster, !pendingLoginAfterAddSheet.isEmpty else { return }
        let ids = pendingLoginAfterAddSheet
        pendingLoginAfterAddSheet = []
        login(ids)
    }

    /// Cancels any active interactive login session and clears queued login state.
    func cancelLogin() {
        loginGeneration &+= 1
        pendingLoginAfterAddSheet = []
        if case .session(let controller) = activeLoginState {
            if let error = controller.recordedError {
                loginErrors[controller.cluster.id] = error
            }
            controller.stop()
        }
        loginTask?.cancel()
        loginTask = nil
        activeLoginState = nil
        loginQueue = []

        for view in model.clusters where view.status == .loggingIn {
            model.setLoggingIn(view.config.id, false)
        }
        notifyStateChanged()
    }

    /// Returns a cached or expanded default socket path immediately for display before async `ssh -G` resolution completes.
    func immediateControlPath(for cluster: ClusterConfig) -> String {
        if let cached = resolvedControlPaths[cluster.id], !cached.isEmpty {
            return cached
        }
        let userConfigText = (try? String(contentsOf: paths.userSSHConfig, encoding: .utf8)) ?? ""
        let template = ControlPathResolver.userTemplate(
            configText: userConfigText,
            alias: cluster.sshAlias,
            hostName: cluster.host
        ) ?? paths.socketTemplate
        return NSString(string: template).expandingTildeInPath
    }

    /// Resolves the live `ControlPath` socket path for `cluster` and reports whether `~/.ssh/config` already defines one.
    func resolvedControlPathInfo(for cluster: ClusterConfig) async -> (controlPath: String, fromUserConfig: Bool) {
        let userConfigText = (try? String(contentsOf: paths.userSSHConfig, encoding: .utf8)) ?? ""
        let userTemplate = ControlPathResolver.userTemplate(
            configText: userConfigText,
            alias: cluster.sshAlias,
            hostName: cluster.host
        )
        let resolved = await ControlPathResolver.resolve(
            cluster: cluster,
            userConfigText: userConfigText,
            appTemplate: paths.socketTemplate,
            runner: runner
        )
        return (resolved.controlPath, userTemplate != nil)
    }

    /// Formats an optional `~/.ssh/config` block allowing Terminal sessions to share the app's `ControlPath` socket.
    func sshReuseSnippet(for cluster: ClusterConfig, controlPath: String) -> String {
        let trimmedAlias = cluster.sshAlias?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let trimmedName = cluster.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let hostAlias: String
        if !trimmedAlias.isEmpty {
            hostAlias = trimmedAlias
        } else if !trimmedName.isEmpty && !trimmedName.contains(where: \.isWhitespace) {
            hostAlias = trimmedName
        } else {
            hostAlias = cluster.generatedAlias
        }

        let formattedPath = controlPath.contains(where: \.isWhitespace)
            ? "\"\(controlPath)\""
            : controlPath

        return """
        Host \(hostAlias)
          HostName \(cluster.host)
          User \(cluster.username)
          ControlMaster auto
          ControlPath \(formattedPath)
          ControlPersist yes
        """
    }

    /// Username shown in the panel header, preferring the first enabled cluster.
    var displayUsername: String {
        if let enabledUser = model.clusters.first(where: { $0.config.enabled && !$0.config.username.isEmpty })?.config.username {
            return enabledUser
        }
        if let firstUser = model.clusters.first(where: { !$0.config.username.isEmpty })?.config.username {
            return firstUser
        }
        return NSUserName()
    }

    /// Most recent snapshot fetch date across enabled clusters.
    var latestSnapshotDate: Date? {
        model.clusters
            .filter(\.config.enabled)
            .compactMap(\.snapshot?.fetchedAt)
            .max()
    }

    /// Identifiers of enabled clusters that are not currently `.live` or `.loggingIn`.
    var staleOrErrorEnabledClusterIDs: [UUID] {
        model.clusters
            .filter { $0.config.enabled && $0.status != .live && $0.status != .loggingIn }
            .map(\.config.id)
    }

    /// Resolves the effective error for `view`, combining failed interactive logins with `MonitorModel.lastError`.
    func effectiveError(for view: ClusterView) -> ClusterError? {
        guard view.config.enabled, view.status != .live, view.status != .loggingIn else {
            return nil
        }
        if let loginError = loginErrors[view.config.id] {
            return loginError
        }
        if let recorded = model.lastError[view.config.id] {
            return recorded
        }
        if case .error(let error) = view.status {
            return error
        }
        return nil
    }

    /// Resolves the effective display status for `view`, surfacing failed interactive login errors instead of `.needsLogin`.
    func effectiveStatus(for view: ClusterView) -> ClusterStatus {
        guard view.config.enabled else { return view.status }
        if view.status == .needsLogin, let error = effectiveError(for: view), error != .needsLogin {
            return .error(error)
        }
        if case .error = view.status, let error = effectiveError(for: view) {
            return .error(error)
        }
        return view.status
    }

    private func runLoginQueue(_ ids: [UUID], generation: UInt64) async {
        defer {
            if loginGeneration == generation {
                loginTask = nil
                activeLoginState = nil
                loginQueue = []
                notifyStateChanged()
            }
        }

        await regenerateSSHConfigIfUserConfigChanged()
        guard !Task.isCancelled, loginGeneration == generation else { return }

        for (index, id) in ids.enumerated() {
            guard !Task.isCancelled, loginGeneration == generation else { break }
            let shouldContinue = await processQueuedCluster(
                id: id,
                position: index + 1,
                total: ids.count,
                generation: generation
            )
            if !shouldContinue {
                break
            }
        }
    }

    private func processQueuedCluster(
        id: UUID,
        position: Int,
        total: Int,
        generation: UInt64
    ) async -> Bool {
        guard let cluster = model.clusters.first(where: { $0.config.id == id && $0.config.enabled })?.config else {
            return true
        }

        loginErrors.removeValue(forKey: id)
        model.setLoggingIn(id, true)
        var didResetLoggingIn = false
        defer {
            if !didResetLoggingIn {
                model.setLoggingIn(id, false)
            }
        }

        if activeLoginState != nil {
            activeLoginState = .preparing(
                cluster: cluster,
                position: position,
                total: total,
                status: "Checking existing connection…"
            )
        }

        let transport = SharedSSHTransport(
            alias: cluster.generatedAlias,
            configPath: paths.sshConfig.path,
            runner: runner
        )

        if await transport.probe() == .usable {
            guard !Task.isCancelled, loginGeneration == generation else { return false }
            loginErrors.removeValue(forKey: id)
            model.setLoggingIn(id, false)
            didResetLoggingIn = true
            if position == total {
                activeLoginState = nil
            }
            triggerAfterLoginRefresh(for: id)
            return true
        }

        guard !Task.isCancelled, loginGeneration == generation else { return false }

        if activeLoginState != nil {
            activeLoginState = .preparing(
                cluster: cluster,
                position: position,
                total: total,
                status: "Freeing stale socket…"
            )
        }

        await transport.removeStaleControlSocket()
        guard !Task.isCancelled, loginGeneration == generation else { return false }

        let controller = LoginSessionController(
            cluster: cluster,
            configPath: paths.sshConfig.path,
            position: position,
            total: total,
            executable: loginExecutable
        )
        activeLoginState = .session(controller)

        let outcome = await controller.run()
        #if os(Linux)
        await controller.waitForCancellation()
        #endif
        guard loginGeneration == generation else {
            return false
        }

        switch outcome {
        case .succeeded:
            loginErrors.removeValue(forKey: id)
            model.setLoggingIn(id, false)
            didResetLoggingIn = true
            if position == total {
                activeLoginState = nil
            }
            triggerAfterLoginRefresh(for: id)
            return true

        case .skipped(let error):
            if let error {
                loginErrors[id] = error
            }
            model.setLoggingIn(id, false)
            didResetLoggingIn = true
            notifyStateChanged()
            return true

        case .stopped(let error):
            if let error {
                loginErrors[id] = error
            }
            model.setLoggingIn(id, false)
            didResetLoggingIn = true
            notifyStateChanged()
            return false
        }
    }

    private func triggerAfterLoginRefresh(for id: UUID) {
        notifyStateChanged()
        #if os(macOS)
        Task { @MainActor [weak self] in
            await self?.refreshAfterLogin(for: id)
        }
        #elseif os(Linux)
        startLinuxSessionTask { await $0.refreshAfterLogin(for: id) }
        #endif
    }

    private func refreshAfterLogin(for id: UUID) async {
        guard !isShuttingDown else { return }
        await model.refresh(id, .afterLogin)
        guard !isShuttingDown else { return }
        syncLoginError(for: id)
        await reconcileAutoDebugAndUpdateLoop()
        notifyStateChanged()
    }

    private func reconcileAutoDebugAndUpdateLoop() async {
        guard !isShuttingDown else { return }
        await autoDebug.reconcile(clusters: model.clusters, settings: settings)
        guard !isShuttingDown else { return }
        countdownNow = Date()
        updateAutoDebugLoop()
    }

    private func reconcileResubmit() async {
        guard !isShuttingDown else { return }
        await resubmit.reconcile(clusters: model.clusters, settings: settings)
        updateResubmitLoop()
    }

    /// Runs a 30 s loop only while a Globus transfer is polling or a losing-side `scancel` is being retried.
    private func updateResubmitLoop() {
        guard didBootstrap, !isShuttingDown else { return }
        let shouldRun = resubmit.hasActiveWork
        guard shouldRun != isResubmitLoopRunning else { return }
        isResubmitLoopRunning = shouldRun

        let nextTask: Task<Void, Never>? = shouldRun
            ? Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(30))
                    guard !Task.isCancelled, let self else { break }
                    await self.reconcileResubmit()
                }
            }
            : nil
        let previous = resubmitTaskLock.withLock { current -> Task<Void, Never>? in
            let old = current
            current = nextTask
            return old
        }
        previous?.cancel()
    }

    private func updateAutoDebugLoop() {
        guard didBootstrap, !isShuttingDown else { return }

        let desiredMode: AutoDebugLoopMode?
        if autoDebug.hasPendingCountdowns {
            desiredMode = .countdown1s
        } else if autoDebug.hasActiveRemoteRuns {
            desiredMode = .remotePoll10s
        } else {
            desiredMode = nil
        }

        guard desiredMode != autoDebugLoopMode else { return }
        autoDebugLoopMode = desiredMode

        guard let desiredMode else {
            let previous = autoDebugTaskLock.withLock { current -> Task<Void, Never>? in
                let old = current
                current = nil
                return old
            }
            previous?.cancel()
            return
        }

        let nextTask = Task { [weak self] in
            var tickCount = 0
            while !Task.isCancelled {
                let sleepSeconds: Int = (desiredMode == .countdown1s) ? 1 : 10
                try? await Task.sleep(for: .seconds(sleepSeconds))
                guard !Task.isCancelled, let self, !self.isShuttingDown else { break }

                tickCount += 1
                switch desiredMode {
                case .countdown1s:
                    self.countdownNow = Date()
                    await self.autoDebug.tick(clusters: self.model.clusters, settings: self.settings)
                    guard !self.isShuttingDown else { return }
                    if tickCount % 10 == 0, self.autoDebug.hasActiveRemoteRuns {
                        await self.autoDebug.pollActiveRuns(clusters: self.model.clusters, settings: self.settings)
                    }
                case .remotePoll10s:
                    if self.autoDebug.hasActiveRemoteRuns {
                        await self.autoDebug.pollActiveRuns(clusters: self.model.clusters, settings: self.settings)
                    }
                    guard !self.isShuttingDown else { return }
                    await self.autoDebug.tick(clusters: self.model.clusters, settings: self.settings)
                }

                guard !Task.isCancelled, !self.isShuttingDown else { break }
                self.countdownNow = Date()
                self.updateAutoDebugLoop()
            }
        }

        let previous = autoDebugTaskLock.withLock { current -> Task<Void, Never>? in
            let old = current
            current = nextTask
            return old
        }
        previous?.cancel()
    }

    private func notifyStateChanged() {
        guard !isShuttingDown else { return }
        #if os(macOS)
        stayAwake.update(
            enabled: settings.stayAwakeWhilePluggedIn,
            liveConnections: model.liveCount()
        )
        #elseif os(Linux)
        systemEventsLock.withLock { $0 }?.setInhibitionRequested(
            settings.stayAwakeWhilePluggedIn && model.liveCount() > 0
        )
        #endif
        onStateChange?()
    }

    private func clearResolvedLoginErrors() {
        for view in model.clusters where view.status == .live {
            loginErrors.removeValue(forKey: view.config.id)
        }
    }

    private func syncLoginError(for id: UUID) {
        if let view = model.clusters.first(where: { $0.config.id == id }), view.status == .live {
            loginErrors.removeValue(forKey: id)
        }
    }

    private func regenerateSSHConfigIfUserConfigChanged() async {
        while let existing = activeSSHConfigTask {
            await existing.value
        }
        let currentMTime = Self.modificationDate(of: paths.userSSHConfig)
        if !hasGeneratedSSHConfig
            || currentMTime != lastUserSSHConfigMTime
            || attemptedSSHConfigGeneration < requestedSSHConfigGeneration {
            await regenerateSSHConfig()
        }
    }

    private func performRegenerateSSHConfig() async {
        let mtime = Self.modificationDate(of: paths.userSSHConfig)
        let userConfigText = (try? String(contentsOf: paths.userSSHConfig, encoding: .utf8)) ?? ""

        let enabledClusters = model.clusters.map(\.config).filter(\.enabled)
        let appTemplate = paths.socketTemplate
        let runner = self.runner

        // Collect plain results first, then assemble outside the task group. Returning a
        // tuple of collections straight out of `withTaskGroup` miscompiled under `-c release`
        // (SIGSEGV reading the array buffer in `GeneratedSSHConfig.write`).
        var results: [ResolvedClusterBlock] = []
        await withTaskGroup(of: ResolvedClusterBlock.self) { group in
            for (index, cluster) in enabledClusters.enumerated() {
                group.addTask {
                    let resolved = await ControlPathResolver.resolve(
                        cluster: cluster,
                        userConfigText: userConfigText,
                        appTemplate: appTemplate,
                        runner: runner
                    )
                    let block = GeneratedSSHConfig.block(
                        for: cluster,
                        sshG: resolved.sshG,
                        controlPath: resolved.controlPath
                    )
                    return ResolvedClusterBlock(
                        index: index, id: cluster.id, block: block, controlPath: resolved.controlPath
                    )
                }
            }
            for await result in group {
                results.append(result)
            }
        }

        guard !isShuttingDown else { return }
        results.sort { $0.index < $1.index }
        let orderedBlocks = results.map(\.block)
        var pathsByID: [UUID: String] = [:]
        for result in results {
            pathsByID[result.id] = result.controlPath
        }

        do {
            try GeneratedSSHConfig.write(blocks: orderedBlocks, to: paths.sshConfig)
            resolvedControlPaths = pathsByID
            lastUserSSHConfigMTime = mtime
            hasGeneratedSSHConfig = true
        } catch {
            // Leave generation state unchanged so subsequent refresh ticks retry the write.
        }
    }

    private static func makeTransportFactory(
        paths: AppPaths,
        runner: CommandRunner
    ) -> @Sendable (ClusterConfig) -> [ClusterTransport] {
        let sshConfigPath = paths.sshConfig.path
        return { cluster in
            cluster.methods.map { method in
                switch method {
                case .sharedSSH:
                    SharedSSHTransport(
                        alias: cluster.generatedAlias,
                        configPath: sshConfigPath,
                        runner: runner
                    )
                }
            }
        }
    }

    private static func modificationDate(of fileURL: URL) -> Date? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: fileURL.path) else {
            return nil
        }
        return attributes[.modificationDate] as? Date
    }

    private static func clampedIntervalMinutes(_ value: Int) -> Int {
        max(1, min(30, value))
    }
}

/// One cluster's generated `ssh_config` block plus its resolved socket path.
private struct ResolvedClusterBlock: Sendable {
    let index: Int
    let id: UUID
    let block: String
    let controlPath: String
}
