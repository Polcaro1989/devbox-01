#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

for command_name in git tar zstd gpg sha256sum split flock; do
  command -v "$command_name" >/dev/null 2>&1 || fail "missing test dependency: $command_name"
done

tmp="$(mktemp -d /tmp/devbox-state-test.XXXXXX)"
trap 'rm -rf "$tmp"' EXIT

bare_repo="$tmp/state.git"
fixture="$tmp/home"
restored="$tmp/restored"
wrong_restore="$tmp/wrong-restore"
git init -q --bare "$bare_repo"
git --git-dir="$bare_repo" config uploadpack.allowFilter true
git --git-dir="$bare_repo" config uploadpack.allowReachableSHA1InWant true
mkdir -p "$fixture/projects/demo"

git -C "$fixture/projects/demo" init -q
git -C "$fixture/projects/demo" config user.email ci@example.invalid
git -C "$fixture/projects/demo" config user.name CI
printf 'base\n' > "$fixture/projects/demo/tracked.txt"
git -C "$fixture/projects/demo" add tracked.txt
git -C "$fixture/projects/demo" commit -q -m base

printf 'staged\n' > "$fixture/projects/demo/staged.txt"
git -C "$fixture/projects/demo" add staged.txt
printf 'modified\n' >> "$fixture/projects/demo/tracked.txt"
printf 'untracked\n' > "$fixture/projects/demo/untracked.txt"
ln -s tracked.txt "$fixture/projects/demo/tracked-link"
printf '#!/usr/bin/env bash\necho ok\n' > "$fixture/projects/demo/run.sh"
chmod 755 "$fixture/projects/demo/run.sh"
printf 'remove me\n' > "$fixture/obsolete.txt"
mkdir -p "$fixture/projects/demo/dist" "$fixture/projects/demo/node_modules/pkg" "$fixture/projects/demo/.venv/bin" "$fixture/.antigravity-ide-server/bin/runtime/node_modules/cookie"
printf 'dist-must-persist\n' > "$fixture/projects/demo/dist/app.js"
printf 'node-module-must-persist\n' > "$fixture/projects/demo/node_modules/pkg/index.js"
printf 'venv-must-persist\n' > "$fixture/projects/demo/.venv/bin/python-fixture"
printf 'cookie-runtime-must-persist\n' > "$fixture/.antigravity-ide-server/bin/runtime/node_modules/cookie/index.js"
for ephemeral_root in \
  .npm .nvm .dotnet .dotnet-actions .composer .cargo .rustup .cache/pip .local/share/pnpm .ghcup actions-runner
do
  mkdir -p "$fixture/$ephemeral_root"
  printf 'host-toolchain-must-not-persist\n' > "$fixture/$ephemeral_root/should-not-persist.txt"
done
printf 'runtime-log-must-not-persist\n' > "$fixture/tailscaled.log"
mkdir -p "$fixture/.config/devbox"
printf 'setting=true\n' > "$fixture/.config/devbox/settings.conf"

export DEVBOX_STATE_REMOTE_URL="$bare_repo"
export DEVBOX_STATE_PASSWORD='ci-only-state-password-not-a-real-secret'
export DEVBOX_STATE_BRANCH='devbox-state'
export DEVBOX_STATE_CHUNK_BYTES='16K'
export DEVBOX_STATE_MAX_BYTES='100000000'
export PERSIST_EXCLUDES_FILE="$ROOT_DIR/scripts/state-excludes.txt"
export PERSIST_LOCK_FILE="$tmp/state.lock"
export PERSIST_ROOT="$fixture"

bash scripts/save-git-state.sh
[[ -f "$fixture/obsolete.txt" ]] || fail 'test setup lost obsolete file before second snapshot'

rm "$fixture/obsolete.txt"
printf 'latest\n' > "$fixture/latest-only.txt"
bash scripts/save-git-state.sh

first_unchanged="$(git --git-dir="$bare_repo" rev-parse refs/heads/devbox-state)"
bash scripts/save-git-state.sh
[[ "$(git --git-dir="$bare_repo" rev-parse refs/heads/devbox-state)" == "$first_unchanged" ]] || fail 'unchanged snapshot was republished'
echo 'PASS: unchanged save retains exact commit'

commit_count="$(git --git-dir="$bare_repo" rev-list --count refs/heads/devbox-state)"
[[ "$commit_count" == '2' ]] || fail "state branch must preserve both verified generations, got $commit_count"
if ! git --git-dir="$bare_repo" cat-file -p refs/heads/devbox-state | grep -q '^parent '; then
  fail 'latest state commit must be linked to the previous verified generation'
fi

