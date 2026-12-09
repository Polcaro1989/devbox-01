#!/usr/bin/env python3
"""Unit/integration: simulated GitHub Release V3 chunk reuse and immutable restore."""
import hashlib
import json
import os
from pathlib import Path
import sys
import tarfile
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
from incremental_archive import stage
from release_store import incremental_publish, incremental_fetch, incremental_manifest


class FakeStore:
    def __init__(self):
        self.release = None
        self.objects = {}
        self.uploaded_bytes = 0
        self.fail_asset = False

    def lookup(self):
        return self.release

    def create(self):
        self.release = {"id": 1, "body": "No committed generation yet"}
        return self.release

    def assets(self, release):
        return [{"name": k, "state": "uploaded", "size": len(v),
                 "url": "fake:" + k, "digest": "sha256:" + hashlib.sha256(v).hexdigest()}
                for k, v in self.objects.items()]

    def upload(self, release, name, path):
        if self.fail_asset:
            raise OSError("Injected upload error")
        if name in self.objects:
            raise ValueError("Attempted to overwrite immutable chunk")
        raw = path.read_bytes()
        self.objects[name] = raw
        self.uploaded_bytes += len(raw)

    def download(self, asset, target):
        raw = self.objects[asset["name"]]
        target.write_bytes(raw)
        return hashlib.sha256(raw).hexdigest()

    def commit(self, release, generation):
        release["body"] = "devbox-state-generation:" + generation


with tempfile.TemporaryDirectory() as d:
    root = Path(d)
    os.environ["DEVBOX_STATE_PASSWORD"] = "qa-strong-passphrase-for-chunks"
    source = root / "source"
    source.mkdir()
    (source / "wordpress").mkdir()
    (source / "dotnet").mkdir()
    (source / "python").mkdir()
    for name in ("wordpress", "dotnet", "python"):
        (source / name / "data").write_bytes((name + "\n").encode() * 5000)

    def make_tar(path):
        with tarfile.open(path, "w") as t:
            t.add(source, arcname="source")

    store = FakeStore()
    a = root / "a.tar"
    make_tar(a)
    stage_a = root / "stage_a"
    stage(a, stage_a, os.environ["DEVBOX_STATE_PASSWORD"], maximum=8192)
    first = incremental_publish(store, stage_a)
    uploaded_first = store.uploaded_bytes
    restored_a = root / "restored_a"
    incremental_fetch(store, restored_a, first)
    assert (restored_a / "snapshot.tar").read_bytes() == a.read_bytes()
    assert incremental_manifest(store, first)[0]["content_sha256"] == hashlib.sha256(a.read_bytes()).hexdigest()

    (source / "dotnet" / "data").write_bytes(b"modified-dotnet" * 5000)
    b = root / "b.tar"
    make_tar(b)
    stage_b = root / "stage_b"
    stage(b, stage_b, os.environ["DEVBOX_STATE_PASSWORD"],
          known=store.objects.keys(), maximum=8192)
    second = incremental_publish(store, stage_b)
    added = store.uploaded_bytes - uploaded_first
    assert added < uploaded_first, "Unchanged block data should not be uploaded twice"
    assert first != second
    restored_old = root / "old"
    restored_new = root / "new"
    incremental_fetch(store, restored_old, first)
    incremental_fetch(store, restored_new, second)
    assert (restored_old / "snapshot.tar").read_bytes() == a.read_bytes()
    assert (restored_new / "snapshot.tar").read_bytes() == b.read_bytes()
    print("PASS: incremental Release reuses unchanged assets and restores both immutable generations")

    current = store.release["body"]
    (source / "python" / "data").write_text("uncommitted-change\n")
    c = root / "c.tar"
    make_tar(c)
    stage_c = root / "stage_c"
    stage(c, stage_c, os.environ["DEVBOX_STATE_PASSWORD"],
          known=store.objects.keys(), maximum=8192)
    store.fail_asset = True
    try:
        incremental_publish(store, stage_c)
        raise AssertionError("Failed staged generation was accepted")
    except OSError:
        pass
    assert store.release["body"] == current
    print("PASS: interrupted asset publication preserves last committed generation")
