#!/usr/bin/env bash
# Isolated acceptance test against actual GitHub storage via a brand-new QA branch.
# Never references or changes the customer's state branch or customer files.
set -Eeuo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
[[ "${GITHUB_ACTIONS:-}" == true ]] || { echo 'GitHub Actions only' >&2; exit 1; }
[[ "${GITHUB_REF_NAME:-}" == qa/hourly-checkpoints-20261209 ]] || { echo 'QA branch only' >&2; exit 1; }
[[ -n "${DEVBOX_STATE_TOKEN:-}" ]] || { echo 'Missing real storage token' >&2; exit 1; }
[[ "${DEVBOX_STATE_REPO:-}" == 'Polcaro1989/devbox-01-storage' ]] || { echo 'Unexpected storage repo' >&2; exit 1; }

export DEVBOX_STATE_PASSWORD='qa-only-standalone-passphrase-never-customer-state'
export DEVBOX_FULL_DOCKER_STATE=0
export DEVBOX_STATE_CHUNK_BYTES=1M
export DEVBOX_STATE_MAX_BYTES=2100000000
export DEVBOX_STATE_REMOTE_URL=''
export PERSIST_EXCLUDES_FILE="$root/scripts/state-excludes.txt"
export PERSIST_LOCK_FILE="$tmp/save.lock"
export DEVBOX_STATE_BRANCH="qa-hourly-e2e-${GITHUB_RUN_ID}"
export PERSIST_ROOT="$tmp/source"
mkdir -p "$PERSIST_ROOT"
gitbranch="$DEVBOX_STATE_BRANCH"

echo 'REAL GIT: sequential encrypted commits to a disposable QA-only storage branch'
export DEVBOX_STATE_BACKEND=git
for i in 1 2 3; do
  printf 'hour-%s\n' "$i" > "$PERSIST_ROOT/qa-hourly-marker.txt"
  bash "$root/scripts/save-git-state.sh"
done

source "$root/scripts/state-common.sh"
state_require_env
state_prepare_git_auth "$tmp"
mkdir -p "$tmp/verify-git"
git -C "$tmp/verify-git" init -q
git -C "$tmp/verify-git" remote add origin "https://github.com/$DEVBOX_STATE_REPO.git"
git -C "$tmp/verify-git" fetch -q --depth=5 --filter=blob:none origin "refs/heads/$gitbranch"
count="$(git -C "$tmp/verify-git" rev-list --count FETCH_HEAD)"
[[ "$count" -eq 3 ]] || { echo "FAIL: real Git did not retain 3 hourly commits (found $count)" >&2; exit 1; }
export PERSIST_ROOT="$tmp/restored-git"
bash "$root/scripts/restore-git-state.sh"
[[ "$(cat "$PERSIST_ROOT/qa-hourly-marker.txt")" == hour-3 ]]
echo 'PASS: real private storage Git branch, 3 commits, complete encrypted restore'

echo 'REAL RELEASE: publish and restore separate encrypted QA generation through GitHub API'
export DEVBOX_STATE_BACKEND=release
export DEVBOX_STATE_RELEASE_TAG="devbox-qa-recovery-${GITHUB_RUN_ID}"
export DEVBOX_STATE_BRANCH="qa-release-e2e-${GITHUB_RUN_ID}"
export PERSIST_ROOT="$tmp/source"
printf 'github-release-real-qa\n' > "$PERSIST_ROOT/qa-hourly-marker.txt"
bash "$root/scripts/save-git-state.sh"
export PERSIST_ROOT="$tmp/restored-release"
bash "$root/scripts/restore-git-state.sh"
[[ "$(cat "$PERSIST_ROOT/qa-hourly-marker.txt")" == github-release-real-qa ]]
echo 'PASS: real private GitHub Release API, encrypted publish and real remote restore'
