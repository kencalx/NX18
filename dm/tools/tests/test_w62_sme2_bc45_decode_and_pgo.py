#!/usr/bin/env python3
"""Wave 62 Track 4 (W62-4): FEAT_SME2 Streaming-SVE + Wide-NEON BC4 (UNORM/SNORM) &
BC5 (UNORM/SNORM) Block Texture Decode, nvn_tex_ane.inc Wiring, and cpu_scan.py Guard
Registration.

Cross-platform static & exhaustive mathematical tests run on Windows, Linux, and macOS.
Darwin ARM64 native tests compile & execute C/ObjC harnesses against real
dm_copy.c + dm_copy_ssve.S + nvn_tex_ane.inc + cpu_scan.py on Apple Silicon.
"""

from __future__ import annotations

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
CPU_SCAN_PY = REPO / "dm" / "ios" / "tools" / "cpu_scan.py"

OWNED_FILES = [
    NVN_DIR / "dm_copy.h",
    NVN_DIR / "dm_copy.c",
    NVN_DIR / "dm_copy_ssve.S",
    NVN_DIR / "nvn_tex_ane.inc",
    CPU_SCAN_PY,
    Path(__file__).resolve(),
]

C_W62_BC45_HARNESS = r'''
#include <assert.h>
#include <math.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "dm_copy.h"

static uint64_t xs64(uint64_t *s) {
    uint64_t x = *s;
    x ^= x << 13; x ^= x >> 7; x ^= x << 17;
    return *s = x;
}

static inline uint8_t ref_snorm_to_u8(int s) {
    return (uint8_t)(((s + 127) * 255 + 127) / 254);
}

static void ref_decode_chan(const uint8_t *ch, int is_snorm, uint8_t out16[16]) {
    uint8_t pal[8];
    if (!is_snorm) {
        int e0 = (int)ch[0], e1 = (int)ch[1];
        pal[0] = (uint8_t)e0;
        pal[1] = (uint8_t)e1;
        if (e0 > e1) {
            for (int k = 1; k <= 6; k++) {
                pal[1 + k] = (uint8_t)(((7 - k) * e0 + k * e1 + 3) / 7);
            }
        } else {
            for (int k = 1; k <= 4; k++) {
                pal[1 + k] = (uint8_t)(((5 - k) * e0 + k * e1 + 2) / 5);
            }
            pal[6] = 0u;
            pal[7] = 255u;
        }
    } else {
        int e0 = (int)(int8_t)ch[0];
        int e1 = (int)(int8_t)ch[1];
        if (e0 == -128) e0 = -127;
        if (e1 == -128) e1 = -127;
        int s[8];
        s[0] = e0;
        s[1] = e1;
        if (e0 > e1) {
            for (int k = 1; k <= 6; k++) {
                int num = (7 - k) * e0 + k * e1;
                s[1 + k] = (num >= 0) ? ((num + 3) / 7) : ((num - 3) / 7);
            }
        } else {
            for (int k = 1; k <= 4; k++) {
                int num = (5 - k) * e0 + k * e1;
                s[1 + k] = (num >= 0) ? ((num + 2) / 5) : ((num - 2) / 5);
            }
            s[6] = -127;
            s[7] = 127;
        }
        for (int i = 0; i < 8; i++) pal[i] = ref_snorm_to_u8(s[i]);
    }
    uint64_t bits = 0;
    for (int i = 0; i < 6; i++) bits |= ((uint64_t)ch[2 + i]) << (i * 8);
    for (int i = 0; i < 16; i++) out16[i] = pal[(bits >> (i * 3)) & 7u];
}

static void ref_decode_bc45_block(int bc_type, const uint8_t *blk, uint8_t out64[64]) {
    int is_snorm = (bc_type == DM_BC4_SNORM || bc_type == DM_BC5_SNORM);
    int is_bc5 = (bc_type == DM_BC5_UNORM || bc_type == DM_BC5_SNORM);
    uint8_t r16[16], g16[16];
    ref_decode_chan(blk, is_snorm, r16);
    if (is_bc5) ref_decode_chan(blk + 8, is_snorm, g16);
    else memset(g16, 0, sizeof(g16));
    for (int i = 0; i < 16; i++) {
        out64[i * 4 + 0] = r16[i];
        out64[i * 4 + 1] = g16[i];
        out64[i * 4 + 2] = 0u;
        out64[i * 4 + 3] = 255u;
    }
}

static void ref_decode_bc45_image(int bc_type, const uint8_t *src, uint32_t w, uint32_t h,
                                  uint8_t *dst, size_t stride) {
    uint32_t bw = (w + 3u) >> 2, bh = (h + 3u) >> 2;
    size_t bpb = (bc_type >= DM_BC5_UNORM) ? 16u : 8u;
    for (uint32_t by = 0; by < bh; by++) {
        for (uint32_t bx = 0; bx < bw; bx++) {
            uint8_t blk64[64];
            ref_decode_bc45_block(bc_type, src + ((size_t)by * bw + bx) * bpb, blk64);
            for (uint32_t ty = 0; ty < 4u && by * 4u + ty < h; ty++) {
                uint8_t *row = dst + (size_t)(by * 4u + ty) * stride + (size_t)(bx * 4u) * 4u;
                for (uint32_t tx = 0; tx < 4u && bx * 4u + tx < w; tx++) {
                    memcpy(row + tx * 4u, blk64 + (ty * 4u + tx) * 4u, 4u);
                }
            }
        }
    }
}

__attribute__((noinline))
static double check_d8_d15_w62(uint8_t *blk_out, const uint8_t *bc_src, int run_sme) {
    double a = 1.25, b = 2.5, c = 3.75, e = 4.125, f = 5.375, g = 6.625, h = 7.875, k = 9.5;
    for (int i = 0; i < 4; i++) {
        if (run_sme) {
            dm_ssve_decode_bc45_blocks(blk_out, bc_src, 35u, DM_BC4_UNORM);
            dm_ssve_decode_bc45_blocks(blk_out, bc_src, 35u, DM_BC4_SNORM);
            dm_ssve_decode_bc45_blocks(blk_out, bc_src, 35u, DM_BC5_UNORM);
            dm_ssve_decode_bc45_blocks(blk_out, bc_src, 35u, DM_BC5_SNORM);
        }
        a += 0.25; b *= 1.0005; c -= 0.125; e += b; f *= 0.9995; g += a; h -= c; k += e;
    }
    return a + b + c + e + f + g + h + k;
}

typedef struct {
    const uint8_t *bc;
    uint32_t w, h;
    int bc_type;
    const uint8_t *ref;
} bc45_worker_ctx_t;

static void *bc45_pool_worker(void *arg) {
    bc45_worker_ctx_t *ctx = (bc45_worker_ctx_t *)arg;
    size_t stride = (size_t)ctx->w * 4u + 12u;
    uint8_t *out = (uint8_t *)malloc(stride * ctx->h);
    assert(out != NULL);
    for (int it = 0; it < 16; it++) {
        memset(out, 0x33, stride * ctx->h);
        assert(dm_fast_decode_bc45_try(out, stride, ctx->bc, ctx->w, ctx->h, ctx->bc_type) == 1);
        assert(memcmp(out, ctx->ref, stride * ctx->h) == 0);
    }
    free(out);
    return NULL;
}

int main(void) {
    int has_sme2 = dm_sme2_available();
    printf("SME2_AVAILABLE=%d\n", has_sme2);
    uint64_t rng = 0x6204bc4556789abfull;

    // Invalid arg guard checks
    uint8_t dummy[64];
    assert(dm_fast_decode_bc45_try(NULL, 16, dummy, 4, 4, DM_BC4_UNORM) == 0);
    assert(dm_fast_decode_bc45_try(dummy, 16, NULL, 4, 4, DM_BC4_UNORM) == 0);
    assert(dm_fast_decode_bc45_try(dummy, 16, dummy, 0, 4, DM_BC4_UNORM) == 0);
    assert(dm_fast_decode_bc45_try(dummy, 12, dummy, 4, 4, DM_BC4_UNORM) == 0);
    assert(dm_fast_decode_bc45_try(dummy, 16, dummy, 4, 4, 3) == 0);
    assert(dm_fast_decode_bc45_try(dummy, 16, dummy, 4, 4, 8) == 0);

    // 1. Exhaustive corner & random 0-LSB verification across all 4 formats
    const size_t NBLK = 4096u;
    void *src_p = NULL, *got_p = NULL, *ref_p = NULL;
    assert(posix_memalign(&src_p, 16384u, NBLK * 16u + 64u) == 0);
    assert(posix_memalign(&got_p, 16384u, NBLK * 64u + 64u) == 0);
    assert(posix_memalign(&ref_p, 16384u, NBLK * 64u + 64u) == 0);
    uint8_t *src = (uint8_t *)src_p, *got = (uint8_t *)got_p, *ref = (uint8_t *)ref_p;

    const uint8_t corners[][2] = {
        {0x00, 0x00}, {0xFF, 0xFF}, {0x00, 0xFF}, {0xFF, 0x00},
        {0x80, 0x80}, {0x80, 0x81}, {0x81, 0x80}, {0x80, 0x7F}, {0x7F, 0x80},
        {0x80, 0x00}, {0x00, 0x80}, {0x7F, 0x00}, {0x00, 0x7F},
        {0xFE, 0x01}, {0x01, 0xFE}, {0x7E, 0x82}, {0x82, 0x7E},
        {0x0A, 0xF0}, {0xF0, 0x0A}, {0x40, 0x40}, {0xC0, 0x40}, {0x40, 0xC0},
    };
    const size_t n_corners = sizeof(corners) / sizeof(corners[0]);

    for (int bc_type = DM_BC4_UNORM; bc_type <= DM_BC5_SNORM; bc_type++) {
        size_t bpb = (bc_type >= DM_BC5_UNORM) ? 16u : 8u;
        for (size_t i = 0; i < NBLK * bpb; i++) src[i] = (uint8_t)xs64(&rng);

        // Force all endpoint corners and sweep all 16 3-bit indices (0..7) at every pixel slot
        for (size_t b = 0; b < n_corners * 2u; b++) {
            uint8_t *blk = src + b * bpb;
            size_t ci = b % n_corners;
            blk[0] = corners[ci][0];
            blk[1] = corners[ci][1];
            uint64_t idx_bits = 0;
            for (int p = 0; p < 16; p++) {
                uint64_t sel = (uint64_t)((p + (int)b) & 7);
                idx_bits |= (sel << (p * 3));
            }
            for (int j = 0; j < 6; j++) blk[2 + j] = (uint8_t)((idx_bits >> (j * 8)) & 0xFFu);
            if (bpb == 16u) {
                size_t ci2 = (ci + 7u) % n_corners;
                blk[8] = corners[ci2][0];
                blk[9] = corners[ci2][1];
                uint64_t gbits = 0;
                for (int p = 0; p < 16; p++) {
                    uint64_t sel = (uint64_t)((7 - ((p + (int)b) & 7)) & 7);
                    gbits |= (sel << (p * 3));
                }
                for (int j = 0; j < 6; j++) blk[10 + j] = (uint8_t)((gbits >> (j * 8)) & 0xFFu);
            }
        }

        // Verify SNORM -128 == -127 clamp explicitly on block 5 (0x80, 0x81) vs (0x81, 0x81)
        if (bc_type == DM_BC4_SNORM) {
            uint8_t b_m128[8] = {0x80, 0x7F, 0x88, 0xC6, 0xFA, 0x88, 0xC6, 0xFA};
            uint8_t b_m127[8] = {0x81, 0x7F, 0x88, 0xC6, 0xFA, 0x88, 0xC6, 0xFA};
            uint8_t o1[64], o2[64];
            dm_fast_decode_bc45(o1, 16u, b_m128, 4u, 4u, DM_BC4_SNORM);
            dm_fast_decode_bc45(o2, 16u, b_m127, 4u, 4u, DM_BC4_SNORM);
            assert(memcmp(o1, o2, 64u) == 0);
            // SNORM 0 -> 128, -127 -> 0, +127 -> 255
            uint8_t b_zero[8] = {0x00, 0x00, 0, 0, 0, 0, 0, 0};
            dm_fast_decode_bc45(o1, 16u, b_zero, 4u, 4u, DM_BC4_SNORM);
            assert(o1[0] == 128u && o1[1] == 0u && o1[2] == 0u && o1[3] == 255u);
            uint8_t b_ext[8] = {0x80, 0x7F, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00};
            b_ext[2] = (uint8_t)(0u | (1u << 3) | (6u << 6)); // px0=0(-127), px1=1(+127), px2=6(-127)
            b_ext[3] = (uint8_t)((6u >> 2) | (7u << 1));       // px3=7(+127)
            dm_fast_decode_bc45(o1, 16u, b_ext, 4u, 4u, DM_BC4_SNORM);
            assert(o1[0] == 0u && o1[4] == 255u && o1[8] == 0u && o1[12] == 255u);
        }

        for (size_t b = 0; b < NBLK; b++) {
            ref_decode_bc45_block(bc_type, src + b * bpb, ref + b * 64u);
        }

        if (has_sme2) {
            const size_t counts[] = {1u, 2u, 3u, 7u, 15u, 16u, 17u, 31u, 32u, 33u, 64u, 2049u, NBLK};
            for (size_t ci = 0; ci < sizeof(counts) / sizeof(counts[0]); ci++) {
                size_t cnt = counts[ci];
                memset(got, 0xA5, cnt * 64u + 64u);
                dm_ssve_decode_bc45_blocks(got, src, cnt, bc_type);
                assert(memcmp(got, ref, cnt * 64u) == 0);
                for (size_t s = 0; s < 64u; s++) assert(got[cnt * 64u + s] == 0xA5);
            }
        }

        // Image-level dm_fast_decode_bc45 across non-multiple-of-4 dims & non-tight strides (SME2 + NEON fallback)
        const struct { uint32_t w, h; size_t extra_stride; } dims[] = {
            {1, 1, 0}, {3, 5, 4}, {4, 4, 0}, {13, 7, 12},
            {64, 64, 0}, {65, 33, 20}, {128, 96, 32}, {256, 256, 0},
        };
        for (size_t di = 0; di < sizeof(dims) / sizeof(dims[0]); di++) {
            uint32_t w = dims[di].w, h = dims[di].h;
            size_t stride = (size_t)w * 4u + dims[di].extra_stride;
            uint8_t *img_got = (uint8_t *)malloc(stride * h + 64u);
            uint8_t *img_ref = (uint8_t *)malloc(stride * h + 64u);
            assert(img_got && img_ref);
            memset(img_got, 0x5C, stride * h + 64u);
            memset(img_ref, 0x5C, stride * h + 64u);
            ref_decode_bc45_image(bc_type, src, w, h, img_ref, stride);
            assert(dm_fast_decode_bc45_try(img_got, stride, src, w, h, bc_type) == 1);
            assert(memcmp(img_got, img_ref, stride * h + 64u) == 0);
            // Force NEON fallback path by holding both SME2 cluster slots
            int h1 = dm_sme2_try_enter(), h2 = dm_sme2_try_enter();
            memset(img_got, 0x5C, stride * h + 64u);
            dm_fast_decode_bc45(img_got, stride, src, w, h, bc_type);
            if (h2) dm_sme2_leave();
            if (h1) dm_sme2_leave();
            assert(memcmp(img_got, img_ref, stride * h + 64u) == 0);
            free(img_got);
            free(img_ref);
        }

        // Multi-threaded staging pool stress on non-power-of-2 grid (65x33 -> 17x9 = 153 blocks >= 64)
        {
            const uint32_t tw = 65u, th = 33u;
            size_t tstride = (size_t)tw * 4u + 12u;
            uint8_t *tref = (uint8_t *)malloc(tstride * th);
            assert(tref != NULL);
            memset(tref, 0x33, tstride * th);
            ref_decode_bc45_image(bc_type, src, tw, th, tref, tstride);
            bc45_worker_ctx_t ctx = { src, tw, th, bc_type, tref };
            pthread_t ths[4];
            for (int t = 0; t < 4; t++) assert(pthread_create(&ths[t], NULL, bc45_pool_worker, &ctx) == 0);
            for (int t = 0; t < 4; t++) assert(pthread_join(ths[t], NULL) == 0);
            free(tref);
        }
    }

    if (has_sme2) {
        double r0 = check_d8_d15_w62(got, src, 0);
        double r1 = check_d8_d15_w62(got, src, 1);
        assert(fabs(r0 - r1) < 1e-12);
        printf("D8_D15_W62_OK\n");
    }

    free(src_p);
    free(got_p);
    free(ref_p);
    printf("BC45_DECODE_0LSB_OK\n");
    return 0;
}
'''

