import Foundation
import Testing
@testable import SlurmMonitorCore

@Test func parsesPreflightMissingUnauthAndCodexSandboxBlocked() {
    let missingGrok = RemoteDebugRunner.parsePreflight("@@PREFLIGHT_MISSING grok", agent: .grokBuild, clusterName: "rorqual")
    guard case .failure(let info) = missingGrok else { Issue.record("Expected failure"); return }
    #expect(info.remediation.contains("https://x.ai/cli/install.sh"))
    #expect(info.remediation.contains("grok login --device-auth"))
    #expect(info.isSandboxRestriction == false)

    let unauthGrok = RemoteDebugRunner.parsePreflight("Motd banner\n@@PREFLIGHT_UNAUTH grok\nNot logged in", agent: .grokBuild, clusterName: "rorqual")
    guard case .failure(let uGrok) = unauthGrok else { Issue.record("Expected unauth grok failure"); return }
    #expect(uGrok.remediation.contains("grok login --device-auth"))
    #expect(uGrok.remediation.contains("XAI_API_KEY"))

    let missingCodex = RemoteDebugRunner.parsePreflight("@@PREFLIGHT_MISSING codex", agent: .codex, clusterName: "nibi")
    guard case .failure(let mCodex) = missingCodex else { Issue.record("Expected missing codex failure"); return }
    #expect(mCodex.remediation.contains("codex login --device-auth"))

    let unauthCodex = RemoteDebugRunner.parsePreflight("@@PREFLIGHT_UNAUTH codex", agent: .codex, clusterName: "nibi")
    guard case .failure(let uCodex) = unauthCodex else { Issue.record("Expected unauth codex failure"); return }
    #expect(uCodex.remediation.contains("OPENAI_API_KEY"))

    let sandboxErr = RemoteDebugRunner.parsePreflight("@@PREFLIGHT_SANDBOX_BLOCKED codex\nLandlock disabled", agent: .codex, clusterName: "trillium")
    guard case .failure(let sInfo) = sandboxErr else { Issue.record("Expected sandbox failure"); return }
    #expect(sInfo.isSandboxRestriction == true)
    #expect(sInfo.remediation.contains("Settings"))

    let ok = RemoteDebugRunner.parsePreflight("Welcome to cluster\n@@PREFLIGHT_OK codex\n", agent: .codex, clusterName: "nibi")
    guard case .success = ok else { Issue.record("Expected preflight ok"); return }
}

@Test func generatedPreflightPromptAndRunnerUseExactContracts() throws {
    let codexPreflightSandboxed = RemoteDebugRunner.preflightScript(agent: .codex, workDir: "/scratch/run", allowUnsandboxedCodex: false)
    #expect(codexPreflightSandboxed.contains("command -v codex"))
    #expect(codexPreflightSandboxed.contains("codex login status >/dev/null 2>&1"))
    #expect(codexPreflightSandboxed.contains("codex sandbox -c 'sandbox_mode=\"workspace-write\"' -C \"$WORKDIR\" /bin/true"))

    let codexPreflightUnsandboxed = RemoteDebugRunner.preflightScript(agent: .codex, workDir: "/scratch/run", allowUnsandboxedCodex: true)
    #expect(!codexPreflightUnsandboxed.contains("codex sandbox"))

    let grokPreflight = RemoteDebugRunner.preflightScript(agent: .grokBuild, workDir: "/scratch/run", allowUnsandboxedCodex: false)
    #expect(grokPreflight.contains("command -v grok"))
    #expect(grokPreflight.contains("[ ! -s \"$HOME/.grok/auth.json\" ]") || grokPreflight.contains("[ -s \"$HOME/.grok/auth.json\" ]"))
    #expect(grokPreflight.contains("XAI_API_KEY"))
    #expect(grokPreflight.contains("grok models >/dev/null 2>&1"))
    #expect(!grokPreflight.contains("grok usage"))

    let schemaData = Data(RemoteDebugRunner.verdictJSONSchema.utf8)
    let schemaObj = try #require(JSONSerialization.jsonObject(with: schemaData) as? [String: Any])
    let required = try #require(schemaObj["required"] as? [String])
    #expect(Set(required) == Set(["verdict", "rootCause", "summary", "filesModified", "verificationNotes"]))

    let task = FailedTaskSpec(
        jobID: "42_1",
        jobName: "train",
        rawState: "FAILED",
        exitCode: "1:0",
        workDir: "/scratch/run",
        canonicalScriptPath: "/proj/repo/run.sh",
        editRoot: "/proj/repo",
        submitLine: "sbatch --array=0-3 /proj/repo/run.sh --lr 1e-3",
        scriptArgs: ["--lr", "1e-3"],
        logPaths: ["/scratch/run/slurm-42_1.out"],
        logTail: "ZeroDivisionError: division by zero",
        arrayMasterID: "42",
        arrayTaskIndex: "1"
    )
    let prevSummary = DebugRoundSummary(
        round: 1,
        agent: .codex,
        verdict: "fixed",
        rootCause: "typo in batch size",
        summary: "fixed batch size",
        filesModified: ["run.sh"],
        verificationNotes: "bash -n passed"
    )
    let session = DebugSession(
        key: SessionKey(clusterID: UUID(), canonicalScriptPath: "/proj/repo/run.sh"),
        clusterName: "nibi",
        clusterUsername: "leihan",
        workDir: "/scratch/run",
        editRoot: "/proj/repo",
        currentRound: 2,
        phase: .preflightChecking(agent: .codex),
        attachedTasks: [task],
        agentSessionID: "thread-abc"
    )
    let plan = ResubmitPlan(
        commands: [ResubmitCommand(workDir: "/scratch/run", command: "sbatch --parsable '/proj/repo/run.sh'", sourceJobIDs: ["10"], taskCount: 1)],
        totalTaskCount: 1,
        requiresManualApproval: false
    )

    let prompt = RemoteDebugRunner.buildPrompt(session: session, round: 2, previousSummary: prevSummary)
    #expect(prompt.contains("/proj/repo/run.sh"))
    #expect(prompt.contains("/scratch/run"))
    #expect(prompt.contains("42_1"))
    #expect(prompt.contains("ZeroDivisionError"))
    #expect(prompt.contains("typo in batch size"))
    #expect(prompt.contains("python train.py"))
    #expect(prompt.contains("torchrun"))
    #expect(prompt.contains("srun"))
    #expect(prompt.contains("sbatch"))
    #expect(prompt.contains("scancel"))
    #expect(prompt.contains("git reset --hard"))
    #expect(prompt.contains("git clean -fd"))
    #expect(prompt.contains("git push"))

    let codexRound1 = RemoteDebugRunner.launchRoundScript(session: session, agent: .codex, round: 1, plan: plan, allowUnsandboxedCodex: false, previousSummary: nil)
    #expect(codexRound1.contains("codex exec -C \"$EDIT_ROOT\" --add-dir \"$WORKDIR\""))
    #expect(codexRound1.contains("-s workspace-write"))
    #expect(codexRound1.contains("timeout -k 10 900"))
    #expect(codexRound1.contains("workdir-locks/"))

    let codexRound1Unsandboxed = RemoteDebugRunner.launchRoundScript(session: session, agent: .codex, round: 1, plan: plan, allowUnsandboxedCodex: true, previousSummary: nil)
    #expect(codexRound1Unsandboxed.contains("-s danger-full-access"))

    let codexResume = RemoteDebugRunner.launchRoundScript(session: session, agent: .codex, round: 2, plan: plan, allowUnsandboxedCodex: false, previousSummary: prevSummary)
    #expect(codexResume.contains("cd \"$EDIT_ROOT\""))
    #expect(codexResume.contains("codex exec resume"))
    #expect(codexResume.contains("writable_roots"))
    #expect(codexResume.contains("approval_policy=\"never\""))

    var grokFreshSession = session
    grokFreshSession.agentSessionID = nil
    grokFreshSession.agentSessionIDsByAgent = [:]

    let grokScript = RemoteDebugRunner.launchRoundScript(session: grokFreshSession, agent: .grokBuild, round: 1, plan: plan, allowUnsandboxedCodex: false, previousSummary: nil)
    #expect(grokScript.contains("grok -p --cwd \"$EDIT_ROOT\" --add-dir \"$WORKDIR\""))
    #expect(grokScript.contains("--output-format json"))
    #expect(grokScript.contains("--json-schema"))
    #expect(grokScript.contains("smon-\(grokFreshSession.key.scriptHash)-\(grokFreshSession.id.uuidString.prefix(8).lowercased())"))

    let grokShared = RemoteDebugRunner.launchRoundScript(session: grokFreshSession, agent: .grokBuild, round: 1, plan: plan, allowUnsandboxedCodex: false, previousSummary: nil, shareSessionPerScript: true)
    #expect(grokShared.contains("-s 'smon-\(grokFreshSession.key.scriptHash)'"))
}

@Test func localBashRunnerRollsBackEditsAndDeletesStrayFilesOnUnfixable() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let home = root.appendingPathComponent("home")
    let bin = root.appendingPathComponent("bin")
    let work = root.appendingPathComponent("work")
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let scriptFile = work.appendingPathComponent("run.sh")
    try "#!/bin/bash\necho original\n".write(to: scriptFile, atomically: true, encoding: .utf8)

    // Existing heavy weight & slurm log must stay intact after rollback even though excluded from tar backup.
    let weightsFile = work.appendingPathComponent("weights.pt")
    try Data([0x01, 0x02, 0x03]).write(to: weightsFile)
    let slurmLog = work.appendingPathComponent("slurm-101.out")
    try "preexisting log\n".write(to: slurmLog, atomically: true, encoding: .utf8)

    // Mock `codex` modifies run.sh, creates stray.tmp, emits thread.started + verdict="unfixable".
    let mockCodex = bin.appendingPathComponent("codex")
    let codexBody = """
    #!/bin/bash
    echo "mutated" > "\(scriptFile.path)"
    echo "stray" > "\(work.appendingPathComponent("stray.tmp").path)"
    OUT=""
    while [ $# -gt 0 ]; do
      if [ "$1" = "-o" ]; then OUT="$2"; shift 2; else shift; fi
    done
    echo '{"type":"thread.started","thread_id":"t-rollback"}'
    cat > "$OUT" <<'JSON'
    {"verdict":"unfixable","rootCause":"missing dataset","summary":"cannot fix","filesModified":["run.sh"],"verificationNotes":"checked"}
    JSON
    """
    try codexBody.write(to: mockCodex, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mockCodex.path)

    let session = DebugSession(
        key: SessionKey(clusterID: UUID(), canonicalScriptPath: scriptFile.path),
        clusterName: "local", clusterUsername: "tester",
        workDir: work.path, editRoot: work.path,
        phase: .preflightChecking(agent: .codex)
    )
    let plan = ResubmitPlan(commands: [], totalTaskCount: 1, requiresManualApproval: false)
    let launchScript = RemoteDebugRunner.launchRoundScript(session: session, agent: .codex, round: 1, plan: plan, allowUnsandboxedCodex: false, previousSummary: nil)

    let wrapper = "export HOME=\(ShellQuoting.singleQuote(home.path)); export PATH=\(ShellQuoting.singleQuote(bin.path)):\"$PATH\";\n\(launchScript)"
    let launchRes = await ProcessCommandRunner().run("/bin/bash", ["-c", wrapper], stdin: nil, timeout: 10)
    #expect(launchRes.exitCode == 0)
    let (_, roundDir) = try RemoteDebugRunner.parseLaunchOutput(launchRes.stdout)

    // Poll local runner status until finished (up to 5 s).
    var finalStatus: RemotePollStatus = .missing
    for _ in 0..<50 {
        let pollOut = await ProcessCommandRunner().run("/bin/bash", ["-c", RemoteDebugRunner.pollScript(roundDirsBySessionID: [session.id: roundDir])], stdin: nil, timeout: 5)
        if let parsed = RemoteDebugRunner.parsePollOutput(pollOut.stdout)[session.id], case .unfixable = parsed {
            finalStatus = parsed
            break
        }
        try await Task.sleep(for: .milliseconds(100))
    }

    guard case .unfixable(let summary) = finalStatus else { Issue.record("Expected unfixable status, got \(finalStatus)"); return }
    #expect(summary.rootCause == "missing dataset")
    #expect(try String(contentsOf: scriptFile, encoding: .utf8) == "#!/bin/bash\necho original\n")
    #expect(!FileManager.default.fileExists(atPath: work.appendingPathComponent("stray.tmp").path))
    #expect(FileManager.default.fileExists(atPath: weightsFile.path))
    #expect(FileManager.default.fileExists(atPath: slurmLog.path))
    #expect(FileManager.default.fileExists(atPath: "\(roundDir)/attempted.patch"))
    let locks = (try? FileManager.default.contentsOfDirectory(atPath: "\(home.path)/.slurm-monitor-agent/workdir-locks")) ?? []
    #expect(locks.isEmpty)
}

