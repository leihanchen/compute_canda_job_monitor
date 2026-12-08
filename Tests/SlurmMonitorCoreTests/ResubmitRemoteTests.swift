import Foundation
import Testing
@testable import SlurmMonitorCore

/// `readlink -f` for the test side. `resolvingSymlinksInPath` strips macOS's `/private` prefix, which the scripts' `readlink -f` keeps.
private func realPath(_ url: URL) -> String {
    guard let resolved = realpath(url.path, nil) else { return url.path }
    defer { free(resolved) }
    return String(cString: resolved)
}

private func runBash(_ script: String, stubs: [String: String] = [:]) throws -> String {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    for (name, body) in stubs {
        let url = dir.appendingPathComponent(name)
        try Data("#!/bin/bash\n\(body)\n".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/bash")
    process.arguments = ["-s"]
    var environment = ProcessInfo.processInfo.environment
    environment["PATH"] = dir.path + ":" + (environment["PATH"] ?? "/usr/bin:/bin")
    process.environment = environment
    let input = Pipe()
    let output = Pipe()
    process.standardInput = input
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice
    try process.run()
    input.fileHandleForWriting.write(Data(script.utf8))
    try input.fileHandleForWriting.close()
    let data = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return String(decoding: data, as: UTF8.self)
}

private func pendingMove() -> ResubmitMove {
    var move = ResubmitMove(
        sourceClusterID: UUID(),
        sourceClusterName: "rorqual",
        originalJobID: "100",
        jobName: "train",
        isArray: false,
        createdAt: Date(timeIntervalSince1970: 1_800_000_000)
    )
    move.editRoot = "/project/def-pi/repo"
    move.workDir = "/project/def-pi/repo/run"
    move.scriptPath = "/project/def-pi/repo/train.slurm"
    move.scriptArgs = ["--lr", "1e-4"]
    move.submitLine = "sbatch -J train --array=0-99%10 /project/def-pi/repo/train.slurm --lr 1e-4"
    move.arrayRange = "0-99%10"
    move.pathMapping = PathMapping(sourcePrefixes: ["/project/def-pi"], destinationRoot: "/project/def-pi")
    return move
}

// MARK: Test-only request

@Test func testOnlyRequestCopiesResourcesButNeverThePartition() {
    let request = TestOnlyRequest(account: "def-pi", timeLimit: 90_000, nodes: 2, cpus: 8, memory: "4000M", gpus: 2)

    #expect(
        request.arguments == [
            "--account=def-pi", "--time=1-01:00:00", "--nodes=2", "--ntasks=2",
            "--cpus-per-task=4", "--mem=4000M", "--gpus=2"
        ]
    )
}

@Test func testOnlyRequestUnderstandsPerCPUMemoryAndDefaults() {
    #expect(TestOnlyRequest(memory: "2Gc").arguments == ["--nodes=1", "--ntasks=1", "--mem-per-cpu=2G"])
    #expect(TestOnlyRequest(memory: "8Gn").arguments == ["--nodes=1", "--ntasks=1", "--mem=8G"])
}

// MARK: Candidate probe

@Test func candidateProbeScriptRunsDiskReportAndTestOnlyWithoutAPartition() {
    let script = ResubmitRemote.candidateProbeScript(
        destinationPath: "/project/def-pi/repo",
        request: TestOnlyRequest(account: "def-pi", nodes: 1, cpus: 4)
    )

    #expect(script.contains("diskusage_report"))
    #expect(script.contains("'sbatch' '--test-only' '--account=def-pi'"))
    #expect(script.contains("'--wrap=true'"))
    #expect(!script.contains("--partition"))
    #expect(script.hasSuffix("echo '@@END'"))
}

@Test func candidateProbeParserReadsEverySection() throws {
    let output = """
    @@NOW
    2026-12-05T20:00:00
    @@PATH
    CREATABLE
    @@DISK
    /project (group def-pi)   1TB/2TB   1k/1000k
    @@TESTONLY
    sbatch: Job 9 to start at 2026-12-06T08:00:00 using 4 processors on nodes n1 in partition p
    @@END
    """

    let probe = try #require(ResubmitRemote.parseCandidateProbe(output))

    #expect(probe.clusterNow == SlurmTime.date("2026-12-05T20:00:00"))
    #expect(probe.path == .creatable)
    #expect(probe.disk.count == 1)
    #expect(probe.testOnly == .start(SlurmTime.date("2026-12-06T08:00:00")!))
}

@Test func candidateProbeParserRejectsTruncatedOutput() {
    #expect(ResubmitRemote.parseCandidateProbe("@@NOW\n2026-12-05T20:00:00\n@@PATH\nEXISTS\n") == nil)
}

// MARK: Repository probe

@Test func repoProbeParserDecodesTheScriptAndCounters() throws {
    let script = "#!/bin/bash\npython /project/def-pi/repo/train.py\n"
    let output = """
    @@REPO
    BYTES=2048
    FILES=12
    LOGICAL_ROOT=/project/def-pi/repo
    @@SCRIPT_B64
    \(Data(script.utf8).base64EncodedString())
    @@END
    """

    let probe = try #require(ResubmitRemote.parseRepoProbe(output))

    #expect(probe == RepoProbe(bytes: 2_048, fileCount: 12, logicalRoot: "/project/def-pi/repo", scriptText: script))
}

@Test func repoProbeParserTreatsAnEmptyLogicalRootAsUnknown() throws {
    let output = "@@REPO\nBYTES=1\nFILES=1\nLOGICAL_ROOT=\n@@SCRIPT_B64\n\n@@END\n"

    #expect(try #require(ResubmitRemote.parseRepoProbe(output)).logicalRoot == nil)
}

@Test func repoProbeFindsTheLogicalRootThroughASymlinkedWorkDir() throws {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let physical = base.appendingPathComponent("physical/repo")
    let run = physical.appendingPathComponent("run")
    try FileManager.default.createDirectory(at: run, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(
        at: base.appendingPathComponent("logical"),
        withDestinationURL: base.appendingPathComponent("physical")
    )
    try Data("#!/bin/bash\n".utf8).write(to: physical.appendingPathComponent("train.slurm"))
    defer { try? FileManager.default.removeItem(at: base) }

    let physicalRoot = realPath(physical)
    let logicalWork = base.appendingPathComponent("logical/repo/run").path
    let output = try runBash(
        ResubmitRemote.repoProbeScript(editRoot: physicalRoot, workDir: logicalWork, scriptPath: physicalRoot + "/train.slurm")
    )

    #expect(output.contains("LOGICAL_ROOT=" + base.appendingPathComponent("logical/repo").path))
    #expect(output.contains("@@END"))
}

// MARK: Destination actions

@Test func submitParserReadsJobsAndErrors() {
    #expect(ResubmitRemote.parseSubmit("@@JOB 4242\n@@END\n") == .job("4242"))
    #expect(ResubmitRemote.parseSubmit("@@JOB 4242;rorqual\n@@END\n") == .job("4242"))
    #expect(ResubmitRemote.parseSubmit("@@ERR sbatch: error: Invalid account\n@@END\n") == .error("sbatch: error: Invalid account"))
    #expect(ResubmitRemote.parseSubmit("@@JOB 4242\n") == nil)
}

@Test func submitParserReadsTheJobIdAfterAnSbatchMemoryNote() throws {
    #expect(ResubmitRemote.parseSubmit(try ResubmitFixture.text("sbatch-submit-with-memory-note.txt")) == .job("914562"))
    #expect(
        ResubmitRemote.parseSubmit(
            "@@JOB sbatch: NOTE: Your memory request of 1024M was likely submitted as 1G. 914562\n@@END\n"
        ) == .job("914562")
    )
    #expect(
        ResubmitRemote.parseSubmit("@@JOB sbatch: NOTE: not a job id\nSubmitted batch job 914562\n@@END\n")
            == .job("914562")
    )
}

