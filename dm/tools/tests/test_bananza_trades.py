"""Donkey Kong Bananza v458752's preset picture trades (dm/games/040074A01BF12000/patches.py): DM_BNZ_NDSR_RATE raises the NDSR controller's next rate to 2.0 where its
paths meet (main+0x38de2c), the fixed-rate path (dynamic resolution off, main+0x38de70) branching past it; DM_BNZ_CUBE_INTERVAL makes the CubeMapShotInterval getter
(main+0x6ab028) return at least n. Both are read from the main's switch page (switches = True on its STUBS, ctx.env game switches, loader.c install_switch_page). The layout is checked without game files; on an arm64 Mac each stub also runs natively in MAP_JIT memory, from its site to the
instruction after it, with the switch at 0 (the game's own code) and on."""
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

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from nso_asm import B   # noqa: E402

spec = importlib.util.spec_from_file_location('bananza_patches', Path(__file__).resolve().parents[2] / 'games/040074A01BF12000/patches.py')
assert spec is not None and spec.loader is not None
patch = importlib.util.module_from_spec(spec); spec.loader.exec_module(patch)

# One image for the native runs, in the game's own offsets: the sites, a patch area and a state page after them (as patch_nso.py lays them out, page-aligned)
LO, AREA, STATE, HI = 0x380000, 0x700000, 0x6f0000, 0x710000
TWO = 0x40000000   # 2.0f


def build():
    """the stubs against a recording context: (words emitted at AREA, {site: (words, why)}, {site: original hex}, the game switches they declare)"""
    words, puts, sites, env = [], {}, {}, []
    ctx = types.SimpleNamespace(here=lambda: AREA + 4 * len(words), emit=words.append, site=sites.__setitem__, put=lambda off, ws, why: puts.__setitem__(off, (ws, why)),
                                state=STATE, env=lambda *a: env.append(a))
    patch.v458752_stubs(ctx)
    return words, puts, sites, env


def target(site, w):   # where a b at site goes
    d = w & 0x3ffffff; d -= (d & 0x2000000) << 1
    return site + 4 * d


class Layout(unittest.TestCase):
    def test_the_build_and_its_state_page(self):
        self.assertEqual(set(patch.STUBS), {'e25c90c1c136638885659fd55bf8a03b'})
        self.assertIs(getattr(patch.STUBS['e25c90c1c136638885659fd55bf8a03b'], 'switches', False), True, 'its own switch page: no frame step')
        self.assertFalse(hasattr(patch, 'STUB_STATE'), 'one mechanism: the switch page (switches = True)')
        self.assertFalse(getattr(patch, 'FRAME_STEP', {}))

    def test_every_site_is_asserted_and_branches_to_its_stub(self):
        words, puts, sites, env = build()
        want = {0x38de2c: '697a40f9', 0x38de30: '0021291e', 0x38de6c: '882e40bd', 0x38de70: 'efffff17'}   # ldr x9,[x19,#0xf0]; fcmp s8,s9; ldr s8,[x20,#0x2c]; b 0x38de2c
        for k, v in want.items(): self.assertEqual(sites.get(k), v, f'{k:#x}: its original word, checked before any site is written')
        want[0x6ab028] = '081041f9006540b9c0035fd6'   # ldr x8,[x0,#0x220]; ldr w0,[x8,#0x64]; ret
        self.assertEqual(sites.get(0x6ab028), want[0x6ab028])
        self.assertEqual(set(puts), {0x38de2c, 0x38de70, 0x6ab028})
        for site, (ws, why) in puts.items():
            self.assertEqual(len(ws), 1); self.assertEqual(ws[0] & 0xfc000000, 0x14000000, f'{site:#x}: a b')
            self.assertIn('as shipped', why)
        start = target(0x38de2c, puts[0x38de2c][0][0]); back = target(0x38de70, puts[0x38de70][0][0])
        self.assertEqual(start, AREA)
        i = (back - AREA) // 4
        self.assertEqual(words[i], 0xf9407a69, "the fixed-rate path lands on the site's own load")
        self.assertEqual(words[i + 1], B(back + 4, 0x38de30), 'then back after the site')
        self.assertEqual(env, [('DM_BNZ_NDSR_RATE', 0x300, 0, 1, 1), ('DM_BNZ_CUBE_INTERVAL', 0x304, 0, 1, 64)], "game switches, 0 (the game's own) by default")
        g = target(0x6ab028, puts[0x6ab028][0][0]); i = (g - AREA) // 4
        self.assertEqual(words[i:i + 2], [0xf9411008, 0xb9406500], "the getter's own loads first")
        self.assertEqual(words[i + 9], 0xd65f03c0, 'and its ret')

    def test_only_x16_x17_and_s8(self):   # the controller keeps everything else live across the site; the getter returns w0 and may use x8 and x16
        import capstone   # the rewriter's own dependency (docs/building.md)
        words, puts, _, _ = build()
        md = capstone.Cs(capstone.CS_ARCH_ARM64, capstone.CS_MODE_ARM); md.detail = True
        g = (target(0x6ab028, puts[0x6ab028][0][0]) - AREA) // 4
        for part, allowed in ((words[:g], {'x16', 'w16', 'x17', 'w17', 's8', 'nzcv', 'x9'}),   # x9: the site's own load, replayed
                              (words[g:], {'x16', 'w16', 'x8', 'w0', 'nzcv'})):
            written = set()
            for ins in md.disasm(struct.pack(f'<{len(part)}I', *part), AREA):
                _, w = ins.regs_access()
                written |= {ins.reg_name(r) for r in w}
            self.assertLessEqual(written, allowed, written)


