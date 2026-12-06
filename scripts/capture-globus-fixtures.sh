#!/usr/bin/env bash
# Run this ON YOUR MAC after `globus login`. It runs the exact `globus` commands the app will run,
# on a tiny throwaway directory, and saves the real output.
#
#   SRC_COLLECTION=<uuid> DST_COLLECTION=<uuid> \
#   SRC_PATH=/home/<you>/smon-probe DST_PATH=/home/<you>/smon-probe \
#   ./capture-globus-fixtures.sh
#
# SRC_PATH must be a tiny directory (one small file) that already exists on the source collection.
# SMON_FIXTURE_DIR output directory (default: ./smon-fixtures)
set -u

: "${SRC_COLLECTION:?set SRC_COLLECTION}" "${DST_COLLECTION:?set DST_COLLECTION}"
: "${SRC_PATH:?set SRC_PATH}" "${DST_PATH:?set DST_PATH}"

OUT="${SMON_FIXTURE_DIR:-$PWD/smon-fixtures}"
mkdir -p "$OUT"
GLOBUS="${GLOBUS:-$(command -v globus || true)}"
if [ -z "$GLOBUS" ]; then echo "globus CLI not found (pip install globus-cli, or set GLOBUS=/path)" >&2; exit 1; fi

redact() {
    sed -E \
        -e "s#/home/${USER}#/home/tester#g" \
        -e 's/[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}/me@example.com/g'
}

"$GLOBUS" --version 2>&1 | redact > "$OUT/globus-version.txt"
"$GLOBUS" whoami 2>&1 | redact > "$OUT/globus-whoami.txt"
"$GLOBUS" transfer --help 2>&1 | redact > "$OUT/globus-transfer-help.txt"

# Exactly the arguments GlobusTransfer.startTransfer uses.
"$GLOBUS" transfer --recursive --sync-level checksum --label smon-fixture-capture --format json \
    "$SRC_COLLECTION:$SRC_PATH" "$DST_COLLECTION:$DST_PATH" 2>&1 | redact > "$OUT/globus-transfer-submit.json"
echo "submit output:"
cat "$OUT/globus-transfer-submit.json"

TASK_ID=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["task_id"])' "$OUT/globus-transfer-submit.json" 2>/dev/null || true)
if [ -z "$TASK_ID" ]; then
    echo "No task_id in the submit output. If it mentions consent or a session requirement, keep the file as-is" >&2
    echo "and tell the agent: the plan needs a consent-handling branch." >&2
    exit 1
fi

"$GLOBUS" task show --format json "$TASK_ID" 2>&1 | redact > "$OUT/globus-task-show-active.json"
echo "first task status:"
cat "$OUT/globus-task-show-active.json"

for _ in $(seq 1 60); do
    "$GLOBUS" task show --format json "$TASK_ID" 2>&1 | redact > "$OUT/globus-task-show-succeeded.json"
    if grep -q '"SUCCEEDED"' "$OUT/globus-task-show-succeeded.json"; then
        echo "task SUCCEEDED"
        break
    fi
    sleep 10
done

echo
echo "Done. If globus-task-show-active.json already says SUCCEEDED, that is fine (the transfer was tiny)."
echo "Copy the files into Tests/SlurmMonitorCoreTests/Fixtures/ in the worktree."
