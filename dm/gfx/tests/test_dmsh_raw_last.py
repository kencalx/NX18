#!/usr/bin/env python3
"""Raw global memory lookups that start from the entry chosen last (GlobalToStorage.TryGenerateRawStorageOp): through the offline translator (dmsh_xlate, arch sm86), a compute shader's two loads
through an address it cannot trace share one zero-initialized register cache of that entry's range and delta (ResourceManager.GetRawCacheMemory, upstream c4c63f588: five words, six with a
write), the helper checks it with no table read before the hint and the search (dmsh_raw_find, which takes no cache reference) and refills it on a miss; on this Mac's GPU a load and atomic
writes share the cache and log the right pools; and the translated helper reads
what the pool table names on a run of addresses that hit, leave and come back to pools: adjacent pools, a gap, an address above 4 GiB, a hinted chunk, one lookup after another in each lane.
A second cache slot for shaders with two or more lookup sites (upstream 8d2f6b576); loads sharing a base within 4 KiB coalesce into one dmsh_raw_base lookup (upstream
83493e948, RawCoalesced). Needs DMSH_TEST_XLATE (the translator) like the other translator tests."""
import ast
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parent))
from test_dmsh_ampere_mem import EXIT, Translated, inst   # noqa: E402
from test_dmsh_ampere_alu import STORE, waiting, s2r_tid   # noqa: E402

TOOLS = Path(__file__).resolve().parents[1] / 'tools'
tree = ast.parse((TOOLS / 'dmsh_build.py').read_text())
sys.path.insert(0, str(TOOLS)); import dmsh_chain   # noqa: E402  (the line names its deployment target, dmsh_chain.MAC_MIN_FLAG)
scope = {'dmsh_chain': dmsh_chain}
exec(compile(ast.Module(body=[n for n in tree.body if isinstance(n, ast.Assign) and any(getattr(t, 'id', None) == 'MAC_METAL' for t in n.targets)], type_ignores=[]),
             str(TOOLS / 'dmsh_build.py'), 'exec'), scope)
MAC_METAL = scope['MAC_METAL']
from dmsh_rewrite import raw_noinline   # noqa: E402

LDG = (0x000ea200081e890f, 0x0000000405067981)   # LDG.E R6, [R5.64 + UR4]: R5 the thread index, an address the translator traces to no storage buffer
ATOMG_INC = (0x000fe200019ee100, 0x00000009050673a8)   # ATOMG.E.INC.STRONG.GPU PT, R6, [R5.64], R9: global atomic write through untraced address R5.64
CACHE5 = r', thread uint& (_\d+), thread uint& (_\d+), thread uint& (_\d+), thread uint& (_\d+), thread uint& (_\d+)'
CACHE6 = CACHE5 + r', thread uint& (_\d+)'
CACHE10 = CACHE5 + CACHE5
CACHE12 = CACHE6 + CACHE6
HELPER = re.compile(r'(?m)^int (_\d+)\(thread const int& _\d+, thread const int& _\d+, const device (_\d+)& \w+' + CACHE5 + r'\)\n\{\n')
HELPER2 = re.compile(r'(?m)^int (_\d+)\(thread const int& _\d+, thread const int& _\d+, const device (_\d+)& \w+' + CACHE10 + r'\)\n\{\n')
RW_LOAD_HELPER2 = re.compile(r'(?m)^int (_\d+)\(thread const int& _\d+, thread const int& _\d+, device (_\d+)& \w+' + CACHE12 + r'\)\n\{\n')
RW_ATOM_HELPER2 = re.compile(r'(?m)^int (_\d+)\(thread const int& _\d+, thread const int& _\d+, thread const int& _\d+, thread const int& _\d+, device (_\d+)& \w+, device (_\d+)& \w+' + CACHE12 + r'\)\n\{\n')

# The pool table as the host writes it (nvn_mtl.m gmem_map, dmsh_abi.h DMSH_GMEM_MAP_*): 8,192 entries of 8 words {start lo, start hi, end lo, end hi, delta lo, delta hi, hint, span}, sorted by start,
# entry 0 empty, unused entries starting at ~0. Pools A and B are adjacent, C lies past a gap and above 4 GiB, and its 2 MiB chunk has a hint naming it (the only pool there; the gap after it is in
# the chunk too, so the hint's entry does not hold that address)
T4_DIR = str(Path(__file__).resolve().parent)   # t_mtl4.h, the Metal 4 queue and pipelines the runners below use
RUNNER = '''#import <Metal/Metal.h>
#include "t_mtl4.h"
#include <stdio.h>
#include <string.h>
enum { POOLS = 4, WORDS = 1024, LANES = 64, STEPS = 26 };
static const uint64_t GUEST[POOLS] = {0x10000000ull, 0x10001000ull, 0x200040000ull, 0x3fffff800ull};
static uint32_t value(int p, uint64_t off) { return (uint32_t)(p + 1) << 24 | (uint32_t)(off / 4); }
static int expect(uint64_t a, int64_t *pool) { for (int p = 0; p < POOLS; p++) if (a >= GUEST[p] && a < GUEST[p] + WORDS * 4) { *pool = p; return (int)value(p, a - GUEST[p]); } *pool = -1; return 0; }
int main(int ac, char **av) { @autoreleasepool {
    id<MTLDevice> d = MTLCreateSystemDefaultDevice(); NSError *e = nil;
    id<MTLLibrary> l = [d newLibraryWithURL:[NSURL fileURLWithPath:@(av[1])] error:&e]; if (!l) { puts(e.description.UTF8String); return 1; }
    id<MTLComputePipelineState> ps = t4_cps(t4_fn_cv(l, @"k", nil, &e), &e); if (!ps) { puts(e.description.UTF8String); return 1; }
    id<MTLBuffer> pool[POOLS], map = [d newBufferWithLength:540672 options:MTLResourceStorageModeShared];
    uint32_t *t = map.contents; memset(t, 0, 540672); for (int k = 1; k < 8192; k++) memset(t + k * 8, 0xff, 8);
    uint32_t *l1 = t + 65536; uint16_t *l2_base = (uint16_t *)(t + 69632); uint32_t l2_used = 0;
    for (int p = 0; p < POOLS; p++) {
        pool[p] = [d newBufferWithLength:WORDS * 4 options:MTLResourceStorageModeShared]; uint32_t *w = pool[p].contents; for (int i = 0; i < WORDS; i++) w[i] = value(p, i * 4);
        uint64_t s = GUEST[p], end = s + WORDS * 4, delta = pool[p].gpuAddress - s, *ent = (uint64_t *)(t + (p + 1) * 8); ent[0] = s; ent[1] = end; ent[2] = delta;
        if ((s >> 32) == ((end - 1) >> 32)) t[(p + 1) * 8 + 7] = WORDS * 4;
        for (uint64_t c = s >> 27; c <= ((end - 1) >> 27); c++) {
            uint64_t clo = c << 27, chi = clo + (1ull << 27);
            uint32_t cur = l1[c], slot = (cur & 0xC0000000u) == 0x40000000u ? (cur & 0x3FFFFFFFu) : l2_used++;
            l1[c] = 0x40000000u | slot;
            uint16_t *l2 = l2_base + (size_t)slot * 2048;
            uint64_t plo = s > clo ? s : clo, phi = end < chi ? end : chi;
            for (uint64_t pg = (plo - clo) >> 16; pg <= ((phi - 1) - clo) >> 16; pg++) {
                uint64_t pg_lo = clo + (pg << 16), pg_hi = pg_lo + 65536ull;
                l2[pg] = (s <= pg_lo && end >= pg_hi && l2[pg] == 0) ? (uint16_t)(p + 1) : 0xFFFFu;
            }
        }
    }
    t[7] = 1u;
    uint32_t chunk = (uint32_t)(GUEST[2] >> 32) << 11 | (uint32_t)GUEST[2] >> 21; t[(chunk & 8191) * 8 + 6] = 3 | chunk << 13;   // C's chunk: entry 3 (starts at +0x40000 inside chunk, leaving unmapped gaps both before and after)
    // D straddles a 4 GiB boundary, so its repeated loads must use the full range. Also exercise A<->B ping-pong (Slot B hits),
    // eviction by C, unmapped gaps both before (0x200000000, 0x20003fffc) and after (0x200041000) C in its hinted 2 MiB chunk, and same low word as A in a different window.
    static const int64_t SEQ[STEPS][2] = {{0, 0}, {0, 4}, {0, 8}, {1, 0}, {1, 4}, {0, 12}, {1, 8}, {0, 16}, {1, 12}, {-1, 0x10002000}, {2, 0}, {2, 4}, {-1, 0x200000000}, {-1, 0x20003fffc}, {-1, 0x200041000}, {2, 8}, {0, 20}, {2, 12}, {1, 16}, {-1, 0}, {-1, 0xfff}, {0, 24}, {0, 28}, {-1, 0x110000000}, {3, 0}, {3, 0x800}};
    id<MTLBuffer> addr = [d newBufferWithLength:LANES * STEPS * 8 options:MTLResourceStorageModeShared], out = [d newBufferWithLength:LANES * STEPS * 4 options:MTLResourceStorageModeShared];
    uint64_t *a = addr.contents; int want[LANES * STEPS];
    for (int lane = 0; lane < LANES; lane++) for (int s = 0; s < STEPS; s++) {
        uint64_t x = SEQ[s][0] < 0 ? (uint64_t)SEQ[s][1] : GUEST[SEQ[s][0]] + SEQ[s][1] + (uint64_t)(lane * 8) % (WORDS * 4 - 64); int64_t p;
        a[lane * STEPS + s] = x; want[lane * STEPS + s] = expect(x, &p);
    }
    T4 *c = t4_begin(); id<MTL4ComputeCommandEncoder> ce = t4_compute(c);
    [ce setComputePipelineState:t4_keep(c, ps)]; t4_buf(c, ce, T4_CS, map, 0, 0); t4_buf(c, ce, T4_CS, addr, 0, 1); t4_buf(c, ce, T4_CS, out, 0, 2);
    for (int p = 0; p < POOLS; p++) t4_use(c, pool[p]);
    [ce dispatchThreads:MTLSizeMake(LANES, 1, 1) threadsPerThreadgroup:MTLSizeMake(32, 1, 1)]; t4_end(c, ce); t4_wait(c);
    const int *got = out.contents; int bad = 0;
    for (int i = 0; i < LANES * STEPS; i++) if (got[i] != want[i]) { if (bad++ < 8) printf("lane %d step %d: address 0x%llx read 0x%x, want 0x%x\\n", i / STEPS, i % STEPS, a[i], got[i], want[i]); }
    printf("bad %d of %d\\n", bad, LANES * STEPS); return 0;
} }
'''


