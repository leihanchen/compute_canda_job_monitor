# Cross-Cluster Job Resubmission Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** When a monitored Slurm job (or whole job array) stays pending on one cluster longer than a user-chosen wait interval, copy its repository to the best other logged-in cluster with Globus, submit the same job there, keep both queued, and cancel whichever is still waiting as soon as the other starts. Every failed step posts a macOS notification and can optionally email the user.

**Architecture:** Add a UI-free `Resubmit/` module to `SlurmMonitorCore` beside `AutoDebug/`: `ResubmitModels` (persisted move state and `ResubmitStore`), `ResubmitParsers` (`sbatch --test-only`, `diskusage_report`), `GlobusTransfer` (Mac `globus` CLI through `CommandRunner`), `ResubmitRemote` (remote script builders and parsers over `ClusterTransport`), `TargetPicker`, `ResubmitEligibility` / `RaceDecision`, and an `@MainActor ResubmitCoordinator` driven by `AppEnvironment.reconcile` exactly like `AutoDebugCoordinator`. Extend `SlurmMonitorApp` with `AppPaths` entries, a short poll loop, a Settings section, and a Jobs-tab badge with **Cancel move**. Real command output is captured once as test fixtures (Task 1) and the parsers are checked against it.

**Tech Stack:** Swift 6.3 toolchain (Command Line Tools only, no Xcode), SwiftPM (`swift-tools-version: 6.0`, `.macOS(.v14)`, `swiftLanguageModes: [.v5]`), SwiftUI/AppKit, Combine, Swift Testing (`import Testing`), OpenSSH `BatchMode=yes` via the existing `ClusterTransport`, and the Mac `globus` CLI (`globus-cli`) via `CommandRunner`.

**Spec:** [`docs/superpowers/specs/2026-12-05-cross-cluster-resubmission-design.md`](../specs/2026-12-05-cross-cluster-resubmission-design.md)

## Global Constraints

- **Worktree isolation:** Perform all edits, builds, tests, and commits exclusively inside `/Users/mac/Documents/github_repo/compute_canda_job_monitor/.worktrees/cross-cluster-resubmission` on branch `feature/cross-cluster-resubmission`. Never modify the root checkout on `main`. **Never push, force-push, or open a PR** from this plan; stop after the last commit and ask Yu Chu.
- **Test framework:** The repo uses **Swift Testing** (`import Testing`, `@Test`, `#expect`), not XCTest, so every test below is Swift Testing and sits in `Tests/SlurmMonitorCoreTests/`. Filters match on the test file name, so `--filter ResubmitSettingsTests` runs everything in `ResubmitSettingsTests.swift`.
- **CLT test command (no Xcode installed).** Define this once per shell; every "Run" step below calls it as `swt --filter <FileName>`. With full Xcode, plain `swift test --filter <FileName>` is equivalent.
  ```bash
  export WT=/Users/mac/Documents/github_repo/compute_canda_job_monitor/.worktrees/cross-cluster-resubmission
  swt() {
    swift test --package-path "$WT" \
      --enable-swift-testing --disable-xctest \
      -Xswiftc -F -Xswiftc /Library/Developer/CommandLineTools/Library/Developer/Frameworks \
      -Xlinker -F -Xlinker /Library/Developer/CommandLineTools/Library/Developer/Frameworks \
      -Xlinker -rpath -Xlinker /Library/Developer/CommandLineTools/Library/Developer/Frameworks \
      -Xlinker -rpath -Xlinker /Library/Developer/CommandLineTools/Library/Developer/usr/lib \
      "$@"
  }
  ```
- **Expected outputs:** the test counts and failure texts below were measured with a Swift 6.3 toolchain on Linux against exactly these sources (Core code only; the SwiftUI and `AppEnvironment` edits can only be built on macOS). The 8 `fixture…` tests were counted but could not pass there, since the real captures come from Task 1; they pass once the fixtures are in place. macOS prints the same `✔ Test run with N tests in 0 suites passed after …` line; only timings differ. "Expected: FAIL" before an implementation step means a compile error naming the missing type (`cannot find 'X' in scope`) unless stated otherwise.
- **Fixtures first:** No parser may be trusted until its captured sample exists (Task 1). If a real sample disagrees with a parser or synthetic test in Tasks 4–6, change the parser **and** its synthetic test to match the sample, say so in the commit message, and continue. Never edit a fixture to make a test pass.
- **Remote scripts:** `ClusterTransport.run` runs `bash -l -s` over SSH and **throws on a non-zero exit**. Every remote script therefore ends with `echo '@@END'`, reports problems as `@@ERR ...` text, and the Swift side parses markers. A missing `@@END` means "output was cut off" and parses to `nil`.
- **Safety rules (spec anti-goals):** never pass a delete option to Globus; never `scancel` the original before the copy has been accepted and both sides are queued; only probe (`sbatch --test-only`, `diskusage_report`) clusters whose `ClusterView.status == .live`; never open a login or MFA prompt from a background path; never treat a Slurm *error* as "job is gone".
- **Privacy:** no Globus tokens, no collection UUIDs, no SMTP secrets, and no personal email addresses in source or git defaults. Collection IDs live only in `~/.slurm-monitor/globus-collections.json`. Fixtures are redacted by the capture scripts (username, PI allocation names, email).
- **Defaults & caps:** `autoResubmitEnabled = false`, wait interval `24h`, `emailResubmitFailuresEnabled = false`, quota margins 1 GiB and 1,000 files, Globus stall window 30 minutes, short poll 30 s, store retention 30 terminal records / 14 days. A test-only wait override exists as the environment variable `SLURM_MONITOR_RESUBMIT_WAIT_SECONDS` (not a Settings option).
- **Commits:** one commit per task, on the feature branch only. Never `git push`.

## Review Focus

1. **Restart safety (anti-goal: second transfer or second `sbatch`).** The Globus task id is persisted before the step counts as started (Task 9); a restarted `.transferring` move polls the same task; the submit script reuses a job already tagged `--comment=smon-move:<uuid>` (Tasks 6 and 9).
2. **Never cancel the original early.** No `scancel` exists before `.racing`; a rejected or failed submit leaves the original untouched (tests in Tasks 9 and 10).
3. **Start estimates across clusters.** Wait is `--test-only` start minus *that cluster's own* `date`, so clusters in different time zones rank correctly (Task 7).
4. **Unknown is not gone.** A Slurm error while looking up a job parses to `nil` (retry), never `.gone` (which would end the race with both copies still queued) (Task 6).
5. **Paths are mapped by storage root, not mirrored.** The repository's logical path (what the user sees, for example `/project/def-pi/...`, derived from `WorkDir`) is classified as home, project or scratch on the source cluster and re-rooted onto the same root on the destination (`/home/leihan/x` on one cluster becomes `/home/l/leihan/x` on another). The physical `realpath` root is used for sizing and as an alias when classifying; a path outside every root is never resubmitted (Tasks 6, 7 and 9).
6. **`--comment` override.** The idempotency tag is inserted after the user's own flags so a user `--comment` cannot hide it (Task 6).

---

## File Structure

```text
scripts/
  capture-cluster-fixtures.sh                   # run on a cluster login node; captures real command output
  capture-globus-fixtures.sh                    # run on the Mac; captures real globus CLI output
Package.swift                                   # exclude Tests/.../Fixtures from the test target
Sources/SlurmMonitorCore/
  Model/AppSettings.swift                       # add ResubmitWaitInterval + 3 fields + shouldEmailResubmitFailures
  Resubmit/
    ResubmitModels.swift                        # ResubmitStep, ResubmitSide, ResubmitMove, PersistedResubmitState, ResubmitStore
    ResubmitParsers.swift                       # TestOnlyResult, SbatchTestOnlyParser, DiskUsageRow, DiskUsageReportParser
    GlobusTransfer.swift                        # GlobusError, statuses, GlobusCollections, GlobusOutputParser, GlobusTransferring, GlobusTransfer
    ResubmitRemote.swift                        # remote script builders/parsers, storage roots + PathMapping, ResubmitPaths (mapping, submit command, outside-path scan)
    TargetPicker.swift                          # PickRequest, TargetSelection, TargetPickError, TargetPicker
    ResubmitEligibility.swift                   # EligibleJob, ResubmitEligibility, RaceAction, RaceDecision
    ResubmitCoordinator.swift                   # @MainActor pipeline: inspect, pick, transfer, submit, race, cancel, failure reporting
Sources/SlurmMonitorApp/
  AppEnvironment.swift                          # AppPaths entries, construct ResubmitCoordinator, 30 s poll loop, reconcile hooks
  Views/SettingsView.swift                      # Cross-cluster resubmission section + Globus sign-in row
  Views/JobsTab.swift                           # badge linking original and copy, Cancel move button
Tests/SlurmMonitorCoreTests/
  Fixtures/                                     # real captured samples + README.md (Task 1)
  ResubmitFixtures.swift                        # ResubmitFixture.text(_:) loader
  ResubmitRig.swift                             # fakes + scripted remote world for coordinator tests
  ResubmitSettingsTests.swift
  ClusterStoreTests.swift                       # one added legacy-settings test
  ResubmitModelsTests.swift
  ResubmitParsersTests.swift
  GlobusTransferTests.swift
  ResubmitRemoteTests.swift
  TargetPickerTests.swift
  ResubmitEligibilityTests.swift
  ResubmitCoordinatorTests.swift
  ResubmitRaceTests.swift
```

---

## Task 1: Capture real samples as fixtures (manual step for Yu Chu)

**Why this comes first:** the spec marks four things "verify, do not guess": the `sbatch --test-only` output, the `diskusage_report` layout, the exact `globus` flags and JSON shape, and the collection mapping. The parsers in Tasks 4–6 are written for formats we believe in; these captures are the ground truth they are checked against.

**Files:**
- Create: `scripts/capture-cluster-fixtures.sh`, `scripts/capture-globus-fixtures.sh`, `Tests/SlurmMonitorCoreTests/Fixtures/README.md`
- Modify: `Package.swift`
- Create (captured, by hand): the 15 files listed in Step 6

**Interfaces:**
- Consumes: nothing.
- Produces: `Tests/SlurmMonitorCoreTests/Fixtures/{diskusage-report.txt, cluster-now.txt, sbatch-test-only-ok.txt, sbatch-test-only-rejected.txt, squeue-sample.txt, scontrol-show-pending-job.txt, side-state-pending.txt, side-state-finished.txt, side-state-unknown.txt, globus-version.txt, globus-whoami.txt, globus-transfer-help.txt, globus-transfer-submit.json, globus-task-show-active.json, globus-task-show-succeeded.json}` and `~/.slurm-monitor/globus-collections.json` (outside git).

- [ ] **Step 1: Create the cluster capture script** at `scripts/capture-cluster-fixtures.sh`:


```bash
#!/usr/bin/env bash
# Run this ON a cluster login node (rorqual, nibi, fir, ...). It captures real output of the exact
# commands the app will run, so the parsers are written against reality instead of guesses.
#
#   ACCOUNT=def-yourpi PENDING_JOB_ID=1234567 ./capture-cluster-fixtures.sh
#
# ACCOUNT          your Slurm account (omit if the cluster does not require --account for sbatch)
# PENDING_JOB_ID   a job of yours that is currently PENDING (see README: submit a held job)
# SMON_FIXTURE_DIR output directory (default: ./smon-fixtures)
set -u

OUT="${SMON_FIXTURE_DIR:-$PWD/smon-fixtures}"
mkdir -p "$OUT"

# Replace your username and PI/allocation names so the files are safe to commit.
redact() {
    sed -E \
        -e "s#/home/${USER}#/home/tester#g" \
        -e "s/\\b${USER}\\b/tester/g" \
        -e 's/\b(def|rrg|rpp|ctb|aip)-[A-Za-z0-9_-]+/\1-pi/g'
}

save() {
    # save <file> <command...>: run the command, merge stderr, redact, write to $OUT/<file>
    local file="$1"
    shift
    "$@" 2>&1 | redact > "$OUT/$file"
    echo "wrote $OUT/$file ($(wc -l < "$OUT/$file") lines)"
}

side_state() {
    # Same commands as ResubmitRemote.sideStateScript, for one job id.
    local id="$1"
    echo '@@SQUEUE'
    squeue -h -j "$id" -o '%i|%T|%S' 2>&1 || true
    echo '@@SACCT'
    sacct -j "$id" -X -n -P -o JobID,State,Start 2>&1 || true
    echo '@@END'
}

account_flag=()
if [ -n "${ACCOUNT:-}" ]; then account_flag=("--account=${ACCOUNT}"); fi

# Resources the app copies from the pending job (partition is deliberately omitted).
test_only_args=(--test-only --time=0-01:00:00 --nodes=1 --ntasks=1 --cpus-per-task=1 --mem=1G)

save diskusage-report.txt diskusage_report
save cluster-now.txt date +%Y-%m-%dT%H:%M:%S
save sbatch-test-only-ok.txt sbatch "${test_only_args[@]}" ${account_flag[@]+"${account_flag[@]}"} --wrap=true
save sbatch-test-only-rejected.txt sbatch "${test_only_args[@]}" --account=smon-not-a-real-account --wrap=true
save squeue-sample.txt squeue -u "$USER" -h -o '%i|%j|%T|%P|%a|%M|%l|%D|%C|%m|%b|%R|%V|%S|%Z'

if [ -n "${PENDING_JOB_ID:-}" ]; then
    save scontrol-show-pending-job.txt scontrol show job -o "$PENDING_JOB_ID"
    save side-state-pending.txt side_state "$PENDING_JOB_ID"
else
    echo "PENDING_JOB_ID not set: skipped scontrol-show-pending-job.txt and side-state-pending.txt" >&2
fi

FINISHED_JOB_ID=$(sacct -u "$USER" -X -n -P -S now-7days -s CD -o JobID 2>/dev/null | head -n 1)
if [ -n "$FINISHED_JOB_ID" ]; then
    save side-state-finished.txt side_state "$FINISHED_JOB_ID"
else
    echo "No completed job in the last 7 days: skipped side-state-finished.txt (rerun after any job completes)" >&2
fi
# Job 1 can exist in a cluster's accounting history, so use an id that was never handed out.
save side-state-unknown.txt side_state 67108000

echo
echo "Done. Review every file for anything private, then copy them into"
echo "Tests/SlurmMonitorCoreTests/Fixtures/ in the worktree."
```

- [ ] **Step 2: Create the Globus capture script** at `scripts/capture-globus-fixtures.sh`:


```bash
#!/usr/bin/env bash
# Run this ON YOUR MAC after `globus login`. It runs the exact `globus` commands the app will run,
# on a tiny throwaway directory, and saves the real output.
#
#   SRC_COLLECTION=<uuid> DST_COLLECTION=<uuid> \
#   SRC_PATH=/home/<you>/smon-probe DST_PATH=/home/<you>/smon-probe \
#   ./capture-globus-fixtures.sh
#
# SRC_PATH must be a tiny directory (one small file) that already exists on the source collection.
# SMON_FIXTURE_DIR output directory (default: ./smon-fixtures)
set -u

: "${SRC_COLLECTION:?set SRC_COLLECTION}" "${DST_COLLECTION:?set DST_COLLECTION}"
: "${SRC_PATH:?set SRC_PATH}" "${DST_PATH:?set DST_PATH}"

OUT="${SMON_FIXTURE_DIR:-$PWD/smon-fixtures}"
mkdir -p "$OUT"
GLOBUS="${GLOBUS:-$(command -v globus || true)}"
if [ -z "$GLOBUS" ]; then echo "globus CLI not found (pip install globus-cli, or set GLOBUS=/path)" >&2; exit 1; fi

redact() {
    sed -E \
        -e "s#/home/${USER}#/home/tester#g" \
        -e 's/[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}/me@example.com/g'
}

"$GLOBUS" version 2>&1 | redact > "$OUT/globus-version.txt"
"$GLOBUS" whoami 2>&1 | redact > "$OUT/globus-whoami.txt"
"$GLOBUS" transfer --help 2>&1 | redact > "$OUT/globus-transfer-help.txt"

# Exactly the arguments GlobusTransfer.startTransfer uses.
"$GLOBUS" transfer --recursive --sync-level checksum --label smon-fixture-capture --format json \
    "$SRC_COLLECTION:$SRC_PATH" "$DST_COLLECTION:$DST_PATH" 2>&1 | redact > "$OUT/globus-transfer-submit.json"
echo "submit output:"
cat "$OUT/globus-transfer-submit.json"

TASK_ID=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["task_id"])' "$OUT/globus-transfer-submit.json" 2>/dev/null || true)
if [ -z "$TASK_ID" ]; then
    echo "No task_id in the submit output. If it mentions consent or a session requirement, keep the file as-is" >&2
    echo "and tell the agent: the plan needs a consent-handling branch." >&2
    exit 1
fi

"$GLOBUS" task show --format json "$TASK_ID" 2>&1 | redact > "$OUT/globus-task-show-active.json"
echo "first task status:"
cat "$OUT/globus-task-show-active.json"

for _ in $(seq 1 60); do
    "$GLOBUS" task show --format json "$TASK_ID" 2>&1 | redact > "$OUT/globus-task-show-succeeded.json"
    if grep -q '"SUCCEEDED"' "$OUT/globus-task-show-succeeded.json"; then
        echo "task SUCCEEDED"
        break
    fi
    sleep 10
done

echo
echo "Done. If globus-task-show-active.json already says SUCCEEDED, that is fine (the transfer was tiny)."
echo "Copy the files into Tests/SlurmMonitorCoreTests/Fixtures/ in the worktree."
```

- [ ] **Step 3: Exclude fixtures from the test target and document them.**

In `Package.swift`, change the test target to:

```swift
        .testTarget(
            name: "SlurmMonitorCoreTests",
            dependencies: ["SlurmMonitorCore"],
            exclude: ["Fixtures"]
        )
```

Create `Tests/SlurmMonitorCoreTests/Fixtures/README.md`:

```markdown
# Captured samples

Real output captured by `scripts/capture-cluster-fixtures.sh` (on a cluster login node) and
`scripts/capture-globus-fixtures.sh` (on the Mac). Tests read these files through
`ResubmitFixture.text(_:)`. Files are redacted (username, PI allocation, email); do not hand-edit them
to make a test pass. If a cluster's real output changes, re-capture and update the parser instead.

| File | Produced by | Used by |
|---|---|---|
| `diskusage-report.txt` | `diskusage_report` | `DiskUsageReportParser` |
| `sbatch-test-only-ok.txt`, `sbatch-test-only-rejected.txt` | `sbatch --test-only ...` | `SbatchTestOnlyParser` |
| `cluster-now.txt` | `date +%Y-%m-%dT%H:%M:%S` | reference for the `@@NOW` probe section |
| `squeue-sample.txt` | the app's own `squeue -o` format | job-id shapes (`ResubmitEligibility.masterID`), `ResubmitEligibility.eligibleJobs` via `SlurmQuery.parse` |
| `scontrol-show-pending-job.txt` | `scontrol show job -o <pending id>` | confirms `SubmitLine=` exists for pending jobs |
| `side-state-pending.txt`, `side-state-finished.txt`, `side-state-unknown.txt` | `ResubmitRemote.sideStateScript` commands | `ResubmitRemote.parseSideState` |
| `globus-version.txt`, `globus-whoami.txt`, `globus-transfer-help.txt` | `globus version` (this CLI has no `--version`), `globus whoami`, `globus transfer --help` | reference for flags |
| `globus-transfer-submit.json` | `globus transfer ... --format json` | `GlobusOutputParser.parseSubmit` |
| `globus-task-show-active.json`, `globus-task-show-succeeded.json` | `globus task show --format json` | `GlobusOutputParser.parseTask` |
| `storage-roots-tamia.txt`, `storage-roots-nibi.txt` | `ResubmitRemote.storageRootsScript` over `ssh <cluster> bash -l -s` | `parseStorageRoots`, `ResubmitPaths.mapping` |
| `candidate-probe.txt` | `ResubmitRemote.candidateProbeScript` on tamia (`sbatch --test-only` is a dry run) | `parseCandidateProbe` |

Redaction: Globus identity, collection, endpoint and task IDs are replaced by placeholder UUIDs (`00000000-0000-4000-8000-...`), the Globus username by `u_testuser`, the Unix uid by `1000000`; the capture scripts already replace the cluster username (`tester`), the allocation (`aip-pi`) and email addresses.

`side-state-unknown.txt` uses job id 67108000: the first capture used id 1, which exists in the cluster's accounting history and parsed as a started job.

The `storage-roots-*` and `candidate-probe.txt` samples are redacted with the same rules (`leihan`→`tester`, allocations→`<prefix>-pi`, physical project numbers→`6000000`).

`side-state-finished.txt` is a completed one-minute probe job (`smon-probe`, job 910957) captured after no finished job was in the 7-day window of the original capture.

Optional: capture a second cluster into `Fixtures/<cluster-name>/` (same file names). Tests only read the
top-level files; the second set is for comparing formats between clusters.
```

- [ ] **Step 4: Verify the package still builds and commit the scripts.**

Run:

```bash
cd "$WT" && chmod +x scripts/capture-cluster-fixtures.sh scripts/capture-globus-fixtures.sh \
  && bash -n scripts/capture-cluster-fixtures.sh && bash -n scripts/capture-globus-fixtures.sh \
  && swift build 2>&1 | tail -3
```
Expected: no output from `bash -n`, then `Build complete!`.

Commit:

```bash
cd "$WT" && git add Package.swift scripts/capture-cluster-fixtures.sh scripts/capture-globus-fixtures.sh Tests/SlurmMonitorCoreTests/Fixtures/README.md \
  && git commit -m "chore(resubmit): add fixture capture scripts and exclude Fixtures from the test target"
```

- [ ] **Step 5 (MANUAL, Yu Chu): capture cluster samples.** Pick the cluster you use most (call it `<cluster>`; do it a second time on another cluster if you can).
  1. Copy the script to the cluster: `scp "$WT/scripts/capture-cluster-fixtures.sh" <cluster>:~/`.
  2. On the cluster, create a **held** array job so something is pending without ever running (replace the account; drop `--account` if the cluster does not need it):
     ```bash
     sbatch --hold --array=0-3%1 --time=0-00:05:00 --nodes=1 --ntasks=1 --account=def-yourpi --wrap='sleep 1'
     ```
     Note the printed job id.
  3. Run `ACCOUNT=def-yourpi PENDING_JOB_ID=<that id> bash ~/capture-cluster-fixtures.sh`. If you have no completed job in the last 7 days, it skips `side-state-finished.txt`; run any tiny job (`sbatch --wrap=true`), wait for it to finish, and run the script again.
  4. Cancel the held job: `scancel <that id>`.
  5. Copy `~/smon-fixtures/` back to the Mac and read every file once for anything private.

- [ ] **Step 6 (MANUAL, Yu Chu): capture Globus samples.**
  1. Make sure the CLI works: `globus login` (browser sign-in), then `globus whoami`.
  2. Find each cluster's collection UUID in the Globus web app (Collections, search for the cluster name). Create `~/.slurm-monitor/globus-collections.json` — keys are the cluster names exactly as shown in Slurm Monitor (matching is case-insensitive):
     ```json
     {"collections": {"rorqual": "<collection-uuid>", "nibi": "<collection-uuid>"}}
     ```
     This file stays outside git.
  3. On the source cluster create a tiny probe directory: `mkdir -p ~/smon-probe && echo hello > ~/smon-probe/hello.txt`.
  4. On the Mac run:
     ```bash
     SRC_COLLECTION=<source-uuid> DST_COLLECTION=<destination-uuid> \
     SRC_PATH=/home/<you>/smon-probe DST_PATH=/home/<you>/smon-probe \
     bash "$WT/scripts/capture-globus-fixtures.sh"
     ```
  5. If the submit step fails with a consent or session message, **stop**: keep `globus-transfer-submit.json` as written and tell the agent. The plan then needs a consent-handling branch in `GlobusTransfer.startTransfer` before Task 5 continues.

- [ ] **Step 7: Copy the captured files into the repo and review them against the draft parsers.**

Copy the files from both capture runs into `Tests/SlurmMonitorCoreTests/Fixtures/`, then run:

```bash
cd "$WT" && ls Tests/SlurmMonitorCoreTests/Fixtures | sort
```
Expected: the 15 files listed under "Produces" plus `README.md`.

Read each file once and answer these questions in your task notes (the answers decide whether Tasks 4–6 need parser tweaks):
- `diskusage-report.txt`: is each data row `<mount> (<scope>) <used>/<quota> <files>/<files-quota>`? Which units appear (`B`, `kB`, `MB`, `GB`, `TB`, with or without a space)? Does the project row's scope contain the allocation name (for example `def-pi`)?
- `sbatch-test-only-ok.txt`: does it contain `to start at YYYY-MM-DDTHH:MM:SS`? Is the account argument accepted without `--partition`?
- `sbatch-test-only-rejected.txt`: is the error text on stderr merged into the same stream, and does it contain the word `error`?
- `squeue-sample.txt`: what does a pending array row's job id look like (`123_[0-3%1]`)?
- `scontrol-show-pending-job.txt`: does it contain `SubmitLine=` and `JobState=PENDING`?
- `side-state-*.txt`: what does `squeue -j` print for a finished or unknown job (expected: `slurm_load_jobs error: Invalid job id specified`)?
- `globus-transfer-submit.json`: keys `task_id` and `code`? `globus-task-show-*.json`: keys `status`, `bytes_transferred`, `files_transferred`, `nice_status`, `fatal_error.description`? Does `globus-transfer-help.txt` list `--recursive`, `--sync-level`, `--label`, and `--format`?

Any "no" is not a blocker: Tasks 4–6 say exactly where to adapt.

- [ ] **Step 8: Commit the fixtures.**

```bash
cd "$WT" && git add Tests/SlurmMonitorCoreTests/Fixtures \
  && git commit -m "test(resubmit): add captured cluster and Globus fixtures"
```

---

## Task 2: Settings fields (`AppSettings`)

**Files:**
- Modify: `Sources/SlurmMonitorCore/Model/AppSettings.swift`
- Create: `Tests/SlurmMonitorCoreTests/ResubmitSettingsTests.swift`
- Modify: `Tests/SlurmMonitorCoreTests/ClusterStoreTests.swift`

**Interfaces:**
- Consumes: existing `AppSettings` (`notificationEmail`, memberwise `init`, `CodingKeys`, `init(from:)`).
- Produces:
  - `public enum ResubmitWaitInterval: Int, Codable, CaseIterable, Identifiable, Sendable` (`hours12 = 12 … hours48 = 48`, `seconds`, `displayName`)
  - `AppSettings.autoResubmitEnabled: Bool`, `autoResubmitWaitInterval: ResubmitWaitInterval`, `emailResubmitFailuresEnabled: Bool`
  - `AppSettings.shouldEmailResubmitFailures: Bool` (checkbox on **and** a non-blank `notificationEmail`)
  - `public struct ProjectGroupPairing: Codable, Equatable, Sendable` (`groupsByCluster: [String: String]`, `pairedGroup(for:from:to:)`) and `AppSettings.projectGroupPairings: [ProjectGroupPairing]` (default empty): the same allocation under a different project group name on each cluster, for example `nibi: def-wangcs` = `tamia: aip-wangcs`. Cluster names match case-insensitively, like `GlobusCollections`.

- [ ] **Step 1: Write the failing tests.** Create `Tests/SlurmMonitorCoreTests/ResubmitSettingsTests.swift`:


```swift
import Foundation
import Testing
@testable import SlurmMonitorCore

@Test func resubmitSettingsDefaultToOffWith24Hours() {
    let settings = AppSettings()

    #expect(settings.autoResubmitEnabled == false)
    #expect(settings.autoResubmitWaitInterval == .hours24)
    #expect(settings.emailResubmitFailuresEnabled == false)
}

@Test func resubmitSettingsDecodeFromJSONWithoutTheNewKeys() throws {
    let settings = try JSONDecoder().decode(AppSettings.self, from: Data("{}".utf8))

    #expect(settings.autoResubmitEnabled == false)
    #expect(settings.autoResubmitWaitInterval == .hours24)
    #expect(settings.emailResubmitFailuresEnabled == false)
}

@Test func resubmitSettingsRoundTripThroughJSON() throws {
    let original = AppSettings(
        autoResubmitEnabled: true,
        autoResubmitWaitInterval: .hours48,
        emailResubmitFailuresEnabled: true
    )

    let decoded = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(original))

    #expect(decoded.autoResubmitEnabled)
    #expect(decoded.autoResubmitWaitInterval == .hours48)
    #expect(decoded.emailResubmitFailuresEnabled)
}

@Test func resubmitWaitIntervalOffersFiveChoicesInSeconds() {
    #expect(ResubmitWaitInterval.allCases.map(\.rawValue) == [12, 18, 24, 36, 48])
    #expect(ResubmitWaitInterval.hours12.seconds == 43_200)
    #expect(ResubmitWaitInterval.hours48.seconds == 172_800)
}

@Test func resubmitFailureEmailNeedsTheCheckboxAndASavedAddress() {
    #expect(AppSettings(notificationEmail: "me@example.com", emailResubmitFailuresEnabled: true).shouldEmailResubmitFailures)
    #expect(!AppSettings(notificationEmail: "  ", emailResubmitFailuresEnabled: true).shouldEmailResubmitFailures)
    #expect(!AppSettings(notificationEmail: "me@example.com", emailResubmitFailuresEnabled: false).shouldEmailResubmitFailures)
}

@Test func projectGroupPairingsDefaultToEmptyAndDecodeFromOldSettings() throws {
    #expect(AppSettings().projectGroupPairings.isEmpty)

    let old = #"{"autoResubmitEnabled":true,"autoResubmitWaitInterval":36}"#
    let settings = try JSONDecoder().decode(AppSettings.self, from: Data(old.utf8))

    #expect(settings.autoResubmitEnabled)
    #expect(settings.projectGroupPairings.isEmpty)
}

@Test func projectGroupPairingsRoundTripThroughJSON() throws {
    let pairing = ProjectGroupPairing(["nibi": "def-wangcs", "tamia": "aip-wangcs"])
    let original = AppSettings(projectGroupPairings: [pairing])

    let decoded = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(original))

    #expect(decoded.projectGroupPairings == [pairing])
}

@Test func aPairingNamesTheSameAllocationOnEachCluster() {
    let pairing = ProjectGroupPairing(["nibi": "def-wangcs", "tamia": "aip-wangcs"])

    #expect(pairing.pairedGroup(for: "def-wangcs", from: "nibi", to: "tamia") == "aip-wangcs")
    #expect(pairing.pairedGroup(for: "aip-wangcs", from: "tamia", to: "nibi") == "def-wangcs")
    #expect(pairing.pairedGroup(for: "def-other", from: "nibi", to: "tamia") == nil)
    #expect(pairing.pairedGroup(for: "def-wangcs", from: "nibi", to: "rorqual") == nil)
}
```

Append this test to `Tests/SlurmMonitorCoreTests/ClusterStoreTests.swift`, directly after `settingsFromOlderVersionKeepValuesAndDefaultShowInDock` (it covers settings saved by the current production build, which has none of the new keys):


```swift
@Test func settingsFromTheProductionVersionWithoutResubmitKeysStillLoad() throws {
    let suiteName = "ClusterStoreTests.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suiteName))
    defer { defaults.removePersistentDomain(forName: suiteName) }

    let legacy = #"{"refreshIntervalMinutes":12,"autoDebugEnabled":true,"emailNotificationsEnabled":true,"notificationEmail":"me@example.com"}"#
    defaults.set(Data(legacy.utf8), forKey: "appSettings")
    let loaded = AppSettings.load(from: defaults)

    #expect(loaded.refreshIntervalMinutes == 12)
    #expect(loaded.autoDebugEnabled == true)
    #expect(loaded.notificationEmail == "me@example.com")
    #expect(loaded.autoResubmitEnabled == false)
    #expect(loaded.autoResubmitWaitInterval == .hours24)
    #expect(loaded.emailResubmitFailuresEnabled == false)
    #expect(loaded.projectGroupPairings.isEmpty)
}
```

- [ ] **Step 2: Run to verify it fails.**


```bash
swt --filter ResubmitSettingsTests
```
Expected: FAIL (`ResubmitWaitInterval` and the new `AppSettings` members do not exist).

- [ ] **Step 3: Implement.** Make these edits in `Sources/SlurmMonitorCore/Model/AppSettings.swift`.

(a) Insert the interval enum and the pairing struct directly above `/// Global application preferences persisted in `UserDefaults`.`:

```swift
/// How long a job may sit pending on one cluster before automatic cross-cluster resubmission starts.
public enum ResubmitWaitInterval: Int, Codable, CaseIterable, Identifiable, Sendable {
    case hours12 = 12
    case hours18 = 18
    case hours24 = 24
    case hours36 = 36
    case hours48 = 48

    public var id: Int { rawValue }

    public var seconds: TimeInterval {
        TimeInterval(rawValue) * 3_600
    }

    public var displayName: String {
        "\(rawValue) hours"
    }
}

/// One allocation that carries a different project group name on each cluster,
/// for example `["nibi": "def-wangcs", "tamia": "aip-wangcs"]`.
public struct ProjectGroupPairing: Codable, Equatable, Sendable {
    /// Cluster name → project group.
    public var groupsByCluster: [String: String]

    public init(_ groupsByCluster: [String: String] = [:]) {
        self.groupsByCluster = groupsByCluster
    }

    /// The group on `destination` that names the same allocation as `group` on `source`, if this pairing says so.
    /// Cluster names compare case-insensitively.
    public func pairedGroup(for group: String, from source: String, to destination: String) -> String? {
        func entry(_ cluster: String) -> String? {
            groupsByCluster.first { $0.key.caseInsensitiveCompare(cluster) == .orderedSame }?.value
        }
        guard entry(source) == group else { return nil }
        return entry(destination)
    }
}

```

(b) Add the stored properties and the helper after `public var smtpFromAddress: String`:

