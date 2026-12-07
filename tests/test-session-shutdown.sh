#!/usr/bin/env bash
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
d="$(mktemp -d)"
trap 'rm -rf "$d"' EXIT

loop="$root/scripts/state-session-loop.sh"
request="$root/scripts/request-session-stop.sh"

[[ -f "$request" ]] || {
  echo "FAIL: missing session-scoped stop requester: $request" >&2
  exit 1
}

export DEVBOX_SESSION_CONTROL_DIR="$d"
export DEVBOX_STOP_POLL_SECONDS=1
unset DEVBOX_STOP_FILE DEVBOX_SESSION_END_REASON_FILE

# Deadline path still works with a run-scoped reason file.
export GITHUB_RUN_ID=41001
export DEVBOX_SESSION_SECONDS=3
export DEVBOX_SESSION_STARTED_AT="$(date +%s)"
bash "$loop" > "$d/deadline.log"
grep -Fq 'Planned session deadline reached' "$d/deadline.log"
test "$(cat "$d/devbox-session-end-reason-41001")" = deadline

# A legacy global sentinel, a different run's sentinel, and malformed contents for
# the current run must never stop the live session.
export GITHUB_RUN_ID=41002
export DEVBOX_SESSION_SECONDS=60
export DEVBOX_SESSION_STARTED_AT="$(date +%s)"
printf 'legacy\n' > "$d/devbox-stop-requested"
printf '41001\n' > "$d/devbox-stop-requested-41001"
printf 'wrong-run\n' > "$d/devbox-stop-requested-41002"
printf '41002\n' > "$d/devbox-current-run-id"

bash "$loop" > "$d/manual.log" 2>&1 &
pid=$!
sleep 2
kill -0 "$pid" || {
  echo 'FAIL: stale or malformed stop request terminated the current run' >&2
  cat "$d/manual.log" >&2 || true
  exit 1
}

# Simulate a normal SSH shell: it does not inherit GITHUB_RUN_ID. The helper
# must resolve the current run ID from the control file and issue an atomic,
# run-scoped request.
env -u GITHUB_RUN_ID DEVBOX_SESSION_CONTROL_DIR="$d" bash "$request" >> "$d/manual.log"
wait "$pid"
grep -Fq 'Graceful stop requested for run 41002' "$d/manual.log"
test "$(cat "$d/devbox-session-end-reason-41002")" = manual
test "$(cat "$d/devbox-stop-requested-41002")" = 41002

# An expired session still exits as deadline, independent of stale sentinels.
export GITHUB_RUN_ID=41003
export DEVBOX_SESSION_SECONDS=60
export DEVBOX_SESSION_STARTED_AT="$(( $(date +%s) - 100 ))"
bash "$loop" > "$d/expired.log"
grep -Fq 'Planned session deadline reached' "$d/expired.log"
test "$(cat "$d/devbox-session-end-reason-41003")" = deadline

if DEVBOX_SESSION_SECONDS=0 bash "$loop"; then
  echo 'Invalid deadline was accepted' >&2
  exit 1
fi

echo 'PASS: run-scoped graceful stop, stale-request isolation, deadline and invalid timing'
