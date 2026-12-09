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
import tempfile
import uuid

from incremental_archive import reconstruct, validate as validate_archive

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
        source_assets[origin] = {a["name"] for a in old_store.assets(release)
                                 if a.get("state") == "uploaded"}
    for name in referenced & set(known):
        if name not in source_assets[known[name]]:
            raise ValueError("A previously published encrypted block is missing")
    new_store = open_tag(release_tag)
    if new_store.lookup():
        raise ValueError("Generated Release tag unexpectedly exists")
    release = new_store.create()
    for asset_name in new_blocks:
        path = directory / asset_name
        if not path.is_file() or path.is_symlink():
            raise ValueError("Missing locally staged encrypted block")
        new_store.upload(release, asset_name, path)
    new_manifest = dict(manifest)
    new_manifest["locations"] = {
        asset_name: known.get(asset_name, release_tag)
        for asset_name in sorted(referenced)
    }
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


def rotating_fetch(open_tag, base_tag, destination, release_tag, generation):
    manifest, locations = release_manifest(open_tag, base_tag, release_tag, generation)
    destination = Path(destination)
    destination.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="devbox-sharded-fetch-") as tmp:
        staging = Path(tmp)
        per_origin = {}
        for name, origin in locations.items():
            per_origin.setdefault(origin, []).append(name)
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
                store.download(asset, staging / name)
        reconstruct(manifest, staging, destination / "snapshot.tar",
                    os.environ["DEVBOX_STATE_PASSWORD"])
    (destination / "content.sha256").write_text(
        manifest["content_sha256"] + "  snapshot.tar\n", encoding="ascii")
    return manifest["content_sha256"]
