// The present: the frame drawn into the drawable, cropped (nvn_mtl.m present_pipeline)
#include <metal_stdlib>
#include <MetalPerformancePrimitives/MetalPerformancePrimitives.h>
#if __METAL_VERSION__ >= 400 && __has_include(<MetalPerformancePrimitives/MPPTensorOpsConvolution2d.h>)
#include <MetalPerformancePrimitives/MPPTensorOpsConvolution2d.h>
#endif
using namespace metal;
struct V { float4 p [[position]]; float2 uv; };
vertex V vs(uint id [[vertex_id]]) { float2 uv = float2((id << 1) & 2, id & 2); V o; o.p = float4(uv * float2(2, -2) + float2(-1, 1), 0, 1); o.uv = uv; return o; }
struct Crop { float4 rect; float4 edge; };
// Minification: texels per pixel the filter widens to at most (smaller pictures alias a little again). A radius-1 tent
// spans at most 2 * 3 = 6 texels an axis (3 bilinear fetches, 9 in 2D; at most 4 in 2D up to 2:1).
constant float MINIFY_SCALE_MAX = 3.0f;
// Non-negative tent (radius 1, in pixels of the picture as shown): exact with hardware bilinear pairing (no negative lobes
// that cross zero within a pair), 4 fetches a pixel up to 2:1 and at most 9 up to 3:1.
static float tent(float x) { return max(1.0f - abs(x), 0.0f); }
// One tap along an axis: texels a and a + 1 of the tent around centre p (texel units) for scale s, taken by one bilinear
// fetch at their weighted centroid, clamped to the crop's [lo, hi] texel centres and converted to normalized uv.
static float minify_pair(int a, int last, float p, float s, float lo, float hi, float inv_size, thread float &pos) {
    float wa = tent((float(a) + 0.5f - p) / s);
    float wb = a + 1 <= last ? tent((float(a) + 1.5f - p) / s) : 0.0f;
    float w = wa + wb;
    pos = clamp(float(a) + 0.5f + (w > 1e-6f ? wb / w : 0.5f), lo, hi) * inv_size;
    return w;
}
// Builds up to 3 bilinear taps (pos in normalized uv, normalized wgt) for one axis in registers (no dynamic array indexing,
// avoiding stack spills on Apple GPUs). A non-minified axis takes one bilinear tap.
static void minify_axis(float step, float p, float lo, float hi, float inv_size, thread float3 &pos, thread float3 &wgt) {
    if (step < 1.001f) { pos = float3(clamp(p, lo, hi) * inv_size, 0.0f, 0.0f); wgt = float3(1.0f, 0.0f, 0.0f); return; }
    float s = min(step, MINIFY_SCALE_MAX);
    int i0 = int(floor(p - 0.5f - s)) + 1, last = min(int(ceil(p - 0.5f + s)) - 1, i0 + 5);
    float p0 = 0.0f, p1 = 0.0f, p2 = 0.0f;
    float w0 = minify_pair(i0, last, p, s, lo, hi, inv_size, p0);
    float w1 = i0 + 2 <= last ? minify_pair(i0 + 2, last, p, s, lo, hi, inv_size, p1) : 0.0f;
    float w2 = i0 + 4 <= last ? minify_pair(i0 + 4, last, p, s, lo, hi, inv_size, p2) : 0.0f;
    float wsum = w0 + w1 + w2;
    if (wsum <= 1e-6f) { pos = float3(clamp(p, lo, hi) * inv_size, 0.0f, 0.0f); wgt = float3(1.0f, 0.0f, 0.0f); return; }
    pos = float3(p0, p1, p2);
    wgt = float3(w0, w1, w2) / wsum;
}
static float4 sample_row(texture2d<float> t, sampler s, float3 px, float3 wx, float py) {
    float4 r = wx.x * t.sample(s, float2(px.x, py));
    if (wx.y > 0.0f) r += wx.y * t.sample(s, float2(px.y, py));
    if (wx.z > 0.0f) r += wx.z * t.sample(s, float2(px.z, py));
    return r;
}
// A picture shown at its size or larger takes one bilinear tap. One shown smaller (e.g. a 2560x1440 frame in a 1920x1080
// rectangle or a 1280x720 window) is filtered over each pixel's footprint with a separable tent kernel stretched by the
// scale, two texels an axis per bilinear fetch: one bilinear tap weighs texels unevenly by pixel-centre phase, so edges
// stair-step and crawl as they move (minification aliasing), and past 2:1 texels are skipped entirely. Fetches stay within
// the crop (edge: its first and last texel centres in uv).
fragment float4 fs(V in [[stage_in]], texture2d<float> t [[texture(0)]], sampler s [[sampler(0)]], constant Crop& c [[buffer(0)]]) {
    float2 uv = in.uv * c.rect.zw + c.rect.xy;
    float2 size = float2(t.get_width(), t.get_height());
    float2 step = abs(float2(dfdx(uv.x), dfdy(uv.y))) * size;   // texels per pixel: uv is linear over the triangle, so the derivatives are exact
    if (step.x < 1.001f && step.y < 1.001f) return t.sample(s, clamp(uv, c.edge.xy, c.edge.zw));
    float2 inv_size = 1.0f / size, p = uv * size;
    float2 lo = min(c.edge.xy, c.edge.zw) * size, hi = max(c.edge.xy, c.edge.zw) * size;   // first and last texel centres of the crop, texel units
    float3 px, wx, py, wy;
    minify_axis(step.x, p.x, lo.x, hi.x, inv_size.x, px, wx);
    minify_axis(step.y, p.y, lo.y, hi.y, inv_size.y, py, wy);
    float4 sum = wy.x * sample_row(t, s, px, wx, py.x);
    if (wy.y > 0.0f) sum += wy.y * sample_row(t, s, px, wx, py.y);
    if (wy.z > 0.0f) sum += wy.z * sample_row(t, s, px, wx, py.z);
    return sum;
}

// The touch controls drawn into the frame (nvn_mtl.m touch_draw, dm/host/touch_draw.h): one instance per control, a quad from its place on the canvas (dst: x, y, w, h normalized,
// y down) textured with its look in the atlas (src, normalized), premultiplied alpha over the picture (the pipeline's blending, host_msl_rps_over), as Core Animation laid the layer over it
struct TouchQuad { float4 dst; float4 src; };
struct TouchV { float4 p [[position]]; float2 uv; };
vertex TouchV vs_touch(uint id [[vertex_id]], uint q [[instance_id]], const device TouchQuad *quads [[buffer(0)]]) {
    float2 c = float2(id & 1, id >> 1); TouchQuad k = quads[q];   // a strip of four: (0, 0) (1, 0) (0, 1) (1, 1)
    float2 d = k.dst.xy + c * k.dst.zw;
    TouchV o; o.p = float4(d.x * 2 - 1, 1 - d.y * 2, 0, 1); o.uv = k.src.xy + c * k.src.zw; return o;
}
fragment float4 fs_touch(TouchV in [[stage_in]], texture2d<float> t [[texture(0)]], sampler s [[sampler(0)]]) { return t.sample(s, in.uv); }
fragment float4 fs_touch_grey(TouchV in [[stage_in]], texture2d<float> t [[texture(0)]], sampler s [[sampler(0)]]) { float2 v = t.sample(s, in.uv).rg; return float4(v.xxx, v.y); }   // a grey and alpha atlas (RG8)

// Sharpening (DM_PRESENT_SHARPEN, nvn_mtl.m present_sharpen): the same draw as fs with FidelityFX FSR1's Robust Contrast Adaptive Sharpening (RCAS, ffx_fsr1.h FsrRcasF) fused in.
// Its four neighbours are one source texel away (k.yz), clamped to the crop like the centre, so a 1:1 present is RCAS on the picture's own grid and a scaled crop is RCAS of the
// bilinear field (five bilinear taps). k.x is RCAS's linear sharpness, exp2(-stops) (FsrRcasCon). Alpha passes through as fs passes it (FSR_RCAS_PASSTHROUGH_ALPHA), so the
// screenshots and offscreen presents keep it. Without FSR_RCAS_DENOISE, as FSR's default. The limiter's reciprocals take a small epsilon that ffx_fsr1.h does not: its
// reciprocal of 0 (a black ring, or a white one) gives 0 * inf there, which its max() swallows on AMD's hardware, and Metal's max() of a NaN is not specified to do the same.
// Ported from ffx_fsr1.h of the FidelityFX FSR 1.0 SDK, whose notice follows:
//
// Copyright (c) 2021 Advanced Micro Devices, Inc. All rights reserved.
// Permission is hereby granted, free of charge, to any person obtaining a copy
// of this software and associated documentation files(the "Software"), to deal
// in the Software without restriction, including without limitation the rights
// to use, copy, modify, merge, publish, distribute, sublicense, and / or sell
// copies of the Software, and to permit persons to whom the Software is
// furnished to do so, subject to the following conditions :
// The above copyright notice and this permission notice shall be included in
// all copies or substantial portions of the Software.
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
// IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
// FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT.IN NO EVENT SHALL THE
// AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
// LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
// OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN
// THE SOFTWARE.
struct Sharp { float4 rect; float4 edge; float4 k; };
#define FSR_RCAS_LIMIT (0.25f - (1.0f / 16.0f))
fragment float4 fs_rcas(V in [[stage_in]], texture2d<float> t [[texture(0)]], sampler s [[sampler(0)]], constant Sharp& c [[buffer(0)]]) {
    // The minimal 3x3 neighbourhood:  b
    //                               d e f
    //                                 h
    float2 u = clamp(in.uv * c.rect.zw + c.rect.xy, c.edge.xy, c.edge.zw), dx = float2(c.k.y, 0), dy = float2(0, c.k.z);
    float4 ee = t.sample(s, u);
    float3 e = ee.rgb;
    float3 b = t.sample(s, clamp(u - dy, c.edge.xy, c.edge.zw)).rgb, h = t.sample(s, clamp(u + dy, c.edge.xy, c.edge.zw)).rgb;
    float3 d = t.sample(s, clamp(u - dx, c.edge.xy, c.edge.zw)).rgb, f = t.sample(s, clamp(u + dx, c.edge.xy, c.edge.zw)).rgb;
    // Min and max of the ring
    float3 mn4 = min(min(b, d), min(f, h)), mx4 = max(max(b, d), max(f, h));
    // The limiters: the largest negative lobe that keeps the result inside the 0..1 range the ring and the centre allow
    float3 hitMin = min(mn4, e) / (4.0f * mx4 + 1e-5f);
    float3 hitMax = (1.0f - max(mx4, e)) / (4.0f * mn4 - 4.0f - 1e-5f);
    float3 lobe3 = max(-hitMin, hitMax);
    float lobe = max(-FSR_RCAS_LIMIT, min(max(lobe3.r, max(lobe3.g, lobe3.b)), 0.0f)) * c.k.x;
    // Resolve
    float inv_den = 1.0f / fma(4.0f, lobe, 1.0f);
    return float4(fma(lobe, b + d + f + h, e) * inv_den, ee.a);
}

