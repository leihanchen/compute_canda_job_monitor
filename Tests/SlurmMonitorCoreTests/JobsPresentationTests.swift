import Foundation
import Testing
@testable import SlurmMonitorCore

private let now = Date(timeIntervalSince1970: 1_800_000_000)

private func cluster(
    _ name: String, status: ClusterStatus = .live, jobs: [ActiveJob] = [], enabled: Bool = true
) -> ClusterView {
    let config = ClusterConfig(name: name, host: "\(name).invalid", username: "fixture", enabled: enabled)
    return ClusterView(
        config: config, status: status,
        snapshot: ClusterSnapshot(clusterID: config.id, fetchedAt: now.addingTimeInterval(-120), active: jobs)
    )
}

private func job(_ id: String, _ state: JobState) -> ActiveJob {
    ActiveJob(id: id, name: "train", state: state, partition: "gpu", account: "test", reasonOrNodes: "")
}

@Test func jobsPresentationGroupsAndSortsActiveJobs() {
    let tamia = cluster("tamia", jobs: [
        job("1", .pending), job("20", .running), job("30", .other), job("2", .completing), job("10", .pending),
    ])
    let narval = cluster("narval", jobs: [job("3", .running)])
    let groups = SlurmDisplayFormatter.activeJobGroups([
        tamia, cluster("empty"), cluster("disabled", jobs: [job("4", .running)], enabled: false), narval,
    ])

    #expect(groups.map(\.cluster.config.name) == ["tamia", "narval"])
    #expect(groups.first?.jobs.map(\.id) == ["2", "20", "1", "10", "30"])
}

@Test func jobsPresentationHeaderShowsCacheAgeOnlyForStaleSnapshots() {
    let stale = cluster("tamia", status: .stale, jobs: [job("1", .running), job("2", .pending)])
    let live = cluster("narval", jobs: [job("3", .running)])
    let groups = SlurmDisplayFormatter.activeJobGroups([stale, live])

    #expect(groups.map { $0.headerSummary(now: now) } == [
        "2 · cached \(Dashboard.ageText(120))", "1 job",
    ])
}

@Test func jobsPresentationEmptyStateOnlyCountsEnabledClustersThatNeedAttention() {
    let clusters = [
        cluster("live"), cluster("login", status: .loggingIn), cluster("stale", status: .stale),
        cluster("offline", status: .needsLogin), cluster("disabled", status: .needsLogin, enabled: false),
    ]

    #expect(SlurmDisplayFormatter.activeJobGroups(clusters).isEmpty)
    #expect(SlurmDisplayFormatter.emptyJobsHint(clusters) == "2 cluster(s) are not live yet — check Clusters to log in.")
    #expect(SlurmDisplayFormatter.emptyJobsHint([clusters[0]]) == "Active and queued Slurm jobs will appear here after refresh.")
}

@Test func jobsPresentationExpansionKeySurvivesStateAndSnapshotChanges() {
    let first = cluster("tamia", jobs: [job("123_[1]", .pending)])
    var refreshed = first
    refreshed.snapshot?.fetchedAt = now
    refreshed.snapshot?.active = [job("123_[1]", .running)]
    let other = cluster("narval", jobs: [job("123_[1]", .running)])
    let groups = SlurmDisplayFormatter.activeJobGroups([first, refreshed, other])
    let keys = groups.flatMap { group in
        group.jobs.map { SlurmDisplayFormatter.jobKey(clusterID: group.cluster.config.id, jobID: $0.id) }
    }

    #expect(keys[0] == keys[1])
    #expect(keys[0] != keys[2])
}

@Test func jobsPresentationKeepsLiveJobsVisibleWhenGlobusDestinationIsDisabled() throws {
    let tamia = cluster("tamia", jobs: [job("7", .pending)])
    let narval = cluster("narval", jobs: [job("8", .running)])
    let clusters = [tamia, narval]
    let groups = SlurmDisplayFormatter.activeJobGroups(clusters)
    let destination = try #require(ResubmitEligibility.moveDestinations(
        from: tamia.config, clusters: clusters, collections: GlobusCollections(["tamia": "fixture"])
    ).first)

    #expect(groups.map(\.cluster.config.name) == ["tamia", "narval"])
    #expect(groups.last?.cluster.status == .live)
    #expect(groups.last?.jobs.map(\.id) == ["8"])
    #expect(destination.unavailableReason == "no Globus collection configured")
    #expect(destination.displayLabel == "narval — no Globus collection configured")
}
