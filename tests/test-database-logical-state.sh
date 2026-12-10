#!/usr/bin/env bash
set -Eeuo pipefail
cd "$(dirname "$0")/.."
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/bin" "$work/state"
cat > "$work/bin/docker" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
case "$1" in
  ps) printf 'a123|mysql:8.4\nb456|postgres:17\n' ;;
  exec)
    [[ "$2" == a123 || "$2" == b456 ]] || exit 17
    if [[ "$(printenv FAIL_MYSQL || true)" == 1 && "$2" == a123 ]]; then exit 15; fi
    if [[ "$2" == a123 ]]; then
      printf 'CREATE TABLE customer_data (id int);\n'
    elif [[ "$*" == *"SELECT datname FROM pg_database"* ]]; then
      printf 'app\npostgres\n'
    elif [[ "$*" == *"pg_dumpall"* ]]; then
      printf 'CREATE ROLE application;\n'
    else
      printf 'CREATE TABLE postgres_data (id int);\n'
    fi
    ;;
  *) echo "unexpected Docker operation: $*" >&2; exit 71 ;;
esac
MOCK
chmod +x "$work/bin/docker"
export PATH="$work/bin:$PATH"
bash scripts/database-logical-state.sh capture "$work/state"
test -s "$work/state/current/mysql-a123.sql"
test -s "$work/state/current/postgres-b456-globals.sql"
test -s "$work/state/current/postgres-b456-db-1.sql"
test -s "$work/state/current/postgres-b456-db-2.sql"
grep -Fq $'postgres\tb456\tpostgres:17\tpostgres-b456-db-1.sql\t' "$work/state/current/manifest.tsv"
grep -Fq $'\tapp' "$work/state/current/manifest.tsv"
grep -Fq $'\tpostgres' "$work/state/current/manifest.tsv"
first="$(sha256sum "$work/state/current/mysql-a123.sql" | cut -d ' ' -f1)"
if FAIL_MYSQL=1 bash scripts/database-logical-state.sh capture "$work/state"; then
  echo 'FAIL: a failed SQL dump was accepted' >&2
  exit 1
fi
test "$first" = "$(sha256sum "$work/state/current/mysql-a123.sql" | cut -d ' ' -f1)"
ln -s "$work/state" "$work/unsafe"
if bash scripts/database-logical-state.sh capture "$work/unsafe"; then
  echo 'FAIL: symlink target accepted' >&2
  exit 1
fi
echo 'PASS: logical SQL exports, per-database PostgreSQL dumps, atomic failure and symlink refusal'
cat > "$work/bin/docker" <<'MOCK_UNSUPPORTED'
#!/usr/bin/env bash
set -euo pipefail
case "$1" in
  ps) printf 'c789|redis:7\n' ;;
  *) exit 71 ;;
esac
MOCK_UNSUPPORTED
chmod +x "$work/bin/docker"
if bash scripts/database-logical-state.sh capture "$work/state"; then
  echo 'FAIL: unsupported transactional engine was silently accepted' >&2
  exit 1
fi
echo 'PASS: unsupported transactional engines fail closed'
