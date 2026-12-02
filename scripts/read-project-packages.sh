#!/usr/bin/env bash
set -euo pipefail
[[ $# -eq 1 && -f "$1" ]] || { echo 'Expected one package manifest' >&2; exit 2; }
declare -A seen=()
packages=()
while IFS= read -r line || [[ -n "$line" ]]; do
  [[ -z "$line" || "$line" == \#* ]] && continue
  # Reject options, paths, version selectors and APT remove/install suffixes.
  [[ "$line" =~ ^[a-z0-9][a-z0-9.+-]*[a-z0-9]$ ]] || { echo 'Invalid package manifest entry' >&2; exit 2; }
  [[ ! ${seen[$line]+exists} ]] || { echo 'Duplicate package manifest entry' >&2; exit 2; }
  seen[$line]=1
  packages+=("$line")
done < "$1"
(( ${#packages[@]} > 0 )) || { echo 'Empty package manifest' >&2; exit 2; }
printf '%s\n' "${packages[@]}"
