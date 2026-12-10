#!/usr/bin/env bash
set -Eeuo pipefail
cd "$(dirname "$0")/.."

work="$(mktemp -d)"
trap 'sudo rm -rf "$work"' EXIT
source_root="$work/source"
mkdir -p "$source_root/private" "$work/out"
printf 'root-owned-state\n' | sudo tee "$source_root/private/tailscaled.state" >/dev/null
sudo chown root:root "$source_root/private/tailscaled.state"
sudo chmod 600 "$source_root/private/tailscaled.state"
printf './never-match\n' > "$work/excludes"

if tar -cpf "$work/unprivileged.tar" --anchored --exclude-from="$work/excludes" -C "$source_root" . 2>/dev/null; then
  echo 'FAIL: unprivileged fixture unexpectedly archived root-only state' >&2
  exit 1
fi

DEVBOX_ARCHIVE_PRIVILEGED_READ=1 bash scripts/archive-persistent-root.sh plain "$source_root" "$work/excludes" "$work/out/state.tar" 1

test -r "$work/out/state.tar"
test "$(stat -c '%u:%g' "$work/out/state.tar")" = "$(id -u):$(id -g)"
mkdir "$work/restore"
tar -xf "$work/out/state.tar" -C "$work/restore"
test "$(cat "$work/restore/private/tailscaled.state")" = root-owned-state
echo 'PASS: helper archives root-owned persistent state without changing source ownership.'

bare="$work/state.git"
git init -q --bare "$bare"
export DEVBOX_STATE_REMOTE_URL="$bare"
export DEVBOX_STATE_PASSWORD='ci-only-root-state-password-not-a-real-secret'
export DEVBOX_STATE_BRANCH='root-owned-state'
export DEVBOX_STATE_BACKEND='git'
export DEVBOX_STATE_MAX_BYTES='100000000'
export DEVBOX_ARCHIVE_PRIVILEGED_READ=1
export PERSIST_ROOT="$source_root"
export PERSIST_EXCLUDES_FILE="$work/excludes"
export PERSIST_LOCK_FILE="$work/save.lock"
export DEVBOX_FULL_DOCKER_STATE=0

bash scripts/save-git-state.sh

restored="$work/full-restore"
export PERSIST_ROOT="$restored"
bash scripts/restore-git-state.sh
test "$(cat "$restored/private/tailscaled.state")" = root-owned-state

echo 'PASS: full save/restore pipeline preserves root-owned Tailscale state.'
