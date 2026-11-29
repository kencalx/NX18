"""Mario Kart World v0's job-runner claim yields (dm/games/0400C3F00006E000/patches.py claim_yield, DM_MKW_YIELD_MASK; Ghidra study 2026-11-28, E3): each of the 19 bl YieldThread right
after an ldadd claim goes to a stub that yields only when the claimed index has no bit of the mask (state +0x300). The layout is checked without game files; on an arm64 Mac the
stub's words run natively for masks 0, 1 and 31 over 256 claims."""
import contextlib
import importlib.util
import io
from pathlib import Path
import platform
import shutil
import struct
import subprocess
import sys
import tempfile
import types
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from nso_asm import BL   # noqa: E402

spec = importlib.util.spec_from_file_location('mkw_patches', Path(__file__).resolve().parents[2] / 'games/0400C3F00006E000/patches.py')
assert spec is not None and spec.loader is not None
patch = importlib.util.module_from_spec(spec); spec.loader.exec_module(patch)

AREA, STATE = 0x3600000, 0x3414000


def build(state=STATE, orig=None):
    words, puts, sites, envs = [], {}, {}, []
    ctx = types.SimpleNamespace(here=lambda: AREA + 4 * len(words), emit=words.append, site=sites.__setitem__, put=lambda off, ws, why: puts.__setitem__(off, (ws, why)),
                                address=lambda off: 0, state=state, env=lambda *a: envs.append(a))
    if orig: ctx.orig_words = orig
    patch.claim_yield(ctx)
    return words, puts, sites, envs


def bl_target(frm, w):
    assert w & 0xfc000000 == 0x94000000, f'{w:#x} is not a bl'
    return frm + ((((w & 0x3ffffff) ^ 0x2000000) - 0x2000000) * 4)


class Layout(unittest.TestCase):
    def test_nineteen_sites(self):
        words, puts, sites, envs = build()
        self.assertEqual(envs, [('DM_MKW_YIELD_MASK', 0x300, 31, 1, 4095)], 'one claim in 32 by default; 0 = every claim')
        self.assertEqual(len(puts), 19)
        self.assertNotIn(0x1c54, puts, "the join helper's wait loop is left out")
        for site, orig, rt, claim in patch.claim_yields:
            with self.subTest(site=hex(site)):
                self.assertEqual(sites[site], orig)
                self.assertEqual(struct.pack('<I', BL(site, patch.yield_plt)).hex(), orig)
                self.assertEqual(patch.ldadd_old(claim), rt)
                (w,), why = puts[site]
                start = bl_target(site, w); i = (start - AREA) // 4
                self.assertEqual(words[i + 2], 0x0a000231 | rt << 16, 'and w17,w17,wRT: the claimed index')
                self.assertEqual(words[i + 3], 0x35000051, 'cbnz w17 over the yield')
                self.assertEqual(start + 16 + ((((words[i + 4] & 0x3ffffff) ^ 0x2000000) - 0x2000000) * 4), patch.yield_plt, 'b YieldThread: it returns to the site')
                self.assertEqual(words[i + 5], 0xd65f03c0)
                self.assertIn('DM_MKW_YIELD_MASK', why)

    def test_the_ldadd_is_checked_and_no_page_leaves_it_out(self):
        text = {site - 4: claim for site, _, _, claim in patch.claim_yields}
        build(orig=lambda off, n: [text[off]])
        with self.assertRaises(AssertionError): build(orig=lambda off, n: [text[off] ^ 1])   # another register
        with contextlib.redirect_stdout(io.StringIO()) as out: self.assertEqual(build(state=0), ([], {}, {}, []))
        self.assertIn('[RED]', out.getvalue())


@unittest.skipUnless(sys.platform == 'darwin' and platform.machine() == 'arm64' and shutil.which('xcrun'), 'runs the stub natively on an arm64 Mac')
class Run(unittest.TestCase):
    def test_one_claim_in_mask_plus_one(self):
        words, puts, _, _ = build()
        site, _, rt, _ = patch.claim_yields[7]   # main+0x190218, w24
        i = (bl_target(site, puts[site][0][0]) - AREA) // 4
        stub = words[i:i + 6]
        stub[0] = 0xaa0a03f0          # adrp x16 → mov x16,x10: the page (x0 holds the result)
        stub[4] = 0x14000000 | 2      # b YieldThread → b yielded (after the stub)
        body = ''.join(f' .long 0x{w:08x}\n' for w in stub)
        asm = ('.text\n.p2align 2\n.globl _claim\n_claim:\n stp x24,x30,[sp,#-16]!\n mov w24,w1\n mov x16,x0\n mov x0,#0\n mov x10,x16\n msr nzcv,x2\n bl 1f\n b 2f\n'
               '1:\n' + body + ' mov x0,#1\n ret\n'     # yielded: what YieldThread's return would do, with a mark; a claim that does not yield returns x0 = 0
               '2:\n mrs x9,nzcv\n cmp x9,x2\n cset x9,eq\n orr x0,x0,x9,lsl #1\n ldp x24,x30,[sp],#16\n ret\n')
        src = r'''#include <stdint.h>
#include <stdio.h>
#include <string.h>
extern uint64_t claim(uint8_t *page, uint32_t index, uint64_t nzcv);
int main(void) {
    static uint8_t page[0x1000]; uint32_t masks[] = {0, 1, 31};
    for (int m = 0; m < 3; m++) {
        memcpy(page + 0x300, &masks[m], 4); int yields = 0, flags = 1;
        for (uint32_t k = 0; k < 256; k++) { uint64_t r = claim(page, k, (uint64_t)(k & 15) << 28); yields += r & 1; flags &= (int)(r >> 1) & 1; }
        printf("%u %d %d\n", masks[m], yields, flags);
    }
    return 0;
}
'''
        with tempfile.TemporaryDirectory() as d:
            (Path(d) / 'c.S').write_text(asm); (Path(d) / 'm.c').write_text(src)
            subprocess.run(['xcrun', 'clang', '-Wall', '-Werror', str(Path(d) / 'm.c'), str(Path(d) / 'c.S'), '-o', str(Path(d) / 'c')], check=True)
            out = subprocess.run([str(Path(d) / 'c')], check=True, capture_output=True, text=True).stdout.split('\n')
        rows = {int(a): (int(b), int(c)) for a, b, c in (line.split() for line in out if line)}
        self.assertEqual(rows, {0: (256, 1), 1: (128, 1), 31: (8, 1)}, 'mask 0 every claim, 1 every other, 31 one in 32; the flags kept')


if __name__ == '__main__':
    unittest.main()