@unittest.skipUnless(os.environ.get('DMSH_TEST_XLATE'), 'set DMSH_TEST_XLATE to the offline translator')
class RawLast(Translated):
    def msl(self):
        code = (s2r_tid(9), s2r_tid(5), LDG, STORE, (LDG[0], LDG[1] | 4 << 40), STORE)   # two loads, the second 4 bytes on, each kept by a store to shared memory
        return self.translate(b''.join(inst(*waiting(i)) for i in code) + inst(*EXIT), shared=0x1000)

    def test_two_loads_share_one_zeroed_register_cache(self):
        msl = self.msl()
        m = HELPER2.search(msl)
        self.assertTrue(m, msl[:3000])
        name = m.group(1)
        cw = [m.group(i) for i in range(3, 13)]
        main = msl[msl.index('kernel void main0'):]
        words = re.findall(r'(?m)^    uint (_\d+) = 0u;$', main)
        self.assertEqual(len(words), 10, main[:800])
        calls = re.findall(name + r'\([^;]*' + r', (_\d+)' * 10 + r'\);', main)
        self.assertEqual(calls, [tuple(words)] * 2)
        helper = msl[m.end():msl.index('\n}\n', m.end())]
        # Fast path checks both Slot A (cw[0..2]) and Slot B (cw[5..7]) with zero table loads before calling pure dmsh_raw_find
        fast = helper[:helper.index('dmsh_raw_find(')]
        for w in (cw[0], cw[1], cw[2], cw[5], cw[6], cw[7]):
            self.assertIn(w, fast)
        self.assertNotIn('._m0[', fast)
        # dmsh_raw_find is pure (no thread uint& cache refs), probes the 2-level radix directory (L1 128 MiB / L2 64 KiB) first, and falls back to the 2 MiB hint + search
        find_sig = re.search(r'(?m)^int dmsh_raw_find\(([^)]+)\)', msl)
        self.assertTrue(find_sig and 'thread uint&' not in find_sig.group(1), msl[:1500])
        find = msl[msl.index('dmsh_raw_find('):msl.index(name + '(')]
        self.assertIn('>> uint(27)', find)
        self.assertIn('>> uint(16)', find)
        self.assertIn('65536', find)
        self.assertIn('69632', find)
        self.assertIn('>> uint(21)', find)
        # Miss path shifts Slot A -> Slot B and refreshes Slot A; all 10 register cache words are written
        for w in cw:
            self.assertRegex(helper, re.escape(w) + r' = ')

    @unittest.skipUnless(shutil.which('xcrun') and sys.platform == 'darwin', 'needs Metal')
    def test_reads_on_gpu(self):
        msl = self.msl()
        m = HELPER2.search(msl)
        kernel = (msl[:msl.index('kernel void main0')] +
                  f'kernel void k(const device {m.group(2)}& map [[buffer(0)]], const device uint2* addr [[buffer(1)]], device int* out [[buffer(2)]], uint id [[thread_position_in_grid]])\n'
                  '{\n    uint c0 = 0u, c1 = 0u, c2 = 0u, c3 = 0u, c4 = 0u, c5 = 0u, c6 = 0u, c7 = 0u, c8 = 0u, c9 = 0u;\n    for (int s = 0; s < 26; s++)\n    {\n        int lo = int(addr[id * 26 + s].x), hi = int(addr[id * 26 + s].y);\n'
                  f'        out[id * 26 + s] = {m.group(1)}(lo, hi, map, c0, c1, c2, c3, c4, c5, c6, c7, c8, c9);\n    }}\n}}\n')
        noinline = raw_noinline(kernel)
        self.assertIn('static __attribute__((noinline))\nint dmsh_raw_find(', noinline)
        for form, kernel in (('inline', kernel), ('noinline', noinline)):   # as spirv-cross writes it, and with the search built once (dmsh_rewrite.raw_noinline)
            with tempfile.TemporaryDirectory() as w:
                w = Path(w)
                (w / 'k.metal').write_text(kernel)
                r = subprocess.run(MAC_METAL + [str(w / 'k.metal'), '-o', str(w / 'k.air')], capture_output=True, text=True)
                self.assertEqual(r.returncode, 0, r.stderr[-3000:])
                subprocess.run(['xcrun', '-sdk', 'macosx', 'metallib', str(w / 'k.air'), '-o', str(w / 'k.metallib')], check=True)
                (w / 'r.m').write_text(RUNNER)
                subprocess.run(['clang', '-fobjc-arc', '-I', T4_DIR, '-framework', 'Metal', '-framework', 'Foundation', str(w / 'r.m'), '-o', str(w / 'r')], check=True, capture_output=True)
                out = subprocess.run([str(w / 'r'), str(w / 'k.metallib')], capture_output=True, text=True)
                if out.returncode == 2: self.skipTest(out.stdout.strip())   # no Metal 4 device (t_mtl4.h t4_dev)
                self.assertIn('bad 0 of 1664', out.stdout, form + ': ' + out.stdout + out.stderr)

    @unittest.skipUnless(shutil.which('xcrun') and sys.platform == 'darwin', 'needs Metal')
    def test_read_and_write_share_cache_and_log_pool_bits_on_gpu(self):
        # A 2-site shader with both raw load and raw atomic write shares one 12-word 2-entry cache:
        # writes hitting Slot A and Slot B (populated by earlier loads) must each log their pool's bit in gmem_log,
        # a write to a 4 GiB-straddling pool must log its bit via dmsh_raw_find, and unmapped writes log nothing.
        code = (s2r_tid(9), s2r_tid(5), LDG, STORE, ATOMG_INC, STORE)
        msl = self.translate(b''.join(inst(*waiting(i)) for i in code) + inst(*EXIT), shared=0x1000)
        ml = RW_LOAD_HELPER2.search(msl)
        ma = RW_ATOM_HELPER2.search(msl)
        self.assertTrue(ml and ma, msl[:4000])
        main = msl[msl.index('kernel void main0'):]
        words = re.findall(r'(?m)^    uint (_\d+) = 0u;$', main)
        self.assertEqual(len(words), 12, main[:800])
        kernel = (msl[:msl.index('kernel void main0')] +
                  f'kernel void k(device {ml.group(2)}& map [[buffer(0)]], device {ma.group(3)}& log [[buffer(1)]], const device uint2* addr [[buffer(2)]], device int* out [[buffer(3)]], uint id [[thread_position_in_grid]])\n'
                  '{\n    uint c0 = 0u, c1 = 0u, c2 = 0u, c3 = 0u, c4 = 0u, c5 = 0u, c6 = 0u, c7 = 0u, c8 = 0u, c9 = 0u, c10 = 0u, c11 = 0u;\n'
                  '    int lo0 = int(addr[id * 6 + 0].x), hi0 = int(addr[id * 6 + 0].y);\n'
                  f'    out[id * 6 + 0] = {ml.group(1)}(lo0, hi0, map, c0, c1, c2, c3, c4, c5, c6, c7, c8, c9, c10, c11);\n'
                  '    int lo1 = int(addr[id * 6 + 1].x), hi1 = int(addr[id * 6 + 1].y);\n'
                  f'    out[id * 6 + 1] = {ml.group(1)}(lo1, hi1, map, c0, c1, c2, c3, c4, c5, c6, c7, c8, c9, c10, c11);\n'
                  '    int lo2 = int(addr[id * 6 + 2].x), hi2 = int(addr[id * 6 + 2].y);\n'
                  f'    out[id * 6 + 2] = {ma.group(1)}(lo2, hi2, 10, 11, map, log, c0, c1, c2, c3, c4, c5, c6, c7, c8, c9, c10, c11);\n'
                  '    int lo3 = int(addr[id * 6 + 3].x), hi3 = int(addr[id * 6 + 3].y);\n'
                  f'    out[id * 6 + 3] = {ma.group(1)}(lo3, hi3, 11, 12, map, log, c0, c1, c2, c3, c4, c5, c6, c7, c8, c9, c10, c11);\n'
                  '    int lo4 = int(addr[id * 6 + 4].x), hi4 = int(addr[id * 6 + 4].y);\n'
                  f'    out[id * 6 + 4] = {ma.group(1)}(lo4, hi4, 12, 13, map, log, c0, c1, c2, c3, c4, c5, c6, c7, c8, c9, c10, c11);\n'
                  '    int lo5 = int(addr[id * 6 + 5].x), hi5 = int(addr[id * 6 + 5].y);\n'
                  f'    out[id * 6 + 5] = {ma.group(1)}(lo5, hi5, 0, 99, map, log, c0, c1, c2, c3, c4, c5, c6, c7, c8, c9, c10, c11);\n'
                  '}\n')
        rw_runner = '''#import <Metal/Metal.h>
#include "t_mtl4.h"
#include <stdio.h>
#include <string.h>
int main(int ac, char **av) { @autoreleasepool {
    id<MTLDevice> d = MTLCreateSystemDefaultDevice(); NSError *e = nil;
    id<MTLLibrary> l = [d newLibraryWithURL:[NSURL fileURLWithPath:@(av[1])] error:&e]; if (!l) { puts(e.description.UTF8String); return 1; }
    id<MTLComputePipelineState> ps = t4_cps(t4_fn_cv(l, @"k", nil, &e), &e); if (!ps) { puts(e.description.UTF8String); return 1; }
    id<MTLBuffer> pool[3], map = [d newBufferWithLength:8192 * 32 options:MTLResourceStorageModeShared], log = [d newBufferWithLength:1024 options:MTLResourceStorageModeShared];
    uint32_t *t = map.contents; memset(t, 0, 8192 * 32); memset(log.contents, 0, 1024); for (int k = 1; k < 8192; k++) memset(t + k * 8, 0xff, 8);
    // Entry 1: pool A (span != 0). Entry 2: pool B (span != 0). Entry 3: 4 GiB-straddling pool C (span == 0).
    uint64_t guest[3] = {0x10000000ull, 0x10002000ull, 0x3fffff800ull};
    for (int p = 0; p < 3; p++) {
        pool[p] = [d newBufferWithLength:4096 options:MTLResourceStorageModeShared]; uint32_t *w = pool[p].contents; for (int i = 0; i < 1024; i++) w[i] = 10 + p;
        uint64_t s = guest[p], end = s + 4096, delta = pool[p].gpuAddress - s, *ent = (uint64_t *)(t + (p + 1) * 8); ent[0] = s; ent[1] = end; ent[2] = delta;
        if ((s >> 32) == ((end - 1) >> 32)) t[(p + 1) * 8 + 7] = 4096;
    }
    id<MTLBuffer> addr = [d newBufferWithLength:6 * 8 options:MTLResourceStorageModeShared], out = [d newBufferWithLength:6 * 4 options:MTLResourceStorageModeShared];
    uint64_t *a = addr.contents;
    a[0] = guest[0];           // load from pool 1 -> Slot A = 1
    a[1] = guest[1];           // load from pool 2 -> Slot A = 2, Slot B = 1
    a[2] = guest[0] + 4;       // write to pool 1 (Slot B hit!) -> must log bit 1 and increment 10 -> 11
    a[3] = guest[1] + 4;       // write to pool 2 (Slot A hit!) -> must log bit 2 and increment 11 -> 12
    a[4] = guest[2] + 0x804;   // write to 4 GiB-straddling pool 3 -> must log bit 3 and increment 12 -> 13
    a[5] = 0x50000000ull;      // unmapped write -> must return 0 and log no extra bit
    T4 *c = t4_begin(); id<MTL4ComputeCommandEncoder> ce = t4_compute(c);
    [ce setComputePipelineState:t4_keep(c, ps)]; t4_buf(c, ce, T4_CS, map, 0, 0); t4_buf(c, ce, T4_CS, log, 0, 1); t4_buf(c, ce, T4_CS, addr, 0, 2); t4_buf(c, ce, T4_CS, out, 0, 3);
    for (int p = 0; p < 3; p++) t4_use(c, pool[p]);
    [ce dispatchThreads:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)]; t4_end(c, ce); t4_wait(c);
    uint32_t bits = *(uint32_t *)log.contents;
    uint32_t *p0 = pool[0].contents, *p1 = pool[1].contents, *p2 = pool[2].contents;
    int *got = out.contents;
    int ok = (got[0] == 10 && got[1] == 11 && got[2] == 10 && p0[1] == 11 && got[3] == 11 && p1[1] == 12 && got[4] == 12 && p2[0x201] == 13 && got[5] == 0 && bits == 0xeu);
    printf("ok=%d bits=0x%x p0[1]=%u p1[1]=%u p2[0x201]=%u got=%d,%d,%d,%d,%d,%d\\n", ok, bits, p0[1], p1[1], p2[0x201], got[0], got[1], got[2], got[3], got[4], got[5]);
    return ok ? 0 : 1;
} }
'''
        for form, src in (('inline', kernel), ('noinline', raw_noinline(kernel))):
            with tempfile.TemporaryDirectory() as w:
                w = Path(w)
                (w / 'k.metal').write_text(src)
                r = subprocess.run(MAC_METAL + [str(w / 'k.metal'), '-o', str(w / 'k.air')], capture_output=True, text=True)
                self.assertEqual(r.returncode, 0, r.stderr[-3000:])
                subprocess.run(['xcrun', '-sdk', 'macosx', 'metallib', str(w / 'k.air'), '-o', str(w / 'k.metallib')], check=True)
                (w / 'r.m').write_text(rw_runner)
                subprocess.run(['clang', '-fobjc-arc', '-I', T4_DIR, '-framework', 'Metal', '-framework', 'Foundation', str(w / 'r.m'), '-o', str(w / 'r')], check=True, capture_output=True)
                out = subprocess.run([str(w / 'r'), str(w / 'k.metallib')], capture_output=True, text=True)
                if out.returncode == 2: self.skipTest(out.stdout.strip())   # no Metal 4 device (t_mtl4.h t4_dev)
                self.assertEqual(out.returncode, 0, form + ': ' + out.stdout + out.stderr)
                self.assertIn('ok=1 bits=0xe', out.stdout, form + ': ' + out.stdout)


