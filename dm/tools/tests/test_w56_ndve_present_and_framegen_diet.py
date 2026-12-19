"""Wave 56 Track 4 (W56-4): NDVE ANE Scene-Cut Ghosting/Race Fix & Barrier Diet,
present.metal Bit-Exact Highlight Gate & 128-Lane MPP Head, framegen.metal TG-SRAM/Atomic Diet
& nvn_framegen.inc / nvn_autohdr.inc Alignment/Barrier Diet.

Cross-platform static checks (Windows + macOS):
  - Pure LF (CR == 0) in all 6 owned files.
  - Zero unsuffixed floating-point literals and zero legacy pow() calls in present.metal.
  - Zero new DM_* env switches across nvn_ndve.inc, nvn_autohdr.inc, and nvn_framegen.inc.
  - All W47/W48/W50/W51/W52/W53/W54/W55 static symbols and entrypoints preserved.
  - nvn_ndve.inc: zero-filled ane_out on alloc, slot != done scene-cut/race fix, target == rgba
    intra-encoder barrier gate, sin-gated mfx_order(), removal of 5 duplicate ResourceAlias end
    barriers before enc_c_end(ce), and Device visibility on private-scratch intra-encoder barriers.
  - nvn_autohdr.inc: 64 B alignment rounding for g_ah_ane_out, g_ah_ane_zc_hits telemetry, and
    weak-guarded nvn_ane_eval_f16_zero_copy / nvn_ane_eval_f16 fallback.
  - nvn_framegen.inc: 64 B alignment rounding (194,432 B) for g_fg_ane_out, Device visibility on
    standalone g_fg_out / g_fg_win end barriers, and busy-guarded fg_link_release ANE buffer drop.
  - present.metal: ah_srgb_to_p3_exp polynomial EOTF, bit-exact dark/midtone & peak<=1 early-out
    before gain_tex.gather() in auto_hdr_neural_p3, and 128-lane parallel c3 head + fast::exp in
    autohdr_mpp_gain.
  - framegen.metal: 18x18 TG-SRAM staging in fg_ane_pack_l1 & fg_ane_unpack_m1 (with exact
    non-16x16 fallbacks), zero-MV duplicate 9-tap SAD skip, 8->1 TG-level atomic reduction via
    sh[8][4], and fast::exp in fg_mpp_flow_l1 & fg_ane_unpack_m1.

Darwin-native Metal 4 GPU tests (MTL_DEBUG_LAYER=1, skipped cleanly on non-Darwin):
  1. present.metal & framegen.metal compile cleanly with -std=metal4.1 -mmacosx-version-min=27.0
     with 0 warnings.
  2. auto_hdr_neural_p3 bit-exact dark/midtone & peak==1.0 parity (0.0 diff vs poly-no-early-out),
     full-frame PSNR > 75 dB vs Wave 55 powr reference, plus 1080p GPU timing speedup.
  3. autohdr_mpp_gain 128-lane simd_shuffle_xor + fast::exp parity vs Wave 55 64-lane exp()
     reference (max_abs_diff < 1e-3).
  4. fg_ane_pack_l1 (16x16 TG-SRAM + 8x8 fallback) and fg_ane_unpack_m1 (16x16 TG-SRAM + sh[8][4]
     TG atomics + zero-MV skip + 8x8 fallback) parity vs Wave 55 scalar reference
     (max_abs_diff < 1e-3, exact atomic counter match) plus GPU timing.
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
GFX_TESTS_DIR = REPO_ROOT / "dm" / "gfx" / "tests"

NDVE_INC = NVN_DIR / "nvn_ndve.inc"
AUTOHDR_INC = NVN_DIR / "nvn_autohdr.inc"
FRAMEGEN_INC = NVN_DIR / "nvn_framegen.inc"
PRESENT_METAL = MSL_DIR / "present.metal"
FRAMEGEN_METAL = MSL_DIR / "framegen.metal"
THIS_TEST = Path(__file__).resolve()


def _strip_c_comments(text: str) -> str:
    out: list[str] = []
    i, n = 0, len(text)
    while i < n:
        c = text[i]
        if c == "/" and i + 1 < n and text[i + 1] == "/":
            j = text.find("\n", i)
            i = n if j < 0 else j
        elif c == "/" and i + 1 < n and text[i + 1] == "*":
            j = text.find("*/", i + 2)
            end = n if j < 0 else j + 2
            out.append("\n" * text[i:end].count("\n"))
            i = end
        else:
            out.append(c)
            i += 1
    return "".join(out)


def _extract_fn_body(src: str, sig_prefix: str) -> str:
    idx = src.find(sig_prefix)
    assert idx >= 0, f"Function not found: {sig_prefix}"
    brace = src.find("{", idx)
    assert brace >= 0, f"Opening brace not found for: {sig_prefix}"
    depth = 0
    for i in range(brace, len(src)):
        if src[i] == "{":
            depth += 1
        elif src[i] == "}":
            depth -= 1
            if depth == 0:
                return src[idx : i + 1]
    raise AssertionError(f"Unclosed braces in {sig_prefix}")


W55_REF_MSL = r"""
#include <metal_stdlib>
#include <MetalPerformancePrimitives/MetalPerformancePrimitives.h>
#if __METAL_VERSION__ >= 400 && __has_include(<MetalPerformancePrimitives/MPPTensorOpsConvolution2d.h>)
#include <MetalPerformancePrimitives/MPPTensorOpsConvolution2d.h>
#endif
using namespace metal;

