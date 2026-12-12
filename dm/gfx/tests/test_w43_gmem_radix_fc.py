#!/usr/bin/env python3
"""Wave 43-2 tests for O(1) 2-level GPU radix gmem_map (L1 128 MiB / L2 64 KiB) and DMSH_GMEM_LOG_FC (219) write-log compile-out.
Runs translator + dmsh_rewrite checks on PC and Mac, and full Metal 4 GPU verification + microbenchmarks on macOS."""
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
from test_dmsh_raw_last import ATOMG_INC, HELPER2, LDG, RW_ATOM_HELPER2, RW_LOAD_HELPER2, T4_DIR   # noqa: E402

TOOLS = Path(__file__).resolve().parents[1] / 'tools'
sys.path.insert(0, str(TOOLS))
import dmsh_abi as abi   # noqa: E402
import dmsh_chain   # noqa: E402
from dmsh_rewrite import gmem_log_fc, raw_cache_by_value, raw_noinline   # noqa: E402

tree = ast.parse((TOOLS / 'dmsh_build.py').read_text())
scope = {'dmsh_chain': dmsh_chain}
exec(compile(ast.Module(body=[n for n in tree.body if isinstance(n, ast.Assign) and any(getattr(t, 'id', None) == 'MAC_METAL' for t in n.targets)], type_ignores=[]),
             str(TOOLS / 'dmsh_build.py'), 'exec'), scope)
MAC_METAL = scope['MAC_METAL']


