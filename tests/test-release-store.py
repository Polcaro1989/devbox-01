import importlib.util
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch
import urllib.error

spec = importlib.util.spec_from_file_location("release_store", Path(__file__).resolve().parents[1] / "scripts/release_store.py")
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)

NAMES = ["content.sha256", "manifest.sha256", "metadata.txt", "state.part-0000"]

class FakeStore:
    def __init__(self):
        self.release = {"id": 1, "body": "legacy"}
        self.items = [{"name": n, "state": "uploaded"} for n in NAMES]
        self.fail_on = None
        self.uploaded = 0
        self.fail_commit = False
    def lookup(self): return dict(self.release)
    def assets(self, release): return list(self.items)
    def upload(self, release, name, path):
        self.uploaded += 1
        if self.uploaded == self.fail_on:
            raise OSError("injected upload failure")
        self.items.append({"name": name, "state": "uploaded"})
    def commit(self, release, generation):
        if self.fail_commit:
            raise OSError("injected commit failure")
        self.release["body"] = "devbox-state-generation:" + generation

class ReleaseTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        for name in NAMES:
            (self.root / name).write_text("fixture")
        self.store = FakeStore()
    def test_legacy(self):
        self.assertEqual(set(m.current(self.store)), set(NAMES))
    def test_upload_failure_preserves_previous(self):
        before = m.current(self.store)
        self.store.fail_on = 2
        with self.assertRaises(OSError):
            m.publish(self.store, self.root)
        self.assertEqual(m.current(self.store), before)
    def test_commit_failure_preserves_previous(self):
        before = m.current(self.store)
        self.store.fail_commit = True
        with self.assertRaises(OSError):
            m.publish(self.store, self.root)
        self.assertEqual(m.current(self.store), before)
    def test_publish_switches_only_after_all_assets(self):
        before = m.current(self.store)
        m.publish(self.store, self.root)
        after = m.current(self.store)
        self.assertEqual(set(before), set(after))
        self.assertNotEqual(before, after)
        self.assertTrue(all(asset in self.store.items for asset in before.values()))
        m.publish(self.store, self.root)
        self.assertNotEqual(m.current(self.store), after)
    def test_incomplete_pointer_fails_closed(self):
        self.store.release["body"] = "devbox-state-generation:" + "a" * 32
        with self.assertRaises(ValueError):
            m.current(self.store)
    def test_incomplete_local_snapshot_never_uploads(self):
        (self.root / "manifest.sha256").unlink()
        with self.assertRaises(ValueError):
            m.publish(self.store, self.root)
        self.assertEqual(self.store.uploaded, 0)
    def test_missing_tag_distinct_from_inaccessible_repository(self):
        store = m.Store("example/repo", "fixture", "snapshot")
        missing = urllib.error.HTTPError("https://api.github.com", 404, "Not Found", {}, None)
        with patch.object(store, "json", side_effect=[missing, {"id": 1}]):
            self.assertIsNone(store.lookup())
        with patch.object(store, "json", side_effect=[missing, missing]):
            with self.assertRaises(urllib.error.HTTPError):
                store.lookup()

if __name__ == "__main__":
    unittest.main(verbosity=2)
