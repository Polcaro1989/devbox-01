"""Immutable per-generation Release shards with lossless encrypted block reuse.

Each state generation has its own Release tag so the GitHub limit of 1000
assets *per release* does not accumulate after days of periodic checkpoints.
Git branch history remains the only authoritative published generation.
"""
import hashlib
import json
import os
from pathlib import Path
import re
import secrets
import subprocess
import sys
import tempfile
import time
import uuid
from concurrent.futures import ThreadPoolExecutor, as_completed

from incremental_archive import (
    digest as sha256_file,
    key_id,
    passfile,
    reconstruct,
    validate as validate_archive,
)

GEN = re.compile(r"^[0-9a-f]{32}$")
ASSET = re.compile(r"^b-[0-9a-f]{16}-[0-9a-f]{64}\.zst\.gpg$")
TAG = re.compile(r"^[a-zA-Z0-9][a-zA-Z0-9_.-]{0,240}$")
MAX_ASSETS = 900


def validate_tag(base_tag, tag):
    if not TAG.fullmatch(base_tag) or not TAG.fullmatch(tag):
        raise ValueError("Unsafe or invalid Release tag")
    if tag != base_tag and not (
        tag.startswith(base_tag + "-g") and GEN.fullmatch(tag[len(base_tag)+2:])
    ):
        raise ValueError("Release source is not part of the selected state branch")
    return tag


def release_manifest(open_tag, base_tag, release_tag, generation):
    validate_tag(base_tag, release_tag)
    if not GEN.fullmatch(generation):
        raise ValueError("Invalid immutable generation ID")
    store = open_tag(release_tag)
    release = store.lookup()
    if not release:
        raise ValueError("Immutable Release generation was not found")
    assets = {a["name"]: a for a in store.assets(release)}
    manifest_name = f"g{generation}-chunks.json"
    asset = assets.get(manifest_name)
    if not asset or asset.get("state") != "uploaded" or not 80 < asset["size"] < 10000000:
        raise ValueError("Immutable snapshot manifest is missing or invalid")
    with tempfile.TemporaryDirectory(prefix="devbox-rotation-index-") as tmp:
        path = Path(tmp) / manifest_name
        store.download(asset, path)
        manifest = json.loads(path.read_text(encoding="utf-8"))
    validate_archive(manifest)
    chunks = {entry["asset"] for entry in manifest["chunks"]}
    raw_locations = manifest.get("locations")
    if raw_locations is None and release_tag == base_tag:
        # Legacy V3 manifest: all blocks live in the single original Release.
        locations = {asset_name: release_tag for asset_name in chunks}
    else:
        if not isinstance(raw_locations, dict) or set(raw_locations) != chunks:
            raise ValueError("Invalid immutable block location table")
        locations = dict(raw_locations)
    for asset_name, origin in locations.items():
        if not ASSET.fullmatch(asset_name) or not isinstance(origin, str):
            raise ValueError("Invalid encrypted content block reference")
        validate_tag(base_tag, origin)
    return manifest, locations


def rotating_index(open_tag, base_tag, previous_tag, previous_generation):
    if not previous_tag and not previous_generation:
        return {}
    manifest, locations = release_manifest(open_tag, base_tag, previous_tag,
                                           previous_generation)
    return locations


def rotating_publish(open_tag, base_tag, directory, previous_tag, previous_generation):
    directory = Path(directory)
    manifest_path = directory / "chunks.json"
    manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    validate_archive(manifest)
    known = rotating_index(open_tag, base_tag, previous_tag, previous_generation)
    referenced = {entry["asset"] for entry in manifest["chunks"]}
    generation = uuid.uuid4().hex
    release_tag = validate_tag(base_tag, base_tag + "-g" + generation)
    new_blocks = sorted(referenced - set(known))
    if len(new_blocks) + 1 > MAX_ASSETS:
        raise ValueError("Too many blocks for one Release; increase chunk size")
    # Verify all previously published chunk sources are still available.
    source_assets = {}
    for origin in sorted({known[name] for name in referenced & set(known)}):
        old_store = open_tag(origin)
        release = old_store.lookup()
        if not release:
            raise ValueError("A referenced historical Release was deleted")
        source_assets[origin] = {a["name"]: a for a in old_store.assets(release)
                                 if a.get("state") == "uploaded"}
    for name in referenced & set(known):
        if name not in source_assets[known[name]]:
            raise ValueError("A previously published encrypted block is missing")
    new_store = open_tag(release_tag)
    if new_store.lookup():
        raise ValueError("Generated Release tag unexpectedly exists")
    release = new_store.create()
    uploaded_assets = {}
    for asset_name in new_blocks:
        path = directory / asset_name
        if not path.is_file() or path.is_symlink():
            raise ValueError("Missing locally staged encrypted block")
        uploaded_assets[asset_name] = new_store.upload(release, asset_name, path) or {}
    asset_digests = {}
    for asset_name in sorted(referenced):
        if asset_name in known:
            asset_obj = source_assets[known[asset_name]][asset_name]
        else:
            asset_obj = uploaded_assets.get(asset_name) or {}
        entry = {}
        if isinstance(asset_obj.get("size"), int):
            entry["size"] = asset_obj["size"]
        digest_val = asset_obj.get("digest")
        if isinstance(digest_val, str) and re.fullmatch(r"sha256:[0-9a-f]{64}", digest_val):
            entry["digest"] = digest_val
        if entry:
            asset_digests[asset_name] = entry
    new_manifest = dict(manifest)
    new_manifest["locations"] = {
        asset_name: known.get(asset_name, release_tag)
        for asset_name in sorted(referenced)
    }
    if asset_digests:
        new_manifest["asset_digests"] = asset_digests
    with tempfile.TemporaryDirectory(prefix="devbox-release-manifest-") as tmp:
        path = Path(tmp) / "chunks.json"
        path.write_text(json.dumps(new_manifest, sort_keys=True), encoding="utf-8")
        new_store.upload(release, f"g{generation}-chunks.json", path)
    published = {a["name"] for a in new_store.assets(release)
                 if a.get("state") == "uploaded"}
    expected = {f"g{generation}-chunks.json", *new_blocks}
    if not expected <= published:
        raise ValueError("Incomplete immutable Release generation")
    new_store.commit(release, generation)
    return release_tag, generation