```swift
    public var autoResubmitEnabled: Bool
    public var autoResubmitWaitInterval: ResubmitWaitInterval
    public var emailResubmitFailuresEnabled: Bool
    /// Project groups that name the same allocation on different clusters; see `ProjectGroupPairing`.
    public var projectGroupPairings: [ProjectGroupPairing]

    /// `true` when a failed resubmission step should also send email (checkbox on and a recipient is saved).
    public var shouldEmailResubmitFailures: Bool {
        emailResubmitFailuresEnabled
            && !notificationEmail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
```

(c) In `init(...)`, change the last parameter and add four parameters and assignments:

```swift
        smtpFromAddress: String = "",
        autoResubmitEnabled: Bool = false,
        autoResubmitWaitInterval: ResubmitWaitInterval = .hours24,
        emailResubmitFailuresEnabled: Bool = false,
        projectGroupPairings: [ProjectGroupPairing] = []
    ) {
```
and, after `self.smtpFromAddress = smtpFromAddress`:
```swift
        self.autoResubmitEnabled = autoResubmitEnabled
        self.autoResubmitWaitInterval = autoResubmitWaitInterval
        self.emailResubmitFailuresEnabled = emailResubmitFailuresEnabled
        self.projectGroupPairings = projectGroupPairings
```

(d) In `CodingKeys`, after `case smtpFromAddress`:

```swift
        case autoResubmitEnabled
        case autoResubmitWaitInterval
        case emailResubmitFailuresEnabled
        case projectGroupPairings
```

(e) In `init(from:)`, after the `smtpFromAddress = ...` line:

```swift
        autoResubmitEnabled = try c.decodeIfPresent(Bool.self, forKey: .autoResubmitEnabled)
            ?? defaults.autoResubmitEnabled
        autoResubmitWaitInterval = try c.decodeIfPresent(ResubmitWaitInterval.self, forKey: .autoResubmitWaitInterval)
            ?? defaults.autoResubmitWaitInterval
        emailResubmitFailuresEnabled = try c.decodeIfPresent(Bool.self, forKey: .emailResubmitFailuresEnabled)
            ?? defaults.emailResubmitFailuresEnabled
        projectGroupPairings = try c.decodeIfPresent([ProjectGroupPairing].self, forKey: .projectGroupPairings)
            ?? defaults.projectGroupPairings
```

Why `decodeIfPresent` with defaults: settings saved by older builds have none of these keys and must still load, with the feature off.

- [ ] **Step 4: Run to verify it passes.**


```bash
swt --filter ResubmitSettingsTests
swt --filter ClusterStoreTests
```
Expected: `Test run with 8 tests in 0 suites passed` for `ResubmitSettingsTests`; `ClusterStoreTests` passes with its existing tests plus `settingsFromTheProductionVersionWithoutResubmitKeysStillLoad`.

- [ ] **Step 5: Commit.**


```bash
cd "$WT" && git add Sources/SlurmMonitorCore/Model/AppSettings.swift Tests/SlurmMonitorCoreTests/ResubmitSettingsTests.swift Tests/SlurmMonitorCoreTests/ClusterStoreTests.swift \
  && git commit -m "feat(resubmit): add resubmission settings with off-by-default decoding"
```

---

## Task 3: Move model and `ResubmitStore`

**Files:**
- Create: `Sources/SlurmMonitorCore/Resubmit/ResubmitModels.swift`
- Create: `Tests/SlurmMonitorCoreTests/ResubmitModelsTests.swift`

**Interfaces:**
- Consumes: `Foundation` only. The store mirrors `DebugSessionStore` (atomic JSON write, bounded terminal history).
- Produces:
  - `enum ResubmitStep: String, Codable, CaseIterable` (`inspecting, picking, transferring, submitting, racing, cancellingLoser, succeeded, failed, cancelled`; `isTerminal`, `displayName`)
  - `enum ResubmitSide: String, Codable` (`original`, `copy`)
  - `struct ResubmitMove: Codable, Identifiable, Equatable, Sendable` (identity, clusters, paths, `globusTaskID`, `copyJobID`, `loser`, `step`, `lastError`, `lastNotifiedError`, `warning`, `emailStatus`, `progressMarker`, `progressAt`, `commentTag`, `involves(clusterID:masterJobID:)`)
  - `struct PersistedResubmitState: Codable`
  - `final class ResubmitStore` (`load()`, `save(_:now:)`, `maxTerminalMoves = 30`, `terminalRetentionDays = 14 * 86_400`)

- [ ] **Step 1: Write the failing tests.** Create `Tests/SlurmMonitorCoreTests/ResubmitModelsTests.swift`:


```swift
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
```

- [ ] **Step 2: Run to verify it fails.**


```bash
swt --filter ResubmitModelsTests
```
Expected: FAIL (`ResubmitStore`, `ResubmitMove`, … do not exist).

- [ ] **Step 3: Implement.** Create `Sources/SlurmMonitorCore/Resubmit/ResubmitModels.swift`:


```swift
import Foundation

/// Progress of one cross-cluster move; persisted so a restart resumes at the same step.
public enum ResubmitStep: String, Codable, CaseIterable, Equatable, Sendable {
    case inspecting
    case picking
    case transferring
    case submitting
    case racing
    case cancellingLoser
    case succeeded
    case failed
    case cancelled

    public var isTerminal: Bool {
        switch self {
        case .succeeded, .failed, .cancelled:
            return true
        case .inspecting, .picking, .transferring, .submitting, .racing, .cancellingLoser:
            return false
        }
    }

    /// Short label shown on the Jobs-tab badge.
    public var displayName: String {
        switch self {
        case .inspecting: return "inspecting"
        case .picking: return "choosing cluster"
        case .transferring: return "transferring"
        case .submitting: return "submitting"
        case .racing: return "queued on both"
        case .cancellingLoser: return "cancelling loser"
        case .succeeded: return "done"
        case .failed: return "failed"
        case .cancelled: return "cancelled"
        }
    }
}

/// Which side of a move a job belongs to.
public enum ResubmitSide: String, Codable, Equatable, Sendable {
    case original
    case copy
}

/// One job (or array) moved from `sourceClusterName` to `destinationClusterName`.
public struct ResubmitMove: Codable, Identifiable, Equatable, Sendable {
    public var id: UUID
    public var sourceClusterID: UUID
    public var sourceClusterName: String
    public var destinationClusterID: UUID?
    public var destinationClusterName: String?
    /// Master job ID on the source cluster (`ArrayJobId` for arrays, otherwise the plain job ID).
    public var originalJobID: String
    public var jobName: String
    public var isArray: Bool
    /// Value of `--array` from the original submit line (for example `0-99%10`), when present.
    public var arrayRange: String?
    public var submitLine: String?
    /// Script path under the mirrored (logical) repository root.
    public var scriptPath: String?
    public var scriptArgs: [String]
    /// Mirrored (logical) repository root used on both clusters.
    public var editRoot: String?
    public var workDir: String?
    public var globusTaskID: String?
    public var copyJobID: String?
    public var loser: ResubmitSide?
    public var step: ResubmitStep
    public var lastError: String?
    /// Last error text already shown to the user, so repeated identical `scancel` failures stay quiet.
    public var lastNotifiedError: String?
    public var warning: String?
    public var emailStatus: String?
    /// Last Globus byte+file counter seen, and when it last changed (stall detection).
    public var progressMarker: Int64?
    public var progressAt: Date?
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        id: UUID = UUID(),
        sourceClusterID: UUID,
        sourceClusterName: String,
        originalJobID: String,
        jobName: String,
        isArray: Bool,
        step: ResubmitStep = .inspecting,
        createdAt: Date,
        updatedAt: Date? = nil
    ) {
        self.id = id
        self.sourceClusterID = sourceClusterID
        self.sourceClusterName = sourceClusterName
        self.destinationClusterID = nil
        self.destinationClusterName = nil
        self.originalJobID = originalJobID
        self.jobName = jobName
        self.isArray = isArray
        self.arrayRange = nil
        self.submitLine = nil
        self.scriptPath = nil
        self.scriptArgs = []
        self.editRoot = nil
        self.workDir = nil
        self.globusTaskID = nil
        self.copyJobID = nil
        self.loser = nil
        self.step = step
        self.lastError = nil
        self.lastNotifiedError = nil
        self.warning = nil
        self.emailStatus = nil
        self.progressMarker = nil
        self.progressAt = nil
        self.createdAt = createdAt
        self.updatedAt = updatedAt ?? createdAt
    }

    /// `sbatch --comment` value that tags the copy so a restart can find an already-accepted submission.
    public var commentTag: String {
        "smon-move:\(id.uuidString.lowercased())"
    }

    /// `true` when `jobID` on `clusterID` is this move's original or its copy (one-move rule).
    public func involves(clusterID: UUID, masterJobID: String) -> Bool {
        if clusterID == sourceClusterID, masterJobID == originalJobID {
            return true
        }
        if let destinationClusterID, clusterID == destinationClusterID, let copyJobID, masterJobID == copyJobID {
            return true
        }
        return false
    }
}

/// On-disk shape of `resubmit-moves.json`.
public struct PersistedResubmitState: Codable, Equatable, Sendable {
    public var moves: [ResubmitMove]

    public init(moves: [ResubmitMove] = []) {
        self.moves = moves
    }

    private enum CodingKeys: String, CodingKey {
        case moves
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        moves = try c.decodeIfPresent([ResubmitMove].self, forKey: .moves) ?? []
    }
}

/// Atomic JSON store for `PersistedResubmitState` with bounded history retention.
public final class ResubmitStore: Sendable {
    public static let maxTerminalMoves = 30
    public static let terminalRetentionDays: TimeInterval = 14 * 86_400

    private let fileURL: URL

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    /// Loads persisted moves from disk, returning empty state when absent.
    public func load() throws -> PersistedResubmitState {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return PersistedResubmitState()
        }
        let data = try Data(contentsOf: fileURL)
        return try JSONDecoder().decode(PersistedResubmitState.self, from: data)
    }

    /// Prunes old terminal moves, then atomically writes the state.
    public func save(_ state: PersistedResubmitState, now: Date = Date()) throws {
        let pruned = Self.pruned(state, now: now)
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(pruned).write(to: fileURL, options: .atomic)
    }

    static func pruned(_ state: PersistedResubmitState, now: Date) -> PersistedResubmitState {
        let cutoff = now.addingTimeInterval(-terminalRetentionDays)
        let recentTerminal = state.moves
            .filter { $0.step.isTerminal && $0.updatedAt >= cutoff }
            .sorted { $0.updatedAt > $1.updatedAt }
            .prefix(maxTerminalMoves)
        let keptTerminalIDs = Set(recentTerminal.map(\.id))
        let kept = state.moves.filter { !$0.step.isTerminal || keptTerminalIDs.contains($0.id) }
        return PersistedResubmitState(moves: kept)
    }
}
```

Notes on the shape: `lastNotifiedError` is persisted so a failed `scancel` retried across restarts still notifies only once per distinct error; `progressMarker`/`progressAt` implement the 30-minute stall rule without a timer; `involves` is the single definition of the one-move rule used by eligibility and by the Jobs-tab lookup; `save` uses the default `Date` coding on both sides so a round trip is exact.

- [ ] **Step 4: Run to verify it passes.**


```bash
swt --filter ResubmitModelsTests
```
Expected: `Test run with 6 tests in 0 suites passed`.

- [ ] **Step 5: Commit.**


```bash
cd "$WT" && git add Sources/SlurmMonitorCore/Resubmit/ResubmitModels.swift Tests/SlurmMonitorCoreTests/ResubmitModelsTests.swift \
  && git commit -m "feat(resubmit): add persisted move model and store"
```

---


## Task 4: `sbatch --test-only` and `diskusage_report` parsers

**Files:**
- Create: `Sources/SlurmMonitorCore/Resubmit/ResubmitParsers.swift`
- Create: `Tests/SlurmMonitorCoreTests/ResubmitFixtures.swift`
- Create: `Tests/SlurmMonitorCoreTests/ResubmitParsersTests.swift`

**Interfaces:**
- Consumes: `SlurmTime.date(_:)` (existing); Task 1 fixtures `diskusage-report.txt`, `sbatch-test-only-ok.txt`, `sbatch-test-only-rejected.txt`.
- Produces:
  - `enum TestOnlyResult: Equatable` (`.start(Date)`, `.rejected(String)`) and `SbatchTestOnlyParser.parse(_:)`
  - `struct DiskUsageRow` (`mount`, `scope`, space and file counters, `freeBytes`, `freeFiles`) and `DiskUsageReportParser.parse(_:)` / `row(for:in:)`
  - test helper `ResubmitFixture.text(_:) throws -> String`

**Fixture gate:** the synthetic tests pin the formats we expect (`to start at <ISO timestamp>`, `<mount> (<scope>) <used>/<quota> <files>/<files-quota>`); the three `fixture…` tests run the same parsers on your real captures and pin their values. Applied to the real tamia captures: the rejected sample starts with a `sbatch: error: NOTE: Your memory request…` advisory, so the parser skips `NOTE:` lines and reports `allocation failure: Invalid account or account/partition combination specified`; the `diskusage_report` layout (`MiB`/`GiB`, uppercase `K` file counts, a `->` near-quota marker, `project <group>` scope) needed no change. If a `fixture…` test fails after Step 4, open the fixture, adjust the parser and the synthetic expectations together, and note the change in the commit message.

- [ ] **Step 1: Write the failing tests.** Create the fixture loader `Tests/SlurmMonitorCoreTests/ResubmitFixtures.swift`:


```swift
import Foundation

struct MissingFixture: Error, CustomStringConvertible {
    let name: String

    var description: String {
        "Fixture \(name) is missing. Run Task 1 and copy it into Tests/SlurmMonitorCoreTests/Fixtures/."
    }
}

enum ResubmitFixture {
    /// Reads `Tests/SlurmMonitorCoreTests/Fixtures/<name>` next to this source file.
    static func text(_ name: String) throws -> String {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures", isDirectory: true)
            .appendingPathComponent(name)
        guard let data = try? Data(contentsOf: url), let text = String(data: data, encoding: .utf8) else {
            throw MissingFixture(name: name)
        }
        return text
    }
}
```

Create `Tests/SlurmMonitorCoreTests/ResubmitParsersTests.swift`:


```swift
import Foundation
import Testing
@testable import SlurmMonitorCore

// MARK: sbatch --test-only

@Test func testOnlyParserReadsTheStartTimestamp() {
    let output = "sbatch: Job 1234 to start at 2026-12-06T03:04:05 using 4 processors on nodes node1 in partition compute\n"

    #expect(SbatchTestOnlyParser.parse(output) == .start(SlurmTime.date("2026-12-06T03:04:05")!))
}

@Test func testOnlyParserReportsTheErrorLineWhenSubmissionIsRejected() {
    let output = "sbatch: error: Batch job submission failed: Invalid account or account/partition combination specified\n"

    #expect(
        SbatchTestOnlyParser.parse(output)
            == .rejected("sbatch: error: Batch job submission failed: Invalid account or account/partition combination specified")
    )
}

@Test func testOnlyParserRejectsEmptyOutput() {
    #expect(SbatchTestOnlyParser.parse("") == .rejected("empty sbatch --test-only output"))
}

@Test func testOnlyParserReportsTheFailureNotTheMemoryNoteThatPrecedesIt() {
    let output = """
    sbatch: error: NOTE: Your memory request of 1024M was likely submitted as 1G.
    allocation failure: Invalid account or account/partition combination specified
    """

    #expect(
        SbatchTestOnlyParser.parse(output)
            == .rejected("allocation failure: Invalid account or account/partition combination specified")
    )
}

@Test func testOnlyParserSkipsNoiseBeforeTheStartLine() {
    let output = """
    sbatch: Warning: something harmless
    sbatch: Job 77 to start at 2026-12-06T03:04:05 using 1 processors on nodes n1 in partition p
    """

    #expect(SbatchTestOnlyParser.parse(output) == .start(SlurmTime.date("2026-12-06T03:04:05")!))
}

// MARK: diskusage_report

private let syntheticDiskReport = """
                         Description                Space           # of files
                 /home (user tester)        15kB/50GB            4/500k
              /scratch (user tester)         0 B/20TB            3/1000k
       /project (group def-pi)       1.5TB/2TB           30k/1000k
"""

@Test func diskUsageParserReadsSpaceAndFileQuotas() throws {
    let rows = DiskUsageReportParser.parse(syntheticDiskReport)

    #expect(rows.map(\.mount) == ["/home", "/scratch", "/project"])
    let project = try #require(rows.last)
    #expect(project.scope == "group def-pi")
    let tebibyte = 1_099_511_627_776.0
    #expect(project.spaceUsedBytes == 1.5 * tebibyte)
    #expect(project.spaceQuotaBytes == 2 * tebibyte)
    #expect(project.filesUsed == 30_000)
    #expect(project.filesQuota == 1_000_000)
    #expect(project.freeFiles == 970_000)
}

@Test func diskUsageParserReadsTheRealLayoutWithBinaryUnitsAndTheQuotaWarningMarker() throws {
    let output = """
                                Description                Space         # of files
                        /home (user tester)      9350MiB/  25GiB          96K/ 250K
                     /scratch (user tester)       448GiB/ 500GiB         112K/ 500K
              /project (project aip-pi)   ->  486GiB/ 500GiB          57K/ 250K

    -> Usage near or over quota (warning threshold at 95% of the quota)
    """

    let rows = DiskUsageReportParser.parse(output)

    #expect(rows.map(\.mount) == ["/home", "/scratch", "/project"])
    #expect(rows.map(\.scope) == ["user tester", "user tester", "project aip-pi"])
    let project = try #require(rows.last)
    let gibibyte = 1_073_741_824.0
    #expect(project.spaceUsedBytes == 486 * gibibyte)
    #expect(project.spaceQuotaBytes == 500 * gibibyte)
    #expect(project.filesUsed == 57_000)
    #expect(project.filesQuota == 250_000)
    #expect(rows[0].spaceUsedBytes == 9_350 * 1_048_576.0)
    #expect(DiskUsageReportParser.row(for: "/project/aip-pi/lab/repo", in: rows) == project)
}

@Test func diskUsageParserIgnoresTheHeaderLine() {
    #expect(DiskUsageReportParser.parse("Description    Space    # of files").isEmpty)
}

@Test func diskUsageRowLookupPrefersTheScopeNamedInThePath() throws {
    let rows = DiskUsageReportParser.parse(syntheticDiskReport + "\n/project (group def-other)  1TB/2TB  1k/1000k")

    let row = try #require(DiskUsageReportParser.row(for: "/project/def-pi/lab/repo", in: rows))

    #expect(row.scope == "group def-pi")
}

@Test func diskUsageRowLookupReturnsNilWhenNoMountCoversThePath() {
    let rows = DiskUsageReportParser.parse(syntheticDiskReport)

    #expect(DiskUsageReportParser.row(for: "/data/elsewhere", in: rows) == nil)
}

// MARK: Real samples (Task 1 fixtures)

@Test func fixtureDiskUsageReportParsesIntoRows() throws {
    let rows = DiskUsageReportParser.parse(try ResubmitFixture.text("diskusage-report.txt"))

    #expect(rows.map(\.mount) == ["/home", "/scratch", "/project"])
    #expect(rows.allSatisfy { $0.spaceQuotaBytes > 0 && $0.filesQuota > 0 })
    #expect(rows.map(\.scope) == ["user tester", "user tester", "project aip-pi"])
    let project = try #require(rows.last)
    #expect(project.spaceUsedBytes == 486 * 1_073_741_824.0)
    #expect(project.filesQuota == 250_000)
}

@Test func fixtureSbatchTestOnlyAcceptedParsesToAStartTime() throws {
    let result = SbatchTestOnlyParser.parse(try ResubmitFixture.text("sbatch-test-only-ok.txt"))

    #expect(result == .start(SlurmTime.date("2026-12-06T03:21:17")!))
}

@Test func fixtureSbatchTestOnlyRejectedParsesToTheRealReason() throws {
    let result = SbatchTestOnlyParser.parse(try ResubmitFixture.text("sbatch-test-only-rejected.txt"))

    #expect(result == .rejected("allocation failure: Invalid account or account/partition combination specified"))
}
```

- [ ] **Step 2: Run to verify it fails.**


```bash
swt --filter ResubmitParsersTests
```
Expected: FAIL (`SbatchTestOnlyParser`, `DiskUsageReportParser` do not exist).

- [ ] **Step 3: Implement.** Create `Sources/SlurmMonitorCore/Resubmit/ResubmitParsers.swift`:


```swift
import Foundation

/// Outcome of `sbatch --test-only` on a candidate cluster.
public enum TestOnlyResult: Equatable, Sendable {
    case start(Date)
    case rejected(String)
}

/// Parses `sbatch --test-only` output (stdout and stderr merged by the remote script).
public enum SbatchTestOnlyParser {
    private static let startPattern = #"to start at (\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2})"#

    public static func parse(_ output: String) -> TestOnlyResult {
        let lines = output
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }

        for line in lines {
            guard let range = line.range(of: startPattern, options: .regularExpression) else { continue }
            let matched = String(line[range])
            let stamp = String(matched.dropFirst("to start at ".count))
            if let date = SlurmTime.date(stamp) {
                return .start(date)
            }
        }

        // Slurm prints advisory `NOTE:` lines first (even prefixed with `sbatch: error:`); the reason is the line after.
        let diagnostics = lines.filter { !$0.contains("NOTE:") }
        let failureWords = ["error", "failure", "invalid"]
        if let errorLine = diagnostics.first(where: { line in failureWords.contains { line.lowercased().contains($0) } }) {
            return .rejected(errorLine)
        }
        return .rejected(diagnostics.last ?? lines.last ?? "empty sbatch --test-only output")
    }
}

/// One filesystem row from `diskusage_report`.
public struct DiskUsageRow: Equatable, Sendable {
    public var mount: String
    public var scope: String
    public var spaceUsedBytes: Double
    public var spaceQuotaBytes: Double
    public var filesUsed: Int
    public var filesQuota: Int

    public var freeBytes: Double { max(0, spaceQuotaBytes - spaceUsedBytes) }
    public var freeFiles: Int { max(0, filesQuota - filesUsed) }
}

/// Parses `diskusage_report` rows of the form `<mount> (<scope>) [->] <used>/ <quota> <files>/ <files-quota>`
/// (for example `/project (project aip-pi)   ->  486GiB/ 500GiB   57K/ 250K`; `->` marks a row near its quota).
public enum DiskUsageReportParser {
    private static let pairPattern = #"(\d+(?:\.\d+)?)\s*([kKMGTP]?i?B?)\s*/\s*(\d+(?:\.\d+)?)\s*([kKMGTP]?i?B?)"#

    public static func parse(_ output: String) -> [DiskUsageRow] {
        output.split(whereSeparator: \.isNewline).compactMap { parseLine(String($0)) }
    }

    /// Picks the row that covers `path`; prefers a row whose scope name is a component of `path`.
    public static func row(for path: String, in rows: [DiskUsageRow]) -> DiskUsageRow? {
        let covering = rows.filter { path == $0.mount || path.hasPrefix($0.mount + "/") }
        guard !covering.isEmpty else { return nil }
        let components = Set(path.split(separator: "/").map(String.init))
        if let named = covering.first(where: { row in
            guard let name = row.scope.split(separator: " ").last else { return false }
            return components.contains(String(name))
        }) {
            return named
        }
        return covering.max { $0.mount.count < $1.mount.count }
    }

    private static func parseLine(_ line: String) -> DiskUsageRow? {
        guard let mount = line.split(whereSeparator: \.isWhitespace).map(String.init).first(where: { $0.hasPrefix("/") }),
              let regex = try? NSRegularExpression(pattern: pairPattern)
        else {
            return nil
        }
        let matches = regex.matches(in: line, range: NSRange(line.startIndex..., in: line))
        guard matches.count >= 2, let spaceMatch = matches.first, let filesMatch = matches.last else {
            return nil
        }

        func field(_ match: NSTextCheckingResult, _ index: Int) -> String {
            Range(match.range(at: index), in: line).map { String(line[$0]) } ?? ""
        }
        guard let spaceUsed = quantity(field(spaceMatch, 1), field(spaceMatch, 2), base: 1_024),
              let spaceQuota = quantity(field(spaceMatch, 3), field(spaceMatch, 4), base: 1_024),
              let filesUsed = quantity(field(filesMatch, 1), field(filesMatch, 2), base: 1_000),
              let filesQuota = quantity(field(filesMatch, 3), field(filesMatch, 4), base: 1_000)
        else {
            return nil
        }

        var scope = ""
        if let open = line.firstIndex(of: "("), let close = line.firstIndex(of: ")"), open < close {
            scope = String(line[line.index(after: open)..<close])
        }

        return DiskUsageRow(
            mount: mount,
            scope: scope,
            spaceUsedBytes: spaceUsed,
            spaceQuotaBytes: spaceQuota,
            filesUsed: Int(filesUsed),
            filesQuota: Int(filesQuota)
        )
    }

    /// `unit` is `""`, `"B"`, or a prefix letter optionally followed by `iB` or `B` (for example `k`, `kB`, `GiB`).
    private static func quantity(_ digits: String, _ unit: String, base: Double) -> Double? {
        guard let value = Double(digits) else { return nil }
        let prefix = unit.first.map { String($0).uppercased() } ?? ""
        let exponent: Int
        switch prefix {
        case "", "B": exponent = 0
        case "K": exponent = 1
        case "M": exponent = 2
        case "G": exponent = 3
        case "T": exponent = 4
        case "P": exponent = 5
        default: return nil
        }
        return value * pow(base, Double(exponent))
    }
}
```

Key choices: the start time is taken only from the `to start at <ISO>` phrase and anything unparseable becomes `.rejected` (the spec says skip the cluster rather than guess); `DiskUsageReportParser` finds the two `<used>/<quota>` pairs anywhere on a row (so unit spellings like `15kB`, `0 B`, `GiB` all work) and takes space as the first pair and file count as the last; `row(for:in:)` prefers the row whose scope names a component of the path (the `def-pi` in `/project/def-pi/...`) and otherwise the longest matching mount. Byte units use 1024, file counts use 1000.

- [ ] **Step 4: Run to verify it passes.**


```bash
swt --filter ResubmitParsersTests
```
Expected: `Test run with 13 tests in 0 suites passed` (10 synthetic + 3 fixture tests).

- [ ] **Step 5: Commit.**


```bash
cd "$WT" && git add Sources/SlurmMonitorCore/Resubmit/ResubmitParsers.swift Tests/SlurmMonitorCoreTests/ResubmitFixtures.swift Tests/SlurmMonitorCoreTests/ResubmitParsersTests.swift \
  && git commit -m "feat(resubmit): parse sbatch --test-only and diskusage_report output"
```

---

## Task 5: Globus CLI wrapper

**Files:**
- Create: `Sources/SlurmMonitorCore/Resubmit/GlobusTransfer.swift`
- Create: `Tests/SlurmMonitorCoreTests/GlobusTransferTests.swift`

**Interfaces:**
- Consumes: `CommandRunner` / `CommandResult` (existing), `FakeRunner` (existing `Fakes.swift`), Task 1 fixtures `globus-transfer-submit.json`, `globus-task-show-active.json`, `globus-task-show-succeeded.json`.
- Produces:
  - `enum GlobusError: Error, Equatable` (`cliMissing, notSignedIn, consentRequired(String), sessionRequired(String), noCollection(String), commandFailed(String), malformedOutput(String)`, `message`; the two `…Required` payloads are the `globus session …` command to run)
  - `enum GlobusSessionStatus` (`signedIn, signedOut, cliMissing`), `enum GlobusTaskStatus` (`active, inactive, succeeded, failed`), `struct GlobusEndpointPath`
  - `struct GlobusCollections` (`collectionID(forCluster:)`, `load(from:)`)
  - `enum GlobusOutputParser` (`parseSubmit`, `parseTask`, `parseVersion`, internal `authFailure`)
  - `protocol GlobusTransferring: Sendable` and `struct GlobusTransfer: GlobusTransferring` (plus `version()`, not on the protocol)

