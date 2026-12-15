"""Versioned release assets: commit a new generation only after verified upload."""
import hashlib
import http.client
import json
import os
from pathlib import Path
import re
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid

REQUIRED = {"content.sha256", "manifest.sha256", "metadata.txt"}
PART = re.compile(r"state\.part-\d{4}")
POINTER = re.compile(r"devbox-state-generation:([0-9a-f]{32})")

def payload(name):
    return name in REQUIRED or PART.fullmatch(name) is not None

def validate(names):
    names = set(names)
    if not REQUIRED <= names or not any(PART.fullmatch(n) for n in names):
        raise ValueError("Incomplete snapshot")

def select(release, assets, generation=None):
    body = (release.get("body") or "").strip()
    pointer = POINTER.fullmatch(body)
    if body.startswith("devbox-state-generation:") and not pointer:
        raise ValueError("Invalid generation pointer")
    if generation is not None and not re.fullmatch(r"[0-9a-f]{32}", generation):
        raise ValueError("Invalid explicit generation")
    requested = generation or (pointer.group(1) if pointer else None)
    prefix = "g" + requested + "-" if requested else ""
    result = {}
    for asset in assets:
        name = asset["name"]
        if name.startswith(prefix) and payload(name[len(prefix):]):
            key = name[len(prefix):]
            if key in result or asset.get("state") != "uploaded":
                raise ValueError("Duplicate or incomplete asset")
            result[key] = asset
    if not result and not pointer and generation is None:
        return {}
    validate(result)
    return result

class SafeRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        if urllib.parse.urlsplit(newurl).scheme != "https":
            raise ValueError("Non-HTTPS redirect rejected")
        new = super().redirect_request(req, fp, code, msg, headers, newurl)
        if new and urllib.parse.urlsplit(req.full_url).netloc != urllib.parse.urlsplit(newurl).netloc:
            new.remove_header("Authorization")
        return new

_cooldown_lock = threading.Lock()
_cooldown_until = 0.0


def wait_cooldown():
    while True:
        with _cooldown_lock:
            delay = _cooldown_until - time.monotonic()
        if delay <= 0:
            return
        time.sleep(delay)


def rate_limited(exc):
    return isinstance(exc, urllib.error.HTTPError) and (
        exc.code == 429 or (exc.code == 403 and exc.headers and
            (exc.headers.get("Retry-After") or exc.headers.get("X-RateLimit-Remaining") == "0")))


def transient(exc):
    if isinstance(exc, urllib.error.HTTPError):
        return exc.code in (500, 502, 503, 504) or rate_limited(exc)
    return isinstance(exc, (urllib.error.URLError, TimeoutError, ConnectionError, http.client.HTTPException))


def retry_wait(exc, attempt, operation):
    global _cooldown_until
    delay = 2 ** (attempt + 1)
    if rate_limited(exc):
        delay = max(delay, 60)
    if isinstance(exc, urllib.error.HTTPError) and exc.headers:
        value = exc.headers.get("Retry-After", "")
        if value.isdigit():
            delay = max(delay, int(value))
        if exc.headers.get("X-RateLimit-Remaining") == "0":
            reset = exc.headers.get("X-RateLimit-Reset", "")
            if reset.isdigit():
                delay = max(delay, int(reset) - int(time.time()) + 1)
    if rate_limited(exc):
        with _cooldown_lock:
            _cooldown_until = max(_cooldown_until, time.monotonic() + delay)
    if delay > 600:
        raise exc
    print(f"GitHub: {operation}; tentativa {attempt + 2}/5 em {delay}s (HTTP {getattr(exc, 'code', 'rede')})", file=sys.stderr, flush=True)
    time.sleep(delay)