@Test func localBashRunnerFixesResubmitsAndSupportsRevertFix() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let home = root.appendingPathComponent("home")
    let bin = root.appendingPathComponent("bin")
    let work = root.appendingPathComponent("work")
    let repo = root.appendingPathComponent("repo")
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let scriptFile = repo.appendingPathComponent("run.sh")
    try "#!/bin/bash\npython -c '1/0'\n".write(to: scriptFile, atomically: true, encoding: .utf8)

    let mockCodex = bin.appendingPathComponent("codex")
    let codexBody = """
    #!/bin/bash
    printf '#!/bin/bash\\npython -c "1/1"\\n' > "\(scriptFile.path)"
    OUT=""
    while [ $# -gt 0 ]; do
      if [ "$1" = "-o" ]; then OUT="$2"; shift 2; else shift; fi
    done
    echo '{"type":"thread.started","thread_id":"t-fixed"}'
    cat > "$OUT" <<'JSON'
    {"verdict":"fixed","rootCause":"division by zero","summary":"changed divisor to 1","filesModified":["run.sh"],"verificationNotes":"bash -n ok"}
    JSON
    """
    try codexBody.write(to: mockCodex, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mockCodex.path)

    let mockSbatch = bin.appendingPathComponent("sbatch")
    try "#!/bin/bash\necho '54321;rorqual'\n".write(to: mockSbatch, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mockSbatch.path)

    let session = DebugSession(
        key: SessionKey(clusterID: UUID(), canonicalScriptPath: scriptFile.path),
        clusterName: "rorqual", clusterUsername: "tester",
        workDir: work.path, editRoot: repo.path,
        phase: .preflightChecking(agent: .codex)
    )
    let cmd = "sbatch --parsable \(ShellQuoting.singleQuote(scriptFile.path))"
    let plan = ResubmitPlan(
        commands: [ResubmitCommand(workDir: work.path, command: cmd, sourceJobIDs: ["100"], taskCount: 1)],
        totalTaskCount: 1,
        requiresManualApproval: false
    )
    let launchScript = RemoteDebugRunner.launchRoundScript(session: session, agent: .codex, round: 1, plan: plan, allowUnsandboxedCodex: false, previousSummary: nil)
    let wrapper = "export HOME=\(ShellQuoting.singleQuote(home.path)); export PATH=\(ShellQuoting.singleQuote(bin.path)):\"$PATH\";\n\(launchScript)"
    let launchRes = await ProcessCommandRunner().run("/bin/bash", ["-c", wrapper], stdin: nil, timeout: 10)
    #expect(launchRes.exitCode == 0)
    let (_, roundDir) = try RemoteDebugRunner.parseLaunchOutput(launchRes.stdout)

    var finalStatus: RemotePollStatus = .missing
    for _ in 0..<50 {
        let pollOut = await ProcessCommandRunner().run("/bin/bash", ["-c", RemoteDebugRunner.pollScript(roundDirsBySessionID: [session.id: roundDir])], stdin: nil, timeout: 5)
        if let parsed = RemoteDebugRunner.parsePollOutput(pollOut.stdout)[session.id], case .fixed = parsed {
            finalStatus = parsed
            break
        }
        try await Task.sleep(for: .milliseconds(100))
    }

    guard case .fixed(let summary, let jobIDs) = finalStatus else {
        Issue.record("Expected fixed status, got \(finalStatus)")
        return
    }
    #expect(jobIDs == ["54321"])
    #expect(summary.verdict == "fixed")
    #expect(summary.rootCause == "division by zero")
    #expect(summary.diffStat?.contains("run.sh") == true)
    #expect((try String(contentsOf: scriptFile, encoding: .utf8)).contains("1/1"))

    let revertScript = RemoteDebugRunner.revertFixScript(remoteRoundDir: roundDir)
    let revertRes = await ProcessCommandRunner().run("/bin/bash", ["-c", revertScript], stdin: nil, timeout: 5)
    #expect(revertRes.exitCode == 0)
    #expect(try String(contentsOf: scriptFile, encoding: .utf8) == "#!/bin/bash\npython -c '1/0'\n")
}

@Test func localBashRunnerHandlesGrokWrapperAndManualBatchApproval() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let home = root.appendingPathComponent("home")
    let bin = root.appendingPathComponent("bin")
    let work = root.appendingPathComponent("work")
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let scriptFile = work.appendingPathComponent("run.sh")
    try "#!/bin/bash\necho broken\n".write(to: scriptFile, atomically: true, encoding: .utf8)
    let sbatchInvokedFlag = root.appendingPathComponent("sbatch.called")

    let mockGrok = bin.appendingPathComponent("grok")
    let grokBody = """
    #!/bin/bash
    echo '#!/bin/bash' > "\(scriptFile.path)"
    echo 'echo fixed' >> "\(scriptFile.path)"
    cat <<'JSON'
    {"text":"{\\"verdict\\":\\"fixed\\",\\"rootCause\\":\\"bad flag\\",\\"summary\\":\\"fixed flag\\",\\"filesModified\\":[\\"run.sh\\"],\\"verificationNotes\\":\\"checked\\"}","stopReason":"end_turn","sessionId":"smon-test","requestId":"req-1"}
    JSON
    """
    try grokBody.write(to: mockGrok, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mockGrok.path)

    let mockSbatch = bin.appendingPathComponent("sbatch")
    let sbatchBody = """
    #!/bin/bash
    touch "\(sbatchInvokedFlag.path)"
    echo '88801'
    """
    try sbatchBody.write(to: mockSbatch, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mockSbatch.path)

    let session = DebugSession(
        key: SessionKey(clusterID: UUID(), canonicalScriptPath: scriptFile.path),
        clusterName: "local", clusterUsername: "tester",
        workDir: work.path, editRoot: work.path,
        phase: .preflightChecking(agent: .grokBuild)
    )
    let plan = ResubmitPlan(
        commands: [ResubmitCommand(workDir: work.path, command: "sbatch --parsable \(ShellQuoting.singleQuote(scriptFile.path))", sourceJobIDs: ["1"], taskCount: 51)],
        totalTaskCount: 51,
        requiresManualApproval: true
    )
    let launchScript = RemoteDebugRunner.launchRoundScript(session: session, agent: .grokBuild, round: 1, plan: plan, allowUnsandboxedCodex: false, previousSummary: nil)
    let wrapper = "export HOME=\(ShellQuoting.singleQuote(home.path)); export PATH=\(ShellQuoting.singleQuote(bin.path)):\"$PATH\";\n\(launchScript)"
    let launchRes = await ProcessCommandRunner().run("/bin/bash", ["-c", wrapper], stdin: nil, timeout: 10)
    #expect(launchRes.exitCode == 0)
    let (_, roundDir) = try RemoteDebugRunner.parseLaunchOutput(launchRes.stdout)

    var approvalStatus: RemotePollStatus = .missing
    for _ in 0..<50 {
        let pollOut = await ProcessCommandRunner().run("/bin/bash", ["-c", RemoteDebugRunner.pollScript(roundDirsBySessionID: [session.id: roundDir])], stdin: nil, timeout: 5)
        if let parsed = RemoteDebugRunner.parsePollOutput(pollOut.stdout)[session.id], case .awaitingBatchApproval = parsed {
            approvalStatus = parsed
            break
        }
        try await Task.sleep(for: .milliseconds(100))
    }

    guard case .awaitingBatchApproval(let summary) = approvalStatus else {
        Issue.record("Expected awaitingBatchApproval, got \(approvalStatus)")
        return
    }
    #expect(summary.agent == .grokBuild)
    #expect(!FileManager.default.fileExists(atPath: sbatchInvokedFlag.path))
    #expect((try String(contentsOf: scriptFile, encoding: .utf8)).contains("echo fixed"))

    let approveWrapper = "export PATH=\(ShellQuoting.singleQuote(bin.path)):\"$PATH\";\n\(RemoteDebugRunner.approveBatchScript(remoteRoundDir: roundDir))"
    let approveRes = await ProcessCommandRunner().run("/bin/bash", ["-c", approveWrapper], stdin: nil, timeout: 5)
    #expect(approveRes.exitCode == 0)
    let newIDs = try RemoteDebugRunner.parseBatchSubmitOutput(approveRes.stdout)
    #expect(newIDs == ["88801"])

    let postPoll = await ProcessCommandRunner().run("/bin/bash", ["-c", RemoteDebugRunner.pollScript(roundDirsBySessionID: [session.id: roundDir])], stdin: nil, timeout: 5)
    let parsedPost = RemoteDebugRunner.parsePollOutput(postPoll.stdout)[session.id]
    guard case .fixed(_, let recordedIDs) = parsedPost else {
        Issue.record("Expected fixed after approveBatchScript, got \(String(describing: parsedPost))")
        return
    }
    #expect(recordedIDs == ["88801"])
}