LDG128 = ((LDG[0] & ~(7 << 9)) | 6 << 9, (LDG[1] & ~(0xff << 16)) | 12 << 16)   # LDG.E.128 R12, [R5.64 + UR4]: size bits 73..75 = 6 (B128), R12..R15
def sts(rb, off): return (STORE[0], (STORE[1] & ~(0xffffffff << 32)) | rb << 32 | off << 40)   # STS.U32 [R9 * 16 + off], Rb
VEC_HELPER = re.compile(r'(?m)^int (_\d+)\(thread const int& _\d+, thread const int& _\d+, const device (_\d+)& \w+' + CACHE5 + r', thread spvUnsafeArray<uint, 3>& (_\d+)\)\n\{\n')
VEC_HELPER2 = re.compile(r'(?m)^int (_\d+)\(thread const int& _\d+, thread const int& _\d+, const device (_\d+)& \w+' + CACHE10 + r', thread spvUnsafeArray<uint, 3>& (_\d+)\)\n\{\n')


@unittest.skipUnless(os.environ.get('DMSH_TEST_XLATE'), 'set DMSH_TEST_XLATE to the offline translator')
class RawVector(Translated):
    """An LDG.128 through an address the translator ties to no storage buffer: one pool table lookup and one 128-bit load (Operation.GlobalVectorCount, GlobalToStorage
    GenerateRawVectorLoad), not four, the other words passed back in gmem_vec; on the GPU each of the four words is the pool's"""
    def msl(self):
        code = (s2r_tid(9), s2r_tid(5), LDG128, sts(12, 0), sts(13, 4), sts(14, 8), sts(15, 12))
        return self.translate(b''.join(inst(*waiting(i)) for i in code) + inst(*EXIT), shared=0x1000)

    def test_one_vector_load_for_the_four_words(self):
        msl = self.msl()
        m = VEC_HELPER.search(msl)
        self.assertTrue(m, msl[:3000])
        helper = msl[m.end():msl.index('\n}\n', m.end())]
        self.assertEqual(len(re.findall(r'uint4 _\d+ = \*\(reinterpret_cast<const device uint4\*>', helper)), 1, helper[-1500:])
        self.assertNotRegex(helper, r'reinterpret_cast<const device uint\*>')   # no word loads besides it
        main = msl[msl.index('kernel void main0'):]
        self.assertEqual(len(re.findall(m.group(1) + r'\(', main)), 1)
        scalar = HELPER.search(msl)
        self.assertFalse(scalar and re.search(scalar.group(1) + r'\(', main), 'a word of the 128-bit load went through the scalar helper')
        for k in range(3): self.assertRegex(main, re.escape(m.group(8)) + rf'\[{k}\]')

    def test_a_miss_zeroes_the_other_words(self):   # gmem_vec has no initial value and the caller reads its words after the call
        msl = self.msl()
        m = VEC_HELPER.search(msl)
        helper = msl[m.end():msl.index('\n}\n', m.end())]
        miss = helper[helper.rindex('return'):]
        self.assertTrue(miss.startswith('return 0;'), miss)
        before = helper[:helper.rindex('return')]
        before = before[max(before.rindex('}'), before.rindex('{')):]   # the miss path: the straight run of lines that ends in its return
        for k in range(3): self.assertIn(f'{m.group(8)}[{k}] = 0u;', before, helper[-600:])

    def test_a_64_bit_miss_zeroes_its_other_word(self):
        ldg64 = ((LDG[0] & ~(7 << 9)) | 5 << 9, (LDG[1] & ~(0xff << 16)) | 12 << 16)   # LDG.E.64 R12, [R5.64 + UR4]: size bits = 5 (B64), R12..R13
        code = (s2r_tid(9), s2r_tid(5), ldg64, sts(12, 0), sts(13, 4))
        msl = self.translate(b''.join(inst(*waiting(i)) for i in code) + inst(*EXIT), shared=0x1000)
        m = VEC_HELPER.search(msl)
        self.assertTrue(m, msl[:3000])
        helper = msl[m.end():msl.index('\n}\n', m.end())]
        self.assertIn('uint2 ', helper)
        before = helper[:helper.rindex('return')]
        before = before[max(before.rindex('}'), before.rindex('{')):]
        self.assertTrue(helper[helper.rindex('return'):].startswith('return 0;'))
        self.assertIn(f'{m.group(8)}[0] = 0u;', before, helper[-600:])
        self.assertNotIn(f'{m.group(8)}[1] = 0u;', before)

    @unittest.skipUnless(shutil.which('xcrun') and sys.platform == 'darwin', 'needs Metal')
    def test_reads_on_gpu(self):
        msl = self.msl()
        m = VEC_HELPER.search(msl)
        # each step's word 0 when words 1..3 are the next three of its pool (value() counts words), 0 where it reads no pool; the runner's addresses keep all four in one pool
        kernel = (msl[:msl.index('kernel void main0')] +
                  f'kernel void k(const device {m.group(2)}& map [[buffer(0)]], const device uint2* addr [[buffer(1)]], device int* out [[buffer(2)]], uint id [[thread_position_in_grid]])\n'
                  '{\n    uint c0 = 0u, c1 = 0u, c2 = 0u, c3 = 0u, c4 = 0u;\n    spvUnsafeArray<uint, 3> vec;\n    for (int s = 0; s < 26; s++)\n    {\n        int lo = int(addr[id * 26 + s].x), hi = int(addr[id * 26 + s].y);\n'
                  f'        vec[0] = vec[1] = vec[2] = 0xdeadu; int w = {m.group(1)}(lo, hi, map, c0, c1, c2, c3, c4, vec);\n'   # a miss must not leave them as they were
                  '        out[id * 26 + s] = (w == 0 && vec[0] == 0u && vec[1] == 0u && vec[2] == 0u) || (vec[0] == uint(w) + 1u && vec[1] == uint(w) + 2u && vec[2] == uint(w) + 3u) ? w : int(0xdead);\n    }\n}\n')
        noinline = raw_noinline(kernel)
        self.assertIn('static __attribute__((noinline))\nint dmsh_raw_find(', noinline)
        for form, kernel in (('inline', kernel), ('noinline', noinline)):   # as spirv-cross writes it, and with the search built once (dmsh_rewrite.raw_noinline)
            with tempfile.TemporaryDirectory() as w:
                w = Path(w)
                (w / 'k.metal').write_text(kernel)
                r = subprocess.run(MAC_METAL + [str(w / 'k.metal'), '-o', str(w / 'k.air')], capture_output=True, text=True)
                self.assertEqual(r.returncode, 0, r.stderr[-3000:])
                subprocess.run(['xcrun', '-sdk', 'macosx', 'metallib', str(w / 'k.air'), '-o', str(w / 'k.metallib')], check=True)
                (w / 'r.m').write_text(RUNNER)
                subprocess.run(['clang', '-fobjc-arc', '-I', T4_DIR, '-framework', 'Metal', '-framework', 'Foundation', str(w / 'r.m'), '-o', str(w / 'r')], check=True, capture_output=True)
                out = subprocess.run([str(w / 'r'), str(w / 'k.metallib')], capture_output=True, text=True)
                if out.returncode == 2: self.skipTest(out.stdout.strip())   # no Metal 4 device (t_mtl4.h t4_dev)
                self.assertIn('bad 0 of 1664', out.stdout, form + ': ' + out.stdout + out.stderr)



