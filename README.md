<p align="center">
  <img src="docs/images/app-icon.png" width="128" alt="Slurm Monitor icon">
</p>

<h1 align="center">Slurm Monitor</h1>

<p align="center">
  A macOS menu-bar app that shows your Slurm jobs across all your
  Compute Canada / Digital Research Alliance clusters in one floating panel.
</p>

---

## Why

Checking jobs normally means SSH-ing into each cluster and running `sq`. On Alliance clusters every SSH login requires **MFA (Duo/YubiKey)**, and connections drop when your Mac sleeps or changes network, so you approve Duo over and over.

Slurm Monitor logs in **once per cluster**, keeps that authenticated SSH connection alive as long as possible, and reuses it for every refresh. When a connection does drop, the panel keeps showing your last known jobs (marked stale) and waits for you to click **Log in**. It never fires a Duo push on its own.

## Features

- **Menu-bar summary:** `▶ 5  ⏸ 3` (running / pending across all clusters), with an orange dot when some data is stale.
- **Floating panel** (Zest-style), resizable from the bottom-right grip:
  - **Overview:** totals and GPUs in use, *Ending soon*, *Waiting* (reason + estimated start), *Recently ended (last 3)* with final state, and a cluster status grid.
  - **Jobs:** every queued/running job grouped by cluster, with time bars, resources and expandable details.
  - **Debug:** failed-job debugging sessions (Codex or Grok Build on the cluster), live runner stage progress, root-cause summaries, unified diffs, one-click **Revert Fix**, collapsible **History**, and **Recent ended failures (7d)** with manual **Debug…**.
  - **Clusters:** connection status, error hints, **Log in**, edit/remove, add cluster.
- **Read-only by default:** monitoring never cancels, holds, or modifies jobs unless you explicitly click **Debug…** or enable **Automatic debugging**.
- **One shared connection per cluster:** reuses your existing `ControlMaster` sockets if you have them, so a login in Terminal or in the app saves a login in the other.
- **Keep-alive:** SSH keep-alives every 30 s, a background refresh every 5 min, and an optional *Stay awake while plugged in* mode.
- **Built-in Alliance presets:** nibi, fir, narval, rorqual, trillium, trillium-gpu, tamia, killarney. Any other Slurm cluster reachable over SSH works too.
- **Safe with your SSH setup:** never writes `~/.ssh/config`, never closes connections you are using, never stores passwords, passphrases or MFA codes.

## Requirements

- macOS 14 (Sonoma) or later, Apple Silicon or Intel
- An Alliance (CCDB) account with MFA set up
- For Trillium / Trillium-GPU: an SSH key uploaded to CCDB (password login is disabled there) and Trillium access requested in CCDB

## Install

### Option A: download a release

1. Open the repository's **Releases** page and download `SlurmMonitor-<version>-macOS.dmg`.
2. Open the disk image and drag **Slurm Monitor.app** onto the **Applications** shortcut.
3. The app is ad-hoc signed (not notarized by Apple), so macOS blocks the first launch. Either right-click the app → **Open** → **Open**, or run:

   ```bash
   xattr -dr com.apple.quarantine "/Applications/Slurm Monitor.app"
   ```

4. Open it. Look for `▶ 0  ⏸ 0` in the menu bar (top right). The icon also appears in the Dock; clicking it opens the panel.

### Option B: build from source

Requires the Xcode Command Line Tools (`xcode-select --install`) or Xcode.

```bash
git clone <this-repo-url>
cd compute_canda_job_monitor
./scripts/build-app.sh                              # builds and signs build/Slurm Monitor.app
cp -R "build/Slurm Monitor.app" /Applications/
open "/Applications/Slurm Monitor.app"
```

## First-time setup

The first time you open the panel you'll see **Add your clusters**.

### 1. Choose how to add clusters

