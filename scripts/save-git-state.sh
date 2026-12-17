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
SERVICE_BASELINE_FILE="${DEVBOX_SERVICE_BASELINE_FILE:-/tmp/devbox-service-baseline.txt}"

state_require_env
state_require_commands
ZSTD_LEVEL="${DEVBOX_STATE_ZSTD_LEVEL:-1}"
[[ "$ZSTD_LEVEL" =~ ^[1-9]$ ]] || {
  echo 'DEVBOX_STATE_ZSTD_LEVEL must be between 1 and 9.' >&2
  exit 2
}
snapshot_started=$SECONDS
[[ -d "$PERSIST_ROOT" ]] || { echo "Persistent root does not exist: $PERSIST_ROOT" >&2; exit 1; }
[[ -f "$EXCLUDES_FILE" ]] || { echo "State exclusions file does not exist: $EXCLUDES_FILE" >&2; exit 1; }

exec 9>"$LOCK_FILE"
if ! flock -w "${DEVBOX_LOCK_WAIT_SECONDS:-1200}" 9; then
  echo 'Timed out waiting for another state save to finish.' >&2
  exit 1
fi

tmp_base=/var/tmp
[[ -d "$tmp_base" && -w "$tmp_base" ]] || tmp_base=/tmp
work_dir="$(mktemp -d "$tmp_base/devbox-state-save.XXXXXX")"
export TMPDIR="$work_dir"
cleanup() {
  echo "METRIC: snapshot total seconds=$((SECONDS - snapshot_started))"
  rm -rf "$work_dir"
}
trap cleanup EXIT

write_save_receipt() {
  local commit_sha="$1" tag="$2" gen="$3" sha="$4" unchanged="$5"
  [[ -n "${DEVBOX_SAVE_RECEIPT_FILE:-}" ]] || return 0
  local tmp_receipt="${DEVBOX_SAVE_RECEIPT_FILE}.tmp.$$"
  mkdir -p "$(dirname "$DEVBOX_SAVE_RECEIPT_FILE")"
  python3 - "$tmp_receipt" "$STATE_BRANCH" "$commit_sha" "$tag" "$gen" "$sha" "$unchanged" <<'PY'
import json, os, sys
path, branch, commit_sha, tag, gen, sha, unchanged = sys.argv[1:8]
data = {
    "branch": branch,
    "commit": commit_sha,
    "release_tag": tag,
    "generation": gen,
    "content_sha256": sha,
    "unchanged": unchanged == "1",
}
with open(path, "w", encoding="utf-8") as f:
    json.dump(data, f, sort_keys=True)
    f.write("\n")
os.chmod(path, 0o600)
PY
  mv -f "$tmp_receipt" "$DEVBOX_SAVE_RECEIPT_FILE"
}

check_base_commit_cas() {
  local actual="${1:-}"
  [[ -n "$actual" ]] || actual="EMPTY"
  [[ -n "${DEVBOX_BASE_COMMIT_FILE:-}" && -f "${DEVBOX_BASE_COMMIT_FILE}" ]] || return 0
  local expected
  expected="$(tr -d '[:space:]' < "$DEVBOX_BASE_COMMIT_FILE")"
  [[ -n "$expected" ]] || return 0
  if [[ "$actual" != "$expected" ]]; then
    echo 'Concurrent remote state update detected; refusing overwrite.' >&2
    exit 1
  fi
}

update_base_commit() {
  local new_commit="$1"
  [[ -n "${DEVBOX_BASE_COMMIT_FILE:-}" ]] || return 0
  local tmp_base_file="${DEVBOX_BASE_COMMIT_FILE}.tmp.$$"
  mkdir -p "$(dirname "$DEVBOX_BASE_COMMIT_FILE")"
  umask 077
  printf '%s\n' "$new_commit" > "$tmp_base_file"
  mv -f "$tmp_base_file" "$DEVBOX_BASE_COMMIT_FILE"
}

