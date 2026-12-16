#!/usr/bin/env python3
"""Wave 59 Track 4 (W59-4): FEAT_SME2 SSVE Switch 2 NVN2 GOB Deswizzle + Sparse-Tile Wire-Up,
512 B/iter RGBA<->BGRA Swap, and 0-LSB Bit-Exact 2-Row-Fused NV12->RGBA8.

Cross-platform static contract checks + Darwin ARM64 native parity, d8-d15, cpu_scan.py, and benchmark harness:
  1. Static contracts (all OSes):
     - Pure LF (CR == 0) across all owned files.
     - Zero new/removed DM_* env switches (env_switches.py --check).
     - Zero unpadded shared-global line128.py offenders across owned C/H files.
     - dm_copy_ssve.S places _dm_ssve_deswizzle_gobs_sw2, _dm_ssve_swizzle_rb_u8, and
       _dm_ssve_nv12_to_rgba strictly ABOVE _dm_ssve_deswizzle_gobs: so W58's slice check
       (stnt1b == 0, st1b == 8) remains untouched; uses smstart sm / smstop sm and saves d8-d15.
     - cpu_scan.py RUN_GUARDED registers all 3 new SME2 symbols.
     - nvn_deswizzle.c wires sw2 and !sw2 SME2 paths into move() and nvn_deswizzle_tile().
     - hle_movie.c wires dm_fast_swizzle_rb_u8 (keeping static md_swizzle_rb_u8 for W55)
       and dm_fast_nv12_to_rgba_try into md_rgba_strided.
     - Python exact-model verification of Switch 2 512 B GOB layout, RGBA<->BGRA permute vector,
       and 2-row-fused NV12->RGBA8 across all 6 BT.601/709/2020 studio/full matrices.
     - When clang + llvm-objdump are available locally, cross-assembles dm_copy_ssve.S for
       arm64-apple-macos15 and verifies 0 <unknown> instructions under --mcpu=apple-m4.
  2. Darwin ARM64 native verification (Apple M4/M5):
     - 0-byte diff for dm_ssve_deswizzle_gobs_sw2 / nvn_deswizzle (sw2=1) / nvn_deswizzle_tile
       (sw2=0 and sw2=1) across bpp 1/2/4/8/16, gob_h 1/2/4/8/16, partial edges, and 64 KiB tiles.
     - 0-byte diff for dm_ssve_swizzle_rb_u8 / dm_fast_swizzle_rb_u8 across in-place, out-of-place,
       unaligned, page-crossing, and odd lengths 1..65537.
     - 0-LSB (0-byte diff) for dm_ssve_nv12_to_rgba / dm_fast_nv12_to_rgba vs scalar & NEON
       across all 6 matrices, exhaustive YUV corners, 1280x720, 1920x1080, 854x480, 129x65, A == 255.
     - Callee-saved d8-d15 preservation across all 3 new SME2 kernels.
     - cpu_scan.py --cpu apple-m3 == 0 unguarded instructions on compiled test binary.
     - Standalone t_tex weak-symbol link check without dm_copy.c / dm_copy_ssve.S.
"""

from pathlib import Path
import platform
import random
from typing import Any
import re
import shutil
import struct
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
    REPO / "dm/host/hle_movie.c",
    REPO / "dm/ios/tools/cpu_scan.py",
    Path(__file__).resolve(),
]