STANDALONE_W62_TEX_ANE_M = r'''
#define TEX_ANE_STANDALONE 1
#define NX_DM_GOV_STRONG 1
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <assert.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include "dm_gov.h"
#ifdef LINK_DM_COPY
#include "dm_copy.h"
#endif
#include "nvn_tex_ane.inc"

int main(void) { @autoreleasepool {
    // 1. Format classifier mapping & TexAneRestoreNet sRGB-only eligibility preserved
    assert(tex_ane_bc45_kind(MTLPixelFormatBC4_RUnorm) == DM_BC4_UNORM);
    assert(tex_ane_bc45_kind(MTLPixelFormatBC4_RSnorm) == DM_BC4_SNORM);
    assert(tex_ane_bc45_kind(MTLPixelFormatBC5_RGUnorm) == DM_BC5_UNORM);
    assert(tex_ane_bc45_kind(MTLPixelFormatBC5_RGSnorm) == DM_BC5_SNORM);
    assert(tex_ane_bc45_kind(MTLPixelFormatBC1_RGBA_sRGB) == 0);
    assert(tex_ane_eligible_desc(MTLTextureType2D, MTLPixelFormatBC4_RUnorm, 256, 256, 1, 1, 1, 0) == 0);
    assert(tex_ane_eligible_desc(MTLTextureType2D, MTLPixelFormatBC5_RGUnorm, 256, 256, 1, 1, 1, 0) == 0);

    // 2. Weak fallback vs strong link check
#ifndef LINK_DM_COPY
    assert(dm_fast_decode_bc45_try(NULL, 0, NULL, 0, 0, DM_BC4_UNORM) == 0);
#endif

    // 3. End-to-end tex_ane_decode_bc dispatch for all 4 BC4/BC5 kinds
    uint8_t blk16[16] = {
        0x80, 0x7F, 0x88, 0xC6, 0xFA, 0x24, 0x92, 0x49,
        0xF0, 0x10, 0x10, 0x32, 0x54, 0x76, 0x98, 0xBA
    };
    uint8_t out_a[64], out_b[64];
    for (int kind = DM_BC4_UNORM; kind <= DM_BC5_SNORM; kind++) {
        memset(out_a, 0xAA, sizeof(out_a));
        memset(out_b, 0xBB, sizeof(out_b));
        tex_ane_decode_bc(kind, blk16, 4u, 4u, out_a);
        tex_ane_decode_bc45_scalar(kind, blk16, 4u, 4u, out_b);
        assert(memcmp(out_a, out_b, 64u) == 0);
    }
    printf("W62_TEX_ANE_BC45_OK\n");
    return 0;
}}
'''


