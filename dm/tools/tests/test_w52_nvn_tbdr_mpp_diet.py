"""Wave 52 Track 3 (W52-3): NVN Metal 4 TBDR Colour Dead-Store Elimination,
2-Pass Compact Indirect PostAaMppNet (~6-9x), g_ft O(1) Serial Hash,
Lock-Free encode_args_ g_bl_live Hit Path, MTL4RenderPassDescriptor Ring Pool,
& NEON/Upload Staging Diet.

Cross-platform static & invariant verification runs everywhere (Windows + macOS):
  - Pure LF (CR == 0) in all W52-3 owned files.
  - Zero new DM_* switches (DM_POST_AA_MPP=0 default unchanged).
  - Static contracts across cmaa2.metal, nvn_mtl.m, hle_nvn.c, nvn_rec.h.

Darwin-native Metal 4.1 + ARM64 hardware verification (runs live on Apple Silicon
under -O2 and MTL_DEBUG_LAYER=1):
  1. 2-pass compact indirect PostAaMppNet (cmaa2_mpp_clear_args + cmaa2_mpp_classify +
     cmaa2_mpp_aa_indirect) GPU speedup >= 4x vs W50-4 full-frame 1-pass at 1920x1080
     and 2880x1620 (85%-flat/gradient scene), SSAA MSE drop > 40%, HUD shift < 1.5/255,
     FX_PAD exactness, and 0-diff parity with upgraded cmaa2_mpp_aa.
  2. TBDR transient colour dead-store elimination: positive controls (single RT & MRT
     full clear -> MTLStoreActionDontCare) and negative controls (partial scissor,
     partial channel mask, read-before-clear, DISPLAY flag, CPU-visible pool).
  3. g_ft O(1) serial hash table across 4,096 add/del/swap-erase/drop_pool ops with
     exact oracle parity + speedup, plus CallCommands multi-piece batch flush.
  4. NEON span_has_nonfinite bit-exactness across all 65,536 FP16 patterns + FP32 /
     RG11B10F edge cases, NEON rb_swap_rows & rgb3_expand_rows exactness, lock-free
     encode_args_ g_bl_live hit path, and 64-slot MTL4RenderPassDescriptor ring pool
     under both DM_NVN_ENC_THREAD=0 and DM_NVN_ENC_THREAD=1.
"""

from pathlib import Path
import os
import subprocess
import sys
import tempfile
import unittest

REPO_ROOT = Path(__file__).resolve().parents[3]
NVN_DIR = REPO_ROOT / "dm" / "gfx" / "nvn"
TEX_DIR = REPO_ROOT / "dm" / "gfx" / "tex"
MSL_DIR = REPO_ROOT / "dm" / "gfx" / "msl"
GFX_TESTS_DIR = REPO_ROOT / "dm" / "gfx" / "tests"
HOST_DIR = REPO_ROOT / "dm" / "host"
ZSTD_DIR = REPO_ROOT / "dm" / "third_party" / "zstd"

CMAA2_METAL = MSL_DIR / "cmaa2.metal"
NVN_MTL_M = NVN_DIR / "nvn_mtl.m"
HLE_NVN_C = NVN_DIR / "hle_nvn.c"
NVN_REC_H = NVN_DIR / "nvn_rec.h"
THIS_TEST = Path(__file__).resolve()


# W50-4 reference 1-pass kernel (14x14 upfront load, naive 3x3 mx-mn >= 0.035 gate, unaliased h2_tg, 64-lane exp)
# compiled solely inside the test harness for an apples-to-apples before/after GPU benchmark on M4 Max.
W50_REF_KERNEL_MSL = r"""
#include <metal_stdlib>
#include <MetalPerformancePrimitives/MetalPerformancePrimitives.h>
using namespace metal;

constant bool CONVERT [[function_constant(0)]];
constant bool EXTRA_SHARP [[function_constant(1)]];

struct AaMppParams {
    uint2 origin;
    uint2 size;
    uint2 pad;
    uint2 reserved;
};

static inline float ref_lin_to_srgb(float x) {
    float c = clamp(x, 0.0f, 1.0f);
    return (c <= 0.0031308f) ? (12.92f * c) : (1.055f * exp2(log2(max(c, 1e-7f)) * (1.0f / 2.4f)) - 0.055f);
}

static inline void ref_store_pad(texture2d<float, access::write> dst, constant AaMppParams &p, uint2 gp, float4 o) {
    dst.write(o, gp);
    bool right = (gp.x == p.size.x - 1u);
    bool bottom = (gp.y == p.size.y - 1u);
    for (uint j = 0u; right && j < p.pad.x; j++) dst.write(o, uint2(p.size.x + j, gp.y));
    for (uint j = 0u; bottom && j < p.pad.y; j++) dst.write(o, uint2(gp.x, p.size.y + j));
    for (uint j = 0u; right && bottom && j < p.pad.x; j++) {
        for (uint i = 0u; i < p.pad.y; i++) dst.write(o, uint2(p.size.x + j, p.size.y + i));
    }
}

kernel void cmaa2_mpp_aa_w50_ref(
    texture2d<float, access::read> src [[texture(0)]],
    texture2d<float, access::write> dst [[texture(1)]],
    constant AaMppParams &p [[buffer(0)]],
    device half *w_buf [[buffer(1)]],
    uint2 tg [[threadgroup_position_in_grid]],
    uint li [[thread_index_in_threadgroup]],
    uint si [[simdgroup_index_in_threadgroup]],
    uint sl [[thread_index_in_simdgroup]],
    uint nsg [[simdgroups_per_threadgroup]]) {
    const int iw = int(p.size.x), ih = int(p.size.y);
    const int tx0 = int(tg.x) * 8, ty0 = int(tg.y) * 8;
    if (tx0 >= iw || ty0 >= ih) return;

    threadgroup half4 tg_rgb[14][14];
    threadgroup half tg_luma[14][14];
    threadgroup half in_tg[12 * 16 * 6];
    threadgroup half h1_tg[16 * 16 * 16];
    threadgroup half h2_tg[8 * 8 * 16];
    threadgroup half tg_c1b[16];
    threadgroup half tg_head[67];
    threadgroup uint tg_edge[8];

    for (uint idx = li; idx < 14u * 14u; idx += 128u) {
        uint ly = idx / 14u;
        uint lx = idx - ly * 14u;
        int gx = clamp(tx0 - 3 + int(lx), 0, iw - 1);
        int gy = clamp(ty0 - 3 + int(ly), 0, ih - 1);
        float4 c = src.read(uint2(p.origin.x + uint(gx), p.origin.y + uint(gy)));
        tg_rgb[ly][lx] = half4(c);
        float3 sq = sqrt(clamp(c.xyz, float3(0.0f), float3(1.0f)));
        tg_luma[ly][lx] = half(sq.x * 0.299f + sq.y * 0.587f + sq.z * 0.114f);
    }
    if (li < 67u) tg_head[li] = w_buf[3184u + li];
    else if (li < 83u) tg_c1b[li - 67u] = w_buf[864u + (li - 67u)];
    threadgroup_barrier(mem_flags::mem_threadgroup);

    const uint p_id = li & 63u;
    const uint tile_lx = p_id & 7u;
    const uint tile_ly = p_id >> 3u;
    const int tile_gx = tx0 + int(tile_lx);
    const int tile_gy = ty0 + int(tile_ly);
    const bool tile_valid = (tile_gx < iw && tile_gy < ih);
    bool my_edge = false;
    if (li < 64u && tile_valid) {
        uint cy = tile_ly + 3u, cx = tile_lx + 3u;
        half mn = tg_luma[cy][cx], mx = mn;
        for (int dy = -1; dy <= 1; dy++)
            for (int dx = -1; dx <= 1; dx++) {
                half lv = tg_luma[uint(int(cy) + dy)][uint(int(cx) + dx)];
                mn = min(mn, lv); mx = max(mx, lv);
            }
        my_edge = (float(mx - mn) >= 0.035f);
    }
    bool sg_edge = simd_any(my_edge);
    if (sl == 0u && si < 8u) tg_edge[si] = sg_edge ? 1u : 0u;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    uint any_edge = tg_edge[0];
    for (uint s = 1u; s < nsg && s < 8u; s++) any_edge |= tg_edge[s];
    if (any_edge == 0u) {
        if (li < 64u && tile_valid) {
            float4 c = float4(tg_rgb[tile_ly + 3u][tile_lx + 3u]);
            float3 rgb = c.xyz;
            if (CONVERT) rgb = float3(ref_lin_to_srgb(rgb.x), ref_lin_to_srgb(rgb.y), ref_lin_to_srgb(rgb.z));
            ref_store_pad(dst, p, uint2(uint(tile_gx), uint(tile_gy)), float4(rgb, c.w));
        }
        return;
    }

    for (uint idx = li; idx < 12u * 16u; idx += 128u) {
        uint ly = idx >> 4u, lx = idx & 15u, base = idx * 6u;
        if (lx < 12u) {
            uint sy = ly + 1u, sx = lx + 1u;
            half4 c = tg_rgb[sy][sx];
            half gx_l = half(0.5f * (float(tg_luma[sy][sx + 1u]) - float(tg_luma[sy][sx - 1u])));
            half gy_l = half(0.5f * (float(tg_luma[sy + 1u][sx]) - float(tg_luma[sy - 1u][sx])));
            half mn = tg_luma[sy][sx], mx = mn;
            for (int dy = -1; dy <= 1; dy++)
                for (int dx = -1; dx <= 1; dx++) {
                    half lv = tg_luma[uint(int(sy) + dy)][uint(int(sx) + dx)];
                    mn = min(mn, lv); mx = max(mx, lv);
                }
            in_tg[base + 0u] = c.x; in_tg[base + 1u] = c.y; in_tg[base + 2u] = c.z;
            in_tg[base + 3u] = gx_l; in_tg[base + 4u] = gy_l; in_tg[base + 5u] = mx - mn;
        } else {
            for (uint k = 0; k < 6u; k++) in_tg[base + k] = 0.0h;
        }
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    auto t_in = tensor<threadgroup half, dextents<int, 4>, tensor_inline>(in_tg, dextents<int, 4>(6, 16, 12, 1));
    auto t_w1 = tensor<device half, dextents<int, 4>, tensor_inline>(w_buf, dextents<int, 4>(16, 6, 3, 3));
    auto t_h1 = tensor<threadgroup half, dextents<int, 4>, tensor_inline>(h1_tg, dextents<int, 4>(16, 16, 10, 1));
    constexpr auto desc1 = mpp::tensor_ops::convolution2d_descriptor(
        int4(16, 16, 10, 1), int4(6, 16, 12, 1), int2(3, 3),
        mpp::tensor_ops::convolution2d_activation_layout::nhwc,
        mpp::tensor_ops::convolution2d_weights_layout::hwio,
        int2(1, 1), int2(1, 1), 1, true, mpp::tensor_ops::convolution2d_descriptor::mode::multiply);
    mpp::tensor_ops::convolution2d<desc1, execution_simdgroups<4>> op1;
    op1.set_offsets(int2(1, 1));
    op1.run(t_in, t_w1, t_h1);
    threadgroup_barrier(mem_flags::mem_threadgroup);

    for (uint idx = li; idx < 16u * 16u * 16u; idx += 128u) {
        uint p_idx = idx >> 4u, ch = idx & 15u, ly = p_idx >> 4u, lx = p_idx & 15u;
        if (ly < 10u && lx < 10u) {
            float v = float(h1_tg[idx]) + float(tg_c1b[ch]);
            h1_tg[idx] = half(v / (1.0f + exp(-v)));
        } else h1_tg[idx] = 0.0h;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    auto t_h1_pad = tensor<threadgroup half, dextents<int, 4>, tensor_inline>(h1_tg, dextents<int, 4>(16, 16, 16, 1));
    auto t_w2 = tensor<device half, dextents<int, 4>, tensor_inline>(w_buf + 880u, dextents<int, 4>(16, 16, 3, 3));
    auto t_h2 = tensor<threadgroup half, dextents<int, 4>, tensor_inline>(h2_tg, dextents<int, 4>(16, 8, 8, 1));
    constexpr auto desc2 = mpp::tensor_ops::convolution2d_descriptor(
        int4(16, 8, 8, 1), int4(16, 16, 16, 1), int2(3, 3),
        mpp::tensor_ops::convolution2d_activation_layout::nhwc,
        mpp::tensor_ops::convolution2d_weights_layout::hwio,
        int2(1, 1), int2(1, 1), 1, true, mpp::tensor_ops::convolution2d_descriptor::mode::multiply);
    mpp::tensor_ops::convolution2d<desc2, execution_simdgroups<4>> op2;
    op2.set_offsets(int2(1, 1));
    op2.run(t_h1_pad, t_w2, t_h2);
    threadgroup_barrier(mem_flags::mem_threadgroup);

    if (li < 64u && tile_valid) {
        uint hbase = p_id * 16u;
        float dr = float(tg_head[64u]), dg = float(tg_head[65u]), db = float(tg_head[66u]);
        for (uint ci = 0u; ci < 16u; ci++) {
            float h = float(h2_tg[hbase + ci]) + float(tg_head[ci]);
            float a = h / (1.0f + exp(-h));
            dr += a * float(tg_head[16u + ci]);
            dg += a * float(tg_head[32u + ci]);
            db += a * float(tg_head[48u + ci]);
        }
        float3 delta = float3(dr, dg, db);
        if (!isfinite(delta.x) || !isfinite(delta.y) || !isfinite(delta.z)) delta = float3(0.0f);
        if (EXTRA_SHARP) delta *= 0.72f;
        uint cy = tile_ly + 3u, cx = tile_lx + 3u;
        float4 c0 = float4(tg_rgb[cy][cx]);
        float3 lo = c0.xyz, hi = c0.xyz;
        for (int dy = -1; dy <= 1; dy++)
            for (int dx = -1; dx <= 1; dx++) {
                float3 nb = float3(tg_rgb[uint(int(cy) + dy)][uint(int(cx) + dx)].xyz);
                lo = min(lo, nb); hi = max(hi, nb);
            }
        float3 rgb = clamp(c0.xyz + delta, lo, hi);
        if (CONVERT) rgb = float3(ref_lin_to_srgb(rgb.x), ref_lin_to_srgb(rgb.y), ref_lin_to_srgb(rgb.z));
        ref_store_pad(dst, p, uint2(uint(tile_gx), uint(tile_gy)), float4(rgb, c0.w));
    }
}
"""