RADIX_GPU_RUNNER = r'''#import <Metal/Metal.h>
#include "t_mtl4.h"
#include <mach/mach_time.h>
#include <stdio.h>
#include <string.h>

enum { TOTAL_BYTES = 540672, NPOOLS = 6, LANES = 64, CASES = 12 };
// 0: 128 MiB full-L1 pool at 0x08000000..0x10000000 (1-load L1 direct hit)
// 1: 128 KiB L2-aligned pool at 0x18020000..0x18040000 (2-load L2 hit)
// 2: 4 KiB sub-64 KiB pool at 0x18080000..0x18081000 (L2 0xFFFF -> binary search fallback)
// 3: 4 KiB adjacent sub-64 KiB pool at 0x18081000..0x18082000 (same 64 KiB page -> 0xFFFF fallback)
// 4: 128 KiB pool in an L1 overflow (0xFFFFFFFF) chunk at 0x20000000..0x20020000 (forced L1 overflow fallback)
// 5: 4 KiB pool above 512 GiB at 0x8000000000..0x8000001000 (addrHigh >= 128 -> fallback)
static const uint64_t GUEST[NPOOLS] = {
    0x08000000ull, 0x18020000ull, 0x18080000ull, 0x18081000ull, 0x20000000ull, 0x8000000000ull
};
static const uint64_t LEN[NPOOLS] = {
    0x08000000ull, 0x00020000ull, 0x00001000ull, 0x00001000ull, 0x00020000ull, 0x00001000ull
};
static const uint32_t MAGIC_VAL[NPOOLS] = {
    0x11110001u, 0x22220002u, 0x33330003u, 0x44440004u, 0x55550005u, 0x66660006u
};

static double mach_ms(uint64_t dt) {
    mach_timebase_info_data_t tb; mach_timebase_info(&tb);
    return (double)dt * (double)tb.numer / (double)tb.denom / 1e6;
}

int main(int ac, char **av) { @autoreleasepool {
    id<MTLDevice> d = MTLCreateSystemDefaultDevice(); NSError *e = nil;
    id<MTLLibrary> l = [d newLibraryWithURL:[NSURL fileURLWithPath:@(av[1])] error:&e];
    if (!l) { puts(e.description.UTF8String); return 1; }
    id<MTLComputePipelineState> ps = t4_cps(t4_fn(l, @"k_radix"), &e);
    id<MTLComputePipelineState> ps_bench = t4_cps(t4_fn(l, @"k_bench"), &e);
    if (!ps || !ps_bench) { puts(e.description.UTF8String); return 1; }

    id<MTLBuffer> pool[NPOOLS];
    for (int p = 0; p < NPOOLS; p++) {
        // Pool 0 represents a 128 MiB guest range backed by a 4 KiB buffer at its tested offset (delta shifted so tested offset lands in-bounds).
        NSUInteger blen = p == 0 ? 4096 : (NSUInteger)LEN[p];
        pool[p] = [d newBufferWithLength:blen options:MTLResourceStorageModeShared];
        uint32_t *w = pool[p].contents;
        for (NSUInteger i = 0; i < blen / 4; i++) w[i] = MAGIC_VAL[p];
    }

    id<MTLBuffer> map = [d newBufferWithLength:TOTAL_BYTES options:MTLResourceStorageModeShared];
    uint32_t *t = map.contents;
    memset(t, 0, TOTAL_BYTES);
    for (int k = 1; k < 8192; k++) memset(t + k * 8, 0xff, 8);
    uint32_t *l1 = t + 65536;
    uint16_t *l2_base = (uint16_t *)(t + 69632);
    uint32_t l2_used = 0;

    for (int p = 0; p < NPOOLS; p++) {
        uint64_t lo = GUEST[p], hi = lo + LEN[p];
        // For pool 0 (128 MiB guest range), test offset 0..4095 so delta = pool[0].gpuAddress - lo maps [lo, lo+4096) into pool[0].
        uint64_t delta = pool[p].gpuAddress - lo;
        uint64_t *ent = (uint64_t *)(t + (p + 1) * 8);
        ent[0] = lo; ent[1] = hi; ent[2] = delta;
        if (hi - lo <= UINT32_MAX && (lo >> 32) == ((hi - 1) >> 32)) t[(p + 1) * 8 + 7] = (uint32_t)(hi - lo);
        if (lo >= (4096ull << 27)) continue;
        if (p == 4) {
            l1[lo >> 27] = 0xFFFFFFFFu;   // force L1 capacity overflow fallback
            continue;
        }
        uint64_t c0 = lo >> 27, c1 = (hi - 1) >> 27;
        for (uint64_t c = c0; c <= c1; c++) {
            uint64_t clo = c << 27, chi = clo + (1ull << 27);
            if (lo <= clo && hi >= chi) {
                l1[c] = 0x80000000u | (uint32_t)(p + 1);
                continue;
            }
            uint32_t cur = l1[c], slot = (cur & 0xC0000000u) == 0x40000000u ? (cur & 0x3FFFFFFFu) : l2_used++;
            l1[c] = 0x40000000u | slot;
            uint16_t *l2 = l2_base + (size_t)slot * 2048;
            uint64_t plo = lo > clo ? lo : clo, phi = hi < chi ? hi : chi;
            for (uint64_t pg = (plo - clo) >> 16; pg <= ((phi - 1) - clo) >> 16; pg++) {
                uint64_t pg_lo = clo + (pg << 16), pg_hi = pg_lo + 65536ull;
                l2[pg] = (lo <= pg_lo && hi >= pg_hi && l2[pg] == 0) ? (uint16_t)(p + 1) : 0xFFFFu;
            }
        }
    }
    t[7] = 1u;   // radix enabled

    static const uint64_t ADDRS[CASES] = {
        0x08000000ull,     // 0: L1 full-chunk direct hit (pool 0)
        0x10000000ull,     // 1: L1 unmapped chunk miss -> 0
        0x18020004ull,     // 2: L2 64 KiB direct hit (pool 1)
        0x1803fffcull,     // 3: L2 64 KiB second page hit (pool 1)
        0x18000000ull,     // 4: L2 unmapped 64 KiB page miss -> 0
        0x18080008ull,     // 5: L2 0xFFFF sub-64 KiB fallback hit (pool 2)
        0x18081008ull,     // 6: L2 0xFFFF adjacent sub-64 KiB fallback hit (pool 3)
        0x18082000ull,     // 7: L2 0xFFFF unmapped gap in same 64 KiB page -> 0
        0x20000004ull,     // 8: L1 0xFFFFFFFF overflow fallback hit (pool 4)
        0x20030000ull,     // 9: L1 0xFFFFFFFF overflow fallback unmapped -> 0
        0x8000000004ull,   // 10: >= 512 GiB fallback hit (pool 5)
        0x8000002000ull    // 11: >= 512 GiB fallback unmapped -> 0
    };
    static const uint32_t WANT[CASES] = {
        0x11110001u, 0u, 0x22220002u, 0x22220002u, 0u, 0x33330003u, 0x44440004u, 0u, 0x55550005u, 0u, 0x66660006u, 0u
    };

    id<MTLBuffer> abuf = [d newBufferWithBytes:ADDRS length:sizeof ADDRS options:MTLResourceStorageModeShared];
    id<MTLBuffer> obuf = [d newBufferWithLength:CASES * 4 options:MTLResourceStorageModeShared];
    int bad = 0;

    // Pass 1: radix enabled (t[7] == 1)
    {
        T4 *c = t4_begin(); id<MTL4ComputeCommandEncoder> ce = t4_compute(c);
        [ce setComputePipelineState:t4_keep(c, ps)];
        t4_buf(c, ce, T4_CS, map, 0, 0); t4_buf(c, ce, T4_CS, abuf, 0, 1); t4_buf(c, ce, T4_CS, obuf, 0, 2);
        for (int p = 0; p < NPOOLS; p++) t4_use(c, pool[p]);
        [ce dispatchThreads:MTLSizeMake(CASES, 1, 1) threadsPerThreadgroup:MTLSizeMake(CASES, 1, 1)];
        t4_end(c, ce); t4_wait(c);
        const uint32_t *got = obuf.contents;
        for (int i = 0; i < CASES; i++) if (got[i] != WANT[i]) { bad++; printf("radix case %d: got 0x%x want 0x%x\n", i, got[i], WANT[i]); }
    }
    // Pass 2: legacy 256 KiB buffer (t[7] == 0, length exactly 262144 -> must NOT OOB!)
    {
        id<MTLBuffer> legacy = [d newBufferWithBytes:map.contents length:262144 options:MTLResourceStorageModeShared];
        ((uint32_t *)legacy.contents)[7] = 0u;
        memset(obuf.contents, 0xaa, CASES * 4);
        T4 *c = t4_begin(); id<MTL4ComputeCommandEncoder> ce = t4_compute(c);
        [ce setComputePipelineState:t4_keep(c, ps)];
        t4_buf(c, ce, T4_CS, legacy, 0, 0); t4_buf(c, ce, T4_CS, abuf, 0, 1); t4_buf(c, ce, T4_CS, obuf, 0, 2);
        for (int p = 0; p < NPOOLS; p++) t4_use(c, pool[p]);
        [ce dispatchThreads:MTLSizeMake(CASES, 1, 1) threadsPerThreadgroup:MTLSizeMake(CASES, 1, 1)];
        t4_end(c, ce); t4_wait(c);
        const uint32_t *got = obuf.contents;
        for (int i = 0; i < CASES; i++) if (got[i] != WANT[i]) { bad++; printf("legacy case %d: got 0x%x want 0x%x\n", i, got[i], WANT[i]); }
    }
    // Microbenchmark: 131072 threads * 64 lookups = 8.39M misses of register cache across scattered 64 KiB pools (radix L1/L2 vs legacy binary search)
    {
        enum { NTH = 131072 };
        id<MTLBuffer> sink = [d newBufferWithLength:NTH * 4 options:MTLResourceStorageModeShared];
        // Populate 256 disjoint 64 KiB pools in L2 so binary search does all 13 steps while radix hits L2 in 2 loads.
        memset(t, 0, TOTAL_BYTES);
        for (int k = 1; k < 8192; k++) memset(t + k * 8, 0xff, 8);
        l2_used = 0;
        for (int k = 0; k < 256; k++) {
            uint64_t lo = 0x18000000ull + (uint64_t)k * 0x20000ull;   // every other 64 KiB page (128 KiB stride)
            uint64_t hi = lo + 0x10000ull;
            uint64_t *ent = (uint64_t *)(t + (k + 1) * 8);
            ent[0] = lo; ent[1] = hi; ent[2] = pool[1].gpuAddress - lo;
            t[(k + 1) * 8 + 7] = 0x10000u;
            uint64_t c = lo >> 27;
            if ((l1[c] & 0xC0000000u) != 0x40000000u) l1[c] = 0x40000000u | l2_used++;
            uint16_t *l2 = l2_base + (size_t)(l1[c] & 0x3FFFFFFFu) * 2048;
            l2[(lo - (c << 27)) >> 16] = (uint16_t)(k + 1);
        }
        double best_radix = 1e9, best_bsearch = 1e9;
        for (int mode = 0; mode < 2; mode++) {
            t[7] = mode == 0 ? 1u : 0u;
            for (int r = 0; r < 5; r++) {
                uint64_t t0 = mach_absolute_time();
                T4 *c = t4_begin(); id<MTL4ComputeCommandEncoder> ce = t4_compute(c);
                [ce setComputePipelineState:t4_keep(c, ps_bench)];
                t4_buf(c, ce, T4_CS, map, 0, 0); t4_buf(c, ce, T4_CS, sink, 0, 1);
                t4_use(c, pool[1]);
                [ce dispatchThreads:MTLSizeMake(NTH, 1, 1) threadsPerThreadgroup:MTLSizeMake(256, 1, 1)];
                t4_end(c, ce); t4_wait(c);
                double ms = mach_ms(mach_absolute_time() - t0);
                if (mode == 0 && ms < best_radix) best_radix = ms;
                if (mode == 1 && ms < best_bsearch) best_bsearch = ms;
            }
        }
        printf("radix_bench: radix=%.3f ms bsearch=%.3f ms speedup=%.2fx\n", best_radix, best_bsearch, best_bsearch / best_radix);
    }
    printf("radix_bad=%d\n", bad);
    return bad != 0;
} }
'''

