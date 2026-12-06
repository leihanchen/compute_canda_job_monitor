# Cross-Cluster Job Resubmission (Design)

Date: 2026-12-05 · Branch: `feature/cross-cluster-resubmission` · Status: approved

## 1. Intent

When a monitored Slurm job stays **pending** on one cluster longer than a user-chosen wait interval, **Slurm Monitor** copies the job script's repository to another logged-in cluster with Globus, submits the same job there, keeps both copies queued, and cancels whichever is still waiting as soon as either starts.

**Why:** queue times vary widely across Alliance (Compute Canada) and SciNet clusters. A job that sits pending overnight on one cluster may start sooner on another. Doing that transfer and resubmit by hand is tedious, especially for array jobs that must move as a single unit.

## 2. Goals / Non-goals / Anti-goals

Goals *(features and guarantees)*
- An opt-in Settings toggle for automatic cross-cluster resubmission, off by default, with a wait-time picker of **12h, 18h, 24h, 36h, and 48h** (default **24h**) *(User decision; 18h and 36h are Builder's fill-ins between 12h and 48h, accepted in part 1)*.
- A one-time **Globus sign-in** from Settings. Transfers run through the `globus` CLI on the Mac, cluster-to-cluster, so the data does not pass through the Mac *(User decision)*.
- Choose the target **live** at move time: among enabled, logged-in clusters other than the source, pick the earliest estimated start from `sbatch --test-only` that also has enough free space **and** free file count on `diskusage_report` *(User decision)*.
- Map the repository path by **storage root**, not by copying the absolute path: the path is classified as the source cluster's home, a `/project/<group>`, or scratch, and re-rooted onto the same root on the destination with the same remainder (home is `/home/leihan` on one cluster and `/home/l/leihan` on another). A path outside every known root is not resubmitted. Globus syncs with checksums and **never deletes** files already at the destination. Skip a cluster if the mapped path cannot be created there, or if the group allocation does not exist on it *(User decision, revised from "mirror the same absolute path")*.
- After a successful submit, **keep both jobs queued** and `scancel` the other as soon as either starts. The side that started first wins. Array jobs move and cancel as one unit. A job moves at most once; a copy is never moved on to a third cluster *(User decision)*.
- On any failed step: always post a macOS notification. Optionally also email the address already stored in `AppSettings.notificationEmail`, behind a new checkbox **Email me when a resubmission fails**, disabled when that address is empty, reusing `SMTPMailer` *(User decision)*.
- Persist every in-flight move so an app restart resumes the same step and never starts a second transfer or `sbatch` for that job.
- Show a Jobs-tab badge that links the original and the copy, and let the user cancel a move by hand while both sides are still waiting.

Non-goals (this version)
- A cluster-side daemon, `scrontab`, or login-node helper that moves jobs while the Mac is asleep or the app is closed *(Mac-app coordinator was chosen; see §4)*.
- Piping `tar` through the Mac, or `rsync`/`scp` between cluster login nodes, as the transfer path *(considered in §4; rejected)*.
- A static per-cluster priority field on `ClusterConfig` *(the app has none today; target is chosen live)*.
- Copying files outside the job script's repository. External datasets stay where they are; the app warns when the script references those paths, and still proceeds.
- Initiating Globus transfers from a cluster login node, or bundling a Globus SDK inside the app.
- Changing auto-debug behaviour, or cancelling jobs for any reason other than the race in §5.8 or a manual cancel of an in-flight move.
- Automatically retrying a failed or user-cancelled move, or moving the copy to a third cluster.
- A shipped Settings option for wait intervals under 12 hours (tests and a manual-checklist hook may inject a shorter interval).
- Windows / Linux.

Anti-goals *(failure even if technically functional)*
- Starting a second Globus transfer or `sbatch` for the same job after a restart or a double refresh.
- Passing `--delete` (or any Globus option that removes destination files) on the sync.
- Cancelling the original job before a copy has been successfully submitted.
- Submitting onto a cluster that is over quota on space or file count for the destination filesystem.
- Triggering unprompted Duo / SSH login prompts on stale clusters; candidate clusters that are not `.live` are skipped.
- Leaving both sides running after one has started, without retrying `scancel` and alerting the user.
- Hard-coding unverified Globus collection UUIDs in source or in this spec.
- Committing Globus tokens, SMTP passwords, or personal email addresses into git defaults.

## 3. Constraints and verified facts

Code facts *(inspected in this repo at `2e954a3`, the base of `feature/cross-cluster-resubmission`)*
- `ClusterConfig` (`Sources/SlurmMonitorCore/Model/ClusterConfig.swift`) has `enabled`, `name`, `host`, and `username`, and **no priority field**. Built-in Alliance / SciNet hosts live in `AlliancePresets`.
- `ActiveJob` (`SlurmModels.swift`) already carries `state`, `submitTime`, `startTime`, `workDir`, `account`, `partition`, and resource fields, but **not** `ArrayJobId`. Array metadata must come from `scontrol`, which `SlurmJobInspector` already queries. Its known `scontrol` field set includes `ArrayJobId`, `ArrayTaskId`, `ArrayTaskThrottle`, `WorkDir`, `Command`, `SubmitLine`, `Account`, `Partition`, `ReqTRES`, and `TimeLimit`.
- `SlurmJobInspector` resolves the job script and the repository root used as the transfer folder: the remote script sets `EDIT_ROOT` from `git -C "$SCRIPT_DIR" rev-parse --show-toplevel`, falling back to the script's directory. That value is already exposed as `ResolvedJobContext.editRoot` / `FailedTaskSpec.editRoot`.
- `SbatchCommandBuilder` already tokenizes `SubmitLine` / `Command`, extracts the script, and rebuilds shell-quoted `sbatch --parsable` commands, including coalesced `--array` ranges. Cross-cluster submit must reuse this rather than inventing a second flag parser.
- The app keeps one reused SSH channel per cluster (`SharedSSHTransport` via `ClusterTransport`). Local subprocesses (the Globus CLI, and already `/usr/bin/curl` in `SMTPMailer`) go through `CommandRunner` / `ProcessCommandRunner`. Tests already provide `FakeTransport`, `FakeRunner` (`Tests/SlurmMonitorCoreTests/Fakes.swift`), and `MutableClock` (`AutoDebugCoordinatorTests.swift`).
- `AutoDebugCoordinator` is the pattern to copy: an `@MainActor` orchestrator, invoked from `AppEnvironment` via `reconcile(clusters:settings:)` after refresh and at bootstrap, with state stored under `AppPaths` as `~/.slurm-monitor/debug-sessions.json` (`DebugSessionStore`, atomic JSON write).
- `AppSettings` is `Codable` in `UserDefaults` under `"appSettings"`. `init(from:)` already uses `decodeIfPresent` so settings saved by older app versions still load. `ClusterStoreTests` covers that pattern (`settingsFromOlderVersionKeepValuesAndDefaultShowInDock`). Existing email fields are `emailNotificationsEnabled`, `notificationEmail`, and the SMTP host / port / security / username / from-address fields; `SMTPMailer` conforms to `SummaryMailer` and sends from the Mac with `/usr/bin/curl`. The new failure-email checkbox is **separate** from `emailNotificationsEnabled` (that toggle remains auto-debug summary mail).
- `UserNotificationPresenter` currently posts `AutoDebugNotification` banners, and no-ops outside a signed `.app` bundle. Failure alerts for this feature go through the same presenter (a dedicated payload type is allowed; see §7).
- `JobsTab` is documented as strictly read-only today. This feature relaxes that for a badge and a manual cancel control, the same way auto-debug already relaxed the original v0.0.0 read-only rule for `sbatch`.
- A cluster is a resubmit candidate only when `config.enabled` is true and `ClusterView.status` is `.live`. `.stale`, `.loggingIn`, and `.error` are not logged in for this purpose and must not be probed with `sbatch --test-only` or `diskusage_report` (those commands would fail or trigger MFA).

Alliance / Globus facts *(verify during implementation; do not treat the CLI spelling below as already locked)*
- Every Alliance and SciNet cluster the presets list exposes a Globus collection, but **collection UUIDs are not recorded in this repo** and are **not invented here**. They are resolved at runtime from a builder-filled mapping (preset name / host → collection ID), optionally refreshed or overridden by a `globus` lookup such as endpoint / collection search. A cluster with no resolved collection cannot be a source or a destination.
- The `globus` CLI (`globus-cli`) is expected to be installed on the Mac and already stores its own tokens after `globus login` (typically under the user's Globus config, not in `~/.slurm-monitor`). The app shells out through `CommandRunner`; it does not embed a Globus SDK or copy tokens into the app's store.
- Intended transfer semantics, to be confirmed against the installed CLI (`globus version`; this CLI has no `--version` flag): a recursive sync at checksum level, **without** any delete-extra-files flag. In current `globus-cli` this is commonly `globus transfer --recursive --sync-level checksum SRC_COLLECTION:PATH DST_COLLECTION:PATH` and then polling with `globus task show` / `globus task wait`. Prefer machine-readable output if the installed CLI supports it (`--format json` or equivalent). **Verify the exact flags, operand order, and JSON shape before coding them in.**
- `sbatch --test-only` is a dry-run: it prints an estimated start (or a rejection) and does not queue a job. Exact wording differs across Slurm versions. The parser is written against captured Alliance samples and is verified on at least one live cluster before release.
- `diskusage_report` is the Alliance command that prints space **and** file-count usage for home, scratch, and project filesystems. Exact column layout varies and must be parsed from captured samples, matching the row whose mount contains the destination path. Alliance enforces both quotas; a tree of small files can exhaust file count while still having free space.

Known limitation *(accepted with the Mac-app coordinator)*
- No new move starts while the Mac is asleep or the app is closed. A Globus task **already submitted** to Globus continues on Globus's side. The app cannot poll that task, run `sbatch`, or `scancel` until it is running again. If both copies start during that gap, the next refresh must still apply §5.8 (first-started wins, then cancel the loser). That window of overlap is accepted.

## 4. Approaches considered

| | Approach | Trade-off | Outcome |
|---|---|---|---|
| T1 | Pipe `tar` over the two SSH connections the app already holds, through the Mac | No new tooling or MFA; every byte goes through the Mac's network; fine for small repos, poor for large trees | Rejected |
| T2 | `rsync` / `scp` from the source login node to the destination | Fast on the research network, but needs non-interactive SSH (and usually MFA-safe keys) between clusters | Rejected |
| T3 | **Globus CLI on the Mac**, cluster-to-cluster collection transfer, then poll until success and `sbatch` | Right tool for Alliance data: resumes, checksums, path does not go through the Mac; needs a one-time `globus login` and async polling | **Chosen** *(User decision)* |
| C1 | **Coordinator inside the Mac app**, alongside `AutoDebugCoordinator` | Reuses SSH sessions, the refresh loop, Settings, and notifications; nothing new starts while the Mac sleeps | **Chosen** *(Builder's recommendation, accepted)* |
| C2 | Helper script left running on each cluster | Would still move jobs while the Mac is asleep, but is a new remote daemon with its own auth, Globus, and failure paths | Rejected |
| P1 | A static "highest priority" field on each cluster | The app has no such field, and a fixed order ignores current queue pressure | Rejected as the sole rule |
| P2 | **Live pick:** earliest `sbatch --test-only` start among eligible clusters, after `diskusage_report` space and file-count checks | Uses Slurm's own estimate (GPUs, memory, time, account) and refuses a target that cannot hold the tree | **Chosen** *(User decision)* |

## 5. Design

### 5.1 Settings (`AppSettings`, `SettingsView`)

Add a **Cross-cluster resubmission** section in `SettingsView` (below the existing Auto-Debug section) and these fields on `AppSettings`, decoded with the same `decodeIfPresent` defaults so older saved settings still load:

| Field | Default | UI |
|---|---|---|
| `autoResubmitEnabled` | `false` | Toggle: automatic job resubmission |
| `autoResubmitWaitInterval` | `24h` | Picker: 12 / 18 / 24 / 36 / 48 hours, enabled only when the toggle is on |
| `emailResubmitFailuresEnabled` | `false` | Checkbox: **Email me when a resubmission fails**. Disabled (and treated as off) when `notificationEmail` is empty after trim. Does not change `emailNotificationsEnabled`. |

Globus sign-in sits in the same section: a button that launches `globus login` through `CommandRunner`, plus a status line (signed in, not signed in, or `globus` CLI not found). The app does not store Globus tokens itself. Turning the feature on while the CLI is missing or the session is invalid does not start moves; it notifies once and again only after the condition changes (CLI appears, session expires, or the user toggles the feature).

### 5.2 Components and placement

Recommended new folder: `Sources/SlurmMonitorCore/Resubmit/`, mirroring `AutoDebug/`. Exact filenames are left to the builder (§7); the roles are not.

- **`ResubmitCoordinator`**. `@MainActor` orchestrator, same shape as `AutoDebugCoordinator`: constructed with a store, a `CommandRunner`, a `transports: (ClusterConfig) -> [ClusterTransport]` callback, a `SummaryMailer`, a notifier, and an injectable `now`. `AppEnvironment` calls `reconcile(clusters:settings:)` after each refresh and at bootstrap, next to the existing auto-debug call. On reconcile it advances every saved move and, when the feature is on, considers newly eligible pending jobs.
- **`TargetPicker`**. Given the inspected job and the current `[ClusterView]`, runs `sbatch --test-only` and `diskusage_report` on each candidate and returns one cluster, or a failure listing why each candidate was skipped.
- **`GlobusTransfer`**. Thin wrapper around the Mac `globus` CLI via `CommandRunner`: resolve collections, start one transfer, poll, cancel, report success / failure / still running. It never talks SSH.
- **`ResubmitStore`**. Atomic JSON file at `~/.slurm-monitor/resubmit-moves.json` (a new `AppPaths` entry beside `debug-sessions.json`). Saves every move's identity, clusters, paths, Globus task id, job ids, and current step.
- **Jobs tab + Settings**. Badge, manual cancel, and the section in §5.1.

Turning `autoResubmitEnabled` off starts no new moves; in-flight moves continue until they finish, fail, or the user cancels them.

### 5.3 When a job is eligible

On a refresh, a job is eligible to start a **new** move when all of the following hold:

1. `autoResubmitEnabled` is true, the Globus CLI is present, and the Globus session is valid.
2. The source cluster is enabled and `.live`.
3. The job (or, for an array, **every** visible task of that array on the source cluster) is `JobState.pending`. If any task of the array is running, completing, or already ended, the array has started and must not move.
4. Waited long enough: `now - submitTime` is at least the chosen interval. Prefer `ActiveJob.submitTime`; if it is missing, fill it from `scontrol` `SubmitTime` during inspect. If submit time is still unknown, skip the job on this refresh **without** consuming the one-move token and **without** a failure notification.
5. The job is not already recorded in `ResubmitStore` as an original or as a copy (in any step, including `failed` and `cancelled`). That is the one-move rule: a copy is never considered for a further move.

Identity of "one job": `(sourceClusterID, masterJobID)`, where `masterJobID` is `ArrayJobId` when `scontrol` provides it, otherwise the job id with any `_<taskIndex>` suffix removed using the same rules as `EndedJob.arrayMasterID`.

Several eligible jobs may be in flight at once. The coordinator may inspect and pick targets concurrently; it must not interleave two moves that share a destination path in a way that starts two Globus tasks for the same destination tree at the same time (serialize those).

### 5.4 Inspect the job (`SlurmJobInspector`, `SbatchCommandBuilder`)

Reuse `SlurmJobInspector` (and the same `scontrol show job -o` / `sacct` metadata path) to read:

- canonical script path, `WorkDir`, and `editRoot` (the folder that will be transferred);
- `SubmitLine` / `Command` and the resource flags `SbatchCommandBuilder` already knows how to parse;
- array membership: `ArrayJobId`, the full index range, and any throttle (`ArrayTaskThrottle`, e.g. `0-99%10`).

The transferred tree is **`editRoot` in full**, including `.git` when it is present. There is no size cap and no default exclusion list in this version.

After reading the script, scan non-comment lines (including `#SBATCH` directives) for absolute path tokens that do not sit under `editRoot`. Also warn if `WorkDir` itself is outside `editRoot`. A warning posts a macOS notification and is stored on the move for the Jobs badge; it does **not** fail the move and does **not** send the failure email. Only the repository is copied; those outside paths will not appear on the destination.

**Storage roots and path mapping.** Before a target is chosen, classify the repository's logical path (the path the user sees, derived from `WorkDir`) against the source cluster's storage roots:

- the cluster's `$HOME` (for example `/home/leihan` on one cluster, `/home/l/leihan` on another);
- `/project/<group>` (for example `/project/def-xxx`), including the `~/projects/<group>` symlinks and the physical path behind them;
- the scratch directory (`$SCRATCH`, `~/scratch` or `/scratch/<user>`).

Each cluster's roots are discovered once over ssh (`echo $HOME`, and `readlink -f` on the scratch directory and on the user's own project groups from `id -Gn` and `~/projects/*`) and cached per cluster. `/project/*` is never listed: it holds every group on the cluster (17,935 directories on nibi). Project roots match across clusters by group name. When the same allocation has a different group name per cluster (`def-wangcs` on nibi, `aip-wangcs` on tamia), a **project group pairing** in Settings (a persisted list of `cluster → group` sets, empty by default) bridges it: for `/project/<g>` on cluster A the destination group is `<g>` itself if B has it, otherwise the group the pairing names for B if it exists there, otherwise B is skipped with "project group `<g>` not found on B (add a pairing in Settings)". Pairings work in both directions; `diskusage_report` is read for the destination group. Home and scratch never need pairing. The root with the longest matching prefix wins, so `~/projects/def-xxx/...` is project storage, not home. A path outside every known root is ineligible: the move fails with a notification and nothing is resubmitted (§5.9). Otherwise the destination path is the destination cluster's root of the same kind (same group for a project) plus the same relative remainder.

Paths in the `sbatch` submission that point inside the source root are rewritten the same way: `--chdir`/`WorkDir`, the script path, and `--output`/`--error`. Script contents are not rewritten; absolute paths in the script body that the mapping would change, or that sit outside the repository, still produce the warning above. Known limit: Slurm does not create a missing `--output`/`--error` directory, so a log directory outside the copied repository must already exist on the destination.

If inspect fails (no script, no `editRoot`, unusable `--wrap` submit, transport error), the move is marked `failed`, the original job is left alone, and §5.9 fires. The one-move token is consumed.

### 5.5 Choosing the target (`TargetPicker`)

Candidates are clusters that are enabled, `.live`, not the source cluster, and have a resolved Globus collection (the source must have one too).

**Size the source first**, on the source cluster via `ClusterTransport`: byte size and file count of `editRoot`. (Exact `du` / `find` spelling is the builder's, as long as both numbers are produced.)

For each candidate, independently:

1. **Path check.** If the destination path already exists, it is usable (Globus will sync into it). If it does not, the allocation root that must contain it (the existing prefix such as `/home/<user>`, `/scratch/<user>`, or `/project/<allocation>`) must exist and be writable; otherwise skip this cluster. Do not `mkdir` until this cluster has been selected.
2. **`diskusage_report`.** Parse the row for the filesystem that contains the destination path. Skip the cluster unless remaining space is at least the source size plus a small margin **and** remaining file count is at least the source file count plus a small margin. The margins are the builder's call, with defaults of 1 GiB and 1,000 files.
3. **`sbatch --test-only`.** Rebuild the job's real flags with `SbatchCommandBuilder` (account, partition, time, memory, GPUs / TRES, array range is not required for an estimate). The script will not yet exist on the destination, so the dry-run must not depend on it (typically `--test-only` plus the parsed flags plus `--wrap` of a trivial command). **Verify this invocation on a live cluster.** A rejection (unknown partition, account not valid on that cluster, requested GPUs unavailable, and so on) skips the cluster. If the command succeeds but the estimated start cannot be parsed, skip the cluster rather than guessing.

Rank remaining clusters by earliest estimated start, then by most remaining space on the relevant filesystem, then by cluster `name` ascending. Return the first.

If no cluster remains, the move is `failed`, the original job is left alone, and §5.9 fires.

### 5.6 Transfer (`GlobusTransfer`)

After a target is chosen, create the destination directory if needed (`mkdir -p` of the mapped `editRoot` on the destination via `ClusterTransport`), then start **one** Globus transfer:

- source collection + absolute `editRoot` → destination collection + the mapped path (§5.4);
- recursive, checksum sync;
- **no** delete-extra-files option;
- record the Globus task id in `ResubmitStore` **before** considering the transfer started.

Poll until Globus reports success, or until the task fails, is cancelled, or stalls (no progress for a builder-chosen stall window; default 30 minutes). Poll at least on every app refresh, and while any move is in `transferring` (or `cancellingLoser`, §5.8) run a short additional timer in `AppEnvironment`, analogous to `AutoDebugLoopMode.remotePoll10s`. The interval is the builder's call in the 15–60 second range.

On success, go to §5.7. On failure, stall, or missing CLI / expired session mid-transfer: leave the original job alone, do not `sbatch`, mark the move `failed`, and fire §5.9. Incomplete destination files are left in place (the next successful sync to that path is additive).

### 5.7 Submit on the destination

Only after Globus reports success. Via the destination `ClusterTransport`, run the rebuilt `sbatch --parsable` from the mapped `WorkDir` on the destination (§5.4; the script path and `--output`/`--error` are re-rooted too), with the same flags and the **full** array range and throttle. If `WorkDir` sits inside `editRoot`, it is part of the transferred tree. If it does not (already warned in §5.4), `sbatch` still uses its mapped path (unchanged when it is outside the source root), which may be missing on the destination — that is the warned limitation, not a reason to pick a different work directory. Capture the new job id (the array master for an array). Persist it before any later step. Both jobs are now queued; the move enters `racing`.

If `sbatch` is rejected or times out: leave the original job alone, mark the move `failed`, and fire §5.9. Do not invent a retry against a different cluster.

### 5.8 Race and cancel

On every subsequent reconcile, look up both jobs (and all visible array tasks) in the latest snapshots, using `scontrol` / `sacct` when the snapshot is not enough to decide.

A **side has started** when any of its tasks is not pending: `running`, `completing`, or any terminal state **other than** a cancellation the app itself just issued. A job that left the pending list and appears in `ended` has started, unless that ended state is our own `scancel`.

- If only one side has started, `scancel` the other side. For an array, cancel the **whole** array (`scancel` of the array master / `ArrayJobId`), not individual tasks.
- If both have started since the previous check (including the Mac-asleep window), keep the side with the earlier `startTime` and cancel the other. If `startTime` is missing or tied, keep the **original** and cancel the copy.
- The move is not `succeeded` until the losing `scancel` has been confirmed. If `scancel` fails, the step stays `cancellingLoser` and is retried every refresh (and on the short timer). §5.9 fires on the **first** failed `scancel` and again only if the error text changes; the Jobs badge keeps showing that the cancel is still being retried. This is the dangerous case: both copies would otherwise burn allocation.

Do not `scancel` the original at any earlier step.

### 5.9 Failures, notifications, and email

These events are failed steps: inspect error, no eligible target, Globus failure / stall / cancelled-by-error, `sbatch` rejection, and a failed `scancel` in §5.8. User-initiated cancel (§5.11) is **not** a failed step.

On every failed step:

1. Leave the original job queued if it still is (except that §5.8 keeps retrying the losing `scancel`).
2. Mark the move `failed` (for `scancel` failures, stay on `cancellingLoser` and keep retrying; do not mark `failed` until the loser is confirmed cancelled, or not at all if retries eventually succeed).
3. Consume the one-move token (no automatic retry on a third cluster; `scancel` retries in §5.8 are the one exception, and they target the losing job only).
4. Always post a macOS notification naming the job (name and id), the source cluster, the destination if already chosen, the step, and the error. For a stuck `scancel`, post that notification once on the first failure and again only when the error text changes.
5. If `emailResubmitFailuresEnabled` is on and `notificationEmail` is non-empty, send one email through `SMTPMailer` / `SummaryMailer.send(to:settings:subject:body:)` with the same facts (likewise once per distinct `scancel` error). If SMTP is not configured or the send fails, record that on the move; do not block other failure handling. The already-posted macOS notification still stands.

Do not email warnings about outside-repo paths, and do not email a successful race.

### 5.10 Persistence and restart

`ResubmitStore` writes atomically after every step change. A record includes: identity key, source and destination cluster ids, `editRoot` and `WorkDir`, the path mapping chosen for the destination, script path, array range if any, Globus task id, original and copy job ids, current step, last error, the outside-path warning if any, and timestamps.

On load:

- `transferring` with a task id: poll that same task; never start a second transfer.
- `transferring` with no task id: the start did not land; the next pass may start exactly one transfer.
- `submitting` with no copy job id: run `sbatch` once; if a later crash happens after Slurm accepted the job but before the id was saved, the builder must detect the already-submitted copy (query recent `sbatch` jobs by name / script / submit time on the destination) and attach it rather than submitting twice. The exact probe is left to the builder, but double submit is an anti-goal.
- `racing` / `cancellingLoser`: resume §5.8.
- `failed`, `succeeded`, `cancelled`: terminal; kept for the Jobs badge / history. Retention (count and age) is the builder's call, with defaults matching `DebugSessionStore` (30 terminal records, 14 days).

### 5.11 Jobs tab and manual cancel

On `JobsTab` rows for either side of a non-terminal move (and on recently terminal ones still retained):

- A badge links the pair: the other cluster's name, the other job id, and the current step (transferring, queued on both, cancelling the loser, failed, and so on).
- **Cancel move** is available while the copy has not started: during inspect / pick / transfer, or while both sides are still pending. It cancels an in-flight Globus task if one exists, does not `sbatch` if that has not happened, and if the copy is already queued and still pending, `scancel`s **only the copy**. The original is left queued. The move is marked `cancelled` (no failure email). The one-move token is consumed, so the original will not be auto-moved again. The button is hidden once a side has started; §5.8 owns that state.

Exact copy, SF Symbols, and styling are left to the builder.

### 5.12 Hook-up in `AppEnvironment`

Construct `ResubmitCoordinator` beside `AutoDebugCoordinator`, with its store file under `AppPaths`. Call `reconcile` from the same places auto-debug is reconciled today (bootstrap, settings changes that affect this feature, and after refresh). Start or stop the short poll timer from the coordinator's "has in-flight transfer or leftover `scancel`" flag.

## 6. Testing

Parsing tests *(no clusters; captured sample output)*
- `sbatch --test-only`: a successful estimated start, and a rejection.
- `diskusage_report`: free space and free file count for home / scratch / project rows, including a case that has space but not file-count room.
- `globus transfer` start output and `globus task show` status (success, failure, still active), using fixtures shaped like the verified CLI.
- `scontrol` array representation: index range and throttle (`0-99%10` and similar).

Step-by-step tests *(FakeTransport, FakeRunner, MutableClock)*
- The happy path: pending past the interval → pick the earliest start that passes quota → Globus success → `sbatch` → one side starts → the other is cancelled.
- Each failed step in §5.9: assert a notification always goes out, and an email goes out only when the checkbox is on and `notificationEmail` is set; no email when the box is off or the address is empty.
- Both sides started between refreshes: earlier `startTime` wins; tied / missing `startTime` keeps the original.
- Array jobs: the full range is submitted; any started task on one side cancels the whole other array.
- Restart in the middle of a transfer: the same Globus task is polled; no second transfer and no second `sbatch`.
- Manual cancel during transfer and during the both-pending race; the original stays.
- `scancel` failure is retried on the next reconcile and notifies.
- A copy is never selected as the source of a new move.
- Outside-repo path warning notifies and does not fail the move.
- Path mapping: `/home/leihan` → `/home/l/leihan`, `/project/<group>` and scratch cases, aliases (physical and `~/projects/<group>` paths), outside-root rejection, a group missing on the destination, and the rewritten `sbatch` submission.

Settings tests
- New fields load and save through `AppSettings`.
- Settings JSON saved by the current production version (no resubmit keys) still loads, defaulting to off, 24h, and email-checkbox off. Extend the existing older-version test in `ClusterStoreTests` (or an adjacent test in the same file).

What tests cannot cover
- A real Globus transfer and a real `sbatch` on Alliance cannot run in CI. The spec ends with this manual checklist, run once on a small test repo and a cheap job:
  1. Confirm `globus login` from Settings and a resolved collection for two live clusters.
  2. Enable the feature. Use the test-only short-interval hook (launch argument or environment variable, **not** a shipped Settings option) so the wait is seconds, not 12 hours.
  3. Submit a cheap pending job whose repo is small and whose script uses only paths under the repo. Confirm the folder appears at the mapped path on the target (same remainder under the target's home, project or scratch root), the copy is queued with the same flags, and `scancel` of the loser fires when one starts.
  4. Repeat with an array of two tasks, and once with a script that references an outside path (warning only).
  5. Force a failure (Globus signed out, or a destination with no matching path) and confirm the notification, the optional email, and that the original job is still pending.

## 7. Left to the builder

- Exact module / file names inside `Sources/SlurmMonitorCore/Resubmit/` and the Jobs-tab badge styling.
- Exact `du` / `find`, `mkdir -p`, `diskusage_report`, `sbatch --test-only --wrap`, and `globus` argv, after verifying them against Alliance and the installed CLI. Collection UUIDs belong in a runtime mapping the builder fills from Alliance's published list, not as invented constants in this spec.
- Quota margins (defaults: 1 GiB and 1,000 files), Globus stall window (default: 30 minutes), short poll interval (15–60 s), and terminal-record retention (defaults: 30 records / 14 days).
- The post-crash probe that attaches an already-accepted destination job when the copy id was not yet saved.
- Whether failure notifications reuse `AutoDebugNotification` or a sibling payload type in `UserNotificationPresenter`.
- The precise spellings of the test-only short-interval hook used in §6.
