import Testing
@testable import SlurmMonitorCore

@Test func extractScriptHandlesPipesQuotesSpacesAndRejectsWrap() {
    let line = #"sbatch -J "exp | v2" -p gpu --gres=gpu:1 "/project/def-pi/my lab/train.slurm" --filter "a|b" --lr 1e-4"#
    let extracted = SbatchCommandBuilder.extractScript(submitLine: line, scontrolCommand: nil)
    #expect(extracted == .script(scriptToken: "/project/def-pi/my lab/train.slurm", scriptArgs: ["--filter", "a|b", "--lr", "1e-4"]))

    let wrap = SbatchCommandBuilder.extractScript(submitLine: #"sbatch --wrap="python train.py""#, scontrolCommand: "(null)")
    guard case .ineligible(let reason) = wrap else {
        Issue.record("Expected ineligible for --wrap")
        return
    }
    #expect(reason.contains("--wrap"))
}

@Test func coalescesArrayTasksAndPreservesSweepArgsAndStripsHoldDependency() {
    let t1 = FailedTaskSpec(
        jobID: "900_12", jobName: "sweep", rawState: "FAILED", exitCode: "1:0",
        workDir: "/scratch/run", canonicalScriptPath: "/project/repo/run.sh", editRoot: "/project/repo",
        submitLine: #"sbatch -d afterok:899 -H --array=0-20%4 "/project/repo/run.sh" --seed 1"#,
        scriptArgs: ["--seed", "1"], logPaths: [], logTail: "", arrayMasterID: "900", arrayTaskIndex: "12"
    )
    let t2 = FailedTaskSpec(
        jobID: "900_3", jobName: "sweep", rawState: "FAILED", exitCode: "1:0",
        workDir: "/scratch/run", canonicalScriptPath: "/project/repo/run.sh", editRoot: "/project/repo",
        submitLine: #"sbatch --array=0-20%4 "/project/repo/run.sh" --seed 1"#,
        scriptArgs: ["--seed", "1"], logPaths: [], logTail: "", arrayMasterID: "900", arrayTaskIndex: "3"
    )
    let t3 = FailedTaskSpec(
        jobID: "901", jobName: "sweep", rawState: "FAILED", exitCode: "1:0",
        workDir: "/scratch/run", canonicalScriptPath: "/project/repo/run.sh", editRoot: "/project/repo",
        submitLine: #"sbatch /project/repo/run.sh --seed 2"#,
        scriptArgs: ["--seed", "2"], logPaths: [], logTail: ""
    )

    let plan = SbatchCommandBuilder.buildResubmitPlan(for: [t1, t2, t3], maxTasksPerRound: 50)
    #expect(plan.totalTaskCount == 3)
    #expect(plan.requiresManualApproval == false)
    #expect(plan.commands.count == 2)
    #expect(plan.commands[0].command.contains("--array=3,12"))
    #expect(!plan.commands[0].command.contains("-d"))
    #expect(!plan.commands[0].command.contains("afterok:899"))
    #expect(!plan.commands[0].command.contains(" -H"))
    #expect(plan.commands[0].command.contains("--parsable"))
    #expect(plan.commands[0].command.contains("'--seed' '1'"))
}

@Test func expandsSlurmLogTokensAndCapsOverFiftyTasks() {
    #expect(
        SbatchCommandBuilder.expandLogPath(pattern: "logs/%x-%A_%a-%u.err", jobID: "700_4", jobName: "resnet", username: "leihan", workDir: "/scratch/w")
        == "/scratch/w/logs/resnet-700_4-leihan.err"
    )
    #expect(
        SbatchCommandBuilder.expandLogPath(pattern: nil, jobID: "700_4", jobName: "resnet", username: "leihan", workDir: "/scratch/w")
        == "/scratch/w/slurm-700_4.out"
    )

    let many = (0..<51).map { idx in
        FailedTaskSpec(
            jobID: "800_\(idx)", jobName: "arr", rawState: "FAILED", exitCode: "1:0",
            workDir: "/w", canonicalScriptPath: "/w/run.sh", editRoot: "/w",
            submitLine: "sbatch /w/run.sh", scriptArgs: [], logPaths: [], logTail: "",
            arrayMasterID: "800", arrayTaskIndex: "\(idx)"
        )
    }
    let plan = SbatchCommandBuilder.buildResubmitPlan(for: many, maxTasksPerRound: 50)
    #expect(plan.totalTaskCount == 51)
    #expect(plan.requiresManualApproval == true)
}

