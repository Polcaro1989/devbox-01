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
    """Stable phase-shift-free member-aligned chunks, including nested Docker TAR.

    Isolates volatile subtrees (Docker volumes, container logs, containerd
    metadata) from immutable layers and projects so small edits never shift
    unrelated chunk boundaries. Remote format remains devbox-content-chunks-v1.
    """
    path = Path(path)
    size = path.stat().st_size
    if size == 0 or size % 512 or maximum < 4096 or maximum % 512:
        raise ValueError("Invalid tar or chunk size")
    mandatory = {0, size}
    soft = {}

    def structural_key(name, nested):
        n = name.removeprefix("./")
        parts = n.split("/")
        if not nested:
            return "/".join(parts[:2]) if len(parts) >= 2 else (parts[0] if parts else "")
        if n.startswith("var/lib/docker/volumes/"):
            return "/".join(parts[:5])
        if n.startswith("var/lib/docker/containers/"):
            return "/".join(parts[:4])
        if n.startswith("var/lib/containerd/io.containerd.snapshotter.v1.overlayfs/snapshots/"):
            return "/".join(parts[:5])
        if len(parts) >= 4 and parts[0] == "var" and parts[1] == "lib":
            return "/".join(parts[:4])
        return "/".join(parts[:3])

    def collect(tar, base, length, nested=False):
        prev_key = None
        for m in tar:
            header = base + m.offset
            data = base + m.offset_data
            is_sparse = bool(getattr(m, "sparse", None))
            if not base <= header <= data <= base + length:
                raise ValueError("Invalid TAR member offset")
            if is_sparse:
                if m.name.removeprefix("./") == ".devbox-system-state/docker-engine/engine.tar" and not nested:
                    raise ValueError("Nested Docker archive cannot be sparse")
                mandatory.add(header)
                prev_key = structural_key(m.name, nested)
                continue
            end = data + ((m.size + 511) // 512) * 512
            sk = structural_key(m.name, nested)
            if sk != prev_key:
                if (not nested or
                        sk.startswith((
                            "var/lib/docker/volumes",
                            "var/lib/docker/containers",
                            "var/lib/containerd/io.containerd.metadata",
                            "var/lib/containerd/io.containerd.content",
                            "var/lib/containerd/io.containerd.snapshotter.v1.overlayfs",
                        ))):
                    mandatory.add(header)
                else:
                    hsk = int.from_bytes(hashlib.sha256(os.fsencode(sk)).digest()[:4], "big") >> 4
                    soft[header] = min(soft.get(header, 1 << 32), hsk)
                prev_key = sk

            n = m.name.removeprefix("./")
            if m.isfile() and n == ".devbox-system-state/docker-engine/engine.tar" and not nested:
                if end > base + length or m.size % 512:
                    raise ValueError("Invalid nested Docker archive")
                mandatory.update((header, data, end))
                with tar.extractfile(m) as f, tarfile.open(fileobj=f, mode="r:") as inner:
                    collect(inner, data, m.size, True)
            elif m.isfile() and (
                m.size >= maximum // 4 or
                (nested and n.startswith("var/lib/docker/volumes/") and m.size >= 4 * 1024 * 1024)
            ):
                if end > base + length:
                    raise ValueError("Invalid TAR data range")
                mandatory.update((header, data, end))
                mandatory.update(range(data + maximum, end, maximum))
            else:
                hval = int.from_bytes(hashlib.sha256(os.fsencode(m.name)).digest()[:4], "big")
                if hval < (1 << 23):
                    soft[header] = min(soft.get(header, 1 << 32), hval)

    with tarfile.open(path, "r:") as t:
        collect(t, 0, size)

    for mp in mandatory:
        soft.pop(mp, None)

    def build_ranges(points_set):
        ranges = []
        start = 0
        for end in sorted(points_set):
            while end - start > maximum:
                ranges.append((start, start + maximum))
                start += maximum
            if end > start:
                ranges.append((start, end))
                start = end
        return ranges

    budget = 680
    tier_limit = 1 << 32
    ranges = build_ranges(mandatory | set(soft))
    while len(ranges) > budget and tier_limit > 1:
        tier_limit >>= 1
        ranges = build_ranges(mandatory | {pt for pt, pri in soft.items() if pri < tier_limit})

    if len(ranges) > budget:
        minimum = max(maximum // 8, ((size + 699 * 512 - 1) // (699 * 512)) * 512)
        maximum = max(maximum, minimum * 2)
        if maximum > 512 * 1024 * 1024:
            raise ValueError("Snapshot exceeds supported chunk capacity")
        ranges = []
        start = 0
        for end in sorted(mandatory):
            while end - start > maximum:
                ranges.append((start, start + maximum))
                start += maximum
            if end - start >= minimum or end == size:
                if end > start:
                    ranges.append((start, end))
                    start = end

    for item in ranges:
        yield item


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
