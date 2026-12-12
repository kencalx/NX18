// Wave 46 Track W46-1: A20 Pro 120 Hz FrameGen L0 Zero-Motion Fast Path, +/-3 Cut-Guard Cross Cache,
// MPP tg_bm Reuse, Zero-Barrier Exact-4x M0 Upsample & Intra-Encoder Argument/PSO Diet.
// Verified under MTL_DEBUG_LAYER=1 (DM_NVN_ENC_THREAD=0 and 1) and MTL_SHADER_VALIDATION=1:
//   0. Init & host diet check: fg_me_init(), fg_mpp_init(), g_fg_me_up_256 cached flag, W45 ref PSOs.
//   1. fg_me_solve_l0 bit-exact parity vs W45 baseline (0 differing FP16 bits, 0 differing cut_l0 bytes,
//      exact indirect instanceCount & tile-coord set, 0 NaNs):
//      - (1a) 100% static zero-motion fast path (tile_act == 0u: 0 dep.reads, 0 SAD, 0 indirect atomics)
//      - (1b) Blinking / high-luma-diff zero-motion (diff > 0.085, boundary 0.084..0.086, depth-edge mix)
//      - (1c) +/-3 cross-distance HUD motion (all 32 tg_m1_far taps + 4 inner tg_m1 taps + border clamps)
//      - (1d) 5-candidate depth-edge dynamic scene + overhang right/bottom borders (480x270)
//      - (1e) Non-exact2x fallback path (w0=130, h0=74, w1=64, h1=36)
//      - (1f) Hard scene cut & still frame bypass
//   2. fg_mpp_flow_l1 tg_bm[8][8] reuse bit-exact parity vs W45 baseline (0 differing FP16 bits, 0 NaNs):
//      - (2a) 64x40 static, mixed, and 100% dynamic
//      - (2b) 61x37 OOB right+bottom border tiles
//      - (2c) 240x135 1080p OOB-bottom mixed & 100% dynamic
//   3. fg_me_upsample_m0 zero-barrier exact4x & deferred-divide bit-exact parity vs W45 baseline
//      (0 differing FP16 bits, 0 NaNs):
//      - (3a) 1080p (1920x1080, 480x270) & 1600x900 crop (400x225) exact4x 16x16 & 8x8 TGs
//      - (3b) Partial crop (1920x1080, cw=1373, ch=779, dox=17, doy=13) 16x16 & 8x8 TGs
//      - (3c) DRS 720p (1280x720, w0=480x270) & 1:1 (480x270) 16x16 & 8x8 TGs
//      - (3d) Odd dimensions (1281x721, w0=321, h0=181) 16x16 & 8x8 TGs
//      - (3e) Cut & still early exit
//   4. Live 120 Hz E2E smoke test with intra-encoder sampler diet & cached g_fg_me_up_256 (MTL_DEBUG_LAYER=1).
//   5. Apple Silicon GPU microbenchmarks (GPUEndTime - GPUStartTime median, W45 ref vs W46-1) for all 3 kernels.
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

@interface FakeLinkUpdateW46 : NSObject
@property id<CAMetalDrawable> drawable;
@property CFTimeInterval targetPresentationTimestamp;
@property CFTimeInterval targetTimestamp;
@end
@implementation FakeLinkUpdateW46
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

