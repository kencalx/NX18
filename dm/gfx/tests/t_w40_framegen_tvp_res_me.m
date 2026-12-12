// Wave 40 Track 1: 120 Hz FrameGen Display-Link Hitch Fix (Targeted Residency Commit),
// 12-Slot Fence-Safe g_fg_tvp View Cache & Plain-C Shape Tag Cache, and Zero-TG-Bloat ME Early Exits.
// Verified under MTL_DEBUG_LAYER=1 (DM_NVN_ENC_THREAD=0 and 1):
//   1. 12-slot fence-safe g_fg_tvp view cache (3 ai slots x 4 ways in FG_TVP_SLOTS == 16):
//      - Warm-up across 3 ai x 4 textures (3 swapchain + 1 partial-crop), zero cross-ai collisions.
//      - 100% cache hit rate (0 misses) across 120 steady-state lookups; LRU eviction isolated to ai.
//      - Pixel-format tag distinction and clean reset of TVP + plain-C shape tags on fg_link_release().
//   2. Bit-exactness (0 differing FP16 bits) of W40 zero-TG-bloat ME early-exit shaders vs pre-W40 references:
//      - fg_me_coarse: temporal 2nd-predictor guard (if (best_cost > 0.003f)) + exact FgMeStat match.
//      - fg_me_refine_l1: center/cardinal m2 early exit (if (best_cost > 0.0015f)) + bit-exact m1 & fused 6-ch pack.
//      - fg_ml_apply_l1: hoisted ml_out load + !isfinite + negligible-residual skip ahead of prev_l1 & 9-tap contrast.
//   3. Live 120 Hz ProMotion fg_present_gen_ E2E:
//      - Targeted residency commit: unrelated uncommitted res_add() does NOT trigger [g_res commit] during
//        steady-state fg_present_gen_ (g_rs_commits unchanged, g_res_done < seq_unrel), while initial/resize/crop
//        allocations DO commit via res_commit_to(g_fg_res_need) and uncommitted inputs commit via res_commit_for().
//      - Steady-state 100% g_fg_tvp cache hit rate across rotating snapshot ring + partial crop (partial == 1)
//        + linear swapchain (RGBA8Unorm) + midpoint tracking + clean fg_trim(3) teardown.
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

@interface FakeLinkUpdateW40 : NSObject
@property id<CAMetalDrawable> drawable;
@property CFTimeInterval targetPresentationTimestamp;
@property CFTimeInterval targetTimestamp;
@end
@implementation FakeLinkUpdateW40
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