@Test func localBashRunnerRollsBackOnSbatchFailureAndCancelScript() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let home = root.appendingPathComponent("home")
    let bin = root.appendingPathComponent("bin")
    let work = root.appendingPathComponent("work")
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let scriptFile = work.appendingPathComponent("run.sh")
    try "#!/bin/bash\necho orig\n".write(to: scriptFile, atomically: true, encoding: .utf8)

    // Part 1: sbatch exits non-zero -> round fails and rolls back edits.
    let mockCodex = bin.appendingPathComponent("codex")
    let codexBody = """
    #!/bin/bash
    echo "mutated" > "\(scriptFile.path)"
    OUT=""
    while [ $# -gt 0 ]; do
      if [ "$1" = "-o" ]; then OUT="$2"; shift 2; else shift; fi
    done
    echo '{"type":"thread.started","thread_id":"t-sb-fail"}'
    cat > "$OUT" <<'JSON'
    {"verdict":"fixed","rootCause":"bug","summary":"fixed","filesModified":["run.sh"],"verificationNotes":"ok"}
    JSON
    """
    try codexBody.write(to: mockCodex, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mockCodex.path)

    let mockSbatch = bin.appendingPathComponent("sbatch")
    try "#!/bin/bash\necho 'sbatch: invalid account' >&2\nexit 1\n".write(to: mockSbatch, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mockSbatch.path)

    let session1 = DebugSession(
        key: SessionKey(clusterID: UUID(), canonicalScriptPath: scriptFile.path),
        clusterName: "local", clusterUsername: "tester",
        workDir: work.path, editRoot: work.path,
        phase: .preflightChecking(agent: .codex)
    )
    let plan1 = ResubmitPlan(
        commands: [ResubmitCommand(workDir: work.path, command: "sbatch --parsable \(ShellQuoting.singleQuote(scriptFile.path))", sourceJobIDs: ["1"], taskCount: 1)],
        totalTaskCount: 1,
        requiresManualApproval: false
    )
    let launch1 = RemoteDebugRunner.launchRoundScript(session: session1, agent: .codex, round: 1, plan: plan1, allowUnsandboxedCodex: false, previousSummary: nil)
    let wrap1 = "export HOME=\(ShellQuoting.singleQuote(home.path)); export PATH=\(ShellQuoting.singleQuote(bin.path)):\"$PATH\";\n\(launch1)"
    let res1 = await ProcessCommandRunner().run("/bin/bash", ["-c", wrap1], stdin: nil, timeout: 10)
    let (_, roundDir1) = try RemoteDebugRunner.parseLaunchOutput(res1.stdout)

    var sbatchFailStatus: RemotePollStatus = .missing
    for _ in 0..<50 {
        let pollOut = await ProcessCommandRunner().run("/bin/bash", ["-c", RemoteDebugRunner.pollScript(roundDirsBySessionID: [session1.id: roundDir1])], stdin: nil, timeout: 5)
        if let parsed = RemoteDebugRunner.parsePollOutput(pollOut.stdout)[session1.id], case .failed = parsed {
            sbatchFailStatus = parsed
            break
        }
        try await Task.sleep(for: .milliseconds(100))
    }
    guard case .failed(let errMsg) = sbatchFailStatus else {
        Issue.record("Expected failed status on sbatch error, got \(sbatchFailStatus)")
        return
    }
    #expect(errMsg.lowercased().contains("sbatch"))
    #expect(try String(contentsOf: scriptFile, encoding: .utf8) == "#!/bin/bash\necho orig\n")

    // Part 2: cancelScript cancels running agent and rolls back edits.
    let slowCodex = """
    #!/bin/bash
    echo "mutated-before-cancel" > "\(scriptFile.path)"
    sleep 30
    """
    try slowCodex.write(to: mockCodex, atomically: true, encoding: .utf8)

    let session2 = DebugSession(
        key: SessionKey(clusterID: UUID(), canonicalScriptPath: scriptFile.path),
        clusterName: "local", clusterUsername: "tester",
        workDir: work.path, editRoot: work.path,
        phase: .preflightChecking(agent: .codex)
    )
    let launch2 = RemoteDebugRunner.launchRoundScript(session: session2, agent: .codex, round: 1, plan: plan1, allowUnsandboxedCodex: false, previousSummary: nil)
    let wrap2 = "export HOME=\(ShellQuoting.singleQuote(home.path)); export PATH=\(ShellQuoting.singleQuote(bin.path)):\"$PATH\";\n\(launch2)"
    let res2 = await ProcessCommandRunner().run("/bin/bash", ["-c", wrap2], stdin: nil, timeout: 10)
    let (_, roundDir2) = try RemoteDebugRunner.parseLaunchOutput(res2.stdout)

    // Wait briefly so mockCodex reaches `echo mutated-before-cancel` and `sleep 30`.
    for _ in 0..<30 {
        if (try? String(contentsOf: scriptFile, encoding: .utf8))?.contains("mutated-before-cancel") == true {
            break
        }
        try await Task.sleep(for: .milliseconds(50))
    }

    let cancelRes = await ProcessCommandRunner().run("/bin/bash", ["-c", RemoteDebugRunner.cancelScript(remoteRoundDir: roundDir2)], stdin: nil, timeout: 10)
    #expect(cancelRes.exitCode == 0)

    var cancelStatus: RemotePollStatus = .missing
    for _ in 0..<30 {
        let pollOut = await ProcessCommandRunner().run("/bin/bash", ["-c", RemoteDebugRunner.pollScript(roundDirsBySessionID: [session2.id: roundDir2])], stdin: nil, timeout: 5)
        if let parsed = RemoteDebugRunner.parsePollOutput(pollOut.stdout)[session2.id], case .cancelled = parsed {
            cancelStatus = parsed
            break
        }
        try await Task.sleep(for: .milliseconds(100))
    }
    #expect(cancelStatus == .cancelled)
    #expect(try String(contentsOf: scriptFile, encoding: .utf8) == "#!/bin/bash\necho orig\n")
    let locks = (try? FileManager.default.contentsOfDirectory(atPath: "\(home.path)/.slurm-monitor-agent/workdir-locks")) ?? []
    #expect(locks.isEmpty)
}

@Test func parsesSubmitCommandsAndAllPollStatuses() throws {
    let cmds = [
        ResubmitCommand(workDir: "/scratch/a b", command: "sbatch --parsable '/proj/run.sh' --seed 1", sourceJobIDs: ["10"], taskCount: 1),
        ResubmitCommand(workDir: "/scratch/c", command: "sbatch --parsable --array=2,5 '/proj/run.sh'", sourceJobIDs: ["11_2", "11_5"], taskCount: 2)
    ]
    let submitScript = RemoteDebugRunner.submitCommandsScript(cmds)
    #expect(submitScript.contains("cd '/scratch/a b'"))
    #expect(submitScript.contains("cd '/scratch/c'"))

    let ids = try RemoteDebugRunner.parseBatchSubmitOutput("Banner\n@@BATCH_SUBMIT_START\n1001\n1002;trillium\n@@BATCH_SUBMIT_END\n")
    #expect(ids == ["1001", "1002"])

    let id1 = UUID()
    let id2 = UUID()
    let id3 = UUID()
    let id4 = UUID()
    let id5 = UUID()
    func b64(_ json: String) -> String { Data(json.utf8).base64EncodedString() }

    let pollOutput = """
    Welcome banner
    @@POLL_ITEM \(id1.uuidString)
    STATUS_B64=\(b64(#"{"state":"running","round":1,"agent":"codex"}"#))
    PROGRESS_B64=\(b64("Reading logs"))
    @@POLL_ITEM_END
    @@POLL_ITEM \(id2.uuidString)
    STATUS_B64=\(b64(#"{"state":"cancelled","round":1,"agent":"codex"}"#))
    @@POLL_ITEM_END
    @@POLL_ITEM \(id3.uuidString)
    STATUS_B64=\(b64(#"{"state":"timed_out","round":1,"agent":"codex"}"#))
    @@POLL_ITEM_END
    @@POLL_ITEM \(id4.uuidString)
    MISSING=1
    @@POLL_ITEM_END
    @@POLL_ITEM \(id5.uuidString)
    STATUS_B64=\(b64(#"{"state":"failed","round":1,"agent":"grokBuild","error":"API 500"}"#))
    @@POLL_ITEM_END
    """
    let parsed = RemoteDebugRunner.parsePollOutput(pollOutput)
    #expect(parsed[id1] == .running(progress: "Reading logs"))
    #expect(parsed[id2] == .cancelled)
    #expect(parsed[id3] == .timedOut)
    #expect(parsed[id4] == .missing)
    #expect(parsed[id5] == .failed(error: "API 500"))
}

@Test func localBashPreflightDetectsSandboxBlockAndGrokAuth() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let home = root.appendingPathComponent("home")
    let bin = root.appendingPathComponent("bin")
    let work = root.appendingPathComponent("work")
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    // 1. Codex present + logged in, but `codex sandbox` blocked.
    let mockCodex = bin.appendingPathComponent("codex")
    let codexBody = """
    #!/bin/bash
    if [ "$1" = "login" ]; then exit 0; fi
    if [ "$1" = "sandbox" ] && [ "$2" = "--help" ]; then exit 0; fi
    if [ "$1" = "sandbox" ]; then echo "Landlock disabled in container" >&2; exit 1; fi
    exit 0
    """
    try codexBody.write(to: mockCodex, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mockCodex.path)

    let preCodex = RemoteDebugRunner.preflightScript(agent: .codex, workDir: work.path, allowUnsandboxedCodex: false)
    let envPrefix = "export HOME=\(ShellQuoting.singleQuote(home.path)); export PATH=\(ShellQuoting.singleQuote(bin.path)):\"$PATH\";\n"
    let codexRes = await ProcessCommandRunner().run("/bin/bash", ["-c", envPrefix + preCodex], stdin: nil, timeout: 5)
    let parsedCodex = RemoteDebugRunner.parsePreflight(codexRes.stdout, agent: .codex, clusterName: "trillium")
    guard case .failure(let codexInfo) = parsedCodex else {
        Issue.record("Expected sandbox block failure, got \(parsedCodex)")
        return
    }
    #expect(codexInfo.isSandboxRestriction == true)
    #expect(codexInfo.reason.contains("Landlock"))

    let preCodexUnsandboxed = RemoteDebugRunner.preflightScript(agent: .codex, workDir: work.path, allowUnsandboxedCodex: true)
    let unsandboxedRes = await ProcessCommandRunner().run("/bin/bash", ["-c", envPrefix + preCodexUnsandboxed], stdin: nil, timeout: 5)
    guard case .success = RemoteDebugRunner.parsePreflight(unsandboxedRes.stdout, agent: .codex, clusterName: "trillium") else {
        Issue.record("Expected success when allowUnsandboxedCodex=true")
        return
    }

    // 2. Grok present, missing auth -> failure; with auth.json + `grok models` exit 0 -> success.
    let mockGrok = bin.appendingPathComponent("grok")
    let grokBody = """
    #!/bin/bash
    if [ "$1" = "models" ]; then echo "You are logged in"; exit 0; fi
    exit 1
    """
    try grokBody.write(to: mockGrok, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mockGrok.path)

    let preGrok = RemoteDebugRunner.preflightScript(agent: .grokBuild, workDir: work.path, allowUnsandboxedCodex: false)
    let grokUnauthRes = await ProcessCommandRunner().run("/bin/bash", ["-c", "unset XAI_API_KEY; " + envPrefix + preGrok], stdin: nil, timeout: 5)
    guard case .failure(let grokUnauth) = RemoteDebugRunner.parsePreflight(grokUnauthRes.stdout, agent: .grokBuild, clusterName: "rorqual") else {
        Issue.record("Expected unauthenticated grok failure")
        return
    }
    #expect(grokUnauth.remediation.contains("grok login --device-auth"))

    let grokDir = home.appendingPathComponent(".grok")
    try FileManager.default.createDirectory(at: grokDir, withIntermediateDirectories: true)
    try "{\"token\":\"ok\"}".write(to: grokDir.appendingPathComponent("auth.json"), atomically: true, encoding: .utf8)
    let grokOkRes = await ProcessCommandRunner().run("/bin/bash", ["-c", envPrefix + preGrok], stdin: nil, timeout: 5)
    guard case .success = RemoteDebugRunner.parsePreflight(grokOkRes.stdout, agent: .grokBuild, clusterName: "rorqual") else {
        Issue.record("Expected grok preflight success once auth.json exists")
        return
    }
}