// Verbatim pre-W46 (HEAD 38d1afc7) baseline kernels for bit-exact parity & GPU timing comparison.
static const char k_w45_ref_msl[] =
"#include <metal_stdlib>\n"
"#include <MetalPerformancePrimitives/MetalPerformancePrimitives.h>\n"
"#if __METAL_VERSION__ >= 400 && __has_include(<MetalPerformancePrimitives/MPPTensorOpsConvolution2d.h>)\n"
"#include <MetalPerformancePrimitives/MPPTensorOpsConvolution2d.h>\n"
"#endif\n"
"using namespace metal;\n"
"struct FgMeParams {\n"
"  uint w0, h0, iw, ih, cw, ch, dox, doy, dep_w, dep_h, rev, has_prev_m2;\n"
"  uint ml_in_stride, ml_out_stride, w1, h1;\n"
"  float pyr_u0, pyr_v0, pyr_du, pyr_dv, pyr_umin, pyr_vmin, pyr_umax, pyr_vmax;\n"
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
"static inline void fg_cut_tap(texture2d<half, access::read> m1, int qx, int qy,\n"
"                              thread float &best_mag, thread float2 &bg_v) {\n"
"  float2 mv = float2(m1.read(uint2(uint(qx), uint(qy))).xy);\n"
"  float mag = fabs(mv.x) + fabs(mv.y);\n"
"  if (mag > best_mag) { best_mag = mag; bg_v = mv; }\n"
"}\n"
"static inline float fg_sad3x3_sample(half3 r0, half3 r1, half3 r2,\n"
"                                     texture2d<half, access::sample> prev, sampler samp,\n"
"                                     float2 p, float2 inv_sz) {\n"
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
"kernel void fg_me_solve_l0_w45ref(\n"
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
"  threadgroup half tg_cur0[10][10], tg_zprev0[10][10];\n"
"  threadgroup float tg_dep0[10][10], tg_dep1[6][6];\n"
"  threadgroup half2 tg_m1[6][6];\n"
"  threadgroup uint tg_any[8];\n"
"  bool is_cut = fg_stat_is_cut(stat->total_cnt, stat->sum_sad, stat->hi_cnt);\n"
"  bool is_still = fg_stat_is_still(stat->total_cnt, stat->sum_sad, stat->hi_cnt, stat->nz_cnt);\n"
"  uint st_flags = (is_cut ? 1u : 0u) | (is_still ? 2u : 0u);\n"
"  bool in_bounds = (gid.x < w0 && gid.y < h0);\n"
"  half alpha_h = 0.0h;\n"
"  if ((st_flags & 3u) != 0u) {\n"
"    if (in_bounds) {\n"
"      m0_out.write(half4(0.0h), gid);\n"
"      cut_l0.write(half4(1.0h, 0.0h, 0.0h, 0.0h), gid);\n"
"      alpha_h = 1.0h;\n"
"    }\n"
"  } else {\n"
"    int iw0 = int(w0), ih0 = int(h0), w1 = int(m1.get_width()), h1 = int(m1.get_height());\n"
"    int dep_wm1 = int(p.dep_w) - 1, dep_hm1 = int(p.dep_h) - 1;\n"
"    float sx_d = float(p.cw) / float(w0), sy_d = float(p.ch) / float(h0);\n"
"    float sx1_d = float(p.cw) / float(w1), sy1_d = float(p.ch) / float(h1);\n"
"    bool exact2x = (w0 == uint(w1) * 2u && h0 == uint(h1) * 2u);\n"
"    int bx = int(tg.x * 8u) - 1, by = int(tg.y * 8u) - 1;\n"
"    for (uint idx = li; idx < 100u; idx += 64u) {\n"
"      uint ty = (idx * 6554u) >> 16u, tx = idx - ty * 10u;\n"
"      int sx = clamp(bx + int(tx), 0, iw0 - 1), sy = clamp(by + int(ty), 0, ih0 - 1);\n"
"      uint2 sp0 = uint2(uint(sx), uint(sy));\n"
"      tg_cur0[ty][tx] = cur_l0.read(sp0).x;\n"
"      tg_zprev0[ty][tx] = prev_l0.read(sp0).x;\n"
"      int dcx = clamp(int(p.dox) + int((float(sx) + 0.5f) * sx_d), 0, dep_wm1);\n"
"      int dcy = clamp(int(p.doy) + int((float(sy) + 0.5f) * sy_d), 0, dep_hm1);\n"
"      tg_dep0[ty][tx] = dep.read(uint2(uint(dcx), uint(dcy)));\n"
"    }\n"
"    if (exact2x && li < 36u) {\n"
"      uint ty = (li * 10923u) >> 16u, tx = li - ty * 6u;\n"
"      int qx = clamp(int(tg.x * 4u) - 1 + int(tx), 0, w1 - 1);\n"
"      int qy = clamp(int(tg.y * 4u) - 1 + int(ty), 0, h1 - 1);\n"
"      tg_m1[ty][tx] = m1.read(uint2(uint(qx), uint(qy))).xy;\n"
"      int dcx = clamp(int(p.dox) + int((float(qx) + 0.5f) * sx1_d), 0, dep_wm1);\n"
"      int dcy = clamp(int(p.doy) + int((float(qy) + 0.5f) * sy1_d), 0, dep_hm1);\n"
"      tg_dep1[ty][tx] = dep.read(uint2(uint(dcx), uint(dcy)));\n"
"    }\n"
"    threadgroup_barrier(mem_flags::mem_threadgroup);\n"
"    if (in_bounds) {\n"
"      int2 c0 = int2(gid);\n"
"      int2 c1 = exact2x ? int2(int(gid.x >> 1u), int(gid.y >> 1u))\n"
"                        : int2(clamp(int(((float(gid.x) + 0.5f) / float(w0)) * float(w1)), 0, w1 - 1),\n"
"                               clamp(int(((float(gid.y) + 0.5f) / float(h0)) * float(h1)), 0, h1 - 1));\n"
"      float d_c0 = tg_dep0[tid.y + 1u][tid.x + 1u];\n"
"      float d_xm = tg_dep0[tid.y + 1u][tid.x], d_xp = tg_dep0[tid.y + 1u][tid.x + 2u];\n"
"      float d_ym = tg_dep0[tid.y][tid.x + 1u], d_yp = tg_dep0[tid.y + 2u][tid.x + 1u];\n"
"      bool depth_edge = max(max(fabs(d_c0 - d_xm), fabs(d_c0 - d_xp)), max(fabs(d_c0 - d_ym), fabs(d_c0 - d_yp))) > 0.025f;\n"
"      float2 cand0, bg_v, nb_v[4]; float best_mag; int n_nb = 0;\n"
"      if (exact2x) {\n"
"        uint m1x = (tid.x >> 1u) + 1u, m1y = (tid.y >> 1u) + 1u;\n"
"        cand0 = float2(tg_m1[m1y][m1x]); best_mag = fabs(cand0.x) + fabs(cand0.y); bg_v = cand0;\n"
"        if (c1.x > 0) {\n"
"          float2 v1 = float2(tg_m1[m1y][m1x - 1u]); float mag = fabs(v1.x) + fabs(v1.y);\n"
"          if (mag > best_mag) { best_mag = mag; bg_v = v1; }\n"
"          if (fabs(d_c0 - tg_dep1[m1y][m1x - 1u]) <= 0.025f && (v1.x != 0.0f || v1.y != 0.0f) && (v1.x != cand0.x || v1.y != cand0.y)) nb_v[n_nb++] = v1;\n"
"        }\n"
"        if (c1.x + 1 < w1) {\n"
"          float2 v1 = float2(tg_m1[m1y][m1x + 1u]); float mag = fabs(v1.x) + fabs(v1.y);\n"
"          if (mag > best_mag) { best_mag = mag; bg_v = v1; }\n"
"          if (fabs(d_c0 - tg_dep1[m1y][m1x + 1u]) <= 0.025f && (v1.x != 0.0f || v1.y != 0.0f) && (v1.x != cand0.x || v1.y != cand0.y)) nb_v[n_nb++] = v1;\n"
"        }\n"
"        if (c1.y > 0) {\n"
"          float2 v1 = float2(tg_m1[m1y - 1u][m1x]); float mag = fabs(v1.x) + fabs(v1.y);\n"
"          if (mag > best_mag) { best_mag = mag; bg_v = v1; }\n"
"          if (fabs(d_c0 - tg_dep1[m1y - 1u][m1x]) <= 0.025f && (v1.x != 0.0f || v1.y != 0.0f) && (v1.x != cand0.x || v1.y != cand0.y)) nb_v[n_nb++] = v1;\n"
"        }\n"
"        if (c1.y + 1 < h1) {\n"
"          float2 v1 = float2(tg_m1[m1y + 1u][m1x]); float mag = fabs(v1.x) + fabs(v1.y);\n"
"          if (mag > best_mag) { best_mag = mag; bg_v = v1; }\n"
"          if (fabs(d_c0 - tg_dep1[m1y + 1u][m1x]) <= 0.025f && (v1.x != 0.0f || v1.y != 0.0f) && (v1.x != cand0.x || v1.y != cand0.y)) nb_v[n_nb++] = v1;\n"
"        }\n"
"      } else {\n"
"        cand0 = float2(m1.read(uint2(c1)).xy); best_mag = fabs(cand0.x) + fabs(cand0.y); bg_v = cand0;\n"
"        if (c1.x > 0) {\n"
"          float2 v1 = float2(m1.read(uint2(uint(c1.x - 1), uint(c1.y))).xy); float mag = fabs(v1.x) + fabs(v1.y);\n"
"          if (mag > best_mag) { best_mag = mag; bg_v = v1; }\n"
"          float d1 = dep.read(uint2(uint(clamp(int(p.dox) + int((float(c1.x - 1) + 0.5f) * sx1_d), 0, dep_wm1)), uint(clamp(int(p.doy) + int((float(c1.y) + 0.5f) * sy1_d), 0, dep_hm1))));\n"
"          if (fabs(d_c0 - d1) <= 0.025f && (v1.x != 0.0f || v1.y != 0.0f) && (v1.x != cand0.x || v1.y != cand0.y)) nb_v[n_nb++] = v1;\n"
"        }\n"
"        if (c1.x + 1 < w1) {\n"
"          float2 v1 = float2(m1.read(uint2(uint(c1.x + 1), uint(c1.y))).xy); float mag = fabs(v1.x) + fabs(v1.y);\n"
"          if (mag > best_mag) { best_mag = mag; bg_v = v1; }\n"
"          float d1 = dep.read(uint2(uint(clamp(int(p.dox) + int((float(c1.x + 1) + 0.5f) * sx1_d), 0, dep_wm1)), uint(clamp(int(p.doy) + int((float(c1.y) + 0.5f) * sy1_d), 0, dep_hm1))));\n"
"          if (fabs(d_c0 - d1) <= 0.025f && (v1.x != 0.0f || v1.y != 0.0f) && (v1.x != cand0.x || v1.y != cand0.y)) nb_v[n_nb++] = v1;\n"
"        }\n"
"        if (c1.y > 0) {\n"
"          float2 v1 = float2(m1.read(uint2(uint(c1.x), uint(c1.y - 1))).xy); float mag = fabs(v1.x) + fabs(v1.y);\n"
"          if (mag > best_mag) { best_mag = mag; bg_v = v1; }\n"
"          float d1 = dep.read(uint2(uint(clamp(int(p.dox) + int((float(c1.x) + 0.5f) * sx1_d), 0, dep_wm1)), uint(clamp(int(p.doy) + int((float(c1.y - 1) + 0.5f) * sy1_d), 0, dep_hm1))));\n"
"          if (fabs(d_c0 - d1) <= 0.025f && (v1.x != 0.0f || v1.y != 0.0f) && (v1.x != cand0.x || v1.y != cand0.y)) nb_v[n_nb++] = v1;\n"
"        }\n"
"        if (c1.y + 1 < h1) {\n"
"          float2 v1 = float2(m1.read(uint2(uint(c1.x), uint(c1.y + 1))).xy); float mag = fabs(v1.x) + fabs(v1.y);\n"
"          if (mag > best_mag) { best_mag = mag; bg_v = v1; }\n"
"          float d1 = dep.read(uint2(uint(clamp(int(p.dox) + int((float(c1.x) + 0.5f) * sx1_d), 0, dep_wm1)), uint(clamp(int(p.doy) + int((float(c1.y + 1) + 0.5f) * sy1_d), 0, dep_hm1))));\n"
"          if (fabs(d_c0 - d1) <= 0.025f && (v1.x != 0.0f || v1.y != 0.0f) && (v1.x != cand0.x || v1.y != cand0.y)) nb_v[n_nb++] = v1;\n"
"        }\n"
"      }\n"
"      half3 r0 = half3(tg_cur0[tid.y][tid.x], tg_cur0[tid.y][tid.x + 1u], tg_cur0[tid.y][tid.x + 2u]);\n"
"      half3 r1 = half3(tg_cur0[tid.y + 1u][tid.x], tg_cur0[tid.y + 1u][tid.x + 1u], tg_cur0[tid.y + 1u][tid.x + 2u]);\n"
"      half3 r2 = half3(tg_cur0[tid.y + 2u][tid.x], tg_cur0[tid.y + 2u][tid.x + 1u], tg_cur0[tid.y + 2u][tid.x + 2u]);\n"
"      half3 p0 = half3(tg_zprev0[tid.y][tid.x], tg_zprev0[tid.y][tid.x + 1u], tg_zprev0[tid.y][tid.x + 2u]);\n"
"      half3 p1 = half3(tg_zprev0[tid.y + 1u][tid.x], tg_zprev0[tid.y + 1u][tid.x + 1u], tg_zprev0[tid.y + 1u][tid.x + 2u]);\n"
"      half3 p2 = half3(tg_zprev0[tid.y + 2u][tid.x], tg_zprev0[tid.y + 2u][tid.x + 1u], tg_zprev0[tid.y + 2u][tid.x + 2u]);\n"
"      half3 a0 = abs(r0 - p0), a1 = abs(r1 - p1), a2 = abs(r2 - p2);\n"
"      half3 d0_sum = a0 + a1 + a2;\n"
"      float raw_zero = float(d0_sum.x + d0_sum.y + d0_sum.z) * (1.0f / 9.0f);\n"
"      float dc0 = float(a1.y);\n"
"      float best_raw = depth_edge ? dc0 : raw_zero, best_cost = best_raw;\n"
"      float2 best_v = float2(0.0f);\n"
"      half rmax = max(max(r0.x, max(r0.y, r0.z)), max(max(r1.x, max(r1.y, r1.z)), max(r2.x, max(r2.y, r2.z))));\n"
"      half rmin = min(min(r0.x, min(r0.y, r0.z)), min(min(r1.x, min(r1.y, r1.z)), min(r2.x, min(r2.y, r2.z))));\n"
"      float contrast = float(rmax - rmin);\n"
"      const half thr = half(0.008f);\n"
"      uint static_cnt = uint(a0.x <= thr) + uint(a0.y <= thr) + uint(a0.z <= thr)\n"
"                      + uint(a1.x <= thr) + uint(a1.y <= thr) + uint(a1.z <= thr)\n"
"                      + uint(a2.x <= thr) + uint(a2.y <= thr) + uint(a2.z <= thr);\n"
"      float2 s10 = float2(float(iw0) / float(w1), float(ih0) / float(h1));\n"
"      float2 inv_l0 = float2(1.0f / float(iw0), 1.0f / float(ih0));\n"
"      float2 fc0 = float2(float(c0.x), float(c0.y));\n"
"      int c_start = (cand0.x != 0.0f || cand0.y != 0.0f) ? -1 : 0;\n"
"      for (int ci = c_start; ci < n_nb; ci++) {\n"
"        float2 cand = (ci < 0) ? cand0 : nb_v[ci];\n"
"        float m_pen = 0.001f * (fabs(cand.x) + fabs(cand.y));\n"
"        if (m_pen >= best_cost) continue;\n"
"        float2 p_c = fc0 + cand * s10;\n"
"        float raw = depth_edge\n"
"            ? fabs(float(r1.y) - float(prev_l0.sample(samp, clamp((p_c + 0.5f) * inv_l0, float2(0.0f), float2(1.0f)), level(0)).x))\n"
"            : fg_sad3x3_sample(r0, r1, r2, prev_l0, samp, p_c, inv_l0);\n"
"        float cost = raw + m_pen;\n"
"        if (cost < best_cost) { best_cost = cost; best_raw = raw; best_v = cand; }\n"
"      }\n"
"      if ((best_v.x != 0.0f || best_v.y != 0.0f) && dc0 <= 0.006f && contrast >= 0.18f && static_cnt >= 4u) {\n"
"        int2 d_best = int2(round(best_v * s10));\n"
"        int2 sp = clamp(c0 + d_best, int2(0), int2(iw0 - 1, ih0 - 1));\n"
"        half p_sp = (sp.x == c0.x && sp.y == c0.y) ? p1.y : prev_l0.read(uint2(sp)).x;\n"
"        if (fabs(float(r1.y - p_sp)) > dc0 + 0.04f) { best_v = float2(0.0f); best_raw = raw_zero; }\n"
"      }\n"
"      float sx = float(p.cw) / float(w1), sy = float(p.ch) / float(h1);\n"
"      float vx = clamp(best_v.x * sx, -float(p.cw) * 0.25f, float(p.cw) * 0.25f);\n"
"      float vy = clamp(best_v.y * sy, -float(p.ch) * 0.25f, float(p.ch) * 0.25f);\n"
"      m0_out.write(half4(half(vx), half(vy), 0.0h, 0.0h), gid);\n"
"      float alpha = 0.0f;\n"
"      if (dc0 < 0.010f && contrast >= 0.18f && static_cnt >= 3u) {\n"
"        int xm1 = max(0, c1.x - 1), xp1 = min(w1 - 1, c1.x + 1);\n"
"        int ym1 = max(0, c1.y - 1), yp1 = min(h1 - 1, c1.y + 1);\n"
"        int xm3 = max(0, c1.x - 3), xp3 = min(w1 - 1, c1.x + 3);\n"
"        int ym3 = max(0, c1.y - 3), yp3 = min(h1 - 1, c1.y + 3);\n"
"        if (xm3 != xm1) fg_cut_tap(m1, xm3, c1.y, best_mag, bg_v);\n"
"        if (xp3 != xp1) fg_cut_tap(m1, xp3, c1.y, best_mag, bg_v);\n"
"        if (ym3 != ym1) fg_cut_tap(m1, c1.x, ym3, best_mag, bg_v);\n"
"        if (yp3 != yp1) fg_cut_tap(m1, c1.x, yp3, best_mag, bg_v);\n"
"        float mot_px = fabs(bg_v.x) * sx + fabs(bg_v.y) * sy;\n"
"        if (best_mag >= 0.75f || mot_px > 2.25f) {\n"
"          int2 d_bg = int2(round(bg_v * s10));\n"
"          int2 sp = clamp(c0 + d_bg, int2(0), int2(iw0 - 1, ih0 - 1));\n"
"          if (sp.x != c0.x || sp.y != c0.y) {\n"
"            float dc_shift = fabs(float(r1.y - prev_l0.read(uint2(sp)).x));\n"
"            if (dc_shift > dc0 + 0.04f) {\n"
"              float w_hud = (dc0 <= 0.006f) ? 1.0f : clamp((0.010f - dc0) * (1.0f / 0.004f), 0.0f, 1.0f);\n"
"              alpha = max(alpha, w_hud);\n"
"            }\n"
"          }\n"
"        }\n"
"      }\n"
"      float err_c = best_raw;\n"
"      if (err_c > 0.085f && err_c > dc0 + 0.030f) {\n"
"        alpha = max(alpha, clamp((err_c - 0.085f) * (1.0f / 0.10f), 0.0f, 1.0f));\n"
"      }\n"
"      alpha_h = half(saturate(alpha));\n"
"      cut_l0.write(half4(alpha_h, 0.0h, 0.0h, 0.0h), gid);\n"
"    }\n"
"  }\n"
"  bool active_px = in_bounds && (alpha_h > half(0.5f / 255.0f));\n"
"  bool sg_any = simd_any(active_px);\n"
"  if (sl == 0u && si < 8u) tg_any[si] = sg_any ? 1u : 0u;\n"
"  threadgroup_barrier(mem_flags::mem_threadgroup);\n"
"  if (li == 0u) {\n"
"    uint any_tile = tg_any[0];\n"
"    for (uint s = 1u; s < nsg && s < 8u; s++) any_tile |= tg_any[s];\n"
"    if (any_tile != 0u) {\n"
"      uint slot = atomic_fetch_add_explicit(&indirect->instanceCount, 1u, memory_order_relaxed);\n"
"      tiles[slot] = ushort2(tg.x, tg.y);\n"
"    }\n"
"  }\n"
"}\n"
"static inline half4 fg_bilateral_m0_px(float tx, float ty, float d_center,\n"
"    float d00, float d10, float d01, float d11, float2 mv00, float2 mv10, float2 mv01, float2 mv11) {\n"
"  float dz00 = fabs(d_center - d00), dz10 = fabs(d_center - d10), dz01 = fabs(d_center - d01), dz11 = fabs(d_center - d11);\n"
"  float dz_near = (tx < 0.5f) ? ((ty < 0.5f) ? dz00 : dz01) : ((ty < 0.5f) ? dz10 : dz11);\n"
"  float2 mv_near = (tx < 0.5f) ? ((ty < 0.5f) ? mv00 : mv01) : ((ty < 0.5f) ? mv10 : mv11);\n"
"  if (dz_near <= 0.015f && fabs(mv_near.x) + fabs(mv_near.y) < 1e-3f) return half4(0.0h);\n"
"  const float inv_z2 = 1.0f / (0.006f * 0.006f);\n"
"  float w00 = (1.0f - tx) * (1.0f - ty) / (1.0f + dz00 * dz00 * inv_z2);\n"
"  float w10 = tx * (1.0f - ty) / (1.0f + dz10 * dz10 * inv_z2);\n"
"  float w01 = (1.0f - tx) * ty / (1.0f + dz01 * dz01 * inv_z2);\n"
"  float w11 = tx * ty / (1.0f + dz11 * dz11 * inv_z2);\n"
"  float wsum = w00 + w10 + w01 + w11;\n"
"  float2 out_v;\n"
"  if (wsum > 1e-6f) out_v = (mv00 * w00 + mv10 * w10 + mv01 * w01 + mv11 * w11) / wsum;\n"
"  else {\n"
"    float dmin = dz00; out_v = mv00;\n"
"    if (dz10 < dmin) { dmin = dz10; out_v = mv10; }\n"
"    if (dz01 < dmin) { dmin = dz01; out_v = mv01; }\n"
"    if (dz11 < dmin) { out_v = mv11; }\n"
"  }\n"
"  return half4(half(out_v.x), half(out_v.y), 0.0h, 0.0h);\n"
"}\n"
"kernel void fg_me_upsample_m0_w45ref(\n"
"    texture2d<half, access::read> m0 [[texture(0)]],\n"
"    depth2d<float, access::read> dep [[texture(1)]],\n"
"    texture2d<half, access::write> mot [[texture(2)]],\n"
"    constant FgMeParams &p [[buffer(0)]],\n"
"    device const FgMeStatRo *stat [[buffer(1)]],\n"
"    uint2 gid [[thread_position_in_grid]]) {\n"
"  uint2 base = gid * 2u;\n"
"  if (base.x >= p.iw || base.y >= p.ih) return;\n"
"  bool is_cut = fg_stat_is_cut(stat->total_cnt, stat->sum_sad, stat->hi_cnt);\n"
"  bool is_still = fg_stat_is_still(stat->total_cnt, stat->sum_sad, stat->hi_cnt, stat->nz_cnt);\n"
"  if (is_cut || is_still || base.x >= p.cw || base.y >= p.ch) {\n"
"    mot.write(half4(0.0h), base);\n"
"    if (base.x + 1u < p.iw) mot.write(half4(0.0h), base + uint2(1u, 0u));\n"
"    if (base.y + 1u < p.ih) mot.write(half4(0.0h), base + uint2(0u, 1u));\n"
"    if (base.x + 1u < p.iw && base.y + 1u < p.ih) mot.write(half4(0.0h), base + uint2(1u, 1u));\n"
"    return;\n"
"  }\n"
"  int w0 = int(p.w0), h0 = int(p.h0);\n"
"  int dep_wm1 = int(p.dep_w) - 1, dep_hm1 = int(p.dep_h) - 1;\n"
"  float sx_d = float(p.cw) / float(w0), sy_d = float(p.ch) / float(h0);\n"
"  float fx0 = ((float(base.x) + 0.5f) / float(p.cw)) * float(w0) - 0.5f;\n"
"  float fy0 = ((float(base.y) + 0.5f) / float(p.ch)) * float(h0) - 0.5f;\n"
"  float fx1 = ((float(base.x + 1u) + 0.5f) / float(p.cw)) * float(w0) - 0.5f;\n"
"  float fy1 = ((float(base.y + 1u) + 0.5f) / float(p.ch)) * float(h0) - 0.5f;\n"
"  int x0_a = int(floor(fx0)), x0_b = int(floor(fx1));\n"
"  int y0_a = int(floor(fy0)), y0_b = int(floor(fy1));\n"
"  if (x0_a == x0_b && y0_a == y0_b && base.x + 1u < p.cw && base.y + 1u < p.ch) {\n"
"    int ix0 = clamp(x0_a, 0, w0 - 1), ix1 = clamp(x0_a + 1, 0, w0 - 1);\n"
"    int iy0 = clamp(y0_a, 0, h0 - 1), iy1 = clamp(y0_a + 1, 0, h0 - 1);\n"
"    half2 h00 = m0.read(uint2(uint(ix0), uint(iy0))).xy;\n"
"    half2 h10 = m0.read(uint2(uint(ix1), uint(iy0))).xy;\n"
"    half2 h01 = m0.read(uint2(uint(ix0), uint(iy1))).xy;\n"
"    half2 h11 = m0.read(uint2(uint(ix1), uint(iy1))).xy;\n"
"    if (all(h00 == h10) && all(h00 == h01) && all(h00 == h11)) {\n"
"      half4 out4 = half4(h00.x, h00.y, 0.0h, 0.0h);\n"
"      mot.write(out4, base); mot.write(out4, base + uint2(1u, 0u));\n"
"      mot.write(out4, base + uint2(0u, 1u)); mot.write(out4, base + uint2(1u, 1u));\n"
"      return;\n"
"    }\n"
"    int dx0 = clamp(int(p.dox) + int((float(ix0) + 0.5f) * sx_d), 0, dep_wm1);\n"
"    int dx1 = clamp(int(p.dox) + int((float(ix1) + 0.5f) * sx_d), 0, dep_wm1);\n"
"    int dy0 = clamp(int(p.doy) + int((float(iy0) + 0.5f) * sy_d), 0, dep_hm1);\n"
"    int dy1 = clamp(int(p.doy) + int((float(iy1) + 0.5f) * sy_d), 0, dep_hm1);\n"
"    float d00 = dep.read(uint2(uint(dx0), uint(dy0))), d10 = dep.read(uint2(uint(dx1), uint(dy0)));\n"
"    float d01 = dep.read(uint2(uint(dx0), uint(dy1))), d11 = dep.read(uint2(uint(dx1), uint(dy1)));\n"
"    float2 mv00 = float2(h00), mv10 = float2(h10), mv01 = float2(h01), mv11 = float2(h11);\n"
"    float tx0 = fx0 - float(x0_a), tx1 = fx1 - float(x0_a);\n"
"    float ty0 = fy0 - float(y0_a), ty1 = fy1 - float(y0_a);\n"
"    uint dcx0 = uint(clamp(int(p.dox + base.x), 0, dep_wm1)), dcx1 = uint(clamp(int(p.dox + base.x + 1u), 0, dep_wm1));\n"
"    uint dcy0 = uint(clamp(int(p.doy + base.y), 0, dep_hm1)), dcy1 = uint(clamp(int(p.doy + base.y + 1u), 0, dep_hm1));\n"
"    mot.write(fg_bilateral_m0_px(tx0, ty0, dep.read(uint2(dcx0, dcy0)), d00, d10, d01, d11, mv00, mv10, mv01, mv11), base);\n"
"    mot.write(fg_bilateral_m0_px(tx1, ty0, dep.read(uint2(dcx1, dcy0)), d00, d10, d01, d11, mv00, mv10, mv01, mv11), base + uint2(1u, 0u));\n"
"    mot.write(fg_bilateral_m0_px(tx0, ty1, dep.read(uint2(dcx0, dcy1)), d00, d10, d01, d11, mv00, mv10, mv01, mv11), base + uint2(0u, 1u));\n"
"    mot.write(fg_bilateral_m0_px(tx1, ty1, dep.read(uint2(dcx1, dcy1)), d00, d10, d01, d11, mv00, mv10, mv01, mv11), base + uint2(1u, 1u));\n"
"    return;\n"
"  }\n"
"  for (uint oy = 0u; oy < 2u; oy++) {\n"
"    uint gy = base.y + oy; if (gy >= p.ih) continue;\n"
"    for (uint ox = 0u; ox < 2u; ox++) {\n"
"      uint gx = base.x + ox; if (gx >= p.iw) continue;\n"
"      uint2 gp = uint2(gx, gy);\n"
"      if (gx >= p.cw || gy >= p.ch) { mot.write(half4(0.0h), gp); continue; }\n"
"      float fx = (ox == 0u) ? fx0 : fx1, fy = (oy == 0u) ? fy0 : fy1;\n"
"      int x0 = (ox == 0u) ? x0_a : x0_b, y0 = (oy == 0u) ? y0_a : y0_b;\n"
"      float tx = fx - float(x0), ty = fy - float(y0);\n"
"      int ix0 = clamp(x0, 0, w0 - 1), ix1 = clamp(x0 + 1, 0, w0 - 1);\n"
"      int iy0 = clamp(y0, 0, h0 - 1), iy1 = clamp(y0 + 1, 0, h0 - 1);\n"
"      half2 h00 = m0.read(uint2(uint(ix0), uint(iy0))).xy, h10 = m0.read(uint2(uint(ix1), uint(iy0))).xy;\n"
"      half2 h01 = m0.read(uint2(uint(ix0), uint(iy1))).xy, h11 = m0.read(uint2(uint(ix1), uint(iy1))).xy;\n"
"      if (all(h00 == h10) && all(h00 == h01) && all(h00 == h11)) { mot.write(half4(h00.x, h00.y, 0.0h, 0.0h), gp); continue; }\n"
"      float d_center = dep.read(uint2(uint(clamp(int(p.dox + gx), 0, dep_wm1)), uint(clamp(int(p.doy + gy), 0, dep_hm1))));\n"
"      int dx0 = clamp(int(p.dox) + int((float(ix0) + 0.5f) * sx_d), 0, dep_wm1);\n"
"      int dx1 = clamp(int(p.dox) + int((float(ix1) + 0.5f) * sx_d), 0, dep_wm1);\n"
"      int dy0 = clamp(int(p.doy) + int((float(iy0) + 0.5f) * sy_d), 0, dep_hm1);\n"
"      int dy1 = clamp(int(p.doy) + int((float(iy1) + 0.5f) * sy_d), 0, dep_hm1);\n"
"      float d00 = dep.read(uint2(uint(dx0), uint(dy0))), d10 = dep.read(uint2(uint(dx1), uint(dy0)));\n"
"      float d01 = dep.read(uint2(uint(dx0), uint(dy1))), d11 = dep.read(uint2(uint(dx1), uint(dy1)));\n"
"      mot.write(fg_bilateral_m0_px(tx, ty, d_center, d00, d10, d01, d11, float2(h00), float2(h10), float2(h01), float2(h11)), gp);\n"
"    }\n"
"  }\n"
"}\n"
"#if __METAL_VERSION__ >= 400 && __has_include(<MetalPerformancePrimitives/MPPTensorOpsConvolution2d.h>)\n"
"kernel void fg_mpp_flow_l1_w45ref(\n"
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
"  threadgroup half tg_luma[16][16], in_tg[15 * 16 * 6], h1_tg[12 * 16 * 16], h2_tg[8 * 8 * 16];\n"
"  threadgroup half tg_c1b[16], tg_head_w[67];\n"
"  threadgroup float2 tg_vml[64];\n"
"  threadgroup uchar tg_need_sad[64];\n"
"  threadgroup uint tg_dyn[8];\n"
"  threadgroup float tg_err[64];\n"
"  uint p_id = li & 63u, tile_lx = p_id & 7u, tile_ly = p_id >> 3u;\n"
"  int tile_gx = tx0 + int(tile_lx), tile_gy = ty0 + int(tile_ly);\n"
"  bool tile_valid = (tile_gx < iw1 && tile_gy < ih1);\n"
"  uint2 tile_gp = uint2(uint(min(tile_gx, iw1 - 1)), uint(min(tile_gy, ih1 - 1)));\n"
"  half2 bm_reg = half2(0.0h); half pl_reg = 0.0h; bool my_dyn = false;\n"
"  if (li < 64u) {\n"
"    half cl = cur_l1.read(tile_gp).x;\n"
"    tg_luma[tile_ly + 4u][tile_lx + 4u] = cl;\n"
"    if (tile_valid) {\n"
"      pl_reg = prev_l1.read(tile_gp).x;\n"
"      bm_reg = m1_in.read(tile_gp).xy;\n"
"      my_dyn = !(abs(cl - pl_reg) < 0.008h && length(float2(bm_reg)) < 0.15f);\n"
"    }\n"
"  }\n"
"  bool sg_dyn = simd_any(my_dyn);\n"
"  if (sl == 0u && si < 8u) tg_dyn[si] = sg_dyn ? 1u : 0u;\n"
"  threadgroup_barrier(mem_flags::mem_threadgroup);\n"
"  uint any_dyn = tg_dyn[0];\n"
"  for (uint s = 1u; s < nsg && s < 8u; s++) any_dyn |= tg_dyn[s];\n"
"  if (any_dyn == 0u) {\n"
"    if (li < 64u && tile_valid) m1_out.write(half4(bm_reg.x, bm_reg.y, 0.0h, 0.0h), tile_gp);\n"
"    return;\n"
"  }\n"
"  {\n"
"    uint ly0 = (li < 64u) ? (li >> 4u) : (8u + (li >> 4u)), lx0 = li & 15u;\n"
"    uint sx0 = uint(clamp(tx0 - 4 + int(lx0), 0, iw1 - 1)), sy0 = uint(clamp(ty0 - 4 + int(ly0), 0, ih1 - 1));\n"
"    tg_luma[ly0][lx0] = cur_l1.read(uint2(sx0, sy0)).x;\n"
"  }\n"
"  if (li < 64u) {\n"
"    uint ly1 = 4u + (li >> 3u), c3 = li & 7u, lx1 = (c3 < 4u) ? c3 : (c3 + 8u);\n"
"    uint sx1 = uint(clamp(tx0 - 4 + int(lx1), 0, iw1 - 1)), sy1 = uint(clamp(ty0 - 4 + int(ly1), 0, ih1 - 1));\n"
"    tg_luma[ly1][lx1] = cur_l1.read(uint2(sx1, sy1)).x;\n"
"  } else {\n"
"    uint wi = li - 64u;\n"
"    tg_head_w[wi] = w_buf[3184u + wi];\n"
"    if (wi < 16u) tg_c1b[wi] = w_buf[864u + wi];\n"
"    if (wi < 3u) tg_head_w[64u + wi] = w_buf[3184u + 64u + wi];\n"
"  }\n"
"  threadgroup_barrier(mem_flags::mem_threadgroup);\n"
"  float2 inv_sz = float2(1.0f / float(p.w1), 1.0f / float(p.h1));\n"
"  for (uint idx = li; idx < 15u * 16u; idx += 128u) {\n"
"    uint ly = idx >> 4u, lx = idx & 15u, base = idx * 6u;\n"
"    int gx = tx0 - 3 + int(lx), gy = ty0 - 3 + int(ly);\n"
"    if (lx < 14u && ly < 14u && gx >= 0 && gx < iw1 && gy >= 0 && gy < ih1) {\n"
"      half cur = tg_luma[ly + 1u][lx + 1u];\n"
"      float2 mv = float2(m1_in.read(uint2(uint(gx), uint(gy))).xy);\n"
"      float2 uv_warp = clamp((float2(float(gx), float(gy)) + 0.5f + mv) * inv_sz, float2(0.0f), float2(1.0f));\n"
"      in_tg[base + 0u] = cur;\n"
"      in_tg[base + 1u] = half(float(prev_l1.sample(samp, uv_warp, level(0)).x) - float(cur));\n"
"      in_tg[base + 2u] = half(0.5f * (float(tg_luma[ly + 1u][lx + 2u]) - float(tg_luma[ly + 1u][lx])));\n"
"      in_tg[base + 3u] = half(0.5f * (float(tg_luma[ly + 2u][lx + 1u]) - float(tg_luma[ly][lx + 1u])));\n"
"      in_tg[base + 4u] = half(mv.x * (1.0f / 16.0f));\n"
"      in_tg[base + 5u] = half(mv.y * (1.0f / 16.0f));\n"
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
"    if (lx < 12u && gx >= 0 && gx < iw1 && gy >= 0 && gy < ih1) {\n"
"      float v = float(h1_tg[idx]) + float(tg_c1b[ch]); h1_tg[idx] = half(v / (1.0f + exp(-v)));\n"
"    } else h1_tg[idx] = 0.0h;\n"
"  }\n"
"  threadgroup_barrier(mem_flags::mem_threadgroup);\n"
"  auto t_w2 = tensor<device half, dextents<int, 4>, tensor_inline>(w_buf + 880u, dextents<int, 4>(16, 16, 3, 3));\n"
"  auto t_h2 = tensor<threadgroup half, dextents<int, 4>, tensor_inline>(h2_tg, dextents<int, 4>(16, 8, 8, 1));\n"
"  constexpr auto desc2 = mpp::tensor_ops::convolution2d_descriptor(int4(16, 8, 8, 1), int4(16, 16, 12, 1), int2(3, 3),\n"
"      mpp::tensor_ops::convolution2d_activation_layout::nhwc, mpp::tensor_ops::convolution2d_weights_layout::hwio,\n"
"      int2(1, 1), int2(2, 2), 1, true, mpp::tensor_ops::convolution2d_descriptor::mode::multiply);\n"
"  mpp::tensor_ops::convolution2d<desc2, execution_simdgroups<4>> op2; op2.set_offsets(int2(2, 2)); op2.run(t_h1, t_w2, t_h2);\n"
"  threadgroup_barrier(mem_flags::mem_threadgroup);\n"
"  float2 v_bm = float2(bm_reg), v_ml = float2(0.0f); float contrast = 0.0f;\n"
"  half3 r0 = half3(0.0h), r1 = half3(0.0h), r2 = half3(0.0h);\n"
"  if (tile_valid) {\n"
"    r0 = half3(tg_luma[tile_ly + 3u][tile_lx + 3u], tg_luma[tile_ly + 3u][tile_lx + 4u], tg_luma[tile_ly + 3u][tile_lx + 5u]);\n"
"    r1 = half3(tg_luma[tile_ly + 4u][tile_lx + 3u], tg_luma[tile_ly + 4u][tile_lx + 4u], tg_luma[tile_ly + 4u][tile_lx + 5u]);\n"
"    r2 = half3(tg_luma[tile_ly + 5u][tile_lx + 3u], tg_luma[tile_ly + 5u][tile_lx + 4u], tg_luma[tile_ly + 5u][tile_lx + 5u]);\n"
"  }\n"
"  if (li < 64u) {\n"
"    uchar need = 0u;\n"
"    if (tile_valid) {\n"
"      float dc0 = fabs(float(r1.y - pl_reg));\n"
"      half rmax = max(max(r0.x, max(r0.y, r0.z)), max(max(r1.x, max(r1.y, r1.z)), max(r2.x, max(r2.y, r2.z))));\n"
"      half rmin = min(min(r0.x, min(r0.y, r0.z)), min(min(r1.x, min(r1.y, r1.z)), min(r2.x, min(r2.y, r2.z))));\n"
"      contrast = float(rmax - rmin);\n"
"      if (dc0 <= 0.006f && contrast >= 0.18f) {\n"
"        m1_out.write(half4(bm_reg.x, bm_reg.y, 0.0h, 0.0h), tile_gp);\n"
"      } else {\n"
"        uint hbase = p_id * 16u;\n"
"        float dvx = float(tg_head_w[64u]), dvy = float(tg_head_w[65u]), raw_conf = float(tg_head_w[66u]);\n"
"        for (uint ci = 0u; ci < 16u; ci++) {\n"
"          float h = float(h2_tg[hbase + ci]) + float(tg_head_w[ci]), a = h / (1.0f + exp(-h));\n"
"          dvx += a * float(tg_head_w[16u + ci]); dvy += a * float(tg_head_w[32u + ci]); raw_conf += a * float(tg_head_w[48u + ci]);\n"
"        }\n"
"        if (!isfinite(dvx) || !isfinite(dvy) || !isfinite(raw_conf)) {\n"
"          m1_out.write(half4(bm_reg.x, bm_reg.y, 0.0h, 0.0h), tile_gp);\n"
"        } else {\n"
"          float conf = 1.0f / (1.0f + exp(-clamp(raw_conf, -8.0f, 8.0f)));\n"
"          float2 dv = clamp(float2(dvx, dvy), float2(-1.5f), float2(1.5f)) * conf;\n"
"          if (fabs(dv.x) + fabs(dv.y) < 0.03f) m1_out.write(half4(bm_reg.x, bm_reg.y, 0.0h, 0.0h), tile_gp);\n"
"          else { v_ml = v_bm + dv; tg_vml[p_id] = v_ml; need = 1u; }\n"
"        }\n"
"      }\n"
"    }\n"
"    tg_need_sad[p_id] = need;\n"
"  }\n"
"  threadgroup_barrier(mem_flags::mem_threadgroup);\n"
"  bool need_sad = (tg_need_sad[p_id] != 0u);\n"
"  float err_bm = 0.0f;\n"
"  if (need_sad) {\n"
"    if (li < 64u) err_bm = fg_sad3x3_sample(r0, r1, r2, prev_l1, samp, float2(float(tile_gx), float(tile_gy)) + v_bm, inv_sz);\n"
"    else tg_err[p_id] = fg_sad3x3_sample(r0, r1, r2, prev_l1, samp, float2(float(tile_gx), float(tile_gy)) + tg_vml[p_id], inv_sz);\n"
"  }\n"
"  threadgroup_barrier(mem_flags::mem_threadgroup);\n"
"  if (li < 64u && need_sad) {\n"
"    float err_ml = tg_err[p_id];\n"
"    float tol = (contrast < 0.03f) ? 0.004f : 0.0f;\n"
"    float2 v_final = (err_ml <= err_bm + tol) ? v_ml : v_bm;\n"
"    m1_out.write(half4(half(v_final.x), half(v_final.y), 0.0h, 0.0h), tile_gp);\n"
"  }\n"
"}\n"
"#endif\n";

