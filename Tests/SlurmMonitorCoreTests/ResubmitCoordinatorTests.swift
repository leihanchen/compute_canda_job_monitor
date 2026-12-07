import Foundation
import Testing
@testable import SlurmMonitorCore

@MainActor
@Test func coordinatorDoesNothingWhileTheSettingIsOff() async {
    let rig = ResubmitRig()
    defer { rig.cleanUp() }
    let coordinator = rig.makeCoordinator()

    await coordinator.reconcile(clusters: rig.views(), settings: AppSettings())

    #expect(coordinator.moves.isEmpty)
    #expect(rig.globus.sessionChecks == 0)
    #expect(rig.globus.starts.isEmpty)
}

@MainActor
@Test func coordinatorPausesAndNotifiesOnceWhenGlobusIsSignedOut() async {
    let rig = ResubmitRig()
    defer { rig.cleanUp() }
    rig.globus.session = .signedOut
    let coordinator = rig.makeCoordinator()

    await coordinator.reconcile(clusters: rig.views(), settings: resubmitOn)
    await coordinator.reconcile(clusters: rig.views(), settings: resubmitOn)

    #expect(coordinator.moves.isEmpty)
    #expect(coordinator.globusStatus == .signedOut)
    #expect(rig.notes.items.map(\.title) == ["Automatic resubmission is paused"])
}

@MainActor
@Test func coordinatorLeavesJobsUnderTheWaitIntervalAlone() async {
    let rig = ResubmitRig()
    defer { rig.cleanUp() }
    let coordinator = rig.makeCoordinator()

    await coordinator.reconcile(
        clusters: rig.views(jobs: [rig.pendingArray(submittedHoursAgo: 23)]),
        settings: resubmitOn
    )

    #expect(coordinator.moves.isEmpty)
}

@MainActor
@Test func coordinatorStartsOneTransferOfTheRepository() async throws {
    let rig = ResubmitRig()
    defer { rig.cleanUp() }
    let coordinator = rig.makeCoordinator()

    await coordinator.reconcile(clusters: rig.views(), settings: resubmitOn)
    await coordinator.reconcile(clusters: rig.views(), settings: resubmitOn)

    let move = try #require(coordinator.moves.first)
    #expect(coordinator.moves.count == 1)
    #expect(move.step == .transferring)
    #expect(move.originalJobID == "100")
    #expect(move.isArray)
    #expect(move.arrayRange == "0-99%10")
    #expect(move.destinationClusterName == "nibi")
    #expect(move.editRoot == "/project/def-pi/repo")
    #expect(move.scriptPath == "/project/def-pi/repo/train.slurm")
    #expect(move.globusTaskID == "task-1")
    #expect(
        rig.globus.starts == [
            ResubmitGlobus.Start(
                source: GlobusEndpointPath(collectionID: "col-rorqual", path: "/project/def-pi/repo"),
                destination: GlobusEndpointPath(collectionID: "col-nibi", path: "/project/def-pi/repo"),
                label: "smon-\(move.id.uuidString.lowercased())"
            )
        ]
    )
    #expect(rig.sourceTransport.scripts.allSatisfy { !$0.contains("scancel") })
}

@MainActor
@Test func coordinatorTransfersToTheDestinationsMatchingStorageRootAndSubmitsThere() async throws {
    let rig = ResubmitRig()
    defer { rig.cleanUp() }
    rig.world.set(\.destinationRoots, "home|/home/t/tester|\nproject/def-pi|/project/6099999/def-pi|")
    let coordinator = rig.makeCoordinator()

    await coordinator.reconcile(clusters: rig.views(), settings: resubmitOn)
    rig.globus.taskResult = .success(.succeeded)
    await coordinator.reconcile(clusters: rig.views(), settings: resubmitOn)

    let move = try #require(coordinator.moves.first)
    #expect(move.step == .racing)
    #expect(move.editRoot == "/project/def-pi/repo")
    #expect(rig.globus.starts.first?.source.path == "/project/def-pi/repo")
    #expect(rig.globus.starts.first?.destination.path == "/project/6099999/def-pi/repo")
    #expect(rig.destinationTransport.scripts.contains { $0.contains("mkdir -p '/project/6099999/def-pi/repo'") })
    let script = try #require(rig.world.read(\.submitScripts).first)
    #expect(script.contains("cd '/project/6099999/def-pi/repo/run'"))
    #expect(script.contains("'/project/6099999/def-pi/repo/train.slurm' '--lr' '1e-4'"))
    #expect(move.warning?.contains("/project/def-pi/repo/train.py") == true)
}

@MainActor
@Test func coordinatorRefusesARepositoryOutsideEveryStorageRoot() async throws {
    let rig = ResubmitRig()
    defer { rig.cleanUp() }
    rig.world.set(\.sourceRoots, "home|/home/tester|/home/tester")
    let coordinator = rig.makeCoordinator()

    await coordinator.reconcile(clusters: rig.views(), settings: resubmitOn)

    let move = try #require(coordinator.moves.first)
    #expect(move.step == .failed)
    #expect(move.lastError == "/project/def-pi/repo is outside the home, project and scratch storage of rorqual, so the job is not resubmitted")
    #expect(rig.globus.starts.isEmpty)
    #expect(rig.notes.items.map(\.title) == ["Resubmission failed"])
}