def rotating_digest(open_tag, base_tag, release_tag, generation):
    manifest, _ = release_manifest(open_tag, base_tag, release_tag, generation)
    return manifest["content_sha256"]


def fetch_blocks(open_tag, jobs, staging, workers=4):
    if not 1 <= workers <= 4:
        raise ValueError("Download concurrency must be between 1 and 4")
    total = sum(asset["size"] for _, _, asset in jobs)
    completed = 0
    received = 0
    started = time.monotonic()

    def fetch(job):
        origin, name, asset = job
        open_tag(origin).download(asset, staging / name)
        return asset["size"]

    print(f"Download: {len(jobs)} blocos, {total/1e6:.1f} MB, {workers} simultaneos", file=sys.stderr, flush=True)
    pool = ThreadPoolExecutor(max_workers=workers)
    try:
        futures = [pool.submit(fetch, job) for job in jobs]
        for future in as_completed(futures):
            received += future.result()
            completed += 1
            if completed % 10 == 0 or completed == len(jobs):
                elapsed = max(time.monotonic() - started, 0.001)
                print(
                    f"Download: {completed}/{len(jobs)} blocos | {received/1e6:.1f}/{total/1e6:.1f} MB | "
                    f"{100*received/max(total, 1):.1f}% | {received/elapsed/1e6:.2f} MB/s",
                    file=sys.stderr,
                    flush=True,
                )
    finally:
        pool.shutdown(wait=True, cancel_futures=True)
    print(f"METRIC: restore download seconds={time.monotonic()-started:.1f} bytes={received} workers={workers}", file=sys.stderr, flush=True)


def rotating_fetch(open_tag, base_tag, destination, release_tag, generation):
    manifest, locations = release_manifest(open_tag, base_tag, release_tag, generation)
    destination = Path(destination)
    destination.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="devbox-sharded-fetch-") as tmp:
        staging = Path(tmp)
        per_origin = {}
        for name, origin in locations.items():
            per_origin.setdefault(origin, []).append(name)
        jobs = []
        for origin, names in per_origin.items():
            store = open_tag(origin)
            release = store.lookup()
            if not release:
                raise ValueError("Historical encrypted block Release is missing")
            assets = {a["name"]: a for a in store.assets(release)}
            for name in names:
                asset = assets.get(name)
                if not asset or asset.get("state") != "uploaded":
                    raise ValueError("Historical encrypted content block missing")
                jobs.append((origin, name, asset))
        workers = int(os.environ.get("DEVBOX_DOWNLOAD_WORKERS", "4"))
        fetch_blocks(open_tag, jobs, staging, workers)
        reconstruct(manifest, staging, destination / "snapshot.tar",
                    os.environ["DEVBOX_STATE_PASSWORD"])
    (destination / "content.sha256").write_text(
        manifest["content_sha256"] + "  snapshot.tar\n", encoding="ascii")
    return manifest["content_sha256"]


