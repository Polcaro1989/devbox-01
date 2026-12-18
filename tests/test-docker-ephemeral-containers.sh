#!/usr/bin/env bash
# Regression & progression: ephemeral/--rm Docker containers disappearing during
# final quiescence or restore must not abort state capture or overwrite safety.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d /tmp/devbox-docker-ephemeral.XXXXXX)"
trap 'rm -rf "$tmp"' EXIT

mkdir -p "$tmp/bin"

if [[ "$(uname -s)" == MINGW* || "$(uname -s)" == MSYS* ]]; then
  cat > "$tmp/bin/sha256sum" <<'MOCK'
#!/usr/bin/env bash
for arg in "$@"; do
  if [[ "$arg" == -c || "$arg" == --check ]]; then
    exec /usr/bin/sha256sum "$@"
  fi
done
exec /usr/bin/sha256sum --text "$@"
MOCK
  cat > "$tmp/bin/mountpoint" <<'MOCK'
#!/usr/bin/env bash
exit 1
MOCK
fi

cat > "$tmp/bin/systemctl" <<'MOCK'
#!/usr/bin/env bash
case "$1" in
  is-active) test -f "$MOCK_ACTIVE" ;;
  stop) rm -f "$MOCK_ACTIVE" ;;
  start) touch "$MOCK_ACTIVE" ;;
  *) exit 1 ;;
esac
MOCK

cat > "$tmp/bin/docker" <<'MOCK'
#!/usr/bin/env bash
cmd="${1:-}"
shift || true
case "$cmd" in
  info)
    exit 0
    ;;
  ps)
    if [[ "${1:-}" == '--format' ]]; then
      printf '%b' "${MOCK_PS_NAMES:-}"
    else
      printf '%b' "${MOCK_PS_IDS:-}"
    fi
    ;;
  stop)
    echo "docker stop $*" >> "$MOCK_DOCKER_LOG"
    for arg in "$@"; do
      if [[ "$arg" == '3052d49a2817' || "$arg" == 'vanished-id' ]]; then
        touch "$MOCK_GONE_DIR/$arg"
      fi
    done
    case "${MOCK_STOP_MODE:-ok}" in
      ok) exit 0 ;;
      vanished-only)
        echo 'Error response from daemon: No such container: vanished-id' >&2
        exit 1
        ;;
      mixed-error)
        echo 'Error response from daemon: No such container: vanished-id' >&2
        echo 'Cannot connect to the Docker daemon at unix:///var/run/docker.sock. Is the daemon running?' >&2
        exit 1
        ;;
      *) exit 1 ;;
    esac
    ;;
  inspect)
    fmt=''
    target=''
    while (( $# > 0 )); do
      case "$1" in
        --format) fmt="${2:-}"; shift 2 ;;
        *) target="$1"; shift ;;
      esac
    done
    if [[ -n "$target" && -f "$MOCK_GONE_DIR/$target" ]]; then
      echo "error: no such object: $target" >&2
      exit 1
    fi
    case "${target}:${fmt}" in
      app-id:{{.Name}}) echo '/app' ;;
      app-id:{{.HostConfig.AutoRemove}}) echo 'false' ;;
      app-id:{{.State.ExitCode}}) echo '0' ;;
      3052d49a2817:{{.Name}}) echo '/ephemeral_job' ;;
      3052d49a2817:{{.HostConfig.AutoRemove}}) echo 'true' ;;
      3052d49a2817:{{.State.ExitCode}}) echo '0' ;;
      vanished-id:{{.Name}}) echo '/vanished_job' ;;
      vanished-id:{{.HostConfig.AutoRemove}}) echo 'false' ;;
      db-id:{{.Name}}) echo '/db' ;;
      db-id:{{.HostConfig.AutoRemove}}) echo 'false' ;;
      db-id:{{.State.ExitCode}}) echo '137' ;;
      *)
        echo "error: no such object: $target" >&2
        exit 1
        ;;
    esac
    ;;
  start)
    name="${1:-}"
    echo "docker start $name" >> "$MOCK_DOCKER_LOG"
    if [[ "$name" == 'gone_ephemeral' ]]; then
      echo "error: no such object: $name" >&2
      exit 1
    fi
    if [[ "${MOCK_START_FAIL:-0}" == '1' && "$name" == 'app' ]]; then
      echo 'Bind for 0.0.0.0:8080 failed: port is already allocated' >&2
      exit 1
    fi
    exit 0
    ;;
  *)
    exit 1
    ;;