**Fixture gate:** the argument list in `startTransfer` (`transfer --recursive --sync-level checksum --label … --format json SRC DST`) is what the spec calls "verify before coding in". Compare it with `globus-transfer-help.txt` and the working capture command from Task 1. If a flag differs, change `args` and the `globusStartTransferRunsARecursiveChecksumSyncAndParsesTheTask` expectation together. Never add a flag that deletes destination files. Capture the CLI version with `globus version`: this CLI has no `--version` flag (Task 1's script already uses the subcommand), `GlobusTransfer.version()` runs it for diagnostics only; no other code reads it.

**Consent and session errors:** when `globus transfer` (or `task show`) needs consent for a collection or a fresh login session, the CLI exits 4 and prints the explanation on **stdout**, not stderr, so reading only stderr would report a bare `exit 4`. `authFailure` reads both streams and returns `.consentRequired` ("…requires you to grant consent for the Globus CLI…" or "…consent to additional access…"), `.sessionRequired` ("…requires you to re-authenticate") or `.notSignedIn` (`MissingLoginError`, "No Authentication provided"), each carrying the `globus session consent|update …` command the user must run once in Terminal. The app never runs those interactive commands itself. The message wording in the synthetic tests comes from the globus-cli 3.44.0 source (`exception_handling/hooks/auth_requirements.py`), with placeholder UUIDs.

- [ ] **Step 1: Write the failing tests.** Create `Tests/SlurmMonitorCoreTests/GlobusTransferTests.swift`:


```swift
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

// MARK: CLI wrapper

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
```

- [ ] **Step 2: Run to verify it fails.**


```bash
swt --filter GlobusTransferTests
```
Expected: FAIL (`GlobusTransfer`, `GlobusOutputParser`, … do not exist).

- [ ] **Step 3: Implement.** Create `Sources/SlurmMonitorCore/Resubmit/GlobusTransfer.swift`:


```swift
import Foundation

public enum GlobusError: Error, Equatable, Sendable {
    case cliMissing
    case notSignedIn
    /// The CLI needs consent for a collection; the payload is the `globus session consent ...` command it printed.
    case consentRequired(String)
    /// The CLI needs a fresh login session; the payload is the `globus session update ...` command it printed.
    case sessionRequired(String)
    case noCollection(String)
    case commandFailed(String)
    case malformedOutput(String)

    public var message: String {
        switch self {
        case .cliMissing:
            return "The globus CLI was not found. Install globus-cli and run globus login."
        case .notSignedIn:
            return "Not signed in to Globus. Use Sign in to Globus in Settings."
        case .consentRequired(let command):
            return "Globus needs your consent for a collection. Run this in Terminal, then try again: \(command)"
        case .sessionRequired(let command):
            return "Globus needs you to sign in again. Run this in Terminal, then try again: \(command)"
        case .noCollection(let cluster):
            return "No Globus collection is configured for \(cluster)."
        case .commandFailed(let text):
            return "globus failed: \(text)"
        case .malformedOutput(let text):
            return "Unexpected globus output: \(text)"
        }
    }
}

/// Whether the Mac `globus` CLI is installed and signed in.
public enum GlobusSessionStatus: Equatable, Sendable {
    case signedIn
    case signedOut
    case cliMissing
}

/// Progress of a Globus transfer task.
public enum GlobusTaskStatus: Equatable, Sendable {
    case active(progress: Int64)
    case inactive(reason: String, progress: Int64)
    case succeeded
    case failed(String)
}

/// A `<collection-id>:<absolute-path>` Globus endpoint path.
public struct GlobusEndpointPath: Equatable, Sendable {
    public var collectionID: String
    public var path: String

    public init(collectionID: String, path: String) {
        self.collectionID = collectionID
        self.path = path
    }

    var argument: String { "\(collectionID):\(path)" }
}

/// Cluster name → Globus collection ID, filled by the user in `~/.slurm-monitor/globus-collections.json`.
public struct GlobusCollections: Equatable, Sendable {
    private var byCluster: [String: String]

    public init(_ byCluster: [String: String] = [:]) {
        self.byCluster = Dictionary(
            uniqueKeysWithValues: byCluster.map { ($0.key.lowercased(), $0.value) }
        )
    }

    public func collectionID(forCluster name: String) -> String? {
        byCluster[name.lowercased()].flatMap { $0.isEmpty ? nil : $0 }
    }

    /// Loads `{"collections": {"nibi": "<uuid>", ...}}`; a missing or unreadable file yields an empty mapping.
    public static func load(from fileURL: URL) -> GlobusCollections {
        struct File: Decodable { var collections: [String: String] }
        guard let data = try? Data(contentsOf: fileURL),
              let file = try? JSONDecoder().decode(File.self, from: data)
        else {
            return GlobusCollections()
        }
        return GlobusCollections(file.collections)
    }
}

/// Parses `globus ... --format json` documents.
public enum GlobusOutputParser {
    public static func parseSubmit(_ json: String) -> Result<String, GlobusError> {
        guard let object = jsonObject(json) else {
            return .failure(.malformedOutput(String(json.prefix(200))))
        }
        guard let taskID = object["task_id"] as? String, !taskID.isEmpty else {
            let message = (object["message"] as? String) ?? (object["code"] as? String) ?? "no task_id"
            return .failure(.commandFailed(message))
        }
        if let code = object["code"] as? String, code != "Accepted" {
            return .failure(.commandFailed(code))
        }
        return .success(taskID)
    }

    public static func parseTask(_ json: String) -> Result<GlobusTaskStatus, GlobusError> {
        guard let object = jsonObject(json), let status = object["status"] as? String else {
            return .failure(.malformedOutput(String(json.prefix(200))))
        }
        let bytes = (object["bytes_transferred"] as? NSNumber)?.int64Value ?? 0
        let files = (object["files_transferred"] as? NSNumber)?.int64Value ?? 0
        let progress = bytes + files
        let nice = (object["nice_status"] as? String) ?? ""
        let fatal = (object["fatal_error"] as? [String: Any])?["description"] as? String

        switch status.uppercased() {
        case "SUCCEEDED":
            return .success(.succeeded)
        case "FAILED":
            return .success(.failed(fatal ?? (nice.isEmpty ? "Globus task failed" : nice)))
        case "INACTIVE":
            return .success(.inactive(reason: nice.isEmpty ? "Globus task is inactive" : nice, progress: progress))
        case "ACTIVE":
            return .success(.active(progress: progress))
        default:
            return .failure(.malformedOutput("unknown task status \(status)"))
        }
    }

    /// `Installed version:  3.44.0` from `globus version` (this CLI has no `--version` flag).
    public static func parseVersion(_ text: String) -> String? {
        for line in text.split(whereSeparator: \.isNewline) where line.hasPrefix("Installed version:") {
            let version = line.dropFirst("Installed version:".count).trimmingCharacters(in: .whitespaces)
            return version.isEmpty ? nil : version
        }
        return nil
    }

    /// Recognises the CLI's login, session and consent messages. The CLI prints them on stdout (exit 4), so both streams are read.
    static func authFailure(_ result: CommandResult) -> GlobusError? {
        let text = result.stdout + "\n" + result.stderr
        let command = text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { $0.hasPrefix("globus session ") } ?? ""

        if text.contains("requires you to re-authenticate") {
            return .sessionRequired(command.isEmpty ? "globus session update" : command)
        }
        if text.contains("grant consent for the Globus CLI") || text.contains("consent to additional access for the Globus CLI") {
            return .consentRequired(command.isEmpty ? "globus session consent" : command)
        }
        if text.contains("MissingLoginError") || text.contains("Missing login") || text.contains("No Authentication provided") {
            return .notSignedIn
        }
        return nil
    }

    private static func jsonObject(_ text: String) -> [String: Any]? {
        guard let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return nil
        }
        return object
    }
}

/// Starts, polls, and cancels Globus transfers on the Mac.
public protocol GlobusTransferring: Sendable {
    func sessionStatus() async -> GlobusSessionStatus
    func login() async -> Result<Void, GlobusError>
    func startTransfer(
        source: GlobusEndpointPath,
        destination: GlobusEndpointPath,
        label: String
    ) async -> Result<String, GlobusError>
    func taskStatus(_ taskID: String) async -> Result<GlobusTaskStatus, GlobusError>
    func cancel(_ taskID: String) async -> Result<Void, GlobusError>
}

/// `globus` CLI wrapper; runs through `CommandRunner` and never touches SSH.
public struct GlobusTransfer: GlobusTransferring {
    public static let candidatePaths = [
        "/opt/homebrew/bin/globus",
        "/usr/local/bin/globus",
        "\(NSHomeDirectory())/.local/bin/globus"
    ]
    public static let commandTimeout: TimeInterval = 30
    public static let loginTimeout: TimeInterval = 300

    private let runner: any CommandRunner
    private let executablePath: String?

    public init(
        runner: CommandRunner = ProcessCommandRunner(),
        candidatePaths: [String] = GlobusTransfer.candidatePaths,
        fileExists: @Sendable (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
    ) {
        self.runner = runner
        self.executablePath = candidatePaths.first(where: fileExists)
    }

    public func sessionStatus() async -> GlobusSessionStatus {
        guard let executablePath else { return .cliMissing }
        let result = await runner.run(executablePath, ["whoami"], stdin: nil, timeout: Self.commandTimeout)
        return (!result.timedOut && result.exitCode == 0) ? .signedIn : .signedOut
    }

    /// The installed CLI version (`globus version`), for diagnostics.
    public func version() async -> String? {
        guard let executablePath else { return nil }
        let result = await runner.run(executablePath, ["version"], stdin: nil, timeout: Self.commandTimeout)
        return result.exitCode == 0 ? GlobusOutputParser.parseVersion(result.stdout) : nil
    }

    public func login() async -> Result<Void, GlobusError> {
        guard let executablePath else { return .failure(.cliMissing) }
        let result = await runner.run(executablePath, ["login"], stdin: nil, timeout: Self.loginTimeout)
        if !result.timedOut && result.exitCode == 0 {
            return .success(())
        }
        return .failure(Self.failure(result))
    }

    public func startTransfer(
        source: GlobusEndpointPath,
        destination: GlobusEndpointPath,
        label: String
    ) async -> Result<String, GlobusError> {
        guard let executablePath else { return .failure(.cliMissing) }
        let args = [
            "transfer",
            "--recursive",
            "--sync-level", "checksum",
            "--label", label,
            "--format", "json",
            source.argument,
            destination.argument
        ]
        let result = await runner.run(executablePath, args, stdin: nil, timeout: Self.commandTimeout)
        guard !result.timedOut, result.exitCode == 0 else {
            return .failure(Self.failure(result))
        }
        return GlobusOutputParser.parseSubmit(result.stdout)
    }

    public func taskStatus(_ taskID: String) async -> Result<GlobusTaskStatus, GlobusError> {
        guard let executablePath else { return .failure(.cliMissing) }
        let result = await runner.run(
            executablePath,
            ["task", "show", "--format", "json", taskID],
            stdin: nil,
            timeout: Self.commandTimeout
        )
        guard !result.timedOut, result.exitCode == 0 else {
            return .failure(Self.failure(result))
        }
        return GlobusOutputParser.parseTask(result.stdout)
    }

    public func cancel(_ taskID: String) async -> Result<Void, GlobusError> {
        guard let executablePath else { return .failure(.cliMissing) }
        let result = await runner.run(
            executablePath,
            ["task", "cancel", taskID],
            stdin: nil,
            timeout: Self.commandTimeout
        )
        if !result.timedOut && result.exitCode == 0 {
            return .success(())
        }
        return .failure(Self.failure(result))
    }

    private static func failure(_ result: CommandResult) -> GlobusError {
        GlobusOutputParser.authFailure(result) ?? .commandFailed(failureText(result))
    }

    private static func failureText(_ result: CommandResult) -> String {
        if result.timedOut { return "timed out" }
        let text = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? "exit \(result.exitCode)" : String(text.prefix(300))
    }
}
```

Key choices: the wrapper only ever talks to the Mac `globus` CLI through `CommandRunner` (no SSH, no tokens stored by the app); `sessionStatus` is `globus whoami` exit code; progress is `bytes_transferred + files_transferred` so a transfer that is only creating files still counts as moving; the collection map is a plain JSON file the user fills in, and a missing or unreadable file yields an empty map (every cluster then reports "No Globus collection is configured").

- [ ] **Step 4: Run to verify it passes.**


```bash
swt --filter GlobusTransferTests
```
Expected: `Test run with 20 tests in 0 suites passed` (16 synthetic + 4 fixture tests).

- [ ] **Step 5: Commit.**


```bash
cd "$WT" && git add Sources/SlurmMonitorCore/Resubmit/GlobusTransfer.swift Tests/SlurmMonitorCoreTests/GlobusTransferTests.swift \
  && git commit -m "feat(resubmit): add Globus CLI wrapper, collection map, and output parsers"
```

---

## Task 6: Remote scripts, parsers, and path helpers

**Files:**
- Create: `Sources/SlurmMonitorCore/Resubmit/ResubmitRemote.swift`
- Create: `Tests/SlurmMonitorCoreTests/ResubmitRemoteTests.swift`
- Modify: `Sources/SlurmMonitorCore/Resubmit/ResubmitModels.swift` (Task 3's file: `ResubmitMove` gains `pathMapping`)
- Create (captured read-only over ssh, redacted): `Tests/SlurmMonitorCoreTests/Fixtures/{storage-roots-tamia.txt, storage-roots-nibi.txt, candidate-probe.txt}`; the README table lists them

**Interfaces:**
- Consumes: `ShellQuoting` and `SbatchCommandBuilder.buildResubmitPlan(for:)` / `FailedTaskSpec` (existing `SbatchCommandBuilder.swift`), `ActiveJob`, `JobState(slurm:)`, `SlurmTime.date(_:)`, `ResubmitMove` (Task 3), `DiskUsageRow`/`SbatchTestOnlyParser`/`TestOnlyResult` (Task 4), `GlobusError` (Task 5), fixtures `side-state-*.txt`.
- Produces:
  - `struct TestOnlyRequest` (`init(job: ActiveJob)`, `arguments`, `slurmDuration`)
  - `struct RepoProbe`, `enum PathState`, `struct CandidateProbe`, `enum SideState` (`pending, started(Date?), gone`), `enum ScancelResult`, `enum SubmitResult`
  - `struct StorageRoot`, `struct StorageRoots` (`root(forKey:)`, `root(containing:)`), `struct PathMapping` (`apply`, `rewrite`; `Codable`), `enum PathMappingError`, `actor StorageRootsCache`
  - `enum ResubmitRemote`: `repoProbeScript/parseRepoProbe`, `storageRootsScript/parseStorageRoots`, `candidateProbeScript/parseCandidateProbe`, `mkdirScript/parseOK`, `submitScript/parseSubmit`, `scancelScript/parseScancel`, `sideStateScript/parseSideState`
  - `enum ResubmitPaths`: `logicalScriptPath`, `mapping(for:from:to:)`, `rewriteSubmitLine(_:using:)`, `arrayRange(fromSubmitLine:)`, `outsidePaths(inScript:roots:)`, `submitCommand(for:)`
  - `ResubmitMove.pathMapping: PathMapping?` (set by Task 9 once a destination is chosen; `submitCommand` returns `nil` without it)

Design notes that the tests lock in:
- **Estimates:** the candidate probe prints the cluster's own `date` so Task 7 can compute *wait = start − that cluster's now* (no time-zone skew). The dry run uses `--wrap=true` and omits `--partition` so it never depends on the script existing and each cluster picks its own partition.
- **Logical vs physical root:** `repoProbeScript` walks up from `WorkDir` and returns the first ancestor whose `readlink -f` equals the inspected (physical) `editRoot`. That ancestor is the path the user sees (for example `/project/def-pi/repo`); it is classified against the cluster's storage roots (next bullet) to find its place on the destination.
- **Storage roots and path mapping (replaces "mirror the same absolute path"):** clusters keep the same storage under different paths (home is `/home/leihan` on one and `/home/l/leihan` on another), so a path is never copied verbatim. `storageRootsScript` runs once per cluster (cached in `StorageRootsCache`) and prints `key|path|physical` for `$HOME`, scratch (`$SCRATCH`, `~/scratch`, `/scratch/$USER`) and the user's own project groups: `/project/<g>` for each group in `id -Gn` that exists, plus `~/projects/*` (numeric names are physical project ids, not groups). It never lists `/project/*`: that holds every group on the cluster (17,935 directories and about a minute on nibi, 902 on tamia) and the first version of this script did exactly that. Real output is 3–6 lines and the ssh round trip takes about 5 s. Keys (`home`, `scratch`, `project/<group>`) match across clusters; the physical `readlink -f` path and the `~/projects/<group>` symlink are aliases of the same root. `ResubmitPaths.mapping` picks the root with the longest matching prefix, so `~/projects/def-pi/x` is project storage, not home, and returns `PathMapping(sourcePrefixes:destinationRoot:)`; a path outside every root is `outsideKnownRoots` (not resubmitted) and a key the destination lacks, such as an allocation the user is not in, is `missingOnDestination` (that cluster is skipped). Group names are the key, so Yu's `def-wangcs` on nibi has no same-named counterpart on tamia (`aip-wangcs`). A `ProjectGroupPairing` (Task 2, `AppSettings.projectGroupPairings`) bridges that: `mapping(for:from:to:pairings:sourceCluster:destinationCluster:)` uses the source group itself when the destination has it, otherwise the group a pairing names for the destination cluster if that group exists there, otherwise `missingOnDestination` (and the picker's skip reason tells the user to add a pairing). Pairings work in both directions, ignore cluster-name case, and never apply to home or scratch. Without pairings, project repositories whose group names differ are skipped, while home and scratch repositories map. `PathMapping` stores only prefixes and the destination root, so a move keeps working if the pairing is edited later. `submitCommand` re-roots the work directory, the script and the `--chdir`/`-D`, `--output`/`-o` and `--error`/`-e` options that sit before the script; script contents and arguments after the script are never rewritten. Known limit: Slurm does not create a missing `--output` directory, so a log directory outside the copied repository must already exist on the destination.
- **Idempotent submit:** `submitScript` first looks in `squeue` for a job whose comment is `smon-move:<uuid>` and reuses it; otherwise it runs `sbatch --parsable`. The tag is inserted *after* the user's own flags so a user `--comment` cannot override it.
- **Unknown is not gone:** `parseSideState` returns `nil` when `squeue`/`sacct` printed an error other than "Invalid job id", so a flaky controller never ends a race with both copies queued.

- [ ] **Step 1: Write the failing tests.** Create `Tests/SlurmMonitorCoreTests/ResubmitRemoteTests.swift` (it runs the real bash scripts with stub `squeue`/`sbatch` binaries, so the idempotency and symlink logic are exercised, not just string-matched):


```swift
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

@Test func submitScriptSubmitsWhenNoTaggedJobExists() throws {
    let workDir = FileManager.default.temporaryDirectory.path
    let script = ResubmitRemote.submitScript(workDir: workDir, command: "'sbatch' '--parsable' 'x.sh'", commentTag: "smon-move:abc")

    let accepted = try runBash(script, stubs: ["squeue": "echo '1000|other'", "sbatch": "echo 4242"])
    let rejected = try runBash(script, stubs: ["squeue": "true", "sbatch": "echo 'sbatch: error: no' >&2; exit 1"])

    #expect(ResubmitRemote.parseSubmit(accepted) == .job("4242"))
    #expect(ResubmitRemote.parseSubmit(rejected) == .error("sbatch: error: no"))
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

@Test func storageRootsScriptNeverScansTheClusterWideProjectDirectory() {
    let script = ResubmitRemote.storageRootsScript()

    #expect(!script.contains("/project/*"))
    #expect(script.contains("id -Gn"))
}
```

- [ ] **Step 2: Run to verify it fails.**


```bash
swt --filter ResubmitRemoteTests
```
Expected: FAIL (`ResubmitRemote`, `ResubmitPaths`, `TestOnlyRequest` do not exist).

- [ ] **Step 3: Implement.** Create `Sources/SlurmMonitorCore/Resubmit/ResubmitRemote.swift`:


```swift
import Foundation

/// Resource request used for `sbatch --test-only` on a candidate cluster (copied from the pending `ActiveJob`).
public struct TestOnlyRequest: Equatable, Sendable {
    public var account: String?
    public var timeLimit: TimeInterval?
    public var nodes: Int?
    public var cpus: Int?
    public var memory: String?
    public var gpus: Int?

    public init(
        account: String? = nil,
        timeLimit: TimeInterval? = nil,
        nodes: Int? = nil,
        cpus: Int? = nil,
        memory: String? = nil,
        gpus: Int? = nil
    ) {
        self.account = account
        self.timeLimit = timeLimit
        self.nodes = nodes
        self.cpus = cpus
        self.memory = memory
        self.gpus = gpus
    }

    public init(job: ActiveJob) {
        self.init(
            account: job.account,
            timeLimit: job.timeLimit,
            nodes: job.nodes,
            cpus: job.cpus,
            memory: job.memory,
            gpus: job.gpus
        )
    }

    /// `sbatch` option tokens. Partition is deliberately omitted so each cluster picks its own.
    public var arguments: [String] {
        var args: [String] = []
        if let account, !account.isEmpty { args.append("--account=\(account)") }
        if let timeLimit { args.append("--time=\(Self.slurmDuration(timeLimit))") }
        let nodeCount = max(1, nodes ?? 1)
        args.append("--nodes=\(nodeCount)")
        args.append("--ntasks=\(nodeCount)")
        if let cpus { args.append("--cpus-per-task=\(max(1, cpus / nodeCount))") }
        if var memory, !memory.isEmpty {
            var perCPU = false
            if memory.hasSuffix("c") {
                perCPU = true
                memory.removeLast()
            } else if memory.hasSuffix("n") {
                memory.removeLast()
            }
            args.append(perCPU ? "--mem-per-cpu=\(memory)" : "--mem=\(memory)")
        }
        if let gpus, gpus > 0 { args.append("--gpus=\(gpus)") }
        return args
    }

    /// Formats seconds as Slurm `D-HH:MM:SS`.
    public static func slurmDuration(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        let days = total / 86_400
        let hours = (total % 86_400) / 3_600
        let minutes = (total % 3_600) / 60
        let secs = total % 60
        return String(format: "%d-%02d:%02d:%02d", days, hours, minutes, secs)
    }
}

/// Result of probing the source repository folder on the source cluster.
public struct RepoProbe: Equatable, Sendable {
    public var bytes: Int64
    public var fileCount: Int
    /// Path to `editRoot` as the user sees it (for example `/project/def-pi/...`), when it could be derived.
    public var logicalRoot: String?
    public var scriptText: String
}

public enum PathState: String, Equatable, Sendable {
    case exists
    case creatable
    case blocked
}

/// Parsed output of the one-shot candidate probe (path check + `diskusage_report` + `sbatch --test-only`).
public struct CandidateProbe: Equatable, Sendable {
    public var clusterNow: Date?
    public var path: PathState
    public var disk: [DiskUsageRow]
    public var testOnly: TestOnlyResult
}

public enum SideState: Equatable, Sendable {
    case pending
    case started(Date?)
    case gone
}

public enum ScancelResult: Equatable, Sendable {
    case ok
    case error(String)
}

public enum SubmitResult: Equatable, Sendable {
    case job(String)
    case error(String)
}

/// One place a cluster keeps the user's files, with every spelling of its path.
public struct StorageRoot: Equatable, Sendable {
    /// Matches across clusters: `home`, `scratch`, or `project/<group>` (for example `project/def-pi`).
    public var key: String
    /// The path the user sees: `$HOME`, the scratch directory, or `/project/<group>`.
    public var path: String
    /// Other paths to the same directory: its `readlink -f` result and `~/projects/<group>`.
    public var aliases: [String]

    public init(key: String, path: String, aliases: [String] = []) {
        self.key = key
        self.path = path
        self.aliases = aliases
    }

    var prefixes: [String] { [path] + aliases }
}

/// Where a cluster keeps the user's files, found once per cluster over ssh.
public struct StorageRoots: Equatable, Sendable {
    public var roots: [StorageRoot]

    public init(_ roots: [StorageRoot] = []) {
        self.roots = roots
    }

    public func root(forKey key: String) -> StorageRoot? {
        roots.first { $0.key == key }
    }

    /// The root containing `path`. The longest matching prefix wins, so `~/projects/def-pi/x` is project storage, not home.
    public func root(containing path: String) -> StorageRoot? {
        var best: (root: StorageRoot, length: Int)?
        for root in roots {
            for prefix in root.prefixes where ResubmitPaths.isInside(path, prefix) && prefix.count > (best?.length ?? -1) {
                best = (root, prefix.count)
            }
        }
        return best?.root
    }
}

/// Re-roots paths from a source cluster's storage root onto the matching root of the destination
/// (for example `/home/leihan` on one cluster becomes `/home/l/leihan` on another).
public struct PathMapping: Codable, Equatable, Sendable {
    public var sourcePrefixes: [String]
    public var destinationRoot: String

    public init(sourcePrefixes: [String], destinationRoot: String) {
        self.sourcePrefixes = sourcePrefixes
        self.destinationRoot = destinationRoot
    }

    /// `path` on the destination, or `nil` when it is not inside the source root.
    public func apply(_ path: String) -> String? {
        let inside = sourcePrefixes.filter { ResubmitPaths.isInside(path, $0) }
        guard let prefix = inside.max(by: { $0.count < $1.count }) else { return nil }
        return destinationRoot + path.dropFirst(prefix.count)
    }

    /// Like `apply`, but leaves paths outside the source root (and relative paths) unchanged.
    public func rewrite(_ path: String) -> String {
        apply(path) ?? path
    }
}

public enum PathMappingError: Error, Equatable, Sendable {
    case outsideKnownRoots(String)
    case missingOnDestination(String)

    public var message: String {
        switch self {
        case .outsideKnownRoots(let path):
            return "\(path) is outside the home, project and scratch storage"
        case .missingOnDestination(let key):
            return "no \(key) storage on this cluster"
        }
    }
}

/// Remembers each cluster's storage roots, so the ssh probe runs once per cluster.
public actor StorageRootsCache {
    private var byCluster: [UUID: StorageRoots] = [:]

    public init() {}

    /// Cached roots, or a fresh probe over `transport`; `nil` when the probe output was incomplete.
    public func roots(for config: ClusterConfig, transport: ClusterTransport, timeout: TimeInterval) async throws -> StorageRoots? {
        if let cached = byCluster[config.id] { return cached }
        let output = try await transport.run(ResubmitRemote.storageRootsScript(), timeout: timeout)
        guard let roots = ResubmitRemote.parseStorageRoots(output) else { return nil }
        byCluster[config.id] = roots
        return roots
    }
}

/// Remote shell script builders and parsers for the cross-cluster resubmission pipeline.
public enum ResubmitRemote {
    private static func q(_ value: String) -> String {
        ShellQuoting.singleQuote(value)
    }

    // MARK: Source repository probe

    public static func repoProbeScript(editRoot: String, workDir: String, scriptPath: String) -> String {
        #"""
        ROOT=\#(q(editRoot))
        WORK=\#(q(workDir))
        SCRIPT=\#(q(scriptPath))
        echo '@@REPO'
        echo "BYTES=$(du -sb "$ROOT" 2>/dev/null | cut -f1)"
        echo "FILES=$(find "$ROOT" 2>/dev/null | wc -l | tr -d ' ')"
        LOGICAL=""
        a="$WORK"
        while [ -n "$a" ] && [ "$a" != "/" ]; do
          if [ "$(readlink -f "$a" 2>/dev/null)" = "$ROOT" ]; then LOGICAL="$a"; break; fi
          a=$(dirname "$a")
        done
        echo "LOGICAL_ROOT=$LOGICAL"
        echo '@@SCRIPT_B64'
        base64 < "$SCRIPT" 2>/dev/null | tr -d '\n'
        echo
        echo '@@END'
        """#
    }

    public static func parseRepoProbe(_ output: String) -> RepoProbe? {
        var bytes: Int64?
        var files: Int?
        var logical: String?
        var scriptB64 = ""
        var section = ""
        var sawEnd = false

        for raw in output.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            switch line {
            case "@@REPO", "@@SCRIPT_B64":
                section = line
                continue
            case "@@END":
                sawEnd = true
                continue
            default:
                break
            }
            if section == "@@REPO" {
                if line.hasPrefix("BYTES=") { bytes = Int64(line.dropFirst("BYTES=".count)) }
                if line.hasPrefix("FILES=") { files = Int(line.dropFirst("FILES=".count)) }
                if line.hasPrefix("LOGICAL_ROOT=") {
                    let value = String(line.dropFirst("LOGICAL_ROOT=".count))
                    logical = value.isEmpty ? nil : value
                }
            } else if section == "@@SCRIPT_B64", !line.isEmpty {
                scriptB64 += line
            }
        }

        guard sawEnd, let bytes, let files else { return nil }
        let text = Data(base64Encoded: scriptB64).flatMap { String(data: $0, encoding: .utf8) } ?? ""
        return RepoProbe(bytes: bytes, fileCount: files, logicalRoot: logical, scriptText: text)
    }

    // MARK: Storage roots

    /// Lists `key|path|readlink -f path` for home, scratch and the user's own project groups.
    /// Never lists `/project/*`: that holds every group on the cluster (17,935 directories, about a minute, on nibi).
    public static func storageRootsScript() -> String {
        #"""
        echo '@@ROOTS'
        emit() { [ -d "$2" ] && echo "$1|$2|$(readlink -f "$2" 2>/dev/null)"; return 0; }
        emit home "$HOME"
        emit scratch "$SCRATCH"
        emit scratch "$HOME/scratch"
        emit scratch "/scratch/$USER"
        for g in $(id -Gn); do emit "project/$g" "/project/$g"; done
        for d in "$HOME"/projects/*; do
          case "${d##*/}" in *[!0-9]*) emit "project/${d##*/}" "$d" ;; esac
        done
        echo '@@END'
        """#
    }

    /// The first line for a key sets its path; later lines (and every physical path) become aliases.
    public static func parseStorageRoots(_ output: String) -> StorageRoots? {
        var order: [String] = []
        var byKey: [String: StorageRoot] = [:]
        var inRoots = false
        var sawEnd = false

        for raw in output.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line == "@@ROOTS" { inRoots = true; continue }
            if line == "@@END" { sawEnd = true; continue }
            let fields = line.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
            guard inRoots, fields.count == 3, fields[1].hasPrefix("/") else { continue }
            let key = fields[0]
            if byKey[key] == nil {
                order.append(key)
                byKey[key] = StorageRoot(key: key, path: fields[1])
            }
            for path in fields[1...] where path.hasPrefix("/") && path != byKey[key]?.path && byKey[key]?.aliases.contains(path) == false {
                byKey[key]?.aliases.append(path)
            }
        }

        guard sawEnd, byKey["home"] != nil else { return nil }
        return StorageRoots(order.compactMap { byKey[$0] })
    }

    // MARK: Candidate probe

    public static func candidateProbeScript(destinationPath: String, request: TestOnlyRequest) -> String {
        let sbatch = (["sbatch", "--test-only"] + request.arguments + ["--wrap=true"]).map(q).joined(separator: " ")
        return #"""
        DEST=\#(q(destinationPath))
        echo '@@NOW'
        date +%Y-%m-%dT%H:%M:%S
        echo '@@PATH'
        if [ -d "$DEST" ]; then
          if [ -w "$DEST" ]; then echo EXISTS; else echo BLOCKED; fi
        else
          a=$(dirname "$DEST")
          while [ ! -d "$a" ] && [ "$a" != "/" ]; do a=$(dirname "$a"); done
          if [ -w "$a" ]; then echo CREATABLE; else echo BLOCKED; fi
        fi
        echo '@@DISK'
        diskusage_report 2>&1
        echo '@@TESTONLY'
        \#(sbatch) 2>&1
        echo '@@END'
        """#
    }

    public static func parseCandidateProbe(_ output: String) -> CandidateProbe? {
        let sections = splitSections(output, markers: ["@@NOW", "@@PATH", "@@DISK", "@@TESTONLY"])
        guard sections.sawEnd else { return nil }
        let now = sections.bodies["@@NOW"].flatMap { SlurmTime.date($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        let pathText = (sections.bodies["@@PATH"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let path = PathState(rawValue: pathText.lowercased()) ?? .blocked
        let disk = DiskUsageReportParser.parse(sections.bodies["@@DISK"] ?? "")
        let testOnly = SbatchTestOnlyParser.parse(sections.bodies["@@TESTONLY"] ?? "")
        return CandidateProbe(clusterNow: now, path: path, disk: disk, testOnly: testOnly)
    }

    // MARK: Destination actions

    public static func mkdirScript(path: String) -> String {
        #"""
        if mkdir -p \#(q(path)) 2>/dev/null; then echo '@@OK'; else echo '@@ERR mkdir failed'; fi
        echo '@@END'
        """#
    }

    public static func parseOK(_ output: String) -> Result<Void, GlobusError> {
        for raw in output.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line == "@@OK" { return .success(()) }
            if line.hasPrefix("@@ERR") {
                return .failure(.commandFailed(String(line.dropFirst("@@ERR".count)).trimmingCharacters(in: .whitespaces)))
            }
        }
        return .failure(.malformedOutput("no @@OK or @@ERR marker"))
    }

    /// Idempotent submit: reuses an already-tagged job if a previous attempt was accepted but not saved.
    public static func submitScript(workDir: String, command: String, commentTag: String) -> String {
        #"""
        cd \#(q(workDir)) || { echo '@@ERR cd failed'; echo '@@END'; exit 0; }
        EXISTING=$(squeue -u "$USER" -h -o '%i|%k' 2>/dev/null | awk -F'|' -v t=\#(q(commentTag)) '$2==t {print $1; exit}')
        if [ -n "$EXISTING" ]; then echo "@@JOB $EXISTING"; echo '@@END'; exit 0; fi
        OUT=$(\#(command) 2>&1)
        RC=$?
        if [ $RC -eq 0 ]; then echo "@@JOB $OUT"; else echo "@@ERR $(echo "$OUT" | tr '\n' ' ')"; fi
        echo '@@END'
        """#
    }

    public static func parseSubmit(_ output: String) -> SubmitResult? {
        var sawEnd = false
        var result: SubmitResult?
        for raw in output.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line == "@@END" { sawEnd = true }
            if line.hasPrefix("@@JOB ") {
                let digits = line.dropFirst("@@JOB ".count).prefix(while: \.isNumber)
                result = digits.isEmpty ? .error("unparseable job id: \(line)") : .job(String(digits))
            } else if line.hasPrefix("@@ERR") {
                result = .error(String(line.dropFirst("@@ERR".count)).trimmingCharacters(in: .whitespaces))
            }
        }
        return sawEnd ? result : nil
    }

    public static func scancelScript(jobID: String) -> String {
        #"""
        OUT=$(scancel \#(q(jobID)) 2>&1)
        RC=$?
        if [ $RC -eq 0 ]; then echo '@@OK'; else echo "@@ERR $(echo "$OUT" | tr '\n' ' ')"; fi
        echo '@@END'
        """#
    }

    public static func parseScancel(_ output: String) -> ScancelResult? {
        var sawEnd = false
        var result: ScancelResult?
        for raw in output.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line == "@@END" { sawEnd = true }
            if line == "@@OK" { result = .ok }
            if line.hasPrefix("@@ERR") {
                result = .error(String(line.dropFirst("@@ERR".count)).trimmingCharacters(in: .whitespaces))
            }
        }
        return sawEnd ? result : nil
    }

    // MARK: Race status

    public static func sideStateScript(jobID: String) -> String {
        #"""
        echo '@@SQUEUE'
        squeue -h -j \#(q(jobID)) -o '%i|%T|%S' 2>&1 || true
        echo '@@SACCT'
        sacct -j \#(q(jobID)) -X -n -P -o JobID,State,Start 2>&1 || true
        echo '@@END'
        """#
    }

    public static func parseSideState(_ output: String) -> SideState? {
        let sections = splitSections(output, markers: ["@@SQUEUE", "@@SACCT"])
        guard sections.sawEnd else { return nil }

        var startedDates: [Date] = []
        var anyStarted = false
        var anyPending = false
        var sawError = false

        for line in (sections.bodies["@@SQUEUE"] ?? "").split(whereSeparator: \.isNewline) {
            let fields = line.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
            guard fields.count >= 3 else {
                // `squeue -j` prints this for a job that already left the queue; anything else means "don't know".
                if !line.lowercased().contains("invalid job id") { sawError = true }
                continue
            }
            if JobState(slurm: fields[1]) == .pending {
                anyPending = true
            } else {
                anyStarted = true
                if let date = SlurmTime.date(fields[2]) { startedDates.append(date) }
            }
        }

        for line in (sections.bodies["@@SACCT"] ?? "").split(whereSeparator: \.isNewline) {
            let fields = line.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
            guard fields.count >= 3 else {
                sawError = true
                continue
            }
            let state = JobState(slurm: fields[1])
            let start = SlurmTime.date(fields[2])
            if state == .pending { continue }
            if state == .cancelled, start == nil { continue }
            anyStarted = true
            if let start { startedDates.append(start) }
        }

        if anyStarted { return .started(startedDates.min()) }
        if anyPending { return .pending }
        return sawError ? nil : .gone
    }

    // MARK: Helpers

    private static func splitSections(
        _ output: String,
        markers: [String]
    ) -> (bodies: [String: String], sawEnd: Bool) {
        var bodies: [String: String] = [:]
        var current: String?
        var sawEnd = false
        for raw in output.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let line = raw.hasSuffix("\r") ? String(raw.dropLast()) : String(raw)
            let marker = line.trimmingCharacters(in: .whitespaces)
            if marker == "@@END" {
                sawEnd = true
                current = nil
            } else if markers.contains(marker) {
                current = marker
                bodies[marker] = ""
            } else if let current {
                bodies[current, default: ""] += line + "\n"
            }
        }
        return (bodies, sawEnd)
    }
}

/// Path-mapping and submit-command helpers.
public enum ResubmitPaths {
    /// `true` when `path` is `prefix` or sits below it.
    static func isInside(_ path: String, _ prefix: String) -> Bool {
        path == prefix || path.hasPrefix(prefix + "/")
    }

    /// Re-roots `canonicalScript` from the physical repo root onto the logical one.
    public static func logicalScriptPath(canonicalScript: String, physicalRoot: String, logicalRoot: String) -> String {
        guard canonicalScript.hasPrefix(physicalRoot + "/") else { return canonicalScript }
        return logicalRoot + canonicalScript.dropFirst(physicalRoot.count)
    }

    /// Maps `path` from the source cluster's storage root onto the same root of the destination.
    /// A project group the destination lacks falls back to the group a pairing names for that cluster.
    public static func mapping(
        for path: String,
        from source: StorageRoots,
        to destination: StorageRoots,
        pairings: [ProjectGroupPairing] = [],
        sourceCluster: String = "",
        destinationCluster: String = ""
    ) -> Result<PathMapping, PathMappingError> {
        guard let root = source.root(containing: path) else { return .failure(.outsideKnownRoots(path)) }
        let groupPrefix = "project/"
        let paired = root.key.hasPrefix(groupPrefix)
            ? pairings.lazy
                .compactMap { $0.pairedGroup(for: String(root.key.dropFirst(groupPrefix.count)), from: sourceCluster, to: destinationCluster) }
                .compactMap { destination.root(forKey: groupPrefix + $0) }
                .first
            : nil
        guard let target = destination.root(forKey: root.key) ?? paired else { return .failure(.missingOnDestination(root.key)) }
        return .success(PathMapping(sourcePrefixes: root.prefixes, destinationRoot: target.path))
    }

    /// Re-roots the path options of a submit line (`--chdir`/`-D`, `--output`/`-o`, `--error`/`-e`) that sit before the script.
    public static func rewriteSubmitLine(_ submitLine: String, using mapping: PathMapping) -> String {
        guard case .script(_, let scriptArgs) = SbatchCommandBuilder.extractScript(submitLine: submitLine, scontrolCommand: nil) else {
            return submitLine
        }
        var tokens = ShellQuoting.tokenize(submitLine)
        let scriptIndex = tokens.count - scriptArgs.count - 1
        let longFlags = ["--chdir=", "--output=", "--error="]
        let separateFlags: Set<String> = ["--chdir", "-D", "--output", "-o", "--error", "-e"]

        var index = 0
        while index < scriptIndex {
            if let prefix = longFlags.first(where: { tokens[index].hasPrefix($0) }) {
                tokens[index] = prefix + mapping.rewrite(String(tokens[index].dropFirst(prefix.count)))
            } else if separateFlags.contains(tokens[index]), index + 1 < scriptIndex {
                tokens[index + 1] = mapping.rewrite(tokens[index + 1])
                index += 1
            }
            index += 1
        }
        return tokens.map(ShellQuoting.singleQuote).joined(separator: " ")
    }

    /// Extracts the value of `-a`, `--array`, or `--array=` from a submit line.
    public static func arrayRange(fromSubmitLine submitLine: String?) -> String? {
        guard let submitLine else { return nil }
        let tokens = ShellQuoting.tokenize(submitLine)
        for (index, token) in tokens.enumerated() {
            if token.hasPrefix("--array=") { return String(token.dropFirst("--array=".count)) }
            if (token == "--array" || token == "-a"), index + 1 < tokens.count { return tokens[index + 1] }
        }
        return nil
    }

    /// Absolute paths in `scriptText` (including `#SBATCH` lines) that are outside every root and not system paths.
    public static func outsidePaths(inScript scriptText: String, roots: [String]) -> [String] {
        let systemPrefixes = ["/usr", "/bin", "/sbin", "/lib", "/lib64", "/etc", "/dev", "/proc", "/sys", "/tmp", "/opt", "/var", "/run", "/cvmfs"]
        guard let regex = try? NSRegularExpression(pattern: #"(?:^|[\s"'=:(])(/[^\s"'$;|&)<>`]+)"#) else { return [] }
        var found = Set<String>()

        for rawLine in scriptText.split(whereSeparator: \.isNewline) {
            let line = String(rawLine).trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#"), !line.hasPrefix("#SBATCH") { continue }
            let range = NSRange(line.startIndex..., in: line)
            for match in regex.matches(in: line, range: range) {
                guard let pathRange = Range(match.range(at: 1), in: line) else { continue }
                var path = String(line[pathRange])
                while let last = path.last, ".,".contains(last) { path.removeLast() }
                let isSystem = systemPrefixes.contains { path == $0 || path.hasPrefix($0 + "/") }
                let isInside = roots.contains { path == $0 || path.hasPrefix($0 + "/") }
                if !isSystem, !isInside { found.insert(path) }
            }
        }
        return found.sorted()
    }

    /// Builds the quoted `sbatch --parsable ...` command for the copy on the destination, tagged with the move's comment.
    /// The work directory, script and path options are re-rooted with the move's `pathMapping`.
    public static func submitCommand(for move: ResubmitMove) -> String? {
        guard let source = move.scriptPath, let workDir = move.workDir, let editRoot = move.editRoot,
              let mapping = move.pathMapping
        else {
            return nil
        }
        let scriptPath = mapping.rewrite(source)
        let task = FailedTaskSpec(
            jobID: move.originalJobID,
            jobName: move.jobName,
            rawState: "PENDING",
            exitCode: "0:0",
            workDir: mapping.rewrite(workDir),
            canonicalScriptPath: scriptPath,
            editRoot: mapping.rewrite(editRoot),
            submitLine: move.submitLine.map { rewriteSubmitLine($0, using: mapping) },
            scriptArgs: move.scriptArgs,
            arrayMasterID: move.arrayRange == nil ? nil : move.originalJobID,
            arrayTaskIndex: move.arrayRange
        )
        guard let command = SbatchCommandBuilder.buildResubmitPlan(for: [task]).commands.first?.command else {
            return nil
        }
        // Insert the tag just before the script so it overrides any `--comment` already in the submit line.
        let scriptToken = " " + ShellQuoting.singleQuote(scriptPath)
        guard command.hasPrefix("'sbatch' '--parsable'"),
              let scriptRange = command.range(of: scriptToken)
        else {
            return nil
        }
        let comment = " " + ShellQuoting.singleQuote("--comment=\(move.commentTag)")
        return String(command[..<scriptRange.lowerBound]) + comment + String(command[scriptRange.lowerBound...])
    }
}
```

**Task 3 follow-up (same commit):** add the mapping to `ResubmitMove` in `Sources/SlurmMonitorCore/Resubmit/ResubmitModels.swift`. A restart must submit with the same re-rooting the transfer used, so the mapping is persisted with the move. `PathMapping` is `Codable`, so the synthesized coding keeps working and an older store file without the key still decodes (`nil`). The same edit corrects the two doc comments that still say "mirrored":

```diff
-    /// Script path under the mirrored (logical) repository root.
+    /// Script path under the logical repository root on the source cluster.
     public var scriptPath: String?
...
-    /// Mirrored (logical) repository root used on both clusters.
+    /// Logical repository root on the source cluster.
     public var editRoot: String?
     public var workDir: String?
+    /// Re-roots source paths onto the destination cluster's matching storage root; set once a destination is chosen.
+    public var pathMapping: PathMapping?
...
         self.editRoot = nil
         self.workDir = nil
+        self.pathMapping = nil
```

**Fixture gate:** the markers (`@@NOW`, `@@DISK`, …) and the `squeue -j`/`sacct -j` field lists are ours; the *content* between markers is real command output. If `fixtureSideStateOutputsParseToTheExpectedStates` fails, adjust `parseSideState` (for example the "Invalid job id" wording) to the captured text and update the matching synthetic test.

- [ ] **Step 4: Run to verify it passes.**


```bash
swt --filter ResubmitRemoteTests
```
Expected: `Test run with 47 tests in 0 suites passed` (42 synthetic + 5 fixture tests).

- [ ] **Step 5: Commit.**


```bash
cd "$WT" && git add Sources/SlurmMonitorCore/Resubmit/ResubmitRemote.swift Sources/SlurmMonitorCore/Resubmit/ResubmitModels.swift \
  Tests/SlurmMonitorCoreTests/ResubmitRemoteTests.swift \
  && git commit -m "feat(resubmit): add remote probe, submit, cancel, and side-state scripts with parsers"
```

---

## Task 7: `TargetPicker`

**Files:**
- Create: `Sources/SlurmMonitorCore/Resubmit/TargetPicker.swift`
- Create: `Tests/SlurmMonitorCoreTests/TargetPickerTests.swift`

**Interfaces:**
- Consumes: `ClusterView`, `ClusterStatus`, `ClusterConfig`, `ConnectionChain(_:).firstUsable()`, `ClusterTransport.run(_:timeout:)` (existing); `GlobusCollections` (Task 5); `ResubmitRemote.candidateProbeScript/parseCandidateProbe`, `TestOnlyRequest`, `StorageRoots`, `StorageRootsCache`, `PathMapping`, `ResubmitPaths.mapping(for:from:to:pairings:sourceCluster:destinationCluster:)` (Task 6); `ProjectGroupPairing` (Task 2); the captured `storage-roots-{nibi,tamia}.txt` and `candidate-probe.txt` fixtures; `DiskUsageReportParser.row(for:in:)` (Task 4); `FakeTransport` (existing).
- Produces:
  - `struct PickRequest` (`sourcePath`, `sourceRoots`, `repoBytes`, `repoFiles`, `test: TestOnlyRequest`, `pairings: [ProjectGroupPairing]` defaulting to empty; the coordinator passes `settings.projectGroupPairings`)
  - `struct TargetSelection` (`cluster`, `collectionID`, `destinationPath`, `mapping`, `estimatedWait`, `freeBytes`)
  - `struct TargetPickError: Error` (`reasons`, `summary`)
  - `struct TargetPicker: Sendable` with `pick(request:source:clusters:) async -> Result<TargetSelection, TargetPickError>`

Rules implemented (spec §5.5): candidates are enabled, `.live`, not the source, and have a Globus collection; each reads its storage roots (cached per cluster) and maps the repository path onto the matching root (no matching root skips it; a project group the candidate lacks falls back to the group a pairing names for that cluster, and otherwise the skip line reads `project group <g> not found on <cluster> (add a pairing in Settings)`, or `… and its paired group <p> is not there either (check the pairing in Settings)` when a pairing exists but its group is missing there), then runs one combined probe for the *mapped* path (path check, `diskusage_report`, `sbatch --test-only`). `diskusage_report` is read for the group in the mapped path, so a paired move is checked against the destination group's quota. The `--account` of the dry run is translated through the same pairings (`def-pi` on the source becomes `aip-pi` on the destination), because an account name that is invalid on the candidate would reject the estimate; a candidate must have free space ≥ repo size + 1 GiB **and** free files ≥ repo files + 1,000; rank by shortest wait, then most free space, then name. Every skip is one readable line in `TargetPickError.reasons` (`<cluster>: <reason>`, except the project-group lines, which already name the cluster). Nothing is created on a candidate during picking.

- [ ] **Step 1: Write the failing tests.** Create `Tests/SlurmMonitorCoreTests/TargetPickerTests.swift`:


```swift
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
        let roots = "@@ROOTS\n\(candidate.roots)\n@@END\n"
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

private func tamiaRig(pairings: [ProjectGroupPairing], repoBytes: Int64) throws -> (rig: Rig, request: PickRequest) {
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
        test: TestOnlyRequest(), pairings: pairings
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
```

- [ ] **Step 2: Run to verify it fails.**


```bash
swt --filter TargetPickerTests
```
Expected: FAIL (`TargetPicker`, `PickRequest` do not exist).

- [ ] **Step 3: Implement.** Create `Sources/SlurmMonitorCore/Resubmit/TargetPicker.swift`:


```swift
import Foundation

/// What the picker needs to know about the job being moved.
public struct PickRequest: Equatable, Sendable {
    /// The repository root on the source cluster, and where that cluster keeps the user's files.
    public var sourcePath: String
    public var sourceRoots: StorageRoots
    public var repoBytes: Int64
    public var repoFiles: Int
    public var test: TestOnlyRequest
    /// The user's project group pairings (`AppSettings.projectGroupPairings`).
    public var pairings: [ProjectGroupPairing]

    public init(
        sourcePath: String,
        sourceRoots: StorageRoots,
        repoBytes: Int64,
        repoFiles: Int,
        test: TestOnlyRequest,
        pairings: [ProjectGroupPairing] = []
    ) {
        self.sourcePath = sourcePath
        self.sourceRoots = sourceRoots
        self.repoBytes = repoBytes
        self.repoFiles = repoFiles
        self.test = test
        self.pairings = pairings
    }
}

public struct TargetSelection: Equatable, Sendable {
    public var cluster: ClusterConfig
    public var collectionID: String
    /// The repository root on the destination, and the mapping that produced it.
    public var destinationPath: String
    public var mapping: PathMapping
    /// Slurm's estimated wait: `--test-only` start minus the cluster's own clock.
    public var estimatedWait: TimeInterval
    public var freeBytes: Double
}

/// Why no cluster qualified, one readable line per candidate.
public struct TargetPickError: Error, Equatable, Sendable {
    public var reasons: [String]

    public var summary: String {
        reasons.isEmpty ? "No other enabled, logged-in cluster has a Globus collection configured." : reasons.joined(separator: "; ")
    }
}

/// Chooses the destination cluster: earliest `sbatch --test-only` start among clusters that pass path and quota checks.
public struct TargetPicker: Sendable {
    public static let defaultMarginBytes: Double = 1_073_741_824
    public static let defaultMarginFiles = 1_000

    private let transports: @Sendable (ClusterConfig) -> [ClusterTransport]
    private let collections: GlobusCollections
    private let rootsCache: StorageRootsCache
    private let marginBytes: Double
    private let marginFiles: Int
    private let timeout: TimeInterval
    private let now: @Sendable () -> Date

    public init(
        transports: @escaping @Sendable (ClusterConfig) -> [ClusterTransport],
        collections: GlobusCollections,
        rootsCache: StorageRootsCache = StorageRootsCache(),
        marginBytes: Double = TargetPicker.defaultMarginBytes,
        marginFiles: Int = TargetPicker.defaultMarginFiles,
        timeout: TimeInterval = 90,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.transports = transports
        self.collections = collections
        self.rootsCache = rootsCache
        self.marginBytes = marginBytes
        self.marginFiles = marginFiles
        self.timeout = timeout
        self.now = now
    }

    public func pick(
        request: PickRequest,
        source: ClusterConfig,
        clusters: [ClusterView]
    ) async -> Result<TargetSelection, TargetPickError> {
        var reasons: [String] = []
        var qualified: [TargetSelection] = []

        for view in clusters where view.config.enabled && view.config.id != source.id {
            let name = view.config.name
            guard view.status == .live else {
                reasons.append("\(name): not logged in")
                continue
            }
            guard let collectionID = collections.collectionID(forCluster: name) else {
                reasons.append("\(name): no Globus collection configured")
                continue
            }
            switch await evaluate(view.config, collectionID: collectionID, request: request, source: source) {
            case .success(let selection):
                qualified.append(selection)
            case .failure(let skip):
                reasons.append(skip.line)
            }
        }

        let ranked = qualified.sorted { lhs, rhs in
            if lhs.estimatedWait != rhs.estimatedWait { return lhs.estimatedWait < rhs.estimatedWait }
            if lhs.freeBytes != rhs.freeBytes { return lhs.freeBytes > rhs.freeBytes }
            return lhs.cluster.name < rhs.cluster.name
        }
        if let best = ranked.first {
            return .success(best)
        }
        return .failure(TargetPickError(reasons: reasons))
    }

    private struct Skip: Error { var line: String }

    private func evaluate(
        _ config: ClusterConfig,
        collectionID: String,
        request: PickRequest,
        source: ClusterConfig
    ) async -> Result<TargetSelection, Skip> {
        let name = config.name
        func skip(_ reason: String) -> Result<TargetSelection, Skip> {
            .failure(Skip(line: "\(name): \(reason)"))
        }

        guard case .success(let transport) = await ConnectionChain(transports(config)).firstUsable() else {
            return skip("not reachable")
        }

        let roots: StorageRoots
        do {
            guard let found = try await rootsCache.roots(for: config, transport: transport, timeout: timeout) else {
                return skip("storage probe output was incomplete")
            }
            roots = found
        } catch {
            return skip("probe failed (\(error))")
        }
        let mapping: PathMapping
        switch ResubmitPaths.mapping(
            for: request.sourcePath,
            from: request.sourceRoots,
            to: roots,
            pairings: request.pairings,
            sourceCluster: source.name,
            destinationCluster: name
        ) {
        case .success(let found):
            mapping = found
        case .failure(.missingOnDestination(let key)) where key.hasPrefix("project/"):
            let group = String(key.dropFirst("project/".count))
            return .failure(Skip(line: missingGroupLine(group, on: name, from: source.name, pairings: request.pairings)))
        case .failure(let error):
            return skip(error.message)
        }
        let destinationPath = mapping.rewrite(request.sourcePath)

        // A job charged to a paired project group on the source is charged to its counterpart here.
        var test = request.test
        if let account = test.account {
            test.account = pairedGroup(account, from: source.name, to: name, pairings: request.pairings) ?? account
        }
        let script = ResubmitRemote.candidateProbeScript(destinationPath: destinationPath, request: test)
        let output: String
        do {
            output = try await transport.run(script, timeout: timeout)
        } catch {
            return skip("probe failed (\(error))")
        }
        guard let probe = ResubmitRemote.parseCandidateProbe(output) else {
            return skip("probe output was incomplete")
        }

        if probe.path == .blocked {
            return skip("cannot create \(destinationPath)")
        }
        guard let row = DiskUsageReportParser.row(for: destinationPath, in: probe.disk) else {
            return skip("no diskusage_report row covers \(destinationPath)")
        }
        if row.freeBytes < Double(request.repoBytes) + marginBytes {
            return skip("not enough free space")
        }
        if row.freeFiles < request.repoFiles + marginFiles {
            return skip("not enough free file count")
        }

        switch probe.testOnly {
        case .rejected(let message):
            return skip("sbatch --test-only rejected: \(message)")
        case .start(let start):
            let wait = start.timeIntervalSince(probe.clusterNow ?? now())
            return .success(
                TargetSelection(
                    cluster: config,
                    collectionID: collectionID,
                    destinationPath: destinationPath,
                    mapping: mapping,
                    estimatedWait: wait,
                    freeBytes: row.freeBytes
                )
            )
        }
    }
    private func pairedGroup(_ group: String, from source: String, to destination: String, pairings: [ProjectGroupPairing]) -> String? {
        pairings.lazy.compactMap { $0.pairedGroup(for: group, from: source, to: destination) }.first
    }

    /// Tells the user what to do when a project group has no storage on the candidate.
    private func missingGroupLine(_ group: String, on destination: String, from source: String, pairings: [ProjectGroupPairing]) -> String {
        guard let paired = pairedGroup(group, from: source, to: destination, pairings: pairings) else {
            return "project group \(group) not found on \(destination) (add a pairing in Settings)"
        }
        return "project group \(group) not found on \(destination), and its paired group \(paired) is not there either (check the pairing in Settings)"
    }
}
```

- [ ] **Step 4: Run to verify it passes.**


```bash
swt --filter TargetPickerTests
```
Expected: `Test run with 16 tests in 0 suites passed` (6 from the original design, 7 for pairing, 3 driven by the captured nibi/tamia samples).

- [ ] **Step 5: Commit.**


```bash
cd "$WT" && git add Sources/SlurmMonitorCore/Resubmit/TargetPicker.swift Tests/SlurmMonitorCoreTests/TargetPickerTests.swift \
  && git commit -m "feat(resubmit): pick the destination cluster by estimated wait, free space, and file quota"
```

---

## Task 8: Eligibility and race decision

**Files:**
- Create: `Sources/SlurmMonitorCore/Resubmit/ResubmitEligibility.swift`
- Create: `Tests/SlurmMonitorCoreTests/ResubmitEligibilityTests.swift`

**Interfaces:**
- Consumes: `ClusterView`, `ActiveJob`, `JobState`, `ClusterSnapshot` (existing); `ResubmitMove.involves(clusterID:masterJobID:)` (Task 3); `SideState`, `ResubmitSide` (Tasks 3 and 6); fixtures `squeue-sample.txt` (also parsed with `SlurmQuery.parse` to build real `ActiveJob` rows), `scontrol-show-pending-job.txt`.
- Produces:
  - `struct EligibleJob` (`cluster`, `masterJobID`, `jobName`, `isArray`, `tasks`)
  - `enum ResubmitEligibility`: `masterID(of:)`, `tasks(of:in:)`, `eligibleJobs(clusters:moves:waitInterval:now:)`
  - `enum RaceAction` (`wait`, `cancel(loser:)`, `finish`) and `enum RaceDecision.decide(original:copy:)`

Rules (spec §5.3 and §5.8): the source must be enabled and `.live`; every visible row of the (array) job must be pending; the oldest `submitTime` must be at least the interval ago, and an unknown submit time skips the job without consuming the one-move token; any job recorded in a move (as original *or* copy, in any step) is never eligible. Eligibility does not depend on paths or project groups, so path mapping and pairings enter later (Tasks 7 and 9). Race: first-started wins; a tie or unknown start keeps the original; a side that vanished ends the race with no cancel.

- [ ] **Step 1: Write the failing tests.** Create `Tests/SlurmMonitorCoreTests/ResubmitEligibilityTests.swift`:


```swift
import Foundation
import Testing
@testable import SlurmMonitorCore

private let now = Date(timeIntervalSince1970: 1_800_000_000)
private let day = 86_400.0

private func job(
    _ id: String,
    state: JobState = .pending,
    submittedHoursAgo: Double = 30,
    name: String = "train"
) -> ActiveJob {
    ActiveJob(
        id: id,
        name: name,
        state: state,
        partition: "p",
        account: "def-pi",
        reasonOrNodes: "Priority",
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
```

- [ ] **Step 2: Run to verify it fails.**


```bash
swt --filter ResubmitEligibilityTests
```
Expected: FAIL (`ResubmitEligibility`, `RaceDecision` do not exist).

- [ ] **Step 3: Implement.** Create `Sources/SlurmMonitorCore/Resubmit/ResubmitEligibility.swift`:


```swift
import Foundation

/// A pending job (or whole pending array) that has waited long enough to move.
public struct EligibleJob: Equatable, Sendable {
    public var cluster: ClusterConfig
    public var masterJobID: String
    public var jobName: String
    public var isArray: Bool
    public var tasks: [ActiveJob]
}

/// Decides which pending jobs may start a cross-cluster move.
public enum ResubmitEligibility {
    /// `"123"`, `"123_5"`, and `"123_[0-9%2]"` map to `"123"`; heterogeneous (`+`) or non-numeric IDs map to `nil`.
    public static func masterID(of jobID: String) -> String? {
        let digits = jobID.prefix(while: \.isNumber)
        guard !digits.isEmpty else { return nil }
        let rest = jobID.dropFirst(digits.count)
        guard rest.isEmpty || rest.hasPrefix("_") else { return nil }
        return String(digits)
    }

    /// Every visible active row of `masterJobID` on `view`.
    public static func tasks(of masterJobID: String, in view: ClusterView) -> [ActiveJob] {
        (view.snapshot?.active ?? []).filter { masterID(of: $0.id) == masterJobID }
    }

    public static func eligibleJobs(
        clusters: [ClusterView],
        moves: [ResubmitMove],
        waitInterval: TimeInterval,
        now: Date
    ) -> [EligibleJob] {
        var result: [EligibleJob] = []

        for view in clusters where view.config.enabled && view.status == .live {
            guard let active = view.snapshot?.active else { continue }

            var order: [String] = []
            var groups: [String: [ActiveJob]] = [:]
            for job in active {
                guard let master = masterID(of: job.id) else { continue }
                if groups[master] == nil { order.append(master) }
                groups[master, default: []].append(job)
            }

            for master in order {
                guard let tasks = groups[master], tasks.allSatisfy({ $0.state == .pending }) else { continue }
                guard !moves.contains(where: { $0.involves(clusterID: view.config.id, masterJobID: master) }) else { continue }
                guard let submitted = tasks.compactMap(\.submitTime).min() else { continue }
                guard now.timeIntervalSince(submitted) >= waitInterval else { continue }
                result.append(
                    EligibleJob(
                        cluster: view.config,
                        masterJobID: master,
                        jobName: tasks[0].name,
                        isArray: tasks.contains { $0.id.contains("_") },
                        tasks: tasks
                    )
                )
            }
        }
        return result
    }
}

/// What to do next when both copies of a job are queued.
public enum RaceAction: Equatable, Sendable {
    case wait
    case cancel(loser: ResubmitSide)
    case finish
}

/// First-started wins; a tie or unknown start time keeps the original.
public enum RaceDecision {
    public static func decide(original: SideState, copy: SideState) -> RaceAction {
        switch (original, copy) {
        case (.started(let originalStart), .started(let copyStart)):
            if let originalStart, let copyStart, copyStart < originalStart {
                return .cancel(loser: .original)
            }
            return .cancel(loser: .copy)
        case (.started, .gone), (.gone, .started):
            return .finish
        case (.started, .pending):
            return .cancel(loser: .copy)
        case (.pending, .started):
            return .cancel(loser: .original)
        case (.gone, _), (_, .gone):
            return .finish
        case (.pending, .pending):
            return .wait
        }
    }
}
```

- [ ] **Step 4: Run to verify it passes.**


```bash
swt --filter ResubmitEligibilityTests
```
Expected: `Test run with 12 tests in 0 suites passed` (9 synthetic + 3 fixture tests).

- [ ] **Step 5: Commit.**


```bash
cd "$WT" && git add Sources/SlurmMonitorCore/Resubmit/ResubmitEligibility.swift Tests/SlurmMonitorCoreTests/ResubmitEligibilityTests.swift \
  && git commit -m "feat(resubmit): decide which pending jobs may move and which side wins the race"
```

---


## Task 9: `ResubmitCoordinator` pipeline (inspect, pick, transfer, submit)

**Files:**
- Create: `Sources/SlurmMonitorCore/Resubmit/ResubmitCoordinator.swift`
- Create: `Tests/SlurmMonitorCoreTests/ResubmitRig.swift`
- Create: `Tests/SlurmMonitorCoreTests/ResubmitCoordinatorTests.swift`
- Modify (Step 0, accounts and copy tags): `Model/AppSettings.swift` (`SlurmAccount`), `Resubmit/ResubmitModels.swift` (`destinationAccount`, `commentTagPrefix`), `Resubmit/ResubmitRemote.swift` (`StorageRoots.accounts`, `@@ACCOUNTS` in the storage probe, `--account` in `submitCommand`), `Resubmit/TargetPicker.swift` (`TargetSelection.account`), `Resubmit/ResubmitEligibility.swift` (tagged copies), `Slurm/SlurmModels.swift` and `Slurm/SlurmQuery.swift` (`ActiveJob.comment` from a `@@COMMENT` section), their tests, and the two `storage-roots-*` fixtures (re-captured read-only with the new script)

**Interfaces:**
- Consumes (all existing in the repo): `SlurmJobInspector.inspect(jobs:username:transport:timeout:)` and `InspectedJobResult` (the pending master job id is wrapped in an `EndedJob` so the inspector reads its `scontrol` metadata and resolves `editRoot`, exactly as for failed jobs), `FailedTaskSpec`, `SummaryMailer.send(to:settings:subject:body:)`, `AutoDebugNotification`, `ClusterError`, `ConnectionChain`, `FakeTransport`.
  From earlier tasks: `ResubmitStore`/`ResubmitMove` (3), `TargetPicker` (7), `ResubmitRemote`/`ResubmitPaths` (6), `GlobusTransferring` (5), `ResubmitEligibility` (8), `AppSettings.autoResubmit*` (2).
- Produces:
  - `@MainActor public final class ResubmitCoordinator: ObservableObject`
    - `init(store:globus:collections:mailer:transports:notifier:now:waitOverride:stallWindow:)` (unchanged)
    - `@Published moves: [ResubmitMove]`, `@Published globusStatus: GlobusSessionStatus?`, `hasActiveWork: Bool`
    - `reconcile(clusters:settings:) async`
    - `move(forClusterID:jobID:) -> (move: ResubmitMove, side: ResubmitSide)?`
  - Test support: `ResubmitRig` (scripted remote world behind two `FakeTransport`s), `ResubmitGlobus`, `ResubmitMailer`, `ResubmitNotes`, `ResubmitClock`, `resubmitOn`.

Pipeline and failure rules implemented here (spec §5.3–§5.7, §5.9, §5.10):
- `reconcile` first advances every non-terminal move, then (feature on) checks the Globus session and starts a move for each newly eligible job. A re-entrancy guard makes a double refresh harmless.
- `runStart`: inspect (pending id wrapped in an `EndedJob`) → repository probe (size, logical root, script text) → classify the logical root against the source cluster's storage roots (outside every root: the move fails and nothing is resubmitted) → `TargetPicker` (maps the path onto each candidate) → warn about script-body paths the mapping would not carry (notification only, move continues) → `mkdir -p` on the mapped destination path → **one** `globus transfer` from the source path to the mapped path. The task id is saved immediately after Globus accepts it. A move that finds another `.transferring` move targeting the same destination tree waits (spec §5.3 serialization).
- **Project group pairing (from Tasks 2, 6 and 7).** `reconcile(clusters:settings:)` hands `settings.projectGroupPairings` down to the pick step as `PickRequest(pairings:)`, and the submit step must use the same pairings for the destination `--account` (the picker already tests the paired account). The submit line's `--account=` is not rewritten by `ResubmitPaths.rewriteSubmitLine`, which only re-roots paths, so this is part of the Task 9 work and needs its own test.
- **Accounts (decided by Yu Chu after the read-only check on 2026-12-06).** nibi charges `def-wangcs_cpu` / `def-wangcs_gpu` (two associations), tamia a plain `aip-wangcs`; rorqual was not checked (MFA session expired). `SlurmAccount.translate` (in `AppSettings.swift`, next to `ProjectGroupPairing`) is the one translation used by both the picker's `--test-only` and the real submission: drop a `_cpu`/`_gpu` suffix to get the group, map the group through the pairings, then pick the destination's own association: `<group>_gpu` for a job with GPUs, else `<group>_cpu`, else the plain `<group>`; with no known association the source's naming style is kept. The destination's associations come from `sacctmgr -n -P show assoc user="$USER" format=account`, added as an `@@ACCOUNTS` section to the once-per-cluster storage probe (cached with the roots) rather than to the candidate probe, because the dry run inside the candidate probe already needs the translated account. No cluster names are hard-coded. The picker returns the account it tested (`TargetSelection.account`); the move stores it (`destinationAccount`) and `submitCommand` adds `--account=<it>` just before the script, after the user's own flags, so it beats both a submit-line `--account` and an `#SBATCH --account` line.
- **Copies are recognised by their tag.** The app's `squeue` query gains a `@@COMMENT` section listing pending jobs whose comment contains `smon-move:` (`ActiveJob.comment`); `ResubmitEligibility` never starts a move for such a job, so a copy cannot move again even after its move record is pruned from history.
- **The move is on disk before any slow step.** `reconcile` appends and persists the move before inspecting, so a second tick (guarded by `isReconciling`) or a restarted app sees the job as taken. Picking runs in the nonisolated `TargetPicker` (off the main actor) while the move shows `.picking`; a long pick only delays the next reconcile.
- Transient transport trouble (`ClusterError`, an unreachable cluster, a probe that was cut off) leaves the move where it is and retries on the next reconcile. Real answers (ineligible job, no qualifying cluster, Globus failure, rejected `sbatch`) fail the move: macOS notification always, email only when `settings.shouldEmailResubmitFailures`.
- `runTransfer`: succeeded → submit; failed → fail; no progress for `stallWindow` → cancel the task and fail; an expired session or missing CLI mid-transfer fails with the Globus message. `runSubmit` runs the idempotent submit script from the mapped `WorkDir` (the move's saved `pathMapping`), records the copy job id, and enters `.racing`. Racing and cancelling are Task 10, so `.racing`/`.cancellingLoser` moves are left alone for now.

- [ ] **Step 0: Accounts and copy tags in the earlier files.** Write the tests first (the test half of the patch), run them to see them fail, then apply the source half. Re-capture the two `storage-roots-*` fixtures read-only with the new script over the existing ssh sessions and redact them as before.

Tests and fixtures:

```diff
diff --git a/Tests/SlurmMonitorCoreTests/Fixtures/storage-roots-nibi.txt b/Tests/SlurmMonitorCoreTests/Fixtures/storage-roots-nibi.txt
index 8cbb94e..11acfa4 100644
--- a/Tests/SlurmMonitorCoreTests/Fixtures/storage-roots-nibi.txt
+++ b/Tests/SlurmMonitorCoreTests/Fixtures/storage-roots-nibi.txt
@@ -5,4 +5,7 @@ scratch|/home/tester/scratch|/scratch/tester
 scratch|/scratch/tester|/scratch/tester
 project/def-pi|/project/def-pi|/project/6000000
 project/def-pi|/home/tester/projects/def-pi|/project/6000000
+@@ACCOUNTS
+def-pi_cpu
+def-pi_gpu
 @@END
diff --git a/Tests/SlurmMonitorCoreTests/Fixtures/storage-roots-tamia.txt b/Tests/SlurmMonitorCoreTests/Fixtures/storage-roots-tamia.txt
index dc41b3a..42ab719 100644
--- a/Tests/SlurmMonitorCoreTests/Fixtures/storage-roots-tamia.txt
+++ b/Tests/SlurmMonitorCoreTests/Fixtures/storage-roots-tamia.txt
@@ -2,4 +2,6 @@
 home|/home/l/tester|/home/l/tester
 scratch|/scratch/l/tester|/scratch/l/tester
 project/aip-pi|/project/aip-pi|/project/6000000
+@@ACCOUNTS
+aip-pi
 @@END
diff --git a/Tests/SlurmMonitorCoreTests/ResubmitEligibilityTests.swift b/Tests/SlurmMonitorCoreTests/ResubmitEligibilityTests.swift
index 78e4320..4f5b440 100644
--- a/Tests/SlurmMonitorCoreTests/ResubmitEligibilityTests.swift
+++ b/Tests/SlurmMonitorCoreTests/ResubmitEligibilityTests.swift
@@ -92,6 +92,13 @@ private func eligible(_ views: [ClusterView], moves: [ResubmitMove] = [], hours:
     #expect(eligible([source, destination]).map(\.masterJobID).sorted() == ["100", "555"])
 }
 
+@Test func aCopyTaggedByAnEarlierMoveIsNeverMovedAgainEvenWithoutItsRecord() {
+    var copy = job("555_[0-99%10]")
+    copy.comment = "smon-move:3f0c2b1e-0000-4000-8000-000000000000"
+
+    #expect(eligible([view(jobs: [copy, job("556")])]).map(\.masterJobID) == ["556"])
+}
+
 @Test func tasksOfReturnsEveryRowOfTheMasterJob() {
     let cluster = view(jobs: [job("7_1"), job("7_2"), job("8")])
 
diff --git a/Tests/SlurmMonitorCoreTests/ResubmitRemoteTests.swift b/Tests/SlurmMonitorCoreTests/ResubmitRemoteTests.swift
index ca0030e..4bfa618 100644
--- a/Tests/SlurmMonitorCoreTests/ResubmitRemoteTests.swift
+++ b/Tests/SlurmMonitorCoreTests/ResubmitRemoteTests.swift
@@ -296,6 +296,26 @@ private func pendingMove() -> ResubmitMove {
     #expect(userComment.lowerBound < ourComment.lowerBound)
 }
 
+@Test func submitCommandChargesTheDestinationAccountAfterTheUserFlags() throws {
+    var move = pendingMove()
+    move.submitLine = "sbatch -J train --account=def-wangcs_gpu --array=0-99%10 /project/def-pi/repo/train.slurm --lr 1e-4"
+    move.destinationAccount = "aip-wangcs"
+
+    let command = try #require(ResubmitPaths.submitCommand(for: move))
+
+    // sbatch keeps the last `--account`, and a command-line flag beats `#SBATCH --account` in the script.
+    #expect(command.contains("'--account=aip-wangcs' '--comment=smon-move:\(move.id.uuidString.lowercased())' '/project/def-pi/repo/train.slurm'"))
+    let userAccount = try #require(command.range(of: "'--account=def-wangcs_gpu'"))
+    let ourAccount = try #require(command.range(of: "'--account=aip-wangcs'"))
+    #expect(userAccount.lowerBound < ourAccount.lowerBound)
+}
+
+@Test func submitCommandLeavesTheAccountAloneWhenNoneWasChosen() throws {
+    let command = try #require(ResubmitPaths.submitCommand(for: pendingMove()))
+
+    #expect(!command.contains("--account"))
+}
+
 @Test func submitCommandOmitsArrayForAPlainJob() throws {
     var move = pendingMove()
     move.arrayRange = nil
@@ -629,6 +649,27 @@ private func pairedMapping(
     )
 }
 
+@Test func fixtureStorageRootsListTheUsersSlurmAccounts() throws {
+    let nibi = try #require(ResubmitRemote.parseStorageRoots(try ResubmitFixture.text("storage-roots-nibi.txt")))
+    let tamia = try #require(ResubmitRemote.parseStorageRoots(try ResubmitFixture.text("storage-roots-tamia.txt")))
+
+    #expect(nibi.accounts == ["def-pi_cpu", "def-pi_gpu"])
+    #expect(tamia.accounts == ["aip-pi"])
+}
+
+@Test func storageRootsAccountsSkipBlankAndErrorLines() throws {
+    let output = "@@ROOTS\nhome|/home/tester|\n@@ACCOUNTS\n\ndef-pi_cpu\nsacctmgr: error: Problem talking to the database\ndef-pi_cpu\n@@END\n"
+
+    let roots = try #require(ResubmitRemote.parseStorageRoots(output))
+
+    #expect(roots.accounts == ["def-pi_cpu"])
+    #expect(roots.roots.map(\.key) == ["home"])
+}
+
+@Test func storageRootsScriptAsksSlurmForTheUsersAssociations() {
+    #expect(ResubmitRemote.storageRootsScript().contains(#"sacctmgr -n -P show assoc user="$USER" format=account"#))
+}
+
 @Test func storageRootsScriptNeverScansTheClusterWideProjectDirectory() {
     let script = ResubmitRemote.storageRootsScript()
 
diff --git a/Tests/SlurmMonitorCoreTests/ResubmitSettingsTests.swift b/Tests/SlurmMonitorCoreTests/ResubmitSettingsTests.swift
index 1fb3d4c..89a3ac5 100644
--- a/Tests/SlurmMonitorCoreTests/ResubmitSettingsTests.swift
+++ b/Tests/SlurmMonitorCoreTests/ResubmitSettingsTests.swift
@@ -71,3 +71,52 @@ import Testing
     #expect(pairing.pairedGroup(for: "def-other", from: "nibi", to: "tamia") == nil)
     #expect(pairing.pairedGroup(for: "def-wangcs", from: "nibi", to: "rorqual") == nil)
 }
+
+// MARK: Slurm account translation
+
+private let wangcs = [ProjectGroupPairing(["nibi": "def-wangcs", "tamia": "aip-wangcs"])]
+private let nibiAccounts = ["def-wangcs_cpu", "def-wangcs_gpu"]
+private let tamiaAccounts = ["aip-wangcs"]
+
+@Test func slurmAccountGroupDropsTheCPUOrGPUSuffix() {
+    #expect(SlurmAccount.group(of: "def-wangcs_gpu") == "def-wangcs")
+    #expect(SlurmAccount.group(of: "def-wangcs_cpu") == "def-wangcs")
+    #expect(SlurmAccount.group(of: "aip-wangcs") == "aip-wangcs")
+    #expect(SlurmAccount.group(of: "rrg-x_gpux") == "rrg-x_gpux")
+}
+
+@Test func aSuffixedAccountMapsToThePairedPlainAccount() {
+    for account in nibiAccounts {
+        #expect(
+            SlurmAccount.translate(account, from: "nibi", to: "tamia", pairings: wangcs, destinationAccounts: tamiaAccounts, usesGPUs: true)
+                == "aip-wangcs"
+        )
+    }
+}
+
+@Test func aPlainAccountPicksTheGPUOrCPUAccountTheDestinationHas() {
+    #expect(
+        SlurmAccount.translate("aip-wangcs", from: "tamia", to: "nibi", pairings: wangcs, destinationAccounts: nibiAccounts, usesGPUs: true)
+            == "def-wangcs_gpu"
+    )
+    #expect(
+        SlurmAccount.translate("aip-wangcs", from: "tamia", to: "nibi", pairings: wangcs, destinationAccounts: nibiAccounts, usesGPUs: false)
+            == "def-wangcs_cpu"
+    )
+}
+
+@Test func withoutAPairingTheGroupStaysAndOnlyTheSuffixFollowsTheDestination() {
+    #expect(
+        SlurmAccount.translate("def-wangcs_cpu", from: "nibi", to: "rorqual", pairings: [], destinationAccounts: nibiAccounts, usesGPUs: true)
+            == "def-wangcs_gpu"
+    )
+    #expect(
+        SlurmAccount.translate("def-wangcs_gpu", from: "nibi", to: "other", pairings: [], destinationAccounts: ["def-wangcs"], usesGPUs: true)
+            == "def-wangcs"
+    )
+}
+
+@Test func unknownDestinationAccountsKeepTheSourcesNamingStyle() {
+    #expect(SlurmAccount.translate("def-wangcs_cpu", from: "nibi", to: "tamia", pairings: wangcs, destinationAccounts: [], usesGPUs: true) == "aip-wangcs_gpu")
+    #expect(SlurmAccount.translate("aip-wangcs", from: "tamia", to: "nibi", pairings: wangcs, destinationAccounts: [], usesGPUs: true) == "def-wangcs")
+}
diff --git a/Tests/SlurmMonitorCoreTests/SlurmQueryTests.swift b/Tests/SlurmMonitorCoreTests/SlurmQueryTests.swift
index 1822cc1..b1645d9 100644
--- a/Tests/SlurmMonitorCoreTests/SlurmQueryTests.swift
+++ b/Tests/SlurmMonitorCoreTests/SlurmQueryTests.swift
@@ -153,6 +153,8 @@ private let fullSampleOutput = """
     squeue -u "$USER" -h -o '%i|%j|%T|%P|%a|%M|%l|%D|%C|%m|%b|%R|%V|%S|%Z' || echo "@@ERR squeue $?"
     echo '@@START'
     squeue -u "$USER" -h -t PD --start -o '%i|%S' 2>/dev/null || true
+    echo '@@COMMENT'
+    squeue -u "$USER" -h -t PD -o '%i|%k' 2>/dev/null | grep -F 'smon-move:' || true
     echo '@@ENDED'
     sacct -u "$USER" -X -n -P -S now-7days -o JobID,JobName,State,ExitCode,End,Elapsed 2>/dev/null || true
     echo '@@DONE'
@@ -194,3 +196,21 @@ private let fullSampleOutput = """
     #expect(s.active.count == 1)
     #expect(s.active[0].id == "101" && s.active[0].workDir == "/tmp")
 }
+
+@Test func pendingJobsTaggedByAResubmissionCarryTheirComment() throws {
+    let out = """
+    @@ACTIVE
+    555_[0-9]|train|PENDING|p|def-pi_gpu|0:00|1:00:00|1|4|4G|N/A|(Priority)|2026-12-05T10:00:00|N/A|/project/def-pi/repo
+    556|other|PENDING|p|def-pi_gpu|0:00|1:00:00|1|4|4G|N/A|(Priority)|2026-12-05T10:00:00|N/A|/project/def-pi/repo
+    @@START
+    @@COMMENT
+    555_[0-9]|smon-move:3f0c|with a pipe
+    @@ENDED
+    @@DONE
+    """
+
+    let snapshot = try SlurmQuery.parse(out, clusterID: UUID(), fetchedAt: Date())
+
+    #expect(snapshot.active.map(\.comment) == ["smon-move:3f0c|with a pipe", nil])
+}
+
diff --git a/Tests/SlurmMonitorCoreTests/TargetPickerTests.swift b/Tests/SlurmMonitorCoreTests/TargetPickerTests.swift
index 5992039..ee4ef85 100644
--- a/Tests/SlurmMonitorCoreTests/TargetPickerTests.swift
+++ b/Tests/SlurmMonitorCoreTests/TargetPickerTests.swift
@@ -13,6 +13,7 @@ private struct Candidate {
     var disk = "/project (group def-pi)   100GB/1TB   10/1000k"
     var testOnly = "sbatch: Job 1 to start at 2026-12-05T12:00:00 using 1 processors on nodes n1 in partition p"
     var roots = "home|/home/t/tester|\nproject/def-pi|/project/def-pi|"
+    var accounts = ""
 }
 
 private func probeOutput(_ candidate: Candidate) -> String {
@@ -50,7 +51,7 @@ private func rig(_ candidates: [Candidate], collections: [String: String]? = nil
         )
         views.append(ClusterView(config: config, status: candidate.status))
         let output = probeOutput(candidate)
-        let roots = "@@ROOTS\n\(candidate.roots)\n@@END\n"
+        let roots = "@@ROOTS\n\(candidate.roots)\n@@ACCOUNTS\n\(candidate.accounts)\n@@END\n"
         let transport = FakeTransport(runHandler: { script, _ in script.contains("@@ROOTS") ? roots : output })
         transports[config.id] = transport
         byName[candidate.name] = transport
@@ -253,7 +254,11 @@ private func pickRequest(account: String? = nil, pairings: [ProjectGroupPairing]
 
 // MARK: Captured samples (nibi source, tamia candidate)
 
-private func tamiaRig(pairings: [ProjectGroupPairing], repoBytes: Int64) throws -> (rig: Rig, request: PickRequest) {
+private func tamiaRig(
+    pairings: [ProjectGroupPairing],
+    repoBytes: Int64,
+    test: TestOnlyRequest = TestOnlyRequest()
+) throws -> (rig: Rig, request: PickRequest) {
     let nibiRoots = try #require(ResubmitRemote.parseStorageRoots(try ResubmitFixture.text("storage-roots-nibi.txt")))
     let roots = try ResubmitFixture.text("storage-roots-tamia.txt")
     let probe = try ResubmitFixture.text("candidate-probe.txt")
@@ -266,7 +271,7 @@ private func tamiaRig(pairings: [ProjectGroupPairing], repoBytes: Int64) throws
     )
     let request = PickRequest(
         sourcePath: "/project/def-pi/repo", sourceRoots: nibiRoots, repoBytes: repoBytes, repoFiles: 100,
-        test: TestOnlyRequest(), pairings: pairings
+        test: test, pairings: pairings
     )
     let views = [ClusterView(config: nibi, status: .live), ClusterView(config: tamia, status: .live)]
     return (Rig(views: views, picker: picker, source: nibi, transports: ["tamia": transport]), request)
@@ -303,3 +308,39 @@ private func tamiaRig(pairings: [ProjectGroupPairing], repoBytes: Int64) throws
 
     #expect(result.failureValue?.reasons == ["tamia: not enough free space"])
 }
+
+@Test func fixtureNibiGPUAccountIsChargedToThePairedTamiaAccount() async throws {
+    let (rig, request) = try tamiaRig(
+        pairings: [ProjectGroupPairing(["nibi": "def-pi", "tamia": "aip-pi"])],
+        repoBytes: 1_000_000,
+        test: TestOnlyRequest(account: "def-pi_gpu", gpus: 4)
+    )
+    let transport = try #require(rig.transports["tamia"])
+
+    let selection = try await rig.picker.pick(request: request, source: rig.source, clusters: rig.views).get()
+
+    #expect(selection.account == "aip-pi")
+    #expect(try #require(transport.scripts.first { !$0.contains("@@ROOTS") }).contains("'--account=aip-pi'"))
+}
+
+// MARK: Account naming per cluster
+
+private let suffixedRoots = "home|/home/t/tester|\nproject/def-wangcs|/project/def-wangcs|"
+private let toSuffixed = [ProjectGroupPairing(["source": "aip-wangcs", "alpha": "def-wangcs"])]
+
+private func plainAccountRequest(gpus: Int?) -> PickRequest {
+    PickRequest(
+        sourcePath: "/home/tester/repo", sourceRoots: sourceRoots, repoBytes: 1_000_000, repoFiles: 100,
+        test: TestOnlyRequest(account: "aip-wangcs", gpus: gpus), pairings: toSuffixed
+    )
+}
+
+@Test func pickerChargesTheGPUAccountWhenTheDestinationSplitsAccountsByResource() async throws {
+    let rig = rig([Candidate(name: "alpha", disk: "/home (user tester)   1GB/50GB   10/500k", roots: suffixedRoots, accounts: "def-wangcs_cpu\ndef-wangcs_gpu")])
+
+    let gpu = try await rig.picker.pick(request: plainAccountRequest(gpus: 2), source: rig.source, clusters: rig.views).get()
+    let cpu = try await rig.picker.pick(request: plainAccountRequest(gpus: nil), source: rig.source, clusters: rig.views).get()
+
+    #expect(gpu.account == "def-wangcs_gpu")
+    #expect(cpu.account == "def-wangcs_cpu")
+}
```

Source:

```diff
diff --git a/Sources/SlurmMonitorCore/Model/AppSettings.swift b/Sources/SlurmMonitorCore/Model/AppSettings.swift
index abcee36..668cae0 100644
--- a/Sources/SlurmMonitorCore/Model/AppSettings.swift
+++ b/Sources/SlurmMonitorCore/Model/AppSettings.swift
@@ -92,6 +92,39 @@ public struct ProjectGroupPairing: Codable, Equatable, Sendable {
     }
 }
 
+/// Slurm account names on Alliance clusters: a plain project group (`aip-wangcs`) or the group with a
+/// `_cpu`/`_gpu` suffix (`def-wangcs_gpu`), depending on the cluster.
+public enum SlurmAccount {
+    private static let suffixes = ["_cpu", "_gpu"]
+
+    /// `def-wangcs_gpu` → `def-wangcs`; a plain account is its own group.
+    public static func group(of account: String) -> String {
+        for suffix in suffixes where account.hasSuffix(suffix) {
+            return String(account.dropLast(suffix.count))
+        }
+        return account
+    }
+
+    /// The account to charge on `destination` for a job charged to `account` on `source`.
+    /// The group goes through `pairings`; the destination's associations decide plain or `_gpu`/`_cpu`
+    /// (`_gpu` when the job requests GPUs). When neither is known there, the source's naming style is kept.
+    public static func translate(
+        _ account: String,
+        from source: String,
+        to destination: String,
+        pairings: [ProjectGroupPairing],
+        destinationAccounts: [String],
+        usesGPUs: Bool
+    ) -> String {
+        let group = group(of: account)
+        let target = pairings.lazy.compactMap { $0.pairedGroup(for: group, from: source, to: destination) }.first ?? group
+        let suffixed = target + (usesGPUs ? "_gpu" : "_cpu")
+        if destinationAccounts.contains(suffixed) { return suffixed }
+        if destinationAccounts.contains(target) { return target }
+        return account == group ? target : suffixed
+    }
+}
+
 /// Global application preferences persisted in `UserDefaults`.
 public struct AppSettings: Codable, Equatable, Sendable {
     private static let storageKey = "appSettings"
diff --git a/Sources/SlurmMonitorCore/Resubmit/ResubmitEligibility.swift b/Sources/SlurmMonitorCore/Resubmit/ResubmitEligibility.swift
index 380ea30..02b5923 100644
--- a/Sources/SlurmMonitorCore/Resubmit/ResubmitEligibility.swift
+++ b/Sources/SlurmMonitorCore/Resubmit/ResubmitEligibility.swift
@@ -47,6 +47,8 @@ public enum ResubmitEligibility {
             for master in order {
                 guard let tasks = groups[master], tasks.allSatisfy({ $0.state == .pending }) else { continue }
                 guard !moves.contains(where: { $0.involves(clusterID: view.config.id, masterJobID: master) }) else { continue }
+                // A copy this app submitted keeps its tag after the move record is pruned, so it never moves twice.
+                guard !tasks.contains(where: { $0.comment?.contains(ResubmitMove.commentTagPrefix) == true }) else { continue }
                 guard let submitted = tasks.compactMap(\.submitTime).min() else { continue }
                 guard now.timeIntervalSince(submitted) >= waitInterval else { continue }
                 result.append(
diff --git a/Sources/SlurmMonitorCore/Resubmit/ResubmitModels.swift b/Sources/SlurmMonitorCore/Resubmit/ResubmitModels.swift
index 406fc31..dc91e47 100644
--- a/Sources/SlurmMonitorCore/Resubmit/ResubmitModels.swift
+++ b/Sources/SlurmMonitorCore/Resubmit/ResubmitModels.swift
@@ -65,6 +65,8 @@ public struct ResubmitMove: Codable, Identifiable, Equatable, Sendable {
     public var workDir: String?
     /// Re-roots source paths onto the destination cluster's matching storage root; set once a destination is chosen.
     public var pathMapping: PathMapping?
+    /// Slurm account for the copy on the destination (`SlurmAccount.translate`); `nil` keeps the submit line's own.
+    public var destinationAccount: String?
     public var globusTaskID: String?
     public var copyJobID: String?
     public var loser: ResubmitSide?
@@ -106,6 +108,7 @@ public struct ResubmitMove: Codable, Identifiable, Equatable, Sendable {
         self.editRoot = nil
         self.workDir = nil
         self.pathMapping = nil
+        self.destinationAccount = nil
         self.globusTaskID = nil
         self.copyJobID = nil
         self.loser = nil
@@ -120,9 +123,12 @@ public struct ResubmitMove: Codable, Identifiable, Equatable, Sendable {
         self.updatedAt = updatedAt ?? createdAt
     }
 
+    /// Start of every `commentTag`; a pending job whose comment carries it is a copy and never moves again.
+    public static let commentTagPrefix = "smon-move:"
+
     /// `sbatch --comment` value that tags the copy so a restart can find an already-accepted submission.
     public var commentTag: String {
-        "smon-move:\(id.uuidString.lowercased())"
+        "\(Self.commentTagPrefix)\(id.uuidString.lowercased())"
     }
 
     /// `true` when `jobID` on `clusterID` is this move's original or its copy (one-move rule).
diff --git a/Sources/SlurmMonitorCore/Resubmit/ResubmitRemote.swift b/Sources/SlurmMonitorCore/Resubmit/ResubmitRemote.swift
index 460be28..2bc90c7 100644
--- a/Sources/SlurmMonitorCore/Resubmit/ResubmitRemote.swift
+++ b/Sources/SlurmMonitorCore/Resubmit/ResubmitRemote.swift
@@ -127,12 +127,15 @@ public struct StorageRoot: Equatable, Sendable {
     var prefixes: [String] { [path] + aliases }
 }
 
-/// Where a cluster keeps the user's files, found once per cluster over ssh.
+/// Where a cluster keeps the user's files, and which Slurm accounts the user may charge there, found once per cluster over ssh.
 public struct StorageRoots: Equatable, Sendable {
     public var roots: [StorageRoot]
+    /// The user's Slurm associations (`sacctmgr show assoc`), for example `def-pi_cpu` and `def-pi_gpu`; empty when unknown.
+    public var accounts: [String]
 
-    public init(_ roots: [StorageRoot] = []) {
+    public init(_ roots: [StorageRoot] = [], accounts: [String] = []) {
         self.roots = roots
+        self.accounts = accounts
     }
 
     public func root(forKey key: String) -> StorageRoot? {
@@ -274,7 +277,7 @@ public enum ResubmitRemote {
 
     // MARK: Storage roots
 
-    /// Lists `key|path|readlink -f path` for home, scratch and the user's own project groups.
+    /// Lists `key|path|readlink -f path` for home, scratch and the user's own project groups, then the user's Slurm accounts.
     /// Never lists `/project/*`: that holds every group on the cluster (17,935 directories, about a minute, on nibi).
     public static func storageRootsScript() -> String {
         #"""
@@ -288,6 +291,8 @@ public enum ResubmitRemote {
         for d in "$HOME"/projects/*; do
           case "${d##*/}" in *[!0-9]*) emit "project/${d##*/}" "$d" ;; esac
         done
+        echo '@@ACCOUNTS'
+        sacctmgr -n -P show assoc user="$USER" format=account 2>/dev/null
         echo '@@END'
         """#
     }
@@ -296,13 +301,20 @@ public enum ResubmitRemote {
     public static func parseStorageRoots(_ output: String) -> StorageRoots? {
         var order: [String] = []
         var byKey: [String: StorageRoot] = [:]
+        var accounts: [String] = []
         var inRoots = false
+        var inAccounts = false
         var sawEnd = false
 
         for raw in output.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
             let line = raw.trimmingCharacters(in: .whitespaces)
             if line == "@@ROOTS" { inRoots = true; continue }
-            if line == "@@END" { sawEnd = true; continue }
+            if line == "@@ACCOUNTS" { inRoots = false; inAccounts = true; continue }
+            if line == "@@END" { sawEnd = true; inAccounts = false; continue }
+            if inAccounts {
+                if !line.isEmpty, !line.contains(where: \.isWhitespace), !accounts.contains(line) { accounts.append(line) }
+                continue
+            }
             let fields = line.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
             guard inRoots, fields.count == 3, fields[1].hasPrefix("/") else { continue }
             let key = fields[0]
@@ -316,7 +328,7 @@ public enum ResubmitRemote {
         }
 
         guard sawEnd, byKey["home"] != nil else { return nil }
-        return StorageRoots(order.compactMap { byKey[$0] })
+        return StorageRoots(order.compactMap { byKey[$0] }, accounts: accounts)
     }
 
     // MARK: Candidate probe
@@ -623,14 +635,15 @@ public enum ResubmitPaths {
         guard let command = SbatchCommandBuilder.buildResubmitPlan(for: [task]).commands.first?.command else {
             return nil
         }
-        // Insert the tag just before the script so it overrides any `--comment` already in the submit line.
+        // Insert the tag (and the destination account) just before the script so they override the submit line's own.
         let scriptToken = " " + ShellQuoting.singleQuote(scriptPath)
         guard command.hasPrefix("'sbatch' '--parsable'"),
               let scriptRange = command.range(of: scriptToken)
         else {
             return nil
         }
+        let account = move.destinationAccount.map { " " + ShellQuoting.singleQuote("--account=\($0)") } ?? ""
         let comment = " " + ShellQuoting.singleQuote("--comment=\(move.commentTag)")
-        return String(command[..<scriptRange.lowerBound]) + comment + String(command[scriptRange.lowerBound...])
+        return String(command[..<scriptRange.lowerBound]) + account + comment + String(command[scriptRange.lowerBound...])
     }
 }
diff --git a/Sources/SlurmMonitorCore/Resubmit/TargetPicker.swift b/Sources/SlurmMonitorCore/Resubmit/TargetPicker.swift
index ac2e7bc..0f4e98f 100644
--- a/Sources/SlurmMonitorCore/Resubmit/TargetPicker.swift
+++ b/Sources/SlurmMonitorCore/Resubmit/TargetPicker.swift
@@ -37,6 +37,8 @@ public struct TargetSelection: Equatable, Sendable {
     /// Slurm's estimated wait: `--test-only` start minus the cluster's own clock.
     public var estimatedWait: TimeInterval
     public var freeBytes: Double
+    /// The account the dry run charged on this cluster (`SlurmAccount.translate`), reused for the real submission.
+    public var account: String?
 }
 
 /// Why no cluster qualified, one readable line per candidate.
@@ -161,10 +163,17 @@ public struct TargetPicker: Sendable {
         }
         let destinationPath = mapping.rewrite(request.sourcePath)
 
-        // A job charged to a paired project group on the source is charged to its counterpart here.
+        // The job's account, in this cluster's naming: paired group, plain or `_gpu`/`_cpu` as its associations say.
         var test = request.test
-        if let account = test.account {
-            test.account = pairedGroup(account, from: source.name, to: name, pairings: request.pairings) ?? account
+        test.account = test.account.map {
+            SlurmAccount.translate(
+                $0,
+                from: source.name,
+                to: name,
+                pairings: request.pairings,
+                destinationAccounts: roots.accounts,
+                usesGPUs: (test.gpus ?? 0) > 0
+            )
         }
         let script = ResubmitRemote.candidateProbeScript(destinationPath: destinationPath, request: test)
         let output: String
@@ -202,7 +211,8 @@ public struct TargetPicker: Sendable {
                     destinationPath: destinationPath,
                     mapping: mapping,
                     estimatedWait: wait,
-                    freeBytes: row.freeBytes
+                    freeBytes: row.freeBytes,
+                    account: test.account
                 )
             )
         }
diff --git a/Sources/SlurmMonitorCore/Slurm/SlurmModels.swift b/Sources/SlurmMonitorCore/Slurm/SlurmModels.swift
index 4dd25d1..60bf5d3 100644
--- a/Sources/SlurmMonitorCore/Slurm/SlurmModels.swift
+++ b/Sources/SlurmMonitorCore/Slurm/SlurmModels.swift
@@ -70,6 +70,8 @@ public struct ActiveJob: Codable, Identifiable, Hashable, Sendable {
     public var startTime: Date?
     public var workDir: String?
     public var estimatedStart: Date?
+    /// Slurm comment, read only when it carries a cross-cluster resubmission tag (`smon-move:<uuid>`).
+    public var comment: String?
 
     public init(
         id: String,
@@ -87,7 +89,8 @@ public struct ActiveJob: Codable, Identifiable, Hashable, Sendable {
         submitTime: Date? = nil,
         startTime: Date? = nil,
         workDir: String? = nil,
-        estimatedStart: Date? = nil
+        estimatedStart: Date? = nil,
+        comment: String? = nil
     ) {
         self.id = id
         self.name = name
@@ -105,6 +108,7 @@ public struct ActiveJob: Codable, Identifiable, Hashable, Sendable {
         self.startTime = startTime
         self.workDir = workDir
         self.estimatedStart = estimatedStart
+        self.comment = comment
     }
 }
 
diff --git a/Sources/SlurmMonitorCore/Slurm/SlurmQuery.swift b/Sources/SlurmMonitorCore/Slurm/SlurmQuery.swift
index 5b43b9a..63f6d7d 100644
--- a/Sources/SlurmMonitorCore/Slurm/SlurmQuery.swift
+++ b/Sources/SlurmMonitorCore/Slurm/SlurmQuery.swift
@@ -12,6 +12,7 @@ public enum SlurmQuery {
         case preamble
         case active
         case start
+        case comment
         case ended
         case done
     }
@@ -26,6 +27,8 @@ public enum SlurmQuery {
     squeue -u "$USER" -h -o '%i|%j|%T|%P|%a|%M|%l|%D|%C|%m|%b|%R|%V|%S|%Z' || echo "@@ERR squeue $?"
     echo '@@START'
     squeue -u "$USER" -h -t PD --start -o '%i|%S' 2>/dev/null || true
+    echo '@@COMMENT'
+    squeue -u "$USER" -h -t PD -o '%i|%k' 2>/dev/null | grep -F 'smon-move:' || true
     echo '@@ENDED'
     sacct -u "$USER" -X -n -P -S now-7days -o JobID,JobName,State,ExitCode,End,Elapsed 2>/dev/null || true
     echo '@@DONE'
@@ -37,6 +40,7 @@ public enum SlurmQuery {
         var sawDone = false
         var activeJobs: [ActiveJob] = []
         var estimatedStarts: [String: Date] = [:]
+        var comments: [String: String] = [:]
         var endedJobs: [EndedJob] = []
 
         for rawLine in output.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
@@ -55,6 +59,9 @@ public enum SlurmQuery {
             case "@@START":
                 section = .start
                 continue
+            case "@@COMMENT":
+                section = .comment
+                continue
             case "@@ENDED":
                 section = .ended
                 continue
@@ -77,6 +84,11 @@ public enum SlurmQuery {
                 if let (jobID, startDate) = parseStartRow(line), estimatedStarts[jobID] == nil {
                     estimatedStarts[jobID] = startDate
                 }
+            case .comment:
+                // Only comments carrying a resubmission tag are listed; the comment may itself contain `|`.
+                if let bar = line.firstIndex(of: "|") {
+                    comments[String(line[..<bar])] = String(line[line.index(after: bar)...])
+                }
             case .ended:
                 if let job = parseEndedRow(line), job.state.isTerminal {
                     endedJobs.append(job)
@@ -92,6 +104,7 @@ public enum SlurmQuery {
             if let estimatedStart = estimatedStarts[activeJobs[index].id] {
                 activeJobs[index].estimatedStart = estimatedStart
             }
+            activeJobs[index].comment = comments[activeJobs[index].id]
         }
 
         return ClusterSnapshot(
```

Run `swt --filter 'ResubmitSettingsTests|ResubmitRemoteTests|TargetPickerTests|ResubmitEligibilityTests|SlurmQueryTests'`; expected after the source half: all pass (13, 52, 18, 13 and 10 tests).

- [ ] **Step 1: Write the failing tests.** Create the shared test support `Tests/SlurmMonitorCoreTests/ResubmitRig.swift`:


```swift
import Foundation
@testable import SlurmMonitorCore

final class ResubmitClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(_ start: Date) {
        current = start
    }

    var now: Date {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    func advance(by seconds: TimeInterval) {
        lock.lock()
        current = current.addingTimeInterval(seconds)
        lock.unlock()
    }
}

final class ResubmitNotes: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [AutoDebugNotification] = []

    var items: [AutoDebugNotification] {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }

    func record(_ item: AutoDebugNotification) {
        lock.lock()
        stored.append(item)
        lock.unlock()
    }
}

final class ResubmitMailer: SummaryMailer, @unchecked Sendable {
    struct Sent: Equatable, Sendable {
        let recipient: String
        let subject: String
        let body: String
    }

    private let lock = NSLock()
    private var stored: [Sent] = []

    var sent: [Sent] {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }

    func remoteDeliveryConfig(for settings: AppSettings) -> RemoteSMTPDeliveryConfig? { nil }

    func send(to recipient: String, settings: AppSettings, subject: String, body: String) async -> Result<Void, MailerError> {
        lock.lock()
        stored.append(Sent(recipient: recipient, subject: subject, body: body))
        lock.unlock()
        return .success(())
    }
}

final class ResubmitGlobus: GlobusTransferring, @unchecked Sendable {
    struct Start: Equatable, Sendable {
        let source: GlobusEndpointPath
        let destination: GlobusEndpointPath
        let label: String
    }

    private let lock = NSLock()
    private var _session: GlobusSessionStatus = .signedIn
    private var _startResult: Result<String, GlobusError> = .success("task-1")
    private var _taskResult: Result<GlobusTaskStatus, GlobusError> = .success(.active(progress: 0))
    private var _cancelResult: Result<Void, GlobusError> = .success(())
    private var _loginResult: Result<Void, GlobusError> = .success(())
    private var _starts: [Start] = []
    private var _cancelled: [String] = []
    private var _sessionChecks = 0

    var session: GlobusSessionStatus {
        get { locked { _session } }
        set { locked { _session = newValue } }
    }

    var startResult: Result<String, GlobusError> {
        get { locked { _startResult } }
        set { locked { _startResult = newValue } }
    }

    var taskResult: Result<GlobusTaskStatus, GlobusError> {
        get { locked { _taskResult } }
        set { locked { _taskResult = newValue } }
    }

    var cancelResult: Result<Void, GlobusError> {
        get { locked { _cancelResult } }
        set { locked { _cancelResult = newValue } }
    }

    var loginResult: Result<Void, GlobusError> {
        get { locked { _loginResult } }
        set { locked { _loginResult = newValue } }
    }

    var starts: [Start] { locked { _starts } }
    var cancelled: [String] { locked { _cancelled } }
    var sessionChecks: Int { locked { _sessionChecks } }

    func sessionStatus() async -> GlobusSessionStatus {
        locked {
            _sessionChecks += 1
            return _session
        }
    }

    func login() async -> Result<Void, GlobusError> {
        locked {
            if case .success = _loginResult { _session = .signedIn }
            return _loginResult
        }
    }

    func startTransfer(source: GlobusEndpointPath, destination: GlobusEndpointPath, label: String) async -> Result<String, GlobusError> {
        locked {
            _starts.append(Start(source: source, destination: destination, label: label))
            return _startResult
        }
    }

    func taskStatus(_ taskID: String) async -> Result<GlobusTaskStatus, GlobusError> {
        locked { _taskResult }
    }

    func cancel(_ taskID: String) async -> Result<Void, GlobusError> {
        locked {
            _cancelled.append(taskID)
            return _cancelResult
        }
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }
}

/// Scripted remote world behind the source and destination `FakeTransport`s.
final class ResubmitWorld: @unchecked Sendable {
    private let lock = NSLock()
    private var values = Values()

    struct Values {
        var sourceSide = "100_[0-99%10]|PENDING|N/A"
        var destinationSide = "555_[0-99%10]|PENDING|N/A"
        var scancelOutput = "@@OK"
        var submitOutput = "@@JOB 555"
        var testOnly = "sbatch: Job 1 to start at 2026-12-05T12:00:00 using 1 processors on nodes n1 in partition p"
        var scriptText = "#!/bin/bash\npython /project/def-pi/repo/train.py\n"
        var sourceRoots = "home|/home/tester|/home/tester\nproject/def-pi|/project/def-pi|/lustre/project/123"
        var destinationRoots = "home|/home/t/tester|/home/t/tester\nproject/def-pi|/project/def-pi|/lustre/project/456"
        var destinationDisk = "/project (group def-pi)   100GB/1TB   10/1000k"
        var scancels: [String] = []
        var submitScripts: [String] = []
    }

    func read<T>(_ keyPath: KeyPath<Values, T>) -> T {
        lock.lock()
        defer { lock.unlock() }
        return values[keyPath: keyPath]
    }

    func set<T>(_ keyPath: WritableKeyPath<Values, T>, _ value: T) {
        lock.lock()
        values[keyPath: keyPath] = value
        lock.unlock()
    }

    func recordScancel(_ entry: String) {
        lock.lock()
        values.scancels.append(entry)
        lock.unlock()
    }

    func recordSubmit(_ script: String) {
        lock.lock()
        values.submitScripts.append(script)
        lock.unlock()
    }
}

private let submitLine = "sbatch -J train --array=0-99%10 /lustre/project/123/repo/train.slurm --lr 1e-4"

private func inspectorMetadata() -> String {
    """
    @@SCONTROL
    JobId=100 JobName=train WorkDir=/project/def-pi/repo/run Command=/lustre/project/123/repo/train.slurm SubmitTime=Unknown StartTime=Unknown SubmitLine=\(submitLine)
    @@SACCT_META
    100|Unknown|Unknown|/project/def-pi/repo/run
    @@SUBMITLINE
    100|\(submitLine)
    @@END
    """
}

private func inspectorContext() -> String {
    """
    @@CTX_START 100
    SCRIPT=/lustre/project/123/repo/train.slurm
    EXISTS=1
    EDIT_ROOT=/lustre/project/123/repo
    LOG_PATH=/project/def-pi/repo/run/slurm-100.out
    TAIL_B64=
    @@CTX_END
    @@END
    """
}

private func repoProbe(_ scriptText: String) -> String {
    """
    @@REPO
    BYTES=1000000
    FILES=100
    LOGICAL_ROOT=/project/def-pi/repo
    @@SCRIPT_B64
    \(Data(scriptText.utf8).base64EncodedString())
    @@END
    """
}

@MainActor
final class ResubmitRig {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let clock = ResubmitClock(Date(timeIntervalSince1970: 1_800_000_000))
    let globus = ResubmitGlobus()
    let mailer = ResubmitMailer()
    let notes = ResubmitNotes()
    let world = ResubmitWorld()
    let source = ClusterConfig(name: "rorqual", host: "rorqual.example.org", username: "tester")
    let destination = ClusterConfig(name: "nibi", host: "nibi.example.org", username: "tester")
    let sourceTransport: FakeTransport
    let destinationTransport: FakeTransport
    var stallWindow: TimeInterval = 1_800

    init() {
        let world = self.world
        let sourceName = source.name
        let destinationName = destination.name
        sourceTransport = FakeTransport(runHandler: { script, _ in
            if script.contains("@@ROOTS") { return "@@ROOTS\n\(world.read(\.sourceRoots))\n@@END\n" }
            if script.contains("@@SCONTROL") { return inspectorMetadata() }
            if script.contains("_slurm_inspect_target") { return inspectorContext() }
            if script.contains("@@REPO") { return repoProbe(world.read(\.scriptText)) }
            if script.contains("@@SQUEUE") { return "@@SQUEUE\n\(world.read(\.sourceSide))\n@@SACCT\n@@END\n" }
            if script.contains("scancel") {
                world.recordScancel("\(sourceName):\(script)")
                return world.read(\.scancelOutput) + "\n@@END\n"
            }
            return ""
        })
        destinationTransport = FakeTransport(runHandler: { script, _ in
            if script.contains("@@ROOTS") { return "@@ROOTS\n\(world.read(\.destinationRoots))\n@@END\n" }
            if script.contains("@@TESTONLY") {
                return "@@NOW\n2026-12-05T10:00:00\n@@PATH\nCREATABLE\n@@DISK\n\(world.read(\.destinationDisk))\n@@TESTONLY\n\(world.read(\.testOnly))\n@@END\n"
            }
            if script.contains("mkdir -p") { return "@@OK\n@@END\n" }
            if script.contains("smon-move:") {
                world.recordSubmit(script)
                return world.read(\.submitOutput) + "\n@@END\n"
            }
            if script.contains("@@SQUEUE") { return "@@SQUEUE\n\(world.read(\.destinationSide))\n@@SACCT\n@@END\n" }
            if script.contains("scancel") {
                world.recordScancel("\(destinationName):\(script)")
                return world.read(\.scancelOutput) + "\n@@END\n"
            }
            return ""
        })
    }

    var store: ResubmitStore {
        ResubmitStore(fileURL: directory.appendingPathComponent("resubmit-moves.json"))
    }

    /// A fresh coordinator over the same on-disk store (also used to simulate an app restart).
    func makeCoordinator() -> ResubmitCoordinator {
        let clock = self.clock
        let notes = self.notes
        let source = self.source
        let destination = self.destination
        let sourceTransport = self.sourceTransport
        let destinationTransport = self.destinationTransport
        return ResubmitCoordinator(
            store: store,
            globus: globus,
            collections: { GlobusCollections(["rorqual": "col-rorqual", "nibi": "col-nibi"]) },
            mailer: mailer,
            transports: { config in
                if config.id == source.id { return [sourceTransport] }
                if config.id == destination.id { return [destinationTransport] }
                return []
            },
            notifier: { notes.record($0) },
            now: { clock.now },
            stallWindow: stallWindow
        )
    }

    /// Cluster views with `jobs` visible on the source; the destination is live with an empty queue.
    func views(jobs: [ActiveJob]? = nil, destinationStatus: ClusterStatus = .live) -> [ClusterView] {
        let pending = jobs ?? [pendingArray()]
        return [
            ClusterView(
                config: source,
                status: .live,
                snapshot: ClusterSnapshot(clusterID: source.id, fetchedAt: clock.now, active: pending)
            ),
            ClusterView(
                config: destination,
                status: destinationStatus,
                snapshot: ClusterSnapshot(clusterID: destination.id, fetchedAt: clock.now, active: [])
            )
        ]
    }

    func pendingArray(submittedHoursAgo: Double = 30) -> ActiveJob {
        ActiveJob(
            id: "100_[0-99%10]",
            name: "train",
            state: .pending,
            partition: "p",
            account: "def-pi",
            timeLimit: 3_600,
            nodes: 1,
            cpus: 4,
            memory: "4000M",
            reasonOrNodes: "Priority",
            submitTime: clock.now.addingTimeInterval(-submittedHoursAgo * 3_600)
        )
    }

    func cleanUp() {
        try? FileManager.default.removeItem(at: directory)
    }
}

let resubmitOn = AppSettings(autoResubmitEnabled: true)
```

Create `Tests/SlurmMonitorCoreTests/ResubmitCoordinatorTests.swift`:


```swift
import Foundation
import Testing
@testable import SlurmMonitorCore

@MainActor
@Test func coordinatorDoesNothingWhileTheSettingIsOff() async {
    let rig = ResubmitRig()
    defer { rig.cleanUp() }
    let coordinator = rig.makeCoordinator()

    await coordinator.reconcile(clusters: rig.views(), settings: AppSettings())

    #expect(coordinator.moves.isEmpty)
    #expect(rig.globus.sessionChecks == 0)
    #expect(rig.globus.starts.isEmpty)
}

@MainActor
@Test func coordinatorPausesAndNotifiesOnceWhenGlobusIsSignedOut() async {
    let rig = ResubmitRig()
    defer { rig.cleanUp() }
    rig.globus.session = .signedOut
    let coordinator = rig.makeCoordinator()

    await coordinator.reconcile(clusters: rig.views(), settings: resubmitOn)
    await coordinator.reconcile(clusters: rig.views(), settings: resubmitOn)

    #expect(coordinator.moves.isEmpty)
    #expect(coordinator.globusStatus == .signedOut)
    #expect(rig.notes.items.map(\.title) == ["Automatic resubmission is paused"])
}

@MainActor
@Test func coordinatorLeavesJobsUnderTheWaitIntervalAlone() async {
    let rig = ResubmitRig()
    defer { rig.cleanUp() }
    let coordinator = rig.makeCoordinator()

    await coordinator.reconcile(
        clusters: rig.views(jobs: [rig.pendingArray(submittedHoursAgo: 23)]),
        settings: resubmitOn
    )

    #expect(coordinator.moves.isEmpty)
}

@MainActor
@Test func coordinatorStartsOneTransferOfTheRepository() async throws {
    let rig = ResubmitRig()
    defer { rig.cleanUp() }
    let coordinator = rig.makeCoordinator()

    await coordinator.reconcile(clusters: rig.views(), settings: resubmitOn)
    await coordinator.reconcile(clusters: rig.views(), settings: resubmitOn)

    let move = try #require(coordinator.moves.first)
    #expect(coordinator.moves.count == 1)
    #expect(move.step == .transferring)
    #expect(move.originalJobID == "100")
    #expect(move.isArray)
    #expect(move.arrayRange == "0-99%10")
    #expect(move.destinationClusterName == "nibi")
    #expect(move.editRoot == "/project/def-pi/repo")
    #expect(move.scriptPath == "/project/def-pi/repo/train.slurm")
    #expect(move.globusTaskID == "task-1")
    #expect(
        rig.globus.starts == [
            ResubmitGlobus.Start(
                source: GlobusEndpointPath(collectionID: "col-rorqual", path: "/project/def-pi/repo"),
                destination: GlobusEndpointPath(collectionID: "col-nibi", path: "/project/def-pi/repo"),
                label: "smon-\(move.id.uuidString.lowercased())"
            )
        ]
    )
    #expect(rig.sourceTransport.scripts.allSatisfy { !$0.contains("scancel") })
}

@MainActor
@Test func coordinatorTransfersToTheDestinationsMatchingStorageRootAndSubmitsThere() async throws {
    let rig = ResubmitRig()
    defer { rig.cleanUp() }
    rig.world.set(\.destinationRoots, "home|/home/t/tester|\nproject/def-pi|/project/6099999/def-pi|")
    let coordinator = rig.makeCoordinator()

    await coordinator.reconcile(clusters: rig.views(), settings: resubmitOn)
    rig.globus.taskResult = .success(.succeeded)
    await coordinator.reconcile(clusters: rig.views(), settings: resubmitOn)

    let move = try #require(coordinator.moves.first)
    #expect(move.step == .racing)
    #expect(move.editRoot == "/project/def-pi/repo")
    #expect(rig.globus.starts.first?.source.path == "/project/def-pi/repo")
    #expect(rig.globus.starts.first?.destination.path == "/project/6099999/def-pi/repo")
    #expect(rig.destinationTransport.scripts.contains { $0.contains("mkdir -p '/project/6099999/def-pi/repo'") })
    let script = try #require(rig.world.read(\.submitScripts).first)
    #expect(script.contains("cd '/project/6099999/def-pi/repo/run'"))
    #expect(script.contains("'/project/6099999/def-pi/repo/train.slurm' '--lr' '1e-4'"))
    #expect(move.warning?.contains("/project/def-pi/repo/train.py") == true)
}

@MainActor
@Test func coordinatorRefusesARepositoryOutsideEveryStorageRoot() async throws {
    let rig = ResubmitRig()
    defer { rig.cleanUp() }
    rig.world.set(\.sourceRoots, "home|/home/tester|/home/tester")
    let coordinator = rig.makeCoordinator()

    await coordinator.reconcile(clusters: rig.views(), settings: resubmitOn)

    let move = try #require(coordinator.moves.first)
    #expect(move.step == .failed)
    #expect(move.lastError == "/project/def-pi/repo is outside the home, project and scratch storage of rorqual, so the job is not resubmitted")
    #expect(rig.globus.starts.isEmpty)
    #expect(rig.notes.items.map(\.title) == ["Resubmission failed"])
}

@MainActor
@Test func coordinatorSkipsAClusterWithoutTheGroupAllocation() async throws {
    let rig = ResubmitRig()
    defer { rig.cleanUp() }
    rig.world.set(\.destinationRoots, "home|/home/t/tester|")
    let coordinator = rig.makeCoordinator()

    await coordinator.reconcile(clusters: rig.views(), settings: resubmitOn)

    let move = try #require(coordinator.moves.first)
    #expect(move.step == .failed)
    #expect(move.lastError == "project group def-pi not found on nibi (add a pairing in Settings)")
    #expect(rig.globus.starts.isEmpty)
}

@MainActor
@Test func coordinatorWarnsAboutScriptPathsOutsideTheRepositoryButStillMoves() async throws {
    let rig = ResubmitRig()
    defer { rig.cleanUp() }
    rig.world.set(\.scriptText, "#!/bin/bash\npython /project/def-pi/repo/train.py --data /project/def-pi/shared/data.csv\n")
    let coordinator = rig.makeCoordinator()

    await coordinator.reconcile(clusters: rig.views(), settings: resubmitOn)

    let move = try #require(coordinator.moves.first)
    #expect(move.step == .transferring)
    #expect(move.warning?.contains("/project/def-pi/shared/data.csv") == true)
    #expect(rig.notes.items.map(\.title) == ["Resubmission: script paths may not exist on the destination"])
}

@MainActor
@Test func coordinatorFailsAndNotifiesWhenNoClusterQualifies() async throws {
    let rig = ResubmitRig()
    defer { rig.cleanUp() }
    rig.world.set(\.testOnly, "sbatch: error: Invalid account")
    let coordinator = rig.makeCoordinator()

    await coordinator.reconcile(clusters: rig.views(), settings: resubmitOn)

    let move = try #require(coordinator.moves.first)
    #expect(move.step == .failed)
    #expect(move.lastError == "nibi: sbatch --test-only rejected: sbatch: error: Invalid account")
    #expect(rig.globus.starts.isEmpty)
    #expect(rig.notes.items.map(\.title) == ["Resubmission failed"])
    #expect(rig.mailer.sent.isEmpty)
}

@MainActor
@Test func coordinatorEmailsFailuresOnlyWhenTheCheckboxAndAddressAreSet() async throws {
    let rig = ResubmitRig()
    defer { rig.cleanUp() }
    rig.world.set(\.testOnly, "sbatch: error: Invalid account")
    let coordinator = rig.makeCoordinator()
    let settings = AppSettings(
        notificationEmail: " me@example.com ",
        autoResubmitEnabled: true,
        emailResubmitFailuresEnabled: true
    )

    await coordinator.reconcile(clusters: rig.views(), settings: settings)

    let sent = try #require(rig.mailer.sent.first)
    #expect(sent.recipient == "me@example.com")
    #expect(sent.subject == "Slurm Monitor: resubmission failed for train")
    #expect(sent.body.contains("rorqual → no cluster chosen: choose cluster failed"))
    #expect(coordinator.moves.first?.emailStatus == "sent")
}

@MainActor
@Test func coordinatorFailsTheMoveWhenSourceInspectionIsIneligible() async throws {
    let rig = ResubmitRig()
    defer { rig.cleanUp() }
    rig.sourceTransport.runHandler = { script, _ in
        if script.contains("@@SCONTROL") {
            return "@@SCONTROL\nJobId=100 JobName=train WorkDir=/w Command=(null) SubmitTime=Unknown StartTime=Unknown SubmitLine=sbatch --wrap=\"sleep 1\"\n@@SACCT_META\n@@SUBMITLINE\n@@END\n"
        }
        return ""
    }
    let coordinator = rig.makeCoordinator()

    await coordinator.reconcile(clusters: rig.views(), settings: resubmitOn)

    #expect(coordinator.moves.first?.step == .failed)
    #expect(rig.globus.starts.isEmpty)
}

@MainActor
@Test func finishedTransferSubmitsTheTaggedCopyAndStartsTheRace() async throws {
    let rig = ResubmitRig()
    defer { rig.cleanUp() }
    let coordinator = rig.makeCoordinator()
    await coordinator.reconcile(clusters: rig.views(), settings: resubmitOn)
    rig.globus.taskResult = .success(.succeeded)

    await coordinator.reconcile(clusters: rig.views(), settings: resubmitOn)

    let move = try #require(coordinator.moves.first)
    #expect(move.step == .racing)
    #expect(move.copyJobID == "555")
    let script = try #require(rig.world.read(\.submitScripts).first)
    #expect(script.contains("'--array=0-99%10'"))
    #expect(script.contains("--comment=smon-move:\(move.id.uuidString.lowercased())"))
    #expect(script.contains("cd '/project/def-pi/repo/run'"))
    #expect(script.contains("'/project/def-pi/repo/train.slurm' '--lr' '1e-4'"))
    #expect(rig.world.read(\.scancels).isEmpty)
}

@MainActor
@Test func aRejectedCopySubmissionFailsTheMoveWithoutCancellingTheOriginal() async throws {
    let rig = ResubmitRig()
    defer { rig.cleanUp() }
    rig.world.set(\.submitOutput, "@@ERR sbatch: error: Invalid account")
    let coordinator = rig.makeCoordinator()
    await coordinator.reconcile(clusters: rig.views(), settings: resubmitOn)
    rig.globus.taskResult = .success(.succeeded)

    await coordinator.reconcile(clusters: rig.views(), settings: resubmitOn)

    #expect(coordinator.moves.first?.step == .failed)
    #expect(coordinator.moves.first?.lastError == "sbatch: error: Invalid account")
    #expect(rig.world.read(\.scancels).isEmpty)
}

@MainActor
@Test func aFailedTransferFailsTheMoveAndLeavesTheOriginalQueued() async throws {
    let rig = ResubmitRig()
    defer { rig.cleanUp() }
    let coordinator = rig.makeCoordinator()
    await coordinator.reconcile(clusters: rig.views(), settings: resubmitOn)
    rig.globus.taskResult = .success(.failed("Endpoint not found"))

    await coordinator.reconcile(clusters: rig.views(), settings: resubmitOn)

    #expect(coordinator.moves.first?.step == .failed)
    #expect(coordinator.moves.first?.lastError == "Endpoint not found")
    #expect(rig.world.read(\.scancels).isEmpty)
}

@MainActor
@Test func aTransferWithNoProgressForTheStallWindowIsCancelledAndFailed() async throws {
    let rig = ResubmitRig()
    defer { rig.cleanUp() }
    let coordinator = rig.makeCoordinator()
    await coordinator.reconcile(clusters: rig.views(), settings: resubmitOn)
    rig.globus.taskResult = .success(.active(progress: 10))

    await coordinator.reconcile(clusters: rig.views(), settings: resubmitOn)
    rig.clock.advance(by: 1_799)
    await coordinator.reconcile(clusters: rig.views(), settings: resubmitOn)
    #expect(coordinator.moves.first?.step == .transferring)

    rig.clock.advance(by: 2)
    await coordinator.reconcile(clusters: rig.views(), settings: resubmitOn)

    #expect(coordinator.moves.first?.step == .failed)
    #expect(coordinator.moves.first?.lastError == "Transfer stalled for 30 minutes (no progress)")
    #expect(rig.globus.cancelled == ["task-1"])
}

@MainActor
@Test func aSessionThatExpiresMidTransferFailsTheMove() async throws {
    let rig = ResubmitRig()
    defer { rig.cleanUp() }
    let coordinator = rig.makeCoordinator()
    await coordinator.reconcile(clusters: rig.views(), settings: resubmitOn)
    rig.globus.taskResult = .failure(.commandFailed("Authentication required"))
    rig.globus.session = .signedOut

    await coordinator.reconcile(clusters: rig.views(), settings: resubmitOn)

    #expect(coordinator.moves.first?.step == .failed)
    #expect(coordinator.moves.first?.lastError == GlobusError.notSignedIn.message)
}

@MainActor
@Test func aRestartResumesTheTransferWithoutStartingASecondOne() async throws {
    let rig = ResubmitRig()
    defer { rig.cleanUp() }
    let first = rig.makeCoordinator()
    await first.reconcile(clusters: rig.views(), settings: resubmitOn)
    #expect(first.moves.first?.step == .transferring)

    let restarted = rig.makeCoordinator()
    rig.globus.taskResult = .success(.succeeded)
    await restarted.reconcile(clusters: rig.views(), settings: resubmitOn)

    #expect(rig.globus.starts.count == 1)
    #expect(restarted.moves.count == 1)
    #expect(restarted.moves.first?.step == .racing)
}

@MainActor
@Test func theSameJobIsNeverMovedTwice() async throws {
    let rig = ResubmitRig()
    defer { rig.cleanUp() }
    let coordinator = rig.makeCoordinator()

    for _ in 0..<3 {
        await coordinator.reconcile(clusters: rig.views(), settings: resubmitOn)
    }

    #expect(coordinator.moves.count == 1)
    #expect(rig.globus.starts.count == 1)
}

@MainActor
@Test func unreachableSourceKeepsAMoveWaitingInsteadOfFailingIt() async throws {
    let rig = ResubmitRig()
    defer { rig.cleanUp() }
    rig.sourceTransport.probeResult = .unavailable(.needsLogin)
    let coordinator = rig.makeCoordinator()

    await coordinator.reconcile(clusters: rig.views(), settings: resubmitOn)

    #expect(coordinator.moves.first?.step == .inspecting)
    #expect(rig.notes.items.isEmpty)
}

@MainActor
@Test func coordinatorDoesNotEmailWhenTheCheckboxIsOffOrTheAddressIsEmpty() async throws {
    let rig = ResubmitRig()
    defer { rig.cleanUp() }
    rig.world.set(\.testOnly, "sbatch: error: Invalid account")
    let coordinator = rig.makeCoordinator()

    await coordinator.reconcile(
        clusters: rig.views(),
        settings: AppSettings(notificationEmail: "me@example.com", autoResubmitEnabled: true, emailResubmitFailuresEnabled: false)
    )
    #expect(coordinator.moves.first?.step == .failed)
    #expect(rig.notes.items.map(\.title) == ["Resubmission failed"])
    #expect(rig.mailer.sent.isEmpty)

    let second = ResubmitRig()
    defer { second.cleanUp() }
    second.world.set(\.testOnly, "sbatch: error: Invalid account")
    let other = second.makeCoordinator()

    await other.reconcile(
        clusters: second.views(),
        settings: AppSettings(notificationEmail: "  ", autoResubmitEnabled: true, emailResubmitFailuresEnabled: true)
    )
    #expect(other.moves.first?.step == .failed)
    #expect(second.mailer.sent.isEmpty)
}

@MainActor
@Test func aSecondMoveWaitsWhileAnotherTransfersTheSameDestinationTree() async throws {
    let rig = ResubmitRig()
    defer { rig.cleanUp() }
    var other = ResubmitMove(
        sourceClusterID: rig.source.id,
        sourceClusterName: "rorqual",
        originalJobID: "999",
        jobName: "other",
        isArray: false,
        step: .transferring,
        createdAt: rig.clock.now
    )
    other.destinationClusterID = rig.destination.id
    other.destinationClusterName = "nibi"
    other.editRoot = "/project/def-pi/repo"
    other.pathMapping = PathMapping(sourcePrefixes: ["/project/def-pi"], destinationRoot: "/project/def-pi")
    other.globusTaskID = "other-task"
    try rig.store.save(PersistedResubmitState(moves: [other]), now: rig.clock.now)
    let coordinator = rig.makeCoordinator()

    await coordinator.reconcile(clusters: rig.views(), settings: resubmitOn)

    #expect(rig.globus.starts.isEmpty)
    let waiting = try #require(coordinator.moves.first { $0.originalJobID == "100" })
    #expect(waiting.step == .picking)

    rig.globus.taskResult = .success(.succeeded)
    await coordinator.reconcile(clusters: rig.views(), settings: resubmitOn)

    #expect(rig.globus.starts.count == 1)
    #expect(coordinator.moves.first { $0.originalJobID == "100" }?.step == .transferring)
}

// MARK: Pairings, accounts, copies, persistence

@MainActor
@Test func pairingsFromSettingsReachThePickerAndTheSubmittedAccount() async throws {
    let rig = ResubmitRig()
    defer { rig.cleanUp() }
    rig.world.set(\.destinationRoots, "home|/home/t/tester|\nproject/aip-pi|/project/aip-pi|\n@@ACCOUNTS\naip-pi")
    rig.world.set(\.destinationDisk, "/project (project aip-pi)   100GB/1TB   10/1000k")
    var job = rig.pendingArray()
    job.account = "def-pi_gpu"
    job.gpus = 4
    let settings = AppSettings(
        autoResubmitEnabled: true,
        projectGroupPairings: [ProjectGroupPairing(["rorqual": "def-pi", "nibi": "aip-pi"])]
    )
    let coordinator = rig.makeCoordinator()

    await coordinator.reconcile(clusters: rig.views(jobs: [job]), settings: settings)
    rig.globus.taskResult = .success(.succeeded)
    await coordinator.reconcile(clusters: rig.views(jobs: [job]), settings: settings)

    let move = try #require(coordinator.moves.first)
    #expect(move.step == .racing)
    #expect(move.destinationAccount == "aip-pi")
    #expect(rig.globus.starts.first?.destination.path == "/project/aip-pi/repo")
    let probe = try #require(rig.destinationTransport.scripts.first { $0.contains("@@TESTONLY") })
    #expect(probe.contains("'--account=aip-pi'"))
    let submit = try #require(rig.world.read(\.submitScripts).first)
    #expect(submit.contains("cd '/project/aip-pi/repo/run'"))
    #expect(submit.contains("'--account=aip-pi' '--comment=smon-move:"))
}

@MainActor
@Test func withoutThePairingTheSameJobFailsWithAHintToAddOne() async throws {
    let rig = ResubmitRig()
    defer { rig.cleanUp() }
    rig.world.set(\.destinationRoots, "home|/home/t/tester|\nproject/aip-pi|/project/aip-pi|\n@@ACCOUNTS\naip-pi")
    let coordinator = rig.makeCoordinator()

    await coordinator.reconcile(clusters: rig.views(), settings: resubmitOn)

    #expect(coordinator.moves.first?.lastError == "project group def-pi not found on nibi (add a pairing in Settings)")
    #expect(rig.notes.items.map(\.title) == ["Resubmission failed"])
}

@MainActor
@Test func aCopyWhoseMoveRecordWasPrunedIsNotMovedAgain() async {
    let rig = ResubmitRig()
    defer { rig.cleanUp() }
    var copy = rig.pendingArray()
    copy.comment = "smon-move:3f0c2b1e-0000-4000-8000-000000000000"
    let coordinator = rig.makeCoordinator()

    await coordinator.reconcile(clusters: rig.views(jobs: [copy]), settings: resubmitOn)

    #expect(coordinator.moves.isEmpty)
    #expect(rig.sourceTransport.scripts.isEmpty)
}

private final class Seen: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [[ResubmitMove]] = []

    var snapshots: [[ResubmitMove]] {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }

    func record(_ moves: [ResubmitMove]) {
        lock.lock()
        stored.append(moves)
        lock.unlock()
    }
}

@MainActor
@Test func theMoveIsOnDiskBeforeTheSlowPickStarts() async throws {
    let rig = ResubmitRig()
    defer { rig.cleanUp() }
    let store = rig.store
    let seen = Seen()
    let probe = try #require(rig.destinationTransport.runHandler)
    rig.destinationTransport.runHandler = { script, timeout in
        if script.contains("@@TESTONLY") { seen.record((try? store.load().moves) ?? []) }
        return try await probe(script, timeout)
    }
    let views = rig.views()
    let coordinator = rig.makeCoordinator()

    await coordinator.reconcile(clusters: views, settings: resubmitOn)

    let onDisk = try #require(seen.snapshots.first)
    #expect(onDisk.map(\.step) == [.picking])
    // A restarted app (or a second tick) reading that file would not start the same move again.
    #expect(ResubmitEligibility.eligibleJobs(clusters: views, moves: onDisk, waitInterval: 0, now: rig.clock.now).isEmpty)
}
```

- [ ] **Step 2: Run to verify it fails.**


```bash
swt --filter ResubmitCoordinatorTests
```
Expected: FAIL (`ResubmitCoordinator` does not exist).

- [ ] **Step 3: Implement.** Create `Sources/SlurmMonitorCore/Resubmit/ResubmitCoordinator.swift`:


```swift
import Combine
import Foundation

/// `@MainActor` orchestrator that moves long-pending jobs to another cluster: inspect, pick, transfer, submit, race.
@MainActor
public final class ResubmitCoordinator: ObservableObject {
    private static let remoteTimeout: TimeInterval = 30
    private static let probeTimeout: TimeInterval = 120

    @Published public private(set) var moves: [ResubmitMove] = []
    @Published public private(set) var globusStatus: GlobusSessionStatus?

    private let store: ResubmitStore
    private let globus: GlobusTransferring
    private let collections: @Sendable () -> GlobusCollections
    private let mailer: SummaryMailer
    private let transports: @Sendable (ClusterConfig) -> [ClusterTransport]
    private let notifier: @Sendable (AutoDebugNotification) -> Void
    private let now: @Sendable () -> Date
    private let waitOverride: TimeInterval?
    private let stallWindow: TimeInterval
    private let rootsCache = StorageRootsCache()

    private var settings = AppSettings()
    private var isReconciling = false
    private var lastGlobusIssue: GlobusSessionStatus?

    /// `true` while a Globus transfer is polling or a losing-side `scancel` is being retried.
    public var hasActiveWork: Bool {
        moves.contains { $0.step == .transferring || $0.step == .cancellingLoser }
    }

    public init(
        store: ResubmitStore,
        globus: GlobusTransferring,
        collections: @escaping @Sendable () -> GlobusCollections,
        mailer: SummaryMailer,
        transports: @escaping @Sendable (ClusterConfig) -> [ClusterTransport],
        notifier: @escaping @Sendable (AutoDebugNotification) -> Void = { _ in },
        now: @escaping @Sendable () -> Date = { Date() },
        waitOverride: TimeInterval? = nil,
        stallWindow: TimeInterval = 1_800
    ) {
        self.store = store
        self.globus = globus
        self.collections = collections
        self.mailer = mailer
        self.transports = transports
        self.notifier = notifier
        self.now = now
        self.waitOverride = waitOverride
        self.stallWindow = stallWindow
        self.moves = (try? store.load().moves) ?? []
    }

    /// The move (and which side) that `jobID` on `clusterID` belongs to, for the Jobs-tab badge.
    public func move(forClusterID clusterID: UUID, jobID: String) -> (move: ResubmitMove, side: ResubmitSide)? {
        guard let master = ResubmitEligibility.masterID(of: jobID) else { return nil }
        guard let move = moves.last(where: { $0.involves(clusterID: clusterID, masterJobID: master) }) else {
            return nil
        }
        return (move, move.sourceClusterID == clusterID && move.originalJobID == master ? .original : .copy)
    }

    // MARK: - Reconcile

    public func reconcile(clusters: [ClusterView], settings: AppSettings) async {
        guard !isReconciling else { return }
        isReconciling = true
        defer { isReconciling = false }
        self.settings = settings

        for id in moves.filter({ !$0.step.isTerminal }).map(\.id) {
            await advance(id, clusters: clusters)
        }

        guard settings.autoResubmitEnabled else {
            lastGlobusIssue = nil
            return
        }

        let status = await globus.sessionStatus()
        globusStatus = status
        guard status == .signedIn else {
            notifyGlobusIssue(status)
            return
        }
        lastGlobusIssue = nil

        let interval = waitOverride ?? settings.autoResubmitWaitInterval.seconds
        let eligible = ResubmitEligibility.eligibleJobs(
            clusters: clusters,
            moves: moves,
            waitInterval: interval,
            now: now()
        )
        for job in eligible {
            let move = ResubmitMove(
                sourceClusterID: job.cluster.id,
                sourceClusterName: job.cluster.name,
                originalJobID: job.masterJobID,
                jobName: job.jobName,
                isArray: job.isArray,
                createdAt: now()
            )
            moves.append(move)
            persist()
            await advance(move.id, clusters: clusters)
        }
    }

    private func advance(_ id: UUID, clusters: [ClusterView]) async {
        guard let move = move(id), !move.step.isTerminal else { return }
        switch move.step {
        case .inspecting, .picking:
            await runStart(id, clusters: clusters)
        case .transferring:
            await runTransfer(id, clusters: clusters)
        case .submitting:
            await runSubmit(id, clusters: clusters)
        case .racing, .cancellingLoser:
            break
        case .succeeded, .failed, .cancelled:
            break
        }
    }

    // MARK: - Inspect, pick, start transfer

    private func runStart(_ id: UUID, clusters: [ClusterView]) async {
        guard let move = move(id) else { return }
        guard let source = clusters.first(where: { $0.config.id == move.sourceClusterID }) else {
            await fail(id, step: "inspect", error: "Source cluster is no longer configured")
            return
        }
        guard source.status == .live else { return }

        let tasks = ResubmitEligibility.tasks(of: move.originalJobID, in: source)
        guard let representative = tasks.first, tasks.allSatisfy({ $0.state == .pending }) else {
            update(id) { $0.step = .cancelled; $0.lastError = "Job started before the move began" }
            return
        }
        guard let sourceTransport = await usableTransport(for: source.config) else { return }
        guard let sourceCollection = collections().collectionID(forCluster: source.config.name) else {
            await fail(id, step: "inspect", error: GlobusError.noCollection(source.config.name).message)
            return
        }

        // 1. Inspect the script, its repository root, and the repository size.
        let wrapped = EndedJob(
            id: move.originalJobID,
            name: move.jobName,
            state: .failed,
            exitCode: "0:0",
            rawState: "PENDING"
        )
        let spec: FailedTaskSpec
        let probe: RepoProbe
        do {
            let inspected = try await SlurmJobInspector.inspect(
                jobs: [wrapped],
                username: source.config.username,
                transport: sourceTransport,
                timeout: Self.remoteTimeout
            )
            switch inspected.first {
            case .eligible(let found):
                spec = found
            case .ineligible(_, let reason):
                await fail(id, step: "inspect", error: reason)
                return
            case nil:
                await fail(id, step: "inspect", error: "Slurm returned no job metadata")
                return
            }
            let output = try await sourceTransport.run(
                ResubmitRemote.repoProbeScript(
                    editRoot: spec.editRoot,
                    workDir: spec.workDir,
                    scriptPath: spec.canonicalScriptPath
                ),
                timeout: Self.probeTimeout
            )
            guard let parsed = ResubmitRemote.parseRepoProbe(output) else {
                await fail(id, step: "inspect", error: "Repository size probe returned incomplete output")
                return
            }
            probe = parsed
        } catch is ClusterError {
            return
        } catch {
            await fail(id, step: "inspect", error: "\(error)")
            return
        }

        let logicalRoot = probe.logicalRoot ?? spec.editRoot

        // Only a repository under the home, project or scratch storage can be mapped onto another cluster.
        let sourceRoots: StorageRoots
        do {
            guard let found = try await rootsCache.roots(for: source.config, transport: sourceTransport, timeout: Self.remoteTimeout) else {
                await fail(id, step: "inspect", error: "Storage locations on \(source.config.name) could not be read")
                return
            }
            sourceRoots = found
        } catch is ClusterError {
            return
        } catch {
            await fail(id, step: "inspect", error: "\(error)")
            return
        }
        guard sourceRoots.root(containing: logicalRoot) != nil else {
            let outside = PathMappingError.outsideKnownRoots(logicalRoot).message
            await fail(id, step: "inspect", error: "\(outside) of \(source.config.name), so the job is not resubmitted")
            return
        }

        update(id) {
            $0.editRoot = logicalRoot
            $0.workDir = spec.workDir
            $0.scriptPath = ResubmitPaths.logicalScriptPath(
                canonicalScript: spec.canonicalScriptPath,
                physicalRoot: spec.editRoot,
                logicalRoot: logicalRoot
            )
            $0.submitLine = spec.submitLine
            $0.scriptArgs = spec.scriptArgs
            $0.arrayRange = ResubmitPaths.arrayRange(fromSubmitLine: spec.submitLine)
            $0.step = .picking
        }

        // 2. Pick the destination cluster.
        let picker = TargetPicker(transports: transports, collections: collections(), rootsCache: rootsCache, now: now)
        let selection: TargetSelection
        switch await picker.pick(
            request: PickRequest(
                sourcePath: logicalRoot,
                sourceRoots: sourceRoots,
                repoBytes: probe.bytes,
                repoFiles: probe.fileCount,
                test: TestOnlyRequest(job: representative),
                pairings: settings.projectGroupPairings
            ),
            source: source.config,
            clusters: clusters
        ) {
        case .success(let chosen):
            selection = chosen
        case .failure(let error):
            await fail(id, step: "choose cluster", error: error.summary)
            return
        }

        // Script bodies are not rewritten: absolute paths the mapping would change, or outside the repository, may not exist there.
        let unchanged = selection.mapping.apply(logicalRoot) == logicalRoot
        var warnings = ResubmitPaths.outsidePaths(inScript: probe.scriptText, roots: unchanged ? [spec.editRoot, logicalRoot] : [])
        let workDirOutside = !(spec.workDir == logicalRoot || spec.workDir.hasPrefix(logicalRoot + "/")
            || spec.workDir == spec.editRoot || spec.workDir.hasPrefix(spec.editRoot + "/"))
        if workDirOutside { warnings.append(spec.workDir) }

        update(id) {
            $0.destinationClusterID = selection.cluster.id
            $0.destinationClusterName = selection.cluster.name
            $0.pathMapping = selection.mapping
            $0.destinationAccount = selection.account
            if !warnings.isEmpty {
                $0.warning = "Script paths are not rewritten; these may not exist on \(selection.cluster.name): " + warnings.joined(separator: ", ")
            }
        }
        if let warning = self.move(id)?.warning {
            notifier(AutoDebugNotification(title: "Resubmission: script paths may not exist on the destination", body: "\(move.jobName): \(warning)"))
        }

        // Two moves for the same destination tree must not run Globus tasks at the same time; wait for the other one.
        let destinationBusy = moves.contains {
            $0.id != id && $0.step == .transferring
                && $0.destinationClusterID == selection.cluster.id
                && $0.pathMapping?.apply($0.editRoot ?? "") == selection.destinationPath
        }
        if destinationBusy { return }

        // 3. Create the mapped directory, then start exactly one Globus transfer.
        guard let destTransport = await usableTransport(for: selection.cluster) else {
            await fail(id, step: "prepare destination", error: "\(selection.cluster.name) became unreachable")
            return
        }
        do {
            let output = try await destTransport.run(ResubmitRemote.mkdirScript(path: selection.destinationPath), timeout: Self.remoteTimeout)
            if case .failure(let error) = ResubmitRemote.parseOK(output) {
                await fail(id, step: "prepare destination", error: error.message)
                return
            }
        } catch {
            await fail(id, step: "prepare destination", error: "\(error)")
            return
        }

        let label = "smon-\(move.id.uuidString.lowercased())"
        switch await globus.startTransfer(
            source: GlobusEndpointPath(collectionID: sourceCollection, path: logicalRoot),
            destination: GlobusEndpointPath(collectionID: selection.collectionID, path: selection.destinationPath),
            label: label
        ) {
        case .success(let taskID):
            update(id) {
                $0.globusTaskID = taskID
                $0.step = .transferring
                $0.progressMarker = nil
                $0.progressAt = now()
            }
        case .failure(let error):
            await fail(id, step: "start transfer", error: error.message)
        }
    }

    // MARK: - Poll transfer

    private func runTransfer(_ id: UUID, clusters: [ClusterView]) async {
        guard let move = move(id) else { return }
        guard let taskID = move.globusTaskID else {
            update(id) { $0.step = .picking }
            await runStart(id, clusters: clusters)
            return
        }

        switch await globus.taskStatus(taskID) {
        case .success(.succeeded):
            update(id) { $0.step = .submitting }
            await runSubmit(id, clusters: clusters)
        case .success(.failed(let message)):
            await fail(id, step: "transfer", error: message)
        case .success(.active(let progress)):
            await recordProgress(id, taskID: taskID, progress: progress, note: "no progress")
        case .success(.inactive(let reason, let progress)):
            await recordProgress(id, taskID: taskID, progress: progress, note: reason)
        case .failure(let error):
            let session = await globus.sessionStatus()
            if session != .signedIn {
                let cause: GlobusError = session == .cliMissing ? .cliMissing : .notSignedIn
                await fail(id, step: "transfer", error: cause.message)
            } else {
                await recordProgress(id, taskID: taskID, progress: move.progressMarker ?? 0, note: error.message)
            }
        }
    }

    private func recordProgress(_ id: UUID, taskID: String, progress: Int64, note: String) async {
        guard let move = move(id) else { return }
        if move.progressMarker != progress {
            update(id) { $0.progressMarker = progress; $0.progressAt = now() }
            return
        }
        let since = move.progressAt ?? now()
        if now().timeIntervalSince(since) >= stallWindow {
            _ = await globus.cancel(taskID)
            await fail(id, step: "transfer", error: "Transfer stalled for \(Int(stallWindow / 60)) minutes (\(note))")
        }
    }

    // MARK: - Submit on destination

    private func runSubmit(_ id: UUID, clusters: [ClusterView]) async {
        guard let move = move(id) else { return }
        guard let destination = clusters.first(where: { $0.config.id == move.destinationClusterID }) else {
            await fail(id, step: "submit", error: "Destination cluster is no longer configured")
            return
        }
        guard let transport = await usableTransport(for: destination.config) else { return }
        guard let command = ResubmitPaths.submitCommand(for: move), let workDir = move.workDir,
              let mapping = move.pathMapping
        else {
            await fail(id, step: "submit", error: "Could not rebuild the sbatch command")
            return
        }

        let script = ResubmitRemote.submitScript(workDir: mapping.rewrite(workDir), command: command, commentTag: move.commentTag)
        let output: String
        do {
            output = try await transport.run(script, timeout: Self.remoteTimeout)
        } catch {
            update(id) { $0.lastError = "\(error)" }
            return
        }
        switch ResubmitRemote.parseSubmit(output) {
        case .job(let jobID):
            update(id) { $0.copyJobID = jobID; $0.step = .racing; $0.lastError = nil }
        case .error(let message):
            await fail(id, step: "submit", error: message)
        case nil:
            update(id) { $0.lastError = "Incomplete sbatch output" }
        }
    }

    // MARK: - Remote helpers

    private func usableTransport(for config: ClusterConfig) async -> ClusterTransport? {
        if case .success(let transport) = await ConnectionChain(transports(config)).firstUsable() {
            return transport
        }
        return nil
    }

    // MARK: - Failure reporting

    private func fail(_ id: UUID, step: String, error: String) async {
        update(id) { $0.step = .failed; $0.lastError = error }
        await report(id, step: step, error: error)
    }

    /// Always posts a macOS notification; also emails when the Settings checkbox is on and an address is saved.
    private func report(_ id: UUID, step: String, error: String) async {
        guard let move = move(id) else { return }
        let destination = move.destinationClusterName ?? "no cluster chosen"
        let body = "\(move.jobName) (\(move.originalJobID)) on \(move.sourceClusterName) → \(destination): \(step) failed: \(error)"
        notifier(AutoDebugNotification(title: "Resubmission failed", body: body))

        guard settings.shouldEmailResubmitFailures else { return }
        let result = await mailer.send(
            to: settings.notificationEmail.trimmingCharacters(in: .whitespacesAndNewlines),
            settings: settings,
            subject: "Slurm Monitor: resubmission failed for \(move.jobName)",
            body: body
        )
        switch result {
        case .success:
            update(id) { $0.emailStatus = "sent" }
        case .failure(let mailError):
            update(id) { $0.emailStatus = "email failed: \(mailError)" }
        }
    }

    private func notifyGlobusIssue(_ status: GlobusSessionStatus) {
        guard lastGlobusIssue != status else { return }
        lastGlobusIssue = status
        let error: GlobusError = status == .cliMissing ? .cliMissing : .notSignedIn
        notifier(AutoDebugNotification(title: "Automatic resubmission is paused", body: error.message))
    }

    // MARK: - State

    private func move(_ id: UUID) -> ResubmitMove? {
        moves.first { $0.id == id }
    }

    private func update(_ id: UUID, _ change: (inout ResubmitMove) -> Void) {
        guard let index = moves.firstIndex(where: { $0.id == id }) else { return }
        change(&moves[index])
        moves[index].updatedAt = now()
        persist()
    }

    private func persist() {
        try? store.save(PersistedResubmitState(moves: moves), now: now())
    }
}
```

Why this shape: one `update(_:_:)` helper stamps `updatedAt` and persists after every state change, so a crash can only lose the step in flight; every remote call is a single script with an `@@END` marker; and nothing in this file calls `scancel` yet, which is what makes "never cancel the original early" testable in the next task.

- [ ] **Step 4: Run to verify it passes.**


```bash
swt --filter ResubmitCoordinatorTests
```
Expected: `Test run with 25 tests in 0 suites passed` (the plan's 21 plus the pairing, hint, tagged-copy and on-disk-before-pick tests).

- [ ] **Step 5: Commit.**


```bash
cd "$WT" && git add Sources Tests/SlurmMonitorCoreTests docs/superpowers/plans \
  && git commit -m "feat(resubmit): coordinator pipeline from inspection to the submitted copy"
```

---

## Task 10: Race, cancel the loser, and manual cancel

**Files:**
- Modify: `Sources/SlurmMonitorCore/Resubmit/ResubmitCoordinator.swift`
- Create: `Tests/SlurmMonitorCoreTests/ResubmitRaceTests.swift`

**Interfaces:**
- Consumes: Task 9's coordinator (`update`, `usableTransport`, `report`), `RaceDecision` (8), `ResubmitRemote.sideStateScript/parseSideState/scancelScript/parseScancel` (6), `ResubmitStep.cancellingLoser`.
- Produces:
  - `ResubmitCoordinator.cancelMove(_ id: UUID, clusters: [ClusterView]) async -> Bool`
  - race handling inside `reconcile` for `.racing` and `.cancellingLoser`

Behaviour (spec §5.8, §5.9, §5.11):
- Each reconcile looks both sides up remotely (`squeue` + `sacct`); if either lookup is unknown, nothing happens this round. `RaceDecision` picks the loser; the step becomes `.cancellingLoser` (persisted with the loser) *before* `scancel`, so a restart retries the same job.
- A failed `scancel` keeps the move in `.cancellingLoser`, retries every reconcile and on the short timer, and notifies/emails only on the first failure and when the error text changes.
- **A side that disappears without starting is reported (Yu Chu, 2026-12-06).** `RaceDecision` still ends the race with no `scancel`, but when the vanished side never started and the other is still pending (typically the user cancelled the original by hand), the move's `warning` says which job is still queued and a notification "Resubmission: one side disappeared before starting" fires, so the copy is never left behind silently. A side that ends after the other started needs no notice.
- Manual cancel: during inspect/pick it just marks the move cancelled; during transfer it cancels the Globus task first (and stays open if Globus refuses); while racing it cancels **only the copy**, and only if the copy is still pending. No failure notification for a user cancel.

- [ ] **Step 1: Write the failing tests.** Create `Tests/SlurmMonitorCoreTests/ResubmitRaceTests.swift`:


```swift
import Foundation
import Testing
@testable import SlurmMonitorCore

/// A coordinator that has finished the transfer and submitted the copy (step `.racing`).
@MainActor
private func racingRig() async -> (rig: ResubmitRig, coordinator: ResubmitCoordinator) {
    let rig = ResubmitRig()
    let coordinator = rig.makeCoordinator()
    await coordinator.reconcile(clusters: rig.views(), settings: resubmitOn)
    rig.globus.taskResult = .success(.succeeded)
    await coordinator.reconcile(clusters: rig.views(), settings: resubmitOn)
    return (rig, coordinator)
}

@MainActor
@Test func whenTheCopyStartsFirstTheOriginalIsCancelled() async throws {
    let (rig, coordinator) = await racingRig()
    defer { rig.cleanUp() }
    rig.world.set(\.destinationSide, "555_0|RUNNING|2026-12-06T08:00:00")

    await coordinator.reconcile(clusters: rig.views(), settings: resubmitOn)

    let move = try #require(coordinator.moves.first)
    #expect(move.step == .succeeded)
    #expect(move.loser == .original)
    let cancels = rig.world.read(\.scancels)
    #expect(cancels.count == 1)
    #expect(cancels.first?.hasPrefix("rorqual:") == true)
    #expect(cancels.first?.contains("scancel '100'") == true)
}

@MainActor
@Test func whenTheOriginalStartsFirstTheCopyIsCancelled() async throws {
    let (rig, coordinator) = await racingRig()
    defer { rig.cleanUp() }
    rig.world.set(\.sourceSide, "100_0|RUNNING|2026-12-06T08:00:00")

    await coordinator.reconcile(clusters: rig.views(), settings: resubmitOn)

    #expect(coordinator.moves.first?.step == .succeeded)
    #expect(coordinator.moves.first?.loser == .copy)
    let cancels = rig.world.read(\.scancels)
    #expect(cancels.count == 1)
    #expect(cancels.first?.hasPrefix("nibi:") == true)
    #expect(cancels.first?.contains("scancel '555'") == true)
}

@MainActor
@Test func whileBothAreQueuedNothingIsCancelled() async throws {
    let (rig, coordinator) = await racingRig()
    defer { rig.cleanUp() }

    await coordinator.reconcile(clusters: rig.views(), settings: resubmitOn)

    #expect(coordinator.moves.first?.step == .racing)
    #expect(rig.world.read(\.scancels).isEmpty)
}

@MainActor
@Test func anOriginalThatVanishedEndsTheRaceWithoutACancel() async throws {
    let (rig, coordinator) = await racingRig()
    defer { rig.cleanUp() }
    rig.world.set(\.sourceSide, "")

    await coordinator.reconcile(clusters: rig.views(), settings: resubmitOn)

    #expect(coordinator.moves.first?.step == .succeeded)
    #expect(rig.world.read(\.scancels).isEmpty)
    // The copy is still queued on nibi; the user is told instead of it being left there silently.
    #expect(rig.notes.items.map(\.title) == ["Resubmission: one side disappeared before starting"])
    #expect(rig.notes.items.first?.body.contains("copy 555 on nibi is still queued") == true)
    #expect(coordinator.moves.first?.warning?.contains("original 100 on rorqual disappeared") == true)
}

@MainActor
@Test func aCopyThatVanishedWhileTheOriginalWaitsIsReported() async throws {
    let (rig, coordinator) = await racingRig()
    defer { rig.cleanUp() }
    rig.world.set(\.destinationSide, "")

    await coordinator.reconcile(clusters: rig.views(), settings: resubmitOn)

    #expect(coordinator.moves.first?.step == .succeeded)
    #expect(rig.world.read(\.scancels).isEmpty)
    #expect(rig.notes.items.first?.body.contains("original 100 on rorqual is still queued") == true)
}

@MainActor
@Test func aSideThatEndsAfterTheOtherStartedNeedsNoNotice() async throws {
    let (rig, coordinator) = await racingRig()
    defer { rig.cleanUp() }
    rig.world.set(\.sourceSide, "")
    rig.world.set(\.destinationSide, "555_0|RUNNING|2026-12-06T08:00:00")

    await coordinator.reconcile(clusters: rig.views(), settings: resubmitOn)

    #expect(coordinator.moves.first?.step == .succeeded)
    #expect(rig.notes.items.isEmpty)
}

@MainActor
@Test func aFailedCancelIsRetriedAndReportedOnlyOnce() async throws {
    let (rig, coordinator) = await racingRig()
    defer { rig.cleanUp() }
    rig.world.set(\.destinationSide, "555_0|RUNNING|2026-12-06T08:00:00")
    rig.world.set(\.scancelOutput, "@@ERR Permission denied")

    for _ in 0..<3 {
        await coordinator.reconcile(clusters: rig.views(), settings: resubmitOn)
    }

    #expect(coordinator.moves.first?.step == .cancellingLoser)
    #expect(coordinator.hasActiveWork)
    #expect(rig.world.read(\.scancels).count == 3)
    #expect(rig.notes.items.map(\.title) == ["Resubmission failed"])

    rig.world.set(\.scancelOutput, "@@OK")
    await coordinator.reconcile(clusters: rig.views(), settings: resubmitOn)

    #expect(coordinator.moves.first?.step == .succeeded)
    #expect(!coordinator.hasActiveWork)
}

@MainActor
@Test func aRestartDuringTheCancelRetriesTheSameLoser() async throws {
    let (rig, coordinator) = await racingRig()
    defer { rig.cleanUp() }
    rig.world.set(\.destinationSide, "555_0|RUNNING|2026-12-06T08:00:00")
    rig.world.set(\.scancelOutput, "@@ERR Permission denied")
    await coordinator.reconcile(clusters: rig.views(), settings: resubmitOn)

    rig.world.set(\.sourceSide, "100_[0-99%10]|PENDING|N/A")
    rig.world.set(\.destinationSide, "555_[0-99%10]|PENDING|N/A")
    rig.world.set(\.scancelOutput, "@@OK")
    let restarted = rig.makeCoordinator()
    await restarted.reconcile(clusters: rig.views(), settings: resubmitOn)

    #expect(restarted.moves.first?.step == .succeeded)
    #expect(restarted.moves.first?.loser == .original)
    #expect(rig.world.read(\.scancels).last?.hasPrefix("rorqual:") == true)
}

@MainActor
@Test func manualCancelDuringTheTransferCancelsTheGlobusTask() async throws {
    let rig = ResubmitRig()
    defer { rig.cleanUp() }
    let coordinator = rig.makeCoordinator()
    await coordinator.reconcile(clusters: rig.views(), settings: resubmitOn)
    let id = try #require(coordinator.moves.first?.id)

    let cancelled = await coordinator.cancelMove(id, clusters: rig.views())

    #expect(cancelled)
    #expect(coordinator.moves.first?.step == .cancelled)
    #expect(rig.globus.cancelled == ["task-1"])
}

@MainActor
@Test func manualCancelStaysOpenWhenGlobusRefusesToCancel() async throws {
    let rig = ResubmitRig()
    defer { rig.cleanUp() }
    let coordinator = rig.makeCoordinator()
    await coordinator.reconcile(clusters: rig.views(), settings: resubmitOn)
    rig.globus.cancelResult = .failure(.commandFailed("timed out"))
    let id = try #require(coordinator.moves.first?.id)

    let cancelled = await coordinator.cancelMove(id, clusters: rig.views())

    #expect(!cancelled)
    #expect(coordinator.moves.first?.step == .transferring)
}

@MainActor
@Test func manualCancelWhileBothAreQueuedCancelsTheCopyOnly() async throws {
    let (rig, coordinator) = await racingRig()
    defer { rig.cleanUp() }
    let id = try #require(coordinator.moves.first?.id)

    let cancelled = await coordinator.cancelMove(id, clusters: rig.views())

    #expect(cancelled)
    #expect(coordinator.moves.first?.step == .cancelled)
    let cancels = rig.world.read(\.scancels)
    #expect(cancels.count == 1)
    #expect(cancels.first?.hasPrefix("nibi:") == true)
}

@MainActor
@Test func manualCancelIsRefusedOnceTheCopyHasStarted() async throws {
    let (rig, coordinator) = await racingRig()
    defer { rig.cleanUp() }
    rig.world.set(\.destinationSide, "555_0|RUNNING|2026-12-06T08:00:00")
    let id = try #require(coordinator.moves.first?.id)

    let cancelled = await coordinator.cancelMove(id, clusters: rig.views())

    #expect(!cancelled)
    #expect(coordinator.moves.first?.step == .racing)
    #expect(rig.world.read(\.scancels).isEmpty)
}

@MainActor
@Test func hasActiveWorkIsTrueOnlyWhileTransferringOrCancellingTheLoser() async throws {
    let rig = ResubmitRig()
    defer { rig.cleanUp() }
    let coordinator = rig.makeCoordinator()
    #expect(!coordinator.hasActiveWork)

    await coordinator.reconcile(clusters: rig.views(), settings: resubmitOn)
    #expect(coordinator.hasActiveWork)

    rig.globus.taskResult = .success(.succeeded)
    await coordinator.reconcile(clusters: rig.views(), settings: resubmitOn)
    #expect(coordinator.moves.first?.step == .racing)
    #expect(!coordinator.hasActiveWork)
}

@MainActor
@Test func jobsMapBackToTheirMoveAndSide() async throws {
    let (rig, coordinator) = await racingRig()
    defer { rig.cleanUp() }

    let original = coordinator.move(forClusterID: rig.source.id, jobID: "100_[0-99%10]")
    let copy = coordinator.move(forClusterID: rig.destination.id, jobID: "555_3")

    #expect(original?.side == .original)
    #expect(copy?.side == .copy)
    #expect(coordinator.move(forClusterID: rig.source.id, jobID: "999") == nil)
}
```

- [ ] **Step 2: Run to verify it fails.**


```bash
swt --filter ResubmitRaceTests
```
Expected: FAIL to compile (`value of type 'ResubmitCoordinator' has no member 'cancelMove'`).

- [ ] **Step 3: Implement.** Make three edits in `Sources/SlurmMonitorCore/Resubmit/ResubmitCoordinator.swift`.

(a) In `advance`, replace the placeholder case

```swift
        case .racing, .cancellingLoser:
            break
```
with
```swift
        case .racing, .cancellingLoser:
            await runRace(id, clusters: clusters)
```

(b) Insert this block directly above `    // MARK: - Remote helpers`:


```swift
    // MARK: - Race

    private func runRace(_ id: UUID, clusters: [ClusterView]) async {
        guard let move = move(id), let copyJobID = move.copyJobID else { return }
        guard let source = clusters.first(where: { $0.config.id == move.sourceClusterID }),
              let destination = clusters.first(where: { $0.config.id == move.destinationClusterID })
        else {
            return
        }

        let action: RaceAction
        var states: (original: SideState, copy: SideState)?
        if move.step == .cancellingLoser, let loser = move.loser {
            action = .cancel(loser: loser)
        } else {
            guard let originalState = await sideState(of: source.config, jobID: move.originalJobID),
                  let copyState = await sideState(of: destination.config, jobID: copyJobID)
            else {
                return
            }
            states = (originalState, copyState)
            action = RaceDecision.decide(original: originalState, copy: copyState)
        }

        switch action {
        case .wait:
            return
        case .finish:
            update(id) { $0.step = .succeeded; $0.lastError = nil }
            // A side that disappeared without starting (often a manual scancel) leaves the other one queued: say so.
            let original = "original \(move.originalJobID) on \(source.config.name)"
            let copy = "copy \(copyJobID) on \(destination.config.name)"
            switch states {
            case (.gone, .pending)?:
                noteVanished(id, "The \(original) disappeared before it started; the \(copy) is still queued. Cancel it yourself if you no longer want it.")
            case (.pending, .gone)?:
                noteVanished(id, "The \(copy) disappeared before it started; the \(original) is still queued.")
            default:
                break
            }
        case .cancel(let loser):
            update(id) { $0.loser = loser; $0.step = .cancellingLoser }
            let target = loser == .original ? source.config : destination.config
            let jobID = loser == .original ? move.originalJobID : copyJobID
            switch await scancel(jobID, on: target) {
            case .ok:
                update(id) { $0.step = .succeeded; $0.lastError = nil }
            case .error(let message):
                update(id) { $0.lastError = message }
                if self.move(id)?.lastNotifiedError != message {
                    update(id) { $0.lastNotifiedError = message }
                    await report(id, step: "cancel \(loser.rawValue) job", error: message)
                }
            }
        }
    }

    private func noteVanished(_ id: UUID, _ message: String) {
        update(id) { $0.warning = message }
        guard let move = move(id) else { return }
        notifier(AutoDebugNotification(title: "Resubmission: one side disappeared before starting", body: "\(move.jobName): \(message)"))
    }

    // MARK: - Manual cancel

    /// Cancels a move that has not produced a started job. Returns `false` when it is too late or a command failed.
    public func cancelMove(_ id: UUID, clusters: [ClusterView]) async -> Bool {
        guard let move = move(id) else { return false }
        switch move.step {
        case .inspecting, .picking:
            update(id) { $0.step = .cancelled }
            return true
        case .transferring:
            if let taskID = move.globusTaskID, case .failure = await globus.cancel(taskID) {
                return false
            }
            update(id) { $0.step = .cancelled }
            return true
        case .racing:
            guard let destination = clusters.first(where: { $0.config.id == move.destinationClusterID }),
                  let copyJobID = move.copyJobID,
                  await sideState(of: destination.config, jobID: copyJobID) == .pending
            else {
                return false
            }
            guard case .ok = await scancel(copyJobID, on: destination.config) else { return false }
            update(id) { $0.step = .cancelled }
            return true
        case .submitting, .cancellingLoser, .succeeded, .failed, .cancelled:
            return false
        }
    }
```

(c) Insert these two helpers directly above `    // MARK: - Failure reporting` (after `usableTransport`):


```swift
    private func sideState(of config: ClusterConfig, jobID: String) async -> SideState? {
        guard let transport = await usableTransport(for: config),
              let output = try? await transport.run(
                  ResubmitRemote.sideStateScript(jobID: jobID),
                  timeout: Self.remoteTimeout
              )
        else {
            return nil
        }
        return ResubmitRemote.parseSideState(output)
    }

    private func scancel(_ jobID: String, on config: ClusterConfig) async -> ScancelResult {
        guard let transport = await usableTransport(for: config) else {
            return .error("\(config.name) is not logged in")
        }
        do {
            let output = try await transport.run(ResubmitRemote.scancelScript(jobID: jobID), timeout: Self.remoteTimeout)
            return ResubmitRemote.parseScancel(output) ?? .error("Incomplete scancel output")
        } catch {
            return .error("\(error)")
        }
    }
```

- [ ] **Step 4: Run to verify it passes.**


```bash
swt --filter ResubmitRaceTests
swt --filter ResubmitCoordinatorTests
```
Expected: `Test run with 14 tests in 0 suites passed` for `ResubmitRaceTests`, and `Test run with 25 tests in 0 suites passed` for `ResubmitCoordinatorTests` (unchanged).

- [ ] **Step 5: Commit.**


```bash
cd "$WT" && git add Sources/SlurmMonitorCore/Resubmit/ResubmitCoordinator.swift Tests/SlurmMonitorCoreTests/ResubmitRaceTests.swift \
  && git commit -m "feat(resubmit): race both copies, cancel the loser with retry, and support manual cancel"
```

---

## Task 11: Globus status hooks and `AppEnvironment` wiring

**Files:**
- Modify: `Sources/SlurmMonitorCore/Resubmit/ResubmitCoordinator.swift`
- Modify: `Tests/SlurmMonitorCoreTests/ResubmitCoordinatorTests.swift`
- Modify: `Sources/SlurmMonitorApp/AppEnvironment.swift`

**Interfaces:**
- Consumes: `GlobusTransferring.sessionStatus()/login()` (5), `ResubmitCoordinator` (9, 10), existing `AppEnvironment` members (`model`, `settings`, `runner`, `paths`, `didBootstrap`, `cancellables`, the local `mailer`, `notifier`, `transportFactory`).
- Produces:
  - `ResubmitCoordinator.refreshGlobusStatus() async`, `signInToGlobus() async -> Result<Void, GlobusError>`
  - `AppPaths.resubmitMoves`, `AppPaths.globusCollections`
  - `AppEnvironment.resubmit`, `refreshGlobusStatus()`, `signInToGlobus()`, `cancelResubmitMove(_:)`, `reconcileResubmit()`, `updateResubmitLoop()` (30 s loop only while `resubmit.hasActiveWork`)
  - test-only wait override: environment variable `SLURM_MONITOR_RESUBMIT_WAIT_SECONDS` (spec §6 manual checklist hook)

**Verification limit:** the coordinator hooks are unit-tested below. The `AppEnvironment` edits are app glue (timers, Combine sinks) with no unit-test seam in this repo; they are verified by `swift build` here and by the manual checklist in Task 14.

- [ ] **Step 1: Write the failing tests.** Append to `Tests/SlurmMonitorCoreTests/ResubmitCoordinatorTests.swift`:


```swift
@MainActor
@Test func coordinatorReportsGlobusStatusEvenWhileTheFeatureIsOff() async {
    let rig = ResubmitRig()
    defer { rig.cleanUp() }
    rig.globus.session = .cliMissing
    let coordinator = rig.makeCoordinator()

    await coordinator.refreshGlobusStatus()

    #expect(coordinator.globusStatus == .cliMissing)
}

@MainActor
@Test func signingInToGlobusRefreshesTheStatus() async {
    let rig = ResubmitRig()
    defer { rig.cleanUp() }
    rig.globus.session = .signedOut
    let coordinator = rig.makeCoordinator()

    let result = await coordinator.signInToGlobus()

    #expect(result.failureValue == nil)
    #expect(coordinator.globusStatus == .signedIn)
}

@MainActor
@Test func aFailedGlobusSignInIsReturnedToTheCaller() async {
    let rig = ResubmitRig()
    defer { rig.cleanUp() }
    rig.globus.session = .signedOut
    rig.globus.loginResult = .failure(.commandFailed("browser closed"))
    let coordinator = rig.makeCoordinator()

    let result = await coordinator.signInToGlobus()

    #expect(result.failureValue == .commandFailed("browser closed"))
    #expect(coordinator.globusStatus == .signedOut)
}
```

- [ ] **Step 2: Run to verify it fails.**


```bash
swt --filter ResubmitCoordinatorTests
```
Expected: FAIL to compile (`value of type 'ResubmitCoordinator' has no member 'refreshGlobusStatus'`).

- [ ] **Step 3: Implement the coordinator hooks.** In `ResubmitCoordinator.swift`, insert directly above `    // MARK: - Reconcile`:


```swift
    /// Refreshes `globusStatus` for the Settings row; works while the feature is off.
    public func refreshGlobusStatus() async {
        globusStatus = await globus.sessionStatus()
    }

    /// Runs `globus login` (opens the browser), then refreshes `globusStatus`.
    public func signInToGlobus() async -> Result<Void, GlobusError> {
        let result = await globus.login()
        await refreshGlobusStatus()
        return result
    }
```

- [ ] **Step 4: Run to verify it passes.**


```bash
swt --filter ResubmitCoordinatorTests
```
Expected: `Test run with 28 tests in 0 suites passed`.

- [ ] **Step 5: Wire `AppPaths` and `AppEnvironment`.** All edits are in `Sources/SlurmMonitorApp/AppEnvironment.swift`.

(a) `AppPaths`: add two properties after `let debugSessions: URL`
```swift
    let resubmitMoves: URL
    let globusCollections: URL
```
and two assignments after `self.debugSessions = ...`
```swift
        self.resubmitMoves = root.appendingPathComponent("resubmit-moves.json", isDirectory: false)
        self.globusCollections = root.appendingPathComponent("globus-collections.json", isDirectory: false)
```

(b) Properties. After `let autoDebug: AutoDebugCoordinator` add:
```swift
    let resubmit: ResubmitCoordinator
```
After `private let autoDebugTaskLock = ...` add:
```swift
    private let resubmitTaskLock = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)
```
After `private var autoDebugLoopMode: AutoDebugLoopMode?` add:
```swift
    private var isResubmitLoopRunning = false
```

(c) Settings changes. In `settings.didSet`, after the closing brace of the `if settings.autoDebugEnabled != oldValue.autoDebugEnabled { ... }` block, add:
```swift
            if settings.autoResubmitEnabled != oldValue.autoResubmitEnabled
                || settings.autoResubmitWaitInterval != oldValue.autoResubmitWaitInterval {
                Task { @MainActor [weak self] in
                    await self?.reconcileResubmit()
                }
            }
```

(d) Construction. In `init`, directly after the `self.autoDebug = AutoDebugCoordinator(...)` statement add:
```swift
        let collectionsURL = paths.globusCollections
        let waitOverride = ProcessInfo.processInfo.environment["SLURM_MONITOR_RESUBMIT_WAIT_SECONDS"]
            .flatMap { TimeInterval($0) }
        self.resubmit = ResubmitCoordinator(
            store: ResubmitStore(fileURL: paths.resubmitMoves),
            globus: GlobusTransfer(runner: runner),
            collections: { GlobusCollections.load(from: collectionsURL) },
            mailer: mailer,
            transports: transportFactory,
            notifier: notifier,
            waitOverride: waitOverride
        )
```
and after the `self.autoDebug.$sessions ... .store(in: &cancellables)` chain add:
```swift
        self.resubmit.objectWillChange
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }
            .store(in: &cancellables)

        self.resubmit.$moves
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.updateResubmitLoop()
                }
            }
            .store(in: &cancellables)
```

(e) `deinit`. After `autoDebugTask?.cancel()` add:
```swift
        let resubmitTask = resubmitTaskLock.withLock { current -> Task<Void, Never>? in
            let existing = current
            current = nil
            return existing
        }
        resubmitTask?.cancel()
```

(f) Reconcile hook. In `refreshAll`, after `clearResolvedLoginErrors()` / `await reconcileAutoDebugAndUpdateLoop()` add:
```swift
        // Not awaited: picking a destination can take minutes and must not hold the refresh spinner.
        Task { @MainActor [weak self] in
            await self?.reconcileResubmit()
        }
```
There is deliberately no hook in `bootstrap()`: its startup task runs on cached snapshots before the first refresh, and starting a move from a stale "pending" row is worse than waiting a few seconds for `refreshAll(.background)`, which runs right after and resumes persisted moves. The coordinator's `isReconciling` guard drops a tick that arrives while a long pick is still running.

(g) New methods. Directly above `    func dismissAutoDebug(_ sessionID: UUID) {` add:
```swift
    func refreshGlobusStatus() async {
        await resubmit.refreshGlobusStatus()
    }

    func signInToGlobus() async {
        _ = await resubmit.signInToGlobus()
        await reconcileResubmit()
    }

    func cancelResubmitMove(_ id: UUID) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            _ = await self.resubmit.cancelMove(id, clusters: self.model.clusters)
            self.updateResubmitLoop()
        }
    }
```
and directly below `reconcileAutoDebugAndUpdateLoop()` add:
```swift
    private func reconcileResubmit() async {
        await resubmit.reconcile(clusters: model.clusters, settings: settings)
        updateResubmitLoop()
    }

    /// Runs a 30 s loop only while a Globus transfer is polling or a losing-side `scancel` is being retried.
    private func updateResubmitLoop() {
        guard didBootstrap else { return }
        let shouldRun = resubmit.hasActiveWork
        guard shouldRun != isResubmitLoopRunning else { return }
        isResubmitLoopRunning = shouldRun

        let nextTask: Task<Void, Never>? = shouldRun
            ? Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(30))
                    guard !Task.isCancelled, let self else { break }
                    await self.reconcileResubmit()
                }
            }
            : nil
        let previous = resubmitTaskLock.withLock { current -> Task<Void, Never>? in
            let old = current
            current = nextTask
            return old
        }
        previous?.cancel()
    }
```

Why a separate loop from auto-debug's: auto-debug's loop has two modes keyed to its own flags; the resubmit loop has one job (poll Globus and retry `scancel` every 30 s while needed) and stops itself when `hasActiveWork` turns false, so nothing runs while the feature is idle.

- [ ] **Step 6: Build.**


```bash
cd "$WT" && swift build 2>&1 | tail -5
```
Expected: `Build complete!`. If the compiler reports a warning in a line you added, fix it before committing.

- [ ] **Step 7: Commit.**


```bash
cd "$WT" && git add Sources/SlurmMonitorCore/Resubmit/ResubmitCoordinator.swift Tests/SlurmMonitorCoreTests/ResubmitCoordinatorTests.swift Sources/SlurmMonitorApp/AppEnvironment.swift \
  && git commit -m "feat(resubmit): wire the coordinator into AppEnvironment with a Globus status hook and poll loop"
```

---

## Task 12: Settings section

**Files:**
- Modify: `Sources/SlurmMonitorApp/Views/SettingsView.swift`

**Interfaces:**
- Consumes: `env.settings.autoResubmitEnabled / autoResubmitWaitInterval / emailResubmitFailuresEnabled / notificationEmail / projectGroupPairings` and `ProjectGroupPairing` (Task 2), `ResubmitWaitInterval.allCases/displayName` (2), `env.resubmit.globusStatus` (9), `env.refreshGlobusStatus()` and `env.signInToGlobus()` (11).
- Produces: a **Cross-cluster resubmission** section below Auto-Debug (spec §5.1): feature toggle, wait picker (enabled only when the toggle is on), failure-email checkbox (disabled when no email address is saved), a **Project group pairing** editor (below), and a Globus status line with a **Sign in** button.

This is SwiftUI with no unit-test seam in this repo, so verification is a build plus the manual Settings check in Task 14. The one testable piece, the text format of a pairing, goes into `ProjectGroupPairing` with Swift Testing.

**Project group pairing editor (to build in this task; Task 2 and Task 6 already store and use the data).** Alliance allocations carry different group names per cluster (`def-wangcs` on nibi, `aip-wangcs` on tamia), and `ResubmitPaths.mapping` skips a cluster whose group name differs unless a pairing says otherwise.
- Add to `ProjectGroupPairing` (TDD, in `ResubmitSettingsTests.swift`): `init?(parsing text: String)` accepting `nibi=def-wangcs, tamia=aip-wangcs` (comma separated `cluster=group`, whitespace trimmed, at least two entries, no empty side, no repeated cluster; otherwise `nil`) and `var text: String` (entries sorted by cluster name, same format). Tests: parse and re-format round trip; rejects one entry, an empty group, a repeated cluster, and text without `=`; `text` is stable regardless of dictionary order.
- In `SettingsView`'s resubmit section, below the wait picker, show one text field per pairing in the `cluster=group, cluster=group` format with a delete button, plus an **Add pairing** button. A field commits to `env.settings.projectGroupPairings` only when it parses; an unparsable field shows a red caption "Use nibi=def-wangcs, tamia=aip-wangcs". Caption under the section: "Needed when the same allocation has a different project group name on each cluster, otherwise project repositories are skipped for the other cluster."
- Task 14 Step 5 item 8 is the manual check for this editor.

- [ ] **Step 0: Pairing text (TDD).** Append to `Tests/SlurmMonitorCoreTests/ResubmitSettingsTests.swift`:

```swift
// MARK: Pairing text in Settings

@Test func aPairingParsesFromAndFormatsToTheSettingsText() throws {
    let pairing = try #require(ProjectGroupPairing(parsing: " tamia = aip-wangcs ,nibi=def-wangcs "))

    #expect(pairing.groupsByCluster == ["nibi": "def-wangcs", "tamia": "aip-wangcs"])
    #expect(pairing.text == "nibi=def-wangcs, tamia=aip-wangcs")
    #expect(ProjectGroupPairing(parsing: pairing.text) == pairing)
}

@Test func pairingTextNeedsTwoDistinctClustersWithGroups() {
    #expect(ProjectGroupPairing(parsing: "nibi=def-wangcs") == nil)
    #expect(ProjectGroupPairing(parsing: "nibi=, tamia=aip-wangcs") == nil)
    #expect(ProjectGroupPairing(parsing: "=def-wangcs, tamia=aip-wangcs") == nil)
    #expect(ProjectGroupPairing(parsing: "nibi=def-wangcs, Nibi=aip-wangcs") == nil)
    #expect(ProjectGroupPairing(parsing: "nibi def-wangcs, tamia aip-wangcs") == nil)
    #expect(ProjectGroupPairing(parsing: "") == nil)
}
```

Run `swift test --filter ResubmitSettingsTests` and expect a compile failure (`init(parsing:)` and `text` do not exist). Then add to the end of `ProjectGroupPairing` in `Sources/SlurmMonitorCore/Model/AppSettings.swift`:

```swift
    /// Parses the Settings text `nibi=def-wangcs, tamia=aip-wangcs`: at least two entries, distinct clusters, no empty side.
    public init?(parsing text: String) {
        var groups: [String: String] = [:]
        for entry in text.split(separator: ",") {
            let sides = entry.split(separator: "=", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespaces) }
            guard sides.count == 2, !sides[0].isEmpty, !sides[1].isEmpty,
                  !groups.keys.contains(where: { $0.caseInsensitiveCompare(sides[0]) == .orderedSame })
            else {
                return nil
            }
            groups[sides[0]] = sides[1]
        }
        guard groups.count >= 2 else { return nil }
        self.init(groups)
    }

    /// The Settings text, entries sorted by cluster name.
    public var text: String {
        groupsByCluster.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ", ")
    }
```

Expected: the 15 `ResubmitSettingsTests` pass.

- [ ] **Step 1: Add state.** In `SettingsView`, after `@State private var isEditingEmailConfig = false` add:

```swift
    @State private var isSigningInToGlobus = false
    @State private var pairingDrafts: [String] = []
```

- [ ] **Step 2: Show the section.** In `body`, replace

```swift
                autoDebugSection
            }
```
with
```swift
                autoDebugSection

                Divider()

                resubmitSection
            }
```
and in the existing `.onAppear { ... }` block add as its last line:
```swift
            pairingDrafts = env.settings.projectGroupPairings.map(\.text)
            Task { await env.refreshGlobusStatus() }
```

- [ ] **Step 3: Add the section and helpers.** Insert directly above `private func savedEmailConfigCard(`:

```swift
    private var resubmitSection: some View {
        let hasEmailAddress = !env.settings.notificationEmail
            .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        return VStack(alignment: .leading, spacing: 10) {
            Text("Cross-cluster resubmission")
                .font(.subheadline.weight(.semibold))

            VStack(alignment: .leading, spacing: 4) {
                Toggle("Automatic job resubmission", isOn: $env.settings.autoResubmitEnabled)
                Text(
                    "Off by default. When a job stays pending longer than the wait time, its repository is copied to another logged-in cluster with Globus and the same job is submitted there. Both stay queued; the one still waiting is cancelled when the other starts."
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Text("Wait before moving")
                Spacer()
                Picker("Wait before moving", selection: $env.settings.autoResubmitWaitInterval) {
                    ForEach(ResubmitWaitInterval.allCases) { interval in
                        Text(interval.displayName).tag(interval)
                    }
                }
                .labelsHidden()
                .frame(width: 110)
            }
            .disabled(!env.settings.autoResubmitEnabled)

            VStack(alignment: .leading, spacing: 4) {
                Text("Project group pairing")
                ForEach(Array(pairingDrafts.indices), id: \.self) { index in
                    pairingRow(index)
                }
                Button("Add pairing") {
                    pairingDrafts.append("")
                }
                .controlSize(.small)
                Text(
                    "Needed when the same allocation has a different project group name on each cluster, otherwise project repositories are skipped for the other cluster."
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }

            VStack(alignment: .leading, spacing: 4) {
                Toggle("Email me when a resubmission fails", isOn: $env.settings.emailResubmitFailuresEnabled)
                    .disabled(!hasEmailAddress)
                Text(
                    hasEmailAddress
                        ? "Uses the address and SMTP settings from Auto-Debug above."
                        : "Save an email address under Auto-Debug first (turn on Send summary email)."
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }

            globusRow
        }
    }

    private var globusRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text("Globus")
                Spacer()
                Text(globusStatusText)
                    .font(.caption)
                    .foregroundStyle(globusStatusColor)
                Button(isSigningInToGlobus ? "Signing in…" : "Sign in") {
                    signInToGlobus()
                }
                .controlSize(.small)
                .disabled(isSigningInToGlobus || env.resubmit.globusStatus == .cliMissing)
            }
            Text("Collection IDs: ~/.slurm-monitor/globus-collections.json")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }

    private var globusStatusText: String {
        switch env.resubmit.globusStatus {
        case .some(.signedIn):
            return "Signed in"
        case .some(.signedOut):
            return "Not signed in"
        case .some(.cliMissing):
            return "globus CLI not found"
        case .none:
            return "Checking…"
        }
    }

    private var globusStatusColor: Color {
        switch env.resubmit.globusStatus {
        case .some(.signedIn):
            return .green
        case .some(.signedOut), .some(.cliMissing):
            return .orange
        case .none:
            return .secondary
        }
    }

    private func signInToGlobus() {
        isSigningInToGlobus = true
        Task {
            await env.signInToGlobus()
            isSigningInToGlobus = false
        }
    }

    private func pairingRow(_ index: Int) -> some View {
        let draft = Binding(
            get: { index < pairingDrafts.count ? pairingDrafts[index] : "" },
            set: { newValue in
                guard index < pairingDrafts.count else { return }
                pairingDrafts[index] = newValue
                commitPairings()
            }
        )
        let text = draft.wrappedValue.trimmingCharacters(in: .whitespaces)
        return VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                TextField("nibi=def-wangcs, tamia=aip-wangcs", text: draft)
                    .textFieldStyle(.roundedBorder)
                Button {
                    guard index < pairingDrafts.count else { return }
                    pairingDrafts.remove(at: index)
                    commitPairings()
                } label: {
                    Image(systemName: "minus.circle")
                }
                .buttonStyle(.borderless)
                .help("Remove this pairing")
            }
            if !text.isEmpty, ProjectGroupPairing(parsing: text) == nil {
                Text("Use nibi=def-wangcs, tamia=aip-wangcs")
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
    }

    /// Saves every draft that parses; an empty or unfinished field is simply not saved yet.
    private func commitPairings() {
        env.settings.projectGroupPairings = pairingDrafts.compactMap { ProjectGroupPairing(parsing: $0) }
    }
```

- [ ] **Step 4: Build.**


```bash
cd "$WT" && swift build 2>&1 | tail -5
```
Expected: `Build complete!`.

- [ ] **Step 5: Commit.**


```bash
cd "$WT" && git add Sources Tests/SlurmMonitorCoreTests docs/superpowers/plans \
  && git commit -m "feat(resubmit): add the cross-cluster resubmission Settings section with Globus sign-in"
```

---

## Task 13: Jobs-tab badge and Cancel move

**Files:**
- Modify: `Sources/SlurmMonitorCore/Resubmit/ResubmitModels.swift`
- Modify: `Tests/SlurmMonitorCoreTests/ResubmitModelsTests.swift`
- Modify: `Sources/SlurmMonitorApp/Views/JobsTab.swift`

**Interfaces:**
- Consumes: `ResubmitCoordinator.move(forClusterID:jobID:)` (Task 9), `AppEnvironment.resubmit` and `cancelResubmitMove(_:)` (Task 11), `ResubmitMove`, `ResubmitStep`.
- Produces:
  - `ResubmitStep.isCancellable` (true for `.inspecting, .picking, .transferring, .racing`)
  - `ResubmitMove.badgeText(side:) -> String`
  - a badge row under each job that belongs to a move, with a **Cancel move** button while the move is cancellable

The text and the "can it be cancelled" rule live in `Core` so they are unit-tested; the SwiftUI row only displays them. `JobsTab` was documented as strictly read-only; **Cancel move** is its first action, so its doc comment changes too. During `.racing` the button is hidden on a row whose own job is no longer pending (that side has started and the race logic owns the state).

- [ ] **Step 1: Write the failing tests.** Append to `Tests/SlurmMonitorCoreTests/ResubmitModelsTests.swift`:


```swift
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
```

- [ ] **Step 2: Run to verify it fails.**


```bash
swt --filter ResubmitModelsTests
```
Expected: FAIL to compile (`value of type 'ResubmitStep' has no member 'isCancellable'`, `ResubmitMove` has no member `badgeText`).

- [ ] **Step 3: Implement the model members.** In `ResubmitModels.swift`:

(a) Directly after the closing brace of `ResubmitStep.displayName` (the `switch` ending in `case .cancelled: return "cancelled"`), add inside the enum:


```swift
    /// `true` while the user can still cancel the move (no job has started yet).
    public var isCancellable: Bool {
        switch self {
        case .inspecting, .picking, .transferring, .racing:
            return true
        case .submitting, .cancellingLoser, .succeeded, .failed, .cancelled:
            return false
        }
    }
```

(b) Directly above `/// `true` when `jobID` on `clusterID` is this move's original or its copy (one-move rule).` add inside `ResubmitMove`:


```swift
    /// One-line Jobs-tab badge for the job on `side` of this move.
    public func badgeText(side: ResubmitSide) -> String {
        switch step {
        case .failed:
            return "Move failed: \(lastError ?? "unknown error")"
        case .cancelled:
            return "Move cancelled"
        case .succeeded:
            return "Move finished"
        case .inspecting, .picking, .transferring, .submitting, .racing, .cancellingLoser:
            switch side {
            case .original:
                return "Moving to \(destinationClusterName ?? "another cluster") · \(step.displayName)"
            case .copy:
                return "Copy of \(originalJobID) from \(sourceClusterName) · \(step.displayName)"
            }
        }
    }
```

- [ ] **Step 4: Run to verify it passes.**


```bash
swt --filter ResubmitModelsTests
```
Expected: `Test run with 8 tests in 0 suites passed`.

- [ ] **Step 5: Add the row to `JobsTab`.** In `Sources/SlurmMonitorApp/Views/JobsTab.swift`:

(a) Change the type's doc comment to:
```swift
/// Jobs tab grouping active and pending jobs by cluster with expandable details. Read-only except for the
/// **Cancel move** button on jobs that belong to a cross-cluster resubmission.
```

(b) In `jobRow(cluster:job:)`, between `.buttonStyle(.plain)` and `if isExpanded {`, add:
```swift
            if let link = env.resubmit.move(forClusterID: cluster.id, jobID: job.id) {
                resubmitRow(link.move, side: link.side, jobState: job.state)
            }
```

(c) Add this method directly above `private func pendingMeta(for job: ActiveJob) -> some View {`:
```swift
    private func resubmitRow(_ move: ResubmitMove, side: ResubmitSide, jobState: JobState) -> some View {
        let canCancel = move.step.isCancellable && (move.step != .racing || jobState == .pending)
        return VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Image(systemName: "arrow.left.arrow.right")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.blue)
                Text(move.badgeText(side: side))
                    .font(.caption2)
                    .foregroundStyle(move.step == .failed ? .red : .secondary)
                    .lineLimit(2)
                Spacer(minLength: 4)
                if canCancel {
                    Button("Cancel move") {
                        env.cancelResubmitMove(move.id)
                    }
                    .controlSize(.mini)
                }
            }
            if let warning = move.warning {
                Text(warning)
                    .font(.caption2)
                    .foregroundStyle(.orange)
                    .lineLimit(3)
            }
        }
    }
```

- [ ] **Step 6: Build.**


```bash
cd "$WT" && swift build 2>&1 | tail -5
```
Expected: `Build complete!`.

- [ ] **Step 7: Commit.**


```bash
cd "$WT" && git add Sources/SlurmMonitorCore/Resubmit/ResubmitModels.swift Tests/SlurmMonitorCoreTests/ResubmitModelsTests.swift Sources/SlurmMonitorApp/Views/JobsTab.swift docs/superpowers/plans \
  && git commit -m "feat(resubmit): show a move badge on jobs and let the user cancel a move"
```

---

## Task 14: README, full verification, and the manual end-to-end check

**Files:**
- Modify: `README.md`

**Interfaces:**
- Consumes: everything above.
- Produces: user-facing documentation and the verified, committed branch (not pushed).

- [ ] **Step 1: Document the feature.** In `README.md`, insert this section directly above `## Development`:

```markdown
## Cross-cluster resubmission (optional, off by default)

When a job stays pending longer than the wait you pick in **Settings → Cross-cluster resubmission** (12–48 hours), Slurm Monitor copies the job's repository to the other logged-in cluster that should start it soonest, submits the same job there, and cancels whichever copy is still waiting once the other starts.

Requirements: the [Globus CLI](https://docs.globus.org/cli/) on your Mac, `globus login` once (Settings has a **Sign in** button), and a file `~/.slurm-monitor/globus-collections.json` that maps cluster names to Globus collection IDs:

    {"collections": {"rorqual": "<collection-uuid>", "nibi": "<collection-uuid>"}}

Only the job's repository (or script folder) is copied, to the matching folder on the destination (the same home, project or scratch location, re-rooted for that cluster, so `/home/leihan/x` becomes `/home/l/leihan/x` where home differs; a repository outside those locations is not resubmitted), and existing destination files are never deleted. Moves only run while the app is open and your Mac is awake. To test with a short wait, launch the app with `SLURM_MONITOR_RESUBMIT_WAIT_SECONDS=60`.

If the same allocation has a different project group on each cluster (for example `def-pi` on nibi and `aip-pi` on tamia), add a pairing such as `nibi=def-pi, tamia=aip-pi` under **Project group pairing** in Settings. The pairing maps `/project/<group>` paths and the copy's `--account` (a `_cpu`/`_gpu` suffix is added or dropped to match the destination's accounts). Copies are tagged with the job comment `smon-move:<id>` and are never moved again; in-progress moves are saved to `~/.slurm-monitor/resubmit-moves.json`.
```

- [ ] **Step 2: Run the whole suite.**


```bash
swt
```
Expected: every test passes, including all existing suites; the branch adds 183 Swift Testing tests (Settings 15, Models 6, Parsers 13, Globus 20, Remote 52, Picker 18, Eligibility 13, Coordinator 28, Race 14, + 2 added to `ResubmitModelsTests` in Task 13, + 1 added to `ClusterStoreTests`, + 1 added to `SlurmQueryTests`); at the end of Task 14 the whole run was 362 tests, and the run ends with `✔ Test run with N tests in M suites passed`.

- [ ] **Step 3: Build the app target and check for new warnings.**


```bash
cd "$WT" && swift build 2>&1 | grep -E "warning|error|Build complete"
```
Expected: `Build complete!` and no warnings from files under `Resubmit/`, `AppEnvironment.swift`, `SettingsView.swift`, or `JobsTab.swift`.

- [ ] **Step 4: Commit the README.**


```bash
cd "$WT" && git add README.md docs/superpowers/plans && git commit -m "docs: document cross-cluster resubmission"
```

- [ ] **Step 5 (MANUAL, Yu Chu): end-to-end check on real clusters** (spec §6). Use a small git repo under your home or project space with a cheap script `job.sh` (for example `#SBATCH --time=0-00:05:00`, `#SBATCH --mem=1G`, body `hostname; sleep 60`). Nothing below runs until you do it; the automated work stopped before any real submit, transfer or `scancel`.
  1. Build and launch: `./scripts/build-app.sh`, quit any running copy, then `open -n --env SLURM_MONITOR_RESUBMIT_WAIT_SECONDS=120 "build/Slurm Monitor.app"` (`open` does not pass shell variables without `--env`; `SLURM_MONITOR_RESUBMIT_WAIT_SECONDS=120 swift run SlurmMonitorApp` also works). Log in to at least two clusters so both read `Live`.
  2. In Settings → Cross-cluster resubmission, click **Sign in** and confirm the status reads "Signed in". Confirm `~/.slurm-monitor/globus-collections.json` has entries for both live clusters. Turn **Automatic job resubmission** on.
  3. Project group pairing: type `nibi=def-wangcs` and confirm the red "Use nibi=def-wangcs, tamia=aip-wangcs" caption; finish it as `nibi=def-wangcs, tamia=aip-wangcs`, close and reopen Settings, and confirm it is still there.
  4. On the source cluster, from inside the repo, run `sbatch --hold job.sh` (the hold keeps it pending; the copy inherits `--hold` from the submit line, so neither side starts until you release one). Within about two minutes after the wait the Jobs tab shows "Moving to another cluster · choosing cluster", then "Moving to <cluster> · transferring". Confirm the repo appears at the mapped path on the destination (the same remainder under the destination's home, project or scratch root; for a nibi `/project/def-wangcs/...` repo going to tamia, `/project/aip-wangcs/...`).
  5. Confirm the copy is queued: on the destination run `squeue -u $USER -o '%i %a %k'` and check the account (on tamia `aip-wangcs`, on nibi `def-wangcs_cpu` or `def-wangcs_gpu` depending on whether the job asks for GPUs) and that the comment starts with `smon-move:`. The Jobs tab shows "queued on both" on both rows and the copy is not picked up as a new move.
  6. Run `scontrol release <copy id>` on the destination. Once it starts, confirm the app cancels the original (it disappears from `squeue` on the source) and the badge reads "Move finished".
  7. Repeat step 4 and click **Cancel move** while it is transferring, then again on a move that is queued on both sides; confirm the original stays queued and only the copy is cancelled. Then `scancel` the held original yourself.
  8. Repeat with a 2-task array (`sbatch --hold --array=0-1 job.sh`), and once with a script that reads an absolute path outside the repo (expect the orange "Script paths are not rewritten" warning and a notification, no failure). Also try a repository under `/tmp` (expect "Resubmission failed": outside the home, project and scratch storage).
  9. Remove the pairing, repeat step 4 with the nibi `/project/def-wangcs` repo, with only nibi and tamia having collection IDs, and expect a "Resubmission failed" notification whose text includes "project group def-wangcs not found on tamia (add a pairing in Settings)", with the original still pending.
  10. Force failures: run `globus logout`, wait for the next refresh, and confirm the "Automatic resubmission is paused" notification and that the original job is still pending. Then remove one destination's collection ID from `globus-collections.json` and confirm the "Resubmission failed" notification (and the email if you enabled it). Cancel your held test jobs afterwards.
  11. Vanished side: with a move queued on both sides, `scancel` the copy yourself and confirm the "Resubmission: one side disappeared before starting" notification and the orange warning on the original's row.

  12. Manual move (automatic resubmission **off**): hold a job in `$SCRATCH/smon-e2e` on nibi (`sbatch --hold job.sh`). Launch with `SLURM_MONITOR_RESUBMIT_WAIT_SECONDS=120` (or wait the Settings interval). Before that wait elapses, **Move to…** is visible but greyed, with a caption such as `Move available after 2m pending (≈1m left)`, in the same caption size as the move-status line. After the wait, the menu lists tamia (unusable clusters greyed with a reason). Choose tamia, read the confirmation, click **Move and submit**, and expect the badge "Moving to tamia · …". Confirm the copy appears on tamia with the `smon-move:` comment and the right account. Turn automatic resubmission on and confirm **Move to…** disappears. Then retry on a job whose move failed (for example with a deliberately wrong pairing) and confirm **Move to…** is offered again.

  13. Cancel job: on a live cluster, a pending or running card shows **Cancel job** in the same caption size as the move-status line. When the cluster is not live the control is greyed with "— not logged in". Confirm, then check `squeue` that only that card's id is gone (an array subset such as `27766987_[3-5]` must not cancel the rest of the array). If the card has an active move, the copy on the other cluster is cancelled too.

- [ ] **Step 6: Stop.** Do not push. Report the branch name, `git log --oneline` for the 14 task commits, the `swt` output, and the manual-check results to Yu Chu and wait for an explicit yes before any push or PR.

---

## Task 15: Manual **Move to…** (automatic resubmission off)

Added after the live end-to-end run. Files: `ResubmitModels.swift` (`ResubmitMove.forcedDestinationID`), `ResubmitEligibility.swift` (`MoveDestination`, `moveDestinations`, `canMoveManually`), `ResubmitCoordinator.swift` (`startManualMove`, `ManualMoveError`, reconcile rerun flag, forced candidate list in `runStart`), `AppEnvironment.swift`, `JobsTab.swift`, with tests in `ResubmitEligibilityTests` and `ResubmitCoordinatorTests`.

- `startManualMove` only records a move (with the chosen destination) after cheap checks: the job is pending with no active or finished move, the destination is live with a Globus collection ID, the source has one, and Globus is signed in. The normal reconcile pass then runs it, so there is one code path and one in-flight guard. A move started during a pass triggers one more pass instead of waiting for the next refresh.
- The picker is given only the chosen cluster, so there is no ranking, but path mapping, account translation, the `--test-only` dry run and the free space and file count checks still apply; a failure reads `nibi: not enough free space` and posts the usual "Resubmission failed" notification.
- The menu is offered only while automatic resubmission is off. A failed or cancelled move without a copy can be retried; an active or finished one cannot. Auto mode never re-moves a job that has any move record.
- The menu cannot know in advance whether a project path needs a pairing or an account can be translated (the repository is inspected only after the move starts), so those show up as a failed move, not a greyed-out entry.
- **Move to…** uses the same typography as the move-status line (`resubmitLine`, caption2, the 9 pt arrow, a hidden menu indicator). It stays visible but greyed until the job has been pending for `effectiveWaitInterval` (Settings, or `SLURM_MONITOR_RESUBMIT_WAIT_SECONDS`), with a caption `Move available after 12h pending (≈3h left)`. `startManualMove` enforces the same gate.

## Task 16: Failed-move error text, cluster-local flags, dependencies, Dismiss

Follow-up after live failed moves of tamia jobs 869973–869977 (nibi `--test-only` rejection hid behind an ANSI dash banner; submit lines carried `--partition` and `--dependency`).

- `SbatchTestOnlyParser` strips ANSI and skips decorative dash/equals banners so the badge shows the real sbatch error (`sbatch-test-only-ansi-banner.txt`).
- `rewriteSubmitLine` drops `--partition`/`-p` on the copied submit (the dry run already omitted it).
- Jobs with a `--dependency`/`-d` or an squeue/scontrol Dependency are ineligible for auto and manual moves; the menu/badge says "has a dependency".
- A failed move badge has **Dismiss**, which only deletes the local record.


## Spec Coverage Map

| Spec | Where covered |
|---|---|
| §5.1 Settings fields, picker, checkbox, Globus sign-in, notify-once | Task 2 (fields), Task 9 (`notifyGlobusIssue`), Task 11 (hooks), Task 12 (UI) |
| §5.2 components | Tasks 3–10 (`ResubmitStore`, `GlobusTransfer`, `TargetPicker`, `ResubmitCoordinator`), 11–13 (app) |
| §5.3 eligibility, one-move rule, same-destination serialization | Task 8 (rules), Task 9 (`destinationBusy` test) |
| §5.4 inspect, storage-root classification, script-path warning, `.git` included | Task 6 (`outsidePaths`, `repoProbeScript`, `storageRootsScript`, `ResubmitPaths.mapping`), Task 9 |
| §5.5 target choice (including the mapped path and allocation check) | Task 7 (+ Task 6 probe scripts) |
| §5.6 transfer, task id persisted, stall window, no delete | Task 5 (args), Task 9 (stall, session expiry, restart) |
| §5.7 submit from the mapped `WorkDir`, full array range, re-rooted `--chdir`/`--output`/`--error` | Task 6 (`submitCommand`, `rewriteSubmitLine`), Task 9 |
| §5.8 race and cancel, retry, notify once | Tasks 8 and 10 |
| §5.9 failure notification/email rules | Task 9 (pipeline failures, email on/off), Task 10 (`scancel` failure) |
| §5.10 persistence and restart | Task 3, Task 9 (restart tests), Task 6 (idempotent submit) |
| §5.11 Jobs badge and Cancel move | Tasks 10 and 13 |
| §5.12 AppEnvironment hook-up | Task 11 |
| §6 parsing/step/settings tests and manual checklist | Tasks 2–10 tests; Task 14 Step 5 |
| §7 builder's choices (margins, stall, poll, retention, hook name) | Global Constraints defaults; env var `SLURM_MONITOR_RESUBMIT_WAIT_SECONDS` |

## Decisions and deviations from the spec (review before executing)

1. **Swift Testing, not XCTest.** The request and spec say XCTest; the repo and its CI use Swift Testing, so the plan follows the repo.
2. **Array range comes from the submit line.** `--array=<range%throttle>` is read from the inspected `SubmitLine` (`ResubmitPaths.arrayRange`). A `#SBATCH --array` directive inside the script needs no help because the copied script carries it. The spec's "`ArrayTaskThrottle` from `scontrol`" is not parsed; it would only matter for an array whose range was changed with `scontrol update` after submission.
3. **Paths are mapped by storage root, not mirrored.** `WorkDir` is walked upward to find the ancestor whose `readlink -f` equals the inspected `editRoot`; that logical root (what the user sees, such as `/project/def-pi/...`) is classified as home, project or scratch on the source cluster and re-rooted onto the same root on the destination (home is `/home/leihan` on one cluster and `/home/l/leihan` on another). If no ancestor matches, the inspected `editRoot` is used as is. Roots are discovered over ssh and cached per cluster; a path outside every root is not resubmitted, and a cluster without the matching root (for example a group allocation) is skipped unless a project group pairing (Settings) names that cluster's group for the same allocation. Replaces the earlier "mirror the same absolute path" rule.
4. **Start estimates are compared as waits.** Each candidate prints its own `date`; wait = estimated start − that clock. The spec said "earliest start"; this is the same ordering without time-zone skew.
5. **The estimate omits `--partition`.** The dry run copies account, time, nodes, CPUs, memory, and GPUs but not the partition, because partition names differ per cluster and the spec wants each cluster judged on its own merits. The captured fixture `sbatch-test-only-ok.txt` (Task 1) must show the dry run is accepted without it; Task 4 has a fixture gate for exactly this.
6. **Copy tagging.** The copy is submitted with `--comment=smon-move:<move uuid>` (placed after the user's own flags) so a restart can find an already-accepted job; this uses the job comment field, which a user script could normally set itself.
7. **Residual crash window.** If the app dies between Globus accepting a transfer and the task id being saved, a restart starts a second sync of the same tree. The label `smon-<move uuid>` identifies the orphan in `globus task list`, and the sync is idempotent, but the window is not closed in code. Only the `sbatch` side has an in-code probe, as the spec requires.
8. **Sequential moves.** `reconcile` advances moves one after another instead of concurrently. This satisfies the spec's "may be concurrent" optionally and makes the same-destination rule trivial.
9. **A side that vanished** (`.gone`) ends the race without a cancel, because there is nothing left to cancel on that side; the other copy simply continues.
10. **Transient errors do not fail a move.** A `ClusterError`, an unreachable destination, or a cut-off probe leaves the move at its step and retries next reconcile; only definitive answers fail it.
11. **Quota units.** `diskusage_report` byte units are read as powers of 1024 and file counts as powers of 1000; the 1 GiB / 1,000-file margins make a 2–7% unit ambiguity harmless in practice but this should be re-checked against the captured sample.
12. **Jobs-tab Cancel move** is shown during `.racing` only on rows whose own job is still pending; the coordinator re-checks remotely that the copy is still pending before cancelling it.
13. **Only the submission's own paths are rewritten.** `--chdir`/`-D`, `--output`/`-o`, `--error`/`-e` and the script path are re-rooted when they point inside the source root. Script contents and script arguments are never edited; absolute paths in the script body that the mapping would change, or that lie outside the repository, produce a warning (the move continues). Slurm does not create a missing `--output` directory, so a log directory outside the copied repository must already exist on the destination.

---

## Execution Handoff

Plan complete and saved to `docs/superpowers/plans/2026-12-05-cross-cluster-resubmission.md`. Two execution options:

**1. Subagent-Driven (recommended)** - dispatch a fresh subagent per task, review between tasks, fast iteration.

**2. Inline Execution** - execute tasks in this session using executing-plans, batch execution with checkpoints.

Task 1 needs Yu Chu at a terminal (cluster login and Globus sign-in), so either way, pause there; Tasks 4–6 should not start until the fixtures are committed.

Which approach?
