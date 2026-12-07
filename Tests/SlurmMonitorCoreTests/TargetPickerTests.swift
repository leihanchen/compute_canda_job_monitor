import Foundation
import Testing
@testable import SlurmMonitorCore

private let repoPath = "/project/def-pi/repo"

private struct Candidate {
    var name: String
    var status: ClusterStatus = .live
    var enabled = true
    var clusterNow = "2026-12-05T10:00:00"
    var path = "EXISTS"
    var disk = "/project (group def-pi)   100GB/1TB   10/1000k"
    var testOnly = "sbatch: Job 1 to start at 2026-12-05T12:00:00 using 1 processors on nodes n1 in partition p"
    var roots = "home|/home/t/tester|\nproject/def-pi|/project/def-pi|"
    var accounts = ""
}

private func probeOutput(_ candidate: Candidate) -> String {
    """
    @@NOW
    \(candidate.clusterNow)
    @@PATH
    \(candidate.path)
    @@DISK
    \(candidate.disk)
    @@TESTONLY
    \(candidate.testOnly)
    @@END
    """
}

private struct Rig {
    var views: [ClusterView]
    var picker: TargetPicker
    var source: ClusterConfig
    var transports: [String: FakeTransport]
}

private func rig(_ candidates: [Candidate], collections: [String: String]? = nil) -> Rig {
    let source = ClusterConfig(name: "source", host: "source.example.org", username: "tester")
    var views = [ClusterView(config: source, status: .live)]
    var transports: [UUID: ClusterTransport] = [:]
    var byName: [String: FakeTransport] = [:]
    for candidate in candidates {
        let config = ClusterConfig(
            name: candidate.name,
            host: "\(candidate.name).example.org",
            username: "tester",
            enabled: candidate.enabled
        )
        views.append(ClusterView(config: config, status: candidate.status))
        let output = probeOutput(candidate)
        let roots = "@@ROOTS\n\(candidate.roots)\n@@ACCOUNTS\n\(candidate.accounts)\n@@END\n"
        let transport = FakeTransport(runHandler: { script, _ in script.contains("@@ROOTS") ? roots : output })
        transports[config.id] = transport
        byName[candidate.name] = transport
    }
    let mapping = collections ?? Dictionary(uniqueKeysWithValues: (candidates + [Candidate(name: "source")]).map { ($0.name, "col-\($0.name)") })
    let lookup = transports
    let picker = TargetPicker(
        transports: { config in lookup[config.id].map { [$0] } ?? [] },
        collections: GlobusCollections(mapping),
        now: { Date(timeIntervalSince1970: 0) }
    )
    return Rig(views: views, picker: picker, source: source, transports: byName)
}

private let sourceRoots = StorageRoots([
    StorageRoot(key: "home", path: "/home/tester"),
    StorageRoot(key: "project/def-pi", path: "/project/def-pi")
])
private let request = PickRequest(sourcePath: repoPath, sourceRoots: sourceRoots, repoBytes: 1_000_000, repoFiles: 100, test: TestOnlyRequest())

@Test func pickerChoosesTheShortestWaitUsingEachClustersOwnClock() async throws {
    let rig = rig([
        // Absolute start looks earlier (12:00 vs 16:00) but this cluster's clock is 8 hours behind: wait is 2 hours.
        Candidate(name: "alpha", clusterNow: "2026-12-05T10:00:00", testOnly: "sbatch: Job 1 to start at 2026-12-05T12:00:00 using 1 processors"),
        Candidate(name: "beta", clusterNow: "2026-12-05T15:00:00", testOnly: "sbatch: Job 1 to start at 2026-12-05T16:00:00 using 1 processors")
    ])

    let selection = try await rig.picker.pick(request: request, source: rig.source, clusters: rig.views).get()

    #expect(selection.cluster.name == "beta")
    #expect(selection.collectionID == "col-beta")
    #expect(selection.destinationPath == repoPath)
    #expect(selection.estimatedWait == 3_600)
}

