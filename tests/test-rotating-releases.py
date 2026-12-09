#!/usr/bin/env python3
"""TDD: indefinite immutable Release rotation without 1000-asset exhaustion."""
import hashlib
import json
import os
from pathlib import Path
import sys
import tarfile
import tempfile

root=Path(__file__).resolve().parents[1]
sys.path.insert(0,str(root/"scripts"))
from incremental_archive import stage
from release_store import rotating_publish, rotating_fetch, rotating_index, rotating_digest

class MemoryRelease:
    def __init__(self,shared,tag):
        self.shared=shared
        self.tag=tag
    def lookup(self):
        return self.shared.get(self.tag)
    def create(self):
        if self.lookup():
            raise ValueError("Repeated generation tag")
        r={"id":len(self.shared)+1,"tag":self.tag,"body":"No committed generation yet","files":{}}
        self.shared[self.tag]=r
        return r
    def assets(self,release):
        return [{"name":n,"state":"uploaded","size":len(raw),
                 "url": "fixture:"+n,"digest":"sha256:"+hashlib.sha256(raw).hexdigest()}
                for n,raw in release["files"].items()]
    def upload(self,release,name,path):
        if name in release["files"]:
            raise ValueError("Attempt to overwrite immutable asset")
        release["files"][name]=path.read_bytes()
    def download(self,asset,target):
        raw=self.shared[self.tag]["files"][asset["name"]]
        target.write_bytes(raw)
        return hashlib.sha256(raw).hexdigest()
    def commit(self,release,generation):
        release["body"]="devbox-state-generation:"+generation

with tempfile.TemporaryDirectory() as path:
    tmp=Path(path)
    base_tag="devbox-state-qa-generic"
    state={}
    def open_tag(tag):
        return MemoryRelease(state,tag)
    os.environ["DEVBOX_STATE_PASSWORD"]="qa-cross-release-blocks-strong-password"
    data=tmp/"data"
    (data/"wordpress").mkdir(parents=True)
    (data/"dotnet").mkdir(parents=True)
    (data/"python").mkdir(parents=True)
    for i,name in enumerate(("wordpress","dotnet","python")):
        import random
        (data/name/"volume.db").write_bytes(random.Random(i).randbytes(60000))
    prior_tag=prior_generation=""
    versions=[]
    uploads=[]
    for step in range(12):
        if step:
            # New DB data in only one project; all historic generations remain available.
            changed=data/"dotnet"/"volume.db"
            b=bytearray(changed.read_bytes())
            b[(step * 100)%len(b)] = (b[(step * 100)%len(b)] + 1) % 256
            changed.write_bytes(b)
        tarfile_path=tmp/f"source-{step}.tar"
        with tarfile.open(tarfile_path,"w") as t:
            t.add(data,arcname="data")
        previous=rotating_index(open_tag,base_tag,prior_tag,prior_generation) if prior_generation else {}
        stage_dir=tmp/f"stage-{step}"
        stage(tarfile_path,stage_dir,os.environ["DEVBOX_STATE_PASSWORD"],
              known=previous.keys(),maximum=8192)
        new_tag,generation=rotating_publish(open_tag,base_tag,stage_dir,prior_tag,prior_generation)
        assert new_tag != prior_tag and new_tag in state
        assert len(state[new_tag]["files"]) < 1000
        assert len(state[new_tag]["files"]) == len(list(stage_dir.glob("*.gpg"))) + 1
        assert rotating_digest(open_tag,base_tag,new_tag,generation) == hashlib.sha256(tarfile_path.read_bytes()).hexdigest()
        versions.append((new_tag,generation,tarfile_path.read_bytes()))
        uploads.append(sum(len(v) for v in state[new_tag]["files"].values()))
        prior_tag,prior_generation=new_tag,generation
    assert uploads[1] < uploads[0]
    assert len(state)==12
    for i in (0,1,5,11):
        tag,generation,expected=versions[i]
        out=tmp/f"restore-{i}"
        rotating_fetch(open_tag,base_tag,out,tag,generation)
        assert (out/"snapshot.tar").read_bytes()==expected
    print(f"PASS: 12 immutable release generations rotate; historic byte-exact restore and cross-release dedup; first={uploads[0]} changed={uploads[1]}")

    oldest=versions[0]
    index=rotating_index(open_tag,base_tag,prior_tag,prior_generation)
    assert all(k.startswith("b-") for k in index)
    assert any(tag==oldest[0] for tag in index.values())
    try:
        rotating_fetch(open_tag,base_tag,tmp/"forbidden","devbox-state-other-g"+"0"*32,oldest[1])
    except ValueError:
        pass
    else:
        raise AssertionError("Cross-branch source tag accepted")
    bad_release=state[versions[-1][0]]
    name=[n for n in bad_release["files"] if n.endswith("-chunks.json")][0]
    original=bad_release["files"][name]
    manifest=json.loads(original)
    manifest["locations"][next(iter(manifest["locations"]))]="devbox-state-other-g"+"0"*32
    bad_release["files"][name]=json.dumps(manifest).encode()
    try:
        rotating_fetch(open_tag,base_tag,tmp/"tampered",versions[-1][0],versions[-1][1])
    except ValueError:
        pass
    else:
        raise AssertionError("Corrupted block source tag accepted")
    print("PASS: cross-project source isolation and manifest tampering fail closed")

# Upgrade compatibility: existing V3 Release with all blobs in one tag becomes
# source for a new rotated V4 generation without a full archive reupload.
with tempfile.TemporaryDirectory() as d:
    base="devbox-state-legacy-migration"
    path=Path(d)
    (path/"project").mkdir()
    (path/"project"/"db").write_bytes(b"client-data-"*10000)
    archive=path/"legacy.tar"
    with tarfile.open(archive,"w") as tar:
        tar.add(path/"project",arcname="project")
    staged=path/"legacy-stage"
    stage(archive,staged,os.environ["DEVBOX_STATE_PASSWORD"],maximum=8192)
    shared={}
    def open_old(tag):
        return MemoryRelease(shared,tag)
    legacy_store=open_old(base)
    legacy_release=legacy_store.create()
    previous_generation="b"*32
    for block in staged.glob("*.gpg"):
        legacy_store.upload(legacy_release,block.name,block)
    legacy_store.upload(legacy_release,"g"+previous_generation+"-chunks.json",staged/"chunks.json")
    legacy_store.commit(legacy_release,previous_generation)
    known=rotating_index(open_old,base,base,previous_generation)
    assert known and set(known.values())=={base}
    (path/"project"/"new.txt").write_text("second-generation\n")
    new_archive=path/"rotated.tar"
    with tarfile.open(new_archive,"w") as tar:
        tar.add(path/"project",arcname="project")
    new_stage=path/"rotated-stage"
    stage(new_archive,new_stage,os.environ["DEVBOX_STATE_PASSWORD"],
          known=known.keys(),maximum=8192)
    new_tag,new_generation=rotating_publish(open_old,base,new_stage,base,previous_generation)
    out=path/"migrated"
    rotating_fetch(open_old,base,out,new_tag,new_generation)
    assert (out/"snapshot.tar").read_bytes()==new_archive.read_bytes()
    original=path/"old"
    rotating_fetch(open_old,base,original,base,previous_generation)
    assert (original/"snapshot.tar").read_bytes()==archive.read_bytes()
    print("PASS: old V3 generation upgrades to rotated V4 without losing historical recovery")

