## Install (macOS 14+)

1. Download **`SlurmMonitor-<version>-macOS.dmg`** below. Compare its SHA-256
   with `SHA256SUMS.txt`, then open the disk image.
2. Drag **Slurm Monitor.app** onto the **Applications** shortcut in the window, then eject the disk image.
3. The app is ad-hoc signed and has no Apple notarization. If Gatekeeper blocks
   the verified release, try opening it once, then choose **System Settings →
   Privacy & Security → Open Anyway** and confirm.
   [Apple’s first-launch instructions](https://support.apple.com/en-us/102445)

4. Open it. The app lives in the menu bar (look for `▶ 0  ⏸ 0` in the top-right) and also shows a Dock icon.

## Install (Ubuntu 26.04 LTS Desktop, amd64)

1. Download **`SlurmMonitor-<version>-ubuntu26.04-amd64.deb`** below.
2. In the download directory, substitute the actual version and run
   `sudo apt install "./SlurmMonitor-<version>-ubuntu26.04-amd64.deb"`.
   To upgrade an existing installation, quit the app and install the newer
   package with the same command.
3. Open **Slurm Monitor** from the app launcher. GNOME's AppIndicator extension
   provides the tray indicator. Install `gnome-shell-extension-appindicator`
   and enable it in GNOME Extensions if needed.
4. For optional cross-cluster resubmission, install the Globus CLI and run
   `globus login`. Remove the app with `sudo apt remove slurm-monitor`.

## Assets

| File | Contents |
|---|---|
| `SlurmMonitor-<version>-macOS.dmg` | The app disk image |
| `SlurmMonitor-<version>-ubuntu26.04-amd64.deb` | Ubuntu Desktop package |
| `SHA256SUMS.txt` | SHA-256 checksums for both packages |

See the [Usage Guide](https://github.com/leihanchen/compute_canda_job_monitor/blob/main/docs/usage.md) for installation, MFA login, and the Jobs tab.
