#!/usr/bin/env python3
"""Wave 61 Track 4 (W61-4): FEAT_SME2 2D Tile-Batched 4-Channel TexAneNet Pack &
Delta-Restore, Multi-Band GOB Deswizzle & Write-Side GOB Swizzle, Fixed 4 KiB
Sub-Page Band Filter & Pre-Fault Residency, Pooled 16 KiB BC Staging, and PGO
Provenance Verification.

Cross-platform static & mathematical tests run on Windows, Linux, and macOS.
Darwin ARM64 native tests compile & execute C/ObjC harnesses against real
dm_copy.c + dm_copy_ssve.S + nvn_deswizzle.c + nvn_tex_ane.inc + cpu_scan.py.
"""

from __future__ import annotations

import datetime
import hashlib
import json
from pathlib import Path
import platform
import random
import re
import shutil
import struct
import subprocess
import sys
import tempfile
from typing import Any
import unittest

REPO = Path(__file__).resolve().parents[3]
NVN_DIR = REPO / "dm" / "gfx" / "nvn"
TEX_DIR = REPO / "dm" / "gfx" / "tex"
HOST_DIR = REPO / "dm" / "host"
PGO_DIR = REPO / "dm" / "pgo"

OWNED_FILES = [
    NVN_DIR / "dm_copy.h",
    NVN_DIR / "dm_copy.c",
    NVN_DIR / "dm_copy_ssve.S",
    NVN_DIR / "nvn_tex_ane.inc",
    TEX_DIR / "nvn_deswizzle.c",
    REPO / "dm" / "ios" / "tools" / "cpu_scan.py",
    Path(__file__).resolve(),
]

EXPECTED_DMSH_CHAIN = "6b8c62efd9c9"

W61_NEW_SSVE_SYMS = (
    "dm_ssve_rgba8_to_nchw4_f16_2d",
    "dm_ssve_nchw_f16_delta_to_rgba8_2d",
    "dm_ssve_deswizzle_gobs_bands",
    "dm_ssve_deswizzle_gobs_sw2_bands",
    "dm_ssve_swizzle_gobs",
    "dm_ssve_swizzle_gobs_sw2",
    "dm_ssve_swizzle_gobs_bands",
    "dm_ssve_swizzle_gobs_sw2_bands",
)

W61_MULTIBAND_SYMS = (
    "dm_ssve_deswizzle_gobs_bands",
    "dm_ssve_deswizzle_gobs_sw2_bands",
    "dm_ssve_swizzle_gobs_bands",
    "dm_ssve_swizzle_gobs_sw2_bands",
)

