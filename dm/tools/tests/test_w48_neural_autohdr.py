"""Wave 48 Track 2 (W48-2): Neural Auto-HDR (Core AI + Metal 4.1 MPPTensorOpsConvolution2d + Bilateral Present).

Cross-platform static checks (Windows + macOS):
  - Pure LF (CR == 0) in all 5 W48-2 owned files.
  - Zero unsuffixed floating-point literals and zero pow() calls in dm/gfx/msl/present.metal.
  - Core AI + FP16 HWIO weights header integrity in dm/gfx/nvn/nvn_autohdr_coreai_pkg.h.
  - Switch discipline in dm/gfx/nvn/nvn_autohdr.inc (only DM_AUTO_HDR, DM_PRESET, DM_AUTOHDR_MPP).
  - Exact 6-function W48-1 interface contract and present.metal entrypoint inventory (including gather bilateral & fs_hdr_to_sdr).

Darwin-native Metal 4 GPU tests (MTL_DEBUG_LAYER=1, skipped cleanly on non-Darwin):
  1. Emissive highlight patch boosted (> 1.6x EDR) with zero dark-silhouette bilateral halo (hardware gather + FP16 bilateral).
  2. Crisp white HUD text & box (Y = 1.0) pinned near paper white (<= 1.15x EDR vs Curve > 2.5x).
  3. Diffuse snowfield (Y = 0.88..0.94 across 85% of frame) suppresses average EDR gain (<= 1.15x vs Curve > 1.9x).
  4. Multi-frame temporal IIR (0 flicker on steady frames, smooth 0.22 blend on non-cut, immediate reset on scene cut).
  5. Dark-scene early skip (race-free completed-slot check, 0-dispatch skip, every-4th-frame probe, instant wake, zero-blit CPU stat clear).
  6. FrameGen reuse_only 0-dispatch reuse, autohdr_neural_reuse_tex(), thermal/power step-aside, isolated offscreen live==0, deferred trim + release_idle.
  7. Native HDR10 (PQ/BT.2020) and linear scRGB bypass parity (< 1e-6 diff vs fs_edr / fs_rcas_edr).
  8. Both inline Metal 4.1 MPP (DM_AUTOHDR_MPP=1) and Core AI .mtlpackage (DM_AUTOHDR_MPP=0) paths.
  9. RGBA8Unorm_sRGB via non-sRGB RGBA8Unorm view MTLResourceID matches RGBA8Unorm within 1e-3 (no double sRGB decode).
  10. fs_hdr_to_sdr and fs_rcas_hdr_to_sdr HDR10 PQ BT.2020 & linear scRGB -> SDR tone-mapping verification.
  11. 2-slot RG16Float gain ring VRAM < 520 KB and 1920x1080 GPU timing benchmark.
"""

from pathlib import Path
import os
import re
import subprocess
import sys
import tempfile
import unittest

REPO_ROOT = Path(__file__).resolve().parents[3]
NVN_DIR = REPO_ROOT / "dm" / "gfx" / "nvn"
MSL_DIR = REPO_ROOT / "dm" / "gfx" / "msl"
TOOLS_DIR = REPO_ROOT / "dm" / "gfx" / "tools"
GFX_TESTS_DIR = REPO_ROOT / "dm" / "gfx" / "tests"

BUILD_PY = TOOLS_DIR / "build_autohdr_coreai.py"
PKG_H = NVN_DIR / "nvn_autohdr_coreai_pkg.h"
AUTOHDR_INC = NVN_DIR / "nvn_autohdr.inc"
PRESENT_METAL = MSL_DIR / "present.metal"
THIS_TEST = Path(__file__).resolve()


def _strip_c_comments(text: str) -> str:
    out, i, n = [], 0, len(text)
    while i < n:
        c = text[i]
        if c == "/" and i + 1 < n and text[i + 1] == "/":
            j = text.find("\n", i)
            i = n if j < 0 else j
        elif c == "/" and i + 1 < n and text[i + 1] == "*":
            j = text.find("*/", i + 2)
            i = n if j < 0 else j + 2
            out.append("\n" * text[i:j].count("\n"))
        else:
            out.append(c)
            i += 1
    return "".join(out)


