import Foundation
import Testing
@testable import SlurmMonitorCore

private func ok(_ stdout: String) -> CommandResult {
    CommandResult(exitCode: 0, stdout: stdout, stderr: "", timedOut: false)
}

private func globus(runner: FakeRunner, installed: Bool = true) -> GlobusTransfer {
    GlobusTransfer(runner: runner, candidatePaths: ["/fake/globus"], fileExists: { _ in installed })
}

private let src = GlobusEndpointPath(collectionID: "aaaa", path: "/project/def-pi/repo")
private let dst = GlobusEndpointPath(collectionID: "bbbb", path: "/project/def-pi/repo")

// MARK: Output parsing

@Test func globusSubmitParserReturnsTheTaskID() {
    let json = #"{"code": "Accepted", "task_id": "t-123", "message": "The transfer has been accepted"}"#

    #expect(GlobusOutputParser.parseSubmit(json) == .success("t-123"))
}

@Test func globusSubmitParserSurfacesServerMessagesWithoutATaskID() {
    let json = #"{"code": "PermissionDenied", "message": "No access to collection"}"#

    #expect(GlobusOutputParser.parseSubmit(json) == .failure(.commandFailed("No access to collection")))
}

@Test func globusSubmitParserRejectsNonJSON() {
    #expect(GlobusOutputParser.parseSubmit("Error: boom") == .failure(.malformedOutput("Error: boom")))
}

@Test func globusTaskParserMapsEachStatus() {
    func status(_ json: String) -> GlobusTaskStatus? {
        try? GlobusOutputParser.parseTask(json).get()
    }

    #expect(status(#"{"status": "ACTIVE", "bytes_transferred": 100, "files_transferred": 2}"#) == .active(progress: 102))
    #expect(status(#"{"status": "SUCCEEDED"}"#) == .succeeded)
    #expect(
        status(#"{"status": "FAILED", "fatal_error": {"description": "Endpoint not found"}}"#)
            == .failed("Endpoint not found")
    )
    #expect(
        status(#"{"status": "INACTIVE", "nice_status": "PERMISSION_DENIED", "bytes_transferred": 5, "files_transferred": 1}"#)
            == .inactive(reason: "PERMISSION_DENIED", progress: 6)
    )
}

@Test func globusTaskParserRejectsUnknownStatuses() {
    #expect(GlobusOutputParser.parseTask(#"{"status": "WAT"}"#).failureValue != nil)
}

// MARK: Authentication failures (message text from globus-cli 3.44.0; the CLI prints it on stdout, exit 4)

private let consentOutput = """
The collection you are trying to access data on requires you to grant consent for the Globus CLI to access it.

Please run:

  globus session consent 'urn:globus:auth:scope:transfer.api.globus.org:all[*https://auth.globus.org/scopes/00000000-0000-4000-8000-0000000000b1/data_access]'

to login with the required scopes.

"""

private let sessionOutput = """
The resource you are trying to access requires you to re-authenticate.

Please run:

    globus session update 00000000-0000-4000-8000-000000000001

to re-authenticate with the required identities.
"""

private func exit4(stdout: String = "", stderr: String = "") -> CommandResult {
    CommandResult(exitCode: 4, stdout: stdout, stderr: stderr, timedOut: false)
}

@Test func globusConsentRequiredIsReadFromStdoutAndCarriesTheCommandToRun() async {
    let runner = FakeRunner(default: exit4(stdout: consentOutput))

    let result = await globus(runner: runner).startTransfer(source: src, destination: dst, label: "smon-1")

    let command = "globus session consent 'urn:globus:auth:scope:transfer.api.globus.org:all[*https://auth.globus.org/scopes/00000000-0000-4000-8000-0000000000b1/data_access]'"
    #expect(result == .failure(.consentRequired(command)))
    #expect(GlobusError.consentRequired(command).message.contains(command))
}

@Test func globusGenericConsentWordingIsAlsoConsentRequired() async {
    let output = """
    The resource you are trying to access requires you to consent to additional access for the Globus CLI.
    Message: Missing required transfer consent

    Please run:

      globus session consent 'urn:globus:auth:scope:transfer.api.globus.org:all'

    to login with the required scopes.
    """

    let result = await globus(runner: FakeRunner(default: exit4(stdout: output))).taskStatus("t-9")

    #expect(result == .failure(.consentRequired("globus session consent 'urn:globus:auth:scope:transfer.api.globus.org:all'")))
}

@Test func globusSessionRequiredIsDistinctFromConsent() async {
    let result = await globus(runner: FakeRunner(default: exit4(stdout: sessionOutput)))
        .startTransfer(source: src, destination: dst, label: "smon-1")

    #expect(result == .failure(.sessionRequired("globus session update 00000000-0000-4000-8000-000000000001")))
    #expect(GlobusError.sessionRequired("globus session update x").message != GlobusError.consentRequired("globus session update x").message)
}

@Test func globusMissingLoginIsNotSignedIn() async {
    let stderr = "MissingLoginError: No Authentication provided.\nPlease run:\n\n    globus login\n\nto ensure that you are logged in."

    let result = await globus(runner: FakeRunner(default: exit4(stderr: stderr)))
        .startTransfer(source: src, destination: dst, label: "smon-1")

    #expect(result == .failure(.notSignedIn))
}

@Test func globusFailureWithoutAuthTextKeepsTheStderrMessage() async {
    let result = await globus(runner: FakeRunner(default: exit4(stdout: "ignored", stderr: "Error: boom\n")))
        .cancel("t-9")

    #expect(result.failureValue == .commandFailed("Error: boom"))
}

