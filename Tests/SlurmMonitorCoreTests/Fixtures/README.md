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
| `squeue-sample.txt` | the app's own `squeue -o` format | job-id shapes (`ResubmitEligibility.masterID`) |
| `scontrol-show-pending-job.txt` | `scontrol show job -o <pending id>` | confirms `SubmitLine=` exists for pending jobs |
| `side-state-pending.txt`, `side-state-finished.txt`, `side-state-unknown.txt` | `ResubmitRemote.sideStateScript` commands | `ResubmitRemote.parseSideState` |
| `globus-version.txt`, `globus-whoami.txt`, `globus-transfer-help.txt` | `globus` | reference for flags |
| `globus-transfer-submit.json` | `globus transfer ... --format json` | `GlobusOutputParser.parseSubmit` |
| `globus-task-show-active.json`, `globus-task-show-succeeded.json` | `globus task show --format json` | `GlobusOutputParser.parseTask` |

Optional: capture a second cluster into `Fixtures/<cluster-name>/` (same file names). Tests only read the
top-level files; the second set is for comparing formats between clusters.
