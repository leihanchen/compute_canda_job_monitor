# Slurm Monitor Usage Guide

[Back to the README](../README.md)

- [Requirements](#requirements)
- [Installation](#install)
- [First-time setup](#first-time-setup)
- [Daily use](#daily-use)
- [Dashboard modules](#dashboard-modules)
- [Failed-job debugging](#failed-job-debugging-auto-debug)
- [Settings](#settings)
- [Cross-cluster resubmission](#cross-cluster-resubmission-optional-off-by-default)
- [Files and SSH behavior](#files)
- [Troubleshooting](#troubleshooting)

## Why

Checking jobs normally means SSH-ing into each cluster and running `sq`. On Alliance clusters every SSH login requires **MFA (Duo/YubiKey)**, and connections drop when your computer sleeps or changes network, so you approve Duo over and over.

Slurm Monitor logs in **once per cluster**, keeps that authenticated SSH connection alive as long as possible, and reuses it for every refresh. When a connection does drop, the panel keeps showing your last known jobs (marked stale) and waits for you to click **Log in**. It never fires a Duo push on its own.

## Features

- **Ubuntu desktop:** a GTK dashboard with Overview, Jobs, Debug, Clusters and Settings, plus a GNOME tray indicator.
- **macOS menu-bar summary:** `▶ 5  ⏸ 3` (running / pending across all clusters), with an orange dot when some data is stale.
- **Read-only by default:** refresh and login never cancel, hold, or submit jobs. Anything that does (**Debug…**, **Cancel job**, **Move to…**, **Cancel move**, **Automatic debugging**, or **Automatic job resubmission**) only runs when you click it or turn the setting on.
- **One shared connection per cluster:** reuses your existing `ControlMaster` sockets if you have them, so a login in Terminal or in the app saves a login in the other.
- **Keep-alive:** SSH keep-alives every 30 s, a background refresh every 5 min, and an optional *Stay awake while plugged in* mode.
- **Built-in Alliance presets:** nibi, fir, narval, rorqual, trillium, trillium-gpu, tamia, killarney. Any other Slurm cluster reachable over SSH works too.
- **Safe with your SSH setup:** never writes `~/.ssh/config`, never closes connections you are using, never stores passwords, passphrases or MFA codes.

## Requirements

- macOS 14 (Sonoma) or later on Apple Silicon or Intel, or Ubuntu 26.04 LTS Desktop (GNOME) on amd64
- An Alliance (CCDB) account with MFA set up
- For Trillium / Trillium-GPU: an SSH key uploaded to CCDB (password login is disabled there) and Trillium access requested in CCDB

## Install

### Install the latest release with one command

Run on Ubuntu 26.04 amd64 or macOS. The installer downloads the matching
asset from the latest full GitHub release, checks its SHA-256 against the
release manifest, and installs it. If that release has no Ubuntu package, choose
a published tag with a `.deb` or [build from source](#build-the-ubuntu-package-from-source).

```bash
curl -fsSL https://raw.githubusercontent.com/leihanchen/compute_canda_job_monitor/main/install.sh | bash
```

Re-run the command to upgrade. From a checkout, run `./install.sh`. To select a
specific release, including a prerelease, pass its tag to `./install.sh` or use
`bash -s -- TAG` in the pipeline above.

### macOS

#### Option A: download a release

1. Download `SlurmMonitor-<version>-macOS.dmg` from
   [Releases](https://github.com/leihanchen/compute_canda_job_monitor/releases)
   and compare its SHA-256 with `SHA256SUMS.txt` from the same release.
2. Open the disk image and drag **Slurm Monitor.app** onto the **Applications** shortcut.
3. The app is ad-hoc signed and has no Apple notarization. If Gatekeeper blocks
   the verified release, try opening it once, then choose **System Settings →
   Privacy & Security → Open Anyway** and confirm.
   [Apple’s first-launch instructions](https://support.apple.com/en-us/102445)

4. Open it. Look for `▶ 0  ⏸ 0` in the menu bar (top right). The icon also appears in the Dock; clicking it opens the panel.

#### Option B: build from source

Requires the Xcode Command Line Tools (`xcode-select --install`) or Xcode.

```bash
git clone <this-repo-url>
cd compute_canda_job_monitor
./scripts/build-app.sh                              # builds and signs build/Slurm Monitor.app
cp -R "build/Slurm Monitor.app" /Applications/
open "/Applications/Slurm Monitor.app"
```

### Ubuntu 26.04 LTS Desktop (amd64)

Download `SlurmMonitor-<version>-ubuntu26.04-amd64.deb` from
[Releases](https://github.com/leihanchen/compute_canda_job_monitor/releases).
From the download directory, replace `<version>` with the downloaded version and run:

```bash
sudo apt install "./SlurmMonitor-<version>-ubuntu26.04-amd64.deb"
```

To upgrade a preview build or an older release, quit Slurm Monitor from the
tray, download the newer `.deb`, and run the same command with its filename.
Your settings and cached jobs stay in `~/.slurm-monitor`.

Open **Slurm Monitor** from the app launcher. APT installs the GTK4,
libadwaita, D-Bus menu and OpenSSH dependencies. The package includes the
Swift runtime. Use a GNOME desktop session for notifications and launch at
login. The tray indicator needs GNOME's AppIndicator extension, which is
normally enabled on Ubuntu Desktop. If it is missing, install
`gnome-shell-extension-appindicator` and enable it in GNOME Extensions.

Closing the dashboard keeps monitoring running. Choose **Open Dashboard**
from the tray indicator menu to reopen it, or launch **Slurm Monitor** again.
Use **Quit** to stop monitoring. For login startup, enable **Launch at login**
in Settings.

For cross-cluster resubmission, install the optional Globus CLI, run
`globus login` in a terminal, and use **Check Globus CLI** in Slurm Monitor
Settings. A user install at `~/.local/bin/globus` is detected by the
application. Add your collection IDs using the [cross-cluster setup below](#cross-cluster-resubmission-optional-off-by-default).

To remove the package:

```bash
sudo apt remove slurm-monitor
```

#### Build the Ubuntu package from source

On Ubuntu 26.04 amd64 with Swift 6.4.3 available:

```bash
sudo apt install libgtk-4-dev libadwaita-1-dev libdbusmenu-glib-dev pkg-config binutils
version=0.0.3-local.1
./scripts/package-linux.sh "$version"
sudo apt install "./build/linux/SlurmMonitor-${version}-ubuntu26.04-amd64.deb"
```

## First-time setup

### Ubuntu

Open **Clusters** and choose **Alliance presets**, **Import SSH hosts**, or
**Custom host**. For Alliance presets, enter your Alliance username and select
your clusters. When importing, select host aliases from `~/.ssh/config` and
enter a fallback SSH username for entries without a user. For a custom cluster,
enter its name, host and SSH username.

Select **Add and log in → yes** to start login as soon as you save. Otherwise,
save the clusters and click **Log in** on a cluster's row when ready. Follow the
host key, password or key passphrase, and MFA prompts. Use **Skip cluster** or
**Stop login** as needed. Use
**Manage SSH keys** to check or generate a key and **Copy SSH configuration**
to get a snippet for sharing the connection with Terminal.

### macOS

The first time you open the panel you'll see **Add your clusters**.

#### 1. Choose how to add clusters

| Tab | Use when |
|---|---|
| **Alliance clusters** (default) | Fresh install or no SSH config. Enter your **Alliance username** once (your cluster login name, not your email) and keep the clusters you use ticked. |
| **Import SSH config** | You already have `Host` entries in `~/.ssh/config`. Alliance/SciNet hosts are pre-selected. Only shown when that file has hosts. |
| **Custom host** | Any other Slurm cluster: name, host, username, optional SSH alias / identity file. |

#### 2. SSH key

The same screen checks for an SSH key (`~/.ssh/id_ed25519`, `id_ecdsa`, `id_rsa`, or a key loaded in `ssh-agent`).

- **Key found:** nothing to do.
- **No key:** click **Create a key for me** (passphrase optional, never stored). Then click **Copy**, then **Open CCDB SSH keys page**, and paste the public key into CCDB. New keys can take a while to reach the clusters.
- **Skip:** most clusters also accept your CCDB password + MFA. Trillium and Trillium-GPU require a key and will show *needs SSH key* until one works.

#### 3. Log in

Click **Log in to all**. The app goes through the clusters one at a time in a login window:

1. **Host key** (first contact only): check the fingerprint and click **Trust**.
2. **Password or key passphrase**, if asked.
3. **Duo menu:** click e.g. **1 · Duo Push** (or type a passcode) and approve on your phone.
4. **Connected**, then it moves to the next cluster.

Use **Skip this cluster** or **Stop** at any time. Clusters you skip show *needs login* with a **Log in** button in the **Clusters** tab.

#### 4. Optional: share connections with Terminal

- **Imported from `~/.ssh/config` with `ControlPath` set:** the app already uses the same sockets, so `ssh nibi` in Terminal reuses the app's login (and vice versa).
- **Fresh setup:** open **Clusters → Edit** on a cluster and click **Copy snippet**. Paste it into `~/.ssh/config` yourself so Terminal reuses the app's connection.

## Daily use

- Open the panel any time; data older than 60 s refreshes automatically, and **⟳** refreshes now.
- If sleep or a network change drops the shared SSH connection, cached jobs remain visible. Click **Log in** in Clusters to reconnect and complete MFA if prompted.
- Status dots: **●** live · **◐** stale (with age) · **○** needs login, needs SSH key, no access, unreachable or MFA failed.

## Dashboard modules

### Overview

totals and GPUs in use, *Ending soon*, *Waiting* (reason + estimated start), *Recently ended (last 3)* with final state, and a cluster status grid.

### Jobs

Active jobs are grouped by cluster on macOS and Ubuntu. Each group shows its
job count and the cache age when stale. Running and completing jobs appear
before pending jobs. Rows show state, job ID, and resources, plus pending
reason and estimated start or elapsed time and time limit. Expand a job to
see its partition, account, nodes, submission time, and working directory.

Use **Cancel job** or, on eligible pending jobs, **Move to…**. Ubuntu lists
recently ended jobs and resubmission history in separate sections.

#### Cancel job

Every unfinished job card (pending, running, or completing) in the **Jobs** tab has **Cancel job**. The control is enabled only while the cluster is live. Check the job ID and cluster in the confirmation before proceeding. Confirming runs `scancel` on exactly the id shown on the card (an array subset such as `27766987_[3-5]` cancels only those tasks). If the card belongs to an in-flight move, the move is cleaned up first (including a pending copy on the other cluster), then this job is cancelled. On success the app refreshes the job list.

### Debug

failed-job debugging sessions (Codex or Grok Build on the cluster), live runner stage progress, root-cause summaries, unified diffs, one-click **Revert Fix**, collapsible **History**, and **Recent ended failures (7d)** with manual **Debug…**.

See [Failed-job debugging](#failed-job-debugging-auto-debug) for setup and controls.

### Clusters

connection status, error hints, **Log in**, edit/remove, add cluster.

See [First-time setup](#first-time-setup) to add clusters, configure SSH keys, and sign in.

### Settings tab

Set the refresh interval and login behavior, and configure Auto-Debug and cross-cluster resubmission. See [Settings](#settings).

## Failed-Job Debugging (Auto-Debug)

Slurm Monitor can inspect failed jobs on a **● live** cluster, run a coding agent (`codex` or `grok`) on the cluster login node against your project folder, roll back on failure, and resubmit fixed Slurm jobs.

### 1. Cluster prerequisites

Install and authenticate at least one supported coding agent CLI on each cluster you want to debug:

- **Codex CLI (`codex`):** install (e.g. `npm install -g @openai/codex`) and run `codex login --device-auth`, or export `OPENAI_API_KEY` in `~/.bash_profile`.
- **Grok Build CLI (`grok`):** install via `curl -fsSL https://x.ai/cli/install.sh | bash` and run `grok login --device-auth`, or export `XAI_API_KEY="xai-..."` in `~/.bash_profile`.

If the chosen CLI is missing, unauthenticated, or blocked by cluster sandbox restrictions, Slurm Monitor shows an **Agent Unavailable** prompt in the UI with **Copy Instructions**, **Switch to Grok Build** / **Switch to Codex**, **Enable Unsandboxed & Retry** (for Codex sandbox blocks), **Retry**, and **Skip**.

### 2. Starting a debug session (Manual vs Automatic)

- **Manual (`Automatic debugging` Off — default):**
  - Newly ended `FAILED` batch-script jobs trigger a desktop notification and a **CHOICE** card in **Overview** / **Debug** with **Fix with Codex**, **Fix with Grok**, and **Skip**.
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
  - Sends desktop notifications when a fix is resubmitted, when resubmitted jobs complete, or when human attention is needed.
  - Expand any card in **Debug** or **History** to inspect root cause, modified files, diff stats/excerpts, and resubmitted job IDs, or click **Revert Fix** to restore the pre-edit snapshot.

## Settings

### General

| Setting | Default | What it does |
|---|---|---|
| Refresh interval | 5 min | Background refresh, which also keeps connections active |
| Stay awake while plugged in | Off | Prevents idle sleep on AC power while at least one cluster is live. Doesn't prevent lid-close sleep. |
| Show in Dock (macOS) | On | Dock icon (click to open the panel). The menu-bar item is always shown. |
| Launch at login | Off | Starts monitoring at login. On macOS, install in `/Applications`. |

On macOS, drag the bottom-right grip to resize the panel. Double-click the grip to reset the size.

### Auto-Debug

| Setting | Default | What it does |
|---|---|---|
| Automatic debugging | Off | Immediately starts your default coding agent on newly failed (`FAILED`) batch-script jobs. When off, notifies you so you can choose an agent or skip. |
| Default agent | Codex | Coding agent (`Codex` or `Grok Build`) used for automatic runs and highlighted on **CHOICE** cards. |
| Max rounds | 2 | Maximum fix-and-resubmit rounds (`1–3`) before marking a session as needing human attention. |
| Share agent session per job script | On | Reuses a single persistent Codex or Grok Build session across jobs with the same batch script, using the script's project/repo folder as primary context. |
| Allow unsandboxed Codex on restricted clusters | Off | Runs Codex without its `workspace-write` sandbox if a cluster kernel blocks unprivileged Landlock/namespaces. |
| Send summary email | Off | Optional. Sends a round summary directly from the cluster login node via SMTP (works even while your Mac sleeps, with a local macOS fallback). Enter recipient email plus SMTP **Host**, **Port** (`587` STARTTLS or `465` SSL/TLS), **Security**, **Username**, **Password** (app password), and optional **From address**, then click **Save** (use **Send Test Email** to verify, or **Edit** on the saved card to update). |

### Cross-cluster resubmission

| Setting | Default | What it does |
|---|---|---|
| Automatic job resubmission | Off | When a pending job has waited longer than **Wait before moving**, copies its repository to another logged-in cluster with Globus and submits the same job there. Both stay queued; the first to start wins and the other is cancelled. |
| Wait before moving | 24 hours | 12, 18, 24, 36 or 48 hours. The picker is editable only while automatic resubmission is on; the saved value still gates **Move to…**. Overridden by `SLURM_MONITOR_RESUBMIT_WAIT_SECONDS` when that is set. |
| Project group pairing | (empty) | One line per allocation, such as `nibi=def-wangcs, tamia=aip-wangcs` (at least two `cluster=group` entries). Maps `/project/<group>` paths and the copy's `--account`. A `_cpu` or `_gpu` suffix is added or dropped to match the destination's associations. |
| Email me when a resubmission fails | Off | Optional. Uses the address and SMTP settings from Auto-Debug (save those first). |
| Globus | — | **Sign in** runs `globus login`. Collection IDs are read from `~/.slurm-monitor/globus-collections.json` (not stored in Settings). |

## Files

| Path | Contents |
|---|---|
| `~/.slurm-monitor/clusters.json` | Your cluster list |
| `~/.slurm-monitor/cache/` | Last known job snapshot per cluster (shown while offline) |
| `~/.slurm-monitor/ssh_config` | App-generated SSH config (derived from your `~/.ssh/config` via `ssh -G`) |
| `~/.slurm-monitor/cm-*` | App-owned connection sockets (when you don't already have a `ControlPath`) |
| `~/.slurm-monitor/debug-sessions.json` | Saved debug sessions, history, and shared per-script agent session IDs |
| `~/.slurm-monitor/smtp-secret` | Optional SMTP password (`0600` permissions on your computer; copied ephemerally per round and deleted on the cluster after sending) |
| `~/.slurm-monitor/globus-collections.json` | Cluster name → Globus collection ID for cross-cluster moves (you create this file; it is not in git) |
| `~/.slurm-monitor/resubmit-moves.json` | In-progress and recent cross-cluster move records |
| `~/.slurm-monitor-agent/` *(on cluster)* | Remote round state, workspace locks, pre-edit backups, diffs, and detached runner logs |

To reset the app completely: quit it and delete `~/.slurm-monitor`.

## How it works

- Jobs come from one SSH round-trip per cluster running plain `squeue` (queued/running), `squeue --start` (estimated starts) and `sacct -S now-7days` (recently ended jobs). `sq` is Alliance-only, so the app doesn't depend on it.
- Queries run with `BatchMode=yes` and `ControlMaster=no` through the existing shared connection, so they can never trigger a password or MFA prompt.
- Logins run `ssh` inside a pseudo-terminal in the app's login window, so prompts appear in the app instead of a Terminal popup.
- **Log in** reuses a live OpenSSH control socket when possible. Before starting a new shared login, the app checks the configured socket. If OpenSSH reports that the socket refused the connection and the same socket is still there, the app removes the orphaned socket. It removes a companion `.holder` only when its recorded process is confirmed gone.
- The app regenerates `~/.slurm-monitor/ssh_config` on startup and before login if needed. Generated Linux configs omit the macOS-only `UseKeychain` option.

## Cross-cluster resubmission (optional, off by default)

When a pending job has waited longer than **Wait before moving** in **Settings (⚙) → Cross-cluster resubmission** (12, 18, 24, 36 or 48 hours; default **24 hours**), Slurm Monitor can copy the job's repository to another cluster with Globus, submit the same job there, and keep both queued until one starts. The first to start wins; the still-waiting side is cancelled. Automatic mode is off until you turn on **Automatic job resubmission**. You can also start a move by hand with **Move to…**.

Moves only run while the app is running and your computer is awake. Only the job's repository (or script folder) is copied, to the matching home, project, or scratch folder on the destination (re-rooted for that cluster, so `/home/leihan/x` becomes `/home/l/leihan/x` where home differs). A repository outside those locations is not resubmitted. Existing destination files are never deleted. Array jobs are moved as a whole.

### Prerequisites

- The [Globus CLI](https://docs.globus.org/cli/) on your desktop. On macOS use **Sign in** under **Settings (⚙) → Cross-cluster resubmission**. On Ubuntu run `globus login` in a terminal and select **Check Globus CLI** in Settings.
- A file `~/.slurm-monitor/globus-collections.json` that maps cluster names to Globus collection IDs:

      {"collections": {"rorqual": "<collection-uuid>", "nibi": "<collection-uuid>"}}

- Both the source cluster and the destination logged in (**●** live) in the app.
- If the same allocation uses a different project group on each cluster, a **Project group pairing** such as `nibi=def-wangcs, tamia=aip-wangcs`. Without it, a project repository is skipped on a cluster that does not have that group.

### Automatic resubmission

With **Automatic job resubmission** on and Globus signed in, each refresh considers pending jobs that have waited long enough (from the earliest task `submitTime`). A destination must be enabled and live, have a collection ID, have enough `diskusage_report` headroom for the repository (about 1 GiB and 1,000 files of margin), and accept an `sbatch --test-only` dry run. Among those, the app picks the earliest estimated start (then more free space, then cluster name). The copy is tagged `--comment=smon-move:<uuid>` and is never moved again, even after the local record is gone.

Turning the toggle off stops *new* automatic moves. In-flight moves already in the store still advance (transfer, submit, race, cancel the loser) until they finish or you **Cancel move**.

Any move record for a job blocks another automatic move of that job (the one-move lock). In-progress and recent records are saved in `~/.slurm-monitor/resubmit-moves.json`.

### Move to…

Shown on a pending job in the **Jobs** tab only while **Automatic job resubmission** is off, and hidden if the job already has an active or finished move (a failed or cancelled move with no copy can be retried). The menu lists your other enabled clusters; a cluster that is not live is greyed with "not logged in", and one with no collection ID with "no Globus collection configured". The
message applies to that job's move destination. A live cluster can still show
its jobs without a Globus collection.

The menu stays greyed until the same wait as automatic mode has elapsed, with a caption such as `Move available after 24h pending (≈3h left)`. (`SLURM_MONITOR_RESUBMIT_WAIT_SECONDS` overrides that wait when set; see below. The **Wait before moving** picker itself is only editable while automatic resubmission is on, but the saved value still applies.) If the job has a dependency, the caption is "has a dependency" instead.

Picking a cluster asks for confirmation: the repository is copied to that cluster with Globus and a real job is submitted there; the original stays queued, and whichever starts first wins (the other is cancelled). The same path mapping, account translation, dry run, and headroom checks still apply.

### Eligibility and limitations

- Only pending jobs on a live, enabled cluster, after the wait, with no existing move record (except a retrievable failed or cancelled one with no copy).
- Jobs with `--dependency` or `-d`, or an squeue/scontrol reason of Dependency, cannot be moved automatically or by hand (job ids are cluster-local). The menu shows "has a dependency".
- The source `--partition` / `-p` is dropped on the destination so that cluster can choose its own.
- GPU type strings such as `--gpus-per-node=h100:4` are passed through untranslated on the real submit (the dry run only sends `--gpus=<count>`), so the destination may reject the job or place it on the wrong GPU type.
- rorqual has not been verified live.

### Dismiss and Clear finished moves

A failed-move badge has **Dismiss**, which only removes that local record (no `scancel` or Globus call). If the record has a copy job id and the original is still pending or running, Dismiss is hidden and the badge says "Can't dismiss: the copy is still queued", so the one-move lock stays.

When at least one finished record is safe to drop, **Clear finished moves** appears at the top of the **Jobs** tab and removes every failed, cancelled, or completed record that is not still locking a living original. In-flight moves are left alone. Local store only.

### Testing with a short wait

`SLURM_MONITOR_RESUBMIT_WAIT_SECONDS` replaces **Wait before moving** for both automatic mode and **Move to…**. It applies to *every* pending job, not only the one you mean to test. Keep **Automatic job resubmission** off unless you intend every eligible job to move once the short wait elapses:

```bash
open -n --env SLURM_MONITOR_RESUBMIT_WAIT_SECONDS=60 "/Applications/Slurm Monitor.app"
```

Quit other copies of the app first so you can tell which instance picked up the variable.

## Troubleshooting

| Symptom | Fix |
|---|---|
| *Not logged in* | In **Clusters**, click **Log in** and complete MFA if prompted. Refresh reuses an authenticated session. |
| Login succeeds but the cluster soon needs login again | Choose **Log in** from the current app so it can clear a confirmed dead shared socket before reconnecting. If the problem recurs, check the SSH host and `ControlPath` used by the app and Terminal. |
| Linux reports `Bad configuration option: usekeychain` in the generated config | Upgrade and restart Slurm Monitor so it regenerates `~/.slurm-monitor/ssh_config`. If the error points to your own `~/.ssh/config`, check that file for macOS-only options. |
| *needs SSH key* | Upload your public key in CCDB (CCDB → SSH Keys) and wait for it to propagate. |
| *no access* | Request access to that cluster in CCDB (needed for Trillium). |
| *MFA failed* | The Duo request was denied or timed out. Click **Log in** again. |
| *Coding agent unavailable* | Install `codex` or `grok` on the cluster login node and authenticate (`codex login --device-auth` or `grok login --device-auth`), or click **Copy Instructions** / **Switch to …** in the alert. |
| *Codex sandbox blocked* | Switch to **Grok Build**, or enable **Allow unsandboxed Codex on restricted clusters** in **Settings (⚙)**. |
| Clusters go stale often | If sleep or a network change drops the session, reconnect under **Clusters**. On macOS, **Stay awake while plugged in** can help with idle sleep. |
| macOS blocks first launch | See [macOS release installation](#option-a-download-a-release) for **Open Anyway**. |
| Crash | Send `~/Library/Logs/DiagnosticReports/SlurmMonitorApp-*.ips` with your bug report. |