@unittest.skipUnless(os.environ.get('DMSH_TEST_XLATE'), 'set DMSH_TEST_XLATE to the offline translator')
class RawVectorPair(Translated):
    """Two LDG.128 in one block (lunks on PR #1813): the first's words 1..3 unused, the second's word 0 unused and its word 2 used. The first load's follower scan took the
    second's word 2 as its own (same word count, word > 0), so it read the first load's gmem_vec and the second load's memory was never read. Each LDG's words now carry
    their own group (Operation.GlobalVectorGroup): the first is one vector call, the second's word a scalar lookup of its own address"""
    def msl(self):
        a = (LDG128[0] & ~0xf, LDG128[1])   # predicate PT (64..67 = 0, stored as 7 - P): no branch around the load, so both loads are in one block
        b = (a[0], (a[1] & ~(0xff << 16) & ~(0xffffff << 40)) | 16 << 16 | 0x40 << 40)   # LDG.E.128 R16, [R5.64 + UR4 + 0x40]
        code = (s2r_tid(9), s2r_tid(5), a, b, sts(12, 0), sts(18, 4))
        return self.translate(b''.join(inst(*waiting(i)) for i in code) + inst(*EXIT), shared=0x1000)

    def test_a_word_of_the_next_load_is_not_read_from_this_ones_vector(self):
        msl = self.msl()
        vec, scalar = VEC_HELPER2.search(msl), HELPER2.search(msl)
        self.assertTrue(vec, msl[:3000])
        main = msl[msl.index('kernel void main0'):]
        self.assertEqual(len(re.findall(vec.group(1) + r'\(', main)), 1, main[:3000])
        self.assertNotRegex(main, re.escape(vec.group(13)) + r'\[\d\]', 'a word was read from the vector call\'s gmem_vec')
        self.assertTrue(scalar and len(re.findall(scalar.group(1) + r'\(', main)) == 1, 'the second load\'s word 2 has no lookup of its own:\n' + main[:3000])