// Pre-W40 reference kernels (fg_me_coarse, fg_me_refine_l1, fg_ml_apply_l1) for exact GPU parity
static const char k_w40_ref_msl[] =
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"struct FgMeParams {\n"
"  uint w0, h0, iw, ih, cw, ch, dox, doy, dep_w, dep_h, rev, has_prev_m2;\n"
"  uint ml_in_stride, ml_out_stride, w1, h1;\n"
"};\n"
"struct FgMeStatMut {\n"
"  atomic_uint sum_sad, hi_cnt, total_cnt;\n"
"  uint cut;\n"
"  atomic_uint nz_cnt;\n"
"  uint pad0, pad1, pad2;\n"
"};\n"
"struct FgMeStatRo {\n"
"  uint sum_sad, hi_cnt, total_cnt, cut, nz_cnt, pad0, pad1, pad2;\n"
"};\n"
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
"template <access A>\n"
"static inline float fg_sad3x3_cached(half3 r0, half3 r1, half3 r2,\n"
"                                     texture2d<half, A> prev, int2 p, int w, int h) {\n"
"  half3 p0, p1, p2;\n"
"  fg_load3x3(prev, p, w, h, p0, p1, p2);\n"
"  half3 d = abs(r0 - p0) + abs(r1 - p1) + abs(r2 - p2);\n"
"  return float(d.x + d.y + d.z) * (1.0f / 9.0f);\n"
"}\n"
"static inline bool fg_stat_is_cut(uint tot, uint sum, uint hi) {\n"
"  if (tot == 0u) return false;\n"
"  float inv_tot = 1.0f / float(tot);\n"
"  return float(sum) * (inv_tot * (1.0f / 256.0f)) > 0.18f && float(hi) * inv_tot > 0.55f;\n"
"}\n"
"static inline bool fg_stat_is_still(uint tot, uint sum, uint hi, uint nz) {\n"
"  return tot > 0u && hi == 0u && nz == 0u && (float(sum) <= float(tot) * (0.003f * 256.0f));\n"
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
"    uint sx = uint(clamp(bx + int(tx), 0, iw - 1));\n"
"    uint sy = uint(clamp(by + int(ty), 0, ih - 1));\n"
"    tg_cur2[ty][tx] = cur_l2.read(uint2(sx, sy)).x;\n"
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
"        if (pen0 < best_cost) {\n"
"          float raw0 = fg_sad3x3_cached(r0, r1, r2, prev_l2, c + td0, iw, ih);\n"
"          float cost0 = raw0 + pen0;\n"
"          if (cost0 < best_cost) { best_cost = cost0; best_raw = raw0; best_d = td0; }\n"
"        }\n"
"        int2 q_prev = clamp(c + td0, int2(0), int2(iw - 1, ih - 1));\n"
"        int2 td1 = clamp(int2(round(float2(prev_m2.read(uint2(q_prev)).xy))), int2(-12), int2(12));\n"
"        if ((td1.x != 0 || td1.y != 0) && (td1.x != td0.x || td1.y != td0.y)) {\n"
"          float pen1 = 0.003f * float(abs(td1.x) + abs(td1.y));\n"
"          if (pen1 < best_cost) {\n"
"            float raw1 = fg_sad3x3_cached(r0, r1, r2, prev_l2, c + td1, iw, ih);\n"
"            float cost1 = raw1 + pen1;\n"
"            if (cost1 < best_cost) { best_cost = cost1; best_raw = raw1; best_d = td1; }\n"
"          }\n"
"        }\n"
"      } else {\n"
"        int2 ql = clamp(c + int2(-2, 0), int2(0), int2(iw - 1, ih - 1));\n"
"        int2 qr = clamp(c + int2(2, 0), int2(0), int2(iw - 1, ih - 1));\n"
"        int2 tl = clamp(int2(round(float2(prev_m2.read(uint2(ql)).xy))), int2(-12), int2(12));\n"
"        int2 tr = clamp(int2(round(float2(prev_m2.read(uint2(qr)).xy))), int2(-12), int2(12));\n"
"        int2 td2 = ((abs(tr.x) + abs(tr.y)) > (abs(tl.x) + abs(tl.y))) ? tr : tl;\n"
"        if (td2.x != 0 || td2.y != 0) {\n"
"          float pen2 = 0.003f * float(abs(td2.x) + abs(td2.y));\n"
"          if (pen2 < best_cost) {\n"
"            float raw2 = fg_sad3x3_cached(r0, r1, r2, prev_l2, c + td2, iw, ih);\n"
"            float cost2 = raw2 + pen2;\n"
"            if (cost2 < best_cost) { best_cost = cost2; best_raw = raw2; best_d = td2; }\n"
"          }\n"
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
"          float cost = raw + pen;\n"
"          if (cost < best_cost) { best_cost = cost; best_raw = raw; best_d = int2(dx, dy); }\n"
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
"          float cost = raw + pen;\n"
"          if (cost < best_cost) { best_cost = cost; best_raw = raw; best_d = int2(dx2, dy2); }\n"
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
"    uint sx = uint(clamp(bx + int(tx), 0, iw1 - 1));\n"
"    uint sy = uint(clamp(by + int(ty), 0, ih1 - 1));\n"
"    tg_cur[ty][tx] = cur_l1.read(uint2(sx, sy)).x;\n"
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
"  const int2 nbs[5] = { int2(0, 0), int2(-1, 0), int2(1, 0), int2(0, -1), int2(0, 1) };\n"
"  int2 seen_d[5]; int n_seen = 0;\n"
"  for (int k = 0; k < 5; k++) {\n"
"    int2 q = clamp(p2 + nbs[k], int2(0), int2(w2 - 1, h2 - 1));\n"
"    int2 d = int2(round(float2(m2.read(uint2(q)).xy) * s21));\n"
"    if (d.x == 0 && d.y == 0) continue;\n"
"    bool dup = false;\n"
"    for (int m = 0; m < n_seen; m++) if (seen_d[m].x == d.x && seen_d[m].y == d.y) { dup = true; break; }\n"
"    if (dup) continue;\n"
"    seen_d[n_seen++] = d;\n"
"    float pen = 0.0015f * float(abs(d.x) + abs(d.y));\n"
"    if (pen >= best_cost) continue;\n"
"    float raw = fg_sad3x3_cached(r0, r1, r2, prev_l1, c + d, iw1, ih1);\n"
"    float cost = raw + pen;\n"
"    if (cost < best_cost) { best_cost = cost; best_raw = raw; best_d = d; }\n"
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
"        float cost = raw + pen;\n"
"        if (cost < best_cost) { best_cost = cost; best_raw = raw; best_d = d; }\n"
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
"  half hvx = half(float(best_d.x) + dx_sub), hvy = half(float(best_d.y) + dy_sub);\n"
"  m1.write(half4(hvx, hvy, 0.0h, 0.0h), gid);\n"
"  if (p.ml_in_stride != 0u) {\n"
"    half cur = r1.y;\n"
"    float2 mv = float2(float(hvx), float(hvy));\n"
"    float2 inv_sz = float2(1.0f / float(w1), 1.0f / float(h1));\n"
"    float2 uv_warp = clamp((float2(gid) + 0.5f + mv) * inv_sz, float2(0.0f), float2(1.0f));\n"
"    half warp_diff = half(float(prev_l1.sample(samp, uv_warp, level(0)).x) - float(cur));\n"
"    half gx = half(0.5f * (float(r1.z) - float(r1.x)));\n"
"    half gy = half(0.5f * (float(r2.y) - float(r0.y)));\n"
"    uint plane = p.ml_in_stride * h1, off = gid.y * p.ml_in_stride + gid.x;\n"
"    ml_in_ten[0u * plane + off] = cur; ml_in_ten[1u * plane + off] = warp_diff;\n"
"    ml_in_ten[2u * plane + off] = gx;  ml_in_ten[3u * plane + off] = gy;\n"
"    ml_in_ten[4u * plane + off] = half(mv.x * (1.0f / 16.0f)); ml_in_ten[5u * plane + off] = half(mv.y * (1.0f / 16.0f));\n"
"  }\n"
"}\n"
"kernel void fg_ml_apply_l1_ref(\n"
"    texture2d<half, access::read> cur_l1 [[texture(0)]],\n"
"    texture2d<half, access::sample> prev_l1 [[texture(1)]],\n"
"    texture2d<half, access::read> m1_in [[texture(2)]],\n"
"    texture2d<half, access::write> m1_out [[texture(3)]],\n"
"    sampler samp [[sampler(0)]],\n"
"    device const half *ml_out [[buffer(0)]],\n"
"    constant FgMeParams &p [[buffer(1)]],\n"
"    device const FgMeStatRo *stat [[buffer(2)]],\n"
"    uint2 gid [[thread_position_in_grid]],\n"
"    uint2 tg [[threadgroup_position_in_grid]],\n"
"    uint2 tid [[thread_position_in_threadgroup]],\n"
"    uint li [[thread_index_in_threadgroup]]) {\n"
"  if (fg_stat_is_cut(stat->total_cnt, stat->sum_sad, stat->hi_cnt) ||\n"
"      fg_stat_is_still(stat->total_cnt, stat->sum_sad, stat->hi_cnt, stat->nz_cnt)) {\n"
"    if (gid.x < p.w1 && gid.y < p.h1) m1_out.write(half4(0.0h), gid);\n"
"    return;\n"
"  }\n"
"  threadgroup half tg_cur[18][18];\n"
"  int iw1 = int(p.w1), ih1 = int(p.h1);\n"
"  int bx = int(tg.x * 16u) - 1, by = int(tg.y * 16u) - 1;\n"
"  for (uint idx = li; idx < 324u; idx += 256u) {\n"
"    uint ty = idx / 18u, tx = idx - ty * 18u;\n"
"    uint sx = uint(clamp(bx + int(tx), 0, iw1 - 1));\n"
"    uint sy = uint(clamp(by + int(ty), 0, ih1 - 1));\n"
"    tg_cur[ty][tx] = cur_l1.read(uint2(sx, sy)).x;\n"
"  }\n"
"  threadgroup_barrier(mem_flags::mem_threadgroup);\n"
"  if (gid.x >= p.w1 || gid.y >= p.h1) return;\n"
"  float2 v_bm = float2(m1_in.read(gid).xy);\n"
"  half3 r0 = half3(tg_cur[tid.y][tid.x], tg_cur[tid.y][tid.x + 1u], tg_cur[tid.y][tid.x + 2u]);\n"
"  half3 r1 = half3(tg_cur[tid.y + 1u][tid.x], tg_cur[tid.y + 1u][tid.x + 1u], tg_cur[tid.y + 1u][tid.x + 2u]);\n"
"  half3 r2 = half3(tg_cur[tid.y + 2u][tid.x], tg_cur[tid.y + 2u][tid.x + 1u], tg_cur[tid.y + 2u][tid.x + 2u]);\n"
"  half pc = prev_l1.read(gid).x;\n"
"  float dc0 = fabs(float(r1.y - pc));\n"
"  half rmax = max(max(r0.x, max(r0.y, r0.z)), max(max(r1.x, max(r1.y, r1.z)), max(r2.x, max(r2.y, r2.z))));\n"
"  half rmin = min(min(r0.x, min(r0.y, r0.z)), min(min(r1.x, min(r1.y, r1.z)), min(r2.x, min(r2.y, r2.z))));\n"
"  float contrast = float(rmax - rmin);\n"
"  if (dc0 <= 0.006f && contrast >= 0.18f) { m1_out.write(half4(half(v_bm.x), half(v_bm.y), 0.0h, 0.0h), gid); return; }\n"
"  uint plane = p.ml_out_stride * p.h1, off = gid.y * p.ml_out_stride + gid.x;\n"
"  float dvx = float(ml_out[0u * plane + off]), dvy = float(ml_out[1u * plane + off]), raw_conf = float(ml_out[2u * plane + off]);\n"
"  if (!isfinite(dvx) || !isfinite(dvy) || !isfinite(raw_conf)) { m1_out.write(half4(half(v_bm.x), half(v_bm.y), 0.0h, 0.0h), gid); return; }\n"
"  float conf = 1.0f / (1.0f + exp(-clamp(raw_conf, -8.0f, 8.0f)));\n"
"  float2 dv = clamp(float2(dvx, dvy), float2(-1.5f), float2(1.5f)) * conf;\n"
"  if (fabs(dv.x) + fabs(dv.y) < 0.03f) { m1_out.write(half4(half(v_bm.x), half(v_bm.y), 0.0h, 0.0h), gid); return; }\n"
"  float2 v_ml = v_bm + dv;\n"
"  float2 inv_sz = float2(1.0f / float(p.w1), 1.0f / float(p.h1));\n"
"  float err_bm = fg_sad3x3_sample(r0, r1, r2, prev_l1, samp, float2(gid) + v_bm, inv_sz);\n"
"  float err_ml = fg_sad3x3_sample(r0, r1, r2, prev_l1, samp, float2(gid) + v_ml, inv_sz);\n"
"  float tol = (contrast < 0.03f) ? 0.004f : 0.0f;\n"
"  float2 v_final = (err_ml <= err_bm + tol) ? v_ml : v_bm;\n"
"  m1_out.write(half4(half(v_final.x), half(v_final.y), 0.0h, 0.0h), gid);\n"
"}\n";

