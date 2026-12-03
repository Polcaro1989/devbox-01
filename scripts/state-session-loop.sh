#!/usr/bin/env bash
set -euo pipefail

# This loop never writes backups. The workflow's final save step owns publication.
SESSION_SECONDS="${DEVBOX_SESSION_SECONDS:-18000}"
POLL_SECONDS="${DEVBOX_STOP_POLL_SECONDS:-5}"
STOP_FILE="${DEVBOX_STOP_FILE:-/tmp/devbox-stop-requested}"
started_at="${DEVBOX_SESSION_STARTED_AT:-$(date +%s)}"

for value in "$SESSION_SECONDS" "$POLL_SECONDS" "$started_at"; do
  [[ "$value" =~ ^[1-9][0-9]{0,9}$ ]] || {
    echo 'Invalid session timing configuration.' >&2
    exit 1
  }
done
deadline=$(( started_at + SESSION_SECONDS ))
on_signal() {
  echo 'Session received a termination signal. Final save is best effort on cancellation.'
  exit 130
}
trap on_signal INT TERM

echo 'Session active. No periodic checkpoints.'
echo 'Final save begins on a stop request or planned deadline.'
while true; do
  if [[ -f "$STOP_FILE" ]]; then
    echo 'Graceful stop requested; proceeding to final save.'
    break
  fi
  now="$(date +%s)"
  remaining=$(( deadline - now ))
  if (( remaining <= 0 )); then
    echo 'Planned session deadline reached; proceeding to final save.'
    break
  fi
  sleep_for="$POLL_SECONDS"
  if (( sleep_for > remaining )); then sleep_for="$remaining"; fi
  sleep "$sleep_for" &
  wait $!
done