# Unpredicated LDG.E [R5.64 + URZ + imm]: PT (bits 64..67 = 0) so loads live in one basic block, UR = URZ (63 in bits 32..37) so all share R5.64 directly.
LDG_PT = (LDG[0] & ~0xf, (LDG[1] & ~(0x3f << 32)) | 63 << 32)
LDG128_PT = (LDG128[0] & ~0xf, (LDG128[1] & ~(0x3f << 32)) | 63 << 32)
COALESCE_RUNNER = '''#import <Metal/Metal.h>
#include "t_mtl4.h"
#include <stdio.h>
#include <string.h>
enum { POOLS = 4, WORDS = 1024, CASES = 8, OFFS = 4 };
static const uint64_t GUEST[POOLS] = {0x10000000ull, 0x10001000ull, 0x200040000ull, 0x3fffff800ull};
static const uint32_t OFF[OFFS] = {0, 4, 16, 32};
static uint32_t value(int p, uint64_t off) { return (uint32_t)(p + 1) << 24 | (uint32_t)(off / 4); }
static int expect(uint64_t a) { for (int p = 0; p < POOLS; p++) if (a >= GUEST[p] && a < GUEST[p] + WORDS * 4) return (int)value(p, a - GUEST[p]); return 0; }
int main(int ac, char **av) { @autoreleasepool {
    id<MTLDevice> d = MTLCreateSystemDefaultDevice(); NSError *e = nil;
    id<MTLLibrary> l = [d newLibraryWithURL:[NSURL fileURLWithPath:@(av[1])] error:&e]; if (!l) { puts(e.description.UTF8String); return 1; }
    id<MTLComputePipelineState> ps = t4_cps(t4_fn_cv(l, @"k", nil, &e), &e); if (!ps) { puts(e.description.UTF8String); return 1; }
    id<MTLBuffer> pool[POOLS], map = [d newBufferWithLength:540672 options:MTLResourceStorageModeShared];
    uint32_t *t = map.contents; memset(t, 0, 540672); for (int k = 1; k < 8192; k++) memset(t + k * 8, 0xff, 8);
    uint32_t *l1 = t + 65536; uint16_t *l2_base = (uint16_t *)(t + 69632); uint32_t l2_used = 0;
    for (int p = 0; p < POOLS; p++) {
        pool[p] = [d newBufferWithLength:WORDS * 4 options:MTLResourceStorageModeShared]; uint32_t *w = pool[p].contents; for (int i = 0; i < WORDS; i++) w[i] = value(p, i * 4);
        uint64_t s = GUEST[p], end = s + WORDS * 4, delta = pool[p].gpuAddress - s, *ent = (uint64_t *)(t + (p + 1) * 8); ent[0] = s; ent[1] = end; ent[2] = delta;
        if ((s >> 32) == ((end - 1) >> 32)) t[(p + 1) * 8 + 7] = WORDS * 4;
        for (uint64_t c = s >> 27; c <= ((end - 1) >> 27); c++) {
            uint64_t clo = c << 27, chi = clo + (1ull << 27);
            uint32_t cur = l1[c], slot = (cur & 0xC0000000u) == 0x40000000u ? (cur & 0x3FFFFFFFu) : l2_used++;
            l1[c] = 0x40000000u | slot;
            uint16_t *l2 = l2_base + (size_t)slot * 2048;
            uint64_t plo = s > clo ? s : clo, phi = end < chi ? end : chi;
            for (uint64_t pg = (plo - clo) >> 16; pg <= ((phi - 1) - clo) >> 16; pg++) {
                uint64_t pg_lo = clo + (pg << 16), pg_hi = pg_lo + 65536ull;
                l2[pg] = (s <= pg_lo && end >= pg_hi && l2[pg] == 0) ? (uint16_t)(p + 1) : 0xFFFFu;
            }
        }
    }
    t[7] = 1u;
    // 0: normal hit inside pool A
    // 1: second normal hit inside pool A (cache hit fast path!)
    // 2: adjacent pool straddle: start at A end - 16 (0x10000ff0) -> +0,+4 in A, +16,+32 in adjacent pool B
    // 3: unmapped-before-pool straddle: start at A start - 16 (0x0ffffff0) -> +0,+4 unmapped (0), +16,+32 in pool A
    // 4: pool-end-into-unmapped straddle: start at B end - 16 (0x10001ff0) -> +0,+4 in B, +16,+32 unmapped (0)
    // 5: 4 GiB-straddling pool D (span == 0): start at 0x3ffffffe0 -> +0,+4 below 4 GiB, +32 above 4 GiB
    // 6: completely unmapped (0x50000000) -> all 0
    // 7: above 4 GiB pool C (0x200040100) -> all in C
    static const uint64_t BASES[CASES] = {
        0x10000040ull, 0x10000100ull, 0x10000ff0ull, 0x0ffffff0ull,
        0x10001ff0ull, 0x3ffffffe0ull, 0x50000000ull, 0x200040100ull
    };
    id<MTLBuffer> addr = [d newBufferWithLength:CASES * 8 options:MTLResourceStorageModeShared];
    id<MTLBuffer> out = [d newBufferWithLength:CASES * OFFS * 4 options:MTLResourceStorageModeShared];
    memcpy(addr.contents, BASES, sizeof BASES);
    T4 *c = t4_begin(); id<MTL4ComputeCommandEncoder> ce = t4_compute(c);
    [ce setComputePipelineState:t4_keep(c, ps)]; t4_buf(c, ce, T4_CS, map, 0, 0); t4_buf(c, ce, T4_CS, addr, 0, 1); t4_buf(c, ce, T4_CS, out, 0, 2);
    for (int p = 0; p < POOLS; p++) t4_use(c, pool[p]);
    [ce dispatchThreads:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)]; t4_end(c, ce); t4_wait(c);
    const int *got = out.contents; int bad = 0;
    for (int i = 0; i < CASES; i++) for (int j = 0; j < OFFS; j++) {
        int want = expect(BASES[i] + OFF[j]);
        if (got[i * OFFS + j] != want) { bad++; printf("case %d off %u (0x%llx): got 0x%x want 0x%x\\n", i, OFF[j], BASES[i] + OFF[j], got[i * OFFS + j], want); }
    }
    printf("bad %d of %d\\n", bad, CASES * OFFS); return bad != 0;
} }
'''


