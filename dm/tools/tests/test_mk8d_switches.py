"""Mario Kart 8 Deluxe's Ultrawide stubs (dm/games/0100152000022000/patches.py ultrawide, DM_MK8D_UW_NATIVE under DM_MOD_ULTRAWIDE) and the mod's records they carry (game_mods.py MOD_NATIVE; NX18-X2.0 s1-ghidra-2026-11-29.md C2). Its layout, ENV rows and asserted words are checked without game files (the stub against its own word table); on an arm64 Mac its arithmetic runs natively."""
import importlib.util
from pathlib import Path
import platform
import shutil
import struct
import subprocess
import sys
import tempfile
import types
import unittest

TOOLS = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(TOOLS))
import game_mods as gm  # noqa: E402


def load(tid):
    spec = importlib.util.spec_from_file_location(f'p_{tid}', TOOLS.parent / f'games/{tid}/patches.py')
    assert spec is not None and spec.loader is not None
    m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m); return m


mk8d = load('0100152000022000')
AREA, STATE = 0x7f10000, 0x7f00000


def build(fn, text):
    """Run a STUBS function against a recording context; text: {offset: word} the asserted words read from (orig_words)"""
    words, puts, sites, envs = [], {}, {}, []
    def orig(off, n): return [text[off + 4 * i] for i in range(n)]
    ctx = types.SimpleNamespace(here=lambda: AREA + 4 * len(words), emit=words.append, site=sites.__setitem__, put=lambda off, ws, why: puts.__setitem__(off, (ws, why)),
                                address=lambda off: 0, state=STATE, env=lambda *a: envs.append(a), area=lambda a: None, orig_words=orig)
    fn(ctx)
    return words, puts, sites, envs


def target(frm, w):
    assert w & 0x7c000000 == 0x14000000
    return frm + ((((w & 0x3ffffff) ^ 0x2000000) - 0x2000000) * 4)


