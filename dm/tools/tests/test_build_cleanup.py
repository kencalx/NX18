"""Tests for automatic temp cleanup, stale language cache pruning, --clean-after-build purge, pack_app.py rollback, and build_ipa.sh EXIT trap."""
import importlib
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

REPO = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(REPO / 'scripts'))
sys.path.insert(0, str(REPO / 'dm/games'))
sys.path.insert(0, str(REPO / 'dm/tools'))
sys.path.insert(0, str(REPO / 'dm/mac'))

nsp = importlib.import_module('build_ipa_from_nsp')
import pack_app   # noqa: E402
import romfs_image   # noqa: E402


def _make_img(root: Path, name: str, files: dict[str, bytes]) -> Path:
    src = root / f'_src_{name}'
    for rel, data in files.items():
        p = src / rel
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_bytes(data)
    out = root / f'{name}.img'
    ents = romfs_image.entries(str(src))
    Path(romfs_image.write(ents, str(out), romfs_image.copy_file)).rename(out)
    return out


class FakeGame:
    def __init__(self, lang_trim: str = 'auto', marker: str = 'marker.bin'):
        self._d = {'lang_trim': lang_trim, 'romfs_marker': marker}

    def get(self, k, default=''):
        return self._d.get(k, default)

    def pairs(self, k):
        return []


