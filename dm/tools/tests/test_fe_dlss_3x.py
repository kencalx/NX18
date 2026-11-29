"""Fire Emblem Fortune's Weave's Balanced picture (dm/games/04007EF01F8AE000/patches.py dlss_3x; DM_FE_DLSS_3X; s2-ghidra-2026-11-28.md P1): the render-and-output pair 960x540 →
1920x1080 renders 640x360 at the game's three copies of a pair's input size, and the main loop's tier compare counts a change of the switch as a change of the display buffer tier.
The layout is checked without game files; on an arm64 Mac the stubs' words run natively with the switch page and a pair in memory."""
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

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))   # nso_asm, which the patch file imports

spec = importlib.util.spec_from_file_location('fe_patches', Path(__file__).resolve().parents[2] / 'games/04007EF01F8AE000/patches.py')
assert spec is not None and spec.loader is not None
patch = importlib.util.module_from_spec(spec); spec.loader.exec_module(patch)

AREA, STATE = 0x2400000, 0x22b0000


def build(fn, state=STATE):
    words, puts, sites, envs = [], {}, {}, []
    ctx = types.SimpleNamespace(here=lambda: AREA + 4 * len(words), emit=words.append, site=sites.__setitem__, put=lambda off, ws, why: puts.__setitem__(off, (ws, why)),
                                address=lambda off: 0, state=state, env=lambda *a: envs.append(a))
    fn(ctx)
    return words, puts, sites, envs


def target(frm, w):
    if w & 0xfc000000 == 0x14000000: return frm + ((((w & 0x3ffffff) ^ 0x2000000) - 0x2000000) * 4)
    assert w & 0x7e000000 == 0x34000000, f'{w:#x} is neither a b nor a cbz / cbnz'
    return frm + ((((w >> 5 & 0x7ffff) ^ 0x40000) - 0x40000) * 4)


def is_adrp(w): return w & 0x9f000000 == 0x90000000


def stub_of(words, puts, site, n):
    (b,), why = puts[site]; start = target(site, b); i = (start - AREA) // 4
    return words[i:i + n], start, why


