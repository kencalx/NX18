// Wave 39 Track 1: Zero-TG-Bloat FrameGen Upsample/CutGuard Fast Paths & MPP Flow Regression
// Live GPU Parity & E2E Tests.
// Verified under MTL_DEBUG_LAYER=1 (DM_NVN_ENC_THREAD=0 and 1):
//   0. fg_me_init() & fg_mpp_init() succeed with psos[3..4].maxTotalThreadsPerThreadgroup >= 64.
//   1. Bit-exactness (0 differing FP16 bits) of fg_me_upsample_mot vs offline-compiled 05f27f59 reference across:
//      - 1536x864 realistic game frame (stationary HUD/sky + uniform camera pan + depth edges) + GPU timing
//      - non-16 dense stress (cw=934, ch=538, iw=950, ih=550, w0=480, h0=270, non-zero dox/doy) at 16x16 & 8x8 TG
//      - 1:1 dense stress (320x180, w0=320, h0=180, w1=160, h1=90)
//      - downscale dense stress (cw=64, ch=64, w0=256, h0=256, w1=128, h1=128)
//      - scene-cut and stationary-frame zeroing over sentinel-prefilled output
//   2. Bit-exactness (0 differing RGBA8 bytes) of fg_me_cut_guard vs offline-compiled 05f27f59 reference across:
//      - pure calm frame (|m1| < 0.75)
//      - mixed realistic non-16 (934x538) with static HUD edges, flat static background near motion,
//        tie-break taps, border pixels, and moving scene pixels at 16x16 and 8x8 TG + GPU timing
//      - downscale stress (64x64, w0=256, w1=128)
//      - scene-cut and stationary-frame full col_raw bypass
//   3. Regression parity (mean <= 2e-3, close(<=2e-3) >= 98.5%) of fg_mpp_flow_l1 vs offline-compiled 05f27f59
//      reference on 64x40 & 234x135 (plus still zeroing) with interleaved steady-state GPU timing.
//   4. Live 60 Hz & 120 Hz ProMotion MetalFX fg_present_gen E2E verification + fg_trim(3) teardown.
#include "../nvn/nvn_mtl.m"
#include "../nvn/nvn_fstep.h"
#include "t_mtl4.h"
#include <objc/runtime.h>
#include <sys/wait.h>

int test_focus = 1, test_fullscreen, test_variable_refresh, test_game_fps = 30, test_screen_hz = 120, test_match_fps;
uint64_t test_focus_since;

static uint8_t g_fps_page[4096] __attribute__((aligned(4096)));
uint8_t *dm_fps_state = g_fps_page;   // strong override of hle_nvn.c weak dm_fps_state

static _Atomic int test_thermal, test_low_power;
int dm_thermal_now(void) { return atomic_load(&test_thermal); }
int dm_low_power_now(void) { return atomic_load(&test_low_power); }

@interface FakeLinkUpdateW39 : NSObject
@property id<CAMetalDrawable> drawable;
@property CFTimeInterval targetPresentationTimestamp;
@property CFTimeInterval targetTimestamp;
@end
@implementation FakeLinkUpdateW39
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

