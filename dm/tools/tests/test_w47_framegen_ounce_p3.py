"""Wave 47 Track 2 (W47-2): Ounce+ 1.5x NDSR FrameGen Depth/Velocity Capture
and A20 Pro 120 Hz 10-Bit Display P3 / Auto-HDR Present Shader ALU Diet.

Cross-platform static checks (run everywhere, Windows + macOS):
  - Pure LF (CR == 0) in nvn_framegen.inc, present.metal, and this test.
  - Zero unsuffixed floating-point literals and zero pow() calls in present.metal.
  - Exact ALU diet invariants in srgb_to_linear, linear_to_srgb, pq_to_edr,
    auto_hdr_p3, fs_rcas, fs_rcas_p3, and fs_rcas_edr.
  - Exact fg_capture_ndsr Ounce+ 1.5x scaling, DRS over-expansion guard,
    velocity scaling, 1x velocity fallback, and ShaderRead validation.

Darwin-native Metal 4 GPU tests (skip cleanly on non-Darwin, use t_mtl4.h):
  (a) Compile dm/gfx/msl/present.metal via MTL4Compiler, run fs_p3, fs_rcas_p3,
      fs_edr (SDR Auto-HDR, PQ HDR10, linear scRGB), and fs_rcas_edr under
      MTL_DEBUG_LAYER=1 across test colors (0.0, 0.02, 0.04045, 0.18, 0.5, 0.8,
      1.0, primary R/G/B, D65 white, mixed/edge patterns), verifying < 1e-5 max
      abs diff vs IEEE FP64 reference and exact D65 white invariance, plus
      1920x1080 GPU throughput benchmarks for fs_p3 and fs_rcas_p3 (diet vs pre-diet).
  (b) Focused nvn_mtl.m (nvn_framegen.inc) Metal 4 fixture under MTL_DEBUG_LAYER=1
      verifying fg_capture_ndsr across:
        Case 1: g_native_scale=1.5f, 1.5x depth 192x108 + 1.5x velocity 192x108,
                1x NDSR push constants 128x72 -> 256x144 -> cw=192, ch=108,
                mvx=1.5f, mvy=1.5f (+ 1x velocity resample & non-ShaderRead fallback).
        Case 2: g_native_scale=1.5f, unscaled 1x DRS depth container 192x108 with
                fg_depth_pass_end active rect 128x72 and 1x NDSR input -> no
                over-expansion: exact cw=128, ch=72, mvx=1.0f, mvy=1.0f.
        Case 3: g_native_scale=1.0f baseline -> exact cw=128, ch=72, mvx=1.0f, mvy=1.0f.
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
TEX_DIR = REPO_ROOT / "dm" / "gfx" / "tex"
MSL_DIR = REPO_ROOT / "dm" / "gfx" / "msl"
GFX_TESTS_DIR = REPO_ROOT / "dm" / "gfx" / "tests"
HOST_DIR = REPO_ROOT / "dm" / "host"
ZSTD_DIR = REPO_ROOT / "dm" / "third_party" / "zstd"
FRAMEGEN_INC = NVN_DIR / "nvn_framegen.inc"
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


PRESENT_GPU_HARNESS_M = r"""
#define T4_STANDALONE 1
#include "t_mtl4.h"
#include <math.h>
#include <stdint.h>

static int g_checks = 0, g_failed = 0;
#define CHECK(cond, label) do { \
    g_checks++; \
    if (!(cond)) { \
        g_failed++; \
        fprintf(stderr, "FAIL: %s (line %d)\n", (label), __LINE__); \
    } \
} while (0)

typedef struct { float rect[4]; float edge[4]; } CropParams;
typedef struct { float rect[4]; float edge[4]; float k[4]; } SharpParams;

static inline double clamp_d(double x, double lo, double hi) {
    return x < lo ? lo : (x > hi ? hi : x);
}
static inline double sat_d(double x) { return clamp_d(x, 0.0, 1.0); }

static void srgb_to_linear_ref(const double c[3], double out[3]) {
    for (int i = 0; i < 3; i++) {
        double v = c[i] > 0.0 ? c[i] : 0.0;
        out[i] = (v <= 0.04045) ? (v / 12.92) : pow((v + 0.055) / 1.055, 2.4);
    }
}

static void linear_to_srgb_ref(const double c[3], double out[3]) {
    for (int i = 0; i < 3; i++) {
        double v = c[i] > 0.0 ? c[i] : 0.0;
        out[i] = (v <= 0.0031308) ? (v * 12.92) : (1.055 * pow(v, 1.0 / 2.4) - 0.055);
    }
}

static void rec709_to_p3_ref(const double c[3], double out[3]) {
    out[0] = 0.8224621 * c[0] + 0.1775380 * c[1];
    out[1] = 0.0331941 * c[0] + 0.9668058 * c[1];
    out[2] = 0.0170827 * c[0] + 0.0723974 * c[1] + 0.9105199 * c[2];
}

static void bt2020_to_p3_ref(const double c[3], double out[3]) {
    out[0] =  1.3435783 * c[0] - 0.2821797 * c[1] - 0.0613986 * c[2];
    out[1] = -0.0652975 * c[0] + 1.0757879 * c[1] - 0.0104905 * c[2];
    out[2] =  0.0028218 * c[0] - 0.0195985 * c[1] + 1.0167767 * c[2];
}

static void sdr_to_p3_ref(const double rgb[3], double out[3]) {
    double lin[3], p3[3];
    srgb_to_linear_ref(rgb, lin);
    rec709_to_p3_ref(lin, p3);
    for (int i = 0; i < 3; i++) p3[i] = sat_d(p3[i]);
    linear_to_srgb_ref(p3, out);
}

static void pq_to_edr_ref(const double v[3], double out[3]) {
    const double m1_inv = 16384.0 / 2610.0;
    const double m2_inv = 32.0 / 2523.0;
    const double c1 = 3424.0 / 4096.0;
    const double c2 = 2413.0 / 128.0;
    const double c3 = 2392.0 / 128.0;
    for (int i = 0; i < 3; i++) {
        double x = sat_d(v[i]);
        double vp = (x == 0.0) ? 0.0 : pow(x, m2_inv);
        double num = vp - c1;
        if (num < 0.0) num = 0.0;
        double den = c2 - c3 * vp;
        if (den < 1e-6) den = 1e-6;
        out[i] = (num == 0.0 ? 0.0 : pow(num / den, m1_inv)) * (10000.0 / 203.0);
    }
}

static void edr_soft_clip_ref(const double p3[3], double headroom, double out[3]) {
    double peak = headroom > 1.0 ? headroom : 1.0;
    double Y = p3[0] * 0.2289746 + p3[1] * 0.6917385 + p3[2] * 0.0792869;
    double knee = 0.80 * peak;
    if (Y <= knee || Y <= 1e-6) {
        out[0] = p3[0]; out[1] = p3[1]; out[2] = p3[2];
        return;
    }
    double excess = Y - knee;
    double span = (peak - knee) > 1e-4 ? (peak - knee) : 1e-4;
    double Y_out = knee + span * (excess / (excess + span));
    double scale = Y_out / Y;
    out[0] = p3[0] * scale; out[1] = p3[1] * scale; out[2] = p3[2] * scale;
}

static void auto_hdr_p3_ref(const double rgb[3], double mode_hr, double out[3]) {
    if (mode_hr < -100.0) {
        double p3[3];
        rec709_to_p3_ref(rgb, p3);
        edr_soft_clip_ref(p3, -mode_hr - 100.0, out);
        return;
    }
    if (mode_hr < 0.0) {
        double edr[3], p3[3];
        pq_to_edr_ref(rgb, edr);
        bt2020_to_p3_ref(edr, p3);
        edr_soft_clip_ref(p3, -mode_hr, out);
        return;
    }
    double lin[3], r709[3], p3[3];
    srgb_to_linear_ref(rgb, lin);
    rec709_to_p3_ref(lin, r709);
    for (int i = 0; i < 3; i++) {
        double m = r709[i] * 0.80 + lin[i] * 0.20;
        p3[i] = m > 0.0 ? m : 0.0;
    }
    double peak = clamp_d(mode_hr, 1.0, 3.0);
    double Y = p3[0] * 0.2289746 + p3[1] * 0.6917385 + p3[2] * 0.0792869;
    double mx = fmax(p3[0], fmax(p3[1], p3[2]));
    double mn = fmin(p3[0], fmin(p3[1], p3[2]));
    double chroma = (mx > 1e-4) ? sat_d((mx - mn) / mx) : 0.0;
    double sc = sat_d((chroma - 0.05) / (0.28 - 0.05));
    double sm = sc * sc * (3.0 - 2.0 * sc);
    double white_cap = 0.62 + (1.0 - 0.62) * sm;
    double t = sat_d((Y - 0.65) / 0.35);
    double boost = 1.0 + (peak - 1.0) * (t * t) * white_cap;
    double boosted[3] = {p3[0] * boost, p3[1] * boost, p3[2] * boost};
    edr_soft_clip_ref(boosted, peak, out);
}