HARNESS = r'''#include <libkern/OSCacheControl.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
/* argv[1]: the image (from LO); then cases "entry state_off state_value x0 x1": the entry's x0 comes back */
int main(int argc, char **argv) {
    FILE *f = fopen(argv[1], "rb"); if (!f) return 2;
    fseek(f, 0, SEEK_END); long n = ftell(f); fseek(f, 0, SEEK_SET);
    uint8_t *r = mmap(NULL, (size_t)n, PROT_READ | PROT_WRITE | PROT_EXEC, MAP_PRIVATE | MAP_ANON | MAP_JIT, -1, 0);
    if (r == MAP_FAILED) return 77;
    uint8_t *buf = malloc((size_t)n); if (!buf || fread(buf, 1, (size_t)n, f) != (size_t)n) return 3; fclose(f);   /* the kernel cannot read() into JIT pages */
    pthread_jit_write_protect_np(0); memcpy(r, buf, (size_t)n); pthread_jit_write_protect_np(1); free(buf);
    sys_icache_invalidate(r, (size_t)n);
    static uint8_t obj[0x400];
    for (int k = 2; k + 4 < argc; k += 5) {
        uint32_t v = (uint32_t)strtoul(argv[k + 2], 0, 16);
        pthread_jit_write_protect_np(0); memcpy(r + strtoul(argv[k + 1], 0, 16), &v, 4); pthread_jit_write_protect_np(1);
        memset(obj, 0, sizeof obj); uint64_t tag = 0x1234; memcpy(obj + 0xf0, &tag, 8);   /* the controller's [x19+0xf0], which the site loads into x9 */
        static uint8_t param[0x100]; uint64_t pp = (uint64_t)(uintptr_t)param; memcpy(obj + 0x220, &pp, 8);   /* the getter's scene parameter: its value at +0x64 is x0's low word */
        uint32_t pv = (uint32_t)strtoull(argv[k + 3], 0, 16); memcpy(param + 0x64, &pv, 4);
        uint64_t (*fn)(uint64_t, uint64_t) = (uint64_t (*)(uint64_t, uint64_t))(void *)(r + strtoul(argv[k], 0, 16));
        uint64_t a1 = strtoull(argv[k + 4], 0, 16); if (a1 == 1) a1 = (uint64_t)(uintptr_t)obj;
        printf("%llx\n", (unsigned long long)fn(strtoull(argv[k + 3], 0, 16), a1));
    }
    return 0;
}
'''


