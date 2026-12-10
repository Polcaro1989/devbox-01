#!/usr/bin/env bash
set -Eeuo pipefail

[[ "$#" == 5 ]] || {
  echo 'Usage: archive-persistent-root.sh MODE SOURCE_ROOT EXCLUDES_FILE ARCHIVE ZSTD_LEVEL' >&2
  exit 2
}

mode="$1"
source_root="$2"
excludes_file="$3"
archive="$4"
zstd_level="$5"

[[ "$mode" == plain || "$mode" == zstd ]] || { echo 'Invalid archive mode' >&2; exit 2; }
[[ "$source_root" = /* && -d "$source_root" && ! -L "$source_root" ]] || { echo 'Unsafe source root' >&2; exit 2; }
[[ "$excludes_file" = /* && -f "$excludes_file" && ! -L "$excludes_file" ]] || { echo 'Unsafe excludes file' >&2; exit 2; }
[[ "$archive" = /* && ! -L "$archive" ]] || { echo 'Unsafe archive path' >&2; exit 2; }
[[ "$zstd_level" =~ ^[1-9]$ ]] || { echo 'Invalid zstd level' >&2; exit 2; }

archive_dir="$(dirname "$archive")"
[[ -d "$archive_dir" && ! -L "$archive_dir" ]] || { echo 'Unsafe archive directory' >&2; exit 2; }

tar_cmd=(tar --sort=name)
if [[ "$mode" == plain ]]; then
  tar_cmd+=(-cpf "$archive")
else
  command -v zstd >/dev/null || { echo 'zstd is required' >&2; exit 2; }
  tar_cmd+=(-I "zstd -T0 -$zstd_level" -cpf "$archive")
fi
tar_cmd+=(--anchored --exclude-from="$excludes_file" -C "$source_root" .)

if [[ "${DEVBOX_ARCHIVE_PRIVILEGED_READ:-0}" == 1 ]]; then
  command -v sudo >/dev/null || { echo 'sudo is required for privileged persistent-state capture' >&2; exit 2; }
  sudo -n "${tar_cmd[@]}"
  sudo -n chown -- "$(id -u):$(id -g)" "$archive"
else
  "${tar_cmd[@]}"
fi

chmod 600 "$archive"
[[ -s "$archive" ]] || { echo 'Persistent-state archive is empty' >&2; exit 1; }