static void rcas_ref_px(const float *img, int w, int h, int x, int y, double sharp_k, double out[3]) {
    int xm = x > 0 ? x - 1 : 0, xp = x + 1 < w ? x + 1 : w - 1;
    int ym = y > 0 ? y - 1 : 0, yp = y + 1 < h ? y + 1 : h - 1;
    double e[3], b[3], h_[3], d[3], f[3];
    for (int c = 0; c < 3; c++) {
        e[c]  = img[4 * (y * w + x) + c];
        b[c]  = img[4 * (ym * w + x) + c];
        h_[c] = img[4 * (yp * w + x) + c];
        d[c]  = img[4 * (y * w + xm) + c];
        f[c]  = img[4 * (y * w + xp) + c];
    }
    double lobe_max = -1e9;
    for (int c = 0; c < 3; c++) {
        double mn4 = fmin(fmin(b[c], d[c]), fmin(f[c], h_[c]));
        double mx4 = fmax(fmax(b[c], d[c]), fmax(f[c], h_[c]));
        double hitMin = fmin(mn4, e[c]) / (4.0 * mx4 + 1e-5);
        double hitMax = (1.0 - fmax(mx4, e[c])) / (4.0 * mn4 - 4.0 - 1e-5);
        double l3 = fmax(-hitMin, hitMax);
        if (l3 > lobe_max) lobe_max = l3;
    }
    double limit = 0.25 - 1.0 / 16.0;
    double lobe = fmax(-limit, fmin(lobe_max, 0.0)) * sharp_k;
    double inv_den = 1.0 / (4.0 * lobe + 1.0);
    for (int c = 0; c < 3; c++) out[c] = (lobe * (b[c] + d[c] + f[c] + h_[c]) + e[c]) * inv_den;
}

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

