// Wave 43 Track W43-4: 120 Hz FrameGen L1/L2 TG-SRAM + 2-Step Diamond Search & Early-CB Pre-Drawable Submission.
// Verified under MTL_DEBUG_LAYER=1 (DM_NVN_ENC_THREAD=0 and 1):
//   0. Init check: fg_me_init() & fg_mpp_init() succeed; offline pre-W43 5x5 reference kernels compile cleanly.
//   1. L2 (fg_me_coarse) & L1 (fg_me_refine_l1) EPE (<= 0.15 px) & warped PSNR (>= 42 dB) vs brute-force 5x5 ref:
//      - (1a) Sub-pixel translation (cold-start has_prev_m2=0 & steady-state has_prev_m2=1)
//      - (1b) Diagonal pan (exercises Step-1 +/-2 corners & Step-2 directional polish diagonals + parabolic reuse)
//      - (1c) Local moving object + occlusion + large-motion outlier (> +/-8 SRAM halo fallback)
//      - (1d) Hard scene cut & stationary frame bypass + fused 6-ch Core AI tensor pack bit-exactness
//   2. Early-CB 2-CB submission order & ring wrap-around fence safety:
//      - (2a) Queue call order proof: commit(early_cb) -> waitForDrawable(dr) [early_cb completes on GPU inside wait!] -> commit(pres_cb) -> signalDrawable(dr)
//      - (2b) 16-frame wrap-around across FG_OUT_RING=3 & FG_RING=4 (pipelined, zero GPU faults / validation warnings)
//      - (2c) Headless / dr==nil safety & fg_trim(3) clean teardown of g_fg_pres_alloc / g_fg_pres_cb
//   3. M4 Max GPU microbenchmarks (GPUEndTime - GPUStartTime) at 1080p -> 4K:
//      - fg_me_coarse (L2 120x68): baseline 5x5 vs W43-4 TG-SRAM + 2-step diamond (cold & temporal)
//      - fg_me_refine_l1 (L1 240x135): baseline 5x5 (16x16) vs W43-4 8x8 TG-SRAM + 2-step diamond
//      - Early-CB overlap latency savings (1080p -> 4K): early_cb us vs pres_cb us post-waitForDrawable critical path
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

@interface FakeLinkUpdateW43 : NSObject
@property id<CAMetalDrawable> drawable;
@property CFTimeInterval targetPresentationTimestamp;
@property CFTimeInterval targetTimestamp;
@end
@implementation FakeLinkUpdateW43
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

// Pre-W43 brute-force 5x5 reference kernels (fg_me_coarse_ref & fg_me_refine_l1_ref) for accuracy parity & GPU timing.
static const char k_w43_ref_msl[] =
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"struct FgMeParams {\n"
"  uint w0, h0, iw, ih, cw, ch, dox, doy, dep_w, dep_h, rev, has_prev_m2;\n"
"  uint ml_in_stride, ml_out_stride, w1, h1;\n"
"};\n"
"struct FgMeStatMut {\n"
"  atomic_uint sum_sad; atomic_uint hi_cnt; atomic_uint total_cnt; uint cut; atomic_uint nz_cnt; uint pad0, pad1, pad2;\n"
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
"template <access A>\n"
"static inline float fg_sad3x3_cached(half3 r0, half3 r1, half3 r2,\n"
"                                     texture2d<half, A> prev, int2 p, int w, int h) {\n"
"  half3 p0, p1, p2;\n"
"  fg_load3x3(prev, p, w, h, p0, p1, p2);\n"
"  half3 d = abs(r0 - p0) + abs(r1 - p1) + abs(r2 - p2);\n"
"  return float(d.x + d.y + d.z) * (1.0f / 9.0f);\n"
"}\n"
"kernel void fg_me_coarse_ref(\n"
"    texture2d<half, access::read> cur_l2 [[texture(0)]],\n"
"    texture2d<half, access::read> prev_l2 [[texture(1)]],\n"
"    texture2d<half, access::write> m2 [[texture(2)]],\n"
"    texture2d<half, access::read> prev_m2 [[texture(3)]],\n"
"    device FgMeStatMut *stat [[buffer(0)]],\n"
"    constant FgMeParams &p [[buffer(1)]],\n"
"    uint2 gid [[thread_position_in_grid]],\n"
"    uint2 tg [[threadgroup_position_in_grid]],\n"
"    uint2 tid [[thread_position_in_threadgroup]],\n"
"    uint li [[thread_index_in_threadgroup]],\n"
"    uint si [[simdgroup_index_in_threadgroup]],\n"
"    uint sl [[thread_index_in_simdgroup]],\n"
"    uint nsg [[simdgroups_per_threadgroup]]) {\n"
"  uint w = cur_l2.get_width(), h = cur_l2.get_height();\n"
"  if (w == 0u || h == 0u) return;\n"
"  threadgroup half tg_cur2[10][10];\n"
"  int iw = int(w), ih = int(h);\n"
"  int bx = int(tg.x * 8u) - 1, by = int(tg.y * 8u) - 1;\n"
"  for (uint idx = li; idx < 100u; idx += 64u) {\n"
"    uint ty = idx / 10u, tx = idx - ty * 10u;\n"
"    tg_cur2[ty][tx] = cur_l2.read(uint2(uint(clamp(bx + int(tx), 0, iw - 1)), uint(clamp(by + int(ty), 0, ih - 1)))).x;\n"
"  }\n"
"  threadgroup_barrier(mem_flags::mem_threadgroup);\n"
"  uint my_sad = 0u, my_hi = 0u, my_tot = 0u, my_nz = 0u;\n"
"  if (gid.x < w && gid.y < h) {\n"
"    int2 c = int2(gid);\n"
"    half3 r0 = half3(tg_cur2[tid.y][tid.x], tg_cur2[tid.y][tid.x + 1u], tg_cur2[tid.y][tid.x + 2u]);\n"
"    half3 r1 = half3(tg_cur2[tid.y + 1u][tid.x], tg_cur2[tid.y + 1u][tid.x + 1u], tg_cur2[tid.y + 1u][tid.x + 2u]);\n"
"    half3 r2 = half3(tg_cur2[tid.y + 2u][tid.x], tg_cur2[tid.y + 2u][tid.x + 1u], tg_cur2[tid.y + 2u][tid.x + 2u]);\n"
"    int2 best_d = int2(0, 0);\n"
"    float raw_zero = fg_sad3x3_cached(r0, r1, r2, prev_l2, c, iw, ih);\n"
"    float best_raw = raw_zero, best_cost = best_raw;\n"
"    if (p.has_prev_m2 != 0u && best_cost > 0.003f) {\n"
"      int2 td0 = clamp(int2(round(float2(prev_m2.read(gid).xy))), int2(-12), int2(12));\n"
"      if (td0.x != 0 || td0.y != 0) {\n"
"        float pen0 = 0.003f * float(abs(td0.x) + abs(td0.y));\n"
"        if (pen0 < best_cost) { float raw0 = fg_sad3x3_cached(r0, r1, r2, prev_l2, c + td0, iw, ih); if (raw0 + pen0 < best_cost) { best_cost = raw0 + pen0; best_raw = raw0; best_d = td0; } }\n"
"        if (best_cost > 0.003f) {\n"
"          int2 q_prev = clamp(c + td0, int2(0), int2(iw - 1, ih - 1));\n"
"          int2 td1 = clamp(int2(round(float2(prev_m2.read(uint2(q_prev)).xy))), int2(-12), int2(12));\n"
"          if ((td1.x != 0 || td1.y != 0) && (td1.x != td0.x || td1.y != td0.y)) {\n"
"            float pen1 = 0.003f * float(abs(td1.x) + abs(td1.y));\n"
"            if (pen1 < best_cost) { float raw1 = fg_sad3x3_cached(r0, r1, r2, prev_l2, c + td1, iw, ih); if (raw1 + pen1 < best_cost) { best_cost = raw1 + pen1; best_raw = raw1; best_d = td1; } }\n"
"          }\n"
"        }\n"
"      } else {\n"
"        int2 ql = clamp(c + int2(-2, 0), int2(0), int2(iw - 1, ih - 1)), qr = clamp(c + int2(2, 0), int2(0), int2(iw - 1, ih - 1));\n"
"        int2 tl = clamp(int2(round(float2(prev_m2.read(uint2(ql)).xy))), int2(-12), int2(12));\n"
"        int2 tr = clamp(int2(round(float2(prev_m2.read(uint2(qr)).xy))), int2(-12), int2(12));\n"
"        int2 td2 = ((abs(tr.x) + abs(tr.y)) > (abs(tl.x) + abs(tl.y))) ? tr : tl;\n"
"        if (td2.x != 0 || td2.y != 0) {\n"
"          float pen2 = 0.003f * float(abs(td2.x) + abs(td2.y));\n"
"          if (pen2 < best_cost) { float raw2 = fg_sad3x3_cached(r0, r1, r2, prev_l2, c + td2, iw, ih); if (raw2 + pen2 < best_cost) { best_cost = raw2 + pen2; best_raw = raw2; best_d = td2; } }\n"
"        }\n"
"      }\n"
"    }\n"
"    for (int ring = 3; ring <= 12; ring += 3) {\n"
"      if (0.003f * float(ring) >= best_cost) break;\n"
"      for (int dy = -ring; dy <= ring; dy += 3) {\n"
"        int step_x = (abs(dy) == ring) ? 3 : (2 * ring);\n"
"        for (int dx = -ring; dx <= ring; dx += step_x) {\n"
"          float pen = 0.003f * float(abs(dx) + abs(dy));\n"
"          if (pen >= best_cost) continue;\n"
"          float raw = fg_sad3x3_cached(r0, r1, r2, prev_l2, c + int2(dx, dy), iw, ih);\n"
"          if (raw + pen < best_cost) { best_cost = raw + pen; best_raw = raw; best_d = int2(dx, dy); }\n"
"        }\n"
"      }\n"
"    }\n"
"    int2 base_d = best_d;\n"
"    if (!(base_d.x == 0 && base_d.y == 0 && best_cost <= 0.003f)) {\n"
"      int dx_lo = max(-12, base_d.x - 2), dx_hi = min(12, base_d.x + 2);\n"
"      int dy_lo = max(-12, base_d.y - 2), dy_hi = min(12, base_d.y + 2);\n"
"      for (int dy2 = dy_lo; dy2 <= dy_hi; dy2++) {\n"
"        for (int dx2 = dx_lo; dx2 <= dx_hi; dx2++) {\n"
"          if (dx2 == base_d.x && dy2 == base_d.y) continue;\n"
"          float pen = 0.003f * float(abs(dx2) + abs(dy2));\n"
"          if (pen >= best_cost) continue;\n"
"          float raw = (dx2 == 0 && dy2 == 0) ? raw_zero : fg_sad3x3_cached(r0, r1, r2, prev_l2, c + int2(dx2, dy2), iw, ih);\n"
"          if (raw + pen < best_cost) { best_cost = raw + pen; best_raw = raw; best_d = int2(dx2, dy2); }\n"
"        }\n"
"      }\n"
"    }\n"
"    m2.write(half4(half(best_d.x), half(best_d.y), 0.0h, 0.0h), gid);\n"
"    my_sad = uint(clamp(best_raw, 0.0f, 1.0f) * 256.0f + 0.5f);\n"
"    my_hi = (best_raw > 0.18f) ? 1u : 0u;\n"
"    my_tot = 1u;\n"
"    my_nz = (best_d.x != 0 || best_d.y != 0 || best_raw > 0.004f) ? 1u : 0u;\n"
"  }\n"
"  uint s_sad = simd_sum(my_sad), s_hi = simd_sum(my_hi), s_tot = simd_sum(my_tot), s_nz = simd_sum(my_nz);\n"
"  threadgroup uint sh[8][4];\n"
"  if (sl == 0u) { sh[si][0] = s_sad; sh[si][1] = s_hi; sh[si][2] = s_tot; sh[si][3] = s_nz; }\n"
"  threadgroup_barrier(mem_flags::mem_threadgroup);\n"
"  if (li == 0u) {\n"
"    uint sum_sad = sh[0][0], sum_hi = sh[0][1], sum_tot = sh[0][2], sum_nz = sh[0][3];\n"
"    for (uint s = 1u; s < nsg; s++) { sum_sad += sh[s][0]; sum_hi += sh[s][1]; sum_tot += sh[s][2]; sum_nz += sh[s][3]; }\n"
"    if (sum_tot > 0u) {\n"
"      atomic_fetch_add_explicit(&stat->sum_sad, sum_sad, memory_order_relaxed);\n"
"      atomic_fetch_add_explicit(&stat->hi_cnt, sum_hi, memory_order_relaxed);\n"
"      atomic_fetch_add_explicit(&stat->total_cnt, sum_tot, memory_order_relaxed);\n"
"      if (sum_nz > 0u) atomic_fetch_add_explicit(&stat->nz_cnt, sum_nz, memory_order_relaxed);\n"
"    }\n"
"  }\n"
"}\n"
"kernel void fg_me_refine_l1_ref(\n"
"    texture2d<half, access::read> cur_l1 [[texture(0)]],\n"
"    texture2d<half, access::sample> prev_l1 [[texture(1)]],\n"
"    texture2d<half, access::read> m2 [[texture(2)]],\n"
"    texture2d<half, access::write> m1 [[texture(3)]],\n"
"    sampler samp [[sampler(0)]],\n"
"    device FgMeStatRo *stat [[buffer(0)]],\n"
"    constant FgMeParams &p [[buffer(1)]],\n"
"    device half *ml_in_ten [[buffer(2)]],\n"
"    uint2 gid [[thread_position_in_grid]],\n"
"    uint2 tg [[threadgroup_position_in_grid]],\n"
"    uint2 tid [[thread_position_in_threadgroup]],\n"
"    uint li [[thread_index_in_threadgroup]]) {\n"
"  uint w1 = cur_l1.get_width(), h1 = cur_l1.get_height();\n"
"  bool is_cut = fg_stat_is_cut(stat->total_cnt, stat->sum_sad, stat->hi_cnt);\n"
"  if (gid.x == 0u && gid.y == 0u) stat->cut = is_cut ? 1u : 0u;\n"
"  if (is_cut || fg_stat_is_still(stat->total_cnt, stat->sum_sad, stat->hi_cnt, stat->nz_cnt)) {\n"
"    if (gid.x < w1 && gid.y < h1) m1.write(half4(0.0h), gid);\n"
"    return;\n"
"  }\n"
"  threadgroup half tg_cur[18][18];\n"
"  int iw1 = int(w1), ih1 = int(h1);\n"
"  int bx = int(tg.x * 16u) - 1, by = int(tg.y * 16u) - 1;\n"
"  for (uint idx = li; idx < 324u; idx += 256u) {\n"
"    uint ty = idx / 18u, tx = idx - ty * 18u;\n"
"    tg_cur[ty][tx] = cur_l1.read(uint2(uint(clamp(bx + int(tx), 0, iw1 - 1)), uint(clamp(by + int(ty), 0, ih1 - 1)))).x;\n"
"  }\n"
"  threadgroup_barrier(mem_flags::mem_threadgroup);\n"
"  if (gid.x >= w1 || gid.y >= h1) return;\n"
"  int w2 = int(m2.get_width()), h2 = int(m2.get_height());\n"
"  float2 s21 = float2(float(iw1) / float(w2), float(ih1) / float(h2));\n"
"  int2 p2 = int2(min(int(gid.x >> 1u), w2 - 1), min(int(gid.y >> 1u), h2 - 1));\n"
"  int2 c = int2(gid);\n"
"  half3 r0 = half3(tg_cur[tid.y][tid.x], tg_cur[tid.y][tid.x + 1u], tg_cur[tid.y][tid.x + 2u]);\n"
"  half3 r1 = half3(tg_cur[tid.y + 1u][tid.x], tg_cur[tid.y + 1u][tid.x + 1u], tg_cur[tid.y + 1u][tid.x + 2u]);\n"
"  half3 r2 = half3(tg_cur[tid.y + 2u][tid.x], tg_cur[tid.y + 2u][tid.x + 1u], tg_cur[tid.y + 2u][tid.x + 2u]);\n"
"  int2 best_d = int2(0, 0);\n"
"  float raw_zero = fg_sad3x3_cached(r0, r1, r2, prev_l1, c, iw1, ih1);\n"
"  float best_raw = raw_zero, best_cost = best_raw;\n"
"  if (best_cost > 0.0015f) {\n"
"    const int2 nbs[5] = { int2(0, 0), int2(-1, 0), int2(1, 0), int2(0, -1), int2(0, 1) };\n"
"    int2 seen_d[5]; int n_seen = 0;\n"
"    for (int k = 0; k < 5; k++) {\n"
"      if (k > 0 && best_cost <= 0.0015f) break;\n"
"      int2 q = clamp(p2 + nbs[k], int2(0), int2(w2 - 1, h2 - 1));\n"
"      int2 d = int2(round(float2(m2.read(uint2(q)).xy) * s21));\n"
"      if (d.x == 0 && d.y == 0) continue;\n"
"      bool dup = false;\n"
"      for (int m = 0; m < n_seen; m++) if (seen_d[m].x == d.x && seen_d[m].y == d.y) { dup = true; break; }\n"
"      if (dup) continue;\n"
"      seen_d[n_seen++] = d;\n"
"      float pen = 0.0015f * float(abs(d.x) + abs(d.y));\n"
"      if (pen >= best_cost) continue;\n"
"      float raw = fg_sad3x3_cached(r0, r1, r2, prev_l1, c + d, iw1, ih1);\n"
"      if (raw + pen < best_cost) { best_cost = raw + pen; best_raw = raw; best_d = d; }\n"
"    }\n"
"  }\n"
"  int2 base_d = best_d;\n"
"  float card_raw[4] = { -1.0f, -1.0f, -1.0f, -1.0f };\n"
"  if (!(base_d.x == 0 && base_d.y == 0 && best_cost < 0.0015f)) {\n"
"    for (int oy = -2; oy <= 2; oy++) {\n"
"      for (int ox = -2; ox <= 2; ox++) {\n"
"        if (ox == 0 && oy == 0) continue;\n"
"        int2 d = base_d + int2(ox, oy);\n"
"        float pen = 0.0015f * float(abs(d.x) + abs(d.y));\n"
"        if (pen >= best_cost) continue;\n"
"        float raw = (d.x == 0 && d.y == 0) ? raw_zero : fg_sad3x3_cached(r0, r1, r2, prev_l1, c + d, iw1, ih1);\n"
"        if (oy == 0 && ox == -1) card_raw[0] = raw;\n"
"        else if (oy == 0 && ox == 1) card_raw[1] = raw;\n"
"        else if (ox == 0 && oy == -1) card_raw[2] = raw;\n"
"        else if (ox == 0 && oy == 1) card_raw[3] = raw;\n"
"        if (raw + pen < best_cost) { best_cost = raw + pen; best_raw = raw; best_d = d; }\n"
"      }\n"
"    }\n"
"  }\n"
"  float c0 = best_raw, dx_sub = 0.0f, dy_sub = 0.0f;\n"
"  if (!(best_d.x == 0 && best_d.y == 0 && c0 < 0.002f)) {\n"
"    bool at_base = (best_d.x == base_d.x && best_d.y == base_d.y);\n"
"    int2 dm_x = best_d + int2(-1, 0), dp_x = best_d + int2(1, 0), dm_y = best_d + int2(0, -1), dp_y = best_d + int2(0, 1);\n"
"    float cxm = (at_base && card_raw[0] >= 0.0f) ? card_raw[0] : (dm_x.x == 0 && dm_x.y == 0) ? raw_zero : fg_sad3x3_cached(r0, r1, r2, prev_l1, c + dm_x, iw1, ih1);\n"
"    float cxp = (at_base && card_raw[1] >= 0.0f) ? card_raw[1] : (dp_x.x == 0 && dp_x.y == 0) ? raw_zero : fg_sad3x3_cached(r0, r1, r2, prev_l1, c + dp_x, iw1, ih1);\n"
"    float denx = cxm - 2.0f * c0 + cxp;\n"
"    if (denx > 1e-4f) dx_sub = clamp(0.5f * (cxm - cxp) / denx, -0.5f, 0.5f);\n"
"    float cym = (at_base && card_raw[2] >= 0.0f) ? card_raw[2] : (dm_y.x == 0 && dm_y.y == 0) ? raw_zero : fg_sad3x3_cached(r0, r1, r2, prev_l1, c + dm_y, iw1, ih1);\n"
"    float cyp = (at_base && card_raw[3] >= 0.0f) ? card_raw[3] : (dp_y.x == 0 && dp_y.y == 0) ? raw_zero : fg_sad3x3_cached(r0, r1, r2, prev_l1, c + dp_y, iw1, ih1);\n"
"    float deny = cym - 2.0f * c0 + cyp;\n"
"    if (deny > 1e-4f) dy_sub = clamp(0.5f * (cym - cyp) / deny, -0.5f, 0.5f);\n"
"  }\n"
"  m1.write(half4(half(float(best_d.x) + dx_sub), half(float(best_d.y) + dy_sub), 0.0h, 0.0h), gid);\n"
"}\n";

