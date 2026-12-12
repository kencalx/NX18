// Wave 42 Track W42-1: FrameGen 120 Hz GPU Overhaul — L0 Motion Solve + Active-Tile Render Cut-Guard
// + Lossless g_fg_out + Optimized fg_mpp_flow_l1 (Static-Tile Early-Out & 128-Thread Parallel SAD).
// Verified under MTL_DEBUG_LAYER=1 (DM_NVN_ENC_THREAD=0 and 1):
//   0. Init & render PSO cache for all 6 output formats (RGBA8/BGRA8 linear & sRGB, RGBA16F, RGB10A2).
//   (a) fg_me_solve_l0 + 4-tap fg_me_upsample_mot motion accuracy & PSNR:
//       - Synthetic sub-pixel translation (+9.6, -4.8 input px): mean EPE <= 0.6 px, warped PSNR >= 30 dB
//       - Sharp depth discontinuity (moving foreground z=0.85 over static bg z=0.15): crisp edge separation
//       - Static HUD over moving background (+16 px pan, uniform depth): HUD pinned <= 0.25 px & sparse tiles
//       - Scene cut and stationary frame: zero motion, full cut_l0=1.0, all tiles active
//   (b) Active-tile indirect render cut-guard pass bit-accuracy on linear & sRGB g_fg_out (no ShaderWrite):
//       - 0 active tiles (instanceCount == 0): 0 differing bytes
//       - Sparse HUD tiles: bit-exact col inside HUD, bit-exact untouched g_fg_out outside margin
//       - Full scene cut: 0 differing bytes vs col on RGBA8Unorm, RGBA8Unorm_sRGB, BGRA8Unorm_sRGB
//   (c) fg_mpp_flow_l1 static-tile early-out & 128-thread parallel SAD arbitration bit-exactness vs pre-W42 ref.
//   (d) MTL4FXFrameInterpolator probe: L0 (480x270) vs iw x ih (1536x864) motion texture & outputTextureUsage.
//   (e) GPU timestamp (GPUEndTime - GPUStartTime) microbenchmarks:
//       - Baseline full-res upsample_mot + cut_guard compute vs W42-1 solve_l0 + 4-tap upsample + render cut-guard
//       - Baseline fg_mpp_flow_l1 vs W42-1 optimized fg_mpp_flow_l1 (dense dynamic + mixed static-HUD)
//   (f) Live 120 Hz ProMotion fg_present_gen_ E2E (lossless g_fg_out, sRGB/linear/partial/cut, clean fg_trim(3)).
#include "../nvn/nvn_mtl.m"
#include "../nvn/nvn_fstep.h"
#include "t_mtl4.h"
#include <objc/runtime.h>

int test_focus = 1, test_fullscreen, test_variable_refresh, test_game_fps = 60, test_screen_hz = 120, test_match_fps;
uint64_t test_focus_since;

static uint8_t g_fps_page[4096] __attribute__((aligned(4096)));
uint8_t *dm_fps_state = g_fps_page;   // strong override of hle_nvn.c weak dm_fps_state

static _Atomic int test_thermal, test_low_power;
int dm_thermal_now(void) { return atomic_load(&test_thermal); }
int dm_low_power_now(void) { return atomic_load(&test_low_power); }

@interface FakeLinkUpdateW42 : NSObject
@property id<CAMetalDrawable> drawable;
@property CFTimeInterval targetPresentationTimestamp;
@property CFTimeInterval targetTimestamp;
@end
@implementation FakeLinkUpdateW42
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