# Part 1 standalone Metal 4.1 PostAaMppNet GPU quality & speedup harness
W52_MPP_HARNESS_M = r"""
#define T4_STANDALONE 1
#include "t_mtl4.h"
#include "nvn_postaa_tex_pkg.h"
#include <mach/mach_time.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int g_checks = 0, g_failed = 0;
#define CHECK(cond, label) do { \
    g_checks++; \
    if (!(cond)) { \
        g_failed++; \
        fprintf(stderr, "FAIL: %s (line %d)\n", (label), __LINE__); \
    } \
} while (0)

typedef struct { uint32_t origin[2], size[2], pad[2], reserved[2]; } AaMppParams;

static double now_ms(void) {
    static mach_timebase_info_data_t tb;
    if (!tb.denom) mach_timebase_info(&tb);
    return (double)mach_absolute_time() * tb.numer / tb.denom / 1e6;
}

static id<MTLComputePipelineState> make_cps(id<MTLLibrary> lib, NSString *name, bool conv, bool sharp) {
    NSError *err = nil;
    MTLFunctionConstantValues *cv = [MTLFunctionConstantValues new];
    [cv setConstantValue:&conv type:MTLDataTypeBool atIndex:0];
    [cv setConstantValue:&sharp type:MTLDataTypeBool atIndex:1];
    MTL4SpecializedFunctionDescriptor *sfd = [MTL4SpecializedFunctionDescriptor new];
    MTL4LibraryFunctionDescriptor *lfd = [MTL4LibraryFunctionDescriptor new];
    lfd.library = lib; lfd.name = name;
    sfd.functionDescriptor = lfd;
    sfd.constantValues = cv;
    MTL4ComputePipelineDescriptor *cpd = [MTL4ComputePipelineDescriptor new];
    cpd.computeFunctionDescriptor = sfd;
    cpd.threadGroupSizeIsMultipleOfThreadExecutionWidth = YES;
    return [t4_comp() newComputePipelineStateWithDescriptor:cpd compilerTaskOptions:nil error:&err];
}

static void eval_aa_scene(float x, float y, float rgb[3]) {
    rgb[0] = 0.14f; rgb[1] = 0.22f; rgb[2] = 0.36f;
    if (y > 0.20f * x + 28.0f) { rgb[0] = 0.86f; rgb[1] = 0.78f; rgb[2] = 0.56f; }
    if (y > -0.75f * x + 130.0f && y < -0.75f * x + 152.0f) { rgb[0] = 0.92f; rgb[1] = 0.28f; rgb[2] = 0.24f; }
    float dx = x - 132.0f, dy = y - 82.0f;
    if (dx * dx + dy * dy < 24.0f * 24.0f) { rgb[0] = 0.18f; rgb[1] = 0.78f; rgb[2] = 0.82f; }
}

// Builds an ~85%-flat/smooth-gradient + ~15%-silhouette-edge frame (representative of a 3D game frame:
// smooth shaded sky/terrain gradients with ~0.02/px luma slope that trip naive 3x3 mx-mn >= 0.035,
// plus crisp diagonal & circular silhouette edges across ~12-14% of 8x8 tiles).
static void fill_game_frame(uint8_t *px, uint32_t w, uint32_t h) {
    for (uint32_t y = 0; y < h; y++) {
        for (uint32_t x = 0; x < w; x++) {
            // Smooth triangle-wave gradient with slope ~0.022/px in sqrt-luma (3x3 mx-mn ~0.044 >= 0.035,
            // while CMAA2 4-neighbor local contrast subtraction yields 0.0 on the entire smooth ramp!)
            float phase = fmodf(((float)x * 0.026f + (float)y * 0.018f), 1.4f);
            float ramp = (phase < 0.7f) ? phase : (1.4f - phase);
            float base = 0.08f + ramp * ramp;   // smooth linear ramp in sqrt-luma space
            float r = base * 0.90f, g = base * 0.96f, b = base * 1.04f;
            // Crisp diagonal & curved silhouette geometry covering ~12-14% of 8x8 tiles
            for (int k = 0; k < 5; k++) {
                float d1 = (float)y - (0.32f * (float)x + (float)h * (0.12f + 0.17f * k));
                if (fabsf(d1) < 2.2f) { r = 0.92f; g = 0.84f; b = 0.56f; }
            }
            for (int k = 0; k < 6; k++) {
                float cx = w * (0.14f + 0.145f * k);
                float cy = h * (0.28f + 0.36f * (k & 1));
                float rad = h * 0.11f;
                float d = hypotf((float)x - cx, (float)y - cy);
                if (fabsf(d - rad) < 2.2f) { r = 0.94f; g = 0.24f; b = 0.20f; }
            }
            size_t o = ((size_t)y * w + x) * 4u;
            px[o + 0] = (uint8_t)lrintf(fminf(fmaxf(r, 0.0f), 1.0f) * 255.0f);
            px[o + 1] = (uint8_t)lrintf(fminf(fmaxf(g, 0.0f), 1.0f) * 255.0f);
            px[o + 2] = (uint8_t)lrintf(fminf(fmaxf(b, 0.0f), 1.0f) * 255.0f);
            px[o + 3] = 255;
        }
    }
}

static void bench_res(
    id<MTLDevice> dev,
    id<MTLComputePipelineState> ps_ref,
    id<MTLComputePipelineState> ps_clr,
    id<MTLComputePipelineState> ps_cls,
    id<MTLComputePipelineState> ps_ind,
    id<MTLBuffer> wbuf,
    uint32_t W, uint32_t H,
    int check_speedup) {
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:W height:H mipmapped:NO];
    td.storageMode = MTLStorageModeShared;
    td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    id<MTLTexture> src_s = [dev newTextureWithDescriptor:td];
    uint8_t *px = (uint8_t *)malloc((size_t)W * H * 4u);
    fill_game_frame(px, W, H);
    [src_s replaceRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0 withBytes:px bytesPerRow:W * 4u];
    free(px);

    // Private textures for authentic GPU bandwidth measurement
    td.storageMode = MTLStorageModePrivate;
    id<MTLTexture> src = [dev newTextureWithDescriptor:td];
    id<MTLTexture> dst = [dev newTextureWithDescriptor:td];
    {
        T4 *cb = t4_begin();
        id<MTL4ComputeCommandEncoder> ce = t4_copy(cb);
        t4_use(cb, src_s); t4_use(cb, src);
        [ce copyFromTexture:src_s sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(W, H, 1)
                  toTexture:src destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
        t4_end(cb, ce);
        t4_wait(cb);
    }

    uint32_t gx = (W + 7u) / 8u, gy = (H + 7u) / 8u, total_tiles = gx * gy;
    uint32_t cgx = (W + 15u) / 16u, cgy = (H + 15u) / 16u;
    id<MTLBuffer> pbuf = [dev newBufferWithLength:64 options:MTLResourceStorageModeShared];
    AaMppParams *pp = (AaMppParams *)pbuf.contents;
    memset(pp, 0, sizeof *pp);
    pp->size[0] = W; pp->size[1] = H;
    id<MTLBuffer> ind_buf = [dev newBufferWithLength:64 options:MTLResourceStorageModeShared];
    id<MTLBuffer> tile_buf = [dev newBufferWithLength:(size_t)total_tiles * 4u options:MTLResourceStorageModePrivate];

    // Warmup + inspect active tile ratio
    const int WARM = 3, NRUN = 12;
    for (int r = 0; r < WARM; r++) {
        T4 *cb = t4_begin();
        id<MTL4ComputeCommandEncoder> ce = t4_compute(cb);
        t4_use(cb, src); t4_use(cb, dst); t4_use(cb, pbuf); t4_use(cb, wbuf); t4_use(cb, ind_buf); t4_use(cb, tile_buf);
        t4_buf(cb, ce, T4_CS, ind_buf, 0, 0);
        [ce setComputePipelineState:ps_clr];
        [ce dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
        [ce barrierAfterEncoderStages:MTLStageDispatch beforeEncoderStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice];
        t4_tex(cb, ce, T4_CS, src, 0); t4_tex(cb, ce, T4_CS, dst, 1);
        t4_buf(cb, ce, T4_CS, pbuf, 0, 0); t4_buf(cb, ce, T4_CS, ind_buf, 0, 1); t4_buf(cb, ce, T4_CS, tile_buf, 0, 2);
        [ce setComputePipelineState:ps_cls];
        [ce dispatchThreadgroups:MTLSizeMake(cgx, cgy, 1) threadsPerThreadgroup:MTLSizeMake(128, 1, 1)];
        [ce barrierAfterEncoderStages:MTLStageDispatch beforeEncoderStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice];
        t4_buf(cb, ce, T4_CS, wbuf, 0, 1);
        [ce setComputePipelineState:ps_ind];
        [ce dispatchThreadgroupsWithIndirectBuffer:ind_buf.gpuAddress threadsPerThreadgroup:MTLSizeMake(128, 1, 1)];
        t4_end(cb, ce);
        t4_wait(cb);
    }
    uint32_t active_tiles = *(const uint32_t *)ind_buf.contents;
    double cull_pct = 100.0 * (1.0 - (double)active_tiles / (double)total_tiles);

    // Warmup W50 reference
    for (int r = 0; r < WARM; r++) {
        T4 *cb = t4_begin();
        id<MTL4ComputeCommandEncoder> ce = t4_compute(cb);
        t4_use(cb, src); t4_use(cb, dst); t4_use(cb, pbuf); t4_use(cb, wbuf);
        t4_tex(cb, ce, T4_CS, src, 0); t4_tex(cb, ce, T4_CS, dst, 1);
        t4_buf(cb, ce, T4_CS, pbuf, 0, 0); t4_buf(cb, ce, T4_CS, wbuf, 0, 1);
        [ce setComputePipelineState:ps_ref];
        [ce dispatchThreadgroups:MTLSizeMake(gx, gy, 1) threadsPerThreadgroup:MTLSizeMake(32, 4, 1)];
        t4_end(cb, ce);
        t4_wait(cb);
    }

    // Measure W50 1-pass ref (NRUN dispatches in one command buffer to eliminate submit overhead)
    double t0 = now_ms();
    {
        T4 *cb = t4_begin();
        id<MTL4ComputeCommandEncoder> ce = t4_compute(cb);
        t4_use(cb, src); t4_use(cb, dst); t4_use(cb, pbuf); t4_use(cb, wbuf);
        t4_tex(cb, ce, T4_CS, src, 0); t4_tex(cb, ce, T4_CS, dst, 1);
        t4_buf(cb, ce, T4_CS, pbuf, 0, 0); t4_buf(cb, ce, T4_CS, wbuf, 0, 1);
        [ce setComputePipelineState:ps_ref];
        for (int r = 0; r < NRUN; r++) {
            [ce dispatchThreadgroups:MTLSizeMake(gx, gy, 1) threadsPerThreadgroup:MTLSizeMake(32, 4, 1)];
            [ce barrierAfterEncoderStages:MTLStageDispatch beforeEncoderStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice];
        }
        t4_end(cb, ce);
        CHECK(t4_wait(cb) == MTLCommandBufferStatusCompleted, "W50 ref bench completed");
    }
    double ref_ms = (now_ms() - t0) / (double)NRUN;

    // Measure W52 2-pass compact indirect
    t0 = now_ms();
    {
        T4 *cb = t4_begin();
        id<MTL4ComputeCommandEncoder> ce = t4_compute(cb);
        t4_use(cb, src); t4_use(cb, dst); t4_use(cb, pbuf); t4_use(cb, wbuf); t4_use(cb, ind_buf); t4_use(cb, tile_buf);
        for (int r = 0; r < NRUN; r++) {
            t4_buf(cb, ce, T4_CS, ind_buf, 0, 0);
            [ce setComputePipelineState:ps_clr];
            [ce dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
            [ce barrierAfterEncoderStages:MTLStageDispatch beforeEncoderStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice];
            t4_tex(cb, ce, T4_CS, src, 0); t4_tex(cb, ce, T4_CS, dst, 1);
            t4_buf(cb, ce, T4_CS, pbuf, 0, 0); t4_buf(cb, ce, T4_CS, ind_buf, 0, 1); t4_buf(cb, ce, T4_CS, tile_buf, 0, 2);
            [ce setComputePipelineState:ps_cls];
            [ce dispatchThreadgroups:MTLSizeMake(cgx, cgy, 1) threadsPerThreadgroup:MTLSizeMake(128, 1, 1)];
            [ce barrierAfterEncoderStages:MTLStageDispatch beforeEncoderStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice];
            t4_buf(cb, ce, T4_CS, wbuf, 0, 1);
            [ce setComputePipelineState:ps_ind];
            [ce dispatchThreadgroupsWithIndirectBuffer:ind_buf.gpuAddress threadsPerThreadgroup:MTLSizeMake(128, 1, 1)];
            [ce barrierAfterEncoderStages:MTLStageDispatch beforeEncoderStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice];
        }
        t4_end(cb, ce);
        CHECK(t4_wait(cb) == MTLCommandBufferStatusCompleted, "W52 2-pass indirect bench completed");
    }
    double ind_ms = (now_ms() - t0) / (double)NRUN;
    double speedup = ref_ms / (ind_ms > 1e-6 ? ind_ms : 1e-6);

    printf("W52-3 PostAA MPP %ux%u: active=%u/%u (culled=%.1f%%) w50_1pass=%.3f ms w52_2pass=%.3f ms speedup=%.2fx\n",
           W, H, active_tiles, total_tiles, cull_pct, ref_ms, ind_ms, speedup);
    CHECK(cull_pct >= 80.0 && cull_pct <= 96.0, "cmaa2_mpp_classify culls 80-96% of flat/gradient tiles");
    if (check_speedup) CHECK(speedup >= 4.0, "2-pass compact indirect achieves >= 4.0x GPU speedup over W50 1-pass");
}

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc < 3) { fprintf(stderr, "usage: harness <cmaa2.metallib> <ref.metallib> [check_speedup]\n"); return 2; }
        int check_speedup = (argc >= 4) ? atoi(argv[3]) : 1;
        t4_init();
        id<MTLDevice> dev = t4_dev();
        NSError *err = nil;
        id<MTLLibrary> lib = [dev newLibraryWithURL:[NSURL fileURLWithPath:@(argv[1])] error:&err];
        id<MTLLibrary> rlib = [dev newLibraryWithURL:[NSURL fileURLWithPath:@(argv[2])] error:&err];
        CHECK(lib != nil && rlib != nil, "load cmaa2 + ref metallibs");
        if (!lib || !rlib) return 1;

        id<MTLComputePipelineState> ps_clr = make_cps(lib, @"cmaa2_mpp_clear_args", false, false);
        id<MTLComputePipelineState> ps_cls = make_cps(lib, @"cmaa2_mpp_classify", false, false);
        id<MTLComputePipelineState> ps_ind = make_cps(lib, @"cmaa2_mpp_aa_indirect", false, false);
        id<MTLComputePipelineState> ps_1p  = make_cps(lib, @"cmaa2_mpp_aa", false, false);
        id<MTLComputePipelineState> ps_ref = make_cps(rlib, @"cmaa2_mpp_aa_w50_ref", false, false);
        CHECK(ps_clr && ps_cls && ps_ind && ps_1p && ps_ref, "compile all MPP PSOs");

        id<MTLBuffer> wbuf = [dev newBufferWithBytes:k_postaa_mpp_weights_fp16 length:sizeof(k_postaa_mpp_weights_fp16) options:MTLResourceStorageModeShared];

        // 1. Quality gate on W50-4 eval_aa_scene (2-pass indirect + parity with upgraded 1-pass cmaa2_mpp_aa)
        const uint32_t TW = 224, TH = 152, CX = 16, CY = 12, CW = 192, CH = 128, PX = 2, PY = 2;
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:TW height:TH mipmapped:NO];
        td.storageMode = MTLStorageModeShared;
        td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        id<MTLTexture> src_tex = [dev newTextureWithDescriptor:td];
        id<MTLTexture> dst_2p  = [dev newTextureWithDescriptor:td];
        id<MTLTexture> dst_1p  = [dev newTextureWithDescriptor:td];

        uint8_t *src_px = (uint8_t *)calloc(TW * TH * 4u, 1);
        float *gt_rgb = (float *)calloc(CW * CH * 3u, sizeof(float));
        float *ali_rgb = (float *)calloc(CW * CH * 3u, sizeof(float));
        for (uint32_t y = 0; y < CH; y++) {
            for (uint32_t x = 0; x < CW; x++) {
                float c1[3]; eval_aa_scene((float)x + 0.5f, (float)y + 0.5f, c1);
                float c8[3] = {0, 0, 0};
                for (int sy = 0; sy < 8; sy++)
                    for (int sx = 0; sx < 8; sx++) {
                        float cs[3]; eval_aa_scene((float)x + (sx + 0.5f) / 8.0f, (float)y + (sy + 0.5f) / 8.0f, cs);
                        c8[0] += cs[0]; c8[1] += cs[1]; c8[2] += cs[2];
                    }
                c8[0] /= 64.0f; c8[1] /= 64.0f; c8[2] /= 64.0f;
                if (x >= 10 && x < 42 && y == 10) {
                    c1[0] = c1[1] = c1[2] = 0.96f;
                    c8[0] = c8[1] = c8[2] = 0.96f;
                }
                for (int c = 0; c < 3; c++) {
                    ali_rgb[(y * CW + x) * 3u + c] = c1[c];
                    gt_rgb[(y * CW + x) * 3u + c] = c8[c];
                }
                size_t o = ((size_t)(CY + y) * TW + (CX + x)) * 4u;
                src_px[o + 0] = (uint8_t)lrintf(c1[0] * 255.0f);
                src_px[o + 1] = (uint8_t)lrintf(c1[1] * 255.0f);
                src_px[o + 2] = (uint8_t)lrintf(c1[2] * 255.0f);
                src_px[o + 3] = 255;
            }
        }
        [src_tex replaceRegion:MTLRegionMake2D(0, 0, TW, TH) mipmapLevel:0 withBytes:src_px bytesPerRow:TW * 4u];

        id<MTLBuffer> pbuf = [dev newBufferWithLength:64 options:MTLResourceStorageModeShared];
        AaMppParams *pp = (AaMppParams *)pbuf.contents;
        pp->origin[0] = CX; pp->origin[1] = CY; pp->size[0] = CW; pp->size[1] = CH; pp->pad[0] = PX; pp->pad[1] = PY;
        uint32_t gx = (CW + 7u) / 8u, gy = (CH + 7u) / 8u;
        id<MTLBuffer> ind_buf = [dev newBufferWithLength:64 options:MTLResourceStorageModeShared];
        id<MTLBuffer> tile_buf = [dev newBufferWithLength:(size_t)(gx * gy) * 4u options:MTLResourceStorageModeShared];

        T4 *cb = t4_begin();
        id<MTL4ComputeCommandEncoder> ce = t4_compute(cb);
        t4_buf(cb, ce, T4_CS, ind_buf, 0, 0);
        [ce setComputePipelineState:ps_clr];
        [ce dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
        [ce barrierAfterEncoderStages:MTLStageDispatch beforeEncoderStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice];
        t4_tex(cb, ce, T4_CS, src_tex, 0); t4_tex(cb, ce, T4_CS, dst_2p, 1);
        t4_buf(cb, ce, T4_CS, pbuf, 0, 0); t4_buf(cb, ce, T4_CS, ind_buf, 0, 1); t4_buf(cb, ce, T4_CS, tile_buf, 0, 2);
        [ce setComputePipelineState:ps_cls];
        [ce dispatchThreadgroups:MTLSizeMake((CW + 15u) / 16u, (CH + 15u) / 16u, 1) threadsPerThreadgroup:MTLSizeMake(128, 1, 1)];
        [ce barrierAfterEncoderStages:MTLStageDispatch beforeEncoderStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice];
        t4_buf(cb, ce, T4_CS, wbuf, 0, 1);
        [ce setComputePipelineState:ps_ind];
        [ce dispatchThreadgroupsWithIndirectBuffer:ind_buf.gpuAddress threadsPerThreadgroup:MTLSizeMake(128, 1, 1)];
        [ce barrierAfterEncoderStages:MTLStageDispatch beforeEncoderStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice];
        // Also run upgraded 1-pass cmaa2_mpp_aa for exact parity check
        t4_tex(cb, ce, T4_CS, dst_1p, 1);
        [ce setComputePipelineState:ps_1p];
        [ce dispatchThreadgroups:MTLSizeMake(gx, gy, 1) threadsPerThreadgroup:MTLSizeMake(32, 4, 1)];
        t4_end(cb, ce);
        CHECK(t4_wait(cb) == MTLCommandBufferStatusCompleted, "quality + parity dispatch completed");

        uint8_t *px2 = (uint8_t *)calloc(TW * TH * 4u, 1);
        uint8_t *px1 = (uint8_t *)calloc(TW * TH * 4u, 1);
        [dst_2p getBytes:px2 bytesPerRow:TW * 4u fromRegion:MTLRegionMake2D(0, 0, TW, TH) mipmapLevel:0];
        [dst_1p getBytes:px1 bytesPerRow:TW * 4u fromRegion:MTLRegionMake2D(0, 0, TW, TH) mipmapLevel:0];

        int max_parity_diff = 0;
        for (uint32_t y = 0; y < CH + PY; y++) {
            for (uint32_t x = 0; x < CW + PX; x++) {
                size_t o = ((size_t)y * TW + x) * 4u;
                for (int c = 0; c < 4; c++) {
                    int d = abs((int)px2[o + c] - (int)px1[o + c]);
                    if (d > max_parity_diff) max_parity_diff = d;
                }
            }
        }
        double mse_ali = 0.0, mse_mpp = 0.0, hud_shift = 0.0;
        int n_hud = 0;
        for (uint32_t y = 2; y < CH - 2; y++) {
            for (uint32_t x = 2; x < CW - 2; x++) {
                const uint8_t *dp = px2 + ((size_t)y * TW + x) * 4u;
                float pr[3] = {dp[0] / 255.0f, dp[1] / 255.0f, dp[2] / 255.0f};
                if (x >= 12 && x < 40 && y == 10) {
                    hud_shift += fabs((double)dp[0] - (double)lrintf(ali_rgb[(y * CW + x) * 3u] * 255.0f));
                    n_hud++;
                } else {
                    for (int c = 0; c < 3; c++) {
                        double da = (double)ali_rgb[(y * CW + x) * 3u + c] - (double)gt_rgb[(y * CW + x) * 3u + c];
                        double dm = (double)pr[c] - (double)gt_rgb[(y * CW + x) * 3u + c];
                        mse_ali += da * da; mse_mpp += dm * dm;
                    }
                }
            }
        }
        double aa_drop = 100.0 * (1.0 - mse_mpp / mse_ali);
        hud_shift /= (double)n_hud;
        int pad_ok = 1;
        for (uint32_t j = 0; j < PX; j++) if (memcmp(px2 + (64u * TW + CW - 1u) * 4u, px2 + (64u * TW + CW + j) * 4u, 4u) != 0) pad_ok = 0;
        for (uint32_t i = 0; i < PY; i++) if (memcmp(px2 + ((CH - 1u) * TW + 64u) * 4u, px2 + ((CH + i) * TW + 64u) * 4u, 4u) != 0) pad_ok = 0;
        if (memcmp(px2 + ((CH - 1u) * TW + CW - 1u) * 4u, px2 + ((CH + 1u) * TW + CW + 1u) * 4u, 4u) != 0) pad_ok = 0;

        printf("W52-3 PostAA MPP quality: ssaa_mse_drop=%.2f%% hud_shift=%.2f/255 pad_ok=%d parity_max_diff=%d\n",
               aa_drop, hud_shift, pad_ok, max_parity_diff);
        CHECK(aa_drop > 40.0, "2-pass compact indirect reduces MSE vs 8x SSAA by > 40%");
        CHECK(hud_shift < 1.5, "2-pass compact indirect preserves crisp 1px HUD stroke (< 1.5/255)");
        CHECK(pad_ok == 1, "2-pass compact indirect populates FX_PAD edges and corner");
        CHECK(max_parity_diff == 0, "2-pass compact indirect matches upgraded 1-pass cmaa2_mpp_aa bit-exactly");

        // 2. GPU speedup benchmarks at 1920x1080 and 2880x1620
        bench_res(dev, ps_ref, ps_clr, ps_cls, ps_ind, wbuf, 1920, 1080, check_speedup);
        bench_res(dev, ps_ref, ps_clr, ps_cls, ps_ind, wbuf, 2880, 1620, check_speedup);

        free(src_px); free(gt_rgb); free(ali_rgb); free(px2); free(px1);
        printf("W52-3 MPP harness: %d passed, %d failed\n", g_checks - g_failed, g_failed);
        return g_failed ? 1 : 0;
    }
}
"""