@MainActor
@Test func coordinatorSkipsAClusterWithoutTheGroupAllocation() async throws {
    let rig = ResubmitRig()
    defer { rig.cleanUp() }
    rig.world.set(\.destinationRoots, "home|/home/t/tester|")
    let coordinator = rig.makeCoordinator()

    await coordinator.reconcile(clusters: rig.views(), settings: resubmitOn)

    let move = try #require(coordinator.moves.first)
    #expect(move.step == .failed)
    #expect(move.lastError == "project group def-pi not found on nibi (add a pairing in Settings)")
    #expect(rig.globus.starts.isEmpty)
}

@MainActor
@Test func coordinatorWarnsAboutScriptPathsOutsideTheRepositoryButStillMoves() async throws {
    let rig = ResubmitRig()
    defer { rig.cleanUp() }
    rig.world.set(\.scriptText, "#!/bin/bash\npython /project/def-pi/repo/train.py --data /project/def-pi/shared/data.csv\n")
    let coordinator = rig.makeCoordinator()

    await coordinator.reconcile(clusters: rig.views(), settings: resubmitOn)

    let move = try #require(coordinator.moves.first)
    #expect(move.step == .transferring)
    #expect(move.warning?.contains("/project/def-pi/shared/data.csv") == true)
    #expect(rig.notes.items.map(\.title) == ["Resubmission: script paths may not exist on the destination"])
}

@MainActor
@Test func coordinatorFailsAndNotifiesWhenNoClusterQualifies() async throws {
    let rig = ResubmitRig()
    defer { rig.cleanUp() }
    rig.world.set(\.testOnly, "sbatch: error: Invalid account")
    let coordinator = rig.makeCoordinator()

    await coordinator.reconcile(clusters: rig.views(), settings: resubmitOn)

    let move = try #require(coordinator.moves.first)
    #expect(move.step == .failed)
    #expect(move.lastError == "nibi: sbatch --test-only rejected: sbatch: error: Invalid account")
    #expect(rig.globus.starts.isEmpty)
    #expect(rig.notes.items.map(\.title) == ["Resubmission failed"])
    #expect(rig.mailer.sent.isEmpty)
}

@MainActor
@Test func coordinatorEmailsFailuresOnlyWhenTheCheckboxAndAddressAreSet() async throws {
    let rig = ResubmitRig()
    defer { rig.cleanUp() }
    rig.world.set(\.testOnly, "sbatch: error: Invalid account")
    let coordinator = rig.makeCoordinator()
    let settings = AppSettings(
        notificationEmail: " me@example.com ",
        autoResubmitEnabled: true,
        emailResubmitFailuresEnabled: true
    )

    await coordinator.reconcile(clusters: rig.views(), settings: settings)

    let sent = try #require(rig.mailer.sent.first)
    #expect(sent.recipient == "me@example.com")
    #expect(sent.subject == "Slurm Monitor: resubmission failed for train")
    #expect(sent.body.contains("rorqual → no cluster chosen: choose cluster failed"))
    #expect(coordinator.moves.first?.emailStatus == "sent")
}

@MainActor
@Test func coordinatorFailsTheMoveWhenSourceInspectionIsIneligible() async throws {
    let rig = ResubmitRig()
    defer { rig.cleanUp() }
    rig.sourceTransport.runHandler = { script, _ in
        if script.contains("@@SCONTROL") {
            return "@@SCONTROL\nJobId=100 JobName=train WorkDir=/w Command=(null) SubmitTime=Unknown StartTime=Unknown SubmitLine=sbatch --wrap=\"sleep 1\"\n@@SACCT_META\n@@SUBMITLINE\n@@END\n"
        }
        return ""
    }
    let coordinator = rig.makeCoordinator()

    await coordinator.reconcile(clusters: rig.views(), settings: resubmitOn)

    #expect(coordinator.moves.first?.step == .failed)
    #expect(rig.globus.starts.isEmpty)
}

@MainActor
@Test func finishedTransferSubmitsTheTaggedCopyAndStartsTheRace() async throws {
    let rig = ResubmitRig()
    defer { rig.cleanUp() }
    let coordinator = rig.makeCoordinator()
    await coordinator.reconcile(clusters: rig.views(), settings: resubmitOn)
    rig.globus.taskResult = .success(.succeeded)

    await coordinator.reconcile(clusters: rig.views(), settings: resubmitOn)

    let move = try #require(coordinator.moves.first)
    #expect(move.step == .racing)
    #expect(move.copyJobID == "555")
    let script = try #require(rig.world.read(\.submitScripts).first)
    #expect(script.contains("'--array=0-99%10'"))
    #expect(script.contains("--comment=smon-move:\(move.id.uuidString.lowercased())"))
    #expect(script.contains("cd '/project/def-pi/repo/run'"))
    #expect(script.contains("'/project/def-pi/repo/train.slurm' '--lr' '1e-4'"))
    #expect(rig.world.read(\.scancels).isEmpty)
}