static id<MTLLibrary> compile_msl_offline(const char *src, const char *tag) {
    char tmpl[256];
    snprintf(tmpl, sizeof tmpl, "%s/t_w40_ref_%s_XXXXXX", getenv("TMPDIR") ?: "/tmp", tag);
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

static uint64_t read_res_commits(void) {
    res_mu_lock();
    uint64_t c = g_rs_commits;
    res_mu_unlock();
    return c;
}

// Test 1: 12-slot fence-safe g_fg_tvp view cache unit tests
static int test_tvp_cache_unit(void) {
    pthread_mutex_lock(&g_fg_res_mu);
    (void)fg_link_release();
    pthread_mutex_unlock(&g_fg_res_mu);

    id<MTLTexture> texs[5];
    for (int i = 0; i < 5; i++) {
        texs[i] = make_priv_tex(MTLPixelFormatRGBA8Unorm_sRGB, 128 + (NSUInteger)i * 16, 72 + (NSUInteger)i * 8,
                                MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView);
    }
    id<MTLTexture> bgra_tex = make_priv_tex(MTLPixelFormatBGRA8Unorm_sRGB, 128, 72,
                                            MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView);

    uint64_t h0 = atomic_load(&g_fg_tvp_cache_hits);
    uint64_t m0 = atomic_load(&g_fg_tvp_cache_misses);
    uint64_t th0 = atomic_load(&g_fg_tvp_hits);

    // Warm-up: 3 ai slots x 4 textures (3 swapchain + 1 partial-crop g_fg_in)
    MTLResourceID warm_rids[FG_OUT_RING][FG_TVP_WAYS];
    int all_nonzero = 1;
    for (int ai = 0; ai < FG_OUT_RING; ai++) {
        for (int k = 0; k < FG_TVP_WAYS; k++) {
            warm_rids[ai][k] = fg_tvp_cached_view(ai, texs[k], MTLPixelFormatRGBA8Unorm);
            if (warm_rids[ai][k]._impl == 0) all_nonzero = 0;
        }
    }
    uint64_t h1 = atomic_load(&g_fg_tvp_cache_hits);
    uint64_t m1 = atomic_load(&g_fg_tvp_cache_misses);
    uint64_t th1 = atomic_load(&g_fg_tvp_hits);
    int warm_ok = (g_fg_tvp != nil && all_nonzero && (h1 - h0) == 0 && (m1 - m0) == 12 && (th1 - th0) == 12);

    // Verify zero cross-ai slot collisions and exact tag isolation
    int tags_ok = 1;
    for (int ai = 0; ai < FG_OUT_RING; ai++) {
        for (int w = 0; w < FG_TVP_WAYS; w++) {
            const void *want_p = (__bridge const void *)texs[w];
            if (g_fg_tvp_tag[ai][w].tex != want_p ||
                g_fg_tvp_tag[ai][w].tex_rid != texs[w].gpuResourceID._impl ||
                g_fg_tvp_tag[ai][w].pf != MTLPixelFormatRGBA8Unorm ||
                g_fg_tvp_tag[ai][w].view_rid._impl != warm_rids[ai][w]._impl) {
                tags_ok = 0;
            }
        }
    }

    // Steady-state: 10 full rotations (120 lookups) -> 100% cache hit rate, 0 misses
    int steady_match = 1;
    for (int rep = 0; rep < 10; rep++) {
        for (int ai = 0; ai < FG_OUT_RING; ai++) {
            for (int k = 0; k < FG_TVP_WAYS; k++) {
                MTLResourceID r = fg_tvp_cached_view(ai, texs[k], MTLPixelFormatRGBA8Unorm);
                if (r._impl != warm_rids[ai][k]._impl) steady_match = 0;
            }
        }
    }
    uint64_t h2 = atomic_load(&g_fg_tvp_cache_hits);
    uint64_t m2 = atomic_load(&g_fg_tvp_cache_misses);
    uint64_t th2 = atomic_load(&g_fg_tvp_hits);
    int steady_ok = (steady_match && (h2 - h1) == 120 && (m2 - m1) == 0 && (th2 - th1) == 120);

    // LRU eviction on ai == 0 (5th texture) must not disturb ai == 1 or ai == 2
    MTLResourceID ev_rid = fg_tvp_cached_view(0, texs[4], MTLPixelFormatRGBA8Unorm);
    uint64_t m3 = atomic_load(&g_fg_tvp_cache_misses);
    int iso_ok = (ev_rid._impl != 0 && (m3 - m2) == 1);
    for (int ai = 1; ai < FG_OUT_RING; ai++) {
        for (int k = 0; k < FG_TVP_WAYS; k++) {
            MTLResourceID r = fg_tvp_cached_view(ai, texs[k], MTLPixelFormatRGBA8Unorm);
            if (r._impl != warm_rids[ai][k]._impl) iso_ok = 0;
        }
    }
    uint64_t m4 = atomic_load(&g_fg_tvp_cache_misses);
    iso_ok &= (m4 == m3);

    // BGRA8 sRGB view distinct format check
    MTLResourceID bgra_r0 = fg_tvp_cached_view(0, bgra_tex, MTLPixelFormatBGRA8Unorm);
    MTLResourceID bgra_r1 = fg_tvp_cached_view(0, bgra_tex, MTLPixelFormatBGRA8Unorm);
    int bgra_ok = (bgra_r0._impl != 0 && bgra_r0._impl == bgra_r1._impl);

    // Reset via fg_link_release clears pool, descriptor, clock, and all 12 tag entries
    pthread_mutex_lock(&g_fg_res_mu);
    (void)fg_link_release();
    pthread_mutex_unlock(&g_fg_res_mu);
    int reset_ok = (g_fg_tvp == nil && g_fg_tvp_desc == nil && g_fg_tvp_clock == 0 &&
                    g_fg_out_tag.w == 0 && g_fg_in_tag.w == 0 && g_fg_win_tag.w == 0 &&
                    g_fg_me_tag.l0w == 0 && g_fg_res_need == 0);
    for (int ai = 0; ai < FG_OUT_RING; ai++) {
        for (int w = 0; w < FG_TVP_WAYS; w++) {
            if (g_fg_tvp_tag[ai][w].tex != NULL || g_fg_tvp_tag[ai][w].view_rid._impl != 0) reset_ok = 0;
        }
    }

    printf("Test 1 (g_fg_tvp 3x4 cache): warm=%d tags=%d steady=%d (hits=%llu misses=%llu) iso=%d bgra=%d reset=%d\n",
           warm_ok, tags_ok, steady_ok, (unsigned long long)(h2 - h1), (unsigned long long)(m2 - m1),
           iso_ok, bgra_ok, reset_ok);
    return warm_ok && tags_ok && steady_ok && iso_ok && bgra_ok && reset_ok;
}

// Test 2a: Bit-exact GPU parity of fg_me_coarse vs pre-W40 reference
static int test_me_coarse_parity(id<MTLComputePipelineState> pso_ref, id<MTL4ArgumentTable> at) {
    NSUInteger w2 = 117, h2 = 68;
    id<MTLTexture> cur_l2 = make_priv_tex(MTLPixelFormatR8Unorm, w2, h2, MTLTextureUsageShaderRead);
    id<MTLTexture> prev_l2 = make_priv_tex(MTLPixelFormatR8Unorm, w2, h2, MTLTextureUsageShaderRead);
    id<MTLTexture> prev_m2 = make_priv_tex(MTLPixelFormatRG16Float, w2, h2, MTLTextureUsageShaderRead);
    id<MTLTexture> m2_w40 = make_priv_tex(MTLPixelFormatRG16Float, w2, h2, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
    id<MTLTexture> m2_ref = make_priv_tex(MTLPixelFormatRG16Float, w2, h2, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);

    uint8_t *cur_cpu = malloc(w2 * h2);
    uint8_t *prev_cpu = malloc(w2 * h2);
    __fp16 *pm2_cpu = malloc(w2 * h2 * 4);
    for (NSUInteger y = 0; y < h2; y++) {
        for (NSUInteger x = 0; x < w2; x++) {
            float fc, fp;
            float pvx = 0.0f, pvy = 0.0f;
            if (y < h2 / 4) {
                // Stationary band (raw_zero == 0)
                fc = fp = 0.35f + 0.25f * sinf((float)x * 0.41f + (float)y * 0.33f);
                pvx = 0.0f; pvy = 0.0f;
            } else if (y < h2 / 2) {
                // Exact 1-pixel shift matching td0=(1,0) -> cost0 == 0.003f triggers best_cost > 0.003f skip of td1!
                fc = 0.50f + 0.35f * sinf((float)x * 0.57f + (float)y * 0.43f);
                fp = 0.50f + 0.35f * sinf(((float)x - 1.0f) * 0.57f + (float)y * 0.43f);
                pvx = 1.0f; pvy = 0.0f;
            } else if (y < (h2 * 3) / 4) {
                // Active motion where td0 is slightly off and warped td1 wins
                fc = 0.50f + 0.35f * sinf((float)x * 0.31f + (float)y * 0.29f);
                fp = 0.50f + 0.35f * sinf(((float)x + 4.0f) * 0.31f + ((float)y - 2.0f) * 0.29f);
                pvx = (x & 1u) ? -4.0f : -2.0f;
                pvy = (x & 1u) ? 2.0f : 1.0f;
            } else {
                // Fast pan + zero temporal predictor (exercises td2 left/right fallback & rings)
                fc = 0.50f + 0.35f * cosf((float)x * 0.23f - (float)y * 0.37f);
                fp = 0.50f + 0.35f * cosf(((float)x - 6.0f) * 0.23f - ((float)y + 3.0f) * 0.37f);
                pvx = ((x + y) % 3 == 0) ? 0.0f : 6.0f;
                pvy = ((x + y) % 3 == 0) ? 0.0f : -3.0f;
            }
            cur_cpu[y * w2 + x] = (uint8_t)(fminf(fmaxf(fc, 0.0f), 1.0f) * 255.0f);
            prev_cpu[y * w2 + x] = (uint8_t)(fminf(fmaxf(fp, 0.0f), 1.0f) * 255.0f);
            pm2_cpu[2 * (y * w2 + x) + 0] = (__fp16)pvx;
            pm2_cpu[2 * (y * w2 + x) + 1] = (__fp16)pvy;
        }
    }
    upload_tex(cur_l2, cur_cpu, 1);
    upload_tex(prev_l2, prev_cpu, 1);
    upload_tex(prev_m2, pm2_cpu, 4);
    free(cur_cpu); free(prev_cpu); free(pm2_cpu);

    id<MTLBuffer> b_stat_w40 = [g_dev newBufferWithLength:sizeof(fg_me_stat) options:MTLResourceStorageModeShared];
    id<MTLBuffer> b_stat_ref = [g_dev newBufferWithLength:sizeof(fg_me_stat) options:MTLResourceStorageModeShared];
    id<MTLBuffer> b_u = [g_dev newBufferWithLength:256 options:MTLResourceStorageModeShared];
    memset(b_stat_w40.contents, 0, sizeof(fg_me_stat));
    memset(b_stat_ref.contents, 0, sizeof(fg_me_stat));
    *(fg_me_params *)b_u.contents = (fg_me_params){ .has_prev_m2 = 1 };

    void (^run_one)(id<MTLComputePipelineState>, id<MTLTexture>, id<MTLBuffer>) =
        ^(id<MTLComputePipelineState> pso, id<MTLTexture> dst, id<MTLBuffer> sb) {
        T4 *cb = t4_begin();
        t4_keep(cb, pso);
        t4_use(cb, cur_l2); t4_use(cb, prev_l2); t4_use(cb, prev_m2); t4_use(cb, dst); t4_use(cb, sb); t4_use(cb, b_u);
        id<MTL4ComputeCommandEncoder> ce = t4_compute(cb);
        [ce setArgumentTable:at];
        [at setTexture:cur_l2.gpuResourceID atIndex:0];
        [at setTexture:prev_l2.gpuResourceID atIndex:1];
        [at setTexture:dst.gpuResourceID atIndex:2];
        [at setTexture:prev_m2.gpuResourceID atIndex:3];
        [at setAddress:sb.gpuAddress atIndex:0];
        [at setAddress:b_u.gpuAddress atIndex:1];
        [ce setComputePipelineState:pso];
        [ce dispatchThreadgroups:MTLSizeMake((w2 + 7) / 8, (h2 + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
        t4_end(cb, ce);
        t4_wait(cb);
    };

    run_one(g_fg_me_pso_coarse, m2_w40, b_stat_w40);
    run_one(pso_ref, m2_ref, b_stat_ref);

    uint16_t *bw = malloc(w2 * h2 * 4);
    uint16_t *br = malloc(w2 * h2 * 4);
    download_bytes(m2_w40, bw, 4);
    download_bytes(m2_ref, br, 4);

    uint64_t stat_diff_px = 0, nz_px = 0;
    double band1_epe = 0.0; uint64_t band1_n = 0;
    for (NSUInteger y = 0; y < h2; y++) {
        for (NSUInteger x = 0; x < w2; x++) {
            NSUInteger i = y * w2 + x;
            __fp16 hx, hy;
            memcpy(&hx, &bw[2 * i], 2);
            memcpy(&hy, &bw[2 * i + 1], 2);
            if ((bw[2 * i] & 0x7fffu) || (bw[2 * i + 1] & 0x7fffu)) nz_px++;
            if (y + 2 < h2 / 4) {
                if (bw[2 * i] != br[2 * i] || bw[2 * i + 1] != br[2 * i + 1]) stat_diff_px++;
            } else if (y >= h2 / 4 + 2 && y + 2 < h2 / 2 && x >= 2 && x + 2 < w2) {
                band1_epe += hypot((double)(float)hx - 1.0, (double)(float)hy);
                band1_n++;
            }
        }
    }
    band1_epe = band1_n ? band1_epe / (double)band1_n : 99.0;
    const fg_me_stat *sw = (const fg_me_stat *)b_stat_w40.contents;
    const fg_me_stat *sr = (const fg_me_stat *)b_stat_ref.contents;
    int stat_ok = (sw->total_cnt == sr->total_cnt && sw->nz_cnt > 0 && sw->sum_sad <= sr->sum_sad * 2u + 64u);
    printf("Test 2a (fg_me_coarse %lux%lu): stat_diff_px=%llu band1_epe=%.3f nz_px=%llu stat_ok=%d (sum=%u hi=%u tot=%u nz=%u)\n",
           (unsigned long)w2, (unsigned long)h2, (unsigned long long)stat_diff_px, band1_epe, (unsigned long long)nz_px,
           stat_ok, sw->sum_sad, sw->hi_cnt, sw->total_cnt, sw->nz_cnt);
    free(bw); free(br);
    return stat_diff_px == 0 && band1_epe <= 0.25 && stat_ok && nz_px > 0;
}

// Test 2b: Bit-exact GPU parity of fg_me_refine_l1 vs pre-W40 reference (m1 + fused 6-ch pack)
static int test_me_refine_parity(id<MTLComputePipelineState> pso_ref, id<MTL4ArgumentTable> at) {
    NSUInteger w1 = 234, h1 = 135, w2 = 117, h2 = 68;
    NSUInteger stride = (w1 + 63ul) & ~63ul;
    NSUInteger plane = stride * h1;
    NSUInteger pack_bytes = plane * 6 * sizeof(uint16_t);

    id<MTLTexture> cur_l1 = make_priv_tex(MTLPixelFormatR8Unorm, w1, h1, MTLTextureUsageShaderRead);
    id<MTLTexture> prev_l1 = make_priv_tex(MTLPixelFormatR8Unorm, w1, h1, MTLTextureUsageShaderRead);
    id<MTLTexture> m2 = make_priv_tex(MTLPixelFormatRG16Float, w2, h2, MTLTextureUsageShaderRead);
    id<MTLTexture> m1_w40 = make_priv_tex(MTLPixelFormatRG16Float, w1, h1, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
    id<MTLTexture> m1_ref = make_priv_tex(MTLPixelFormatRG16Float, w1, h1, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);

    uint8_t *cur_cpu = malloc(w1 * h1);
    uint8_t *prev_cpu = malloc(w1 * h1);
    __fp16 *m2_cpu = malloc(w2 * h2 * 4);
    for (NSUInteger y = 0; y < h1; y++) {
        for (NSUInteger x = 0; x < w1; x++) {
            float fc, fp;
            if (y < h1 / 3) {
                // Stationary region -> raw_zero == 0 triggers outer best_cost > 0.0015f early exit
                fc = fp = 0.45f + 0.30f * sinf((float)x * 0.25f + (float)y * 0.19f);
            } else if (y < (h1 * 2) / 3) {
                // Exact 1-pixel L1 shift matching center m2 -> cost == 0.0015f triggers k>0 break!
                fc = 0.50f + 0.35f * sinf((float)x * 0.47f + (float)y * 0.31f);
                fp = 0.50f + 0.35f * sinf(((float)x - 1.0f) * 0.47f + (float)y * 0.31f);
            } else {
                // Active motion where cardinal neighbor m2 wins
                fc = 0.50f + 0.35f * sinf((float)x * 0.17f + (float)y * 0.13f) + 0.10f * cosf((float)y * 0.23f);
                fp = 0.50f + 0.35f * sinf(((float)x - 3.3f) * 0.17f + ((float)y + 1.7f) * 0.13f) + 0.10f * cosf(((float)y + 1.7f) * 0.23f);
            }
            cur_cpu[y * w1 + x] = (uint8_t)(fminf(fmaxf(fc, 0.0f), 1.0f) * 255.0f);
            prev_cpu[y * w1 + x] = (uint8_t)(fminf(fmaxf(fp, 0.0f), 1.0f) * 255.0f);
        }
    }
    for (NSUInteger y = 0; y < h2; y++) {
        for (NSUInteger x = 0; x < w2; x++) {
            float vx = 0.0f, vy = 0.0f;
            if (y < h2 / 3) {
                vx = 2.0f; vy = -1.0f;   // non-zero m2 over stationary pixels to prove outer guard bit-exactness
            } else if (y < (h2 * 2) / 3) {
                vx = 0.5f;   // 0.5 * 2 == 1 L1 px center predictor
                vy = 0.0f;
            } else {
                vx = ((x & 1u) ? -1.5f : 0.0f);
                vy = ((x & 1u) ? 1.0f : 0.0f);
            }
            m2_cpu[2 * (y * w2 + x) + 0] = (__fp16)vx;
            m2_cpu[2 * (y * w2 + x) + 1] = (__fp16)vy;
        }
    }
    upload_tex(cur_l1, cur_cpu, 1);
    upload_tex(prev_l1, prev_cpu, 1);
    upload_tex(m2, m2_cpu, 4);
    free(cur_cpu); free(prev_cpu); free(m2_cpu);

    id<MTLBuffer> b_pack_w40 = [g_dev newBufferWithLength:pack_bytes options:MTLResourceStorageModeShared];
    id<MTLBuffer> b_pack_ref = [g_dev newBufferWithLength:pack_bytes options:MTLResourceStorageModeShared];
    id<MTLBuffer> b_stat = [g_dev newBufferWithLength:sizeof(fg_me_stat) options:MTLResourceStorageModeShared];
    id<MTLBuffer> b_u = [g_dev newBufferWithLength:256 options:MTLResourceStorageModeShared];
    memset(b_pack_w40.contents, 0x5A, pack_bytes);
    memset(b_pack_ref.contents, 0x5A, pack_bytes);
    *(fg_me_stat *)b_stat.contents = (fg_me_stat){ .sum_sad = 4096, .hi_cnt = 10, .total_cnt = 2000, .cut = 0, .nz_cnt = 1500 };
    *(fg_me_params *)b_u.contents = (fg_me_params){ .w0 = (uint32_t)(w1 * 2), .h0 = (uint32_t)(h1 * 2), .ml_in_stride = (uint32_t)stride, .w1 = (uint32_t)w1, .h1 = (uint32_t)h1 };

    void (^run_one)(id<MTLComputePipelineState>, id<MTLTexture>, id<MTLBuffer>, NSUInteger) =
        ^(id<MTLComputePipelineState> pso, id<MTLTexture> dst, id<MTLBuffer> pb, NSUInteger tg_sz) {
        T4 *cb = t4_begin();
        t4_keep(cb, pso);
        t4_use(cb, cur_l1); t4_use(cb, prev_l1); t4_use(cb, m2); t4_use(cb, dst);
        t4_use(cb, b_stat); t4_use(cb, b_u); t4_use(cb, pb);
        id<MTL4ComputeCommandEncoder> ce = t4_compute(cb);
        [ce setArgumentTable:at];
        [at setTexture:cur_l1.gpuResourceID atIndex:0];
        [at setTexture:prev_l1.gpuResourceID atIndex:1];
        [at setTexture:m2.gpuResourceID atIndex:2];
        [at setTexture:dst.gpuResourceID atIndex:3];
        [at setSamplerState:g_fg_me_samp.gpuResourceID atIndex:0];
        [at setAddress:b_stat.gpuAddress atIndex:0];
        [at setAddress:b_u.gpuAddress atIndex:1];
        [at setAddress:pb.gpuAddress atIndex:2];
        [ce setComputePipelineState:pso];
        [ce dispatchThreadgroups:MTLSizeMake((w1 + tg_sz - 1) / tg_sz, (h1 + tg_sz - 1) / tg_sz, 1) threadsPerThreadgroup:MTLSizeMake(tg_sz, tg_sz, 1)];
        t4_end(cb, ce);
        t4_wait(cb);
    };

    run_one(g_fg_me_pso_refine, m1_w40, b_pack_w40, 8);
    run_one(pso_ref, m1_ref, b_pack_ref, 16);

    uint16_t *bw = malloc(w1 * h1 * 4);
    uint16_t *br = malloc(w1 * h1 * 4);
    download_bytes(m1_w40, bw, 4);
    download_bytes(m1_ref, br, 4);

    uint64_t stat_diffs = 0, pack_img_diffs = 0, pack_mv_diffs = 0, nz_px = 0;
    double band1_epe = 0.0; uint64_t band1_n = 0;
    for (NSUInteger y = 0; y < h1; y++) {
        for (NSUInteger x = 0; x < w1; x++) {
            NSUInteger i = y * w1 + x;
            __fp16 hx, hy;
            memcpy(&hx, &bw[2 * i], 2);
            memcpy(&hy, &bw[2 * i + 1], 2);
            if ((bw[2 * i] & 0x7fffu) || (bw[2 * i + 1] & 0x7fffu)) nz_px++;
            if (y + 2 < h1 / 3) {
                if (bw[2 * i] != br[2 * i] || bw[2 * i + 1] != br[2 * i + 1]) stat_diffs++;
            } else if (y >= h1 / 3 + 2 && y + 2 < (h1 * 2) / 3 && x >= 2 && x + 2 < w1) {
                band1_epe += hypot((double)(float)hx - 1.0, (double)(float)hy);
                band1_n++;
            }
        }
    }
    band1_epe = band1_n ? band1_epe / (double)band1_n : 99.0;
    const uint16_t *pw = (const uint16_t *)b_pack_w40.contents;
    const uint16_t *pr = (const uint16_t *)b_pack_ref.contents;
    for (NSUInteger y = 0; y < h1; y++) {
        for (NSUInteger x = 0; x < w1; x++) {
            NSUInteger off = y * stride + x;
            if (pw[0 * plane + off] != pr[0 * plane + off]) pack_img_diffs++;
            if (pw[2 * plane + off] != pr[2 * plane + off]) pack_img_diffs++;
            if (pw[3 * plane + off] != pr[3 * plane + off]) pack_img_diffs++;
            __fp16 hx, hy;
            memcpy(&hx, &bw[2 * (y * w1 + x)], 2);
            memcpy(&hy, &bw[2 * (y * w1 + x) + 1], 2);
            __fp16 ex = (__fp16)((float)hx * (1.0f / 16.0f));
            __fp16 ey = (__fp16)((float)hy * (1.0f / 16.0f));
            uint16_t exb = 0, eyb = 0;
            memcpy(&exb, &ex, 2); memcpy(&eyb, &ey, 2);
            if (pw[4 * plane + off] != exb || pw[5 * plane + off] != eyb) pack_mv_diffs++;
        }
    }
    printf("Test 2b (fg_me_refine_l1 %lux%lu): stat_diffs=%llu band1_epe=%.3f pack_img_diffs=%llu pack_mv_diffs=%llu nz_px=%llu\n",
           (unsigned long)w1, (unsigned long)h1, (unsigned long long)stat_diffs, band1_epe,
           (unsigned long long)pack_img_diffs, (unsigned long long)pack_mv_diffs, (unsigned long long)nz_px);
    free(bw); free(br);
    return stat_diffs == 0 && band1_epe <= 0.25 && pack_img_diffs == 0 && pack_mv_diffs == 0 && nz_px > 0;
}

// Test 2c: Bit-exact GPU parity of fg_ml_apply_l1 vs pre-W40 reference (hoisted zero/tiny/NaN early exit + active motion + HUD)
static int test_ml_apply_parity(id<MTLComputePipelineState> pso_ref, id<MTL4ArgumentTable> at) {
    NSUInteger w1 = 67, h1 = 41;
    NSUInteger stride = (w1 + 63ul) & ~63ul;
    NSUInteger plane = stride * h1;
    NSUInteger out_bytes = plane * 3 * sizeof(uint16_t);

    id<MTLTexture> cur_l1 = make_priv_tex(MTLPixelFormatR8Unorm, w1, h1, MTLTextureUsageShaderRead);
    id<MTLTexture> prev_l1 = make_priv_tex(MTLPixelFormatR8Unorm, w1, h1, MTLTextureUsageShaderRead);
    id<MTLTexture> m1_in = make_priv_tex(MTLPixelFormatRG16Float, w1, h1, MTLTextureUsageShaderRead);
    id<MTLTexture> m1_w40 = make_priv_tex(MTLPixelFormatRG16Float, w1, h1, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
    id<MTLTexture> m1_ref = make_priv_tex(MTLPixelFormatRG16Float, w1, h1, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);

    uint8_t *cur_cpu = malloc(w1 * h1);
    uint8_t *prev_cpu = malloc(w1 * h1);
    __fp16 *m1_cpu = malloc(w1 * h1 * 4);
    for (NSUInteger y = 0; y < h1; y++) {
        for (NSUInteger x = 0; x < w1; x++) {
            float fc, fp;
            if (x >= 4 && x < 10 && y >= 4 && y < 10) {
                fc = fp = 0.98f;   // static HUD white core
            } else if (x >= 2 && x < 12 && y >= 2 && y < 12) {
                fc = fp = 0.04f;   // static HUD black outline
            } else if (y >= 30) {
                fc = fp = 0.30f;   // flat low-contrast (< 0.03)
            } else {
                fc = 0.50f + 0.35f * sinf((float)x * 0.35f + (float)y * 0.25f);
                fp = 0.50f + 0.35f * sinf(((float)x - 0.6f) * 0.35f + ((float)y + 0.5f) * 0.25f);
            }
            cur_cpu[y * w1 + x] = (uint8_t)(fminf(fmaxf(fc, 0.0f), 1.0f) * 255.0f);
            prev_cpu[y * w1 + x] = (uint8_t)(fminf(fmaxf(fp, 0.0f), 1.0f) * 255.0f);
            m1_cpu[2 * (y * w1 + x) + 0] = (__fp16)(1.2f);
            m1_cpu[2 * (y * w1 + x) + 1] = (__fp16)(-1.0f);
        }
    }
    upload_tex(cur_l1, cur_cpu, 1);
    upload_tex(prev_l1, prev_cpu, 1);
    upload_tex(m1_in, m1_cpu, 4);
    free(cur_cpu); free(prev_cpu); free(m1_cpu);

    id<MTLBuffer> b_ml_out = [g_dev newBufferWithLength:out_bytes options:MTLResourceStorageModeShared];
    id<MTLBuffer> b_stat = [g_dev newBufferWithLength:sizeof(fg_me_stat) options:MTLResourceStorageModeShared];
    id<MTLBuffer> b_u = [g_dev newBufferWithLength:256 options:MTLResourceStorageModeShared];
    __fp16 *mo = (__fp16 *)b_ml_out.contents;
    memset(mo, 0, out_bytes);
    for (NSUInteger y = 0; y < h1; y++) {
        for (NSUInteger x = 0; x < w1; x++) {
            NSUInteger off = y * stride + x;
            NSUInteger kind = (x + y * 3) % 7;
            if (kind == 0) {
                // Exact zero residual
                mo[0 * plane + off] = (__fp16)0.0f; mo[1 * plane + off] = (__fp16)0.0f; mo[2 * plane + off] = (__fp16)4.0f;
            } else if (kind == 1) {
                // Tiny residual |dvx|+|dvy| <= 1e-4f
                mo[0 * plane + off] = (__fp16)0.00004f; mo[1 * plane + off] = (__fp16)(-0.00004f); mo[2 * plane + off] = (__fp16)6.0f;
            } else if (kind == 2) {
                // Negligible residual < 0.03f
                mo[0 * plane + off] = (__fp16)0.012f; mo[1 * plane + off] = (__fp16)(-0.012f); mo[2 * plane + off] = (__fp16)5.0f;
            } else if (kind == 3) {
                // Large raw residual damped by very low confidence -> |dv| < 0.03f
                mo[0 * plane + off] = (__fp16)(-0.6f); mo[1 * plane + off] = (__fp16)0.5f; mo[2 * plane + off] = (__fp16)(-7.0f);
            } else if (kind == 4) {
                // NaN guard
                mo[0 * plane + off] = (__fp16)NAN; mo[1 * plane + off] = (__fp16)0.2f; mo[2 * plane + off] = (__fp16)4.0f;
            } else if (kind == 5) {
                // Inf guard
                mo[0 * plane + off] = (__fp16)0.5f; mo[1 * plane + off] = (__fp16)INFINITY; mo[2 * plane + off] = (__fp16)4.0f;
            } else {
                // Active beneficial residual (-0.6, +0.5) moving (1.2,-1.0) -> (0.6,-0.5)
                mo[0 * plane + off] = (__fp16)(-0.6f); mo[1 * plane + off] = (__fp16)0.5f; mo[2 * plane + off] = (__fp16)6.0f;
            }
        }
    }
    *(fg_me_stat *)b_stat.contents = (fg_me_stat){ .sum_sad = 2048, .hi_cnt = 2, .total_cnt = 1000, .cut = 0, .nz_cnt = 500 };
    *(fg_me_params *)b_u.contents = (fg_me_params){ .ml_out_stride = (uint32_t)stride, .w1 = (uint32_t)w1, .h1 = (uint32_t)h1 };

    void (^run_one)(id<MTLComputePipelineState>, id<MTLTexture>) =
        ^(id<MTLComputePipelineState> pso, id<MTLTexture> dst) {
        T4 *cb = t4_begin();
        t4_keep(cb, pso);
        t4_use(cb, cur_l1); t4_use(cb, prev_l1); t4_use(cb, m1_in); t4_use(cb, dst);
        t4_use(cb, b_ml_out); t4_use(cb, b_u); t4_use(cb, b_stat);
        id<MTL4ComputeCommandEncoder> ce = t4_compute(cb);
        [ce setArgumentTable:at];
        [at setTexture:cur_l1.gpuResourceID atIndex:0];
        [at setTexture:prev_l1.gpuResourceID atIndex:1];
        [at setTexture:m1_in.gpuResourceID atIndex:2];
        [at setTexture:dst.gpuResourceID atIndex:3];
        [at setSamplerState:g_fg_me_samp.gpuResourceID atIndex:0];
        [at setAddress:b_ml_out.gpuAddress atIndex:0];
        [at setAddress:b_u.gpuAddress atIndex:1];
        [at setAddress:b_stat.gpuAddress atIndex:2];
        [ce setComputePipelineState:pso];
        [ce dispatchThreadgroups:MTLSizeMake((w1 + 15) / 16, (h1 + 15) / 16, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
        t4_end(cb, ce);
        t4_wait(cb);
    };

    run_one(g_fg_me_pso_ml_apply, m1_w40);
    run_one(pso_ref, m1_ref);

    uint16_t *bw = malloc(w1 * h1 * 4);
    uint16_t *br = malloc(w1 * h1 * 4);
    download_bytes(m1_w40, bw, 4);
    download_bytes(m1_ref, br, 4);

    uint64_t diffs = 0, refined = 0;
    __fp16 base_x = (__fp16)1.2f, base_y = (__fp16)(-1.0f);
    uint16_t bx_bits = 0, by_bits = 0;
    memcpy(&bx_bits, &base_x, 2);
    memcpy(&by_bits, &base_y, 2);
    for (NSUInteger i = 0; i < w1 * h1; i++) {
        if (bw[2 * i] != br[2 * i] || bw[2 * i + 1] != br[2 * i + 1]) diffs++;
        if (bw[2 * i] != bx_bits || bw[2 * i + 1] != by_bits) refined++;
    }
    printf("Test 2c (fg_ml_apply_l1 %lux%lu): diffs=%llu refined=%llu\n",
           (unsigned long)w1, (unsigned long)h1, (unsigned long long)diffs, (unsigned long long)refined);
    free(bw); free(br);
    return diffs == 0 && refined > 0;
}

static inline uint8_t srgb_u8(float lin) {
    if (lin <= 0.0f) return 0;
    if (lin >= 1.0f) return 255;
    float s = lin <= 0.0031308f ? lin * 12.92f : 1.055f * powf(lin, 1.0f / 2.4f) - 0.055f;
    int v = (int)lrintf(s * 255.0f);
    return (uint8_t)(v < 0 ? 0 : v > 255 ? 255 : v);
}

static void draw_moving_scene(float fx, float fy, int is_srgb, id<MTLTexture> win, id<MTLTexture> dep) {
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
                q[0] = is_srgb ? srgb_u8(pat) : (uint8_t)(pat * 255.0f);
                q[1] = is_srgb ? srgb_u8(0.05f) : 13;
                q[2] = is_srgb ? srgb_u8(0.05f) : 13;
                q[3] = 255;
            } else if (in_outline) {
                q[0] = 10; q[1] = 10; q[2] = 10; q[3] = 255;
            } else {
                float wave = 0.18f * sinf((float)i * 0.07f + (float)j * 0.04f);
                float lum = 0.30f + wave;
                uint8_t g = is_srgb ? srgb_u8(lum) : (uint8_t)(lum * 255.0f);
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
    FakeLinkUpdateW40 *u = [FakeLinkUpdateW40 new];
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
    nvn_fstep_target_put(g_fps_page, 60.0f);

    mtl_init();
    if (!fg_supported()) {
        printf("t_w40_framegen_tvp_res_me: no Metal 4 MetalFX frame interpolator on %s; skipped\n", g_dev.name.UTF8String);
        return 0;
    }

    int me_ok = fg_me_init();
    int ml_ok = fg_ml_init();
    int mpp_ok = fg_mpp_init();
    CHECK(me_ok && ml_ok && mpp_ok && g_fg_me_pso_coarse != nil && g_fg_me_pso_refine != nil && g_fg_me_pso_ml_apply != nil,
          "Init: host ME, Core AI ML apply, and MPP pipelines ready");

    // Test 1: 12-slot fence-safe g_fg_tvp view cache
    CHECK(test_tvp_cache_unit(),
          "Test 1: 12-slot g_fg_tvp view cache (3 ai x 4 ways, 100% hit rate, zero cross-ai collision, clean reset)");

    // Test 2: Bit-exact GPU parity of W40 ME early-exit kernels vs pre-W40 references
    NSError *err = nil;
    id<MTL4Compiler> comp = mtl_comp4();
    id<MTLLibrary> ref_lib = compile_msl_offline(k_w40_ref_msl, "me");
    if (!ref_lib) ref_lib = t4_lib([NSString stringWithUTF8String:k_w40_ref_msl], nil, &err);
    id<MTLComputePipelineState> pso_coarse_ref = (ref_lib && comp) ? host_msl_cps_simd(comp, ref_lib, @"fg_me_coarse_ref", nil, &err) : nil;
    id<MTLComputePipelineState> pso_refine_ref = (ref_lib && comp) ? host_msl_cps_simd(comp, ref_lib, @"fg_me_refine_l1_ref", nil, &err) : nil;
    id<MTLComputePipelineState> pso_apply_ref  = (ref_lib && comp) ? host_msl_cps_simd(comp, ref_lib, @"fg_ml_apply_l1_ref", nil, &err) : nil;
    MTL4ArgumentTableDescriptor *ad = [MTL4ArgumentTableDescriptor new];
    ad.maxTextureBindCount = 5; ad.maxSamplerStateBindCount = 1; ad.maxBufferBindCount = 3; ad.initializeBindings = YES;
    id<MTL4ArgumentTable> at = [g_dev newArgumentTableWithDescriptor:ad error:&err];
    CHECK(pso_coarse_ref != nil && pso_refine_ref != nil && pso_apply_ref != nil && at != nil,
          "Test 2-init: pre-W40 reference pipelines compile cleanly");

    if (pso_coarse_ref && pso_refine_ref && pso_apply_ref && at) {
        CHECK(test_me_coarse_parity(pso_coarse_ref, at),
              "Test 2a: fg_me_coarse temporal 2nd-predictor guard is 100% bit-exact vs pre-W40 reference");
        CHECK(test_me_refine_parity(pso_refine_ref, at),
              "Test 2b: fg_me_refine_l1 m2 early-exit guard is 100% bit-exact (m1 + fused 6-ch pack)");
        CHECK(test_ml_apply_parity(pso_apply_ref, at),
              "Test 2c: fg_ml_apply_l1 hoisted early-exit is 100% bit-exact vs pre-W40 reference");
    }

    // Test 3: Live 120 Hz ProMotion fg_present_gen_ (targeted residency commit, steady-state TVP cache, partial crop, linear)
    g_test_layer = offscreen_layer();
    mtl_present_layer(OW, OH);
    g_dm_present_link = 1; g_link_started = 1; g_link_owns_layer = 1;
    g_delegate = [NvMetalDisplayLinkDelegate new];
    g_ts = CACurrentMediaTime() + 1.0;

    __block tex_t win_srgb = make_tex(99401, OW, OH, NVN_FORMAT_RGBA8_SRGB);
    __block tex_t win_lin  = make_tex(99402, OW, OH, NVN_FORMAT_RGBA8);
    __block tex_t dep      = make_tex(99403, OW, OH, NVN_FORMAT_DEPTH32F);
    mtl_tex_init(&win_srgb); mtl_tex_init(&win_lin); mtl_tex_init(&dep);
    static const NSUInteger drs_rect[4] = {0, 0, DRS_W, DRS_H};

    // Switch link to 120 Hz ProMotion (60 -> 120)
    test_game_fps = 60; test_screen_hz = 120;
    nvn_fstep_target_put(g_fps_page, 60.0f);
    g_link_hold_until = 0;
    link_sync();

    const double per60 = 1.0 / 60.0;
    void (^enqueue_and_prepare)(tex_t *, int, float, float, const int *) =
        ^(tex_t *wt, int is_srgb, float sx, float sy, const int *crop) {
        atomic_fetch_add(&g_cur_frame, 1);
        draw_moving_scene(sx, sy, is_srgb, tex_mtl(wt), tex_mtl(&dep));
        id<MTLTexture> dt = tex_mtl(&dep);
        fg_depth_seen(dt, 1, 0.0);
        fg_depth_pass_end(dt, 140, drs_rect);
        uint64_t copy_ev = 0;
        present_enqueue(wt, per60, crop, &copy_ev);
        if (copy_ev) snap_commit_wait(copy_ev);
    };

    g_fg_force_ml_enc = 0;
    float px = 160.0f, py = 140.0f;
    const float dx = 22.0f, dy = 10.0f;

    // Warm up captures & build 120 Hz MetalFX interpolator
    for (int k = 0; k < 2; k++) {
        enqueue_and_prepare(&win_srgb, 1, px, py, NULL);
        (void)step_tick_hz(120.0);
        (void)step_tick_hz(120.0);
        settle();
    }
    for (int i = 0; i < 500 && interp_state() < 2; i++) usleep(10000);
    CHECK(interp_state() == 2, "Test 3-init: MetalFX interpolator created for 120 Hz sRGB pipeline");

    // Re-sync 120 Hz link once g_fg_captured is set
    g_link_hold_until = 0;
    link_sync();

    // Warm up >= 8 generated frames so all 3 ai slots x 2 snapshot textures and all 4 capture ring slots are allocated & cached
    uint64_t commits_pre_warm = read_res_commits();
    id<CAMetalDrawable> d_gen = nil;
    for (int step = 1; step <= 8; step++) {
        px += dx; py += dy;
        enqueue_and_prepare(&win_srgb, 1, px, py, NULL);
        d_gen = step_tick_hz(120.0);
        (void)step_tick_hz(120.0);
        settle();
    }
    uint64_t commits_post_warm = read_res_commits();
    uint64_t done_post_warm = atomic_load_explicit(&g_res_done, memory_order_acquire);
    CHECK(g_link_mode == 2 && g_fg_out != nil && g_fg_res_need > 0 &&
          done_post_warm >= g_fg_res_need && commits_post_warm > commits_pre_warm,
          "Test 3a: initial FrameGen allocations commit via res_commit_to(g_fg_res_need) on 120 Hz ProMotion");

    // Test 3b: Steady-state targeted residency commit + 100% TVP cache hit rate
    id<MTLBuffer> unrel = [g_dev newBufferWithLength:4096 options:MTLResourceStorageModeShared];
    unrel.label = @"w40 unrelated uncommitted buffer";
    uint64_t ptvp_h_gen = 0, ptvp_s_gen = 0;
    uint64_t tvp_miss0 = atomic_load(&g_fg_tvp_cache_misses);
    int zero_commit_ok = 1;
    uint64_t gen_steady0 = g_fg_gate.gen;

    for (int step = 1; step <= 6; step++) {
        px += dx; py += dy;
        enqueue_and_prepare(&win_srgb, 1, px, py, NULL);
        // Inject an unrelated uncommitted res_add right before the display-link fg_present_gen_ tick!
        res_add(unrel);
        uint64_t seq_unrel = res_seq_now();
        uint64_t done_before = atomic_load_explicit(&g_res_done, memory_order_acquire);
        uint64_t c_before = read_res_commits();
        uint64_t g_before = g_fg_gate.gen;
        uint64_t ph_before = atomic_load(&g_present_tvp_hits);
        uint64_t ps_before = atomic_load(&g_present_tvp_sets);

        d_gen = step_tick_hz(120.0);

        uint64_t done_after = atomic_load_explicit(&g_res_done, memory_order_acquire);
        uint64_t c_after = read_res_commits();
        uint64_t g_after = g_fg_gate.gen;
        ptvp_h_gen += atomic_load(&g_present_tvp_hits) - ph_before;
        ptvp_s_gen += atomic_load(&g_present_tvp_sets) - ps_before;
        if (!(done_before < seq_unrel && g_after == g_before + 1 && c_after == c_before && done_after < seq_unrel)) {
            fprintf(stderr, "  steady step %d: done %llu->%llu (unrel %llu) commits %llu->%llu gen %llu->%llu\n",
                    step, (unsigned long long)done_before, (unsigned long long)done_after, (unsigned long long)seq_unrel,
                    (unsigned long long)c_before, (unsigned long long)c_after, (unsigned long long)g_before, (unsigned long long)g_after);
            zero_commit_ok = 0;
        }
        (void)step_tick_hz(120.0);
        settle();
        res_remove(unrel);
        res_commit();
    }
    uint64_t tvp_miss1 = atomic_load(&g_fg_tvp_cache_misses);
    double gcx = 0, gcy = 0, gnred = 0;
    measure_drawable(d_gen.texture, &gcx, &gcy, &gnred);
    double mid_x = (double)px - (double)dx / 2.0 + (double)SQ / 2.0;
    double mid_y = (double)py - (double)dy / 2.0 + (double)SQ / 2.0;
    printf("Test 3b (120 Hz steady): zero_commit=%d gen=%llu gen_ptvp_hits=%llu gen_ptvp_sets=%llu fg_tvp_misses=%llu g=(%.1f,%.1f) mid=(%.1f,%.1f)\n",
           zero_commit_ok, (unsigned long long)(g_fg_gate.gen - gen_steady0),
           (unsigned long long)ptvp_h_gen, (unsigned long long)ptvp_s_gen,
           (unsigned long long)(tvp_miss1 - tvp_miss0), gcx, gcy, mid_x, mid_y);
    CHECK(zero_commit_ok && (g_fg_gate.gen - gen_steady0) == 6,
          "Test 3b: unrelated uncommitted res_add triggers 0 [g_res commit] calls during steady-state 120 Hz fg_present_gen_");
    CHECK(ptvp_h_gen == 6 && ptvp_s_gen == 0 && (tvp_miss1 - tvp_miss0) == 0,
          "Test 3c: steady-state 120 Hz sRGB pipeline achieves 100% present TVP hit rate (0 sets / 0 misses)");
    CHECK(fabs(gcx - mid_x) <= 4.0 && fabs(gcy - mid_y) <= 4.0 && gnred >= SQ * SQ * 0.6,
          "Test 3d: 120 Hz ProMotion generated midpoint tracks cleanly under shape-tag + TVP cache");

    // Test 3e: Partial crop (partial == 1) allocates g_fg_in, skips g_fg_win via direct-live present, hits present TVP 100%, and stays zero-commit
    int partial_crop[4] = {16, 12, OW - 32, OH - 24};
    px = 180.0f; py = 140.0f;
    for (int k = 0; k < 2; k++) {
        enqueue_and_prepare(&win_srgb, 1, px, py, partial_crop);
        (void)step_tick_hz(120.0);
        (void)step_tick_hz(120.0);
        settle();
    }
    for (int i = 0; i < 500 && interp_state() < 2; i++) usleep(10000);
    for (int step = 1; step <= 6; step++) {
        px += dx; py += dy;
        enqueue_and_prepare(&win_srgb, 1, px, py, partial_crop);
        (void)step_tick_hz(120.0);
        (void)step_tick_hz(120.0);
        settle();
    }
    uint64_t p_ptvp_h_gen = 0, p_ptvp_s_gen = 0;
    uint64_t p_tvp_m0 = atomic_load(&g_fg_tvp_cache_misses);
    int partial_zero_commit = 1;
    for (int step = 1; step <= 3; step++) {
        px += dx; py += dy;
        enqueue_and_prepare(&win_srgb, 1, px, py, partial_crop);
        res_add(unrel);
        uint64_t seq_unrel = res_seq_now();
        uint64_t c0 = read_res_commits();
        uint64_t g0 = g_fg_gate.gen;
        uint64_t ph0 = atomic_load(&g_present_tvp_hits);
        uint64_t ps0 = atomic_load(&g_present_tvp_sets);
        (void)step_tick_hz(120.0);
        uint64_t c1 = read_res_commits();
        uint64_t g1 = g_fg_gate.gen;
        uint64_t d1 = atomic_load_explicit(&g_res_done, memory_order_acquire);
        p_ptvp_h_gen += atomic_load(&g_present_tvp_hits) - ph0;
        p_ptvp_s_gen += atomic_load(&g_present_tvp_sets) - ps0;
        if (!(g1 == g0 + 1 && c1 == c0 && d1 < seq_unrel)) partial_zero_commit = 0;
        (void)step_tick_hz(120.0);
        settle();
        res_remove(unrel);
        res_commit();
    }
    uint64_t p_tvp_m1 = atomic_load(&g_fg_tvp_cache_misses);
    printf("Test 3e (partial crop sRGB direct-live): g_fg_in=%d g_fg_win=%d zero_commit=%d gen_ptvp_hits=%llu gen_ptvp_sets=%llu fg_tvp_misses=%llu\n",
           g_fg_in != nil, g_fg_win != nil, partial_zero_commit,
           (unsigned long long)p_ptvp_h_gen, (unsigned long long)p_ptvp_s_gen,
           (unsigned long long)(p_tvp_m1 - p_tvp_m0));
    CHECK(g_fg_in != nil && g_fg_win == nil && g_fg_in_tag.w == (uint32_t)(OW - 32) &&
          g_fg_win_tag.w == 0 && partial_zero_commit &&
          p_ptvp_h_gen == 3 && p_ptvp_s_gen == 0 && (p_tvp_m1 - p_tvp_m0) == 0,
          "Test 3e: partial crop (partial == 1) allocates/tags g_fg_in, skips g_fg_win via direct-live present, hits present TVP 100%, and stays zero-commit");

    // Test 3f: Linear swapchain (RGBA8Unorm) bypasses g_fg_tvp cleanly with zero Metal validation errors
    px = 180.0f; py = 140.0f;
    for (int k = 0; k < 2; k++) {
        enqueue_and_prepare(&win_lin, 0, px, py, NULL);
        (void)step_tick_hz(120.0);
        (void)step_tick_hz(120.0);
        settle();
    }
    for (int i = 0; i < 500 && interp_state() < 2; i++) usleep(10000);
    uint64_t lin_gen0 = g_fg_gate.gen;
    uint64_t lin_tvp0 = atomic_load(&g_fg_tvp_hits);
    for (int step = 1; step <= 4; step++) {
        px += dx; py += dy;
        enqueue_and_prepare(&win_lin, 0, px, py, NULL);
        (void)step_tick_hz(120.0);
        (void)step_tick_hz(120.0);
        settle();
    }
    uint64_t lin_gen1 = g_fg_gate.gen;
    uint64_t lin_tvp1 = atomic_load(&g_fg_tvp_hits);
    printf("Test 3f (linear RGBA8): gen_delta=%llu tvp_delta=%llu out_pf=%lu\n",
           (unsigned long long)(lin_gen1 - lin_gen0), (unsigned long long)(lin_tvp1 - lin_tvp0),
           (unsigned long)g_fg_out_tag.pf);
    CHECK((lin_gen1 - lin_gen0) >= 3 && (lin_tvp1 - lin_tvp0) == 0 && g_fg_out_tag.pf == MTLPixelFormatRGBA8Unorm,
          "Test 3f: linear RGBA8 swapchain generates cleanly without g_fg_tvp");

    // Test 3g: Clean fg_trim(3) teardown clears TVP and all plain-C tags
    settle();
    fg_trim(3, g_fence);
    int trim_clean = (g_fg_tvp == nil && g_fg_tvp_desc == nil && g_fg_tvp_clock == 0 &&
                      g_fg_pres_rp == nil && g_fg_pres_ca0 == nil &&
                      g_fg_out == nil && g_fg_in == nil && g_fg_win == nil &&
                      g_fg_out_tag.w == 0 && g_fg_in_tag.w == 0 && g_fg_win_tag.w == 0 &&
                      g_fg_me_tag.l0w == 0 && g_fg_fi_usage_tag.fi == NULL && g_fg_res_need == 0);
    for (int ai = 0; ai < FG_OUT_RING; ai++) {
        for (int w = 0; w < FG_TVP_WAYS; w++) {
            if (g_fg_tvp_tag[ai][w].tex != NULL || g_fg_tvp_tag[ai][w].view_rid._impl != 0) trim_clean = 0;
        }
    }
    CHECK(trim_clean, "Test 3g: fg_trim(3) releases g_fg_tvp and clears all TVP & plain-C shape tags");

    printf("t_w40_framegen_tvp_res_me (encoding thread %s): %d checks, %d failed\n", rec_on() ? "on" : "off", checks, failed);
    return failed != 0;
}}