# Part 2 full NVN host harness: TBDR colour dead-store, g_ft O(1) hash, CallCommands,
# NEON span_has_nonfinite/rb_swap/rgb3_expand, lock-free encode_args_, and RP descriptor ring pool.
W52_NVN_HARNESS_M = r"""
#import <Foundation/Foundation.h>
#define nvn_game_fps nvn_game_fps_mtl_default
#include "../nvn/nvn_mtl.m"
#include "t_mtl4.h"
#undef nvn_game_fps
#define g_ft g_ft_hle
#include "../nvn/hle_nvn.c"
#undef g_ft
#include <sys/mman.h>

uint64_t g_t0_ns;
void *front_metal_layer(void) { return NULL; }
module_t *module_of(const void *p) { (void)p; return NULL; }
module_t *g_mod; int g_nmod;
void svc_thread_dump(void) {}
uint64_t now_ns(void) { return bp_now(); }

static int g_checks = 0, g_failed = 0;
#define CHECK(cond, label) do { \
    g_checks++; \
    if (!(cond)) { \
        g_failed++; \
        fprintf(stderr, "FAIL: %s (line %d)\n", (label), __LINE__); \
    } \
} while (0)

static double ticks_to_ns(uint64_t ticks) {
    static mach_timebase_info_data_t tb;
    if (!tb.denom) mach_timebase_info(&tb);
    return (double)ticks * (double)tb.numer / (double)tb.denom;
}

static _Alignas(16) uint8_t g_cb_mem[64 * 1024];

/* =========================================================================
 * 1. TBDR Transient Colour Dead-Store Elimination (positive & negative controls)
 * ========================================================================= */
static void test_tbdr_color_dead_store(void) {
    NSError *err = nil;
    id<MTLLibrary> lib = t4_lib(@"#include <metal_stdlib>\nusing namespace metal;\n"
                                "vertex float4 v(uint i [[vertex_id]]){const float2 p[3]={float2(-1,-1),float2(3,-1),float2(-1,3)};return float4(p[i%3],0,1);}\n"
                                "fragment float4 f(){return float4(1,0,0,1);}\n", nil, &err);
    CHECK(lib != nil, "TBDR shader compiled");
    NvProg *pr = [NvProg new];
    pr->sh[0] = [NvShader new]; pr->sh[1] = [NvShader new];
    pr->sh[0]->fn = t4_fn(lib, @"v");
    pr->sh[1]->fn = t4_fn(lib, @"f");
    pr->sh[1]->stage = 1; pr->sh[1]->rf.color_known = 1; pr->sh[1]->rf.color_mask = 3;
    prog_t pg = {.serial = nvn_new_serial()};
    serial_put(pg.serial, pr);

    size_t psz = 256 * 1024;
    uint8_t *pm_gpu = mmap(NULL, psz, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
    uint8_t *pm_cpu = mmap(NULL, psz, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
    pool_t p_gpu = {.mem = pm_gpu, .size = psz, .flags = NVN_MEMORY_POOL_FLAGS_CPU_NO_ACCESS | NVN_MEMORY_POOL_FLAGS_GPU_CACHED};
    pool_t p_cpu = {.mem = pm_cpu, .size = psz, .flags = NVN_MEMORY_POOL_FLAGS_CPU_CACHED | NVN_MEMORY_POOL_FLAGS_GPU_CACHED};

    tex_t rt0 = {0}, rt1 = {0}, rt_disp = {0}, rt_cpu = {0};
    tex_t *rts[4] = {&rt0, &rt1, &rt_disp, &rt_cpu};
    id<MTLTexture> mtls[4];
    for (int i = 0; i < 4; i++) {
        rts[i]->magic = MAGIC('T', 'E', 'X', 0);
        rts[i]->serial = nvn_new_serial();
        rts[i]->pool = (i == 3) ? &p_cpu : &p_gpu;
        rts[i]->mem = ((i == 3) ? pm_cpu : pm_gpu) + (size_t)i * 32768u;
        rts[i]->off = (int64_t)i * 32768;
        rts[i]->d = (nvn_texdesc){
            .target = NVN_TEXTURE_TARGET_2D, .format = NVN_FORMAT_RGBA8,
            .width = 64, .height = 64, .depth = 1, .levels = 1, .samples = 1,
            .flags = (i == 2) ? NVN_TEXTURE_FLAGS_DISPLAY : 0
        };
        nvn_tex_layout(&rts[i]->d, &rts[i]->L);
        MTLTextureDescriptor *td = tex_desc(rts[i], 0);
        td.storageMode = MTLStorageModePrivate;
        td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        mtls[i] = [g_dev newTextureWithDescriptor:td];
        res_add(mtls[i]); mtl_tex_init(rts[i]); serial_put(rts[i]->serial, mtls[i]);
    }
    res_commit();

    // Helper macro to run a recorded CB and observe g_dsd_n delta
    NVNcommandBuffer cb = {0};
    #define RUN_CASE(REC_BODY, WANT_DELTA, LABEL) do { \
        CB(&cb)->cur = g_cb_mem; CB(&cb)->end = g_cb_mem + sizeof g_cb_mem; \
        h_nvnCommandBufferBeginRecording(&cb); \
        REC_BODY; \
        uint8_t *lin_ = nvn_rec_linear(h_nvnCommandBufferEndRecording(&cb), NULL); \
        state_reset(); memset(&R, 0, sizeof R); \
        S.ds.dt = S.ds.dw = S.ds.st = 0; S.poly.cull = 0; S.color.blend_en = 0; S.chmask.mask = 0xffff; \
        uint64_t dsd0_ = g_dsd_n; \
        mtl_sub_begin(); mtl_exec(lin_); \
        CHECK(mtl_wait(mtl_sub_commit(), 5000000000ull) && !mtl_last_commit_error(), LABEL " committed"); \
        CHECK((g_dsd_n - dsd0_) == (uint64_t)(WANT_DELTA), LABEL " dsd_n delta"); \
        free(lin_); \
    } while (0)

    const float clr_g[4] = {0, 1, 0, 1};
    const NVNtexture *c0_arr[1] = {(const NVNtexture *)&rt0};
    const NVNtexture *c01_arr[2] = {(const NVNtexture *)&rt0, (const NVNtexture *)&rt1};
    const NVNtexture *cd_arr[1] = {(const NVNtexture *)&rt_disp};
    const NVNtexture *cc_arr[1] = {(const NVNtexture *)&rt_cpu};

    // Positive 1: Single transient GPU-only colour target drawn then pass ends (SetRenderTargets(0)) and overwritten by full unclipped clear
    RUN_CASE({
        h_nvnCommandBufferSetRenderTargets(&cb, 1, c0_arr, NULL, NULL, NULL);
        h_nvnCommandBufferBindProgram(&cb, (const NVNprogram *)&pg, 3);
        h_nvnCommandBufferDrawArrays(&cb, NVN_DRAW_PRIMITIVE_TRIANGLES, 0, 3);
        h_nvnCommandBufferSetRenderTargets(&cb, 0, NULL, NULL, NULL, NULL);
        h_nvnCommandBufferSetRenderTargets(&cb, 1, c0_arr, NULL, NULL, NULL);
        h_nvnCommandBufferClearColor(&cb, 0, clr_g, 0xf);
    }, 1, "positive single-RT full clear eliminates colour store");

    // Positive 2: Dual MRT (c0 + c1) drawn then pass ends and sequentially cleared whole
    RUN_CASE({
        h_nvnCommandBufferSetRenderTargets(&cb, 2, c01_arr, NULL, NULL, NULL);
        h_nvnCommandBufferBindProgram(&cb, (const NVNprogram *)&pg, 3);
        h_nvnCommandBufferDrawArrays(&cb, NVN_DRAW_PRIMITIVE_TRIANGLES, 0, 3);
        h_nvnCommandBufferSetRenderTargets(&cb, 0, NULL, NULL, NULL, NULL);
        h_nvnCommandBufferSetRenderTargets(&cb, 2, c01_arr, NULL, NULL, NULL);
        h_nvnCommandBufferClearColor(&cb, 0, clr_g, 0xf);
        h_nvnCommandBufferClearColor(&cb, 1, clr_g, 0xf);
    }, 2, "positive MRT sequential full clear eliminates both colour stores");

    // Negative 1: Partial scissor before clear -> store MUST be kept
    RUN_CASE({
        h_nvnCommandBufferSetRenderTargets(&cb, 1, c0_arr, NULL, NULL, NULL);
        h_nvnCommandBufferBindProgram(&cb, (const NVNprogram *)&pg, 3);
        h_nvnCommandBufferDrawArrays(&cb, NVN_DRAW_PRIMITIVE_TRIANGLES, 0, 3);
        h_nvnCommandBufferSetRenderTargets(&cb, 0, NULL, NULL, NULL, NULL);
        h_nvnCommandBufferSetRenderTargets(&cb, 1, c0_arr, NULL, NULL, NULL);
        h_nvnCommandBufferSetScissor(&cb, 0, 0, 32, 64);
        h_nvnCommandBufferClearColor(&cb, 0, clr_g, 0xf);
    }, 0, "negative partial scissor keeps colour store");

    // Negative 2: Partial channel mask (0x7 != 0xf) -> store MUST be kept
    RUN_CASE({
        h_nvnCommandBufferSetRenderTargets(&cb, 1, c0_arr, NULL, NULL, NULL);
        h_nvnCommandBufferBindProgram(&cb, (const NVNprogram *)&pg, 3);
        h_nvnCommandBufferDrawArrays(&cb, NVN_DRAW_PRIMITIVE_TRIANGLES, 0, 3);
        h_nvnCommandBufferSetRenderTargets(&cb, 0, NULL, NULL, NULL, NULL);
        h_nvnCommandBufferSetRenderTargets(&cb, 1, c0_arr, NULL, NULL, NULL);
        h_nvnCommandBufferClearColor(&cb, 0, clr_g, 0x7);
    }, 0, "negative partial mask keeps colour store");

    // Negative 3: Intermediate copy/read before clear -> store MUST be kept
    NVNcopyRegion reg = {0, 0, 0, 64, 64, 1};
    RUN_CASE({
        h_nvnCommandBufferSetRenderTargets(&cb, 1, c0_arr, NULL, NULL, NULL);
        h_nvnCommandBufferBindProgram(&cb, (const NVNprogram *)&pg, 3);
        h_nvnCommandBufferDrawArrays(&cb, NVN_DRAW_PRIMITIVE_TRIANGLES, 0, 3);
        h_nvnCommandBufferCopyTextureToTexture(&cb, (const NVNtexture *)&rt0, NULL, &reg, (const NVNtexture *)&rt1, NULL, &reg, 0);
        h_nvnCommandBufferSetRenderTargets(&cb, 1, c0_arr, NULL, NULL, NULL);
        h_nvnCommandBufferClearColor(&cb, 0, clr_g, 0xf);
    }, 0, "negative read-before-clear keeps colour store");

    // Negative 4: DISPLAY/present target -> store MUST be kept
    RUN_CASE({
        h_nvnCommandBufferSetRenderTargets(&cb, 1, cd_arr, NULL, NULL, NULL);
        h_nvnCommandBufferBindProgram(&cb, (const NVNprogram *)&pg, 3);
        h_nvnCommandBufferDrawArrays(&cb, NVN_DRAW_PRIMITIVE_TRIANGLES, 0, 3);
        h_nvnCommandBufferSetRenderTargets(&cb, 0, NULL, NULL, NULL, NULL);
        h_nvnCommandBufferSetRenderTargets(&cb, 1, cd_arr, NULL, NULL, NULL);
        h_nvnCommandBufferClearColor(&cb, 0, clr_g, 0xf);
    }, 0, "negative DISPLAY target keeps colour store");

    // Negative 5: CPU-visible pool -> store MUST be kept
    RUN_CASE({
        h_nvnCommandBufferSetRenderTargets(&cb, 1, cc_arr, NULL, NULL, NULL);
        h_nvnCommandBufferBindProgram(&cb, (const NVNprogram *)&pg, 3);
        h_nvnCommandBufferDrawArrays(&cb, NVN_DRAW_PRIMITIVE_TRIANGLES, 0, 3);
        h_nvnCommandBufferSetRenderTargets(&cb, 0, NULL, NULL, NULL, NULL);
        h_nvnCommandBufferSetRenderTargets(&cb, 1, cc_arr, NULL, NULL, NULL);
        h_nvnCommandBufferClearColor(&cb, 0, clr_g, 0xf);
    }, 0, "negative CPU-visible pool keeps colour store");

    #undef RUN_CASE
    for (int i = 0; i < 4; i++) mtl_tex_release(rts[i]);
    serial_del(pg.serial);
    munmap(pm_gpu, psz); munmap(pm_cpu, psz);
}

/* =========================================================================
 * 2. g_ft O(1) Serial Hash Table (4,096 ops + swap-erase + drop_pool) & CallCommands
 * ========================================================================= */
static void test_gft_hash_and_callcommands(void) {
    enum { N = 4096 };
    pool_t pools[4];
    memset(pools, 0, sizeof pools);
    static uint8_t dummy_mem[N * 64];
    for (int p = 0; p < 4; p++) {
        pools[p].mem = dummy_mem + (size_t)p * (N * 16);
        pools[p].size = N * 16;
        pools[p].flags = NVN_MEMORY_POOL_FLAGS_CPU_CACHED;
    }

    // Drain any prior g_ft entries
    pthread_mutex_lock(&g_ft_mu);
    while (g_nft) ft_erase_locked(0);
    pthread_mutex_unlock(&g_ft_mu);

    // Direct O(1) hash + swap-erase + drop_pool stress (independent of DM_GAME_TEX_FLUSH_UPLOAD profile bit)
    uint8_t alive[N];
    memset(alive, 0, sizeof alive);
    uint64_t base_ser = 9000000ull;

    pthread_mutex_lock(&g_ft_mu);
    for (int i = 0; i < N; i++) {
        flush_tex f; memset(&f, 0, sizeof f);
        f.mem = dummy_mem + (size_t)i * 64u;
        f.size = 64;
        f.t.serial = base_ser + (uint64_t)i;
        f.t.pool = &pools[i & 3];
        if (g_nft == g_cft && !(g_ft_hle = realloc(g_ft_hle, (g_cft = g_cft ? 2 * g_cft : 1024) * sizeof *g_ft_hle))) abort();
        size_t idx = g_nft;
        g_ft_hle[idx] = f;
        ft_ht_put_locked(f.t.serial, idx);
        __atomic_store_n(&g_nft, idx + 1, __ATOMIC_RELEASE);
        alive[i] = 1;
    }
    int ok_all = 1;
    for (int i = 0; i < N; i++) {
        size_t pos = ft_ht_find_locked(base_ser + (uint64_t)i);
        if (pos >= g_nft || g_ft_hle[pos].t.serial != base_ser + (uint64_t)i) ok_all = 0;
    }
    CHECK(ok_all && g_nft == N, "g_ft hash finds all 4,096 inserted serials");

    // Benchmark O(1) hash lookup vs O(N) linear scan across 4,096 entries
    uint64_t t0 = mach_absolute_time();
    size_t acc_h = 0;
    for (int r = 0; r < 10; r++)
        for (int i = 0; i < N; i++) acc_h += ft_ht_find_locked(base_ser + (uint64_t)((i * 2654435761u) & (N - 1)));
    uint64_t dt_h = mach_absolute_time() - t0;

    t0 = mach_absolute_time();
    size_t acc_l = 0;
    for (int r = 0; r < 10; r++)
        for (int i = 0; i < N; i++) {
            uint64_t s = base_ser + (uint64_t)((i * 2654435761u) & (N - 1));
            for (size_t k = 0; k < g_nft; k++) if (g_ft_hle[k].t.serial == s) { acc_l += k; break; }
        }
    uint64_t dt_l = mach_absolute_time() - t0;
    double ns_h = ticks_to_ns(dt_h) / (double)(10 * N);
    double ns_l = ticks_to_ns(dt_l) / (double)(10 * N);
    printf("W52-3 g_ft 4096-entry lookup: linear=%.1f ns/op hash=%.1f ns/op speedup=%.1fx (parity=%d)\n",
           ns_l, ns_h, ns_l / (ns_h > 0.01 ? ns_h : 0.01), acc_h == acc_l);
    CHECK(acc_h == acc_l, "g_ft hash lookup matches linear scan index-for-index");
    CHECK(ns_l / (ns_h > 0.01 ? ns_h : 0.01) >= 20.0, "g_ft O(1) hash is >= 20x faster than linear scan at N=4096");

    // Interleaved front/middle/tail swap-erases (delete every 3rd entry)
    for (int i = 0; i < N; i += 3) {
        size_t pos = ft_ht_find_locked(base_ser + (uint64_t)i);
        if (pos >= g_nft || g_ft_hle[pos].t.serial != base_ser + (uint64_t)i) ok_all = 0;
        else { ft_erase_locked(pos); alive[i] = 0; }
    }
    // Drop pool 1 & pool 3 (same loop as ft_drop_pool)
    for (size_t i = 0; i < g_nft;) {
        if (g_ft_hle[i].t.pool == &pools[1] || g_ft_hle[i].t.pool == &pools[3]) {
            uint64_t d = g_ft_hle[i].t.serial - base_ser;
            alive[d] = 0;
            ft_erase_locked(i);
        } else i++;
    }
    // Verify EVERY remaining and erased serial against oracle
    size_t expected = 0;
    for (int i = 0; i < N; i++) {
        size_t pos = ft_ht_find_locked(base_ser + (uint64_t)i);
        if (alive[i]) {
            expected++;
            if (pos >= g_nft || g_ft_hle[pos].t.serial != base_ser + (uint64_t)i) ok_all = 0;
        } else {
            if (pos != SIZE_MAX) ok_all = 0;
        }
    }
    CHECK(ok_all && g_nft == expected, "g_ft hash 100% coherent after swap-erases + drop_pool");

    // Drain rest to 0 and verify empty fast path
    while (g_nft) ft_erase_locked(0);
    pthread_mutex_unlock(&g_ft_mu);
    CHECK(__atomic_load_n(&g_nft, __ATOMIC_ACQUIRE) == 0, "g_ft drained to 0");
    CHECK(nvn_ft_tracked(base_ser) == 0, "nvn_ft_tracked fast-empty returns 0");

    // Multi-piece CallCommands batch flush check
    static _Alignas(16) uint8_t sub_mem1[4096], sub_mem2[4096], main_mem[4096];
    NVNcommandBuffer sub = {0}, main_cb = {0};
    CB(&sub)->cur = sub_mem1; CB(&sub)->end = sub_mem1 + sizeof sub_mem1;
    h_nvnCommandBufferBeginRecording(&sub);
    h_nvnCommandBufferSetScissor(&sub, 1, 2, 30, 40);
    // Force a second piece by adding command memory mid-recording
    h_nvnCommandBufferAddCommandMemory(&sub, NULL, (ptrdiff_t)0, 0);
    CB(&sub)->cur = sub_mem2; CB(&sub)->end = sub_mem2 + sizeof sub_mem2; CB(&sub)->chunk = sub_mem2;
    h_nvnCommandBufferSetScissor(&sub, 5, 6, 70, 80);
    NVNcommandHandle h_sub = h_nvnCommandBufferEndRecording(&sub);

    CB(&main_cb)->cur = main_mem; CB(&main_cb)->end = main_mem + sizeof main_mem;
    h_nvnCommandBufferBeginRecording(&main_cb);
    h_nvnCommandBufferCallCommands(&main_cb, 1, &h_sub);
    CHECK(CB(&main_cb)->ctl_q[1] == 0, "CallCommands leaves ctl_q[1] == 0 after hoisted batch flush");
    NVNcommandHandle h_main = h_nvnCommandBufferEndRecording(&main_cb);
    size_t lin_len = 0;
    uint8_t *lin = nvn_rec_linear(h_main, &lin_len);
    int n_sc = 0;
    for (size_t off = 0; off + 8 <= lin_len; ) {
        op_hdr oh; memcpy(&oh, lin + off, 8);
        if (oh.op == OP_SCISSOR) n_sc++;
        if (oh.op == OP_END || !oh.size) break;
        off += oh.size;
    }
    free(lin);
    CHECK(n_sc >= 1, "CallCommands preserved secondary command pieces");
}

/* =========================================================================
 * 3. NEON span_has_nonfinite (all 65,536 FP16 + FP32 + R11G11B10F),
 *    NEON rb_swap_rows & rgb3_expand_rows
 * ========================================================================= */
static int scalar_span_nonfinite(const uint8_t *p, size_t n, MTLPixelFormat pf) {
    if (pf == MTLPixelFormatRG11B10Float) {
        for (size_t i = 0; i + 4 <= n; i += 4) {
            uint32_t v; memcpy(&v, p + i, 4);
            if (((v >> 6) & 31) == 31 || ((v >> 17) & 31) == 31 || ((v >> 27) & 31) == 31) return 1;
        }
        return 0;
    }
    if (storage_float_size(pf) == 2) {
        for (size_t i = 0; i + 2 <= n; i += 2) {
            uint16_t v; memcpy(&v, p + i, 2);
            if ((v & 0x7c00) == 0x7c00) return 1;
        }
        return 0;
    }
    for (size_t i = 0; i + 4 <= n; i += 4) {
        uint32_t v; memcpy(&v, p + i, 4);
        if ((v & 0x7f800000) == 0x7f800000) return 1;
    }
    return 0;
}

static void test_neon_kernels(void) {
    // 3a. Exhaustive all 65,536 FP16 bit patterns across every lane position 0..17
    MTLPixelFormat pf16 = MTLPixelFormatRGBA16Float;
    uint16_t buf16[20];
    int fp16_ok = 1;
    for (uint32_t v = 0; v < 65536u; v++) {
        int want = ((v & 0x7c00u) == 0x7c00u) ? 1 : 0;
        size_t pos = v % 18u;
        memset(buf16, 0, sizeof buf16);
        buf16[pos] = (uint16_t)v;
        int got = span_has_nonfinite((const uint8_t *)buf16, (pos + 1u + ((v >> 8) & 1u)) * 2u, &pf16);
        int got_full = span_has_nonfinite((const uint8_t *)buf16, 36, &pf16);
        if (got != want || got_full != want) { fp16_ok = 0; break; }
    }
    CHECK(fp16_ok, "NEON span_has_nonfinite bit-exact across all 65,536 FP16 bit patterns");

    // 3b. FP32 edge cases across lanes 0..9
    MTLPixelFormat pf32 = MTLPixelFormatRGBA32Float;
    const uint32_t f32_cases[] = {
        0x00000000u, 0x80000000u, 0x00000001u, 0x3f800000u, 0x7f7fffffu, 0xff7fffffu,
        0x7f800000u, 0xff800000u, 0x7fc00000u, 0x7f800001u, 0xffffffffu
    };
    int fp32_ok = 1;
    for (size_t c = 0; c < sizeof(f32_cases) / sizeof(f32_cases[0]); c++) {
        for (size_t pos = 0; pos < 10; pos++) {
            uint32_t b32[10] = {0};
            b32[pos] = f32_cases[c];
            int want = scalar_span_nonfinite((const uint8_t *)b32, 40, pf32);
            int got = span_has_nonfinite((const uint8_t *)b32, 40, &pf32);
            if (got != want) fp32_ok = 0;
        }
    }
    CHECK(fp32_ok, "NEON span_has_nonfinite bit-exact across FP32 edge cases");

    // 3c. RG11B10F edge cases across all 3 channels (R/G/B exp 30 vs 31) and lanes 0..7
    MTLPixelFormat pf11 = MTLPixelFormatRG11B10Float;
    const uint32_t f11_cases[] = {
        0x00000000u,
        (30u << 6) | (30u << 17) | (30u << 27) | 0x3fu | (0x3fu << 11) | (0x1fu << 22), // max finite all 3 ch
        (31u << 6), (31u << 6) | 1u,          // R inf / NaN
        (31u << 17), (31u << 17) | (1u << 11), // G inf / NaN
        (31u << 27), (31u << 27) | (1u << 22), // B inf / NaN
    };
    int f11_ok = 1;
    for (size_t c = 0; c < sizeof(f11_cases) / sizeof(f11_cases[0]); c++) {
        for (size_t pos = 0; pos < 8; pos++) {
            uint32_t b11[8] = {0};
            b11[pos] = f11_cases[c];
            int want = scalar_span_nonfinite((const uint8_t *)b11, 32, pf11);
            int got = span_has_nonfinite((const uint8_t *)b11, 32, &pf11);
            if (got != want) f11_ok = 0;
        }
    }
    CHECK(f11_ok, "NEON span_has_nonfinite bit-exact across RG11B10F edge cases");

    // Throughput bench on 1 MiB finite FP16 buffer
    size_t bsz = 1u << 20;
    uint8_t *big = (uint8_t *)calloc(bsz, 1);
    uint64_t t0 = mach_absolute_time();
    int acc = 0;
    for (int r = 0; r < 64; r++) acc += span_has_nonfinite(big, bsz, &pf16);
    double gb_s = ((double)bsz * 64.0) / ticks_to_ns(mach_absolute_time() - t0);
    printf("W52-3 NEON span_has_nonfinite (FP16 1 MiB): %.1f GB/s (acc=%d)\n", gb_s, acc);
    free(big);

    // 3d. NEON rb_swap_rows (shifts 4, 10, 11) and rgb3_expand_rows (comp 1, 2, 4)
    int rb_ok = 1;
    const int shifts[3] = {4, 10, 11};
    for (int si = 0; si < 3; si++) {
        int sh = shifts[si];
        uint16_t m = (uint16_t)(31u | 31u << sh);
        for (size_t w = 1; w <= 37; w++) {
            uint16_t got[40], ref[40];
            for (size_t i = 0; i < w; i++) got[i] = ref[i] = (uint16_t)(i * 0x1357u + 0x2468u);
            rb_swap_rows((uint8_t *)got, w * 2, 1, 1, w * 2, w * 2, sh);
            for (size_t i = 0; i < w; i++) {
                if (sh == 4) ref[i] = (uint16_t)(ref[i] << 12 | (ref[i] & 0xf0u) << 4 | (ref[i] >> 4 & 0xf0u) | ref[i] >> 12);
                else ref[i] = (uint16_t)((ref[i] & ~m) | (ref[i] & 31u) << sh | (ref[i] >> sh & 31u));
            }
            if (memcmp(got, ref, w * 2) != 0) rb_ok = 0;
        }
    }
    CHECK(rb_ok, "NEON rb_swap_rows bit-exact across shifts 4/10/11 and widths 1..37");

    int rgb3_ok = 1;
    const int comps[3] = {1, 2, 4};
    for (int ci = 0; ci < 3; ci++) {
        int comp = comps[ci];
        uint32_t one = comp == 1 ? 0xFFu : comp == 2 ? 0x3C00u : 0x3F800000u;
        for (size_t w = 1; w <= 37; w++) {
            uint8_t got[37 * 16], ref[37 * 16];
            for (size_t i = 0; i < w * 3 * (size_t)comp; i++) got[i] = ref[i] = (uint8_t)((i * 37u + 11u) & 0xffu);
            rgb3_expand_rows(got, w, 1, 1, w * 4 * (size_t)comp, w * 4 * (size_t)comp, comp, one);
            for (size_t x = w; x-- > 0; ) {
                if (comp == 4) { uint32_t *q = (uint32_t *)ref; uint32_t a = q[3*x], b = q[3*x+1], c = q[3*x+2]; q[4*x]=a; q[4*x+1]=b; q[4*x+2]=c; q[4*x+3]=one; }
                else if (comp == 2) { uint16_t *q = (uint16_t *)ref; uint16_t a = q[3*x], b = q[3*x+1], c = q[3*x+2]; q[4*x]=a; q[4*x+1]=b; q[4*x+2]=c; q[4*x+3]=(uint16_t)one; }
                else { uint8_t a = ref[3*x], b = ref[3*x+1], c = ref[3*x+2]; ref[4*x]=a; ref[4*x+1]=b; ref[4*x+2]=c; ref[4*x+3]=(uint8_t)one; }
            }
            if (memcmp(got, ref, w * 4 * (size_t)comp) != 0) rgb3_ok = 0;
        }
    }
    CHECK(rgb3_ok, "NEON rgb3_expand_rows bit-exact across comp 1/2/4 and widths 1..37");
}

/* =========================================================================
 * 4. Lock-free g_bl_live encode_args_ + 64-slot MTL4RenderPassDescriptor pool
 * ========================================================================= */
static void test_encode_args_lockfree_and_rp_pool(void) {
    mtl_sub_begin();
    state_reset();

    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:32 height:32 mipmapped:NO];
    td.storageMode = MTLStorageModePrivate;
    td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    id<MTLTexture> t1 = [g_dev newTextureWithDescriptor:td];
    id<MTLTexture> t2 = [g_dev newTextureWithDescriptor:td];
    id<MTLTexture> rt = [g_dev newTextureWithDescriptor:td];
    res_add(t1); res_add(t2); res_add(rt); res_commit();

    rmu_lock();
    if (g_ntreg < 8) {
        g_treg = realloc(g_treg, 8 * sizeof *g_treg);
        memset(g_treg + g_ntreg, 0, (size_t)(8 - g_ntreg) * sizeof *g_treg);
        g_ntreg = 8;
    }
    uint64_t ep_t = treg_ep();
    g_treg[1].ok = 1; g_treg[1].t.serial = 52001; g_treg[1].t.d.width = 32;
    g_treg[1].view = (void *)CFBridgingRetain(t1); g_treg[1].view_rid = t1.gpuResourceID._impl;
    g_treg[1].view_tt = (uint8_t)MTLTextureType2D; g_treg[1].view_pf = (uint16_t)MTLPixelFormatRGBA8Unorm; g_treg[1].view_ser = ep_t;
    g_treg[2].ok = 1; g_treg[2].t.serial = 52002; g_treg[2].t.d.width = 32;
    g_treg[2].view = (void *)CFBridgingRetain(t2); g_treg[2].view_rid = t2.gpuResourceID._impl;
    g_treg[2].view_tt = (uint8_t)MTLTextureType2D; g_treg[2].view_pf = (uint16_t)MTLPixelFormatRGBA8Unorm; g_treg[2].view_ser = ep_t;
    os_unfair_lock_unlock(&g_rmu);

    // Shader with 12 unrelated UBOs + 2 TEX bindings -> pk_tex_idx has only 2 entries!
    NvShader *sh = [NvShader new];
    sh->stage = 1; sh->arg_len = 16 * 8; sh->rf.nb = 14; sh->rf.abi = 0;
    for (int i = 0; i < 12; i++) sh->rf.b[i] = (nvn_rbind){.kind = NVN_RB_CBUF, .reg = (uint8_t)i, .aid = (uint16_t)i};
    sh->rf.b[12] = (nvn_rbind){.kind = NVN_RB_TEX, .reg = 0, .aid = 12, .dtt = (uint8_t)MTLTextureType2D, .dpf = NVN_DPF_FLOAT};
    sh->rf.b[13] = (nvn_rbind){.kind = NVN_RB_TEX, .reg = 1, .aid = 13, .dtt = (uint8_t)MTLTextureType2D, .dpf = NVN_DPF_FLOAT};
    sh_lists(sh);
    CHECK(sh->pk_tex_n == 2 && sh->pk_ts_n == 2, "sh_lists builds compact pk_tex_idx (2 of 14 bindings)");

    MTL4RenderPassDescriptor *rpd = rp_desc_take();
    rpd.colorAttachments[0].texture = rt;
    rpd.colorAttachments[0].loadAction = MTLLoadActionClear;
    rpd.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTL4RenderCommandEncoder> re = [g_cb renderCommandEncoderWithDescriptor:rpd];
    rp_desc_put(rpd);
    g_enc = re; g_pass.serial = 700; g_pass.samples = 1; g_fb_n = 0;

    // Prime g_bl_live with tid 1 & 2 on slots 0 & 1
    S.tex[1][0] = 1; S.tex[1][1] = 2;
    encode_args_(re, sh, 1, 0);
    S.tex[1][0] = 2; S.tex[1][1] = 1;
    args_dirty_pk(1, AW_TEX, PK_TEX, 3ull, 0);
    encode_args_(re, sh, 1, 0);

    // Now alternate slot 0 between 1 and 2 (both warm in g_bl_live? slot 0 has last seen 2; warm slot 0 with 1 & check skips)
    uint64_t skip0 = g_bl_live_rmu_skips;
    // Re-encode with identical warm cache on cross-pass (PK_TEX on slot 1 unchanged? Toggle slot 0 -> miss once, then re-bind same -> hit!)
    S.tex[1][0] = 2; S.tex[1][1] = 1;
    sh->ab_buf = nil;
    encode_args_(re, sh, 1, 0);   // both slots hit g_bl_live -> 0 rmu_lock!
    CHECK(g_bl_live_rmu_skips == skip0 + 1, "warm encode_args_ skips rmu_lock on 100% g_bl_live hits");

    uint64_t t0 = mach_absolute_time();
    const int NENC = 10000;
    for (int i = 0; i < NENC; i++) {
        sh->ab_buf = nil;
        encode_args_(re, sh, 1, 0);
    }
    double ns_enc = ticks_to_ns(mach_absolute_time() - t0) / (double)NENC;
    printf("W52-3 encode_args_ lock-free g_bl_live hit: %.1f ns/encode (rmu_skips=+%llu)\n",
           ns_enc, (unsigned long long)(g_bl_live_rmu_skips - skip0));
    CHECK(g_bl_live_rmu_skips >= skip0 + NENC, "all 10,000 warm encodes skipped rmu_lock");

    g_enc = nil;
    [re endEncoding];
    rmu_lock();
    CFRelease(g_treg[1].view); g_treg[1] = (treg_t){0};
    CFRelease(g_treg[2].view); g_treg[2] = (treg_t){0};
    os_unfair_lock_unlock(&g_rmu);
    CHECK(mtl_wait(mtl_sub_commit(), 5000000000ull) && !mtl_last_commit_error(), "encode_args_ sub committed");

    // 64-slot MTL4RenderPassDescriptor ring pool exercise (100 render passes alternating MRTs & depth/stencil)
    tex_t trt = {.magic = MAGIC('T', 'E', 'X', 0), .serial = nvn_new_serial()};
    trt.d = (nvn_texdesc){.target = NVN_TEXTURE_TARGET_2D, .format = NVN_FORMAT_RGBA8, .width = 32, .height = 32, .depth = 1, .levels = 1, .samples = 1};
    nvn_tex_layout(&trt.d, &trt.L);
    id<MTLTexture> tmt = [g_dev newTextureWithDescriptor:td];
    res_add(tmt); res_commit(); mtl_tex_init(&trt); serial_put(trt.serial, tmt);

    uint64_t h0 = atomic_load(&g_rp_pool_hits), p0 = atomic_load(&g_rp_pool_puts);
    mtl_sub_begin();
    state_reset(); memset(&R, 0, sizeof R);
    for (int i = 0; i < 100; i++) {
        R.has_rt = 1; R.rt.n = 1; R.rt.color[0] = &trt; R.rt.depth = NULL;
        R.clear_c[0] = 1; R.cc[0] = MTLClearColorMake((double)(i & 1), 0.25, 0.5, 1.0);
        id<MTL4RenderCommandEncoder> en = rp_begin_ex_(1);
        CHECK(en != nil, "pooled rp_begin_ex_ succeeded");
        rp_end();
    }
    CHECK(mtl_wait(mtl_sub_commit(), 5000000000ull) && !mtl_last_commit_error(), "100 pooled render passes committed cleanly");
    uint64_t dh = atomic_load(&g_rp_pool_hits) - h0, dp = atomic_load(&g_rp_pool_puts) - p0;
    printf("W52-3 RP descriptor ring pool (enc_thread=%d): hits=%llu puts=%llu\n",
           rec_on(), (unsigned long long)dh, (unsigned long long)dp);
    CHECK(dh >= 90 && dp >= 90, "MTL4RenderPassDescriptor ring pool achieved >= 90% reuse");
    mtl_tex_release(&trt);
}

int main(void) {
    @autoreleasepool {
        mtl_init();
        test_tbdr_color_dead_store();
        test_gft_hash_and_callcommands();
        test_neon_kernels();
        test_encode_args_lockfree_and_rp_pool();
        mtl_drain();
        printf("W52-3 NVN harness: %d passed, %d failed\n", g_checks - g_failed, g_failed);
        fflush(stdout);
        return g_failed ? 1 : 0;
    }
}
"""