export GNUPGHOME="$work_dir/gnupg"
mkdir -m 700 "$GNUPGHOME"
state_prepare_git_auth "$work_dir"
remote_url="$(state_remote_url)"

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
  mkdir -p "$state_meta_dir/apt-sources" "$state_meta_dir/apt-sources/usr-share-keyrings"
  if [[ -d /etc/apt/sources.list.d ]]; then
    find /etc/apt/sources.list.d -maxdepth 2 -type f \( -name '*.list' -o -name '*.sources' \) 2>/dev/null | while read -r sf; do
      base="$(basename "$sf")"
      if [[ "$base" != "ubuntu.sources" && "$base" != "github-cli.list" ]]; then
        cp -a "$sf" "$state_meta_dir/apt-sources/" 2>/dev/null || true
        while IFS= read -r kp; do
          [[ -n "$kp" ]] || continue
          if [[ "$kp" == /usr/share/keyrings/* && -f "$kp" ]]; then
            cp -a "$kp" "$state_meta_dir/apt-sources/usr-share-keyrings/$(basename "$kp")" 2>/dev/null || true
          fi
        done < <(state_extract_apt_signed_by_paths "$sf")
      fi
    done
  fi
  if [[ -d /etc/apt/keyrings ]]; then
    cp -a /etc/apt/keyrings/. "$state_meta_dir/apt-sources/" 2>/dev/null || true
  fi

  # 4. Capture only the cumulative system delta created after the session baseline.
  bash "$SCRIPT_DIR/system-delta-state.sh" save "$state_meta_dir"
fi

# Persist application-consistent SQL exports for targeted disaster recovery.
# Hot snapshots remain crash-consistent; dumps are verified independently.
if [[ "${DEVBOX_DB_LOGICAL_BACKUP:-0}" == 1 && "${DEVBOX_FINAL_SAVE:-0}" != 1 ]]; then
  bash "$SCRIPT_DIR/database-logical-state.sh" capture "$PERSIST_ROOT/.devbox-system-state/db-logical"
fi
docker_started=$SECONDS
full_docker_state="${DEVBOX_FULL_DOCKER_STATE:-auto}"
if [[ ( "$full_docker_state" == "1" || ( "$full_docker_state" == "auto" && "$PERSIST_ROOT" == "/home/runner" ) ) ]] && command -v docker >/dev/null 2>&1; then
  mkdir -p "$PERSIST_ROOT/.devbox-system-state/docker-engine"
  docker_capture_mode=save
  if [[ "${DEVBOX_DOCKER_HOT_SNAPSHOT:-0}" == 1 && "${DEVBOX_FINAL_SAVE:-0}" != 1 ]]; then
    docker_capture_mode=hot-save
  fi
  bash "$SCRIPT_DIR/docker-engine-state.sh" "$docker_capture_mode" "$PERSIST_ROOT/.devbox-system-state/docker-engine"
elif [[ -e "$PERSIST_ROOT/.config/devbox/docker-projects.tsv" || -e "$PERSIST_ROOT/.devbox-docker-state" ]]; then
  # Backward-compatible synthetic/legacy tests only. Real Actions runners use the full engine snapshot above.
  python3 "$SCRIPT_DIR/docker-project-state.py" save "$PERSIST_ROOT"
fi
echo "METRIC: snapshot docker seconds=$((SECONDS - docker_started))"

# V3: content-addressed encrypted chunks independent of project types.
incremental_mode=0
if [[ "${DEVBOX_INCREMENTAL_BACKEND:-0}" == 1 ]]; then
  [[ "$STATE_BACKEND" == release && "${DEVBOX_STATE_COMMIT_RELEASE_POINTER:-0}" == 1 ]] || {
    echo 'Incremental backend requires Release transport and immutable Git pointer.' >&2; exit 2;
  }
  state_has_gh_api || { echo 'Incremental backend requires GitHub Release access.' >&2; exit 1; }
  incremental_mode=1
fi
rotating_mode=0
if (( incremental_mode )) && [[ "${DEVBOX_INCREMENTAL_RELEASE_ROTATION:-0}" == 1 ]]; then
  rotating_mode=1
fi

extra_tar_excludes=()
if [[ "${DEVBOX_FINAL_SAVE:-0}" != 1 ]]; then
  # tailscaled runs as root with 0600 files during live periodic checkpoints;
  # stop-tailscale.sh stops and chowns this directory before DEVBOX_FINAL_SAVE=1.
  extra_tar_excludes+=(--exclude='./.devbox-identities/*/tailscale')
fi

if (( incremental_mode )); then
  archive="$work_dir/snapshot.tar"
  echo 'Creating exact multi-project tar for content-addressed publication ...'
  phase_started=$SECONDS
  tar --sort=name --format=posix --sparse --sparse-version=0.0 --pax-option=exthdr.name=%d/PaxHeaders/%f,delete=atime,delete=ctime --acls --xattrs --numeric-owner -cpf "$archive" --anchored --exclude-from="$EXCLUDES_FILE" "${extra_tar_excludes[@]}" -C "$PERSIST_ROOT" .
  content_hash="$(sha256sum "$archive" | awk '{print $1}')"
  tar -tf "$archive" >/dev/null
  echo "METRIC: incremental source archive seconds=$((SECONDS - phase_started))"

  previous_tag=''
  previous_generation=''
  probe_commit=''
  probe_repo="$work_dir/previous-pointer"
  git -C "$work_dir" init -q previous-pointer
  git -C "$probe_repo" remote add origin "$remote_url"
  if state_probe_branch "$probe_repo"; then
    pointer_hash="$(state_git_read_content_hash "$probe_repo")"
    probe_commit="$(git -C "$probe_repo" rev-parse FETCH_HEAD 2>/dev/null || true)"
    check_base_commit_cas "$probe_commit"
    pointer_file="$(git -C "$probe_repo" show FETCH_HEAD:release-pointer.txt 2>/dev/null || true)"
    pointer_type="$(printf '%s\n' "$pointer_file" | sed -n '1p')"
    if [[ "$pointer_type" == 'format=devbox-chunk-pointer-v1' ||
          "$pointer_type" == 'format=devbox-rotating-pointer-v1' ]]; then
      previous_tag="$(printf '%s\n' "$pointer_file" | sed -n '2s/^release_tag=//p')"
      previous_generation="$(printf '%s\n' "$pointer_file" | sed -n '3s/^generation=//p')"
      [[ "$previous_generation" =~ ^[0-9a-f]{32}$ ]] || {
        echo 'Invalid previous incremental generation ID.' >&2; exit 1;
      }
      if [[ "$pointer_hash" == "$content_hash" ]]; then
        if [[ "$pointer_type" == 'format=devbox-rotating-pointer-v1' ]]; then
          remote_hash="$(state_release_rotating_digest "$previous_tag" "$previous_generation")"
        else
          remote_hash="$(state_release_incremental_digest "$previous_generation")"
        fi
        if [[ "$remote_hash" == "$content_hash" ]]; then
          write_save_receipt "$probe_commit" "$previous_tag" "$previous_generation" "$content_hash" 1
          echo 'PASS: incremental snapshot unchanged, immutable verified pointer retained.'
          exit 0
        fi
      fi
    fi
  else
    probe_status=$?
    [[ "$probe_status" == 2 ]] || exit "$probe_status"
    check_base_commit_cas ""
  fi

  staged="$work_dir/incremental"
  mkdir -p "$staged"
  if (( rotating_mode )); then
    # Source tags are bound to this project's base Release prefix and validated
    # before publication. Historical V3 generations migrate without reupload.
    state_release_rotating_index "$previous_tag" "$previous_generation" > "$work_dir/known-locations.tsv"
    cut -f1 "$work_dir/known-locations.tsv" > "$work_dir/known-assets.txt"
  else
    state_release_incremental_assets > "$work_dir/known-assets.txt"
  fi
  phase_started=$SECONDS
  python3 "$SCRIPT_DIR/incremental_archive.py" stage "$archive" "$staged" "$work_dir/known-assets.txt"
  echo "METRIC: incremental staging seconds=$((SECONDS - phase_started))"
  phase_started=$SECONDS
  if (( rotating_mode )); then
    read -r published_tag committed_generation < <(
      state_publish_rotating_from_dir "$staged" "$previous_tag" "$previous_generation"
    )
    [[ "$published_tag" == "$STATE_RELEASE_TAG"-g* &&
       "$committed_generation" =~ ^[0-9a-f]{32}$ ]] || {
      echo 'Rotating Release did not confirm immutable destination and generation.' >&2; exit 1;
    }
    pointer_format=devbox-rotating-pointer-v1
  else
    committed_generation="$(state_publish_incremental_from_dir "$staged" | tail -n 1)"
    [[ "$committed_generation" =~ ^[0-9a-f]{32}$ ]] || {
      echo 'Incremental Release generation not committed; refusing Git pointer.' >&2; exit 1;
    }
    published_tag="$STATE_RELEASE_TAG"
    pointer_format=devbox-chunk-pointer-v1
  fi
  echo "METRIC: incremental upload seconds=$((SECONDS - phase_started))"
  publish_dir="$work_dir/release-pointer"
  mkdir -p "$publish_dir"
  cat > "$publish_dir/release-pointer.txt" <<EOF
format=$pointer_format
release_tag=$published_tag
generation=$committed_generation
content_sha256=$content_hash
EOF
else
archive="$work_dir/snapshot.tar.zst"
encrypted="$work_dir/snapshot.tar.zst.gpg"
passfile="$work_dir/passphrase"
publish_dir="$work_dir/publish"
mkdir -p "$publish_dir"

echo "Creating persistent-state archive from $PERSIST_ROOT ..."
echo "METRIC: snapshot compression level=$ZSTD_LEVEL"
compress_started=$SECONDS
tar -I "zstd -T0 -$ZSTD_LEVEL" -cpf "$archive" \
  --anchored --exclude-from="$EXCLUDES_FILE" "${extra_tar_excludes[@]}" \
  -C "$PERSIST_ROOT" .

content_hash="$(sha256sum "$archive" | awk '{print $1}')"
printf '%s  snapshot.tar.zst\n' "$content_hash" > "$publish_dir/content.sha256"
echo "METRIC: snapshot compress seconds=$((SECONDS - compress_started))"

state_write_passphrase_file "$passfile"
encrypt_started=$SECONDS
gpg --batch --yes --pinentry-mode loopback \
  --passphrase-file "$passfile" \
  --symmetric --cipher-algo AES256 --compress-algo none \
  --output "$encrypted" "$archive" >/dev/null 2>&1

encrypted_hash="$(sha256sum "$encrypted" | awk '{print $1}')"
printf '%s  snapshot.tar.zst.gpg\n' "$encrypted_hash" > "$publish_dir/manifest.sha256"
echo "METRIC: snapshot encrypt seconds=$((SECONDS - encrypt_started))"

verify_started=$SECONDS
# Verify both integrity and decryptability before touching remote storage.
(
  cd "$work_dir"
  sha256sum -c "$publish_dir/manifest.sha256"
)
# Decrypt to a streaming SHA-256 sink: verification is byte-for-byte
# equivalent but does not duplicate the entire multi-GB plaintext archive.
decrypted_hash="$(
  gpg --batch --yes --pinentry-mode loopback \
    --passphrase-file "$passfile" \
    --decrypt "$encrypted" 2>/dev/null |
    sha256sum | awk '{print $1}'
)"
[[ "$decrypted_hash" == "$content_hash" ]] || {
  echo 'Decrypted archive verification failed.' >&2
  exit 1
}
# The exact same plaintext archive was hashed above; list it to validate tar.
tar --zstd -tf "$archive" >/dev/null
echo "METRIC: snapshot verify seconds=$((SECONDS - verify_started))"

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

# PR #11: compare only lightweight digests. Never fetch multi-GB chunks
# merely to determine whether the plaintext snapshot changed.
if (( use_release == 1 )) && state_has_gh_api; then
  current_content_hash=''
  if [[ "${DEVBOX_STATE_COMMIT_RELEASE_POINTER:-0}" == 1 ]]; then
    # Git is authoritative. A Release upload may have succeeded while Git
    # push failed; do NOT skip before checking the committed Git pointer.
    probe_repo="$work_dir/probe-pointer"
    git -C "$work_dir" init -q probe-pointer
    git -C "$probe_repo" remote add origin "$remote_url"
    if state_probe_branch "$probe_repo"; then
      phase_started=$SECONDS
      pointer_content_hash="$(state_git_read_content_hash "$probe_repo")"
      echo "METRIC: Git pointer digest lookup seconds=$((SECONDS - phase_started))"
      if [[ "$pointer_content_hash" == "$content_hash" ]]; then
        if current_content_hash="$(state_release_content_hash)"; then
          [[ "$current_content_hash" =~ ^[0-9a-f]{64}$ ]] || {
            echo 'Invalid Release digest response.' >&2; exit 1;
          }
          if [[ "$current_content_hash" == "$content_hash" ]]; then
            echo 'Persistent state is unchanged; existing Git pointer and verified Release kept.'
            exit 0
          fi
        else
          status=$?
          [[ "$status" == 2 ]] || exit "$status"
        fi
      fi
    else
      status=$?
      [[ "$status" == 2 ]] || exit "$status"
    fi
  else
    phase_started=$SECONDS
    if current_content_hash="$(state_release_content_hash)"; then
      echo "METRIC: Release manifest-only digest lookup seconds=$((SECONDS - phase_started))"
      [[ "$current_content_hash" =~ ^[0-9a-f]{64}$ ]] || {
        echo 'Invalid Release digest response.' >&2; exit 1;
      }
      if [[ "$current_content_hash" == "$content_hash" ]]; then
        echo 'Persistent state is unchanged; existing GitHub Release snapshot kept.'
        exit 0
      fi
    else
      status=$?
      [[ "$status" == 2 ]] || exit "$status"
    fi
  fi
else
  probe_repo="$work_dir/probe"
  mkdir -p "$probe_repo"
  git -C "$probe_repo" init -q
  git -C "$probe_repo" remote add origin "$remote_url"
  if state_probe_branch "$probe_repo"; then
    phase_started=$SECONDS
    current_content_hash="$(state_git_read_content_hash "$probe_repo")"
    echo "METRIC: previous snapshot digest lookup seconds=$((SECONDS - phase_started))"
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

publish_started=$SECONDS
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
  committed_generation="$(state_publish_release_from_dir "$publish_dir" | tail -n 1)"
  echo "Persistent state saved successfully to GitHub Release ($STATE_RELEASE_TAG): $encrypted_size encrypted bytes in $chunk_count chunk(s)."
  if [[ "${DEVBOX_STATE_COMMIT_RELEASE_POINTER:-0}" != 1 ]]; then
    echo "METRIC: snapshot publish seconds=$((SECONDS - publish_started))"
    exit 0
  fi
  [[ "$committed_generation" =~ ^[0-9a-f]{32}$ ]] || {
    echo 'Release did not confirm an immutable generation ID; refusing Git pointer publication.' >&2
    exit 1
  }
  # The Git branch now tracks only small immutable Release pointers. Large
  # Docker snapshots remain in verified Release assets, not in Git history.
  pointer_dir="$work_dir/release-pointer"
  mkdir -p "$pointer_dir"
  cat > "$pointer_dir/release-pointer.txt" <<EOF
format=devbox-release-pointer-v1
release_tag=$STATE_RELEASE_TAG
generation=$committed_generation
content_sha256=$content_hash
EOF
  publish_dir="$pointer_dir"
fi

fi # incremental_mode; both transports publish one tiny immutable Git pointer
if (( incremental_mode )); then
  publish_started=$SECONDS
  state_bytes="$(stat -c '%s' "$archive")"
else
  state_bytes="$encrypted_size"
fi

  publish_repo="$work_dir/publish-repo"
  mkdir -p "$publish_repo"
  git -C "$publish_repo" init -q
  git -C "$publish_repo" config user.name 'devbox-state-bot'
  git -C "$publish_repo" config user.email 'devbox-state-bot@users.noreply.github.com'
  git -C "$publish_repo" config core.compression 0
  git -C "$publish_repo" config pack.compression 0
  git -C "$publish_repo" checkout -q --orphan "$STATE_BRANCH"
  cp -a "$publish_dir"/. "$publish_repo"/
  phase_started=$SECONDS
  git -C "$publish_repo" add -A
  echo "METRIC: git add seconds=$((SECONDS - phase_started))"
  git -C "$publish_repo" remote add origin "$remote_url"

  # Preserve every verified state generation in the same project's Git branch.
  # Fetch commit/tree metadata only; avoid downloading previous large payloads.
  parent_commit=''
  if state_probe_branch "$publish_repo"; then
    git -C "$publish_repo" fetch -q --no-tags --depth=1 --filter=blob:none \
      origin "refs/heads/$STATE_BRANCH"
    parent_commit="$(git -C "$publish_repo" rev-parse FETCH_HEAD)"
    check_base_commit_cas "$parent_commit"
    if [[ -n "${probe_commit:-}" && "$parent_commit" != "$probe_commit" ]]; then
      echo 'Concurrent remote state update detected; refusing overwrite.' >&2
      exit 1
    fi
  else
    probe_status=$?
    [[ "$probe_status" -eq 2 ]] || exit "$probe_status"
    check_base_commit_cas ""
  fi

  phase_started=$SECONDS
  tree_id="$(git -C "$publish_repo" write-tree)"
  if [[ -n "$parent_commit" ]]; then
    new_commit="$(printf 'devbox state %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" |
      git -C "$publish_repo" commit-tree "$tree_id" -p "$parent_commit")"
  else
    new_commit="$(printf 'devbox state %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" |
      git -C "$publish_repo" commit-tree "$tree_id")"
  fi
  git -C "$publish_repo" update-ref "refs/heads/$STATE_BRANCH" "$new_commit"
  echo "METRIC: git commit seconds=$((SECONDS - phase_started))"

  # Never force-push. A concurrent writer's new commit must be rejected rather
  # than overwritten; the previous snapshot stays reachable.
  phase_started=$SECONDS
  git -C "$publish_repo" push -q origin "refs/heads/$STATE_BRANCH:refs/heads/$STATE_BRANCH"
  echo "METRIC: git push seconds=$((SECONDS - phase_started)) source_bytes=$state_bytes"

  update_base_commit "$new_commit"
  write_save_receipt "$new_commit" "${published_tag:-$STATE_RELEASE_TAG}" "${committed_generation:-}" "$content_hash" 0
  echo "Persistent state saved successfully to Git branch ($STATE_BRANCH): verified generation in commit $new_commit."
  echo "METRIC: snapshot publish seconds=$((SECONDS - publish_started))"
