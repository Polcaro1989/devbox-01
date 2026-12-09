#!/usr/bin/env bash
# TDD: non-disruptive snapshot keeps diverse Docker workloads alive.
set -Eeuo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
export QA_SOURCE="$tmp/source" QA_VIEW="$tmp/view" QA_LOG="$tmp/docker.log"
mkdir -p "$tmp/bin" "$QA_SOURCE/var/lib/docker/volumes/wp/_data" "$QA_SOURCE/var/lib/docker/volumes/dotnet/_data" "$QA_SOURCE/var/lib/docker/volumes/python/_data" "$QA_SOURCE/var/lib/containerd"
printf 'wp-v1\n' > "$QA_SOURCE/var/lib/docker/volumes/wp/_data/content"
printf 'dotnet-v1\n' > "$QA_SOURCE/var/lib/docker/volumes/dotnet/_data/content"
printf 'python-v1\n' > "$QA_SOURCE/var/lib/docker/volumes/python/_data/content"

cat > "$tmp/bin/docker" <<'MOCK'
#!/usr/bin/env bash
case "$1" in
  info) exit 0 ;;
  ps) printf 'wp-container\ndotnet-container\npython-container\n' ;;
  *) echo "$*" >> "$QA_LOG"; exit 98 ;;
esac
MOCK
cat > "$tmp/bin/systemctl" <<'MOCK'
#!/usr/bin/env bash
case "$1" in
  is-active) exit 0 ;;
  *) echo "$*" >> "$QA_LOG"; exit 99 ;;
esac
MOCK
cat > "$tmp/cow.sh" <<'MOCK'
#!/usr/bin/env bash
case "$1" in
  begin)
    if [[ "${QA_FAIL_HOT:-0}" == 1 ]]; then exit 77; fi
    mkdir -p "$QA_VIEW/var/lib/docker" "$QA_VIEW/var/lib/containerd"
    cp -a "$QA_SOURCE/var/lib/docker/." "$QA_VIEW/var/lib/docker/"
    echo "$QA_VIEW"
    ;;
  end)
    rm -rf "$2"
    ;;
  *) exit 2 ;;
esac
MOCK
chmod +x "$tmp/bin/"* "$tmp/cow.sh"
export PATH="$tmp/bin:$PATH"
export DEVBOX_MACHINE_ROOT="$QA_SOURCE"
export DEVBOX_COW_SCRIPT="$tmp/cow.sh"
export DEVBOX_DOCKER_SERVICE_CONTROL=1
export DEVBOX_FINAL_SAVE=0
bash "$root/scripts/docker-engine-state.sh" hot-save "$tmp/snapshot"
test -f "$tmp/snapshot/engine.tar.zst"
test ! -s "$QA_LOG"
test ! -e "$QA_VIEW"
printf 'wp-after-capture\n' > "$QA_SOURCE/var/lib/docker/volumes/wp/_data/content"
export DEVBOX_MACHINE_ROOT="$tmp/restored"
mkdir -p "$DEVBOX_MACHINE_ROOT"
export DEVBOX_DOCKER_SERVICE_CONTROL=0
bash "$root/scripts/docker-engine-state.sh" restore "$tmp/snapshot"
test "$(cat "$DEVBOX_MACHINE_ROOT/var/lib/docker/volumes/wp/_data/content")" = wp-v1
test "$(cat "$DEVBOX_MACHINE_ROOT/var/lib/docker/volumes/dotnet/_data/content")" = dotnet-v1
test "$(cat "$DEVBOX_MACHINE_ROOT/var/lib/docker/volumes/python/_data/content")" = python-v1
echo 'PASS: live Docker snapshot preserved three projects and never stopped any service'
if QA_FAIL_HOT=1 DEVBOX_MACHINE_ROOT="$QA_SOURCE" DEVBOX_DOCKER_SERVICE_CONTROL=1 bash "$root/scripts/docker-engine-state.sh" hot-save "$tmp/failed"; then
  echo 'FAIL: unavailable COW view accepted as successful checkpoint' >&2; exit 1
fi
test ! -s "$QA_LOG"
test ! -f "$tmp/failed/engine.tar.zst"
echo 'PASS: COW failure refuses checkpoint without stopping active workloads'