class Layout(unittest.TestCase):
    def test_switch_declared(self):
        _, puts, _, envs = build(patch.fe_stubs)
        self.assertIn(('DM_FE_DLSS_3X', 0x308, 1, 1, 1), envs, 'on by default: Balanced (Quality\'s preset line sets 0)')
        self.assertNotIn(patch.sw_dlss3x_seen, [e[1] for e in envs], 'the seen word is the stubs\' own: no switch there')
        self.assertTrue({s for s, _ in patch.dlss_pick_sites} | {t[0] for t in patch.tier_sites} <= set(puts))

    def test_three_pick_sites(self):
        words, puts, sites, _ = build(patch.dlss_3x)
        self.assertEqual([s for s, _ in patch.dlss_pick_sites], [0x1818530, 0x1818820, 0x1818954], 'the start\'s pick and both per-frame paths')
        for site, around in patch.dlss_pick_sites:
            with self.subTest(site=hex(site)):
                self.assertEqual(sites[site], struct.pack('<I', 0x29412909).hex(), 'ldp w9,w10,[x8,#8]')
                for at, w in around: self.assertEqual(sites[at], struct.pack('<I', w).hex())
                stub, start, why = stub_of(words, puts, site, patch.dlss_stub_len)
                self.assertEqual(stub[0], 0x29412909, 'the ldp replayed first')
                self.assertTrue(is_adrp(stub[1]))
                self.assertEqual(target(start + 4 * (patch.dlss_stub_len - 1), stub[-1]), site + 4, 'back after the site')
                for k, w in enumerate(stub[:-1]):
                    if w & 0x7e000000 == 0x34000000: self.assertEqual(target(start + 4 * k, w), start + 4 * (patch.dlss_stub_len - 1), 'every test goes to the b back')
                self.assertIn('DM_FE_DLSS_3X', why)

    def test_tier_compares(self):
        words, puts, sites, _ = build(patch.dlss_3x)
        self.assertEqual([t[0] for t in patch.tier_sites], [0x18141fc, 0x18185d0], 'the start-up loop\'s compare and the frame task\'s')
        for cmp_site, cmp_word, changed, same, around in patch.tier_sites:
            with self.subTest(site=hex(cmp_site)):
                self.assertEqual(sites[cmp_site], struct.pack('<I', cmp_word).hex())
                self.assertEqual(cmp_word & 0xffe0fc1f, 0x6b00001f, 'a cmp wn,wm')
                for at, w in around: self.assertEqual(sites[at], struct.pack('<I', w).hex())
                self.assertEqual((dict(around)[cmp_site + 4], same), (0x540000a0, cmp_site + 4 + 0x14), 'b.eq +0x14: the path when the tier is the same')
                self.assertEqual(changed, cmp_site + 8)
                stub, start, why = stub_of(words, puts, cmp_site, patch.tier_stub_len)
                self.assertEqual(stub[0], cmp_word, 'the game\'s cmp first')
                outs = [target(start + 4 * k, w) for k, w in enumerate(stub) if w & 0xfc000000 == 0x14000000]
                self.assertEqual(outs, [changed, same, changed])
                self.assertIn('DM_FE_DLSS_3X', why)

    def test_registers_and_memory(self):
        try: import capstone
        except ImportError: self.skipTest('capstone')
        md = capstone.Cs(capstone.CS_ARCH_ARM64, capstone.CS_MODE_ARM); md.detail = True
        words, puts, _, _ = build(patch.dlss_3x)
        for site, _ in patch.dlss_pick_sites:
            stub, start, _ = stub_of(words, puts, site, patch.dlss_stub_len)
            written = set()
            for k, w in enumerate(stub):
                ins = next(md.disasm(struct.pack('<I', w), start + 4 * k))
                self.assertNotIn(ins.mnemonic, ('cmp', 'cmn', 'tst', 'adds', 'subs', 'ands', 'ccmp', 'str', 'stp', 'stur'), f'the flags and memory kept: {ins.mnemonic} {ins.op_str}')
                written |= {ins.reg_name(r) for r in ins.regs_access()[1]}
            self.assertEqual(written - {'x16', 'w16', 'x17', 'w17'}, {'w9', 'w10'}, 'x16, x17 and the ldp\'s registers only')
        for cmp_site, *_ in patch.tier_sites:
            stub, start, _ = stub_of(words, puts, cmp_site, patch.tier_stub_len)
            stores = []
            for k, w in enumerate(stub):
                ins = next(md.disasm(struct.pack('<I', w), start + 4 * k))
                self.assertNotIn(ins.mnemonic, ('stp', 'stur', 'adds', 'subs', 'ands', 'ccmp', 'tst', 'cmn'))
                if ins.mnemonic == 'str': stores.append(ins.op_str)
                written = set() if ins.mnemonic == 'cmp' else {ins.reg_name(r) for r in ins.regs_access()[1]} - {'nzcv'}   # capstone counts a cmp's first operand as written
                self.assertTrue(written <= {'x16', 'w16', 'x17', 'w17'}, f'{ins.mnemonic} {ins.op_str}')
            self.assertEqual(stores, [f'w17, [x16, #{patch.sw_dlss3x_seen:#x}]'], 'one store: the seen word')