C_W61_SME2_HARNESS = r'''
#include <assert.h>
#include <math.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>

#include "dm_copy.h"
#include "nvn_deswizzle.h"

static uint64_t xs64(uint64_t *s) {
    uint64_t x = *s;
    x ^= x << 13; x ^= x >> 7; x ^= x << 17;
    return *s = x;
}

static int f16_ulp_dist(uint16_t a, uint16_t b) {
    if (a == b) return 0;
    int sa = (a & 0x8000u) ? -(int)(a & 0x7FFFu) : (int)(a & 0x7FFFu);
    int sb = (b & 0x8000u) ? -(int)(b & 0x7FFFu) : (int)(b & 0x7FFFu);
    int d = sa - sb;
    return d < 0 ? -d : d;
}

static inline uint8_t ref_div3(uint32_t x) { return (uint8_t)((x * 21846u) >> 16u); }
static inline uint8_t ref_div5(uint32_t x) { return (uint8_t)((x * 13108u) >> 16u); }
static inline uint8_t ref_div7(uint32_t x) { return (uint8_t)((x * 9363u) >> 16u); }

static inline void ref_rgb565(uint16_t c, uint8_t rgb[3]) {
    uint32_t r = (c >> 11) & 31u, g = (c >> 5) & 63u, b = c & 31u;
    rgb[0] = (uint8_t)((r << 3) | (r >> 2));
    rgb[1] = (uint8_t)((g << 2) | (g >> 4));
    rgb[2] = (uint8_t)((b << 3) | (b >> 2));
}

static void ref_decode_bc_image(int kind, const uint8_t *src, uint32_t w, uint32_t h,
                                uint8_t *dst, size_t stride) {
    uint32_t bw = (w + 3u) >> 2, bh = (h + 3u) >> 2;
    size_t bpb = (kind == 1) ? 8u : 16u;
    for (uint32_t by = 0; by < bh; by++) {
        for (uint32_t bx = 0; bx < bw; bx++) {
            const uint8_t *blk = src + ((size_t)by * bw + bx) * bpb;
            const uint8_t *cblk = (kind == 1) ? blk : (blk + 8);
            uint8_t alpha[16];
            if (kind == 1) {
                memset(alpha, 255, 16);
            } else if (kind == 2) {
                for (int i = 0; i < 8; i++) {
                    alpha[i * 2 + 0] = (uint8_t)((blk[i] & 0x0Fu) * 17u);
                    alpha[i * 2 + 1] = (uint8_t)((blk[i] >> 4) * 17u);
                }
            } else {
                uint8_t a0 = blk[0], a1 = blk[1], ap[8];
                ap[0] = a0; ap[1] = a1;
                if (a0 > a1) {
                    ap[2] = ref_div7(6u * a0 + 1u * a1 + 3u);
                    ap[3] = ref_div7(5u * a0 + 2u * a1 + 3u);
                    ap[4] = ref_div7(4u * a0 + 3u * a1 + 3u);
                    ap[5] = ref_div7(3u * a0 + 4u * a1 + 3u);
                    ap[6] = ref_div7(2u * a0 + 5u * a1 + 3u);
                    ap[7] = ref_div7(1u * a0 + 6u * a1 + 3u);
                } else {
                    ap[2] = ref_div5(4u * a0 + 1u * a1 + 2u);
                    ap[3] = ref_div5(3u * a0 + 2u * a1 + 2u);
                    ap[4] = ref_div5(2u * a0 + 3u * a1 + 2u);
                    ap[5] = ref_div5(1u * a0 + 4u * a1 + 2u);
                    ap[6] = 0u; ap[7] = 255u;
                }
                uint64_t abits = 0;
                for (int i = 0; i < 6; i++) abits |= ((uint64_t)blk[2 + i]) << (i * 8);
                for (int i = 0; i < 16; i++) alpha[i] = ap[(abits >> (i * 3)) & 7u];
            }
            uint16_t c0 = (uint16_t)cblk[0] | ((uint16_t)cblk[1] << 8);
            uint16_t c1 = (uint16_t)cblk[2] | ((uint16_t)cblk[3] << 8);
            uint8_t pal[4][4];
            ref_rgb565(c0, pal[0]); pal[0][3] = 255;
            ref_rgb565(c1, pal[1]); pal[1][3] = 255;
            if (kind != 1 || c0 > c1) {
                for (int ch = 0; ch < 3; ch++) {
                    pal[2][ch] = ref_div3(2u * pal[0][ch] + pal[1][ch] + 1u);
                    pal[3][ch] = ref_div3(pal[0][ch] + 2u * pal[1][ch] + 1u);
                }
                pal[2][3] = 255; pal[3][3] = 255;
            } else {
                for (int ch = 0; ch < 3; ch++) {
                    pal[2][ch] = (uint8_t)((pal[0][ch] + pal[1][ch]) >> 1);
                    pal[3][ch] = 0;
                }
                pal[2][3] = 255; pal[3][3] = 0;
            }
            uint32_t bits = (uint32_t)cblk[4] | ((uint32_t)cblk[5] << 8) |
                            ((uint32_t)cblk[6] << 16) | ((uint32_t)cblk[7] << 24);
            for (uint32_t ty = 0; ty < 4u && by * 4u + ty < h; ty++) {
                uint8_t *row = dst + (size_t)(by * 4u + ty) * stride + (size_t)(bx * 4u) * 4u;
                for (uint32_t tx = 0; tx < 4u && bx * 4u + tx < w; tx++) {
                    uint32_t idx = ty * 4u + tx;
                    uint32_t sel = (bits >> (idx * 2u)) & 3u;
                    row[tx * 4u + 0u] = pal[sel][0];
                    row[tx * 4u + 1u] = pal[sel][1];
                    row[tx * 4u + 2u] = pal[sel][2];
                    row[tx * 4u + 3u] = (kind == 1) ? pal[sel][3] : alpha[idx];
                }
            }
        }
    }
}

static void scalar_move_ref(const nvn_texdesc *d, unsigned level, uint8_t *bl_base,
                            uint8_t *lin, size_t pitch, int to_linear) {
    uint32_t rb, rows, slices, bpb; uint64_t base; unsigned th, td;
    assert(nvn_deswizzle_geom(d, level, 0, &rb, &rows, &slices, &base, &th, &td, &bpb) == 0);
    uint32_t lgobs = nvn_tex_level_gobs(d, level);
    uint32_t lb = lgobs * 64u;
    if (lb < rb) lb = rb;
    uint8_t *bl = bl_base + base;
    for (uint32_t z = 0; z < slices; z++) {
        for (uint32_t y = 0; y < rows; y++) {
            uint8_t *row = lin + ((size_t)z * rows + y) * pitch;
            for (uint32_t x = 0; x < rb; x++) {
                uint64_t off = nvn_bl_offset(x, y, z, lb, rows, th, td);
                if (to_linear) row[x] = bl[off];
                else bl[off] = row[x];
            }
        }
    }
}

__attribute__((noinline))
static double check_callee_saved_w61(uint16_t *pr, uint16_t *pg, uint16_t *pb, uint16_t *pa,
                                     uint8_t *rgba_dst, const uint8_t *rgba_src,
                                     uint8_t *gob_a, uint8_t *gob_b, int run_sme) {
    double a = 1.25, b = 2.5, c = 3.75, e = 4.125, f = 5.375, g = 6.625, h = 7.875, k = 9.5;
    uint64_t g0 = 0x1111222233334444ull, g1 = 0x5555666677778888ull;
    uint64_t g2 = 0x9999aaaabbbbccccull, g3 = 0xddddeeeeffff0123ull;
    uint16_t *const dst4[4] = { pr, pg, pb, pa };
    const uint16_t *const d3[3] = { pr, pg, pb };
    for (int i = 0; i < 4; i++) {
        if (run_sme) {
            dm_ssve_rgba8_to_nchw4_f16_2d(dst4, rgba_src, 256u * 4u, 256u, 195u, 12u);
            dm_ssve_nchw_f16_delta_to_rgba8_2d(rgba_dst, rgba_src, 256u * 4u, d3, 256u, 195u, 12u, DM_TEX_ANE_DZ_MAX_F16);
            dm_ssve_deswizzle_gobs_bands(gob_a, 1024u, gob_b, 16u, 1024u, 4u, 16u * 1024u - 512u, DM_GOB_BAND_BH_REM(2u, 2u));
            dm_ssve_deswizzle_gobs_sw2_bands(gob_a, 1024u, gob_b, 16u, 1024u, 4u, 16u * 1024u - 512u, DM_GOB_BAND_BH_REM(2u, 2u));
            dm_ssve_swizzle_gobs(gob_b, gob_a, 1024u, 16u, 1024u);
            dm_ssve_swizzle_gobs_sw2(gob_b, gob_a, 1024u, 16u, 1024u);
            dm_ssve_swizzle_gobs_bands(gob_b, gob_a, 1024u, 16u, 1024u, 4u, 16u * 1024u - 512u, DM_GOB_BAND_BH_REM(2u, 2u));
            dm_ssve_swizzle_gobs_sw2_bands(gob_b, gob_a, 1024u, 16u, 1024u, 4u, 16u * 1024u - 512u, DM_GOB_BAND_BH_REM(2u, 2u));
        }
        a += 0.25; b *= 1.0005; c -= 0.125; e += b; f *= 0.9995; g += a; h -= c; k += e;
        g0 = (g0 ^ (g1 >> 3)) + 0x101u;
        g1 = (g1 ^ (g2 << 5)) + 0x202u;
        g2 = (g2 ^ (g3 >> 7)) + 0x303u;
        g3 = (g3 ^ (g0 << 1)) + 0x404u;
    }
    return a + b + c + e + f + g + h + k + (double)((g0 ^ g1 ^ g2 ^ g3) & 0xFFFFu);
}

typedef struct {
    const uint8_t *bc;
    uint32_t w, h;
    int kind;
    const uint8_t *ref;
} bc_worker_ctx_t;

static void *bc_pool_worker(void *arg) {
    bc_worker_ctx_t *ctx = (bc_worker_ctx_t *)arg;
    size_t stride = (size_t)ctx->w * 4u;
    uint8_t *out = (uint8_t *)malloc(stride * ctx->h);
    assert(out != NULL);
    for (int it = 0; it < 20; it++) {
        memset(out, 0x33, stride * ctx->h);
        dm_fast_decode_bc(out, stride, ctx->bc, ctx->w, ctx->h, ctx->kind);
        assert(memcmp(out, ctx->ref, stride * ctx->h) == 0);
    }
    free(out);
    return NULL;
}

int main(void) {
    int has_sme2 = dm_sme2_available();
    printf("SME2_AVAILABLE=%d\n", has_sme2);
    uint64_t rng = 0x6104aabbccdd1234ull;

    // 1. 2D 4-Channel rgba8_to_nchw4_f16_2d & nchw_f16_delta_to_rgba8_2d (0-LSB SME2 vs NEON, <= 1 ULP/LSB vs FP32)
    {
        const uint32_t W_FULL = 512u, H_FULL = 300u;
        const size_t full_rgba = (size_t)W_FULL * H_FULL * 4u;
        const size_t plane_cap = 320u * 300u;
        void *sp = NULL, *dp_sme = NULL, *dp_neon = NULL;
        void *rp = NULL, *gp = NULL, *bp = NULL, *ap = NULL;
        void *nrp = NULL, *ngp = NULL, *nbp = NULL, *nap = NULL;
        assert(posix_memalign(&sp, 16384u, full_rgba + 128u) == 0);
        assert(posix_memalign(&dp_sme, 16384u, full_rgba + 128u) == 0);
        assert(posix_memalign(&dp_neon, 16384u, full_rgba + 128u) == 0);
        assert(posix_memalign(&rp, 16384u, plane_cap * 2u + 128u) == 0);
        assert(posix_memalign(&gp, 16384u, plane_cap * 2u + 128u) == 0);
        assert(posix_memalign(&bp, 16384u, plane_cap * 2u + 128u) == 0);
        assert(posix_memalign(&ap, 16384u, plane_cap * 2u + 128u) == 0);
        assert(posix_memalign(&nrp, 16384u, plane_cap * 2u + 128u) == 0);
        assert(posix_memalign(&ngp, 16384u, plane_cap * 2u + 128u) == 0);
        assert(posix_memalign(&nbp, 16384u, plane_cap * 2u + 128u) == 0);
        assert(posix_memalign(&nap, 16384u, plane_cap * 2u + 128u) == 0);
        uint8_t *src = (uint8_t *)sp, *dst_sme = (uint8_t *)dp_sme, *dst_neon = (uint8_t *)dp_neon;
        uint16_t *pr = (uint16_t *)rp, *pg = (uint16_t *)gp, *pb = (uint16_t *)bp, *pa = (uint16_t *)ap;
        uint16_t *npr = (uint16_t *)nrp, *npg = (uint16_t *)ngp, *npb = (uint16_t *)nbp, *npa = (uint16_t *)nap;

        for (size_t i = 0; i < (size_t)W_FULL * H_FULL; i++) {
            src[i * 4u + 0u] = (i < 256u) ? (uint8_t)i : (uint8_t)xs64(&rng);
            src[i * 4u + 1u] = (i < 256u) ? (uint8_t)(255u - i) : (uint8_t)xs64(&rng);
            src[i * 4u + 2u] = (i < 256u) ? (uint8_t)((i * 5u) & 255u) : (uint8_t)xs64(&rng);
            src[i * 4u + 3u] = (i < 256u) ? (uint8_t)((i * 7u) & 255u) : (uint8_t)xs64(&rng);
        }

        const struct { uint32_t row_px, nrows; size_t src_stride, dst_stride; } shapes[] = {
            {1, 1, 4, 1},
            {15, 5, 64, 16},
            {63, 7, 300, 64},
            {64, 64, 64 * 4, 64},
            {65, 19, 512 * 4, 256},
            {192, 137, 512 * 4, 256},
            {224, 224, 512 * 4, 256},
            {256, 256, 256 * 4, 256},
            {256, 256, 512 * 4, 256},
            {300, 260, 512 * 4, 320}, // crosses 256-row SSVE chunk boundary!
        };

        for (size_t si = 0; si < sizeof(shapes) / sizeof(shapes[0]); si++) {
            uint32_t w = shapes[si].row_px, h = shapes[si].nrows;
            size_t ss = shapes[si].src_stride, ds = shapes[si].dst_stride;
            memset(pr, 0xEE, plane_cap * 2u + 64u);
            memset(pg, 0xEE, plane_cap * 2u + 64u);
            memset(pb, 0xEE, plane_cap * 2u + 64u);
            memset(pa, 0xEE, plane_cap * 2u + 64u);
            memset(npr, 0xEE, plane_cap * 2u + 64u);
            memset(npg, 0xEE, plane_cap * 2u + 64u);
            memset(npb, 0xEE, plane_cap * 2u + 64u);
            memset(npa, 0xEE, plane_cap * 2u + 64u);

            assert(dm_fast_rgba8_to_nchw4_f16_2d_try(pr, pg, pb, pa, src, ss, ds, w, h) == 1);
            // Force wide-NEON fallback by holding both SME2 cluster slots
            int h1 = dm_sme2_try_enter(), h2 = dm_sme2_try_enter();
            assert(dm_fast_rgba8_to_nchw4_f16_2d_try(npr, npg, npb, npa, src, ss, ds, w, h) == 1);
            if (h2) dm_sme2_leave();
            if (h1) dm_sme2_leave();

            // SME2 and wide-NEON fallback must be 0-bit exact across all 4 channels R,G,B,A!
            assert(memcmp(pr, npr, plane_cap * 2u + 64u) == 0);
            assert(memcmp(pg, npg, plane_cap * 2u + 64u) == 0);
            assert(memcmp(pb, npb, plane_cap * 2u + 64u) == 0);
            assert(memcmp(pa, npa, plane_cap * 2u + 64u) == 0);

            int max_ulp = 0;
            for (uint32_t y = 0; y < h; y++) {
                const uint8_t *srow = src + (size_t)y * ss;
                size_t doff = (size_t)y * ds;
                for (uint32_t x = 0; x < w; x++) {
                    uint16_t *arr[4] = { pr, pg, pb, pa };
                    for (int c = 0; c < 4; c++) {
                        _Float16 eh = (_Float16)((float)srow[(size_t)x * 4u + (size_t)c] * (1.0f / 255.0f));
                        uint16_t eu; memcpy(&eu, &eh, 2);
                        int d = f16_ulp_dist(arr[c][doff + x], eu);
                        if (d > max_ulp) max_ulp = d;
                    }
                }
                if (w < ds) {
                    assert(pr[doff + w] == 0xEEEEu);
                    assert(pa[doff + w] == 0xEEEEu);
                }
            }
            assert(max_ulp <= 1);
        }

        // Fill delta planes with NaN, +/-Inf, sub-dead-zone, overflow/underflow, and random residuals
        for (size_t i = 0; i < plane_cap; i++) {
            uint16_t *arr[3] = { pr, pg, pb };
            for (int c = 0; c < 3; c++) {
                uint32_t sel = (uint32_t)((i * 11u + (size_t)c * 7u) & 31u);
                _Float16 hv;
                if (sel == 0u) arr[c][i] = 0x7E00u;      // +qNaN
                else if (sel == 1u) arr[c][i] = 0xFE00u; // -qNaN
                else if (sel == 2u) arr[c][i] = 0x7C00u; // +Inf
                else if (sel == 3u) arr[c][i] = 0xFC00u; // -Inf
                else if (sel == 4u) { hv = (_Float16)0.002f; memcpy(&arr[c][i], &hv, 2); }
                else if (sel == 5u) { hv = (_Float16)(-0.0038f); memcpy(&arr[c][i], &hv, 2); }
                else if (sel == 6u) { hv = (_Float16)1.5f; memcpy(&arr[c][i], &hv, 2); }
                else if (sel == 7u) { hv = (_Float16)(-1.5f); memcpy(&arr[c][i], &hv, 2); }
                else {
                    float dv = ((float)((int)(xs64(&rng) & 511u) - 256)) / 512.0f;
                    hv = (_Float16)dv;
                    memcpy(&arr[c][i], &hv, 2);
                }
            }
        }

        for (size_t si = 0; si < sizeof(shapes) / sizeof(shapes[0]); si++) {
            uint32_t w = shapes[si].row_px, h = shapes[si].nrows;
            size_t ss = shapes[si].src_stride, ds = shapes[si].dst_stride;
            memset(dst_sme, 0x77, full_rgba + 64u);
            memset(dst_neon, 0x77, full_rgba + 64u);
            assert(dm_fast_nchw_f16_delta_to_rgba8_2d_try(dst_sme, src, ss, pr, pg, pb, ds, w, h, DM_TEX_ANE_DZ_MAX_F16) == 1);
            int h1 = dm_sme2_try_enter(), h2 = dm_sme2_try_enter();
            assert(dm_fast_nchw_f16_delta_to_rgba8_2d_try(dst_neon, src, ss, pr, pg, pb, ds, w, h, DM_TEX_ANE_DZ_MAX_F16) == 1);
            if (h2) dm_sme2_leave();
            if (h1) dm_sme2_leave();

            // 0-LSB exact parity between SME2 and wide-NEON fallback!
            assert(memcmp(dst_sme, dst_neon, full_rgba + 64u) == 0);

            int max_rgb_err = 0;
            for (uint32_t y = 0; y < h; y++) {
                const uint8_t *brow = src + (size_t)y * ss;
                const uint8_t *drow = dst_sme + (size_t)y * ss;
                size_t doff = (size_t)y * ds;
                for (uint32_t x = 0; x < w; x++) {
                    assert(drow[(size_t)x * 4u + 3u] == brow[(size_t)x * 4u + 3u]); // exact alpha
                    const uint16_t *arr[3] = { pr, pg, pb };
                    for (int c = 0; c < 3; c++) {
                        _Float16 hv; memcpy(&hv, &arr[c][doff + x], 2);
                        float d = (float)hv;
                        if (!isfinite(d) || fabsf(d) < 0.004f) d = 0.0f;
                        float v = (float)brow[(size_t)x * 4u + (size_t)c] + d * 255.0f;
                        if (v < 0.0f) v = 0.0f; else if (v > 255.0f) v = 255.0f;
                        int ref_v = (int)lrintf(v);
                        int err = abs((int)drow[(size_t)x * 4u + (size_t)c] - ref_v);
                        if (err > max_rgb_err) max_rgb_err = err;
                        uint32_t sel = (uint32_t)(((doff + x) * 11u + (size_t)c * 7u) & 31u);
                        if (sel <= 5u) assert(drow[(size_t)x * 4u + (size_t)c] == brow[(size_t)x * 4u + (size_t)c]);
                    }
                }
                if ((size_t)w * 4u < ss) assert(drow[(size_t)w * 4u] == 0x77u);
            }
            assert(max_rgb_err <= 1);
        }

        // In-place dst == base check on 256x256 crop inside 512-wide image
        memcpy(dst_neon, src, full_rgba);
        assert(dm_fast_nchw_f16_delta_to_rgba8_2d_try(dst_sme, src, 512u * 4u, pr, pg, pb, 256u, 224u, 224u, DM_TEX_ANE_DZ_MAX_F16) == 1);
        assert(dm_fast_nchw_f16_delta_to_rgba8_2d_try(dst_neon, dst_neon, 512u * 4u, pr, pg, pb, 256u, 224u, 224u, DM_TEX_ANE_DZ_MAX_F16) == 1);
        for (uint32_t y = 0; y < 224u; y++) {
            assert(memcmp(dst_sme + (size_t)y * 512u * 4u, dst_neon + (size_t)y * 512u * 4u, 224u * 4u) == 0);
        }

        free(sp); free(dp_sme); free(dp_neon);
        free(rp); free(gp); free(bp); free(ap);
        free(nrp); free(ngp); free(nbp); free(nap);
        printf("TEX_ANE_2D_4CH_OK\n");
    }

    // 2. Multi-band deswizzle & write-side (to_linear==0) Tegra X1 & Switch 2 GOB swizzle round-trip + 256 B offset + fresh >1 MiB mmap
    {
        for (int sw2 = 0; sw2 <= 1; sw2++) {
            nvn_gob_switch2 = sw2;
            const int fmts[] = { 0x01, 0x05, 0x25, 0x29, 0x2E };
            const uint32_t bpps[] = { 1u, 2u, 4u, 8u, 16u };
            for (size_t fi = 0; fi < 5; fi++) {
                for (unsigned th = 0; th <= 4; th++) {
                    const struct { uint32_t w, h, d; size_t sub_off; } cases[] = {
                        { 512u / bpps[fi] * 2u, 128u, 1u, 0u },
                        { 512u / bpps[fi] * 2u, 128u, 1u, 256u }, // non-4 KiB 256 B up_shared_alloc offset!
                        { 512u / bpps[fi] * 2u, 131u, 1u, 256u }, // odd height bottom tail + 256 B offset!
                        { 512u / bpps[fi] * 2u + 3u, 131u, 1u, 0u }, // partial right edge + bottom tail
                        { 512u / bpps[fi], 64u, 3u, 128u },       // 3D multi-slice
                    };
                    for (size_t ci = 0; ci < sizeof(cases) / sizeof(cases[0]); ci++) {
                        nvn_texdesc d;
                        memset(&d, 0, sizeof d);
                        d.target = (cases[ci].d > 1u) ? 2 : 1;
                        d.format = fmts[fi];
                        d.width = cases[ci].w;
                        d.height = cases[ci].h;
                        d.depth = cases[ci].d;
                        d.levels = 1;
                        d.samples = 1;
                        d.pkg_layout = 1u + th;
                        nvn_texlayout L;
                        nvn_tex_layout(&d, &L);
                        size_t pitch = ((size_t)d.width * bpps[fi] + 63u) & ~63u;
                        size_t lin_sz = (size_t)d.depth * d.height * pitch;
                        size_t sub = cases[ci].sub_off;
                        void *bl_got_p = NULL, *bl_ref_p = NULL, *lin_in_p = NULL, *lin_out_p = NULL;
                        assert(posix_memalign(&bl_got_p, 16384u, (size_t)L.size + 64u) == 0);
                        assert(posix_memalign(&bl_ref_p, 16384u, (size_t)L.size + 64u) == 0);
                        assert(posix_memalign(&lin_in_p, 16384u, lin_sz + sub + 64u) == 0);
                        assert(posix_memalign(&lin_out_p, 16384u, lin_sz + sub + 64u) == 0);
                        uint8_t *lin_in = (uint8_t *)lin_in_p + sub;
                        uint8_t *lin_out = (uint8_t *)lin_out_p + sub;
                        for (size_t i = 0; i < lin_sz; i++) lin_in[i] = (uint8_t)xs64(&rng);
                        memset(bl_got_p, 0xA5, (size_t)L.size);
                        memset(bl_ref_p, 0xA5, (size_t)L.size);
                        memset(lin_out, 0x5A, lin_sz);

                        // Write-side swizzle (to_linear == 0) vs scalar reference
                        assert(nvn_swizzle(&d, 0, 0, lin_in, pitch, bl_got_p) == 0);
                        scalar_move_ref(&d, 0, (uint8_t *)bl_ref_p, lin_in, pitch, 0);
                        assert(memcmp(bl_got_p, bl_ref_p, (size_t)L.size) == 0);

                        // Read-side multi-band deswizzle (to_linear == 1) round-trip -> 0-byte diff!
                        assert(nvn_deswizzle(&d, 0, 0, bl_got_p, lin_out, pitch) == 0);
                        for (uint32_t z = 0; z < d.depth; z++) {
                            for (uint32_t y = 0; y < d.height; y++) {
                                size_t off = ((size_t)z * d.height + y) * pitch;
                                assert(memcmp(lin_out + off, lin_in + off, (size_t)d.width * bpps[fi]) == 0);
                            }
                        }
                        free(bl_got_p); free(bl_ref_p); free(lin_in_p); free(lin_out_p);
                    }
                }
            }

            // Fresh un-faulted > 1 MiB mmap 1080p RGBA8 (8.3 MiB!) round-trip (both to_linear=0 and to_linear=1)
            nvn_texdesc d1080;
            memset(&d1080, 0, sizeof d1080);
            d1080.target = 1; d1080.format = 0x25;
            d1080.width = 1920; d1080.height = 1080; d1080.depth = 1; d1080.levels = 1; d1080.samples = 1;
            nvn_texlayout L1080;
            nvn_tex_layout(&d1080, &L1080);
            size_t pitch1080 = 1920u * 4u;
            size_t sz1080 = pitch1080 * 1080u;
            uint8_t *src1080 = (uint8_t *)mmap(NULL, sz1080 + 4096u, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
            uint8_t *bl1080 = (uint8_t *)mmap(NULL, (size_t)L1080.size + 4096u, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
            uint8_t *dst1080 = (uint8_t *)mmap(NULL, sz1080 + 4096u, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
            assert(src1080 != MAP_FAILED && bl1080 != MAP_FAILED && dst1080 != MAP_FAILED);
            for (size_t i = 0; i < sz1080; i += 8u) {
                uint64_t r = xs64(&rng);
                memcpy(src1080 + 256u + i, &r, 8u);
            }
            // bl1080 and dst1080 are completely unfaulted > 8 MiB mmap pages + 256 B sub-page offset!
            assert(nvn_swizzle(&d1080, 0, 0, src1080 + 256u, pitch1080, bl1080) == 0);
            assert(nvn_deswizzle(&d1080, 0, 0, bl1080, dst1080 + 256u, pitch1080) == 0);
            assert(memcmp(src1080 + 256u, dst1080 + 256u, sz1080) == 0);
            munmap(src1080, sz1080 + 4096u);
            munmap(bl1080, (size_t)L1080.size + 4096u);
            munmap(dst1080, sz1080 + 4096u);
        }
        nvn_gob_switch2 = 0;
        printf("GOB_MULTIBAND_AND_SWIZZLE_0LSB_OK\n");
    }

    // 3. Pooled 16 KiB-aligned 64 KiB BC staging & UDIV-free stepping (single + 4-thread concurrent stress)
    {
        const uint32_t w = 260u, h = 196u; // non-power-of-2 block grid -> exercises (bx, by) wrap
        for (int kind = 1; kind <= 3; kind++) {
            size_t bpb = (kind == 1) ? 8u : 16u;
            size_t nblk = (size_t)((w + 3u) >> 2) * (size_t)((h + 3u) >> 2);
            uint8_t *bc = (uint8_t *)malloc(nblk * bpb);
            uint8_t *ref = (uint8_t *)malloc((size_t)w * h * 4u);
            assert(bc && ref);
            for (size_t i = 0; i < nblk * bpb; i++) bc[i] = (uint8_t)xs64(&rng);
            ref_decode_bc_image(kind, bc, w, h, ref, (size_t)w * 4u);
            bc_worker_ctx_t ctx = { bc, w, h, kind, ref };
            pthread_t ths[4];
            for (int t = 0; t < 4; t++) assert(pthread_create(&ths[t], NULL, bc_pool_worker, &ctx) == 0);
            for (int t = 0; t < 4; t++) assert(pthread_join(ths[t], NULL) == 0);
            free(bc); free(ref);
        }
        printf("POOLED_BC_STAGING_OK\n");
    }

    // 4. Callee-saved d8-d15 & x19-x24 preservation across all 8 new W61 SME2 kernels
    if (has_sme2) {
        void *pr = NULL, *pg = NULL, *pb = NULL, *pa = NULL, *rs = NULL, *rd = NULL, *ga = NULL, *gb = NULL;
        assert(posix_memalign(&pr, 16384u, 65536u) == 0);
        assert(posix_memalign(&pg, 16384u, 65536u) == 0);
        assert(posix_memalign(&pb, 16384u, 65536u) == 0);
        assert(posix_memalign(&pa, 16384u, 65536u) == 0);
        assert(posix_memalign(&rs, 16384u, 65536u) == 0);
        assert(posix_memalign(&rd, 16384u, 65536u) == 0);
        assert(posix_memalign(&ga, 16384u, 65536u) == 0);
        assert(posix_memalign(&gb, 16384u, 65536u) == 0);
        memset(pr, 0, 65536u); memset(pg, 0, 65536u); memset(pb, 0, 65536u); memset(pa, 0, 65536u);
        memset(rs, 0x42, 65536u); memset(rd, 0, 65536u); memset(ga, 0x24, 65536u); memset(gb, 0x55, 65536u);
        double r0 = check_callee_saved_w61((uint16_t *)pr, (uint16_t *)pg, (uint16_t *)pb, (uint16_t *)pa,
                                           (uint8_t *)rd, (const uint8_t *)rs, (uint8_t *)ga, (uint8_t *)gb, 0);
        double r1 = check_callee_saved_w61((uint16_t *)pr, (uint16_t *)pg, (uint16_t *)pb, (uint16_t *)pa,
                                           (uint8_t *)rd, (const uint8_t *)rs, (uint8_t *)ga, (uint8_t *)gb, 1);
        assert(fabs(r0 - r1) < 1e-12);
        free(pr); free(pg); free(pb); free(pa); free(rs); free(rd); free(ga); free(gb);
        printf("D8_D15_X19_X24_W61_OK\n");
    }

    printf("W61_SME2_ALL_OK\n");
    return 0;
}
'''

