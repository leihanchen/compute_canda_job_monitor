import Foundation
import Testing
@testable import SlurmMonitorCore

private let now = Date(timeIntervalSince1970: 1_800_000_000)
private let day = 86_400.0

private func job(
    _ id: String,
    state: JobState = .pending,
    submittedHoursAgo: Double = 30,
    name: String = "train",
    reason: String = "Priority"
) -> ActiveJob {
    ActiveJob(
        id: id,
        name: name,
        state: state,
        partition: "p",
        account: "def-pi",
        reasonOrNodes: reason,
        submitTime: now.addingTimeInterval(-submittedHoursAgo * 3_600)
    )
}

private func view(
    _ name: String = "rorqual",
    status: ClusterStatus = .live,
    enabled: Bool = true,
    jobs: [ActiveJob]
) -> ClusterView {
    let config = ClusterConfig(name: name, host: "\(name).example.org", username: "tester", enabled: enabled)
    return ClusterView(
        config: config,
        status: status,
        snapshot: ClusterSnapshot(clusterID: config.id, fetchedAt: now, active: jobs)
    )
}

private func eligible(_ views: [ClusterView], moves: [ResubmitMove] = [], hours: Double = 24) -> [EligibleJob] {
    ResubmitEligibility.eligibleJobs(clusters: views, moves: moves, waitInterval: hours * 3_600, now: now)
}

@Test func masterIDHandlesPlainArrayAndHeterogeneousIDs() {
    #expect(ResubmitEligibility.masterID(of: "123") == "123")
    #expect(ResubmitEligibility.masterID(of: "123_5") == "123")
    #expect(ResubmitEligibility.masterID(of: "123_[0-9%2]") == "123")
    #expect(ResubmitEligibility.masterID(of: "123+1") == nil)
    #expect(ResubmitEligibility.masterID(of: "abc") == nil)
}

@Test func aPendingJobBecomesEligibleOnlyAfterTheWaitInterval() {
    let waited = view(jobs: [job("1", submittedHoursAgo: 25)])
    let fresh = view(jobs: [job("2", submittedHoursAgo: 23)])

    #expect(eligible([waited]).map(\.masterJobID) == ["1"])
    #expect(eligible([fresh]).isEmpty)
    #expect(eligible([fresh], hours: 12).map(\.masterJobID) == ["2"])
}

@Test func runningJobsAndStaleOrDisabledClustersAreIgnored() {
    #expect(eligible([view(jobs: [job("1", state: .running)])]).isEmpty)
    #expect(eligible([view(status: .stale, jobs: [job("1")])]).isEmpty)
    #expect(eligible([view(enabled: false, jobs: [job("1")])]).isEmpty)
}

@Test func anArrayMovesAsOneUnitOnlyWhenEveryTaskIsStillPending() {
    let allPending = view(jobs: [job("10_[0-99%10]")])
    let partlyRunning = view(jobs: [job("20_0", state: .running), job("20_[1-99%10]")])

    let found = eligible([allPending, partlyRunning])

    #expect(found.map(\.masterJobID) == ["10"])
    #expect(found.first?.isArray == true)
}

@Test func theOneMoveRuleSkipsBothSidesOfAnExistingMove() {
    let source = view("rorqual", jobs: [job("100")])
    let destination = view("nibi", jobs: [job("555")])
    var move = ResubmitMove(
        sourceClusterID: source.config.id,
        sourceClusterName: "rorqual",
        originalJobID: "100",
        jobName: "train",
        isArray: false,
        step: .succeeded,
        createdAt: now
    )
    move.destinationClusterID = destination.config.id
    move.copyJobID = "555"

    #expect(eligible([source, destination], moves: [move]).isEmpty)
    #expect(eligible([source, destination]).map(\.masterJobID).sorted() == ["100", "555"])
}

@Test func aCopyTaggedByAnEarlierMoveIsNeverMovedAgainEvenWithoutItsRecord() {
    var copy = job("555_[0-99%10]")
    copy.comment = "smon-move:3f0c2b1e-0000-4000-8000-000000000000"

    #expect(eligible([view(jobs: [copy, job("556")])]).map(\.masterJobID) == ["556"])
}