@MainActor
@Test func aRejectedCopySubmissionFailsTheMoveWithoutCancellingTheOriginal() async throws {
    let rig = ResubmitRig()
    defer { rig.cleanUp() }
    rig.world.set(\.submitOutput, "@@ERR sbatch: error: Invalid account")
    let coordinator = rig.makeCoordinator()
    await coordinator.reconcile(clusters: rig.views(), settings: resubmitOn)
    rig.globus.taskResult = .success(.succeeded)

    await coordinator.reconcile(clusters: rig.views(), settings: resubmitOn)

    #expect(coordinator.moves.first?.step == .failed)
    #expect(coordinator.moves.first?.lastError == "sbatch: error: Invalid account")
    #expect(rig.world.read(\.scancels).isEmpty)
}

@MainActor
@Test func aFailedTransferFailsTheMoveAndLeavesTheOriginalQueued() async throws {
    let rig = ResubmitRig()
    defer { rig.cleanUp() }
    let coordinator = rig.makeCoordinator()
    await coordinator.reconcile(clusters: rig.views(), settings: resubmitOn)
    rig.globus.taskResult = .success(.failed("Endpoint not found"))

    await coordinator.reconcile(clusters: rig.views(), settings: resubmitOn)

    #expect(coordinator.moves.first?.step == .failed)
    #expect(coordinator.moves.first?.lastError == "Endpoint not found")
    #expect(rig.world.read(\.scancels).isEmpty)
}

@MainActor
@Test func aTransferWithNoProgressForTheStallWindowIsCancelledAndFailed() async throws {
    let rig = ResubmitRig()
    defer { rig.cleanUp() }
    let coordinator = rig.makeCoordinator()
    await coordinator.reconcile(clusters: rig.views(), settings: resubmitOn)
    rig.globus.taskResult = .success(.active(progress: 10))

    await coordinator.reconcile(clusters: rig.views(), settings: resubmitOn)
    rig.clock.advance(by: 1_799)
    await coordinator.reconcile(clusters: rig.views(), settings: resubmitOn)
    #expect(coordinator.moves.first?.step == .transferring)

    rig.clock.advance(by: 2)
    await coordinator.reconcile(clusters: rig.views(), settings: resubmitOn)

    #expect(coordinator.moves.first?.step == .failed)
    #expect(coordinator.moves.first?.lastError == "Transfer stalled for 30 minutes (no progress)")
    #expect(rig.globus.cancelled == ["task-1"])
}

@MainActor
@Test func aSessionThatExpiresMidTransferFailsTheMove() async throws {
    let rig = ResubmitRig()
    defer { rig.cleanUp() }
    let coordinator = rig.makeCoordinator()
    await coordinator.reconcile(clusters: rig.views(), settings: resubmitOn)
    rig.globus.taskResult = .failure(.commandFailed("Authentication required"))
    rig.globus.session = .signedOut

    await coordinator.reconcile(clusters: rig.views(), settings: resubmitOn)

    #expect(coordinator.moves.first?.step == .failed)
    #expect(coordinator.moves.first?.lastError == GlobusError.notSignedIn.message)
}

@MainActor
@Test func aRestartResumesTheTransferWithoutStartingASecondOne() async throws {
    let rig = ResubmitRig()
    defer { rig.cleanUp() }
    let first = rig.makeCoordinator()
    await first.reconcile(clusters: rig.views(), settings: resubmitOn)
    #expect(first.moves.first?.step == .transferring)

    let restarted = rig.makeCoordinator()
    rig.globus.taskResult = .success(.succeeded)
    await restarted.reconcile(clusters: rig.views(), settings: resubmitOn)

    #expect(rig.globus.starts.count == 1)
    #expect(restarted.moves.count == 1)
    #expect(restarted.moves.first?.step == .racing)
}

@MainActor
@Test func theSameJobIsNeverMovedTwice() async throws {
    let rig = ResubmitRig()
    defer { rig.cleanUp() }
    let coordinator = rig.makeCoordinator()

    for _ in 0..<3 {
        await coordinator.reconcile(clusters: rig.views(), settings: resubmitOn)
    }

    #expect(coordinator.moves.count == 1)
    #expect(rig.globus.starts.count == 1)
}

@MainActor
@Test func unreachableSourceKeepsAMoveWaitingInsteadOfFailingIt() async throws {
    let rig = ResubmitRig()
    defer { rig.cleanUp() }
    rig.sourceTransport.probeResult = .unavailable(.needsLogin)
    let coordinator = rig.makeCoordinator()

    await coordinator.reconcile(clusters: rig.views(), settings: resubmitOn)

    #expect(coordinator.moves.first?.step == .inspecting)
    #expect(rig.notes.items.isEmpty)
}

