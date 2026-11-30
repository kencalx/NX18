"""Luigi's Mansion 3's game switches (dm/games/0100DCA0064A6000/patches.py): the worker core 1 event wait (worker_wait, DM_LM3_WORKER_WAIT; NX18-X2.0 s1-ghidra-2026-11-29.md E3) and the
dynamic resolution's 60 fps budgets (drs60, DM_LM3_DRS60; P2). Their layout, ENV rows and asserted words are checked without game files (the stubs against their own word tables)."""
import importlib.util
from pathlib import Path
import struct
import sys
import types
import unittest

TOOLS = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(TOOLS))


def load(tid):
    spec = importlib.util.spec_from_file_location(f'p_{tid}', TOOLS.parent / f'games/{tid}/patches.py')
    assert spec is not None and spec.loader is not None
    m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m); return m


lm3 = load('0100DCA0064A6000')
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


TEXT = {**dict(lm3.worker_context), **{a: lm3.drs_page_adrp for _, a, *_ in lm3.drs_sites}, **dict(lm3.drs_controller_words)}   # the 1.4.0 main's words the stubs assert


class LM3(unittest.TestCase):
    def test_layout(self):
        words, puts, sites, envs = build(lm3.lm3_stubs, TEXT)
        self.assertTrue(lm3.lm3_stubs.switches)
        self.assertEqual(envs, [('DM_LM3_WORKER_WAIT', 0x300, 1, 1, 1), ('DM_LM3_DRS60', 0x304, 1, 1, 1)])
        self.assertEqual(sites[lm3.worker_site], 'e8430491')
        (b,), _ = puts[lm3.worker_site]; start = target(lm3.worker_site, b)
        stub = words[(start - AREA) // 4:(start - AREA) // 4 + 8]
        self.assertEqual(stub[1:5], [0xb9430211, 0x34000091, 0x52800020, 0x52800021], 'the switch, its skip, w0 = context 1, w1 = 1')
        self.assertEqual(stub[5] & 0xfc000000, 0x94000000); self.assertEqual(target(start + 20, stub[5] & ~0x80000000 | 0x14000000), lm3.worker_setter)
        self.assertEqual(stub[6], lm3.add_x8_sp_110, 'the site\'s add replayed, the skip lands on it')
        self.assertEqual(target(start + 28, stub[7]), lm3.worker_site + 4)
        bad = dict(TEXT); bad[0xb5ef04] ^= 1
        with self.assertRaises(AssertionError): build(lm3.lm3_stubs, bad)

    def test_drs60_budgets(self):
        """Each budget load goes to a stub: the game's load, the switch (0: back with it), the limiter's float against 25.0 (b.pl: 30 fps or not a number, back), the 60 fps budget"""
        words, puts, sites, envs = build(lm3.lm3_stubs, TEXT)
        import capstone
        md = capstone.Cs(capstone.CS_ARCH_ARM64, capstone.CS_MODE_ARM)
        want = {0x45ddb8: ('s0', 0x134, '17.0'), 0x45ddcc: ('s0', 0x59c, '16.0'), 0x45dd7c: ('s1', 0x59c, '16.0')}
        self.assertEqual({s for s, *_ in lm3.drs_sites}, set(want))
        for site, (reg, off, budget) in want.items():
            self.assertEqual(sites[site], struct.pack('<I', lm3.drs_sites[[s for s, *_ in lm3.drs_sites].index(site)][2]).hex())
            (b,), why = puts[site]; start = target(site, b)
            self.assertIn('DM_LM3_DRS60', why)
            stub = words[(start - AREA) // 4:(start - AREA) // 4 + 10]
            text = [f'{i.mnemonic} {i.op_str}' for i in md.disasm(struct.pack('<10I', *stub), start)]
            self.assertEqual(len(text), 10, text)
            self.assertEqual(text[0], f'ldr {reg}, [x8, #{off:#x}]', 'the game\'s 30 fps budget first')
            self.assertEqual(text[1], f'adrp x16, #{STATE:#x}')
            self.assertEqual(text[2], 'ldr w17, [x16, #0x304]')
            self.assertEqual(text[3], f'cbz w17, #{start + 36:#x}', 'the switch off: back with the game\'s value')
            self.assertEqual(text[4], 'ldr s16, [x8, #0x4dc]', 'the limiter\'s frame time, main+0x13c94dc (hle_fpslock.c)')
            self.assertEqual(text[5:8], ['fmov s17, #25.00000000', 'fcmp s16, s17', f'b.pl #{start + 36:#x}'])
            self.assertEqual(text[8], f'fmov {reg}, #{budget}0000000')
            self.assertEqual(text[9], f'b #{site + 4:#x}')
            regs = set(' '.join(text).replace(',', ' ').replace('[', ' ').replace(']', ' ').split())
            self.assertLessEqual({r for r in regs if r[0] in 'xwsdv' and r[1:].isdigit()}, {'x8', 'x16', 'w17', 's16', 's17', reg}, 'x8 read, x16 / x17 and s16 / s17 scratch, the site\'s register')
        for at in [a for _, a, *_ in lm3.drs_sites] + [a for a, _ in lm3.drs_controller_words]:   # every asserted word around the sites
            bad = dict(TEXT); bad[at] ^= 1
            with self.subTest(at=hex(at)), self.assertRaises(AssertionError): build(lm3.lm3_stubs, bad)



if __name__ == '__main__':
    unittest.main()
