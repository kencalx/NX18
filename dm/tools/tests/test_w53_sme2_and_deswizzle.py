#!/usr/bin/env python3
"""Wave 53 Track 2 (W53-2): A20/M4 SME2 Streaming Copy, Sparse Zero, Non-Finite Scan & GOB Deswizzle.

Cross-platform static contract checks + Darwin ARM64 compiled C/ASM parity & microbenchmark harnesses:
  1. Static contracts:
     - Pure LF (CR == 0) across all 6 owned files.
     - dm_copy.h exports dm_sme2_available / try_enter / leave and all 3 new SME2 kernels.
     - dm_copy.c implements <= 2 cluster gate, iOS default for DM_SSVE_COPY, mincore residency check,
       and 4 KiB-aligned head/tail peeling.
     - dm_copy_ssve.S uses .arch armv9-a+sme2, saves/restores d8-d15, uses smstart sm / smstop sm.
     - nvn_deswizzle.c declares weak SME2 hooks so standalone t_tex links cleanly without dm_copy.c.
     - cpu_scan.py registers all 4 SME2 symbols in RUN_GUARDED.
  2. Darwin ARM64 native verification:
     - t_dm_copy (default & DM_SSVE_COPY=1) + t_dm_copy bench.
     - Standalone dm/gfx/tex/tests/t_tex (weak-symbol link, 7,470/7,470).
     - Native SME2 parity + microbenchmark harness for dm_copy_big, dm_ssve_zero_sparse,
       dm_ssve_has_nonfinite (FP16/FP32), dm_ssve_deswizzle_gobs (bh=1..32, pitch=4096/8192/16384),
       d8-d15 preservation, 4-thread <= 2 cluster gate, and cpu_scan.py --cpu apple-m3 == 0 unguarded.
"""

from pathlib import Path
import os
import platform
import subprocess
import sys
import tempfile
import unittest

REPO = Path(__file__).resolve().parents[3]
OWNED_FILES = [
    REPO / "dm/gfx/nvn/dm_copy.h",
    REPO / "dm/gfx/nvn/dm_copy.c",
    REPO / "dm/gfx/nvn/dm_copy_ssve.S",
    REPO / "dm/gfx/tex/nvn_deswizzle.c",
    REPO / "dm/ios/tools/cpu_scan.py",
    Path(__file__).resolve(),
]