@Test func tasksOfReturnsEveryRowOfTheMasterJob() {
    let cluster = view(jobs: [job("7_1"), job("7_2"), job("8")])

    #expect(ResubmitEligibility.tasks(of: "7", in: cluster).map(\.id) == ["7_1", "7_2"])
}

// MARK: Race decision

@Test func firstStartedWinsAndTheOtherSideIsCancelled() {
    let early = SlurmTime.date("2026-12-06T08:00:00")
    let late = SlurmTime.date("2026-12-06T09:00:00")

    #expect(RaceDecision.decide(original: .pending, copy: .pending) == .wait)
    #expect(RaceDecision.decide(original: .started(early), copy: .pending) == .cancel(loser: .copy))
    #expect(RaceDecision.decide(original: .pending, copy: .started(early)) == .cancel(loser: .original))
    #expect(RaceDecision.decide(original: .started(late), copy: .started(early)) == .cancel(loser: .original))
    #expect(RaceDecision.decide(original: .started(early), copy: .started(late)) == .cancel(loser: .copy))
}

@Test func aTieOrUnknownStartTimeKeepsTheOriginal() {
    let start = SlurmTime.date("2026-12-06T08:00:00")

    #expect(RaceDecision.decide(original: .started(start), copy: .started(start)) == .cancel(loser: .copy))
    #expect(RaceDecision.decide(original: .started(nil), copy: .started(start)) == .cancel(loser: .copy))
}

@Test func aSideThatVanishedNeedsNoCancel() {
    #expect(RaceDecision.decide(original: .gone, copy: .started(nil)) == .finish)
    #expect(RaceDecision.decide(original: .started(nil), copy: .gone) == .finish)
    #expect(RaceDecision.decide(original: .gone, copy: .pending) == .finish)
    #expect(RaceDecision.decide(original: .pending, copy: .gone) == .finish)
}

// MARK: Real samples (Task 1 fixtures)

@Test func fixtureSqueueRowsStartWithJobIDsTheEligibilityRulesUnderstand() throws {
    let rows = try ResubmitFixture.text("squeue-sample.txt").split(whereSeparator: \.isNewline)

    #expect(!rows.isEmpty)
    for row in rows {
        let id = String(row.split(separator: "|", omittingEmptySubsequences: false).first ?? "")
        #expect(ResubmitEligibility.masterID(of: id) != nil, "unrecognised job id in row: \(row)")
    }
}

@Test func fixtureSqueueRowsParsedByTheAppAreEligibleOncePastTheWaitInterval() throws {
    let rows = try ResubmitFixture.text("squeue-sample.txt")
    let config = ClusterConfig(name: "tamia", host: "tamia.example.org", username: "tester")
    let snapshot = try SlurmQuery.parse(
        "@@ACTIVE\n\(rows)@@START\n@@ENDED\n@@DONE\n",
        clusterID: config.id,
        fetchedAt: now
    )
    let submitted = try #require(snapshot.active.first?.submitTime)
    let view = ClusterView(config: config, status: .live, snapshot: snapshot)
    let later = submitted.addingTimeInterval(25 * 3_600)

    let found = ResubmitEligibility.eligibleJobs(clusters: [view], moves: [], waitInterval: 24 * 3_600, now: later)

    #expect(found.map(\.masterJobID).sorted() == ["869973", "869974", "869975", "869976", "869977"])
    #expect(found.allSatisfy { $0.isArray && $0.tasks.count == 1 })
    #expect(ResubmitEligibility.eligibleJobs(clusters: [view], moves: [], waitInterval: 48 * 3_600, now: later).isEmpty)
}

@Test func fixtureScontrolOutputForAPendingJobCarriesTheSubmitLine() throws {
    let text = try ResubmitFixture.text("scontrol-show-pending-job.txt")

    #expect(text.contains("JobState=PENDING"))
    #expect(text.contains("SubmitLine="))
}

// MARK: Manual moves

private func manualMove(_ step: ResubmitStep, on source: ClusterView, jobID: String = "1", copyJobID: String? = nil) -> ResubmitMove {
    var move = ResubmitMove(
        sourceClusterID: source.config.id,
        sourceClusterName: source.config.name,
        originalJobID: jobID,
        jobName: "train",
        isArray: false,
        step: step,
        createdAt: now
    )
    move.copyJobID = copyJobID
    return move
}

