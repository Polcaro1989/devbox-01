#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
image="${1:-devbox-fullstack:test}"
# Verify that the opt-in override retains the original mounts.
export DEVBOX_SSH_PASSWORD
printf -v DEVBOX_SSH_PASSWORD '%s' 'ci-only-placeholder-not-a-real-secret'

  docker compose -f docker-compose.yml -f compose.persistence.yml config --format json |
  python3 -c 'import json,sys
c=json.load(sys.stdin)
m={v["target"]:v for v in c["services"]["devbox"]["volumes"]}
assert m["/workspace"]["type"]=="bind"
assert m["/var/lib/devbox-ssh"]["type"]=="volume"
assert m["/home/dev"]["source"]=="devbox_user_home"
assert m["/home/dev"]["type"]=="volume"
assert len(m)==3'
echo 'PASS: original mounts preserved; opt-in user home declared'
# Only create disposable, uniquely named test resources. No host mounts or network.
volume="devbox-qa-home-$(cat /proc/sys/kernel/random/uuid)"
docker volume create --label devbox.qa=disposable "$volume" >/dev/null
cleanup() { docker volume rm "$volume" >/dev/null; }
trap cleanup EXIT
docker run --rm --network none --user dev \
  --mount "type=volume,source=$volume,target=/home/dev" --entrypoint bash "$image" -c '
    set -eu
    test -d /home/dev/.nvm
    mkdir -p /home/dev/.config/devbox-qa
    printf "%s\n" "qa-persistence-fixture" > /home/dev/.config/devbox-qa/state
    chmod 600 /home/dev/.config/devbox-qa/state
    cd /home/dev/.config/devbox-qa
    sha256sum state > state.sha256
  '
docker run --rm --network none --user dev \
  --mount "type=volume,source=$volume,target=/home/dev" --entrypoint bash "$image" -c '
    set -eu
    cd /home/dev/.config/devbox-qa
    sha256sum -c state.sha256
    test "$(stat -c %a state)" = 600
    test "$(cat state)" = qa-persistence-fixture
  '
docker run --rm --network none --user dev --entrypoint bash "$image" -c '
  test ! -e /home/dev/.config/devbox-qa/state
'
echo 'PASS: owned-host user home survives container recreation; clean image unaffected'
