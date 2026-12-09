#!/usr/bin/env bash
# ATDD: active sessions must use the non-disruptive online checkpoint handler.
set -Eeuo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
workflow="$root/.github/workflows/actions-desktop.yml"
[[ -f "$workflow" && -f "$root/scripts/save-online-checkpoint.sh" ]] || exit 1
grep -Eq '^[[:space:]]*DEVBOX_CHECKPOINT_ENABLED:[[:space:]]*['\''"]?1' "$workflow" || { echo 'FAIL: hourly checkpoints disabled' >&2; exit 1; }
grep -Eq '^[[:space:]]*DEVBOX_CHECKPOINT_SCRIPT:[[:space:]]*scripts/save-online-checkpoint\.sh[[:space:]]*$' "$workflow" || { echo 'FAIL: live workflow is not wired to online incremental checkpoints' >&2; exit 1; }
grep -Eq '^[[:space:]]*DEVBOX_SESSION_SECONDS:[[:space:]]*['\''"]?19800' "$workflow" || { echo 'FAIL: 5h30 deadline missing' >&2; exit 1; }
grep -Eq 'DEVBOX_FINAL_SAVE=1 bash scripts/save-git-state\.sh' "$workflow" || { echo 'FAIL: final complete save missing' >&2; exit 1; }
echo 'PASS: live checkpoints do not invoke full Docker snapshot; final 5h30 save stays separate'
