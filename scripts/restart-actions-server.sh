#!/usr/bin/env bash
set -euo pipefail

REASON_FILE="${DEVBOX_SESSION_END_REASON_FILE:-/tmp/devbox-session-end-reason}"
reason="$(cat "$REASON_FILE" 2>/dev/null || true)"
if [[ "$reason" != "deadline" ]]; then
  echo "Automatic restart skipped: session ended with reason '${reason:-unknown}'."
  exit 0
fi

: "${GITHUB_TOKEN:?GITHUB_TOKEN is required for automatic restart}"
: "${GITHUB_REPOSITORY:?GITHUB_REPOSITORY is required for automatic restart}"
: "${GITHUB_REF_NAME:?GITHUB_REF_NAME is required for automatic restart}"

api_url="${GITHUB_API_URL:-https://api.github.com}"
workflow_file="${DEVBOX_WORKFLOW_FILE:-actions-desktop.yml}"
payload="{\"ref\":\"${GITHUB_REF_NAME}\"}"

curl --fail-with-body --silent --show-error --location \
  --request POST \
  --header 'Accept: application/vnd.github+json' \
  --header "Authorization: Bearer ${GITHUB_TOKEN}" \
  --header 'X-GitHub-Api-Version: 2026-03-10' \
  "${api_url}/repos/${GITHUB_REPOSITORY}/actions/workflows/${workflow_file}/dispatches" \
  --data "$payload" >/dev/null

echo "Automatic restart requested for ${GITHUB_REPOSITORY}@${GITHUB_REF_NAME}."
