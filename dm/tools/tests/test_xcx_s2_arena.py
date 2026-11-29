"""Xenoblade Chronicles X Switch 2 Edition 2.0.0's allocator cuts (dm/games/0400453019AA8001/patches.py): the outer region 60 GB → 12 GB and the first arena 4 GB + 128 KB →
512 MB + 128 KB. No game files: the words are the patch file's own. Each original and replacement word is evaluated (movz, movk, orr of a bitmask immediate: the only forms the
cuts use) and the arena's three sizes are checked to agree, as the arena code uses them (the bump rounded down to 64 KB, the base = new bump + region base - size, the stored
capacity), before and after; the outer region must hold the arena, sit above the startup probe's room (the 9 GiB app_pool) and fit the profile's alias region. On an arm64 Mac
the same sequences run natively and must give the same values."""
import importlib.util
from pathlib import Path
import platform
import shutil
import struct
import subprocess
import sys
import tempfile
import unittest

REPO = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(REPO / 'dm/games'))
import game   # noqa: E402

spec = importlib.util.spec_from_file_location('xcx_s2_patches', REPO / 'dm/games/0400453019AA8001/patches.py')
assert spec is not None and spec.loader is not None
patch = importlib.util.module_from_spec(spec); spec.loader.exec_module(patch)

BUILD = 'cecd404955035a51747c746cfa652e10'
M64 = (1 << 64) - 1
MOV_X8_128K = 0xd2a00048   # movz x8,#0x2,lsl#16: the word before the capacity's movk (the survey's 'mov xN,#0x20000' at the arena function's +0x70)


def word(h): return struct.unpack('<I', bytes.fromhex(h))[0]


def bitmask(n, immr, imms):   # an AArch64 logical immediate (64-bit)
    length = (n << 6 | (~imms & 0x3f)).bit_length() - 1
    size, ones = 1 << length, (imms & ((1 << length) - 1)) + 1
    elt = (1 << ones) - 1
    elt = ((elt >> immr) | (elt << (size - immr))) & ((1 << size) - 1) if immr else elt
    out = 0
    for k in range(0, 64, size): out |= elt << k
    return out


def run(words, regs=None):
    """Evaluate movz / movk / orr xD,xzr,#imm (64-bit); returns the registers"""
    regs = dict(regs or {})
    for w in words:
        rd, hw, imm16 = w & 31, (w >> 21) & 3, (w >> 5) & 0xffff
        if w & 0xff800000 == 0xd2800000: regs[rd] = imm16 << (16 * hw)                                                       # movz
        elif w & 0xff800000 == 0xf2800000: regs[rd] = (regs[rd] & ~(0xffff << (16 * hw)) & M64) | imm16 << (16 * hw)        # movk
        elif w & 0xff8003e0 == 0xb20003e0: regs[rd] = bitmask((w >> 22) & 1, (w >> 16) & 0x3f, (w >> 10) & 0x3f)           # orr xD, xzr, #imm
        else: raise AssertionError(f'{w:#010x}: not a form the cuts use')
    return regs


def rows(): return {off: (old, new) for off, old, new, _ in patch.CUTS[BUILD]}


def sequences(which):
    """(register, words) of each value: the outer size (x0), the bump size (x9), the subtraction (x10), the stored capacity (x8), original or new words"""
    r, i = rows(), 0 if which == 'old' else 1
    return [(0, [word(r[0xadbb84][i])]), (9, [word(r[0xae37b0][i]), word(r[0xae37bc][i])]), (10, [word(r[0xae37f8][i]), word(r[0xae3804][i])]),
            (8, [MOV_X8_128K, word(r[0xae3814][i])])]


def values(which): return [run(ws)[reg] for reg, ws in sequences(which)]


def signed(v): return v - (1 << 64) if v >> 63 else v


