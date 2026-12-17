#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=state-common.sh
source "$SCRIPT_DIR/state-common.sh"

PERSIST_ROOT="${PERSIST_ROOT:-/home/runner}"
persisted_active_services=()
AUDIT_ONLY=0
AUDIT_MODE="${DEVBOX_AUDIT_MODE:-full}"
case "${1:-}" in
  "") ;;
  --audit) AUDIT_ONLY=1 ;;
  --audit-full) AUDIT_ONLY=1; AUDIT_MODE=full ;;
  *) echo "Unknown restore option" >&2; exit 2 ;;
esac

state_require_env
state_require_commands

tmp_base=/var/tmp
[[ -d "$tmp_base" && -w "$tmp_base" ]] || tmp_base=/tmp
work_dir="$(mktemp -d "$tmp_base/devbox-state-restore.XXXXXX")"
export TMPDIR="$work_dir"
cleanup() {
  rm -rf "$work_dir"
}
trap cleanup EXIT

record_base_commit() {
  local val="$1"
  (( ! AUDIT_ONLY )) || return 0
  [[ -n "${DEVBOX_BASE_COMMIT_FILE:-}" ]] || return 0
  local tmp_base_file="${DEVBOX_BASE_COMMIT_FILE}.tmp.$$"
  mkdir -p "$(dirname "$DEVBOX_BASE_COMMIT_FILE")"
  umask 077
  printf '%s\n' "$val" > "$tmp_base_file"
  mv -f "$tmp_base_file" "$DEVBOX_BASE_COMMIT_FILE"
}

export GNUPGHOME="$work_dir/gnupg"
mkdir -m 700 "$GNUPGHOME"
state_prepare_git_auth "$work_dir"
remote_url="$(state_remote_url)"

payload_dir="$work_dir/payload"
mkdir -p "$payload_dir"
snapshot_commit="release:$STATE_RELEASE_TAG"

loaded_from_release=0
snapshot_is_incremental=0
pointer_content_hash=''

# Prefer the immutable generation recorded in the selected project's Git
# branch, so an interrupted next upload cannot silently change the recovery
# point. Older branches with encrypted chunks remain backward compatible.
if [[ "$STATE_BACKEND" == "git" || "${DEVBOX_STATE_COMMIT_RELEASE_POINTER:-0}" == 1 ]]; then
  pointer_repo="$work_dir/pointer-repo"
  git -C "$work_dir" init -q pointer-repo
  git -C "$pointer_repo" remote add origin "$remote_url"
  if state_probe_branch "$pointer_repo"; then
    git -C "$pointer_repo" fetch -q --no-tags --depth=1 --filter=blob:none \
      origin "refs/heads/$STATE_BRANCH"
    pointer_file="$work_dir/release-pointer.txt"
    if git -C "$pointer_repo" show FETCH_HEAD:release-pointer.txt > "$pointer_file" 2>/dev/null; then
      pointer_format="$(sed -n '1p' "$pointer_file")"
      pointer_tag="$(sed -n '2s/^release_tag=//p' "$pointer_file")"
      pointer_generation="$(sed -n '3s/^generation=//p' "$pointer_file")"
      pointer_content_hash="$(sed -n '4s/^content_sha256=//p' "$pointer_file")"
      expected_pointer_tag="$STATE_RELEASE_TAG"
      if [[ "$pointer_format" == 'format=devbox-rotating-pointer-v1' ]]; then
        expected_pointer_tag="$STATE_RELEASE_TAG-g$pointer_generation"
      fi
      if [[ "$pointer_format" != 'format=devbox-release-pointer-v1' &&
            "$pointer_format" != 'format=devbox-chunk-pointer-v1' &&
            "$pointer_format" != 'format=devbox-rotating-pointer-v1' ||
            "$pointer_tag" != "$expected_pointer_tag" ||
            ! "$pointer_generation" =~ ^[0-9a-f]{32}$ ||
            ! "$pointer_content_hash" =~ ^[0-9a-f]{64}$ ||
            "$(wc -l < "$pointer_file")" -ne 4 ]]; then
        echo 'Invalid immutable Release pointer in state branch.' >&2
        exit 1
      fi
      fetched_commit="$(git -C "$pointer_repo" rev-parse FETCH_HEAD)"
      if [[ -n "${DEVBOX_EXPECT_COMMIT:-}" && "$fetched_commit" != "$DEVBOX_EXPECT_COMMIT" ]]; then
        echo "Expected remote commit ${DEVBOX_EXPECT_COMMIT} but found ${fetched_commit}." >&2
        exit 1
      fi
      if [[ -n "${DEVBOX_EXPECT_TAG:-}" && "$pointer_tag" != "$DEVBOX_EXPECT_TAG" ]]; then
        echo "Expected release tag ${DEVBOX_EXPECT_TAG} but found ${pointer_tag}." >&2
        exit 1
      fi
      if [[ -n "${DEVBOX_EXPECT_GENERATION:-}" && "$pointer_generation" != "$DEVBOX_EXPECT_GENERATION" ]]; then
        echo "Expected generation ${DEVBOX_EXPECT_GENERATION} but found ${pointer_generation}." >&2
        exit 1
      fi
      if [[ -n "${DEVBOX_EXPECT_CONTENT_SHA256:-}" && "$pointer_content_hash" != "$DEVBOX_EXPECT_CONTENT_SHA256" ]]; then
        echo "Expected content SHA-256 ${DEVBOX_EXPECT_CONTENT_SHA256} but found ${pointer_content_hash}." >&2
        exit 1
      fi
      state_has_gh_api || {
        echo 'Release pointer requires authorized remote asset access.' >&2
        exit 1
      }
      if (( AUDIT_ONLY )) && [[ "$AUDIT_MODE" == "verified" && "$pointer_format" == 'format=devbox-rotating-pointer-v1' ]]; then
        DEVBOX_EXPECT_CONTENT_SHA256="$pointer_content_hash" state_release_helper rotating-audit-verified . "$pointer_generation" "$pointer_tag" >/dev/null
        printf "PASS: verified incremental audit; generation=%s; content_sha256=%s; snapshot_commit=git-pointer:%s\n" \
          "$pointer_generation" "$pointer_content_hash" "$fetched_commit"
        exit 0
      fi
      if [[ "$pointer_format" == 'format=devbox-rotating-pointer-v1' ]]; then
        state_fetch_rotating_to_dir "$payload_dir" "$pointer_tag" "$pointer_generation"
        snapshot_is_incremental=1
      elif [[ "$pointer_format" == 'format=devbox-chunk-pointer-v1' ]]; then
        state_fetch_incremental_to_dir "$payload_dir" "$pointer_generation"
        snapshot_is_incremental=1
      else
        state_fetch_release_to_dir "$payload_dir" "$pointer_generation"
      fi
      loaded_from_release=1
      snapshot_commit="git-pointer:${fetched_commit}"
      base_commit_to_record="$fetched_commit"
    fi
  else
    probe_status=$?
    [[ "$probe_status" -eq 2 ]] || exit "$probe_status"
  fi