class Store:
    def __init__(self, repo, token, tag):
        if not re.fullmatch(r"[\w.-]+/[\w.-]+", repo):
            raise ValueError("Invalid repository")
        self.base = "https://api.github.com/repos/" + repo
        self.tag = tag
        self.headers = {"Authorization": "Bearer " + token,
                        "Accept": "application/vnd.github+json",
                        "X-GitHub-Api-Version": "2022-11-28"}
        self.opener = urllib.request.build_opener(SafeRedirect())

    def request(self, url, method="GET", data=None, headers=None):
        u = urllib.parse.urlsplit(url)
        if u.scheme != "https" or u.netloc not in {"api.github.com", "uploads.github.com"}:
            raise ValueError("Unexpected GitHub API host")
        req = urllib.request.Request(url, data=data, method=method,
                                     headers={**self.headers, **(headers or {})})
        for attempt in range(5):
            wait_cooldown()
            try:
                return self.opener.open(req, timeout=300)
            except (OSError, http.client.HTTPException) as exc:
                if method not in ("GET", "PATCH") or not transient(exc) or attempt == 4:
                    raise
                retry_wait(exc, attempt, method)

    def json(self, url, method="GET", obj=None):
        data = None if obj is None else json.dumps(obj).encode()
        with self.request(url, method, data, {"Content-Type": "application/json"}) as response:
            return json.load(response)

    def lookup(self):
        try:
            return self.json(self.base + "/releases/tags/" + urllib.parse.quote(self.tag, safe=""))
        except urllib.error.HTTPError as exc:
            if exc.code != 404:
                raise
            self.json(self.base)  # Inaccessible repository is not an absent release.
            return None

    def assets(self, release):
        result = []
        page = 1
        while True:
            batch = self.json(self.base + "/releases/" + str(release["id"]) +
                              "/assets?per_page=100&page=" + str(page))
            result.extend(batch)
            if len(batch) < 100:
                return result
            page += 1

    def create(self):
        for attempt in range(5):
            try:
                return self.json(
                    self.base + "/releases",
                    "POST",
                    {"tag_name": self.tag, "name": self.tag, "body": "No committed generation yet",
                     "draft": False, "prerelease": False},
                )
            except (OSError, http.client.HTTPException) as exc:
                if not transient(exc) or attempt == 4:
                    raise
                retry_wait(exc, attempt, "criar Release")
                existing = self.lookup()
                if existing is not None:
                    if existing.get("tag_name") != self.tag or existing.get("body") != "No committed generation yet":
                        raise ValueError("Unexpected existing Release after retry")
                    return existing

    def upload(self, release, name, path):
        size = path.stat().st_size
        with path.open("rb") as f:
            expected = hashlib.file_digest(f, "sha256").hexdigest()
        url = release["upload_url"].split("{", 1)[0] + "?" + urllib.parse.urlencode({"name": name})

        def verify(asset):
            if asset.get("name") != name or asset.get("state") != "uploaded" or asset.get("size") != size:
                raise ValueError("Upload metadata mismatch")
            actual = asset.get("digest") or "sha256:" + self.download(asset)
            if actual != "sha256:" + expected:
                raise ValueError("Upload digest mismatch")

        for attempt in range(5):
            try:
                with path.open("rb") as data:
                    with self.request(url, "POST", data, {"Content-Type": "application/octet-stream",
                                                           "Content-Length": str(size)}) as response:
                        asset = json.load(response)
                verify(asset)
                return asset
            except (OSError, http.client.HTTPException) as exc:
                if not transient(exc) or attempt == 4:
                    raise
                retry_wait(exc, attempt, "upload de bloco")
                candidates = [a for a in self.assets(release) if a.get("name") == name]
                if len(candidates) > 1:
                    raise ValueError("Duplicate assets after upload")
                if candidates:
                    asset = candidates[0]
                    if asset.get("state") == "uploaded":
                        verify(asset)
                        return asset
                    if asset.get("state") != "starter" or asset.get("size") != 0:
                        raise ValueError("Unexpected incomplete asset; preserving it")
                    with self.request(self.base + "/releases/assets/" + str(int(asset["id"])), "DELETE"):
                        pass

    def download(self, asset, target=None):
        for attempt in range(5):
            try:
                return self._download_once(asset, target)
            except (OSError, http.client.HTTPException) as exc:
                if not transient(exc) or attempt == 4:
                    raise
                retry_wait(exc, attempt, "download de bloco")

    def _download_once(self, asset, target=None):
        sha = hashlib.sha256()
        size = 0
        with self.request(asset["url"], headers={"Accept": "application/octet-stream"}) as response:
            with target.open("wb") if target is not None else open(os.devnull, "wb") as out:
                while chunk := response.read(1024 * 1024):
                    size += len(chunk)
                    sha.update(chunk)
                    out.write(chunk)
        if size != asset["size"]:
            raise ValueError("Download size mismatch")
        if asset.get("digest") and asset["digest"] != "sha256:" + sha.hexdigest():
            raise ValueError("Download digest mismatch")
        return sha.hexdigest()

    def commit(self, release, generation):
        body = "devbox-state-generation:" + generation
        updated = self.json(self.base + "/releases/" + str(release["id"]), "PATCH", {"body": body})
        if updated.get("body") != body:
            raise ValueError("Generation pointer not confirmed")

