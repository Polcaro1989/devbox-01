#!/usr/bin/env bash
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
d="$(mktemp -d)"
trap 'rm -rf "$d"' EXIT
mkdir -p "$d/bin"
cat > "$d/bin/curl" <<'MOCK'
#!/usr/bin/env bash
printf '%s\n' "$@" > "$CURL_ARGS_FILE"
MOCK
chmod +x "$d/bin/curl"
export PATH="$d/bin:$PATH"
export CURL_ARGS_FILE="$d/curl.args"
export DEVBOX_SESSION_END_REASON_FILE="$d/reason"
export GITHUB_REPOSITORY='Polcaro1989/devbox-01'
export GITHUB_REF_NAME='main'
export GITHUB_TOKEN='test-token'
export GITHUB_RUN_ID='41000'
export DEVBOX_NAME='devbox-01'
export DEVBOX_STATE_BRANCH='container_wordpress_2027'
script="$root/scripts/restart-actions-server.sh"

printf 'manual\n' > "$DEVBOX_SESSION_END_REASON_FILE"
bash "$script" > "$d/manual.log"
test ! -e "$CURL_ARGS_FILE"
grep -Fq 'Automatic restart skipped' "$d/manual.log"

printf 'signal\n' > "$DEVBOX_SESSION_END_REASON_FILE"
bash "$script" > "$d/signal.log"
test ! -e "$CURL_ARGS_FILE"

printf 'deadline\n' > "$DEVBOX_SESSION_END_REASON_FILE"
bash "$script" > "$d/deadline.log"
test -s "$CURL_ARGS_FILE"
grep -Fq 'https://api.github.com/repos/Polcaro1989/devbox-01/actions/workflows/actions-desktop.yml/dispatches' "$CURL_ARGS_FILE"
grep -Fq 'Authorization: Bearer test-token' "$CURL_ARGS_FILE"
grep -Fq '{"ref":"main","inputs":{"devbox_name":"devbox-01","state_branch":"container_wordpress_2027","handoff_from_run_id":"41000"}}' "$CURL_ARGS_FILE"
grep -Fq 'Automatic restart requested' "$d/deadline.log"

echo 'PASS: automatic restart dispatches only after planned deadline and preserves devbox identity plus handoff'
