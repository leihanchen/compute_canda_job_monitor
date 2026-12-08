# Ubuntu Desktop Support Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development to implement this plan task by task. Steps use checkbox syntax for tracking.

**Goal:** Ship Slurm Monitor with desktop workflow parity on standard Ubuntu 26.04 GNOME.

**Architecture:** Share SlurmMonitorCore and AppEnvironment across desktop frontends. Keep SwiftUI on macOS and provide a native GTK4/libadwaita application and platform adapters on Linux.

**Tech stack:** SwiftPM, Swift Testing, OpenCombine, swift-crypto, GTK4, libadwaita, StatusNotifierItem/GIO D-Bus, GApplication, logind and GitHub Actions.

**Spec:** docs/superpowers/specs/2026-12-07-ubuntu-support-design.md

## Global constraints

- Only change and commit inside the add_linux_support worktree on that branch. No push, PR, merge, tag, branch deletion, or changes to main.
- Never submit, cancel, or modify real Slurm jobs or launch any real Globus transfer during development or verification.
- Keep existing macOS behavior, all existing tests, and scripts/build-app.sh operational.
- Preserve SSH/MFA interaction boundaries, cancellation confirmations, resubmission sequencing and opt-in defaults.
- Use isolated synthetic state and fakes, and record exact commands, exit status and test counts. Run Linux on Ubuntu 26.04 unless the official image is unavailable.
- Publish only an amd64 .deb for the first supported Ubuntu release. Verify GNOME-facing code headlessly where feasible and report live integrations outside the verification environment.

## Review focus

1. Missing or inherited Globus PATH and missing Linux SSH agent. Resolve supported paths without preventing the user starting a manual login or blocking monitoring.
2. Shutdown and headless launch must not leave credential prompts or background desktop helpers running.
3. GTK session state changes must preserve an active form or credential prompt.
4. A stale cluster or unconfirmed destructive action must never invoke its operation. Preserve core checks and verify using isolated transport tests.
5. Missing desktop service must not prevent the dashboard or ordinary job monitoring from starting.

### Task 1: Make the shared core build and test on Linux

**Files:** Package.swift, Package.resolved, Sources/CPTYHelper/CPTYHelper.c, Linux-incompatible files under Sources/SlurmMonitorCore, and directly affected core tests.

**Interfaces:** Preserve public Swift API and serialization formats. On Linux the Package manifest initially exposes the core and core tests. Use conditional Crypto/CryptoKit and OpenCombine/Combine imports without changing publisher types on macOS.

- [ ] Run swift test on Ubuntu 26.04 to capture the original compiler failure.
- [ ] Gate the existing macOS executable and IOKit in the manifest. Add stable SwiftPM dependency versions for Linux crypto and publishers. Port Darwin references and PTY headers, process behavior and platform-specific test bootstrap. Preserve runtime behavior and source compatibility. Check Globus PATH defaults and executable discovery for Linux, including a user's local install and standard system directories.
- [ ] Run the full Swift Testing suite on Ubuntu. Regress any discovered process/PTTY behavior difference using local commands only, then rerun on both platforms. Verify fixed SHA-256 identifiers and Linux PTY round-trip through existing test coverage.
- [ ] Commit `feat: port Slurm Monitor core to Linux`.

### Task 2: Share the desktop application session and add Linux platform adapters

**Files:** Package.swift, Sources/SlurmMonitorApp/AppEnvironment.swift, Sources/SlurmMonitorApp/Platform, and a minimal temporary or permanent Linux executable entry point under Sources/SlurmMonitorApp/Linux.

**Interfaces:** The Linux frontend uses AppEnvironment and AppPaths as the macOS frontend does, including bootstrap(), refreshAll(_:), saveClusters(_:refreshTargetID:), login(_:), cancelLogin(), the existing job/debug actions, and settings. Linux desktop adapters expose lifecycle, system events and power integration through the same session wiring. Expose Linux-specific desktop action hooks for notification/session activation and launch at login.

