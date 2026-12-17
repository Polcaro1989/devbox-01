#!/usr/bin/env bash
set -euo pipefail

STATE_BRANCH="${DEVBOX_STATE_BRANCH:-devbox-state}"
STATE_RELEASE_TAG="${DEVBOX_STATE_RELEASE_TAG:-devbox-state-latest}"
STATE_BACKEND="${DEVBOX_STATE_BACKEND:-auto}"
STATE_REPO="${DEVBOX_STATE_REPO:-}"
STATE_REMOTE_OVERRIDE="${DEVBOX_STATE_REMOTE_URL:-}"
STATE_TOKEN="${DEVBOX_STATE_TOKEN:-}"
STATE_PASSWORD="${DEVBOX_STATE_PASSWORD:-}"

state_require_env() {
  [[ -n "$STATE_PASSWORD" ]] || { echo 'DEVBOX_STATE_PASSWORD is required.' >&2; return 1; }

  if [[ -z "$STATE_REMOTE_OVERRIDE" ]]; then
    [[ -n "$STATE_REPO" ]] || { echo 'DEVBOX_STATE_REPO is required.' >&2; return 1; }
    [[ -n "$STATE_TOKEN" ]] || { echo 'DEVBOX_STATE_TOKEN is required.' >&2; return 1; }
  fi

  if [[ -n "${GITHUB_ACTIONS:-}" ]]; then
    [[ -z "$STATE_TOKEN" ]] || echo "::add-mask::$STATE_TOKEN"
    echo "::add-mask::$STATE_PASSWORD"
  fi
}

state_remote_url() {
  if [[ -n "$STATE_REMOTE_OVERRIDE" ]]; then
    printf '%s\n' "$STATE_REMOTE_OVERRIDE"
  else
    printf 'https://github.com/%s.git\n' "$STATE_REPO"
  fi
}

state_prepare_git_auth() {
  local dir="$1"
  export GIT_TERMINAL_PROMPT=0
  export GIT_CONFIG_GLOBAL=/dev/null

  if [[ -z "$STATE_TOKEN" ]]; then
    return 0
  fi

  local askpass="$dir/git-askpass.sh"
  cat > "$askpass" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
case "${1:-}" in
  *Username*) printf '%s\n' 'x-access-token' ;;
  *Password*) printf '%s\n' "${DEVBOX_STATE_TOKEN:?DEVBOX_STATE_TOKEN is required}" ;;
  *) printf '\n' ;;
esac
EOF
  chmod 700 "$askpass"
  export GIT_ASKPASS="$askpass"
}

state_require_commands() {
  local missing=0
  local command_name
  for command_name in git tar zstd gpg sha256sum split flock; do
    if ! command -v "$command_name" >/dev/null 2>&1; then
      echo "Missing required command: $command_name" >&2
      missing=1
    fi
  done
  (( missing == 0 ))
}

state_has_gh_api() {
  [[ -z "$STATE_REMOTE_OVERRIDE" && -n "$STATE_REPO" && -n "$STATE_TOKEN" ]] && command -v curl >/dev/null 2>&1 && command -v python3 >/dev/null 2>&1
}

state_probe_branch() {
  local repo_dir="$1"
  local output status

  set +e
  output="$(git -C "$repo_dir" ls-remote --exit-code --heads origin "refs/heads/$STATE_BRANCH" 2>&1)"
  status=$?
  set -e

  case "$status" in
    0) return 0 ;;
    2) return 2 ;;
    *)
      echo 'Unable to access the persistent state repository.' >&2
      [[ -z "$output" ]] || printf '%s\n' "$output" >&2
      return "$status"
      ;;
  esac
}

# Fetch the commit/tree and lazily retrieve only the digest blob. Servers that
# do not support filtering retain Git's ordinary fetch compatibility.
state_git_read_content_hash() {
  local repo_dir="$1" hash
  git -C "$repo_dir" fetch -q --no-tags --depth=1 --filter=blob:none origin "refs/heads/$STATE_BRANCH" || return
  # PR #11: the branch may contain encrypted chunks (legacy) OR a tiny
  # immutable Release pointer; never fetch the previous snapshot payload.
  hash="$(git -C "$repo_dir" show FETCH_HEAD:content.sha256 2>/dev/null | awk 'NR==1 {print $1}' || true)"
  if [[ -z "$hash" ]]; then
    hash="$(git -C "$repo_dir" show FETCH_HEAD:release-pointer.txt 2>/dev/null |
      awk -F= '$1=="content_sha256" && $2 ~ /^[0-9a-f]+$/ && length($2)==64 {print $2}' || true)"
  fi
  if [[ -n "$hash" && ! "$hash" =~ ^[0-9a-f]{64}$ ]]; then
    echo 'Invalid remote content digest.' >&2
    return 1
  fi
  printf '%s\n' "$hash"
}