@unittest.skipUnless(sys.platform == 'darwin' and platform.machine() == 'arm64' and shutil.which('xcrun'), 'runs the stubs natively on an arm64 Mac')
class Native(unittest.TestCase):
    def image(self):
        """the image from LO: the stubs and sites as the rewriter writes them, and two entries that run the controller's site (E1) and its fixed-rate path (E2) with s8 = x0,
        x19 = x1, and return (x9 << 32) | the bits of s8 from the instruction after the site"""
        img = bytearray(HI - LO)
        def put(off, ws): struct.pack_into(f'<{len(ws)}I', img, off - LO, *ws)
        words, puts, _, _ = build()
        put(AREA, words)
        for site, (ws, _) in puts.items(): put(site, ws)
        after = 0x38de30
        put(after, [0xd3607d29,    # lsl x9,x9,#32
                    0x1e260100,    # fmov w0,s8
                    0xaa090000,    # orr x0,x0,x9
                    0xfc4107e8,    # ldr d8,[sp],#0x10
                    0xa8c17bf3,    # ldp x19,x30,[sp],#0x10
                    0xd65f03c0])   # ret
        e1, e2, e3 = 0x390000, 0x390100, 0x390200
        put(e3, [0xaa0103e0, B(e3 + 4, 0x6ab028)])   # mov x0,x1 (the scene object); b to the getter, which returns to the caller
        self.e3 = e3
        for e, to in ((e1, 0x38de2c), (e2, 0x38de70)):
            put(e, [0xa9bf7bf3,     # stp x19,x30,[sp,#-0x10]!
                    0xfc1f0fe8,     # str d8,[sp,#-0x10]!
                    0x1e270008,     # fmov s8,w0
                    0xaa0103f3,     # mov x19,x1
                    B(e + 16, to)])
        return bytes(img), e1, e2

    def run_cases(self, cases):
        img, e1, e2 = self.image()
        args = []
        for entry, value, rate in cases:
            e = {1: e1, 2: e2, 3: self.e3}[entry]
            args += [f'{e - LO:x}', f'{STATE + (patch.sw_cube if entry == 3 else patch.sw_ndsr) - LO:x}', f'{value:x}', f'{rate & 0xffffffff:x}', '1']
        with tempfile.TemporaryDirectory() as d:
            p = Path(d)
            (p / 'm.c').write_text(HARNESS); (p / 'img.bin').write_bytes(img)
            subprocess.run(['xcrun', 'clang', '-Wall', '-Werror', str(p / 'm.c'), '-o', str(p / 'g')], check=True)
            r = subprocess.run([str(p / 'g'), str(p / 'img.bin'), *args], capture_output=True, text=True)
        if r.returncode == 77: self.skipTest('no MAP_JIT memory here (a sandbox)')
        self.assertEqual(r.returncode, 0, r.stderr)
        return [int(x, 16) for x in r.stdout.split()]

    def test_ndsr_rate(self):
        f = lambda x: struct.unpack('<I', struct.pack('<f', x))[0]
        rates = (1.0, 1.375, 1.5, 1.875, 2.0, 2.25)
        cases = [(1, sw, f(x)) for sw in (0, 1) for x in rates] + [(2, sw, f(x)) for sw in (0, 1) for x in rates]
        got = self.run_cases(cases)
        for (entry, sw, bits), out in zip(cases, got):
            self.assertEqual(out >> 32, 0x1234, 'x9 holds [x19+0xf0], as the site loaded it')
            want = max(bits, TWO) if entry == 1 and sw else bits   # the meeting point raises to 2.0 when on; the fixed-rate path never
            self.assertEqual(out & 0xffffffff, want, f'path {entry}, DM_BNZ_NDSR_RATE={sw}, rate {struct.unpack("<f", struct.pack("<I", bits))[0]}')


    def test_cube_interval(self):
        values = (8, 1, 16, 24, 0, -1)
        cases = [(3, n, v) for n in (0, 1, 8, 16, 64) for v in values]
        for (_, n, v), out in zip(cases, self.run_cases(cases)):
            got = struct.unpack('<i', struct.pack('<I', out & 0xffffffff))[0]
            want = max(v, n) if n and v >= 1 else v   # at least n for a positive value; 0 and negative values are the game's
            self.assertEqual(got, want, f'CubeMapShotInterval {v}, DM_BNZ_CUBE_INTERVAL={n}')


if __name__ == '__main__':
    unittest.main()
