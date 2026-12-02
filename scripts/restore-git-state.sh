#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=state-common.sh
source "$SCRIPT_DIR/state-common.sh"

PERSIST_ROOT="${PERSIST_ROOT:-/home/runner}"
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
    echo 'No persistent state branch found; starting with a fresh user state.'
    exit 0
  fi
  exit "$status"
fi

git -C "$repo_dir" fetch -q --depth=1 origin "refs/heads/$STATE_BRANCH"
git -C "$repo_dir" checkout -q --detach FETCH_HEAD

[[ -f "$repo_dir/manifest.sha256" && -f "$repo_dir/content.sha256" ]] || { echo 'Persistent state manifest is missing.' >&2; exit 1; }
compgen -G "$repo_dir/state.part-*" >/dev/null || { echo 'Persistent state chunks are missing.' >&2; exit 1; }

encrypted="$work_dir/snapshot.tar.zst.gpg"
archive="$work_dir/snapshot.tar.zst"
passfile="$work_dir/passphrase"

cat "$repo_dir"/state.part-* > "$encrypted"
verify_digest() {
  local manifest="$1" file="$2" expected name actual
  read -r expected name < "$manifest"
  [[ "$expected" =~ ^[0-9a-f]{64}$ && "$name" == "${file##*/}" ]] || return 1
  actual="$(sha256sum "$file")"
  [[ "${actual%% *}" == "$expected" ]]
}
verify_digest "$repo_dir/manifest.sha256" "$encrypted" || { echo "Encrypted archive SHA-256 verification failed." >&2; exit 1; }
echo "PASS: encrypted archive SHA-256 verified"

state_write_passphrase_file "$passfile"
gpg --batch --yes --pinentry-mode loopback \
  --passphrase-file "$passfile" \
  --output "$archive" \
  --decrypt "$encrypted" >/dev/null 2>&1
verify_digest "$repo_dir/content.sha256" "$archive" || { echo "Decrypted archive SHA-256 verification failed." >&2; exit 1; }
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
  printf "PASS: isolated archive comparison; entries=%s; encrypted_bytes=%s; snapshot_commit=%s\n" "$entries" "$(stat -c %s "$encrypted")" "$(git -C "$repo_dir" rev-parse HEAD)"
  exit 0
fi

mkdir -p "$PERSIST_ROOT"
tar --zstd -xpf "$archive" -C "$PERSIST_ROOT"

if [[ "$PERSIST_ROOT" == "/home/runner" ]]; then
  chmod u+rwx /home/runner
  apt_manifest="$PERSIST_ROOT/.devbox-system-state/apt-packages.txt"
  if [[ -f "$apt_manifest" ]] && command -v apt-get >/dev/null 2>&1; then
    mapfile -t extra_pkgs < <(grep -E '^[a-z0-9][a-z0-9.+-]*[a-z0-9]$' "$apt_manifest" | sort -u || true)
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
fi

echo 'Persistent Git-backed user state restored successfully.'
