#!/usr/bin/env bash
# TDD/ATDD: encrypted snapshot must be fast, integrity-checked, and recoverable.
set -Eeuo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
fail(){ echo "FAIL: $*" >&2; exit 1; }
command -v zstd >/dev/null || fail 'zstd unavailable'
command -v gpg >/dev/null || fail 'gpg unavailable'
mkdir -p "$tmp/source/site" "$tmp/restored"
git init --bare -q "$tmp/storage.git"
export DEVBOX_STATE_REMOTE_URL="$tmp/storage.git"
export DEVBOX_STATE_TOKEN=''
export DEVBOX_STATE_REPO='qa/only'
export DEVBOX_STATE_PASSWORD='qa-fixture-encryption-only-not-client-data'
export DEVBOX_STATE_BACKEND=git
export DEVBOX_STATE_BRANCH=qa-fast-snapshot-test
export DEVBOX_FULL_DOCKER_STATE=0
export DEVBOX_STATE_ZSTD_LEVEL=1
export PERSIST_LOCK_FILE="$tmp/save.lock"
export PERSIST_EXCLUDES_FILE="$root/scripts/state-excludes.txt"
export PERSIST_ROOT="$tmp/source"
printf 'wordpress-files-and-configuration\n' > "$PERSIST_ROOT/site/site.txt"
# Mixed high-entropy and compressible content exercises encryption, hash, and archive listing.
head -c 8388608 /dev/urandom > "$PERSIST_ROOT/site/random.bin"
dd if=/dev/zero of="$PERSIST_ROOT/site/zero.bin" bs=1048576 count=8 status=none
(cd "$PERSIST_ROOT" && sha256sum site/* > "$tmp/expected.sha256")

echo 'RED/GREEN: require explicit fast compression plus per-stage timings'
bash "$root/scripts/save-git-state.sh" > "$tmp/save.log" 2>&1 || {
  tail -n 35 "$tmp/save.log" >&2; fail 'optimized encrypted save returned failure';
}
for stage in docker compress encrypt verify publish total; do
  grep -Eq "METRIC: snapshot $stage seconds=[0-9]+" "$tmp/save.log" ||
    fail "missing measured timing for $stage"
done
grep -Fq 'snapshot compression level=1' "$tmp/save.log" ||
  fail 'fast compression profile not selected'
if grep -Fq 'verify_archive=' "$root/scripts/save-git-state.sh"; then
  fail 'redundant full-size decrypted archive copy reintroduced'
fi

echo 'ATDD: independently download and verify encrypted snapshot'
PERSIST_ROOT="$tmp/audit-only" bash "$root/scripts/restore-git-state.sh" --audit > "$tmp/audit.log" 2>&1 || {
  cat "$tmp/audit.log" >&2; fail 'remote encrypted audit failed';
}
grep -Fq 'PASS: encrypted archive SHA-256 verified' "$tmp/audit.log" ||
  fail 'encrypted hash not checked'
grep -Fq 'PASS: decrypted archive SHA-256 verified' "$tmp/audit.log" ||
  fail 'plaintext hash not checked'

echo 'ATDD: reconstruct all bytes on a clean target'
PERSIST_ROOT="$tmp/restored" bash "$root/scripts/restore-git-state.sh" > "$tmp/restore.log" 2>&1 ||
  { cat "$tmp/restore.log" >&2; fail 'restoration failed'; }
(cd "$tmp/restored" && sha256sum -c "$tmp/expected.sha256" >/dev/null) ||
  fail 'restored files differ from source'
echo 'PASS: byte-identical encrypted state restored without redundant verification archive'

echo 'NEGATIVE: reject invalid compression configuration without replacing prior commit'
commit_before="$(git --git-dir="$tmp/storage.git" rev-parse refs/heads/qa-fast-snapshot-test)"
printf 'unpublished-change\n' >> "$PERSIST_ROOT/site/site.txt"
if DEVBOX_STATE_ZSTD_LEVEL=not-a-number bash "$root/scripts/save-git-state.sh" > "$tmp/invalid.log" 2>&1; then
  fail 'invalid compression level incorrectly accepted'
fi
commit_after="$(git --git-dir="$tmp/storage.git" rev-parse refs/heads/qa-fast-snapshot-test)"
[[ "$commit_before" == "$commit_after" ]] || fail 'invalid config overwrote committed backup'
echo 'PASS: invalid compression level rejected and last published backup preserved'