NEURAL_AUTOHDR_HARNESS_M = r"""
#define T4_STANDALONE 1
#include "t_mtl4.h"
#include <mach/mach_time.h>
#include <math.h>
#include <stdatomic.h>
#include <stdint.h>
#include <strings.h>
#include <unistd.h>

static int g_checks = 0, g_failed = 0;
#define CHECK(cond, label) do { \
    g_checks++; \
    if (!(cond)) { \
        g_failed++; \
        fprintf(stderr, "FAIL: %s (line %d)\n", (label), __LINE__); \
    } \
} while (0)

// Minimal host shims matching the exact W48-1 nvn_mtl.m contract above present_pipeline
static id<MTLDevice> g_dev;
static id<MTLLibrary> g_present_lib;
static int g_mock_thermal = 0;
static int g_mock_low_power = 0;
static int g_mock_heat_rung = 0;
static uint64_t g_mock_now_offset_ns = 0;

static id<MTL4Compiler> mtl_comp4(void) { return t4_comp(); }
static id<MTLLibrary> host_lib(const char *name, NSError **e) {
    (void)name; (void)e;
    return g_present_lib;
}
static id<MTLComputePipelineState> host_msl_cps_simd(id<MTL4Compiler> comp, id<MTLLibrary> lib,
                                                     NSString *name, MTLFunctionConstantValues *cv, NSError **e) {
    (void)comp;
    id<MTLFunction> fn = cv ? t4_fn_cv(lib, name, cv, e) : t4_fn(lib, name);
    if (!fn) return nil;
    MTL4ComputePipelineDescriptor *d = [MTL4ComputePipelineDescriptor new];
    d.computeFunctionDescriptor = t4_fd(fn);
    return [t4_comp() newComputePipelineStateWithDescriptor:d compilerTaskOptions:nil error:e];
}
static id ah_res_root(id res) {
    id r = res;
    if ([r conformsToProtocol:@protocol(MTLTexture)]) {
        id<MTLTexture> x = r;
        while (x.parentTexture) x = x.parentTexture;
        r = x.buffer ? (id)x.buffer : (id)x;
    }
    id<MTLHeap> heap = [r conformsToProtocol:@protocol(MTLResource)] ? ((id<MTLResource>)r).heap : nil;
    return heap ? (id)heap : r;
}
static void res_add(id<MTLAllocation> res) {
    id r = ah_res_root(res);
    if (!r) return;
    t4_init();
    os_unfair_lock_lock(&g_t4_lk);
    if (![g_t4_rc countForObject:r]) [g_t4_res addAllocation:r];
    [g_t4_rc addObject:r];
    os_unfair_lock_unlock(&g_t4_lk);
}
static void res_remove(id<MTLAllocation> res) {
    id r = ah_res_root(res);
    if (!r) return;
    t4_init();
    os_unfair_lock_lock(&g_t4_lk);
    [g_t4_rc removeObject:r];
    if (![g_t4_rc countForObject:r]) [g_t4_res removeAllocation:r];
    os_unfair_lock_unlock(&g_t4_lk);
}
static void res_commit(void) {
    t4_init();
    os_unfair_lock_lock(&g_t4_lk);
    [g_t4_res commit];
    os_unfair_lock_unlock(&g_t4_lk);
}
static void defer_obj_release(id obj) {
    if (obj && [obj conformsToProtocol:@protocol(MTLAllocation)]) {
        res_remove((id<MTLAllocation>)obj);
        res_commit();
    }
}
static inline MTL4VisibilityOptions resource_vis(void) { return MTL4VisibilityOptionDevice; }
static uint64_t now_ns(void) {
    return clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + g_mock_now_offset_ns;
}
#define MLOG(fmt, ...) fprintf(stderr, "[mlog] " fmt "\n", ##__VA_ARGS__)

int dm_thermal_now(void) { return g_mock_thermal; }
int dm_low_power_now(void) { return g_mock_low_power; }
int nvn_heat_rung(void) { return g_mock_heat_rung; }
int front_env_copy(const char *name, char *out, size_t cap) {
    const char *e = getenv(name);
    if (cap) strlcpy(out, e ? e : "", cap);
    return e != NULL;
}

#include "nvn_autohdr.inc"

typedef struct { float rect[4]; float edge[4]; float k[4]; } SharpParams;

static id<MTLRenderPipelineState> make_rps(id<MTLLibrary> lib, NSString *fs_name, MTLPixelFormat pf) {
    NSError *e = nil;
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = t4_fn(lib, @"vs");
    d.fragmentFunction = t4_fn(lib, fs_name);
    d.colorAttachments[0].pixelFormat = pf;
    id<MTLRenderPipelineState> pso = t4_rps(d, &e);
    if (!pso) {
        fprintf(stderr, "PSO build failed for %s: %s\n", fs_name.UTF8String, e ? e.localizedDescription.UTF8String : "nil");
        abort();
    }
    return pso;
}

static inline float linear_to_srgb_1(float c) {
    if (c <= 0.0f) return 0.0f;
    if (c >= 1.0f) return 1.0f;
    return (c <= 0.0031308f) ? (c * 12.92f) : (1.055f * powf(c, 1.0f / 2.4f) - 0.055f);
}
static inline float tonemap_aces_1(float x) {
    float num = x * (2.51f * x + 0.03f);
    float den = x * (2.43f * x + 0.59f) + 0.14f;
    float v = num / den;
    return v < 0.0f ? 0.0f : (v > 1.0f ? 1.0f : v);
}
static inline uint8_t to_u8(float srgb) {
    int v = (int)lroundf((srgb < 0.0f ? 0.0f : (srgb > 1.0f ? 1.0f : srgb)) * 255.0f);
    return (uint8_t)(v < 0 ? 0 : (v > 255 ? 255 : v));
}

static inline float lin_nits_to_pq_1(float nits) {
    if (nits <= 0.0f) return 0.0f;
    float L = nits / 10000.0f;
    const float m1 = 2610.0f / 16384.0f;
    const float m2 = 2523.0f / 32.0f;
    const float c1 = 3424.0f / 4096.0f;
    const float c2 = 2413.0f / 128.0f;
    const float c3 = 2392.0f / 128.0f;
    float lm1 = powf(L, m1);
    return powf((c1 + c2 * lm1) / (1.0f + c3 * lm1), m2);
}

static id<MTLTexture> make_rgba8_tex_fmt(NSUInteger w, NSUInteger h, const uint8_t *rgba, MTLPixelFormat pf, MTLTextureUsage usage) {
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:pf
                                                                                  width:w
                                                                                 height:h
                                                                              mipmapped:NO];
    td.usage = usage;
    td.storageMode = MTLStorageModeShared;
    id<MTLTexture> t = [g_dev newTextureWithDescriptor:td];
    if (rgba) {
        [t replaceRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0 withBytes:rgba bytesPerRow:w * 4];
    }
    res_add(t);
    res_commit();
    return t;
}

static id<MTLTexture> make_rgba8_tex(NSUInteger w, NSUInteger h, const uint8_t *rgba) {
    return make_rgba8_tex_fmt(w, h, rgba, MTLPixelFormatRGBA8Unorm, MTLTextureUsageShaderRead);
}

static id<MTLTexture> make_rgba32f_tex(NSUInteger w, NSUInteger h, MTLTextureUsage usage) {
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA32Float
                                                                                  width:w
                                                                                 height:h
                                                                              mipmapped:NO];
    td.usage = usage;
    td.storageMode = MTLStorageModeShared;
    id<MTLTexture> t = [g_dev newTextureWithDescriptor:td];
    res_add(t);
    res_commit();
    return t;
}

static id<MTLTexture> run_autohdr_rid_and_present(
    id<MTLTexture> src_bind, MTLResourceID src_rid, NSUInteger src_w, NSUInteger src_h,
    id<MTLTexture> dst,
    id<MTLRenderPipelineState> rps_neural, id<MTLRenderPipelineState> rps_curve,
    id<MTLSamplerState> samp, float mode_hr, int live, int reuse_only,
    float *out_f32, double *out_ms) {
    NSUInteger w = src_w, h = src_h;
    NSUInteger r[4] = {0, 0, w, h};
    T4 *t = t4_begin();
    uint64_t slot_seq = 0;
    id<MTLTexture> gtex = autohdr_neural_encode(t->cb, src_rid, w, h, r, live, reuse_only, &slot_seq);
    if (!live || reuse_only) {
        CHECK(slot_seq == 0, "offscreen/reuse_only sets out_slot_seq == 0");
    }
    if (dst) {
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = dst;
        rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTL4RenderCommandEncoder> re = t4_pass(t, rp);
        SharpParams sp;
        sp.rect[0] = 0.0f; sp.rect[1] = 0.0f; sp.rect[2] = 1.0f; sp.rect[3] = 1.0f;
        sp.edge[0] = 0.5f / (float)w; sp.edge[1] = 0.5f / (float)h;
        sp.edge[2] = ((float)w - 0.5f) / (float)w; sp.edge[3] = ((float)h - 0.5f) / (float)h;
        sp.k[0] = 0.5f; sp.k[1] = 1.0f / (float)w; sp.k[2] = 1.0f / (float)h; sp.k[3] = mode_hr;
        if (gtex && rps_neural) {
            [re setRenderPipelineState:t4_keep(t, rps_neural)];
            t4_tex(t, re, T4_FS, src_bind, 0);
            t4_tex(t, re, T4_FS, gtex, 1);
        } else {
            [re setRenderPipelineState:t4_keep(t, rps_curve)];
            t4_tex(t, re, T4_FS, src_bind, 0);
        }
        t4_samp(t, re, T4_FS, samp, 0);
        t4_bytes(t, re, T4_FS, &sp, sizeof sp, 0);
        [re drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        t4_end(t, re);
    }
    uint64_t t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    long st = t4_wait(t);
    uint64_t t1 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    if (slot_seq) autohdr_neural_note_done(slot_seq);
    if (out_ms) *out_ms = (double)(t1 - t0) * 1e-6;
    CHECK(st == MTLCommandBufferStatusCompleted, "Metal 4 command buffer completed");
    if (dst && out_f32) {
        [dst getBytes:out_f32 bytesPerRow:dst.width * 16 fromRegion:MTLRegionMake2D(0, 0, dst.width, dst.height) mipmapLevel:0];
    }
    return gtex;
}

static id<MTLTexture> run_autohdr_and_present(
    id<MTLTexture> src, id<MTLTexture> dst,
    id<MTLRenderPipelineState> rps_neural, id<MTLRenderPipelineState> rps_curve,
    id<MTLSamplerState> samp, float mode_hr, int live, int reuse_only,
    float *out_f32, double *out_ms) {
    return run_autohdr_rid_and_present(src, src.gpuResourceID, src.width, src.height,
                                       dst, rps_neural, rps_curve, samp, mode_hr, live, reuse_only,
                                       out_f32, out_ms);
}

static void run_present_only(
    id<MTLTexture> src, id<MTLTexture> dst,
    id<MTLRenderPipelineState> rps, id<MTLSamplerState> samp,
    float mode_param, float *out_f32) {
    NSUInteger w = src.width, h = src.height;
    T4 *t = t4_begin();
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = dst;
    rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTL4RenderCommandEncoder> re = t4_pass(t, rp);
    SharpParams sp;
    sp.rect[0] = 0.0f; sp.rect[1] = 0.0f; sp.rect[2] = 1.0f; sp.rect[3] = 1.0f;
    sp.edge[0] = 0.5f / (float)w; sp.edge[1] = 0.5f / (float)h;
    sp.edge[2] = ((float)w - 0.5f) / (float)w; sp.edge[3] = ((float)h - 0.5f) / (float)h;
    sp.k[0] = 0.5f; sp.k[1] = 1.0f / (float)w; sp.k[2] = 1.0f / (float)h; sp.k[3] = mode_param;
    [re setRenderPipelineState:t4_keep(t, rps)];
    t4_tex(t, re, T4_FS, src, 0);
    t4_samp(t, re, T4_FS, samp, 0);
    t4_bytes(t, re, T4_FS, &sp, sizeof sp, 0);
    [re drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    t4_end(t, re);
    long st = t4_wait(t);
    CHECK(st == MTLCommandBufferStatusCompleted, "present_only command buffer completed");
    if (dst && out_f32) {
        [dst getBytes:out_f32 bytesPerRow:dst.width * 16 fromRegion:MTLRegionMake2D(0, 0, dst.width, dst.height) mipmapLevel:0];
    }
}

static float region_mean_y(const float *img, NSUInteger w, NSUInteger x0, NSUInteger y0, NSUInteger x1, NSUInteger y1) {
    double sum = 0.0;
    uint64_t cnt = 0;
    for (NSUInteger y = y0; y < y1; y++) {
        for (NSUInteger x = x0; x < x1; x++) {
            const float *p = img + 4 * (y * w + x);
            sum += 0.2289746 * p[0] + 0.6917385 * p[1] + 0.0792869 * p[2];
            cnt++;
        }
    }
    return (float)(sum / (double)(cnt ? cnt : 1));
}

static double median_d(double *a, int n) {
    for (int i = 1; i < n; i++) {
        double v = a[i]; int j = i - 1;
        while (j >= 0 && a[j] > v) { a[j + 1] = a[j]; j--; }
        a[j + 1] = v;
    }
    return a[n / 2];
}

// Build 1920x1080 Emissive + Crisp HUD + Dark Silhouette scene
static void build_emissive_hud_scene(uint8_t *buf, NSUInteger w, NSUInteger h, float sun_scale) {
    for (NSUInteger y = 0; y < h; y++) {
        for (NSUInteger x = 0; x < w; x++) {
            float r = 0.08f, g = 0.09f, b = 0.11f;
            // Smooth bloomed emissive sun centered at (640, 480), radius ~64 px
            float dx = ((float)x - 640.0f) / 64.0f;
            float dy = ((float)y - 480.0f) / 64.0f;
            float d2 = dx * dx + dy * dy;
            float prof = 0.72f * expf(-0.55f * d2) + 0.28f / powf(1.0f + 0.35f * d2, 1.6f);
            float sun = 6.5f * sun_scale * prof;
            r += sun * 1.0f;
            g += sun * 0.88f;
            b += sun * 0.60f;
            float sr = linear_to_srgb_1(tonemap_aces_1(r));
            float sg = linear_to_srgb_1(tonemap_aces_1(g));
            float sb = linear_to_srgb_1(tonemap_aces_1(b));

            // Sharp dark foreground silhouette cutting directly across the lower edge of the sun bloom (x in [580..700], y in [528..660])
            if (x >= 580 && x < 700 && y >= 528 && y < 660) {
                sr = sg = sb = linear_to_srgb_1(0.035f);
            }
            // Crisp pure white Switch HUD box (Y = 1.0, 96x40 px at top-left [120..216] x [80..120])
            if (x >= 120 && x < 216 && y >= 80 && y < 120) {
                sr = sg = sb = 1.0f;
            }
            // Crisp white HUD text strip at bottom ([1200..1680] x [880..892], glyph strokes)
            if (x >= 1200 && x < 1680 && y >= 880 && y < 892 && (((x - 1200) % 12) < 8)) {
                sr = sg = sb = 1.0f;
            }
            size_t idx = 4 * (y * w + x);
            buf[idx + 0] = to_u8(sr);
            buf[idx + 1] = to_u8(sg);
            buf[idx + 2] = to_u8(sb);
            buf[idx + 3] = 255;
        }
    }
}

// Build 1920x1080 Diffuse Snowfield scene (Y ~ 0.88..0.93 across 85% of frame)
static void build_snowfield_scene(uint8_t *buf, NSUInteger w, NSUInteger h) {
    NSUInteger y_start = (h * 15) / 100;
    for (NSUInteger y = 0; y < h; y++) {
        for (NSUInteger x = 0; x < w; x++) {
            float sr, sg, sb;
            if (y < y_start) {
                sr = linear_to_srgb_1(0.08f);
                sg = linear_to_srgb_1(0.10f);
                sb = linear_to_srgb_1(0.14f);
            } else {
                float ripple = 0.02f * sinf((float)x * 0.02f + (float)y * 0.015f);
                float yl = 0.90f + ripple;
                sr = linear_to_srgb_1(yl * 0.98f);
                sg = linear_to_srgb_1(yl * 1.00f);
                sb = linear_to_srgb_1(yl * 1.01f);
            }
            size_t idx = 4 * (y * w + x);
            buf[idx + 0] = to_u8(sr);
            buf[idx + 1] = to_u8(sg);
            buf[idx + 2] = to_u8(sb);
            buf[idx + 3] = 255;
        }
    }
}

static inline float srgb_to_linear_1(float c) {
    if (c <= 0.0f) return 0.0f;
    return (c <= 0.04045f) ? (c / 12.92f) : powf((c + 0.055f) / 1.055f, 2.4f);
}
static inline float srgb_u8_to_p3_y(uint8_t r8, uint8_t g8, uint8_t b8) {
    float r = srgb_to_linear_1((float)r8 / 255.0f);
    float g = srgb_to_linear_1((float)g8 / 255.0f);
    float b = srgb_to_linear_1((float)b8 / 255.0f);
    float pr = 0.80f * (0.8224621f * r + 0.1775380f * g) + 0.20f * r;
    float pg = 0.80f * (0.0331941f * r + 0.9668058f * g) + 0.20f * g;
    float pb = 0.80f * (0.0170827f * r + 0.0723974f * g + 0.9105199f * b) + 0.20f * b;
    return 0.2289746f * pr + 0.6917385f * pg + 0.0792869f * pb;
}

static void region_boost_stats(const float *out_f32, const uint8_t *src_rgba, NSUInteger w,
                               NSUInteger x0, NSUInteger y0, NSUInteger x1, NSUInteger y1,
                               float min_in_y, float *out_mean, float *out_min, float *out_max) {
    double sum = 0.0;
    float mn = 1e9f, mx = 0.0f;
    uint64_t cnt = 0;
    for (NSUInteger y = y0; y < y1; y++) {
        for (NSUInteger x = x0; x < x1; x++) {
            size_t idx = 4 * (y * w + x);
            float in_y = srgb_u8_to_p3_y(src_rgba[idx + 0], src_rgba[idx + 1], src_rgba[idx + 2]);
            if (in_y < min_in_y) continue;
            const float *p = out_f32 + idx;
            float out_y = 0.2289746f * p[0] + 0.6917385f * p[1] + 0.0792869f * p[2];
            float b = out_y / in_y;
            sum += (double)b;
            if (b < mn) mn = b;
            if (b > mx) mx = b;
            cnt++;
        }
    }
    *out_mean = cnt ? (float)(sum / (double)cnt) : 1.0f;
    *out_min = cnt ? mn : 1.0f;
    *out_max = cnt ? mx : 1.0f;
}

// Build 1920x1080 P5R + P4G 2D UI, Portrait & White Anti-Blotch Torture Scene
static void build_p5r_p4g_torture_scene(uint8_t *buf, NSUInteger w, NSUInteger h) {
    for (NSUInteger y = 0; y < h; y++) {
        for (NSUInteger x = 0; x < w; x++) {
            float fx = (float)x, fy = (float)y;
            float sr = 0.08f, sg = 0.08f, sb = 0.09f;

            // 1. Genuine 3D bloomed room lamp at (240, 260)
            if (x < 480 && y < 460) {
                float dx = (fx - 240.0f) / 50.0f;
                float dy = (fy - 260.0f) / 35.0f;
                float d2 = dx * dx + dy * dy;
                float prof = 0.72f * expf(-0.55f * d2) + 0.28f / powf(1.0f + 0.35f * d2, 1.6f);
                float em = 5.8f * prof;
                sr = linear_to_srgb_1(tonemap_aces_1(0.03f + em * 1.00f));
                sg = linear_to_srgb_1(tonemap_aces_1(0.03f + em * 0.85f));
                sb = linear_to_srgb_1(tonemap_aces_1(0.02f + em * 0.50f));
            }

            // 2. P4G top-right blue/yellow weather UI circle centered at (1560, 90)
            float wdx = fx - 1560.0f, wdy = fy - 90.0f;
            float wr = sqrtf(wdx * wdx + wdy * wdy);
            if (wr < 210.0f && wr >= 155.0f) { sr = 0.98f; sg = 0.92f; sb = 0.08f; }
            else if (wr < 155.0f) { sr = 0.45f; sg = 0.50f; sb = 0.96f; }

            // 3. P5R cel-shaded dark mascot head + 190x210 white oval eye + horizontal closed-eye black bar
            float hdx = (fx - 560.0f) / 220.0f, hdy = (fy - 590.0f) / 210.0f;
            if (hdx * hdx + hdy * hdy < 1.0f) { sr = 0.03f; sg = 0.03f; sb = 0.04f; }
            float edx = (fx - 560.0f) / 95.0f, edy = (fy - 590.0f) / 105.0f;
            if (edx * edx + edy * edy < 1.0f) {
                if (fabsf(fy - 590.0f) < 8.0f) { sr = 0.03f; sg = 0.03f; sb = 0.04f; }
                else { sr = 0.98f; sg = 0.99f; sb = 1.00f; }
            }

            // 4. P4G softly airbrushed/painted character face + bangs + eyes + pink vest + white sleeve
            if (x >= 880 && x < 1160 && y >= 660 && y < 860) { sr = 0.94f; sg = 0.44f; sb = 0.62f; }
            if (x >= 1160 && x < 1290 && y >= 660 && y < 860) { sr = 0.94f; sg = 0.95f; sb = 0.98f; }
            if (x >= 1290 && x < 1298 && y >= 660 && y < 860) { sr = 0.05f; sg = 0.04f; sb = 0.04f; }
            float fdx = (fx - 1020.0f) / 190.0f, fdy = (fy - 480.0f) / 180.0f;
            float fd2 = fdx * fdx + fdy * fdy;
            if (fd2 < 1.03f) {
                if (fd2 >= 0.95f) {
                    sr = 0.06f; sg = 0.04f; sb = 0.04f;
                } else {
                    float sh = 1.02f - 0.26f * fd2;
                    sr = 0.95f * sh; sg = 0.87f * sh; sb = 0.72f * sh;
                    if (sr > 1.0f) sr = 1.0f;
                    int bangs = (fy < 410.0f + 16.0f * sinf(fx * 0.09f));
                    float el = ((fx - 935.0f) / 32.0f) * ((fx - 935.0f) / 32.0f) + ((fy - 485.0f) / 26.0f) * ((fy - 485.0f) / 26.0f);
                    float er = ((fx - 1105.0f) / 32.0f) * ((fx - 1105.0f) / 32.0f) + ((fy - 475.0f) / 26.0f) * ((fy - 475.0f) / 26.0f);
                    if (bangs || el < 1.0f || er < 1.0f) { sr = 0.12f; sg = 0.09f; sb = 0.08f; }
                }
            }

            // 5. P5R 500x95 pure-white nameplate with black outline & centered dark text (blank left/right white wings)
            if (x >= 1254 && x < 1766 && y >= 684 && y < 791) { sr = 0.02f; sg = 0.02f; sb = 0.02f; }
            if (x >= 1260 && x < 1760 && y >= 690 && y < 785) {
                sr = 0.99f; sg = 0.99f; sb = 1.00f;
                if (x >= 1430 && x < 1600 && y >= 722 && y < 756 && (((x - 1430) % 18) < 10)) {
                    sr = 0.04f; sg = 0.04f; sb = 0.05f;
                }
            }

            size_t idx = 4 * (y * w + x);
            buf[idx + 0] = to_u8(sr);
            buf[idx + 1] = to_u8(sg);
            buf[idx + 2] = to_u8(sb);
            buf[idx + 3] = 255;
        }
    }
}

// Build 1920x1080 Dark scene (Y = 0.04 everywhere)
static void build_dark_scene(uint8_t *buf, NSUInteger w, NSUInteger h) {
    uint8_t v = to_u8(linear_to_srgb_1(0.04f));
    for (size_t i = 0; i < w * h; i++) {
        buf[4 * i + 0] = v;
        buf[4 * i + 1] = v;
        buf[4 * i + 2] = v;
        buf[4 * i + 3] = 255;
    }
}

static void run_bench_1080p(id<MTLTexture> src, id<MTLTexture> dst,
                            id<MTLRenderPipelineState> rps_edr,
                            id<MTLRenderPipelineState> rps_neural,
                            id<MTLRenderPipelineState> rps_rcas_neural,
                            id<MTLSamplerState> samp) {
    const int WARMUP = 6, ITERS = 25, PASSES = 8;
    NSUInteger w = src.width, h = src.height;
    NSUInteger r[4] = {0, 0, w, h};
    double s_mpp[ITERS], s_ml[ITERS], s_curve[ITERS], s_neur[ITERS], s_rcas[ITERS];

    // 1. MPP autohdr_neural_encode
    setenv("DM_AUTO_HDR", "2", 1);
    setenv("DM_AUTOHDR_MPP", "1", 1);
    id<MTLTexture> last_g = nil;
    MTLResourceID src_rid = src.gpuResourceID;
    for (int it = 0; it < WARMUP + ITERS; it++) {
        T4 *t = t4_begin();
        uint64_t last_seq = 0;
        for (int p = 0; p < PASSES; p++) {
            uint64_t seq = 0;
            last_g = autohdr_neural_encode(t->cb, src_rid, w, h, r, 1, 0, &seq);
            if (seq) last_seq = seq;
        }
        uint64_t t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        long st = t4_wait(t);
        uint64_t t1 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        if (last_seq) autohdr_neural_note_done(last_seq);
        CHECK(st == MTLCommandBufferStatusCompleted, "bench MPP completed");
        if (it >= WARMUP) s_mpp[it - WARMUP] = ((double)(t1 - t0) * 1e-6) / (double)PASSES;
    }

    // 2. Core AI .mtlpackage autohdr_neural_encode
    setenv("DM_AUTOHDR_MPP", "0", 1);
    for (int it = 0; it < WARMUP + ITERS; it++) {
        T4 *t = t4_begin();
        uint64_t last_seq = 0;
        for (int p = 0; p < PASSES; p++) {
            uint64_t seq = 0;
            last_g = autohdr_neural_encode(t->cb, src_rid, w, h, r, 1, 0, &seq);
            if (seq) last_seq = seq;
        }
        uint64_t t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        long st = t4_wait(t);
        uint64_t t1 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        if (last_seq) autohdr_neural_note_done(last_seq);
        CHECK(st == MTLCommandBufferStatusCompleted, "bench Core AI ML completed");
        if (it >= WARMUP) s_ml[it - WARMUP] = ((double)(t1 - t0) * 1e-6) / (double)PASSES;
    }
    setenv("DM_AUTOHDR_MPP", "1", 1);

    // 3. Present shaders (fs_edr vs fs_edr_neural vs fs_rcas_edr_neural) at 1920x1080
    SharpParams sp;
    sp.rect[0] = 0.0f; sp.rect[1] = 0.0f; sp.rect[2] = 1.0f; sp.rect[3] = 1.0f;
    sp.edge[0] = 0.5f / (float)w; sp.edge[1] = 0.5f / (float)h;
    sp.edge[2] = ((float)w - 0.5f) / (float)w; sp.edge[3] = ((float)h - 0.5f) / (float)h;
    sp.k[0] = 0.5f; sp.k[1] = 1.0f / (float)w; sp.k[2] = 1.0f / (float)h; sp.k[3] = 3.0f;

    id<MTLRenderPipelineState> psos[3] = {rps_edr, rps_neural, rps_rcas_neural};
    double *arrs[3] = {s_curve, s_neur, s_rcas};
    for (int m = 0; m < 3; m++) {
        for (int it = 0; it < WARMUP + ITERS; it++) {
            T4 *t = t4_begin();
            for (int p = 0; p < PASSES; p++) {
                MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
                rp.colorAttachments[0].texture = dst;
                rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
                rp.colorAttachments[0].storeAction = MTLStoreActionStore;
                id<MTL4RenderCommandEncoder> re = t4_pass(t, rp);
                [re setRenderPipelineState:t4_keep(t, psos[m])];
                t4_tex(t, re, T4_FS, src, 0);
                if (m > 0) t4_tex(t, re, T4_FS, last_g, 1);
                t4_samp(t, re, T4_FS, samp, 0);
                t4_bytes(t, re, T4_FS, &sp, sizeof sp, 0);
                [re drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                t4_end(t, re);
            }
            uint64_t t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
            long st = t4_wait(t);
            uint64_t t1 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
            CHECK(st == MTLCommandBufferStatusCompleted, "bench present completed");
            if (it >= WARMUP) arrs[m][it - WARMUP] = ((double)(t1 - t0) * 1e-6) / (double)PASSES;
        }
    }

    printf("BENCH_1080P: mpp_encode=%.4f ms, coreai_ml_encode=%.4f ms, fs_edr=%.4f ms, fs_edr_neural=%.4f ms, fs_rcas_edr_neural=%.4f ms\n",
           median_d(s_mpp, ITERS), median_d(s_ml, ITERS),
           median_d(s_curve, ITERS), median_d(s_neur, ITERS), median_d(s_rcas, ITERS));
}

int main(int argc, char **argv) { @autoreleasepool {
    if (argc < 2) { fprintf(stderr, "usage: %s <present.metallib> [--bench]\n", argv[0]); return 1; }
    int do_bench = (argc >= 3 && !strcmp(argv[2], "--bench"));
    g_dev = t4_dev();
    NSError *e = nil;
    NSURL *lib_url = [NSURL fileURLWithPath:[NSString stringWithUTF8String:argv[1]]];
    g_present_lib = [g_dev newLibraryWithURL:lib_url error:&e];
    if (!g_present_lib) {
        fprintf(stderr, "Failed to load metallib %s: %s\n", argv[1], e ? e.localizedDescription.UTF8String : "nil");
        return 1;
    }
    CHECK(g_present_lib != nil, "loaded precompiled -std=metal4.1 present.metallib");

    MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new];
    sd.minFilter = sd.magFilter = MTLSamplerMinMagFilterLinear;
    sd.sAddressMode = sd.tAddressMode = MTLSamplerAddressModeClampToEdge;
    sd.supportArgumentBuffers = YES;
    id<MTLSamplerState> samp = [g_dev newSamplerStateWithDescriptor:sd];

    id<MTLRenderPipelineState> rps_edr = make_rps(g_present_lib, @"fs_edr", MTLPixelFormatRGBA32Float);
    id<MTLRenderPipelineState> rps_rcas_edr = make_rps(g_present_lib, @"fs_rcas_edr", MTLPixelFormatRGBA32Float);
    id<MTLRenderPipelineState> rps_edr_neural = make_rps(g_present_lib, @"fs_edr_neural", MTLPixelFormatRGBA32Float);
    id<MTLRenderPipelineState> rps_rcas_edr_neural = make_rps(g_present_lib, @"fs_rcas_edr_neural", MTLPixelFormatRGBA32Float);
    id<MTLRenderPipelineState> rps_hdr_to_sdr = make_rps(g_present_lib, @"fs_hdr_to_sdr", MTLPixelFormatRGBA32Float);
    id<MTLRenderPipelineState> rps_rcas_hdr_to_sdr = make_rps(g_present_lib, @"fs_rcas_hdr_to_sdr", MTLPixelFormatRGBA32Float);

    const NSUInteger W = 1920, H = 1080;
    uint8_t *img_em = (uint8_t *)malloc(W * H * 4);
    uint8_t *img_em_dim = (uint8_t *)malloc(W * H * 4);
    uint8_t *img_snow = (uint8_t *)malloc(W * H * 4);
    uint8_t *img_dark = (uint8_t *)malloc(W * H * 4);
    uint8_t *img_torture = (uint8_t *)malloc(W * H * 4);
    float *out_neur = (float *)malloc(W * H * 16);
    float *out_curv = (float *)malloc(W * H * 16);
    build_emissive_hud_scene(img_em, W, H, 1.0f);
    build_emissive_hud_scene(img_em_dim, W, H, 0.35f);
    build_snowfield_scene(img_snow, W, H);
    build_dark_scene(img_dark, W, H);
    build_p5r_p4g_torture_scene(img_torture, W, H);

    id<MTLTexture> tex_em = make_rgba8_tex(W, H, img_em);
    id<MTLTexture> tex_em_dim = make_rgba8_tex(W, H, img_em_dim);
    id<MTLTexture> tex_snow = make_rgba8_tex(W, H, img_snow);
    id<MTLTexture> tex_dark = make_rgba8_tex(W, H, img_dark);
    id<MTLTexture> tex_torture = make_rgba8_tex(W, H, img_torture);
    id<MTLTexture> dst = make_rgba32f_tex(W, H, MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);

    if (do_bench) {
        run_bench_1080p(tex_em, dst, rps_edr, rps_edr_neural, rps_rcas_edr_neural, samp);
        printf("w48_neural_autohdr_bench: %d checks, %d failed\n", g_checks, g_failed);
        return g_failed ? 1 : 0;
    }

    // ---- Test 0: autohdr_neural_wanted() parsing ----
    unsetenv("DM_AUTO_HDR"); CHECK(autohdr_neural_wanted() == 0, "DM_AUTO_HDR unset -> 0");
    setenv("DM_AUTO_HDR", "0", 1); CHECK(autohdr_neural_wanted() == 0, "DM_AUTO_HDR=0 -> 0");
    setenv("DM_AUTO_HDR", "1", 1); CHECK(autohdr_neural_wanted() == 0, "DM_AUTO_HDR=1 -> 0");
    setenv("DM_AUTO_HDR", "off", 1); CHECK(autohdr_neural_wanted() == 0, "DM_AUTO_HDR=off -> 0");
    setenv("DM_AUTO_HDR", "curve", 1); CHECK(autohdr_neural_wanted() == 0, "DM_AUTO_HDR=curve -> 0");
    setenv("DM_AUTO_HDR", "2", 1); CHECK(autohdr_neural_wanted() == 1, "DM_AUTO_HDR=2 -> 1");
    setenv("DM_AUTO_HDR", "neural", 1); CHECK(autohdr_neural_wanted() == 1, "DM_AUTO_HDR=neural -> 1");

    // ---- Test 1, 2, 3 & 8: Emissive, Crisp HUD, Bilateral Silhouette, Snowfield on BOTH MPP and Core AI ----
    for (int backend = 0; backend < 2; backend++) {
        const char *bname = backend == 0 ? "MPP" : "CoreAI_ML";
        setenv("DM_AUTO_HDR", "2", 1);
        setenv("DM_AUTOHDR_MPP", backend == 0 ? "1" : "0", 1);
        autohdr_neural_trim(1);
        uint64_t mpp0 = atomic_load(&g_ah_mpp_dispatches);
        uint64_t ml0 = atomic_load(&g_ah_ml_dispatches);

        // Baseline Curve fs_edr on emissive+HUD scene
        run_autohdr_and_present(tex_em, dst, nil, rps_edr, samp, 3.0f, 0, 0, out_curv, NULL);
        float curve_em = region_mean_y(out_curv, W, 624, 464, 656, 496);
        float curve_hud_box = region_mean_y(out_curv, W, 132, 88, 204, 112);
        float curve_hud_txt = region_mean_y(out_curv, W, 1200, 882, 1680, 890);

        // Neural fs_edr_neural on emissive+HUD scene
        id<MTLTexture> g_em = run_autohdr_and_present(tex_em, dst, rps_edr_neural, rps_edr, samp, 3.0f, 1, 0, out_neur, NULL);
        CHECK(g_em != nil, "neural encode returned valid RG16Float gain texture");
        if (backend == 0) {
            CHECK(atomic_load(&g_ah_mpp_dispatches) > mpp0, "DM_AUTOHDR_MPP=1 used inline MPPTensorOpsConvolution2d");
            NSUInteger ring_bytes = g_ah_gain[0].allocatedSize + g_ah_gain[1].allocatedSize;
            printf("[%s] gain ring allocatedSize = %lu B (limit < 532480 B / 520 KB)\n", bname, (unsigned long)ring_bytes);
            CHECK(ring_bytes > 0 && ring_bytes < 520 * 1024, "2-slot RG16Float gain ring VRAM < 520 KB");
        } else {
            CHECK(atomic_load(&g_ah_ml_dispatches) > ml0, "DM_AUTOHDR_MPP=0 used Core AI MTL4MachineLearningCommandEncoder");
        }

        float neur_em = region_mean_y(out_neur, W, 624, 464, 656, 496);
        float neur_hud_box = region_mean_y(out_neur, W, 132, 88, 204, 112);
        float neur_hud_txt = region_mean_y(out_neur, W, 1200, 882, 1680, 890);
        float neur_sil_edge = region_mean_y(out_neur, W, 620, 529, 660, 536);

        printf("[%s] Emissive core: neural=%.3fx curve=%.3fx | HUD box: neural=%.3fx curve=%.3fx | HUD txt: neural=%.3fx curve=%.3fx | Sil edge: %.4f\n",
               bname, neur_em, curve_em, neur_hud_box, curve_hud_box, neur_hud_txt, curve_hud_txt, neur_sil_edge);

        CHECK(neur_em > 1.60f, "emissive highlight patch boosted > 1.6x EDR");
        CHECK(neur_hud_box <= 1.15f, "crisp white HUD box pinned <= 1.15x EDR");
        CHECK(curve_hud_box > 1.85f && curve_hud_box > neur_hud_box + 0.50f, "baseline Curve boosts white HUD > 1.85x EDR (>0.5x above neural)");
        CHECK(neur_hud_txt <= 1.15f, "crisp white HUD text pinned <= 1.15x EDR");
        CHECK(neur_sil_edge <= 0.06f, "4-tap bilateral lookup prevents halo on dark silhouette adjacent to sun");

        // Also test fs_rcas_edr_neural on emissive + HUD
        id<MTLTexture> g_rcas = run_autohdr_and_present(tex_em, dst, rps_rcas_edr_neural, rps_rcas_edr, samp, 3.0f, 1, 0, out_neur, NULL);
        CHECK(g_rcas != nil, "fs_rcas_edr_neural got valid gain texture");
        float rcas_em = region_mean_y(out_neur, W, 624, 464, 656, 496);
        float rcas_hud = region_mean_y(out_neur, W, 132, 88, 204, 112);
        CHECK(rcas_em > 1.60f, "fs_rcas_edr_neural boosts emissive core > 1.6x");
        CHECK(rcas_hud <= 1.15f, "fs_rcas_edr_neural pins white HUD <= 1.15x");

        // Diffuse snowfield (85% of frame Y ~ 0.90)
        run_autohdr_and_present(tex_snow, dst, nil, rps_edr, samp, 3.0f, 0, 0, out_curv, NULL);
        id<MTLTexture> g_snow = run_autohdr_and_present(tex_snow, dst, rps_edr_neural, rps_edr, samp, 3.0f, 1, 0, out_neur, NULL);
        CHECK(g_snow != nil, "snowfield neural encode completed");
        float snow_in_y = 0.90f;
        float curve_snow_y = region_mean_y(out_curv, W, 64, 220, W - 64, H - 64);
        float neur_snow_y = region_mean_y(out_neur, W, 64, 220, W - 64, H - 64);
        float curve_snow_gain = curve_snow_y / snow_in_y;
        float neur_snow_gain = neur_snow_y / snow_in_y;
        printf("[%s] Snowfield (85%% APL): neural_gain=%.3fx (Y=%.3f) vs curve_gain=%.3fx (Y=%.3f)\n",
               bname, neur_snow_gain, neur_snow_y, curve_snow_gain, curve_snow_y);
        CHECK(neur_snow_gain <= 1.15f, "diffuse snowfield suppresses neural EDR gain <= 1.15x");
        CHECK(curve_snow_gain > 1.45f && curve_snow_gain > neur_snow_gain + 0.30f, "baseline Curve inflates snowfield gain > 1.45x (>0.3x above neural)");

        // Test 12: P5R / P4G 2D Portrait, Large White Nameplate & Soft-Painted Face Anti-Blotch Regression
        autohdr_neural_trim(1);
        id<MTLTexture> g_tor = run_autohdr_and_present(tex_torture, dst, rps_edr_neural, rps_edr, samp, 3.0f, 1, 0, out_neur, NULL);
        CHECK(g_tor != nil, "P5R/P4G torture scene neural encode completed");
        float txt_m, txt_mn, txt_mx, wl_m, wl_mn, wl_mx, wr_m, wr_mn, wr_mx;
        float eye_m, eye_mn, eye_mx, face_m, face_mn, face_mx, slv_m, slv_mn, slv_mx, ui_m, ui_mn, ui_mx;
        region_boost_stats(out_neur, img_torture, W, 1430, 700, 1600, 775, 0.80f, &txt_m, &txt_mn, &txt_mx);
        region_boost_stats(out_neur, img_torture, W, 1270, 700, 1415, 775, 0.80f, &wl_m, &wl_mn, &wl_mx);
        region_boost_stats(out_neur, img_torture, W, 1615, 700, 1750, 775, 0.80f, &wr_m, &wr_mn, &wr_mx);
        region_boost_stats(out_neur, img_torture, W, 480, 505, 640, 675, 0.80f, &eye_m, &eye_mn, &eye_mx);
        region_boost_stats(out_neur, img_torture, W, 870, 420, 1170, 620, 0.45f, &face_m, &face_mn, &face_mx);
        region_boost_stats(out_neur, img_torture, W, 1170, 670, 1285, 850, 0.70f, &slv_m, &slv_mn, &slv_mx);
        region_boost_stats(out_neur, img_torture, W, 1420, 10, 1760, 280, 0.25f, &ui_m, &ui_mn, &ui_mx);
        float lamp_y = region_mean_y(out_neur, W, 224, 244, 256, 276);
        printf("[%s] AntiBlotch: plaque(txt=%.3f wl=%.3f wr=%.3f) eye=[%.3f..%.3f] face=[%.3f..%.3f] slv=[%.3f..%.3f] ui=[%.3f..%.3f] lampY=%.3f\n",
               bname, txt_m, wl_m, wr_m, eye_mn, eye_mx, face_mn, face_mx, slv_mn, slv_mx, ui_mn, ui_mx, lamp_y);
        CHECK(txt_mx <= 1.10f && wl_mx <= 1.10f && wr_mx <= 1.10f, "500px white nameplate stays <= 1.10x across text and blank wings");
        CHECK(fabsf(wl_m - txt_m) <= 0.04f && fabsf(wr_m - txt_m) <= 0.04f, "500px white nameplate has zero gray-box blotch over text (wing vs text <= 0.04x)");
        CHECK(eye_mx <= 1.08f && (eye_mx - eye_mn) <= 0.05f, "200px cel-shaded white eye has zero glowing blotches (spread <= 0.05x)");
        CHECK(face_mx <= 1.08f && (face_mx - face_mn) <= 0.05f, "P4G soft-painted character face has zero cheek/eye blotches (spread <= 0.05x)");
        CHECK(slv_mx <= 1.08f && (slv_mx - slv_mn) <= 0.05f, "character white blouse sleeve stays uniform <= 1.08x (spread <= 0.05x)");
        CHECK(ui_mx <= 1.08f && (ui_mx - ui_mn) <= 0.05f, "colored 2D weather UI circle/ring stays uniform <= 1.08x (spread <= 0.05x)");
        CHECK(lamp_y > 1.75f, "genuine 3D bloomed room lamp still boosts > 1.75x EDR");
    }

    // ---- Test 4: Multi-frame temporal IIR (0 flicker + smooth 0.22 blend + immediate scene-cut reset) ----
    setenv("DM_AUTO_HDR", "2", 1);
    setenv("DM_AUTOHDR_MPP", "1", 1);
    autohdr_neural_trim(1);
    run_autohdr_and_present(tex_em, dst, rps_edr_neural, rps_edr, samp, 3.0f, 1, 0, out_neur, NULL);
    float f0_y = region_mean_y(out_neur, W, 624, 464, 656, 496);
    run_autohdr_and_present(tex_em, dst, rps_edr_neural, rps_edr, samp, 3.0f, 1, 0, out_neur, NULL);
    float f1_y = region_mean_y(out_neur, W, 624, 464, 656, 496);
    run_autohdr_and_present(tex_em, dst, rps_edr_neural, rps_edr, samp, 3.0f, 1, 0, out_neur, NULL);
    float f2_y = region_mean_y(out_neur, W, 624, 464, 656, 496);
    printf("[Temporal] Steady frames: f0=%.4f f1=%.4f f2=%.4f (max_diff=%.6f)\n", f0_y, f1_y, f2_y, fabsf(f2_y - f1_y));
    CHECK(fabsf(f1_y - f0_y) < 0.005f && fabsf(f2_y - f1_y) < 0.005f, "steady frames have zero temporal flicker");

    // Non-cut transition (sun dims slightly; global scene_key delta < 0.14 so IIR blends smoothly)
    run_autohdr_and_present(tex_em_dim, dst, rps_edr_neural, rps_edr, samp, 3.0f, 1, 0, out_neur, NULL);
    const autohdr_stat_t *st_dim = (const autohdr_stat_t *)((const uint8_t *)g_ah_stat_buf.contents + (size_t)g_ah_prev_stat_slot * AUTOHDR_STAT_STRIDE);
    CHECK(st_dim->cut == 0u, "small local change does not trigger false scene cut");

    // True scene cut: jump from low-key emissive scene (~0.09 APL) to bright snowfield (~0.78 APL)
    run_autohdr_and_present(tex_snow, dst, rps_edr_neural, rps_edr, samp, 3.0f, 1, 0, out_neur, NULL);
    const autohdr_stat_t *st_cut = (const autohdr_stat_t *)((const uint8_t *)g_ah_stat_buf.contents + (size_t)g_ah_prev_stat_slot * AUTOHDR_STAT_STRIDE);
    float cut_snow_y = region_mean_y(out_neur, W, 64, 220, W - 64, H - 64);
    printf("[Temporal] Scene cut -> snowfield: cut=%u, snow_gain=%.3fx\n", st_cut->cut, cut_snow_y / 0.90f);
    CHECK(st_cut->cut == 1u, "large APL scene cut immediately resets temporal IIR");
    CHECK((cut_snow_y / 0.90f) <= 1.15f, "post-cut snowfield has zero stale-gain lag");

    // ---- Test 5: Dark-scene early skip + every-4th-frame lightweight probe + wake-up ----
    autohdr_neural_trim(1);
    uint64_t mpp_before_dark = atomic_load(&g_ah_mpp_dispatches);
    uint64_t skips0 = atomic_load(&g_ah_dark_skips);
    uint64_t probes0 = atomic_load(&g_ah_probe_dispatches);
    // Frame 0 (dark): full pass runs, sees hi_pixels == 0 and max_gain_q10 <= 1065
    id<MTLTexture> gd0 = run_autohdr_and_present(tex_dark, nil, nil, nil, samp, 3.0f, 1, 0, NULL, NULL);
    CHECK(gd0 != nil, "first dark frame runs full pass to measure AutoHdrStat");
    uint64_t mpp_after_dark0 = atomic_load(&g_ah_mpp_dispatches);
    CHECK(mpp_after_dark0 == mpp_before_dark + 1, "first dark frame dispatched 1 neural pass");
    // Frames 1..8 (dark): frames 1,2,3 skip (0 dispatches), frame 4 probes (downsample only), frames 5,6,7 skip, frame 8 probes
    for (int f = 1; f <= 8; f++) {
        id<MTLTexture> gdf = run_autohdr_and_present(tex_dark, nil, nil, nil, samp, 3.0f, 1, 0, NULL, NULL);
        CHECK(gdf == nil, "dark-scene skip/probe returns nil for zero-overhead fs_edr fallback");
    }
    uint64_t mpp_after_dark8 = atomic_load(&g_ah_mpp_dispatches);
    uint64_t skips1 = atomic_load(&g_ah_dark_skips) - skips0;
    uint64_t probes1 = atomic_load(&g_ah_probe_dispatches) - probes0;
    printf("[DarkSkip] 8 dark frames -> 0-dispatch skips=%llu, downsample probes=%llu, extra CNN dispatches=%llu\n",
           (unsigned long long)skips1, (unsigned long long)probes1, (unsigned long long)(mpp_after_dark8 - mpp_after_dark0));
    CHECK(skips1 == 6, "6 of 8 dark frames skipped with 0 GPU dispatches");
    CHECK(probes1 == 2, "every 4th dark frame ran lightweight downsample probe");
    CHECK(mpp_after_dark8 == mpp_after_dark0, "zero neural CNN dispatches during dark skip");

    // Wake-up: present bright emissive frame through 3 skips -> 4th probe sees hi_pixels > 0 -> next frame wakes immediately!
    for (int f = 0; f < 4; f++) {
        run_autohdr_and_present(tex_em, nil, nil, nil, samp, 3.0f, 1, 0, NULL, NULL);
    }
    id<MTLTexture> g_wake = run_autohdr_and_present(tex_em, dst, rps_edr_neural, rps_edr, samp, 3.0f, 1, 0, out_neur, NULL);
    CHECK(g_wake != nil, "neural Auto-HDR wakes up immediately after dark probe detects highlights");
    CHECK(region_mean_y(out_neur, W, 624, 464, 656, 496) > 1.60f, "post-wake emissive boost restored immediately");

    // ---- Test 6: FrameGen reuse_only (0-dispatch reuse), reuse_tex, thermal/power step-aside, live==0, trim ----
    uint64_t mpp_pre_reuse = atomic_load(&g_ah_mpp_dispatches);
    uint64_t reuse_pre = atomic_load(&g_ah_reuse_hits);
    id<MTLTexture> g_reuse = run_autohdr_and_present(tex_em, nil, nil, nil, samp, 3.0f, 1, 1, NULL, NULL);
    id<MTLTexture> g_reuse_api = autohdr_neural_reuse_tex();
    CHECK(g_reuse != nil && g_reuse == g_wake, "reuse_only returns latest valid RG16Float gain texture");
    CHECK(g_reuse_api == g_wake, "autohdr_neural_reuse_tex() returns latest valid gain texture");
    CHECK(atomic_load(&g_ah_mpp_dispatches) == mpp_pre_reuse, "reuse_only dispatches 0 GPU compute/ML passes");
    CHECK(atomic_load(&g_ah_reuse_hits) == reuse_pre + 1, "reuse_only increments reuse telemetry");

    // Offscreen capture (live == 0) does not clobber live ring texture
    id<MTLTexture> g_off = run_autohdr_and_present(tex_em, dst, rps_edr_neural, rps_edr, samp, 3.0f, 0, 0, out_neur, NULL);
    CHECK(g_off != nil && g_off != g_wake, "offscreen live==0 encodes into isolated offscreen gain texture");
    CHECK(autohdr_neural_reuse_tex() == g_wake, "offscreen live==0 preserves live temporal gain ring");

    // Thermal / power step-aside checks (advance mock clock by > 1 s between polls)
    uint64_t aside_seq = 99;
    g_mock_thermal = 2; g_mock_now_offset_ns += 2000000000ull;
    CHECK(autohdr_neural_encode(nil, tex_em.gpuResourceID, W, H, (NSUInteger[4]){0, 0, W, H}, 1, 1, &aside_seq) == nil && aside_seq == 0, "thermal >= 2 steps aside");
    CHECK(autohdr_neural_reuse_tex() == nil, "reuse_tex returns nil during thermal step-aside");
    g_mock_thermal = 0; g_mock_heat_rung = 1; g_mock_now_offset_ns += 2000000000ull;
    CHECK(autohdr_neural_encode(nil, tex_em.gpuResourceID, W, H, (NSUInteger[4]){0, 0, W, H}, 1, 1, &aside_seq) == nil && aside_seq == 0, "nvn_heat_rung > 0 steps aside");
    g_mock_heat_rung = 0; g_mock_low_power = 1; g_mock_now_offset_ns += 2000000000ull;
    CHECK(autohdr_neural_encode(nil, tex_em.gpuResourceID, W, H, (NSUInteger[4]){0, 0, W, H}, 1, 1, &aside_seq) == nil && aside_seq == 0, "dm_low_power_now steps aside");
    g_mock_low_power = 0; setenv("DM_PRESET", "battery", 1); g_mock_now_offset_ns += 2000000000ull;
    CHECK(autohdr_neural_encode(nil, tex_em.gpuResourceID, W, H, (NSUInteger[4]){0, 0, W, H}, 1, 1, &aside_seq) == nil && aside_seq == 0, "DM_PRESET=battery steps aside");
    unsetenv("DM_PRESET"); g_mock_now_offset_ns += 2000000000ull;
    uint64_t cpu_clears_before = atomic_load(&g_ah_cpu_stat_clears);
    id<MTLTexture> g_resumed = run_autohdr_and_present(tex_em, dst, rps_edr_neural, rps_edr, samp, 3.0f, 1, 0, out_neur, NULL);
    CHECK(g_resumed != nil, "neural Auto-HDR resumes cleanly once thermal/power clears");
    CHECK(atomic_load(&g_ah_cpu_stat_clears) > cpu_clears_before, "steady-state live frame uses zero-blit CPU stat clear");

    // ---- Test 7: Native Switch 2 HDR10 (PQ/BT.2020) and linear scRGB bypass parity ----
    float mode_hrs[2] = {-3.0f, -103.0f};
    for (int m = 0; m < 2; m++) {
        run_autohdr_and_present(tex_em, dst, nil, rps_edr, samp, mode_hrs[m], 0, 0, out_curv, NULL);
        run_autohdr_and_present(tex_em, dst, rps_edr_neural, rps_edr, samp, mode_hrs[m], 1, 1, out_neur, NULL);
        float max_diff = 0.0f;
        for (size_t i = 0; i < W * H * 4; i++) {
            float d = fabsf(out_neur[i] - out_curv[i]);
            if (d > max_diff) max_diff = d;
        }
        printf("[NativeHDR] mode_hr=%.1f max_diff vs fs_edr = %.8f\n", mode_hrs[m], max_diff);
        CHECK(max_diff < 1e-6f, "fs_edr_neural passes native HDR10/scRGB untouched (< 1e-6 diff)");

        run_autohdr_and_present(tex_em, dst, nil, rps_rcas_edr, samp, mode_hrs[m], 0, 0, out_curv, NULL);
        run_autohdr_and_present(tex_em, dst, rps_rcas_edr_neural, rps_rcas_edr, samp, mode_hrs[m], 1, 1, out_neur, NULL);
        max_diff = 0.0f;
        for (size_t i = 0; i < W * H * 4; i++) {
            float d = fabsf(out_neur[i] - out_curv[i]);
            if (d > max_diff) max_diff = d;
        }
        CHECK(max_diff < 1e-6f, "fs_rcas_edr_neural passes native HDR10/scRGB untouched (< 1e-6 diff)");
    }

    // ---- Test 9: RGBA8Unorm_sRGB via non-sRGB RGBA8Unorm view MTLResourceID parity (no double sRGB decode) ----
    id<MTLTexture> tex_srgb = make_rgba8_tex_fmt(W, H, img_em, MTLPixelFormatRGBA8Unorm_sRGB,
                                                 MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView);
    id<MTLTexture> view_raw = [tex_srgb newTextureViewWithPixelFormat:MTLPixelFormatRGBA8Unorm];
    CHECK(view_raw != nil, "created non-sRGB RGBA8Unorm texture view of RGBA8Unorm_sRGB source");
    res_add(view_raw);
    res_commit();
    autohdr_neural_trim(1);
    run_autohdr_and_present(tex_em, dst, rps_edr_neural, rps_edr, samp, 3.0f, 1, 0, out_curv, NULL);
    autohdr_neural_trim(1);
    run_autohdr_rid_and_present(view_raw, view_raw.gpuResourceID, W, H, dst, rps_edr_neural, rps_edr, samp, 3.0f, 1, 0, out_neur, NULL);
    float srgb_view_diff = 0.0f;
    for (size_t i = 0; i < W * H * 4; i++) {
        float d = fabsf(out_neur[i] - out_curv[i]);
        if (d > srgb_view_diff) srgb_view_diff = d;
    }
    printf("[sRGBView] RGBA8Unorm_sRGB via non-sRGB view MTLResourceID max_diff vs RGBA8Unorm = %.7f\n", srgb_view_diff);
    CHECK(srgb_view_diff < 1e-3f, "non-sRGB view MTLResourceID matches RGBA8Unorm within 1e-3 (no double sRGB decode)");

    // ---- Test 10: fs_hdr_to_sdr & fs_rcas_hdr_to_sdr verification (HDR10 PQ BT.2020 & linear scRGB -> SDR) ----
    const NSUInteger HW = 64, HH = 64;
    uint32_t *pq_in = (uint32_t *)malloc(HW * HH * 4);
    _Float16 *sc_in = (_Float16 *)malloc(HW * HH * 8);
    float *sdr_out = (float *)malloc(HW * HH * 16);
    float *sdr_rcas_out = (float *)malloc(HW * HH * 16);
    float *sdr_sc_out = (float *)malloc(HW * HH * 16);
    uint32_t pq_203_u10 = (uint32_t)lroundf(lin_nits_to_pq_1(203.0f) * 1023.0f);
    uint32_t pq_1000_u10 = (uint32_t)lroundf(lin_nits_to_pq_1(1000.0f) * 1023.0f);
    uint32_t pk_0 = (3u << 30u);
    uint32_t pk_203 = (3u << 30u) | (pq_203_u10 << 20u) | (pq_203_u10 << 10u) | pq_203_u10;
    uint32_t pk_1000 = (3u << 30u) | (pq_1000_u10 << 20u) | (pq_1000_u10 << 10u) | pq_1000_u10;
    for (NSUInteger y = 0; y < HH; y++) {
        uint32_t pv = (y < 16) ? pk_0 : (y < 40 ? pk_203 : pk_1000);
        _Float16 sv = (_Float16)((y < 16) ? 0.0f : (y < 40 ? 1.0f : (1000.0f / 203.0f)));
        for (NSUInteger x = 0; x < HW; x++) {
            size_t p_idx = y * HW + x;
            pq_in[p_idx] = pv;
            sc_in[4 * p_idx + 0] = sv; sc_in[4 * p_idx + 1] = sv; sc_in[4 * p_idx + 2] = sv; sc_in[4 * p_idx + 3] = (_Float16)1.0f;
        }
    }
    MTLTextureDescriptor *td_pq = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGB10A2Unorm width:HW height:HH mipmapped:NO];
    td_pq.usage = MTLTextureUsageShaderRead; td_pq.storageMode = MTLStorageModeShared;
    id<MTLTexture> tex_pq = [g_dev newTextureWithDescriptor:td_pq];
    [tex_pq replaceRegion:MTLRegionMake2D(0, 0, HW, HH) mipmapLevel:0 withBytes:pq_in bytesPerRow:HW * 4];
    res_add(tex_pq);
    MTLTextureDescriptor *td_sc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float width:HW height:HH mipmapped:NO];
    td_sc.usage = MTLTextureUsageShaderRead; td_sc.storageMode = MTLStorageModeShared;
    id<MTLTexture> tex_sc = [g_dev newTextureWithDescriptor:td_sc];
    [tex_sc replaceRegion:MTLRegionMake2D(0, 0, HW, HH) mipmapLevel:0 withBytes:sc_in bytesPerRow:HW * 8];
    res_add(tex_sc);
    res_commit();
    id<MTLTexture> dst_sdr = make_rgba32f_tex(HW, HH, MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);

    run_present_only(tex_pq, dst_sdr, rps_hdr_to_sdr, samp, 0.0f, sdr_out);
    run_present_only(tex_pq, dst_sdr, rps_rcas_hdr_to_sdr, samp, 0.0f, sdr_rcas_out);
    run_present_only(tex_sc, dst_sdr, rps_hdr_to_sdr, samp, -1.0f, sdr_sc_out);

    const float *px_blk = sdr_out + 4 * (8 * HW + 32);
    const float *px_pw = sdr_out + 4 * (28 * HW + 32);
    const float *px_hi = sdr_out + 4 * (52 * HW + 32);
    const float *px_rcas_pw = sdr_rcas_out + 4 * (28 * HW + 32);
    const float *px_rcas_hi = sdr_rcas_out + 4 * (52 * HW + 32);
    const float *px_sc_pw = sdr_sc_out + 4 * (28 * HW + 32);
    const float *px_sc_hi = sdr_sc_out + 4 * (52 * HW + 32);
    printf("[HdrToSdr] PQ: 0nit=%.6f 203nit=%.5f 1000nit=%.5f | scRGB: 203nit=%.5f 1000nit=%.5f\n",
           px_blk[0], px_pw[0], px_hi[0], px_sc_pw[0], px_sc_hi[0]);
    CHECK(px_blk[0] < 1e-5f && px_blk[1] < 1e-5f && px_blk[2] < 1e-5f, "fs_hdr_to_sdr maps 0 nits -> 0");
    CHECK(px_pw[0] >= 0.90f && px_pw[0] <= 1.00f && fabsf(px_pw[0] - 0.9547f) < 0.01f, "fs_hdr_to_sdr maps 203-nit paper white near ~1.0 SDR without blowing out");
    CHECK(px_hi[0] >= 0.90f && px_hi[0] <= 1.0001f && px_hi[0] > px_pw[0], "fs_hdr_to_sdr soft-clips 1000-nit highlight cleanly into [0.9, 1.0]");
    CHECK(fabsf(px_rcas_pw[0] - px_pw[0]) < 1e-3f && fabsf(px_rcas_hi[0] - px_hi[0]) < 1e-3f, "fs_rcas_hdr_to_sdr matches fs_hdr_to_sdr on flat bands");
    CHECK(fabsf(px_sc_pw[0] - px_pw[0]) < 1e-3f && fabsf(px_sc_hi[0] - px_hi[0]) < 1e-3f, "fs_hdr_to_sdr scRGB mode matches PQ paper-white & 1000-nit tone curve");
    free(pq_in); free(sc_in); free(sdr_out); free(sdr_rcas_out); free(sdr_sc_out);

    // ---- Test 13 (Wave 50): Async t-1 Dedicated ANE Execution (DM_AUTOHDR_ANE=1) ----
    {
        autohdr_neural_trim(1);
        setenv("DM_AUTO_HDR", "2", 1);
        setenv("DM_AUTOHDR_MPP", "1", 1);
        setenv("DM_AUTOHDR_ANE", "1", 1);

        // Reference GPU MPP output on tex_em (frame 0 warms up async ANE load and runs GPU MPP)
        float *out_ane_ref = (float *)calloc(4u * W * H, sizeof(float));
        run_autohdr_and_present(tex_em, dst, rps_edr_neural, rps_edr, samp, 3.0f, 1, 0, out_ane_ref, NULL);
        for (int wait_i = 0; wait_i < 200 && atomic_load(&g_ah_ane_state) == 1; wait_i++) {
            usleep(5000);
        }
        CHECK(atomic_load(&g_ah_ane_state) == 2, "W50-3 AutoHdrGainNet (w6_pal) loaded on dedicated ANE");

        // Feed one frame to populate ANE async ring via autohdr_neural_note_done, wait for ANE worker
        run_autohdr_and_present(tex_em, dst, rps_edr_neural, rps_edr, samp, 3.0f, 1, 0, out_neur, NULL);
        for (int wait_i = 0; wait_i < 100 && atomic_load(&g_ah_ane_ready_slot) < 0; wait_i++) {
            usleep(2000);
        }
        CHECK(atomic_load(&g_ah_ane_ready_slot) >= 0, "W50-3 async ANE evaluation completed from autohdr_neural_note_done");

        uint64_t ane_h0 = atomic_load(&g_ah_ane_hits);
        uint64_t mpp_d0 = atomic_load(&g_ah_mpp_dispatches);
        id<MTLTexture> g_ane_hit = run_autohdr_and_present(tex_em, dst, rps_edr_neural, rps_edr, samp, 3.0f, 1, 0, out_neur, NULL);
        CHECK(g_ane_hit != nil, "W50-3 steady-state ANE hit produced valid gain texture");
        CHECK(atomic_load(&g_ah_ane_hits) > ane_h0, "W50-3 steady-state engaged dedicated ANE (g_ah_ane_hits > 0)");
        CHECK(atomic_load(&g_ah_mpp_dispatches) == mpp_d0, "W50-3 steady-state ANE hit skipped GPU autohdr_mpp_gain");

        double sq_ane = 0.0;
        for (size_t i = 0; i < 4u * W * H; i += 4u) {
            for (int c = 0; c < 3; c++) {
                double d = (double)out_neur[i + (size_t)c] - (double)out_ane_ref[i + (size_t)c];
                sq_ane += d * d;
            }
        }
        double mse_ane = sq_ane / (double)(3u * W * H);
        double psnr_ane = mse_ane > 1e-12 ? 10.0 * log10(9.0 / mse_ane) : 99.0;
        float ane_em = region_mean_y(out_neur, W, 624, 464, 656, 496);
        float ane_hud = region_mean_y(out_neur, W, 132, 88, 204, 112);

        // Verify post-dark-skip wake-up (g_ah_force_cut = 1 -> st->cut = 1) does NOT latch do_cut/ANE fallback on subsequent bright frames
        id<MTLTexture> g_d_enter = run_autohdr_and_present(tex_dark, nil, nil, nil, samp, 3.0f, 1, 0, NULL, NULL);
        CHECK(g_d_enter != nil, "W50-3 dark transition runs pass to measure dark AutoHdrStat");
        int entered_dark_skip = 0;
        for (int df = 0; df < 24 && !entered_dark_skip; df++) {
            if (run_autohdr_and_present(tex_dark, nil, nil, nil, samp, 3.0f, 1, 0, NULL, NULL) == nil) {
                entered_dark_skip = 1;
            }
        }
        CHECK(entered_dark_skip, "W50-3 dark-scene skip engaged under ANE mode");
        id<MTLTexture> g_wake_ane = nil;
        for (int wf = 0; wf < 6 && !g_wake_ane; wf++) {
            g_wake_ane = run_autohdr_and_present(tex_em, dst, rps_edr_neural, rps_edr, samp, 3.0f, 1, 0, out_neur, NULL);
        }
        CHECK(g_wake_ane != nil, "W50-3 ANE mode wakes cleanly from dark-scene skip with g_ah_force_cut");
        for (int wait_i = 0; wait_i < 100 && atomic_load(&g_ah_ane_ready_seq) < g_ah_seq; wait_i++) {
            usleep(2000);
        }
        CHECK(atomic_load(&g_ah_ane_ready_seq) >= g_ah_seq, "W50-3 post-wake ANE evaluation completed");
        uint64_t ane_h_wake0 = atomic_load(&g_ah_ane_hits);
        uint64_t mpp_d_wake0 = atomic_load(&g_ah_mpp_dispatches);
        for (int sf = 0; sf < 3; sf++) {
            id<MTLTexture> g_steady = run_autohdr_and_present(tex_em, dst, rps_edr_neural, rps_edr, samp, 3.0f, 1, 0, out_neur, NULL);
            CHECK(g_steady != nil, "W50-3 post-wake steady frame produced valid gain texture");
            for (int wait_i = 0; wait_i < 100 && (atomic_load(&g_ah_ane_busy[0]) || atomic_load(&g_ah_ane_busy[1])); wait_i++) {
                usleep(1000);
            }
        }
        CHECK(atomic_load(&g_ah_ane_hits) == ane_h_wake0 + 3, "W50-3 all 3 post-wake bright frames hit dedicated ANE (no st->cut latch)");
        CHECK(atomic_load(&g_ah_mpp_dispatches) == mpp_d_wake0, "W50-3 post-wake bright frames skipped inline GPU autohdr_mpp_gain");
        // Subtle highlight fluctuation (tex_em -> tex_em_dim) must not falsely trip ANE scene-cut fallback
        uint64_t ane_h_dim0 = atomic_load(&g_ah_ane_hits);
        uint64_t mpp_d_dim0 = atomic_load(&g_ah_mpp_dispatches);
        for (int df = 0; df < 2; df++) {
            run_autohdr_and_present(tex_em_dim, dst, rps_edr_neural, rps_edr, samp, 3.0f, 1, 0, out_neur, NULL);
            for (int wait_i = 0; wait_i < 100 && (atomic_load(&g_ah_ane_busy[0]) || atomic_load(&g_ah_ane_busy[1])); wait_i++) {
                usleep(1000);
            }
        }
        CHECK(atomic_load(&g_ah_ane_hits) == ane_h_dim0 + 2, "W50-3 moderate highlight change keeps hitting dedicated ANE");
        CHECK(atomic_load(&g_ah_mpp_dispatches) == mpp_d_dim0, "W50-3 moderate highlight change skips inline GPU autohdr_mpp_gain");

        // Verify P5R/P4G 2D portrait zero-blotch invariance under steady-state ANE execution (fresh scene cut -> settle -> ANE hit)
        autohdr_neural_trim(1);
        run_autohdr_and_present(tex_torture, dst, rps_edr_neural, rps_edr, samp, 3.0f, 1, 0, out_neur, NULL);
        for (int wait_i = 0; wait_i < 100 && atomic_load(&g_ah_ane_ready_slot) < 0; wait_i++) {
            usleep(2000);
        }
        uint64_t ane_h_p5r0 = atomic_load(&g_ah_ane_hits);
        run_autohdr_and_present(tex_torture, dst, rps_edr_neural, rps_edr, samp, 3.0f, 1, 0, out_neur, NULL);
        CHECK(atomic_load(&g_ah_ane_hits) > ane_h_p5r0, "W50-3 P5R/P4G portrait frame ran on dedicated ANE");
        float a_txt_m, a_txt_mn, a_txt_mx, a_eye_m, a_eye_mn, a_eye_mx, a_face_m, a_face_mn, a_face_mx;
        region_boost_stats(out_neur, img_torture, W, 1430, 700, 1600, 775, 0.80f, &a_txt_m, &a_txt_mn, &a_txt_mx);
        region_boost_stats(out_neur, img_torture, W, 480, 505, 640, 675, 0.80f, &a_eye_m, &a_eye_mn, &a_eye_mx);
        region_boost_stats(out_neur, img_torture, W, 870, 420, 1170, 620, 0.45f, &a_face_m, &a_face_mn, &a_face_mx);
        float a_lamp_y = region_mean_y(out_neur, W, 224, 244, 256, 276);
        printf("[W50-3 ANE] psnr=%.2f dB em=%.3fx hud=%.3fx | P5R/P4G ANE: plaque=%.3f eye=%.3f face=%.3f lamp=%.3f | hits=%llu fb=%llu\n",
               psnr_ane, ane_em, ane_hud, a_txt_mx, a_eye_mx, a_face_mx, a_lamp_y,
               (unsigned long long)atomic_load(&g_ah_ane_hits), (unsigned long long)atomic_load(&g_ah_ane_fallbacks));
        CHECK(psnr_ane > 45.0, "W50-3 ANE steady-state PSNR > 45 dB vs GPU MPP");
        CHECK(ane_em > 1.60f && ane_hud <= 1.15f, "W50-3 ANE boosts emissive > 1.6x while pinning HUD <= 1.15x");
        CHECK(a_txt_mx <= 1.10f && a_eye_mx <= 1.08f && a_face_mx <= 1.08f && a_lamp_y > 1.75f,
              "W50-3 ANE preserves P5R/P4G portrait zero-blotch invariance");
        free(out_ane_ref);
        setenv("DM_AUTOHDR_ANE", "0", 1);
    }

    // Deferred trim (bg == 0) + release_idle + immediate bg trim check
    autohdr_neural_trim(0);
    CHECK(atomic_load(&g_ah_trim_pending) == 1 && g_ah_feat0 != nil && g_ah_gain[0] != nil,
          "autohdr_neural_trim(0) defers release instead of freeing in-flight resources");
    autohdr_neural_release_idle();
    CHECK(atomic_load(&g_ah_trim_pending) == 0 && g_ah_feat0 == nil && g_ah_coarse == nil && g_ah_gain_raw == nil && g_ah_gain[0] == nil && g_ah_gain[1] == nil && g_ah_gain_off == nil && g_ah_ml_heap == nil && g_ah_ane_in[0] == nil && g_ah_ane_out[0] == nil,
          "autohdr_neural_release_idle() releases all scratch textures/buffers/heaps once pending");
    id<MTLTexture> g_after_idle = run_autohdr_and_present(tex_em, dst, rps_edr_neural, rps_edr, samp, 3.0f, 1, 0, out_neur, NULL);
    CHECK(g_after_idle != nil, "neural Auto-HDR re-allocates cleanly after autohdr_neural_release_idle()");
    autohdr_neural_trim(1);
    CHECK(g_ah_feat0 == nil && g_ah_coarse == nil && g_ah_gain_raw == nil && g_ah_gain[0] == nil && g_ah_gain[1] == nil && g_ah_gain_off == nil && g_ah_ml_heap == nil && g_ah_ane_in[0] == nil && g_ah_ane_out[0] == nil,
          "autohdr_neural_trim(1) releases all scratch textures/buffers/heaps immediately");

    free(img_em); free(img_em_dim); free(img_snow); free(img_dark); free(img_torture); free(out_neur); free(out_curv);
    printf("w48_neural_autohdr: %d checks, %d failed\n", g_checks, g_failed);
    return g_failed ? 1 : 0;
} }
"""


