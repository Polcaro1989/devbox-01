#!/usr/bin/env bash
set -euo pipefail

SESSION_SECONDS="${DEVBOX_SESSION_SECONDS:-19800}"
POLL_SECONDS="${DEVBOX_STOP_POLL_SECONDS:-5}"
CONTROL_DIR="${DEVBOX_SESSION_CONTROL_DIR:-/tmp}"
RUN_ID="${GITHUB_RUN_ID:-local}"
STOP_FILE="${DEVBOX_STOP_FILE:-$CONTROL_DIR/devbox-stop-requested-$RUN_ID}"
END_REASON_FILE="${DEVBOX_SESSION_END_REASON_FILE:-$CONTROL_DIR/devbox-session-end-reason-$RUN_ID}"
started_at="${DEVBOX_SESSION_STARTED_AT:-$(date +%s)}"
CHECKPOINT_ENABLED="${DEVBOX_CHECKPOINT_ENABLED:-0}"
CHECKPOINT_SECONDS="${DEVBOX_CHECKPOINT_INTERVAL_SECONDS:-3600}"
CHECKPOINT_TIMEOUT="${DEVBOX_CHECKPOINT_TIMEOUT_SECONDS:-1200}"
CHECKPOINT_SCRIPT="${DEVBOX_CHECKPOINT_SCRIPT:-scripts/save-git-state.sh}"
CHECKPOINT_RESULT_DIR="${DEVBOX_CHECKPOINT_RESULT_DIR:-$CONTROL_DIR}"
rm -f "$END_REASON_FILE"

for value in "$SESSION_SECONDS" "$POLL_SECONDS" "$started_at" "$CHECKPOINT_SECONDS" "$CHECKPOINT_TIMEOUT"; do
  [[ "$value" =~ ^[1-9][0-9]{0,9}$ ]] || { echo 'Invalid timing configuration.' >&2; exit 1; }
done
[[ "$CHECKPOINT_ENABLED" == 0 || "$CHECKPOINT_ENABLED" == 1 ]] || { echo 'Invalid checkpoint toggle.' >&2; exit 1; }
if [[ "$RUN_ID" != local && ! "$RUN_ID" =~ ^[1-9][0-9]*$ ]]; then
  echo 'Invalid GITHUB_RUN_ID for session control.' >&2
  exit 1
fi
if [[ "$CHECKPOINT_ENABLED" == 1 ]]; then
  [[ -f "$CHECKPOINT_SCRIPT" ]] || { echo 'Checkpoint script missing.' >&2; exit 1; }
  command -v timeout >/dev/null || { echo 'GNU timeout is required for checkpoints.' >&2; exit 1; }
  mkdir -p "$CHECKPOINT_RESULT_DIR"
fi

deadline=$((started_at + SESSION_SECONDS))
next_checkpoint=$((started_at + CHECKPOINT_SECONDS))
on_signal() {
  printf 'signal\n' > "$END_REASON_FILE"
  echo 'Session received a termination signal. Final save is best effort on cancellation.'
  exit 130
}
trap on_signal INT TERM

echo "Session control: run_id=$RUN_ID deadline=$deadline checkpoints=$CHECKPOINT_ENABLED interval=$CHECKPOINT_SECONDS"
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
  remaining=$((deadline - now))
  if ((remaining <= 0)); then
    printf 'deadline\n' > "$END_REASON_FILE"
    echo 'Planned session deadline reached; proceeding to final save.'
    break
  fi

  if [[ "$CHECKPOINT_ENABLED" == 1 ]] && ((next_checkpoint <= now && next_checkpoint < deadline)); then
    echo "Hourly checkpoint at $(date -u +%Y-%m-%dT%H:%M:%SZ)"
    if DEVBOX_FINAL_SAVE=0 timeout --signal=TERM --kill-after=45s "${CHECKPOINT_TIMEOUT}s" bash "$CHECKPOINT_SCRIPT"; then
      printf '%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$CHECKPOINT_RESULT_DIR/devbox-checkpoint-success-$RUN_ID"
      echo 'PASS: periodic checkpoint published and verified.'
    else
      code=$?
      printf '%s\n' "$code" > "$CHECKPOINT_RESULT_DIR/devbox-checkpoint-failure-$RUN_ID"
      echo "::error::Periodic checkpoint failed, exit=$code; last previously published snapshot preserved."
    fi
    now="$(date +%s)"
    while ((next_checkpoint <= now)); do
      next_checkpoint=$((next_checkpoint + CHECKPOINT_SECONDS))
    done
    continue
  fi

  sleep_for="$POLL_SECONDS"
  if ((sleep_for > remaining)); then sleep_for="$remaining"; fi
  if [[ "$CHECKPOINT_ENABLED" == 1 ]] && ((next_checkpoint > now && next_checkpoint < deadline)); then
    to_checkpoint=$((next_checkpoint - now))
    if ((sleep_for > to_checkpoint)); then sleep_for="$to_checkpoint"; fi
  fi
  sleep "$sleep_for" &
  wait $!
done
