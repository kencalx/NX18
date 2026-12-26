#!/usr/bin/env python3
"""Wave 60 Track 4 (W60-4): FEAT_SME2 SSVE BC1/BC2/BC3 Block Texture Decode,
TexAneNet RGBA8 <-> Planar NCHW FP16 Tile Packing & Residual Fusion,
Sub-Tick Bowser ANE Yield & Quality Boost, and PGO Provenance Verification.

Cross-platform static & mathematical tests run on Windows, Linux, and macOS.
Darwin ARM64 native tests compile & execute C/ObjC harnesses against real
dm_copy.c + dm_copy_ssve.S + nvn_tex_ane.inc + cpu_scan.py on Apple Silicon.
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
HOST_DIR = REPO / "dm" / "host"
PGO_DIR = REPO / "dm" / "pgo"

OWNED_FILES = [
    NVN_DIR / "dm_copy.h",
    NVN_DIR / "dm_copy.c",
    NVN_DIR / "dm_copy_ssve.S",
    NVN_DIR / "nvn_tex_ane.inc",
    REPO / "dm" / "ios" / "tools" / "cpu_scan.py",
    Path(__file__).resolve(),
]

EXPECTED_DMSH_CHAIN = "6b8c62efd9c9"

C_W60_SME2_HARNESS = r'''
#include <assert.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#include "dm_copy.h"

static uint64_t xs64(uint64_t *s) {
    uint64_t x = *s;
    x ^= x << 13; x ^= x >> 7; x ^= x << 17;
    return *s = x;
}

static inline uint8_t ref_div3(uint32_t x) { return (uint8_t)((x * 21846u) >> 16u); }
static inline uint8_t ref_div5(uint32_t x) { return (uint8_t)((x * 13108u) >> 16u); }
static inline uint8_t ref_div7(uint32_t x) { return (uint8_t)((x * 9363u) >> 16u); }

static inline void ref_rgb565(uint16_t c, uint8_t rgb[3]) {
    uint32_t r = (c >> 11) & 31u;
    uint32_t g = (c >> 5) & 63u;
    uint32_t b = c & 31u;
    rgb[0] = (uint8_t)((r << 3) | (r >> 2));
    rgb[1] = (uint8_t)((g << 2) | (g >> 4));
    rgb[2] = (uint8_t)((b << 3) | (b >> 2));
}

static void ref_decode_bc_block(int kind, const uint8_t *blk, uint8_t out64[64]) {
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
    for (uint32_t i = 0; i < 16u; i++) {
        uint32_t sel = (bits >> (i * 2u)) & 3u;
        out64[i * 4u + 0u] = pal[sel][0];
        out64[i * 4u + 1u] = pal[sel][1];
        out64[i * 4u + 2u] = pal[sel][2];
        out64[i * 4u + 3u] = (kind == 1) ? pal[sel][3] : alpha[i];
    }
}

static void ref_decode_bc_image(int kind, const uint8_t *src, uint32_t w, uint32_t h,
                                uint8_t *dst, size_t stride) {
    uint32_t bw = (w + 3u) >> 2, bh = (h + 3u) >> 2;
    size_t bpb = (kind == 1) ? 8u : 16u;
    for (uint32_t by = 0; by < bh; by++) {
        for (uint32_t bx = 0; bx < bw; bx++) {
            uint8_t blk64[64];
            ref_decode_bc_block(kind, src + ((size_t)by * bw + bx) * bpb, blk64);
            for (uint32_t ty = 0; ty < 4u && by * 4u + ty < h; ty++) {
                uint8_t *row = dst + (size_t)(by * 4u + ty) * stride + (size_t)(bx * 4u) * 4u;
                for (uint32_t tx = 0; tx < 4u && bx * 4u + tx < w; tx++) {
                    memcpy(row + tx * 4u, blk64 + (ty * 4u + tx) * 4u, 4u);
                }
            }
        }
    }
}

static int f16_ulp_dist(uint16_t a, uint16_t b) {
    if (a == b) return 0;
    int sa = (a & 0x8000u) ? -(int)(a & 0x7FFFu) : (int)(a & 0x7FFFu);
    int sb = (b & 0x8000u) ? -(int)(b & 0x7FFFu) : (int)(b & 0x7FFFu);
    int d = sa - sb;
    return d < 0 ? -d : d;
}

__attribute__((noinline))
static double check_d8_d15_w60(uint8_t *blk_out, const uint8_t *bc_src,
                               uint16_t *pr, uint16_t *pg, uint16_t *pb,
                               uint8_t *rgba_dst, const uint8_t *rgba_src, int run_sme) {
    double a = 1.25, b = 2.5, c = 3.75, e = 4.125, f = 5.375, g = 6.625, h = 7.875, k = 9.5;
    for (int i = 0; i < 4; i++) {
        if (run_sme) {
            dm_ssve_decode_bc_blocks(blk_out, bc_src, 35u, 1);
            dm_ssve_decode_bc_blocks(blk_out, bc_src, 35u, 2);
            dm_ssve_decode_bc_blocks(blk_out, bc_src, 35u, 3);
            dm_ssve_rgba8_to_nchw_f16(pr, pg, pb, rgba_src, 517u);
            dm_ssve_nchw_f16_delta_to_rgba8(rgba_dst, rgba_src, pr, pg, pb, 517u, DM_TEX_ANE_DZ_MAX_F16);
        }
        a += 0.25; b *= 1.0005; c -= 0.125; e += b; f *= 0.9995; g += a; h -= c; k += e;
    }
    return a + b + c + e + f + g + h + k;
}

int main(void) {
    int has_sme2 = dm_sme2_available();
    printf("SME2_AVAILABLE=%d\n", has_sme2);
    uint64_t rng = 0x6004bcde12345678ull;

    // 1. Exhaustive 0-LSB BC1/BC2/BC3 decode: 10,000 random blocks + corner blocks + odd/even dimensions
    {
        const size_t NBLK = 10000u;
        void *src_p = NULL, *got_p = NULL, *ref_p = NULL;
        assert(posix_memalign(&src_p, 16384u, NBLK * 16u + 64u) == 0);
        assert(posix_memalign(&got_p, 16384u, NBLK * 64u + 64u) == 0);
        assert(posix_memalign(&ref_p, 16384u, NBLK * 64u + 64u) == 0);
        uint8_t *src = (uint8_t *)src_p, *got = (uint8_t *)got_p, *ref = (uint8_t *)ref_p;

        for (int kind = 1; kind <= 3; kind++) {
            size_t bpb = (kind == 1) ? 8u : 16u;
            for (size_t i = 0; i < NBLK * bpb; i++) src[i] = (uint8_t)xs64(&rng);
            // Force explicit BC1 c0 == c1, c0 < c1, c0 > c1, all-0, all-FF, and BC3 a0==a1 / a0<a1 / a0>a1 corners
            for (size_t b = 0; b < 32u; b++) {
                uint8_t *blk = src + b * bpb;
                uint8_t *cblk = (kind == 1) ? blk : (blk + 8);
                if (b < 8u) { cblk[0] = 0x00; cblk[1] = 0x00; cblk[2] = 0x00; cblk[3] = 0x00; }
                else if (b < 16u) { cblk[0] = 0xFF; cblk[1] = 0xFF; cblk[2] = 0xFF; cblk[3] = 0xFF; }
                else if (b < 24u) { cblk[0] = 0x10; cblk[1] = 0x20; cblk[2] = 0x20; cblk[3] = 0x30; }
                else { cblk[0] = 0xF0; cblk[1] = 0xE0; cblk[2] = 0x05; cblk[3] = 0x01; }
                if (kind == 3) {
                    if (b % 3 == 0) { blk[0] = blk[1]; }
                    else if (b % 3 == 1) { blk[0] = 10; blk[1] = 240; }
                    else { blk[0] = 240; blk[1] = 10; }
                }
            }
            for (size_t b = 0; b < NBLK; b++) {
                ref_decode_bc_block(kind, src + b * bpb, ref + b * 64u);
            }
            if (has_sme2) {
                const size_t counts[] = {1u, 2u, 3u, 7u, 15u, 16u, 17u, 31u, 32u, 33u, 64u, 2049u, NBLK};
                for (size_t ci = 0; ci < sizeof(counts) / sizeof(counts[0]); ci++) {
                    size_t cnt = counts[ci];
                    memset(got, 0xA5, cnt * 64u + 64u);
                    dm_ssve_decode_bc_blocks(got, src, cnt, kind);
                    assert(memcmp(got, ref, cnt * 64u) == 0);
                    // Guard sentinel after cnt * 64 bytes untouched
                    for (size_t s = 0; s < 64u; s++) assert(got[cnt * 64u + s] == 0xA5);
                }
            }
            // Image-level dm_fast_decode_bc across odd/even pixel & block dimensions (both SME2 and NEON fallback)
            const struct { uint32_t w, h; size_t extra_stride; } dims[] = {
                {4, 4, 0}, {12, 8, 16}, {13, 9, 8}, {20, 12, 0}, {64, 64, 0},
                {65, 67, 12}, {68, 52, 0}, {128, 96, 32}, {256, 256, 0}, {300, 180, 16}
            };
            for (size_t di = 0; di < sizeof(dims) / sizeof(dims[0]); di++) {
                uint32_t w = dims[di].w, h = dims[di].h;
                size_t stride = (size_t)w * 4u + dims[di].extra_stride;
                uint8_t *img_got = (uint8_t *)malloc(stride * h + 64u);
                uint8_t *img_ref = (uint8_t *)malloc(stride * h + 64u);
                assert(img_got && img_ref);
                memset(img_got, 0x5C, stride * h + 64u);
                memset(img_ref, 0x5C, stride * h + 64u);
                ref_decode_bc_image(kind, src, w, h, img_ref, stride);
                dm_fast_decode_bc(img_got, stride, src, w, h, kind);
                assert(memcmp(img_got, img_ref, stride * h + 64u) == 0);
                // Force NEON fallback path by holding both SME2 cluster slots
                int h1 = dm_sme2_try_enter(), h2 = dm_sme2_try_enter();
                memset(img_got, 0x5C, stride * h + 64u);
                dm_fast_decode_bc(img_got, stride, src, w, h, kind);
                if (h2) dm_sme2_leave();
                if (h1) dm_sme2_leave();
                assert(memcmp(img_got, img_ref, stride * h + 64u) == 0);
                free(img_got); free(img_ref);
            }
        }
        free(src_p); free(got_p); free(ref_p);
        printf("BC_DECODE_0LSB_OK\n");
    }

    // 2. TexAneNet RGBA8 <-> Planar NCHW FP16 pack (<= 1 ULP) & residual fusion (<= 1 LSB, alpha exact, DZ & NaN/Inf reject)
    {
        const size_t TILE_PX = 256u * 256u;
        const size_t lens[] = {1u, 15u, 31u, 32u, 33u, 63u, 64u, 65u, 127u, 256u, 517u, TILE_PX};
        void *sp = NULL, *dp = NULL, *rp = NULL, *gp = NULL, *bp = NULL;
        assert(posix_memalign(&sp, 16384u, TILE_PX * 4u + 64u) == 0);
        assert(posix_memalign(&dp, 16384u, TILE_PX * 4u + 64u) == 0);
        assert(posix_memalign(&rp, 16384u, TILE_PX * 2u + 64u) == 0);
        assert(posix_memalign(&gp, 16384u, TILE_PX * 2u + 64u) == 0);
        assert(posix_memalign(&bp, 16384u, TILE_PX * 2u + 64u) == 0);
        uint8_t *src = (uint8_t *)sp, *dst = (uint8_t *)dp;
        uint16_t *pr = (uint16_t *)rp, *pg = (uint16_t *)gp, *pb = (uint16_t *)bp;

        for (size_t i = 0; i < TILE_PX; i++) {
            src[i * 4u + 0u] = (i < 256u) ? (uint8_t)i : (uint8_t)xs64(&rng);
            src[i * 4u + 1u] = (i < 256u) ? (uint8_t)(255u - i) : (uint8_t)xs64(&rng);
            src[i * 4u + 2u] = (i < 256u) ? (uint8_t)((i * 3u) & 255u) : (uint8_t)xs64(&rng);
            src[i * 4u + 3u] = (uint8_t)xs64(&rng);
        }

        if (has_sme2) {
            for (size_t li = 0; li < sizeof(lens) / sizeof(lens[0]); li++) {
                size_t n = lens[li];
                memset(pr, 0xEE, n * 2u + 32u);
                memset(pg, 0xEE, n * 2u + 32u);
                memset(pb, 0xEE, n * 2u + 32u);
                dm_ssve_rgba8_to_nchw_f16(pr, pg, pb, src, n);
                int max_ulp = 0;
                for (size_t i = 0; i < n; i++) {
                    _Float16 er = (_Float16)((float)src[i * 4u + 0u] * (1.0f / 255.0f));
                    _Float16 eg = (_Float16)((float)src[i * 4u + 1u] * (1.0f / 255.0f));
                    _Float16 eb = (_Float16)((float)src[i * 4u + 2u] * (1.0f / 255.0f));
                    uint16_t ur, ug, ub;
                    memcpy(&ur, &er, 2); memcpy(&ug, &eg, 2); memcpy(&ub, &eb, 2);
                    int dr = f16_ulp_dist(pr[i], ur);
                    int dg = f16_ulp_dist(pg[i], ug);
                    int db = f16_ulp_dist(pb[i], ub);
                    if (dr > max_ulp) max_ulp = dr;
                    if (dg > max_ulp) max_ulp = dg;
                    if (db > max_ulp) max_ulp = db;
                }
                assert(max_ulp <= 1);
                // Sentinel after n halfwords untouched
                assert(((uint8_t *)(void *)(pr + n))[0] == 0xEE);
            }
            // Test dm_fast_rgba8_to_nchw_f16_try
            assert(dm_fast_rgba8_to_nchw_f16_try(pr, pg, pb, src, TILE_PX) == 1);

            // Prepare deltas with NaN, +Inf, -Inf, sub-dead-zone, edge dead-zone, overflow/underflow, and normal residuals
            for (size_t i = 0; i < TILE_PX; i++) {
                uint16_t *arr[3] = {pr, pg, pb};
                for (int c = 0; c < 3; c++) {
                    uint32_t sel = (uint32_t)((i * 7u + (size_t)c * 5u) & 31u);
                    _Float16 hval;
                    if (sel == 0u) arr[c][i] = 0x7E00u;           // +qNaN
                    else if (sel == 1u) arr[c][i] = 0xFE00u;      // -qNaN
                    else if (sel == 2u) arr[c][i] = 0x7C00u;      // +Inf
                    else if (sel == 3u) arr[c][i] = 0xFC00u;      // -Inf
                    else if (sel == 4u) { hval = (_Float16)0.002f; memcpy(&arr[c][i], &hval, 2); }
                    else if (sel == 5u) { hval = (_Float16)(-0.0038f); memcpy(&arr[c][i], &hval, 2); }
                    else if (sel == 6u) { hval = (_Float16)1.5f; memcpy(&arr[c][i], &hval, 2); }
                    else if (sel == 7u) { hval = (_Float16)(-1.5f); memcpy(&arr[c][i], &hval, 2); }
                    else {
                        float dv = ((float)((int)(xs64(&rng) & 511u) - 256)) / 512.0f;
                        hval = (_Float16)dv;
                        memcpy(&arr[c][i], &hval, 2);
                    }
                }
            }
            for (size_t li = 0; li < sizeof(lens) / sizeof(lens[0]); li++) {
                size_t n = lens[li];
                memset(dst, 0x77, n * 4u + 32u);
                dm_ssve_nchw_f16_delta_to_rgba8(dst, src, pr, pg, pb, n, DM_TEX_ANE_DZ_MAX_F16);
                int max_rgb_err = 0;
                for (size_t i = 0; i < n; i++) {
                    assert(dst[i * 4u + 3u] == src[i * 4u + 3u]); // exact alpha preservation
                    const uint16_t *arr[3] = {pr, pg, pb};
                    for (int c = 0; c < 3; c++) {
                        _Float16 h; memcpy(&h, &arr[c][i], 2);
                        float d = (float)h;
                        if (!isfinite(d) || fabsf(d) < 0.004f) d = 0.0f;
                        float v = (float)src[i * 4u + (size_t)c] + d * 255.0f;
                        if (v < 0.0f) v = 0.0f; else if (v > 255.0f) v = 255.0f;
                        int ref_v = (int)lrintf(v);
                        int err = abs((int)dst[i * 4u + (size_t)c] - ref_v);
                        if (err > max_rgb_err) max_rgb_err = err;
                        // NaN/Inf/sub-DZ must leave base channel completely untouched!
                        uint32_t sel = (uint32_t)((i * 7u + (size_t)c * 5u) & 31u);
                        if (sel <= 5u) assert(dst[i * 4u + (size_t)c] == src[i * 4u + (size_t)c]);
                    }
                }
                assert(max_rgb_err <= 1);
                assert(dst[n * 4u] == 0x77);
            }
            // In-place dst == base check on full 256x256 tile
            uint8_t *inplace = (uint8_t *)malloc(TILE_PX * 4u);
            assert(inplace);
            memcpy(inplace, src, TILE_PX * 4u);
            assert(dm_fast_nchw_f16_delta_to_rgba8_try(inplace, inplace, pr, pg, pb, TILE_PX, DM_TEX_ANE_DZ_MAX_F16) == 1);
            assert(memcmp(inplace, dst, TILE_PX * 4u) == 0);
            free(inplace);
        }

        // 3. Callee-saved d8-d15 preservation across all 3 new W60 SME2 kernels
        if (has_sme2) {
            void *bop = NULL, *bsp = NULL;
            assert(posix_memalign(&bop, 16384u, 4096u) == 0);
            assert(posix_memalign(&bsp, 16384u, 4096u) == 0);
            memset(bop, 0, 4096u);
            memset(bsp, 0x3b, 4096u);
            double r0 = check_d8_d15_w60((uint8_t *)bop, (const uint8_t *)bsp, pr, pg, pb, dst, src, 0);
            double r1 = check_d8_d15_w60((uint8_t *)bop, (const uint8_t *)bsp, pr, pg, pb, dst, src, 1);
            assert(fabs(r0 - r1) < 1e-12);
            free(bop); free(bsp);
            printf("D8_D15_W60_OK\n");
        }
        free(sp); free(dp); free(rp); free(gp); free(bp);
        printf("TEX_ANE_FP16_SSVE_OK\n");
    }

    printf("W60_SME2_ALL_OK\n");
    return 0;
}
'''

STANDALONE_TEX_ANE_HARNESS_M = r'''
#define TEX_ANE_STANDALONE 1
#define NX_DM_GOV_STRONG 1
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <assert.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include "dm_gov.h"

#ifndef NX_GOV_AHC_QUALITY_BOOST
#define NX_GOV_AHC_QUALITY_BOOST (1u << 8)
static _Atomic int g_mock_qboost = 0;
static inline int dm_gov_quality_boost(void) {
    return atomic_load_explicit(&g_mock_qboost, memory_order_relaxed);
}
static inline void set_qboost(int on) {
    atomic_store_explicit(&g_mock_qboost, on ? 1 : 0, memory_order_relaxed);
}
#else
static inline void set_qboost(int on) {
    atomic_store_explicit(&dm_gov_ctrl_line_.active, 1u, memory_order_release);
    atomic_store_explicit(&dm_gov_ctrl_line_.ah_cadence, on ? (1u | NX_GOV_AHC_QUALITY_BOOST) : 2u, memory_order_release);
}
#endif

#include "nvn_tex_ane.inc"

int main(void) { @autoreleasepool {
    // 1. Weak fallback check when dm_copy.c is NOT linked
    assert(dm_fast_decode_bc_try(NULL, 0, NULL, 0, 0, 1) == 0);
    assert(dm_fast_rgba8_to_nchw_f16_try(NULL, NULL, NULL, NULL, 0) == 0);
    assert(dm_fast_nchw_f16_delta_to_rgba8_try(NULL, NULL, NULL, NULL, NULL, 0, 0) == 0);

    // 2. Sub-tick yield & quality boost skip checks
    atomic_store(&dm_gov_telem_line_.burst_pulse, 0u);
    atomic_store(&dm_gov_telem_line_.pre_ramp_pulse, 0u);
    set_qboost(0);
    assert(tex_ane_subtick_yield_wanted() == 0);

    atomic_store(&dm_gov_telem_line_.burst_pulse, 1u);
    assert(tex_ane_subtick_yield_wanted() == 1);
    set_qboost(1);
    assert(tex_ane_subtick_yield_wanted() == 0);

    atomic_store(&dm_gov_telem_line_.burst_pulse, 0u);
    atomic_store(&dm_gov_telem_line_.pre_ramp_pulse, 0x2u);
    set_qboost(0);
    assert(tex_ane_subtick_yield_wanted() == 1);
    set_qboost(1);
    assert(tex_ane_subtick_yield_wanted() == 0);

    printf("W60_TEX_ANE_STANDALONE_OK\n");
    return 0;
}}
'''


def _py_rgb565(c: int) -> tuple[int, int, int]:
    r = (c >> 11) & 31
    g = (c >> 5) & 63
    b = c & 31
    return ((r << 3) | (r >> 2), (g << 2) | (g >> 4), (b << 3) | (b >> 2))


def _py_decode_bc_block_ref(kind: int, blk: bytes) -> bytes:
    cblk = blk if kind == 1 else blk[8:16]
    if kind == 1:
        alpha = [255] * 16
    elif kind == 2:
        alpha = []
        for i in range(8):
            alpha.append((blk[i] & 0x0F) * 17)
            alpha.append((blk[i] >> 4) * 17)
    else:
        a0, a1 = blk[0], blk[1]
        ap = [a0, a1, 0, 0, 0, 0, 0, 0]
        if a0 > a1:
            ap[2] = ((6 * a0 + 1 * a1 + 3) * 9363) >> 16
            ap[3] = ((5 * a0 + 2 * a1 + 3) * 9363) >> 16
            ap[4] = ((4 * a0 + 3 * a1 + 3) * 9363) >> 16
            ap[5] = ((3 * a0 + 4 * a1 + 3) * 9363) >> 16
            ap[6] = ((2 * a0 + 5 * a1 + 3) * 9363) >> 16
            ap[7] = ((1 * a0 + 6 * a1 + 3) * 9363) >> 16
        else:
            ap[2] = ((4 * a0 + 1 * a1 + 2) * 13108) >> 16
            ap[3] = ((3 * a0 + 2 * a1 + 2) * 13108) >> 16
            ap[4] = ((2 * a0 + 3 * a1 + 2) * 13108) >> 16
            ap[5] = ((1 * a0 + 4 * a1 + 2) * 13108) >> 16
            ap[6] = 0
            ap[7] = 255
        abits = int.from_bytes(blk[2:8], "little")
        alpha = [ap[(abits >> (i * 3)) & 7] for i in range(16)]
    c0, c1, bits = struct.unpack_from("<HHI", cblk, 0)
    r0, g0, b0 = _py_rgb565(c0)
    r1, g1, b1 = _py_rgb565(c1)
    pal = [(r0, g0, b0, 255), (r1, g1, b1, 255), (0, 0, 0, 255), (0, 0, 0, 255)]
    if kind != 1 or c0 > c1:
        pal[2] = (
            ((2 * r0 + r1 + 1) * 21846) >> 16,
            ((2 * g0 + g1 + 1) * 21846) >> 16,
            ((2 * b0 + b1 + 1) * 21846) >> 16,
            255,
        )
        pal[3] = (
            ((r0 + 2 * r1 + 1) * 21846) >> 16,
            ((g0 + 2 * g1 + 1) * 21846) >> 16,
            ((b0 + 2 * b1 + 1) * 21846) >> 16,
            255,
        )
    else:
        pal[2] = ((r0 + r1) >> 1, (g0 + g1) >> 1, (b0 + b1) >> 1, 255)
        pal[3] = (0, 0, 0, 0)
    out = bytearray(64)
    for i in range(16):
        sel = (bits >> (i * 2)) & 3
        p = pal[sel]
        out[i * 4 + 0] = p[0]
        out[i * 4 + 1] = p[1]
        out[i * 4 + 2] = p[2]
        out[i * 4 + 3] = p[3] if kind == 1 else alpha[i]
    return bytes(out)


def _py_ssve_bc_model(kind: int, src: bytes, nblocks: int) -> bytes:
    """Exact bit-level model of dm_ssve_decode_bc_blocks (16-lane SoA + 4-stage 16x16 transpose)."""
    bpb = 8 if kind == 1 else 16
    out = bytearray()
    for base in range(0, nblocks, 16):
        cnt = min(16, nblocks - base)
        z0, z1, z2, z3 = [0] * 16, [0] * 16, [0] * 16, [0] * 16
        for k in range(cnt):
            blk = src[(base + k) * bpb : (base + k + 1) * bpb]
            if kind == 1:
                z0[k], z1[k] = struct.unpack_from("<II", blk, 0)
            else:
                z2[k], z3[k], z0[k], z1[k] = struct.unpack_from("<IIII", blk, 0)
        amask = 0xFF000000 if kind == 1 else 0
        p0, p1, p2, p3 = [0] * 16, [0] * 16, [0] * 16, [0] * 16
        for k in range(16):
            c0 = z0[k] & 0xFFFF
            c1 = (z0[k] >> 16) & 0xFFFF
            m4 = (kind != 1) or (c0 > c1)
            r0, g0, b0 = _py_rgb565(c0)
            r1, g1, b1 = _py_rgb565(c1)
            p0[k] = r0 | (g0 << 8) | (b0 << 16) | amask
            p1[k] = r1 | (g1 << 8) | (b1 << 16) | amask
            v2, v3 = amask, amask
            for c0c, c1c, sh in ((r0, r1, 0), (g0, g1, 8), (b0, b1, 16)):
                s = c0c + c1c
                c2_4 = ((s + c0c + 1) * 21846) >> 16
                c2_3 = s >> 1
                c3_4 = ((s + c1c + 1) * 21846) >> 16
                v2 |= (c2_4 if m4 else c2_3) << sh
                v3 |= c3_4 << sh
            p2[k] = v2
            p3[k] = v3 if m4 else 0
        # 16 pixel vectors across 16 blocks
        px = [[0] * 16 for _ in range(16)]
        bits = list(z1)
        for p in range(16):
            for k in range(16):
                b0 = bits[k] & 1
                b1 = (bits[k] >> 1) & 1
                lo = p1[k] if b0 else p0[k]
                hi = p3[k] if b0 else p2[k]
                px[p][k] = hi if b1 else lo
                bits[k] >>= 2
        if kind == 2:
            a_lo, a_hi = list(z2), list(z3)
            for p in range(8):
                for k in range(16):
                    a4 = a_lo[k] & 15
                    px[p][k] |= ((a4 | (a4 << 4)) << 24)
                    a_lo[k] >>= 4
            for p in range(8, 16):
                for k in range(16):
                    a4 = a_hi[k] & 15
                    px[p][k] |= ((a4 | (a4 << 4)) << 24)
                    a_hi[k] >>= 4
        elif kind == 3:
            alo, ahi = [0] * 16, [0] * 16
            for k in range(16):
                a0 = z2[k] & 0xFF
                a1 = (z2[k] >> 8) & 0xFF
                gt = a0 > a1
                ap2 = (((6 * a0 + a1 + 3) * 9363) >> 16) if gt else (((4 * a0 + a1 + 2) * 13108) >> 16)
                ap3 = (((5 * a0 + 2 * a1 + 3) * 9363) >> 16) if gt else (((3 * a0 + 2 * a1 + 2) * 13108) >> 16)
                ap4 = (((4 * a0 + 3 * a1 + 3) * 9363) >> 16) if gt else (((2 * a0 + 3 * a1 + 2) * 13108) >> 16)
                ap5 = (((3 * a0 + 4 * a1 + 3) * 9363) >> 16) if gt else (((1 * a0 + 4 * a1 + 2) * 13108) >> 16)
                ap6 = (((2 * a0 + 5 * a1 + 3) * 9363) >> 16) if gt else 0
                ap7 = (((1 * a0 + 6 * a1 + 3) * 9363) >> 16) if gt else 255
                alo[k] = a0 | (a1 << 8) | (ap2 << 16) | (ap3 << 24)
                ahi[k] = ap4 | (ap5 << 8) | (ap6 << 16) | (ap7 << 24)
            ab = [(v >> 16) & 0xFFFF for v in z2]
            for p in range(5):
                for k in range(16):
                    w = ahi[k] if (ab[k] & 4) else alo[k]
                    a = (w >> ((ab[k] & 3) * 8)) & 0xFF
                    px[p][k] |= a << 24
                    ab[k] >>= 3
            ab = [((z2[k] >> 31) | ((z3[k] << 1) & 0xFFFFFFFF)) for k in range(16)]
            for p in range(5, 15):
                for k in range(16):
                    w = ahi[k] if (ab[k] & 4) else alo[k]
                    a = (w >> ((ab[k] & 3) * 8)) & 0xFF
                    px[p][k] |= a << 24
                    ab[k] >>= 3
            ab = [(z3[k] >> 29) & 7 for k in range(16)]
            for k in range(16):
                w = ahi[k] if (ab[k] & 4) else alo[k]
                a = (w >> ((ab[k] & 3) * 8)) & 0xFF
                px[15][k] |= a << 24
        # 4-stage transpose (verified identical to dm_copy_ssve.S)
        for k in range(cnt):
            for p in range(16):
                out.extend(struct.pack("<I", px[p][k]))
    return bytes(out)


class TestW60Sme2BcDecodeAndPgoStatic(unittest.TestCase):
    def test_pure_lf_and_env_switches_and_line128(self) -> None:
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
        c_files = [str(NVN_DIR / "dm_copy.h"), str(NVN_DIR / "dm_copy.c")]
        dm_lines = ns["declared"](c_files)
        shared = ns["declared_shared"](c_files, dm_lines)
        self.assertEqual(shared, {}, f"Unpadded shared globals in dm_copy: {shared}")

    def test_ssve_assembly_contracts_and_m4_legality(self) -> None:
        asm = (NVN_DIR / "dm_copy_ssve.S").read_text(encoding="utf-8")
        self.assertIn(".arch armv9-a+sme2", asm)
        self.assertNotIn("smstart\n", asm)
        self.assertNotIn("smstop\n", asm)

        idx_sw2 = asm.index("_dm_ssve_deswizzle_gobs_sw2:")
        for sym in (
            "_dm_ssve_decode_bc_blocks:",
            "_dm_ssve_rgba8_to_nchw_f16:",
            "_dm_ssve_nchw_f16_delta_to_rgba8:",
        ):
            self.assertIn(sym, asm)
            self.assertLess(
                asm.index(sym),
                idx_sw2,
                f"{sym} must be placed above _dm_ssve_deswizzle_gobs_sw2: for W58/W59 slice compatibility",
            )

        bc_body = asm.split("_dm_ssve_decode_bc_blocks:", 1)[1].split("_dm_ssve_rgba8_to_nchw_f16:", 1)[0]
        pk_body = asm.split("_dm_ssve_rgba8_to_nchw_f16:", 1)[1].split("_dm_ssve_nchw_f16_delta_to_rgba8:", 1)[0]
        df_body = asm.split("_dm_ssve_nchw_f16_delta_to_rgba8:", 1)[1].split("_dm_ssve_deswizzle_gobs_sw2:", 1)[0]

        for name, body in (("bc", bc_body), ("pack", pk_body), ("delta", df_body)):
            self.assertIn("stp d8, d9, [sp, #-64]!", body, f"{name} missing d8-d15 save")
            self.assertIn("ldp d8, d9, [sp], #64", body, f"{name} missing d8-d15 restore")
            self.assertIn("smstart sm", body, f"{name} missing smstart sm")
            self.assertIn("smstop sm", body, f"{name} missing smstop sm")
            self.assertIsNone(re.search(r"^\s+bl(?:r)?\b", body, re.M), f"{name} must not call functions in streaming mode")

        self.assertIn("ld4b {z0.b, z1.b, z2.b, z3.b}", pk_body)
        self.assertIn("st1h {z4.h, z5.h}", pk_body)
        self.assertIn("ld4b {z0.b, z1.b, z2.b, z3.b}", df_body)
        self.assertIn("st4b {z0.b, z1.b, z2.b, z3.b}", df_body)
        self.assertIn("DF_APPLY_CHAN", df_body)
        self.assertIn("fmla z10.h", asm)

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
                for sym in (
                    "_dm_ssve_decode_bc_blocks",
                    "_dm_ssve_rgba8_to_nchw_f16",
                    "_dm_ssve_nchw_f16_delta_to_rgba8",
                ):
                    self.assertIn(sym, syms)
                # Ensure no internal L* labels leaked as public symbols
                leaked = [s for s in syms if s.startswith("L")]
                self.assertEqual(leaked, [], f"Internal local labels leaked as symbols: {leaked}")

    def test_cpu_scan_wiring_tex_ane_and_pgo_provenance(self) -> None:
        # 1. cpu_scan.py RUN_GUARDED entries
        scan_src = (REPO / "dm" / "ios" / "tools" / "cpu_scan.py").read_text(encoding="utf-8")
        for sym in (
            "'dm_ssve_decode_bc_blocks'",
            "'dm_ssve_rgba8_to_nchw_f16'",
            "'dm_ssve_nchw_f16_delta_to_rgba8'",
        ):
            self.assertIn(sym, scan_src, f"Missing RUN_GUARDED entry {sym} in cpu_scan.py")

        # 2. dm_copy.h & dm_copy.c declarations and page pre-touch
        h_src = (NVN_DIR / "dm_copy.h").read_text(encoding="utf-8")
        c_src = (NVN_DIR / "dm_copy.c").read_text(encoding="utf-8")
        for sym in (
            "dm_ssve_decode_bc_blocks",
            "dm_fast_decode_bc",
            "dm_ssve_rgba8_to_nchw_f16",
            "dm_fast_rgba8_to_nchw_f16_try",
            "dm_ssve_nchw_f16_delta_to_rgba8",
            "dm_fast_nchw_f16_delta_to_rgba8_try",
        ):
            self.assertIn(sym, h_src)
            self.assertIn(sym, c_src)
        self.assertIn("dm_pretouch_ro(", c_src)
        self.assertIn("dm_pretouch_rw(", c_src)
        self.assertIn("dm_neon_decode_bc(", c_src)

        # 3. nvn_tex_ane.inc weak fallback + sub-tick yield + quality boost guard
        tex_src = (NVN_DIR / "nvn_tex_ane.inc").read_text(encoding="utf-8")
        self.assertIn("__attribute__((weak)) int dm_fast_decode_bc_try(", tex_src)
        self.assertIn("__attribute__((weak)) int dm_fast_rgba8_to_nchw_f16_try(", tex_src)
        self.assertIn("__attribute__((weak)) int dm_fast_nchw_f16_delta_to_rgba8_try(", tex_src)
        self.assertIn("dm_fast_decode_bc_try(rgba_out, (size_t)w * 4u, src, w, h, kind)", tex_src)
        self.assertIn("dm_fast_rgba8_to_nchw_f16_try(", tex_src)
        self.assertIn("dm_fast_nchw_f16_delta_to_rgba8_try(", tex_src)
        self.assertIn("usleep(1500)", tex_src)
        self.assertIn("burst_pulse", tex_src)
        self.assertIn("pre_ramp_pulse", tex_src)
        self.assertIn("#ifdef NX_GOV_AHC_QUALITY_BOOST", tex_src)
        self.assertIn("dm_gov_quality_boost()", tex_src)

        # 4. dm/pgo/host.provenance.json schema, SHA-256 integrity, chain, and freshness check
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
        self.assertEqual(prov["profile_sha256"], actual_sha, "host.profdata SHA-256 mismatch vs host.provenance.json")
        trained_dt = datetime.date.fromisoformat(prov["trained"])
        self.assertGreaterEqual(trained_dt, datetime.date(2026, 12, 1), "host.provenance.json trained date is stale")

    def test_python_bc_and_fp16_exact_models(self) -> None:
        # 1. Exact 0-LSB model check of BC1 (4-color & 3-color+alpha), BC2, BC3 across 300 random + corner blocks
        rng = random.Random(6004)
        for kind in (1, 2, 3):
            bpb = 8 if kind == 1 else 16
            nblocks = 307  # non-multiple of 16 to exercise tail
            raw = bytearray(rng.getrandbits(8) for _ in range(nblocks * bpb))
            # Force BC1 c0<=c1 and BC3 a0<=a1 corner blocks
            for b in range(16):
                off = b * bpb + (0 if kind == 1 else 8)
                if b < 4:
                    raw[off : off + 4] = b"\x00\x00\x00\x00"
                elif b < 8:
                    raw[off : off + 4] = b"\xff\xff\xff\xff"
                elif b < 12:
                    raw[off : off + 4] = b"\x11\x22\x33\x44"
                else:
                    raw[off : off + 4] = b"\xee\xdd\x11\x00"
                if kind == 3:
                    raw[b * bpb + 0] = 50 if (b & 1) else 200
                    raw[b * bpb + 1] = 200 if (b & 1) else 50
            src = bytes(raw)
            ref = b"".join(_py_decode_bc_block_ref(kind, src[b * bpb : (b + 1) * bpb]) for b in range(nblocks))
            got = _py_ssve_bc_model(kind, src, nblocks)
            self.assertEqual(got, ref, f"BC{kind} SSVE model diverged from scalar reference")

        # 2. Exact FP16 constant & <= 1 ULP pack check across all 256 u8 levels
        inv255_h = struct.unpack("<e", struct.pack("<H", 0x1C04))[0]
        self.assertEqual(struct.unpack("<H", struct.pack("<e", 1.0 / 255.0))[0], 0x1C04)
        self.assertEqual(struct.unpack("<H", struct.pack("<e", 255.0))[0], 0x5BF8)
        self.assertEqual(struct.unpack("<H", struct.pack("<e", 0.004))[0], 0x1C19)
        self.assertEqual(struct.unpack("<H", struct.pack("<e", 65504.0))[0], 0x7BFF)
        for u in range(256):
            h_ssve = struct.unpack("<H", struct.pack("<e", float(u) * inv255_h))[0]
            h_f32 = struct.unpack("<H", struct.pack("<e", u * (1.0 / 255.0)))[0]
            self.assertLessEqual(abs(h_ssve - h_f32), 1, f"u={u} exceeded 1 ULP FP16")


@unittest.skipUnless(
    sys.platform == "darwin" and platform.machine() == "arm64",
    "Native SME2 / Apple Silicon execution requires Darwin arm64",
)
class TestW60Sme2BcDecodeAndPgoDarwin(unittest.TestCase):
    def test_darwin_arm64_sme2_bc_fp16_d8_d15_and_cpu_scan(self) -> None:
        with tempfile.TemporaryDirectory(prefix="w60_sme2_") as td:
            tdir = Path(td)
            src = tdir / "t_w60_sme2.c"
            exe = tdir / "t_w60_sme2"
            src.write_text(C_W60_SME2_HARNESS, encoding="utf-8", newline="\n")
            cc = subprocess.run(
                [
                    "clang",
                    "-std=c11",
                    "-O2",
                    "-g",
                    "-Wall",
                    "-Wextra",
                    "-Werror",
                    "-I",
                    str(NVN_DIR),
                    "-I",
                    str(HOST_DIR),
                    "-o",
                    str(exe),
                    str(src),
                    str(NVN_DIR / "dm_copy.c"),
                    str(NVN_DIR / "dm_copy_ssve.S"),
                    "-lm",
                    "-lpthread",
                ],
                capture_output=True,
                text=True,
            )
            self.assertEqual(cc.returncode, 0, cc.stdout + cc.stderr)
            run = subprocess.run([str(exe)], capture_output=True, text=True)
            self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
            for tok in ("BC_DECODE_0LSB_OK", "TEX_ANE_FP16_SSVE_OK", "W60_SME2_ALL_OK"):
                self.assertIn(tok, run.stdout, run.stdout + run.stderr)
            if "SME2_AVAILABLE=1" in run.stdout:
                self.assertIn("D8_D15_W60_OK", run.stdout, run.stdout + run.stderr)

            # cpu_scan.py --cpu apple-m3 must report 0 unguarded instructions and list all 3 new W60 symbols
            rs = subprocess.run(
                [sys.executable, str(REPO / "dm" / "ios" / "tools" / "cpu_scan.py"), "--cpu", "apple-m3", str(exe)],
                cwd=REPO,
                capture_output=True,
                text=True,
            )
            self.assertEqual(rs.returncode, 0, rs.stdout + rs.stderr)
            for sym in (
                "dm_ssve_decode_bc_blocks",
                "dm_ssve_rgba8_to_nchw_f16",
                "dm_ssve_nchw_f16_delta_to_rgba8",
            ):
                self.assertIn(sym, rs.stdout)

    def test_darwin_arm64_standalone_tex_ane_weak_and_yield(self) -> None:
        with tempfile.TemporaryDirectory(prefix="w60_tex_standalone_") as td:
            tdir = Path(td)
            src = tdir / "t_w60_tex_standalone.m"
            exe = tdir / "t_w60_tex_standalone"
            src.write_text(STANDALONE_TEX_ANE_HARNESS_M, encoding="utf-8", newline="\n")
            cc = subprocess.run(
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
                    str(src),
                    "-framework",
                    "Foundation",
                    "-framework",
                    "Metal",
                    "-o",
                    str(exe),
                ],
                capture_output=True,
                text=True,
            )
            self.assertEqual(cc.returncode, 0, cc.stdout + cc.stderr)
            run = subprocess.run([str(exe)], capture_output=True, text=True)
            self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
            self.assertIn("W60_TEX_ANE_STANDALONE_OK", run.stdout)


if __name__ == "__main__":
    unittest.main()
