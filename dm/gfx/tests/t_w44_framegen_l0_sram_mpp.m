// Wave 44 Track W44-1: FrameGen L0 Cooperative TG-SRAM Solve, Zero-Duplicate-Work MPP Epilogue,
// 2x2 Register-Cached Uniform-Fast-Out M0 Upsample, and First-Frame / Post-Cut Pyramid History Pre-Warm.
// Verified under MTL_DEBUG_LAYER=1 (DM_NVN_ENC_THREAD=0 and 1):
//   0. Init check: fg_me_init() & fg_mpp_init() succeed; offline pre-W44 reference kernels compile cleanly.
//   1. fg_me_solve_l0 cooperative TG-SRAM parity vs pre-W44 L0 kernel (PSNR >= 49 dB, 0 NaNs):
//      - (1a) Coherent sub-pixel pan + image borders
//      - (1b) Moving foreground object + depth discontinuity edge
//      - (1c) >14 px large-motion outlier + static HUD over panning background
//      - (1d) Hard scene cut & stationary frame bypass
//   2. fg_mpp_flow_l1 parity vs pre-W44 baseline (64x40 bit-exact max_abs_diff < 1e-3; 240x135 OOB-row parity) + static-HUD early-out check.
//   3. fg_me_upsample_m0 parity vs scalar reference (max_abs_diff < 1e-3, 0 NaNs):
//      - (3a) 1080p 2x2 register-cached fast path (uniform-quad fast-out + depth-discontinuity edges + zero-motion HUD)
//      - (3b) Arbitrary non-aligned crop (cw=1373, ch=779, dox=17, doy=13)
//      - (3c) Small DRS non-4:1 ratio fallback path
//      - (3d) Odd dimensions (1281x721) boundary check
//   4. First-frame / post-cut fg_me_pyramid history pre-warm E2E:
//      - (4a) Full-frame FG_NO_HISTORY pre-warm -> G(1) runs host ME immediately (g_fg_me_runs increments on G(1))
//      - (4b) Post-cut + partial-crop FG_NO_HISTORY pre-warm -> G(1) runs host ME immediately + clean fg_trim(3)
//   5. Apple M4 Max 1080p GPU microbenchmarks (32-iter median before vs after):
//      - fg_me_solve_l0, fg_mpp_flow_l1 (dense & mixed), fg_me_upsample_m0 (realistic & dense-edge)
#include "../nvn/nvn_mtl.m"
#include "../nvn/nvn_fstep.h"
#include "t_mtl4.h"

int test_focus = 1, test_fullscreen, test_variable_refresh, test_game_fps = 60, test_screen_hz = 120, test_match_fps;
uint64_t test_focus_since;

static uint8_t g_fps_page[4096] __attribute__((aligned(4096)));
uint8_t *dm_fps_state = g_fps_page;   // strong override of hle_nvn.c weak dm_fps_state

static _Atomic int test_thermal, test_low_power;
int dm_thermal_now(void) { return atomic_load(&test_thermal); }
int dm_low_power_now(void) { return atomic_load(&test_low_power); }

@interface FakeLinkUpdateW44 : NSObject
@property id<CAMetalDrawable> drawable;
@property CFTimeInterval targetPresentationTimestamp;
@property CFTimeInterval targetTimestamp;
@end
@implementation FakeLinkUpdateW44
@end

static CAMetalLayer *g_test_layer;
void *front_metal_layer(void) { return (__bridge void *)g_test_layer; }
module_t *module_of(const void *p) { (void)p; return NULL; }
module_t *g_mod; int g_nmod;
void svc_thread_dump(void) {}
uint64_t now_ns(void) { return bp_now(); }

static int checks, failed;
#define CHECK(c, label) do { checks++; if (!(c)) { failed++; fprintf(stderr, "FAIL: %s\n", label); } else printf("ok: %s\n", label); } while (0)

enum { OW = 934, OH = 538, DRS_W = 622, DRS_H = 358, SQ = 64 };

