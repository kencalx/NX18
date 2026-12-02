"""Pokémon Pokopia v655360's KTGL entry barriers (dm/games/0400A3A01EE4C000/patches.py barrier_cut, DM_POKOPIA_BARRIER_CUT; Ghidra study 2026-11-28, E2): the two mov w1,#3 before
nvnCommandBufferBarrier in the draw-state flush go to a stub that gives 2 (ORDER_FRAGMENTS only) while the switch is set, 3 otherwise. Off by default. The layout is checked
without game files; on an arm64 Mac the stub's words run natively."""
import importlib.util
from pathlib import Path
import platform
import shutil
import subprocess
import sys
import tempfile
import types
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))   # nso_asm, which the patch file imports
spec = importlib.util.spec_from_file_location('pk_patches', Path(__file__).resolve().parents[2] / 'games/0400A3A01EE4C000/patches.py')
assert spec is not None and spec.loader is not None
patch = importlib.util.module_from_spec(spec); spec.loader.exec_module(patch)

AREA, STATE = 0x3e00000, 0x3d24000
TEXT = {at: w for _, around in patch.barrier_sites for at, w in around}
for _fn, _at, _reg in patch.alloc_retries:   # the retry sleeps pk_stubs also checks (test_sf_pokopia_switches.py)
    for _k, _w in enumerate((0x52884800, 0x72a001e0, 0x94000000 | ((patch.sleep_plt - (_at + 8)) >> 2 & 0x3ffffff), 0x11000400 | _reg << 5 | _reg)): TEXT[_at + 4 * _k] = _w


def text(off, n): return [TEXT[off + 4 * k] for k in range(n)]


def build(orig=text):
    words, puts, sites, envs = [], {}, {}, []
    ctx = types.SimpleNamespace(here=lambda: AREA + 4 * len(words), emit=words.append, site=sites.__setitem__, put=lambda off, ws, why: puts.__setitem__(off, (ws, why)),
                                address=lambda off: 0, state=STATE, env=lambda *a: envs.append(a), orig_words=orig)
    patch.pk_stubs(ctx)
    return words, puts, sites, envs


def target(frm, w):
    assert w & 0xfc000000 == 0x14000000
    return frm + ((((w & 0x3ffffff) ^ 0x2000000) - 0x2000000) * 4)


class Layout(unittest.TestCase):
    def test_two_sites_off_by_default(self):
        words, puts, sites, envs = build()
        self.assertTrue(patch.pk_stubs.switches)
        self.assertEqual(envs, [('DM_POKOPIA_BARRIER_CUT', 0x300, 0, 1, 1)], 'off by default until the Mac A/B')
        self.assertEqual(sorted(puts), [0x17b6b54, 0x17b6ba0])
        for site in puts:
            self.assertEqual(sites[site], '61008052', 'mov w1,#3 asserted')
            (b,), why = puts[site]; i = (target(site, b) - AREA) // 4
            self.assertEqual(words[i + 2:i + 5], [0x52800061, 0x34000051, 0x52800041], 'mov w1,#3; cbz w17 over the cut; mov w1,#2')
            self.assertEqual(target(AREA + 4 * (i + 5), words[i + 5]), site + 4)
            self.assertIn('DM_POKOPIA_BARRIER_CUT', why)
        self.assertNotIn(0x17b2f0c, puts, "the 0x10 invalidations behind the same byte are left alone")

    def test_the_words_around_are_checked(self):
        for at in TEXT:
            with self.subTest(at=hex(at)), self.assertRaises(AssertionError):
                build(lambda off, n, at=at: [TEXT[off + 4 * k] ^ (1 if off + 4 * k == at else 0) for k in range(n)])


@unittest.skipUnless(sys.platform == 'darwin' and platform.machine() == 'arm64' and shutil.which('xcrun'), 'runs the stub natively on an arm64 Mac')
class Run(unittest.TestCase):
    def test_cut(self):
        words, puts, _, _ = build()
        i = (target(0x17b6b54, puts[0x17b6b54][0][0]) - AREA) // 4
        stub = words[i:i + 6]; stub[0] = 0xaa0003f0; stub[5] = 0x14000001   # mov x16,x0; the b back → the next instruction
        body = ''.join(f' .long 0x{w:08x}\n' for w in stub)
        asm = '.text\n.p2align 2\n.globl _bits\n_bits:\n msr nzcv,x1\n mov w1,#7\n' + body + ' mrs x9,nzcv\n str x9,[x2]\n mov w0,w1\n ret\n'
        src = r'''#include <stdint.h>
#include <stdio.h>
#include <string.h>
extern uint32_t bits(uint8_t *page, uint64_t nzcv, uint64_t *flags);
int main(void) {
    static uint8_t page[0x1000];
    for (uint32_t sw = 0; sw < 3; sw++) { uint32_t v = sw == 2 ? 0x10000u : sw; memcpy(page + 0x300, &v, 4); uint64_t f = 0, n = (uint64_t)(sw + 5) << 28; printf("%u %u %d\n", sw, bits(page, n, &f), f == n); }
    return 0;
}
'''
        with tempfile.TemporaryDirectory() as d:
            (Path(d) / 'b.S').write_text(asm); (Path(d) / 'm.c').write_text(src)
            subprocess.run(['xcrun', 'clang', '-Wall', '-Werror', str(Path(d) / 'm.c'), str(Path(d) / 'b.S'), '-o', str(Path(d) / 'b')], check=True)
            out = subprocess.run([str(Path(d) / 'b')], check=True, capture_output=True, text=True).stdout.split('\n')
        rows = [tuple(map(int, line.split())) for line in out if line]
        self.assertEqual(rows, [(0, 3, 1), (1, 2, 1), (2, 2, 1)], 'switch 0: ORDER_PRIMITIVES | ORDER_FRAGMENTS; set: ORDER_FRAGMENTS; the flags kept')


if __name__ == '__main__':
    unittest.main()
