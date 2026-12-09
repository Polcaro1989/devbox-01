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

bash "$root/scripts/commit-online-checkpoint.sh" 1 12345 qa-project-online-12345 qa-project-full-release-online-12345 11111111111111111111111111111111
[[ "$(git --git-dir="$tmp/state.git" rev-list --count refs/heads/qa-project)" == 2 ]] || die 'first hourly commit missing'
[[ "$(git --git-dir="$tmp/state.git" show refs/heads/qa-project:release-pointer.txt)" == "$baseline" ]] || die 'full pointer overwritten'
git --git-dir="$tmp/state.git" show refs/heads/qa-project:online-index.txt | grep -Fx 'sequence=1' >/dev/null || die 'first sequence missing'

bash "$root/scripts/commit-online-checkpoint.sh" 2 12345 qa-project-online-12345 qa-project-full-release-online-12345 22222222222222222222222222222222
[[ "$(git --git-dir="$tmp/state.git" rev-list --count refs/heads/qa-project)" == 3 ]] || die 'second hourly commit missing'
[[ "$(git --git-dir="$tmp/state.git" show refs/heads/qa-project:release-pointer.txt)" == "$baseline" ]] || die 'full pointer mutated'
git --git-dir="$tmp/state.git" show refs/heads/qa-project:online-index.txt | grep -Fx 'sequence=2' >/dev/null || die 'second sequence missing'
echo 'PASS: two hourly commits appended on selected project branch, last full pointer unchanged'

# Fail-closed: no checkpoint may jump over an unpublished generation.
if bash "$root/scripts/commit-online-checkpoint.sh" 4 12345 qa-project-online-12345 qa-project-full-release-online-12345 22222222222222222222222222222222 >/dev/null 2>&1; then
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
if bash "$root/scripts/commit-online-checkpoint.sh" 3 12345 qa-project-online-12345 qa-project-full-release-online-12345 22222222222222222222222222222222 >/dev/null 2>&1; then
  die 'stale online session attached to newer full snapshot'
fi
echo 'PASS: out-of-order checkpoint and stale full generation rejected; last good history preserved'


# A legacy WordPress branch must accept new tiny commits without downloading
# or overwriting any of its large encrypted snapshot chunks.
git init --bare -q "$tmp/legacy.git"
git init -q "$tmp/legacy-work"
git -C "$tmp/legacy-work" config user.name qa
git -C "$tmp/legacy-work" config user.email qa@example.test
git -C "$tmp/legacy-work" checkout -qb qa-wordpress
printf '%064d  snapshot.tar.zst\n' 0 > "$tmp/legacy-work/content.sha256"
printf '%064d  snapshot.tar.zst.gpg\n' 0 > "$tmp/legacy-work/manifest.sha256"
head -c 4194304 /dev/urandom > "$tmp/legacy-work/state.part-0000"
git -C "$tmp/legacy-work" add .
git -C "$tmp/legacy-work" commit -qm 'legacy encrypted WordPress state'
git -C "$tmp/legacy-work" remote add origin "$tmp/legacy.git"
git -C "$tmp/legacy-work" push -q origin HEAD:refs/heads/qa-wordpress
archive_blob="$(git --git-dir="$tmp/legacy.git" rev-parse refs/heads/qa-wordpress:state.part-0000)"
DEVBOX_STATE_REMOTE_URL="$tmp/legacy.git" \
 DEVBOX_STATE_BRANCH=qa-wordpress \
 DEVBOX_STATE_RELEASE_TAG=qa-wordpress-tag \
 bash "$root/scripts/commit-online-checkpoint.sh" 1 76543 \
 qa-wordpress-online-76543 qa-wordpress-tag-online-76543 \
 33333333333333333333333333333333
[[ "$(git --git-dir="$tmp/legacy.git" rev-parse refs/heads/qa-wordpress:state.part-0000)" == "$archive_blob" ]] || die 'Legacy encrypted chunk overwritten'
git --git-dir="$tmp/legacy.git" show refs/heads/qa-wordpress:online-index.txt |
  grep -Fx 'generation=33333333333333333333333333333333' >/dev/null ||
  die 'Immutable generation missing from project branch index'
echo 'PASS: legacy WordPress chunks preserved, no checkout of large backup required'
