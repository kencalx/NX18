"""Wave 58 Track 4 (W58-4) verification suite:
  1. True zero-copy 256-stride CoreML ANE API (`nvn_ane_eval_f16_strided`) +
     `MLMultiArray` slot cache invalidation (`nvn_ane_clear_cache`) in `nvn_ane.h` / `nvn_ane.m`.
  2. AutoHDR (`nvn_autohdr.inc`): 256-stride zero-copy ANE I/O, `nvn_ane_clear_cache` on buffer
     release, `g_ah_ane_load_q` drain before `g_ah_ane_q`, and `NX_GOV_ANE_CLIENT_AUTOHDR`
     admission gating in `autohdr_power_step_aside` & `autohdr_neural_note_done`.
  3. FrameGen (`nvn_framegen.inc` + `framegen.metal`): 256-stride zero-copy ANE pack/unpack
     (`fg_ane_pack_l1_strided` + `fg_ane_unpack_m1` `ml_out_stride`), `nvn_ane_clear_cache` +
     in-flight retired buffer residency cleanup, `fg_effect_busy` fix, `fg_trim` `drained=(level==3)`
     fix, `fg_keeps_60hz` 30-fps FMV drop (`NX_GOV_PHASE_FMV_VIDEO`), and narrowed
     `MTL4VisibilityOptionDevice` end-barrier in `nx_fg_note_upscale_out_cb`.
  4. NDVE (`nvn_ndve.inc`): `nvn_ane_clear_cache` before releasing ANE I/O buffers and
     `(level == 2 || level == 3 || level == 4)` unload guard (protecting `TRIM_FOOT=5`/`TRIM_LOW=6`).
  5. `tex_ane` (`nvn_tex_ane.inc`): persistent +128 B-padded `acc_rgb` scratch, separable
     `inv_wx[W]`/`inv_wy[H]` (zero `acc_w`, zero `vdivq_f32`), native AArch64 `FEAT_FP16`,
     bit-exact fixed-point BC1/BC2/BC3 decoders (`div3`/`div5`/`div7`), mid-queue & tile-boundary
     `NX_GOV_ANE_CLIENT_TEX` admission re-checks, and `tex_ane_trim_all` `drained=(level==3)` /
     `TRIM_FOOT=5` live-texture protection.
  6. Zero-SFU Host MSL (`present.metal` `auto_hdr_p3` -> `srgb_to_linear_poly`; `cmaa2.metal`
     `aa_mpp_lin_to_srgb` zero-SFU `sqrt(sqrt(...))` FMA minimax polynomial).

Cross-platform static & numerical tests run on Windows, Linux, and macOS.
Darwin arm64 native tests compile & execute CoreML ANE, Metal 4.1, and `FEAT_FP16` harnesses.
"""

from __future__ import annotations

import importlib.util
import math
from pathlib import Path
import re
import struct
import subprocess
import sys
import tempfile
import unittest
from typing import Any

REPO_ROOT = Path(__file__).resolve().parents[3]
NVN_DIR = REPO_ROOT / "dm" / "gfx" / "nvn"
MSL_DIR = REPO_ROOT / "dm" / "gfx" / "msl"
GFX_TOOLS_DIR = REPO_ROOT / "dm" / "gfx" / "tools"
HOST_DIR = REPO_ROOT / "dm" / "host"
HOST_TESTS_DIR = HOST_DIR / "tests"
TOOLS_DIR = REPO_ROOT / "dm" / "tools"

NVN_ANE_H = NVN_DIR / "nvn_ane.h"
NVN_ANE_M = NVN_DIR / "nvn_ane.m"
NVN_AUTOHDR_INC = NVN_DIR / "nvn_autohdr.inc"
NVN_FRAMEGEN_INC = NVN_DIR / "nvn_framegen.inc"
NVN_NDVE_INC = NVN_DIR / "nvn_ndve.inc"
NVN_TEX_ANE_INC = NVN_DIR / "nvn_tex_ane.inc"
PRESENT_METAL = MSL_DIR / "present.metal"
CMAA2_METAL = MSL_DIR / "cmaa2.metal"
FRAMEGEN_METAL = MSL_DIR / "framegen.metal"
TEST_W51_PY = TOOLS_DIR / "tests" / "test_w51_ane_polish.py"
THIS_TEST = Path(__file__).resolve()

OWNED_FILES = (
    NVN_ANE_H,
    NVN_ANE_M,
    NVN_AUTOHDR_INC,
    NVN_FRAMEGEN_INC,
    NVN_NDVE_INC,
    NVN_TEX_ANE_INC,
    PRESENT_METAL,
    CMAA2_METAL,
    FRAMEGEN_METAL,
    TEST_W51_PY,
    THIS_TEST,
)

EXPECTED_DMSH_CHAIN = "6b8c62efd9c9"


def _load_line128() -> Any:
    spec = importlib.util.spec_from_file_location("line128_w58_4", HOST_TESTS_DIR / "line128.py")
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def _extract_fn(src: str, sig_prefix: str) -> str:
    idx = src.find(sig_prefix)
    assert idx >= 0, f"Function not found: {sig_prefix}"
    brace = src.find("{", idx)
    assert brace >= 0, f"Opening brace not found for: {sig_prefix}"
    depth = 0
    for i in range(brace, len(src)):
        c = src[i]
        if c == "{":
            depth += 1
        elif c == "}":
            depth -= 1
            if depth == 0:
                return src[idx : i + 1]
    raise AssertionError(f"Unclosed braces in {sig_prefix}")


def _to_fp16(x: float) -> float:
    return struct.unpack("<e", struct.pack("<e", x))[0]


def _aa_mpp_lin_to_srgb_poly(x: float) -> float:
    c = min(max(x, 0.0), 1.0)
    if c <= 0.0031308:
        return c * 12.92
    v = math.sqrt(math.sqrt(max(c, 0.0031308)))
    hi = v * 6.820656359e-02 - 3.184160292e-01
    hi = hi * v + 6.571883559e-01
    hi = hi * v - 8.529574871e-01
    hi = hi * v + 1.365921021e+00
    hi = hi * v + 1.396041363e-01
    hi = hi * v - 5.954660848e-02
    return min(max(hi, 0.0), 1.0)


def _srgb_exact(x: float) -> float:
    c = min(max(x, 0.0), 1.0)
    if c <= 0.0031308:
        return c * 12.92
    return 1.055 * (c ** (1.0 / 2.4)) - 0.055


