import Foundation
import Testing
@testable import SlurmMonitorCore

@Test func inspectResolvesPipesInSubmitLineAndScratchVsProjectEditRoot() async throws {
    let fake = FakeTransport()
    fake.runHandler = { script, _ in
        if script.contains("@@SUBMITLINE") {
            return """
            @@SCONTROL
            JobId=501_2 Command=(null) WorkDir=/scratch/leihan/run_2
            @@SACCT_META
            501_2|2026-11-29T10:00:00|2026-11-29T10:02:00|/scratch/leihan/run_2
            502|2026-11-29T10:00:00|2026-11-29T10:02:00|/scratch/leihan/run_w
            @@SUBMITLINE
            501_2|sbatch --gres=gpu:1 "/project/def-pi/my lab/train.slurm" --filter "a|b"
            502|sbatch --wrap="python fail.py"
            @@END
            """
        }
        let encodedTail = Data("Traceback: ZeroDivisionError".utf8).base64EncodedString()
        return """
        @@CTX_START 501_2
        SCRIPT=/project/def-pi/my lab/train.slurm
        EXISTS=1
        EDIT_ROOT=/project/def-pi/my lab
        LOG_PATH=/scratch/leihan/run_2/logs/501_2.err
        TAIL_B64=\(encodedTail)
        @@CTX_END
        @@END
        """
    }

    let j1 = EndedJob(id: "501_2", name: "train", state: .failed, exitCode: "1:0", rawState: "FAILED")
    let j2 = EndedJob(id: "502", name: "wrap", state: .failed, exitCode: "1:0", rawState: "FAILED")
    let results = try await SlurmJobInspector.inspect(jobs: [j1, j2], username: "leihan", transport: fake)

    #expect(results.count == 2)
    guard case .eligible(let spec) = results[0] else {
        Issue.record("Expected 501_2 eligible")
        return
    }
    #expect(spec.canonicalScriptPath == "/project/def-pi/my lab/train.slurm")
    #expect(spec.editRoot == "/project/def-pi/my lab")
    #expect(spec.workDir == "/scratch/leihan/run_2")
    #expect(spec.scriptArgs == ["--filter", "a|b"])
    #expect(spec.logTail == "Traceback: ZeroDivisionError")
    #expect(spec.logPaths == ["/scratch/leihan/run_2/logs/501_2.err"])
    #expect(spec.arrayMasterID == "501")
    #expect(spec.arrayTaskIndex == "2")
    #expect(fake.timeouts == [20, 20])

    guard case .ineligible(let wrapID, _) = results[1] else {
        Issue.record("Expected 502 ineligible")
        return
    }
    #expect(wrapID == "502")
}

@Test func inspectEmptyJobsReturnsImmediatelyWithoutCallingTransport() async throws {
    let fake = FakeTransport()
    let results = try await SlurmJobInspector.inspect(jobs: [], username: "leihan", transport: fake)
    #expect(results.isEmpty)
    #expect(fake.runCount == 0)
}

@Test func parseMetadataOutputPreservesPipesAndScontrolPathsWithSpaces() throws {
    let output = """
    Welcome banner
    @@SCONTROL
    JobId=777 SubmitTime=2026-11-29T09:00:00 StartTime=2026-11-29T09:05:00 Command=/project/my lab/run.sh --opt=1 ENV=prod WorkDir=/scratch/my dir/run StdErr=/scratch/my dir/logs/777.err StdOut=/scratch/my dir/logs/777.out
    JobId=778 Command=(null) WorkDir=/scratch/run_778 StdOut=(null) StdErr=N/A
    @@SACCT_META
    777|2026-11-29T09:00:00|2026-11-29T09:05:00|/scratch/my dir/run
    778|2026-11-29T09:10:00|Unknown|/scratch/run_778
    @@SUBMITLINE
    777|sbatch -J "a | b" "/project/my lab/run.sh" --filter "x|y|z"
    778|sbatch -
    @@END
    """
    let parsed = try SlurmJobInspector.parseMetadataOutput(output)
    let m777 = try #require(parsed["777"])
    #expect(m777.submitTime == SlurmTime.date("2026-11-29T09:00:00"))
    #expect(m777.startTime == SlurmTime.date("2026-11-29T09:05:00"))
    #expect(m777.workDir == "/scratch/my dir/run")
    #expect(m777.scontrolCommand == "/project/my lab/run.sh --opt=1 ENV=prod")
    #expect(m777.scontrolStdErr == "/scratch/my dir/logs/777.err")
    #expect(m777.scontrolStdOut == "/scratch/my dir/logs/777.out")
    #expect(m777.submitLine == #"sbatch -J "a | b" "/project/my lab/run.sh" --filter "x|y|z""#)

    let m778 = try #require(parsed["778"])
    #expect(m778.startTime == nil)
    #expect(m778.scontrolCommand == nil)
    #expect(m778.scontrolStdOut == nil)
    #expect(m778.scontrolStdErr == nil)
    #expect(m778.submitLine == "sbatch -")
}

