#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=state-common.sh
source "$SCRIPT_DIR/state-common.sh"

PERSIST_ROOT="${PERSIST_ROOT:-/home/runner}"
EXCLUDES_FILE="${PERSIST_EXCLUDES_FILE:-$SCRIPT_DIR/state-excludes.txt}"
LOCK_FILE="${PERSIST_LOCK_FILE:-/tmp/devbox-git-state.lock}"
CHUNK_BYTES="${DEVBOX_STATE_CHUNK_BYTES:-90M}"
MAX_BYTES="${DEVBOX_STATE_MAX_BYTES:-2100000000}"
APT_BASELINE_FILE="${DEVBOX_APT_BASELINE_FILE:-/tmp/devbox-apt-baseline.txt}"
BOOT_MARKER_FILE="${DEVBOX_BOOT_MARKER_FILE:-/tmp/devbox-boot.marker}"
SERVICE_BASELINE_FILE="${DEVBOX_SERVICE_BASELINE_FILE:-/tmp/devbox-service-baseline.txt}"

state_require_env
state_require_commands
[[ -d "$PERSIST_ROOT" ]] || { echo "Persistent root does not exist: $PERSIST_ROOT" >&2; exit 1; }
[[ -f "$EXCLUDES_FILE" ]] || { echo "State exclusions file does not exist: $EXCLUDES_FILE" >&2; exit 1; }

exec 9>"$LOCK_FILE"
if ! flock -w 300 9; then
  echo 'Timed out waiting for another state save to finish.' >&2
  exit 1
fi

work_dir="$(mktemp -d /tmp/devbox-state-save.XXXXXX)"
cleanup() {
  rm -rf "$work_dir"
}
trap cleanup EXIT

export GNUPGHOME="$work_dir/gnupg"
mkdir -m 700 "$GNUPGHOME"
state_prepare_git_auth "$work_dir"
remote_url="$(state_remote_url)"

