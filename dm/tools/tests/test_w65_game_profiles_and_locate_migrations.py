"""W65-5 tests: OOT pass_compute pairs, P5R render_cond, 5 fresh Switch 2 / NVN profiles,
version-independent 'locate' & Monolith Soft patches.py migrations, flagship preservation,
pure LF line endings, and zero DM_* switch drift."""
import gzip
import importlib.util
from pathlib import Path
import re
import subprocess
import sys
import unittest

REPO = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(REPO / 'dm/games'))
sys.path.insert(0, str(REPO / 'dm/tools'))
sys.path.insert(0, str(REPO / 'dm/gfx/tools'))

import dmsh_chain   # noqa: E402
import docs_patches   # noqa: E402
import game   # noqa: E402
import monolith_fps   # noqa: E402
import monolith_region   # noqa: E402
import nso_match   # noqa: E402

FRESH_PROFILES = (
    '0400A00019DE0000',   # Hades II - Nintendo Switch 2 Edition 1.0.132876
    '0400B78024F7E000',   # Resident Evil Village Gold Edition 1.1.0
    '01008E100E416000',   # PowerSlave Exhumed 1.0.1624 (NVN)
    '0100BC402704C000',   # Eternal Palace Sakura 1.0.1
    '0400F0E024D46000',   # Lies of P: Complete Edition 1.13.0 (60 fps)
)

MIGRATED_LOCATE_TIDS = (
    '010003402954C000',   # GRIME II
    '010029B0118E8000',   # Need For Speed Hot Pursuit Remastered
    '010038B015560000',   # FINAL FANTASY TACTICS - The Ivalice Chronicles
    '0100453019AA8000',   # Xenoblade Chronicles X: Definitive Edition (Monolith)
    '01004AB00A260000',   # DARK SOULS: REMASTERED
    '010055D009F78000',   # Fire Emblem: Three Houses
    '01006A800016E000',   # Super Smash Bros. Ultimate (merged with NX18 opus_poll STUBS)
    '01006BB00C6F0000',   # The Legend of Zelda: Link's Awakening
    '01006E001823C000',   # Sonic Racing: CrossWorlds
    '010074F013262000',   # Xenoblade Chronicles 3 (Monolith)
    '01008DD013200000',   # Ori and the Will of the Wisps
    '0100A7C01B792000',   # Minecraft Dungeons II
    '0100ACD0163D0000',   # Batman: Arkham Knight
    '0100B7C00933A000',   # Pikmin 4
    '0100CE4010AAC000',   # FINAL FANTASY CRYSTAL CHRONICLES Remastered Edition
    '0100DE501433A000',   # Tetris Effect: Connected
    '0100ED7012DB2000',   # ROMANCE OF THE THREE KINGDOMS XIV
    '0100F43008C44000',   # Pokemon Legends: Z-A
)


def _load_patches(tid):
    path = REPO / 'dm/games' / tid / 'patches.py'
    spec = importlib.util.spec_from_file_location(f'w65_patches_{tid}', path)
    assert spec and spec.loader
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