- [ ] Add the Linux executable target and compile the existing session in it to expose platform dependencies.
- [ ] Isolate macOS-only AppKit, os, NotificationCenter termination names and presentation hooks. Keep the same monitor, login queue, timers, progress and data paths. Use portable locking on Linux and explicit termination cleanup. Implement Linux logind wake handling and inhibition where services exist. Implement a user-owned XDG autostart entry that acts only on Slurm Monitor's own desktop file, and surface write failures.
- [ ] Test isolated startup and clean shutdown with missing session services and state under a temporary home. Verify existing macOS entry point and app build.
- [ ] Commit `feat: share the desktop session with Linux`.

### Task 3: Build the native dashboard, tray and interactive workflows

**Files:** Package.swift, Sources/CGTKDesktop, Sources/SlurmMonitorApp/Linux, any tightly scoped shared session adapter wiring needed for notifications.

**Interfaces:** Build product SlurmMonitorLinux. Desktop app ID org.slurmmonitor.SlurmMonitor. Provide a bounded `--smoke-test` launch mode that uses isolated state, avoids cluster actions, opens a window and returns success after GTK realizes it. Also support `--background` for autostart.

- [ ] Start with a headless GTK launch that demonstrates the missing window or smoke entry. Add native GTK4/libadwaita interop and StatusNotifierItem via GIO D-Bus using pkg-config and explicit ownership. Keep GTK calls on its application thread and serialize async model actions. Hold one application while the dashboard is hidden. Wire the StatusNotifierItem Activate method and the D-Bus menu's Open Dashboard and Quit actions, running/pending/stale status, and GApplication notifications.
- [ ] Add Overview, Clusters, Jobs, Debug and Settings screens. Render live versus cached state, active and ended jobs, debug sessions, and move progress. Bind cluster add/edit/import/removal, refresh, SSH/MFA prompts, agent/debug actions, settings (including SMTP and Globus), manual job cancellation and manual resubmission to the shared session. Preserve live checks, opt-in automation and confirmations. Keep open forms and prompts intact during refresh.
- [ ] Verify under Xvfb with an isolated home. Exercise view construction and a simulated local cluster/login state as feasible without connecting externally. Verify an absent tray/session bus does not stop the dashboard. Check Swift main actor tasks execute while GTK is running. Run the Linux full suite and compile macOS.
- [ ] Commit `feat: add native Ubuntu desktop dashboard`.

### Task 4: Package, document and verify desktop support

**Files:** scripts/package-linux.sh, packaging/linux, .github/workflows/release.yml, .github/workflows/ci.yml, .github/release-notes.md, README.md.

**Interfaces:** A versioned `SlurmMonitor-<version>-ubuntu26.04-amd64.deb` contains executable, Swift runtime dependencies as needed, desktop entry and icons. A Linux build and test job pins Ubuntu 26.04, and tag publishing publishes a single release from both platform outputs.

- [ ] Build the release executable on Ubuntu 26.04 with GTK4 and libadwaita dev packages installed. Package it with explicit Debian runtime dependencies, bundle non-system Swift runtime libraries when needed, and verify the installed executable resolves dependencies without a build-time Swift toolchain.
- [ ] Put platform builds in independent CI jobs, consolidate checksums and publish in one release job after both succeed. Map upstream prerelease suffixes to Debian's tilde ordering. Preserve tag semantics, prereleases, macOS app packaging and manual DMG path. Document install/remove, required desktop components and optional Globus setup.
- [ ] Install the .deb in a clean 26.04 container and run Xvfb smoke against the installed binary. Run the full macOS suite (use the repository's CLT flags if plain swift test cannot locate Testing), scripts/build-app.sh, and the complete Linux suite and release build. Capture exact summary lines and known coverage limits. Run the final branch review.
- [ ] Commit `build: package and test the Ubuntu desktop release`.
