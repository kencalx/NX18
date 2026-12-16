"""Wave 55 Track 4 (W55-4): present.metal Auto-HDR Coarse Pre-Pass Read Cut, 50% TG SRAM Diet,
sdr_to_p3 SFU Polynomial Diet & FP16 exp2 Bilateral Weights.

Cross-platform static checks (Windows + macOS):
  - Pure LF (CR == 0) in present.metal, nvn_autohdr.inc, and this test.
  - Zero unsuffixed floating-point literals and zero legacy pow() calls in present.metal.
  - autohdr_coarse_box pre-pass + half4 tg_c[26][26] 50% TG SRAM diet + standalone feat0 fallback.
  - sdr_to_p3 neutral fast-bypass + FMA minimax polynomials (zero powr()) with exact Python
    verification against IEEE FP64 (< 1e-5 / < 0.01 10-bit LSB, monotonic, f(0)=0, f(1)=1).
  - autohdr_gain_smooth native FP16 exp2(half(...)) bilateral range weights.
  - nvn_autohdr.inc g_ah_box + g_ah_pso_box wiring, maxTextureBindCount >= 5, release_idle & trim(1)
    cleanup, and DM_* switch discipline.

Darwin-native Metal 4 GPU tests (MTL_DEBUG_LAYER=1, skipped cleanly on non-Darwin):
  1. present.metal compiles cleanly with -std=metal4.1 -mmacosx-version-min=27.0.
  2. fs_p3 polynomial vs IEEE FP64 exact pow across 4,096 RGB grid colors + 256 neutrals:
     max abs error < 1e-5 (<< 0.25/1023 LSB), exact neutral identity, plus 1080p GPU timing vs powr.
  3. autohdr_coarse_box + autohdr_coarse (half4 tg_c) vs standalone feat0 fallback:
     max abs diff < 0.005 and PSNR > 60 dB.
  4. Full autohdr_neural_encode + fs_edr_neural under MTL_DEBUG_LAYER=1 with 0 validation errors,
     plus g_ah_box lifecycle across autohdr_neural_release_idle() and autohdr_neural_trim(1).
"""

from pathlib import Path
import math
import os
import re
import struct
import subprocess
import sys
import tempfile
import unittest

REPO_ROOT = Path(__file__).resolve().parents[3]
NVN_DIR = REPO_ROOT / "dm" / "gfx" / "nvn"
MSL_DIR = REPO_ROOT / "dm" / "gfx" / "msl"
GFX_TESTS_DIR = REPO_ROOT / "dm" / "gfx" / "tests"

PRESENT_METAL = MSL_DIR / "present.metal"
AUTOHDR_INC = NVN_DIR / "nvn_autohdr.inc"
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


def _extract_fn_body(src: str, sig_prefix: str) -> str:
    idx = src.find(sig_prefix)
    assert idx >= 0, f"Function not found: {sig_prefix}"
    brace = src.find("{", idx)
    assert brace >= 0
    depth = 0
    for i in range(brace, len(src)):
        if src[i] == "{":
            depth += 1
        elif src[i] == "}":
            depth -= 1
            if depth == 0:
                return src[idx : i + 1]
    raise AssertionError(f"Unclosed braces in {sig_prefix}")


def _f32(x: float) -> float:
    return struct.unpack("<f", struct.pack("<f", x))[0]


def _extract_horner_coeffs(fn_body: str, var_name: str) -> list[float]:
    m0 = re.search(
        rf"float3\s+hi\s*=\s*fma\({re.escape(var_name)},\s*([+-]?\d+(?:\.\d+)?(?:[eE][+-]?\d+)?)f,\s*([+-]?\d+(?:\.\d+)?(?:[eE][+-]?\d+)?)f\);",
        fn_body,
    )
    assert m0 is not None, f"Initial Horner FMA not found for {var_name}"
    coeffs = [_f32(float(m0.group(1))), _f32(float(m0.group(2)))]
    for m in re.finditer(
        rf"hi\s*=\s*fma\(hi,\s*{re.escape(var_name)},\s*([+-]?\d+(?:\.\d+)?(?:[eE][+-]?\d+)?)f\);",
        fn_body,
    ):
        coeffs.append(_f32(float(m.group(1))))
    return coeffs