class LiveGameplayProfileFixesTests(unittest.TestCase):
    def test_oot_pass_compute_pairs_and_schema(self):
        p = REPO / 'dm/games/0400486024DEC000/pass_compute.tsv'
        lines = p.read_text(encoding='utf-8').splitlines()
        data_lines = [ln for ln in lines if ln.strip() and not ln.lstrip().startswith('#')]
        for ln in data_lines:
            self.assertRegex(ln, r'^[0-9a-f]{16}\t[0-9a-f]{16}$', f'invalid pass_compute row: {ln!r}')
        self.assertEqual(data_lines, sorted(set(data_lines)), 'pass_compute.tsv rows should be unique and sorted')

        parsed = dmsh_chain.table_pairs(p)
        expected_new = {
            ('a5b1bd74e47458d7', 'a4200b53be47212c'),
            ('e7f1ba1acd977f3b', 'ffa519ea4929a3e5'),
            ('37b2119674ef129c', 'e1d2adc0e26f913a'),
        }
        expected_existing = {
            ('1ee6c743fea2ad9c', 'b2ec7669e90a4d33'),
            ('37b2119674ef129c', '9aa7f545bb5abcae'),
            ('37b2119674ef129c', 'd9ea345e8318e542'),
            ('5ee205b5ac8e9bdc', 'ffa519ea4929a3e5'),
            ('bd7193599471c6c0', 'b2ec7669e90a4d33'),
            ('cd8480cd648acaee', '52becc0fce02b6a2'),
        }
        self.assertTrue(expected_new <= parsed, f'missing new OOT pairs: {expected_new - parsed}')
        self.assertTrue(expected_existing <= parsed, f'missing existing OOT pairs: {expected_existing - parsed}')
        self.assertEqual(len(parsed), 9)

        oot = game.load('0400486024DEC000')
        self.assertTrue(expected_new <= dmsh_chain.pc_pairs(oot))

    def test_p5r_render_cond_enabled_and_existing_keys_preserved(self):
        p5r = game.load('01005CA01580E000')
        self.assertEqual(p5r.get('render_cond'), 'on')
        hdr = game.header(p5r)
        self.assertIn('#define DM_GAME_RENDER_COND 1', hdr)
        self.assertIn('#define DM_GAME_PRESENT_TRIM 60', hdr)
        self.assertIn('#define DM_GAME_PRESENT_CHOICE 2', hdr)
        self.assertIn('#define DM_GAME_MEM_USED 0x4c00000ull', hdr)
        for key in (
            'title_id', 'program_id', 'name', 'ipa', 'app_category', 'pad_layout',
            'present_trim', 'build', 'package', 'shader_versions', 'modules',
            'romfs_marker', 'zip_store', 'mem_reserve', 'mem_alias', 'mem_stack',
            'app_pool', 'sys_resource', 'shader_groups', 'shader_note',
            'depth_mode', 'mem_used', 'present_interval_choice', 'render_cond',
        ):
            self.assertTrue(p5r.values(key), f'P5R missing key {key}')


class FreshSwitch2AndNvnProfilesTests(unittest.TestCase):
    def test_five_fresh_profiles_load_and_index(self):
        readme = (REPO / 'dm/games/README.md').read_text(encoding='utf-8')
        index_rows = set(re.findall(r'^\| \[[^\]]+\]\(([0-9A-F]{16})/README\.md\) \| `([0-9A-F]{16})`', readme, re.M))
        for tid in FRESH_PROFILES:
            d = REPO / 'dm/games' / tid
            self.assertTrue((d / 'game.tsv').is_file(), tid)
            self.assertTrue((d / 'README.md').is_file(), tid)
            self.assertIn((tid, tid), index_rows, f'{tid} missing from dm/games/README.md')
            g = game.load(tid)
            hdr = game.header(g)
            self.assertIn(f'#define DM_GAME_ID "{tid}"', hdr)
            self.assertIn(f'#define DM_GAME_PROGRAM_ID 0x{tid}ull', hdr)

    def test_profile_specific_settings_and_manifests(self):
        # Hades II Switch 2 Edition (new in W65-5)
        hades2 = game.load('0400A00019DE0000')
        self.assertEqual(hades2.get('pad_layout'), 'full')
        self.assertEqual(hades2.int('mem_reserve'), 0x270000000)
        self.assertEqual(hades2.int('app_pool'), 0x240000000)
        self.assertEqual(hades2.int('sys_resource'), 0)
        self.assertIn('#define DM_GAME_PAD_LAYOUT 1', game.header(hades2))
        hades_rows = gzip.decompress((hades2.dir / 'pso_manifest.tsv.gz').read_bytes()).decode('utf-8').splitlines()
        self.assertGreaterEqual(len([r for r in hades_rows if r.startswith('R\t')]), 30)

        # Resident Evil Village Gold Edition
        rev = game.load('0400B78024F7E000')
        self.assertEqual(rev.int('mem_alias'), 0x118000000)
        self.assertEqual(rev.get('depth_mode'), 'zero')

        # PowerSlave Exhumed (NVN renderer + updated prewarm manifest)
        ps = game.load('01008E100E416000')
        self.assertEqual(ps.get('game_args'), '-setvar r_rhirenderfamily nvn')
        self.assertEqual(ps.get('depth_mode'), 'zero')
        ps_rows = gzip.decompress((ps.dir / 'pso_manifest.tsv.gz').read_bytes()).decode('utf-8').splitlines()
        self.assertGreaterEqual(len([r for r in ps_rows if r.startswith('R\t')]), 16)

        # Eternal Palace Sakura
        eps = game.load('0100BC402704C000')
        self.assertEqual(eps.get('depth_mode'), 'zero')
        self.assertEqual(eps.int('sys_resource'), 0x1000000)

        # Lies of P: Complete Edition (60 fps shared Unreal limiter)
        lop = game.load('0400F0E024D46000')
        self.assertEqual(lop.get('fps_target'), '60')
        self.assertIn('#define DM_GAME_FPS_TARGET 60', game.header(lop))