@Test func localBashRunnerMapsRuntimeLandlockErrorEvictsStaleLockAndExcludesWeightsFromTar() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let home = root.appendingPathComponent("home")
    let bin = root.appendingPathComponent("bin")
    let work = root.appendingPathComponent("work")
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let scriptFile = work.appendingPathComponent("run.sh")
    try "#!/bin/bash\necho ok\n".write(to: scriptFile, atomically: true, encoding: .utf8)
    try Data([0xAA, 0xBB]).write(to: work.appendingPathComponent("model.pt"))
    try "old log\n".write(to: work.appendingPathComponent("slurm-55.out"), atomically: true, encoding: .utf8)

    // Pre-create a stale lock file with a guaranteed-dead PID inside workdir-locks.
    let locksRoot = home.appendingPathComponent(".slurm-monitor-agent/workdir-locks")
    let session = DebugSession(
        key: SessionKey(clusterID: UUID(), canonicalScriptPath: scriptFile.path),
        clusterName: "trillium", clusterUsername: "tester",
        workDir: work.path, editRoot: work.path,
        phase: .preflightChecking(agent: .codex)
    )
    let plan = ResubmitPlan(commands: [], totalTaskCount: 1, requiresManualApproval: false)
    let launchScript = RemoteDebugRunner.launchRoundScript(session: session, agent: .codex, round: 1, plan: plan, allowUnsandboxedCodex: false, previousSummary: nil)

    // Verify lock deduplication when editRoot == workDir (only 1 lock entry in LOCK_NAMES).
    let lockLine = launchScript.split(separator: "\n").first(where: { $0.contains("LOCK_NAMES=(") })
    let lockMatchCount = lockLine?.components(separatedBy: ".lock").count ?? 0
    #expect(lockMatchCount == 2) // 1 occurrence -> 2 components

    // Extract lock name and pre-populate stale PID lock dir.
    let lockSubpath = lockLine.flatMap { line -> String? in
        guard let start = line.range(of: "workdir-locks/"),
              let end = line.range(of: ".lock") else { return nil }
        return String(line[start.lowerBound..<end.upperBound])
    }
    let staleLockDir = home.appendingPathComponent(".slurm-monitor-agent/\(try #require(lockSubpath))")
    try FileManager.default.createDirectory(at: staleLockDir, withIntermediateDirectories: true)
    try "999999\n".write(to: staleLockDir.appendingPathComponent("pid"), atomically: true, encoding: .utf8)

    // Mock codex crashes with runtime Landlock error.
    let mockCodex = bin.appendingPathComponent("codex")
    try "#!/bin/bash\necho 'Fatal: Landlock sandbox failed (Operation not permitted)' >&2\nexit 1\n".write(to: mockCodex, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mockCodex.path)

    let wrapper = "export HOME=\(ShellQuoting.singleQuote(home.path)); export PATH=\(ShellQuoting.singleQuote(bin.path)):\"$PATH\";\n\(launchScript)"
    let launchRes = await ProcessCommandRunner().run("/bin/bash", ["-c", wrapper], stdin: nil, timeout: 10)
    #expect(launchRes.exitCode == 0)
    let (_, roundDir) = try RemoteDebugRunner.parseLaunchOutput(launchRes.stdout)

    var finalStatus: RemotePollStatus = .missing
    for _ in 0..<50 {
        let pollOut = await ProcessCommandRunner().run("/bin/bash", ["-c", RemoteDebugRunner.pollScript(roundDirsBySessionID: [session.id: roundDir])], stdin: nil, timeout: 5)
        if let parsed = RemoteDebugRunner.parsePollOutput(pollOut.stdout)[session.id], case .failed = parsed {
            finalStatus = parsed
            break
        }
        try await Task.sleep(for: .milliseconds(100))
    }

    guard case .failed(let error) = finalStatus else {
        Issue.record("Expected failed sandbox status, got \(finalStatus)")
        return
    }
    #expect(error.contains("sandbox"))
    #expect(error.contains("Settings"))
    #expect(FileManager.default.fileExists(atPath: work.appendingPathComponent("model.pt").path))
    #expect(FileManager.default.fileExists(atPath: work.appendingPathComponent("slurm-55.out").path))

    // Confirm pre-tree.tar.gz excluded model.pt and slurm-55.out while including run.sh.
    let tarList = await ProcessCommandRunner().run("/usr/bin/tar", ["-tzf", "\(roundDir)/backup/pre-tree.tar.gz"], stdin: nil, timeout: 5)
    #expect(tarList.exitCode == 0)
    #expect(tarList.stdout.contains("run.sh"))
    #expect(!tarList.stdout.contains("model.pt"))
    #expect(!tarList.stdout.contains("slurm-55.out"))

    let locks = (try? FileManager.default.contentsOfDirectory(atPath: locksRoot.path)) ?? []
    #expect(locks.isEmpty)
}

@Test func pollScriptHandlesMultiSessionEmptyRoundDirWithZeroStderrWarnings() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let emptyRoundDir = root.appendingPathComponent("empty-round")
    let validRoundDir = root.appendingPathComponent("valid-round")
    try FileManager.default.createDirectory(at: emptyRoundDir, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: validRoundDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    // Valid round has status.json; empty round directory exists without runner.pid or status.json.
    let validStatus = #"{"state":"cancelled","round":1,"agent":"codex"}"#
    try validStatus.write(to: validRoundDir.appendingPathComponent("status.json"), atomically: true, encoding: .utf8)

    let missingID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
    let validID = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
    let script = RemoteDebugRunner.pollScript(roundDirsBySessionID: [
        missingID: emptyRoundDir.path,
        validID: validRoundDir.path
    ])

    let result = await ProcessCommandRunner().run("/bin/bash", ["-c", script], stdin: nil, timeout: 5)
    #expect(result.exitCode == 0)
    #expect(result.stderr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

    let itemEndCount = result.stdout.components(separatedBy: "@@POLL_ITEM_END").count - 1
    #expect(itemEndCount == 2)

    let parsed = RemoteDebugRunner.parsePollOutput(result.stdout)
    #expect(parsed[missingID] == .missing)
    #expect(parsed[validID] == .cancelled)
}

@Test func parsePollOutputOmitsTruncatedUnclosedPollItemAtEOF() {
    let id1 = UUID()
    let id2 = UUID()
    let id3 = UUID()
    let status1 = Data(#"{"state":"running","round":1,"agent":"codex"}"#.utf8).base64EncodedString()

    // Truncated mid-stream right after @@POLL_ITEM <id2> (before STATUS_B64 and @@POLL_ITEM_END).
    let truncatedHeaderOnly = """
    @@POLL_ITEM \(id1.uuidString)
    STATUS_B64=\(status1)
    @@POLL_ITEM_END
    @@POLL_ITEM \(id2.uuidString)
    """
    let parsed1 = RemoteDebugRunner.parsePollOutput(truncatedHeaderOnly)
    #expect(parsed1[id1] == .running(progress: nil))
    #expect(parsed1[id2] == nil)

    // Truncated after partial STATUS_B64 without @@POLL_ITEM_END.
    let truncatedMidPayload = """
    @@POLL_ITEM \(id1.uuidString)
    STATUS_B64=\(status1)
    @@POLL_ITEM_END
    @@POLL_ITEM \(id3.uuidString)
    STATUS_B64=eyJzdGF0ZSI6
    """
    let parsed2 = RemoteDebugRunner.parsePollOutput(truncatedMidPayload)
    #expect(parsed2[id1] == .running(progress: nil))
    #expect(parsed2[id3] == nil)
}

@Test func pollScriptTreatsForeignLoginNodeAsRunningWithinGraceAndFailsPastGrace() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let roundDir = root.appendingPathComponent("foreign-round")
    try FileManager.default.createDirectory(at: roundDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let sessionID = UUID()
    let statusFile = roundDir.appendingPathComponent("status.json")
    let pidFile = roundDir.appendingPathComponent("runner.pid")
    let hostFile = roundDir.appendingPathComponent("runner.host")
    let heartbeatFile = roundDir.appendingPathComponent("heartbeat")

    try #"{"state":"running","round":1,"agent":"codex"}"#.write(to: statusFile, atomically: true, encoding: .utf8)
    try "999999\n".write(to: pidFile, atomically: true, encoding: .utf8)
    try "other-login-node\n".write(to: hostFile, atomically: true, encoding: .utf8)
    try "".write(to: heartbeatFile, atomically: true, encoding: .utf8)

    let pollScript = RemoteDebugRunner.pollScript(roundDirsBySessionID: [sessionID: roundDir.path])
    let freshResult = await ProcessCommandRunner().run("/bin/bash", ["-c", pollScript], stdin: nil, timeout: 5)
    #expect(freshResult.exitCode == 0)
    #expect(freshResult.stderr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    let freshParsed = RemoteDebugRunner.parsePollOutput(freshResult.stdout)
    #expect(freshParsed[sessionID] == .running(progress: nil))

    // Backdate mtimes past 900s + 180s = 1,080s grace -> must synthesize unexpected exit failure.
    let staleDate = Date().addingTimeInterval(-1_200)
    for file in [statusFile, pidFile, heartbeatFile] {
        try FileManager.default.setAttributes([.modificationDate: staleDate], ofItemAtPath: file.path)
    }
    let staleResult = await ProcessCommandRunner().run("/bin/bash", ["-c", pollScript], stdin: nil, timeout: 5)
    #expect(staleResult.exitCode == 0)
    let staleParsed = RemoteDebugRunner.parsePollOutput(staleResult.stdout)
    #expect(staleParsed[sessionID] == .failed(error: "Detached runner process exited unexpectedly"))
}

@Test func acquireLocksPreservesActiveForeignHostLockAndEvictsStaleForeignLock() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let home = root.appendingPathComponent("home")
    let bin = root.appendingPathComponent("bin")
    let work = root.appendingPathComponent("work")
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let scriptFile = work.appendingPathComponent("run.sh")
    try "#!/bin/bash\necho ok\n".write(to: scriptFile, atomically: true, encoding: .utf8)
    let invokedMarker = root.appendingPathComponent("codex-invoked")

    let mockCodex = bin.appendingPathComponent("codex")
    let codexBody = """
    #!/bin/bash
    touch "\(invokedMarker.path)"
    OUT=""
    while [ $# -gt 0 ]; do
      if [ "$1" = "-o" ]; then OUT="$2"; shift 2; else shift; fi
    done
    echo '{"type":"thread.started","thread_id":"t-lock"}'
    cat > "$OUT" <<'JSON'
    {"verdict":"fixed","rootCause":"fixed","summary":"ok","filesModified":[],"verificationNotes":"ok"}
    JSON
    """
    try codexBody.write(to: mockCodex, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mockCodex.path)

    let session = DebugSession(
        key: SessionKey(clusterID: UUID(), canonicalScriptPath: scriptFile.path),
        clusterName: "rorqual",
        clusterUsername: "tester",
        workDir: work.path,
        editRoot: work.path,
        phase: .preflightChecking(agent: .codex)
    )
    let plan = ResubmitPlan(commands: [], totalTaskCount: 1, requiresManualApproval: false)
    let launchScript = RemoteDebugRunner.launchRoundScript(
        session: session,
        agent: .codex,
        round: 1,
        plan: plan,
        allowUnsandboxedCodex: false,
        previousSummary: nil
    )

    let lockLine = try #require(launchScript.split(separator: "\n").first(where: { $0.contains("LOCK_NAMES=(") }))
    let start = try #require(lockLine.range(of: "workdir-locks/"))
    let end = try #require(lockLine.range(of: ".lock"))
    let lockSubpath = String(lockLine[start.lowerBound..<end.upperBound])
    let lockDir = home.appendingPathComponent(".slurm-monitor-agent/\(lockSubpath)")
    try FileManager.default.createDirectory(at: lockDir, withIntermediateDirectories: true)
    try "999999\n".write(to: lockDir.appendingPathComponent("pid"), atomically: true, encoding: .utf8)
    try "other-login-node\n".write(to: lockDir.appendingPathComponent("host"), atomically: true, encoding: .utf8)
    try "".write(to: lockDir.appendingPathComponent("heartbeat"), atomically: true, encoding: .utf8)

    let wrapper = "export HOME=\(ShellQuoting.singleQuote(home.path)); export PATH=\(ShellQuoting.singleQuote(bin.path)):\"$PATH\";\n\(launchScript)"
    let launchRes = await ProcessCommandRunner().run("/bin/bash", ["-c", wrapper], stdin: nil, timeout: 10)
    #expect(launchRes.exitCode == 0)
    let (_, roundDir) = try RemoteDebugRunner.parseLaunchOutput(launchRes.stdout)

    // Foreign lock with fresh heartbeat must NOT be evicted even though PID 999999 is absent locally.
    try await Task.sleep(for: .milliseconds(450))
    #expect(FileManager.default.fileExists(atPath: lockDir.path))
    #expect(!FileManager.default.fileExists(atPath: invokedMarker.path))

    // Once foreign lock releases, runner acquires lock and finishes round 1.
    try FileManager.default.removeItem(at: lockDir)

    var finalStatus: RemotePollStatus = .missing
    for _ in 0..<50 {
        let pollOut = await ProcessCommandRunner().run("/bin/bash", ["-c", RemoteDebugRunner.pollScript(roundDirsBySessionID: [session.id: roundDir])], stdin: nil, timeout: 5)
        if let parsed = RemoteDebugRunner.parsePollOutput(pollOut.stdout)[session.id], case .fixed = parsed {
            finalStatus = parsed
            break
        }
        try await Task.sleep(for: .milliseconds(100))
    }
    guard case .fixed = finalStatus else {
        Issue.record("Expected .fixed after releasing foreign lock, got \(finalStatus)")
        return
    }
    #expect(FileManager.default.fileExists(atPath: invokedMarker.path))
    #expect(FileManager.default.fileExists(atPath: "\(roundDir)/runner.host"))

    // Now test a stale foreign lock (> 1,080s) IS evicted immediately on Round 2.
    try FileManager.default.createDirectory(at: lockDir, withIntermediateDirectories: true)
    let pidFile = lockDir.appendingPathComponent("pid")
    let hostFile = lockDir.appendingPathComponent("host")
    let hbFile = lockDir.appendingPathComponent("heartbeat")
    try "999999\n".write(to: pidFile, atomically: true, encoding: .utf8)
    try "other-login-node\n".write(to: hostFile, atomically: true, encoding: .utf8)
    try "".write(to: hbFile, atomically: true, encoding: .utf8)
    let staleDate = Date().addingTimeInterval(-1_200)
    for item in [pidFile, hostFile, hbFile, lockDir] {
        try FileManager.default.setAttributes([.modificationDate: staleDate], ofItemAtPath: item.path)
    }

    let round2Launch = RemoteDebugRunner.launchRoundScript(
        session: session,
        agent: .codex,
        round: 2,
        plan: plan,
        allowUnsandboxedCodex: false,
        previousSummary: nil
    )
    let r2Res = await ProcessCommandRunner().run("/bin/bash", ["-c", "export HOME=\(ShellQuoting.singleQuote(home.path)); export PATH=\(ShellQuoting.singleQuote(bin.path)):\"$PATH\";\n\(round2Launch)"], stdin: nil, timeout: 10)
    #expect(r2Res.exitCode == 0)
    let (_, r2Dir) = try RemoteDebugRunner.parseLaunchOutput(r2Res.stdout)
    var r2Status: RemotePollStatus = .missing
    for _ in 0..<50 {
        let pollOut = await ProcessCommandRunner().run("/bin/bash", ["-c", RemoteDebugRunner.pollScript(roundDirsBySessionID: [session.id: r2Dir])], stdin: nil, timeout: 5)
        if let parsed = RemoteDebugRunner.parsePollOutput(pollOut.stdout)[session.id], case .fixed = parsed {
            r2Status = parsed
            break
        }
        try await Task.sleep(for: .milliseconds(100))
    }
    guard case .fixed = r2Status else {
        Issue.record("Expected stale foreign lock eviction and .fixed, got \(r2Status)")
        return
    }
}