| Tab | Use when |
|---|---|
| **Alliance clusters** (default) | Fresh Mac or no SSH config. Enter your **Alliance username** once (your cluster login name, not your email) and keep the clusters you use ticked. |
| **Import SSH config** | You already have `Host` entries in `~/.ssh/config`. Alliance/SciNet hosts are pre-selected. Only shown when that file has hosts. |
| **Custom host** | Any other Slurm cluster: name, host, username, optional SSH alias / identity file. |

### 2. SSH key

The same screen checks for an SSH key (`~/.ssh/id_ed25519`, `id_ecdsa`, `id_rsa`, or a key loaded in `ssh-agent`).

- **Key found:** nothing to do.
- **No key:** click **Create a key for me** (passphrase optional, never stored). Then click **Copy**, then **Open CCDB SSH keys page**, and paste the public key into CCDB. New keys can take a while to reach the clusters.
- **Skip:** most clusters also accept your CCDB password + MFA. Trillium and Trillium-GPU require a key and will show *needs SSH key* until one works.

### 3. Log in

Click **Log in to all**. The app goes through the clusters one at a time in a login window:

1. **Host key** (first contact only): check the fingerprint and click **Trust**.
2. **Password or key passphrase**, if asked.
3. **Duo menu:** click e.g. **1 · Duo Push** (or type a passcode) and approve on your phone.
4. **Connected**, then it moves to the next cluster.

Use **Skip this cluster** or **Stop** at any time. Clusters you skip show *needs login* with a **Log in** button in the **Clusters** tab.

### 4. Optional: share connections with Terminal

- **Imported from `~/.ssh/config` with `ControlPath` set:** the app already uses the same sockets, so `ssh nibi` in Terminal reuses the app's login (and vice versa).
- **Fresh setup:** open **Clusters → Edit** on a cluster and click **Copy snippet**. Paste it into `~/.ssh/config` yourself so Terminal reuses the app's connection.

## Daily use

- Open the panel any time; data older than 60 s refreshes automatically, and **⟳** refreshes now.
- After a long sleep, a closed lid or a Wi-Fi/VPN change, connections can't survive (a new MFA login is required). Affected clusters turn **◐ stale**, keep showing their last jobs, and wait for you to click **Log in** (or **Log in to stale clusters**).
- Status dots: **●** live · **◐** stale (with age) · **○** needs login, needs SSH key, no access, unreachable or MFA failed.

## Failed-Job Debugging (Auto-Debug)

Slurm Monitor can inspect failed jobs on a **● live** cluster, run a coding agent (`codex` or `grok`) on the cluster login node against your project folder, roll back on failure, and resubmit fixed Slurm jobs.

### 1. Cluster prerequisites

Install and authenticate at least one supported coding agent CLI on each cluster you want to debug:

- **Codex CLI (`codex`):** install (e.g. `npm install -g @openai/codex`) and run `codex login --device-auth`, or export `OPENAI_API_KEY` in `~/.bash_profile`.
- **Grok Build CLI (`grok`):** install via `curl -fsSL https://x.ai/cli/install.sh | bash` and run `grok login --device-auth`, or export `XAI_API_KEY="xai-..."` in `~/.bash_profile`.

If the chosen CLI is missing, unauthenticated, or blocked by cluster sandbox restrictions, Slurm Monitor shows an **Agent Unavailable** prompt in the UI with **Copy Instructions**, **Switch to Grok Build** / **Switch to Codex**, **Enable Unsandboxed & Retry** (for Codex sandbox blocks), **Retry**, and **Skip**.

### 2. Starting a debug session (Manual vs Automatic)

- **Manual (`Automatic debugging` Off — default):**
  - Newly ended `FAILED` batch-script jobs trigger a macOS notification and a **CHOICE** card in **Overview** / **Debug** with **Fix with Codex**, **Fix with Grok**, and **Skip**.
  - Any `FAILED`, `TIMEOUT`, or `OUT_OF_MEMORY` job from the last 7 days can also be started manually from **Debug → Recent ended failures (7d)** by clicking **Debug…** while the cluster is **● live**.
