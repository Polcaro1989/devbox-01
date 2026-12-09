#!/usr/bin/env bash
# QA exclusivamente em runner GitHub descartavel; nenhum snapshot real ou segredo de cliente.
set -Eeuo pipefail

fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
[[ "${GITHUB_ACTIONS:-}" == "true" && "${GITHUB_REF_NAME:-}" == "qa/persistence-drill-20261209" ]] ||
  fail 'Real-engine drill is restricted to the dedicated QA GitHub Actions branch'
[[ "$(id -u)" -ne 0 ]] || fail 'Run as non-root so sudo/service behavior matches the production runner'
command -v docker >/dev/null || fail 'Docker missing'
command -v zstd >/dev/null || fail 'zstd missing'
sudo systemctl is-active --quiet docker.service || fail 'Docker service not active before checkpoint'
docker info >/dev/null || fail 'Docker daemon not accessible'

repo_root="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d /tmp/qa-wp-engine.XXXXXX)"
project="qawp$(basename "$tmp" | tr -cd 'a-z0-9')"
src="$tmp/source"
dst="$tmp/restored"
bare="$tmp/qa-state.git"
mkdir -p "$src"
git init -q --bare "$bare"
cat > "$src/compose.yaml" <<'COMPOSE'
services:
  db:
    image: mysql:8.0
    environment:
      MYSQL_ROOT_PASSWORD: qa-root-fixture-only
      MYSQL_DATABASE: wordpress
      MYSQL_USER: wpqa
      MYSQL_PASSWORD: qa-wordpress-fixture-only
    restart: unless-stopped
    healthcheck:
      test: ["CMD-SHELL", "mysqladmin ping -h 127.0.0.1 -uroot -p$$MYSQL_ROOT_PASSWORD --silent"]
      interval: 5s
      timeout: 3s
      retries: 30
    volumes:
      - mysql_data:/var/lib/mysql
  wordpress:
    image: wordpress:php8.3-apache
    environment:
      WORDPRESS_DB_HOST: db
      WORDPRESS_DB_USER: wpqa
      WORDPRESS_DB_PASSWORD: qa-wordpress-fixture-only
      WORDPRESS_DB_NAME: wordpress
    depends_on:
      db:
        condition: service_healthy
    restart: unless-stopped
    volumes:
      - wordpress_data:/var/www/html
volumes:
  mysql_data: {}
  wordpress_data: {}
COMPOSE

compose() { docker compose -p "$project" -f "$1/compose.yaml" "${@:2}"; }
printf 'wdo-qa-configuration-survives\n' > "$src/client-marker.txt"
echo 'Starting isolated WordPress  and MySQL on private Docker network (no host ports)'
compose "$src" up -d --wait --wait-timeout 240
test "$(compose "$src" ps --status running --services | wc -l)" -eq 2 ||
  fail 'WordPress and MySQL services did not both start'
if docker ps --filter "label=com.docker.compose.project=$project" --format '{{.Ports}}' |
  grep -Eq '(0\.0\.0\.0|:::)[0-9]'; then
  fail 'QA containers exposed a host port'
fi
compose "$src" exec -T wordpress php -r 'if (!file_exists("/var/www/html/wp-includes/version.php") || !extension_loaded("mysqli")) exit(1);' ||
  fail 'WordPress filesystem/runtime not initialized'
compose "$src" exec -T db mysql -uwpqa -pqa-wordpress-fixture-only wordpress -e \
  "CREATE TABLE qa_restore_probe (id INT PRIMARY KEY, marker VARCHAR(60)); INSERT INTO qa_restore_probe VALUES (1, 'mysql-state-survives');"
compose "$src" exec -T wordpress sh -c \
  'mkdir -p /var/www/html/wp-content/uploads && printf "wordpress-media-survives\n" > /var/www/html/wp-content/uploads/qa-state.txt'
test "$(compose "$src" exec -T wordpress cat /var/www/html/wp-content/uploads/qa-state.txt)" = wordpress-media-survives ||
  fail 'WordPress fixture not written'

export DEVBOX_STATE_REMOTE_URL="$bare"
export DEVBOX_STATE_PASSWORD='qa-only-no-customer-secrets-wordpress-state-passphrase'
export DEVBOX_STATE_BRANCH='qa-wordpress-roundtrip'
export DEVBOX_STATE_BACKEND=git
export DEVBOX_STATE_CHUNK_BYTES=90M
export DEVBOX_STATE_MAX_BYTES=2100000000
export DEVBOX_FULL_DOCKER_STATE=1
export DEVBOX_DOCKER_SERVICE_CONTROL=1
export DEVBOX_FINAL_SAVE=1
export DEVBOX_MACHINE_ROOT=/
export PERSIST_EXCLUDES_FILE="$repo_root/scripts/state-excludes.txt"
export PERSIST_LOCK_FILE="$tmp/state-save.lock"
export PERSIST_ROOT="$src"

echo 'FINAL SAVE: stop live containers, stop Docker, encrypt, verify, publish to local bare Git'
bash "$repo_root/scripts/save-git-state.sh"
git --git-dir="$bare" rev-parse --verify refs/heads/qa-wordpress-roundtrip >/dev/null ||
  fail 'Final save did not publish snapshot commit'
git --git-dir="$bare" show qa-wordpress-roundtrip:metadata.txt | grep -Fq 'backend=git-branch' ||
  fail 'Final snapshot metadata missing'
if sudo systemctl is-active --quiet docker.service; then
  fail 'Final save unexpectedly restarted Docker'
fi
test -s "$src/.devbox-system-state/docker-engine/engine.tar.zst" ||
  fail 'Full Docker engine archive missing'
echo 'PASS: published verified final snapshot with Docker deliberately stopped'

# Simulate fresh home on the next ephemeral session; local bare Git acts only as a throwaway remote.
rm -rf "$src"
export PERSIST_ROOT="$dst"
echo 'AUDIT: read/decrypt/extract/compare snapshot inside disposable directory'
bash "$repo_root/scripts/restore-git-state.sh" --audit
test ! -e "$dst" || fail 'Audit-only restore modified target'
echo 'RESTORE: restore home, Docker engine, containers and volumes from Git'
bash "$repo_root/scripts/restore-git-state.sh"
test "$(cat "$dst/client-marker.txt")" = wdo-qa-configuration-survives ||
  fail 'Client configuration marker was not restored'

mysql_value=''
wp_value=''
for _ in $(seq 1 50); do
  mysql_value="$(compose "$dst" exec -T db mysql -uwpqa -pqa-wordpress-fixture-only -Nse \
    'SELECT marker FROM wordpress.qa_restore_probe WHERE id=1' 2>/dev/null || true)"
  wp_value="$(compose "$dst" exec -T wordpress cat /var/www/html/wp-content/uploads/qa-state.txt 2>/dev/null || true)"
  if [[ "$mysql_value" == mysql-state-survives && "$wp_value" == wordpress-media-survives ]]; then break; fi
  sleep 3
done
test "$mysql_value" = mysql-state-survives || fail 'MySQL table/record missing after engine restore'
test "$wp_value" = wordpress-media-survives || fail 'WordPress upload file missing after engine restore'
compose "$dst" exec -T wordpress php -r 'if (!is_file("/var/www/html/wp-includes/version.php")) exit(1);' ||
  fail 'WordPress runtime broken after engine restore'
test "$(compose "$dst" ps --status running --services | wc -l)" -eq 2 ||
  fail 'Containers were not started after restore'
echo 'PASS: real WordPress files, MySQL row, Docker containers, network and home recovered from a final encrypted Git snapshot'