ANE_STRIDED_HARNESS_M = r"""
#import <Foundation/Foundation.h>
#import <CoreML/CoreML.h>
#include "nvn_ane.h"
#include "nvn_autohdr_coreai_pkg.h"
#include "nvn_fg_coreai_pkg.h"
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int g_checks = 0, g_fail = 0;
#define CHECK(label, cond) do { \
    g_checks++; \
    if (!(cond)) { g_fail++; fprintf(stderr, "FAIL: %s (line %d)\n", (label), __LINE__); } \
} while (0)

static void *alloc_aligned64(size_t bytes) {
    void *p = NULL;
    if (posix_memalign(&p, 64u, bytes) != 0) return NULL;
    memset(p, 0, bytes);
    return p;
}

static void run_model_strided_test(const char *name,
                                   const char *tag,
                                   const char *hash,
                                   const nvn_ane_file_t *files,
                                   unsigned int nfiles,
                                   uint32_t c_in,
                                   uint32_t c_out) {
    enum { H = 135, W = 240, STRIDE = 256 };
    nvn_ane_model_t *m = nvn_ane_load_mlmodelc(tag, hash, files, nfiles);
    CHECK("model loaded", m != NULL);
    if (!m) return;

    const size_t in_packed_elems = (size_t)c_in * H * W;
    const size_t out_packed_elems = (size_t)c_out * H * W;
    const size_t in_strided_elems = (size_t)c_in * H * STRIDE;
    const size_t out_strided_elems = (size_t)c_out * H * STRIDE;
    const size_t out_strided_bytes = out_strided_elems * sizeof(_Float16);

    _Float16 *in_pk = (_Float16 *)alloc_aligned64(in_packed_elems * sizeof(_Float16));
    _Float16 *out_pk = (_Float16 *)alloc_aligned64(out_packed_elems * sizeof(_Float16));
    _Float16 *in_st = (_Float16 *)alloc_aligned64(in_strided_elems * sizeof(_Float16));
    _Float16 *out_st = (_Float16 *)alloc_aligned64(out_strided_elems * sizeof(_Float16));
    CHECK("buffers allocated", in_pk && out_pk && in_st && out_st);
    if (!in_pk || !out_pk || !in_st || !out_st) {
        free(in_pk); free(out_pk); free(in_st); free(out_st);
        nvn_ane_free(m);
        return;
    }

    // Fill distinct deterministic pattern in active [0..W) and sentinel in padding [W..STRIDE)
    for (uint32_t c = 0; c < c_in; c++) {
        for (uint32_t y = 0; y < H; y++) {
            for (uint32_t x = 0; x < W; x++) {
                float v = 0.05f + 0.85f * (float)((x * 7u + y * 13u + c * 31u) & 255u) / 255.0f;
                _Float16 hv = (_Float16)v;
                in_pk[((size_t)c * H + y) * W + x] = hv;
                in_st[((size_t)c * H + y) * STRIDE + x] = hv;
            }
            for (uint32_t x = W; x < STRIDE; x++) {
                in_st[((size_t)c * H + y) * STRIDE + x] = (_Float16)(-9.0f);
            }
        }
    }

    const int ish_i[4] = {1, (int)c_in, H, W};
    const int osh_i[4] = {1, (int)c_out, H, W};
    const uint32_t ish_u[4] = {1u, c_in, H, W};
    const uint32_t osh_u[4] = {1u, c_out, H, W};

    int ok_pk = nvn_ane_eval_f16(m, in_pk, ish_i, out_pk, osh_i);
    CHECK("packed eval succeeded", ok_pk == 1);

    int was_zc_1 = -1, was_zc_2 = -1;
    int ok_st_1 = nvn_ane_eval_f16_strided(m, in_st, ish_u, STRIDE, out_st, osh_u, STRIDE, out_strided_bytes, &was_zc_1);
    int ok_st_2 = nvn_ane_eval_f16_strided(m, in_st, ish_u, STRIDE, out_st, osh_u, STRIDE, out_strided_bytes, &was_zc_2);
    CHECK("strided eval #1 succeeded", ok_st_1 == 1);
    CHECK("strided eval #2 (cached) succeeded", ok_st_2 == 1);
    CHECK("strided 256-stride achieved true zero-copy", was_zc_1 == 1 && was_zc_2 == 1);

    float max_diff = 0.0f;
    for (uint32_t c = 0; c < c_out; c++) {
        for (uint32_t y = 0; y < H; y++) {
            for (uint32_t x = 0; x < W; x++) {
                float a = (float)out_pk[((size_t)c * H + y) * W + x];
                float b = (float)out_st[((size_t)c * H + y) * STRIDE + x];
                float d = fabsf(a - b);
                if (d > max_diff) max_diff = d;
            }
        }
    }
    printf("%s: zc=(%d,%d) max_abs_diff=%.6f\n", name, was_zc_1, was_zc_2, max_diff);
    CHECK("strided parity vs packed <= 5e-3", max_diff <= 5e-3f);

    // Clear cache, release old buffers, allocate fresh buffers, and re-evaluate safely (ABA test)
    nvn_ane_clear_cache(m);
    free(in_st);
    free(out_st);
    _Float16 *in_st2 = (_Float16 *)alloc_aligned64(in_strided_elems * sizeof(_Float16));
    _Float16 *out_st2 = (_Float16 *)alloc_aligned64(out_strided_elems * sizeof(_Float16));
    CHECK("reallocated buffers allocated", in_st2 && out_st2);
    if (in_st2 && out_st2) {
        for (uint32_t c = 0; c < c_in; c++)
            for (uint32_t y = 0; y < H; y++)
                for (uint32_t x = 0; x < W; x++)
                    in_st2[((size_t)c * H + y) * STRIDE + x] = in_pk[((size_t)c * H + y) * W + x];
        int was_zc_3 = -1;
        int ok_st_3 = nvn_ane_eval_f16_strided(m, in_st2, ish_u, STRIDE, out_st2, osh_u, STRIDE, out_strided_bytes, &was_zc_3);
        CHECK("post-clear_cache eval succeeded", ok_st_3 == 1 && was_zc_3 == 1);
        float max_diff2 = 0.0f;
        for (uint32_t c = 0; c < c_out; c++)
            for (uint32_t y = 0; y < H; y++)
                for (uint32_t x = 0; x < W; x++) {
                    float d = fabsf((float)out_pk[((size_t)c * H + y) * W + x] -
                                    (float)out_st2[((size_t)c * H + y) * STRIDE + x]);
                    if (d > max_diff2) max_diff2 = d;
                }
        CHECK("post-clear_cache parity <= 5e-3", max_diff2 <= 5e-3f);
    }
    free(in_st2);
    free(out_st2);
    free(in_pk);
    free(out_pk);
    nvn_ane_clear_cache(m);
    nvn_ane_free(m);
}

int main(void) { @autoreleasepool {
    if (!nvn_ane_available()) {
        printf("ANE unavailable\n");
        return 0;
    }
    nvn_ane_clear_cache(NULL); // NULL-safety check
    run_model_strided_test("AutoHdrGainNet", "autohdr", AUTOHDR_ANE_PKG_HASH,
                           k_autohdr_ane_files, AUTOHDR_ANE_PKG_FILE_COUNT, 6u, 2u);
    run_model_strided_test("FgAneFlowNet", "fg_flow", FG_ANE_PKG_HASH,
                           k_fg_ane_files, FG_ANE_PKG_FILE_COUNT, 6u, 3u);
    printf("W58_ANE_STRIDED checks=%d failed=%d %s\n", g_checks, g_fail, g_fail == 0 ? "PASS" : "FAIL");
    return g_fail == 0 ? 0 : 1;
}}
"""


