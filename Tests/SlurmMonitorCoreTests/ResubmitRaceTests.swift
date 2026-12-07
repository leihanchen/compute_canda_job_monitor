import Foundation
import Testing
@testable import SlurmMonitorCore

/// A coordinator that has finished the transfer and submitted the copy (step `.racing`).
@MainActor
private func racingRig() async -> (rig: ResubmitRig, coordinator: ResubmitCoordinator) {
    let rig = ResubmitRig()
    let coordinator = rig.makeCoordinator()
    await coordinator.reconcile(clusters: rig.views(), settings: resubmitOn)
    rig.globus.taskResult = .success(.succeeded)
    await coordinator.reconcile(clusters: rig.views(), settings: resubmitOn)
    return (rig, coordinator)
}

@MainActor
@Test func whenTheCopyStartsFirstTheOriginalIsCancelled() async throws {
    let (rig, coordinator) = await racingRig()
    defer { rig.cleanUp() }
    rig.world.set(\.destinationSide, "555_0|RUNNING|2026-12-06T08:00:00")

    await coordinator.reconcile(clusters: rig.views(), settings: resubmitOn)

    let move = try #require(coordinator.moves.first)
    #expect(move.step == .succeeded)
    #expect(move.loser == .original)
    let cancels = rig.world.read(\.scancels)
    #expect(cancels.count == 1)
    #expect(cancels.first?.hasPrefix("rorqual:") == true)
    #expect(cancels.first?.contains("scancel '100'") == true)
}

@MainActor
@Test func whenTheOriginalStartsFirstTheCopyIsCancelled() async throws {
    let (rig, coordinator) = await racingRig()
    defer { rig.cleanUp() }
    rig.world.set(\.sourceSide, "100_0|RUNNING|2026-12-06T08:00:00")

    await coordinator.reconcile(clusters: rig.views(), settings: resubmitOn)

    #expect(coordinator.moves.first?.step == .succeeded)
    #expect(coordinator.moves.first?.loser == .copy)
    let cancels = rig.world.read(\.scancels)
    #expect(cancels.count == 1)
    #expect(cancels.first?.hasPrefix("nibi:") == true)
    #expect(cancels.first?.contains("scancel '555'") == true)
}

@MainActor
@Test func whileBothAreQueuedNothingIsCancelled() async throws {
    let (rig, coordinator) = await racingRig()
    defer { rig.cleanUp() }

    await coordinator.reconcile(clusters: rig.views(), settings: resubmitOn)

    #expect(coordinator.moves.first?.step == .racing)
    #expect(rig.world.read(\.scancels).isEmpty)
}

@MainActor
@Test func anOriginalThatVanishedEndsTheRaceWithoutACancel() async throws {
    let (rig, coordinator) = await racingRig()
    defer { rig.cleanUp() }
    rig.world.set(\.sourceSide, "")

    await coordinator.reconcile(clusters: rig.views(), settings: resubmitOn)

    #expect(coordinator.moves.first?.step == .succeeded)
    #expect(rig.world.read(\.scancels).isEmpty)
    // The copy is still queued on nibi; the user is told instead of it being left there silently.
    #expect(rig.notes.items.map(\.title) == ["Resubmission: one side disappeared before starting"])
    #expect(rig.notes.items.first?.body.contains("copy 555 on nibi is still queued") == true)
    #expect(coordinator.moves.first?.warning?.contains("original 100 on rorqual disappeared") == true)
}

@MainActor
@Test func aCopyThatVanishedWhileTheOriginalWaitsIsReported() async throws {
    let (rig, coordinator) = await racingRig()
    defer { rig.cleanUp() }
    rig.world.set(\.destinationSide, "")

    await coordinator.reconcile(clusters: rig.views(), settings: resubmitOn)

    #expect(coordinator.moves.first?.step == .succeeded)
    #expect(rig.world.read(\.scancels).isEmpty)
    #expect(rig.notes.items.first?.body.contains("original 100 on rorqual is still queued") == true)
}

@MainActor
@Test func aSideThatEndsAfterTheOtherStartedNeedsNoNotice() async throws {
    let (rig, coordinator) = await racingRig()
    defer { rig.cleanUp() }
    rig.world.set(\.sourceSide, "")
    rig.world.set(\.destinationSide, "555_0|RUNNING|2026-12-06T08:00:00")

    await coordinator.reconcile(clusters: rig.views(), settings: resubmitOn)

    #expect(coordinator.moves.first?.step == .succeeded)
    #expect(rig.notes.items.isEmpty)
}

@MainActor
@Test func aFailedCancelIsRetriedAndReportedOnlyOnce() async throws {
    let (rig, coordinator) = await racingRig()
    defer { rig.cleanUp() }
    rig.world.set(\.destinationSide, "555_0|RUNNING|2026-12-06T08:00:00")
    rig.world.set(\.scancelOutput, "@@ERR Permission denied")

    for _ in 0..<3 {
        await coordinator.reconcile(clusters: rig.views(), settings: resubmitOn)
    }

    #expect(coordinator.moves.first?.step == .cancellingLoser)
    #expect(coordinator.hasActiveWork)
    #expect(rig.world.read(\.scancels).count == 3)
    #expect(rig.notes.items.map(\.title) == ["Resubmission failed"])

    rig.world.set(\.scancelOutput, "@@OK")
    await coordinator.reconcile(clusters: rig.views(), settings: resubmitOn)

    #expect(coordinator.moves.first?.step == .succeeded)
    #expect(!coordinator.hasActiveWork)
}

