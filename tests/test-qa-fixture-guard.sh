#!/usr/bin/env bash
# Security regression: QA fixture is opt-in, never writes production branches.
set -Eeuo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
script="$root/scripts/qa-real-restart-fixture.sh"
guarded_fail() {
  if "$@" >/dev/null 2>&1; then
    echo 'FAIL: unsafe QA database fixture permission accepted' >&2
    exit 1
  fi
}
guarded_fail env DEVBOX_NAME=devbox-qa-safe DEVBOX_STATE_BRANCH=qa-recovery DEVBOX_SESSION_SECONDS=5 DEVBOX_QA_FIXTURE=0 bash "$script" seed
guarded_fail env DEVBOX_NAME=devbox-01 DEVBOX_STATE_BRANCH=container_wordpress_2027 DEVBOX_SESSION_SECONDS=5 DEVBOX_QA_FIXTURE=1 bash "$script" seed
guarded_fail env DEVBOX_NAME=devbox-qa-safe DEVBOX_STATE_BRANCH=container_wordpress_2027 DEVBOX_SESSION_SECONDS=5 DEVBOX_QA_FIXTURE=1 bash "$script" seed
guarded_fail env DEVBOX_NAME=devbox-qa-safe DEVBOX_STATE_BRANCH=qa-recovery DEVBOX_SESSION_SECONDS=19800 DEVBOX_QA_FIXTURE=1 bash "$script" seed
grep -Fq 'docker run -d --init' "$script"
grep -Fq 'signal.signal(signal.SIGTERM' "$script"
echo 'PASS: Docker worker has init process and graceful SIGTERM handler'
echo 'PASS: fixture cannot run without explicit opt-in, short cycle, QA identity and QA state branch'
