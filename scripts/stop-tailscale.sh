#!/usr/bin/env bash
set -euo pipefail

DEVBOX_NAME="${DEVBOX_NAME:-devbox-01}"
DEVBOX_IDENTITY_ROOT="${DEVBOX_IDENTITY_ROOT:-$HOME/.devbox-identities/$DEVBOX_NAME}"
TAILSCALE_STATE_DIR="${DEVBOX_TAILSCALE_STATE_DIR:-$DEVBOX_IDENTITY_ROOT/tailscale}"
PID_FILE="${DEVBOX_TAILSCALE_PID_FILE:-/tmp/devbox-tailscaled.pid}"

if [[ ! "$DEVBOX_NAME" =~ ^[A-Za-z0-9][A-Za-z0-9-]{0,62}$ ]]; then
  echo "Invalid DEVBOX_NAME: $DEVBOX_NAME" >&2
  exit 2
fi

if [[ -f "$PID_FILE" ]]; then
  parent_pid="$(cat "$PID_FILE" 2>/dev/null || true)"
  if [[ "$parent_pid" =~ ^[0-9]+$ ]]; then
    sudo pkill -TERM -P "$parent_pid" 2>/dev/null || true
    kill "$parent_pid" 2>/dev/null || true
  fi
fi
sudo pkill -TERM -x tailscaled 2>/dev/null || true

for _ in $(seq 1 20); do
  if ! pgrep -x tailscaled >/dev/null 2>&1; then
    break
  fi
  sleep 0.25
done
if pgrep -x tailscaled >/dev/null 2>&1; then
  sudo pkill -KILL -x tailscaled 2>/dev/null || true
fi

# Preserve the node registration; shutdown must not invalidate the persistent identity.
if [[ -d "$TAILSCALE_STATE_DIR" ]]; then
  sudo chown -R "$(id -u):$(id -g)" "$TAILSCALE_STATE_DIR"
  chmod -R u+rwX,go-rwx "$TAILSCALE_STATE_DIR"
fi
rm -f "$PID_FILE"
sync

echo "Persistent Tailscale state quiesced for $DEVBOX_NAME."
