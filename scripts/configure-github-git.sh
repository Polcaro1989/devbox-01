#!/usr/bin/env bash
set -euo pipefail

: "${DEVBOX_GIT_TOKEN:?DEVBOX_GIT_TOKEN is required}"

if [[ -n "${GITHUB_ACTIONS:-}" ]]; then
  echo "::add-mask::$DEVBOX_GIT_TOKEN"
fi

git config --global user.name 'Polcaro1989'
git config --global user.email 'fullstack695@gmail.com'
git config --global init.defaultBranch main

# Users can keep typing GitHub SSH-style clone URLs. Git transparently rewrites
# them to HTTPS, where a scoped credential helper supplies the ephemeral token.
git config --global --unset-all url."git@github.com:".insteadOf 2>/dev/null || true
git config --global --unset-all url."https://github.com/".insteadOf 2>/dev/null || true
git config --global --add url."https://github.com/".insteadOf 'git@github.com:'
git config --global --add url."https://github.com/".insteadOf 'ssh://git@github.com/'

TOKEN_FILE="/tmp/devbox-github-token-$(id -u)"
umask 077
printf '%s' "$DEVBOX_GIT_TOKEN" > "$TOKEN_FILE"
chmod 0600 "$TOKEN_FILE"

HELPER_DIR="$HOME/.local/bin"
HELPER="$HELPER_DIR/devbox-github-credential"
mkdir -p "$HELPER_DIR"
chmod 0700 "$HELPER_DIR" 2>/dev/null || true
cat > "$HELPER" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
[[ "${1:-}" == 'get' ]] || exit 0
protocol=''
host=''
while IFS='=' read -r key value; do
  case "$key" in
    protocol) protocol="$value" ;;
    host) host="$value" ;;
  esac
done
[[ "$protocol" == 'https' && "$host" == 'github.com' ]] || exit 0
token_file="/tmp/devbox-github-token-$(id -u)"
[[ -r "$token_file" ]] || exit 1
printf 'username=x-access-token\n'
printf 'password=%s\n' "$(cat "$token_file")"
EOF
chmod 0700 "$HELPER"

git config --global --unset-all credential.https://github.com.helper 2>/dev/null || true
git config --global credential.https://github.com.username 'x-access-token'
git config --global credential.https://github.com.helper "$HELPER"

test "$(git config --global user.name)" = 'Polcaro1989'
test "$(git config --global user.email)" = 'fullstack695@gmail.com'
test "$(git config --global init.defaultBranch)" = 'main'