- **Automatic (`Automatic debugging` On):**
  - Newly ended `FAILED` batch-script jobs immediately launch your **Default agent** on the cluster (no countdown) and send a notification. (`TIMEOUT`, `OUT_OF_MEMORY`, `CANCELLED`, `NODE_FAIL`, and `PREEMPTED` are never auto-launched; `TIMEOUT` and `OUT_OF_MEMORY` remain available via manual **Debug…**.)
  - Failed array tasks or sibling jobs sharing the same canonical batch script on a cluster are grouped into one session.

### 3. How a debugging round works & UI controls

- **Detached runner & live stages:** Runs detached on the cluster login node under `~/.slurm-monitor-agent/` (so it survives Mac sleep or disconnects) and reports live stage progress in the **Debug** card (`Acquiring workspace lock…`, `Creating pre-edit backup…`, `Running Codex / Grok Build (Round N)…`, live commands/messages, `Computing workspace diff…`, `Resubmitting fixed Slurm job(s)…`, `Sending summary email…`).
- **Fast pre-edit backup & automatic rollback:** Snapshots source and tracked files in the project root, skipping `.gitignore`d paths and heavy ML cache/checkpoint/log trees (such as `hf_cache/`, `wandb/`, `checkpoints/`, `*.pt`, `*.safetensors`, `*.out`, and `*.err`). If the agent reports `unfixable`, fails, times out (15 min/round), or you click **Cancel**, all edits are rolled back automatically.
- **Project root context & shared sessions:** Runs the agent in the detected project/repo root (`editRoot`) with the job's working directory attached. When **Share agent session per job script** is on (default), jobs with the same batch script reuse one persistent agent session across runs (automatically starting fresh if an older thread expired).
- **Resubmission, multi-round watching & notifications:**
  - Fixes covering up to **50** failed tasks are resubmitted automatically via `sbatch` (coalescing array tasks); batches over 50 wait in **APPROVAL** for **Approve Resubmit**.
  - Resubmitted jobs are tracked in **WATCHING**: when all finish `COMPLETED`, the session moves to **FIXED**; if a resubmitted job fails again and rounds remain (up to **Max rounds**), the next round starts automatically.
  - Sends macOS notifications when a fix is resubmitted, when resubmitted jobs complete, or when human attention is needed.
  - Expand any card in **Debug** or **History** to inspect root cause, modified files, diff stats/excerpts, and resubmitted job IDs, or click **Revert Fix** to restore the pre-edit snapshot.

## Settings (⚙)

### General

| Setting | Default | What it does |
|---|---|---|
| Refresh interval | 5 min | Background refresh, which also keeps connections active |
| Stay awake while plugged in | Off | Prevents idle sleep on AC power while at least one cluster is live. Doesn't prevent lid-close sleep. |
| Show in Dock | On | Dock icon (click to open the panel). The menu-bar item is always shown. |
| Launch at login | Off | Starts the app at login (works when installed in `/Applications`) |

Panel size: drag the grip in the bottom-right corner; double-click it to reset.

### Auto-Debug

| Setting | Default | What it does |
|---|---|---|
| Automatic debugging | Off | Immediately starts your default coding agent on newly failed (`FAILED`) batch-script jobs. When off, notifies you so you can choose an agent or skip. |
| Default agent | Codex | Coding agent (`Codex` or `Grok Build`) used for automatic runs and highlighted on **CHOICE** cards. |
| Max rounds | 2 | Maximum fix-and-resubmit rounds (`1–3`) before marking a session as needing human attention. |
| Share agent session per job script | On | Reuses a single persistent Codex or Grok Build session across jobs with the same batch script, using the script's project/repo folder as primary context. |
| Allow unsandboxed Codex on restricted clusters | Off | Runs Codex without its `workspace-write` sandbox if a cluster kernel blocks unprivileged Landlock/namespaces. |
| Send summary email | Off | Optional. Sends a round summary directly from the cluster login node via SMTP (works even while your Mac sleeps, with a local macOS fallback). Enter recipient email plus SMTP **Host**, **Port** (`587` STARTTLS or `465` SSL/TLS), **Security**, **Username**, **Password** (app password), and optional **From address**, then click **Save** (use **Send Test Email** to verify, or **Edit** on the saved card to update). |