// Inline scalar reference kernels (pre-W39 fg_me_upsample_mot & fg_me_cut_guard)
static const char k_w39_scalar_ref_msl[] =
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"struct FgMeParams {\n"
"  uint w0, h0, iw, ih, cw, ch, dox, doy, dep_w, dep_h, rev, has_prev_m2;\n"
"  uint ml_in_stride, ml_out_stride, w1, h1;\n"
"};\n"
"struct FgMeStatRo {\n"
"  uint sum_sad, hi_cnt, total_cnt, cut, nz_cnt, pad0, pad1, pad2;\n"
"};\n"
"static inline bool fg_stat_is_cut(uint tot, uint sum, uint hi) {\n"
"  if (tot == 0u) return false;\n"
"  float inv_tot = 1.0f / float(tot);\n"
"  float mean_sad = float(sum) * (inv_tot * (1.0f / 256.0f));\n"
"  float hi_frac = float(hi) * inv_tot;\n"
"  return mean_sad > 0.18f && hi_frac > 0.55f;\n"
"}\n"
"static inline bool fg_stat_is_still(uint tot, uint sum, uint hi, uint nz) {\n"
"  return tot > 0u && hi == 0u && nz == 0u && (float(sum) <= float(tot) * (0.003f * 256.0f));\n"
"}\n"
"template <access A>\n"
"static inline void fg_load3x3(texture2d<half, A> tex, int2 p, int w, int h,\n"
"                              thread half3 &r0, thread half3 &r1, thread half3 &r2) {\n"
"  uint x0 = uint(clamp(p.x - 1, 0, w - 1));\n"
"  uint x1 = uint(clamp(p.x,     0, w - 1));\n"
"  uint x2 = uint(clamp(p.x + 1, 0, w - 1));\n"
"  uint y0 = uint(clamp(p.y - 1, 0, h - 1));\n"
"  uint y1 = uint(clamp(p.y,     0, h - 1));\n"
"  uint y2 = uint(clamp(p.y + 1, 0, h - 1));\n"
"  r0 = half3(tex.read(uint2(x0, y0)).x, tex.read(uint2(x1, y0)).x, tex.read(uint2(x2, y0)).x);\n"
"  r1 = half3(tex.read(uint2(x0, y1)).x, tex.read(uint2(x1, y1)).x, tex.read(uint2(x2, y1)).x);\n"
"  r2 = half3(tex.read(uint2(x0, y2)).x, tex.read(uint2(x1, y2)).x, tex.read(uint2(x2, y2)).x);\n"
"}\n"
"static inline void fg_load3x3_reuse_center(texture2d<half, access::read> tex, int2 p, int w, int h, half center,\n"
"                                           thread half3 &r0, thread half3 &r1, thread half3 &r2) {\n"
"  uint x0 = uint(clamp(p.x - 1, 0, w - 1));\n"
"  uint x1 = uint(clamp(p.x,     0, w - 1));\n"
"  uint x2 = uint(clamp(p.x + 1, 0, w - 1));\n"
"  uint y0 = uint(clamp(p.y - 1, 0, h - 1));\n"
"  uint y1 = uint(clamp(p.y,     0, h - 1));\n"
"  uint y2 = uint(clamp(p.y + 1, 0, h - 1));\n"
"  r0 = half3(tex.read(uint2(x0, y0)).x, tex.read(uint2(x1, y0)).x, tex.read(uint2(x2, y0)).x);\n"
"  r1 = half3(tex.read(uint2(x0, y1)).x, center,                    tex.read(uint2(x2, y1)).x);\n"
"  r2 = half3(tex.read(uint2(x0, y2)).x, tex.read(uint2(x1, y2)).x, tex.read(uint2(x2, y2)).x);\n"
"}\n"
"static inline void fg_cut_tap(texture2d<half, access::read> m1, int qx, int qy,\n"
"                              thread float &best_mag, thread float2 &bg_v) {\n"
"  float2 mv = float2(m1.read(uint2(uint(qx), uint(qy))).xy);\n"
"  float mag = fabs(mv.x) + fabs(mv.y);\n"
"  if (mag > best_mag) { best_mag = mag; bg_v = mv; }\n"
"}\n"
"template <access A>\n"
"static inline float fg_sad3x3_cached(half3 r0, half3 r1, half3 r2,\n"
"                                     texture2d<half, A> prev, int2 p, int w, int h) {\n"
"  half3 p0, p1, p2;\n"
"  fg_load3x3(prev, p, w, h, p0, p1, p2);\n"
"  half3 d = abs(r0 - p0) + abs(r1 - p1) + abs(r2 - p2);\n"
"  return float(d.x + d.y + d.z) * (1.0f / 9.0f);\n"
"}\n"
"kernel void fg_me_upsample_mot_ref(\n"
"    texture2d<half, access::read> cur_l0 [[texture(0)]],\n"
"    texture2d<half, access::read> prev_l0 [[texture(1)]],\n"
"    texture2d<half, access::read> m1 [[texture(2)]],\n"
"    depth2d<float, access::read> dep [[texture(3)]],\n"
"    texture2d<half, access::write> mot [[texture(4)]],\n"
"    constant FgMeParams &p [[buffer(0)]],\n"
"    device const FgMeStatRo *stat [[buffer(1)]],\n"
"    uint2 gid [[thread_position_in_grid]]) {\n"
"  if (gid.x >= p.iw || gid.y >= p.ih) return;\n"
"  bool is_cut = fg_stat_is_cut(stat->total_cnt, stat->sum_sad, stat->hi_cnt);\n"
"  bool is_still = fg_stat_is_still(stat->total_cnt, stat->sum_sad, stat->hi_cnt, stat->nz_cnt);\n"
"  if (is_cut || is_still || gid.x >= p.cw || gid.y >= p.ch) { mot.write(half4(0.0h), gid); return; }\n"
"  float u = (float(gid.x) + 0.5f) / float(p.cw);\n"
"  float v = (float(gid.y) + 0.5f) / float(p.ch);\n"
"  int w0 = int(p.w0), h0 = int(p.h0);\n"
"  int w1 = int(m1.get_width()), h1 = int(m1.get_height());\n"
"  int2 c0 = int2(clamp(int(u * float(w0)), 0, w0 - 1), clamp(int(v * float(h0)), 0, h0 - 1));\n"
"  int2 c1 = int2(clamp(int(u * float(w1)), 0, w1 - 1), clamp(int(v * float(h1)), 0, h1 - 1));\n"
"  int dx_here = int(min(p.dox + gid.x, p.dep_w - 1u));\n"
"  int dy_here = int(min(p.doy + gid.y, p.dep_h - 1u));\n"
"  float z_here = dep.read(uint2(dx_here, dy_here));\n"
"  float2 s10 = float2(float(w0) / float(w1), float(h0) / float(h1));\n"
"  int dstep_x = max(1, int(p.cw / max(1u, uint(w1))));\n"
"  int dstep_y = max(1, int(p.ch / max(1u, uint(h1))));\n"
"  half3 r0, r1, r2;\n"
"  fg_load3x3(cur_l0, c0, w0, h0, r0, r1, r2);\n"
"  half3 p0, p1, p2;\n"
"  fg_load3x3(prev_l0, c0, w0, h0, p0, p1, p2);\n"
"  half3 a0 = abs(r0 - p0), a1 = abs(r1 - p1), a2 = abs(r2 - p2);\n"
"  half3 d0_sum = a0 + a1 + a2;\n"
"  float2 best_v = float2(0.0f);\n"
"  float best_cost = float(d0_sum.x + d0_sum.y + d0_sum.z) * (1.0f / 9.0f);\n"
"  float raw_zero = best_cost;\n"
"  float dc0 = float(a1.y);\n"
"  half rmax = max(max(r0.x, max(r0.y, r0.z)), max(max(r1.x, max(r1.y, r1.z)), max(r2.x, max(r2.y, r2.z))));\n"
"  half rmin = min(min(r0.x, min(r0.y, r0.z)), min(min(r1.x, min(r1.y, r1.z)), min(r2.x, min(r2.y, r2.z))));\n"
"  float contrast = float(rmax - rmin);\n"
"  const half thr = half(0.008f);\n"
"  uint static_cnt = uint(a0.x <= thr) + uint(a0.y <= thr) + uint(a0.z <= thr)\n"
"                  + uint(a1.x <= thr) + uint(a1.y <= thr) + uint(a1.z <= thr)\n"
"                  + uint(a2.x <= thr) + uint(a2.y <= thr) + uint(a2.z <= thr);\n"
"  const int2 nbs[5] = { int2(0, 0), int2(-1, 0), int2(1, 0), int2(0, -1), int2(0, 1) };\n"
"  int2 seen_d0[5];\n"
"  float seen_raw[5];\n"
"  int n_d0 = 0;\n"
"  for (int k = 0; k < 5; k++) {\n"
"    int2 q1 = clamp(c1 + nbs[k], int2(0), int2(w1 - 1, h1 - 1));\n"
"    float2 cand = float2(m1.read(uint2(q1)).xy);\n"
"    float m_pen = 0.001f * (fabs(cand.x) + fabs(cand.y));\n"
"    if ((cand.x == 0.0f && cand.y == 0.0f) || m_pen >= best_cost) continue;\n"
"    float dz = 0.0f;\n"
"    if (k != 0) {\n"
"      int dpx = clamp(dx_here + nbs[k].x * dstep_x, 0, int(p.dep_w) - 1);\n"
"      int dpy = clamp(dy_here + nbs[k].y * dstep_y, 0, int(p.dep_h) - 1);\n"
"      dz = fabs(z_here - dep.read(uint2(dpx, dpy)));\n"
"    }\n"
"    float z_pen = (dz > 0.015f) ? (0.35f + dz * 2.0f) : 0.0f;\n"
"    float pen = z_pen + m_pen;\n"
"    if (pen >= best_cost) continue;\n"
"    int2 d0 = int2(round(cand * s10));\n"
"    float raw;\n"
"    if (d0.x == 0 && d0.y == 0) {\n"
"      raw = raw_zero;\n"
"    } else {\n"
"      bool hit = false;\n"
"      for (int m = 0; m < n_d0; m++) {\n"
"        if (seen_d0[m].x == d0.x && seen_d0[m].y == d0.y) { raw = seen_raw[m]; hit = true; break; }\n"
"      }\n"
"      if (!hit) {\n"
"        raw = fg_sad3x3_cached(r0, r1, r2, prev_l0, c0 + d0, w0, h0);\n"
"        seen_d0[n_d0] = d0;\n"
"        seen_raw[n_d0] = raw;\n"
"        n_d0++;\n"
"      }\n"
"    }\n"
"    float cost = raw + pen;\n"
"    if (cost < best_cost) { best_cost = cost; best_v = cand; }\n"
"  }\n"
"  if ((best_v.x != 0.0f || best_v.y != 0.0f) && dc0 <= 0.006f && contrast >= 0.18f && static_cnt >= 4u) {\n"
"    int2 d_best = int2(round(best_v * s10));\n"
"    int2 sp = clamp(c0 + d_best, int2(0), int2(w0 - 1, h0 - 1));\n"
"    half p_sp = (sp.x == c0.x && sp.y == c0.y) ? p1.y : prev_l0.read(uint2(sp)).x;\n"
"    float dc_shift = fabs(float(r1.y - p_sp));\n"
"    if (dc_shift > dc0 + 0.04f) best_v = float2(0.0f);\n"
"  }\n"
"  float sx = float(p.cw) / float(w1), sy = float(p.ch) / float(h1);\n"
"  float vx = clamp(best_v.x * sx, -float(p.cw) * 0.25f, float(p.cw) * 0.25f);\n"
"  float vy = clamp(best_v.y * sy, -float(p.ch) * 0.25f, float(p.ch) * 0.25f);\n"
"  mot.write(half4(half(vx), half(vy), 0.0h, 0.0h), gid);\n"
"}\n"
"kernel void fg_me_cut_guard_ref(\n"
"    texture2d<float, access::read> col_raw [[texture(0)]],\n"
"    texture2d<float, access::write> out_raw [[texture(1)]],\n"
"    texture2d<half, access::read> cur_l0 [[texture(2)]],\n"
"    texture2d<half, access::read> prev_l0 [[texture(3)]],\n"
"    texture2d<half, access::read> m1 [[texture(4)]],\n"
"    device const FgMeStatRo *stat [[buffer(0)]],\n"
"    uint2 gid [[thread_position_in_grid]]) {\n"
"  uint ow = out_raw.get_width(), oh = out_raw.get_height();\n"
"  if (gid.x >= ow || gid.y >= oh) return;\n"
"  if (fg_stat_is_cut(stat->total_cnt, stat->sum_sad, stat->hi_cnt) ||\n"
"      fg_stat_is_still(stat->total_cnt, stat->sum_sad, stat->hi_cnt, stat->nz_cnt)) {\n"
"    out_raw.write(col_raw.read(gid), gid);\n"
"    return;\n"
"  }\n"
"  float u = (float(gid.x) + 0.5f) / float(ow);\n"
"  float v = (float(gid.y) + 0.5f) / float(oh);\n"
"  int w0 = int(cur_l0.get_width()), h0 = int(cur_l0.get_height());\n"
"  int w1 = int(m1.get_width()), h1 = int(m1.get_height());\n"
"  int2 c0 = int2(clamp(int(u * float(w0)), 0, w0 - 1), clamp(int(v * float(h0)), 0, h0 - 1));\n"
"  half rc = cur_l0.read(uint2(c0)).x;\n"
"  half pc = prev_l0.read(uint2(c0)).x;\n"
"  float dc0 = fabs(float(rc - pc));\n"
"  if (dc0 > 0.006f) return;\n"
"  int2 c1 = int2(clamp(int(u * float(w1)), 0, w1 - 1), clamp(int(v * float(h1)), 0, h1 - 1));\n"
"  float best_mag = 0.0f;\n"
"  float2 bg_v = float2(0.0f);\n"
"  int xm1 = max(0, c1.x - 1), xp1 = min(w1 - 1, c1.x + 1);\n"
"  int ym1 = max(0, c1.y - 1), yp1 = min(h1 - 1, c1.y + 1);\n"
"  int xm3 = max(0, c1.x - 3), xp3 = min(w1 - 1, c1.x + 3);\n"
"  int ym3 = max(0, c1.y - 3), yp3 = min(h1 - 1, c1.y + 3);\n"
"  fg_cut_tap(m1, c1.x, c1.y, best_mag, bg_v);\n"
"  if (c1.x > 0)      fg_cut_tap(m1, xm1,  c1.y, best_mag, bg_v);\n"
"  if (c1.x < w1 - 1) fg_cut_tap(m1, xp1,  c1.y, best_mag, bg_v);\n"
"  if (c1.y > 0)      fg_cut_tap(m1, c1.x, ym1,  best_mag, bg_v);\n"
"  if (c1.y < h1 - 1) fg_cut_tap(m1, c1.x, yp1,  best_mag, bg_v);\n"
"  if (xm3 != xm1)    fg_cut_tap(m1, xm3,  c1.y, best_mag, bg_v);\n"
"  if (xp3 != xp1)    fg_cut_tap(m1, xp3,  c1.y, best_mag, bg_v);\n"
"  if (ym3 != ym1)    fg_cut_tap(m1, c1.x, ym3,  best_mag, bg_v);\n"
"  if (yp3 != yp1)    fg_cut_tap(m1, c1.x, yp3,  best_mag, bg_v);\n"
"  if (best_mag < 0.75f) return;\n"
"  half3 r0, r1, r2;\n"
"  fg_load3x3_reuse_center(cur_l0, c0, w0, h0, rc, r0, r1, r2);\n"
"  half rmax = max(max(r0.x, max(r0.y, r0.z)), max(max(r1.x, max(r1.y, r1.z)), max(r2.x, max(r2.y, r2.z))));\n"
"  half rmin = min(min(r0.x, min(r0.y, r0.z)), min(min(r1.x, min(r1.y, r1.z)), min(r2.x, min(r2.y, r2.z))));\n"
"  if (float(rmax - rmin) < 0.18f) return;\n"
"  half3 p0, p1, p2;\n"
"  fg_load3x3_reuse_center(prev_l0, c0, w0, h0, pc, p0, p1, p2);\n"
"  half3 a0 = abs(r0 - p0), a1 = abs(r1 - p1), a2 = abs(r2 - p2);\n"
"  const half thr = half(0.008f);\n"
"  uint static_cnt = uint(a0.x <= thr) + uint(a0.y <= thr) + uint(a0.z <= thr)\n"
"                  + uint(a1.x <= thr) + uint(a1.y <= thr) + uint(a1.z <= thr)\n"
"                  + uint(a2.x <= thr) + uint(a2.y <= thr) + uint(a2.z <= thr);\n"
"  if (static_cnt < 3u) return;\n"
"  float2 s10 = float2(float(w0) / float(w1), float(h0) / float(h1));\n"
"  int2 d_bg = int2(round(bg_v * s10));\n"
"  int2 sp = clamp(c0 + d_bg, int2(0), int2(w0 - 1, h0 - 1));\n"
"  half p_sp = (sp.x == c0.x && sp.y == c0.y) ? pc : prev_l0.read(uint2(sp)).x;\n"
"  float dc_shift = fabs(float(rc - p_sp));\n"
"  if (dc_shift > dc0 + 0.04f) {\n"
"    out_raw.write(col_raw.read(gid), gid);\n"
"  }\n"
"}\n";