// Auto-HDR (EDR) & Display P3 output (Ounce + mode, DM_AUTO_HDR=1): linearize perceptual sRGB, map Rec.709 -> Display P3
// with a subtle wide-gamut expansion (white point invariant), and smoothly lift bright highlights above 0.65 linear up to min(headroom, 3.0).
static inline __attribute__((unused)) float3 srgb_to_linear(float3 c) {
    c = max(c, 0.0f);
    float3 lo = c * (1.0f / 12.92f);
    float3 hi = powr(fma(c, 1.0f / 1.055f, 0.055f / 1.055f), 2.4f);
    return select(hi, lo, c <= 0.04045f);
}
static inline __attribute__((unused)) float3 linear_to_srgb(float3 c) {
    c = max(c, 0.0f);
    float3 lo = c * 12.92f;
    float3 hi = fma(1.055f, powr(max(c, 0.0031308f), 1.0f / 2.4f), -0.055f);
    return select(hi, lo, c <= 0.0031308f);
}
static float3 rec709_to_p3(float3 c) {
    return float3(
        0.8224621f * c.r + 0.1775380f * c.g,
        0.0331941f * c.r + 0.9668058f * c.g,
        0.0170827f * c.r + 0.0723974f * c.g + 0.9105199f * c.b
    );
}
// Color-accurate 10-bit SDR Rec.709 -> Display P3-D65 (sRGB transfer curve, P3-D65 primaries): used for BGR10A2Unorm (macOS) and BGR10_XR (iOS) drawables.
// Wave 55 SFU diet: pure ALU FMA minimax polynomials (EOTF deg-8 on [0.04045, 1], OETF deg-6 in x^0.25 on [0.0031308^0.25, 1],
// max end-to-end error < 3.2e-6 / < 0.004 10-bit LSB, exact f(0)=0 & f(1)=1, monotonic) + neutral grey fast-bypass (matrix rows sum to 1).
static inline float3 srgb_to_linear_poly(float3 c) {
    c = max(c, 0.0f);
    float3 lo = c * (1.0f / 12.92f);
    float3 hi = fma(c, -1.371082962e-01f, 6.139857173e-01f);
    hi = fma(hi, c, -1.185835481e+00f);
    hi = fma(hi, c, 1.331715584e+00f);
    hi = fma(hi, c, -1.049339771e+00f);
    hi = fma(hi, c, 9.115486145e-01f);
    hi = fma(hi, c, 4.784298241e-01f);
    hi = fma(hi, c, 3.575980663e-02f);
    hi = fma(hi, c, 8.439725498e-04f);
    return select(hi, lo, c <= 0.04045f);
}
// High-precision FP32 Chebyshev deg-8 sRGB EOTF (max_err <= 1.03e-6 on [0.04045, 1], exact f(1)=1, <= 5.7e-7 on [0.5, 1])
// for auto_hdr_p3 where EDR boost amplifies upper-range EOTF error by up to 5.6x (zero SFU instructions).
static inline float3 srgb_to_linear_poly_hi(float3 c) {
    c = max(c, 0.0f);
    float3 lo = c * (1.0f / 12.92f);
    float3 hi = fma(c, -6.161169708e-02f, 3.117845356e-01f);
    hi = fma(hi, c, -6.912336349e-01f);
    hi = fma(hi, c, 9.053104520e-01f);
    hi = fma(hi, c, -8.413276076e-01f);
    hi = fma(hi, c, 8.541345000e-01f);
    hi = fma(hi, c, 4.869156778e-01f);
    hi = fma(hi, c, 3.516958281e-02f);
    hi = fma(hi, c, 8.581652655e-04f);
    return select(hi, lo, c <= 0.04045f);
}
static inline float3 linear_to_srgb_poly(float3 c) {
    c = max(c, 0.0f);
    float3 lo = c * 12.92f;
    float3 v = sqrt(sqrt(max(c, 0.0031308f)));
    float3 hi = fma(v, 6.820656359e-02f, -3.184160292e-01f);
    hi = fma(hi, v, 6.571883559e-01f);
    hi = fma(hi, v, -8.529574871e-01f);
    hi = fma(hi, v, 1.365921021e+00f);
    hi = fma(hi, v, 1.396041363e-01f);
    hi = fma(hi, v, -5.954660848e-02f);
    return select(hi, lo, c <= 0.0031308f);
}
static float3 sdr_to_p3(float3 rgb) {
    float cmax = max(rgb.r, max(rgb.g, rgb.b));
    float cmin = min(rgb.r, min(rgb.g, rgb.b));
    if (cmax <= 0.0f || (cmax - cmin) < 1.0e-4f) return saturate(rgb);
    return saturate(linear_to_srgb_poly(saturate(rec709_to_p3(srgb_to_linear_poly(rgb)))));
}
fragment float4 fs_p3(V in [[stage_in]], texture2d<float> t [[texture(0)]], sampler s [[sampler(0)]], constant Crop& c [[buffer(0)]]) {
    float2 uv = in.uv * c.rect.zw + c.rect.xy;
    float2 size = float2(t.get_width(), t.get_height());
    float2 step = abs(float2(dfdx(uv.x), dfdy(uv.y))) * size;
    float4 col;
    if (step.x < 1.001f && step.y < 1.001f) {
        col = t.sample(s, clamp(uv, c.edge.xy, c.edge.zw));
    } else {
        float2 inv_size = 1.0f / size, p = uv * size;
        float2 lo = min(c.edge.xy, c.edge.zw) * size, hi = max(c.edge.xy, c.edge.zw) * size;
        float3 px, wx, py, wy;
        minify_axis(step.x, p.x, lo.x, hi.x, inv_size.x, px, wx);
        minify_axis(step.y, p.y, lo.y, hi.y, inv_size.y, py, wy);
        col = wy.x * sample_row(t, s, px, wx, py.x);
        if (wy.y > 0.0f) col += wy.y * sample_row(t, s, px, wx, py.y);
        if (wy.z > 0.0f) col += wy.z * sample_row(t, s, px, wx, py.z);
    }
    return float4(sdr_to_p3(col.rgb), 1.0f);
}
fragment float4 fs_rcas_p3(V in [[stage_in]], texture2d<float> t [[texture(0)]], sampler s [[sampler(0)]], constant Sharp& c [[buffer(0)]]) {
    float2 u = clamp(in.uv * c.rect.zw + c.rect.xy, c.edge.xy, c.edge.zw), dx = float2(c.k.y, 0), dy = float2(0, c.k.z);
    float4 ee = t.sample(s, u);
    float3 e = ee.rgb;
    float3 b = t.sample(s, clamp(u - dy, c.edge.xy, c.edge.zw)).rgb, h = t.sample(s, clamp(u + dy, c.edge.xy, c.edge.zw)).rgb;
    float3 d = t.sample(s, clamp(u - dx, c.edge.xy, c.edge.zw)).rgb, f = t.sample(s, clamp(u + dx, c.edge.xy, c.edge.zw)).rgb;
    float3 mn4 = min(min(b, d), min(f, h)), mx4 = max(max(b, d), max(f, h));
    float3 hitMin = min(mn4, e) / (4.0f * mx4 + 1e-5f);
    float3 hitMax = (1.0f - max(mx4, e)) / (4.0f * mn4 - 4.0f - 1e-5f);
    float3 lobe3 = max(-hitMin, hitMax);
    float lobe = max(-FSR_RCAS_LIMIT, min(max(lobe3.r, max(lobe3.g, lobe3.b)), 0.0f)) * c.k.x;
    float inv_den = 1.0f / fma(4.0f, lobe, 1.0f);
    float3 rgb = fma(lobe, b + d + f + h, e) * inv_den;
    return float4(sdr_to_p3(rgb), 1.0f);
}
// Opt-in app-local linear-light dimming via Metal tile-SRAM programmable blending (no extra render pass, framebufferOnly-safe).
struct HeatDim { float4 mul; };
fragment float4 fs_heat_dim_linear(V in [[stage_in]], float4 dst [[color(0)]], constant HeatDim &d [[buffer(0)]]) {
    (void)in;
    return float4(max(dst.rgb, 0.0f) * d.mul.x, dst.a);
}
fragment float4 fs_heat_dim_srgb(V in [[stage_in]], float4 dst [[color(0)]], constant HeatDim &d [[buffer(0)]]) {
    (void)in;
    float3 lin = srgb_to_linear_poly(saturate(dst.rgb)) * d.mul.x;
    return float4(saturate(linear_to_srgb_poly(lin)), dst.a);
}
// Exact CIE 1931 BT.2020 (D65) -> Display P3 (P3-D65) conversion matrix (rows sum to 1.0, D65 invariant).
static float3 bt2020_to_p3(float3 c) {
    return float3(
         1.3435783f * c.r - 0.2821797f * c.g - 0.0613986f * c.b,
        -0.0652975f * c.r + 1.0757879f * c.g - 0.0104905f * c.b,
         0.0028218f * c.r - 0.0195985f * c.g + 1.0167767f * c.b
    );
}
// SMPTE ST.2084 PQ EOTF -> linear luminance normalized to BT.2408 paper white (203 nits = 1.0 EDR).
static float3 pq_to_edr(float3 v) {
    v = saturate(v);
    constexpr float m1_inv = 16384.0f / 2610.0f;
    constexpr float m2_inv = 32.0f / 2523.0f;
    constexpr float c1 = 3424.0f / 4096.0f;
    constexpr float c2 = 2413.0f / 128.0f;
    constexpr float c3 = 2392.0f / 128.0f;
    float3 vp = powr(v, m2_inv);
    float3 num = max(vp - c1, 0.0f);
    float3 den = max(c2 - c3 * vp, 1e-6f);
    return powr(num / den, m1_inv) * (10000.0f / 203.0f);
}
// Smooth luminance-preserving shoulder into Apple EDR headroom so native HDR highlights above peak roll off cleanly.
static float3 edr_soft_clip(float3 p3, float headroom) {
    float peak = max(headroom, 1.0f);
    float Y = dot(p3, float3(0.2289746f, 0.6917385f, 0.0792869f));
    float knee = 0.80f * peak;
    if (Y <= knee || Y <= 1e-6f) return p3;
    float excess = Y - knee;
    float span = max(peak - knee, 1e-4f);
    float Y_out = knee + span * (excess / (excess + span));
    return p3 * (Y_out / Y);
}
// mode_hr encoding in Sharp.k.w:
//   > 0        : SDR swapchain -> Auto-HDR & Display P3-D65 (headroom = mode_hr)
//   [-100, 0)  : Native Switch 2 HDR10 (PQ ST.2084 + BT.2020) -> Linear P3-D65 EDR (headroom = -mode_hr)
//   < -100     : Native linear scRGB HDR -> Linear P3-D65 EDR (headroom = -mode_hr - 100)
static float3 auto_hdr_p3(float3 rgb, float mode_hr) {
    if (mode_hr < -100.0f) {
        float3 p3 = rec709_to_p3(rgb);
        return edr_soft_clip(p3, -mode_hr - 100.0f);
    }
    if (mode_hr < 0.0f) {
        float3 p3 = bt2020_to_p3(pq_to_edr(rgb));
        return edr_soft_clip(p3, -mode_hr);
    }
    float3 lin = srgb_to_linear_poly_hi(rgb);
    float3 p3 = max(mix(rec709_to_p3(lin), lin, 0.20f), 0.0f);
    float peak = clamp(mode_hr, 1.0f, 3.0f);
    float Y = dot(p3, float3(0.2289746f, 0.6917385f, 0.0792869f));
    float mx = max(p3.r, max(p3.g, p3.b));
    float mn = min(p3.r, min(p3.g, p3.b));
    float chroma = (mx > 1e-4f) ? saturate((mx - mn) / mx) : 0.0f;
    // Moderate achromatic diffuse white (flat UI/clouds) in fallback mode so neural<->fallback never slams paper white to 3x.
    float white_cap = mix(0.62f, 1.0f, smoothstep(0.05f, 0.28f, chroma));
    float t = saturate(fma(Y, 1.0f / 0.35f, -0.65f / 0.35f));
    float boost = 1.0f + (peak - 1.0f) * (t * t) * white_cap;
    return edr_soft_clip(p3 * boost, peak);
}
fragment float4 fs_edr(V in [[stage_in]], texture2d<float> t [[texture(0)]], sampler s [[sampler(0)]], constant Sharp& c [[buffer(0)]]) {
    float2 uv = in.uv * c.rect.zw + c.rect.xy;
    float2 size = float2(t.get_width(), t.get_height());
    float2 step = abs(float2(dfdx(uv.x), dfdy(uv.y))) * size;
    float4 col;
    if (step.x < 1.001f && step.y < 1.001f) {
        col = t.sample(s, clamp(uv, c.edge.xy, c.edge.zw));
    } else {
        float2 inv_size = 1.0f / size, p = uv * size;
        float2 lo = min(c.edge.xy, c.edge.zw) * size, hi = max(c.edge.xy, c.edge.zw) * size;
        float3 px, wx, py, wy;
        minify_axis(step.x, p.x, lo.x, hi.x, inv_size.x, px, wx);
        minify_axis(step.y, p.y, lo.y, hi.y, inv_size.y, py, wy);
        col = wy.x * sample_row(t, s, px, wx, py.x);
        if (wy.y > 0.0f) col += wy.y * sample_row(t, s, px, wx, py.y);
        if (wy.z > 0.0f) col += wy.z * sample_row(t, s, px, wx, py.z);
    }
    // Opaque: the picture is the whole frame. A game's alpha in its window texture is not coverage (Unreal leaves its 3D scene at alpha 0 and only its UI at 1): the RGBA16Float
    // EDR drawable took it as transparency, and FINAL FANTASY RESONANCE showed its HUD over black with Auto-HDR on, while the 8-bit SDR drawable ignored it
    return float4(auto_hdr_p3(col.rgb, c.k.w), 1.0f);
}
fragment float4 fs_rcas_edr(V in [[stage_in]], texture2d<float> t [[texture(0)]], sampler s [[sampler(0)]], constant Sharp& c [[buffer(0)]]) {
    float2 u = clamp(in.uv * c.rect.zw + c.rect.xy, c.edge.xy, c.edge.zw), dx = float2(c.k.y, 0), dy = float2(0, c.k.z);
    float4 ee = t.sample(s, u);
    float3 e = ee.rgb;
    float3 b = t.sample(s, clamp(u - dy, c.edge.xy, c.edge.zw)).rgb, h = t.sample(s, clamp(u + dy, c.edge.xy, c.edge.zw)).rgb;
    float3 d = t.sample(s, clamp(u - dx, c.edge.xy, c.edge.zw)).rgb, f = t.sample(s, clamp(u + dx, c.edge.xy, c.edge.zw)).rgb;
    float3 mn4 = min(min(b, d), min(f, h)), mx4 = max(max(b, d), max(f, h));
    float3 hitMin = min(mn4, e) / (4.0f * mx4 + 1e-5f);
    float3 hitMax = (1.0f - max(mx4, e)) / (4.0f * mn4 - 4.0f - 1e-5f);
    float3 lobe3 = max(-hitMin, hitMax);
    float lobe = max(-FSR_RCAS_LIMIT, min(max(lobe3.r, max(lobe3.g, lobe3.b)), 0.0f)) * c.k.x;
    float inv_den = 1.0f / fma(4.0f, lobe, 1.0f);
    float3 rgb = fma(lobe, b + d + f + h, e) * inv_den;
    return float4(auto_hdr_p3(rgb, c.k.w), 1.0f);   // opaque, as fs_edr
}

// ---- Neural Auto-HDR (DM_AUTO_HDR=2 / neural, nvn_autohdr.inc) ----
// Multi-scale 240x135 (with 60x34 wide optical-bloom vs 2D-UI/portrait context) micro-CNN
// (AutoHdrGainNet: 6->16 3x3 + SiLU -> 16->16 3x3 d=2 + SiLU -> 16->2 1x1) with inline Metal 4.1
// MPPTensorOpsConvolution2d (DM_AUTOHDR_MPP=1) and Core AI .mtlpackage fallback (DM_AUTOHDR_MPP=0),
// cascaded SRAM plateau-coherence smoothing + scene-cut-aware temporal IIR, and 4-tap y_max-guided
// bilateral EDR lookup with quadratic highlight shoulder in fs_edr_neural / fs_rcas_edr_neural.
struct AutoHdrParams {
    float4 crop;       // (cx/tw, cy/th, cw/tw, ch/th)
    float4 clamp_uv;   // (min_u, min_v, max_u, max_v)
    uint gw, gh;       // gain grid dimensions (e.g. 240x135)
    uint ml_stride;    // 128B-aligned FP16 row stride ((gw + 63) & ~63) for Core AI MTLTensor
    uint flags;        // bit 0: force_cut, bit 1: has_prev_stat
};
struct AutoHdrStatMut {
    atomic_uint sum_luma_q10;
    atomic_uint hi_pixels;
    atomic_uint total_cnt;
    atomic_uint max_gain_q10;
    atomic_uint sum_hi_q10;
    uint cut;
    uint pad0;
    uint pad1;
};
struct AutoHdrStatRo {
    uint sum_luma_q10;
    uint hi_pixels;
    uint total_cnt;
    uint max_gain_q10;
    uint sum_hi_q10;
    uint cut;
    uint pad0;
    uint pad1;
};

static inline float3 ah_srgb_to_p3_exp(float3 rgb) {
    float3 lin = srgb_to_linear_poly(rgb);
    return max(mix(rec709_to_p3(lin), lin, 0.20f), 0.0f);
}
static inline float ah_p3_luma(float3 p3) {
    return dot(p3, float3(0.2289746f, 0.6917385f, 0.0792869f));
}
static inline void ah_scene_key_and_cut(
    uint cur_sum_q10, uint cur_hi, uint cur_tot,
    device const AutoHdrStatRo *prev_stat, uint flags,
    thread float &scene_key, thread bool &is_cut) {
    float cur_cnt = max(float(cur_tot), 1.0f);
    scene_key = saturate(float(cur_sum_q10) / (cur_cnt * 1024.0f));
    bool cut = ((flags & 1u) != 0u) || ((flags & 2u) == 0u) || (prev_stat->total_cnt == 0u);
    if (!cut) {
        float prev_cnt = max(float(prev_stat->total_cnt), 1.0f);
        float prev_key = saturate(float(prev_stat->sum_luma_q10) / (prev_cnt * 1024.0f));
        float cur_hf = float(cur_hi) / cur_cnt;
        float prev_hf = float(prev_stat->hi_pixels) / prev_cnt;
        if (abs(scene_key - prev_key) > 0.14f || abs(cur_hf - prev_hf) > 0.18f) cut = true;
    }
    is_cut = cut;
}