C_W61_MOCK_ACTIVATION_HARNESS = r'''
#include <assert.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>

#include "nvn_deswizzle.h"

static int g_enters = 0;
static int g_deswz1_calls = 0, g_deswz1_bands = 0;
static int g_deswz2_calls = 0, g_deswz2_bands = 0;
static int g_swz1_calls = 0, g_swz1_bands = 0;
static int g_swz2_calls = 0, g_swz2_bands = 0;

int dm_sme2_try_enter(void) { g_enters++; return 1; }
void dm_sme2_leave(void) {}

void dm_ssve_deswizzle_gobs_bands(uint8_t *dst_row0, size_t pitch, const uint8_t *gob_src,
                                  size_t num_gobs_x, size_t gob_stride, size_t num_bands,
                                  size_t band_wrap_step, uint64_t bh_and_rem) {
    (void)dst_row0; (void)pitch; (void)gob_src; (void)num_gobs_x;
    (void)gob_stride; (void)band_wrap_step; (void)bh_and_rem;
    g_deswz1_calls++;
    g_deswz1_bands += (int)num_bands;
}
void dm_ssve_deswizzle_gobs_sw2_bands(uint8_t *dst_row0, size_t pitch, const uint8_t *gob_src,
                                      size_t num_gobs_x, size_t gob_stride, size_t num_bands,
                                      size_t band_wrap_step, uint64_t bh_and_rem) {
    (void)dst_row0; (void)pitch; (void)gob_src; (void)num_gobs_x;
    (void)gob_stride; (void)band_wrap_step; (void)bh_and_rem;
    g_deswz2_calls++;
    g_deswz2_bands += (int)num_bands;
}
void dm_ssve_swizzle_gobs_bands(uint8_t *gob_dst, const uint8_t *src_row0, size_t pitch,
                                size_t num_gobs_x, size_t gob_stride, size_t num_bands,
                                size_t band_wrap_step, uint64_t bh_and_rem) {
    (void)gob_dst; (void)src_row0; (void)pitch; (void)num_gobs_x;
    (void)gob_stride; (void)band_wrap_step; (void)bh_and_rem;
    g_swz1_calls++;
    g_swz1_bands += (int)num_bands;
}
void dm_ssve_swizzle_gobs_sw2_bands(uint8_t *gob_dst, const uint8_t *src_row0, size_t pitch,
                                    size_t num_gobs_x, size_t gob_stride, size_t num_bands,
                                    size_t band_wrap_step, uint64_t bh_and_rem) {
    (void)gob_dst; (void)src_row0; (void)pitch; (void)num_gobs_x;
    (void)gob_stride; (void)band_wrap_step; (void)bh_and_rem;
    g_swz2_calls++;
    g_swz2_bands += (int)num_bands;
}

int main(void) {
    // 1024x256 RGBA8 (pitch = 4096 B, 1 MiB) at a 256 B sub-page offset (exact up_shared_alloc killer case!):
    // Old 4 KiB filter computed sme_y_lo=256, sme_y_hi=0 -> 0 bands!
    // Fixed W61 filter + pre-fault touch MUST activate ALL 32 bands in ONE single multi-band call!
    nvn_texdesc d;
    memset(&d, 0, sizeof d);
    d.target = 1; d.format = 0x25; d.width = 1024; d.height = 256; d.depth = 1; d.levels = 1; d.samples = 1;
    nvn_texlayout L;
    nvn_tex_layout(&d, &L);
    size_t pitch = 4096u;
    size_t lin_sz = pitch * 256u;

    uint8_t *bl = (uint8_t *)mmap(NULL, (size_t)L.size + 4096u, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    uint8_t *lin = (uint8_t *)mmap(NULL, lin_sz + 4096u, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    assert(bl != MAP_FAILED && lin != MAP_FAILED);

    // 1. Unfaulted anonymous mmap MUST NOT enter SME2 (Wave 58 mincore invariant, zero SM=1 faults):
    uint8_t *lin256 = lin + 256u;
    assert(((uintptr_t)lin256 & 4095u) == 256u);
    nvn_gob_switch2 = 0;
    assert(nvn_deswizzle(&d, 0, 0, bl, lin256, pitch) == 0);
    assert(g_enters == 0 && g_deswz1_calls == 0);

    // 2. Once staging pages are resident (as reused g_up_src_pool slabs are), fixed W61 4 KiB band filter
    //    MUST activate ALL 32 bands at a 256 B sub-page offset in ONE single multi-band call!
    memset(bl, 0x3A, (size_t)L.size);
    memset(lin256, 0x5C, lin_sz);
    assert(nvn_deswizzle(&d, 0, 0, bl, lin256, pitch) == 0);
    assert(g_enters == 1 && g_deswz1_calls == 1 && g_deswz1_bands == 32);

    assert(nvn_swizzle(&d, 0, 0, lin256, pitch, bl) == 0);
    assert(g_enters == 2 && g_swz1_calls == 1 && g_swz1_bands == 32);

    nvn_gob_switch2 = 1;
    assert(nvn_deswizzle(&d, 0, 0, bl, lin256, pitch) == 0);
    assert(g_enters == 3 && g_deswz2_calls == 1 && g_deswz2_bands == 32);

    assert(nvn_swizzle(&d, 0, 0, lin256, pitch, bl) == 0);
    assert(g_enters == 4 && g_swz2_calls == 1 && g_swz2_bands == 32);

    munmap(bl, (size_t)L.size + 4096u);
    munmap(lin, lin_sz + 4096u);
    printf("W61_256B_STAGING_ACTIVATION_OK\n");
    return 0;
}
'''

