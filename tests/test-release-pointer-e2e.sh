#!/usr/bin/env bash
# ATDD: retained Release generations referenced by immutable Git ancestry.
set -Eeuo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
fail(){ echo "FAIL: $*" >&2; exit 1; }
mkdir -p "$tmp/scripts" "$tmp/release-store" "$tmp/user"
cp "$root/scripts/"{state-common.sh,save-git-state.sh,archive-persistent-root.sh,restore-git-state.sh,state-excludes.txt,system-delta-state.sh,docker-engine-state.sh,docker-project-state.py} "$tmp/scripts/"
cat >> "$tmp/scripts/state-common.sh" <<'OVERRIDE'
state_has_gh_api() { return 0; }
OVERRIDE
cat > "$tmp/scripts/release_store.py" <<'PY'
#!/usr/bin/env python3
import os,pathlib,shutil,sys,uuid
cmd,tag,directory=sys.argv[1:4]
generation_arg=sys.argv[4] if len(sys.argv)>4 else ''
base=pathlib.Path(os.environ['QA_RELEASE_STORE_ROOT'])/tag
pointer=base/'current'
if cmd=='exists':
    sys.exit(0 if pointer.is_file() else 2)
if cmd=='publish':
    src=pathlib.Path(directory)
    files=sorted(p for p in src.iterdir() if p.is_file())
    assert {'content.sha256','manifest.sha256','metadata.txt'}<={p.name for p in files}
    generation=uuid.uuid4().hex
    dst=base/'generations'/generation
    dst.mkdir(parents=True)
    for n,p in enumerate(files):
        if os.environ.get('QA_FAIL_UPLOAD')=='1' and n==2:
            raise RuntimeError('injected upload failure')
        shutil.copy2(p,dst/p.name)
    new=base/'tmp-pointer'; new.write_text(generation); os.replace(new,pointer)
    print(generation)
elif cmd=='fetch':
    if os.environ.get('QA_FAIL_ON_PREFLIGHT_FETCH')=='1':
        raise RuntimeError('Full snapshot fetch forbidden during unchanged-save probe')
    generation=generation_arg or (pointer.read_text() if pointer.is_file() else '')
    if not generation:sys.exit(2)
    for p in (base/'generations'/generation).iterdir():
        shutil.copy2(p,pathlib.Path(directory)/p.name)
elif cmd=='digest':
    generation=pointer.read_text() if pointer.is_file() else ''
    if not generation:sys.exit(2)
    raw=(base/'generations'/generation/'content.sha256').read_text()
    assert raw.splitlines()[0].endswith('  snapshot.tar.zst')
    print(raw.split()[0])
else:
    raise ValueError('unknown operation')
PY

git init --bare -q "$tmp/recovery.git"
export QA_RELEASE_STORE_ROOT="$tmp/release-store"
export DEVBOX_STATE_REMOTE_URL="$tmp/recovery.git"
export DEVBOX_STATE_REPO=qa/synthetic-fixture-only
export DEVBOX_STATE_TOKEN=qa-token-only
export DEVBOX_STATE_PASSWORD=synthetic-only-strong-encryption-test-password
export DEVBOX_STATE_BACKEND=auto
export DEVBOX_STATE_BRANCH=qa-pointer-project
export DEVBOX_STATE_RELEASE_TAG=qa-pointer-release
export DEVBOX_STATE_COMMIT_RELEASE_POINTER=1
export DEVBOX_STATE_MAX_BYTES=1024
export DEVBOX_STATE_CHUNK_BYTES=1M
export DEVBOX_FULL_DOCKER_STATE=0
export PERSIST_ROOT="$tmp/user"
export PERSIST_LOCK_FILE="$tmp/save.lock"
export PERSIST_EXCLUDES_FILE="$root/scripts/state-excludes.txt"

head -c 40000 /dev/urandom > "$PERSIST_ROOT/fixture.bin"
printf 'hour-1\n' > "$PERSIST_ROOT/marker.txt"
bash "$tmp/scripts/save-git-state.sh"
git --git-dir="$tmp/recovery.git" cat-file -e refs/heads/qa-pointer-project
first="$(git --git-dir="$tmp/recovery.git" rev-parse refs/heads/qa-pointer-project)"
[[ "$(git --git-dir="$tmp/recovery.git" rev-list --count refs/heads/qa-pointer-project)" == 1 ]] || fail 'first commit'
git --git-dir="$tmp/recovery.git" show refs/heads/qa-pointer-project:release-pointer.txt >/dev/null || fail 'branch must store a Release pointer'

printf 'hour-2\n' > "$PERSIST_ROOT/marker.txt"
bash "$tmp/scripts/save-git-state.sh"
[[ "$(git --git-dir="$tmp/recovery.git" rev-list --count refs/heads/qa-pointer-project)" == 2 ]] || fail 'two commit history'
PERSIST_ROOT="$tmp/latest" bash "$tmp/scripts/restore-git-state.sh"
[[ "$(cat "$tmp/latest/marker.txt")" == 'hour-2' ]] || fail 'latest restore'
echo 'PASS: two Release-backed commits, latest data restored'

# PR #11: unchanged save must never fetch the full remote payload. A tiny
# manifest-only request is allowed, and zero extra Git commits is required.
export QA_FAIL_ON_PREFLIGHT_FETCH=1
bash "$tmp/scripts/save-git-state.sh"
unset QA_FAIL_ON_PREFLIGHT_FETCH
[[ "$(git --git-dir="$tmp/recovery.git" rev-list --count refs/heads/qa-pointer-project)" == 2 ]] ||
    fail 'Unchanged release state created an unwanted third commit'
echo 'PASS: PR #11 regression: no full Release snapshot re-download on digest check'

git --git-dir="$tmp/recovery.git" update-ref refs/heads/qa-pointer-older "$first"
DEVBOX_STATE_BRANCH=qa-pointer-older PERSIST_ROOT="$tmp/older" bash "$tmp/scripts/restore-git-state.sh"
[[ "$(cat "$tmp/older/marker.txt")" == 'hour-1' ]] || fail 'historical restore'
echo 'PASS: historical Git commit selects exact old Release generation'

printf 'hour-3-not-committed\n' > "$PERSIST_ROOT/marker.txt"
if QA_FAIL_UPLOAD=1 bash "$tmp/scripts/save-git-state.sh" > "$tmp/error.log" 2>&1; then
    fail 'interrupted upload wrongly succeeded'
fi
[[ "$(git --git-dir="$tmp/recovery.git" rev-list --count refs/heads/qa-pointer-project)" == 2 ]] || fail 'failed upload damaged Git history'
PERSIST_ROOT="$tmp/after-error" bash "$tmp/scripts/restore-git-state.sh"
[[ "$(cat "$tmp/after-error/marker.txt")" == 'hour-2' ]] || fail 'failed upload changed last-good state'
echo 'PASS: interrupted Release upload preserves last valid Git pointer and restore'
