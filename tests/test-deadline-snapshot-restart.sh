#!/usr/bin/env bash
# Simulates expiration -> final encrypted commit -> restore -> restart dispatch
# with a disposable bare repository and a mock GitHub endpoint (never real token).
set -Eeuo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d /tmp/devbox-expiration-cycle.XXXXXX)"
trap 'rm -rf "$tmp"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
mkdir -p "$tmp/home/project" "$tmp/bin"
git init -q --bare "$tmp/state.git"
printf 'client-edit-survives-timeout\n' > "$tmp/home/project/wordpress-customizations.txt"

export DEVBOX_STATE_REMOTE_URL="$tmp/state.git"
export DEVBOX_STATE_PASSWORD='ci-only-deadline-checkpoint-password'
export DEVBOX_STATE_BRANCH='qa-deadline-branch'
export DEVBOX_STATE_BACKEND=git
export DEVBOX_FULL_DOCKER_STATE=0
export PERSIST_ROOT="$tmp/home"
export PERSIST_LOCK_FILE="$tmp/lock"
export DEVBOX_SESSION_CONTROL_DIR="$tmp/control"
export DEVBOX_SESSION_SECONDS=3
export DEVBOX_STOP_POLL_SECONDS=1
export DEVBOX_SESSION_STARTED_AT="$(date +%s)"
export GITHUB_RUN_ID=987650001
mkdir -p "$DEVBOX_SESSION_CONTROL_DIR"
bash "$root/scripts/state-session-loop.sh"
test "$(cat "$tmp/control/devbox-session-end-reason-$GITHUB_RUN_ID")" = deadline ||
  fail 'Deadline did not terminate the session with a deadline reason'
test ! -f "$tmp/control/devbox-stop-requested-$GITHUB_RUN_ID" ||
  fail 'Test accidentally used manual stop'
test ! -e "$tmp/state.git/refs/heads/qa-deadline-branch" ||
  fail 'Snapshot was published before final save'

# No dispatch may be possible before completed commit and verified read-back.
bash "$root/scripts/save-git-state.sh"
before="$(git --git-dir="$tmp/state.git" rev-parse refs/heads/qa-deadline-branch)"
PERSIST_ROOT="$tmp/restored" bash "$root/scripts/restore-git-state.sh" --audit
PERSIST_ROOT="$tmp/restored" bash "$root/scripts/restore-git-state.sh"
test "$(cat "$tmp/restored/project/wordpress-customizations.txt")" = client-edit-survives-timeout ||
  fail 'Data was lost before restart'
test "$before" = "$(git --git-dir="$tmp/state.git" rev-parse refs/heads/qa-deadline-branch)" ||
  fail 'Restore unexpectedly changed published state'

cat > "$tmp/bin/curl" <<'MOCK'
#!/usr/bin/env bash
printf '%s\n' "$@" > "$QA_DISPATCH_ARGS_FILE"
MOCK
chmod +x "$tmp/bin/curl"
export PATH="$tmp/bin:$PATH"
export QA_DISPATCH_ARGS_FILE="$tmp/dispatch.args"
export DEVBOX_SESSION_END_REASON_FILE="$tmp/control/devbox-session-end-reason-$GITHUB_RUN_ID"
export GITHUB_REPOSITORY='Polcaro1989/devbox-01'
export GITHUB_REF_NAME=main
export GITHUB_TOKEN='ci-fake-token-no-real-dispatch'
export DEVBOX_NAME='devbox-01'
bash "$root/scripts/restart-actions-server.sh"
grep -Fq 'actions/workflows/actions-desktop.yml/dispatches' "$QA_DISPATCH_ARGS_FILE" ||
  fail 'Planned deadline did not request a new workflow'
grep -Fq '"state_branch":"qa-deadline-branch"' "$QA_DISPATCH_ARGS_FILE" ||
  fail 'Restart changed state branch, risking another profile'
grep -Fq '"devbox_name":"devbox-01"' "$QA_DISPATCH_ARGS_FILE" ||
  fail 'Restart changed machine identity'
echo 'PASS: deadline ended normally, saved immutable fixture, restored exact data, then requested restart with original branch and identity'

# Fail-closed behavior: if the encrypted save fails, a valid flow must never
# make the dispatch call, just like the production GitHub Actions success() condition.
rm -f "$QA_DISPATCH_ARGS_FILE"
export PERSIST_ROOT="$tmp/unsafe"
mkdir -p "$PERSIST_ROOT"
printf 'large-broken-save\n' > "$PERSIST_ROOT/marker.txt"
export DEVBOX_STATE_BRANCH='qa-failed-deadline'
export DEVBOX_STATE_MAX_BYTES=1
if bash "$root/scripts/save-git-state.sh" >"$tmp/failed-save.log" 2>&1; then
  fail 'Expected failing save to fail'
else
  echo 'PASS: failed save was detected'
fi
test ! -e "$QA_DISPATCH_ARGS_FILE" || fail 'Failed snapshot accidentally dispatched restart'
test ! -e "$tmp/state.git/refs/heads/qa-failed-deadline" ||
  fail 'Failed snapshot published incomplete state'
echo 'PASS: failed final save blocks auto-restart and leaves verified state unchanged'