// Pre-W39 64-thread MPP flow reference kernels (for Test 3 GPU-vs-GPU parity & timing)
static const char k_w39_mpp_ref_msl[] =
"#include <metal_stdlib>\n"
"#include <MetalPerformancePrimitives/MetalPerformancePrimitives.h>\n"
"#include <MetalPerformancePrimitives/MPPTensorOpsConvolution2d.h>\n"
"using namespace metal;\n"
"struct FgMeParams {\n"
"  uint w0, h0, iw, ih, cw, ch, dox, doy, dep_w, dep_h, rev, has_prev_m2;\n"
"  uint ml_in_stride, ml_out_stride, w1, h1;\n"
"};\n"
"struct FgMeStatRo {\n"
"  uint sum_sad, hi_cnt, total_cnt, cut, nz_cnt, pad0, pad1, pad2;\n"
"};\n"
"static inline bool fg_stat_is_cut(uint tot, uint sum, uint hi) {\n"
"  if (tot == 0u) return false;\n"
"  float inv_tot = 1.0f / float(tot);\n"
"  return float(sum) * (inv_tot * (1.0f / 256.0f)) > 0.18f && float(hi) * inv_tot > 0.55f;\n"
"}\n"
"static inline bool fg_stat_is_still(uint tot, uint sum, uint hi, uint nz) {\n"
"  return tot > 0u && hi == 0u && nz == 0u && (float(sum) <= float(tot) * (0.003f * 256.0f));\n"
"}\n"
"static inline float fg_sad3x3_sample(\n"
"    half3 r0, half3 r1, half3 r2,\n"
"    texture2d<half, access::sample> prev, sampler samp,\n"
"    float2 p, float2 inv_sz) {\n"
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
"  return float(d.x + d.y + d.z) * (1.0f / 9.0f);\n"
"}\n"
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
"    uint li [[thread_index_in_threadgroup]]) {\n"
"  int iw1 = int(p.w1), ih1 = int(p.h1);\n"
"  int tx0 = int(tg.x) * 8, ty0 = int(tg.y) * 8;\n"
"  if (fg_stat_is_cut(stat->total_cnt, stat->sum_sad, stat->hi_cnt) ||\n"
"      fg_stat_is_still(stat->total_cnt, stat->sum_sad, stat->hi_cnt, stat->nz_cnt)) {\n"
"    if (li < 64u) {\n"
"      int gx = tx0 + int(li & 7u), gy = ty0 + int(li >> 3u);\n"
"      if (gx < iw1 && gy < ih1) m1_out.write(half4(0.0h), uint2(uint(gx), uint(gy)));\n"
"    }\n"
"    return;\n"
"  }\n"
"  threadgroup half tg_luma[16][16];\n"
"  threadgroup half in_tg[14 * 16 * 6];\n"
"  threadgroup half h1_tg[12 * 16 * 16];\n"
"  threadgroup half h2_tg[8 * 8 * 16];\n"
"  for (uint idx = li; idx < 256u; idx += 128u) {\n"
"    uint ly = idx >> 4u, lx = idx & 15u;\n"
"    uint sx = uint(clamp(tx0 - 4 + int(lx), 0, iw1 - 1));\n"
"    uint sy = uint(clamp(ty0 - 4 + int(ly), 0, ih1 - 1));\n"
"    tg_luma[ly][lx] = cur_l1.read(uint2(sx, sy)).x;\n"
"  }\n"
"  threadgroup_barrier(mem_flags::mem_threadgroup);\n"
"  float2 inv_sz = float2(1.0f / float(p.w1), 1.0f / float(p.h1));\n"
"  for (uint idx = li; idx < 14u * 16u; idx += 128u) {\n"
"    uint ly = idx >> 4u, lx = idx & 15u;\n"
"    int gx = tx0 - 3 + int(lx), gy = ty0 - 3 + int(ly);\n"
"    uint base = idx * 6u;\n"
"    if (lx < 14u && gx >= 0 && gx < iw1 && gy >= 0 && gy < ih1) {\n"
"      half cur = tg_luma[ly + 1u][lx + 1u];\n"
"      float2 mv = float2(m1_in.read(uint2(uint(gx), uint(gy))).xy);\n"
"      float2 uv_warp = clamp((float2(float(gx), float(gy)) + 0.5f + mv) * inv_sz, float2(0.0f), float2(1.0f));\n"
"      half warp_diff = half(float(prev_l1.sample(samp, uv_warp, level(0)).x) - float(cur));\n"
"      half gx_v = half(0.5f * (float(tg_luma[ly + 1u][lx + 2u]) - float(tg_luma[ly + 1u][lx])));\n"
"      half gy_v = half(0.5f * (float(tg_luma[ly + 2u][lx + 1u]) - float(tg_luma[ly][lx + 1u])));\n"
"      in_tg[base + 0u] = cur; in_tg[base + 1u] = warp_diff;\n"
"      in_tg[base + 2u] = gx_v; in_tg[base + 3u] = gy_v;\n"
"      in_tg[base + 4u] = half(mv.x * (1.0f / 16.0f)); in_tg[base + 5u] = half(mv.y * (1.0f / 16.0f));\n"
"    } else {\n"
"      for (uint k = 0u; k < 6u; k++) in_tg[base + k] = 0.0h;\n"
"    }\n"
"  }\n"
"  threadgroup_barrier(mem_flags::mem_threadgroup);\n"
"  auto t_in = tensor<threadgroup half, dextents<int, 4>, tensor_inline>(in_tg, dextents<int, 4>(6, 16, 14, 1));\n"
"  auto t_w1 = tensor<device half, dextents<int, 4>, tensor_inline>(w_buf, dextents<int, 4>(16, 6, 3, 3));\n"
"  auto t_h1 = tensor<threadgroup half, dextents<int, 4>, tensor_inline>(h1_tg, dextents<int, 4>(16, 16, 12, 1));\n"
"  constexpr auto desc1 = mpp::tensor_ops::convolution2d_descriptor(\n"
"      int4(16, 16, 12, 1), int4(6, 16, 14, 1), int2(3, 3),\n"
"      mpp::tensor_ops::convolution2d_activation_layout::nhwc,\n"
"      mpp::tensor_ops::convolution2d_weights_layout::hwio,\n"
"      int2(1, 1), int2(1, 1), 1, true, mpp::tensor_ops::convolution2d_descriptor::mode::multiply);\n"
"  mpp::tensor_ops::convolution2d<desc1, execution_simdgroups<4>> op1;\n"
"  op1.set_offsets(int2(1, 1));\n"
"  op1.run(t_in, t_w1, t_h1);\n"
"  threadgroup_barrier(mem_flags::mem_threadgroup);\n"
"  for (uint idx = li; idx < 12u * 16u * 16u; idx += 128u) {\n"
"    uint p_idx = idx >> 4u, ch = idx & 15u, ly = p_idx >> 4u, lx = p_idx & 15u;\n"
"    int gx = tx0 - 2 + int(lx), gy = ty0 - 2 + int(ly);\n"
"    if (lx < 12u && gx >= 0 && gx < iw1 && gy >= 0 && gy < ih1) {\n"
"      float v = float(h1_tg[idx]) + float(w_buf[864u + ch]);\n"
"      h1_tg[idx] = half(v / (1.0f + exp(-v)));\n"
"    } else {\n"
"      h1_tg[idx] = 0.0h;\n"
"    }\n"
"  }\n"
"  threadgroup_barrier(mem_flags::mem_threadgroup);\n"
"  auto t_w2 = tensor<device half, dextents<int, 4>, tensor_inline>(w_buf + 880u, dextents<int, 4>(16, 16, 3, 3));\n"
"  auto t_h2 = tensor<threadgroup half, dextents<int, 4>, tensor_inline>(h2_tg, dextents<int, 4>(16, 8, 8, 1));\n"
"  constexpr auto desc2 = mpp::tensor_ops::convolution2d_descriptor(\n"
"      int4(16, 8, 8, 1), int4(16, 16, 12, 1), int2(3, 3),\n"
"      mpp::tensor_ops::convolution2d_activation_layout::nhwc,\n"
"      mpp::tensor_ops::convolution2d_weights_layout::hwio,\n"
"      int2(1, 1), int2(2, 2), 1, true, mpp::tensor_ops::convolution2d_descriptor::mode::multiply);\n"
"  mpp::tensor_ops::convolution2d<desc2, execution_simdgroups<4>> op2;\n"
"  op2.set_offsets(int2(2, 2));\n"
"  op2.run(t_h1, t_w2, t_h2);\n"
"  threadgroup_barrier(mem_flags::mem_threadgroup);\n"
"  if (li >= 64u) return;\n"
"  uint lx = li & 7u, ly = li >> 3u;\n"
"  int gx = tx0 + int(lx), gy = ty0 + int(ly);\n"
"  if (gx >= iw1 || gy >= ih1) return;\n"
"  uint2 gp = uint2(uint(gx), uint(gy));\n"
"  float2 v_bm = float2(m1_in.read(gp).xy);\n"
"  half3 r0 = half3(tg_luma[ly + 3u][lx + 3u], tg_luma[ly + 3u][lx + 4u], tg_luma[ly + 3u][lx + 5u]);\n"
"  half3 r1 = half3(tg_luma[ly + 4u][lx + 3u], tg_luma[ly + 4u][lx + 4u], tg_luma[ly + 4u][lx + 5u]);\n"
"  half3 r2 = half3(tg_luma[ly + 5u][lx + 3u], tg_luma[ly + 5u][lx + 4u], tg_luma[ly + 5u][lx + 5u]);\n"
"  half pc = prev_l1.read(gp).x;\n"
"  float dc0 = fabs(float(r1.y - pc));\n"
"  half rmax = max(max(r0.x, max(r0.y, r0.z)), max(max(r1.x, max(r1.y, r1.z)), max(r2.x, max(r2.y, r2.z))));\n"
"  half rmin = min(min(r0.x, min(r0.y, r0.z)), min(min(r1.x, min(r1.y, r1.z)), min(r2.x, min(r2.y, r2.z))));\n"
"  float contrast = float(rmax - rmin);\n"
"  if (dc0 <= 0.006f && contrast >= 0.18f) {\n"
"    m1_out.write(half4(half(v_bm.x), half(v_bm.y), 0.0h, 0.0h), gp);\n"
"    return;\n"
"  }\n"
"  uint hbase = li * 16u;\n"
"  float dvx = float(w_buf[3248u]);\n"
"  float dvy = float(w_buf[3249u]);\n"
"  float raw_conf = float(w_buf[3250u]);\n"
"  for (uint ci = 0u; ci < 16u; ci++) {\n"
"    float h = float(h2_tg[hbase + ci]) + float(w_buf[3184u + ci]);\n"
"    float a = h / (1.0f + exp(-h));\n"
"    dvx      += a * float(w_buf[3200u + ci]);\n"
"    dvy      += a * float(w_buf[3216u + ci]);\n"
"    raw_conf += a * float(w_buf[3232u + ci]);\n"
"  }\n"
"  if (!isfinite(dvx) || !isfinite(dvy) || !isfinite(raw_conf)) {\n"
"    m1_out.write(half4(half(v_bm.x), half(v_bm.y), 0.0h, 0.0h), gp);\n"
"    return;\n"
"  }\n"
"  float conf = 1.0f / (1.0f + exp(-clamp(raw_conf, -8.0f, 8.0f)));\n"
"  float2 dv = clamp(float2(dvx, dvy), float2(-1.5f), float2(1.5f)) * conf;\n"
"  if (fabs(dv.x) + fabs(dv.y) < 0.03f) {\n"
"    m1_out.write(half4(half(v_bm.x), half(v_bm.y), 0.0h, 0.0h), gp);\n"
"    return;\n"
"  }\n"
"  float2 v_ml = v_bm + dv;\n"
"  float err_bm = fg_sad3x3_sample(r0, r1, r2, prev_l1, samp, float2(float(gx), float(gy)) + v_bm, inv_sz);\n"
"  float err_ml = fg_sad3x3_sample(r0, r1, r2, prev_l1, samp, float2(float(gx), float(gy)) + v_ml, inv_sz);\n"
"  float tol = (contrast < 0.03f) ? 0.004f : 0.0f;\n"
"  float2 v_final = (err_ml <= err_bm + tol) ? v_ml : v_bm;\n"
"  m1_out.write(half4(half(v_final.x), half(v_final.y), 0.0h, 0.0h), gp);\n"
"}\n";

