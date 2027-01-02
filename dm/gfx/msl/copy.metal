// Texture copies drawn as a render pass: colour, depth and stencil (nvn_mtl.m copy_t2t_draw)
#include <metal_stdlib>
using namespace metal;
struct V { float4 p [[position]]; };
vertex V vs(uint id [[vertex_id]]) { float2 uv = float2((id << 1) & 2, id & 2); V o; o.p = float4(uv * float2(2, -2) + float2(-1, 1), 0, 1); return o; }
// p[0] = source origin (texels) + source texels per destination texel, p[1] = destination origin + source level size, p[2] = the lowest and highest source coordinates
// sampled. COPY_T2T_EDGE and COPY_T2T_CLAMP use the source region's first and last texel centres. Other copies leave these bounds open.
fragment float4 fs(V in [[stage_in]], texture2d<float> t [[texture(0)]], sampler s [[sampler(0)]], constant float4 *p [[buffer(0)]]) {
  float2 st = clamp(p[0].xy + (in.p.xy - p[1].xy) * p[0].zw, p[2].xy, p[2].zw); return t.sample(s, st / p[1].zw, level(0)); }
// DLSS's alpha-only pass: p[2] bounds the input content's texel centers. Clamp before sampling so padding around a dynamic or offset input never contributes alpha.
fragment float4 fsa(V in [[stage_in]], texture2d<float> t [[texture(0)]], sampler s [[sampler(0)]], constant float4 *p [[buffer(0)]]) {
  float2 st = p[0].xy + (in.p.xy - p[1].xy) * p[0].zw; st = clamp(st, p[2].xy, p[2].zw); return float4(0, 0, 0, t.sample(s, st / p[1].zw, level(0)).a); }
// fs with each colour channel squared, keeping its sign: c * |c| (COPY_T2T_SQUARE: an upscaler's square-rooted input into linear colour, up_mfx_encode)
fragment float4 fsq(V in [[stage_in]], texture2d<float> t [[texture(0)]], sampler s [[sampler(0)]], constant float4 *p [[buffer(0)]]) {
  float2 st = clamp(p[0].xy + (in.p.xy - p[1].xy) * p[0].zw, p[2].xy, p[2].zw); float4 c = t.sample(s, st / p[1].zw, level(0)); return float4(c.rgb * abs(c.rgb), c.a); }
// Single-pass bilinear upscale + HDR-safe FidelityFX FSR1 Robust Contrast Adaptive Sharpening (RCAS, COPY_T2T_RCAS: up_mfx_encode).
// p[0] = src origin + step, p[1] = dst origin + src level size, p[2] = [lo.x, lo.y, hi.x, hi.y] clamped texel centers of sr, p[3].x = sharpness.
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
#define FSR_RCAS_LIMIT (0.25f - (1.0f / 16.0f))
static inline float3 copy_rcas_tm(float3 c) { float3 v = max(c, 0.0f); return v / (1.0f + v); }
static inline float4 copy_rcas_resolve(float2 pos, texture2d<float> t, sampler s, constant float4 *p, bool square_out) {
  float2 st = clamp(p[0].xy + (pos - p[1].xy) * p[0].zw, p[2].xy, p[2].zw);
  float2 inv = 1.0f / p[1].zw;
  float4 ee = t.sample(s, st * inv, level(0));
  float3 e = ee.rgb;
  float3 b = t.sample(s, clamp(st + float2( 0.0f, -1.0f), p[2].xy, p[2].zw) * inv, level(0)).rgb;
  float3 h = t.sample(s, clamp(st + float2( 0.0f,  1.0f), p[2].xy, p[2].zw) * inv, level(0)).rgb;
  float3 d = t.sample(s, clamp(st + float2(-1.0f,  0.0f), p[2].xy, p[2].zw) * inv, level(0)).rgb;
  float3 f = t.sample(s, clamp(st + float2( 1.0f,  0.0f), p[2].xy, p[2].zw) * inv, level(0)).rgb;
  float3 bm = copy_rcas_tm(b), hm = copy_rcas_tm(h), dm = copy_rcas_tm(d), fm = copy_rcas_tm(f), em = copy_rcas_tm(e);
  float3 mn4_m = min(min(bm, dm), min(fm, hm)), mx4_m = max(max(bm, dm), max(fm, hm));
  float3 hitMin = min(mn4_m, em) / (4.0f * mx4_m + 1e-5f);
  float3 hitMax = (1.0f - max(mx4_m, em)) / (4.0f * mn4_m - 4.0f - 1e-5f);
  float3 lobe3 = max(-hitMin, hitMax);
  float lobe = max(-FSR_RCAS_LIMIT, min(max(lobe3.r, max(lobe3.g, lobe3.b)), 0.0f)) * p[3].x;
  float3 out_rgb = (lobe * (b + d + f + h) + e) / (4.0f * lobe + 1.0f);
  float3 mn4 = min(min(b, d), min(f, h)), mx4 = max(max(b, d), max(f, h));
  out_rgb = clamp(out_rgb, min(mn4, e), max(mx4, e));
  if (square_out) return float4(out_rgb * abs(out_rgb), ee.a);
  return float4(out_rgb, ee.a);
}
fragment float4 fs_rcas(V in [[stage_in]], texture2d<float> t [[texture(0)]], sampler s [[sampler(0)]], constant float4 *p [[buffer(0)]]) {
  return copy_rcas_resolve(in.p.xy, t, s, p, false); }
