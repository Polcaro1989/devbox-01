#!/usr/bin/env bash
# Online incremental checkpoints: no Docker stop/systemctl stop/SSH interruption.
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source_root="${PERSIST_ROOT:-/home/runner}"
base_branch="${DEVBOX_STATE_BRANCH:?Missing DEVBOX_STATE_BRANCH}"
base_tag="${DEVBOX_STATE_RELEASE_TAG:?Missing DEVBOX_STATE_RELEASE_TAG}"
run_id="${GITHUB_RUN_ID:?Missing GITHUB_RUN_ID}"
control="${DEVBOX_ONLINE_CONTROL_DIR:-$source_root/.devbox-online-control}"
[[ "$run_id" =~ ^[1-9][0-9]*$ ]] || { echo 'Invalid GITHUB_RUN_ID' >&2; exit 2; }
[[ -d "$source_root" && ! -L "$source_root" ]] || { echo 'Unsafe persistent root' >&2; exit 2; }
[[ ! -L "$control" ]] || { echo 'Online checkpoint control cannot be a symlink' >&2; exit 2; }
for cmd in flock tar zstd python3 sha256sum git; do
  command -v "$cmd" >/dev/null || { echo "Missing $cmd" >&2; exit 2; }
done
online_branch="${base_branch}-online-${run_id}"
git check-ref-format --branch "$online_branch" >/dev/null || { echo 'Invalid online branch' >&2; exit 2; }
umask 077
mkdir -p -m 700 "$control"
exec 9>"$control/lock"
flock -w 10 9 || { echo 'Online checkpoint already in progress' >&2; exit 1; }
# Each Actions runner has a new GITHUB_RUN_ID. A restored home may carry
# the previous runner's .snar inventory, but its first incremental archive
# is NOT in the new per-run Release chain. Never reuse that inventory.
for marker in "$control/run-id" "$control/inventory" "$control/sequence"; do
  [[ ! -L "$marker" ]] || { echo 'Unsafe online checkpoint metadata symlink' >&2; exit 1; }
done
previous_run_id="$(cat "$control/run-id" 2>/dev/null || true)"
if [[ "$previous_run_id" != "$run_id" ]]; then
  rm -rf -- "$control/inventory" "$control/inventory.previous"
  rm -f -- "$control/sequence" "$control/sequence.tmp"
fi
seq=0
[[ ! -f "$control/sequence" ]] || seq="$(cat "$control/sequence")"
[[ "$seq" =~ ^[0-9]{1,6}$ ]] || { echo 'Corrupt checkpoint sequence' >&2; exit 1; }
seq=$((seq + 1))
work="$(mktemp -d /tmp/devbox-online-save.XXXXXX)"
trap 'rm -rf -- "$work"' EXIT
payload="$work/payload"
inventory="$work/inventory"
mkdir -p "$payload/database" "$payload/volumes" "$inventory"
if [[ -d "$control/inventory" ]]; then cp -a "$control/inventory/." "$inventory/"; fi
printf 'format=devbox-online-v1\nrun_id=%s\nsequence=%s\nsource_branch=%s\n' \
  "$run_id" "$seq" "$base_branch" > "$payload/checkpoint.properties"

# Transactional SQL dumps while containers continue serving traffic.
if command -v docker >/dev/null 2>&1; then
  docker ps --format '{{.ID}}|{{.Image}}' > "$work/containers"
  while IFS='|' read -r id image; do
    [[ -n "$id" ]] || continue
    [[ "$id" =~ ^[A-Za-z0-9_-]+$ ]] || { echo 'Unsafe container ID' >&2; exit 1; }
    case "${image,,}" in
      *mysql*|*mariadb*)
        echo "Online consistent MySQL backup: $id"
        docker exec "$id" sh -c '
          set -eu
          password="${MYSQL_ROOT_PASSWORD:-${MARIADB_ROOT_PASSWORD:-}}"
          [ -n "$password" ] || { echo "Database root password unavailable" >&2; exit 1; }
          export MYSQL_PWD="$password"
          if command -v mariadb-dump >/dev/null 2>&1; then dump=mariadb-dump;
          elif command -v mysqldump >/dev/null 2>&1; then dump=mysqldump;
          else echo "Missing mysqldump client" >&2; exit 1; fi
          exec "$dump" -uroot --single-transaction --quick --routines --events --triggers --hex-blob --all-databases
        ' > "$payload/database/$id.mysql.sql"
        [[ -s "$payload/database/$id.mysql.sql" ]] || { echo 'Empty MySQL backup' >&2; exit 1; }
        ;;
      *postgres*)
        echo "Online PostgreSQL logical backup: $id"
        docker exec "$id" sh -c '
          set -eu
          exec pg_dumpall -U "${POSTGRES_USER:-postgres}" --clean --if-exists
        ' > "$payload/database/$id.postgres.sql"
        [[ -s "$payload/database/$id.postgres.sql" ]] || { echo 'Empty PostgreSQL backup' >&2; exit 1; }
        ;;
      *redis*|*mongo*|*elastic*|*couch*)
        echo "Unsupported online database ($image); last good checkpoint preserved." >&2
        exit 1
        ;;
    esac
  done < "$work/containers"
fi

