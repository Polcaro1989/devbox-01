#!/usr/bin/env bash
# TDD + ATDD: live backup never stops services, SQL dump is transactional,
# and successive incremental archives can be restored without data loss.
set -Eeuo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/home/project" "$tmp/out" "$tmp/bin" "$tmp/wp-volume"
cat > "$tmp/bin/docker" <<'D'
#!/usr/bin/env bash
set -Eeuo pipefail
printf '%s\n' "$*" >> "$QA_DOCKER_LOG"
if [[ "$1" == ps && "$2" == --format ]]; then
  if [[ "${QA_WITH_MYSQL:-0}" == 1 ]]; then
    echo 'mysql-container|mysql:8.4'
    echo 'wp-container|wordpress:php8.3'
  fi
  exit 0
fi
if [[ "$1" == inspect ]]; then
  printf '[{"Config":{"Image":"mysql:8.4"},"Mounts":[{"Type":"volume","Name":"mysql-volume"}]},{"Config":{"Image":"wordpress:php8.3"},"Mounts":[{"Type":"volume","Name":"wordpress-volume"}]}]\n'
  exit 0
fi
if [[ "$1" == volume && "$2" == inspect ]]; then
  [[ "$5" == wordpress-volume ]] || exit 17
  echo "$QA_VOLUME_MOUNT"
  exit 0
fi
if [[ "$1" == exec && "$2" == mysql-container ]]; then
  grep -q -- '--single-transaction' <<< "$5" || exit 12
  printf 'CREATE TABLE online_test(id INT);\n'
  exit 0
fi
echo "FAIL: unexpected Docker operation: $*" >&2
exit 13
D
chmod +x "$tmp/bin/docker"
cat > "$tmp/publish.sh" <<'P'
#!/usr/bin/env bash
set -Eeuo pipefail
[[ "${QA_FAIL_PUBLISH:-0}" == 0 ]] || exit 55
seq="$(sed -n 's/^sequence=//p' "$1/checkpoint.properties")"
mkdir -p "$QA_OUT/$seq"
cp -a "$1/." "$QA_OUT/$seq/"
P
chmod +x "$tmp/publish.sh"
export QA_OUT="$tmp/out" QA_DOCKER_LOG="$tmp/docker.log" QA_VOLUME_MOUNT="$tmp/wp-volume"
export PATH="$tmp/bin:$PATH" GITHUB_RUN_ID=1234 DEVBOX_STATE_BRANCH=wordpress-project-qa
export DEVBOX_STATE_RELEASE_TAG=state-wordpress-qa
export DEVBOX_ONLINE_PUBLISH_SCRIPT="$tmp/publish.sh"
export PERSIST_ROOT="$tmp/home" PERSIST_EXCLUDES_FILE="$root/scripts/state-excludes.txt"
head -c 4194304 /dev/urandom > "$PERSIST_ROOT/project/static.bin"
printf 'first\n' > "$PERSIST_ROOT/project/data.txt"

bash "$root/scripts/save-online-checkpoint.sh"
[[ "$(cat "$PERSIST_ROOT/.devbox-online-control/sequence")" == 1 ]]
[[ -s "$QA_OUT/1/user-home.tar.zst" ]]
first="$(stat -c '%s' "$QA_OUT/1/user-home.tar.zst")"

bash "$root/scripts/save-online-checkpoint.sh"
second="$(stat -c '%s' "$QA_OUT/2/user-home.tar.zst")"
((second < first / 8)) || { echo "FAIL: snapshot not incremental: $first -> $second"; exit 1; }

printf 'third\n' > "$PERSIST_ROOT/project/data.txt"
printf 'uploaded-image-bytes' > "$QA_VOLUME_MOUNT/upload.jpg"
QA_WITH_MYSQL=1 bash "$root/scripts/save-online-checkpoint.sh"
[[ -s "$QA_OUT/3/database/mysql-container.mysql.sql" ]]
[[ -s "$QA_OUT/3/volumes/wordpress-volume.tar.zst" ]]
[[ ! -e "$QA_OUT/3/volumes/mysql-volume.tar.zst" ]]
[[ "$(cat "$PERSIST_ROOT/.devbox-online-control/sequence")" == 3 ]]

# A failed upload must NOT advance the catalog or replace a valid checkpoint.
if QA_FAIL_PUBLISH=1 bash "$root/scripts/save-online-checkpoint.sh"; then
  echo 'FAIL: injected upload failure accepted' >&2
  exit 1
fi
[[ "$(cat "$PERSIST_ROOT/.devbox-online-control/sequence")" == 3 ]]
if grep -E '(^| )stop( |$)|(^| )start( |$)|kill|systemctl' "$QA_DOCKER_LOG"; then
  echo 'FAIL: checkpoint interrupted a container or service' >&2
  exit 1
fi

mkdir -p "$tmp/restored" "$tmp/restored-volume"
for i in 1 2 3; do
  (cd "$QA_OUT/$i" && sha256sum -c SHA256SUMS >/dev/null)
  tar --listed-incremental=/dev/null --zstd -xpf "$QA_OUT/$i/user-home.tar.zst" -C "$tmp/restored"
done
tar --listed-incremental=/dev/null --zstd \
  -xpf "$QA_OUT/3/volumes/wordpress-volume.tar.zst" -C "$tmp/restored-volume"
cmp "$PERSIST_ROOT/project/data.txt" "$tmp/restored/project/data.txt"
cmp "$PERSIST_ROOT/project/static.bin" "$tmp/restored/project/static.bin"
cmp "$QA_VOLUME_MOUNT/upload.jpg" "$tmp/restored-volume/upload.jpg"
echo "PASS: no Docker stop, incremental first=$first second=$second, MySQL online dump, volumes, rollback and replay"

# Progression: a fresh GitHub runner/session MUST start its own complete
# incremental baseline even if the restored home contains old .snar metadata.
mkdir -p "$tmp/out-next"
GITHUB_RUN_ID=9876 QA_OUT="$tmp/out-next" bash "$root/scripts/save-online-checkpoint.sh"
[[ -s "$tmp/out-next/1/user-home.tar.zst" ]] || {
  echo 'FAIL: new session did not initialize first checkpoint' >&2; exit 1;
}
[[ "$(cat "$PERSIST_ROOT/.devbox-online-control/sequence")" == 1 ]] || {
  echo 'FAIL: new runner inherited an old checkpoint sequence' >&2; exit 1;
}
new_first="$(stat -c '%s' "$tmp/out-next/1/user-home.tar.zst")"
((new_first > first / 2)) || {
  echo "FAIL: new session started with stale incremental inventory: $new_first" >&2; exit 1;
}
echo 'PASS: new runner starts a fresh independent incremental baseline'
