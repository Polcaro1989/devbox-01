#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=state-common.sh
source "$SCRIPT_DIR/state-common.sh"

PERSIST_ROOT="${PERSIST_ROOT:-/home/runner}"
persisted_active_services=()
AUDIT_ONLY=0
case "${1:-}" in
  "") ;;
  --audit) AUDIT_ONLY=1 ;;
  *) echo "Unknown restore option" >&2; exit 2 ;;
esac

state_require_env
state_require_commands

work_dir="$(mktemp -d /tmp/devbox-state-restore.XXXXXX)"
cleanup() {
  rm -rf "$work_dir"
}
trap cleanup EXIT

export GNUPGHOME="$work_dir/gnupg"
mkdir -m 700 "$GNUPGHOME"
state_prepare_git_auth "$work_dir"
remote_url="$(state_remote_url)"

payload_dir="$work_dir/payload"
mkdir -p "$payload_dir"
snapshot_commit="release:$STATE_RELEASE_TAG"

loaded_from_release=0
if [[ "$STATE_BACKEND" != "git" ]] && state_has_gh_api; then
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
fi

[[ -f "$payload_dir/manifest.sha256" && -f "$payload_dir/content.sha256" ]] || { echo 'Persistent state manifest is missing.' >&2; exit 1; }
compgen -G "$payload_dir/state.part-*" >/dev/null || { echo 'Persistent state chunks are missing.' >&2; exit 1; }

encrypted="$work_dir/snapshot.tar.zst.gpg"
archive="$work_dir/snapshot.tar.zst"
passfile="$work_dir/passphrase"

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

# Reject absolute paths and parent traversal before extraction.
if tar --zstd -tf "$archive" | awk '
  /^\// { bad=1 }
  /(^|\/)\.\.(\/|$)/ { bad=1 }
  END { exit bad ? 1 : 0 }
'; then
  :
else
  echo 'Persistent state archive contains unsafe paths.' >&2
  exit 1
fi

if (( AUDIT_ONLY )); then
  # Never extract into the real home, execute snapshot contents, or publish files.
  audit_root="$work_dir/audit"
  mkdir -m 700 "$audit_root"
  if ! tar --zstd -xpf "$archive" -C "$audit_root" >/dev/null 2>&1; then
    echo "Audit failed: isolated extraction failed." >&2; exit 1
  fi
  if ! tar --zstd --compare -f "$archive" -C "$audit_root" >/dev/null 2>&1; then
    echo "Audit failed: extracted archive member differs." >&2; exit 1
  fi
  entries="$(tar --zstd --quoting-style=escape -tf "$archive" | wc -l)"
  printf "PASS: isolated archive comparison; entries=%s; encrypted_bytes=%s; snapshot_commit=%s\n" "$entries" "$(( $(stat -c %s "$encrypted") ))" "$snapshot_commit"
  exit 0
fi

mkdir -p "$PERSIST_ROOT"
tar --zstd -xpf "$archive" -C "$PERSIST_ROOT"

if [[ "$PERSIST_ROOT" == "/home/runner" ]]; then
  chmod u+rwx /home/runner
  sys_state_dir="$PERSIST_ROOT/.devbox-system-state"

  if command -v sudo >/dev/null 2>&1; then
    if compgen -G "$sys_state_dir/apt-sources/*" >/dev/null 2>&1; then
      sudo mkdir -p /etc/apt/sources.list.d /etc/apt/keyrings
      for src_file in "$sys_state_dir/apt-sources"/*; do
        base="$(basename "$src_file")"
        case "$base" in
          *.list|*.sources) sudo cp -a "$src_file" "/etc/apt/sources.list.d/$base" ;;
          *) sudo cp -a "$src_file" "/etc/apt/keyrings/$base" ;;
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
  fi
fi

if [[ -f "$PERSIST_ROOT/.devbox-system-state/docker-engine/engine.tar.zst" ]]; then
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

echo 'Persistent machine state restored successfully.'