// Verbatim pre-W44 baseline kernels (HEAD 0859f94e) for exact parity verification & before/after GPU timing.
static const char k_w44_ref_msl[] =
"#include <metal_stdlib>\n"
"#include <MetalPerformancePrimitives/MetalPerformancePrimitives.h>\n"
"#if __METAL_VERSION__ >= 400 && __has_include(<MetalPerformancePrimitives/MPPTensorOpsConvolution2d.h>)\n"
"#include <MetalPerformancePrimitives/MPPTensorOpsConvolution2d.h>\n"
"#endif\n"
"using namespace metal;\n"
"struct FgMeParams {\n"
"  uint w0, h0, iw, ih, cw, ch, dox, doy, dep_w, dep_h, rev, has_prev_m2;\n"
"  uint ml_in_stride, ml_out_stride, w1, h1;\n"
"};\n"
"struct FgMeStatRo {\n"
"  uint sum_sad, hi_cnt, total_cnt, cut, nz_cnt, pad0, pad1, pad2;\n"
"};\n"
"struct FgMeIndirectArgs {\n"
"  uint vertexCount; atomic_uint instanceCount; uint vertexStart; uint baseInstance;\n"
"};\n"
"static inline bool fg_stat_is_cut(uint tot, uint sum, uint hi) {\n"
"  if (tot == 0u) return false;\n"
"  float inv_tot = 1.0f / float(tot);\n"
"  return float(sum) * (inv_tot * (1.0f / 256.0f)) > 0.18f && float(hi) * inv_tot > 0.55f;\n"
"}\n"
"static inline bool fg_stat_is_still(uint tot, uint sum, uint hi, uint nz) {\n"
"  return tot > 0u && hi == 0u && nz == 0u && (float(sum) <= float(tot) * (0.003f * 256.0f));\n"
"}\n"
"template <access A>\n"
"static inline void fg_load3x3(texture2d<half, A> tex, int2 p, int w, int h,\n"
"                              thread half3 &r0, thread half3 &r1, thread half3 &r2) {\n"
"  uint x0 = uint(clamp(p.x - 1, 0, w - 1)), x1 = uint(clamp(p.x, 0, w - 1)), x2 = uint(clamp(p.x + 1, 0, w - 1));\n"
"  uint y0 = uint(clamp(p.y - 1, 0, h - 1)), y1 = uint(clamp(p.y, 0, h - 1)), y2 = uint(clamp(p.y + 1, 0, h - 1));\n"
"  r0 = half3(tex.read(uint2(x0, y0)).x, tex.read(uint2(x1, y0)).x, tex.read(uint2(x2, y0)).x);\n"
"  r1 = half3(tex.read(uint2(x0, y1)).x, tex.read(uint2(x1, y1)).x, tex.read(uint2(x2, y1)).x);\n"
"  r2 = half3(tex.read(uint2(x0, y2)).x, tex.read(uint2(x1, y2)).x, tex.read(uint2(x2, y2)).x);\n"
"}\n"
"static inline void fg_cut_tap(texture2d<half, access::read> m1, int qx, int qy,\n"
"                              thread float &best_mag, thread float2 &bg_v) {\n"
"  float2 mv = float2(m1.read(uint2(uint(qx), uint(qy))).xy);\n"
"  float mag = fabs(mv.x) + fabs(mv.y);\n"
"  if (mag > best_mag) { best_mag = mag; bg_v = mv; }\n"
"}\n"
"static inline half fg_sad3x3_sample_sum(half3 r0, half3 r1, half3 r2,\n"
"                                        texture2d<half, access::sample> prev, sampler samp,\n"
"                                        float2 p, float2 inv_sz) {\n"
"  float2 uv00 = clamp((p + float2(-1.0f, -1.0f) + 0.5f) * inv_sz, float2(0.0f), float2(1.0f));\n"
"  float2 uv10 = clamp((p + float2( 0.0f, -1.0f) + 0.5f) * inv_sz, float2(0.0f), float2(1.0f));\n"
"  float2 uv20 = clamp((p + float2( 1.0f, -1.0f) + 0.5f) * inv_sz, float2(0.0f), float2(1.0f));\n"
"  float2 uv01 = clamp((p + float2(-1.0f,  0.0f) + 0.5f) * inv_sz, float2(0.0f), float2(1.0f));\n"
"  float2 uv11 = clamp((p + float2( 0.0f,  0.0f) + 0.5f) * inv_sz, float2(0.0f), float2(1.0f));\n"
"  float2 uv21 = clamp((p + float2( 1.0f,  0.0f) + 0.5f) * inv_sz, float2(0.0f), float2(1.0f));\n"
"  float2 uv02 = clamp((p + float2(-1.0f,  1.0f) + 0.5f) * inv_sz, float2(0.0f), float2(1.0f));\n"
"  float2 uv12 = clamp((p + float2( 0.0f,  1.0f) + 0.5f) * inv_sz, float2(0.0f), float2(1.0f));\n"
"  float2 uv22 = clamp((p + float2( 1.0f,  1.0f) + 0.5f) * inv_sz, float2(0.0f), float2(1.0f));\n"
"  half3 p0 = half3(prev.sample(samp, uv00, level(0)).x, prev.sample(samp, uv10, level(0)).x, prev.sample(samp, uv20, level(0)).x);\n"
"  half3 p1 = half3(prev.sample(samp, uv01, level(0)).x, prev.sample(samp, uv11, level(0)).x, prev.sample(samp, uv21, level(0)).x);\n"
"  half3 p2 = half3(prev.sample(samp, uv02, level(0)).x, prev.sample(samp, uv12, level(0)).x, prev.sample(samp, uv22, level(0)).x);\n"
"  half3 d = abs(r0 - p0) + abs(r1 - p1) + abs(r2 - p2);\n"
"  return d.x + d.y + d.z;\n"
"}\n"
"static inline float fg_sad3x3_sample(half3 r0, half3 r1, half3 r2,\n"
"                                     texture2d<half, access::sample> prev, sampler samp,\n"
"                                     float2 p, float2 inv_sz) {\n"
"  return float(fg_sad3x3_sample_sum(r0, r1, r2, prev, samp, p, inv_sz)) * (1.0f / 9.0f);\n"
"}\n"
"kernel void fg_me_solve_l0_ref(\n"
"    texture2d<half, access::read> cur_l0 [[texture(0)]],\n"
"    texture2d<half, access::sample> prev_l0 [[texture(1)]],\n"
"    texture2d<half, access::read> m1 [[texture(2)]],\n"
"    texture2d<half, access::write> m0_out [[texture(3)]],\n"
"    texture2d<half, access::write> cut_l0 [[texture(4)]],\n"
"    depth2d<float, access::read> dep [[texture(5)]],\n"
"    sampler samp [[sampler(0)]],\n"
"    constant FgMeParams &p [[buffer(0)]],\n"
"    device const FgMeStatRo *stat [[buffer(1)]],\n"
"    device FgMeIndirectArgs *indirect [[buffer(2)]],\n"
"    device ushort2 *tiles [[buffer(3)]],\n"
"    uint2 gid [[thread_position_in_grid]],\n"
"    uint2 tg [[threadgroup_position_in_grid]],\n"
"    uint2 tid [[thread_position_in_threadgroup]],\n"
"    uint li [[thread_index_in_threadgroup]],\n"
"    uint si [[simdgroup_index_in_threadgroup]],\n"
"    uint sl [[thread_index_in_simdgroup]],\n"
"    uint nsg [[simdgroups_per_threadgroup]]) {\n"
"  uint w0 = cur_l0.get_width(), h0 = cur_l0.get_height();\n"
"  if (w0 == 0u || h0 == 0u) return;\n"
"  threadgroup half tg_cur0[10][10];\n"
"  threadgroup uint tg_any[8];\n"
"  bool is_cut = fg_stat_is_cut(stat->total_cnt, stat->sum_sad, stat->hi_cnt);\n"
"  bool is_still = fg_stat_is_still(stat->total_cnt, stat->sum_sad, stat->hi_cnt, stat->nz_cnt);\n"
"  uint st_flags = (is_cut ? 1u : 0u) | (is_still ? 2u : 0u);\n"
"  bool in_bounds = (gid.x < w0 && gid.y < h0);\n"
"  half alpha_h = 0.0h;\n"
"  if ((st_flags & 3u) != 0u) {\n"
"    if (in_bounds) { m0_out.write(half4(0.0h), gid); cut_l0.write(half4(1.0h, 0.0h, 0.0h, 0.0h), gid); alpha_h = 1.0h; }\n"
"  } else {\n"
"    int iw0 = int(w0), ih0 = int(h0);\n"
"    int bx = int(tg.x * 8u) - 1, by = int(tg.y * 8u) - 1;\n"
"    for (uint idx = li; idx < 100u; idx += 64u) {\n"
"      uint ty = idx / 10u, tx = idx - ty * 10u;\n"
"      tg_cur0[ty][tx] = cur_l0.read(uint2(uint(clamp(bx + int(tx), 0, iw0 - 1)), uint(clamp(by + int(ty), 0, ih0 - 1)))).x;\n"
"    }\n"
"    threadgroup_barrier(mem_flags::mem_threadgroup);\n"
"    if (in_bounds) {\n"
"      int w1 = int(m1.get_width()), h1 = int(m1.get_height());\n"
"      int2 c0 = int2(gid);\n"
"      float u = (float(gid.x) + 0.5f) / float(w0), v = (float(gid.y) + 0.5f) / float(h0);\n"
"      int2 c1 = int2(clamp(int(u * float(w1)), 0, w1 - 1), clamp(int(v * float(h1)), 0, h1 - 1));\n"
"      int dep_wm1 = int(p.dep_w) - 1, dep_hm1 = int(p.dep_h) - 1;\n"
"      float sx_d = float(p.cw) / float(w0), sy_d = float(p.ch) / float(h0);\n"
"      int dx_c0 = clamp(int(p.dox) + int((float(c0.x) + 0.5f) * sx_d), 0, dep_wm1);\n"
"      int dy_c0 = clamp(int(p.doy) + int((float(c0.y) + 0.5f) * sy_d), 0, dep_hm1);\n"
"      float d_c0 = dep.read(uint2(uint(dx_c0), uint(dy_c0)));\n"
"      float d_xm = dep.read(uint2(uint(clamp(int(p.dox) + int((float(max(0, c0.x - 1)) + 0.5f) * sx_d), 0, dep_wm1)), uint(dy_c0)));\n"
"      float d_xp = dep.read(uint2(uint(clamp(int(p.dox) + int((float(min(iw0 - 1, c0.x + 1)) + 0.5f) * sx_d), 0, dep_wm1)), uint(dy_c0)));\n"
"      float d_ym = dep.read(uint2(uint(dx_c0), uint(clamp(int(p.doy) + int((float(max(0, c0.y - 1)) + 0.5f) * sy_d), 0, dep_hm1))));\n"
"      float d_yp = dep.read(uint2(uint(dx_c0), uint(clamp(int(p.doy) + int((float(min(ih0 - 1, c0.y + 1)) + 0.5f) * sy_d), 0, dep_hm1))));\n"
"      bool depth_edge = max(max(fabs(d_c0 - d_xm), fabs(d_c0 - d_xp)), max(fabs(d_c0 - d_ym), fabs(d_c0 - d_yp))) > 0.025f;\n"
"      float sx1_d = float(p.cw) / float(w1), sy1_d = float(p.ch) / float(h1);\n"
"      float2 cand0 = float2(m1.read(uint2(c1)).xy);\n"
"      float best_mag = fabs(cand0.x) + fabs(cand0.y); float2 bg_v = cand0; float2 nb_v[4]; int n_nb = 0;\n"
"      if (c1.x > 0) {\n"
"        float2 v1 = float2(m1.read(uint2(uint(c1.x - 1), uint(c1.y))).xy); float mag = fabs(v1.x) + fabs(v1.y);\n"
"        if (mag > best_mag) { best_mag = mag; bg_v = v1; }\n"
"        float d1 = dep.read(uint2(uint(clamp(int(p.dox) + int((float(c1.x - 1) + 0.5f) * sx1_d), 0, dep_wm1)), uint(clamp(int(p.doy) + int((float(c1.y) + 0.5f) * sy1_d), 0, dep_hm1))));\n"
"        if (fabs(d_c0 - d1) <= 0.025f && (v1.x != 0.0f || v1.y != 0.0f) && (v1.x != cand0.x || v1.y != cand0.y)) nb_v[n_nb++] = v1;\n"
"      }\n"
"      if (c1.x + 1 < w1) {\n"
"        float2 v1 = float2(m1.read(uint2(uint(c1.x + 1), uint(c1.y))).xy); float mag = fabs(v1.x) + fabs(v1.y);\n"
"        if (mag > best_mag) { best_mag = mag; bg_v = v1; }\n"
"        float d1 = dep.read(uint2(uint(clamp(int(p.dox) + int((float(c1.x + 1) + 0.5f) * sx1_d), 0, dep_wm1)), uint(clamp(int(p.doy) + int((float(c1.y) + 0.5f) * sy1_d), 0, dep_hm1))));\n"
"        if (fabs(d_c0 - d1) <= 0.025f && (v1.x != 0.0f || v1.y != 0.0f) && (v1.x != cand0.x || v1.y != cand0.y)) nb_v[n_nb++] = v1;\n"
"      }\n"
"      if (c1.y > 0) {\n"
"        float2 v1 = float2(m1.read(uint2(uint(c1.x), uint(c1.y - 1))).xy); float mag = fabs(v1.x) + fabs(v1.y);\n"
"        if (mag > best_mag) { best_mag = mag; bg_v = v1; }\n"
"        float d1 = dep.read(uint2(uint(clamp(int(p.dox) + int((float(c1.x) + 0.5f) * sx1_d), 0, dep_wm1)), uint(clamp(int(p.doy) + int((float(c1.y - 1) + 0.5f) * sy1_d), 0, dep_hm1))));\n"
"        if (fabs(d_c0 - d1) <= 0.025f && (v1.x != 0.0f || v1.y != 0.0f) && (v1.x != cand0.x || v1.y != cand0.y)) nb_v[n_nb++] = v1;\n"
"      }\n"
"      if (c1.y + 1 < h1) {\n"
"        float2 v1 = float2(m1.read(uint2(uint(c1.x), uint(c1.y + 1))).xy); float mag = fabs(v1.x) + fabs(v1.y);\n"
"        if (mag > best_mag) { best_mag = mag; bg_v = v1; }\n"
"        float d1 = dep.read(uint2(uint(clamp(int(p.dox) + int((float(c1.x) + 0.5f) * sx1_d), 0, dep_wm1)), uint(clamp(int(p.doy) + int((float(c1.y + 1) + 0.5f) * sy1_d), 0, dep_hm1))));\n"
"        if (fabs(d_c0 - d1) <= 0.025f && (v1.x != 0.0f || v1.y != 0.0f) && (v1.x != cand0.x || v1.y != cand0.y)) nb_v[n_nb++] = v1;\n"
"      }\n"
"      half3 r0 = half3(tg_cur0[tid.y][tid.x], tg_cur0[tid.y][tid.x + 1u], tg_cur0[tid.y][tid.x + 2u]);\n"
"      half3 r1 = half3(tg_cur0[tid.y + 1u][tid.x], tg_cur0[tid.y + 1u][tid.x + 1u], tg_cur0[tid.y + 1u][tid.x + 2u]);\n"
"      half3 r2 = half3(tg_cur0[tid.y + 2u][tid.x], tg_cur0[tid.y + 2u][tid.x + 1u], tg_cur0[tid.y + 2u][tid.x + 2u]);\n"
"      half3 p0, p1, p2; fg_load3x3(prev_l0, c0, iw0, ih0, p0, p1, p2);\n"
"      half3 a0 = abs(r0 - p0), a1 = abs(r1 - p1), a2 = abs(r2 - p2);\n"
"      half3 d0_sum = a0 + a1 + a2;\n"
"      float raw_zero = float(d0_sum.x + d0_sum.y + d0_sum.z) * (1.0f / 9.0f);\n"
"      float dc0 = float(a1.y);\n"
"      float best_raw = depth_edge ? dc0 : raw_zero, best_cost = best_raw;\n"
"      float2 best_v = float2(0.0f);\n"
"      half rmax = max(max(r0.x, max(r0.y, r0.z)), max(max(r1.x, max(r1.y, r1.z)), max(r2.x, max(r2.y, r2.z))));\n"
"      half rmin = min(min(r0.x, min(r0.y, r0.z)), min(min(r1.x, min(r1.y, r1.z)), min(r2.x, min(r2.y, r2.z))));\n"
"      float contrast = float(rmax - rmin); const half thr = half(0.008f);\n"
"      uint static_cnt = uint(a0.x <= thr) + uint(a0.y <= thr) + uint(a0.z <= thr) + uint(a1.x <= thr) + uint(a1.y <= thr) + uint(a1.z <= thr) + uint(a2.x <= thr) + uint(a2.y <= thr) + uint(a2.z <= thr);\n"
"      float2 s10 = float2(float(iw0) / float(w1), float(ih0) / float(h1));\n"
"      float2 inv_l0 = float2(1.0f / float(iw0), 1.0f / float(ih0));\n"
"      float2 fc0 = float2(float(c0.x), float(c0.y));\n"
"      bool has_c0 = (cand0.x != 0.0f || cand0.y != 0.0f);\n"
"      if (has_c0) {\n"
"        float m_pen0 = 0.001f * (fabs(cand0.x) + fabs(cand0.y));\n"
"        if (m_pen0 < best_cost) {\n"
"          float2 p_c = fc0 + cand0 * s10;\n"
"          float raw = depth_edge ? fabs(float(r1.y) - float(prev_l0.sample(samp, clamp((p_c + 0.5f) * inv_l0, float2(0.0f), float2(1.0f)), level(0)).x))\n"
"                                 : fg_sad3x3_sample(r0, r1, r2, prev_l0, samp, p_c, inv_l0);\n"
"          float cost = raw + m_pen0; if (cost < best_cost) { best_cost = cost; best_raw = raw; best_v = cand0; }\n"
"        }\n"
"      }\n"
"      for (int i = 0; i < n_nb; i++) {\n"
"        float2 cand = nb_v[i]; float m_pen = 0.001f * (fabs(cand.x) + fabs(cand.y));\n"
"        if (m_pen >= best_cost) continue;\n"
"        float2 p_c = fc0 + cand * s10;\n"
"        float raw = depth_edge ? fabs(float(r1.y) - float(prev_l0.sample(samp, clamp((p_c + 0.5f) * inv_l0, float2(0.0f), float2(1.0f)), level(0)).x))\n"
"                               : fg_sad3x3_sample(r0, r1, r2, prev_l0, samp, p_c, inv_l0);\n"
"        float cost = raw + m_pen; if (cost < best_cost) { best_cost = cost; best_raw = raw; best_v = cand; }\n"
"      }\n"
"      if ((best_v.x != 0.0f || best_v.y != 0.0f) && dc0 <= 0.006f && contrast >= 0.18f && static_cnt >= 4u) {\n"
"        int2 d_best = int2(round(best_v * s10)); int2 sp = clamp(c0 + d_best, int2(0), int2(iw0 - 1, ih0 - 1));\n"
"        half p_sp = (sp.x == c0.x && sp.y == c0.y) ? p1.y : prev_l0.read(uint2(sp)).x;\n"
"        if (fabs(float(r1.y - p_sp)) > dc0 + 0.04f) { best_v = float2(0.0f); best_raw = raw_zero; }\n"
"      }\n"
"      float sx = float(p.cw) / float(w1), sy = float(p.ch) / float(h1);\n"
"      float vx = clamp(best_v.x * sx, -float(p.cw) * 0.25f, float(p.cw) * 0.25f);\n"
"      float vy = clamp(best_v.y * sy, -float(p.ch) * 0.25f, float(p.ch) * 0.25f);\n"
"      m0_out.write(half4(half(vx), half(vy), 0.0h, 0.0h), gid);\n"
"      float alpha = 0.0f;\n"
"      if (dc0 < 0.010f && contrast >= 0.18f && static_cnt >= 3u) {\n"
"        int xm1 = max(0, c1.x - 1), xp1 = min(w1 - 1, c1.x + 1), ym1 = max(0, c1.y - 1), yp1 = min(h1 - 1, c1.y + 1);\n"
"        int xm3 = max(0, c1.x - 3), xp3 = min(w1 - 1, c1.x + 3), ym3 = max(0, c1.y - 3), yp3 = min(h1 - 1, c1.y + 3);\n"
"        if (xm3 != xm1) fg_cut_tap(m1, xm3, c1.y, best_mag, bg_v); if (xp3 != xp1) fg_cut_tap(m1, xp3, c1.y, best_mag, bg_v);\n"
"        if (ym3 != ym1) fg_cut_tap(m1, c1.x, ym3, best_mag, bg_v); if (yp3 != yp1) fg_cut_tap(m1, c1.x, yp3, best_mag, bg_v);\n"
"        float mot_px = fabs(bg_v.x) * sx + fabs(bg_v.y) * sy;\n"
"        if (best_mag >= 0.75f || mot_px > 2.25f) {\n"
"          int2 d_bg = int2(round(bg_v * s10)); int2 sp = clamp(c0 + d_bg, int2(0), int2(iw0 - 1, ih0 - 1));\n"
"          if (sp.x != c0.x || sp.y != c0.y) {\n"
"            float dc_shift = fabs(float(r1.y - prev_l0.read(uint2(sp)).x));\n"
"            if (dc_shift > dc0 + 0.04f) { float w_hud = (dc0 <= 0.006f) ? 1.0f : clamp((0.010f - dc0) * (1.0f / 0.004f), 0.0f, 1.0f); alpha = max(alpha, w_hud); }\n"
"          }\n"
"        }\n"
"      }\n"
"      float err_c = best_raw;\n"
"      if (err_c > 0.085f && err_c > dc0 + 0.030f) alpha = max(alpha, clamp((err_c - 0.085f) * (1.0f / 0.10f), 0.0f, 1.0f));\n"
"      alpha_h = half(saturate(alpha));\n"
"      cut_l0.write(half4(alpha_h, 0.0h, 0.0h, 0.0h), gid);\n"
"    }\n"
"  }\n"
"  bool active_px = in_bounds && (alpha_h > half(0.5f / 255.0f));\n"
"  bool sg_any = simd_any(active_px);\n"
"  if (sl == 0u && si < 8u) tg_any[si] = sg_any ? 1u : 0u;\n"
"  threadgroup_barrier(mem_flags::mem_threadgroup);\n"
"  if (li == 0u) {\n"
"    uint any_tile = tg_any[0]; for (uint s = 1u; s < nsg && s < 8u; s++) any_tile |= tg_any[s];\n"
"    if (any_tile != 0u) { uint slot = atomic_fetch_add_explicit(&indirect->instanceCount, 1u, memory_order_relaxed); tiles[slot] = ushort2(tg.x, tg.y); }\n"
"  }\n"
"}\n"
"kernel void fg_me_upsample_m0_ref(\n"
"    texture2d<half, access::read> m0 [[texture(0)]],\n"
"    depth2d<float, access::read> dep [[texture(1)]],\n"
"    texture2d<half, access::write> mot [[texture(2)]],\n"
"    constant FgMeParams &p [[buffer(0)]],\n"
"    device const FgMeStatRo *stat [[buffer(1)]],\n"
"    uint2 gid [[thread_position_in_grid]]) {\n"
"  if (gid.x >= p.iw || gid.y >= p.ih) return;\n"
"  bool is_cut = fg_stat_is_cut(stat->total_cnt, stat->sum_sad, stat->hi_cnt);\n"
"  bool is_still = fg_stat_is_still(stat->total_cnt, stat->sum_sad, stat->hi_cnt, stat->nz_cnt);\n"
"  if (is_cut || is_still || gid.x >= p.cw || gid.y >= p.ch) { mot.write(half4(0.0h), gid); return; }\n"
"  int w0 = int(p.w0), h0 = int(p.h0);\n"
"  float fx = ((float(gid.x) + 0.5f) / float(p.cw)) * float(w0) - 0.5f;\n"
"  float fy = ((float(gid.y) + 0.5f) / float(p.ch)) * float(h0) - 0.5f;\n"
"  int x0 = int(floor(fx)), y0 = int(floor(fy));\n"
"  float tx = fx - float(x0), ty = fy - float(y0);\n"
"  int ix0 = clamp(x0, 0, w0 - 1), ix1 = clamp(x0 + 1, 0, w0 - 1);\n"
"  int iy0 = clamp(y0, 0, h0 - 1), iy1 = clamp(y0 + 1, 0, h0 - 1);\n"
"  half2 h00 = m0.read(uint2(uint(ix0), uint(iy0))).xy, h10 = m0.read(uint2(uint(ix1), uint(iy0))).xy;\n"
"  half2 h01 = m0.read(uint2(uint(ix0), uint(iy1))).xy, h11 = m0.read(uint2(uint(ix1), uint(iy1))).xy;\n"
"  if (all(h00 == h10) && all(h00 == h01) && all(h00 == h11)) { mot.write(half4(h00.x, h00.y, 0.0h, 0.0h), gid); return; }\n"
"  int dep_wm1 = int(p.dep_w) - 1, dep_hm1 = int(p.dep_h) - 1;\n"
"  float d_center = dep.read(uint2(uint(clamp(int(p.dox + gid.x), 0, dep_wm1)), uint(clamp(int(p.doy + gid.y), 0, dep_hm1))));\n"
"  float sx_d = float(p.cw) / float(w0), sy_d = float(p.ch) / float(h0);\n"
"  int dx0 = clamp(int(p.dox) + int((float(ix0) + 0.5f) * sx_d), 0, dep_wm1), dx1 = clamp(int(p.dox) + int((float(ix1) + 0.5f) * sx_d), 0, dep_wm1);\n"
"  int dy0 = clamp(int(p.doy) + int((float(iy0) + 0.5f) * sy_d), 0, dep_hm1), dy1 = clamp(int(p.doy) + int((float(iy1) + 0.5f) * sy_d), 0, dep_hm1);\n"
"  float dz00 = fabs(d_center - dep.read(uint2(uint(dx0), uint(dy0)))), dz10 = fabs(d_center - dep.read(uint2(uint(dx1), uint(dy0))));\n"
"  float dz01 = fabs(d_center - dep.read(uint2(uint(dx0), uint(dy1)))), dz11 = fabs(d_center - dep.read(uint2(uint(dx1), uint(dy1))));\n"
"  float2 mv00 = float2(h00), mv10 = float2(h10), mv01 = float2(h01), mv11 = float2(h11);\n"
"  float dz_near = (tx < 0.5f) ? ((ty < 0.5f) ? dz00 : dz01) : ((ty < 0.5f) ? dz10 : dz11);\n"
"  float2 mv_near = (tx < 0.5f) ? ((ty < 0.5f) ? mv00 : mv01) : ((ty < 0.5f) ? mv10 : mv11);\n"
"  if (dz_near <= 0.015f && fabs(mv_near.x) + fabs(mv_near.y) < 1e-3f) { mot.write(half4(0.0h), gid); return; }\n"
"  const float inv_z2 = 1.0f / (0.006f * 0.006f);\n"
"  float w00 = (1.0f - tx) * (1.0f - ty) / (1.0f + dz00 * dz00 * inv_z2);\n"
"  float w10 = tx * (1.0f - ty) / (1.0f + dz10 * dz10 * inv_z2);\n"
"  float w01 = (1.0f - tx) * ty / (1.0f + dz01 * dz01 * inv_z2);\n"
"  float w11 = tx * ty / (1.0f + dz11 * dz11 * inv_z2);\n"
"  float wsum = w00 + w10 + w01 + w11; float2 out_v;\n"
"  if (wsum > 1e-6f) out_v = (mv00 * w00 + mv10 * w10 + mv01 * w01 + mv11 * w11) / wsum;\n"
"  else { float dmin = dz00; out_v = mv00; if (dz10 < dmin) { dmin = dz10; out_v = mv10; } if (dz01 < dmin) { dmin = dz01; out_v = mv01; } if (dz11 < dmin) out_v = mv11; }\n"
"  mot.write(half4(half(out_v.x), half(out_v.y), 0.0h, 0.0h), gid);\n"
"}\n"
"#if __METAL_VERSION__ >= 400 && __has_include(<MetalPerformancePrimitives/MPPTensorOpsConvolution2d.h>)\n"
"kernel void fg_mpp_flow_l1_ref(\n"
"    texture2d<half, access::read> cur_l1 [[texture(0)]],\n"
"    texture2d<half, access::sample> prev_l1 [[texture(1)]],\n"
"    texture2d<half, access::read> m1_in [[texture(2)]],\n"
"    texture2d<half, access::write> m1_out [[texture(3)]],\n"
"    sampler samp [[sampler(0)]],\n"
"    device half *w_buf [[buffer(0)]],\n"
"    constant FgMeParams &p [[buffer(1)]],\n"
"    device const FgMeStatRo *stat [[buffer(2)]],\n"
"    uint2 tg [[threadgroup_position_in_grid]],\n"
"    uint li [[thread_index_in_threadgroup]],\n"
"    uint si [[simdgroup_index_in_threadgroup]],\n"
"    uint sl [[thread_index_in_simdgroup]],\n"
"    uint nsg [[simdgroups_per_threadgroup]]) {\n"
"  int iw1 = int(p.w1), ih1 = int(p.h1), tx0 = int(tg.x) * 8, ty0 = int(tg.y) * 8;\n"
"  if (fg_stat_is_cut(stat->total_cnt, stat->sum_sad, stat->hi_cnt) ||\n"
"      fg_stat_is_still(stat->total_cnt, stat->sum_sad, stat->hi_cnt, stat->nz_cnt)) {\n"
"    if (li < 64u) { int gx = tx0 + int(li & 7u), gy = ty0 + int(li >> 3u); if (gx < iw1 && gy < ih1) m1_out.write(half4(0.0h), uint2(uint(gx), uint(gy))); }\n"
"    return;\n"
"  }\n"
"  threadgroup half tg_luma[16][16], in_tg[15 * 16 * 6], h1_tg[12 * 16 * 16], h2_tg[8 * 8 * 16];\n"
"  threadgroup uint tg_dyn[8]; threadgroup float tg_err[64];\n"
"  for (uint idx = li; idx < 256u; idx += 128u) {\n"
"    uint ly = idx >> 4u, lx = idx & 15u;\n"
"    tg_luma[ly][lx] = cur_l1.read(uint2(uint(clamp(tx0 - 4 + int(lx), 0, iw1 - 1)), uint(clamp(ty0 - 4 + int(ly), 0, ih1 - 1)))).x;\n"
"  }\n"
"  if (li < 8u) tg_dyn[li] = 0u;\n"
"  threadgroup_barrier(mem_flags::mem_threadgroup);\n"
"  uint p_id = li & 63u, tile_lx = p_id & 7u, tile_ly = p_id >> 3u;\n"
"  int tile_gx = tx0 + int(tile_lx), tile_gy = ty0 + int(tile_ly);\n"
"  bool tile_valid = (tile_gx < iw1 && tile_gy < ih1);\n"
"  uint2 tile_gp = uint2(uint(min(tile_gx, iw1 - 1)), uint(min(tile_gy, ih1 - 1)));\n"
"  half2 bm_reg = half2(0.0h); half pl_reg = 0.0h; bool my_dyn = false;\n"
"  if (li < 64u && tile_valid) {\n"
"    half cl = tg_luma[tile_ly + 4u][tile_lx + 4u]; pl_reg = prev_l1.read(tile_gp).x; bm_reg = m1_in.read(tile_gp).xy;\n"
"    my_dyn = !(abs(cl - pl_reg) < 0.008h && length(float2(bm_reg)) < 0.15f);\n"
"  }\n"
"  bool sg_dyn = simd_any(my_dyn); if (sl == 0u && si < 8u) tg_dyn[si] = sg_dyn ? 1u : 0u;\n"
"  threadgroup_barrier(mem_flags::mem_threadgroup);\n"
"  uint any_dyn = tg_dyn[0]; for (uint s = 1u; s < nsg && s < 8u; s++) any_dyn |= tg_dyn[s];\n"
"  if (any_dyn == 0u) { if (li < 64u && tile_valid) m1_out.write(half4(bm_reg.x, bm_reg.y, 0.0h, 0.0h), tile_gp); return; }\n"
"  float2 inv_sz = float2(1.0f / float(p.w1), 1.0f / float(p.h1));\n"
"  for (uint idx = li; idx < 15u * 16u; idx += 128u) {\n"
"    uint ly = idx >> 4u, lx = idx & 15u, base = idx * 6u;\n"
"    int gx = tx0 - 3 + int(lx), gy = ty0 - 3 + int(ly);\n"
"    if (lx < 14u && ly < 14u && gx >= 0 && gx < iw1 && gy >= 0 && gy < ih1) {\n"
"      half cur = tg_luma[ly + 1u][lx + 1u]; float2 mv = float2(m1_in.read(uint2(uint(gx), uint(gy))).xy);\n"
"      float2 uv_warp = clamp((float2(float(gx), float(gy)) + 0.5f + mv) * inv_sz, float2(0.0f), float2(1.0f));\n"
"      in_tg[base + 0u] = cur; in_tg[base + 1u] = half(float(prev_l1.sample(samp, uv_warp, level(0)).x) - float(cur));\n"
"      in_tg[base + 2u] = half(0.5f * (float(tg_luma[ly + 1u][lx + 2u]) - float(tg_luma[ly + 1u][lx])));\n"
"      in_tg[base + 3u] = half(0.5f * (float(tg_luma[ly + 2u][lx + 1u]) - float(tg_luma[ly][lx + 1u])));\n"
"      in_tg[base + 4u] = half(mv.x * (1.0f / 16.0f)); in_tg[base + 5u] = half(mv.y * (1.0f / 16.0f));\n"
"    } else { for (uint c = 0u; c < 6u; c++) in_tg[base + c] = 0.0h; }\n"
"  }\n"
"  threadgroup_barrier(mem_flags::mem_threadgroup);\n"
"  auto t_in = tensor<threadgroup half, dextents<int, 4>, tensor_inline>(in_tg, dextents<int, 4>(6, 16, 14, 1));\n"
"  auto t_w1 = tensor<device half, dextents<int, 4>, tensor_inline>(w_buf, dextents<int, 4>(16, 6, 3, 3));\n"
"  auto t_h1 = tensor<threadgroup half, dextents<int, 4>, tensor_inline>(h1_tg, dextents<int, 4>(16, 16, 12, 1));\n"
"  constexpr auto desc1 = mpp::tensor_ops::convolution2d_descriptor(int4(16, 16, 12, 1), int4(6, 16, 14, 1), int2(3, 3),\n"
"      mpp::tensor_ops::convolution2d_activation_layout::nhwc, mpp::tensor_ops::convolution2d_weights_layout::hwio,\n"
"      int2(1, 1), int2(1, 1), 1, true, mpp::tensor_ops::convolution2d_descriptor::mode::multiply);\n"
"  mpp::tensor_ops::convolution2d<desc1, execution_simdgroups<4>> op1; op1.set_offsets(int2(1, 1)); op1.run(t_in, t_w1, t_h1);\n"
"  threadgroup_barrier(mem_flags::mem_threadgroup);\n"
"  for (uint idx = li; idx < 12u * 16u * 16u; idx += 128u) {\n"
"    uint p_idx = idx >> 4u, ch = idx & 15u, ly = p_idx >> 4u, lx = p_idx & 15u;\n"
"    int gx = tx0 - 2 + int(lx), gy = ty0 - 2 + int(ly);\n"
"    if (lx < 12u && gx >= 0 && gx < iw1 && gy >= 0 && gy < ih1) { float v = float(h1_tg[idx]) + float(w_buf[864u + ch]); h1_tg[idx] = half(v / (1.0f + exp(-v))); }\n"
"    else h1_tg[idx] = 0.0h;\n"
"  }\n"
"  threadgroup_barrier(mem_flags::mem_threadgroup);\n"
"  auto t_w2 = tensor<device half, dextents<int, 4>, tensor_inline>(w_buf + 880u, dextents<int, 4>(16, 16, 3, 3));\n"
"  auto t_h2 = tensor<threadgroup half, dextents<int, 4>, tensor_inline>(h2_tg, dextents<int, 4>(16, 8, 8, 1));\n"
"  constexpr auto desc2 = mpp::tensor_ops::convolution2d_descriptor(int4(16, 8, 8, 1), int4(16, 16, 12, 1), int2(3, 3),\n"
"      mpp::tensor_ops::convolution2d_activation_layout::nhwc, mpp::tensor_ops::convolution2d_weights_layout::hwio,\n"
"      int2(1, 1), int2(2, 2), 1, true, mpp::tensor_ops::convolution2d_descriptor::mode::multiply);\n"
"  mpp::tensor_ops::convolution2d<desc2, execution_simdgroups<4>> op2; op2.set_offsets(int2(2, 2)); op2.run(t_h1, t_w2, t_h2);\n"
"  threadgroup_barrier(mem_flags::mem_threadgroup);\n"
"  bool need_sad = false; float2 v_bm = float2(0.0f), v_ml = float2(0.0f); float contrast = 0.0f;\n"
"  half3 r0 = half3(0.0h), r1 = half3(0.0h), r2 = half3(0.0h);\n"
"  if (tile_valid) {\n"
"    v_bm = (li < 64u) ? float2(bm_reg) : float2(m1_in.read(tile_gp).xy);\n"
"    r0 = half3(tg_luma[tile_ly + 3u][tile_lx + 3u], tg_luma[tile_ly + 3u][tile_lx + 4u], tg_luma[tile_ly + 3u][tile_lx + 5u]);\n"
"    r1 = half3(tg_luma[tile_ly + 4u][tile_lx + 3u], tg_luma[tile_ly + 4u][tile_lx + 4u], tg_luma[tile_ly + 4u][tile_lx + 5u]);\n"
"    r2 = half3(tg_luma[tile_ly + 5u][tile_lx + 3u], tg_luma[tile_ly + 5u][tile_lx + 4u], tg_luma[tile_ly + 5u][tile_lx + 5u]);\n"
"    half pc = (li < 64u) ? pl_reg : prev_l1.read(tile_gp).x;\n"
"    float dc0 = fabs(float(r1.y - pc));\n"
"    half rmax = max(max(r0.x, max(r0.y, r0.z)), max(max(r1.x, max(r1.y, r1.z)), max(r2.x, max(r2.y, r2.z))));\n"
"    half rmin = min(min(r0.x, min(r0.y, r0.z)), min(min(r1.x, min(r1.y, r1.z)), min(r2.x, min(r2.y, r2.z))));\n"
"    contrast = float(rmax - rmin);\n"
"    if (dc0 <= 0.006f && contrast >= 0.18f) {\n"
"      if (li < 64u) m1_out.write(half4(half(v_bm.x), half(v_bm.y), 0.0h, 0.0h), tile_gp);\n"
"    } else {\n"
"      uint hbase = p_id * 16u; float dvx = float(w_buf[3248u]), dvy = float(w_buf[3249u]), raw_conf = float(w_buf[3250u]);\n"
"      for (uint ci = 0u; ci < 16u; ci++) {\n"
"        float h = float(h2_tg[hbase + ci]) + float(w_buf[3184u + ci]), a = h / (1.0f + exp(-h));\n"
"        dvx += a * float(w_buf[3200u + ci]); dvy += a * float(w_buf[3216u + ci]); raw_conf += a * float(w_buf[3232u + ci]);\n"
"      }\n"
"      if (!isfinite(dvx) || !isfinite(dvy) || !isfinite(raw_conf)) {\n"
"        if (li < 64u) m1_out.write(half4(half(v_bm.x), half(v_bm.y), 0.0h, 0.0h), tile_gp);\n"
"      } else {\n"
"        float conf = 1.0f / (1.0f + exp(-clamp(raw_conf, -8.0f, 8.0f)));\n"
"        float2 dv = clamp(float2(dvx, dvy), float2(-1.5f), float2(1.5f)) * conf;\n"
"        if (fabs(dv.x) + fabs(dv.y) < 0.03f) { if (li < 64u) m1_out.write(half4(half(v_bm.x), half(v_bm.y), 0.0h, 0.0h), tile_gp); }\n"
"        else { v_ml = v_bm + dv; need_sad = true; }\n"
"      }\n"
"    }\n"
"  }\n"
"  threadgroup_barrier(mem_flags::mem_threadgroup);\n"
"  float err_bm = 0.0f;\n"
"  if (need_sad) {\n"
"    if (li < 64u) err_bm = fg_sad3x3_sample(r0, r1, r2, prev_l1, samp, float2(float(tile_gx), float(tile_gy)) + v_bm, inv_sz);\n"
"    else tg_err[p_id] = fg_sad3x3_sample(r0, r1, r2, prev_l1, samp, float2(float(tile_gx), float(tile_gy)) + v_ml, inv_sz);\n"
"  }\n"
"  threadgroup_barrier(mem_flags::mem_threadgroup);\n"
"  if (li < 64u && need_sad) {\n"
"    float err_ml = tg_err[p_id], tol = (contrast < 0.03f) ? 0.004f : 0.0f;\n"
"    float2 v_final = (err_ml <= err_bm + tol) ? v_ml : v_bm;\n"
"    m1_out.write(half4(half(v_final.x), half(v_final.y), 0.0h, 0.0h), tile_gp);\n"
"  }\n"
"}\n"
"#endif\n";

