#!/usr/bin/env bash
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
d="$(mktemp -d)"
trap 'rm -rf "$d"' EXIT
loop="$root/scripts/state-session-loop.sh"
export DEVBOX_STOP_FILE="$d/stop"
export DEVBOX_SESSION_END_REASON_FILE="$d/reason"
export DEVBOX_STOP_POLL_SECONDS=1
export DEVBOX_SESSION_SECONDS=4
export DEVBOX_SESSION_STARTED_AT="$(date +%s)"
bash "$loop" > "$d/deadline.log"
grep -Fq 'Planned session deadline reached' "$d/deadline.log"
test "$(cat "$DEVBOX_SESSION_END_REASON_FILE")" = deadline
test ! -e "$DEVBOX_STOP_FILE"
export DEVBOX_SESSION_SECONDS=60
export DEVBOX_SESSION_STARTED_AT="$(date +%s)"
bash "$loop" > "$d/manual.log" &
pid=$!
sleep 2
kill -0 "$pid"
touch "$DEVBOX_STOP_FILE"
wait "$pid"
grep -Fq 'Graceful stop requested' "$d/manual.log"
test "$(cat "$DEVBOX_SESSION_END_REASON_FILE")" = manual
rm "$DEVBOX_STOP_FILE"
DEVBOX_SESSION_STARTED_AT="$(( $(date +%s) - 100 ))" bash "$loop" > "$d/expired.log"
grep -Fq 'Planned session deadline reached' "$d/expired.log"
test "$(cat "$DEVBOX_SESSION_END_REASON_FILE")" = deadline
if DEVBOX_SESSION_SECONDS=0 bash "$loop"; then
  echo 'Invalid deadline was accepted' >&2
  exit 1
fi
echo 'PASS: idle loop, manual stop, elapsed deadline, invalid timing; no periodic saves'