@Test func inspectHandlesMissingScriptAndAllIneligibleWithoutSecondTransportCall() async throws {
    let fake = FakeTransport()
    fake.runHandler = { script, _ in
        if script.contains("@@SUBMITLINE") {
            return """
            @@SCONTROL
            @@SACCT_META
            801|2026-11-29T11:00:00|2026-11-29T11:01:00|/scratch/run_801
            @@SUBMITLINE
            801|sbatch /scratch/run_801/deleted.sh
            @@END
            """
        }
        return """
        @@CTX_START 801
        SCRIPT=/scratch/run_801/deleted.sh
        EXISTS=0
        EDIT_ROOT=/scratch/run_801
        TAIL_B64=
        @@CTX_END
        @@END
        """
    }

    let j1 = EndedJob(id: "801", name: "deleted", state: .failed, exitCode: "1:0", rawState: "FAILED")
    let res1 = try await SlurmJobInspector.inspect(jobs: [j1], username: "u", transport: fake, timeout: 15)
    #expect(res1.count == 1)
    guard case .ineligible(let id1, let reason1) = res1[0] else {
        Issue.record("Expected ineligible when EXISTS=0")
        return
    }
    #expect(id1 == "801")
    #expect(reason1.contains("deleted.sh"))
    #expect(fake.timeouts == [15, 15])

    let fakeWrapOnly = FakeTransport()
    fakeWrapOnly.runHandler = { _, _ in
        """
        @@SCONTROL
        @@SACCT_META
        802|2026-11-29T11:00:00|2026-11-29T11:01:00|/scratch/run_802
        @@SUBMITLINE
        802|sbatch --wrap="echo hi"
        @@END
        """
    }
    let j2 = EndedJob(id: "802", name: "wrap", state: .failed, exitCode: "1:0", rawState: "FAILED")
    let res2 = try await SlurmJobInspector.inspect(jobs: [j2], username: "u", transport: fakeWrapOnly)
    #expect(res2.count == 1)
    guard case .ineligible(let id2, _) = res2[0] else {
        Issue.record("Expected ineligible for --wrap")
        return
    }
    #expect(id2 == "802")
    #expect(fakeWrapOnly.runCount == 1)
}

@Test func buildScriptsContainExpectedCommandsAndMalformedOutputThrows() throws {
    let jobs = [
        EndedJob(id: "100_1", name: "a", state: .failed, exitCode: "1:0"),
        EndedJob(id: "101", name: "b", state: .failed, exitCode: "1:0")
    ]
    let metaScript = SlurmJobInspector.buildMetadataScript(jobs: jobs)
    #expect(metaScript.contains("scontrol show job -o '100_1'"))
    #expect(metaScript.contains("scontrol show job -o '101'"))
    #expect(metaScript.contains("sacct -j '100_1,101' -X -n -P -o JobID,Submit,Start,WorkDir"))
    #expect(metaScript.contains("sacct -j '100_1,101' -X -n -P -o JobID,SubmitLine"))

    let ctxScript = SlurmJobInspector.buildContextScript(
        targets: [
            SlurmContextTarget(
                jobID: "100_1",
                jobName: "a",
                workDir: "/scratch/w",
                scriptToken: "train.slurm",
                scontrolStdOut: nil,
                scontrolStdErr: nil
            )
        ],
        username: "leihan"
    )
    #expect(ctxScript.contains("realpath -m"))
    #expect(ctxScript.contains("rev-parse --show-toplevel"))
    #expect(ctxScript.contains("tail -n 200"))
    #expect(ctxScript.contains("tail -c 32768"))
    #expect(ctxScript.contains("base64 -w 0"))
    #expect(ctxScript.contains("#SBATCH"))
    #expect(!ctxScript.contains("@@SUBMITLINE"))

    #expect(throws: SlurmJobInspectorError.malformed) {
        try SlurmJobInspector.parseMetadataOutput("@@SCONTROL\n@@SACCT_META\n")
    }
    #expect(throws: SlurmJobInspectorError.malformed) {
        try SlurmJobInspector.parseContextOutput("@@CTX_START 1\nEXISTS=1\n")
    }
}