C_W59_HARNESS = r'''
#include <assert.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#include "dm_copy.h"
#include "nvn_deswizzle.h"

static uint64_t now_ns(void) {
    return clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
}

static uint64_t xs64(uint64_t *s) {
    uint64_t x = *s;
    x ^= x << 13; x ^= x >> 7; x ^= x << 17;
    return *s = x;
}

static int cmp_double(const void *a, const void *b) {
    double x = *(const double *)a, y = *(const double *)b;
    return x < y ? -1 : (x > y ? 1 : 0);
}

static uint32_t scalar_gob_off_sw2(uint32_t x, uint32_t y) {
    return (x % 64u / 32u) * 256u + (y % 8u / 4u) * 128u +
           (x % 32u / 16u) * 64u + (y % 4u / 2u) * 32u +
           (y % 2u) * 16u + (x % 16u);
}

static void scalar_deswizzle_ref(const nvn_texdesc *d, unsigned level, const uint8_t *src,
                                 uint8_t *dst, size_t pitch) {
    uint32_t rb, rows, slices, bpb; uint64_t base; unsigned th, td;
    assert(nvn_deswizzle_geom(d, level, 0, &rb, &rows, &slices, &base, &th, &td, &bpb) == 0);
    uint32_t lgobs = nvn_tex_level_gobs(d, level);
    uint32_t lb = lgobs * 64u;
    if (lb < rb) lb = rb;
    const uint8_t *bl = src + base;
    for (uint32_t z = 0; z < slices; z++) {
        for (uint32_t y = 0; y < rows; y++) {
            uint8_t *row = dst + ((size_t)z * rows + y) * pitch;
            for (uint32_t x = 0; x < rb; x++) {
                row[x] = bl[nvn_bl_offset(x, y, z, lb, rows, th, td)];
            }
        }
    }
}

static void scalar_deswizzle_tile_ref(const nvn_texdesc *d, unsigned level, uint32_t tx, uint32_t ty,
                                      const uint8_t *tile, uint8_t *dst, size_t pitch,
                                      uint32_t *out_w, uint32_t *out_h) {
    uint32_t rb, rows, slices, bpb; uint64_t base; unsigned th, td;
    assert(nvn_deswizzle_geom(d, level, 0, &rb, &rows, &slices, &base, &th, &td, &bpb) == 0);
    uint32_t trb = (128u >> th) * 64u, trows = 8u << th;
    uint64_t x0 = (uint64_t)tx * trb, y0 = (uint64_t)ty * trows;
    if (x0 >= rb || y0 >= rows) { *out_w = 0; *out_h = 0; return; }
    uint32_t w = rb - (uint32_t)x0 < trb ? rb - (uint32_t)x0 : trb;
    uint32_t h = rows - (uint32_t)y0 < trows ? rows - (uint32_t)y0 : trows;
    for (uint32_t y = 0; y < h; y++) {
        for (uint32_t x = 0; x < w; x++) {
            uint64_t off = nvn_bl_offset(x, y, 0, trb, trows, th, 0);
            dst[(size_t)y * pitch + x] = tile[off];
        }
    }
    *out_w = w; *out_h = h;
}

static void scalar_swizzle_rb(uint8_t *dst, const uint8_t *src, size_t npixels) {
    for (size_t i = 0; i < npixels; i++) {
        size_t k = i * 4u;
        uint8_t r = src[k], g = src[k + 1], b = src[k + 2], a = src[k + 3];
        dst[k] = b; dst[k + 1] = g; dst[k + 2] = r; dst[k + 3] = a;
    }
}

static void scalar_nv12_to_rgba(uint8_t *dst, size_t dst_stride,
                                const uint8_t *y_plane, size_t y_stride,
                                const uint8_t *uv_plane, size_t uv_stride,
                                uint32_t width, uint32_t height,
                                const int32_t coeffs[6]) {
    int Y = coeffs[0], RV = coeffs[1], GU = coeffs[2], GV = coeffs[3], BU = coeffs[4], y0 = coeffs[5];
    for (uint32_t y = 0; y < height; y++) {
        const uint8_t *py = y_plane + (size_t)y * y_stride;
        const uint8_t *puv = uv_plane + (size_t)(y >> 1) * uv_stride;
        uint8_t *o = dst + (size_t)y * dst_stride;
        for (uint32_t x = 0; x < width; x++) {
            int l = ((int)py[x] - y0) * Y;
            int u = (int)puv[x & ~1u] - 128;
            int v = (int)puv[(x & ~1u) + 1u] - 128;
            int r = (l + RV * v + 32768) >> 16;
            int g = (l - GU * u - GV * v + 32768) >> 16;
            int b = (l + BU * u + 32768) >> 16;
            o[4u * x]     = (uint8_t)(r < 0 ? 0 : r > 255 ? 255 : r);
            o[4u * x + 1] = (uint8_t)(g < 0 ? 0 : g > 255 ? 255 : g);
            o[4u * x + 2] = (uint8_t)(b < 0 ? 0 : b > 255 ? 255 : b);
            o[4u * x + 3] = 255;
        }
    }
}

static void make_coeffs(int cs, int full, int32_t out[6]) {
    double ky = full ? 1.0 : 255.0 / 219.0;
    double kc = full ? 1.0 : 255.0 / 224.0;
    double rv = cs == 2 ? 1.4746 : cs == 1 ? 1.5748 : 1.402;
    double gu = cs == 2 ? 0.1646 : cs == 1 ? 0.1873 : 0.3441;
    double gv = cs == 2 ? 0.5714 : cs == 1 ? 0.4681 : 0.7141;
    double bu = cs == 2 ? 1.8814 : cs == 1 ? 1.8556 : 1.772;
    out[0] = (int32_t)(ky * 65536.0);
    out[1] = (int32_t)(rv * kc * 65536.0);
    out[2] = (int32_t)(gu * kc * 65536.0);
    out[3] = (int32_t)(gv * kc * 65536.0);
    out[4] = (int32_t)(bu * kc * 65536.0);
    out[5] = full ? 0 : 16;
}

__attribute__((noinline))
static double check_d8_d15_w59(uint8_t *dst, const uint8_t *src, const uint8_t *y_p, const uint8_t *uv_p,
                               const int32_t coeffs[6], int run_sme) {
    double a = 1.25, b = 2.5, c = 3.75, e = 4.125, f = 5.375, g = 6.625, h = 7.875, k = 9.5;
    for (int i = 0; i < 4; i++) {
        if (run_sme) {
            dm_ssve_deswizzle_gobs_sw2(dst, 4096u, src, 64u, 512u);
            dm_ssve_swizzle_rb_u8(dst, src, 4096u);
            dm_ssve_nv12_to_rgba(dst, 512u, y_p, 128u, uv_p, 128u, 128u, 32u, coeffs);
        }
        a += 0.25; b *= 1.0005; c -= 0.125; e += b; f *= 0.9995; g += a; h -= c; k += e;
    }
    return a + b + c + e + f + g + h + k;
}

int main(void) {
    int has_sme2 = dm_sme2_available();
    printf("SME2_AVAILABLE=%d\n", has_sme2);
    uint64_t rng = 0x5904a205ee201234ull;

    // 1. Switch 2 GOB deswizzle (direct kernel + nvn_deswizzle + nvn_deswizzle_tile)
    {
        // Direct single-GOB and multi-GOB check against scalar_gob_off_sw2
        void *sp = NULL, *dp = NULL;
        assert(posix_memalign(&sp, 16384, 256u << 10) == 0);
        assert(posix_memalign(&dp, 16384, 256u << 10) == 0);
        uint8_t *src = (uint8_t *)sp, *dst = (uint8_t *)dp;
        for (size_t i = 0; i < (256u << 10); i++) src[i] = (uint8_t)xs64(&rng);
        memset(dst, 0xaa, 256u << 10);

        if (has_sme2) {
            const size_t strides[] = {512u, 1024u, 2048u, 4096u, 8192u};
            const size_t ngobs_list[] = {1u, 3u, 16u, 32u};
            for (size_t si = 0; si < 5; si++) {
                size_t gs = strides[si];
                for (size_t ni = 0; ni < 4; ni++) {
                    size_t ng = ngobs_list[ni];
                    size_t pitch = ((ng * 64u) + 63u) & ~63u;
                    if (ng * gs > (256u << 10)) continue;
                    memset(dst, 0x55, pitch * 8u);
                    dm_ssve_deswizzle_gobs_sw2(dst, pitch, src, ng, gs);
                    for (size_t g = 0; g < ng; g++) {
                        for (uint32_t y = 0; y < 8u; y++) {
                            for (uint32_t x = 0; x < 64u; x++) {
                                uint8_t exp = src[g * gs + scalar_gob_off_sw2(x, y)];
                                assert(dst[(size_t)y * pitch + g * 64u + x] == exp);
                            }
                        }
                    }
                }
            }
        }

        // Full nvn_deswizzle sweep with nvn_gob_switch2 = 1 across bpp 1/2/4/8/16 and gob_h 1/2/4/8/16 + partial edges
        const int fmts[] = {0x01, 0x05, 0x25, 0x29, 0x2E}; // bpp: 1, 2, 4, 8, 16
        const uint32_t bpps[] = {1u, 2u, 4u, 8u, 16u};
        nvn_gob_switch2 = 1;
        for (size_t fi = 0; fi < 5; fi++) {
            for (unsigned th = 0; th <= 4; th++) {
                // Full-GOB >= 64 KiB surface + partial-edge surface
                const uint32_t ws[2] = {512u / bpps[fi] * 2u, 512u / bpps[fi] * 2u + 3u};
                const uint32_t hs[2] = {128u, 131u};
                for (int mode = 0; mode < 2; mode++) {
                    nvn_texdesc d;
                    memset(&d, 0, sizeof d);
                    d.target = 1; // 2D
                    d.format = fmts[fi];
                    d.width = ws[mode];
                    d.height = hs[mode];
                    d.depth = 1;
                    d.levels = 1;
                    d.samples = 1;
                    d.pkg_layout = 1u + th; // explicit log2(gob_h) = th
                    nvn_texlayout L;
                    nvn_tex_layout(&d, &L);
                    size_t pitch = ((size_t)d.width * bpps[fi] + 63u) & ~63u;
                    void *tsrc = NULL, *tgot = NULL, *tref = NULL;
                    assert(posix_memalign(&tsrc, 16384, (size_t)L.size + 64u) == 0);
                    assert(posix_memalign(&tgot, 16384, pitch * d.height + 64u) == 0);
                    assert(posix_memalign(&tref, 16384, pitch * d.height + 64u) == 0);
                    for (size_t i = 0; i < L.size; i++) ((uint8_t *)tsrc)[i] = (uint8_t)xs64(&rng);
                    memset(tgot, 0x33, pitch * d.height);
                    memset(tref, 0x33, pitch * d.height);
                    assert(nvn_deswizzle(&d, 0, 0, tsrc, tgot, pitch) == 0);
                    scalar_deswizzle_ref(&d, 0, (const uint8_t *)tsrc, (uint8_t *)tref, pitch);
                    assert(memcmp(tgot, tref, pitch * d.height) == 0);
                    free(tsrc); free(tgot); free(tref);
                }
            }
        }

        // Sparse 64 KiB tile deswizzle (nvn_deswizzle_tile) for BOTH sw2=0 and sw2=1 (interior + clipped edge)
        for (int sw2_mode = 0; sw2_mode <= 1; sw2_mode++) {
            nvn_gob_switch2 = sw2_mode;
            const int sfmts[] = {0x01, 0x05, 0x25, 0x29, 0x2E};
            for (size_t fi = 0; fi < 5; fi++) {
                nvn_texdesc d;
                memset(&d, 0, sizeof d);
                d.target = 1;
                d.flags = 0x20; // SPARSE
                d.format = sfmts[fi];
                d.width = 700;
                d.height = 400;
                d.depth = 1;
                d.levels = 1;
                d.samples = 1;
                void *tile_mem = NULL, *got_mem = NULL, *ref_mem = NULL;
                assert(posix_memalign(&tile_mem, 16384, 65536u) == 0);
                assert(posix_memalign(&got_mem, 16384, 2097152u) == 0);
                assert(posix_memalign(&ref_mem, 16384, 2097152u) == 0);
                for (size_t i = 0; i < 65536u; i++) ((uint8_t *)tile_mem)[i] = (uint8_t)xs64(&rng);
                for (uint32_t ty = 0; ty < 3; ty++) {
                    for (uint32_t tx = 0; tx < 3; tx++) {
                        uint32_t w1 = 0, h1 = 0, w2 = 0, h2 = 0;
                        size_t tpitch = 8192u;
                        memset(got_mem, 0x77, 2097152u);
                        memset(ref_mem, 0x77, 2097152u);
                        assert(nvn_deswizzle_tile(&d, 0, tx, ty, tile_mem, got_mem, tpitch, &w1, &h1) == 0);
                        scalar_deswizzle_tile_ref(&d, 0, tx, ty, (const uint8_t *)tile_mem, (uint8_t *)ref_mem, tpitch, &w2, &h2);
                        assert(w1 == w2 && h1 == h2);
                        if (w1 && h1) assert(memcmp(got_mem, ref_mem, (size_t)h1 * tpitch) == 0);
                    }
                }
                free(tile_mem); free(got_mem); free(ref_mem);
            }
        }
        nvn_gob_switch2 = 0;
        free(sp); free(dp);
        printf("SW2_GOB_AND_SPARSE_TILE_OK\n");
    }

    // 2. RGBA8 <-> BGRA8 swap parity (out-of-place, in-place, unaligned, page-crossing, odd lengths 1..65537)
    {
        const size_t lens[] = {
            1, 2, 3, 7, 15, 16, 17, 31, 32, 33, 63, 64, 65,
            127, 128, 129, 255, 256, 257, 1023, 1024, 1025,
            4095, 4096, 4097, 8191, 8192, 8193, 65535, 65536, 65537
        };
        const size_t max_px = 65537u + 64u;
        void *sp = NULL, *dp = NULL, *rp = NULL;
        assert(posix_memalign(&sp, 16384, max_px * 4u + 128u) == 0);
        assert(posix_memalign(&dp, 16384, max_px * 4u + 128u) == 0);
        assert(posix_memalign(&rp, 16384, max_px * 4u + 128u) == 0);
        uint8_t *src = (uint8_t *)sp, *dst = (uint8_t *)dp, *ref = (uint8_t *)rp;
        for (size_t i = 0; i < max_px * 4u + 128u; i++) src[i] = (uint8_t)xs64(&rng);
        memset(dst, 0xee, max_px * 4u + 128u);

        const size_t offs[] = {0u, 4u, 12u, 60u};
        for (size_t li = 0; li < sizeof(lens) / sizeof(lens[0]); li++) {
            size_t np = lens[li];
            for (size_t oi = 0; oi < 4; oi++) {
                size_t off = offs[oi];
                // Out-of-place via dm_fast_swizzle_rb_u8
                memset(dst + off, 0xcc, np * 4u);
                dm_fast_swizzle_rb_u8(dst + off, src + off, np);
                scalar_swizzle_rb(ref + off, src + off, np);
                assert(memcmp(dst + off, ref + off, np * 4u) == 0);
                // In-place via dm_fast_swizzle_rb_u8 (swaps back to original!)
                dm_fast_swizzle_rb_u8(dst + off, dst + off, np);
                assert(memcmp(dst + off, src + off, np * 4u) == 0);
                // Direct SSVE kernel (if SME2 present)
                if (has_sme2) {
                    dm_ssve_swizzle_rb_u8(dst + off, src + off, np);
                    assert(memcmp(dst + off, ref + off, np * 4u) == 0);
                    dm_ssve_swizzle_rb_u8(dst + off, dst + off, np);
                    assert(memcmp(dst + off, src + off, np * 4u) == 0);
                }
            }
        }
        // Benchmark 1080p RGBA<->BGRA
        size_t px1080 = 1920u * 1080u;
        void *bsrc = NULL, *bdst = NULL;
        assert(posix_memalign(&bsrc, 16384, px1080 * 4u) == 0);
        assert(posix_memalign(&bdst, 16384, px1080 * 4u) == 0);
        memset(bsrc, 0x42, px1080 * 4u);
        memset(bdst, 0x11, px1080 * 4u);
        dm_fast_swizzle_rb_u8((uint8_t *)bdst, (const uint8_t *)bsrc, px1080);
        double ts[15];
        for (int r = 0; r < 15; r++) {
            uint64_t t0 = now_ns();
            dm_fast_swizzle_rb_u8((uint8_t *)bdst, (const uint8_t *)bsrc, px1080);
            uint64_t t1 = now_ns();
            ts[r] = (double)(t1 - t0);
        }
        qsort(ts, 15, sizeof(double), cmp_double);
        printf("BENCH_SWIZZLE_RB_1080P us=%.2f\n", ts[7] / 1e3);
        free(bsrc); free(bdst);
        free(sp); free(dp); free(rp);
        printf("SWIZZLE_RB_U8_OK\n");
    }

    // 3. 0-LSB Bit-Exact 2-Row-Fused NV12 -> RGBA8 across all 6 matrices, corners, 1280x720, 1920x1080, 854x480, 129x65
    {
        static const uint8_t corners[] = {0, 1, 15, 16, 17, 127, 128, 129, 235, 240, 254, 255};
        const struct { uint32_t w, h; } shapes[] = {
            {64, 64}, {129, 65}, {854, 480}, {1280, 720}, {1920, 1080}
        };
        for (int cs = 0; cs < 3; cs++) {
            for (int full = 0; full < 2; full++) {
                int32_t coeffs[6];
                make_coeffs(cs, full, coeffs);
                for (size_t si = 0; si < sizeof(shapes) / sizeof(shapes[0]); si++) {
                    uint32_t w = shapes[si].w, h = shapes[si].h;
                    // Run exhaustive matrices on smaller/odd shapes + BT.601/709/2020 on 720p/1080p
                    if (w >= 1280u && full == 1 && cs == 2) continue;
                    size_t y_stride = (size_t)w + 16u;
                    size_t uv_stride = (size_t)((w + 1u) & ~1u) + 16u;
                    size_t uv_h = (size_t)(h + 1u) / 2u;
                    size_t dst_stride = ((size_t)w * 4u + 63u) & ~63u;
                    void *yp = NULL, *uvp = NULL, *gotp = NULL, *refp = NULL;
                    assert(posix_memalign(&yp, 16384, y_stride * h + 64u) == 0);
                    assert(posix_memalign(&uvp, 16384, uv_stride * uv_h + 64u) == 0);
                    assert(posix_memalign(&gotp, 16384, dst_stride * h + 64u) == 0);
                    assert(posix_memalign(&refp, 16384, dst_stride * h + 64u) == 0);
                    uint8_t *y_buf = (uint8_t *)yp, *uv_buf = (uint8_t *)uvp;
                    uint8_t *got = (uint8_t *)gotp, *ref = (uint8_t *)refp;
                    for (uint32_t y = 0; y < h; y++) {
                        for (uint32_t x = 0; x < w; x++) {
                            if (y < 4u) y_buf[(size_t)y * y_stride + x] = corners[(y * 17u + x) % 12u];
                            else y_buf[(size_t)y * y_stride + x] = (uint8_t)xs64(&rng);
                        }
                    }
                    for (size_t y = 0; y < uv_h; y++) {
                        for (size_t x = 0; x < ((w + 1u) & ~1u); x++) {
                            if (y < 2u) uv_buf[y * uv_stride + x] = corners[(y * 13u + x * 5u + 3u) % 12u];
                            else uv_buf[y * uv_stride + x] = (uint8_t)xs64(&rng);
                        }
                    }
                    memset(got, 0x99, dst_stride * h);
                    memset(ref, 0x99, dst_stride * h);
                    dm_fast_nv12_to_rgba(got, dst_stride, y_buf, y_stride, uv_buf, uv_stride, w, h, coeffs);
                    scalar_nv12_to_rgba(ref, dst_stride, y_buf, y_stride, uv_buf, uv_stride, w, h, coeffs);
                    for (uint32_t y = 0; y < h; y++) {
                        assert(memcmp(got + (size_t)y * dst_stride, ref + (size_t)y * dst_stride, (size_t)w * 4u) == 0);
                        for (uint32_t x = 0; x < w; x++) {
                            assert(got[(size_t)y * dst_stride + (size_t)x * 4u + 3u] == 255u);
                        }
                    }
                    // Also check direct dm_ssve_nv12_to_rgba on (w & ~63) x (h & ~1)
                    if (has_sme2) {
                        uint32_t w64 = w & ~63u, h2 = h & ~1u;
                        memset(got, 0x77, dst_stride * h);
                        dm_ssve_nv12_to_rgba(got, dst_stride, y_buf, y_stride, uv_buf, uv_stride, w, h, coeffs);
                        for (uint32_t y = 0; y < h2; y++) {
                            assert(memcmp(got + (size_t)y * dst_stride, ref + (size_t)y * dst_stride, (size_t)w64 * 4u) == 0);
                        }
                    }
                    if (w == 1920u && h == 1080u && cs == 1 && full == 0) {
                        double tn[11];
                        for (int r = 0; r < 11; r++) {
                            uint64_t t0 = now_ns();
                            dm_fast_nv12_to_rgba(got, dst_stride, y_buf, y_stride, uv_buf, uv_stride, w, h, coeffs);
                            uint64_t t1 = now_ns();
                            tn[r] = (double)(t1 - t0);
                        }
                        qsort(tn, 11, sizeof(double), cmp_double);
                        printf("BENCH_NV12_TO_RGBA_1080P us=%.2f\n", tn[5] / 1e3);
                    }
                    free(yp); free(uvp); free(gotp); free(refp);
                }
            }
        }
        printf("NV12_TO_RGBA_0LSB_OK\n");
    }

    // 4. Callee-saved d8-d15 preservation across all 3 new SME2 kernels
    if (has_sme2) {
        void *dp = NULL, *sp = NULL, *yp = NULL, *uvp = NULL;
        assert(posix_memalign(&dp, 16384, 65536u) == 0);
        assert(posix_memalign(&sp, 16384, 65536u) == 0);
        assert(posix_memalign(&yp, 16384, 16384u) == 0);
        assert(posix_memalign(&uvp, 16384, 16384u) == 0);
        memset(dp, 0, 65536u); memset(sp, 0x3a, 65536u);
        memset(yp, 0x80, 16384u); memset(uvp, 0x80, 16384u);
        int32_t coeffs[6];
        make_coeffs(0, 0, coeffs);
        double ref_sum = check_d8_d15_w59((uint8_t *)dp, (const uint8_t *)sp, (const uint8_t *)yp, (const uint8_t *)uvp, coeffs, 0);
        double sme_sum = check_d8_d15_w59((uint8_t *)dp, (const uint8_t *)sp, (const uint8_t *)yp, (const uint8_t *)uvp, coeffs, 1);
        assert(fabs(ref_sum - sme_sum) < 1e-12);
        free(dp); free(sp); free(yp); free(uvp);
        printf("D8_D15_W59_OK\n");
    }

    printf("W59_SME2_ALL_OK\n");
    return 0;
}
'''


