// Texture copies drawn as a render pass: colour, depth and stencil (nvn_mtl.m copy_t2t_draw)
#include <metal_stdlib>
using namespace metal;
struct V { float4 p [[position]]; };
vertex V vs(uint id [[vertex_id]]) { float2 uv = float2((id << 1) & 2, id & 2); V o; o.p = float4(uv * float2(2, -2) + float2(-1, 1), 0, 1); return o; }
// p[0] = source origin (texels) + source texels per destination texel, p[1] = destination origin + source level size, p[2] = the lowest and highest source coordinates
// sampled (COPY_T2T_EDGE: the source region's first and last texel centres, so a band of the destination past the region repeats its last column and row; else unbounded)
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
// copy_ndsr_single: single-pass bilinear (DM_NVN_UP_BILINEAR) or HDR-safe RCAS (DM_NVN_UP_RCAS) directly into out (MTLTextureUsageShaderWrite)
// with full NDSR color flag support (1u square, 2u srgb_to_linear, 4u linear_to_srgb, 8u RCAS).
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
kernel void copy_ndsr_single(texture2d<float, access::sample> src [[texture(0)]],
                             texture2d<float, access::write> dst [[texture(1)]],
                             constant NdsrSingle &p [[buffer(0)]],
                             uint2 gid [[thread_position_in_grid]]) {
  if (gid.x >= p.dst_size.x || gid.y >= p.dst_size.y) return;
  constexpr sampler s(coord::normalized, filter::linear, address::clamp_to_edge);
  float2 st = clamp(fma(float2(gid) + 0.5f, p.src_step.zw, p.src_step.xy), p.clamp_uv.xy, p.clamp_uv.zw);
  float4 ee = src.sample(s, st * p.inv_src, level(0));
  float3 rgb = ee.rgb;
  if (p.flags & 8u) {
    half3 e = half3(rgb);
    half3 b = half3(src.sample(s, clamp(st + float2( 0.0f, -1.0f), p.clamp_uv.xy, p.clamp_uv.zw) * p.inv_src, level(0)).rgb);
    half3 h = half3(src.sample(s, clamp(st + float2( 0.0f,  1.0f), p.clamp_uv.xy, p.clamp_uv.zw) * p.inv_src, level(0)).rgb);
    half3 d = half3(src.sample(s, clamp(st + float2(-1.0f,  0.0f), p.clamp_uv.xy, p.clamp_uv.zw) * p.inv_src, level(0)).rgb);
    half3 f = half3(src.sample(s, clamp(st + float2( 1.0f,  0.0f), p.clamp_uv.xy, p.clamp_uv.zw) * p.inv_src, level(0)).rgb);
    half3 bm = copy_rcas_tm_h(b), hm = copy_rcas_tm_h(h), dm = copy_rcas_tm_h(d), fm = copy_rcas_tm_h(f), em = copy_rcas_tm_h(e);
    half3 mn4_m = min(min(bm, dm), min(fm, hm)), mx4_m = max(max(bm, dm), max(fm, hm));
    half3 hitMin = min(mn4_m, em) / fma(4.0h, mx4_m, 1e-4h);
    half3 hitMax = (1.0h - max(mx4_m, em)) / fma(4.0h, mn4_m, -4.0h - 1e-4h);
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
