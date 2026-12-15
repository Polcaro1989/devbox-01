#!/usr/bin/env python3
"""Simulated unit tests for the 6 ported persistence scripts and CAS concurrency."""

from __future__ import annotations

from email.message import Message
import hashlib
import io
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tarfile
import tempfile
import unittest
from unittest.mock import patch
import urllib.error

REPO_ROOT = Path(__file__).resolve().parent.parent
SCRIPTS_DIR = REPO_ROOT / 'scripts'
sys.path.insert(0, str(SCRIPTS_DIR))

import incremental_archive  # noqa: E402
import release_store  # noqa: E402
import rotating_release  # noqa: E402


def _safe_bash_path() -> str | None:
    if os.name == 'nt':
        git_bash = Path(r'C:\Program Files\Git\bin\bash.exe')
        return str(git_bash) if git_bash.is_file() else None
    return shutil.which('bash')


def _make_tar_bytes(entries: list[tuple[str, bytes]]) -> bytes:
    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode='w') as tar:
        for name, data in entries:
            info = tarfile.TarInfo(name=name)
            info.size = len(data)
            info.mtime = 1700000000
            tar.addfile(info, io.BytesIO(data))
    return buf.getvalue()


class _FakeHttpResponse:
    def __init__(self, payload: object = None, raw: bytes | None = None) -> None:
        self._raw = raw if raw is not None else json.dumps(payload).encode('utf-8')

    def read(self, n: int = -1) -> bytes:
        if n < 0:
            out = self._raw
            self._raw = b''
            return out
        out = self._raw[:n]
        self._raw = self._raw[n:]
        return out

    def __enter__(self) -> '_FakeHttpResponse':
        return self

    def __exit__(self, exc_type, exc, tb) -> None:
        return None


class _FakeSparseInfo:
    def __init__(self, name: str, offset: int, offset_data: int, size: int, isfile: bool = True, sparse=None):
        self.name = name
        self.offset = offset
        self.offset_data = offset_data
        self.size = size
        self._isfile = isfile
        self.sparse = sparse

    def isfile(self) -> bool:
        return self._isfile


