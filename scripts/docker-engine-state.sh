#!/usr/bin/env bash
set -euo pipefail

mode="${1:?save or restore required}"
state_dir="${2:?state directory required}"
machine_root="${DEVBOX_MACHINE_ROOT:-/}"
service_control="${DEVBOX_DOCKER_SERVICE_CONTROL:-1}"
stop_timeout="${DEVBOX_DOCKER_STOP_TIMEOUT:-120}"
final_save="${DEVBOX_FINAL_SAVE:-0}"
docker_zstd_level="${DEVBOX_DOCKER_ZSTD_LEVEL:-1}"
[[ "$docker_zstd_level" =~ ^[1-9]$ ]] || {
  echo 'DEVBOX_DOCKER_ZSTD_LEVEL must be between 1 and 9.' >&2
  exit 2
}
[[ "$final_save" == 0 || "$final_save" == 1 ]] || { echo 'Invalid DEVBOX_FINAL_SAVE' >&2; exit 2; }

run_root() {
  if [[ "$machine_root" == "/" && "$(id -u)" -ne 0 ]]; then
    sudo "$@"
  else
    "$@"
  fi
}

service_is_active() {
  local unit="$1"
  if [[ "$service_control" == "1" ]] && command -v systemctl >/dev/null 2>&1; then
    systemctl is-active --quiet "$unit"
  else
    return 1
  fi
}

wait_for_docker() {
  [[ "$service_control" == "1" ]] || return 0
  local i
  for i in $(seq 1 60); do
    docker info >/dev/null 2>&1 && return 0
    sleep 1
  done
  echo 'Docker daemon did not become ready.' >&2
  return 1
}

stop_engine() {
  [[ "$service_control" == "1" ]] || return 0
  command -v systemctl >/dev/null 2>&1 || return 0
  run_root systemctl stop docker.service docker.socket 2>/dev/null || true
  run_root systemctl stop containerd.service 2>/dev/null || true
  local unit
  for unit in docker.service docker.socket containerd.service; do
    if service_is_active "$unit"; then
      echo "Cannot capture Docker state while $unit is active." >&2
      return 1
    fi
  done
}

start_engine() {
  local docker_active="$1" containerd_active="$2"
  [[ "$service_control" == "1" ]] || return 0
  command -v systemctl >/dev/null 2>&1 || return 0
  if [[ "$containerd_active" == "1" || "$docker_active" == "1" ]]; then
    run_root systemctl start containerd.service 2>/dev/null || true
  fi
  if [[ "$docker_active" == "1" ]]; then
    run_root systemctl start docker.service
    wait_for_docker
  fi
}

is_docker_missing_object_error() {
  local err="$1"
  [[ -n "$err" ]] && printf '%s\n' "$err" | grep -Eqi 'no such (object|container)'
}

is_only_docker_missing_object_errors() {
  local err="$1" line saw_line=0
  while IFS= read -r line; do
    [[ -n "${line//[[:space:]]/}" ]] || continue
    saw_line=1
    if ! printf '%s\n' "$line" | grep -Eqi 'no such (object|container)'; then
      return 1
    fi
  done <<< "$err"
  (( saw_line == 1 ))
}

restart_previously_running() {
  local file="$1" name err_file start_err
  [[ "$service_control" == "1" && -s "$file" ]] || return 0
  err_file="$(mktemp /tmp/devbox-docker-start-err.XXXXXX)"
  while IFS= read -r name; do
    [[ -n "$name" ]] || continue
    if ! docker start "$name" >/dev/null 2>"$err_file"; then
      start_err="$(cat "$err_file" 2>/dev/null || true)"
      if is_docker_missing_object_error "$start_err"; then
        echo "::warning::Skipping missing Docker container '$name' during restore." >&2
        continue
      fi
      rm -f "$err_file"
      [[ -n "$start_err" ]] && printf '%s\n' "$start_err" >&2
      return 1
    fi
  done < "$file"
  rm -f "$err_file"
}

relative_paths=(
  "var/lib/docker"
  "var/lib/containerd"
  "etc/docker"
  "etc/containerd"
)
# Preserve unchanged Docker bytes across generations. Compressing an entire
# multi-GB engine tar before chunking changes downstream compressed bytes even
# after one tiny database edit, defeating content-addressed deduplication.
engine_archive_name=engine.tar.zst
tar_write_args=(-I "zstd -T0 -$docker_zstd_level")
if [[ "${DEVBOX_INCREMENTAL_BACKEND:-0}" == 1 ]]; then
  engine_archive_name=engine.tar
  tar_write_args=(--sort=name --format=posix --sparse --sparse-version=0.0 --pax-option=exthdr.name=%d/PaxHeaders/%f,delete=atime,delete=ctime)