@MainActor
@Test func coordinatorDoesNotEmailWhenTheCheckboxIsOffOrTheAddressIsEmpty() async throws {
    let rig = ResubmitRig()
    defer { rig.cleanUp() }
    rig.world.set(\.testOnly, "sbatch: error: Invalid account")
    let coordinator = rig.makeCoordinator()

    await coordinator.reconcile(
        clusters: rig.views(),
        settings: AppSettings(notificationEmail: "me@example.com", autoResubmitEnabled: true, emailResubmitFailuresEnabled: false)
    )
    #expect(coordinator.moves.first?.step == .failed)
    #expect(rig.notes.items.map(\.title) == ["Resubmission failed"])
    #expect(rig.mailer.sent.isEmpty)

    let second = ResubmitRig()
    defer { second.cleanUp() }
    second.world.set(\.testOnly, "sbatch: error: Invalid account")
    let other = second.makeCoordinator()

    await other.reconcile(
        clusters: second.views(),
        settings: AppSettings(notificationEmail: "  ", autoResubmitEnabled: true, emailResubmitFailuresEnabled: true)
    )
    #expect(other.moves.first?.step == .failed)
    #expect(second.mailer.sent.isEmpty)
}

@MainActor
@Test func aSecondMoveWaitsWhileAnotherTransfersTheSameDestinationTree() async throws {
    let rig = ResubmitRig()
    defer { rig.cleanUp() }
    var other = ResubmitMove(
        sourceClusterID: rig.source.id,
        sourceClusterName: "rorqual",
        originalJobID: "999",
        jobName: "other",
        isArray: false,
        step: .transferring,
        createdAt: rig.clock.now
    )
    other.destinationClusterID = rig.destination.id
    other.destinationClusterName = "nibi"
    other.editRoot = "/project/def-pi/repo"
    other.pathMapping = PathMapping(sourcePrefixes: ["/project/def-pi"], destinationRoot: "/project/def-pi")
    other.globusTaskID = "other-task"
    try rig.store.save(PersistedResubmitState(moves: [other]), now: rig.clock.now)
    let coordinator = rig.makeCoordinator()

    await coordinator.reconcile(clusters: rig.views(), settings: resubmitOn)

    #expect(rig.globus.starts.isEmpty)
    let waiting = try #require(coordinator.moves.first { $0.originalJobID == "100" })
    #expect(waiting.step == .picking)

    rig.globus.taskResult = .success(.succeeded)
    await coordinator.reconcile(clusters: rig.views(), settings: resubmitOn)

    #expect(rig.globus.starts.count == 1)
    #expect(coordinator.moves.first { $0.originalJobID == "100" }?.step == .transferring)
}

// MARK: Pairings, accounts, copies, persistence

@MainActor
@Test func pairingsFromSettingsReachThePickerAndTheSubmittedAccount() async throws {
    let rig = ResubmitRig()
    defer { rig.cleanUp() }
    rig.world.set(\.destinationRoots, "home|/home/t/tester|\nproject/aip-pi|/project/aip-pi|\n@@ACCOUNTS\naip-pi")
    rig.world.set(\.destinationDisk, "/project (project aip-pi)   100GB/1TB   10/1000k")
    var job = rig.pendingArray()
    job.account = "def-pi_gpu"
    job.gpus = 4
    let settings = AppSettings(
        autoResubmitEnabled: true,
        projectGroupPairings: [ProjectGroupPairing(["rorqual": "def-pi", "nibi": "aip-pi"])]
    )
    let coordinator = rig.makeCoordinator()

    await coordinator.reconcile(clusters: rig.views(jobs: [job]), settings: settings)
    rig.globus.taskResult = .success(.succeeded)
    await coordinator.reconcile(clusters: rig.views(jobs: [job]), settings: settings)

    let move = try #require(coordinator.moves.first)
    #expect(move.step == .racing)
    #expect(move.destinationAccount == "aip-pi")
    #expect(rig.globus.starts.first?.destination.path == "/project/aip-pi/repo")
    let probe = try #require(rig.destinationTransport.scripts.first { $0.contains("@@TESTONLY") })
    #expect(probe.contains("'--account=aip-pi'"))
    let submit = try #require(rig.world.read(\.submitScripts).first)
    #expect(submit.contains("cd '/project/aip-pi/repo/run'"))
    #expect(submit.contains("'--account=aip-pi' '--comment=smon-move:"))
}

@MainActor
@Test func withoutThePairingTheSameJobFailsWithAHintToAddOne() async throws {
    let rig = ResubmitRig()
    defer { rig.cleanUp() }
    rig.world.set(\.destinationRoots, "home|/home/t/tester|\nproject/aip-pi|/project/aip-pi|\n@@ACCOUNTS\naip-pi")
    let coordinator = rig.makeCoordinator()

    await coordinator.reconcile(clusters: rig.views(), settings: resubmitOn)

    #expect(coordinator.moves.first?.lastError == "project group def-pi not found on nibi (add a pairing in Settings)")
    #expect(rig.notes.items.map(\.title) == ["Resubmission failed"])
}

@MainActor
@Test func aCopyWhoseMoveRecordWasPrunedIsNotMovedAgain() async {
    let rig = ResubmitRig()
    defer { rig.cleanUp() }
    var copy = rig.pendingArray()
    copy.comment = "smon-move:3f0c2b1e-0000-4000-8000-000000000000"
    let coordinator = rig.makeCoordinator()

    await coordinator.reconcile(clusters: rig.views(jobs: [copy]), settings: resubmitOn)

    #expect(coordinator.moves.isEmpty)
    #expect(rig.sourceTransport.scripts.isEmpty)
}

