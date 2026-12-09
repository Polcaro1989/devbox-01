#!/usr/bin/env python3
"""Lossless content-addressed encrypted chunks for arbitrary GNU tar snapshots."""
import hashlib
import hmac
import json
import os
from pathlib import Path
import re
import subprocess
import tarfile
import tempfile

FORMAT = "devbox-content-chunks-v1"
SHA = re.compile(r"^[0-9a-f]{64}$")
ASSET = re.compile(r"^b-[0-9a-f]{16}-[0-9a-f]{64}\.zst\.gpg$")


def key_id(password):
    return hmac.new(password.encode(), b"devbox-chunks-v1-key-identity",
                    hashlib.sha256).hexdigest()[:16]


def digest(path):
    h = hashlib.sha256()
    with Path(path).open("rb") as f:
        for block in iter(lambda: f.read(1024 * 1024), b""):
            h.update(block)
    return h.hexdigest()


def boundaries(path, maximum=64 * 1024 * 1024):
    """Split at tar member boundaries; isolate large files in fixed blocks."""
    path = Path(path)
    size = path.stat().st_size
    if size == 0 or size % 512:
        raise ValueError("Incomplete tar file")
    with tarfile.open(path, "r:") as t:
        points = sorted({0, *(int(m.offset) for m in t), size})
    start = 0
    for a, b in zip(points, points[1:]):
        if b - start <= maximum:
            continue
        if a > start:
            yield start, a
            start = a
        while b - start > maximum:
            yield start, start + maximum
            start += maximum
    if start < size:
        yield start, size


def run(*args):
    subprocess.run(args, check=True, stdout=subprocess.DEVNULL,
                   stderr=subprocess.DEVNULL)


def passfile(path, password):
    Path(path).write_text(password + "\n", encoding="utf8")
    os.chmod(path, 0o600)


def stage(source, directory, password, known=(), maximum=64 * 1024 * 1024):
    source, directory = Path(source), Path(directory)
    directory.mkdir(parents=True, exist_ok=True)
    if any(directory.iterdir()):
        raise ValueError("Staging directory is not empty")
    known = set(known)
    chunks = []
    with tempfile.TemporaryDirectory() as tmp:
        temp = Path(tmp)
        pfile = temp / "passphrase"
        passfile(pfile, password)
        plain, packed = temp / "chunk", temp / "chunk.zst"
        with source.open("rb") as tar:
            for a, b in boundaries(source, maximum):
                tar.seek(a)
                h = hashlib.sha256()
                remaining = b - a
                with plain.open("wb") as f:
                    while remaining:
                        data = tar.read(min(1024 * 1024, remaining))
                        if not data:
                            raise ValueError("Unexpected end of tar file")
                        h.update(data)
                        f.write(data)
                        remaining -= len(data)
                sha = h.hexdigest()
                asset = f"b-{key_id(password)}-{sha}.zst.gpg"
                if asset not in known and not (directory / asset).exists():
                    run("zstd", "-q", "-1", "-f", "-o", str(packed), str(plain))
                    run("gpg", "--batch", "--yes", "--pinentry-mode", "loopback",
                        "--passphrase-file", str(pfile), "--symmetric",
                        "--cipher-algo", "AES256", "--compress-algo", "none",
                        "--output", str(directory / asset), str(packed))
                chunks.append({"asset": asset, "sha256": sha, "bytes": b - a})
    manifest = {"format": FORMAT, "content_sha256": digest(source),
                "bytes": source.stat().st_size, "chunks": chunks}
    (directory / "chunks.json").write_text(json.dumps(manifest, sort_keys=True))
    return manifest


def validate(manifest):
    if not isinstance(manifest, dict) or manifest.get("format") != FORMAT:
        raise ValueError("Unknown chunk manifest format")
    if not SHA.fullmatch(manifest.get("content_sha256", "")):
        raise ValueError("Invalid archive digest")
    items = manifest.get("chunks")
    if not isinstance(items, list) or not items or len(items) > 100000:
        raise ValueError("Invalid chunk list")
    total = 0
    for item in items:
        if not isinstance(item, dict) or not ASSET.fullmatch(item.get("asset", "")):
            raise ValueError("Invalid chunk asset name")
        if not SHA.fullmatch(item.get("sha256", "")) or item["sha256"] not in item["asset"]:
            raise ValueError("Invalid chunk digest")
        if type(item.get("bytes")) is not int or not 0 < item["bytes"] <= 512 * 1024 * 1024:
            raise ValueError("Invalid chunk length")
        total += item["bytes"]
    if manifest.get("bytes") != total:
        raise ValueError("Chunk total differs from archive size")


def reconstruct(manifest, directory, target, password):
    validate(manifest)
    directory, target = Path(directory), Path(target)
    target.parent.mkdir(parents=True, exist_ok=True)
    if target.exists():
        raise FileExistsError("Snapshot output already exists")
    whole = hashlib.sha256()
    try:
        with tempfile.TemporaryDirectory() as tmp, target.open("xb") as output:
            temp = Path(tmp)
            pfile = temp / "passphrase"
            passfile(pfile, password)
            packed, plain = temp / "chunk.zst", temp / "chunk"
            for item in manifest["chunks"]:
                path = directory / item["asset"]
                if not path.is_file() or path.is_symlink():
                    raise FileNotFoundError("Missing encrypted chunk")
                run("gpg", "--batch", "--yes", "--pinentry-mode", "loopback",
                    "--passphrase-file", str(pfile), "--decrypt",
                    "--output", str(packed), str(path))
                run("zstd", "-q", "-d", "-f", "-o", str(plain), str(packed))
                if plain.stat().st_size != item["bytes"] or digest(plain) != item["sha256"]:
                    raise ValueError("Chunk integrity error")
                with plain.open("rb") as f:
                    for block in iter(lambda: f.read(1024 * 1024), b""):
                        whole.update(block)
                        output.write(block)
                packed.unlink()
                plain.unlink()
        if whole.hexdigest() != manifest["content_sha256"]:
            raise ValueError("Snapshot SHA-256 mismatch")
        with tarfile.open(target, "r:") as tar:
            for member in tar:
                p = Path(member.name)
                if p.is_absolute() or ".." in p.parts:
                    raise ValueError("Unsafe archive paths")
        return target
    except BaseException:
        target.unlink(missing_ok=True)
        raise


if __name__ == "__main__":
    import sys
    try:
        if len(sys.argv) != 5 or sys.argv[1] != "stage":
            raise ValueError("Usage: incremental_archive.py stage TAR STAGING_DIR EXISTING_ASSET_LIST")
        known_file = Path(sys.argv[4])
        known = known_file.read_text().splitlines() if known_file.exists() else ()
        max_bytes = int(os.environ.get("DEVBOX_INCREMENTAL_CHUNK_BYTES", str(64 * 1024 * 1024)))
        stage(sys.argv[2], sys.argv[3], os.environ["DEVBOX_STATE_PASSWORD"],
              known=known, maximum=max_bytes)
    except (OSError, ValueError, KeyError, subprocess.CalledProcessError) as exc:
        print("Incremental snapshot failed: " + str(exc), file=sys.stderr)
        sys.exit(1)