def at(words, a): return words[(a - AREA) // 4]


def mk8d_text():
    return dict(mk8d.uw_context)


class MK8D(unittest.TestCase):
    def test_layout(self):
        words, puts, sites, envs = build(mk8d.mk8d_stubs, mk8d_text())
        self.assertTrue(mk8d.mk8d_stubs.switches)
        self.assertEqual(envs, [('DM_MOD_ULTRAWIDE', 0x300, 0, 1, 1), ('DM_MK8D_UW_NATIVE', 0x304, 1, 1, 1)], 'Ultrawide off by default; native on')
        self.assertEqual(sites, {mk8d.aspect_site: '2018201e', mk8d.hud_site: struct.pack('<I', mk8d.BL(mk8d.hud_site, mk8d.memcpy_plt)).hex(), mk8d.fn_entry: 'ff0305d1'})
        (b,), _ = puts[mk8d.aspect_site]; a = target(mk8d.aspect_site, b)
        self.assertEqual(at(words, a), 0x1e201820, 'the fdiv first'); self.assertEqual(target(a + 32, at(words, a + 32)), mk8d.aspect_site + 4)
        (b,), _ = puts[mk8d.hud_site]; h = target(mk8d.hud_site, b)
        self.assertEqual(target(h, at(words, h) & ~0x80000000 | 0x14000000), mk8d.memcpy_plt, 'the memcpy still runs'); self.assertEqual(target(h + 32, at(words, h + 32)), mk8d.hud_site + 4)
        (b,), _ = puts[mk8d.fn_entry]; e = target(mk8d.fn_entry, b)
        self.assertEqual([at(words, e + 4 * i) for i in (5, 6)], [0xd65f03c0, 0xd10503ff]); self.assertEqual(target(e + 28, at(words, e + 28)), mk8d.fn_entry + 4)
        bad = mk8d_text(); bad[0x6b59fc] ^= 1
        with self.assertRaises(AssertionError): build(mk8d.mk8d_stubs, bad)

    def test_scales_are_the_adapted_mods(self):   # the picture the packed mod gives: its camera scale and HUD scale against 16:9 set to the iPhone's shape by adapt_aspect
        def f(bits): return struct.unpack('<f', struct.pack('<I', bits))[0]
        self.assertEqual(mk8d.camera_scale, gm._bits(gm.DEVICE_ASPECT / gm.WIDE16))
        self.assertEqual(mk8d.hud_scale, gm._bits(gm.WIDE16 / gm.DEVICE_ASPECT))
        # Synthetic records of the same shape as an ultrawide mod's (none of a mod's bytes): a 32-bit and a 64-bit register built by movz / movk with a 21:9 view's scale against
        # 16:9 and its inverse, which adapt_aspect sets as it sets any ultrawide shape's
        def movzk(rd, v, sf): b = gm._bits(v); return struct.pack('<2I', (0xd2800000 if sf else 0x52800000) | (b & 0xffff) << 5 | rd, (0xf2a00000 if sf else 0x72a00000) | (b >> 16) << 5 | rd)
        rep = []
        out = gm.adapt_aspect([(0x100 + 0x1000, movzk(9, (21 / 9) / gm.WIDE16, 0)), (0x100 + 0x2000, movzk(3, gm.WIDE16 / (21 / 9), 1))], 'mod', rep)
        cam = (struct.unpack_from('<I', out[0][1], 0)[0] >> 5 & 0xffff) | (struct.unpack_from('<I', out[0][1], 4)[0] >> 5 & 0xffff) << 16
        hud = (struct.unpack_from('<I', out[1][1], 0)[0] >> 5 & 0xffff) | (struct.unpack_from('<I', out[1][1], 4)[0] >> 5 & 0xffff) << 16
        self.assertEqual((cam, hud), (mk8d.camera_scale, mk8d.hud_scale), 'the stubs\' constants are what the NSP script makes of the mod\'s')
        self.assertAlmostEqual(f(mk8d.camera_scale) * f(mk8d.hud_scale), 1.0, places=6)

    def test_native_split(self):   # the mod's 11 records at its four places all left out and carried; a record elsewhere kept
        ranges, why = mk8d.MOD_NATIVE[mk8d.uw_build]['ultrawide']
        recs = [(0x100 + o, b'\0' * 4) for o in (0x3cd314, 0x8baae8, 0x8baaec, 0x8baaf8, 0xafee4c, 0xafee50, 0xafee54, 0xafee58, 0xafee5c, 0xafee60, 0xafee64)]
        mod = types.SimpleNamespace(build_id=bytes.fromhex(mk8d.uw_build) + bytes(16))
        plan = {'main': [gm.Item('uw', list(recs), 'mod')]}; report, carried = [], []
        gm._native_split(plan, {'main': (None, mod)}, {mk8d.uw_build: (ranges, why)}, report, carried)
        self.assertEqual((plan, carried), ({}, ['main'])); self.assertIn('11 of its 11 records left out, carried by', report[0])
        plan = {'main': [gm.Item('uw', list(recs) + [(0x100 + 0x400000, b'\1\2\3\4')], 'mod')]}; carried = []
        gm._native_split(plan, {'main': (None, mod)}, {mk8d.uw_build: (ranges, why)}, [], carried)
        self.assertEqual([r[0] for r in plan['main'][0].records], [0x100 + 0x400000], 'a record outside the ranges is written as before')
        other = types.SimpleNamespace(build_id=bytes(32)); plan = {'main': [gm.Item('uw', list(recs), 'mod')]}; carried = []
        gm._native_split(plan, {'main': (None, other)}, {mk8d.uw_build: (ranges, why)}, [], carried)
        self.assertEqual((len(plan['main'][0].records), carried), (11, []), 'another build: untouched')


    def test_native_sites(self):   # the NSP script's lookup: an ExeFS whose main is the 4.0.1 build finds the profile's ranges by the NSO header alone; another build none
        with tempfile.TemporaryDirectory() as d:
            for name, bid in (('main', mk8d.uw_build), ('sdk', '00' * 16)):
                (Path(d) / name).write_bytes(b'NSO0' + bytes(0x3c) + bytes.fromhex(bid) + bytes(0x100 - 0x50))   # a header only: nothing is decompressed
            (Path(d) / 'main.npdm').write_bytes(b'META')
            self.assertEqual(gm.native_sites('ultrawide', d, []), {mk8d.uw_build: mk8d.MOD_NATIVE[mk8d.uw_build]['ultrawide']})
            self.assertEqual(gm.native_sites('fps', d, []), {}, 'no role of its own')
            self.assertIn(TOOLS.parent / 'games/0100152000022000/patches.py', gm.native_files(d, []))
            (Path(d) / 'main').write_bytes(b'NSO0' + bytes(0x3c) + bytes(16) + bytes(0x100 - 0x50))
            self.assertEqual(gm.native_sites('ultrawide', d, []), {}, 'another main build')

    def test_native_offered(self):   # Ultrawide is offered with no mod in the mods folder (owner, 2026-12-01): the 4.0.1 main finds it by its NSO header; another build does not
        with tempfile.TemporaryDirectory() as d:
            (Path(d) / 'main').write_bytes(b'NSO0' + bytes(0x3c) + bytes.fromhex(mk8d.uw_build) + bytes(0x100 - 0x50))
            self.assertEqual(gm.native_offered(d, []), {'ultrawide': mk8d.MOD_NATIVE_OFFERED[mk8d.uw_build]['ultrawide']})
            (Path(d) / 'main').write_bytes(b'NSO0' + bytes(0x3c) + bytes(16) + bytes(0x100 - 0x50))
            self.assertEqual(gm.native_offered(d, []), {}, 'another main build')

@unittest.skipUnless(sys.platform == 'darwin' and platform.machine() == 'arm64' and shutil.which('xcrun'), 'runs the stubs natively on an arm64 Mac')
class Run(unittest.TestCase):
    def run_c(self, asm, src):
        with tempfile.TemporaryDirectory() as d:
            (Path(d) / 's.S').write_text(asm); (Path(d) / 'm.c').write_text(src)
            subprocess.run(['xcrun', 'clang', '-Wall', '-Werror', str(Path(d) / 'm.c'), str(Path(d) / 's.S'), '-o', str(Path(d) / 's')], check=True)
            return subprocess.run([str(Path(d) / 's')], check=True, capture_output=True, text=True).stdout.split('\n')

    def test_mk8d_scales(self):   # the camera's aspect x 1.2222 and the HUD's word, with Ultrawide on and off
        words, puts, _, _ = build(mk8d.mk8d_stubs, mk8d_text())
        (b,), _ = puts[mk8d.aspect_site]; a = (target(mk8d.aspect_site, b) - AREA) // 4
        stub = words[a:a + 9]; stub[1] = 0xaa0003f0; stub[8] = 0x14000001   # mov x16,x0 (the page); the b back → the next instruction
        body = ''.join(f' .long 0x{w:08x}\n' for w in stub)
        asm = '.text\n.p2align 2\n.globl _asp\n_asp:\n fmov s2,s0\n fmov s0,s1\n fmov s1,s2\n' + body + ' ret\n'   # the game's fdiv s0,s1,s0: s1 = dx, s0 = dy
        src = r'''#include <stdint.h>
#include <stdio.h>
#include <string.h>
extern float asp(uint8_t *page, float dx, float dy);   // x0 the page: dx / dy, scaled when on
int main(void) { static uint8_t page[0x1000]; for (uint32_t on = 0; on < 2; on++) { memcpy(page + 0x300, &on, 4); printf("%u %.6f\n", on, asp(page, 16.0f, 9.0f)); } return 0; }
'''
        rows = {int(a): float(b) for a, b in (line.split() for line in self.run_c(asm, src) if line)}
        self.assertAlmostEqual(rows[0], 16 / 9, places=5)
        self.assertAlmostEqual(rows[1], 2868 / 1320, places=4)


if __name__ == '__main__':
    unittest.main()
