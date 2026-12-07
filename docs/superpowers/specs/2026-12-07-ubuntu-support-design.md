# Slurm Monitor on Ubuntu 26.04 LTS

## Intended experience

Install Slurm Monitor on standard Ubuntu 26.04 Desktop (GNOME), launch it from the app launcher, and use the same cluster and job workflows available on macOS. The first Ubuntu release includes the native GTK4/libadwaita dashboard, tray job status, desktop notifications, and launch at login. Choose Open Dashboard from the tray indicator's click menu or activate the indicator directly with the GNOME extension's double-click gesture. Closing the window keeps monitoring active, and Quit ends the application.

Keep Overview, Clusters, Jobs, Debug, and Settings. Support cluster setup and editing, SSH config import and reuse, explicit interactive SSH login with MFA and host-key confirmation, manual and scheduled refresh, active and ended jobs, manual job cancellation, auto-debug decisions and approvals, and manual and automatic cross-cluster resubmission. Reuse the existing safety gates and preserve opt-in defaults. Prompts for credentials, confirmation, and failure recovery are part of workflow parity. GNOME replaces the Mac-specific Dock and menu bar presentation.

## Approaches considered

- Native GTK4/libadwaita dashboard. Yu Chu selected this for GNOME integration while keeping Swift and the existing domain logic.
- A localhost web dashboard and native tray companion. This would offer flexible table tooling and introduce a local HTTP boundary for authenticated job actions and SSH prompts.
- A CLI milestone can be useful internally for diagnostics. The first public release calls for the graphical desktop experience.

## Implementation decisions

- Share the existing Swift core and the app session orchestration, including configuration, SSH login, timers, cached snapshots, notifications, and job action handlers. Keep the existing macOS frontend and use platform adapters for desktop services. Use Apple Combine on macOS and OpenCombine on Linux to retain the publisher contracts. Use the Linux swift-crypto product for SHA-256 and preserve the output bytes, portable POSIX imports and C PTY setup, and Linux-compatible process discovery and tests. Build the Linux product only on Linux and retain the macOS build entry point.
- Import GTK4 and libadwaita through a small C interop layer with system packages. The tray speaks StatusNotifierItem over GIO D-Bus because Ayatana's GTK3 library cannot share a process with GTK4. Keep application state and actions in Swift. Keep widget access on the GTK application thread and serialize model changes through the existing main actor. Validate Swift task and GTK event progress in the same headless run. Coalesce redraws after @Published values change. Refresh view content from state without disrupting an active prompt or editor. Launch a single application instance with a stable desktop application ID.
- Export a StatusNotifierItem with an Activate method and an Open Dashboard item in its D-Bus menu. GNOME's Ubuntu AppIndicators extension provides the tray host. Provide an application launcher entry for sessions without that host. Update running/pending/stale status without relying on GNOME rendering a custom label. Use GApplication desktop notifications, XDG autostart, and logind wake handling where available. Use logind inhibition and AC power status for the stay-awake setting. Desktop integrations fail independently and monitoring continues if a session service is absent.
- Reuse the existing per-user configuration directory and stores. Use the existing SSH client and agent, and find the optional Globus CLI on Linux without depending on macOS paths. Background work must never start an interactive SSH/MFA session. Preserve job cancellation, resubmission staging and cancellation safeguards, and the existing opt-in settings. Keep credentials out of repository files, process output, and test fixtures.
- Ship an amd64 .deb first using Ubuntu dependencies, a desktop file and an icon. The end user does not need to install the Swift compiler. Build on Ubuntu 26.04 and validate dependency resolution from an installed package on a clean target container. AppImage and Flatpak add runtime or sandbox integration work for this Ubuntu-specific target. Deliver Linux artifacts with the existing version-tag release alongside the current DMG and checksums. Add pinned Ubuntu 26.04 CI and preserve the macOS lane. ARM64 desktop distribution can follow the first release.
- Verify the shared suite and app build on macOS and run the full test suite, release build, and a bounded headless GTK smoke check on Ubuntu 26.04. Use temporary state, local fakes and simulated actions for testing. Real GNOME tray rendering, notification delivery, autostart, live SSH/MFA and cluster mutations require separately controlled acceptance environments.

## Operational limits for this implementation

Commit only in the add_linux_support worktree and branch. No push, pull request, merge, tag, branch deletion, change to main, real Slurm submission or cancellation, or Globus transfer. Record exact commands and test results and identify desktop or live integrations that remain unverified.