@unittest.skipUnless(os.environ.get('DMSH_TEST_XLATE'), 'set DMSH_TEST_XLATE to the offline translator')
class RawCoalesced(Translated):
    """Same-base raw global loads coalesce onto one dmsh_raw_base(startLo, startHi, maxNeed) lookup + zero-call inline LoadRawOff helpers,
    remaining bit-exact across normal cache hits, adjacent-pool straddles, unmapped-before-pool straddles, pool-end straddles, and 4 GiB-straddling pools."""
    def msl(self):
        # Four unpredicated scalar loads at +0, +4, +16, +32 from the same base [R5.64 + UR4]
        def ldg_off(rd, off):
            return (LDG_PT[0], (LDG_PT[1] & ~(0xff << 16) & ~(0xffffff << 40)) | rd << 16 | off << 40)
        code = (s2r_tid(9), s2r_tid(5),
                ldg_off(6, 0), ldg_off(7, 4), ldg_off(8, 16), ldg_off(10, 32),
                sts(6, 0), sts(7, 4), sts(8, 8), sts(10, 12))
        return self.translate(b''.join(inst(*waiting(i)) for i in code) + inst(*EXIT), shared=0x1000)

    def test_four_same_base_loads_coalesce_to_one_base_lookup(self):
        msl = self.msl()
        self.assertIn('int dmsh_raw_base(', msl)
        main = msl[msl.index('kernel void main0'):]
        self.assertEqual(len(re.findall(r'dmsh_raw_base\(', main)), 1, main)
        # Coalesced load helper takes no gmem_map buffer and makes no dmsh_raw_find call
        off_fn = re.search(r'(?m)^int (_\d+)\(([^)]+)\)\n\{\n    (?:int|uint) _\d+ = (?:uint\()?_\d+ \+ 4\)?;\n    bool ', msl)
        self.assertTrue(off_fn, msl[:4000])
        body = msl[off_fn.end():msl.index('\n}\n', off_fn.end())]
        self.assertNotIn('dmsh_raw_find(', body)
        self.assertEqual(len(re.findall(rf'\b{off_fn.group(1)}\(', main)), 4, main)

    @unittest.skipUnless(shutil.which('xcrun') and sys.platform == 'darwin', 'needs Metal')
    def test_coalesced_reads_and_boundary_straddles_on_gpu(self):
        msl = self.msl()
        bm = re.search(r'(?m)^int dmsh_raw_base\(thread const int& _\d+, thread const int& _\d+, thread const int& _\d+, const device (_\d+)& \w+' + CACHE5 + r', thread uint& _\d+, thread uint& _\d+, thread uint& _\d+, thread uint& _\d+, thread uint& _\d+, thread uint& _\d+\)', msl)
        self.assertTrue(bm, msl[:4000])
        off_fn = re.search(r'(?m)^int (_\d+)\([^)]+\)\n\{\n    (?:int|uint) _\d+ = (?:uint\()?_\d+ \+ 4\)?;\n    bool ', msl)
        self.assertTrue(off_fn, msl[:4000])
        kernel = (msl[:msl.index('kernel void main0')] +
                  f'kernel void k(const device {bm.group(1)}& map [[buffer(0)]], const device uint2* bases [[buffer(1)]], device int* out [[buffer(2)]])\n'
                  '{\n    uint c0 = 0u, c1 = 0u, c2 = 0u, c3 = 0u, c4 = 0u;\n'
                  '    uint h0lo = 0u, h0hi = 0u, h1lo = 0u, h1hi = 0u, sp = 0u, r1 = 0u;\n'
                  '    const int offs[4] = {0, 4, 16, 32};\n'
                  '    for (int i = 0; i < 8; i++)\n    {\n'
                  '        int lo = int(bases[i].x), hi = int(bases[i].y);\n'
                  '        int r0 = dmsh_raw_base(lo, hi, 36, map, c0, c1, c2, c3, c4, h0lo, h0hi, h1lo, h1hi, sp, r1);\n'
                  '        for (int j = 0; j < 4; j++)\n'
                  f'            out[i * 4 + j] = {off_fn.group(1)}(int(h0lo), int(h0hi), r0, int(h1lo), int(h1hi), int(sp), int(r1), offs[j]);\n'
                  '    }\n}\n')
        for form, src in (('inline', kernel), ('noinline', raw_noinline(kernel))):
            with tempfile.TemporaryDirectory() as w:
                w = Path(w)
                (w / 'k.metal').write_text(src)
                r = subprocess.run(MAC_METAL + [str(w / 'k.metal'), '-o', str(w / 'k.air')], capture_output=True, text=True)
                self.assertEqual(r.returncode, 0, r.stderr[-3000:])
                subprocess.run(['xcrun', '-sdk', 'macosx', 'metallib', str(w / 'k.air'), '-o', str(w / 'k.metallib')], check=True)
                (w / 'r.m').write_text(COALESCE_RUNNER)
                subprocess.run(['clang', '-fobjc-arc', '-I', T4_DIR, '-framework', 'Metal', '-framework', 'Foundation', str(w / 'r.m'), '-o', str(w / 'r')], check=True, capture_output=True)
                out = subprocess.run([str(w / 'r'), str(w / 'k.metallib')], capture_output=True, text=True)
                if out.returncode == 2: self.skipTest(out.stdout.strip())   # no Metal 4 device (t_mtl4.h t4_dev)
                self.assertEqual(out.returncode, 0, form + ': ' + out.stdout + out.stderr)
                self.assertIn('bad 0 of 32', out.stdout, form + ': ' + out.stdout)

    @unittest.skipUnless(shutil.which('xcrun') and sys.platform == 'darwin', 'needs Metal')
    def test_two_entry_base_reads_and_boundary_straddles_on_gpu(self):
        # Adding a second raw site enables the 2-entry cache in dmsh_raw_base (Slot A + Slot B); exercise
        # Pool A <-> Pool B ping-pong, Pool C eviction, boundary straddles, and unmapped addresses on the GPU.
        def ldg_off(rd, ra, off):
            return (LDG_PT[0], (LDG_PT[1] & ~(0xff << 16) & ~(0xff << 24) & ~(0xffffff << 40)) | rd << 16 | ra << 24 | off << 40)
        code = (s2r_tid(9), s2r_tid(5),
                ldg_off(6, 5, 0), ldg_off(7, 5, 4), ldg_off(8, 5, 16), ldg_off(10, 5, 32),
                ldg_off(11, 9, 0),
                sts(6, 0), sts(7, 4), sts(8, 8), sts(10, 12), sts(11, 16))
        msl = self.translate(b''.join(inst(*waiting(i)) for i in code) + inst(*EXIT), shared=0x1000)
        bm = re.search(r'(?m)^int dmsh_raw_base\(thread const int& _\d+, thread const int& _\d+, thread const int& _\d+, const device (_\d+)& \w+' + CACHE10 + r', thread uint& _\d+, thread uint& _\d+, thread uint& _\d+, thread uint& _\d+, thread uint& _\d+, thread uint& _\d+\)', msl)
        self.assertTrue(bm, msl[:4000])
        off_fn = re.search(r'(?m)^int (_\d+)\([^)]+\)\n\{\n    (?:int|uint) _\d+ = (?:uint\()?_\d+ \+ 4\)?;\n    bool ', msl)
        self.assertTrue(off_fn, msl[:4000])
        kernel = (msl[:msl.index('kernel void main0')] +
                  f'kernel void k(const device {bm.group(1)}& map [[buffer(0)]], const device uint2* bases [[buffer(1)]], device int* out [[buffer(2)]])\n'
                  '{\n    uint c0 = 0u, c1 = 0u, c2 = 0u, c3 = 0u, c4 = 0u, c5 = 0u, c6 = 0u, c7 = 0u, c8 = 0u, c9 = 0u;\n'
                  '    uint h0lo = 0u, h0hi = 0u, h1lo = 0u, h1hi = 0u, sp = 0u, r1 = 0u;\n'
                  '    const int offs[4] = {0, 4, 16, 32};\n'
                  '    // Run twice in alternating order (0,7,0,7 then 0..7) so Slot B hits and eviction are exercised before writing final results\n'
                  '    const int warm[4] = {0, 7, 0, 7};\n'
                  '    for (int w = 0; w < 4; w++) {\n'
                  '        int lo = int(bases[warm[w]].x), hi = int(bases[warm[w]].y);\n'
                  '        (void)dmsh_raw_base(lo, hi, 36, map, c0, c1, c2, c3, c4, c5, c6, c7, c8, c9, h0lo, h0hi, h1lo, h1hi, sp, r1);\n'
                  '    }\n'
                  '    for (int i = 0; i < 8; i++)\n    {\n'
                  '        int lo = int(bases[i].x), hi = int(bases[i].y);\n'
                  '        int r0 = dmsh_raw_base(lo, hi, 36, map, c0, c1, c2, c3, c4, c5, c6, c7, c8, c9, h0lo, h0hi, h1lo, h1hi, sp, r1);\n'
                  '        for (int j = 0; j < 4; j++)\n'
                  f'            out[i * 4 + j] = {off_fn.group(1)}(int(h0lo), int(h0hi), r0, int(h1lo), int(h1hi), int(sp), int(r1), offs[j]);\n'
                  '    }\n}\n')
        for form, src in (('inline', kernel), ('noinline', raw_noinline(kernel))):
            with tempfile.TemporaryDirectory() as w:
                w = Path(w)
                (w / 'k.metal').write_text(src)
                r = subprocess.run(MAC_METAL + [str(w / 'k.metal'), '-o', str(w / 'k.air')], capture_output=True, text=True)
                self.assertEqual(r.returncode, 0, r.stderr[-3000:])
                subprocess.run(['xcrun', '-sdk', 'macosx', 'metallib', str(w / 'k.air'), '-o', str(w / 'k.metallib')], check=True)
                (w / 'r.m').write_text(COALESCE_RUNNER)
                subprocess.run(['clang', '-fobjc-arc', '-I', T4_DIR, '-framework', 'Metal', '-framework', 'Foundation', str(w / 'r.m'), '-o', str(w / 'r')], check=True, capture_output=True)
                out = subprocess.run([str(w / 'r'), str(w / 'k.metallib')], capture_output=True, text=True)
                if out.returncode == 2: self.skipTest(out.stdout.strip())   # no Metal 4 device (t_mtl4.h t4_dev)
                self.assertEqual(out.returncode, 0, form + ': ' + out.stdout + out.stderr)
                self.assertIn('bad 0 of 32', out.stdout, form + ': ' + out.stdout)


