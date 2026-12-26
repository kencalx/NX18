"""Tests for dm/tools/shared_cache.py, cached pack_app launcher, and --out-app validation/staging."""
from __future__ import annotations

import concurrent.futures
import importlib
import importlib.util
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

REPO = Path(__file__).resolve().parents[3]
for folder in ('scripts', 'dm/tools', 'dm/mac'):
    sys.path.insert(0, str(REPO / folder))

build = importlib.import_module('build_ipa_from_nsp')
import pack_app
import shared_cache


class SharedBuildCacheTests(unittest.TestCase):
    @unittest.skipUnless(importlib.util.find_spec('fontTools') is not None, 'needs fontTools')
    def test_ensure_fonts_cold_hit_and_concurrent(self) -> None:
        src_font = Path('/System/Library/Fonts/Supplemental/Arial Unicode.ttf')
        if not src_font.is_file():
            self.skipTest('Arial Unicode.ttf not available')
        with tempfile.TemporaryDirectory() as td:
            cache_root = Path(td) / 'cache'
            out1 = Path(td) / 'fonts1'
            out2 = Path(td) / 'fonts2'
            with patch.dict(os.environ, {'DM_SHARED_BUILD_CACHE': str(cache_root)}):
                hit1 = shared_cache.ensure_fonts(out1, src_font, py=sys.executable)
                self.assertFalse(hit1)
                self.assertTrue((out1 / 'korean.ttf').is_file())

                hit2 = shared_cache.ensure_fonts(out2, src_font, py=sys.executable)
                self.assertTrue(hit2)
                self.assertEqual((out1 / 'korean.ttf').stat().st_size, (out2 / 'korean.ttf').stat().st_size)

                def fetch(i: int) -> bool:
                    return shared_cache.ensure_fonts(Path(td) / f'par-{i}', src_font, py=sys.executable)

                with concurrent.futures.ThreadPoolExecutor(max_workers=4) as pool:
                    hits = list(pool.map(fetch, range(4)))
                self.assertTrue(all(hits))

            with patch.dict(os.environ, {'DM_SHARED_BUILD_CACHE': '0'}):
                out_off = Path(td) / 'fonts_off'
                self.assertFalse(shared_cache.ensure_fonts(out_off, src_font, py=sys.executable))
                self.assertTrue((out_off / 'korean.ttf').is_file())

    def test_prune_keeps_newest(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            cache_root = Path(td) / 'cache'
            cat = cache_root / 'fonts'
            cat.mkdir(parents=True)
            for i in range(6):
                d = cat / f'entry-{i}'
                d.mkdir()
                os.utime(d, (1000 + i, 1000 + i))
            with patch.dict(os.environ, {'DM_SHARED_BUILD_CACHE': str(cache_root)}):
                shared_cache.prune('fonts', keep=2)
            left = sorted(p.name for p in cat.iterdir() if p.is_dir())
            self.assertEqual(left, ['entry-4', 'entry-5'])

    def test_pack_app_launcher_cache_hit(self) -> None:
        if not os.environ.get('DEVELOPER_DIR'):
            self.skipTest('DEVELOPER_DIR not set')
        with tempfile.TemporaryDirectory() as td:
            cache_root = Path(td) / 'cache'
            app_root = Path(td) / 'App.app/Contents/MacOS'
            app_root.mkdir(parents=True)
            clang = subprocess.check_output(['xcrun', '-sdk', 'macosx', '-f', 'clang'], text=True).strip()
            swiftc = subprocess.check_output(['xcrun', '-sdk', 'macosx', '-f', 'swiftc'], text=True).strip()
            sdk = subprocess.check_output(['xcrun', '-sdk', 'macosx', '--show-sdk-path'], text=True).strip()
            out1 = app_root / 'nxnative-1'
            out2 = app_root / 'nxnative-2'
            with patch.dict(os.environ, {'DM_SHARED_BUILD_CACHE': str(cache_root)}):
                pack_app.build_launcher(out1, '27.2', clang, swiftc, sdk)
                self.assertTrue(out1.is_file() and os.access(out1, os.X_OK))
                # Hit should copy straight from cache without invoking swiftc.
                orig_run = pack_app.run
                def guard_run(cmd):
                    if str(cmd[0]) == swiftc and '-o' in cmd:
                        raise AssertionError('Expected cached launcher hit without running swiftc')
                    return orig_run(cmd)
                with patch.object(pack_app, 'run', side_effect=guard_run):
                    pack_app.build_launcher(out2, '27.2', clang, swiftc, sdk)
                self.assertTrue(out2.is_file() and os.access(out2, os.X_OK))
                self.assertEqual(out1.read_bytes(), out2.read_bytes())

    def test_out_app_argument_validation(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            nsp = Path(td)
            (nsp / 'game.nup').touch()
            cases = [
                ['--out-app', str(nsp / 'out.app'), '--prepare-xcode'],
                ['--out-app', str(nsp / 'out.app'), '--platform', 'mac-app'],
                ['--out-app', str(nsp / 'out.app'), '-o', str(nsp / 'out.ipa')],
                ['--out-app', str(nsp / 'not-an-app.ipa')],
            ]
            for extra in cases:
                with self.subTest(extra=extra):
                    rc = build.cli([str(nsp), '--progress', 'off', *extra])
                    self.assertEqual(rc, 1)

    def test_build_ipa_out_app_staging(self) -> None:
        script = (REPO / 'dm/ios/tools/build_ipa.sh').read_text(encoding='utf-8')
        start = script.index('if [ -n "${OUT_APP:-}" ]; then')
        end = script.index('\nt "pack IPA ', start)
        block = script[start:end]
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            app = root / 'DmIOS.app'
            app.mkdir()
            (app / 'Info.plist').write_text('<plist/>')
            (app / '._detritus').write_bytes(b'junk')
            (app / 'msl').mkdir()
            (app / 'msl' / 'stale').write_text('old')
            (app / '_CodeSignature').mkdir()
            (app / '_CodeSignature' / 'CodeResources').write_text('sig')
            romfs = root / 'RomFS.img'
            romfs.write_bytes(b'ROMFS')
            msl_ios = root / 'msl_ios'
            msl_ios.mkdir()
            (msl_ios / 'b-test.img').write_bytes(b'IMG')
            pso = root / 'pso'
            pso.mkdir()
            (pso / 'applegpu_g19p.mtl4a').write_bytes(b'PSO')
            aoc = root / 'aoc'
            (aoc / '0').mkdir(parents=True)
            (aoc / '0' / 'dlc.bin').write_bytes(b'DLC')
            seed = root / 'profile_seed'
            seed.mkdir()
            (seed / 'profile.stamp').write_text('1 mac\n')
            out_app = root / 'staged.app'
            harness = (
                'set -u\n'
                't() { :; }\n'
                'die() { echo "DIE: $*" >&2; exit 1; }\n'
                'lib_path() { python3 "$DM/tools/shader_lib.py" path "$1"; }\n'
                + block
                + '\n'
            )
            env = dict(
                os.environ,
                DM=str(REPO / 'dm'),
                OUT_APP=str(out_app),
                APP=str(app),
                ROMFS=str(romfs),
                MSL_IOS=str(msl_ios),
                MSLDIR='b-test',
                PSO=str(pso),
                AOC=str(aoc),
                DM_PROFILE_SEED=str(seed),
            )
            r = subprocess.run(['bash', '-c', harness], env=env, capture_output=True, text=True)
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertEqual((out_app / 'romfs.img').read_bytes(), b'ROMFS')
            self.assertEqual((out_app / 'msl/b-test.img').read_bytes(), b'IMG')
            self.assertEqual((out_app / 'pso/applegpu_g19p.mtl4a').read_bytes(), b'PSO')
            self.assertEqual((out_app / 'aoc/0/dlc.bin').read_bytes(), b'DLC')
            self.assertEqual((out_app / 'NX18ProfileSeed/profile.stamp').read_text(), '1 mac\n')
            self.assertFalse((out_app / '_CodeSignature').exists())
            self.assertFalse((out_app / 'msl/stale').exists())
            detritus = [p for p in out_app.rglob('._*')]
            self.assertEqual(detritus, [])

    def test_sync_links_survives_exfat_appledouble_auto_unlink(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            src_dir = root / 'src'
            src_dir.mkdir()
            keep_target = root / 'keep.c'
            keep_target.write_text('int keep;\n', encoding='utf-8')
            stale_target = root / 'stale.c'
            stale_target.write_text('int stale;\n', encoding='utf-8')

            os.symlink(str(stale_target), str(src_dir / 'third_party__libvpx__a.c'))
            (src_dir / '._third_party__libvpx__a.c').write_bytes(b'\x00\x05\x16\x07')
            (src_dir / '._host__keep.c').write_bytes(b'\x00\x05\x16\x07')

            real_unlink = os.unlink
            def exfat_unlink(path):
                real_unlink(path)
                p = Path(path)
                if not p.name.startswith('._'):
                    companion = p.with_name('._' + p.name)
                    if companion.exists():
                        real_unlink(companion)

            old_unlink = os.unlink
            os.unlink = exfat_unlink
            try:
                shared_cache.sync_links(src_dir, {'host__keep.c': str(keep_target)})
            finally:
                os.unlink = old_unlink

            self.assertEqual(os.listdir(src_dir), ['host__keep.c'])
            self.assertEqual(os.readlink(src_dir / 'host__keep.c'), str(keep_target))

    def test_pso_batch_put_get_touch_and_disable(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            cache_root = root / 'cache'
            src = root / 'piece.mtl4a'
            src.write_bytes(b'MTLA' + b'X' * 512)
            dst = root / 'restored.mtl4a'
            key = 'ab' + '0' * 62
            with patch.dict(os.environ, {'DM_SHARED_BUILD_CACHE': str(cache_root)}):
                self.assertTrue(shared_cache.pso_cache_enabled())
                self.assertFalse(shared_cache.get_pso_batch('applegpu_g19p', key, dst))
                self.assertFalse(dst.exists())
                self.assertTrue(shared_cache.put_pso_batch('applegpu_g19p', key, src, min_free_bytes=0))
                cached = cache_root / 'pso-batches' / 'applegpu_g19p' / 'ab' / f'{key}.mtl4a'
                self.assertTrue(cached.is_file())
                os.utime(cached, (1000, 1000))
                self.assertTrue(shared_cache.get_pso_batch('applegpu_g19p', key, dst))
                self.assertEqual(dst.read_bytes(), src.read_bytes())
                self.assertGreater(cached.stat().st_mtime, 1000)

            dst2 = root / 'disabled.mtl4a'
            with patch.dict(os.environ, {'DM_SHARED_BUILD_CACHE': '0'}):
                self.assertFalse(shared_cache.pso_cache_enabled())
                self.assertFalse(shared_cache.get_pso_batch('applegpu_g19p', key, dst2))
                self.assertFalse(shared_cache.put_pso_batch('applegpu_g19p', key, src, min_free_bytes=0))
                self.assertFalse(dst2.exists())

    def test_pso_batch_rejects_zero_byte_and_respects_free_space(self) -> None:
        import vol_space
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            cache_root = root / 'cache'
            key = 'cd' + '1' * 62
            cached = cache_root / 'pso-batches' / 'applegpu_g19p' / 'cd' / f'{key}.mtl4a'
            cached.parent.mkdir(parents=True)
            cached.write_bytes(b'')
            dst = root / 'out.mtl4a'
            src = root / 'src.mtl4a'
            src.write_bytes(b'valid-archive-bytes')
            with patch.dict(os.environ, {'DM_SHARED_BUILD_CACHE': str(cache_root)}):
                self.assertFalse(shared_cache.get_pso_batch('applegpu_g19p', key, dst))
                self.assertFalse(dst.exists())
                with patch.object(vol_space, 'free_bytes', return_value=1 << 30):
                    self.assertFalse(shared_cache.put_pso_batch('applegpu_g19p', 'ef' + '2' * 62, src, min_free_bytes=15 << 30))
                self.assertFalse((cache_root / 'pso-batches' / 'applegpu_g19p' / 'ef').exists())

    def test_prune_pso_batches_evicts_oldest_lru(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            cache_root = Path(td) / 'cache'
            with patch.dict(os.environ, {'DM_SHARED_BUILD_CACHE': str(cache_root)}):
                paths = []
                for i in range(5):
                    shard = f'{i:02x}'
                    k = shard + f'{i:062x}'
                    p = cache_root / 'pso-batches' / 'applegpu_g19p' / shard / f'{k}.mtl4a'
                    p.parent.mkdir(parents=True, exist_ok=True)
                    p.write_bytes(b'A' * 1000)
                    os.utime(p, (2000 + i * 10, 2000 + i * 10))
                    paths.append(p)
                deleted = shared_cache.prune_pso_batches(max_bytes=2500)
                self.assertEqual(deleted, 3)
                for p in paths[:3]:
                    self.assertFalse(p.exists())
                    self.assertFalse(p.parent.exists())
                for p in paths[3:]:
                    self.assertTrue(p.is_file())

    def test_clone_or_copy_cleans_tmp_on_failure(self) -> None:
        import errno
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            src = root / 'src.mtl4a'
            src.write_bytes(b'data' * 128)
            dst = root / 'out' / 'dst.mtl4a'

            def failing_copy2(s, d):
                Path(d).write_bytes(b'partial')
                raise OSError(errno.ENOSPC, 'No space left on device')

            with patch.object(shared_cache, '_clonefile', None), \
                    patch.object(shared_cache.shutil, 'copy2', side_effect=failing_copy2):
                with self.assertRaises(OSError):
                    shared_cache.clone_or_copy(src, dst)
            self.assertFalse(dst.exists())
            leftovers = [p.name for p in dst.parent.iterdir() if '.tmp-' in p.name]
            self.assertEqual(leftovers, [])


if __name__ == '__main__':
    unittest.main()