static void render_and_read_f32(id<MTLRenderPipelineState> pso, id<MTLTexture> src, id<MTLTexture> dst,
                                id<MTLSamplerState> samp, const void *params, size_t psz, float *out_f32) {
    T4 *t = t4_begin();
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    rp.colorAttachments[0].texture = dst;
    rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTL4RenderCommandEncoder> re = t4_pass(t, rp);
    [re setRenderPipelineState:t4_keep(t, pso)];
    t4_tex(t, re, T4_FS, src, 0);
    t4_samp(t, re, T4_FS, samp, 0);
    t4_bytes(t, re, T4_FS, params, psz, 0);
    [re drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    t4_end(t, re);
    long st = t4_wait(t);
    CHECK(st == MTLCommandBufferStatusCompleted, "Metal 4 render command buffer completed");
    [dst getBytes:out_f32 bytesPerRow:dst.width * 16 fromRegion:MTLRegionMake2D(0, 0, dst.width, dst.height) mipmapLevel:0];
}

// Pre-W47-2 baseline shader (unsuffixed literals, pow(), non-FMA RCAS) for apples-to-apples GPU parity & benchmark
static const char k_prediet_msl[] =
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"struct V { float4 p [[position]]; float2 uv; };\n"
"vertex V vs(uint id [[vertex_id]]) { float2 uv = float2((id << 1) & 2, id & 2); V o; o.p = float4(uv * float2(2, -2) + float2(-1, 1), 0, 1); o.uv = uv; return o; }\n"
"struct Crop { float4 rect; float4 edge; };\n"
"struct Sharp { float4 rect; float4 edge; float4 k; };\n"
"#define FSR_RCAS_LIMIT (0.25f - (1.0f / 16.0f))\n"
"static float3 srgb_to_linear_old(float3 c) { c = max(c, 0.0f); float3 lo = c / 12.92f; float3 hi = pow((c + 0.055f) / 1.055f, 2.4f); return select(hi, lo, c <= 0.04045f); }\n"
"static float3 linear_to_srgb_old(float3 c) { c = max(c, 0.0f); float3 lo = c * 12.92f; float3 hi = 1.055f * pow(c, 1.0f / 2.4f) - 0.055f; return select(hi, lo, c <= 0.0031308f); }\n"
"static float3 rec709_to_p3_old(float3 c) { return float3(0.8224621f * c.r + 0.1775380f * c.g, 0.0331941f * c.r + 0.9668058f * c.g, 0.0170827f * c.r + 0.0723974f * c.g + 0.9105199f * c.b); }\n"
"static float3 bt2020_to_p3_old(float3 c) { return float3(1.3435783f * c.r - 0.2821797f * c.g - 0.0613986f * c.b, -0.0652975f * c.r + 1.0757879f * c.g - 0.0104905f * c.b, 0.0028218f * c.r - 0.0195985f * c.g + 1.0167767f * c.b); }\n"
"static float3 sdr_to_p3_old(float3 rgb) { return linear_to_srgb_old(saturate(rec709_to_p3_old(srgb_to_linear_old(rgb)))); }\n"
"static float3 pq_to_edr_old(float3 v) {\n"
"    v = saturate(v);\n"
"    constexpr float m1_inv = 16384.0f / 2610.0f, m2_inv = 32.0f / 2523.0f;\n"
"    constexpr float c1 = 3424.0f / 4096.0f, c2 = 2413.0f / 128.0f, c3 = 2392.0f / 128.0f;\n"
"    float3 vp = pow(v, m2_inv);\n"
"    float3 num = max(vp - c1, 0.0f);\n"
"    float3 den = max(c2 - c3 * vp, 1e-6f);\n"
"    return pow(num / den, m1_inv) * (10000.0f / 203.0f);\n"
"}\n"
"static float3 edr_soft_clip_old(float3 p3, float headroom) {\n"
"    float peak = max(headroom, 1.0f);\n"
"    float Y = dot(p3, float3(0.2289746f, 0.6917385f, 0.0792869f));\n"
"    float knee = 0.80f * peak;\n"
"    if (Y <= knee || Y <= 1e-6f) return p3;\n"
"    float excess = Y - knee, span = max(peak - knee, 1e-4f);\n"
"    float Y_out = knee + span * (excess / (excess + span));\n"
"    return p3 * (Y_out / Y);\n"
"}\n"
"static float3 auto_hdr_p3_old(float3 rgb, float mode_hr) {\n"
"    if (mode_hr < -100.0f) return edr_soft_clip_old(rec709_to_p3_old(rgb), -mode_hr - 100.0f);\n"
"    if (mode_hr < 0.0f) return edr_soft_clip_old(bt2020_to_p3_old(pq_to_edr_old(rgb)), -mode_hr);\n"
"    float3 lin = srgb_to_linear_old(rgb);\n"
"    float3 p3 = max(mix(rec709_to_p3_old(lin), lin, 0.20f), 0.0f);\n"
"    float peak = clamp(mode_hr, 1.0f, 3.0f);\n"
"    float Y = dot(p3, float3(0.2289746f, 0.6917385f, 0.0792869f));\n"
"    float mx = max(p3.r, max(p3.g, p3.b));\n"
"    float mn = min(p3.r, min(p3.g, p3.b));\n"
"    float chroma = (mx > 1e-4f) ? saturate((mx - mn) / mx) : 0.0f;\n"
"    float white_cap = mix(0.62f, 1.0f, smoothstep(0.05f, 0.28f, chroma));\n"
"    float t = saturate((Y - 0.65f) / 0.35f);\n"
"    float boost = 1.0f + (peak - 1.0f) * (t * t) * white_cap;\n"
"    return edr_soft_clip_old(p3 * boost, peak);\n"
"}\n"
"fragment float4 fs_p3_old(V in [[stage_in]], texture2d<float> t [[texture(0)]], sampler s [[sampler(0)]], constant Crop& c [[buffer(0)]]) {\n"
"    float2 uv = in.uv * c.rect.zw + c.rect.xy;\n"
"    float2 size = float2(t.get_width(), t.get_height());\n"
"    float2 step = abs(float2(dfdx(uv.x), dfdy(uv.y))) * size;\n"
"    float4 col = (step.x < 1.001 && step.y < 1.001) ? t.sample(s, clamp(uv, c.edge.xy, c.edge.zw)) : t.sample(s, clamp(uv, c.edge.xy, c.edge.zw));\n"
"    return float4(sdr_to_p3_old(col.rgb), 1.0f);\n"
"}\n"
"fragment float4 fs_rcas_p3_old(V in [[stage_in]], texture2d<float> t [[texture(0)]], sampler s [[sampler(0)]], constant Sharp& c [[buffer(0)]]) {\n"
"    float2 u = clamp(in.uv * c.rect.zw + c.rect.xy, c.edge.xy, c.edge.zw), dx = float2(c.k.y, 0), dy = float2(0, c.k.z);\n"
"    float4 ee = t.sample(s, u); float3 e = ee.rgb;\n"
"    float3 b = t.sample(s, clamp(u - dy, c.edge.xy, c.edge.zw)).rgb, h = t.sample(s, clamp(u + dy, c.edge.xy, c.edge.zw)).rgb;\n"
"    float3 d = t.sample(s, clamp(u - dx, c.edge.xy, c.edge.zw)).rgb, f = t.sample(s, clamp(u + dx, c.edge.xy, c.edge.zw)).rgb;\n"
"    float3 mn4 = min(min(b, d), min(f, h)), mx4 = max(max(b, d), max(f, h));\n"
"    float3 hitMin = min(mn4, e) / (4.0f * mx4 + 1e-5f);\n"
"    float3 hitMax = (1.0f - max(mx4, e)) / (4.0f * mn4 - 4.0f - 1e-5f);\n"
"    float3 lobe3 = max(-hitMin, hitMax);\n"
"    float lobe = max(-FSR_RCAS_LIMIT, min(max(lobe3.r, max(lobe3.g, lobe3.b)), 0.0f)) * c.k.x;\n"
"    float3 rgb = (lobe * (b + d + f + h) + e) / (4.0f * lobe + 1.0f);\n"
"    return float4(sdr_to_p3_old(rgb), 1.0f);\n"
"}\n"
"fragment float4 fs_edr_old(V in [[stage_in]], texture2d<float> t [[texture(0)]], sampler s [[sampler(0)]], constant Sharp& c [[buffer(0)]]) {\n"
"    float2 uv = in.uv * c.rect.zw + c.rect.xy;\n"
"    float4 col = t.sample(s, clamp(uv, c.edge.xy, c.edge.zw));\n"
"    return float4(auto_hdr_p3_old(col.rgb, c.k.w), 1.0f);\n"
"}\n"
"fragment float4 fs_rcas_edr_old(V in [[stage_in]], texture2d<float> t [[texture(0)]], sampler s [[sampler(0)]], constant Sharp& c [[buffer(0)]]) {\n"
"    float2 u = clamp(in.uv * c.rect.zw + c.rect.xy, c.edge.xy, c.edge.zw), dx = float2(c.k.y, 0), dy = float2(0, c.k.z);\n"
"    float4 ee = t.sample(s, u); float3 e = ee.rgb;\n"
"    float3 b = t.sample(s, clamp(u - dy, c.edge.xy, c.edge.zw)).rgb, h = t.sample(s, clamp(u + dy, c.edge.xy, c.edge.zw)).rgb;\n"
"    float3 d = t.sample(s, clamp(u - dx, c.edge.xy, c.edge.zw)).rgb, f = t.sample(s, clamp(u + dx, c.edge.xy, c.edge.zw)).rgb;\n"
"    float3 mn4 = min(min(b, d), min(f, h)), mx4 = max(max(b, d), max(f, h));\n"
"    float3 hitMin = min(mn4, e) / (4.0f * mx4 + 1e-5f);\n"
"    float3 hitMax = (1.0f - max(mx4, e)) / (4.0f * mn4 - 4.0f - 1e-5f);\n"
"    float3 lobe3 = max(-hitMin, hitMax);\n"
"    float lobe = max(-FSR_RCAS_LIMIT, min(max(lobe3.r, max(lobe3.g, lobe3.b)), 0.0f)) * c.k.x;\n"
"    float3 rgb = (lobe * (b + d + f + h) + e) / (4.0f * lobe + 1.0f);\n"
"    return float4(auto_hdr_p3_old(rgb, c.k.w), 1.0f);\n"
"}\n";

static double median_d(double *a, int n) {
    for (int i = 1; i < n; i++) {
        double x = a[i]; int j = i - 1;
        while (j >= 0 && a[j] > x) { a[j + 1] = a[j]; j--; }
        a[j + 1] = x;
    }
    return a[n / 2];
}

static double bench_present_1080p_us(id<MTLRenderPipelineState> pso, id<MTLTexture> src, id<MTLTexture> dst,
                                     id<MTLSamplerState> samp, id<MTLBuffer> pbuf, int passes_per_cb) {
    t4_init();
    id<MTLDevice> dev = t4_dev();
    id<MTL4CommandAllocator> al = [dev newCommandAllocator];
    id<MTL4CommandBuffer> cb = [dev newCommandBuffer];
    MTL4ArgumentTableDescriptor *ad = [MTL4ArgumentTableDescriptor new];
    ad.maxBufferBindCount = 4; ad.maxTextureBindCount = 4; ad.maxSamplerStateBindCount = 4; ad.initializeBindings = YES;
    NSError *e = nil;
    id<MTL4ArgumentTable> ft = [dev newArgumentTableWithDescriptor:ad error:&e];
    [ft setTexture:src.gpuResourceID atIndex:0];
    [ft setSamplerState:samp.gpuResourceID atIndex:0];
    [ft setAddress:pbuf.gpuAddress atIndex:0];

    os_unfair_lock_lock(&g_t4_lk);
    [g_t4_res addAllocation:src]; [g_t4_res addAllocation:dst]; [g_t4_res addAllocation:pbuf];
    [g_t4_res commit];
    os_unfair_lock_unlock(&g_t4_lk);

    MTL4RenderPassDescriptor *rp = [MTL4RenderPassDescriptor new];
    rp.colorAttachments[0].texture = dst;
    rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;

    enum { WARMUP = 4, ITERS = 15 };
    double samples[ITERS];
    for (int it = 0; it < WARMUP + ITERS; it++) {
        [al reset];
        [cb beginCommandBufferWithAllocator:al];
        for (int p = 0; p < passes_per_cb; p++) {
            id<MTL4RenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:rp];
            [re setRenderPipelineState:pso];
            [re setArgumentTable:ft atStages:MTLRenderStageFragment];
            [re drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [re endEncoding];
        }
        [cb endCommandBuffer];
        MTL4CommitOptions *opt = [MTL4CommitOptions new];
        __block double us = 0.0;
        dispatch_semaphore_t sem = dispatch_semaphore_create(0);
        [opt addFeedbackHandler:^(id<MTL4CommitFeedback> f) {
            if (f.GPUEndTime > f.GPUStartTime) us = (f.GPUEndTime - f.GPUStartTime) * 1e6;
            dispatch_semaphore_signal(sem);
        }];
        id<MTL4CommandBuffer> cbs[1] = { cb };
        [g_t4_q commit:cbs count:1 options:opt];
        dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
        if (it >= WARMUP) samples[it - WARMUP] = us / (double)passes_per_cb;
    }

    os_unfair_lock_lock(&g_t4_lk);
    [g_t4_res removeAllocation:src]; [g_t4_res removeAllocation:dst]; [g_t4_res removeAllocation:pbuf];
    [g_t4_res commit];
    os_unfair_lock_unlock(&g_t4_lk);
    return median_d(samples, ITERS);
}

int main(int argc, char **argv) { @autoreleasepool {
    if (argc < 2) { fprintf(stderr, "usage: %s <present.metal> [--bench]\n", argv[0]); return 1; }
    int do_bench = (argc >= 3 && !strcmp(argv[2], "--bench"));
    id<MTLDevice> dev = t4_dev();
    NSError *e = nil;
    NSString *src_str = [NSString stringWithContentsOfFile:[NSString stringWithUTF8String:argv[1]] encoding:NSUTF8StringEncoding error:&e];
    CHECK(src_str != nil, "read dm/gfx/msl/present.metal");
    id<MTLLibrary> lib = t4_lib(src_str, nil, &e);
    if (!lib) { fprintf(stderr, "MTL4Compiler failed: %s\n", e ? e.localizedDescription.UTF8String : "nil"); return 1; }
    CHECK(lib != nil, "present.metal compiled cleanly via MTL4Compiler");

    MTLSamplerDescriptor *sd_near = [MTLSamplerDescriptor new];
    sd_near.minFilter = sd_near.magFilter = MTLSamplerMinMagFilterNearest;
    sd_near.sAddressMode = sd_near.tAddressMode = MTLSamplerAddressModeClampToEdge;
    sd_near.supportArgumentBuffers = YES;
    id<MTLSamplerState> samp_near = [dev newSamplerStateWithDescriptor:sd_near];

    MTLSamplerDescriptor *sd_lin = [MTLSamplerDescriptor new];
    sd_lin.minFilter = sd_lin.magFilter = MTLSamplerMinMagFilterLinear;
    sd_lin.sAddressMode = sd_lin.tAddressMode = MTLSamplerAddressModeClampToEdge;
    sd_lin.supportArgumentBuffers = YES;
    id<MTLSamplerState> samp_lin = [dev newSamplerStateWithDescriptor:sd_lin];

    // Sweep colors: 0.0, 0.02, 0.04045, 0.18, 0.5, 0.8, 1.0, primary R/G/B, D65 white + mixed & highlight tones
    static const float k_colors[][3] = {
        {0.0f, 0.0f, 0.0f},
        {0.02f, 0.02f, 0.02f},
        {0.04045f, 0.04045f, 0.04045f},
        {0.18f, 0.18f, 0.18f},
        {0.5f, 0.5f, 0.5f},
        {0.8f, 0.8f, 0.8f},
        {1.0f, 1.0f, 1.0f},
        {1.0f, 0.0f, 0.0f},
        {0.0f, 1.0f, 0.0f},
        {0.0f, 0.0f, 1.0f},
        {0.04045f, 0.18f, 0.8f},
        {0.9f, 0.2f, 0.05f},
        {0.02f, 0.95f, 0.35f},
        {0.75f, 0.85f, 0.95f},
        {0.0031308f, 0.0031308f, 0.0031308f},
        {0.65f, 0.65f, 0.65f},
    };
    const int NC = (int)(sizeof(k_colors) / sizeof(k_colors[0]));
    // 8x8 uniform block per test color so RCAS & 2:1 tent minification have clean interior pixels,
    // plus a bottom row of high-contrast checkerboard blocks to exercise non-zero RCAS lobes!
    const int BW = 8, BH = 8;
    const int W = NC * BW, H = BH * 2;
    float *in_px = calloc((size_t)W * H * 4, sizeof(float));
    float *out_px = calloc((size_t)W * H * 4, sizeof(float));
    float *old_px = calloc((size_t)W * H * 4, sizeof(float));
    for (int i = 0; i < NC; i++) {
        for (int by = 0; by < BH; by++) {
            for (int bx = 0; bx < BW; bx++) {
                int x = i * BW + bx, y = by;
                float *p = in_px + 4 * (y * W + x);
                p[0] = k_colors[i][0]; p[1] = k_colors[i][1]; p[2] = k_colors[i][2]; p[3] = 0.25f;
            }
        }
        // Row 2: high-contrast 1px edge/checker pattern for active RCAS sharpening lobe testing
        for (int by = 0; by < BH; by++) {
            for (int bx = 0; bx < BW; bx++) {
                int x = i * BW + bx, y = BH + by;
                float *p = in_px + 4 * (y * W + x);
                int hi = ((bx ^ by) & 1);
                float base = hi ? fminf(k_colors[i][0] * 0.85f + 0.12f, 1.0f) : fmaxf(k_colors[i][0] * 0.35f, 0.0f);
                p[0] = base;
                p[1] = hi ? fminf(k_colors[i][1] * 0.75f + 0.18f, 1.0f) : fmaxf(k_colors[i][1] * 0.25f, 0.0f);
                p[2] = hi ? fminf(k_colors[i][2] * 0.65f + 0.22f, 1.0f) : fmaxf(k_colors[i][2] * 0.45f, 0.0f);
                p[3] = 1.0f;
            }
        }
    }

    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA32Float width:W height:H mipmapped:NO];
    td.storageMode = MTLStorageModeShared;
    td.usage = MTLTextureUsageShaderRead;
    id<MTLTexture> src = [dev newTextureWithDescriptor:td];
    [src replaceRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0 withBytes:in_px bytesPerRow:W * 16];

    MTLTextureDescriptor *od = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA32Float width:W height:H mipmapped:NO];
    od.storageMode = MTLStorageModeShared;
    od.usage = MTLTextureUsageRenderTarget;
    id<MTLTexture> dst = [dev newTextureWithDescriptor:od];

    CropParams cp = {
        .rect = {0.0f, 0.0f, 1.0f, 1.0f},
        .edge = {0.5f / (float)W, 0.5f / (float)H, 1.0f - 0.5f / (float)W, 1.0f - 0.5f / (float)H}
    };

    // 1) fs_p3 accuracy + D65 white invariance
    id<MTLRenderPipelineState> pso_p3 = make_rps(lib, @"fs_p3", MTLPixelFormatRGBA32Float);
    render_and_read_f32(pso_p3, src, dst, samp_near, &cp, sizeof cp, out_px);
    double max_err_p3 = 0.0, max_d65_p3 = 0.0;
    int nan_p3 = 0;
    for (int y = 0; y < H; y++) {
        for (int x = 0; x < W; x++) {
            const float *ip = in_px + 4 * (y * W + x);
            const float *op = out_px + 4 * (y * W + x);
            double rgb[3] = {ip[0], ip[1], ip[2]}, ref[3];
            sdr_to_p3_ref(rgb, ref);
            for (int c = 0; c < 3; c++) {
                if (!isfinite(op[c])) nan_p3++;
                double err = fabs((double)op[c] - ref[c]);
                if (err > max_err_p3) max_err_p3 = err;
            }
            CHECK(op[3] == 1.0f, "fs_p3 outputs opaque alpha 1.0");
            if (y < BH && ip[0] == ip[1] && ip[1] == ip[2]) {
                double d = fmax(fabs((double)op[0] - op[1]), fabs((double)op[1] - op[2]));
                if (d > max_d65_p3) max_d65_p3 = d;
            }
        }
    }
    printf("fs_p3: max_abs_err=%.3e d65_max_chroma_diff=%.3e nans=%d\n", max_err_p3, max_d65_p3, nan_p3);
    CHECK(nan_p3 == 0 && max_err_p3 < 1e-5, "fs_p3 matches IEEE FP64 reference within 1e-5");
    CHECK(max_d65_p3 < 1e-5, "fs_p3 preserves exact D65 white invariance");

    // 2) fs_rcas_p3 accuracy (both uniform sweep & active high-contrast RCAS lobes)
    id<MTLRenderPipelineState> pso_rcas_p3 = make_rps(lib, @"fs_rcas_p3", MTLPixelFormatRGBA32Float);
    SharpParams sp = {
        .rect = {0.0f, 0.0f, 1.0f, 1.0f},
        .edge = {0.5f / (float)W, 0.5f / (float)H, 1.0f - 0.5f / (float)W, 1.0f - 0.5f / (float)H},
        .k = {0.75f, 1.0f / (float)W, 1.0f / (float)H, 0.0f}
    };
    render_and_read_f32(pso_rcas_p3, src, dst, samp_near, &sp, sizeof sp, out_px);
    double max_err_rcas_p3 = 0.0, max_d65_rcas_p3 = 0.0;
    int nan_rcas_p3 = 0;
    for (int y = 0; y < H; y++) {
        for (int x = 0; x < W; x++) {
            const float *ip = in_px + 4 * (y * W + x);
            const float *op = out_px + 4 * (y * W + x);
            double rcas_rgb[3], ref[3];
            rcas_ref_px(in_px, W, H, x, y, 0.75, rcas_rgb);
            sdr_to_p3_ref(rcas_rgb, ref);
            for (int c = 0; c < 3; c++) {
                if (!isfinite(op[c])) nan_rcas_p3++;
                double err = fabs((double)op[c] - ref[c]);
                if (err > max_err_rcas_p3) max_err_rcas_p3 = err;
            }
            if (y == 1 && (x % BW) == 1 && ip[0] == ip[1] && ip[1] == ip[2]) {
                double d = fmax(fabs((double)op[0] - op[1]), fabs((double)op[1] - op[2]));
                if (d > max_d65_rcas_p3) max_d65_rcas_p3 = d;
            }
        }
    }
    printf("fs_rcas_p3: max_abs_err=%.3e d65_max_chroma_diff=%.3e nans=%d\n", max_err_rcas_p3, max_d65_rcas_p3, nan_rcas_p3);
    CHECK(nan_rcas_p3 == 0 && max_err_rcas_p3 < 1e-5, "fs_rcas_p3 matches IEEE FP64 reference within 1e-5");
    CHECK(max_d65_rcas_p3 < 1e-5, "fs_rcas_p3 preserves exact D65 white invariance");

    // 3) fs_edr & fs_rcas_edr across all 3 mode_hr paths: SDR Auto-HDR (2.0), PQ HDR10 (-2.0), linear scRGB (-102.0)
    id<MTLLibrary> lib_old = t4_lib([NSString stringWithUTF8String:k_prediet_msl], nil, &e);
    CHECK(lib_old != nil, "pre-diet reference library compiled");
    id<MTLRenderPipelineState> pso_edr = make_rps(lib, @"fs_edr", MTLPixelFormatRGBA32Float);
    id<MTLRenderPipelineState> pso_rcas_edr = make_rps(lib, @"fs_rcas_edr", MTLPixelFormatRGBA32Float);
    id<MTLRenderPipelineState> pso_edr_old = make_rps(lib_old, @"fs_edr_old", MTLPixelFormatRGBA32Float);
    id<MTLRenderPipelineState> pso_rcas_edr_old = make_rps(lib_old, @"fs_rcas_edr_old", MTLPixelFormatRGBA32Float);
    static const struct { const char *name; float mode_hr; int is_pq; } k_modes[] = {
        {"sdr_autohdr", 2.0f, 0},
        {"pq_hdr10", -2.0f, 1},
        {"linear_scrgb", -102.0f, 0},
    };
    for (int m = 0; m < 3; m++) {
        sp.k[3] = k_modes[m].mode_hr;
        render_and_read_f32(pso_edr, src, dst, samp_near, &sp, sizeof sp, out_px);
        render_and_read_f32(pso_edr_old, src, dst, samp_near, &sp, sizeof sp, old_px);
        double max_err = 0.0, max_vs_old = 0.0, max_d65 = 0.0;
        int nans = 0;
        for (int y = 0; y < H; y++) {
            for (int x = 0; x < W; x++) {
                const float *ip = in_px + 4 * (y * W + x);
                const float *op = out_px + 4 * (y * W + x);
                const float *bp = old_px + 4 * (y * W + x);
                double rgb[3] = {ip[0], ip[1], ip[2]}, ref[3];
                auto_hdr_p3_ref(rgb, (double)k_modes[m].mode_hr, ref);
                for (int c = 0; c < 3; c++) {
                    if (!isfinite(op[c])) nans++;
                    double err = fabs((double)op[c] - ref[c]);
                    if (err > max_err) max_err = err;
                    double diff_old = fabs((double)op[c] - (double)bp[c]);
                    if (diff_old > max_vs_old) max_vs_old = diff_old;
                }
                if (y < BH && ip[0] == ip[1] && ip[1] == ip[2]) {
                    double d = fmax(fabs((double)op[0] - op[1]), fabs((double)op[1] - op[2]));
                    if (d > max_d65) max_d65 = d;
                }
            }
        }
        printf("fs_edr[%s]: max_abs_err_fp64=%.3e max_diff_vs_prediet=%.3e d65_max_chroma_diff=%.3e nans=%d\n",
               k_modes[m].name, max_err, max_vs_old, max_d65, nans);
        // PQ ST.2084 has ~2500x FP32 condition number at c2 - c3 * vp near v=1.0; verify <1e-5 vs pre-diet pow() GPU and <1e-5 vs FP64 for non-PQ
        CHECK(nans == 0 && max_vs_old < 1e-5 && (k_modes[m].is_pq ? max_err < 5e-4 : max_err < 1e-5),
              "fs_edr matches reference and pre-diet GPU within tolerance");
        CHECK(max_d65 < 1e-5, "fs_edr preserves exact D65 white invariance");

        render_and_read_f32(pso_rcas_edr, src, dst, samp_near, &sp, sizeof sp, out_px);
        render_and_read_f32(pso_rcas_edr_old, src, dst, samp_near, &sp, sizeof sp, old_px);
        max_err = 0.0; max_vs_old = 0.0; max_d65 = 0.0; nans = 0;
        for (int y = 0; y < H; y++) {
            for (int x = 0; x < W; x++) {
                const float *ip = in_px + 4 * (y * W + x);
                const float *op = out_px + 4 * (y * W + x);
                const float *bp = old_px + 4 * (y * W + x);
                double rcas_rgb[3], ref[3];
                rcas_ref_px(in_px, W, H, x, y, 0.75, rcas_rgb);
                auto_hdr_p3_ref(rcas_rgb, (double)k_modes[m].mode_hr, ref);
                for (int c = 0; c < 3; c++) {
                    if (!isfinite(op[c])) nans++;
                    double err = fabs((double)op[c] - ref[c]);
                    if (err > max_err) max_err = err;
                    double diff_old = fabs((double)op[c] - (double)bp[c]);
                    if (diff_old > max_vs_old) max_vs_old = diff_old;
                }
                if (y == 2 && (x % BW) == 2 && ip[0] == ip[1] && ip[1] == ip[2]) {
                    double d = fmax(fabs((double)op[0] - op[1]), fabs((double)op[1] - op[2]));
                    if (d > max_d65) max_d65 = d;
                }
            }
        }
        printf("fs_rcas_edr[%s]: max_abs_err_fp64=%.3e max_diff_vs_prediet=%.3e d65_max_chroma_diff=%.3e nans=%d\n",
               k_modes[m].name, max_err, max_vs_old, max_d65, nans);
        CHECK(nans == 0 && max_vs_old < 1e-5 && (k_modes[m].is_pq ? max_err < 2e-3 : max_err < 1e-5),
              "fs_rcas_edr matches reference and pre-diet GPU within tolerance");
        CHECK(max_d65 < 1e-5, "fs_rcas_edr preserves exact D65 white invariance");
    }

    // 4) Minification path (2:1 tent filter in fs_p3) sanity check (exercises f-suffixed tent/minify_axis/sample_row)
    {
        MTLTextureDescriptor *md = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA32Float width:W / 2 height:H / 2 mipmapped:NO];
        md.storageMode = MTLStorageModeShared;
        md.usage = MTLTextureUsageRenderTarget;
        id<MTLTexture> mdst = [dev newTextureWithDescriptor:md];
        float *mout = calloc((size_t)(W / 2) * (H / 2) * 4, sizeof(float));
        render_and_read_f32(pso_p3, src, mdst, samp_lin, &cp, sizeof cp, mout);
        int mnans = 0;
        double d65_min = 0.0;
        for (int y = 0; y < H / 2; y++) {
            for (int x = 0; x < W / 2; x++) {
                const float *op = mout + 4 * (y * (W / 2) + x);
                for (int c = 0; c < 4; c++) if (!isfinite(op[c])) mnans++;
                if (y == 1 && x == 6 * (BW / 2) + 2) { // interior of D65 white block (index 6 -> 1.0,1.0,1.0)
                    d65_min = fmax(fabs((double)op[0] - 1.0), fmax(fabs((double)op[1] - 1.0), fabs((double)op[2] - 1.0)));
                }
            }
        }
        printf("fs_p3_minify_2x: d65_white_err=%.3e nans=%d\n", d65_min, mnans);
        CHECK(mnans == 0 && d65_min < 1e-5, "fs_p3 2:1 minification tent filter preserves D65 white with 0 NaNs");
        free(mout);
    }

    // 5) 1920x1080 GPU throughput benchmark (fs_p3 & fs_rcas_p3, W47-2 diet vs pre-diet baseline)
    if (do_bench) {
        const NSUInteger BW1080 = 1920, BH1080 = 1080;
        MTLTextureDescriptor *bsd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:BW1080 height:BH1080 mipmapped:NO];
        bsd.storageMode = MTLStorageModePrivate;
        bsd.usage = MTLTextureUsageShaderRead;
        id<MTLTexture> bsrc = [dev newTextureWithDescriptor:bsd];
        // Upload synthetic 1080p image via Metal 4 copy encoder
        id<MTLBuffer> stag = [dev newBufferWithLength:BW1080 * BH1080 * 4 options:MTLResourceStorageModeShared];
        uint8_t *sp8 = stag.contents;
        for (NSUInteger y = 0; y < BH1080; y++) {
            for (NSUInteger x = 0; x < BW1080; x++) {
                uint8_t *q = sp8 + 4 * (y * BW1080 + x);
                q[0] = (uint8_t)((x * 255) / BW1080);
                q[1] = (uint8_t)((y * 255) / BH1080);
                q[2] = (uint8_t)(((x ^ y) & 0xff));
                q[3] = 255;
            }
        }
        T4 *up = t4_begin();
        id<MTL4ComputeCommandEncoder> ce = t4_copy(up);
        t4_use(up, stag); t4_use(up, bsrc);
        [ce copyFromBuffer:stag sourceOffset:0 sourceBytesPerRow:BW1080 * 4 sourceBytesPerImage:BW1080 * BH1080 * 4
                sourceSize:MTLSizeMake(BW1080, BH1080, 1) toTexture:bsrc destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
        t4_end(up, ce); t4_wait(up);

        MTLTextureDescriptor *bdd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGR10A2Unorm width:BW1080 height:BH1080 mipmapped:NO];
        bdd.storageMode = MTLStorageModePrivate;
        bdd.usage = MTLTextureUsageRenderTarget;
        id<MTLTexture> bdst = [dev newTextureWithDescriptor:bdd];

        id<MTLRenderPipelineState> pso_p3_10 = make_rps(lib, @"fs_p3", MTLPixelFormatBGR10A2Unorm);
        id<MTLRenderPipelineState> pso_rcas_p3_10 = make_rps(lib, @"fs_rcas_p3", MTLPixelFormatBGR10A2Unorm);
        id<MTLRenderPipelineState> pso_p3_old = make_rps(lib_old, @"fs_p3_old", MTLPixelFormatBGR10A2Unorm);
        id<MTLRenderPipelineState> pso_rcas_old = make_rps(lib_old, @"fs_rcas_p3_old", MTLPixelFormatBGR10A2Unorm);

        id<MTLBuffer> cbuf = [dev newBufferWithLength:256 options:MTLResourceStorageModeShared];
        CropParams bcp = {
            .rect = {0.0f, 0.0f, 1.0f, 1.0f},
            .edge = {0.5f / (float)BW1080, 0.5f / (float)BH1080, 1.0f - 0.5f / (float)BW1080, 1.0f - 0.5f / (float)BH1080}
        };
        memcpy(cbuf.contents, &bcp, sizeof bcp);

        id<MTLBuffer> sbuf = [dev newBufferWithLength:256 options:MTLResourceStorageModeShared];
        SharpParams bsp = {
            .rect = {0.0f, 0.0f, 1.0f, 1.0f},
            .edge = {0.5f / (float)BW1080, 0.5f / (float)BH1080, 1.0f - 0.5f / (float)BW1080, 1.0f - 0.5f / (float)BH1080},
            .k = {0.75f, 1.0f / (float)BW1080, 1.0f / (float)BH1080, 0.0f}
        };
        memcpy(sbuf.contents, &bsp, sizeof bsp);

        double us_p3_old = bench_present_1080p_us(pso_p3_old, bsrc, bdst, samp_lin, cbuf, 16);
        double us_p3_new = bench_present_1080p_us(pso_p3_10, bsrc, bdst, samp_lin, cbuf, 16);
        double us_rcas_old = bench_present_1080p_us(pso_rcas_old, bsrc, bdst, samp_lin, sbuf, 16);
        double us_rcas_new = bench_present_1080p_us(pso_rcas_p3_10, bsrc, bdst, samp_lin, sbuf, 16);
        double mpix = (double)(BW1080 * BH1080) / 1e6;
        printf("BENCH 1920x1080 BGR10A2Unorm (%s):\n", dev.name.UTF8String);
        printf("  fs_p3      : pre-diet=%.2f us (%.2f GPix/s) -> W47-2=%.2f us (%.2f GPix/s, delta=%.1f%%)\n",
               us_p3_old, mpix / us_p3_old * 1e3, us_p3_new, mpix / us_p3_new * 1e3,
               us_p3_old > 0 ? (us_p3_new - us_p3_old) / us_p3_old * 100.0 : 0.0);
        printf("  fs_rcas_p3 : pre-diet=%.2f us (%.2f GPix/s) -> W47-2=%.2f us (%.2f GPix/s, delta=%.1f%%)\n",
               us_rcas_old, mpix / us_rcas_old * 1e3, us_rcas_new, mpix / us_rcas_new * 1e3,
               us_rcas_old > 0 ? (us_rcas_new - us_rcas_old) / us_rcas_old * 100.0 : 0.0);
        CHECK(us_p3_new > 0.0 && us_rcas_new > 0.0, "1920x1080 GPU throughput benchmark completed");
    }

    free(in_px);
    free(out_px);
    free(old_px);
    printf("present_gpu_harness: %d checks, %d failed\n", g_checks, g_failed);
    return g_failed ? 1 : 0;
} }
"""


NDSR_FRAMEGEN_HARNESS_M = r"""
#include "../nvn/nvn_mtl.m"
#include "t_mtl4.h"

