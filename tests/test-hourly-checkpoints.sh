#!/usr/bin/env bash
set -Eeuo pipefail
base="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

cat > "$tmp/checkpoint.sh" <<'INNER'
#!/usr/bin/env bash
set -euo pipefail
[[ "${DEVBOX_FINAL_SAVE:-}" == 0 ]] || exit 10
printf 'check\n' >> "$QA_EVENT_LOG"
if [[ -e "$QA_FAIL_MARKER" ]]; then
  rm "$QA_FAIL_MARKER"
  exit 77
fi
INNER

export QA_EVENT_LOG="$tmp/events"
export QA_FAIL_MARKER="$tmp/fail-one"
export DEVBOX_CHECKPOINT_ENABLED=1
export DEVBOX_CHECKPOINT_SCRIPT="$tmp/checkpoint.sh"
export DEVBOX_SESSION_CONTROL_DIR="$tmp"
export DEVBOX_CHECKPOINT_RESULT_DIR="$tmp"
export DEVBOX_STOP_POLL_SECONDS=1
export DEVBOX_CHECKPOINT_TIMEOUT_SECONDS=10
export DEVBOX_CHECKPOINT_INTERVAL_SECONDS=2
export DEVBOX_SESSION_SECONDS=7
export GITHUB_RUN_ID=557700

echo 'BDD: three intervals, final deadline, and no final-save inside periodic checkpoint'
bash "$base/scripts/state-session-loop.sh"
[[ "$(wc -l < "$QA_EVENT_LOG")" -eq 3 ]]
[[ "$(cat "$tmp/devbox-session-end-reason-557700")" == deadline ]]
[[ -s "$tmp/devbox-checkpoint-success-557700" ]]
echo 'PASS: periodic execution and planned deadline'

: > "$QA_EVENT_LOG"
touch "$QA_FAIL_MARKER"
export GITHUB_RUN_ID=557701
export DEVBOX_SESSION_SECONDS=5
bash "$base/scripts/state-session-loop.sh"
[[ "$(wc -l < "$QA_EVENT_LOG")" -eq 2 ]]
[[ "$(cat "$tmp/devbox-checkpoint-failure-557701")" == 77 ]]
[[ -s "$tmp/devbox-checkpoint-success-557701" ]]
[[ "$(cat "$tmp/devbox-session-end-reason-557701")" == deadline ]]
echo 'PASS: failed checkpoint isolated; later checkpoint and final deadline remain reachable'

: > "$QA_EVENT_LOG"
export GITHUB_RUN_ID=557702
export DEVBOX_SESSION_SECONDS=12
printf '%s\n' 557702 > "$tmp/devbox-stop-requested-557702"
bash "$base/scripts/state-session-loop.sh"
[[ ! -s "$QA_EVENT_LOG" ]]
[[ "$(cat "$tmp/devbox-session-end-reason-557702")" == manual ]]
echo 'PASS: graceful stop does not perform spurious periodic save'

if DEVBOX_CHECKPOINT_ENABLED=invalid bash "$base/scripts/state-session-loop.sh" >/dev/null 2>&1; then
  echo 'FAIL: invalid configuration accepted' >&2
  exit 1
fi
echo 'PASS: invalid configuration rejected'


echo 'BDD: a dedicated pre-final checkpoint runs before deadline even without a regular checkpoint'
: > "$QA_EVENT_LOG"
export GITHUB_RUN_ID=557703
export DEVBOX_SESSION_STARTED_AT=$(( $(date +%s) - 8 ))
export DEVBOX_SESSION_SECONDS=12
export DEVBOX_CHECKPOINT_INTERVAL_SECONDS=60
export DEVBOX_PREFINAL_CHECKPOINT_SECONDS=3
bash "$base/scripts/state-session-loop.sh"
[[ "$(wc -l < "$QA_EVENT_LOG")" -eq 1 ]]
[[ "$(cat "$tmp/devbox-session-end-reason-557703")" == deadline ]]
[[ -s "$tmp/devbox-checkpoint-success-557703" ]]
unset DEVBOX_SESSION_STARTED_AT
echo 'PASS: pre-final checkpoint executes once in the last minute window'