def _py_bc45_chan_spec(ch: bytes, is_snorm: bool) -> list[int]:
    if not is_snorm:
        e0, e1 = ch[0], ch[1]
        pal = [e0, e1, 0, 0, 0, 0, 0, 0]
        if e0 > e1:
            for k in range(1, 7):
                pal[1 + k] = ((7 - k) * e0 + k * e1 + 3) // 7
        else:
            for k in range(1, 5):
                pal[1 + k] = ((5 - k) * e0 + k * e1 + 2) // 5
            pal[6] = 0
            pal[7] = 255
    else:
        e0 = ch[0] - 256 if ch[0] >= 128 else ch[0]
        e1 = ch[1] - 256 if ch[1] >= 128 else ch[1]
        if e0 == -128:
            e0 = -127
        if e1 == -128:
            e1 = -127
        s = [e0, e1, 0, 0, 0, 0, 0, 0]
        if e0 > e1:
            for k in range(1, 7):
                num = (7 - k) * e0 + k * e1
                s[1 + k] = (num + 3) // 7 if num >= 0 else -((-num + 3) // 7)
        else:
            for k in range(1, 5):
                num = (5 - k) * e0 + k * e1
                s[1 + k] = (num + 2) // 5 if num >= 0 else -((-num + 2) // 5)
            s[6] = -127
            s[7] = 127
        pal = [((v + 127) * 255 + 127) // 254 for v in s]
    bits = int.from_bytes(ch[2:8], "little")
    return [pal[(bits >> (i * 3)) & 7] for i in range(16)]


def _py_decode_bc45_block_ref(bc_type: int, blk: bytes) -> bytes:
    is_snorm = (bc_type & 1) != 0
    is_bc5 = bc_type >= 6
    r16 = _py_bc45_chan_spec(blk[0:8], is_snorm)
    g16 = _py_bc45_chan_spec(blk[8:16], is_snorm) if is_bc5 else [0] * 16
    out = bytearray(64)
    for i in range(16):
        out[i * 4 + 0] = r16[i]
        out[i * 4 + 1] = g16[i]
        out[i * 4 + 2] = 0
        out[i * 4 + 3] = 255
    return bytes(out)


def _py_ssve_bc45_model(bc_type: int, src: bytes, nblocks: int) -> bytes:
    """Bit-exact model of _dm_ssve_decode_bc45_blocks (16-lane SoA + SVE2 2-reg TBL + transpose)."""
    is_snorm = (bc_type & 1) != 0
    is_bc5 = bc_type >= 6
    bpb = 16 if is_bc5 else 8
    out = bytearray()
    for base in range(0, nblocks, 16):
        cnt = min(16, nblocks - base)
        z0, z1, z2, z3 = [0] * 16, [0] * 16, [0] * 16, [0] * 16
        for k in range(cnt):
            blk = src[(base + k) * bpb : (base + k + 1) * bpb]
            if not is_bc5:
                z0[k], z1[k] = struct.unpack_from("<II", blk, 0)
            else:
                z0[k], z1[k], z2[k], z3[k] = struct.unpack_from("<IIII", blk, 0)

        def build_tbl(w0: list[int]) -> bytes:
            tbl = bytearray(128)
            for k in range(16):
                e0 = w0[k] & 0xFF
                e1 = (w0[k] >> 8) & 0xFF
                if is_snorm:
                    e0 = max(e0 ^ 0x80, 1)
                    e1 = max(e1 ^ 0x80, 1)
                gt = e0 > e1
                p = [e0, e1, 0, 0, 0, 0, 0, 0]
                if gt:
                    p[2] = ((6 * e0 + 1 * e1 + 3) * 9363) >> 16
                    p[3] = ((5 * e0 + 2 * e1 + 3) * 9363) >> 16
                    p[4] = ((4 * e0 + 3 * e1 + 3) * 9363) >> 16
                    p[5] = ((3 * e0 + 4 * e1 + 3) * 9363) >> 16
                    p[6] = ((2 * e0 + 5 * e1 + 3) * 9363) >> 16
                    p[7] = ((1 * e0 + 6 * e1 + 3) * 9363) >> 16
                else:
                    p[2] = ((4 * e0 + 1 * e1 + 2) * 13108) >> 16
                    p[3] = ((3 * e0 + 2 * e1 + 2) * 13108) >> 16
                    p[4] = ((2 * e0 + 3 * e1 + 2) * 13108) >> 16
                    p[5] = ((1 * e0 + 4 * e1 + 2) * 13108) >> 16
                    p[6] = 1 if is_snorm else 0
                    p[7] = 255
                if is_snorm:
                    p = [((v - 1) + (v >> 7)) & 0xFF for v in p]
                tbl[k * 8 : k * 8 + 8] = bytes(p)
            return bytes(tbl)

        def expand_chan(w0: list[int], w1: list[int], tbl: bytes) -> list[list[int]]:
            res = [[0] * 16 for _ in range(16)]
            ab = [(v >> 16) & 0xFFFF for v in w0]
            for p in range(5):
                for k in range(16):
                    res[p][k] = tbl[k * 8 + (ab[k] & 7)]
                    ab[k] >>= 3
            ab = [((w0[k] >> 31) | ((w1[k] << 1) & 0xFFFFFFFF)) for k in range(16)]
            for p in range(5, 15):
                for k in range(16):
                    res[p][k] = tbl[k * 8 + (ab[k] & 7)]
                    ab[k] >>= 3
            for k in range(16):
                res[15][k] = tbl[k * 8 + ((w1[k] >> 29) & 7)]
            return res

        r_px = expand_chan(z0, z1, build_tbl(z0))
        g_px = expand_chan(z2, z3, build_tbl(z2)) if is_bc5 else [[0] * 16 for _ in range(16)]
        for k in range(cnt):
            for p in range(16):
                out.extend(struct.pack("<I", r_px[p][k] | (g_px[p][k] << 8) | 0xFF000000))
    return bytes(out)


class TestW62Sme2Bc45Static(unittest.TestCase):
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
        c_files = [str(NVN_DIR / "dm_copy.h"), str(NVN_DIR / "dm_copy.c")]
        dm_lines = ns["declared"](c_files)
        shared = ns["declared_shared"](c_files, dm_lines)
        self.assertEqual(shared, {}, f"Unpadded shared globals in dm_copy: {shared}")

    def test_ssve_assembly_contracts_and_m4_legality(self) -> None:
        asm = (NVN_DIR / "dm_copy_ssve.S").read_text(encoding="utf-8")
        self.assertIn(".arch armv9-a+sme2", asm)
        self.assertNotIn("smstart\n", asm)
        self.assertNotIn("smstop\n", asm)

        idx_bc45 = asm.index("_dm_ssve_decode_bc45_blocks:")
        idx_w61 = asm.index("_dm_ssve_rgba8_to_nchw4_f16_2d:")
        self.assertLess(
            idx_bc45,
            idx_w61,
            "_dm_ssve_decode_bc45_blocks: must sit strictly above W61 symbols for slice compatibility",
        )

        body = asm.split("_dm_ssve_decode_bc45_blocks:", 1)[1].split("_dm_ssve_rgba8_to_nchw4_f16_2d:", 1)[0]
        self.assertIn("stp d8, d9, [sp, #-64]!", body)
        self.assertIn("ldp d8, d9, [sp], #64", body)
        self.assertIn("smstart sm", body)
        self.assertIn("smstop sm", body)
        self.assertIn("ld2w {z0.s, z1.s}", body)
        self.assertIn("ld4w {z0.s, z1.s, z2.s, z3.s}", body)
        self.assertIsNone(re.search(r"^\s+bl(?:r)?\b", body, re.M), "No calls allowed in streaming mode")
        self.assertIn("tbl z7.b, {z10.b, z11.b}, z6.b", asm)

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
                self.assertIn("_dm_ssve_decode_bc45_blocks", syms)
                leaked = [s for s in syms if s.startswith("L")]
                self.assertEqual(leaked, [], f"Internal local labels leaked as symbols: {leaked}")

    def test_api_gating_neon_tex_ane_and_cpu_scan_contracts(self) -> None:
        h_src = (NVN_DIR / "dm_copy.h").read_text(encoding="utf-8")
        c_src = (NVN_DIR / "dm_copy.c").read_text(encoding="utf-8")
        tex_src = (NVN_DIR / "nvn_tex_ane.inc").read_text(encoding="utf-8")
        scan_src = CPU_SCAN_PY.read_text(encoding="utf-8")

        for tok in (
            "DM_BC4_UNORM = 4",
            "DM_BC4_SNORM = 5",
            "DM_BC5_UNORM = 6",
            "DM_BC5_SNORM = 7",
            "dm_ssve_decode_bc45_blocks(",
            "dm_fast_decode_bc45(",
            "dm_fast_decode_bc45_try(",
        ):
            self.assertIn(tok, h_src)

        fn_fast = c_src.split("void dm_fast_decode_bc45(", 1)[1].split("int dm_fast_decode_bc45_try(", 1)[0]
        self.assertIn("nblocks >= 64u && dm_sme2_available()", fn_fast)
        self.assertIn("dm_sme2_try_enter()", fn_fast)
        self.assertIn("dm_ssve_decode_bc45_blocks(", fn_fast)
        self.assertIn("dm_sme2_leave()", fn_fast)
        self.assertIn("dm_neon_decode_bc45(", fn_fast)

        fn_neon = c_src.split("static void dm_neon_decode_bc45(", 1)[1].split("void dm_fast_decode_bc45(", 1)[0]
        self.assertIn("vtbl1_u8(", fn_neon)
        self.assertIn("vst4_u8(", fn_neon)

        self.assertIn("__attribute__((weak)) int dm_fast_decode_bc45_try(", tex_src)
        self.assertIn("tex_ane_bc45_kind(", tex_src)
        self.assertIn("dm_fast_decode_bc45_try(rgba_out, (size_t)w * 4u, src, w, h, kind)", tex_src)
        self.assertIn("'dm_ssve_decode_bc45_blocks'", scan_src)

    def test_exhaustive_bc45_palette_and_ssve_model(self) -> None:
        # Exhaustively verify all 65,536 (e0, e1) pairs for UNORM and SNORM
        for b0 in range(256):
            for b1 in range(256):
                # 0,1,2,3,4,5,6,7 in pixels 0..7
                idx = sum(i << (3 * i) for i in range(8))
                ch = bytes([b0, b1]) + idx.to_bytes(6, "little")
                for is_snorm in (False, True):
                    ref8 = _py_bc45_chan_spec(ch, is_snorm)[:8]
                    u0 = max(b0 ^ 0x80, 1) if is_snorm else b0
                    u1 = max(b1 ^ 0x80, 1) if is_snorm else b1
                    p = [u0, u1, 0, 0, 0, 0, 0, 0]
                    if u0 > u1:
                        for k in range(1, 7):
                            p[1 + k] = (((7 - k) * u0 + k * u1 + 3) * 9363) >> 16
                    else:
                        for k in range(1, 5):
                            p[1 + k] = (((5 - k) * u0 + k * u1 + 2) * 13108) >> 16
                        p[6] = 1 if is_snorm else 0
                        p[7] = 255
                    if is_snorm:
                        p = [(v - 1) + (v >> 7) for v in p]
                    self.assertEqual(p, ref8, f"Mismatch b0={b0} b1={b1} snorm={is_snorm}")

        # Verify 16-lane SSVE model across 307 blocks (non-multiple of 16) for all 4 formats
        rng = random.Random(6204)
        for bc_type in (4, 5, 6, 7):
            bpb = 16 if bc_type >= 6 else 8
            nblocks = 307
            raw = bytearray(rng.getrandbits(8) for _ in range(nblocks * bpb))
            for b in range(16):
                raw[b * bpb + 0] = 0x80 if (b & 1) else 0x7F
                raw[b * bpb + 1] = 0x7F if (b & 2) else 0x80
            src = bytes(raw)
            ref = b"".join(_py_decode_bc45_block_ref(bc_type, src[b * bpb : (b + 1) * bpb]) for b in range(nblocks))
            got = _py_ssve_bc45_model(bc_type, src, nblocks)
            self.assertEqual(got, ref, f"BC45 kind={bc_type} SSVE model diverged from scalar spec")


@unittest.skipUnless(
    sys.platform == "darwin" and platform.machine() == "arm64",
    "Native SME2 / Apple Silicon execution requires Darwin arm64",
)
class TestW62Sme2Bc45Darwin(unittest.TestCase):
    def test_darwin_arm64_bc45_compile_m3_a20_run_and_cpu_scan(self) -> None:
        with tempfile.TemporaryDirectory(prefix="w62_bc45_") as td:
            tdir = Path(td)
            src = tdir / "t_w62_bc45.c"
            src.write_text(C_W62_BC45_HARNESS, encoding="utf-8", newline="\n")

            # 1. Verify compilation with BOTH -mcpu=apple-a20 and -mcpu=apple-m3
            for cpu in ("apple-a20", "apple-m3"):
                o_c = tdir / f"dm_copy_{cpu}.o"
                o_s = tdir / f"dm_copy_ssve_{cpu}.o"
                for in_f, out_f, extra in (
                    (NVN_DIR / "dm_copy.c", o_c, ["-std=c11", "-O2", "-Wall", "-Wextra", "-Werror", "-I", str(NVN_DIR), "-I", str(HOST_DIR)]),
                    (NVN_DIR / "dm_copy_ssve.S", o_s, []),
                ):
                    rc = subprocess.run(
                        ["clang", f"-mcpu={cpu}", "-c", *extra, str(in_f), "-o", str(out_f)],
                        capture_output=True,
                        text=True,
                    )
                    self.assertEqual(rc.returncode, 0, f"clang -mcpu={cpu} failed on {in_f}:\n{rc.stdout}{rc.stderr}")

            # 2. Link & run native apple-m3 binary (exercising SME2 when present + NEON fallback)
            exe = tdir / "t_w62_bc45"
            cc = subprocess.run(
                [
                    "clang",
                    "-mcpu=apple-m3",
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
                    str(tdir / "dm_copy_apple-m3.o"),
                    str(tdir / "dm_copy_ssve_apple-m3.o"),
                    "-lm",
                    "-lpthread",
                ],
                capture_output=True,
                text=True,
            )
            self.assertEqual(cc.returncode, 0, cc.stdout + cc.stderr)
            run = subprocess.run([str(exe)], capture_output=True, text=True)
            self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
            self.assertIn("BC45_DECODE_0LSB_OK", run.stdout, run.stdout + run.stderr)
            if "SME2_AVAILABLE=1" in run.stdout:
                self.assertIn("D8_D15_W62_OK", run.stdout, run.stdout + run.stderr)

            # 3. cpu_scan.py --cpu apple-m3 must report 0 unguarded instructions and list dm_ssve_decode_bc45_blocks
            rs = subprocess.run(
                [sys.executable, str(CPU_SCAN_PY), "--cpu", "apple-m3", str(exe)],
                cwd=REPO,
                capture_output=True,
                text=True,
            )
            self.assertEqual(rs.returncode, 0, rs.stdout + rs.stderr)
            self.assertIn("dm_ssve_decode_bc45_blocks", rs.stdout)
            self.assertIn("none the apple-m3 lacks", rs.stdout)

    def test_darwin_arm64_tex_ane_bc45_standalone_and_linked(self) -> None:
        with tempfile.TemporaryDirectory(prefix="w62_tex_ane_") as td:
            tdir = Path(td)
            src = tdir / "t_w62_tex_ane.m"
            src.write_text(STANDALONE_W62_TEX_ANE_M, encoding="utf-8", newline="\n")

            # Standalone (weak fallback, no dm_copy.c)
            exe_weak = tdir / "t_w62_tex_weak"
            cc1 = subprocess.run(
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
                    str(exe_weak),
                ],
                capture_output=True,
                text=True,
            )
            self.assertEqual(cc1.returncode, 0, cc1.stdout + cc1.stderr)
            r1 = subprocess.run([str(exe_weak)], capture_output=True, text=True)
            self.assertEqual(r1.returncode, 0, r1.stdout + r1.stderr)
            self.assertIn("W62_TEX_ANE_BC45_OK", r1.stdout)

            # Linked with dm_copy.c + dm_copy_ssve.S (strong dm_fast_decode_bc45_try override)
            exe_strong = tdir / "t_w62_tex_strong"
            cc2 = subprocess.run(
                [
                    "clang",
                    "-DLINK_DM_COPY=1",
                    "-fobjc-arc",
                    "-O2",
                    "-Wall",
                    "-Wextra",
                    "-Werror",
                    "-Wno-unused-function",
                    f"-I{NVN_DIR}",
                    f"-I{HOST_DIR}",
                    str(src),
                    str(NVN_DIR / "dm_copy.c"),
                    str(NVN_DIR / "dm_copy_ssve.S"),
                    "-framework",
                    "Foundation",
                    "-framework",
                    "Metal",
                    "-lm",
                    "-lpthread",
                    "-o",
                    str(exe_strong),
                ],
                capture_output=True,
                text=True,
            )
            self.assertEqual(cc2.returncode, 0, cc2.stdout + cc2.stderr)
            r2 = subprocess.run([str(exe_strong)], capture_output=True, text=True)
            self.assertEqual(r2.returncode, 0, r2.stdout + r2.stderr)
            self.assertIn("W62_TEX_ANE_BC45_OK", r2.stdout)


if __name__ == "__main__":
    unittest.main()