@Test func parseContextOutputHandlesMultipleLogsAndTruncatedUTF8Base64() throws {
    // 4-byte emoji truncated to first 2 bytes followed by ASCII should decode cleanly without dropping the tail
    var rawBytes = Data([0xF0, 0x9F])
    rawBytes.append(Data("Error line".utf8))
    let b64 = rawBytes.base64EncodedString()

    let out = """
    @@CTX_START 999
    SCRIPT=/project/repo/run.sh
    EXISTS=1
    EDIT_ROOT=/project/repo
    LOG_PATH=/scratch/999.err
    LOG_PATH=/scratch/999.out
    LOG_PATH=/scratch/999.err
    TAIL_B64=\(b64)
    @@CTX_END
    @@END
    """
    let ctx = try #require(try SlurmJobInspector.parseContextOutput(out)["999"])
    #expect(ctx.exists == true)
    #expect(ctx.canonicalScriptPath == "/project/repo/run.sh")
    #expect(ctx.editRoot == "/project/repo")
    #expect(ctx.logPaths == ["/scratch/999.err", "/scratch/999.out"])
    #expect(ctx.logTail.hasSuffix("Error line"))
}

@Test func generatedContextScriptExecutesInBashForSbatchDirectivesGitRootAndLogTails() async throws {
    let tempRoot = FileManager.default.temporaryDirectory.appendingPathComponent("inspector-bash-\(UUID().uuidString)")
    let repoDir = tempRoot.appendingPathComponent("my repo")
    let subDir = repoDir.appendingPathComponent("scripts")
    let workDir = tempRoot.appendingPathComponent("scratch work")
    let logsDir = workDir.appendingPathComponent("logs")
    try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: logsDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempRoot) }

    let gitInit = Process()
    gitInit.executableURL = URL(fileURLWithPath: "/usr/bin/git")
    gitInit.arguments = ["init", repoDir.path]
    try gitInit.run()
    gitInit.waitUntilExit()
    #expect(gitInit.terminationStatus == 0)

    let scriptFile = subDir.appendingPathComponent("train.slurm")
    let scriptContent = """
    #!/bin/bash
    #SBATCH --job-name=demo
    #SBATCH -o "logs/%x-%A_%a.out"
    #SBATCH --error=logs/%%j-%j.err
    python train.py
    """
    try scriptContent.write(to: scriptFile, atomically: true, encoding: .utf8)

    let errFile = logsDir.appendingPathComponent("%j-600_4.err")
    try "ZeroDivisionError: division by zero\n".write(to: errFile, atomically: true, encoding: .utf8)

    let outFile = logsDir.appendingPathComponent("demo-600_4.out")
    try "Epoch 1\n".write(to: outFile, atomically: true, encoding: .utf8)

    let target = SlurmContextTarget(
        jobID: "600_4",
        jobName: "demo",
        workDir: workDir.path,
        scriptToken: scriptFile.path,
        scontrolStdOut: nil,
        scontrolStdErr: nil
    )
    let ctxScript = SlurmJobInspector.buildContextScript(targets: [target], username: "leihan")

    let bash = Process()
    bash.executableURL = URL(fileURLWithPath: "/bin/bash")
    bash.arguments = ["-s"]
    let stdinPipe = Pipe()
    let stdoutPipe = Pipe()
    bash.standardInput = stdinPipe
    bash.standardOutput = stdoutPipe
    try bash.run()
    stdinPipe.fileHandleForWriting.write(Data(ctxScript.utf8))
    stdinPipe.fileHandleForWriting.closeFile()
    let outputData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
    bash.waitUntilExit()
    #expect(bash.terminationStatus == 0)

    let output = String(decoding: outputData, as: UTF8.self)
    let parsed = try SlurmJobInspector.parseContextOutput(output)
    let ctx = try #require(parsed["600_4"])
    let resolvedRepoPath = repoDir.withUnsafeFileSystemRepresentation { ptr in
        guard let ptr, let resolved = realpath(ptr, nil) else { return repoDir.path }
        defer { free(resolved) }
        return String(cString: resolved)
    }
    let expectedCanonical = "\(resolvedRepoPath)/scripts/train.slurm"
    let expectedEditRoot = resolvedRepoPath
    let expectedErr = errFile.path
    let expectedOut = outFile.path

    #expect(ctx.exists == true)
    #expect(ctx.canonicalScriptPath == expectedCanonical)
    #expect(ctx.editRoot == expectedEditRoot)
    #expect(ctx.logPaths == [expectedErr, expectedOut])
    #expect(ctx.logTail.contains("ZeroDivisionError: division by zero"))
    #expect(ctx.logTail.contains("Epoch 1"))
}