STANDALONE_W61_TEX_ANE_M = r'''
#define TEX_ANE_STANDALONE 1
#define NX_DM_GOV_STRONG 1
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <assert.h>
#include <stdio.h>
#include "dm_gov.h"
#include "nvn_tex_ane.inc"

int main(void) { @autoreleasepool {
    assert(dm_fast_rgba8_to_nchw4_f16_2d_try(NULL, NULL, NULL, NULL, NULL, 0, 0, 0, 0) == 0);
    assert(dm_fast_nchw_f16_delta_to_rgba8_2d_try(NULL, NULL, 0, NULL, NULL, NULL, 0, 0, 0, 0) == 0);
    printf("W61_TEX_ANE_STANDALONE_OK\n");
    return 0;
}}
'''


def _py_gob_off_sw1(x: int, y: int) -> int:
    return (x % 64 // 32) * 256 + (y % 8 // 2) * 64 + (x % 32 // 16) * 32 + (y % 2) * 16 + (x % 16)


def _py_gob_off_sw2(x: int, y: int) -> int:
    return (
        (x % 64 // 32) * 256
        + (y % 8 // 4) * 128
        + (x % 32 // 16) * 64
        + (y % 4 // 2) * 32
        + (y % 2) * 16
        + (x % 16)
    )


def _py_to_d(b: list[int]) -> list[int]:
    return list(struct.unpack("<8Q", bytes(b)))


def _py_from_d(d: list[int]) -> list[int]:
    return list(struct.pack("<8Q", *d))


def _py_tbl2(a: list[int], b: list[int], idx: list[int]) -> list[int]:
    cat = a + b
    return [cat[i] for i in idx]


def _py_band_filter_w61(sbase: int, pitch: int, rows: int, to_linear: int, bh: int) -> tuple[int, int]:
    full_rows = rows & ~7
    sme_y_lo, sme_y_hi = 0, full_rows
    if full_rows < rows:
        tail_pg = (sbase + full_rows * pitch) & ~4095
        while sme_y_hi > sme_y_lo and sbase + sme_y_hi * pitch > tail_pg:
            sme_y_hi -= 8
        if not to_linear:
            tail_blk_y = full_rows & ~((8 * bh) - 1)
            if sme_y_hi > tail_blk_y:
                sme_y_hi = tail_blk_y
    if sme_y_hi <= sme_y_lo:
        return full_rows, 0
    return sme_y_lo, sme_y_hi


class TestW61Sme2Static(unittest.TestCase):
    def test_pure_lf_env_switches_and_line128(self) -> None:
        for path in OWNED_FILES:
            data = path.read_bytes()
            self.assertNotIn(b"\r", data, f"CR byte found in {path}")

        r = subprocess.run(
            [sys.executable, str(REPO / "dm" / "tools" / "env_switches.py"), "--check"],
            cwd=REPO,
            capture_output=True,
            text=True,
        )
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)

        line128_py = HOST_DIR / "tests" / "line128.py"
        ns: dict[str, Any] = {"__file__": str(line128_py)}
        exec(compile(line128_py.read_text(encoding="utf-8"), str(line128_py), "exec"), ns)
        c_files = [str(NVN_DIR / "dm_copy.h"), str(NVN_DIR / "dm_copy.c"), str(TEX_DIR / "nvn_deswizzle.c")]
        dm_lines = ns["declared"](c_files)
        self.assertIn("g_bc_stage_pool", dm_lines)
        shared = ns["declared_shared"](c_files, dm_lines)
        self.assertEqual(shared, {}, f"Unpadded shared globals detected: {shared}")

    def test_ssve_assembly_contracts_and_m4_legality(self) -> None:
        asm = (NVN_DIR / "dm_copy_ssve.S").read_text(encoding="utf-8")
        self.assertIn(".arch armv9-a+sme2", asm)
        self.assertNotIn("smstart\n", asm)
        self.assertNotIn("smstop\n", asm)

        idx_bc = asm.index("_dm_ssve_decode_bc_blocks:")
        ordered = [f"_{s}:" for s in W61_NEW_SSVE_SYMS]
        for sym in ordered:
            self.assertIn(sym, asm)
            self.assertLess(
                asm.index(sym),
                idx_bc,
                f"{sym} must be placed above _dm_ssve_decode_bc_blocks: for W53/W58/W59/W60 slice compatibility",
            )

        for i, sym in enumerate(ordered):
            end_marker = ordered[i + 1] if i + 1 < len(ordered) else "_dm_ssve_decode_bc_blocks:"
            body = asm.split(sym, 1)[1].split(end_marker, 1)[0]
            self.assertIn("smstart sm", body, f"{sym} missing smstart sm")
            self.assertIn("smstop sm", body, f"{sym} missing smstop sm")
            self.assertIn("stp d8, d9", body, f"{sym} missing d8-d15 save")
            self.assertIn("ldp d8, d9", body, f"{sym} missing d8-d15 restore")
            self.assertIsNone(re.search(r"^\s+bl(?:r)?\b", body, re.M), f"{sym} calls function in streaming mode")
            bare = sym.lstrip("_").rstrip(":")
            if bare in W61_MULTIBAND_SYMS:
                self.assertIn("stp x19, x20, [sp, #-112]!", body, f"{sym} missing x19-x24 save")
                self.assertIn("ldp x19, x20, [sp], #112", body, f"{sym} missing x19-x24 restore")

        pk2d_body = asm.split("_dm_ssve_rgba8_to_nchw4_f16_2d:", 1)[1].split("_dm_ssve_nchw_f16_delta_to_rgba8_2d:", 1)[0]
        self.assertIn("ld4b {z0.b, z1.b, z2.b, z3.b}", pk2d_body)
        self.assertIn("uunpklo z10.h, z3.b", pk2d_body)
        self.assertIn("st1h {z10.h, z11.h}, pn9, [x15]", pk2d_body)

        clang = shutil.which("clang")
        objdump = shutil.which("llvm-objdump")
        if clang and objdump:
            with tempfile.TemporaryDirectory() as td:
                obj = Path(td) / "dm_copy_ssve.o"
                rc = subprocess.run(
                    [clang, "-target", "arm64-apple-macos15", "-c", str(NVN_DIR / "dm_copy_ssve.S"), "-o", str(obj)],
                    capture_output=True,
                    text=True,
                )
                self.assertEqual(rc.returncode, 0, rc.stdout + rc.stderr)
                dm4 = subprocess.run(
                    [objdump, "-d", "--no-show-raw-insn", "--mcpu=apple-m4", str(obj)],
                    capture_output=True,
                    text=True,
                    check=True,
                )
                self.assertNotIn("<unknown>", dm4.stdout, "Illegal instruction on Apple M4 SME2")
                syms = set(re.findall(r"^[0-9a-f]+ <(.+)>:$", dm4.stdout, re.M))
                for s in W61_NEW_SSVE_SYMS:
                    self.assertIn(f"_{s}", syms, f"Missing assembled symbol _{s}")
                leaked = [s for s in syms if s.startswith("L")]
                self.assertEqual(leaked, [], f"Internal local labels leaked as symbols: {leaked}")

    def test_wiring_cpu_scan_pooled_bc_and_deswizzle_fixes(self) -> None:
        scan_src = (REPO / "dm" / "ios" / "tools" / "cpu_scan.py").read_text(encoding="utf-8")
        for sym in W61_NEW_SSVE_SYMS:
            self.assertIn(f"'{sym}'", scan_src, f"Missing RUN_GUARDED entry '{sym}' in cpu_scan.py")

        h_src = (NVN_DIR / "dm_copy.h").read_text(encoding="utf-8")
        c_src = (NVN_DIR / "dm_copy.c").read_text(encoding="utf-8")
        for sym in (
            *W61_NEW_SSVE_SYMS,
            "dm_fast_rgba8_to_nchw4_f16_2d_try",
            "dm_fast_nchw_f16_delta_to_rgba8_2d_try",
        ):
            self.assertIn(sym, h_src)
            self.assertIn(sym, c_src)
        self.assertIn("DM_GOB_BAND_BH_REM", h_src)

        # Pooled 16 KiB BC staging & UDIV-free incremental (bx, by) stepping
        bc_fn = c_src.split("void dm_fast_decode_bc(", 1)[1].split("int dm_fast_decode_bc_try(", 1)[0]
        self.assertIn("g_bc_stage_pool", bc_fn)
        self.assertIn("atomic_exchange_explicit(&g_bc_stage_pool", bc_fn)
        self.assertIn("atomic_compare_exchange_strong_explicit(&g_bc_stage_pool", bc_fn)
        self.assertIn("if (++bx == bw)", bc_fn)
        self.assertNotIn("gidx / bw", bc_fn)
        self.assertLess(bc_fn.index("dm_pretouch_rw("), bc_fn.index("dm_sme2_try_enter()"))

        # Pre-touch strictly before dm_sme2_try_enter() in both 2D wrappers + wide-NEON fallbacks
        pk2d_fn = c_src.split("int dm_fast_rgba8_to_nchw4_f16_2d_try(", 1)[1].split(
            "int dm_fast_nchw_f16_delta_to_rgba8_2d_try(", 1
        )[0]
        df2d_fn = c_src.split("int dm_fast_nchw_f16_delta_to_rgba8_2d_try(", 1)[1]
        self.assertLess(pk2d_fn.index("dm_pretouch_rw("), pk2d_fn.index("dm_sme2_try_enter()"))
        self.assertIn("dm_neon_rgba8_to_nchw4_f16_2d(", pk2d_fn)
        self.assertLess(df2d_fn.index("dm_pretouch_rw("), df2d_fn.index("dm_sme2_try_enter()"))
        self.assertIn("dm_neon_nchw_f16_delta_to_rgba8_2d(", df2d_fn)

        # nvn_tex_ane.inc 2D tile-batched pack & restore wiring + weak stubs
        tex_src = (NVN_DIR / "nvn_tex_ane.inc").read_text(encoding="utf-8")
        self.assertIn("__attribute__((weak)) int dm_fast_rgba8_to_nchw4_f16_2d_try(", tex_src)
        self.assertIn("__attribute__((weak)) int dm_fast_nchw_f16_delta_to_rgba8_2d_try(", tex_src)
        pack_fn = tex_src.split("static void tex_ane_pack_tile_f16(", 1)[1].split("tex_ane_tile_take(", 1)[0]
        self.assertIn("dm_fast_rgba8_to_nchw4_f16_2d_try(", pack_fn)
        restore_fn = tex_src.split("static int tex_ane_restore_rgba(", 1)[1].split("tex_ane_on(", 1)[0]
        self.assertGreaterEqual(restore_fn.count("dm_fast_nchw_f16_delta_to_rgba8_2d_try("), 2)

        # nvn_deswizzle.c pre-fault touch, fixed 4 KiB band filter, multi-band & write-side swizzle
        deswz = (TEX_DIR / "nvn_deswizzle.c").read_text(encoding="utf-8")
        for sym in (
            "dm_ssve_deswizzle_gobs_bands",
            "dm_ssve_deswizzle_gobs_sw2_bands",
            "dm_ssve_swizzle_gobs",
            "dm_ssve_swizzle_gobs_sw2",
            "dm_ssve_swizzle_gobs_bands",
            "dm_ssve_swizzle_gobs_sw2_bands",
        ):
            self.assertIn(f"__attribute__((weak)) void {sym}(", deswz)
        self.assertIn("mincore(", deswz, "deswz_dst_resident must verify residency via full multi-chunk mincore()")
        self.assertIn("while (done < npages)", deswz, "mincore() must check all pages in 64-page chunks with zero >1 MiB hole")
        self.assertIn("deswz_src_pretouch(", deswz)
        move_fn = deswz.split("static int move(", 1)[1].split("int nvn_deswizzle(", 1)[0]
        self.assertIn("dm_ssve_deswizzle_gobs_sw2_bands : dm_ssve_deswizzle_gobs_bands", move_fn)
        self.assertIn("dm_ssve_swizzle_gobs_sw2_bands : dm_ssve_swizzle_gobs_bands", move_fn)
        self.assertLess(move_fn.index("deswz_dst_resident("), move_fn.index("enter_fn()"))

    def test_python_exact_models_swizzle_roundtrip_and_band_filter(self) -> None:
        # 1. Exact TBL inverse swizzle + forward deswizzle round-trip for Tegra X1 & Switch 2
        z27 = list(range(8))
        z30 = [(v & 4) + v for v in z27]
        z31 = [v + 4 for v in z30]
        z28 = [((v & 4) >> 1) | (v & 1) | ((v & 2) << 2) for v in z27]
        z29 = [v + 4 for v in z28]

        rng = random.Random(6104)
        lin = [[rng.randrange(256) for _ in range(64)] for _ in range(8)]
        z = [_py_to_d(lin[r]) for r in range(8)]

        # Tegra X1 write-side swizzle
        g_sw1 = [
            _py_tbl2(z[0], z[1], z28),
            _py_tbl2(z[2], z[3], z28),
            _py_tbl2(z[4], z[5], z28),
            _py_tbl2(z[6], z[7], z28),
            _py_tbl2(z[0], z[1], z29),
            _py_tbl2(z[2], z[3], z29),
            _py_tbl2(z[4], z[5], z29),
            _py_tbl2(z[6], z[7], z29),
        ]
        gob_sw1 = [b for chunk in g_sw1 for b in _py_from_d(chunk)]
        for y in range(8):
            for x in range(64):
                self.assertEqual(gob_sw1[_py_gob_off_sw1(x, y)], lin[y][x])

        # Switch 2 write-side swizzle
        z8, z9 = _py_tbl2(z[0], z[1], z28), _py_tbl2(z[2], z[3], z28)
        z10, z11 = _py_tbl2(z[0], z[1], z29), _py_tbl2(z[2], z[3], z29)
        z12, z13 = _py_tbl2(z[4], z[5], z28), _py_tbl2(z[6], z[7], z28)
        z14, z15 = _py_tbl2(z[4], z[5], z29), _py_tbl2(z[6], z[7], z29)
        g_sw2 = [
            _py_tbl2(z8, z9, z30),
            _py_tbl2(z8, z9, z31),
            _py_tbl2(z12, z13, z30),
            _py_tbl2(z12, z13, z31),
            _py_tbl2(z10, z11, z30),
            _py_tbl2(z10, z11, z31),
            _py_tbl2(z14, z15, z30),
            _py_tbl2(z14, z15, z31),
        ]
        gob_sw2 = [b for chunk in g_sw2 for b in _py_from_d(chunk)]
        for y in range(8):
            for x in range(64):
                self.assertEqual(gob_sw2[_py_gob_off_sw2(x, y)], lin[y][x])

        # 2. Multi-band band_wrap_step & bh_and_rem stepping model across th=0..4 and arbitrary start_band
        for th in range(5):
            bh = 1 << th
            block = 512 * bh
            gobs_x = 16
            wrap_step = gobs_x * block - (bh - 1) * 512
            for start_band in range(min(bh + 2, 10)):
                rem = bh - (start_band & (bh - 1))
                cur = (start_band // bh) * gobs_x * block + (start_band % bh) * 512
                for k in range(20):
                    b = start_band + k
                    exp = (b // bh) * gobs_x * block + (b % bh) * 512
                    self.assertEqual(cur, exp, f"th={th} start={start_band} k={k}")
                    rem -= 1
                    if rem == 0:
                        rem = bh
                        cur += wrap_step
                    else:
                        cur += 512

        # 3. Fixed 4 KiB band filter: 256 B-aligned up_shared_alloc activates 100% of bands when full_rows==rows
        lo, hi = _py_band_filter_w61(sbase=0x10000100, pitch=4096, rows=1024, to_linear=1, bh=16)
        self.assertEqual((lo, hi), (0, 1024))
        lo, hi = _py_band_filter_w61(sbase=0x10000100, pitch=512, rows=256, to_linear=0, bh=4)
        self.assertEqual((lo, hi), (0, 256))
        # Odd height bottom tail excludes only overlapping trailing band(s)
        lo, hi = _py_band_filter_w61(sbase=0x10000100, pitch=1024, rows=131, to_linear=1, bh=16)
        self.assertEqual((lo, hi), (0, 120))

    def test_pgo_provenance_integrity(self) -> None:
        prov_path = PGO_DIR / "host.provenance.json"
        prof_path = PGO_DIR / "host.profdata"
        self.assertTrue(prov_path.is_file(), "Missing dm/pgo/host.provenance.json")
        self.assertTrue(prof_path.is_file(), "Missing dm/pgo/host.profdata")
        prov = json.loads(prov_path.read_text(encoding="utf-8"))
        for key in (
            "profile",
            "profile_sha256",
            "trained",
            "source_commit",
            "source_dirty",
            "game",
            "procedure_short",
            "procedure",
            "routes",
            "synthetic_weight",
            "chain",
            "toolchain",
            "notes",
        ):
            self.assertIn(key, prov, f"Missing required key {key!r} in host.provenance.json")
        self.assertEqual(prov["profile"], "dm/pgo/host.profdata")
        self.assertRegex(prov["chain"], r"^[0-9a-f]{12}$")
        self.assertIsInstance(prov["source_dirty"], bool)
        self.assertRegex(prov["source_commit"], r"^[0-9a-f]{40}$")
        self.assertRegex(prov["profile_sha256"], r"^[0-9a-f]{64}$")
        actual_sha = hashlib.sha256(prof_path.read_bytes()).hexdigest()
        self.assertEqual(prov["profile_sha256"], actual_sha, "host.profdata SHA-256 mismatch")
        trained_dt = datetime.date.fromisoformat(prov["trained"])
        self.assertGreaterEqual(trained_dt, datetime.date(2026, 12, 1))
        if "applying_pct" in prov:
            self.assertGreaterEqual(float(prov["applying_pct"]), 99.0)
        if "stale_pct" in prov:
            self.assertLess(float(prov["stale_pct"]), 1.0)


@unittest.skipUnless(
    sys.platform == "darwin" and platform.machine() == "arm64",
    "Native SME2 / Apple Silicon execution requires Darwin arm64",
)
class TestW61Sme2Darwin(unittest.TestCase):
    def test_darwin_arm64_w61_sme2_parity_abi_staging_and_cpu_scan(self) -> None:
        with tempfile.TemporaryDirectory(prefix="w61_sme2_") as td:
            tdir = Path(td)
            src = tdir / "t_w61_sme2.c"
            exe = tdir / "t_w61_sme2"
            src.write_text(C_W61_SME2_HARNESS, encoding="utf-8", newline="\n")
            cc = subprocess.run(
                [
                    "clang",
                    "-std=c11",
                    "-O2",
                    "-g",
                    "-Wall",
                    "-Wextra",
                    "-Werror",
                    f"-I{NVN_DIR}",
                    f"-I{TEX_DIR}",
                    f"-I{HOST_DIR}",
                    "-o",
                    str(exe),
                    str(src),
                    str(NVN_DIR / "dm_copy.c"),
                    str(NVN_DIR / "dm_copy_ssve.S"),
                    str(TEX_DIR / "nvn_deswizzle.c"),
                    str(NVN_DIR / "nvn_tex.c"),
                    "-lm",
                    "-lpthread",
                ],
                capture_output=True,
                text=True,
            )
            self.assertEqual(cc.returncode, 0, cc.stdout + cc.stderr)
            run = subprocess.run([str(exe)], capture_output=True, text=True)
            self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
            for tok in (
                "TEX_ANE_2D_4CH_OK",
                "GOB_MULTIBAND_AND_SWIZZLE_0LSB_OK",
                "POOLED_BC_STAGING_OK",
                "W61_SME2_ALL_OK",
            ):
                self.assertIn(tok, run.stdout, run.stdout + run.stderr)
            if "SME2_AVAILABLE=1" in run.stdout:
                self.assertIn("D8_D15_X19_X24_W61_OK", run.stdout, run.stdout + run.stderr)

            rs = subprocess.run(
                [sys.executable, str(REPO / "dm" / "ios" / "tools" / "cpu_scan.py"), "--cpu", "apple-m3", str(exe)],
                cwd=REPO,
                capture_output=True,
                text=True,
            )
            self.assertEqual(rs.returncode, 0, rs.stdout + rs.stderr)
            for sym in W61_NEW_SSVE_SYMS:
                self.assertIn(sym, rs.stdout)

    def test_darwin_arm64_256b_staging_activation_and_standalone_links(self) -> None:
        with tempfile.TemporaryDirectory(prefix="w61_act_") as td:
            tdir = Path(td)

            # 1. Exact activation count on 256 B-aligned unfaulted staging (1 call, all 32 bands!)
            mock_src = tdir / "t_w61_mock.c"
            mock_exe = tdir / "t_w61_mock"
            mock_src.write_text(C_W61_MOCK_ACTIVATION_HARNESS, encoding="utf-8", newline="\n")
            cc = subprocess.run(
                [
                    "clang",
                    "-std=c11",
                    "-O2",
                    "-Wall",
                    "-Wextra",
                    "-Werror",
                    f"-I{TEX_DIR}",
                    "-o",
                    str(mock_exe),
                    str(mock_src),
                    str(TEX_DIR / "nvn_deswizzle.c"),
                    str(NVN_DIR / "nvn_tex.c"),
                ],
                capture_output=True,
                text=True,
            )
            self.assertEqual(cc.returncode, 0, cc.stdout + cc.stderr)
            rm = subprocess.run([str(mock_exe)], capture_output=True, text=True)
            self.assertEqual(rm.returncode, 0, rm.stdout + rm.stderr)
            self.assertIn("W61_256B_STAGING_ACTIVATION_OK", rm.stdout)

            # 2. Standalone t_tex.c weak-symbol link check (without dm_copy.c / dm_copy_ssve.S)
            t_tex = tdir / "t_tex"
            ct = subprocess.run(
                [
                    "clang",
                    "-O2",
                    "-Wall",
                    "-Wextra",
                    "-o",
                    str(t_tex),
                    str(TEX_DIR / "tests" / "t_tex.c"),
                    str(TEX_DIR / "nvn_deswizzle.c"),
                    str(NVN_DIR / "nvn_tex.c"),
                    "-lm",
                ],
                capture_output=True,
                text=True,
            )
            self.assertEqual(ct.returncode, 0, ct.stdout + ct.stderr)
            rt = subprocess.run([str(t_tex)], capture_output=True, text=True)
            self.assertEqual(rt.returncode, 0, rt.stdout + rt.stderr)
            self.assertIn("all passed: 7470/7470 checks passed", rt.stdout)

            # 3. Standalone nvn_tex_ane.inc weak-symbol link check (without dm_copy.c / dm_copy_ssve.S)
            tex_m = tdir / "t_w61_tex_standalone.m"
            tex_exe = tdir / "t_w61_tex_standalone"
            tex_m.write_text(STANDALONE_W61_TEX_ANE_M, encoding="utf-8", newline="\n")
            ca = subprocess.run(
                [
                    "clang",
                    "-fobjc-arc",
                    "-O2",
                    "-Wall",
                    "-Wextra",
                    "-Werror",
                    "-Wno-unused-function",
                    f"-I{NVN_DIR}",
                    f"-I{HOST_DIR}",
                    str(tex_m),
                    "-framework",
                    "Foundation",
                    "-framework",
                    "Metal",
                    "-o",
                    str(tex_exe),
                ],
                capture_output=True,
                text=True,
            )
            self.assertEqual(ca.returncode, 0, ca.stdout + ca.stderr)
            ra = subprocess.run([str(tex_exe)], capture_output=True, text=True)
            self.assertEqual(ra.returncode, 0, ra.stdout + ra.stderr)
            self.assertIn("W61_TEX_ANE_STANDALONE_OK", ra.stdout)


if __name__ == "__main__":
    unittest.main()
