// Texture copies drawn as a render pass: colour, depth and stencil (nvn_mtl.m copy_t2t_draw)
#include <metal_stdlib>
using namespace metal;
struct V { float4 p [[position]]; };
vertex V vs(uint id [[vertex_id]]) { float2 uv = float2((id << 1) & 2, id & 2); V o; o.p = float4(uv * float2(2, -2) + float2(-1, 1), 0, 1); return o; }
// p[0] = source origin (texels) + source texels per destination texel, p[1] = destination origin + source level size
fragment float4 fs(V in [[stage_in]], texture2d<float> t [[texture(0)]], sampler s [[sampler(0)]], constant float4 *p [[buffer(0)]]) {
  float2 st = p[0].xy + (in.p.xy - p[1].xy) * p[0].zw; return t.sample(s, st / p[1].zw, level(0)); }
// DLSS's alpha-only pass: p[2] bounds the input content's texel centers. Clamp before sampling so padding around a dynamic or offset input never contributes alpha.
fragment float4 fsa(V in [[stage_in]], texture2d<float> t [[texture(0)]], sampler s [[sampler(0)]], constant float4 *p [[buffer(0)]]) {
  float2 st = p[0].xy + (in.p.xy - p[1].xy) * p[0].zw; st = clamp(st, p[2].xy, p[2].zw); return float4(0, 0, 0, t.sample(s, st / p[1].zw, level(0)).a); }
// fs with each colour channel squared, keeping its sign: c * |c| (COPY_T2T_SQUARE: an upscaler's square-rooted input into linear colour, up_mfx_encode)
fragment float4 fsq(V in [[stage_in]], texture2d<float> t [[texture(0)]], sampler s [[sampler(0)]], constant float4 *p [[buffer(0)]]) {
  float2 st = p[0].xy + (in.p.xy - p[1].xy) * p[0].zw; float4 c = t.sample(s, st / p[1].zw, level(0)); return float4(c.rgb * abs(c.rgb), c.a); }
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
