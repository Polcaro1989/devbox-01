#!/usr/bin/env bash
# BDD: One project's fixed-size database edit must not reupload other projects.
set -Eeuo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/machine/var/lib/docker/volumes" "$tmp/state" "$tmp/home"
python3 - "$tmp/machine/var/lib/docker/volumes" <<'PY'
from pathlib import Path
import random,sys
r=Path(sys.argv[1])
for i,project in enumerate(("wordpress","dotnet","python")):
    d=r/project/"_data"
    d.mkdir(parents=True)
    bits=random.Random(i+100).randbytes(3*1024*1024)
    (d/"db.bin").write_bytes(bits)
PY
export DEVBOX_MACHINE_ROOT="$tmp/machine"
export DEVBOX_DOCKER_SERVICE_CONTROL=0
export DEVBOX_INCREMENTAL_BACKEND=1
export DEVBOX_INCREMENTAL_CHUNK_BYTES=1048576
export DEVBOX_FINAL_SAVE=0
bash "$root/scripts/docker-engine-state.sh" save "$tmp/state" >/dev/null
test -f "$tmp/state/engine.tar"
test ! -e "$tmp/state/engine.tar.zst"
tar -cpf "$tmp/outer1.tar" -C "$tmp" state
mkdir -p "$tmp/blocks1"
export DEVBOX_STATE_PASSWORD='qa-content-reuse-docker-multi-project'
python3 "$root/scripts/incremental_archive.py" stage "$tmp/outer1.tar" "$tmp/blocks1" "$tmp/empty-list"
python3 - "$tmp/blocks1" "$tmp/known-assets.txt" <<'PY'
import json,sys
from pathlib import Path
p=Path(sys.argv[1])
m=json.loads((p/'chunks.json').read_text())
Path(sys.argv[2]).write_text('\n'.join(sorted({x["asset"] for x in m["chunks"]})))
PY
python3 - "$tmp/machine/var/lib/docker/volumes/dotnet/_data/db.bin" <<'PY'
from pathlib import Path
import sys
p=Path(sys.argv[1])
with p.open('r+b') as f:
    f.seek(1024*1024)
    f.write(b'Q' * 4096)
PY
bash "$root/scripts/docker-engine-state.sh" save "$tmp/state" >/dev/null
tar -cpf "$tmp/outer2.tar" -C "$tmp" state
mkdir -p "$tmp/blocks2"
python3 "$root/scripts/incremental_archive.py" stage "$tmp/outer2.tar" "$tmp/blocks2" "$tmp/known-assets.txt"
python3 - "$tmp/blocks1" "$tmp/blocks2" <<'PY'
import json,sys
from pathlib import Path
a,b=(Path(n) for n in sys.argv[1:3])
old=json.loads((a/'chunks.json').read_text())
new=json.loads((b/'chunks.json').read_text())
assert new["content_sha256"] != old["content_sha256"]
reused={c["asset"] for c in old["chunks"]} & {c["asset"] for c in new["chunks"]}
assert reused, "No old Docker blocks reused after editing one project"
initial=sum(f.stat().st_size for f in a.glob('*.zst.gpg'))
incremental=sum(f.stat().st_size for f in b.glob('*.zst.gpg'))
print(f"METRIC: multi-project initial upload={initial} incremental upload={incremental} reused_blocks={len(reused)}")
assert incremental < initial * .5, "One small Docker database edit reuploaded too much data"
PY
echo 'PASS: independent Docker projects reuse unchanged blocks despite changed database content'
