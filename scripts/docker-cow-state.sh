#!/usr/bin/env bash
# Optional copy-on-write Docker filesystem for non-disruptive interim checkpoints.
# Every snapshot is crash-consistent; application-level backup hooks remain
# necessary for databases that require coordinated transactional snapshots.
set -Eeuo pipefail

COW_ROOT="${DEVBOX_COW_ROOT:-/mnt/devbox-cow}"
COW_IMAGE="${DEVBOX_COW_IMAGE:-/tmp/devbox-cow.img}"
COW_SIZE_GB="${DEVBOX_COW_SIZE_GB:-40}"

run_root() {
  if (( EUID == 0 )); then "$@"; else sudo "$@"; fi
}

require_ready() {
  [[ -f "$COW_ROOT/.devbox-cow-ready" ]] || {
    echo 'Copy-on-write Docker store has not been initialized.' >&2; exit 1;
  }
  for path in /var/lib/docker /var/lib/containerd; do
    mountpoint -q "$path" && [[ "$(findmnt -n -o FSTYPE --target "$path")" == btrfs ]] || {
      echo "Copy-on-write Docker path is not mounted on Btrfs: $path" >&2; exit 1;
    }
  done
}

prepare() {
  [[ "$COW_ROOT" == /mnt/* && "$COW_ROOT" != /mnt ]] || {
    echo 'Unsafe copy-on-write mount root.' >&2; exit 2;
  }
  [[ "$COW_SIZE_GB" =~ ^[0-9]+$ ]] && ((COW_SIZE_GB >= 16 && COW_SIZE_GB <= 100)) || {
    echo 'Invalid Btrfs disk capacity.' >&2; exit 2;
  }
  for cmd in btrfs mkfs.btrfs rsync mount mountpoint findmnt; do
    command -v "$cmd" >/dev/null || { echo "Missing $cmd" >&2; exit 1; }
  done
  if mountpoint -q "$COW_ROOT"; then
    require_ready
    echo 'PASS: Docker copy-on-write store already initialized.'
    return 0
  fi
  [[ ! -e "$COW_IMAGE" ]] || { echo 'Refusing to replace existing COW image.' >&2; exit 1; }
  [[ -z "$(docker ps -aq)" ]] || {
    echo 'Refusing to relocate a host Docker daemon with existing containers.' >&2; exit 1;
  }
  [[ "$(docker info --format '{{.DockerRootDir}}')" == /var/lib/docker ]] || {
    echo 'Docker data-root differs from expected default.' >&2; exit 1;
  }

  run_root systemctl stop docker.service docker.socket containerd.service
  run_root mkdir -p "$COW_ROOT"
  run_root truncate -s "${COW_SIZE_GB}G" "$COW_IMAGE"
  run_root mkfs.btrfs -f -q "$COW_IMAGE"
  run_root mount -o loop "$COW_IMAGE" "$COW_ROOT"
  run_root btrfs subvolume create "$COW_ROOT/docker" >/dev/null
  run_root btrfs subvolume create "$COW_ROOT/containerd" >/dev/null
  run_root mkdir -p "$COW_ROOT/snapshots"
  run_root mkdir -p /var/lib/docker /var/lib/containerd
  run_root rsync -aHAX --numeric-ids /var/lib/docker/ "$COW_ROOT/docker/"
  run_root rsync -aHAX --numeric-ids /var/lib/containerd/ "$COW_ROOT/containerd/"
  run_root mount --bind "$COW_ROOT/docker" /var/lib/docker
  run_root mount --bind "$COW_ROOT/containerd" /var/lib/containerd
  run_root touch "$COW_ROOT/.devbox-cow-ready"
  run_root systemctl start containerd.service docker.service
  require_ready
  docker info >/dev/null
  echo 'PASS: Docker and containerd backing stores are on snapshot-capable Btrfs subvolumes.'
}

view_id() {
  local view="$1"
  [[ "$view" =~ ^/tmp/devbox-cow-view\.[A-Za-z0-9]+$ ]] && [[ ! -L "$view" ]] || {
    echo 'Unsafe Docker snapshot view.' >&2; exit 2;
  }
  printf '%s' "${view##*.}"
}

end_view() {
  local view="$1" id
  id="$(view_id "$view")"
  [[ -f "$view/.devbox-view-id" ]] || { echo 'Missing trusted COW view marker.' >&2; exit 1; }
  [[ "$(cat "$view/.devbox-view-id")" == "$id" ]] || {
    echo 'Docker snapshot view identity mismatch.' >&2; exit 1;
  }
  for sub in docker containerd; do
    local bindpath="$view/var/lib/$sub" snap="$COW_ROOT/snapshots/$sub-$id"
    if mountpoint -q "$bindpath"; then run_root umount "$bindpath"; fi
    if [[ -d "$snap" ]]; then run_root btrfs subvolume delete "$snap" >/dev/null; fi
  done
  run_root rm -rf -- "$view"
}

begin_view() {
  require_ready
  local view id
  view="$(mktemp -d /tmp/devbox-cow-view.XXXXXX)"
  id="$(view_id "$view")"
  printf '%s\n' "$id" > "$view/.devbox-view-id"
  run_root mkdir -p "$view/var/lib/docker" "$view/var/lib/containerd" "$view/etc"
  # Snapshot creation is copy-on-write. Docker services are never stopped,
  # paused or restarted during normal checkpoints.
  if ! run_root btrfs subvolume snapshot -r "$COW_ROOT/docker" "$COW_ROOT/snapshots/docker-$id" >/dev/null; then
    end_view "$view"; exit 1
  fi
  if ! run_root btrfs subvolume snapshot -r "$COW_ROOT/containerd" "$COW_ROOT/snapshots/containerd-$id" >/dev/null; then
    end_view "$view"; exit 1
  fi
  if ! run_root mount --bind "$COW_ROOT/snapshots/docker-$id" "$view/var/lib/docker"; then
    end_view "$view"; exit 1
  fi
  if ! run_root mount --bind "$COW_ROOT/snapshots/containerd-$id" "$view/var/lib/containerd"; then
    end_view "$view"; exit 1
  fi
  for path in docker containerd; do
    if [[ -d "/etc/$path" ]]; then
      run_root cp -a "/etc/$path" "$view/etc/$path"
    fi
  done
  docker info >/dev/null || { end_view "$view"; echo 'Docker unavailable after hot snapshot.' >&2; exit 1; }
  printf '%s\n' "$view"
}

case "${1:-}" in
  prepare) prepare ;;
  begin) begin_view ;;
  end) [[ $# -eq 2 ]] || exit 2; end_view "$2" ;;
  *) echo 'Usage: docker-cow-state.sh prepare|begin|end [view]' >&2; exit 2 ;;
esac
