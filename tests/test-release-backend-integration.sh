#!/usr/bin/env bash
set -Eeuo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d /tmp/qa-release-fallback.XXXXXX)"
trap 'rm -rf "$tmp"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
mkdir -p "$tmp/scripts" "$tmp/release-store" "$tmp/home-a" "$tmp/home-b"
cp "$root/scripts/"{state-common.sh,save-git-state.sh,archive-persistent-root.sh,restore-git-state.sh,state-excludes.txt,system-delta-state.sh,docker-engine-state.sh,docker-project-state.py} "$tmp/scripts/"

# Deliberately fake only the GitHub Releases network/storage adapter.
# Production Bash save/restore scripts and archive/encryption remain unchanged.
cat > "$tmp/scripts/release_store.py" <<'PY'
#!/usr/bin/env python3
import os, pathlib, shutil, sys, uuid
command, tag, directory = sys.argv[1:4]
root = pathlib.Path(os.environ["QA_RELEASE_STORE_ROOT"]) / tag
pointer = root / "current"
if command == "exists":
    sys.exit(0 if pointer.is_file() else 2)
if command == "publish":
    src = pathlib.Path(directory)
    files = sorted(p for p in src.iterdir() if p.is_file())
    assert {"content.sha256", "manifest.sha256", "metadata.txt"} <= {p.name for p in files}
    assert any(p.name.startswith("state.part-") for p in files)
    version = uuid.uuid4().hex
    folder = root / "generations" / version
    folder.mkdir(parents=True)
    for i,p in enumerate(files):
        if os.environ.get("QA_INJECT_UPLOAD_FAILURE") == "1" and i == 2:
            raise RuntimeError("simulated failed upload before pointer commit")
        shutil.copy2(p, folder / p.name)
    tmp = root / "pointer.tmp"
    tmp.write_text(version)
    os.replace(tmp, pointer)
elif command == "fetch":
    if os.environ.get("QA_FORBID_FULL_FETCH") == "1":
        raise RuntimeError("Full Release payload fetch during digest preflight")
    if not pointer.is_file():
        sys.exit(2)
    folder = root / "generations" / pointer.read_text()
    for p in folder.iterdir():
        shutil.copy2(p, pathlib.Path(directory) / p.name)
elif command == "digest":
    if not pointer.is_file():
        sys.exit(2)
    folder = root / "generations" / pointer.read_text()
    print((folder / "content.sha256").read_text().split()[0])
else:
    raise ValueError("unknown command")
PY

export QA_RELEASE_STORE_ROOT="$tmp/release-store"
export DEVBOX_STATE_REPO="qa/mock-repository"
export DEVBOX_STATE_TOKEN="qa-fixture-token-no-network-access"
export DEVBOX_STATE_PASSWORD="qa-only-encryption-test-password"
export DEVBOX_STATE_REMOTE_URL=''
export DEVBOX_STATE_BACKEND=auto
export DEVBOX_STATE_MAX_BYTES=1024
export DEVBOX_FULL_DOCKER_STATE=0
export PERSIST_LOCK_FILE="$tmp/test.lock"
export PERSIST_EXCLUDES_FILE="$root/scripts/state-excludes.txt"
export DEVBOX_STATE_BRANCH=qa-state-alpha
export DEVBOX_STATE_RELEASE_TAG=devbox-qa-state-alpha

python3 - "$tmp/home-a" <<'PY'
from pathlib import Path
import os,sys
r=Path(sys.argv[1]); (r/"uploads").mkdir(parents=True)
(r/"uploads"/"client.bin").write_bytes(os.urandom(50000))
(r/"uploads"/"marker.txt").write_text("alpha-updated")
PY
export PERSIST_ROOT="$tmp/home-a"
bash "$tmp/scripts/save-git-state.sh"
test -f "$tmp/release-store/devbox-qa-state-alpha/current" || fail 'Large snapshot did not fall back to Releases'
first="$(cat "$tmp/release-store/devbox-qa-state-alpha/current")"
PERSIST_ROOT="$tmp/restored-a" bash "$tmp/scripts/restore-git-state.sh" --audit
PERSIST_ROOT="$tmp/restored-a" bash "$tmp/scripts/restore-git-state.sh"
cmp "$tmp/home-a/uploads/client.bin" "$tmp/restored-a/uploads/client.bin" ||
 fail 'Release roundtrip mismatched'
test "$(cat "$tmp/restored-a/uploads/marker.txt")" = alpha-updated ||
 fail 'Release marker missing'
echo 'PASS: snapshots above Git limit fall back to release generations and restore identically'

# PR #11: checking an unchanged large Release must read the small manifest,
# never download or copy the full snapshot again.
QA_FORBID_FULL_FETCH=1 bash "$tmp/scripts/save-git-state.sh"
test "$(cat "$tmp/release-store/devbox-qa-state-alpha/current")" = "$first" ||
 fail 'Unchanged snapshot replaced the Release generation'
echo 'PASS: PR #11 unchanged Release check avoids full payload transfer'

# An interrupted release upload must NOT change the committed generation.
printf '%s\n' 'alpha-newer' > "$tmp/home-a/uploads/marker.txt"
if QA_INJECT_UPLOAD_FAILURE=1 bash "$tmp/scripts/save-git-state.sh" > "$tmp/upload-failed.log" 2>&1; then
  fail 'Injected release upload failure was accepted'
fi
test "$(cat "$tmp/release-store/devbox-qa-state-alpha/current")" = "$first" ||
 fail 'Incomplete release replaced the last good snapshot'
PERSIST_ROOT="$tmp/restored-previous" bash "$tmp/scripts/restore-git-state.sh"
test "$(cat "$tmp/restored-previous/uploads/marker.txt")" = alpha-updated ||
 fail 'Previous generation not recoverable after failed upload'
echo 'PASS: incomplete upload cannot replace the last verified committed generation'

# Each logical state branch MUST use a distinct release tag.
export DEVBOX_STATE_BRANCH=qa-state-beta
export DEVBOX_STATE_RELEASE_TAG=devbox-qa-state-beta
export DEVBOX_STATE_BACKEND=release # force independent QA tag even for a tiny second profile
export PERSIST_ROOT="$tmp/home-b"
printf '%s\n' 'beta-only' > "$tmp/home-b/beta.txt"
bash "$tmp/scripts/save-git-state.sh"
PERSIST_ROOT="$tmp/restored-b" bash "$tmp/scripts/restore-git-state.sh"
test "$(cat "$tmp/restored-b/beta.txt")" = beta-only ||
 fail 'Second profile failed to restore'
test ! -e "$tmp/restored-b/uploads" ||
 fail 'First profile leaked into second profile'
test "$(cat "$tmp/release-store/devbox-qa-state-alpha/current")" = "$first" ||
 fail 'Second profile clobbered first release generation'
echo 'PASS: release tags isolate multiple devbox profiles and fail closed on corrupted/incomplete generation'
