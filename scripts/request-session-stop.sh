#!/usr/bin/env bash
set -euo pipefail

CONTROL_DIR="${DEVBOX_SESSION_CONTROL_DIR:-/tmp}"
CURRENT_RUN_FILE="${DEVBOX_CURRENT_RUN_FILE:-$CONTROL_DIR/devbox-current-run-id}"

run_id="${GITHUB_RUN_ID:-}"
if [[ -z "$run_id" && -f "$CURRENT_RUN_FILE" ]]; then
  run_id="$(tr -d '[:space:]' < "$CURRENT_RUN_FILE")"
fi

if [[ ! "$run_id" =~ ^[1-9][0-9]*$ ]]; then
  echo 'Unable to determine the current GitHub Actions run ID.' >&2
  exit 1
fi

stop_file="${DEVBOX_STOP_FILE:-$CONTROL_DIR/devbox-stop-requested-$run_id}"
tmp_file="$stop_file.tmp.$$"

umask 077
printf '%s\n' "$run_id" > "$tmp_file"
mv -f "$tmp_file" "$stop_file"

echo "Graceful stop requested for run $run_id."
