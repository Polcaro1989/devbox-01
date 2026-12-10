#!/usr/bin/env bash
set -Eeuo pipefail
cd "$(dirname "$0")/.."
work="$(mktemp -d)"
ms="qa-mysql-source-$$"; mr="qa-mysql-restore-$$"
ps="qa-postgres-source-$$"; pr="qa-postgres-restore-$$"
trap 'docker rm -f "$ms" "$mr" "$ps" "$pr" >/dev/null 2>&1 || true; rm -rf "$work"' EXIT

docker run -d --name "$ms" -e MYSQL_ROOT_PASSWORD=ci-fake-password -e MYSQL_DATABASE=app mysql:8.4 >/dev/null
docker run -d --name "$ps" -e POSTGRES_PASSWORD=ci-fake-password -e POSTGRES_DB=app postgres:17-alpine >/dev/null

wait_mysql() {
  for i in $(seq 1 90); do
    docker exec "$1" sh -c 'MYSQL_PWD="$MYSQL_ROOT_PASSWORD" mysql -uroot -e "SELECT 1"' >/dev/null 2>&1 && return 0
    sleep 2
  done
  return 1
}
wait_pg() {
  for i in $(seq 1 90); do
    docker exec "$1" psql -U postgres -d postgres -Atqc 'SELECT 1' >/dev/null 2>&1 && return 0
    sleep 2
  done
  return 1
}

wait_mysql "$ms"; wait_pg "$ps"
docker exec "$ms" sh -c 'MYSQL_PWD="$MYSQL_ROOT_PASSWORD" mysql -uroot app -e "CREATE TABLE receipts (id INT PRIMARY KEY, note VARCHAR(80)); INSERT INTO receipts VALUES (42, '\''preserved'\'');"'
docker exec "$ps" psql -U postgres -d app -c "CREATE TABLE receipts (id INTEGER PRIMARY KEY, note TEXT); INSERT INTO receipts VALUES (42, 'preserved');"
docker exec "$ps" psql -U postgres -d postgres -c 'CREATE DATABASE second;'
docker exec "$ps" psql -U postgres -d second -c "CREATE TABLE receipts (id INTEGER PRIMARY KEY, note TEXT); INSERT INTO receipts VALUES (84, 'second-preserved');"

bash scripts/database-logical-state.sh capture "$work/state"
mi="$(docker inspect -f '{{.Id}}' "$ms" | cut -c1-12)"
pi="$(docker inspect -f '{{.Id}}' "$ps" | cut -c1-12)"
mf="$work/state/current/mysql-$mi.sql"
test -s "$mf"
(cd "$work/state/current" && sha256sum -c <(tail -n +2 manifest.tsv | awk -F '\t' '{print $5 "  " $4}') >/dev/null)
test "$(docker inspect -f '{{.State.Running}}' "$ms")" = true
test "$(docker inspect -f '{{.State.Running}}' "$ps")" = true

docker run -d --name "$mr" -e MYSQL_ROOT_PASSWORD=ci-fake-password mysql:8.4 >/dev/null
docker run -d --name "$pr" -e POSTGRES_PASSWORD=ci-fake-password -e POSTGRES_DB=app postgres:17-alpine >/dev/null
wait_mysql "$mr"; wait_pg "$pr"
docker exec -i "$mr" sh -c 'MYSQL_PWD="$MYSQL_ROOT_PASSWORD" mysql -uroot' < "$mf"
docker exec "$pr" psql -U postgres -d postgres -c 'CREATE DATABASE second;' >/dev/null

while IFS=$'\t' read -r kind container image filename checksum database; do
  [[ "$kind" == postgres && "$container" == "$pi" ]] || continue
  docker exec -i "$pr" psql -U postgres -d "$database" -v ON_ERROR_STOP=1 < "$work/state/current/$filename" >/dev/null
done < <(tail -n +2 "$work/state/current/manifest.tsv")

test "$(docker exec "$mr" sh -c 'MYSQL_PWD="$MYSQL_ROOT_PASSWORD" mysql -uroot -N -B app -e "SELECT note FROM receipts WHERE id=42"')" = preserved
test "$(docker exec "$pr" psql -U postgres -d app -Atqc 'SELECT note FROM receipts WHERE id=42')" = preserved
test "$(docker exec "$pr" psql -U postgres -d second -Atqc 'SELECT note FROM receipts WHERE id=84')" = second-preserved
echo 'PASS: live MySQL and multi-database PostgreSQL backup; checksum audit; uninterrupted sources; fresh isolated restores.'