def _cf(opcode, offset):   # an Ampere CALL.REL / RET (InstEmitAmpere AmpereOpcodes): guard PT, offset in bytes from the next instruction at bits 34..81, condition PT at 87..89
    v = opcode | 7 << 12 | 255 << 24 | ((offset // 4) & (2 ** 48 - 1)) << 34 | 7 << 87
    return v >> 64, v & (2 ** 64 - 1)
def call(at, to): return _cf(0x944, (to - at - 1) * 16)
RET = _cf(0x950, 0)
RAW_READ = re.compile(r'(?m)^int (_\d+)\(thread const int& _\d+, thread const int& _\d+, (?:const )?device _\d+& \w+((?:, thread uint& _\d+)+)\)\n\{\n')
RAW_ATOM = re.compile(r'(?m)^int (_\d+)\(thread const int& _\d+, thread const int& _\d+, thread const int& _\d+, thread const int& _\d+, device (_\d+)& \w+, device (_\d+)& \w+((?:, thread uint& _\d+)+)\)\n\{\n')


@unittest.skipUnless(os.environ.get('DMSH_TEST_XLATE'), 'set DMSH_TEST_XLATE to the offline translator')
class RawAcrossFunctions(Translated):
    """The register cache is the whole shader's (ResourceManager.GetRawCacheMemory), but GlobalToStorage runs once per guest function (CALL / RET subroutines, TranslatorContext.Translate):
    a write in one function and raw reads in another must agree on the six words. Before ResourceManager.RawCacheIndex, a write in a function translated after one with only reads hit
    the cache's five-word array (IndexOutOfRangeException: the shader failed to translate), and a function with only reads refilled five words, so a later write hitting that entry
    logged the entry the cache held before (gmem_log, the host's record of which pools the GPU wrote). A function with two lookup sites adds the second slot (upstream 8d2f6b576),
    six words more, which the shader's other functions leave alone"""
    def msl(self, prog):
        return self.translate(b''.join(inst(*(waiting(i) if i in (LDG, ATOMG_INC, STORE) else i)) for i in prog), shared=0x1000)

    def test_a_write_in_a_called_function(self):   # main reads, the function it calls writes
        msl = self.msl([s2r_tid(9), s2r_tid(5), LDG, STORE, call(4, 6), EXIT, ATOMG_INC, STORE, RET])
        main = msl[msl.index('kernel void main0'):]
        self.assertEqual(len(re.findall(r'(?m)^    uint (_\d+) = 0u;$', main)), 12, main[:600])   # the called function's load and atomic: two sites, the second slot
        reads = RAW_READ.findall(msl)
        self.assertTrue(reads, msl[:3000])
        for name, words in reads: self.assertIn(words.count('thread uint&'), (6, 12), name)

    def reads_then_write(self):   # main reads, calls a function that reads, then writes
        return self.msl([s2r_tid(9), s2r_tid(5), LDG, STORE, call(4, 8), ATOMG_INC, STORE, EXIT, LDG, STORE, RET])

    def test_a_read_in_a_called_function_keeps_the_index(self):
        msl = self.reads_then_write()
        reads = RAW_READ.findall(msl)
        self.assertEqual(len(reads), 2, msl[:3000])   # main's read and the called function's
        for name, words in reads:
            self.assertIn(words.count('thread uint&'), (6, 12), name)
            m = re.search(r'(?m)^int ' + name + r'\(', msl); body = msl[m.end():msl.index('\n}\n', m.end())]
            self.assertRegex(body, re.escape(words.split()[-1]) + r' = ', name + ': the miss does not refill the index')

    def test_a_shader_without_a_write_keeps_five_words(self):   # two functions, no write in either: no index word, as before (the rule.s other side)
        msl = self.msl([s2r_tid(9), s2r_tid(5), LDG, STORE, call(4, 6), EXIT, LDG, STORE, RET])
        main = msl[msl.index('kernel void main0'):]
        self.assertEqual(len(re.findall(r'(?m)^    uint (_\d+) = 0u;$', main)), 5, main[:600])

    @unittest.skipUnless(shutil.which('xcrun') and sys.platform == 'darwin', 'needs Metal')
    def test_a_write_after_a_called_functions_read_logs_its_pool_on_gpu(self):
        # main's read caches pool A (entry 1), the called function's read refills the cache with pool B (entry 2), then a write to B hits the cache: it must log entry 2, not 1
        msl = self.reads_then_write()
        reads = {name: words for name, words in RAW_READ.findall(msl)}
        main = msl[msl.index('kernel void main0'):]
        mine = [n for n in reads if re.search(r'\b' + n + r'\(', main)]
        other = [n for n in reads if n not in mine]
        atom = RAW_ATOM.search(msl)
        self.assertTrue(len(mine) == 1 and len(other) == 1 and atom, msl[:3000])
        def args(name): return ', '.join(f'c{k}' for k in range(reads[name].count('thread uint&')))
        m_map = re.search(r'(?m)^int ' + mine[0] + r'\(thread const int& _\d+, thread const int& _\d+, (?:const )?device (_\d+)&', msl).group(1)
        kernel = (msl[:msl.index('kernel void main0')] +
                  f'kernel void k(device {m_map}& map [[buffer(0)]], device {atom.group(3)}& log [[buffer(1)]], const device uint2* addr [[buffer(2)]], device int* out [[buffer(3)]], uint id [[thread_position_in_grid]])\n'
                  '{\n    uint c0 = 0u, c1 = 0u, c2 = 0u, c3 = 0u, c4 = 0u, c5 = 0u, c6 = 0u, c7 = 0u, c8 = 0u, c9 = 0u, c10 = 0u, c11 = 0u;\n'
                  f'    out[0] = {mine[0]}(int(addr[0].x), int(addr[0].y), map, {args(mine[0])});\n'
                  f'    out[1] = {other[0]}(int(addr[1].x), int(addr[1].y), map, {args(other[0])});\n'
                  f'    out[2] = {atom.group(1)}(int(addr[1].x), int(addr[1].y), 20, 21, map, log, {", ".join(f"c{k}" for k in range(atom.group(4).count("thread uint&")))});\n'
                  '}\n')
        runner = """#import <Metal/Metal.h>
#include "t_mtl4.h"
#include <stdio.h>
#include <string.h>
int main(int ac, char **av) { @autoreleasepool {
    id<MTLDevice> d = MTLCreateSystemDefaultDevice(); NSError *e = nil;
    id<MTLLibrary> l = [d newLibraryWithURL:[NSURL fileURLWithPath:@(av[1])] error:&e]; if (!l) { puts(e.description.UTF8String); return 1; }
    id<MTLComputePipelineState> ps = t4_cps(t4_fn_cv(l, @"k", nil, &e), &e); if (!ps) { puts(e.description.UTF8String); return 1; }
    id<MTLBuffer> pool[2], map = [d newBufferWithLength:8192 * 32 options:MTLResourceStorageModeShared], log = [d newBufferWithLength:1024 options:MTLResourceStorageModeShared];
    uint32_t *t = map.contents; memset(t, 0, 8192 * 32); memset(log.contents, 0, 1024); for (int k = 1; k < 8192; k++) memset(t + k * 8, 0xff, 8);
    uint64_t guest[2] = {0x10000000ull, 0x20000000ull};
    for (int p = 0; p < 2; p++) {
        pool[p] = [d newBufferWithLength:4096 options:MTLResourceStorageModeShared]; uint32_t *w = pool[p].contents; for (int i = 0; i < 1024; i++) w[i] = 10 * (p + 1);
        uint64_t s = guest[p], *ent = (uint64_t *)(t + (p + 1) * 8); ent[0] = s; ent[1] = s + 4096; ent[2] = pool[p].gpuAddress - s; t[(p + 1) * 8 + 7] = 4096;
    }
    id<MTLBuffer> addr = [d newBufferWithLength:2 * 8 options:MTLResourceStorageModeShared], out = [d newBufferWithLength:3 * 4 options:MTLResourceStorageModeShared];
    uint64_t *a = addr.contents; a[0] = guest[0]; a[1] = guest[1] + 8;
    T4 *c = t4_begin(); id<MTL4ComputeCommandEncoder> ce = t4_compute(c);
    [ce setComputePipelineState:t4_keep(c, ps)]; t4_buf(c, ce, T4_CS, map, 0, 0); t4_buf(c, ce, T4_CS, log, 0, 1); t4_buf(c, ce, T4_CS, addr, 0, 2); t4_buf(c, ce, T4_CS, out, 0, 3);
    for (int p = 0; p < 2; p++) t4_use(c, pool[p]);
    [ce dispatchThreads:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)]; t4_end(c, ce); t4_wait(c);
    uint32_t bits = *(uint32_t *)log.contents, *p1 = pool[1].contents; int *got = out.contents;
    printf("bits=0x%x got=%d,%d,%d p1[2]=%u\\n", bits, got[0], got[1], got[2], p1[2]);
    return 0;
} }
"""
        for form, src in (('inline', kernel), ('noinline', raw_noinline(kernel))):
            with tempfile.TemporaryDirectory() as w:
                w = Path(w)
                (w / 'k.metal').write_text(src)
                r = subprocess.run(MAC_METAL + [str(w / 'k.metal'), '-o', str(w / 'k.air')], capture_output=True, text=True)
                self.assertEqual(r.returncode, 0, r.stderr[-3000:])
                subprocess.run(['xcrun', '-sdk', 'macosx', 'metallib', str(w / 'k.air'), '-o', str(w / 'k.metallib')], check=True)
                (w / 'r.m').write_text(runner)
                subprocess.run(['clang', '-fobjc-arc', '-I', T4_DIR, '-framework', 'Metal', '-framework', 'Foundation', str(w / 'r.m'), '-o', str(w / 'r')], check=True, capture_output=True)
                out = subprocess.run([str(w / 'r'), str(w / 'k.metallib')], capture_output=True, text=True)
                if out.returncode == 2: self.skipTest(out.stdout.strip())   # no Metal 4 device (t_mtl4.h t4_dev)
                self.assertEqual(out.returncode, 0, form + ': ' + out.stdout + out.stderr)
                self.assertIn('bits=0x4 got=10,20,20 p1[2]=21', out.stdout, form + ': ' + out.stdout)


if __name__ == '__main__':
    unittest.main()
