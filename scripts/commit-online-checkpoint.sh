#!/usr/bin/env bash
# Tiny online checkpoint index on the selected project branch; never replace
# its last verified complete Release pointer.
set -Eeuo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/state-common.sh"
sequence="${1:?Checkpoint sequence required}"
run_id="${2:?GitHub run ID required}"
online_branch="${3:?Online state branch required}"
online_tag="${4:?Online Release tag required}"

[[ "$sequence" =~ ^[1-9][0-9]{0,5}$ ]] || { echo 'Invalid checkpoint sequence.' >&2; exit 2; }
[[ "$run_id" =~ ^[1-9][0-9]*$ ]] || { echo 'Invalid GitHub run ID.' >&2; exit 2; }
[[ "$online_branch" == "$STATE_BRANCH-online-$run_id" ]] || { echo 'Invalid online branch identity.' >&2; exit 2; }
[[ "$online_tag" == "$STATE_RELEASE_TAG-online-$run_id" ]] || { echo 'Invalid online Release identity.' >&2; exit 2; }
git check-ref-format --branch "$STATE_BRANCH" >/dev/null
git check-ref-format --branch "$online_branch" >/dev/null
state_require_env

umask 077
work="$(mktemp -d /tmp/devbox-online-pointer.XXXXXX)"
trap 'rm -rf -- "$work"' EXIT
state_prepare_git_auth "$work"
remote="$(state_remote_url)"
git init -q "$work/project"
git -C "$work/project" remote add origin "$remote"
if state_probe_branch "$work/project"; then
  git -C "$work/project" fetch -q --no-tags --depth=1 --filter=blob:none \
    origin "refs/heads/$STATE_BRANCH"
else
  echo 'No verified full project state; refusing orphan online index.' >&2
  exit 1
fi

git -C "$work/project" checkout -q -B publisher FETCH_HEAD
# The project may contain a modern Git->Release pointer OR a verified
# legacy Git archive. Never migrate/remove the old snapshot in a checkpoint.
pointer="$work/project/release-pointer.txt"
legacy="$work/project/content.sha256"
if [[ -f "$pointer" && ! -L "$pointer" ]]; then
  [[ "$(sed -n '1p' "$pointer")" == 'format=devbox-release-pointer-v1' ]] || exit 1
  [[ "$(sed -n '2s/^release_tag=//p' "$pointer")" == "$STATE_RELEASE_TAG" ]] || exit 1
  [[ "$(sed -n '3s/^generation=//p' "$pointer")" =~ ^[0-9a-f]{32}$ ]] || exit 1
  [[ "$(sed -n '4s/^content_sha256=//p' "$pointer")" =~ ^[0-9a-f]{64}$ ]] || exit 1
  [[ "$(wc -l < "$pointer")" == 4 ]] || exit 1
  base="$pointer"
elif [[ -f "$legacy" && ! -L "$legacy" ]]; then
  # Legacy snapshots are identified by their immutable plaintext SHA-256.
  read -r digest archive_name < "$legacy"
  [[ "$digest" =~ ^[0-9a-f]{64}$ && "$archive_name" == snapshot.tar.zst ]] || {
    echo 'Invalid legacy full-backup digest.' >&2
    exit 1
  }
  [[ -f "$work/project/manifest.sha256" ]] || {
    echo 'Legacy encrypted manifest missing.' >&2
    exit 1
  }
  base="$legacy"
else
  echo 'Verified full project pointer or legacy archive is missing.' >&2
  exit 1
fi
full_hash="$(sha256sum "$base" | awk '{print $1}')"

index="$work/project/online-index.txt"
if [[ -f "$index" ]]; then
  [[ ! -L "$index" ]] || exit 1
  prev_format="$(sed -n '1p' "$index")"
  prev_run="$(sed -n '2s/^run_id=//p' "$index")"
  prev_seq="$(sed -n '3s/^sequence=//p' "$index")"
  prev_full_hash="$(sed -n '6s/^full_pointer_sha256=//p' "$index")"
  [[ "$prev_format" == 'format=devbox-online-index-v1' &&
      "$prev_seq" =~ ^[1-9][0-9]{0,5}$ &&
      "$prev_full_hash" =~ ^[0-9a-f]{64}$ ]] || {
    echo 'Prior online index is invalid.' >&2
    exit 1
  }
  if [[ "$prev_run" == "$run_id" ]]; then
    [[ "$prev_full_hash" == "$full_hash" ]] || {
      echo 'Full backup generation changed during the session.' >&2
      exit 1
    }
    (( sequence == prev_seq + 1 )) || {
      echo "Out-of-order online checkpoint: expected $((prev_seq + 1)), received $sequence" >&2
      exit 1
    }
  else
    # A newly started runner MUST establish its own first complete online
    # baseline. Older indices remain recoverable in Git history.
    [[ "$sequence" == 1 ]] || {
      echo 'New session must start with online checkpoint #1.' >&2
      exit 1
    }
  fi
else
  [[ "$sequence" == 1 ]] || { echo 'Missing first online checkpoint.' >&2; exit 1; }
fi

cat > "$index" <<EOF
format=devbox-online-index-v1
run_id=$run_id
sequence=$sequence
online_branch=$online_branch
online_release_tag=$online_tag
full_pointer_sha256=$full_hash
EOF

git -C "$work/project" config user.name devbox-state-bot
git -C "$work/project" config user.email devbox-state-bot@users.noreply.github.com
git -C "$work/project" add -- online-index.txt
git -C "$work/project" commit -q -m "devbox online checkpoint #$sequence (run $run_id)"
git -C "$work/project" push -q origin HEAD:"refs/heads/$STATE_BRANCH"
echo "PASS: online checkpoint #$sequence recorded on project branch $STATE_BRANCH."