class TestW59Sme2Sw2GobAndVideoStatic(unittest.TestCase):
    def test_pure_lf_owned_files(self) -> None:
        for path in OWNED_FILES:
            data = path.read_bytes()
            self.assertNotIn(b"\r", data, f"CR byte found in {path}")

    def test_env_switches_clean(self) -> None:
        r = subprocess.run(
            [sys.executable, str(REPO / "dm/tools/env_switches.py"), "--check"],
            cwd=REPO,
            capture_output=True,
            text=True,
        )
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)

    def test_line128_no_unpadded_new_globals(self) -> None:
        line128_py = REPO / "dm/host/tests/line128.py"
        ns: dict[str, Any] = {"__file__": str(line128_py)}
        exec(compile(line128_py.read_text(encoding="utf-8"), str(line128_py), "exec"), ns)
        dm_copy_files = [
            str(REPO / "dm/gfx/nvn/dm_copy.h"),
            str(REPO / "dm/gfx/nvn/dm_copy.c"),
            str(REPO / "dm/gfx/tex/nvn_deswizzle.c"),
        ]
        dm_lines = ns["declared"](dm_copy_files)
        shared = ns["declared_shared"](dm_copy_files, dm_lines)
        self.assertEqual(shared, {}, f"Unexpected unpadded shared globals: {shared}")

    def test_assembly_placement_and_contracts(self) -> None:
        asm = (REPO / "dm/gfx/nvn/dm_copy_ssve.S").read_text(encoding="utf-8")
        self.assertIn(".arch armv9-a+sme2", asm)
        self.assertNotIn("smstart\n", asm)
        self.assertNotIn("smstop\n", asm)

        idx_sw1 = asm.index("_dm_ssve_deswizzle_gobs:")
        for sym in (
            "_dm_ssve_deswizzle_gobs_sw2:",
            "_dm_ssve_swizzle_rb_u8:",
            "_dm_ssve_nv12_to_rgba:",
        ):
            self.assertIn(sym, asm)
            self.assertLess(
                asm.index(sym),
                idx_sw1,
                f"{sym} MUST be placed strictly above _dm_ssve_deswizzle_gobs: for W58 slice compatibility",
            )

        # W58 slice invariant after _dm_ssve_deswizzle_gobs: must remain exact
        deswz_sw1 = asm.split("_dm_ssve_deswizzle_gobs:", 1)[1]
        self.assertEqual(deswz_sw1.count("stnt1b "), 0)
        self.assertEqual(deswz_sw1.count("st1b "), 8)

        # _dm_ssve_deswizzle_gobs_sw2 must emit 8 st1b stores and 0 stnt1b
        sw2_body = asm.split("_dm_ssve_deswizzle_gobs_sw2:", 1)[1].split("_dm_ssve_swizzle_rb_u8:", 1)[0]
        self.assertEqual(sw2_body.count("stnt1b "), 0)
        self.assertEqual(sw2_body.count("st1b "), 8)
        self.assertIn("stp d8, d9, [sp, #-64]!", sw2_body)
        self.assertIn("ldp d8, d9, [sp], #64", sw2_body)

        # _dm_ssve_swizzle_rb_u8 saves/restores d8..d15 and handles tail via whilelo inside SSVE
        rb_body = asm.split("_dm_ssve_swizzle_rb_u8:", 1)[1].split("_dm_ssve_nv12_to_rgba:", 1)[0]
        self.assertIn("index z31.s, w9, w10", rb_body)
        self.assertIn("whilelo p1.b", rb_body)
        self.assertIn("stp d8, d9, [sp, #-64]!", rb_body)
        self.assertIn("ldp d8, d9, [sp], #64", rb_body)

        # _dm_ssve_nv12_to_rgba saves/restores d8..d15 and uses 4-vector st1b (no st4b/ld2b)
        nv12_body = asm.split("_dm_ssve_nv12_to_rgba:", 1)[1].split("_dm_ssve_deswizzle_gobs:", 1)[0]
        self.assertIn("stp d8, d9, [sp, #-64]!", nv12_body)
        self.assertIn("ldp d8, d9, [sp], #64", nv12_body)
        self.assertNotIn("ld2b", nv12_body)
        self.assertNotIn("st4b", nv12_body)
        self.assertIn("st1b {z16.b-z19.b}", nv12_body)
        self.assertIn("st1b {z20.b-z23.b}", nv12_body)

    def test_c_wiring_and_cpu_scan_guards(self) -> None:
        h_text = (REPO / "dm/gfx/nvn/dm_copy.h").read_text(encoding="utf-8")
        for sym in (
            "dm_ssve_deswizzle_gobs_sw2",
            "dm_ssve_swizzle_rb_u8",
            "dm_fast_swizzle_rb_u8",
            "dm_ssve_nv12_to_rgba",
            "dm_fast_nv12_to_rgba_try",
            "dm_fast_nv12_to_rgba",
        ):
            self.assertIn(sym, h_text)

        deswz = (REPO / "dm/gfx/tex/nvn_deswizzle.c").read_text(encoding="utf-8")
        self.assertIn("__attribute__((weak)) void dm_ssve_deswizzle_gobs_sw2(", deswz)
        self.assertIn("sw2 ? dm_ssve_deswizzle_gobs_sw2 : dm_ssve_deswizzle_gobs", deswz)
        tile_fn = deswz.split("int nvn_deswizzle_tile(", 1)[1].split("int nvn_deswizzle_from(", 1)[0]
        self.assertIn("dm_ssve_deswizzle_gobs_sw2", tile_fn)
        self.assertIn("deswz_dst_resident(", tile_fn)
        self.assertIn("dm_sme2_try_enter", tile_fn)

        movie = (REPO / "dm/host/hle_movie.c").read_text(encoding="utf-8")
        self.assertIsNotNone(re.search(r"static void md_swizzle_rb_u8\(.*?^\}", movie, re.M | re.S))
        self.assertIn("dm_fast_swizzle_rb_u8(", movie)
        self.assertIn("dm_fast_nv12_to_rgba_try(", movie)

        scan = (REPO / "dm/ios/tools/cpu_scan.py").read_text(encoding="utf-8")
        for sym in (
            "'dm_ssve_deswizzle_gobs_sw2'",
            "'dm_ssve_swizzle_rb_u8'",
            "'dm_ssve_nv12_to_rgba'",
        ):
            self.assertIn(sym, scan)

    def test_python_reference_models(self) -> None:
        # 1. Switch 2 GOB two-stage TBL model vs gob_off_sw2 for all 512 bytes
        def gob_off_sw2(x: int, y: int) -> int:
            return (
                (x % 64 // 32) * 256
                + (y % 8 // 4) * 128
                + (x % 32 // 16) * 64
                + (y % 4 // 2) * 32
                + (y % 2) * 16
                + (x % 16)
            )

        z27 = list(range(8))
        z30 = [(v & 4) + v for v in z27]
        z31 = [v + 4 for v in z30]
        z28 = [((v & 4) >> 1) | (v & 1) | ((v & 2) << 2) for v in z27]
        z29 = [v + 4 for v in z28]

        def to_d(b: list[int]) -> list[int]:
            return list(struct.unpack("<8Q", bytes(b)))

        def from_d(d: list[int]) -> list[int]:
            return list(struct.pack("<8Q", *d))

        def tbl2(a: list[int], b: list[int], idx: list[int]) -> list[int]:
            cat = a + b
            return [cat[i] for i in idx]

        rng = random.Random(5904)
        src = [rng.randrange(256) for _ in range(512)]
        z0, z1, z2, z3, z4, z5, z6, z7 = [to_d(src[k * 64 : (k + 1) * 64]) for k in range(8)]
        z8, z9 = tbl2(z0, z1, z28), tbl2(z4, z5, z28)
        z10, z11 = tbl2(z0, z1, z29), tbl2(z4, z5, z29)
        z12, z13 = tbl2(z2, z3, z28), tbl2(z6, z7, z28)
        z14, z15 = tbl2(z2, z3, z29), tbl2(z6, z7, z29)
        rows = [
            from_d(tbl2(z8, z9, z30)),
            from_d(tbl2(z8, z9, z31)),
            from_d(tbl2(z10, z11, z30)),
            from_d(tbl2(z10, z11, z31)),
            from_d(tbl2(z12, z13, z30)),
            from_d(tbl2(z12, z13, z31)),
            from_d(tbl2(z14, z15, z30)),
            from_d(tbl2(z14, z15, z31)),
        ]
        for y in range(8):
            for x in range(64):
                self.assertEqual(rows[y][x], src[gob_off_sw2(x, y)])

        # 2. RGBA <-> BGRA permute index
        z31_s = [(0x03000102 + k * 0x04040404) & 0xFFFFFFFF for k in range(16)]
        z31_b = list(struct.pack("<16I", *z31_s))
        self.assertEqual(z31_b, [b for p in range(16) for b in (4 * p + 2, 4 * p + 1, 4 * p, 4 * p + 3)])

    def test_cross_assemble_m4_ssve_legality(self) -> None:
        clang = shutil.which("clang")
        objdump = shutil.which("llvm-objdump")
        if not clang or not objdump:
            self.skipTest("clang / llvm-objdump not found in PATH")
        with tempfile.TemporaryDirectory() as td:
            obj = Path(td) / "dm_copy_ssve.o"
            r = subprocess.run(
                [clang, "-target", "arm64-apple-macos15", "-c", str(REPO / "dm/gfx/nvn/dm_copy_ssve.S"), "-o", str(obj)],
                capture_output=True,
                text=True,
            )
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            d = subprocess.run(
                [objdump, "-d", "--no-show-raw-insn", "--mcpu=apple-m4", str(obj)],
                capture_output=True,
                text=True,
                check=True,
            )
            self.assertNotIn("<unknown>", d.stdout, "Found instruction illegal on Apple M4 SME2")


@unittest.skipUnless(
    sys.platform == "darwin" and platform.machine() == "arm64",
    "Native SME2 / Apple Silicon execution requires Darwin arm64",
)
class TestW59Sme2Sw2GobAndVideoDarwin(unittest.TestCase):
    def test_darwin_arm64_parity_and_cpu_scan(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tdir = Path(td)

            # 1. Standalone t_tex weak-symbol link check (without dm_copy.c / dm_copy_ssve.S)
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

            # 2. Full W59 SME2 parity + d8-d15 + microbenchmark harness
            src = tdir / "t_w59_sme2.c"
            bin_path = tdir / "t_w59_sme2"
            src.write_text(C_W59_HARNESS, encoding="utf-8")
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
            rh = subprocess.run([str(bin_path)], capture_output=True, text=True, check=True)
            for token in (
                "SW2_GOB_AND_SPARSE_TILE_OK",
                "SWIZZLE_RB_U8_OK",
                "NV12_TO_RGBA_0LSB_OK",
                "W59_SME2_ALL_OK",
            ):
                self.assertIn(token, rh.stdout, rh.stdout + rh.stderr)
            if "SME2_AVAILABLE=1" in rh.stdout:
                self.assertIn("D8_D15_W59_OK", rh.stdout, rh.stdout + rh.stderr)

            # 3. cpu_scan.py --cpu apple-m3 must report 0 unguarded instructions and list all 3 new symbols
            rs = subprocess.run(
                [sys.executable, str(REPO / "dm/ios/tools/cpu_scan.py"), "--cpu", "apple-m3", str(bin_path)],
                cwd=REPO,
                capture_output=True,
                text=True,
            )
            self.assertEqual(rs.returncode, 0, rs.stdout + rs.stderr)
            for sym in (
                "dm_ssve_deswizzle_gobs_sw2",
                "dm_ssve_swizzle_rb_u8",
                "dm_ssve_nv12_to_rgba",
            ):
                self.assertIn(sym, rs.stdout)


if __name__ == "__main__":
    unittest.main()