private final class Seen: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [[ResubmitMove]] = []

    var snapshots: [[ResubmitMove]] {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }

    func record(_ moves: [ResubmitMove]) {
        lock.lock()
        stored.append(moves)
        lock.unlock()
    }
}

@MainActor
@Test func theMoveIsOnDiskBeforeTheSlowPickStarts() async throws {
    let rig = ResubmitRig()
    defer { rig.cleanUp() }
    let store = rig.store
    let seen = Seen()
    let probe = try #require(rig.destinationTransport.runHandler)
    rig.destinationTransport.runHandler = { script, timeout in
        if script.contains("@@TESTONLY") { seen.record((try? store.load().moves) ?? []) }
        return try await probe(script, timeout)
    }
    let views = rig.views()
    let coordinator = rig.makeCoordinator()

    await coordinator.reconcile(clusters: views, settings: resubmitOn)

    let onDisk = try #require(seen.snapshots.first)
    #expect(onDisk.map(\.step) == [.picking])
    // A restarted app (or a second tick) reading that file would not start the same move again.
    #expect(ResubmitEligibility.eligibleJobs(clusters: views, moves: onDisk, waitInterval: 0, now: rig.clock.now).isEmpty)
}

@MainActor
@Test func coordinatorReportsGlobusStatusEvenWhileTheFeatureIsOff() async {
    let rig = ResubmitRig()
    defer { rig.cleanUp() }
    rig.globus.session = .cliMissing
    let coordinator = rig.makeCoordinator()

    await coordinator.refreshGlobusStatus()

    #expect(coordinator.globusStatus == .cliMissing)
}

@MainActor
@Test func signingInToGlobusRefreshesTheStatus() async {
    let rig = ResubmitRig()
    defer { rig.cleanUp() }
    rig.globus.session = .signedOut
    let coordinator = rig.makeCoordinator()

    let result = await coordinator.signInToGlobus()

    #expect(result.failureValue == nil)
    #expect(coordinator.globusStatus == .signedIn)
}

@MainActor
@Test func aFailedGlobusSignInIsReturnedToTheCaller() async {
    let rig = ResubmitRig()
    defer { rig.cleanUp() }
    rig.globus.session = .signedOut
    rig.globus.loginResult = .failure(.commandFailed("browser closed"))
    let coordinator = rig.makeCoordinator()

    let result = await coordinator.signInToGlobus()

    #expect(result.failureValue == .commandFailed("browser closed"))
    #expect(coordinator.globusStatus == .signedOut)
}

@MainActor
@Test func aSubmitNoteInFrontOfTheJobIdStillStartsTheRace() async throws {
    let rig = ResubmitRig()
    defer { rig.cleanUp() }
    rig.world.set(
        \.submitOutput,
        """
        @@JOB sbatch: NOTE: Your memory request of 1024M was likely submitted as 1G. Please note that Slurm interprets memory requests denominated in G as multiples of 1024M, not 1000M.
        914562
        """
    )
    rig.world.set(\.destinationSide, "914562|PENDING|N/A")
    let coordinator = rig.makeCoordinator()
    await coordinator.reconcile(clusters: rig.views(), settings: resubmitOn)
    rig.globus.taskResult = .success(.succeeded)

    await coordinator.reconcile(clusters: rig.views(), settings: resubmitOn)

    let move = try #require(coordinator.moves.first)
    #expect(move.step == .racing)
    #expect(move.copyJobID == "914562")
}

@MainActor
@Test func aFailedUnparseableSubmitIsRecoveredByLookingUpTheTaggedCopy() async throws {
    let rig = ResubmitRig()
    defer { rig.cleanUp() }
    var move = ResubmitMove(
        sourceClusterID: rig.source.id,
        sourceClusterName: "rorqual",
        originalJobID: "100",
        jobName: "train",
        isArray: false,
        step: .failed,
        createdAt: rig.clock.now
    )
    move.destinationClusterID = rig.destination.id
    move.destinationClusterName = "nibi"
    move.lastError = "unparseable job id: @@JOB sbatch: NOTE: Your memory request of 1024M was likely submitted as 1G."
    try rig.store.save(PersistedResubmitState(moves: [move]), now: rig.clock.now)
    rig.world.set(\.submitOutput, "@@JOB 914562")
    rig.world.set(\.destinationSide, "914562|PENDING|N/A")
    let coordinator = rig.makeCoordinator()

    await coordinator.reconcile(clusters: rig.views(), settings: resubmitOn)

    let recovered = try #require(coordinator.moves.first)
    #expect(recovered.step == .racing)
    #expect(recovered.copyJobID == "914562")
    #expect(recovered.lastError == nil)
    let script = try #require(rig.world.read(\.submitScripts).first)
    #expect(!script.contains("sbatch"))
}

// MARK: Manual moves (automatic resubmission off)

private let autoOff = AppSettings()