@Test func pickerMapsTheRepositoryOntoTheCandidatesMatchingRoot() async throws {
    let rig = rig([Candidate(name: "alpha", disk: "/home (user tester)   1GB/50GB   10/500k")])
    let homeRequest = PickRequest(
        sourcePath: "/home/tester/repo",
        sourceRoots: sourceRoots,
        repoBytes: 1_000_000,
        repoFiles: 100,
        test: TestOnlyRequest()
    )

    let selection = try await rig.picker.pick(request: homeRequest, source: rig.source, clusters: rig.views).get()

    #expect(selection.destinationPath == "/home/t/tester/repo")
    #expect(selection.mapping.apply("/home/tester/repo/run") == "/home/t/tester/repo/run")
}

@Test func pickerBreaksTiesWithTheMostFreeSpace() async throws {
    let tied = "sbatch: Job 1 to start at 2026-12-05T12:00:00 using 1 processors"
    let rig = rig([
        Candidate(name: "alpha", disk: "/project (group def-pi)   900GB/1TB   10/1000k", testOnly: tied),
        Candidate(name: "beta", disk: "/project (group def-pi)   100GB/1TB   10/1000k", testOnly: tied)
    ])

    let selection = try await rig.picker.pick(request: request, source: rig.source, clusters: rig.views).get()

    #expect(selection.cluster.name == "beta")
}

@Test func pickerSkipsClustersThatCannotHostTheMove() async {
    let rig = rig([
        Candidate(name: "offline", status: .stale),
        Candidate(name: "disabled", enabled: false),
        Candidate(name: "nocollection"),
        Candidate(name: "blocked", path: "BLOCKED"),
        Candidate(name: "full", disk: "/project (group def-pi)   1TB/1TB   10/1000k"),
        Candidate(name: "toomanyfiles", disk: "/project (group def-pi)   1GB/1TB   999999/1000k"),
        Candidate(name: "nodisk", disk: "/scratch (user tester)   1GB/1TB   1/1000k"),
        Candidate(name: "rejected", testOnly: "sbatch: error: Invalid account"),
        Candidate(name: "noallocation", roots: "home|/home/t/tester|")
    ], collections: [
        "offline": "c", "disabled": "c", "blocked": "c", "full": "c", "toomanyfiles": "c", "nodisk": "c", "rejected": "c",
        "noallocation": "c"
    ])

    let result = await rig.picker.pick(request: request, source: rig.source, clusters: rig.views)

    #expect(result.failureValue?.reasons.sorted() == [
        "blocked: cannot create /project/def-pi/repo",
        "full: not enough free space",
        "nocollection: no Globus collection configured",
        "nodisk: no diskusage_report row covers /project/def-pi/repo",
        "offline: not logged in",
        "project group def-pi not found on noallocation (add a pairing in Settings)",
        "rejected: sbatch --test-only rejected: sbatch: error: Invalid account",
        "toomanyfiles: not enough free file count"
    ])
}

@Test func pickerNeverReturnsTheSourceCluster() async {
    let rig = rig([])

    let result = await rig.picker.pick(request: request, source: rig.source, clusters: rig.views)

    #expect(result.failureValue?.summary == "No other enabled, logged-in cluster has a Globus collection configured.")
}

@Test func pickerReportsUnreachableClusters() async {
    let source = ClusterConfig(name: "source", host: "s", username: "t")
    let other = ClusterConfig(name: "other", host: "o", username: "t")
    let picker = TargetPicker(
        transports: { _ in [FakeTransport(probeResult: .unavailable(.unreachable))] },
        collections: GlobusCollections(["other": "c"])
    )

    let result = await picker.pick(
        request: request,
        source: source,
        clusters: [ClusterView(config: source, status: .live), ClusterView(config: other, status: .live)]
    )

    #expect(result.failureValue?.reasons == ["other: not reachable"])
}

// MARK: Project group pairing

private let pairing = ProjectGroupPairing(["source": "def-pi", "alpha": "aip-pi"])
private let pairedRoots = "home|/home/t/tester|\nproject/aip-pi|/project/aip-pi|"

private func pickRequest(account: String? = nil, pairings: [ProjectGroupPairing] = [pairing]) -> PickRequest {
    PickRequest(
        sourcePath: repoPath, sourceRoots: sourceRoots, repoBytes: 1_000_000, repoFiles: 100,
        test: TestOnlyRequest(account: account), pairings: pairings
    )
}

