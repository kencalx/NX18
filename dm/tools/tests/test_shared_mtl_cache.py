"""Cross-game shared Metal compile cache (DMSH_SHARED_MTL_CACHE) tests."""
from __future__ import annotations

import multiprocessing
import os
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

REPO = Path(__file__).resolve().parents[3]
for folder in ('dm/tools', 'dm/gfx/tools'):
    sys.path.insert(0, str(REPO / folder))

import dmsh_mtlcache
import shader_cache


def _worker_write(shared_db: str, worker_id: int) -> None:
    store = shader_cache.Store(shared_db, say=lambda *_: None)
    try:
        for i in range(25):
            key = f'metallib/mac/w{worker_id}_{i:02d}.metallib'
            store.put(key, f'payload-{worker_id}-{i}-'.encode() * 8)
    finally:
        store.close()


class SharedMetalCacheTests(unittest.TestCase):
    def test_cross_game_write_and_read_through(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            shared_db = root / 'shared_mtl.db'
            game_a = root / 'game_a'
            game_b = root / 'game_b'
            work = root / 'work'
            for d in (game_a, game_b, work):
                d.mkdir(parents=True, exist_ok=True)
            msl = root / 'sample.metal'
            msl.write_bytes(b'fragment float4 main0() { return float4(1.0); }\n')
            expected_bytes = b'FAKE-METALLIB-BYTES-' * 16

            def fake_compile(_msl: str, _air: str, lib: str) -> None:
                Path(lib).write_bytes(expected_bytes)

            def fail_compile(_msl: str, _air: str, _lib: str) -> None:
                raise AssertionError('Game B should hit shared cache without compiling')

            with (
                patch.dict(os.environ, {'DMSH_SHARED_MTL_CACHE': str(shared_db)}),
                patch.object(dmsh_mtlcache, 'compiler_id', return_value='test-metal-1'),
            ):
                # Game A compiles and writes through to shared_mtl.db.
                store_a = shader_cache.for_chain(game_a, 'aaaaaaaaaaaa', say=lambda *_: None)
                cache_a = dmsh_mtlcache.Cache(store_a, {'mac': ('macosx', 'rec-mac', fake_compile)}, str(work))
                lib_a = root / 'a.metallib'
                cache_a.compile('mac', str(msl), str(lib_a))
                self.assertEqual(lib_a.read_bytes(), expected_bytes)
                self.assertEqual(cache_a.stats[('mac', 'compiled')], 1)
                store_a.close()

                # Verify shared_mtl.db received the metallib entry.
                shared_store = shader_cache.Store(shared_db, say=lambda *_: None)
                try:
                    entry_names = shared_store.names('metallib/')
                    self.assertEqual(len(entry_names), 1)
                    self.assertEqual(shared_store.get(next(iter(entry_names))), expected_bytes)
                finally:
                    shared_store.close()

                # Game B has an empty cas DB and hits DMSH_SHARED_MTL_CACHE without compiling.
                store_b = shader_cache.for_chain(game_b, 'bbbbbbbbbbbb', say=lambda *_: None)
                cache_b = dmsh_mtlcache.Cache(store_b, {'mac': ('macosx', 'rec-mac', fail_compile)}, str(work))
                lib_b = root / 'b.metallib'
                cache_b.compile('mac', str(msl), str(lib_b))
                self.assertEqual(lib_b.read_bytes(), expected_bytes)
                self.assertEqual(cache_b.stats[('mac', 'reused')], 1)
                self.assertEqual(cache_b.stats[('mac', 'compiled')], 0)
                store_b.close()

    def test_concurrent_multiprocess_writes(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            shared_db = str(Path(td) / 'shared_mtl.db')
            ctx = multiprocessing.get_context('spawn')
            procs = [ctx.Process(target=_worker_write, args=(shared_db, wid)) for wid in range(4)]
            for p in procs:
                p.start()
            for p in procs:
                p.join(timeout=30)
                self.assertEqual(p.exitcode, 0)
            store = shader_cache.Store(shared_db, say=lambda *_: None)
            try:
                names = store.names('metallib/mac/')
                self.assertEqual(len(names), 100)
                self.assertEqual(store.get('metallib/mac/w3_24.metallib'), b'payload-3-24-' * 8)
            finally:
                store.close()

    def test_forked_worker_shared_mtl_write_through_no_child_open(self) -> None:
        import sqlite3
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            shared_db = root / 'shared_mtl.db'
            game_dir = root / 'game'
            work = root / 'work'
            game_dir.mkdir(); work.mkdir()
            msl = root / 'sample.metal'
            msl.write_bytes(b'kernel void main0() {}\n')
            expected = b'FORK-COMPILED-METALLIB-' * 16

            def fake_compile(_msl: str, _air: str, lib: str) -> None:
                Path(lib).write_bytes(expected)

            with (
                patch.dict(os.environ, {'DMSH_SHARED_MTL_CACHE': str(shared_db)}),
                patch.object(dmsh_mtlcache, 'compiler_id', return_value='test-metal-fork'),
            ):
                store = shader_cache.for_chain(game_dir, 'aaaaaaaaaaaa', say=lambda *_: None)
                served = shader_cache.Served(store, 1)

                def worker() -> None:
                    remote = served.worker()
                    # Forked workers must NEVER call sqlite3.connect (#2354)
                    with patch.object(sqlite3, 'connect', side_effect=AssertionError('sqlite3.connect called in forked worker')):
                        cache = dmsh_mtlcache.Cache(remote, {'mac': ('macosx', 'rec-mac', fake_compile)}, str(work))
                        out_lib = root / 'out.metallib'
                        cache.compile('mac', str(msl), str(out_lib))
                        assert out_lib.read_bytes() == expected

                p = multiprocessing.get_context('fork').Process(target=worker)
                p.start()
                served.start()
                p.join(30)
                self.assertEqual(p.exitcode, 0)
                store.close()

                shared_store = shader_cache.Store(shared_db, say=lambda *_: None)
                try:
                    names = shared_store.names('metallib/mac/')
                    self.assertEqual(len(names), 1)
                    self.assertEqual(shared_store.get(next(iter(names))), expected)
                finally:
                    shared_store.close()


if __name__ == '__main__':
    unittest.main()