class PortedPersistenceUnitTests(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.tmp = Path(self._tmp.name)

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def test_01_incremental_boundaries_phase_shift_free_and_budget(self) -> None:
        def build_outer(db_payload: bytes) -> Path:
            inner = _make_tar_bytes([
                ('var/lib/docker/volumes/alpha/_data/static.bin', b'A' * 3072),
                ('var/lib/docker/volumes/db/_data/ibdata1', db_payload),
                ('var/lib/docker/containers/c1/config.v2.json', b'{"id":"c1"}'),
            ])
            outer = _make_tar_bytes([
                ('./projects/app/main.py', b'print("hello")\n' * 100),
                ('./.devbox-system-state/docker-engine/engine.tar', inner),
                ('./projects/z_other/readme.txt', b'unchanged' * 200),
            ])
            p = self.tmp / f'outer-{len(db_payload)}.tar'
            p.write_bytes(outer)
            return p

        t1 = build_outer(b'D1' * 1024)
        t2 = build_outer(b'D2' * 2560)  # Grow db volume inside nested engine.tar

        r1 = list(incremental_archive.boundaries(t1, maximum=4096))
        r2 = list(incremental_archive.boundaries(t2, maximum=4096))

        b1 = t1.read_bytes()
        b2 = t2.read_bytes()
        chunks1 = [b1[s:e] for s, e in r1]
        chunks2 = [b2[s:e] for s, e in r2]

        # Project outside engine.tar and unrelated alpha volume must retain identical chunk bytes.
        alpha_chunk_1 = [c for c in chunks1 if b'A' * 100 in c]
        alpha_chunk_2 = [c for c in chunks2 if b'A' * 100 in c]
        self.assertTrue(alpha_chunk_1 and alpha_chunk_1 == alpha_chunk_2)

        readme_chunk_1 = [c for c in chunks1 if b'unchanged' in c]
        readme_chunk_2 = [c for c in chunks2 if b'unchanged' in c]
        self.assertTrue(readme_chunk_1 and readme_chunk_1 == readme_chunk_2)
        self.assertLessEqual(len(r2), 700)

        # Large tar with > 1000 members must stay <= 680/700 budget.
        many = [(f'proj_{i // 10}/f_{i:04d}.txt', b'x' * 64) for i in range(900)]
        big_tar = self.tmp / 'many.tar'
        big_tar.write_bytes(_make_tar_bytes(many))
        self.assertLessEqual(len(list(incremental_archive.boundaries(big_tar, maximum=8192))), 700)

    def test_02_sparse_member_handled_and_sparse_engine_tar_rejected(self) -> None:
        tar_path = self.tmp / 'sparse_fixture.tar'
        tar_path.write_bytes(b'\0' * 4096)

        # Normal sparse member succeeds without reading past data
        fake_members = [_FakeSparseInfo('./sparse.img', 0, 512, 1024 * 1024, sparse=[(0, 512)])]
        with patch.object(tarfile, 'open') as mock_open:
            mock_open.return_value.__enter__.return_value = iter(fake_members)
            ranges = list(incremental_archive.boundaries(tar_path, maximum=4096))
        self.assertEqual(ranges, [(0, 4096)])

        # Nested engine.tar marked sparse must fail closed
        bad_members = [
            _FakeSparseInfo('./.devbox-system-state/docker-engine/engine.tar', 0, 512, 1024, sparse=[(0, 512)])
        ]
        with patch.object(tarfile, 'open') as mock_open:
            mock_open.return_value.__enter__.return_value = iter(bad_members)
            with self.assertRaisesRegex(ValueError, 'Nested Docker archive cannot be sparse'):
                list(incremental_archive.boundaries(tar_path, maximum=4096))

    def test_03_release_store_retries_cooldown_create_and_starter_cleanup(self) -> None:
        store = release_store.Store('Polcaro1989/devbox-01-storage', 'tok-fixture', 'tag-1')
        release_store._cooldown_until = 0.0

        # GET retry on 429 Retry-After and 503
        calls: list[str] = []

        def fake_open(req, timeout=300):
            calls.append(f'{req.get_method()}:{req.full_url}')
            if len(calls) == 1:
                hdrs = Message()
                hdrs['Retry-After'] = '2'
                raise urllib.error.HTTPError(req.full_url, 429, 'rate limit', hdrs, io.BytesIO(b''))
            if len(calls) == 2:
                raise urllib.error.HTTPError(req.full_url, 503, 'unavailable', Message(), io.BytesIO(b''))
            return _FakeHttpResponse({'id': 99})

        now = [1000.0]

        def fake_monotonic():
            return now[0]

        def fake_sleep(seconds):
            now[0] += float(seconds)

        with patch.object(store.opener, 'open', side_effect=fake_open), \
             patch.object(release_store.time, 'monotonic', side_effect=fake_monotonic), \
             patch.object(release_store.time, 'sleep', side_effect=fake_sleep) as slp:
            res = store.json(store.base + '/releases/tags/tag-1')
        self.assertEqual(res['id'], 99)
        self.assertEqual(len(calls), 3)
        self.assertGreaterEqual(slp.call_count, 2)
        release_store._cooldown_until = 0.0

        # Non-transient 401 must fail immediately without retry
        with patch.object(
            store.opener,
            'open',
            side_effect=urllib.error.HTTPError('https://api.github.com', 401, 'unauth', Message(), io.BytesIO(b'')),
        ) as m_open:
            with self.assertRaises(urllib.error.HTTPError):
                store.json(store.base + '/releases/tags/tag-1')
        self.assertEqual(m_open.call_count, 1)

        # create() recovers idempotently via lookup() after transient 502
        create_err = urllib.error.HTTPError('https://api.github.com', 502, 'bad gw', Message(), io.BytesIO(b''))
        existing_rel = {'id': 7, 'tag_name': 'tag-1', 'body': 'No committed generation yet'}
        with patch.object(store, 'json', side_effect=[create_err]), \
             patch.object(store, 'lookup', return_value=existing_rel), \
             patch.object(release_store.time, 'sleep'):
            self.assertEqual(store.create(), existing_rel)

        # upload() deletes starter(size=0) asset left by failed attempt, retries, and returns asset dict
        blk = self.tmp / 'b-test.zst.gpg'
        blk.write_bytes(b'encrypted-block')
        blk_sha = 'sha256:' + hashlib.sha256(b'encrypted-block').hexdigest()
        release = {'id': 7, 'upload_url': 'https://uploads.github.com/repos/a/b/releases/7/assets{?name}'}
        starter = {'id': 11, 'name': 'b-test.zst.gpg', 'state': 'starter', 'size': 0}
        uploaded_ok = {'id': 12, 'name': 'b-test.zst.gpg', 'state': 'uploaded', 'size': len(b'encrypted-block'), 'digest': blk_sha}
        up_calls = {'n': 0, 'deleted': False}

        def fake_req(url, method='GET', data=None, headers=None):
            if method == 'POST':
                up_calls['n'] += 1
                if up_calls['n'] == 1:
                    raise urllib.error.HTTPError(url, 503, 'retry', Message(), io.BytesIO(b''))
                return _FakeHttpResponse(uploaded_ok)
            if method == 'DELETE' and url.endswith('/assets/11'):
                up_calls['deleted'] = True
                return _FakeHttpResponse(raw=b'')
            raise AssertionError(f'Unexpected {method} {url}')

        with patch.object(store, 'request', side_effect=fake_req), \
             patch.object(store, 'assets', return_value=[starter]), \
             patch.object(release_store.time, 'sleep'):
            returned = store.upload(release, 'b-test.zst.gpg', blk)
        self.assertTrue(up_calls['deleted'])
        self.assertEqual(returned, uploaded_ok)

    def test_04_rotating_publish_records_asset_digests_and_verified_audit_validates(self) -> None:
        password = 'strong-audit-password-fixture'
        kid = incremental_archive.key_id(password)
        base_tag = 'devbox-state-devbox-01-branch_a'
        gen = 'a' * 32
        rel_tag = f'{base_tag}-g{gen}'

        plain_1 = b'PLAIN_CHUNK_ONE_' * 8
        plain_2 = b'PLAIN_CHUNK_TWO_' * 8
        sha_1 = hashlib.sha256(plain_1).hexdigest()
        sha_2 = hashlib.sha256(plain_2).hexdigest()
        name_1 = f'b-{kid}-{sha_1}.zst.gpg'
        name_2 = f'b-{kid}-{sha_2}.zst.gpg'
        enc_1 = b'ENC1:' + plain_1
        enc_2 = b'ENC2:' + plain_2
        content_sha = hashlib.sha256(plain_1 + plain_2).hexdigest()

        manifest = {
            'format': 'devbox-content-chunks-v1',
            'content_sha256': content_sha,
            'bytes': len(plain_1) + len(plain_2),
            'chunks': [
                {'asset': name_1, 'sha256': sha_1, 'bytes': len(plain_1)},
                {'asset': name_2, 'sha256': sha_2, 'bytes': len(plain_2)},
            ],
            'locations': {name_1: rel_tag, name_2: rel_tag},
            'asset_digests': {
                name_1: {'size': len(enc_1), 'digest': 'sha256:' + hashlib.sha256(enc_1).hexdigest()},
                name_2: {'size': len(enc_2), 'digest': 'sha256:' + hashlib.sha256(enc_2).hexdigest()},
            },
        }
        manifest_bytes = json.dumps(manifest, sort_keys=True).encode('utf-8')
        files = {
            name_1: enc_1,
            name_2: enc_2,
            f'g{gen}-chunks.json': manifest_bytes,
        }
        releases = {
            rel_tag: {'id': 1, 'body': f'devbox-state-generation:{gen}', 'files': files},
        }

        class MemStore:
            def __init__(self, tag: str) -> None:
                self.tag = tag

            def lookup(self):
                return releases.get(self.tag)

            def assets(self, release):
                return [
                    {
                        'name': n,
                        'state': 'uploaded',
                        'size': len(raw),
                        'digest': 'sha256:' + hashlib.sha256(raw).hexdigest(),
                    }
                    for n, raw in release['files'].items()
                ]

            def download(self, asset, target):
                raw = releases[self.tag]['files'][asset['name']]
                Path(target).write_bytes(raw)
                return hashlib.sha256(raw).hexdigest()

        def open_tag(tag: str) -> MemStore:
            return MemStore(tag)

        def fake_subprocess_run(cmd, **kwargs):
            if cmd[0] == 'gpg':
                out = Path(cmd[cmd.index('--output') + 1])
                inp = Path(cmd[-1]).read_bytes()
                self.assertTrue(inp.startswith((b'ENC1:', b'ENC2:')))
                out.write_bytes(inp.split(b':', 1)[1])
                return subprocess.CompletedProcess(cmd, 0)
            if cmd[0] == 'zstd':
                out = Path(cmd[cmd.index('-o') + 1])
                inp = Path(cmd[-1]).read_bytes()
                out.write_bytes(inp)
                return subprocess.CompletedProcess(cmd, 0)
            raise AssertionError(f'Unexpected command: {cmd}')

        with patch.object(rotating_release.subprocess, 'run', side_effect=fake_subprocess_run):
            got_sha = rotating_release.rotating_audit_verified(
                open_tag, base_tag, rel_tag, gen, password, expected_content_sha256=content_sha, canary_count=2
            )
            self.assertEqual(got_sha, content_sha)

            # Tampered content_sha256 must fail closed
            with self.assertRaisesRegex(ValueError, 'Manifest content SHA-256 mismatch'):
                rotating_release.rotating_audit_verified(
                    open_tag, base_tag, rel_tag, gen, password, expected_content_sha256='0' * 64
                )

            # Uncommitted release must fail closed
            releases[rel_tag]['body'] = 'No committed generation yet'
            with self.assertRaisesRegex(ValueError, 'not committed'):
                rotating_release.rotating_audit_verified(open_tag, base_tag, rel_tag, gen, password)
            releases[rel_tag]['body'] = f'devbox-state-generation:{gen}'

            # Wrong password (key_id mismatch) must fail closed
            with self.assertRaisesRegex(ValueError, 'encryption key mismatch'):
                rotating_release.rotating_audit_verified(open_tag, base_tag, rel_tag, gen, 'wrong-password-123456')

            # Tampered asset digest vs recorded asset_digests must fail closed
            manifest['asset_digests'][name_1]['digest'] = 'sha256:' + ('f' * 64)
            files[f'g{gen}-chunks.json'] = json.dumps(manifest, sort_keys=True).encode('utf-8')
            with self.assertRaisesRegex(ValueError, 'Encrypted block digest mismatch'):
                rotating_release.rotating_audit_verified(open_tag, base_tag, rel_tag, gen, password)

    def test_05_cas_prevents_concurrent_overwrite_between_wsl_and_actions(self) -> None:
        bash = _safe_bash_path()
        if not bash:
            self.skipTest('Bash not available for CAS simulation')

        bare = self.tmp / 'storage.git'
        subprocess.run(['git', 'init', '--bare', '-q', str(bare)], check=True)

        # Seed initial commit C1 on branch project_alpha (both WSL and Actions share this storage)
        w1 = self.tmp / 'seed'
        subprocess.run(['git', 'init', '-q', str(w1)], check=True)
        subprocess.run(['git', '-C', str(w1), 'config', 'user.name', 'tester'], check=True)
        subprocess.run(['git', '-C', str(w1), 'config', 'user.email', 't@example.com'], check=True)
        subprocess.run(['git', '-C', str(w1), 'checkout', '-q', '--orphan', 'project_alpha'], check=True)
        (w1 / 'release-pointer.txt').write_text('gen=1\n', encoding='utf-8')
        subprocess.run(['git', '-C', str(w1), 'add', '.'], check=True)
        subprocess.run(['git', '-C', str(w1), 'commit', '-q', '-m', 'c1'], check=True)
        c1 = subprocess.check_output(['git', '-C', str(w1), 'rev-parse', 'HEAD'], text=True).strip()
        subprocess.run(['git', '-C', str(w1), 'remote', 'add', 'origin', str(bare)], check=True)
        subprocess.run(['git', '-C', str(w1), 'push', '-q', 'origin', 'project_alpha:project_alpha'], check=True)

        # Actions session restores at C1 -> records DEVBOX_BASE_COMMIT_FILE = C1
        base_file = self.tmp / 'devbox-base-commit'
        base_file.write_text(c1 + '\n', encoding='utf-8')

        # Meanwhile, WSL concurrently pushes C2 to the same branch project_alpha
        (w1 / 'release-pointer.txt').write_text('gen=2\n', encoding='utf-8')
        subprocess.run(['git', '-C', str(w1), 'commit', '-aq', '-m', 'c2-from-wsl'], check=True)
        c2 = subprocess.check_output(['git', '-C', str(w1), 'rev-parse', 'HEAD'], text=True).strip()
        subprocess.run(['git', '-C', str(w1), 'push', '-q', 'origin', 'project_alpha:project_alpha'], check=True)

        # Extract and execute the exact check_base_commit_cas() from scripts/save-git-state.sh
        save_txt = (SCRIPTS_DIR / 'save-git-state.sh').read_text(encoding='utf-8')
        start_idx = save_txt.index('check_base_commit_cas() {')
        end_idx = save_txt.index('\nupdate_base_commit()', start_idx)
        cas_fn = save_txt[start_idx:end_idx]

        # Test 1: Actions probes remote (now at C2) vs DEVBOX_BASE_COMMIT_FILE (C1) -> MUST REFUSE
        probe = self.tmp / 'actions-probe'
        subprocess.run(['git', 'init', '-q', str(probe)], check=True)
        subprocess.run(['git', '-C', str(probe), 'remote', 'add', 'origin', str(bare)], check=True)
        subprocess.run(['git', '-C', str(probe), 'fetch', '-q', 'origin', 'refs/heads/project_alpha'], check=True)
        remote_head = subprocess.check_output(['git', '-C', str(probe), 'rev-parse', 'FETCH_HEAD'], text=True).strip()

        env = dict(os.environ, DEVBOX_BASE_COMMIT_FILE=str(base_file))
        res_conflict = subprocess.run(
            [bash, '-c', f'{cas_fn}\ncheck_base_commit_cas "{remote_head}"'],
            env=env,
            capture_output=True,
            text=True,
        )
        self.assertNotEqual(res_conflict.returncode, 0)
        self.assertIn('Concurrent remote state update detected; refusing overwrite.', res_conflict.stderr)

        # Test 2: If base file matches current remote head (C2), CAS allows commit
        base_file.write_text(c2 + '\n', encoding='utf-8')
        res_ok = subprocess.run(
            [bash, '-c', f'{cas_fn}\ncheck_base_commit_cas "{remote_head}"'],
            env=env,
            capture_output=True,
            text=True,
        )
        self.assertEqual(res_ok.returncode, 0)

        # Test 3: Non-fast-forward git push (Actions builds commit on C1 while remote is C2) is also rejected by bare repo
        w_stale = self.tmp / 'stale-actions'
        subprocess.run(['git', 'clone', '-q', '-b', 'project_alpha', str(bare), str(w_stale)], check=True)
        subprocess.run(['git', '-C', str(w_stale), 'config', 'user.name', 'actions'], check=True)
        subprocess.run(['git', '-C', str(w_stale), 'config', 'user.email', 'a@example.com'], check=True)
        subprocess.run(['git', '-C', str(w_stale), 'reset', '--hard', c1, '-q'], check=True)
        (w_stale / 'release-pointer.txt').write_text('gen=actions\n', encoding='utf-8')
        subprocess.run(['git', '-C', str(w_stale), 'commit', '-aq', '-m', 'c3-stale'], check=True)
        push_res = subprocess.run(
            ['git', '-C', str(w_stale), 'push', '-q', 'origin', 'refs/heads/project_alpha:refs/heads/project_alpha'],
            capture_output=True,
            text=True,
        )
        self.assertNotEqual(push_res.returncode, 0)
        final_head = subprocess.check_output(
            ['git', '--git-dir', str(bare), 'rev-parse', 'refs/heads/project_alpha'], text=True
        ).strip()
        self.assertEqual(final_head, c2)


if __name__ == '__main__':
    unittest.main()