@Test func crossAgentGrokThenCodexDoesNotPassGrokIDToCodexResumeAndRollbackPreservesAttemptedPatch() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let home = root.appendingPathComponent("home")
    let bin = root.appendingPathComponent("bin")
    let work = root.appendingPathComponent("work")
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let scriptFile = work.appendingPathComponent("run.sh")
    try "#!/bin/bash\necho original\n".write(to: scriptFile, atomically: true, encoding: .utf8)

    let codexArgsLog = root.appendingPathComponent("codex-args.txt")
    let mockGrok = bin.appendingPathComponent("grok")
    let grokBody = """
    #!/bin/bash
    echo '{"sessionId":"smon-grok-r1","verdict":"fixed","rootCause":"r1","summary":"ok","filesModified":["run.sh"],"verificationNotes":"ok"}'
    """
    try grokBody.write(to: mockGrok, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mockGrok.path)

    let mockCodex = bin.appendingPathComponent("codex")
    let codexBody = """
    #!/bin/bash
    printf '%s\n' "$*" >> "\(codexArgsLog.path)"
    echo "mutated by codex" > "\(scriptFile.path)"
    OUT=""
    while [ $# -gt 0 ]; do
      if [ "$1" = "-o" ]; then OUT="$2"; shift 2; else shift; fi
    done
    echo '{"type":"thread.started","thread_id":"thread-codex-r2"}'
    cat > "$OUT" <<'JSON'
    {"verdict":"unfixable","rootCause":"cannot fix","summary":"rolled back","filesModified":["run.sh"],"verificationNotes":"checked"}
    JSON
    """
    try codexBody.write(to: mockCodex, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mockCodex.path)

    let session = DebugSession(
        key: SessionKey(clusterID: UUID(), canonicalScriptPath: scriptFile.path),
        clusterName: "rorqual",
        clusterUsername: "tester",
        workDir: work.path,
        editRoot: work.path,
        phase: .preflightChecking(agent: .grokBuild)
    )
    let plan = ResubmitPlan(commands: [], totalTaskCount: 1, requiresManualApproval: false)
    let envPrefix = "export HOME=\(ShellQuoting.singleQuote(home.path)); export PATH=\(ShellQuoting.singleQuote(bin.path)):\"$PATH\";\n"

    // 1. Round 1 runs Grok -> stores agentSessionIds["grokBuild"] = "smon-grok-r1" in session.json.
    let r1Launch = RemoteDebugRunner.launchRoundScript(session: session, agent: .grokBuild, round: 1, plan: plan, allowUnsandboxedCodex: false, previousSummary: nil)
    let r1Res = await ProcessCommandRunner().run("/bin/bash", ["-c", envPrefix + r1Launch], stdin: nil, timeout: 10)
    #expect(r1Res.exitCode == 0)
    let (_, r1Dir) = try RemoteDebugRunner.parseLaunchOutput(r1Res.stdout)
    var r1Done = false
    for _ in 0..<50 {
        let p = await ProcessCommandRunner().run("/bin/bash", ["-c", RemoteDebugRunner.pollScript(roundDirsBySessionID: [session.id: r1Dir])], stdin: nil, timeout: 5)
        if let st = RemoteDebugRunner.parsePollOutput(p.stdout)[session.id], case .fixed = st {
            r1Done = true
            break
        }
        try await Task.sleep(for: .milliseconds(100))
    }
    #expect(r1Done)

    // 2. Round 2 launches Codex with Grok's legacy session ID cleared via agentSessionIDsByAgent -> must NOT resume smon-grok-r1.
    var r2Session = session
    r2Session.currentRound = 2
    r2Session.agentSessionID = "smon-grok-r1"
    r2Session.agentSessionIDsByAgent = [.grokBuild: "smon-grok-r1"]
    let r2Launch = RemoteDebugRunner.launchRoundScript(session: r2Session, agent: .codex, round: 2, plan: plan, allowUnsandboxedCodex: false, previousSummary: nil)
    let r2Res = await ProcessCommandRunner().run("/bin/bash", ["-c", envPrefix + r2Launch], stdin: nil, timeout: 10)
    #expect(r2Res.exitCode == 0)
    let (_, r2Dir) = try RemoteDebugRunner.parseLaunchOutput(r2Res.stdout)

    var r2Done = false
    for _ in 0..<50 {
        let p = await ProcessCommandRunner().run("/bin/bash", ["-c", RemoteDebugRunner.pollScript(roundDirsBySessionID: [session.id: r2Dir])], stdin: nil, timeout: 5)
        if let st = RemoteDebugRunner.parsePollOutput(p.stdout)[session.id], case .unfixable = st {
            r2Done = true
            break
        }
        try await Task.sleep(for: .milliseconds(100))
    }
    #expect(r2Done)

    let codexArgs = try String(contentsOf: codexArgsLog, encoding: .utf8)
    #expect(!codexArgs.contains("resume"))
    #expect(!codexArgs.contains("smon-grok-r1"))

    // 3. Verify rollback wrote non-empty attempted.patch and a subsequent rollback call preserves it.
    let attemptedPatchPath = "\(r2Dir)/attempted.patch"
    let firstPatch = try String(contentsOfFile: attemptedPatchPath, encoding: .utf8)
    #expect(firstPatch.contains("mutated by codex"))

    let secondRollback = "python3 \(ShellQuoting.singleQuote("\(r2Dir)/helper.py")) rollback \(ShellQuoting.singleQuote(r2Dir)) \(ShellQuoting.singleQuote(scriptFile.path))"
    let rbRes = await ProcessCommandRunner().run("/bin/bash", ["-c", secondRollback], stdin: nil, timeout: 5)
    #expect(rbRes.exitCode == 0)
    let preservedPatch = try String(contentsOfFile: attemptedPatchPath, encoding: .utf8)
    #expect(preservedPatch == firstPatch)
}


@Test func parsesRemoteTestEmailOutputMarkers() {
    #expect(RemoteDebugRunner.parseRemoteTestEmailOutput("Motd banner\n@@EMAIL_OK\n").failureValue == nil)
    #expect(
        RemoteDebugRunner.parseRemoteTestEmailOutput("@@EMAIL_ERR [Errno 110] Connection timed out\n").failureValue
            == .commandFailed("[Errno 110] Connection timed out")
    )
    #expect(
        RemoteDebugRunner.parseRemoteTestEmailOutput("@@EMAIL_ERR\n").failureValue
            == .commandFailed("Remote SMTP delivery failed")
    )
    #expect(
        RemoteDebugRunner.parseRemoteTestEmailOutput("").failureValue
            == .commandFailed("No remote email response received.")
    )
}

