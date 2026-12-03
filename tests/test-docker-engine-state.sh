#!/usr/bin/env bash
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d /tmp/devbox-docker-engine-state.XXXXXX)"
trap 'rm -rf "$tmp"' EXIT
src="$tmp/source"
dst="$tmp/dest"
state="$tmp/state"
mkdir -p "$src/var/lib/docker/volumes/demo/_data" "$src/var/lib/containerd/io.containerd.snapshotter.v1.overlayfs" "$src/etc/docker" "$dst"
printf 'db-row=42\n' > "$src/var/lib/docker/volumes/demo/_data/data.txt"
printf 'image-metadata\n' > "$src/var/lib/docker/image-marker"
printf 'containerd-snapshot\n' > "$src/var/lib/containerd/snapshot-marker"
printf '{"log-driver":"json-file"}\n' > "$src/etc/docker/daemon.json"
DEVBOX_MACHINE_ROOT="$src" DEVBOX_DOCKER_SERVICE_CONTROL=0 bash "$root/scripts/docker-engine-state.sh" save "$state"
test -f "$state/engine.tar.zst"
test -f "$state/engine.sha256"
test -f "$state/running-containers.txt"
rm -rf "$src"
mkdir -p "$dst"
DEVBOX_MACHINE_ROOT="$dst" DEVBOX_DOCKER_SERVICE_CONTROL=0 bash "$root/scripts/docker-engine-state.sh" restore "$state"
test "$(cat "$dst/var/lib/docker/volumes/demo/_data/data.txt")" = 'db-row=42'
test "$(cat "$dst/var/lib/docker/image-marker")" = 'image-metadata'
test "$(cat "$dst/var/lib/containerd/snapshot-marker")" = 'containerd-snapshot'
test "$(cat "$dst/etc/docker/daemon.json")" = '{"log-driver":"json-file"}'
echo 'PASS: Docker engine state snapshot preserves Docker and containerd persistent data'

# Integration through the encrypted machine snapshot, using disposable roots only.
home_src="$tmp/home-src"
home_dst="$tmp/home-dst"
machine_src="$tmp/machine-src"
machine_dst="$tmp/machine-dst"
bare="$tmp/state.git"
mkdir -p "$home_src/project" "$machine_src/var/lib/docker/volumes/integration/_data" "$machine_src/var/lib/containerd" "$machine_src/etc/docker"
printf 'home-state\n' > "$home_src/project/marker.txt"
printf 'volume-state\n' > "$machine_src/var/lib/docker/volumes/integration/_data/value.txt"
printf 'containerd-state\n' > "$machine_src/var/lib/containerd/value.txt"
printf '{}\n' > "$machine_src/etc/docker/daemon.json"
git init -q --bare "$bare"
export DEVBOX_STATE_REMOTE_URL="$bare"
export DEVBOX_STATE_PASSWORD='ci-only-full-engine-integration-password'
export DEVBOX_STATE_BRANCH='qa-engine'
export DEVBOX_STATE_BACKEND='git'
export DEVBOX_STATE_MAX_BYTES='100000000'
export DEVBOX_STATE_CHUNK_BYTES='16K'
export PERSIST_LOCK_FILE="$tmp/integration.lock"
export PERSIST_EXCLUDES_FILE="$root/scripts/state-excludes.txt"
export DEVBOX_FULL_DOCKER_STATE=1
export DEVBOX_DOCKER_SERVICE_CONTROL=0
export DEVBOX_MACHINE_ROOT="$machine_src"
export PERSIST_ROOT="$home_src"
bash "$root/scripts/save-git-state.sh"
rm -rf "$home_src" "$machine_src"
mkdir -p "$machine_dst"
export PERSIST_ROOT="$home_dst"
export DEVBOX_MACHINE_ROOT="$machine_dst"
bash "$root/scripts/restore-git-state.sh"
test "$(cat "$home_dst/project/marker.txt")" = 'home-state'
test "$(cat "$machine_dst/var/lib/docker/volumes/integration/_data/value.txt")" = 'volume-state'
test "$(cat "$machine_dst/var/lib/containerd/value.txt")" = 'containerd-state'
echo 'PASS: encrypted machine snapshot integrates Docker engine state end-to-end'