class TestW52NvnTbdrMppDietStatic(unittest.TestCase):
    def test_pure_lf_and_static_contracts(self) -> None:
        owned = [CMAA2_METAL, NVN_MTL_M, HLE_NVN_C, NVN_REC_H, THIS_TEST]
        for p in owned:
            self.assertTrue(p.exists(), f"missing {p}")
            self.assertEqual(p.read_bytes().count(b"\r"), 0, f"CR found in {p}")

        msl = CMAA2_METAL.read_text(encoding="utf-8")
        self.assertIn("kernel void cmaa2_mpp_clear_args(", msl)
        self.assertIn("kernel void cmaa2_mpp_classify(", msl)
        self.assertIn("kernel void cmaa2_mpp_aa_indirect(", msl)
        self.assertIn("kernel void cmaa2_mpp_aa(", msl)
        self.assertIn("threadgroup half h1_tg[16 * 16 * 16];", msl)
        self.assertIn("fast::exp(", msl)
        self.assertIn("simd_shuffle_xor(", msl)
        self.assertNotIn("pow(", msl.split("kernel void cmaa2_mpp_clear_args(", 1)[1])

        mtl = NVN_MTL_M.read_text(encoding="utf-8")
        self.assertIn("g_aa_mpp_cls_ps[2]", mtl)
        self.assertIn("g_aa_mpp_clr_ps", mtl)
        self.assertIn("enum { RP_DESC_POOL_N = 64 };", mtl)
        self.assertIn("rp_desc_take(", mtl)
        self.assertIn("rp_desc_put(", mtl)
        self.assertIn("up_shared_alloc(", mtl)
        self.assertIn("g_bl_live_rmu_skips", mtl)
        self.assertIn("pk_ts_idx", mtl)
        self.assertIn("int csd = !t->depth && t->dse", mtl)
        # DM_POST_AA_MPP default stays 0 on macOS (1 on iPhone once W53-3 lands)
        m_aa = mtl.split("static int aa_mpp_on(void) {", 1)[1].split("}", 1)[0]
        self.assertRegex(
            m_aa,
            r"\breturn\s+(?:0|\(?TARGET_OS_IPHONE(?:\s*&&\s*!TARGET_OS_MACCATALYST)?\)?\s*\?\s*1\s*:\s*0);",
        )

        hle = HLE_NVN_C.read_text(encoding="utf-8")
        self.assertIn("ft_hent", hle)
        self.assertIn("ft_ht_find_locked(", hle)
        self.assertIn("ft_ht_del_locked(", hle)
        self.assertIn("ft_ht_update_locked(", hle)
        self.assertIn("while (ctl_next(&it, &v)) if (ctl_kind(v) == CTL_SYNC || ctl_len(v)) ctl_push(o, v);", hle)

        rec = NVN_REC_H.read_text(encoding="utf-8")
        self.assertIn("if (a[1]) rp_desc_put(pd);", rec)
        self.assertIn("rec_begin_rp_pooled(", rec)