kernel void autohdr_downsample(
    texture2d<float, access::sample> src [[texture(0)]],
    texture2d<half, access::write> feat0 [[texture(1)]],
    texture2d<half, access::write> box_tex [[texture(2)]],
    sampler samp [[sampler(0)]],
    device AutoHdrStatMut *stat [[buffer(0)]],
    constant AutoHdrParams &p [[buffer(1)]],
    uint2 gid [[thread_position_in_grid]],
    uint2 tg [[threadgroup_position_in_grid]],
    uint2 tid [[thread_position_in_threadgroup]],
    uint2 nt [[threads_per_threadgroup]],
    uint li [[thread_index_in_threadgroup]],
    uint si [[simdgroup_index_in_threadgroup]],
    uint sl [[thread_index_in_simdgroup]],
    uint nsg [[simdgroups_per_threadgroup]]) {
    // flags bit 2 (4u): src is already linear (hardware _sRGB texture view bound); bit 3 (8u): fuse 4x4 coarse box write
    bool src_is_linear = (p.flags & 4u) != 0u;
    bool fuse_box = (p.flags & 8u) != 0u && nt.x == 16u && nt.y == 16u;
    uint luma_q10 = 0u;
    uint hi_flag = 0u;
    uint hi_q10 = 0u;
    uint valid_u = 0u;
    half4 f_out = half4(0.0h);
    if (gid.x < p.gw && gid.y < p.gh) {
        float du = 1.0f / float(p.gw);
        float dv = 1.0f / float(p.gh);
        float u0 = float(gid.x) * du;
        float v0 = float(gid.y) * dv;
        float y_sum = 0.0f;
        float y_max = 0.0f;
        float y_min = 1.0f;
        float chr_num = 0.0f;
        float chr_den = 0.0f;
        // 2x2 bilinear grid covering the cell (4 samples vs 16; skips software sRGB polynomial when _sRGB view is bound)
        for (uint ty = 0u; ty < 2u; ty++) {
            float vv = v0 + (0.25f + 0.5f * float(ty)) * dv;
            for (uint tx = 0u; tx < 2u; tx++) {
                float uu = u0 + (0.25f + 0.5f * float(tx)) * du;
                float2 uv = clamp(fma(float2(uu, vv), p.crop.zw, p.crop.xy), p.clamp_uv.xy, p.clamp_uv.zw);
                float3 s_rgb = src.sample(samp, uv, level(0)).rgb;
                float3 pt = src_is_linear
                    ? max(mix(rec709_to_p3(s_rgb), s_rgb, 0.20f), 0.0f)
                    : ah_srgb_to_p3_exp(s_rgb);
                float yt = ah_p3_luma(pt);
                float ct = saturate(max(pt.r, max(pt.g, pt.b)) - min(pt.r, min(pt.g, pt.b)));
                float wt = yt + 0.04f;
                y_sum += yt;
                y_max = max(y_max, yt);
                y_min = min(y_min, yt);
                chr_num = fma(ct, wt, chr_num);
                chr_den += wt;
            }
        }
        float y_lin = y_sum * 0.25f;
        float chroma = saturate(chr_num / max(chr_den, 1e-4f));
        f_out = half4(half(y_lin), half(y_max), half(chroma), half(y_min));
        feat0.write(f_out, gid);
        float y_peak = max(y_max, fma(0.75f, chroma, y_lin));
        luma_q10 = uint(saturate(y_lin) * 1024.0f + 0.5f);
        hi_flag = (y_peak > 0.50f) ? 1u : 0u;
        hi_q10 = uint(max(y_lin - 0.50f, 0.0f) * 1024.0f + 0.5f);
        valid_u = 1u;
    }
    uint sg_luma = simd_sum(luma_q10);
    uint sg_hi = simd_sum(hi_flag);
    uint sg_hiq = simd_sum(hi_q10);
    uint sg_val = simd_sum(valid_u);
    threadgroup uint tg_luma[8];
    threadgroup uint tg_hi[8];
    threadgroup uint tg_hiq[8];
    threadgroup uint tg_val[8];
    threadgroup half4 tg_f[16][16];
    if (sl == 0u && si < 8u) {
        tg_luma[si] = sg_luma;
        tg_hi[si] = sg_hi;
        tg_hiq[si] = sg_hiq;
        tg_val[si] = sg_val;
    }
    if (fuse_box) {
        tg_f[tid.y][tid.x] = f_out;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (li == 0u) {
        uint s0 = 0u, s1 = 0u, s2 = 0u, s3 = 0u;
        for (uint k = 0u; k < nsg && k < 8u; k++) {
            s0 += tg_luma[k];
            s1 += tg_hi[k];
            s2 += tg_hiq[k];
            s3 += tg_val[k];
        }
        if (s3 > 0u) {
            atomic_fetch_add_explicit(&stat->sum_luma_q10, s0, memory_order_relaxed);
            atomic_fetch_add_explicit(&stat->hi_pixels, s1, memory_order_relaxed);
            atomic_fetch_add_explicit(&stat->sum_hi_q10, s2, memory_order_relaxed);
            atomic_fetch_add_explicit(&stat->total_cnt, s3, memory_order_relaxed);
        }
    }
    // Wave 61: fused 4x4 coarse box reduction in 16x16 TG SRAM (writes 60x34 box_tex in same dispatch)
    if (fuse_box) {
        int iw = int(p.gw), ih = int(p.gh);
        int cw = int((p.gw + 3u) >> 2u), ch = int((p.gh + 3u) >> 2u);
        int fx0 = int(tg.x) * 16, fy0 = int(tg.y) * 16;
        int max_tx = clamp(iw - 1 - fx0, 0, 15);
        int max_ty = clamp(ih - 1 - fy0, 0, 15);
        half4 feat_c = half4(0.0h);
        if (gid.x < p.gw && gid.y < p.gh) {
            int ix = int(tid.x), iy = int(tid.y);
            uint lx0 = uint(max(ix - 1, 0)), lx1 = uint(min(ix + 1, max_tx));
            uint ly0 = uint(max(iy - 1, 0)), ly1 = uint(min(iy + 1, max_ty));
            float yc = float(f_out.x);
            float y_max = float(f_out.y);
            float chr = float(f_out.z);
            float sub_rng = saturate(y_max - float(f_out.w));
            float nb_diff = max(
                max(abs(yc - float(tg_f[tid.y][lx0].x)), abs(yc - float(tg_f[tid.y][lx1].x))),
                max(abs(yc - float(tg_f[ly0][tid.x].x)), abs(yc - float(tg_f[ly1][tid.x].x))));
            float yp_max = 0.0f;
            float yp_min = 1.0f;
            for (int ky = -1; ky <= 1; ky++) {
                uint ry = uint(clamp(iy + ky, 0, max_ty));
                for (int kx = -1; kx <= 1; kx++) {
                    uint rx = uint(clamp(ix + kx, 0, max_tx));
                    half4 fn = tg_f[ry][rx];
                    yp_max = max(yp_max, float(fn.y));
                    yp_min = min(yp_min, float(fn.w));
                }
            }
            float ink_c = (yp_max > 0.55f && yp_min < 0.11f && (yp_max - yp_min) > 0.45f) ? 1.0f : 0.0f;
            float flat_c = (y_max > 0.50f && sub_rng < 0.05f && nb_diff < 0.04f) ? 1.0f : 0.0f;
            float halo_c = (yc > 0.14f && yc < 0.88f && sub_rng < 0.34f
                            && (nb_diff > 0.015f || sub_rng > 0.035f) && nb_diff < 0.26f
                            && ink_c < 0.5f) ? 1.0f : 0.0f;
            float chr_b = (y_max > 0.45f) ? chr : 0.0f;
            feat_c = half4(half(halo_c), half(ink_c), half(flat_c), half(chr_b));
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        tg_f[tid.y][tid.x] = feat_c;
        threadgroup_barrier(mem_flags::mem_threadgroup);
        if (tid.x < 4u && tid.y < 4u) {
            int cx = int(tg.x * 4u + tid.x);
            int cy = int(tg.y * 4u + tid.y);
            if (cx < cw && cy < ch) {
                float4 acc = float4(0.0f);
                float cnt = 0.0f;
                uint by0 = tid.y * 4u;
                uint bx0 = tid.x * 4u;
                for (uint dy = 0u; dy < 4u; dy++) {
                    if (cy * 4 + int(dy) >= ih) continue;
                    for (uint dx = 0u; dx < 4u; dx++) {
                        if (cx * 4 + int(dx) >= iw) continue;
                        acc += float4(tg_f[by0 + dy][bx0 + dx]);
                        cnt += 1.0f;
                    }
                }
                box_tex.write(half4(acc / max(cnt, 1.0f)), uint2(uint(cx), uint(cy)));
            }
        }
    }
}

// Wave 55 pre-pass: compute the 60x34 coarse 4x4 cell features (halo_c, ink_c, flat_c, chr_b) ONCE
// using an 18x18 threadgroup-cached feat0 tile (2.6 KB SRAM), eliminating redundant 6x6 halo reads
// across all 12 overlapping threadgroups of autohdr_coarse (~4x-7x total feat0 read cut, 36x read cut in autohdr_coarse).
kernel void autohdr_coarse_box(
    texture2d<half, access::read> feat0 [[texture(0)]],
    texture2d<half, access::write> box_tex [[texture(1)]],
    constant AutoHdrParams &p [[buffer(0)]],
    uint2 tg [[threadgroup_position_in_grid]],
    uint2 tid [[thread_position_in_threadgroup]],
    uint li [[thread_index_in_threadgroup]]) {
    int iw = int(p.gw), ih = int(p.gh);
    int cw = int((p.gw + 3u) >> 2u), ch = int((p.gh + 3u) >> 2u);
    int fx0 = int(tg.x) * 16, fy0 = int(tg.y) * 16;

    threadgroup half4 tg_f[18][18];
    for (uint idx = li; idx < 324u; idx += 256u) {
        uint ly = idx / 18u;
        uint lx = idx - ly * 18u;
        uint sx = uint(clamp(fx0 - 1 + int(lx), 0, iw - 1));
        uint sy = uint(clamp(fy0 - 1 + int(ly), 0, ih - 1));
        tg_f[ly][lx] = feat0.read(uint2(sx, sy));
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    int fx = fx0 + int(tid.x);
    int fy = fy0 + int(tid.y);
    half4 feat_c = half4(0.0h);
    if (fx < iw && fy < ih) {
        uint ry = tid.y + 1u;
        uint rx = tid.x + 1u;
        half4 fc = tg_f[ry][rx];
        float yc = float(fc.x);
        float y_max = float(fc.y);
        float chr = float(fc.z);
        float sub_rng = saturate(y_max - float(fc.w));
        float nb_diff = max(
            max(abs(yc - float(tg_f[ry][rx - 1u].x)), abs(yc - float(tg_f[ry][rx + 1u].x))),
            max(abs(yc - float(tg_f[ry - 1u][rx].x)), abs(yc - float(tg_f[ry + 1u][rx].x))));
        float yp_max = 0.0f;
        float yp_min = 1.0f;
        for (uint ky = 0u; ky < 3u; ky++) {
            for (uint kx = 0u; kx < 3u; kx++) {
                half4 fn = tg_f[tid.y + ky][tid.x + kx];
                yp_max = max(yp_max, float(fn.y));
                yp_min = min(yp_min, float(fn.w));
            }
        }
        float ink_c = (yp_max > 0.55f && yp_min < 0.11f && (yp_max - yp_min) > 0.45f) ? 1.0f : 0.0f;
        float flat_c = (y_max > 0.50f && sub_rng < 0.05f && nb_diff < 0.04f) ? 1.0f : 0.0f;
        float halo_c = (yc > 0.14f && yc < 0.88f && sub_rng < 0.34f
                        && (nb_diff > 0.015f || sub_rng > 0.035f) && nb_diff < 0.26f
                        && ink_c < 0.5f) ? 1.0f : 0.0f;
        float chr_b = (y_max > 0.45f) ? chr : 0.0f;
        feat_c = half4(half(halo_c), half(ink_c), half(flat_c), half(chr_b));
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    tg_f[tid.y][tid.x] = feat_c;
    threadgroup_barrier(mem_flags::mem_threadgroup);

    if (tid.x < 4u && tid.y < 4u) {
        int cx = int(tg.x * 4u + tid.x);
        int cy = int(tg.y * 4u + tid.y);
        if (cx < cw && cy < ch) {
            float4 acc = float4(0.0f);
            float cnt = 0.0f;
            uint by0 = tid.y * 4u;
            uint bx0 = tid.x * 4u;
            for (uint dy = 0u; dy < 4u; dy++) {
                if (cy * 4 + int(dy) >= ih) continue;
                for (uint dx = 0u; dx < 4u; dx++) {
                    if (cx * 4 + int(dx) >= iw) continue;
                    acc += float4(tg_f[by0 + dy][bx0 + dx]);
                    cnt += 1.0f;
                }
            }
            box_tex.write(half4(acc / max(cnt, 1.0f)), uint2(uint(cx), uint(cy)));
        }
    }
}

kernel void autohdr_coarse(
    texture2d<half, access::read> feat0 [[texture(0)]],
    texture2d<half, access::write> coarse [[texture(1)]],
    texture2d<half, access::read> box_tex [[texture(4)]],
    constant AutoHdrParams &p [[buffer(0)]],
    uint2 tg [[threadgroup_position_in_grid]],
    uint2 tid [[thread_position_in_threadgroup]],
    uint li [[thread_index_in_threadgroup]]) {
    int iw = int(p.gw), ih = int(p.gh);
    int cw = int((p.gw + 3u) >> 2u), ch = int((p.gh + 3u) >> 2u);
    int cx0 = int(tg.x) * 16, cy0 = int(tg.y) * 16;

    // 26x26 coarse tile (16x16 output + +-5 coarse halo = 11x11 coarse window = 352x352 px at 1080p; 5.4 KB half4 SRAM vs 10.8 KB float4)
    threadgroup half4 tg_c[26][26];
    bool use_box = (box_tex.get_width() >= uint(cw) && box_tex.get_height() >= uint(ch));

    if (use_box) {
        for (uint idx = li; idx < 676u; idx += 256u) {
            uint ly = idx / 26u;
            uint lx = idx - ly * 26u;
            int cx = cx0 - 5 + int(lx);
            int cy = cy0 - 5 + int(ly);
            if (cx >= 0 && cx < cw && cy >= 0 && cy < ch) {
                tg_c[ly][lx] = box_tex.read(uint2(uint(cx), uint(cy)));
            } else {
                tg_c[ly][lx] = half4(0.0h);
            }
        }
    } else {
        for (uint idx = li; idx < 676u; idx += 256u) {
            uint ly = idx / 26u;
            uint lx = idx - ly * 26u;
            int cx = cx0 - 5 + int(lx);
            int cy = cy0 - 5 + int(ly);
            if (cx >= 0 && cx < cw && cy >= 0 && cy < ch) {
                half4 fblk[6][6];
                int bx0 = cx * 4 - 1;
                int by0 = cy * 4 - 1;
                for (int ry = 0; ry < 6; ry++) {
                    uint sy = uint(clamp(by0 + ry, 0, ih - 1));
                    for (int rx = 0; rx < 6; rx++) {
                        uint sx = uint(clamp(bx0 + rx, 0, iw - 1));
                        fblk[ry][rx] = feat0.read(uint2(sx, sy));
                    }
                }
                float4 acc = float4(0.0f);
                float cnt = 0.0f;
                for (int dy = 0; dy < 4; dy++) {
                    int fy = cy * 4 + dy;
                    if (fy >= ih) continue;
                    for (int dx = 0; dx < 4; dx++) {
                        int fx = cx * 4 + dx;
                        if (fx >= iw) continue;
                        half4 fc = fblk[dy + 1][dx + 1];
                        float yc = float(fc.x);
                        float y_max = float(fc.y);
                        float chr = float(fc.z);
                        float sub_rng = saturate(y_max - float(fc.w));
                        float nb_diff = max(
                            max(abs(yc - float(fblk[dy + 1][dx].x)), abs(yc - float(fblk[dy + 1][dx + 2].x))),
                            max(abs(yc - float(fblk[dy][dx + 1].x)), abs(yc - float(fblk[dy + 2][dx + 1].x))));
                        float yp_max = 0.0f;
                        float yp_min = 1.0f;
                        for (int ky = 0; ky < 3; ky++) {
                            for (int kx = 0; kx < 3; kx++) {
                                half4 fn = fblk[dy + ky][dx + kx];
                                yp_max = max(yp_max, float(fn.y));
                                yp_min = min(yp_min, float(fn.w));
                            }
                        }
                        float ink_c = (yp_max > 0.55f && yp_min < 0.11f && (yp_max - yp_min) > 0.45f) ? 1.0f : 0.0f;
                        float flat_c = (y_max > 0.50f && sub_rng < 0.05f && nb_diff < 0.04f) ? 1.0f : 0.0f;
                        float halo_c = (yc > 0.14f && yc < 0.88f && sub_rng < 0.34f
                                        && (nb_diff > 0.015f || sub_rng > 0.035f) && nb_diff < 0.26f
                                        && ink_c < 0.5f) ? 1.0f : 0.0f;
                        float chr_b = (y_max > 0.45f) ? chr : 0.0f;
                        acc += float4(halo_c, ink_c, flat_c, chr_b);
                        cnt += 1.0f;
                    }
                }
                tg_c[ly][lx] = half4(acc / max(cnt, 1.0f));
            } else {
                tg_c[ly][lx] = half4(0.0h);
            }
        }
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    int ox = cx0 + int(tid.x);
    int oy = cy0 + int(tid.y);
    if (ox < cw && oy < ch) {
        float4 sum = float4(0.0f);
        float wcnt = 0.0f;
        for (int ky = -5; ky <= 5; ky++) {
            int ny = oy + ky;
            if (ny < 0 || ny >= ch) continue;
            uint ty = uint(int(tid.y) + 5 + ky);
            for (int kx = -5; kx <= 5; kx++) {
                int nx = ox + kx;
                if (nx < 0 || nx >= cw) continue;
                uint tx = uint(int(tid.x) + 5 + kx);
                sum += float4(tg_c[ty][tx]);
                wcnt += 1.0f;
            }
        }
        float4 wv = sum / max(wcnt, 1.0f);
        float w_halo = wv.x;
        float w_ink = wv.y;
        float w_flat = wv.z;
        float w_chr = wv.w;
        float bloom_relief = 0.75f * smoothstep(0.04f, 0.18f, w_halo) * (1.0f - smoothstep(0.08f, 0.18f, w_ink));
        float w_flat_eff = w_flat * (1.0f - bloom_relief);
        float em_ctx = clamp(
            2.4f * w_halo + 0.72f * w_chr - 2.0f * w_ink - 1.15f * w_flat_eff * saturate(1.0f - 1.8f * w_chr),
            -1.0f, 1.0f);
        coarse.write(half4(half(em_ctx), half(w_halo), half(w_ink), half(w_flat)), uint2(uint(ox), uint(oy)));
    }
}

#if __METAL_VERSION__ >= 400 && __has_include(<MetalPerformancePrimitives/MPPTensorOpsConvolution2d.h>)
kernel void autohdr_mpp_gain(
    texture2d<half, access::read> feat0 [[texture(0)]],
    texture2d<half, access::sample> coarse [[texture(1)]],
    texture2d<half, access::write> gain_raw [[texture(2)]],
    sampler samp [[sampler(0)]],
    device half *w_buf [[buffer(0)]],
    constant AutoHdrParams &p [[buffer(1)]],
    device AutoHdrStatMut *cur_stat [[buffer(2)]],
    uint2 tg [[threadgroup_position_in_grid]],
    uint li [[thread_index_in_threadgroup]]) {
    int iw = int(p.gw), ih = int(p.gh);
    int tx0 = int(tg.x) * 8, ty0 = int(tg.y) * 8;

    uint cur_sum_q10 = atomic_load_explicit(&cur_stat->sum_luma_q10, memory_order_relaxed);
    uint cur_tot = atomic_load_explicit(&cur_stat->total_cnt, memory_order_relaxed);
    float scene_key = saturate(float(cur_sum_q10) / (max(float(cur_tot), 1.0f) * 1024.0f));
    float2 inv_cgrid = float2(1.0f / float(((p.gw + 3u) >> 2u) * 4u),
                              1.0f / float(((p.gh + 3u) >> 2u) * 4u));

    // Threadgroup SRAM (~17.8 KB; padded for 8-row MPPTensorOpsConvolution2d tile loads
    // so execution_simdgroups<4> never overreads past h1_tg / in_tg into adjacent SRAM).
    threadgroup half4 tg_feat[16][16];
    threadgroup half in_tg[18 * 16 * 6];
    threadgroup half h1_tg[16 * 16 * 16];
    threadgroup half h2_tg[12 * 16 * 16];
    threadgroup half tg_c1b[16];
    threadgroup half tg_head_w[50];

    // 1. Load 16x16 feature tile [tx0-4..tx0+11] x [ty0-4..ty0+11] + c1.bias (16) + c2.bias/c3.{weight,bias} (50)
    for (uint idx = li; idx < 256u; idx += 128u) {
        uint ly = idx >> 4u;
        uint lx = idx & 15u;
        uint sx = uint(clamp(tx0 - 4 + int(lx), 0, iw - 1));
        uint sy = uint(clamp(ty0 - 4 + int(ly), 0, ih - 1));
        tg_feat[ly][lx] = feat0.read(uint2(sx, sy));
    }
    if (li < 50u) {
        tg_head_w[li] = w_buf[3184u + li];
    } else if (li >= 64u && li < 80u) {
        tg_c1b[li - 64u] = w_buf[864u + (li - 64u)];
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    // 2. Pack exact 6-channel NHWC input [14x16x6] with zero-padding outside [0, gw) x [0, gh)
    half scene_key_h = half(scene_key);
    for (uint idx = li; idx < 18u * 16u; idx += 128u) {
        uint ly = idx >> 4u;
        uint lx = idx & 15u;
        int gx = tx0 - 3 + int(lx);
        int gy = ty0 - 3 + int(ly);
        uint base = idx * 6u;
        if (lx < 14u && ly < 14u && gx >= 0 && gx < iw && gy >= 0 && gy < ih) {
            half4 f = tg_feat[ly + 1u][lx + 1u];
            float2 cuv = float2(float(gx) + 0.5f, float(gy) + 0.5f) * inv_cgrid;
            half em_ctx = coarse.sample(samp, cuv, level(0)).x;
            in_tg[base + 0u] = f.x;
            in_tg[base + 1u] = f.y;
            in_tg[base + 2u] = f.z;
            in_tg[base + 3u] = saturate(f.y - f.w);
            in_tg[base + 4u] = em_ctx;
            in_tg[base + 5u] = scene_key_h;
        } else {
            in_tg[base + 0u] = 0.0h;
            in_tg[base + 1u] = 0.0h;
            in_tg[base + 2u] = 0.0h;
            in_tg[base + 3u] = 0.0h;
            in_tg[base + 4u] = 0.0h;
            in_tg[base + 5u] = 0.0h;
        }
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    // 3. MPP Layer 1: Conv2d 6->16, 3x3, dilation=1, [14x16x6] -> [12x16x16]
    auto t_in = tensor<threadgroup half, dextents<int, 4>, tensor_inline>(
        in_tg, dextents<int, 4>(6, 16, 14, 1));
    auto t_w1 = tensor<device half, dextents<int, 4>, tensor_inline>(
        w_buf, dextents<int, 4>(16, 6, 3, 3));
    auto t_h1 = tensor<threadgroup half, dextents<int, 4>, tensor_inline>(
        h1_tg, dextents<int, 4>(16, 16, 12, 1));
    constexpr auto desc1 = mpp::tensor_ops::convolution2d_descriptor(
        int4(16, 16, 12, 1),
        int4(6, 16, 14, 1),
        int2(3, 3),
        mpp::tensor_ops::convolution2d_activation_layout::nhwc,
        mpp::tensor_ops::convolution2d_weights_layout::hwio,
        int2(1, 1),
        int2(1, 1),
        1,
        true,
        mpp::tensor_ops::convolution2d_descriptor::mode::multiply);
    mpp::tensor_ops::convolution2d<desc1, execution_simdgroups<4>> op1;
    op1.set_offsets(int2(1, 1));
    op1.run(t_in, t_w1, t_h1);
    threadgroup_barrier(mem_flags::mem_threadgroup);

    // Add c1.bias + SiLU and zero out-of-image pixels [tx0-2..tx0+9] x [ty0-2..ty0+9] (and cols 12..15, guard rows 12..15)
    for (uint idx = li; idx < 16u * 16u * 16u; idx += 128u) {
        uint p_idx = idx >> 4u;
        uint ch = idx & 15u;
        uint ly = p_idx >> 4u;
        uint lx = p_idx & 15u;
        int gx = tx0 - 2 + int(lx);
        int gy = ty0 - 2 + int(ly);
        if (lx < 12u && ly < 12u && gx >= 0 && gx < iw && gy >= 0 && gy < ih) {
            float v = float(h1_tg[idx]) + float(tg_c1b[ch]);
            h1_tg[idx] = half(v / (1.0f + fast::exp(-v)));
        } else {
            h1_tg[idx] = 0.0h;
        }
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    // 4. MPP Layer 2: Conv2d 16->16, 3x3, dilation=2, [12x16x16] -> [8x8x16]
    auto t_w2 = tensor<device half, dextents<int, 4>, tensor_inline>(
        w_buf + 880u, dextents<int, 4>(16, 16, 3, 3));
    auto t_h2 = tensor<threadgroup half, dextents<int, 4>, tensor_inline>(
        h2_tg, dextents<int, 4>(16, 8, 8, 1));
    constexpr auto desc2 = mpp::tensor_ops::convolution2d_descriptor(
        int4(16, 8, 8, 1),
        int4(16, 16, 12, 1),
        int2(3, 3),
        mpp::tensor_ops::convolution2d_activation_layout::nhwc,
        mpp::tensor_ops::convolution2d_weights_layout::hwio,
        int2(1, 1),
        int2(2, 2),
        1,
        true,
        mpp::tensor_ops::convolution2d_descriptor::mode::multiply);
    mpp::tensor_ops::convolution2d<desc2, execution_simdgroups<4>> op2;
    op2.set_offsets(int2(2, 2));
    op2.run(t_h1, t_w2, t_h2);
    threadgroup_barrier(mem_flags::mem_threadgroup);

    // 5. Fused c2.bias + SiLU (fast::exp) + c3 (16->2 1x1) parallelized across all 128 lanes
    // Adjacent lanes (2*pix, 2*pix+1) split the 16 channels 8+8 and reduce via simd_shuffle_xor(1u).
    const uint pix = li >> 1u;
    const uint lane_half = li & 1u;
    const uint lx = pix & 7u;
    const uint ly = pix >> 3u;
    const int gx = tx0 + int(lx);
    const int gy = ty0 + int(ly);
    const bool in_bounds = (gx < iw && gy < ih);
    float acc0 = 0.0f;
    float acc1 = 0.0f;
    if (in_bounds) {
        const uint c_off = lane_half * 8u;
        const uint h_base = pix * 16u + c_off;
        for (uint k = 0u; k < 8u; k++) {
            uint ch = c_off + k;
            float v = float(h2_tg[h_base + k]) + float(tg_head_w[ch]);
            float act = v / (1.0f + fast::exp(-v));
            acc0 = fma(act, float(tg_head_w[16u + ch]), acc0);
            acc1 = fma(act, float(tg_head_w[32u + ch]), acc1);
        }
    }
    acc0 += simd_shuffle_xor(acc0, 1u);
    acc1 += simd_shuffle_xor(acc1, 1u);
    if (lane_half == 0u && in_bounds) {
        acc0 += float(tg_head_w[48u]);
        acc1 += float(tg_head_w[49u]);
        float g_mag = 1.0f / (1.0f + fast::exp(-clamp(acc0, -8.0f, 8.0f)));
        float em_p = 1.0f / (1.0f + fast::exp(-clamp(acc1, -8.0f, 8.0f)));
        half4 fc = tg_feat[ly + 4u][lx + 4u];
        float y_peak = max(float(fc.y), fma(0.75f, float(fc.z), float(fc.x)));
        float floor_gate = saturate((y_peak - 0.35f) * 3.0f);
        uint in_base = ((ly + 3u) * 16u + (lx + 3u)) * 6u;
        float ctx_gate = saturate(fma(float(in_tg[in_base + 4u]), 5.0f, 1.25f));
        half g_raw = half(saturate(g_mag * em_p * floor_gate * ctx_gate));
        gain_raw.write(half4(g_raw, fc.y, 0.0h, 0.0h), uint2(uint(gx), uint(gy)));
    }
}
#endif

kernel void autohdr_ml_pack(
    texture2d<half, access::read> feat0 [[texture(0)]],
    texture2d<half, access::sample> coarse [[texture(1)]],
    sampler samp [[sampler(0)]],
    device half *ml_in [[buffer(0)]],
    constant AutoHdrParams &p [[buffer(1)]],
    device const AutoHdrStatRo *cur_stat [[buffer(2)]],
    uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= p.gw || gid.y >= p.gh) return;
    half4 f = feat0.read(gid);
    float2 inv_cgrid = float2(1.0f / float(((p.gw + 3u) >> 2u) * 4u),
                              1.0f / float(((p.gh + 3u) >> 2u) * 4u));
    float2 cuv = float2(float(gid.x) + 0.5f, float(gid.y) + 0.5f) * inv_cgrid;
    half em_ctx = coarse.sample(samp, cuv, level(0)).x;
    float cur_cnt = max(float(cur_stat->total_cnt), 1.0f);
    half scene_key_h = half(saturate(float(cur_stat->sum_luma_q10) / (cur_cnt * 1024.0f)));
    uint plane = p.ml_stride * p.gh;
    uint off = gid.y * p.ml_stride + gid.x;
    ml_in[0u * plane + off] = f.x;
    ml_in[1u * plane + off] = f.y;
    ml_in[2u * plane + off] = f.z;
    ml_in[3u * plane + off] = saturate(f.y - f.w);
    ml_in[4u * plane + off] = em_ctx;
    ml_in[5u * plane + off] = scene_key_h;
}

kernel void autohdr_ml_apply(
    texture2d<half, access::read> feat0 [[texture(0)]],
    texture2d<half, access::write> gain_raw [[texture(1)]],
    texture2d<half, access::sample> coarse [[texture(2)]],
    sampler samp [[sampler(0)]],
    device const half *ml_out [[buffer(0)]],
    constant AutoHdrParams &p [[buffer(1)]],
    uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= p.gw || gid.y >= p.gh) return;
    uint plane = p.ml_stride * p.gh;
    uint off = gid.y * p.ml_stride + gid.x;
    float logit0 = float(ml_out[0u * plane + off]);
    float logit1 = float(ml_out[1u * plane + off]);
    float g_mag = 1.0f / (1.0f + exp(-clamp(logit0, -8.0f, 8.0f)));
    float em_p = 1.0f / (1.0f + exp(-clamp(logit1, -8.0f, 8.0f)));
    half4 fc = feat0.read(gid);
    float y_peak = max(float(fc.y), fma(0.75f, float(fc.z), float(fc.x)));
    float floor_gate = saturate((y_peak - 0.35f) * 3.0f);
    float2 inv_cgrid = float2(1.0f / float(((p.gw + 3u) >> 2u) * 4u),
                              1.0f / float(((p.gh + 3u) >> 2u) * 4u));
    float2 cuv = float2(float(gid.x) + 0.5f, float(gid.y) + 0.5f) * inv_cgrid;
    float ctx_gate = saturate(fma(float(coarse.sample(samp, cuv, level(0)).x), 5.0f, 1.25f));
    half g_raw = half(saturate(g_mag * em_p * floor_gate * ctx_gate));
    gain_raw.write(half4(g_raw, fc.y, 0.0h, 0.0h), gid);
}

kernel void autohdr_gain_smooth(
    texture2d<half, access::read> feat0 [[texture(0)]],
    texture2d<half, access::read> gain_raw [[texture(1)]],
    texture2d<half, access::read> gain_prev [[texture(2)]],
    texture2d<half, access::write> gain_cur [[texture(3)]],
    constant AutoHdrParams &p [[buffer(0)]],
    device AutoHdrStatMut *cur_stat [[buffer(1)]],
    device const AutoHdrStatRo *prev_stat [[buffer(2)]],
    uint2 tg [[threadgroup_position_in_grid]],
    uint2 tid [[thread_position_in_threadgroup]],
    uint2 nt [[threads_per_threadgroup]],
    uint li [[thread_index_in_threadgroup]],
    uint sl [[thread_index_in_simdgroup]]) {
    int iw = int(p.gw), ih = int(p.gh);
    int tx0 = int(tg.x) * int(nt.x), ty0 = int(tg.y) * int(nt.y);

    uint cur_sum_q10 = atomic_load_explicit(&cur_stat->sum_luma_q10, memory_order_relaxed);
    uint cur_hi = atomic_load_explicit(&cur_stat->hi_pixels, memory_order_relaxed);
    uint cur_tot = atomic_load_explicit(&cur_stat->total_cnt, memory_order_relaxed);
    float scene_key = 0.0f;
    bool is_cut = true;
    ah_scene_key_and_cut(cur_sum_q10, cur_hi, cur_tot, prev_stat, p.flags, scene_key, is_cut);
    if (li == 0u && tg.x == 0u && tg.y == 0u) {
        cur_stat->cut = is_cut ? 1u : 0u;
    }

    // Wave 61: 20x20 half4 threadgroup SRAM tile cache (3.2 KiB per 16x16 TG: feat0.yz, gain_raw, gain_prev)
    // Eliminates ~92% of 50 texture reads/thread with fast rational 1 / (1 + d2) bilateral weights.
    threadgroup half4 tg_tile[20][20];
    uint my_gain_q10 = 1024u;
    int gx = tx0 + int(tid.x);
    int gy = ty0 + int(tid.y);

    if (nt.x == 16u && nt.y == 16u) {
        for (uint idx = li; idx < 400u; idx += 256u) {
            uint ly = idx / 20u;
            uint lx = idx - ly * 20u;
            uint sx = uint(clamp(tx0 - 2 + int(lx), 0, iw - 1));
            uint sy = uint(clamp(ty0 - 2 + int(ly), 0, ih - 1));
            uint2 sp = uint2(sx, sy);
            half4 f = feat0.read(sp);
            half gr = gain_raw.read(sp).r;
            half gp_v = (!is_cut && lx >= 2u && lx < 18u && ly >= 2u && ly < 18u) ? gain_prev.read(sp).r : 0.0h;
            tg_tile[ly][lx] = half4(f.y, f.z, gr, gp_v);
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);

        if (gx < iw && gy < ih) {
            uint lx = tid.x + 2u;
            uint ly = tid.y + 2u;
            half4 sc = tg_tile[ly][lx];
            half yc = sc.x;
            half cc = sc.y;
            float num = 0.0f;
            float den = 0.0f;
            for (int ky = -2; ky <= 2; ky++) {
                uint ny = uint(int(ly) + ky);
                for (int kx = -2; kx <= 2; kx++) {
                    half4 sn = tg_tile[ny][uint(int(lx) + kx)];
                    float gn = float(sn.z);
                    half d1 = fma(abs(sn.x - yc), 11.0h, abs(sn.y - cc) * 12.0h);
                    half d2 = fma(d1, d1 * 1.5h, d1);
                    half w_sim = 1.0h / (1.0h + d2);
                    float k_pull = 3.0f * (1.0f - smoothstep(0.76f, 0.88f, float(yc)));
                    float w = float(w_sim) * fma(k_pull, saturate(1.0f - gn), 1.0f);
                    num = fma(w, gn, num);
                    den += w;
                }
            }
            half g_sm = half(saturate(num / max(den, 1e-4f)));
            half g_prev = is_cut ? g_sm : sc.w;
            half g_t = is_cut ? g_sm : mix(g_prev, g_sm, 0.22h);
            gain_cur.write(half4(g_t, yc, 0.0h, 0.0h), uint2(uint(gx), uint(gy)));
            my_gain_q10 = uint(fma(2.0f, float(g_t), 1.0f) * 1024.0f + 0.5f);
        }
    } else if (gx < iw && gy < ih) {
        // Non-16x16 fallback path (0 extra SRAM) with FP16 exp2 bilateral weights
        uint2 gp = uint2(uint(gx), uint(gy));
        half4 fc = feat0.read(gp);
        half yc = fc.y;
        half cc = fc.z;
        float k_pull = 3.0f * (1.0f - smoothstep(0.76f, 0.88f, float(yc)));
        // Center tap (ky == 0, kx == 0): w_sim == 1.0h, reuse already-fetched fc
        float g0 = float(gain_raw.read(gp).r);
        float w0 = fma(k_pull, saturate(1.0f - g0), 1.0f);
        float num = w0 * g0;
        float den = w0;
        // Horizontal taps on center row (ky == 0, kx != 0)
        for (int kx = -2; kx <= 2; kx++) {
            if (kx == 0) continue;
            uint sx = uint(clamp(gx + kx, 0, iw - 1));
            half4 fn = feat0.read(uint2(sx, gp.y));
            float gn = float(gain_raw.read(uint2(sx, gp.y)).r);
            half w_sim = exp2(half(-fma(abs(fn.y - yc), 15.867h, abs(fn.z - cc) * 17.3125h)));
            float w = float(w_sim) * fma(k_pull, saturate(1.0f - gn), 1.0f);
            num = fma(w, gn, num);
            den += w;
        }
        // Remaining 4 rows (ky != 0)
        for (int ky = -2; ky <= 2; ky++) {
            if (ky == 0) continue;
            uint sy = uint(clamp(gy + ky, 0, ih - 1));
            for (int kx = -2; kx <= 2; kx++) {
                uint sx = uint(clamp(gx + kx, 0, iw - 1));
                half4 fn = feat0.read(uint2(sx, sy));
                float gn = float(gain_raw.read(uint2(sx, sy)).r);
                half w_sim = exp2(half(-fma(abs(fn.y - yc), 15.867h, abs(fn.z - cc) * 17.3125h)));
                float w = float(w_sim) * fma(k_pull, saturate(1.0f - gn), 1.0f);
                num = fma(w, gn, num);
                den += w;
            }
        }
        half g_sm = half(saturate(num / max(den, 1e-4f)));
        half g_prev = is_cut ? g_sm : gain_prev.read(gp).r;
        half g_t = is_cut ? g_sm : mix(g_prev, g_sm, 0.22h);
        gain_cur.write(half4(g_t, yc, 0.0h, 0.0h), gp);
        my_gain_q10 = uint(fma(2.0f, float(g_t), 1.0f) * 1024.0f + 0.5f);
    }
    uint sg_max = simd_max(my_gain_q10);
    if (sl == 0u) {
        atomic_fetch_max_explicit(&cur_stat->max_gain_q10, sg_max, memory_order_relaxed);
    }
}

static float3 auto_hdr_neural_p3(float3 rgb, float2 screen_uv, float rect_h, float mode_hr, texture2d<half> gain_tex) {
    if (mode_hr < 0.0f) return auto_hdr_p3(rgb, mode_hr);
    float w_neural = 1.0f;
    float hr_val = mode_hr;
    if (mode_hr >= 16.0f) {
        float q = floor(mode_hr * (1.0f / 16.0f));
        hr_val = mode_hr - 16.0f * q;
        w_neural = saturate(q * (1.0f / 4096.0f));
    }
    float3 p3 = ah_srgb_to_p3_exp(rgb);
    float peak = clamp(hr_val, 1.0f, 3.5f);
    float y_cur = ah_p3_luma(p3);
    float max_c = max(p3.r, max(p3.g, p3.b));
    float y_eff = max(y_cur, 0.72f * max_c);
    float t_sh = saturate(fma(y_eff, 1.0f / 0.44f, -0.52f / 0.44f));
    if (t_sh <= 0.0f) return p3;
    if (peak <= 1.0f) return edr_soft_clip(p3, 1.0f);
    float2 g_sz = float2(gain_tex.get_width(), gain_tex.get_height());
    float2 half_texel = 0.5f / g_sz;
    float2 g_uv = clamp(float2(screen_uv.x, rect_h < 0.0f ? (1.0f - screen_uv.y) : screen_uv.y),
                        half_texel, 1.0f - half_texel);
    constexpr sampler s_clamp(coord::normalized, address::clamp_to_edge, filter::nearest);
    half4 g_val = gain_tex.gather(s_clamp, g_uv, int2(0), component::x);
    half4 g_ref = gain_tex.gather(s_clamp, g_uv, int2(0), component::y);
    // Metal texture2d::gather returns x=(0,1), y=(1,1), z=(1,0), w=(0,0) relative to floor(g_uv * g_sz - 0.5f).
    half2 f = half2(fract(max(g_uv * g_sz - 0.5f, 0.0f)));
    half4 ws = half4((1.0h - f.x) * f.y, f.x * f.y, f.x * (1.0h - f.y), (1.0h - f.x) * (1.0h - f.y));
    half4 wr = exp2(-abs(half(y_cur) - g_ref) * 16.0h);
    half4 w = ws * wr;
    half g_norm = saturate(dot(w, g_val) / max(w.x + w.y + w.z + w.w, 1e-4h));
    float px_gate = t_sh * t_sh;
    float boost = fma(peak - 1.0f, float(g_norm) * px_gate, 1.0f);
    float3 neural_out = edr_soft_clip(p3 * boost, peak);
    return (w_neural < 0.9995f) ? mix(auto_hdr_p3(rgb, hr_val), neural_out, w_neural) : neural_out;
}

fragment float4 fs_edr_neural(V in [[stage_in]], texture2d<float> t [[texture(0)]], texture2d<half> gain_tex [[texture(1)]], sampler s [[sampler(0)]], constant Sharp& c [[buffer(0)]]) {
    float2 uv = in.uv * c.rect.zw + c.rect.xy;
    float2 size = float2(t.get_width(), t.get_height());
    float2 step = abs(float2(dfdx(uv.x), dfdy(uv.y))) * size;
    float4 col;
    if (step.x < 1.001f && step.y < 1.001f) {
        col = t.sample(s, clamp(uv, c.edge.xy, c.edge.zw));
    } else {
        float2 inv_size = 1.0f / size, p = uv * size;
        float2 lo = min(c.edge.xy, c.edge.zw) * size, hi = max(c.edge.xy, c.edge.zw) * size;
        float3 px, wx, py, wy;
        minify_axis(step.x, p.x, lo.x, hi.x, inv_size.x, px, wx);
        minify_axis(step.y, p.y, lo.y, hi.y, inv_size.y, py, wy);
        col = wy.x * sample_row(t, s, px, wx, py.x);
        if (wy.y > 0.0f) col += wy.y * sample_row(t, s, px, wx, py.y);
        if (wy.z > 0.0f) col += wy.z * sample_row(t, s, px, wx, py.z);
    }
    return float4(auto_hdr_neural_p3(col.rgb, in.uv, c.rect.w, c.k.w, gain_tex), 1.0f);
}

fragment float4 fs_rcas_edr_neural(V in [[stage_in]], texture2d<float> t [[texture(0)]], texture2d<half> gain_tex [[texture(1)]], sampler s [[sampler(0)]], constant Sharp& c [[buffer(0)]]) {
    float2 u = clamp(in.uv * c.rect.zw + c.rect.xy, c.edge.xy, c.edge.zw), dx = float2(c.k.y, 0.0f), dy = float2(0.0f, c.k.z);
    float4 ee = t.sample(s, u);
    float3 e = ee.rgb;
    float3 b = t.sample(s, clamp(u - dy, c.edge.xy, c.edge.zw)).rgb, h = t.sample(s, clamp(u + dy, c.edge.xy, c.edge.zw)).rgb;
    float3 d = t.sample(s, clamp(u - dx, c.edge.xy, c.edge.zw)).rgb, f = t.sample(s, clamp(u + dx, c.edge.xy, c.edge.zw)).rgb;
    float3 mn4 = min(min(b, d), min(f, h)), mx4 = max(max(b, d), max(f, h));
    float3 hitMin = min(mn4, e) / (4.0f * mx4 + 1e-5f);
    float3 hitMax = (1.0f - max(mx4, e)) / (4.0f * mn4 - 4.0f - 1e-5f);
    float3 lobe3 = max(-hitMin, hitMax);
    float lobe = max(-FSR_RCAS_LIMIT, min(max(lobe3.r, max(lobe3.g, lobe3.b)), 0.0f)) * c.k.x;
    float rcas_inv = 1.0f / fma(4.0f, lobe, 1.0f);
    float3 rgb = fma(lobe, (b + d) + (f + h), e) * rcas_inv;
    return float4(auto_hdr_neural_p3(rgb, in.uv, c.rect.w, c.k.w, gain_tex), 1.0f);
}

// Exact CIE 1931 BT.2020 (D65) -> Rec.709 / sRGB (D65) conversion matrix (rows sum to 1.0f, D65 invariant).
static float3 bt2020_to_rec709(float3 c) {
    return float3(
         1.6604910f * c.r - 0.5876411f * c.g - 0.0728499f * c.b,
        -0.1245505f * c.r + 1.1328999f * c.g - 0.0083494f * c.b,
        -0.0181508f * c.r - 0.1005789f * c.g + 1.1187297f * c.b
    );
}

// Switch 2 native HDR10 (PQ ST.2084 + BT.2020 when mode >= 0.0f) or linear scRGB (mode < 0.0f) -> SDR sRGB.
static float3 hdr_to_sdr(float3 rgb, float mode) {
    float3 lin = mode >= 0.0f ? bt2020_to_rec709(pq_to_edr(rgb)) : rgb;
    lin = saturate(edr_soft_clip(max(lin, 0.0f), 1.0f));
    float3 lo = lin * 12.92f;
    float3 hi = fma(1.055f, exp2(log2(max(lin, 1e-6f)) * (1.0f / 2.4f)), -0.055f);
    return select(hi, lo, lin <= 0.0031308f);
}

fragment float4 fs_hdr_to_sdr(V i [[stage_in]], texture2d<float> t [[texture(0)]], sampler s [[sampler(0)]], constant Sharp& c [[buffer(0)]]) {
    float2 uv = i.uv * c.rect.zw + c.rect.xy;
    float2 size = float2(t.get_width(), t.get_height());
    float2 step = abs(float2(dfdx(uv.x), dfdy(uv.y))) * size;
    float4 col;
    if (step.x < 1.001f && step.y < 1.001f) {
        col = t.sample(s, clamp(uv, c.edge.xy, c.edge.zw));
    } else {
        float2 inv_size = 1.0f / size, p = uv * size;
        float2 lo = min(c.edge.xy, c.edge.zw) * size, hi = max(c.edge.xy, c.edge.zw) * size;
        float3 px, wx, py, wy;
        minify_axis(step.x, p.x, lo.x, hi.x, inv_size.x, px, wx);
        minify_axis(step.y, p.y, lo.y, hi.y, inv_size.y, py, wy);
        col = wy.x * sample_row(t, s, px, wx, py.x);
        if (wy.y > 0.0f) col += wy.y * sample_row(t, s, px, wx, py.y);
        if (wy.z > 0.0f) col += wy.z * sample_row(t, s, px, wx, py.z);
    }
    return float4(hdr_to_sdr(col.rgb, c.k.w), 1.0f);
}

fragment float4 fs_rcas_hdr_to_sdr(V i [[stage_in]], texture2d<float> t [[texture(0)]], sampler s [[sampler(0)]], constant Sharp& c [[buffer(0)]]) {
    float2 u = clamp(i.uv * c.rect.zw + c.rect.xy, c.edge.xy, c.edge.zw), dx = float2(c.k.y, 0.0f), dy = float2(0.0f, c.k.z);
    float4 ee = t.sample(s, u);
    float3 e = ee.rgb;
    float3 b = t.sample(s, clamp(u - dy, c.edge.xy, c.edge.zw)).rgb, h = t.sample(s, clamp(u + dy, c.edge.xy, c.edge.zw)).rgb;
    float3 d = t.sample(s, clamp(u - dx, c.edge.xy, c.edge.zw)).rgb, f = t.sample(s, clamp(u + dx, c.edge.xy, c.edge.zw)).rgb;
    float3 mn4 = min(min(b, d), min(f, h)), mx4 = max(max(b, d), max(f, h));
    float3 hitMin = min(mn4, e) / (4.0f * mx4 + 1e-5f);
    float3 hitMax = (1.0f - max(mx4, e)) / (4.0f * mn4 - 4.0f - 1e-5f);
    float3 lobe3 = max(-hitMin, hitMax);
    float lobe = max(-FSR_RCAS_LIMIT, min(max(lobe3.r, max(lobe3.g, lobe3.b)), 0.0f)) * c.k.x;
    float rcas_inv = 1.0f / fma(4.0f, lobe, 1.0f);
    float3 rgb = fma(lobe, (b + d) + (f + h), e) * rcas_inv;
    return float4(hdr_to_sdr(rgb, c.k.w), 1.0f);
}

// ---- FrameGen Drawable-Resolution Separable HUD Composition (Wave A2) ----
// When scale_in downsamples HUD-free scene_col to a fixed 1080p MetalFX canvas, composite crisp full-res HUD
// (extracted from full-res F_n vs full-res S_n) onto the interpolated 3D scene midpoint at native drawable resolution.
static inline float4 sample_present_crop(texture2d<float> t, sampler s, float2 in_uv, float4 rect, float4 edge) {
    float2 uv = in_uv * rect.zw + rect.xy;
    float2 size = float2(t.get_width(), t.get_height());
    float2 step = abs(float2(dfdx(uv.x), dfdy(uv.y))) * size;
    if (step.x < 1.001f && step.y < 1.001f) return t.sample(s, clamp(uv, edge.xy, edge.zw));
    float2 inv_size = 1.0f / size, p = uv * size;
    float2 lo = min(edge.xy, edge.zw) * size, hi = max(edge.xy, edge.zw) * size;
    float3 px, wx, py, wy;
    minify_axis(step.x, p.x, lo.x, hi.x, inv_size.x, px, wx);
    minify_axis(step.y, p.y, lo.y, hi.y, inv_size.y, py, wy);
    float4 sum = wy.x * sample_row(t, s, px, wx, py.x);
    if (wy.y > 0.0f) sum += wy.y * sample_row(t, s, px, wx, py.y);
    if (wy.z > 0.0f) sum += wy.z * sample_row(t, s, px, wx, py.z);
    return sum;
}

static inline float4 sample_present_rcas(texture2d<float> t, sampler s, float2 in_uv, constant Sharp& c) {
    float2 u = clamp(in_uv * c.rect.zw + c.rect.xy, c.edge.xy, c.edge.zw);
    float2 dx = float2(c.k.y, 0.0f), dy = float2(0.0f, c.k.z);
    float4 ee = t.sample(s, u);
    float3 e = ee.rgb;
    float3 b = t.sample(s, clamp(u - dy, c.edge.xy, c.edge.zw)).rgb;
    float3 h = t.sample(s, clamp(u + dy, c.edge.xy, c.edge.zw)).rgb;
    float3 d = t.sample(s, clamp(u - dx, c.edge.xy, c.edge.zw)).rgb;
    float3 f = t.sample(s, clamp(u + dx, c.edge.xy, c.edge.zw)).rgb;
    float3 mn4 = min(min(b, d), min(f, h)), mx4 = max(max(b, d), max(f, h));
    float3 hitMin = min(mn4, e) / (4.0f * mx4 + 1e-5f);
    float3 hitMax = (1.0f - max(mx4, e)) / (4.0f * mn4 - 4.0f - 1e-5f);
    float3 lobe3 = max(-hitMin, hitMax);
    float lobe = max(-FSR_RCAS_LIMIT, min(max(lobe3.r, max(lobe3.g, lobe3.b)), 0.0f)) * c.k.x;
    float inv_den = 1.0f / fma(4.0f, lobe, 1.0f);
    return float4(fma(lobe, (b + d) + (f + h), e) * inv_den, ee.a);
}

static inline float3 fg_hud_composite(float3 scene_mid, float3 f_full, float3 s_full) {
    float3 diff = abs(f_full - s_full);
    float dmax = max(diff.r, max(diff.g, diff.b));
    if (dmax <= (1.0f / 255.0f)) return scene_mid;
    float gate = smoothstep(1.0f / 255.0f, 3.0f / 255.0f, dmax);
    float hi_max = max(max(max(f_full.r, f_full.g), f_full.b), max(max(s_full.r, s_full.g), s_full.b));
    if (hi_max > 1.001f) {
        return max(scene_mid + (f_full - s_full) * gate, 0.0f);
    }
    float3 pos_a = max(f_full - s_full, 0.0f) / max(1.0f - s_full, 1.0e-4f);
    float3 neg_a = max(s_full - f_full, 0.0f) / max(s_full, 1.0e-4f);
    float3 ach = select(neg_a, pos_a, f_full > s_full);
    float alpha = saturate(max(ach.r, max(ach.g, ach.b))) * gate;
    float3 c_pm = f_full - (1.0f - alpha) * s_full;
    return saturate(fma(scene_mid, 1.0f - alpha, c_pm));
}

fragment float4 fs_fg_hud(
    V in [[stage_in]], texture2d<float> t [[texture(0)]],
    texture2d<float> full_f [[texture(2)]], texture2d<float> full_s [[texture(3)]],
    sampler s [[sampler(0)]], constant Sharp& c [[buffer(0)]], constant Crop& hc [[buffer(1)]]) {
    float4 sc = sample_present_crop(t, s, in.uv, c.rect, c.edge);
    float3 ff = sample_present_crop(full_f, s, in.uv, hc.rect, hc.edge).rgb;
    float3 fs_v = sample_present_crop(full_s, s, in.uv, hc.rect, hc.edge).rgb;
    return float4(fg_hud_composite(sc.rgb, ff, fs_v), sc.a);
}

fragment float4 fs_rcas_fg_hud(
    V in [[stage_in]], texture2d<float> t [[texture(0)]],
    texture2d<float> full_f [[texture(2)]], texture2d<float> full_s [[texture(3)]],
    sampler s [[sampler(0)]], constant Sharp& c [[buffer(0)]], constant Crop& hc [[buffer(1)]]) {
    float4 sc = sample_present_rcas(t, s, in.uv, c);
    float3 ff = sample_present_crop(full_f, s, in.uv, hc.rect, hc.edge).rgb;
    float3 fs_v = sample_present_crop(full_s, s, in.uv, hc.rect, hc.edge).rgb;
    return float4(fg_hud_composite(sc.rgb, ff, fs_v), sc.a);
}

fragment float4 fs_p3_fg_hud(
    V in [[stage_in]], texture2d<float> t [[texture(0)]],
    texture2d<float> full_f [[texture(2)]], texture2d<float> full_s [[texture(3)]],
    sampler s [[sampler(0)]], constant Sharp& c [[buffer(0)]], constant Crop& hc [[buffer(1)]]) {
    float3 sc = sample_present_crop(t, s, in.uv, c.rect, c.edge).rgb;
    float3 ff = sample_present_crop(full_f, s, in.uv, hc.rect, hc.edge).rgb;
    float3 fs_v = sample_present_crop(full_s, s, in.uv, hc.rect, hc.edge).rgb;
    return float4(sdr_to_p3(fg_hud_composite(sc, ff, fs_v)), 1.0f);
}

fragment float4 fs_rcas_p3_fg_hud(
    V in [[stage_in]], texture2d<float> t [[texture(0)]],
    texture2d<float> full_f [[texture(2)]], texture2d<float> full_s [[texture(3)]],
    sampler s [[sampler(0)]], constant Sharp& c [[buffer(0)]], constant Crop& hc [[buffer(1)]]) {
    float3 sc = sample_present_rcas(t, s, in.uv, c).rgb;
    float3 ff = sample_present_crop(full_f, s, in.uv, hc.rect, hc.edge).rgb;
    float3 fs_v = sample_present_crop(full_s, s, in.uv, hc.rect, hc.edge).rgb;
    return float4(sdr_to_p3(fg_hud_composite(sc, ff, fs_v)), 1.0f);
}

fragment float4 fs_edr_fg_hud(
    V in [[stage_in]], texture2d<float> t [[texture(0)]],
    texture2d<float> full_f [[texture(2)]], texture2d<float> full_s [[texture(3)]],
    sampler s [[sampler(0)]], constant Sharp& c [[buffer(0)]], constant Crop& hc [[buffer(1)]]) {
    float3 sc = sample_present_crop(t, s, in.uv, c.rect, c.edge).rgb;
    float3 ff = sample_present_crop(full_f, s, in.uv, hc.rect, hc.edge).rgb;
    float3 fs_v = sample_present_crop(full_s, s, in.uv, hc.rect, hc.edge).rgb;
    return float4(auto_hdr_p3(fg_hud_composite(sc, ff, fs_v), c.k.w), 1.0f);
}

fragment float4 fs_rcas_edr_fg_hud(
    V in [[stage_in]], texture2d<float> t [[texture(0)]],
    texture2d<float> full_f [[texture(2)]], texture2d<float> full_s [[texture(3)]],
    sampler s [[sampler(0)]], constant Sharp& c [[buffer(0)]], constant Crop& hc [[buffer(1)]]) {
    float3 sc = sample_present_rcas(t, s, in.uv, c).rgb;
    float3 ff = sample_present_crop(full_f, s, in.uv, hc.rect, hc.edge).rgb;
    float3 fs_v = sample_present_crop(full_s, s, in.uv, hc.rect, hc.edge).rgb;
    return float4(auto_hdr_p3(fg_hud_composite(sc, ff, fs_v), c.k.w), 1.0f);
}

fragment float4 fs_edr_neural_fg_hud(
    V in [[stage_in]], texture2d<float> t [[texture(0)]], texture2d<half> gain_tex [[texture(1)]],
    texture2d<float> full_f [[texture(2)]], texture2d<float> full_s [[texture(3)]],
    sampler s [[sampler(0)]], constant Sharp& c [[buffer(0)]], constant Crop& hc [[buffer(1)]]) {
    float3 sc = sample_present_crop(t, s, in.uv, c.rect, c.edge).rgb;
    float3 ff = sample_present_crop(full_f, s, in.uv, hc.rect, hc.edge).rgb;
    float3 fs_v = sample_present_crop(full_s, s, in.uv, hc.rect, hc.edge).rgb;
    return float4(auto_hdr_neural_p3(fg_hud_composite(sc, ff, fs_v), in.uv, c.rect.w, c.k.w, gain_tex), 1.0f);
}

fragment float4 fs_rcas_edr_neural_fg_hud(
    V in [[stage_in]], texture2d<float> t [[texture(0)]], texture2d<half> gain_tex [[texture(1)]],
    texture2d<float> full_f [[texture(2)]], texture2d<float> full_s [[texture(3)]],
    sampler s [[sampler(0)]], constant Sharp& c [[buffer(0)]], constant Crop& hc [[buffer(1)]]) {
    float3 sc = sample_present_rcas(t, s, in.uv, c).rgb;
    float3 ff = sample_present_crop(full_f, s, in.uv, hc.rect, hc.edge).rgb;
    float3 fs_v = sample_present_crop(full_s, s, in.uv, hc.rect, hc.edge).rgb;
    return float4(auto_hdr_neural_p3(fg_hud_composite(sc, ff, fs_v), in.uv, c.rect.w, c.k.w, gain_tex), 1.0f);
}

fragment float4 fs_hdr_to_sdr_fg_hud(
    V in [[stage_in]], texture2d<float> t [[texture(0)]],
    texture2d<float> full_f [[texture(2)]], texture2d<float> full_s [[texture(3)]],
    sampler s [[sampler(0)]], constant Sharp& c [[buffer(0)]], constant Crop& hc [[buffer(1)]]) {
    float3 sc = sample_present_crop(t, s, in.uv, c.rect, c.edge).rgb;
    float3 ff = sample_present_crop(full_f, s, in.uv, hc.rect, hc.edge).rgb;
    float3 fs_v = sample_present_crop(full_s, s, in.uv, hc.rect, hc.edge).rgb;
    return float4(hdr_to_sdr(fg_hud_composite(sc, ff, fs_v), c.k.w), 1.0f);
}

fragment float4 fs_rcas_hdr_to_sdr_fg_hud(
    V in [[stage_in]], texture2d<float> t [[texture(0)]],
    texture2d<float> full_f [[texture(2)]], texture2d<float> full_s [[texture(3)]],
    sampler s [[sampler(0)]], constant Sharp& c [[buffer(0)]], constant Crop& hc [[buffer(1)]]) {
    float3 sc = sample_present_rcas(t, s, in.uv, c).rgb;
    float3 ff = sample_present_crop(full_f, s, in.uv, hc.rect, hc.edge).rgb;
    float3 fs_v = sample_present_crop(full_s, s, in.uv, hc.rect, hc.edge).rgb;
    return float4(hdr_to_sdr(fg_hud_composite(sc, ff, fs_v), c.k.w), 1.0f);
}

// ---- Zero-Copy CVMetalTextureCache NV12 -> RGBA8 Compute Conversion (Wave A3) ----
// Matches md_rgba_strided (dm/host/hle_movie.c) 16.16 fixed-point BT.601/709/2020 + Studio/Full math bit-exactly.
struct CvNv12Params {
    uint dst_w, dst_h;
    uint src_w, src_h;
    uint dst_stride_px;
    int c_y, c_rv, c_gu, c_gv, c_bu, y0;
    uint pad0;
};

kernel void cv_nv12_to_rgba(
    texture2d<float, access::read> tex_y [[texture(0)]],
    texture2d<float, access::read> tex_uv [[texture(1)]],
    device uchar4 *dst [[buffer(0)]],
    constant CvNv12Params &p [[buffer(1)]],
    uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= p.dst_w || gid.y >= p.dst_h) return;
    uint out_idx = gid.y * p.dst_stride_px + gid.x;
    if (gid.x >= p.src_w || gid.y >= p.src_h) {
        dst[out_idx] = uchar4(0u, 0u, 0u, 255u);
        return;
    }
    int y_i = int(rint(tex_y.read(gid).r * 255.0f));
    float2 uv_f = tex_uv.read(gid >> 1u).rg;
    int u_i = int(rint(uv_f.x * 255.0f)) - 128;
    int v_i = int(rint(uv_f.y * 255.0f)) - 128;
    int l = (y_i - p.y0) * p.c_y;
    int r = clamp((l + p.c_rv * v_i + 32768) >> 16, 0, 255);
    int g = clamp((l - p.c_gu * u_i - p.c_gv * v_i + 32768) >> 16, 0, 255);
    int b = clamp((l + p.c_bu * u_i + 32768) >> 16, 0, 255);
    dst[out_idx] = uchar4(uchar(r), uchar(g), uchar(b), uchar(255));
}

// ---- Project-Wide Spatial Upscalers & Metal 4.1 MPP ArtCNN C4F16 (DM_PRESENT_UPSCALE=sgsr1|catmull|fsr1|omniscale|artcnn) ----
struct PresentUpParams {
    float4 crop_rect;   // xy = origin in px, zw = content size in px
    float4 clamp_uv;    // xy = min texel center UV, zw = max texel center UV
    float2 src_size;    // full texture width, height
    float2 inv_src;     // 1/tw, 1/th
    uint2  dst_size;    // output width, height
    float  sharpness;   // RCAS linear sharpness exp2(-stops)
    uint   flags;       // bit 0: flip Y
};

// 5-Tap Fast Catmull-Rom Bicubic (MIT, anti-ringing clamped to 4-tap neighborhood min/max)
static inline float4 present_catmull5_sample(texture2d<float, access::sample> src,
                                             sampler s, float2 uv, constant PresentUpParams &p) {
    float2 sample_pos = uv * p.src_size;
    float2 tex_pos1 = floor(sample_pos - 0.5f) + 0.5f;
    float2 f = sample_pos - tex_pos1;
    float2 w0 = f * (-0.5f + f * (1.0f - 0.5f * f));
    float2 w1 = 1.0f + f * f * (-2.5f + 1.5f * f);
    float2 w2 = f * (0.5f + f * (2.0f - 1.5f * f));
    float2 w3 = f * f * (-0.5f + 0.5f * f);
    float2 w12 = w1 + w2;
    float2 offset12 = w2 / max(w12, float2(1.0e-5f));
    float2 t0 = clamp((tex_pos1 - 1.0f) * p.inv_src, p.clamp_uv.xy, p.clamp_uv.zw);
    float2 t3 = clamp((tex_pos1 + 2.0f) * p.inv_src, p.clamp_uv.xy, p.clamp_uv.zw);
    float2 t12 = clamp((tex_pos1 + offset12) * p.inv_src, p.clamp_uv.xy, p.clamp_uv.zw);
    float4 c0 = src.sample(s, float2(t12.x, t0.y), level(0));
    float4 c1 = src.sample(s, float2(t0.x, t12.y), level(0));
    float4 c2 = src.sample(s, float2(t12.x, t12.y), level(0));
    float4 c3 = src.sample(s, float2(t3.x, t12.y), level(0));
    float4 c4 = src.sample(s, float2(t12.x, t3.y), level(0));
    float4 acc = c0 * (w12.x * w0.y) + c1 * (w0.x * w12.y) + c2 * (w12.x * w12.y)
               + c3 * (w3.x * w12.y) + c4 * (w12.x * w3.y);
    float wsum = (w12.x * w0.y) + (w0.x * w12.y) + (w12.x * w12.y) + (w3.x * w12.y) + (w12.x * w3.y);
    float4 res = acc / max(wsum, 1.0e-5f);
    float3 mn = min(min(c0.rgb, c1.rgb), min(c2.rgb, min(c3.rgb, c4.rgb)));
    float3 mx = max(max(c0.rgb, c1.rgb), max(c2.rgb, max(c3.rgb, c4.rgb)));
    return float4(clamp(res.rgb, mn, mx), c2.a);
}

kernel void present_up_catmull5(texture2d<float, access::sample> src [[texture(0)]],
                                texture2d<float, access::write> dst [[texture(1)]],
                                constant PresentUpParams &p [[buffer(0)]],
                                uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= p.dst_size.x || gid.y >= p.dst_size.y) return;
    constexpr sampler s(coord::normalized, filter::linear, address::clamp_to_edge);
    float2 out_uv = (float2(gid) + 0.5f) / float2(p.dst_size);
    float2 uv = (p.crop_rect.xy + out_uv * p.crop_rect.zw) * p.inv_src;
    dst.write(saturate(present_catmull5_sample(src, s, uv, p)), gid);
}

// Qualcomm SGSR v1 (BSD-3-Clause, Copyright (c) 2023 Qualcomm Technologies, Inc.)
static inline float p_sgsr1_lanczos2(float x) {
    float wa = x - 4.0f;
    float wb = x * wa - wa;
    wa *= wa;
    return wb * wa;
}
static inline float2 p_sgsr1_wy(float dx, float dy, float c, float std_v) {
    float x = ((dx * dx) + (dy * dy)) * 0.55f + clamp(fabs(c) * std_v, 0.0f, 1.0f);
    float w = p_sgsr1_lanczos2(x);
    return float2(w, w * c);
}
kernel void present_up_sgsr1(texture2d<float, access::sample> src [[texture(0)]],
                             texture2d<float, access::write> dst [[texture(1)]],
                             constant PresentUpParams &p [[buffer(0)]],
                             uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= p.dst_size.x || gid.y >= p.dst_size.y) return;
    constexpr sampler s_lin(coord::normalized, filter::linear, address::clamp_to_edge);
    constexpr sampler s_pt(coord::normalized, filter::nearest, address::clamp_to_edge);
    float2 out_uv = (float2(gid) + 0.5f) / float2(p.dst_size);
    float2 uv = clamp((p.crop_rect.xy + out_uv * p.crop_rect.zw) * p.inv_src, p.clamp_uv.xy, p.clamp_uv.zw);
    float4 color = src.sample(s_lin, uv, level(0));
    float2 img_coord = uv * p.src_size + float2(-0.5f, 0.5f);
    float2 img_px = floor(img_coord);
    float2 pl = img_coord - img_px;
    float2 g_min = (p.crop_rect.xy + float2(1.0f)) * p.inv_src;
    float2 g_max = max(g_min, (p.crop_rect.xy + p.crop_rect.zw - float2(1.0f)) * p.inv_src);
    if (p.crop_rect.x <= 0.0f) g_min.x = 0.0f;
    if (p.crop_rect.y <= 0.0f) g_min.y = 0.0f;
    if (p.crop_rect.x + p.crop_rect.z >= p.src_size.x) g_max.x = 1.0f;
    if (p.crop_rect.y + p.crop_rect.w >= p.src_size.y) g_max.y = 1.0f;
    float2 base_uv = clamp(img_px * p.inv_src, g_min, g_max);
    float4 left = src.gather(s_pt, base_uv, int2(0, 0), component::y);
    float edge_vote = fabs(left.z - left.y) + fabs(color.y - left.y) + fabs(color.y - left.z);
    if (edge_vote > (8.0f / 255.0f)) {
        float2 c2 = clamp((img_px + float2(1.0f, 0.0f)) * p.inv_src, g_min, g_max);
        float4 right = src.gather(s_pt, clamp(c2 + float2(p.inv_src.x, 0.0f), g_min, g_max), int2(0, 0), component::y);
        float4 up_down;
        up_down.xy = src.gather(s_pt, clamp(c2 + float2(0.0f, -p.inv_src.y), g_min, g_max), int2(0, 0), component::y).wz;
        up_down.zw = src.gather(s_pt, clamp(c2 + float2(0.0f,  p.inv_src.y), g_min, g_max), int2(0, 0), component::y).yx;
        float mean = (left.y + left.z + right.x + right.w) * 0.25f;
        left -= mean;
        right -= mean;
        up_down -= mean;
        float cw = color.y - mean;
        float sum = fabs(left.x) + fabs(left.y) + fabs(left.z) + fabs(left.w)
                  + fabs(right.x) + fabs(right.y) + fabs(right.z) + fabs(right.w)
                  + fabs(up_down.x) + fabs(up_down.y) + fabs(up_down.z) + fabs(up_down.w);
        float std_v = 2.181818f / max(sum, 1.0e-5f);
        float2 awy = p_sgsr1_wy(pl.x,        pl.y + 1.0f, up_down.x, std_v);
        awy += p_sgsr1_wy(pl.x - 1.0f, pl.y + 1.0f, up_down.y, std_v);
        awy += p_sgsr1_wy(pl.x - 1.0f, pl.y - 2.0f, up_down.z, std_v);
        awy += p_sgsr1_wy(pl.x,        pl.y - 2.0f, up_down.w, std_v);
        awy += p_sgsr1_wy(pl.x + 1.0f, pl.y - 1.0f, left.x,    std_v);
        awy += p_sgsr1_wy(pl.x,        pl.y - 1.0f, left.y,    std_v);
        awy += p_sgsr1_wy(pl.x,        pl.y,        left.z,    std_v);
        awy += p_sgsr1_wy(pl.x + 1.0f, pl.y,        left.w,    std_v);
        awy += p_sgsr1_wy(pl.x - 1.0f, pl.y - 1.0f, right.x,   std_v);
        awy += p_sgsr1_wy(pl.x - 2.0f, pl.y - 1.0f, right.y,   std_v);
        awy += p_sgsr1_wy(pl.x - 2.0f, pl.y,        right.z,   std_v);
        awy += p_sgsr1_wy(pl.x - 1.0f, pl.y,        right.w,   std_v);
        float final_y = awy.y / max(awy.x, 1.0e-5f);
        float max_y = max(max(left.y, left.z), max(right.x, right.w));
        float min_y = min(min(left.y, left.z), min(right.x, right.w));
        final_y = clamp(2.0f * final_y, min_y, max_y);
        float delta_y = clamp(final_y - cw, -23.0f / 255.0f, 23.0f / 255.0f);
        color.rgb = saturate(color.rgb + delta_y);
    }
    dst.write(float4(color.rgb, color.a), gid);
}

// AMD FidelityFX FSR 1.0 EASU + RCAS (MIT, Copyright (c) 2021 Advanced Micro Devices, Inc.)
static inline void p_easu_set(thread float2 &dir, thread float &len, float2 pp,
                              bool biS, bool biT, bool biU, bool biV,
                              float lA, float lB, float lC, float lD, float lE) {
    float w = 0.0f;
    if (biS) w = (1.0f - pp.x) * (1.0f - pp.y);
    if (biT) w = pp.x * (1.0f - pp.y);
    if (biU) w = (1.0f - pp.x) * pp.y;
    if (biV) w = pp.x * pp.y;
    float dc = lD - lC;
    float cb = lC - lB;
    float lenX = max(fabs(dc), fabs(cb));
    lenX = lenX > 1.0e-5f ? (1.0f / lenX) : 0.0f;
    float dirX = lD - lB;
    dir.x += dirX * w;
    lenX = saturate(fabs(dirX) * lenX);
    lenX *= lenX;
    len += lenX * w;
    float ec = lE - lC;
    float ca = lC - lA;
    float lenY = max(fabs(ec), fabs(ca));
    lenY = lenY > 1.0e-5f ? (1.0f / lenY) : 0.0f;
    float dirY = lE - lA;
    dir.y += dirY * w;
    lenY = saturate(fabs(dirY) * lenY);
    lenY *= lenY;
    len += lenY * w;
}
static inline void p_easu_tap(thread float3 &aC, thread float &aW, float2 off, float2 dir, float2 len,
                              float lob, float clp, float3 c) {
    float2 v;
    v.x = (off.x * dir.x) + (off.y * dir.y);
    v.y = (off.x * (-dir.y)) + (off.y * dir.x);
    v *= len;
    float d2 = min(v.x * v.x + v.y * v.y, clp);
    float wB = (2.0f / 5.0f) * d2 - 1.0f;
    float wA = lob * d2 - 1.0f;
    wB *= wB;
    wA *= wA;
    wB = (25.0f / 16.0f) * wB - (25.0f / 16.0f - 1.0f);
    float w = wB * wA;
    aC += c * w;
    aW += w;
}
kernel void present_up_fsr1_easu(texture2d<float, access::read> src [[texture(0)]],
                                 texture2d<float, access::write> dst [[texture(1)]],
                                 constant PresentUpParams &p [[buffer(0)]],
                                 uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= p.dst_size.x || gid.y >= p.dst_size.y) return;
    int2 cmin = int2(p.crop_rect.xy);
    int2 cmax = max(cmin, int2(p.crop_rect.xy + p.crop_rect.zw) - 1);
    float2 pp = p.crop_rect.xy + (float2(gid) + 0.5f) * (p.crop_rect.zw / float2(p.dst_size)) - 0.5f;
    float2 fp = floor(pp);
    pp -= fp;
    int2 base = int2(fp);
    auto rd4 = [&](int dx, int dy) -> float4 {
        return src.read(uint2(clamp(base + int2(dx, dy), cmin, cmax)));
    };
    auto rd = [&](int dx, int dy) -> float3 {
        return rd4(dx, dy).rgb;
    };
    float3 b = rd(0, -1), c = rd(1, -1);
    float4 f4 = rd4(0, 0), g4 = rd4(1, 0);
    float3 e = rd(-1, 0), f = f4.rgb, g = g4.rgb, h = rd(2, 0);
    float4 j4 = rd4(0, 1), k4 = rd4(1, 1);
    float3 i = rd(-1, 1), j = j4.rgb, k = k4.rgb, l = rd(2, 1);
    float3 n = rd(0, 2),  o = rd(1, 2);
    auto lum = [](float3 v) -> float { return v.b * 0.5f + (v.r * 0.5f + v.g); };
    float bL = lum(b), cL = lum(c), eL = lum(e), fL = lum(f), gL = lum(g), hL = lum(h);
    float iL = lum(i), jL = lum(j), kL = lum(k), lL = lum(l), nL = lum(n), oL = lum(o);
    float2 dir = float2(0.0f);
    float len = 0.0f;
    p_easu_set(dir, len, pp, true, false, false, false, bL, eL, fL, gL, jL);
    p_easu_set(dir, len, pp, false, true, false, false, cL, fL, gL, hL, kL);
    p_easu_set(dir, len, pp, false, false, true, false, fL, iL, jL, kL, nL);
    p_easu_set(dir, len, pp, false, false, false, true, gL, jL, kL, lL, oL);
    float2 dir2 = dir * dir;
    float dirR = dir2.x + dir2.y;
    bool zro = dirR < (1.0f / 32768.0f);
    dirR = zro ? 1.0f : rsqrt(dirR);
    dir = zro ? float2(1.0f, 0.0f) : (dir * dirR);
    len = len * 0.5f;
    len *= len;
    float stretch = (dir.x * dir.x + dir.y * dir.y) / max(fabs(dir.x), fabs(dir.y));
    float2 len2 = float2(1.0f + (stretch - 1.0f) * len, 1.0f - 0.5f * len);
    float lob = 0.5f + ((1.0f / 4.0f - 0.04f) - 0.5f) * len;
    float clp = 1.0f / lob;
    float3 min4 = min(min(f, g), min(j, k));
    float3 max4 = max(max(f, g), max(j, k));
    float3 aC = float3(0.0f);
    float aW = 0.0f;
    p_easu_tap(aC, aW, float2( 0.0f, -1.0f) - pp, dir, len2, lob, clp, b);
    p_easu_tap(aC, aW, float2( 1.0f, -1.0f) - pp, dir, len2, lob, clp, c);
    p_easu_tap(aC, aW, float2(-1.0f,  1.0f) - pp, dir, len2, lob, clp, i);
    p_easu_tap(aC, aW, float2( 0.0f,  1.0f) - pp, dir, len2, lob, clp, j);
    p_easu_tap(aC, aW, float2( 0.0f,  0.0f) - pp, dir, len2, lob, clp, f);
    p_easu_tap(aC, aW, float2(-1.0f,  0.0f) - pp, dir, len2, lob, clp, e);
    p_easu_tap(aC, aW, float2( 1.0f,  1.0f) - pp, dir, len2, lob, clp, k);
    p_easu_tap(aC, aW, float2( 2.0f,  1.0f) - pp, dir, len2, lob, clp, l);
    p_easu_tap(aC, aW, float2( 2.0f,  0.0f) - pp, dir, len2, lob, clp, h);
    p_easu_tap(aC, aW, float2( 1.0f,  0.0f) - pp, dir, len2, lob, clp, g);
    p_easu_tap(aC, aW, float2( 1.0f,  2.0f) - pp, dir, len2, lob, clp, o);
    p_easu_tap(aC, aW, float2( 0.0f,  2.0f) - pp, dir, len2, lob, clp, n);
    float3 pix = clamp(aC / max(aW, 1.0e-5f), min4, max4);
    float out_a = mix(mix(f4.a, g4.a, pp.x), mix(j4.a, k4.a, pp.x), pp.y);
    dst.write(float4(saturate(pix), saturate(out_a)), gid);
}

kernel void present_up_fsr1_rcas(texture2d<float, access::read> src [[texture(0)]],
                                 texture2d<float, access::write> dst [[texture(1)]],
                                 constant PresentUpParams &p [[buffer(0)]],
                                 uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= p.dst_size.x || gid.y >= p.dst_size.y) return;
    uint xm = gid.x > 0u ? gid.x - 1u : 0u;
    uint xp = min(gid.x + 1u, p.dst_size.x - 1u);
    uint ym = gid.y > 0u ? gid.y - 1u : 0u;
    uint yp = min(gid.y + 1u, p.dst_size.y - 1u);
    float4 ee = src.read(gid);
    half3 e = half3(ee.rgb);
    half3 b = half3(src.read(uint2(gid.x, ym)).rgb);
    half3 h = half3(src.read(uint2(gid.x, yp)).rgb);
    half3 d = half3(src.read(uint2(xm, gid.y)).rgb);
    half3 f = half3(src.read(uint2(xp, gid.y)).rgb);
    half3 mn4 = min(min(b, d), min(f, h)), mx4 = max(max(b, d), max(f, h));
    half3 hitMin = min(mn4, e) / fma(4.0h, mx4, 1.0e-4h);
    half3 hitMax = (1.0h - max(mx4, e)) / fma(4.0h, mn4, -4.0h - 1.0e-4h);
    half3 lobe3 = max(-hitMin, hitMax);
    half lobe = max(half(-FSR_RCAS_LIMIT), min(max(lobe3.r, max(lobe3.g, lobe3.b)), 0.0h)) * half(p.sharpness);
    half inv_den = 1.0h / fma(4.0h, lobe, 1.0h);
    half3 out_rgb = fma(lobe, b + d + f + h, e) * inv_den;
    dst.write(float4(float3(saturate(out_rgb)), ee.a), gid);
}

// SameBoy OmniScale (MIT/Expat, pixel-art contour upscaler)
static inline float3 p_omni_hq(float4 rgb) {
    return float3(0.250f * rgb.r + 0.250f * rgb.g + 0.250f * rgb.b,
                  0.250f * rgb.r - 0.250f * rgb.b,
                 -0.125f * rgb.r + 0.250f * rgb.g - 0.125f * rgb.b);
}
static inline bool p_omni_diff(float4 a, float4 b) {
    float3 d = fabs(p_omni_hq(a) - p_omni_hq(b));
    return d.x > 0.018f || d.y > 0.002f || d.z > 0.005f;
}
#define P_OMNI_P(m, r) ((pattern & (m)) == (r))
kernel void present_up_omniscale(texture2d<float, access::read> src [[texture(0)]],
                                 texture2d<float, access::write> dst [[texture(1)]],
                                 constant PresentUpParams &p [[buffer(0)]],
                                 uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= p.dst_size.x || gid.y >= p.dst_size.y) return;
    int2 cmin = int2(p.crop_rect.xy);
    int2 cmax = max(cmin, int2(p.crop_rect.xy + p.crop_rect.zw) - 1);
    float2 out_uv = (float2(gid) + 0.5f) / float2(p.dst_size);
    float2 sp = p.crop_rect.xy + out_uv * p.crop_rect.zw;
    int2 base = int2(floor(sp));
    float2 pf = fract(sp);
    int2 o = int2(1, 1);
    if (pf.x > 0.5f) { o.x = -1; pf.x = 1.0f - pf.x; }
    if (pf.y > 0.5f) { o.y = -1; pf.y = 1.0f - pf.y; }
    auto rd = [&](int dx, int dy) -> float4 {
        return src.read(uint2(clamp(base + int2(dx, dy), cmin, cmax)));
    };
    float4 w0 = rd(-o.x, -o.y), w1 = rd(0, -o.y), w2 = rd(o.x, -o.y);
    float4 w3 = rd(-o.x, 0),    w4 = rd(0, 0),    w5 = rd(o.x, 0);
    float4 w6 = rd(-o.x, o.y),  w7 = rd(0, o.y),  w8 = rd(o.x, o.y);
    int pattern = 0;
    if (p_omni_diff(w0, w4)) pattern |= 1 << 0;
    if (p_omni_diff(w1, w4)) pattern |= 1 << 1;
    if (p_omni_diff(w2, w4)) pattern |= 1 << 2;
    if (p_omni_diff(w3, w4)) pattern |= 1 << 3;
    if (p_omni_diff(w5, w4)) pattern |= 1 << 4;
    if (p_omni_diff(w6, w4)) pattern |= 1 << 5;
    if (p_omni_diff(w7, w4)) pattern |= 1 << 6;
    if (p_omni_diff(w8, w4)) pattern |= 1 << 7;
    float px_sz = length(p.crop_rect.zw / float2(p.dst_size));
    float4 out_c = w4;
    if ((P_OMNI_P(0xBF,0x37) || P_OMNI_P(0xDB,0x13)) && p_omni_diff(w1, w5)) {
        out_c = mix(w4, w3, 0.5f - pf.x);
    } else if ((P_OMNI_P(0xDB,0x49) || P_OMNI_P(0xEF,0x6D)) && p_omni_diff(w7, w3)) {
        out_c = mix(w4, w1, 0.5f - pf.y);
    } else if ((P_OMNI_P(0x0B,0x0B) || P_OMNI_P(0xFE,0x4A) || P_OMNI_P(0xFE,0x1A)) && p_omni_diff(w3, w1)) {
        out_c = w4;
    } else if ((P_OMNI_P(0x6F,0x2A) || P_OMNI_P(0x5B,0x0A) || P_OMNI_P(0xBF,0x3A) || P_OMNI_P(0xDF,0x5A) ||
                P_OMNI_P(0x9F,0x8A) || P_OMNI_P(0xCF,0x8A) || P_OMNI_P(0xEF,0x4E) || P_OMNI_P(0x3F,0x0E) ||
                P_OMNI_P(0xFB,0x5A) || P_OMNI_P(0xBB,0x8A) || P_OMNI_P(0x7F,0x5A) || P_OMNI_P(0xAF,0x8A) ||
                P_OMNI_P(0xEB,0x8A)) && p_omni_diff(w3, w1)) {
        out_c = mix(w4, mix(w4, w0, 0.5f - pf.x), 0.5f - pf.y);
    } else if (P_OMNI_P(0x0B,0x08)) {
        out_c = mix(mix(w0 * 0.375f + w1 * 0.25f + w4 * 0.375f, w4 * 0.5f + w1 * 0.5f, pf.x * 2.0f), w4, pf.y * 2.0f);
    } else if (P_OMNI_P(0x0B,0x02)) {
        out_c = mix(mix(w0 * 0.375f + w3 * 0.25f + w4 * 0.375f, w4 * 0.5f + w3 * 0.5f, pf.y * 2.0f), w4, pf.x * 2.0f);
    } else if (P_OMNI_P(0x2F,0x2F)) {
        float dist = length(pf - float2(0.5f));
        if (dist < 0.5f - px_sz * 0.5f) out_c = w4;
        else {
            float4 r = (p_omni_diff(w0, w1) || p_omni_diff(w0, w3)) ? mix(w1, w3, pf.y - pf.x + 0.5f)
                     : mix(mix(w1 * 0.375f + w0 * 0.25f + w3 * 0.375f, w3, pf.y * 2.0f), w1, pf.x * 2.0f);
            out_c = dist > 0.5f + px_sz * 0.5f ? r : mix(w4, r, (dist - 0.5f + px_sz * 0.5f) / max(px_sz, 1.0e-5f));
        }
    } else if (P_OMNI_P(0xBF,0x37) || P_OMNI_P(0xDB,0x13)) {
        float dist = pf.x - 2.0f * pf.y, psz = px_sz * sqrt(5.0f);
        float4 r = mix(w3, w4, pf.x + 0.5f);
        out_c = dist > psz * 0.5f ? w1 : (dist < -psz * 0.5f ? r : mix(r, w1, (dist + psz * 0.5f) / max(psz, 1.0e-5f)));
    } else if (P_OMNI_P(0xDB,0x49) || P_OMNI_P(0xEF,0x6D)) {
        float dist = pf.y - 2.0f * pf.x, psz = px_sz * sqrt(5.0f);
        float4 r = mix(w1, w4, pf.y + 0.5f);
        out_c = dist > psz * 0.5f ? w3 : (dist < -psz * 0.5f ? r : mix(r, w3, (dist + psz * 0.5f) / max(psz, 1.0e-5f)));
    } else if (P_OMNI_P(0xBF,0x8F) || P_OMNI_P(0x7E,0x0E)) {
        float dist = pf.x + 2.0f * pf.y, psz = px_sz * sqrt(5.0f);
        if (dist > 1.0f + psz * 0.5f) out_c = w4;
        else {
            float4 r = (p_omni_diff(w0, w1) || p_omni_diff(w0, w3)) ? mix(w1, w3, pf.y - pf.x + 0.5f)
                     : mix(mix(w1 * 0.375f + w0 * 0.25f + w3 * 0.375f, w3, pf.y * 2.0f), w1, pf.x * 2.0f);
            out_c = dist < 1.0f - psz * 0.5f ? r : mix(r, w4, (dist + psz * 0.5f - 1.0f) / max(psz, 1.0e-5f));
        }
    } else if (P_OMNI_P(0x7E,0x2A) || P_OMNI_P(0xEF,0xAB)) {
        float dist = pf.y + 2.0f * pf.x, psz = px_sz * sqrt(5.0f);
        if (dist > 1.0f + psz * 0.5f) out_c = w4;
        else {
            float4 r = (p_omni_diff(w0, w1) || p_omni_diff(w0, w3)) ? mix(w1, w3, pf.y - pf.x + 0.5f)
                     : mix(mix(w1 * 0.375f + w0 * 0.25f + w3 * 0.375f, w3, pf.y * 2.0f), w1, pf.x * 2.0f);
            out_c = dist < 1.0f - psz * 0.5f ? r : mix(r, w4, (dist + psz * 0.5f - 1.0f) / max(psz, 1.0e-5f));
        }
    } else if (P_OMNI_P(0x1B,0x03) || P_OMNI_P(0x4F,0x43) || P_OMNI_P(0x8B,0x83) || P_OMNI_P(0x6B,0x43)) {
        out_c = mix(w4, w3, 0.5f - pf.x);
    } else if (P_OMNI_P(0x4B,0x09) || P_OMNI_P(0x8B,0x89) || P_OMNI_P(0x1F,0x19) || P_OMNI_P(0x3B,0x19)) {
        out_c = mix(w4, w1, 0.5f - pf.y);
    } else if (P_OMNI_P(0xFB,0x6A) || P_OMNI_P(0x6F,0x6E) || P_OMNI_P(0x3F,0x3E) || P_OMNI_P(0xFB,0xFA) ||
               P_OMNI_P(0xDF,0xDE) || P_OMNI_P(0xDF,0x1E)) {
        out_c = mix(w4, w0, (1.0f - pf.x - pf.y) * 0.5f);
    } else if (P_OMNI_P(0x4F,0x4B) || P_OMNI_P(0x9F,0x1B) || P_OMNI_P(0x2F,0x0B) ||
               P_OMNI_P(0xBE,0x0A) || P_OMNI_P(0xEE,0x0A) || P_OMNI_P(0x7E,0x0A) || P_OMNI_P(0xEB,0x4B) ||
               P_OMNI_P(0x3B,0x1B)) {
        float dist = pf.x + pf.y;
        if (dist > 0.5f + px_sz * 0.5f) out_c = w4;
        else {
            float4 r = (p_omni_diff(w0, w1) || p_omni_diff(w0, w3)) ? mix(w1, w3, pf.y - pf.x + 0.5f)
                     : mix(mix(w1 * 0.375f + w0 * 0.25f + w3 * 0.375f, w3, pf.y * 2.0f), w1, pf.x * 2.0f);
            out_c = dist < 0.5f - px_sz * 0.5f ? r : mix(r, w4, (dist + px_sz * 0.5f - 0.5f) / max(px_sz, 1.0e-5f));
        }
    } else if (P_OMNI_P(0x0B,0x01)) {
        out_c = mix(mix(w4, w3, 0.5f - pf.x), mix(w1, (w1 + w3) * 0.5f, 0.5f - pf.x), 0.5f - pf.y);
    } else if (P_OMNI_P(0x0B,0x00)) {
        out_c = mix(mix(w4, w3, 0.5f - pf.x), mix(w1, w0, 0.5f - pf.x), 0.5f - pf.y);
    } else {
        float dist = pf.x + pf.y;
        if (dist <= 0.5f + px_sz * 0.5f) {
            if (p_omni_diff(rd(-o.x * 2, -o.y * 2), w4)) pattern |= 1 << 8;
            if (p_omni_diff(rd(-o.x,     -o.y * 2), w4)) pattern |= 1 << 9;
            if (p_omni_diff(rd(0,        -o.y * 2), w4)) pattern |= 1 << 10;
            if (p_omni_diff(rd(o.x,      -o.y * 2), w4)) pattern |= 1 << 11;
            if (p_omni_diff(rd(-o.x * 2, -o.y    ), w4)) pattern |= 1 << 12;
            if (p_omni_diff(rd(-o.x * 2, 0       ), w4)) pattern |= 1 << 13;
            if (p_omni_diff(rd(-o.x * 2, o.y     ), w4)) pattern |= 1 << 14;
            int diagonal_bias = -7 + int(popcount(uint(pattern)));
            if (diagonal_bias <= 0) {
                float4 r = mix(w1, w3, pf.y - pf.x + 0.5f);
                out_c = dist < 0.5f - px_sz * 0.5f ? r : mix(r, w4, (dist + px_sz * 0.5f - 0.5f) / max(px_sz, 1.0e-5f));
            }
        }
    }
    dst.write(float4(out_c.rgb, w4.a), gid);
}
#undef P_OMNI_P

