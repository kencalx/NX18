"""Tests for Task 3: settings.py DM_INSTALLED_LANGS narrowing, subset_build_languages caching, --identify language reporting, and CLI --languages resolution."""
import importlib
import os
from pathlib import Path
import struct
import subprocess
import sys
import tempfile
import unittest

REPO = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(REPO / 'scripts'))
sys.path.insert(0, str(REPO / 'dm/games'))
sys.path.insert(0, str(REPO / 'dm/tools'))

nsp = importlib.import_module('build_ipa_from_nsp')
import nacp   # noqa: E402
import romfs_image   # noqa: E402
import settings   # noqa: E402


def _make_nacp(path: Path, langs: list[str], title: str = 'Test Game', version: str = '1.0.0') -> Path:
    buf = bytearray(0x4000)
    t = title.encode('utf-8')
    buf[0:len(t)] = t
    flag = 0
    order = [c for c, _ in nacp.LANGUAGES]
    for c in langs:
        flag |= 1 << order.index(c)
    struct.pack_into('<I', buf, 0x302C, flag)
    v = version.encode('utf-8')
    buf[0x3060:0x3060 + len(v)] = v
    path.write_bytes(bytes(buf))
    return path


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


class BuildLanguagesTest(unittest.TestCase):
    def test_settings_py_narrows_and_hides_single_language(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            patched = root / 'patched'
            patched.mkdir()
            ctrl = _make_nacp(root / 'control.nacp', ['en-US', 'ja', 'fr', 'de'])

            def run_build(env_extra: dict[str, str]):
                saved = {k: os.environ.get(k) for k in ('GFXAPI', 'SETTINGS_PLATFORM', 'DM_LANG', 'DM_INSTALLED_LANGS')}
                try:
                    os.environ['GFXAPI'] = 'nvn'
                    os.environ['SETTINGS_PLATFORM'] = 'ios'
                    for k in ('DM_LANG', 'DM_INSTALLED_LANGS'):
                        os.environ.pop(k, None)
                    os.environ.update(env_extra)
                    return settings.build('010015100B514000', str(patched), str(ctrl))
                finally:
                    for k, v in saved.items():
                        if v is None:
                            os.environ.pop(k, None)
                        else:
                            os.environ[k] = v

            # Two installed languages -> row shown with exactly those two options
            d2 = run_build({'DM_LANG': 'ja', 'DM_INSTALLED_LANGS': 'en-US,ja'})
            row = next((s for s in d2['settings'] if s['env'] == 'DM_LANG'), None)
            self.assertIsNotNone(row)
            assert row is not None
            self.assertEqual([o[0] for o in row['options']], ['en-US', 'ja'])
            self.assertEqual(row['default'], 'ja')

            # Single installed language -> row hidden (languages>1 false)
            d1 = run_build({'DM_LANG': 'ja', 'DM_INSTALLED_LANGS': 'ja'})
            self.assertIsNone(next((s for s in d1['settings'] if s['env'] == 'DM_LANG'), None))

            # Disjoint DM_INSTALLED_LANGS -> falls back to full control.nacp languages
            df = run_build({'DM_LANG': 'en-US', 'DM_INSTALLED_LANGS': 'pl'})
            row_f = next((s for s in df['settings'] if s['env'] == 'DM_LANG'), None)
            self.assertIsNotNone(row_f)
            assert row_f is not None
            self.assertEqual([o[0] for o in row_f['options']], ['en-US', 'ja', 'fr', 'de'])

    def test_subset_build_languages_caches_and_preserves_sources(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            work = root / 'work'
            work.mkdir()
            romfs_src = _make_img(root, 'RomFS', {
                'Voice/Resource/USen/a.bars': b'E' * 8192,
                'Voice/Resource/JPja/a.bars': b'J' * 8192,
                'Voice/Resource/EUfr/a.bars': b'F' * 16384,
                'Data/core.bin': b'C' * 8192,
            })
            aoc_dir = work / 'aoc'
            aoc_dir.mkdir()
            _make_img(aoc_dir, '0', {'Sound/Japanese/v.wem': b'J' * 8192})
            _make_img(aoc_dir, '1', {'Sound/French/v.wem': b'F' * 8192})

            class DummyGame:
                id = '010015100B514000'
                def get(self, k, default=None):
                    return {'romfs_marker': 'Data/core.bin', 'lang_trim': 'auto'}.get(k, default)
                def pairs(self, k):
                    return []

            g = DummyGame()
            supported = ['en-US', 'ja', 'fr']
            p_romfs, p_aoc, stats = nsp.subset_build_languages(work, 'v0', romfs_src, aoc_dir, g, supported, ['en-US', 'ja'])
            self.assertNotEqual(p_romfs, romfs_src)
            self.assertEqual(stats['dropped_files'], 1)
            self.assertEqual(stats['dropped_dlc'], 1)
            # Originals untouched
            self.assertIn('Voice/Resource/EUfr/a.bars', romfs_image.read_index(str(romfs_src)))
            self.assertTrue((aoc_dir / '1.img').is_file())
            # Filtered outputs omit French RomFS file and French voice DLC
            self.assertNotIn('Voice/Resource/EUfr/a.bars', romfs_image.read_index(str(p_romfs)))
            self.assertTrue((p_aoc / '0.img').is_file())
            self.assertFalse((p_aoc / '1.img').exists())

            # Second call reuses cached spliced image without rewriting
            st1 = os.stat(p_romfs)
            p_romfs2, p_aoc2, stats2 = nsp.subset_build_languages(work, 'v0', romfs_src, aoc_dir, g, supported, ['en-US', 'ja'])
            st2 = os.stat(p_romfs2)
            self.assertEqual(p_romfs2, p_romfs)
            self.assertEqual(p_aoc2, p_aoc)
            self.assertEqual((st1.st_ino, st1.st_mtime_ns), (st2.st_ino, st2.st_mtime_ns))
            self.assertTrue(stats2.get('reused'))

    def test_identify_language_summary_from_manifest_and_nacp(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            ctrl = _make_nacp(root / 'control.nacp', ['en-US', 'ja', 'fr'])
            manifest = root / 'romfs_manifest.tsv'
            manifest.write_text(
                nsp.MANIFEST_HEAD
                + 'Voice/Resource/USen/a.bars\t10000\t00\n'
                + 'Voice/Resource/JPja/a.bars\t20000\t00\n'
                + 'Voice/Resource/EUfr/a.bars\t30000\t00\n'
                + 'Data/core.bin\t50000\t00\n',
                encoding='utf-8',
            )
            langs, lbytes, lshared = nsp.identify_languages_info(ctrl, manifest, prof=None)
            self.assertEqual(langs, ['en-US', 'ja', 'fr'])
            self.assertEqual(lbytes, {'en-US': 10000, 'ja': 20000, 'fr': 30000})
            self.assertEqual(lshared, {})

    def test_shader_groups_broad_roots_do_not_disable_trimming(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            ctrl = _make_nacp(root / 'control.nacp', ['en-US', 'fr'])
            manifest = root / 'romfs_manifest.tsv'
            manifest.write_text(
                nsp.MANIFEST_HEAD
                + 'SoundData/Voice/USen/a.bars\t12000\t00\n'
                + 'SoundData/Voice/EUfr/a.bars\t15000\t00\n'
                + 'Data/Fallout4 - Voices_en.ba2\t30000\t00\n'
                + 'Data/Fallout4 - Voices_fr.ba2\t35000\t00\n'
                + 'Data/Fallout4 - Shaders.ba2\t40000\t00\n',
                encoding='utf-8',
            )
            class BroadShaderGroupsProfile:
                id = '0100000000010000'
                def get(self, k, default=None):
                    return {'romfs_marker': 'Data/core.bin', 'lang_trim': 'auto', 'shader_groups': '/=romfs /Data/=data /SoundData/=sounddata'}.get(k, default)
                def pairs(self, k):
                    return [('/', 'romfs'), ('/Data/', 'data'), ('/SoundData/', 'sounddata')] if k == 'shader_groups' else []

            prof = BroadShaderGroupsProfile()
            langs, lbytes, _ = nsp.identify_languages_info(ctrl, manifest, prof=prof)
            self.assertEqual(langs, ['en-US', 'fr'])
            self.assertEqual(lbytes, {'en-US': 42000, 'fr': 50000})

    def test_subset_excludes_dropped_dlc_sidecars_and_leftovers_cleanup(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            work = root / 'work'
            ex = work / 'extract' / 'v0'
            ex.mkdir(parents=True)
            romfs_src = _make_img(ex, 'RomFS', {
                'Data/core.bin': b'C' * 8192,
                'Voice/Resource/USen/a.bars': b'U' * 8192,
                'Voice/Resource/EUfr/a.bars': b'F' * 8192,
            })
            aoc_dir = work / 'aoc'
            aoc_dir.mkdir()
            _make_img(aoc_dir, '0', {'Sound/Japanese/v.wem': b'J' * 8192})
            (aoc_dir / '0.img.inputs.json').write_text('{"ok":true}\n', encoding='utf-8')
            _make_img(aoc_dir, '1', {'Sound/French/v.wem': b'F' * 8192})
            (aoc_dir / '1.img.inputs.json').write_text('{"ok":true}\n', encoding='utf-8')

            class DummyGame:
                id = '010015100B514000'
                def get(self, k, default=None):
                    return {'romfs_marker': 'Data/core.bin', 'lang_trim': 'auto'}.get(k, default)
                def pairs(self, k):
                    return []

            p_romfs, p_aoc, _ = nsp.subset_build_languages(work, 'v0', romfs_src, aoc_dir, DummyGame(), ['en-US', 'ja', 'fr'], ['en-US', 'ja'])
            self.assertTrue((p_aoc / '0.img').is_file())
            self.assertTrue((p_aoc / '0.img.inputs.json').is_file())
            self.assertFalse((p_aoc / '1.img').exists())
            self.assertFalse((p_aoc / '1.img.inputs.json').exists())

            # extracted_leftovers cleans lang_romfs + lang_aoc_* unless separate mode keeps lang_romfs
            left_bundled = set(nsp.extracted_leftovers(ex, work, {}))
            self.assertIn(work / 'lang_romfs', left_bundled)
            self.assertIn(p_aoc, left_bundled)
            left_sep = set(nsp.extracted_leftovers(ex, work, {}, keep_lang_romfs=True))
            self.assertNotIn(work / 'lang_romfs', left_sep)
            self.assertIn(p_aoc, left_sep)

    def test_stage_resources_uses_romfs_data_dir_for_html_and_jit(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            ex_dir = root / 'extract' / 'v0'
            (ex_dir / 'html').mkdir(parents=True)
            (ex_dir / 'html' / 'guide.txt').write_text('guide', encoding='utf-8')
            (ex_dir / 'jit').mkdir(parents=True)
            (ex_dir / 'jit' / 'jit.img').write_bytes(b'JIT')
            lang_dir = root / 'lang_romfs' / 'v0_abc123'
            romfs_trimmed = _make_img(lang_dir, 'RomFS', {'Data/core.bin': b'C' * 8192})
            ios_dir = root / 'ios'
            (ios_dir / 'Gen').mkdir(parents=True)
            (ios_dir / 'Gen' / 'dm.xcconfig').write_text('', encoding='utf-8')
            sh_dir = root / 'shaders' / 'b-test'
            sh_dir.mkdir(parents=True)
            chain_h = REPO / 'dm/gfx/nvn/dmsh_chain.h'
            env = dict(os.environ, GAME='010015100B514000', ROMFS_DATA_DIR=str(ex_dir))
            r = subprocess.run(
                [sys.executable, str(REPO / 'dm/ios/tools/gen_resources.py'),
                 str(ios_dir), str(romfs_trimmed), 'Data/core.bin', str(sh_dir), 'b-test', '', str(root / 'dd'), str(chain_h)],
                env=env, capture_output=True, text=True,
            )
            self.assertEqual(r.returncode, 0, r.stderr)
            res_env = (ios_dir / 'Gen' / 'resources.env').read_text(encoding='utf-8')
            self.assertIn(f'DM_RESOURCE_DATA_DIR={ex_dir.resolve()}', res_env)
            build_sh = (REPO / 'dm/ios/tools/build_ipa.sh').read_text(encoding='utf-8')
            self.assertIn('ROMFS_DATA_DIR=', build_sh)
            self.assertNotIn('$(dirname "$ROMFS")/jit', build_sh)
            self.assertNotIn('$(dirname "$ROMFS")/html', build_sh)
            self.assertNotIn('$(dirname "$ROMFS")/icon.jpg', build_sh)

    def test_identify_languages_info_includes_voice_dlc_bytes(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            ctrl = _make_nacp(root / 'control.nacp', ['en-US', 'ja'])
            manifest = root / 'romfs_manifest.tsv'
            manifest.write_text(nsp.MANIFEST_HEAD + 'Data/core.bin\t10000\t00\n', encoding='utf-8')
            aoc_dir = root / 'aoc'
            aoc_dir.mkdir()
            img_ja = _make_img(aoc_dir, '0', {'Voice/JPja/dialog.wem': b'J' * 16384})
            langs, lbytes, _ = nsp.identify_languages_info(ctrl, manifest, prof=None, aoc_imgs=[img_ja])
            self.assertEqual(langs, ['en-US', 'ja'])
            self.assertGreaterEqual(lbytes.get('ja', 0), img_ja.stat().st_size)

    def test_cli_parse_languages_and_explicit_dash_l_interaction(self):
        args = nsp.parse_args(['/tmp/fake', '--languages', 'en-US,ja'])
        self.assertEqual(args.languages, 'en-US,ja')
        # Explicit -l fr alongside --languages en-US,ja keeps fr in installed_langs so boot lang is never stripped
        lang, installed = nsp.resolve_build_languages('fr', True, 'en-US,ja', ['en-US', 'ja', 'fr', 'de'])
        self.assertEqual(lang, 'fr')
        self.assertEqual(installed, ['en-US', 'ja', 'fr'])
        # Without explicit -l, first language in --languages becomes default DM_LANG
        lang2, installed2 = nsp.resolve_build_languages('', False, 'ja,en-US', ['en-US', 'ja', 'fr'])
        self.assertEqual(lang2, 'ja')
        self.assertEqual(installed2, ['ja', 'en-US'])
        # Disjoint --languages falls back to all (installed = None)
        lang3, installed3 = nsp.resolve_build_languages('', False, 'en-US', ['ja'])
        self.assertEqual(lang3, 'ja')
        self.assertIsNone(installed3)


if __name__ == '__main__':
    unittest.main()