// Pre-W42 baseline kernels (full-res fg_me_upsample_mot_ref, full-res fg_me_cut_guard_ref, and
// pre-W42 fg_mpp_flow_l1_ref without static-tile early-out or 128-thread parallel SAD) for parity & GPU timing.
static const char k_w42_ref_msl[] =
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
"static inline void fg_load3x3_reuse_center(texture2d<half, access::read> tex, int2 p, int w, int h, half center,\n"
"                                           thread half3 &r0, thread half3 &r1, thread half3 &r2) {\n"
"  uint x0 = uint(clamp(p.x - 1, 0, w - 1)), x1 = uint(clamp(p.x, 0, w - 1)), x2 = uint(clamp(p.x + 1, 0, w - 1));\n"
"  uint y0 = uint(clamp(p.y - 1, 0, h - 1)), y1 = uint(clamp(p.y, 0, h - 1)), y2 = uint(clamp(p.y + 1, 0, h - 1));\n"
"  r0 = half3(tex.read(uint2(x0, y0)).x, tex.read(uint2(x1, y0)).x, tex.read(uint2(x2, y0)).x);\n"
"  r1 = half3(tex.read(uint2(x0, y1)).x, center, tex.read(uint2(x2, y1)).x);\n"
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
"  if (fg_stat_is_cut(stat->total_cnt, stat->sum_sad, stat->hi_cnt) ||\n"
"      fg_stat_is_still(stat->total_cnt, stat->sum_sad, stat->hi_cnt, stat->nz_cnt) ||\n"
"      gid.x >= p.cw || gid.y >= p.ch) { mot.write(half4(0.0h), gid); return; }\n"
"  float u = (float(gid.x) + 0.5f) / float(p.cw), v = (float(gid.y) + 0.5f) / float(p.ch);\n"
"  int w0 = int(p.w0), h0 = int(p.h0), w1 = int(m1.get_width()), h1 = int(m1.get_height());\n"
"  int2 c0 = int2(clamp(int(u * float(w0)), 0, w0 - 1), clamp(int(v * float(h0)), 0, h0 - 1));\n"
"  int2 c1 = int2(clamp(int(u * float(w1)), 0, w1 - 1), clamp(int(v * float(h1)), 0, h1 - 1));\n"
"  float2 cand0 = float2(m1.read(uint2(c1)).xy);\n"
"  float2 nb_v[4]; int2 nb_off[4]; int n_nb = 0;\n"
"  if (c1.x > 0) { float2 v1 = float2(m1.read(uint2(uint(c1.x - 1), uint(c1.y))).xy); if ((v1.x != 0.0f || v1.y != 0.0f) && (v1.x != cand0.x || v1.y != cand0.y)) { nb_v[n_nb] = v1; nb_off[n_nb] = int2(-1, 0); n_nb++; } }\n"
"  if (c1.x + 1 < w1) { float2 v1 = float2(m1.read(uint2(uint(c1.x + 1), uint(c1.y))).xy); if ((v1.x != 0.0f || v1.y != 0.0f) && (v1.x != cand0.x || v1.y != cand0.y)) { nb_v[n_nb] = v1; nb_off[n_nb] = int2(1, 0); n_nb++; } }\n"
"  if (c1.y > 0) { float2 v1 = float2(m1.read(uint2(uint(c1.x), uint(c1.y - 1))).xy); if ((v1.x != 0.0f || v1.y != 0.0f) && (v1.x != cand0.x || v1.y != cand0.y)) { nb_v[n_nb] = v1; nb_off[n_nb] = int2(0, -1); n_nb++; } }\n"
"  if (c1.y + 1 < h1) { float2 v1 = float2(m1.read(uint2(uint(c1.x), uint(c1.y + 1))).xy); if ((v1.x != 0.0f || v1.y != 0.0f) && (v1.x != cand0.x || v1.y != cand0.y)) { nb_v[n_nb] = v1; nb_off[n_nb] = int2(0, 1); n_nb++; } }\n"
"  bool has_c0 = (cand0.x != 0.0f || cand0.y != 0.0f);\n"
"  if (!has_c0 && n_nb == 0) { mot.write(half4(0.0h), gid); return; }\n"
"  float2 s10 = float2(float(w0) / float(w1), float(h0) / float(h1));\n"
"  half3 r0, r1, r2, p0, p1, p2;\n"
"  fg_load3x3(cur_l0, c0, w0, h0, r0, r1, r2);\n"
"  fg_load3x3(prev_l0, c0, w0, h0, p0, p1, p2);\n"
"  half3 a0 = abs(r0 - p0), a1 = abs(r1 - p1), a2 = abs(r2 - p2);\n"
"  half3 d0_sum = a0 + a1 + a2;\n"
"  float2 best_v = float2(0.0f);\n"
"  float best_cost = float(d0_sum.x + d0_sum.y + d0_sum.z) * (1.0f / 9.0f);\n"
"  float raw_zero = best_cost, dc0 = float(a1.y);\n"
"  half rmax = max(max(r0.x, max(r0.y, r0.z)), max(max(r1.x, max(r1.y, r1.z)), max(r2.x, max(r2.y, r2.z))));\n"
"  half rmin = min(min(r0.x, min(r0.y, r0.z)), min(min(r1.x, min(r1.y, r1.z)), min(r2.x, min(r2.y, r2.z))));\n"
"  float contrast = float(rmax - rmin);\n"
"  const half thr = half(0.008f);\n"
"  uint static_cnt = uint(a0.x <= thr) + uint(a0.y <= thr) + uint(a0.z <= thr) + uint(a1.x <= thr) + uint(a1.y <= thr) + uint(a1.z <= thr) + uint(a2.x <= thr) + uint(a2.y <= thr) + uint(a2.z <= thr);\n"
"  int2 seen_d0[5]; float seen_raw[5]; int n_d0 = 0;\n"
"  if (has_c0) {\n"
"    float m_pen0 = 0.001f * (fabs(cand0.x) + fabs(cand0.y));\n"
"    if (m_pen0 < best_cost) {\n"
"      int2 d0 = int2(round(cand0 * s10));\n"
"      float raw = (d0.x == 0 && d0.y == 0) ? raw_zero : fg_sad3x3_cached(r0, r1, r2, prev_l0, c0 + d0, w0, h0);\n"
"      if (d0.x != 0 || d0.y != 0) { seen_d0[n_d0] = d0; seen_raw[n_d0] = raw; n_d0++; }\n"
"      float cost = raw + m_pen0;\n"
"      if (cost < best_cost) { best_cost = cost; best_v = cand0; }\n"
"    }\n"
"  }\n"
"  if (n_nb > 0) {\n"
"    int dx_here = int(min(p.dox + gid.x, p.dep_w - 1u)), dy_here = int(min(p.doy + gid.y, p.dep_h - 1u));\n"
"    int dstep_x = max(1, int(p.cw / max(1u, uint(w1)))), dstep_y = max(1, int(p.ch / max(1u, uint(h1))));\n"
"    bool have_z = false; float z_here = 0.0f;\n"
"    for (int i = 0; i < n_nb; i++) {\n"
"      float2 cand = nb_v[i]; float m_pen = 0.001f * (fabs(cand.x) + fabs(cand.y));\n"
"      if (m_pen >= best_cost) continue;\n"
"      if (!have_z) { z_here = dep.read(uint2(dx_here, dy_here)); have_z = true; }\n"
"      int dpx = clamp(dx_here + nb_off[i].x * dstep_x, 0, int(p.dep_w) - 1), dpy = clamp(dy_here + nb_off[i].y * dstep_y, 0, int(p.dep_h) - 1);\n"
"      float dz = fabs(z_here - dep.read(uint2(dpx, dpy)));\n"
"      float pen = ((dz > 0.015f) ? (0.35f + dz * 2.0f) : 0.0f) + m_pen;\n"
"      if (pen >= best_cost) continue;\n"
"      int2 d0 = int2(round(cand * s10)); float raw = raw_zero;\n"
"      if (d0.x != 0 || d0.y != 0) {\n"
"        bool hit = false; for (int m = 0; m < n_d0; m++) if (seen_d0[m].x == d0.x && seen_d0[m].y == d0.y) { raw = seen_raw[m]; hit = true; break; }\n"
"        if (!hit) { raw = fg_sad3x3_cached(r0, r1, r2, prev_l0, c0 + d0, w0, h0); seen_d0[n_d0] = d0; seen_raw[n_d0] = raw; n_d0++; }\n"
"      }\n"
"      if (raw + pen < best_cost) { best_cost = raw + pen; best_v = cand; }\n"
"    }\n"
"  }\n"
"  if ((best_v.x != 0.0f || best_v.y != 0.0f) && dc0 <= 0.006f && contrast >= 0.18f && static_cnt >= 4u) {\n"
"    int2 d_best = int2(round(best_v * s10)); int2 sp = clamp(c0 + d_best, int2(0), int2(w0 - 1, h0 - 1));\n"
"    half p_sp = (sp.x == c0.x && sp.y == c0.y) ? p1.y : prev_l0.read(uint2(sp)).x;\n"
"    if (fabs(float(r1.y - p_sp)) > dc0 + 0.04f) best_v = float2(0.0f);\n"
"  }\n"
"  float sx = float(p.cw) / float(w1), sy = float(p.ch) / float(h1);\n"
"  mot.write(half4(half(clamp(best_v.x * sx, -float(p.cw) * 0.25f, float(p.cw) * 0.25f)), half(clamp(best_v.y * sy, -float(p.ch) * 0.25f, float(p.ch) * 0.25f)), 0.0h, 0.0h), gid);\n"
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
"      fg_stat_is_still(stat->total_cnt, stat->sum_sad, stat->hi_cnt, stat->nz_cnt)) { out_raw.write(col_raw.read(gid), gid); return; }\n"
"  float u = (float(gid.x) + 0.5f) / float(ow), v = (float(gid.y) + 0.5f) / float(oh);\n"
"  int w0 = int(cur_l0.get_width()), h0 = int(cur_l0.get_height()), w1 = int(m1.get_width()), h1 = int(m1.get_height());\n"
"  int2 c0 = int2(clamp(int(u * float(w0)), 0, w0 - 1), clamp(int(v * float(h0)), 0, h0 - 1));\n"
"  half rc = cur_l0.read(uint2(c0)).x, pc = prev_l0.read(uint2(c0)).x;\n"
"  float dc0 = fabs(float(rc - pc));\n"
"  if (dc0 > 0.006f) return;\n"
"  int2 c1 = int2(clamp(int(u * float(w1)), 0, w1 - 1), clamp(int(v * float(h1)), 0, h1 - 1));\n"
"  float best_mag = 0.0f; float2 bg_v = float2(0.0f);\n"
"  int xm1 = max(0, c1.x - 1), xp1 = min(w1 - 1, c1.x + 1), ym1 = max(0, c1.y - 1), yp1 = min(h1 - 1, c1.y + 1);\n"
"  int xm3 = max(0, c1.x - 3), xp3 = min(w1 - 1, c1.x + 3), ym3 = max(0, c1.y - 3), yp3 = min(h1 - 1, c1.y + 3);\n"
"  fg_cut_tap(m1, c1.x, c1.y, best_mag, bg_v);\n"
"  if (c1.x > 0) fg_cut_tap(m1, xm1, c1.y, best_mag, bg_v); if (c1.x < w1 - 1) fg_cut_tap(m1, xp1, c1.y, best_mag, bg_v);\n"
"  if (c1.y > 0) fg_cut_tap(m1, c1.x, ym1, best_mag, bg_v); if (c1.y < h1 - 1) fg_cut_tap(m1, c1.x, yp1, best_mag, bg_v);\n"
"  if (xm3 != xm1) fg_cut_tap(m1, xm3, c1.y, best_mag, bg_v); if (xp3 != xp1) fg_cut_tap(m1, xp3, c1.y, best_mag, bg_v);\n"
"  if (ym3 != ym1) fg_cut_tap(m1, c1.x, ym3, best_mag, bg_v); if (yp3 != yp1) fg_cut_tap(m1, c1.x, yp3, best_mag, bg_v);\n"
"  if (best_mag < 0.75f) return;\n"
"  half3 r0, r1, r2; fg_load3x3_reuse_center(cur_l0, c0, w0, h0, rc, r0, r1, r2);\n"
"  half rmax = max(max(r0.x, max(r0.y, r0.z)), max(max(r1.x, max(r1.y, r1.z)), max(r2.x, max(r2.y, r2.z))));\n"
"  half rmin = min(min(r0.x, min(r0.y, r0.z)), min(min(r1.x, min(r1.y, r1.z)), min(r2.x, min(r2.y, r2.z))));\n"
"  if (float(rmax - rmin) < 0.18f) return;\n"
"  float2 s10 = float2(float(w0) / float(w1), float(h0) / float(h1));\n"
"  int2 d_bg = int2(round(bg_v * s10)), sp = clamp(c0 + d_bg, int2(0), int2(w0 - 1, h0 - 1));\n"
"  if (sp.x == c0.x && sp.y == c0.y) return;\n"
"  if (!(fabs(float(rc - prev_l0.read(uint2(sp)).x)) > dc0 + 0.04f)) return;\n"
"  half3 p0, p1, p2; fg_load3x3_reuse_center(prev_l0, c0, w0, h0, pc, p0, p1, p2);\n"
"  half3 a0 = abs(r0 - p0), a1 = abs(r1 - p1), a2 = abs(r2 - p2); const half thr = half(0.008f);\n"
"  uint static_cnt = uint(a0.x <= thr) + uint(a0.y <= thr) + uint(a0.z <= thr) + uint(a1.x <= thr) + uint(a1.y <= thr) + uint(a1.z <= thr) + uint(a2.x <= thr) + uint(a2.y <= thr) + uint(a2.z <= thr);\n"
"  if (static_cnt < 3u) return;\n"
"  out_raw.write(col_raw.read(gid), gid);\n"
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
"    uint li [[thread_index_in_threadgroup]]) {\n"
"  int iw1 = int(p.w1), ih1 = int(p.h1), tx0 = int(tg.x) * 8, ty0 = int(tg.y) * 8;\n"
"  if (fg_stat_is_cut(stat->total_cnt, stat->sum_sad, stat->hi_cnt) ||\n"
"      fg_stat_is_still(stat->total_cnt, stat->sum_sad, stat->hi_cnt, stat->nz_cnt)) {\n"
"    if (li < 64u) { int gx = tx0 + int(li & 7u), gy = ty0 + int(li >> 3u); if (gx < iw1 && gy < ih1) m1_out.write(half4(0.0h), uint2(uint(gx), uint(gy))); }\n"
"    return;\n"
"  }\n"
"  threadgroup half tg_luma[16][16], in_tg[14 * 16 * 6], h1_tg[12 * 16 * 16], h2_tg[8 * 8 * 16];\n"
"  for (uint idx = li; idx < 256u; idx += 128u) {\n"
"    uint ly = idx >> 4u, lx = idx & 15u;\n"
"    tg_luma[ly][lx] = cur_l1.read(uint2(uint(clamp(tx0 - 4 + int(lx), 0, iw1 - 1)), uint(clamp(ty0 - 4 + int(ly), 0, ih1 - 1)))).x;\n"
"  }\n"
"  threadgroup_barrier(mem_flags::mem_threadgroup);\n"
"  float2 inv_sz = float2(1.0f / float(p.w1), 1.0f / float(p.h1));\n"
"  for (uint idx = li; idx < 14u * 16u; idx += 128u) {\n"
"    uint ly = idx >> 4u, lx = idx & 15u, base = idx * 6u;\n"
"    int gx = tx0 - 3 + int(lx), gy = ty0 - 3 + int(ly);\n"
"    if (lx < 14u && gx >= 0 && gx < iw1 && gy >= 0 && gy < ih1) {\n"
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
"  if (li >= 64u) return;\n"
"  uint lx = li & 7u, ly = li >> 3u; int gx = tx0 + int(lx), gy = ty0 + int(ly);\n"
"  if (gx >= iw1 || gy >= ih1) return;\n"
"  uint2 gp = uint2(uint(gx), uint(gy));\n"
"  float2 v_bm = float2(m1_in.read(gp).xy);\n"
"  half3 r0 = half3(tg_luma[ly + 3u][lx + 3u], tg_luma[ly + 3u][lx + 4u], tg_luma[ly + 3u][lx + 5u]);\n"
"  half3 r1 = half3(tg_luma[ly + 4u][lx + 3u], tg_luma[ly + 4u][lx + 4u], tg_luma[ly + 4u][lx + 5u]);\n"
"  half3 r2 = half3(tg_luma[ly + 5u][lx + 3u], tg_luma[ly + 5u][lx + 4u], tg_luma[ly + 5u][lx + 5u]);\n"
"  half pc = prev_l1.read(gp).x; float dc0 = fabs(float(r1.y - pc));\n"
"  half rmax = max(max(r0.x, max(r0.y, r0.z)), max(max(r1.x, max(r1.y, r1.z)), max(r2.x, max(r2.y, r2.z))));\n"
"  half rmin = min(min(r0.x, min(r0.y, r0.z)), min(min(r1.x, min(r1.y, r1.z)), min(r2.x, min(r2.y, r2.z))));\n"
"  float contrast = float(rmax - rmin);\n"
"  if (dc0 <= 0.006f && contrast >= 0.18f) { m1_out.write(half4(half(v_bm.x), half(v_bm.y), 0.0h, 0.0h), gp); return; }\n"
"  uint hbase = li * 16u; float dvx = float(w_buf[3248u]), dvy = float(w_buf[3249u]), raw_conf = float(w_buf[3250u]);\n"
"  for (uint ci = 0u; ci < 16u; ci++) {\n"
"    float h = float(h2_tg[hbase + ci]) + float(w_buf[3184u + ci]), a = h / (1.0f + exp(-h));\n"
"    dvx += a * float(w_buf[3200u + ci]); dvy += a * float(w_buf[3216u + ci]); raw_conf += a * float(w_buf[3232u + ci]);\n"
"  }\n"
"  if (!isfinite(dvx) || !isfinite(dvy) || !isfinite(raw_conf)) { m1_out.write(half4(half(v_bm.x), half(v_bm.y), 0.0h, 0.0h), gp); return; }\n"
"  float conf = 1.0f / (1.0f + exp(-clamp(raw_conf, -8.0f, 8.0f)));\n"
"  float2 dv = clamp(float2(dvx, dvy), float2(-1.5f), float2(1.5f)) * conf;\n"
"  if (fabs(dv.x) + fabs(dv.y) < 0.03f) { m1_out.write(half4(half(v_bm.x), half(v_bm.y), 0.0h, 0.0h), gp); return; }\n"
"  float2 v_ml = v_bm + dv;\n"
"  float err_bm = fg_sad3x3_sample(r0, r1, r2, prev_l1, samp, float2(float(gx), float(gy)) + v_bm, inv_sz);\n"
"  float err_ml = fg_sad3x3_sample(r0, r1, r2, prev_l1, samp, float2(float(gx), float(gy)) + v_ml, inv_sz);\n"
"  float tol = (contrast < 0.03f) ? 0.004f : 0.0f;\n"
"  float2 v_final = (err_ml <= err_bm + tol) ? v_ml : v_bm;\n"
"  m1_out.write(half4(half(v_final.x), half(v_final.y), 0.0h, 0.0h), gp);\n"
"}\n"
"#endif\n";

static id<MTLLibrary> compile_msl_offline(const char *src, const char *tag) {
    char tmpl[256];
    snprintf(tmpl, sizeof tmpl, "/tmp/nx18_w42_%s_XXXXXX", tag);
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

// Execute a single Metal 4 command buffer on g_q4 and return GPU execution time in microseconds (GPUEndTime - GPUStartTime).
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
    float top = v00 + (v10 - v00) * fx;
    float bot = v01 + (v11 - v01) * fx;
    return top + (bot - top) * fy;
}

static inline float synth_luma_pattern(float x, float y) {
    float v = 0.50f
            + 0.24f * sinf(x * 0.085f + y * 0.043f)
            + 0.16f * cosf(x * 0.131f - y * 0.097f)
            + 0.08f * sinf(x * 0.213f + y * 0.179f);
    if (v < 0.04f) v = 0.04f;
    if (v > 0.96f) v = 0.96f;
    return v;
}