@Test func manualDestinationsListOtherClustersAndSayWhyOneIsUnavailable() {
    let source = view("nibi", jobs: [job("1")])
    let tamia = view("tamia", jobs: [])
    let rorqual = view("rorqual", status: .stale, jobs: [])
    let narval = view("narval", jobs: [])
    let off = view("fir", enabled: false, jobs: [])

    let list = ResubmitEligibility.moveDestinations(
        from: source.config,
        clusters: [source, tamia, rorqual, narval, off],
        collections: GlobusCollections(["nibi": "c1", "tamia": "c2", "rorqual": "c3"])
    )

    #expect(list.map(\.cluster.name) == ["tamia", "rorqual", "narval"])
    #expect(list.map(\.unavailableReason) == [nil, "not logged in", "no Globus collection configured"])
}

@Test func aFreshPendingJobIsStillOfferedForAManualMove() {
    let source = view(jobs: [job("1", submittedHoursAgo: 0.1)])

    #expect(ResubmitEligibility.canMoveManually(masterJobID: "1", in: source, moves: []))
}

@Test func remainingWaitUsesTheEarliestSubmitTimeAndIsZeroAtTheThreshold() {
    let day = 24 * 3_600.0
    let waited = view(jobs: [job("1", submittedHoursAgo: 24)])
    let almost = view(jobs: [job("2", submittedHoursAgo: 23)])
    let mixed = view(jobs: [job("3_0", submittedHoursAgo: 30), job("3_1", submittedHoursAgo: 20)])
    var unknown = job("4")
    unknown.submitTime = nil
    let noTime = view(jobs: [unknown])

    #expect(ResubmitEligibility.remainingWait(masterJobID: "1", in: waited, waitInterval: day, now: now) == 0)
    #expect(ResubmitEligibility.remainingWait(masterJobID: "2", in: almost, waitInterval: day, now: now) == 3_600)
    #expect(ResubmitEligibility.remainingWait(masterJobID: "3", in: mixed, waitInterval: day, now: now) == 0)
    #expect(ResubmitEligibility.remainingWait(masterJobID: "4", in: noTime, waitInterval: day, now: now) == nil)
}

@Test func remainingWaitHonoursAShortOverrideInterval() {
    let ready = view(jobs: [job("1", submittedHoursAgo: 120.0 / 3_600)])
    let early = view(jobs: [job("2", submittedHoursAgo: 60.0 / 3_600)])

    #expect(ResubmitEligibility.remainingWait(masterJobID: "1", in: ready, waitInterval: 120, now: now) == 0)
    #expect(ResubmitEligibility.remainingWait(masterJobID: "2", in: early, waitInterval: 120, now: now) == 60)
}

@Test func manualMoveWaitHintNamesTheIntervalAndTheTimeLeft() {
    #expect(
        ResubmitEligibility.manualMoveWaitHint(waitInterval: 12 * 3_600, remaining: 3 * 3_600)
            == "Move available after 12h pending (≈3h left)"
    )
    #expect(
        ResubmitEligibility.manualMoveWaitHint(waitInterval: 120, remaining: 90)
            == "Move available after 2m pending (≈1m 30s left)"
    )
    #expect(ResubmitEligibility.compactDuration(3 * 3_600 + 20 * 60) == "3h 20m")
    #expect(ResubmitEligibility.compactDuration(45) == "45s")
}

@Test func manualMoveIsRefusedForRunningMixedOrTaggedJobsAndUnusableClusters() {
    let running = view(jobs: [job("1", state: .running)])
    let mixed = view(jobs: [job("2_0", state: .running), job("2_[1-3]")])
    var copy = job("3")
    copy.comment = "smon-move:abc"
    let tagged = view(jobs: [copy])
    let stale = view(status: .stale, jobs: [job("4")])

    #expect(!ResubmitEligibility.canMoveManually(masterJobID: "1", in: running, moves: []))
    #expect(!ResubmitEligibility.canMoveManually(masterJobID: "2", in: mixed, moves: []))
    #expect(!ResubmitEligibility.canMoveManually(masterJobID: "3", in: tagged, moves: []))
    #expect(!ResubmitEligibility.canMoveManually(masterJobID: "4", in: stale, moves: []))
    #expect(!ResubmitEligibility.canMoveManually(masterJobID: "9", in: running, moves: []))
}