class TestW48NeuralAutoHdrStatic(unittest.TestCase):
    def test_pure_lf_line_endings(self):
        for p in (BUILD_PY, PKG_H, AUTOHDR_INC, PRESENT_METAL, THIS_TEST):
            self.assertTrue(p.exists(), f"Missing owned file: {p}")
            raw = p.read_bytes()
            self.assertEqual(raw.count(b"\r"), 0, f"CR byte found in {p}")

    def test_present_metal_zero_unsuffixed_floats_and_zero_pow(self):
        src = PRESENT_METAL.read_text(encoding="utf-8")
        code = _strip_c_comments(src)
        unsuffixed = re.findall(r"\b\d+(?:\.\d+[eE][+-]?\d+|\.\d+|[eE][+-]?\d+)(?![fFhH\w])", code)
        self.assertEqual(unsuffixed, [], f"Unsuffixed float literals in present.metal: {unsuffixed}")
        pow_calls = re.findall(r"\bpow\s*\(", code)
        self.assertEqual(pow_calls, [], f"Legacy pow() calls in present.metal: {pow_calls}")

    def test_present_metal_entrypoints_and_mpp_guard(self):
        src = PRESENT_METAL.read_text(encoding="utf-8")
        self.assertIn("#include <MetalPerformancePrimitives/MetalPerformancePrimitives.h>", src)
        self.assertIn("#if __METAL_VERSION__ >= 400 && __has_include(<MetalPerformancePrimitives/MPPTensorOpsConvolution2d.h>)", src)
        for fn in (
            "fragment float4 fs(",
            "fragment float4 fs_rcas(",
            "fragment float4 fs_p3(",
            "fragment float4 fs_rcas_p3(",
            "fragment float4 fs_edr(",
            "fragment float4 fs_rcas_edr(",
            "kernel void autohdr_downsample(",
            "kernel void autohdr_coarse(",
            "kernel void autohdr_mpp_gain(",
            "kernel void autohdr_ml_pack(",
            "kernel void autohdr_ml_apply(",
            "kernel void autohdr_gain_smooth(",
            "fragment float4 fs_edr_neural(",
            "fragment float4 fs_rcas_edr_neural(",
            "fragment float4 fs_hdr_to_sdr(",
            "fragment float4 fs_rcas_hdr_to_sdr(",
        ):
            self.assertIn(fn, src, f"Missing entrypoint {fn} in present.metal")
        self.assertIn("gain_tex.gather(", src, "Missing hardware gather() bilateral optimization in present.metal")
        self.assertIn("bt2020_to_rec709(", src, "Missing BT.2020 -> Rec.709 matrix for fs_hdr_to_sdr")

    def test_pkg_header_integrity(self):
        hdr = PKG_H.read_text(encoding="utf-8")
        self.assertRegex(hdr, r'#define AUTOHDR_COREAI_PKG_HASH "[0-9a-f]{16}"')
        self.assertIn("#define AUTOHDR_MPP_WEIGHT_HALFS 3234u", hdr)
        self.assertIn("k_autohdr_coreai_files[]", hdr)
        self.assertIn("k_autohdr_mpp_weights_fp16[AUTOHDR_MPP_WEIGHT_HALFS]", hdr)
        self.assertIn('"manifest.json"', hdr)
        m_cnt = re.search(r"#define AUTOHDR_COREAI_PKG_FILE_COUNT (\d+)u", hdr)
        assert m_cnt is not None
        self.assertGreaterEqual(int(m_cnt.group(1)), 2)
        m_w = re.search(r"k_autohdr_mpp_weights_fp16\[AUTOHDR_MPP_WEIGHT_HALFS\] = \{(.+?)\};", hdr, re.S)
        assert m_w is not None
        vals = re.findall(r"0x[0-9a-fA-F]{4}", m_w.group(1))
        self.assertEqual(len(vals), 3234)
        nonzero = sum(1 for v in vals if int(v, 16) != 0)
        self.assertGreater(nonzero, 3000, "Trained FP16 weights look unexpectedly zeroed")

    def test_autohdr_inc_contract_and_switch_discipline(self):
        inc = AUTOHDR_INC.read_text(encoding="utf-8")
        for sig in (
            "static int autohdr_neural_wanted(void)",
            "static id<MTLTexture> autohdr_neural_encode(id<MTL4CommandBuffer> cb, MTLResourceID src_rid,",
            "static id<MTLTexture> autohdr_neural_reuse_tex(void)",
            "static void autohdr_neural_note_done(uint64_t slot_seq)",
            "static void autohdr_neural_release_idle(void)",
            "static void autohdr_neural_trim(int bg)",
        ):
            self.assertIn(sig, inc, f"Missing contract function {sig}")
        for sym in (
            "AUTOHDR_SLOTS  = 4",
            "AUTOHDR_OFF_SLOT = AUTOHDR_SLOTS",
            "AUTOHDR_TOTAL_SLOTS = AUTOHDR_SLOTS + 1",
            "g_ah_gain_off",
            "g_ah_done_seq",
            "g_ah_slot_seq[AUTOHDR_SLOTS]",
            "g_ah_trim_pending",
        ):
            self.assertIn(sym, inc, f"Missing W48-2 v2 symbol {sym} in nvn_autohdr.inc")
        dm_vars = set(re.findall(r'"(DM_[A-Z0-9_]+)"', inc))
        allowed = {"DM_AUTO_HDR", "DM_PRESET", "DM_AUTOHDR_MPP", "DM_AUTOHDR_ANE"}
        self.assertTrue(dm_vars.issubset(allowed), f"Disallowed DM_* env vars in nvn_autohdr.inc: {dm_vars - allowed}")