fi

if (( loaded_from_release == 0 )) && [[ "$STATE_BACKEND" != "git" ]] && state_has_gh_api; then
  set +e
  state_fetch_release_to_dir "$payload_dir"
  rel_status=$?
  set -e
  if [[ "$rel_status" -eq 0 ]]; then
    loaded_from_release=1
  elif [[ "$rel_status" -ne 2 ]]; then
    exit "$rel_status"
  fi
fi

if (( loaded_from_release == 0 )); then
  repo_dir="$work_dir/repo"
  mkdir -p "$repo_dir"
  git -C "$repo_dir" init -q
  git -C "$repo_dir" remote add origin "$remote_url"

  if state_probe_branch "$repo_dir"; then
    :
  else
    status=$?
    if [[ "$status" -eq 2 ]]; then
      if (( AUDIT_ONLY )); then
        echo "Audit failed: no snapshot exists." >&2
        exit 1
      fi
      echo 'No persistent state branch or release found; starting with a fresh user state.'
      record_base_commit 'EMPTY'
      exit 0
    fi
    exit "$status"
  fi

  phase_started=$SECONDS
  git -C "$repo_dir" fetch -q --no-tags --depth=1 origin "refs/heads/$STATE_BRANCH"
  echo "METRIC: snapshot git fetch seconds=$((SECONDS - phase_started))"
  phase_started=$SECONDS
  git -C "$repo_dir" checkout -q --detach FETCH_HEAD
  echo "METRIC: snapshot git checkout seconds=$((SECONDS - phase_started))"
  # The checkout already contains the verified payload inputs. Do not copy
  # the entire checkout (including its object database) into a second directory.
  payload_dir="$repo_dir"
  snapshot_commit="$(git -C "$repo_dir" rev-parse HEAD)"
  base_commit_to_record="$snapshot_commit"
  if [[ -n "${DEVBOX_EXPECT_COMMIT:-}" && "$snapshot_commit" != "$DEVBOX_EXPECT_COMMIT" ]]; then
    echo "Expected remote commit ${DEVBOX_EXPECT_COMMIT} but found ${snapshot_commit}." >&2
    exit 1
  fi
fi

if (( snapshot_is_incremental )); then
  [[ -f "$payload_dir/snapshot.tar" && -f "$payload_dir/content.sha256" ]] || {
    echo 'Incomplete incremental archive reconstruction.' >&2; exit 1;
  }