W55_HARNESS_M = r"""
#define T4_STANDALONE 1
#include "t_mtl4.h"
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

static id<MTLDevice> g_dev;
static id<MTLLibrary> g_present_lib;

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
static inline MTL4VisibilityOptions resource_vis(void) { return MTL4VisibilityOptionDevice; }
static uint64_t now_ns(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }
#define MLOG(fmt, ...) fprintf(stderr, "[mlog] " fmt "\n", ##__VA_ARGS__)

int dm_thermal_now(void) { return 0; }
int dm_low_power_now(void) { return 0; }
int nvn_heat_rung(void) { return 0; }
int front_env_copy(const char *name, char *out, size_t cap) {
    const char *e = getenv(name);
    if (cap) strlcpy(out, e ? e : "", cap);
    return e != NULL;
}

#include "nvn_autohdr.inc"

typedef struct { float rect[4]; float edge[4]; } CropParams;
typedef struct { float rect[4]; float edge[4]; float k[4]; } SharpParams;

static const char *k_powr_ref_msl =
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"struct V { float4 p [[position]]; float2 uv; };\n"
"vertex V vs_ref(uint id [[vertex_id]]) { float2 uv = float2((id << 1) & 2, id & 2); V o; o.p = float4(uv * float2(2.0f, -2.0f) + float2(-1.0f, 1.0f), 0.0f, 1.0f); o.uv = uv; return o; }\n"
"struct Crop { float4 rect; float4 edge; };\n"
"static float3 s2l(float3 c) { c = max(c, 0.0f); return select(powr(fma(c, 1.0f / 1.055f, 0.055f / 1.055f), 2.4f), c * (1.0f / 12.92f), c <= 0.04045f); }\n"
"static float3 l2s(float3 c) { c = max(c, 0.0f); return select(fma(1.055f, powr(max(c, 0.0031308f), 1.0f / 2.4f), -0.055f), c * 12.92f, c <= 0.0031308f); }\n"
"static float3 m709p3(float3 c) {\n"
"    return float3(0.8224621f * c.r + 0.1775380f * c.g, 0.0331941f * c.r + 0.9668058f * c.g, 0.0170827f * c.r + 0.0723974f * c.g + 0.9105199f * c.b);\n"
"}\n"
"fragment float4 fs_p3_powr_ref(V in [[stage_in]], texture2d<float> t [[texture(0)]], sampler s [[sampler(0)]], constant Crop& c [[buffer(0)]]) {\n"
"    float2 uv = clamp(in.uv * c.rect.zw + c.rect.xy, c.edge.xy, c.edge.zw);\n"
"    return float4(l2s(saturate(m709p3(s2l(t.sample(s, uv).rgb)))), 1.0f);\n"
"}\n";

static id<MTLRenderPipelineState> make_rps(id<MTLLibrary> lib, NSString *vs_name, NSString *fs_name, MTLPixelFormat pf) {
    NSError *e = nil;
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = t4_fn(lib, vs_name);
    d.fragmentFunction = t4_fn(lib, fs_name);
    d.colorAttachments[0].pixelFormat = pf;
    id<MTLRenderPipelineState> pso = t4_rps(d, &e);
    if (!pso) {
        fprintf(stderr, "PSO build failed for %s: %s\n", fs_name.UTF8String, e ? e.localizedDescription.UTF8String : "nil");
        abort();
    }
    return pso;
}

static inline double s2l_d(double x) {
    if (x <= 0.0) return 0.0;
    return x <= 0.04045 ? (x / 12.92) : pow((x + 0.055) / 1.055, 2.4);
}
static inline double l2s_d(double x) {
    if (x <= 0.0) return 0.0;
    if (x >= 1.0) return 1.0;
    return x <= 0.0031308 ? (x * 12.92) : (1.055 * pow(x, 1.0 / 2.4) - 0.055);
}
static inline void sdr_to_p3_d(double r, double g, double b, double out[3]) {
    double lr = s2l_d(r), lg = s2l_d(g), lb = s2l_d(b);
    double pr = fmin(fmax(0.8224621 * lr + 0.1775380 * lg, 0.0), 1.0);
    double pg = fmin(fmax(0.0331941 * lr + 0.9668058 * lg, 0.0), 1.0);
    double pb = fmin(fmax(0.0170827 * lr + 0.0723974 * lg + 0.9105199 * lb, 0.0), 1.0);
    out[0] = l2s_d(pr); out[1] = l2s_d(pg); out[2] = l2s_d(pb);
}
static inline float tonemap_aces_1(float x) {
    float v = (x * (2.51f * x + 0.03f)) / (x * (2.43f * x + 0.59f) + 0.14f);
    return v < 0.0f ? 0.0f : (v > 1.0f ? 1.0f : v);
}
static inline uint8_t to_u8(float srgb) {
    int v = (int)lroundf((srgb < 0.0f ? 0.0f : (srgb > 1.0f ? 1.0f : srgb)) * 255.0f);
    return (uint8_t)(v < 0 ? 0 : (v > 255 ? 255 : v));
}
static double median_d(double *a, int n) {
    for (int i = 1; i < n; i++) {
        double v = a[i]; int j = i - 1;
        while (j >= 0 && a[j] > v) { a[j + 1] = a[j]; j--; }
        a[j + 1] = v;
    }
    return a[n / 2];
}
static float region_mean_y(const float *img, NSUInteger w, NSUInteger x0, NSUInteger y0, NSUInteger x1, NSUInteger y1) {
    double sum = 0.0; uint64_t cnt = 0;
    for (NSUInteger y = y0; y < y1; y++) {
        for (NSUInteger x = x0; x < x1; x++) {
            const float *p = img + 4 * (y * w + x);
            sum += 0.2289746 * p[0] + 0.6917385 * p[1] + 0.0792869 * p[2];
            cnt++;
        }
    }
    return (float)(sum / (double)(cnt ? cnt : 1));
}

int main(int argc, char **argv) { @autoreleasepool {
    if (argc < 2) { fprintf(stderr, "usage: %s <present.metallib> [--bench]\n", argv[0]); return 1; }
    int do_bench = (argc >= 3 && !strcmp(argv[2], "--bench"));
    g_dev = t4_dev();
    NSError *e = nil;
    NSURL *lib_url = [NSURL fileURLWithPath:[NSString stringWithUTF8String:argv[1]]];
    g_present_lib = [g_dev newLibraryWithURL:lib_url error:&e];
    if (!g_present_lib) {
        fprintf(stderr, "Failed to load metallib: %s\n", e ? e.localizedDescription.UTF8String : "nil");
        return 1;
    }
    CHECK(g_present_lib != nil, "loaded -std=metal4.1 present.metallib");

    MTLSamplerDescriptor *sd_near = [MTLSamplerDescriptor new];
    sd_near.minFilter = sd_near.magFilter = MTLSamplerMinMagFilterNearest;
    sd_near.sAddressMode = sd_near.tAddressMode = MTLSamplerAddressModeClampToEdge;
    sd_near.supportArgumentBuffers = YES;
    id<MTLSamplerState> samp_near = [g_dev newSamplerStateWithDescriptor:sd_near];

    MTLSamplerDescriptor *sd_lin = [MTLSamplerDescriptor new];
    sd_lin.minFilter = sd_lin.magFilter = MTLSamplerMinMagFilterLinear;
    sd_lin.sAddressMode = sd_lin.tAddressMode = MTLSamplerAddressModeClampToEdge;
    sd_lin.supportArgumentBuffers = YES;
    id<MTLSamplerState> samp_lin = [g_dev newSamplerStateWithDescriptor:sd_lin];

    id<MTLRenderPipelineState> rps_p3 = make_rps(g_present_lib, @"vs", @"fs_p3", MTLPixelFormatRGBA32Float);
    id<MTLRenderPipelineState> rps_edr = make_rps(g_present_lib, @"vs", @"fs_edr", MTLPixelFormatRGBA32Float);
    id<MTLRenderPipelineState> rps_edr_neural = make_rps(g_present_lib, @"vs", @"fs_edr_neural", MTLPixelFormatRGBA32Float);

    id<MTLLibrary> lib_ref = t4_lib([NSString stringWithUTF8String:k_powr_ref_msl], nil, &e);
    CHECK(lib_ref != nil, "compiled powr reference shader");
    id<MTLRenderPipelineState> rps_p3_ref = make_rps(lib_ref, @"vs_ref", @"fs_p3_powr_ref", MTLPixelFormatRGBA32Float);

    if (do_bench) {
        const NSUInteger BW = 1920, BH = 1080;
        uint8_t *px = (uint8_t *)malloc(BW * BH * 4);
        for (NSUInteger y = 0; y < BH; y++) {
            for (NSUInteger x = 0; x < BW; x++) {
                size_t i = 4 * (y * BW + x);
                if (y < BH / 3) {
                    uint8_t g = (uint8_t)((x * 255) / BW);
                    px[i + 0] = g; px[i + 1] = g; px[i + 2] = g; px[i + 3] = 255;
                } else {
                    px[i + 0] = (uint8_t)((x * 255) / BW);
                    px[i + 1] = (uint8_t)((y * 255) / BH);
                    px[i + 2] = (uint8_t)(((x ^ y) & 255));
                    px[i + 3] = 255;
                }
            }
        }
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:BW height:BH mipmapped:NO];
        td.usage = MTLTextureUsageShaderRead; td.storageMode = MTLStorageModeShared;
        id<MTLTexture> tsrc = [g_dev newTextureWithDescriptor:td];
        [tsrc replaceRegion:MTLRegionMake2D(0, 0, BW, BH) mipmapLevel:0 withBytes:px bytesPerRow:BW * 4];
        res_add(tsrc);
        MTLTextureDescriptor *od = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA32Float width:BW height:BH mipmapped:NO];
        od.usage = MTLTextureUsageRenderTarget; od.storageMode = MTLStorageModePrivate;
        id<MTLTexture> tdst = [g_dev newTextureWithDescriptor:od];
        res_add(tdst);
        res_commit();
        CropParams cp = {{0.0f, 0.0f, 1.0f, 1.0f}, {0.5f / (float)BW, 0.5f / (float)BH, 1.0f - 0.5f / (float)BW, 1.0f - 0.5f / (float)BH}};
        const int WARMUP = 6, ITERS = 25, PASSES = 12;
        double s_poly[ITERS], s_powr[ITERS];
        id<MTLRenderPipelineState> psos[2] = {rps_p3, rps_p3_ref};
        double *arrs[2] = {s_poly, s_powr};
        for (int m = 0; m < 2; m++) {
            for (int it = 0; it < WARMUP + ITERS; it++) {
                T4 *t = t4_begin();
                for (int p = 0; p < PASSES; p++) {
                    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
                    rp.colorAttachments[0].texture = tdst;
                    rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
                    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
                    id<MTL4RenderCommandEncoder> re = t4_pass(t, rp);
                    [re setRenderPipelineState:t4_keep(t, psos[m])];
                    t4_tex(t, re, T4_FS, tsrc, 0);
                    t4_samp(t, re, T4_FS, samp_lin, 0);
                    t4_bytes(t, re, T4_FS, &cp, sizeof cp, 0);
                    [re drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                    t4_end(t, re);
                }
                uint64_t t0 = now_ns();
                long st = t4_wait(t);
                uint64_t t1 = now_ns();
                CHECK(st == MTLCommandBufferStatusCompleted, "bench fs_p3 completed");
                if (it >= WARMUP) arrs[m][it - WARMUP] = ((double)(t1 - t0) * 1e-6) / (double)PASSES;
            }
        }
        printf("BENCH_W55_FS_P3_1080P: poly_ms=%.4f powr_ref_ms=%.4f\n", median_d(s_poly, ITERS), median_d(s_powr, ITERS));
        free(px);
        printf("w55_bench: %d checks, %d failed\n", g_checks, g_failed);
        return g_failed ? 1 : 0;
    }

    // ---- Test 1: sdr_to_p3 polynomial vs IEEE FP64 across 4,096 RGB grid + 256 neutrals ----
    {
        const NSUInteger GW = 64, GH = 68; // 64*64 = 4096 grid + 64*4 = 256 neutrals
        float *in_px = (float *)calloc(GW * GH * 4, sizeof(float));
        float *out_px = (float *)calloc(GW * GH * 4, sizeof(float));
        size_t idx = 0;
        for (int r = 0; r < 16; r++) {
            for (int g = 0; g < 16; g++) {
                for (int b = 0; b < 16; b++) {
                    in_px[4 * idx + 0] = (float)r / 15.0f;
                    in_px[4 * idx + 1] = (float)g / 15.0f;
                    in_px[4 * idx + 2] = (float)b / 15.0f;
                    in_px[4 * idx + 3] = 1.0f;
                    idx++;
                }
            }
        }
        for (int n = 0; n < 256; n++) {
            float v = (float)n / 255.0f;
            in_px[4 * idx + 0] = v;
            in_px[4 * idx + 1] = v;
            in_px[4 * idx + 2] = v;
            in_px[4 * idx + 3] = 1.0f;
            idx++;
        }
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA32Float width:GW height:GH mipmapped:NO];
        td.usage = MTLTextureUsageShaderRead; td.storageMode = MTLStorageModeShared;
        id<MTLTexture> tsrc = [g_dev newTextureWithDescriptor:td];
        [tsrc replaceRegion:MTLRegionMake2D(0, 0, GW, GH) mipmapLevel:0 withBytes:in_px bytesPerRow:GW * 16];
        res_add(tsrc);
        MTLTextureDescriptor *od = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA32Float width:GW height:GH mipmapped:NO];
        od.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead; od.storageMode = MTLStorageModeShared;
        id<MTLTexture> tdst = [g_dev newTextureWithDescriptor:od];
        res_add(tdst);
        res_commit();

        CropParams cp = {{0.0f, 0.0f, 1.0f, 1.0f}, {0.5f / (float)GW, 0.5f / (float)GH, 1.0f - 0.5f / (float)GW, 1.0f - 0.5f / (float)GH}};
        T4 *t = t4_begin();
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = tdst;
        rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTL4RenderCommandEncoder> re = t4_pass(t, rp);
        [re setRenderPipelineState:t4_keep(t, rps_p3)];
        t4_tex(t, re, T4_FS, tsrc, 0);
        t4_samp(t, re, T4_FS, samp_near, 0);
        t4_bytes(t, re, T4_FS, &cp, sizeof cp, 0);
        [re drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        t4_end(t, re);
        long st = t4_wait(t);
        CHECK(st == MTLCommandBufferStatusCompleted, "fs_p3 4096+256 grid completed");
        [tdst getBytes:out_px bytesPerRow:GW * 16 fromRegion:MTLRegionMake2D(0, 0, GW, GH) mipmapLevel:0];

        double max_err = 0.0, max_neut_err = 0.0;
        int nans = 0;
        for (size_t i = 0; i < GW * GH; i++) {
            double ref[3];
            sdr_to_p3_d(in_px[4 * i + 0], in_px[4 * i + 1], in_px[4 * i + 2], ref);
            for (int c = 0; c < 3; c++) {
                float v = out_px[4 * i + c];
                if (!isfinite(v)) nans++;
                double err = fabs((double)v - ref[c]);
                if (err > max_err) max_err = err;
            }
            if (i >= 4096) {
                double v0 = (double)in_px[4 * i + 0];
                for (int c = 0; c < 3; c++) {
                    double ne = fabs((double)out_px[4 * i + c] - v0);
                    if (ne > max_neut_err) max_neut_err = ne;
                }
            }
        }
        printf("[W55-4 sdr_to_p3] 4096+256 grid: max_abs_err=%.3e (%.4f 10-bit LSB) max_neutral_err=%.3e nans=%d\n",
               max_err, max_err * 1023.0, max_neut_err, nans);
        CHECK(nans == 0 && max_err < (0.25 / 1023.0), "sdr_to_p3 polynomial max error < 0.25 LSB at 10-bit");
        CHECK(max_err < 1e-5, "sdr_to_p3 polynomial max error < 1e-5 vs IEEE FP64");
        CHECK(max_neut_err < 1e-6, "sdr_to_p3 neutral fast-bypass preserves exact identity");
        free(in_px); free(out_px);
    }

    // ---- Test 2: autohdr_coarse_box + autohdr_coarse (half4 tg_c) vs standalone feat0 fallback ----
    {
        id<MTLComputePipelineState> pso_box = host_msl_cps_simd(mtl_comp4(), g_present_lib, @"autohdr_coarse_box", nil, &e);
        id<MTLComputePipelineState> pso_coarse = host_msl_cps_simd(mtl_comp4(), g_present_lib, @"autohdr_coarse", nil, &e);
        CHECK(pso_box != nil && pso_coarse != nil, "compiled autohdr_coarse_box and autohdr_coarse PSOs");

        const NSUInteger FW = AUTOHDR_GRID_W, FH = AUTOHDR_GRID_H;
        const NSUInteger CW = AUTOHDR_COARSE_W, CH = AUTOHDR_COARSE_H;
        _Float16 *f0 = (_Float16 *)calloc(FW * FH * 4, sizeof(_Float16));
        for (NSUInteger y = 0; y < FH; y++) {
            for (NSUInteger x = 0; x < FW; x++) {
                float dx = ((float)x - 80.0f) / 14.0f;
                float dy = ((float)y - 60.0f) / 12.0f;
                float d2 = dx * dx + dy * dy;
                float yl = 0.08f + 0.85f * expf(-0.45f * d2);
                float ymx = fminf(yl + 0.06f, 1.0f);
                float ymn = fmaxf(yl - 0.04f, 0.0f);
                float chr = 0.35f * expf(-0.30f * d2);
                if (x >= 160 && x < 210 && y >= 85 && y < 105) {
                    yl = ymx = ymn = 0.99f; chr = 0.01f;
                    if (x >= 175 && x < 195 && (x & 1)) { yl = ymn = 0.02f; ymx = 0.95f; }
                }
                size_t i = 4 * (y * FW + x);
                f0[i + 0] = (_Float16)yl; f0[i + 1] = (_Float16)ymx;
                f0[i + 2] = (_Float16)chr; f0[i + 3] = (_Float16)ymn;
            }
        }
        MTLTextureDescriptor *tf = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float width:FW height:FH mipmapped:NO];
        tf.usage = MTLTextureUsageShaderRead; tf.storageMode = MTLStorageModeShared;
        id<MTLTexture> tex_f0 = [g_dev newTextureWithDescriptor:tf];
        [tex_f0 replaceRegion:MTLRegionMake2D(0, 0, FW, FH) mipmapLevel:0 withBytes:f0 bytesPerRow:FW * 8];
        res_add(tex_f0);

        MTLTextureDescriptor *tc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float width:CW height:CH mipmapped:NO];
        tc.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite; tc.storageMode = MTLStorageModeShared;
        id<MTLTexture> tex_box = [g_dev newTextureWithDescriptor:tc];
        id<MTLTexture> tex_fast = [g_dev newTextureWithDescriptor:tc];
        id<MTLTexture> tex_ref = [g_dev newTextureWithDescriptor:tc];
        res_add(tex_box); res_add(tex_fast); res_add(tex_ref);

        MTLTextureDescriptor *td1 = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float width:1 height:1 mipmapped:NO];
        td1.usage = MTLTextureUsageShaderRead; td1.storageMode = MTLStorageModePrivate;
        id<MTLTexture> tex_dummy1x1 = [g_dev newTextureWithDescriptor:td1];
        res_add(tex_dummy1x1);

        id<MTLBuffer> pbuf = [g_dev newBufferWithLength:sizeof(autohdr_params_t) options:MTLResourceStorageModeShared];
        autohdr_params_t *pm = (autohdr_params_t *)pbuf.contents;
        memset(pm, 0, sizeof *pm);
        pm->gw = (uint32_t)FW; pm->gh = (uint32_t)FH;
        res_add(pbuf);
        res_commit();

        MTL4ArgumentTableDescriptor *ad = [MTL4ArgumentTableDescriptor new];
        ad.maxTextureBindCount = 5; ad.maxBufferBindCount = 2; ad.initializeBindings = YES;
        id<MTL4ArgumentTable> at = [g_dev newArgumentTableWithDescriptor:ad error:&e];
        CHECK(at != nil, "created 5-texture argument table for autohdr_coarse parity test");

        T4 *t = t4_begin();
        id<MTL4ComputeCommandEncoder> ce = [t->cb computeCommandEncoder];
        [ce setArgumentTable:at];
        // Fast path: autohdr_coarse_box -> autohdr_coarse with tex_box at [[texture(4)]]
        [at setTexture:tex_f0.gpuResourceID atIndex:0];
        [at setTexture:tex_box.gpuResourceID atIndex:1];
        [at setAddress:pbuf.gpuAddress atIndex:0];
        [ce setComputePipelineState:pso_box];
        [ce dispatchThreadgroups:MTLSizeMake((FW + 15ul) / 16ul, (FH + 15ul) / 16ul, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
        [ce barrierAfterEncoderStages:MTLStageDispatch beforeEncoderStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice];
        [at setTexture:tex_f0.gpuResourceID atIndex:0];
        [at setTexture:tex_fast.gpuResourceID atIndex:1];
        [at setTexture:tex_box.gpuResourceID atIndex:4];
        [at setAddress:pbuf.gpuAddress atIndex:0];
        [ce setComputePipelineState:pso_coarse];
        [ce dispatchThreadgroups:MTLSizeMake((CW + 15ul) / 16ul, (CH + 15ul) / 16ul, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
        // Fallback path: autohdr_coarse with 1x1 dummy at [[texture(4)]] (reads feat0 directly)
        [ce barrierAfterEncoderStages:MTLStageDispatch beforeEncoderStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice];
        [at setTexture:tex_f0.gpuResourceID atIndex:0];
        [at setTexture:tex_ref.gpuResourceID atIndex:1];
        [at setTexture:tex_dummy1x1.gpuResourceID atIndex:4];
        [at setAddress:pbuf.gpuAddress atIndex:0];
        [ce setComputePipelineState:pso_coarse];
        [ce dispatchThreadgroups:MTLSizeMake((CW + 15ul) / 16ul, (CH + 15ul) / 16ul, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
        [ce endEncoding];
        long st = t4_wait(t);
        CHECK(st == MTLCommandBufferStatusCompleted, "autohdr_coarse_box + fallback parity CB completed");

        _Float16 *out_fast = (_Float16 *)calloc(CW * CH * 4, sizeof(_Float16));
        _Float16 *out_ref = (_Float16 *)calloc(CW * CH * 4, sizeof(_Float16));
        [tex_fast getBytes:out_fast bytesPerRow:CW * 8 fromRegion:MTLRegionMake2D(0, 0, CW, CH) mipmapLevel:0];
        [tex_ref getBytes:out_ref bytesPerRow:CW * 8 fromRegion:MTLRegionMake2D(0, 0, CW, CH) mipmapLevel:0];
        double mx = 0.0, sq = 0.0;
        for (size_t i = 0; i < CW * CH * 4; i++) {
            double d = fabs((double)(float)out_fast[i] - (double)(float)out_ref[i]);
            if (d > mx) mx = d;
            sq += d * d;
        }
        double mse = sq / (double)(CW * CH * 4);
        double psnr = mse > 1e-12 ? 10.0 * log10(4.0 / mse) : 99.0;
        printf("[W55-4 autohdr_coarse] box pre-pass vs feat0 fallback: max_abs_diff=%.6f psnr=%.2f dB\n", mx, psnr);
        CHECK(mx < 0.005, "autohdr_coarse_box + half4 tg_c max_abs_diff < 0.005 vs feat0 fallback");
        CHECK(psnr > 60.0, "autohdr_coarse_box + half4 tg_c PSNR > 60 dB vs feat0 fallback");
        free(f0); free(out_fast); free(out_ref);
    }

    // ---- Test 3: Full autohdr_neural_encode + fs_edr_neural + g_ah_box lifecycle under MTL_DEBUG_LAYER=1 ----
    {
        setenv("DM_AUTO_HDR", "2", 1);
        setenv("DM_AUTOHDR_MPP", "1", 1);
        setenv("DM_AUTOHDR_ANE", "0", 1);
        const NSUInteger W = 1920, H = 1080;
        uint8_t *img = (uint8_t *)malloc(W * H * 4);
        float *out_f32 = (float *)malloc(W * H * 16);
        for (NSUInteger y = 0; y < H; y++) {
            for (NSUInteger x = 0; x < W; x++) {
                float dx = ((float)x - 640.0f) / 64.0f, dy = ((float)y - 480.0f) / 64.0f;
                float d2 = dx * dx + dy * dy;
                float sun = 6.5f * (0.72f * expf(-0.55f * d2) + 0.28f / powf(1.0f + 0.35f * d2, 1.6f));
                float sr = (float)l2s_d(tonemap_aces_1(0.08f + sun));
                float sg = (float)l2s_d(tonemap_aces_1(0.09f + sun * 0.88f));
                float sb = (float)l2s_d(tonemap_aces_1(0.11f + sun * 0.60f));
                if (x >= 120 && x < 216 && y >= 80 && y < 120) { sr = sg = sb = 1.0f; }
                size_t i = 4 * (y * W + x);
                img[i + 0] = to_u8(sr); img[i + 1] = to_u8(sg); img[i + 2] = to_u8(sb); img[i + 3] = 255;
            }
        }
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:W height:H mipmapped:NO];
        td.usage = MTLTextureUsageShaderRead; td.storageMode = MTLStorageModeShared;
        id<MTLTexture> tsrc = [g_dev newTextureWithDescriptor:td];
        [tsrc replaceRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0 withBytes:img bytesPerRow:W * 4];
        res_add(tsrc);
        MTLTextureDescriptor *od = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA32Float width:W height:H mipmapped:NO];
        od.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead; od.storageMode = MTLStorageModeShared;
        id<MTLTexture> tdst = [g_dev newTextureWithDescriptor:od];
        res_add(tdst);
        res_commit();

        NSUInteger r[4] = {0, 0, W, H};
        T4 *t = t4_begin();
        uint64_t seq = 0;
        id<MTLTexture> gtex = autohdr_neural_encode(t->cb, tsrc.gpuResourceID, W, H, r, 1, 0, &seq);
        CHECK(gtex != nil, "autohdr_neural_encode returned valid gain texture");
        CHECK(g_ah_box != nil && g_ah_box.width == AUTOHDR_COARSE_W && g_ah_box.height == AUTOHDR_COARSE_H,
              "g_ah_box allocated at 60x34 RGBA16Float");
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = tdst;
        rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTL4RenderCommandEncoder> re = t4_pass(t, rp);
        SharpParams sp = {{0.0f, 0.0f, 1.0f, 1.0f}, {0.5f / (float)W, 0.5f / (float)H, 1.0f - 0.5f / (float)W, 1.0f - 0.5f / (float)H}, {0.5f, 1.0f / (float)W, 1.0f / (float)H, 3.0f}};
        [re setRenderPipelineState:t4_keep(t, rps_edr_neural)];
        t4_tex(t, re, T4_FS, tsrc, 0);
        t4_tex(t, re, T4_FS, gtex, 1);
        t4_samp(t, re, T4_FS, samp_lin, 0);
        t4_bytes(t, re, T4_FS, &sp, sizeof sp, 0);
        [re drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        t4_end(t, re);
        long st = t4_wait(t);
        if (seq) autohdr_neural_note_done(seq);
        CHECK(st == MTLCommandBufferStatusCompleted, "full autohdr_neural_encode + fs_edr_neural CB completed");
        [tdst getBytes:out_f32 bytesPerRow:W * 16 fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
        float em_y = region_mean_y(out_f32, W, 624, 464, 656, 496);
        float hud_y = region_mean_y(out_f32, W, 132, 88, 204, 112);
        printf("[W55-4 NeuralEnd2End] em_y=%.3fx hud_y=%.3fx g_ah_box_alloc=%lu B\n",
               em_y, hud_y, (unsigned long)g_ah_box.allocatedSize);
        CHECK(em_y > 1.60f, "full pipeline boosts emissive > 1.60x EDR");
        CHECK(hud_y <= 1.15f, "full pipeline pins white HUD <= 1.15x EDR");

        // Verify g_ah_box cleanup in autohdr_neural_release_idle() and autohdr_neural_trim(1)
        autohdr_neural_trim(0);
        CHECK(g_ah_box != nil, "autohdr_neural_trim(0) defers g_ah_box release");
        autohdr_neural_release_idle();
        CHECK(g_ah_box == nil && g_ah_feat0 == nil && g_ah_coarse == nil,
              "autohdr_neural_release_idle() releases g_ah_box and scratch textures");

        T4 *t2 = t4_begin();
        uint64_t seq2 = 0;
        id<MTLTexture> gtex2 = autohdr_neural_encode(t2->cb, tsrc.gpuResourceID, W, H, r, 1, 0, &seq2);
        CHECK(gtex2 != nil && g_ah_box != nil, "g_ah_box re-allocates cleanly after release_idle");
        long st2 = t4_wait(t2);
        if (seq2) autohdr_neural_note_done(seq2);
        CHECK(st2 == MTLCommandBufferStatusCompleted, "re-allocated autohdr_neural_encode completed");

        autohdr_neural_trim(1);
        CHECK(g_ah_box == nil && g_ah_feat0 == nil && g_ah_coarse == nil,
              "autohdr_neural_trim(1) releases g_ah_box immediately");

        free(img); free(out_f32);
    }

    (void)rps_edr;
    printf("w55_present_metal_and_autohdr_diet: %d checks, %d failed\n", g_checks, g_failed);
    return g_failed ? 1 : 0;
} }
"""


