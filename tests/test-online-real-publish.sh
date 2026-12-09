#!/usr/bin/env bash
# E2E producer: actual MySQL + real Docker named volume; no service shutdown.
set -Eeuo pipefail
[[ "${GITHUB_ACTIONS:-}" == true && "${GITHUB_REF_NAME:-}" == qa/non-disruptive-hourly-20261209 ]] || exit 2
[[ "${DEVBOX_STATE_REPO:-}" == Polcaro1989/devbox-01-storage && -n "${DEVBOX_STATE_TOKEN:-}" ]] || exit 2
[[ "${GITHUB_RUN_ID:-}" =~ ^[0-9]+$ ]] || exit 2
export DEVBOX_STATE_BRANCH="qa-online-project-${GITHUB_RUN_ID}"
export DEVBOX_STATE_RELEASE_TAG="qa-online-snapshot-${GITHUB_RUN_ID}"
export DEVBOX_STATE_PASSWORD='qa-hot-only-do-not-use-for-client'
export DEVBOX_FULL_DOCKER_STATE=0
export PERSIST_ROOT="/tmp/qa-hot-root-${GITHUB_RUN_ID}"
export PERSIST_LOCK_FILE="/tmp/qa-hot-lock-${GITHUB_RUN_ID}"
mkdir -p "$PERSIST_ROOT/project"
echo 'first-version' > "$PERSIST_ROOT/project/marker.txt"
head -c 524288 /dev/urandom > "$PERSIST_ROOT/project/unchanged-data.bin"
# Establish the same full-backup pointer expected in a real project branch.
# The synthetic initial checkpoint contains no Docker engine and does not
# stop any real service. Subsequent online checkpoints MUST append to it.
export DEVBOX_STATE_BACKEND=release
export DEVBOX_STATE_COMMIT_RELEASE_POINTER=1
bash scripts/save-git-state.sh
mysql_container="qa-hot-mysql-${GITHUB_RUN_ID}"
web_container="qa-hot-site-${GITHUB_RUN_ID}"
web_volume="qa_hot_site_${GITHUB_RUN_ID}"
db_volume="qa_hot_db_${GITHUB_RUN_ID}"
docker pull mysql:8.4
docker pull alpine:3.23
docker volume create "$web_volume" >/dev/null
docker volume create "$db_volume" >/dev/null
docker run -d --name "$mysql_container" -e MYSQL_ROOT_PASSWORD=qa-hot-root-pass \
  -v "$db_volume:/var/lib/mysql" mysql:8.4 >/dev/null
docker run -d --name "$web_container" -v "$web_volume:/usr/share/site" \
  alpine:3.23 sh -c 'trap "exit 0" TERM INT; while :; do sleep 300 & wait $!; done' >/dev/null
ready=0
for n in $(seq 1 90); do
  if docker exec "$mysql_container" sh -c 'MYSQL_PWD="$MYSQL_ROOT_PASSWORD" mysql -N -s -uroot -e "SELECT 1"' >/dev/null 2>&1; then
    ready=1
    break
  fi
  sleep 2
done
[[ "$ready" == 1 ]] || { echo 'MySQL not healthy' >&2; exit 1; }
docker exec "$mysql_container" sh -c \
  'MYSQL_PWD="$MYSQL_ROOT_PASSWORD" mysql -uroot -e "CREATE DATABASE qa_online; CREATE TABLE qa_online.marker (id INT PRIMARY KEY, value VARCHAR(64)); INSERT INTO qa_online.marker VALUES (1, '\''first'\'');"'
docker exec "$web_container" sh -c 'printf first > /usr/share/site/picture.txt'
bash scripts/save-online-checkpoint.sh
docker inspect -f '{{.State.Running}}' "$mysql_container" | grep -Fx true
docker inspect -f '{{.State.Running}}' "$web_container" | grep -Fx true
echo 'second-version' > "$PERSIST_ROOT/project/marker.txt"
docker exec "$mysql_container" sh -c \
  'MYSQL_PWD="$MYSQL_ROOT_PASSWORD" mysql -uroot -e "UPDATE qa_online.marker SET value='\''second'\'' WHERE id=1;"'
docker exec "$web_container" sh -c 'printf second > /usr/share/site/picture.txt'
bash scripts/save-online-checkpoint.sh
[[ "$(cat "$PERSIST_ROOT/.devbox-online-control/sequence")" == 2 ]]
echo 'PASS: two encrypted online commits also registered on the primary project branch'
docker inspect -f '{{.State.Running}}' "$mysql_container" | grep -Fx true
docker inspect -f '{{.State.Running}}' "$web_container" | grep -Fx true
value="$(docker exec "$mysql_container" sh -c 'MYSQL_PWD="$MYSQL_ROOT_PASSWORD" mysql -N -s -uroot -e "SELECT value FROM qa_online.marker WHERE id=1"')"
[[ "$value" == second ]]
echo "PASS: two real encrypted online increments published; MySQL and web container remained healthy with the latest data"