// MARK: Collections file

@Test func globusCollectionsLookupIgnoresCaseAndMissingFiles() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let file = dir.appendingPathComponent("globus-collections.json")
    try Data(#"{"collections": {"Nibi": "uuid-nibi", "rorqual": ""}}"#.utf8).write(to: file)

    let collections = GlobusCollections.load(from: file)

    #expect(collections.collectionID(forCluster: "nibi") == "uuid-nibi")
    #expect(collections.collectionID(forCluster: "NIBI") == "uuid-nibi")
    #expect(collections.collectionID(forCluster: "rorqual") == nil)
    #expect(GlobusCollections.load(from: dir.appendingPathComponent("missing.json")) == GlobusCollections())
}

@Test func globusCollectionsHandleConflictingCaseVariantsDeterministically() {
    let collections = GlobusCollections([
        "nibi": "canonical", "NiBi": "other", "NIBI": "another",
        "Fir": "fallback", "FIR": "first"
    ])
    #expect(collections.collectionID(forCluster: "Nibi") == "canonical")
    #expect(collections.collectionID(forCluster: "fir") == "first")
}

// MARK: CLI wrapper

#if os(Linux)
@Test(arguments: ["\(NSHomeDirectory())/.local/bin/globus", "/usr/local/bin/globus", "/usr/bin/globus"])
func globusFindsStandardLinuxInstallations(_ executable: String) async {
    let runner = FakeRunner(default: ok("test user"))
    let client = GlobusTransfer(runner: runner, fileExists: { $0 == executable })

    #expect(await client.sessionStatus() == .signedIn)
    #expect(runner.calls.first?.executable == executable)
}
#endif

@Test func globusSessionStatusReflectsTheCLIAndWhoami() async {
    let signedIn = FakeRunner(default: ok("me@example.com"))
    let signedOut = FakeRunner(default: CommandResult(exitCode: 1, stdout: "", stderr: "not logged in", timedOut: false))

    #expect(await globus(runner: signedIn).sessionStatus() == .signedIn)
    #expect(await globus(runner: signedOut).sessionStatus() == .signedOut)
    #expect(await globus(runner: signedIn, installed: false).sessionStatus() == .cliMissing)
    #expect(signedIn.calls.first?.args == ["whoami"])
}

@Test func globusStartTransferRunsARecursiveChecksumSyncAndParsesTheTask() async {
    let runner = FakeRunner(default: ok(#"{"code": "Accepted", "task_id": "t-9"}"#))

    let result = await globus(runner: runner).startTransfer(source: src, destination: dst, label: "smon-1")

    #expect(result == .success("t-9"))
    #expect(runner.calls.first?.executable == "/fake/globus")
    #expect(
        runner.calls.first?.args == [
            "transfer", "--recursive", "--sync-level", "checksum", "--label", "smon-1",
            "--format", "json", "aaaa:/project/def-pi/repo", "bbbb:/project/def-pi/repo"
        ]
    )
}

@Test func globusStartTransferReportsStderrOnFailure() async {
    let runner = FakeRunner(default: CommandResult(exitCode: 1, stdout: "", stderr: "Authentication required\n", timedOut: false))

    let result = await globus(runner: runner).startTransfer(source: src, destination: dst, label: "smon-1")

    #expect(result == .failure(.commandFailed("Authentication required")))
}

@Test func globusTaskStatusAndCancelUseTheTaskSubcommands() async {
    let runner = FakeRunner(default: ok(#"{"status": "SUCCEEDED"}"#))
    let client = globus(runner: runner)

    #expect(await client.taskStatus("t-9") == .success(.succeeded))
    #expect(await client.cancel("t-9").failureValue == nil)
    #expect(runner.calls.map(\.args) == [["task", "show", "--format", "json", "t-9"], ["task", "cancel", "t-9"]])
}

@Test func globusCommandsFailWithCLIMissingWhenNothingIsInstalled() async {
    let client = globus(runner: FakeRunner(), installed: false)

    #expect(await client.startTransfer(source: src, destination: dst, label: "x") == .failure(.cliMissing))
    #expect(await client.taskStatus("t").failureValue == .cliMissing)
}

// MARK: Real samples (Task 1 fixtures)

@Test func fixtureGlobusSubmitOutputYieldsATaskID() throws {
    let result = GlobusOutputParser.parseSubmit(try ResubmitFixture.text("globus-transfer-submit.json"))

    #expect(result == .success("00000000-0000-4000-8000-0000000000c1"))
}

@Test func fixtureGlobusTaskShowOutputsAreUnderstood() throws {
    #expect(GlobusOutputParser.parseTask(try ResubmitFixture.text("globus-task-show-active.json")) == .success(.active(progress: 0)))
    #expect(GlobusOutputParser.parseTask(try ResubmitFixture.text("globus-task-show-succeeded.json")) == .success(.succeeded))
}

@Test func fixtureGlobusVersionOutputYieldsTheInstalledVersion() throws {
    #expect(GlobusOutputParser.parseVersion(try ResubmitFixture.text("globus-version.txt")) == "3.44.0")
    #expect(GlobusOutputParser.parseVersion("globus: error: unrecognized arguments: --version") == nil)
}

@Test func globusVersionRunsTheVersionSubcommandNotTheFlag() async {
    let runner = FakeRunner(default: ok("Installed version:  3.44.0\nLatest version:     3.45.0\n"))

    #expect(await globus(runner: runner).version() == "3.44.0")
    #expect(runner.calls.first?.args == ["version"])
}