esac
MOCK
chmod +x "$tmp/bin/"*
export PATH="$tmp/bin:$PATH"

# 1. Regression: --rm container disappears after docker stop (exact 3052d49a2817 pattern).
case1="$tmp/case1"
mkdir -p "$case1/root/var/lib/docker/volumes/app/_data" "$case1/state" "$case1/gone"
printf 'app-data-v1\n' > "$case1/root/var/lib/docker/volumes/app/_data/data.txt"
export MOCK_ACTIVE="$case1/active" MOCK_GONE_DIR="$case1/gone" MOCK_DOCKER_LOG="$case1/docker.log"
export MOCK_PS_NAMES='app\nephemeral_job\n'
export MOCK_PS_IDS='app-id\n3052d49a2817\n'
export MOCK_STOP_MODE='ok'
export MOCK_START_FAIL='0'
touch "$MOCK_ACTIVE"
DEVBOX_MACHINE_ROOT="$case1/root" DEVBOX_DOCKER_SERVICE_CONTROL=1 DEVBOX_FINAL_SAVE=1 DEVBOX_INCREMENTAL_BACKEND=1 \
  bash "$root/scripts/docker-engine-state.sh" save "$case1/state"
test -f "$case1/state/engine.tar"
(cd "$case1/state" && sha256sum -c engine.sha256 >/dev/null)
test "$(cat "$case1/state/running-containers.txt")" = 'app'
echo 'PASS: auto-removed (--rm) container vanishing after docker stop does not fail final save'

# 2. Regression: container vanishes during docker stop with "No such container" only.
case2="$tmp/case2"
mkdir -p "$case2/root/var/lib/docker/volumes/app/_data" "$case2/state" "$case2/gone"
printf 'app-data-v2\n' > "$case2/root/var/lib/docker/volumes/app/_data/data.txt"
export MOCK_ACTIVE="$case2/active" MOCK_GONE_DIR="$case2/gone" MOCK_DOCKER_LOG="$case2/docker.log"
export MOCK_PS_NAMES='app\nvanished_job\n'
export MOCK_PS_IDS='app-id\nvanished-id\n'
export MOCK_STOP_MODE='vanished-only'
touch "$MOCK_ACTIVE"
DEVBOX_MACHINE_ROOT="$case2/root" DEVBOX_DOCKER_SERVICE_CONTROL=1 DEVBOX_FINAL_SAVE=1 DEVBOX_INCREMENTAL_BACKEND=1 \
  bash "$root/scripts/docker-engine-state.sh" save "$case2/state"
test -f "$case2/state/engine.tar"
test "$(cat "$case2/state/running-containers.txt")" = 'app'
echo 'PASS: save tolerates No such container errors from docker stop when no other error exists'

# 3. Regression: mixed missing + daemon error on docker stop must fail closed.
case3="$tmp/case3"
mkdir -p "$case3/root/var/lib/docker/volumes/app/_data" "$case3/state" "$case3/gone"
export MOCK_ACTIVE="$case3/active" MOCK_GONE_DIR="$case3/gone" MOCK_DOCKER_LOG="$case3/docker.log"
export MOCK_PS_NAMES='app\nvanished_job\n'
export MOCK_PS_IDS='app-id\nvanished-id\n'
export MOCK_STOP_MODE='mixed-error'
touch "$MOCK_ACTIVE"
if DEVBOX_MACHINE_ROOT="$case3/root" DEVBOX_DOCKER_SERVICE_CONTROL=1 DEVBOX_FINAL_SAVE=1 DEVBOX_INCREMENTAL_BACKEND=1 \
  bash "$root/scripts/docker-engine-state.sh" save "$case3/state" 2>"$case3/err.log"; then
  echo 'FAIL: mixed docker stop failure unexpectedly succeeded' >&2
  exit 1