static id<MTLLibrary> compile_msl_offline(const char *src, const char *tag) {
    char tmpl[256];
    snprintf(tmpl, sizeof tmpl, "/tmp/nx18_w43_%s_XXXXXX", tag);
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

// Aperiodic 2D multi-octave smooth value-noise luma (models downsampled natural game textures
// with genuine isotropic 2D corners/gradients and zero periodic aliasing).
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
    float top = v00 + (v10 - v00) * ux;
    float bot = v01 + (v11 - v01) * ux;
    return top + (bot - top) * uy;
}

// Multi-scale isotropic 2D value-noise texture at L0 (480x270), box-downsampled 2x to L1 (240x135)
// and L2 (120x68) just like fg_me_pyramid. Four aperiodic octaves (32, 16, 10, and rotated 11 L0 px
// = 8, 4, 2.5, 2.75 L2 px) are strictly Nyquist-safe at L2, globally aperiodic, and corner-rich.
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

static inline float synth_l1_luma(float x, float y) {
    // 2x2 box average of L0 around (2*x, 2*y)
    float s = 0.25f * (synth_l0_luma(2.0f * x,        2.0f * y,        0u)
                     + synth_l0_luma(2.0f * x + 1.0f, 2.0f * y,        0u)
                     + synth_l0_luma(2.0f * x,        2.0f * y + 1.0f, 0u)
                     + synth_l0_luma(2.0f * x + 1.0f, 2.0f * y + 1.0f, 0u));
    return s;
}