// Compile reference MSL offline with the exact same xcrun metal flags as dm/gfx/tools/host_msl.py
static id<MTLLibrary> compile_msl_offline(const char *src, const char *tag) {
    char tmpl[256];
    snprintf(tmpl, sizeof tmpl, "%s/t_w39_ref_%s_XXXXXX", getenv("TMPDIR") ?: "/tmp", tag);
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

static id<MTLTexture> make_priv_tex(MTLPixelFormat pf, NSUInteger w, NSUInteger h, MTLTextureUsage usage) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:pf width:w height:h mipmapped:NO];
    d.storageMode = MTLStorageModePrivate;
    d.usage = usage;
    return [g_dev newTextureWithDescriptor:d];
}

// Fill synthetic L0/M1/depth data: realistic_mode=1 models a real game frame (stationary sky/HUD bands +
// uniform camera-pan / moving-object plaques + depth-discontinuity silhouettes), while realistic_mode=0
// stresses every per-block branch, large/small shift, and border clamp.
static void fill_upsample_inputs(uint8_t *cur0, uint8_t *prev0, __fp16 *m1, float *dep,
                                 NSUInteger w0, NSUInteger h0, NSUInteger w1, NSUInteger h1,
                                 NSUInteger dep_w, NSUInteger dep_h, NSUInteger dox, NSUInteger doy,
                                 int realistic_mode) {
    for (NSUInteger y = 0; y < h0; y++) {
        for (NSUInteger x = 0; x < w0; x++) {
            float fx = (float)x, fy = (float)y;
            int hud_core = ((x >= 2 && x < 7 && y >= 2 && y < 7) || (x >= w0 / 3 && x < w0 / 3 + 8 && y >= h0 / 3 && y < h0 / 3 + 8));
            int hud_ring = !hud_core && ((x < 10 && y < 10) || (x + 2 >= w0 / 3 && x < w0 / 3 + 10 && y + 2 >= h0 / 3 && y < h0 / 3 + 10));
            float lc, lp;
            if (hud_core) {
                lc = lp = 0.97f;
            } else if (hud_ring) {
                lc = lp = 0.04f;
            } else if (realistic_mode && (y < h0 / 5 || y >= h0 * 9 / 10)) {
                lc = lp = 0.25f + 0.10f * sinf(fx * 0.11f);
            } else {
                float sx = (x < w0 / 2) ? 2.0f : -6.0f;
                float sy = (x < w0 / 2) ? -1.0f : 4.0f;
                lc = 0.50f + 0.28f * sinf(fx * 0.27f + fy * 0.13f) + 0.18f * cosf(fx * 0.41f - fy * 0.31f);
                lp = 0.50f + 0.28f * sinf((fx + sx) * 0.27f + (fy + sy) * 0.13f) + 0.18f * cosf((fx + sx) * 0.41f - (fy + sy) * 0.31f);
            }
            cur0[y * w0 + x] = (uint8_t)(fminf(fmaxf(lc, 0.0f), 1.0f) * 255.0f);
            prev0[y * w0 + x] = (uint8_t)(fminf(fmaxf(lp, 0.0f), 1.0f) * 255.0f);
        }
    }
    for (NSUInteger y = 0; y < h1; y++) {
        for (NSUInteger x = 0; x < w1; x++) {
            float vx = 0.0f, vy = 0.0f;
            if (realistic_mode) {
                // Stationary sky/HUD top & bottom bands + large uniform camera-pan / object interior plaques
                if (y < h1 / 5 || y >= h1 * 9 / 10) {
                    vx = 0.0f; vy = 0.0f;
                } else if (x >= w1 / 4 && x < w1 / 2 && y >= h1 / 4 && y < h1 * 3 / 4) {
                    vx = 1.0f; vy = -0.5f;   // uniform foreground object
                } else {
                    vx = -3.0f; vy = 2.0f;   // uniform camera pan background
                }
            } else {
                if ((x + y) % 17 == 0) {
                    vx = 0.0f; vy = 0.0f;
                } else if (x < w1 / 2) {
                    vx = 1.0f + 0.25f * sinf((float)x * 0.3f);
                    vy = -0.5f + 0.25f * cosf((float)y * 0.3f);
                } else {
                    vx = -4.5f - (float)(x % 3);
                    vy = 3.5f + (float)(y % 3);
                }
                if (x == 0 || y == 0) { vx = -2.0f; vy = -2.0f; }
                if (x + 1 == w1 || y + 1 == h1) { vx = 2.5f; vy = 2.5f; }
            }
            m1[2 * (y * w1 + x) + 0] = (__fp16)vx;
            m1[2 * (y * w1 + x) + 1] = (__fp16)vy;
        }
    }
    for (NSUInteger y = 0; y < dep_h; y++) {
        for (NSUInteger x = 0; x < dep_w; x++) {
            NSUInteger rx = (x >= dox) ? (x - dox) : 0;
            NSUInteger ry = (y >= doy) ? (y - doy) : 0;
            int fg = (rx >= dep_w / 4 && rx < dep_w / 2 && ry >= dep_h / 4 && ry < dep_h * 3 / 4);
            dep[y * dep_w + x] = fg ? 0.65f : 0.10f;
        }
    }
}