fi
test ! -f "$case3/state/engine.tar"
grep -Fq 'Cannot connect to the Docker daemon' "$case3/err.log"
echo 'PASS: mixed missing + real daemon error on docker stop fails closed'

# 4. Regression: forced ExitCode=137 still fails closed even if --rm vanishes in same save.
case4="$tmp/case4"
mkdir -p "$case4/root/var/lib/docker/volumes/db/_data" "$case4/state" "$case4/gone"
export MOCK_ACTIVE="$case4/active" MOCK_GONE_DIR="$case4/gone" MOCK_DOCKER_LOG="$case4/docker.log"
export MOCK_PS_NAMES='db\nephemeral_job\n'
export MOCK_PS_IDS='db-id\n3052d49a2817\n'
export MOCK_STOP_MODE='ok'
touch "$MOCK_ACTIVE"
if DEVBOX_MACHINE_ROOT="$case4/root" DEVBOX_DOCKER_SERVICE_CONTROL=1 DEVBOX_FINAL_SAVE=1 DEVBOX_INCREMENTAL_BACKEND=1 \
  bash "$root/scripts/docker-engine-state.sh" save "$case4/state" 2>"$case4/err.log"; then
  echo 'FAIL: ExitCode=137 accepted when ephemeral container also vanished' >&2
  exit 1
fi
test ! -f "$case4/state/engine.tar"
test "$(cat "$case4/state/forced-containers.txt")" = 'db'
grep -qx 'docker start db' "$case4/docker.log"
if grep -qx 'docker start ephemeral_job' "$case4/docker.log"; then
  echo 'FAIL: rollback restart attempted to start auto-removed ephemeral container' >&2
  exit 1
fi
echo 'PASS: ExitCode=137 still fails closed and only restarts non-ephemeral containers'

# 5. Progression: restore skips missing ephemeral container in running-containers.txt and starts app.
case5="$tmp/case5"
mkdir -p "$case5/dst" "$case5/state" "$case5/gone"
cp -a "$case1/state/." "$case5/state/"
printf 'gone_ephemeral\napp\n' > "$case5/state/running-containers.txt"
export MOCK_ACTIVE="$case5/active" MOCK_GONE_DIR="$case5/gone" MOCK_DOCKER_LOG="$case5/docker.log"
export MOCK_START_FAIL='0'
touch "$MOCK_ACTIVE"
DEVBOX_MACHINE_ROOT="$case5/dst" DEVBOX_DOCKER_SERVICE_CONTROL=1 DEVBOX_INCREMENTAL_BACKEND=1 \
  bash "$root/scripts/docker-engine-state.sh" restore "$case5/state"
test "$(cat "$case5/dst/var/lib/docker/volumes/app/_data/data.txt")" = 'app-data-v1'
grep -qx 'docker start app' "$case5/docker.log"
echo 'PASS: restore skips missing ephemeral container and starts surviving workloads'

# 6. Progression: restore still fails closed on real docker start failure.
case6="$tmp/case6"
mkdir -p "$case6/dst" "$case6/state" "$case6/gone"
cp -a "$case1/state/." "$case6/state/"
printf 'app\n' > "$case6/state/running-containers.txt"
export MOCK_ACTIVE="$case6/active" MOCK_GONE_DIR="$case6/gone" MOCK_DOCKER_LOG="$case6/docker.log"
export MOCK_START_FAIL='1'
touch "$MOCK_ACTIVE"
if DEVBOX_MACHINE_ROOT="$case6/dst" DEVBOX_DOCKER_SERVICE_CONTROL=1 DEVBOX_INCREMENTAL_BACKEND=1 \
  bash "$root/scripts/docker-engine-state.sh" restore "$case6/state" 2>"$case6/err.log"; then
  echo 'FAIL: real docker start port conflict unexpectedly succeeded on restore' >&2
  exit 1
fi
grep -Fq 'port is already allocated' "$case6/err.log"
echo 'PASS: restore still fails closed on real docker start errors'
