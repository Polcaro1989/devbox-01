#!/usr/bin/env bash
# Application-consistent SQL exports alongside the generic crash-consistent Docker state.
# Logical dumps are recovery artifacts; never overwrite an active DB automatically on restore.
set -Eeuo pipefail
[[ "$#" == 2 && "$1" == capture ]] || { echo 'Usage: database-logical-state.sh capture STATE_DIR' >&2; exit 2; }
target="$2"
[[ "$target" = /* && "$target" != / && ! -L "$target" ]] || { echo 'Unsafe SQL state destination' >&2; exit 2; }
[[ "$target" != *'/../'* && "$target" != *'/./'* ]] || { echo 'Unsafe SQL path traversal' >&2; exit 2; }
for cmd in docker sha256sum mktemp flock; do command -v "$cmd" >/dev/null || { echo "Missing $cmd" >&2; exit 2; }; done
umask 077
mkdir -p "$target"
exec 9>"$target/.backup.lock"
flock -w 30 9 || { echo 'Another logical backup is running' >&2; exit 1; }
stage="$(mktemp -d "$target/.staging.XXXXXXXX")"
containers_file="$(mktemp "$target/.containers.XXXXXXXX")"
trap 'rm -rf "$stage"; rm -f "$containers_file"' EXIT
printf 'type\tcontainer\timage\tfilename\tsha256\tdatabase\n' > "$stage/manifest.tsv"
if ! docker ps --format '{{.ID}}|{{.Image}}' > "$containers_file"; then
  echo 'Cannot list running Docker containers; preserving previous backup.' >&2
  exit 1
fi
count=0
record_artifact() {
  local kind="$1" id="$2" image="$3" file="$4" database="$5"
  [[ -s "$stage/$file" ]] || { echo "Empty SQL export from $id ($database)" >&2; exit 1; }
  local checksum
  checksum="$(sha256sum "$stage/$file" | cut -d ' ' -f1)"
  printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$kind" "$id" "$image" "$file" "$checksum" "$database" >> "$stage/manifest.tsv"
  count=$((count + 1))
}
while IFS='|' read -r id image; do
  [[ -n "$id" ]] || continue
  [[ "$id" =~ ^[0-9a-fA-F]{3,64}$ ]] || { echo 'Invalid Docker container ID' >&2; exit 2; }
  case "${image,,}" in
    *mysql*|*mariadb*)
      file="mysql-$id.sql"
      if ! docker exec "$id" sh -c '
        set -eu
        password="${MYSQL_ROOT_PASSWORD:-${MARIADB_ROOT_PASSWORD:-}}"
        [ -n "$password" ] || { echo "No database root credential for logical export" >&2; exit 1; }
        export MYSQL_PWD="$password"
        if command -v mariadb-dump >/dev/null 2>&1; then dump=mariadb-dump
        elif command -v mysqldump >/dev/null 2>&1; then dump=mysqldump
        else echo "SQL dump client is unavailable" >&2; exit 1; fi
        exec "$dump" --user=root --single-transaction --quick --routines --events --triggers --hex-blob --all-databases
      ' > "$stage/$file"; then
        echo "SQL logical export failed for $id; previous verified backup retained." >&2
        exit 1
      fi
      record_artifact mysql "$id" "$image" "$file" '*'
      ;;
    *postgres*)
      db_list="$stage/postgres-$id.databases"
      if ! docker exec "$id" sh -c '
        set -eu
        user="${POSTGRES_USER:-postgres}"
        exec psql --username="$user" --dbname=postgres --tuples-only --no-align --command="SELECT datname FROM pg_database WHERE datallowconn AND NOT datistemplate ORDER BY datname"
      ' > "$db_list"; then
        echo "Cannot enumerate PostgreSQL databases for $id; previous verified backup retained." >&2
        exit 1
      fi
      mapfile -t databases < <(sed '/^$/d' "$db_list")
      rm -f "$db_list"
      ((${#databases[@]} > 0)) || { echo "No dumpable PostgreSQL database found in $id" >&2; exit 1; }

      globals="postgres-$id-globals.sql"
      if ! docker exec "$id" sh -c '
        set -eu
        exec pg_dumpall --username="${POSTGRES_USER:-postgres}" --globals-only --no-role-passwords
      ' > "$stage/$globals"; then
        echo "PostgreSQL globals export failed for $id; previous verified backup retained." >&2
        exit 1
      fi
      record_artifact postgres-globals "$id" "$image" "$globals" '__globals__'

      index=0
      for database in "${databases[@]}"; do
        index=$((index + 1))
        file="postgres-$id-db-$index.sql"
        if ! docker exec "$id" sh -c '
          set -eu
          user="${POSTGRES_USER:-postgres}"
          database="$1"
          exec pg_dump --username="$user" --dbname="$database" --clean --if-exists --no-owner --no-privileges
        ' sh "$database" > "$stage/$file"; then
          echo "PostgreSQL database export failed for $id/$database; previous verified backup retained." >&2
          exit 1
        fi
        record_artifact postgres "$id" "$image" "$file" "$database"
      done
      ;;
    *redis*|*mongo*|*elastic*|*couch*)
      echo "Unsupported transactional backup engine ($image); preserving previous verified logical backup." >&2
      exit 1
      ;;
    *) continue ;;
  esac
done < "$containers_file"
if (( count == 0 )); then
  echo 'No running supported SQL engine; previous logical backup preserved.'
  exit 0
fi
if [[ -d "$target/previous" ]]; then rm -rf -- "$target/previous"; fi
if [[ -d "$target/current" ]]; then mv -- "$target/current" "$target/previous"; fi
mv -- "$stage" "$target/current"
rm -f "$containers_file"
trap - EXIT
echo "PASS: $count SQL logical recovery artifact(s) staged with SHA-256, no Docker interruption."