FRAMEGEN_MSL_PARITY_HARNESS_M = r"""
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef struct {
    uint32_t w0, h0, iw, ih, cw, ch, dox, doy, dep_w, dep_h, rev, has_prev_m2;
    uint32_t ml_in_stride, ml_out_stride, w1, h1;
    float pyr_u0, pyr_v0, pyr_du, pyr_dv, pyr_umin, pyr_vmin, pyr_umax, pyr_vmax;
} fg_me_params_t;
_Static_assert(sizeof(fg_me_params_t) == 96, "fg_me_params_t size mismatch");

static int g_checks = 0, g_fail = 0;
#define CHECK(label, cond) do { \
    g_checks++; \
    if (!(cond)) { g_fail++; fprintf(stderr, "FAIL: %s (line %d)\n", (label), __LINE__); } \
} while (0)

int main(int argc, char **argv) { @autoreleasepool {
    if (argc < 2) { fprintf(stderr, "usage: %s <framegen.metallib>\n", argv[0]); return 2; }
    id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
    CHECK("metal device", dev != nil);
    if (!dev) return 1;
    NSError *err = nil;
    id<MTLLibrary> lib = [dev newLibraryWithURL:[NSURL fileURLWithPath:[NSString stringWithUTF8String:argv[1]]] error:&err];
    CHECK("metallib loaded", lib != nil);
    if (!lib) { fprintf(stderr, "lib err: %s\n", err.localizedDescription.UTF8String); return 1; }

    id<MTLFunction> f_pk = [lib newFunctionWithName:@"fg_ane_pack_l1"];
    id<MTLFunction> f_st = [lib newFunctionWithName:@"fg_ane_pack_l1_strided"];
    id<MTLFunction> f_un = [lib newFunctionWithName:@"fg_ane_unpack_m1"];
    CHECK("all 3 kernels found", f_pk && f_st && f_un);
    id<MTLComputePipelineState> p_pk = [dev newComputePipelineStateWithFunction:f_pk error:&err];
    id<MTLComputePipelineState> p_st = [dev newComputePipelineStateWithFunction:f_st error:&err];
    id<MTLComputePipelineState> p_un = [dev newComputePipelineStateWithFunction:f_un error:&err];
    CHECK("all 3 PSOs created", p_pk && p_st && p_un);
    if (!p_pk || !p_st || !p_un) return 1;

    enum { AW = 240, AH = 135, STRIDE = 256, W1 = 240, H1 = 135 };
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRG16Float width:W1 height:H1 mipmapped:NO];
    td.storageMode = MTLStorageModeShared;
    td.usage = MTLTextureUsageShaderRead;
    id<MTLTexture> l1_prev = [dev newTextureWithDescriptor:td];
    id<MTLTexture> l1_curr = [dev newTextureWithDescriptor:td];
    _Float16 *img = (_Float16 *)calloc((size_t)W1 * H1 * 2u, sizeof(_Float16));
    for (int y = 0; y < H1; y++)
        for (int x = 0; x < W1; x++) {
            img[(y * W1 + x) * 2 + 0] = (_Float16)((float)((x * 5 + y * 3) & 255) / 255.0f);
            img[(y * W1 + x) * 2 + 1] = (_Float16)((float)((x * 11 + y * 7) & 255) / 255.0f);
        }
    [l1_prev replaceRegion:MTLRegionMake2D(0, 0, W1, H1) mipmapLevel:0 withBytes:img bytesPerRow:W1 * 4];
    for (int i = 0; i < W1 * H1 * 2; i++) img[i] = (_Float16)((float)img[i] * 0.7f + 0.15f);
    [l1_curr replaceRegion:MTLRegionMake2D(0, 0, W1, H1) mipmapLevel:0 withBytes:img bytesPerRow:W1 * 4];
    free(img);

    MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new];
    sd.minFilter = MTLSamplerMinMagFilterLinear;
    sd.magFilter = MTLSamplerMinMagFilterLinear;
    sd.sAddressMode = MTLSamplerAddressModeClampToEdge;
    sd.tAddressMode = MTLSamplerAddressModeClampToEdge;
    id<MTLSamplerState> samp = [dev newSamplerStateWithDescriptor:sd];

    id<MTLBuffer> b_in_pk = [dev newBufferWithLength:6u * AH * AW * 2u options:MTLResourceStorageModeShared];
    id<MTLBuffer> b_in_st = [dev newBufferWithLength:6u * AH * STRIDE * 2u options:MTLResourceStorageModeShared];
    id<MTLBuffer> b_out_pk = [dev newBufferWithLength:3u * AH * AW * 2u options:MTLResourceStorageModeShared];
    id<MTLBuffer> b_out_st = [dev newBufferWithLength:3u * AH * STRIDE * 2u options:MTLResourceStorageModeShared];
    id<MTLBuffer> stat_pk = [dev newBufferWithLength:64u options:MTLResourceStorageModeShared];
    id<MTLBuffer> stat_st = [dev newBufferWithLength:64u options:MTLResourceStorageModeShared];
    memset(stat_pk.contents, 0, 64u);
    memset(stat_st.contents, 0, 64u);

    _Float16 *opk = (_Float16 *)b_out_pk.contents;
    _Float16 *ost = (_Float16 *)b_out_st.contents;
    memset(ost, 0, b_out_st.length);
    for (uint32_t c = 0; c < 3u; c++)
        for (uint32_t y = 0; y < AH; y++)
            for (uint32_t x = 0; x < AW; x++) {
                _Float16 v = (_Float16)(((float)((x * 13u + y * 17u + c * 29u) & 255u) / 255.0f) - 0.5f);
                opk[((size_t)c * AH + y) * AW + x] = v;
                ost[((size_t)c * AH + y) * STRIDE + x] = v;
            }

    fg_me_params_t p0;
    memset(&p0, 0, sizeof(p0));
    p0.w1 = W1; p0.h1 = H1;
    fg_me_params_t p256 = p0;
    p256.ml_in_stride = STRIDE;
    p256.ml_out_stride = STRIDE;
    id<MTLBuffer> u0 = [dev newBufferWithBytes:&p0 length:sizeof(p0) options:MTLResourceStorageModeShared];
    id<MTLBuffer> u256 = [dev newBufferWithBytes:&p256 length:sizeof(p256) options:MTLResourceStorageModeShared];

    MTLTextureDescriptor *mv_td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRG16Float width:W1 height:H1 mipmapped:NO];
    mv_td.storageMode = MTLStorageModeShared;
    mv_td.usage = MTLTextureUsageShaderWrite | MTLTextureUsageShaderRead;
    id<MTLTexture> mv_pk = [dev newTextureWithDescriptor:mv_td];
    id<MTLTexture> mv_st = [dev newTextureWithDescriptor:mv_td];

    id<MTLCommandQueue> q = [dev newCommandQueue];
    id<MTLCommandBuffer> cb = [q commandBuffer];
    id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
    MTLSize tg = MTLSizeMake(16, 16, 1);

    [enc setComputePipelineState:p_pk];
    [enc setTexture:l1_curr atIndex:0];
    [enc setTexture:l1_prev atIndex:1];
    [enc setSamplerState:samp atIndex:0];
    [enc setBuffer:b_in_pk offset:0 atIndex:0];
    [enc dispatchThreadgroups:MTLSizeMake((AW + 15) / 16, (AH + 15) / 16, 1) threadsPerThreadgroup:tg];

    [enc setComputePipelineState:p_st];
    [enc setTexture:l1_curr atIndex:0];
    [enc setTexture:l1_prev atIndex:1];
    [enc setSamplerState:samp atIndex:0];
    [enc setBuffer:b_in_st offset:0 atIndex:0];
    [enc setBuffer:u256 offset:0 atIndex:1];
    [enc dispatchThreadgroups:MTLSizeMake((AW + 15) / 16, (AH + 15) / 16, 1) threadsPerThreadgroup:tg];

    [enc setComputePipelineState:p_un];
    [enc setTexture:l1_curr atIndex:0];
    [enc setTexture:l1_prev atIndex:1];
    [enc setTexture:mv_pk atIndex:2];
    [enc setSamplerState:samp atIndex:0];
    [enc setBuffer:b_out_pk offset:0 atIndex:0];
    [enc setBuffer:u0 offset:0 atIndex:1];
    [enc setBuffer:stat_pk offset:0 atIndex:2];
    [enc dispatchThreadgroups:MTLSizeMake((W1 + 15) / 16, (H1 + 15) / 16, 1) threadsPerThreadgroup:tg];

    [enc setComputePipelineState:p_un];
    [enc setTexture:l1_curr atIndex:0];
    [enc setTexture:l1_prev atIndex:1];
    [enc setTexture:mv_st atIndex:2];
    [enc setSamplerState:samp atIndex:0];
    [enc setBuffer:b_out_st offset:0 atIndex:0];
    [enc setBuffer:u256 offset:0 atIndex:1];
    [enc setBuffer:stat_st offset:0 atIndex:2];
    [enc dispatchThreadgroups:MTLSizeMake((W1 + 15) / 16, (H1 + 15) / 16, 1) threadsPerThreadgroup:tg];

    [enc endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    CHECK("GPU command buffer succeeded", cb.status == MTLCommandBufferStatusCompleted);

    // Compare packed vs strided inputs across [0..AW)
    const uint16_t *ipk = (const uint16_t *)b_in_pk.contents;
    const uint16_t *ist = (const uint16_t *)b_in_st.contents;
    int pack_mismatch = 0;
    for (uint32_t c = 0; c < 6u; c++)
        for (uint32_t y = 0; y < AH; y++)
            for (uint32_t x = 0; x < AW; x++)
                if (ipk[((size_t)c * AH + y) * AW + x] != ist[((size_t)c * AH + y) * STRIDE + x])
                    pack_mismatch++;
    CHECK("fg_ane_pack_l1_strided bit-identical to fg_ane_pack_l1", pack_mismatch == 0);

    uint16_t *mpk = (uint16_t *)calloc((size_t)W1 * H1 * 2u, sizeof(uint16_t));
    uint16_t *mst = (uint16_t *)calloc((size_t)W1 * H1 * 2u, sizeof(uint16_t));
    [mv_pk getBytes:mpk bytesPerRow:W1 * 4 fromRegion:MTLRegionMake2D(0, 0, W1, H1) mipmapLevel:0];
    [mv_st getBytes:mst bytesPerRow:W1 * 4 fromRegion:MTLRegionMake2D(0, 0, W1, H1) mipmapLevel:0];
    int unpack_mismatch = memcmp(mpk, mst, (size_t)W1 * H1 * 4u) != 0;
    CHECK("fg_ane_unpack_m1(stride=256) bit-identical to stride=0/240", unpack_mismatch == 0);
    CHECK("fg_ane_unpack_m1 stats bit-identical", memcmp(stat_pk.contents, stat_st.contents, 16u) == 0);
    free(mpk);
    free(mst);

    printf("W58_FRAMEGEN_MSL_PARITY checks=%d failed=%d %s\n", g_checks, g_fail, g_fail == 0 ? "PASS" : "FAIL");
    return g_fail == 0 ? 0 : 1;
}}
"""


