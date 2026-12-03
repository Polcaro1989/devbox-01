#!/usr/bin/env bash
set -euo pipefail
: "${SSH_PASSWORD:?SSH_PASSWORD required}"
: "${DEVBOX_HOST:?DEVBOX_HOST required}"
: "${GH_TOKEN:?GH_TOKEN required}"
: "${GITHUB_REPOSITORY:?GITHUB_REPOSITORY required}"
: "${RUNNER_TEMP:?RUNNER_TEMP required}"

sudo apt-get update -qq
sudo apt-get install -y --no-install-recommends sshpass
known_hosts="$RUNNER_TEMP/known_hosts"
export SSHPASS="$SSH_PASSWORD"
ssh_args=(-o ConnectTimeout=10 -o StrictHostKeyChecking=accept-new -o "UserKnownHostsFile=$known_hosts" -o PreferredAuthentications=password -o PubkeyAuthentication=no -o NumberOfPasswordPrompts=1)

sshpass -e ssh "${ssh_args[@]}" "runner@$DEVBOX_HOST" 'bash -s' <<'REMOTE'
set -euo pipefail
project="$HOME/Containers/Setup-Docker-PHP-7.4"
test -d "$project/.git"
if ! dpkg -s mysql-server >/dev/null 2>&1; then
  sudo apt-get update -qq
  sudo DEBIAN_FRONTEND=noninteractive apt-get install -y mysql-server
fi
sudo systemctl enable --now mysql
sudo mysql -e "CREATE DATABASE IF NOT EXISTS zerotrace_host_persistence; CREATE TABLE IF NOT EXISTS zerotrace_host_persistence.probe (id INT PRIMARY KEY, value VARCHAR(64)); INSERT INTO zerotrace_host_persistence.probe VALUES (1,'run17') ON DUPLICATE KEY UPDATE value='run17';"
docker start testinho_db testinho_servidor testinho_phpmyadmin >/dev/null 2>&1 || true
for i in $(seq 1 60); do
  [[ "$(docker inspect -f '{{.State.Health.Status}}' testinho_db 2>/dev/null || true)" == healthy ]] && break
  sleep 1
done
test "$(docker inspect -f '{{.State.Health.Status}}' testinho_db)" = healthy
docker exec testinho_db sh -lc 'mysql -uroot -p"$MYSQL_ROOT_PASSWORD" -e "CREATE DATABASE IF NOT EXISTS zerotrace_docker_persistence; CREATE TABLE IF NOT EXISTS zerotrace_docker_persistence.probe (id INT PRIMARY KEY, value VARCHAR(64)); INSERT INTO zerotrace_docker_persistence.probe VALUES (1,\"run17\") ON DUPLICATE KEY UPDATE value=\"run17\";"'
printf 'run17-full-state\n' > "$HOME/Containers/.zerotrace-full-state-marker"
mkdir -p "$HOME/.antigravity-ide-server/data"
printf 'run17-antigravity\n' > "$HOME/.antigravity-ide-server/data/zerotrace-persistence-marker"
sha256sum \
  "$project/docker-compose.yml" \
  "$project/testinho/vogue/admin/cdn.jsdelivr.net/npm/select2@4.1.0-rc.0/dist/css/select2.min.css" \
  "$project/testinho/vogue/admin/cdn.jsdelivr.net/npm/select2@4.1.0-rc.0/dist/js/select2.min.js" \
  > "$HOME/Containers/.zerotrace-project-proof.sha256"
systemctl list-units --type=service --state=running --no-legend --no-pager | awk '{print $1}' | sort -u | grep -v '^mysql\.service$' > /tmp/devbox-service-baseline.txt
test "$(sudo mysql -N -e "SELECT value FROM zerotrace_host_persistence.probe WHERE id=1;")" = run17
test "$(docker exec testinho_db sh -lc 'mysql -N -uroot -p"$MYSQL_ROOT_PASSWORD" -e "SELECT value FROM zerotrace_docker_persistence.probe WHERE id=1;"')" = run17
touch /tmp/devbox-stop-requested
echo 'PASS: persistence proofs created and graceful stop requested'
REMOTE

code="$(curl -sS -o "$RUNNER_TEMP/dispatch.out" -w '%{http_code}' \
  -X POST \
  -H "Accept: application/vnd.github+json" \
  -H "Authorization: Bearer $GH_TOKEN" \
  -H "X-GitHub-Api-Version: 2022-11-28" \
  "https://api.github.com/repos/$GITHUB_REPOSITORY/actions/workflows/actions-desktop.yml/dispatches" \
  -d '{"ref":"main"}')"
test "$code" = 204 || { cat "$RUNNER_TEMP/dispatch.out"; echo "Dispatch HTTP $code" >&2; exit 1; }
echo 'PASS: replacement Actions Server queued'