class LocateAndMonolithMigrationsTests(unittest.TestCase):
    def test_all_migrated_patches_validate_cleanly(self):
        for tid in MIGRATED_LOCATE_TIDS:
            mod = _load_patches(tid)
            match_cuts = getattr(mod, 'MATCH_CUTS', {})
            match_stubs = getattr(mod, 'MATCH_STUBS', {})
            self.assertTrue(match_cuts or match_stubs, f'{tid}: expected MATCH_CUTS or MATCH_STUBS')
            found_locate = False

            for module_name, rules in match_cuts.items():
                self.assertIn(module_name, game.load(tid).words('modules'), f'{tid}: unknown module {module_name}')
                for rule in rules:
                    nso_match.validate(rule)
                    if 'locate' in rule:
                        self.assertTrue(callable(rule['locate']), tid)
                        found_locate = True

            for module_name, rules in match_stubs.items():
                self.assertIn(module_name, game.load(tid).words('modules'), f'{tid}: unknown module {module_name}')
                for rule in rules:
                    self.assertIsInstance(rule.get('fps_required', False), bool, tid)
                    stripped = {k: v for k, v in rule.items() if k != 'fps_required'}
                    nso_match.validate_stub(stripped)
                    if 'locate' in rule:
                        self.assertTrue(callable(rule['locate']), tid)
                        self.assertTrue(callable(rule['stub']), tid)
                        found_locate = True

            self.assertTrue(found_locate, f'{tid}: expected at least one structural locate rule')
            self.assertTrue(getattr(mod, 'BINDING', None), f'{tid}: missing BINDING')
            for entry in mod.BINDING:
                self.assertIsNone(docs_patches.binding_error(entry, own=True), f'{tid}: invalid BINDING {entry!r}')

    def test_monolith_titles_use_shared_monolith_helpers(self):
        for tid in ('0100453019AA8000', '010074F013262000'):
            mod = _load_patches(tid)
            self.assertEqual(mod.MATCH_CUTS['main'][0]['locate'], monolith_region.locate_compact_region_and_arena, tid)
            self.assertTrue(mod.MATCH_STUBS['main'][0].get('fps_required'), tid)
            self.assertIs(mod.locate_interval_setter, monolith_fps.locate_interval_setter, tid)

        # XC3 preserves NX18 3.0.0 build row & pass_lr_skip in game.tsv; XCX preserves mem_map_limit
        xc3_tsv = (REPO / 'dm/games/010074F013262000/game.tsv').read_text(encoding='utf-8')
        self.assertIn('53c172986a67666338092fde550dc058', xc3_tsv)
        self.assertIn('pass_lr_skip\t', xc3_tsv)
        xcx_tsv = (REPO / 'dm/games/0100453019AA8000/game.tsv').read_text(encoding='utf-8')
        self.assertIn('mem_map_limit\ton', xcx_tsv)

    def test_flagship_downstream_hooks_preserved(self):
        # Smash Ultimate: structural MATCH_CUTS merged with preserved NX18 DM_SMASH_OPUS_POLL_US STUBS
        smash = _load_patches('01006A800016E000')
        self.assertIn('locate', smash.MATCH_CUTS['main'][0])
        self.assertIn('21450c647b8c5940ed5b68218ea128fd', smash.STUBS)
        self.assertTrue(getattr(smash.STUBS['21450c647b8c5940ed5b68218ea128fd'], 'switches', False))
        smash_src = (REPO / 'dm/games/01006A800016E000/patches.py').read_text(encoding='utf-8')
        self.assertIn('DM_SMASH_OPUS_POLL_US', smash_src)

        # Ocarina of Time: flagship game.tsv keys & patches.py hooks preserved
        oot_tsv = (REPO / 'dm/games/0400486024DEC000/game.tsv').read_text(encoding='utf-8')
        for tok in ('ghost_table\t', 'pool_ids_8k\t', 'render_cond\ton', 'replay_rt\ton', 'frame_wg\ton', 'upload_slots\t'):
            self.assertIn(tok, oot_tsv, f'OOT game.tsv missing {tok}')
        oot_src = (REPO / 'dm/games/0400486024DEC000/patches.py').read_text(encoding='utf-8')
        for tok in ('X18_RENAME', 'FRAME_STEP_120', 'water_substeps', 'crowd_throttlers', 'DM_OOT_CROWD', 'DM_OOT_PRESENT_NOWAIT'):
            self.assertIn(tok, oot_src, f'OOT patches.py missing {tok}')

        # Breath of the Wild: ctx.live_scale and DM_BOTW_* preserved
        botw_src = (REPO / 'dm/games/01007EF00011E000/patches.py').read_text(encoding='utf-8')
        for tok in ('ctx.live_scale = 1', 'DM_BOTW_SHADOW', 'DM_SCREEN_ASPECT'):
            self.assertIn(tok, botw_src, f'BOTW patches.py missing {tok}')

        # Fire Emblem Fortune's Weave: DM_FE_* STUBS preserved
        fe_src = (REPO / 'dm/games/04007EF01F8AE000/patches.py').read_text(encoding='utf-8')
        for tok in ('DM_FE_FIXED_STEP', 'DM_FE_CLOTH_30HZ', 'DM_FE_DLSS_3X'):
            self.assertIn(tok, fe_src, f'FEFW patches.py missing {tok}')

        # Mario Kart World: claim_yield / DM_MKW_YIELD_MASK preserved
        mkw_src = (REPO / 'dm/games/0400C3F00006E000/patches.py').read_text(encoding='utf-8')
        for tok in ('claim_yield', 'DM_MKW_YIELD_MASK'):
            self.assertIn(tok, mkw_src, f'MKW patches.py missing {tok}')


class HygieneTests(unittest.TestCase):
    def test_pure_lf_and_env_switches_check(self):
        text_files = [
            REPO / 'dm/games/0400486024DEC000/pass_compute.tsv',
            REPO / 'dm/games/01005CA01580E000/game.tsv',
            REPO / 'dm/games/0400A00019DE0000/game.tsv',
            REPO / 'dm/games/0400A00019DE0000/README.md',
            REPO / 'dm/games/0400B78024F7E000/README.md',
            REPO / 'dm/games/README.md',
            REPO / 'dm/tools/tests/test_w65_game_profiles_and_locate_migrations.py',
        ] + [REPO / 'dm/games' / tid / 'patches.py' for tid in MIGRATED_LOCATE_TIDS]
        for path in text_files:
            self.assertNotIn(b'\r', path.read_bytes(), f'{path} contains CR byte')

        res = subprocess.run(
            [sys.executable, str(REPO / 'dm/tools/env_switches.py'), '--check'],
            cwd=str(REPO),
            capture_output=True,
            text=True,
        )
        self.assertEqual(res.returncode, 0, res.stderr + res.stdout)


if __name__ == '__main__':
    unittest.main()