@Test func shellQuotingHandlesApostrophesPipesSpacesAndEscapes() {
    #expect(ShellQuoting.singleQuote("simple") == "'simple'")
    #expect(ShellQuoting.singleQuote("a'b") == #"'a'\''b'"#)
    #expect(ShellQuoting.singleQuote("") == "''")
    #expect(ShellQuoting.singleQuote("exp | v2") == "'exp | v2'")

    let tokens = ShellQuoting.tokenize(#"sbatch --job-name='a '\''b' --wrap="echo \"hi\" | cat" /tmp/my\ dir/run.sh ""#)
    #expect(tokens == ["sbatch", "--job-name=a 'b", #"--wrap=echo "hi" | cat"#, "/tmp/my dir/run.sh", ""])
}

@Test func extractScriptSupportsBooleanFlagsEndOfOptionsAndScontrolFallback() {
    let withBoolAndDoubleDash = #"sbatch --exclusive --hold --parsable -v -Jmyjob -- /project/run.sh --flag value"#
    #expect(
        SbatchCommandBuilder.extractScript(submitLine: withBoolAndDoubleDash, scontrolCommand: nil)
        == .script(scriptToken: "/project/run.sh", scriptArgs: ["--flag", "value"])
    )

    let fromScontrol = SbatchCommandBuilder.extractScript(submitLine: nil, scontrolCommand: #""/project/my lab/run.sh" --epochs 5"#)
    #expect(
        fromScontrol
        == .script(scriptToken: "/project/my lab/run.sh", scriptArgs: ["--epochs", "5"])
    )

    let stdinJob = SbatchCommandBuilder.extractScript(submitLine: "sbatch -J stdin_job", scontrolCommand: "(null)")
    guard case .ineligible = stdinJob else {
        Issue.record("Expected ineligible when no positional script and scontrol is (null)")
        return
    }

    let spaceWrap = SbatchCommandBuilder.extractScript(submitLine: "sbatch --wrap 'python a.py'", scontrolCommand: nil)
    guard case .ineligible(let reason) = spaceWrap else {
        Issue.record("Expected ineligible for space-separated --wrap")
        return
    }
    #expect(reason.contains("--wrap"))
}

@Test func expandLogPathHandlesPercentEscapeAbsolutePathAndNonArrayFallback() {
    #expect(
        SbatchCommandBuilder.expandLogPath(pattern: "/abs/logs/%%j-%j-%J-%x.out", jobID: "555", jobName: "eval", username: "u1", workDir: "/scratch/w/")
        == "/abs/logs/%j-555-555-eval.out"
    )
    #expect(
        SbatchCommandBuilder.expandLogPath(pattern: nil, jobID: "555", jobName: "eval", username: "u1", workDir: "/scratch/w/")
        == "/scratch/w/slurm-555.out"
    )
}

@Test func buildResubmitPlanDeduplicatesNonArrayTasksAndSortsDeterministically() {
    let nonArrayA = FailedTaskSpec(
        jobID: "202", jobName: "dup", rawState: "FAILED", exitCode: "1:0",
        workDir: "/w", canonicalScriptPath: "/w/train.sh", editRoot: "/w",
        submitLine: #"sbatch --dependency=afterany:100 --parsable -p gpu "/w/train.sh" --arg "a|b""#,
        scriptArgs: ["--arg", "a|b"]
    )
    let nonArrayB = FailedTaskSpec(
        jobID: "201", jobName: "dup", rawState: "FAILED", exitCode: "1:0",
        workDir: "/w", canonicalScriptPath: "/w/train.sh", editRoot: "/w",
        submitLine: #"sbatch -d afterok:99 -H -p gpu "/w/train.sh" --arg "a|b""#,
        scriptArgs: ["--arg", "a|b"]
    )
    let arr10 = FailedTaskSpec(
        jobID: "150_10", jobName: "arr", rawState: "FAILED", exitCode: "1:0",
        workDir: "/w", canonicalScriptPath: "/w/arr.sh", editRoot: "/w",
        submitLine: "sbatch -a 0-20 /w/arr.sh",
        arrayMasterID: "150", arrayTaskIndex: "10"
    )
    let arr2 = FailedTaskSpec(
        jobID: "150_2", jobName: "arr", rawState: "FAILED", exitCode: "1:0",
        workDir: "/w", canonicalScriptPath: "/w/arr.sh", editRoot: "/w",
        submitLine: "sbatch --array 0-20 /w/arr.sh",
        arrayMasterID: "150", arrayTaskIndex: "2"
    )

    let plan1 = SbatchCommandBuilder.buildResubmitPlan(for: [nonArrayA, arr10, nonArrayB, arr2], maxTasksPerRound: 50)
    let plan2 = SbatchCommandBuilder.buildResubmitPlan(for: [arr2, nonArrayB, arr10, nonArrayA], maxTasksPerRound: 50)

    #expect(plan1 == plan2)
    #expect(plan1.commands.count == 2)
    #expect(plan1.totalTaskCount == 3)
    #expect(plan1.requiresManualApproval == false)
    #expect(plan1.commands[0].command == "'sbatch' '--parsable' '--array=2,10' '/w/arr.sh'")
    #expect(plan1.commands[0].sourceJobIDs == ["150_2", "150_10"])
    #expect(plan1.commands[0].taskCount == 2)
    #expect(plan1.commands[1].command == "'sbatch' '--parsable' '-p' 'gpu' '/w/train.sh' '--arg' 'a|b'")
    #expect(plan1.commands[1].sourceJobIDs == ["201", "202"])
    #expect(plan1.commands[1].taskCount == 1)
}
