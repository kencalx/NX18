"""Fire Emblem Fortune's Weave's fixed steps and cloth (dm/games/04007EF01F8AE000/patches.py fixed_step, cloth_30hz; DM_FE_FIXED_STEP, DM_FE_CLOTH_30HZ; Ghidra study 2026-11-28, C2):
five mov / movk constants of the Switch's 30 fps frame divided by T / 30 when the frame target T is 30 × 2^k, and the cloth job's tail call made only on frames a 30 Hz step is due.
The layout is checked without game files; on an arm64 Mac the stubs' words run natively with the switch page, the graphics object and the frame counter in memory."""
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
    """Run fn against a recording context: (words emitted at AREA, {site: (words, why)}, {site: original hex}, the switches declared)"""
    words, puts, sites, envs = [], {}, {}, []
    ctx = types.SimpleNamespace(here=lambda: AREA + 4 * len(words), emit=words.append, site=sites.__setitem__, put=lambda off, ws, why: puts.__setitem__(off, (ws, why)),
                                address=lambda off: 0, state=state, env=lambda *a: envs.append(a))
    fn(ctx)
    return words, puts, sites, envs


def target(frm, w):
    assert w & 0xfc000000 == 0x14000000, f'{w:#x} is not a b'
    return frm + ((((w & 0x3ffffff) ^ 0x2000000) - 0x2000000) * 4)


def is_adrp(w): return w & 0x9f000000 == 0x90000000


class Layout(unittest.TestCase):
    def test_registered_with_its_switches(self):
        self.assertEqual(list(patch.STUBS), [patch.fe_main])
        self.assertTrue(getattr(patch.fe_stubs, 'switches', False), 'asks for a switch page: the main has no frame step')
        _, puts, _, envs = build(patch.fe_stubs)
        self.assertEqual(envs[:2], [('DM_FE_FIXED_STEP', 0x300, 1, 1, 1), ('DM_FE_CLOTH_30HZ', 0x304, 0, 1, 1)], 'fixed steps on, cloth off by default')
        self.assertEqual(sorted(puts), sorted([s for s, *_ in patch.fixed_sites] + [patch.cloth_site] + [s for s, _ in patch.dlss_pick_sites] + [t[0] for t in patch.tier_sites]))   # test_fe_dlss_3x.py: the last five

    def test_each_site_is_checked_and_goes_back(self):
        words, puts, sites, _ = build(patch.fixed_step)
        for site, word, rd, around, what in patch.fixed_sites:
            with self.subTest(site=hex(site)):
                self.assertEqual(sites[site], struct.pack('<I', word).hex())
                self.assertEqual(word & 0xffe0001f, 0x72a00000 | rd, 'a movk wD,#imm,lsl#16 of the site register')
                for at, w in around: self.assertEqual(sites[at], struct.pack('<I', w).hex())
                (b,), why = puts[site]
                start = target(site, b); i = (start - AREA) // 4
                stub = words[i:i + 3 + patch.step_k_len + 5]
                self.assertTrue(is_adrp(stub[0]))
                self.assertEqual(stub[3 + patch.step_k_len], word, 'the movk replayed')
                self.assertEqual(stub[4 + patch.step_k_len], 0x4b105c00 | rd << 5 | rd, 'sub wD,wD,w16,lsl#23')
                self.assertEqual(target(start + 4 * (5 + patch.step_k_len), stub[5 + patch.step_k_len]), site + 4)
                self.assertEqual(stub[6 + patch.step_k_len], word, 'the shipped path replays it too')
                self.assertIn('DM_FE_FIXED_STEP', why)

    def test_only_x16_x17_and_the_site_register(self):
        try: import capstone
        except ImportError: self.skipTest('capstone')
        words = build(patch.fixed_step)[0] + build(patch.cloth_30hz)[0]   # the DLSS pick's stubs: test_fe_dlss_3x.py
        md = capstone.Cs(capstone.CS_ARCH_ARM64, capstone.CS_MODE_ARM); md.detail = True
        written = set()
        for k, w in enumerate(words):
            ins = next(md.disasm(struct.pack('<I', w), AREA + 4 * k))
            self.assertNotIn(ins.mnemonic, ('cmp', 'cmn', 'tst', 'adds', 'subs', 'ands', 'ccmp', 'fcmp', 'str', 'stp', 'stur'), f'the flags and memory kept: {ins.mnemonic} {ins.op_str}')
            written |= {ins.reg_name(r) for r in ins.regs_access()[1]}
        self.assertEqual(written - {'x16', 'w16', 'x17', 'w17'}, {'w8', 'w9'}, 'writes x16, x17 and the movk registers only')