// ArtCNN C4F16 (MIT) Neural 2x Luma Super-Resolution with Metal 4.1 MPPTensorOpsConvolution2d
struct ArtCnnParams {
    uint w, h;
    uint w_off, b_off;
    uint cin, cout;
    uint relu, pad0;
    uint2 crop_off;
    uint2 dst_size;
};

kernel void present_artcnn_prep(texture2d<float, access::read> src [[texture(0)]],
                                device half *y_out [[buffer(0)]],
                                constant ArtCnnParams &p [[buffer(1)]],
                                uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= p.w || gid.y >= p.h) return;
    float3 rgb = src.read(p.crop_off + gid).rgb;
    float y = dot(rgb, float3(0.2126f, 0.7152f, 0.0722f));
    y_out[ulong(gid.y) * p.w + gid.x] = half(y);
}

kernel void present_artcnn_conv_1_to_16(device const half *inp [[buffer(0)]],
                                        device half *out [[buffer(1)]],
                                        device const half *wbuf [[buffer(2)]],
                                        constant ArtCnnParams &p [[buffer(3)]],
                                        uint2 gid [[thread_position_in_grid]],
                                        uint2 tg [[threadgroup_position_in_grid]],
                                        uint2 lid [[thread_position_in_threadgroup]],
                                        uint li [[thread_index_in_threadgroup]]) {
    threadgroup half sh[18][18];
    int iw = int(p.w), ih = int(p.h);
    int bx = int(tg.x * 16u) - 1, by = int(tg.y * 16u) - 1;
    for (uint idx = li; idx < 324u; idx += 256u) {
        uint ly = idx / 18u, lx = idx - ly * 18u;
        uint sx = uint(clamp(bx + int(lx), 0, iw - 1));
        uint sy = uint(clamp(by + int(ly), 0, ih - 1));
        sh[ly][lx] = inp[ulong(sy) * p.w + sx];
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (gid.x >= p.w || gid.y >= p.h) return;
    device const half *W = wbuf + p.w_off;
    device const half *B = wbuf + p.b_off;
    device half *dst = out + (ulong(gid.y) * p.w + gid.x) * 16u;
    for (uint oc = 0u; oc < 16u; oc++) {
        float acc = float(B[oc]);
        for (uint ky = 0u; ky < 3u; ky++) {
            for (uint kx = 0u; kx < 3u; kx++) {
                acc = fma(float(sh[lid.y + ky][lid.x + kx]), float(W[(ky * 3u + kx) * 16u + oc]), acc);
            }
        }
        if (p.relu == 1u) acc = max(acc, 0.0f);
        dst[oc] = half(acc);
    }
}

kernel void present_artcnn_conv_16_to_c(device const half *inp [[buffer(0)]],
                                        device const half *skip_in [[buffer(1)]],
                                        device half *out [[buffer(2)]],
                                        device const half *wbuf [[buffer(3)]],
                                        constant ArtCnnParams &p [[buffer(4)]],
                                        uint2 gid [[thread_position_in_grid]],
                                        uint2 tg [[threadgroup_position_in_grid]],
                                        uint2 lid [[thread_position_in_threadgroup]],
                                        uint li [[thread_index_in_threadgroup]]) {
    threadgroup half sh[10][10][16];
    int iw = int(p.w), ih = int(p.h);
    int bx = int(tg.x * 8u) - 1, by = int(tg.y * 8u) - 1;
    bool has_skip = (p.relu == 3u);
    for (uint idx = li; idx < 100u; idx += 64u) {
        uint ly = idx / 10u, lx = idx - ly * 10u;
        uint sx = uint(clamp(bx + int(lx), 0, iw - 1));
        uint sy = uint(clamp(by + int(ly), 0, ih - 1));
        ulong off = (ulong(sy) * p.w + sx) * 16u;
        if (has_skip) {
            for (uint c = 0u; c < 16u; c += 4u) {
                half4 v = *(device const half4 *)(inp + off + c) + *(device const half4 *)(skip_in + off + c);
                *(threadgroup half4 *)(&sh[ly][lx][c]) = v;
            }
        } else {
            for (uint c = 0u; c < 16u; c += 4u) {
                *(threadgroup half4 *)(&sh[ly][lx][c]) = *(device const half4 *)(inp + off + c);
            }
        }
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (gid.x >= p.w || gid.y >= p.h) return;
    device const half *W = wbuf + p.w_off;
    device const half *B = wbuf + p.b_off;
    uint cout = p.cout;
    device half *dst = out + (ulong(gid.y) * p.w + gid.x) * cout;
    for (uint oc = 0u; oc < cout; oc++) {
        float acc = float(B[oc]);
        for (uint ky = 0u; ky < 3u; ky++) {
            for (uint kx = 0u; kx < 3u; kx++) {
                uint wbase = (ky * 3u + kx) * 16u * cout + oc;
                for (uint ic = 0u; ic < 16u; ic++) {
                    acc = fma(float(sh[lid.y + ky][lid.x + kx][ic]), float(W[wbase + ic * cout]), acc);
                }
            }
        }
        if (p.relu == 1u) acc = max(acc, 0.0f);
        dst[oc] = half(acc);
    }
}

#if __METAL_VERSION__ >= 400 && __has_include(<MetalPerformancePrimitives/MPPTensorOpsConvolution2d.h>)
kernel void present_artcnn_mpp_16_16(device const half *inp [[buffer(0)]],
                                     device half *out [[buffer(1)]],
                                     device half *wbuf [[buffer(2)]],
                                     constant ArtCnnParams &p [[buffer(3)]],
                                     uint2 tg [[threadgroup_position_in_grid]],
                                     uint li [[thread_index_in_threadgroup]]) {
    threadgroup half in_tg[16 * 16 * 16];
    threadgroup half out_tg[8 * 8 * 16];
    threadgroup half tg_b[16];
    int iw = int(p.w), ih = int(p.h);
    int bx = int(tg.x * 8u) - 1, by = int(tg.y * 8u) - 1;
    if (li < 16u) tg_b[li] = wbuf[p.b_off + li];
    for (uint idx = li; idx < 16u * 16u; idx += 128u) {
        uint ly = idx >> 4u, lx = idx & 15u;
        uint base = idx * 16u;
        if (lx < 10u && ly < 10u) {
            uint sx = uint(clamp(bx + int(lx), 0, iw - 1));
            uint sy = uint(clamp(by + int(ly), 0, ih - 1));
            ulong soff = (ulong(sy) * p.w + sx) * 16u;
            for (uint c = 0u; c < 16u; c += 4u) {
                *(threadgroup half4 *)(in_tg + base + c) = *(device const half4 *)(inp + soff + c);
            }
        } else {
            for (uint c = 0u; c < 16u; c += 4u) *(threadgroup half4 *)(in_tg + base + c) = half4(0.0h);
        }
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    auto t_in = tensor<threadgroup half, dextents<int, 4>, tensor_inline>(in_tg, dextents<int, 4>(16, 16, 16, 1));
    auto t_w  = tensor<device half, dextents<int, 4>, tensor_inline>(wbuf + p.w_off, dextents<int, 4>(16, 16, 3, 3));
    auto t_o  = tensor<threadgroup half, dextents<int, 4>, tensor_inline>(out_tg, dextents<int, 4>(16, 8, 8, 1));
    constexpr auto desc = mpp::tensor_ops::convolution2d_descriptor(
        int4(16, 8, 8, 1),
        int4(16, 16, 16, 1),
        int2(3, 3),
        mpp::tensor_ops::convolution2d_activation_layout::nhwc,
        mpp::tensor_ops::convolution2d_weights_layout::hwio,
        int2(1, 1),
        int2(1, 1),
        1,
        true,
        mpp::tensor_ops::convolution2d_descriptor::mode::multiply);
    mpp::tensor_ops::convolution2d<desc, execution_simdgroups<4>> op;
    op.set_offsets(int2(1, 1));
    op.run(t_in, t_w, t_o);
    threadgroup_barrier(mem_flags::mem_threadgroup);
    for (uint idx = li; idx < 64u * 16u; idx += 128u) {
        uint pix = idx >> 4u, ch = idx & 15u;
        uint lx = pix & 7u, ly = pix >> 3u;
        uint gx = tg.x * 8u + lx, gy = tg.y * 8u + ly;
        if (gx < p.w && gy < p.h) {
            half v = out_tg[idx] + tg_b[ch];
            if (p.relu == 1u) v = max(v, half(0.0h));
            out[(ulong(gy) * p.w + gx) * 16u + ch] = v;
        }
    }
}
#endif

// Depth-To-Space 2x luma + 5-tap Catmull-Rom chroma merge into arbitrary output resolution
kernel void present_artcnn_fuse(device const half *y4_in [[buffer(0)]],
                                texture2d<float, access::sample> src_rgb [[texture(0)]],
                                texture2d<float, access::write> dst_rgb [[texture(1)]],
                                constant PresentUpParams &up [[buffer(1)]],
                                constant ArtCnnParams &ap [[buffer(2)]],
                                uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= up.dst_size.x || gid.y >= up.dst_size.y) return;
    constexpr sampler s_lin(coord::normalized, filter::linear, address::clamp_to_edge);
    float2 out_uv = (float2(gid) + 0.5f) / float2(up.dst_size);
    float2 sr_pos = out_uv * float2(float(ap.w * 2u), float(ap.h * 2u)) - 0.5f;
    float2 sr_f = floor(sr_pos);
    float2 frac_sr = sr_pos - sr_f;
    int2 lim2 = int2(int(ap.w * 2u) - 1, int(ap.h * 2u) - 1);
    auto read_y2 = [&](int2 q) -> float {
        int2 qc = clamp(q, int2(0), lim2);
        uint sx = uint(qc.x) >> 1u, sy = uint(qc.y) >> 1u;
        uint sub = ((uint(qc.y) & 1u) << 1u) | (uint(qc.x) & 1u);
        return saturate(float(y4_in[(ulong(sy) * ap.w + sx) * 4u + sub]));
    };
    int2 b0 = int2(sr_f);
    float y00 = read_y2(b0);
    float y10 = read_y2(b0 + int2(1, 0));
    float y01 = read_y2(b0 + int2(0, 1));
    float y11 = read_y2(b0 + int2(1, 1));
    float y_sr = mix(mix(y00, y10, frac_sr.x), mix(y01, y11, frac_sr.x), frac_sr.y);
    float2 src_uv = (up.crop_rect.xy + out_uv * up.crop_rect.zw) * up.inv_src;
    float4 base_c = present_catmull5_sample(src_rgb, s_lin, src_uv, up);
    float y_base = dot(base_c.rgb, float3(0.2126f, 0.7152f, 0.0722f));
    float3 out_rgb = saturate(base_c.rgb + (y_sr - y_base));
    dst_rgb.write(float4(out_rgb, base_c.a), gid);
}
