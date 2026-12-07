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
  python3 - "$GITHUB_REF_NAME" "$DEVBOX_NAME" "$DEVBOX_STATE_BRANCH" "$GITHUB_RUN_ID" <<'PY'
import json
import sys
ref, devbox_name, state_branch, handoff_from_run_id = sys.argv[1:5]
print(json.dumps({
    "ref": ref,
    "inputs": {
        "devbox_name": devbox_name,
        "state_branch": state_branch,
        "handoff_from_run_id": handoff_from_run_id,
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