TEX_ANE_FP16_HARNESS_M = r"""
#define TEX_ANE_STANDALONE 1
#define NX_DM_GOV_STRONG 1
#import <Foundation/Foundation.h>
#define NX_DM_GOV_STRONG 1
#import <Metal/Metal.h>
#include <stdatomic.h>
#include <mach/mach_time.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "dm_gov.h"

static _Atomic int g_mock_eval_calls = 0;
static _Atomic int g_mock_revoke_after = -1;

#include "nvn_tex_ane.inc"

static int g_checks = 0, g_fail = 0;
#define CHECK(label, cond) do { \
    g_checks++; \
    if (!(cond)) { g_fail++; fprintf(stderr, "FAIL: %s (line %d)\n", (label), __LINE__); } \
} while (0)

static double now_ms(void) {
    static mach_timebase_info_data_t tb;
    if (!tb.denom) mach_timebase_info(&tb);
    return (double)mach_absolute_time() * tb.numer / tb.denom / 1e6;
}

static int g_mock_mode = 0;
int nvn_ane_eval_f16(nvn_ane_model_t *m,
                     const void *in_f16,
                     const int in_shape[4],
                     void *out_f16,
                     const int out_shape[4]) {
    (void)m;
    if (!in_f16 || !out_f16 || !in_shape || !out_shape) return 0;
    int n = atomic_fetch_add(&g_mock_eval_calls, 1) + 1;
    int rev = atomic_load(&g_mock_revoke_after);
    if (rev > 0 && n >= rev) {
        atomic_store_explicit(&dm_gov_ctrl_line_.ane_admit_mask,
                              NX_GOV_ANE_ADMIT_ALL & ~NX_GOV_ANE_CLIENT_TEX,
                              memory_order_release);
    }
    if (g_mock_mode == 1) return 1;
    const size_t plane = 256u * 256u;
    const _Float16 *in_p = (const _Float16 *)in_f16;
    _Float16 *out_p = (_Float16 *)out_f16;
    uint16_t *out_u16 = (uint16_t *)out_f16;
    for (size_t idx = 0; idx < plane; idx++) {
        uint32_t y = (uint32_t)(idx >> 8);
        uint32_t x = (uint32_t)(idx & 255u);
        for (size_t c = 0; c < 3u; c++) {
            size_t oidx = c * plane + idx;
            uint32_t sel = (uint32_t)((x * 7u + y * 13u + c * 5u) & 31u);
            if (sel == 0u) out_u16[oidx] = 0x7E00u;
            else if (sel == 1u) out_u16[oidx] = 0x7C00u;
            else if (sel == 2u) out_u16[oidx] = 0xFC00u;
            else if (sel == 3u) out_p[oidx] = (_Float16)0.002f;
            else if (sel == 4u) out_p[oidx] = (_Float16)(-0.0038f);
            else if (sel == 5u) out_p[oidx] = (_Float16)0.0045f;
            else if (sel == 6u) out_p[oidx] = (_Float16)(-0.0045f);
            else {
                float iv = (float)in_p[c * plane + idx];
                float av = (float)in_p[3u * plane + idx];
                out_p[oidx] = (_Float16)(0.14f * (iv - 0.5f) + 0.05f * (av - 0.5f));
            }
        }
    }
    return 1;
}

static int scalar_ref_restore(nvn_ane_model_t *m, const uint8_t *in_rgba, uint32_t w, uint32_t h, uint8_t *out_rgba) {
    enum { TILE = 256, OV = 16, STEP = TILE - OV };
    const size_t plane = (size_t)TILE * TILE;
    _Float16 *in_f16 = (_Float16 *)calloc(plane * 4u, sizeof(_Float16));
    _Float16 *out_f16 = (_Float16 *)calloc(plane * 3u, sizeof(_Float16));
    float *acc_rgb = (float *)calloc((size_t)w * h * 3u, sizeof(float));
    float *acc_w = (float *)calloc((size_t)w * h, sizeof(float));
    const int ish[4] = {1, 4, TILE, TILE}, osh[4] = {1, 3, TILE, TILE};
    uint32_t nty = (h <= TILE) ? 1u : ((h - OV + STEP - 1u) / STEP);
    uint32_t ntx = (w <= TILE) ? 1u : ((w - OV + STEP - 1u) / STEP);
    for (uint32_t ty = 0; ty < nty; ty++) {
        uint32_t y0 = (ty + 1u == nty && h > TILE) ? (h - TILE) : (ty * STEP);
        for (uint32_t tx = 0; tx < ntx; tx++) {
            uint32_t x0 = (tx + 1u == ntx && w > TILE) ? (w - TILE) : (tx * STEP);
            for (uint32_t ly = 0; ly < TILE; ly++) {
                uint32_t sy = (y0 + ly < h) ? (y0 + ly) : (h - 1u);
                for (uint32_t lx = 0; lx < TILE; lx++) {
                    uint32_t sx = (x0 + lx < w) ? (x0 + lx) : (w - 1u);
                    const uint8_t *px = in_rgba + ((size_t)sy * w + sx) * 4u;
                    size_t idx = (size_t)ly * TILE + lx;
                    for (int c = 0; c < 4; c++) in_f16[(size_t)c * plane + idx] = (_Float16)(px[c] * (1.0f / 255.0f));
                }
            }
            nvn_ane_eval_f16(m, in_f16, ish, out_f16, osh);
            for (uint32_t ly = 0; ly < TILE && y0 + ly < h; ly++) {
                float wy = 1.0f;
                if (ty > 0u && ly < OV) wy = (float)(ly + 1u) / (float)(OV + 1u);
                else if (ty + 1u < nty && ly >= TILE - OV) wy = (float)(TILE - ly) / (float)(OV + 1u);
                for (uint32_t lx = 0; lx < TILE && x0 + lx < w; lx++) {
                    float wx = 1.0f;
                    if (tx > 0u && lx < OV) wx = (float)(lx + 1u) / (float)(OV + 1u);
                    else if (tx + 1u < ntx && lx >= TILE - OV) wx = (float)(TILE - lx) / (float)(OV + 1u);
                    float wt = wx * wy;
                    size_t tidx = (size_t)ly * TILE + lx;
                    size_t pidx = (size_t)(y0 + ly) * w + (x0 + lx);
                    const uint8_t *px = in_rgba + pidx * 4u;
                    for (int c = 0; c < 3; c++) {
                        float d = (float)out_f16[(size_t)c * plane + tidx];
                        if (!isfinite(d) || fabsf(d) < 0.004f) d = 0.0f;
                        float v = px[c] * (1.0f / 255.0f) + d;
                        if (v < 0.0f) v = 0.0f; else if (v > 1.0f) v = 1.0f;
                        acc_rgb[pidx * 3u + (size_t)c] += v * wt;
                    }
                    acc_w[pidx] += wt;
                }
            }
        }
    }
    for (size_t i = 0; i < (size_t)w * h; i++) {
        float iw = (acc_w[i] > 1e-6f) ? (1.0f / acc_w[i]) : 1.0f;
        for (int c = 0; c < 3; c++) {
            int v = (int)lrintf(acc_rgb[i * 3u + (size_t)c] * iw * 255.0f);
            out_rgba[i * 4u + (size_t)c] = (uint8_t)(v < 0 ? 0 : (v > 255 ? 255 : v));
        }
        out_rgba[i * 4u + 3u] = in_rgba[i * 4u + 3u];
    }
    free(in_f16); free(out_f16); free(acc_rgb); free(acc_w);
    return 1;
}

static void scalar_ref_decode_bc(int kind, const uint8_t *src, uint32_t w, uint32_t h, uint8_t *rgba_out) {
    const uint32_t bw = w >> 2, bh = h >> 2, bpb = (kind == 1) ? 8u : 16u;
    for (uint32_t by = 0; by < bh; by++) {
        for (uint32_t bx = 0; bx < bw; bx++) {
            const uint8_t *blk = src + ((size_t)by * bw + bx) * bpb;
            const uint8_t *cblk = (kind == 1) ? blk : (blk + 8);
            uint8_t alpha[16];
            if (kind == 1) memset(alpha, 255, 16);
            else if (kind == 2) {
                for (int i = 0; i < 8; i++) {
                    alpha[i * 2 + 0] = (uint8_t)((blk[i] & 0x0Fu) * 17u);
                    alpha[i * 2 + 1] = (uint8_t)((blk[i] >> 4) * 17u);
                }
            } else {
                uint8_t a0 = blk[0], a1 = blk[1], ap[8];
                ap[0] = a0; ap[1] = a1;
                if (a0 > a1) {
                    ap[2] = (uint8_t)((6u * a0 + 1u * a1 + 3u) / 7u);
                    ap[3] = (uint8_t)((5u * a0 + 2u * a1 + 3u) / 7u);
                    ap[4] = (uint8_t)((4u * a0 + 3u * a1 + 3u) / 7u);
                    ap[5] = (uint8_t)((3u * a0 + 4u * a1 + 3u) / 7u);
                    ap[6] = (uint8_t)((2u * a0 + 5u * a1 + 3u) / 7u);
                    ap[7] = (uint8_t)((1u * a0 + 6u * a1 + 3u) / 7u);
                } else {
                    ap[2] = (uint8_t)((4u * a0 + 1u * a1 + 2u) / 5u);
                    ap[3] = (uint8_t)((3u * a0 + 2u * a1 + 2u) / 5u);
                    ap[4] = (uint8_t)((2u * a0 + 3u * a1 + 2u) / 5u);
                    ap[5] = (uint8_t)((1u * a0 + 4u * a1 + 2u) / 5u);
                    ap[6] = 0u; ap[7] = 255u;
                }
                uint64_t abits = 0;
                for (int i = 0; i < 6; i++) abits |= ((uint64_t)blk[2 + i]) << (i * 8);
                for (int i = 0; i < 16; i++) alpha[i] = ap[(abits >> (i * 3)) & 7u];
            }
            uint16_t c0 = (uint16_t)cblk[0] | ((uint16_t)cblk[1] << 8);
            uint16_t c1 = (uint16_t)cblk[2] | ((uint16_t)cblk[3] << 8);
            uint8_t pal[4][4];
            tex_ane_rgb565(c0, pal[0]); pal[0][3] = 255;
            tex_ane_rgb565(c1, pal[1]); pal[1][3] = 255;
            if (kind != 1 || c0 > c1) {
                for (int ch = 0; ch < 3; ch++) {
                    pal[2][ch] = (uint8_t)((2u * pal[0][ch] + pal[1][ch] + 1u) / 3u);
                    pal[3][ch] = (uint8_t)((pal[0][ch] + 2u * pal[1][ch] + 1u) / 3u);
                }
                pal[2][3] = 255; pal[3][3] = 255;
            } else {
                for (int ch = 0; ch < 3; ch++) {
                    pal[2][ch] = (uint8_t)((pal[0][ch] + pal[1][ch]) >> 1);
                    pal[3][ch] = 0;
                }
                pal[2][3] = 255; pal[3][3] = 0;
            }
            uint32_t bits = (uint32_t)cblk[4] | ((uint32_t)cblk[5] << 8) | ((uint32_t)cblk[6] << 16) | ((uint32_t)cblk[7] << 24);
            for (uint32_t py = 0; py < 4; py++) {
                for (uint32_t px = 0; px < 4; px++) {
                    uint32_t i = py * 4u + px;
                    uint32_t idx = (bits >> (i * 2u)) & 3u;
                    uint8_t *dst = rgba_out + ((size_t)(by * 4u + py) * w + (bx * 4u + px)) * 4u;
                    dst[0] = pal[idx][0]; dst[1] = pal[idx][1]; dst[2] = pal[idx][2];
                    dst[3] = (kind == 1) ? pal[idx][3] : alpha[i];
                }
            }
        }
    }
}

int main(void) { @autoreleasepool {
    // 1. Bit-exact BC1/BC2/BC3 decoder test
    for (int kind = 1; kind <= 3; kind++) {
        uint32_t w = 64, h = 64;
        size_t bpb = (kind == 1) ? 8u : 16u;
        size_t nblk = (size_t)(w >> 2) * (h >> 2);
        uint8_t *bc = (uint8_t *)malloc(nblk * bpb);
        uint8_t *ref = (uint8_t *)malloc((size_t)w * h * 4u);
        uint8_t *got = (uint8_t *)malloc((size_t)w * h * 4u);
        uint32_t rng = 0x12345678u + (uint32_t)kind * 997u;
        for (size_t i = 0; i < nblk * bpb; i++) {
            rng = rng * 1664525u + 1013904223u;
            bc[i] = (uint8_t)(rng >> 24);
        }
        scalar_ref_decode_bc(kind, bc, w, h, ref);
        tex_ane_decode_bc(kind, bc, w, h, got);
        CHECK("tex_ane_decode_bc bit-exact vs scalar ref", memcmp(ref, got, (size_t)w * h * 4u) == 0);
        free(bc); free(ref); free(got);
    }

    // 2. Parity across standard + irregular non-multiple-of-STEP dimensions
    nvn_ane_model_t *dummy = (nvn_ane_model_t *)(uintptr_t)0x1;
    const uint32_t sizes[][2] = {
        {128, 128}, {256, 256}, {260, 260}, {272, 272}, {500, 500}, {512, 512}, {1024, 1024}
    };
    g_mock_mode = 0;
    for (size_t s = 0; s < sizeof(sizes) / sizeof(sizes[0]); s++) {
        uint32_t w = sizes[s][0], h = sizes[s][1];
        size_t n = (size_t)w * h * 4u;
        uint8_t *in = (uint8_t *)malloc(n);
        uint8_t *ref = (uint8_t *)malloc(n);
        uint8_t *got = (uint8_t *)malloc(n);
        uint32_t rng = 0xCAFEBABEu + (uint32_t)s * 17u;
        for (size_t i = 0; i < n; i++) {
            rng = rng * 1664525u + 1013904223u;
            in[i] = (uint8_t)(rng >> 24);
        }
        atomic_store(&dm_gov_ctrl_line_.active, 1u);
        atomic_store(&dm_gov_ctrl_line_.ane_admit_mask, NX_GOV_ANE_ADMIT_ALL);
        atomic_store(&g_mock_revoke_after, -1);
        scalar_ref_restore(dummy, in, w, h, ref);
        int ok = tex_ane_restore_rgba(dummy, in, w, h, got);
        int max_rgb = 0, max_a = 0;
        for (size_t i = 0; i < (size_t)w * h; i++) {
            for (int c = 0; c < 3; c++) {
                int d = abs((int)ref[i * 4u + (size_t)c] - (int)got[i * 4u + (size_t)c]);
                if (d > max_rgb) max_rgb = d;
            }
            int da = abs((int)ref[i * 4u + 3u] - (int)got[i * 4u + 3u]);
            if (da > max_a) max_a = da;
        }
        printf("size=%ux%u ok=%d max_rgb_diff=%d max_a_diff=%d\n", w, h, ok, max_rgb, max_a);
        CHECK("tex_ane_restore_rgba parity <= 1 LSB & alpha exact", ok == 1 && max_rgb <= 1 && max_a == 0);
        free(in); free(ref); free(got);
    }

    // 3. Mid-tile NX_GOV_ANE_CLIENT_TEX admission revocation abort check
    {
        uint32_t w = 512, h = 512;
        uint8_t *in = (uint8_t *)calloc((size_t)w * h * 4u, 1u);
        uint8_t *out = (uint8_t *)calloc((size_t)w * h * 4u, 1u);
        atomic_store(&dm_gov_ctrl_line_.active, 1u);
        atomic_store(&dm_gov_ctrl_line_.ane_admit_mask, NX_GOV_ANE_ADMIT_ALL);
        atomic_store(&g_mock_eval_calls, 0);
        atomic_store(&g_mock_revoke_after, 3);
        int ok = tex_ane_restore_rgba(dummy, in, w, h, out);
        int calls = atomic_load(&g_mock_eval_calls);
        printf("mid-tile revoke: ok=%d eval_calls=%d\n", ok, calls);
        CHECK("mid-tile admission revoke aborts cleanly before completing all 9 tiles", ok == 0 && calls == 3);
        free(in); free(out);
    }

    // 4. Speedup benchmark on 1024x1024 (persistent acc_rgb + separable inv_wx/inv_wy + FEAT_FP16)
    {
        uint32_t w = 1024, h = 1024;
        uint8_t *in = (uint8_t *)malloc((size_t)w * h * 4u);
        uint8_t *ref = (uint8_t *)malloc((size_t)w * h * 4u);
        uint8_t *got = (uint8_t *)malloc((size_t)w * h * 4u);
        memset(in, 128, (size_t)w * h * 4u);
        atomic_store(&dm_gov_ctrl_line_.active, 1u);
        atomic_store(&dm_gov_ctrl_line_.ane_admit_mask, NX_GOV_ANE_ADMIT_ALL);
        atomic_store(&g_mock_revoke_after, -1);
        g_mock_mode = 1;
        // Warmup
        scalar_ref_restore(dummy, in, w, h, ref);
        tex_ane_restore_rgba(dummy, in, w, h, got);
        double t0 = now_ms();
        for (int it = 0; it < 3; it++) scalar_ref_restore(dummy, in, w, h, ref);
        double scalar_ms = (now_ms() - t0) / 3.0;
        double t1 = now_ms();
        for (int it = 0; it < 8; it++) tex_ane_restore_rgba(dummy, in, w, h, got);
        double fast_ms = (now_ms() - t1) / 8.0;
        double speedup = scalar_ms / (fast_ms > 1e-6 ? fast_ms : 1e-6);
        printf("1024x1024 bench: scalar=%.2f ms fast=%.2f ms speedup=%.2fx\n", scalar_ms, fast_ms, speedup);
        CHECK("1024x1024 FEAT_FP16 speedup >= 3.0x", speedup >= 3.0);
        tex_ane_tile_free();
        free(in); free(ref); free(got);
    }

    printf("W58_TEX_ANE_FP16 checks=%d failed=%d %s\n", g_checks, g_fail, g_fail == 0 ? "PASS" : "FAIL");
    return g_fail == 0 ? 0 : 1;
}}
"""