@Test func localBashRunnerSendsSummaryViaRemoteSMTPSupportsTestEmailAndDeletesMailSecrets() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("RemoteSMTP-\(UUID().uuidString)")
    let home = root.appendingPathComponent("home")
    let bin = root.appendingPathComponent("bin")
    let work = root.appendingPathComponent("work")
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    // Generate ephemeral self-signed cert with SAN=IP:127.0.0.1 for strict STARTTLS verification.
    let certPath = root.appendingPathComponent("cert.pem").path
    let keyPath = root.appendingPathComponent("key.pem").path
    let certRes = await ProcessCommandRunner().run(
        "/usr/bin/openssl",
        [
            "req", "-x509", "-newkey", "rsa:2048",
            "-keyout", keyPath, "-out", certPath,
            "-days", "1", "-nodes",
            "-subj", "/CN=127.0.0.1",
            "-addext", "subjectAltName=IP:127.0.0.1"
        ],
        stdin: nil,
        timeout: 10
    )
    #expect(certRes.exitCode == 0)

    // Start local Python STARTTLS mock SMTP server recording all received RFC5322 bodies.
    let portFile = root.appendingPathComponent("smtp.port")
    let receivedDir = root.appendingPathComponent("received")
    try FileManager.default.createDirectory(at: receivedDir, withIntermediateDirectories: true)
    let mockServerScript = root.appendingPathComponent("mock_smtp.py")
    let stopFile = root.appendingPathComponent("smtp.stop")
    let serverPy = """
    import os, socket, ssl, sys, threading, time

    def main():
        ppid = os.getppid()
        def watch_parent():
            while True:
                time.sleep(0.5)
                if os.getppid() != ppid:
                    os._exit(0)
        threading.Thread(target=watch_parent, daemon=True).start()

        cert_file, key_file, port_file, out_dir, stop_file = sys.argv[1:6]
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        ctx.load_cert_chain(certfile=cert_file, keyfile=key_file)

        srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        srv.bind(("127.0.0.1", 0))
        srv.listen(16)
        srv.settimeout(0.2)
        port = srv.getsockname()[1]
        with open(port_file, "w") as f:
            f.write(str(port))

        msg_idx = 0

        def handle_conn(conn):
            nonlocal msg_idx
            try:
                conn.settimeout(10)
                conn.sendall(b"220 127.0.0.1 ESMTP Mock\\r\\n")
                buf = b""
                in_data = False

                def read_line():
                    nonlocal buf
                    while b"\\n" not in buf:
                        chunk = conn.recv(4096)
                        if not chunk:
                            return None
                        buf += chunk
                    line, buf = buf.split(b"\\n", 1)
                    return line.rstrip(b"\\r")

                while True:
                    if in_data:
                        while b"\\r\\n.\\r\\n" not in buf:
                            chunk = conn.recv(4096)
                            if not chunk:
                                break
                            buf += chunk
                        body_bytes, _, buf = buf.partition(b"\\r\\n.\\r\\n")
                        msg_idx += 1
                        with open(os.path.join(out_dir, f"msg_{msg_idx}.eml"), "wb") as out_f:
                            out_f.write(body_bytes)
                        in_data = False
                        conn.sendall(b"250 2.0.0 Ok: queued\\r\\n")
                        continue

                    raw_line = read_line()
                    if raw_line is None:
                        break
                    cmd = raw_line.decode("utf-8", errors="replace")
                    upper = cmd.upper()
                    if upper.startswith("EHLO") or upper.startswith("HELO"):
                        conn.sendall(b"250-127.0.0.1\\r\\n250-STARTTLS\\r\\n250 AUTH PLAIN LOGIN\\r\\n")
                    elif upper == "STARTTLS":
                        conn.sendall(b"220 2.0.0 Ready to start TLS\\r\\n")
                        conn = ctx.wrap_socket(conn, server_side=True)
                        buf = b""
                    elif upper.startswith("AUTH PLAIN"):
                        if len(cmd.split()) >= 3:
                            conn.sendall(b"235 2.7.0 Authentication successful\\r\\n")
                        else:
                            conn.sendall(b"334 \\r\\n")
                            _ = read_line()
                            conn.sendall(b"235 2.7.0 Authentication successful\\r\\n")
                    elif upper.startswith("AUTH LOGIN"):
                        conn.sendall(b"334 VXNlcm5hbWU6\\r\\n")
                        _ = read_line()
                        conn.sendall(b"334 UGFzc3dvcmQ6\\r\\n")
                        _ = read_line()
                        conn.sendall(b"235 2.7.0 Authentication successful\\r\\n")
                    elif upper.startswith("MAIL FROM:") or upper.startswith("RCPT TO:"):
                        conn.sendall(b"250 2.1.0 Ok\\r\\n")
                    elif upper == "DATA":
                        conn.sendall(b"354 End data with <CR><LF>.<CR><LF>\\r\\n")
                        in_data = True
                    elif upper == "QUIT":
                        conn.sendall(b"221 2.0.0 Bye\\r\\n")
                        break
                    else:
                        conn.sendall(b"250 Ok\\r\\n")
            except Exception:
                pass
            finally:
                try:
                    conn.close()
                except Exception:
                    pass

        while os.path.isdir(out_dir) and not os.path.exists(stop_file):
            try:
                conn, _ = srv.accept()
            except socket.timeout:
                continue
            handle_conn(conn)
        srv.close()

    if __name__ == "__main__":
        main()
    """
    try serverPy.write(to: mockServerScript, atomically: true, encoding: .utf8)

    let serverProcess = Process()
    serverProcess.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    serverProcess.arguments = [
        "python3", mockServerScript.path, certPath, keyPath, portFile.path, receivedDir.path, stopFile.path
    ]
    serverProcess.standardOutput = FileHandle.nullDevice
    serverProcess.standardError = FileHandle.nullDevice
    serverProcess.standardInput = FileHandle.nullDevice
    let serverExited = DispatchSemaphore(value: 0)
    serverProcess.terminationHandler = { _ in serverExited.signal() }
    try serverProcess.run()
    func stopServer() {
        try? Data().write(to: stopFile)
        _ = serverExited.wait(timeout: .now() + .seconds(2))
    }
    defer { stopServer() }

    var smtpPort: Int?
    for _ in 0..<50 {
        if let raw = try? String(contentsOf: portFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
           let parsed = Int(raw) {
            smtpPort = parsed
            break
        }
        try await Task.sleep(for: .milliseconds(50))
    }
    let resolvedPort = try #require(smtpPort)

    let mailConfig = RemoteSMTPDeliveryConfig(
        recipient: "user@example.com",
        sender: "sender@example.com",
        host: "127.0.0.1",
        port: resolvedPort,
        security: .startTLS,
        username: "sender@example.com",
        password: "super-secret-smtp-password"
    )

    // 1. Test remoteTestEmailScript end-to-end against STARTTLS mock server.
    let testScript = RemoteDebugRunner.remoteTestEmailScript(
        config: mailConfig,
        subject: "[Slurm Monitor] Test notification email",
        body: "Remote cluster STARTTLS smoke check"
    )
    let testWrapper = "export SSL_CERT_FILE=\(ShellQuoting.singleQuote(certPath));\n\(testScript)"
    let testRes = await ProcessCommandRunner().run("/bin/bash", ["-c", testWrapper], stdin: nil, timeout: 10)
    #expect(testRes.exitCode == 0)
    #expect(RemoteDebugRunner.parseRemoteTestEmailOutput(testRes.stdout).failureValue == nil)

    // 2. Test runner.sh fixed + sbatch delivery via smtplib, status.json emailSent=true, no secret in prompt.txt, and mail.json cleanup.
    let scriptFile = work.appendingPathComponent("run.sh")
    try "#!/bin/bash\npython -c '1/0'\n".write(to: scriptFile, atomically: true, encoding: .utf8)

    let mockCodex = bin.appendingPathComponent("codex")
    let codexBody = """
    #!/bin/bash
    if [ "${MOCK_MODE:-fixed}" = "sleep" ]; then
      sleep 10
      exit 0
    fi
    if [ "${MOCK_MODE:-fixed}" = "unfixable" ]; then
      OUT=""
      while [ $# -gt 0 ]; do
        if [ "$1" = "-o" ]; then OUT="$2"; shift 2; else shift; fi
      done
      echo '{"type":"thread.started","thread_id":"t-unfixable"}'
      cat > "$OUT" <<'JSON'
    {"verdict":"unfixable","rootCause":"missing checkpoint","summary":"cannot synthesize","filesModified":[],"verificationNotes":"checked"}
    JSON
      exit 0
    fi
    printf '#!/bin/bash\\npython -c "1/1"\\n' > "\(scriptFile.path)"
    OUT=""
    while [ $# -gt 0 ]; do
      if [ "$1" = "-o" ]; then OUT="$2"; shift 2; else shift; fi
    done
    echo '{"type":"thread.started","thread_id":"t-smtp"}'
    cat > "$OUT" <<'JSON'
    {"verdict":"fixed","rootCause":"division by zero","summary":"fixed denominator","filesModified":["run.sh"],"verificationNotes":"bash -n ok"}
    JSON
    """
    try codexBody.write(to: mockCodex, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mockCodex.path)

    let mockSbatch = bin.appendingPathComponent("sbatch")
    try "#!/bin/bash\necho '54321;rorqual'\n".write(to: mockSbatch, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mockSbatch.path)

    let session = DebugSession(
        key: SessionKey(clusterID: UUID(), canonicalScriptPath: scriptFile.path),
        clusterName: "rorqual",
        clusterUsername: "tester",
        workDir: work.path,
        editRoot: work.path,
        phase: .preflightChecking(agent: .codex),
        attachedTasks: [
            FailedTaskSpec(
                jobID: "100",
                jobName: "train",
                rawState: "FAILED",
                exitCode: "1:0",
                workDir: work.path,
                canonicalScriptPath: scriptFile.path,
                editRoot: work.path
            )
        ]
    )
    let cmd = "sbatch --parsable \(ShellQuoting.singleQuote(scriptFile.path))"
    let plan = ResubmitPlan(
        commands: [ResubmitCommand(workDir: work.path, command: cmd, sourceJobIDs: ["100"], taskCount: 1)],
        totalTaskCount: 1,
        requiresManualApproval: false
    )
    let launchScript = RemoteDebugRunner.launchRoundScript(
        session: session,
        agent: .codex,
        round: 1,
        plan: plan,
        allowUnsandboxedCodex: false,
        previousSummary: nil,
        mailConfig: mailConfig
    )
    let envPrefix = "export HOME=\(ShellQuoting.singleQuote(home.path)); export PATH=\(ShellQuoting.singleQuote(bin.path)):\"$PATH\"; export SSL_CERT_FILE=\(ShellQuoting.singleQuote(certPath));\n"
    let launchRes = await ProcessCommandRunner().run("/bin/bash", ["-c", envPrefix + launchScript], stdin: nil, timeout: 10)
    #expect(launchRes.exitCode == 0)
    let (_, r1Dir) = try RemoteDebugRunner.parseLaunchOutput(launchRes.stdout)

    var r1Fixed = false
    for _ in 0..<60 {
        let p = await ProcessCommandRunner().run("/bin/bash", ["-c", RemoteDebugRunner.pollScript(roundDirsBySessionID: [session.id: r1Dir])], stdin: nil, timeout: 5)
        if let st = RemoteDebugRunner.parsePollOutput(p.stdout)[session.id], case .fixed = st {
            r1Fixed = true
            break
        }
        try await Task.sleep(for: .milliseconds(100))
    }
    #expect(r1Fixed)

    // Verify mail.json deleted, prompt.txt contains no password, status.json marks emailSent=true, and mock SMTP server got summary.
    #expect(!FileManager.default.fileExists(atPath: "\(r1Dir)/mail.json"))
    let promptText = try String(contentsOfFile: "\(r1Dir)/prompt.txt", encoding: .utf8)
    #expect(!promptText.contains("super-secret-smtp-password"))

    let statusData = try Data(contentsOf: URL(fileURLWithPath: "\(r1Dir)/status.json"))
    let statusObj = try #require(try JSONSerialization.jsonObject(with: statusData) as? [String: Any])
    #expect(statusObj["emailSent"] as? Bool == true)
    #expect((statusObj["emailSentAt"] as? String)?.isEmpty == false)

    let emlFiles = try FileManager.default.contentsOfDirectory(atPath: receivedDir.path).sorted()
    guard emlFiles.count == 2 else {
        Issue.record("Expected 2 emails, got \(emlFiles.count)")
        return
    }
    let summaryEml = try String(contentsOf: receivedDir.appendingPathComponent(emlFiles[1]), encoding: .utf8)
    #expect(summaryEml.contains("To: user@example.com"))
    #expect(summaryEml.contains("From: sender@example.com"))
    #expect(summaryEml.contains("division by zero"))
    #expect(summaryEml.contains("54321"))
    #expect(summaryEml.contains("Diff Stat:"))

    // 3. Verify mail.json is deleted on unfixable too.
    let unfixableLaunch = RemoteDebugRunner.launchRoundScript(
        session: session,
        agent: .codex,
        round: 2,
        plan: plan,
        allowUnsandboxedCodex: false,
        previousSummary: nil,
        mailConfig: mailConfig
    )
    let r2Res = await ProcessCommandRunner().run(
        "/bin/bash",
        ["-c", envPrefix + "export MOCK_MODE=unfixable;\n" + unfixableLaunch],
        stdin: nil,
        timeout: 10
    )
    #expect(r2Res.exitCode == 0)
    let (_, r2Dir) = try RemoteDebugRunner.parseLaunchOutput(r2Res.stdout)
    var r2Done = false
    for _ in 0..<60 {
        let p = await ProcessCommandRunner().run("/bin/bash", ["-c", RemoteDebugRunner.pollScript(roundDirsBySessionID: [session.id: r2Dir])], stdin: nil, timeout: 5)
        if let st = RemoteDebugRunner.parsePollOutput(p.stdout)[session.id], case .unfixable = st {
            r2Done = true
            break
        }
        try await Task.sleep(for: .milliseconds(100))
    }
    #expect(r2Done)
    #expect(!FileManager.default.fileExists(atPath: "\(r2Dir)/mail.json"))
    let emlAfterR2 = try FileManager.default.contentsOfDirectory(atPath: receivedDir.path).sorted()
    #expect(emlAfterR2.count == 3)

    // 4. Verify cancelScript removes mail.json and sends zero email.
    let sleepLaunch = RemoteDebugRunner.launchRoundScript(
        session: session,
        agent: .codex,
        round: 3,
        plan: plan,
        allowUnsandboxedCodex: false,
        previousSummary: nil,
        mailConfig: mailConfig
    )
    let r3Res = await ProcessCommandRunner().run(
        "/bin/bash",
        ["-c", envPrefix + "export MOCK_MODE=sleep;\n" + sleepLaunch],
        stdin: nil,
        timeout: 10
    )
    #expect(r3Res.exitCode == 0)
    let (_, r3Dir) = try RemoteDebugRunner.parseLaunchOutput(r3Res.stdout)
    try await Task.sleep(for: .milliseconds(250))

    let cancelRes = await ProcessCommandRunner().run(
        "/bin/bash",
        ["-c", RemoteDebugRunner.cancelScript(remoteRoundDir: r3Dir)],
        stdin: nil,
        timeout: 10
    )
    #expect(cancelRes.exitCode == 0)
    #expect(!FileManager.default.fileExists(atPath: "\(r3Dir)/mail.json"))
    let emlAfterCancel = try FileManager.default.contentsOfDirectory(atPath: receivedDir.path).sorted()
    #expect(emlAfterCancel.count == 3)
}

