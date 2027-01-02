// Frame generation host compute shaders (dm/gfx/nvn/nvn_framegen.inc, host_msl_lib "framegen").
// Compiled offline at build time via host_msl.py (-std=metal4.1) so frame generation never calls newLibraryWithSource: at run time.
// Kernels:
//   fg_resample_motion  -- resamples full-resolution DLSS or aspect-matched engine velocity buffers into input-size RG16F motion
//   fg_me_pyramid       -- fused single-pass 16x16 threadgroup 3-level luma pyramid (L0, L1, L2, half writes) with threadgroup memory reduction
//   fg_me_coarse        -- fixed 8x8 coarse L2 block match (10x10 cur + motion-anchored 20x20 prev TG-SRAM + temporal dedup + early exit + 2-step +/-2/+/-1 diamond + SAD-reusing parabolic fit + simd_sum stats)
//   fg_me_finalize_cut  -- 1-thread GPU scene-cut verdict from coarse SAD statistics (kept for library entrypoint compatibility; runtime uses inline fg_stat_is_cut)
//   fg_me_refine_l1     -- fixed 8x8 L1 refinement with inline scene-cut/still bypass, 10x10 cur + motion-anchored 24x24 prev TG-SRAM, L2 seed dedup + early exit, 2-step +/-2/+/-1 diamond + SAD-reusing parabolic sub-texel fit, and fused 6-ch Core AI tensor pack
//   fg_me_solve_l0      -- fixed 8x8 L0 motion solve (bit-exact zero-motion tile fast path skipping depth/SAD/indirect atomics, SG-balanced 10x10 TG cur_l0/zprev0/dep0 + 6x6 TG m1/dep1 + 32-entry tg_m1_far +/-3 cut-guard cross cache, 5-cand L1 TMU bilinear SAD + zero-motion + static-HUD guard) + L0 cut-guard alpha map + active-tile indirect compaction
//   fg_me_upsample_m0   -- 2x2 pixel-per-thread zero-TG-SRAM, zero-barrier register-cached depth-guided bilateral gather of L0 motion (zero-divide exact4x fast path + deferred depth scale on uniform 4-pixel fast-out, stationary/cut bypass)
//   fg_me_upsample_mot  -- legacy full-res upsample (kept for library entrypoint compatibility; runtime uses fg_me_solve_l0 + fg_me_upsample_m0)
//   fg_cut_guard_vs/fs  -- active-tile indirect hardware-blended render pass over g_fg_out (1-L0-texel margin, bilinear cut_l0 discard, preserves lossless compression on g_fg_out)
//   fg_me_cut_guard     -- legacy full-res compute cut-guard (kept for library entrypoint compatibility; runtime uses fg_cut_guard_vs/fs active-tile render pass)
//   fg_ml_pack_l1       -- standalone 6-channel 128B-strided FP16 MTLTensor packer (kept for library entrypoint compatibility; runtime fuses packing into fg_me_refine_l1)
//   fg_ml_apply_l1      -- fixed 16x16 Core AI residual blend with 18x18 TG cur_l1 tile cache, hoisted negligible-residual/NaN fast skip ahead of prev_l1/contrast reads, static-HUD guard, and 3x3 SAD non-degradation guard
//   fg_mpp_flow_l1      -- fused 8x8-tile (128-thread, 4-simdgroup) inline MPPTensorOpsConvolution2d optical-flow CNN (TG-SRAM cached biases/c3 head & 8x8 tg_bm reuse, all-tile static early-out, 64-lane head + 128-thread parallel 3x3 SAD arbitration)
//   fg_mpp_matmul16x16  -- Metal 4.1 MetalPerformancePrimitives matmul2d (16x16x16) kernel targeting Apple GPU Neural Accelerators / SIMD groups
#include <metal_stdlib>
#include <MetalPerformancePrimitives/MetalPerformancePrimitives.h>
#if __METAL_VERSION__ >= 400 && __has_include(<MetalPerformancePrimitives/MPPTensorOpsConvolution2d.h>)
#include <MetalPerformancePrimitives/MPPTensorOpsConvolution2d.h>
#endif
using namespace metal;

struct FgRsParams {
  float mox, moy, sx, sy, inv_sw, inv_sh;
  uint iw, ih;
  float min_u, min_v, max_u, max_v;
};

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

struct FgMeStatRo {
  uint sum_sad;
  uint hi_cnt;
  uint total_cnt;
  uint cut;
  uint nz_cnt;
  uint pad0;
  uint pad1;
  uint pad2;
};

struct FgMeIndirectArgs {
  uint vertexCount;
  atomic_uint instanceCount;
  uint vertexStart;
  uint baseInstance;
};

