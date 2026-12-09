#!/usr/bin/env python3
"""TDD: immutable encrypted chunk reuse for independent project types."""
import hashlib
from pathlib import Path
import shutil
import sys
import tarfile
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
from incremental_archive import stage, reconstruct, validate

with tempfile.TemporaryDirectory(prefix="devbox-incremental-") as d:
    root = Path(d)
    source = root / "source"
    for project in ("wordpress", "dotnet", "python"):
        (source / project).mkdir(parents=True)
    (source / "wordpress" / "wp-content.db").write_bytes(b"w" * 25000)
    (source / "dotnet" / "app.db").write_bytes(b"d" * 25000)
    (source / "python" / "state.db").write_bytes(b"p" * 25000)

    def make_archive(name):
        out = root / name
        with tarfile.open(out, "w") as archive:
            archive.add(source, arcname="source")
        return out

    first = make_archive("first.tar")
    staged1 = root / "stage1"
    m1 = stage(first, staged1, "strong-qa-only-password", maximum=8192)
    restored = root / "restore1.tar"
    reconstruct(m1, staged1, restored, "strong-qa-only-password")
    assert restored.read_bytes() == first.read_bytes()

    (source / "dotnet" / "app.db").write_bytes(b"d" * 24999 + b"x")
    second = make_archive("second.tar")
    staged2 = root / "stage2"
    known = {x["asset"] for x in m1["chunks"]}
    m2 = stage(second, staged2, "strong-qa-only-password", known=known, maximum=8192)
    reused = known & {x["asset"] for x in m2["chunks"]}
    assert reused, "Identical blocks must be reused"
    for f in staged1.glob("*.gpg"):
        if not (staged2 / f.name).exists():
            shutil.copy2(f, staged2 / f.name)
    restored2 = root / "restore2.tar"
    reconstruct(m2, staged2, restored2, "strong-qa-only-password")
    assert restored2.read_bytes() == second.read_bytes()

    bad = dict(m2, chunks=[dict(m2["chunks"][0], asset="../escape")])
    try:
        validate(bad)
    except ValueError:
        pass
    else:
        raise AssertionError("Path traversal accepted")

    referenced = {item["asset"] for item in m2["chunks"]}
    one = next((staged2 / name for name in sorted(referenced)
                if (staged2 / name).is_file()))
    one.write_bytes(b"tampered")
    try:
        reconstruct(m2, staged2, root / "tampered.tar", "strong-qa-only-password")
    except (ValueError, Exception):
        pass
    else:
        raise AssertionError("Tampered encrypted chunk accepted")
    print("PASS: multi-project unchanged blocks reused; changed blocks uploaded; byte-exact restore; tampering rejected")
