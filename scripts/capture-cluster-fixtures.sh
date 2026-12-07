#!/usr/bin/env bash
# Run this ON a cluster login node (rorqual, nibi, fir, ...). It captures real output of the exact
# commands the app will run, so the parsers are written against reality instead of guesses.
#
#   ACCOUNT=def-yourpi PENDING_JOB_ID=1234567 ./capture-cluster-fixtures.sh
#
# ACCOUNT          your Slurm account (omit if the cluster does not require --account for sbatch)
# PENDING_JOB_ID   a job of yours that is currently PENDING (see README: submit a held job)
# SMON_FIXTURE_DIR output directory (default: ./smon-fixtures)
set -u

OUT="${SMON_FIXTURE_DIR:-$PWD/smon-fixtures}"
mkdir -p "$OUT"

# Replace your username and PI/allocation names so the files are safe to commit.
redact() {
    sed -E \
        -e "s#/home/${USER}#/home/tester#g" \
        -e "s/\\b${USER}\\b/tester/g" \
        -e 's/\b(def|rrg|rpp|ctb|aip)-[A-Za-z0-9_-]+/\1-pi/g'
}

save() {
    # save <file> <command...>: run the command, merge stderr, redact, write to $OUT/<file>
    local file="$1"
    shift
    "$@" 2>&1 | redact > "$OUT/$file"
    echo "wrote $OUT/$file ($(wc -l < "$OUT/$file") lines)"
}

side_state() {
    # Same commands as ResubmitRemote.sideStateScript, for one job id.
    local id="$1"
    echo '@@SQUEUE'
    squeue -h -j "$id" -o '%i|%T|%S' 2>&1 || true
    echo '@@SACCT'
    sacct -j "$id" -X -n -P -o JobID,State,Start 2>&1 || true
    echo '@@END'
}

account_flag=()
if [ -n "${ACCOUNT:-}" ]; then account_flag=("--account=${ACCOUNT}"); fi

# Resources the app copies from the pending job (partition is deliberately omitted).
test_only_args=(--test-only --time=0-01:00:00 --nodes=1 --ntasks=1 --cpus-per-task=1 --mem=1G)

save diskusage-report.txt diskusage_report
save cluster-now.txt date +%Y-%m-%dT%H:%M:%S
save sbatch-test-only-ok.txt sbatch "${test_only_args[@]}" ${account_flag[@]+"${account_flag[@]}"} --wrap=true
save sbatch-test-only-rejected.txt sbatch "${test_only_args[@]}" --account=smon-not-a-real-account --wrap=true
save squeue-sample.txt squeue -u "$USER" -h -o '%i|%j|%T|%P|%a|%M|%l|%D|%C|%m|%b|%R|%V|%S|%Z'

if [ -n "${PENDING_JOB_ID:-}" ]; then
    save scontrol-show-pending-job.txt scontrol show job -o "$PENDING_JOB_ID"
    save side-state-pending.txt side_state "$PENDING_JOB_ID"
else
    echo "PENDING_JOB_ID not set: skipped scontrol-show-pending-job.txt and side-state-pending.txt" >&2
fi

FINISHED_JOB_ID=$(sacct -u "$USER" -X -n -P -S now-7days -s CD -o JobID 2>/dev/null | head -n 1)
if [ -n "$FINISHED_JOB_ID" ]; then
    save side-state-finished.txt side_state "$FINISHED_JOB_ID"
else
    echo "No completed job in the last 7 days: skipped side-state-finished.txt (rerun after any job completes)" >&2
fi
# Job 1 can exist in a cluster's accounting history, so use an id that was never handed out.
save side-state-unknown.txt side_state 67108000

echo
echo "Done. Review every file for anything private, then copy them into"
echo "Tests/SlurmMonitorCoreTests/Fixtures/ in the worktree."
