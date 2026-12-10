#!/usr/bin/env bash
# ATDD: real encrypted Git pointer + rotatable Release storage + history.
set -Eeuo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/scripts" "$tmp/releases" "$tmp/home" "$tmp/machine"
cp "$root/scripts/"{state-common.sh,save-git-state.sh,archive-persistent-root.sh,restore-git-state.sh,state-excludes.txt,incremental_archive.py,rotating_release.py,docker-engine-state.sh,docker-project-state.py,system-delta-state.sh} "$tmp/scripts/"
cat >> "$tmp/scripts/state-common.sh" <<'MOCK'
state_has_gh_api() { return 0; }
MOCK
cat > "$tmp/scripts/release_store.py" <<'PY'
#!/usr/bin/env python3
import hashlib,json,os,pathlib,shutil,sys
from rotating_release import rotating_publish,rotating_index,rotating_fetch,rotating_digest

cmd,base_tag,directory=sys.argv[1:4]
generation=sys.argv[4] if len(sys.argv)>4 else ""
source_tag=sys.argv[5] if len(sys.argv)>5 else ""
storage=pathlib.Path(os.environ['QA_ROTATION_STORAGE'])
storage.mkdir(exist_ok=True)

class LocalRelease:
    def __init__(self,tag):
        self.tag=tag
        self.root=storage/tag
    def lookup(self):
        if not (self.root/'.body').exists():
            return None
        return {'id':self.tag,'body':(self.root/'.body').read_text()}
    def create(self):
        if self.root.exists():
            raise ValueError('Cannot reuse old immutable release')
        self.root.mkdir()
        (self.root/'.body').write_text('No generation committed')
        return self.lookup()
    def assets(self,release):
        return [{'name':p.name,'state':'uploaded','size':p.stat().st_size,
                 'digest':'sha256:'+hashlib.sha256(p.read_bytes()).hexdigest()}
                for p in self.root.iterdir() if p.name!='.body']
    def upload(self,release,name,path):
        if os.environ.get('QA_FAIL_ROTATING_UPLOAD')=='1':
            raise OSError('Injected failed upload')
        target=self.root/name
        if target.exists():
            raise ValueError('Immutable asset already exists')
        shutil.copy2(path,target)
    def download(self,asset,target):
        data=(self.root/asset['name']).read_bytes()
        target.write_bytes(data)
        return hashlib.sha256(data).hexdigest()
    def commit(self,release,generation):
        (self.root/'.body').write_text('devbox-state-generation:'+generation)

def open_tag(tag):
    return LocalRelease(tag)
if cmd=='rotating-index':
    for k,v in sorted(rotating_index(open_tag,base_tag,source_tag,generation).items()):
        print(k+'\t'+v)
elif cmd=='rotating-publish':
    tag,gen=rotating_publish(open_tag,base_tag,pathlib.Path(directory),source_tag,generation)
    print(tag+' '+gen)
elif cmd=='rotating-fetch':
    rotating_fetch(open_tag,base_tag,pathlib.Path(directory),source_tag,generation)
elif cmd=='rotating-digest':
    print(rotating_digest(open_tag,base_tag,source_tag,generation))
else:
    raise ValueError('Unsupported rotating storage test command: '+cmd)
PY
git init --bare -q "$tmp/state.git"
export QA_ROTATION_STORAGE="$tmp/releases"
export DEVBOX_STATE_REMOTE_URL="$tmp/state.git"
export DEVBOX_STATE_REPO="synthetic/test-fixtures"
export DEVBOX_STATE_TOKEN="qa-token"
export DEVBOX_STATE_PASSWORD="qa-rotating-release-secret-strong"
export DEVBOX_STATE_BACKEND=release
export DEVBOX_STATE_COMMIT_RELEASE_POINTER=1
export DEVBOX_INCREMENTAL_BACKEND=1
export DEVBOX_INCREMENTAL_RELEASE_ROTATION=1
export DEVBOX_FULL_DOCKER_STATE=0
export DEVBOX_INCREMENTAL_CHUNK_BYTES=8192
export PERSIST_EXCLUDES_FILE="$root/scripts/state-excludes.txt"
export PERSIST_LOCK_FILE="$tmp/lock"

mkdir -p "$tmp/wp" "$tmp/api" "$tmp/python"
python3 - "$tmp" <<'PY'
from pathlib import Path
import random,sys
root=Path(sys.argv[1])
for i,(dir,name) in enumerate((('wp','wordpress'),('api','dotnet'),('python','python'))):
    (root/dir/'project.db').write_bytes(random.Random(i).randbytes(90000))
    (root/dir/'runtime.txt').write_text(name+'\n')
PY

for entry in 'wordpress|wp' 'dotnet|api' 'python|python'; do
  IFS='|' read -r branch folder <<< "$entry"
  DEVBOX_STATE_BRANCH="qa-rotation-$branch" DEVBOX_STATE_RELEASE_TAG="devbox-state-rotation-$branch" PERSIST_ROOT="$tmp/$folder" bash "$tmp/scripts/save-git-state.sh" >/dev/null
done
first_ref="$(git --git-dir="$tmp/state.git" rev-parse refs/heads/qa-rotation-dotnet)"
first_pointer="$(git --git-dir="$tmp/state.git" show refs/heads/qa-rotation-dotnet:release-pointer.txt)"
grep -Fq 'format=devbox-rotating-pointer-v1' <<< "$first_pointer"
grep -Fq 'release_tag=devbox-state-rotation-dotnet-g' <<< "$first_pointer"