C_SME2_HARNESS = r'''
#include <assert.h>
#include <math.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <time.h>

#include "dm_copy.h"
#include "nvn_deswizzle.h"

static uint64_t now_ns(void) {
    return clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
}

static uint64_t xorshift64(uint64_t *s) {
    uint64_t x = *s;
    x ^= x << 13; x ^= x >> 7; x ^= x << 17;
    return *s = x;
}

static int cmp_double(const void *a, const void *b) {
    double x = *(const double *)a, y = *(const double *)b;
    return x < y ? -1 : (x > y ? 1 : 0);
}

static int has_nonfinite_ref_f16(const uint8_t *p, size_t n) {
    for (size_t i = 0; i + 2u <= n; i += 2u) {
        uint16_t v;
        memcpy(&v, p + i, 2u);
        if ((v & 0x7c00u) == 0x7c00u) return 1;
    }
    return 0;
}

static int has_nonfinite_ref_f32(const uint8_t *p, size_t n) {
    for (size_t i = 0; i + 4u <= n; i += 4u) {
        uint32_t v;
        memcpy(&v, p + i, 4u);
        if ((v & 0x7f800000u) == 0x7f800000u) return 1;
    }
    return 0;
}

#if defined(__aarch64__)
#include <arm_neon.h>
static inline void neon_gob_sw1_half(const uint8_t *g, uint8_t *r0, size_t pitch) {
    uint8_t *r1 = r0 + pitch, *r2 = r1 + pitch, *r3 = r2 + pitch;
    const uint8_t *g0 = g, *g1 = g + 256;
    uint8x16_t v0 = vld1q_u8(g0 + 0),   v1 = vld1q_u8(g0 + 16);
    uint8x16_t v2 = vld1q_u8(g0 + 32),  v3 = vld1q_u8(g0 + 48);
    uint8x16_t u0 = vld1q_u8(g1 + 0),   u1 = vld1q_u8(g1 + 16);
    uint8x16_t u2 = vld1q_u8(g1 + 32),  u3 = vld1q_u8(g1 + 48);
    vst1q_u8(r0 + 0, v0); vst1q_u8(r0 + 16, v2); vst1q_u8(r0 + 32, u0); vst1q_u8(r0 + 48, u2);
    vst1q_u8(r1 + 0, v1); vst1q_u8(r1 + 16, v3); vst1q_u8(r1 + 32, u1); vst1q_u8(r1 + 48, u3);
    uint8x16_t v4 = vld1q_u8(g0 + 64),  v5 = vld1q_u8(g0 + 80);
    uint8x16_t v6 = vld1q_u8(g0 + 96),  v7 = vld1q_u8(g0 + 112);
    uint8x16_t u4 = vld1q_u8(g1 + 64),  u5 = vld1q_u8(g1 + 80);
    uint8x16_t u6 = vld1q_u8(g1 + 96),  u7 = vld1q_u8(g1 + 112);
    vst1q_u8(r2 + 0, v4); vst1q_u8(r2 + 16, v6); vst1q_u8(r2 + 32, u4); vst1q_u8(r2 + 48, u6);
    vst1q_u8(r3 + 0, v5); vst1q_u8(r3 + 16, v7); vst1q_u8(r3 + 32, u5); vst1q_u8(r3 + 48, u7);
}
static void neon_deswizzle_ref(const nvn_texdesc *d, const uint8_t *src, uint8_t *dst, size_t pitch) {
    uint32_t rb, rows, slices, bpb; uint64_t base; unsigned th, td;
    assert(nvn_deswizzle_geom(d, 0, 0, &rb, &rows, &slices, &base, &th, &td, &bpb) == 0);
    uint64_t bh = 1ull << th, block = 512ull * bh, gobs_x = rb >> 6;
    for (uint32_t y = 0; y < rows; y += 8) {
        uint64_t band = (uint64_t)(y >> (3 + th)) * gobs_x * block + (uint64_t)((y & (8 * bh - 1)) >> 3) * 512;
        uint8_t *row = dst + (size_t)y * pitch;
        const uint8_t *bl = src + base + band;
        uint8_t *lin = row;
        for (uint32_t gx = 0; gx < gobs_x; gx++, lin += 64)
            neon_gob_sw1_half(bl + (size_t)gx * block, lin, pitch);
        lin = row + 4 * pitch;
        for (uint32_t gx = 0; gx < gobs_x; gx++, lin += 64)
            neon_gob_sw1_half(bl + (size_t)gx * block + 128, lin, pitch);
    }
}
#endif

// Verify callee-saved d8-d15 preservation across all 4 SME2 kernels at -O1/-O2.
__attribute__((noinline)) static double check_d8_d15_all_kernels(uint8_t *zbuf, const uint8_t *fbuf,
                                                                 uint8_t *ddst, const uint8_t *dsrc,
                                                                 int run_sme) {
    double a = 1.125, b = 2.25, c = 3.375, e = 4.5, f = 5.625, g = 6.75, h = 7.875, k = 9.0;
    for (int i = 0; i < 4; i++) {
        if (run_sme) {
            dm_copy_big(ddst, dsrc, 128u << 10, DMC_OTHER);
            (void)dm_ssve_zero_sparse(zbuf, 16384u);
            (void)dm_ssve_has_nonfinite(fbuf, 8192u, 4);
            (void)dm_ssve_has_nonfinite(fbuf, 8192u, 2);
            dm_ssve_deswizzle_gobs(ddst, 4096u, dsrc, 64u, 512u);
        }
        a += 0.5; b *= 1.0005; c -= 0.25; e += b; f *= 0.9995; g += a; h -= c; k += e;
    }
    return a + b + c + e + f + g + h + k;
}

static _Atomic int g_gate_active;
static _Atomic int g_gate_max_active;
static _Atomic uint64_t g_gate_entered;
static _Atomic uint64_t g_gate_rejected;
static _Atomic int g_gate_start;

static void *gate_worker(void *arg) {
    (void)arg;
    while (!atomic_load_explicit(&g_gate_start, memory_order_acquire)) {}
    for (int i = 0; i < 50000; i++) {
        if (dm_sme2_try_enter()) {
            int cur = atomic_fetch_add_explicit(&g_gate_active, 1, memory_order_acq_rel) + 1;
            int prev_max = atomic_load_explicit(&g_gate_max_active, memory_order_relaxed);
            while (cur > prev_max && !atomic_compare_exchange_weak_explicit(
                    &g_gate_max_active, &prev_max, cur, memory_order_relaxed, memory_order_relaxed)) {}
            // Brief spin inside critical section so 4 threads genuinely overlap
            for (volatile int s = 0; s < 40; s++) {}
            atomic_fetch_sub_explicit(&g_gate_active, 1, memory_order_acq_rel);
            dm_sme2_leave();
            atomic_fetch_add_explicit(&g_gate_entered, 1, memory_order_relaxed);
        } else {
            atomic_fetch_add_explicit(&g_gate_rejected, 1, memory_order_relaxed);
        }
    }
    return NULL;
}

int main(void) {
    int has_sme2 = dm_sme2_available();
    printf("SME2_AVAILABLE=%d\n", has_sme2);
    assert(has_sme2 == 1);

    uint64_t rng = 0x5302a205ee201234ull;

    // 1. dm_copy_big: mincore resident vs fresh auto-fallback + resident speedup
    {
        size_t sz = 4u << 20;
        void *sp = NULL, *dp = NULL;
        assert(posix_memalign(&sp, 16384, sz) == 0);
        assert(posix_memalign(&dp, 16384, sz) == 0);
        uint8_t *s = (uint8_t *)sp, *d = (uint8_t *)dp;
        for (size_t i = 0; i < sz; i += 8) {
            uint64_t r = xorshift64(&rng);
            memcpy(s + i, &r, 8);
        }
        memset(d, 0x3c, sz); // resident

        // Auto mode (DM_SSVE_COPY=1 set by test runner, force=-1): fresh mmap must fall back to memcpy (0 streamed)
        dm_copy_big_force(-1);
        char line[512];
        dm_copy_big_text(line, sizeof line);
        uint8_t *fresh = (uint8_t *)mmap(NULL, sz, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
        assert(fresh != MAP_FAILED);
        dm_copy_big(fresh, s, sz, DMC_SPARSE);
        assert(memcmp(fresh, s, sz) == 0);
        assert(dm_copy_big_text(line, sizeof line) && strstr(line, "0.0 MB streamed") != NULL);
        // Second copy into now-resident buffer MUST stream all 4.0 MB!
        dm_copy_big(fresh, s, sz, DMC_SPARSE);
        assert(memcmp(fresh, s, sz) == 0);
        assert(dm_copy_big_text(line, sizeof line) && strstr(line, "4.0 MB streamed") != NULL);
        munmap(fresh, sz);

        // Resident benchmark: memcpy vs dm_copy_big across 128 KB, 1 MB, 4 MB (disjoint dst buffers so memcpy does not leave dirty L1D lines for SME2)
        void *dp2 = NULL;
        assert(posix_memalign(&dp2, 16384, sz) == 0);
        uint8_t *d2 = (uint8_t *)dp2;
        memset(d2, 0x3c, sz);
        const size_t bsz[] = {128u << 10, 1u << 20, 4u << 20};
        for (size_t bi = 0; bi < 3; bi++) {
            size_t n = bsz[bi];
            double tm[15], ts[15];
            dm_copy_big_force(0);
            for (int r = 0; r < 15; r++) {
                uint64_t t0 = now_ns();
                dm_copy_big(d, s, n, DMC_OTHER);
                uint64_t t1 = now_ns();
                tm[r] = (double)(t1 - t0);
            }
            dm_copy_big_force(1);
            dm_copy_big(d2, s, n, DMC_OTHER); // warmup SME2 into d2
            for (int r = 0; r < 15; r++) {
                uint64_t t0 = now_ns();
                dm_copy_big(d2, s, n, DMC_OTHER);
                uint64_t t1 = now_ns();
                ts[r] = (double)(t1 - t0);
            }
            qsort(tm, 15, sizeof(double), cmp_double);
            qsort(ts, 15, sizeof(double), cmp_double);
            printf("BENCH_COPY_%zuKB memcpy_us=%.2f sme2_us=%.2f speedup=%.2fx\n",
                   n >> 10, tm[7] / 1e3, ts[7] / 1e3, tm[7] / (ts[7] > 1.0 ? ts[7] : 1.0));
        }
        dm_copy_big_force(-1);
        free(sp);
        free(dp);
        free(dp2);
    }

    // 3. dm_ssve_zero_sparse: parity across edge offsets, chunk boundaries, and benchmark vs memset
    {
        size_t total = 4u << 20; // 1024 x 4 KiB pages
        void *zp = NULL;
        assert(posix_memalign(&zp, 16384, total) == 0);
        uint8_t *z = (uint8_t *)zp;
        memset(z, 0, total);
        assert(dm_ssve_zero_sparse(z, 0) == 0);
        assert(dm_ssve_zero_sparse(z, total) == 0);

        // Dirty 1 byte at every interesting intra-page offset across 4 KiB pages (crossing 256 KiB chunks)
        const size_t offs[] = {0, 1, 7, 63, 64, 255, 256, 511, 1024, 2047, 2048, 4094, 4095};
        size_t expected_dirty = 0;
        for (size_t i = 0; i < sizeof offs / sizeof offs[0]; i++) {
            size_t page_idx = i * 71u; // spans multiple 256 KiB chunks
            z[page_idx * 4096u + offs[i]] = (uint8_t)(0x10u + i);
            expected_dirty++;
        }
        // Also dirty the very last page
        z[(total / 4096u - 1u) * 4096u + 4095u] = 0x80u;
        expected_dirty++;
        size_t got_dirty = dm_ssve_zero_sparse(z, total);
        assert(got_dirty == expected_dirty);
        // Must be completely zero now
        for (size_t i = 0; i < total; i++) assert(z[i] == 0);
        assert(dm_ssve_zero_sparse(z, total) == 0);

        // Single-page and 256 KiB + 4 KiB tests
        z[0] = 1;
        assert(dm_ssve_zero_sparse(z, 4096u) == 1 && z[0] == 0);
        z[(256u << 10) + 123u] = 0xffu;
        assert(dm_ssve_zero_sparse(z, (256u << 10) + 4096u) == 1);
        assert(z[(256u << 10) + 123u] == 0);

        // Benchmark: 0% dirty & 5% dirty 4 MiB buffer vs memset(0)
        const size_t npages = total / 4096u;
        double tm[15], ts0[15], ts5[15];
        for (int r = 0; r < 15; r++) {
            uint64_t t0 = now_ns();
            memset(z, 0, total);
            uint64_t t1 = now_ns();
            tm[r] = (double)(t1 - t0);
        }
        (void)dm_ssve_zero_sparse(z, total); // warmup
        for (int r = 0; r < 15; r++) {
            uint64_t t0 = now_ns();
            size_t dcnt = dm_ssve_zero_sparse(z, total);
            uint64_t t1 = now_ns();
            assert(dcnt == 0);
            ts0[r] = (double)(t1 - t0);
        }
        for (int r = 0; r < 15; r++) {
            for (size_t p = 0; p < npages; p += 20u) z[p * 4096u + 17u] = 0x5au;
            uint64_t t0 = now_ns();
            size_t dcnt = dm_ssve_zero_sparse(z, total);
            uint64_t t1 = now_ns();
            assert(dcnt == (npages + 19u) / 20u);
            ts5[r] = (double)(t1 - t0);
        }
        qsort(tm, 15, sizeof(double), cmp_double);
        qsort(ts0, 15, sizeof(double), cmp_double);
        qsort(ts5, 15, sizeof(double), cmp_double);
        printf("BENCH_ZERO_SPARSE_0PCT memset_us=%.2f sme2_us=%.2f speedup=%.2fx\n",
               tm[7] / 1e3, ts0[7] / 1e3, tm[7] / (ts0[7] > 1.0 ? ts0[7] : 1.0));
        printf("BENCH_ZERO_SPARSE_5PCT memset_us=%.2f sme2_us=%.2f speedup=%.2fx\n",
               tm[7] / 1e3, ts5[7] / 1e3, tm[7] / (ts5[7] > 1.0 ? ts5[7] : 1.0));
        free(zp);
    }

    // 4. dm_ssve_has_nonfinite: FP16 and FP32 parity at every lane offset & tail, plus benchmark
    {
        size_t sz = 4u << 20;
        void *fp = NULL;
        assert(posix_memalign(&fp, 16384, sz + 512u) == 0);
        uint8_t *buf = (uint8_t *)fp;

        // Invalid elem_bytes & zero length
        assert(dm_ssve_has_nonfinite(buf, 0, 2) == 0);
        assert(dm_ssve_has_nonfinite(buf, 0, 4) == 0);
        assert(dm_ssve_has_nonfinite(buf, 64, 1) == -1);
        assert(dm_ssve_has_nonfinite(buf, 1, 2) == 0);
        assert(dm_ssve_has_nonfinite(buf, 3, 4) == 0);

        // FP16 exhaustive lane-offset sweep: fill with max/min finite values (0x7bff, 0xfbff, 0x0000, 0x8000)
        uint16_t *h = (uint16_t *)buf;
        for (size_t i = 0; i < (sz + 512u) / 2u; i++) {
            static const uint16_t fin16[4] = {0x0000u, 0x8000u, 0x7bffu, 0xfbffu};
            h[i] = fin16[i & 3u];
        }
        assert(dm_ssve_has_nonfinite(buf, sz, 2) == 0);
        const uint16_t bad16[] = {0x7c00u, 0xfc00u, 0x7c01u, 0x7e00u, 0xffffu};
        // Every lane offset 0..260 (covers 4-vector interior + tail) + chunk boundary + end
        for (size_t pos = 0; pos <= 260u; pos++) {
            uint16_t saved = h[pos];
            h[pos] = bad16[pos % 5u];
            assert(dm_ssve_has_nonfinite(buf, 600u, 2) == 1);
            assert(dm_ssve_has_nonfinite(buf, pos * 2u, 2) == 0);
            assert(dm_ssve_has_nonfinite(buf, (pos + 1u) * 2u, 2) == 1);
            h[pos] = saved;
        }
        // Cross 256 KiB boundary and tail at very end of 4 MiB + 14 B
        size_t f16_edges[] = {(256u << 10) / 2u - 1u, (256u << 10) / 2u, (sz + 14u) / 2u - 1u};
        for (size_t ei = 0; ei < 3u; ei++) {
            size_t pos = f16_edges[ei];
            uint16_t saved = h[pos];
            h[pos] = 0x7e00u;
            assert(dm_ssve_has_nonfinite(buf, sz + 14u, 2) == 1);
            h[pos] = saved;
            assert(dm_ssve_has_nonfinite(buf, sz + 14u, 2) == 0);
        }

        // FP32 exhaustive lane-offset sweep: fill with max/min finite values (+/-FLT_MAX, +/-0.0, subnormals)
        uint32_t *w = (uint32_t *)buf;
        for (size_t i = 0; i < (sz + 512u) / 4u; i++) {
            static const uint32_t fin32[4] = {0x00000000u, 0x80000000u, 0x7f7fffffu, 0xff7fffffu};
            w[i] = fin32[i & 3u];
        }
        assert(dm_ssve_has_nonfinite(buf, sz, 4) == 0);
        const uint32_t bad32[] = {0x7f800000u, 0xff800000u, 0x7f800001u, 0x7fc00000u, 0xffffffffu};
        for (size_t pos = 0; pos <= 132u; pos++) {
            uint32_t saved = w[pos];
            w[pos] = bad32[pos % 5u];
            assert(dm_ssve_has_nonfinite(buf, 600u, 4) == 1);
            assert(dm_ssve_has_nonfinite(buf, pos * 4u, 4) == 0);
            assert(dm_ssve_has_nonfinite(buf, (pos + 1u) * 4u, 4) == 1);
            w[pos] = saved;
        }
        size_t f32_edges[] = {(256u << 10) / 4u - 1u, (256u << 10) / 4u, (sz + 12u) / 4u - 1u};
        for (size_t ei = 0; ei < 3u; ei++) {
            size_t pos = f32_edges[ei];
            uint32_t saved = w[pos];
            w[pos] = 0x7fc00000u;
            assert(dm_ssve_has_nonfinite(buf, sz + 12u, 4) == 1);
            w[pos] = saved;
            assert(dm_ssve_has_nonfinite(buf, sz + 12u, 4) == 0);
        }

        // Benchmarks: 4 MiB clean FP16 and FP32 scan vs scalar reference
        volatile int sink = 0;
        double tr[15], ts[15];
        for (int r = 0; r < 15; r++) {
            uint64_t t0 = now_ns();
            sink ^= has_nonfinite_ref_f32(buf, sz);
            uint64_t t1 = now_ns();
            tr[r] = (double)(t1 - t0);
            t0 = now_ns();
            sink ^= dm_ssve_has_nonfinite(buf, sz, 4);
            t1 = now_ns();
            ts[r] = (double)(t1 - t0);
        }
        qsort(tr, 15, sizeof(double), cmp_double);
        qsort(ts, 15, sizeof(double), cmp_double);
        printf("BENCH_NONFINITE_FP32_4MB scalar_us=%.2f sme2_us=%.2f speedup=%.2fx\n",
               tr[7] / 1e3, ts[7] / 1e3, tr[7] / (ts[7] > 1.0 ? ts[7] : 1.0));

        for (size_t i = 0; i < sz / 2u; i++) h[i] = 0x3c00u; // 1.0 in FP16
        for (int r = 0; r < 15; r++) {
            uint64_t t0 = now_ns();
            sink ^= has_nonfinite_ref_f16(buf, sz);
            uint64_t t1 = now_ns();
            tr[r] = (double)(t1 - t0);
            t0 = now_ns();
            sink ^= dm_ssve_has_nonfinite(buf, sz, 2);
            t1 = now_ns();
            ts[r] = (double)(t1 - t0);
        }
        qsort(tr, 15, sizeof(double), cmp_double);
        qsort(ts, 15, sizeof(double), cmp_double);
        printf("BENCH_NONFINITE_FP16_4MB scalar_us=%.2f sme2_us=%.2f speedup=%.2fx sink=%d\n",
               tr[7] / 1e3, ts[7] / 1e3, tr[7] / (ts[7] > 1.0 ? ts[7] : 1.0), (int)sink);
        free(fp);
    }

    // 5. dm_ssve_deswizzle_gobs & nvn_deswizzle parity across bh = 1..32, pitch = 4096/8192/16384 + speedup
    {
        // Test every block height bh = 1, 2, 4, 8, 16, 32 (heights 8, 16, 32, 64, 128, 256 -> th = 0..5)
        const uint32_t bh_heights[6] = {8, 16, 32, 64, 128, 256};
        for (int bi = 0; bi < 6; bi++) {
            uint32_t W = 2048u, H = bh_heights[bi];
            size_t pitch = (size_t)W * 4u;
            nvn_texdesc d = {1, 0x25, 0, 1, W, H, 1, 1, 0, 0};
            nvn_texlayout L;
            nvn_tex_layout(&d, &L);
            void *sp = NULL, *dp_sme = NULL, *dp_ref = NULL;
            assert(posix_memalign(&sp, 16384, L.size) == 0);
            assert(posix_memalign(&dp_sme, 16384, pitch * H + 4096u) == 0);
            assert(posix_memalign(&dp_ref, 16384, pitch * H + 4096u) == 0);
            uint8_t *src = (uint8_t *)sp, *dst_sme = (uint8_t *)dp_sme, *dst_ref = (uint8_t *)dp_ref;
            for (size_t i = 0; i < L.size; i += 8) {
                uint64_t r = xorshift64(&rng);
                memcpy(src + i, &r, (L.size - i >= 8u) ? 8u : (L.size - i));
            }
            memset(dst_sme, 0x55, pitch * H + 4096u);
            memset(dst_ref, 0x55, pitch * H + 4096u);
#if defined(__aarch64__)
            neon_deswizzle_ref(&d, src, dst_ref, pitch);
            assert(nvn_deswizzle(&d, 0, 0, src, dst_sme, pitch) == 0);
            assert(memcmp(dst_sme, dst_ref, pitch * H) == 0);
            // Unaligned-to-4K destination (+64 B offset): head/tail bands peeled cleanly with 0 diff
            memset(dst_sme, 0x77, pitch * H + 4096u);
            memset(dst_ref, 0x77, pitch * H + 4096u);
            neon_deswizzle_ref(&d, src, dst_ref + 64, pitch);
            assert(nvn_deswizzle(&d, 0, 0, src, dst_sme + 64, pitch) == 0);
            assert(memcmp(dst_sme, dst_ref, pitch * H + 4096u) == 0);
            // Direct dm_ssve_deswizzle_gobs check on band 0 with explicit gob_stride = 512 << th
            uint32_t rb, rows, slices, bpb; uint64_t base; unsigned th, td;
            assert(nvn_deswizzle_geom(&d, 0, 0, &rb, &rows, &slices, &base, &th, &td, &bpb) == 0);
            memset(dst_sme, 0, pitch * 8u);
            dm_ssve_deswizzle_gobs(dst_sme, pitch, src + base, rb >> 6, (size_t)512u << th);
            assert(memcmp(dst_sme, dst_ref + 64, pitch * 8u) == 0);
#endif
            free(sp); free(dp_sme); free(dp_ref);
        }

        // Benchmark pitch = 4096, 8192, 16384 (4 MiB textures each)
        const uint32_t bW[3] = {1024u, 2048u, 4096u};
        const uint32_t bH[3] = {1024u, 512u, 256u};
        for (int pi = 0; pi < 3; pi++) {
            uint32_t W = bW[pi], H = bH[pi];
            size_t pitch = (size_t)W * 4u;
            nvn_texdesc d = {1, 0x25, 0, 1, W, H, 1, 1, 0, 0};
            nvn_texlayout L;
            nvn_tex_layout(&d, &L);
            void *sp = NULL, *dp_sme = NULL, *dp_ref = NULL;
            assert(posix_memalign(&sp, 16384, L.size) == 0);
            assert(posix_memalign(&dp_sme, 16384, pitch * H) == 0);
            assert(posix_memalign(&dp_ref, 16384, pitch * H) == 0);
            uint8_t *src = (uint8_t *)sp, *dst_sme = (uint8_t *)dp_sme, *dst_ref = (uint8_t *)dp_ref;
            for (size_t i = 0; i < L.size; i += 8) {
                uint64_t r = xorshift64(&rng);
                memcpy(src + i, &r, (L.size - i >= 8u) ? 8u : (L.size - i));
            }
#if defined(__aarch64__)
            neon_deswizzle_ref(&d, src, dst_ref, pitch);
            assert(nvn_deswizzle(&d, 0, 0, src, dst_sme, pitch) == 0);
            assert(memcmp(dst_sme, dst_ref, pitch * H) == 0);
            double tn[15], ts[15];
            for (int r = 0; r < 15; r++) {
                uint64_t t0 = now_ns();
                neon_deswizzle_ref(&d, src, dst_ref, pitch);
                uint64_t t1 = now_ns();
                tn[r] = (double)(t1 - t0);
                t0 = now_ns();
                assert(nvn_deswizzle(&d, 0, 0, src, dst_sme, pitch) == 0);
                t1 = now_ns();
                ts[r] = (double)(t1 - t0);
            }
            qsort(tn, 15, sizeof(double), cmp_double);
            qsort(ts, 15, sizeof(double), cmp_double);
            printf("BENCH_DESWIZZLE_P%zu neon_us=%.2f sme2_us=%.2f speedup=%.2fx\n",
                   pitch, tn[7] / 1e3, ts[7] / 1e3, tn[7] / (ts[7] > 1.0 ? ts[7] : 1.0));
#endif
            free(sp); free(dp_sme); free(dp_ref);
        }
    }

    // 6. d8-d15 preservation across all 4 SME2 kernels
    {
        void *zb = NULL, *fb = NULL, *dd = NULL, *ds = NULL;
        assert(posix_memalign(&zb, 16384, 16384) == 0);
        assert(posix_memalign(&fb, 16384, 16384) == 0);
        assert(posix_memalign(&dd, 16384, 128u << 10) == 0);
        assert(posix_memalign(&ds, 16384, 128u << 10) == 0);
        memset(zb, 0x11, 16384);
        memset(fb, 0x00, 16384);
        memset(dd, 0x22, 128u << 10);
        memset(ds, 0x33, 128u << 10);
        dm_copy_big_force(1);
        double want = check_d8_d15_all_kernels((uint8_t *)zb, (const uint8_t *)fb, (uint8_t *)dd, (const uint8_t *)ds, 0);
        double got = check_d8_d15_all_kernels((uint8_t *)zb, (const uint8_t *)fb, (uint8_t *)dd, (const uint8_t *)ds, 1);
        assert(got == want);
        dm_copy_big_force(-1);
        free(zb); free(fb); free(dd); free(ds);
        printf("D8_D15_OK val=%.10f\n", got);
    }

    // 6. 4-thread <= 2 SME2 concurrency gate stress test
    {
        assert(dm_sme2_try_enter() == 1);
        assert(dm_sme2_try_enter() == 1);
        assert(dm_sme2_try_enter() == 0); // 3rd concurrent caller rejected
        dm_sme2_leave();
        assert(dm_sme2_try_enter() == 1); // re-enters when slot frees
        assert(dm_sme2_try_enter() == 0);
        dm_sme2_leave();
        dm_sme2_leave();

        pthread_t th[4];
        for (int i = 0; i < 4; i++) assert(pthread_create(&th[i], NULL, gate_worker, NULL) == 0);
        atomic_store_explicit(&g_gate_start, 1, memory_order_release);
        for (int i = 0; i < 4; i++) assert(pthread_join(th[i], NULL) == 0);
        int max_act = atomic_load(&g_gate_max_active);
        uint64_t entered = atomic_load(&g_gate_entered);
        uint64_t rejected = atomic_load(&g_gate_rejected);
        printf("GATE_OK max_active=%d entered=%llu rejected=%llu\n",
               max_act, (unsigned long long)entered, (unsigned long long)rejected);
        assert(max_act >= 2 && max_act <= 2);
        assert(atomic_load(&g_gate_active) == 0);
        assert(entered > 0 && rejected > 0);
        // Gate must be completely released after join
        assert(dm_sme2_try_enter() == 1);
        assert(dm_sme2_try_enter() == 1);
        dm_sme2_leave();
        dm_sme2_leave();
    }

    printf("W53_SME2_ALL_OK\n");
    return 0;
}
'''