@Test func submitScriptReusesAnAlreadyTaggedJobInsteadOfSubmittingTwice() throws {
    let workDir = FileManager.default.temporaryDirectory.path
    let script = ResubmitRemote.submitScript(workDir: workDir, command: "'sbatch' '--parsable' 'x.sh'", commentTag: "smon-move:abc")

    let output = try runBash(
        script,
        stubs: [
            "squeue": "echo '999|smon-move:abc'; echo '1000|other'",
            "sbatch": "echo SHOULD-NOT-RUN"
        ]
    )

    #expect(ResubmitRemote.parseSubmit(output) == .job("999"))
    #expect(!output.contains("SHOULD-NOT-RUN"))
}

@Test(arguments: ["999_3", "999_[0-7%2]"])
func taggedArrayLookupsRecoverTheBaseIDWithoutResubmitting(arrayQueueID: String) throws {
    let workDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: workDir) }

    let tag = "smon-move:abc"
    let stubs = [
        "squeue": #"""
        printf '%s\n' '1000|other'
        case "$*" in
            *'%F|%k'*) printf '%s\n' '999|\#(tag)' ;;
            *'%i|%k'*) printf '%s\n' '\#(arrayQueueID)|\#(tag)' ;;
        esac
        """#,
        "sbatch": "touch sbatch-called; echo 4242"
    ]
    let submit = ResubmitRemote.submitScript(workDir: workDir.path, command: "sbatch --parsable x.sh", commentTag: tag)
    let lookup = ResubmitRemote.lookupTaggedJobScript(commentTag: tag)

    let submitOutput = try runBash(submit, stubs: stubs)
    let lookupOutput = try runBash(lookup, stubs: stubs)
    #expect(ResubmitRemote.parseSubmit(submitOutput) == .job("999"))
    #expect(ResubmitRemote.parseSubmit(lookupOutput) == .job("999"))
    #expect(!FileManager.default.fileExists(atPath: workDir.appendingPathComponent("sbatch-called").path))
}

@Test func submitScriptSubmitsWhenNoTaggedJobExists() throws {
    let workDir = FileManager.default.temporaryDirectory.path
    let script = ResubmitRemote.submitScript(workDir: workDir, command: "'sbatch' '--parsable' 'x.sh'", commentTag: "smon-move:abc")

    let accepted = try runBash(script, stubs: ["squeue": "echo '1000|other'", "sbatch": "echo 4242"])
    let rejected = try runBash(script, stubs: ["squeue": "true", "sbatch": "echo 'sbatch: error: no' >&2; exit 1"])

    #expect(ResubmitRemote.parseSubmit(accepted) == .job("4242"))
    #expect(ResubmitRemote.parseSubmit(rejected) == .error("sbatch: error: no"))
}

@Test func submitScriptExtractsTheJobIdWhenSbatchPrintsAMemoryNoteFirst() throws {
    let workDir = FileManager.default.temporaryDirectory.path
    let script = ResubmitRemote.submitScript(workDir: workDir, command: "'sbatch' '--parsable' 'x.sh'", commentTag: "smon-move:abc")
    let note = "sbatch: NOTE: Your memory request of 1024M was likely submitted as 1G. Please note that Slurm interprets memory requests denominated in G as multiples of 1024M, not 1000M."

    let parsable = try runBash(
        script,
        stubs: ["squeue": "true", "sbatch": "echo '\(note)' >&2; echo 914562"]
    )
    let verbose = try runBash(
        script,
        stubs: ["squeue": "true", "sbatch": "echo '\(note)' >&2; echo 'Submitted batch job 914562'"]
    )

    #expect(ResubmitRemote.parseSubmit(parsable) == .job("914562"))
    #expect(parsable.contains("@@JOB 914562"))
    #expect(!parsable.contains("@@JOB sbatch:"))
    #expect(ResubmitRemote.parseSubmit(verbose) == .job("914562"))
}

@Test func lookupScriptFindsATaggedJobWithoutSubmitting() throws {
    let script = ResubmitRemote.lookupTaggedJobScript(commentTag: "smon-move:abc")

    let found = try runBash(script, stubs: ["squeue": "echo '914562|smon-move:abc'", "sbatch": "echo SHOULD-NOT-RUN"])
    let missing = try runBash(script, stubs: ["squeue": "echo '1000|other'", "sbatch": "echo SHOULD-NOT-RUN"])

    #expect(ResubmitRemote.parseSubmit(found) == .job("914562"))
    #expect(ResubmitRemote.parseSubmit(missing) == .error("no tagged job"))
    #expect(!found.contains("SHOULD-NOT-RUN") && !missing.contains("SHOULD-NOT-RUN"))
}

@Test func scancelScriptQuotesArraySubsetIdsSoTheShellDoesNotExpandThem() {
    #expect(ResubmitRemote.scancelScript(jobID: "29688547").contains("scancel '29688547'"))
    #expect(ResubmitRemote.scancelScript(jobID: "27897095_[1]").contains("scancel '27897095_[1]'"))
    let subset = ResubmitRemote.scancelScript(jobID: "27766987_[3-5]")
    #expect(subset.contains("scancel '27766987_[3-5]'"))
    #expect(!subset.contains("scancel '27766987'"))
}

@Test func scancelParserReadsOutcomes() {
    #expect(ResubmitRemote.parseScancel("@@OK\n@@END\n") == .ok)
    #expect(ResubmitRemote.parseScancel("@@ERR Invalid job id\n@@END\n") == .error("Invalid job id"))
    #expect(ResubmitRemote.parseScancel("@@OK\n") == nil)
}

@Test func okParserReadsMarkers() {
    #expect(ResubmitRemote.parseOK("@@OK\n@@END\n").failureValue == nil)
    #expect(ResubmitRemote.parseOK("@@ERR mkdir failed\n@@END\n").failureValue == .commandFailed("mkdir failed"))
    #expect(ResubmitRemote.parseOK("").failureValue != nil)
}

// MARK: Race status

@Test func sideStateParserDistinguishesPendingStartedAndGone() {
    func state(squeue: String, sacct: String) -> SideState? {
        ResubmitRemote.parseSideState("@@SQUEUE\n\(squeue)\n@@SACCT\n\(sacct)\n@@END\n")
    }

    let start = SlurmTime.date("2026-12-06T08:00:00")
    #expect(state(squeue: "100|PENDING|2026-12-07T00:00:00", sacct: "100|PENDING|Unknown") == .pending)
    #expect(state(squeue: "100|RUNNING|2026-12-06T08:00:00", sacct: "") == .started(start))
    #expect(state(squeue: "", sacct: "100|COMPLETED|2026-12-06T08:00:00") == .started(start))
    #expect(state(squeue: "", sacct: "100|CANCELLED by 1000|Unknown") == .gone)
    #expect(state(squeue: "", sacct: "") == .gone)
    #expect(ResubmitRemote.parseSideState("@@SQUEUE\n") == nil)
}

@Test func sideStateIsUnknownWhenSlurmErrorsInsteadOfAnsweringAboutTheJob() {
    let unreachable = "@@SQUEUE\nslurm_load_jobs error: Unable to contact slurm controller (connect failure)\n@@SACCT\n@@END\n"
    let finished = "@@SQUEUE\nslurm_load_jobs error: Invalid job id specified\n@@SACCT\n@@END\n"
    let accounting = "@@SQUEUE\n\n@@SACCT\nsacct: error: slurmdbd connection failed\n@@END\n"

    #expect(ResubmitRemote.parseSideState(unreachable) == nil)
    #expect(ResubmitRemote.parseSideState(finished) == .gone)
    #expect(ResubmitRemote.parseSideState(accounting) == nil)
}

@Test func sideStateTreatsAnArrayWithOneStartedTaskAsStarted() {
    let output = "@@SQUEUE\n100_1|RUNNING|2026-12-06T09:00:00\n100_[2-9]|PENDING|N/A\n@@SACCT\n@@END\n"

    #expect(ResubmitRemote.parseSideState(output) == .started(SlurmTime.date("2026-12-06T09:00:00")))
}

// MARK: Paths and submit command

@Test func logicalScriptPathReRootsOntoTheLogicalRoot() {
    #expect(
        ResubmitPaths.logicalScriptPath(
            canonicalScript: "/lustre/project/123/repo/train.slurm",
            physicalRoot: "/lustre/project/123/repo",
            logicalRoot: "/project/def-pi/repo"
        ) == "/project/def-pi/repo/train.slurm"
    )
    #expect(
        ResubmitPaths.logicalScriptPath(canonicalScript: "/other/x.sh", physicalRoot: "/a", logicalRoot: "/b") == "/other/x.sh"
    )
}

@Test func arrayRangeIsReadFromEveryArraySpelling() {
    #expect(ResubmitPaths.arrayRange(fromSubmitLine: "sbatch --array=0-99%10 x.sh") == "0-99%10")
    #expect(ResubmitPaths.arrayRange(fromSubmitLine: "sbatch --array 1-5 x.sh") == "1-5")
    #expect(ResubmitPaths.arrayRange(fromSubmitLine: "sbatch -a 3,7 x.sh") == "3,7")
    #expect(ResubmitPaths.arrayRange(fromSubmitLine: "sbatch x.sh") == nil)
    #expect(ResubmitPaths.arrayRange(fromSubmitLine: nil) == nil)
}

@Test func outsidePathsFlagsAbsolutePathsBeyondTheRepoAndSystemDirs() {
    let script = """
    #!/bin/bash
    #SBATCH --output=/scratch/tester/logs/%j.out
    # comment mentioning /home/tester/ignored
    source /project/def-pi/repo/env.sh
    python /project/def-pi/repo/train.py --data /project/def-pi/shared/data.csv
    export PATH=/usr/local/bin:$PATH
    """

    #expect(
        ResubmitPaths.outsidePaths(inScript: script, roots: ["/project/def-pi/repo"])
            == ["/project/def-pi/shared/data.csv", "/scratch/tester/logs/%j.out"]
    )
}

@Test func submitCommandKeepsTheArrayRangeAndTagsTheCopyAfterTheUserFlags() throws {
    var move = pendingMove()
    move.submitLine = "sbatch -J train --array=0-99%10 --comment=mine /project/def-pi/repo/train.slurm --lr 1e-4"

    let command = try #require(ResubmitPaths.submitCommand(for: move))

    #expect(command.hasPrefix("'sbatch' '--parsable'"))
    #expect(command.contains("'--array=0-99%10'"))
    #expect(command.components(separatedBy: "--array").count == 2)
    #expect(command.contains("'--comment=smon-move:\(move.id.uuidString.lowercased())' '/project/def-pi/repo/train.slurm' '--lr' '1e-4'"))
    let userComment = try #require(command.range(of: "'--comment=mine'"))
    let ourComment = try #require(command.range(of: "'--comment=smon-move:"))
    #expect(userComment.lowerBound < ourComment.lowerBound)
}

@Test func submitCommandChargesTheDestinationAccountAfterTheUserFlags() throws {
    var move = pendingMove()
    move.submitLine = "sbatch -J train --account=def-wangcs_gpu --array=0-99%10 /project/def-pi/repo/train.slurm --lr 1e-4"
    move.destinationAccount = "aip-wangcs"

    let command = try #require(ResubmitPaths.submitCommand(for: move))

    // sbatch keeps the last `--account`, and a command-line flag beats `#SBATCH --account` in the script.
    #expect(command.contains("'--account=aip-wangcs' '--comment=smon-move:\(move.id.uuidString.lowercased())' '/project/def-pi/repo/train.slurm'"))
    let userAccount = try #require(command.range(of: "'--account=def-wangcs_gpu'"))
    let ourAccount = try #require(command.range(of: "'--account=aip-wangcs'"))
    #expect(userAccount.lowerBound < ourAccount.lowerBound)
}

@Test func submitCommandLeavesTheAccountAloneWhenNoneWasChosen() throws {
    let command = try #require(ResubmitPaths.submitCommand(for: pendingMove()))

    #expect(!command.contains("--account"))
}

@Test func submitCommandOmitsArrayForAPlainJob() throws {
    var move = pendingMove()
    move.arrayRange = nil
    move.submitLine = "sbatch -J train /project/def-pi/repo/train.slurm"

    let command = try #require(ResubmitPaths.submitCommand(for: move))

    #expect(!command.contains("--array"))
}

@Test func submitCommandNeedsTheInspectedPathsAndTheMapping() {
    var move = pendingMove()
    move.scriptPath = nil
    #expect(ResubmitPaths.submitCommand(for: move) == nil)

    move = pendingMove()
    move.pathMapping = nil
    #expect(ResubmitPaths.submitCommand(for: move) == nil)
}

// MARK: Storage roots and path mapping

private let nibiRoots = StorageRoots([
    StorageRoot(key: "home", path: "/home/leihan"),
    StorageRoot(key: "scratch", path: "/scratch/leihan", aliases: ["/lustre07/scratch/leihan"]),
    StorageRoot(key: "project/def-pi", path: "/project/def-pi", aliases: ["/lustre06/project/6012345", "/home/leihan/projects/def-pi"])
])

private let tamiaRoots = StorageRoots([
    StorageRoot(key: "home", path: "/home/l/leihan"),
    StorageRoot(key: "scratch", path: "/scratch/l/leihan"),
    StorageRoot(key: "project/def-pi", path: "/project/def-pi", aliases: ["/lustre09/project/6099999"])
])

private func mapped(_ path: String, from source: StorageRoots = nibiRoots, to destination: StorageRoots = tamiaRoots) -> String? {
    guard case .success(let mapping) = ResubmitPaths.mapping(for: path, from: source, to: destination) else { return nil }
    return mapping.apply(path)
}

@Test func storageRootsScriptListsHomeScratchAndNamedProjectDirectories() throws {
    let base = URL(fileURLWithPath: realPath(FileManager.default.temporaryDirectory)).appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: base) }
    let home = base.appendingPathComponent("home/tester").path
    let physical = base.appendingPathComponent("lustre/project/6012345").path
    for directory in [home + "/projects", physical, base.path + "/lustre/project/6000000", base.path + "/lustre/scratch/tester"] {
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
    }
    try FileManager.default.createSymbolicLink(atPath: home + "/projects/def-pi", withDestinationPath: physical)
    try FileManager.default.createSymbolicLink(atPath: home + "/projects/6000000", withDestinationPath: base.path + "/lustre/project/6000000")
    try FileManager.default.createSymbolicLink(atPath: home + "/scratch", withDestinationPath: base.path + "/lustre/scratch/tester")

    let output = try runBash("HOME='\(home)'\nSCRATCH=''\nUSER=nobody\n" + ResubmitRemote.storageRootsScript())
    let roots = try #require(ResubmitRemote.parseStorageRoots(output))

    #expect(roots.root(forKey: "home") == StorageRoot(key: "home", path: home, aliases: []))
    #expect(roots.root(forKey: "scratch") == StorageRoot(key: "scratch", path: home + "/scratch", aliases: [base.path + "/lustre/scratch/tester"]))
    #expect(roots.root(forKey: "project/def-pi") == StorageRoot(key: "project/def-pi", path: home + "/projects/def-pi", aliases: [physical]))
    #expect(roots.roots.map(\.key) == ["home", "scratch", "project/def-pi"])
}

@Test func storageRootsParserKeepsEveryAliasAndNeedsAHomeAndAnEnd() throws {
    let output = """
    @@ROOTS
    home|/home/l/leihan|/home/l/leihan
    scratch|/scratch/l/leihan|/lustre07/scratch/leihan
    project/def-pi|/project/def-pi|/lustre06/project/6012345
    project/def-pi|/home/l/leihan/projects/def-pi|/lustre06/project/6012345
    @@END
    """

    let roots = try #require(ResubmitRemote.parseStorageRoots(output))

    #expect(roots.root(forKey: "scratch")?.aliases == ["/lustre07/scratch/leihan"])
    #expect(roots.root(forKey: "project/def-pi") == StorageRoot(
        key: "project/def-pi",
        path: "/project/def-pi",
        aliases: ["/lustre06/project/6012345", "/home/l/leihan/projects/def-pi"]
    ))
    #expect(ResubmitRemote.parseStorageRoots(output.replacingOccurrences(of: "@@END", with: "")) == nil)
    #expect(ResubmitRemote.parseStorageRoots("@@ROOTS\nscratch|/scratch/l/leihan|\n@@END\n") == nil)
}

@Test func homeMapsOntoTheDestinationsHomeEvenWhenItsPathDiffers() {
    #expect(mapped("/home/leihan/work/repo") == "/home/l/leihan/work/repo")
    #expect(mapped("/home/leihan") == "/home/l/leihan")
}

@Test func projectAndScratchPathsKeepTheirRemainderUnderTheMatchingRoot() {
    #expect(mapped("/project/def-pi/leihan/repo") == "/project/def-pi/leihan/repo")
    #expect(mapped("/lustre06/project/6012345/leihan/repo") == "/project/def-pi/leihan/repo")
    #expect(mapped("/scratch/leihan/run1") == "/scratch/l/leihan/run1")
    #expect(mapped("/lustre07/scratch/leihan/run1") == "/scratch/l/leihan/run1")
}

@Test func theProjectsSymlinkUnderHomeCountsAsProjectStorageNotHome() {
    #expect(mapped("/home/leihan/projects/def-pi/repo") == "/project/def-pi/repo")
}

@Test func pathsOutsideEveryKnownRootAreRejected() {
    for path in ["/tmp/repo", "/home/leihan2/repo", "/project/def-other/repo", "/scratch/someone/repo", "relative/repo"] {
        #expect(ResubmitPaths.mapping(for: path, from: nibiRoots, to: tamiaRoots) == .failure(.outsideKnownRoots(path)))
    }
}

@Test func aGroupAllocationMissingOnTheDestinationIsRejected() {
    let noProject = StorageRoots([StorageRoot(key: "home", path: "/home/l/leihan")])

    #expect(
        ResubmitPaths.mapping(for: "/project/def-pi/repo", from: nibiRoots, to: noProject) == .failure(.missingOnDestination("project/def-pi"))
    )
    #expect(PathMappingError.missingOnDestination("project/def-pi").message == "no project/def-pi storage on this cluster")
}

// MARK: Project group pairing

private let wangcsPairing = ProjectGroupPairing(["nibi": "def-wangcs", "tamia": "aip-wangcs"])

private let nibiWangcsRoots = StorageRoots([
    StorageRoot(key: "home", path: "/home/leihan"),
    StorageRoot(key: "project/def-wangcs", path: "/project/def-wangcs", aliases: ["/lustre06/project/6012345", "/home/leihan/projects/def-wangcs"])
])

private let tamiaWangcsRoots = StorageRoots([
    StorageRoot(key: "home", path: "/home/l/leihan"),
    StorageRoot(key: "project/aip-wangcs", path: "/project/aip-wangcs", aliases: ["/lustre09/project/6099999"])
])

private func pairedMapping(
    _ path: String,
    from source: StorageRoots,
    to destination: StorageRoots,
    pairings: [ProjectGroupPairing] = [wangcsPairing],
    sourceCluster: String = "nibi",
    destinationCluster: String = "tamia"
) -> Result<PathMapping, PathMappingError> {
    ResubmitPaths.mapping(
        for: path, from: source, to: destination,
        pairings: pairings, sourceCluster: sourceCluster, destinationCluster: destinationCluster
    )
}

@Test func aPairedProjectGroupMapsToTheDestinationsGroup() throws {
    let path = "/project/def-wangcs/repo/run"
    let mapping = try #require(try? pairedMapping(path, from: nibiWangcsRoots, to: tamiaWangcsRoots).get())

    #expect(mapping.apply(path) == "/project/aip-wangcs/repo/run")
    #expect(mapping.apply("/lustre06/project/6012345/repo") == "/project/aip-wangcs/repo")
    #expect(mapping.apply("/home/leihan/projects/def-wangcs/repo") == "/project/aip-wangcs/repo")
}

@Test func theProjectGroupPairingWorksInBothDirections() throws {
    let path = "/project/aip-wangcs/repo"
    let mapping = try #require(
        try? pairedMapping(path, from: tamiaWangcsRoots, to: nibiWangcsRoots, sourceCluster: "tamia", destinationCluster: "nibi").get()
    )

    #expect(mapping.apply(path) == "/project/def-wangcs/repo")
}

@Test func withoutAPairingADifferentlyNamedProjectGroupIsMissingOnTheDestination() {
    #expect(
        pairedMapping("/project/def-wangcs/repo", from: nibiWangcsRoots, to: tamiaWangcsRoots, pairings: [])
            == .failure(.missingOnDestination("project/def-wangcs"))
    )
    // A pairing that names other clusters does not apply.
    #expect(
        pairedMapping("/project/def-wangcs/repo", from: nibiWangcsRoots, to: tamiaWangcsRoots, destinationCluster: "rorqual")
            == .failure(.missingOnDestination("project/def-wangcs"))
    )
}

@Test func aPairedGroupThatDoesNotExistOnTheDestinationIsSkipped() {
    let noGroup = StorageRoots([StorageRoot(key: "home", path: "/home/l/leihan")])

    #expect(
        pairedMapping("/project/def-wangcs/repo", from: nibiWangcsRoots, to: noGroup)
            == .failure(.missingOnDestination("project/def-wangcs"))
    )
}

@Test func aGroupThatExistsOnTheDestinationBeatsAPairing() throws {
    let both = StorageRoots([
        StorageRoot(key: "project/def-wangcs", path: "/project/def-wangcs"),
        StorageRoot(key: "project/aip-wangcs", path: "/project/aip-wangcs")
    ])
    let path = "/project/def-wangcs/repo"
    let mapping = try #require(try? pairedMapping(path, from: nibiWangcsRoots, to: both).get())

    #expect(mapping.apply(path) == "/project/def-wangcs/repo")
}

@Test func pairingsMatchClusterNamesIgnoringCase() throws {
    let path = "/project/def-wangcs/repo"
    let mapping = try #require(
        try? pairedMapping(path, from: nibiWangcsRoots, to: tamiaWangcsRoots, sourceCluster: "Nibi", destinationCluster: "TAMIA").get()
    )

    #expect(mapping.apply(path) == "/project/aip-wangcs/repo")
}

@Test func homeAndScratchIgnoreProjectGroupPairings() throws {
    let path = "/home/leihan/repo"
    let mapping = try #require(try? pairedMapping(path, from: nibiWangcsRoots, to: tamiaWangcsRoots).get())

    #expect(mapping.apply(path) == "/home/l/leihan/repo")
}

@Test func fixtureProjectGroupsPairAcrossTheRealClusters() throws {
    let nibi = try #require(ResubmitRemote.parseStorageRoots(try ResubmitFixture.text("storage-roots-nibi.txt")))
    let tamia = try #require(ResubmitRemote.parseStorageRoots(try ResubmitFixture.text("storage-roots-tamia.txt")))
    let pairing = ProjectGroupPairing(["nibi": "def-pi", "tamia": "aip-pi"])

    let forward = try #require(
        try? ResubmitPaths.mapping(for: "/project/def-pi/repo", from: nibi, to: tamia, pairings: [pairing], sourceCluster: "nibi", destinationCluster: "tamia").get()
    )
    #expect(forward.apply("/project/def-pi/repo") == "/project/aip-pi/repo")
    #expect(forward.apply("/project/6000000/repo") == "/project/aip-pi/repo")
    let backward = try #require(
        try? ResubmitPaths.mapping(for: "/project/aip-pi/repo", from: tamia, to: nibi, pairings: [pairing], sourceCluster: "tamia", destinationCluster: "nibi").get()
    )
    #expect(backward.apply("/project/aip-pi/repo") == "/project/def-pi/repo")
}

@Test func pathMappingLeavesPathsOutsideTheSourceRootAlone() throws {
    let mapping = try #require(try? ResubmitPaths.mapping(for: "/home/leihan/repo", from: nibiRoots, to: tamiaRoots).get())

    #expect(mapping.rewrite("/home/leihan/repo/x") == "/home/l/leihan/repo/x")
    #expect(mapping.rewrite("/home/leihan2/x") == "/home/leihan2/x")
    #expect(mapping.rewrite("/scratch/leihan/x") == "/scratch/leihan/x")
    #expect(mapping.rewrite("logs/%j.out") == "logs/%j.out")
}

@Test func rewriteSubmitLineReRootsOnlyThePathOptionsBeforeTheScript() throws {
    let mapping = try #require(try? ResubmitPaths.mapping(for: "/home/leihan/repo", from: nibiRoots, to: tamiaRoots).get())
    let line = "sbatch -J train --chdir=/home/leihan/repo --output=/home/leihan/repo/logs/%j.out -e /home/leihan/err.txt -o /scratch/leihan/out.txt "
        + "/home/leihan/repo/train.slurm -o /home/leihan/keep.txt"

    let rewritten = ResubmitPaths.rewriteSubmitLine(line, using: mapping)

    #expect(ShellQuoting.tokenize(rewritten) == [
        "sbatch", "-J", "train", "--chdir=/home/l/leihan/repo", "--output=/home/l/leihan/repo/logs/%j.out",
        "-e", "/home/l/leihan/err.txt", "-o", "/scratch/leihan/out.txt",
        "/home/leihan/repo/train.slurm", "-o", "/home/leihan/keep.txt"
    ])
    #expect(ResubmitPaths.rewriteSubmitLine("sbatch --wrap='sleep 1'", using: mapping) == "sbatch --wrap='sleep 1'")
}

@Test func rewriteSubmitLineDropsTheSourcePartitionButLeavesGPUTypeFlagsAlone() throws {
    let mapping = try #require(try? ResubmitPaths.mapping(for: "/home/leihan/repo", from: nibiRoots, to: tamiaRoots).get())
    let line = "sbatch --partition=gpubase_bynode_b2 --gpus-per-node=h100:4 --chdir=/home/leihan/repo "
        + "/home/leihan/repo/train.slurm"
    let separate = "sbatch -p gpubase_bynode_b1 --gpus-per-node=h100:4 /home/leihan/repo/train.slurm"

    #expect(ShellQuoting.tokenize(ResubmitPaths.rewriteSubmitLine(line, using: mapping)) == [
        "sbatch", "--gpus-per-node=h100:4", "--chdir=/home/l/leihan/repo", "/home/leihan/repo/train.slurm",
    ])
    #expect(ShellQuoting.tokenize(ResubmitPaths.rewriteSubmitLine(separate, using: mapping)) == [
        "sbatch", "--gpus-per-node=h100:4", "/home/leihan/repo/train.slurm",
    ])
}

@Test func submitCommandMovesTheWorkDirScriptAndLogPathsOntoTheDestinationRoot() throws {
    var move = pendingMove()
    move.editRoot = "/home/leihan/repo"
    move.workDir = "/home/leihan/repo/run"
    move.scriptPath = "/home/leihan/repo/train.slurm"
    move.submitLine = "sbatch -J train --array=0-99%10 --output=/home/leihan/repo/logs/%j.out /home/leihan/repo/train.slurm --lr 1e-4"
    move.pathMapping = try #require(try? ResubmitPaths.mapping(for: "/home/leihan/repo", from: nibiRoots, to: tamiaRoots).get())

    let command = try #require(ResubmitPaths.submitCommand(for: move))

    #expect(command.contains("'--output=/home/l/leihan/repo/logs/%j.out'"))
    #expect(command.contains("'/home/l/leihan/repo/train.slurm' '--lr' '1e-4'"))
    #expect(!command.contains("/home/leihan/"))
}

// MARK: Real samples (Task 1 fixtures)

@Test func aStoredMoveKeepsItsPathMapping() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("moves.json")
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    var move = pendingMove()
    move.pathMapping = try #require(try? ResubmitPaths.mapping(for: "/home/leihan/repo", from: nibiRoots, to: tamiaRoots).get())

    let store = ResubmitStore(fileURL: url)
    try store.save(PersistedResubmitState(moves: [move]), now: move.createdAt)

    let loaded = try #require(try store.load().moves.first)
    #expect(loaded.pathMapping == move.pathMapping)
    #expect(loaded.pathMapping?.rewrite("/home/leihan/repo/run") == "/home/l/leihan/repo/run")
}

@Test func aMoveStoredWithoutAPathMappingStillLoads() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("moves.json")
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    var move = pendingMove()
    move.pathMapping = nil
    let store = ResubmitStore(fileURL: url)
    try store.save(PersistedResubmitState(moves: [move]), now: move.createdAt)

    // A file written before `pathMapping` existed has no such key at all.
    #expect(!(try String(contentsOf: url, encoding: .utf8)).contains("pathMapping"))
    let loaded = try #require(try store.load().moves.first)
    #expect(loaded.pathMapping == nil)
    #expect(loaded == move)
    #expect(ResubmitPaths.submitCommand(for: loaded) == nil)
}

@Test func fixtureSideStateOutputsParseToTheExpectedStates() throws {
    #expect(ResubmitRemote.parseSideState(try ResubmitFixture.text("side-state-pending.txt")) == .pending)
    #expect(ResubmitRemote.parseSideState(try ResubmitFixture.text("side-state-unknown.txt")) == .gone)
    #expect(
        ResubmitRemote.parseSideState(try ResubmitFixture.text("side-state-finished.txt"))
            == .started(SlurmTime.date("2026-12-06T13:13:17"))
    )
}

@Test func fixtureCandidateProbeParsesTheRealCombinedOutput() throws {
    let probe = try #require(ResubmitRemote.parseCandidateProbe(try ResubmitFixture.text("candidate-probe.txt")))

    #expect(probe.clusterNow == SlurmTime.date("2026-12-06T17:22:54"))
    #expect(probe.path == .creatable)
    #expect(probe.disk.map(\.mount) == ["/home", "/scratch", "/project"])
    #expect(probe.testOnly == .start(SlurmTime.date("2026-12-06T19:03:54")!))
}

@Test func fixtureStorageRootsMapHomeAndScratchBetweenTheRealClusters() throws {
    let nibi = try #require(ResubmitRemote.parseStorageRoots(try ResubmitFixture.text("storage-roots-nibi.txt")))
    let tamia = try #require(ResubmitRemote.parseStorageRoots(try ResubmitFixture.text("storage-roots-tamia.txt")))

    #expect(mapped("/home/tester/work/repo", from: nibi, to: tamia) == "/home/l/tester/work/repo")
    #expect(mapped("/home/l/tester/work/repo", from: tamia, to: nibi) == "/home/tester/work/repo")
    #expect(mapped("/scratch/tester/run1", from: nibi, to: tamia) == "/scratch/l/tester/run1")
    // The `~/projects/<group>` symlink and the physical path are project storage, not home.
    #expect(nibi.root(containing: "/home/tester/projects/def-pi/repo")?.key == "project/def-pi")
    #expect(nibi.root(containing: "/project/6000000/repo")?.key == "project/def-pi")
}

@Test func fixtureStorageRootsRejectAProjectGroupTheDestinationLacks() throws {
    let nibi = try #require(ResubmitRemote.parseStorageRoots(try ResubmitFixture.text("storage-roots-nibi.txt")))
    let tamia = try #require(ResubmitRemote.parseStorageRoots(try ResubmitFixture.text("storage-roots-tamia.txt")))

    #expect(
        ResubmitPaths.mapping(for: "/project/def-pi/repo", from: nibi, to: tamia) == .failure(.missingOnDestination("project/def-pi"))
    )
}

@Test func fixtureStorageRootsListTheUsersSlurmAccounts() throws {
    let nibi = try #require(ResubmitRemote.parseStorageRoots(try ResubmitFixture.text("storage-roots-nibi.txt")))
    let tamia = try #require(ResubmitRemote.parseStorageRoots(try ResubmitFixture.text("storage-roots-tamia.txt")))

    #expect(nibi.accounts == ["def-pi_cpu", "def-pi_gpu"])
    #expect(tamia.accounts == ["aip-pi"])
}

@Test func storageRootsAccountsSkipBlankAndErrorLines() throws {
    let output = "@@ROOTS\nhome|/home/tester|\n@@ACCOUNTS\n\ndef-pi_cpu\nsacctmgr: error: Problem talking to the database\ndef-pi_cpu\n@@END\n"

    let roots = try #require(ResubmitRemote.parseStorageRoots(output))

    #expect(roots.accounts == ["def-pi_cpu"])
    #expect(roots.roots.map(\.key) == ["home"])
}

@Test func storageRootsScriptAsksSlurmForTheUsersAssociations() {
    #expect(ResubmitRemote.storageRootsScript().contains(#"sacctmgr -n -P show assoc user="$USER" format=account"#))
}

@Test func storageRootsScriptNeverScansTheClusterWideProjectDirectory() {
    let script = ResubmitRemote.storageRootsScript()

    #expect(!script.contains("/project/*"))
    #expect(script.contains("id -Gn"))
}