static id<MTLLibrary> compile_msl_offline(const char *src, const char *tag) {
    char tmpl[256];
    snprintf(tmpl, sizeof tmpl, "/tmp/nx18_w44_%s_XXXXXX", tag);
    char *dir = mkdtemp(tmpl);
    if (!dir) return nil;
    char mpath[320], lpath[320];
    snprintf(mpath, sizeof mpath, "%s/ref.metal", dir);
    snprintf(lpath, sizeof lpath, "%s/ref.metallib", dir);
    FILE *fp = fopen(mpath, "wb");
    if (fp) { fwrite(src, 1, strlen(src), fp); fclose(fp); }
    char cmd[1024];
    snprintf(cmd, sizeof cmd, "xcrun -sdk macosx metal -mmacosx-version-min=27.2 -std=metal4.1 -o '%s' '%s'", lpath, mpath);
    int rc = system(cmd);
    id<MTLLibrary> lib = nil;
    if (rc == 0) {
        NSError *e = nil;
        lib = [g_dev newLibraryWithURL:[NSURL fileURLWithPath:[NSString stringWithUTF8String:lpath]] error:&e];
    }
    unlink(mpath); unlink(lpath); rmdir(dir);
    return lib;
}

static tex_t make_tex(uint64_t serial, unsigned w, unsigned h, int format) {
    tex_t t = {.magic = MAGIC('T', 'E', 'X', 0), .serial = serial, .off = serial << 24};
    t.d = (nvn_texdesc){.target = NVN_TEXTURE_TARGET_2D, .format = format, .width = w, .height = h, .depth = 1, .levels = 1, .samples = 1, .flags = NVN_TEXTURE_FLAGS_IMAGE};
    nvn_tex_layout(&t.d, &t.L);
    return t;
}