mapfile -t state_files < <(git --git-dir="$bare_repo" ls-tree -r --name-only refs/heads/devbox-state)
(( ${#state_files[@]} >= 4 )) || fail 'state branch contains too few files'
for state_file in "${state_files[@]}"; do
  case "$state_file" in
    content.sha256|manifest.sha256|metadata.txt|state.part-*) ;;
    *) fail "unexpected plaintext or unrelated file in state branch: $state_file" ;;
  esac
done

# Regression: fetching the previous digest must leave snapshot data blobs absent.
(
  source "$ROOT_DIR/scripts/state-common.sh"
  probe="$tmp/partial-probe"
  git init -q "$probe"
  git -C "$probe" remote add origin "file://$bare_repo"
  expected="$(git --git-dir="$bare_repo" show refs/heads/devbox-state:content.sha256 | awk 'NR==1 {print $1}')"
  actual="$(state_git_read_content_hash "$probe")"
  [[ "$actual" == "$expected" ]] || fail 'partial digest lookup returned wrong hash'
  missing="$(git -C "$probe" rev-list --objects --missing=print FETCH_HEAD)"
  for state_file in "${state_files[@]}"; do
    [[ "$state_file" == state.part-* ]] || continue
    blob="$(git --git-dir="$bare_repo" rev-parse "refs/heads/devbox-state:$state_file")"
    grep -Fxq "?$blob" <<< "$missing" || fail 'digest lookup downloaded a snapshot part'
  done
  echo 'PASS: digest-only fetch leaves all snapshot data blobs absent'
)

export PERSIST_ROOT="$restored"
original_snapshot="$(git --git-dir="$bare_repo" rev-parse refs/heads/devbox-state)"
bash scripts/restore-git-state.sh --audit
[[ ! -e "$PERSIST_ROOT" ]] || fail "audit modified the restore target"
[[ "$(git --git-dir="$bare_repo" rev-parse refs/heads/devbox-state)" == "$original_snapshot" ]] || fail "audit changed remote state"
bash scripts/restore-git-state.sh

[[ -f "$restored/latest-only.txt" ]] || fail 'latest-only file was not restored'
[[ ! -e "$restored/obsolete.txt" ]] || fail 'file deleted before newest save returned after restore'
[[ -x "$restored/projects/demo/run.sh" ]] || fail 'executable permission was not preserved'
[[ -L "$restored/projects/demo/tracked-link" ]] || fail 'symlink was not preserved'
[[ "$(readlink "$restored/projects/demo/tracked-link")" == 'tracked.txt' ]] || fail 'symlink target changed'
[[ -f "$restored/.config/devbox/settings.conf" ]] || fail 'user configuration was not restored'
[[ "$(cat "$restored/projects/demo/dist/app.js")" == 'dist-must-persist' ]] || fail 'nested dist directory was incorrectly excluded'
[[ "$(cat "$restored/projects/demo/node_modules/pkg/index.js")" == 'node-module-must-persist' ]] || fail 'nested node_modules directory was incorrectly excluded'
[[ "$(cat "$restored/projects/demo/.venv/bin/python-fixture")" == 'venv-must-persist' ]] || fail 'nested .venv directory was incorrectly excluded'
[[ "$(cat "$restored/.antigravity-ide-server/bin/runtime/node_modules/cookie/index.js")" == 'cookie-runtime-must-persist' ]] || fail 'Antigravity runtime dependency was incorrectly excluded'
for ephemeral_root in \
  .npm .nvm .dotnet .dotnet-actions .composer .cargo .rustup .cache/pip .local/share/pnpm .ghcup actions-runner
do
  [[ ! -e "$restored/$ephemeral_root" ]] || fail "host toolchain path was incorrectly persisted: $ephemeral_root"
done
[[ ! -e "$restored/tailscaled.log" ]] || fail 'Tailscale runtime log was incorrectly persisted'

status="$(git -C "$restored/projects/demo" status --porcelain)"
printf '%s\n' "$status" | grep -Fq 'A  staged.txt' || fail 'staged Git state was not preserved'
printf '%s\n' "$status" | grep -Fq ' M tracked.txt' || fail 'unstaged Git change was not preserved'
printf '%s\n' "$status" | grep -Fq '?? untracked.txt' || fail 'untracked Git file was not preserved'

export PERSIST_ROOT="$wrong_restore"
export DEVBOX_STATE_PASSWORD='wrong-password-for-negative-test'
if bash scripts/restore-git-state.sh >/dev/null 2>&1; then
  fail 'restore unexpectedly succeeded with the wrong encryption password'
fi

if bash scripts/restore-git-state.sh --audit >/dev/null 2>&1; then
  fail "audit accepted wrong encryption password"
fi
# Isolated state generation must not modify the previous snapshot.
old_commit="$(git --git-dir="$bare_repo" rev-parse refs/heads/devbox-state)"
export DEVBOX_STATE_BRANCH='brunch_2027'
export DEVBOX_STATE_PASSWORD='ci-only-new-state-password-not-a-real-secret'
export PERSIST_ROOT="$tmp/fresh-state"
if bash scripts/restore-git-state.sh --audit >/dev/null 2>&1; then
  fail "audit accepted missing snapshot"
fi
bash scripts/restore-git-state.sh
[[ ! -e "$PERSIST_ROOT/latest-only.txt" ]] || fail 'old snapshot leaked into fresh branch'
mkdir -p "$PERSIST_ROOT"
printf 'fresh state\n' > "$PERSIST_ROOT/new.txt"
bash scripts/save-git-state.sh
export PERSIST_ROOT="$tmp/fresh-restored"
bash scripts/restore-git-state.sh
[[ "$(cat "$PERSIST_ROOT/new.txt")" == 'fresh state' ]] || fail 'fresh snapshot restore failed'
[[ "$(git --git-dir="$bare_repo" rev-parse refs/heads/devbox-state)" == "$old_commit" ]] || fail 'previous snapshot branch changed'

# Corrupt the plaintext digest in the disposable local repository only.
git clone -q --branch brunch_2027 "$bare_repo" "$tmp/corrupt"
git -C "$tmp/corrupt" config user.email ci@example.invalid
git -C "$tmp/corrupt" config user.name CI
printf "%064d  snapshot.tar.zst\n" 0 > "$tmp/corrupt/content.sha256"
git -C "$tmp/corrupt" add content.sha256
git -C "$tmp/corrupt" commit -qm "test-only corrupt digest"
git -C "$tmp/corrupt" push -q origin brunch_2027
if bash scripts/restore-git-state.sh --audit >/dev/null 2>&1; then
  fail "audit accepted corrupted plaintext digest"
fi
echo 'PASS: Git-backed persistent state preserves working-tree state and recoverable Git history'