def rotating_audit_verified(open_tag, base_tag, release_tag, generation, password,
                            expected_content_sha256="", canary_count=2):
    """Verify exact committed generation, 100% metadata/digests, and live decryption.

    Downloads and decrypts 100% of newly created blocks, 100% of any blocks
    lacking a server-computed SHA-256 digest, and up to `canary_count` randomly
    sampled historical blocks to confirm key compatibility and end-to-end
    decryptability without re-downloading gigabytes of unchanged history.
    """
    validate_tag(base_tag, release_tag)
    if not GEN.fullmatch(generation):
        raise ValueError("Invalid immutable generation ID")
    if canary_count < 0:
        raise ValueError("Invalid canary block count")
    store = open_tag(release_tag)
    release = store.lookup()
    if not release:
        raise ValueError("Immutable Release generation was not found")
    if (release.get("body") or "").strip() != "devbox-state-generation:" + generation:
        raise ValueError("Release generation is not committed")
    manifest, locations = release_manifest(open_tag, base_tag, release_tag, generation)
    if expected_content_sha256 and manifest["content_sha256"] != expected_content_sha256:
        raise ValueError("Manifest content SHA-256 mismatch")
    kid = key_id(password)
    chunk_meta = {}
    for entry in manifest["chunks"]:
        if entry["asset"].split("-")[1] != kid:
            raise ValueError("Snapshot encryption key mismatch")
        chunk_meta[entry["asset"]] = entry

    per_origin = {}
    for name, origin in locations.items():
        per_origin.setdefault(origin, []).append(name)

    recorded_digests = manifest.get("asset_digests")
    if recorded_digests is not None and not isinstance(recorded_digests, dict):
        raise ValueError("Invalid manifest asset_digests")

    origin_assets = {}
    for origin, names in per_origin.items():
        ostore = open_tag(origin)
        orel = ostore.lookup()
        if not orel:
            raise ValueError("Historical encrypted block Release is missing")
        assets = {a["name"]: a for a in ostore.assets(orel)}
        for name in names:
            asset = assets.get(name)
            if not asset or asset.get("state") != "uploaded" or not isinstance(asset.get("size"), int) or asset["size"] <= 0:
                raise ValueError("Historical encrypted content block missing")
            if recorded_digests and name in recorded_digests:
                rec = recorded_digests[name]
                if "size" in rec and asset["size"] != rec["size"]:
                    raise ValueError("Encrypted block size mismatch")
                if "digest" in rec and asset.get("digest") is not None and asset.get("digest") != rec["digest"]:
                    raise ValueError("Encrypted block digest mismatch")
        origin_assets[origin] = assets

    new_names = [n for n, orig in locations.items() if orig == release_tag]
    reused_names = [n for n, orig in locations.items() if orig != release_tag]
    digest_pat = re.compile(r"^sha256:[0-9a-f]{64}$")
    missing_digest = [
        n for n in reused_names
        if not isinstance(origin_assets[locations[n]][n].get("digest"), str)
        or not digest_pat.fullmatch(origin_assets[locations[n]][n]["digest"])
    ]
    missing_set = set(missing_digest)
    remaining_reused = [n for n in reused_names if n not in missing_set]
    canaries = (
        secrets.SystemRandom().sample(remaining_reused, min(canary_count, len(remaining_reused)))
        if remaining_reused and canary_count > 0
        else []
    )
    to_verify = sorted(set(new_names) | missing_set | set(canaries))
    download_bytes = sum(origin_assets[locations[n]][n]["size"] for n in to_verify)

    if to_verify:
        jobs = [(locations[n], n, origin_assets[locations[n]][n]) for n in to_verify]
        workers = int(os.environ.get("DEVBOX_DOWNLOAD_WORKERS", "4"))
        with tempfile.TemporaryDirectory(prefix="devbox-verified-audit-") as tmp:
            staging = Path(tmp)
            fetch_blocks(open_tag, jobs, staging, workers)
            pfile = staging / "passphrase"
            passfile(pfile, password)
            packed = staging / "chunk.zst"
            plain = staging / "chunk"
            for name in to_verify:
                src_blk = staging / name
                if not src_blk.is_file() or src_blk.is_symlink():
                    raise FileNotFoundError("Missing downloaded audit block")
                subprocess.run(
                    ["gpg", "--batch", "--yes", "--pinentry-mode", "loopback",
                     "--passphrase-file", str(pfile), "--decrypt",
                     "--output", str(packed), str(src_blk)],
                    check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                )
                subprocess.run(
                    ["zstd", "-q", "-d", "-f", "-o", str(plain), str(packed)],
                    check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                )
                meta = chunk_meta[name]
                if plain.stat().st_size != meta["bytes"] or sha256_file(plain) != meta["sha256"]:
                    raise ValueError("Verified audit block integrity mismatch")
                packed.unlink(missing_ok=True)
                plain.unlink(missing_ok=True)

    print(
        f"METRIC: audit mode=verified total_blocks={len(locations)} "
        f"new_verified={len(new_names)} canary_verified={len(canaries)} "
        f"missing_digest_verified={len(missing_digest)} "
        f"metadata_verified={len(locations) - len(to_verify)} "
        f"download_bytes={download_bytes}",
        file=sys.stderr,
        flush=True,
    )
    return manifest["content_sha256"]