state_release_helper() {
  local here
  here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  python3 "$here/release_store.py" "$1" "$STATE_RELEASE_TAG" "${2:-.}" "${3:-}" "${4:-}"
}

state_fetch_release_to_dir() {
  state_release_helper fetch "$1" "${2:-}"
}

state_release_exists() {
  state_release_helper exists
}

state_release_content_hash() {
  # Download only the ~84-byte SHA-256 manifest, not multi-GB Release parts.
  state_release_helper digest
}

state_publish_release_from_dir() {
  state_release_helper publish "$1"
}

# V3 incremental GitHub Release transport, isolated by per-branch release tag.
state_release_incremental_assets() {
  state_release_helper incremental-assets
}

state_publish_incremental_from_dir() {
  state_release_helper incremental-publish "$1"
}

state_fetch_incremental_to_dir() {
  state_release_helper incremental-fetch "$1" "$2"
}

state_release_incremental_digest() {
  state_release_helper incremental-digest . "$1"
}

# V4: new immutable Release per generation, with cross-generation encrypted
# block references. Unlimited releases avoid the GitHub 1000-assets/release cap.
state_release_rotating_index() {
  state_release_helper rotating-index . "$2" "$1"
}

state_publish_rotating_from_dir() {
  state_release_helper rotating-publish "$1" "$3" "$2"
}

state_fetch_rotating_to_dir() {
  state_release_helper rotating-fetch "$1" "$3" "$2"
}

state_release_rotating_digest() {
  state_release_helper rotating-digest . "$2" "$1"
}

state_write_passphrase_file() {
  local file="$1"
  umask 077
  printf '%s\n' "$STATE_PASSWORD" > "$file"
  chmod 600 "$file"
}

state_extract_apt_signed_by_paths() {
  local source_file="$1"
  [[ -f "$source_file" ]] || return 0
  case "$source_file" in
    *.sources)
      awk '
        /^[Ss][Ii][Gg][Nn][Ee][Dd]-[Bb][Yy][[:space:]]*:/ {
          in_sb = 1
          sub(/^[^:]*:[[:space:]]*/, "", $0)
          if ($0 ~ /^-----BEGIN/) { in_sb = 0; next }
          n = split($0, parts, /[[:space:],]+/)
          for (i = 1; i <= n; i++) if (parts[i] ~ /^\//) print parts[i]
          next
        }
        in_sb && /^[[:space:]]+/ {
          if ($0 ~ /-----BEGIN/) { in_sb = 0; next }
          n = split($0, parts, /[[:space:],]+/)
          for (i = 1; i <= n; i++) if (parts[i] ~ /^\//) print parts[i]
          next
        }
        { in_sb = 0 }
      ' "$source_file" | awk '!seen[$0]++'
      ;;
    *.list)
      awk '
        /^[[:space:]]*#/ || /^[[:space:]]*$/ { next }
        {
          line = $0
          while (match(line, /signed-by=[^[:space:]\]]+/)) {
            val = substr(line, RSTART + 10, RLENGTH - 10)
            n = split(val, parts, /,/)
            for (i = 1; i <= n; i++) if (parts[i] ~ /^\//) print parts[i]
            line = substr(line, RSTART + RLENGTH)
          }
        }
      ' "$source_file" | awk '!seen[$0]++'
      ;;
  esac
}

state_apt_source_keyrings_present() {
  local source_file="$1"
  local root_prefix="${2:-}"
  local kp
  while IFS= read -r kp; do
    [[ -n "$kp" ]] || continue
    [[ -s "${root_prefix}${kp}" ]] || return 1
  done < <(state_extract_apt_signed_by_paths "$source_file")
  return 0
}

state_sanitize_apt_sources_dir() {
  local sources_dir="${1:-/etc/apt/sources.list.d}"
  local root_prefix="${2:-}"
  [[ -d "$sources_dir" ]] || return 0
  local src_file base
  while IFS= read -r src_file; do
    [[ -f "$src_file" ]] || continue
    base="$(basename "$src_file")"
    [[ "$base" == "ubuntu.sources" ]] && continue
    if ! state_apt_source_keyrings_present "$src_file" "$root_prefix"; then
      if [[ -z "$root_prefix" && "$(id -u)" -ne 0 ]] && command -v sudo >/dev/null 2>&1; then
        sudo rm -f "$src_file"
      else
        rm -f "$src_file"
      fi
      echo "::warning::Removed persisted APT source $base because its signing key is missing."
    fi
  done < <(find "$sources_dir" -maxdepth 1 -type f \( -name '*.list' -o -name '*.sources' \) 2>/dev/null | sort)
}
