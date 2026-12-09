#!/usr/bin/env bash
# ATDD: actual GitHub Release manifest-only skip using a unique QA tag.
set -Eeuo pipefail
[[ "${GITHUB_ACTIONS:-}" == true ]] || { echo 'GitHub Actions only' >&2; exit 1; }
[[ "${GITHUB_REF_NAME:-}" == qa/pr11-no-redundant-release-20261209 ]] || { echo 'QA branch only' >&2; exit 1; }
[[ "${DEVBOX_STATE_REPO:-}" == Polcaro1989/devbox-01-storage ]] || { echo 'Unexpected repository' >&2; exit 1; }
[[ -n "${DEVBOX_STATE_TOKEN:-}" ]] || { echo 'Storage token missing' >&2; exit 1; }
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
export PERSIST_ROOT="$tmp/fixture"
mkdir -p "$PERSIST_ROOT"
export PERSIST_EXCLUDES_FILE="$PWD/scripts/state-excludes.txt"
export PERSIST_LOCK_FILE="$tmp/save.lock"
export DEVBOX_STATE_PASSWORD=qa-only-pr11-digest-no-customer-state
export DEVBOX_STATE_BRANCH="qa-pr11-digest-${GITHUB_RUN_ID}"
export DEVBOX_STATE_BACKEND=release
export DEVBOX_FULL_DOCKER_STATE=0
export DEVBOX_STATE_RELEASE_TAG="qa-pr11-digest-${GITHUB_RUN_ID}"
printf 'pr11-first-test\n' > "$PERSIST_ROOT/marker.txt"

read_remote_meta() {
python3 - <<'PY'
import json,os,urllib.request
tag=os.environ['DEVBOX_STATE_RELEASE_TAG'];repo=os.environ['DEVBOX_STATE_REPO'];tok=os.environ['DEVBOX_STATE_TOKEN']
headers={'Authorization':'Bearer '+tok,'Accept':'application/vnd.github+json','X-GitHub-Api-Version':'2022-11-28'}
api='https://api.github.com/repos/'+repo
def get(path):
    with urllib.request.urlopen(urllib.request.Request(api+path,headers=headers),timeout=30) as resp:return json.load(resp)
v=get('/releases/tags/'+tag)
assets=get('/releases/'+str(v['id'])+'/assets?per_page=100')
print(v.get('body','')+' '+str(len(assets)))
PY
}
bash scripts/save-git-state.sh
before="$(read_remote_meta)"
bash scripts/save-git-state.sh | tee "$tmp/second.log"
after="$(read_remote_meta)"
[[ "$before" == "$after" ]] || { echo 'FAIL: unchanged save caused additional Release assets' >&2; exit 1; }
grep -Eq 'unchanged; existing GitHub Release snapshot kept' "$tmp/second.log" ||
    { echo 'FAIL: manifest-only digest did not skip upload' >&2; exit 1; }
echo 'PASS: unchanged state across real GitHub Release API skips a second full upload'

printf 'pr11-changed-test\n' > "$PERSIST_ROOT/marker.txt"
bash scripts/save-git-state.sh
changed="$(read_remote_meta)"
[[ "$changed" != "$after" ]] || { echo 'FAIL: changed state failed to publish a new generation' >&2; exit 1; }
export PERSIST_ROOT="$tmp/recovered"
bash scripts/restore-git-state.sh
test "$(cat "$PERSIST_ROOT/marker.txt")" = pr11-changed-test
echo 'PASS: changed real Release creates new generation; encrypted restore returns newest state'