template <access A>
static inline void fg_load3x3(
    texture2d<half, A> tex, int2 p, int w, int h,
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

static inline void fg_load3x3_reuse_center(
    texture2d<half, access::read> tex, int2 p, int w, int h, half center,
    thread half3 &r0, thread half3 &r1, thread half3 &r2) {
  uint x0 = uint(clamp(p.x - 1, 0, w - 1));
  uint x1 = uint(clamp(p.x,     0, w - 1));
  uint x2 = uint(clamp(p.x + 1, 0, w - 1));
  uint y0 = uint(clamp(p.y - 1, 0, h - 1));
  uint y1 = uint(clamp(p.y,     0, h - 1));
  uint y2 = uint(clamp(p.y + 1, 0, h - 1));
  r0 = half3(tex.read(uint2(x0, y0)).x, tex.read(uint2(x1, y0)).x, tex.read(uint2(x2, y0)).x);
  r1 = half3(tex.read(uint2(x0, y1)).x, center,                    tex.read(uint2(x2, y1)).x);
  r2 = half3(tex.read(uint2(x0, y2)).x, tex.read(uint2(x1, y2)).x, tex.read(uint2(x2, y2)).x);
}

static inline void fg_cut_tap(
    texture2d<half, access::read> m1, int qx, int qy,
    thread float &best_mag, thread float2 &bg_v) {
  float2 mv = float2(m1.read(uint2(uint(qx), uint(qy))).xy);
  float mag = fabs(mv.x) + fabs(mv.y);
  if (mag > best_mag) { best_mag = mag; bg_v = mv; }
}

static inline void fg_cut_tap_val(
    half2 mv_h, thread float &best_mag, thread float2 &bg_v) {
  float2 mv = float2(mv_h);
  float mag = fabs(mv.x) + fabs(mv.y);
  if (mag > best_mag) { best_mag = mag; bg_v = mv; }
}

template <access A>
static inline float fg_sad3x3_cached(
    half3 r0, half3 r1, half3 r2,
    texture2d<half, A> prev, int2 p, int w, int h) {
  half3 p0, p1, p2;
  fg_load3x3(prev, p, w, h, p0, p1, p2);
  half3 d = abs(r0 - p0) + abs(r1 - p1) + abs(r2 - p2);
  return float(d.x + d.y + d.z) * (1.0f / 9.0f);
}

template <uint W, uint H, access A>
static inline float fg_sad3x3_tg(
    half3 r0, half3 r1, half3 r2,
    int2 p, int2 win0,
    threadgroup const half *tg_prev,
    texture2d<half, A> prev, int w, int h) {
  int2 rel = p - win0;
  half3 p0, p1, p2;
  if (uint(rel.x - 1) < (W - 2u) && uint(rel.y - 1) < (H - 2u)) {
    uint rx = uint(rel.x);
    uint row1 = uint(rel.y) * W;
    uint row0 = row1 - W;
    uint row2 = row1 + W;
    p0 = half3(tg_prev[row0 + rx - 1u], tg_prev[row0 + rx], tg_prev[row0 + rx + 1u]);
    p1 = half3(tg_prev[row1 + rx - 1u], tg_prev[row1 + rx], tg_prev[row1 + rx + 1u]);
    p2 = half3(tg_prev[row2 + rx - 1u], tg_prev[row2 + rx], tg_prev[row2 + rx + 1u]);
  } else {
    fg_load3x3(prev, p, w, h, p0, p1, p2);
  }
  // Hybrid 3x3 SAD + zero-mean ZSAD + Fixstars libSGM 4-pair symmetric Census (0 extra loads, 0 on identical patches)
  half3 d = abs(r0 - p0) + abs(r1 - p1) + abs(r2 - p2);
  float sad = float(d.x + d.y + d.z) * (1.0f / 9.0f);
  half mr = (r0.x + r0.y + r0.z + r1.x + r1.y + r1.z + r2.x + r2.y + r2.z) * half(0.11111111h);
  half mp = (p0.x + p0.y + p0.z + p1.x + p1.y + p1.z + p2.x + p2.y + p2.z) * half(0.11111111h);
  half dm = mr - mp;
  half3 zd = abs((r0 - p0) - dm) + abs((r1 - p1) - dm) + abs((r2 - p2) - dm);
  float zsad = float(zd.x + zd.y + zd.z) * (1.0f / 9.0f);
  const half eps = half(0.008h);
  uint cb = ((r0.x > r2.z + eps) ? 1u : 0u) | ((r0.y > r2.y + eps) ? 2u : 0u)
          | ((r0.z > r2.x + eps) ? 4u : 0u) | ((r1.x > r1.z + eps) ? 8u : 0u);
  uint pb = ((p0.x > p2.z + eps) ? 1u : 0u) | ((p0.y > p2.y + eps) ? 2u : 0u)
          | ((p0.z > p2.x + eps) ? 4u : 0u) | ((p1.x > p1.z + eps) ? 8u : 0u);
  float census_pen = float(popcount(cb ^ pb)) * 0.015f;
  return fma(0.75f, sad, fma(0.25f, zsad, census_pen));
}

constant int2 k_fg_card_offs[4] = { int2(-1, 0), int2(1, 0), int2(0, -1), int2(0, 1) };
constant int2 k_fg_r2_offs[8] = {
  int2(-2,  0), int2( 2,  0), int2( 0, -2), int2( 0,  2),
  int2(-2, -2), int2( 2, -2), int2(-2,  2), int2( 2,  2)
};
// Isotropic 8-pt ring at Euclidean radius ~3.0 (cardinals +/-3 at r=3.00, diagonals +/-2 at r=2.83)
// used for stage-0 coarse acquisition; 100% TG-SRAM hit inside tg_prev2[20][20] at anchor=0.
constant int2 k_fg_r3_ring[8] = {
  int2(-3,  0), int2( 3,  0), int2( 0, -3), int2( 0,  3),
  int2(-2, -2), int2( 2, -2), int2(-2,  2), int2( 2,  2)
};
constant int2 k_fg_r3_offs[8] = {
  int2(-3,  0), int2( 3,  0), int2( 0, -3), int2( 0,  3),
  int2(-3, -3), int2( 3, -3), int2(-3,  3), int2( 3,  3)
};
constant int2 k_fg_r6_offs[16] = {
  int2(-6, -6), int2(-3, -6), int2( 0, -6), int2( 3, -6), int2( 6, -6),
  int2(-6, -3),                                           int2( 6, -3),
  int2(-6,  0),                                           int2( 6,  0),
  int2(-6,  3),                                           int2( 6,  3),
  int2(-6,  6), int2(-3,  6), int2( 0,  6), int2( 3,  6), int2( 6,  6)
};
constant int2 k_fg_all_diags[4] = { int2(-1, -1), int2(1, -1), int2(-1, 1), int2(1, 1) };
constant uchar k_fg_diag_ord[4][4] = {
  { 0u, 2u, 1u, 3u }, // card_win==0 (-1,0): (-1,-1), (-1,+1), (+1,-1), (+1,+1)
  { 1u, 3u, 0u, 2u }, // card_win==1 (+1,0): (+1,-1), (+1,+1), (-1,-1), (-1,+1)
  { 0u, 1u, 2u, 3u }, // card_win==2 (0,-1): (-1,-1), (+1,-1), (-1,+1), (+1,+1)
  { 2u, 3u, 0u, 1u }, // card_win==3 (0,+1): (-1,+1), (+1,+1), (-1,-1), (+1,-1)
};

// Adaptive 2-step +/-1 / +/-2 diamond search over motion-anchored TG-SRAM with
// SAD-reusing parabolic sub-texel fit. Compact 4-call-site loop keeps Apple GPU
// register pressure minimal (zero spill):
//   - Pass 0 probes the 4 unit cardinals (+ directional/full unit diagonals) around c0.
//     If c0 remains winner with best_raw < early_thr, skips diagonals & radius-2 completely
//     and reuses (sx0, sx1, sy0, sy1) directly in the parabolic fit (4 SADs total, 0 extra!).
//     If best_raw >= early_thr, probes the 8 radius-2 offsets ((+-2,0),(0,+-2),(+-2,+-2))
//     around c0 and, if best_d shifted beyond unit range, runs Pass 1 unit polish around c1.
template <uint W, uint H, int LIM, access A>
static inline void fg_diamond_refine(
    half3 r0, half3 r1, half3 r2,
    int2 c, int2 win0,
    threadgroup const half *tg_prev,
    texture2d<half, A> prev, int iw, int ih,
    float raw_zero, float pen_w, float early_thr,
    thread int2 &best_d, thread float &best_raw, thread float &best_cost,
    thread float &dx_sub, thread float &dy_sub) {
  dx_sub = 0.0f;
  dy_sub = 0.0f;
  if (best_d.x == 0 && best_d.y == 0 && best_raw < 0.001f) return;

  int2 c_base = best_d;
  float c_base_raw = best_raw;
  float card_sad[4] = { 0.0f, 0.0f, 0.0f, 0.0f };
  float diag_sad[2] = { 0.0f, 0.0f };
  int card_win = -1;
  int diag_win = -1;
  bool diag_is_adj2 = false;

  for (int pass = 0; pass < 2; pass++) {
    c_base = best_d;
    c_base_raw = best_raw;
    card_win = -1;
    diag_win = -1;
    diag_is_adj2 = false;

    // Unit Diamond: probe 4 cardinal neighbors around c_base, recording (sx0, sx1, sy0, sy1)
    for (int k = 0; k < 4; k++) {
      int2 d = c_base + k_fg_card_offs[k];
      float raw = (d.x == 0 && d.y == 0) ? raw_zero
                : fg_sad3x3_tg<W, H>(r0, r1, r2, c + d, win0, tg_prev, prev, iw, ih);
      card_sad[k] = raw;
      if (LIM == 0 || (abs(d.x) <= LIM && abs(d.y) <= LIM)) {
        float cost = raw + pen_w * float(abs(d.x) + abs(d.y));
        if (cost < best_cost) { best_cost = cost; best_raw = raw; best_d = d; card_win = k; }
      }
    }

    // Fast exit: c_base stayed winner with low SAD -> reuse card_sad[4] directly (0 extra SADs!)
    if (card_win < 0 && best_raw < early_thr) break;

    // Directional / full unit diagonals around c_base (indices 0,1 are always adjacent to card_win)
    int n_diag = (card_win >= 0) ? 2 : ((pass == 0) ? 4 : 0);
    diag_is_adj2 = (card_win >= 0);
    int ord_row = (card_win >= 0) ? card_win : 2;

    for (int k = 0; k < n_diag; k++) {
      int2 d = c_base + k_fg_all_diags[k_fg_diag_ord[ord_row][k]];
      float raw = (d.x == 0 && d.y == 0) ? raw_zero
                : fg_sad3x3_tg<W, H>(r0, r1, r2, c + d, win0, tg_prev, prev, iw, ih);
      if (k < 2) diag_sad[k] = raw;
      if (LIM == 0 || (abs(d.x) <= LIM && abs(d.y) <= LIM)) {
        float cost = raw + pen_w * float(abs(d.x) + abs(d.y));
        if (cost < best_cost) { best_cost = cost; best_raw = raw; best_d = d; diag_win = k; }
      }
      // If cardinal won and its 2 adjacent diagonals didn't drop below early_thr on pass 0,
      // extend to the remaining 2 unit diagonals before expanding to radius-2.
      if (pass == 0 && k == 1 && n_diag == 2 && best_raw >= early_thr) {
        n_diag = 4;
      }
    }

    if (pass == 1 || best_raw < early_thr) break;

    // Radius-2 Large Diamond + Diagonals around c_base (only when unit step didn't hit early_thr)
    int2 pre_r2 = best_d;
    bool r2_moved = false;
    for (int k = 0; k < 8; k++) {
      int2 d = c_base + k_fg_r2_offs[k];
      if (LIM > 0 && (abs(d.x) > LIM || abs(d.y) > LIM)) continue;
      float pen = pen_w * float(abs(d.x) + abs(d.y));
      if (pen >= best_cost) continue;
      float raw = (d.x == 0 && d.y == 0) ? raw_zero
                : fg_sad3x3_tg<W, H>(r0, r1, r2, c + d, win0, tg_prev, prev, iw, ih);
      float cost = raw + pen;
      if (cost < best_cost) { best_cost = cost; best_raw = raw; best_d = d; r2_moved = true; }
    }
    // If best_d stayed at c_base, we already have card_sad[4] around best_d; otherwise run Pass 1 polish around best_d
    if (!r2_moved && pre_r2.x == c_base.x && pre_r2.y == c_base.y) break;
  }

  // Parabolic sub-texel fit around best_d, reusing card_sad / diag_sad / c_base_raw whenever available
  float cxm, cxp, cym, cyp;
  if (best_d.x == c_base.x && best_d.y == c_base.y) {
    cxm = card_sad[0]; cxp = card_sad[1]; cym = card_sad[2]; cyp = card_sad[3];
  } else {
    int2 miss_d[2];
    float miss_s[2] = { 0.0f, 0.0f };
    int n_miss = 1;
    if (diag_win < 0 && card_win >= 0 && diag_is_adj2) {
      miss_d[0] = best_d + k_fg_card_offs[card_win];
    } else {
      int2 delta = best_d - c_base;
      miss_d[0] = best_d + int2(delta.x, 0);
      miss_d[1] = best_d + int2(0, delta.y);
      n_miss = 2;
    }
    for (int k = 0; k < n_miss; k++) {
      int2 d = miss_d[k];
      miss_s[k] = (d.x == 0 && d.y == 0) ? raw_zero
                : fg_sad3x3_tg<W, H>(r0, r1, r2, c + d, win0, tg_prev, prev, iw, ih);
    }
    if (diag_win < 0 && card_win >= 0 && diag_is_adj2) {
      if (card_win == 0)      { cxm = miss_s[0]; cxp = c_base_raw; cym = diag_sad[0]; cyp = diag_sad[1]; }
      else if (card_win == 1) { cxm = c_base_raw; cxp = miss_s[0]; cym = diag_sad[0]; cyp = diag_sad[1]; }
      else if (card_win == 2) { cxm = diag_sad[0]; cxp = diag_sad[1]; cym = miss_s[0]; cyp = c_base_raw; }
      else                    { cxm = diag_sad[0]; cxp = diag_sad[1]; cym = c_base_raw; cyp = miss_s[0]; }
    } else {
      int2 delta = best_d - c_base;
      float s_xin = (delta.y < 0) ? card_sad[2] : card_sad[3];
      float s_yin = (delta.x < 0) ? card_sad[0] : card_sad[1];
      cxm = (delta.x < 0) ? miss_s[0] : s_xin;
      cxp = (delta.x < 0) ? s_xin     : miss_s[0];
      cym = (delta.y < 0) ? miss_s[1] : s_yin;
      cyp = (delta.y < 0) ? s_yin     : miss_s[1];
    }
  }

  float c0 = best_raw;
  if (!(best_d.x == 0 && best_d.y == 0 && c0 < 0.001f)) {
    float denx = cxm - 2.0f * c0 + cxp;
    if (denx > 1e-4f) dx_sub = clamp(0.5f * (cxm - cxp) / denx, -0.5f, 0.5f);
    float deny = cym - 2.0f * c0 + cyp;
    if (deny > 1e-4f) dy_sub = clamp(0.5f * (cym - cyp) / deny, -0.5f, 0.5f);
  }
}

static inline half fg_sad3x3_sample_sum(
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
  return d.x + d.y + d.z;
}

static inline float fg_sad3x3_sample(
    half3 r0, half3 r1, half3 r2,
    texture2d<half, access::sample> prev, sampler samp,
    float2 p, float2 inv_sz) {
  return float(fg_sad3x3_sample_sum(r0, r1, r2, prev, samp, p, inv_sz)) * (1.0f / 9.0f);
}

static inline bool fg_stat_is_cut(uint tot, uint sum, uint hi) {
  if (tot == 0u) return false;
  float inv_tot = 1.0f / float(tot);
  float mean_sad = float(sum) * (inv_tot * (1.0f / 256.0f));
  float hi_frac = float(hi) * inv_tot;
  return mean_sad > 0.18f && hi_frac > 0.55f;
}

static inline bool fg_stat_is_still(uint tot, uint sum, uint hi, uint nz) {
  return tot > 0u && hi == 0u && nz == 0u && (float(sum) <= float(tot) * (0.003f * 256.0f));
}

kernel void fg_resample_motion(
    texture2d<float, access::sample> src [[texture(0)]],
    texture2d<half, access::write> dst [[texture(1)]],
    sampler samp [[sampler(0)]],
    constant FgRsParams &p [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]) {
  if (gid.x >= p.iw || gid.y >= p.ih) return;
  float2 uv = float2(p.mox + (float(gid.x) + 0.5f) * p.sx, p.moy + (float(gid.y) + 0.5f) * p.sy) * float2(p.inv_sw, p.inv_sh);
  uv = clamp(uv, float2(p.min_u, p.min_v), float2(p.max_u, p.max_v));
  float2 v = src.sample(samp, uv, level(0)).xy;
  dst.write(half4(half(v.x), half(v.y), 0.0h, 0.0h), gid);
}

kernel void fg_me_pyramid(
    texture2d<float, access::sample> col [[texture(0)]],
    texture2d<half, access::write> l0 [[texture(1)]],
    texture2d<half, access::write> l1 [[texture(2)]],
    texture2d<half, access::write> l2 [[texture(3)]],
    sampler samp [[sampler(0)]],
    constant FgMeParams &p [[buffer(0)]],
    uint2 tg [[threadgroup_position_in_grid]],
    uint2 tid [[thread_position_in_threadgroup]]) {
  threadgroup half tg_l0[16][16];
  threadgroup half tg_l1[8][8];
  uint gx = tg.x * 16u + tid.x;
  uint gy = tg.y * 16u + tid.y;
  float2 uv01 = (float2(min(gx, p.w0 - 1u), min(gy, p.h0 - 1u)) + 0.5f) / float2(p.w0, p.h0);
  float2 uv = (p.pyr_du > 0.0f)
      ? clamp(float2(p.pyr_u0, p.pyr_v0) + uv01 * float2(p.pyr_du, p.pyr_dv),
              float2(p.pyr_umin, p.pyr_vmin), float2(p.pyr_umax, p.pyr_vmax))
      : uv01;
  float3 rgb = col.sample(samp, uv, level(0)).rgb;
  half y = half(saturate(dot(rgb, float3(0.299f, 0.587f, 0.114f))));
  tg_l0[tid.y][tid.x] = y;
  if (gx < p.w0 && gy < p.h0) {
    l0.write(half4(y, 0.0h, 0.0h, 0.0h), uint2(gx, gy));
  }
  threadgroup_barrier(mem_flags::mem_threadgroup);
  uint l1_w = l1.get_width(), l1_h = l1.get_height();
  if (tid.x < 8u && tid.y < 8u) {
    uint2 g1 = tg * 8u + tid;
    half v1 = half(0.25f) * (tg_l0[tid.y * 2u][tid.x * 2u]
                           + tg_l0[tid.y * 2u][tid.x * 2u + 1u]
                           + tg_l0[tid.y * 2u + 1u][tid.x * 2u]
                           + tg_l0[tid.y * 2u + 1u][tid.x * 2u + 1u]);
    tg_l1[tid.y][tid.x] = v1;
    if (g1.x < l1_w && g1.y < l1_h) {
      l1.write(half4(v1, 0.0h, 0.0h, 0.0h), g1);
    }
  }
  threadgroup_barrier(mem_flags::mem_threadgroup);
  if (tid.x < 4u && tid.y < 4u) {
    uint2 g2 = tg * 4u + tid;
    uint l2_w = l2.get_width(), l2_h = l2.get_height();
    if (g2.x < l2_w && g2.y < l2_h) {
      uint c0 = min(g2.x * 2u, l1_w - 1u) - tg.x * 8u;
      uint c1 = min(g2.x * 2u + 1u, l1_w - 1u) - tg.x * 8u;
      uint r0 = min(g2.y * 2u, l1_h - 1u) - tg.y * 8u;
      uint r1 = min(g2.y * 2u + 1u, l1_h - 1u) - tg.y * 8u;
      half v2 = half(0.25f) * (tg_l1[r0][c0] + tg_l1[r0][c1] + tg_l1[r1][c0] + tg_l1[r1][c1]);
      l2.write(half4(v2, 0.0h, 0.0h, 0.0h), g2);
    }
  }
}

kernel void fg_me_coarse(
    texture2d<half, access::read> cur_l2 [[texture(0)]],
    texture2d<half, access::read> prev_l2 [[texture(1)]],
    texture2d<half, access::write> m2 [[texture(2)]],
    texture2d<half, access::read> prev_m2 [[texture(3)]],
    device FgMeStatMut *stat [[buffer(0)]],
    constant FgMeParams &p [[buffer(1)]],
    uint2 gid [[thread_position_in_grid]],
    uint2 tg [[threadgroup_position_in_grid]],
    uint2 tid [[thread_position_in_threadgroup]],
    uint li [[thread_index_in_threadgroup]],
    uint si [[simdgroup_index_in_threadgroup]],
    uint sl [[thread_index_in_simdgroup]],
    uint nsg [[simdgroups_per_threadgroup]]) {
  uint w = cur_l2.get_width(), h = cur_l2.get_height();
  if (w == 0u || h == 0u) return;
  threadgroup half tg_cur2[10][10];
  threadgroup half tg_prev2[20][20];
  threadgroup int2 tg_anchor2[1];
  int iw = int(w), ih = int(h);
  int bx = int(tg.x * 8u) - 1, by = int(tg.y * 8u) - 1;
  for (uint idx = li; idx < 100u; idx += 64u) {
    uint ty = (idx * 6554u) >> 16u;
    uint tx = idx - ty * 10u;
    uint sx = uint(clamp(bx + int(tx), 0, iw - 1));
    uint sy = uint(clamp(by + int(ty), 0, ih - 1));
    tg_cur2[ty][tx] = cur_l2.read(uint2(sx, sy)).x;
  }
  if (li == 0u) {
    int2 a = int2(0, 0);
    if (p.has_prev_m2 != 0u) {
      int2 ctr = min(int2(int(tg.x * 8u) + 4, int(tg.y * 8u) + 4), int2(iw - 1, ih - 1));
      a = clamp(int2(round(float2(prev_m2.read(uint2(ctr)).xy))), int2(-12), int2(12));
    }
    tg_anchor2[0] = a;
  }
  threadgroup_barrier(mem_flags::mem_threadgroup);
  int2 anchor_mv = tg_anchor2[0];
  int2 win0 = int2(int(tg.x * 8u), int(tg.y * 8u)) + anchor_mv - int2(6, 6);
  for (uint idx = li; idx < 400u; idx += 64u) {
    uint ty = (idx * 3277u) >> 16u;
    uint tx = idx - ty * 20u;
    uint sx = uint(clamp(win0.x + int(tx), 0, iw - 1));
    uint sy = uint(clamp(win0.y + int(ty), 0, ih - 1));
    tg_prev2[ty][tx] = prev_l2.read(uint2(sx, sy)).x;
  }
  threadgroup_barrier(mem_flags::mem_threadgroup);
  uint my_sad = 0u, my_hi = 0u, my_tot = 0u, my_nz = 0u;
  if (gid.x < w && gid.y < h) {
    int2 c = int2(gid);
    half3 r0 = half3(tg_cur2[tid.y][tid.x],      tg_cur2[tid.y][tid.x + 1u],      tg_cur2[tid.y][tid.x + 2u]);
    half3 r1 = half3(tg_cur2[tid.y + 1u][tid.x], tg_cur2[tid.y + 1u][tid.x + 1u], tg_cur2[tid.y + 1u][tid.x + 2u]);
    half3 r2 = half3(tg_cur2[tid.y + 2u][tid.x], tg_cur2[tid.y + 2u][tid.x + 1u], tg_cur2[tid.y + 2u][tid.x + 2u]);
    threadgroup const half *prev_sram = &tg_prev2[0][0];
    int2 best_d = int2(0, 0);
    float raw_zero = fg_sad3x3_tg<20u, 20u>(r0, r1, r2, c, win0, prev_sram, prev_l2, iw, ih);
    float best_raw = raw_zero;
    float best_cost = best_raw;
    if (p.has_prev_m2 != 0u && best_raw >= 0.002f) {
      int2 td0 = clamp(int2(round(float2(prev_m2.read(gid).xy))), int2(-12), int2(12));
      int2 seen0 = int2(0, 0);
      if (td0.x != 0 || td0.y != 0) {
        seen0 = td0;
        float pen0 = 0.003f * float(abs(td0.x) + abs(td0.y));
        if (pen0 < best_cost) {
          float raw0 = fg_sad3x3_tg<20u, 20u>(r0, r1, r2, c + td0, win0, prev_sram, prev_l2, iw, ih);
          float cost0 = raw0 + pen0;
          if (cost0 < best_cost) { best_cost = cost0; best_raw = raw0; best_d = td0; }
        }
      }
      if (!((best_d.x != 0 || best_d.y != 0) && best_raw < 0.010f)) {
        int2 extra[2];
        int n_extra = 0;
        if (td0.x != 0 || td0.y != 0) {
          int2 q_prev = clamp(c + td0, int2(0), int2(iw - 1, ih - 1));
          int2 td1 = clamp(int2(round(float2(prev_m2.read(uint2(q_prev)).xy))), int2(-12), int2(12));
          if ((td1.x != 0 || td1.y != 0) && (td1.x != td0.x || td1.y != td0.y)) extra[n_extra++] = td1;
        } else {
          int2 ql = clamp(c + int2(-2, 0), int2(0), int2(iw - 1, ih - 1));
          int2 qr = clamp(c + int2(2, 0), int2(0), int2(iw - 1, ih - 1));
          int2 tl = clamp(int2(round(float2(prev_m2.read(uint2(ql)).xy))), int2(-12), int2(12));
          int2 tr = clamp(int2(round(float2(prev_m2.read(uint2(qr)).xy))), int2(-12), int2(12));
          int2 td2 = ((abs(tr.x) + abs(tr.y)) > (abs(tl.x) + abs(tl.y))) ? tr : tl;
          if (td2.x != 0 || td2.y != 0) extra[n_extra++] = td2;
        }
        if ((anchor_mv.x != 0 || anchor_mv.y != 0) &&
            (anchor_mv.x != seen0.x || anchor_mv.y != seen0.y) &&
            (n_extra == 0 || anchor_mv.x != extra[0].x || anchor_mv.y != extra[0].y)) {
          extra[n_extra++] = anchor_mv;
        }
        for (int k = 0; k < n_extra; k++) {
          int2 td = extra[k];
          float pen = 0.003f * float(abs(td.x) + abs(td.y));
          if (pen >= best_cost) continue;
          float raw = fg_sad3x3_tg<20u, 20u>(r0, r1, r2, c + td, win0, prev_sram, prev_l2, iw, ih);
          float cost = raw + pen;
          if (cost < best_cost) { best_cost = cost; best_raw = raw; best_d = td; }
          if (best_raw < 0.010f) break;
        }
      }
    }
    bool coarse_hit = (best_raw < 0.003f) ||
                      ((best_d.x != 0 || best_d.y != 0) && best_raw < ((p.has_prev_m2 != 0u) ? 0.025f : 0.010f));
    if (!coarse_hit) {
      // Single-call-site hierarchical coarse acquisition:
      //   stage 0: if temporal prior active (best_d != 0), 4 unit cardinals around temporal prior (catches +/-1 L2 acceleration);
      //            else 8-pt isotropic r~3 ring ((+-3,0),(0,+-3),(+-2,+-2)) around (0,0) (100% SRAM hit at anchor=0)
      //   stage 1: 16-pt ring-6 around (0,0) when stage 0 raw >= 0.025 (covers mid-edges like (-6,+3) for fast outliers)
      //   stage 2: 8-pt radius-3 around stage-1 winner (reaches +/-12 after +/-1/+/-2 diamond)
      bool use_t1 = (p.has_prev_m2 != 0u && (best_d.x != 0 || best_d.y != 0));
      int2 base = use_t1 ? best_d : int2(0, 0);
      for (int stage = 0; stage < 3; stage++) {
        int npts = (stage == 0) ? (use_t1 ? 4 : 8) : ((stage == 1) ? 16 : 8);
        bool improved = false;
        for (int k = 0; k < npts; k++) {
          int2 d = (stage == 0) ? (use_t1 ? (base + k_fg_card_offs[k]) : k_fg_r3_ring[k])
                                : ((stage == 1) ? k_fg_r6_offs[k] : (base + k_fg_r3_offs[k]));
          if (abs(d.x) > 12 || abs(d.y) > 12) continue;
          float pen = 0.003f * float(abs(d.x) + abs(d.y));
          if (pen >= best_cost) continue;
          float raw = (d.x == 0 && d.y == 0) ? raw_zero
                    : fg_sad3x3_tg<20u, 20u>(r0, r1, r2, c + d, win0, prev_sram, prev_l2, iw, ih);
          float cost = raw + pen;
          if (cost < best_cost) { best_cost = cost; best_raw = raw; best_d = d; improved = true; }
        }
        if (stage == 0) {
          if (best_raw < 0.025f || 0.018f >= best_cost) break;
        } else if (stage == 1) {
          if (!improved || best_raw < 0.015f) break;
          base = best_d;
        }
      }
    }
    float dx_sub = 0.0f, dy_sub = 0.0f;
    fg_diamond_refine<20u, 20u, 12>(r0, r1, r2, c, win0, prev_sram, prev_l2, iw, ih,
                                    raw_zero, 0.003f, 0.010f,
                                    best_d, best_raw, best_cost, dx_sub, dy_sub);
    float vx = clamp(float(best_d.x) + dx_sub, -12.0f, 12.0f);
    float vy = clamp(float(best_d.y) + dy_sub, -12.0f, 12.0f);
    m2.write(half4(half(vx), half(vy), 0.0h, 0.0h), gid);
    my_sad = uint(clamp(best_raw, 0.0f, 1.0f) * 256.0f + 0.5f);
    my_hi = (best_raw > 0.18f) ? 1u : 0u;
    my_tot = 1u;
    my_nz = (best_d.x != 0 || best_d.y != 0 || best_raw > 0.004f) ? 1u : 0u;
  }
  uint s_sad = simd_sum(my_sad);
  uint s_hi  = simd_sum(my_hi);
  uint s_tot = simd_sum(my_tot);
  uint s_nz  = simd_sum(my_nz);
  threadgroup uint sh[8][4];
  if (sl == 0u) {
    sh[si][0] = s_sad;
    sh[si][1] = s_hi;
    sh[si][2] = s_tot;
    sh[si][3] = s_nz;
  }
  threadgroup_barrier(mem_flags::mem_threadgroup);
  if (li == 0u) {
    uint sum_sad = sh[0][0], sum_hi = sh[0][1], sum_tot = sh[0][2], sum_nz = sh[0][3];
    for (uint s = 1u; s < nsg; s++) {
      sum_sad += sh[s][0];
      sum_hi  += sh[s][1];
      sum_tot += sh[s][2];
      sum_nz  += sh[s][3];
    }
    if (sum_tot > 0u) {
      atomic_fetch_add_explicit(&stat->sum_sad, sum_sad, memory_order_relaxed);
      atomic_fetch_add_explicit(&stat->hi_cnt, sum_hi, memory_order_relaxed);
      atomic_fetch_add_explicit(&stat->total_cnt, sum_tot, memory_order_relaxed);
      if (sum_nz > 0u) atomic_fetch_add_explicit(&stat->nz_cnt, sum_nz, memory_order_relaxed);
    }
  }
}

kernel void fg_me_finalize_cut(
    device FgMeStatMut *stat [[buffer(0)]],
    uint gid [[thread_position_in_grid]]) {
  if (gid != 0u) return;
  uint tot = atomic_load_explicit(&stat->total_cnt, memory_order_relaxed);
  uint sum = atomic_load_explicit(&stat->sum_sad, memory_order_relaxed);
  uint hi = atomic_load_explicit(&stat->hi_cnt, memory_order_relaxed);
  stat->cut = fg_stat_is_cut(tot, sum, hi) ? 1u : 0u;
}

kernel void fg_me_refine_l1(
    texture2d<half, access::read> cur_l1 [[texture(0)]],
    texture2d<half, access::sample> prev_l1 [[texture(1)]],
    texture2d<half, access::read> m2 [[texture(2)]],
    texture2d<half, access::write> m1 [[texture(3)]],
    sampler samp [[sampler(0)]],
    device FgMeStatRo *stat [[buffer(0)]],
    constant FgMeParams &p [[buffer(1)]],
    device half *ml_in_ten [[buffer(2)]],
    uint2 gid [[thread_position_in_grid]],
    uint2 tg [[threadgroup_position_in_grid]],
    uint2 tid [[thread_position_in_threadgroup]],
    uint li [[thread_index_in_threadgroup]]) {
  uint w1 = cur_l1.get_width(), h1 = cur_l1.get_height();
  bool is_cut = fg_stat_is_cut(stat->total_cnt, stat->sum_sad, stat->hi_cnt);
  if (gid.x == 0u && gid.y == 0u) stat->cut = is_cut ? 1u : 0u;
  if (is_cut || fg_stat_is_still(stat->total_cnt, stat->sum_sad, stat->hi_cnt, stat->nz_cnt)) {
    if (gid.x < w1 && gid.y < h1) m1.write(half4(0.0h), gid);
    return;
  }
  threadgroup half tg_cur[10][10];
  threadgroup half tg_prev[24][24];
  threadgroup int2 tg_anchor[1];
  int iw1 = int(w1), ih1 = int(h1);
  int w2 = int(m2.get_width()), h2 = int(m2.get_height());
  float2 s21 = float2(float(iw1) / float(w2), float(ih1) / float(h2));
  int bx = int(tg.x * 8u) - 1, by = int(tg.y * 8u) - 1;
  for (uint idx = li; idx < 100u; idx += 64u) {
    uint ty = (idx * 6554u) >> 16u;
    uint tx = idx - ty * 10u;
    uint sx = uint(clamp(bx + int(tx), 0, iw1 - 1));
    uint sy = uint(clamp(by + int(ty), 0, ih1 - 1));
    tg_cur[ty][tx] = cur_l1.read(uint2(sx, sy)).x;
  }
  if (li == 0u) {
    int2 ctr1 = min(int2(int(tg.x * 8u) + 4, int(tg.y * 8u) + 4), int2(iw1 - 1, ih1 - 1));
    int2 p2_ctr = int2(min(ctr1.x >> 1, w2 - 1), min(ctr1.y >> 1, h2 - 1));
    tg_anchor[0] = int2(round(float2(m2.read(uint2(p2_ctr)).xy) * s21));
  }
  threadgroup_barrier(mem_flags::mem_threadgroup);
  int2 anchor_mv = tg_anchor[0];
  int2 win0 = int2(int(tg.x * 8u), int(tg.y * 8u)) + anchor_mv - int2(8, 8);
  for (uint k = 0u; k < 9u; k++) {
    uint idx = li + k * 64u;
    uint ty = (idx * 2731u) >> 16u;
    uint tx = idx - ty * 24u;
    uint sx = uint(clamp(win0.x + int(tx), 0, iw1 - 1));
    uint sy = uint(clamp(win0.y + int(ty), 0, ih1 - 1));
    tg_prev[ty][tx] = prev_l1.read(uint2(sx, sy)).x;
  }
  threadgroup_barrier(mem_flags::mem_threadgroup);
  if (gid.x >= w1 || gid.y >= h1) return;
  int2 p2 = int2(min(int(gid.x >> 1u), w2 - 1), min(int(gid.y >> 1u), h2 - 1));
  int2 c = int2(gid);
  half3 r0 = half3(tg_cur[tid.y][tid.x],      tg_cur[tid.y][tid.x + 1u],      tg_cur[tid.y][tid.x + 2u]);
  half3 r1 = half3(tg_cur[tid.y + 1u][tid.x], tg_cur[tid.y + 1u][tid.x + 1u], tg_cur[tid.y + 1u][tid.x + 2u]);
  half3 r2 = half3(tg_cur[tid.y + 2u][tid.x], tg_cur[tid.y + 2u][tid.x + 1u], tg_cur[tid.y + 2u][tid.x + 2u]);
  threadgroup const half *prev_sram = &tg_prev[0][0];
  int2 best_d = int2(0, 0);
  float raw_zero = fg_sad3x3_tg<24u, 24u>(r0, r1, r2, c, win0, prev_sram, prev_l1, iw1, ih1);
  float best_raw = raw_zero;
  float best_cost = best_raw;
  if (best_raw >= 0.002f) {
    const int2 nbs[5] = { int2(0, 0), int2(-1, 0), int2(1, 0), int2(0, -1), int2(0, 1) };
    int2 seen_d[5];
    int n_seen = 0;
    for (int k = 0; k < 5; k++) {
      if (k > 0 && ((best_raw < 0.003f) || ((best_d.x != 0 || best_d.y != 0) && best_raw < 0.012f))) break;
      int2 q = clamp(p2 + nbs[k], int2(0), int2(w2 - 1, h2 - 1));
      int2 d = int2(round(float2(m2.read(uint2(q)).xy) * s21));
      if (d.x == 0 && d.y == 0) continue;
      bool dup = false;
      for (int m = 0; m < n_seen; m++) {
        if (seen_d[m].x == d.x && seen_d[m].y == d.y) { dup = true; break; }
      }
      if (dup) continue;
      seen_d[n_seen++] = d;
      float pen = 0.0015f * float(abs(d.x) + abs(d.y));
      if (pen >= best_cost) continue;
      float raw = fg_sad3x3_tg<24u, 24u>(r0, r1, r2, c + d, win0, prev_sram, prev_l1, iw1, ih1);
      float cost = raw + pen;
      if (cost < best_cost) { best_cost = cost; best_raw = raw; best_d = d; }
    }
  }
  float dx_sub = 0.0f, dy_sub = 0.0f;
  fg_diamond_refine<24u, 24u, 0>(r0, r1, r2, c, win0, prev_sram, prev_l1, iw1, ih1,
                                 raw_zero, 0.0015f, 0.012f,
                                 best_d, best_raw, best_cost, dx_sub, dy_sub);
  float vx = float(best_d.x) + dx_sub;
  float vy = float(best_d.y) + dy_sub;
  half hvx = half(vx), hvy = half(vy);
  m1.write(half4(hvx, hvy, 0.0h, 0.0h), gid);
  if (p.ml_in_stride != 0u) {
    half cur = r1.y;
    float2 mv = float2(float(hvx), float(hvy));
    float2 inv_sz = float2(1.0f / float(w1), 1.0f / float(h1));
    float2 uv_warp = clamp((float2(gid) + 0.5f + mv) * inv_sz, float2(0.0f), float2(1.0f));
    half warp_diff = half(float(prev_l1.sample(samp, uv_warp, level(0)).x) - float(cur));
    half gx = half(0.5f * (float(r1.z) - float(r1.x)));
    half gy = half(0.5f * (float(r2.y) - float(r0.y)));
    uint plane = p.ml_in_stride * h1;
    uint off = gid.y * p.ml_in_stride + gid.x;
    ml_in_ten[0u * plane + off] = cur;
    ml_in_ten[1u * plane + off] = warp_diff;
    ml_in_ten[2u * plane + off] = gx;
    ml_in_ten[3u * plane + off] = gy;
    ml_in_ten[4u * plane + off] = half(mv.x * (1.0f / 16.0f));
    ml_in_ten[5u * plane + off] = half(mv.y * (1.0f / 16.0f));
  }
}

kernel void fg_me_solve_l0(
    texture2d<half, access::read> cur_l0 [[texture(0)]],
    texture2d<half, access::sample> prev_l0 [[texture(1)]],
    texture2d<half, access::read> m1 [[texture(2)]],
    texture2d<half, access::write> m0_out [[texture(3)]],
    texture2d<half, access::write> cut_l0 [[texture(4)]],
    depth2d<float, access::read> dep [[texture(5)]],
    sampler samp [[sampler(0)]],
    constant FgMeParams &p [[buffer(0)]],
    device const FgMeStatRo *stat [[buffer(1)]],
    device FgMeIndirectArgs *indirect [[buffer(2)]],
    device ushort2 *tiles [[buffer(3)]],
    uint2 gid [[thread_position_in_grid]],
    uint2 tg [[threadgroup_position_in_grid]],
    uint2 tid [[thread_position_in_threadgroup]],
    uint li [[thread_index_in_threadgroup]],
    uint si [[simdgroup_index_in_threadgroup]],
    uint sl [[thread_index_in_simdgroup]],
    uint nsg [[simdgroups_per_threadgroup]]) {
  uint w0 = cur_l0.get_width(), h0 = cur_l0.get_height();
  if (w0 == 0u || h0 == 0u) return;
  threadgroup half tg_cur0[10][10];
  threadgroup half tg_zprev0[10][10];
  threadgroup float tg_dep0[10][10];
  threadgroup half2 tg_m1[6][6];
  threadgroup half2 tg_m1_far[32];
  threadgroup float tg_dep1[6][6];
  threadgroup uint tg_any[8];
  bool is_cut = fg_stat_is_cut(stat->total_cnt, stat->sum_sad, stat->hi_cnt);
  bool is_still = fg_stat_is_still(stat->total_cnt, stat->sum_sad, stat->hi_cnt, stat->nz_cnt);
  uint st_flags = (is_cut ? 1u : 0u) | (is_still ? 2u : 0u);
  bool in_bounds = (gid.x < w0 && gid.y < h0);
  half alpha_h = 0.0h;

  if ((st_flags & 3u) != 0u) {
    if (in_bounds) {
      m0_out.write(half4(0.0h), gid);
      cut_l0.write(half4(1.0h, 0.0h, 0.0h, 0.0h), gid);
      alpha_h = 1.0h;
    }
  } else {
    int iw0 = int(w0), ih0 = int(h0);
    int w1 = int(m1.get_width()), h1 = int(m1.get_height());
    int dep_wm1 = int(p.dep_w) - 1, dep_hm1 = int(p.dep_h) - 1;
    float sx_d = float(p.cw) / float(w0), sy_d = float(p.ch) / float(h0);
    float sx1_d = float(p.cw) / float(w1), sy1_d = float(p.ch) / float(h1);
    bool exact2x = (w0 == uint(w1) * 2u && h0 == uint(h1) * 2u);
    int bx = int(tg.x * 8u) - 1, by = int(tg.y * 8u) - 1;
    bool run_full_solve = true;

    if (exact2x) {
      int qx0 = int(tg.x * 4u), qy0 = int(tg.y * 4u);
      bool luma_err_hi = false;
      bool m1_nz = false;
      // Phase 1 (before any dep.read): SG-balanced 10x10 cur/zprev (base 0..63, tail 28..63) +
      // 6x6 tg_m1 (0..35) + 32 outer +/-3 cross tg_m1_far (0..31) -> 136 vs 132 reads across SG0/SG1
      uint ty_a = (li * 6554u) >> 16u;
      uint tx_a = li - ty_a * 10u;
      int sx_a = clamp(bx + int(tx_a), 0, iw0 - 1);
      int sy_a = clamp(by + int(ty_a), 0, ih0 - 1);
      {
        uint2 sp0 = uint2(uint(sx_a), uint(sy_a));
        half c = cur_l0.read(sp0).x;
        half zp = prev_l0.read(sp0).x;
        tg_cur0[ty_a][tx_a] = c;
        tg_zprev0[ty_a][tx_a] = zp;
        // 0.084f guard gives a 0.001 margin below 0.085f so worst-case FP16 9-tap sum rounding can never exceed 0.085f
        luma_err_hi |= !(fabs(float(c) - float(zp)) <= 0.084f);
      }
      uint ty_b = 0u, tx_b = 0u;
      int sx_b = 0, sy_b = 0;
      if (li >= 28u) {
        uint idx_b = li + 36u;
        ty_b = (idx_b * 6554u) >> 16u;
        tx_b = idx_b - ty_b * 10u;
        sx_b = clamp(bx + int(tx_b), 0, iw0 - 1);
        sy_b = clamp(by + int(ty_b), 0, ih0 - 1);
        uint2 sp1 = uint2(uint(sx_b), uint(sy_b));
        half c = cur_l0.read(sp1).x;
        half zp = prev_l0.read(sp1).x;
        tg_cur0[ty_b][tx_b] = c;
        tg_zprev0[ty_b][tx_b] = zp;
        luma_err_hi |= !(fabs(float(c) - float(zp)) <= 0.084f);
      }
      uint ty_m = 0u, tx_m = 0u;
      int qx_m = 0, qy_m = 0;
      if (li < 36u) {
        ty_m = (li * 10923u) >> 16u;
        tx_m = li - ty_m * 6u;
        qx_m = clamp(qx0 - 1 + int(tx_m), 0, w1 - 1);
        qy_m = clamp(qy0 - 1 + int(ty_m), 0, h1 - 1);
        half2 mv1 = m1.read(uint2(uint(qx_m), uint(qy_m))).xy;
        tg_m1[ty_m][tx_m] = mv1;
        m1_nz |= (mv1.x != 0.0h || mv1.y != 0.0h);
      }
      if (li < 32u) {
        uint k = li;
        uint seg = k >> 3u;
        uint sub = k & 7u;
        int dx, dy;
        if (seg < 2u) {
          dx = (seg == 0u) ? (int(sub >> 2u) - 3) : (int(sub >> 2u) + 5);
          dy = int(sub & 3u);
        } else {
          dx = int(sub & 3u);
          dy = (seg == 2u) ? (int(sub >> 2u) - 3) : (int(sub >> 2u) + 5);
        }
        int qx = clamp(qx0 + dx, 0, w1 - 1);
        int qy = clamp(qy0 + dy, 0, h1 - 1);
        half2 mvf = m1.read(uint2(uint(qx), uint(qy))).xy;
        tg_m1_far[k] = mvf;
        m1_nz |= (mvf.x != 0.0h || mvf.y != 0.0h);
      }
      uint mask = (m1_nz ? 1u : 0u) | (luma_err_hi ? 2u : 0u);
      uint sg_mask = simd_or(mask);
      if (sl == 0u && si < 8u) tg_any[si] = sg_mask;
      threadgroup_barrier(mem_flags::mem_threadgroup);
      uint tile_act = tg_any[0];
      for (uint s = 1u; s < nsg && s < 8u; s++) tile_act |= tg_any[s];

      // Bit-exact zero-motion 8x8 tile fast path: 0 dep.reads, 0 SAD samples, 0 indirect atomics
      if (tile_act == 0u) {
        if (in_bounds) {
          m0_out.write(half4(0.0h), gid);
          cut_l0.write(half4(0.0h), gid);
        }
        return;
      }

      // Phase 2: SG-balanced 10x10 tg_dep0 (68 vs 68 dep.reads across SG0/SG1 when tg_dep1 is also loaded)
      {
        int dcx = clamp(int(p.dox) + int((float(sx_a) + 0.5f) * sx_d), 0, dep_wm1);
        int dcy = clamp(int(p.doy) + int((float(sy_a) + 0.5f) * sy_d), 0, dep_hm1);
        tg_dep0[ty_a][tx_a] = dep.read(uint2(uint(dcx), uint(dcy)));
      }
      if (li >= 28u) {
        int dcx = clamp(int(p.dox) + int((float(sx_b) + 0.5f) * sx_d), 0, dep_wm1);
        int dcy = clamp(int(p.doy) + int((float(sy_b) + 0.5f) * sy_d), 0, dep_hm1);
        tg_dep0[ty_b][tx_b] = dep.read(uint2(uint(dcx), uint(dcy)));
      }
      if ((tile_act & 1u) == 0u) {
        threadgroup_barrier(mem_flags::mem_threadgroup);
        run_full_solve = false;
        if (in_bounds) {
          float d_c0 = tg_dep0[tid.y + 1u][tid.x + 1u];
          float d_xm = tg_dep0[tid.y + 1u][tid.x];
          float d_xp = tg_dep0[tid.y + 1u][tid.x + 2u];
          float d_ym = tg_dep0[tid.y][tid.x + 1u];
          float d_yp = tg_dep0[tid.y + 2u][tid.x + 1u];
          bool depth_edge = max(max(fabs(d_c0 - d_xm), fabs(d_c0 - d_xp)), max(fabs(d_c0 - d_ym), fabs(d_c0 - d_yp))) > 0.025f;
          half3 r0 = half3(tg_cur0[tid.y][tid.x],      tg_cur0[tid.y][tid.x + 1u],      tg_cur0[tid.y][tid.x + 2u]);
          half3 r1 = half3(tg_cur0[tid.y + 1u][tid.x], tg_cur0[tid.y + 1u][tid.x + 1u], tg_cur0[tid.y + 1u][tid.x + 2u]);
          half3 r2 = half3(tg_cur0[tid.y + 2u][tid.x], tg_cur0[tid.y + 2u][tid.x + 1u], tg_cur0[tid.y + 2u][tid.x + 2u]);
          half3 p0 = half3(tg_zprev0[tid.y][tid.x],      tg_zprev0[tid.y][tid.x + 1u],      tg_zprev0[tid.y][tid.x + 2u]);
          half3 p1 = half3(tg_zprev0[tid.y + 1u][tid.x], tg_zprev0[tid.y + 1u][tid.x + 1u], tg_zprev0[tid.y + 1u][tid.x + 2u]);
          half3 p2 = half3(tg_zprev0[tid.y + 2u][tid.x], tg_zprev0[tid.y + 2u][tid.x + 1u], tg_zprev0[tid.y + 2u][tid.x + 2u]);
          half3 a0 = abs(r0 - p0), a1 = abs(r1 - p1), a2 = abs(r2 - p2);
          half3 d0_sum = a0 + a1 + a2;
          float raw_zero = float(d0_sum.x + d0_sum.y + d0_sum.z) * (1.0f / 9.0f);
          float dc0 = float(a1.y);
          float err_c = depth_edge ? dc0 : raw_zero;
          float alpha = 0.0f;
          if (err_c > 0.085f && err_c > dc0 + 0.030f) {
            float w_err = clamp((err_c - 0.085f) * (1.0f / 0.10f), 0.0f, 1.0f);
            alpha = max(alpha, w_err);
          }
          m0_out.write(half4(0.0h), gid);
          alpha_h = half(saturate(alpha));
          cut_l0.write(half4(alpha_h, 0.0h, 0.0h, 0.0h), gid);
        }
      } else {
        if (li < 36u) {
          int dcx = clamp(int(p.dox) + int((float(qx_m) + 0.5f) * sx1_d), 0, dep_wm1);
          int dcy = clamp(int(p.doy) + int((float(qy_m) + 0.5f) * sy1_d), 0, dep_hm1);
          tg_dep1[ty_m][tx_m] = dep.read(uint2(uint(dcx), uint(dcy)));
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
      }
    } else {
      for (uint idx = li; idx < 100u; idx += 64u) {
        uint ty = (idx * 6554u) >> 16u;
        uint tx = idx - ty * 10u;
        int sx = clamp(bx + int(tx), 0, iw0 - 1);
        int sy = clamp(by + int(ty), 0, ih0 - 1);
        uint2 sp0 = uint2(uint(sx), uint(sy));
        tg_cur0[ty][tx]   = cur_l0.read(sp0).x;
        tg_zprev0[ty][tx] = prev_l0.read(sp0).x;
        int dcx = clamp(int(p.dox) + int((float(sx) + 0.5f) * sx_d), 0, dep_wm1);
        int dcy = clamp(int(p.doy) + int((float(sy) + 0.5f) * sy_d), 0, dep_hm1);
        tg_dep0[ty][tx]   = dep.read(uint2(uint(dcx), uint(dcy)));
      }
      threadgroup_barrier(mem_flags::mem_threadgroup);
    }

    if (run_full_solve && in_bounds) {
      int2 c0 = int2(gid);
      int2 c1;
      if (exact2x) {
        c1 = int2(int(gid.x >> 1u), int(gid.y >> 1u));
      } else {
        float u = (float(gid.x) + 0.5f) / float(w0);
        float v = (float(gid.y) + 0.5f) / float(h0);
        c1 = int2(clamp(int(u * float(w1)), 0, w1 - 1), clamp(int(v * float(h1)), 0, h1 - 1));
      }

      float d_c0 = tg_dep0[tid.y + 1u][tid.x + 1u];
      float d_xm = tg_dep0[tid.y + 1u][tid.x];
      float d_xp = tg_dep0[tid.y + 1u][tid.x + 2u];
      float d_ym = tg_dep0[tid.y][tid.x + 1u];
      float d_yp = tg_dep0[tid.y + 2u][tid.x + 1u];
      bool depth_edge = max(max(fabs(d_c0 - d_xm), fabs(d_c0 - d_xp)), max(fabs(d_c0 - d_ym), fabs(d_c0 - d_yp))) > 0.025f;

      float2 cand0;
      float best_mag;
      float2 bg_v;
      float2 nb_v[4];
      int n_nb = 0;
      if (exact2x) {
        uint m1x = (tid.x >> 1u) + 1u, m1y = (tid.y >> 1u) + 1u;
        cand0 = float2(tg_m1[m1y][m1x]);
        best_mag = fabs(cand0.x) + fabs(cand0.y);
        bg_v = cand0;
        if (c1.x > 0) {
          float2 v1 = float2(tg_m1[m1y][m1x - 1u]);
          float mag = fabs(v1.x) + fabs(v1.y);
          if (mag > best_mag) { best_mag = mag; bg_v = v1; }
          if (fabs(d_c0 - tg_dep1[m1y][m1x - 1u]) <= 0.025f && (v1.x != 0.0f || v1.y != 0.0f) && (v1.x != cand0.x || v1.y != cand0.y)) nb_v[n_nb++] = v1;
        }
        if (c1.x + 1 < w1) {
          float2 v1 = float2(tg_m1[m1y][m1x + 1u]);
          float mag = fabs(v1.x) + fabs(v1.y);
          if (mag > best_mag) { best_mag = mag; bg_v = v1; }
          if (fabs(d_c0 - tg_dep1[m1y][m1x + 1u]) <= 0.025f && (v1.x != 0.0f || v1.y != 0.0f) && (v1.x != cand0.x || v1.y != cand0.y)) nb_v[n_nb++] = v1;
        }
        if (c1.y > 0) {
          float2 v1 = float2(tg_m1[m1y - 1u][m1x]);
          float mag = fabs(v1.x) + fabs(v1.y);
          if (mag > best_mag) { best_mag = mag; bg_v = v1; }
          if (fabs(d_c0 - tg_dep1[m1y - 1u][m1x]) <= 0.025f && (v1.x != 0.0f || v1.y != 0.0f) && (v1.x != cand0.x || v1.y != cand0.y)) nb_v[n_nb++] = v1;
        }
        if (c1.y + 1 < h1) {
          float2 v1 = float2(tg_m1[m1y + 1u][m1x]);
          float mag = fabs(v1.x) + fabs(v1.y);
          if (mag > best_mag) { best_mag = mag; bg_v = v1; }
          if (fabs(d_c0 - tg_dep1[m1y + 1u][m1x]) <= 0.025f && (v1.x != 0.0f || v1.y != 0.0f) && (v1.x != cand0.x || v1.y != cand0.y)) nb_v[n_nb++] = v1;
        }
      } else {
        cand0 = float2(m1.read(uint2(c1)).xy);
        best_mag = fabs(cand0.x) + fabs(cand0.y);
        bg_v = cand0;
        if (c1.x > 0) {
          float2 v1 = float2(m1.read(uint2(uint(c1.x - 1), uint(c1.y))).xy);
          float mag = fabs(v1.x) + fabs(v1.y);
          if (mag > best_mag) { best_mag = mag; bg_v = v1; }
          float d1 = dep.read(uint2(uint(clamp(int(p.dox) + int((float(c1.x - 1) + 0.5f) * sx1_d), 0, dep_wm1)), uint(clamp(int(p.doy) + int((float(c1.y) + 0.5f) * sy1_d), 0, dep_hm1))));
          if (fabs(d_c0 - d1) <= 0.025f && (v1.x != 0.0f || v1.y != 0.0f) && (v1.x != cand0.x || v1.y != cand0.y)) nb_v[n_nb++] = v1;
        }
        if (c1.x + 1 < w1) {
          float2 v1 = float2(m1.read(uint2(uint(c1.x + 1), uint(c1.y))).xy);
          float mag = fabs(v1.x) + fabs(v1.y);
          if (mag > best_mag) { best_mag = mag; bg_v = v1; }
          float d1 = dep.read(uint2(uint(clamp(int(p.dox) + int((float(c1.x + 1) + 0.5f) * sx1_d), 0, dep_wm1)), uint(clamp(int(p.doy) + int((float(c1.y) + 0.5f) * sy1_d), 0, dep_hm1))));
          if (fabs(d_c0 - d1) <= 0.025f && (v1.x != 0.0f || v1.y != 0.0f) && (v1.x != cand0.x || v1.y != cand0.y)) nb_v[n_nb++] = v1;
        }
        if (c1.y > 0) {
          float2 v1 = float2(m1.read(uint2(uint(c1.x), uint(c1.y - 1))).xy);
          float mag = fabs(v1.x) + fabs(v1.y);
          if (mag > best_mag) { best_mag = mag; bg_v = v1; }
          float d1 = dep.read(uint2(uint(clamp(int(p.dox) + int((float(c1.x) + 0.5f) * sx1_d), 0, dep_wm1)), uint(clamp(int(p.doy) + int((float(c1.y - 1) + 0.5f) * sy1_d), 0, dep_hm1))));
          if (fabs(d_c0 - d1) <= 0.025f && (v1.x != 0.0f || v1.y != 0.0f) && (v1.x != cand0.x || v1.y != cand0.y)) nb_v[n_nb++] = v1;
        }
        if (c1.y + 1 < h1) {
          float2 v1 = float2(m1.read(uint2(uint(c1.x), uint(c1.y + 1))).xy);
          float mag = fabs(v1.x) + fabs(v1.y);
          if (mag > best_mag) { best_mag = mag; bg_v = v1; }
          float d1 = dep.read(uint2(uint(clamp(int(p.dox) + int((float(c1.x) + 0.5f) * sx1_d), 0, dep_wm1)), uint(clamp(int(p.doy) + int((float(c1.y + 1) + 0.5f) * sy1_d), 0, dep_hm1))));
          if (fabs(d_c0 - d1) <= 0.025f && (v1.x != 0.0f || v1.y != 0.0f) && (v1.x != cand0.x || v1.y != cand0.y)) nb_v[n_nb++] = v1;
        }
      }

      half3 r0 = half3(tg_cur0[tid.y][tid.x],      tg_cur0[tid.y][tid.x + 1u],      tg_cur0[tid.y][tid.x + 2u]);
      half3 r1 = half3(tg_cur0[tid.y + 1u][tid.x], tg_cur0[tid.y + 1u][tid.x + 1u], tg_cur0[tid.y + 1u][tid.x + 2u]);
      half3 r2 = half3(tg_cur0[tid.y + 2u][tid.x], tg_cur0[tid.y + 2u][tid.x + 1u], tg_cur0[tid.y + 2u][tid.x + 2u]);
      half3 p0 = half3(tg_zprev0[tid.y][tid.x],      tg_zprev0[tid.y][tid.x + 1u],      tg_zprev0[tid.y][tid.x + 2u]);
      half3 p1 = half3(tg_zprev0[tid.y + 1u][tid.x], tg_zprev0[tid.y + 1u][tid.x + 1u], tg_zprev0[tid.y + 1u][tid.x + 2u]);
      half3 p2 = half3(tg_zprev0[tid.y + 2u][tid.x], tg_zprev0[tid.y + 2u][tid.x + 1u], tg_zprev0[tid.y + 2u][tid.x + 2u]);
      half3 a0 = abs(r0 - p0), a1 = abs(r1 - p1), a2 = abs(r2 - p2);
      half3 d0_sum = a0 + a1 + a2;
      float raw_zero = float(d0_sum.x + d0_sum.y + d0_sum.z) * (1.0f / 9.0f);
      float dc0 = float(a1.y);
      float best_raw = depth_edge ? dc0 : raw_zero;
      float best_cost = best_raw;
      float2 best_v = float2(0.0f);
      half rmax = max(max(r0.x, max(r0.y, r0.z)), max(max(r1.x, max(r1.y, r1.z)), max(r2.x, max(r2.y, r2.z))));
      half rmin = min(min(r0.x, min(r0.y, r0.z)), min(min(r1.x, min(r1.y, r1.z)), min(r2.x, min(r2.y, r2.z))));
      float contrast = float(rmax - rmin);
      const half thr = half(0.008f);
      uint static_cnt = uint(a0.x <= thr) + uint(a0.y <= thr) + uint(a0.z <= thr)
                      + uint(a1.x <= thr) + uint(a1.y <= thr) + uint(a1.z <= thr)
                      + uint(a2.x <= thr) + uint(a2.y <= thr) + uint(a2.z <= thr);

      float2 s10 = float2(float(iw0) / float(w1), float(ih0) / float(h1));
      float2 inv_l0 = float2(1.0f / float(iw0), 1.0f / float(ih0));
      float2 fc0 = float2(float(c0.x), float(c0.y));
      int c_start = (cand0.x != 0.0f || cand0.y != 0.0f) ? -1 : 0;
      for (int ci = c_start; ci < n_nb; ci++) {
        float2 cand = (ci < 0) ? cand0 : nb_v[ci];
        float m_pen = 0.001f * (fabs(cand.x) + fabs(cand.y));
        if (m_pen >= best_cost) continue;
        float2 p_c = fc0 + cand * s10;
        float raw = depth_edge
            ? fabs(float(r1.y) - float(prev_l0.sample(samp, clamp((p_c + 0.5f) * inv_l0, float2(0.0f), float2(1.0f)), level(0)).x))
            : fg_sad3x3_sample(r0, r1, r2, prev_l0, samp, p_c, inv_l0);
        float cost = raw + m_pen;
        if (cost < best_cost) { best_cost = cost; best_raw = raw; best_v = cand; }
      }

      if ((best_v.x != 0.0f || best_v.y != 0.0f) && dc0 <= 0.006f && contrast >= 0.18f && static_cnt >= 4u) {
        int2 d_best = int2(round(best_v * s10));
        int2 sp = clamp(c0 + d_best, int2(0), int2(iw0 - 1, ih0 - 1));
        half p_sp = (sp.x == c0.x && sp.y == c0.y) ? p1.y : prev_l0.read(uint2(sp)).x;
        float dc_shift = fabs(float(r1.y - p_sp));
        if (dc_shift > dc0 + 0.04f) {
          best_v = float2(0.0f);
          best_raw = raw_zero;
        }
      }

      float sx = float(p.cw) / float(w1), sy = float(p.ch) / float(h1);
      float vx = clamp(best_v.x * sx, -float(p.cw) * 0.25f, float(p.cw) * 0.25f);
      float vy = clamp(best_v.y * sy, -float(p.ch) * 0.25f, float(p.ch) * 0.25f);
      m0_out.write(half4(half(vx), half(vy), 0.0h, 0.0h), gid);

      // Compute L0 cut-guard blend weight alpha in [0, 1]
      float alpha = 0.0f;
      if (dc0 < 0.010f && contrast >= 0.18f && static_cnt >= 3u) {
        int xm1 = max(0, c1.x - 1), xp1 = min(w1 - 1, c1.x + 1);
        int ym1 = max(0, c1.y - 1), yp1 = min(h1 - 1, c1.y + 1);
        int xm3 = max(0, c1.x - 3), xp3 = min(w1 - 1, c1.x + 3);
        int ym3 = max(0, c1.y - 3), yp3 = min(h1 - 1, c1.y + 3);
        if (exact2x) {
          uint lx1 = tid.x >> 1u, ly1 = tid.y >> 1u;
          if (xm3 != xm1) fg_cut_tap_val((lx1 < 2u) ? tg_m1_far[(lx1 << 2u) | ly1] : tg_m1[ly1 + 1u][lx1 - 2u], best_mag, bg_v);
          if (xp3 != xp1) fg_cut_tap_val((lx1 >= 2u) ? tg_m1_far[8u + (((lx1 - 2u) << 2u) | ly1)] : tg_m1[ly1 + 1u][lx1 + 4u], best_mag, bg_v);
          if (ym3 != ym1) fg_cut_tap_val((ly1 < 2u) ? tg_m1_far[16u + ((ly1 << 2u) | lx1)] : tg_m1[ly1 - 2u][lx1 + 1u], best_mag, bg_v);
          if (yp3 != yp1) fg_cut_tap_val((ly1 >= 2u) ? tg_m1_far[24u + (((ly1 - 2u) << 2u) | lx1)] : tg_m1[ly1 + 4u][lx1 + 1u], best_mag, bg_v);
        } else {
          if (xm3 != xm1) fg_cut_tap(m1, xm3,  c1.y, best_mag, bg_v);
          if (xp3 != xp1) fg_cut_tap(m1, xp3,  c1.y, best_mag, bg_v);
          if (ym3 != ym1) fg_cut_tap(m1, c1.x, ym3,  best_mag, bg_v);
          if (yp3 != yp1) fg_cut_tap(m1, c1.x, yp3,  best_mag, bg_v);
        }
        float mot_px = fabs(bg_v.x) * sx + fabs(bg_v.y) * sy;
        if (best_mag >= 0.75f || mot_px > 2.25f) {
          int2 d_bg = int2(round(bg_v * s10));
          int2 sp = clamp(c0 + d_bg, int2(0), int2(iw0 - 1, ih0 - 1));
          if (sp.x != c0.x || sp.y != c0.y) {
            float dc_shift = fabs(float(r1.y - prev_l0.read(uint2(sp)).x));
            if (dc_shift > dc0 + 0.04f) {
              float w_hud = (dc0 <= 0.006f) ? 1.0f : clamp((0.010f - dc0) * (1.0f / 0.004f), 0.0f, 1.0f);
              alpha = max(alpha, w_hud);
            }
          }
        }
      }
      float err_c = best_raw;
      if (err_c > 0.085f && err_c > dc0 + 0.030f) {
        float w_err = clamp((err_c - 0.085f) * (1.0f / 0.10f), 0.0f, 1.0f);
        alpha = max(alpha, w_err);
      }
      alpha_h = half(saturate(alpha));
      cut_l0.write(half4(alpha_h, 0.0h, 0.0h, 0.0h), gid);
    }
  }

  // Per 8x8 L0 tile active reduction -> append compact active-tile coords & increment indirect instanceCount
  bool active_px = in_bounds && (alpha_h > half(0.5f / 255.0f));
  bool sg_any = simd_any(active_px);
  if (sl == 0u && si < 8u) {
    tg_any[si] = sg_any ? 1u : 0u;
  }
  threadgroup_barrier(mem_flags::mem_threadgroup);
  if (li == 0u) {
    uint any_tile = tg_any[0];
    for (uint s = 1u; s < nsg && s < 8u; s++) {
      any_tile |= tg_any[s];
    }
    if (any_tile != 0u) {
      uint slot = atomic_fetch_add_explicit(&indirect->instanceCount, 1u, memory_order_relaxed);
      tiles[slot] = ushort2(tg.x, tg.y);
    }
  }
}

static inline half4 fg_bilateral_m0_px(
    float tx, float ty, float d_center,
    float d00, float d10, float d01, float d11,
    float2 mv00, float2 mv10, float2 mv01, float2 mv11) {
  float dz00 = fabs(d_center - d00);
  float dz10 = fabs(d_center - d10);
  float dz01 = fabs(d_center - d01);
  float dz11 = fabs(d_center - d11);
  float dz_near = (tx < 0.5f) ? ((ty < 0.5f) ? dz00 : dz01) : ((ty < 0.5f) ? dz10 : dz11);
  float2 mv_near = (tx < 0.5f) ? ((ty < 0.5f) ? mv00 : mv01) : ((ty < 0.5f) ? mv10 : mv11);
  if (dz_near <= 0.015f && fabs(mv_near.x) + fabs(mv_near.y) < 1e-3f) {
    return half4(0.0h);
  }
  const float inv_z2 = 1.0f / (0.006f * 0.006f);
  float w00 = (1.0f - tx) * (1.0f - ty) / (1.0f + dz00 * dz00 * inv_z2);
  float w10 = tx * (1.0f - ty)          / (1.0f + dz10 * dz10 * inv_z2);
  float w01 = (1.0f - tx) * ty          / (1.0f + dz01 * dz01 * inv_z2);
  float w11 = tx * ty                   / (1.0f + dz11 * dz11 * inv_z2);
  float wsum = w00 + w10 + w01 + w11;
  float2 out_v;
  if (wsum > 1e-6f) {
    out_v = (mv00 * w00 + mv10 * w10 + mv01 * w01 + mv11 * w11) / wsum;
  } else {
    float dmin = dz00; out_v = mv00;
    if (dz10 < dmin) { dmin = dz10; out_v = mv10; }
    if (dz01 < dmin) { dmin = dz01; out_v = mv01; }
    if (dz11 < dmin) { out_v = mv11; }
  }
  return half4(half(out_v.x), half(out_v.y), 0.0h, 0.0h);
}

kernel void fg_me_upsample_m0(
    texture2d<half, access::read> m0 [[texture(0)]],
    depth2d<float, access::read> dep [[texture(1)]],
    texture2d<half, access::write> mot [[texture(2)]],
    constant FgMeParams &p [[buffer(0)]],
    device const FgMeStatRo *stat [[buffer(1)]],
    uint2 gid [[thread_position_in_grid]]) {
  uint2 base = gid * 2u;
  if (base.x >= p.iw || base.y >= p.ih) return;
  bool is_cut = fg_stat_is_cut(stat->total_cnt, stat->sum_sad, stat->hi_cnt);
  bool is_still = fg_stat_is_still(stat->total_cnt, stat->sum_sad, stat->hi_cnt, stat->nz_cnt);
  if (is_cut || is_still || base.x >= p.cw || base.y >= p.ch) {
    mot.write(half4(0.0h), base);
    if (base.x + 1u < p.iw) mot.write(half4(0.0h), base + uint2(1u, 0u));
    if (base.y + 1u < p.ih) mot.write(half4(0.0h), base + uint2(0u, 1u));
    if (base.x + 1u < p.iw && base.y + 1u < p.ih) mot.write(half4(0.0h), base + uint2(1u, 1u));
    return;
  }

  int w0 = int(p.w0), h0 = int(p.h0);

  // Zero-TG-SRAM, zero-barrier, zero-divide exact 4:1 fast path (100% of 1080p/1152p/720p 4:1 L0 upsamples)
  if (p.cw == p.w0 * 4u && p.ch == p.h0 * 4u && base.x + 1u < p.cw && base.y + 1u < p.ch) {
    int x0_a = int(gid.x >> 1u) - int((gid.x & 1u) == 0u);
    int y0_a = int(gid.y >> 1u) - int((gid.y & 1u) == 0u);
    int ix0 = max(x0_a, 0), ix1 = min(x0_a + 1, w0 - 1);
    int iy0 = max(y0_a, 0), iy1 = min(y0_a + 1, h0 - 1);
    half2 h00 = m0.read(uint2(uint(ix0), uint(iy0))).xy;
    half2 h10 = m0.read(uint2(uint(ix1), uint(iy0))).xy;
    half2 h01 = m0.read(uint2(uint(ix0), uint(iy1))).xy;
    half2 h11 = m0.read(uint2(uint(ix1), uint(iy1))).xy;
    if (all(h00 == h10) && all(h00 == h01) && all(h00 == h11)) {
      half4 out4 = half4(h00.x, h00.y, 0.0h, 0.0h);
      mot.write(out4, base);
      mot.write(out4, base + uint2(1u, 0u));
      mot.write(out4, base + uint2(0u, 1u));
      mot.write(out4, base + uint2(1u, 1u));
      return;
    }
    int dep_wm1 = int(p.dep_w) - 1, dep_hm1 = int(p.dep_h) - 1;
    int dx0 = clamp(int(p.dox) + (ix0 << 2) + 2, 0, dep_wm1);
    int dx1 = clamp(int(p.dox) + (ix1 << 2) + 2, 0, dep_wm1);
    int dy0 = clamp(int(p.doy) + (iy0 << 2) + 2, 0, dep_hm1);
    int dy1 = clamp(int(p.doy) + (iy1 << 2) + 2, 0, dep_hm1);
    float d00 = dep.read(uint2(uint(dx0), uint(dy0)));
    float d10 = dep.read(uint2(uint(dx1), uint(dy0)));
    float d01 = dep.read(uint2(uint(dx0), uint(dy1)));
    float d11 = dep.read(uint2(uint(dx1), uint(dy1)));
    float2 mv00 = float2(h00), mv10 = float2(h10), mv01 = float2(h01), mv11 = float2(h11);
    float tx0 = (gid.x & 1u) ? 0.125f : 0.625f, tx1 = tx0 + 0.25f;
    float ty0 = (gid.y & 1u) ? 0.125f : 0.625f, ty1 = ty0 + 0.25f;
    uint dcx0 = uint(clamp(int(p.dox + base.x),      0, dep_wm1));
    uint dcx1 = uint(clamp(int(p.dox + base.x + 1u), 0, dep_wm1));
    uint dcy0 = uint(clamp(int(p.doy + base.y),      0, dep_hm1));
    uint dcy1 = uint(clamp(int(p.doy + base.y + 1u), 0, dep_hm1));
    mot.write(fg_bilateral_m0_px(tx0, ty0, dep.read(uint2(dcx0, dcy0)), d00, d10, d01, d11, mv00, mv10, mv01, mv11), base);
    mot.write(fg_bilateral_m0_px(tx1, ty0, dep.read(uint2(dcx1, dcy0)), d00, d10, d01, d11, mv00, mv10, mv01, mv11), base + uint2(1u, 0u));
    mot.write(fg_bilateral_m0_px(tx0, ty1, dep.read(uint2(dcx0, dcy1)), d00, d10, d01, d11, mv00, mv10, mv01, mv11), base + uint2(0u, 1u));
    mot.write(fg_bilateral_m0_px(tx1, ty1, dep.read(uint2(dcx1, dcy1)), d00, d10, d01, d11, mv00, mv10, mv01, mv11), base + uint2(1u, 1u));
    return;
  }

  // General non-4:1 ratio path: precompute 2 scale divides and defer sx_d/sy_d past uniform fast-out
  float scale_x = float(w0) / float(p.cw), scale_y = float(h0) / float(p.ch);
  float fx0 = (float(base.x) + 0.5f) * scale_x - 0.5f;
  float fy0 = (float(base.y) + 0.5f) * scale_y - 0.5f;
  float fx1 = (float(base.x + 1u) + 0.5f) * scale_x - 0.5f;
  float fy1 = (float(base.y + 1u) + 0.5f) * scale_y - 0.5f;
  int x0_a = int(floor(fx0)), x0_b = int(floor(fx1));
  int y0_a = int(floor(fy0)), y0_b = int(floor(fy1));

  // Register-cached 2x2 quad fast path (0 TG SRAM, 0 barriers, deferred depth scales)
  if (x0_a == x0_b && y0_a == y0_b && base.x + 1u < p.cw && base.y + 1u < p.ch) {
    int ix0 = clamp(x0_a, 0, w0 - 1), ix1 = clamp(x0_a + 1, 0, w0 - 1);
    int iy0 = clamp(y0_a, 0, h0 - 1), iy1 = clamp(y0_a + 1, 0, h0 - 1);
    half2 h00 = m0.read(uint2(uint(ix0), uint(iy0))).xy;
    half2 h10 = m0.read(uint2(uint(ix1), uint(iy0))).xy;
    half2 h01 = m0.read(uint2(uint(ix0), uint(iy1))).xy;
    half2 h11 = m0.read(uint2(uint(ix1), uint(iy1))).xy;
    if (all(h00 == h10) && all(h00 == h01) && all(h00 == h11)) {
      half4 out4 = half4(h00.x, h00.y, 0.0h, 0.0h);
      mot.write(out4, base);
      mot.write(out4, base + uint2(1u, 0u));
      mot.write(out4, base + uint2(0u, 1u));
      mot.write(out4, base + uint2(1u, 1u));
      return;
    }
    int dep_wm1 = int(p.dep_w) - 1, dep_hm1 = int(p.dep_h) - 1;
    float sx_d = float(p.cw) / float(w0), sy_d = float(p.ch) / float(h0);
    int dx0 = clamp(int(p.dox) + int((float(ix0) + 0.5f) * sx_d), 0, dep_wm1);
    int dx1 = clamp(int(p.dox) + int((float(ix1) + 0.5f) * sx_d), 0, dep_wm1);
    int dy0 = clamp(int(p.doy) + int((float(iy0) + 0.5f) * sy_d), 0, dep_hm1);
    int dy1 = clamp(int(p.doy) + int((float(iy1) + 0.5f) * sy_d), 0, dep_hm1);
    float d00 = dep.read(uint2(uint(dx0), uint(dy0)));
    float d10 = dep.read(uint2(uint(dx1), uint(dy0)));
    float d01 = dep.read(uint2(uint(dx0), uint(dy1)));
    float d11 = dep.read(uint2(uint(dx1), uint(dy1)));
    float2 mv00 = float2(h00), mv10 = float2(h10), mv01 = float2(h01), mv11 = float2(h11);
    float tx0 = fx0 - float(x0_a), tx1 = fx1 - float(x0_a);
    float ty0 = fy0 - float(y0_a), ty1 = fy1 - float(y0_a);
    uint dcx0 = uint(clamp(int(p.dox + base.x),      0, dep_wm1));
    uint dcx1 = uint(clamp(int(p.dox + base.x + 1u), 0, dep_wm1));
    uint dcy0 = uint(clamp(int(p.doy + base.y),      0, dep_hm1));
    uint dcy1 = uint(clamp(int(p.doy + base.y + 1u), 0, dep_hm1));
    mot.write(fg_bilateral_m0_px(tx0, ty0, dep.read(uint2(dcx0, dcy0)), d00, d10, d01, d11, mv00, mv10, mv01, mv11), base);
    mot.write(fg_bilateral_m0_px(tx1, ty0, dep.read(uint2(dcx1, dcy0)), d00, d10, d01, d11, mv00, mv10, mv01, mv11), base + uint2(1u, 0u));
    mot.write(fg_bilateral_m0_px(tx0, ty1, dep.read(uint2(dcx0, dcy1)), d00, d10, d01, d11, mv00, mv10, mv01, mv11), base + uint2(0u, 1u));
    mot.write(fg_bilateral_m0_px(tx1, ty1, dep.read(uint2(dcx1, dcy1)), d00, d10, d01, d11, mv00, mv10, mv01, mv11), base + uint2(1u, 1u));
    return;
  }

  // Exact per-pixel fallback for non-aligned ratios or crop/image edges
  int dep_wm1 = int(p.dep_w) - 1, dep_hm1 = int(p.dep_h) - 1;
  float sx_d = float(p.cw) / float(w0), sy_d = float(p.ch) / float(h0);
  for (uint oy = 0u; oy < 2u; oy++) {
    uint gy = base.y + oy;
    if (gy >= p.ih) continue;
    for (uint ox = 0u; ox < 2u; ox++) {
      uint gx = base.x + ox;
      if (gx >= p.iw) continue;
      uint2 gp = uint2(gx, gy);
      if (gx >= p.cw || gy >= p.ch) {
        mot.write(half4(0.0h), gp);
        continue;
      }
      float fx = (ox == 0u) ? fx0 : fx1;
      float fy = (oy == 0u) ? fy0 : fy1;
      int x0 = (ox == 0u) ? x0_a : x0_b;
      int y0 = (oy == 0u) ? y0_a : y0_b;
      float tx = fx - float(x0), ty = fy - float(y0);
      int ix0 = clamp(x0, 0, w0 - 1), ix1 = clamp(x0 + 1, 0, w0 - 1);
      int iy0 = clamp(y0, 0, h0 - 1), iy1 = clamp(y0 + 1, 0, h0 - 1);
      half2 h00 = m0.read(uint2(uint(ix0), uint(iy0))).xy;
      half2 h10 = m0.read(uint2(uint(ix1), uint(iy0))).xy;
      half2 h01 = m0.read(uint2(uint(ix0), uint(iy1))).xy;
      half2 h11 = m0.read(uint2(uint(ix1), uint(iy1))).xy;
      if (all(h00 == h10) && all(h00 == h01) && all(h00 == h11)) {
        mot.write(half4(h00.x, h00.y, 0.0h, 0.0h), gp);
        continue;
      }
      float d_center = dep.read(uint2(uint(clamp(int(p.dox + gx), 0, dep_wm1)), uint(clamp(int(p.doy + gy), 0, dep_hm1))));
      int dx0 = clamp(int(p.dox) + int((float(ix0) + 0.5f) * sx_d), 0, dep_wm1);
      int dx1 = clamp(int(p.dox) + int((float(ix1) + 0.5f) * sx_d), 0, dep_wm1);
      int dy0 = clamp(int(p.doy) + int((float(iy0) + 0.5f) * sy_d), 0, dep_hm1);
      int dy1 = clamp(int(p.doy) + int((float(iy1) + 0.5f) * sy_d), 0, dep_hm1);
      float d00 = dep.read(uint2(uint(dx0), uint(dy0)));
      float d10 = dep.read(uint2(uint(dx1), uint(dy0)));
      float d01 = dep.read(uint2(uint(dx0), uint(dy1)));
      float d11 = dep.read(uint2(uint(dx1), uint(dy1)));
      mot.write(fg_bilateral_m0_px(tx, ty, d_center, d00, d10, d01, d11, float2(h00), float2(h10), float2(h01), float2(h11)), gp);
    }
  }
}

kernel void fg_me_upsample_mot(
    texture2d<half, access::read> cur_l0 [[texture(0)]],
    texture2d<half, access::read> prev_l0 [[texture(1)]],
    texture2d<half, access::read> m1 [[texture(2)]],
    depth2d<float, access::read> dep [[texture(3)]],
    texture2d<half, access::write> mot [[texture(4)]],
    constant FgMeParams &p [[buffer(0)]],
    device const FgMeStatRo *stat [[buffer(1)]],
    uint2 gid [[thread_position_in_grid]]) {
  if (gid.x >= p.iw || gid.y >= p.ih) return;
  bool is_cut = fg_stat_is_cut(stat->total_cnt, stat->sum_sad, stat->hi_cnt);
  bool is_still = fg_stat_is_still(stat->total_cnt, stat->sum_sad, stat->hi_cnt, stat->nz_cnt);
  if (is_cut || is_still || gid.x >= p.cw || gid.y >= p.ch) { mot.write(half4(0.0h), gid); return; }
  float u = (float(gid.x) + 0.5f) / float(p.cw);
  float v = (float(gid.y) + 0.5f) / float(p.ch);
  int w0 = int(p.w0), h0 = int(p.h0);
  int w1 = int(m1.get_width()), h1 = int(m1.get_height());
  int2 c0 = int2(clamp(int(u * float(w0)), 0, w0 - 1), clamp(int(v * float(h0)), 0, h0 - 1));
  int2 c1 = int2(clamp(int(u * float(w1)), 0, w1 - 1), clamp(int(v * float(h1)), 0, h1 - 1));
  float2 cand0 = float2(m1.read(uint2(c1)).xy);
  float2 nb_v[4];
  int2 nb_off[4];
  int n_nb = 0;
  if (c1.x > 0) {
    float2 v1 = float2(m1.read(uint2(uint(c1.x - 1), uint(c1.y))).xy);
    if ((v1.x != 0.0f || v1.y != 0.0f) && (v1.x != cand0.x || v1.y != cand0.y)) { nb_v[n_nb] = v1; nb_off[n_nb] = int2(-1, 0); n_nb++; }
  }
  if (c1.x + 1 < w1) {
    float2 v1 = float2(m1.read(uint2(uint(c1.x + 1), uint(c1.y))).xy);
    if ((v1.x != 0.0f || v1.y != 0.0f) && (v1.x != cand0.x || v1.y != cand0.y)) { nb_v[n_nb] = v1; nb_off[n_nb] = int2(1, 0); n_nb++; }
  }
  if (c1.y > 0) {
    float2 v1 = float2(m1.read(uint2(uint(c1.x), uint(c1.y - 1))).xy);
    if ((v1.x != 0.0f || v1.y != 0.0f) && (v1.x != cand0.x || v1.y != cand0.y)) { nb_v[n_nb] = v1; nb_off[n_nb] = int2(0, -1); n_nb++; }
  }
  if (c1.y + 1 < h1) {
    float2 v1 = float2(m1.read(uint2(uint(c1.x), uint(c1.y + 1))).xy);
    if ((v1.x != 0.0f || v1.y != 0.0f) && (v1.x != cand0.x || v1.y != cand0.y)) { nb_v[n_nb] = v1; nb_off[n_nb] = int2(0, 1); n_nb++; }
  }
  bool has_c0 = (cand0.x != 0.0f || cand0.y != 0.0f);
  if (!has_c0 && n_nb == 0) { mot.write(half4(0.0h), gid); return; }
  float2 s10 = float2(float(w0) / float(w1), float(h0) / float(h1));
  half3 r0, r1, r2;
  fg_load3x3(cur_l0, c0, w0, h0, r0, r1, r2);
  half3 p0, p1, p2;
  fg_load3x3(prev_l0, c0, w0, h0, p0, p1, p2);
  half3 a0 = abs(r0 - p0), a1 = abs(r1 - p1), a2 = abs(r2 - p2);
  half3 d0_sum = a0 + a1 + a2;
  float2 best_v = float2(0.0f);
  float best_cost = float(d0_sum.x + d0_sum.y + d0_sum.z) * (1.0f / 9.0f);
  float raw_zero = best_cost;
  float dc0 = float(a1.y);
  half rmax = max(max(r0.x, max(r0.y, r0.z)), max(max(r1.x, max(r1.y, r1.z)), max(r2.x, max(r2.y, r2.z))));
  half rmin = min(min(r0.x, min(r0.y, r0.z)), min(min(r1.x, min(r1.y, r1.z)), min(r2.x, min(r2.y, r2.z))));
  float contrast = float(rmax - rmin);
  const half thr = half(0.008f);
  uint static_cnt = uint(a0.x <= thr) + uint(a0.y <= thr) + uint(a0.z <= thr)
                  + uint(a1.x <= thr) + uint(a1.y <= thr) + uint(a1.z <= thr)
                  + uint(a2.x <= thr) + uint(a2.y <= thr) + uint(a2.z <= thr);
  int2 seen_d0[5];
  float seen_raw[5];
  int n_d0 = 0;
  if (has_c0) {
    float m_pen0 = 0.001f * (fabs(cand0.x) + fabs(cand0.y));
    if (m_pen0 < best_cost) {
      int2 d0 = int2(round(cand0 * s10));
      float raw;
      if (d0.x == 0 && d0.y == 0) {
        raw = raw_zero;
      } else {
        raw = fg_sad3x3_cached(r0, r1, r2, prev_l0, c0 + d0, w0, h0);
        seen_d0[n_d0] = d0;
        seen_raw[n_d0] = raw;
        n_d0++;
      }
      float cost = raw + m_pen0;
      if (cost < best_cost) { best_cost = cost; best_v = cand0; }
    }
  }
  if (n_nb > 0) {
    int dx_here = int(min(p.dox + gid.x, p.dep_w - 1u));
    int dy_here = int(min(p.doy + gid.y, p.dep_h - 1u));
    int dstep_x = max(1, int(p.cw / max(1u, uint(w1))));
    int dstep_y = max(1, int(p.ch / max(1u, uint(h1))));
    bool have_z = false;
    float z_here = 0.0f;
    for (int i = 0; i < n_nb; i++) {
      float2 cand = nb_v[i];
      float m_pen = 0.001f * (fabs(cand.x) + fabs(cand.y));
      if (m_pen >= best_cost) continue;
      if (!have_z) {
        z_here = dep.read(uint2(dx_here, dy_here));
        have_z = true;
      }
      int dpx = clamp(dx_here + nb_off[i].x * dstep_x, 0, int(p.dep_w) - 1);
      int dpy = clamp(dy_here + nb_off[i].y * dstep_y, 0, int(p.dep_h) - 1);
      float dz = fabs(z_here - dep.read(uint2(dpx, dpy)));
      float z_pen = (dz > 0.015f) ? (0.35f + dz * 2.0f) : 0.0f;
      float pen = z_pen + m_pen;
      if (pen >= best_cost) continue;
      int2 d0 = int2(round(cand * s10));
      float raw;
      if (d0.x == 0 && d0.y == 0) {
        raw = raw_zero;
      } else {
        bool hit = false;
        for (int m = 0; m < n_d0; m++) {
          if (seen_d0[m].x == d0.x && seen_d0[m].y == d0.y) { raw = seen_raw[m]; hit = true; break; }
        }
        if (!hit) {
          raw = fg_sad3x3_cached(r0, r1, r2, prev_l0, c0 + d0, w0, h0);
          seen_d0[n_d0] = d0;
          seen_raw[n_d0] = raw;
          n_d0++;
        }
      }
      float cost = raw + pen;
      if (cost < best_cost) { best_cost = cost; best_v = cand; }
    }
  }
  if ((best_v.x != 0.0f || best_v.y != 0.0f) && dc0 <= 0.006f && contrast >= 0.18f && static_cnt >= 4u) {
    int2 d_best = int2(round(best_v * s10));
    int2 sp = clamp(c0 + d_best, int2(0), int2(w0 - 1, h0 - 1));
    half p_sp = (sp.x == c0.x && sp.y == c0.y) ? p1.y : prev_l0.read(uint2(sp)).x;
    float dc_shift = fabs(float(r1.y - p_sp));
    if (dc_shift > dc0 + 0.04f) best_v = float2(0.0f);
  }
  float sx = float(p.cw) / float(w1), sy = float(p.ch) / float(h1);
  float vx = clamp(best_v.x * sx, -float(p.cw) * 0.25f, float(p.cw) * 0.25f);
  float vy = clamp(best_v.y * sy, -float(p.ch) * 0.25f, float(p.ch) * 0.25f);
  mot.write(half4(half(vx), half(vy), 0.0h, 0.0h), gid);
}

struct FgCutVert {
  float4 pos [[position]];
  float2 uv;
};

vertex FgCutVert fg_cut_guard_vs(
    uint vid [[vertex_id]],
    uint iid [[instance_id]],
    constant FgMeParams &p [[buffer(0)]],
    const device ushort2 *tiles [[buffer(1)]]) {
  ushort2 tile = tiles[iid];
  float inv_w0 = 1.0f / float(p.w0);
  float inv_h0 = 1.0f / float(p.h0);
  float x0 = max(0.0f, float(tile.x * 8u) - 1.0f) * inv_w0;
  float y0 = max(0.0f, float(tile.y * 8u) - 1.0f) * inv_h0;
  float x1 = min(float(p.w0), float((tile.x + 1u) * 8u) + 1.0f) * inv_w0;
  float y1 = min(float(p.h0), float((tile.y + 1u) * 8u) + 1.0f) * inv_h0;
  float cx = float((0x1Au >> vid) & 1u);
  float cy = float((0x34u >> vid) & 1u);
  float2 uv = float2(mix(x0, x1, cx), mix(y0, y1, cy));
  FgCutVert out;
  out.pos = float4(uv.x * 2.0f - 1.0f, 1.0f - uv.y * 2.0f, 0.0f, 1.0f);
  out.uv = uv;
  return out;
}

fragment float4 fg_cut_guard_fs(
    FgCutVert in [[stage_in]],
    texture2d<half, access::sample> cut_l0 [[texture(0)]],
    texture2d<float, access::read> col [[texture(1)]],
    sampler samp [[sampler(0)]]) {
  half alpha = cut_l0.sample(samp, in.uv, level(0)).x;
  if (alpha <= half(0.5f / 255.0f)) discard_fragment();
  uint2 px = min(uint2(in.pos.xy), uint2(col.get_width() - 1u, col.get_height() - 1u));
  float4 c = col.read(px);
  return float4(c.rgb, float(alpha));
}

kernel void fg_me_cut_guard(
    texture2d<float, access::read> col_raw [[texture(0)]],
    texture2d<float, access::write> out_raw [[texture(1)]],
    texture2d<half, access::read> cur_l0 [[texture(2)]],
    texture2d<half, access::read> prev_l0 [[texture(3)]],
    texture2d<half, access::read> m1 [[texture(4)]],
    device const FgMeStatRo *stat [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]) {
  uint ow = out_raw.get_width(), oh = out_raw.get_height();
  if (gid.x >= ow || gid.y >= oh) return;
  if (fg_stat_is_cut(stat->total_cnt, stat->sum_sad, stat->hi_cnt) ||
      fg_stat_is_still(stat->total_cnt, stat->sum_sad, stat->hi_cnt, stat->nz_cnt)) {
    out_raw.write(col_raw.read(gid), gid);
    return;
  }
  float u = (float(gid.x) + 0.5f) / float(ow);
  float v = (float(gid.y) + 0.5f) / float(oh);
  int w0 = int(cur_l0.get_width()), h0 = int(cur_l0.get_height());
  int w1 = int(m1.get_width()), h1 = int(m1.get_height());
  int2 c0 = int2(clamp(int(u * float(w0)), 0, w0 - 1), clamp(int(v * float(h0)), 0, h0 - 1));
  half rc = cur_l0.read(uint2(c0)).x;
  half pc = prev_l0.read(uint2(c0)).x;
  float dc0 = fabs(float(rc - pc));
  if (dc0 > 0.006f) return;
  int2 c1 = int2(clamp(int(u * float(w1)), 0, w1 - 1), clamp(int(v * float(h1)), 0, h1 - 1));
  float best_mag = 0.0f;
  float2 bg_v = float2(0.0f);
  int xm1 = max(0, c1.x - 1), xp1 = min(w1 - 1, c1.x + 1);
  int ym1 = max(0, c1.y - 1), yp1 = min(h1 - 1, c1.y + 1);
  int xm3 = max(0, c1.x - 3), xp3 = min(w1 - 1, c1.x + 3);
  int ym3 = max(0, c1.y - 3), yp3 = min(h1 - 1, c1.y + 3);
  fg_cut_tap(m1, c1.x, c1.y, best_mag, bg_v);
  if (c1.x > 0)      fg_cut_tap(m1, xm1,  c1.y, best_mag, bg_v);
  if (c1.x < w1 - 1) fg_cut_tap(m1, xp1,  c1.y, best_mag, bg_v);
  if (c1.y > 0)      fg_cut_tap(m1, c1.x, ym1,  best_mag, bg_v);
  if (c1.y < h1 - 1) fg_cut_tap(m1, c1.x, yp1,  best_mag, bg_v);
  if (xm3 != xm1)    fg_cut_tap(m1, xm3,  c1.y, best_mag, bg_v);
  if (xp3 != xp1)    fg_cut_tap(m1, xp3,  c1.y, best_mag, bg_v);
  if (ym3 != ym1)    fg_cut_tap(m1, c1.x, ym3,  best_mag, bg_v);
  if (yp3 != yp1)    fg_cut_tap(m1, c1.x, yp3,  best_mag, bg_v);
  if (best_mag < 0.75f) return;
  half3 r0, r1, r2;
  fg_load3x3_reuse_center(cur_l0, c0, w0, h0, rc, r0, r1, r2);
  half rmax = max(max(r0.x, max(r0.y, r0.z)), max(max(r1.x, max(r1.y, r1.z)), max(r2.x, max(r2.y, r2.z))));
  half rmin = min(min(r0.x, min(r0.y, r0.z)), min(min(r1.x, min(r1.y, r1.z)), min(r2.x, min(r2.y, r2.z))));
  if (float(rmax - rmin) < 0.18f) return;
  float2 s10 = float2(float(w0) / float(w1), float(h0) / float(h1));
  int2 d_bg = int2(round(bg_v * s10));
  int2 sp = clamp(c0 + d_bg, int2(0), int2(w0 - 1, h0 - 1));
  if (sp.x == c0.x && sp.y == c0.y) return;
  half p_sp = prev_l0.read(uint2(sp)).x;
  float dc_shift = fabs(float(rc - p_sp));
  if (!(dc_shift > dc0 + 0.04f)) return;
  half3 p0, p1, p2;
  fg_load3x3_reuse_center(prev_l0, c0, w0, h0, pc, p0, p1, p2);
  half3 a0 = abs(r0 - p0), a1 = abs(r1 - p1), a2 = abs(r2 - p2);
  const half thr = half(0.008f);
  uint static_cnt = uint(a0.x <= thr) + uint(a0.y <= thr) + uint(a0.z <= thr)
                  + uint(a1.x <= thr) + uint(a1.y <= thr) + uint(a1.z <= thr)
                  + uint(a2.x <= thr) + uint(a2.y <= thr) + uint(a2.z <= thr);
  if (static_cnt < 3u) return;
  out_raw.write(col_raw.read(gid), gid);
}

kernel void fg_ml_pack_l1(
    texture2d<half, access::read> cur_l1 [[texture(0)]],
    texture2d<half, access::sample> prev_l1 [[texture(1)]],
    texture2d<half, access::read> m1 [[texture(2)]],
    sampler samp [[sampler(0)]],
    device half *out_ten [[buffer(0)]],
    constant FgMeParams &p [[buffer(1)]],
    device const FgMeStatRo *stat [[buffer(2)]],
    uint2 gid [[thread_position_in_grid]]) {
  if (gid.x >= p.w1 || gid.y >= p.h1) return;
  if (fg_stat_is_cut(stat->total_cnt, stat->sum_sad, stat->hi_cnt) ||
      fg_stat_is_still(stat->total_cnt, stat->sum_sad, stat->hi_cnt, stat->nz_cnt)) {
    return;
  }
  half cur = cur_l1.read(gid).x;
  float2 mv = float2(m1.read(gid).xy);
  float2 inv_sz = float2(1.0f / float(p.w1), 1.0f / float(p.h1));
  float2 uv_warp = clamp((float2(gid) + 0.5f + mv) * inv_sz, float2(0.0f), float2(1.0f));
  half warp_diff = half(float(prev_l1.sample(samp, uv_warp, level(0)).x) - float(cur));
  uint xm = (gid.x > 0u) ? (gid.x - 1u) : 0u;
  uint xp = min(gid.x + 1u, p.w1 - 1u);
  uint ym = (gid.y > 0u) ? (gid.y - 1u) : 0u;
  uint yp = min(gid.y + 1u, p.h1 - 1u);
  half gx = half(0.5f * (float(cur_l1.read(uint2(xp, gid.y)).x) - float(cur_l1.read(uint2(xm, gid.y)).x)));
  half gy = half(0.5f * (float(cur_l1.read(uint2(gid.x, yp)).x) - float(cur_l1.read(uint2(gid.x, ym)).x)));
  uint plane = p.ml_in_stride * p.h1;
  uint off = gid.y * p.ml_in_stride + gid.x;
  out_ten[0u * plane + off] = cur;
  out_ten[1u * plane + off] = warp_diff;
  out_ten[2u * plane + off] = gx;
  out_ten[3u * plane + off] = gy;
  out_ten[4u * plane + off] = half(mv.x * (1.0f / 16.0f));
  out_ten[5u * plane + off] = half(mv.y * (1.0f / 16.0f));
}

kernel void fg_ml_apply_l1(
    texture2d<half, access::read> cur_l1 [[texture(0)]],
    texture2d<half, access::sample> prev_l1 [[texture(1)]],
    texture2d<half, access::read> m1_in [[texture(2)]],
    texture2d<half, access::write> m1_out [[texture(3)]],
    sampler samp [[sampler(0)]],
    device const half *ml_out [[buffer(0)]],
    constant FgMeParams &p [[buffer(1)]],
    device const FgMeStatRo *stat [[buffer(2)]],
    uint2 gid [[thread_position_in_grid]],
    uint2 tg [[threadgroup_position_in_grid]],
    uint2 tid [[thread_position_in_threadgroup]],
    uint li [[thread_index_in_threadgroup]]) {
  if (fg_stat_is_cut(stat->total_cnt, stat->sum_sad, stat->hi_cnt) ||
      fg_stat_is_still(stat->total_cnt, stat->sum_sad, stat->hi_cnt, stat->nz_cnt)) {
    if (gid.x < p.w1 && gid.y < p.h1) m1_out.write(half4(0.0h), gid);
    return;
  }
  threadgroup half tg_cur[18][18];
  int iw1 = int(p.w1), ih1 = int(p.h1);
  int bx = int(tg.x * 16u) - 1, by = int(tg.y * 16u) - 1;
  for (uint idx = li; idx < 324u; idx += 256u) {
    uint ty = idx / 18u;
    uint tx = idx - ty * 18u;
    uint sx = uint(clamp(bx + int(tx), 0, iw1 - 1));
    uint sy = uint(clamp(by + int(ty), 0, ih1 - 1));
    tg_cur[ty][tx] = cur_l1.read(uint2(sx, sy)).x;
  }
  threadgroup_barrier(mem_flags::mem_threadgroup);
  if (gid.x >= p.w1 || gid.y >= p.h1) return;
  half2 hv_bm = m1_in.read(gid).xy;
  uint plane = p.ml_out_stride * p.h1;
  uint off = gid.y * p.ml_out_stride + gid.x;
  float dvx = float(ml_out[0u * plane + off]);
  float dvy = float(ml_out[1u * plane + off]);
  float raw_conf = float(ml_out[2u * plane + off]);
  if (!isfinite(dvx) || !isfinite(dvy) || !isfinite(raw_conf) || (fabs(dvx) + fabs(dvy) < 0.03f)) {
    m1_out.write(half4(hv_bm.x, hv_bm.y, 0.0h, 0.0h), gid);
    return;
  }
  float conf = 1.0f / (1.0f + exp(-clamp(raw_conf, -8.0f, 8.0f)));
  float2 dv = clamp(float2(dvx, dvy), float2(-1.5f), float2(1.5f)) * conf;
  if (fabs(dv.x) + fabs(dv.y) < 0.03f) {
    m1_out.write(half4(hv_bm.x, hv_bm.y, 0.0h, 0.0h), gid);
    return;
  }
  float2 v_bm = float2(hv_bm);
  half3 r0 = half3(tg_cur[tid.y][tid.x],      tg_cur[tid.y][tid.x + 1u],      tg_cur[tid.y][tid.x + 2u]);
  half3 r1 = half3(tg_cur[tid.y + 1u][tid.x], tg_cur[tid.y + 1u][tid.x + 1u], tg_cur[tid.y + 1u][tid.x + 2u]);
  half3 r2 = half3(tg_cur[tid.y + 2u][tid.x], tg_cur[tid.y + 2u][tid.x + 1u], tg_cur[tid.y + 2u][tid.x + 2u]);
  half pc = prev_l1.read(gid).x;
  float dc0 = fabs(float(r1.y - pc));
  half rmax = max(max(r0.x, max(r0.y, r0.z)), max(max(r1.x, max(r1.y, r1.z)), max(r2.x, max(r2.y, r2.z))));
  half rmin = min(min(r0.x, min(r0.y, r0.z)), min(min(r1.x, min(r1.y, r1.z)), min(r2.x, min(r2.y, r2.z))));
  float contrast = float(rmax - rmin);
  if (dc0 <= 0.006f && contrast >= 0.18f) {
    m1_out.write(half4(hv_bm.x, hv_bm.y, 0.0h, 0.0h), gid);
    return;
  }
  float2 v_ml = v_bm + dv;
  float2 inv_sz = float2(1.0f / float(p.w1), 1.0f / float(p.h1));
  float err_bm = fg_sad3x3_sample(r0, r1, r2, prev_l1, samp, float2(gid) + v_bm, inv_sz);
  float err_ml = fg_sad3x3_sample(r0, r1, r2, prev_l1, samp, float2(gid) + v_ml, inv_sz);
  float tol = (contrast < 0.03f) ? 0.004f : 0.0f;
  float2 v_final = (err_ml <= err_bm + tol) ? v_ml : v_bm;
  m1_out.write(half4(half(v_final.x), half(v_final.y), 0.0h, 0.0h), gid);
}

#if __METAL_VERSION__ >= 400 && __has_include(<MetalPerformancePrimitives/MPPTensorOpsConvolution2d.h>)
kernel void fg_mpp_flow_l1(
    texture2d<half, access::read> cur_l1 [[texture(0)]],
    texture2d<half, access::sample> prev_l1 [[texture(1)]],
    texture2d<half, access::read> m1_in [[texture(2)]],
    texture2d<half, access::write> m1_out [[texture(3)]],
    sampler samp [[sampler(0)]],
    device half *w_buf [[buffer(0)]],
    constant FgMeParams &p [[buffer(1)]],
    device const FgMeStatRo *stat [[buffer(2)]],
    uint2 tg [[threadgroup_position_in_grid]],
    uint li [[thread_index_in_threadgroup]],
    uint si [[simdgroup_index_in_threadgroup]],
    uint sl [[thread_index_in_simdgroup]],
    uint nsg [[simdgroups_per_threadgroup]]) {
  int iw1 = int(p.w1), ih1 = int(p.h1);
  int tx0 = int(tg.x) * 8, ty0 = int(tg.y) * 8;
  if (fg_stat_is_cut(stat->total_cnt, stat->sum_sad, stat->hi_cnt) ||
      fg_stat_is_still(stat->total_cnt, stat->sum_sad, stat->hi_cnt, stat->nz_cnt)) {
    if (li < 64u) {
      int gx = tx0 + int(li & 7u);
      int gy = ty0 + int(li >> 3u);
      if (gx < iw1 && gy < ih1) m1_out.write(half4(0.0h), uint2(uint(gx), uint(gy)));
    }
    return;
  }

  // Threadgroup SRAM receptive-field pyramid (~19.1 KB; padded for 8-row MPPTensorOpsConvolution2d tile loads
  // matching present.metal so execution_simdgroups<4> never overreads past in_tg / h1_tg / h2_tg on Metal 4.1).
  threadgroup half tg_luma[16][16];
  threadgroup half2 tg_bm[8][8];
  threadgroup half in_tg[18 * 16 * 6];
  threadgroup half h1_tg[16 * 16 * 16];
  threadgroup half h2_tg[12 * 16 * 16];
  threadgroup half tg_c1b[16];
  threadgroup half tg_head_w[67];
  threadgroup float2 tg_vml[64];
  threadgroup uchar tg_need_sad[64];
  threadgroup uint tg_dyn[8];
  threadgroup float tg_err[64];

  // 1a. Pre-halo 8x8 interior check: load ONLY the 8x8 interior cur_l1/prev_l1/m1_in
  //     (64 texels instead of 256 + 83 weights) and exit after 1 barrier on static tiles.
  uint p_id = li & 63u;
  uint tile_lx = p_id & 7u;
  uint tile_ly = p_id >> 3u;
  int tile_gx = tx0 + int(tile_lx);
  int tile_gy = ty0 + int(tile_ly);
  bool tile_valid = (tile_gx < iw1 && tile_gy < ih1);
  uint2 tile_gp = uint2(uint(min(tile_gx, iw1 - 1)), uint(min(tile_gy, ih1 - 1)));
  half2 bm_reg = half2(0.0h);
  half pl_reg = 0.0h;
  bool my_dyn = false;
  if (li < 64u) {
    half cl = cur_l1.read(tile_gp).x;
    tg_luma[tile_ly + 4u][tile_lx + 4u] = cl;
    if (tile_valid) {
      pl_reg = prev_l1.read(tile_gp).x;
      bm_reg = m1_in.read(tile_gp).xy;
      my_dyn = !(abs(cl - pl_reg) < 0.008h && length(float2(bm_reg)) < 0.15f);
    }
  }
  bool sg_dyn = simd_any(my_dyn);
  if (sl == 0u && si < 8u) tg_dyn[si] = sg_dyn ? 1u : 0u;
  threadgroup_barrier(mem_flags::mem_threadgroup);
  uint any_dyn = tg_dyn[0];
  for (uint s = 1u; s < nsg && s < 8u; s++) any_dyn |= tg_dyn[s];
  if (any_dyn == 0u) {
    if (li < 64u && tile_valid) {
      m1_out.write(half4(bm_reg.x, bm_reg.y, 0.0h, 0.0h), tile_gp);
    }
    return;
  }

  // 1b. Dynamic tile: load the remaining 192 outer halo pixels of tg_luma[16][16]
  //     (top/bottom 4 rows on all 128 lanes; left/right 4 cols on lanes 0..63)
  //     in parallel with c1.bias (16 halfs) + c2.bias/c3.{weight,bias} (67 halfs) on lanes 64..127.
  {
    uint ly0 = (li < 64u) ? (li >> 4u) : (8u + (li >> 4u));
    uint lx0 = li & 15u;
    uint sx0 = uint(clamp(tx0 - 4 + int(lx0), 0, iw1 - 1));
    uint sy0 = uint(clamp(ty0 - 4 + int(ly0), 0, ih1 - 1));
    tg_luma[ly0][lx0] = cur_l1.read(uint2(sx0, sy0)).x;
  }
  if (li < 64u) {
    tg_bm[tile_ly][tile_lx] = bm_reg;
    uint ly1 = 4u + (li >> 3u);
    uint c3 = li & 7u;
    uint lx1 = (c3 < 4u) ? c3 : (c3 + 8u);
    uint sx1 = uint(clamp(tx0 - 4 + int(lx1), 0, iw1 - 1));
    uint sy1 = uint(clamp(ty0 - 4 + int(ly1), 0, ih1 - 1));
    tg_luma[ly1][lx1] = cur_l1.read(uint2(sx1, sy1)).x;
  } else {
    uint wi = li - 64u;
    tg_head_w[wi] = w_buf[3184u + wi];
    if (wi < 16u) tg_c1b[wi] = w_buf[864u + wi];
    if (wi < 3u) tg_head_w[64u + wi] = w_buf[3184u + 64u + wi];
  }
  threadgroup_barrier(mem_flags::mem_threadgroup);

  // 2. Pack exact 6-channel NHWC input [14x16x6] (valid cols 0..13 cover [tx0-3..tx0+10] x [ty0-3..ty0+10])
  //    with exact 0.0h zero-padding outside [0, w1) x [0, h1), cols 14..15, and guard rows 14..17
  float2 inv_sz = float2(1.0f / float(p.w1), 1.0f / float(p.h1));
  for (uint idx = li; idx < 18u * 16u; idx += 128u) {
    uint ly = idx >> 4u;
    uint lx = idx & 15u;
    int gx = tx0 - 3 + int(lx);
    int gy = ty0 - 3 + int(ly);
    uint base = idx * 6u;
    if (lx < 14u && ly < 14u && gx >= 0 && gx < iw1 && gy >= 0 && gy < ih1) {
      half cur = tg_luma[ly + 1u][lx + 1u];
      float2 mv = (lx >= 3u && lx < 11u && ly >= 3u && ly < 11u)
                ? float2(tg_bm[ly - 3u][lx - 3u])
                : float2(m1_in.read(uint2(uint(gx), uint(gy))).xy);
      float2 uv_warp = clamp((float2(float(gx), float(gy)) + 0.5f + mv) * inv_sz, float2(0.0f), float2(1.0f));
      half warp_diff = half(float(prev_l1.sample(samp, uv_warp, level(0)).x) - float(cur));
      half gx_v = half(0.5f * (float(tg_luma[ly + 1u][lx + 2u]) - float(tg_luma[ly + 1u][lx])));
      half gy_v = half(0.5f * (float(tg_luma[ly + 2u][lx + 1u]) - float(tg_luma[ly][lx + 1u])));
      in_tg[base + 0u] = cur;
      in_tg[base + 1u] = warp_diff;
      in_tg[base + 2u] = gx_v;
      in_tg[base + 3u] = gy_v;
      in_tg[base + 4u] = half(mv.x * (1.0f / 16.0f));
      in_tg[base + 5u] = half(mv.y * (1.0f / 16.0f));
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

  // 3. MPP Layer 1: Conv2d 6->16, 3x3, dilation=1, [14x16x6] -> [12x16x16] (valid cols 0..11)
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

  // Add c1.bias + SiLU and zero out-of-image pixels [tx0-2..tx0+9] x [ty0-2..ty0+9], cols 12..15, and guard rows 12..15
  for (uint idx = li; idx < 16u * 16u * 16u; idx += 128u) {
    uint p_idx = idx >> 4u;
    uint ch = idx & 15u;
    uint ly = p_idx >> 4u;
    uint lx = p_idx & 15u;
    int gx = tx0 - 2 + int(lx);
    int gy = ty0 - 2 + int(ly);
    if (ly < 12u && lx < 12u && gx >= 0 && gx < iw1 && gy >= 0 && gy < ih1) {
      float v = float(h1_tg[idx]) + float(tg_c1b[ch]);
      h1_tg[idx] = half(v / (1.0f + fast::exp(-v)));
    } else {
      h1_tg[idx] = 0.0h;
    }
  }
  threadgroup_barrier(mem_flags::mem_threadgroup);

  // 4. MPP Layer 2: Conv2d 16->16, 3x3, dilation=2, [16x16x16] (12 valid rows + 4 zero guard rows) -> [8x8x16]
  auto t_h1_pad = tensor<threadgroup half, dextents<int, 4>, tensor_inline>(
      h1_tg, dextents<int, 4>(16, 16, 16, 1));
  auto t_w2 = tensor<device half, dextents<int, 4>, tensor_inline>(
      w_buf + 880u, dextents<int, 4>(16, 16, 3, 3));
  auto t_h2 = tensor<threadgroup half, dextents<int, 4>, tensor_inline>(
      h2_tg, dextents<int, 4>(16, 8, 8, 1));
  constexpr auto desc2 = mpp::tensor_ops::convolution2d_descriptor(
      int4(16, 8, 8, 1),
      int4(16, 16, 16, 1),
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
  op2.run(t_h1_pad, t_w2, t_h2);
  threadgroup_barrier(mem_flags::mem_threadgroup);

  // 5. Fused c2.bias + SiLU + 1x1 c3 + static-HUD/negligible check on lanes 0..63 ONLY (zero duplicate reads/MLP on 64..127),
  //    then 128-thread parallel 3x3 SAD arbitration (lanes 0..63 compute err_bm while lanes 64..127 compute err_ml via tg_vml).
  float2 v_bm = float2(bm_reg);
  float2 v_ml = float2(0.0f);
  float contrast = 0.0f;
  half3 r0 = half3(0.0h), r1 = half3(0.0h), r2 = half3(0.0h);
  if (tile_valid) {
    r0 = half3(tg_luma[tile_ly + 3u][tile_lx + 3u], tg_luma[tile_ly + 3u][tile_lx + 4u], tg_luma[tile_ly + 3u][tile_lx + 5u]);
    r1 = half3(tg_luma[tile_ly + 4u][tile_lx + 3u], tg_luma[tile_ly + 4u][tile_lx + 4u], tg_luma[tile_ly + 4u][tile_lx + 5u]);
    r2 = half3(tg_luma[tile_ly + 5u][tile_lx + 3u], tg_luma[tile_ly + 5u][tile_lx + 4u], tg_luma[tile_ly + 5u][tile_lx + 5u]);
  }
  if (li < 64u) {
    uchar need = 0u;
    if (tile_valid) {
      float dc0 = fabs(float(r1.y - pl_reg));
      half rmax = max(max(r0.x, max(r0.y, r0.z)), max(max(r1.x, max(r1.y, r1.z)), max(r2.x, max(r2.y, r2.z))));
      half rmin = min(min(r0.x, min(r0.y, r0.z)), min(min(r1.x, min(r1.y, r1.z)), min(r2.x, min(r2.y, r2.z))));
      contrast = float(rmax - rmin);
      if (dc0 <= 0.006f && contrast >= 0.18f) {
        m1_out.write(half4(bm_reg.x, bm_reg.y, 0.0h, 0.0h), tile_gp);
      } else {
        uint hbase = p_id * 16u;
        float dvx = float(tg_head_w[64u]);
        float dvy = float(tg_head_w[65u]);
        float raw_conf = float(tg_head_w[66u]);
        for (uint ci = 0u; ci < 16u; ci++) {
          float h = float(h2_tg[hbase + ci]) + float(tg_head_w[ci]);
          float a = h / (1.0f + fast::exp(-h));
          dvx      += a * float(tg_head_w[16u + ci]);
          dvy      += a * float(tg_head_w[32u + ci]);
          raw_conf += a * float(tg_head_w[48u + ci]);
        }
        if (!isfinite(dvx) || !isfinite(dvy) || !isfinite(raw_conf)) {
          m1_out.write(half4(bm_reg.x, bm_reg.y, 0.0h, 0.0h), tile_gp);
        } else {
          float conf = 1.0f / (1.0f + fast::exp(-clamp(raw_conf, -8.0f, 8.0f)));
          float2 dv = clamp(float2(dvx, dvy), float2(-1.5f), float2(1.5f)) * conf;
          if (fabs(dv.x) + fabs(dv.y) < 0.03f) {
            m1_out.write(half4(bm_reg.x, bm_reg.y, 0.0h, 0.0h), tile_gp);
          } else {
            v_ml = v_bm + dv;
            tg_vml[p_id] = v_ml;
            need = 1u;
          }
        }
      }
    }
    tg_need_sad[p_id] = need;
  }
  threadgroup_barrier(mem_flags::mem_threadgroup);
  bool need_sad = (tg_need_sad[p_id] != 0u);
  float err_bm = 0.0f;
  if (need_sad) {
    if (li < 64u) {
      err_bm = fg_sad3x3_sample(r0, r1, r2, prev_l1, samp, float2(float(tile_gx), float(tile_gy)) + v_bm, inv_sz);
    } else {
      tg_err[p_id] = fg_sad3x3_sample(r0, r1, r2, prev_l1, samp, float2(float(tile_gx), float(tile_gy)) + tg_vml[p_id], inv_sz);
    }
  }
  threadgroup_barrier(mem_flags::mem_threadgroup);
  if (li < 64u && need_sad) {
    float err_ml = tg_err[p_id];
    float tol = (contrast < 0.03f) ? 0.004f : 0.0f;
    float2 v_final = (err_ml <= err_bm + tol) ? v_ml : v_bm;
    m1_out.write(half4(half(v_final.x), half(v_final.y), 0.0h, 0.0h), tile_gp);
  }
}
#endif

kernel void fg_mpp_matmul16x16(
    device half *a [[buffer(0)]],
    device half *b [[buffer(1)]],
    device float *c [[buffer(2)]]) {
  auto tA = tensor<device half, dextents<int, 2>, tensor_inline>(a, dextents<int, 2>(16, 16));
  auto tB = tensor<device half, dextents<int, 2>, tensor_inline>(b, dextents<int, 2>(16, 16));
  auto tC = tensor<device float, dextents<int, 2>, tensor_inline>(c, dextents<int, 2>(16, 16));
  constexpr auto desc = mpp::tensor_ops::matmul2d_descriptor(16, 16, 16);
  mpp::tensor_ops::matmul2d<desc, execution_simdgroup> op;
  op.run(tA, tB, tC);
}

// Wave 50 (DM_FRAMEGEN_ANE): pack cur_l1 + prev_l1 into static NCHW [1, 6, 135, 240] FP16
// (cur Y/gx/gy in ch 0..2, prev Y/gx/gy in ch 3..5) for dedicated Apple Neural Engine optical flow.
kernel void fg_ane_pack_l1(
    texture2d<half, access::sample> cur_l1 [[texture(0)]],
    texture2d<half, access::sample> prev_l1 [[texture(1)]],
    sampler samp [[sampler(0)]],
    device half *ane_in [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]],
    uint2 lid [[thread_position_in_threadgroup]],
    uint2 tgp [[threadgroup_position_in_grid]],
    uint2 nt [[threads_per_threadgroup]],
    uint li [[thread_index_in_threadgroup]]) {
  constexpr uint AW = 240u;
  constexpr uint AH = 135u;
  const float2 inv_a = float2(1.0f / float(AW), 1.0f / float(AH));
  threadgroup half tg_c[18][18], tg_p[18][18];

  float cy = 0.0f, cgx = 0.0f, cgy = 0.0f;
  float py = 0.0f, pgx = 0.0f, pgy = 0.0f;
  if (nt.x == 16u && nt.y == 16u) {
    const int bx = int(tgp.x * 16u) - 1;
    const int by = int(tgp.y * 16u) - 1;
    for (uint idx = li; idx < 18u * 18u; idx += 256u) {
      const uint ly = idx / 18u;
      const uint lx = idx - ly * 18u;
      const float2 suv = clamp((float2(float(bx + int(lx)), float(by + int(ly))) + 0.5f) * inv_a,
                               float2(0.0f), float2(1.0f));
      tg_c[ly][lx] = cur_l1.sample(samp, suv, level(0.0f)).x;
      tg_p[ly][lx] = prev_l1.sample(samp, suv, level(0.0f)).x;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (gid.x >= AW || gid.y >= AH) return;
    const uint tx = lid.x + 1u;
    const uint ty = lid.y + 1u;
    cy  = float(tg_c[ty][tx]);
    cgx = 0.5f * (float(tg_c[ty][tx + 1u]) - float(tg_c[ty][tx - 1u]));
    cgy = 0.5f * (float(tg_c[ty + 1u][tx]) - float(tg_c[ty - 1u][tx]));
    py  = float(tg_p[ty][tx]);
    pgx = 0.5f * (float(tg_p[ty][tx + 1u]) - float(tg_p[ty][tx - 1u]));
    pgy = 0.5f * (float(tg_p[ty + 1u][tx]) - float(tg_p[ty - 1u][tx]));
  } else {
    if (gid.x >= AW || gid.y >= AH) return;
    const float2 du = float2(inv_a.x, 0.0f);
    const float2 dv = float2(0.0f, inv_a.y);
    const float2 uv = (float2(gid) + 0.5f) * inv_a;

    py  = float(prev_l1.sample(samp, uv, level(0.0f)).x);
    pgx = 0.5f * (float(prev_l1.sample(samp, clamp(uv + du, float2(0.0f), float2(1.0f)), level(0.0f)).x) -
                  float(prev_l1.sample(samp, clamp(uv - du, float2(0.0f), float2(1.0f)), level(0.0f)).x));
    pgy = 0.5f * (float(prev_l1.sample(samp, clamp(uv + dv, float2(0.0f), float2(1.0f)), level(0.0f)).x) -
                  float(prev_l1.sample(samp, clamp(uv - dv, float2(0.0f), float2(1.0f)), level(0.0f)).x));

    cy  = float(cur_l1.sample(samp, uv, level(0.0f)).x);
    cgx = 0.5f * (float(cur_l1.sample(samp, clamp(uv + du, float2(0.0f), float2(1.0f)), level(0.0f)).x) -
                  float(cur_l1.sample(samp, clamp(uv - du, float2(0.0f), float2(1.0f)), level(0.0f)).x));
    cgy = 0.5f * (float(cur_l1.sample(samp, clamp(uv + dv, float2(0.0f), float2(1.0f)), level(0.0f)).x) -
                  float(cur_l1.sample(samp, clamp(uv - dv, float2(0.0f), float2(1.0f)), level(0.0f)).x));
  }

  const ulong plane = (ulong)(AW * AH);
  const ulong idx = (ulong)gid.y * (ulong)AW + (ulong)gid.x;
  ane_in[0u * plane + idx] = half(cy);
  ane_in[1u * plane + idx] = half(cgx);
  ane_in[2u * plane + idx] = half(cgy);
  ane_in[3u * plane + idx] = half(py);
  ane_in[4u * plane + idx] = half(pgx);
  ane_in[5u * plane + idx] = half(pgy);
}

// Wave 58 (W58-4): 64 B-aligned strided ANE input packer (ml_in_stride = 256 -> 512 B/row for true zero-copy ANE DMA).
kernel void fg_ane_pack_l1_strided(
    texture2d<half, access::sample> cur_l1 [[texture(0)]],
    texture2d<half, access::sample> prev_l1 [[texture(1)]],
    sampler samp [[sampler(0)]],
    device half *ane_in [[buffer(0)]],
    constant FgMeParams &p [[buffer(1)]],
    uint2 gid [[thread_position_in_grid]],
    uint2 lid [[thread_position_in_threadgroup]],
    uint2 tgp [[threadgroup_position_in_grid]],
    uint2 nt [[threads_per_threadgroup]],
    uint li [[thread_index_in_threadgroup]]) {
  constexpr uint AW = 240u;
  constexpr uint AH = 135u;
  const uint rs = (p.ml_in_stride >= AW) ? p.ml_in_stride : AW;
  const float2 inv_a = float2(1.0f / float(AW), 1.0f / float(AH));
  threadgroup half tg_c[18][18], tg_p[18][18];

  float cy = 0.0f, cgx = 0.0f, cgy = 0.0f;
  float py = 0.0f, pgx = 0.0f, pgy = 0.0f;
  if (nt.x == 16u && nt.y == 16u) {
    const int bx = int(tgp.x * 16u) - 1;
    const int by = int(tgp.y * 16u) - 1;
    for (uint idx = li; idx < 18u * 18u; idx += 256u) {
      const uint ly = idx / 18u;
      const uint lx = idx - ly * 18u;
      const float2 suv = clamp((float2(float(bx + int(lx)), float(by + int(ly))) + 0.5f) * inv_a,
                               float2(0.0f), float2(1.0f));
      tg_c[ly][lx] = cur_l1.sample(samp, suv, level(0.0f)).x;
      tg_p[ly][lx] = prev_l1.sample(samp, suv, level(0.0f)).x;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (gid.x >= AW || gid.y >= AH) return;
    const uint tx = lid.x + 1u;
    const uint ty = lid.y + 1u;
    cy  = float(tg_c[ty][tx]);
    cgx = 0.5f * (float(tg_c[ty][tx + 1u]) - float(tg_c[ty][tx - 1u]));
    cgy = 0.5f * (float(tg_c[ty + 1u][tx]) - float(tg_c[ty - 1u][tx]));
    py  = float(tg_p[ty][tx]);
    pgx = 0.5f * (float(tg_p[ty][tx + 1u]) - float(tg_p[ty][tx - 1u]));
    pgy = 0.5f * (float(tg_p[ty + 1u][tx]) - float(tg_p[ty - 1u][tx]));
  } else {
    if (gid.x >= AW || gid.y >= AH) return;
    const float2 du = float2(inv_a.x, 0.0f);
    const float2 dv = float2(0.0f, inv_a.y);
    const float2 uv = (float2(gid) + 0.5f) * inv_a;

    py  = float(prev_l1.sample(samp, uv, level(0.0f)).x);
    pgx = 0.5f * (float(prev_l1.sample(samp, clamp(uv + du, float2(0.0f), float2(1.0f)), level(0.0f)).x) -
                  float(prev_l1.sample(samp, clamp(uv - du, float2(0.0f), float2(1.0f)), level(0.0f)).x));
    pgy = 0.5f * (float(prev_l1.sample(samp, clamp(uv + dv, float2(0.0f), float2(1.0f)), level(0.0f)).x) -
                  float(prev_l1.sample(samp, clamp(uv - dv, float2(0.0f), float2(1.0f)), level(0.0f)).x));

    cy  = float(cur_l1.sample(samp, uv, level(0.0f)).x);
    cgx = 0.5f * (float(cur_l1.sample(samp, clamp(uv + du, float2(0.0f), float2(1.0f)), level(0.0f)).x) -
                  float(cur_l1.sample(samp, clamp(uv - du, float2(0.0f), float2(1.0f)), level(0.0f)).x));
    cgy = 0.5f * (float(cur_l1.sample(samp, clamp(uv + dv, float2(0.0f), float2(1.0f)), level(0.0f)).x) -
                  float(cur_l1.sample(samp, clamp(uv - dv, float2(0.0f), float2(1.0f)), level(0.0f)).x));
  }

  const ulong plane = (ulong)rs * (ulong)AH;
  const ulong idx = (ulong)gid.y * (ulong)rs + (ulong)gid.x;
  ane_in[0u * plane + idx] = half(cy);
  ane_in[1u * plane + idx] = half(cgx);
  ane_in[2u * plane + idx] = half(cgy);
  ane_in[3u * plane + idx] = half(py);
  ane_in[4u * plane + idx] = half(pgx);
  ane_in[5u * plane + idx] = half(pgy);
}

// Wave 50 (DM_FRAMEGEN_ANE): unpack dedicated ANE [1, 3, 135, 240] FP16 optical flow (vx_norm, vy_norm, conf)
// into L1 RG16Float motion field + populate FgMeStatMut scene-cut/still counters + HUD guard.
kernel void fg_ane_unpack_m1(
    texture2d<half, access::read> cur_l1 [[texture(0)]],
    texture2d<half, access::sample> prev_l1 [[texture(1)]],
    texture2d<half, access::write> m1_out [[texture(2)]],
    sampler samp [[sampler(0)]],
    device const half *ane_out [[buffer(0)]],
    constant FgMeParams &p [[buffer(1)]],
    device FgMeStatMut *stat [[buffer(2)]],
    uint2 gid [[thread_position_in_grid]],
    uint sl [[thread_index_in_simdgroup]],
    uint2 lid [[thread_position_in_threadgroup]],
    uint2 tgp [[threadgroup_position_in_grid]],
    uint2 nt [[threads_per_threadgroup]],
    uint li [[thread_index_in_threadgroup]],
    uint sg [[simdgroup_index_in_threadgroup]],
    uint nsg [[simdgroups_per_threadgroup]]) {
  constexpr uint AW = 240u;
  constexpr uint AH = 135u;
  const uint out_rs = (p.ml_out_stride >= AW) ? p.ml_out_stride : AW;
  const ulong plane = (ulong)out_rs * (ulong)AH;
  const bool valid = (gid.x < p.w1 && gid.y < p.h1);
  const bool use_tg = (nt.x == 16u && nt.y == 16u);

  threadgroup half tg_cur[18][18];
  threadgroup uint sh[8][4];
  if (use_tg) {
    const int iw1 = int(p.w1);
    const int ih1 = int(p.h1);
    const int bx = int(tgp.x * 16u) - 1;
    const int by = int(tgp.y * 16u) - 1;
    for (uint idx = li; idx < 18u * 18u; idx += 256u) {
      const uint ly = idx / 18u;
      const uint lx = idx - ly * 18u;
      const uint sx = uint(clamp(bx + int(lx), 0, iw1 - 1));
      const uint sy = uint(clamp(by + int(ly), 0, ih1 - 1));
      tg_cur[ly][lx] = cur_l1.read(uint2(sx, sy)).x;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
  }

  uint my_sad = 0u, my_hi = 0u, my_tot = 0u, my_nz = 0u;
  if (valid) {
    const float sx = float(AW) / float(p.w1);
    const float sy = float(AH) / float(p.h1);
    const float fx = clamp((float(gid.x) + 0.5f) * sx - 0.5f, 0.0f, float(AW - 1u));
    const float fy = clamp((float(gid.y) + 0.5f) * sy - 0.5f, 0.0f, float(AH - 1u));
    const uint x0 = uint(floor(fx)), y0 = uint(floor(fy));
    const uint x1 = min(x0 + 1u, AW - 1u), y1 = min(y0 + 1u, AH - 1u);
    const float tx = fx - float(x0), ty = fy - float(y0);

    const ulong i00 = (ulong)y0 * (ulong)out_rs + (ulong)x0;
    const ulong i10 = (ulong)y0 * (ulong)out_rs + (ulong)x1;
    const ulong i01 = (ulong)y1 * (ulong)out_rs + (ulong)x0;
    const ulong i11 = (ulong)y1 * (ulong)out_rs + (ulong)x1;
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

    const float conf = 1.0f / (1.0f + fast::exp(-clamp(cl, -8.0f, 8.0f)));
    // FgAneFlowNet predicts pan (prev = cur(x + pan)) scaled by 1/16; MetalFX backward MV (prev(x + mv) = cur(x)) is -pan.
    float2 mv = float2(-vx_n * 16.0f * (float(p.w1) / float(AW)),
                       -vy_n * 16.0f * (float(p.h1) / float(AH))) * conf;
    if (!isfinite(mv.x) || !isfinite(mv.y)) mv = float2(0.0f);
    mv = clamp(mv, float2(-12.0f), float2(12.0f));

    // HUD guard & scene-cut/still stat accumulation matching fg_me_coarse
    half3 r0, r1, r2;
    if (use_tg) {
      const uint lx = lid.x;
      const uint ly = lid.y;
      r0 = half3(tg_cur[ly     ][lx], tg_cur[ly     ][lx + 1u], tg_cur[ly     ][lx + 2u]);
      r1 = half3(tg_cur[ly + 1u][lx], tg_cur[ly + 1u][lx + 1u], tg_cur[ly + 1u][lx + 2u]);
      r2 = half3(tg_cur[ly + 2u][lx], tg_cur[ly + 2u][lx + 1u], tg_cur[ly + 2u][lx + 2u]);
    } else {
      fg_load3x3(cur_l1, int2(gid), int(p.w1), int(p.h1), r0, r1, r2);
    }
    const float cur_y = float(r1.y);
    const float prev_y0 = float(prev_l1.read(gid).x);
    const float dc0 = fabs(cur_y - prev_y0);
    const half rmax = max(max(r0.x, max(r0.y, r0.z)), max(max(r1.x, max(r1.y, r1.z)), max(r2.x, max(r2.y, r2.z))));
    const half rmin = min(min(r0.x, min(r0.y, r0.z)), min(min(r1.x, min(r1.y, r1.z)), min(r2.x, min(r2.y, r2.z))));
    const float contrast = float(rmax - rmin);
    if (dc0 <= 0.006f && contrast >= 0.18f) {
      mv = float2(0.0f);
    }

    const float2 inv_sz = float2(1.0f / float(p.w1), 1.0f / float(p.h1));
    const float err0 = fg_sad3x3_sample(r0, r1, r2, prev_l1, samp, float2(gid), inv_sz);
    const float err = (mv.x == 0.0f && mv.y == 0.0f)
        ? err0
        : fg_sad3x3_sample(r0, r1, r2, prev_l1, samp, float2(gid) + mv, inv_sz);
    if (err0 + 0.002f < err) {
      mv = float2(0.0f);
    }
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
  if (nsg <= 8u) {
    if (sl == 0u) {
      sh[sg][0] = s_sad;
      sh[sg][1] = s_hi;
      sh[sg][2] = s_tot;
      sh[sg][3] = s_nz;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
    if (li == 0u) {
      uint t_sad = 0u, t_hi = 0u, t_tot = 0u, t_nz = 0u;
      for (uint g = 0u; g < nsg; g++) {
        t_sad += sh[g][0];
        t_hi  += sh[g][1];
        t_tot += sh[g][2];
        t_nz  += sh[g][3];
      }
      if (t_tot > 0u) {
        atomic_fetch_add_explicit(&stat->sum_sad, t_sad, memory_order_relaxed);
        atomic_fetch_add_explicit(&stat->hi_cnt, t_hi, memory_order_relaxed);
        atomic_fetch_add_explicit(&stat->total_cnt, t_tot, memory_order_relaxed);
        if (t_nz > 0u) atomic_fetch_add_explicit(&stat->nz_cnt, t_nz, memory_order_relaxed);
      }
    }
  } else if (sl == 0u && s_tot > 0u) {
    atomic_fetch_add_explicit(&stat->sum_sad, s_sad, memory_order_relaxed);
    atomic_fetch_add_explicit(&stat->hi_cnt, s_hi, memory_order_relaxed);
    atomic_fetch_add_explicit(&stat->total_cnt, s_tot, memory_order_relaxed);
    if (s_nz > 0u) atomic_fetch_add_explicit(&stat->nz_cnt, s_nz, memory_order_relaxed);
  }
}

struct FgDepDsVOut {
  float4 pos [[position]];
  float2 uv;
};

struct FgDepDsParams {
  float4 rect;   // (u0, v0, du, dv)
  float4 edge;   // (umin, vmin, umax, vmax)
  uint rev;      // 1 = reversed depth (foreground = max), 0 = forward depth (foreground = min)
  uint pad0, pad1, pad2;
};

vertex FgDepDsVOut fg_ds_dep_vs(uint vid [[vertex_id]]) {
  float2 uv = float2((vid << 1u) & 2u, vid & 2u);
  FgDepDsVOut o;
  o.pos = float4(uv.x * 2.0f - 1.0f, 1.0f - uv.y * 2.0f, 0.0f, 1.0f);
  o.uv = uv;
  return o;
}

struct FgDepDsOut {
  float depth [[depth(any)]];
};

fragment FgDepDsOut fg_ds_dep_fs(
    FgDepDsVOut in [[stage_in]],
    depth2d<float, access::sample> dep [[texture(0)]],
    constant FgDepDsParams &p [[buffer(0)]]) {
  constexpr sampler s_near(coord::normalized, address::clamp_to_edge, filter::nearest);
  float2 uv = clamp(fma(in.uv, p.rect.zw, p.rect.xy), p.edge.xy, p.edge.zw);
  float2 size = float2(dep.get_width(), dep.get_height());
  float2 step = abs(float2(dfdx(uv.x), dfdy(uv.y))) * size;
  FgDepDsOut o;
  if (step.x <= 1.001f && step.y <= 1.001f) {
    o.depth = dep.sample(s_near, uv);
    return o;
  }
  float4 g = dep.gather(s_near, uv);
  o.depth = (p.rev != 0u) ? max(max(g.x, g.y), max(g.z, g.w))
                          : min(min(g.x, g.y), min(g.z, g.w));
  return o;
}

// ---- OpenFG Static-UI Persistence Mask (MIT) & MetalFG SMFG 1.3 Bidirectional Midpoint Warp (MIT) ----
struct FgSmfgParams {
  uint   w, h;
  float2 inv_full;
  float2 mv_scale;   // motion vector scale from mot texture into full-res pixels
  float  disocc_thr; // luma-diff disocclusion threshold (~0.12f)
  uint   flags;      // bit 0: reset UI persist, bit 1: use UI mask
};

kernel void fg_openfg_ui_mask(
    texture2d<float, access::read> cur [[texture(0)]],
    texture2d<float, access::read> prev [[texture(1)]],
    texture2d<half, access::read> prev_persist [[texture(2)]],
    texture2d<half, access::write> out_persist [[texture(3)]],
    constant FgSmfgParams &p [[buffer(0)]],
    uint2 b [[thread_position_in_grid]]) {
  uint mw = out_persist.get_width(), mh = out_persist.get_height();
  if (b.x >= mw || b.y >= mh) return;
  int2 full = int2(int(p.w), int(p.h));
  int2 origin = int2(b * 8u);
  auto ui_hit = [&](int2 pt) -> bool {
    int2 pc = clamp(pt, int2(0), full - 1);
    int2 px = clamp(pt + int2(1, 0), int2(0), full - 1);
    int2 py = clamp(pt + int2(0, 1), int2(0), full - 1);
    float3 a = cur.read(uint2(pc)).rgb;
    float3 c = prev.read(uint2(pc)).rgb;
    float la = dot(a, float3(0.299f, 0.587f, 0.114f));
    float lax = dot(cur.read(uint2(px)).rgb, float3(0.299f, 0.587f, 0.114f));
    float lay = dot(cur.read(uint2(py)).rgb, float3(0.299f, 0.587f, 0.114f));
    return length(a - c) < 0.045f && max(fabs(la - lax), fabs(la - lay)) > 0.06f;
  };
  int sparse = 0;
  for (int j = 0; j < 8; j += 2) {
    for (int i = 0; i < 8; i += 2) {
      if (ui_hit(origin + int2(i, j))) sparse++;
    }
  }
  float instant = 0.0f;
  if (sparse > 0) {
    int hits = 0;
    for (int j = 0; j < 8; j++) {
      for (int i = 0; i < 8; i++) {
        if (ui_hit(origin + int2(i, j))) hits++;
      }
    }
    instant = (hits >= 4) ? 1.0f : 0.0f;
  }
  float old_p = (p.flags & 1u) != 0u ? 0.0f : float(prev_persist.read(b).x);
  float next_p = saturate(mix(old_p, instant, instant > old_p ? 0.45f : 0.20f));
  out_persist.write(half4(half(next_p), 0.0h, 0.0h, 0.0h), b);
}

static inline float fg_smfg_luma_diff(float3 a, float3 b) {
  float3 d = fabs(a - b);
  return dot(d, float3(0.299f, 0.587f, 0.114f)) * 0.65f + max(d.r, max(d.g, d.b)) * 0.35f;
}

static inline float4 fg_smfg_sample_sharp(texture2d<float, access::sample> tex,
                                          sampler s, float2 uv, float2 texel_sz, float pace) {
  float4 center = tex.sample(s, uv, level(0));
  float sharp_scale = 1.0f - smoothstep(0.006f, 0.016f, pace);
  if (sharp_scale <= 0.02f) return center;
  float3 n0 = tex.sample(s, uv + float2(-texel_sz.x, 0.0f), level(0)).rgb;
  float3 n1 = tex.sample(s, uv + float2( texel_sz.x, 0.0f), level(0)).rgb;
  float3 n2 = tex.sample(s, uv + float2(0.0f, -texel_sz.y), level(0)).rgb;
  float3 n3 = tex.sample(s, uv + float2(0.0f,  texel_sz.y), level(0)).rgb;
  float3 mn = min(center.rgb, min(min(n0, n1), min(n2, n3)));
  float3 mx = max(center.rgb, max(max(n0, n1), max(n2, n3)));
  float3 mean_cross = (n0 + n1 + n2 + n3) * 0.25f;
  float3 sharp = center.rgb + (center.rgb - mean_cross) * (0.35f * sharp_scale);
  return float4(clamp(sharp, max(mn, float3(0.0f)), mx), center.a);
}

static inline float4 fg_smfg_eval(texture2d<float, access::sample> prev_tex,
                                  texture2d<float, access::sample> curr_tex,
                                  texture2d<half, access::sample> mv_tex,
                                  texture2d<half, access::sample> ui_mask,
                                  constant FgSmfgParams &p,
                                  float2 uv) {
  constexpr sampler s_lin(coord::normalized, filter::linear, address::clamp_to_edge);
  float4 curr_c = curr_tex.sample(s_lin, uv, level(0));
  if ((p.flags & 2u) != 0u) {
    float ui = float(ui_mask.sample(s_lin, uv, level(0)).x);
    if (ui > 0.55f) return curr_c;
  }
  float2 mv = -float2(mv_tex.sample(s_lin, uv, level(0)).xy) * p.mv_scale * p.inv_full;
  float t = 0.5f;
  float2 mv_fwd  = -float2(mv_tex.sample(s_lin, clamp(uv + mv * t, float2(0.001f), float2(0.999f)), level(0)).xy) * p.mv_scale * p.inv_full;
  float2 mv_back = -float2(mv_tex.sample(s_lin, clamp(uv - mv * t, float2(0.001f), float2(0.999f)), level(0)).xy) * p.mv_scale * p.inv_full;
  float2 eff_mv = mv;
  if (dot(mv_fwd, mv_fwd) > dot(eff_mv, eff_mv) * 1.15f) eff_mv = mv_fwd;
  if (dot(mv_back, mv_back) > dot(eff_mv, eff_mv) * 1.15f) eff_mv = mv_back;
  if (distance(mv_fwd, mv) < 0.0012f && distance(mv_back, mv) < 0.0012f) {
    eff_mv = 0.5f * mv + 0.25f * (mv_fwd + mv_back);
  }
  float pace = length(eff_mv);
  if (pace < 0.0002f) return curr_c;
  float2 uv_curr = clamp(uv + eff_mv * t, float2(0.001f), float2(0.999f));
  float2 uv_prev = clamp(uv - eff_mv * t, float2(0.001f), float2(0.999f));
  float4 sc = fg_smfg_sample_sharp(curr_tex, s_lin, uv_curr, p.inv_full, pace);
  float4 sp = fg_smfg_sample_sharp(prev_tex, s_lin, uv_prev, p.inv_full, pace);
  float diff = fg_smfg_luma_diff(sc.rgb, sp.rgb);
  float thr = max(p.disocc_thr, 0.04f);
  float conf = smoothstep(thr * 1.35f, thr * 0.35f, diff);
  return mix(sc, sp, 0.5f * conf);
}

kernel void fg_smfg_warp(
    texture2d<float, access::sample> prev_tex [[texture(0)]],
    texture2d<float, access::sample> curr_tex [[texture(1)]],
    texture2d<half, access::sample> mv_tex [[texture(2)]],
    texture2d<half, access::sample> ui_mask [[texture(3)]],
    texture2d<float, access::write> out_tex [[texture(4)]],
    constant FgSmfgParams &p [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]) {
  if (gid.x >= p.w || gid.y >= p.h) return;
  float2 uv = (float2(gid) + 0.5f) * p.inv_full;
  out_tex.write(fg_smfg_eval(prev_tex, curr_tex, mv_tex, ui_mask, p, uv), gid);
}

vertex FgDepDsVOut fg_smfg_vs(uint vid [[vertex_id]]) {
  float2 uv = float2((vid << 1u) & 2u, vid & 2u);
  FgDepDsVOut o;
  o.pos = float4(uv.x * 2.0f - 1.0f, 1.0f - uv.y * 2.0f, 0.0f, 1.0f);
  o.uv = uv;
  return o;
}

fragment float4 fg_smfg_fs(
    FgDepDsVOut in [[stage_in]],
    texture2d<float, access::sample> prev_tex [[texture(0)]],
    texture2d<float, access::sample> curr_tex [[texture(1)]],
    texture2d<half, access::sample> mv_tex [[texture(2)]],
    texture2d<half, access::sample> ui_mask [[texture(3)]],
    constant FgSmfgParams &p [[buffer(0)]]) {
  return fg_smfg_eval(prev_tex, curr_tex, mv_tex, ui_mask, p, in.uv);
}
