"""Luigi's Mansion 3's worker core 1 event wait (dm/games/0100DCA0064A6000/patches.py worker_wait, DM_LM3_WORKER_WAIT; NX18-X2.0 s1-ghidra-2026-11-29.md E3). Its layout, ENV rows and asserted words are checked without game files (the stub against its own word table)."""
import importlib.util
from pathlib import Path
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


class LM3(unittest.TestCase):
    def test_layout(self):
        words, puts, sites, envs = build(lm3.lm3_stubs, dict(lm3.worker_context))
        self.assertTrue(lm3.lm3_stubs.switches)
        self.assertEqual(envs, [('DM_LM3_WORKER_WAIT', 0x300, 1, 1, 1)])
        self.assertEqual(sites[lm3.worker_site], 'e8430491')
        (b,), _ = puts[lm3.worker_site]; start = target(lm3.worker_site, b)
        stub = words[(start - AREA) // 4:(start - AREA) // 4 + 8]
        self.assertEqual(stub[1:5], [0xb9430211, 0x34000091, 0x52800020, 0x52800021], 'the switch, its skip, w0 = context 1, w1 = 1')
        self.assertEqual(stub[5] & 0xfc000000, 0x94000000); self.assertEqual(target(start + 20, stub[5] & ~0x80000000 | 0x14000000), lm3.worker_setter)
        self.assertEqual(stub[6], lm3.add_x8_sp_110, 'the site\'s add replayed, the skip lands on it')
        self.assertEqual(target(start + 28, stub[7]), lm3.worker_site + 4)
        bad = dict(lm3.worker_context); bad[0xb5ef04] ^= 1
        with self.assertRaises(AssertionError): build(lm3.lm3_stubs, bad)



if __name__ == '__main__':
    unittest.main()