static id<MTLTexture> make_priv_tex(MTLPixelFormat pf, NSUInteger w, NSUInteger h, MTLTextureUsage usage) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:pf width:w height:h mipmapped:NO];
    d.storageMode = MTLStorageModePrivate;
    d.usage = usage;
    return [g_dev newTextureWithDescriptor:d];
}

static void upload_tex(id<MTLTexture> t, const void *p, NSUInteger bpp) {
    NSUInteger row = t.width * bpp, n = row * t.height;
    id<MTLBuffer> b = [g_dev newBufferWithLength:n options:MTLResourceStorageModeShared];
    memcpy(b.contents, p, n);
    T4 *cb = t4_begin(); id<MTL4ComputeCommandEncoder> e = t4_copy(cb); t4_use(cb, b); t4_use(cb, t);
    [e copyFromBuffer:b sourceOffset:0 sourceBytesPerRow:row sourceBytesPerImage:n sourceSize:MTLSizeMake(t.width, t.height, 1) toTexture:t destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
    t4_end(cb, e); t4_wait(cb);
}

static void download_bytes(id<MTLTexture> t, void *dst, NSUInteger bpp) {
    NSUInteger w = t.width, h = t.height;
    NSUInteger row = (w * bpp + 255) & ~(NSUInteger)255;
    NSUInteger sz = row * h;
    id<MTLBuffer> b = [g_dev newBufferWithLength:sz options:MTLResourceStorageModeShared];
    T4 *cb = t4_begin(); id<MTL4ComputeCommandEncoder> e = t4_copy(cb); t4_use(cb, t); t4_use(cb, b);
    [e copyFromTexture:t sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(w, h, 1) toBuffer:b destinationOffset:0 destinationBytesPerRow:row destinationBytesPerImage:sz];
    t4_end(cb, e); t4_wait(cb);
    const uint8_t *p = b.contents;
    uint8_t *out = (uint8_t *)dst;
    for (NSUInteger y = 0; y < h; y++) memcpy(out + y * w * bpp, p + y * row, w * bpp);
}

static void download_rg16f(id<MTLTexture> t, float *out_xy) {
    NSUInteger w = t.width, h = t.height;
    __fp16 *raw = malloc(w * h * 4);
    download_bytes(t, raw, 4);
    for (NSUInteger i = 0; i < w * h * 2; i++) out_xy[i] = (float)raw[i];
    free(raw);
}

static double run_gpu_timed_us(id<MTL4CommandAllocator> al, id<MTL4CommandBuffer> cb, void (^encode)(id<MTL4CommandBuffer>)) {
    [al reset];
    [cb beginCommandBufferWithAllocator:al];
    encode(cb);
    [cb endCommandBuffer];
    MTL4CommitOptions *op = [MTL4CommitOptions new];
    __block double us = 0.0;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    [op addFeedbackHandler:^(id<MTL4CommitFeedback> f) {
        if (f.GPUEndTime > f.GPUStartTime) us = (f.GPUEndTime - f.GPUStartTime) * 1e6;
        dispatch_semaphore_signal(sem);
    }];
    id<MTL4CommandBuffer> cbs[1] = { cb };
    [g_q4 commit:cbs count:1 options:op];
    dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
    return us;
}

static double median_dbl(double *a, int n) {
    for (int i = 1; i < n; i++) {
        double x = a[i]; int j = i - 1;
        while (j >= 0 && a[j] > x) { a[j + 1] = a[j]; j--; }
        a[j + 1] = x;
    }
    return n > 0 ? a[n / 2] : 0.0;
}

static inline float hash2_f(int ix, int iy, uint32_t seed) {
    uint32_t h = (uint32_t)ix * 374761393u + (uint32_t)iy * 668265263u + seed * 1442695041u;
    h = (h ^ (h >> 13u)) * 1274126177u;
    h ^= (h >> 16u);
    return (float)(h & 0xffffu) * (1.0f / 65535.0f);
}

static inline float value_noise_2d(float x, float y, float scale, uint32_t seed) {
    float sx = x * scale, sy = y * scale;
    int x0 = (int)floorf(sx), y0 = (int)floorf(sy);
    float fx = sx - (float)x0, fy = sy - (float)y0;
    float ux = fx * fx * (3.0f - 2.0f * fx);
    float uy = fy * fy * (3.0f - 2.0f * fy);
    float v00 = hash2_f(x0,     y0,     seed);
    float v10 = hash2_f(x0 + 1, y0,     seed);
    float v01 = hash2_f(x0,     y0 + 1, seed);
    float v11 = hash2_f(x0 + 1, y0 + 1, seed);
    return (v00 + (v10 - v00) * ux) * (1.0f - uy) + (v01 + (v11 - v01) * ux) * uy;
}

static inline float synth_l0_luma(float x, float y, uint32_t seed_off) {
    float n0 = value_noise_2d(x, y, 1.0f / 32.0f, 11u + seed_off) - 0.5f;
    float n1 = value_noise_2d(x, y, 1.0f / 16.0f, 29u + seed_off) - 0.5f;
    float n2 = value_noise_2d(x, y, 1.0f / 10.0f, 53u + seed_off) - 0.5f;
    float rx = 0.8660254f * x - 0.5f * y;
    float ry = 0.5f * x + 0.8660254f * y;
    float n3 = value_noise_2d(rx, ry, 1.0f / 11.0f, 79u + seed_off) - 0.5f;
    float raw = 0.78f * n0 + 0.76f * n1 + 0.74f * n2 + 0.74f * n3;
    float v = 0.50f + 0.44f * tanhf(1.30f * raw);
    if (v < 0.04f) v = 0.04f;
    if (v > 0.96f) v = 0.96f;
    return v;
}

static inline float sample_bilinear_u8(const uint8_t *img, int w, int h, float x, float y) {
    float cx = fminf(fmaxf(x, 0.0f), (float)(w - 1));
    float cy = fminf(fmaxf(y, 0.0f), (float)(h - 1));
    int x0 = (int)floorf(cx), y0 = (int)floorf(cy);
    int x1 = x0 + 1 < w ? x0 + 1 : w - 1;
    int y1 = y0 + 1 < h ? y0 + 1 : h - 1;
    float fx = cx - (float)x0, fy = cy - (float)y0;
    float v00 = (float)img[y0 * w + x0] / 255.0f;
    float v10 = (float)img[y0 * w + x1] / 255.0f;
    float v01 = (float)img[y1 * w + x0] / 255.0f;
    float v11 = (float)img[y1 * w + x1] / 255.0f;
    return (v00 + (v10 - v00) * fx) * (1.0f - fy) + (v01 + (v11 - v01) * fx) * fy;
}

// -----------------------------------------------------------------------------
// Test 1: fg_me_solve_l0 SRAM bilinear parity vs reference texture-sampled L0
// -----------------------------------------------------------------------------
static int test_solve_l0_parity(id<MTLComputePipelineState> pso_ref, id<MTL4ArgumentTable> at) {
    const NSUInteger iw = 1920, ih = 1080, w0 = 480, h0 = 270, w1 = 240, h1 = 135;
    const NSUInteger ntiles_max = ((w0 + 7) / 8) * ((h0 + 7) / 8);

    id<MTLTexture> cur_l0  = make_priv_tex(MTLPixelFormatR8Unorm, w0, h0, MTLTextureUsageShaderRead);
    id<MTLTexture> prev_l0 = make_priv_tex(MTLPixelFormatR8Unorm, w0, h0, MTLTextureUsageShaderRead);
    id<MTLTexture> m1      = make_priv_tex(MTLPixelFormatRG16Float, w1, h1, MTLTextureUsageShaderRead);
    id<MTLTexture> dep     = make_priv_tex(MTLPixelFormatDepth32Float, iw, ih, MTLTextureUsageShaderRead);
    id<MTLTexture> m0_new  = make_priv_tex(MTLPixelFormatRG16Float, w0, h0, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
    id<MTLTexture> m0_ref  = make_priv_tex(MTLPixelFormatRG16Float, w0, h0, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
    id<MTLTexture> cut_new = make_priv_tex(MTLPixelFormatR8Unorm, w0, h0, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
    id<MTLTexture> cut_ref = make_priv_tex(MTLPixelFormatR8Unorm, w0, h0, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);

    id<MTLBuffer> b_u       = [g_dev newBufferWithLength:256 options:MTLResourceStorageModeShared];
    id<MTLBuffer> b_stat    = [g_dev newBufferWithLength:sizeof(fg_me_stat) options:MTLResourceStorageModeShared];
    id<MTLBuffer> b_ind_new = [g_dev newBufferWithLength:256 options:MTLResourceStorageModeShared];
    id<MTLBuffer> b_ind_ref = [g_dev newBufferWithLength:256 options:MTLResourceStorageModeShared];
    id<MTLBuffer> b_t_new   = [g_dev newBufferWithLength:((ntiles_max * 4 + 255) & ~255ul) options:MTLResourceStorageModeShared];
    id<MTLBuffer> b_t_ref   = [g_dev newBufferWithLength:((ntiles_max * 4 + 255) & ~255ul) options:MTLResourceStorageModeShared];

    *(fg_me_params *)b_u.contents = (fg_me_params){
        .w0 = (uint32_t)w0, .h0 = (uint32_t)h0, .iw = (uint32_t)iw, .ih = (uint32_t)ih,
        .cw = (uint32_t)iw, .ch = (uint32_t)ih, .dox = 0, .doy = 0, .dep_w = (uint32_t)iw, .dep_h = (uint32_t)ih,
        .rev = 0, .has_prev_m2 = 0, .ml_in_stride = 0, .ml_out_stride = 0, .w1 = (uint32_t)w1, .h1 = (uint32_t)h1,
    };

    uint8_t *cur0 = malloc(w0 * h0), *prev0 = malloc(w0 * h0);
    __fp16  *m1_cpu = malloc(w1 * h1 * 4);
    float   *dep_cpu = malloc(iw * ih * 4);
    float   *m0_n = malloc(w0 * h0 * 2 * sizeof(float));
    float   *m0_r = malloc(w0 * h0 * 2 * sizeof(float));
    uint8_t *c_n = malloc(w0 * h0), *c_r = malloc(w0 * h0);

    const fg_me_stat st_active = { .sum_sad = 4096, .hi_cnt = 10, .total_cnt = 2000, .cut = 0, .nz_cnt = 1500 };
    const fg_me_stat st_still  = { .sum_sad = 8,    .hi_cnt = 0,  .total_cnt = 2000, .cut = 0, .nz_cnt = 0 };
    const fg_me_stat st_cut    = { .sum_sad = 160000, .hi_cnt = 1500, .total_cnt = 2000, .cut = 1, .nz_cnt = 1900 };

    void (^run_both)(fg_me_stat) = ^(fg_me_stat st) {
        *(fg_me_stat *)b_stat.contents = st;
        *(fg_me_indirect *)b_ind_new.contents = (fg_me_indirect){ 6u, 0u, 0u, 0u };
        *(fg_me_indirect *)b_ind_ref.contents = (fg_me_indirect){ 6u, 0u, 0u, 0u };
        T4 *cb = t4_begin();
        t4_keep(cb, g_fg_me_pso_solve); t4_keep(cb, pso_ref);
        t4_use(cb, cur_l0); t4_use(cb, prev_l0); t4_use(cb, m1); t4_use(cb, dep);
        t4_use(cb, m0_new); t4_use(cb, m0_ref); t4_use(cb, cut_new); t4_use(cb, cut_ref);
        t4_use(cb, b_u); t4_use(cb, b_stat); t4_use(cb, b_ind_new); t4_use(cb, b_ind_ref);
        t4_use(cb, b_t_new); t4_use(cb, b_t_ref);
        id<MTL4ComputeCommandEncoder> ce = t4_compute(cb);
        [ce setArgumentTable:at];
        [at setTexture:cur_l0.gpuResourceID atIndex:0];
        [at setTexture:prev_l0.gpuResourceID atIndex:1];
        [at setTexture:m1.gpuResourceID atIndex:2];
        [at setTexture:m0_new.gpuResourceID atIndex:3];
        [at setTexture:cut_new.gpuResourceID atIndex:4];
        [at setTexture:dep.gpuResourceID atIndex:5];
        [at setSamplerState:g_fg_me_samp_rid atIndex:0];
        [at setAddress:b_u.gpuAddress atIndex:0];
        [at setAddress:b_stat.gpuAddress atIndex:1];
        [at setAddress:b_ind_new.gpuAddress atIndex:2];
        [at setAddress:b_t_new.gpuAddress atIndex:3];
        [ce setComputePipelineState:g_fg_me_pso_solve];
        [ce dispatchThreadgroups:MTLSizeMake((w0 + 7) / 8, (h0 + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];

        [at setTexture:m0_ref.gpuResourceID atIndex:3];
        [at setTexture:cut_ref.gpuResourceID atIndex:4];
        [at setAddress:b_ind_ref.gpuAddress atIndex:2];
        [at setAddress:b_t_ref.gpuAddress atIndex:3];
        [ce setComputePipelineState:pso_ref];
        [ce dispatchThreadgroups:MTLSizeMake((w0 + 7) / 8, (h0 + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
        t4_end(cb, ce);
        t4_wait(cb);
    };

    int (^eval_case)(const char *) = ^int(const char *tag) {
        download_rg16f(m0_new, m0_n);
        download_rg16f(m0_ref, m0_r);
        download_bytes(cut_new, c_n, 1);
        download_bytes(cut_ref, c_r, 1);
        double warp_mse = 0.0, mv_mse = 0.0;
        int nans = 0, cut_max_d = 0;
        const float sx_inv = (float)w0 / (float)iw;
        const float sy_inv = (float)h0 / (float)ih;
        for (NSUInteger y = 0; y < h0; y++) {
            for (NSUInteger x = 0; x < w0; x++) {
                size_t i = y * w0 + x;
                float nx = m0_n[2 * i + 0], ny = m0_n[2 * i + 1];
                float rx = m0_r[2 * i + 0], ry = m0_r[2 * i + 1];
                if (!isfinite(nx) || !isfinite(ny)) nans++;
                double dmx = (double)(nx - rx), dmy = (double)(ny - ry);
                mv_mse += dmx * dmx + dmy * dmy;
                float wn = sample_bilinear_u8(prev0, (int)w0, (int)h0, (float)x + nx * sx_inv, (float)y + ny * sy_inv);
                float wr = sample_bilinear_u8(prev0, (int)w0, (int)h0, (float)x + rx * sx_inv, (float)y + ry * sy_inv);
                double dw = (double)(wn - wr);
                warp_mse += dw * dw;
                int cd = abs((int)c_n[i] - (int)c_r[i]);
                if (cd > cut_max_d) cut_max_d = cd;
            }
        }
        double n = (double)(w0 * h0);
        double psnr = (warp_mse > 1e-12) ? (10.0 * log10(1.0 / (warp_mse / n))) : 99.0;
        double mv_rmse = sqrt(mv_mse / (2.0 * n));
        uint32_t tn = ((const fg_me_indirect *)b_ind_new.contents)->instanceCount;
        uint32_t tr = ((const fg_me_indirect *)b_ind_ref.contents)->instanceCount;
        printf("Test %s: warp_vs_ref_PSNR=%.2f dB, mv_RMSE=%.5f px, cut_max_diff=%d, tiles=%u(ref=%u), nan=%d\n",
               tag, psnr, mv_rmse, cut_max_d, tn, tr, nans);
        return (nans == 0 && psnr >= 49.0);
    };

    int all_ok = 1;

    // (1a) Coherent sub-pixel pan (+3.35, -1.65) L0 px + image borders
    {
        const float vx0 = 3.35f, vy0 = -1.65f;
        for (NSUInteger y = 0; y < h0; y++) {
            for (NSUInteger x = 0; x < w0; x++) {
                cur0[y * w0 + x]  = (uint8_t)(synth_l0_luma((float)x, (float)y, 0u) * 255.0f + 0.5f);
                prev0[y * w0 + x] = (uint8_t)(synth_l0_luma((float)x - vx0, (float)y - vy0, 0u) * 255.0f + 0.5f);
            }
        }
        for (NSUInteger y = 0; y < h1; y++) {
            for (NSUInteger x = 0; x < w1; x++) {
                m1_cpu[2 * (y * w1 + x) + 0] = (__fp16)(vx0 * 0.5f + ((x & 1) ? 0.15f : -0.10f));
                m1_cpu[2 * (y * w1 + x) + 1] = (__fp16)(vy0 * 0.5f + ((y & 1) ? -0.10f : 0.15f));
            }
        }
        for (NSUInteger i = 0; i < iw * ih; i++) dep_cpu[i] = 0.4f;
        upload_tex(cur_l0, cur0, 1); upload_tex(prev_l0, prev0, 1); upload_tex(m1, m1_cpu, 4); upload_tex(dep, dep_cpu, 4);
        run_both(st_active);
        if (!eval_case("(1a) L0 pan + borders")) all_ok = 0;
    }

    // (1b) Moving foreground object (+6.4, +2.8 L0 px at z=0.85) over panning background (-2.5, +1.5 L0 px at z=0.15)
    {
        const float bgx = -2.5f, bgy = 1.5f, fgx = 6.4f, fgy = 2.8f;
        const NSUInteger fx0 = 140, fx1 = 300, fy0 = 60, fy1 = 190;
        for (NSUInteger y = 0; y < h0; y++) {
            for (NSUInteger x = 0; x < w0; x++) {
                int in_fg = (x >= fx0 && x < fx1 && y >= fy0 && y < fy1);
                float lc = in_fg ? synth_l0_luma((float)x, (float)y, 100u) : synth_l0_luma((float)x, (float)y, 0u);
                float lp = in_fg ? synth_l0_luma((float)x - fgx, (float)y - fgy, 100u) : synth_l0_luma((float)x - bgx, (float)y - bgy, 0u);
                cur0[y * w0 + x]  = (uint8_t)(lc * 255.0f + 0.5f);
                prev0[y * w0 + x] = (uint8_t)(lp * 255.0f + 0.5f);
            }
        }
        for (NSUInteger y = 0; y < h1; y++) {
            for (NSUInteger x = 0; x < w1; x++) {
                int in_fg = (x * 2 >= fx0 && x * 2 < fx1 && y * 2 >= fy0 && y * 2 < fy1);
                m1_cpu[2 * (y * w1 + x) + 0] = (__fp16)(in_fg ? fgx * 0.5f : bgx * 0.5f);
                m1_cpu[2 * (y * w1 + x) + 1] = (__fp16)(in_fg ? fgy * 0.5f : bgy * 0.5f);
            }
        }
        for (NSUInteger y = 0; y < ih; y++) {
            NSUInteger y0 = (y * h0) / ih;
            for (NSUInteger x = 0; x < iw; x++) {
                NSUInteger x0 = (x * w0) / iw;
                int in_fg = (x0 >= fx0 && x0 < fx1 && y0 >= fy0 && y0 < fy1);
                dep_cpu[y * iw + x] = in_fg ? 0.85f : 0.15f;
            }
        }
        upload_tex(cur_l0, cur0, 1); upload_tex(prev_l0, prev0, 1); upload_tex(m1, m1_cpu, 4); upload_tex(dep, dep_cpu, 4);
        run_both(st_active);
        if (!eval_case("(1b) L0 fg + depth edge")) all_ok = 0;
    }

    // (1c) >14 px SRAM-fallback outlier (+18.5, -14.25 L0 px strip inside -2.0,+1.0 tile) + static HUD over pan
    {
        const float bgx = -2.0f, bgy = 1.0f, outx = 18.5f, outy = -14.25f;
        for (NSUInteger y = 0; y < h0; y++) {
            for (NSUInteger x = 0; x < w0; x++) {
                int in_hud = (x >= 320 && x < 352 && y >= 100 && y < 132);
                int in_out = (x >= 80 && x < 144 && (x & 7) < 3 && y >= 48 && y < 160);
                if (in_hud) {
                    int core = (x >= 324 && x < 348 && y >= 104 && y < 128);
                    cur0[y * w0 + x] = prev0[y * w0 + x] = core ? 248 : 10;
                } else if (in_out) {
                    cur0[y * w0 + x]  = (uint8_t)(synth_l0_luma((float)x, (float)y, 200u) * 255.0f + 0.5f);
                    prev0[y * w0 + x] = (uint8_t)(synth_l0_luma((float)x - outx, (float)y - outy, 200u) * 255.0f + 0.5f);
                } else {
                    cur0[y * w0 + x]  = (uint8_t)(synth_l0_luma((float)x, (float)y, 0u) * 255.0f + 0.5f);
                    prev0[y * w0 + x] = (uint8_t)(synth_l0_luma((float)x - bgx, (float)y - bgy, 0u) * 255.0f + 0.5f);
                }
            }
        }
        for (NSUInteger y = 0; y < h1; y++) {
            for (NSUInteger x = 0; x < w1; x++) {
                int in_out = (x * 2 >= 80 && x * 2 < 144 && ((x * 2) & 7) < 3 && y * 2 >= 48 && y * 2 < 160);
                m1_cpu[2 * (y * w1 + x) + 0] = (__fp16)(in_out ? outx * 0.5f : bgx * 0.5f);
                m1_cpu[2 * (y * w1 + x) + 1] = (__fp16)(in_out ? outy * 0.5f : bgy * 0.5f);
            }
        }
        for (NSUInteger i = 0; i < iw * ih; i++) dep_cpu[i] = 0.25f;
        upload_tex(cur_l0, cur0, 1); upload_tex(prev_l0, prev0, 1); upload_tex(m1, m1_cpu, 4); upload_tex(dep, dep_cpu, 4);
        run_both(st_active);
        if (!eval_case("(1c) L0 >14px fallback + HUD")) all_ok = 0;
    }

    // (1d) Hard scene cut & still frame bypass
    {
        run_both(st_cut);
        uint32_t tn = ((const fg_me_indirect *)b_ind_new.contents)->instanceCount;
        uint32_t tr = ((const fg_me_indirect *)b_ind_ref.contents)->instanceCount;
        int ok_cut = eval_case("(1d-cut)") && tn == tr && tn == ntiles_max;
        run_both(st_still);
        tn = ((const fg_me_indirect *)b_ind_new.contents)->instanceCount;
        tr = ((const fg_me_indirect *)b_ind_ref.contents)->instanceCount;
        int ok_still = eval_case("(1d-still)") && tn == tr && tn == ntiles_max;
        if (!ok_cut || !ok_still) all_ok = 0;
    }

    free(cur0); free(prev0); free(m1_cpu); free(dep_cpu); free(m0_n); free(m0_r); free(c_n); free(c_r);
    return all_ok;
}

// -----------------------------------------------------------------------------
// Test 2: fg_mpp_flow_l1 parity vs pre-W44 baseline + static-HUD early-out
// -----------------------------------------------------------------------------
static int run_mpp_case(id<MTLComputePipelineState> pso_ref, id<MTL4ArgumentTable> at,
                        NSUInteger w1, NSUInteger h1, int strict_max, const char *tag) {
    id<MTLTexture> cur_l1  = make_priv_tex(MTLPixelFormatR8Unorm, w1, h1, MTLTextureUsageShaderRead);
    id<MTLTexture> prev_l1 = make_priv_tex(MTLPixelFormatR8Unorm, w1, h1, MTLTextureUsageShaderRead);
    id<MTLTexture> m1_in   = make_priv_tex(MTLPixelFormatRG16Float, w1, h1, MTLTextureUsageShaderRead);
    id<MTLTexture> m1_new  = make_priv_tex(MTLPixelFormatRG16Float, w1, h1, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
    id<MTLTexture> m1_ref  = make_priv_tex(MTLPixelFormatRG16Float, w1, h1, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
    id<MTLBuffer> b_u      = [g_dev newBufferWithLength:256 options:MTLResourceStorageModeShared];
    id<MTLBuffer> b_stat   = [g_dev newBufferWithLength:sizeof(fg_me_stat) options:MTLResourceStorageModeShared];

    *(fg_me_params *)b_u.contents = (fg_me_params){ .w0 = (uint32_t)(w1 * 2), .h0 = (uint32_t)(h1 * 2), .w1 = (uint32_t)w1, .h1 = (uint32_t)h1 };
    *(fg_me_stat *)b_stat.contents = (fg_me_stat){ .sum_sad = 4096, .hi_cnt = 10, .total_cnt = 2000, .cut = 0, .nz_cnt = 1500 };

    uint8_t *cc = malloc(w1 * h1), *pc = malloc(w1 * h1);
    __fp16  *mc = malloc(w1 * h1 * 4);
    float   *fn = malloc(w1 * h1 * 2 * sizeof(float));
    float   *fr = malloc(w1 * h1 * 2 * sizeof(float));

    // Mixed scene: top-left 8x8-aligned static-HUD tiles (early-out), top-right dynamic pan with static-HUD pixels, bottom dense dynamic
    const NSUInteger sx_lim = (w1 / 2) & ~7ul;
    const NSUInteger sy_lim = (h1 / 2) & ~7ul;
    for (NSUInteger y = 0; y < h1; y++) {
        for (NSUInteger x = 0; x < w1; x++) {
            size_t i = y * w1 + x;
            int in_static_tile = (x < sx_lim && y < sy_lim);
            int in_mixed_hud = (x >= sx_lim + 8 && x < sx_lim + 24 && y >= 4 && y < 12);
            if (in_static_tile) {
                uint8_t v = (uint8_t)(synth_l0_luma((float)x * 2.0f, (float)y * 2.0f, 10u) * 255.0f + 0.5f);
                cc[i] = pc[i] = v;
                mc[2 * i + 0] = (__fp16)0.0f;
                mc[2 * i + 1] = (__fp16)0.0f;
            } else if (in_mixed_hud) {
                uint8_t v = ((x & 2) ^ (y & 2)) ? 245 : 15;
                cc[i] = pc[i] = v;
                mc[2 * i + 0] = (__fp16)1.25f;
                mc[2 * i + 1] = (__fp16)(-0.50f);
            } else {
                cc[i] = (uint8_t)(synth_l0_luma((float)x * 2.0f, (float)y * 2.0f, 0u) * 255.0f + 0.5f);
                pc[i] = (uint8_t)(synth_l0_luma(((float)x - 1.75f) * 2.0f, ((float)y + 1.15f) * 2.0f, 0u) * 255.0f + 0.5f);
                mc[2 * i + 0] = (__fp16)1.25f;
                mc[2 * i + 1] = (__fp16)(-0.75f);
            }
        }
    }
    upload_tex(cur_l1, cc, 1); upload_tex(prev_l1, pc, 1); upload_tex(m1_in, mc, 4);

    void (^run_one)(id<MTLComputePipelineState>, id<MTLTexture>) = ^(id<MTLComputePipelineState> pso, id<MTLTexture> dst) {
        T4 *cb = t4_begin();
        t4_keep(cb, pso);
        t4_use(cb, cur_l1); t4_use(cb, prev_l1); t4_use(cb, m1_in); t4_use(cb, dst);
        t4_use(cb, g_fg_mpp_wbuf); t4_use(cb, b_u); t4_use(cb, b_stat);
        id<MTL4ComputeCommandEncoder> ce = t4_compute(cb);
        [ce setArgumentTable:at];
        [at setTexture:cur_l1.gpuResourceID atIndex:0];
        [at setTexture:prev_l1.gpuResourceID atIndex:1];
        [at setTexture:m1_in.gpuResourceID atIndex:2];
        [at setTexture:dst.gpuResourceID atIndex:3];
        [at setSamplerState:g_fg_me_samp_rid atIndex:0];
        [at setAddress:g_fg_mpp_wbuf.gpuAddress atIndex:0];
        [at setAddress:b_u.gpuAddress atIndex:1];
        [at setAddress:b_stat.gpuAddress atIndex:2];
        [ce setComputePipelineState:pso];
        [ce dispatchThreadgroups:MTLSizeMake((w1 + 7) / 8, (h1 + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(32, 4, 1)];
        t4_end(cb, ce);
        t4_wait(cb);
    };
    run_one(g_fg_me_pso_mpp_flow, m1_new);
    run_one(pso_ref, m1_ref);

    download_rg16f(m1_new, fn);
    download_rg16f(m1_ref, fr);
    float max_diff = 0.0f, static_max = 0.0f;
    double sum_diff = 0.0;
    int nans = 0, changed_dyn = 0, exact_px = 0;
    for (NSUInteger y = 0; y < h1; y++) {
        for (NSUInteger x = 0; x < w1; x++) {
            size_t i = y * w1 + x;
            float dx = fabsf(fn[2 * i + 0] - fr[2 * i + 0]);
            float dy = fabsf(fn[2 * i + 1] - fr[2 * i + 1]);
            if (!isfinite(fn[2 * i + 0]) || !isfinite(fn[2 * i + 1])) nans++;
            if (dx > max_diff) max_diff = dx;
            if (dy > max_diff) max_diff = dy;
            sum_diff += (double)dx + (double)dy;
            if (dx <= 1e-3f && dy <= 1e-3f) exact_px++;
            if (x < sx_lim && y < sy_lim) {
                if (fabsf(fn[2 * i + 0]) > static_max) static_max = fabsf(fn[2 * i + 0]);
                if (fabsf(fn[2 * i + 1]) > static_max) static_max = fabsf(fn[2 * i + 1]);
            }
            if (x >= sx_lim && y >= sy_lim) {
                if (fabsf(fn[2 * i + 0] - (float)mc[2 * i + 0]) > 1e-3f || fabsf(fn[2 * i + 1] - (float)mc[2 * i + 1]) > 1e-3f) changed_dyn++;
            }
        }
    }
    double mean_diff = sum_diff / (double)(w1 * h1 * 2);
    double exact_pct = 100.0 * (double)exact_px / (double)(w1 * h1);
    printf("Test %s (%lux%lu): max_abs_diff=%.6f, mean_abs_diff=%.6f, exact=%.2f%%, static_hud_max=%.6f, dyn_refined=%d, nan=%d\n",
           tag, (unsigned long)w1, (unsigned long)h1, max_diff, mean_diff, exact_pct, static_max, changed_dyn, nans);

    free(cc); free(pc); free(mc); free(fn); free(fr);
    if (strict_max) return (nans == 0 && max_diff < 1e-3f && static_max == 0.0f && changed_dyn > 0);
    return (nans == 0 && mean_diff < 1e-3 && exact_pct >= 98.5 && static_max == 0.0f && changed_dyn > 0);
}

static int test_mpp_flow_parity(id<MTLComputePipelineState> pso_ref, id<MTL4ArgumentTable> at) {
    // 64x40 (40 TGs) is bit-exact deterministic under Apple Metal 4.1 MPPTensorOpsConvolution2d;
    // 240x135 (510 TGs, full 1080p L1 with OOB row) matches t_w42 parity bounds (>98.5% exact, mean < 1e-3).
    int ok_exact = run_mpp_case(pso_ref, at, 64, 40, 1, "(2a) fg_mpp_flow_l1 exact");
    int ok_oob   = run_mpp_case(pso_ref, at, 240, 135, 0, "(2b) fg_mpp_flow_l1 1080p OOB-row");
    return ok_exact && ok_oob;
}

// -----------------------------------------------------------------------------
// Test 3: fg_me_upsample_m0 parity vs pre-W44 scalar reference
// -----------------------------------------------------------------------------
static int run_upsample_m0_case(id<MTLComputePipelineState> pso_ref, id<MTL4ArgumentTable> at,
                                NSUInteger iw, NSUInteger ih, NSUInteger cw, NSUInteger ch,
                                NSUInteger dox, NSUInteger doy, NSUInteger dep_w, NSUInteger dep_h,
                                NSUInteger w0, NSUInteger h0, const char *tag) {
    id<MTLTexture> m0      = make_priv_tex(MTLPixelFormatRG16Float, w0, h0, MTLTextureUsageShaderRead);
    id<MTLTexture> dep     = make_priv_tex(MTLPixelFormatDepth32Float, dep_w, dep_h, MTLTextureUsageShaderRead);
    id<MTLTexture> mot_new = make_priv_tex(MTLPixelFormatRG16Float, iw, ih, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
    id<MTLTexture> mot_ref = make_priv_tex(MTLPixelFormatRG16Float, iw, ih, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
    id<MTLBuffer> b_u      = [g_dev newBufferWithLength:256 options:MTLResourceStorageModeShared];
    id<MTLBuffer> b_stat   = [g_dev newBufferWithLength:sizeof(fg_me_stat) options:MTLResourceStorageModeShared];

    *(fg_me_params *)b_u.contents = (fg_me_params){
        .w0 = (uint32_t)w0, .h0 = (uint32_t)h0, .iw = (uint32_t)iw, .ih = (uint32_t)ih,
        .cw = (uint32_t)cw, .ch = (uint32_t)ch, .dox = (uint32_t)dox, .doy = (uint32_t)doy,
        .dep_w = (uint32_t)dep_w, .dep_h = (uint32_t)dep_h, .rev = 0, .has_prev_m2 = 0,
        .ml_in_stride = 0, .ml_out_stride = 0, .w1 = (uint32_t)((w0 + 1) / 2), .h1 = (uint32_t)((h0 + 1) / 2),
    };
    *(fg_me_stat *)b_stat.contents = (fg_me_stat){ .sum_sad = 4096, .hi_cnt = 10, .total_cnt = 2000, .cut = 0, .nz_cnt = 1500 };

    __fp16 *m0_cpu  = malloc(w0 * h0 * 4);
    float  *dep_cpu = malloc(dep_w * dep_h * 4);
    float  *mn      = malloc(iw * ih * 2 * sizeof(float));
    float  *mr      = malloc(iw * ih * 2 * sizeof(float));

    // Uniform panning background (hits uniform-tile fast-out) + moving foreground box + zero-motion HUD island
    for (NSUInteger y = 0; y < h0; y++) {
        for (NSUInteger x = 0; x < w0; x++) {
            int in_fg  = (x >= w0 / 4 && x < w0 / 2 && y >= h0 / 4 && y < (3 * h0) / 4);
            int in_hud = (x >= (3 * w0) / 4 && x < (7 * w0) / 8 && y >= h0 / 8 && y < h0 / 4);
            float vx = in_hud ? 0.0f : (in_fg ? -14.5f : 8.25f);
            float vy = in_hud ? 0.0f : (in_fg ?  6.75f : -3.5f);
            m0_cpu[2 * (y * w0 + x) + 0] = (__fp16)vx;
            m0_cpu[2 * (y * w0 + x) + 1] = (__fp16)vy;
        }
    }
    for (NSUInteger y = 0; y < dep_h; y++) {
        for (NSUInteger x = 0; x < dep_w; x++) {
            int gx = (int)x - (int)dox, gy = (int)y - (int)doy;
            int in_fg = (gx >= (int)(cw / 4) && gx < (int)(cw / 2) && gy >= (int)(ch / 4) && gy < (int)((3 * ch) / 4));
            dep_cpu[y * dep_w + x] = in_fg ? 0.85f : 0.15f;
        }
    }
    upload_tex(m0, m0_cpu, 4); upload_tex(dep, dep_cpu, 4);

    T4 *cb = t4_begin();
    t4_keep(cb, g_fg_me_pso_up_m0); t4_keep(cb, pso_ref);
    t4_use(cb, m0); t4_use(cb, dep); t4_use(cb, mot_new); t4_use(cb, mot_ref); t4_use(cb, b_u); t4_use(cb, b_stat);
    id<MTL4ComputeCommandEncoder> ce = t4_compute(cb);
    [ce setArgumentTable:at];
    [at setTexture:m0.gpuResourceID atIndex:0];
    [at setTexture:dep.gpuResourceID atIndex:1];
    [at setTexture:mot_new.gpuResourceID atIndex:2];
    [at setAddress:b_u.gpuAddress atIndex:0];
    [at setAddress:b_stat.gpuAddress atIndex:1];
    [ce setComputePipelineState:g_fg_me_pso_up_m0];
    [ce dispatchThreadgroups:MTLSizeMake((iw + 31) / 32, (ih + 31) / 32, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];

    [at setTexture:mot_ref.gpuResourceID atIndex:2];
    [ce setComputePipelineState:pso_ref];
    [ce dispatchThreadgroups:MTLSizeMake((iw + 15) / 16, (ih + 15) / 16, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
    t4_end(cb, ce);
    t4_wait(cb);

    download_rg16f(mot_new, mn);
    download_rg16f(mot_ref, mr);
    float max_diff = 0.0f;
    int nans = 0;
    for (NSUInteger i = 0; i < iw * ih * 2; i++) {
        if (!isfinite(mn[i])) nans++;
        float d = fabsf(mn[i] - mr[i]);
        if (d > max_diff) max_diff = d;
    }
    printf("Test %s (%lux%lu crop %lux%lu off %lu,%lu L0 %lux%lu): max_abs_diff=%.6f, nan=%d\n",
           tag, (unsigned long)iw, (unsigned long)ih, (unsigned long)cw, (unsigned long)ch,
           (unsigned long)dox, (unsigned long)doy, (unsigned long)w0, (unsigned long)h0, max_diff, nans);

    free(m0_cpu); free(dep_cpu); free(mn); free(mr);
    return (nans == 0 && max_diff < 1e-3f);
}

// -----------------------------------------------------------------------------
// Test 4 helpers: live 120 Hz E2E harness for first-frame / post-cut pre-warm
// -----------------------------------------------------------------------------
static CAMetalLayer *offscreen_layer_sz(NSUInteger w, NSUInteger h) {
    CAMetalLayer *l = [CAMetalLayer layer];
    l.device = g_dev; l.pixelFormat = MTLPixelFormatBGRA8Unorm; l.framebufferOnly = NO; l.drawableSize = CGSizeMake((CGFloat)w, (CGFloat)h);
    return l;
}

static id<CAMetalDrawable> next_dr(void) {
    static CAMetalLayer *ls[4]; static int k;
    CAMetalLayer *l = ls[k % 4];
    if (!l) { l = ls[k % 4] = offscreen_layer_sz(OW, OH); [g_q4 addResidencySet:l.residencySet]; }
    k++;
    return [l nextDrawable];
}

static NvMetalDisplayLinkDelegate *g_delegate;
static double g_ts;

static id<CAMetalDrawable> step_tick_hz(double hz) {
    id<CAMetalDrawable> dr = next_dr();
    FakeLinkUpdateW44 *u = [FakeLinkUpdateW44 new];
    u.drawable = dr;
    u.targetPresentationTimestamp = g_ts;
    u.targetTimestamp = g_ts;
    g_ts += 1.0 / hz;
    [g_delegate metalDisplayLink:(CAMetalDisplayLink * _Nonnull)(id)u needsUpdate:(id)u];
    return dr;
}

static void settle(void) {
    pthread_mutex_lock(&g_pq_mu);
    struct timespec ts; clock_gettime(CLOCK_REALTIME, &ts); ts.tv_sec += 10;
    while (g_pq_inflight && pthread_cond_timedwait(&g_pq_cv, &g_pq_mu, &ts) != ETIMEDOUT) {}
    pthread_mutex_unlock(&g_pq_mu);
}

static int interp_state(void) {
    os_unfair_lock_lock(&g_fg_lk);
    int st = g_fg_fi.state;
    os_unfair_lock_unlock(&g_fg_lk);
    return st;
}

static void draw_e2e_scene(float sq_x, float sq_y, id<MTLTexture> win, id<MTLTexture> dep) {
    static uint8_t *wbuf; static float *dbuf;
    if (!wbuf) { wbuf = malloc((size_t)OW * OH * 4); dbuf = malloc((size_t)OW * OH * 4); }
    for (int j = 0; j < OH; j++) {
        for (int i = 0; i < OW; i++) {
            uint8_t *q = wbuf + 4 * (j * OW + i);
            int in_sq = (i >= (int)sq_x && i < (int)sq_x + SQ && j >= (int)sq_y && j < (int)sq_y + SQ);
            if (in_sq) {
                int pat = (((i - (int)sq_x) >> 3) ^ ((j - (int)sq_y) >> 3)) & 1;
                q[0] = pat ? 245 : 190; q[1] = 20; q[2] = 20; q[3] = 255;
            } else {
                q[0] = 28; q[1] = 28; q[2] = 32; q[3] = 255;
            }
            if (i < DRS_W && j < DRS_H) {
                int sx = (i * OW) / DRS_W, sy = (j * OH) / DRS_H;
                int din = (sx >= (int)sq_x && sx < (int)sq_x + SQ && sy >= (int)sq_y && sy < (int)sq_y + SQ);
                dbuf[j * OW + i] = din ? 0.5f : 0.0f;
            } else {
                dbuf[j * OW + i] = 0.99f;
            }
        }
    }
    upload_tex(win, wbuf, 4);
    upload_tex(dep, dbuf, 4);
}

// -----------------------------------------------------------------------------
// Test 5: Apple M4 Max 1080p GPU microbenchmarks (32-iter median before/after)
// -----------------------------------------------------------------------------
static void run_gpu_microbenchmarks(id<MTLComputePipelineState> pso_solve_ref,
                                    id<MTLComputePipelineState> pso_mpp_ref,
                                    id<MTLComputePipelineState> pso_up_ref,
                                    id<MTL4ArgumentTable> at) {
    const NSUInteger iw = 1920, ih = 1080, w0 = 480, h0 = 270, w1 = 240, h1 = 135;
    const NSUInteger ntiles_max = ((w0 + 7) / 8) * ((h0 + 7) / 8);

    id<MTLTexture> cur_l0    = make_priv_tex(MTLPixelFormatR8Unorm, w0, h0, MTLTextureUsageShaderRead);
    id<MTLTexture> prev_l0   = make_priv_tex(MTLPixelFormatR8Unorm, w0, h0, MTLTextureUsageShaderRead);
    id<MTLTexture> cur_l1    = make_priv_tex(MTLPixelFormatR8Unorm, w1, h1, MTLTextureUsageShaderRead);
    id<MTLTexture> prev_l1   = make_priv_tex(MTLPixelFormatR8Unorm, w1, h1, MTLTextureUsageShaderRead);
    id<MTLTexture> cur_l1_m  = make_priv_tex(MTLPixelFormatR8Unorm, w1, h1, MTLTextureUsageShaderRead);
    id<MTLTexture> prev_l1_m = make_priv_tex(MTLPixelFormatR8Unorm, w1, h1, MTLTextureUsageShaderRead);
    id<MTLTexture> m1_in     = make_priv_tex(MTLPixelFormatRG16Float, w1, h1, MTLTextureUsageShaderRead);
    id<MTLTexture> m1_flow   = make_priv_tex(MTLPixelFormatRG16Float, w1, h1, MTLTextureUsageShaderRead);
    id<MTLTexture> m1_in_m   = make_priv_tex(MTLPixelFormatRG16Float, w1, h1, MTLTextureUsageShaderRead);
    id<MTLTexture> m1_out    = make_priv_tex(MTLPixelFormatRG16Float, w1, h1, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
    id<MTLTexture> m0_solve  = make_priv_tex(MTLPixelFormatRG16Float, w0, h0, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
    id<MTLTexture> m0_scene  = make_priv_tex(MTLPixelFormatRG16Float, w0, h0, MTLTextureUsageShaderRead);
    id<MTLTexture> m0_dense  = make_priv_tex(MTLPixelFormatRG16Float, w0, h0, MTLTextureUsageShaderRead);
    id<MTLTexture> cut_l0    = make_priv_tex(MTLPixelFormatR8Unorm, w0, h0, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
    id<MTLTexture> dep_1080  = make_priv_tex(MTLPixelFormatDepth32Float, iw, ih, MTLTextureUsageShaderRead);
    id<MTLTexture> mot_1080  = make_priv_tex(MTLPixelFormatRG16Float, iw, ih, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);

    id<MTLBuffer> b_u     = [g_dev newBufferWithLength:256 options:MTLResourceStorageModeShared];
    id<MTLBuffer> b_stat  = [g_dev newBufferWithLength:sizeof(fg_me_stat) options:MTLResourceStorageModeShared];
    id<MTLBuffer> b_ind   = [g_dev newBufferWithLength:256 options:MTLResourceStorageModeShared];
    id<MTLBuffer> b_tiles = [g_dev newBufferWithLength:((ntiles_max * 4 + 255) & ~255ul) options:MTLResourceStorageModePrivate];

    id res_list[] = { cur_l0, prev_l0, cur_l1, prev_l1, cur_l1_m, prev_l1_m, m1_in, m1_flow, m1_in_m, m1_out,
                      m0_solve, m0_scene, m0_dense, cut_l0, dep_1080, mot_1080, b_u, b_stat, b_ind, b_tiles };
    for (size_t i = 0; i < sizeof(res_list) / sizeof(res_list[0]); i++) res_add(res_list[i]);
    res_commit();

    uint8_t *c0 = malloc(w0 * h0), *p0 = malloc(w0 * h0);
    uint8_t *c1 = malloc(w1 * h1), *p1 = malloc(w1 * h1);
    uint8_t *c1m = malloc(w1 * h1), *p1m = malloc(w1 * h1);
    __fp16  *m1c = malloc(w1 * h1 * 4), *m1f = malloc(w1 * h1 * 4), *m1cm = malloc(w1 * h1 * 4);
    __fp16  *m0c = malloc(w0 * h0 * 4), *m0d = malloc(w0 * h0 * 4);
    float   *dc = malloc(iw * ih * 4);

    // Realistic panning game scene (+6.5, -3.5 L0 px) with 2 moving foreground objects + HUD
    for (NSUInteger y = 0; y < h0; y++) {
        for (NSUInteger x = 0; x < w0; x++) {
            int fg1 = (x >= 112 && x < 208 && y >= 56 && y < 184);
            int fg2 = (x >= 288 && x < 368 && y >= 88 && y < 200);
            int hud = (x >= 16 && x < 96 && y >= 16 && y < 48);
            float vx = hud ? 0.0f : (fg1 ? -5.25f : (fg2 ? 8.5f : 3.25f));
            float vy = hud ? 0.0f : (fg1 ?  2.75f : (fg2 ? 4.25f : -1.75f));
            c0[y * w0 + x] = (uint8_t)(synth_l0_luma((float)x, (float)y, fg1 ? 50u : (fg2 ? 90u : 0u)) * 255.0f + 0.5f);
            p0[y * w0 + x] = hud ? c0[y * w0 + x] : (uint8_t)(synth_l0_luma((float)x - vx, (float)y - vy, fg1 ? 50u : (fg2 ? 90u : 0u)) * 255.0f + 0.5f);
            m0c[2 * (y * w0 + x) + 0] = (__fp16)(vx * 4.0f);
            m0c[2 * (y * w0 + x) + 1] = (__fp16)(vy * 4.0f);
            m0d[2 * (y * w0 + x) + 0] = (__fp16)(vx * 4.0f + ((x & 1) ? 0.5f : -0.5f));
            m0d[2 * (y * w0 + x) + 1] = (__fp16)(vy * 4.0f + ((y & 1) ? -0.5f : 0.5f));
        }
    }
    for (NSUInteger y = 0; y < h1; y++) {
        for (NSUInteger x = 0; x < w1; x++) {
            int fg1 = (x >= 56 && x < 104 && y >= 28 && y < 92);
            int fg2 = (x >= 144 && x < 184 && y >= 44 && y < 100);
            float vx = fg1 ? -2.625f : (fg2 ? 4.25f : 1.625f);
            float vy = fg1 ?  1.375f : (fg2 ? 2.125f : -0.875f);
            c1[y * w1 + x] = (uint8_t)(synth_l0_luma((float)x * 2.0f, (float)y * 2.0f, 0u) * 255.0f + 0.5f);
            p1[y * w1 + x] = (uint8_t)(synth_l0_luma(((float)x - vx) * 2.0f, ((float)y - vy) * 2.0f, 0u) * 255.0f + 0.5f);
            m1c[2 * (y * w1 + x) + 0] = (__fp16)vx;
            m1c[2 * (y * w1 + x) + 1] = (__fp16)vy;
            // Realistic continuous sub-pixel flow (post-MPP L1 output: each neighbor differs slightly -> 4-5 L0 candidates)
            float jx = 0.08f * sinf((float)x * 0.37f + (float)y * 0.21f);
            float jy = 0.08f * cosf((float)x * 0.29f - (float)y * 0.33f);
            m1f[2 * (y * w1 + x) + 0] = (__fp16)(vx + jx);
            m1f[2 * (y * w1 + x) + 1] = (__fp16)(vy + jy);
            // Mixed 50% static HUD / 50% dynamic
            int st = (y < h1 / 2);
            c1m[y * w1 + x] = c1[y * w1 + x];
            p1m[y * w1 + x] = st ? c1[y * w1 + x] : p1[y * w1 + x];
            m1cm[2 * (y * w1 + x) + 0] = (__fp16)(st ? 0.0f : vx);
            m1cm[2 * (y * w1 + x) + 1] = (__fp16)(st ? 0.0f : vy);
        }
    }
    for (NSUInteger y = 0; y < ih; y++) {
        NSUInteger y0 = (y * h0) / ih;
        for (NSUInteger x = 0; x < iw; x++) {
            NSUInteger x0 = (x * w0) / iw;
            int fg1 = (x0 >= 112 && x0 < 208 && y0 >= 56 && y0 < 184);
            int fg2 = (x0 >= 288 && x0 < 368 && y0 >= 88 && y0 < 200);
            dc[y * iw + x] = fg1 ? 0.85f : (fg2 ? 0.65f : 0.15f);
        }
    }
    upload_tex(cur_l0, c0, 1); upload_tex(prev_l0, p0, 1);
    upload_tex(cur_l1, c1, 1); upload_tex(prev_l1, p1, 1);
    upload_tex(cur_l1_m, c1m, 1); upload_tex(prev_l1_m, p1m, 1);
    upload_tex(m1_in, m1c, 4); upload_tex(m1_flow, m1f, 4); upload_tex(m1_in_m, m1cm, 4);
    upload_tex(m0_scene, m0c, 4); upload_tex(m0_dense, m0d, 4);
    upload_tex(dep_1080, dc, 4);

    *(fg_me_params *)b_u.contents = (fg_me_params){
        .w0 = (uint32_t)w0, .h0 = (uint32_t)h0, .iw = (uint32_t)iw, .ih = (uint32_t)ih,
        .cw = (uint32_t)iw, .ch = (uint32_t)ih, .dox = 0, .doy = 0, .dep_w = (uint32_t)iw, .dep_h = (uint32_t)ih,
        .rev = 0, .has_prev_m2 = 0, .ml_in_stride = 0, .ml_out_stride = 0, .w1 = (uint32_t)w1, .h1 = (uint32_t)h1,
    };
    *(fg_me_stat *)b_stat.contents = (fg_me_stat){ .sum_sad = 4096, .hi_cnt = 10, .total_cnt = 2000, .cut = 0, .nz_cnt = 1500 };

    id<MTL4CommandAllocator> al = [g_dev newCommandAllocator];
    id<MTL4CommandBuffer> cb = [g_dev newCommandBuffer];

    void (^enc_solve)(id<MTL4CommandBuffer>, id<MTLComputePipelineState>, id<MTLTexture>) =
        ^(id<MTL4CommandBuffer> c, id<MTLComputePipelineState> pso, id<MTLTexture> m1t) {
        *(fg_me_indirect *)b_ind.contents = (fg_me_indirect){ 6u, 0u, 0u, 0u };
        id<MTL4ComputeCommandEncoder> ce = [c computeCommandEncoder];
        [ce setArgumentTable:at];
        [at setTexture:cur_l0.gpuResourceID atIndex:0];
        [at setTexture:prev_l0.gpuResourceID atIndex:1];
        [at setTexture:m1t.gpuResourceID atIndex:2];
        [at setTexture:m0_solve.gpuResourceID atIndex:3];
        [at setTexture:cut_l0.gpuResourceID atIndex:4];
        [at setTexture:dep_1080.gpuResourceID atIndex:5];
        [at setSamplerState:g_fg_me_samp_rid atIndex:0];
        [at setAddress:b_u.gpuAddress atIndex:0];
        [at setAddress:b_stat.gpuAddress atIndex:1];
        [at setAddress:b_ind.gpuAddress atIndex:2];
        [at setAddress:b_tiles.gpuAddress atIndex:3];
        [ce setComputePipelineState:pso];
        [ce dispatchThreadgroups:MTLSizeMake((w0 + 7) / 8, (h0 + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
        [ce endEncoding];
    };
    void (^enc_mpp)(id<MTL4CommandBuffer>, id<MTLComputePipelineState>, id<MTLTexture>, id<MTLTexture>, id<MTLTexture>) =
        ^(id<MTL4CommandBuffer> c, id<MTLComputePipelineState> pso, id<MTLTexture> cl, id<MTLTexture> pl, id<MTLTexture> mi) {
        id<MTL4ComputeCommandEncoder> ce = [c computeCommandEncoder];
        [ce setArgumentTable:at];
        [at setTexture:cl.gpuResourceID atIndex:0];
        [at setTexture:pl.gpuResourceID atIndex:1];
        [at setTexture:mi.gpuResourceID atIndex:2];
        [at setTexture:m1_out.gpuResourceID atIndex:3];
        [at setSamplerState:g_fg_me_samp_rid atIndex:0];
        [at setAddress:g_fg_mpp_wbuf.gpuAddress atIndex:0];
        [at setAddress:b_u.gpuAddress atIndex:1];
        [at setAddress:b_stat.gpuAddress atIndex:2];
        [ce setComputePipelineState:pso];
        [ce dispatchThreadgroups:MTLSizeMake((w1 + 7) / 8, (h1 + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(32, 4, 1)];
        [ce endEncoding];
    };
    void (^enc_up)(id<MTL4CommandBuffer>, id<MTLComputePipelineState>, id<MTLTexture>, int) =
        ^(id<MTL4CommandBuffer> c, id<MTLComputePipelineState> pso, id<MTLTexture> m0t, int is_2x2) {
        id<MTL4ComputeCommandEncoder> ce = [c computeCommandEncoder];
        [ce setArgumentTable:at];
        [at setTexture:m0t.gpuResourceID atIndex:0];
        [at setTexture:dep_1080.gpuResourceID atIndex:1];
        [at setTexture:mot_1080.gpuResourceID atIndex:2];
        [at setAddress:b_u.gpuAddress atIndex:0];
        [at setAddress:b_stat.gpuAddress atIndex:1];
        [ce setComputePipelineState:pso];
        NSUInteger gx = is_2x2 ? (iw + 31) / 32 : (iw + 15) / 16;
        NSUInteger gy = is_2x2 ? (ih + 31) / 32 : (ih + 15) / 16;
        [ce dispatchThreadgroups:MTLSizeMake(gx, gy, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
        [ce endEncoding];
    };

    printf("PSO occupancy: solve=%lu(ref=%lu, tg=%luB) mpp=%lu(ref=%lu, tg=%luB) up_m0=%lu(ref=%lu, tg=%luB)\n",
           (unsigned long)g_fg_me_pso_solve.maxTotalThreadsPerThreadgroup, (unsigned long)pso_solve_ref.maxTotalThreadsPerThreadgroup,
           (unsigned long)g_fg_me_pso_solve.staticThreadgroupMemoryLength,
           (unsigned long)g_fg_me_pso_mpp_flow.maxTotalThreadsPerThreadgroup, (unsigned long)pso_mpp_ref.maxTotalThreadsPerThreadgroup,
           (unsigned long)g_fg_me_pso_mpp_flow.staticThreadgroupMemoryLength,
           (unsigned long)g_fg_me_pso_up_m0.maxTotalThreadsPerThreadgroup, (unsigned long)pso_up_ref.maxTotalThreadsPerThreadgroup,
           (unsigned long)g_fg_me_pso_up_m0.staticThreadgroupMemoryLength);

    enum { WARM = 12, ITERS = 32 };
    double t_s_ref[ITERS], t_s_new[ITERS], t_sf_ref[ITERS], t_sf_new[ITERS];
    double t_m_ref[ITERS], t_m_new[ITERS], t_mm_ref[ITERS], t_mm_new[ITERS];
    double t_u_ref[ITERS], t_u_new[ITERS], t_ud_ref[ITERS], t_ud_new[ITERS];

    for (int i = 0; i < WARM; i++) {
        (void)run_gpu_timed_us(al, cb, ^(id<MTL4CommandBuffer> c) { enc_solve(c, pso_solve_ref, m1_flow); });
        (void)run_gpu_timed_us(al, cb, ^(id<MTL4CommandBuffer> c) { enc_solve(c, g_fg_me_pso_solve, m1_flow); });
        (void)run_gpu_timed_us(al, cb, ^(id<MTL4CommandBuffer> c) { enc_mpp(c, pso_mpp_ref, cur_l1, prev_l1, m1_in); });
        (void)run_gpu_timed_us(al, cb, ^(id<MTL4CommandBuffer> c) { enc_mpp(c, g_fg_me_pso_mpp_flow, cur_l1, prev_l1, m1_in); });
        (void)run_gpu_timed_us(al, cb, ^(id<MTL4CommandBuffer> c) { enc_up(c, pso_up_ref, m0_scene, 0); });
        (void)run_gpu_timed_us(al, cb, ^(id<MTL4CommandBuffer> c) { enc_up(c, g_fg_me_pso_up_m0, m0_scene, 1); });
    }
    for (int i = 0; i < ITERS; i++) {
        t_sf_ref[i] = run_gpu_timed_us(al, cb, ^(id<MTL4CommandBuffer> c) { enc_solve(c, pso_solve_ref, m1_flow); });
        t_sf_new[i] = run_gpu_timed_us(al, cb, ^(id<MTL4CommandBuffer> c) { enc_solve(c, g_fg_me_pso_solve, m1_flow); });
        t_s_ref[i]  = run_gpu_timed_us(al, cb, ^(id<MTL4CommandBuffer> c) { enc_solve(c, pso_solve_ref, m1_in); });
        t_s_new[i]  = run_gpu_timed_us(al, cb, ^(id<MTL4CommandBuffer> c) { enc_solve(c, g_fg_me_pso_solve, m1_in); });
        t_m_ref[i]  = run_gpu_timed_us(al, cb, ^(id<MTL4CommandBuffer> c) { enc_mpp(c, pso_mpp_ref, cur_l1, prev_l1, m1_in); });
        t_m_new[i]  = run_gpu_timed_us(al, cb, ^(id<MTL4CommandBuffer> c) { enc_mpp(c, g_fg_me_pso_mpp_flow, cur_l1, prev_l1, m1_in); });
        t_mm_ref[i] = run_gpu_timed_us(al, cb, ^(id<MTL4CommandBuffer> c) { enc_mpp(c, pso_mpp_ref, cur_l1_m, prev_l1_m, m1_in_m); });
        t_mm_new[i] = run_gpu_timed_us(al, cb, ^(id<MTL4CommandBuffer> c) { enc_mpp(c, g_fg_me_pso_mpp_flow, cur_l1_m, prev_l1_m, m1_in_m); });
        t_u_ref[i]  = run_gpu_timed_us(al, cb, ^(id<MTL4CommandBuffer> c) { enc_up(c, pso_up_ref, m0_scene, 0); });
        t_u_new[i]  = run_gpu_timed_us(al, cb, ^(id<MTL4CommandBuffer> c) { enc_up(c, g_fg_me_pso_up_m0, m0_scene, 1); });
        t_ud_ref[i] = run_gpu_timed_us(al, cb, ^(id<MTL4CommandBuffer> c) { enc_up(c, pso_up_ref, m0_dense, 0); });
        t_ud_new[i] = run_gpu_timed_us(al, cb, ^(id<MTL4CommandBuffer> c) { enc_up(c, g_fg_me_pso_up_m0, m0_dense, 1); });
    }
    double msf_r = median_dbl(t_sf_ref, ITERS), msf_n = median_dbl(t_sf_new, ITERS);
    double ms_r = median_dbl(t_s_ref, ITERS),  ms_n = median_dbl(t_s_new, ITERS);
    double mm_r = median_dbl(t_m_ref, ITERS),  mm_n = median_dbl(t_m_new, ITERS);
    double mmm_r = median_dbl(t_mm_ref, ITERS), mmm_n = median_dbl(t_mm_new, ITERS);
    double mu_r = median_dbl(t_u_ref, ITERS),  mu_n = median_dbl(t_u_new, ITERS);
    double mud_r = median_dbl(t_ud_ref, ITERS), mud_n = median_dbl(t_ud_new, ITERS);
    printf("Bench (5a1) fg_me_solve_l0 (480x270, 5-cand flow): before=%.1f us vs W44-1=%.1f us (%.2fx)\n", msf_r, msf_n, msf_n > 0 ? msf_r / msf_n : 0.0);
    printf("Bench (5a2) fg_me_solve_l0 (480x270, 1-cand flat): before=%.1f us vs W44-1=%.1f us (%.2fx)\n", ms_r, ms_n, ms_n > 0 ? ms_r / ms_n : 0.0);
    printf("Bench (5b)  fg_mpp_flow_l1 (240x135, dense):       before=%.1f us vs W44-1=%.1f us (%.2fx)\n", mm_r, mm_n, mm_n > 0 ? mm_r / mm_n : 0.0);
    printf("Bench (5c)  fg_mpp_flow_l1 (240x135, 50%% HUD):     before=%.1f us vs W44-1=%.1f us (%.2fx)\n", mmm_r, mmm_n, mmm_n > 0 ? mmm_r / mmm_n : 0.0);
    printf("Bench (5d)  fg_me_upsample_m0 (1080p scene):       before=%.1f us vs W44-1=%.1f us (%.2fx)\n", mu_r, mu_n, mu_n > 0 ? mu_r / mu_n : 0.0);
    printf("Bench (5e)  fg_me_upsample_m0 (1080p all-edge):    before=%.1f us vs W44-1=%.1f us (%.2fx)\n", mud_r, mud_n, mud_n > 0 ? mud_r / mud_n : 0.0);

    for (size_t i = 0; i < sizeof(res_list) / sizeof(res_list[0]); i++) res_remove(res_list[i]);
    res_commit();
    free(c0); free(p0); free(c1); free(p1); free(c1m); free(p1m);
    free(m1c); free(m1f); free(m1cm); free(m0c); free(m0d); free(dc);
}

int main(void) { @autoreleasepool {
    alarm(180); setbuf(stdout, NULL);
    setenv("DM_FRAMEGEN", "1", 1);
    setenv("DM_FRAMEGEN_HOST_MOTION", "1", 1);
    setenv("DM_FRAMEGEN_MODE", "120", 1);
    setenv("DM_PRESENT_REPEAT", "0", 1);
    unsetenv("DM_FPS");
    setenv("DM_PRESENT_HZ", "0", 1);
    setenv("DM_PRESENT_TRIM", "0", 1);
    setenv("DM_PRESENT_SNAP", "0", 1);
    setenv("DM_PRESENT_SHARPEN", "0", 1);
    setenv("DM_PRESENT_UPSCALE", "off", 1);
    setenv("DM_POST_AA", "off", 1);
    setenv("DM_PSO_PREPARE", "0", 1);
    unsetenv("DM_FRAMEGEN_MOTION");
    unsetenv("DM_FRAMEGEN_ECO");
    unsetenv("DM_PRESET");

    memset(g_fps_page, 0, sizeof g_fps_page);
    *(uint32_t *)(g_fps_page + FSTEP_UNIT_OFF) = 60;
    nvn_fstep_target_put(g_fps_page, 60.0f);

    mtl_init();
    if (!fg_supported()) {
        printf("t_w44_framegen_l0_sram_mpp: no Metal 4 MetalFX frame interpolator on %s; skipped\n", g_dev.name.UTF8String);
        return 0;
    }

    // Test 0: Init & offline pre-W44 baseline kernels
    int me_ok = fg_me_init();
    int mpp_ok = fg_mpp_init();
    CHECK(me_ok && mpp_ok && g_fg_me_pso_solve != nil && g_fg_me_pso_up_m0 != nil && g_fg_me_pso_mpp_flow != nil &&
          g_fg_me_pso_solve.maxTotalThreadsPerThreadgroup >= 64 &&
          g_fg_me_pso_up_m0.maxTotalThreadsPerThreadgroup >= 256 &&
          g_fg_me_pso_mpp_flow.maxTotalThreadsPerThreadgroup >= 128,
          "Test 0a: W44-1 fg_me_solve_l0 (8x8), fg_me_upsample_m0 (16x16), and fg_mpp_flow_l1 (32x4) pipelines initialized");

    NSError *err = nil;
    id<MTL4Compiler> comp = mtl_comp4();
    id<MTLLibrary> ref_lib = compile_msl_offline(k_w44_ref_msl, "ref");
    if (!ref_lib) ref_lib = t4_lib([NSString stringWithUTF8String:k_w44_ref_msl], nil, &err);
    id<MTLComputePipelineState> pso_solve_ref = (ref_lib && comp) ? host_msl_cps_simd(comp, ref_lib, @"fg_me_solve_l0_ref", nil, &err) : nil;
    id<MTLComputePipelineState> pso_mpp_ref   = (ref_lib && comp) ? host_msl_cps_simd(comp, ref_lib, @"fg_mpp_flow_l1_ref", nil, &err) : nil;
    id<MTLComputePipelineState> pso_up_ref    = (ref_lib && comp) ? host_msl_cps_simd(comp, ref_lib, @"fg_me_upsample_m0_ref", nil, &err) : nil;
    MTL4ArgumentTableDescriptor *ad = [MTL4ArgumentTableDescriptor new];
    ad.maxTextureBindCount = 6; ad.maxSamplerStateBindCount = 1; ad.maxBufferBindCount = 4; ad.initializeBindings = YES;
    id<MTL4ArgumentTable> at = [g_dev newArgumentTableWithDescriptor:ad error:&err];
    CHECK(pso_solve_ref != nil && pso_mpp_ref != nil && pso_up_ref != nil && at != nil,
          "Test 0b: pre-W44 reference compute pipelines compiled cleanly");

    // Test 1: fg_me_solve_l0 SRAM bilinear parity
    if (pso_solve_ref && at) {
        CHECK(test_solve_l0_parity(pso_solve_ref, at),
              "Test 1: fg_me_solve_l0 TG-SRAM bilinear parity (PSNR >= 49 dB, 0 NaNs across pan, depth-edge, >14px fallback, HUD, cut/still)");
    }

    // Test 2: fg_mpp_flow_l1 parity vs pre-W44 baseline + static-HUD early-out
    if (pso_mpp_ref && at) {
        CHECK(test_mpp_flow_parity(pso_mpp_ref, at),
              "Test 2: fg_mpp_flow_l1 64-lane head + TG-SRAM biases parity (max_abs_diff < 1e-3, 0 NaNs, static-HUD early-out)");
    }

    // Test 3: fg_me_upsample_m0 parity vs scalar reference
    if (pso_up_ref && at) {
        int ok3a = run_upsample_m0_case(pso_up_ref, at, 1920, 1080, 1920, 1080, 0, 0, 1920, 1080, 480, 270, "(3a) 1080p 2x2 fast-path");
        int ok3b = run_upsample_m0_case(pso_up_ref, at, 1920, 1080, 1373, 779, 17, 13, 1920, 1080, 480, 270, "(3b) arbitrary crop");
        int ok3c = run_upsample_m0_case(pso_up_ref, at, 622, 358, 622, 358, 0, 0, 622, 358, 468, 270, "(3c) DRS non-4:1 fallback");
        int ok3d = run_upsample_m0_case(pso_up_ref, at, 1281, 721, 1281, 721, 0, 0, 1281, 721, 320, 180, "(3d) odd dims 1281x721");
        CHECK(ok3a && ok3b && ok3c && ok3d,
              "Test 3: fg_me_upsample_m0 2x2 register-cached + uniform fast-out parity (max_abs_diff < 1e-3 across 1080p, crop, DRS, odd dims)");
    }

    // Test 4: First-frame / post-cut fg_me_pyramid history pre-warm E2E
    g_test_layer = offscreen_layer_sz(OW, OH);
    mtl_present_layer(OW, OH);
    g_dm_present_link = 1; g_link_started = 1; g_link_owns_layer = 1;
    g_delegate = [NvMetalDisplayLinkDelegate new];
    g_ts = CACurrentMediaTime() + 1.0;

    __block tex_t win_srgb = make_tex(99441, OW, OH, NVN_FORMAT_RGBA8_SRGB);
    __block tex_t dep      = make_tex(99442, OW, OH, NVN_FORMAT_DEPTH32F);
    mtl_tex_init(&win_srgb); mtl_tex_init(&dep);
    static const NSUInteger drs_rect[4] = {0, 0, DRS_W, DRS_H};

    test_game_fps = 60; test_screen_hz = 120;
    nvn_fstep_target_put(g_fps_page, 60.0f);
    g_link_hold_until = 0;
    link_sync();

    const double per60 = 1.0 / 60.0;
    void (^enqueue_frame)(float, float, const int *) = ^(float sx, float sy, const int *crop) {
        atomic_fetch_add(&g_cur_frame, 1);
        draw_e2e_scene(sx, sy, tex_mtl(&win_srgb), tex_mtl(&dep));
        id<MTLTexture> dt = tex_mtl(&dep);
        fg_depth_seen(dt, 1, 0.0);
        fg_depth_pass_end(dt, 140, drs_rect);
        uint64_t copy_ev = 0;
        present_enqueue(&win_srgb, per60, crop, &copy_ev);
        if (copy_ev) snap_commit_wait(copy_ev);
    };

    // Wait for interpolator creation
    float px = 140.0f, py = 120.0f;
    for (int k = 0; k < 2; k++) {
        enqueue_frame(px, py, NULL);
        (void)step_tick_hz(120.0); (void)step_tick_hz(120.0); settle();
    }
    for (int i = 0; i < 500 && interp_state() < 2; i++) usleep(10000);
    g_link_hold_until = 0;
    link_sync();

    // Case 4a: Force clean FG_NO_HISTORY first-frame state -> verify pyramid pre-warm fires on F(0) and host ME runs on G(1)!
    atomic_store(&g_fg_prev_ticket, 0);
    g_fg_me_prev_valid = 0; g_fg_me_m2_valid = 0; g_fg_me_prewarmed = 0;
    uint64_t nh0 = g_fg_gate.why[FG_NO_HISTORY];
    uint64_t runs0 = atomic_load(&g_fg_me_runs);
    px += 16.0f; py += 6.0f;
    enqueue_frame(px, py, NULL);
    (void)step_tick_hz(120.0); (void)step_tick_hz(120.0); settle();
    uint64_t nh1 = g_fg_gate.why[FG_NO_HISTORY];
    int pw_valid = g_fg_me_prev_valid, pw_slot = g_fg_me_prev_slot, pw_flag = g_fg_me_prewarmed, pw_m2 = g_fg_me_m2_valid;
    uint64_t runs1 = atomic_load(&g_fg_me_runs);

    // Immediately next consecutive frame G(1): MUST have use_me_mot == 1 (g_fg_me_runs increments on G(1)!)
    px += 16.0f; py += 6.0f;
    enqueue_frame(px, py, NULL);
    (void)step_tick_hz(120.0); (void)step_tick_hz(120.0); settle();
    uint64_t runs2 = atomic_load(&g_fg_me_runs);
    int m2_after_g1 = g_fg_me_m2_valid;
    printf("Test (4a) FG_NO_HISTORY pre-warm: why_nh=%llu->%llu, post_F0(valid=%d slot=%d prewarmed=%d m2=%d runs=%llu->%llu), post_G1(runs=%llu m2=%d inflight=%d gone=%d)\n",
           (unsigned long long)nh0, (unsigned long long)nh1, pw_valid, pw_slot, pw_flag, pw_m2,
           (unsigned long long)runs0, (unsigned long long)runs1, (unsigned long long)runs2, m2_after_g1, g_pq_inflight, gpu_gone());
    CHECK(nh1 == nh0 + 1 && pw_valid == 1 && pw_slot == 0 && pw_flag == 1 && pw_m2 == 0 &&
          runs1 == runs0 && runs2 == runs0 + 1 && m2_after_g1 == 1 && g_pq_inflight == 0 && !gpu_gone(),
          "Test 4a: FG_NO_HISTORY pre-warms fg_me_pyramid into slot 0 so G(1) runs host ME immediately (g_fg_me_runs +1)");

    // Case 4b: Post-cut + partial-crop FG_NO_HISTORY pre-warm -> verify zero-g_fg_in sub-crop pyramid pre-warm + G(1) host ME + fg_trim(3)
    int partial_crop[4] = {16, 12, OW - 32, OH - 24};
    // Warm interpolator for partial crop size
    for (int k = 0; k < 2; k++) {
        enqueue_frame(px, py, partial_crop);
        (void)step_tick_hz(120.0); (void)step_tick_hz(120.0); settle();
    }
    for (int i = 0; i < 500 && interp_state() < 2; i++) usleep(10000);
    // Simulate post-cut + history break
    atomic_store_explicit(&g_fg_cut_reset, 1, memory_order_relaxed);
    atomic_store(&g_fg_prev_ticket, 0);
    g_fg_me_prev_valid = 0; g_fg_me_m2_valid = 0; g_fg_me_prewarmed = 0;
    uint64_t nh2 = g_fg_gate.why[FG_NO_HISTORY];
    uint64_t runs_p0 = atomic_load(&g_fg_me_runs);
    px += 14.0f; py += 6.0f;
    enqueue_frame(px, py, partial_crop);
    (void)step_tick_hz(120.0); (void)step_tick_hz(120.0); settle();
    int ppw_ok = (g_fg_gate.why[FG_NO_HISTORY] == nh2 + 1 && g_fg_me_prev_valid == 1 && g_fg_me_prev_slot == 0 && g_fg_me_prewarmed == 1 && g_fg_in == nil);
    px += 14.0f; py += 6.0f;
    enqueue_frame(px, py, partial_crop);
    (void)step_tick_hz(120.0); (void)step_tick_hz(120.0); settle();
    uint64_t runs_p1 = atomic_load(&g_fg_me_runs);
    int g1_in_ok = (g_fg_in != nil);
    fg_trim(3, g_fence);
    int trim_ok = (g_fg_me_prewarmed == 0 && g_fg_me_prev_valid == 0 && g_fg_in == nil && g_pq_inflight == 0 && !gpu_gone());
    printf("Test (4b) post-cut partial-crop pre-warm: ppw_ok=%d g1_in_ok=%d runs=%llu->%llu trim_ok=%d\n",
           ppw_ok, g1_in_ok, (unsigned long long)runs_p0, (unsigned long long)runs_p1, trim_ok);
    CHECK(ppw_ok && g1_in_ok && runs_p1 == runs_p0 + 1 && trim_ok,
          "Test 4b: post-cut partial-crop pre-warm populates slot 0 with zero g_fg_in so G(1) runs host ME and fg_trim(3) cleans up");

    // Test 5: M4 Max 1080p GPU microbenchmarks (32-iter median before vs after)
    if (pso_solve_ref && pso_mpp_ref && pso_up_ref && at) {
        fg_me_init();
        fg_mpp_init();
        run_gpu_microbenchmarks(pso_solve_ref, pso_mpp_ref, pso_up_ref, at);
    }

    printf("t_w44_framegen_l0_sram_mpp (encoding thread %s): %d checks, %d failed\n", rec_on() ? "on" : "off", checks, failed);
    return failed != 0;
}}