else
  [[ -f "$payload_dir/manifest.sha256" && -f "$payload_dir/content.sha256" ]] || {
    echo 'Persistent state manifest is missing.' >&2; exit 1;
  }
fi
if [[ -n "$pointer_content_hash" ]]; then
  actual_pointer_content="$(awk 'NR==1 {print $1}' "$payload_dir/content.sha256")"
  [[ "$actual_pointer_content" == "$pointer_content_hash" ]] || {
    echo 'Historical Release pointer content hash mismatch.' >&2
    exit 1
  }
fi
if (( snapshot_is_incremental == 0 )); then
  compgen -G "$payload_dir/state.part-*" >/dev/null || { echo 'Persistent state chunks are missing.' >&2; exit 1; }
fi

encrypted="$work_dir/snapshot.tar.zst.gpg"
archive="$work_dir/snapshot.tar.zst"
passfile="$work_dir/passphrase"

if (( snapshot_is_incremental )); then
  archive="$payload_dir/snapshot.tar"
  archive_options=()
  archive_bytes="$(stat -c %s "$archive")"
  actual_sha="$(sha256sum "$archive" | awk '{print $1}')"
  [[ "$actual_sha" == "$pointer_content_hash" ]] || {
    echo 'Incremental archive Git pointer integrity mismatch.' >&2; exit 1;
  }
  echo 'PASS: immutable incremental content blocks reconstructed and verified.'
else
  archive_options=(--zstd)
  cat "$payload_dir"/state.part-* > "$encrypted"
verify_digest() {
  local manifest="$1" file="$2" expected name actual
  read -r expected name < "$manifest"
  [[ "$expected" =~ ^[0-9a-f]{64}$ && "$name" == "${file##*/}" ]] || return 1
  actual="$(sha256sum "$file")"
  [[ "${actual%% *}" == "$expected" ]]
}
verify_digest "$payload_dir/manifest.sha256" "$encrypted" || { echo "Encrypted archive SHA-256 verification failed." >&2; exit 1; }
echo "PASS: encrypted archive SHA-256 verified"

state_write_passphrase_file "$passfile"
gpg --batch --yes --pinentry-mode loopback \
  --passphrase-file "$passfile" \
  --output "$archive" \
  --decrypt "$encrypted" >/dev/null 2>&1
verify_digest "$payload_dir/content.sha256" "$archive" || { echo "Decrypted archive SHA-256 verification failed." >&2; exit 1; }
echo "PASS: decrypted archive SHA-256 verified"
  archive_bytes="$(stat -c %s "$encrypted")"
fi

# Reject absolute paths and parent traversal before extraction.
if tar "${archive_options[@]}" -tf "$archive" | awk '
  /^\// { bad=1 }
  /(^|\/)\.\.(\/|$)/ { bad=1 }
  END { exit bad ? 1 : 0 }
'; then
  :
else
  echo 'Persistent state archive contains unsafe paths.' >&2
  exit 1
fi

if (( $(id -u) == 0 )); then
  tar_xattr_args=(--acls --xattrs --xattrs-include='*' --numeric-owner)
else
  tar_xattr_args=(--xattrs --xattrs-include='user.*' --numeric-owner)
fi

if (( AUDIT_ONLY )); then
  # Never extract into the real home, execute snapshot contents, or publish files.
  audit_root="$work_dir/audit"
  mkdir -m 700 "$audit_root"
  if ! tar "${archive_options[@]}" -xpf "$archive" "${tar_xattr_args[@]}" -C "$audit_root" >/dev/null; then
    echo "Audit failed: isolated extraction failed." >&2; exit 1
  fi
  if ! tar "${archive_options[@]}" --compare -f "$archive" -C "$audit_root" >/dev/null 2>&1; then
    echo "Audit failed: extracted archive member differs." >&2; exit 1
  fi
  entries="$(tar "${archive_options[@]}" --quoting-style=escape -tf "$archive" | wc -l)"
  printf "PASS: isolated archive comparison; entries=%s; encrypted_bytes=%s; snapshot_commit=%s\n" "$entries" "$archive_bytes" "$snapshot_commit"
  exit 0
fi

mkdir -p "$PERSIST_ROOT"
tar "${archive_options[@]}" -xpf "$archive" "${tar_xattr_args[@]}" -C "$PERSIST_ROOT"
if [[ "${DEVBOX_VERIFY_RESTORE:-0}" == 1 ]]; then
  echo 'Verificando arquivos restaurados antes de iniciar Docker...'
  tar "${archive_options[@]}" --compare -f "$archive" -C "$PERSIST_ROOT"
  echo 'PASS: arquivos restaurados correspondem ao snapshot verificado.'
fi

