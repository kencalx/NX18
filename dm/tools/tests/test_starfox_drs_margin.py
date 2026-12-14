"""Star Fox v131072's dynamic-resolution target per preset (dm/games/0400E88025B1A000/patches.py drs_margin): the mode-1 controller's target pick at main+0xb45b97c, then
budget x (1 - DM_SF_DRS_MARGIN / 16) from the main's switch page at +0x304 (ctx.env; a main with stubs and no frame step: patch_nso.py SW_WANT / SWITCH_STATE_OFF, loader.c install_switch_page). The layout
is checked without game files, and the stub's arithmetic on a model of its four float instructions"""
import importlib.util
from pathlib import Path
import sys
import types
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from nso_asm import B   # noqa: E402

spec = importlib.util.spec_from_file_location('starfox_patches', Path(__file__).resolve().parents[2] / 'games/0400E88025B1A000/patches.py')
assert spec is not None and spec.loader is not None
patch = importlib.util.module_from_spec(spec); spec.loader.exec_module(patch)

AREA, STATE = 0x3c00000, 0xd200000


def build():
    """drs_margin against a recording context: (words emitted at AREA, {site: (words, why)}, {site: original hex}, the game switches it declares)"""
    words, puts, sites, env = [], {}, {}, []
    ctx = types.SimpleNamespace(here=lambda: AREA + 4 * len(words), emit=words.append, site=sites.__setitem__, put=lambda off, ws, why: puts.__setitem__(off, (ws, why)),
                                state=STATE, env=lambda *a: env.append(a))
    patch.drs_margin(ctx)
    return words, puts, sites, env


def model(words, n, budget, frac=0.1, ms2=2.0):
    """The controller's target after the stub: its seven words up to the site (main+0xb45b960..+0xb45b97c) and the stub's, for the instructions they hold"""
    s3, s0, s1 = budget, frac, ms2
    s0 = s3 - s0 * s3; s2 = s3 - s1; gt = s1 > 0; s2 = max(s0, s2)
    for w in words:
        if w == 0x1e20cc40: s0 = s2 if gt else s0                  # fcsel s0,s2,s0,gt
        elif w == 0xb9430610: w16 = n                              # ldr w16,[x16,#0x304]
        elif w == 0x34000070:                                      # cbz w16,back
            if not w16: break
        elif w == 0x1e03f200: s0 = w16 / 16                         # ucvtf s0,w16,#4
        elif w == 0x1f038c00: s0 = s3 - s0 * s3                     # fmsub s0,s0,s3,s3
    return s0


class Layout(unittest.TestCase):
    def test_the_context_is_asserted_and_the_site_branches_to_its_stub(self):
        words, puts, sites, env = build()
        self.assertEqual(sites, {0xb45b960: '2380462d', 0xb45b964: '213c40bd', 0xb45b968: '09d440b9', 0xb45b96c: '008c031f', 0xb45b970: '6238211e',
                                 0xb45b974: '2820201e', 0xb45b978: '0268221e', 0xb45b97c: '40cc201e'}, "the eight words from the controller's entry, before any is written")
        self.assertEqual(set(puts), {0xb45b97c})
        ws, why = puts[0xb45b97c]
        self.assertEqual(ws, [B(0xb45b97c, AREA)]); self.assertIn('as shipped', why)
        self.assertEqual(words[0], 0x1e20cc40, 'the game\'s pick first, word for word')
        self.assertEqual(words[1] & 0x9f00001f, 0x90000010, 'adrp x16 (the game switch page)')
        self.assertEqual(words[-1], B(AREA + 4 * (len(words) - 1), 0xb45b980), 'back after the site')
        self.assertFalse(any((w & 0x1f) == 17 or (w >> 5 & 0x1f) == 17 for w in words[1:-1] if w & 0x9f000000 != 0x90000000), 'x16 only')
        self.assertEqual(env, [('DM_SF_DRS_MARGIN', 0x304, 3, 1, 8)], 'a game switch, 0 or 1..8 sixteenths, Balanced (3) by default')

    def test_only_the_build_it_was_found_in(self):
        self.assertEqual(list(patch.STUBS), ['a7730d0f74d168d90422354c8317f76f'])
        self.assertIs(patch.STUBS['a7730d0f74d168d90422354c8317f76f'], patch.sf_stubs)
        self.assertTrue(patch.sf_stubs.switches, 'a switch page: this main has no frame step')
        self.assertNotEqual(patch.drs_state, patch.sw_sockmon, "its own word of the switch page, not the socket monitor's")


class Target(unittest.TestCase):
    def test_the_target_per_preset(self):
        words, *_ = build()
        budget = 1000 / 60
        self.assertAlmostEqual(model(words, 0, budget), max(budget * 0.9, budget - 2), msg='0 (Quality): the game\'s own 15 ms')
        self.assertAlmostEqual(model(words, 3, budget), budget * 0.8125, msg='3 (Balanced): 13.5 ms')
        self.assertAlmostEqual(model(words, 4, budget), budget * 0.75, msg='4 (Battery Saver): 12.5 ms')
        self.assertAlmostEqual(model(words, 3, 2 * budget), 2 * budget * 0.8125, msg='a 30 fps budget scales the same')


class Wiring(unittest.TestCase):
    def test_a_stub_only_main_gets_a_switch_page_the_host_reads(self):
        dm = Path(__file__).resolve().parents[2]
        nso = (dm / 'tools/patch_nso.py').read_text(encoding='utf-8')
        self.assertIn("f.write(f'# SWITCH_STATE_OFF", nso)
        self.assertIn('state=FS_STATE_OFF or SW_STATE_OFF', nso)
        loader = (dm / 'host/loader.c').read_text(encoding='utf-8')
        self.assertIn('else if (m->switch_state_off) install_switch_page(m);', loader)
        self.assertRegex(loader, r'if \(!dm_fps_state\)\s*\{[^}]*DM_RENDER_SCALE[^}]*state_env_apply\(ENV_START\);\s*return;\s*\}', 'written when the game starts, with no frame step')
        nvn = (dm / 'gfx/nvn/hle_nvn.c').read_text(encoding='utf-8')
        present = nvn[nvn.index('NVN(nvnQueuePresentTexture, void'):]
        present = present[:present.index('\n}\n')]
        self.assertIn('\n    dm_state_env_tick(o->presents);', present, 'ticked with no frame step too')


if __name__ == '__main__':
    unittest.main()