sys_delta_archive=""
if [[ "$PERSIST_ROOT" == "/home/runner" ]] && command -v sudo >/dev/null 2>&1; then
  state_meta_dir="$PERSIST_ROOT/.devbox-system-state"
  mkdir -p "$state_meta_dir"

  # 1. Capture manually installed APT packages added during the session (delta from runner boot baseline).
  if [[ -f "$APT_BASELINE_FILE" ]] && command -v apt-mark >/dev/null 2>&1; then
    apt_delta="$(comm -23 <(apt-mark showmanual | sort -u) <(sort -u "$APT_BASELINE_FILE") | grep -E '^[a-z0-9][a-z0-9.+-]*[a-z0-9]$' || true)"
    if [[ -n "$apt_delta" ]]; then
      printf '%s\n' "$apt_delta" > "$state_meta_dir/apt-packages.txt"
    else
      rm -f "$state_meta_dir/apt-packages.txt"
    fi
  fi

  # 2. Capture services started during the session (base runner services are reconstructed normally).
  if [[ -f "$SERVICE_BASELINE_FILE" ]] && command -v systemctl >/dev/null 2>&1; then
    current_services="$(systemctl list-units --type=service --state=running --no-legend --no-pager 2>/dev/null | awk '{print $1}' | sort -u)"
    service_delta="$(comm -23 <(printf '%s\n' "$current_services") <(sort -u "$SERVICE_BASELINE_FILE") | grep -Ev '^(docker|containerd|tailscaled|ssh|sshd)\.service$' || true)"
    if [[ -n "$service_delta" ]]; then
      printf '%s\n' "$service_delta" > "$state_meta_dir/active-services.txt"
    else
      rm -f "$state_meta_dir/active-services.txt"
    fi
  fi

  # 3. Capture third-party APT sources/keyrings if added.
  mkdir -p "$state_meta_dir/apt-sources"
  if [[ -d /etc/apt/sources.list.d ]]; then
    find /etc/apt/sources.list.d -maxdepth 2 -type f \( -name '*.list' -o -name '*.sources' \) 2>/dev/null | while read -r sf; do
      base="$(basename "$sf")"
      if [[ "$base" != "ubuntu.sources" && "$base" != "github-cli.list" ]]; then
        cp -a "$sf" "$state_meta_dir/apt-sources/" 2>/dev/null || true
      fi
    done
  fi
  if [[ -d /etc/apt/keyrings ]]; then
    cp -a /etc/apt/keyrings/. "$state_meta_dir/apt-sources/" 2>/dev/null || true
  fi

  # 4. Capture the complete persistent system overlay. The fresh runner supplies kernel/runtime pseudo-filesystems; user/admin state is restored from this archive.
  sys_stage="$work_dir/sys-stage"
  mkdir -p "$sys_stage"
  for sys_dir in /usr/local /opt /etc /root /srv /var/local /var/spool/cron /var/lib; do
    [[ -d "$sys_dir" ]] || continue
    while IFS= read -r -d '' item; do
      rel="${item#/}"
      case "$rel" in
        opt/hostedtoolcache|opt/hostedtoolcache/*|opt/ghc|opt/ghc/*) continue ;;
        etc/resolv.conf|etc/hosts|etc/hostname|etc/mtab|etc/fstab|etc/machine-id|etc/credstore*) continue ;;
        etc/sudoers*|etc/shadow*|etc/gshadow*|etc/passwd*|etc/group*) continue ;;
        etc/ssh/ssh_host_*|etc/ca-certificates*|etc/ssl/certs*) continue ;;
        usr/local/lib/android|usr/local/lib/android/*|usr/local/.ghcup|usr/local/.ghcup/*) continue ;;
        var/lib/docker|var/lib/docker/*|var/lib/containerd|var/lib/containerd/*) continue ;;
        var/lib/apt|var/lib/apt/*|var/lib/dpkg|var/lib/dpkg/*) continue ;;
      esac
      if [[ -L "$item" ]]; then
        mkdir -p "$sys_stage/$(dirname "$rel")"
        cp -P "$item" "$sys_stage/$rel" 2>/dev/null || true
      elif [[ -f "$item" ]]; then
        mkdir -p "$sys_stage/$(dirname "$rel")"
        cp -a "$item" "$sys_stage/$rel" 2>/dev/null || true
      fi
    done < <(sudo find "$sys_dir" \( -type f -o -type l \) -print0 2>/dev/null || true)
  done

  if compgen -G "$sys_stage/*" >/dev/null 2>&1; then
    sys_delta_archive="$state_meta_dir/system-delta.tar.zst"
    sudo tar --zstd -cpf "$sys_delta_archive" -C "$sys_stage" .
    sudo chown "$(id -u):$(id -g)" "$sys_delta_archive"
  else
    rm -f "$state_meta_dir/system-delta.tar.zst"
  fi
fi

full_docker_state="${DEVBOX_FULL_DOCKER_STATE:-auto}"
if [[ ( "$full_docker_state" == "1" || ( "$full_docker_state" == "auto" && "$PERSIST_ROOT" == "/home/runner" ) ) ]] && command -v docker >/dev/null 2>&1; then
  mkdir -p "$PERSIST_ROOT/.devbox-system-state/docker-engine"
  bash "$SCRIPT_DIR/docker-engine-state.sh" save "$PERSIST_ROOT/.devbox-system-state/docker-engine"
elif [[ -e "$PERSIST_ROOT/.config/devbox/docker-projects.tsv" || -e "$PERSIST_ROOT/.devbox-docker-state" ]]; then
  # Backward-compatible synthetic/legacy tests only. Real Actions runners use the full engine snapshot above.
  python3 "$SCRIPT_DIR/docker-project-state.py" save "$PERSIST_ROOT"
fi

archive="$work_dir/snapshot.tar.zst"
encrypted="$work_dir/snapshot.tar.zst.gpg"
verify_archive="$work_dir/verify.tar.zst"
passfile="$work_dir/passphrase"
publish_dir="$work_dir/publish"
mkdir -p "$publish_dir"

echo "Creating persistent-state archive from $PERSIST_ROOT ..."
tar -I 'zstd -T0 -9' -cpf "$archive" \
  --anchored --exclude-from="$EXCLUDES_FILE" \
  -C "$PERSIST_ROOT" .

content_hash="$(sha256sum "$archive" | awk '{print $1}')"
printf '%s  snapshot.tar.zst\n' "$content_hash" > "$publish_dir/content.sha256"

state_write_passphrase_file "$passfile"
gpg --batch --yes --pinentry-mode loopback \
  --passphrase-file "$passfile" \
  --symmetric --cipher-algo AES256 --compress-algo none \
  --output "$encrypted" "$archive" >/dev/null 2>&1

encrypted_hash="$(sha256sum "$encrypted" | awk '{print $1}')"
printf '%s  snapshot.tar.zst.gpg\n' "$encrypted_hash" > "$publish_dir/manifest.sha256"

# Verify both integrity and decryptability before touching remote storage.
(
  cd "$work_dir"
  sha256sum -c "$publish_dir/manifest.sha256"
)
gpg --batch --yes --pinentry-mode loopback \
  --passphrase-file "$passfile" \
  --output "$verify_archive" \
  --decrypt "$encrypted" >/dev/null 2>&1
[[ "$(sha256sum "$verify_archive" | awk '{print $1}')" == "$content_hash" ]] || {
  echo 'Decrypted archive verification failed.' >&2
  exit 1
}
tar --zstd -tf "$verify_archive" >/dev/null

encrypted_size="$(stat -c '%s' "$encrypted")"
use_release=0
if [[ "$STATE_BACKEND" == "release" ]]; then
  state_has_gh_api || { echo 'Release backend requires authenticated repository access.' >&2; exit 1; }
  use_release=1
elif [[ "$STATE_BACKEND" == "auto" ]] && state_has_gh_api; then
  if state_release_exists; then
    use_release=1
  else
    status=$?
    [[ "$status" == 2 ]] || exit "$status"
    if (( encrypted_size > 1400000000 )); then use_release=1; fi
  fi
fi

if (( use_release == 0 )) && (( encrypted_size > MAX_BYTES )); then
  if [[ "$STATE_BACKEND" == "auto" ]] && state_has_gh_api; then
    use_release=1
  else
    echo "Persistent state is too large for the configured Git safety limit: ${encrypted_size} bytes > ${MAX_BYTES} bytes." >&2
    du -sh "$PERSIST_ROOT" >&2 || true
    exit 1
  fi
fi

# Skip redundant upload if plaintext content hash matches existing remote state.
if (( use_release == 1 )) && state_has_gh_api; then
  probe_dir="$work_dir/probe-rel"
  mkdir -p "$probe_dir"
  if state_fetch_release_to_dir "$probe_dir"; then
    if [[ -f "$probe_dir/content.sha256" ]]; then
      current_content_hash="$(awk 'NR==1 {print $1}' "$probe_dir/content.sha256" || true)"
      if [[ -n "$current_content_hash" && "$current_content_hash" == "$content_hash" ]]; then
        echo 'Persistent state is unchanged; existing GitHub Release snapshot kept.'
        exit 0
      fi
    fi
  else
    status=$?
    [[ "$status" == 2 ]] || exit "$status"
  fi
else
  probe_repo="$work_dir/probe"
  mkdir -p "$probe_repo"
  git -C "$probe_repo" init -q
  git -C "$probe_repo" remote add origin "$remote_url"
  if state_probe_branch "$probe_repo"; then
    git -C "$probe_repo" fetch -q --depth=1 origin "refs/heads/$STATE_BRANCH"
    current_content_hash="$(git -C "$probe_repo" show FETCH_HEAD:content.sha256 2>/dev/null | awk 'NR==1 {print $1}' || true)"
    if [[ -n "$current_content_hash" && "$current_content_hash" == "$content_hash" ]]; then
      echo 'Persistent state is unchanged; existing state commit kept.'
      exit 0
    fi
  else
    status=$?
    if [[ "$status" -ne 2 ]]; then
      exit "$status"
    fi
  fi
fi

split -b "$CHUNK_BYTES" -d -a 4 "$encrypted" "$publish_dir/state.part-"
chunk_count="$(find "$publish_dir" -maxdepth 1 -type f -name 'state.part-*' | wc -l | tr -d ' ')"
[[ "$chunk_count" -gt 0 ]] || { echo 'Snapshot splitting produced no chunks.' >&2; exit 1; }

backend_label="git-branch"
(( use_release == 1 )) && backend_label="github-release"

cat > "$publish_dir/metadata.txt" <<EOF
format=devbox-git-state-v2
backend=$backend_label
created_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
source_repository=${GITHUB_REPOSITORY:-local}
source_run_id=${GITHUB_RUN_ID:-local}
encrypted_bytes=$encrypted_size
chunks=$chunk_count
EOF

if (( use_release == 1 )); then
  state_publish_release_from_dir "$publish_dir"
  echo "Persistent state saved successfully to GitHub Release ($STATE_RELEASE_TAG): $encrypted_size encrypted bytes in $chunk_count chunk(s)."
else
  publish_repo="$work_dir/publish-repo"
  mkdir -p "$publish_repo"
  git -C "$publish_repo" init -q
  git -C "$publish_repo" config user.name 'devbox-state-bot'
  git -C "$publish_repo" config user.email 'devbox-state-bot@users.noreply.github.com'
  git -C "$publish_repo" config core.compression 0
  git -C "$publish_repo" config pack.compression 0
  git -C "$publish_repo" checkout -q --orphan "$STATE_BRANCH"
  cp -a "$publish_dir"/. "$publish_repo"/
  git -C "$publish_repo" add -A
  git -C "$publish_repo" commit -q -m "devbox state $(date -u +%Y-%m-%dT%H:%M:%SZ)"
  git -C "$publish_repo" remote add origin "$remote_url"

  # The remote ref changes only here, after the new state has been fully verified.
  git -C "$publish_repo" push -q --force origin "HEAD:refs/heads/$STATE_BRANCH"

  echo "Persistent state saved successfully to Git branch ($STATE_BRANCH): $encrypted_size encrypted bytes in $chunk_count chunk(s)."
fi