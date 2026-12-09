#!/usr/bin/env bash
# Acceptance: multiple project types, isolated independent branch histories.
set -Eeuo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
git init --bare -q "$tmp/shared-state.git"
export DEVBOX_STATE_REMOTE_URL="$tmp/shared-state.git"
export DEVBOX_STATE_PASSWORD='test-only-multi-project-strong-secret'
export DEVBOX_STATE_BACKEND=git
export DEVBOX_FULL_DOCKER_STATE=0
export PERSIST_EXCLUDES_FILE="$root/scripts/state-excludes.txt"
export PERSIST_LOCK_FILE="$tmp/lock"
export DEVBOX_STATE_CHUNK_BYTES=16K
mkdir -p "$tmp/wp/wp-content" "$tmp/api/project" "$tmp/py/app"
printf 'wordpress-theme-v1\n' > "$tmp/wp/wp-content/theme.css"
printf 'dotnet-api-v1\n' > "$tmp/api/project/api.dll"
printf 'python-worker-v1\n' > "$tmp/py/app/main.py"
for item in 'project_wordpress|wp' 'project_dotnet|api' 'project_python|py'; do
  branch="${item%%|*}"
  dir="${item#*|}"
  DEVBOX_STATE_BRANCH="$branch" PERSIST_ROOT="$tmp/$dir" bash "$root/scripts/save-git-state.sh" >/dev/null
done
printf 'dotnet-api-v2\n' > "$tmp/api/project/api.dll"
DEVBOX_STATE_BRANCH=project_dotnet PERSIST_ROOT="$tmp/api" bash "$root/scripts/save-git-state.sh" >/dev/null
for item in 'project_wordpress|wp|wp-content/theme.css|wordpress-theme-v1' 'project_dotnet|api|project/api.dll|dotnet-api-v2' 'project_python|py|app/main.py|python-worker-v1'; do
  IFS='|' read -r branch dir file expected <<< "$item"
  DEVBOX_STATE_BRANCH="$branch" PERSIST_ROOT="$tmp/restore-$dir" bash "$root/scripts/restore-git-state.sh" >/dev/null
  [[ "$(cat "$tmp/restore-$dir/$file")" == "$expected" ]] || { echo "FAIL: $branch restored incorrect project state" >&2; exit 1; }
done
[[ "$(git --git-dir="$tmp/shared-state.git" rev-list --count refs/heads/project_dotnet)" == 2 ]]
[[ "$(git --git-dir="$tmp/shared-state.git" rev-list --count refs/heads/project_wordpress)" == 1 ]]
[[ "$(git --git-dir="$tmp/shared-state.git" rev-list --count refs/heads/project_python)" == 1 ]]
echo 'PASS: WordPress, .NET, and Python state isolated by branch, with independent version history'
