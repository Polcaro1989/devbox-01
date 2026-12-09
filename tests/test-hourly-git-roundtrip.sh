#!/usr/bin/env bash
# ATDD: production snapshot scripts + hourly scheduler + real local bare Git history.
# This test never contacts client storage or uses customer credentials.
set -Eeuo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
bare="$tmp/recovery.git"
home="$tmp/user-home"
mkdir -p "$home"
git init --bare -q "$bare"

export DEVBOX_STATE_REMOTE_URL="$bare"
export DEVBOX_STATE_REPO='qa/synthetic-only'
export DEVBOX_STATE_TOKEN=''
export DEVBOX_STATE_PASSWORD='qa-synthetic-passphrase-not-for-production'
export DEVBOX_STATE_BACKEND=git
export DEVBOX_STATE_BRANCH='qa-site-state'
export DEVBOX_STATE_CHUNK_BYTES=1M
export DEVBOX_FULL_DOCKER_STATE=0
export PERSIST_ROOT="$home"
export PERSIST_LOCK_FILE="$tmp/state-save.lock"
export PERSIST_EXCLUDES_FILE="$root/scripts/state-excludes.txt"
export DEVBOX_CHECKPOINT_ENABLED=1
export DEVBOX_CHECKPOINT_INTERVAL_SECONDS=4
export DEVBOX_STOP_POLL_SECONDS=1
export DEVBOX_CHECKPOINT_TIMEOUT_SECONDS=30
export DEVBOX_SESSION_SECONDS=14
export DEVBOX_SESSION_CONTROL_DIR="$tmp"
export DEVBOX_CHECKPOINT_RESULT_DIR="$tmp"
export GITHUB_RUN_ID=9012345
export QA_CHECKPOINT_NUMBER=0

cat > "$tmp/checkpoint.sh" <<'EOF'
#!/usr/bin/env bash
set -Eeuo pipefail
[[ "${DEVBOX_FINAL_SAVE:-}" == 0 ]]
num=0
[[ ! -f "$PERSIST_ROOT/checkpoint-count.txt" ]] || num="$(cat "$PERSIST_ROOT/checkpoint-count.txt")"
num=$((num + 1))
printf '%s\n' "$num" > "$PERSIST_ROOT/checkpoint-count.txt"
printf 'hour-%s\n' "$num" > "$PERSIST_ROOT/client-data.txt"
bash "$QA_PRODUCTION_SAVE"
EOF
export QA_PRODUCTION_SAVE="$root/scripts/save-git-state.sh"
export DEVBOX_CHECKPOINT_SCRIPT="$tmp/checkpoint.sh"

echo 'ATDD: hourly checkpoints must create independently recoverable commits'
bash "$root/scripts/state-session-loop.sh"
[[ "$(cat "$home/client-data.txt")" == hour-3 ]]
[[ "$(cat "$tmp/devbox-session-end-reason-9012345")" == deadline ]]
[[ -s "$tmp/devbox-checkpoint-success-9012345" ]]

printf 'final-5h30\n' > "$home/client-data.txt"
DEVBOX_FINAL_SAVE=1 bash "$root/scripts/save-git-state.sh"
count="$(git --git-dir="$bare" rev-list --count refs/heads/qa-site-state)"
[[ "$count" -eq 4 ]] || {
  echo "FAIL: expected four reachable commits (3 hourly plus final), observed $count" >&2
  exit 1
}
echo 'PASS: three checkpoints and final commit retained on the same state branch'

export PERSIST_ROOT="$tmp/restored-final"
bash "$root/scripts/restore-git-state.sh"
[[ "$(cat "$PERSIST_ROOT/client-data.txt")" == 'final-5h30' ]]
echo 'PASS: restore final snapshot'

old_commit="$(git --git-dir="$bare" rev-list --reverse refs/heads/qa-site-state | head -n 1)"
git --git-dir="$bare" update-ref refs/heads/qa-site-previous "$old_commit"
export DEVBOX_STATE_BRANCH='qa-site-previous'
export PERSIST_ROOT="$tmp/restored-hour1"
bash "$root/scripts/restore-git-state.sh"
[[ "$(cat "$PERSIST_ROOT/client-data.txt")" == 'hour-1' ]]
echo 'PASS: restore historical first hourly checkpoint, independent of final'