class TestW55PresentMetalAndAutoHdrDietStatic(unittest.TestCase):
    def test_pure_lf_line_endings(self):
        for p in (PRESENT_METAL, AUTOHDR_INC, THIS_TEST):
            self.assertTrue(p.exists(), f"Missing file: {p}")
            self.assertEqual(p.read_bytes().count(b"\r"), 0, f"CR byte found in {p}")

    def test_present_metal_zero_unsuffixed_floats_and_zero_pow(self):
        src = PRESENT_METAL.read_text(encoding="utf-8")
        code = _strip_c_comments(src)
        unsuffixed = re.findall(r"\b\d+(?:\.\d+[eE][+-]?\d+|\.\d+|[eE][+-]?\d+)(?![fFhH\w])", code)
        self.assertEqual(unsuffixed, [], f"Unsuffixed float literals in present.metal: {unsuffixed}")
        pow_calls = re.findall(r"\bpow\s*\(", code)
        self.assertEqual(pow_calls, [], f"Legacy pow() calls in present.metal: {pow_calls}")

    def test_present_metal_coarse_box_and_sram_diet(self):
        src = PRESENT_METAL.read_text(encoding="utf-8")
        box_body = _extract_fn_body(src, "kernel void autohdr_coarse_box(")
        self.assertIn("texture2d<half, access::read> feat0 [[texture(0)]]", box_body)
        self.assertIn("texture2d<half, access::write> box_tex [[texture(1)]]", box_body)
        self.assertIn("threadgroup half4 tg_f[18][18];", box_body)
        self.assertIn("box_tex.write(", box_body)

        coarse_body = _extract_fn_body(src, "kernel void autohdr_coarse(")
        self.assertIn("texture2d<half, access::read> box_tex [[texture(4)]]", coarse_body)
        self.assertIn("threadgroup half4 tg_c[26][26];", coarse_body)
        self.assertNotIn("threadgroup float4 tg_c", coarse_body)
        self.assertIn("box_tex.get_width()", coarse_body)
        self.assertIn("box_tex.read(", coarse_body)
        self.assertIn("feat0.read(", coarse_body, "Standalone feat0 fallback must be preserved")

    def test_present_metal_fp16_exp2_bilateral_weights(self):
        src = PRESENT_METAL.read_text(encoding="utf-8")
        smooth_body = _extract_fn_body(src, "kernel void autohdr_gain_smooth(")
        exp2_hits = re.findall(r"exp2\s*\(\s*half\s*\(", smooth_body)
        self.assertGreaterEqual(len(exp2_hits), 2, "Expected FP16 exp2(half(...)) in both Pass A and Pass B")
        self.assertNotIn("exp(-(", smooth_body, "Legacy FP32 exp() bilateral weight remains in autohdr_gain_smooth")

    def test_present_metal_sdr_to_p3_polynomial_contract_and_accuracy(self):
        src = PRESENT_METAL.read_text(encoding="utf-8")
        eotf_body = _extract_fn_body(src, "static inline float3 srgb_to_linear_poly(")
        oetf_body = _extract_fn_body(src, "static inline float3 linear_to_srgb_poly(")
        p3_body = _extract_fn_body(src, "static float3 sdr_to_p3(")

        for body, name in ((eotf_body, "srgb_to_linear_poly"), (oetf_body, "linear_to_srgb_poly"), (p3_body, "sdr_to_p3")):
            self.assertNotIn("powr(", body, f"powr() must not appear in {name}")
        self.assertIn("(cmax - cmin) < 1.0e-4f", p3_body)
        self.assertIn("return saturate(rgb);", p3_body)
        self.assertIn("srgb_to_linear_poly(", p3_body)
        self.assertIn("linear_to_srgb_poly(", p3_body)

        # Parse the exact MSL Horner coefficients and verify numerical parity in Python
        ce = _extract_horner_coeffs(eotf_body, "c")
        co = _extract_horner_coeffs(oetf_body, "v")
        self.assertGreaterEqual(len(ce), 6)
        self.assertGreaterEqual(len(co), 5)

        def eval_p(coeffs: list[float], x: float) -> float:
            r = coeffs[0]
            for a in coeffs[1:]:
                r = _f32(r * x + a)
            return r

        def eotf_poly(x: float) -> float:
            xf = _f32(max(x, 0.0))
            return _f32(xf * _f32(1.0 / 12.92)) if xf <= _f32(0.04045) else eval_p(ce, xf)

        def oetf_poly(x: float) -> float:
            xf = _f32(max(x, 0.0))
            if xf <= _f32(0.0031308):
                return _f32(xf * _f32(12.92))
            vf = _f32(math.sqrt(_f32(math.sqrt(xf))))
            return eval_p(co, vf)

        def eotf_ref(x: float) -> float:
            return x / 12.92 if x <= 0.04045 else ((x + 0.055) / 1.055) ** 2.4

        def oetf_ref(x: float) -> float:
            return x * 12.92 if x <= 0.0031308 else 1.055 * (x ** (1.0 / 2.4)) - 0.055

        # Monotonicity, endpoints, and curve accuracy across 20,000 samples
        prev_e, prev_o = -1.0, -1.0
        mx_e, mx_o = 0.0, 0.0
        for k in range(20001):
            x = k / 20000.0
            ve = eotf_poly(x)
            vo = oetf_poly(x)
            self.assertGreaterEqual(ve, prev_e, f"EOTF non-monotonic at x={x}")
            self.assertGreaterEqual(vo, prev_o, f"OETF non-monotonic at x={x}")
            prev_e, prev_o = ve, vo
            mx_e = max(mx_e, abs(ve - eotf_ref(x)))
            mx_o = max(mx_o, abs(vo - oetf_ref(x)))
        self.assertEqual(eotf_poly(0.0), 0.0)
        self.assertEqual(eotf_poly(1.0), 1.0)
        self.assertEqual(oetf_poly(0.0), 0.0)
        self.assertEqual(oetf_poly(1.0), 1.0)
        self.assertLess(mx_e, 1e-4)
        self.assertLess(mx_o, 1e-5)

        # End-to-end 4,096 RGB grid accuracy (< 1e-5, << 0.25/1023)
        mx_rgb = 0.0
        vals = [k / 15.0 for k in range(16)]
        for r in vals:
            for g in vals:
                for b in vals:
                    lr_r, lg_r, lb_r = eotf_ref(r), eotf_ref(g), eotf_ref(b)
                    ref = (
                        oetf_ref(min(max(0.8224621 * lr_r + 0.1775380 * lg_r, 0.0), 1.0)),
                        oetf_ref(min(max(0.0331941 * lr_r + 0.9668058 * lg_r, 0.0), 1.0)),
                        oetf_ref(min(max(0.0170827 * lr_r + 0.0723974 * lg_r + 0.9105199 * lb_r, 0.0), 1.0)),
                    )
                    cmax, cmin = max(r, g, b), min(r, g, b)
                    if cmax <= 0.0 or (cmax - cmin) < 1e-4:
                        out = (r, g, b)
                    else:
                        lr, lg, lb = eotf_poly(r), eotf_poly(g), eotf_poly(b)
                        pr = min(max(_f32(_f32(0.8224621) * lr + _f32(0.1775380) * lg), 0.0), 1.0)
                        pg = min(max(_f32(_f32(0.0331941) * lr + _f32(0.9668058) * lg), 0.0), 1.0)
                        pb = min(max(_f32(_f32(0.0170827) * lr + _f32(0.0723974) * lg + _f32(0.9105199) * lb), 0.0), 1.0)
                        out = (oetf_poly(pr), oetf_poly(pg), oetf_poly(pb))
                    for c_i in range(3):
                        mx_rgb = max(mx_rgb, abs(out[c_i] - ref[c_i]))
        self.assertLess(mx_rgb, 1e-5, f"sdr_to_p3 polynomial 4096-grid max error {mx_rgb:.3e} >= 1e-5")

    def test_autohdr_inc_box_lifecycle_and_switch_discipline(self):
        inc = AUTOHDR_INC.read_text(encoding="utf-8")
        for sym in (
            "static id<MTLComputePipelineState> g_ah_pso_box;",
            "static id<MTLTexture> g_ah_box;",
            '@"autohdr_coarse_box"',
            "ad.maxTextureBindCount = 5;",
            "res_add(g_ah_box);",
            "[ce setComputePipelineState:g_ah_pso_box];",
            "[at setTexture:g_ah_box.gpuResourceID atIndex:4];",
            "if (g_ah_box) { res_remove(g_ah_box); g_ah_box = nil; dropped = 1; }",
        ):
            self.assertIn(sym, inc, f"Missing W55-4 symbol in nvn_autohdr.inc: {sym}")

        # Verify both release_idle and trim(1) route through autohdr_neural_release_now()
        code_inc = _strip_c_comments(inc)
        idle_body = _extract_fn_body(code_inc, "static void autohdr_neural_release_idle(void) {")
        trim_body = _extract_fn_body(code_inc, "static void autohdr_neural_trim(int bg) {")
        self.assertIn("autohdr_neural_release_now(0);", idle_body)
        self.assertIn("autohdr_neural_release_now(1);", trim_body)

        dm_vars = set(re.findall(r'"(DM_[A-Z0-9_]+)"', inc))
        allowed = {"DM_AUTO_HDR", "DM_PRESET", "DM_AUTOHDR_MPP", "DM_AUTOHDR_ANE"}
        self.assertTrue(dm_vars.issubset(allowed), f"Disallowed DM_* env vars: {dm_vars - allowed}")


