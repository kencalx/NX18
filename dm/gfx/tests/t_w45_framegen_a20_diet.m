// Wave 45 Track W45-1: A20 Pro 120 Hz FrameGen LPDDR5X Bandwidth, Wired-VRAM & Neural Accelerator Diet.
// Verified under MTL_DEBUG_LAYER=1 (DM_NVN_ENC_THREAD=0 and 1) and MTL_SHADER_VALIDATION=1:
//   (a) Direct sub-crop fg_me_pyramid parity (>= 55 dB PSNR, <= 1 LSB, zero bilinear poison bleed from outside crop)
//       vs blitted g_fg_in pyramid on sRGB (2560x1440 -> 1536x864) and unaligned linear (934x538 -> 899x507), plus pyr_du==0 fallback.
//   (b) Prewarm partial-crop zero-g_fg_in allocation/blit: prewarms L0/L1/L2 directly from src with g_fg_in == nil && g_fg_win == nil,
//       then live generation consumes prewarmed history on its very first generated frame.
//   (c) Zero-g_fg_win direct-live partial-crop present (fg_present_direct_crop_m4 vs g_fg_win + present_encode_m4):
//       - Bit-exact (0 differing bytes) on linear & sRGB, g_origin_ll=0 & 1, letterboxed aspect fit;
//       - RCAS sharpen parity (PRESENT_SHARPENED);
//       - present_crop_note DRS move counter fidelity;
//       - Live 120 Hz lazy g_fg_win allocation on DM_POST_AA=edge and clean retirement back to nil on DM_POST_AA=off + fg_trim(3).
//   (d) fg_mpp_flow_l1 pre-halo static-tile early-out bit-exactness (0 differing FP16 bits vs W44 baseline across static,
//       dynamic, mixed, corner-dynamic, and right/bottom overhang border tiles) + Apple Silicon GPU microbenchmarks.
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

@interface FakeLinkUpdateW45 : NSObject
@property id<CAMetalDrawable> drawable;
@property CFTimeInterval targetPresentationTimestamp;
@property CFTimeInterval targetTimestamp;
@end
@implementation FakeLinkUpdateW45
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

// Pre-W45 (Wave 44) baseline fg_mpp_flow_l1 kernel (loads full 16x16 halo + 83 weights BEFORE static-tile early-out)
// for bit-exact parity and Apple Silicon GPU timing comparison.
static const char k_w44_mpp_ref_msl[] =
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
"#if __METAL_VERSION__ >= 400 && __has_include(<MetalPerformancePrimitives/MPPTensorOpsConvolution2d.h>)\n"
"kernel void fg_mpp_flow_l1_w44ref(\n"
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
"  for (uint idx = li; idx < 256u; idx += 128u) {\n"
"    uint ly = idx >> 4u, lx = idx & 15u;\n"
"    tg_luma[ly][lx] = cur_l1.read(uint2(uint(clamp(tx0 - 4 + int(lx), 0, iw1 - 1)), uint(clamp(ty0 - 4 + int(ly), 0, ih1 - 1)))).x;\n"
"  }\n"
"  if (li < 16u) tg_c1b[li] = w_buf[864u + li];\n"
"  if (li < 67u) tg_head_w[li] = w_buf[3184u + li];\n"
"#ifdef W44_DIRECT_WBUF\n"
"#define W44_C1B(i) w_buf[864u + (i)]\n"
"#define W44_HW(i)  w_buf[3184u + (i)]\n"
"#else\n"
"#define W44_C1B(i) tg_c1b[(i)]\n"
"#define W44_HW(i)  tg_head_w[(i)]\n"
"#endif\n"
"  if (li < 8u) tg_dyn[li] = 0u;\n"
"  threadgroup_barrier(mem_flags::mem_threadgroup);\n"
"  uint p_id = li & 63u, tile_lx = p_id & 7u, tile_ly = p_id >> 3u;\n"
"  int tile_gx = tx0 + int(tile_lx), tile_gy = ty0 + int(tile_ly);\n"
"  bool tile_valid = (tile_gx < iw1 && tile_gy < ih1);\n"
"  uint2 tile_gp = uint2(uint(min(tile_gx, iw1 - 1)), uint(min(tile_gy, ih1 - 1)));\n"
"  half2 bm_reg = half2(0.0h); half pl_reg = 0.0h; bool my_dyn = false;\n"
"  if (li < 64u && tile_valid) {\n"
"    half cl = tg_luma[tile_ly + 4u][tile_lx + 4u];\n"
"    pl_reg = prev_l1.read(tile_gp).x;\n"
"    bm_reg = m1_in.read(tile_gp).xy;\n"
"    my_dyn = !(abs(cl - pl_reg) < 0.008h && length(float2(bm_reg)) < 0.15f);\n"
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
"      float v = float(h1_tg[idx]) + float(W44_C1B(ch)); h1_tg[idx] = half(v / (1.0f + exp(-v)));\n"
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
"        float dvx = float(W44_HW(64u)), dvy = float(W44_HW(65u)), raw_conf = float(W44_HW(66u));\n"
"        for (uint ci = 0u; ci < 16u; ci++) {\n"
"          float h = float(h2_tg[hbase + ci]) + float(W44_HW(ci)), a = h / (1.0f + exp(-h));\n"
"          dvx += a * float(W44_HW(16u + ci)); dvy += a * float(W44_HW(32u + ci)); raw_conf += a * float(W44_HW(48u + ci));\n"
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
    snprintf(tmpl, sizeof tmpl, "/tmp/nx18_w45_%s_XXXXXX", tag);
    char *dir = mkdtemp(tmpl);
    if (!dir) return nil;
    char mpath[320], lpath[320];
    snprintf(mpath, sizeof mpath, "%s/ref.metal", dir);
    snprintf(lpath, sizeof lpath, "%s/ref.metallib", dir);
    FILE *fp = fopen(mpath, "wb");
    if (fp) { fwrite(src, 1, strlen(src), fp); fclose(fp); }
    char cmd[1024];
    const char *extra = getenv("MTL_SHADER_VALIDATION") ? "-DW44_DIRECT_WBUF=1 " : "";
    snprintf(cmd, sizeof cmd, "xcrun -sdk macosx metal -mmacosx-version-min=27.2 -std=metal4.1 %s-o '%s' '%s'", extra, lpath, mpath);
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