def current(store):
    release = store.lookup()
    return select(release, store.assets(release)) if release else {}

def publish(store, directory):
    files = sorted(p for p in directory.iterdir() if p.is_file() and payload(p.name))
    validate(p.name for p in files)
    release = store.lookup() or store.create()
    generation = uuid.uuid4().hex
    for path in files:
        store.upload(release, "g" + generation + "-" + path.name, path)
    candidate = dict(release, body="devbox-state-generation:" + generation)
    staged = select(candidate, store.assets(release))
    if set(staged) != {p.name for p in files}:
        raise ValueError("Staged generation incomplete")
    store.commit(release, generation)
    return generation


# V3 content-addressed transport: no full snapshot upload when chunks are reused.
# Old generation assets remain intact and historical Git pointers stay restorable.
def incremental_assets(store):
    release = store.lookup()
    return {a["name"]: a for a in store.assets(release)
            if a.get("state") == "uploaded" and
            __import__("re").fullmatch(r"b-[0-9a-f]{16}-[0-9a-f]{64}\.zst\.gpg", a["name"])} if release else {}


def incremental_publish(store, directory):
    from incremental_archive import validate as validate_chunks
    manifest_path = directory / "chunks.json"
    manifest = json.loads(manifest_path.read_text())
    validate_chunks(manifest)
    release = store.lookup() or store.create()
    assets = {a["name"]: a for a in store.assets(release)}
    missing = sorted({entry["asset"] for entry in manifest["chunks"]} - set(assets))
    for name in missing:
        block = directory / name
        if not block.is_file() or block.is_symlink():
            raise ValueError("Unstaged content block: " + name)
        store.upload(release, name, block)
    assets = {a["name"]: a for a in store.assets(release)}
    for name in {entry["asset"] for entry in manifest["chunks"]}:
        if name not in assets or assets[name].get("state") != "uploaded":
            raise ValueError("Incomplete release content-addressed block set")
        if name in missing and assets[name]["size"] != (directory / name).stat().st_size:
            raise ValueError("Remote block size mismatch")
    generation = uuid.uuid4().hex
    manifest_name = "g" + generation + "-chunks.json"
    store.upload(release, manifest_name, manifest_path)
    committed_assets = {a["name"]: a for a in store.assets(release)}
    if manifest_name not in committed_assets or committed_assets[manifest_name].get("state") != "uploaded":
        raise ValueError("Incremental generation manifest not uploaded")
    store.commit(release, generation)
    return generation


def incremental_manifest(store, generation):
    from incremental_archive import validate as validate_chunks
    if not re.fullmatch(r"[0-9a-f]{32}", generation):
        raise ValueError("Explicit immutable Git generation required")
    release = store.lookup()
    if not release:
        raise ValueError("Incremental release missing")
    assets = {a["name"]: a for a in store.assets(release)}
    name = "g" + generation + "-chunks.json"
    if name not in assets or assets[name].get("state") != "uploaded":
        raise ValueError("Incremental generation manifest missing")
    if not 80 < assets[name]["size"] < 10000000:
        raise ValueError("Invalid manifest size")
    with tempfile.TemporaryDirectory(prefix="devbox-incremental-index-") as td:
        tmp = Path(td) / "chunks.json"
        store.download(assets[name], tmp)
        manifest = json.loads(tmp.read_text())
    validate_chunks(manifest)
    return manifest, assets


