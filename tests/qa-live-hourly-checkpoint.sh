#!/usr/bin/env bash
# QA only: real periodic Docker checkpoint on disposable GitHub Actions runner.
set -Eeuo pipefail
[[ "${GITHUB_REF_NAME:-}" == 'qa/e2e-5h30-20261209' ]] || { echo 'Wrong QA branch' >&2; exit 1; }
[[ "${DEVBOX_STATE_BRANCH:-}" == 'qa-e2e-5h30-state-20261209' ]] || { echo 'Wrong QA state branch' >&2; exit 1; }
[[ "${DEVBOX_FINAL_SAVE:-}" == 0 ]] || { echo 'Not a periodic checkpoint' >&2; exit 1; }
root="${PERSIST_ROOT:?}"
mkdir -p "$root/site"
n=0
if [[ -f "$root/site/checkpoint-count.txt" ]]; then n="$(cat "$root/site/checkpoint-count.txt")"; fi
[[ "$n" =~ ^[0-9]$ ]] || { echo 'Invalid checkpoint counter' >&2; exit 1; }
n=$((n+1))
printf '%s\n' "$n" > "$root/site/checkpoint-count.txt"
printf 'qa-hour-%s\n' "$n" > "$root/site/site-state.txt"
printf 'volume-hour-%s\n' "$n" | docker exec -i qa-lifecycle-5h30-container sh -c 'cat > /data/checkpoint.txt'
(cd "$root/site" && sha256sum site-origin.txt site-state.txt checkpoint-count.txt > site-hash.sha256)
bash scripts/save-git-state.sh
# Periodic full-engine save must restart services and the same volume.
docker inspect -f '{{.State.Running}}' qa-lifecycle-5h30-container | grep -Fx true
test "$(docker exec qa-lifecycle-5h30-container cat /data/checkpoint.txt)" = "volume-hour-$n"
echo "PASS: REAL hourly checkpoint #$n: Docker stopped, encrypted, published, restarted, and volume verified"