GLOG_FC_GPU_RUNNER = r'''#import <Metal/Metal.h>
#include "t_mtl4.h"
#include <mach/mach_time.h>
#include <stdio.h>
#include <string.h>

static double mach_ms(uint64_t dt) {
    mach_timebase_info_data_t tb; mach_timebase_info(&tb);
    return (double)dt * (double)tb.numer / (double)tb.denom / 1e6;
}

static id<MTLComputePipelineState> make_cps(id<MTLLibrary> lib, NSString *name, int set_fc, BOOL val) {
    NSError *e = nil;
    id<MTL4Compiler> comp = [t4_dev() newCompilerWithDescriptor:[MTL4CompilerDescriptor new] error:&e];
    MTL4LibraryFunctionDescriptor *ld = [MTL4LibraryFunctionDescriptor new]; ld.library = lib; ld.name = name;
    MTL4ComputePipelineDescriptor *cd = [MTL4ComputePipelineDescriptor new];
    MTLFunctionConstantValues *cv = [MTLFunctionConstantValues new];
    if (set_fc) [cv setConstantValue:&val type:MTLDataTypeBool atIndex:219];
    MTL4SpecializedFunctionDescriptor *sd = [MTL4SpecializedFunctionDescriptor new]; sd.functionDescriptor = ld; sd.constantValues = cv;
    cd.computeFunctionDescriptor = sd;
    id<MTLComputePipelineState> ps = [comp newComputePipelineStateWithDescriptor:cd compilerTaskOptions:nil error:&e];
    if (!ps) printf("cps err: %s\n", e.localizedDescription.UTF8String);
    return ps;
}

int main(int ac, char **av) { @autoreleasepool {
    id<MTLDevice> d = MTLCreateSystemDefaultDevice(); NSError *e = nil;
    id<MTLLibrary> l = [d newLibraryWithURL:[NSURL fileURLWithPath:@(av[1])] error:&e];
    if (!l) { puts(e.description.UTF8String); return 1; }
    id<MTLComputePipelineState> ps_undef = make_cps(l, @"k_log", 0, NO);
    id<MTLComputePipelineState> ps_on    = make_cps(l, @"k_log", 1, NO);   // dm_gmem_log_off = false -> live
    id<MTLComputePipelineState> ps_off   = make_cps(l, @"k_log", 1, YES);  // dm_gmem_log_off = true  -> compiled out
    id<MTLComputePipelineState> ps_bon   = make_cps(l, @"k_log_bench", 1, NO);
    id<MTLComputePipelineState> ps_boff  = make_cps(l, @"k_log_bench", 1, YES);
    if (!ps_undef || !ps_on || !ps_off || !ps_bon || !ps_boff) return 1;

    id<MTLBuffer> pool = [d newBufferWithLength:65536 options:MTLResourceStorageModeShared];
    id<MTLBuffer> map  = [d newBufferWithLength:540672 options:MTLResourceStorageModeShared];
    id<MTLBuffer> logb = [d newBufferWithLength:1024 options:MTLResourceStorageModeShared];
    uint32_t *t = map.contents; memset(t, 0, 540672);
    for (int k = 1; k < 8192; k++) memset(t + k * 8, 0xff, 8);
    uint64_t guest = 0x10000000ull;
    uint64_t *ent = (uint64_t *)(t + 8);
    ent[0] = guest; ent[1] = guest + 65536; ent[2] = pool.gpuAddress - guest; t[8 + 7] = 65536;
    t[65536 + (guest >> 27)] = 0x40000000u;
    ((uint16_t *)(t + 69632))[0] = 1u;
    t[7] = 1u;

    int bad = 0;
    id<MTLComputePipelineState> pss[3] = {ps_undef, ps_on, ps_off};
    uint32_t want_bits[3] = {2u, 2u, 0u};
    for (int m = 0; m < 3; m++) {
        memset(logb.contents, 0, 1024);
        *(uint32_t *)pool.contents = 10u;
        T4 *c = t4_begin(); id<MTL4ComputeCommandEncoder> ce = t4_compute(c);
        [ce setComputePipelineState:t4_keep(c, pss[m])];
        t4_buf(c, ce, T4_CS, map, 0, 0); t4_buf(c, ce, T4_CS, logb, 0, 1);
        t4_use(c, pool);
        [ce dispatchThreads:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
        t4_end(c, ce); t4_wait(c);
        uint32_t bits = *(uint32_t *)logb.contents;
        uint32_t val = *(uint32_t *)pool.contents;
        if (bits != want_bits[m] || val != 11u) {
            bad++; printf("mode %d: bits=0x%x (want 0x%x) val=%u (want 11)\n", m, bits, want_bits[m], val);
        }
    }
    // Microbenchmark: 65536 threads each performing 32 raw atomic writes with FC 219 OFF (atomic OR live) vs ON (compiled out)
    {
        enum { NTH = 65536 };
        double best_on = 1e9, best_off = 1e9;
        for (int mode = 0; mode < 2; mode++) {
            for (int r = 0; r < 5; r++) {
                memset(logb.contents, 0, 1024);
                uint64_t t0 = mach_absolute_time();
                T4 *c = t4_begin(); id<MTL4ComputeCommandEncoder> ce = t4_compute(c);
                [ce setComputePipelineState:t4_keep(c, mode == 0 ? ps_bon : ps_boff)];
                t4_buf(c, ce, T4_CS, map, 0, 0); t4_buf(c, ce, T4_CS, logb, 0, 1);
                t4_use(c, pool);
                [ce dispatchThreads:MTLSizeMake(NTH, 1, 1) threadsPerThreadgroup:MTLSizeMake(256, 1, 1)];
                t4_end(c, ce); t4_wait(c);
                double ms = mach_ms(mach_absolute_time() - t0);
                if (mode == 0 && ms < best_on) best_on = ms;
                if (mode == 1 && ms < best_off) best_off = ms;
            }
        }
        printf("glog_fc_bench: live=%.3f ms compiled_out=%.3f ms speedup=%.2fx\n", best_on, best_off, best_on / best_off);
    }
    printf("glog_fc_bad=%d\n", bad);
    return bad != 0;
} }
'''