@unittest.skipUnless(sys.platform == 'darwin' and platform.machine() == 'arm64' and shutil.which('xcrun'), 'runs the stubs natively on an arm64 Mac')
class Run(unittest.TestCase):
    def native(self, body, c):
        with tempfile.TemporaryDirectory() as d:
            (Path(d) / 's.S').write_text('.text\n.p2align 2\n' + body); (Path(d) / 'm.c').write_text(c)
            subprocess.run(['xcrun', 'clang', '-Wall', '-Werror', str(Path(d) / 'm.c'), str(Path(d) / 's.S'), '-o', str(Path(d) / 't')], check=True)
            return [tuple(int(v, 0) for v in line.split()) for line in subprocess.run([str(Path(d) / 't')], check=True, capture_output=True, text=True).stdout.split('\n') if line]

    def test_pick(self):
        words, puts, _, _ = build(patch.dlss_3x)
        stub, _, _ = stub_of(words, puts, patch.dlss_pick_sites[0][0], patch.dlss_stub_len)
        stub[1] = 0xaa0003f0   # adrp x16 → mov x16,x0: the switch page
        stub[-1] = 0x14000001  # b back → the next word
        body = '.globl _call_pick\n_call_pick:\n msr nzcv,x3\n mov x8,x1\n' + ''.join(f' .long 0x{w:08x}\n' for w in stub)
        body += ' mrs x11,nzcv\n str w9,[x2]\n str w10,[x2,#4]\n str x11,[x2,#8]\n ret\n'
        c = r'''#include <stdint.h>
#include <stdio.h>
#include <string.h>
extern void call_pick(uint8_t *page, uint32_t *pair, uint32_t *out, uint64_t nzcv);
int main(void) {
    static uint8_t page[0x1000];
    uint32_t pairs[][4] = {{1920, 1080, 960, 540}, {1280, 720, 640, 360}, {3840, 2160, 1920, 1080}, {2560, 1440, 1280, 720}, {1920, 1080, 1280, 720}, {1920, 1200, 960, 540}, {1920, 1080, 960, 600}};
    for (uint32_t sw = 0; sw < 2; sw++) for (unsigned p = 0; p < sizeof pairs / sizeof *pairs; p++) {
        memcpy(page + 0x308, &sw, 4);
        uint32_t out[4] = {0}; uint64_t nzcv = (uint64_t)(p & 15) << 28;
        call_pick(page, pairs[p], out, nzcv);
        uint64_t f; memcpy(&f, out + 2, 8);
        printf("%u %u %u %u %u %u %u %d\n", sw, pairs[p][0], pairs[p][1], pairs[p][2], pairs[p][3], out[0], out[1], f == nzcv);
    }
    return 0;
}
'''
        rows = self.native(body, c)
        self.assertEqual(len(rows), 14)
        for sw, ow, oh, iw, ih, w, h, flags in rows:
            want = (640, 360) if sw and (ow, oh, iw, ih) == (1920, 1080, 960, 540) else (iw, ih)
            self.assertEqual((w, h), want, f'switch {sw}, pair {iw}x{ih} → {ow}x{oh}')
            self.assertTrue(flags, 'the flags kept')

    def test_tier_compare(self):
        for cmp_site, _, changed, _, _ in patch.tier_sites:
            with self.subTest(site=hex(cmp_site)): self.tier_run(cmp_site, changed)

    def tier_run(self, cmp_site, changed):
        words, puts, _, _ = build(patch.dlss_3x)
        stub, start, _ = stub_of(words, puts, cmp_site, patch.tier_stub_len)
        n = len(stub)
        for k in [k for k, w in enumerate(stub) if is_adrp(w)]: stub[k] = 0xaa0003f0   # mov x16,x0
        # the three b out: changed → label 1 (x0 = 1), same → label 2 (x0 = 2)
        outs = {}
        for k, w in enumerate(stub):
            if w & 0xfc000000 == 0x14000000:
                dest = target(start + 4 * k, w); outs[k] = dest
                stub[k] = 0x14000000 | ((n - k) + (0 if dest == changed else 2))
        body = '.globl _call_tier\n_call_tier:\n mov w9,w1\n mov w10,w1\n mov w8,w2\n' + ''.join(f' .long 0x{w:08x}\n' for w in stub)   # the stored tier in w9 and w10 (each compare's own)
        body += ' mov x0,#1\n ret\n mov x0,#2\n ret\n'
        c = r'''#include <stdint.h>
#include <stdio.h>
#include <string.h>
extern uint64_t call_tier(uint8_t *page, uint32_t stored, uint32_t now);
int main(void) {
    static uint8_t page[0x1000];
    // (stored tier, new tier, switch) in order, the seen word carried from step to step
    uint32_t steps[][3] = {{1, 1, 0}, {1, 1, 1}, {1, 1, 1}, {1, 0, 1}, {0, 0, 1}, {0, 1, 0}, {1, 1, 0}, {1, 1, 1}, {1, 1, 0}, {1, 1, 0}};
    for (unsigned s = 0; s < sizeof steps / sizeof *steps; s++) {
        memcpy(page + 0x308, &steps[s][2], 4);
        uint64_t r = call_tier(page, steps[s][0], steps[s][1]);
        uint32_t seen; memcpy(&seen, page + 0x30c, 4);
        printf("%u %u %u %llu %u\n", steps[s][0], steps[s][1], steps[s][2], (unsigned long long)r, seen);
    }
    return 0;
}
'''
        rows = self.native(body, c)
        # 1 = the tier-change path (the flag set, a pick this frame), 2 = as shipped with the tier unchanged
        self.assertEqual([(r[3], r[4]) for r in rows], [(2, 0), (1, 1), (2, 1), (1, 1), (2, 1), (1, 1), (1, 0), (1, 1), (1, 0), (2, 0)])


if __name__ == '__main__':
    unittest.main()