@unittest.skipUnless(sys.platform == "darwin", "Metal 4.1 + ARM64 hardware verification requires macOS Apple Silicon")
class TestW52NvnTbdrMppDietDarwin(unittest.TestCase):
    def test_postaa_mpp_2pass_quality_and_speedup(self) -> None:
        with tempfile.TemporaryDirectory(prefix="w52_mpp_") as td:
            tdir = Path(td)
            air_new = tdir / "cmaa2.air"
            mlib_new = tdir / "cmaa2.metallib"
            src_ref = tdir / "ref.metal"
            air_ref = tdir / "ref.air"
            mlib_ref = tdir / "ref.metallib"
            src_m = tdir / "harness_mpp.m"
            exe = tdir / "harness_mpp"

            src_ref.write_text(W50_REF_KERNEL_MSL, encoding="utf-8", newline="\n")
            src_m.write_text(W52_MPP_HARNESS_M, encoding="utf-8", newline="\n")

            subprocess.run(["xcrun", "-sdk", "macosx", "metal", "-std=metal4.1", "-c", str(CMAA2_METAL), "-o", str(air_new)], check=True)
            subprocess.run(["xcrun", "-sdk", "macosx", "metallib", str(air_new), "-o", str(mlib_new)], check=True)
            subprocess.run(["xcrun", "-sdk", "macosx", "metal", "-std=metal4.1", "-c", str(src_ref), "-o", str(air_ref)], check=True)
            subprocess.run(["xcrun", "-sdk", "macosx", "metallib", str(air_ref), "-o", str(mlib_ref)], check=True)
            subprocess.run(
                [
                    "clang", "-fobjc-arc", "-O2", "-Wall", "-Wextra",
                    f"-I{NVN_DIR}", f"-I{GFX_TESTS_DIR}",
                    str(src_m), "-framework", "Foundation", "-framework", "Metal",
                    "-o", str(exe),
                ],
                check=True,
            )

            # 1) Clean -O2 GPU timing + quality + speedup >= 4.0x
            env_o2 = dict(os.environ)
            env_o2.pop("MTL_DEBUG_LAYER", None)
            res_o2 = subprocess.run([str(exe), str(mlib_new), str(mlib_ref), "1"], env=env_o2, capture_output=True, text=True)
            if res_o2.stdout:
                sys.stdout.write("\n[W52-3 MPP O2]\n" + res_o2.stdout)
                sys.stdout.flush()
            self.assertEqual(res_o2.returncode, 0, f"MPP O2 failed:\nSTDOUT:\n{res_o2.stdout}\nSTDERR:\n{res_o2.stderr}")
            self.assertIn("0 failed", res_o2.stdout)

            # 2) Metal API validation layer run (MTL_DEBUG_LAYER=1)
            env_val = dict(os.environ, MTL_DEBUG_LAYER="1")
            res_val = subprocess.run([str(exe), str(mlib_new), str(mlib_ref), "0"], env=env_val, capture_output=True, text=True)
            self.assertEqual(res_val.returncode, 0, f"MPP MTL_DEBUG_LAYER=1 failed:\nSTDOUT:\n{res_val.stdout}\nSTDERR:\n{res_val.stderr}")
            self.assertIn("0 failed", res_val.stdout)

    def test_nvn_tbdr_gft_neon_and_rp_pool(self) -> None:
        game = os.environ.get("GAME") or os.environ.get("DM_GAME") or "0400486024DEC000"
        env = dict(os.environ, GAME=game)
        subprocess.run(["make", "-s", "-C", str(HOST_DIR), "game_profile", "host_msl", f"GAME={game}"], check=True, env=env)
        subprocess.run(["make", "-s", "-C", str(GFX_TESTS_DIR), "zstddeclib.o", f"GAME={game}"], check=True, env=env)

        game_h_dir = HOST_DIR / "gen" / game
        msl_h_dir = HOST_DIR / "gen" / "msl-macosx"
        zstd_obj = GFX_TESTS_DIR / "zstddeclib.o"

        gfx_srcs = []
        for pat in ("*.c", "*.m", "*.S"):
            for p in sorted(NVN_DIR.glob(pat)):
                if p.name in ("hle_nvn.c", "nvn_mtl.m"):
                    continue
                gfx_srcs.append(str(p))
            for p in sorted(TEX_DIR.glob(pat)):
                gfx_srcs.append(str(p))

        with tempfile.TemporaryDirectory(prefix="w52_nvn_") as td:
            tdir = Path(td)
            src_m = tdir / "t_w52_nvn.m"
            exe = tdir / "t_w52_nvn"
            src_m.write_text(W52_NVN_HARNESS_M, encoding="utf-8", newline="\n")
            cmd = [
                "clang", "-O2", "-g", "-Wall", "-Wno-unused-function", "-fobjc-arc", "-DDM_ZSTD=1",
                f"-I{GFX_TESTS_DIR}", f"-I{ZSTD_DIR}", f"-I{NVN_DIR / 'include'}",
                f"-I{game_h_dir}", f"-I{msl_h_dir}",
                "-o", str(exe), str(src_m),
                str(HOST_DIR / "crash.c"), str(HOST_DIR / "hle_bigstack.c"),
                str(GFX_TESTS_DIR / "t_host_stubs.c"), str(zstd_obj), *gfx_srcs,
                "-framework", "Metal", "-framework", "MetalFX", "-framework", "Foundation",
                "-framework", "IOKit", "-framework", "QuartzCore", "-framework", "ImageIO",
                "-framework", "CoreGraphics", "-framework", "UniformTypeIdentifiers",
            ]
            comp = subprocess.run(cmd, capture_output=True, text=True)
            self.assertEqual(comp.returncode, 0, f"W52 NVN compile failed:\n{comp.stderr}")

            # Run under BOTH DM_NVN_ENC_THREAD=0 and DM_NVN_ENC_THREAD=1 with MTL_DEBUG_LAYER=1!
            for enc_th in ("0", "1"):
                run_env = dict(os.environ, DM_NVN_ENC_THREAD=enc_th, MTL_DEBUG_LAYER="1")
                res = subprocess.run([str(exe)], env=run_env, capture_output=True, text=True)
                if res.stdout:
                    sys.stdout.write(f"\n[W52-3 NVN ENC_THREAD={enc_th} MTL_DEBUG_LAYER=1]\n" + res.stdout)
                    sys.stdout.flush()
                self.assertEqual(
                    res.returncode, 0,
                    f"W52 NVN (ENC_THREAD={enc_th}) failed:\nSTDOUT:\n{res.stdout}\nSTDERR:\n{res.stderr}",
                )
                self.assertIn("0 failed", res.stdout)


if __name__ == "__main__":
    unittest.main()
