#!/usr/bin/env bash
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
script="$root/scripts/system-delta-state.sh"

grep -Fq 'trap '\''run_root rm -rf -- "$tmp"'\'' RETURN' "$script" || {
  echo 'Privileged staging cleanup regression detected' >&2
  exit 1
}
d="$(mktemp -d)"
trap 'rm -rf "$d"' EXIT

assert_absent() {
  local pattern="$1" file="$2"
  if grep -Fq "$pattern" "$file"; then
    echo "Unexpected archive entry: $pattern" >&2
    exit 1
  fi
}

machine="$d/machine"
state="$d/state"
mkdir -p "$machine/usr/local/share" "$machine/etc" "$machine/opt/runner-cache" "$state"

printf 'base-original\n' > "$machine/usr/local/share/base.txt"
printf 'unchanged\n' > "$machine/etc/unchanged.conf"
printf 'runner-cache\n' > "$machine/opt/runner-cache/base.bin"

marker="$d/baseline.marker"
touch "$marker"
sleep 1

printf 'base-modified\n' > "$machine/usr/local/share/base.txt"
printf 'custom\n' > "$machine/etc/custom.conf"
printf 'ignore-session-change\n' > "$machine/opt/runner-cache/session.bin"
printf 'dynamic-hosts\n' > "$machine/etc/hosts"
printf 'sensitive-shadow\n' > "$machine/etc/shadow"

DEVBOX_MACHINE_ROOT="$machine" DEVBOX_SYSTEM_BASELINE_MARKER="$marker" bash "$script" save "$state"

test -f "$state/system-delta-v2.tar.zst"
list1="$d/list1"
tar --zstd -tf "$state/system-delta-v2.tar.zst" > "$list1"
grep -Fq './usr/local/share/base.txt' "$list1"
grep -Fq './etc/custom.conf' "$list1"
assert_absent './etc/unchanged.conf' "$list1"
assert_absent 'opt/runner-cache' "$list1"
assert_absent './etc/hosts' "$list1"
assert_absent './etc/shadow' "$list1"

marker2="$d/baseline2.marker"
touch "$marker2"
sleep 1
rm -f "$machine/etc/custom.conf"
mkdir -p "$machine/srv"
printf 'second-session\n' > "$machine/srv/second.txt"

DEVBOX_MACHINE_ROOT="$machine" DEVBOX_SYSTEM_BASELINE_MARKER="$marker2" bash "$script" save "$state"

list2="$d/list2"
tar --zstd -tf "$state/system-delta-v2.tar.zst" > "$list2"
grep -Fq './usr/local/share/base.txt' "$list2"
grep -Fq './srv/second.txt' "$list2"
assert_absent './etc/custom.conf' "$list2"

restore_root="$d/restore"
mkdir -p "$restore_root"
DEVBOX_MACHINE_ROOT="$restore_root" bash "$script" restore "$state"

test "$(cat "$restore_root/usr/local/share/base.txt")" = 'base-modified'
test "$(cat "$restore_root/srv/second.txt")" = 'second-session'
test ! -e "$restore_root/etc/custom.conf"

if DEVBOX_MACHINE_ROOT="$machine" DEVBOX_SYSTEM_BASELINE_MARKER="$d/missing" bash "$script" save "$d/missing-state"; then
  echo 'Missing baseline marker was accepted' >&2
  exit 1
fi

echo 'PASS: system delta captures only cumulative session changes'
