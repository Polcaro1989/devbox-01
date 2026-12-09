#!/usr/bin/env bash
# ATDD: multiple project types, content-addressed Release transport, Git pointer.
set -Eeuo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/scripts" "$tmp/releases" "$tmp/wp" "$tmp/dotnet" "$tmp/python"
cp "$root/scripts/"{state-common.sh,save-git-state.sh,restore-git-state.sh,state-excludes.txt,incremental_archive.py,docker-engine-state.sh,docker-project-state.py,system-delta-state.sh} "$tmp/scripts/"
cat >> "$tmp/scripts/state-common.sh" <<'MOCK'
state_has_gh_api() { return 0; }
MOCK
cat > "$tmp/scripts/release_store.py" <<'PY'
#!/usr/bin/env python3
import json, os, pathlib, shutil, sys, uuid
from incremental_archive import reconstruct, validate

cmd, tag, directory = sys.argv[1:4]
generation_arg = sys.argv[4] if len(sys.argv) > 4 else ""
repo = pathlib.Path(os.environ["QA_RELEASE_STORE"]) / tag
repo.mkdir(exist_ok=True)
pointer = repo / "current"

def current_manifest(generation):
    return json.loads((repo / ("g" + generation + "-chunks.json")).read_text())

if cmd == "incremental-assets":
    for item in sorted(repo.glob("b-*.zst.gpg")):
        print(item.name)
elif cmd == "incremental-publish":
    stage = pathlib.Path(directory)
    manifest = json.loads((stage / "chunks.json").read_text())
    validate(manifest)
    for item in manifest["chunks"]:
        name = item["asset"]
        dst = repo / name
        if not dst.exists():
            src = stage / name
            if not src.is_file():
                raise ValueError("Missing staged block " + name)
            shutil.copyfile(src, dst)
    generation = uuid.uuid4().hex
    shutil.copyfile(stage / "chunks.json", repo / ("g" + generation + "-chunks.json"))
    temp = repo / "new-current"
    temp.write_text(generation)
    os.replace(temp, pointer)
    print(generation)
elif cmd == "incremental-digest":
    print(current_manifest(generation_arg)["content_sha256"])
elif cmd == "incremental-fetch":
    manifest = current_manifest(generation_arg)
    target = pathlib.Path(directory)
    reconstruct(manifest, repo, target / "snapshot.tar",
                os.environ["DEVBOX_STATE_PASSWORD"])
    (target / "content.sha256").write_text(manifest["content_sha256"] + "  snapshot.tar\n")
else:
    raise ValueError("Unexpected mock Release operation: " + cmd)
PY

git init --bare -q "$tmp/state.git"
export QA_RELEASE_STORE="$tmp/releases"
export DEVBOX_STATE_REMOTE_URL="$tmp/state.git"
export DEVBOX_STATE_REPO=synthetic/fixture-only
export DEVBOX_STATE_TOKEN=synthetic-qa-token
export DEVBOX_STATE_PASSWORD='strong-incremental-qa-test-password'
export DEVBOX_STATE_BACKEND=release
export DEVBOX_STATE_COMMIT_RELEASE_POINTER=1
export DEVBOX_INCREMENTAL_BACKEND=1
export DEVBOX_FULL_DOCKER_STATE=0
export PERSIST_LOCK_FILE="$tmp/lock"
export PERSIST_EXCLUDES_FILE="$root/scripts/state-excludes.txt"
export DEVBOX_INCREMENTAL_CHUNK_BYTES=8192

printf 'wordpress-v1\n' > "$tmp/wp/theme.css"
printf 'dotnet-api-v1\n' > "$tmp/dotnet/api.dll"
printf 'python-worker-v1\n' > "$tmp/python/main.py"
for entry in 'project-wordpress|wp' 'project-dotnet|dotnet' 'project-python|python'; do
  IFS='|' read -r branch folder <<< "$entry"
  DEVBOX_STATE_BRANCH="$branch" DEVBOX_STATE_RELEASE_TAG="$branch-release" PERSIST_ROOT="$tmp/$folder" bash "$tmp/scripts/save-git-state.sh" >/dev/null
done
[[ "$(find "$tmp/releases" -name '*.zst.gpg' | wc -l)" -ge 3 ]]
printf 'dotnet-api-v2\n' > "$tmp/dotnet/api.dll"
DEVBOX_STATE_BRANCH=project-dotnet DEVBOX_STATE_RELEASE_TAG=project-dotnet-release PERSIST_ROOT="$tmp/dotnet" bash "$tmp/scripts/save-git-state.sh" >/dev/null
[[ "$(git --git-dir="$tmp/state.git" rev-list --count refs/heads/project-dotnet)" == 2 ]]
# An unchanged archive must not create a third Git generation.
DEVBOX_STATE_BRANCH=project-dotnet DEVBOX_STATE_RELEASE_TAG=project-dotnet-release PERSIST_ROOT="$tmp/dotnet" bash "$tmp/scripts/save-git-state.sh" >/dev/null
[[ "$(git --git-dir="$tmp/state.git" rev-list --count refs/heads/project-dotnet)" == 2 ]]

for entry in 'project-wordpress|wp|theme.css|wordpress-v1' 'project-dotnet|dotnet|api.dll|dotnet-api-v2' 'project-python|python|main.py|python-worker-v1'; do
  IFS='|' read -r branch folder file expected <<< "$entry"
  DEVBOX_STATE_BRANCH="$branch" DEVBOX_STATE_RELEASE_TAG="$branch-release" PERSIST_ROOT="$tmp/restored-$folder" bash "$tmp/scripts/restore-git-state.sh" --audit >/dev/null
  test ! -e "$tmp/restored-$folder"
  DEVBOX_STATE_BRANCH="$branch" DEVBOX_STATE_RELEASE_TAG="$branch-release" PERSIST_ROOT="$tmp/restored-$folder" bash "$tmp/scripts/restore-git-state.sh" >/dev/null
  [[ "$(cat "$tmp/restored-$folder/$file")" == "$expected" ]]
done
echo 'PASS: V3 Release-backed save, unchanged skip, audit and restore for 3 independent project branches'

# Corruption must prevent restoration without modifying destination data.
touched="$(find "$tmp/releases/project-dotnet-release" -name 'b-*.zst.gpg' | head -n 1)"
printf 'tamper' > "$touched"
if DEVBOX_STATE_BRANCH=project-dotnet DEVBOX_STATE_RELEASE_TAG=project-dotnet-release PERSIST_ROOT="$tmp/should-not-restore" bash "$tmp/scripts/restore-git-state.sh" > "$tmp/corrupt.log" 2>&1; then
  echo 'FAIL: tampered encrypted block was restored' >&2; exit 1
fi
test ! -e "$tmp/should-not-restore"
echo 'PASS: corrupted historical encrypted block rejected before application state extraction'