@MainActor
@Test func aManualMoveUsesTheChosenClusterEvenWithAutomaticResubmissionOff() async throws {
    let rig = ResubmitRig()
    defer { rig.cleanUp() }
    let coordinator = rig.makeCoordinator()
    let views = rig.views()

    let started = await coordinator.startManualMove(
        masterJobID: "100",
        sourceClusterID: rig.source.id,
        destinationClusterID: rig.destination.id,
        clusters: views
    )
    await coordinator.reconcile(clusters: views, settings: autoOff)

    #expect(started.failureValue == nil)
    let move = try #require(coordinator.moves.first)
    #expect(move.forcedDestinationID == rig.destination.id)
    #expect(move.step == .transferring)
    #expect(move.destinationClusterName == "nibi")
    #expect(rig.globus.starts.count == 1)
}

@MainActor
@Test func aManualMoveIsRefusedUntilTheSettingsWaitHasElapsed() async {
    let rig = ResubmitRig()
    defer { rig.cleanUp() }
    let coordinator = rig.makeCoordinator()
    let views = rig.views(jobs: [rig.pendingArray(submittedHoursAgo: 9)])

    let started = await coordinator.startManualMove(
        masterJobID: "100", sourceClusterID: rig.source.id, destinationClusterID: rig.destination.id, clusters: views
    )

    #expect(started.failureValue?.message == "Move available after 24h pending (≈15h left)")
    #expect(coordinator.moves.isEmpty)
    #expect(coordinator.remainingWait(masterJobID: "100", in: views[0], settings: autoOff) == 15 * 3_600.0)
}

@MainActor
@Test func aManualMoveBecomesAllowedOnceTheWaitOverrideHasElapsed() async throws {
    let rig = ResubmitRig()
    defer { rig.cleanUp() }
    let coordinator = rig.makeCoordinator(waitOverride: 120)
    let tooSoon = rig.views(jobs: [rig.pendingArray(submittedHoursAgo: 60.0 / 3_600)])
    let ready = rig.views(jobs: [rig.pendingArray(submittedHoursAgo: 120.0 / 3_600)])

    let early = await coordinator.startManualMove(
        masterJobID: "100", sourceClusterID: rig.source.id, destinationClusterID: rig.destination.id, clusters: tooSoon
    )
    let started = await coordinator.startManualMove(
        masterJobID: "100", sourceClusterID: rig.source.id, destinationClusterID: rig.destination.id, clusters: ready
    )

    #expect(early.failureValue?.message == "Move available after 2m pending (≈1m left)")
    #expect(started.failureValue == nil)
    #expect(coordinator.moves.count == 1)
}

@MainActor
@Test func aManualMoveNeverAsksTheOtherClustersAndFailsClearlyWhenTheChosenOneIsFull() async throws {
    let rig = ResubmitRig()
    defer { rig.cleanUp() }
    rig.world.set(\.destinationDisk, "/project (group def-pi)   999GB/1000GB   10/1000k")
    let coordinator = rig.makeCoordinator()
    let extra = ClusterConfig(name: "extra", host: "extra.example.org", username: "tester")
    let views = rig.views() + [ClusterView(config: extra, status: .live, snapshot: nil)]

    _ = await coordinator.startManualMove(
        masterJobID: "100",
        sourceClusterID: rig.source.id,
        destinationClusterID: rig.destination.id,
        clusters: views
    )
    await coordinator.reconcile(clusters: views, settings: autoOff)

    let move = try #require(coordinator.moves.first)
    #expect(move.step == .failed)
    #expect(move.lastError == "nibi: not enough free space")
    #expect(rig.globus.starts.isEmpty)
    #expect(rig.notes.items.map(\.title) == ["Resubmission failed"])
}

@MainActor
@Test func aManualMoveIsRefusedWhenGlobusIsSignedOutOrTheDestinationIsUnavailable() async {
    let rig = ResubmitRig()
    defer { rig.cleanUp() }
    let coordinator = rig.makeCoordinator()

    rig.globus.session = .signedOut
    let signedOut = await coordinator.startManualMove(
        masterJobID: "100", sourceClusterID: rig.source.id, destinationClusterID: rig.destination.id, clusters: rig.views()
    )
    rig.globus.session = .signedIn
    let notLive = await coordinator.startManualMove(
        masterJobID: "100", sourceClusterID: rig.source.id, destinationClusterID: rig.destination.id,
        clusters: rig.views(destinationStatus: .stale)
    )

    #expect(signedOut.failureValue?.message == GlobusError.notSignedIn.message)
    #expect(notLive.failureValue?.message == "nibi: not logged in")
    #expect(coordinator.moves.isEmpty)
}

@MainActor
@Test func aSecondManualMoveOfTheSameJobIsRefusedButARetryAfterAFailureIsAllowed() async throws {
    let rig = ResubmitRig()
    defer { rig.cleanUp() }
    let coordinator = rig.makeCoordinator()
    let views = rig.views()
    func start() async -> Result<Void, ManualMoveError> {
        await coordinator.startManualMove(
            masterJobID: "100", sourceClusterID: rig.source.id, destinationClusterID: rig.destination.id, clusters: views
        )
    }

    let first = await start()
    let second = await start()

    #expect(first.failureValue == nil)
    #expect(second.failureValue?.message == "100 can no longer be moved (not pending, or already moved)")
    #expect(coordinator.moves.count == 1)

    rig.world.set(\.destinationDisk, "/project (group def-pi)   999GB/1000GB   10/1000k")
    await coordinator.reconcile(clusters: views, settings: autoOff)
    #expect(coordinator.moves.first?.step == .failed)

    let retry = await start()
    #expect(retry.failureValue == nil)
    #expect(coordinator.moves.count == 2)
}