if [[ "$PERSIST_ROOT" == "/home/runner" ]]; then
  chmod u+rwx /home/runner
  sys_state_dir="$PERSIST_ROOT/.devbox-system-state"

  if command -v sudo >/dev/null 2>&1; then
    if compgen -G "$sys_state_dir/apt-sources/*" >/dev/null 2>&1; then
      sudo mkdir -p /etc/apt/sources.list.d /etc/apt/keyrings /usr/share/keyrings
      if [[ -d "$sys_state_dir/apt-sources/usr-share-keyrings" ]]; then
        for key_file in "$sys_state_dir/apt-sources/usr-share-keyrings"/*; do
          [[ -f "$key_file" ]] || continue
          sudo cp -a "$key_file" "/usr/share/keyrings/$(basename "$key_file")"
        done
      fi
      for src_file in "$sys_state_dir/apt-sources"/*; do
        [[ -f "$src_file" ]] || continue
        base="$(basename "$src_file")"
        case "$base" in
          *.list|*.sources) ;;
          *) sudo cp -a "$src_file" "/etc/apt/keyrings/$base" ;;
        esac
      done
      for src_file in "$sys_state_dir/apt-sources"/*; do
        [[ -f "$src_file" ]] || continue
        base="$(basename "$src_file")"
        case "$base" in
          *.list|*.sources)
            if state_apt_source_keyrings_present "$src_file"; then
              sudo cp -a "$src_file" "/etc/apt/sources.list.d/$base"
            else
              echo "::warning::Skipping persisted APT source $base because its signing key is missing."
            fi
            ;;
        esac
      done
    fi

    if [[ -f "$sys_state_dir/apt-packages.txt" ]] && command -v apt-get >/dev/null 2>&1; then
      mapfile -t extra_pkgs < <(grep -E '^[a-z0-9][a-z0-9.+-]*[a-z0-9]$' "$sys_state_dir/apt-packages.txt" | sort -u || true)
      if (( ${#extra_pkgs[@]} > 0 )); then
        echo "Reinstalling ${#extra_pkgs[@]} persisted APT package(s)..."
        if sudo DEBIAN_FRONTEND=noninteractive apt-get update -qq \
          && sudo DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends --no-remove "${extra_pkgs[@]}"; then
          sudo rm -rf /var/lib/apt/lists/*
        else
          echo '::warning::Some persisted APT packages could not be reinstalled automatically.'
        fi
      fi
    fi

    if [[ -f "$sys_state_dir/active-services.txt" ]] && command -v systemctl >/dev/null 2>&1; then
      mapfile -t persisted_active_services < <(grep -E '^[A-Za-z0-9_.@:-]+\.service$' "$sys_state_dir/active-services.txt" | sort -u || true)
      for service_name in "${persisted_active_services[@]}"; do
        sudo systemctl stop "$service_name" 2>/dev/null || true
      done
    else
      persisted_active_services=()
    fi

    if [[ -f "$sys_state_dir/system-delta-v2.tar.zst" ]]; then
      echo "Restoring persisted system delta files..."
      bash "$SCRIPT_DIR/system-delta-state.sh" restore "$sys_state_dir"
    fi
    state_sanitize_apt_sources_dir /etc/apt/sources.list.d
  fi
fi

if [[ -f "$PERSIST_ROOT/.devbox-system-state/docker-engine/engine.tar" ||
      -f "$PERSIST_ROOT/.devbox-system-state/docker-engine/engine.tar.zst" ]]; then
  bash "$SCRIPT_DIR/docker-engine-state.sh" restore "$PERSIST_ROOT/.devbox-system-state/docker-engine"
elif [[ -e "$PERSIST_ROOT/.config/devbox/docker-projects.tsv" || -e "$PERSIST_ROOT/.devbox-docker-state" ]]; then
  # Backward compatibility for snapshots created before full-engine persistence.
  python3 "$SCRIPT_DIR/docker-project-state.py" restore "$PERSIST_ROOT"
fi

if [[ "$PERSIST_ROOT" == "/home/runner" ]] && (( ${#persisted_active_services[@]} > 0 )) && command -v systemctl >/dev/null 2>&1; then
  for service_name in "${persisted_active_services[@]}"; do
    sudo systemctl start "$service_name" 2>/dev/null || echo "::warning::Could not restart persisted service $service_name"
  done
fi

# Remove stale remote-IDE runtime locks while preserving the installed server, extensions and data.
rm -f "$PERSIST_ROOT/.antigravity-ide-server"/.*.pid "$PERSIST_ROOT/.antigravity-ide-server"/.*.token "$PERSIST_ROOT/.antigravity-ide-server"/.*.log "$PERSIST_ROOT/.antigravity-ide-server/.installation_lock" 2>/dev/null || true

if [[ -n "${base_commit_to_record:-}" ]]; then
  record_base_commit "$base_commit_to_record"
fi

echo 'Persistent machine state restored successfully.'