@Test func manualMoveIsRefusedWhileAMoveIsActiveOrFinishedButAllowedAfterAFailureOrCancel() {
    let source = view(jobs: [job("1")])
    func allowed(_ move: ResubmitMove) -> Bool {
        ResubmitEligibility.canMoveManually(masterJobID: "1", in: source, moves: [move])
    }

    for step in [ResubmitStep.inspecting, .picking, .transferring, .submitting, .racing, .cancellingLoser, .succeeded] {
        #expect(!allowed(manualMove(step, on: source)), "\(step)")
    }
    #expect(allowed(manualMove(.failed, on: source)))
    #expect(allowed(manualMove(.cancelled, on: source)))
    #expect(!allowed(manualMove(.failed, on: source, copyJobID: "55")))
}

// MARK: Cancel job

@Test func scancelUsesTheCardIdIncludingArraySubsetsAndNeverTheMasterAlone() {
    #expect(ResubmitEligibility.scancelJobID(for: job("29688547")) == "29688547")
    #expect(ResubmitEligibility.scancelJobID(for: job("27897095_[1]")) == "27897095_[1]")
    #expect(ResubmitEligibility.scancelJobID(for: job("27766987_[3-5]")) == "27766987_[3-5]")
    #expect(ResubmitEligibility.scancelJobID(for: job("100_[0-99%10]")) == "100_[0-99%10]")
    #expect(ResubmitEligibility.masterID(of: "27766987_[3-5]") == "27766987")
}

@Test func cancelJobIsEnabledOnlyOnALiveClusterForAnUnfinishedJob() {
    #expect(ResubmitEligibility.canCancelJob(state: .pending, clusterStatus: .live))
    #expect(ResubmitEligibility.canCancelJob(state: .running, clusterStatus: .live))
    #expect(ResubmitEligibility.canCancelJob(state: .completing, clusterStatus: .live))
    #expect(!ResubmitEligibility.canCancelJob(state: .pending, clusterStatus: .stale))
    #expect(!ResubmitEligibility.canCancelJob(state: .running, clusterStatus: .loggingIn))
    #expect(!ResubmitEligibility.canCancelJob(state: .completed, clusterStatus: .live))
    #expect(!ResubmitEligibility.canCancelJob(state: .cancelled, clusterStatus: .live))
}

@Test func hasDependencyReadsTheSqueueReasonTheSubmitLineAndScontrol() {
    #expect(ResubmitEligibility.hasDependency(reason: "Dependency"))
    #expect(ResubmitEligibility.hasDependency(reason: "DependencyNeverSatisfied"))
    #expect(ResubmitEligibility.hasDependency(reason: "(Dependency)"))
    #expect(!ResubmitEligibility.hasDependency(reason: "Priority"))

    #expect(ResubmitEligibility.hasDependency(submitLine: "sbatch --dependency=afterany:869973 /w/train.slurm"))
    #expect(ResubmitEligibility.hasDependency(submitLine: "sbatch -d afterok:869973 /w/train.slurm"))
    #expect(!ResubmitEligibility.hasDependency(submitLine: "sbatch --partition=gpubase_bynode_b2 /w/train.slurm"))

    #expect(ResubmitEligibility.hasDependency(scontrolDependency: "afterany:869973"))
    #expect(!ResubmitEligibility.hasDependency(scontrolDependency: "(null)"))
    #expect(!ResubmitEligibility.hasDependency(scontrolDependency: "N/A"))
    #expect(!ResubmitEligibility.hasDependency(scontrolDependency: ""))
}

@Test func aJobWaitingOnADependencyIsIneligibleForAutomaticMoveButStillOfferedManually() {
    let waiting = view(jobs: [job("869974", reason: "Dependency")])
    let ready = view(jobs: [job("869973", reason: "Priority")])

    #expect(eligible([waiting]).isEmpty)
    #expect(eligible([ready]).map(\.masterJobID) == ["869973"])
    #expect(ResubmitEligibility.canMoveManually(masterJobID: "869974", in: waiting, moves: []))
}