@MainActor
@Test func automaticResubmissionDoesNotTouchAJobWhoseManualMoveFailed() async throws {
    let rig = ResubmitRig()
    defer { rig.cleanUp() }
    rig.world.set(\.destinationDisk, "/project (group def-pi)   999GB/1000GB   10/1000k")
    let coordinator = rig.makeCoordinator()
    let views = rig.views()
    _ = await coordinator.startManualMove(
        masterJobID: "100", sourceClusterID: rig.source.id, destinationClusterID: rig.destination.id, clusters: views
    )
    await coordinator.reconcile(clusters: views, settings: autoOff)

    await coordinator.reconcile(clusters: views, settings: resubmitOn)

    #expect(coordinator.moves.count == 1)
}

// MARK: Cancel job

@MainActor
@Test func cancellingAJobOnALiveClusterScancelsExactlyTheCardId() async {
    let rig = ResubmitRig()
    defer { rig.cleanUp() }
    let coordinator = rig.makeCoordinator()
    let views = rig.views()

    let result = await coordinator.cancelJob(clusterID: rig.source.id, jobID: "100_[0-99%10]", clusters: views)

    #expect(result.failureValue == nil)
    #expect(rig.world.read(\.scancels).contains(where: { $0.contains("rorqual:") && $0.contains("scancel '100_[0-99%10]'") }))
}

@MainActor
@Test func cancellingAJobIsRefusedWhenTheClusterIsNotLive() async {
    let rig = ResubmitRig()
    defer { rig.cleanUp() }
    let coordinator = rig.makeCoordinator()
    var views = rig.views()
    views = [
        ClusterView(config: rig.source, status: .stale, snapshot: views[0].snapshot),
        views[1]
    ]

    let result = await coordinator.cancelJob(clusterID: rig.source.id, jobID: "100_[0-99%10]", clusters: views)

    #expect(result.failureValue?.message == "rorqual is not logged in")
    #expect(rig.world.read(\.scancels).isEmpty)
}

@MainActor
@Test func cancellingAJobWithAnActiveMoveAlsoCancelsTheCopyAndFinalizesTheMove() async throws {
    let rig = ResubmitRig()
    defer { rig.cleanUp() }
    let coordinator = rig.makeCoordinator()
    await coordinator.reconcile(clusters: rig.views(), settings: resubmitOn)
    rig.globus.taskResult = .success(.succeeded)
    await coordinator.reconcile(clusters: rig.views(), settings: resubmitOn)
    #expect(coordinator.moves.first?.step == .racing)

    let result = await coordinator.cancelJob(clusterID: rig.source.id, jobID: "100_[0-99%10]", clusters: rig.views())

    #expect(result.failureValue == nil)
    let move = try #require(coordinator.moves.first)
    #expect(move.step == .cancelled)
    let cancels = rig.world.read(\.scancels)
    #expect(cancels.contains(where: { $0.contains("nibi:") && $0.contains("scancel '555'") }))
    #expect(cancels.contains(where: { $0.contains("rorqual:") && $0.contains("scancel '100_[0-99%10]'") }))
}

@MainActor
@Test func aManualMoveIsRefusedWhenTheJobHasADependency() async {
    let rig = ResubmitRig()
    defer { rig.cleanUp() }
    var job = rig.pendingArray()
    job.reasonOrNodes = "Dependency"
    let coordinator = rig.makeCoordinator()

    let started = await coordinator.startManualMove(
        masterJobID: "100",
        sourceClusterID: rig.source.id,
        destinationClusterID: rig.destination.id,
        clusters: rig.views(jobs: [job])
    )

    #expect(started.failureValue?.message == "has a dependency")
    #expect(coordinator.moves.isEmpty)
}

@MainActor
@Test func anAutomaticMoveFailsAfterInspectWhenTheSubmitLineHasADependency() async throws {
    let rig = ResubmitRig()
    defer { rig.cleanUp() }
    rig.world.set(\.inspectSubmitLine, "sbatch -J train --dependency=afterany:869973 --array=0-99%10 /lustre/project/123/repo/train.slurm --lr 1e-4")
    let coordinator = rig.makeCoordinator()

    await coordinator.reconcile(clusters: rig.views(), settings: resubmitOn)

    let move = try #require(coordinator.moves.first)
    #expect(move.step == .failed)
    #expect(move.lastError == "has a dependency")
    #expect(rig.globus.starts.isEmpty)
}