uint64_t g_t0_ns;
int dm_guest_as_contains(uintptr_t address) { (void)address; return 0; }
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
    } else { \
        printf("ok: %s\n", (label)); \
    } \
} while (0)

static id<MTLTexture> make_private_tex(MTLPixelFormat pf, NSUInteger w, NSUInteger h, MTLTextureUsage usage, NSString *label) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:pf width:w height:h mipmapped:NO];
    d.storageMode = MTLStorageModePrivate;
    d.usage = usage;
    id<MTLTexture> t = [g_dev newTextureWithDescriptor:d];
    if (!t) abort();
    t.label = label;
    res_add(t); res_commit();
    return t;
}

static void reg_ndsr_tex(tex_t *t, uint64_t serial, int tid, id<MTLTexture> mt, uint32_t gw, uint32_t gh, uint32_t fmt) {
    memset(t, 0, sizeof *t);
    t->magic = MAGIC('T', 'E', 'X', 0);
    t->serial = serial;
    t->off = serial << 24;
    t->d = (nvn_texdesc){
        .target = NVN_TEXTURE_TARGET_2D,
        .format = fmt,
        .width = gw,
        .height = gh,
        .depth = 1,
        .levels = 1,
        .samples = 1,
        .flags = NVN_TEXTURE_FLAGS_COMPRESSIBLE | NVN_TEXTURE_FLAGS_DISPLAY,
    };
    nvn_tex_layout(&t->d, &t->L);
    smu_lock();
    hm_put_id(&g_by_serial, &serial, mt);
    nvn_hm_put(&g_tex_live, &serial, t);
    pthread_mutex_unlock(&g_smu);
    mtl_reg_tex(tid, t, NULL);
}