# Snapshot named application volumes; exclude raw DB volumes during live use.
if [[ -s "$work/containers" ]]; then
  ids=()
  while IFS='|' read -r id image; do
    [[ -z "$id" ]] || ids+=("$id")
  done < "$work/containers"
  docker inspect "${ids[@]}" > "$work/inspect.json"
  python3 - "$work/inspect.json" > "$work/volumes" <<'PYTHON'
import json, re, sys
with open(sys.argv[1], encoding='utf-8') as stream:
    containers = json.load(stream)
volumes = {}
for container in containers:
    image = container.get('Config', {}).get('Image', '').lower()
    database = bool(re.search(r'(mysql|mariadb|postgres|redis|mongo|elastic|couch)', image))
    for mount in container.get('Mounts', []):
        if mount.get('Type') != 'volume':
            continue
        name = mount.get('Name', '')
        if not re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9_.-]{0,127}', name):
            raise ValueError('Unsafe Docker volume name')
        previous = volumes.get(name)
        if previous is not None and previous != database:
            raise ValueError('Volume shared by database and application; unsafe to copy live')
        volumes[name] = database
for name, database in sorted(volumes.items()):
    if not database:
        print(name)
PYTHON
  while IFS= read -r name; do
    [[ -n "$name" ]] || continue
    mount="$(docker volume inspect --format '{{.Mountpoint}}' "$name")"
    # Docker's volume root is commonly not traversable by the runner user.
    # Validate it with read-only sudo when unprivileged stat cannot see it.
    if [[ -d "$mount" && ! -L "$mount" ]]; then
      :
    elif ! sudo test -d "$mount" || sudo test -L "$mount"; then
      echo "Invalid local volume mount: $name" >&2
      exit 1
    fi
    [[ -f "$inventory/volume-$name.snar" ]] || : > "$inventory/volume-$name.snar"
    if [[ -r "$mount" && -x "$mount" ]]; then
      tar --listed-incremental="$inventory/volume-$name.snar" \
        -I 'zstd -T0 -1' -cpf "$payload/volumes/$name.tar.zst" -C "$mount" .
    else
      # Elevation only reads the volume; stdout is redirected by the unprivileged
      # caller so encrypted publishing can read the archive without root.
      sudo tar --listed-incremental="$inventory/volume-$name.snar" \
        -I 'zstd -T0 -1' -cpf - -C "$mount" . > "$payload/volumes/$name.tar.zst"
    fi
  done < "$work/volumes"
fi

# No raw /var/lib/docker copy while the engine is active.
exclude="${PERSIST_EXCLUDES_FILE:-$SCRIPT_DIR/state-excludes.txt}"
[[ -f "$exclude" ]] || { echo 'Missing exclude list' >&2; exit 1; }
[[ -f "$inventory/home.snar" ]] || : > "$inventory/home.snar"
tar --listed-incremental="$inventory/home.snar" \
  -I 'zstd -T0 -1' -cpf "$payload/user-home.tar.zst" \
  --anchored --exclude-from="$exclude" \
  --exclude='./.devbox-online-control' \
  --exclude='./.devbox-system-state/docker-engine' \
  -C "$source_root" .
(
  cd "$payload"
  find . -type f ! -name SHA256SUMS -print0 | sort -z |
    xargs -0 -r sha256sum > SHA256SUMS
)

if [[ -n "${DEVBOX_ONLINE_PUBLISH_SCRIPT:-}" ]]; then
  bash "$DEVBOX_ONLINE_PUBLISH_SCRIPT" "$payload"
else
  # Separate branch and Release per session, never replacing the last full
  # Docker image generation on the project's authoritative state branch.
  # ONLY the existing project branch is written in Git. Incremental
  # snapshots live as versioned Release generations and never overwrite the
  # last known-good complete snapshot pointer.
  online_tag="${base_tag}-online-${run_id}"
  DEVBOX_STATE_BRANCH="$base_branch" \
  DEVBOX_STATE_RELEASE_TAG="$online_tag" \
  DEVBOX_STATE_BACKEND=release \
  DEVBOX_STATE_COMMIT_RELEASE_POINTER=0 \
  DEVBOX_FULL_DOCKER_STATE=0 \
  PERSIST_ROOT="$payload" \
  PERSIST_LOCK_FILE="$control/publish.lock" \
    bash "$SCRIPT_DIR/save-git-state.sh"
  # This is only a metadata read. No snapshot chunks are fetched.
  generation="$(python3 "$SCRIPT_DIR/release_store.py" generation "$online_tag" "$payload")"
  [[ "$generation" =~ ^[0-9a-f]{32}$ ]] || {
    echo 'New remote generation not verified; refusing Git commit' >&2; exit 1;
  }
  bash "$SCRIPT_DIR/commit-online-checkpoint.sh" \
    "$seq" "$run_id" "$online_branch" "$online_tag" "$generation"
fi

# Atomic local incremental inventory promotion only after remote success.
rm -rf "$control/inventory.previous"
if [[ -d "$control/inventory" ]]; then mv "$control/inventory" "$control/inventory.previous"; fi
mv "$inventory" "$control/inventory"
printf '%s\n' "$seq" > "$control/sequence.tmp"
mv "$control/sequence.tmp" "$control/sequence"
printf '%s\n' "$run_id" > "$control/run-id.tmp"
mv "$control/run-id.tmp" "$control/run-id"
rm -rf "$control/inventory.previous"
echo "PASS: online checkpoint #$seq published to $online_branch; Docker and SSH stayed running."