struct V { float4 p [[position]]; float2 uv; };
struct Sharp { float4 rect; float4 edge; float4 k; };
struct AutoHdrParams {
    float4 crop;
    float4 clamp_uv;
    uint gw, gh;
    uint ml_stride;
    uint flags;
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

vertex V vs_ref(uint id [[vertex_id]]) {
    float2 uv = float2((id << 1) & 2, id & 2);
    V o;
    o.p = float4(uv * float2(2.0f, -2.0f) + float2(-1.0f, 1.0f), 0.0f, 1.0f);
    o.uv = uv;
    return o;
}

static inline float3 srgb_to_linear_ref(float3 c) {
    c = max(c, 0.0f);
    return select(powr(fma(c, 1.0f / 1.055f, 0.055f / 1.055f), 2.4f), c * (1.0f / 12.92f), c <= 0.04045f);
}

static inline float3 srgb_to_linear_poly_ref(float3 c) {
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

static inline float3 rec709_to_p3_ref(float3 c) {
    return float3(
        0.8224621f * c.r + 0.1775380f * c.g,
        0.0331941f * c.r + 0.9668058f * c.g,
        0.0170827f * c.r + 0.0723974f * c.g + 0.9105199f * c.b);
}

static inline float ah_p3_luma_ref(float3 p3) {
    return dot(p3, float3(0.2289746f, 0.6917385f, 0.0792869f));
}

static inline float3 edr_soft_clip_ref(float3 p3, float headroom) {
    float peak = max(headroom, 1.0f);
    float Y = dot(p3, float3(0.2289746f, 0.6917385f, 0.0792869f));
    float knee = 0.80f * peak;
    if (Y <= knee || Y <= 1e-6f) return p3;
    float excess = Y - knee;
    float span = max(peak - knee, 1e-4f);
    float Y_out = knee + span * (excess / (excess + span));
    return p3 * (Y_out / Y);
}

static float3 auto_hdr_neural_p3_no_eo(float3 rgb, float2 screen_uv, float rect_h, float mode_hr, texture2d<half> gain_tex, bool use_poly) {
    float3 lin = use_poly ? srgb_to_linear_poly_ref(rgb) : srgb_to_linear_ref(rgb);
    float3 p3 = max(mix(rec709_to_p3_ref(lin), lin, 0.20f), 0.0f);
    float peak = clamp(mode_hr, 1.0f, 3.5f);
    float y_cur = ah_p3_luma_ref(p3);
    float2 g_sz = float2(gain_tex.get_width(), gain_tex.get_height());
    float2 half_texel = 0.5f / g_sz;
    float2 g_uv = clamp(float2(screen_uv.x, rect_h < 0.0f ? (1.0f - screen_uv.y) : screen_uv.y),
                        half_texel, 1.0f - half_texel);
    constexpr sampler s_clamp(coord::normalized, address::clamp_to_edge, filter::nearest);
    half4 g_val = gain_tex.gather(s_clamp, g_uv, int2(0), component::x);
    half4 g_ref = gain_tex.gather(s_clamp, g_uv, int2(0), component::y);
    half2 f = half2(fract(max(g_uv * g_sz - 0.5f, 0.0f)));
    half4 ws = half4((1.0h - f.x) * f.y, f.x * f.y, f.x * (1.0h - f.y), (1.0h - f.x) * (1.0h - f.y));
    half4 wr = exp2(-abs(half(y_cur) - g_ref) * 16.0h);
    half4 w = ws * wr;
    half g_norm = saturate(dot(w, g_val) / max(w.x + w.y + w.z + w.w, 1e-4h));
    float max_c = max(p3.r, max(p3.g, p3.b));
    float y_eff = max(y_cur, 0.72f * max_c);
    float t_sh = saturate(fma(y_eff, 1.0f / 0.44f, -0.52f / 0.44f));
    float px_gate = t_sh * t_sh;
    float boost = fma(peak - 1.0f, float(g_norm) * px_gate, 1.0f);
    return edr_soft_clip_ref(p3 * boost, peak);
}

fragment float4 fs_edr_neural_w55_ref(
    V in [[stage_in]],
    texture2d<float> t [[texture(0)]],
    texture2d<half> gain_tex [[texture(1)]],
    sampler s [[sampler(0)]],
    constant Sharp& c [[buffer(0)]]) {
    float2 uv = clamp(in.uv * c.rect.zw + c.rect.xy, c.edge.xy, c.edge.zw);
    float4 col = t.sample(s, uv);
    return float4(auto_hdr_neural_p3_no_eo(col.rgb, in.uv, c.rect.w, c.k.w, gain_tex, false), 1.0f);
}

fragment float4 fs_edr_neural_poly_no_eo(
    V in [[stage_in]],
    texture2d<float> t [[texture(0)]],
    texture2d<half> gain_tex [[texture(1)]],
    sampler s [[sampler(0)]],
    constant Sharp& c [[buffer(0)]]) {
    float2 uv = clamp(in.uv * c.rect.zw + c.rect.xy, c.edge.xy, c.edge.zw);
    float4 col = t.sample(s, uv);
    return float4(auto_hdr_neural_p3_no_eo(col.rgb, in.uv, c.rect.w, c.k.w, gain_tex, true), 1.0f);
}

#if __METAL_VERSION__ >= 400 && __has_include(<MetalPerformancePrimitives/MPPTensorOpsConvolution2d.h>)
kernel void autohdr_mpp_gain_w55_ref(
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

    threadgroup half4 tg_feat[16][16];
    threadgroup half in_tg[18 * 16 * 6];
    threadgroup half h1_tg[16 * 16 * 16];
    threadgroup half h2_tg[12 * 16 * 16];
    threadgroup half tg_c1b[16];
    threadgroup half tg_head_w[50];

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

    auto t_in = tensor<threadgroup half, dextents<int, 4>, tensor_inline>(in_tg, dextents<int, 4>(6, 16, 14, 1));
    auto t_w1 = tensor<device half, dextents<int, 4>, tensor_inline>(w_buf, dextents<int, 4>(16, 6, 3, 3));
    auto t_h1 = tensor<threadgroup half, dextents<int, 4>, tensor_inline>(h1_tg, dextents<int, 4>(16, 16, 12, 1));
    constexpr auto desc1 = mpp::tensor_ops::convolution2d_descriptor(
        int4(16, 16, 12, 1), int4(6, 16, 14, 1), int2(3, 3),
        mpp::tensor_ops::convolution2d_activation_layout::nhwc,
        mpp::tensor_ops::convolution2d_weights_layout::hwio,
        int2(1, 1), int2(1, 1), 1, true, mpp::tensor_ops::convolution2d_descriptor::mode::multiply);
    mpp::tensor_ops::convolution2d<desc1, execution_simdgroups<4>> op1;
    op1.set_offsets(int2(1, 1));
    op1.run(t_in, t_w1, t_h1);
    threadgroup_barrier(mem_flags::mem_threadgroup);

    for (uint idx = li; idx < 16u * 16u * 16u; idx += 128u) {
        uint p_idx = idx >> 4u;
        uint ch = idx & 15u;
        uint ly = p_idx >> 4u;
        uint lx = p_idx & 15u;
        int gx = tx0 - 2 + int(lx);
        int gy = ty0 - 2 + int(ly);
        if (lx < 12u && ly < 12u && gx >= 0 && gx < iw && gy >= 0 && gy < ih) {
            float v = float(h1_tg[idx]) + float(tg_c1b[ch]);
            h1_tg[idx] = half(v / (1.0f + exp(-v)));
        } else {
            h1_tg[idx] = 0.0h;
        }
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    auto t_w2 = tensor<device half, dextents<int, 4>, tensor_inline>(w_buf + 880u, dextents<int, 4>(16, 16, 3, 3));
    auto t_h2 = tensor<threadgroup half, dextents<int, 4>, tensor_inline>(h2_tg, dextents<int, 4>(16, 8, 8, 1));
    constexpr auto desc2 = mpp::tensor_ops::convolution2d_descriptor(
        int4(16, 8, 8, 1), int4(16, 16, 12, 1), int2(3, 3),
        mpp::tensor_ops::convolution2d_activation_layout::nhwc,
        mpp::tensor_ops::convolution2d_weights_layout::hwio,
        int2(1, 1), int2(2, 2), 1, true, mpp::tensor_ops::convolution2d_descriptor::mode::multiply);
    mpp::tensor_ops::convolution2d<desc2, execution_simdgroups<4>> op2;
    op2.set_offsets(int2(2, 2));
    op2.run(t_h1, t_w2, t_h2);
    threadgroup_barrier(mem_flags::mem_threadgroup);

    if (li < 64u) {
        uint lx = li & 7u;
        uint ly = li >> 3u;
        int gx = tx0 + int(lx);
        int gy = ty0 + int(ly);
        if (gx < iw && gy < ih) {
            uint h_base = (ly * 8u + lx) * 16u;
            float acc0 = float(tg_head_w[48u]);
            float acc1 = float(tg_head_w[49u]);
            for (uint ch = 0u; ch < 16u; ch++) {
                float v = float(h2_tg[h_base + ch]) + float(tg_head_w[ch]);
                float act = v / (1.0f + exp(-v));
                acc0 = fma(act, float(tg_head_w[16u + ch]), acc0);
                acc1 = fma(act, float(tg_head_w[32u + ch]), acc1);
            }
            float g_mag = 1.0f / (1.0f + exp(-clamp(acc0, -8.0f, 8.0f)));
            float em_p = 1.0f / (1.0f + exp(-clamp(acc1, -8.0f, 8.0f)));
            half4 fc = tg_feat[ly + 4u][lx + 4u];
            float y_peak = max(float(fc.y), fma(0.75f, float(fc.z), float(fc.x)));
            float floor_gate = saturate((y_peak - 0.35f) * 3.0f);
            uint in_base = ((ly + 3u) * 16u + (lx + 3u)) * 6u;
            float ctx_gate = saturate(fma(float(in_tg[in_base + 4u]), 5.0f, 1.25f));
            half g_raw = half(saturate(g_mag * em_p * floor_gate * ctx_gate));
            gain_raw.write(half4(g_raw, fc.y, 0.0h, 0.0h), uint2(uint(gx), uint(gy)));
        }
    }
}
#endif

struct FgMeParams {
    uint w0, h0, iw, ih, cw, ch, dox, doy, dep_w, dep_h, rev, has_prev_m2;
    uint ml_in_stride, ml_out_stride, w1, h1;
    float pyr_u0, pyr_v0, pyr_du, pyr_dv, pyr_umin, pyr_vmin, pyr_umax, pyr_vmax;
};
struct FgMeStatMut {
    atomic_uint sum_sad;
    atomic_uint hi_cnt;
    atomic_uint total_cnt;
    uint cut;
    atomic_uint nz_cnt;
    uint pad0;
    uint pad1;
    uint pad2;
};

static inline void fg_load3x3_ref(
    texture2d<half, access::read> tex, int2 p, int w, int h,
    thread half3 &r0, thread half3 &r1, thread half3 &r2) {
    uint x0 = uint(clamp(p.x - 1, 0, w - 1));
    uint x1 = uint(clamp(p.x,     0, w - 1));
    uint x2 = uint(clamp(p.x + 1, 0, w - 1));
    uint y0 = uint(clamp(p.y - 1, 0, h - 1));
    uint y1 = uint(clamp(p.y,     0, h - 1));
    uint y2 = uint(clamp(p.y + 1, 0, h - 1));
    r0 = half3(tex.read(uint2(x0, y0)).x, tex.read(uint2(x1, y0)).x, tex.read(uint2(x2, y0)).x);
    r1 = half3(tex.read(uint2(x0, y1)).x, tex.read(uint2(x1, y1)).x, tex.read(uint2(x2, y1)).x);
    r2 = half3(tex.read(uint2(x0, y2)).x, tex.read(uint2(x1, y2)).x, tex.read(uint2(x2, y2)).x);
}

static inline float fg_sad3x3_sample_ref(
    half3 r0, half3 r1, half3 r2,
    texture2d<half, access::sample> prev, sampler samp,
    float2 p, float2 inv_sz) {
    float2 uv00 = clamp((p + float2(-1.0f, -1.0f) + 0.5f) * inv_sz, float2(0.0f), float2(1.0f));
    float2 uv10 = clamp((p + float2( 0.0f, -1.0f) + 0.5f) * inv_sz, float2(0.0f), float2(1.0f));
    float2 uv20 = clamp((p + float2( 1.0f, -1.0f) + 0.5f) * inv_sz, float2(0.0f), float2(1.0f));
    float2 uv01 = clamp((p + float2(-1.0f,  0.0f) + 0.5f) * inv_sz, float2(0.0f), float2(1.0f));
    float2 uv11 = clamp((p + float2( 0.0f,  0.0f) + 0.5f) * inv_sz, float2(0.0f), float2(1.0f));
    float2 uv21 = clamp((p + float2( 1.0f,  0.0f) + 0.5f) * inv_sz, float2(0.0f), float2(1.0f));
    float2 uv02 = clamp((p + float2(-1.0f,  1.0f) + 0.5f) * inv_sz, float2(0.0f), float2(1.0f));
    float2 uv12 = clamp((p + float2( 0.0f,  1.0f) + 0.5f) * inv_sz, float2(0.0f), float2(1.0f));
    float2 uv22 = clamp((p + float2( 1.0f,  1.0f) + 0.5f) * inv_sz, float2(0.0f), float2(1.0f));
    half3 p0 = half3(prev.sample(samp, uv00, level(0)).x, prev.sample(samp, uv10, level(0)).x, prev.sample(samp, uv20, level(0)).x);
    half3 p1 = half3(prev.sample(samp, uv01, level(0)).x, prev.sample(samp, uv11, level(0)).x, prev.sample(samp, uv21, level(0)).x);
    half3 p2 = half3(prev.sample(samp, uv02, level(0)).x, prev.sample(samp, uv12, level(0)).x, prev.sample(samp, uv22, level(0)).x);
    half3 d = abs(r0 - p0) + abs(r1 - p1) + abs(r2 - p2);
    return float(d.x + d.y + d.z) * (1.0f / 9.0f);
}

kernel void fg_ane_pack_l1_w55_ref(
    texture2d<half, access::sample> cur_l1 [[texture(0)]],
    texture2d<half, access::sample> prev_l1 [[texture(1)]],
    sampler samp [[sampler(0)]],
    device half *ane_in [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]) {
    constexpr uint AW = 240u;
    constexpr uint AH = 135u;
    if (gid.x >= AW || gid.y >= AH) return;
    const float2 du = float2(1.0f / float(AW), 0.0f);
    const float2 dv = float2(0.0f, 1.0f / float(AH));
    const float2 uv = (float2(gid) + 0.5f) * float2(du.x, dv.y);
    const float py  = float(prev_l1.sample(samp, uv, level(0.0f)).x);
    const float pgx = 0.5f * (float(prev_l1.sample(samp, clamp(uv + du, float2(0.0f), float2(1.0f)), level(0.0f)).x) -
                              float(prev_l1.sample(samp, clamp(uv - du, float2(0.0f), float2(1.0f)), level(0.0f)).x));
    const float pgy = 0.5f * (float(prev_l1.sample(samp, clamp(uv + dv, float2(0.0f), float2(1.0f)), level(0.0f)).x) -
                              float(prev_l1.sample(samp, clamp(uv - dv, float2(0.0f), float2(1.0f)), level(0.0f)).x));
    const float cy  = float(cur_l1.sample(samp, uv, level(0.0f)).x);
    const float cgx = 0.5f * (float(cur_l1.sample(samp, clamp(uv + du, float2(0.0f), float2(1.0f)), level(0.0f)).x) -
                              float(cur_l1.sample(samp, clamp(uv - du, float2(0.0f), float2(1.0f)), level(0.0f)).x));
    const float cgy = 0.5f * (float(cur_l1.sample(samp, clamp(uv + dv, float2(0.0f), float2(1.0f)), level(0.0f)).x) -
                              float(cur_l1.sample(samp, clamp(uv - dv, float2(0.0f), float2(1.0f)), level(0.0f)).x));
    const ulong plane = (ulong)(AW * AH);
    const ulong idx = (ulong)gid.y * (ulong)AW + (ulong)gid.x;
    ane_in[0u * plane + idx] = half(cy);
    ane_in[1u * plane + idx] = half(cgx);
    ane_in[2u * plane + idx] = half(cgy);
    ane_in[3u * plane + idx] = half(py);
    ane_in[4u * plane + idx] = half(pgx);
    ane_in[5u * plane + idx] = half(pgy);
}

kernel void fg_ane_unpack_m1_w55_ref(
    texture2d<half, access::read> cur_l1 [[texture(0)]],
    texture2d<half, access::sample> prev_l1 [[texture(1)]],
    texture2d<half, access::write> m1_out [[texture(2)]],
    sampler samp [[sampler(0)]],
    device const half *ane_out [[buffer(0)]],
    constant FgMeParams &p [[buffer(1)]],
    device FgMeStatMut *stat [[buffer(2)]],
    uint2 gid [[thread_position_in_grid]],
    uint sl [[thread_index_in_simdgroup]]) {
    constexpr uint AW = 240u;
    constexpr uint AH = 135u;
    constexpr ulong plane = (ulong)(AW * AH);
    const bool valid = (gid.x < p.w1 && gid.y < p.h1);
    uint my_sad = 0u, my_hi = 0u, my_tot = 0u, my_nz = 0u;
    if (valid) {
        const float sx = float(AW) / float(p.w1);
        const float sy = float(AH) / float(p.h1);
        const float fx = clamp((float(gid.x) + 0.5f) * sx - 0.5f, 0.0f, float(AW - 1u));
        const float fy = clamp((float(gid.y) + 0.5f) * sy - 0.5f, 0.0f, float(AH - 1u));
        const uint x0 = uint(floor(fx)), y0 = uint(floor(fy));
        const uint x1 = min(x0 + 1u, AW - 1u), y1 = min(y0 + 1u, AH - 1u);
        const float tx = fx - float(x0), ty = fy - float(y0);
        const ulong i00 = (ulong)y0 * (ulong)AW + (ulong)x0;
        const ulong i10 = (ulong)y0 * (ulong)AW + (ulong)x1;
        const ulong i01 = (ulong)y1 * (ulong)AW + (ulong)x0;
        const ulong i11 = (ulong)y1 * (ulong)AW + (ulong)x1;
        const float w00 = (1.0f - tx) * (1.0f - ty);
        const float w10 = tx * (1.0f - ty);
        const float w01 = (1.0f - tx) * ty;
        const float w11 = tx * ty;
        const float vx_n = w00 * float(ane_out[i00]) + w10 * float(ane_out[i10]) +
                           w01 * float(ane_out[i01]) + w11 * float(ane_out[i11]);
        const float vy_n = w00 * float(ane_out[plane + i00]) + w10 * float(ane_out[plane + i10]) +
                           w01 * float(ane_out[plane + i01]) + w11 * float(ane_out[plane + i11]);
        const float cl   = w00 * float(ane_out[2u * plane + i00]) + w10 * float(ane_out[2u * plane + i10]) +
                           w01 * float(ane_out[2u * plane + i01]) + w11 * float(ane_out[2u * plane + i11]);
        const float conf = 1.0f / (1.0f + exp(-clamp(cl, -8.0f, 8.0f)));
        float2 mv = float2(-vx_n * 16.0f * (float(p.w1) / float(AW)),
                           -vy_n * 16.0f * (float(p.h1) / float(AH))) * conf;
        if (!isfinite(mv.x) || !isfinite(mv.y)) mv = float2(0.0f);
        mv = clamp(mv, float2(-12.0f), float2(12.0f));
        half3 r0, r1, r2;
        fg_load3x3_ref(cur_l1, int2(gid), int(p.w1), int(p.h1), r0, r1, r2);
        const float cur_y = float(r1.y);
        const float prev_y0 = float(prev_l1.read(gid).x);
        const float dc0 = fabs(cur_y - prev_y0);
        const half rmax = max(max(r0.x, max(r0.y, r0.z)), max(max(r1.x, max(r1.y, r1.z)), max(r2.x, max(r2.y, r2.z))));
        const half rmin = min(min(r0.x, min(r0.y, r0.z)), min(min(r1.x, min(r1.y, r1.z)), min(r2.x, min(r2.y, r2.z))));
        const float contrast = float(rmax - rmin);
        if (dc0 <= 0.006f && contrast >= 0.18f) mv = float2(0.0f);
        const float2 inv_sz = float2(1.0f / float(p.w1), 1.0f / float(p.h1));
        const float err = fg_sad3x3_sample_ref(r0, r1, r2, prev_l1, samp, float2(gid) + mv, inv_sz);
        const float err0 = fg_sad3x3_sample_ref(r0, r1, r2, prev_l1, samp, float2(gid), inv_sz);
        if (err0 + 0.002f < err) mv = float2(0.0f);
        const float best_err = min(err, err0);
        my_sad = uint(clamp(best_err * 256.0f, 0.0f, 255.0f));
        my_hi = (best_err > 0.18f) ? 1u : 0u;
        my_tot = 1u;
        my_nz = (fabs(mv.x) + fabs(mv.y) > 0.125f) ? 1u : 0u;
        m1_out.write(half4(half(mv.x), half(mv.y), 0.0h, 0.0h), gid);
    }
    const uint s_sad = simd_sum(my_sad);
    const uint s_hi  = simd_sum(my_hi);
    const uint s_tot = simd_sum(my_tot);
    const uint s_nz  = simd_sum(my_nz);
    if (sl == 0u && s_tot > 0u) {
        atomic_fetch_add_explicit(&stat->sum_sad, s_sad, memory_order_relaxed);
        atomic_fetch_add_explicit(&stat->hi_cnt, s_hi, memory_order_relaxed);
        atomic_fetch_add_explicit(&stat->total_cnt, s_tot, memory_order_relaxed);
        if (s_nz > 0u) atomic_fetch_add_explicit(&stat->nz_cnt, s_nz, memory_order_relaxed);
    }
}
"""

W56_HARNESS_M = r"""
#define T4_STANDALONE 1
#include "t_mtl4.h"
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

static int g_checks = 0, g_failed = 0;
#define CHECK(cond, label) do { \
    g_checks++; \
    if (!(cond)) { \
        g_failed++; \
        fprintf(stderr, "FAIL: %s (line %d)\n", (label), __LINE__); \
    } \
} while (0)

typedef struct { float rect[4]; float edge[4]; float k[4]; } SharpParams;
typedef struct {
    float crop[4];
    float clamp_uv[4];
    uint32_t gw, gh;
    uint32_t ml_stride;
    uint32_t flags;
} AutoHdrParamsHost;
typedef struct {
    uint32_t sum_luma_q10;
    uint32_t hi_pixels;
    uint32_t total_cnt;
    uint32_t max_gain_q10;
    uint32_t sum_hi_q10;
    uint32_t cut;
    uint32_t pad0;
    uint32_t pad1;
} AutoHdrStatHost;
typedef struct {
    uint32_t w0, h0, iw, ih, cw, ch, dox, doy, dep_w, dep_h, rev, has_prev_m2;
    uint32_t ml_in_stride, ml_out_stride, w1, h1;
    float pyr_u0, pyr_v0, pyr_du, pyr_dv, pyr_umin, pyr_vmin, pyr_umax, pyr_vmax;
} FgMeParamsHost;
typedef struct {
    uint32_t sum_sad;
    uint32_t hi_cnt;
    uint32_t total_cnt;
    uint32_t cut;
    uint32_t nz_cnt;
    uint32_t pad0;
    uint32_t pad1;
    uint32_t pad2;
} FgMeStatHost;

static uint64_t now_ns(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }

static double median_d(double *a, int n) {
    for (int i = 1; i < n; i++) {
        double v = a[i]; int j = i - 1;
        while (j >= 0 && a[j] > v) { a[j + 1] = a[j]; j--; }
        a[j + 1] = v;
    }
    return a[n / 2];
}

static uint32_t lcg_u32(uint64_t *st) {
    *st = (*st * 6364136223846793005ULL) + 1442695040888963407ULL;
    return (uint32_t)(*st >> 32);
}

static float lcg_f(uint64_t *st, float lo, float hi) {
    float t = (float)(lcg_u32(st) & 0xFFFFu) / 65535.0f;
    return lo + (hi - lo) * t;
}

static id<MTLRenderPipelineState> make_rps(id<MTLLibrary> lib, NSString *vs_name, NSString *fs_name, MTLPixelFormat pf) {
    NSError *e = nil;
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = t4_fn(lib, vs_name);
    d.fragmentFunction = t4_fn(lib, fs_name);
    d.colorAttachments[0].pixelFormat = pf;
    id<MTLRenderPipelineState> pso = t4_rps(d, &e);
    if (!pso) {
        fprintf(stderr, "RPS build failed for %s: %s\n", fs_name.UTF8String, e ? e.localizedDescription.UTF8String : "nil");
        abort();
    }
    return pso;
}

static id<MTLComputePipelineState> make_cps(id<MTLLibrary> lib, NSString *name) {
    NSError *e = nil;
    id<MTLComputePipelineState> pso = t4_cps(t4_fn(lib, name), &e);
    if (!pso) {
        fprintf(stderr, "CPS build failed for %s: %s\n", name.UTF8String, e ? e.localizedDescription.UTF8String : "nil");
        abort();
    }
    return pso;
}

int main(int argc, char **argv) { @autoreleasepool {
    if (argc < 4) {
        fprintf(stderr, "usage: %s <present.metallib> <framegen.metallib> <w55_ref.metallib> [--bench]\n", argv[0]);
        return 1;
    }
    int do_bench = (argc >= 5 && !strcmp(argv[4], "--bench"));
    id<MTLDevice> dev = t4_dev();
    NSError *e = nil;
    id<MTLLibrary> lib_pres = [dev newLibraryWithURL:[NSURL fileURLWithPath:@(argv[1])] error:&e];
    CHECK(lib_pres != nil, "loaded present.metallib");
    id<MTLLibrary> lib_fg = [dev newLibraryWithURL:[NSURL fileURLWithPath:@(argv[2])] error:&e];
    CHECK(lib_fg != nil, "loaded framegen.metallib");
    id<MTLLibrary> lib_ref = [dev newLibraryWithURL:[NSURL fileURLWithPath:@(argv[3])] error:&e];
    CHECK(lib_ref != nil, "loaded w55_ref.metallib");
    if (!lib_pres || !lib_fg || !lib_ref) return 1;

    MTLSamplerDescriptor *sd_lin = [MTLSamplerDescriptor new];
    sd_lin.minFilter = sd_lin.magFilter = MTLSamplerMinMagFilterLinear;
    sd_lin.sAddressMode = sd_lin.tAddressMode = MTLSamplerAddressModeClampToEdge;
    sd_lin.supportArgumentBuffers = YES;
    id<MTLSamplerState> samp_lin = [dev newSamplerStateWithDescriptor:sd_lin];

    id<MTLRenderPipelineState> rps_w56 = make_rps(lib_pres, @"vs", @"fs_edr_neural", MTLPixelFormatRGBA32Float);
    id<MTLRenderPipelineState> rps_ref_w55 = make_rps(lib_ref, @"vs_ref", @"fs_edr_neural_w55_ref", MTLPixelFormatRGBA32Float);
    id<MTLRenderPipelineState> rps_ref_poly = make_rps(lib_ref, @"vs_ref", @"fs_edr_neural_poly_no_eo", MTLPixelFormatRGBA32Float);

    id<MTLComputePipelineState> cps_mpp_w56 = make_cps(lib_pres, @"autohdr_mpp_gain");
    id<MTLComputePipelineState> cps_mpp_ref = make_cps(lib_ref, @"autohdr_mpp_gain_w55_ref");
    id<MTLComputePipelineState> cps_pack_w56 = make_cps(lib_fg, @"fg_ane_pack_l1");
    id<MTLComputePipelineState> cps_pack_ref = make_cps(lib_ref, @"fg_ane_pack_l1_w55_ref");
    id<MTLComputePipelineState> cps_unpack_w56 = make_cps(lib_fg, @"fg_ane_unpack_m1");
    id<MTLComputePipelineState> cps_unpack_ref = make_cps(lib_ref, @"fg_ane_unpack_m1_w55_ref");

    // ---- Build 1920x1080 mixed scene (80% dark/midtone, 20% highlights) + 240x135 gain_tex ----
    const NSUInteger W = 1920, H = 1080;
    const NSUInteger GW = 240, GH = 135;
    uint8_t *src_px = (uint8_t *)malloc(W * H * 4);
    for (NSUInteger y = 0; y < H; y++) {
        for (NSUInteger x = 0; x < W; x++) {
            size_t i = 4 * (y * W + x);
            if (y < (H * 4) / 5) {
                // Dark/midtone region: sRGB <= 0.68 -> linear <= 0.42 -> t_sh == 0
                src_px[i + 0] = (uint8_t)((x * 165) / W);
                src_px[i + 1] = (uint8_t)((y * 155) / H);
                src_px[i + 2] = (uint8_t)(((x ^ y) & 127) + 20);
            } else {
                // Highlight/specular region: sRGB in [0.75, 1.0] -> t_sh > 0
                src_px[i + 0] = (uint8_t)(190 + (x * 65) / W);
                src_px[i + 1] = (uint8_t)(185 + ((y - (H * 4) / 5) * 70) / (H / 5));
                src_px[i + 2] = (uint8_t)(180 + ((x + y) & 63));
            }
            src_px[i + 3] = 255;
        }
    }
    MTLTextureDescriptor *td_src = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:W height:H mipmapped:NO];
    td_src.usage = MTLTextureUsageShaderRead;
    td_src.storageMode = MTLStorageModeShared;
    id<MTLTexture> tex_src = [dev newTextureWithDescriptor:td_src];
    [tex_src replaceRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0 withBytes:src_px bytesPerRow:W * 4];

    _Float16 *g_px = (_Float16 *)calloc(GW * GH * 2, sizeof(_Float16));
    for (NSUInteger y = 0; y < GH; y++) {
        for (NSUInteger x = 0; x < GW; x++) {
            size_t i = 2 * (y * GW + x);
            g_px[i + 0] = (_Float16)(0.15f + 0.75f * (float)(x + y) / (float)(GW + GH));
            g_px[i + 1] = (_Float16)(0.20f + 0.70f * (float)y / (float)GH);
        }
    }
    MTLTextureDescriptor *td_gain = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRG16Float width:GW height:GH mipmapped:NO];
    td_gain.usage = MTLTextureUsageShaderRead;
    td_gain.storageMode = MTLStorageModeShared;
    id<MTLTexture> tex_gain = [dev newTextureWithDescriptor:td_gain];
    [tex_gain replaceRegion:MTLRegionMake2D(0, 0, GW, GH) mipmapLevel:0 withBytes:g_px bytesPerRow:GW * 4];

    // ---- Build 480x270 L1 cur/prev + 240x135 ANE flow output for framegen tests ----
    const uint32_t W1 = 480, H1 = 270;
    const uint32_t AW = 240, AH = 135;
    _Float16 *cur_l1_px = (_Float16 *)calloc(W1 * H1, sizeof(_Float16));
    _Float16 *prev_l1_px = (_Float16 *)calloc(W1 * H1, sizeof(_Float16));
    for (uint32_t y = 0; y < H1; y++) {
        for (uint32_t x = 0; x < W1; x++) {
            float fx = (float)x / (float)W1;
            float fy = (float)y / (float)H1;
            float v_cur = 0.5f + 0.35f * sinf(fx * 28.0f + fy * 11.0f) * cosf(fy * 19.0f);
            float v_prv = 0.5f + 0.35f * sinf((fx + 2.0f / (float)W1) * 28.0f + (fy - 1.0f / (float)H1) * 11.0f) * cosf((fy - 1.0f / (float)H1) * 19.0f);
            if (x >= 20 && x < 100 && y >= 20 && y < 70) {
                // Static high-contrast HUD block -> forces mv == (0, 0)
                float hud = (((x >> 2) ^ (y >> 2)) & 1) ? 0.92f : 0.08f;
                v_cur = hud;
                v_prv = hud;
            } else if (x >= 260 && x < 340 && y >= 150 && y < 220) {
                // Still region -> mv == (0, 0)
                v_prv = v_cur;
            }
            cur_l1_px[y * W1 + x] = (_Float16)v_cur;
            prev_l1_px[y * W1 + x] = (_Float16)v_prv;
        }
    }
    MTLTextureDescriptor *td_l1 = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR16Float width:W1 height:H1 mipmapped:NO];
    td_l1.usage = MTLTextureUsageShaderRead;
    td_l1.storageMode = MTLStorageModeShared;
    id<MTLTexture> tex_cur_l1 = [dev newTextureWithDescriptor:td_l1];
    id<MTLTexture> tex_prev_l1 = [dev newTextureWithDescriptor:td_l1];
    [tex_cur_l1 replaceRegion:MTLRegionMake2D(0, 0, W1, H1) mipmapLevel:0 withBytes:cur_l1_px bytesPerRow:W1 * 2];
    [tex_prev_l1 replaceRegion:MTLRegionMake2D(0, 0, W1, H1) mipmapLevel:0 withBytes:prev_l1_px bytesPerRow:W1 * 2];

