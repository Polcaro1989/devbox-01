#!/usr/bin/env bash
set -euo pipefail

# This loop never writes backups. The workflow's final save step owns publication.
SESSION_SECONDS="${DEVBOX_SESSION_SECONDS:-18000}"
POLL_SECONDS="${DEVBOX_STOP_POLL_SECONDS:-5}"
CONTROL_DIR="${DEVBOX_SESSION_CONTROL_DIR:-/tmp}"
RUN_ID="${GITHUB_RUN_ID:-local}"
STOP_FILE="${DEVBOX_STOP_FILE:-$CONTROL_DIR/devbox-stop-requested-$RUN_ID}"
END_REASON_FILE="${DEVBOX_SESSION_END_REASON_FILE:-$CONTROL_DIR/devbox-session-end-reason-$RUN_ID}"
started_at="${DEVBOX_SESSION_STARTED_AT:-$(date +%s)}"
rm -f "$END_REASON_FILE"

for value in "$SESSION_SECONDS" "$POLL_SECONDS" "$started_at"; do
  [[ "$value" =~ ^[1-9][0-9]{0,9}$ ]] || {
    echo 'Invalid session timing configuration.' >&2
    exit 1
  }
done
if [[ "$RUN_ID" != "local" && ! "$RUN_ID" =~ ^[1-9][0-9]*$ ]]; then
  echo 'Invalid GITHUB_RUN_ID for session control.' >&2
  exit 1
fi

deadline=$(( started_at + SESSION_SECONDS ))
on_signal() {
  printf 'signal\n' > "$END_REASON_FILE"
  echo 'Session received a termination signal. Final save is best effort on cancellation.'
  exit 130
}
trap on_signal INT TERM

echo 'Session active. No periodic checkpoints.'
echo "Session control: run_id=$RUN_ID stop_file=$STOP_FILE started_at=$started_at deadline=$deadline"
echo 'Final save begins on a valid run-scoped stop request or planned deadline.'

while true; do
  if [[ -f "$STOP_FILE" ]]; then
    request_run_id="$(tr -d '[:space:]' < "$STOP_FILE" 2>/dev/null || true)"
    if [[ "$request_run_id" == "$RUN_ID" ]]; then
      printf 'manual\n' > "$END_REASON_FILE"
      echo "Graceful stop requested for run $RUN_ID; proceeding to final save."
      break
    fi

    echo "Ignoring invalid stop request for current run $RUN_ID."
    rm -f "$STOP_FILE"
  fi

  now="$(date +%s)"
  remaining=$(( deadline - now ))
  if (( remaining <= 0 )); then
    printf 'deadline\n' > "$END_REASON_FILE"
    echo 'Planned session deadline reached; proceeding to final save.'
    break
  fi

  sleep_for="$POLL_SECONDS"
  if (( sleep_for > remaining )); then sleep_for="$remaining"; fi
  sleep "$sleep_for" &
  wait $!
done