@MainActor
@Test func dismissingAFailedMoveRemovesOnlyThatLocalRecord() throws {
    let rig = ResubmitRig()
    defer { rig.cleanUp() }
    var failed = ResubmitMove(
        sourceClusterID: rig.source.id,
        sourceClusterName: "rorqual",
        originalJobID: "869973",
        jobName: "easyr1",
        isArray: false,
        step: .failed,
        createdAt: rig.clock.now
    )
    failed.lastError = "nibi: sbatch --test-only rejected: sbatch: error: ----------------------------------------"
    let racing = ResubmitMove(
        sourceClusterID: rig.source.id,
        sourceClusterName: "rorqual",
        originalJobID: "100",
        jobName: "train",
        isArray: true,
        step: .racing,
        createdAt: rig.clock.now
    )
    try rig.store.save(PersistedResubmitState(moves: [failed, racing]), now: rig.clock.now)
    let coordinator = rig.makeCoordinator()

    coordinator.dismissFailedMove(racing.id)
    #expect(coordinator.moves.map(\.originalJobID) == ["869973", "100"])

    coordinator.dismissFailedMove(failed.id)
    #expect(coordinator.moves.map(\.originalJobID) == ["100"])

    let reloaded = rig.makeCoordinator()
    #expect(reloaded.moves.map(\.originalJobID) == ["100"])
}

@MainActor
@Test func clearingFinishedMovesRemovesTerminalRecordsAndKeepsInFlightOnes() throws {
    let rig = ResubmitRig()
    defer { rig.cleanUp() }
    func move(_ jobID: String, step: ResubmitStep) -> ResubmitMove {
        ResubmitMove(
            sourceClusterID: rig.source.id,
            sourceClusterName: "rorqual",
            originalJobID: jobID,
            jobName: "train",
            isArray: false,
            step: step,
            createdAt: rig.clock.now
        )
    }
    let failed = move("869973", step: .failed)
    let cancelled = move("869974", step: .cancelled)
    let succeeded = move("869975", step: .succeeded)
    let racing = move("100", step: .racing)
    let transferring = move("200", step: .transferring)
    try rig.store.save(
        PersistedResubmitState(moves: [failed, cancelled, succeeded, racing, transferring]),
        now: rig.clock.now
    )
    let coordinator = rig.makeCoordinator()

    #expect(coordinator.hasFinishedMoves)
    coordinator.clearFinishedMoves()

    #expect(!coordinator.hasFinishedMoves)
    #expect(Set(coordinator.moves.map(\.originalJobID)) == ["100", "200"])
    #expect(coordinator.moves.allSatisfy { !$0.step.isTerminal })

    let reloaded = rig.makeCoordinator()
    #expect(Set(reloaded.moves.map(\.originalJobID)) == ["100", "200"])
}

@MainActor
@Test func clearingFinishedMovesKeepsAFailedRecordWithACopyWhileTheOriginalIsStillQueued() throws {
    let rig = ResubmitRig()
    defer { rig.cleanUp() }
    var locked = ResubmitMove(
        sourceClusterID: rig.source.id,
        sourceClusterName: "rorqual",
        originalJobID: "869973",
        jobName: "easyr1",
        isArray: false,
        step: .failed,
        createdAt: rig.clock.now
    )
    locked.copyJobID = "555"
    locked.destinationClusterID = rig.destination.id
    locked.destinationClusterName = "nibi"
    locked.lastError = "nibi: sbatch --test-only rejected: something after submit"
    let leftover = ResubmitMove(
        sourceClusterID: rig.source.id,
        sourceClusterName: "rorqual",
        originalJobID: "869974",
        jobName: "easyr1",
        isArray: false,
        step: .failed,
        createdAt: rig.clock.now
    )
    let racing = ResubmitMove(
        sourceClusterID: rig.source.id,
        sourceClusterName: "rorqual",
        originalJobID: "100",
        jobName: "train",
        isArray: true,
        step: .racing,
        createdAt: rig.clock.now
    )
    try rig.store.save(PersistedResubmitState(moves: [locked, leftover, racing]), now: rig.clock.now)
    let coordinator = rig.makeCoordinator()
    let original = ActiveJob(
        id: "869973",
        name: "easyr1",
        state: .pending,
        partition: "p",
        account: "def-pi",
        reasonOrNodes: "Priority",
        submitTime: rig.clock.now.addingTimeInterval(-30 * 3_600)
    )
    let withOriginal = rig.views(jobs: [original])

    #expect(coordinator.mustKeepTerminalMove(locked, clusters: withOriginal))
    #expect(!coordinator.canDismissFailedMove(locked.id, clusters: withOriginal))
    coordinator.dismissFailedMove(locked.id, clusters: withOriginal)
    #expect(coordinator.moves.map(\.originalJobID).contains("869973"))

    coordinator.clearFinishedMoves(clusters: withOriginal)
    #expect(Set(coordinator.moves.map(\.originalJobID)) == ["869973", "100"])

    let afterOriginalLeft = rig.views(jobs: [])
    #expect(!coordinator.mustKeepTerminalMove(try #require(coordinator.moves.first { $0.originalJobID == "869973" }), clusters: afterOriginalLeft))
    coordinator.clearFinishedMoves(clusters: afterOriginalLeft)
    #expect(coordinator.moves.map(\.originalJobID) == ["100"])

    let reloaded = rig.makeCoordinator()
    #expect(reloaded.moves.map(\.originalJobID) == ["100"])
}
