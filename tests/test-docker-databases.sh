#!/usr/bin/env bash
# Real database fixture: no production data, exposed ports, or host credentials.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
d="$(mktemp -d /tmp/devbox-pg-regression.XXXXXX)"
p="qa$(basename "$d" | tr '[:upper:]' '[:lower:]' | tr -cd 'a-z0-9')"
cleanup() {
  for folder in "$d/source" "$d/restored"; do
    if [[ -f "$folder/compose.yaml" ]]; then
      docker compose -p "$p" -f "$folder/compose.yaml" down -v >/dev/null 2>&1 || true
    fi
  done
  rm -rf "$d"
}
trap cleanup EXIT
mkdir -p "$d/source/.config/devbox"
printf '%s\tcompose.yaml\n' "$p" > "$d/source/.config/devbox/docker-projects.tsv"
cat > "$d/source/compose.yaml" <<'EOF'
services:
  db:
    image: postgres:17-alpine
    network_mode: none
    environment:
      POSTGRES_PASSWORD: qa-fixture-only
    volumes:
      - data:/var/lib/postgresql/data
  cache:
    image: redis:7-alpine
    network_mode: none
    command: ["redis-server","--appendonly","yes"]
    volumes:
      - cache:/data
volumes:
  data: {}
  cache: {}
EOF
ready() {
  local folder="$1"
  for i in $(seq 1 45); do
    if docker compose -p "$p" -f "$folder/compose.yaml" exec -T db pg_isready -U postgres >/dev/null 2>&1 &&
       docker compose -p "$p" -f "$folder/compose.yaml" exec -T cache redis-cli ping 2>/dev/null | grep -qx PONG; then
      return 0
    fi
    sleep 1
  done
  return 1
}
docker compose -p "$p" -f "$d/source/compose.yaml" up -d
ready "$d/source"
docker compose -p "$p" -f "$d/source/compose.yaml" exec -T db psql -U postgres -v ON_ERROR_STOP=1 -c "CREATE TABLE qa_items(id int PRIMARY KEY, label text); INSERT INTO qa_items VALUES (1,'alpha'),(2,'beta');"
docker compose -p "$p" -f "$d/source/compose.yaml" exec -T cache redis-cli SET qa:item redis-fixture
git init -q --bare "$d/state.git"
export DEVBOX_STATE_REMOTE_URL="$d/state.git"
export DEVBOX_STATE_PASSWORD=qa-only-database-fixture
export DEVBOX_STATE_BRANCH=qa
export DEVBOX_STATE_BACKEND=git
export PERSIST_LOCK_FILE="$d/lock"
PERSIST_ROOT="$d/source" bash "$root/scripts/save-git-state.sh"
ready "$d/source"
docker compose -p "$p" -f "$d/source/compose.yaml" down -v
PERSIST_ROOT="$d/restored" bash "$root/scripts/restore-git-state.sh"
ready "$d/restored"
rows="$(docker compose -p "$p" -f "$d/restored/compose.yaml" exec -T db psql -U postgres -Atc "SELECT string_agg(label, ',' ORDER BY id) FROM qa_items")"
value="$(docker compose -p "$p" -f "$d/restored/compose.yaml" exec -T cache redis-cli GET qa:item)"
test "$rows" = alpha,beta
test "$value" = redis-fixture
echo 'PASS: PostgreSQL rows and Redis key restored automatically from named volumes'
