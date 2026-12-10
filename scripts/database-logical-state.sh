#!/usr/bin/env bash
# Optional application-consistent SQL export alongside generic crash-consistent Docker state.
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
trap 'rm -rf "$stage"' EXIT
printf 'type\tcontainer\timage\tfilename\tsha256\n' > "$stage/manifest.tsv"
containers_file=$(mktemp "$target/.containers.XXXXXXXX")
trap 'rm -rf "$stage"; rm -f "$containers_file"' EXIT
if ! docker ps --format '{{.ID}}|{{.Image}}' > "$containers_file"; then echo 'Cannot list running Docker containers; preserving previous backup.' >&2; exit 1; fi
count=0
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
      kind=mysql ;;
    *postgres*)
      file="postgres-$id.sql"
      if ! docker exec "$id" sh -c '
        set -eu
        # pg_dumpall is per-database consistent; not a global cluster-wide transaction.
        exec pg_dumpall --username="${POSTGRES_USER:-postgres}" --clean --if-exists
      ' > "$stage/$file"; then
        echo "PostgreSQL export failed for $id; previous verified backup retained." >&2
        exit 1
      fi
      kind=postgres ;;
    *redis*|*mongo*|*elastic*|*couch*)
      echo "Unsupported transactional backup engine ($image); preserving previous verified logical backup." >&2
      exit 1 ;;    *) continue ;;
  esac
  [[ -s "$stage/$file" ]] || { echo "Empty SQL export from $id" >&2; exit 1; }
  checksum="$(sha256sum "$stage/$file" | cut -d ' ' -f1)"
  printf '%s\t%s\t%s\t%s\t%s\n' "$kind" "$id" "$image" "$file" "$checksum" >> "$stage/manifest.tsv"
  count=$((count + 1))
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
echo "PASS: $count SQL logical export(s) staged with SHA-256, no Docker interruption."
