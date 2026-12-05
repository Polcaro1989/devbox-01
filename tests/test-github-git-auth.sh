#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$ROOT/scripts/configure-github-git.sh"
TMP="$(mktemp -d)"
TOKEN_FILE="/tmp/devbox-github-token-$(id -u)"
trap 'rm -rf "$TMP"; rm -f "$TOKEN_FILE"' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }

[[ -x "$SCRIPT" ]] || fail 'configure-github-git.sh must exist and be executable'
export HOME="$TMP/home"
mkdir -p "$HOME"
export DEVBOX_GIT_TOKEN='test-only-github-token'

bash "$SCRIPT"

[[ "$(git config --global user.name)" == 'Polcaro1989' ]] || fail 'Git user.name not configured'
[[ "$(git config --global user.email)" == 'fullstack695@gmail.com' ]] || fail 'Git user.email not configured'
[[ "$(git config --global init.defaultBranch)" == 'main' ]] || fail 'Git default branch not configured'

rewrites="$(git config --global --get-all url.https://github.com/.insteadof || true)"
grep -Fxq 'git@github.com:' <<<"$rewrites" || fail 'SSH-style GitHub URL is not rewritten to authenticated HTTPS'
grep -Fxq 'ssh://git@github.com/' <<<"$rewrites" || fail 'ssh:// GitHub URL is not rewritten to authenticated HTTPS'

if grep -Fq "$DEVBOX_GIT_TOKEN" "$HOME/.gitconfig"; then
  fail 'Git token must never be stored in .gitconfig'
fi
[[ -f "$TOKEN_FILE" ]] || fail 'ephemeral GitHub token file missing'
if [[ "$(uname -s)" == Linux* ]]; then
  [[ "$(stat -c '%a' "$TOKEN_FILE")" == '600' ]] || fail 'ephemeral token file must be mode 600'
fi

helper="$(git config --global --get credential.https://github.com.helper || true)"
[[ -n "$helper" && -x "$helper" ]] || fail 'GitHub credential helper missing'
credential="$(printf 'protocol=https\nhost=github.com\n\n' | "$helper" get)"
grep -Fxq 'username=x-access-token' <<<"$credential" || fail 'credential helper username missing'
grep -Fxq 'password=test-only-github-token' <<<"$credential" || fail 'credential helper token missing'
other="$(printf 'protocol=https\nhost=example.com\n\n' | "$helper" get)"
[[ -z "$other" ]] || fail 'credential helper must not disclose GitHub token to other hosts'

echo 'PASS: automatic GitHub clone authentication contract satisfied'