@MainActor
@Test func aRestartDuringTheCancelRetriesTheSameLoser() async throws {
    let (rig, coordinator) = await racingRig()
    defer { rig.cleanUp() }
    rig.world.set(\.destinationSide, "555_0|RUNNING|2026-12-06T08:00:00")
    rig.world.set(\.scancelOutput, "@@ERR Permission denied")
    await coordinator.reconcile(clusters: rig.views(), settings: resubmitOn)

    rig.world.set(\.sourceSide, "100_[0-99%10]|PENDING|N/A")
    rig.world.set(\.destinationSide, "555_[0-99%10]|PENDING|N/A")
    rig.world.set(\.scancelOutput, "@@OK")
    let restarted = rig.makeCoordinator()
    await restarted.reconcile(clusters: rig.views(), settings: resubmitOn)

    #expect(restarted.moves.first?.step == .succeeded)
    #expect(restarted.moves.first?.loser == .original)
    #expect(rig.world.read(\.scancels).last?.hasPrefix("rorqual:") == true)
}

@MainActor
@Test func manualCancelDuringTheTransferCancelsTheGlobusTask() async throws {
    let rig = ResubmitRig()
    defer { rig.cleanUp() }
    let coordinator = rig.makeCoordinator()
    await coordinator.reconcile(clusters: rig.views(), settings: resubmitOn)
    let id = try #require(coordinator.moves.first?.id)

    let cancelled = await coordinator.cancelMove(id, clusters: rig.views())

    #expect(cancelled)
    #expect(coordinator.moves.first?.step == .cancelled)
    #expect(rig.globus.cancelled == ["task-1"])
}

@MainActor
@Test func manualCancelStaysOpenWhenGlobusRefusesToCancel() async throws {
    let rig = ResubmitRig()
    defer { rig.cleanUp() }
    let coordinator = rig.makeCoordinator()
    await coordinator.reconcile(clusters: rig.views(), settings: resubmitOn)
    rig.globus.cancelResult = .failure(.commandFailed("timed out"))
    let id = try #require(coordinator.moves.first?.id)

    let cancelled = await coordinator.cancelMove(id, clusters: rig.views())

    #expect(!cancelled)
    #expect(coordinator.moves.first?.step == .transferring)
}

@MainActor
@Test func manualCancelWhileBothAreQueuedCancelsTheCopyOnly() async throws {
    let (rig, coordinator) = await racingRig()
    defer { rig.cleanUp() }
    let id = try #require(coordinator.moves.first?.id)

    let cancelled = await coordinator.cancelMove(id, clusters: rig.views())

    #expect(cancelled)
    #expect(coordinator.moves.first?.step == .cancelled)
    let cancels = rig.world.read(\.scancels)
    #expect(cancels.count == 1)
    #expect(cancels.first?.hasPrefix("nibi:") == true)
}

@MainActor
@Test func manualCancelIsRefusedOnceTheCopyHasStarted() async throws {
    let (rig, coordinator) = await racingRig()
    defer { rig.cleanUp() }
    rig.world.set(\.destinationSide, "555_0|RUNNING|2026-12-06T08:00:00")
    let id = try #require(coordinator.moves.first?.id)

    let cancelled = await coordinator.cancelMove(id, clusters: rig.views())

    #expect(!cancelled)
    #expect(coordinator.moves.first?.step == .racing)
    #expect(rig.world.read(\.scancels).isEmpty)
}

@MainActor
@Test func hasActiveWorkIsTrueOnlyWhileTransferringOrCancellingTheLoser() async throws {
    let rig = ResubmitRig()
    defer { rig.cleanUp() }
    let coordinator = rig.makeCoordinator()
    #expect(!coordinator.hasActiveWork)

    await coordinator.reconcile(clusters: rig.views(), settings: resubmitOn)
    #expect(coordinator.hasActiveWork)

    rig.globus.taskResult = .success(.succeeded)
    await coordinator.reconcile(clusters: rig.views(), settings: resubmitOn)
    #expect(coordinator.moves.first?.step == .racing)
    #expect(!coordinator.hasActiveWork)
}

@MainActor
@Test func jobsMapBackToTheirMoveAndSide() async throws {
    let (rig, coordinator) = await racingRig()
    defer { rig.cleanUp() }

    let original = coordinator.move(forClusterID: rig.source.id, jobID: "100_[0-99%10]")
    let copy = coordinator.move(forClusterID: rig.destination.id, jobID: "555_3")

    #expect(original?.side == .original)
    #expect(copy?.side == .copy)
    #expect(coordinator.move(forClusterID: rig.source.id, jobID: "999") == nil)
}