def incremental_fetch(store, destination, generation):
    from incremental_archive import reconstruct
    manifest, assets = incremental_manifest(store, generation)
    destination.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="devbox-incremental-fetch-") as td:
        blocks = Path(td)
        for name in sorted({c["asset"] for c in manifest["chunks"]}):
            asset = assets.get(name)
            if not asset or asset.get("state") != "uploaded":
                raise ValueError("Missing historical encrypted block: " + name)
            store.download(asset, blocks / name)
        reconstruct(manifest, blocks, destination / "snapshot.tar",
                    os.environ["DEVBOX_STATE_PASSWORD"])
    (destination / "content.sha256").write_text(
        manifest["content_sha256"] + "  snapshot.tar\n")
    return manifest["content_sha256"]

sys.path.insert(0, str(Path(__file__).resolve().parent))
from rotating_release import rotating_publish, rotating_fetch, rotating_index, rotating_digest, rotating_audit_verified

def main():
    command, tag, directory = sys.argv[1:4]
    requested_generation = sys.argv[4] if len(sys.argv) > 4 else ""
    store = Store(os.environ["DEVBOX_STATE_REPO"], os.environ["DEVBOX_STATE_TOKEN"], tag)
    rotating_source_tag = sys.argv[5] if len(sys.argv) > 5 else ""
    if command.startswith("rotating-"):
        open_tag = lambda ref: Store(os.environ["DEVBOX_STATE_REPO"],
                                     os.environ["DEVBOX_STATE_TOKEN"], ref)
        if command == "rotating-index":
            mapping = rotating_index(open_tag, tag, rotating_source_tag, requested_generation)
            for asset_name, source_tag in sorted(mapping.items()):
                print(asset_name + "\t" + source_tag)
        elif command == "rotating-publish":
            new_tag, generation = rotating_publish(
                open_tag, tag, Path(directory), rotating_source_tag, requested_generation)
            print(new_tag + " " + generation)
        elif command == "rotating-fetch":
            rotating_fetch(open_tag, tag, Path(directory), rotating_source_tag, requested_generation)
        elif command == "rotating-digest":
            print(rotating_digest(open_tag, tag, rotating_source_tag, requested_generation))
        elif command == "rotating-audit-verified":
            print(rotating_audit_verified(
                open_tag,
                tag,
                rotating_source_tag,
                requested_generation,
                os.environ["DEVBOX_STATE_PASSWORD"],
                expected_content_sha256=os.environ.get("DEVBOX_EXPECT_CONTENT_SHA256", ""),
                canary_count=int(os.environ.get("DEVBOX_AUDIT_CANARY_BLOCKS", "2")),
            ))
        else:
            raise ValueError("Unknown rotating Release operation")
        return 0
    if command == "incremental-assets":
        for name in sorted(incremental_assets(store)):
            print(name)
        return 0
    if command == "incremental-publish":
        print(incremental_publish(store, Path(directory)))
        return 0
    if command == "incremental-fetch":
        incremental_fetch(store, Path(directory), requested_generation)
        return 0
    if command == "incremental-digest":
        print(incremental_manifest(store, requested_generation)[0]["content_sha256"])
        return 0
    if command == "publish":
        print(publish(store, Path(directory)))
    else:
        release = store.lookup()
        assets = (select(release, store.assets(release), requested_generation or None)
                  if release else {})
        if not assets:
            return 2
        if command == "fetch":
            for name, asset in assets.items():
                store.download(asset, Path(directory) / name)
        elif command == "digest":
            # PR #11: the Release manifest is tiny; never download multi-GB
            # encrypted chunks just to decide whether to skip a new upload.
            digest_asset = assets["content.sha256"]
            if not 60 <= digest_asset["size"] <= 256:
                raise ValueError("Invalid size of remote content digest manifest")
            with tempfile.TemporaryDirectory(prefix="devbox-release-digest-") as tmp:
                digest_file = Path(tmp) / "content.sha256"
                store.download(digest_asset, digest_file)
                match = re.fullmatch(
                    r"([0-9a-f]{64})  snapshot\.tar\.zst\n",
                    digest_file.read_text(encoding="ascii"))
                if not match:
                    raise ValueError("Invalid remote content digest manifest")
                print(match.group(1))
        elif command != "exists":
            raise ValueError("Unknown command")
    return 0

if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, ValueError, KeyError) as exc:
        print("Release operation failed: " + str(exc), file=sys.stderr)
        sys.exit(1)