GOV_ADMIT_HARNESS_M = r"""
#define NX_DM_GOV_STRONG 1
#import <Foundation/Foundation.h>
#include <os/lock.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <strings.h>
#include "dm_gov.h"

#define MLOG(...) do {} while (0)

// Mock host state for extracted helpers (Bowser state driven via real dm_gov_ctrl_line_)
static uint64_t g_mock_now = 1000000000ull;
static uint64_t now_ns(void) { return g_mock_now; }
static int g_mock_movie = 0;
static int g_mock_th = 0;
static int g_mock_lp = 0;
static int g_mock_rung = 0;

static _Atomic uint64_t g_ah_power_at = 0;
static _Atomic int g_ah_th = 0;
static _Atomic int g_ah_lp = 0;
static _Atomic int g_ah_battery = 0;
static _Atomic int g_ah_stepped_aside = 0;
static _Atomic int g_ah_ane_state = 2;
static _Atomic int g_ah_ramp_rem = 0;

static pthread_mutex_t g_pq_mu = PTHREAD_MUTEX_INITIALIZER;
static os_unfair_lock g_fg_lk = OS_UNFAIR_LOCK_INIT;
static struct { int state; } g_fg_fi = { 2 };
static uint64_t g_fg_fence[3], g_fg_done[3], g_fg_early_fence[3], g_fg_early_done[3];
static int g_fg_fx_ai = 0, g_fg_aa_ai = 0;
static uint64_t g_fg_fx_seq = 0, g_fg_aa_seq = 0;
static _Atomic uint64_t g_fg_idle = 0, g_fg_gen_n = 0;
static _Atomic int g_fg_captured = 1;

static int dm_movie_playing(void) { return g_mock_movie; }
static int nx_thermal_level_now(void) { return g_mock_th; }
static int dm_low_power_now(void) { return g_mock_lp; }
static int nvn_heat_rung(void) { return g_mock_rung; }
static int front_env_copy(const char *k, char *buf, size_t n) { (void)k; (void)buf; (void)n; return 0; }
static int autohdr_ane_preferred(void) { return 1; }
static int fg_on(void) { return 1; }
static int fg_supported(void) { return 1; }
static const char *fg_power_why(void) { return NULL; }

__AUTOHDR_POWER_STEP_ASIDE__
__FG_EFFECT_BUSY__
__FG_KEEPS_60HZ__

static int g_checks = 0, g_fail = 0;
#define CHECK(label, cond) do { \
    g_checks++; \
    if (!(cond)) { g_fail++; fprintf(stderr, "FAIL: %s (line %d)\n", (label), __LINE__); } \
} while (0)

int main(void) { @autoreleasepool {
    // 1. autohdr_power_step_aside respects NX_GOV_ANE_CLIENT_AUTOHDR revocation
    atomic_store(&dm_gov_ctrl_line_.active, 1u);
    atomic_store(&dm_gov_ctrl_line_.rail_flags, 0u);
    atomic_store(&dm_gov_ctrl_line_.ane_admit_mask, NX_GOV_ANE_ADMIT_ALL);
    CHECK("autohdr admits when healthy", autohdr_power_step_aside() == 0);
    atomic_store(&dm_gov_ctrl_line_.ane_admit_mask, NX_GOV_ANE_ADMIT_ALL & ~NX_GOV_ANE_CLIENT_AUTOHDR);
    CHECK("autohdr steps aside when AUTOHDR admission revoked", autohdr_power_step_aside() == 1);
    atomic_store(&dm_gov_ctrl_line_.ane_admit_mask, NX_GOV_ANE_ADMIT_ALL);

    // 2. fg_effect_busy(0) reports busy during active FrameGen even when DM_PRESENT_UPSCALE=off
    g_fg_fx_seq = 0;
    atomic_store(&g_fg_idle, 1);
    atomic_store(&g_fg_gen_n, 0);
    CHECK("fg_effect_busy(0) idle when inactive", fg_effect_busy(0) == 0);
    atomic_store(&g_fg_idle, 0);
    atomic_store(&g_fg_gen_n, 5);
    CHECK("fg_effect_busy(0) busy when active generation (idle==0 && gen_n>0)", fg_effect_busy(0) == 1);
    atomic_store(&g_fg_idle, 5);
    g_fg_early_fence[1] = 10;
    g_fg_early_done[1] = 9;
    CHECK("fg_effect_busy(0) busy when early CB in flight", fg_effect_busy(0) == 1);
    g_fg_early_done[1] = 10;
    CHECK("fg_effect_busy(0) idle once drained", fg_effect_busy(0) == 0);

    // 3. fg_keeps_60hz drops to 30 Hz on 30-fps FMV movie
    g_mock_movie = 0;
    atomic_store(&dm_gov_ctrl_line_.phase, NX_GOV_PHASE_STEADY_3D);
    CHECK("fg_keeps_60hz stays 1 during gameplay", fg_keeps_60hz() == 1);
    g_mock_movie = 1;
    atomic_store(&dm_gov_ctrl_line_.phase, NX_GOV_PHASE_FMV_VIDEO);
    CHECK("fg_keeps_60hz drops to 0 during 30-fps FMV video", fg_keeps_60hz() == 0);

    printf("W58_GOV_ADMIT checks=%d failed=%d %s\n", g_checks, g_fail, g_fail == 0 ? "PASS" : "FAIL");
    return g_fail == 0 ? 0 : 1;
}}
"""