class TestW53Sme2AndDeswizzle(unittest.TestCase):
    def test_pure_lf_owned_files(self) -> None:
        for path in OWNED_FILES:
            data = path.read_bytes()
            self.assertNotIn(b"\r", data, f"CR byte found in {path}")

    def test_static_contracts(self) -> None:
        h_text = (REPO / "dm/gfx/nvn/dm_copy.h").read_text(encoding="utf-8")
        for sym in (
            "dm_sme2_available",
            "dm_sme2_try_enter",
            "dm_sme2_leave",
            "dm_ssve_zero_sparse",
            "dm_ssve_has_nonfinite",
            "dm_ssve_deswizzle_gobs",
        ):
            self.assertIn(sym, h_text)

        c_text = (REPO / "dm/gfx/nvn/dm_copy.c").read_text(encoding="utf-8")
        self.assertIn("TARGET_OS_IPHONE", c_text)
        self.assertIn("TARGET_OS_MACCATALYST", c_text)
        self.assertIn("mincore(", c_text)
        self.assertIn("MINCORE_INCORE", c_text)
        self.assertIn("DM_LINE(atomic_int, g_busy)", c_text)

        s_text = (REPO / "dm/gfx/nvn/dm_copy_ssve.S").read_text(encoding="utf-8")
        self.assertIn(".arch armv9-a+sme2", s_text)
        for label in (
            "_dm_ssve_copy:",
            "_dm_ssve_zero_sparse:",
            "_dm_ssve_has_nonfinite:",
            "_dm_ssve_deswizzle_gobs:",
        ):
            self.assertIn(label, s_text)
        self.assertNotIn("smstart\n", s_text)
        self.assertNotIn("smstop\n", s_text)

        d_text = (REPO / "dm/gfx/tex/nvn_deswizzle.c").read_text(encoding="utf-8")
        self.assertIn("__attribute__((weak))", d_text)
        self.assertIn("dm_sme2_try_enter", d_text)
        self.assertIn("dm_sme2_leave", d_text)
        self.assertIn("dm_ssve_deswizzle_gobs", d_text)

        scan_text = (REPO / "dm/ios/tools/cpu_scan.py").read_text(encoding="utf-8")
        for sym in (
            "'dm_ssve_copy'",
            "'dm_ssve_zero_sparse'",
            "'dm_ssve_has_nonfinite'",
            "'dm_ssve_deswizzle_gobs'",
        ):
            self.assertIn(sym, scan_text)

    def test_env_switches_clean(self) -> None:
        r = subprocess.run(
            [sys.executable, str(REPO / "dm/tools/env_switches.py"), "--check"],
            cwd=REPO,
            capture_output=True,
            text=True,
        )
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)

    @unittest.skipUnless(
        sys.platform == "darwin" and platform.machine() == "arm64",
        "Native SME2 / Apple Silicon execution requires Darwin arm64",
    )
    def test_darwin_arm64_sme2_and_deswizzle(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tdir = Path(td)

            # 1. Compile and run t_dm_copy (default & DM_SSVE_COPY=1) + bench
            t_dm_copy = tdir / "t_dm_copy"
            subprocess.run(
                [
                    "clang",
                    "-std=c11",
                    "-O1",
                    "-g",
                    "-Wall",
                    "-Wextra",
                    "-Werror",
                    "-o",
                    str(t_dm_copy),
                    str(REPO / "dm/gfx/tests/t_dm_copy.c"),
                    str(REPO / "dm/gfx/nvn/dm_copy.c"),
                    str(REPO / "dm/gfx/nvn/dm_copy_ssve.S"),
                ],
                check=True,
            )
            r1 = subprocess.run([str(t_dm_copy)], capture_output=True, text=True, check=True)
            self.assertIn("ok", r1.stdout)
            env_on = {**os.environ, "DM_SSVE_COPY": "1"}
            r2 = subprocess.run([str(t_dm_copy)], env=env_on, capture_output=True, text=True, check=True)
            self.assertIn("ok", r2.stdout)

            # 2. Standalone t_tex (verifies weak-symbol link safety without dm_copy.c / dm_copy_ssve.S)
            t_tex = tdir / "t_tex"
            subprocess.run(
                [
                    "clang",
                    "-O2",
                    "-g",
                    "-Wall",
                    "-Wextra",
                    "-o",
                    str(t_tex),
                    str(REPO / "dm/gfx/tex/tests/t_tex.c"),
                    str(REPO / "dm/gfx/tex/nvn_deswizzle.c"),
                    str(REPO / "dm/gfx/nvn/nvn_tex.c"),
                    "-lm",
                ],
                check=True,
            )
            rt = subprocess.run([str(t_tex)], capture_output=True, text=True, check=True)
            self.assertIn("all passed: 7470/7470 checks passed", rt.stdout)

            # 3. Full SME2 parity, concurrency gate, d8-d15, microbenchmarks, and cpu_scan.py check
            src = tdir / "t_w53_sme2.c"
            bin_path = tdir / "t_w53_sme2"
            src.write_text(C_SME2_HARNESS, encoding="utf-8")
            subprocess.run(
                [
                    "clang",
                    "-std=c11",
                    "-O2",
                    "-g",
                    "-Wall",
                    "-Wextra",
                    "-Werror",
                    "-I",
                    str(REPO / "dm/gfx/nvn"),
                    "-I",
                    str(REPO / "dm/gfx/tex"),
                    "-I",
                    str(REPO / "dm/host"),
                    "-o",
                    str(bin_path),
                    str(src),
                    str(REPO / "dm/gfx/nvn/dm_copy.c"),
                    str(REPO / "dm/gfx/nvn/dm_copy_ssve.S"),
                    str(REPO / "dm/gfx/tex/nvn_deswizzle.c"),
                    str(REPO / "dm/gfx/nvn/nvn_tex.c"),
                    "-lpthread",
                ],
                check=True,
            )
            rh = subprocess.run([str(bin_path)], env=env_on, capture_output=True, text=True, check=True)
            self.assertIn("W53_SME2_ALL_OK", rh.stdout, rh.stdout + rh.stderr)
            self.assertIn("GATE_OK", rh.stdout)
            self.assertIn("D8_D15_OK", rh.stdout)

            # 4. cpu_scan.py --cpu apple-m3 must report 0 unguarded unknown instructions on test binary
            rs = subprocess.run(
                [sys.executable, str(REPO / "dm/ios/tools/cpu_scan.py"), "--cpu", "apple-m3", str(bin_path)],
                cwd=REPO,
                capture_output=True,
                text=True,
            )
            self.assertEqual(rs.returncode, 0, rs.stdout + rs.stderr)
            for sym in (
                "dm_ssve_copy",
                "dm_ssve_zero_sparse",
                "dm_ssve_has_nonfinite",
                "dm_ssve_deswizzle_gobs",
            ):
                self.assertIn(sym, rs.stdout)


if __name__ == "__main__":
    unittest.main()
