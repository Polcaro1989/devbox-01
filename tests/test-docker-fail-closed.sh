#!/usr/bin/env bash
# Regression: failed/forced Docker quiescence must never publish an inconsistent snapshot.
set -Eeuo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin" "$tmp/root/var/lib/docker/volumes/project_a/_data" "$tmp/state"
printf 'critical-data\n' > "$tmp/root/var/lib/docker/volumes/project_a/_data/content"
export QA_ENGINE_LOG="$tmp/engine.log"
export QA_ENGINE_ACTIVE="$tmp/active"
touch "$QA_ENGINE_ACTIVE"
cat > "$tmp/bin/systemctl" <<'MOCK'
#!/usr/bin/env bash
case "$1" in
  is-active) test -f "$QA_ENGINE_ACTIVE" ;;
  stop) echo "stop $*" >> "$QA_ENGINE_LOG"; rm -f "$QA_ENGINE_ACTIVE" ;;
  start) echo "start $*" >> "$QA_ENGINE_LOG"; touch "$QA_ENGINE_ACTIVE" ;;
esac
MOCK
cat > "$tmp/bin/docker" <<'MOCK'
#!/usr/bin/env bash
case "$1" in
  ps)
    if [[ "$2" == '--format' ]]; then echo project_a_database; else echo container-a; fi ;;
  stop) echo 'docker stop' >> "$QA_ENGINE_LOG" ;;
  inspect)
    if [[ "$2" == '--format' && "$3" == '{{.State.ExitCode}}' ]]; then echo 137
    else echo /project_a_database; fi ;;
  info) exit 0 ;;
  start) echo "docker start $*" >> "$QA_ENGINE_LOG" ;;
  *) exit 1 ;;
esac
MOCK
chmod +x "$tmp/bin/"*
export PATH="$tmp/bin:$PATH"
export DEVBOX_MACHINE_ROOT="$tmp/root"
export DEVBOX_DOCKER_SERVICE_CONTROL=1
export DEVBOX_FINAL_SAVE=1
if bash "$root/scripts/docker-engine-state.sh" save "$tmp/state"; then
  echo 'FAIL: forced Docker termination accepted as consistent snapshot' >&2; exit 1
fi
test ! -f "$tmp/state/engine.tar.zst"
grep -q '^docker start' "$QA_ENGINE_LOG"
grep -q '^start ' "$QA_ENGINE_LOG"
echo 'PASS: forced Docker termination fails closed and attempts to restore runtime'
