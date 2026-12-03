#!/usr/bin/env bash
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
d="$(mktemp -d /tmp/devbox-docker-regression.XXXXXX)"
p="qa$(basename "$d" | tr '[:upper:]' '[:lower:]' | tr -cd 'a-z0-9')"
image="$p:qa"
cleanup() {
  for folder in "$d/source" "$d/restored"; do
    if [[ -f "$folder/compose.yaml" ]]; then
      docker compose -p "$p" -f "$folder/compose.yaml" down -v >/dev/null 2>&1 || true
    fi
  done
  docker image rm "$image" >/dev/null 2>&1 || true
  rm -rf "$d"
}
trap cleanup EXIT
mkdir -p "$d/source/.config/devbox"
printf '%s\tcompose.yaml\n' "$p" > "$d/source/.config/devbox/docker-projects.tsv"
printf 'FROM alpine:3.23\nRUN printf custom-image > /image-marker\n' > "$d/source/Dockerfile"
docker build -q -t "$image" "$d/source"
cat > "$d/source/compose.yaml" <<EOF
services:
  app:
    image: $image
    network_mode: none
    init: true
    command: ["sleep","300"]
    volumes:
      - data:/data
  stopped:
    image: $image
    network_mode: none
    init: true
    command: ["sleep","300"]
volumes:
  data: {}
EOF
docker compose -p "$p" -f "$d/source/compose.yaml" up -d
docker compose -p "$p" -f "$d/source/compose.yaml" stop stopped
docker compose -p "$p" -f "$d/source/compose.yaml" exec -T app sh -c 'printf persistent > /data/marker; chmod 600 /data/marker'
expected="$(docker compose -p "$p" -f "$d/source/compose.yaml" exec -T app sha256sum /data/marker)"
id="$(docker image inspect --format '{{.Id}}' "$image")"
git init -q --bare "$d/state.git"
export DEVBOX_STATE_REMOTE_URL="$d/state.git"
export DEVBOX_STATE_PASSWORD=qa-only-docker-fixture
export DEVBOX_STATE_BRANCH=qa
export DEVBOX_STATE_BACKEND=git
export PERSIST_LOCK_FILE="$d/lock"
PERSIST_ROOT="$d/source" bash "$root/scripts/save-git-state.sh"
test "$(docker compose -p "$p" -f "$d/source/compose.yaml" ps --status running --services)" = app
docker compose -p "$p" -f "$d/source/compose.yaml" down -v
docker image rm "$image" >/dev/null
if docker image inspect "$image" >/dev/null 2>&1; then exit 1; fi
PERSIST_ROOT="$d/restored" bash "$root/scripts/restore-git-state.sh" --audit
test ! -e "$d/restored"
PERSIST_ROOT="$d/restored" bash "$root/scripts/restore-git-state.sh"
test "$(docker image inspect --format '{{.Id}}' "$image")" = "$id"
test "$(docker compose -p "$p" -f "$d/restored/compose.yaml" ps --status running --services)" = app
test "$(docker compose -p "$p" -f "$d/restored/compose.yaml" exec -T app sha256sum /data/marker)" = "$expected"
docker compose -p "$p" -f "$d/restored/compose.yaml" exec -T app sh -c 'test "$(cat /data/marker)" = persistent; test "$(stat -c %a /data/marker)" = 600; test "$(cat /image-marker)" = custom-image'
# A repeated restore must not overwrite a live volume.
if python3 "$root/scripts/docker-project-state.py" restore "$d/restored"; then
  echo 'FAIL: existing project restore accepted' >&2
  exit 1
fi
echo 'PASS: automatic Docker checkpoint and clean recreation; image identity, volume hash, mode, and running state preserved'