@Test func pickerPairsAProjectGroupTheCandidateNamesDifferently() async throws {
    let rig = rig([Candidate(name: "alpha", disk: "/project (project aip-pi)   100GB/1TB   10/1000k", roots: pairedRoots)])

    let selection = try await rig.picker.pick(request: pickRequest(), source: rig.source, clusters: rig.views).get()

    #expect(selection.destinationPath == "/project/aip-pi/repo")
    #expect(selection.mapping.apply("/project/def-pi/repo/run") == "/project/aip-pi/repo/run")
}

@Test func pickerChecksQuotaAgainstTheTargetGroupNotTheSourceGroup() async throws {
    // This cluster also has a full def-pi allocation; the move lands in aip-pi, which has room.
    let disk = """
    /project (project def-pi)   1TB/1TB   10/1000k
    /project (project aip-pi)   100GB/1TB   10/1000k
    """
    let rig = rig([Candidate(name: "alpha", disk: disk, roots: pairedRoots)])

    let selection = try await rig.picker.pick(request: pickRequest(), source: rig.source, clusters: rig.views).get()

    #expect(selection.freeBytes == 924 * 1_073_741_824)
}

@Test func pickerTestsThePairedAccountOnTheMappedPath() async throws {
    let rig = rig([Candidate(name: "alpha", disk: "/project (project aip-pi)   100GB/1TB   10/1000k", roots: pairedRoots)])
    let transport = try #require(rig.transports["alpha"])

    _ = await rig.picker.pick(request: pickRequest(account: "def-pi"), source: rig.source, clusters: rig.views)

    let probe = try #require(transport.scripts.first { !$0.contains("@@ROOTS") })
    #expect(probe.contains("--account=aip-pi"))
    #expect(!probe.contains("def-pi"))
    #expect(probe.contains("/project/aip-pi/repo"))
}

@Test func pickerKeepsTheAccountWhenNoPairingNamesIt() async throws {
    let rig = rig([Candidate(name: "alpha")])
    let transport = try #require(rig.transports["alpha"])

    _ = await rig.picker.pick(request: pickRequest(account: "def-pi", pairings: []), source: rig.source, clusters: rig.views)

    #expect(try #require(transport.scripts.first { !$0.contains("@@ROOTS") }).contains("--account=def-pi"))
}

@Test func pickerPrefersTheSameNamedGroupOverAPairing() async throws {
    let both = "home|/home/t/tester|\nproject/def-pi|/project/def-pi|\nproject/aip-pi|/project/aip-pi|"
    let rig = rig([Candidate(name: "alpha", roots: both)])

    let selection = try await rig.picker.pick(request: pickRequest(), source: rig.source, clusters: rig.views).get()

    #expect(selection.destinationPath == "/project/def-pi/repo")
}

@Test func pickerTellsTheUserToAddAPairingWhenTheGroupHasNoCounterpart() async {
    let rig = rig([Candidate(name: "alpha", roots: pairedRoots)])

    let result = await rig.picker.pick(request: pickRequest(pairings: []), source: rig.source, clusters: rig.views)

    #expect(result.failureValue?.reasons == ["project group def-pi not found on alpha (add a pairing in Settings)"])
}

@Test func pickerFlagsAPairedGroupThatIsMissingOnTheCandidate() async {
    let rig = rig([Candidate(name: "alpha", roots: "home|/home/t/tester|")])

    let result = await rig.picker.pick(request: pickRequest(), source: rig.source, clusters: rig.views)

    #expect(result.failureValue?.reasons == [
        "project group def-pi not found on alpha, and its paired group aip-pi is not there either (check the pairing in Settings)"
    ])
}

// MARK: Captured samples (nibi source, tamia candidate)

private func tamiaRig(
    pairings: [ProjectGroupPairing],
    repoBytes: Int64,
    test: TestOnlyRequest = TestOnlyRequest()
) throws -> (rig: Rig, request: PickRequest) {
    let nibiRoots = try #require(ResubmitRemote.parseStorageRoots(try ResubmitFixture.text("storage-roots-nibi.txt")))
    let roots = try ResubmitFixture.text("storage-roots-tamia.txt")
    let probe = try ResubmitFixture.text("candidate-probe.txt")
    let nibi = ClusterConfig(name: "nibi", host: "nibi.example.org", username: "tester")
    let tamia = ClusterConfig(name: "tamia", host: "tamia.example.org", username: "tester")
    let transport = FakeTransport(runHandler: { script, _ in script.contains("@@ROOTS") ? roots : probe })
    let picker = TargetPicker(
        transports: { config in config.id == tamia.id ? [transport] : [] },
        collections: GlobusCollections(["tamia": "col-tamia"])
    )
    let request = PickRequest(
        sourcePath: "/project/def-pi/repo", sourceRoots: nibiRoots, repoBytes: repoBytes, repoFiles: 100,
        test: test, pairings: pairings
    )
    let views = [ClusterView(config: nibi, status: .live), ClusterView(config: tamia, status: .live)]
    return (Rig(views: views, picker: picker, source: nibi, transports: ["tamia": transport]), request)
}

