#!/usr/bin/env bash
set -euo pipefail

: "${TAILSCALE_AUTHKEY:?TAILSCALE_AUTHKEY is required}"

DEVBOX_NAME="${DEVBOX_NAME:-devbox-01}"
DEVBOX_IDENTITY_ROOT="${DEVBOX_IDENTITY_ROOT:-$HOME/.devbox-identities/$DEVBOX_NAME}"
TAILSCALE_STATE_DIR="${DEVBOX_TAILSCALE_STATE_DIR:-$DEVBOX_IDENTITY_ROOT/tailscale}"
TAILSCALE_VERSION="${TAILSCALE_VERSION:-1.104.5}"
PID_FILE="${DEVBOX_TAILSCALE_PID_FILE:-/tmp/devbox-tailscaled.pid}"
LOG_FILE="${DEVBOX_TAILSCALE_LOG_FILE:-$HOME/tailscaled.log}"
EXPECTED_IP_FILE="$TAILSCALE_STATE_DIR/expected-ipv4"

if [[ ! "$DEVBOX_NAME" =~ ^[A-Za-z0-9][A-Za-z0-9-]{0,62}$ ]]; then
  echo "Invalid DEVBOX_NAME: $DEVBOX_NAME" >&2
  exit 2
fi

install_tailscale_static() {
  local arch archive_dir tmp tarball checksum_url expected actual
  case "$(uname -m)" in
    x86_64|amd64) arch=amd64 ;;
    aarch64|arm64) arch=arm64 ;;
    armv7l|armv7) arch=arm ;;
    *) echo "Unsupported architecture for Tailscale static binary: $(uname -m)" >&2; exit 1 ;;
  esac

  tmp="$(mktemp -d /tmp/devbox-tailscale-install.XXXXXX)"
  trap 'rm -rf "$tmp"' RETURN
  tarball="$tmp/tailscale.tgz"
  checksum_url="https://pkgs.tailscale.com/stable/tailscale_${TAILSCALE_VERSION}_${arch}.tgz.sha256"

  curl --fail --silent --show-error --location     "https://pkgs.tailscale.com/stable/tailscale_${TAILSCALE_VERSION}_${arch}.tgz"     --output "$tarball"
  expected="$(curl --fail --silent --show-error --location "$checksum_url" | awk 'NR==1 {print $1}')"
  actual="$(sha256sum "$tarball" | awk '{print $1}')"
  [[ -n "$expected" && "$actual" == "$expected" ]] || {
    echo "Tailscale archive checksum mismatch." >&2
    exit 1
  }

  tar -xzf "$tarball" -C "$tmp"
  archive_dir="$(find "$tmp" -maxdepth 1 -type d -name 'tailscale_*' -print -quit)"
  [[ -n "$archive_dir" && -x "$archive_dir/tailscale" && -x "$archive_dir/tailscaled" ]] || {
    echo "Tailscale static archive did not contain expected binaries." >&2
    exit 1
  }

  sudo install -m 0755 "$archive_dir/tailscale" /usr/local/bin/tailscale
  sudo install -m 0755 "$archive_dir/tailscaled" /usr/local/bin/tailscaled
}

if ! command -v tailscale >/dev/null 2>&1 || ! command -v tailscaled >/dev/null 2>&1; then
  echo "Installing official Tailscale static binaries v$TAILSCALE_VERSION..."
  install_tailscale_static
fi

mkdir -p "$DEVBOX_IDENTITY_ROOT" "$TAILSCALE_STATE_DIR"
chmod 0700 "$DEVBOX_IDENTITY_ROOT" "$TAILSCALE_STATE_DIR"

# Prevent a distro-managed daemon from racing with the dedicated persistent instance.
sudo systemctl stop tailscaled.service tailscaled.socket 2>/dev/null || true
sudo pkill -TERM -x tailscaled 2>/dev/null || true
sleep 1

sudo -E tailscaled --statedir="$TAILSCALE_STATE_DIR" >"$LOG_FILE" 2>&1 &
daemon_parent=$!
printf '%s\n' "$daemon_parent" > "$PID_FILE"

ready=0
for _ in $(seq 1 40); do
  if tailscale status --json >/dev/null 2>&1; then
    ready=1
    break
  fi
  sleep 0.5
done
(( ready == 1 )) || {
  echo "tailscaled did not become ready." >&2
  tail -n 120 "$LOG_FILE" >&2 || true
  exit 1
}

registration_repaired=0

read -r backend_state self_online < <(
  tailscale status --json 2>/dev/null | python3 -c '
import json, sys
data = json.load(sys.stdin)
self_node = data.get("Self") or {}
print(data.get("BackendState", ""), str(bool(self_node.get("Online", False))).lower())
' 2>/dev/null || printf ' unknown false\n'
)

if [[ "$backend_state" == "Running" && "$self_online" == "true" ]]; then
  sudo tailscale set --hostname="$DEVBOX_NAME" --accept-routes=true
else
  echo "Persisted Tailscale state is not online in the control plane; repairing registration."
  sudo tailscale up \
    --force-reauth \
    --auth-key="$TAILSCALE_AUTHKEY" \
    --hostname="$DEVBOX_NAME" \
    --accept-routes
  registration_repaired=1
fi

TAILSCALE_IP="$(tailscale ip -4 | head -n1)"
[[ "$TAILSCALE_IP" =~ ^100\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "Tailscale did not provide a valid private IPv4 address." >&2
  exit 1
}
if [[ -n "${GITHUB_ACTIONS:-}" ]]; then
  echo "::add-mask::$TAILSCALE_IP"
fi

if [[ -f "$EXPECTED_IP_FILE" ]]; then
  previous_ip="$(tr -d '[:space:]' < "$EXPECTED_IP_FILE")"
  if [[ -n "${GITHUB_ACTIONS:-}" && -n "$previous_ip" ]]; then
    echo "::add-mask::$previous_ip"
  fi
  if [[ -n "$previous_ip" && "$previous_ip" != "$TAILSCALE_IP" ]]; then
    if (( registration_repaired == 1 )); then
      echo "Persistent Tailscale registration was repaired; accepting control-plane IPv4 rotation."
    elif [[ "${DEVBOX_ALLOW_TAILSCALE_IP_CHANGE:-0}" == "1" ]]; then
      echo "Explicitly accepting Tailscale IPv4 rotation."
    else
      echo "Persistent Tailscale identity changed IP unexpectedly without re-registration." >&2
      exit 1
    fi
  fi
fi
printf '%s\n' "$TAILSCALE_IP" > "$EXPECTED_IP_FILE"

if [[ -n "${GITHUB_ENV:-}" ]]; then
  printf 'TAILSCALE_IP=%s\n' "$TAILSCALE_IP" >> "$GITHUB_ENV"
fi

echo "Persistent Tailscale identity ready: $DEVBOX_NAME (private IP masked)"