class TestW58StaticAndNumerical(unittest.TestCase):
    def test_pure_lf_all_owned_files(self) -> None:
        for path in OWNED_FILES:
            raw = path.read_bytes()
            self.assertNotIn(b"\r", raw, f"CR byte found in {path}")

    def test_env_switches_and_zero_dm_literals_in_ane(self) -> None:
        res = subprocess.run(
            [sys.executable, str(TOOLS_DIR / "env_switches.py"), "--check"],
            cwd=str(REPO_ROOT),
            capture_output=True,
            text=True,
        )
        self.assertEqual(res.returncode, 0, f"env_switches.py --check failed:\n{res.stdout}\n{res.stderr}")
        for p in (NVN_ANE_H, NVN_ANE_M):
            txt = p.read_text(encoding="utf-8")
            self.assertEqual(re.findall(r'"DM_[A-Z0-9_]+"', txt), [], f"DM_* literal in {p.name}")

    def test_dmsh_chain_unchanged(self) -> None:
        res = subprocess.run(
            [sys.executable, str(GFX_TOOLS_DIR / "dmsh_chain.py")],
            cwd=str(REPO_ROOT),
            capture_output=True,
            text=True,
        )
        self.assertEqual(res.returncode, 0, f"dmsh_chain.py failed:\n{res.stderr}")
        self.assertIn(f'"{res.stdout.strip()}"', (REPO_ROOT / "dm" / "gfx" / "nvn" / "dmsh_chain.h").read_text(encoding="utf-8"))

    def test_line128_audit_strict(self) -> None:
        mod = _load_line128()
        src_files = [NVN_ANE_H, NVN_ANE_M, NVN_AUTOHDR_INC, NVN_FRAMEGEN_INC, NVN_NDVE_INC, NVN_TEX_ANE_INC]
        dm_names = mod.declared(src_files)
        shared = mod.declared_shared(src_files, dm_names)
        for bad in (
            "g_tex_ane_acc_scratch",
            "g_tex_ane_acc_cap",
            "g_fg_me_pso_ane_pack_strided",
            "k_ah_ane_load_q_key",
        ):
            self.assertNotIn(bad, shared)
        # Ensure we introduced zero new _Atomic / lock / mutex globals in our diff vs HEAD
        diff = subprocess.run(
            ["git", "diff", "--unified=0", "HEAD", "--", *[str(p) for p in src_files]],
            cwd=str(REPO_ROOT),
            capture_output=True,
            text=True,
        )
        self.assertEqual(diff.returncode, 0, diff.stderr)
        added_lines = [ln[1:].strip() for ln in diff.stdout.splitlines() if ln.startswith("+") and not ln.startswith("+++")]
        removed_lines = {ln[1:].strip() for ln in diff.stdout.splitlines() if ln.startswith("-") and not ln.startswith("---")}
        for ln in added_lines:
            if ln in removed_lines:
                continue
            if re.match(r"^\s*static\s+(_Atomic|os_unfair_lock|pthread_mutex_t)\b", ln):
                self.assertIn("DM_LINE", ln, f"Unpadded new shared global added: {ln}")

    def test_nvn_ane_strided_and_clear_cache_contracts(self) -> None:
        ane_h = NVN_ANE_H.read_text(encoding="utf-8")
        ane_m = NVN_ANE_M.read_text(encoding="utf-8")
        self.assertIn("int nvn_ane_eval_f16_strided(", ane_h)
        self.assertIn("int *out_zero_copy", ane_h)
        self.assertIn("void nvn_ane_clear_cache(nvn_ane_model_t *m)", ane_h)

        self.assertIn("uint32_t in_row_stride;", ane_m)
        self.assertIn("uint32_t out_row_stride;", ane_m)
        self.assertIn("void nvn_ane_clear_cache(nvn_ane_model_t *m)", ane_m)
        self.assertIn("int nvn_ane_eval_f16_strided(", ane_m)
        self.assertIn("(((size_t)out_rs * 2u) % 64u) == 0u", ane_m)
        self.assertIn("c->in_row_stride == in_rs && c->out_row_stride == out_rs", ane_m)

    def test_autohdr_strided_cache_clear_and_admission_contracts(self) -> None:
        ah = NVN_AUTOHDR_INC.read_text(encoding="utf-8")
        self.assertRegex(ah, r"\bAH_ANE_STRIDE\s*=\s*256\b")
        self.assertIn("nvn_ane_eval_f16_strided(", ah)
        self.assertIn("nvn_ane_clear_cache(g_ah_ane_model)", ah)
        self.assertIn("k_ah_ane_load_q_key", ah)
        self.assertIn("!dm_gov_ane_admit(NX_GOV_ANE_CLIENT_AUTOHDR)", ah)

        # Ensure g_ah_ane_load_q drain appears before g_ah_ane_q drain in autohdr_neural_trim
        trim_fn = _extract_fn(ah, "static void autohdr_neural_trim(int bg) {")
        self.assertIn("dispatch_queue_t lq = g_ah_ane_load_q;", trim_fn)
        self.assertIn("dispatch_queue_t eq = g_ah_ane_q;", trim_fn)
        p_load = trim_fn.find("dispatch_sync(lq")
        p_eval = trim_fn.find("dispatch_sync(eq")
        self.assertGreater(p_load, 0)
        self.assertGreater(p_eval, p_load)

    def test_framegen_strided_cache_clear_residency_and_gov_contracts(self) -> None:
        fg = NVN_FRAMEGEN_INC.read_text(encoding="utf-8")
        fm = FRAMEGEN_METAL.read_text(encoding="utf-8")

        self.assertIn("FG_ANE_STRIDE = 256", fg)
        self.assertIn("fg_ane_pack_l1_strided", fg)
        self.assertIn("g_fg_me_tag.u_gpu[ai] + 128u", fg)
        self.assertIn("nvn_ane_eval_f16_strided(", fg)
        self.assertIn("nvn_ane_clear_cache(g_fg_ane_model)", fg)
        self.assertIn("MTL4VisibilityOptionDevice", fg)
        self.assertIn("NX_GOV_PHASE_FMV_VIDEO", fg)
        self.assertIn("dm_movie_playing()", fg)
        self.assertIn("int drained = (level == 3);", fg)

        # Ensure nx_fg_note_upscale_out_cb end barrier uses MTL4VisibilityOptionDevice, not resource_vis()
        note_fn = _extract_fn(fg, "static void __attribute__((unused)) nx_fg_note_upscale_out_cb(")
        self.assertIn(
            "[ce barrierAfterStages:MTLStageBlit beforeQueueStages:MTLStageAll visibilityOptions:MTL4VisibilityOptionDevice];",
            note_fn,
        )

        # framegen.metal: legacy fg_ane_pack_l1 preserved + new fg_ane_pack_l1_strided + strided unpack
        self.assertIn("kernel void fg_ane_pack_l1(", fm)
        self.assertIn("kernel void fg_ane_pack_l1_strided(", fm)
        self.assertIn("p.ml_in_stride >= AW", fm)
        self.assertIn("p.ml_out_stride >= AW", fm)

    def test_ndve_cache_clear_and_trim_guard_contracts(self) -> None:
        nd = NVN_NDVE_INC.read_text(encoding="utf-8")
        self.assertIn("nvn_ane_clear_cache(g_nd.ane_model)", nd)
        trim_fn = _extract_fn(nd, "static uint64_t ndve_trim(")
        self.assertIn("(level == 2 || level == 3 || level == 4)", trim_fn)
        self.assertNotIn("(level == 2 || level >= 3)", trim_fn)

    def test_tex_ane_fp16_separable_bc_admission_and_trim_contracts(self) -> None:
        tx = NVN_TEX_ANE_INC.read_text(encoding="utf-8")
        bc_fn = _extract_fn(tx, "static void tex_ane_decode_bc(")
        self.assertNotIn("/ 3u", bc_fn)
        self.assertNotIn("/ 5u", bc_fn)
        self.assertNotIn("/ 7u", bc_fn)
        self.assertIn("tex_ane_div3(", bc_fn)
        self.assertIn("tex_ane_div5(", bc_fn)
        self.assertIn("tex_ane_div7(", bc_fn)

        self.assertIn("g_tex_ane_acc_scratch", tx)
        self.assertIn("tex_ane_acc_take(", tx)
        self.assertIn("tex_ane_acc_put(", tx)
        self.assertIn("__ARM_FEATURE_FP16_VECTOR_ARITHMETIC", tx)
        self.assertIn("vcvtq_f16_u16(", tx)
        self.assertIn("vfmaq_f16(", tx)
        self.assertIn("vcvtnq_u16_f16(", tx)
        self.assertNotIn("vdivq_f32", tx)
        self.assertNotIn("float *acc_w", tx)
        self.assertNotIn("acc_w[", tx)

        restore_fn = _extract_fn(tx, "static int tex_ane_restore_rgba(")
        self.assertIn("dm_gov_ane_admit(NX_GOV_ANE_CLIENT_TEX)", restore_fn)
        self.assertIn("tex_ane_power_step_aside()", restore_fn)

        trim_fn = _extract_fn(tx, "static uint64_t tex_ane_trim_all(")
        self.assertIn("int drained = (level == 3);", trim_fn)
        self.assertNotIn("int drained = (level >= 3);", trim_fn)
        self.assertIn("int unload_model = (level == 1 || level == 2 || level == 3 || level == 4 || level == 6);", trim_fn)
        self.assertIn("int evict_live = (level == 2 || level == 3 || level == 4 || level == 6);", trim_fn)

    def test_host_msl_zero_sfu_contracts(self) -> None:
        pm = PRESENT_METAL.read_text(encoding="utf-8")
        auto_fn = _extract_fn(pm, "static float3 auto_hdr_p3(")
        self.assertIn("srgb_to_linear_poly_hi(rgb)", auto_fn)
        self.assertNotIn("srgb_to_linear(rgb)", auto_fn)

        cm = CMAA2_METAL.read_text(encoding="utf-8")
        srgb_fn = _extract_fn(cm, "static inline float aa_mpp_lin_to_srgb(")
        self.assertIn("sqrt(sqrt(", srgb_fn)
        self.assertIn("fma(", srgb_fn)
        self.assertNotIn("exp2(", srgb_fn)
        self.assertNotIn("log2(", srgb_fn)
        self.assertNotIn("pow(", srgb_fn)
        # Ensure zero unsuffixed float literals in aa_mpp_lin_to_srgb
        for tok in re.findall(r"\b\d+\.\d+(?:[eE][+-]?\d+)?([fFhH]?)\b", srgb_fn):
            self.assertIn(tok, ("f", "F", "h", "H"), "Unsuffixed float literal in aa_mpp_lin_to_srgb")

    def test_bc_fixed_point_divisors_bit_exact(self) -> None:
        # BC1/2/3 color: 2*c0 + c1 + 1 <= 766; verify through 1024
        for x in range(1025):
            self.assertEqual((x * 21846) >> 16, x // 3, f"div3 mismatch at {x}")
        # BC3 5-step alpha: 4*a0 + a1 + 2 <= 1277; verify through 1536
        for x in range(1537):
            self.assertEqual((x * 13108) >> 16, x // 5, f"div5 mismatch at {x}")
        # BC3 7-step alpha: 6*a0 + a1 + 3 <= 1788; verify through 2048
        for x in range(2049):
            self.assertEqual((x * 9363) >> 16, x // 7, f"div7 mismatch at {x}")

    def test_aa_mpp_lin_to_srgb_minimax_accuracy(self) -> None:
        self.assertEqual(_aa_mpp_lin_to_srgb_poly(0.0), 0.0)
        self.assertAlmostEqual(_aa_mpp_lin_to_srgb_poly(1.0), 1.0, places=6)
        max_f32_err = 0.0
        max_f16_err = 0.0
        steps = 20000
        for i in range(steps + 1):
            x = i / steps
            ref = _srgb_exact(x)
            got = _aa_mpp_lin_to_srgb_poly(x)
            err = abs(got - ref)
            if err > max_f32_err:
                max_f32_err = err
            h_err = abs(_to_fp16(got) - _to_fp16(ref))
            if h_err > max_f16_err:
                max_f16_err = h_err
        self.assertLess(max_f32_err, 1e-5, f"FP32 minimax error too high: {max_f32_err}")
        self.assertLess(max_f16_err, 5e-4, f"FP16 minimax error too high: {max_f16_err}")


@unittest.skipUnless(sys.platform == "darwin", "CoreML ANE / Metal 4.1 / FEAT_FP16 native tests run on macOS arm64")
class TestW58DarwinNative(unittest.TestCase):
    def test_ane_strided_256_zerocopy_and_clear_cache(self) -> None:
        with tempfile.TemporaryDirectory(prefix="w58_ane_strided_") as td:
            tdir = Path(td)
            src = tdir / "ane_strided.m"
            exe = tdir / "ane_strided"
            src.write_text(ANE_STRIDED_HARNESS_M, encoding="utf-8", newline="\n")
            cc = subprocess.run(
                [
                    "clang", "-fobjc-arc", "-O2", "-Wall", "-Wextra",
                    "-Werror=implicit-function-declaration",
                    "-Werror=int-conversion",
                    "-Werror=incompatible-function-pointer-types",
                    f"-I{NVN_DIR}",
                    str(src), str(NVN_ANE_M),
                    "-framework", "Foundation", "-framework", "CoreML",
                    "-o", str(exe),
                ],
                capture_output=True,
                text=True,
            )
            self.assertEqual(cc.returncode, 0, f"ane_strided compile failed:\n{cc.stderr}")
            res = subprocess.run([str(exe)], capture_output=True, text=True)
            if res.stdout:
                sys.stdout.write("\n[w58 ane_strided]\n" + res.stdout)
                sys.stdout.flush()
            self.assertEqual(res.returncode, 0, f"ane_strided failed:\n{res.stdout}\n{res.stderr}")
            self.assertTrue("W58_ANE_STRIDED" in res.stdout and "PASS" in res.stdout or "ANE unavailable" in res.stdout)

    def test_host_msl_zero_sfu_and_framegen_strided_compile(self) -> None:
        with tempfile.TemporaryDirectory(prefix="w58_msl_") as td:
            tdir = Path(td)
            for msl_path in (PRESENT_METAL, CMAA2_METAL, FRAMEGEN_METAL):
                air = tdir / f"{msl_path.stem}.air"
                cc = subprocess.run(
                    ["xcrun", "-sdk", "macosx", "metal", "-std=metal4.1", "-Wall", "-Werror",
                     "-c", str(msl_path), "-o", str(air)],
                    capture_output=True,
                    text=True,
                )
                self.assertEqual(cc.returncode, 0, f"MSL compile failed for {msl_path.name}:\n{cc.stderr}")

            fg_lib = tdir / "framegen.metallib"
            lk = subprocess.run(
                ["xcrun", "-sdk", "macosx", "metallib", str(tdir / "framegen.air"), "-o", str(fg_lib)],
                capture_output=True,
                text=True,
            )
            self.assertEqual(lk.returncode, 0, f"metallib link failed:\n{lk.stderr}")

            src = tdir / "fg_parity.m"
            exe = tdir / "fg_parity"
            src.write_text(FRAMEGEN_MSL_PARITY_HARNESS_M, encoding="utf-8", newline="\n")
            cc = subprocess.run(
                [
                    "clang", "-fobjc-arc", "-O2", "-Wall", "-Wextra", "-Werror",
                    str(src), "-framework", "Foundation", "-framework", "Metal",
                    "-o", str(exe),
                ],
                capture_output=True,
                text=True,
            )
            self.assertEqual(cc.returncode, 0, f"fg_parity compile failed:\n{cc.stderr}")
            res = subprocess.run([str(exe), str(fg_lib)], capture_output=True, text=True)
            if res.stdout:
                sys.stdout.write("\n[w58 fg_msl_parity]\n" + res.stdout)
                sys.stdout.flush()
            self.assertEqual(res.returncode, 0, f"fg_parity failed:\n{res.stdout}\n{res.stderr}")
            self.assertIn("W58_FRAMEGEN_MSL_PARITY", res.stdout)
            self.assertIn("PASS", res.stdout)

    def test_tex_ane_feat_fp16_bc_exact_and_admission_abort(self) -> None:
        with tempfile.TemporaryDirectory(prefix="w58_tex_fp16_") as td:
            tdir = Path(td)
            src = tdir / "tex_fp16.m"
            exe = tdir / "tex_fp16"
            src.write_text(TEX_ANE_FP16_HARNESS_M, encoding="utf-8", newline="\n")
            cc = subprocess.run(
                [
                    "clang", "-fobjc-arc", "-O2", "-Wall", "-Wextra", "-Werror", "-Wno-unused-function",
                    f"-I{NVN_DIR}", f"-I{HOST_DIR}",
                    str(src), "-framework", "Foundation", "-framework", "Metal",
                    "-o", str(exe),
                ],
                capture_output=True,
                text=True,
            )
            self.assertEqual(cc.returncode, 0, f"tex_fp16 compile failed:\n{cc.stderr}")
            res = subprocess.run([str(exe)], capture_output=True, text=True)
            if res.stdout:
                sys.stdout.write("\n[w58 tex_fp16]\n" + res.stdout)
                sys.stdout.flush()
            self.assertEqual(res.returncode, 0, f"tex_fp16 failed:\n{res.stdout}\n{res.stderr}")
            self.assertIn("W58_TEX_ANE_FP16", res.stdout)
            self.assertIn("PASS", res.stdout)

    def test_w58_gov_admission_fg_busy_and_fmv_30hz(self) -> None:
        ah = NVN_AUTOHDR_INC.read_text(encoding="utf-8")
        fg = NVN_FRAMEGEN_INC.read_text(encoding="utf-8")
        code = GOV_ADMIT_HARNESS_M
        code = code.replace("__AUTOHDR_POWER_STEP_ASIDE__", _extract_fn(ah, "static int autohdr_power_step_aside(void)"))
        code = code.replace("__FG_EFFECT_BUSY__", _extract_fn(fg, "static int fg_effect_busy(int aa)"))
        code = code.replace("__FG_KEEPS_60HZ__", _extract_fn(fg, "static int fg_keeps_60hz(void)"))
        with tempfile.TemporaryDirectory(prefix="w58_gov_admit_") as td:
            tdir = Path(td)
            src = tdir / "gov_admit.m"
            exe = tdir / "gov_admit"
            src.write_text(code, encoding="utf-8", newline="\n")
            cc = subprocess.run(
                [
                    "clang", "-fobjc-arc", "-O2", "-Wall", "-Wextra", "-Werror", "-Wno-unused-function",
                    f"-I{HOST_DIR}",
                    str(src), "-framework", "Foundation",
                    "-o", str(exe),
                ],
                capture_output=True,
                text=True,
            )
            self.assertEqual(cc.returncode, 0, f"gov_admit compile failed:\n{cc.stderr}")
            res = subprocess.run([str(exe)], capture_output=True, text=True)
            if res.stdout:
                sys.stdout.write("\n[w58 gov_admit]\n" + res.stdout)
                sys.stdout.flush()
            self.assertEqual(res.returncode, 0, f"gov_admit failed:\n{res.stdout}\n{res.stderr}")
            self.assertIn("W58_GOV_ADMIT", res.stdout)
            self.assertIn("PASS", res.stdout)


if __name__ == "__main__":
    unittest.main()
