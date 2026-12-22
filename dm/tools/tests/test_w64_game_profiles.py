"""Wave 64 Track 5 verification: all game profiles parse cleanly with game.py header,
zero OpenGL / Vulkan / ARM32 profiles are present, invalidate_wait defaults to 0
everywhere except Donkey Kong Bananza (040074A01BF12000), and all 46 newly ported
ARM64 NVN / NVN2 profiles have valid README.md notes and dm/games/README.md rows."""
from pathlib import Path
import importlib.util
import re
import sys
import unittest

REPO = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(REPO / 'dm/games'))
sys.path.insert(0, str(REPO / 'dm/tools'))
import game   # noqa: E402
import nso_match   # noqa: E402

NEW_PROFILES = (
    # Switch 1 ARM64 NVN (33)
    '010000C013C42000', '0100011005D92000', '010008501186E000', '010011600C946000',
    '01001DD020796000', '010021A0197BA000', '01002CE017D26000', '01003EF007ABA000',
    '010044700DEB0000', '010044700DEB0001', '010060F00AA70000', '0100623017A58000',
    '010063B012DC6000', '01006F40119B6000', '01007740160D4000', '01007C600EB42000',
    '010082301EC24000', '01008E100E416000', '010091801BF70000', '010099F013898000',
    '01009B2016104000', '0100AA7024094000', '0100B2301F4A8000', '0100B7D0022EE000',
    '0100BA5012E54000', '0100BC402704C000', '0100C56010FD8000', '0100CD3010AE2000',
    '0100D7B01AE58000', '0100DCD01F306000', '0100E5D00CC0C000', '0100E6300AA3A000',
    '0100FD101186C000',
    # Switch 2 ARM64 NVN2 (13)
    '0400000000010000', '040019A01E2F2001', '04006CC0223D2000', '04006FD0080B2001',
    '0400839022642001', '04008BE0262BC000', '040093D0233B0000', '0400965017338001',
    '0400B78024F7E000', '0400BBB020FF0000', '0400C460219B2000', '0400DCD01F306000',
    '0400F0E024D46000',
)

EXCLUDED_INCOMPATIBLE = (
    '01003B200B372000',   # Hyper Light Drifter (OpenGL)
    '010071400F204000',   # No More Heroes 2 (ARM32)
    '01008EF00C900000',   # The Journey Down Trilogy (OpenGL)
    '010093D00C726000',   # Downwell (OpenGL)
    '0100D1C01B5B6000',   # The Case of the Golden Idol (OpenGL)
    '0100F0400F202000',   # No More Heroes (ARM32)
    '04009B802881A000',   # Mewgenics (Vulkan)
)


class Wave64GameProfiles(unittest.TestCase):
    def test_all_profiles_parse_cleanly_and_invalidate_wait_defaults(self):
        games = game.all_games()
        self.assertGreaterEqual(len(games), 539)
        for g in games:
            hdr = game.header(g)
            if g.get('programs', ''):
                self.assertIn('#define DM_GAME_MULTI 1', hdr, g.id)
                self.assertIn('.invalidate_wait = 0', hdr, g.id)
            else:
                want = 1 if g.id == '040074A01BF12000' else 0
                self.assertIn(f'#define DM_GAME_INVALIDATE_WAIT {want}', hdr, g.id)

    def test_no_opengl_vulkan_or_arm32_profiles(self):
        games_dir = REPO / 'dm/games'
        for bad in EXCLUDED_INCOMPATIBLE:
            self.assertFalse((games_dir / bad).exists(), f'incompatible profile {bad} must be excluded')
        for gid in NEW_PROFILES:
            self.assertFalse((games_dir / gid / 'gl_capture.tsv').exists(), f'{gid}: OpenGL capture file present')
        for g in game.all_games():
            tsv = (g.dir / 'game.tsv').read_text(encoding='utf-8')
            self.assertIsNone(re.search(r'^(?:arch|graphics|gfx_api)\t', tsv, re.M), f'{g.id}: unsupported arch/graphics key')

    def test_all_new_profiles_have_readme_and_index_rows(self):
        games_dir = REPO / 'dm/games'
        readme = (games_dir / 'README.md').read_text(encoding='utf-8')
        rows = set(re.findall(r'^\| \[[^\]]+\]\(([0-9A-F]{16})/README\.md\) \| `([0-9A-F]{16})`', readme, re.M))
        for gid in NEW_PROFILES:
            d = games_dir / gid
            self.assertTrue((d / 'game.tsv').is_file(), gid)
            self.assertTrue((d / 'README.md').is_file(), gid)
            tsv = (d / 'game.tsv').read_text(encoding='utf-8')
            if not re.search(r'^program_of\t', tsv, re.M):
                self.assertIn((gid, gid), rows, f'{gid} missing from dm/games/README.md')

    def test_new_build_rows_and_match_cuts_and_flagship_preservation(self):
        # Multi-program headers work for both new SW1/SW2 bundles
        for gid in ('010044700DEB0000', '0100965017338000'):
            hdr = game.header(game.load(gid))
            self.assertIn('#define DM_GAME_MULTI 1', hdr, gid)
        # New build rows registered on existing profiles
        self.assertIn('b28817987aebb30dd74f48b5868d0847', (REPO / 'dm/games/0400486024DEC000/game.tsv').read_text(encoding='utf-8'))
        self.assertIn('b39fef373fb12154385d012aab3bc99e', (REPO / 'dm/games/010051F0207B2000/game.tsv').read_text(encoding='utf-8'))
        self.assertIn('24b7f2793553d9d274609fdd0db4b90f', (REPO / 'dm/games/0400A3A01EE4C000/game.tsv').read_text(encoding='utf-8'))
        # Crysis 3 Remastered MATCH_CUTS validates cleanly under nso_match
        p = REPO / 'dm/games/0100CD3010AE2000/patches.py'
        spec = importlib.util.spec_from_file_location('c3_patches', p)
        assert spec and spec.loader
        m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
        for rules in m.MATCH_CUTS.values():
            for rule in rules:
                nso_match.validate(rule)
        # Flagship downstream keys preserved on Bananza and Ocarina of Time
        bnz = (REPO / 'dm/games/040074A01BF12000/game.tsv').read_text(encoding='utf-8')
        for key in ('render_cond', 'invalidate_wait', 'heat_gpu_stretch', 'drs_gpu_scale', 'gpu_time_scale',
                    'upscaler_bilinear', 'clock_kick', 'present_repeat', 'replay_rt', 'frame_wg', 'upload_slots'):
            self.assertIn(f'{key}\t', bnz, key)
        oot_p = (REPO / 'dm/games/0400486024DEC000/patches.py').read_text(encoding='utf-8')
        for tok in ('FRAME_STEP_120', 'water_substeps', 'crowd_throttlers'):
            self.assertIn(tok, oot_p, tok)


if __name__ == '__main__':
    unittest.main()