@Test func localBashRunnerSharesAgentSessionAcrossRunsUsesEditRootCwdAndRecoversExpiredThread() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
    let home = root.appendingPathComponent("home")
    let bin = root.appendingPathComponent("bin")
    let repo = root.appendingPathComponent("project-repo")
    let work1 = root.appendingPathComponent("scratch-work-1")
    let work2 = root.appendingPathComponent("scratch-work-2")
    let work3 = root.appendingPathComponent("scratch-work-3")
    for dir in [home, bin, repo, work1, work2, work3] {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    defer { try? FileManager.default.removeItem(at: root) }

    let scriptFile = repo.appendingPathComponent("train.slurm")
    try "#!/bin/bash\necho ok\n".write(to: scriptFile, atomically: true, encoding: .utf8)

    let argsLog = root.appendingPathComponent("codex-calls.log")
    let mockCodex = bin.appendingPathComponent("codex")
    let codexBody = """
    #!/bin/bash
    printf 'cwd=%s args=%s\\n' "$(pwd)" "$*" >> "\(argsLog.path)"
    if printf '%s' "$*" | grep -q 'resume thread-expired'; then
      echo "session not found" >&2
      exit 1
    fi
    OUT=""
    ARGS="$*"
    while [ $# -gt 0 ]; do
      if [ "$1" = "-o" ]; then OUT="$2"; shift 2; else shift; fi
    done
    if printf '%s' "$ARGS" | grep -q 'resume'; then
      echo '{"type":"thread.started","thread_id":"thread-shared-1"}'
    elif [ "${MOCK_FRESH_ID:-}" != "" ]; then
      echo "{\\"type\\":\\"thread.started\\",\\"thread_id\\":\\"$MOCK_FRESH_ID\\"}"
    else
      echo '{"type":"thread.started","thread_id":"thread-shared-1"}'
    fi
    cat > "$OUT" <<'JSON'
    {"verdict":"fixed","rootCause":"bug","summary":"fixed","filesModified":["train.slurm"],"verificationNotes":"ok"}
    JSON
    """
    try codexBody.write(to: mockCodex, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mockCodex.path)

    let mockSbatch = bin.appendingPathComponent("sbatch")
    try "#!/bin/bash\necho '801'\n".write(to: mockSbatch, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mockSbatch.path)

    let clusterID = UUID()
    let key = SessionKey(clusterID: clusterID, canonicalScriptPath: scriptFile.path)
    let envPrefix = "export HOME=\(ShellQuoting.singleQuote(home.path)); export PATH=\(ShellQuoting.singleQuote(bin.path)):\"$PATH\";\n"

    func runAndAwaitFixed(session: DebugSession, extraEnv: String = "") async throws -> (roundDir: String, agentSessionID: String?) {
        let plan = ResubmitPlan(
            commands: [ResubmitCommand(workDir: session.workDir, command: "sbatch --parsable \(ShellQuoting.singleQuote(scriptFile.path))", sourceJobIDs: ["1"], taskCount: 1)],
            totalTaskCount: 1,
            requiresManualApproval: false
        )
        let launch = RemoteDebugRunner.launchRoundScript(
            session: session,
            agent: .codex,
            round: 1,
            plan: plan,
            allowUnsandboxedCodex: false,
            previousSummary: nil,
            shareSessionPerScript: true
        )
        let res = await ProcessCommandRunner().run("/bin/bash", ["-c", envPrefix + extraEnv + launch], stdin: nil, timeout: 10)
        #expect(res.exitCode == 0)
        let (_, roundDir) = try RemoteDebugRunner.parseLaunchOutput(res.stdout)
        for _ in 0..<50 {
            let pollOut = await ProcessCommandRunner().run(
                "/bin/bash",
                ["-c", RemoteDebugRunner.pollScript(roundDirsBySessionID: [session.id: roundDir])],
                stdin: nil,
                timeout: 5
            )
            if let status = RemoteDebugRunner.parsePollOutput(pollOut.stdout)[session.id], case .fixed = status {
                let statusData = try Data(contentsOf: URL(fileURLWithPath: "\(roundDir)/status.json"))
                let statusJSON = try JSONSerialization.jsonObject(with: statusData) as? [String: Any]
                return (roundDir, statusJSON?["agentSessionID"] as? String)
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        Issue.record("Timed out waiting for fixed poll status")
        return (roundDir, nil)
    }

    // Run 1: starts fresh in repo dir with work1 in --add-dir and records thread-shared-1.
    let s1 = DebugSession(
        key: key,
        clusterName: "rorqual",
        clusterUsername: "tester",
        workDir: work1.path,
        editRoot: repo.path,
        phase: .preflightChecking(agent: .codex)
    )
    let (_, r1ID) = try await runAndAwaitFixed(session: s1)
    #expect(r1ID == "thread-shared-1")

    // Run 2: brand new DebugSession (different UUID, same script) discovers thread-shared-1 from session.json and resumes in repo dir with work2 in writable_roots.
    let s2 = DebugSession(
        key: key,
        clusterName: "rorqual",
        clusterUsername: "tester",
        workDir: work2.path,
        editRoot: repo.path,
        phase: .preflightChecking(agent: .codex)
    )
    let (_, r2ID) = try await runAndAwaitFixed(session: s2)
    #expect(r2ID == "thread-shared-1")

    // Run 3: explicit expired thread fails resume cleanly and falls back to fresh codex exec in repo dir.
    let s3 = DebugSession(
        key: key,
        clusterName: "rorqual",
        clusterUsername: "tester",
        workDir: work3.path,
        editRoot: repo.path,
        phase: .preflightChecking(agent: .codex),
        agentSessionIDsByAgent: [.codex: "thread-expired"]
    )
    let (_, r3ID) = try await runAndAwaitFixed(session: s3, extraEnv: "export MOCK_FRESH_ID=thread-recovered-2;\n")
    #expect(r3ID == "thread-recovered-2")

    // Run 4: shareSessionPerScript == false ignores saved session IDs and starts fresh.
    let s4 = DebugSession(
        key: key,
        clusterName: "rorqual",
        clusterUsername: "tester",
        workDir: work3.path,
        editRoot: repo.path,
        phase: .preflightChecking(agent: .codex)
    )
    let s4Launch = RemoteDebugRunner.launchRoundScript(
        session: s4,
        agent: .codex,
        round: 1,
        plan: ResubmitPlan(commands: [], totalTaskCount: 1, requiresManualApproval: true),
        allowUnsandboxedCodex: false,
        previousSummary: nil,
        shareSessionPerScript: false
    )
    let s4Res = await ProcessCommandRunner().run(
        "/bin/bash",
        ["-c", envPrefix + "export MOCK_FRESH_ID=thread-fresh-4;\n" + s4Launch],
        stdin: nil,
        timeout: 10
    )
    #expect(s4Res.exitCode == 0)
    let (_, s4Dir) = try RemoteDebugRunner.parseLaunchOutput(s4Res.stdout)
    for _ in 0..<50 {
        let p = await ProcessCommandRunner().run(
            "/bin/bash",
            ["-c", RemoteDebugRunner.pollScript(roundDirsBySessionID: [s4.id: s4Dir])],
            stdin: nil,
            timeout: 5
        )
        if let status = RemoteDebugRunner.parsePollOutput(p.stdout)[s4.id], case .awaitingBatchApproval = status {
            let statusData = try Data(contentsOf: URL(fileURLWithPath: "\(s4Dir)/status.json"))
            let statusJSON = try JSONSerialization.jsonObject(with: statusData) as? [String: Any]
            #expect(statusJSON?["agentSessionID"] as? String == "thread-fresh-4")
            break
        }
        try await Task.sleep(for: .milliseconds(100))
    }

    let calls = try String(contentsOf: argsLog, encoding: .utf8)
        .split(whereSeparator: \.isNewline)
        .map(String.init)
    try #require(calls.count == 5)
    #expect(calls[0].contains("-C \(repo.path) ") && calls[0].contains("--add-dir \(work1.path)"))
    #expect(!calls[0].contains("resume"))
    #expect(calls[1].contains("cwd=\(repo.path) ") && calls[1].contains("exec resume thread-shared-1") && calls[1].contains(work2.path))
    #expect(calls[2].contains("exec resume thread-expired"))
    #expect(calls[3].contains("-C \(repo.path) ") && calls[3].contains("--add-dir \(work3.path)") && !calls[3].contains("resume"))
    #expect(calls[4].contains("-C \(repo.path) ") && calls[4].contains("--add-dir \(work3.path)") && !calls[4].contains("resume"))
}

@Test func gitRepoBackupSkipsIgnoredAndCacheTreesPreservesThemOnRollbackAndReportsStageProgress() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let home = root.appendingPathComponent("home")
    let bin = root.appendingPathComponent("bin")
    let repo = root.appendingPathComponent("repo")
    let ignoredDir = repo.appendingPathComponent("ignored_data")
    let hfCacheDir = repo.appendingPathComponent("hf_cache")
    let wandbDir = repo.appendingPathComponent("wandb/run-1")
    let emptyKeepDir = repo.appendingPathComponent("empty_keep")
    for dir in [home, bin, repo, ignoredDir, hfCacheDir, wandbDir, emptyKeepDir] {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    defer { try? FileManager.default.removeItem(at: root) }

    let gitignoreFile = repo.appendingPathComponent(".gitignore")
    let trainFile = repo.appendingPathComponent("train.py")
    let scriptFile = repo.appendingPathComponent("run.slurm")
    try "ignored_data/\n".write(to: gitignoreFile, atomically: true, encoding: .utf8)
    try "print(\"orig\")\n".write(to: trainFile, atomically: true, encoding: .utf8)
    try "#!/bin/bash\npython3 train.py\n".write(to: scriptFile, atomically: true, encoding: .utf8)

    let gitInit = await ProcessCommandRunner().run(
        "/bin/bash",
        [
            "-c",
            "git -C \(ShellQuoting.singleQuote(repo.path)) init -q && git -C \(ShellQuoting.singleQuote(repo.path)) config user.email test@example.com && git -C \(ShellQuoting.singleQuote(repo.path)) config user.name Tester && git -C \(ShellQuoting.singleQuote(repo.path)) add .gitignore train.py run.slurm && git -C \(ShellQuoting.singleQuote(repo.path)) commit -q -m init",
        ],
        stdin: nil,
        timeout: 10
    )
    #expect(gitInit.exitCode == 0)

    let ignoredFile = ignoredDir.appendingPathComponent("sample.json")
    let hfBlobFile = hfCacheDir.appendingPathComponent("blob.txt")
    let wandbLogFile = wandbDir.appendingPathComponent("debug.log")
    let jobErrFile = repo.appendingPathComponent("job_99.err")
    try "{\"k\":1}\n".write(to: ignoredFile, atomically: true, encoding: .utf8)
    try "cached weights\n".write(to: hfBlobFile, atomically: true, encoding: .utf8)
    try "wandb log\n".write(to: wandbLogFile, atomically: true, encoding: .utf8)
    try "slurm err\n".write(to: jobErrFile, atomically: true, encoding: .utf8)

    let mockCodex = bin.appendingPathComponent("codex")
    let codexBody = """
    #!/bin/bash
    echo 'print("broken")' > \(ShellQuoting.singleQuote(trainFile.path))
    mkdir -p \(ShellQuoting.singleQuote(repo.appendingPathComponent("new_pkg").path))
    echo 'x = 1' > \(ShellQuoting.singleQuote(repo.appendingPathComponent("new_pkg/stray.py").path))
    OUT=""
    while [ $# -gt 0 ]; do
      if [ "$1" = "-o" ]; then OUT="$2"; shift 2; else shift; fi
    done
    echo '{"type":"thread.started","thread_id":"t-git"}'
    echo '{"type":"turn.started"}'
    cat > "$OUT" <<'JSON'
    {"verdict":"unfixable","rootCause":"missing dep","summary":"cannot fix","filesModified":["train.py"],"verificationNotes":"checked"}
    JSON
    """
    try codexBody.write(to: mockCodex, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mockCodex.path)

    let session = DebugSession(
        key: SessionKey(clusterID: UUID(), canonicalScriptPath: scriptFile.path),
        clusterName: "fir",
        clusterUsername: "tester",
        workDir: repo.path,
        editRoot: repo.path,
        phase: .preflightChecking(agent: .codex)
    )
    let plan = ResubmitPlan(commands: [], totalTaskCount: 1, requiresManualApproval: false)
    let launchScript = RemoteDebugRunner.launchRoundScript(
        session: session,
        agent: .codex,
        round: 1,
        plan: plan,
        allowUnsandboxedCodex: false,
        previousSummary: nil
    )

    let wrapper = "export HOME=\(ShellQuoting.singleQuote(home.path)); export PATH=\(ShellQuoting.singleQuote(bin.path)):\"$PATH\";\n\(launchScript)"
    let launchRes = await ProcessCommandRunner().run("/bin/bash", ["-c", wrapper], stdin: nil, timeout: 10)
    #expect(launchRes.exitCode == 0)
    let (_, roundDir) = try RemoteDebugRunner.parseLaunchOutput(launchRes.stdout)

    var finalStatus: RemotePollStatus = .missing
    for _ in 0..<50 {
        let pollOut = await ProcessCommandRunner().run(
            "/bin/bash",
            ["-c", RemoteDebugRunner.pollScript(roundDirsBySessionID: [session.id: roundDir])],
            stdin: nil,
            timeout: 15
        )
        if let parsed = RemoteDebugRunner.parsePollOutput(pollOut.stdout)[session.id], case .unfixable = parsed {
            finalStatus = parsed
            break
        }
        try await Task.sleep(for: .milliseconds(100))
    }
    guard case .unfixable = finalStatus else {
        Issue.record("Expected unfixable status, got \(finalStatus)")
        return
    }

    // Confirm backup used git mode and excluded ignored/cache/log artifacts while backing up tracked files.
    let metaData = try Data(contentsOf: URL(fileURLWithPath: "\(roundDir)/backup/meta.json"))
    let metaJSON = try JSONSerialization.jsonObject(with: metaData) as? [String: [String: Any]]
    #expect(metaJSON?.count == 1)
    let metaEntry = try #require(metaJSON?.first)
    #expect(
        metaEntry.key == repo.path
            || metaEntry.key == "/private\(repo.path)"
            || metaEntry.key == repo.resolvingSymlinksInPath().path
    )
    #expect(metaEntry.value["mode"] as? String == "git")

    let tarList = await ProcessCommandRunner().run("/usr/bin/tar", ["-tzf", "\(roundDir)/backup/pre-tree.tar.gz"], stdin: nil, timeout: 15)
    #expect(tarList.exitCode == 0)
    #expect(tarList.stdout.contains("train.py"))
    #expect(tarList.stdout.contains("run.slurm"))
    #expect(!tarList.stdout.contains("ignored_data"))
    #expect(!tarList.stdout.contains("hf_cache"))
    #expect(!tarList.stdout.contains("wandb"))
    #expect(!tarList.stdout.contains("job_99.err"))

    let manifest = try String(contentsOfFile: "\(roundDir)/backup/pre-manifest.txt", encoding: .utf8)
    #expect(!manifest.contains("ignored_data/sample.json"))
    #expect(!manifest.contains("hf_cache/blob.txt"))
    #expect(!manifest.contains("wandb/run-1/debug.log"))
    #expect(!manifest.contains("job_99.err"))

    // Verify rollback restored train.py, removed new stray files/dirs, and left ignored/cache trees & empty_keep untouched.
    #expect(try String(contentsOf: trainFile, encoding: .utf8) == "print(\"orig\")\n")
    #expect(!FileManager.default.fileExists(atPath: repo.appendingPathComponent("new_pkg/stray.py").path))
    #expect(!FileManager.default.fileExists(atPath: repo.appendingPathComponent("new_pkg").path))
    #expect(FileManager.default.fileExists(atPath: ignoredFile.path))
    #expect(FileManager.default.fileExists(atPath: hfBlobFile.path))
    #expect(FileManager.default.fileExists(atPath: wandbLogFile.path))
    #expect(FileManager.default.fileExists(atPath: jobErrFile.path))
    #expect(FileManager.default.fileExists(atPath: emptyKeepDir.path))

    // Verify helper.py progress prioritizes stage.txt until meaningful agent events arrive, then highlights resubmission.
    let stageDir = root.appendingPathComponent("stage-check")
    try FileManager.default.createDirectory(at: stageDir, withIntermediateDirectories: true)
    let stageFile = stageDir.appendingPathComponent("stage.txt")
    let eventsFile = stageDir.appendingPathComponent("agent-events.jsonl")
    let helperPath = "\(roundDir)/helper.py"

    func readProgress() async -> String {
        let res = await ProcessCommandRunner().run(
            "/usr/bin/env",
            ["python3", helperPath, "progress", stageDir.path],
            stdin: nil,
            timeout: 15
        )
        #expect(res.exitCode == 0)
        #expect(!res.timedOut)
        return res.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    try "Creating pre-edit backup…\n".write(to: stageFile, atomically: true, encoding: .utf8)
    #expect(await readProgress() == "Creating pre-edit backup…")

    try "Running Codex (Round 1)…\n".write(to: stageFile, atomically: true, encoding: .utf8)
    try "{\"type\":\"thread.started\",\"thread_id\":\"t1\"}\n{\"type\":\"turn.started\"}\n".write(
        to: eventsFile,
        atomically: true,
        encoding: .utf8
    )
    #expect(await readProgress() == "Running Codex (Round 1)…")

    try "{\"type\":\"thread.started\",\"thread_id\":\"t1\"}\n{\"type\":\"turn.started\"}\n{\"type\":\"item.started\",\"item\":{\"type\":\"command_execution\",\"command\":\"pytest -q\"}}\n".write(
        to: eventsFile,
        atomically: true,
        encoding: .utf8
    )
    #expect(await readProgress() == "Running: pytest -q")

    try "Resubmitting fixed Slurm job(s)…\n".write(to: stageFile, atomically: true, encoding: .utf8)
    #expect(await readProgress() == "Resubmitting fixed Slurm job(s)…")
}