    const size_t fg_in_bytes = (size_t)6 * AW * AH * 2;
    const size_t fg_out_bytes = ((size_t)3 * AW * AH * 2 + 63u) & ~(size_t)63u;
    id<MTLBuffer> buf_ane_in_w56 = [dev newBufferWithLength:fg_in_bytes options:MTLResourceStorageModeShared];
    id<MTLBuffer> buf_ane_in_fb  = [dev newBufferWithLength:fg_in_bytes options:MTLResourceStorageModeShared];
    id<MTLBuffer> buf_ane_in_ref = [dev newBufferWithLength:fg_in_bytes options:MTLResourceStorageModeShared];
    id<MTLBuffer> buf_ane_out = [dev newBufferWithLength:fg_out_bytes options:MTLResourceStorageModeShared];
    _Float16 *ao = (_Float16 *)buf_ane_out.contents;
    const size_t aplane = (size_t)AW * AH;
    for (uint32_t y = 0; y < AH; y++) {
        for (uint32_t x = 0; x < AW; x++) {
            size_t idx = (size_t)y * AW + x;
            int is_still = (x >= 130 && x < 170 && y >= 75 && y < 110);
            ao[0 * aplane + idx] = (_Float16)(is_still ? 0.0f : (-0.0625f));
            ao[1 * aplane + idx] = (_Float16)(is_still ? 0.0f : (0.03125f));
            ao[2 * aplane + idx] = (_Float16)(is_still ? -8.0f : 2.2f);
        }
    }