def _xlate_path():
    return os.environ.get('XLATE') or os.environ.get('DMSH_TEST_XLATE')


class W43GmemRadixAndFc(Translated):
    def setUp(self):
        xp = _xlate_path()
        if not xp:
            self.skipTest('set XLATE or DMSH_TEST_XLATE to the offline translator')
        self._old_xlate = os.environ.get('DMSH_TEST_XLATE')
        os.environ['DMSH_TEST_XLATE'] = xp

    def tearDown(self):
        if self._old_xlate is None:
            os.environ.pop('DMSH_TEST_XLATE', None)
        else:
            os.environ['DMSH_TEST_XLATE'] = self._old_xlate

    def test_abi_constants_under_256(self):
        self.assertEqual(abi.GMEM_L1_SHIFT, 27)
        self.assertEqual(abi.GMEM_L1_BITS, 12)
        self.assertEqual(abi.GMEM_L2_SHIFT, 16)
        self.assertEqual(abi.GMEM_L2_TABLES, 64)
        self.assertEqual(abi.GMEM_LOG_FC, 219)
        for name in ('GMEM_L1_SHIFT', 'GMEM_L1_BITS', 'GMEM_L2_SHIFT', 'GMEM_L2_TABLES', 'GMEM_LOG_FC'):
            self.assertLess(getattr(abi, name), 0x100)

    def test_dmsh_raw_find_emits_two_level_radix(self):
        code = (s2r_tid(9), s2r_tid(5), LDG, STORE, (LDG[0], LDG[1] | 4 << 40), STORE)
        msl = self.translate(b''.join(inst(*waiting(i)) for i in code) + inst(*EXIT), shared=0x1000)
        m = HELPER2.search(msl)
        self.assertTrue(m, msl[:3000])
        find = msl[msl.index('dmsh_raw_find('):msl.index(m.group(1) + '(')]
        for tok in ('>> uint(27)', '>> uint(16)', '65536', '69632', '65535', '128u', '>> uint(21)'):
            self.assertIn(tok, find, find[:2000])

    def test_gmem_log_fc_wraps_atomic_or_and_is_idempotent(self):
        code = (s2r_tid(9), s2r_tid(5), LDG, STORE, ATOMG_INC, STORE)
        msl = self.translate(b''.join(inst(*waiting(i)) for i in code) + inst(*EXIT), shared=0x1000)
        rewritten = raw_cache_by_value(raw_noinline(msl))
        self.assertIn('constant bool dm_gmem_log_off [[function_constant(219)]];', rewritten)
        self.assertIn('constant bool dm_gmem_log_live = is_function_constant_defined(dm_gmem_log_off) ? !dm_gmem_log_off : true;', rewritten)
        self.assertIn('if (dm_gmem_log_live)', rewritten)
        # Idempotent across repeated calls
        self.assertEqual(raw_noinline(rewritten), rewritten)
        self.assertEqual(gmem_log_fc(rewritten), rewritten)
        # Read-only shader with no gmem_log atomic OR must NOT get dm_gmem_log_off
        ro_code = (s2r_tid(9), s2r_tid(5), LDG, STORE, (LDG[0], LDG[1] | 4 << 40), STORE)
        ro_msl = raw_noinline(self.translate(b''.join(inst(*waiting(i)) for i in ro_code) + inst(*EXIT), shared=0x1000))
        self.assertNotIn('dm_gmem_log_off', ro_msl)

    @unittest.skipUnless(shutil.which('xcrun') and sys.platform == 'darwin', 'needs Metal')
    def test_radix_lookup_and_benchmark_on_gpu(self):
        code = (s2r_tid(9), s2r_tid(5), LDG, STORE, (LDG[0], LDG[1] | 4 << 40), STORE)
        msl = self.translate(b''.join(inst(*waiting(i)) for i in code) + inst(*EXIT), shared=0x1000)
        m = HELPER2.search(msl)
        self.assertTrue(m)
        kernel = raw_noinline(
            msl[:msl.index('kernel void main0')]
            + f'kernel void k_radix(const device {m.group(2)}& map [[buffer(0)]], const device uint2* addr [[buffer(1)]], device uint* out [[buffer(2)]], uint id [[thread_position_in_grid]])\n'
            + '{\n    uint c0=0u,c1=0u,c2=0u,c3=0u,c4=0u,c5=0u,c6=0u,c7=0u,c8=0u,c9=0u;\n'
            + f'    out[id] = uint({m.group(1)}(int(addr[id].x), int(addr[id].y), map, c0,c1,c2,c3,c4,c5,c6,c7,c8,c9));\n}}\n'
            + f'kernel void k_bench(const device {m.group(2)}& map [[buffer(0)]], device uint* sink [[buffer(1)]], uint id [[thread_position_in_grid]])\n'
            + '{\n    uint acc = 0u;\n    for (uint s = 0u; s < 64u; s++)\n    {\n'
            + '        uint idx = (id + s * 17u) & 255u;\n'
            + '        int lo = int(0x18000000u + idx * 0x20000u + ((id & 63u) << 2));\n'
            + '        int e = dmsh_raw_find(lo, 0, map);\n'
            + '        acc += uint(e);\n    }\n    sink[id] = acc;\n}\n'
        )
        with tempfile.TemporaryDirectory() as w:
            w = Path(w)
            (w / 'k.metal').write_text(kernel)
            r = subprocess.run(MAC_METAL + [str(w / 'k.metal'), '-o', str(w / 'k.air')], capture_output=True, text=True)
            self.assertEqual(r.returncode, 0, r.stderr[-3000:])
            subprocess.run(['xcrun', '-sdk', 'macosx', 'metallib', str(w / 'k.air'), '-o', str(w / 'k.metallib')], check=True)
            (w / 'r.m').write_text(RADIX_GPU_RUNNER)
            subprocess.run(['clang', '-fobjc-arc', '-I', T4_DIR, '-framework', 'Metal', '-framework', 'Foundation', str(w / 'r.m'), '-o', str(w / 'r')], check=True, capture_output=True)
            out = subprocess.run([str(w / 'r'), str(w / 'k.metallib')], capture_output=True, text=True)
            if out.returncode == 2:
                self.skipTest(out.stdout.strip())
            print(out.stdout.strip())
            self.assertEqual(out.returncode, 0, out.stdout + out.stderr)
            self.assertIn('radix_bad=0', out.stdout)

    @unittest.skipUnless(shutil.which('xcrun') and sys.platform == 'darwin', 'needs Metal')
    def test_gmem_log_fc_compile_out_and_benchmark_on_gpu(self):
        code = (s2r_tid(9), s2r_tid(5), LDG, STORE, ATOMG_INC, STORE)
        msl = self.translate(b''.join(inst(*waiting(i)) for i in code) + inst(*EXIT), shared=0x1000)
        ml = RW_LOAD_HELPER2.search(msl)
        ma = RW_ATOM_HELPER2.search(msl)
        self.assertTrue(ml and ma, msl[:4000])
        kernel = raw_noinline(
            msl[:msl.index('kernel void main0')]
            + f'kernel void k_log(device {ml.group(2)}& map [[buffer(0)]], device {ma.group(3)}& log [[buffer(1)]])\n'
            + '{\n    uint c0=0u,c1=0u,c2=0u,c3=0u,c4=0u,c5=0u,c6=0u,c7=0u,c8=0u,c9=0u,c10=0u,c11=0u;\n'
            + f'    (void){ma.group(1)}(0x10000000, 0, 10, 11, map, log, c0,c1,c2,c3,c4,c5,c6,c7,c8,c9,c10,c11);\n}}\n'
            + f'kernel void k_log_bench(device {ml.group(2)}& map [[buffer(0)]], device {ma.group(3)}& log [[buffer(1)]], uint id [[thread_position_in_grid]])\n'
            + '{\n    uint c0=0u,c1=0u,c2=0u,c3=0u,c4=0u,c5=0u,c6=0u,c7=0u,c8=0u,c9=0u,c10=0u,c11=0u;\n'
            + '    int base = int(0x10000000u + ((id & 16383u) << 2));\n'
            + '    for (int s = 0; s < 32; s++)\n'
            + f'        (void){ma.group(1)}(base, 0, s, s + 1, map, log, c0,c1,c2,c3,c4,c5,c6,c7,c8,c9,c10,c11);\n}}\n'
        )
        with tempfile.TemporaryDirectory() as w:
            w = Path(w)
            (w / 'k.metal').write_text(kernel)
            r = subprocess.run(MAC_METAL + [str(w / 'k.metal'), '-o', str(w / 'k.air')], capture_output=True, text=True)
            self.assertEqual(r.returncode, 0, r.stderr[-3000:])
            subprocess.run(['xcrun', '-sdk', 'macosx', 'metallib', str(w / 'k.air'), '-o', str(w / 'k.metallib')], check=True)
            (w / 'r.m').write_text(GLOG_FC_GPU_RUNNER)
            subprocess.run(['clang', '-fobjc-arc', '-I', T4_DIR, '-framework', 'Metal', '-framework', 'Foundation', str(w / 'r.m'), '-o', str(w / 'r')], check=True, capture_output=True)
            out = subprocess.run([str(w / 'r'), str(w / 'k.metallib')], capture_output=True, text=True)
            if out.returncode == 2:
                self.skipTest(out.stdout.strip())
            print(out.stdout.strip())
            self.assertEqual(out.returncode, 0, out.stdout + out.stderr)
            self.assertIn('glog_fc_bad=0', out.stdout)


if __name__ == '__main__':
    unittest.main()