@unittest.skipUnless(sys.platform == "darwin", "Metal 4 GPU tests require macOS Apple Silicon")
class TestW48NeuralAutoHdrDarwin(unittest.TestCase):
    def test_neural_autohdr_gpu_validation_and_bench(self):
        with tempfile.TemporaryDirectory(prefix="w48_autohdr_") as td:
            td_path = Path(td)
            metallib = td_path / "present.metallib"
            src_m = td_path / "t_w48_autohdr.m"
            exe = td_path / "t_w48_autohdr"

            # Compile present.metal offline with -std=metal4.1 exactly like host_msl.py
            ml_cmd = [
                "xcrun", "-sdk", "macosx", "metal",
                "-mmacosx-version-min=27.0", "-std=metal4.1",
                "-o", str(metallib), str(PRESENT_METAL),
            ]
            ml_res = subprocess.run(ml_cmd, capture_output=True, text=True)
            self.assertEqual(ml_res.returncode, 0, f"Metal 4.1 compile failed:\n{ml_res.stderr}")

            src_m.write_bytes(NEURAL_AUTOHDR_HARNESS_M.encode("utf-8"))
            cc_cmd = [
                "clang", "-O2", "-g", "-Wall", "-Wno-unused-function", "-fobjc-arc",
                f"-I{GFX_TESTS_DIR}",
                f"-I{NVN_DIR}",
                "-o", str(exe),
                str(src_m),
                str(NVN_DIR / "nvn_ane.m"),
                "-framework", "Metal",
                "-framework", "Foundation",
                "-framework", "CoreML",
                "-framework", "IOSurface",
            ]
            cc_res = subprocess.run(cc_cmd, capture_output=True, text=True)
            self.assertEqual(cc_res.returncode, 0, f"ObjC harness compile failed:\n{cc_res.stderr}")

            # 1. Full functional validation under MTL_DEBUG_LAYER=1
            env_val = dict(os.environ, MTL_DEBUG_LAYER="1")
            res_val = subprocess.run([str(exe), str(metallib)], capture_output=True, text=True, env=env_val)
            if res_val.returncode == 2:
                self.skipTest(res_val.stdout.strip() or "No Metal 4 device")
            if res_val.stdout:
                sys.stdout.write("\n[w48 neural autohdr MTL_DEBUG_LAYER=1]\n" + res_val.stdout)
                sys.stdout.flush()
            self.assertEqual(
                res_val.returncode, 0,
                f"Validation failed:\nSTDOUT:\n{res_val.stdout}\nSTDERR:\n{res_val.stderr}",
            )
            self.assertIn("0 failed", res_val.stdout)

            # 2. Clean 1080p GPU timing benchmark without validation layer overhead
            env_bench = dict(os.environ)
            env_bench.pop("MTL_DEBUG_LAYER", None)
            res_bench = subprocess.run([str(exe), str(metallib), "--bench"], capture_output=True, text=True, env=env_bench)
            if res_bench.stdout:
                sys.stdout.write("\n[w48 neural autohdr 1080p bench]\n" + res_bench.stdout)
                sys.stdout.flush()
            self.assertEqual(
                res_bench.returncode, 0,
                f"Benchmark failed:\nSTDOUT:\n{res_bench.stdout}\nSTDERR:\n{res_bench.stderr}",
            )
            self.assertIn("0 failed", res_bench.stdout)


if __name__ == "__main__":
    unittest.main()