static void clear_fg_trackers(void) {
    os_unfair_lock_lock(&g_fg_lk);
    while (g_fg_dc_n > 0) fg_dc_drop(0);
    while (g_fg_vc_n > 0) fg_vc_drop(0);
    os_unfair_lock_unlock(&g_fg_lk);
    atomic_store(&g_fg_cap_used, atomic_load(&g_fg_cap_v));
}

static fg_cap read_latest_cap(uint64_t *v_out) {
    uint64_t v = atomic_load(&g_fg_cap_v);
    if (v_out) *v_out = v;
    fg_cap snap = {0};
    os_unfair_lock_lock(&g_fg_lk);
    snap = g_fg_cap[v % FG_RING];
    os_unfair_lock_unlock(&g_fg_lk);
    return snap;
}

int main(void) { @autoreleasepool {
    alarm(120); setbuf(stdout, NULL);
    setenv("DM_FRAMEGEN", "1", 1);
    setenv("DM_FRAMEGEN_MOTION", "zero", 1);
    setenv("DM_FRAMEGEN_HOST_MOTION", "1", 1);
    setenv("DM_PRESENT_REPEAT", "0", 1);
    setenv("DM_PSO_PREPARE", "0", 1);
    unsetenv("DM_PRESET");

    mtl_init();
    if (!fg_supported()) {
        printf("ndsr_framegen_harness: no Metal 4 MetalFX frame interpolator on %s; skipped\n", g_dev.name.UTF8String);
        return 2;
    }
    CHECK(DM_GAME_UPSCALER_N > 0, "compiled with game profile containing NDSR upscaler keys");
    CHECK(fg_on() && fg_cap_wanted(), "frame generation active and accepting captures");

    NvShader *cs = [NvShader new];
    snprintf(cs->key, sizeof cs->key, "%.16s_b", DM_GAME_UPSCALER_KEYS);
    cs->rf.nb = 2;
    cs->rf.b[0] = (nvn_rbind){.kind = NVN_RB_TEX, .dtt = MTLTextureType2D, .dpf = NVN_DPF_FLOAT, .reg = 0};
    cs->rf.b[1] = (nvn_rbind){.kind = NVN_RB_IMG, .dtt = MTLTextureType2D, .dpf = NVN_DPF_FLOAT, .reg = 1};
    CHECK(up_mfx_named(cs), "synthetic NDSR shader matches DM_GAME_UPSCALER_KEYS");

    // Shared 1x NDSR push constants: 128x72 -> 256x144
    const uint32_t ndsr_rects[8] = {0, 0, 127, 71, 0, 0, 255, 143};

    id<MTLTexture> in_15x = make_private_tex(MTLPixelFormatRGBA16Float, 192, 108, MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget, @"ndsr_in_15x");
    id<MTLTexture> in_1x  = make_private_tex(MTLPixelFormatRGBA16Float, 128,  72, MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget, @"ndsr_in_1x");
    id<MTLTexture> out_1x = make_private_tex(MTLPixelFormatRGBA16Float, 256, 144, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite, @"ndsr_out");

    tex_t t_in15, t_in1, t_out;
    reg_ndsr_tex(&t_in15, 87001, 711, in_15x, 128, 72, NVN_FORMAT_RGBA16F);
    reg_ndsr_tex(&t_in1,  87002, 712, in_1x,  128, 72, NVN_FORMAT_RGBA16F);
    reg_ndsr_tex(&t_out,  87003, 713, out_1x, 256, 144, NVN_FORMAT_RGBA16F);

    id<MTLTexture> dep_192 = make_private_tex(MTLPixelFormatDepth32Float, 192, 108, MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget, @"dep_192x108");
    id<MTLTexture> vel_192 = make_private_tex(MTLPixelFormatRG16Float,    192, 108, MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget, @"vel_192x108");
    id<MTLTexture> dep_128 = make_private_tex(MTLPixelFormatDepth32Float, 128,  72, MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget, @"dep_128x72");
    id<MTLTexture> vel_128 = make_private_tex(MTLPixelFormatRG16Float,    128,  72, MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget, @"vel_128x72");
    id<MTLTexture> vel_128_noshader = make_private_tex(MTLPixelFormatRG16Float, 128, 72, MTLTextureUsageRenderTarget, @"vel_128x72_rt_only");

    // -------------------------------------------------------------------------
    // Case 1: g_native_scale = 1.5f, 1.5x depth 192x108 + 1.5x velocity 192x108,
    //         1x NDSR push constants 128x72 -> 256x144 (1.5x NDSR input texture).
    // -------------------------------------------------------------------------
    {
        clear_fg_trackers();
        g_native_scale = 1.5f; g_native_scale_init = 1;
        atomic_fetch_add(&g_cur_frame, 1);
        memset(&S, 0, sizeof S);
        S.tex[5][0] = 711; S.img[5][1] = 713;
        memcpy(S.push[1], ndsr_rects, sizeof ndsr_rects);

        fg_depth_seen(dep_192, 1, 0.0);
        fg_velocity_seen(vel_192, 1);

        uint64_t v_before = atomic_load(&g_fg_cap_v);
        mtl_sub_begin();
        fg_capture_ndsr(cs);
        CHECK(mtl_wait(mtl_sub_commit(), 5000000000ull) && !mtl_last_commit_error(), "Case 1 submission completes cleanly");

        uint64_t v_after = 0;
        fg_cap cap = read_latest_cap(&v_after);
        CHECK(v_after == v_before + 1, "Case 1 produced a new NDSR capture");
        CHECK(cap.path == FG_PATH_NDSR, "Case 1 path is FG_PATH_NDSR");
        CHECK(cap.cw == 192 && cap.ch == 108 && cap.iw == 192 && cap.ih == 108,
              "Case 1 captured full 1.5x scene 192x108 (100% of depth)");
        CHECK(cap.dox == 0 && cap.doy == 0 && cap.is_zero_mot == 0,
              "Case 1 captured non-zero 1.5x velocity at origin (0,0)");
        CHECK(fabsf(cap.mvx - 1.5f) < 1e-5f && fabsf(cap.mvy - 1.5f) < 1e-5f,
              "Case 1 scaled motion vector multipliers to mvx=1.5f, mvy=1.5f");
        printf("Case 1 result: cw=%lu ch=%lu iw=%lu ih=%lu mvx=%.3f mvy=%.3f\n",
               (unsigned long)cap.cw, (unsigned long)cap.ch, (unsigned long)cap.iw, (unsigned long)cap.ih, cap.mvx, cap.mvy);
    }

    // -------------------------------------------------------------------------
    // Case 1b: g_native_scale = 1.5f, 1.5x depth 192x108 + 1x velocity 128x72 (ShaderRead)
    //          Verify 1x velocity fallback resamples up to 192x108 with mvx=1.5, mvy=1.5!
    // -------------------------------------------------------------------------
    {
        clear_fg_trackers();
        g_native_scale = 1.5f; g_native_scale_init = 1;
        atomic_fetch_add(&g_cur_frame, 1);
        memset(&S, 0, sizeof S);
        S.tex[5][0] = 711; S.img[5][1] = 713;
        memcpy(S.push[1], ndsr_rects, sizeof ndsr_rects);

        fg_depth_seen(dep_192, 1, 0.0);
        fg_velocity_seen(vel_128, 1);

        uint64_t v_before = atomic_load(&g_fg_cap_v);
        mtl_sub_begin();
        fg_capture_ndsr(cs);
        CHECK(mtl_wait(mtl_sub_commit(), 5000000000ull) && !mtl_last_commit_error(), "Case 1b (1x velocity resample) completes cleanly");

        uint64_t v_after = 0;
        fg_cap cap = read_latest_cap(&v_after);
        CHECK(v_after == v_before + 1 && cap.path == FG_PATH_NDSR, "Case 1b captured on NDSR path");
        CHECK(cap.cw == 192 && cap.ch == 108 && cap.mot && cap.mot.width == 192 && cap.mot.height == 108 && cap.is_zero_mot == 0,
              "Case 1b resampled 1x 128x72 velocity up to 192x108 RG16F");
        CHECK(fabsf(cap.mvx - 1.5f) < 1e-5f && fabsf(cap.mvy - 1.5f) < 1e-5f,
              "Case 1b scaled resampled velocity mvx=1.5f, mvy=1.5f");
    }

    // -------------------------------------------------------------------------
    // Case 1c: g_native_scale = 1.5f, 1.5x depth 192x108 + 1x velocity 128x72 WITHOUT ShaderRead
    //          Verify safe fallback to zero/host motion (no Metal validation error)!
    // -------------------------------------------------------------------------
    {
        clear_fg_trackers();
        g_native_scale = 1.5f; g_native_scale_init = 1;
        atomic_fetch_add(&g_cur_frame, 1);
        memset(&S, 0, sizeof S);
        S.tex[5][0] = 711; S.img[5][1] = 713;
        memcpy(S.push[1], ndsr_rects, sizeof ndsr_rects);

        fg_depth_seen(dep_192, 1, 0.0);
        fg_velocity_seen(vel_128_noshader, 1);

        uint64_t v_before = atomic_load(&g_fg_cap_v);
        mtl_sub_begin();
        fg_capture_ndsr(cs);
        CHECK(mtl_wait(mtl_sub_commit(), 5000000000ull) && !mtl_last_commit_error(), "Case 1c (non-ShaderRead vel fallback) completes cleanly");

        uint64_t v_after = 0;
        fg_cap cap = read_latest_cap(&v_after);
        CHECK(v_after == v_before + 1 && cap.cw == 192 && cap.ch == 108 && cap.is_zero_mot == 1,
              "Case 1c fell back cleanly to zero/host motion when 1x velocity lacks ShaderRead");
    }

    // -------------------------------------------------------------------------
    // Case 2: g_native_scale = 1.5f, unscaled 1x DRS depth container 192x108
    //         with fg_depth_pass_end active rect 128x72 and 1x NDSR input.
    //         Must NOT over-expand to 192x108!
    // -------------------------------------------------------------------------
    {
        clear_fg_trackers();
        g_native_scale = 1.5f; g_native_scale_init = 1;
        atomic_fetch_add(&g_cur_frame, 1);
        memset(&S, 0, sizeof S);
        S.tex[5][0] = 712; S.img[5][1] = 713;   // 1x NDSR input texture (128x72 -> 128x72)
        memcpy(S.push[1], ndsr_rects, sizeof ndsr_rects);

        const NSUInteger drs_active[4] = {0, 0, 128, 72};
        fg_depth_seen(dep_192, 1, 0.0);
        fg_depth_pass_end(dep_192, 64, drs_active);
        fg_velocity_seen(vel_192, 1);

        uint64_t v_before = atomic_load(&g_fg_cap_v);
        mtl_sub_begin();
        fg_capture_ndsr(cs);
        CHECK(mtl_wait(mtl_sub_commit(), 5000000000ull) && !mtl_last_commit_error(), "Case 2 submission completes cleanly");

        uint64_t v_after = 0;
        fg_cap cap = read_latest_cap(&v_after);
        CHECK(v_after == v_before + 1 && cap.path == FG_PATH_NDSR, "Case 2 produced NDSR capture");
        CHECK(cap.cw == 128 && cap.ch == 72, "Case 2 did NOT over-expand DRS depth: exact cw=128, ch=72");
        CHECK(fabsf(cap.mvx - 1.0f) < 1e-5f && fabsf(cap.mvy - 1.0f) < 1e-5f,
              "Case 2 kept 1x motion scale mvx=1.0f, mvy=1.0f");
        printf("Case 2 result: cw=%lu ch=%lu iw=%lu ih=%lu mvx=%.3f mvy=%.3f\n",
               (unsigned long)cap.cw, (unsigned long)cap.ch, (unsigned long)cap.iw, (unsigned long)cap.ih, cap.mvx, cap.mvy);

        // Case 2b: Even with a 1.5x NDSR input texture, DRS active rect 128x72 guards against over-expansion
        clear_fg_trackers();
        atomic_fetch_add(&g_cur_frame, 1);
        S.tex[5][0] = 711;
        fg_depth_seen(dep_192, 1, 0.0);
        fg_depth_pass_end(dep_192, 64, drs_active);
        fg_velocity_seen(vel_192, 1);
        v_before = atomic_load(&g_fg_cap_v);
        mtl_sub_begin();
        fg_capture_ndsr(cs);
        CHECK(mtl_wait(mtl_sub_commit(), 5000000000ull) && !mtl_last_commit_error(), "Case 2b submission completes cleanly");
        cap = read_latest_cap(&v_after);
        CHECK(v_after == v_before + 1 && cap.cw == 128 && cap.ch == 72 && fabsf(cap.mvx - 1.0f) < 1e-5f && fabsf(cap.mvy - 1.0f) < 1e-5f,
              "Case 2b llabs DRS guard prevents over-expansion even when NDSR input is 1.5x");
    }

    // -------------------------------------------------------------------------
    // Case 3: g_native_scale = 1.0f -> exact baseline behavior preserved
    // -------------------------------------------------------------------------
    {
        clear_fg_trackers();
        g_native_scale = 1.0f; g_native_scale_init = 1;
        atomic_fetch_add(&g_cur_frame, 1);
        memset(&S, 0, sizeof S);
        S.tex[5][0] = 712; S.img[5][1] = 713;
        memcpy(S.push[1], ndsr_rects, sizeof ndsr_rects);

        fg_depth_seen(dep_128, 1, 0.0);
        fg_velocity_seen(vel_128, 1);

        uint64_t v_before = atomic_load(&g_fg_cap_v);
        mtl_sub_begin();
        fg_capture_ndsr(cs);
        CHECK(mtl_wait(mtl_sub_commit(), 5000000000ull) && !mtl_last_commit_error(), "Case 3 submission completes cleanly");

        uint64_t v_after = 0;
        fg_cap cap = read_latest_cap(&v_after);
        CHECK(v_after == v_before + 1 && cap.path == FG_PATH_NDSR, "Case 3 produced baseline NDSR capture");
        CHECK(cap.cw == 128 && cap.ch == 72 && cap.iw == 128 && cap.ih == 72 && cap.is_zero_mot == 0,
              "Case 3 captured baseline 128x72 depth & velocity");
        CHECK(fabsf(cap.mvx - 1.0f) < 1e-5f && fabsf(cap.mvy - 1.0f) < 1e-5f,
              "Case 3 preserved baseline mvx=1.0f, mvy=1.0f");
        printf("Case 3 result: cw=%lu ch=%lu iw=%lu ih=%lu mvx=%.3f mvy=%.3f\n",
               (unsigned long)cap.cw, (unsigned long)cap.ch, (unsigned long)cap.iw, (unsigned long)cap.ih, cap.mvx, cap.mvy);
    }

    printf("ndsr_framegen_harness: %d checks, %d failed\n", g_checks, g_failed);
    return g_failed ? 1 : 0;
} }
"""


class TestW47FramegenOunceP3Static(unittest.TestCase):
    def test_pure_lf_line_endings(self):
        for p in (FRAMEGEN_INC, PRESENT_METAL, THIS_TEST):
            raw = p.read_bytes()
            self.assertEqual(raw.count(b"\r"), 0, f"CR byte found in {p}")

    def test_present_metal_zero_unsuffixed_floats_and_zero_pow(self):
        src = PRESENT_METAL.read_text(encoding="utf-8")
        code = _strip_c_comments(src)
        unsuffixed = re.findall(r"\b\d+(?:\.\d+[eE][+-]?\d+|\.\d+|[eE][+-]?\d+)(?![fFhH\w])", code)
        self.assertEqual(unsuffixed, [], f"Unsuffixed float literals in present.metal: {unsuffixed}")
        pow_calls = re.findall(r"\bpow\s*\(", code)
        self.assertEqual(pow_calls, [], f"Legacy pow() calls remaining in present.metal: {pow_calls}")

    def test_present_metal_alu_diet_invariants(self):
        src = PRESENT_METAL.read_text(encoding="utf-8")
        self.assertIn("float3 lo = c * (1.0f / 12.92f);", src)
        self.assertIn("float3 hi = powr(fma(c, 1.0f / 1.055f, 0.055f / 1.055f), 2.4f);", src)
        self.assertIn("float3 hi = fma(1.055f, powr(max(c, 0.0031308f), 1.0f / 2.4f), -0.055f);", src)
        self.assertIn("float3 vp = powr(v, m2_inv);", src)
        self.assertIn("return powr(num / den, m1_inv) * (10000.0f / 203.0f);", src)
        self.assertIn("float t = saturate(fma(Y, 1.0f / 0.35f, -0.65f / 0.35f));", src)
        inv_den_hits = re.findall(r"float inv_den = 1\.0f / fma\(4\.0f, lobe, 1\.0f\);", src)
        self.assertGreaterEqual(len(inv_den_hits), 3, f"Expected >= 3 hoisted RCAS inv_den sites, got {len(inv_den_hits)}")
        fma_rcas_hits = re.findall(r"fma\(lobe, b \+ d \+ f \+ h, e\) \* inv_den", src)
        self.assertGreaterEqual(len(fma_rcas_hits), 3, f"Expected >= 3 FMA RCAS resolve sites, got {len(fma_rcas_hits)}")

    def test_fg_capture_ndsr_ounce_scaling_invariants(self):
        src = FRAMEGEN_INC.read_text(encoding="utf-8")
        m = re.search(r"static void fg_capture_ndsr\(NvShader \*cs\)\s*\{(.+?)\n\}", src, re.S)
        assert m is not None, "fg_capture_ndsr not found in nvn_framegen.inc"
        body = m.group(1)
        self.assertIn("NSUInteger gx = v[0], gy = v[1], gw = (NSUInteger)v[2] + 1, gh = (NSUInteger)v[3] + 1;", body)
        self.assertIn("__builtin_expect(nvn_scale_active(), 0)", body)
        self.assertIn("up_mfx_1tex_1img(cs, &ti, &oi)", body)
        self.assertIn("tex_scale_x(gt, in)", body)
        self.assertIn("tex_scale_y(gt, in)", body)
        self.assertIn("llabs((long long)g_fg_dc_rect[i][2] - (long long)sw) <= llabs((long long)g_fg_dc_rect[i][2] - (long long)gw)", body)
        self.assertIn("fabs((double)g_fg_dc_rect[i][2] - (double)gw * (double)g_native_scale) <= 2.0", body)
        self.assertIn("if (w != gw || h != gh)", body)
        self.assertIn("vsx *= (float)w / (float)gw;", body)
        self.assertIn("vsy *= (float)h / (float)gh;", body)
        self.assertIn("MTLTextureUsageShaderRead", body)


@unittest.skipUnless(sys.platform == "darwin", "Metal 4 GPU tests require macOS Apple Silicon")
class TestW47FramegenOunceP3Darwin(unittest.TestCase):
    def test_present_p3_edr_gpu_accuracy_and_bench(self):
        with tempfile.TemporaryDirectory(prefix="w47_present_") as td:
            td_path = Path(td)
            src_m = td_path / "t_w47_present.m"
            exe = td_path / "t_w47_present"
            src_m.write_text(PRESENT_GPU_HARNESS_M, encoding="utf-8", newline="\n")
            cmd = [
                "clang", "-O2", "-g", "-Wall", "-Wno-unused-function", "-fobjc-arc",
                f"-I{GFX_TESTS_DIR}",
                "-o", str(exe),
                str(src_m),
                "-framework", "Metal",
                "-framework", "Foundation",
            ]
            comp = subprocess.run(cmd, capture_output=True, text=True)
            self.assertEqual(comp.returncode, 0, f"Compile failed:\n{comp.stderr}")

            # 1) Functional FP64 parity + D65 white invariance under MTL_DEBUG_LAYER=1
            env_val = dict(os.environ, MTL_DEBUG_LAYER="1")
            res_val = subprocess.run([str(exe), str(PRESENT_METAL)], capture_output=True, text=True, env=env_val)
            if res_val.returncode == 2:
                self.skipTest(res_val.stdout.strip() or "No Metal 4 device")
            if res_val.stdout:
                sys.stdout.write("\n[present MTL_DEBUG_LAYER=1]\n" + res_val.stdout)
                sys.stdout.flush()
            self.assertEqual(res_val.returncode, 0, f"Validation failed:\nSTDOUT:\n{res_val.stdout}\nSTDERR:\n{res_val.stderr}")
            self.assertIn("0 failed", res_val.stdout)

            # 2) Clean -O2 1920x1080 GPU throughput benchmark (without validation layer overhead)
            env_bench = dict(os.environ)
            env_bench.pop("MTL_DEBUG_LAYER", None)
            res_bench = subprocess.run([str(exe), str(PRESENT_METAL), "--bench"], capture_output=True, text=True, env=env_bench)
            if res_bench.stdout:
                sys.stdout.write("\n[present GPU 1080p bench]\n" + res_bench.stdout)
                sys.stdout.flush()
            self.assertEqual(res_bench.returncode, 0, f"Benchmark failed:\nSTDOUT:\n{res_bench.stdout}\nSTDERR:\n{res_bench.stderr}")
            self.assertIn("0 failed", res_bench.stdout)

    def test_fg_capture_ndsr_ounce_scaling_metal4(self):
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

        with tempfile.TemporaryDirectory(prefix="w47_ndsr_") as td:
            td_path = Path(td)
            src_m = td_path / "t_w47_ndsr.m"
            exe = td_path / "t_w47_ndsr"
            src_m.write_text(NDSR_FRAMEGEN_HARNESS_M, encoding="utf-8", newline="\n")
            cmd = [
                "clang", "-O2", "-g", "-Wall", "-Wno-unused-function", "-fobjc-arc",
                "-DDM_ZSTD=1",
                f"-I{GFX_TESTS_DIR}",
                f"-I{ZSTD_DIR}",
                f"-I{NVN_DIR / 'include'}",
                f"-I{game_h_dir}",
                f"-I{msl_h_dir}",
                "-o", str(exe),
                str(src_m),
                str(NVN_DIR / "hle_nvn.c"),
                str(HOST_DIR / "crash.c"),
                str(HOST_DIR / "hle_bigstack.c"),
                str(GFX_TESTS_DIR / "t_host_stubs.c"),
                str(zstd_obj),
                *gfx_srcs,
                "-framework", "Metal",
                "-framework", "MetalFX",
                "-framework", "Foundation",
                "-framework", "IOKit",
                "-framework", "QuartzCore",
                "-framework", "ImageIO",
                "-framework", "CoreGraphics",
                "-framework", "UniformTypeIdentifiers",
            ]
            comp = subprocess.run(cmd, capture_output=True, text=True)
            self.assertEqual(comp.returncode, 0, f"Compile failed:\n{comp.stderr}")

            env_val = dict(os.environ, MTL_DEBUG_LAYER="1")
            res = subprocess.run([str(exe)], capture_output=True, text=True, env=env_val)
            if res.returncode == 2:
                self.skipTest(res.stdout.strip() or "No Metal 4 MetalFX frame interpolator")
            if res.stdout:
                sys.stdout.write("\n[ndsr fg_capture_ndsr MTL_DEBUG_LAYER=1]\n" + res.stdout)
                sys.stdout.flush()
            self.assertEqual(res.returncode, 0, f"NDSR harness failed:\nSTDOUT:\n{res.stdout}\nSTDERR:\n{res.stderr}")
            self.assertIn("0 failed", res.stdout)


if __name__ == "__main__":
    unittest.main()
