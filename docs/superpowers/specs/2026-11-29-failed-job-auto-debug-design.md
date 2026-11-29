# Failed-Job Auto-Debug & Resubmission (Design)

Date: 2026-11-29 · Branch: `feat/failed-job-postprocessing` · Status: draft for approval

## 1. Intent

When monitored Slurm jobs fail due to bugs in user code or batch scripts, **Slurm Monitor** detects the failure, alerts the user with a 3-minute choice prompt (**Codex** or **Grok Build**), invokes the chosen coding agent directly on the cluster server to inspect logs and fix the bug, sends an email summary via local `himalaya` (configured in the author's setup for `leihan.chen@torontomu.ca`), and automatically resubmits the failed jobs via `sbatch`.

**Why:** Parameter sweeps and job arrays frequently fail together from a single bug. Opening SSH sessions manually across Alliance/SciNet clusters to read `slurm-*.out`, patch scripts, and resubmit arrays is tedious. Grouping failed jobs by **`(cluster, canonicalJobScript)`** gives every batch sharing the same script **one** agent debugging session on the server, eliminating duplicate work and concurrent file edits.

## 2. Goals / Non-goals / Anti-goals

Goals *(features and guarantees)*
- Group newly failed jobs by `(clusterID, canonicalJobScriptPath)` so all failed tasks sharing a script own a single debug session *(User decision)*.
- Notify the user when a monitored script fails and show UI actions to start with **Codex** or **Grok Build** (plus **Skip**); if there is no user response within **3 minutes**, automatically start with the default agent (**Codex**) *(User decision; `[Skip]` button is Builder's call)*.
- Execute coding agents exclusively on the remote cluster login node in the job's working directory and script/repo root, never on macOS *(User decision)*.
- Verify agent binary availability, authentication, and runtime prerequisites on the server before starting; if unavailable, fail immediately and show an in-app error prompt (`"Coding agent unavailable on <cluster>"`) with setup/login instructions *(User decision)*.
- Cap automatic fix-and-resubmit cycles per script (default **2 rounds**), reusing the persistent agent `session_id` across rounds *(User decision)*.
- Email the debug summary from the macOS app via the local `himalaya` CLI (`Option A`) to the user's configured recipient address *(User decision)*.
- Preserve the v0.0.0 SSH architecture: reuse live `SharedSSHTransport` (`BatchMode=yes`, `ControlMaster=no`) cleanly without killing Terminal connections, running `scancel` silently on user jobs, or triggering background Duo MFA pushes.

Non-goals (this version) *(explicitly relaxing v0.0.0's "read-only panel" rule for opt-in auto-debug & `sbatch` resubmission — User decision)*
- Running `codex` or `grok` locally on macOS (local machine lacks the cluster working tree and data files).
- ACP (`stdio` JSON-RPC) over SSH (Codex does not bundle ACP without extra Node tooling, and interactive pipes break when the laptop sleeps).
- Auto-fixing `CANCELLED`, `TIMEOUT`, `OUT_OF_MEMORY`, or cluster hardware `NODE_FAIL` / `BOOT_FAIL` terminations (these require resource/policy adjustments rather than code patches; manual `Debug…` remains available for `TIMEOUT` and `OUT_OF_MEMORY` — *Builder's call*).
- Interactive mid-turn chat inside the Slurm Monitor UI (only trigger, agent selection, status monitoring, cancel/retry/revert, and summary display).
- Built-in Swift SMTP client or Keychain password UI (`himalaya` handles SMTP transport and auth).

Anti-goals *(failure even if technically functional)*
- Running GPU training, `torchrun`, `srun`, or heavy CPU workloads on cluster login nodes during debugging.
- Unbounded fix → fail → fix → resubmit loops burning cluster allocation.
- Two concurrent agent sessions modifying the same job script, working directory, or repository simultaneously.
- Auto-triggering 3-minute debug timers on historical failures already sitting in 7-day `sacct` history at app launch or when enabling the feature.
- Leaving half-finished or broken edits on disk after `unfixable`, timeout, `[Cancel]`, or `sbatch` failure *(Builder's call: auto-rollback from backup while preserving `attempted.patch`)*.
- Triggering unprompted Duo/SSH login prompts while a cluster connection is stale.
- Committing personal email addresses, API keys, or credentials into git defaults.

## 3. Constraints and verified facts

### Cluster login-node constraints (Alliance / Digital Research Alliance & SciNet)
- Compute nodes on several clusters (notably Trillium / SciNet and compute partitions elsewhere) lack outbound internet access; **login nodes** have outbound HTTPS (required for OpenAI/xAI agent API calls), shared filesystem access to `WorkDir` and Slurm logs, and `sbatch`.
- Login nodes strictly prohibit sustained CPU/GPU computation. Remote agent prompts must confine local verification to static inspection and lightweight syntax/compile checks, relying on `sbatch` resubmission for full execution.
- Some HPC Linux login nodes restrict unprivileged user namespaces or Landlock, which can affect sandboxed subshells under Codex.

### Verified remote agent CLIs (inspected against local `codex` & `grok 1.0.92`)

| Agent | Preflight Check (via `bash -l`) | Headless Invocation & Resume | Output Format & Structured Result | Remediation Shown on `agentUnavailable` |
|---|---|---|---|---|
| **Codex** (`codex`) | `command -v codex` and (`codex login status` exits `0` OR `OPENAI_API_KEY` / `CODEX_API_KEY` non-empty); also probes `codex sandbox -c 'sandbox_mode="workspace-write"' -C "$WORKDIR" /bin/true` *(Builder's call)* | **Round 1:** `codex exec -C "$WORKDIR" --add-dir "$EDIT_ROOT" --skip-git-repo-check -s workspace-write -c 'approval_policy="never"' --json --output-schema "$SCHEMA_FILE" -o "$RESULT_FILE" - < "$PROMPT"`<br>**Round 2+:** `codex exec resume "$THREAD_ID" --skip-git-repo-check -c 'sandbox_mode="workspace-write"' -c "writable_roots=[\"$WORKDIR\",\"$EDIT_ROOT\"]" -c 'approval_policy="never"' --json --output-schema "$SCHEMA_FILE" -o "$RESULT_FILE" - < "$PROMPT"` | Captures `thread_id` from `--json` JSONL stream (`thread.started`); reads verdict JSON matching `$SCHEMA_FILE` from `$RESULT_FILE` | Login: `codex login --device-auth` or set `OPENAI_API_KEY`. If cluster kernel blocks Codex's `workspace-write` sandbox: suggest `[Switch to Grok Build]` or opt-in Settings toggle `Allow unsandboxed Codex on restricted clusters` (`danger-full-access`) *(Builder's call)* |
| **Grok Build** (`grok`) | `command -v grok`, credentials present (`[ -s ~/.grok/auth.json ] \|\| [ -n "${XAI_API_KEY:-}" ]`), and `grok models` exits `0` (verified to print `"You are logged in..."` non-interactively; do **not** use `grok usage --json`, which fails outside interactive sessions) | **Round 1 & Round 2+ (idempotent via `-s`):** `grok -p --cwd "$WORKDIR" --add-dir "$EDIT_ROOT" -s "smon-$SESSION_UUID" --permission-mode acceptEdits --always-approve --no-plan --output-format json --json-schema "$SCHEMA_INLINE_JSON" --prompt-file "$PROMPT"` | `--json-schema` takes an **inline JSON schema string** and implies `--output-format json`; CLI prints `{"text": "<JSON string matching schema>", "stopReason": "...", "sessionId": "...", "requestId": "..."}`. Runner unwraps `.text` and parses the structured verdict JSON | Install: `curl -fsSL https://x.ai/cli/install.sh \| bash`; Login: `grok login --device-auth` or export `XAI_API_KEY="xai-..."` |

### Verified local email CLI (`himalaya` on macOS)
- `/opt/homebrew/bin/himalaya` is installed locally with a default configured `"personal"` (`IMAP, SMTP`) account.
- App searches `/opt/homebrew/bin/himalaya`, `/usr/local/bin/himalaya`, `~/.cargo/bin/himalaya`, and `PATH` *(Builder's call)*.
- `himalaya template write [-a <account>] -H "To:<recipient>" -H "Subject:<subject>" "<sanitizedBody>"` piped into `himalaya template send [-a <account>]` compiles and sends MIME mail cleanly using the user's configured SMTP account. Leading `<#` sequences in plain-text bodies are escaped (`< #`) so `himalaya`'s MML parser never misinterprets log snippets as MIME directives *(Builder's call)*.

## 4. Approaches considered

| | Approach | Trade-off | Outcome |
|---|---|---|---|
| 1 | **Detached server runner (`nohup`) + native headless CLIs (`codex exec` / `grok -p`)** | Small state folder (`~/.slurm-monitor-agent/`) on cluster; **zero extra dependencies beyond `codex`/`grok`**; survives Mac sleep, lid close, and Wi-Fi drops once started; server locks guarantee single session per script & edit tree | **Chosen** |
| 2 | Foreground SSH stream + native headless CLIs | Simplest code (no server state files), but a laptop sleep or SSH blip mid-run kills the agent mid-edit before `sbatch` runs | Rejected |
| 3 | ACP / JSON-RPC over SSH `stdio` (`grok agent stdio` + `codex-acp` / `app-server`) | Supports live interactive tool approvals, but Codex has no native `acp` subcommand (requires Node.js + `@zed-industries/codex-acp` on every cluster) and still breaks on SSH disconnect | Rejected |

## 5. Design

### 5.1 Failure detection & Slurm metadata (`SlurmModels`, `SlurmQuery`, `SlurmJobInspector`)

Routine 5-minute polling (`SlurmQuery.remoteScript`) remains single-round-trip and lightweight. On-demand metadata inspection runs **only** when new failed jobs appear or the user clicks `Debug…` manually.

- **Preserve raw Slurm state *(Builder's call)*:** `EndedJob` adds `public var rawState: String? = nil` (populated from `sacct` field 2 during parsing without adding new `sacct` columns, and `decodeIfPresent` for backward compatibility with cached v0.0.0 snapshots).
- **Bug-failure eligibility filter *(Builder's call)*:** Automatic triggers fire only when a newly ended job has raw first state token `"FAILED"` (specifically excluding `"NODE_FAIL"` and `"BOOT_FAIL"` hardware failures, plus `TIMEOUT`, `OUT_OF_MEMORY`, `CANCELLED`, `COMPLETED`) and non-zero exit status (`exitCode != "0:0"` when exit code is populated). If legacy cache has `rawState == nil`, fall back to `state == .failed`.
- **Baseline seeding *(Builder's call)*:** On app launch (from cached snapshots) and whenever `autoDebugEnabled` transitions from `false` → `true` (or on a cluster's first snapshot), record existing ended job IDs in `seenEndedJobIDs[clusterID]` without triggering countdowns. Users can still manually trigger `Debug…` from the UI on recent failed jobs.
- **On-demand `SlurmJobInspector` query *(Builder's call)*:** When newly failed eligible job IDs appear (or manual Debug is clicked), run one `BatchMode=yes` script over `SharedSSHTransport` (timeout 20s) for those IDs:
  1. `scontrol show job -o <id>` (extracts `WorkDir=`, `Command=`, `StdOut=`, `StdErr=`, `SubmitTime=`, `StartTime=` while cached by `slurmctld`).
  2. `sacct -j <csvIDs> -X -n -P -o JobID,Submit,Start,WorkDir` (historical timestamps + fallback `WorkDir`).
  3. `sacct -j <csvIDs> -X -n -P -o JobID,SubmitLine` (parsed by splitting **only on the first `|`** so pipes inside arguments never break parsing).
  4. Resolve canonical script path and edit root on the cluster in `WorkDir`: parse `SubmitLine` (ignoring `sbatch` options/flags and their values) to find the script file argument, then normalize with `realpath -m` (or Python `os.path.realpath` fallback). Determine `EDIT_ROOT = git -C "$SCRIPT_DIR" rev-parse --show-toplevel 2>/dev/null || echo "$SCRIPT_DIR"` so runs submitted from `$SCRATCH` using scripts/code under `/project/...` include the repo/script folder in `--add-dir`, backup, and locking *(Builder's call)*. If submitted with `--wrap` or stdin (`Command=(null)` or no file on disk), mark ineligible with reason `"Inline --wrap or stdin job has no editable script file"` instead of launching an agent.
  5. Resolve log files: prefer `scontrol` `StdErr` / `StdOut`; otherwise parse `#SBATCH -e/--error` and `#SBATCH -o/--output` directives from the script (expanding `%j`, `%A`, `%a`, `%x`, `%u`), falling back to `$WorkDir/slurm-<jobID>.out` (or `$WorkDir/slurm-<arrayMasterID>_<taskID>.out` for array tasks). Capture up to the last **200 lines / 32 KB** per distinct log file.

### 5.2 Resubmission rules & Array coalescing *(Builder's call)*

- **Standard jobs (`12345`):** Re-run the task's `SubmitLine` inside its original `WorkDir` (stripping any stale `-d` / `--dependency=...` or `-H` / `--hold` flags so a fixed rerun isn't stuck behind a failed dependency or held indefinitely; if `SubmitLine` is missing from `sacct`, fall back to `sbatch <canonicalScriptPath>`).
- **Job arrays (`12345_3`, `12345_7`, `12345_12`):** Group failed tasks sharing the same `arrayMasterID` and `SubmitLine`, replace any `-a` / `--array` argument with `--array=3,7,12`, and issue **one** `sbatch` call for only the failed indices rather than re-submitting the entire array.
- **Distinct CLI sweeps:** If multiple tasks share one script path with *different* trailing script arguments (e.g., `--seed 1` vs `--seed 2`), one debug session fixes the script/codebase once, then submits one `sbatch` command per distinct command line.
- **Blast-radius cap:** Cap automatic resubmission at **50 tasks per round** (`maxResubmitsPerRound = 50`). If >50 tasks attached to a round, pause *after* fixing the code and wait for explicit user confirmation (`[Approve Resubmit (<N> tasks)]`) before calling `sbatch`.

### 5.3 Session ownership, state machine, timer & lineage (`AutoDebugCoordinator`)

- **Primary session ownership *(User decision)*:** One active/open session per **`SessionKey(clusterID, canonicalScriptPath)`**.
  - Once a session reaches terminal resolution (resubmitted job completes `COMPLETED`, user clicks `Dismiss`, or user clears history), a future failure on that script opens a fresh Round 1 session *(Builder's call)*.
- **Directory locks *(Builder's call)*:** Before running the coding agent on the server, acquire atomic `mkdir` locks (with active-PID stale recovery) under `~/.slurm-monitor-agent/workdir-locks/` for both `EDIT_ROOT` and `WorkDir` (when distinct), acquired in sorted hash order so two different scripts sharing a repo serialize cleanly without deadlocking.

```
[New FAILED job(s)]
       │
       ├──(matches active session's pre-fix / skipped submission)──▶ attach (or suppress if skipped/stopped)
       │                                                            (if already fixed: direct sbatch resubmit)
       ▼ (new script or post-fix Round 1 failure)
┌──────────────────────────────────┐
│ awaitingUserChoice (180s timer)  │ ◀── user clicks [Codex] / [Grok] OR 3m expires -> Codex
└──────────────────────────────────┘
       │
       ▼
┌──────────────────────────────────┐   missing/unauth   ┌───────────────────────────────┐
│ preflightChecking (BatchMode SSH)│───────────────────▶│ agentUnavailable              │
└──────────────────────────────────┘   (no auto-fix!)   │ [Switch Agent][Retry][Skip]   │
       │ ok                                             └───────────────────────────────┘
       ▼
┌──────────────────────────────────┐   verdict=fixed    ┌───────────────────────────────┐
│ debugging (detached runner, 10s  │───────────────────▶│ fixed -> server sbatch ->     │
│ status.json poll while awake)    │   & tasks <= 50    │ Himalaya email -> watching... │
└──────────────────────────────────┘                    └───────────────────────────────┘
       │ unfixable / timeout / cancel / sbatch error / round >= maxRounds (2)
       ▼
┌──────────────────────────────────┐
│ (auto-rollback tree + save patch)│ ──▶ needsHumanAttention -> Himalaya email (no resubmit)
└──────────────────────────────────┘
```

Key behavioral rules:
1. **3-minute choice timer (`awaitingUserChoice`):** Fires a macOS notification immediately and pins a prompt card in `Overview`. Additional failed tasks using the same script attach silently to `attachedTasks` without resetting the 180-second deadline.
   - If the app quits and relaunches before the deadline, elapsed time is preserved from persisted `choiceDeadline`.
   - If the 180s timer expires while the cluster is **not `.live`** (stale/needs login), transition to `waitingForClusterLogin` instead of firing an unattended Duo push *(Builder's call)*; notify the user, and proceed directly to `preflightChecking` with the chosen/default agent as soon as the cluster becomes `.live`.
2. **Preflight failure (`agentUnavailable`):** Per user requirement, if `codex` or `grok` is missing, not authenticated, or (for Codex) blocked by cluster kernel sandbox restrictions, return an immediate error and display which check failed plus the install/login command. Do **not** silently fall back to the other agent — offer `[Switch to <other agent>]`, `[Retry Preflight]`, and `[Skip]`.
3. **Completion & email ordering *(Builder's call)*:**
   - Inside the detached runner on the server, as soon as the agent outputs `"verdict": "fixed"` (and queued tasks ≤ 50), the runner validates `scriptModified` and immediately runs `sbatch` on the server, recording the new Slurm job IDs in `status.json`. If `sbatch` itself fails, rollback edits to backup and fail the round without submitting broken jobs. This guarantees resubmission finishes even if the MacBook is asleep!
   - When the Mac app observes `status.json == fixed` (within ≤10s active polling when live, or on wake), it submits any late-arriving pre-fix `attachedTasks` that failed while the runner was mid-flight, sends **one** `himalaya` summary email (including the new Slurm job IDs, root cause, and diff summary), and moves the session to `watchingResubmitted`.
4. **Lineage & Round 2 vs Pre-Fix Failures *(Builder's call — accounts for Slurm `.sbatch` spooling)*:**
   - Because Slurm spools the `.sbatch` file at `submitTime` (while imported source/Python files load at `startTime`), `runner.sh` records `scriptModified: Bool` (`! cmp -s backupScript canonicalScriptPath`) in `status.json`, and the coordinator records `resubmittedJobIDs` (including `newMasterID_*` array prefixes) and `fixCompletedAt`.
   - A newly failed job of `(clusterID, canonicalScriptPath)` counts as **post-fix** (advancing to Round 2 or `needsHumanAttention`) **if and only if**:
     1. Its `jobID` (or `arrayMasterID`) is in `session.resubmittedJobIDs`, **OR**
     2. Its `submitTime >= fixCompletedAt`, **OR**
     3. (`!session.scriptModified` AND `startTime != nil` AND `startTime >= fixCompletedAt`).
   - Otherwise it ran pre-fix code / pre-fix spooled script and is treated as a **pre-fix sibling failure** — attached and resubmitted directly with the already-fixed script without burning a debug round (and without silently running `scancel` on user jobs).
5. **Suppression scope of `[Skip]` and `needsHumanAttention` *(Builder's call)*:**
   - Clicking `[Skip]` or entering `needsHumanAttention` records `suppressedBeforeSubmitTime = max(clusterNow, maxAttachedSubmitTime)` and `suppressedArrayMasterIDs` on the session in `debug-sessions.json`.
   - Later failures matching `suppressedArrayMasterIDs` or `submitTime <= suppressedBeforeSubmitTime` are suppressed silently (incrementing a suppressed counter on that session) so remaining tasks of a skipped array/sweep do not re-trigger Round 1 on the next poll.
   - A genuinely new submission (`submitTime > suppressedBeforeSubmitTime` and a new job/array ID) archives any prior un-dismissed `skipped` or `needsHumanAttention` session to history and starts a fresh Round 1 session.

### 5.4 Detached server runner & safety guardrails (`RemoteDebugRunner`)

- **Cluster state directory:** `~/.slurm-monitor-agent/` (`chmod 700`).
  - `sessions/<scriptHash>/session.json` — canonical script path, `WorkDir`, `EDIT_ROOT`, `agent`, `agentSessionID`, current round.
  - `sessions/<scriptHash>/round-<N>/` containing:
    - `backup/` — `script.orig` (canonical script copy), `pre-manifest.txt` (file list), `pre-tree.tar.gz` (backup archive of tracked/untracked code/config files `< 20 MB` each / `< 100 MB` total, excluding heavy artifacts `*.pt`, `*.pth`, `*.ckpt`, `*.safetensors`, `*.bin`, `*.h5`, `*.parquet`, `*.npy`, `*.npz`, `*.tar*`, `*.zip`, `slurm-*.out`), plus `git-status.txt` and `git-diff.patch` when inside git.
    - `prompt.txt`, `schema.json`, `tasks.tsv` (`jobID\tworkDir\tsubmitLine` lines).
    - `runner.sh`, `runner.pid`, `runner.log`, `agent-events.jsonl`, `agent-result.json`, `diff.stat`, `attempted.patch` / `diff.patch`, and `status.json` (`state`, `verdict`, `scriptModified`, `resubmittedJobIDs`, `error`, etc.).
- **Detached execution:** Launched over `SharedSSHTransport` (`BatchMode=yes`, 15s launch call) via `nohup bash "$ROUND_DIR/runner.sh" >/dev/null 2>&1 </dev/null & echo $!`. Active sessions are polled every **10 seconds** (reading `status.json` + last few progress lines via one small `BatchMode=yes` command) while the cluster is `.live`, and stop polling automatically when no sessions are active *(Builder's call)*.
- **Deterministic auto-rollback on failed/cancelled rounds *(Builder's call)*:** Whenever a round exits due to `"verdict": "unfixable"`, 15-minute timeout, user `[Cancel]` (`SIGTERM` to `runner.pid` process group), non-zero agent crash, or `sbatch` rejection, `runner.sh` (`trap` handler) captures any agent edits into `round-<N>/attempted.patch` and restores `EDIT_ROOT` and the canonical script cleanly from `backup/` (removing newly created untracked files absent from `pre-manifest.txt`) before releasing locks. Completed `"fixed"` rounds leave edits live and expose a manual `[Revert Fix]` button in `DebugTab`.
- **Runtime bounds & prompt boundaries:**
  - Hard 15-minute execution timeout (`timeout -k 10 900s` or Perl `alarm` fallback) + lock cleanup `trap`.
  - Prompt context: canonical script path + contents, `WorkDir`, `EDIT_ROOT`, failed job ID(s), exit code(s), original `SubmitLine`, log tails, and pre-existing Round 1 summary on Round 2.
  - Hard rules in prompt: **never** launch training/compute jobs (`python train.py`, `torchrun`, `srun`), **never** run `sbatch`/`scancel` directly (the runner handles resubmission), **never** run `git reset --hard` / `git clean -fd` / `git push`, keep edits inside `WorkDir` / `EDIT_ROOT`, and perform only lightweight static checks (`bash -n`, `python3 -m py_compile`, or <10s unit checks).

### 5.5 Email summary delivery via local `himalaya` (`HimalayaMailer`)

- **`AppSettings` additions** (all decoded with `decodeIfPresent` + defaults so v0.0.0 settings load unchanged):
  - `autoDebugEnabled: Bool = false`
  - `defaultCodingAgent: CodingAgentKind = .codex` (`.codex` / `.grokBuild`)
  - `autoStartDelaySeconds: Int = 180`
  - `maxAutoDebugRounds: Int = 2`
  - `allowUnsandboxedCodex: Bool = false` *(Builder's call: off by default; opt-in only if cluster kernel blocks Codex's `workspace-write` sandbox)*
  - `notificationEmail: String = ""` *(user sets e.g. `leihan.chen@torontomu.ca` in Settings; empty disables sending while keeping all summaries in UI)*
  - `himalayaAccount: String = ""` *(empty uses `himalaya`'s default account)*
- **Execution (`HimalayaMailer`):** 20s timeout running `himalaya template write` → `himalaya template send` via `CommandRunner`. Non-blocking on `sbatch`; email state (`pending`, `sent(Date)`, `failed(String)`, `skippedNoEmail`) persists on the session card with `[Resend Email]` on failure.
- **Email body contents:** Cluster name, script path, failed job IDs + exit codes, agent + round (`Codex · Round 1/2`), verdict, concise root-cause summary, modified files + `git diff --stat`, new resubmitted Slurm job ID(s) (or failure/human-attention notice), and timestamp.

### 5.6 Notifications, UI & persistence

- **Persistence *(Builder's call)*:** Store debug session state, attached tasks, pre-edit summary info, new job IDs, suppression timestamps, and email delivery state in `~/.slurm-monitor/debug-sessions.json` so open timers and session history survive app restarts (and prune old dismissed/completed entries beyond 30 entries / 14 days).
- **macOS Notifications (`UNUserNotificationCenter`):** Guarded with `Bundle.main.bundleURL.pathExtension == "app"` *(Builder's call)* so unit tests and `swift run` never crash on missing bundle identifiers. Requests permission when `autoDebugEnabled` is turned on.
- **UI updates (Zest style, matching v0.0.0):**
  - **Tabs (`PanelView`):** `Overview | Jobs | Debug | Clusters` with an attention badge on `Debug` when sessions await choice, failed preflight, or are actively running *(Builder's call)*. Keep `JobsTab` strictly active + pending jobs as in v0.0.0 *(Builder's call)*.
  - **`OverviewTab` alert banner:** Pinned at the top when any session needs action (`awaitingUserChoice` with live `mm:ss` countdown + `[Fix with Codex (Default)]` / `[Fix with Grok Build]` / `[Skip]`; `agentUnavailable` with error + `[Switch Agent]` / `[Retry]`; or active `debugging` indicator). Also add a subtle manual `Debug…` trigger on ended failed jobs in `Recently ended`.
  - **`DebugTab`:**
    - Active & recent debug sessions expandable cards showing attached job IDs, script path, round progress, latest progress/summary, modified files / diff, `[Revert Fix]` (for completed fixes), resubmitted job IDs, email status, and action controls (`Fix with Codex`, `Fix with Grok`, `Cancel`, `Retry`, `Approve Resubmit`, `Resend Email`, `Dismiss`).
    - Collapsible **Recent ended failures (7d)** section *(Builder's call)* listing ended `FAILED`, `TIMEOUT`, and `OUT_OF_MEMORY` jobs across clusters with a manual `Debug…` button (works even when `autoDebugEnabled` is `false`; prompts immediately for `Codex` vs `Grok Build` without starting a 3-minute auto-run timer).
  - **`SettingsView`:** New `Auto-Debug` section with:
    - Toggle: `Auto-debug failed jobs`
    - Picker: `Default agent` (`Codex` / `Grok Build`)
    - Stepper: `Choice timeout` (`1–10 min`, default `3 min`)
    - Stepper: `Max rounds` (`1–3`, default `2`)
    - Toggle: `Allow unsandboxed Codex on restricted clusters` *(off by default)*
    - TextField: `Notification email` + optional `Himalaya account` + `[Send Test Email]` button + `himalaya` availability indicator.

## 6. Left to the builder

- Exact module/file organization inside `SlurmMonitorCore` and `SlurmMonitorApp`.
- Exact shell-quoting helpers (`sbatch` flag parser for extracting script path & stripping `--array`/`--dependency`/`--hold`, JSON/JSONL parsing in Swift, and runner script template generation).
- Exact copy, SF Symbols, and dark/light styling inside `DebugTab` and alert cards.
- Unit & integration test suite using `MockCommandRunner` / fake `ClusterTransport` covering: `sacct`/`scontrol` metadata parsing (including pipes in `SubmitLine` and `--wrap` rejection), array index coalescing, baseline seeding, 180s auto-start timeout & offline deferral, preflight error surfacing, Round 1/2 Slurm-spooling lineage vs pre-fix attachment, server runner script generation & rollback, `[Skip]` suppression, and `himalaya` mailer argument/MML escaping.
