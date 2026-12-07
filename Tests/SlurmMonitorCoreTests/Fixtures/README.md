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