@Test func inspectExtractsCliOutputFlagsAndScontrolCommandFallback() async throws {
    let fake = FakeTransport()
    fake.runHandler = { script, _ in
        if script.contains("@@SUBMITLINE") {
            return """
            @@SCONTROL
            JobId=910 Command=/project/fallback.sh --alpha 1 WorkDir=/scratch/910
            @@SACCT_META
            910|2026-11-29T12:00:00|2026-11-29T12:01:00|/scratch/910
            911|2026-11-29T12:00:00|2026-11-29T12:01:00|/scratch/911
            @@SUBMITLINE
            911|sbatch -o logs/%j.out -e logs/%j.err /project/run.sh --seed 7
            @@END
            """
        }
        #expect(script.contains("/scratch/911/logs/911.err"))
        #expect(script.contains("/scratch/911/logs/911.out"))
        return """
        @@CTX_START 910
        SCRIPT=/project/fallback.sh
        EXISTS=1
        EDIT_ROOT=/project
        TAIL_B64=
        @@CTX_END
        @@CTX_START 911
        SCRIPT=/project/run.sh
        EXISTS=1
        EDIT_ROOT=/project
        LOG_PATH=/scratch/911/logs/911.err
        TAIL_B64=
        @@CTX_END
        @@END
        """
    }

    let j1 = EndedJob(id: "910", name: "fb", state: .failed, exitCode: "1:0", rawState: "FAILED")
    let j2 = EndedJob(id: "911", name: "cli", state: .failed, exitCode: "1:0", rawState: "FAILED")
    let results = try await SlurmJobInspector.inspect(jobs: [j1, j2], username: "leihan", transport: fake)
    #expect(results.count == 2)
    guard case .eligible(let spec1) = results[0], case .eligible(let spec2) = results[1] else {
        Issue.record("Expected both jobs eligible")
        return
    }
    #expect(spec1.canonicalScriptPath == "/project/fallback.sh")
    #expect(spec1.scriptArgs == ["--alpha", "1"])
    #expect(spec2.canonicalScriptPath == "/project/run.sh")
    #expect(spec2.scriptArgs == ["--seed", "7"])
    #expect(spec2.logPaths == ["/scratch/911/logs/911.err"])
}

@Test func verboseStdoutDoesNotEvictStderrInMultiLogTail() throws {
    let tempRoot = FileManager.default.temporaryDirectory.appendingPathComponent("inspector-multilog-\(UUID().uuidString)")
    let workDir = tempRoot.appendingPathComponent("work")
    try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempRoot) }

    let scriptFile = workDir.appendingPathComponent("train.slurm")
    try "#!/bin/bash\n#SBATCH -o train.out\n#SBATCH -e train.err\npython train.py\n".write(
        to: scriptFile,
        atomically: true,
        encoding: .utf8
    )

    // 250 verbose stdout lines (> 32 KB total) + 10 stderr traceback lines
    let padding = String(repeating: "x", count: 180)
    let outLines = (1...250).map { "STDOUT_LINE_\($0) \(padding)" }.joined(separator: "\n") + "\n"
    let errLines = (1...10).map { "STDERR_LINE_\($0): ZeroDivisionError" }.joined(separator: "\n") + "\n"

    let outFile = workDir.appendingPathComponent("train.out")
    let errFile = workDir.appendingPathComponent("train.err")
    try outLines.write(to: outFile, atomically: true, encoding: .utf8)
    try errLines.write(to: errFile, atomically: true, encoding: .utf8)

    let target = SlurmContextTarget(
        jobID: "777",
        jobName: "train",
        workDir: workDir.path,
        scriptToken: "train.slurm",
        scontrolStdOut: nil,
        scontrolStdErr: nil
    )
    let ctxScript = SlurmJobInspector.buildContextScript(targets: [target], username: "leihan")

    let bash = Process()
    bash.executableURL = URL(fileURLWithPath: "/bin/bash")
    bash.arguments = ["-s"]
    let stdinPipe = Pipe()
    let stdoutPipe = Pipe()
    bash.standardInput = stdinPipe
    bash.standardOutput = stdoutPipe
    try bash.run()
    stdinPipe.fileHandleForWriting.write(Data(ctxScript.utf8))
    stdinPipe.fileHandleForWriting.closeFile()
    let outputData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
    bash.waitUntilExit()
    #expect(bash.terminationStatus == 0)

    let output = String(decoding: outputData, as: UTF8.self)
    let parsed = try SlurmJobInspector.parseContextOutput(output)
    let ctx = try #require(parsed["777"])

    #expect(ctx.logPaths == [errFile.path, outFile.path])
    #expect(ctx.logTail.contains("=== \(outFile.path) ==="))
    #expect(ctx.logTail.contains("STDOUT_LINE_250"))
    #expect(!ctx.logTail.contains("STDOUT_LINE_1 "))
    #expect(ctx.logTail.contains("=== \(errFile.path) ==="))
    #expect(ctx.logTail.contains("STDERR_LINE_1: ZeroDivisionError"))
    #expect(ctx.logTail.contains("STDERR_LINE_10: ZeroDivisionError"))
    #expect(ctx.logTail.utf8.count <= 32_768)
    #expect(ctx.logTail.split(separator: "\n", omittingEmptySubsequences: false).count <= 200)
}
