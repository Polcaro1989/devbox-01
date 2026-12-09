#!/usr/bin/env bash
# Record each online checkpoint in the chosen project's existing Git branch.
# Never checkout/download multi-GB legacy Git chunks, never force-push.
set -Eeuo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/state-common.sh"
seq="${1:?Checkpoint sequence required}"
run="${2:?Run ID required}"
online_branch="${3:?Online checkpoint identifier required}"
online_tag="${4:?Online release tag required}"
generation="${5:?Verified immutable release generation required}"

[[ "$seq" =~ ^[1-9][0-9]{0,5}$ ]] || { echo 'Invalid online sequence' >&2; exit 2; }
[[ "$run" =~ ^[1-9][0-9]*$ ]] || { echo 'Invalid run identity' >&2; exit 2; }
[[ "$online_branch" == "$STATE_BRANCH-online-$run" ]] || { echo 'Unexpected checkpoint identity' >&2; exit 2; }
[[ "$online_tag" == "$STATE_RELEASE_TAG-online-$run" ]] || { echo 'Unexpected Release tag' >&2; exit 2; }
[[ "$generation" =~ ^[0-9a-f]{32}$ ]] || { echo 'Invalid immutable generation ID' >&2; exit 2; }
git check-ref-format --branch "$STATE_BRANCH" >/dev/null
state_require_env
umask 077
work="$(mktemp -d /tmp/devbox-online-index.XXXXXX)"
trap 'rm -rf -- "$work"' EXIT
state_prepare_git_auth "$work"
repo="$work/repo"
git init -q "$repo"
git -C "$repo" remote add origin "$(state_remote_url)"
if ! state_probe_branch "$repo"; then
  echo 'No existing verified full project state; refusing to create an unbootable online chain' >&2
  exit 1
fi

# Fetch commit and tree, not archive blobs: the selected WordPress branch may
# still store >1 GiB legacy encrypted Git chunks in the last full snapshot.
git -C "$repo" fetch -q --no-tags --depth=1 --filter=blob:none origin "refs/heads/$STATE_BRANCH"
head="$(git -C "$repo" rev-parse FETCH_HEAD)"
full_hash=''
if git -C "$repo" cat-file -e "$head:release-pointer.txt" 2>/dev/null; then
  git -C "$repo" show "$head:release-pointer.txt" > "$work/full-pointer"
  mapfile -t fields < "$work/full-pointer"
  [[ "${#fields[@]}" == 4 &&
      "${fields[0]}" == format=devbox-release-pointer-v1 &&
      "${fields[1]}" == "release_tag=$STATE_RELEASE_TAG" &&
      "${fields[2]}" =~ ^generation=[0-9a-f]{32}$ &&
      "${fields[3]}" =~ ^content_sha256=[0-9a-f]{64}$ ]] || exit 1
  full_hash="$(sha256sum "$work/full-pointer" | awk '{print $1}')"
elif git -C "$repo" cat-file -e "$head:content.sha256" 2>/dev/null; then
  git -C "$repo" show "$head:content.sha256" > "$work/full-pointer"
  [[ "$(wc -l < "$work/full-pointer")" == 1 ]] || exit 1
  read -r sha name < "$work/full-pointer"
  [[ "$sha" =~ ^[0-9a-f]{64}$ && "$name" == snapshot.tar.zst ]] || exit 1
  git -C "$repo" cat-file -e "$head:manifest.sha256" 2>/dev/null || exit 1
  [[ -n "$(git -C "$repo" ls-tree "$head" | grep 'state.part-')" ]] || exit 1
  full_hash="$(sha256sum "$work/full-pointer" | awk '{print $1}')"
else
  echo 'Project has no verified full snapshot pointer' >&2
  exit 1
fi

previous_index="$work/previous-online-index"
if git -C "$repo" cat-file -e "$head:online-index.txt" 2>/dev/null; then
  git -C "$repo" show "$head:online-index.txt" > "$previous_index"
  mapfile -t fields < "$previous_index"
  [[ "${#fields[@]}" == 7 && "${fields[0]}" == format=devbox-online-index-v2 &&
      "${fields[1]}" =~ ^run_id=[1-9][0-9]*$ &&
      "${fields[2]}" =~ ^sequence=[1-9][0-9]{0,5}$ &&
      "${fields[3]}" =~ ^online_branch= &&
      "${fields[4]}" =~ ^online_release_tag= &&
      "${fields[5]}" =~ ^generation=[0-9a-f]{32}$ &&
      "${fields[6]}" =~ ^full_pointer_sha256=[0-9a-f]{64}$ ]] || {
    echo 'Existing online index is malformed; preserving last verified backup' >&2
    exit 1
  }
  previous_run="${fields[1]#run_id=}"
  previous_seq="${fields[2]#sequence=}"
  if [[ "$previous_run" == "$run" ]]; then
    [[ "${fields[6]#full_pointer_sha256=}" == "$full_hash" ]] || exit 1
    (( seq == previous_seq + 1 )) || {
      echo "Nonsequential generation, expected $((previous_seq + 1))" >&2
      exit 1
    }
  else
    [[ "$seq" == 1 ]] || { echo 'New run needs first incremental baseline' >&2; exit 1; }
  fi
else
  [[ "$seq" == 1 ]] || { echo 'Missing first incremental generation' >&2; exit 1; }
fi

cat > "$work/online-index.txt" <<EOF
format=devbox-online-index-v2
run_id=$run
sequence=$seq
online_branch=$online_branch
online_release_tag=$online_tag
generation=$generation
full_pointer_sha256=$full_hash
EOF

# Git plumbing modifies exactly one tiny index blob in the existing full
# snapshot tree, without checking out the legacy multi-GB archive.
export GIT_INDEX_FILE="$work/git-index"
git -C "$repo" read-tree "$head"
blob="$(git -C "$repo" hash-object -w "$work/online-index.txt")"
git -C "$repo" update-index --add --cacheinfo "100644,$blob,online-index.txt"
tree="$(git -C "$repo" write-tree)"
commit="$(git -C "$repo" -c user.name=devbox-state-bot \
  -c user.email=devbox-state-bot@users.noreply.github.com \
  commit-tree "$tree" -p "$head" -m "devbox online checkpoint #$seq (run $run)")"
git -C "$repo" push -q origin "$commit:refs/heads/$STATE_BRANCH"
echo "PASS: online checkpoint #$seq referenced by commit $commit on branch $STATE_BRANCH"
