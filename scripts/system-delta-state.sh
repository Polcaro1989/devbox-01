#!/usr/bin/env bash
set -euo pipefail

mode="${1:?save or restore required}"
state_dir="${2:?state directory required}"
machine_root="${DEVBOX_MACHINE_ROOT:-/}"
marker="${DEVBOX_SYSTEM_BASELINE_MARKER:-${DEVBOX_BOOT_MARKER_FILE:-/tmp/devbox-boot.marker}}"
archive="$state_dir/system-delta-v2.tar.zst"

root_path() {
  local rel="${1#/}"
  if [[ "$machine_root" == "/" ]]; then
    printf '/%s\n' "$rel"
  else
    printf '%s/%s\n' "${machine_root%/}" "$rel"
  fi
}

run_root() {
  if [[ "$machine_root" == "/" && "$(id -u)" -ne 0 ]]; then
    sudo "$@"
  else
    "$@"
  fi
}

is_excluded() {
  case "$1" in
    etc/resolv.conf|etc/hosts|etc/hostname|etc/mtab|etc/fstab|etc/machine-id|etc/credstore*) return 0 ;;
    etc/sudoers*|etc/shadow*|etc/gshadow*|etc/passwd*|etc/group*) return 0 ;;
    etc/ssh/ssh_host_*|etc/ca-certificates*|etc/ssl/certs*) return 0 ;;
    usr/local/lib/android|usr/local/lib/android/*|usr/local/.ghcup|usr/local/.ghcup/*) return 0 ;;
    opt/hostedtoolcache|opt/hostedtoolcache/*|opt/runner-cache|opt/runner-cache/*|opt/actionarchivecache|opt/actionarchivecache/*|opt/pipelinesagent-cache|opt/pipelinesagent-cache/*|opt/ghc|opt/ghc/*) return 0 ;;
    var/lib/docker|var/lib/docker/*|var/lib/containerd|var/lib/containerd/*|var/lib/apt|var/lib/apt/*|var/lib/dpkg|var/lib/dpkg/*) return 0 ;;
  esac
  return 1
}

archive_is_safe() {
  local file="$1"
  tar --zstd -tf "$file" | awk '
    /^\// { bad=1 }
    /(^|\/)\.\.(\/|$)/ { bad=1 }
    END { exit bad ? 1 : 0 }
  '
}

copy_relative_item() {
  local rel="$1" stage="$2"
  run_root bash -c '
    set -e
    cd "$1"
    cp -a --parents -- "$2" "$3"
  ' _ "$machine_root" "$rel" "$stage"
}

scan_changed_files() {
  local rel_root="$1"
  local root_dir
  root_dir="$(root_path "$rel_root")"
  [[ -d "$root_dir" ]] || return 0

  case "$rel_root" in
    opt)
      run_root find "$root_dir" \
        \( -path "$root_dir/hostedtoolcache" -o \
           -path "$root_dir/runner-cache" -o \
           -path "$root_dir/actionarchivecache" -o \
           -path "$root_dir/pipelinesagent-cache" -o \
           -path "$root_dir/ghc" \) -prune -o \
        \( -type f -o -type l \) -cnewer "$marker" -print0
      ;;
    usr/local)
      run_root find "$root_dir" \
        \( -path "$root_dir/lib/android" -o \
           -path "$root_dir/.ghcup" \) -prune -o \
        \( -type f -o -type l \) -cnewer "$marker" -print0
      ;;
    var/lib)
      run_root find "$root_dir" \
        \( -path "$root_dir/docker" -o \
           -path "$root_dir/containerd" -o \
           -path "$root_dir/apt" -o \
           -path "$root_dir/dpkg" \) -prune -o \
        \( -type f -o -type l \) -cnewer "$marker" -print0
      ;;
    *)
      run_root find "$root_dir" \
        \( -type f -o -type l \) -cnewer "$marker" -print0
      ;;
  esac
}

save_delta() {
  [[ -e "$marker" ]] || {
    echo "System baseline marker is missing: $marker" >&2
    exit 1
  }

  mkdir -p "$state_dir"

  local tmp stage item rel live captured=0 removed=0
  tmp="$(mktemp -d /tmp/devbox-system-save.XXXXXX)"
  stage="$tmp/stage"
  mkdir -p "$stage"
  trap 'run_root rm -rf -- "$tmp"' RETURN

  if [[ -f "$archive" ]]; then
    archive_is_safe "$archive" || {
      echo 'System delta archive contains unsafe paths.' >&2
      exit 1
    }
    run_root tar --zstd --acls --xattrs --numeric-owner -xpf "$archive" -C "$stage"
  fi

  # Remove persisted custom files that were deleted during this session.
  while IFS= read -r -d '' item; do
    rel="${item#${stage%/}/}"
    live="$(root_path "$rel")"
    if ! run_root test -e "$live" && ! run_root test -L "$live"; then
      run_root rm -f "$item"
      removed=$((removed + 1))
    fi
  done < <(run_root find "$stage" \( -type f -o -type l \) -print0 2>/dev/null || true)

  local rel_root
  for rel_root in usr/local opt etc root srv var/local var/spool/cron var/lib; do
    while IFS= read -r -d '' item; do
      if [[ "$machine_root" == "/" ]]; then
        rel="${item#/}"
      else
        rel="${item#${machine_root%/}/}"
      fi
      is_excluded "$rel" && continue
      run_root rm -rf "$stage/$rel"
      copy_relative_item "$rel" "$stage"
      captured=$((captured + 1))
    done < <(scan_changed_files "$rel_root")
  done

  run_root find "$stage" -depth -type d -empty -delete 2>/dev/null || true

  local first tmp_archive bytes
  first="$(run_root find "$stage" -mindepth 1 \( -type f -o -type l \) -print -quit 2>/dev/null || true)"
  if [[ -z "$first" ]]; then
    rm -f "$archive"
    echo "PASS: system delta empty; captured=$captured removed=$removed"
    return 0
  fi

  tmp_archive="$archive.tmp"
  rm -f "$tmp_archive"
  run_root tar --zstd --acls --xattrs --numeric-owner -cpf "$tmp_archive" -C "$stage" .
  run_root chown "$(id -u):$(id -g)" "$tmp_archive" 2>/dev/null || true
  mv -f "$tmp_archive" "$archive"

  bytes="$(stat -c '%s' "$archive")"
  echo "PASS: system delta saved; captured=$captured removed=$removed bytes=$bytes"
}

restore_delta() {
  mkdir -p "$state_dir"
  [[ -f "$archive" ]] || {
    echo 'No persisted system delta to restore.'
    return 0
  }

  archive_is_safe "$archive" || {
    echo 'System delta archive contains unsafe paths.' >&2
    exit 1
  }

  run_root tar --zstd --acls --xattrs --numeric-owner -xpf "$archive" -C "$machine_root"
  echo 'PASS: persisted system delta restored'
}

case "$mode" in
  save) save_delta ;;
  restore) restore_delta ;;
  *) echo 'Usage: system-delta-state.sh save|restore STATE_DIR' >&2; exit 2 ;;
esac