@unittest.skipUnless(sys.platform == 'darwin' and platform.machine() == 'arm64' and shutil.which('xcrun'), 'runs the stubs natively on an arm64 Mac')
class Run(unittest.TestCase):
    def native(self, body, entry, c):
        with tempfile.TemporaryDirectory() as d:
            (Path(d) / 's.S').write_text('.text\n.p2align 2\n' + entry + body); (Path(d) / 'm.c').write_text(c)
            subprocess.run(['xcrun', 'clang', '-Wall', '-Werror', str(Path(d) / 'm.c'), str(Path(d) / 's.S'), '-o', str(Path(d) / 't')], check=True)
            return [tuple(int(v, 0) for v in line.split()) for line in subprocess.run([str(Path(d) / 't')], check=True, capture_output=True, text=True).stdout.split('\n') if line]

    def stub_of(self, words, puts, site):
        (b,), _ = puts[site]; i = (target(site, b) - AREA) // 4
        return words[i:], i

    def test_fixed_step(self):
        words, puts, _, _ = build(patch.fixed_step)
        site, word, rd, _, _ = patch.fixed_sites[0]   # PhysX's asynchronous step, w9
        stub, i = self.stub_of(words, puts, site)
        n = 3 + patch.step_k_len + 5
        stub = stub[:n]
        # x0: the switch page, x1: the page of the graphics object's pointer (+0xd8), x2: where the flags and w9 go; the adrps become movs, the branches back a b to the end
        adrps = [k for k, w in enumerate(stub) if is_adrp(w)]
        self.assertEqual(len(adrps), 2)
        stub[adrps[0]] = 0xaa0003f0; stub[adrps[1]] = 0xaa0103f0   # mov x16,x0; mov x16,x1
        for k in (2 + patch.step_k_len + 3, n - 1):   # the two b back (after the scaled path, after the shipped one)
            stub[k] = 0x14000000 | (n - k)
        body = ''.join(f' .long 0x{w:08x}\n' for w in stub)
        entry = '.globl _call_fixed\n_call_fixed:\n msr nzcv,x3\n mov w9,#0x8889\n'   # the mov before the movk
        body += ' mrs x10,nzcv\n str w9,[x2]\n str x10,[x2,#8]\n ret\n'
        c = r'''#include <stdint.h>
#include <stdio.h>
#include <string.h>
extern void call_fixed(uint8_t *page, uint8_t *gpage, uint64_t *out, uint64_t nzcv);
int main(void) {
    static uint8_t page[0x1000], gpage[0x1000], gfx[0x400];
    int32_t targets[] = {30, 60, 120, 240, 0, 45, 90, 20};
    for (int sw = 0; sw < 2; sw++) for (int have = 0; have < 2; have++) for (unsigned t = 0; t < sizeof targets / sizeof *targets; t++) {
        uint32_t v = (uint32_t)sw; memcpy(page + 0x300, &v, 4);
        uint64_t p = have ? (uint64_t)(uintptr_t)gfx : 0; memcpy(gpage + 0xd8, &p, 8); memcpy(gfx + 0x1dc, &targets[t], 4);
        uint64_t out[2] = {0}, nzcv = (uint64_t)(t & 15) << 28; call_fixed(page, gpage, out, nzcv);
        float f; uint32_t bits = (uint32_t)out[0]; memcpy(&f, &bits, 4);
        printf("%d %d %d %#x %d\n", sw, have, targets[t], bits, out[1] == nzcv);
    }
    return 0;
}
'''
        rows = self.native(body, entry, c)
        self.assertEqual(len(rows), 32)
        c30 = 0x3d088889
        for sw, have, t, bits, flags in rows:
            want = c30 - ({60: 1, 120: 2, 240: 3}.get(t, 0) << 23) if sw and have else c30
            self.assertEqual(bits, want, f'switch {sw}, clock {have}, T {t}')
            self.assertTrue(flags, 'the flags kept')
        f = lambda b: struct.unpack('<f', struct.pack('<I', b))[0]
        self.assertAlmostEqual(f(c30 - (1 << 23)), 1 / 60, places=7)

    def test_cloth(self):
        words, puts, _, _ = build(patch.cloth_30hz)
        stub, _ = self.stub_of(words, puts, patch.cloth_site)
        n = 3 + patch.step_k_len + 3 + 1 + 2 + 2 + 2
        stub = stub[:n]
        adrps = [k for k, w in enumerate(stub) if is_adrp(w)]
        self.assertEqual(len(adrps), 3)
        for k, reg in zip(adrps, (0, 1, 2)): stub[k] = 0xaa0003f0 | reg << 16   # mov x16,x0 / x1 / x2: the switch page, the object's pointer's page, the counter's page
        self.assertEqual(target(AREA + 4 * (n - 2), stub[n - 2]), patch.cloth_step, 'the tail call as shipped')
        self.assertEqual(stub[n - 1], 0xd65f03c0, 'ret on a skipped frame')
        stub[n - 2] = 0x14000000 | 2   # to the stepped label after the stub
        body = ''.join(f' .long 0x{w:08x}\n' for w in stub) + ' mov x0,#0x1234\n ret\n'
        c = r'''#include <stdint.h>
#include <stdio.h>
#include <string.h>
extern uint64_t call_cloth(uint8_t *page, uint8_t *gpage, uint8_t *cpage);
int main(void) {
    static uint8_t page[0x1000], gpage[0x1000], cpage[0x1000], gfx[0x400];
    int32_t targets[] = {30, 60, 120, 45};
    uint64_t p = (uint64_t)(uintptr_t)gfx; memcpy(gpage + 0xd8, &p, 8);
    for (int sw = 0; sw < 2; sw++) for (unsigned t = 0; t < 4; t++) {
        uint32_t v = (uint32_t)sw; memcpy(page + 0x304, &v, 4); memcpy(gfx + 0x1dc, &targets[t], 4);
        int steps = 0;
        for (uint32_t frame = 0; frame < 240; frame++) { memcpy(cpage + 0xd28, &frame, 4); steps += call_cloth(page, gpage, cpage) == 0x1234; }
        printf("%d %d %d\n", sw, targets[t], steps);
    }
    return 0;
}
'''
        rows = self.native(body, '.globl _call_cloth\n_call_cloth:\n', c)
        self.assertEqual(len(rows), 8)
        for sw, t, steps in rows:
            self.assertEqual(steps, 240 * 30 // t if sw and t in (30, 60, 120) else 240, f'switch {sw}, T {t}: cloth steps in 240 frames')


if __name__ == '__main__':
    unittest.main()