static int run_upsample_case(id<MTLComputePipelineState> pso_ref, id<MTL4ArgumentTable> at,
                             NSUInteger cw, NSUInteger ch, NSUInteger iw, NSUInteger ih,
                             NSUInteger w0, NSUInteger h0, NSUInteger dox, NSUInteger doy,
                             NSUInteger tg_w, NSUInteger tg_h,
                             fg_me_stat st, int realistic_mode, int do_bench, const char *tag) {
    NSUInteger w1 = w0 / 2, h1 = h0 / 2;
    NSUInteger dep_w = iw + dox + 4, dep_h = ih + doy + 4;
    id<MTLTexture> cur_l0 = make_priv_tex(MTLPixelFormatR8Unorm, w0, h0, MTLTextureUsageShaderRead);
    id<MTLTexture> prev_l0 = make_priv_tex(MTLPixelFormatR8Unorm, w0, h0, MTLTextureUsageShaderRead);
    id<MTLTexture> m1 = make_priv_tex(MTLPixelFormatRG16Float, w1, h1, MTLTextureUsageShaderRead);
    id<MTLTexture> dep = make_priv_tex(MTLPixelFormatDepth32Float, dep_w, dep_h, MTLTextureUsageShaderRead);
    id<MTLTexture> mot_w39 = make_priv_tex(MTLPixelFormatRG16Float, iw, ih, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
    id<MTLTexture> mot_ref = make_priv_tex(MTLPixelFormatRG16Float, iw, ih, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);

    uint8_t *cur0_cpu = malloc(w0 * h0);
    uint8_t *prev0_cpu = malloc(w0 * h0);
    __fp16 *m1_cpu = malloc(w1 * h1 * 4);
    float *dep_cpu = malloc(dep_w * dep_h * sizeof(float));
    __fp16 *sentinel = malloc(iw * ih * 4);
    for (NSUInteger i = 0; i < iw * ih; i++) {
        sentinel[2 * i + 0] = (__fp16)7.5f;
        sentinel[2 * i + 1] = (__fp16)(-3.25f);
    }
    fill_upsample_inputs(cur0_cpu, prev0_cpu, m1_cpu, dep_cpu, w0, h0, w1, h1, dep_w, dep_h, dox, doy, realistic_mode);
    upload_tex(cur_l0, cur0_cpu, 1);
    upload_tex(prev_l0, prev0_cpu, 1);
    upload_tex(m1, m1_cpu, 4);
    upload_tex(dep, dep_cpu, 4);
    upload_tex(mot_w39, sentinel, 4);
    upload_tex(mot_ref, sentinel, 4);

    id<MTLBuffer> b_u = [g_dev newBufferWithLength:256 options:MTLResourceStorageModeShared];
    id<MTLBuffer> b_stat = [g_dev newBufferWithLength:sizeof(fg_me_stat) options:MTLResourceStorageModeShared];
    *(fg_me_stat *)b_stat.contents = st;
    *(fg_me_params *)b_u.contents = (fg_me_params){
        .w0 = (uint32_t)w0, .h0 = (uint32_t)h0,
        .iw = (uint32_t)iw, .ih = (uint32_t)ih,
        .cw = (uint32_t)cw, .ch = (uint32_t)ch,
        .dox = (uint32_t)dox, .doy = (uint32_t)doy,
        .dep_w = (uint32_t)dep_w, .dep_h = (uint32_t)dep_h,
        .rev = 0, .has_prev_m2 = 0,
        .ml_in_stride = 0, .ml_out_stride = 0,
        .w1 = (uint32_t)w1, .h1 = (uint32_t)h1,
    };

    void (^run_one)(id<MTLComputePipelineState>, id<MTLTexture>, NSUInteger, NSUInteger) =
        ^(id<MTLComputePipelineState> pso, id<MTLTexture> mot_dst, NSUInteger tw, NSUInteger th) {
        if (tw * th > pso.maxTotalThreadsPerThreadgroup) { tw = 8; th = 8; }
        T4 *cb = t4_begin();
        t4_keep(cb, pso);
        t4_use(cb, cur_l0); t4_use(cb, prev_l0); t4_use(cb, m1); t4_use(cb, dep); t4_use(cb, mot_dst);
        t4_use(cb, b_u); t4_use(cb, b_stat);
        id<MTL4ComputeCommandEncoder> ce = t4_compute(cb);
        [ce setArgumentTable:at];
        [at setTexture:cur_l0.gpuResourceID atIndex:0];
        [at setTexture:prev_l0.gpuResourceID atIndex:1];
        [at setTexture:m1.gpuResourceID atIndex:2];
        [at setTexture:dep.gpuResourceID atIndex:3];
        [at setTexture:mot_dst.gpuResourceID atIndex:4];
        [at setAddress:b_u.gpuAddress atIndex:0];
        [at setAddress:b_stat.gpuAddress atIndex:1];
        [ce setComputePipelineState:pso];
        [ce dispatchThreadgroups:MTLSizeMake((iw + tw - 1) / tw, (ih + th - 1) / th, 1)
           threadsPerThreadgroup:MTLSizeMake(tw, th, 1)];
        t4_end(cb, ce);
        t4_wait(cb);
    };

    run_one(g_fg_me_pso_up, mot_w39, tg_w, tg_h);
    run_one(pso_ref, mot_ref, tg_w, tg_h);

    uint16_t *bits_w39 = malloc(iw * ih * 4);
    uint16_t *bits_ref = malloc(iw * ih * 4);
    download_bytes(mot_w39, bits_w39, 4);
    download_bytes(mot_ref, bits_ref, 4);

    uint64_t diff_px = 0, nonzero_in = 0, nonzero_oob = 0;
    for (NSUInteger y = 0; y < ih; y++) {
        for (NSUInteger x = 0; x < iw; x++) {
            size_t i = y * iw + x;
            uint16_t a0 = bits_w39[2 * i], a1 = bits_w39[2 * i + 1];
            uint16_t b0 = bits_ref[2 * i], b1 = bits_ref[2 * i + 1];
            if (a0 != b0 || a1 != b1) {
                if (diff_px < 4) {
                    fprintf(stderr, "  upsample mismatch (%s) at (%lu,%lu): w39=(%04x,%04x) ref=(%04x,%04x)\n",
                            tag, (unsigned long)x, (unsigned long)y, a0, a1, b0, b1);
                }
                diff_px++;
            }
            int nz = ((a0 & 0x7fffu) != 0u) || ((a1 & 0x7fffu) != 0u);
            if (x < cw && y < ch) { if (nz) nonzero_in++; }
            else { if (nz) nonzero_oob++; }
        }
    }

    if (do_bench) {
        enum { WARM = 12, ITERS = 24 };
        for (int it = 0; it < WARM; it++) {
            run_one(g_fg_me_pso_up, mot_w39, tg_w, tg_h);
            run_one(pso_ref, mot_ref, tg_w, tg_h);
        }
        uint64_t ns_w39 = 0, ns_ref = 0;
        for (int it = 0; it < ITERS; it++) {
            uint64_t a0 = now_ns();
            run_one(g_fg_me_pso_up, mot_w39, tg_w, tg_h);
            uint64_t a1 = now_ns();
            run_one(pso_ref, mot_ref, tg_w, tg_h);
            uint64_t a2 = now_ns();
            ns_w39 += a1 - a0;
            ns_ref += a2 - a1;
        }
        double w39_us = (double)ns_w39 / (double)ITERS / 1e3;
        double ref_us = (double)ns_ref / (double)ITERS / 1e3;
        printf("Test 1 (%s %lux%lu->%lux%lu tg=%lux%lu): diff_px=%llu nz_in=%llu nz_oob=%llu | w39=%.1f us vs ref=%.1f us (%.2fx)\n",
               tag, (unsigned long)w0, (unsigned long)h0, (unsigned long)iw, (unsigned long)ih,
               (unsigned long)tg_w, (unsigned long)tg_h, (unsigned long long)diff_px,
               (unsigned long long)nonzero_in, (unsigned long long)nonzero_oob,
               w39_us, ref_us, w39_us > 0.0 ? ref_us / w39_us : 0.0);
    } else {
        printf("Test 1 (%s %lux%lu->%lux%lu cw=%lux%lu tg=%lux%lu): diff_px=%llu nz_in=%llu nz_oob=%llu\n",
               tag, (unsigned long)w0, (unsigned long)h0, (unsigned long)iw, (unsigned long)ih,
               (unsigned long)cw, (unsigned long)ch, (unsigned long)tg_w, (unsigned long)tg_h,
               (unsigned long long)diff_px, (unsigned long long)nonzero_in, (unsigned long long)nonzero_oob);
    }

    int is_bypass = (st.nz_cnt == 0 && st.hi_cnt == 0 && st.total_cnt > 0 && st.sum_sad <= st.total_cnt) ||
                    (st.total_cnt > 0 && ((double)st.sum_sad / ((double)st.total_cnt * 256.0) > 0.18) &&
                     ((double)st.hi_cnt / (double)st.total_cnt > 0.55));
    int ok = (diff_px == 0 && nonzero_oob == 0 && (is_bypass ? (nonzero_in == 0) : (nonzero_in > 0)));
    free(cur0_cpu); free(prev0_cpu); free(m1_cpu); free(dep_cpu); free(sentinel);
    free(bits_w39); free(bits_ref);
    return ok;
}

static void fill_cut_guard_inputs(uint8_t *col_rgba, uint8_t *out_init_rgba,
                                  uint8_t *cur0, uint8_t *prev0, __fp16 *m1,
                                  NSUInteger ow, NSUInteger oh, NSUInteger w0, NSUInteger h0,
                                  NSUInteger w1, NSUInteger h1, int calm_only) {
    for (NSUInteger y = 0; y < oh; y++) {
        for (NSUInteger x = 0; x < ow; x++) {
            size_t o = 4 * (y * ow + x);
            col_rgba[o + 0] = (uint8_t)((x * 5 + 37) & 255);
            col_rgba[o + 1] = (uint8_t)((y * 7 + 91) & 255);
            col_rgba[o + 2] = (uint8_t)(((x ^ y) * 3 + 17) & 255);
            col_rgba[o + 3] = 255;
            out_init_rgba[o + 0] = (uint8_t)(col_rgba[o + 0] ^ 0x55);
            out_init_rgba[o + 1] = (uint8_t)(col_rgba[o + 1] ^ 0xaa);
            out_init_rgba[o + 2] = (uint8_t)(col_rgba[o + 2] ^ 0x33);
            out_init_rgba[o + 3] = 255;
        }
    }
    for (NSUInteger y = 0; y < h0; y++) {
        for (NSUInteger x = 0; x < w0; x++) {
            float lc, lp;
            // Static high-contrast HUD edges near border and interior
            int hud_core = ((x >= 1 && x < 7 && y >= 1 && y < 7) ||
                            (x + 8 >= w0 && x + 2 < w0 && y + 8 >= h0 && y + 2 < h0) ||
                            (x >= w0 / 2 && x < w0 / 2 + 12 && y >= h0 / 2 && y < h0 / 2 + 12));
            int hud_ring = !hud_core && ((x < 10 && y < 10) ||
                                         (x + 11 >= w0 && y + 11 >= h0) ||
                                         (x + 3 >= w0 / 2 && x < w0 / 2 + 15 && y + 3 >= h0 / 2 && y < h0 / 2 + 15));
            // Flat static sky/wall background near motion (exercises early 1-read dc_shift rejection before 16-read 3x3 loads)
            int flat_bg = (!hud_core && !hud_ring && y < h0 / 3);
            if (hud_core) {
                lc = lp = 0.96f;
            } else if (hud_ring) {
                lc = lp = 0.04f;
            } else if (flat_bg) {
                lc = lp = 0.28f;
            } else {
                // Moving textured scene (dc0 > 0.006 on most pixels)
                lc = 0.50f + 0.30f * sinf((float)x * 0.29f + (float)y * 0.17f);
                lp = 0.50f + 0.30f * sinf(((float)x + 3.5f) * 0.29f + ((float)y - 2.0f) * 0.17f);
            }
            cur0[y * w0 + x] = (uint8_t)(fminf(fmaxf(lc, 0.0f), 1.0f) * 255.0f);
            prev0[y * w0 + x] = (uint8_t)(fminf(fmaxf(lp, 0.0f), 1.0f) * 255.0f);
        }
    }
    for (NSUInteger y = 0; y < h1; y++) {
        for (NSUInteger x = 0; x < w1; x++) {
            float vx = 0.0f, vy = 0.0f;
            if (calm_only) {
                // Strictly |vx| + |vy| < 0.75 everywhere -> every tile takes tg_fast == 0 early-out
                vx = 0.25f * sinf((float)x * 0.5f);
                vy = -0.25f * cosf((float)y * 0.5f);
            } else if (x >= w1 / 4 && x < w1 / 2 && y < h1 / 2) {
                // Calm quadrant inside mixed frame
                vx = 0.15f; vy = -0.20f;
            } else {
                // Active regions including exact-magnitude ties to test strict fg_cut_tap tie-break order
                int m = (int)((x + y) & 3u);
                if (m == 0) { vx = 2.0f; vy = -1.0f; }
                else if (m == 1) { vx = -2.0f; vy = 1.0f; }
                else if (m == 2) { vx = 1.5f; vy = 1.5f; }
                else { vx = -1.5f; vy = -1.5f; }
            }
            m1[2 * (y * w1 + x) + 0] = (__fp16)vx;
            m1[2 * (y * w1 + x) + 1] = (__fp16)vy;
        }
    }
}

static int run_cut_guard_case(id<MTLComputePipelineState> pso_ref, id<MTL4ArgumentTable> at,
                              NSUInteger ow, NSUInteger oh, NSUInteger w0, NSUInteger h0,
                              NSUInteger tg_w, NSUInteger tg_h,
                              int calm_only, fg_me_stat st, int expect_writes, int do_bench, const char *tag) {
    NSUInteger w1 = w0 / 2, h1 = h0 / 2;
    id<MTLTexture> col_raw = make_priv_tex(MTLPixelFormatRGBA8Unorm, ow, oh, MTLTextureUsageShaderRead);
    id<MTLTexture> out_w39 = make_priv_tex(MTLPixelFormatRGBA8Unorm, ow, oh, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
    id<MTLTexture> out_ref = make_priv_tex(MTLPixelFormatRGBA8Unorm, ow, oh, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
    id<MTLTexture> cur_l0 = make_priv_tex(MTLPixelFormatR8Unorm, w0, h0, MTLTextureUsageShaderRead);
    id<MTLTexture> prev_l0 = make_priv_tex(MTLPixelFormatR8Unorm, w0, h0, MTLTextureUsageShaderRead);
    id<MTLTexture> m1 = make_priv_tex(MTLPixelFormatRG16Float, w1, h1, MTLTextureUsageShaderRead);

    uint8_t *col_cpu = malloc(ow * oh * 4);
    uint8_t *out_init = malloc(ow * oh * 4);
    uint8_t *cur0_cpu = malloc(w0 * h0);
    uint8_t *prev0_cpu = malloc(w0 * h0);
    __fp16 *m1_cpu = malloc(w1 * h1 * 4);
    fill_cut_guard_inputs(col_cpu, out_init, cur0_cpu, prev0_cpu, m1_cpu, ow, oh, w0, h0, w1, h1, calm_only);
    upload_tex(col_raw, col_cpu, 4);
    upload_tex(out_w39, out_init, 4);
    upload_tex(out_ref, out_init, 4);
    upload_tex(cur_l0, cur0_cpu, 1);
    upload_tex(prev_l0, prev0_cpu, 1);
    upload_tex(m1, m1_cpu, 4);

    id<MTLBuffer> b_stat = [g_dev newBufferWithLength:sizeof(fg_me_stat) options:MTLResourceStorageModeShared];
    *(fg_me_stat *)b_stat.contents = st;

    void (^run_one)(id<MTLComputePipelineState>, id<MTLTexture>, NSUInteger, NSUInteger) =
        ^(id<MTLComputePipelineState> pso, id<MTLTexture> dst, NSUInteger tw, NSUInteger th) {
        if (tw * th > pso.maxTotalThreadsPerThreadgroup) { tw = 8; th = 8; }
        T4 *cb = t4_begin();
        t4_keep(cb, pso);
        t4_use(cb, col_raw); t4_use(cb, dst); t4_use(cb, cur_l0); t4_use(cb, prev_l0); t4_use(cb, m1); t4_use(cb, b_stat);
        id<MTL4ComputeCommandEncoder> ce = t4_compute(cb);
        [ce setArgumentTable:at];
        [at setTexture:col_raw.gpuResourceID atIndex:0];
        [at setTexture:dst.gpuResourceID atIndex:1];
        [at setTexture:cur_l0.gpuResourceID atIndex:2];
        [at setTexture:prev_l0.gpuResourceID atIndex:3];
        [at setTexture:m1.gpuResourceID atIndex:4];
        [at setAddress:b_stat.gpuAddress atIndex:0];
        [ce setComputePipelineState:pso];
        [ce dispatchThreadgroups:MTLSizeMake((ow + tw - 1) / tw, (oh + th - 1) / th, 1)
           threadsPerThreadgroup:MTLSizeMake(tw, th, 1)];
        t4_end(cb, ce);
        t4_wait(cb);
    };

    run_one(g_fg_me_pso_guard, out_w39, tg_w, tg_h);
    run_one(pso_ref, out_ref, tg_w, tg_h);

    uint8_t *got_w39 = malloc(ow * oh * 4);
    uint8_t *got_ref = malloc(ow * oh * 4);
    download_bytes(out_w39, got_w39, 4);
    download_bytes(out_ref, got_ref, 4);

    uint64_t diff_px = 0, guarded_px = 0;
    for (NSUInteger i = 0; i < ow * oh; i++) {
        if (memcmp(got_w39 + 4 * i, got_ref + 4 * i, 4) != 0) {
            if (diff_px < 4) {
                fprintf(stderr, "  cut_guard mismatch (%s) at (%lu,%lu)\n",
                        tag, (unsigned long)(i % ow), (unsigned long)(i / ow));
            }
            diff_px++;
        }
        if (memcmp(got_w39 + 4 * i, col_cpu + 4 * i, 4) == 0) guarded_px++;
    }

    if (do_bench) {
        enum { WARM = 12, ITERS = 24 };
        for (int it = 0; it < WARM; it++) {
            run_one(g_fg_me_pso_guard, out_w39, tg_w, tg_h);
            run_one(pso_ref, out_ref, tg_w, tg_h);
        }
        uint64_t ns_w39 = 0, ns_ref = 0;
        for (int it = 0; it < ITERS; it++) {
            uint64_t a0 = now_ns();
            run_one(g_fg_me_pso_guard, out_w39, tg_w, tg_h);
            uint64_t a1 = now_ns();
            run_one(pso_ref, out_ref, tg_w, tg_h);
            uint64_t a2 = now_ns();
            ns_w39 += a1 - a0;
            ns_ref += a2 - a1;
        }
        double w39_us = (double)ns_w39 / (double)ITERS / 1e3;
        double ref_us = (double)ns_ref / (double)ITERS / 1e3;
        printf("Test 2 (%s %lux%lu tg=%lux%lu): diff_px=%llu guarded=%llu/%llu | w39=%.1f us vs ref=%.1f us (%.2fx)\n",
               tag, (unsigned long)ow, (unsigned long)oh, (unsigned long)tg_w, (unsigned long)tg_h,
               (unsigned long long)diff_px, (unsigned long long)guarded_px, (unsigned long long)(ow * oh),
               w39_us, ref_us, w39_us > 0.0 ? ref_us / w39_us : 0.0);
    } else {
        printf("Test 2 (%s %lux%lu tg=%lux%lu): diff_px=%llu guarded=%llu/%llu\n",
               tag, (unsigned long)ow, (unsigned long)oh, (unsigned long)tg_w, (unsigned long)tg_h,
               (unsigned long long)diff_px, (unsigned long long)guarded_px, (unsigned long long)(ow * oh));
    }

    int writes_ok = (expect_writes == 0) ? (guarded_px == 0)
                  : (expect_writes == 2) ? (guarded_px == (uint64_t)(ow * oh))
                  : (guarded_px > 0 && guarded_px < (uint64_t)(ow * oh));
    free(col_cpu); free(out_init); free(cur0_cpu); free(prev0_cpu); free(m1_cpu);
    free(got_w39); free(got_ref);
    return diff_px == 0 && writes_ok;
}

static void fill_synth_l1(uint8_t *cur, uint8_t *prev, __fp16 *m1, NSUInteger w, NSUInteger h) {
    for (NSUInteger y = 0; y < h; y++) {
        for (NSUInteger x = 0; x < w; x++) {
            float fx = (float)x, fy = (float)y;
            float tc = 0.50f + 0.25f * sinf(fx * 0.19f + fy * 0.11f) + 0.15f * cosf(fx * 0.31f - fy * 0.23f);
            float tp = 0.50f + 0.25f * sinf((fx - 1.45f) * 0.19f + (fy + 0.85f) * 0.11f) + 0.15f * cosf((fx - 1.45f) * 0.31f - (fy + 0.85f) * 0.23f);
            if (x >= 18 && x < 34 && y >= 10 && y < 24) tc = 0.78f;
            else if (x >= 16 && x < 36 && y >= 8 && y < 26) tc = 0.06f;
            if (x >= 19 && x < 35 && y >= 9 && y < 23) tp = 0.78f;
            else if (x >= 17 && x < 37 && y >= 7 && y < 25) tp = 0.06f;
            if (x >= 4 && x < 8 && y >= 4 && y < 8) tc = tp = 0.98f;
            else if (x >= 2 && x < 10 && y >= 2 && y < 10) tc = tp = 0.04f;
            cur[y * w + x] = (uint8_t)(fminf(fmaxf(tc, 0.0f), 1.0f) * 255.0f);
            prev[y * w + x] = (uint8_t)(fminf(fmaxf(tp, 0.0f), 1.0f) * 255.0f);
            m1[2 * (y * w + x) + 0] = (__fp16)1.0f;
            m1[2 * (y * w + x) + 1] = (__fp16)(-0.4f);
        }
    }
}

static int run_mpp_parity_case(id<MTLComputePipelineState> pso_ref,
                               id<MTL4ArgumentTable> at, NSUInteger w1, NSUInteger h1, int do_bench, const char *tag) {
    id<MTLTexture> cur_l1 = make_priv_tex(MTLPixelFormatR8Unorm, w1, h1, MTLTextureUsageShaderRead);
    id<MTLTexture> prev_l1 = make_priv_tex(MTLPixelFormatR8Unorm, w1, h1, MTLTextureUsageShaderRead);
    id<MTLTexture> m1_in = make_priv_tex(MTLPixelFormatRG16Float, w1, h1, MTLTextureUsageShaderRead);
    id<MTLTexture> m1_w39 = make_priv_tex(MTLPixelFormatRG16Float, w1, h1, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
    id<MTLTexture> m1_ref = make_priv_tex(MTLPixelFormatRG16Float, w1, h1, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);

    uint8_t *cur_cpu = malloc(w1 * h1);
    uint8_t *prev_cpu = malloc(w1 * h1);
    __fp16 *m1_cpu = malloc(w1 * h1 * 4);
    fill_synth_l1(cur_cpu, prev_cpu, m1_cpu, w1, h1);
    upload_tex(cur_l1, cur_cpu, 1);
    upload_tex(prev_l1, prev_cpu, 1);
    upload_tex(m1_in, m1_cpu, 4);

    id<MTLBuffer> b_stat = [g_dev newBufferWithLength:sizeof(fg_me_stat) options:MTLResourceStorageModeShared];
    id<MTLBuffer> b_u = [g_dev newBufferWithLength:256 options:MTLResourceStorageModeShared];
    *(fg_me_stat *)b_stat.contents = (fg_me_stat){ .sum_sad = 4096, .hi_cnt = 10, .total_cnt = 2000, .cut = 0, .nz_cnt = 1500 };
    *(fg_me_params *)b_u.contents = (fg_me_params){ .w0 = (uint32_t)(w1 * 2), .h0 = (uint32_t)(h1 * 2), .w1 = (uint32_t)w1, .h1 = (uint32_t)h1 };

    void (^run_one)(id<MTLComputePipelineState>, id<MTLTexture>) =
        ^(id<MTLComputePipelineState> pso, id<MTLTexture> dst) {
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
        [at setSamplerState:g_fg_me_samp.gpuResourceID atIndex:0];
        [at setAddress:g_fg_mpp_wbuf.gpuAddress atIndex:0];
        [at setAddress:b_u.gpuAddress atIndex:1];
        [at setAddress:b_stat.gpuAddress atIndex:2];
        [ce setComputePipelineState:pso];
        [ce dispatchThreadgroups:MTLSizeMake((w1 + 7) / 8, (h1 + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(32, 4, 1)];
        t4_end(cb, ce);
        t4_wait(cb);
    };

    run_one(g_fg_me_pso_mpp_flow, m1_w39);
    run_one(pso_ref, m1_ref);

    float *xy_w39 = malloc(w1 * h1 * 2 * sizeof(float));
    float *xy_ref = malloc(w1 * h1 * 2 * sizeof(float));
    download_rg16f(m1_w39, xy_w39);
    download_rg16f(m1_ref, xy_ref);

    float max_diff = 0.0f;
    double sum_diff = 0.0;
    uint64_t exact = 0, close_cnt = 0, refined = 0;
    for (NSUInteger i = 0; i < w1 * h1 * 2; i++) {
        float d = fabsf(xy_w39[i] - xy_ref[i]);
        if (d > max_diff) max_diff = d;
        sum_diff += (double)d;
        if (d == 0.0f) exact++;
        if (d <= 2e-3f) close_cnt++;
        if (fabsf(xy_w39[i] - (float)m1_cpu[i]) > 0.01f) refined++;
    }
    double mean_diff = sum_diff / (double)(w1 * h1 * 2);
    double exact_pct = 100.0 * (double)exact / (double)(w1 * h1 * 2);
    double close_pct = 100.0 * (double)close_cnt / (double)(w1 * h1 * 2);

    // Verify still early-exit zeroes m1_out
    *(fg_me_stat *)b_stat.contents = (fg_me_stat){ .sum_sad = 8, .hi_cnt = 0, .total_cnt = 2000, .cut = 0, .nz_cnt = 0 };
    run_one(g_fg_me_pso_mpp_flow, m1_w39);
    download_rg16f(m1_w39, xy_w39);
    float still_max = 0.0f;
    for (NSUInteger i = 0; i < w1 * h1 * 2; i++) {
        float a = fabsf(xy_w39[i]);
        if (a > still_max) still_max = a;
    }

    if (do_bench) {
        *(fg_me_stat *)b_stat.contents = (fg_me_stat){ .sum_sad = 4096, .hi_cnt = 10, .total_cnt = 2000, .cut = 0, .nz_cnt = 1500 };
        enum { WARM = 12, ITERS = 24 };
        for (int it = 0; it < WARM; it++) {
            run_one(g_fg_me_pso_mpp_flow, m1_w39);
            run_one(pso_ref, m1_ref);
        }
        uint64_t ns_w39 = 0, ns_ref = 0;
        for (int it = 0; it < ITERS; it++) {
            uint64_t a0 = now_ns();
            run_one(g_fg_me_pso_mpp_flow, m1_w39);
            uint64_t a1 = now_ns();
            run_one(pso_ref, m1_ref);
            uint64_t a2 = now_ns();
            ns_w39 += a1 - a0;
            ns_ref += a2 - a1;
        }
        double w39_us = (double)ns_w39 / (double)ITERS / 1e3;
        double ref_us = (double)ns_ref / (double)ITERS / 1e3;
        printf("Test 3 (%s %lux%lu): max_abs_diff=%.6f mean=%.6f close=%.2f%% exact=%.2f%% refined=%llu still_max=%.5f | w39=%.1f us vs ref=%.1f us (%.2fx)\n",
               tag, (unsigned long)w1, (unsigned long)h1, max_diff, mean_diff, close_pct, exact_pct,
               (unsigned long long)refined, still_max, w39_us, ref_us, w39_us > 0.0 ? ref_us / w39_us : 0.0);
    } else {
        printf("Test 3 (%s %lux%lu): max_abs_diff=%.6f mean=%.6f close=%.2f%% exact=%.2f%% refined=%llu still_max=%.5f\n",
               tag, (unsigned long)w1, (unsigned long)h1, max_diff, mean_diff, close_pct, exact_pct,
               (unsigned long long)refined, still_max);
    }

    free(cur_cpu); free(prev_cpu); free(m1_cpu);
    free(xy_w39); free(xy_ref);
    return mean_diff <= 2e-3 && close_pct >= 98.5 && refined > 0 && still_max == 0.0f;
}

static inline uint8_t srgb_u8(float lin) {
    if (lin <= 0.0f) return 0;
    if (lin >= 1.0f) return 255;
    float s = lin <= 0.0031308f ? lin * 12.92f : 1.055f * powf(lin, 1.0f / 2.4f) - 0.055f;
    int v = (int)lrintf(s * 255.0f);
    return (uint8_t)(v < 0 ? 0 : v > 255 ? 255 : v);
}

static void draw_moving_scene_srgb(float fx, float fy, id<MTLTexture> win, id<MTLTexture> dep) {
    static uint8_t *wbuf; static float *dbuf;
    if (!wbuf) { wbuf = malloc((size_t)OW * OH * 4); dbuf = malloc((size_t)OW * OH * 4); }
    int ix = (int)floorf(fx), iy = (int)floorf(fy);
    for (int j = 0; j < OH; j++) {
        for (int i = 0; i < OW; i++) {
            int in_sq = i >= ix && i < ix + SQ && j >= iy && j < iy + SQ;
            int in_outline = !in_sq && i >= ix - 4 && i < ix + SQ + 4 && j >= iy - 4 && j < iy + SQ + 4;
            uint8_t *q = wbuf + 4 * (j * OW + i);
            if (in_sq) {
                int lx = i - ix, ly = j - iy;
                float pat = ((((lx >> 3) ^ (ly >> 3)) & 1) ? 0.96f : 0.72f);
                q[0] = srgb_u8(pat); q[1] = srgb_u8(0.05f); q[2] = srgb_u8(0.05f); q[3] = 255;
            } else if (in_outline) {
                q[0] = 10; q[1] = 10; q[2] = 10; q[3] = 255;
            } else {
                float wave = 0.18f * sinf((float)i * 0.07f + (float)j * 0.04f);
                uint8_t g = srgb_u8(0.30f + wave);
                q[0] = g; q[1] = g; q[2] = g; q[3] = 255;
            }
            if (i < DRS_W && j < DRS_H) {
                int sx = (i * OW) / DRS_W, sy = (j * OH) / DRS_H;
                int din = sx >= ix && sx < ix + SQ && sy >= iy && sy < iy + SQ;
                dbuf[j * OW + i] = din ? 0.5f : 0.0f;
            } else {
                dbuf[j * OW + i] = 0.99f;
            }
        }
    }
    upload_tex(win, wbuf, 4);
    upload_tex(dep, dbuf, 4);
}

static CAMetalLayer *offscreen_layer(void) {
    CAMetalLayer *l = [CAMetalLayer layer];
    l.device = g_dev; l.pixelFormat = MTLPixelFormatBGRA8Unorm; l.framebufferOnly = NO; l.drawableSize = CGSizeMake(OW, OH);
    return l;
}

static id<CAMetalDrawable> next_dr(void) {
    static CAMetalLayer *ls[4]; static int k;
    CAMetalLayer *l = ls[k % 4];
    if (!l) { l = ls[k % 4] = offscreen_layer(); [g_q4 addResidencySet:l.residencySet]; }
    k++;
    return [l nextDrawable];
}

static NvMetalDisplayLinkDelegate *g_delegate;
static double g_ts;

static id<CAMetalDrawable> step_tick_hz(double hz) {
    id<CAMetalDrawable> dr = next_dr();
    FakeLinkUpdateW39 *u = [FakeLinkUpdateW39 new];
    u.drawable = dr;
    g_ts += 1.0 / hz;
    u.targetPresentationTimestamp = g_ts;
    u.targetTimestamp = CACurrentMediaTime() + 0.008;
    @autoreleasepool { [g_delegate metalDisplayLink:(CAMetalDisplayLink *)(id)u needsUpdate:(CAMetalDisplayLinkUpdate *)u]; }
    return dr;
}

static void settle(void) {
    pthread_mutex_lock(&g_pq_mu);
    struct timespec ts; clock_gettime(CLOCK_REALTIME, &ts); ts.tv_sec += 5;
    while (g_pq_inflight && pthread_cond_timedwait(&g_pq_cv, &g_pq_mu, &ts) != ETIMEDOUT) {}
    pthread_mutex_unlock(&g_pq_mu);
}

static void measure_drawable(id<MTLTexture> t, double *cx, double *cy, double *nred) {
    NSUInteger row = (t.width * 4 + 255) & ~(NSUInteger)255;
    NSUInteger sz = row * t.height;
    id<MTLBuffer> b = [g_dev newBufferWithLength:sz options:MTLResourceStorageModeShared];
    T4 *cb = t4_begin(); id<MTL4ComputeCommandEncoder> e = t4_copy(cb); t4_use(cb, t); t4_use(cb, b);
    [e copyFromTexture:t sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(t.width, t.height, 1) toBuffer:b destinationOffset:0 destinationBytesPerRow:row destinationBytesPerImage:sz];
    t4_end(cb, e); t4_wait(cb);
    const uint8_t *p = b.contents;
    double sx = 0, sy = 0, c = 0;
    for (NSUInteger j = 0; j < t.height; j++) {
        const uint8_t *r = p + j * row;
        for (NSUInteger i = 0; i < t.width; i++) {
            const uint8_t *q = r + 4 * i;
            if (q[2] > 120 && q[1] < 80) { sx += i; sy += j; c++; }
        }
    }
    if (nred) *nred = c;
    if (cx) *cx = c ? sx / c + 0.5 : -1;
    if (cy) *cy = c ? sy / c + 0.5 : -1;
}

static int interp_state(void) {
    os_unfair_lock_lock(&g_fg_lk);
    int st = g_fg_fi.state;
    os_unfair_lock_unlock(&g_fg_lk);
    return st;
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
    nvn_fstep_target_put(g_fps_page, 30.0f);

    mtl_init();
    if (!fg_supported()) {
        printf("t_w39_framegen_l0_tile_mpp: no Metal 4 MetalFX frame interpolator on %s; skipped\n", g_dev.name.UTF8String);
        return 0;
    }

    int me_ok = fg_me_init();
    int mpp_ok = fg_mpp_init();
    CHECK(me_ok && mpp_ok && g_fg_me_pso_up != nil && g_fg_me_pso_guard != nil && g_fg_me_pso_mpp_flow != nil &&
          g_fg_me_pso_up.maxTotalThreadsPerThreadgroup >= 64 &&
          g_fg_me_pso_guard.maxTotalThreadsPerThreadgroup >= 64,
          "Init: fg_me_init() & fg_mpp_init() succeed with upsample/cut_guard maxTotalThreadsPerThreadgroup >= 64");

    NSError *err = nil;
    id<MTL4Compiler> comp = mtl_comp4();
    id<MTLLibrary> ref_lib = compile_msl_offline(k_w39_scalar_ref_msl, "scalar");
    if (!ref_lib) ref_lib = t4_lib([NSString stringWithUTF8String:k_w39_scalar_ref_msl], nil, &err);
    id<MTLComputePipelineState> pso_up_ref = (ref_lib && comp) ? host_msl_cps_simd(comp, ref_lib, @"fg_me_upsample_mot_ref", nil, &err) : nil;
    id<MTLComputePipelineState> pso_guard_ref = (ref_lib && comp) ? host_msl_cps_simd(comp, ref_lib, @"fg_me_cut_guard_ref", nil, &err) : nil;
    MTL4ArgumentTableDescriptor *ad = [MTL4ArgumentTableDescriptor new];
    ad.maxTextureBindCount = 5; ad.maxSamplerStateBindCount = 1; ad.maxBufferBindCount = 3; ad.initializeBindings = YES;
    id<MTL4ArgumentTable> at = [g_dev newArgumentTableWithDescriptor:ad error:&err];
    CHECK(pso_up_ref != nil && pso_guard_ref != nil && at != nil,
          "Init: offline-compiled 05f27f59 scalar reference pipelines build cleanly");

    const fg_me_stat st_active = { .sum_sad = 4096, .hi_cnt = 10, .total_cnt = 2000, .cut = 0, .nz_cnt = 1500 };
    const fg_me_stat st_still  = { .sum_sad = 8,    .hi_cnt = 0,  .total_cnt = 2000, .cut = 0, .nz_cnt = 0 };
    const fg_me_stat st_cut    = { .sum_sad = 160000, .hi_cnt = 1500, .total_cnt = 2000, .cut = 1, .nz_cnt = 1900 };

    // Test 1: Bit-exactness of fg_me_upsample_mot vs 05f27f59 reference
    CHECK(run_upsample_case(pso_up_ref, at, 1536, 864, 1536, 864, 480, 270, 0, 0, 16, 16, st_active, 1, 1, "realistic-1536x864"),
          "Test 1a: fg_me_upsample_mot bit-exact on 1536x864 realistic game frame (w0=480, h0=270)");
    CHECK(run_upsample_case(pso_up_ref, at, 934, 538, 950, 550, 480, 270, 7, 5, 16, 16, st_active, 0, 0, "dense-non16-16x16"),
          "Test 1b: fg_me_upsample_mot bit-exact on dense non-16 (cw=934,ch=538,iw=950,ih=550,w0=480,h0=270) 16x16");
    CHECK(run_upsample_case(pso_up_ref, at, 934, 538, 950, 550, 480, 270, 7, 5, 8, 8, st_active, 0, 0, "dense-non16-8x8"),
          "Test 1c: fg_me_upsample_mot bit-exact on dense non-16 (cw=934,ch=538,iw=950,ih=550) 8x8");
    CHECK(run_upsample_case(pso_up_ref, at, 320, 180, 320, 180, 320, 180, 0, 0, 16, 16, st_active, 0, 0, "dense-1to1-320x180"),
          "Test 1d: fg_me_upsample_mot bit-exact at 1:1 (320x180)");
    CHECK(run_upsample_case(pso_up_ref, at, 64, 64, 64, 64, 256, 256, 0, 0, 16, 16, st_active, 0, 0, "dense-downscale-64x64"),
          "Test 1e: fg_me_upsample_mot bit-exact on downscale (cw=64,ch=64,w0=256,h0=256)");
    CHECK(run_upsample_case(pso_up_ref, at, 934, 538, 950, 550, 480, 270, 0, 0, 16, 16, st_cut, 0, 0, "cut-zero") &&
          run_upsample_case(pso_up_ref, at, 934, 538, 950, 550, 480, 270, 0, 0, 16, 16, st_still, 0, 0, "still-zero"),
          "Test 1f: fg_me_upsample_mot bit-exact cut & still zeroing");

    // Test 2: Bit-exactness of fg_me_cut_guard vs 05f27f59 reference
    CHECK(run_cut_guard_case(pso_guard_ref, at, 934, 538, 468, 270, 16, 16, 1, st_active, 0, 1, "calm-934x538"),
          "Test 2a: fg_me_cut_guard bit-exact calm frame (|m1| < 0.75)");
    CHECK(run_cut_guard_case(pso_guard_ref, at, 934, 538, 468, 270, 16, 16, 0, st_active, 1, 1, "active-934x538-16x16"),
          "Test 2b: fg_me_cut_guard bit-exact mixed/active HUD+static-bg+moving non-16 (934x538) 16x16");
    CHECK(run_cut_guard_case(pso_guard_ref, at, 934, 538, 468, 270, 8, 8, 0, st_active, 1, 0, "active-934x538-8x8"),
          "Test 2c: fg_me_cut_guard bit-exact mixed/active non-16 (934x538) 8x8");
    CHECK(run_cut_guard_case(pso_guard_ref, at, 64, 64, 256, 256, 16, 16, 0, st_active, 1, 0, "downscale-64x64"),
          "Test 2d: fg_me_cut_guard bit-exact downscale (64x64, w0=256, w1=128)");
    CHECK(run_cut_guard_case(pso_guard_ref, at, 934, 538, 468, 270, 16, 16, 0, st_cut, 2, 0, "cut-bypass") &&
          run_cut_guard_case(pso_guard_ref, at, 934, 538, 468, 270, 16, 16, 0, st_still, 2, 0, "still-bypass"),
          "Test 2e: fg_me_cut_guard bit-exact cut & still bypass");

    // Test 3: Regression parity (mean <= 2e-3, close >= 98.5%) of fg_mpp_flow_l1 vs 05f27f59 reference + GPU timing
    id<MTLLibrary> mpp_ref_lib = compile_msl_offline(k_w39_mpp_ref_msl, "mpp");
    id<MTLComputePipelineState> pso_mpp_ref = (mpp_ref_lib && comp) ? host_msl_cps_simd(comp, mpp_ref_lib, @"fg_mpp_flow_l1_ref", nil, &err) : nil;
    CHECK(pso_mpp_ref != nil,
          "Test 3-init: offline-compiled 05f27f59 MPP reference pipeline builds cleanly");
    if (pso_mpp_ref) {
        CHECK(run_mpp_parity_case(pso_mpp_ref, at, 64, 40, 0, "mpp-64x40"),
              "Test 3a: fg_mpp_flow_l1 64x40 matches 05f27f59 reference (mean <= 2e-3, close >= 98.5%)");
        CHECK(run_mpp_parity_case(pso_mpp_ref, at, 234, 135, 1, "mpp-234x135"),
              "Test 3b: fg_mpp_flow_l1 234x135 matches 05f27f59 reference (mean <= 2e-3, close >= 98.5%) + timing");
    }

    // Test 4: Live 60 Hz & 120 Hz MetalFX fg_present_gen E2E verification
    g_test_layer = offscreen_layer();
    mtl_present_layer(OW, OH);
    g_dm_present_link = 1; g_link_started = 1; g_link_owns_layer = 1;
    g_delegate = [NvMetalDisplayLinkDelegate new];
    g_ts = CACurrentMediaTime() + 1.0;

    __block tex_t win = make_tex(99991, OW, OH, NVN_FORMAT_RGBA8_SRGB);
    __block tex_t dep = make_tex(99992, OW, OH, NVN_FORMAT_DEPTH32F);
    mtl_tex_init(&win); mtl_tex_init(&dep);
    static const NSUInteger drs_rect[4] = {0, 0, DRS_W, DRS_H};

    id<CAMetalDrawable> (^submit_frame)(double, double, float, float, __strong id<CAMetalDrawable> *) =
        ^id<CAMetalDrawable>(double per, double tick_hz, float sx, float sy, __strong id<CAMetalDrawable> *second) {
        atomic_fetch_add(&g_cur_frame, 1);
        draw_moving_scene_srgb(sx, sy, tex_mtl(&win), tex_mtl(&dep));
        id<MTLTexture> dt = tex_mtl(&dep);
        fg_depth_seen(dt, 1, 0.0);
        fg_depth_pass_end(dt, 140, drs_rect);
        uint64_t copy_ev = 0;
        present_enqueue(&win, per, NULL, &copy_ev);
        if (copy_ev) snap_commit_wait(copy_ev);
        id<CAMetalDrawable> a = step_tick_hz(tick_hz);
        id<CAMetalDrawable> b = step_tick_hz(tick_hz);
        settle();
        if (second) *second = b;
        return a;
    };

    g_fg_force_ml_enc = 0;
    const double per30 = 2.0 / 60.0;
    id<CAMetalDrawable> d0 = nil, d1 = nil;
    float px = 180.0f, py = 150.0f;
    const float dx = 24.0f, dy = 12.0f;

    for (int k = 0; k < 2; k++) d0 = submit_frame(per30, 60.0, px, py, &d1);
    for (int i = 0; i < 500 && interp_state() < 2; i++) usleep(10000);
    CHECK(interp_state() == 2, "Test 4a-init: MetalFX interpolator created for 60 Hz / 120 Hz E2E");

    uint64_t mpp_runs0 = atomic_load(&g_fg_mpp_runs);
    double gcx = 0, gcy = 0, gnred = 0;
    for (int step = 1; step <= 6; step++) {
        px += dx; py += dy;
        d0 = submit_frame(per30, 60.0, px, py, &d1);
    }
    measure_drawable(d0.texture, &gcx, &gcy, &gnred);
    double mid_x = (double)px - (double)dx / 2.0 + (double)SQ / 2.0;
    double mid_y = (double)py - (double)dy / 2.0 + (double)SQ / 2.0;
    uint64_t mpp_runs1 = atomic_load(&g_fg_mpp_runs);
    printf("Test 4a (60 Hz E2E): mpp_runs=%llu g=(%.1f,%.1f) mid=(%.1f,%.1f)\n",
           (unsigned long long)(mpp_runs1 - mpp_runs0), gcx, gcy, mid_x, mid_y);
    CHECK((mpp_runs1 - mpp_runs0) >= 4 && fabs(gcx - mid_x) <= 3.5 && fabs(gcy - mid_y) <= 3.5 && gnred >= SQ * SQ * 0.6,
          "Test 4a: 60 Hz MetalFX E2E tracks midpoint cleanly");

    test_game_fps = 60;
    test_screen_hz = 120;
    nvn_fstep_target_put(g_fps_page, 60.0f);
    g_link_hold_until = 0;
    link_sync();
    const double per60 = 1.0 / 60.0;
    px = 180.0f; py = 140.0f;
    uint64_t mpp_120_0 = atomic_load(&g_fg_mpp_runs);
    uint64_t gen_120_0 = g_fg_gate.gen;
    for (int step = 1; step <= 6; step++) {
        px += dx; py += dy;
        d0 = submit_frame(per60, 120.0, px, py, &d1);
    }
    measure_drawable(d0.texture, &gcx, &gcy, &gnred);
    mid_x = (double)px - (double)dx / 2.0 + (double)SQ / 2.0;
    mid_y = (double)py - (double)dy / 2.0 + (double)SQ / 2.0;
    uint64_t mpp_120_1 = atomic_load(&g_fg_mpp_runs);
    uint64_t gen_120_1 = g_fg_gate.gen;
    printf("Test 4b (120 Hz ProMotion E2E): link_mode=%d gen_delta=%llu mpp_delta=%llu g=(%.1f,%.1f) mid=(%.1f,%.1f)\n",
           g_link_mode, (unsigned long long)(gen_120_1 - gen_120_0), (unsigned long long)(mpp_120_1 - mpp_120_0),
           gcx, gcy, mid_x, mid_y);
    CHECK(g_link_mode == 2 && (gen_120_1 - gen_120_0) >= 4 && (mpp_120_1 - mpp_120_0) >= 4 &&
          fabs(gcx - mid_x) <= 4.0 && fabs(gcy - mid_y) <= 4.0 && gnred >= SQ * SQ * 0.6,
          "Test 4b: 120 Hz ProMotion MetalFX E2E tracks midpoint cleanly");

    settle();
    fg_trim(3, g_fence);
    CHECK(g_fg_me_m1_ml == nil && g_fg_me_mot == nil && g_fg_mpp_wbuf != nil,
          "Test 4c: fg_trim(3) releases per-session ME resources while keeping resident g_fg_mpp_wbuf");

    printf("t_w39_framegen_l0_tile_mpp (encoding thread %s): %d checks, %d failed\n", rec_on() ? "on" : "off", checks, failed);
    return failed != 0;
}}
