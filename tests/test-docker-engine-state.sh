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

# Reproduce the final-save failure from a Docker port conflict. All services
# are mocked, while archive creation, encryption, Git push and restore are real.
(
  mock="$tmp/final-mock"
  mkdir -p "$mock/bin" "$mock/root/var/lib/docker/volumes/wp/_data" "$mock/home"
  printf 'wordpress-state-after-edit\n' > "$mock/root/var/lib/docker/volumes/wp/_data/content"
  export MOCK_ENGINE_LOG="$mock/engine.log"
  export MOCK_ENGINE_ACTIVE="$mock/active"
  touch "$MOCK_ENGINE_ACTIVE"
  cat > "$mock/bin/systemctl" <<'MOCK'
#!/usr/bin/env bash
case "$1" in
  is-active) test -f "$MOCK_ENGINE_ACTIVE" ;;
  stop)
    printf 'systemctl %s\n' "$*" >> "$MOCK_ENGINE_LOG"
    if [[ "${MOCK_STOP_FAIL:-0}" == 1 ]]; then exit 1; fi
    rm -f "$MOCK_ENGINE_ACTIVE" ;;
  start) printf 'systemctl %s\n' "$*" >> "$MOCK_ENGINE_LOG"; touch "$MOCK_ENGINE_ACTIVE" ;;
  *) exit 1 ;;
esac
MOCK
  cat > "$mock/bin/docker" <<'MOCK'
#!/usr/bin/env bash
case "$1" in
  ps)
    if [[ "$2" == "--format" ]]; then printf 'wordpress\n'; else printf 'wp-id\n'; fi ;;
  stop) printf 'docker stop\n' >> "$MOCK_ENGINE_LOG" ;;
  inspect) printf '0\n' ;;
  info) exit 0 ;;
  start)
    printf 'docker start\n' >> "$MOCK_ENGINE_LOG"
    if [[ "${MOCK_START_OK:-0}" != 1 ]]; then
      echo 'Bind for 0.0.0.0:8080 failed: port is already allocated' >&2
      exit 1
    fi ;;
  *) exit 1 ;;
esac
MOCK
  chmod +x "$mock/bin/"*
  export PATH="$mock/bin:$PATH"
  export DEVBOX_MACHINE_ROOT="$mock/root"
  export DEVBOX_DOCKER_SERVICE_CONTROL=1
  export DEVBOX_FINAL_SAVE=1
  export PERSIST_ROOT="$mock/home"
  export DEVBOX_STATE_BRANCH=qa-final-conflict
  export DEVBOX_STATE_REMOTE_URL="$mock/remote.git"
  export PERSIST_LOCK_FILE="$mock/save.lock"
  git init -q --bare "$DEVBOX_STATE_REMOTE_URL"
  bash "$root/scripts/save-git-state.sh"
  saved_ref="$(git --git-dir="$DEVBOX_STATE_REMOTE_URL" rev-parse refs/heads/qa-final-conflict)"
  test "$(git --git-dir="$DEVBOX_STATE_REMOTE_URL" rev-list --count "$saved_ref")" = 1
  git --git-dir="$DEVBOX_STATE_REMOTE_URL" show qa-final-conflict:metadata.txt | grep -q '^chunks='
  grep -q 'docker stop' "$MOCK_ENGINE_LOG"
  if grep -Eq '^docker start|^systemctl start' "$MOCK_ENGINE_LOG"; then
    echo 'FAIL: final save restarted the stopped engine or containers' >&2
    exit 1
  fi
  (cd "$PERSIST_ROOT/.devbox-system-state/docker-engine" && sha256sum -c engine.sha256)
  echo 'PASS: final snapshot reaches Git without restarting Docker on a terminating machine'

  # Failure to quiesce must not publish a potentially inconsistent snapshot.
  touch "$MOCK_ENGINE_ACTIVE"
  export MOCK_STOP_FAIL=1
  printf 'unsafe-change\n' > "$mock/root/var/lib/docker/volumes/wp/_data/content"
  if bash "$root/scripts/save-git-state.sh"; then
    echo 'FAIL: an unquiesced engine was accepted' >&2; exit 1
  fi
  test "$(git --git-dir="$DEVBOX_STATE_REMOTE_URL" rev-parse refs/heads/qa-final-conflict)" = "$saved_ref"
  unset MOCK_STOP_FAIL
  echo 'PASS: failed quiesce preserves last verified remote snapshot'

  # Restore the actual encrypted final snapshot into a separate machine root.
  export DEVBOX_DOCKER_SERVICE_CONTROL=0
  export DEVBOX_MACHINE_ROOT="$mock/restored-machine"
  export PERSIST_ROOT="$mock/restored-home"
  mkdir -p "$DEVBOX_MACHINE_ROOT"
  bash "$root/scripts/restore-git-state.sh"
  test "$(cat "$DEVBOX_MACHINE_ROOT/var/lib/docker/volumes/wp/_data/content")" = wordpress-state-after-edit
  echo 'PASS: encrypted final snapshot restores the exact WordPress volume fixture'

  # Ordinary non-final save still resumes a healthy engine.
  export DEVBOX_DOCKER_SERVICE_CONTROL=1
  export DEVBOX_MACHINE_ROOT="$mock/root"
  export DEVBOX_FINAL_SAVE=0 MOCK_START_OK=1
  touch "$MOCK_ENGINE_ACTIVE"
  : > "$MOCK_ENGINE_LOG"
  bash "$root/scripts/docker-engine-state.sh" save "$mock/online"
  grep -q '^systemctl start' "$MOCK_ENGINE_LOG"
  grep -q '^docker start' "$MOCK_ENGINE_LOG"
  echo 'PASS: non-final save still resumes running containers'
)

# A large engine listing must be consumed completely before replacing restored
# paths; grep -q on a streaming tar listing can cause SIGPIPE under pipefail.
(
  source_root="$tmp/large-engine-source"
  dest_root="$tmp/large-engine-target"
  large_state="$tmp/large-engine-state"
  mkdir -p "$source_root/var/lib/docker/volumes/wp/_data" "$dest_root/var/lib/docker"
  printf 'stale-runner-data\n' > "$dest_root/var/lib/docker/stale"
  python3 - "$source_root/var/lib/docker/volumes/wp/_data" <<'PY'
from pathlib import Path
import sys
p = Path(sys.argv[1])
for i in range(3000):
    (p / f"snapshot-entry-{i:04d}-long-name-for-tar-listing.txt").touch()
PY
  DEVBOX_MACHINE_ROOT="$source_root" DEVBOX_DOCKER_SERVICE_CONTROL=0 bash "$root/scripts/docker-engine-state.sh" save "$large_state"
  DEVBOX_MACHINE_ROOT="$dest_root" DEVBOX_DOCKER_SERVICE_CONTROL=0 bash "$root/scripts/docker-engine-state.sh" restore "$large_state"
  test ! -e "$dest_root/var/lib/docker/stale"
  test -e "$dest_root/var/lib/docker/volumes/wp/_data/snapshot-entry-2999-long-name-for-tar-listing.txt"
  echo 'PASS: large Docker snapshot replaces stale runner paths without SIGPIPE'
)