@Test func fixtureNibiToTamiaMovesAProjectRepoThroughAPairing() async throws {
    let (rig, request) = try tamiaRig(pairings: [ProjectGroupPairing(["nibi": "def-pi", "tamia": "aip-pi"])], repoBytes: 1_000_000)

    let selection = try await rig.picker.pick(request: request, source: rig.source, clusters: rig.views).get()

    #expect(selection.cluster.name == "tamia")
    #expect(selection.collectionID == "col-tamia")
    #expect(selection.destinationPath == "/project/aip-pi/repo")
    // Slurm's start (19:03:54) minus tamia's own clock (17:22:54), and the aip-pi quota (500GiB − 486GiB).
    #expect(selection.estimatedWait == 6_060)
    #expect(selection.freeBytes == 14 * 1_073_741_824)
}

@Test func fixtureNibiToTamiaWithoutAPairingSaysHowToFixIt() async throws {
    let (rig, request) = try tamiaRig(pairings: [], repoBytes: 1_000_000)

    let result = await rig.picker.pick(request: request, source: rig.source, clusters: rig.views)

    #expect(result.failureValue?.reasons == ["project group def-pi not found on tamia (add a pairing in Settings)"])
}

@Test func fixtureNibiToTamiaSkipsARepoLargerThanTheFreeQuota() async throws {
    let (rig, request) = try tamiaRig(
        pairings: [ProjectGroupPairing(["nibi": "def-pi", "tamia": "aip-pi"])],
        repoBytes: 20 * 1_073_741_824
    )

    let result = await rig.picker.pick(request: request, source: rig.source, clusters: rig.views)

    #expect(result.failureValue?.reasons == ["tamia: not enough free space"])
}

@Test func fixtureNibiGPUAccountIsChargedToThePairedTamiaAccount() async throws {
    let (rig, request) = try tamiaRig(
        pairings: [ProjectGroupPairing(["nibi": "def-pi", "tamia": "aip-pi"])],
        repoBytes: 1_000_000,
        test: TestOnlyRequest(account: "def-pi_gpu", gpus: 4)
    )
    let transport = try #require(rig.transports["tamia"])

    let selection = try await rig.picker.pick(request: request, source: rig.source, clusters: rig.views).get()

    #expect(selection.account == "aip-pi")
    #expect(try #require(transport.scripts.first { !$0.contains("@@ROOTS") }).contains("'--account=aip-pi'"))
}

// MARK: Account naming per cluster

private let suffixedRoots = "home|/home/t/tester|\nproject/def-wangcs|/project/def-wangcs|"
private let toSuffixed = [ProjectGroupPairing(["source": "aip-wangcs", "alpha": "def-wangcs"])]

private func plainAccountRequest(gpus: Int?) -> PickRequest {
    PickRequest(
        sourcePath: "/home/tester/repo", sourceRoots: sourceRoots, repoBytes: 1_000_000, repoFiles: 100,
        test: TestOnlyRequest(account: "aip-wangcs", gpus: gpus), pairings: toSuffixed
    )
}

@Test func pickerChargesTheGPUAccountWhenTheDestinationSplitsAccountsByResource() async throws {
    let rig = rig([Candidate(name: "alpha", disk: "/home (user tester)   1GB/50GB   10/500k", roots: suffixedRoots, accounts: "def-wangcs_cpu\ndef-wangcs_gpu")])

    let gpu = try await rig.picker.pick(request: plainAccountRequest(gpus: 2), source: rig.source, clusters: rig.views).get()
    let cpu = try await rig.picker.pick(request: plainAccountRequest(gpus: nil), source: rig.source, clusters: rig.views).get()

    #expect(gpu.account == "def-wangcs_gpu")
    #expect(cpu.account == "def-wangcs_cpu")
}