fi


case "$mode" in
  hot-save)
    # COW snapshots keep arbitrary Docker/Compose workloads available while
    # capturing an immutable crash-consistent filesystem view.
    [[ "$final_save" == 0 ]] || {
      echo 'Hot Docker checkpoints are only permitted before final shutdown.' >&2; exit 2;
    }
    script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    cow_script="${DEVBOX_COW_SCRIPT:-$script_dir/docker-cow-state.sh}"
    [[ -f "$cow_script" ]] || { echo 'Docker COW snapshot helper missing.' >&2; exit 1; }
    mkdir -p "$state_dir"
    docker_active=0
    containerd_active=0
    service_is_active docker.service && docker_active=1 || true
    service_is_active containerd.service && containerd_active=1 || true
    [[ "$docker_active" == 1 ]] || {
      echo 'Docker daemon must be running during a hot checkpoint.' >&2; exit 1;
    }
    docker info >/dev/null
    docker ps --format '{{.Names}}' | LC_ALL=C sort > "$state_dir/running-containers.txt"
    : > "$state_dir/forced-containers.txt"
    printf 'docker_active=%s\ncontainerd_active=%s\n' "$docker_active" "$containerd_active" > "$state_dir/services.env"
    view="$(bash "$cow_script" begin)"
    [[ -d "$view" && "$view" == /tmp/* ]] || {
      echo 'Invalid hot snapshot view returned by COW helper.' >&2; exit 1;
    }
    hot_cleanup() {
      bash "$cow_script" end "$view" || echo '::warning::Could not fully clean hot COW snapshot view.' >&2
    }
    trap hot_cleanup EXIT
    present=()
    for rel in "${relative_paths[@]}"; do
      [[ -e "$view/$rel" ]] && present+=("$rel")
    done
    [[ "${#present[@]}" -gt 0 ]] || {
      echo 'Empty Docker COW snapshot is invalid.' >&2; exit 1;
    }
    tmp="$state_dir/$engine_archive_name.tmp"
    archive="$state_dir/$engine_archive_name"
    rm -f "$tmp"
    started=$SECONDS
    run_root tar "${tar_write_args[@]}" --acls --xattrs --numeric-owner -cpf "$tmp" -C "$view" "${present[@]}"
    run_root chown "$(id -u):$(id -g)" "$tmp" 2>/dev/null || true
    mv "$tmp" "$archive"
    (cd "$state_dir" && sha256sum "$engine_archive_name" > engine.sha256)
    if [[ "$engine_archive_name" == engine.tar ]]; then
      rm -f "$state_dir/engine.tar.zst"
    else
      rm -f "$state_dir/engine.tar"
    fi
    touch -h -d '@1700000000' "$state_dir/running-containers.txt" "$state_dir/forced-containers.txt" "$state_dir/services.env" "$state_dir/engine.sha256" "$archive" "$state_dir" 2>/dev/null || true
    docker info >/dev/null
    echo "METRIC: live Docker COW compression seconds=$((SECONDS - started))"
    echo 'PASS: Docker COW checkpoint published locally with running services uninterrupted.'
    ;;
  save)
    mkdir -p "$state_dir"
    docker_active=0
    containerd_active=0
    service_is_active docker.service && docker_active=1 || true
    service_is_active containerd.service && containerd_active=1 || true

    running_file="$state_dir/running-containers.txt"
    forced_file="$state_dir/forced-containers.txt"
    docker_err_file="$(mktemp /tmp/devbox-docker-save-err.XXXXXX)"
    : > "$running_file"
    : > "$forced_file"
    # A failed final checkpoint must restore service availability rather than
    # leave the machine down without a committed recovery point.
    snapshot_committed=0
    cleanup_save() {
      rm -f "$docker_err_file"
      if [[ "$final_save" == 0 || "$snapshot_committed" != 1 ]]; then
        start_engine "$docker_active" "$containerd_active" >/dev/null 2>&1 || true
        restart_previously_running "$running_file" >/dev/null 2>&1 || true
      fi
    }
    trap cleanup_save EXIT
    if [[ "$docker_active" == "1" ]] && command -v docker >/dev/null 2>&1; then
      mapfile -t ps_names < <(docker ps --format '{{.Names}}' | LC_ALL=C sort)
      mapfile -t running_ids < <(docker ps -q)
      declare -A container_names=()
      declare -A excluded_names=()
      stop_ids=()

      write_running_containers_file() {
        local target_file="$1"
        shift
        local cname_entry
        : > "$target_file"
        for cname_entry in "$@"; do
          [[ -n "$cname_entry" ]] || continue
          [[ -n "${excluded_names[$cname_entry]:-}" ]] && continue
          printf '%s\n' "$cname_entry" >> "$target_file"
        done
      }

      if (( ${#running_ids[@]} > 0 )); then
        for id in "${running_ids[@]}"; do
          [[ -n "$id" ]] || continue
          if ! raw_name="$(docker inspect --format '{{.Name}}' "$id" 2>"$docker_err_file")"; then
            inspect_err="$(cat "$docker_err_file" 2>/dev/null || true)"
            if is_docker_missing_object_error "$inspect_err"; then
              echo "::warning::Docker container $id vanished before stop; skipping." >&2
              continue
            fi
            [[ -n "$inspect_err" ]] && printf '%s\n' "$inspect_err" >&2
            exit 1
          fi
          cname="${raw_name#/}"
          if ! auto_remove="$(docker inspect --format '{{.HostConfig.AutoRemove}}' "$id" 2>"$docker_err_file")"; then
            inspect_err="$(cat "$docker_err_file" 2>/dev/null || true)"
            if is_docker_missing_object_error "$inspect_err"; then
              [[ -n "$cname" ]] && excluded_names["$cname"]=1
              echo "::warning::Docker container $id vanished before stop; skipping." >&2
              continue
            fi
            [[ -n "$inspect_err" ]] && printf '%s\n' "$inspect_err" >&2
            exit 1
          fi
          if [[ "$auto_remove" == "true" && -n "$cname" ]]; then
            excluded_names["$cname"]=1
          fi
          container_names["$id"]="$cname"
          stop_ids+=("$id")
        done
      fi

      if (( ${#ps_names[@]} > 0 )); then
        write_running_containers_file "$running_file" "${ps_names[@]}"
      fi

      if (( ${#stop_ids[@]} > 0 )); then
        if ! docker stop --time "$stop_timeout" "${stop_ids[@]}" >/dev/null 2>"$docker_err_file"; then
          stop_err="$(cat "$docker_err_file" 2>/dev/null || true)"
          if is_only_docker_missing_object_errors "$stop_err"; then
            echo '::warning::One or more ephemeral Docker containers exited before docker stop completed.' >&2
          else
            [[ -n "$stop_err" ]] && printf '%s\n' "$stop_err" >&2
            exit 1
          fi
        fi
        for id in "${stop_ids[@]}"; do
          if code="$(docker inspect --format '{{.State.ExitCode}}' "$id" 2>"$docker_err_file")"; then
            if [[ "$code" == "137" ]]; then
              forced_name="$(docker inspect --format '{{.Name}}' "$id" 2>/dev/null | sed 's#^/##' || true)"
              [[ -n "$forced_name" ]] || forced_name="${container_names[$id]:-$id}"
              printf '%s\n' "$forced_name" >> "$forced_file"
            fi
          else
            inspect_err="$(cat "$docker_err_file" 2>/dev/null || true)"
            if is_docker_missing_object_error "$inspect_err"; then
              if [[ -n "${container_names[$id]:-}" ]]; then
                excluded_names["${container_names[$id]}"]=1
              fi
              echo "::warning::Skipping ExitCode check for Docker container $id removed after stop (ephemeral/--rm)." >&2
              continue
            fi
            [[ -n "$inspect_err" ]] && printf '%s\n' "$inspect_err" >&2
            exit 1
          fi
        done
        if (( ${#ps_names[@]} > 0 )); then
          write_running_containers_file "$running_file" "${ps_names[@]}"
        fi
        if [[ -s "$forced_file" ]]; then
          echo '::error::Forced Docker termination is not an application-consistent checkpoint. Refusing publication.' >&2
          sed 's/^/::error::  - /' "$forced_file" >&2
          exit 1
        fi
      fi
    fi

    stop_engine

    present=()
    for rel in "${relative_paths[@]}"; do
      [[ -e "$machine_root/$rel" ]] && present+=("$rel")
    done

    printf 'docker_active=%s\ncontainerd_active=%s\n' "$docker_active" "$containerd_active" > "$state_dir/services.env"

    tmp="$state_dir/$engine_archive_name.tmp"
    archive="$state_dir/$engine_archive_name"
    rm -f "$tmp"
    engine_archive_started=$SECONDS
    if (( ${#present[@]} > 0 )); then
      run_root tar "${tar_write_args[@]}" --acls --xattrs --numeric-owner -cpf "$tmp" -C "$machine_root" "${present[@]}"
    else
      tar "${tar_write_args[@]}" -cpf "$tmp" --files-from /dev/null
    fi
    echo "METRIC: Docker archive format=$engine_archive_name seconds=$((SECONDS - engine_archive_started))"
    run_root chown "$(id -u):$(id -g)" "$tmp" 2>/dev/null || true
    mv "$tmp" "$archive"
    (cd "$state_dir" && sha256sum "$engine_archive_name" > engine.sha256)
    if [[ "$engine_archive_name" == engine.tar ]]; then
      rm -f "$state_dir/engine.tar.zst"
    else
      rm -f "$state_dir/engine.tar"
    fi
    touch -h -d '@1700000000' "$state_dir/running-containers.txt" "$state_dir/forced-containers.txt" "$state_dir/services.env" "$state_dir/engine.sha256" "$archive" "$state_dir" 2>/dev/null || true

    # The terminating runner never needs to serve traffic again. Restarting
    # Docker here can fail on a port binding and prevent the outer Git publish.
    if [[ "$final_save" == 0 ]]; then
      start_engine "$docker_active" "$containerd_active"
      restart_previously_running "$running_file"
    else
      echo 'Final Docker checkpoint: engine remains stopped until runner teardown.'
    fi
    snapshot_committed=1
    rm -f "$docker_err_file"
    trap - EXIT
    echo 'PASS: Docker/containerd engine state saved'
    ;;
  restore)
    [[ -f "$state_dir/engine.sha256" ]] || {
      echo 'Docker engine snapshot manifest is missing.' >&2
      exit 1
    }
    read -r engine_digest engine_filename < "$state_dir/engine.sha256"
    case "$engine_filename" in
      engine.tar) engine_read_options=() ;;
      engine.tar.zst) engine_read_options=(--zstd) ;;
      *) echo 'Invalid Docker engine archive reference.' >&2; exit 1 ;;
    esac
    [[ -f "$state_dir/$engine_filename" && ! -L "$state_dir/$engine_filename" ]] || {
      echo 'Docker engine snapshot is missing.' >&2; exit 1
    }
    (cd "$state_dir" && sha256sum -c engine.sha256)

    docker_active=0
    containerd_active=0
    if [[ -f "$state_dir/services.env" ]]; then
      while IFS='=' read -r key value; do
        case "$key" in
          docker_active) [[ "$value" =~ ^[01]$ ]] && docker_active="$value" ;;
          containerd_active) [[ "$value" =~ ^[01]$ ]] && containerd_active="$value" ;;
        esac
      done < "$state_dir/services.env"
    fi

    # Consume and validate the complete archive listing before stopping services
    # or deleting paths. A short-circuit grep on the tar stream can cause
    # SIGPIPE under pipefail and silently leave stale runner data in place.
    listing="$(mktemp /tmp/devbox-docker-listing.XXXXXX)"
    trap 'rm -f "$listing"' EXIT
    tar "${engine_read_options[@]}" -tf "$state_dir/$engine_filename" > "$listing"

    stop_engine
    cleanup_restore() {
      rm -f "$listing"
      start_engine "$docker_active" "$containerd_active" >/dev/null 2>&1 || true
    }
    trap cleanup_restore EXIT

    for rel in "${relative_paths[@]}"; do
      if grep -Eq "^(\\./)?${rel}(/|$)" "$listing"; then
        if mountpoint -q "$machine_root/$rel"; then
          # Retain Btrfs bind mounts during restore; only clear their contents.
          run_root find "$machine_root/$rel" -mindepth 1 -maxdepth 1 -exec rm -rf -- {} +
        else
          run_root rm -rf -- "$machine_root/$rel"
        fi
      fi
    done
    rm -f "$listing"
    run_root tar "${engine_read_options[@]}" --acls --xattrs --xattrs-include='*' --numeric-owner -xpf "$state_dir/$engine_filename" -C "$machine_root"

    start_engine "$docker_active" "$containerd_active"
    restart_previously_running "$state_dir/running-containers.txt"
    trap - EXIT
    echo 'PASS: Docker/containerd engine state restored'
    ;;
  *)
    echo 'Usage: docker-engine-state.sh save|restore STATE_DIR' >&2
    exit 2
    ;;
esac
