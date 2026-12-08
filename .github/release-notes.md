## Install (macOS 14+)

1. Download **`SlurmMonitor-<version>-macOS.dmg`** below and open it.
2. Drag **Slurm Monitor.app** onto the **Applications** shortcut in the window, then eject the disk image.
3. This build is ad-hoc signed (not notarized by Apple), so macOS blocks the first launch. Either right-click the app in Applications → **Open** → **Open**, or run:

   ```bash
   xattr -dr com.apple.quarantine "/Applications/Slurm Monitor.app"
   ```

4. Open it. The app lives in the menu bar (look for `▶ 0  ⏸ 0` in the top-right) and also shows a Dock icon.

## Install (Ubuntu 26.04 LTS Desktop, amd64)

1. Download **`SlurmMonitor-<version>-ubuntu26.04-amd64.deb`** below.
2. In the download directory, substitute the actual version and run
   `sudo apt install "./SlurmMonitor-<version>-ubuntu26.04-amd64.deb"`.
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