// -----------------------------------------------------------------------------
// Test (a): Direct sub-crop fg_me_pyramid parity & poison-border bleed check
// -----------------------------------------------------------------------------
static int run_subcrop_pyramid_case(id<MTL4ArgumentTable> at, MTLPixelFormat pf,
                                    NSUInteger sw, NSUInteger sh, const NSUInteger r[4], const char *tag) {
    uint64_t mw[3] = {0}, mh[3] = {0};
    fg_me_pyramid_dims(r[2], r[3], mw, mh);

    id<MTLTexture> src = make_priv_tex(pf, sw, sh, MTLTextureUsageShaderRead);
    id<MTLTexture> crop_col = make_priv_tex(pf, r[2], r[3], MTLTextureUsageShaderRead);
    id<MTLTexture> l0_dir = make_priv_tex(MTLPixelFormatR8Unorm, mw[0], mh[0], MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
    id<MTLTexture> l1_dir = make_priv_tex(MTLPixelFormatR8Unorm, mw[1], mh[1], MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
    id<MTLTexture> l2_dir = make_priv_tex(MTLPixelFormatR8Unorm, mw[2], mh[2], MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
    id<MTLTexture> l0_ref = make_priv_tex(MTLPixelFormatR8Unorm, mw[0], mh[0], MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
    id<MTLTexture> l1_ref = make_priv_tex(MTLPixelFormatR8Unorm, mw[1], mh[1], MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
    id<MTLTexture> l2_ref = make_priv_tex(MTLPixelFormatR8Unorm, mw[2], mh[2], MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);

    uint8_t *rgba = malloc(sw * sh * 4);
    for (NSUInteger y = 0; y < sh; y++) {
        for (NSUInteger x = 0; x < sw; x++) {
            uint8_t *q = rgba + 4 * (y * sw + x);
            int in_crop = (x >= r[0] && x < r[0] + r[2] && y >= r[1] && y < r[1] + r[3]);
            if (!in_crop) {
                // Bright poison immediately outside crop border!
                q[0] = 255; q[1] = 255; q[2] = 255; q[3] = 255;
            } else {
                NSUInteger lx = x - r[0], ly = y - r[1];
                int dark_border = (lx < 16 || lx + 16 >= r[2] || ly < 16 || ly + 16 >= r[3]);
                if (dark_border) {
                    q[0] = 12; q[1] = 12; q[2] = 12; q[3] = 255;
                } else {
                    float fr = synth_luma((float)lx, (float)ly, 1u);
                    float fg = synth_luma((float)lx * 1.1f, (float)ly * 0.9f, 2u);
                    float fb = synth_luma((float)lx * 0.8f, (float)ly * 1.2f, 3u);
                    q[0] = (uint8_t)(fr * 255.0f);
                    q[1] = (uint8_t)(fg * 255.0f);
                    q[2] = (uint8_t)(fb * 255.0f);
                    q[3] = 255;
                }
            }
        }
    }
    upload_tex(src, rgba, 4);
    free(rgba);

    id<MTLBuffer> u_dir = [g_dev newBufferWithLength:256 options:MTLResourceStorageModeShared];
    id<MTLBuffer> u_ref = [g_dev newBufferWithLength:256 options:MTLResourceStorageModeShared];
    fg_me_params *mp_dir = (fg_me_params *)u_dir.contents;
    fg_me_params *mp_ref = (fg_me_params *)u_ref.contents;
    *mp_dir = (fg_me_params){ .w0 = (uint32_t)mw[0], .h0 = (uint32_t)mh[0], .w1 = (uint32_t)mw[1], .h1 = (uint32_t)mh[1] };
    fg_fill_pyr_uv(mp_dir, (uint32_t)sw, (uint32_t)sh, r, 1);
    *mp_ref = (fg_me_params){ .w0 = (uint32_t)mw[0], .h0 = (uint32_t)mh[0], .w1 = (uint32_t)mw[1], .h1 = (uint32_t)mh[1] }; // pyr_du==0 legacy path

    NSUInteger pw = (NSUInteger)mw[0], ph = (NSUInteger)mh[0];
    if ((NSUInteger)mw[1] * 2 > pw) pw = (NSUInteger)mw[1] * 2;
    if ((NSUInteger)mw[2] * 4 > pw) pw = (NSUInteger)mw[2] * 4;
    if ((NSUInteger)mh[1] * 2 > ph) ph = (NSUInteger)mh[1] * 2;
    if ((NSUInteger)mh[2] * 4 > ph) ph = (NSUInteger)mh[2] * 4;

    T4 *cb = t4_begin();
    t4_keep(cb, g_fg_me_pso_pyr);
    t4_use(cb, src); t4_use(cb, crop_col);
    t4_use(cb, l0_dir); t4_use(cb, l1_dir); t4_use(cb, l2_dir);
    t4_use(cb, l0_ref); t4_use(cb, l1_ref); t4_use(cb, l2_ref);
    t4_use(cb, u_dir); t4_use(cb, u_ref);
    id<MTL4ComputeCommandEncoder> ce = t4_compute(cb);
    // Reference: blit src[r] -> crop_col, barrier, then fg_me_pyramid(crop_col, pyr_du=0)
    [ce copyFromTexture:src sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(r[0], r[1], 0) sourceSize:MTLSizeMake(r[2], r[3], 1) toTexture:crop_col destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
    [ce barrierAfterEncoderStages:MTLStageBlit beforeEncoderStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice];
    [ce setArgumentTable:at];
    [at setSamplerState:g_fg_me_samp_rid atIndex:0];
    [at setTexture:crop_col.gpuResourceID atIndex:0];
    [at setTexture:l0_ref.gpuResourceID atIndex:1];
    [at setTexture:l1_ref.gpuResourceID atIndex:2];
    [at setTexture:l2_ref.gpuResourceID atIndex:3];
    [at setAddress:u_ref.gpuAddress atIndex:0];
    [ce setComputePipelineState:g_fg_me_pso_pyr];
    [ce dispatchThreadgroups:MTLSizeMake((pw + 15) / 16, (ph + 15) / 16, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
    // Direct sub-crop: sample src directly with fg_fill_pyr_uv (no blit dependency!)
    [at setTexture:src.gpuResourceID atIndex:0];
    [at setTexture:l0_dir.gpuResourceID atIndex:1];
    [at setTexture:l1_dir.gpuResourceID atIndex:2];
    [at setTexture:l2_dir.gpuResourceID atIndex:3];
    [at setAddress:u_dir.gpuAddress atIndex:0];
    [ce dispatchThreadgroups:MTLSizeMake((pw + 15) / 16, (ph + 15) / 16, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
    t4_end(cb, ce);
    t4_wait(cb);

    id<MTLTexture> dirs[3] = { l0_dir, l1_dir, l2_dir };
    id<MTLTexture> refs[3] = { l0_ref, l1_ref, l2_ref };
    int all_ok = 1;
    uint8_t border_max = 0;
    double min_psnr = 99.0;
    int max_diff_all = 0;
    for (int lv = 0; lv < 3; lv++) {
        NSUInteger w = (NSUInteger)mw[lv], h = (NSUInteger)mh[lv];
        uint8_t *bd = malloc(w * h), *br = malloc(w * h);
        download_bytes(dirs[lv], bd, 1);
        download_bytes(refs[lv], br, 1);
        double mse = 0.0;
        int md = 0;
        for (NSUInteger y = 0; y < h; y++) {
            for (NSUInteger x = 0; x < w; x++) {
                int d = abs((int)bd[y * w + x] - (int)br[y * w + x]);
                if (d > md) md = d;
                mse += (double)(d * d);
                if (lv == 0 && (x == 0 || x + 1 == w || y == 0 || y + 1 == h)) {
                    if (bd[y * w + x] > border_max) border_max = bd[y * w + x];
                }
            }
        }
        mse /= (double)(w * h);
        double psnr = (mse > 0.0) ? (10.0 * log10((255.0 * 255.0) / mse)) : 99.0;
        if (psnr < min_psnr) min_psnr = psnr;
        if (md > max_diff_all) max_diff_all = md;
        if (psnr < 55.0 || md > 2) all_ok = 0;
        free(bd); free(br);
    }
    // Exterior is 255 poison, interior border is 12 (~12 linear / ~1 sRGB -> R8 <= 16). Any poison bleed would jump > 30!
    int no_bleed = (border_max <= 16);
    printf("Test (a) sub-crop pyramid [%s %lux%lu crop=%lu,%lu,%lux%lu]: min_PSNR=%.2f dB, max_diff=%d/255, border_max=%u/255\n",
           tag, (unsigned long)sw, (unsigned long)sh, (unsigned long)r[0], (unsigned long)r[1], (unsigned long)r[2], (unsigned long)r[3],
           min_psnr, max_diff_all, border_max);
    return all_ok && no_bleed;
}

static int test_subcrop_pyramid(id<MTL4ArgumentTable> at) {
    NSUInteger r1[4] = { 32, 24, 1536, 864 };
    NSUInteger r2[4] = { 17, 13, 899, 507 };
    int ok1 = run_subcrop_pyramid_case(at, MTLPixelFormatRGBA8Unorm_sRGB, 2560, 1440, r1, "sRGB 2560x1440");
    int ok2 = run_subcrop_pyramid_case(at, MTLPixelFormatRGBA8Unorm, 934, 538, r2, "linear odd 934x538");

    // Full-frame backward compatibility: pyr_du == 0 vs fg_fill_pyr_uv(..., partial=0) must be 0 differing bytes
    NSUInteger fw = 640, fh = 360;
    NSUInteger rf[4] = { 0, 0, fw, fh };
    uint64_t mw[3] = {0}, mh[3] = {0};
    fg_me_pyramid_dims(fw, fh, mw, mh);
    id<MTLTexture> src = make_priv_tex(MTLPixelFormatRGBA8Unorm, fw, fh, MTLTextureUsageShaderRead);
    id<MTLTexture> l0a = make_priv_tex(MTLPixelFormatR8Unorm, mw[0], mh[0], MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
    id<MTLTexture> l1a = make_priv_tex(MTLPixelFormatR8Unorm, mw[1], mh[1], MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
    id<MTLTexture> l2a = make_priv_tex(MTLPixelFormatR8Unorm, mw[2], mh[2], MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
    id<MTLTexture> l0b = make_priv_tex(MTLPixelFormatR8Unorm, mw[0], mh[0], MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
    id<MTLTexture> l1b = make_priv_tex(MTLPixelFormatR8Unorm, mw[1], mh[1], MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
    id<MTLTexture> l2b = make_priv_tex(MTLPixelFormatR8Unorm, mw[2], mh[2], MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
    uint8_t *rgba = malloc(fw * fh * 4);
    for (NSUInteger i = 0; i < fw * fh; i++) {
        rgba[4 * i + 0] = (uint8_t)((i * 37u) & 255u);
        rgba[4 * i + 1] = (uint8_t)((i * 73u) & 255u);
        rgba[4 * i + 2] = (uint8_t)((i * 19u) & 255u);
        rgba[4 * i + 3] = 255;
    }
    upload_tex(src, rgba, 4);
    free(rgba);
    id<MTLBuffer> ua = [g_dev newBufferWithLength:256 options:MTLResourceStorageModeShared];
    id<MTLBuffer> ub = [g_dev newBufferWithLength:256 options:MTLResourceStorageModeShared];
    *(fg_me_params *)ua.contents = (fg_me_params){ .w0 = (uint32_t)mw[0], .h0 = (uint32_t)mh[0], .w1 = (uint32_t)mw[1], .h1 = (uint32_t)mh[1] };
    *(fg_me_params *)ub.contents = *(fg_me_params *)ua.contents;
    fg_fill_pyr_uv((fg_me_params *)ub.contents, (uint32_t)fw, (uint32_t)fh, rf, 0);
    NSUInteger pw = (NSUInteger)mw[0], ph = (NSUInteger)mh[0];
    if ((NSUInteger)mw[1] * 2 > pw) pw = (NSUInteger)mw[1] * 2;
    if ((NSUInteger)mw[2] * 4 > pw) pw = (NSUInteger)mw[2] * 4;
    if ((NSUInteger)mh[1] * 2 > ph) ph = (NSUInteger)mh[1] * 2;
    if ((NSUInteger)mh[2] * 4 > ph) ph = (NSUInteger)mh[2] * 4;
    T4 *cb = t4_begin();
    t4_keep(cb, g_fg_me_pso_pyr);
    t4_use(cb, src); t4_use(cb, l0a); t4_use(cb, l1a); t4_use(cb, l2a); t4_use(cb, l0b); t4_use(cb, l1b); t4_use(cb, l2b); t4_use(cb, ua); t4_use(cb, ub);
    id<MTL4ComputeCommandEncoder> ce = t4_compute(cb);
    [ce setArgumentTable:at];
    [at setSamplerState:g_fg_me_samp_rid atIndex:0];
    [at setTexture:src.gpuResourceID atIndex:0];
    [ce setComputePipelineState:g_fg_me_pso_pyr];
    [at setTexture:l0a.gpuResourceID atIndex:1]; [at setTexture:l1a.gpuResourceID atIndex:2]; [at setTexture:l2a.gpuResourceID atIndex:3]; [at setAddress:ua.gpuAddress atIndex:0];
    [ce dispatchThreadgroups:MTLSizeMake((pw + 15) / 16, (ph + 15) / 16, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
    [at setTexture:l0b.gpuResourceID atIndex:1]; [at setTexture:l1b.gpuResourceID atIndex:2]; [at setTexture:l2b.gpuResourceID atIndex:3]; [at setAddress:ub.gpuAddress atIndex:0];
    [ce dispatchThreadgroups:MTLSizeMake((pw + 15) / 16, (ph + 15) / 16, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
    t4_end(cb, ce); t4_wait(cb);
    uint8_t *ba = malloc((size_t)(mw[0] * mh[0])), *bb = malloc((size_t)(mw[0] * mh[0]));
    download_bytes(l0a, ba, 1); download_bytes(l0b, bb, 1);
    int full_eq = (memcmp(ba, bb, (size_t)(mw[0] * mh[0])) == 0);
    free(ba); free(bb);
    printf("Test (a) full-frame backward-compat (pyr_du==0 vs partial==0): exact=%d\n", full_eq);
    return ok1 && ok2 && full_eq;
}

// -----------------------------------------------------------------------------
// Test (c1-c3): fg_present_direct_crop_m4 pixel parity, RCAS sharpen, & DRS crop moves
// -----------------------------------------------------------------------------
static int run_direct_crop_present_parity(MTLPixelFormat pf, int origin_ll, int sharp_level,
                                          NSUInteger sw, NSUInteger sh, const NSUInteger crop_r[4],
                                          NSUInteger dw, NSUInteger dh, const char *tag) {
    NSUInteger cw = crop_r[2], ch = crop_r[3];
    id<MTLTexture> win_src = make_priv_tex(pf, sw, sh, MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView);
    id<MTLTexture> fg_out  = make_priv_tex(pf, cw, ch, MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView);
    id<MTLTexture> win_ref = make_priv_tex(pf, sw, sh, MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView);
    id<MTLTexture> dst_dir = make_priv_tex(MTLPixelFormatBGRA8Unorm, dw, dh, MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
    id<MTLTexture> dst_ref = make_priv_tex(MTLPixelFormatBGRA8Unorm, dw, dh, MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
    id<MTLBuffer> uvb_dir  = [g_dev newBufferWithLength:sizeof(float) * PRESENT_UV_FLOATS options:MTLResourceStorageModeShared];
    id<MTLBuffer> uvb_ref  = [g_dev newBufferWithLength:sizeof(float) * PRESENT_UV_FLOATS options:MTLResourceStorageModeShared];

    // Fill fg_out with crisp color gradient + high-contrast checker edges (exercises bilinear, origin_ll, and RCAS)
    uint8_t *crop_px = malloc(cw * ch * 4);
    for (NSUInteger y = 0; y < ch; y++) {
        for (NSUInteger x = 0; x < cw; x++) {
            uint8_t *q = crop_px + 4 * (y * cw + x);
            int chk = (((x >> 2) ^ (y >> 2)) & 1);
            uint8_t r = (uint8_t)((x * 255u) / (cw > 1 ? cw - 1 : 1));
            uint8_t g = (uint8_t)((y * 255u) / (ch > 1 ? ch - 1 : 1));
            uint8_t b = chk ? 220 : 35;
            q[0] = r; q[1] = g; q[2] = b; q[3] = 255;
        }
    }
    // Fill win_ref exterior with bright magenta poison, and copy crop_px at (crop_r[0], crop_r[1])
    uint8_t *win_px = malloc(sw * sh * 4);
    for (NSUInteger y = 0; y < sh; y++) {
        for (NSUInteger x = 0; x < sw; x++) {
            uint8_t *q = win_px + 4 * (y * sw + x);
            if (x >= crop_r[0] && x < crop_r[0] + cw && y >= crop_r[1] && y < crop_r[1] + ch) {
                memcpy(q, crop_px + 4 * ((y - crop_r[1]) * cw + (x - crop_r[0])), 4);
            } else {
                q[0] = 255; q[1] = 0; q[2] = 255; q[3] = 255;
            }
        }
    }
    upload_tex(fg_out, crop_px, 4);
    upload_tex(win_ref, win_px, 4);
    upload_tex(win_src, win_px, 4);
    free(crop_px); free(win_px);

    res_add(win_src); res_add(fg_out); res_add(win_ref);
    res_add(dst_dir); res_add(dst_ref); res_add(uvb_dir); res_add(uvb_ref);
    res_commit();

    atomic_store_explicit(&g_origin_ll, origin_ll, memory_order_relaxed);
    mtl_present_sharpen_set(sharp_level == 3 ? "3" : "0");
    mtl_present_layer((uint32_t)sw, (uint32_t)sh);

    int crop_i[4] = { (int)crop_r[0], (int)crop_r[1], (int)crop_r[2], (int)crop_r[3] };
    const int *crop_ip = crop_i;
    id<MTL4CommandAllocator> al = [g_dev newCommandAllocator];
    id<MTL4CommandBuffer> cb = [g_dev newCommandBuffer];
    __block int kind_dir = 0, kind_ref = 0;
    (void)run_gpu_timed_us(al, cb, ^(id<MTL4CommandBuffer> c) {
        kind_dir = fg_present_direct_crop_m4(c, win_src, fg_out, dst_dir, crop_r, uvb_dir);
    });
    (void)run_gpu_timed_us(al, cb, ^(id<MTL4CommandBuffer> c) {
        kind_ref = present_encode_m4(c, win_ref, dst_ref, crop_ip, uvb_ref, &g_fx_present, &g_aa_present);
    });

    uint8_t *bd = malloc(dw * dh * 4);
    uint8_t *br = malloc(dw * dh * 4);
    download_bytes(dst_dir, bd, 4);
    download_bytes(dst_ref, br, 4);
    uint64_t diff_bytes = 0;
    int max_diff = 0;
    double mse = 0.0;
    for (NSUInteger i = 0; i < dw * dh * 4; i++) {
        int d = abs((int)bd[i] - (int)br[i]);
        if (d) diff_bytes++;
        if (d > max_diff) max_diff = d;
        mse += (double)(d * d);
    }
    mse /= (double)(dw * dh * 4);
    double psnr = (mse > 0.0) ? (10.0 * log10((255.0 * 255.0) / mse)) : 99.0;
    free(bd); free(br);
    res_remove(win_src); res_remove(fg_out); res_remove(win_ref);
    res_remove(dst_dir); res_remove(dst_ref); res_remove(uvb_dir); res_remove(uvb_ref);
    res_commit();
    atomic_store_explicit(&g_origin_ll, 0, memory_order_relaxed);
    mtl_present_sharpen_set("0");

    int want_kind = sharp_level > 0 ? PRESENT_SHARPENED : PRESENT_STANDARD;
    printf("Test (c) direct crop present [%s ll=%d sharp=%d]: kind_dir=%d kind_ref=%d diff_bytes=%llu max_diff=%d PSNR=%.2f dB\n",
           tag, origin_ll, sharp_level, kind_dir, kind_ref, (unsigned long long)diff_bytes, max_diff, psnr);
    int pix_ok = (origin_ll == 0 && sharp_level == 0) ? (diff_bytes == 0) : (max_diff <= 1 && psnr >= 70.0);
    return kind_dir == want_kind && kind_ref == want_kind && pix_ok;
}

static int test_direct_crop_present_unit(void) {
    NSUInteger crop_r[4] = { 24, 16, 886, 498 };
    int ok = 1;
    ok &= run_direct_crop_present_parity(MTLPixelFormatRGBA8Unorm,      0, 0, OW, OH, crop_r, 1280, 800, "linear");
    ok &= run_direct_crop_present_parity(MTLPixelFormatRGBA8Unorm,      1, 0, OW, OH, crop_r, 1280, 800, "linear");
    ok &= run_direct_crop_present_parity(MTLPixelFormatRGBA8Unorm_sRGB, 0, 0, OW, OH, crop_r, 1280, 800, "sRGB");
    ok &= run_direct_crop_present_parity(MTLPixelFormatRGBA8Unorm_sRGB, 1, 0, OW, OH, crop_r, 1280, 800, "sRGB");
    ok &= run_direct_crop_present_parity(MTLPixelFormatRGBA8Unorm_sRGB, 0, 3, OW, OH, crop_r, 1280, 800, "sRGB+RCAS");

    // Verify present_crop_note DRS move counter increments on crop changes through fg_present_direct_crop_m4
    static const NSUInteger cA[4] = { 16, 12, 800, 450 };
    static const NSUInteger cB[4] = { 32, 24, 720, 404 };
    static const NSUInteger cC[4] = { 8,  8,  864, 486 };
    id<MTLTexture> wsrc = make_priv_tex(MTLPixelFormatRGBA8Unorm, OW, OH, MTLTextureUsageShaderRead);
    id<MTLTexture> dst  = make_priv_tex(MTLPixelFormatBGRA8Unorm, OW, OH, MTLTextureUsageRenderTarget);
    id<MTLTexture> oA   = make_priv_tex(MTLPixelFormatRGBA8Unorm, cA[2], cA[3], MTLTextureUsageShaderRead);
    id<MTLTexture> oB   = make_priv_tex(MTLPixelFormatRGBA8Unorm, cB[2], cB[3], MTLTextureUsageShaderRead);
    id<MTLTexture> oC   = make_priv_tex(MTLPixelFormatRGBA8Unorm, cC[2], cC[3], MTLTextureUsageShaderRead);
    id<MTLBuffer>  uvb  = [g_dev newBufferWithLength:sizeof(float) * PRESENT_UV_FLOATS options:MTLResourceStorageModeShared];
    res_add(wsrc); res_add(dst); res_add(oA); res_add(oB); res_add(oC); res_add(uvb); res_commit();
    id<MTL4CommandAllocator> al = [g_dev newCommandAllocator];
    id<MTL4CommandBuffer> cb = [g_dev newCommandBuffer];
    (void)run_gpu_timed_us(al, cb, ^(id<MTL4CommandBuffer> c) { (void)fg_present_direct_crop_m4(c, wsrc, oA, dst, cA, uvb); });
    uint64_t m0 = atomic_load_explicit(&g_present_crop_moves, memory_order_relaxed);
    // Same crop again -> 0 moves
    (void)run_gpu_timed_us(al, cb, ^(id<MTL4CommandBuffer> c) { (void)fg_present_direct_crop_m4(c, wsrc, oA, dst, cA, uvb); });
    uint64_t m1 = atomic_load_explicit(&g_present_crop_moves, memory_order_relaxed);
    // Two distinct crop moves -> +2
    (void)run_gpu_timed_us(al, cb, ^(id<MTL4CommandBuffer> c) { (void)fg_present_direct_crop_m4(c, wsrc, oB, dst, cB, uvb); });
    (void)run_gpu_timed_us(al, cb, ^(id<MTL4CommandBuffer> c) { (void)fg_present_direct_crop_m4(c, wsrc, oC, dst, cC, uvb); });
    uint64_t m2 = atomic_load_explicit(&g_present_crop_moves, memory_order_relaxed);
    res_remove(wsrc); res_remove(dst); res_remove(oA); res_remove(oB); res_remove(oC); res_remove(uvb); res_commit();
    int moves_ok = (m1 == m0 && m2 == m0 + 2);
    printf("Test (c3) present_crop_note DRS moves: same=%llu->%llu, 2_changes=%llu->%llu (ok=%d)\n",
           (unsigned long long)m0, (unsigned long long)m1, (unsigned long long)m1, (unsigned long long)m2, moves_ok);
    return ok && moves_ok;
}

// -----------------------------------------------------------------------------
// Test (d1): fg_mpp_flow_l1 pre-halo static-tile bit-exactness vs W44 baseline
// -----------------------------------------------------------------------------
static int run_mpp_bitexact_case(id<MTLComputePipelineState> pso_ref, id<MTL4ArgumentTable> at,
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
            int is_dyn = 0;
            if (mode == 0) {
                is_dyn = 0; // 100% static
            } else if (mode == 1) {
                // Mixed: checkerboard static/dynamic tiles + single-corner-pixel dynamic tiles + border tiles
                if (tx == 0 && ty == 0) is_dyn = 1; // top-left clamped border dynamic
                else if (x + 8 >= w1 && y + 8 >= h1) is_dyn = 1; // bottom-right overhang border dynamic
                else if (tx == 2 && ty == 2) is_dyn = ((x & 7) == 7 && (y & 7) == 7); // single dynamic pixel in corner!
                else is_dyn = (int)((tx ^ ty) & 1);
            } else {
                is_dyn = 1; // 100% dynamic
            }
            if (!is_dyn) {
                uint8_t v = (uint8_t)(synth_luma((float)x * 1.7f, (float)y * 1.9f, 5u) * 255.0f);
                cc[i] = pc[i] = v;
                mc[2 * i + 0] = (__fp16)0.04f;
                mc[2 * i + 1] = (__fp16)(-0.03f);
            } else {
                cc[i] = (uint8_t)(synth_luma((float)x * 2.0f, (float)y * 2.0f, 0u) * 255.0f);
                pc[i] = (uint8_t)(synth_luma(((float)x - 1.75f) * 2.0f, ((float)y + 1.15f) * 2.0f, 0u) * 255.0f);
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

    uint16_t *bn = malloc(w1 * h1 * 4);
    uint16_t *br = malloc(w1 * h1 * 4);
    download_bytes(m1_new, bn, 4);
    download_bytes(m1_ref, br, 4);

    uint64_t diff_bits = 0, close_px = 0, nans = 0;
    double sum_diff = 0.0;
    for (NSUInteger i = 0; i < w1 * h1; i++) {
        __fp16 hx, hy, rx, ry;
        memcpy(&hx, &bn[2 * i], 2); memcpy(&hy, &bn[2 * i + 1], 2);
        memcpy(&rx, &br[2 * i], 2); memcpy(&ry, &br[2 * i + 1], 2);
        if (bn[2 * i] != br[2 * i] || bn[2 * i + 1] != br[2 * i + 1]) diff_bits++;
        if (!isfinite((float)hx) || !isfinite((float)hy)) nans++;
        float dx = fabsf((float)hx - (float)rx), dy = fabsf((float)hy - (float)ry);
        sum_diff += (double)dx + (double)dy;
        if (dx <= 1e-3f && dy <= 1e-3f) close_px++;
    }
    double mean_diff = sum_diff / (double)(w1 * h1 * 2);
    double close_pct = 100.0 * (double)close_px / (double)(w1 * h1);
    printf("Test (d1) fg_mpp_flow_l1 [%s %lux%lu]: diff_bits=%llu/%lu mean_diff=%.6f close=%.2f%% nans=%llu\n",
           tag, (unsigned long)w1, (unsigned long)h1, (unsigned long long)diff_bits, (unsigned long)(w1 * h1),
           mean_diff, close_pct, (unsigned long long)nans);
    free(cc); free(pc); free(mc); free(bn); free(br);
    if (strict_bits) return (nans == 0 && diff_bits == 0);
    return (nans == 0 && mean_diff <= 1e-3 && close_pct >= 98.5);
}

// -----------------------------------------------------------------------------
// Test (d2): Apple Silicon GPU Microbenchmarks (W44 baseline vs W45-1 A20 diet)
// -----------------------------------------------------------------------------
static void run_w45_gpu_benchmarks(id<MTLComputePipelineState> pso_mpp_w44, id<MTL4ArgumentTable> at) {
    enum { WARM = 10, ITERS = 30 };
    id<MTL4CommandAllocator> al = [g_dev newCommandAllocator];
    id<MTL4CommandBuffer> cb = [g_dev newCommandBuffer];

    // Bench 1: fg_mpp_flow_l1 (240x135) — 100% static, 50% static/mixed, 100% dynamic
    const NSUInteger w1 = 240, h1 = 135;
    id<MTLTexture> cur_l1  = make_priv_tex(MTLPixelFormatR8Unorm, w1, h1, MTLTextureUsageShaderRead);
    id<MTLTexture> prev_l1 = make_priv_tex(MTLPixelFormatR8Unorm, w1, h1, MTLTextureUsageShaderRead);
    id<MTLTexture> m1_in   = make_priv_tex(MTLPixelFormatRG16Float, w1, h1, MTLTextureUsageShaderRead);
    id<MTLTexture> m1_out  = make_priv_tex(MTLPixelFormatRG16Float, w1, h1, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
    id<MTLBuffer>  b_u     = [g_dev newBufferWithLength:256 options:MTLResourceStorageModeShared];
    id<MTLBuffer>  b_stat  = [g_dev newBufferWithLength:sizeof(fg_me_stat) options:MTLResourceStorageModeShared];
    *(fg_me_params *)b_u.contents = (fg_me_params){ .w0 = (uint32_t)(w1 * 2), .h0 = (uint32_t)(h1 * 2), .w1 = (uint32_t)w1, .h1 = (uint32_t)h1 };
    *(fg_me_stat *)b_stat.contents = (fg_me_stat){ .sum_sad = 4096, .hi_cnt = 10, .total_cnt = 2000, .cut = 0, .nz_cnt = 1500 };

    NSArray *mpp_res = @[ cur_l1, prev_l1, m1_in, m1_out, b_u, b_stat ];
    for (id r in mpp_res) res_add(r);
    res_commit();

    uint8_t *cc = malloc(w1 * h1), *pc = malloc(w1 * h1);
    __fp16 *mc = malloc(w1 * h1 * 4);
    const char *mnames[3] = { "100% static", "50% static / 50% dynamic", "100% dynamic" };
    for (int mode = 0; mode < 3; mode++) {
        for (NSUInteger y = 0; y < h1; y++) {
            for (NSUInteger x = 0; x < w1; x++) {
                size_t i = y * w1 + x;
                int dyn = (mode == 2) || (mode == 1 && y >= h1 / 2);
                if (!dyn) {
                    cc[i] = pc[i] = (uint8_t)(synth_luma((float)x, (float)y, 7u) * 255.0f);
                    mc[2 * i + 0] = (__fp16)0.0f; mc[2 * i + 1] = (__fp16)0.0f;
                } else {
                    cc[i] = (uint8_t)(synth_luma((float)x * 2.0f, (float)y * 2.0f, 0u) * 255.0f);
                    pc[i] = (uint8_t)(synth_luma(((float)x - 2.0f) * 2.0f, ((float)y + 1.0f) * 2.0f, 0u) * 255.0f);
                    mc[2 * i + 0] = (__fp16)2.0f; mc[2 * i + 1] = (__fp16)(-1.0f);
                }
            }
        }
        upload_tex(cur_l1, cc, 1); upload_tex(prev_l1, pc, 1); upload_tex(m1_in, mc, 4);

        void (^enc_mpp)(id<MTL4CommandBuffer>, id<MTLComputePipelineState>) = ^(id<MTL4CommandBuffer> c, id<MTLComputePipelineState> pso) {
            id<MTL4ComputeCommandEncoder> ce = [c computeCommandEncoder];
            [ce setArgumentTable:at];
            [at setTexture:cur_l1.gpuResourceID atIndex:0];
            [at setTexture:prev_l1.gpuResourceID atIndex:1];
            [at setTexture:m1_in.gpuResourceID atIndex:2];
            [at setTexture:m1_out.gpuResourceID atIndex:3];
            [at setSamplerState:g_fg_me_samp_rid atIndex:0];
            [at setAddress:g_fg_mpp_wbuf_gpu atIndex:0];
            [at setAddress:b_u.gpuAddress atIndex:1];
            [at setAddress:b_stat.gpuAddress atIndex:2];
            [ce setComputePipelineState:pso];
            [ce dispatchThreadgroups:MTLSizeMake((w1 + 7) / 8, (h1 + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(32, 4, 1)];
            [ce endEncoding];
        };
        double t_w44[ITERS], t_w45[ITERS];
        for (int i = 0; i < WARM; i++) {
            (void)run_gpu_timed_us(al, cb, ^(id<MTL4CommandBuffer> c) { enc_mpp(c, pso_mpp_w44); });
            (void)run_gpu_timed_us(al, cb, ^(id<MTL4CommandBuffer> c) { enc_mpp(c, g_fg_me_pso_mpp_flow); });
        }
        for (int i = 0; i < ITERS; i++) {
            t_w44[i] = run_gpu_timed_us(al, cb, ^(id<MTL4CommandBuffer> c) { enc_mpp(c, pso_mpp_w44); });
            t_w45[i] = run_gpu_timed_us(al, cb, ^(id<MTL4CommandBuffer> c) { enc_mpp(c, g_fg_me_pso_mpp_flow); });
        }
        double m44 = median_dbl(t_w44, ITERS), m45 = median_dbl(t_w45, ITERS);
        printf("Bench (d2-mpp) fg_mpp_flow_l1 [%s, 240x135]: W44=%.1f us (%.4f ms) vs W45-1=%.1f us (%.4f ms) (%.2fx)\n",
               mnames[mode], m44, m44 / 1000.0, m45, m45 / 1000.0, m45 > 0.0 ? m44 / m45 : 0.0);
    }
    free(cc); free(pc); free(mc);
    for (id r in mpp_res) res_remove(r);
    res_commit();

    // Bench 2: Partial-crop 120 Hz encode+present (2560x1440 window, 2048x1152 crop like Ocarina of Time):
    //   Baseline W44: src->g_fg_in blit + Blit->Dispatch barrier + fg_me_pyramid(g_fg_in) + g_fg_out->g_fg_win blit + present_encode_m4(g_fg_win)
    //   W45-1 diet:   parallel src->g_fg_in blit + fg_me_pyramid(src, sub-crop) (0 Blit->Dispatch barrier) + 0 g_fg_win blit + fg_present_direct_crop_m4(g_fg_out)
    // Plus Prewarm partial-crop: Baseline W44 (src->g_fg_in blit + barrier + pyramid) vs W45-1 (direct sub-crop pyramid, 0 blit)
    const NSUInteger sw = 2560, sh = 1440, cw = 2048, ch = 1152;
    const NSUInteger crop_r[4] = { 0, 0, cw, ch };
    const int crop_i[4] = { 0, 0, (int)cw, (int)ch };
    const NSUInteger *crop_rp = crop_r;
    const int *crop_ip = crop_i;
    uint64_t mw[3] = {0}, mh[3] = {0};
    fg_me_pyramid_dims(cw, ch, mw, mh);

    id<MTLTexture> src    = make_priv_tex(MTLPixelFormatRGBA8Unorm_sRGB, sw, sh, MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView);
    id<MTLTexture> col    = make_priv_tex(MTLPixelFormatRGBA8Unorm_sRGB, cw, ch, MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView);
    id<MTLTexture> fg_out = make_priv_tex(MTLPixelFormatRGBA8Unorm_sRGB, cw, ch, MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView);
    id<MTLTexture> fg_win = make_priv_tex(MTLPixelFormatRGBA8Unorm_sRGB, sw, sh, MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView);
    id<MTLTexture> dst    = make_priv_tex(MTLPixelFormatBGRA8Unorm,      sw, sh, MTLTextureUsageRenderTarget);
    id<MTLTexture> l0     = make_priv_tex(MTLPixelFormatR8Unorm,         mw[0], mh[0], MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
    id<MTLTexture> l1     = make_priv_tex(MTLPixelFormatR8Unorm,         mw[1], mh[1], MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
    id<MTLTexture> l2     = make_priv_tex(MTLPixelFormatR8Unorm,         mw[2], mh[2], MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
    id<MTLBuffer>  u_w44  = [g_dev newBufferWithLength:256 options:MTLResourceStorageModeShared];
    id<MTLBuffer>  u_w45  = [g_dev newBufferWithLength:256 options:MTLResourceStorageModeShared];
    id<MTLBuffer>  uvb    = [g_dev newBufferWithLength:sizeof(float) * PRESENT_UV_FLOATS options:MTLResourceStorageModeShared];
    *(fg_me_params *)u_w44.contents = (fg_me_params){ .w0 = (uint32_t)mw[0], .h0 = (uint32_t)mh[0], .w1 = (uint32_t)mw[1], .h1 = (uint32_t)mh[1] };
    *(fg_me_params *)u_w45.contents = *(fg_me_params *)u_w44.contents;
    fg_fill_pyr_uv((fg_me_params *)u_w45.contents, (uint32_t)sw, (uint32_t)sh, crop_r, 1);

    NSArray *pc_res = @[ src, col, fg_out, fg_win, dst, l0, l1, l2, u_w44, u_w45, uvb ];
    for (id r in pc_res) res_add(r);
    res_commit();
    mtl_present_layer((uint32_t)sw, (uint32_t)sh);

    NSUInteger pw = (NSUInteger)mw[0], ph = (NSUInteger)mh[0];
    if ((NSUInteger)mw[1] * 2 > pw) pw = (NSUInteger)mw[1] * 2;
    if ((NSUInteger)mw[2] * 4 > pw) pw = (NSUInteger)mw[2] * 4;
    if ((NSUInteger)mh[1] * 2 > ph) ph = (NSUInteger)mh[1] * 2;
    if ((NSUInteger)mh[2] * 4 > ph) ph = (NSUInteger)mh[2] * 4;

    void (^enc_partial_w44)(id<MTL4CommandBuffer>) = ^(id<MTL4CommandBuffer> c) {
        id<MTL4ComputeCommandEncoder> ce = [c computeCommandEncoder];
        [ce copyFromTexture:src sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(cw, ch, 1) toTexture:col destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
        [ce barrierAfterEncoderStages:MTLStageBlit beforeEncoderStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice];
        [ce setArgumentTable:at];
        [at setTexture:col.gpuResourceID atIndex:0];
        [at setTexture:l0.gpuResourceID atIndex:1];
        [at setTexture:l1.gpuResourceID atIndex:2];
        [at setTexture:l2.gpuResourceID atIndex:3];
        [at setSamplerState:g_fg_me_samp_rid atIndex:0];
        [at setAddress:u_w44.gpuAddress atIndex:0];
        [ce setComputePipelineState:g_fg_me_pso_pyr];
        [ce dispatchThreadgroups:MTLSizeMake((pw + 15) / 16, (ph + 15) / 16, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
        [ce barrierAfterEncoderStages:MTLStageDispatch beforeEncoderStages:MTLStageBlit visibilityOptions:MTL4VisibilityOptionDevice];
        [ce copyFromTexture:fg_out sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(cw, ch, 1) toTexture:fg_win destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
        [ce barrierAfterStages:MTLStageBlit beforeQueueStages:MTLStageAll visibilityOptions:MTL4VisibilityOptionDevice];
        [ce endEncoding];
        (void)present_encode_m4(c, fg_win, dst, crop_ip, uvb, &g_fx_present, &g_aa_present);
    };

    void (^enc_partial_w45)(id<MTL4CommandBuffer>) = ^(id<MTL4CommandBuffer> c) {
        id<MTL4ComputeCommandEncoder> ce = [c computeCommandEncoder];
        [ce copyFromTexture:src sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(cw, ch, 1) toTexture:col destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
        // Zero Blit->Dispatch barrier! Pyramid samples src sub-crop concurrently with src->col blit.
        [ce setArgumentTable:at];
        [at setTexture:src.gpuResourceID atIndex:0];
        [at setTexture:l0.gpuResourceID atIndex:1];
        [at setTexture:l1.gpuResourceID atIndex:2];
        [at setTexture:l2.gpuResourceID atIndex:3];
        [at setSamplerState:g_fg_me_samp_rid atIndex:0];
        [at setAddress:u_w45.gpuAddress atIndex:0];
        [ce setComputePipelineState:g_fg_me_pso_pyr];
        [ce dispatchThreadgroups:MTLSizeMake((pw + 15) / 16, (ph + 15) / 16, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
        [ce barrierAfterStages:(MTLStageBlit | MTLStageDispatch) beforeQueueStages:MTLStageAll visibilityOptions:MTL4VisibilityOptionDevice];
        [ce endEncoding];
        // Zero g_fg_out->g_fg_win blit! Direct-live present samples g_fg_out.
        (void)fg_present_direct_crop_m4(c, src, fg_out, dst, crop_rp, uvb);
    };

    void (^enc_prewarm_w44)(id<MTL4CommandBuffer>) = ^(id<MTL4CommandBuffer> c) {
        id<MTL4ComputeCommandEncoder> ce = [c computeCommandEncoder];
        [ce copyFromTexture:src sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(cw, ch, 1) toTexture:col destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
        [ce barrierAfterEncoderStages:MTLStageBlit beforeEncoderStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice];
        [ce setArgumentTable:at];
        [at setTexture:col.gpuResourceID atIndex:0];
        [at setTexture:l0.gpuResourceID atIndex:1];
        [at setTexture:l1.gpuResourceID atIndex:2];
        [at setTexture:l2.gpuResourceID atIndex:3];
        [at setSamplerState:g_fg_me_samp_rid atIndex:0];
        [at setAddress:u_w44.gpuAddress atIndex:0];
        [ce setComputePipelineState:g_fg_me_pso_pyr];
        [ce dispatchThreadgroups:MTLSizeMake((pw + 15) / 16, (ph + 15) / 16, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
        [ce endEncoding];
    };

    void (^enc_prewarm_w45)(id<MTL4CommandBuffer>) = ^(id<MTL4CommandBuffer> c) {
        id<MTL4ComputeCommandEncoder> ce = [c computeCommandEncoder];
        [ce setArgumentTable:at];
        [at setTexture:src.gpuResourceID atIndex:0];
        [at setTexture:l0.gpuResourceID atIndex:1];
        [at setTexture:l1.gpuResourceID atIndex:2];
        [at setTexture:l2.gpuResourceID atIndex:3];
        [at setSamplerState:g_fg_me_samp_rid atIndex:0];
        [at setAddress:u_w45.gpuAddress atIndex:0];
        [ce setComputePipelineState:g_fg_me_pso_pyr];
        [ce dispatchThreadgroups:MTLSizeMake((pw + 15) / 16, (ph + 15) / 16, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
        [ce endEncoding];
    };

    double tp44[ITERS], tp45[ITERS], tw44[ITERS], tw45[ITERS];
    for (int i = 0; i < WARM; i++) {
        (void)run_gpu_timed_us(al, cb, enc_partial_w44);
        (void)run_gpu_timed_us(al, cb, enc_partial_w45);
        (void)run_gpu_timed_us(al, cb, enc_prewarm_w44);
        (void)run_gpu_timed_us(al, cb, enc_prewarm_w45);
    }
    for (int i = 0; i < ITERS; i++) {
        tp44[i] = run_gpu_timed_us(al, cb, enc_partial_w44);
        tp45[i] = run_gpu_timed_us(al, cb, enc_partial_w45);
        tw44[i] = run_gpu_timed_us(al, cb, enc_prewarm_w44);
        tw45[i] = run_gpu_timed_us(al, cb, enc_prewarm_w45);
    }
    double mp44 = median_dbl(tp44, ITERS), mp45 = median_dbl(tp45, ITERS);
    double mw44 = median_dbl(tw44, ITERS), mw45 = median_dbl(tw45, ITERS);
    printf("Bench (d2-partial) 2560x1440->2048x1152 crop encode+present: W44=%.1f us (%.4f ms) vs W45-1=%.1f us (%.4f ms) (%.2fx, -%.1f us)\n",
           mp44, mp44 / 1000.0, mp45, mp45 / 1000.0, mp45 > 0.0 ? mp44 / mp45 : 0.0, mp44 - mp45);
    printf("Bench (d2-prewarm) 2560x1440->2048x1152 crop prewarm:        W44=%.1f us (%.4f ms) vs W45-1=%.1f us (%.4f ms) (%.2fx, -%.1f us)\n",
           mw44, mw44 / 1000.0, mw45, mw45 / 1000.0, mw45 > 0.0 ? mw44 / mw45 : 0.0, mw44 - mw45);

    for (id r in pc_res) res_remove(r);
    res_commit();
}

// -----------------------------------------------------------------------------
// Live 120 Hz E2E helpers for Tests (b) and (c4)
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
    FakeLinkUpdateW45 *u = [FakeLinkUpdateW45 new];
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

static void draw_e2e_scene(float sq_x, float sq_y, const int *crop, id<MTLTexture> win, id<MTLTexture> dep) {
    static uint8_t *wbuf; static float *dbuf;
    if (!wbuf) { wbuf = malloc((size_t)OW * OH * 4); dbuf = malloc((size_t)OW * OH * 4); }
    int cx = crop ? crop[0] : 0, cy = crop ? crop[1] : 0;
    int cw = crop ? crop[2] : OW, ch = crop ? crop[3] : OH;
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
                int sx = cx + (i * cw) / DRS_W, sy = cy + (j * ch) / DRS_H;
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
        printf("t_w45_framegen_a20_diet: no Metal 4 MetalFX frame interpolator on %s; skipped\n", g_dev.name.UTF8String);
        return 0;
    }

    int me_ok = fg_me_init();
    int mpp_ok = fg_mpp_init();
    NSError *err = nil;
    id<MTL4Compiler> comp = mtl_comp4();
    id<MTLLibrary> ref_lib = compile_msl_offline(k_w44_mpp_ref_msl, "w44ref");
    if (!ref_lib) ref_lib = t4_lib([NSString stringWithUTF8String:k_w44_mpp_ref_msl], nil, &err);
    id<MTLComputePipelineState> pso_mpp_w44 = (ref_lib && comp) ? host_msl_cps_simd(comp, ref_lib, @"fg_mpp_flow_l1_w44ref", nil, &err) : nil;
    MTL4ArgumentTableDescriptor *ad = [MTL4ArgumentTableDescriptor new];
    ad.maxTextureBindCount = 6; ad.maxSamplerStateBindCount = 1; ad.maxBufferBindCount = 4; ad.initializeBindings = YES;
    id<MTL4ArgumentTable> at = [g_dev newArgumentTableWithDescriptor:ad error:&err];
    CHECK(me_ok && mpp_ok && pso_mpp_w44 != nil && at != nil && sizeof(fg_me_params) == 96,
          "Init: host ME, inline MPP, W44 reference PSO, and 96-byte fg_me_params layout ready");

    // Test (a): Direct sub-crop fg_me_pyramid parity & zero poison bleed
    if (at) {
        CHECK(test_subcrop_pyramid(at),
              "Test (a): direct sub-crop fg_me_pyramid >= 55 dB parity vs blitted g_fg_in with zero exterior poison bleed");
    }

    // Test (c1-c3): Zero-g_fg_win direct-live present parity, RCAS sharpen, and DRS crop move tracking
    CHECK(test_direct_crop_present_unit(),
          "Test (c1-c3): fg_present_direct_crop_m4 matches g_fg_win path (linear/sRGB, origin_ll=0/1, RCAS, DRS crop moves)");

    // Test (d1): fg_mpp_flow_l1 pre-halo static-tile bit-exactness vs W44 baseline
    if (pso_mpp_w44 && at) {
        int ok_d1 = 1;
        ok_d1 &= run_mpp_bitexact_case(pso_mpp_w44, at, 64,  40,  0, 1, "64x40 static");
        ok_d1 &= run_mpp_bitexact_case(pso_mpp_w44, at, 64,  40,  1, 1, "64x40 mixed+corner+border");
        ok_d1 &= run_mpp_bitexact_case(pso_mpp_w44, at, 61,  37,  1, 1, "61x37 OOB-right+bottom mixed");
        ok_d1 &= run_mpp_bitexact_case(pso_mpp_w44, at, 240, 135, 0, 1, "240x135 1080p all-static");
        ok_d1 &= run_mpp_bitexact_case(pso_mpp_w44, at, 240, 135, 1, 0, "240x135 1080p mixed");
        ok_d1 &= run_mpp_bitexact_case(pso_mpp_w44, at, 240, 135, 2, 0, "240x135 1080p dynamic");
        CHECK(ok_d1,
              "Test (d1): fg_mpp_flow_l1 pre-halo static-tile early-out is 100% bit-exact (0 differing bits on static/mixed/OOB)");
    }

    // Test (d2): Apple Silicon GPU microbenchmarks (skip when shader validation is active to keep timing clean & fast)
    if (pso_mpp_w44 && at && !getenv("MTL_SHADER_VALIDATION")) {
        run_w45_gpu_benchmarks(pso_mpp_w44, at);
    }

    // Tests (b) & (c4): Live 120 Hz ProMotion partial-crop prewarm (0 g_fg_in), direct-live present (0 g_fg_win),
    // and lazy g_fg_win allocation/retirement when DM_POST_AA toggles edge <-> off.
    g_test_layer = offscreen_layer();
    mtl_present_layer(OW, OH);
    g_dm_present_link = 1; g_link_started = 1; g_link_owns_layer = 1;
    g_delegate = [NvMetalDisplayLinkDelegate new];
    g_ts = CACurrentMediaTime() + 1.0;

    __block tex_t win_srgb = make_tex(99451, OW, OH, NVN_FORMAT_RGBA8_SRGB);
    __block tex_t dep      = make_tex(99452, OW, OH, NVN_FORMAT_DEPTH32F);
    mtl_tex_init(&win_srgb); mtl_tex_init(&dep);
    static const NSUInteger drs_rect[4] = {0, 0, DRS_W, DRS_H};
    int partial_crop[4] = { 16, 12, OW - 32, OH - 24 };

    test_game_fps = 60; test_screen_hz = 120;
    nvn_fstep_target_put(g_fps_page, 60.0f);
    g_link_hold_until = 0;
    link_sync();

    const double per60 = 1.0 / 60.0;
    void (^enqueue_frame)(float, float, const int *) = ^(float sx, float sy, const int *crop) {
        atomic_fetch_add(&g_cur_frame, 1);
        draw_e2e_scene(sx, sy, crop, tex_mtl(&win_srgb), tex_mtl(&dep));
        id<MTLTexture> dt = tex_mtl(&dep);
        fg_depth_seen(dt, 1, 0.0);
        fg_depth_pass_end(dt, 140, drs_rect);
        uint64_t copy_ev = 0;
        present_enqueue(&win_srgb, per60, crop, &copy_ev);
        if (copy_ev) snap_commit_wait(copy_ev);
    };

    // Frame 0 sets g_fg_captured=1; link_sync() activates 120 Hz link; Frame 1 triggers async interpolator build
    // (fi is still nil on Frame 1 -> no prewarm & no g_fg_in allocated yet!)
    float px = 180.0f, py = 140.0f;
    const float dx = 22.0f, dy = 10.0f;
    enqueue_frame(px, py, partial_crop);
    (void)step_tick_hz(120.0); (void)step_tick_hz(120.0);
    settle();
    g_link_hold_until = 0;
    link_sync();
    enqueue_frame(px, py, partial_crop);
    (void)step_tick_hz(120.0); (void)step_tick_hz(120.0);
    settle();
    for (int i = 0; i < 500 && interp_state() < 2; i++) usleep(10000);

    // Test (b): Force FG_NO_HISTORY on next partial-crop tick -> prewarm runs directly on src with ZERO g_fg_in & ZERO g_fg_win!
    atomic_store(&g_fg_prev_ticket, 0);
    g_fg_me_prewarmed = 0;
    g_fg_me_prev_valid = 0;
    px += dx; py += dy;
    enqueue_frame(px, py, partial_crop);
    (void)step_tick_hz(120.0); (void)step_tick_hz(120.0);
    settle();
    int prewarm_zero_alloc = (interp_state() == 2 && g_fg_me_prewarmed == 1 && g_fg_me_prev_valid == 1 &&
                              g_fg_in == nil && g_fg_win == nil && !gpu_gone());
    printf("Test (b) partial-crop prewarm: prewarmed=%d prev_valid=%d g_fg_in=%d g_fg_win=%d gpu_gone=%d\n",
           g_fg_me_prewarmed, g_fg_me_prev_valid, g_fg_in != nil, g_fg_win != nil, gpu_gone());

    // Immediately next tick generates using prewarmed pyramid (g_fg_me_runs++ on first generated frame!)
    uint64_t me_runs0 = atomic_load(&g_fg_me_runs);
    uint64_t gen0 = g_fg_gate.gen;
    px += dx; py += dy;
    enqueue_frame(px, py, partial_crop);
    id<CAMetalDrawable> d_gen = step_tick_hz(120.0);
    (void)step_tick_hz(120.0);
    settle();
    uint64_t me_runs1 = atomic_load(&g_fg_me_runs);
    uint64_t gen1 = g_fg_gate.gen;
    int prewarm_consumed = (gen1 == gen0 + 1 && me_runs1 == me_runs0 + 1 && g_fg_in != nil && g_fg_win == nil && g_fg_pres_rp != nil);
    printf("Test (b) first live gen after prewarm: gen=%llu->%llu me_runs=%llu->%llu g_fg_in=%d g_fg_win=%d pres_rp=%d\n",
           (unsigned long long)gen0, (unsigned long long)gen1, (unsigned long long)me_runs0, (unsigned long long)me_runs1,
           g_fg_in != nil, g_fg_win != nil, g_fg_pres_rp != nil);
    CHECK(prewarm_zero_alloc && prewarm_consumed,
          "Test (b): partial-crop prewarm allocates zero g_fg_in/g_fg_win and feeds live ME on the very first generated frame");

    // Generate 6 more frames to verify steady-state midpoint tracking with direct-live partial crop (0 g_fg_win)
    for (int step = 0; step < 6; step++) {
        px += dx; py += dy;
        enqueue_frame(px, py, partial_crop);
        d_gen = step_tick_hz(120.0);
        (void)step_tick_hz(120.0);
        settle();
    }
    double gcx = 0, gcy = 0, gnred = 0;
    measure_red_centroid(d_gen.texture, &gcx, &gcy, &gnred);
    // In cropped coordinates, (px - crop_x) maps across [0, OW) via scale OW / crop_w
    double scale_x = (double)OW / (double)partial_crop[2];
    double scale_y = (double)OH / (double)partial_crop[3];
    double mid_x = ((double)px - (double)dx / 2.0 + (double)SQ / 2.0 - (double)partial_crop[0]) * scale_x;
    double mid_y = ((double)py - (double)dy / 2.0 + (double)SQ / 2.0 - (double)partial_crop[1]) * scale_y;
    printf("Test (c4-direct) 120 Hz partial-crop direct-live: g=(%.1f,%.1f) mid=(%.1f,%.1f) red=%.0f g_fg_win=%d\n",
           gcx, gcy, mid_x, mid_y, gnred, g_fg_win != nil);
    CHECK(g_fg_win == nil && fabs(gcx - mid_x) <= 5.0 && fabs(gcy - mid_y) <= 5.0 && gnred >= SQ * SQ * 0.6,
          "Test (c4a): steady-state 120 Hz partial-crop tracks midpoint cleanly with zero g_fg_win");

    // Test (c4b): Lazily allocate g_fg_win when DM_POST_AA=edge is enabled, then retire when turned back off!
    mtl_present_aa_set("edge");
    px += dx; py += dy;
    enqueue_frame(px, py, partial_crop);
    (void)step_tick_hz(120.0);
    (void)step_tick_hz(120.0);
    settle();
    int aa_on_win = (g_fg_win != nil && g_fg_win_tag.w == OW && g_fg_win_tag.h == OH && !gpu_gone());

    mtl_present_aa_set("off");
    px += dx; py += dy;
    enqueue_frame(px, py, partial_crop);
    (void)step_tick_hz(120.0);
    (void)step_tick_hz(120.0);
    settle();
    int aa_off_retired = (g_fg_win == nil && g_fg_win_tag.w == 0 && !gpu_gone());

    fg_trim(3, g_fence);
    int trim_clean = (g_fg_out == nil && g_fg_in == nil && g_fg_win == nil &&
                      g_fg_pres_rp == nil && g_fg_pres_ca0 == nil && !gpu_gone());
    printf("Test (c4b) lazy g_fg_win lifecycle: aa_on_win=%d aa_off_retired=%d trim_clean=%d\n",
           aa_on_win, aa_off_retired, trim_clean);
    CHECK(aa_on_win && aa_off_retired && trim_clean,
          "Test (c4b): g_fg_win lazily allocates under DM_POST_AA=edge, retires cleanly on AA=off, and clears on fg_trim(3)");

    printf("t_w45_framegen_a20_diet (encoding thread %s): %d checks, %d failed\n", rec_on() ? "on" : "off", checks, failed);
    return failed != 0;
}}
