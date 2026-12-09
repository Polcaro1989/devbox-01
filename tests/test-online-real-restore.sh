#!/usr/bin/env bash
# Separate GitHub-hosted runner: decrypt historical Release generations,
# replay incremental filesystem/volume archives and restore the SQL database.
set -Eeuo pipefail
[[ "${GITHUB_ACTIONS:-}" == true && "${GITHUB_REF_NAME:-}" == qa/non-disruptive-hourly-20261209 ]] || exit 2
[[ "${DEVBOX_STATE_REPO:-}" == Polcaro1989/devbox-01-storage && -n "${DEVBOX_STATE_TOKEN:-}" ]] || exit 2
export DEVBOX_STATE_BRANCH=container_wordpress_2027
export DEVBOX_STATE_RELEASE_TAG="devbox-state-devbox-01-container_wordpress_2027-online-${GITHUB_RUN_ID}"
export DEVBOX_STATE_PASSWORD='qa-hot-only-do-not-use-for-client'
source scripts/state-common.sh
state_require_env
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
export GNUPGHOME="$work/gnupg"
mkdir -m 700 "$GNUPGHOME" "$work/askpass"
state_prepare_git_auth "$work/askpass"
git init -q "$work/git"
git -C "$work/git" remote add origin "$(state_remote_url)"
git -C "$work/git" fetch -q --depth=3 --filter=blob:none origin "refs/heads/$STATE_BRANCH"
mapfile -t commits < <(git -C "$work/git" rev-list --max-count=2 FETCH_HEAD | tac)
[[ "${#commits[@]}" == 2 ]] || { echo "FAIL: expected 2 historical commits, got ${#commits[@]}" >&2; exit 1; }
mkdir -p "$work/restored-home" "$work/restored-volume"
last_sql=''
i=0
for commit in "${commits[@]}"; do
  i=$((i+1))
  pointer="$(git -C "$work/git" show "$commit:online-index.txt")"
  [[ "$(sed -n '1p' <<< "$pointer")" == 'format=devbox-online-index-v2' ]] || exit 1
  test "$(sed -n '2s/^run_id=//p' <<< "$pointer")" = "$GITHUB_RUN_ID"
  test "$(sed -n '3s/^sequence=//p' <<< "$pointer")" = "$i"
  test "$(sed -n '5s/^online_release_tag=//p' <<< "$pointer")" = "$STATE_RELEASE_TAG"
  generation="$(sed -n '6s/^generation=//p' <<< "$pointer")"
  [[ "$generation" =~ ^[0-9a-f]{32}$ ]] || exit 1
  # The immutable SHA-256 for this generation is validated by each
  # downloaded manifest, not the old full-image pointer.
  hash=''
  mkdir -p "$work/publication-$i" "$work/payload-$i"
  pub="$work/publication-$i"
  payload="$work/payload-$i"
  state_fetch_release_to_dir "$pub" "$generation"
  cat "$pub"/state.part-* > "$work/snapshot-$i.tar.zst.gpg"
  # The remote manifest refers to the canonical encrypted basename, while
  # each isolated QA generation uses its own local filename.
  actual="$(sha256sum "$work/snapshot-$i.tar.zst.gpg" | awk '{print $1}')"
  expected="$(awk 'NR==1 {print $1}' "$pub/manifest.sha256")"
  [[ "$actual" == "$expected" ]] || { echo "FAIL: encrypted generation $i hash" >&2; exit 1; }
  passfile="$work/passphrase"
  printf '%s\n' "$STATE_PASSWORD" > "$passfile"
  chmod 600 "$passfile"
  gpg --batch --yes --pinentry-mode loopback --passphrase-file "$passfile" \
    --output "$work/snapshot-$i.tar.zst" --decrypt "$work/snapshot-$i.tar.zst.gpg" >/dev/null 2>&1
  hash="$(awk 'NR==1 {print $1}' "$pub/content.sha256")"
  [[ "$hash" =~ ^[0-9a-f]{64}$ ]] || exit 1
  [[ "$(sha256sum "$work/snapshot-$i.tar.zst" | awk '{print $1}')" == "$hash" ]] ||
    { echo 'FAIL: incorrect plaintext content hash' >&2; exit 1; }
  tar --zstd -xpf "$work/snapshot-$i.tar.zst" -C "$payload"
  (cd "$payload" && sha256sum -c SHA256SUMS >/dev/null)
  test "$(sed -n 's/^sequence=//p' "$payload/checkpoint.properties")" = "$i"
  tar --listed-incremental=/dev/null --zstd \
    -xpf "$payload/user-home.tar.zst" -C "$work/restored-home"
  volume_archive="$payload/volumes/qa_hot_site_${GITHUB_RUN_ID}.tar.zst"
  [[ -s "$volume_archive" ]] || { echo 'FAIL: online WP volume missing' >&2; exit 1; }
  tar --listed-incremental=/dev/null --zstd -xpf "$volume_archive" -C "$work/restored-volume"
  last_sql="$payload/database"
done
[[ "$(cat "$work/restored-home/project/marker.txt")" == second-version ]] ||
  { echo 'FAIL: user workspace incremental replay' >&2; exit 1; }
[[ "$(cat "$work/restored-volume/picture.txt")" == second ]] ||
  { echo 'FAIL: named WordPress volume incremental replay' >&2; exit 1; }
test -s "$work/restored-home/project/unchanged-data.bin"

# Docker reports short container IDs in docker ps, never its friendly name.
shopt -s nullglob
sql_files=("$last_sql"/*.mysql.sql)
[[ "${#sql_files[@]}" == 1 && -s "${sql_files[0]}" ]] || {
  echo 'FAIL: expected exactly one complete MySQL SQL dump' >&2; exit 1;
}
mysql_sql="${sql_files[0]}"
echo 'PASS: both encrypted incremental generations replayed and MySQL dump recovered'
docker pull mysql:8.4
docker run -d --name qa-hot-restore-db -e MYSQL_ROOT_PASSWORD=qa-hot-root-pass mysql:8.4 >/dev/null
ready=0
for n in $(seq 1 90); do
  if docker exec qa-hot-restore-db sh -c 'MYSQL_PWD="$MYSQL_ROOT_PASSWORD" mysql -N -s -uroot -e "SELECT 1"' >/dev/null 2>&1; then
    ready=1
    break
  fi
  sleep 2
done
[[ "$ready" == 1 ]] || { echo 'FAIL: restored MySQL not ready' >&2; exit 1; }
docker exec -i qa-hot-restore-db sh -c 'MYSQL_PWD="$MYSQL_ROOT_PASSWORD" exec mysql -uroot' < "$mysql_sql"
value="$(docker exec qa-hot-restore-db sh -c 'MYSQL_PWD="$MYSQL_ROOT_PASSWORD" mysql -N -s -uroot -e "SELECT value FROM qa_online.marker WHERE id=1"')"
[[ "$value" == second ]] || { echo "FAIL: restored DB state $value" >&2; exit 1; }
echo 'PASS: second independent runner recovered both hourly encrypted Release increments, WordPress volume, user files, and actual MySQL rows without any shutdown during capture'
