#!/usr/bin/env bash
set -euo pipefail

CONTROL_DIR="${DEVBOX_SESSION_CONTROL_DIR:-/tmp}"
RUN_ID="${GITHUB_RUN_ID:-local}"
REASON_FILE="${DEVBOX_SESSION_END_REASON_FILE:-$CONTROL_DIR/devbox-session-end-reason-$RUN_ID}"
reason="$(cat "$REASON_FILE" 2>/dev/null || true)"
if [[ "$reason" != "deadline" ]]; then
  echo "Automatic restart skipped: session ended with reason '${reason:-unknown}'."
  exit 0
fi

session_seconds="${DEVBOX_SESSION_SECONDS:-19800}"
test_cycle="${DEVBOX_TEST_CYCLE:-0}"
qa_fixture="${DEVBOX_QA_FIXTURE:-0}"
[[ "$qa_fixture" == 0 || "$qa_fixture" == 1 ]] || { echo 'Invalid QA fixture toggle' >&2; exit 2; }
[[ "$session_seconds" =~ ^[1-9][0-9]{0,6}$ && "$test_cycle" =~ ^[0-9]$ ]] || {
  echo 'Invalid session or short smoke cycle counter.' >&2; exit 2;
}
if (( session_seconds < 60 && test_cycle >= 1 )); then
  echo 'PASS: one automatic five-second smoke restart completed; avoiding restart loop.'
  exit 0
fi
next_test_cycle=0
if (( session_seconds < 60 )); then next_test_cycle=1; fi

: "${GITHUB_TOKEN:?GITHUB_TOKEN is required for automatic restart}"
: "${GITHUB_REPOSITORY:?GITHUB_REPOSITORY is required for automatic restart}"
: "${GITHUB_REF_NAME:?GITHUB_REF_NAME is required for automatic restart}"
: "${DEVBOX_NAME:?DEVBOX_NAME is required for automatic restart}"
: "${DEVBOX_STATE_BRANCH:?DEVBOX_STATE_BRANCH is required for automatic restart}"

if [[ ! "$DEVBOX_NAME" =~ ^[A-Za-z0-9][A-Za-z0-9-]{0,62}$ ]]; then
  echo "Invalid DEVBOX_NAME: $DEVBOX_NAME" >&2
  exit 2
fi
git check-ref-format --branch "$DEVBOX_STATE_BRANCH" >/dev/null

api_url="${GITHUB_API_URL:-https://api.github.com}"
workflow_file="${DEVBOX_WORKFLOW_FILE:-actions-desktop.yml}"
payload="$(
  python3 - "$GITHUB_REF_NAME" "$DEVBOX_NAME" "$DEVBOX_STATE_BRANCH" "$session_seconds" "$next_test_cycle" "$qa_fixture" <<'PY'
import json
import sys
ref, devbox_name, state_branch, session_seconds, test_cycle, qa_fixture = sys.argv[1:7]
print(json.dumps({
    "ref": ref,
    "inputs": {
        "devbox_name": devbox_name,
        "state_branch": state_branch,
        "session_seconds": session_seconds,
        "test_cycle": test_cycle,
        "qa_fixture": qa_fixture == "1",
    },
}, separators=(",", ":")))
PY
)"

curl --fail-with-body --silent --show-error --location \
  --request POST \
  --header 'Accept: application/vnd.github+json' \
  --header "Authorization: Bearer ${GITHUB_TOKEN}" \
  --header 'X-GitHub-Api-Version: 2026-03-10' \
  "${api_url}/repos/${GITHUB_REPOSITORY}/actions/workflows/${workflow_file}/dispatches" \
  --data "$payload" >/dev/null

echo "Automatic restart requested for ${DEVBOX_REPOSITORY:-$GITHUB_REPOSITORY}@${GITHUB_REF_NAME} as $DEVBOX_NAME using state branch $DEVBOX_STATE_BRANCH."
