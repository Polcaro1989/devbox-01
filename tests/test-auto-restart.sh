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
grep -Fq '{"ref":"main","inputs":{"devbox_name":"devbox-01","state_branch":"container_wordpress_2027","session_seconds":"19800","test_cycle":"0","qa_fixture":false}}' "$CURL_ARGS_FILE"
grep -Fq 'Automatic restart requested' "$d/deadline.log"

export DEVBOX_SESSION_SECONDS=5 DEVBOX_TEST_CYCLE=0 DEVBOX_QA_FIXTURE=1
rm -f "$CURL_ARGS_FILE"
bash "$script" > "$d/smoke-first.log"
grep -Fq '"session_seconds":"5","test_cycle":"1","qa_fixture":true' "$CURL_ARGS_FILE"
export DEVBOX_TEST_CYCLE=1
rm -f "$CURL_ARGS_FILE"
bash "$script" > "$d/smoke-second.log"
test ! -e "$CURL_ARGS_FILE"
grep -Fq 'avoiding restart loop' "$d/smoke-second.log"
echo 'PASS: five-second smoke restarts once only'
echo 'PASS: automatic restart dispatches only after planned deadline and preserves devbox inputs'