static inline float synth_fg_luma(float x, float y) {
    float s = 0.25f * (synth_l0_luma(2.0f * x,        2.0f * y,        100u)
                     + synth_l0_luma(2.0f * x + 1.0f, 2.0f * y,        100u)
                     + synth_l0_luma(2.0f * x,        2.0f * y + 1.0f, 100u)
                     + synth_l0_luma(2.0f * x + 1.0f, 2.0f * y + 1.0f, 100u));
    return s;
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

static void downsample_2x(const uint8_t *src, NSUInteger sw, NSUInteger sh, uint8_t *dst, NSUInteger dw, NSUInteger dh) {
    for (NSUInteger y = 0; y < dh; y++) {
        NSUInteger y0 = y * 2 < sh ? y * 2 : sh - 1;
        NSUInteger y1 = y0 + 1 < sh ? y0 + 1 : sh - 1;
        for (NSUInteger x = 0; x < dw; x++) {
            NSUInteger x0 = x * 2 < sw ? x * 2 : sw - 1;
            NSUInteger x1 = x0 + 1 < sw ? x0 + 1 : sw - 1;
            uint32_t s = src[y0 * sw + x0] + src[y0 * sw + x1] + src[y1 * sw + x0] + src[y1 * sw + x1];
            dst[y * dw + x] = (uint8_t)((s + 2u) >> 2u);
        }
    }
}

// -----------------------------------------------------------------------------
// Test 1: L2 (fg_me_coarse) & L1 (fg_me_refine_l1) accuracy, EPE & PSNR parity
// -----------------------------------------------------------------------------
static int test_l2_l1_accuracy(id<MTLComputePipelineState> pso_coarse_ref,
                               id<MTLComputePipelineState> pso_refine_ref,
                               id<MTL4ArgumentTable> at) {
    // 1080p pyramid dimensions (non-multiple-of-8 edges: 135 % 8 == 7, 68 % 8 == 4)
    const NSUInteger w0 = 480, h0 = 270, w1 = 240, h1 = 135, w2 = 120, h2 = 68;
    const NSUInteger ml_s1 = (w1 + 63ul) & ~63ul;

    id<MTLTexture> cur_l1   = make_priv_tex(MTLPixelFormatR8Unorm, w1, h1, MTLTextureUsageShaderRead);
    id<MTLTexture> prev_l1  = make_priv_tex(MTLPixelFormatR8Unorm, w1, h1, MTLTextureUsageShaderRead);
    id<MTLTexture> cur_l2   = make_priv_tex(MTLPixelFormatR8Unorm, w2, h2, MTLTextureUsageShaderRead);
    id<MTLTexture> prev_l2  = make_priv_tex(MTLPixelFormatR8Unorm, w2, h2, MTLTextureUsageShaderRead);
    id<MTLTexture> prev_m2  = make_priv_tex(MTLPixelFormatRG16Float, w2, h2, MTLTextureUsageShaderRead);
    id<MTLTexture> m2_w43   = make_priv_tex(MTLPixelFormatRG16Float, w2, h2, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
    id<MTLTexture> m2_ref   = make_priv_tex(MTLPixelFormatRG16Float, w2, h2, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
    id<MTLTexture> m1_w43   = make_priv_tex(MTLPixelFormatRG16Float, w1, h1, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
    id<MTLTexture> m1_ref   = make_priv_tex(MTLPixelFormatRG16Float, w1, h1, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);

    id<MTLBuffer> b_u       = [g_dev newBufferWithLength:256 options:MTLResourceStorageModeShared];
    id<MTLBuffer> b_st_w43  = [g_dev newBufferWithLength:sizeof(fg_me_stat) options:MTLResourceStorageModeShared];
    id<MTLBuffer> b_st_ref  = [g_dev newBufferWithLength:sizeof(fg_me_stat) options:MTLResourceStorageModeShared];
    id<MTLBuffer> b_pack_f  = [g_dev newBufferWithLength:ml_s1 * h1 * 6 * 2 options:MTLResourceStorageModeShared];
    id<MTLBuffer> b_pack_s  = [g_dev newBufferWithLength:ml_s1 * h1 * 6 * 2 options:MTLResourceStorageModeShared];

    uint8_t *cur1_cpu  = malloc(w1 * h1);
    uint8_t *prev1_cpu = malloc(w1 * h1);
    uint8_t *cur2_cpu  = malloc(w2 * h2);
    uint8_t *prev2_cpu = malloc(w2 * h2);
    __fp16  *pm2_cpu   = malloc(w2 * h2 * 4);
    float   *m2_w43_f  = malloc(w2 * h2 * 2 * sizeof(float));
    float   *m2_ref_f  = malloc(w2 * h2 * 2 * sizeof(float));
    float   *m1_w43_f  = malloc(w1 * h1 * 2 * sizeof(float));
    float   *m1_ref_f  = malloc(w1 * h1 * 2 * sizeof(float));

    void (^run_pair)(uint32_t, uint32_t) = ^(uint32_t has_pm2, uint32_t pack_stride) {
        memset(b_st_w43.contents, 0, sizeof(fg_me_stat));
        memset(b_st_ref.contents, 0, sizeof(fg_me_stat));
        *(fg_me_params *)b_u.contents = (fg_me_params){
            .w0 = (uint32_t)w0, .h0 = (uint32_t)h0,
            .iw = 1920, .ih = 1080, .cw = 1920, .ch = 1080,
            .dox = 0, .doy = 0, .dep_w = 1920, .dep_h = 1080,
            .rev = 0, .has_prev_m2 = has_pm2,
            .ml_in_stride = pack_stride, .ml_out_stride = pack_stride,
            .w1 = (uint32_t)w1, .h1 = (uint32_t)h1,
        };
        T4 *cb = t4_begin();
        t4_keep(cb, g_fg_me_pso_coarse); t4_keep(cb, g_fg_me_pso_refine);
        t4_keep(cb, pso_coarse_ref); t4_keep(cb, pso_refine_ref);
        t4_use(cb, cur_l1); t4_use(cb, prev_l1); t4_use(cb, cur_l2); t4_use(cb, prev_l2); t4_use(cb, prev_m2);
        t4_use(cb, m2_w43); t4_use(cb, m2_ref); t4_use(cb, m1_w43); t4_use(cb, m1_ref);
        t4_use(cb, b_u); t4_use(cb, b_st_w43); t4_use(cb, b_st_ref); t4_use(cb, b_pack_f); t4_use(cb, b_pack_s);
        id<MTL4ComputeCommandEncoder> ce = t4_compute(cb);
        [ce setArgumentTable:at];

        // 1) W43-4 L2 coarse (8x8) -> L1 refine (8x8)
        [at setTexture:cur_l2.gpuResourceID atIndex:0];
        [at setTexture:prev_l2.gpuResourceID atIndex:1];
        [at setTexture:m2_w43.gpuResourceID atIndex:2];
        [at setTexture:prev_m2.gpuResourceID atIndex:3];
        [at setAddress:b_st_w43.gpuAddress atIndex:0];
        [at setAddress:b_u.gpuAddress atIndex:1];
        [ce setComputePipelineState:g_fg_me_pso_coarse];
        [ce dispatchThreadgroups:MTLSizeMake((w2 + 7) / 8, (h2 + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
        [ce barrierAfterEncoderStages:MTLStageDispatch beforeEncoderStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice];

        [at setTexture:cur_l1.gpuResourceID atIndex:0];
        [at setTexture:prev_l1.gpuResourceID atIndex:1];
        [at setTexture:m2_w43.gpuResourceID atIndex:2];
        [at setTexture:m1_w43.gpuResourceID atIndex:3];
        [at setSamplerState:g_fg_me_samp_rid atIndex:0];
        [at setAddress:b_st_w43.gpuAddress atIndex:0];
        [at setAddress:b_u.gpuAddress atIndex:1];
        [at setAddress:(pack_stride ? b_pack_f.gpuAddress : b_st_w43.gpuAddress) atIndex:2];
        [ce setComputePipelineState:g_fg_me_pso_refine];
        [ce dispatchThreadgroups:MTLSizeMake((w1 + 7) / 8, (h1 + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];

        // 2) Pre-W43 brute-force 5x5 reference L2 coarse (8x8) -> L1 refine (16x16)
        [at setTexture:cur_l2.gpuResourceID atIndex:0];
        [at setTexture:prev_l2.gpuResourceID atIndex:1];
        [at setTexture:m2_ref.gpuResourceID atIndex:2];
        [at setTexture:prev_m2.gpuResourceID atIndex:3];
        [at setAddress:b_st_ref.gpuAddress atIndex:0];
        [at setAddress:b_u.gpuAddress atIndex:1];
        [ce setComputePipelineState:pso_coarse_ref];
        [ce dispatchThreadgroups:MTLSizeMake((w2 + 7) / 8, (h2 + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
        [ce barrierAfterEncoderStages:MTLStageDispatch beforeEncoderStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice];

        [at setTexture:cur_l1.gpuResourceID atIndex:0];
        [at setTexture:prev_l1.gpuResourceID atIndex:1];
        [at setTexture:m2_ref.gpuResourceID atIndex:2];
        [at setTexture:m1_ref.gpuResourceID atIndex:3];
        [at setSamplerState:g_fg_me_samp_rid atIndex:0];
        [at setAddress:b_st_ref.gpuAddress atIndex:0];
        [at setAddress:b_u.gpuAddress atIndex:1];
        [at setAddress:b_st_ref.gpuAddress atIndex:2];
        [ce setComputePipelineState:pso_refine_ref];
        [ce dispatchThreadgroups:MTLSizeMake((w1 + 15) / 16, (h1 + 15) / 16, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
        t4_end(cb, ce);
        t4_wait(cb);
    };

    int all_ok = 1;

    // --- Case 1a: Synthetic translation (+4.00, -2.00) L1 px (direct L1 parity vs 5x5 + chained L2->L1) ---
    {
        const float vx = 4.00f, vy = -2.00f;
        for (NSUInteger y = 0; y < h1; y++) {
            for (NSUInteger x = 0; x < w1; x++) {
                cur1_cpu[y * w1 + x]  = (uint8_t)(synth_l1_luma((float)x, (float)y) * 255.0f + 0.5f);
                prev1_cpu[y * w1 + x] = (uint8_t)(synth_l1_luma((float)x - vx, (float)y - vy) * 255.0f + 0.5f);
            }
        }
        downsample_2x(cur1_cpu, w1, h1, cur2_cpu, w2, h2);
        downsample_2x(prev1_cpu, w1, h1, prev2_cpu, w2, h2);
        for (NSUInteger i = 0; i < w2 * h2; i++) {
            pm2_cpu[2 * i + 0] = (__fp16)(vx * 0.5f);
            pm2_cpu[2 * i + 1] = (__fp16)(vy * 0.5f);
        }
        upload_tex(cur_l1, cur1_cpu, 1); upload_tex(prev_l1, prev1_cpu, 1);
        upload_tex(cur_l2, cur2_cpu, 1); upload_tex(prev_l2, prev2_cpu, 1);
        upload_tex(prev_m2, pm2_cpu, 4);

        // Direct L1 parity vs brute-force 5x5 on identical perturbed coarse m2 seed (+1.0, -0.5 L2 = +2, -1 L1)
        __fp16 *m2_seed_cpu = malloc(w2 * h2 * 4);
        for (NSUInteger i = 0; i < w2 * h2; i++) {
            m2_seed_cpu[2 * i + 0] = (__fp16)(vx * 0.5f - 0.5f);
            m2_seed_cpu[2 * i + 1] = (__fp16)(vy * 0.5f + 0.5f);
        }
        upload_tex(m2_w43, m2_seed_cpu, 4);
        upload_tex(m2_ref, m2_seed_cpu, 4);
        free(m2_seed_cpu);
        *(fg_me_stat *)b_st_w43.contents = (fg_me_stat){ .sum_sad = 4096, .hi_cnt = 0, .total_cnt = 2000, .cut = 0, .nz_cnt = 1500 };
        *(fg_me_stat *)b_st_ref.contents = *(fg_me_stat *)b_st_w43.contents;
        *(fg_me_params *)b_u.contents = (fg_me_params){
            .w0 = (uint32_t)w0, .h0 = (uint32_t)h0, .iw = 1920, .ih = 1080, .cw = 1920, .ch = 1080,
            .dox = 0, .doy = 0, .dep_w = 1920, .dep_h = 1080, .rev = 0, .has_prev_m2 = 1,
            .ml_in_stride = 0, .ml_out_stride = 0, .w1 = (uint32_t)w1, .h1 = (uint32_t)h1,
        };
        {
            T4 *cb = t4_begin();
            t4_keep(cb, g_fg_me_pso_refine); t4_keep(cb, pso_refine_ref);
            t4_use(cb, cur_l1); t4_use(cb, prev_l1); t4_use(cb, m2_w43); t4_use(cb, m2_ref);
            t4_use(cb, m1_w43); t4_use(cb, m1_ref); t4_use(cb, b_u); t4_use(cb, b_st_w43); t4_use(cb, b_st_ref);
            id<MTL4ComputeCommandEncoder> ce = t4_compute(cb);
            [ce setArgumentTable:at];
            [at setTexture:cur_l1.gpuResourceID atIndex:0];
            [at setTexture:prev_l1.gpuResourceID atIndex:1];
            [at setTexture:m2_w43.gpuResourceID atIndex:2];
            [at setTexture:m1_w43.gpuResourceID atIndex:3];
            [at setSamplerState:g_fg_me_samp_rid atIndex:0];
            [at setAddress:b_st_w43.gpuAddress atIndex:0];
            [at setAddress:b_u.gpuAddress atIndex:1];
            [at setAddress:b_st_w43.gpuAddress atIndex:2];
            [ce setComputePipelineState:g_fg_me_pso_refine];
            [ce dispatchThreadgroups:MTLSizeMake((w1 + 7) / 8, (h1 + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
            [at setTexture:m2_ref.gpuResourceID atIndex:2];
            [at setTexture:m1_ref.gpuResourceID atIndex:3];
            [at setAddress:b_st_ref.gpuAddress atIndex:0];
            [at setAddress:b_st_ref.gpuAddress atIndex:2];
            [ce setComputePipelineState:pso_refine_ref];
            [ce dispatchThreadgroups:MTLSizeMake((w1 + 15) / 16, (h1 + 15) / 16, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
            t4_end(cb, ce);
            t4_wait(cb);
            download_rg16f(m1_w43, m1_w43_f); download_rg16f(m1_ref, m1_ref_f);
            double epe_gt = 0.0, epe_ref_gt = 0.0, epe_vs_ref = 0.0, mse_w43 = 0.0, mse_ref = 0.0;
            uint64_t n1 = 0;
            for (NSUInteger y = 12; y + 12 < h1; y++) {
                for (NSUInteger x = 12; x + 12 < w1; x++) {
                    size_t i = y * w1 + x;
                    float ax = m1_w43_f[2 * i + 0], ay = m1_w43_f[2 * i + 1];
                    float bx = m1_ref_f[2 * i + 0], by = m1_ref_f[2 * i + 1];
                    epe_gt += hypot((double)(ax - vx), (double)(ay - vy));
                    epe_ref_gt += hypot((double)(bx - vx), (double)(by - vy));
                    epe_vs_ref += hypot((double)(ax - bx), (double)(ay - by));
                    float cv = (float)cur1_cpu[i] / 255.0f;
                    float pw = sample_bilinear_u8(prev1_cpu, (int)w1, (int)h1, (float)x + ax, (float)y + ay);
                    float pr = sample_bilinear_u8(prev1_cpu, (int)w1, (int)h1, (float)x + bx, (float)y + by);
                    mse_w43 += (double)(cv - pw) * (double)(cv - pw);
                    mse_ref += (double)(cv - pr) * (double)(cv - pr);
                    n1++;
                }
            }
            epe_gt /= (double)n1; epe_ref_gt /= (double)n1; epe_vs_ref /= (double)n1;
            double psnr_w43 = (mse_w43 > 1e-12) ? (10.0 * log10(1.0 / (mse_w43 / (double)n1))) : 99.0;
            double psnr_ref = (mse_ref > 1e-12) ? (10.0 * log10(1.0 / (mse_ref / (double)n1))) : 99.0;
            printf("Test (1a-direct) L1 refine vs 5x5 (perturbed seed): L1_EPE=%.4f px (ref=%.4f px, vs 5x5=%.4f px), PSNR=%.2f dB (ref=%.2f dB)\n",
                   epe_gt, epe_ref_gt, epe_vs_ref, psnr_w43, psnr_ref);
            if (!(epe_vs_ref <= 0.15 && epe_gt <= epe_ref_gt + 0.15 && psnr_w43 >= 42.0)) all_ok = 0;
        }

        for (uint32_t has_pm2 = 0; has_pm2 <= 1; has_pm2++) {
            run_pair(has_pm2, 0u);
            download_rg16f(m2_w43, m2_w43_f); download_rg16f(m2_ref, m2_ref_f);
            download_rg16f(m1_w43, m1_w43_f); download_rg16f(m1_ref, m1_ref_f);
            double epe_gt = 0.0, epe_ref_gt = 0.0, epe_vs_ref = 0.0, l2_epe = 0.0, mse_w43 = 0.0, mse_ref = 0.0;
            uint64_t n1 = 0, n2 = 0;
            for (NSUInteger y = 8; y + 8 < h2; y++) {
                for (NSUInteger x = 8; x + 8 < w2; x++) {
                    float mvx = m2_w43_f[2 * (y * w2 + x) + 0], mvy = m2_w43_f[2 * (y * w2 + x) + 1];
                    l2_epe += hypot((double)(mvx - vx * 0.5f), (double)(mvy - vy * 0.5f));
                    n2++;
                }
            }
            for (NSUInteger y = 12; y + 12 < h1; y++) {
                for (NSUInteger x = 12; x + 12 < w1; x++) {
                    size_t i = y * w1 + x;
                    float ax = m1_w43_f[2 * i + 0], ay = m1_w43_f[2 * i + 1];
                    float bx = m1_ref_f[2 * i + 0], by = m1_ref_f[2 * i + 1];
                    epe_gt += hypot((double)(ax - vx), (double)(ay - vy));
                    epe_ref_gt += hypot((double)(bx - vx), (double)(by - vy));
                    epe_vs_ref += hypot((double)(ax - bx), (double)(ay - by));
                    float cv = (float)cur1_cpu[i] / 255.0f;
                    float pw = sample_bilinear_u8(prev1_cpu, (int)w1, (int)h1, (float)x + ax, (float)y + ay);
                    float pr = sample_bilinear_u8(prev1_cpu, (int)w1, (int)h1, (float)x + bx, (float)y + by);
                    mse_w43 += (double)(cv - pw) * (double)(cv - pw);
                    mse_ref += (double)(cv - pr) * (double)(cv - pr);
                    n1++;
                }
            }
            l2_epe /= (double)n2;
            epe_gt /= (double)n1;
            epe_ref_gt /= (double)n1;
            epe_vs_ref /= (double)n1;
            double psnr_w43 = (mse_w43 > 1e-12) ? (10.0 * log10(1.0 / (mse_w43 / (double)n1))) : 99.0;
            double psnr_ref = (mse_ref > 1e-12) ? (10.0 * log10(1.0 / (mse_ref / (double)n1))) : 99.0;
            printf("Test (1a) translation (has_prev_m2=%u): L2_EPE=%.4f px, L1_EPE=%.4f px (ref=%.4f px, vs 5x5=%.4f px), PSNR=%.2f dB (ref=%.2f dB)\n",
                   has_pm2, l2_epe, epe_gt, epe_ref_gt, epe_vs_ref, psnr_w43, psnr_ref);
            int ok = (psnr_w43 >= 42.0 && epe_gt <= epe_ref_gt + 0.15 && (has_pm2 == 0 || (l2_epe <= 0.15 && epe_gt <= 0.15 && epe_vs_ref <= 0.15)));
            if (!ok) all_ok = 0;
        }
    }

    // --- Case 1b: Diagonal pan (+4.20, +3.80) L1 px (sub-texel at both L2 & L1, perturbed temporal prior) ---
    {
        const float vx = 4.20f, vy = 3.80f;
        for (NSUInteger y = 0; y < h1; y++) {
            for (NSUInteger x = 0; x < w1; x++) {
                cur1_cpu[y * w1 + x]  = (uint8_t)(synth_l1_luma((float)x, (float)y) * 255.0f + 0.5f);
                prev1_cpu[y * w1 + x] = (uint8_t)(synth_l1_luma((float)x - vx, (float)y - vy) * 255.0f + 0.5f);
            }
        }
        downsample_2x(cur1_cpu, w1, h1, cur2_cpu, w2, h2);
        downsample_2x(prev1_cpu, w1, h1, prev2_cpu, w2, h2);
        for (NSUInteger i = 0; i < w2 * h2; i++) {
            pm2_cpu[2 * i + 0] = (__fp16)(vx * 0.5f - 0.5f);   // slightly perturbed temporal prior to stress Step 1/2
            pm2_cpu[2 * i + 1] = (__fp16)(vy * 0.5f - 0.5f);
        }
        upload_tex(cur_l1, cur1_cpu, 1); upload_tex(prev_l1, prev1_cpu, 1);
        upload_tex(cur_l2, cur2_cpu, 1); upload_tex(prev_l2, prev2_cpu, 1);
        upload_tex(prev_m2, pm2_cpu, 4);

        run_pair(1u, 0u);
        download_rg16f(m2_w43, m2_w43_f); download_rg16f(m1_w43, m1_w43_f); download_rg16f(m1_ref, m1_ref_f);
        double epe_gt = 0.0, epe_ref_gt = 0.0, epe_vs_ref = 0.0, l2_epe = 0.0, mse_w43 = 0.0, mse_ref = 0.0;
        uint64_t n1 = 0, n2 = 0;
        for (NSUInteger y = 8; y + 8 < h2; y++) {
            for (NSUInteger x = 8; x + 8 < w2; x++) {
                float mvx = m2_w43_f[2 * (y * w2 + x) + 0], mvy = m2_w43_f[2 * (y * w2 + x) + 1];
                l2_epe += hypot((double)(mvx - vx * 0.5f), (double)(mvy - vy * 0.5f));
                n2++;
            }
        }
        for (NSUInteger y = 14; y + 14 < h1; y++) {
            for (NSUInteger x = 14; x + 14 < w1; x++) {
                size_t i = y * w1 + x;
                float ax = m1_w43_f[2 * i + 0], ay = m1_w43_f[2 * i + 1];
                float bx = m1_ref_f[2 * i + 0], by = m1_ref_f[2 * i + 1];
                epe_gt += hypot((double)(ax - vx), (double)(ay - vy));
                epe_ref_gt += hypot((double)(bx - vx), (double)(by - vy));
                epe_vs_ref += hypot((double)(ax - bx), (double)(ay - by));
                float cv = (float)cur1_cpu[i] / 255.0f;
                float pw = sample_bilinear_u8(prev1_cpu, (int)w1, (int)h1, (float)x + ax, (float)y + ay);
                float pr = sample_bilinear_u8(prev1_cpu, (int)w1, (int)h1, (float)x + bx, (float)y + by);
                mse_w43 += (double)(cv - pw) * (double)(cv - pw);
                mse_ref += (double)(cv - pr) * (double)(cv - pr);
                n1++;
            }
        }
        l2_epe /= (double)n2;
        epe_gt /= (double)n1;
        epe_ref_gt /= (double)n1;
        epe_vs_ref /= (double)n1;
        double psnr_w43 = (mse_w43 > 1e-12) ? (10.0 * log10(1.0 / (mse_w43 / (double)n1))) : 99.0;
        double psnr_ref = (mse_ref > 1e-12) ? (10.0 * log10(1.0 / (mse_ref / (double)n1))) : 99.0;
        printf("Test (1b) diagonal pan (+4.20,+3.80): L2_EPE=%.4f px, L1_EPE=%.4f px (ref=%.4f px, vs 5x5=%.4f px), PSNR=%.2f dB (ref=%.2f dB)\n",
               l2_epe, epe_gt, epe_ref_gt, epe_vs_ref, psnr_w43, psnr_ref);
        int ok = (l2_epe <= 0.15 && epe_gt <= epe_ref_gt + 0.15 && (epe_vs_ref <= 0.15 || epe_gt < epe_ref_gt) && psnr_w43 >= 42.0);
        if (!ok) all_ok = 0;
    }

    // --- Case 1c: Local moving object + occlusion + large-motion SRAM-fallback outlier ---
    // Background moves (+2.00, -2.00); foreground box [72..168) x [32..104) moves (-12.00, +6.00) (14+ px jump from bg anchor!)
    {
        const float bg_vx = 2.00f, bg_vy = -2.00f;
        const float fg_vx = -12.00f, fg_vy = 6.00f;
        const NSUInteger fx0 = 72, fx1 = 168, fy0 = 32, fy1 = 104;
        for (NSUInteger y = 0; y < h1; y++) {
            for (NSUInteger x = 0; x < w1; x++) {
                int in_cur_fg  = (x >= fx0 && x < fx1 && y >= fy0 && y < fy1);
                float px_fg = (float)x - fg_vx, py_fg = (float)y - fg_vy;
                int in_prev_fg = (px_fg >= (float)fx0 && px_fg < (float)fx1 && py_fg >= (float)fy0 && py_fg < (float)fy1);
                float lc = in_cur_fg  ? synth_fg_luma((float)x, (float)y) : synth_l1_luma((float)x, (float)y);
                float lp = in_prev_fg ? synth_fg_luma(px_fg, py_fg)       : synth_l1_luma((float)x - bg_vx, (float)y - bg_vy);
                cur1_cpu[y * w1 + x]  = (uint8_t)(lc * 255.0f + 0.5f);
                prev1_cpu[y * w1 + x] = (uint8_t)(lp * 255.0f + 0.5f);
            }
        }
        downsample_2x(cur1_cpu, w1, h1, cur2_cpu, w2, h2);
        downsample_2x(prev1_cpu, w1, h1, prev2_cpu, w2, h2);
        // Set prev_m2 to background motion everywhere so foreground tiles force SRAM outlier fallback & global ring recovery!
        for (NSUInteger i = 0; i < w2 * h2; i++) {
            pm2_cpu[2 * i + 0] = (__fp16)(bg_vx * 0.5f);
            pm2_cpu[2 * i + 1] = (__fp16)(bg_vy * 0.5f);
        }
        upload_tex(cur_l1, cur1_cpu, 1); upload_tex(prev_l1, prev1_cpu, 1);
        upload_tex(cur_l2, cur2_cpu, 1); upload_tex(prev_l2, prev2_cpu, 1);
        upload_tex(prev_m2, pm2_cpu, 4);

        run_pair(1u, 0u);
        download_rg16f(m1_w43, m1_w43_f); download_rg16f(m1_ref, m1_ref_f);
        double bg_epe = 0.0, fg_epe = 0.0, bg_ref = 0.0, fg_ref = 0.0, all_vs_ref = 0.0, mse_w43 = 0.0;
        uint64_t n_bg = 0, n_fg = 0, n_all = 0;
        int any_nan = 0;
        for (NSUInteger y = 0; y < h1; y++) {
            for (NSUInteger x = 0; x < w1; x++) {
                size_t i = y * w1 + x;
                float ax = m1_w43_f[2 * i + 0], ay = m1_w43_f[2 * i + 1];
                if (!isfinite(ax) || !isfinite(ay)) any_nan = 1;
                // Measure interior of foreground and non-occluded background (excluding 12px disocclusion apron)
                int in_fg_core = (x >= fx0 + 6 && x + 6 < fx1 && y >= fy0 + 6 && y + 6 < fy1);
                int near_fg    = (x + 14 >= fx0 && x < fx1 + 14 && y + 14 >= fy0 && y < fy1 + 14);
                int in_bg_core = (!near_fg && x >= 14 && x + 14 < w1 && y >= 14 && y + 14 < h1);
                if (in_fg_core || in_bg_core) {
                    float tvx = in_fg_core ? fg_vx : bg_vx;
                    float tvy = in_fg_core ? fg_vy : bg_vy;
                    float bx = m1_ref_f[2 * i + 0], by = m1_ref_f[2 * i + 1];
                    double e = hypot((double)(ax - tvx), (double)(ay - tvy));
                    double er = hypot((double)(bx - tvx), (double)(by - tvy));
                    if (in_fg_core) { fg_epe += e; fg_ref += er; n_fg++; } else { bg_epe += e; bg_ref += er; n_bg++; }
                    all_vs_ref += hypot((double)(ax - bx), (double)(ay - by));
                    float cv = (float)cur1_cpu[i] / 255.0f;
                    float pw = sample_bilinear_u8(prev1_cpu, (int)w1, (int)h1, (float)x + ax, (float)y + ay);
                    mse_w43 += (double)(cv - pw) * (double)(cv - pw);
                    n_all++;
                }
            }
        }
        bg_epe /= (double)n_bg; bg_ref /= (double)n_bg;
        fg_epe /= (double)n_fg; fg_ref /= (double)n_fg;
        all_vs_ref /= (double)n_all;
        double psnr_w43 = (mse_w43 > 1e-12) ? (10.0 * log10(1.0 / (mse_w43 / (double)n_all))) : 99.0;
        printf("Test (1c) local object + occlusion + outlier: bg_EPE=%.4f (ref=%.4f) px, fg_EPE=%.4f (ref=%.4f) px (vs 5x5=%.4f px), PSNR=%.2f dB, nan=%d\n",
               bg_epe, bg_ref, fg_epe, fg_ref, all_vs_ref, psnr_w43, any_nan);
        int ok = (!any_nan && bg_epe <= 0.15 && fg_epe <= fg_ref + 0.15 && all_vs_ref <= 0.15 && psnr_w43 >= 42.0);
        if (!ok) all_ok = 0;

        // Also verify fused 6-ch Core AI tensor packing inside 8x8 fg_me_refine_l1 matches standalone fg_ml_pack_l1 bit-for-bit!
        if (fg_ml_init() && g_fg_me_pso_ml_pack) {
            memset(b_pack_f.contents, 0x55, ml_s1 * h1 * 6 * 2);
            memset(b_pack_s.contents, 0x55, ml_s1 * h1 * 6 * 2);
            run_pair(1u, (uint32_t)ml_s1);
            T4 *cb = t4_begin();
            t4_keep(cb, g_fg_me_pso_ml_pack);
            t4_use(cb, cur_l1); t4_use(cb, prev_l1); t4_use(cb, m1_w43);
            t4_use(cb, b_pack_s); t4_use(cb, b_u); t4_use(cb, b_st_w43);
            id<MTL4ComputeCommandEncoder> ce = t4_compute(cb);
            [ce setArgumentTable:at];
            [at setTexture:cur_l1.gpuResourceID atIndex:0];
            [at setTexture:prev_l1.gpuResourceID atIndex:1];
            [at setTexture:m1_w43.gpuResourceID atIndex:2];
            [at setSamplerState:g_fg_me_samp_rid atIndex:0];
            [at setAddress:b_pack_s.gpuAddress atIndex:0];
            [at setAddress:b_u.gpuAddress atIndex:1];
            [at setAddress:b_st_w43.gpuAddress atIndex:2];
            fg_me_dispatch_2d(ce, g_fg_me_pso_ml_pack, w1, h1);
            t4_end(cb, ce);
            t4_wait(cb);
            const uint16_t *pf = (const uint16_t *)b_pack_f.contents;
            const uint16_t *ps = (const uint16_t *)b_pack_s.contents;
            uint64_t pack_diff = 0;
            for (NSUInteger ch = 0; ch < 6; ch++) {
                for (NSUInteger y = 0; y < h1; y++) {
                    for (NSUInteger x = 0; x < w1; x++) {
                        size_t off = ch * ml_s1 * h1 + y * ml_s1 + x;
                        if (pf[off] != ps[off]) pack_diff++;
                    }
                }
            }
            printf("Test (1c-pack) fused 6-ch Core AI tensor pack vs fg_ml_pack_l1: diff_halfs=%llu\n", (unsigned long long)pack_diff);
            if (pack_diff != 0) all_ok = 0;
        }
    }

    // --- Case 1d: Hard scene cut & stationary frame bypass ---
    {
        // Scene cut: bright vs dark inverted frame
        for (NSUInteger i = 0; i < w1 * h1; i++) { cur1_cpu[i] = 240; prev1_cpu[i] = 16; }
        downsample_2x(cur1_cpu, w1, h1, cur2_cpu, w2, h2);
        downsample_2x(prev1_cpu, w1, h1, prev2_cpu, w2, h2);
        upload_tex(cur_l1, cur1_cpu, 1); upload_tex(prev_l1, prev1_cpu, 1);
        upload_tex(cur_l2, cur2_cpu, 1); upload_tex(prev_l2, prev2_cpu, 1);
        run_pair(0u, 0u);
        fg_me_stat st_cut = *(const fg_me_stat *)b_st_w43.contents;
        download_rg16f(m1_w43, m1_w43_f);
        float cut_max = 0.0f;
        for (NSUInteger i = 0; i < w1 * h1 * 2; i++) if (fabsf(m1_w43_f[i]) > cut_max) cut_max = fabsf(m1_w43_f[i]);

        // Stationary frame: identical cur & prev
        for (NSUInteger y = 0; y < h1; y++)
            for (NSUInteger x = 0; x < w1; x++)
                cur1_cpu[y * w1 + x] = prev1_cpu[y * w1 + x] = (uint8_t)(synth_l1_luma((float)x, (float)y) * 255.0f + 0.5f);
        downsample_2x(cur1_cpu, w1, h1, cur2_cpu, w2, h2);
        downsample_2x(prev1_cpu, w1, h1, prev2_cpu, w2, h2);
        upload_tex(cur_l1, cur1_cpu, 1); upload_tex(prev_l1, prev1_cpu, 1);
        upload_tex(cur_l2, cur2_cpu, 1); upload_tex(prev_l2, prev2_cpu, 1);
        run_pair(0u, 0u);
        fg_me_stat st_still = *(const fg_me_stat *)b_st_w43.contents;
        download_rg16f(m1_w43, m1_w43_f);
        float still_max = 0.0f;
        for (NSUInteger i = 0; i < w1 * h1 * 2; i++) if (fabsf(m1_w43_f[i]) > still_max) still_max = fabsf(m1_w43_f[i]);
        printf("Test (1d) cut/still: cut=%u cut_max_mv=%.4f | still_nz=%u still_hi=%u still_max_mv=%.4f\n",
               st_cut.cut, cut_max, st_still.nz_cnt, st_still.hi_cnt, still_max);
        int ok = (st_cut.cut == 1u && cut_max == 0.0f && st_still.nz_cnt == 0u && st_still.hi_cnt == 0u && still_max == 0.0f);
        if (!ok) all_ok = 0;
    }

    free(cur1_cpu); free(prev1_cpu); free(cur2_cpu); free(prev2_cpu); free(pm2_cpu);
    free(m2_w43_f); free(m2_ref_f); free(m1_w43_f); free(m1_ref_f);
    return all_ok;
}

// -----------------------------------------------------------------------------
// Test 2: Early-CB 2-CB submission order & 16-frame ring wrap-around proof
// -----------------------------------------------------------------------------
enum { QEV_NONE = 0, QEV_COMMIT = 1, QEV_WAIT_DR = 2, QEV_SIGNAL_DR = 3 };
typedef struct { int kind; const void *obj; } q_ev_t;
static q_ev_t g_qev[32];
static _Atomic int g_qev_n;
static _Atomic int g_qtrace_on;
static _Atomic int g_qwait_proof_on;
static _Atomic int g_qwait_early_done_ok;
static uint64_t g_qwait_expect_seq;
static int g_qwait_expect_ai;

static void (*orig_q_commit)(id, SEL, const id<MTL4CommandBuffer> *, NSUInteger, MTL4CommitOptions *);
static void (*orig_q_wait_dr)(id, SEL, id<MTLDrawable>);
static void (*orig_q_sig_dr)(id, SEL, id<MTLDrawable>);

static void hook_q_commit(id self, SEL _cmd, const id<MTL4CommandBuffer> *bufs, NSUInteger cnt, MTL4CommitOptions *opts) {
    if (self == g_q4 && atomic_load(&g_qtrace_on)) {
        int idx = atomic_fetch_add(&g_qev_n, 1);
        if (idx < 32) g_qev[idx] = (q_ev_t){ QEV_COMMIT, (cnt > 0 && bufs) ? (__bridge const void *)bufs[0] : NULL };
    }
    orig_q_commit(self, _cmd, bufs, cnt, opts);
}

static void hook_q_wait_dr(id self, SEL _cmd, id<MTLDrawable> dr) {
    if (self == g_q4 && atomic_load(&g_qtrace_on)) {
        int idx = atomic_fetch_add(&g_qev_n, 1);
        if (idx < 32) g_qev[idx] = (q_ev_t){ QEV_WAIT_DR, (__bridge const void *)dr };
        if (atomic_load(&g_qwait_proof_on)) {
            // Prove early_cb has ALREADY been committed AND finishes ME + MetalFX on the live GPU BEFORE waitForDrawable resolves!
            struct timespec ts;
            clock_gettime(CLOCK_REALTIME, &ts);
            ts.tv_sec += 3;
            pthread_mutex_lock(&g_pq_mu);
            while (g_fg_early_done[g_qwait_expect_ai] < g_qwait_expect_seq &&
                   pthread_cond_timedwait(&g_pq_cv, &g_pq_mu, &ts) != ETIMEDOUT) {}
            int done = (g_fg_early_done[g_qwait_expect_ai] >= g_qwait_expect_seq);
            pthread_mutex_unlock(&g_pq_mu);
            atomic_store(&g_qwait_early_done_ok, done);
        }
    }
    orig_q_wait_dr(self, _cmd, dr);
}

static void hook_q_sig_dr(id self, SEL _cmd, id<MTLDrawable> dr) {
    if (self == g_q4 && atomic_load(&g_qtrace_on)) {
        int idx = atomic_fetch_add(&g_qev_n, 1);
        if (idx < 32) g_qev[idx] = (q_ev_t){ QEV_SIGNAL_DR, (__bridge const void *)dr };
    }
    orig_q_sig_dr(self, _cmd, dr);
}

static void install_q4_hooks(void) {
    static int installed;
    if (installed || !g_q4) return;
    installed = 1;
    Class cls = object_getClass(g_q4);
    Method m_cmt = class_getInstanceMethod(cls, @selector(commit:count:options:));
    Method m_wdr = class_getInstanceMethod(cls, @selector(waitForDrawable:));
    Method m_sdr = class_getInstanceMethod(cls, @selector(signalDrawable:));
    if (m_cmt) orig_q_commit = (void *)method_setImplementation(m_cmt, (IMP)hook_q_commit);
    if (m_wdr) orig_q_wait_dr = (void *)method_setImplementation(m_wdr, (IMP)hook_q_wait_dr);
    if (m_sdr) orig_q_sig_dr = (void *)method_setImplementation(m_sdr, (IMP)hook_q_sig_dr);
}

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
    FakeLinkUpdateW43 *u = [FakeLinkUpdateW43 new];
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

static void measure_drawable(id<MTLTexture> t, double *cx, double *cy, double *nred) {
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

// -----------------------------------------------------------------------------
// Test 3: M4 Max GPU microbenchmarks at 1080p -> 4K
// -----------------------------------------------------------------------------
static void run_gpu_microbenchmarks(id<MTLComputePipelineState> pso_coarse_ref,
                                    id<MTLComputePipelineState> pso_refine_ref,
                                    id<MTL4ArgumentTable> at) {
    // 1080p ME pyramid + 1080p -> 4K framegen / present blit
    const NSUInteger iw = 1920, ih = 1080, out4k_w = 3840, out4k_h = 2160;
    const NSUInteger w0 = 480, h0 = 270, w1 = 240, h1 = 135, w2 = 120, h2 = 68;
    const NSUInteger ntiles_max = ((w0 + 7) / 8) * ((h0 + 7) / 8);

    id<MTLTexture> col_1080  = make_priv_tex(MTLPixelFormatBGRA8Unorm, iw, ih, MTLTextureUsageShaderRead);
    id<MTLTexture> dep_1080  = make_priv_tex(MTLPixelFormatDepth32Float, iw, ih, MTLTextureUsageShaderRead);
    id<MTLTexture> cur_l0    = make_priv_tex(MTLPixelFormatR8Unorm, w0, h0, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
    id<MTLTexture> prev_l0   = make_priv_tex(MTLPixelFormatR8Unorm, w0, h0, MTLTextureUsageShaderRead);
    id<MTLTexture> cur_l1    = make_priv_tex(MTLPixelFormatR8Unorm, w1, h1, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
    id<MTLTexture> prev_l1   = make_priv_tex(MTLPixelFormatR8Unorm, w1, h1, MTLTextureUsageShaderRead);
    id<MTLTexture> cur_l2    = make_priv_tex(MTLPixelFormatR8Unorm, w2, h2, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
    id<MTLTexture> prev_l2   = make_priv_tex(MTLPixelFormatR8Unorm, w2, h2, MTLTextureUsageShaderRead);
    id<MTLTexture> prev_m2   = make_priv_tex(MTLPixelFormatRG16Float, w2, h2, MTLTextureUsageShaderRead);
    id<MTLTexture> m2_out    = make_priv_tex(MTLPixelFormatRG16Float, w2, h2, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
    id<MTLTexture> m1_out    = make_priv_tex(MTLPixelFormatRG16Float, w1, h1, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
    id<MTLTexture> m1_mpp    = make_priv_tex(MTLPixelFormatRG16Float, w1, h1, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
    id<MTLTexture> m0_out    = make_priv_tex(MTLPixelFormatRG16Float, w0, h0, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
    id<MTLTexture> cut_l0    = make_priv_tex(MTLPixelFormatR8Unorm, w0, h0, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
    id<MTLTexture> mot_1080  = make_priv_tex(MTLPixelFormatRG16Float, iw, ih, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
    id<MTLTexture> fg_out    = make_priv_tex(MTLPixelFormatBGRA8Unorm, iw, ih, MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget);
    id<MTLTexture> dr_4k     = make_priv_tex(MTLPixelFormatBGRA8Unorm, out4k_w, out4k_h, MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);

    id<MTLBuffer> b_u_cold   = [g_dev newBufferWithLength:256 options:MTLResourceStorageModeShared];
    id<MTLBuffer> b_u_temp   = [g_dev newBufferWithLength:256 options:MTLResourceStorageModeShared];
    id<MTLBuffer> b_stat     = [g_dev newBufferWithLength:sizeof(fg_me_stat) options:MTLResourceStorageModeShared];
    id<MTLBuffer> b_ind      = [g_dev newBufferWithLength:256 options:MTLResourceStorageModeShared];
    id<MTLBuffer> b_tiles    = [g_dev newBufferWithLength:((ntiles_max * 4 + 255) & ~255ul) options:MTLResourceStorageModePrivate];
    id<MTLBuffer> b_uv       = [g_dev newBufferWithLength:sizeof(float) * PRESENT_UV_FLOATS options:MTLResourceStorageModeShared];

    id res_list[] = { col_1080, dep_1080, cur_l0, prev_l0, cur_l1, prev_l1, cur_l2, prev_l2,
                      prev_m2, m2_out, m1_out, m1_mpp, m0_out, cut_l0, mot_1080, fg_out, dr_4k,
                      b_u_cold, b_u_temp, b_stat, b_ind, b_tiles, b_uv };
    for (size_t i = 0; i < sizeof(res_list) / sizeof(res_list[0]); i++) res_add(res_list[i]);
    res_commit();

    // Realistic dynamic panning game frame (+3.25, -1.75 L1 px) with local moving foreground
    uint8_t *cur1_cpu = malloc(w1 * h1), *prev1_cpu = malloc(w1 * h1);
    uint8_t *cur2_cpu = malloc(w2 * h2), *prev2_cpu = malloc(w2 * h2);
    __fp16  *pm2_cpu  = malloc(w2 * h2 * 4);
    for (NSUInteger y = 0; y < h1; y++) {
        for (NSUInteger x = 0; x < w1; x++) {
            float vx = (x >= 72 && x < 168 && y >= 32 && y < 104) ? -4.5f : 3.25f;
            float vy = (x >= 72 && x < 168 && y >= 32 && y < 104) ?  2.5f : -1.75f;
            cur1_cpu[y * w1 + x]  = (uint8_t)(synth_l1_luma((float)x, (float)y) * 255.0f + 0.5f);
            prev1_cpu[y * w1 + x] = (uint8_t)(synth_l1_luma((float)x - vx, (float)y - vy) * 255.0f + 0.5f);
        }
    }
    downsample_2x(cur1_cpu, w1, h1, cur2_cpu, w2, h2);
    downsample_2x(prev1_cpu, w1, h1, prev2_cpu, w2, h2);
    for (NSUInteger y = 0; y < h2; y++) {
        for (NSUInteger x = 0; x < w2; x++) {
            int fg = (x >= 36 && x < 84 && y >= 16 && y < 52);
            pm2_cpu[2 * (y * w2 + x) + 0] = (__fp16)(fg ? -2.25f : 1.625f);
            pm2_cpu[2 * (y * w2 + x) + 1] = (__fp16)(fg ?  1.25f : -0.875f);
        }
    }
    upload_tex(cur_l1, cur1_cpu, 1); upload_tex(prev_l1, prev1_cpu, 1);
    upload_tex(cur_l2, cur2_cpu, 1); upload_tex(prev_l2, prev2_cpu, 1);
    upload_tex(prev_m2, pm2_cpu, 4);

    *(fg_me_params *)b_u_cold.contents = (fg_me_params){
        .w0 = (uint32_t)w0, .h0 = (uint32_t)h0, .iw = (uint32_t)iw, .ih = (uint32_t)ih,
        .cw = (uint32_t)iw, .ch = (uint32_t)ih, .dox = 0, .doy = 0, .dep_w = (uint32_t)iw, .dep_h = (uint32_t)ih,
        .rev = 0, .has_prev_m2 = 0, .ml_in_stride = 0, .ml_out_stride = 0, .w1 = (uint32_t)w1, .h1 = (uint32_t)h1,
    };
    *(fg_me_params *)b_u_temp.contents = *(fg_me_params *)b_u_cold.contents;
    ((fg_me_params *)b_u_temp.contents)->has_prev_m2 = 1;

    id<MTL4CommandAllocator> al = [g_dev newCommandAllocator];
    id<MTL4CommandBuffer> cb = [g_dev newCommandBuffer];
    id<MTL4CommandAllocator> al2 = [g_dev newCommandAllocator];
    id<MTL4CommandBuffer> cb2 = [g_dev newCommandBuffer];

    // Seed m2_out & b_stat once so L1 refine runs against a realistic non-cut/non-still frame
    (void)run_gpu_timed_us(al, cb, ^(id<MTL4CommandBuffer> c) {
        memset(b_stat.contents, 0, sizeof(fg_me_stat));
        id<MTL4ComputeCommandEncoder> ce = [c computeCommandEncoder];
        [ce setArgumentTable:at];
        [at setTexture:cur_l2.gpuResourceID atIndex:0];
        [at setTexture:prev_l2.gpuResourceID atIndex:1];
        [at setTexture:m2_out.gpuResourceID atIndex:2];
        [at setTexture:prev_m2.gpuResourceID atIndex:3];
        [at setAddress:b_stat.gpuAddress atIndex:0];
        [at setAddress:b_u_temp.gpuAddress atIndex:1];
        [ce setComputePipelineState:g_fg_me_pso_coarse];
        [ce dispatchThreadgroups:MTLSizeMake((w2 + 7) / 8, (h2 + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
        [ce endEncoding];
    });

    enum { WARM = 12, ITERS = 32 };
    double t_c_ref_cold[ITERS], t_c_w43_cold[ITERS];
    double t_c_ref_temp[ITERS], t_c_w43_temp[ITERS];
    double t_r_ref[ITERS], t_r_w43[ITERS];

    void (^enc_coarse)(id<MTL4CommandBuffer>, id<MTLComputePipelineState>, id<MTLBuffer>) =
        ^(id<MTL4CommandBuffer> c, id<MTLComputePipelineState> pso, id<MTLBuffer> bu) {
        memset(b_stat.contents, 0, sizeof(fg_me_stat));
        id<MTL4ComputeCommandEncoder> ce = [c computeCommandEncoder];
        [ce setArgumentTable:at];
        [at setTexture:cur_l2.gpuResourceID atIndex:0];
        [at setTexture:prev_l2.gpuResourceID atIndex:1];
        [at setTexture:m2_out.gpuResourceID atIndex:2];
        [at setTexture:prev_m2.gpuResourceID atIndex:3];
        [at setAddress:b_stat.gpuAddress atIndex:0];
        [at setAddress:bu.gpuAddress atIndex:1];
        [ce setComputePipelineState:pso];
        [ce dispatchThreadgroups:MTLSizeMake((w2 + 7) / 8, (h2 + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
        [ce endEncoding];
    };
    void (^enc_refine)(id<MTL4CommandBuffer>, id<MTLComputePipelineState>, NSUInteger) =
        ^(id<MTL4CommandBuffer> c, id<MTLComputePipelineState> pso, NSUInteger tg) {
        id<MTL4ComputeCommandEncoder> ce = [c computeCommandEncoder];
        [ce setArgumentTable:at];
        [at setTexture:cur_l1.gpuResourceID atIndex:0];
        [at setTexture:prev_l1.gpuResourceID atIndex:1];
        [at setTexture:m2_out.gpuResourceID atIndex:2];
        [at setTexture:m1_out.gpuResourceID atIndex:3];
        [at setSamplerState:g_fg_me_samp_rid atIndex:0];
        [at setAddress:b_stat.gpuAddress atIndex:0];
        [at setAddress:b_u_temp.gpuAddress atIndex:1];
        [at setAddress:b_stat.gpuAddress atIndex:2];
        [ce setComputePipelineState:pso];
        [ce dispatchThreadgroups:MTLSizeMake((w1 + tg - 1) / tg, (h1 + tg - 1) / tg, 1) threadsPerThreadgroup:MTLSizeMake(tg, tg, 1)];
        [ce endEncoding];
    };

    for (int i = 0; i < WARM; i++) {
        (void)run_gpu_timed_us(al, cb, ^(id<MTL4CommandBuffer> c) { enc_coarse(c, pso_coarse_ref, b_u_cold); });
        (void)run_gpu_timed_us(al, cb, ^(id<MTL4CommandBuffer> c) { enc_coarse(c, g_fg_me_pso_coarse, b_u_cold); });
        (void)run_gpu_timed_us(al, cb, ^(id<MTL4CommandBuffer> c) { enc_coarse(c, pso_coarse_ref, b_u_temp); });
        (void)run_gpu_timed_us(al, cb, ^(id<MTL4CommandBuffer> c) { enc_coarse(c, g_fg_me_pso_coarse, b_u_temp); });
        (void)run_gpu_timed_us(al, cb, ^(id<MTL4CommandBuffer> c) { enc_refine(c, pso_refine_ref, 16); });
        (void)run_gpu_timed_us(al, cb, ^(id<MTL4CommandBuffer> c) { enc_refine(c, g_fg_me_pso_refine, 8); });
    }
    for (int i = 0; i < ITERS; i++) {
        t_c_ref_cold[i] = run_gpu_timed_us(al, cb, ^(id<MTL4CommandBuffer> c) { enc_coarse(c, pso_coarse_ref, b_u_cold); });
        t_c_w43_cold[i] = run_gpu_timed_us(al, cb, ^(id<MTL4CommandBuffer> c) { enc_coarse(c, g_fg_me_pso_coarse, b_u_cold); });
        t_c_ref_temp[i] = run_gpu_timed_us(al, cb, ^(id<MTL4CommandBuffer> c) { enc_coarse(c, pso_coarse_ref, b_u_temp); });
        t_c_w43_temp[i] = run_gpu_timed_us(al, cb, ^(id<MTL4CommandBuffer> c) { enc_coarse(c, g_fg_me_pso_coarse, b_u_temp); });
        t_r_ref[i]      = run_gpu_timed_us(al, cb, ^(id<MTL4CommandBuffer> c) { enc_refine(c, pso_refine_ref, 16); });
        t_r_w43[i]      = run_gpu_timed_us(al, cb, ^(id<MTL4CommandBuffer> c) { enc_refine(c, g_fg_me_pso_refine, 8); });
    }

    double m_c_rc = median_dbl(t_c_ref_cold, ITERS), m_c_wc = median_dbl(t_c_w43_cold, ITERS);
    double m_c_rt = median_dbl(t_c_ref_temp, ITERS), m_c_wt = median_dbl(t_c_w43_temp, ITERS);
    double m_r_r  = median_dbl(t_r_ref, ITERS),      m_r_w  = median_dbl(t_r_w43, ITERS);
    printf("Bench (3a) fg_me_coarse L2 (120x68, cold):     baseline=%.1f us vs W43-4=%.1f us (%.2fx)\n",
           m_c_rc, m_c_wc, m_c_wc > 0.0 ? m_c_rc / m_c_wc : 0.0);
    printf("Bench (3b) fg_me_coarse L2 (120x68, temporal): baseline=%.1f us vs W43-4=%.1f us (%.2fx)\n",
           m_c_rt, m_c_wt, m_c_wt > 0.0 ? m_c_rt / m_c_wt : 0.0);
    printf("Bench (3c) fg_me_refine_l1 (240x135):          baseline=%.1f us vs W43-4=%.1f us (%.2fx)\n",
           m_r_r, m_r_w, m_r_w > 0.0 ? m_r_r / m_r_w : 0.0);

    // Bench (3d): Full Early-CB (ME + 1080p MetalFX FrameInterpolator + cut-guard) vs Pres-CB (1080p -> 4K present blit)
    MTLFXFrameInterpolatorDescriptor *fid = [MTLFXFrameInterpolatorDescriptor new];
    fid.colorTextureFormat = MTLPixelFormatBGRA8Unorm;
    fid.outputTextureFormat = MTLPixelFormatBGRA8Unorm;
    fid.depthTextureFormat = MTLPixelFormatDepth32Float;
    fid.motionTextureFormat = MTLPixelFormatRG16Float;
    fid.inputWidth = iw; fid.inputHeight = ih;
    fid.outputWidth = iw; fid.outputHeight = ih;
    fid.requiresPrevColorTexture = NO;
    id<MTL4FXFrameInterpolator> fi = [fid newFrameInterpolatorWithDevice:g_dev compiler:mtl_comp4()];
    if (fi) {
        fi.colorTexture = col_1080; fi.prevColorTexture = nil; fi.depthTexture = dep_1080;
        fi.motionTexture = mot_1080; fi.outputTexture = fg_out; fi.uiTexture = nil;
        fi.contentWidth = iw; fi.contentHeight = ih;
        fi.depthContentOffsetX = 0; fi.depthContentOffsetY = 0;
        fi.motionContentOffsetX = 0; fi.motionContentOffsetY = 0;
        fi.outputOffsetX = 0; fi.outputOffsetY = 0;
        fi.motionVectorScaleX = 1.0f; fi.motionVectorScaleY = 1.0f;
        fi.deltaTime = 1.0f / 60.0f; fi.depthReversed = NO; fi.nearPlane = 0.1f; fi.farPlane = 1000.0f;
        fi.fieldOfView = 60.0f; fi.aspectRatio = 16.0f / 9.0f;

        double t_early[ITERS], t_pres[ITERS];
        void (^enc_early)(id<MTL4CommandBuffer>, BOOL) = ^(id<MTL4CommandBuffer> c, BOOL reset) {
            memset(b_stat.contents, 0, sizeof(fg_me_stat));
            *(fg_me_indirect *)b_ind.contents = (fg_me_indirect){ 6u, 0u, 0u, 0u };
            id<MTL4ComputeCommandEncoder> ce = [c computeCommandEncoder];
            [ce setArgumentTable:at];
            [at setTexture:col_1080.gpuResourceID atIndex:0];
            [at setTexture:cur_l0.gpuResourceID atIndex:1];
            [at setTexture:cur_l1.gpuResourceID atIndex:2];
            [at setTexture:cur_l2.gpuResourceID atIndex:3];
            [at setSamplerState:g_fg_me_samp_rid atIndex:0];
            [at setAddress:b_u_temp.gpuAddress atIndex:0];
            [ce setComputePipelineState:g_fg_me_pso_pyr];
            [ce dispatchThreadgroups:MTLSizeMake((w0 + 15) / 16, (h0 + 15) / 16, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
            [ce barrierAfterEncoderStages:MTLStageDispatch beforeEncoderStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice];
            [at setTexture:cur_l2.gpuResourceID atIndex:0];
            [at setTexture:prev_l2.gpuResourceID atIndex:1];
            [at setTexture:m2_out.gpuResourceID atIndex:2];
            [at setTexture:prev_m2.gpuResourceID atIndex:3];
            [at setAddress:b_stat.gpuAddress atIndex:0];
            [at setAddress:b_u_temp.gpuAddress atIndex:1];
            [ce setComputePipelineState:g_fg_me_pso_coarse];
            [ce dispatchThreadgroups:MTLSizeMake((w2 + 7) / 8, (h2 + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
            [ce barrierAfterEncoderStages:MTLStageDispatch beforeEncoderStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice];
            [at setTexture:cur_l1.gpuResourceID atIndex:0];
            [at setTexture:prev_l1.gpuResourceID atIndex:1];
            [at setTexture:m2_out.gpuResourceID atIndex:2];
            [at setTexture:m1_out.gpuResourceID atIndex:3];
            [at setSamplerState:g_fg_me_samp_rid atIndex:0];
            [at setAddress:b_stat.gpuAddress atIndex:0];
            [at setAddress:b_u_temp.gpuAddress atIndex:1];
            [at setAddress:b_stat.gpuAddress atIndex:2];
            [ce setComputePipelineState:g_fg_me_pso_refine];
            [ce dispatchThreadgroups:MTLSizeMake((w1 + 7) / 8, (h1 + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
            [ce barrierAfterEncoderStages:MTLStageDispatch beforeEncoderStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice];
            [at setTexture:cur_l0.gpuResourceID atIndex:0];
            [at setTexture:prev_l0.gpuResourceID atIndex:1];
            [at setTexture:m1_out.gpuResourceID atIndex:2];
            [at setTexture:m0_out.gpuResourceID atIndex:3];
            [at setTexture:cut_l0.gpuResourceID atIndex:4];
            [at setTexture:dep_1080.gpuResourceID atIndex:5];
            [at setSamplerState:g_fg_me_samp_rid atIndex:0];
            [at setAddress:b_u_temp.gpuAddress atIndex:0];
            [at setAddress:b_stat.gpuAddress atIndex:1];
            [at setAddress:b_ind.gpuAddress atIndex:2];
            [at setAddress:b_tiles.gpuAddress atIndex:3];
            [ce setComputePipelineState:g_fg_me_pso_solve];
            [ce dispatchThreadgroups:MTLSizeMake((w0 + 7) / 8, (h0 + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
            [ce barrierAfterEncoderStages:MTLStageDispatch beforeEncoderStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice];
            [at setTexture:m0_out.gpuResourceID atIndex:0];
            [at setTexture:dep_1080.gpuResourceID atIndex:1];
            [at setTexture:mot_1080.gpuResourceID atIndex:2];
            [at setAddress:b_u_temp.gpuAddress atIndex:0];
            [at setAddress:b_stat.gpuAddress atIndex:1];
            fg_me_dispatch_2d(ce, g_fg_me_pso_up_m0, iw, ih);
            [ce barrierAfterStages:MTLStageDispatch beforeQueueStages:MTLStageAll visibilityOptions:MTL4VisibilityOptionDevice];
            [ce endEncoding];
            fi.shouldResetHistory = reset;
            [fi encodeToCommandBuffer:c];
        };
        void (^enc_pres)(id<MTL4CommandBuffer>) = ^(id<MTL4CommandBuffer> c) {
            (void)present_encode_m4(c, fg_out, dr_4k, NULL, b_uv, NULL, NULL);
        };
        for (int i = 0; i < WARM; i++) {
            (void)run_gpu_timed_us(al, cb, ^(id<MTL4CommandBuffer> c) { enc_early(c, i == 0); });
            (void)run_gpu_timed_us(al2, cb2, enc_pres);
        }
        for (int i = 0; i < ITERS; i++) {
            t_early[i] = run_gpu_timed_us(al, cb, ^(id<MTL4CommandBuffer> c) { enc_early(c, NO); });
            t_pres[i]  = run_gpu_timed_us(al2, cb2, enc_pres);
        }
        double m_early = median_dbl(t_early, ITERS), m_pres = median_dbl(t_pres, ITERS);
        double m_mono = m_early + m_pres;
        printf("Bench (3d) Early-CB overlap (1080p -> 4K): monolithic post-wait=%.1f us vs W43-4 pres_cb=%.1f us (early_cb=%.1f us overlapped, %.1f%% hidden)\n",
               m_mono, m_pres, m_early, m_mono > 0.0 ? (100.0 * m_early / m_mono) : 0.0);
    }

    for (size_t i = 0; i < sizeof(res_list) / sizeof(res_list[0]); i++) res_remove(res_list[i]);
    res_commit();
    free(cur1_cpu); free(prev1_cpu); free(cur2_cpu); free(prev2_cpu); free(pm2_cpu);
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
        printf("t_w43_framegen_l1_early_cb: no Metal 4 MetalFX frame interpolator on %s; skipped\n", g_dev.name.UTF8String);
        return 0;
    }

    // Test 0: Init & offline pre-W43 5x5 reference kernels
    int me_ok = fg_me_init();
    int mpp_ok = fg_mpp_init();
    CHECK(me_ok && mpp_ok && g_fg_me_pso_coarse != nil && g_fg_me_pso_refine != nil &&
          g_fg_me_pso_coarse.maxTotalThreadsPerThreadgroup >= 64 &&
          g_fg_me_pso_refine.maxTotalThreadsPerThreadgroup >= 64,
          "Test 0a: W43-4 fg_me_coarse (8x8) & fg_me_refine_l1 (8x8) pipelines initialized");

    NSError *err = nil;
    id<MTL4Compiler> comp = mtl_comp4();
    id<MTLLibrary> ref_lib = compile_msl_offline(k_w43_ref_msl, "ref");
    if (!ref_lib) ref_lib = t4_lib([NSString stringWithUTF8String:k_w43_ref_msl], nil, &err);
    id<MTLComputePipelineState> pso_coarse_ref = (ref_lib && comp) ? host_msl_cps_simd(comp, ref_lib, @"fg_me_coarse_ref", nil, &err) : nil;
    id<MTLComputePipelineState> pso_refine_ref = (ref_lib && comp) ? host_msl_cps_simd(comp, ref_lib, @"fg_me_refine_l1_ref", nil, &err) : nil;
    MTL4ArgumentTableDescriptor *ad = [MTL4ArgumentTableDescriptor new];
    ad.maxTextureBindCount = 6; ad.maxSamplerStateBindCount = 1; ad.maxBufferBindCount = 4; ad.initializeBindings = YES;
    id<MTL4ArgumentTable> at = [g_dev newArgumentTableWithDescriptor:ad error:&err];
    CHECK(pso_coarse_ref != nil && pso_refine_ref != nil && at != nil,
          "Test 0b: pre-W43 5x5 reference compute pipelines compiled cleanly");

    // Test 1: L2/L1 EPE (<= 0.15 px) & warped PSNR (>= 42 dB) parity across translation, diagonal pan, local object + occlusion, cut/still
    if (pso_coarse_ref && pso_refine_ref && at) {
        CHECK(test_l2_l1_accuracy(pso_coarse_ref, pso_refine_ref, at),
              "Test 1: L2/L1 TG-SRAM + 2-step diamond EPE <= 0.15 px & PSNR >= 42 dB across all 4 scenes + fused Core AI pack");
    }

    // Test 2: Early-CB 2-CB submission order, live GPU completion before waitForDrawable, & 16-frame ring wrap-around
    install_q4_hooks();
    g_test_layer = offscreen_layer_sz(OW, OH);
    mtl_present_layer(OW, OH);
    g_dm_present_link = 1; g_link_started = 1; g_link_owns_layer = 1;
    g_delegate = [NvMetalDisplayLinkDelegate new];
    g_ts = CACurrentMediaTime() + 1.0;

    __block tex_t win_srgb = make_tex(99431, OW, OH, NVN_FORMAT_RGBA8_SRGB);
    __block tex_t dep      = make_tex(99432, OW, OH, NVN_FORMAT_DEPTH32F);
    mtl_tex_init(&win_srgb); mtl_tex_init(&dep);
    static const NSUInteger drs_rect[4] = {0, 0, DRS_W, DRS_H};

    test_game_fps = 60; test_screen_hz = 120;
    nvn_fstep_target_put(g_fps_page, 60.0f);
    g_link_hold_until = 0;
    link_sync();

    const double per60 = 1.0 / 60.0;
    void (^enqueue_frame)(float, float) = ^(float sx, float sy) {
        atomic_fetch_add(&g_cur_frame, 1);
        draw_e2e_scene(sx, sy, tex_mtl(&win_srgb), tex_mtl(&dep));
        id<MTLTexture> dt = tex_mtl(&dep);
        fg_depth_seen(dt, 1, 0.0);
        fg_depth_pass_end(dt, 140, drs_rect);
        uint64_t copy_ev = 0;
        present_enqueue(&win_srgb, per60, NULL, &copy_ev);
        if (copy_ev) snap_commit_wait(copy_ev);
    };

    float px = 120.0f, py = 120.0f;
    const float dx = 18.0f, dy = 8.0f;
    for (int k = 0; k < 2; k++) {
        enqueue_frame(px, py);
        (void)step_tick_hz(120.0); (void)step_tick_hz(120.0); settle();
    }
    for (int i = 0; i < 500 && interp_state() < 2; i++) usleep(10000);
    g_link_hold_until = 0;
    link_sync();

    // Warm up 2 generated frames so ME history is hot (all 6 ME passes + MetalFX + cut-guard active)
    for (int k = 0; k < 2; k++) {
        px += dx; py += dy;
        enqueue_frame(px, py);
        (void)step_tick_hz(120.0); (void)step_tick_hz(120.0); settle();
    }

    // Case 2a: Trace exact queue call sequence & prove early_cb completes ME + MetalFX on GPU BEFORE waitForDrawable resolves!
    px += dx; py += dy;
    enqueue_frame(px, py);
    int expect_ai = (int)(g_fg_n % FG_OUT_RING);
    g_qwait_expect_ai = expect_ai;
    g_qwait_expect_seq = g_fg_n + 1;
    uint64_t early_cmt0 = atomic_load(&g_fg_early_cb_commits);
    atomic_store(&g_qev_n, 0);
    atomic_store(&g_qwait_early_done_ok, 0);
    atomic_store(&g_qwait_proof_on, 1);
    atomic_store(&g_qtrace_on, 1);
    id<CAMetalDrawable> d_proof = step_tick_hz(120.0);
    atomic_store(&g_qtrace_on, 0);
    atomic_store(&g_qwait_proof_on, 0);
    (void)step_tick_hz(120.0);
    settle();

    int nev = atomic_load(&g_qev_n);
    int order_ok = (nev == 4 &&
                    g_qev[0].kind == QEV_COMMIT && g_qev[0].obj == (__bridge const void *)g_fg_cb[expect_ai] &&
                    g_qev[1].kind == QEV_WAIT_DR && g_qev[1].obj == (__bridge const void *)d_proof &&
                    g_qev[2].kind == QEV_COMMIT && g_qev[2].obj == (__bridge const void *)g_fg_pres_cb[expect_ai] &&
                    g_qev[2].obj != g_qev[0].obj &&
                    g_qev[3].kind == QEV_SIGNAL_DR && g_qev[3].obj == (__bridge const void *)d_proof);
    int gpu_pre_done = atomic_load(&g_qwait_early_done_ok);
    uint64_t early_cmt1 = atomic_load(&g_fg_early_cb_commits);
    double gcx = 0, gcy = 0, gnred = 0;
    measure_drawable(d_proof.texture, &gcx, &gcy, &gnred);
    double mid_x = (double)px - (double)dx / 2.0 + (double)SQ / 2.0;
    double mid_y = (double)py - (double)dy / 2.0 + (double)SQ / 2.0;
    printf("Test (2a) Early-CB proof: events=%d order_ok=%d early_done_inside_wait=%d early_commits=%llu->%llu g=(%.1f,%.1f) mid=(%.1f,%.1f) red=%.0f\n",
           nev, order_ok, gpu_pre_done, (unsigned long long)early_cmt0, (unsigned long long)early_cmt1, gcx, gcy, mid_x, mid_y, gnred);
    CHECK(order_ok && gpu_pre_done && early_cmt1 == early_cmt0 + 1 &&
          fabs(gcx - mid_x) <= 4.0 && fabs(gcy - mid_y) <= 4.0 && gnred >= SQ * SQ * 0.6,
          "Test 2a: commit(early_cb) completes ME+MetalFX on GPU BEFORE waitForDrawable(dr) -> commit(pres_cb) -> signalDrawable(dr)");

    // Case 2b: 16-frame pipelined wrap-around across FG_OUT_RING=3 & FG_RING=4 (no intermediate settle)
    uint64_t early_cmt_w0 = atomic_load(&g_fg_early_cb_commits);
    id<CAMetalDrawable> d_last = nil;
    for (int f = 0; f < 16; f++) {
        px += dx; py += dy;
        if (px > 700.0f) px = 120.0f;
        if (py > 380.0f) py = 120.0f;
        enqueue_frame(px, py);
        d_last = step_tick_hz(120.0);
        (void)step_tick_hz(120.0);
    }
    settle();
    uint64_t early_cmt_w1 = atomic_load(&g_fg_early_cb_commits);
    measure_drawable(d_last.texture, &gcx, &gcy, &gnred);
    mid_x = (double)px - (double)dx / 2.0 + (double)SQ / 2.0;
    mid_y = (double)py - (double)dy / 2.0 + (double)SQ / 2.0;
    printf("Test (2b) 16-frame ring wrap-around: early_commits=%llu->%llu inflight=%d gpu_gone=%d last_g=(%.1f,%.1f) mid=(%.1f,%.1f)\n",
           (unsigned long long)early_cmt_w0, (unsigned long long)early_cmt_w1, g_pq_inflight, gpu_gone(), gcx, gcy, mid_x, mid_y);
    CHECK(early_cmt_w1 == early_cmt_w0 + 16 && g_pq_inflight == 0 && !gpu_gone() &&
          fabs(gcx - mid_x) <= 4.0 && fabs(gcy - mid_y) <= 4.0 && gnred >= SQ * SQ * 0.6,
          "Test 2b: 16-frame pipelined wrap-around across FG_OUT_RING/FG_RING fence-safe with zero GPU faults");

    // Case 2c: Headless / dr == nil safety (call fg_present_gen directly with dr=nil; never touches dr, early_cb drains cleanly) + fg_trim(3) teardown
    px += dx; py += dy;
    enqueue_frame(px, py);
    pq_item nil_it = {0};
    uint64_t nil_ticket = 0;
    pthread_mutex_lock(&g_pq_mu);
    if (g_pq_in > g_pq_read) {
        nil_ticket = g_pq_in;
        nil_it = g_pq[(nil_ticket - 1) % PQ];
        g_pq[(nil_ticket - 1) % PQ].src = NULL;
        g_pq_read = nil_ticket;
    }
    pthread_mutex_unlock(&g_pq_mu);
    atomic_store(&g_qev_n, 0);
    atomic_store(&g_qtrace_on, 1);
    int nil_gen = fg_present_gen(&nil_it, nil_ticket, nil, g_ts);
    atomic_store(&g_qtrace_on, 0);
    if (nil_it.src) pq_release(&nil_it);
    settle();
    int nil_nev = atomic_load(&g_qev_n);
    int nil_no_dr_calls = (nil_gen == 0 && nil_nev == 1 && g_qev[0].kind == QEV_COMMIT);
    for (int i = 0; i < nil_nev; i++) {
        if (g_qev[i].kind == QEV_WAIT_DR || g_qev[i].kind == QEV_SIGNAL_DR) nil_no_dr_calls = 0;
    }
    fg_trim(3, g_fence);
    int trim_clean = (g_fg_out == nil && g_fg_alloc[0] == nil && g_fg_alloc[1] == nil && g_fg_alloc[2] == nil &&
                      g_fg_cb[0] == nil && g_fg_cb[1] == nil && g_fg_cb[2] == nil &&
                      g_fg_pres_alloc[0] == nil && g_fg_pres_alloc[1] == nil && g_fg_pres_alloc[2] == nil &&
                      g_fg_pres_cb[0] == nil && g_fg_pres_cb[1] == nil && g_fg_pres_cb[2] == nil &&
                      g_pq_inflight == 0 && !gpu_gone());
    printf("Test (2c) headless dr==nil + fg_trim(3): gen=%d events=%d no_dr_calls=%d trim_clean=%d\n", nil_gen, nil_nev, nil_no_dr_calls, trim_clean);
    CHECK(nil_no_dr_calls && trim_clean,
          "Test 2c: headless dr==nil never touches dr and fg_trim(3) cleanly releases both early_cb and pres_cb rings");

    // Test 3: M4 Max GPU microbenchmarks (1080p -> 4K)
    if (pso_coarse_ref && pso_refine_ref && at) {
        fg_me_init();
        run_gpu_microbenchmarks(pso_coarse_ref, pso_refine_ref, at);
    }

    printf("t_w43_framegen_l1_early_cb (encoding thread %s): %d checks, %d failed\n", rec_on() ? "on" : "off", checks, failed);
    return failed != 0;
}}
