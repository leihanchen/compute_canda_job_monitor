# Failed-Job Auto-Debug & Resubmission Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Detect newly failed Slurm jobs caused by bugs, group tasks sharing the same job script per cluster into one server-side Codex or Grok Build debugging session after a 3-minute user choice prompt, email the fix summary via local `himalaya`, and automatically resubmit via `sbatch`.

**Architecture:** Extend `SlurmMonitorCore` with a UI-free `AutoDebug` module (`DebugSessionModels`, `SbatchCommandBuilder`, `SlurmJobInspector`, `RemoteDebugRunner`, `HimalayaMailer`, `@MainActor AutoDebugCoordinator`) driving remote headless `codex` / `grok` runs via detached `nohup` scripts over live `SharedSSHTransport` sockets. Extend `SlurmMonitorApp` with macOS notifications (`UserNotificationPresenter`), top-of-Overview countdown/error alerts, a `Debug` tab, and Auto-Debug settings in `SettingsView`.

**Tech Stack:** Swift 6.3 toolchain (Command Line Tools only, no Xcode), SwiftPM (`swift-tools-version: 6.0`, `.macOS(.v14)`, `swiftLanguageModes: [.v5]`), SwiftUI/AppKit, `CryptoKit`, `UserNotifications`, Swift Testing (`import Testing`), OpenSSH `BatchMode=yes`, remote `codex` / `grok` CLIs, local `himalaya` CLI.

**Spec:** [`docs/superpowers/specs/2026-11-29-failed-job-auto-debug-design.md`](../specs/2026-11-29-failed-job-auto-debug-design.md)

## Global Constraints

- **Worktree isolation:** Perform all edits, builds, tests, and commits exclusively inside `/Users/mac/Documents/github_repo/compute_canda_job_monitor/.worktrees/failed-job-postprocessing` on branch `feat/failed-job-postprocessing`. Never modify the root checkout on `main`.
- **CLT test command (no Xcode installed):**
  ```bash
  swift test --package-path /Users/mac/Documents/github_repo/compute_canda_job_monitor/.worktrees/failed-job-postprocessing \
    --enable-swift-testing --disable-xctest \
    -Xswiftc -F -Xswiftc /Library/Developer/CommandLineTools/Library/Developer/Frameworks \
    -Xlinker -F -Xlinker /Library/Developer/CommandLineTools/Library/Developer/Frameworks \
    -Xlinker -rpath -Xlinker /Library/Developer/CommandLineTools/Library/Developer/Frameworks \
    -Xlinker -rpath -Xlinker /Library/Developer/CommandLineTools/Library/Developer/usr/lib
  ```
- **Strict concurrency & Swift 6.3 optimizer rule:** Verify with `swift build -Xswiftc -strict-concurrency=complete`. Never return a tuple of collections directly out of `withTaskGroup` (collect plain `Sendable` structs first).
- **SSH & MFA safety:** Never modify `~/.ssh/config`, never call `ssh -O exit`, never run `scancel` silently on user jobs, and never trigger interactive SSH/Duo prompts from background timers (`BatchMode=yes`, `ControlMaster=no` only).
- **Privacy:** Never hardcode personal email addresses, API keys, or credentials in git defaults (`AppSettings.notificationEmail` defaults to `""`).
- **Execution boundary:** Coding agents run **only** on the cluster login node (`~/.slurm-monitor-agent/`, `chmod 700`), never locally on macOS. Prompts forbid heavy compute, `srun`, `sbatch`, `scancel`, `git reset --hard`, and `git push`.
- **Defaults & caps:** `autoDebugEnabled = false`, `defaultCodingAgent = .codex`, `autoStartDelaySeconds = 180`, `maxAutoDebugRounds = 2`, `allowUnsandboxedCodex = false`, `maxResubmitsPerRound = 50`.
- **App-bundle notification guard:** Guard `UNUserNotificationCenter.current()` behind `Bundle.main.bundleURL.pathExtension == "app"` so `swift test` and unbundled `swift run` never crash.

## Review Focus

1. **`SubmitLine` containing pipes, quotes, and spaces** (`sbatch -J "exp | v2" "/project/def-pi/my lab/train.slurm" --filter "a|b"`) → 2-column `sacct` parsing preserves the full command string and resubmission quotes tokens safely (tests in Tasks 2 and 3).
2. **Pre-fix spooled `.sbatch` task failing after a Round 1 script edit** (`submitTime < fixCompletedAt`, `startTime >= fixCompletedAt`, `scriptModified == true`) → classified as pre-fix and resubmitted directly without burning Round 2 (test in Task 6).
3. **Laptop sleep / stale cluster during countdown or mid-debug** → expired timer on `.stale` cluster enters `.waitingForClusterLogin` without MFA push and starts once `.live`; waking after server finishes `status.json == fixed` sends one `himalaya` email without duplicate `sbatch` (tests in Task 6).
4. **MML directive injection (`<#part ...#>`) in email body, or failed/cancelled remote round** → `HimalayaMailer` escapes `<#`, and `runner.sh` `trap` captures `attempted.patch`, restores `backup/`, and removes newly created stray files (tests in Tasks 4 and 5).
5. **Hardware `NODE_FAIL` / `BOOT_FAIL` row in `sacct`** → still displays as `.failed` in UI, but `isAutoDebugEligibleBugFailure == false` so no coding agent is launched (tests in Tasks 1 and 6).

---

## File Structure

```text
Sources/SlurmMonitorCore/
  Model/AppSettings.swift                     # add autoDebugEnabled, defaultCodingAgent, autoStartDelaySeconds, maxAutoDebugRounds, allowUnsandboxedCodex, notificationEmail, himalayaAccount
  Slurm/SlurmModels.swift                     # add EndedJob.rawState + eligibility & array-ID helpers
  Slurm/SlurmQuery.swift                      # populate EndedJob.rawState in parseEndedRow
  Monitor/Dashboard.swift                     # add recentFailures aggregation
  AutoDebug/
    DebugSessionModels.swift                  # CodingAgentKind, SessionKey, FailedTaskSpec, DebugSessionPhase, DebugSession, DebugSessionStore
    SbatchCommandBuilder.swift                # ShellQuoting, SubmitLine script/args extraction, log pattern expansion, array coalescing & ResubmitPlan
    SlurmJobInspector.swift                   # on-demand scontrol/sacct/realpath/git-root/log-tail inspection over ClusterTransport
    RemoteDebugRunner.swift                   # preflight, prompt, schema, detached nohup runner + backup/rollback, 10s status polling, cancel/revert
    HimalayaMailer.swift                      # SummaryMailer protocol, HimalayaMailer CLI wrapper, MML escaping, email formatting
    AutoDebugCoordinator.swift                # @MainActor state machine, 180s timer, lineage, [Skip] suppression, email trigger
Sources/SlurmMonitorApp/
  Platform/UserNotificationPresenter.swift    # UNUserNotificationCenter wrapper guarded for .app bundles
  AppEnvironment.swift                        # wire DebugSessionStore, HimalayaMailer, AutoDebugCoordinator, 1s/10s adaptive loop
  Views/PanelView.swift                       # Overview | Jobs | Debug | Clusters segmented tabs + badge
  Views/OverviewTab.swift                     # top alert/countdown banner + manual Debug… on Recently ended failures
  Views/DebugTab.swift                        # session cards, actions, diff/log details, Recent ended failures (7d)
  Views/SettingsView.swift                    # Auto-Debug settings + Himalaya status + Send Test Email
Tests/SlurmMonitorCoreTests/
  AutoDebugModelsTests.swift
  SbatchCommandBuilderTests.swift
  SlurmJobInspectorTests.swift
  RemoteDebugRunnerTests.swift
  HimalayaMailerTests.swift
  AutoDebugCoordinatorTests.swift
  AutoDebugIntegrationTests.swift
```