// -----------------------------------------------------------------------------
// Test (a): fg_me_solve_l0 + 4-tap fg_me_upsample_mot accuracy & PSNR
// -----------------------------------------------------------------------------
static int test_l0_solve_and_upsample(id<MTL4ArgumentTable> at) {
    const NSUInteger iw = 1536, ih = 864, w0 = 480, h0 = 270, w1 = 240, h1 = 135;
    const NSUInteger ntiles_max = ((w0 + 7) / 8) * ((h0 + 7) / 8);

    id<MTLTexture> cur_l0  = make_priv_tex(MTLPixelFormatR8Unorm, w0, h0, MTLTextureUsageShaderRead);
    id<MTLTexture> prev_l0 = make_priv_tex(MTLPixelFormatR8Unorm, w0, h0, MTLTextureUsageShaderRead);
    id<MTLTexture> m1      = make_priv_tex(MTLPixelFormatRG16Float, w1, h1, MTLTextureUsageShaderRead);
    id<MTLTexture> m0      = make_priv_tex(MTLPixelFormatRG16Float, w0, h0, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
    id<MTLTexture> cut_l0  = make_priv_tex(MTLPixelFormatR8Unorm, w0, h0, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
    id<MTLTexture> dep     = make_priv_tex(MTLPixelFormatDepth32Float, iw, ih, MTLTextureUsageShaderRead);
    id<MTLTexture> mot     = make_priv_tex(MTLPixelFormatRG16Float, iw, ih, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);

    id<MTLBuffer> b_u     = [g_dev newBufferWithLength:256 options:MTLResourceStorageModeShared];
    id<MTLBuffer> b_stat  = [g_dev newBufferWithLength:sizeof(fg_me_stat) options:MTLResourceStorageModeShared];
    id<MTLBuffer> b_ind   = [g_dev newBufferWithLength:256 options:MTLResourceStorageModeShared];
    id<MTLBuffer> b_tiles = [g_dev newBufferWithLength:((ntiles_max * 4 + 255) & ~255ul) options:MTLResourceStorageModeShared];

    uint8_t *cur0 = malloc(w0 * h0);
    uint8_t *prev0 = malloc(w0 * h0);
    __fp16 *m1_cpu = malloc(w1 * h1 * 4);
    float *dep_cpu = malloc(iw * ih * 4);
    float *mot_out = malloc(iw * ih * 2 * sizeof(float));
    uint8_t *cut_out = malloc(w0 * h0);

    *(fg_me_params *)b_u.contents = (fg_me_params){
        .w0 = (uint32_t)w0, .h0 = (uint32_t)h0,
        .iw = (uint32_t)iw, .ih = (uint32_t)ih,
        .cw = (uint32_t)iw, .ch = (uint32_t)ih,
        .dox = 0, .doy = 0, .dep_w = (uint32_t)iw, .dep_h = (uint32_t)ih,
        .rev = 0, .has_prev_m2 = 0, .ml_in_stride = 0, .ml_out_stride = 0,
        .w1 = (uint32_t)w1, .h1 = (uint32_t)h1,
    };

    void (^dispatch_solve_and_up)(fg_me_stat) = ^(fg_me_stat st) {
        *(fg_me_stat *)b_stat.contents = st;
        *(fg_me_indirect *)b_ind.contents = (fg_me_indirect){ 6u, 0u, 0u, 0u };
        T4 *cb = t4_begin();
        t4_keep(cb, g_fg_me_pso_solve); t4_keep(cb, g_fg_me_pso_up_m0);
        t4_use(cb, cur_l0); t4_use(cb, prev_l0); t4_use(cb, m1); t4_use(cb, m0); t4_use(cb, cut_l0);
        t4_use(cb, dep); t4_use(cb, mot);
        t4_use(cb, b_u); t4_use(cb, b_stat); t4_use(cb, b_ind); t4_use(cb, b_tiles);
        id<MTL4ComputeCommandEncoder> ce = t4_compute(cb);
        [ce setArgumentTable:at];
        [at setTexture:cur_l0.gpuResourceID atIndex:0];
        [at setTexture:prev_l0.gpuResourceID atIndex:1];
        [at setTexture:m1.gpuResourceID atIndex:2];
        [at setTexture:m0.gpuResourceID atIndex:3];
        [at setTexture:cut_l0.gpuResourceID atIndex:4];
        [at setTexture:dep.gpuResourceID atIndex:5];
        [at setSamplerState:g_fg_me_samp_rid atIndex:0];
        [at setAddress:b_u.gpuAddress atIndex:0];
        [at setAddress:b_stat.gpuAddress atIndex:1];
        [at setAddress:b_ind.gpuAddress atIndex:2];
        [at setAddress:b_tiles.gpuAddress atIndex:3];
        [ce setComputePipelineState:g_fg_me_pso_solve];
        [ce dispatchThreadgroups:MTLSizeMake((w0 + 7) / 8, (h0 + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
        [ce barrierAfterEncoderStages:MTLStageDispatch beforeEncoderStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice];
        [at setTexture:m0.gpuResourceID atIndex:0];
        [at setTexture:dep.gpuResourceID atIndex:1];
        [at setTexture:mot.gpuResourceID atIndex:2];
        [at setAddress:b_u.gpuAddress atIndex:0];
        [at setAddress:b_stat.gpuAddress atIndex:1];
        fg_me_dispatch_2d(ce, g_fg_me_pso_up_m0, iw, ih);
        t4_end(cb, ce);
        t4_wait(cb);
    };

    const fg_me_stat st_active = { .sum_sad = 4096, .hi_cnt = 10, .total_cnt = 2000, .cut = 0, .nz_cnt = 1500 };
    const fg_me_stat st_still  = { .sum_sad = 8,    .hi_cnt = 0,  .total_cnt = 2000, .cut = 0, .nz_cnt = 0 };
    const fg_me_stat st_cut    = { .sum_sad = 160000, .hi_cnt = 1500, .total_cnt = 2000, .cut = 1, .nz_cnt = 1900 };

    // Case (a1): Sub-pixel translation (+9.6, -4.8) input px == (+3.0, -1.5) L0 px == (+1.5, -0.75) L1 px
    const float true_vx_in = 9.6f, true_vy_in = -4.8f;
    const float vx_l0 = true_vx_in * ((float)w0 / (float)iw);
    const float vy_l0 = true_vy_in * ((float)h0 / (float)ih);
    const float vx_l1 = true_vx_in * ((float)w1 / (float)iw);
    const float vy_l1 = true_vy_in * ((float)h1 / (float)ih);
    for (NSUInteger y = 0; y < h0; y++) {
        for (NSUInteger x = 0; x < w0; x++) {
            cur0[y * w0 + x]  = (uint8_t)(synth_luma_pattern((float)x, (float)y) * 255.0f + 0.5f);
            prev0[y * w0 + x] = (uint8_t)(synth_luma_pattern((float)x - vx_l0, (float)y - vy_l0) * 255.0f + 0.5f);
        }
    }
    for (NSUInteger y = 0; y < h1; y++) {
        for (NSUInteger x = 0; x < w1; x++) {
            m1_cpu[2 * (y * w1 + x) + 0] = (__fp16)vx_l1;
            m1_cpu[2 * (y * w1 + x) + 1] = (__fp16)vy_l1;
        }
    }
    for (NSUInteger i = 0; i < iw * ih; i++) dep_cpu[i] = 0.5f;
    upload_tex(cur_l0, cur0, 1); upload_tex(prev_l0, prev0, 1); upload_tex(m1, m1_cpu, 4); upload_tex(dep, dep_cpu, 4);
    dispatch_solve_and_up(st_active);
    download_rg16f(mot, mot_out);
    download_bytes(cut_l0, cut_out, 1);
    uint32_t trans_tiles = ((const fg_me_indirect *)b_ind.contents)->instanceCount;

    double epe_sum = 0.0, mse_warp = 0.0, mse_zero = 0.0;
    uint64_t cnt = 0;
    for (NSUInteger y = 24; y + 24 < ih; y += 2) {
        for (NSUInteger x = 24; x + 24 < iw; x += 2) {
            float vx = mot_out[2 * (y * iw + x) + 0];
            float vy = mot_out[2 * (y * iw + x) + 1];
            epe_sum += hypot((double)(vx - true_vx_in), (double)(vy - true_vy_in));
            float lx = ((float)x + 0.5f) * ((float)w0 / (float)iw) - 0.5f;
            float ly = ((float)y + 0.5f) * ((float)h0 / (float)ih) - 0.5f;
            float cv = sample_bilinear_u8(cur0, (int)w0, (int)h0, lx, ly);
            float pv_warp = sample_bilinear_u8(prev0, (int)w0, (int)h0, lx + vx * ((float)w0 / (float)iw), ly + vy * ((float)h0 / (float)ih));
            float pv_zero = sample_bilinear_u8(prev0, (int)w0, (int)h0, lx, ly);
            mse_warp += (double)(cv - pv_warp) * (double)(cv - pv_warp);
            mse_zero += (double)(cv - pv_zero) * (double)(cv - pv_zero);
            cnt++;
        }
    }
    double mean_epe = epe_sum / (double)cnt;
    double psnr_warp = (mse_warp > 1e-12) ? (10.0 * log10(1.0 / (mse_warp / (double)cnt))) : 99.0;
    double psnr_zero = (mse_zero > 1e-12) ? (10.0 * log10(1.0 / (mse_zero / (double)cnt))) : 99.0;
    printf("Test (a1) sub-pixel translation: mean_EPE=%.3f px, warped_PSNR=%.2f dB (zero=%.2f dB), active_tiles=%u/%lu\n",
           mean_epe, psnr_warp, psnr_zero, trans_tiles, (unsigned long)ntiles_max);
    int ok_a1 = (mean_epe <= 0.6 && psnr_warp >= 30.0 && psnr_warp > psnr_zero + 10.0 && trans_tiles == 0u);

    // Case (a2): Sharp depth discontinuity (foreground box moving +19.2 px at z=0.85 over stationary textured bg at z=0.15)
    const NSUInteger bx0 = 480, bx1 = 960, by0 = 240, by1 = 600;
    const float fg_vx_in = 19.2f;
    const float fg_vx_l0 = fg_vx_in * ((float)w0 / (float)iw);
    const float fg_vx_l1 = fg_vx_in * ((float)w1 / (float)iw);
    for (NSUInteger y = 0; y < h0; y++) {
        NSUInteger iy = (y * ih) / h0;
        for (NSUInteger x = 0; x < w0; x++) {
            NSUInteger ix = (x * iw) / w0;
            int in_fg = (ix >= bx0 && ix < bx1 && iy >= by0 && iy < by1);
            float lc = in_fg ? synth_luma_pattern((float)x * 1.4f + 13.0f, (float)y * 1.4f) : synth_luma_pattern((float)x, (float)y);
            float lp = in_fg ? synth_luma_pattern(((float)x - fg_vx_l0) * 1.4f + 13.0f, (float)y * 1.4f) : synth_luma_pattern((float)x, (float)y);
            cur0[y * w0 + x]  = (uint8_t)(lc * 255.0f + 0.5f);
            prev0[y * w0 + x] = (uint8_t)(lp * 255.0f + 0.5f);
        }
    }
    for (NSUInteger y = 0; y < h1; y++) {
        NSUInteger iy = (y * ih) / h1;
        for (NSUInteger x = 0; x < w1; x++) {
            NSUInteger ix = (x * iw) / w1;
            int in_fg = (ix >= bx0 && ix < bx1 && iy >= by0 && iy < by1);
            m1_cpu[2 * (y * w1 + x) + 0] = (__fp16)(in_fg ? fg_vx_l1 : 0.0f);
            m1_cpu[2 * (y * w1 + x) + 1] = (__fp16)0.0f;
        }
    }
    for (NSUInteger y = 0; y < ih; y++) {
        for (NSUInteger x = 0; x < iw; x++) {
            int in_fg = (x >= bx0 && x < bx1 && y >= by0 && y < by1);
            dep_cpu[y * iw + x] = in_fg ? 0.85f : 0.15f;
        }
    }
    upload_tex(cur_l0, cur0, 1); upload_tex(prev_l0, prev0, 1); upload_tex(m1, m1_cpu, 4); upload_tex(dep, dep_cpu, 4);
    dispatch_solve_and_up(st_active);
    download_rg16f(mot, mot_out);
    // Measure 2 px inside foreground edge vs 2 px outside in background along vertical edge x=bx0
    double fg_edge_err = 0.0, bg_edge_bleed = 0.0;
    int edge_n = 0;
    for (NSUInteger y = by0 + 24; y < by1 - 24; y++) {
        float v_in  = mot_out[2 * (y * iw + (bx0 + 2)) + 0];
        float v_out = mot_out[2 * (y * iw + (bx0 - 2)) + 0];
        fg_edge_err += fabs((double)v_in - (double)fg_vx_in);
        bg_edge_bleed += fabs((double)v_out);
        edge_n++;
    }
    fg_edge_err /= (double)edge_n;
    bg_edge_bleed /= (double)edge_n;
    printf("Test (a2) depth discontinuity: fg_edge_err=%.3f px, bg_edge_bleed=%.3f px\n", fg_edge_err, bg_edge_bleed);
    int ok_a2 = (fg_edge_err <= 1.0 && bg_edge_bleed <= 0.5);

    // Case (a3): Static HUD over panning background (+19.2 px X, uniform depth 0.25)
    const NSUInteger hx0 = 200, hx1 = 232, hy0 = 100, hy1 = 132;   // L0 coords (32x32 L0 == 4x4 L0 tiles)
    for (NSUInteger y = 0; y < h0; y++) {
        for (NSUInteger x = 0; x < w0; x++) {
            int in_core = (x >= hx0 + 4 && x < hx1 - 4 && y >= hy0 + 4 && y < hy1 - 4);
            int in_ring = !in_core && (x >= hx0 && x < hx1 && y >= hy0 && y < hy1);
            if (in_core) {
                cur0[y * w0 + x] = prev0[y * w0 + x] = 248;
            } else if (in_ring) {
                cur0[y * w0 + x] = prev0[y * w0 + x] = 10;
            } else {
                cur0[y * w0 + x]  = (uint8_t)(synth_luma_pattern((float)x, (float)y) * 180.0f + 20.0f);
                prev0[y * w0 + x] = (uint8_t)(synth_luma_pattern((float)x - fg_vx_l0, (float)y) * 180.0f + 20.0f);
            }
        }
    }
    for (NSUInteger i = 0; i < w1 * h1; i++) {
        m1_cpu[2 * i + 0] = (__fp16)fg_vx_l1;
        m1_cpu[2 * i + 1] = (__fp16)0.0f;
    }
    for (NSUInteger i = 0; i < iw * ih; i++) dep_cpu[i] = 0.25f;
    upload_tex(cur_l0, cur0, 1); upload_tex(prev_l0, prev0, 1); upload_tex(m1, m1_cpu, 4); upload_tex(dep, dep_cpu, 4);
    dispatch_solve_and_up(st_active);
    download_rg16f(mot, mot_out);
    download_bytes(cut_l0, cut_out, 1);
    uint32_t hud_tiles = ((const fg_me_indirect *)b_ind.contents)->instanceCount;
    double hud_v_sum = 0.0; uint64_t hud_px_n = 0, hud_cut_hi = 0;
    for (NSUInteger y = hy0 + 4; y < hy1 - 4; y++) {
        for (NSUInteger x = hx0 + 4; x < hx1 - 4; x++) {
            if (cut_out[y * w0 + x] >= 200) hud_cut_hi++;
            NSUInteger ix = (x * iw) / w0 + 1, iy = (y * ih) / h0 + 1;
            hud_v_sum += hypot((double)mot_out[2 * (iy * iw + ix)], (double)mot_out[2 * (iy * iw + ix) + 1]);
            hud_px_n++;
        }
    }
    double hud_mean_v = hud_v_sum / (double)hud_px_n;
    printf("Test (a3) static HUD over pan: hud_mean_|v|=%.3f px, hud_cut_hi=%llu/%llu, active_tiles=%u/%lu\n",
           hud_mean_v, (unsigned long long)hud_cut_hi, (unsigned long long)hud_px_n, hud_tiles, (unsigned long)ntiles_max);
    int ok_a3 = (hud_mean_v <= 0.25 && hud_cut_hi > 0 && hud_tiles > 0 && hud_tiles < ntiles_max / 4);

    // Case (a4): Scene cut & still frame bypass
    dispatch_solve_and_up(st_cut);
    download_rg16f(mot, mot_out);
    download_bytes(cut_l0, cut_out, 1);
    uint32_t cut_tiles = ((const fg_me_indirect *)b_ind.contents)->instanceCount;
    float cut_max_v = 0.0f; uint8_t cut_min_a = 255;
    for (NSUInteger i = 0; i < iw * ih * 2; i++) { float a = fabsf(mot_out[i]); if (a > cut_max_v) cut_max_v = a; }
    for (NSUInteger i = 0; i < w0 * h0; i++) if (cut_out[i] < cut_min_a) cut_min_a = cut_out[i];

    dispatch_solve_and_up(st_still);
    download_rg16f(mot, mot_out);
    download_bytes(cut_l0, cut_out, 1);
    uint32_t still_tiles = ((const fg_me_indirect *)b_ind.contents)->instanceCount;
    float still_max_v = 0.0f; uint8_t still_min_a = 255;
    for (NSUInteger i = 0; i < iw * ih * 2; i++) { float a = fabsf(mot_out[i]); if (a > still_max_v) still_max_v = a; }
    for (NSUInteger i = 0; i < w0 * h0; i++) if (cut_out[i] < still_min_a) still_min_a = cut_out[i];
    printf("Test (a4) cut/still bypass: cut(max_v=%.4f min_a=%u tiles=%u/%lu) still(max_v=%.4f min_a=%u tiles=%u/%lu)\n",
           cut_max_v, cut_min_a, cut_tiles, (unsigned long)ntiles_max, still_max_v, still_min_a, still_tiles, (unsigned long)ntiles_max);
    int ok_a4 = (cut_max_v == 0.0f && cut_min_a == 255 && cut_tiles == ntiles_max &&
                 still_max_v == 0.0f && still_min_a == 255 && still_tiles == ntiles_max);

    free(cur0); free(prev0); free(m1_cpu); free(dep_cpu); free(mot_out); free(cut_out);
    return ok_a1 && ok_a2 && ok_a3 && ok_a4;
}

// -----------------------------------------------------------------------------
// Test (b): Active-tile indirect render cut-guard bit-accuracy (linear & sRGB, no ShaderWrite)
// -----------------------------------------------------------------------------
static int run_render_cut_guard_fmt(MTLPixelFormat pf, const char *name) {
    const NSUInteger ow = 934, oh = 538, w0 = 480, h0 = 270;
    const NSUInteger tx_n = (w0 + 7) / 8, ty_n = (h0 + 7) / 8, ntiles_max = tx_n * ty_n;
    id<MTLRenderPipelineState> rpso = fg_cut_pso_for(pf);
    if (!rpso || !g_fg_cut_at) return 0;

    int is_srgb = pf_srgb_linear(pf) != MTLPixelFormatInvalid;
    // Crucially NO MTLTextureUsageShaderWrite on g_fg_out!
    MTLTextureUsage out_use = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget | (is_srgb ? MTLTextureUsagePixelFormatView : 0);
    id<MTLTexture> col = make_priv_tex(pf, ow, oh, MTLTextureUsageShaderRead);
    id<MTLTexture> out = make_priv_tex(pf, ow, oh, out_use);
    id<MTLTexture> cut_l0 = make_priv_tex(MTLPixelFormatR8Unorm, w0, h0, MTLTextureUsageShaderRead);
    if ((out.usage & MTLTextureUsageShaderWrite) != 0) return 0;

    id<MTLBuffer> b_u     = [g_dev newBufferWithLength:256 options:MTLResourceStorageModeShared];
    id<MTLBuffer> b_ind   = [g_dev newBufferWithLength:256 options:MTLResourceStorageModeShared];
    id<MTLBuffer> b_tiles = [g_dev newBufferWithLength:((ntiles_max * 4 + 255) & ~255ul) options:MTLResourceStorageModeShared];
    *(fg_me_params *)b_u.contents = (fg_me_params){ .w0 = (uint32_t)w0, .h0 = (uint32_t)h0 };

    uint8_t *col_cpu = malloc(ow * oh * 4);
    uint8_t *init_cpu = malloc(ow * oh * 4);
    uint8_t *got_cpu = malloc(ow * oh * 4);
    uint8_t *cut_cpu = calloc(w0 * h0, 1);
    for (NSUInteger y = 0; y < oh; y++) {
        for (NSUInteger x = 0; x < ow; x++) {
            size_t o = 4 * (y * ow + x);
            col_cpu[o + 0] = (uint8_t)((x * 3 + y * 5) & 255);
            col_cpu[o + 1] = (uint8_t)((x * 7 + 41) & 255);
            col_cpu[o + 2] = (uint8_t)((y * 11 + 83) & 255);
            col_cpu[o + 3] = 255;
            init_cpu[o + 0] = (uint8_t)(col_cpu[o + 0] ^ 0x5a);
            init_cpu[o + 1] = (uint8_t)(col_cpu[o + 1] ^ 0xa5);
            init_cpu[o + 2] = (uint8_t)(col_cpu[o + 2] ^ 0x3c);
            init_cpu[o + 3] = 255;
        }
    }
    upload_tex(col, col_cpu, 4);

    void (^run_render)(uint32_t) = ^(uint32_t inst_cnt) {
        *(fg_me_indirect *)b_ind.contents = (fg_me_indirect){ 6u, inst_cnt, 0u, 0u };
        T4 *cb = t4_begin();
        t4_keep(cb, rpso);
        t4_use(cb, out); t4_use(cb, col); t4_use(cb, cut_l0);
        t4_use(cb, b_u); t4_use(cb, b_ind); t4_use(cb, b_tiles);
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = out;
        rp.colorAttachments[0].loadAction = MTLLoadActionLoad;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTL4RenderCommandEncoder> re = t4_pass(cb, rp);
        [re setViewport:(MTLViewport){ 0.0, 0.0, (double)ow, (double)oh, 0.0, 1.0 }];
        [re setRenderPipelineState:rpso];
        [re setArgumentTable:g_fg_cut_at atStages:(MTLRenderStageVertex | MTLRenderStageFragment)];
        [g_fg_cut_at setAddress:b_u.gpuAddress atIndex:0];
        [g_fg_cut_at setAddress:b_tiles.gpuAddress atIndex:1];
        [g_fg_cut_at setTexture:cut_l0.gpuResourceID atIndex:0];
        [g_fg_cut_at setTexture:col.gpuResourceID atIndex:1];
        [g_fg_cut_at setSamplerState:g_fg_me_samp.gpuResourceID atIndex:0];
        [re drawPrimitives:MTLPrimitiveTypeTriangle indirectBuffer:b_ind.gpuAddress];
        t4_end(cb, re);
        t4_wait(cb);
    };

    // (b1) 0 active tiles: 0 bytes modified
    upload_tex(out, init_cpu, 4);
    upload_tex(cut_l0, cut_cpu, 1);
    run_render(0u);
    download_bytes(out, got_cpu, 4);
    uint64_t diff_zero = 0;
    for (NSUInteger i = 0; i < ow * oh * 4; i++) if (got_cpu[i] != init_cpu[i]) diff_zero++;

    // (b2) Sparse HUD tile (single active L0 tile (12, 8) -> L0 [96..103] x [64..71])
    memset(cut_cpu, 0, w0 * h0);
    for (NSUInteger y = 64; y < 72; y++)
        for (NSUInteger x = 96; x < 104; x++)
            cut_cpu[y * w0 + x] = 255;
    uint16_t *tptr = (uint16_t *)b_tiles.contents;
    tptr[0] = 12; tptr[1] = 8;
    upload_tex(out, init_cpu, 4);
    upload_tex(cut_l0, cut_cpu, 1);
    run_render(1u);
    download_bytes(out, got_cpu, 4);
    uint64_t hud_core_diff = 0, hud_core_n = 0, outside_diff = 0, outside_n = 0;
    for (NSUInteger y = 0; y < oh; y++) {
        float ly = ((float)y + 0.5f) / (float)oh * (float)h0;
        for (NSUInteger x = 0; x < ow; x++) {
            float lx = ((float)x + 0.5f) / (float)ow * (float)w0;
            size_t o = 4 * (y * ow + x);
            if (lx >= 97.0f && lx <= 103.0f && ly >= 65.0f && ly <= 71.0f) {
                hud_core_n++;
                if (memcmp(got_cpu + o, col_cpu + o, 3) != 0) hud_core_diff++;
            } else if (lx < 94.5f || lx > 105.5f || ly < 62.5f || ly > 73.5f) {
                outside_n++;
                if (memcmp(got_cpu + o, init_cpu + o, 4) != 0) outside_diff++;
            }
        }
    }

    // (b3) Full scene cut: alpha=255 everywhere, all tiles active -> 100% bit-exact RGB match with col
    memset(cut_cpu, 255, w0 * h0);
    uint32_t k = 0;
    for (NSUInteger ty = 0; ty < ty_n; ty++)
        for (NSUInteger tx = 0; tx < tx_n; tx++) { tptr[2 * k + 0] = (uint16_t)tx; tptr[2 * k + 1] = (uint16_t)ty; k++; }
    upload_tex(out, init_cpu, 4);
    upload_tex(cut_l0, cut_cpu, 1);
    run_render(k);
    download_bytes(out, got_cpu, 4);
    uint64_t cut_diff = 0;
    for (NSUInteger i = 0; i < ow * oh; i++) {
        if (memcmp(got_cpu + 4 * i, col_cpu + 4 * i, 3) != 0) cut_diff++;
    }

    printf("Test (b) render cut-guard [%s, usage=0x%lx no ShaderWrite]: zero_diff=%llu, sparse(core_diff=%llu/%llu out_diff=%llu/%llu), full_cut_diff=%llu/%lu\n",
           name, (unsigned long)out.usage, (unsigned long long)diff_zero,
           (unsigned long long)hud_core_diff, (unsigned long long)hud_core_n,
           (unsigned long long)outside_diff, (unsigned long long)outside_n,
           (unsigned long long)cut_diff, (unsigned long)(ow * oh));

    free(col_cpu); free(init_cpu); free(got_cpu); free(cut_cpu);
    return diff_zero == 0 && hud_core_n > 0 && hud_core_diff == 0 && outside_n > 0 && outside_diff == 0 && cut_diff == 0;
}

// -----------------------------------------------------------------------------
// Test (c): fg_mpp_flow_l1 static-tile early-out & 128-thread parallel SAD bit-exactness
// -----------------------------------------------------------------------------
static int test_mpp_flow_parity(id<MTLComputePipelineState> pso_ref, id<MTL4ArgumentTable> at) {
    // (c0) Multiple-of-8 grid (64x40): 100% bit-exact 0-diff self-determinism & reference parity
    uint64_t self_diff_64 = 0, ref_diff_64 = 0;
    {
        const NSUInteger w64 = 64, h64 = 40;
        id<MTLTexture> c64 = make_priv_tex(MTLPixelFormatR8Unorm, w64, h64, MTLTextureUsageShaderRead);
        id<MTLTexture> p64 = make_priv_tex(MTLPixelFormatR8Unorm, w64, h64, MTLTextureUsageShaderRead);
        id<MTLTexture> m64_in = make_priv_tex(MTLPixelFormatRG16Float, w64, h64, MTLTextureUsageShaderRead);
        id<MTLTexture> m64_a = make_priv_tex(MTLPixelFormatRG16Float, w64, h64, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
        id<MTLTexture> m64_b = make_priv_tex(MTLPixelFormatRG16Float, w64, h64, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
        id<MTLTexture> m64_r = make_priv_tex(MTLPixelFormatRG16Float, w64, h64, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
        id<MTLBuffer> bu64 = [g_dev newBufferWithLength:256 options:MTLResourceStorageModeShared];
        id<MTLBuffer> bs64 = [g_dev newBufferWithLength:sizeof(fg_me_stat) options:MTLResourceStorageModeShared];
        *(fg_me_params *)bu64.contents = (fg_me_params){ .w0 = (uint32_t)(w64 * 2), .h0 = (uint32_t)(h64 * 2), .w1 = (uint32_t)w64, .h1 = (uint32_t)h64 };
        *(fg_me_stat *)bs64.contents = (fg_me_stat){ .sum_sad = 4096, .hi_cnt = 10, .total_cnt = 2000, .cut = 0, .nz_cnt = 1500 };
        uint8_t *cc = malloc(w64 * h64), *pc = malloc(w64 * h64);
        __fp16 *mc = malloc(w64 * h64 * 4);
        uint16_t *ba = malloc(w64 * h64 * 4), *bb = malloc(w64 * h64 * 4), *br = malloc(w64 * h64 * 4);
        for (NSUInteger y = 0; y < h64; y++) {
            for (NSUInteger x = 0; x < w64; x++) {
                float fx = (float)x, fy = (float)y;
                float tc = 0.50f + 0.25f * sinf(fx * 0.19f + fy * 0.11f) + 0.15f * cosf(fx * 0.31f - fy * 0.23f);
                float tp = 0.50f + 0.25f * sinf((fx - 1.45f) * 0.19f + (fy + 0.85f) * 0.11f) + 0.15f * cosf((fx - 1.45f) * 0.31f - (fy + 0.85f) * 0.23f);
                cc[y * w64 + x] = (uint8_t)(fminf(fmaxf(tc, 0.0f), 1.0f) * 255.0f);
                pc[y * w64 + x] = (uint8_t)(fminf(fmaxf(tp, 0.0f), 1.0f) * 255.0f);
                mc[2 * (y * w64 + x) + 0] = (__fp16)1.0f;
                mc[2 * (y * w64 + x) + 1] = (__fp16)(-0.4f);
            }
        }
        upload_tex(c64, cc, 1); upload_tex(p64, pc, 1); upload_tex(m64_in, mc, 4);
        void (^run64)(id<MTLComputePipelineState>, id<MTLTexture>) = ^(id<MTLComputePipelineState> pso, id<MTLTexture> dst) {
            T4 *cb = t4_begin();
            t4_keep(cb, pso);
            t4_use(cb, c64); t4_use(cb, p64); t4_use(cb, m64_in); t4_use(cb, dst);
            t4_use(cb, g_fg_mpp_wbuf); t4_use(cb, bu64); t4_use(cb, bs64);
            id<MTL4ComputeCommandEncoder> ce = t4_compute(cb);
            [ce setArgumentTable:at];
            [at setTexture:c64.gpuResourceID atIndex:0];
            [at setTexture:p64.gpuResourceID atIndex:1];
            [at setTexture:m64_in.gpuResourceID atIndex:2];
            [at setTexture:dst.gpuResourceID atIndex:3];
            [at setSamplerState:g_fg_me_samp.gpuResourceID atIndex:0];
            [at setAddress:g_fg_mpp_wbuf.gpuAddress atIndex:0];
            [at setAddress:bu64.gpuAddress atIndex:1];
            [at setAddress:bs64.gpuAddress atIndex:2];
            [ce setComputePipelineState:pso];
            [ce dispatchThreadgroups:MTLSizeMake(w64 / 8, h64 / 8, 1) threadsPerThreadgroup:MTLSizeMake(32, 4, 1)];
            t4_end(cb, ce);
            t4_wait(cb);
        };
        run64(g_fg_me_pso_mpp_flow, m64_a);
        run64(g_fg_me_pso_mpp_flow, m64_b);
        run64(pso_ref, m64_r);
        download_bytes(m64_a, ba, 4); download_bytes(m64_b, bb, 4); download_bytes(m64_r, br, 4);
        for (NSUInteger i = 0; i < w64 * h64; i++) {
            if (ba[2 * i] != bb[2 * i] || ba[2 * i + 1] != bb[2 * i + 1]) self_diff_64++;
            if (ba[2 * i] != br[2 * i] || ba[2 * i + 1] != br[2 * i + 1]) ref_diff_64++;
        }
        free(cc); free(pc); free(mc); free(ba); free(bb); free(br);
    }

    const NSUInteger w1 = 240, h1 = 135;   // non-multiple-of-8 height exercises OOB threads
    id<MTLTexture> cur_l1 = make_priv_tex(MTLPixelFormatR8Unorm, w1, h1, MTLTextureUsageShaderRead);
    id<MTLTexture> prev_l1 = make_priv_tex(MTLPixelFormatR8Unorm, w1, h1, MTLTextureUsageShaderRead);
    id<MTLTexture> m1_in = make_priv_tex(MTLPixelFormatRG16Float, w1, h1, MTLTextureUsageShaderRead);
    id<MTLTexture> m1_new = make_priv_tex(MTLPixelFormatRG16Float, w1, h1, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
    id<MTLTexture> m1_new2 = make_priv_tex(MTLPixelFormatRG16Float, w1, h1, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
    id<MTLTexture> m1_ref = make_priv_tex(MTLPixelFormatRG16Float, w1, h1, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
    id<MTLBuffer> b_u = [g_dev newBufferWithLength:256 options:MTLResourceStorageModeShared];
    id<MTLBuffer> b_stat = [g_dev newBufferWithLength:sizeof(fg_me_stat) options:MTLResourceStorageModeShared];
    *(fg_me_params *)b_u.contents = (fg_me_params){ .w0 = (uint32_t)(w1 * 2), .h0 = (uint32_t)(h1 * 2), .w1 = (uint32_t)w1, .h1 = (uint32_t)h1 };
    *(fg_me_stat *)b_stat.contents = (fg_me_stat){ .sum_sad = 4096, .hi_cnt = 10, .total_cnt = 2000, .cut = 0, .nz_cnt = 1500 };

    uint8_t *cur_cpu = malloc(w1 * h1);
    uint8_t *prev_cpu = malloc(w1 * h1);
    __fp16 *m1_cpu = malloc(w1 * h1 * 4);
    uint16_t *bits_new = malloc(w1 * h1 * 4);
    uint16_t *bits_new2 = malloc(w1 * h1 * 4);
    uint16_t *bits_ref = malloc(w1 * h1 * 4);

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
        [at setSamplerState:g_fg_me_samp.gpuResourceID atIndex:0];
        [at setAddress:g_fg_mpp_wbuf.gpuAddress atIndex:0];
        [at setAddress:b_u.gpuAddress atIndex:1];
        [at setAddress:b_stat.gpuAddress atIndex:2];
        [ce setComputePipelineState:pso];
        [ce dispatchThreadgroups:MTLSizeMake((w1 + 7) / 8, (h1 + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(32, 4, 1)];
        t4_end(cb, ce);
        t4_wait(cb);
    };

    // (c1) Dense dynamic scene: 2-run self-determinism (0 bit-diff) + Wave 39 MPPTensorOpsConvolution2d FP16 parity
    for (NSUInteger y = 0; y < h1; y++) {
        for (NSUInteger x = 0; x < w1; x++) {
            float fx = (float)x, fy = (float)y;
            float tc = 0.50f + 0.25f * sinf(fx * 0.19f + fy * 0.11f) + 0.15f * cosf(fx * 0.31f - fy * 0.23f);
            float tp = 0.50f + 0.25f * sinf((fx - 1.45f) * 0.19f + (fy + 0.85f) * 0.11f) + 0.15f * cosf((fx - 1.45f) * 0.31f - (fy + 0.85f) * 0.23f);
            cur_cpu[y * w1 + x]  = (uint8_t)(fminf(fmaxf(tc, 0.0f), 1.0f) * 255.0f);
            prev_cpu[y * w1 + x] = (uint8_t)(fminf(fmaxf(tp, 0.0f), 1.0f) * 255.0f);
            m1_cpu[2 * (y * w1 + x) + 0] = (__fp16)1.0f;
            m1_cpu[2 * (y * w1 + x) + 1] = (__fp16)(-0.4f);
        }
    }
    upload_tex(cur_l1, cur_cpu, 1); upload_tex(prev_l1, prev_cpu, 1); upload_tex(m1_in, m1_cpu, 4);
    run_one(g_fg_me_pso_mpp_flow, m1_new);
    run_one(g_fg_me_pso_mpp_flow, m1_new2);
    run_one(pso_ref, m1_ref);
    download_bytes(m1_new, bits_new, 4);
    download_bytes(m1_new2, bits_new2, 4);
    download_bytes(m1_ref, bits_ref, 4);
    uint64_t self_diff_bits = 0, dyn_exact = 0, dyn_close = 0, refined_px = 0;
    double dyn_sum_diff = 0.0;
    for (NSUInteger i = 0; i < w1 * h1; i++) {
        if (bits_new[2 * i] != bits_new2[2 * i] || bits_new[2 * i + 1] != bits_new2[2 * i + 1]) self_diff_bits++;
        __fp16 hx, hy, rx, ry;
        memcpy(&hx, &bits_new[2 * i], 2); memcpy(&hy, &bits_new[2 * i + 1], 2);
        memcpy(&rx, &bits_ref[2 * i], 2); memcpy(&ry, &bits_ref[2 * i + 1], 2);
        float dx = fabsf((float)hx - (float)rx), dy = fabsf((float)hy - (float)ry);
        dyn_sum_diff += (double)dx + (double)dy;
        if (dx == 0.0f && dy == 0.0f) dyn_exact++;
        if (dx <= 2e-3f && dy <= 2e-3f) dyn_close++;
        if (fabsf((float)hx - (float)m1_cpu[2 * i]) > 0.01f || fabsf((float)hy - (float)m1_cpu[2 * i + 1]) > 0.01f) refined_px++;
    }
    double dyn_mean = dyn_sum_diff / (double)(w1 * h1 * 2);
    double dyn_exact_pct = 100.0 * (double)dyn_exact / (double)(w1 * h1);
    double dyn_close_pct = 100.0 * (double)dyn_close / (double)(w1 * h1);

    // (c2) Mixed frame: left half (x < 120, aligned on 8x8 tile boundary) completely static-HUD (|cl-pl| < 0.008 & |bm| < 0.15),
    //      right half (x >= 120) dynamic moving scene.
    for (NSUInteger y = 0; y < h1; y++) {
        for (NSUInteger x = 0; x < w1; x++) {
            if (x < 120) {
                uint8_t v = (uint8_t)(((x * 9 + y * 5) & 127) + 64);
                cur_cpu[y * w1 + x] = prev_cpu[y * w1 + x] = v;
                m1_cpu[2 * (y * w1 + x) + 0] = (__fp16)0.05f;
                m1_cpu[2 * (y * w1 + x) + 1] = (__fp16)(-0.05f);
            }
        }
    }
    upload_tex(cur_l1, cur_cpu, 1); upload_tex(prev_l1, prev_cpu, 1); upload_tex(m1_in, m1_cpu, 4);
    run_one(g_fg_me_pso_mpp_flow, m1_new);
    run_one(pso_ref, m1_ref);
    download_bytes(m1_new, bits_new, 4);
    download_bytes(m1_ref, bits_ref, 4);
    uint64_t static_mismatch = 0, right_close = 0, right_tot = 0;
    double right_sum_diff = 0.0;
    for (NSUInteger y = 0; y < h1; y++) {
        for (NSUInteger x = 0; x < w1; x++) {
            size_t i = y * w1 + x;
            uint16_t in0, in1;
            memcpy(&in0, &m1_cpu[2 * i + 0], 2);
            memcpy(&in1, &m1_cpu[2 * i + 1], 2);
            if (x < 120) {
                if (bits_new[2 * i] != in0 || bits_new[2 * i + 1] != in1) static_mismatch++;
            } else {
                __fp16 hx, hy, rx, ry;
                memcpy(&hx, &bits_new[2 * i], 2); memcpy(&hy, &bits_new[2 * i + 1], 2);
                memcpy(&rx, &bits_ref[2 * i], 2); memcpy(&ry, &bits_ref[2 * i + 1], 2);
                float dx = fabsf((float)hx - (float)rx), dy = fabsf((float)hy - (float)ry);
                right_sum_diff += (double)dx + (double)dy;
                if (dx <= 2e-3f && dy <= 2e-3f) right_close++;
                right_tot++;
            }
        }
    }
    double right_mean = right_sum_diff / (double)(right_tot * 2);
    double right_close_pct = 100.0 * (double)right_close / (double)right_tot;

    printf("Test (c) fg_mpp_flow_l1: 64x40(self_diff=%llu ref_diff=%llu), %lux%lu(self_diff=%llu dyn[mean=%.6f close=%.2f%% exact=%.2f%% refined=%llu], mixed static_early_out_diff=%llu, right[mean=%.6f close=%.2f%%])\n",
           (unsigned long long)self_diff_64, (unsigned long long)ref_diff_64,
           (unsigned long)w1, (unsigned long)h1, (unsigned long long)self_diff_bits,
           dyn_mean, dyn_close_pct, dyn_exact_pct, (unsigned long long)refined_px,
           (unsigned long long)static_mismatch, right_mean, right_close_pct);
    free(cur_cpu); free(prev_cpu); free(m1_cpu); free(bits_new); free(bits_new2); free(bits_ref);
    return self_diff_64 == 0 && ref_diff_64 == 0
        && dyn_mean <= 2e-3 && dyn_close_pct >= 98.5 && dyn_exact_pct >= 98.5 && refined_px > 0
        && static_mismatch == 0 && right_mean <= 2e-3 && right_close_pct >= 98.5;
}

// -----------------------------------------------------------------------------
// Test (d): Probe MTL4FXFrameInterpolator with L0 (480x270) vs iw x ih (1536x864) motion
// -----------------------------------------------------------------------------
static int test_metalfx_motion_probe(void) {
    id<MTL4Compiler> comp = mtl_comp4();
    BOOL has_motion_w_prop = [MTLFXFrameInterpolatorDescriptor instancesRespondToSelector:NSSelectorFromString(@"setMotionWidth:")];

    struct { NSUInteger iw, ih; const char *label; } cfgs[2] = {
        { 480, 270, "L0 (480x270)" },
        { 1536, 864, "iw x ih (1536x864)" },
    };
    int both_ok = 1;
    for (int k = 0; k < 2; k++) {
        MTLFXFrameInterpolatorDescriptor *d = [MTLFXFrameInterpolatorDescriptor new];
        d.colorTextureFormat = MTLPixelFormatRGBA8Unorm_sRGB;
        d.outputTextureFormat = MTLPixelFormatRGBA8Unorm_sRGB;
        d.depthTextureFormat = MTLPixelFormatDepth32Float;
        d.motionTextureFormat = MTLPixelFormatRG16Float;
        d.inputWidth = cfgs[k].iw;
        d.inputHeight = cfgs[k].ih;
        d.outputWidth = 1920;
        d.outputHeight = 1080;
        d.requiresPrevColorTexture = NO;
        id<MTL4FXFrameInterpolator> fi = [d newFrameInterpolatorWithDevice:g_dev compiler:comp];
        if (!fi) {
            printf("Test (d) MetalFX probe [%s -> 1920x1080]: descriptor rejected (fi == nil)\n", cfgs[k].label);
            if (k == 1) both_ok = 0;
            continue;
        }
        MTLTextureUsage out_u = fi.outputTextureUsage;
        id<MTLTexture> col = make_priv_tex(MTLPixelFormatRGBA8Unorm_sRGB, 1920, 1080, fi.colorTextureUsage | MTLTextureUsageShaderRead);
        id<MTLTexture> out = make_priv_tex(MTLPixelFormatRGBA8Unorm_sRGB, 1920, 1080, out_u | MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget | MTLTextureUsagePixelFormatView);
        id<MTLTexture> dep = make_priv_tex(MTLPixelFormatDepth32Float, cfgs[k].iw, cfgs[k].ih, fi.depthTextureUsage | MTLTextureUsageShaderRead);
        id<MTLTexture> mot = make_priv_tex(MTLPixelFormatRG16Float, cfgs[k].iw, cfgs[k].ih, fi.motionTextureUsage | MTLTextureUsageShaderRead);
        res_add(col); res_add(out); res_add(dep); res_add(mot); res_commit();

        NSUInteger iw_k = cfgs[k].iw, ih_k = cfgs[k].ih;
        id<MTL4CommandAllocator> al = [g_dev newCommandAllocator];
        id<MTL4CommandBuffer> cb = [g_dev newCommandBuffer];
        double us = run_gpu_timed_us(al, cb, ^(id<MTL4CommandBuffer> c) {
            fi.colorTexture = col; fi.prevColorTexture = nil; fi.depthTexture = dep; fi.motionTexture = mot;
            fi.outputTexture = out; fi.uiTexture = nil;
            fi.contentWidth = iw_k; fi.contentHeight = ih_k;
            fi.depthContentOffsetX = fi.depthContentOffsetY = 0;
            fi.motionContentOffsetX = fi.motionContentOffsetY = 0;
            fi.outputOffsetX = fi.outputOffsetY = 0;
            fi.motionVectorScaleX = fi.motionVectorScaleY = 1.0f;
            fi.jitterOffsetX = fi.jitterOffsetY = 0.0f;
            fi.deltaTime = 1.0f / 60.0f; fi.depthReversed = NO; fi.shouldResetHistory = YES;
            fi.nearPlane = 0.1f; fi.farPlane = 1000.0f; fi.fieldOfView = 60.0f; fi.aspectRatio = 16.0f / 9.0f;
            [fi encodeToCommandBuffer:c];
        });
        printf("Test (d) MetalFX probe [%s -> 1920x1080]: accepted (separateMotionDims=%d, fi.outputTextureUsage=0x%lx [ShaderWrite=%d], gpu=%.1f us)\n",
               cfgs[k].label, (int)has_motion_w_prop, (unsigned long)out_u,
               (out_u & MTLTextureUsageShaderWrite) != 0, us);
        res_remove(col); res_remove(out); res_remove(dep); res_remove(mot); res_commit();
    }
    return both_ok;
}

// -----------------------------------------------------------------------------
// Test (e): GPU Timestamp (GPUEndTime - GPUStartTime) Microbenchmarks
// -----------------------------------------------------------------------------
static void run_gpu_microbenchmarks(id<MTLComputePipelineState> pso_up_ref,
                                    id<MTLComputePipelineState> pso_guard_ref,
                                    id<MTLComputePipelineState> pso_mpp_ref,
                                    id<MTL4ArgumentTable> at) {
    const NSUInteger ow = 1920, oh = 1080, iw = 1536, ih = 864, w0 = 480, h0 = 270, w1 = 240, h1 = 135;
    const NSUInteger ntiles_max = ((w0 + 7) / 8) * ((h0 + 7) / 8);

    id<MTLTexture> col_lin  = make_priv_tex(MTLPixelFormatRGBA8Unorm, ow, oh, MTLTextureUsageShaderRead);
    id<MTLTexture> out_base = make_priv_tex(MTLPixelFormatRGBA8Unorm, ow, oh, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
    id<MTLTexture> out_w42  = make_priv_tex(MTLPixelFormatRGBA8Unorm, ow, oh, MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget);
    id<MTLTexture> cur_l0   = make_priv_tex(MTLPixelFormatR8Unorm, w0, h0, MTLTextureUsageShaderRead);
    id<MTLTexture> prev_l0  = make_priv_tex(MTLPixelFormatR8Unorm, w0, h0, MTLTextureUsageShaderRead);
    id<MTLTexture> cur_l1   = make_priv_tex(MTLPixelFormatR8Unorm, w1, h1, MTLTextureUsageShaderRead);
    id<MTLTexture> prev_l1  = make_priv_tex(MTLPixelFormatR8Unorm, w1, h1, MTLTextureUsageShaderRead);
    id<MTLTexture> m1       = make_priv_tex(MTLPixelFormatRG16Float, w1, h1, MTLTextureUsageShaderRead);
    id<MTLTexture> m1_out   = make_priv_tex(MTLPixelFormatRG16Float, w1, h1, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
    id<MTLTexture> m0       = make_priv_tex(MTLPixelFormatRG16Float, w0, h0, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
    id<MTLTexture> cut_l0   = make_priv_tex(MTLPixelFormatR8Unorm, w0, h0, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
    id<MTLTexture> dep      = make_priv_tex(MTLPixelFormatDepth32Float, iw, ih, MTLTextureUsageShaderRead);
    id<MTLTexture> mot      = make_priv_tex(MTLPixelFormatRG16Float, iw, ih, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);

    id<MTLBuffer> b_u     = [g_dev newBufferWithLength:256 options:MTLResourceStorageModeShared];
    id<MTLBuffer> b_stat  = [g_dev newBufferWithLength:sizeof(fg_me_stat) options:MTLResourceStorageModeShared];
    id<MTLBuffer> b_ind   = [g_dev newBufferWithLength:256 options:MTLResourceStorageModeShared];
    id<MTLBuffer> b_tiles = [g_dev newBufferWithLength:((ntiles_max * 4 + 255) & ~255ul) options:MTLResourceStorageModePrivate];

    *(fg_me_params *)b_u.contents = (fg_me_params){
        .w0 = (uint32_t)w0, .h0 = (uint32_t)h0, .iw = (uint32_t)iw, .ih = (uint32_t)ih,
        .cw = (uint32_t)iw, .ch = (uint32_t)ih, .dox = 0, .doy = 0,
        .dep_w = (uint32_t)iw, .dep_h = (uint32_t)ih, .w1 = (uint32_t)w1, .h1 = (uint32_t)h1,
    };
    *(fg_me_stat *)b_stat.contents = (fg_me_stat){ .sum_sad = 4096, .hi_cnt = 10, .total_cnt = 2000, .cut = 0, .nz_cnt = 1500 };

    // Realistic 1080p game scene: panning textured background + small static HUD corner (3% tiles active) + depth edges
    uint8_t *cur0 = malloc(w0 * h0), *prev0 = malloc(w0 * h0);
    uint8_t *cur1 = malloc(w1 * h1), *prev1 = malloc(w1 * h1);
    __fp16 *m1_cpu = malloc(w1 * h1 * 4);
    float *dep_cpu = malloc(iw * ih * 4);
    for (NSUInteger y = 0; y < h0; y++) {
        for (NSUInteger x = 0; x < w0; x++) {
            int hud = (x >= 16 && x < 48 && y >= 16 && y < 36);
            int hud_core = (x >= 20 && x < 44 && y >= 20 && y < 32);
            if (hud_core) { cur0[y * w0 + x] = prev0[y * w0 + x] = 248; }
            else if (hud) { cur0[y * w0 + x] = prev0[y * w0 + x] = 12; }
            else {
                cur0[y * w0 + x]  = (uint8_t)(synth_luma_pattern((float)x, (float)y) * 200.0f + 20.0f);
                prev0[y * w0 + x] = (uint8_t)(synth_luma_pattern((float)x - 4.0f, (float)y + 2.0f) * 200.0f + 20.0f);
            }
        }
    }
    for (NSUInteger y = 0; y < h1; y++) {
        for (NSUInteger x = 0; x < w1; x++) {
            int static_half = (y < h1 / 2);
            if (static_half) {
                cur1[y * w1 + x] = prev1[y * w1 + x] = 128;
                m1_cpu[2 * (y * w1 + x) + 0] = (__fp16)0.0f;
                m1_cpu[2 * (y * w1 + x) + 1] = (__fp16)0.0f;
            } else {
                cur1[y * w1 + x]  = cur0[(y * 2) * w0 + (x * 2)];
                prev1[y * w1 + x] = prev0[(y * 2) * w0 + (x * 2)];
                m1_cpu[2 * (y * w1 + x) + 0] = (__fp16)2.0f;
                m1_cpu[2 * (y * w1 + x) + 1] = (__fp16)(-1.0f);
            }
        }
    }
    for (NSUInteger y = 0; y < ih; y++)
        for (NSUInteger x = 0; x < iw; x++)
            dep_cpu[y * iw + x] = (x > iw / 3 && x < (2 * iw) / 3 && y > ih / 4 && y < (3 * ih) / 4) ? 0.75f : 0.25f;

    upload_tex(cur_l0, cur0, 1); upload_tex(prev_l0, prev0, 1);
    upload_tex(cur_l1, cur1, 1); upload_tex(prev_l1, prev1, 1);
    upload_tex(m1, m1_cpu, 4); upload_tex(dep, dep_cpu, 4);

    id<MTLRenderPipelineState> rpso = fg_cut_pso_for(MTLPixelFormatRGBA8Unorm);
    MTL4RenderPassDescriptor *rp = [MTL4RenderPassDescriptor new];
    rp.colorAttachments[0].texture = out_w42;
    rp.colorAttachments[0].loadAction = MTLLoadActionLoad;
    rp.colorAttachments[0].storeAction = MTLStoreActionStore;

    NSArray *res_list = @[ col_lin, out_base, out_w42, cur_l0, prev_l0, cur_l1, prev_l1, m1, m1_out, m0, cut_l0, dep, mot, b_u, b_stat, b_ind, b_tiles ];
    for (id r in res_list) res_add(r);
    res_commit();

    id<MTL4CommandAllocator> al = [g_dev newCommandAllocator];
    id<MTL4CommandBuffer> cb = [g_dev newCommandBuffer];
    enum { WARM = 8, ITERS = 25 };
    double t_base[ITERS], t_w42[ITERS], t_mpp_base[ITERS], t_mpp_w42[ITERS];

    void (^enc_base_up_guard)(id<MTL4CommandBuffer>) = ^(id<MTL4CommandBuffer> c) {
        id<MTL4ComputeCommandEncoder> ce = [c computeCommandEncoder];
        [ce setArgumentTable:at];
        [at setTexture:cur_l0.gpuResourceID atIndex:0];
        [at setTexture:prev_l0.gpuResourceID atIndex:1];
        [at setTexture:m1.gpuResourceID atIndex:2];
        [at setTexture:dep.gpuResourceID atIndex:3];
        [at setTexture:mot.gpuResourceID atIndex:4];
        [at setAddress:b_u.gpuAddress atIndex:0];
        [at setAddress:b_stat.gpuAddress atIndex:1];
        fg_me_dispatch_2d(ce, pso_up_ref, iw, ih);
        [ce barrierAfterEncoderStages:MTLStageDispatch beforeEncoderStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice];
        [at setTexture:col_lin.gpuResourceID atIndex:0];
        [at setTexture:out_base.gpuResourceID atIndex:1];
        [at setTexture:cur_l0.gpuResourceID atIndex:2];
        [at setTexture:prev_l0.gpuResourceID atIndex:3];
        [at setTexture:m1.gpuResourceID atIndex:4];
        [at setAddress:b_stat.gpuAddress atIndex:0];
        fg_me_dispatch_2d(ce, pso_guard_ref, ow, oh);
        [ce endEncoding];
    };

    void (^enc_w42_up_guard)(id<MTL4CommandBuffer>) = ^(id<MTL4CommandBuffer> c) {
        *(fg_me_indirect *)b_ind.contents = (fg_me_indirect){ 6u, 0u, 0u, 0u };
        id<MTL4ComputeCommandEncoder> ce = [c computeCommandEncoder];
        [ce setArgumentTable:at];
        [at setTexture:cur_l0.gpuResourceID atIndex:0];
        [at setTexture:prev_l0.gpuResourceID atIndex:1];
        [at setTexture:m1.gpuResourceID atIndex:2];
        [at setTexture:m0.gpuResourceID atIndex:3];
        [at setTexture:cut_l0.gpuResourceID atIndex:4];
        [at setTexture:dep.gpuResourceID atIndex:5];
        [at setSamplerState:g_fg_me_samp_rid atIndex:0];
        [at setAddress:b_u.gpuAddress atIndex:0];
        [at setAddress:b_stat.gpuAddress atIndex:1];
        [at setAddress:b_ind.gpuAddress atIndex:2];
        [at setAddress:b_tiles.gpuAddress atIndex:3];
        [ce setComputePipelineState:g_fg_me_pso_solve];
        [ce dispatchThreadgroups:MTLSizeMake((w0 + 7) / 8, (h0 + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
        [ce barrierAfterEncoderStages:MTLStageDispatch beforeEncoderStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice];
        [at setTexture:m0.gpuResourceID atIndex:0];
        [at setTexture:dep.gpuResourceID atIndex:1];
        [at setTexture:mot.gpuResourceID atIndex:2];
        [at setAddress:b_u.gpuAddress atIndex:0];
        [at setAddress:b_stat.gpuAddress atIndex:1];
        fg_me_dispatch_2d(ce, g_fg_me_pso_up_m0, iw, ih);
        [ce barrierAfterStages:MTLStageDispatch beforeQueueStages:(MTLStageVertex | MTLStageFragment) visibilityOptions:MTL4VisibilityOptionDevice];
        [ce endEncoding];

        id<MTL4RenderCommandEncoder> re = [c renderCommandEncoderWithDescriptor:rp];
        [re barrierAfterQueueStages:MTLStageDispatch beforeStages:(MTLStageVertex | MTLStageFragment) visibilityOptions:MTL4VisibilityOptionDevice];
        [re setViewport:(MTLViewport){ 0.0, 0.0, (double)ow, (double)oh, 0.0, 1.0 }];
        [re setRenderPipelineState:rpso];
        [re setArgumentTable:g_fg_cut_at atStages:(MTLRenderStageVertex | MTLRenderStageFragment)];
        [g_fg_cut_at setAddress:b_u.gpuAddress atIndex:0];
        [g_fg_cut_at setAddress:b_tiles.gpuAddress atIndex:1];
        [g_fg_cut_at setTexture:cut_l0.gpuResourceID atIndex:0];
        [g_fg_cut_at setTexture:col_lin.gpuResourceID atIndex:1];
        [g_fg_cut_at setSamplerState:g_fg_me_samp.gpuResourceID atIndex:0];
        [re drawPrimitives:MTLPrimitiveTypeTriangle indirectBuffer:b_ind.gpuAddress];
        [re endEncoding];
    };

    void (^enc_mpp)(id<MTL4CommandBuffer>, id<MTLComputePipelineState>) = ^(id<MTL4CommandBuffer> c, id<MTLComputePipelineState> pso) {
        id<MTL4ComputeCommandEncoder> ce = [c computeCommandEncoder];
        [ce setArgumentTable:at];
        [at setTexture:cur_l1.gpuResourceID atIndex:0];
        [at setTexture:prev_l1.gpuResourceID atIndex:1];
        [at setTexture:m1.gpuResourceID atIndex:2];
        [at setTexture:m1_out.gpuResourceID atIndex:3];
        [at setSamplerState:g_fg_me_samp.gpuResourceID atIndex:0];
        [at setAddress:g_fg_mpp_wbuf.gpuAddress atIndex:0];
        [at setAddress:b_u.gpuAddress atIndex:1];
        [at setAddress:b_stat.gpuAddress atIndex:2];
        [ce setComputePipelineState:pso];
        [ce dispatchThreadgroups:MTLSizeMake((w1 + 7) / 8, (h1 + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(32, 4, 1)];
        [ce endEncoding];
    };

    for (int i = 0; i < WARM; i++) {
        (void)run_gpu_timed_us(al, cb, enc_base_up_guard);
        (void)run_gpu_timed_us(al, cb, enc_w42_up_guard);
        (void)run_gpu_timed_us(al, cb, ^(id<MTL4CommandBuffer> c) { enc_mpp(c, pso_mpp_ref); });
        (void)run_gpu_timed_us(al, cb, ^(id<MTL4CommandBuffer> c) { enc_mpp(c, g_fg_me_pso_mpp_flow); });
    }
    for (int i = 0; i < ITERS; i++) {
        t_base[i]     = run_gpu_timed_us(al, cb, enc_base_up_guard);
        t_w42[i]      = run_gpu_timed_us(al, cb, enc_w42_up_guard);
        t_mpp_base[i] = run_gpu_timed_us(al, cb, ^(id<MTL4CommandBuffer> c) { enc_mpp(c, pso_mpp_ref); });
        t_mpp_w42[i]  = run_gpu_timed_us(al, cb, ^(id<MTL4CommandBuffer> c) { enc_mpp(c, g_fg_me_pso_mpp_flow); });
    }
    uint32_t bench_tiles = ((const fg_me_indirect *)b_ind.contents)->instanceCount;
    double med_base = median_dbl(t_base, ITERS), med_w42 = median_dbl(t_w42, ITERS);
    double med_mpp_base = median_dbl(t_mpp_base, ITERS), med_mpp_w42 = median_dbl(t_mpp_w42, ITERS);
    printf("Bench (e1) upsample+cut_guard (1536x864/1080p, active_tiles=%u/%lu): baseline=%.1f us vs W42-1=%.1f us (%.2fx)\n",
           bench_tiles, (unsigned long)ntiles_max, med_base, med_w42, med_w42 > 0.0 ? med_base / med_w42 : 0.0);
    printf("Bench (e2) fg_mpp_flow_l1 (240x135, 50%% static): baseline=%.1f us vs W42-1=%.1f us (%.2fx)\n",
           med_mpp_base, med_mpp_w42, med_mpp_w42 > 0.0 ? med_mpp_base / med_mpp_w42 : 0.0);

    for (id r in res_list) res_remove(r);
    res_commit();
    free(cur0); free(prev0); free(cur1); free(prev1); free(m1_cpu); free(dep_cpu);
}

// -----------------------------------------------------------------------------
// Test (f): Live 120 Hz ProMotion E2E helpers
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
    FakeLinkUpdateW42 *u = [FakeLinkUpdateW42 new];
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

static void draw_e2e_scene(float sq_x, float sq_y, int cut_mode, id<MTLTexture> win, id<MTLTexture> dep) {
    static uint8_t *wbuf; static float *dbuf;
    if (!wbuf) { wbuf = malloc((size_t)OW * OH * 4); dbuf = malloc((size_t)OW * OH * 4); }
    for (int j = 0; j < OH; j++) {
        for (int i = 0; i < OW; i++) {
            uint8_t *q = wbuf + 4 * (j * OW + i);
            if (cut_mode) {
                q[0] = 20; q[1] = 225; q[2] = 225; q[3] = 255;
                dbuf[j * OW + i] = 0.25f;
            } else {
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
    }
    upload_tex(win, wbuf, 4);
    upload_tex(dep, dbuf, 4);
}

static void measure_drawable(id<MTLTexture> t, double *cx, double *cy, double *nred, double *mg) {
    uint8_t *p = malloc(t.width * t.height * 4);
    download_bytes(t, p, 4);
    double sx = 0, sy = 0, c = 0, sg = 0;
    for (NSUInteger j = 0; j < t.height; j++) {
        for (NSUInteger i = 0; i < t.width; i++) {
            const uint8_t *q = p + 4 * (j * t.width + i);
            sg += q[1];
            if (q[2] > 120 && q[1] < 80) { sx += i; sy += j; c++; }
        }
    }
    free(p);
    if (nred) *nred = c;
    if (cx) *cx = c ? sx / c + 0.5 : -1.0;
    if (cy) *cy = c ? sy / c + 0.5 : -1.0;
    if (mg) *mg = sg / (double)(t.width * t.height);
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
        printf("t_w42_framegen_120hz: no Metal 4 MetalFX frame interpolator on %s; skipped\n", g_dev.name.UTF8String);
        return 0;
    }

    // Test 0: Init & render PSO cache for all 6 pixel formats
    int me_ok = fg_me_init();
    int mpp_ok = fg_mpp_init();
    static const MTLPixelFormat k_pfs[6] = {
        MTLPixelFormatRGBA8Unorm, MTLPixelFormatBGRA8Unorm,
        MTLPixelFormatRGBA8Unorm_sRGB, MTLPixelFormatBGRA8Unorm_sRGB,
        MTLPixelFormatRGBA16Float, MTLPixelFormatRGB10A2Unorm,
    };
    int rpsos_ok = 1;
    for (int i = 0; i < 6; i++) {
        id<MTLRenderPipelineState> p1 = fg_cut_pso_for(k_pfs[i]);
        id<MTLRenderPipelineState> p2 = fg_cut_pso_for(k_pfs[i]);
        if (!p1 || p1 != p2) rpsos_ok = 0;
    }
    CHECK(me_ok && mpp_ok && g_fg_me_pso_solve != nil && g_fg_me_pso_up_m0 != nil && g_fg_me_pso_up != nil && g_fg_cut_at != nil && rpsos_ok,
          "Test 0: fg_me_solve_l0, 4-tap fg_me_upsample_m0, legacy fg_me_upsample_mot, fg_mpp_flow_l1, and 6-format fg_cut_guard render PSO cache initialized");

    NSError *err = nil;
    id<MTL4Compiler> comp = mtl_comp4();
    id<MTLLibrary> ref_lib = compile_msl_offline(k_w42_ref_msl, "ref");
    if (!ref_lib) ref_lib = t4_lib([NSString stringWithUTF8String:k_w42_ref_msl], nil, &err);
    id<MTLComputePipelineState> pso_up_ref    = (ref_lib && comp) ? host_msl_cps_simd(comp, ref_lib, @"fg_me_upsample_mot_ref", nil, &err) : nil;
    id<MTLComputePipelineState> pso_guard_ref = (ref_lib && comp) ? host_msl_cps_simd(comp, ref_lib, @"fg_me_cut_guard_ref", nil, &err) : nil;
    id<MTLComputePipelineState> pso_mpp_ref   = (ref_lib && comp) ? host_msl_cps_simd(comp, ref_lib, @"fg_mpp_flow_l1_ref", nil, &err) : nil;
    MTL4ArgumentTableDescriptor *ad = [MTL4ArgumentTableDescriptor new];
    ad.maxTextureBindCount = 6; ad.maxSamplerStateBindCount = 1; ad.maxBufferBindCount = 4; ad.initializeBindings = YES;
    id<MTL4ArgumentTable> at = [g_dev newArgumentTableWithDescriptor:ad error:&err];
    CHECK(pso_up_ref != nil && pso_guard_ref != nil && pso_mpp_ref != nil && at != nil,
          "Test 0b: pre-W42 reference compute pipelines compiled cleanly");

    // Test (a): L0 solve + 4-tap bilateral upsample accuracy & PSNR
    if (at) {
        CHECK(test_l0_solve_and_upsample(at),
              "Test (a): fg_me_solve_l0 + 4-tap fg_me_upsample_mot accuracy, PSNR, depth edge, static HUD, cut & still");
    }

    // Test (b): Active-tile indirect render cut-guard bit-accuracy (no ShaderWrite)
    CHECK(run_render_cut_guard_fmt(MTLPixelFormatRGBA8Unorm, "RGBA8Unorm"),
          "Test (b1): active-tile render cut-guard bit-accurate on linear RGBA8Unorm (no ShaderWrite)");
    CHECK(run_render_cut_guard_fmt(MTLPixelFormatRGBA8Unorm_sRGB, "RGBA8Unorm_sRGB"),
          "Test (b2): active-tile render cut-guard bit-accurate on RGBA8Unorm_sRGB (no ShaderWrite)");
    CHECK(run_render_cut_guard_fmt(MTLPixelFormatBGRA8Unorm_sRGB, "BGRA8Unorm_sRGB"),
          "Test (b3): active-tile render cut-guard bit-accurate on BGRA8Unorm_sRGB (no ShaderWrite)");

    // Test (c): fg_mpp_flow_l1 static-tile early-out & 128-thread parallel SAD bit-exactness
    if (pso_mpp_ref && at) {
        CHECK(test_mpp_flow_parity(pso_mpp_ref, at),
              "Test (c): fg_mpp_flow_l1 static-tile early-out & 128-thread parallel SAD bit-exact vs reference");
    }

    // Test (d): MTL4FXFrameInterpolator L0 vs iw x ih motion texture probe
    CHECK(test_metalfx_motion_probe(),
          "Test (d): MTL4FXFrameInterpolator L0 vs iw x ih motion probe clean under MTL_DEBUG_LAYER=1");

    // Test (e): GPU timestamp (GPUEndTime - GPUStartTime) microbenchmarks
    if (pso_up_ref && pso_guard_ref && pso_mpp_ref && at) {
        run_gpu_microbenchmarks(pso_up_ref, pso_guard_ref, pso_mpp_ref, at);
    }

    // Test (f): Live 120 Hz ProMotion fg_present_gen_ E2E
    g_test_layer = offscreen_layer();
    mtl_present_layer(OW, OH);
    g_dm_present_link = 1; g_link_started = 1; g_link_owns_layer = 1;
    g_delegate = [NvMetalDisplayLinkDelegate new];
    g_ts = CACurrentMediaTime() + 1.0;

    __block tex_t win_srgb = make_tex(99421, OW, OH, NVN_FORMAT_RGBA8_SRGB);
    __block tex_t win_lin  = make_tex(99422, OW, OH, NVN_FORMAT_RGBA8);
    __block tex_t dep      = make_tex(99423, OW, OH, NVN_FORMAT_DEPTH32F);
    mtl_tex_init(&win_srgb); mtl_tex_init(&win_lin); mtl_tex_init(&dep);
    static const NSUInteger drs_rect[4] = {0, 0, DRS_W, DRS_H};

    test_game_fps = 60; test_screen_hz = 120;
    nvn_fstep_target_put(g_fps_page, 60.0f);
    g_link_hold_until = 0;
    link_sync();

    const double per60 = 1.0 / 60.0;
    void (^enqueue_frame)(tex_t *, float, float, int, const int *) =
        ^(tex_t *wt, float sx, float sy, int cut, const int *crop) {
        atomic_fetch_add(&g_cur_frame, 1);
        draw_e2e_scene(sx, sy, cut, tex_mtl(wt), tex_mtl(&dep));
        id<MTLTexture> dt = tex_mtl(&dep);
        fg_depth_seen(dt, 1, 0.0);
        fg_depth_pass_end(dt, 140, drs_rect);
        uint64_t copy_ev = 0;
        present_enqueue(wt, per60, crop, &copy_ev);
        if (copy_ev) snap_commit_wait(copy_ev);
    };

    float px = 160.0f, py = 140.0f;
    const float dx = 22.0f, dy = 10.0f;
    for (int k = 0; k < 2; k++) {
        enqueue_frame(&win_srgb, px, py, 0, NULL);
        (void)step_tick_hz(120.0); (void)step_tick_hz(120.0); settle();
    }
    for (int i = 0; i < 500 && interp_state() < 2; i++) usleep(10000);
    g_link_hold_until = 0;
    link_sync();

    id<CAMetalDrawable> d_gen = nil;
    for (int step = 1; step <= 6; step++) {
        px += dx; py += dy;
        enqueue_frame(&win_srgb, px, py, 0, NULL);
        d_gen = step_tick_hz(120.0); (void)step_tick_hz(120.0); settle();
    }
    double gcx = 0, gcy = 0, gnred = 0, gmg = 0;
    measure_drawable(d_gen.texture, &gcx, &gcy, &gnred, &gmg);
    double mid_x = (double)px - (double)dx / 2.0 + (double)SQ / 2.0;
    double mid_y = (double)py - (double)dy / 2.0 + (double)SQ / 2.0;
    int srgb_out_lossless = (g_fg_out != nil && g_fg_out == g_fg_out_raw &&
                             g_fg_out.pixelFormat == MTLPixelFormatRGBA8Unorm_sRGB &&
                             (g_fg_out.usage & MTLTextureUsageRenderTarget) != 0 &&
                             ((g_fg_out.usage & MTLTextureUsageShaderWrite) == (g_fg_fi_usage_tag.out_u & MTLTextureUsageShaderWrite)));
    printf("Test (f1) 120 Hz sRGB E2E: g=(%.1f,%.1f) mid=(%.1f,%.1f) red=%.0f out_usage=0x%lx fi_out_u=0x%lx\n",
           gcx, gcy, mid_x, mid_y, gnred, (unsigned long)(g_fg_out ? g_fg_out.usage : 0), (unsigned long)g_fg_fi_usage_tag.out_u);
    CHECK(srgb_out_lossless && fabs(gcx - mid_x) <= 4.0 && fabs(gcy - mid_y) <= 4.0 && gnred >= SQ * SQ * 0.6,
          "Test (f1): 120 Hz sRGB E2E allocates direct g_fg_out (no extra ShaderWrite/view) and tracks midpoint");

    // Hard scene cut through active-tile render cut-guard
    uint64_t cuts0 = atomic_load(&g_fg_me_cuts);
    enqueue_frame(&win_srgb, px, py, 1, NULL);
    d_gen = step_tick_hz(120.0); (void)step_tick_hz(120.0); settle();
    measure_drawable(d_gen.texture, &gcx, &gcy, &gnred, &gmg);
    printf("Test (f2) 120 Hz scene cut: red=%.0f mean_g=%.1f cuts=%llu->%llu\n",
           gnred, gmg, (unsigned long long)cuts0, (unsigned long long)atomic_load(&g_fg_me_cuts));
    CHECK(atomic_load(&g_fg_me_cuts) > cuts0 && gnred == 0.0 && gmg > 180.0,
          "Test (f2): active-tile render cut-guard replaces ghosted scene cut with clean F(n)");

    // Linear RGBA8Unorm swapchain: no ShaderWrite AND no PixelFormatView on g_fg_out
    px = 160.0f; py = 140.0f;
    for (int k = 0; k < 2; k++) {
        enqueue_frame(&win_lin, px, py, 0, NULL);
        (void)step_tick_hz(120.0); (void)step_tick_hz(120.0); settle();
    }
    for (int i = 0; i < 500 && interp_state() < 2; i++) usleep(10000);
    for (int step = 1; step <= 4; step++) {
        px += dx; py += dy;
        enqueue_frame(&win_lin, px, py, 0, NULL);
        (void)step_tick_hz(120.0); (void)step_tick_hz(120.0); settle();
    }
    int lin_out_lossless = (g_fg_out != nil && g_fg_out.pixelFormat == MTLPixelFormatRGBA8Unorm &&
                            (g_fg_out.usage & MTLTextureUsagePixelFormatView) == (g_fg_fi_usage_tag.out_u & MTLTextureUsagePixelFormatView) &&
                            (g_fg_out.usage & MTLTextureUsageShaderWrite) == (g_fg_fi_usage_tag.out_u & MTLTextureUsageShaderWrite));
    printf("Test (f3) linear RGBA8 E2E: out_usage=0x%lx fi_out_u=0x%lx\n",
           (unsigned long)(g_fg_out ? g_fg_out.usage : 0), (unsigned long)g_fg_fi_usage_tag.out_u);
    CHECK(lin_out_lossless,
          "Test (f3): linear RGBA8 g_fg_out omits both extra ShaderWrite and PixelFormatView for lossless compression");

    // Partial crop compatibility
    int partial_crop[4] = {16, 12, OW - 32, OH - 24};
    for (int k = 0; k < 2; k++) {
        enqueue_frame(&win_lin, px, py, 0, partial_crop);
        (void)step_tick_hz(120.0); (void)step_tick_hz(120.0); settle();
    }
    for (int i = 0; i < 500 && interp_state() < 2; i++) usleep(10000);
    for (int step = 1; step <= 3; step++) {
        px += dx; py += dy;
        enqueue_frame(&win_lin, px, py, 0, partial_crop);
        (void)step_tick_hz(120.0); (void)step_tick_hz(120.0); settle();
    }
    CHECK(g_fg_in != nil && g_fg_win == nil && !gpu_gone(),
          "Test (f4): partial crop (partial == 1) works cleanly with active-tile render cut-guard and zero g_fg_win");

    // Clean fg_trim(3) teardown releases all W42-1 resources
    settle();
    fg_trim(3, g_fence);
    int trim_clean = (g_fg_out == nil && g_fg_out_raw == nil && g_fg_in == nil && g_fg_win == nil &&
                      g_fg_me_m0 == nil && g_fg_me_cut_l0 == nil && g_fg_me_mot == nil &&
                      g_fg_me_indirect[0] == nil && g_fg_me_indirect[1] == nil && g_fg_me_indirect[2] == nil &&
                      g_fg_me_tiles[0] == nil && g_fg_me_tiles[1] == nil && g_fg_me_tiles[2] == nil &&
                      g_fg_me_tag.l0w == 0 && g_fg_me_tag.tiles_cap[0] == 0);
    CHECK(trim_clean, "Test (f5): fg_trim(3) cleanly releases g_fg_me_m0, g_fg_me_cut_l0, indirect/tile rings, and g_fg_out");

    printf("t_w42_framegen_120hz (encoding thread %s): %d checks, %d failed\n", rec_on() ? "on" : "off", checks, failed);
    return failed != 0;
}}
