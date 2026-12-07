#!/usr/bin/env bash
set -euo pipefail

mode="${1:-}"
DEVBOX_NAME="${DEVBOX_NAME:-devbox-01}"
DEVBOX_IDENTITY_ROOT="${DEVBOX_IDENTITY_ROOT:-$HOME/.devbox-identities/$DEVBOX_NAME}"
DEVBOX_SSH_ETC_DIR="${DEVBOX_SSH_ETC_DIR:-/etc/ssh}"
SSH_IDENTITY_DIR="$DEVBOX_IDENTITY_ROOT/ssh"

if [[ ! "$DEVBOX_NAME" =~ ^[A-Za-z0-9][A-Za-z0-9-]{0,62}$ ]]; then
  echo "Invalid DEVBOX_NAME: $DEVBOX_NAME" >&2
  exit 2
fi

mkdir -p "$DEVBOX_IDENTITY_ROOT" "$SSH_IDENTITY_DIR"
chmod 0700 "$DEVBOX_IDENTITY_ROOT" "$SSH_IDENTITY_DIR"

copy_to_ssh_etc() {
  local src="$1" dest="$2" mode_bits="$3"
  if [[ "$DEVBOX_SSH_ETC_DIR" == "/etc/ssh" && "$(id -u)" -ne 0 ]]; then
    sudo install -m "$mode_bits" "$src" "$dest"
  else
    install -m "$mode_bits" "$src" "$dest"
  fi
}

copy_from_ssh_etc() {
  local src="$1" dest="$2" mode_bits="$3"
  if [[ "$DEVBOX_SSH_ETC_DIR" == "/etc/ssh" && "$(id -u)" -ne 0 ]]; then
    sudo install -m "$mode_bits" "$src" "$dest"
    sudo chown "$(id -u):$(id -g)" "$dest"
  else
    install -m "$mode_bits" "$src" "$dest"
  fi
}

case "$mode" in
  restore-ssh)
    mkdir -p "$DEVBOX_SSH_ETC_DIR"
    restored=0
    shopt -s nullglob
    for private_key in "$SSH_IDENTITY_DIR"/ssh_host_*_key; do
      base="${private_key##*/}"
      public_key="$private_key.pub"
      [[ -f "$public_key" ]] || {
        echo "Persistent SSH host key is missing its public key: $public_key" >&2
        exit 1
      }
      copy_to_ssh_etc "$private_key" "$DEVBOX_SSH_ETC_DIR/$base" 0600
      copy_to_ssh_etc "$public_key" "$DEVBOX_SSH_ETC_DIR/$base.pub" 0644
      restored=$((restored + 1))
    done
    shopt -u nullglob
    if (( restored == 0 )); then
      echo "No persisted SSH host identity yet for $DEVBOX_NAME; first boot will create one."
    else
      echo "Restored $restored persistent SSH host key(s) for $DEVBOX_NAME."
    fi
    ;;
  capture-ssh)
    captured=0
    shopt -s nullglob
    for private_key in "$DEVBOX_SSH_ETC_DIR"/ssh_host_*_key; do
      base="${private_key##*/}"
      public_key="$private_key.pub"
      [[ -f "$public_key" ]] || {
        echo "SSH host key is missing its public key: $public_key" >&2
        exit 1
      }
      copy_from_ssh_etc "$private_key" "$SSH_IDENTITY_DIR/$base" 0600
      copy_from_ssh_etc "$public_key" "$SSH_IDENTITY_DIR/$base.pub" 0644
      captured=$((captured + 1))
    done
    shopt -u nullglob
    (( captured > 0 )) || {
      echo "No SSH host keys found in $DEVBOX_SSH_ETC_DIR" >&2
      exit 1
    }
    echo "Captured $captured persistent SSH host key(s) for $DEVBOX_NAME."
    ;;
  *)
    echo "Usage: $0 restore-ssh|capture-ssh" >&2
    exit 2
    ;;
esac