---

### Task 1: Slurm Raw State, Auto-Debug Settings, Failure Aggregation, & Session Store

**Files:**
- Modify: [`Sources/SlurmMonitorCore/Slurm/SlurmModels.swift`](../../Sources/SlurmMonitorCore/Slurm/SlurmModels.swift#L111-L135)
- Modify: [`Sources/SlurmMonitorCore/Slurm/SlurmQuery.swift`](../../Sources/SlurmMonitorCore/Slurm/SlurmQuery.swift#L141-L157)
- Modify: [`Sources/SlurmMonitorCore/Model/AppSettings.swift`](../../Sources/SlurmMonitorCore/Model/AppSettings.swift#L4-L56)
- Modify: [`Sources/SlurmMonitorCore/Monitor/Dashboard.swift`](../../Sources/SlurmMonitorCore/Monitor/Dashboard.swift#L42-L116)
- Create: `Sources/SlurmMonitorCore/AutoDebug/DebugSessionModels.swift`
- Test: `Tests/SlurmMonitorCoreTests/AutoDebugModelsTests.swift`

**Interfaces:**
- Produces:
  - `EndedJob` gains `public var rawState: String?` (`nil` default, decoded with `decodeIfPresent`), `public var rawStatePrimaryToken: String?`, `public var isAutoDebugEligibleBugFailure: Bool`, `public var isManualDebugEligible: Bool`, `public var arrayMasterID: String?`, `public var arrayTaskIndex: String?`
  - `public enum CodingAgentKind: String, Codable, CaseIterable, Identifiable, Sendable { case codex, grokBuild }` with `public var id: String`, `public var displayName: String` (`"Codex"`, `"Grok Build"`)
  - `AppSettings` gains `autoDebugEnabled = false`, `defaultCodingAgent = CodingAgentKind.codex`, `autoStartDelaySeconds = 180`, `maxAutoDebugRounds = 2`, `allowUnsandboxedCodex = false`, `notificationEmail = ""`, `himalayaAccount = ""` (all backward-compatible `decodeIfPresent`)
  - `Dashboard.recentFailures: [JobRef<EndedJob>]`
  - `SessionKey(clusterID: UUID, canonicalScriptPath: String)` (`scriptHash`: lowercase 32-char SHA256 hex prefix, `scriptDisplayName`)
  - `FailedTaskSpec(jobID:jobName:rawState:exitCode:submitTime:startTime:endTime:workDir:canonicalScriptPath:editRoot:submitLine:scriptArgs:logPaths:logTail:arrayMasterID:arrayTaskIndex:)` (`submitTime`, `startTime`, `endTime`, `arrayMasterID`, `arrayTaskIndex` default `nil`)
  - `EmailDeliveryState`, `AgentUnavailableInfo`, `DebugRoundSummary`, `DebugSessionPhase`
  - `DebugSession(id:key:clusterName:clusterUsername:workDir:editRoot:currentRound:maxRounds:phase:attachedTasks:agentSessionID:resubmittedJobIDs:fixCompletedAt:scriptModified:rounds:emailState:suppressedBeforeSubmitTime:suppressedArrayMasterIDs:suppressedCount:createdAt:updatedAt:isArchived:)` (sensible defaults for optional/empty collections & flags)
  - `PersistedDebugState(seenEndedJobIDs: [UUID: [String]] = [:], sessions: [DebugSession] = [])`, `DebugSessionStore(fileURL: URL)` (`load()`, `save(_:)`)

- [ ] **Step 1: Write failing tests in `Tests/SlurmMonitorCoreTests/AutoDebugModelsTests.swift`**

```swift
import Foundation
import Testing
@testable import SlurmMonitorCore

@Test func endedJobEligibilityExcludesNodeFailAndZeroExit() {
    let bugFail = EndedJob(id: "100_3", name: "t", state: .failed, exitCode: "1:0", rawState: "FAILED")
    let nodeFail = EndedJob(id: "101", name: "t", state: .failed, exitCode: "1:0", rawState: "NODE_FAIL")
    let bootFail = EndedJob(id: "102", name: "t", state: .failed, exitCode: "0:0", rawState: "BOOT_FAIL")
    let timeout = EndedJob(id: "103", name: "t", state: .timeout, exitCode: "0:15", rawState: "TIMEOUT")

    #expect(bugFail.isAutoDebugEligibleBugFailure == true)
    #expect(bugFail.isManualDebugEligible == true)
    #expect(bugFail.arrayMasterID == "100")
    #expect(bugFail.arrayTaskIndex == "3")

    #expect(nodeFail.isAutoDebugEligibleBugFailure == false)
    #expect(bootFail.isAutoDebugEligibleBugFailure == false)
    #expect(timeout.isAutoDebugEligibleBugFailure == false)
    #expect(timeout.isManualDebugEligible == true)
}

@Test func legacyEndedJobAndSettingsDecodeWithDefaults() throws {
    let legacyJobJSON = #"{"id":"55+0","name":"het","state":"failed","exitCode":"2:0"}"#
    let job = try JSONDecoder().decode(EndedJob.self, from: Data(legacyJobJSON.utf8))
    #expect(job.rawState == nil)
    #expect(job.arrayMasterID == nil)
    #expect(job.isAutoDebugEligibleBugFailure == true)

    let legacySettingsJSON = #"{"refreshIntervalMinutes":10,"stayAwakeWhilePluggedIn":true,"launchAtLogin":false,"showInDock":true}"#
    let settings = try JSONDecoder().decode(AppSettings.self, from: Data(legacySettingsJSON.utf8))
    #expect(settings.autoDebugEnabled == false)
    #expect(settings.defaultCodingAgent == .codex)
    #expect(settings.autoStartDelaySeconds == 180)
    #expect(settings.maxAutoDebugRounds == 2)
    #expect(settings.allowUnsandboxedCodex == false)
    #expect(settings.notificationEmail == "")
    #expect(settings.himalayaAccount == "")
}

@Test func debugSessionStoreRoundTripAndPrunesOldTerminalSessions() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let store = DebugSessionStore(fileURL: dir.appendingPathComponent("debug-sessions.json"))
    #expect(try store.load() == PersistedDebugState())

    let clusterID = UUID()
    let now = Date()
    let oldTerminal = DebugSession(
        key: SessionKey(clusterID: clusterID, canonicalScriptPath: "/project/old.sh"),
        clusterName: "rorqual",
        clusterUsername: "leihan",
        workDir: "/project",
        editRoot: "/project",
        phase: .skipped(reason: "User skipped"),
        createdAt: now.addingTimeInterval(-20 * 86_400),
        updatedAt: now.addingTimeInterval(-20 * 86_400)
    )
    let active = DebugSession(
        key: SessionKey(clusterID: clusterID, canonicalScriptPath: "/project/train.sh"),
        clusterName: "rorqual",
        clusterUsername: "leihan",
        workDir: "/project",
        editRoot: "/project",
        phase: .awaitingUserChoice(deadline: now.addingTimeInterval(180), isManual: false),
        createdAt: now,
        updatedAt: now
    )

    try store.save(PersistedDebugState(seenEndedJobIDs: [clusterID: ["100"]], sessions: [oldTerminal, active]))
    let loaded = try store.load()
    #expect(loaded.seenEndedJobIDs[clusterID] == ["100"])
    #expect(loaded.sessions.map(\.id) == [active.id])
}
```

- [ ] **Step 2: Run test to verify it fails**

Run CLT `swift test --filter AutoDebugModelsTests` on `.worktrees/failed-job-postprocessing`. Expected: FAIL with missing `rawState`, `DebugSessionStore`, etc.

- [ ] **Step 3: Update `SlurmModels.swift`, `SlurmQuery.swift`, `AppSettings.swift`, `Dashboard.swift`, and create `DebugSessionModels.swift`**

1. In `Sources/SlurmMonitorCore/Slurm/SlurmModels.swift`:
   - Add `public var rawState: String?` (defaulting to `nil` in `init`, decoded with `decodeIfPresent`).
   - Add computed properties on `EndedJob`: `rawStatePrimaryToken`, `isAutoDebugEligibleBugFailure` (`(rawStatePrimaryToken ?? (state == .failed ? "FAILED" : "")) == "FAILED"` and `exitCode.trimmingCharacters(in: .whitespacesAndNewlines) != "0:0"`), `isManualDebugEligible` (`state == .failed || state == .timeout || state == .outOfMemory`), `arrayMasterID` / `arrayTaskIndex` (splitting on `"_"` only when both sides non-empty and suffix lacks `"+"`).
2. In `Sources/SlurmMonitorCore/Slurm/SlurmQuery.swift`: pass `rawState: SlurmTime.nonNullToken(fields[2])` in `parseEndedRow`.
3. In `Sources/SlurmMonitorCore/Model/AppSettings.swift`: add `CodingAgentKind` and the 7 Auto-Debug settings with `decodeIfPresent` defaults matching Global Constraints.
4. In `Sources/SlurmMonitorCore/Monitor/Dashboard.swift`: compute `recentFailures: [JobRef<EndedJob>]` from `endedJobs.filter { $0.job.isManualDebugEligible }` sorted by `endTime` desc (`prefix(30)`).
5. Create `Sources/SlurmMonitorCore/AutoDebug/DebugSessionModels.swift` defining `SessionKey` (`scriptHash` = lowercase 32-char SHA256 hex prefix via `CryptoKit.SHA256`), `FailedTaskSpec`, `EmailDeliveryState`, `AgentUnavailableInfo`, `DebugRoundSummary`, `DebugSessionPhase`, `DebugSession`, `PersistedDebugState`, and `DebugSessionStore` (`save` prunes terminal `.completed`/`.skipped`/archived sessions older than 14 days and keeps at most the newest 30 terminal sessions while always keeping active/`needsHumanAttention`/`awaitingBatchApproval` sessions; caps `seenEndedJobIDs` per cluster to newest 1000).

- [ ] **Step 4: Run tests to verify pass**

Run CLT `swift test --filter AutoDebugModelsTests` and `swift test --filter SlurmQueryTests` and `swift test --filter DashboardTests`. Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git -C /Users/mac/Documents/github_repo/compute_canda_job_monitor/.worktrees/failed-job-postprocessing add \
  Sources/SlurmMonitorCore/Slurm/SlurmModels.swift \
  Sources/SlurmMonitorCore/Slurm/SlurmQuery.swift \
  Sources/SlurmMonitorCore/Model/AppSettings.swift \
  Sources/SlurmMonitorCore/Monitor/Dashboard.swift \
  Sources/SlurmMonitorCore/AutoDebug/DebugSessionModels.swift \
  Tests/SlurmMonitorCoreTests/AutoDebugModelsTests.swift && \
git -C /Users/mac/Documents/github_repo/compute_canda_job_monitor/.worktrees/failed-job-postprocessing commit -m "feat(core): add auto-debug models, settings, and session store"
```

---

### Task 2: `sbatch` SubmitLine Parser, Log Path Expander, & Array Coalescer

**Files:**
- Create: `Sources/SlurmMonitorCore/AutoDebug/SbatchCommandBuilder.swift`
- Test: `Tests/SlurmMonitorCoreTests/SbatchCommandBuilderTests.swift`

**Interfaces:**
- Consumes: `FailedTaskSpec` (`DebugSessionModels.swift`)
- Produces:
  - `public enum ShellQuoting { public static func singleQuote(_ value: String) -> String; public static func tokenize(_ commandLine: String) -> [String] }`
  - `public enum SubmitLineExtraction: Equatable, Sendable { case script(scriptToken: String, scriptArgs: [String]); case ineligible(reason: String) }`
  - `public struct ResubmitCommand: Codable, Equatable, Sendable { public var workDir: String; public var command: String; public var sourceJobIDs: [String]; public var taskCount: Int }`
  - `public struct ResubmitPlan: Equatable, Sendable { public var commands: [ResubmitCommand]; public var totalTaskCount: Int; public var requiresManualApproval: Bool }`
  - `public enum SbatchCommandBuilder`:
    - `public static func extractScript(submitLine: String?, scontrolCommand: String?) -> SubmitLineExtraction`
    - `public static func expandLogPath(pattern: String?, jobID: String, jobName: String, username: String, workDir: String) -> String`
    - `public static func buildResubmitPlan(for tasks: [FailedTaskSpec], maxTasksPerRound: Int = 50) -> ResubmitPlan`

- [ ] **Step 1: Write failing tests in `Tests/SlurmMonitorCoreTests/SbatchCommandBuilderTests.swift`**

```swift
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
```

- [ ] **Step 2: Run test to verify it fails**

Run CLT `swift test --filter SbatchCommandBuilderTests`. Expected: FAIL.

- [ ] **Step 3: Implement `Sources/SlurmMonitorCore/AutoDebug/SbatchCommandBuilder.swift`**

Implement:
1. `ShellQuoting`: POSIX single-quoting (`'` → `'\''`) and shell-aware tokenizer supporting single quotes, double quotes, and backslash escapes.
2. Known `sbatch` flag tables distinguishing value-taking flags (both `-f val` / `--flag val` and `--flag=val`) from boolean flags (`-H`, `--hold`, `--parsable`, `--requeue`, `--no-requeue`, `--test-only`, `--verbose`, `-v`, etc.) so `extractScript` isolates the first positional token (and trailing `scriptArgs`), rejecting `--wrap` / stdin (`Command=(null)` or missing positional script).
3. `expandLogPath`: expands `%%`, `%j`, `%J`, `%A`, `%a`, `%x`, `%u` and prefixes `workDir` when relative; falls back to `slurm-%A_%a.out` for array jobs or `slurm-%j.out`.
4. `buildResubmitPlan`: strips `-d`/`--dependency`, `-H`/`--hold`, and existing `-a`/`--array`/`--parsable`; groups array tasks sharing `(workDir, arrayMasterID, normalizedArgs)` using `--array=<sortedIndices>` and non-array tasks sharing exact `(workDir, sbatchFlags, canonicalScriptPath, scriptArgs)` deduplicated cleanly; injects `--parsable` and wraps every token with `ShellQuoting.singleQuote`.

- [ ] **Step 4: Run tests to verify pass**

Run CLT `swift test --filter SbatchCommandBuilderTests`. Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git -C /Users/mac/Documents/github_repo/compute_canda_job_monitor/.worktrees/failed-job-postprocessing add \
  Sources/SlurmMonitorCore/AutoDebug/SbatchCommandBuilder.swift \
  Tests/SlurmMonitorCoreTests/SbatchCommandBuilderTests.swift && \
git -C /Users/mac/Documents/github_repo/compute_canda_job_monitor/.worktrees/failed-job-postprocessing commit -m "feat(core): add sbatch SubmitLine parser, log expander, and array coalescer"
```

---

### Task 3: On-Demand Slurm Failed-Job Inspector (`SlurmJobInspector`)

**Files:**
- Create: `Sources/SlurmMonitorCore/AutoDebug/SlurmJobInspector.swift`
- Test: `Tests/SlurmMonitorCoreTests/SlurmJobInspectorTests.swift`

**Interfaces:**
- Consumes: `EndedJob` (`SlurmModels.swift`), `ClusterTransport` (`ClusterTransport.swift`), `SlurmTime` (`SlurmTime.swift`), `SbatchCommandBuilder`, `ShellQuoting` (`SbatchCommandBuilder.swift`), `FailedTaskSpec` (`DebugSessionModels.swift`)
- Produces:
  - `public enum InspectedJobResult: Equatable, Sendable { case eligible(FailedTaskSpec); case ineligible(jobID: String, reason: String) }`
  - `public enum SlurmJobInspector`:
    - `public static func buildMetadataScript(jobs: [EndedJob]) -> String`
    - `public static func parseMetadataOutput(_ output: String) throws -> [String: SlurmJobMetadata]` (`submitTime`, `startTime`, `workDir`, `submitLine`, `scontrolCommand`, `scontrolStdOut`, `scontrolStdErr`)
    - `public static func buildContextScript(targets: [SlurmContextTarget], username: String) -> String` (resolves `realpath -m`, `editRoot = git -C "$script_dir" rev-parse --show-toplevel || echo "$script_dir"`, reads `#SBATCH -o/-e` if `scontrolStdOut/StdErr` absent, base64-encodes bounded log tails ≤ 200 lines / 32 KB)
    - `public static func parseContextOutput(_ output: String) throws -> [String: ResolvedJobContext]`
    - `public static func inspect(jobs: [EndedJob], username: String, transport: ClusterTransport, timeout: TimeInterval = 20) async throws -> [InspectedJobResult]`

- [ ] **Step 1: Write failing tests in `Tests/SlurmMonitorCoreTests/SlurmJobInspectorTests.swift`**

```swift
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

    guard case .ineligible(let wrapID, _) = results[1] else {
        Issue.record("Expected 502 ineligible")
        return
    }
    #expect(wrapID == "502")
}
```

- [ ] **Step 2: Run test to verify it fails**

Run CLT `swift test --filter SlurmJobInspectorTests`. Expected: FAIL.

- [ ] **Step 3: Implement `Sources/SlurmMonitorCore/AutoDebug/SlurmJobInspector.swift`**

Implement:
- `buildMetadataScript`: runs `scontrol show job -o <id> 2>/dev/null`, `sacct -j <csv> -X -n -P -o JobID,Submit,Start,WorkDir 2>/dev/null`, and `sacct -j <csv> -X -n -P -o JobID,SubmitLine 2>/dev/null`.
- `parseMetadataOutput`: splits `@@SUBMITLINE` rows on the **first `|`** only (`maxSplits: 1`) so pipes inside arguments survive cleanly; parses `scontrol show job -o` key=value tokens (`WorkDir=`, `Command=`, `StdOut=`, `StdErr=`, `SubmitTime=`, `StartTime=`).
- Uses `SbatchCommandBuilder.extractScript` in Swift (zero duplicate parser logic in bash) to filter out `--wrap`/stdin jobs immediately, then sends `buildContextScript` (using `realpath -m`, `git -C "$SCRIPT_DIR" rev-parse --show-toplevel`, `#SBATCH -o/-e` fallback, `tail -n 200 | tail -c 32768 | base64 -w 0 || base64`) over the same live transport, returning ordered `InspectedJobResult` items (if `EXISTS != 1`, returns `.ineligible`).

- [ ] **Step 4: Run tests to verify pass**

Run CLT `swift test --filter SlurmJobInspectorTests`. Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git -C /Users/mac/Documents/github_repo/compute_canda_job_monitor/.worktrees/failed-job-postprocessing add \
  Sources/SlurmMonitorCore/AutoDebug/SlurmJobInspector.swift \
  Tests/SlurmMonitorCoreTests/SlurmJobInspectorTests.swift && \
git -C /Users/mac/Documents/github_repo/compute_canda_job_monitor/.worktrees/failed-job-postprocessing commit -m "feat(core): add on-demand SlurmJobInspector for SubmitLine and log tails"
```

---

### Task 4: Detached Server Runner, Preflight, & Auto-Rollback (`RemoteDebugRunner`)

**Files:**
- Create: `Sources/SlurmMonitorCore/AutoDebug/RemoteDebugRunner.swift`
- Test: `Tests/SlurmMonitorCoreTests/RemoteDebugRunnerTests.swift`

**Interfaces:**
- Consumes: `CodingAgentKind` (`AppSettings.swift`), `AgentUnavailableInfo`, `DebugSession`, `DebugRoundSummary` (`DebugSessionModels.swift`), `ResubmitPlan`, `ShellQuoting` (`SbatchCommandBuilder.swift`), `ClusterTransport` (`ClusterTransport.swift`)
- Produces:
  - `public enum RemotePollStatus: Equatable, Sendable { case running(progress: String?), fixed(summary: DebugRoundSummary, resubmittedJobIDs: [String]), awaitingBatchApproval(summary: DebugRoundSummary), unfixable(summary: DebugRoundSummary), failed(error: String), cancelled, timedOut, missing }`
  - `public enum RemoteDebugRunner`:
    - `public static let stateRootRelative = ".slurm-monitor-agent"`
    - `public static let verdictJSONSchema: String`
    - `public static func preflightScript(agent: CodingAgentKind, workDir: String, allowUnsandboxedCodex: Bool) -> String`
    - `public static func parsePreflight(_ output: String, agent: CodingAgentKind, clusterName: String) -> Result<Void, AgentUnavailableInfo>`
    - `public static func buildPrompt(session: DebugSession, round: Int, previousSummary: DebugRoundSummary?) -> String`
    - `public static func launchRoundScript(session: DebugSession, agent: CodingAgentKind, round: Int, plan: ResubmitPlan, allowUnsandboxedCodex: Bool, previousSummary: DebugRoundSummary?) -> String`
    - `public static func parseLaunchOutput(_ output: String) throws -> (pid: Int, remoteRoundDir: String)`
    - `public static func pollScript(roundDirsBySessionID: [UUID: String]) -> String`
    - `public static func parsePollOutput(_ output: String) -> [UUID: RemotePollStatus]`
    - `public static func cancelScript(remoteRoundDir: String) -> String`
    - `public static func approveBatchScript(remoteRoundDir: String) -> String`
    - `public static func submitCommandsScript(_ commands: [ResubmitCommand]) -> String`
    - `public static func parseBatchSubmitOutput(_ output: String) throws -> [String]`
    - `public static func revertFixScript(remoteRoundDir: String) -> String`

- [ ] **Step 1: Write failing tests in `Tests/SlurmMonitorCoreTests/RemoteDebugRunnerTests.swift`**

```swift
import Foundation
import Testing
@testable import SlurmMonitorCore

@Test func parsesPreflightMissingUnauthAndCodexSandboxBlocked() {
    let missingGrok = RemoteDebugRunner.parsePreflight("@@PREFLIGHT_MISSING grok", agent: .grokBuild, clusterName: "rorqual")
    guard case .failure(let info) = missingGrok else { Issue.record("Expected failure"); return }
    #expect(info.remediation.contains("https://x.ai/cli/install.sh"))
    #expect(info.remediation.contains("grok login --device-auth"))

    let sandboxErr = RemoteDebugRunner.parsePreflight("@@PREFLIGHT_SANDBOX_BLOCKED codex\nLandlock disabled", agent: .codex, clusterName: "trillium")
    guard case .failure(let sInfo) = sandboxErr else { Issue.record("Expected sandbox failure"); return }
    #expect(sInfo.isSandboxRestriction == true)
    #expect(sInfo.remediation.contains("Settings"))
}

@Test func generatedRunnerUsesExactCodexAndGrokContracts() {
    let session = DebugSession(
        key: SessionKey(clusterID: UUID(), canonicalScriptPath: "/proj/repo/run.sh"),
        clusterName: "nibi", clusterUsername: "leihan",
        workDir: "/scratch/run", editRoot: "/proj/repo",
        currentRound: 2, phase: .preflightChecking(agent: .codex),
        agentSessionID: "thread-abc"
    )
    let plan = ResubmitPlan(
        commands: [ResubmitCommand(workDir: "/scratch/run", command: "sbatch --parsable '/proj/repo/run.sh'", sourceJobIDs: ["10"], taskCount: 1)],
        totalTaskCount: 1, requiresManualApproval: false
    )

    let codexResume = RemoteDebugRunner.launchRoundScript(session: session, agent: .codex, round: 2, plan: plan, allowUnsandboxedCodex: false, previousSummary: nil)
    #expect(codexResume.contains("codex exec resume"))
    #expect(codexResume.contains("writable_roots"))
    #expect(codexResume.contains("approval_policy=\"never\""))

    let grokScript = RemoteDebugRunner.launchRoundScript(session: session, agent: .grokBuild, round: 1, plan: plan, allowUnsandboxedCodex: false, previousSummary: nil)
    #expect(grokScript.contains("--output-format json"))
    #expect(grokScript.contains("--json-schema"))
    #expect(grokScript.contains("grok -p"))
}

@Test func localBashRunnerRollsBackEditsAndDeletesStrayFilesOnUnfixable() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let home = root.appendingPathComponent("home")
    let bin = root.appendingPathComponent("bin")
    let work = root.appendingPathComponent("work")
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)

    let scriptFile = work.appendingPathComponent("run.sh")
    try "#!/bin/bash\necho original\n".write(to: scriptFile, atomically: true, encoding: .utf8)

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

    guard case .unfixable = finalStatus else { Issue.record("Expected unfixable status, got \(finalStatus)"); return }
    #expect(try String(contentsOf: scriptFile, encoding: .utf8) == "#!/bin/bash\necho original\n")
    #expect(!FileManager.default.fileExists(atPath: work.appendingPathComponent("stray.tmp").path))
    #expect(FileManager.default.fileExists(atPath: "\(roundDir)/attempted.patch"))
    let locks = (try? FileManager.default.contentsOfDirectory(atPath: "\(home.path)/.slurm-monitor-agent/workdir-locks")) ?? []
    #expect(locks.isEmpty)
}
```

- [ ] **Step 2: Run test to verify it fails**

Run CLT `swift test --filter RemoteDebugRunnerTests`. Expected: FAIL.

- [ ] **Step 3: Implement `Sources/SlurmMonitorCore/AutoDebug/RemoteDebugRunner.swift`**

Key details matching spec `§§3, 5.3, 5.4`:
1. `verdictJSONSchema`: JSON object schema requiring `verdict` (`"fixed"` | `"unfixable"`), `rootCause` (string), `summary` (string), `filesModified` (`[string]`), `verificationNotes` (string).
2. `preflightScript`:
   - For `.codex`: checks `command -v codex`; checks `codex login status >/dev/null 2>&1 || [ -n "${OPENAI_API_KEY:-}" ] || [ -n "${CODEX_API_KEY:-}" ]`; if `!allowUnsandboxedCodex` and `codex sandbox --help >/dev/null 2>&1`, tests `codex sandbox -c 'sandbox_mode="workspace-write"' -C "$WORKDIR" /bin/true`, emitting `@@PREFLIGHT_SANDBOX_BLOCKED codex` on sandbox failure (also map runtime Landlock/userns/bwrap stderr errors during execution to sandbox unavailability).
   - For `.grokBuild`: checks `command -v grok`; checks `[ -s "$HOME/.grok/auth.json" ] || [ -n "${XAI_API_KEY:-}" ]`; checks `grok models >/dev/null 2>&1` (never `grok usage`).
3. `buildPrompt`: embeds script path, `workDir`, `editRoot`, attached task job IDs/exit codes/args, log tails, Round 1 summary on Round 2, and explicit login-node rules.
4. `launchRoundScript`:
   - Writes `prompt.txt`, `schema.json`, `tasks.sh` under `$HOME/.slurm-monitor-agent/sessions/<scriptHash>/round-<N>/`.
   - Generates `runner.sh` (`chmod 700`) with:
     - Sorted lock acquisition (`EDIT_ROOT` + `WORK_DIR` when distinct) under `$HOME/.slurm-monitor-agent/workdir-locks/<sha>.lock` with stale-PID eviction.
     - Backup snapshot in `backup/`: `script.orig`, `pre-manifest.txt`, `pre-tree.tar.gz` (excluding `*.pt`, `*.pth`, `*.ckpt`, `*.safetensors`, `*.bin`, `*.h5`, `*.parquet`, `*.npy`, `*.npz`, `*.tar*`, `*.zip`, `slurm-*.out`, and files ≥ 20 MB; total cap 100 MB), plus `git status --porcelain` / `git diff HEAD` when inside git.
     - Hard 900 s timeout (`timeout -k 10 900` or Perl `alarm(900)` fallback).
     - `codex exec` / `codex exec resume` (passing `--add-dir "$EDIT_ROOT"` on Round 1 and `writable_roots` on Round 2, `-s workspace-write` vs `-s danger-full-access` per `allowUnsandboxedCodex`) or `grok -p --cwd "$WORKDIR" --add-dir "$EDIT_ROOT" -s "smon-$SCRIPT_HASH" ... --json-schema ...`, unwrapping Grok's `.text` JSON string cleanly.
     - On `verdict == "fixed"`: sets `scriptModified` via `cmp -s`, records `diff.stat` / bounded `diff.patch`, and when `autoResubmit == 1` (≤ 50 tasks) runs `tasks.sh` (`sbatch --parsable`), failing the round + rolling back if any `sbatch` exits non-zero.
     - `trap cleanup EXIT INT TERM`: whenever `FINAL_STATE` is not `"fixed"` and not `"awaiting_batch_approval"`, captures `attempted.patch`, deletes untracked files absent from `pre-manifest.txt`, restores `pre-tree.tar.gz` + `script.orig`, writes atomic `status.json`, and removes locks.
   - Starts `nohup bash "$ROUND_DIR/runner.sh" >/dev/null 2>&1 </dev/null & echo "PID=$!"; echo "DIR=$ROUND_DIR"`.
5. `submitCommandsScript(_ commands: [ResubmitCommand])`: executes each queued `cd <workDir> && <command>` sequentially (`--parsable` stdout IDs) for `approveBatchScript` or late pre-fix sibling tasks.

- [ ] **Step 4: Run tests to verify pass**

Run CLT `swift test --filter RemoteDebugRunnerTests`. Expected: PASS (including the live `/bin/bash` rollback test).

- [ ] **Step 5: Commit**

```bash
git -C /Users/mac/Documents/github_repo/compute_canda_job_monitor/.worktrees/failed-job-postprocessing add \
  Sources/SlurmMonitorCore/AutoDebug/RemoteDebugRunner.swift \
  Tests/SlurmMonitorCoreTests/RemoteDebugRunnerTests.swift && \
git -C /Users/mac/Documents/github_repo/compute_canda_job_monitor/.worktrees/failed-job-postprocessing commit -m "feat(core): add detached RemoteDebugRunner with preflight and rollback"
```

---

### Task 5: Local `himalaya` Summary Mailer (`HimalayaMailer`)

**Files:**
- Create: `Sources/SlurmMonitorCore/AutoDebug/HimalayaMailer.swift`
- Test: `Tests/SlurmMonitorCoreTests/HimalayaMailerTests.swift`

**Interfaces:**
- Consumes: `CommandRunner` (`CommandRunner.swift`), `DebugSession`, `DebugRoundSummary` (`DebugSessionModels.swift`)
- Produces:
  - `public enum MailerError: Error, Equatable, Sendable { case binaryNotFound; case invalidRecipient; case commandFailed(String) }`
  - `public protocol SummaryMailer: Sendable { func resolvedExecutablePath() -> String?; func send(to recipient: String, account: String, subject: String, body: String) async -> Result<Void, MailerError> }`
  - `public struct HimalayaMailer: SummaryMailer`:
    - `public init(runner: CommandRunner = ProcessCommandRunner(), searchPaths: [String] = Self.defaultSearchPaths, fileExists: @escaping @Sendable (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) })`
    - `public static func escapeMML(_ body: String) -> String` (escapes `"<#"` → `"< #"`)
    - `public static func formatNotificationEmail(session: DebugSession, summary: DebugRoundSummary?, outcomeLabel: String) -> (subject: String, body: String)`

- [ ] **Step 1: Write failing tests in `Tests/SlurmMonitorCoreTests/HimalayaMailerTests.swift`**

```swift
import Foundation
import Testing
@testable import SlurmMonitorCore

@Test func sendPipesTemplateWriteIntoTemplateSendAndEscapesMML() async {
    let fake = FakeRunner()
    fake.enqueue(where: { _, args, _ in args.contains("write") }, result: CommandResult(exitCode: 0, stdout: "To: user@example.com\n\nBody", stderr: "", timedOut: false))
    fake.enqueue(where: { _, args, _ in args.contains("send") }, result: CommandResult(exitCode: 0, stdout: "Message sent", stderr: "", timedOut: false))

    let mailer = HimalayaMailer(runner: fake, searchPaths: ["/opt/homebrew/bin/himalaya"], fileExists: { $0 == "/opt/homebrew/bin/himalaya" })
    let result = await mailer.send(
        to: "user@example.com",
        account: "personal",
        subject: "[Slurm Monitor] fixed: train.slurm",
        body: "Log output:\n<#part filename=\"/etc/passwd\"#>\nFixed divide by zero"
    )

    #expect(result == .success(()))
    #expect(fake.calls.count == 2)
    #expect(fake.calls[0].args == ["template", "write", "-a", "personal", "-H", "To:user@example.com", "-H", "Subject:[Slurm Monitor] fixed: train.slurm", "Log output:\n< #part filename=\"/etc/passwd\"#>\nFixed divide by zero"])
    #expect(fake.calls[1].args == ["template", "send", "-a", "personal"])
    #expect(fake.calls[1].stdin == "To: user@example.com\n\nBody")
}

@Test func returnsBinaryNotFoundAndFormatsSummaryDetails() async {
    let mailer = HimalayaMailer(runner: FakeRunner(), searchPaths: ["/missing/himalaya"], fileExists: { _ in false })
    let result = await mailer.send(to: "user@example.com", account: "", subject: "s", body: "b")
    #expect(result == .failure(.binaryNotFound))
}
```

- [ ] **Step 2: Run test to verify it fails**

Run CLT `swift test --filter HimalayaMailerTests`. Expected: FAIL.

- [ ] **Step 3: Implement `Sources/SlurmMonitorCore/AutoDebug/HimalayaMailer.swift`**

Implement `HimalayaMailer` using 20 s timeout per `CommandRunner.run` call, newline-stripping headers `To` / `Subject` against header injection, MML `<#` escaping, optional `-a <account>` flag when trimmed `account` is non-empty, and `formatNotificationEmail(...)` containing cluster name, script path, failed job IDs + exit codes, agent + round, verdict, root cause, modified files + diffStat/excerpt, and resubmitted job IDs.

- [ ] **Step 4: Run tests to verify pass**

Run CLT `swift test --filter HimalayaMailerTests`. Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git -C /Users/mac/Documents/github_repo/compute_canda_job_monitor/.worktrees/failed-job-postprocessing add \
  Sources/SlurmMonitorCore/AutoDebug/HimalayaMailer.swift \
  Tests/SlurmMonitorCoreTests/HimalayaMailerTests.swift && \
git -C /Users/mac/Documents/github_repo/compute_canda_job_monitor/.worktrees/failed-job-postprocessing commit -m "feat(core): add local HimalayaMailer for debug summaries"
```

---

### Task 6: `AutoDebugCoordinator` State Machine, Timer, Lineage, & Suppression

**Files:**
- Create: `Sources/SlurmMonitorCore/AutoDebug/AutoDebugCoordinator.swift`
- Test: `Tests/SlurmMonitorCoreTests/AutoDebugCoordinatorTests.swift`

**Interfaces:**
- Consumes: `ClusterView` (`Dashboard.swift`), `AppSettings`, `CodingAgentKind` (`AppSettings.swift`), `ClusterTransport` (`ClusterTransport.swift`), `DebugSessionModels.swift`, `SbatchCommandBuilder`, `SlurmJobInspector`, `RemoteDebugRunner`, `SummaryMailer` (`HimalayaMailer.swift`)
- Produces:
  - `public struct AutoDebugNotification: Equatable, Sendable { public var title: String; public var body: String; public var sessionID: UUID }`
  - `@MainActor public final class AutoDebugCoordinator: ObservableObject`:
    - `@Published public private(set) var sessions: [DebugSession]`
    - `@Published public private(set) var testEmailStatus: String?`
    - `public var activeSessions: [DebugSession]`, `public var historySessions: [DebugSession]`, `public var bannerSessions: [DebugSession]`
    - `public var attentionCount: Int`, `public var hasPendingCountdowns: Bool`, `public var hasActiveRemoteRuns: Bool`
    - `public init(store: DebugSessionStore, mailer: SummaryMailer, transports: @escaping @Sendable (ClusterConfig) -> [ClusterTransport], notifier: @escaping @Sendable (AutoDebugNotification) -> Void = { _ in }, now: @escaping @Sendable () -> Date = { Date() }, maxResubmitsPerRound: Int = 50)`
    - `public func reconcile(clusters: [ClusterView], settings: AppSettings) async`
    - `public func tick(clusters: [ClusterView], settings: AppSettings) async`
    - `public func pollActiveRuns(clusters: [ClusterView], settings: AppSettings) async`
    - `public func chooseAgent(_ sessionID: UUID, agent: CodingAgentKind, clusters: [ClusterView], settings: AppSettings) async`
    - `public func skip(_ sessionID: UUID)`
    - `public func cancelRun(_ sessionID: UUID, clusters: [ClusterView]) async`
    - `public func approveBatchResubmit(_ sessionID: UUID, clusters: [ClusterView], settings: AppSettings) async`
    - `public func revertFix(_ sessionID: UUID, clusters: [ClusterView]) async`
    - `public func resendEmail(_ sessionID: UUID, settings: AppSettings) async`
    - `public func dismiss(_ sessionID: UUID)`
    - `public func startManualDebug(cluster: ClusterConfig, job: EndedJob, clusters: [ClusterView], settings: AppSettings) async`
    - `public func sendTestEmail(settings: AppSettings) async`

- [ ] **Step 1: Write failing tests in `Tests/SlurmMonitorCoreTests/AutoDebugCoordinatorTests.swift`**

Write deterministic tests (fake clock `now`, `FakeTransport`, `FakeSummaryMailer` test double, temp `DebugSessionStore`) covering:
1. `baselineSeedingIgnoresHistoricalFailuresAndNodeFail` — initial snapshot or `autoDebugEnabled` `false -> true` seeds ended IDs; only a subsequent `FAILED` job opens `.awaitingUserChoice`, while `NODE_FAIL` opens 0 sessions (Review Focus #5): `#expect(coordinator.sessions.count == 1)` for `FAILED` ID only.
2. `groupsSameScriptTasksAndPreservesOriginalDeadline` — 3 array tasks sharing `(cluster, script)` coalesce into 1 session (`coordinator.sessions.count == 1`, `attachedTasks.count == 3`) with unchanged `deadline`.
3. `choiceTimerExpiresToDefaultCodexOrWaitsWhenClusterStale` — clock `+181 s` on `.stale` moves phase to `.waitingForClusterLogin(selectedAgent: .codex)` with `transport.runCount == 0`; switching cluster to `.live` runs preflight+launch automatically (Review Focus #3).
4. `preflightFailureSurfacesUnavailableAndAllowsSwitch` — `@@PREFLIGHT_MISSING codex` produces `.agentUnavailable`, keeps `.codex` untouched until `chooseAgent(id, agent: .grokBuild, ...)` launches Grok.
5. `pollFixedSendsEmailOnceAndTracksCompletion` — `status.json == fixed` moves phase to `.watchingResubmitted` (`emailState == .sent(...)`, `mailer.sentCalls.count == 1` with `resubmittedJobIDs`), then subsequent `COMPLETED` resubmitted job transitions to `.completed` (Review Focus #3).
6. `sbatchSpoolingLineageDistinguishesPreFixFromPostFix` — with `scriptModified == true` and `fixCompletedAt = T`: pre-fix task (`submitTime < T`, `startTime >= T`) triggers direct `sbatch` without advancing `currentRound` (Review Focus #2); resubmitted job failing opens Round 2 (`currentRound == 2`) resuming `agentSessionID`; failing a second time enters `.needsHumanAttention`.
7. `skipSuppressesRemainingArrayTasksWhileAllowingNewSubmission` — `skip` on `123_0` suppresses sibling `123_1` (`suppressedCount == 1`, still 1 session), while job `200` (`submitTime > suppressedBeforeSubmitTime`) opens a fresh Round 1 session.
8. `manualDebugAllowsTimeoutAndOomWithNoCountdown` — `startManualDebug` on `.timeout` with `autoDebugEnabled == false` enters `.awaitingUserChoice(deadline: nil, isManual: true)`.

- [ ] **Step 2: Run test to verify it fails**

Run CLT `swift test --filter AutoDebugCoordinatorTests`. Expected: FAIL.

- [ ] **Step 3: Implement `Sources/SlurmMonitorCore/AutoDebug/AutoDebugCoordinator.swift`**

Implement the state machine cleanly with helper methods for:
- Baseline seeding (`seenEndedJobIDs` updates without alerting when `!settings.autoDebugEnabled` or first-seen cluster / feature flip).
- Eligibility inspection via `SlurmJobInspector` for unseen eligible `FAILED` jobs.
- Routing inspected `FailedTaskSpec` against active/suppressed sessions per `SessionKey`:
  - Matches active `.skipped` / `.needsHumanAttention` suppression (`suppressedArrayMasterIDs` or `submitTime <= suppressedBeforeSubmitTime`) → increment `suppressedCount` cleanly.
  - Otherwise if an open un-dismissed session exists: check **post-fix** predicate (`resubmittedJobIDs.contains` || `submitTime >= fixCompletedAt` || `!scriptModified && startTime >= fixCompletedAt`). Pre-fix siblings attach (and resubmit directly if fix is already live); post-fix failures advance Round 2 or transition to `.needsHumanAttention`.
  - Otherwise archive any prior terminal session for that `SessionKey` and create a fresh Round 1 session in `.awaitingUserChoice` (posting `AutoDebugNotification`).
- Executing `chooseAgent` (`preflightChecking` → `launchRoundScript`), `pollActiveRuns` (`pollScript` → if `fixed` and new pre-fix `attachedTasks` arrived mid-run, submit them via `SbatchCommandBuilder.buildResubmitPlan` + `RemoteDebugRunner.submitCommandsScript` before sending `SummaryMailer` once → persist state), `tick` (handles `deadline <= now()`), `cancelRun`, `approveBatchResubmit`, `revertFix`, `resendEmail`, `startManualDebug`, and `sendTestEmail`. Always persist state after mutations via `store.save(...)`.

- [ ] **Step 4: Run tests to verify pass**

Run CLT `swift test --filter AutoDebugCoordinatorTests`. Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git -C /Users/mac/Documents/github_repo/compute_canda_job_monitor/.worktrees/failed-job-postprocessing add \
  Sources/SlurmMonitorCore/AutoDebug/AutoDebugCoordinator.swift \
  Tests/SlurmMonitorCoreTests/AutoDebugCoordinatorTests.swift && \
git -C /Users/mac/Documents/github_repo/compute_canda_job_monitor/.worktrees/failed-job-postprocessing commit -m "feat(core): implement AutoDebugCoordinator state machine and lineage"
```

---

### Task 7: Notifications, UI (`Overview`, `Debug`, `Settings`, `Panel`), `AppEnvironment`, & Full Verification

**Files:**
- Create: `Sources/SlurmMonitorApp/Platform/UserNotificationPresenter.swift`
- Create: `Sources/SlurmMonitorApp/Views/DebugTab.swift`
- Modify: [`Sources/SlurmMonitorApp/AppEnvironment.swift`](../../Sources/SlurmMonitorApp/AppEnvironment.swift#L46-L295)
- Modify: [`Sources/SlurmMonitorApp/Views/PanelView.swift`](../../Sources/SlurmMonitorApp/Views/PanelView.swift#L5-L143)
- Modify: [`Sources/SlurmMonitorApp/Views/OverviewTab.swift`](../../Sources/SlurmMonitorApp/Views/OverviewTab.swift#L5-L176)
- Modify: [`Sources/SlurmMonitorApp/Views/SettingsView.swift`](../../Sources/SlurmMonitorApp/Views/SettingsView.swift#L6-L71)
- Create: `Tests/SlurmMonitorCoreTests/AutoDebugIntegrationTests.swift`

**Interfaces:**
- Consumes: `AutoDebugCoordinator`, `DebugSession`, `Dashboard.recentFailures`, `AppSettings`, `HimalayaMailer`
- Produces:
  - `AppPaths.debugSessions` (`~/.slurm-monitor/debug-sessions.json`)
  - `UserNotificationPresenter.requestAuthorizationIfBundled()` and `UserNotificationPresenter.post(_ notification: AutoDebugNotification)` (strictly guarded on `Bundle.main.bundleURL.pathExtension == "app"`)
  - `AppEnvironment.autoDebug: AutoDebugCoordinator` + adaptive 1 s countdown / 10 s remote-poll task loop + `autoDebug.reconcile(...)` hooked cleanly into `refreshAll` / `refresh` completion
  - Updated `PanelView` (`Overview | Jobs | Debug | Clusters` + badge), `OverviewTab` (banner + `Recently ended` `Debug…`), `DebugTab` (session cards + controls + `Recent ended failures (7d)`), `SettingsView` (`Auto-Debug` section)

- [ ] **Step 1: Write failing integration test in `Tests/SlurmMonitorCoreTests/AutoDebugIntegrationTests.swift`**

```swift
import Foundation
import Testing
@testable import SlurmMonitorCore

@MainActor
@Test func endToEndMonitorPollTriggersChoiceAutoLaunchEmailAndCompletion() async throws {
    // 1. Wire MonitorModel + AutoDebugCoordinator with FakeTransport, FakeRunner (himalaya), mock Clock, temp ClusterStore & DebugSessionStore.
    // 2. Refresh 1 returns initial failed job "700" -> baseline seeded, #expect(coordinator.sessions.isEmpty), #expect(notifications.isEmpty).
    // 3. Refresh 2 adds FAILED "777_0" + NODE_FAIL "778" -> #expect(coordinator.sessions.count == 1), #expect(coordinator.sessions[0].attachedTasks.map(\.jobID) == ["777_0"]), #expect(notifications.count == 1).
    // 4. Advance clock +181s -> call coordinator.tick(...) -> #expect(preflight & launch scripts ran on FakeTransport), #expect(phase matches .debugging(.codex, round: 1, ...)).
    // 5. Poll active runs with status.json state="fixed" + resubmittedJobIds=["779"] -> #expect(fakeRunner.calls.contains(where: { $0.args.contains("send") })), #expect(coordinator.sessions[0].resubmittedJobIDs == ["779"]).
    // 6. Refresh 3 reports "779" COMPLETED -> #expect(phase matches .completed).
}
```

- [ ] **Step 2: Run integration test to verify it fails**

Run CLT `swift test --filter AutoDebugIntegrationTests`. Expected: FAIL.

- [ ] **Step 3: Implement `UserNotificationPresenter.swift`, `DebugTab.swift`, and wire `AppEnvironment.swift`, `PanelView.swift`, `OverviewTab.swift`, and `SettingsView.swift`**

1. `UserNotificationPresenter.swift`: checks `Bundle.main.bundleURL.pathExtension == "app"` before accessing `UNUserNotificationCenter.current()`; sets notification title/body/sound cleanly.
2. `AppEnvironment.swift`: adds `debugSessions` path; instantiates `AutoDebugCoordinator`; forwards `autoDebug.objectWillChange` to `AppEnvironment`; calls `await autoDebug.reconcile(clusters: model.clusters, settings: settings)` after refreshes and once at bootstrap on cached state (to seed baseline IDs and resume persisted timers); starts/cancels an adaptive loop that ticks every 1 s when `autoDebug.hasPendingCountdowns` and polls remote runs every 10 s when `autoDebug.hasActiveRemoteRuns`; requests notification authorization when `settings.autoDebugEnabled` switches to `true`.
3. `PanelView.swift`: adds `case debug = "Debug"` after `.jobs` in `PanelTab`; shows badge count on the `Debug` segment when `env.autoDebug.attentionCount > 0`.
4. `OverviewTab.swift`: renders `AutoDebugOverviewBanner` above `totalsCard` whenever `!env.autoDebug.bannerSessions.isEmpty` (`awaitingUserChoice` countdown + `[Fix with Codex]` / `[Fix with Grok]` / `[Skip]`, `agentUnavailable` error/remediation + `[Switch]`/`[Retry]`/`[Skip]`, `debugging` progress indicator, `needsHumanAttention` alert); adds subtle `Debug…` action button on eligible `Recently ended` rows. (Keep `JobsTab.swift` untouched for active/pending jobs.)
5. `DebugTab.swift`: lists `env.autoDebug.activeSessions` and collapsible `env.autoDebug.historySessions` with phase pills, agent/round tags, attached failed job IDs, expandable root cause / modified files / diff excerpt / resubmitted job IDs / email status, and action buttons (`Fix with Codex`, `Fix with Grok`, `Skip`, `Cancel`, `Switch Agent`, `Retry`, `Approve Resubmit`, `Revert Fix`, `Resend Email`, `Dismiss`), plus collapsible `Recent ended failures (7d)` section populated from `dashboard.recentFailures` with manual `Debug…`.
6. `SettingsView.swift`: wraps content in a compact scrollable container (fitting comfortably in the popover) and adds an `Auto-Debug` section exposing `Auto-debug failed jobs` toggle, `Default agent` picker, `Choice timeout` stepper (1–10 min), `Max rounds` stepper (1–3), `Allow unsandboxed Codex on restricted clusters` toggle, `Notification email` field, `Himalaya account` field, `himalaya` binary status indicator, and `[Send Test Email]` button.

- [ ] **Step 4: Run integration tests, strict concurrency build, full test suite, and `.app` bundle build**

Run inside `.worktrees/failed-job-postprocessing`:
```bash
swift build --package-path /Users/mac/Documents/github_repo/compute_canda_job_monitor/.worktrees/failed-job-postprocessing -Xswiftc -strict-concurrency=complete && \
swift test --package-path /Users/mac/Documents/github_repo/compute_canda_job_monitor/.worktrees/failed-job-postprocessing \
  --enable-swift-testing --disable-xctest \
  -Xswiftc -F -Xswiftc /Library/Developer/CommandLineTools/Library/Developer/Frameworks \
  -Xlinker -F -Xlinker /Library/Developer/CommandLineTools/Library/Developer/Frameworks \
  -Xlinker -rpath -Xlinker /Library/Developer/CommandLineTools/Library/Developer/Frameworks \
  -Xlinker -rpath -Xlinker /Library/Developer/CommandLineTools/Library/Developer/usr/lib && \
/Users/mac/Documents/github_repo/compute_canda_job_monitor/.worktrees/failed-job-postprocessing/scripts/build-app.sh
```
Expected: `Build complete!`, all existing 96 tests + all new AutoDebug tests pass (`0` failures), and `build-app.sh` produces a valid signed `build/Slurm Monitor.app`.

- [ ] **Step 5: Commit**

```bash
git -C /Users/mac/Documents/github_repo/compute_canda_job_monitor/.worktrees/failed-job-postprocessing add \
  Sources/SlurmMonitorApp \
  Tests/SlurmMonitorCoreTests/AutoDebugIntegrationTests.swift && \
git -C /Users/mac/Documents/github_repo/compute_canda_job_monitor/.worktrees/failed-job-postprocessing commit -m "feat(app): integrate Auto-Debug UI, notifications, and settings"
```