class BuildCleanupTest(unittest.TestCase):
    def test_clean_build_temps_removes_temps_and_preserves_caches(self):
        with tempfile.TemporaryDirectory() as td:
            work = Path(td) / 'work'
            work.mkdir()
            # Temps & partials that MUST be deleted
            (work / 'tmp').mkdir()
            (work / 'tmp' / 'scratch.bin').write_bytes(b'x')
            (work / 'nsp.partial').write_bytes(b'p')
            (work / 'aoc.partial').mkdir()
            (work / 'aoc.partial' / 'a').write_bytes(b'a')
            (work / 'shader').mkdir()
            (work / 'shader' / 'progress.json').write_text('{}')
            (work / 'shader' / 'progress.json.tmp').write_text('{}')
            (work / 'shader' / 'pkg.partial' / 'pkg').mkdir(parents=True)
            (work / 'shader' / 'pkg.partial' / 'pkg' / 'blob').write_bytes(b'b')
            (work / 'shader' / 'pkg.partial' / 'tables').mkdir(parents=True)
            (work / 'shader' / 'pkg.partial' / 'tables' / 't.tsv').write_text('h\n')
            (work / 'staged.app.partial-123').mkdir()
            (work / 'staged.app.old-456').mkdir()
            (work / '.staged-discarded-789').mkdir()
            (work / '.resign-old-1').mkdir()
            (work / 'foo.partial').write_bytes(b'f')
            (work / 'extract' / 'v0.partial').mkdir(parents=True)
            (work / 'lang_romfs' / 'v0_abc' / 'RomFS.img.part').parent.mkdir(parents=True)
            (work / 'lang_romfs' / 'v0_abc' / 'RomFS.img.part').write_bytes(b'p')
            (work / 'lang_romfs' / 'v0_old.partial').mkdir(parents=True)

            # Warm caches & durable dirs that MUST stay
            (work / 'extract' / 'v0' / 'RomFS.img').parent.mkdir(parents=True, exist_ok=True)
            (work / 'extract' / 'v0' / 'RomFS.img').write_bytes(b'rom')
            (work / 'shader' / 'cache' / 'cas-abc.db').parent.mkdir(parents=True, exist_ok=True)
            (work / 'shader' / 'cache' / 'cas-abc.db').write_bytes(b'cas')
            (work / 'shader' / 'ios' / 'b-abc.img').parent.mkdir(parents=True, exist_ok=True)
            (work / 'shader' / 'ios' / 'b-abc.img').write_bytes(b'msl')
            (work / 'lang_romfs' / 'v0_abc' / 'RomFS.img').write_bytes(b'lang')
            (work / 'staged.app').mkdir()
            (work / 'logs' / 'build.log').parent.mkdir(parents=True, exist_ok=True)
            (work / 'logs' / 'build.log').write_text('ok')
            (work / 'profile' / '0100000000000000').mkdir(parents=True, exist_ok=True)
            (work / 'art' / 'art.jpg').parent.mkdir(parents=True, exist_ok=True)
            (work / 'art' / 'art.jpg').write_bytes(b'jpg')

            nsp.clean_build_temps(work)

            for gone in (
                work / 'tmp', work / 'nsp.partial', work / 'aoc.partial',
                work / 'shader' / 'progress.json', work / 'shader' / 'progress.json.tmp',
                work / 'shader' / 'pkg.partial',
                work / 'staged.app.partial-123', work / 'staged.app.old-456',
                work / '.staged-discarded-789', work / '.resign-old-1', work / 'foo.partial',
                work / 'extract' / 'v0.partial',
                work / 'lang_romfs' / 'v0_abc' / 'RomFS.img.part',
                work / 'lang_romfs' / 'v0_old.partial',
            ):
                self.assertFalse(gone.exists(), f'expected temp removed: {gone}')

            for kept in (
                work / 'extract' / 'v0' / 'RomFS.img',
                work / 'shader' / 'cache' / 'cas-abc.db',
                work / 'shader' / 'ios' / 'b-abc.img',
                work / 'lang_romfs' / 'v0_abc' / 'RomFS.img',
                work / 'staged.app',
                work / 'logs' / 'build.log',
                work / 'profile' / '0100000000000000',
                work / 'art' / 'art.jpg',
            ):
                self.assertTrue(kept.exists(), f'expected cache kept: {kept}')

    def test_clean_build_temps_keep_split_tables_only(self):
        with tempfile.TemporaryDirectory() as td:
            work = Path(td) / 'work'
            pkg_part = work / 'shader' / 'pkg.partial'
            (pkg_part / 'pkg').mkdir(parents=True)
            (pkg_part / 'pkg' / 'blob.bin').write_bytes(b'big')
            (pkg_part / 'tables').mkdir(parents=True)
            (pkg_part / 'tables' / 'shader_map.tsv').write_text('# hdr\n')
            (pkg_part / 'extra.tmp').write_bytes(b'x')

            nsp.clean_build_temps(work, keep_split_tables=True)

            self.assertFalse((pkg_part / 'pkg').exists())
            self.assertFalse((pkg_part / 'extra.tmp').exists())
            self.assertTrue((pkg_part / 'tables' / 'shader_map.tsv').is_file())

    def test_subset_build_languages_prunes_stale_and_all_resets(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            work = root / 'work'
            work.mkdir()
            rom = _make_img(root, 'base', {
                'Data/marker.bin': b'm' * 8192,
                'Voice/Resource/USen/a.bars': b'e' * 8192,
                'Voice/Resource/JPja/a.bars': b'j' * 8192,
                'Voice/Resource/EUfr/a.bars': b'f' * 16384,
            })
            aoc = root / 'aoc'
            aoc.mkdir()
            _make_img(aoc, '0', {'Sound/English/v.wem': b'1' * 8192})
            _make_img(aoc, '1', {'Sound/Japanese/v.wem': b'2' * 8192})
            _make_img(aoc, '2', {'Sound/French/v.wem': b'3' * 8192})
            g = FakeGame(marker='Data/marker.bin')
            supported = ['en-US', 'ja', 'fr']

            out1, aoc1, _ = nsp.subset_build_languages(work, 'v0', rom, aoc, g, supported, ['en-US'])
            self.assertIn('lang_romfs', str(out1))
            self.assertEqual(len(list((work / 'lang_romfs').iterdir())), 1)
            self.assertEqual(len(list(work.glob('lang_aoc_*'))), 1)
            first_rom_dir = out1.parent
            first_aoc_dir = aoc1

            # Switch to ['ja']: old language caches must be pruned
            out2, aoc2, _ = nsp.subset_build_languages(work, 'v0', rom, aoc, g, supported, ['ja'])
            self.assertNotEqual(out2.parent, first_rom_dir)
            self.assertFalse(first_rom_dir.exists())
            self.assertTrue(out2.is_file())
            self.assertEqual(len(list((work / 'lang_romfs').iterdir())), 1)
            self.assertNotEqual(aoc2, first_aoc_dir)
            self.assertFalse(first_aoc_dir.exists())
            self.assertEqual(len(list(work.glob('lang_aoc_*'))), 1)

            # Switch back to All (None): all lang_romfs and lang_aoc_* must be removed
            out3, aoc3, _ = nsp.subset_build_languages(work, 'v0', rom, aoc, g, supported, None)
            self.assertEqual(Path(out3), rom)
            self.assertEqual(Path(aoc3), aoc)
            self.assertFalse((work / 'lang_romfs').exists())
            self.assertEqual(list(work.glob('lang_aoc_*')), [])

    def test_purge_build_artifacts_removes_caches_and_keeps_invariants(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            nsp_dir = root / 'game'
            mods_root = nsp_dir / 'mods'
            mods_root.mkdir(parents=True)
            (mods_root / 'cheat.txt').write_text('c')
            work = nsp_dir / 'build'
            work.mkdir()

            heavy_dirs = [
                'extract', 'lang_romfs', 'lang_aoc_abc', 'aoc', 'mods_stage',
                'shader', 'ipa', 'pso', 'xcode', 'xcode-ipad',
                'xcode-derived-data', 'xcode-derived-data-ipad', 'Beam.xcworkspace',
                'tools', 'font', 'app', 'resign', 'tmp', 'programs',
                'patched_v0', 'nro_v0', 'staged.app', 'signed-ipad.app',
            ]
            for d in heavy_dirs:
                p = work / d
                p.mkdir(parents=True)
                (p / 'data.bin').write_bytes(b'1234')
            for f in ('aoc.key', 'aoc.sources', 'font.key', 'ipa_programs.tsv', 'build_env.txt', 'romfs_image_path.txt'):
                (work / f).write_text('x')

            # Output placed inside work MUST be preserved
            out_inside = work / 'MyGame.ipa'
            out_inside.write_bytes(b'ipa')

            # Preserved directories & files
            for d in ('logs', 'profile', 'profile-v1', 'art', 'run/save'):
                p = work / d
                p.mkdir(parents=True)
                (p / 'keep.txt').write_text('keep')
            (work / 'facts.json').write_text('{}')

            freed = nsp.purge_build_artifacts(
                work, nsp_dir=nsp_dir, mods_root=mods_root, keep_outputs=[out_inside],
            )
            self.assertGreater(freed, 0)

            for d in heavy_dirs:
                self.assertFalse((work / d).exists(), f'expected purged: {d}')
            for f in ('aoc.key', 'aoc.sources', 'font.key', 'ipa_programs.tsv', 'build_env.txt', 'romfs_image_path.txt'):
                self.assertFalse((work / f).exists(), f'expected purged file: {f}')

            for kept in (
                work / 'logs' / 'keep.txt',
                work / 'profile' / 'keep.txt',
                work / 'profile-v1' / 'keep.txt',
                work / 'art' / 'keep.txt',
                work / 'run' / 'save' / 'keep.txt',
                work / 'facts.json',
                out_inside,
                mods_root / 'cheat.txt',
            ):
                self.assertTrue(kept.exists(), f'expected kept: {kept}')

    def test_purge_build_artifacts_keep_romfs_for_separate_mode(self):
        with tempfile.TemporaryDirectory() as td:
            work = Path(td) / 'build'
            romfs = work / 'extract' / 'v0' / 'RomFS.img'
            romfs.parent.mkdir(parents=True)
            romfs.write_bytes(b'romdata')
            exefs = work / 'extract' / 'v0' / 'ExeFS'
            exefs.mkdir()
            (exefs / 'main').write_bytes(b'code')
            (work / 'extract' / 'v1').mkdir()
            (work / 'extract' / 'v1' / 'RomFS.img').write_bytes(b'old')
            (work / 'romfs_image_path.txt').write_text(str(romfs))
            (work / 'shader').mkdir()
            (work / 'shader' / 'cas.db').write_bytes(b'cas')

            nsp.purge_build_artifacts(work, keep_romfs=romfs)

            self.assertTrue(romfs.is_file())
            self.assertTrue((work / 'romfs_image_path.txt').is_file())
            self.assertFalse(exefs.exists())
            self.assertFalse((work / 'extract' / 'v1').exists())
            self.assertFalse((work / 'shader').exists())

    def test_clean_after_build_cli_validation(self):
        args = nsp.parse_args(['--clean-after-build'])
        self.assertTrue(args.clean_after_build)
        args_no = nsp.parse_args(['--no-clean-after-build'])
        self.assertFalse(args_no.clean_after_build)
        args_def = nsp.parse_args([])
        self.assertIsNone(args_def.clean_after_build)

        with self.assertRaises(nsp.BuildError) as ctx:
            nsp.main(nsp.parse_args(['--prepare-xcode', '--clean-after-build']))
        self.assertIn('--prepare-xcode', str(ctx.exception))

        with mock.patch.object(nsp, 'apple_silicon', return_value=True):
            with self.assertRaises(nsp.BuildError) as ctx2:
                nsp.main(nsp.parse_args(['--platform', 'mac', '--clean-after-build']))
            self.assertIn('--platform mac', str(ctx2.exception))

    def test_pack_app_cleans_partial_dir_on_failure(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            out = root / 'Test.app'
            host = root / 'dmhost'; host.write_bytes(b'host')
            patched = root / 'patched'; patched.mkdir()
            (patched / 'main.patched.bin').write_bytes(b'm')
            (patched / 'main.fixups.tsv').write_text('f\n')
            romfs = root / 'romfs'; romfs.mkdir(); (romfs / 'marker.bin').write_bytes(b'r')
            msl = root / 'msl'; msl.mkdir(); (msl / 'a.metallib').write_bytes(b'l')
            tables = root / 'tables'; tables.mkdir(); (tables / 'shader_map.tsv').write_text('s\n')
            font = root / 'font'; font.mkdir(); (font / 'nintendo_ext.ttf').write_bytes(b't')

            args = pack_app.parse([
                str(out), '--host', str(host), '--patched', str(patched), '--romfs', str(romfs),
                '--msl', str(msl), '--tables', str(tables), '--font', str(font),
                '--title-id', '0100000000000000', '--name', 'Test',
            ])
            def fake_run(cmd):
                if cmd[0] == 'xcrun' and '--find' in cmd:
                    return '/usr/bin/true\n'
                if cmd[0] == 'xcrun' and '--show-sdk-path' in cmd:
                    return '/System\n'
                return 'v1\n'

            with mock.patch.object(pack_app, 'min_os', return_value='14.0'), \
                 mock.patch.object(pack_app, 'run', side_effect=fake_run), \
                 mock.patch.object(pack_app.shutil, 'which', return_value='/usr/bin/true'), \
                 mock.patch.object(pack_app, 'build_launcher', side_effect=RuntimeError('boom')):
                with self.assertRaises(RuntimeError):
                    pack_app.pack(args)

            partials = [p for p in root.iterdir() if '.partial' in p.name]
            self.assertEqual(partials, [], f'partial left behind: {partials}')

    def test_build_ipa_sh_syntax_and_exit_trap_cleans_stage(self):
        script = REPO / 'dm/ios/tools/build_ipa.sh'
        r = subprocess.run(['bash', '-n', str(script)], capture_output=True, text=True)
        self.assertEqual(r.returncode, 0, r.stderr)
        text = script.read_text(encoding='utf-8')
        self.assertIn('trap cleanup_tmp EXIT', text)


if __name__ == '__main__':
    unittest.main()