## Files

| Path | Contents |
|---|---|
| `~/.slurm-monitor/clusters.json` | Your cluster list |
| `~/.slurm-monitor/cache/` | Last known job snapshot per cluster (shown while offline) |
| `~/.slurm-monitor/ssh_config` | App-generated SSH config (derived from your `~/.ssh/config` via `ssh -G`) |
| `~/.slurm-monitor/cm-*` | App-owned connection sockets (when you don't already have a `ControlPath`) |
| `~/.slurm-monitor/debug-sessions.json` | Saved debug sessions, history, and shared per-script agent session IDs |
| `~/.slurm-monitor/smtp-secret` | Optional SMTP password (`0600` permissions on your Mac; copied ephemerally per round and deleted on the cluster after sending) |
| `~/.slurm-monitor-agent/` *(on cluster)* | Remote round state, workspace locks, pre-edit backups, diffs, and detached runner logs |

To reset the app completely: quit it and delete `~/.slurm-monitor`.

## How it works

- Jobs come from one SSH round-trip per cluster running plain `squeue` (queued/running), `squeue --start` (estimated starts) and `sacct -S now-7days` (recently ended jobs). `sq` is Alliance-only, so the app doesn't depend on it.
- Queries run with `BatchMode=yes` and `ControlMaster=no` through the existing shared connection, so they can never trigger a password or MFA prompt.
- Logins run `ssh` inside a pseudo-terminal in the app's login window, so prompts appear in the app instead of a Terminal popup.
- A stale connection is released with `ssh -O stop`, never `-O exit`, so Terminal sessions already using it keep working.

## Troubleshooting

| Symptom | Fix |
|---|---|
| *needs SSH key* | Upload your public key in CCDB (CCDB → SSH Keys) and wait for it to propagate. |
| *no access* | Request access to that cluster in CCDB (needed for Trillium). |
| *MFA failed* | The Duo request was denied or timed out. Click **Log in** again. |
| *Coding agent unavailable* | Install `codex` or `grok` on the cluster login node and authenticate (`codex login --device-auth` or `grok login --device-auth`), or click **Copy Instructions** / **Switch to …** in the alert. |
| *Codex sandbox blocked* | Switch to **Grok Build**, or enable **Allow unsandboxed Codex on restricted clusters** in **Settings (⚙)**. |
| Clusters go stale often | Turn on **Stay awake while plugged in**. Network changes and long sleeps always need a new login. |
| App won't open after download | Remove the quarantine flag (see Install, step 3). |
| Crash | Send `~/Library/Logs/DiagnosticReports/SlurmMonitorApp-*.ips` with your bug report. |

## Cross-cluster resubmission (optional, off by default)

When a job stays pending longer than the wait you pick in **Settings → Cross-cluster resubmission** (12–48 hours), Slurm Monitor copies the job's repository to the other logged-in cluster that should start it soonest, submits the same job there, and cancels whichever copy is still waiting once the other starts.

Requirements: the [Globus CLI](https://docs.globus.org/cli/) on your Mac, `globus login` once (Settings has a **Sign in** button), and a file `~/.slurm-monitor/globus-collections.json` that maps cluster names to Globus collection IDs:

    {"collections": {"rorqual": "<collection-uuid>", "nibi": "<collection-uuid>"}}

Only the job's repository (or script folder) is copied, to the matching folder on the destination (the same home, project or scratch location, re-rooted for that cluster, so `/home/leihan/x` becomes `/home/l/leihan/x` where home differs; a repository outside those locations is not resubmitted), and existing destination files are never deleted. Moves only run while the app is open and your Mac is awake. To test with a short wait, launch the app with `SLURM_MONITOR_RESUBMIT_WAIT_SECONDS=60`.

Each job card in the Jobs tab has **Cancel job**, enabled only while that cluster is live (greyed with "— not logged in" otherwise). It asks for confirmation, then runs `scancel` on exactly the id shown on the card (so an array subset such as `27766987_[3-5]` cancels only those tasks). If the job belongs to an active move, the move is cleaned up first so a copy on another cluster is not left behind.

With **Automatic job resubmission** off, each pending job in the Jobs tab has a **Move to…** menu that lists the other clusters (greyed out with a reason when one is not logged in or has no Globus collection ID). The menu stays greyed, with a caption such as `Move available after 12h pending (≈3h left)`, until the job has been pending for the same wait as automatic resubmission (the Settings interval, or `SLURM_MONITOR_RESUBMIT_WAIT_SECONDS` when that is set). A job with a `--dependency` (or an squeue reason of Dependency) cannot be moved, automatically or by hand, because job ids are cluster-local; the menu shows "has a dependency". Picking a cluster then asks for confirmation and runs the same pipeline to that cluster only: free space and file count are still checked and the move fails with a message if there is not enough room. The source `--partition` is dropped so the destination can pick its own. The menu is hidden while automatic resubmission is on, and for jobs that already have a move; a failed or cancelled move can be retried, and a failed move's red badge has a **Dismiss** that only removes the local record, except when a copy was submitted and the original is still queued or running (Dismiss is hidden and the badge says the copy is still queued, so the one-move lock stays). **Clear finished moves** at the top of the Jobs tab drops every other failed, cancelled, or completed move badge at once (local store only; in-flight moves, and those locked records, are kept).

If the same allocation has a different project group on each cluster (for example `def-pi` on nibi and `aip-pi` on tamia), add a pairing such as `nibi=def-pi, tamia=aip-pi` under **Project group pairing** in Settings. The pairing maps `/project/<group>` paths and the copy's `--account` (a `_cpu`/`_gpu` suffix is added or dropped to match the destination's accounts). Copies are tagged with the job comment `smon-move:<id>` and are never moved again; in-progress moves are saved to `~/.slurm-monitor/resubmit-moves.json`.

## Development

```bash
swift build                     # debug build
./scripts/build-app.sh          # release .app bundle in build/
swift scripts/make-icon.swift   # regenerate Resources/AppIcon.icns
```

Tests use Swift Testing. With full Xcode, run `swift test`. With only the Command Line Tools:

```bash
swift test --enable-swift-testing --disable-xctest \
  -Xswiftc -F -Xswiftc /Library/Developer/CommandLineTools/Library/Developer/Frameworks \
  -Xlinker -F -Xlinker /Library/Developer/CommandLineTools/Library/Developer/Frameworks \
  -Xlinker -rpath -Xlinker /Library/Developer/CommandLineTools/Library/Developer/Frameworks \
  -Xlinker -rpath -Xlinker /Library/Developer/CommandLineTools/Library/Developer/usr/lib
```

Project layout:

- `Sources/SlurmMonitorCore`: models, Slurm parsing, SSH config/ControlPath resolution, transports, refresh logic, login session (UI-free, unit-tested)
- `Sources/CPTYHelper`: small C helper that spawns `ssh` with a controlling terminal
- `Sources/SlurmMonitorApp`: SwiftUI menu-bar app
- `docs/superpowers/`: design spec and implementation plan

### Releasing

Push a version tag; GitHub Actions ([`.github/workflows/release.yml`](.github/workflows/release.yml)) runs the tests, builds the app, and publishes a release with the app as a `.dmg` and `SHA256SUMS.txt`:

```bash
git tag v0.1.0 && git push origin v0.1.0     # tags with a hyphen (v0.2.0-beta.1) become pre-releases
```

## Roadmap

- **Robot (automation) node connections:** MFA-free access via Alliance automation nodes, using a restricted CCDB key tied to a fixed source IP. The settings and UI already reserve a slot for it.
- Developer ID signing and notarization, so downloads open without the quarantine step.