class Values(unittest.TestCase):
    def test_original_words(self):   # what the game asks for: 60 GB, and a first arena of 4 GB + 128 KB
        outer, bump, sub, cap = values('old')
        self.assertEqual(outer, 60 << 30)
        self.assertEqual((bump, signed(sub), cap), ((4 << 30) + 0x2ffff, -((4 << 30) + 0x20000), (4 << 30) + 0x20000))

    def test_new_words(self):
        outer, bump, sub, cap = values('new')
        self.assertEqual(outer, 12 << 30)
        self.assertEqual((bump, signed(sub), cap), ((512 << 20) + 0x2ffff, -((512 << 20) + 0x20000), (512 << 20) + 0x20000))

    def test_the_arena_sizes_agree(self):
        # the bump rounded down to 64 KB, the base (new bump + region base - size) and the stored capacity: the arena starts at the region's base and ends at its capacity, both builds
        for which in ('old', 'new'):
            outer, bump, sub, cap = values(which)
            new_bump = bump & ~0xffff & M64   # from an empty outer region
            self.assertEqual(new_bump, cap, which)
            self.assertEqual((new_bump + sub) & M64, 0, f'{which}: the arena base is the region base')
            self.assertEqual(cap % 0x10000, 0, which)
            self.assertLess(cap, outer, f'{which}: the arena fits its outer region')

    def test_the_outer_region_fits_and_stays_above_the_probe(self):
        outer, *_ = values('new')
        g = game.load('0400453019AA8001')
        self.assertEqual(g.get('mem_map_limit'), 'on', 'the probe stops at the pool only with the pool limit on')
        self.assertGreater(outer, g.int('app_pool'), "the startup probe keeps its size only when a map fails: the region must be larger than the pool's room")
        self.assertLessEqual(0x3e00000 + outer + (64 << 20), g.int('mem_alias'), "the SDK's node area, the 12 GB region and the 64 MB one in the alias region")

    def test_every_row_is_one_word_of_the_rule(self):
        # the registered rows are the function rule's cuts at 2.0.0's two function starts, word for word; nothing else in main is cut
        (rule,) = patch.MATCH_CUTS['main']
        got = [(start + o, a, b) for (start, fn) in zip((0xadbb84, 0xae37a0), rule['functions']) for o, a, b, _ in fn['cuts']]
        self.assertEqual(got, [c[:3] for c in patch.CUTS[BUILD]])
        self.assertTrue(all(len(a) == len(b) == 8 for _, a, b in got))
        self.assertEqual(list(patch.CUTS), [BUILD])


HARNESS = r'''#include <libkern/OSCacheControl.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
int main(int argc, char **argv) {
    static uint8_t code[0x1000];
    FILE *f = fopen(argv[1], "rb"); if (!f) return 2;
    size_t n = fread(code, 1, sizeof code, f); fclose(f);
    uint8_t *r = mmap(NULL, 0x4000, PROT_READ | PROT_WRITE | PROT_EXEC, MAP_PRIVATE | MAP_ANON | MAP_JIT, -1, 0);
    if (r == MAP_FAILED) return 77;
    pthread_jit_write_protect_np(0); memcpy(r, code, n); pthread_jit_write_protect_np(1);
    sys_icache_invalidate(r, 0x4000);
    for (int k = 2; k < argc; k++) {   /* each argument: the offset of one sequence, which returns its value in x0 */
        uint64_t (*fn)(void) = (uint64_t (*)(void))(void *)(r + strtoul(argv[k], 0, 16));
        printf("%llx\n", (unsigned long long)fn());
    }
    return 0;
}
'''


@unittest.skipUnless(sys.platform == 'darwin' and platform.machine() == 'arm64' and shutil.which('xcrun'), 'runs the words natively on an arm64 Mac')
class Native(unittest.TestCase):
    def test_the_words_give_the_same_values(self):
        img, starts, want = bytearray(), [], []
        for which in ('old', 'new'):
            for reg, ws in sequences(which):
                starts.append(len(img))
                body = ws + [0xaa0003e0 | reg << 16, 0xd65f03c0]   # mov x0, xN; ret
                img += struct.pack(f'<{len(body)}I', *body)
            want += values(which)
        with tempfile.TemporaryDirectory() as d:
            p = Path(d)
            (p / 'm.c').write_text(HARNESS); (p / 'img.bin').write_bytes(bytes(img))
            subprocess.run(['xcrun', 'clang', '-Wall', '-Werror', str(p / 'm.c'), '-o', str(p / 'g')], check=True)
            r = subprocess.run([str(p / 'g'), str(p / 'img.bin'), *(f'{s:x}' for s in starts)], capture_output=True, text=True)
        if r.returncode == 77: self.skipTest('no MAP_JIT memory here (a sandbox)')
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual([int(x, 16) for x in r.stdout.split()], want)


if __name__ == '__main__':
    unittest.main()
