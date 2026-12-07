import Foundation
import Testing
@testable import SlurmMonitorCore

private func tempStoreURL() -> URL {
    FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString)
        .appendingPathComponent("resubmit-moves.json")
}

private func move(
    step: ResubmitStep = .inspecting,
    updatedAt: Date = Date(timeIntervalSince1970: 1_800_000_000)
) -> ResubmitMove {
    ResubmitMove(
        sourceClusterID: UUID(),
        sourceClusterName: "rorqual",
        originalJobID: "100",
        jobName: "train",
        isArray: false,
        step: step,
        createdAt: updatedAt,
        updatedAt: updatedAt
    )
}

@Test func resubmitStoreLoadsEmptyStateWhenTheFileIsMissing() throws {
    let store = ResubmitStore(fileURL: tempStoreURL())

    #expect(try store.load().moves.isEmpty)
}

@Test func resubmitStoreRoundTripsEveryField() throws {
    let url = tempStoreURL()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    var original = move(step: .racing)
    original.destinationClusterID = UUID()
    original.destinationClusterName = "nibi"
    original.arrayRange = "0-99%10"
    original.globusTaskID = "task-1"
    original.copyJobID = "555"
    original.progressAt = Date(timeIntervalSince1970: 1_800_000_100)

    let store = ResubmitStore(fileURL: url)
    try store.save(PersistedResubmitState(moves: [original]), now: Date(timeIntervalSince1970: 1_800_000_200))

    #expect(try store.load().moves == [original])
}

@Test func resubmitStoreKeepsActiveMovesAndCapsTerminalHistory() throws {
    let url = tempStoreURL()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let active = move(step: .transferring, updatedAt: now.addingTimeInterval(-40 * 86_400))
    let old = move(step: .succeeded, updatedAt: now.addingTimeInterval(-15 * 86_400))
    let recent = (0..<(ResubmitStore.maxTerminalMoves + 5)).map { index in
        move(step: .succeeded, updatedAt: now.addingTimeInterval(-Double(index) * 60))
    }

    let store = ResubmitStore(fileURL: url)
    try store.save(PersistedResubmitState(moves: [active, old] + recent), now: now)
    let loaded = try store.load().moves

    #expect(loaded.contains { $0.id == active.id })
    #expect(!loaded.contains { $0.id == old.id })
    #expect(loaded.filter { $0.step.isTerminal }.count == ResubmitStore.maxTerminalMoves)
}

@Test func resubmitMoveInvolvesBothTheOriginalAndTheCopy() {
    var item = move()
    let destination = UUID()
    item.destinationClusterID = destination
    item.copyJobID = "555"

    #expect(item.involves(clusterID: item.sourceClusterID, masterJobID: "100"))
    #expect(item.involves(clusterID: destination, masterJobID: "555"))
    #expect(!item.involves(clusterID: destination, masterJobID: "100"))
    #expect(!item.involves(clusterID: item.sourceClusterID, masterJobID: "555"))
}

@Test func resubmitCommentTagIsStablePerMove() {
    let item = move()

    #expect(item.commentTag == "smon-move:\(item.id.uuidString.lowercased())")
}

@Test func onlyFinishedStepsAreTerminal() {
    let terminal = ResubmitStep.allCases.filter(\.isTerminal)

    #expect(terminal == [.succeeded, .failed, .cancelled])
}

@Test func onlyUnstartedStepsCanBeCancelledByTheUser() {
    #expect(ResubmitStep.allCases.filter(\.isCancellable) == [.inspecting, .picking, .transferring, .racing])
}

@Test func badgeTextDescribesEachSideOfTheMove() {
    #expect(move(step: .picking).badgeText(side: .original) == "Moving to another cluster · choosing cluster")

    var item = move(step: .transferring)
    item.destinationClusterName = "nibi"

    #expect(item.badgeText(side: .original) == "Moving to nibi · transferring")
    #expect(item.badgeText(side: .copy) == "Copy of 100 from rorqual · transferring")

    item.step = .failed
    item.lastError = "Endpoint not found"
    #expect(item.badgeText(side: .original) == "Move failed: Endpoint not found")

    item.step = .cancelled
    #expect(item.badgeText(side: .original) == "Move cancelled")
    item.step = .succeeded
    #expect(item.badgeText(side: .copy) == "Move finished")
}
