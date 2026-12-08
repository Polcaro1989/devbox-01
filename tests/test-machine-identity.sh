#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

IDENTITY=scripts/machine-identity.sh
TAILSCALE_CONNECT=scripts/connect-tailscale.sh
TAILSCALE_STOP=scripts/stop-tailscale.sh
WORKFLOW=.github/workflows/actions-desktop.yml
RESTART=scripts/restart-actions-server.sh

for file in "$IDENTITY" "$TAILSCALE_CONNECT" "$TAILSCALE_STOP"; do
  [[ -f "$file" ]] || fail "missing persistent identity component: $file"
done

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
etc_ssh="$tmp/etc-ssh"
identity_1="$tmp/identities/devbox-01"
identity_2="$tmp/identities/devbox-02"
mkdir -p "$etc_ssh"

# First boot: generate a server host key, capture it, then simulate a brand-new runner.
ssh-keygen -q -t ed25519 -N '' -C 'devbox-01-fixture' -f "$etc_ssh/ssh_host_ed25519_key"
DEVBOX_NAME=devbox-01 DEVBOX_IDENTITY_ROOT="$identity_1" DEVBOX_SSH_ETC_DIR="$etc_ssh" bash "$IDENTITY" capture-ssh
first_fp="$(ssh-keygen -lf "$identity_1/ssh/ssh_host_ed25519_key.pub" | awk '{print $2}')"

rm -rf "$etc_ssh"
mkdir -p "$etc_ssh"
DEVBOX_NAME=devbox-01 DEVBOX_IDENTITY_ROOT="$identity_1" DEVBOX_SSH_ETC_DIR="$etc_ssh" bash "$IDENTITY" restore-ssh
restored_fp="$(ssh-keygen -lf "$etc_ssh/ssh_host_ed25519_key.pub" | awk '{print $2}')"
[[ "$first_fp" == "$restored_fp" ]] || fail 'SSH host fingerprint changed after simulated runner recreation'

# A second logical devbox must not inherit devbox-01's identity.
rm -rf "$etc_ssh"
mkdir -p "$etc_ssh"
ssh-keygen -q -t ed25519 -N '' -C 'devbox-02-fixture' -f "$etc_ssh/ssh_host_ed25519_key"
DEVBOX_NAME=devbox-02 DEVBOX_IDENTITY_ROOT="$identity_2" DEVBOX_SSH_ETC_DIR="$etc_ssh" bash "$IDENTITY" capture-ssh
second_fp="$(ssh-keygen -lf "$identity_2/ssh/ssh_host_ed25519_key.pub" | awk '{print $2}')"
[[ "$first_fp" != "$second_fp" ]] || fail 'different devbox names unexpectedly share an SSH host identity'

if DEVBOX_NAME='../escape' DEVBOX_IDENTITY_ROOT="$tmp/bad" DEVBOX_SSH_ETC_DIR="$etc_ssh" bash "$IDENTITY" capture-ssh >/dev/null 2>&1; then
  fail 'invalid devbox name was accepted'
fi

grep -Fq -- '--statedir="$TAILSCALE_STATE_DIR"' "$TAILSCALE_CONNECT" || fail 'Tailscale must use a persistent state directory'
grep -Fq -- '--hostname="$DEVBOX_NAME"' "$TAILSCALE_CONNECT" || fail 'Tailscale hostname must be driven by DEVBOX_NAME'
grep -Fq -- 'tailscale ip -4' "$TAILSCALE_CONNECT" || fail 'Tailscale connector must verify the assigned IPv4 address'
grep -Fq -- 'Self' "$TAILSCALE_CONNECT" || fail 'Tailscale connector must inspect self status'
grep -Fq -- 'Online' "$TAILSCALE_CONNECT" || fail 'Tailscale connector must require the node to be online in the control plane'
grep -Fq -- '--force-reauth' "$TAILSCALE_CONNECT" || fail 'Tailscale connector must repair a stale persisted registration'
grep -Fq -- 'DEVBOX_ALLOW_TAILSCALE_IP_CHANGE' "$TAILSCALE_CONNECT" || fail 'Tailscale connector must retain explicit IP migration override'
grep -Fq -- 'registration_repaired=0' "$TAILSCALE_CONNECT" || fail 'Tailscale connector must track whether registration repair occurred'
grep -Fq -- 'registration_repaired=1' "$TAILSCALE_CONNECT" || fail 'Tailscale connector must mark successful forced re-registration'
grep -Fq -- 'accepting control-plane IPv4 rotation' "$TAILSCALE_CONNECT" || fail 'Tailscale repair must accept IP rotation after legitimate re-registration'
grep -Fq -- 'without re-registration' "$TAILSCALE_CONNECT" || fail 'Tailscale connector must still reject unexpected IP rotation outside repair'
if grep -Fq -- '--state=mem:' "$TAILSCALE_CONNECT"; then
  fail 'persistent devbox identity must never use in-memory Tailscale state'
fi
if grep -Fq -- 'tailscale logout' "$TAILSCALE_STOP"; then
  fail 'graceful shutdown must preserve Tailscale node registration'
fi

grep -Fq -- 'devbox_name:' "$WORKFLOW" || fail 'workflow_dispatch must expose devbox_name'
grep -Fq -- 'state_branch:' "$WORKFLOW" || fail 'workflow_dispatch must expose state_branch'
grep -Fq -- 'DEVBOX_NAME:' "$WORKFLOW" || fail 'workflow must export DEVBOX_NAME'
grep -Fq -- 'DEVBOX_IDENTITY_ROOT:' "$WORKFLOW" || fail 'workflow must export DEVBOX_IDENTITY_ROOT'
grep -Fq -- 'bash scripts/connect-tailscale.sh' "$WORKFLOW" || fail 'workflow must use persistent Tailscale connector'
grep -Fq -- 'bash scripts/stop-tailscale.sh' "$WORKFLOW" || fail 'workflow must quiesce Tailscale before snapshot save'
if grep -Fq -- 'uses: tailscale/github-action@' "$WORKFLOW"; then
  fail 'GitHub Tailscale action logs out during post-job cleanup and cannot own persistent node identity'
fi

stop_line="$(grep -nF 'bash scripts/stop-tailscale.sh' "$WORKFLOW" | head -n1 | cut -d: -f1)"
save_line="$(grep -nF 'bash scripts/save-git-state.sh' "$WORKFLOW" | head -n1 | cut -d: -f1)"
[[ -n "$stop_line" && -n "$save_line" ]] && (( stop_line < save_line )) || fail 'Tailscale must be quiesced before persistent snapshot save'

grep -Fq -- '"devbox_name"' "$RESTART" || fail 'automatic restart must carry devbox_name forward'
grep -Fq -- '"state_branch"' "$RESTART" || fail 'automatic restart must carry state_branch forward'

echo 'PASS: persistent SSH/Tailscale machine identity and multi-devbox isolation contract satisfied'
