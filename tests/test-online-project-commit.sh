#!/usr/bin/env bash
# ATDD: hourly online checkpoints must be visible on the SAME project branch
# without replacing the last verified full Release pointer.
set -Eeuo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
die(){ echo "FAIL: $*" >&2; exit 1; }

git init --bare -q "$tmp/state.git"
git init -q "$tmp/bootstrap"
git -C "$tmp/bootstrap" config user.name qa
git -C "$tmp/bootstrap" config user.email qa@example.test
git -C "$tmp/bootstrap" checkout -qb qa-project
cat > "$tmp/bootstrap/release-pointer.txt" <<'POINTER'
format=devbox-release-pointer-v1
release_tag=qa-project-full-release
generation=11111111111111111111111111111111
content_sha256=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
POINTER
git -C "$tmp/bootstrap" add release-pointer.txt
git -C "$tmp/bootstrap" commit -qm 'last verified full backup'
git -C "$tmp/bootstrap" remote add origin "$tmp/state.git"
git -C "$tmp/bootstrap" push -q origin HEAD:refs/heads/qa-project
baseline="$(git --git-dir="$tmp/state.git" show refs/heads/qa-project:release-pointer.txt)"

export DEVBOX_STATE_REMOTE_URL="$tmp/state.git"
export DEVBOX_STATE_REPO=qa/synthetic
export DEVBOX_STATE_TOKEN=''
export DEVBOX_STATE_PASSWORD='qa-only-synthetic-test'
export DEVBOX_STATE_BRANCH=qa-project
export DEVBOX_STATE_RELEASE_TAG=qa-project-full-release
export GITHUB_RUN_ID=12345

bash "$root/scripts/commit-online-checkpoint.sh" 1 12345 qa-project-online-12345 qa-project-full-release-online-12345
[[ "$(git --git-dir="$tmp/state.git" rev-list --count refs/heads/qa-project)" == 2 ]] || die 'first hourly commit missing'
[[ "$(git --git-dir="$tmp/state.git" show refs/heads/qa-project:release-pointer.txt)" == "$baseline" ]] || die 'full pointer overwritten'
git --git-dir="$tmp/state.git" show refs/heads/qa-project:online-index.txt | grep -Fx 'sequence=1' >/dev/null || die 'first sequence missing'

bash "$root/scripts/commit-online-checkpoint.sh" 2 12345 qa-project-online-12345 qa-project-full-release-online-12345
[[ "$(git --git-dir="$tmp/state.git" rev-list --count refs/heads/qa-project)" == 3 ]] || die 'second hourly commit missing'
[[ "$(git --git-dir="$tmp/state.git" show refs/heads/qa-project:release-pointer.txt)" == "$baseline" ]] || die 'full pointer mutated'
git --git-dir="$tmp/state.git" show refs/heads/qa-project:online-index.txt | grep -Fx 'sequence=2' >/dev/null || die 'second sequence missing'
echo 'PASS: two hourly commits appended on selected project branch, last full pointer unchanged'

# Fail-closed: no checkpoint may jump over an unpublished generation.
if bash "$root/scripts/commit-online-checkpoint.sh" 4 12345 qa-project-online-12345 qa-project-full-release-online-12345 >/dev/null 2>&1; then
  die 'out-of-order generation accepted'
fi
[[ "$(git --git-dir="$tmp/state.git" rev-list --count refs/heads/qa-project)" == 3 ]] || die 'failure damaged history'

# Fail-closed: changes to the full generation must invalidate stale online
# pointers; caller must create a new session and establish a new baseline.
git -C "$tmp/bootstrap" fetch -q origin qa-project
git -C "$tmp/bootstrap" reset --hard -q FETCH_HEAD
sed -i 's/generation=1111.*/generation=22222222222222222222222222222222/' "$tmp/bootstrap/release-pointer.txt"
git -C "$tmp/bootstrap" add release-pointer.txt
git -C "$tmp/bootstrap" commit -qm 'new verified complete backup'
git -C "$tmp/bootstrap" push -q origin HEAD:refs/heads/qa-project
if bash "$root/scripts/commit-online-checkpoint.sh" 3 12345 qa-project-online-12345 qa-project-full-release-online-12345 >/dev/null 2>&1; then
  die 'stale online session attached to newer full snapshot'
fi
echo 'PASS: out-of-order checkpoint and stale full generation rejected; last good history preserved'