fragment float4 fsq_rcas(V in [[stage_in]], texture2d<float> t [[texture(0)]], sampler s [[sampler(0)]], constant float4 *p [[buffer(0)]]) {
  return copy_rcas_resolve(in.p.xy, t, s, p, true); }
// Exact sRGB transfer functions (FMA + powr, zero unsuffixed floats) for NDSR fused compute and render-target fallback passes
static inline float3 ndsr_srgb_to_linear(float3 c) {
  c = max(c, 0.0f);
  float3 lo = c * (1.0f / 12.92f);
  float3 hi = powr(fma(c, 1.0f / 1.055f, 0.055f / 1.055f), 2.4f);
  return select(hi, lo, c <= 0.04045f);
}
static inline float3 ndsr_linear_to_srgb(float3 c) {
  c = max(c, 0.0f);
  float3 lo = c * 12.92f;
  float3 hi = fma(1.055f, powr(max(c, 0.0031308f), 1.0f / 2.4f), -0.055f);
  return select(hi, lo, c <= 0.0031308f);
}
// Render-target fallback for NDSR color variants (p[3].y bit-cast flags: 1u square, 2u srgb_to_linear, 4u linear_to_srgb, 8u RCAS)
fragment float4 fs_ndsr(V in [[stage_in]], texture2d<float> t [[texture(0)]], sampler s [[sampler(0)]], constant float4 *p [[buffer(0)]]) {
  uint flags = as_type<uint>(p[3].y);
  float4 c;
  if (flags & 8u) {
    c = copy_rcas_resolve(in.p.xy, t, s, p, false);
  } else {
    float2 st = clamp(fma(in.p.xy - p[1].xy, p[0].zw, p[0].xy), p[2].xy, p[2].zw);
    c = t.sample(s, st / p[1].zw, level(0));
  }
  float3 rgb = c.rgb;
  if (flags & 1u) rgb = rgb * abs(rgb);
  if (flags & 2u) rgb = ndsr_srgb_to_linear(rgb);
  if (flags & 4u) rgb = ndsr_linear_to_srgb(rgb);
  return float4(rgb, c.a);
}
// Fused zero-render-pass compute kernels for NDSR around MetalFX (nvn_mtl.m up_mfx_encode)
// copy_ndsr_pre: reads [src_off, content] from src, writes [0, dst_size] into RGBA16F e->in with clamped FX_PAD edge repetition,
// optional flags bit 1 (1u: square c * |c|) and bit 2 (2u: srgb_to_linear). Replaces Render Pass #1, up_mfx_pad blits, and mfx_order.
struct NdsrPre {
  uint2 src_off;
  uint2 content;
  uint2 dst_size;
  uint  flags;
  uint  pad;
};
kernel void copy_ndsr_pre(texture2d<float, access::read> src [[texture(0)]],
                          texture2d<half, access::write> dst [[texture(1)]],
                          constant NdsrPre &p [[buffer(0)]],
                          uint2 gid [[thread_position_in_grid]]) {
  if (gid.x >= p.dst_size.x || gid.y >= p.dst_size.y) return;
  uint2 sc = p.src_off + min(gid, p.content - 1u);
  float4 c = src.read(sc);
  if (p.flags & 1u) c.rgb = c.rgb * abs(c.rgb);
  if (p.flags & 2u) c.rgb = ndsr_srgb_to_linear(c.rgb);
  dst.write(half4(c), gid);
}
// copy_ndsr_post: reads [0, size] from e->out and writes [dst_off, size] directly into out (MTLTextureUsageShaderWrite),
// optional flags bit 2 (2u: srgb_to_linear) or bit 4 (4u: linear_to_srgb). Eliminates Render Pass #2 and works without RenderTarget usage.
struct NdsrPost {
  uint2 dst_off;
  uint2 size;
  uint  flags;
  uint  pad;
};
kernel void copy_ndsr_post(texture2d<float, access::read> src [[texture(0)]],
                           texture2d<float, access::write> dst [[texture(1)]],
                           constant NdsrPost &p [[buffer(0)]],
                           uint2 gid [[thread_position_in_grid]]) {
  if (gid.x >= p.size.x || gid.y >= p.size.y) return;
  float4 c = src.read(gid);
  if (p.flags & 2u) c.rgb = ndsr_srgb_to_linear(c.rgb);
  if (p.flags & 4u) c.rgb = ndsr_linear_to_srgb(c.rgb);
  dst.write(c, p.dst_off + gid);
}
// copy_ndsr_single: single-pass bilinear (DM_NVN_UP_BILINEAR), HDR-safe RCAS (DM_NVN_UP_RCAS),
// or high-bit spatial winners (16u SGSR v1, 32u 5-tap Catmull-Rom, 64u FSR 1.0 EASU) directly into out
// (MTLTextureUsageShaderWrite) with full NDSR color flag support (1u square, 2u srgb_to_linear, 4u linear_to_srgb, 8u RCAS).
struct NdsrSingle {
  float4 src_step;
  float4 clamp_uv;
  float2 inv_src;
  float  sharpness;
  uint   flags;
  uint2  dst_off;
  uint2  dst_size;
};
static inline half3 copy_rcas_tm_h(half3 c) { half3 v = max(c, 0.0h); return v / (1.0h + v); }
static inline float copy_sgsr1_l2(float x) {
  float wa = x - 4.0f;
  float wb = x * wa - wa;
  wa *= wa;
  return wb * wa;
}
static inline float2 copy_sgsr1_wy(float dx, float dy, float c, float std_v) {
  float x = ((dx * dx) + (dy * dy)) * 0.55f + clamp(fabs(c) * std_v, 0.0f, 1.0f);
  float w = copy_sgsr1_l2(x);
  return float2(w, w * c);
}
static inline float copy_tm_y(float3 c) {
  float y = max(dot(c, float3(0.2126f, 0.7152f, 0.0722f)), 0.0f);
  return y / (1.0f + y);
}
static inline void copy_easu_set(thread float2 &dir, thread float &len, float2 pp,
                                 bool biS, bool biT, bool biU, bool biV,
                                 float lA, float lB, float lC, float lD, float lE) {
  float w = 0.0f;
  if (biS) w = (1.0f - pp.x) * (1.0f - pp.y);
  if (biT) w = pp.x * (1.0f - pp.y);
  if (biU) w = (1.0f - pp.x) * pp.y;
  if (biV) w = pp.x * pp.y;
  float dc = lD - lC, cb = lC - lB;
  float lenX = max(fabs(dc), fabs(cb));
  lenX = lenX > 1.0e-5f ? (1.0f / lenX) : 0.0f;
  float dirX = lD - lB;
  dir.x += dirX * w;
  lenX = saturate(fabs(dirX) * lenX);
  lenX *= lenX;
  len += lenX * w;
  float ec = lE - lC, ca = lC - lA;
  float lenY = max(fabs(ec), fabs(ca));
  lenY = lenY > 1.0e-5f ? (1.0f / lenY) : 0.0f;
  float dirY = lE - lA;
  dir.y += dirY * w;
  lenY = saturate(fabs(dirY) * lenY);
  lenY *= lenY;
  len += lenY * w;
}
static inline void copy_easu_tap(thread float3 &aC, thread float &aW, float2 off, float2 dir, float2 len,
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
kernel void copy_ndsr_single(texture2d<float, access::sample> src [[texture(0)]],
                             texture2d<float, access::write> dst [[texture(1)]],
                             constant NdsrSingle &p [[buffer(0)]],
                             uint2 gid [[thread_position_in_grid]]) {
  if (gid.x >= p.dst_size.x || gid.y >= p.dst_size.y) return;
  constexpr sampler s(coord::normalized, filter::linear, address::clamp_to_edge);
  float2 st = clamp(fma(float2(gid) + 0.5f, p.src_step.zw, p.src_step.xy), p.clamp_uv.xy, p.clamp_uv.zw);
  float4 ee = src.sample(s, st * p.inv_src, level(0));
  float3 rgb = ee.rgb;
  if (p.flags & 32u) {
    // 5-Tap Catmull-Rom (MIT, clamped to neighborhood min/max for HDR safety)
    float2 tex_pos1 = floor(st - 0.5f) + 0.5f;
    float2 f = st - tex_pos1;
    float2 w0 = f * (-0.5f + f * (1.0f - 0.5f * f));
    float2 w1 = 1.0f + f * f * (-2.5f + 1.5f * f);
    float2 w2 = f * (0.5f + f * (2.0f - 1.5f * f));
    float2 w3 = f * f * (-0.5f + 0.5f * f);
    float2 w12 = w1 + w2;
    float2 off12 = w2 / max(w12, float2(1.0e-5f));
    float2 t0 = clamp(tex_pos1 - 1.0f, p.clamp_uv.xy, p.clamp_uv.zw) * p.inv_src;
    float2 t3 = clamp(tex_pos1 + 2.0f, p.clamp_uv.xy, p.clamp_uv.zw) * p.inv_src;
    float2 t12 = clamp(tex_pos1 + off12, p.clamp_uv.xy, p.clamp_uv.zw) * p.inv_src;
    float3 c0 = src.sample(s, float2(t12.x, t0.y), level(0)).rgb;
    float3 c1 = src.sample(s, float2(t0.x, t12.y), level(0)).rgb;
    float3 c2 = src.sample(s, float2(t12.x, t12.y), level(0)).rgb;
    float3 c3 = src.sample(s, float2(t3.x, t12.y), level(0)).rgb;
    float3 c4 = src.sample(s, float2(t12.x, t3.y), level(0)).rgb;
    float wsum = (w12.x * w0.y) + (w0.x * w12.y) + (w12.x * w12.y) + (w3.x * w12.y) + (w12.x * w3.y);
    float3 acc = (c0 * (w12.x * w0.y) + c1 * (w0.x * w12.y) + c2 * (w12.x * w12.y)
                + c3 * (w3.x * w12.y) + c4 * (w12.x * w3.y)) / max(wsum, 1.0e-5f);
    float3 mn = min(min(c0, c1), min(c2, min(c3, c4)));
    float3 mx = max(max(c0, c1), max(c2, max(c3, c4)));
    rgb = clamp(acc, mn, mx);
  } else if (p.flags & 16u) {
    // Qualcomm SGSR v1 (BSD-3, 12-tap HDR-safe edge-directed luma reconstruction)
    float2 base_f = floor(st - 0.5f) + 0.5f;
    float2 pl = st - base_f;
    auto ty = [&](float dx, float dy) -> float {
      float2 q = clamp(base_f + float2(dx, dy), p.clamp_uv.xy, p.clamp_uv.zw) * p.inv_src;
      return copy_tm_y(src.sample(s, q, level(0)).rgb);
    };
    float ly0 = ty(0.0f, 0.0f), ly1 = ty(1.0f, 0.0f), ly2 = ty(0.0f, 1.0f), ly3 = ty(1.0f, 1.0f);
    float cy = copy_tm_y(rgb);
    float edge_vote = fabs(ly2 - ly0) + fabs(cy - ly0) + fabs(cy - ly2);
    if (edge_vote > (8.0f / 255.0f)) {
      float u0 = ty(0.0f, -1.0f), u1 = ty(1.0f, -1.0f);
      float d0 = ty(0.0f,  2.0f), d1 = ty(1.0f,  2.0f);
      float l0 = ty(-1.0f, 0.0f), l1 = ty(-1.0f, 1.0f);
      float r0 = ty( 2.0f, 0.0f), r1 = ty( 2.0f, 1.0f);
      float mean = (ly0 + ly1 + ly2 + ly3) * 0.25f;
      float sum = fabs(u0 - mean) + fabs(u1 - mean) + fabs(d0 - mean) + fabs(d1 - mean)
                + fabs(l0 - mean) + fabs(l1 - mean) + fabs(r0 - mean) + fabs(r1 - mean)
                + fabs(ly0 - mean) + fabs(ly1 - mean) + fabs(ly2 - mean) + fabs(ly3 - mean);
      float std_v = 2.181818f / max(sum, 1.0e-5f);
      float2 awy = copy_sgsr1_wy(pl.x,        pl.y + 1.0f, u0 - mean, std_v);
      awy += copy_sgsr1_wy(pl.x - 1.0f, pl.y + 1.0f, u1 - mean, std_v);
      awy += copy_sgsr1_wy(pl.x - 1.0f, pl.y - 2.0f, d1 - mean, std_v);
      awy += copy_sgsr1_wy(pl.x,        pl.y - 2.0f, d0 - mean, std_v);
      awy += copy_sgsr1_wy(pl.x + 1.0f, pl.y,        l0 - mean, std_v);
      awy += copy_sgsr1_wy(pl.x + 1.0f, pl.y - 1.0f, l1 - mean, std_v);
      awy += copy_sgsr1_wy(pl.x,        pl.y,        ly0 - mean, std_v);
      awy += copy_sgsr1_wy(pl.x,        pl.y - 1.0f, ly2 - mean, std_v);
      awy += copy_sgsr1_wy(pl.x - 1.0f, pl.y,        ly1 - mean, std_v);
      awy += copy_sgsr1_wy(pl.x - 1.0f, pl.y - 1.0f, ly3 - mean, std_v);
      awy += copy_sgsr1_wy(pl.x - 2.0f, pl.y,        r0 - mean, std_v);
      awy += copy_sgsr1_wy(pl.x - 2.0f, pl.y - 1.0f, r1 - mean, std_v);
      float fy = clamp(2.0f * (awy.y / max(awy.x, 1.0e-5f)),
                       min(min(ly0, ly1), min(ly2, ly3)) - mean,
                       max(max(ly0, ly1), max(ly2, ly3)) - mean);
      float dy_tm = clamp(fy - (cy - mean), -23.0f / 255.0f, 23.0f / 255.0f);
      float y_new = clamp(cy + dy_tm, 0.0f, 0.999f);
      float ratio = (cy > 1.0e-4f) ? clamp((y_new / max(1.0f - y_new, 1.0e-4f)) / (cy / max(1.0f - cy, 1.0e-4f)), 0.5f, 2.0f) : 1.0f;
      rgb = max(rgb * ratio, float3(0.0f));
    }
  } else if (p.flags & 64u) {
    // AMD FSR 1.0 EASU (MIT, 12-tap directional Lanczos2 with 4-tap min/max HDR clamp)
    float2 pp = st - 0.5f;
    float2 fp = floor(pp);
    pp -= fp;
    auto rd = [&](float dx, float dy) -> float3 {
      float2 q = clamp(fp + 0.5f + float2(dx, dy), p.clamp_uv.xy, p.clamp_uv.zw) * p.inv_src;
      return src.sample(s, q, level(0)).rgb;
    };
    float3 b = rd(0.0f, -1.0f), c = rd(1.0f, -1.0f);
    float3 e = rd(-1.0f, 0.0f), f = rd(0.0f, 0.0f), g = rd(1.0f, 0.0f), h = rd(2.0f, 0.0f);
    float3 i = rd(-1.0f, 1.0f), j = rd(0.0f, 1.0f), k = rd(1.0f, 1.0f), l = rd(2.0f, 1.0f);
    float3 n = rd(0.0f, 2.0f),  o = rd(1.0f, 2.0f);
    float bL = copy_tm_y(b), cL = copy_tm_y(c), eL = copy_tm_y(e), fL = copy_tm_y(f), gL = copy_tm_y(g), hL = copy_tm_y(h);
    float iL = copy_tm_y(i), jL = copy_tm_y(j), kL = copy_tm_y(k), lL = copy_tm_y(l), nL = copy_tm_y(n), oL = copy_tm_y(o);
    float2 dir = float2(0.0f);
    float len = 0.0f;
    copy_easu_set(dir, len, pp, true, false, false, false, bL, eL, fL, gL, jL);
    copy_easu_set(dir, len, pp, false, true, false, false, cL, fL, gL, hL, kL);
    copy_easu_set(dir, len, pp, false, false, true, false, fL, iL, jL, kL, nL);
    copy_easu_set(dir, len, pp, false, false, false, true, gL, jL, kL, lL, oL);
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
    copy_easu_tap(aC, aW, float2( 0.0f, -1.0f) - pp, dir, len2, lob, clp, b);
    copy_easu_tap(aC, aW, float2( 1.0f, -1.0f) - pp, dir, len2, lob, clp, c);
    copy_easu_tap(aC, aW, float2(-1.0f,  1.0f) - pp, dir, len2, lob, clp, i);
    copy_easu_tap(aC, aW, float2( 0.0f,  1.0f) - pp, dir, len2, lob, clp, j);
    copy_easu_tap(aC, aW, float2( 0.0f,  0.0f) - pp, dir, len2, lob, clp, f);
    copy_easu_tap(aC, aW, float2(-1.0f,  0.0f) - pp, dir, len2, lob, clp, e);
    copy_easu_tap(aC, aW, float2( 1.0f,  1.0f) - pp, dir, len2, lob, clp, k);
    copy_easu_tap(aC, aW, float2( 2.0f,  1.0f) - pp, dir, len2, lob, clp, l);
    copy_easu_tap(aC, aW, float2( 2.0f,  0.0f) - pp, dir, len2, lob, clp, h);
    copy_easu_tap(aC, aW, float2( 1.0f,  0.0f) - pp, dir, len2, lob, clp, g);
    copy_easu_tap(aC, aW, float2( 1.0f,  2.0f) - pp, dir, len2, lob, clp, o);
    copy_easu_tap(aC, aW, float2( 0.0f,  2.0f) - pp, dir, len2, lob, clp, n);
    rgb = clamp(aC / max(aW, 1.0e-5f), min4, max4);
  }
  if (p.flags & 8u) {
    half3 e = half3(rgb);
    half3 b = half3(src.sample(s, clamp(st + float2( 0.0f, -1.0f), p.clamp_uv.xy, p.clamp_uv.zw) * p.inv_src, level(0)).rgb);
    half3 h = half3(src.sample(s, clamp(st + float2( 0.0f,  1.0f), p.clamp_uv.xy, p.clamp_uv.zw) * p.inv_src, level(0)).rgb);
    half3 d = half3(src.sample(s, clamp(st + float2(-1.0f,  0.0f), p.clamp_uv.xy, p.clamp_uv.zw) * p.inv_src, level(0)).rgb);
    half3 f = half3(src.sample(s, clamp(st + float2( 1.0f,  0.0f), p.clamp_uv.xy, p.clamp_uv.zw) * p.inv_src, level(0)).rgb);
    half3 bm = copy_rcas_tm_h(b), hm = copy_rcas_tm_h(h), dm = copy_rcas_tm_h(d), fm = copy_rcas_tm_h(f), em = copy_rcas_tm_h(e);
    half3 mn4_m = min(min(bm, dm), min(fm, hm)), mx4_m = max(max(bm, dm), max(fm, hm));
    half3 hitMin = min(mn4_m, em) / fma(4.0h, mx4_m, 1.0e-4h);
    half3 hitMax = (1.0h - max(mx4_m, em)) / fma(4.0h, mn4_m, -4.0h - 1.0e-4h);
    half3 lobe3 = max(-hitMin, hitMax);
    half lobe = max(half(-FSR_RCAS_LIMIT), min(max(lobe3.r, max(lobe3.g, lobe3.b)), 0.0h)) * half(p.sharpness);
    half inv_den = 1.0h / fma(4.0h, lobe, 1.0h);
    half3 out_rgb = fma(lobe, b + d + f + h, e) * inv_den;
    half3 mn4 = min(min(b, d), min(f, h)), mx4 = max(max(b, d), max(f, h));
    rgb = float3(clamp(out_rgb, min(mn4, e), max(mx4, e)));
  }
  if (p.flags & 1u) rgb = rgb * abs(rgb);
  if (p.flags & 2u) rgb = ndsr_srgb_to_linear(rgb);
  if (p.flags & 4u) rgb = ndsr_linear_to_srgb(rgb);
  dst.write(float4(rgb, ee.a), p.dst_off + gid);
}

// ---- Qualcomm SGSR v2 (2-Pass TBDR TAAU, BSD-3-Clause) & FFX Auto-Reactive Mask (MIT) ----
struct Sgsr2Params {
  uint2  render_size;
  uint2  display_size;
  uint2  col_off;
  uint2  dep_off;
  uint2  mv_off;
  uint2  dst_off;
  float2 inv_render;
  float2 inv_display;
  float2 jitter;
  float2 mv_scale;
  uint   flags;          // bit 0: reset, bit 1: depth_reversed, bit 2: root_in, bit 3: enc_out_srgb, bit 4: has_reactive
  float  reactive_scale;
  float2 react_uv_off;
  float2 react_uv_scale;
};

kernel void ffx_auto_reactive(texture2d<float, access::read> prev_col [[texture(0)]],
                              texture2d<float, access::read> curr_col [[texture(1)]],
                              texture2d<half, access::write> reactive_out [[texture(2)]],
                              constant Sgsr2Params &p [[buffer(0)]],
                              uint2 gid [[thread_position_in_grid]]) {
  if (gid.x >= p.render_size.x || gid.y >= p.render_size.y) return;
  float3 prev_c = prev_col.read(gid).rgb;
  float3 curr_c = curr_col.read(p.col_off + gid).rgb;
  float3 pm = max(prev_c, float3(0.0f)) / (1.0f + max(prev_c, float3(0.0f)));
  float3 cm = max(curr_c, float3(0.0f)) / (1.0f + max(curr_c, float3(0.0f)));
  float3 diff = fabs(cm - pm);
  float max_diff = max(diff.r, max(diff.g, diff.b));
  float luma_diff = dot(diff, float3(0.2126f, 0.7152f, 0.0722f));
  float r = saturate((max_diff * 0.7f + luma_diff * 0.3f) * p.reactive_scale);
  r = smoothstep(0.04f, 0.35f, r);
  reactive_out.write(half4(half(r), 0.0h, 0.0h, 1.0h), gid);
}

kernel void sgsr2_convert(texture2d<float, access::read> col_in [[texture(0)]],
                          depth2d<float, access::read> dep_in [[texture(1)]],
                          texture2d<float, access::read> mv_in [[texture(2)]],
                          texture2d<half, access::write> mdca_out [[texture(3)]],
                          texture2d<half, access::write> ycocg_out [[texture(4)]],
                          constant Sgsr2Params &p [[buffer(0)]],
                          uint2 gid [[thread_position_in_grid]]) {
  if (gid.x >= p.render_size.x || gid.y >= p.render_size.y) return;
  int iw = int(p.render_size.x), ih = int(p.render_size.y);
  int2 c = int2(gid);
  bool rev = (p.flags & 2u) != 0u;
  float best_d = rev ? -1.0f : 2.0f;
  int2 fg_pos = c;
  float d_center = dep_in.read(p.dep_off + gid);
  float d_diff = 0.0f;
  for (int dy = -1; dy <= 1; dy++) {
    for (int dx = -1; dx <= 1; dx++) {
      int2 q = clamp(c + int2(dx, dy), int2(0), int2(iw - 1, ih - 1));
      float dv = dep_in.read(p.dep_off + uint2(q));
      bool closer = rev ? (dv > best_d) : (dv < best_d);
      if (closer) { best_d = dv; fg_pos = q; }
      d_diff += fabs(dv - d_center);
    }
  }
  float2 mv = mv_in.read(p.mv_off + uint2(fg_pos)).xy * p.mv_scale;
  float fg_norm = rev ? max(1.0f - best_d, 0.05f) : max(best_d, 0.05f);
  float depth_sep = 1.37e-5f * 1.2f * length(float2(p.render_size)) * fg_norm;
  float depthclip = saturate(1.0f - saturate(depth_sep / (d_diff * 0.125f + 1.0e-6f)));
  float4 col4 = col_in.read(p.col_off + gid);
  float3 rgb = col4.rgb;
  if (p.flags & 4u) rgb = rgb * abs(rgb);
  rgb = max(rgb, float3(0.0f));
  float cmax = max(max(rgb.r, rgb.g), rgb.b) + 1.0f;
  float3 tm = rgb / cmax;
  float y  = 0.25f * (tm.r + 2.0f * tm.g + tm.b);
  float co = 0.5f * (tm.r - tm.b) + 0.5f;
  float cg = 0.25f * (-tm.r + 2.0f * tm.g - tm.b) + 0.5f;
  ycocg_out.write(half4(half(y), half(co), half(cg), half(col4.a)), gid);
  mdca_out.write(half4(half(mv.x), half(mv.y), half(depthclip), half(cmax)), gid);
}

static inline float3 copy_ycocg_to_rgb(float3 ycc) {
  float y = ycc.x, co = ycc.y - 0.5f, cg = ycc.z - 0.5f;
  return float3(y + co - cg, y + cg, y - co - cg);
}

kernel void sgsr2_upscale(texture2d<half, access::sample> ycocg_cur [[texture(0)]],
                          texture2d<half, access::sample> mdca_cur [[texture(1)]],
                          texture2d<float, access::sample> hist_in [[texture(2)]],
                          texture2d<half, access::sample> reactive_in [[texture(3)]],
                          texture2d<float, access::write> hist_out [[texture(4)]],
                          texture2d<float, access::write> out_col [[texture(5)]],
                          constant Sgsr2Params &p [[buffer(0)]],
                          uint2 gid [[thread_position_in_grid]]) {
  if (gid.x >= p.display_size.x || gid.y >= p.display_size.y) return;
  constexpr sampler s_lin(coord::normalized, filter::linear, address::clamp_to_edge);
  float2 uv = (float2(gid) + 0.5f) * p.inv_display;
  float2 ren_pos = uv * float2(p.render_size) - 0.5f + p.jitter;
  int2 base = int2(rint(ren_pos));
  int2 rlim = int2(p.render_size) - 1;
  float3 m1 = float3(0.0f), m2 = float3(0.0f), up_ycc = float3(0.0f);
  float wsum = 0.0f, alpha_acc = 0.0f;
  for (int dy = -1; dy <= 1; dy++) {
    for (int dx = -1; dx <= 1; dx++) {
      int2 q = clamp(base + int2(dx, dy), int2(0), rlim);
      float2 quv = (float2(q) + 0.5f) * p.inv_render;
      float4 s4 = float4(ycocg_cur.sample(s_lin, quv, level(0)));
      float3 ycc = s4.xyz;
      m1 += ycc;
      m2 += ycc * ycc;
      float2 d = float2(q) - ren_pos;
      float w = fast::exp(-2.2f * dot(d, d));
      up_ycc += ycc * w;
      alpha_acc += s4.w * w;
      wsum += w;
    }
  }
  up_ycc /= max(wsum, 1.0e-5f);
  float out_a = alpha_acc / max(wsum, 1.0e-5f);
  float3 cur_tm = max(copy_ycocg_to_rgb(up_ycc), float3(0.0f));
  float cur_tm_max = max(max(cur_tm.r, cur_tm.g), cur_tm.b);
  float3 cur_rgb = cur_tm / max(1.0f - cur_tm_max, 1.0e-4f);
  float3 out_rgb = cur_rgb;
  if ((p.flags & 1u) == 0u) {
    float4 mdca = float4(mdca_cur.sample(s_lin, uv, level(0)));
    float2 mv_uv = mdca.xy * p.inv_render;
    float depthclip = mdca.z;
    float2 react_uv = p.react_uv_off + uv * p.react_uv_scale;
    float reactive = ((p.flags & 16u) != 0u) ? float(reactive_in.sample(s_lin, react_uv, level(0)).x) : 0.0f;
    float2 hist_uv = uv + mv_uv;
    bool in_bounds = hist_uv.x >= 0.0f && hist_uv.x <= 1.0f && hist_uv.y >= 0.0f && hist_uv.y <= 1.0f;
    float3 hist_rgb = in_bounds ? max(hist_in.sample(s_lin, hist_uv, level(0)).rgb, float3(0.0f)) : cur_rgb;
    float3 mu = m1 * (1.0f / 9.0f);
    float3 sigma = sqrt(max(m2 * (1.0f / 9.0f) - mu * mu, float3(0.0f)));
    float gamma = mix(1.15f, 0.55f, max(depthclip, reactive));
    float3 box_min = mu - gamma * sigma;
    float3 box_max = mu + gamma * sigma;
    float hmax = max(max(hist_rgb.r, hist_rgb.g), hist_rgb.b) + 1.0f;
    float3 htm = hist_rgb / hmax;
    float3 hycc = float3(0.25f * (htm.r + 2.0f * htm.g + htm.b),
                         0.5f * (htm.r - htm.b) + 0.5f,
                         0.25f * (-htm.r + 2.0f * htm.g - htm.b) + 0.5f);
    hycc = clamp(hycc, box_min, box_max);
    float3 hrgb_tm = max(copy_ycocg_to_rgb(hycc), float3(0.0f));
    float htm_max = max(max(hrgb_tm.r, hrgb_tm.g), hrgb_tm.b);
    float3 clamped_hist = hrgb_tm / max(1.0f - htm_max, 1.0e-4f);
    float alpha = in_bounds ? mix(0.14f, 0.88f, max(depthclip * 0.7f, reactive)) : 1.0f;
    out_rgb = mix(clamped_hist, cur_rgb, alpha);
  }
  hist_out.write(float4(out_rgb, 1.0f), gid);
  float3 final_rgb = (p.flags & 8u) ? ndsr_linear_to_srgb(out_rgb) : out_rgb;
  out_col.write(float4(final_rgb, out_a), p.dst_off + gid);
}
struct D { float d [[depth(any)]]; };
fragment D fsd(V in [[stage_in]], depth2d<float> t [[texture(0)]], sampler s [[sampler(0)]], constant float4 *p [[buffer(0)]]) {
  float2 st = p[0].xy + (in.p.xy - p[1].xy) * p[0].zw; D o; o.d = t.read(uint2(st)); return o; }
struct DS { float d [[depth(any)]]; uint s [[stencil]]; };
fragment DS fsds(V in [[stage_in]], depth2d<float> t [[texture(0)]], texture2d<uint> ts [[texture(1)]], constant float4 *p [[buffer(0)]]) {
  float2 st = p[0].xy + (in.p.xy - p[1].xy) * p[0].zw; DS o; o.d = t.read(uint2(st)); o.s = ts.read(uint2(st)).r; return o; }
// Depth into a float colour's first channel, a float colour's first channel into depth, and integer texels read as they are, unfiltered (copy_t2t_draw's t2t_kind; ported from S2Arm c5eb1fd7)
fragment float4 fsdc(V in [[stage_in]], depth2d<float> t [[texture(0)]], constant float4 *p [[buffer(0)]]) {
  float2 st = p[0].xy + (in.p.xy - p[1].xy) * p[0].zw; return float4(t.read(uint2(st)), 0, 0, 1); }
fragment D fscd(V in [[stage_in]], texture2d<float> t [[texture(0)]], constant float4 *p [[buffer(0)]]) {
  float2 st = p[0].xy + (in.p.xy - p[1].xy) * p[0].zw; D o; o.d = t.read(uint2(st)).r; return o; }
fragment uint4 fsu(V in [[stage_in]], texture2d<uint> t [[texture(0)]], constant float4 *p [[buffer(0)]]) {
  float2 st = p[0].xy + (in.p.xy - p[1].xy) * p[0].zw; return t.read(uint2(st)); }
fragment int4 fsi(V in [[stage_in]], texture2d<int> t [[texture(0)]], constant float4 *p [[buffer(0)]]) {
  float2 st = p[0].xy + (in.p.xy - p[1].xy) * p[0].zw; return t.read(uint2(st)); }