    MTLTextureDescriptor *td_m1 = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRG16Float width:W1 height:H1 mipmapped:NO];
    td_m1.usage = MTLTextureUsageShaderWrite | MTLTextureUsageShaderRead;
    td_m1.storageMode = MTLStorageModeShared;
    id<MTLTexture> tex_m1_w56 = [dev newTextureWithDescriptor:td_m1];
    id<MTLTexture> tex_m1_fb  = [dev newTextureWithDescriptor:td_m1];
    id<MTLTexture> tex_m1_ref = [dev newTextureWithDescriptor:td_m1];
    id<MTLBuffer> buf_stat_w56 = [dev newBufferWithLength:sizeof(FgMeStatHost) options:MTLResourceStorageModeShared];
    id<MTLBuffer> buf_stat_fb  = [dev newBufferWithLength:sizeof(FgMeStatHost) options:MTLResourceStorageModeShared];
    id<MTLBuffer> buf_stat_ref = [dev newBufferWithLength:sizeof(FgMeStatHost) options:MTLResourceStorageModeShared];
    FgMeParamsHost fgp;
    memset(&fgp, 0, sizeof fgp);
    fgp.w1 = W1;
    fgp.h1 = H1;

    if (do_bench) {
        MTLTextureDescriptor *od = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA32Float width:W height:H mipmapped:NO];
        od.usage = MTLTextureUsageRenderTarget;
        od.storageMode = MTLStorageModePrivate;
        id<MTLTexture> tdst = [dev newTextureWithDescriptor:od];
        SharpParams sp = {
            {0.0f, 0.0f, 1.0f, 1.0f},
            {0.5f / (float)W, 0.5f / (float)H, 1.0f - 0.5f / (float)W, 1.0f - 0.5f / (float)H},
            {0.0f, 1.0f / (float)W, 1.0f / (float)H, 2.5f},
        };
        const int WARMUP = 6, ITERS = 21, PASSES = 12;
        double s_w56[ITERS], s_ref[ITERS];
        id<MTLRenderPipelineState> psos[2] = {rps_w56, rps_ref_w55};
        double *arrs[2] = {s_w56, s_ref};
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
                    t4_tex(t, re, T4_FS, tex_src, 0);
                    t4_tex(t, re, T4_FS, tex_gain, 1);
                    t4_samp(t, re, T4_FS, samp_lin, 0);
                    t4_bytes(t, re, T4_FS, &sp, sizeof sp, 0);
                    [re drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                    t4_end(t, re);
                }
                uint64_t t0 = now_ns();
                long st = t4_wait(t);
                uint64_t t1 = now_ns();
                CHECK(st == MTLCommandBufferStatusCompleted, "bench fs_edr_neural completed");
                if (it >= WARMUP) arrs[m][it - WARMUP] = ((double)(t1 - t0) * 1e-6) / (double)PASSES;
            }
        }
        printf("BENCH_W56_EDR_NEURAL_1080P: w56_ms=%.4f w55_ref_ms=%.4f\n",
               median_d(s_w56, ITERS), median_d(s_ref, ITERS));

        double sp_w56[ITERS], sp_ref[ITERS], su_w56[ITERS], su_ref[ITERS];
        id<MTLComputePipelineState> pk_psos[2] = {cps_pack_w56, cps_pack_ref};
        double *pk_arrs[2] = {sp_w56, sp_ref};
        for (int m = 0; m < 2; m++) {
            for (int it = 0; it < WARMUP + ITERS; it++) {
                T4 *t = t4_begin();
                id<MTL4ComputeCommandEncoder> ce = t4_compute(t);
                [ce setComputePipelineState:t4_keep(t, pk_psos[m])];
                t4_tex(t, ce, T4_CS, tex_cur_l1, 0);
                t4_tex(t, ce, T4_CS, tex_prev_l1, 1);
                t4_samp(t, ce, T4_CS, samp_lin, 0);
                t4_buf(t, ce, T4_CS, buf_ane_in_w56, 0, 0);
                for (int p = 0; p < 20; p++) {
                    [ce dispatchThreadgroups:MTLSizeMake((AW + 15u) / 16u, (AH + 15u) / 16u, 1)
                       threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
                    t4_barrier(ce);
                }
                t4_end(t, ce);
                uint64_t t0 = now_ns();
                long st = t4_wait(t);
                uint64_t t1 = now_ns();
                CHECK(st == MTLCommandBufferStatusCompleted, "bench fg_ane_pack_l1 completed");
                if (it >= WARMUP) pk_arrs[m][it - WARMUP] = ((double)(t1 - t0) * 1e-6) / 20.0;
            }
        }
        id<MTLComputePipelineState> up_psos[2] = {cps_unpack_w56, cps_unpack_ref};
        double *up_arrs[2] = {su_w56, su_ref};
        for (int m = 0; m < 2; m++) {
            for (int it = 0; it < WARMUP + ITERS; it++) {
                memset(buf_stat_w56.contents, 0, sizeof(FgMeStatHost));
                T4 *t = t4_begin();
                id<MTL4ComputeCommandEncoder> ce = t4_compute(t);
                [ce setComputePipelineState:t4_keep(t, up_psos[m])];
                t4_tex(t, ce, T4_CS, tex_cur_l1, 0);
                t4_tex(t, ce, T4_CS, tex_prev_l1, 1);
                t4_tex(t, ce, T4_CS, tex_m1_w56, 2);
                t4_samp(t, ce, T4_CS, samp_lin, 0);
                t4_buf(t, ce, T4_CS, buf_ane_out, 0, 0);
                t4_bytes(t, ce, T4_CS, &fgp, sizeof fgp, 1);
                t4_buf(t, ce, T4_CS, buf_stat_w56, 0, 2);
                for (int p = 0; p < 20; p++) {
                    [ce dispatchThreadgroups:MTLSizeMake((W1 + 15u) / 16u, (H1 + 15u) / 16u, 1)
                       threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
                    t4_barrier(ce);
                }
                t4_end(t, ce);
                uint64_t t0 = now_ns();
                long st = t4_wait(t);
                uint64_t t1 = now_ns();
                CHECK(st == MTLCommandBufferStatusCompleted, "bench fg_ane_unpack_m1 completed");
                if (it >= WARMUP) up_arrs[m][it - WARMUP] = ((double)(t1 - t0) * 1e-6) / 20.0;
            }
        }
        printf("BENCH_W56_FG_ANE: pack_w56_ms=%.4f pack_ref_ms=%.4f unpack_w56_ms=%.4f unpack_ref_ms=%.4f\n",
               median_d(sp_w56, ITERS), median_d(sp_ref, ITERS),
               median_d(su_w56, ITERS), median_d(su_ref, ITERS));
        free(src_px); free(g_px); free(cur_l1_px); free(prev_l1_px);
        printf("w56_bench: %d checks, %d failed\n", g_checks, g_failed);
        return g_failed ? 1 : 0;
    }

    // ---- Test 1: auto_hdr_neural_p3 bit-exact dark/midtone & peak==1.0 early-out + full-frame PSNR ----
    {
        MTLTextureDescriptor *od = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA32Float width:W height:H mipmapped:NO];
        od.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        od.storageMode = MTLStorageModeShared;
        id<MTLTexture> out_w56 = [dev newTextureWithDescriptor:od];
        id<MTLTexture> out_poly = [dev newTextureWithDescriptor:od];
        id<MTLTexture> out_ref = [dev newTextureWithDescriptor:od];
        id<MTLTexture> out_p1_w56 = [dev newTextureWithDescriptor:od];
        id<MTLTexture> out_p1_poly = [dev newTextureWithDescriptor:od];

        SharpParams sp = {
            {0.0f, 0.0f, 1.0f, 1.0f},
            {0.5f / (float)W, 0.5f / (float)H, 1.0f - 0.5f / (float)W, 1.0f - 0.5f / (float)H},
            {0.0f, 1.0f / (float)W, 1.0f / (float)H, 2.5f},
        };
        SharpParams sp1 = sp;
        sp1.k[3] = 1.0f;

        T4 *t = t4_begin();
        id<MTLRenderPipelineState> ps[5] = {rps_w56, rps_ref_poly, rps_ref_w55, rps_w56, rps_ref_poly};
        id<MTLTexture> outs[5] = {out_w56, out_poly, out_ref, out_p1_w56, out_p1_poly};
        SharpParams *sps[5] = {&sp, &sp, &sp, &sp1, &sp1};
        for (int k = 0; k < 5; k++) {
            MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
            rp.colorAttachments[0].texture = outs[k];
            rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
            rp.colorAttachments[0].storeAction = MTLStoreActionStore;
            id<MTL4RenderCommandEncoder> re = t4_pass(t, rp);
            [re setRenderPipelineState:t4_keep(t, ps[k])];
            t4_tex(t, re, T4_FS, tex_src, 0);
            t4_tex(t, re, T4_FS, tex_gain, 1);
            t4_samp(t, re, T4_FS, samp_lin, 0);
            t4_bytes(t, re, T4_FS, sps[k], sizeof(SharpParams), 0);
            [re drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            t4_end(t, re);
        }
        CHECK(t4_wait(t) == MTLCommandBufferStatusCompleted, "fs_edr_neural parity passes completed");

        float *b_w56 = (float *)malloc(W * H * 16);
        float *b_poly = (float *)malloc(W * H * 16);
        float *b_ref = (float *)malloc(W * H * 16);
        float *b_p1_w56 = (float *)malloc(W * H * 16);
        float *b_p1_poly = (float *)malloc(W * H * 16);
        [out_w56 getBytes:b_w56 bytesPerRow:W * 16 fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
        [out_poly getBytes:b_poly bytesPerRow:W * 16 fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
        [out_ref getBytes:b_ref bytesPerRow:W * 16 fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
        [out_p1_w56 getBytes:b_p1_w56 bytesPerRow:W * 16 fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
        [out_p1_poly getBytes:b_p1_poly bytesPerRow:W * 16 fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];

        double max_dark_diff = 0.0, max_p1_diff = 0.0, max_w55_diff = 0.0, mse_w55 = 0.0;
        const NSUInteger dark_rows = (H * 4) / 5;
        for (NSUInteger y = 0; y < H; y++) {
            for (NSUInteger x = 0; x < W; x++) {
                size_t i = 4 * (y * W + x);
                for (int c = 0; c < 3; c++) {
                    double d_poly = fabs((double)b_w56[i + c] - (double)b_poly[i + c]);
                    if (y < dark_rows && d_poly > max_dark_diff) max_dark_diff = d_poly;
                    double d_p1 = fabs((double)b_p1_w56[i + c] - (double)b_p1_poly[i + c]);
                    if (d_p1 > max_p1_diff) max_p1_diff = d_p1;
                    double d_w55 = fabs((double)b_w56[i + c] - (double)b_ref[i + c]);
                    if (d_w55 > max_w55_diff) max_w55_diff = d_w55;
                    mse_w55 += d_w55 * d_w55;
                }
            }
        }
        mse_w55 /= (double)(W * H * 3);
        double psnr = mse_w55 > 1e-16 ? 10.0 * log10(1.0 / mse_w55) : 160.0;
        printf("[W56-4 auto_hdr_neural_p3] dark_diff=%.3e peak1_diff=%.3e w55_max_diff=%.3e psnr=%.2f dB\n",
               max_dark_diff, max_p1_diff, max_w55_diff, psnr);
        CHECK(max_dark_diff <= 1e-6, "auto_hdr_neural_p3 dark/midtone early-out exact within 1e-6");
        CHECK(max_p1_diff <= 1e-6, "auto_hdr_neural_p3 peak<=1.0 early-out exact within 1e-6");
        CHECK(psnr > 75.0, "auto_hdr_neural_p3 full-frame PSNR > 75 dB vs W55 powr reference");
        free(b_w56); free(b_poly); free(b_ref); free(b_p1_w56); free(b_p1_poly);
    }

    // ---- Test 2: autohdr_mpp_gain 128-lane parallel c3 head + fast::exp parity vs W55 64-lane ref ----
    {
        const NSUInteger CW = (GW + 3u) / 4u, CH = (GH + 3u) / 4u;
        MTLTextureDescriptor *td_f0 = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float width:GW height:GH mipmapped:NO];
        td_f0.usage = MTLTextureUsageShaderRead; td_f0.storageMode = MTLStorageModeShared;
        id<MTLTexture> tex_f0 = [dev newTextureWithDescriptor:td_f0];
        MTLTextureDescriptor *td_co = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float width:CW height:CH mipmapped:NO];
        td_co.usage = MTLTextureUsageShaderRead; td_co.storageMode = MTLStorageModeShared;
        id<MTLTexture> tex_co = [dev newTextureWithDescriptor:td_co];
        MTLTextureDescriptor *td_gr = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRG16Float width:GW height:GH mipmapped:NO];
        td_gr.usage = MTLTextureUsageShaderWrite | MTLTextureUsageShaderRead; td_gr.storageMode = MTLStorageModeShared;
        id<MTLTexture> gr_w56 = [dev newTextureWithDescriptor:td_gr];
        id<MTLTexture> gr_ref = [dev newTextureWithDescriptor:td_gr];

        uint64_t rng = 0x5648123499ULL;
        _Float16 *f0_px = (_Float16 *)calloc(GW * GH * 4, sizeof(_Float16));
        for (size_t i = 0; i < GW * GH * 4; i++) f0_px[i] = (_Float16)lcg_f(&rng, 0.05f, 0.95f);
        [tex_f0 replaceRegion:MTLRegionMake2D(0, 0, GW, GH) mipmapLevel:0 withBytes:f0_px bytesPerRow:GW * 8];
        _Float16 *co_px = (_Float16 *)calloc(CW * CH * 4, sizeof(_Float16));
        for (size_t i = 0; i < CW * CH * 4; i++) co_px[i] = (_Float16)lcg_f(&rng, -0.5f, 0.8f);
        [tex_co replaceRegion:MTLRegionMake2D(0, 0, CW, CH) mipmapLevel:0 withBytes:co_px bytesPerRow:CW * 8];

        const size_t w_halfs = 3234u;
        id<MTLBuffer> w_buf = [dev newBufferWithLength:w_halfs * 2 options:MTLResourceStorageModeShared];
        _Float16 *wp = (_Float16 *)w_buf.contents;
        for (size_t i = 0; i < w_halfs; i++) wp[i] = (_Float16)lcg_f(&rng, -0.25f, 0.25f);

        AutoHdrParamsHost ap;
        memset(&ap, 0, sizeof ap);
        ap.gw = (uint32_t)GW; ap.gh = (uint32_t)GH;
        id<MTLBuffer> st_buf = [dev newBufferWithLength:sizeof(AutoHdrStatHost) options:MTLResourceStorageModeShared];
        AutoHdrStatHost *sp = (AutoHdrStatHost *)st_buf.contents;
        memset(sp, 0, sizeof *sp);
        sp->sum_luma_q10 = 15000000u;
        sp->total_cnt = (uint32_t)(GW * GH);

        T4 *t = t4_begin();
        id<MTL4ComputeCommandEncoder> ce = t4_compute(t);
        [ce setComputePipelineState:t4_keep(t, cps_mpp_w56)];
        t4_tex(t, ce, T4_CS, tex_f0, 0);
        t4_tex(t, ce, T4_CS, tex_co, 1);
        t4_tex(t, ce, T4_CS, gr_w56, 2);
        t4_samp(t, ce, T4_CS, samp_lin, 0);
        t4_buf(t, ce, T4_CS, w_buf, 0, 0);
        t4_bytes(t, ce, T4_CS, &ap, sizeof ap, 1);
        t4_buf(t, ce, T4_CS, st_buf, 0, 2);
        [ce dispatchThreadgroups:MTLSizeMake((GW + 7u) / 8u, (GH + 7u) / 8u, 1)
           threadsPerThreadgroup:MTLSizeMake(32, 4, 1)];
        t4_barrier(ce);
        [ce setComputePipelineState:t4_keep(t, cps_mpp_ref)];
        t4_tex(t, ce, T4_CS, gr_ref, 2);
        [ce dispatchThreadgroups:MTLSizeMake((GW + 7u) / 8u, (GH + 7u) / 8u, 1)
           threadsPerThreadgroup:MTLSizeMake(32, 4, 1)];
        t4_end(t, ce);
        CHECK(t4_wait(t) == MTLCommandBufferStatusCompleted, "autohdr_mpp_gain parity completed");

        _Float16 *o_w56 = (_Float16 *)calloc(GW * GH * 2, sizeof(_Float16));
        _Float16 *o_ref = (_Float16 *)calloc(GW * GH * 2, sizeof(_Float16));
        [gr_w56 getBytes:o_w56 bytesPerRow:GW * 4 fromRegion:MTLRegionMake2D(0, 0, GW, GH) mipmapLevel:0];
        [gr_ref getBytes:o_ref bytesPerRow:GW * 4 fromRegion:MTLRegionMake2D(0, 0, GW, GH) mipmapLevel:0];
        double max_mpp_diff = 0.0;
        int nans = 0;
        for (size_t i = 0; i < GW * GH * 2; i++) {
            float a = (float)o_w56[i], b = (float)o_ref[i];
            if (!isfinite(a)) nans++;
            double d = fabs((double)a - (double)b);
            if (d > max_mpp_diff) max_mpp_diff = d;
        }
        printf("[W56-4 autohdr_mpp_gain] 128-lane c3 vs 64-lane ref: max_abs_diff=%.3e nans=%d\n", max_mpp_diff, nans);
        CHECK(nans == 0 && max_mpp_diff < 1e-3, "autohdr_mpp_gain 128-lane parallel c3 matches W55 ref (< 1e-3)");
        free(f0_px); free(co_px); free(o_w56); free(o_ref);
    }

    // ---- Test 3: fg_ane_pack_l1 & fg_ane_unpack_m1 TG-SRAM + TG atomics parity vs W55 scalar ref ----
    {
        memset(buf_stat_w56.contents, 0, sizeof(FgMeStatHost));
        memset(buf_stat_fb.contents, 0, sizeof(FgMeStatHost));
        memset(buf_stat_ref.contents, 0, sizeof(FgMeStatHost));

        T4 *t = t4_begin();
        id<MTL4ComputeCommandEncoder> ce = t4_compute(t);
        // pack 16x16 TG-SRAM
        [ce setComputePipelineState:t4_keep(t, cps_pack_w56)];
        t4_tex(t, ce, T4_CS, tex_cur_l1, 0);
        t4_tex(t, ce, T4_CS, tex_prev_l1, 1);
        t4_samp(t, ce, T4_CS, samp_lin, 0);
        t4_buf(t, ce, T4_CS, buf_ane_in_w56, 0, 0);
        [ce dispatchThreadgroups:MTLSizeMake((AW + 15u) / 16u, (AH + 15u) / 16u, 1)
           threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
        t4_barrier(ce);
        // pack 8x8 fallback
        t4_buf(t, ce, T4_CS, buf_ane_in_fb, 0, 0);
        [ce dispatchThreadgroups:MTLSizeMake((AW + 7u) / 8u, (AH + 7u) / 8u, 1)
           threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
        t4_barrier(ce);
        // pack W55 scalar ref
        [ce setComputePipelineState:t4_keep(t, cps_pack_ref)];
        t4_buf(t, ce, T4_CS, buf_ane_in_ref, 0, 0);
        [ce dispatchThreadgroups:MTLSizeMake((AW + 15u) / 16u, (AH + 15u) / 16u, 1)
           threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
        t4_barrier(ce);

        // unpack 16x16 TG-SRAM + sh[8][4] TG atomics
        [ce setComputePipelineState:t4_keep(t, cps_unpack_w56)];
        t4_tex(t, ce, T4_CS, tex_cur_l1, 0);
        t4_tex(t, ce, T4_CS, tex_prev_l1, 1);
        t4_tex(t, ce, T4_CS, tex_m1_w56, 2);
        t4_samp(t, ce, T4_CS, samp_lin, 0);
        t4_buf(t, ce, T4_CS, buf_ane_out, 0, 0);
        t4_bytes(t, ce, T4_CS, &fgp, sizeof fgp, 1);
        t4_buf(t, ce, T4_CS, buf_stat_w56, 0, 2);
        [ce dispatchThreadgroups:MTLSizeMake((W1 + 15u) / 16u, (H1 + 15u) / 16u, 1)
           threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
        t4_barrier(ce);
        // unpack 8x8 fallback
        t4_tex(t, ce, T4_CS, tex_m1_fb, 2);
        t4_buf(t, ce, T4_CS, buf_stat_fb, 0, 2);
        [ce dispatchThreadgroups:MTLSizeMake((W1 + 7u) / 8u, (H1 + 7u) / 8u, 1)
           threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
        t4_barrier(ce);
        // unpack W55 scalar ref
        [ce setComputePipelineState:t4_keep(t, cps_unpack_ref)];
        t4_tex(t, ce, T4_CS, tex_m1_ref, 2);
        t4_buf(t, ce, T4_CS, buf_stat_ref, 0, 2);
        [ce dispatchThreadgroups:MTLSizeMake((W1 + 15u) / 16u, (H1 + 15u) / 16u, 1)
           threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
        t4_end(t, ce);
        CHECK(t4_wait(t) == MTLCommandBufferStatusCompleted, "fg_ane_pack_l1 & fg_ane_unpack_m1 completed");

        const _Float16 *p_w56 = (const _Float16 *)buf_ane_in_w56.contents;
        const _Float16 *p_fb  = (const _Float16 *)buf_ane_in_fb.contents;
        const _Float16 *p_ref = (const _Float16 *)buf_ane_in_ref.contents;
        double max_pack_tg = 0.0, max_pack_fb = 0.0;
        for (size_t i = 0; i < (size_t)6 * AW * AH; i++) {
            double d1 = fabs((double)(float)p_w56[i] - (double)(float)p_ref[i]);
            double d2 = fabs((double)(float)p_fb[i] - (double)(float)p_ref[i]);
            if (d1 > max_pack_tg) max_pack_tg = d1;
            if (d2 > max_pack_fb) max_pack_fb = d2;
        }
        printf("[W56-4 fg_ane_pack_l1] tg_max_diff=%.3e fb_max_diff=%.3e\n", max_pack_tg, max_pack_fb);
        CHECK(max_pack_tg < 1e-3, "fg_ane_pack_l1 16x16 TG-SRAM matches W55 scalar ref (< 1e-3)");
        CHECK(max_pack_fb < 1e-3, "fg_ane_pack_l1 8x8 fallback matches W55 scalar ref (< 1e-3)");

        _Float16 *m_w56 = (_Float16 *)calloc(W1 * H1 * 2, sizeof(_Float16));
        _Float16 *m_fb  = (_Float16 *)calloc(W1 * H1 * 2, sizeof(_Float16));
        _Float16 *m_ref = (_Float16 *)calloc(W1 * H1 * 2, sizeof(_Float16));
        [tex_m1_w56 getBytes:m_w56 bytesPerRow:W1 * 4 fromRegion:MTLRegionMake2D(0, 0, W1, H1) mipmapLevel:0];
        [tex_m1_fb  getBytes:m_fb  bytesPerRow:W1 * 4 fromRegion:MTLRegionMake2D(0, 0, W1, H1) mipmapLevel:0];
        [tex_m1_ref getBytes:m_ref bytesPerRow:W1 * 4 fromRegion:MTLRegionMake2D(0, 0, W1, H1) mipmapLevel:0];
        double max_up_tg = 0.0, max_up_fb = 0.0;
        for (size_t i = 0; i < (size_t)W1 * H1 * 2; i++) {
            double d1 = fabs((double)(float)m_w56[i] - (double)(float)m_ref[i]);
            double d2 = fabs((double)(float)m_fb[i] - (double)(float)m_ref[i]);
            if (d1 > max_up_tg) max_up_tg = d1;
            if (d2 > max_up_fb) max_up_fb = d2;
        }
        const FgMeStatHost *st_w56 = (const FgMeStatHost *)buf_stat_w56.contents;
        const FgMeStatHost *st_fb  = (const FgMeStatHost *)buf_stat_fb.contents;
        const FgMeStatHost *st_ref = (const FgMeStatHost *)buf_stat_ref.contents;
        printf("[W56-4 fg_ane_unpack_m1] tg_max_diff=%.3e fb_max_diff=%.3e stat=(%u,%u,%u,%u) ref=(%u,%u,%u,%u)\n",
               max_up_tg, max_up_fb,
               st_w56->sum_sad, st_w56->hi_cnt, st_w56->total_cnt, st_w56->nz_cnt,
               st_ref->sum_sad, st_ref->hi_cnt, st_ref->total_cnt, st_ref->nz_cnt);
        CHECK(max_up_tg < 1e-3, "fg_ane_unpack_m1 16x16 TG-SRAM matches W55 scalar ref (< 1e-3)");
        CHECK(max_up_fb < 1e-3, "fg_ane_unpack_m1 8x8 fallback matches W55 scalar ref (< 1e-3)");
        CHECK(st_w56->sum_sad == st_ref->sum_sad && st_w56->hi_cnt == st_ref->hi_cnt &&
              st_w56->total_cnt == st_ref->total_cnt && st_w56->nz_cnt == st_ref->nz_cnt,
              "fg_ane_unpack_m1 TG-level atomic counters match W55 ref exactly");
        CHECK(st_fb->sum_sad == st_ref->sum_sad && st_fb->hi_cnt == st_ref->hi_cnt &&
              st_fb->total_cnt == st_ref->total_cnt && st_fb->nz_cnt == st_ref->nz_cnt,
              "fg_ane_unpack_m1 8x8 fallback atomic counters match W55 ref exactly");
        free(m_w56); free(m_fb); free(m_ref);
    }

    free(src_px); free(g_px); free(cur_l1_px); free(prev_l1_px);
    printf("w56_harness: %d checks, %d failed\n", g_checks, g_failed);
    return g_failed ? 1 : 0;
} }
"""


class TestW56NdvePresentAndFramegenDietStatic(unittest.TestCase):
    def test_pure_lf_all_owned_files(self) -> None:
        owned = [NDVE_INC, AUTOHDR_INC, FRAMEGEN_INC, PRESENT_METAL, FRAMEGEN_METAL, THIS_TEST]
        for p in owned:
            self.assertTrue(p.exists(), f"Missing owned file: {p}")
            self.assertNotIn(b"\r", p.read_bytes(), f"CR byte found in {p}")

    def test_present_metal_hygiene_contracts_and_w56_optimizations(self) -> None:
        src = PRESENT_METAL.read_text(encoding="utf-8")
        code = _strip_c_comments(src)

        unsuffixed = re.findall(r"\b\d+(?:\.\d+[eE][+-]?\d+|\.\d+|[eE][+-]?\d+)(?![fFhH\w])", code)
        self.assertEqual(unsuffixed, [], f"Unsuffixed float literals in present.metal: {unsuffixed}")
        pow_calls = re.findall(r"\bpow\s*\(", code)
        self.assertEqual(pow_calls, [], f"Legacy pow() calls in present.metal: {pow_calls}")

        # Preserve all existing static helpers and 17+ kernel/fragment/vertex entrypoints
        for sym in (
            "srgb_to_linear(",
            "linear_to_srgb(",
            "auto_hdr_p3(",
            "gain_tex.gather(",
            "bt2020_to_rec709(",
            "vertex V vs(",
            "fragment float4 fs(",
            "vertex TouchV vs_touch(",
            "fragment float4 fs_touch(",
            "fragment float4 fs_touch_grey(",
            "fragment float4 fs_rcas(",
            "fragment float4 fs_p3(",
            "fragment float4 fs_rcas_p3(",
            "fragment float4 fs_edr(",
            "fragment float4 fs_rcas_edr(",
            "fragment float4 fs_edr_neural(",
            "fragment float4 fs_rcas_edr_neural(",
            "fragment float4 fs_hdr_to_sdr(",
            "kernel void autohdr_downsample(",
            "kernel void autohdr_coarse_box(",
            "kernel void autohdr_coarse(",
            "kernel void autohdr_mpp_gain(",
            "kernel void autohdr_ml_pack(",
            "kernel void autohdr_ml_apply(",
            "kernel void autohdr_gain_smooth(",
        ):
            self.assertIn(sym, src, f"Missing preserved symbol in present.metal: {sym}")

        # ah_srgb_to_p3_exp uses polynomial EOTF
        ah_eotf = _extract_fn_body(code, "static inline float3 ah_srgb_to_p3_exp(")
        self.assertIn("srgb_to_linear_poly(rgb)", ah_eotf)
        self.assertNotIn("srgb_to_linear(rgb)", ah_eotf)

        # Bit-exact dark/midtone & peak<=1 early-out BEFORE gain_tex.gather()
        neural_p3 = _extract_fn_body(code, "static float3 auto_hdr_neural_p3(")
        idx_tsh_ret = neural_p3.find("if (t_sh <= 0.0f) return p3;")
        idx_peak_ret = neural_p3.find("if (peak <= 1.0f) return edr_soft_clip(p3, 1.0f);")
        idx_gather = neural_p3.find("gain_tex.gather(")
        self.assertGreater(idx_tsh_ret, 0, "Missing dark/midtone early-out in auto_hdr_neural_p3")
        self.assertGreater(idx_peak_ret, 0, "Missing peak<=1.0 early-out in auto_hdr_neural_p3")
        self.assertGreater(idx_gather, idx_tsh_ret, "Dark/midtone early-out must precede gain_tex.gather()")
        self.assertGreater(idx_gather, idx_peak_ret, "peak<=1.0 early-out must precede gain_tex.gather()")

        # 128-lane parallel c3 head + fast::exp in autohdr_mpp_gain
        mpp_body = _extract_fn_body(code, "kernel void autohdr_mpp_gain(")
        self.assertIn("simd_shuffle_xor(acc0, 1u)", mpp_body)
        self.assertIn("simd_shuffle_xor(acc1, 1u)", mpp_body)
        self.assertNotIn("if (li < 64u)", mpp_body, "autohdr_mpp_gain must not idle lanes 64..127")
        self.assertGreaterEqual(mpp_body.count("fast::exp("), 4)
        self.assertEqual(re.findall(r"(?<!fast::)\bexp\s*\(", mpp_body), [])

    def test_framegen_metal_tg_sram_atomic_and_fast_exp_diet(self) -> None:
        src = FRAMEGEN_METAL.read_text(encoding="utf-8")
        code = _strip_c_comments(src)

        self.assertIn("threadgroup half h1_tg[16 * 16 * 16];", src)
        self.assertIn("kernel void fg_ane_pack_l1(", src)
        self.assertIn("kernel void fg_ane_unpack_m1(", src)
        self.assertEqual(re.findall(r"\bpow\s*\(", code), [])

        pack_body = _extract_fn_body(code, "kernel void fg_ane_pack_l1(")
        self.assertIn("threadgroup half tg_c[18][18], tg_p[18][18];", pack_body)
        self.assertIn("if (nt.x == 16u && nt.y == 16u)", pack_body)
        self.assertIn("threadgroup_barrier(mem_flags::mem_threadgroup);", pack_body)
        self.assertIn("clamp(uv + du", pack_body, "Non-16x16 scalar fallback must be preserved")

        unpack_body = _extract_fn_body(code, "kernel void fg_ane_unpack_m1(")
        self.assertIn("threadgroup half tg_cur[18][18];", unpack_body)
        self.assertIn("threadgroup uint sh[8][4];", unpack_body)
        self.assertIn("nt.x == 16u && nt.y == 16u", unpack_body)
        self.assertIn("mv.x == 0.0f && mv.y == 0.0f", unpack_body)
        self.assertIn("fast::exp(", unpack_body)
        self.assertEqual(re.findall(r"(?<!fast::)\bexp\s*\(", unpack_body), [])
        self.assertIn("fg_load3x3(cur_l1", unpack_body, "Non-16x16 fg_load3x3 fallback must be preserved")

        mpp_body = _extract_fn_body(code, "kernel void fg_mpp_flow_l1(")
        self.assertGreaterEqual(mpp_body.count("fast::exp("), 3)
        self.assertEqual(re.findall(r"(?<!fast::)\bexp\s*\(", mpp_body), [])

    def test_nvn_ndve_inc_scene_cut_race_fix_and_barrier_diet(self) -> None:
        src = NDVE_INC.read_text(encoding="utf-8")
        code = _strip_c_comments(src)

        for sym in (
            "ndve_ane_on(",
            "ndve_ane_wanted(",
            "ndve_ane_power_step_aside(",
            "static void ndve_build_rollback(void)",
            "static uint64_t ndve_trim(int level, uint64_t fence)",
        ):
            self.assertIn(sym, src, f"Missing preserved NDVE symbol: {sym}")

        mem_body = _extract_fn_body(code, "static int ndve_ane_mem(void)")
        self.assertIn("memset(g_nd.ane_out[s].contents, 0, nbytes);", mem_body)

        sub_body = _extract_fn_body(code, "static int ndve_ane_submit(")
        self.assertIn("const int slot = (done >= 0) ? (done ^ 1) : (g_nd.ane_next_slot & 1);", sub_body)
        self.assertIn("const int can_pack = (slot != done) && !atomic_load_explicit(&g_nd.ane_busy[slot], memory_order_acquire);", sub_body)
        self.assertIn("if (can_pack && target == rgba)", sub_body)
        self.assertNotIn("beforeQueueStages:MTLStageAll", sub_body)

        enc_body = _extract_fn_body(code, "static int ndve_encode(")
        self.assertNotIn("resource_vis()", enc_body, "Private-scratch barriers in ndve_encode must use Device visibility")
        self.assertNotIn("beforeQueueStages:MTLStageAll", enc_body)
        self.assertGreaterEqual(enc_body.count("MTL4VisibilityOptionDevice"), 2)

        rs_body = _extract_fn_body(code, "static int ndve_resample(")
        self.assertNotIn("resource_vis()", rs_body)
        self.assertNotIn("beforeQueueStages:MTLStageAll", rs_body)
        self.assertIn("MTL4VisibilityOptionDevice", rs_body)

        cmp_body = _extract_fn_body(code, "static void ndve_compare(")
        self.assertNotIn("beforeQueueStages:MTLStageAll", cmp_body)

        mfx_body = _extract_fn_body(code, "static int ndve_mfx_scale(")
        self.assertIn("if (sin) mfx_order();", mfx_body)
        self.assertEqual(
            len(re.findall(r"beforeQueueStages:MTLStageAll", mfx_body)),
            1,
            "Only !sin input-copy pre-MetalFX barrier should remain in ndve_mfx_scale",
        )

        dm_vars = set(re.findall(r'"(DM_[A-Z0-9_]+)"', src))
        allowed_ndve = {"DM_NDVE_ANE", "DM_NDVE_ENGINE", "DM_PRESET"}
        self.assertTrue(dm_vars.issubset(allowed_ndve), f"Unexpected DM_* in nvn_ndve.inc: {dm_vars - allowed_ndve}")

    def test_nvn_autohdr_and_nvn_framegen_alignment_barriers_and_guards(self) -> None:
        ah = AUTOHDR_INC.read_text(encoding="utf-8")
        ah_code = _strip_c_comments(ah)
        self.assertIn("static _Atomic uint64_t g_ah_ane_zc_hits;", ah)
        self.assertIn("((NSUInteger)out_len + 63u) & ~(NSUInteger)63u", ah)
        self.assertIn("nvn_ane_eval_f16_zero_copy", ah_code)
        self.assertIn("nvn_ane_eval_f16(", ah_code)
        self.assertIn("atomic_fetch_add_explicit(&g_ah_ane_zc_hits, 1, memory_order_relaxed);", ah_code)
        ah_dm = set(re.findall(r'"(DM_[A-Z0-9_]+)"', ah))
        self.assertTrue(
            ah_dm.issubset({"DM_AUTO_HDR", "DM_PRESET", "DM_AUTOHDR_MPP", "DM_AUTOHDR_ANE"}),
            f"Unexpected DM_* in nvn_autohdr.inc: {ah_dm}",
        )

        fg = FRAMEGEN_INC.read_text(encoding="utf-8")
        fg_code = _strip_c_comments(fg)
        self.assertIn("nvn_ane_eval_f16_zero_copy(", fg)
        bufs_body = _extract_fn_body(fg_code, "static int fg_ane_ensure_bufs(void)")
        self.assertIn("((NSUInteger)out_bytes + 63u) & ~(NSUInteger)63u", bufs_body)
        rel_body = _extract_fn_body(fg_code, "static int64_t fg_link_release(")
        self.assertIn("if (!atomic_load_explicit(&g_fg_ane_busy[s], memory_order_acquire))", rel_body)
        self.assertIn(
            "[re barrierAfterStages:MTLStageFragment beforeQueueStages:MTLStageAll visibilityOptions:MTL4VisibilityOptionDevice];",
            fg_code,
        )
        self.assertIn(
            "[ce barrierAfterStages:MTLStageBlit beforeQueueStages:MTLStageAll visibilityOptions:MTL4VisibilityOptionDevice];",
            fg_code,
        )
        fg_dm = set(re.findall(r'"(DM_[A-Z0-9_]+)"', fg))
        allowed_fg = {
            "DM_FRAMEGEN", "DM_FRAMEGEN_MOTION", "DM_FRAMEGEN_HOST_MOTION", "DM_FRAMEGEN_JITTER",
            "DM_FRAMEGEN_120", "DM_FRAMEGEN_MODE", "DM_FRAMEGEN_ECO", "DM_FRAMEGEN_VEL_SCALE",
            "DM_FRAMEGEN_MAX_1080", "DM_PRESET", "DM_FRAMEGEN_ANE", "DM_FRAMEGEN_SHOT",
        }
        self.assertTrue(fg_dm.issubset(allowed_fg), f"Unexpected DM_* in nvn_framegen.inc: {fg_dm - allowed_fg}")


@unittest.skipUnless(sys.platform == "darwin", "Metal 4 GPU tests require macOS Apple Silicon")
class TestW56NdvePresentAndFramegenDietDarwin(unittest.TestCase):
    def test_w56_metal4_compile_parity_and_timing(self) -> None:
        with tempfile.TemporaryDirectory(prefix="w56_diet_") as td:
            td_path = Path(td)
            pres_lib = td_path / "present.metallib"
            fg_lib = td_path / "framegen.metallib"
            ref_msl = td_path / "w55_ref.metal"
            ref_lib = td_path / "w55_ref.metallib"
            src_m = td_path / "t_w56_diet.m"
            exe = td_path / "t_w56_diet"

            for msl_path, out_lib, label in (
                (PRESENT_METAL, pres_lib, "present.metal"),
                (FRAMEGEN_METAL, fg_lib, "framegen.metal"),
            ):
                ml_res = subprocess.run(
                    [
                        "xcrun", "-sdk", "macosx", "metal",
                        "-mmacosx-version-min=27.0", "-std=metal4.1",
                        "-o", str(out_lib), str(msl_path),
                    ],
                    capture_output=True,
                    text=True,
                )
                self.assertEqual(ml_res.returncode, 0, f"{label} Metal 4.1 compile failed:\n{ml_res.stderr}")
                self.assertNotIn(
                    "warning:",
                    ml_res.stderr.lower(),
                    f"{label} emitted compiler warnings:\n{ml_res.stderr}",
                )

            ref_msl.write_bytes(W55_REF_MSL.encode("utf-8"))
            ref_res = subprocess.run(
                [
                    "xcrun", "-sdk", "macosx", "metal",
                    "-mmacosx-version-min=27.0", "-std=metal4.1",
                    "-o", str(ref_lib), str(ref_msl),
                ],
                capture_output=True,
                text=True,
            )
            self.assertEqual(ref_res.returncode, 0, f"w55_ref.metal compile failed:\n{ref_res.stderr}")

            src_m.write_bytes(W56_HARNESS_M.encode("utf-8"))
            cc_res = subprocess.run(
                [
                    "clang", "-O2", "-g", "-Wall", "-Wextra", "-fobjc-arc",
                    f"-I{GFX_TESTS_DIR}",
                    f"-I{NVN_DIR}",
                    "-o", str(exe),
                    str(src_m),
                    "-framework", "Metal",
                    "-framework", "Foundation",
                ],
                capture_output=True,
                text=True,
            )
            self.assertEqual(cc_res.returncode, 0, f"ObjC harness compile failed:\n{cc_res.stderr}")

            env_val = dict(os.environ, MTL_DEBUG_LAYER="1")
            res_val = subprocess.run(
                [str(exe), str(pres_lib), str(fg_lib), str(ref_lib)],
                capture_output=True,
                text=True,
                env=env_val,
            )
            if res_val.returncode == 2:
                self.skipTest(res_val.stdout.strip() or "No Metal 4 device")
            if res_val.stdout:
                sys.stdout.write("\n[w56 parity MTL_DEBUG_LAYER=1]\n" + res_val.stdout)
                sys.stdout.flush()
            self.assertEqual(
                res_val.returncode,
                0,
                f"W56 validation failed:\nSTDOUT:\n{res_val.stdout}\nSTDERR:\n{res_val.stderr}",
            )
            self.assertIn("0 failed", res_val.stdout)

            env_bench = dict(os.environ)
            env_bench.pop("MTL_DEBUG_LAYER", None)
            res_bench = subprocess.run(
                [str(exe), str(pres_lib), str(fg_lib), str(ref_lib), "--bench"],
                capture_output=True,
                text=True,
                env=env_bench,
            )
            if res_bench.stdout:
                sys.stdout.write("\n[w56 GPU bench]\n" + res_bench.stdout)
                sys.stdout.flush()
            self.assertEqual(
                res_bench.returncode,
                0,
                f"W56 bench failed:\nSTDOUT:\n{res_bench.stdout}\nSTDERR:\n{res_bench.stderr}",
            )
            self.assertIn("0 failed", res_bench.stdout)


if __name__ == "__main__":
    unittest.main()