printf 'new-db-change\n' >> "$tmp/api/runtime.txt"
DEVBOX_STATE_BRANCH=qa-rotation-dotnet DEVBOX_STATE_RELEASE_TAG=devbox-state-rotation-dotnet PERSIST_ROOT="$tmp/api" bash "$tmp/scripts/save-git-state.sh" >/dev/null
second_ref="$(git --git-dir="$tmp/state.git" rev-parse refs/heads/qa-rotation-dotnet)"
[[ "$first_ref" != "$second_ref" ]]
[[ "$(find "$tmp/releases" -type f -name .body | wc -l)" == 4 ]]
DEVBOX_STATE_BRANCH=qa-rotation-dotnet DEVBOX_STATE_RELEASE_TAG=devbox-state-rotation-dotnet PERSIST_ROOT="$tmp/api" bash "$tmp/scripts/save-git-state.sh" >/dev/null
[[ "$(git --git-dir="$tmp/state.git" rev-parse refs/heads/qa-rotation-dotnet)" == "$second_ref" ]]

for entry in 'wordpress|wp|wordpress' 'dotnet|api|dotnet' 'python|python|python'; do
  IFS='|' read -r branch folder expected <<< "$entry"
  DEVBOX_STATE_BRANCH="qa-rotation-$branch" DEVBOX_STATE_RELEASE_TAG="devbox-state-rotation-$branch" PERSIST_ROOT="$tmp/restored-$folder" bash "$tmp/scripts/restore-git-state.sh" --audit >/dev/null
  test ! -e "$tmp/restored-$folder"
  DEVBOX_STATE_BRANCH="qa-rotation-$branch" DEVBOX_STATE_RELEASE_TAG="devbox-state-rotation-$branch" PERSIST_ROOT="$tmp/restored-$folder" bash "$tmp/scripts/restore-git-state.sh" >/dev/null
  [[ "$(cat "$tmp/restored-$folder/runtime.txt" | head -n1)" == "$expected" ]]
  cmp "$tmp/restored-$folder/project.db" "$tmp/$folder/project.db"
done
git --git-dir="$tmp/state.git" update-ref refs/heads/qa-rotation-historical "$first_ref"
DEVBOX_STATE_BRANCH=qa-rotation-historical DEVBOX_STATE_RELEASE_TAG=devbox-state-rotation-dotnet PERSIST_ROOT="$tmp/restored-old" bash "$tmp/scripts/restore-git-state.sh" >/dev/null
[[ "$(cat "$tmp/restored-old/runtime.txt")" == dotnet ]]
echo 'PASS: rotating encrypted Release backing store restores three independent projects plus an old immutable generation'

printf 'unsaved-new-data\n' >> "$tmp/api/runtime.txt"
if QA_FAIL_ROTATING_UPLOAD=1 DEVBOX_STATE_BRANCH=qa-rotation-dotnet DEVBOX_STATE_RELEASE_TAG=devbox-state-rotation-dotnet PERSIST_ROOT="$tmp/api" bash "$tmp/scripts/save-git-state.sh" > "$tmp/failed.log" 2>&1; then
  echo 'FAIL: failed rotated Release upload published Git pointer' >&2; exit 1
fi
[[ "$(git --git-dir="$tmp/state.git" rev-parse refs/heads/qa-rotation-dotnet)" == "$second_ref" ]]
echo 'PASS: interrupted cross-Release upload leaves last verified Git state unchanged'

# Tampered pointer from another branch may not trigger remote block downloads.
git --git-dir="$tmp/state.git" update-ref refs/heads/qa-rotation-tampered "$second_ref"
pointer="$(git --git-dir="$tmp/state.git" show qa-rotation-tampered:release-pointer.txt)"
bad="$(printf '%s\n' "$pointer" | sed 's|^release_tag=.*|release_tag=devbox-state-other-g00000000000000000000000000000000|')"
git --git-dir="$tmp/state.git" show qa-rotation-tampered:release-pointer.txt > "$tmp/old-pointer"
printf '%s\n' "$bad" > "$tmp/bad-pointer"
git init -q "$tmp/forgery"
git -C "$tmp/forgery" config user.name qa
git -C "$tmp/forgery" config user.email qa@example.invalid
cp "$tmp/bad-pointer" "$tmp/forgery/release-pointer.txt"
git -C "$tmp/forgery" add release-pointer.txt
git -C "$tmp/forgery" commit -qm 'qa pointer forgery'
forged="$(git -C "$tmp/forgery" rev-parse HEAD)"
git -C "$tmp/forgery" remote add origin "$tmp/state.git"
git -C "$tmp/forgery" push -q --force origin HEAD:refs/heads/qa-rotation-tampered
if DEVBOX_STATE_BRANCH=qa-rotation-tampered DEVBOX_STATE_RELEASE_TAG=devbox-state-rotation-dotnet PERSIST_ROOT="$tmp/should-not-restore" bash "$tmp/scripts/restore-git-state.sh" > "$tmp/forgery-error.log" 2>&1; then
  echo 'FAIL: pointer referencing different state release was accepted' >&2; exit 1
fi
test ! -e "$tmp/should-not-restore"
echo 'PASS: branch-crossing Git pointer fails closed before extracting any state'