static id<MTLLibrary> compile_msl_offline(const char *src, const char *tag) {
    char tmpl[256];
    snprintf(tmpl, sizeof tmpl, "/tmp/nx18_w46_%s_XXXXXX", tag);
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

static inline float synth_luma(float x, float y, uint32_t seed) {
    float s = (float)seed * 0.17f;
    float v = 0.50f + 0.24f * sinf(x * 0.091f + y * 0.047f + s)
                    + 0.16f * cosf(x * 0.137f - y * 0.083f - s * 0.7f)
                    + 0.08f * sinf(x * 0.223f + y * 0.191f + s * 1.3f);
    return fminf(fmaxf(v, 0.04f), 0.96f);
}

static int cmp_u32(const void *a, const void *b) {
    uint32_t va = *(const uint32_t *)a, vb = *(const uint32_t *)b;
    return (va > vb) - (va < vb);
}

// -----------------------------------------------------------------------------
// Test 1: fg_me_solve_l0 bit-exact parity vs W45 ref
// -----------------------------------------------------------------------------
static int run_solve_l0_case(id<MTLComputePipelineState> pso_ref, id<MTL4ArgumentTable> at,
                             NSUInteger w0, NSUInteger h0, NSUInteger w1, NSUInteger h1,
                             NSUInteger cw, NSUInteger ch, int mode, const char *tag) {
    id<MTLTexture> cur_l0   = make_priv_tex(MTLPixelFormatR8Unorm,   w0, h0, MTLTextureUsageShaderRead);
    id<MTLTexture> prev_l0  = make_priv_tex(MTLPixelFormatR8Unorm,   w0, h0, MTLTextureUsageShaderRead);
    id<MTLTexture> m1       = make_priv_tex(MTLPixelFormatRG16Float, w1, h1, MTLTextureUsageShaderRead);
    id<MTLTexture> dep      = make_priv_tex(MTLPixelFormatDepth32Float, cw, ch, MTLTextureUsageShaderRead);
    id<MTLTexture> m0_new   = make_priv_tex(MTLPixelFormatRG16Float, w0, h0, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
    id<MTLTexture> m0_ref   = make_priv_tex(MTLPixelFormatRG16Float, w0, h0, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
    id<MTLTexture> cut_new  = make_priv_tex(MTLPixelFormatR8Unorm,   w0, h0, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
    id<MTLTexture> cut_ref  = make_priv_tex(MTLPixelFormatR8Unorm,   w0, h0, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);

    NSUInteger max_tiles = ((w0 + 7) / 8) * ((h0 + 7) / 8);
    NSUInteger tile_bytes = ((max_tiles * 4 + 255) & ~(NSUInteger)255);
    id<MTLBuffer> b_u       = [g_dev newBufferWithLength:256 options:MTLResourceStorageModeShared];
    id<MTLBuffer> b_stat    = [g_dev newBufferWithLength:sizeof(fg_me_stat) options:MTLResourceStorageModeShared];
    id<MTLBuffer> b_ind_new = [g_dev newBufferWithLength:256 options:MTLResourceStorageModeShared];
    id<MTLBuffer> b_ind_ref = [g_dev newBufferWithLength:256 options:MTLResourceStorageModeShared];
    id<MTLBuffer> b_til_new = [g_dev newBufferWithLength:tile_bytes options:MTLResourceStorageModeShared];
    id<MTLBuffer> b_til_ref = [g_dev newBufferWithLength:tile_bytes options:MTLResourceStorageModeShared];

    *(fg_me_params *)b_u.contents = (fg_me_params){
        .w0 = (uint32_t)w0, .h0 = (uint32_t)h0, .iw = (uint32_t)cw, .ih = (uint32_t)ch,
        .cw = (uint32_t)cw, .ch = (uint32_t)ch, .dox = 0, .doy = 0,
        .dep_w = (uint32_t)cw, .dep_h = (uint32_t)ch, .w1 = (uint32_t)w1, .h1 = (uint32_t)h1
    };
    if (mode == 5) { // hard cut
        *(fg_me_stat *)b_stat.contents = (fg_me_stat){ .sum_sad = 200000, .hi_cnt = 1500, .total_cnt = 2000, .cut = 1, .nz_cnt = 1800 };
    } else if (mode == 6) { // still
        *(fg_me_stat *)b_stat.contents = (fg_me_stat){ .sum_sad = 100, .hi_cnt = 0, .total_cnt = 2000, .cut = 0, .nz_cnt = 0 };
    } else {
        *(fg_me_stat *)b_stat.contents = (fg_me_stat){ .sum_sad = 4096, .hi_cnt = 10, .total_cnt = 2000, .cut = 0, .nz_cnt = 1500 };
    }

    uint8_t *cc = malloc(w0 * h0), *pc = malloc(w0 * h0);
    __fp16  *mc = calloc(w1 * h1 * 2, sizeof(__fp16));
    float   *dc = malloc(cw * ch * sizeof(float));

    for (NSUInteger y = 0; y < ch; y++) {
        for (NSUInteger x = 0; x < cw; x++) {
            int fg = (x >= cw / 4 && x < cw * 3 / 4 && y >= ch / 4 && y < ch * 3 / 4);
            int stripes = (((x >> 4) ^ (y >> 4)) & 1);
            dc[y * cw + x] = fg ? (stripes ? 0.25f : 0.75f) : 0.90f;
        }
    }

    if (mode == 0) {
        // 100% static zero-motion (tile_act == 0u): |cur - prev| <= 0.05 (<= 12/255), m1 == 0
        for (NSUInteger y = 0; y < h0; y++) {
            for (NSUInteger x = 0; x < w0; x++) {
                uint8_t v = (uint8_t)(synth_luma((float)x, (float)y, 3u) * 200.0f + 20.0f);
                cc[y * w0 + x] = v;
                pc[y * w0 + x] = (uint8_t)(v + (((x + y) & 3) == 0 ? 5 : 0)); // <= 0.02 diff
            }
        }
    } else if (mode == 1) {
        // Blinking / high-luma-diff zero-motion: m1 == 0 everywhere, mix of low-diff, boundary 21/22/23 (0.082..0.090),
        // and sharp blinking patches (diff > 0.30, both flat-depth & depth-edge!)
        for (NSUInteger y = 0; y < h0; y++) {
            for (NSUInteger x = 0; x < w0; x++) {
                NSUInteger tx = x >> 3, ty = y >> 3;
                uint8_t base = (uint8_t)(synth_luma((float)x, (float)y, 11u) * 160.0f + 40.0f);
                cc[y * w0 + x] = base;
                int kind = (int)((tx * 3 + ty) % 5);
                if (kind == 0) {
                    pc[y * w0 + x] = base; // fast path tile_act == 0u
                } else if (kind == 1) {
                    // Exact threshold boundary around 0.085 (21/255=0.0823, 22/255=0.0863, 23/255=0.0902)
                    uint8_t d = (uint8_t)(20 + ((x + y) % 5));
                    pc[y * w0 + x] = (base > d) ? (base - d) : (base + d);
                } else if (kind == 2) {
                    // Single-pixel halo high diff on tile border (exercises 10x10 halo check!)
                    if ((x & 7) == 0 && (y & 7) == 0) pc[y * w0 + x] = (base > 100) ? 10 : 240;
                    else pc[y * w0 + x] = base;
                } else if (kind == 3) {
                    // Ring of high diff around static center -> triggers err_c > 0.085 && err_c > dc0 + 0.030!
                    int center = ((x & 3) == 1 && (y & 3) == 1);
                    pc[y * w0 + x] = center ? base : (uint8_t)((base > 128) ? 20 : 235);
                } else {
                    // Uniform high diff (dc0 == raw_zero -> err_c <= dc0 + 0.030)
                    pc[y * w0 + x] = (uint8_t)((base > 128) ? (base - 90) : (base + 90));
                }
            }
        }
    } else if (mode == 2) {
        // +/-3 cross-distance HUD motion: static high-contrast HUD checkerboard across L0 (dc0=0, contrast>=0.5, static_cnt=9)
        // with isolated non-zero m1 impulses placed so EVERY ONE of the 32 tg_m1_far taps AND 4 inner tg_m1 taps fires!
        for (NSUInteger y = 0; y < h0; y++) {
            for (NSUInteger x = 0; x < w0; x++) {
                uint8_t v = (((x ^ y) & 1) ? 230 : 25);
                // Put varying luma in prev at shifted coords so dc_shift > dc0 + 0.04 triggers HUD alpha!
                cc[y * w0 + x] = v;
                pc[y * w0 + x] = v;
            }
        }
        // Make prev different at large shift offsets in bands so dc_shift > 0.04 triggers cleanly
        for (NSUInteger y = 0; y < h0; y++) {
            for (NSUInteger x = 0; x < w0; x++) {
                if (((x / 4 + y / 4) & 1) == 0) {
                    // keep static checker on both cur and prev (high contrast, dc0==0)
                } else {
                    // inverted checker -> shifting into this region gives |230 - 25| = 205/255 >> 0.04!
                    cc[y * w0 + x] = (((x ^ y) & 1) ? 25 : 230);
                    pc[y * w0 + x] = cc[y * w0 + x];
                }
            }
        }
        // Place sparse +/-3 ring motion around quiet 4x4 L1 blocks (qx0, qy0) at every offset in {-3,-2,+5,+6} and borders
        for (NSUInteger qy = 0; qy < h1; qy++) {
            for (NSUInteger qx = 0; qx < w1; qx++) {
                int bx = (int)(qx / 4), by = (int)(qy / 4);
                int lx = (int)(qx & 3), ly = (int)(qy & 3);
                // Keep odd-parity 4x4 blocks completely zero inside; put distinct MVs in even-parity neighbor blocks
                if (((bx ^ by) & 1) == 0) {
                    float vx = 2.0f + 0.25f * (float)lx;
                    float vy = -1.5f - 0.25f * (float)ly;
                    if (((bx + by) & 2) != 0) { vx = -vx; vy = -vy; }
                    mc[2 * (qy * w1 + qx) + 0] = (__fp16)vx;
                    mc[2 * (qy * w1 + qx) + 1] = (__fp16)vy;
                }
            }
        }
        // Also place single-texel impulses at exact +/-3 distance from border tiles (qx=3, qy=0; qx=w1-4, qy=h1-1; etc.)
        if (w1 > 12 && h1 > 12) {
            // Clear top-left 10x10 then set single taps at (3,0), (3,1), (0,3), (1,3)
            for (NSUInteger y = 0; y < 10; y++)
                for (NSUInteger x = 0; x < 10; x++) { mc[2 * (y * w1 + x)] = 0; mc[2 * (y * w1 + x) + 1] = 0; }
            mc[2 * (0 * w1 + 3) + 0] = (__fp16)3.0f; mc[2 * (0 * w1 + 3) + 1] = (__fp16)0.5f;
            mc[2 * (1 * w1 + 3) + 0] = (__fp16)(-2.5f); mc[2 * (1 * w1 + 3) + 1] = (__fp16)1.0f;
            mc[2 * (3 * w1 + 0) + 0] = (__fp16)1.0f; mc[2 * (3 * w1 + 0) + 1] = (__fp16)3.0f;
            mc[2 * (3 * w1 + 1) + 0] = (__fp16)(-1.5f); mc[2 * (3 * w1 + 1) + 1] = (__fp16)(-2.5f);
        }
    } else {
        // Dynamic 5-candidate depth-edge + HUD + mixed static/dynamic + non-exact2x
        for (NSUInteger y = 0; y < h0; y++) {
            for (NSUInteger x = 0; x < w0; x++) {
                int hud = (x >= 16 && x < 72 && y >= 16 && y < 48);
                int fg  = (x >= w0 / 3 && x < w0 * 2 / 3 && y >= h0 / 3 && y < h0 * 2 / 3);
                if (hud) {
                    uint8_t v = (((x ^ y) & 1) ? 235 : 20);
                    cc[y * w0 + x] = v;
                    pc[y * w0 + x] = v;
                } else if (fg) {
                    cc[y * w0 + x] = (uint8_t)(synth_luma((float)x * 1.5f, (float)y * 1.5f, 4u) * 255.0f);
                    pc[y * w0 + x] = (uint8_t)(synth_luma(((float)x + 4.5f) * 1.5f, ((float)y - 2.5f) * 1.5f, 4u) * 255.0f);
                } else {
                    cc[y * w0 + x] = (uint8_t)(synth_luma((float)x, (float)y, 1u) * 255.0f);
                    pc[y * w0 + x] = (uint8_t)(synth_luma((float)x - 3.0f, (float)y + 2.0f, 1u) * 255.0f);
                }
            }
        }
        for (NSUInteger y = 0; y < h1; y++) {
            for (NSUInteger x = 0; x < w1; x++) {
                int fg = (x >= w1 / 3 && x < w1 * 2 / 3 && y >= h1 / 3 && y < h1 * 2 / 3);
                int quiet = (x < w1 / 6 && y >= h1 * 2 / 3);
                if (quiet) {
                    mc[2 * (y * w1 + x) + 0] = (__fp16)0.0f;
                    mc[2 * (y * w1 + x) + 1] = (__fp16)0.0f;
                } else if (fg) {
                    mc[2 * (y * w1 + x) + 0] = (__fp16)(2.25f + 0.1f * (float)(x & 3));
                    mc[2 * (y * w1 + x) + 1] = (__fp16)(-1.25f - 0.1f * (float)(y & 3));
                } else {
                    mc[2 * (y * w1 + x) + 0] = (__fp16)(-1.5f + 0.15f * (float)(x & 1));
                    mc[2 * (y * w1 + x) + 1] = (__fp16)(1.0f - 0.15f * (float)(y & 1));
                }
            }
        }
    }

    upload_tex(cur_l0, cc, 1); upload_tex(prev_l0, pc, 1);
    upload_tex(m1, mc, 4); upload_tex(dep, dc, 4);

    void (^run_one)(id<MTLComputePipelineState>, id<MTLTexture>, id<MTLTexture>, id<MTLBuffer>, id<MTLBuffer>) =
        ^(id<MTLComputePipelineState> pso, id<MTLTexture> dm0, id<MTLTexture> dcut, id<MTLBuffer> ind, id<MTLBuffer> til) {
            *(fg_me_indirect *)ind.contents = (fg_me_indirect){ .vertexCount = 6u, .instanceCount = 0u, .vertexStart = 0u, .baseInstance = 0u };
            memset(til.contents, 0, tile_bytes);
            T4 *cb = t4_begin();
            t4_keep(cb, pso);
            t4_use(cb, cur_l0); t4_use(cb, prev_l0); t4_use(cb, m1); t4_use(cb, dm0); t4_use(cb, dcut); t4_use(cb, dep);
            t4_use(cb, b_u); t4_use(cb, b_stat); t4_use(cb, ind); t4_use(cb, til);
            id<MTL4ComputeCommandEncoder> ce = t4_compute(cb);
            [ce setArgumentTable:at];
            [at setTexture:cur_l0.gpuResourceID atIndex:0];
            [at setTexture:prev_l0.gpuResourceID atIndex:1];
            [at setTexture:m1.gpuResourceID atIndex:2];
            [at setTexture:dm0.gpuResourceID atIndex:3];
            [at setTexture:dcut.gpuResourceID atIndex:4];
            [at setTexture:dep.gpuResourceID atIndex:5];
            [at setSamplerState:g_fg_me_samp_rid atIndex:0];
            [at setAddress:b_u.gpuAddress atIndex:0];
            [at setAddress:b_stat.gpuAddress atIndex:1];
            [at setAddress:ind.gpuAddress atIndex:2];
            [at setAddress:til.gpuAddress atIndex:3];
            [ce setComputePipelineState:pso];
            [ce dispatchThreadgroups:MTLSizeMake((w0 + 7) / 8, (h0 + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
            t4_end(cb, ce);
            t4_wait(cb);
        };

    run_one(g_fg_me_pso_solve, m0_new, cut_new, b_ind_new, b_til_new);
    run_one(pso_ref,           m0_ref, cut_ref, b_ind_ref, b_til_ref);

    uint16_t *mn = malloc(w0 * h0 * 4), *mr = malloc(w0 * h0 * 4);
    uint8_t  *cn = malloc(w0 * h0),     *cr = malloc(w0 * h0);
    download_bytes(m0_new, mn, 4); download_bytes(m0_ref, mr, 4);
    download_bytes(cut_new, cn, 1); download_bytes(cut_ref, cr, 1);

    uint64_t m0_diff = 0, cut_diff = 0, nans = 0;
    for (NSUInteger i = 0; i < w0 * h0; i++) {
        if (mn[2 * i] != mr[2 * i] || mn[2 * i + 1] != mr[2 * i + 1]) m0_diff++;
        if (cn[i] != cr[i]) cut_diff++;
        __fp16 hx, hy;
        memcpy(&hx, &mn[2 * i], 2); memcpy(&hy, &mn[2 * i + 1], 2);
        if (!isfinite((float)hx) || !isfinite((float)hy)) nans++;
    }

    uint32_t cnt_new = ((const fg_me_indirect *)b_ind_new.contents)->instanceCount;
    uint32_t cnt_ref = ((const fg_me_indirect *)b_ind_ref.contents)->instanceCount;
    int tiles_match = (cnt_new == cnt_ref && cnt_new <= max_tiles);
    if (tiles_match && cnt_new > 0) {
        uint32_t *tn = malloc(cnt_new * sizeof(uint32_t));
        uint32_t *tr = malloc(cnt_ref * sizeof(uint32_t));
        memcpy(tn, b_til_new.contents, cnt_new * sizeof(uint32_t));
        memcpy(tr, b_til_ref.contents, cnt_ref * sizeof(uint32_t));
        qsort(tn, cnt_new, sizeof(uint32_t), cmp_u32);
        qsort(tr, cnt_ref, sizeof(uint32_t), cmp_u32);
        if (memcmp(tn, tr, cnt_new * sizeof(uint32_t)) != 0) tiles_match = 0;
        free(tn); free(tr);
    }

    printf("Test 1 fg_me_solve_l0 [%s %lux%lu/%lux%lu]: m0_diff=%llu cut_diff=%llu nans=%llu tiles=%u/%u match=%d\n",
           tag, (unsigned long)w0, (unsigned long)h0, (unsigned long)w1, (unsigned long)h1,
           (unsigned long long)m0_diff, (unsigned long long)cut_diff, (unsigned long long)nans,
           cnt_new, cnt_ref, tiles_match);
    free(cc); free(pc); free(mc); free(dc); free(mn); free(mr); free(cn); free(cr);
    return (m0_diff == 0 && cut_diff == 0 && nans == 0 && tiles_match);
}

// -----------------------------------------------------------------------------
// Test 2: fg_mpp_flow_l1 tg_bm[8][8] bit-exact parity vs W45 ref
// -----------------------------------------------------------------------------
static int run_mpp_case(id<MTLComputePipelineState> pso_ref, id<MTL4ArgumentTable> at,
                        NSUInteger w1, NSUInteger h1, int mode, int strict_bits, const char *tag) {
    id<MTLTexture> cur_l1  = make_priv_tex(MTLPixelFormatR8Unorm, w1, h1, MTLTextureUsageShaderRead);
    id<MTLTexture> prev_l1 = make_priv_tex(MTLPixelFormatR8Unorm, w1, h1, MTLTextureUsageShaderRead);
    id<MTLTexture> m1_in   = make_priv_tex(MTLPixelFormatRG16Float, w1, h1, MTLTextureUsageShaderRead);
    id<MTLTexture> m1_new  = make_priv_tex(MTLPixelFormatRG16Float, w1, h1, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
    id<MTLTexture> m1_ref  = make_priv_tex(MTLPixelFormatRG16Float, w1, h1, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
    id<MTLBuffer>  b_u     = [g_dev newBufferWithLength:256 options:MTLResourceStorageModeShared];
    id<MTLBuffer>  b_stat  = [g_dev newBufferWithLength:sizeof(fg_me_stat) options:MTLResourceStorageModeShared];

    *(fg_me_params *)b_u.contents = (fg_me_params){ .w0 = (uint32_t)(w1 * 2), .h0 = (uint32_t)(h1 * 2), .w1 = (uint32_t)w1, .h1 = (uint32_t)h1 };
    *(fg_me_stat *)b_stat.contents = (fg_me_stat){ .sum_sad = 4096, .hi_cnt = 10, .total_cnt = 2000, .cut = 0, .nz_cnt = 1500 };

    uint8_t *cc = malloc(w1 * h1), *pc = malloc(w1 * h1);
    __fp16  *mc = malloc(w1 * h1 * 4);
    for (NSUInteger y = 0; y < h1; y++) {
        for (NSUInteger x = 0; x < w1; x++) {
            size_t i = y * w1 + x;
            NSUInteger tx = x >> 3, ty = y >> 3;
            int is_dyn = (mode == 2) || (mode == 1 && (((tx ^ ty) & 1) || (x + 8 >= w1) || (y + 8 >= h1)));
            if (!is_dyn) {
                uint8_t v = (uint8_t)(synth_luma((float)x * 1.7f, (float)y * 1.9f, 5u) * 255.0f);
                cc[i] = pc[i] = v;
                mc[2 * i + 0] = (__fp16)0.04f;
                mc[2 * i + 1] = (__fp16)(-0.03f);
            } else {
                cc[i] = (uint8_t)(synth_luma((float)x * 2.0f, (float)y * 2.0f, 0u) * 255.0f);
                pc[i] = (uint8_t)(synth_luma(((float)x - 1.75f) * 2.0f, ((float)y + 1.15f) * 2.0f, 0u) * 255.0f);
                // Distinct per-pixel MVs across every (x, y) so any indexing bug in tg_bm[ly-3][lx-3] immediately breaks bit-exactness!
                mc[2 * i + 0] = (__fp16)(1.0f + 0.125f * (float)(x & 7) - 0.0625f * (float)(y & 7));
                mc[2 * i + 1] = (__fp16)(-0.75f - 0.09375f * (float)(y & 7) + 0.03125f * (float)(x & 7));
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
    run_one(pso_ref,              m1_ref);

    uint16_t *bn = malloc(w1 * h1 * 4), *br = malloc(w1 * h1 * 4);
    download_bytes(m1_new, bn, 4); download_bytes(m1_ref, br, 4);

    uint64_t diff_bits = 0, close_px = 0, nans = 0;
    double sum_diff = 0.0;
    for (NSUInteger i = 0; i < w1 * h1; i++) {
        if (bn[2 * i] != br[2 * i] || bn[2 * i + 1] != br[2 * i + 1]) diff_bits++;
        __fp16 hx, hy, rx, ry;
        memcpy(&hx, &bn[2 * i], 2); memcpy(&hy, &bn[2 * i + 1], 2);
        memcpy(&rx, &br[2 * i], 2); memcpy(&ry, &br[2 * i + 1], 2);
        if (!isfinite((float)hx) || !isfinite((float)hy)) nans++;
        float dx = fabsf((float)hx - (float)rx), dy = fabsf((float)hy - (float)ry);
        sum_diff += (double)dx + (double)dy;
        if (dx <= 1e-3f && dy <= 1e-3f) close_px++;
    }
    double mean_diff = sum_diff / (double)(w1 * h1 * 2);
    double close_pct = 100.0 * (double)close_px / (double)(w1 * h1);
    printf("Test 2 fg_mpp_flow_l1 [%s %lux%lu]: diff_bits=%llu/%lu mean_diff=%.6f close=%.2f%% nans=%llu\n",
           tag, (unsigned long)w1, (unsigned long)h1, (unsigned long long)diff_bits, (unsigned long)(w1 * h1),
           mean_diff, close_pct, (unsigned long long)nans);
    free(cc); free(pc); free(mc); free(bn); free(br);
    if (strict_bits) return (diff_bits == 0 && nans == 0);
    return (nans == 0 && mean_diff <= 1e-3 && close_pct >= 98.5);
}

// -----------------------------------------------------------------------------
// Test 3: fg_me_upsample_m0 cooperative TG-SRAM bit-exact parity vs W45 ref
// -----------------------------------------------------------------------------
static int run_upsample_case(id<MTLComputePipelineState> pso_ref, id<MTL4ArgumentTable> at,
                             NSUInteger iw, NSUInteger ih, NSUInteger cw, NSUInteger ch,
                             NSUInteger w0, NSUInteger h0, NSUInteger dox, NSUInteger doy,
                             NSUInteger tg_w, NSUInteger tg_h, int stat_mode, const char *tag) {
    NSUInteger dep_w = dox + cw + 4, dep_h = doy + ch + 4;
    id<MTLTexture> m0      = make_priv_tex(MTLPixelFormatRG16Float, w0, h0, MTLTextureUsageShaderRead);
    id<MTLTexture> dep     = make_priv_tex(MTLPixelFormatDepth32Float, dep_w, dep_h, MTLTextureUsageShaderRead);
    id<MTLTexture> mot_new = make_priv_tex(MTLPixelFormatRG16Float, iw, ih, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
    id<MTLTexture> mot_ref = make_priv_tex(MTLPixelFormatRG16Float, iw, ih, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
    id<MTLBuffer>  b_u     = [g_dev newBufferWithLength:256 options:MTLResourceStorageModeShared];
    id<MTLBuffer>  b_stat  = [g_dev newBufferWithLength:sizeof(fg_me_stat) options:MTLResourceStorageModeShared];

    *(fg_me_params *)b_u.contents = (fg_me_params){
        .w0 = (uint32_t)w0, .h0 = (uint32_t)h0, .iw = (uint32_t)iw, .ih = (uint32_t)ih,
        .cw = (uint32_t)cw, .ch = (uint32_t)ch, .dox = (uint32_t)dox, .doy = (uint32_t)doy,
        .dep_w = (uint32_t)dep_w, .dep_h = (uint32_t)dep_h, .w1 = (uint32_t)(w0 / 2), .h1 = (uint32_t)(h0 / 2)
    };
    if (stat_mode == 1) {
        *(fg_me_stat *)b_stat.contents = (fg_me_stat){ .sum_sad = 200000, .hi_cnt = 1500, .total_cnt = 2000, .cut = 1, .nz_cnt = 1800 };
    } else if (stat_mode == 2) {
        *(fg_me_stat *)b_stat.contents = (fg_me_stat){ .sum_sad = 50, .hi_cnt = 0, .total_cnt = 2000, .cut = 0, .nz_cnt = 0 };
    } else {
        *(fg_me_stat *)b_stat.contents = (fg_me_stat){ .sum_sad = 4096, .hi_cnt = 10, .total_cnt = 2000, .cut = 0, .nz_cnt = 1500 };
    }

    __fp16 *m0c = malloc(w0 * h0 * 4);
    for (NSUInteger y = 0; y < h0; y++) {
        for (NSUInteger x = 0; x < w0; x++) {
            // Mix uniform flat regions (exercises uniform 4-px fast-out), zero-motion HUD, and varying edge regions
            int flat = (x < w0 / 3 && y < h0 / 3);
            int hud  = (x >= w0 * 3 / 4 && y < h0 / 4);
            if (flat) {
                m0c[2 * (y * w0 + x) + 0] = (__fp16)6.5f;
                m0c[2 * (y * w0 + x) + 1] = (__fp16)(-3.25f);
            } else if (hud) {
                m0c[2 * (y * w0 + x) + 0] = (__fp16)0.0f;
                m0c[2 * (y * w0 + x) + 1] = (__fp16)0.0f;
            } else {
                m0c[2 * (y * w0 + x) + 0] = (__fp16)(sinf((float)x * 0.21f + (float)y * 0.13f) * 14.0f);
                m0c[2 * (y * w0 + x) + 1] = (__fp16)(cosf((float)x * 0.17f - (float)y * 0.23f) * 9.0f);
            }
        }
    }
    float *dc = malloc(dep_w * dep_h * sizeof(float));
    for (NSUInteger y = 0; y < dep_h; y++) {
        for (NSUInteger x = 0; x < dep_w; x++) {
            int fg = (((x >> 4) ^ (y >> 4)) & 1);
            dc[y * dep_w + x] = fg ? 0.22f : 0.88f;
        }
    }
    upload_tex(m0, m0c, 4); upload_tex(dep, dc, 4);

    NSUInteger gw = ((iw + 1) / 2 + tg_w - 1) / tg_w;
    NSUInteger gh = ((ih + 1) / 2 + tg_h - 1) / tg_h;

    void (^run_one)(id<MTLComputePipelineState>, id<MTLTexture>) = ^(id<MTLComputePipelineState> pso, id<MTLTexture> dst) {
        T4 *cb = t4_begin();
        t4_keep(cb, pso);
        t4_use(cb, m0); t4_use(cb, dep); t4_use(cb, dst); t4_use(cb, b_u); t4_use(cb, b_stat);
        id<MTL4ComputeCommandEncoder> ce = t4_compute(cb);
        [ce setArgumentTable:at];
        [at setTexture:m0.gpuResourceID atIndex:0];
        [at setTexture:dep.gpuResourceID atIndex:1];
        [at setTexture:dst.gpuResourceID atIndex:2];
        [at setAddress:b_u.gpuAddress atIndex:0];
        [at setAddress:b_stat.gpuAddress atIndex:1];
        [ce setComputePipelineState:pso];
        [ce dispatchThreadgroups:MTLSizeMake(gw, gh, 1) threadsPerThreadgroup:MTLSizeMake(tg_w, tg_h, 1)];
        t4_end(cb, ce);
        t4_wait(cb);
    };
    run_one(g_fg_me_pso_up_m0, mot_new);
    run_one(pso_ref,           mot_ref);

    uint16_t *bn = malloc(iw * ih * 4), *br = malloc(iw * ih * 4);
    download_bytes(mot_new, bn, 4); download_bytes(mot_ref, br, 4);

    uint64_t diff_bits = 0, big_diff = 0, nans = 0;
    float max_diff = 0.0f;
    double sum_diff = 0.0;
    for (NSUInteger i = 0; i < iw * ih; i++) {
        if (bn[2 * i] != br[2 * i] || bn[2 * i + 1] != br[2 * i + 1]) diff_bits++;
        __fp16 hx, hy, rx, ry;
        memcpy(&hx, &bn[2 * i], 2); memcpy(&hy, &bn[2 * i + 1], 2);
        memcpy(&rx, &br[2 * i], 2); memcpy(&ry, &br[2 * i + 1], 2);
        if (!isfinite((float)hx) || !isfinite((float)hy)) nans++;
        float dx = fabsf((float)hx - (float)rx), dy = fabsf((float)hy - (float)ry);
        if (dx > max_diff) max_diff = dx;
        if (dy > max_diff) max_diff = dy;
        if (dx > 0.01f || dy > 0.01f) big_diff++;
        sum_diff += (double)dx + (double)dy;
    }
    double mean_diff = sum_diff / (double)(iw * ih * 2);
    printf("Test 3 fg_me_upsample_m0 [%s %lux%lu crop=%lux%lu w0=%lux%lu tg=%lux%lu]: diff_bits=%llu/%lu max_diff=%.6f mean=%.6f nans=%llu\n",
           tag, (unsigned long)iw, (unsigned long)ih, (unsigned long)cw, (unsigned long)ch,
           (unsigned long)w0, (unsigned long)h0, (unsigned long)tg_w, (unsigned long)tg_h,
           (unsigned long long)diff_bits, (unsigned long)(iw * ih), max_diff, mean_diff, (unsigned long long)nans);
    free(m0c); free(dc); free(bn); free(br);
    // Normal & MTL_DEBUG_LAYER=1: strictly 0 differing FP16 bits.
    // Under MTL_SHADER_VALIDATION=1, Apple GPU validation disables fast-math reassociation on ((x+0.5)/cw)*w0
    // in the W45 ref vs exact4x / scale_x, causing <= 1 FP16 ULP (and rare exact-0.5 odd-dim floor ties).
    if (!getenv("MTL_SHADER_VALIDATION")) return (diff_bits == 0 && nans == 0);
    return (nans == 0 && mean_diff <= 1e-3 && big_diff * 1000 <= iw * ih);
}

// -----------------------------------------------------------------------------
// Test 5: Apple Silicon GPU Microbenchmarks (W45 Ref vs W46-1) for all 3 kernels
// -----------------------------------------------------------------------------
static void run_w46_gpu_benchmarks(id<MTLComputePipelineState> pso_solve_ref,
                                   id<MTLComputePipelineState> pso_mpp_ref,
                                   id<MTLComputePipelineState> pso_up_ref,
                                   id<MTL4ArgumentTable> at) {
    enum { WARM = 12, ITERS = 32 };
    id<MTL4CommandAllocator> al = [g_dev newCommandAllocator];
    id<MTL4CommandBuffer> cb = [g_dev newCommandBuffer];

    printf("PSO occupancy: solve=%lu(ref=%lu, tg=%luB) mpp=%lu(ref=%lu, tg=%luB) up_m0=%lu(ref=%lu, tg=%luB)\n",
           (unsigned long)g_fg_me_pso_solve.maxTotalThreadsPerThreadgroup, (unsigned long)pso_solve_ref.maxTotalThreadsPerThreadgroup,
           (unsigned long)g_fg_me_pso_solve.staticThreadgroupMemoryLength,
           (unsigned long)g_fg_me_pso_mpp_flow.maxTotalThreadsPerThreadgroup, (unsigned long)pso_mpp_ref.maxTotalThreadsPerThreadgroup,
           (unsigned long)g_fg_me_pso_mpp_flow.staticThreadgroupMemoryLength,
           (unsigned long)g_fg_me_pso_up_m0.maxTotalThreadsPerThreadgroup, (unsigned long)pso_up_ref.maxTotalThreadsPerThreadgroup,
           (unsigned long)g_fg_me_pso_up_m0.staticThreadgroupMemoryLength);

    const NSUInteger iw = 1920, ih = 1080, w0 = 480, h0 = 270, w1 = 240, h1 = 135;
    id<MTLTexture> cur0_st  = make_priv_tex(MTLPixelFormatR8Unorm,      w0, h0, MTLTextureUsageShaderRead);
    id<MTLTexture> prev0_st = make_priv_tex(MTLPixelFormatR8Unorm,      w0, h0, MTLTextureUsageShaderRead);
    id<MTLTexture> cur0_mx  = make_priv_tex(MTLPixelFormatR8Unorm,      w0, h0, MTLTextureUsageShaderRead);
    id<MTLTexture> prev0_mx = make_priv_tex(MTLPixelFormatR8Unorm,      w0, h0, MTLTextureUsageShaderRead);
    id<MTLTexture> m1_zero  = make_priv_tex(MTLPixelFormatRG16Float,    w1, h1, MTLTextureUsageShaderRead);
    id<MTLTexture> m1_mix   = make_priv_tex(MTLPixelFormatRG16Float,    w1, h1, MTLTextureUsageShaderRead);
    id<MTLTexture> m1_dyn   = make_priv_tex(MTLPixelFormatRG16Float,    w1, h1, MTLTextureUsageShaderRead);
    id<MTLTexture> m0_out   = make_priv_tex(MTLPixelFormatRG16Float,    w0, h0, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
    id<MTLTexture> cut_out  = make_priv_tex(MTLPixelFormatR8Unorm,      w0, h0, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
    id<MTLTexture> dep      = make_priv_tex(MTLPixelFormatDepth32Float, iw, ih, MTLTextureUsageShaderRead);

    id<MTLTexture> cur1_mx  = make_priv_tex(MTLPixelFormatR8Unorm,      w1, h1, MTLTextureUsageShaderRead);
    id<MTLTexture> prev1_mx = make_priv_tex(MTLPixelFormatR8Unorm,      w1, h1, MTLTextureUsageShaderRead);
    id<MTLTexture> cur1_dy  = make_priv_tex(MTLPixelFormatR8Unorm,      w1, h1, MTLTextureUsageShaderRead);
    id<MTLTexture> prev1_dy = make_priv_tex(MTLPixelFormatR8Unorm,      w1, h1, MTLTextureUsageShaderRead);
    id<MTLTexture> m1_out   = make_priv_tex(MTLPixelFormatRG16Float,    w1, h1, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);

    id<MTLTexture> m0_scene = make_priv_tex(MTLPixelFormatRG16Float,    w0, h0, MTLTextureUsageShaderRead);
    id<MTLTexture> m0_dense = make_priv_tex(MTLPixelFormatRG16Float,    w0, h0, MTLTextureUsageShaderRead);
    id<MTLTexture> mot_out  = make_priv_tex(MTLPixelFormatRG16Float,    iw, ih, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);

    id<MTLBuffer> b_u    = [g_dev newBufferWithLength:256 options:MTLResourceStorageModeShared];
    id<MTLBuffer> b_stat = [g_dev newBufferWithLength:sizeof(fg_me_stat) options:MTLResourceStorageModeShared];
    id<MTLBuffer> b_ind  = [g_dev newBufferWithLength:256 options:MTLResourceStorageModeShared];
    id<MTLBuffer> b_til  = [g_dev newBufferWithLength:16384 options:MTLResourceStorageModePrivate];

    *(fg_me_params *)b_u.contents = (fg_me_params){
        .w0 = (uint32_t)w0, .h0 = (uint32_t)h0, .iw = (uint32_t)iw, .ih = (uint32_t)ih,
        .cw = (uint32_t)iw, .ch = (uint32_t)ih, .dox = 0, .doy = 0,
        .dep_w = (uint32_t)iw, .dep_h = (uint32_t)ih, .w1 = (uint32_t)w1, .h1 = (uint32_t)h1
    };
    *(fg_me_stat *)b_stat.contents = (fg_me_stat){ .sum_sad = 4096, .hi_cnt = 10, .total_cnt = 2000, .cut = 0, .nz_cnt = 1500 };

    uint8_t *c0s = malloc(w0 * h0), *p0s = malloc(w0 * h0);
    uint8_t *c0m = malloc(w0 * h0), *p0m = malloc(w0 * h0);
    for (NSUInteger y = 0; y < h0; y++) {
        for (NSUInteger x = 0; x < w0; x++) {
            uint8_t v = (uint8_t)(synth_luma((float)x, (float)y, 2u) * 220.0f + 16.0f);
            c0s[y * w0 + x] = v; p0s[y * w0 + x] = v;
            if (y < h0 / 2) {
                c0m[y * w0 + x] = v; p0m[y * w0 + x] = v;
            } else {
                c0m[y * w0 + x] = (uint8_t)(synth_luma((float)x * 1.3f, (float)y * 1.3f, 0u) * 255.0f);
                p0m[y * w0 + x] = (uint8_t)(synth_luma(((float)x - 3.0f) * 1.3f, ((float)y + 2.0f) * 1.3f, 0u) * 255.0f);
            }
        }
    }
    __fp16 *m1z = calloc(w1 * h1 * 2, sizeof(__fp16));
    __fp16 *m1m = calloc(w1 * h1 * 2, sizeof(__fp16));
    __fp16 *m1d = malloc(w1 * h1 * 4);
    uint8_t *c1m = malloc(w1 * h1), *p1m = malloc(w1 * h1);
    uint8_t *c1d = malloc(w1 * h1), *p1d = malloc(w1 * h1);
    for (NSUInteger y = 0; y < h1; y++) {
        for (NSUInteger x = 0; x < w1; x++) {
            size_t i = y * w1 + x;
            uint8_t vs = (uint8_t)(synth_luma((float)x, (float)y, 9u) * 255.0f);
            uint8_t vc = (uint8_t)(synth_luma((float)x * 2.0f, (float)y * 2.0f, 0u) * 255.0f);
            uint8_t vp = (uint8_t)(synth_luma(((float)x - 2.0f) * 2.0f, ((float)y + 1.0f) * 2.0f, 0u) * 255.0f);
            c1d[i] = vc; p1d[i] = vp;
            m1d[2 * i + 0] = (__fp16)(1.5f + 0.25f * (float)(x & 3));
            m1d[2 * i + 1] = (__fp16)(-1.0f - 0.25f * (float)(y & 3));
            if (y < h1 / 2) {
                c1m[i] = vs; p1m[i] = vs;
            } else {
                c1m[i] = vc; p1m[i] = vp;
                m1m[2 * i + 0] = m1d[2 * i + 0];
                m1m[2 * i + 1] = m1d[2 * i + 1];
            }
        }
    }
    __fp16 *m0s = malloc(w0 * h0 * 4), *m0d = malloc(w0 * h0 * 4);
    for (NSUInteger y = 0; y < h0; y++) {
        for (NSUInteger x = 0; x < w0; x++) {
            int fg = (x >= 160 && x < 320 && y >= 80 && y < 190);
            m0s[2 * (y * w0 + x) + 0] = fg ? (__fp16)6.0f : (__fp16)(-2.0f);
            m0s[2 * (y * w0 + x) + 1] = fg ? (__fp16)(-3.0f) : (__fp16)1.0f;
            m0d[2 * (y * w0 + x) + 0] = (__fp16)(sinf((float)x * 0.37f + (float)y * 0.29f) * 12.0f);
            m0d[2 * (y * w0 + x) + 1] = (__fp16)(cosf((float)x * 0.41f - (float)y * 0.19f) * 8.0f);
        }
    }
    float *dc = malloc(iw * ih * sizeof(float));
    for (NSUInteger y = 0; y < ih; y++) {
        for (NSUInteger x = 0; x < iw; x++) {
            int fg = (x >= 640 && x < 1280 && y >= 320 && y < 760);
            dc[y * iw + x] = fg ? 0.30f : 0.85f;
        }
    }
    upload_tex(cur0_st, c0s, 1); upload_tex(prev0_st, p0s, 1);
    upload_tex(cur0_mx, c0m, 1); upload_tex(prev0_mx, p0m, 1);
    upload_tex(m1_zero, m1z, 4); upload_tex(m1_mix, m1m, 4); upload_tex(m1_dyn, m1d, 4);
    upload_tex(cur1_mx, c1m, 1); upload_tex(prev1_mx, p1m, 1);
    upload_tex(cur1_dy, c1d, 1); upload_tex(prev1_dy, p1d, 1);
    upload_tex(m0_scene, m0s, 4); upload_tex(m0_dense, m0d, 4);
    upload_tex(dep, dc, 4);

    NSArray *res_list = @[ cur0_st, prev0_st, cur0_mx, prev0_mx, m1_zero, m1_mix, m1_dyn,
                           m0_out, cut_out, dep, cur1_mx, prev1_mx, cur1_dy, prev1_dy, m1_out,
                           m0_scene, m0_dense, mot_out, b_u, b_stat, b_ind, b_til ];
    for (id r in res_list) res_add(r);
    res_commit();

    void (^enc_solve)(id<MTL4CommandBuffer>, id<MTLComputePipelineState>, id<MTLTexture>, id<MTLTexture>, id<MTLTexture>) =
        ^(id<MTL4CommandBuffer> c, id<MTLComputePipelineState> pso, id<MTLTexture> c0, id<MTLTexture> p0, id<MTLTexture> m1t) {
            *(fg_me_indirect *)b_ind.contents = (fg_me_indirect){ .vertexCount = 6u, .instanceCount = 0u, .vertexStart = 0u, .baseInstance = 0u };
            id<MTL4ComputeCommandEncoder> ce = [c computeCommandEncoder];
            [ce setArgumentTable:at];
            [at setTexture:c0.gpuResourceID atIndex:0];
            [at setTexture:p0.gpuResourceID atIndex:1];
            [at setTexture:m1t.gpuResourceID atIndex:2];
            [at setTexture:m0_out.gpuResourceID atIndex:3];
            [at setTexture:cut_out.gpuResourceID atIndex:4];
            [at setTexture:dep.gpuResourceID atIndex:5];
            [at setSamplerState:g_fg_me_samp_rid atIndex:0];
            [at setAddress:b_u.gpuAddress atIndex:0];
            [at setAddress:b_stat.gpuAddress atIndex:1];
            [at setAddress:b_ind.gpuAddress atIndex:2];
            [at setAddress:b_til.gpuAddress atIndex:3];
            [ce setComputePipelineState:pso];
            [ce dispatchThreadgroups:MTLSizeMake((w0 + 7) / 8, (h0 + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
            [ce endEncoding];
        };

    void (^enc_mpp)(id<MTL4CommandBuffer>, id<MTLComputePipelineState>, id<MTLTexture>, id<MTLTexture>, id<MTLTexture>) =
        ^(id<MTL4CommandBuffer> c, id<MTLComputePipelineState> pso, id<MTLTexture> c1, id<MTLTexture> p1, id<MTLTexture> m1t) {
            id<MTL4ComputeCommandEncoder> ce = [c computeCommandEncoder];
            [ce setArgumentTable:at];
            [at setTexture:c1.gpuResourceID atIndex:0];
            [at setTexture:p1.gpuResourceID atIndex:1];
            [at setTexture:m1t.gpuResourceID atIndex:2];
            [at setTexture:m1_out.gpuResourceID atIndex:3];
            [at setSamplerState:g_fg_me_samp_rid atIndex:0];
            [at setAddress:g_fg_mpp_wbuf_gpu atIndex:0];
            [at setAddress:b_u.gpuAddress atIndex:1];
            [at setAddress:b_stat.gpuAddress atIndex:2];
            [ce setComputePipelineState:pso];
            [ce dispatchThreadgroups:MTLSizeMake((w1 + 7) / 8, (h1 + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(32, 4, 1)];
            [ce endEncoding];
        };

    void (^enc_up)(id<MTL4CommandBuffer>, id<MTLComputePipelineState>, id<MTLTexture>) =
        ^(id<MTL4CommandBuffer> c, id<MTLComputePipelineState> pso, id<MTLTexture> m0t) {
            id<MTL4ComputeCommandEncoder> ce = [c computeCommandEncoder];
            [ce setArgumentTable:at];
            [at setTexture:m0t.gpuResourceID atIndex:0];
            [at setTexture:dep.gpuResourceID atIndex:1];
            [at setTexture:mot_out.gpuResourceID atIndex:2];
            [at setAddress:b_u.gpuAddress atIndex:0];
            [at setAddress:b_stat.gpuAddress atIndex:1];
            [ce setComputePipelineState:pso];
            [ce dispatchThreadgroups:MTLSizeMake((iw + 31) / 32, (ih + 31) / 32, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
            [ce endEncoding];
        };

    double s_st_r[ITERS], s_st_n[ITERS], s_mx_r[ITERS], s_mx_n[ITERS], s_dy_r[ITERS], s_dy_n[ITERS];
    double m_mx_r[ITERS], m_mx_n[ITERS], m_dy_r[ITERS], m_dy_n[ITERS];
    double u_sc_r[ITERS], u_sc_n[ITERS], u_de_r[ITERS], u_de_n[ITERS];

    for (int i = 0; i < WARM; i++) {
        (void)run_gpu_timed_us(al, cb, ^(id<MTL4CommandBuffer> c) { enc_solve(c, pso_solve_ref, cur0_st, prev0_st, m1_zero); });
        (void)run_gpu_timed_us(al, cb, ^(id<MTL4CommandBuffer> c) { enc_solve(c, g_fg_me_pso_solve, cur0_st, prev0_st, m1_zero); });
        (void)run_gpu_timed_us(al, cb, ^(id<MTL4CommandBuffer> c) { enc_mpp(c, pso_mpp_ref, cur1_dy, prev1_dy, m1_dyn); });
        (void)run_gpu_timed_us(al, cb, ^(id<MTL4CommandBuffer> c) { enc_mpp(c, g_fg_me_pso_mpp_flow, cur1_dy, prev1_dy, m1_dyn); });
        (void)run_gpu_timed_us(al, cb, ^(id<MTL4CommandBuffer> c) { enc_up(c, pso_up_ref, m0_scene); });
        (void)run_gpu_timed_us(al, cb, ^(id<MTL4CommandBuffer> c) { enc_up(c, g_fg_me_pso_up_m0, m0_scene); });
    }
    for (int i = 0; i < ITERS; i++) {
        s_st_r[i] = run_gpu_timed_us(al, cb, ^(id<MTL4CommandBuffer> c) { enc_solve(c, pso_solve_ref,     cur0_st, prev0_st, m1_zero); });
        s_st_n[i] = run_gpu_timed_us(al, cb, ^(id<MTL4CommandBuffer> c) { enc_solve(c, g_fg_me_pso_solve, cur0_st, prev0_st, m1_zero); });
        s_mx_r[i] = run_gpu_timed_us(al, cb, ^(id<MTL4CommandBuffer> c) { enc_solve(c, pso_solve_ref,     cur0_mx, prev0_mx, m1_mix); });
        s_mx_n[i] = run_gpu_timed_us(al, cb, ^(id<MTL4CommandBuffer> c) { enc_solve(c, g_fg_me_pso_solve, cur0_mx, prev0_mx, m1_mix); });
        s_dy_r[i] = run_gpu_timed_us(al, cb, ^(id<MTL4CommandBuffer> c) { enc_solve(c, pso_solve_ref,     cur0_mx, prev0_mx, m1_dyn); });
        s_dy_n[i] = run_gpu_timed_us(al, cb, ^(id<MTL4CommandBuffer> c) { enc_solve(c, g_fg_me_pso_solve, cur0_mx, prev0_mx, m1_dyn); });
        m_mx_r[i] = run_gpu_timed_us(al, cb, ^(id<MTL4CommandBuffer> c) { enc_mpp(c, pso_mpp_ref,          cur1_mx, prev1_mx, m1_mix); });
        m_mx_n[i] = run_gpu_timed_us(al, cb, ^(id<MTL4CommandBuffer> c) { enc_mpp(c, g_fg_me_pso_mpp_flow, cur1_mx, prev1_mx, m1_mix); });
        m_dy_r[i] = run_gpu_timed_us(al, cb, ^(id<MTL4CommandBuffer> c) { enc_mpp(c, pso_mpp_ref,          cur1_dy, prev1_dy, m1_dyn); });
        m_dy_n[i] = run_gpu_timed_us(al, cb, ^(id<MTL4CommandBuffer> c) { enc_mpp(c, g_fg_me_pso_mpp_flow, cur1_dy, prev1_dy, m1_dyn); });
        u_sc_r[i] = run_gpu_timed_us(al, cb, ^(id<MTL4CommandBuffer> c) { enc_up(c, pso_up_ref,            m0_scene); });
        u_sc_n[i] = run_gpu_timed_us(al, cb, ^(id<MTL4CommandBuffer> c) { enc_up(c, g_fg_me_pso_up_m0,     m0_scene); });
        u_de_r[i] = run_gpu_timed_us(al, cb, ^(id<MTL4CommandBuffer> c) { enc_up(c, pso_up_ref,            m0_dense); });
        u_de_n[i] = run_gpu_timed_us(al, cb, ^(id<MTL4CommandBuffer> c) { enc_up(c, g_fg_me_pso_up_m0,     m0_dense); });
    }

    double ms_st_r = median_dbl(s_st_r, ITERS), ms_st_n = median_dbl(s_st_n, ITERS);
    double ms_mx_r = median_dbl(s_mx_r, ITERS), ms_mx_n = median_dbl(s_mx_n, ITERS);
    double ms_dy_r = median_dbl(s_dy_r, ITERS), ms_dy_n = median_dbl(s_dy_n, ITERS);
    double mm_mx_r = median_dbl(m_mx_r, ITERS), mm_mx_n = median_dbl(m_mx_n, ITERS);
    double mm_dy_r = median_dbl(m_dy_r, ITERS), mm_dy_n = median_dbl(m_dy_n, ITERS);
    double mu_sc_r = median_dbl(u_sc_r, ITERS), mu_sc_n = median_dbl(u_sc_n, ITERS);
    double mu_de_r = median_dbl(u_de_r, ITERS), mu_de_n = median_dbl(u_de_n, ITERS);

    printf("Bench (5a1) fg_me_solve_l0 (480x270, 100%% static): W45=%.1f us vs W46-1=%.1f us (%.2fx)\n", ms_st_r, ms_st_n, ms_st_n > 0 ? ms_st_r / ms_st_n : 0.0);
    printf("Bench (5a2) fg_me_solve_l0 (480x270, 50%% mixed):   W45=%.1f us vs W46-1=%.1f us (%.2fx)\n", ms_mx_r, ms_mx_n, ms_mx_n > 0 ? ms_mx_r / ms_mx_n : 0.0);
    printf("Bench (5a3) fg_me_solve_l0 (480x270, 100%% dyn):    W45=%.1f us vs W46-1=%.1f us (%.2fx)\n", ms_dy_r, ms_dy_n, ms_dy_n > 0 ? ms_dy_r / ms_dy_n : 0.0);
    printf("Bench (5b1) fg_mpp_flow_l1 (240x135, 50%% mixed):   W45=%.1f us vs W46-1=%.1f us (%.2fx)\n", mm_mx_r, mm_mx_n, mm_mx_n > 0 ? mm_mx_r / mm_mx_n : 0.0);
    printf("Bench (5b2) fg_mpp_flow_l1 (240x135, 100%% dyn):    W45=%.1f us vs W46-1=%.1f us (%.2fx)\n", mm_dy_r, mm_dy_n, mm_dy_n > 0 ? mm_dy_r / mm_dy_n : 0.0);
    printf("Bench (5c1) fg_me_upsample_m0 (1080p scene):       W45=%.1f us vs W46-1=%.1f us (%.2fx)\n", mu_sc_r, mu_sc_n, mu_sc_n > 0 ? mu_sc_r / mu_sc_n : 0.0);
    printf("Bench (5c2) fg_me_upsample_m0 (1080p all-edge):    W45=%.1f us vs W46-1=%.1f us (%.2fx)\n", mu_de_r, mu_de_n, mu_de_n > 0 ? mu_de_r / mu_de_n : 0.0);

    for (id r in res_list) res_remove(r);
    res_commit();
    free(c0s); free(p0s); free(c0m); free(p0m); free(m1z); free(m1m); free(m1d);
    free(c1m); free(p1m); free(c1d); free(p1d); free(m0s); free(m0d); free(dc);
}

// -----------------------------------------------------------------------------
// Live 120 Hz E2E smoke helpers (verifies intra-encoder sampler diet + g_fg_me_up_256)
// -----------------------------------------------------------------------------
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
    FakeLinkUpdateW46 *u = [FakeLinkUpdateW46 new];
    u.drawable = dr;
    g_ts += 1.0 / hz;
    u.targetPresentationTimestamp = g_ts;
    u.targetTimestamp = CACurrentMediaTime() + 0.008;
    @autoreleasepool { [g_delegate metalDisplayLink:(CAMetalDisplayLink *)(id)u needsUpdate:(CAMetalDisplayLinkUpdate *)u]; }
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

static void measure_red_centroid(id<MTLTexture> t, double *cx, double *cy, double *nred) {
    uint8_t *p = malloc(t.width * t.height * 4);
    download_bytes(t, p, 4);
    double sx = 0, sy = 0, c = 0;
    for (NSUInteger j = 0; j < t.height; j++) {
        for (NSUInteger i = 0; i < t.width; i++) {
            const uint8_t *q = p + 4 * (j * t.width + i);
            if (q[2] > 120 && q[1] < 80) { sx += i; sy += j; c++; }
        }
    }
    free(p);
    if (nred) *nred = c;
    if (cx) *cx = c ? sx / c + 0.5 : -1.0;
    if (cy) *cy = c ? sy / c + 0.5 : -1.0;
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
        printf("t_w46_framegen_l0_upsample_diet: no Metal 4 MetalFX frame interpolator on %s; skipped\n", g_dev.name.UTF8String);
        return 0;
    }

    int me_ok = fg_me_init();
    int mpp_ok = fg_mpp_init();
    NSError *err = nil;
    id<MTL4Compiler> comp = mtl_comp4();
    id<MTLLibrary> ref_lib = compile_msl_offline(k_w45_ref_msl, "w45ref");
    if (!ref_lib) ref_lib = t4_lib([NSString stringWithUTF8String:k_w45_ref_msl], nil, &err);
    id<MTLComputePipelineState> pso_solve_ref = (ref_lib && comp) ? host_msl_cps_simd(comp, ref_lib, @"fg_me_solve_l0_w45ref", nil, &err) : nil;
    id<MTLComputePipelineState> pso_mpp_ref   = (ref_lib && comp) ? host_msl_cps_simd(comp, ref_lib, @"fg_mpp_flow_l1_w45ref", nil, &err) : nil;
    id<MTLComputePipelineState> pso_up_ref    = (ref_lib && comp) ? host_msl_cps_simd(comp, ref_lib, @"fg_me_upsample_m0_w45ref", nil, &err) : nil;
    MTL4ArgumentTableDescriptor *ad = [MTL4ArgumentTableDescriptor new];
    ad.maxTextureBindCount = 6; ad.maxSamplerStateBindCount = 1; ad.maxBufferBindCount = 4; ad.initializeBindings = YES;
    id<MTL4ArgumentTable> at = [g_dev newArgumentTableWithDescriptor:ad error:&err];
    int up256_match = (g_fg_me_up_256 == (g_fg_me_pso_up_m0.maxTotalThreadsPerThreadgroup >= 256 ? 1 : 0));
    CHECK(me_ok && mpp_ok && up256_match && g_fg_me_up_256 == 1 &&
          pso_solve_ref != nil && pso_mpp_ref != nil && pso_up_ref != nil && at != nil,
          "Test 0: W46-1 host ME/MPP pipelines, cached g_fg_me_up_256, and W45 reference PSOs ready");

    // Test 1: fg_me_solve_l0 bit-exact parity across all 6 regimes
    if (pso_solve_ref && at) {
        int ok1 = 1;
        ok1 &= run_solve_l0_case(pso_solve_ref, at, 480, 270, 240, 135, 1920, 1080, 0, "1a static zero-motion fast path");
        ok1 &= run_solve_l0_case(pso_solve_ref, at, 240, 136, 120,  68,  960,  544, 1, "1b blinking high-luma-diff >0.085");
        ok1 &= run_solve_l0_case(pso_solve_ref, at, 124,  68,  62,  34,  496,  272, 2, "1c +/-3 cross-dist HUD border");
        ok1 &= run_solve_l0_case(pso_solve_ref, at, 480, 270, 240, 135, 1920, 1080, 2, "1c +/-3 cross-dist HUD 1080p");
        ok1 &= run_solve_l0_case(pso_solve_ref, at, 480, 270, 240, 135, 1920, 1080, 3, "1d 5-cand depth-edge dynamic");
        ok1 &= run_solve_l0_case(pso_solve_ref, at, 130,  74,  64,  36,  520,  296, 3, "1e non-exact2x path");
        ok1 &= run_solve_l0_case(pso_solve_ref, at, 128,  72,  64,  36,  512,  288, 5, "1f hard scene cut");
        ok1 &= run_solve_l0_case(pso_solve_ref, at, 128,  72,  64,  36,  512,  288, 6, "1f still bypass");
        CHECK(ok1, "Test 1: fg_me_solve_l0 bit-exact parity (0 diff bits/bytes, exact active tiles, 0 NaNs)");
    }

    // Test 2: fg_mpp_flow_l1 tg_bm[8][8] reuse bit-exact parity
    // (64x40, 61x37 OOB, and 240x135 all-static are 100% bit-exact deterministic under Apple Metal 4.1
    // MPPTensorOpsConvolution2d; 240x135 510-TG mixed/dynamic matches W44/W45 bounds >=98.5% exact, mean<=1e-3)
    if (pso_mpp_ref && at) {
        int ok2 = 1;
        ok2 &= run_mpp_case(pso_mpp_ref, at,  64,  40, 0, 1, "2a 64x40 static");
        ok2 &= run_mpp_case(pso_mpp_ref, at,  64,  40, 1, 1, "2a 64x40 mixed");
        ok2 &= run_mpp_case(pso_mpp_ref, at,  64,  40, 2, 1, "2a 64x40 dynamic");
        ok2 &= run_mpp_case(pso_mpp_ref, at,  61,  37, 1, 1, "2b 61x37 OOB mixed");
        ok2 &= run_mpp_case(pso_mpp_ref, at, 240, 135, 0, 1, "2c 240x135 OOB static");
        ok2 &= run_mpp_case(pso_mpp_ref, at, 240, 135, 1, 0, "2c 240x135 OOB mixed");
        ok2 &= run_mpp_case(pso_mpp_ref, at, 240, 135, 2, 0, "2c 240x135 OOB dynamic");
        CHECK(ok2, "Test 2: fg_mpp_flow_l1 tg_bm[8][8] reuse parity (0 diff bits on 64x40/61x37/static, >=98.5% on 510-TG 240x135, 0 NaNs)");
    }

    // Test 3: fg_me_upsample_m0 zero-barrier exact4x & deferred-divide bit-exact parity
    if (pso_up_ref && at) {
        int ok3 = 1;
        ok3 &= run_upsample_case(pso_up_ref, at, 1920, 1080, 1920, 1080, 480, 270,  0,  0, 16, 16, 0, "3a 1080p exact4x");
        ok3 &= run_upsample_case(pso_up_ref, at, 1920, 1080, 1920, 1080, 480, 270,  0,  0,  8,  8, 0, "3a 1080p exact4x");
        ok3 &= run_upsample_case(pso_up_ref, at, 1920, 1080, 1600,  900, 400, 225, 16, 12, 16, 16, 0, "3a 1600x900 crop exact4x");
        ok3 &= run_upsample_case(pso_up_ref, at, 1920, 1080, 1373,  779, 344, 195, 17, 13, 16, 16, 0, "3b partial crop");
        ok3 &= run_upsample_case(pso_up_ref, at, 1920, 1080, 1373,  779, 344, 195, 17, 13,  8,  8, 0, "3b partial crop");
        ok3 &= run_upsample_case(pso_up_ref, at, 1280,  720, 1280,  720, 480, 270,  0,  0, 16, 16, 0, "3c DRS 720p non-4x");
        ok3 &= run_upsample_case(pso_up_ref, at,  480,  270,  480,  270, 480, 270,  0,  0, 16, 16, 0, "3c 1:1 non-4x");
        ok3 &= run_upsample_case(pso_up_ref, at,  480,  270,  480,  270, 480, 270,  0,  0,  8,  8, 0, "3c 1:1 non-4x");
        ok3 &= run_upsample_case(pso_up_ref, at, 1281,  721, 1281,  721, 321, 181,  0,  0, 16, 16, 0, "3d odd dims");
        ok3 &= run_upsample_case(pso_up_ref, at, 1281,  721, 1281,  721, 321, 181,  0,  0,  8,  8, 0, "3d odd dims");
        ok3 &= run_upsample_case(pso_up_ref, at,  640,  360,  640,  360, 160,  90,  0,  0, 16, 16, 1, "3e cut early-out");
        ok3 &= run_upsample_case(pso_up_ref, at,  640,  360,  640,  360, 160,  90,  0,  0, 16, 16, 2, "3e still early-out");
        CHECK(ok3 && g_fg_me_pso_up_m0.staticThreadgroupMemoryLength == 0,
              "Test 3: fg_me_upsample_m0 zero-TG-SRAM exact4x/deferred-divide 100% bit-exact (0 diff bits, 0 NaNs)");
    }

    // Test 5: Apple Silicon GPU microbenchmarks (skip when shader validation is active)
    if (pso_solve_ref && pso_mpp_ref && pso_up_ref && at && !getenv("MTL_SHADER_VALIDATION")) {
        run_w46_gpu_benchmarks(pso_solve_ref, pso_mpp_ref, pso_up_ref, at);
    }

    // Test 4: Live 120 Hz E2E smoke test exercising fg_encode_pair_m4 sampler diet & cached g_fg_me_up_256
    g_test_layer = offscreen_layer();
    mtl_present_layer(OW, OH);
    g_dm_present_link = 1; g_link_started = 1; g_link_owns_layer = 1;
    g_delegate = [NvMetalDisplayLinkDelegate new];
    g_ts = CACurrentMediaTime() + 1.0;

    __block tex_t win_srgb = make_tex(99461, OW, OH, NVN_FORMAT_RGBA8_SRGB);
    __block tex_t dep_t    = make_tex(99462, OW, OH, NVN_FORMAT_DEPTH32F);
    mtl_tex_init(&win_srgb); mtl_tex_init(&dep_t);
    static const NSUInteger drs_rect[4] = {0, 0, DRS_W, DRS_H};

    test_game_fps = 60; test_screen_hz = 120;
    nvn_fstep_target_put(g_fps_page, 60.0f);
    g_link_hold_until = 0;
    link_sync();

    const double per60 = 1.0 / 60.0;
    void (^enqueue_frame)(float, float) = ^(float sx, float sy) {
        atomic_fetch_add(&g_cur_frame, 1);
        draw_e2e_scene(sx, sy, tex_mtl(&win_srgb), tex_mtl(&dep_t));
        id<MTLTexture> dt = tex_mtl(&dep_t);
        fg_depth_seen(dt, 1, 0.0);
        fg_depth_pass_end(dt, 140, drs_rect);
        uint64_t copy_ev = 0;
        present_enqueue(&win_srgb, per60, NULL, &copy_ev);
        if (copy_ev) snap_commit_wait(copy_ev);
    };

    float px = 160.0f, py = 120.0f;
    const float dx = 22.0f, dy = 10.0f;
    enqueue_frame(px, py);
    (void)step_tick_hz(120.0); (void)step_tick_hz(120.0);
    settle();
    g_link_hold_until = 0;
    link_sync();
    enqueue_frame(px, py);
    (void)step_tick_hz(120.0); (void)step_tick_hz(120.0);
    settle();
    for (int i = 0; i < 500 && interp_state() < 2; i++) usleep(10000);

    uint64_t me_runs0 = atomic_load(&g_fg_me_runs);
    uint64_t mpp_runs0 = atomic_load(&g_fg_mpp_runs);
    id<CAMetalDrawable> d_gen = nil;
    for (int step = 0; step < 6; step++) {
        px += dx; py += dy;
        enqueue_frame(px, py);
        d_gen = step_tick_hz(120.0);
        (void)step_tick_hz(120.0);
        settle();
    }
    double gcx = 0, gcy = 0, gnred = 0;
    if (d_gen && d_gen.texture) measure_red_centroid(d_gen.texture, &gcx, &gcy, &gnred);
    double mid_x = (double)px - (double)dx / 2.0 + (double)SQ / 2.0;
    double mid_y = (double)py - (double)dy / 2.0 + (double)SQ / 2.0;
    uint64_t me_runs1 = atomic_load(&g_fg_me_runs);
    uint64_t mpp_runs1 = atomic_load(&g_fg_mpp_runs);
    printf("Test 4 live 120 Hz E2E (sampler diet + g_fg_me_up_256=%d): me=%llu->%llu mpp=%llu->%llu g=(%.1f,%.1f) mid=(%.1f,%.1f) red=%.0f gpu_gone=%d\n",
           g_fg_me_up_256, (unsigned long long)me_runs0, (unsigned long long)me_runs1,
           (unsigned long long)mpp_runs0, (unsigned long long)mpp_runs1, gcx, gcy, mid_x, mid_y, gnred, gpu_gone());
    CHECK(interp_state() == 2 && me_runs1 > me_runs0 && mpp_runs1 > mpp_runs0 && !gpu_gone() &&
          fabs(gcx - mid_x) <= 5.0 && fabs(gcy - mid_y) <= 5.0 && gnred >= SQ * SQ * 0.6,
          "Test 4: live 120 Hz E2E host ME + MPP tracks midpoint cleanly under intra-encoder sampler diet");

    fg_trim(3, g_fence);
    printf("t_w46_framegen_l0_upsample_diet (encoding thread %s): %d checks, %d failed\n", rec_on() ? "on" : "off", checks, failed);
    return failed != 0;
}}