@unittest.skipUnless(sys.platform == "darwin", "Metal 4 GPU tests require macOS Apple Silicon")
class TestW55PresentMetalAndAutoHdrDietDarwin(unittest.TestCase):
    def test_w55_present_metal_and_autohdr_gpu(self):
        with tempfile.TemporaryDirectory(prefix="w55_present_") as td:
            td_path = Path(td)
            metallib = td_path / "present.metallib"
            src_m = td_path / "t_w55_present.m"
            exe = td_path / "t_w55_present"

            ml_cmd = [
                "xcrun", "-sdk", "macosx", "metal",
                "-mmacosx-version-min=27.0", "-std=metal4.1",
                "-o", str(metallib), str(PRESENT_METAL),
            ]
            ml_res = subprocess.run(ml_cmd, capture_output=True, text=True)
            self.assertEqual(ml_res.returncode, 0, f"Metal 4.1 compile failed:\n{ml_res.stderr}")

            src_m.write_bytes(W55_HARNESS_M.encode("utf-8"))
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

            env_val = dict(os.environ, MTL_DEBUG_LAYER="1")
            res_val = subprocess.run([str(exe), str(metallib)], capture_output=True, text=True, env=env_val)
            if res_val.returncode == 2:
                self.skipTest(res_val.stdout.strip() or "No Metal 4 device")
            if res_val.stdout:
                sys.stdout.write("\n[w55 present & autohdr MTL_DEBUG_LAYER=1]\n" + res_val.stdout)
                sys.stdout.flush()
            self.assertEqual(
                res_val.returncode, 0,
                f"Validation failed:\nSTDOUT:\n{res_val.stdout}\nSTDERR:\n{res_val.stderr}",
            )
            self.assertIn("0 failed", res_val.stdout)

            env_bench = dict(os.environ)
            env_bench.pop("MTL_DEBUG_LAYER", None)
            res_bench = subprocess.run([str(exe), str(metallib), "--bench"], capture_output=True, text=True, env=env_bench)
            if res_bench.stdout:
                sys.stdout.write("\n[w55 fs_p3 1080p bench]\n" + res_bench.stdout)
                sys.stdout.flush()
            self.assertEqual(
                res_bench.returncode, 0,
                f"Benchmark failed:\nSTDOUT:\n{res_bench.stdout}\nSTDERR:\n{res_bench.stderr}",
            )
            self.assertIn("0 failed", res_bench.stdout)


if __name__ == "__main__":
    unittest.main()
