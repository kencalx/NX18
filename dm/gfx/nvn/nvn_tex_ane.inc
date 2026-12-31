// Wave 50 Track 4a (DM_TEX_ANE): Async Upload-Time Dedicated ANE 2D Sprite/Portrait DXT Restoration.
// Strictly restricted to 2D, 1-mip, 1-layer, non-render-target, explicit sRGB BC1/BC2/BC3 textures
// sized 64..1024 px. Runs off the render/submit threads on a bounded max-4 in-flight QOS_CLASS_UTILITY
// serial queue on the dedicated Apple Neural Engine (0% GPU, 0.00 ms gameplay cost).
#include <stdatomic.h>
#include <math.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#ifdef __aarch64__
#include <arm_neon.h>
#endif
#include "nvn_ane.h"
#include "nvn_postaa_tex_pkg.h"
#ifndef NX_DM_GOV_H
#include "../../host/dm_gov.h"
#endif

// Weak fallbacks for dm_copy.c SME2/NEON acceleration so standalone harnesses (e.g. TEX_ANE_STANDALONE)
// link cleanly without dm_copy.c / dm_copy_ssve.S; overridden at link time by strong definitions in dm_copy.c.
#ifndef NX_DM_COPY_H
__attribute__((weak)) int dm_fast_decode_bc_try(uint8_t *dst_rgba, size_t dst_stride, const uint8_t *src_bc,
                                                uint32_t w, uint32_t h, int bc_type) {
    (void)dst_rgba; (void)dst_stride; (void)src_bc; (void)w; (void)h; (void)bc_type;
    return 0;
}
enum { DM_BC4_UNORM = 4, DM_BC4_SNORM = 5, DM_BC5_UNORM = 6, DM_BC5_SNORM = 7 };
__attribute__((weak)) int dm_fast_decode_bc45_try(uint8_t *dst_rgba, size_t dst_stride, const uint8_t *src_bc,
                                                  uint32_t w, uint32_t h, int bc_type) {
    (void)dst_rgba; (void)dst_stride; (void)src_bc; (void)w; (void)h; (void)bc_type;
    return 0;
}
__attribute__((weak)) int dm_fast_rgba8_to_nchw_f16_try(uint16_t *dst_r, uint16_t *dst_g, uint16_t *dst_b,
                                                        const uint8_t *src_rgba, size_t npixels) {
    (void)dst_r; (void)dst_g; (void)dst_b; (void)src_rgba; (void)npixels;
    return 0;
}
__attribute__((weak)) int dm_fast_nchw_f16_delta_to_rgba8_try(uint8_t *dst_rgba, const uint8_t *base_rgba,
                                                              const uint16_t *delta_r, const uint16_t *delta_g,
                                                              const uint16_t *delta_b, size_t npixels,
                                                              uint32_t dz_max_f16_packed) {
    (void)dst_rgba; (void)base_rgba; (void)delta_r; (void)delta_g; (void)delta_b;
    (void)npixels; (void)dz_max_f16_packed;
    return 0;
}
__attribute__((weak)) int dm_fast_rgba8_to_nchw4_f16_2d_try(uint16_t *dst_r, uint16_t *dst_g, uint16_t *dst_b,
                                                            uint16_t *dst_a, const uint8_t *src_rgba,
                                                            size_t src_stride_bytes, size_t dst_row_stride_elems,
                                                            uint32_t row_px, uint32_t nrows) {
    (void)dst_r; (void)dst_g; (void)dst_b; (void)dst_a;
    (void)src_rgba; (void)src_stride_bytes; (void)dst_row_stride_elems; (void)row_px; (void)nrows;
    return 0;
}
__attribute__((weak)) int dm_fast_nchw_f16_delta_to_rgba8_2d_try(uint8_t *dst_rgba, const uint8_t *base_rgba,
                                                                 size_t rgba_stride_bytes,
                                                                 const uint16_t *delta_r, const uint16_t *delta_g,
                                                                 const uint16_t *delta_b,
                                                                 size_t delta_row_stride_elems,
                                                                 uint32_t row_px, uint32_t nrows,
                                                                 uint32_t dz_max_f16_packed) {
    (void)dst_rgba; (void)base_rgba; (void)rgba_stride_bytes;
    (void)delta_r; (void)delta_g; (void)delta_b;
    (void)delta_row_stride_elems; (void)row_px; (void)nrows; (void)dz_max_f16_packed;
    return 0;
}
enum { DM_BC7_UNORM = 8 };
__attribute__((weak)) int dm_fast_decode_bc7_try(uint8_t *dst_rgba, size_t dst_stride, const uint8_t *src_bc,
                                                 uint32_t w, uint32_t h) {
    (void)dst_rgba; (void)dst_stride; (void)src_bc; (void)w; (void)h;
    return 0;
}
__attribute__((weak)) int dm_tex_ane_accum_f16(uint16_t *acc_r, uint16_t *acc_g, uint16_t *acc_b,
                                               const uint8_t *base_rgba,
                                               const uint16_t *delta_r, const uint16_t *delta_g, const uint16_t *delta_b,
                                               const uint16_t *wx_f16, size_t npixels, uint16_t wy_f16,
                                               int first_visit, uint32_t dz_max_f16_packed) {
    (void)acc_r; (void)acc_g; (void)acc_b; (void)base_rgba; (void)delta_r; (void)delta_g; (void)delta_b;
    (void)wx_f16; (void)npixels; (void)wy_f16; (void)first_visit; (void)dz_max_f16_packed;
    return 0;
}
__attribute__((weak)) int dm_tex_ane_norm_rgba8(uint8_t *dst_rgba, const uint8_t *base_rgba,
                                                const uint16_t *acc_r, const uint16_t *acc_g, const uint16_t *acc_b,
                                                const uint16_t *inv_wx_f16, size_t npixels, uint16_t row_sc_f16) {
    (void)dst_rgba; (void)base_rgba; (void)acc_r; (void)acc_g; (void)acc_b;
    (void)inv_wx_f16; (void)npixels; (void)row_sc_f16;
    return 0;
}
#endif

static inline uint32_t tex_ane_gov_trim_tier(void) {
#ifndef NX_DM_GOV_STRONG
    if (!&dm_gov_ctrl_line_) return 0u;
#endif
    return atomic_load_explicit(&dm_gov_ctrl_line_.trim_tier, memory_order_relaxed);
}
#define TEX_ANE_DZ_MAX_F16_PACKED 0x7BFF1C19u

static inline int tex_ane_subtick_yield_wanted(void) {
#ifdef NX_GOV_AHC_QUALITY_BOOST
    if (dm_gov_quality_boost()) return 0;
#endif
#ifndef NX_DM_GOV_STRONG
    if (!&dm_gov_telem_line_) return 0;
#endif
    uint32_t bp = atomic_load_explicit(&dm_gov_telem_line_.burst_pulse, memory_order_relaxed);
    uint32_t pr = atomic_load_explicit(&dm_gov_telem_line_.pre_ramp_pulse, memory_order_relaxed);
    return (bp != 0u) || ((pr & 0x7u) != 0u);
}

static inline int tex_ane_fmt_kind(MTLPixelFormat pf) {
    if (pf == MTLPixelFormatBC1_RGBA_sRGB) return 1;
    if (pf == MTLPixelFormatBC2_RGBA_sRGB) return 2;
    if (pf == MTLPixelFormatBC3_RGBA_sRGB) return 3;
    return 0;
}

static inline int tex_ane_bc45_kind(MTLPixelFormat pf) {
    if (pf == MTLPixelFormatBC4_RUnorm) return DM_BC4_UNORM;
    if (pf == MTLPixelFormatBC4_RSnorm) return DM_BC4_SNORM;
    if (pf == MTLPixelFormatBC5_RGUnorm) return DM_BC5_UNORM;
    if (pf == MTLPixelFormatBC5_RGSnorm) return DM_BC5_SNORM;
    return 0;
}

static inline int tex_ane_eligible_desc(MTLTextureType tt, MTLPixelFormat pf,
                                        NSUInteger w, NSUInteger h,
                                        NSUInteger levels, NSUInteger layers,
                                        NSUInteger samples, int gpu_written) {
    if (tt != MTLTextureType2D || levels != 1 || layers != 1 || samples > 1 || gpu_written) return 0;
    if (!tex_ane_fmt_kind(pf)) return 0;
    if (w < 64 || h < 64 || w > 1024 || h > 1024) return 0;
    if ((w & 3u) != 0 || (h & 3u) != 0) return 0;
    return 1;
}

static inline void tex_ane_rgb565(uint16_t c, uint8_t rgb[3]) {
    uint32_t r = (c >> 11) & 31u;
    uint32_t g = (c >> 5) & 63u;
    uint32_t b = c & 31u;
    rgb[0] = (uint8_t)((r << 3) | (r >> 2));
    rgb[1] = (uint8_t)((g << 2) | (g >> 4));
    rgb[2] = (uint8_t)((b << 3) | (b >> 2));
}

static inline uint8_t tex_ane_div3(uint32_t x) { return (uint8_t)((x * 21846u) >> 16u); }
static inline uint8_t tex_ane_div5(uint32_t x) { return (uint8_t)((x * 13108u) >> 16u); }
static inline uint8_t tex_ane_div7(uint32_t x) { return (uint8_t)((x * 9363u) >> 16u); }

static inline void tex_ane_bc45_chan_scalar(const uint8_t *ch, int is_snorm, uint8_t out16[16]) {
    uint8_t pal[8];
    uint32_t u0 = is_snorm ? (uint32_t)(ch[0] ^ 0x80u) : (uint32_t)ch[0];
    uint32_t u1 = is_snorm ? (uint32_t)(ch[1] ^ 0x80u) : (uint32_t)ch[1];
    if (is_snorm) {
        if (u0 == 0u) u0 = 1u;
        if (u1 == 0u) u1 = 1u;
    }
    pal[0] = (uint8_t)u0;
    pal[1] = (uint8_t)u1;
    if (u0 > u1) {
        pal[2] = tex_ane_div7(6u * u0 + 1u * u1 + 3u);
        pal[3] = tex_ane_div7(5u * u0 + 2u * u1 + 3u);
        pal[4] = tex_ane_div7(4u * u0 + 3u * u1 + 3u);
        pal[5] = tex_ane_div7(3u * u0 + 4u * u1 + 3u);
        pal[6] = tex_ane_div7(2u * u0 + 5u * u1 + 3u);
        pal[7] = tex_ane_div7(1u * u0 + 6u * u1 + 3u);
    } else {
        pal[2] = tex_ane_div5(4u * u0 + 1u * u1 + 2u);
        pal[3] = tex_ane_div5(3u * u0 + 2u * u1 + 2u);
        pal[4] = tex_ane_div5(2u * u0 + 3u * u1 + 2u);
        pal[5] = tex_ane_div5(1u * u0 + 4u * u1 + 2u);
        pal[6] = is_snorm ? 1u : 0u;
        pal[7] = 255u;
    }
    if (is_snorm) {
        for (int i = 0; i < 8; i++) pal[i] = (uint8_t)((pal[i] - 1u) + (pal[i] >> 7));
    }
    uint32_t lo24 = (uint32_t)ch[2] | ((uint32_t)ch[3] << 8) | ((uint32_t)ch[4] << 16);
    uint32_t hi24 = (uint32_t)ch[5] | ((uint32_t)ch[6] << 8) | ((uint32_t)ch[7] << 16);
    for (int i = 0; i < 8; i++) {
        out16[i] = pal[(lo24 >> (i * 3)) & 7u];
        out16[8 + i] = pal[(hi24 >> (i * 3)) & 7u];
    }
}

static void tex_ane_decode_bc45_scalar(int kind, const uint8_t *src, uint32_t w, uint32_t h, uint8_t *rgba_out) {
    const uint32_t bw = (w + 3u) >> 2, bh = (h + 3u) >> 2;
    const int is_snorm = (kind & 1) != 0;
    const int is_bc5 = (kind >= DM_BC5_UNORM);
    const uint32_t bpb = is_bc5 ? 16u : 8u;
    for (uint32_t by = 0; by < bh; by++) {
        const uint32_t y0 = by * 4u;
        const uint32_t rem_y = (h - y0 < 4u) ? (h - y0) : 4u;
        for (uint32_t bx = 0; bx < bw; bx++) {
            const uint32_t x0 = bx * 4u;
            const uint32_t rem_x = (w - x0 < 4u) ? (w - x0) : 4u;
            const uint8_t *blk = src + ((size_t)by * bw + bx) * bpb;
            uint8_t r16[16], g16[16];
            tex_ane_bc45_chan_scalar(blk, is_snorm, r16);
            if (is_bc5) tex_ane_bc45_chan_scalar(blk + 8, is_snorm, g16);
            else memset(g16, 0, sizeof(g16));
            for (uint32_t ty = 0; ty < rem_y; ty++) {
                uint8_t *row = rgba_out + ((size_t)(y0 + ty) * w + x0) * 4u;
                for (uint32_t tx = 0; tx < rem_x; tx++) {
                    uint32_t idx = ty * 4u + tx;
                    row[tx * 4u + 0u] = r16[idx];
                    row[tx * 4u + 1u] = g16[idx];
                    row[tx * 4u + 2u] = 0u;
                    row[tx * 4u + 3u] = 255u;
                }
            }
        }
    }
}

static void tex_ane_decode_bc(int kind, const uint8_t *src, uint32_t w, uint32_t h, uint8_t *rgba_out) {
    if (kind == DM_BC7_UNORM) {
        if (dm_fast_decode_bc7_try(rgba_out, (size_t)w * 4u, src, w, h)) return;
        memset(rgba_out, 0, (size_t)w * (size_t)h * 4u);
        return;
    }
    if (kind >= DM_BC4_UNORM && kind <= DM_BC5_SNORM) {
        if (dm_fast_decode_bc45_try(rgba_out, (size_t)w * 4u, src, w, h, kind)) return;
        tex_ane_decode_bc45_scalar(kind, src, w, h, rgba_out);
        return;
    }
    if (dm_fast_decode_bc_try(rgba_out, (size_t)w * 4u, src, w, h, kind)) return;
    const uint32_t bw = w >> 2, bh = h >> 2;
    const uint32_t bpb = (kind == 1) ? 8u : 16u;
    for (uint32_t by = 0; by < bh; by++) {
        for (uint32_t bx = 0; bx < bw; bx++) {
            const uint8_t *blk = src + ((size_t)by * bw + bx) * bpb;
            const uint8_t *cblk = (kind == 1) ? blk : (blk + 8);

            uint8_t alpha[16];
            if (kind == 1) {
                memset(alpha, 255, 16);
            } else if (kind == 2) {
                for (int i = 0; i < 8; i++) {
                    alpha[i * 2 + 0] = (uint8_t)((blk[i] & 0x0Fu) * 17u);
                    alpha[i * 2 + 1] = (uint8_t)((blk[i] >> 4) * 17u);
                }
            } else {
                uint8_t a0 = blk[0], a1 = blk[1];
                uint8_t ap[8];
                ap[0] = a0; ap[1] = a1;
                if (a0 > a1) {
                    ap[2] = tex_ane_div7(6u * a0 + 1u * a1 + 3u);
                    ap[3] = tex_ane_div7(5u * a0 + 2u * a1 + 3u);
                    ap[4] = tex_ane_div7(4u * a0 + 3u * a1 + 3u);
                    ap[5] = tex_ane_div7(3u * a0 + 4u * a1 + 3u);
                    ap[6] = tex_ane_div7(2u * a0 + 5u * a1 + 3u);
                    ap[7] = tex_ane_div7(1u * a0 + 6u * a1 + 3u);
                } else {
                    ap[2] = tex_ane_div5(4u * a0 + 1u * a1 + 2u);
                    ap[3] = tex_ane_div5(3u * a0 + 2u * a1 + 2u);
                    ap[4] = tex_ane_div5(2u * a0 + 3u * a1 + 2u);
                    ap[5] = tex_ane_div5(1u * a0 + 4u * a1 + 2u);
                    ap[6] = 0u; ap[7] = 255u;
                }
                uint64_t abits = 0;
                for (int i = 0; i < 6; i++) abits |= ((uint64_t)blk[2 + i]) << (i * 8);
                for (int i = 0; i < 16; i++) alpha[i] = ap[(abits >> (i * 3)) & 7u];
            }

            uint16_t c0 = (uint16_t)cblk[0] | ((uint16_t)cblk[1] << 8);
            uint16_t c1 = (uint16_t)cblk[2] | ((uint16_t)cblk[3] << 8);
            uint8_t pal[4][4];
            tex_ane_rgb565(c0, pal[0]); pal[0][3] = 255;
            tex_ane_rgb565(c1, pal[1]); pal[1][3] = 255;
            if (kind != 1 || c0 > c1) {
                for (int ch = 0; ch < 3; ch++) {
                    pal[2][ch] = tex_ane_div3(2u * pal[0][ch] + pal[1][ch] + 1u);
                    pal[3][ch] = tex_ane_div3(pal[0][ch] + 2u * pal[1][ch] + 1u);
                }
                pal[2][3] = 255; pal[3][3] = 255;
            } else {
                for (int ch = 0; ch < 3; ch++) {
                    pal[2][ch] = (uint8_t)((pal[0][ch] + pal[1][ch]) >> 1);
                    pal[3][ch] = 0;
                }
                pal[2][3] = 255; pal[3][3] = 0;
            }
            uint32_t bits = (uint32_t)cblk[4] | ((uint32_t)cblk[5] << 8) |
                            ((uint32_t)cblk[6] << 16) | ((uint32_t)cblk[7] << 24);
            for (uint32_t ty = 0; ty < 4; ty++) {
                uint8_t *row = rgba_out + ((size_t)(by * 4u + ty) * w + bx * 4u) * 4u;
                for (uint32_t tx = 0; tx < 4; tx++) {
                    uint32_t idx = ty * 4u + tx;
                    uint32_t sel = (bits >> (idx * 2u)) & 3u;
                    row[tx * 4u + 0u] = pal[sel][0];
                    row[tx * 4u + 1u] = pal[sel][1];
                    row[tx * 4u + 2u] = pal[sel][2];
                    row[tx * 4u + 3u] = (kind == 1) ? pal[sel][3] : alpha[idx];
                }
            }
        }
    }
}

#if defined(__aarch64__) && defined(__ARM_FEATURE_FP16_VECTOR_ARITHMETIC)
static inline void tex_ane_store_u8x16_to_f16(uint8x16_t v, float16x8_t scale, _Float16 *dst) {
    float16_t *fd = (float16_t *)(void *)dst;
    float16x8_t h0 = vmulq_f16(vcvtq_f16_u16(vmovl_u8(vget_low_u8(v))), scale);
    float16x8_t h1 = vmulq_f16(vcvtq_f16_u16(vmovl_u8(vget_high_u8(v))), scale);
    vst1q_f16(fd, h0);
    vst1q_f16(fd + 8, h1);
}

static inline float16x8_t tex_ane_clean_delta_f16x8(float16x8_t d, float16x8_t vdz, float16x8_t vmaxf16) {
    float16x8_t ad = vabsq_f16(d);
    uint16x8_t ok = vandq_u16(vcgeq_f16(ad, vdz), vcleq_f16(ad, vmaxf16));
    return vreinterpretq_f16_u16(vandq_u16(ok, vreinterpretq_u16_f16(d)));
}

static inline uint8x16_t tex_ane_f16x8x2_to_u8x16(float16x8_t f0, float16x8_t f1) {
    uint16x8_t u0 = vcvtnq_u16_f16(f0);
    uint16x8_t u1 = vcvtnq_u16_f16(f1);
    return vcombine_u8(vqmovn_u16(u0), vqmovn_u16(u1));
}

static inline uint8x16_t tex_ane_apply_chan_u8x16_f16(uint8x16_t base_u8, const _Float16 *delta_src,
                                                      float16x8_t v255, float16x8_t vzero,
                                                      float16x8_t vdz, float16x8_t vmaxf16) {
    const float16_t *fs = (const float16_t *)(const void *)delta_src;
    float16x8_t d0 = tex_ane_clean_delta_f16x8(vld1q_f16(fs), vdz, vmaxf16);
    float16x8_t d1 = tex_ane_clean_delta_f16x8(vld1q_f16(fs + 8), vdz, vmaxf16);
    float16x8_t b0 = vcvtq_f16_u16(vmovl_u8(vget_low_u8(base_u8)));
    float16x8_t b1 = vcvtq_f16_u16(vmovl_u8(vget_high_u8(base_u8)));
    float16x8_t f0 = vminq_f16(vmaxq_f16(vfmaq_f16(b0, d0, v255), vzero), v255);
    float16x8_t f1 = vminq_f16(vmaxq_f16(vfmaq_f16(b1, d1, v255), vzero), v255);
    return tex_ane_f16x8x2_to_u8x16(f0, f1);
}

static inline void tex_ane_accum_chan_f16x16_w_f16(uint8x16_t base_u8, const _Float16 *delta_src,
                                                   _Float16 *acc_dst, int first_visit,
                                                   float16x8_t w0, float16x8_t w1,
                                                   float16x8_t vinv255, float16x8_t vzero, float16x8_t vone,
                                                   float16x8_t vdz, float16x8_t vmaxf16) {
    const float16_t *fs = (const float16_t *)(const void *)delta_src;
    float16_t *ad = (float16_t *)(void *)acc_dst;
    float16x8_t d0 = tex_ane_clean_delta_f16x8(vld1q_f16(fs), vdz, vmaxf16);
    float16x8_t d1 = tex_ane_clean_delta_f16x8(vld1q_f16(fs + 8), vdz, vmaxf16);
    float16x8_t b0 = vcvtq_f16_u16(vmovl_u8(vget_low_u8(base_u8)));
    float16x8_t b1 = vcvtq_f16_u16(vmovl_u8(vget_high_u8(base_u8)));
    float16x8_t v0 = vminq_f16(vmaxq_f16(vfmaq_f16(d0, b0, vinv255), vzero), vone);
    float16x8_t v1 = vminq_f16(vmaxq_f16(vfmaq_f16(d1, b1, vinv255), vzero), vone);
    if (first_visit) {
        vst1q_f16(ad,     vmulq_f16(v0, w0));
        vst1q_f16(ad + 8, vmulq_f16(v1, w1));
    } else {
        vst1q_f16(ad,     vfmaq_f16(vld1q_f16(ad),     v0, w0));
        vst1q_f16(ad + 8, vfmaq_f16(vld1q_f16(ad + 8), v1, w1));
    }
}

static inline void tex_ane_accum_chan_f16x16_f16(uint8x16_t base_u8, const _Float16 *delta_src,
                                                 _Float16 *acc_dst, int first_visit, float16x8_t vwy,
                                                 float16x8_t vinv255, float16x8_t vzero, float16x8_t vone,
                                                 float16x8_t vdz, float16x8_t vmaxf16) {
    tex_ane_accum_chan_f16x16_w_f16(base_u8, delta_src, acc_dst, first_visit, vwy, vwy,
                                    vinv255, vzero, vone, vdz, vmaxf16);
}
#elif defined(__aarch64__)
static inline void tex_ane_store_u8x16_to_f16(uint8x16_t v, float32x4_t scale, _Float16 *dst) {
    uint16x8_t lo16 = vmovl_u8(vget_low_u8(v));
    uint16x8_t hi16 = vmovl_u8(vget_high_u8(v));
    float16x4_t h0 = vcvt_f16_f32(vmulq_f32(vcvtq_f32_u32(vmovl_u16(vget_low_u16(lo16))), scale));
    float16x4_t h1 = vcvt_f16_f32(vmulq_f32(vcvtq_f32_u32(vmovl_u16(vget_high_u16(lo16))), scale));
    float16x4_t h2 = vcvt_f16_f32(vmulq_f32(vcvtq_f32_u32(vmovl_u16(vget_low_u16(hi16))), scale));
    float16x4_t h3 = vcvt_f16_f32(vmulq_f32(vcvtq_f32_u32(vmovl_u16(vget_high_u16(hi16))), scale));
    float16_t *fd = (float16_t *)(void *)dst;
    vst1q_f16(fd, vcombine_f16(h0, h1));
    vst1q_f16(fd + 8, vcombine_f16(h2, h3));
}

static inline float32x4_t tex_ane_clean_delta_f32x4(float32x4_t d, float32x4_t vdz, float32x4_t vmaxf16) {
    float32x4_t ad = vabsq_f32(d);
    uint32x4_t ok = vandq_u32(vcgeq_f32(ad, vdz), vcleq_f32(ad, vmaxf16));
    return vreinterpretq_f32_u32(vandq_u32(ok, vreinterpretq_u32_f32(d)));
}

static inline uint8x16_t tex_ane_f32x4x4_to_u8x16(float32x4_t f0, float32x4_t f1,
                                                  float32x4_t f2, float32x4_t f3) {
    uint32x4_t u0 = vcvtq_u32_f32(vrndnq_f32(f0));
    uint32x4_t u1 = vcvtq_u32_f32(vrndnq_f32(f1));
    uint32x4_t u2 = vcvtq_u32_f32(vrndnq_f32(f2));
    uint32x4_t u3 = vcvtq_u32_f32(vrndnq_f32(f3));
    uint16x8_t p01 = vcombine_u16(vqmovn_u32(u0), vqmovn_u32(u1));
    uint16x8_t p23 = vcombine_u16(vqmovn_u32(u2), vqmovn_u32(u3));
    return vcombine_u8(vqmovn_u16(p01), vqmovn_u16(p23));
}

static inline uint8x16_t tex_ane_apply_chan_u8x16(uint8x16_t base_u8, const _Float16 *delta_src,
                                                  float32x4_t vinv255, float32x4_t v255,
                                                  float32x4_t vzero, float32x4_t vone,
                                                  float32x4_t vdz, float32x4_t vmaxf16) {
    const float16_t *fs = (const float16_t *)(const void *)delta_src;
    float16x8_t dh0 = vld1q_f16(fs);
    float16x8_t dh1 = vld1q_f16(fs + 8);
    uint16x8_t lo16 = vmovl_u8(vget_low_u8(base_u8));
    uint16x8_t hi16 = vmovl_u8(vget_high_u8(base_u8));

    float32x4_t b0 = vmulq_f32(vcvtq_f32_u32(vmovl_u16(vget_low_u16(lo16))), vinv255);
    float32x4_t b1 = vmulq_f32(vcvtq_f32_u32(vmovl_u16(vget_high_u16(lo16))), vinv255);
    float32x4_t b2 = vmulq_f32(vcvtq_f32_u32(vmovl_u16(vget_low_u16(hi16))), vinv255);
    float32x4_t b3 = vmulq_f32(vcvtq_f32_u32(vmovl_u16(vget_high_u16(hi16))), vinv255);

    float32x4_t d0 = tex_ane_clean_delta_f32x4(vcvt_f32_f16(vget_low_f16(dh0)), vdz, vmaxf16);
    float32x4_t d1 = tex_ane_clean_delta_f32x4(vcvt_f32_f16(vget_high_f16(dh0)), vdz, vmaxf16);
    float32x4_t d2 = tex_ane_clean_delta_f32x4(vcvt_f32_f16(vget_low_f16(dh1)), vdz, vmaxf16);
    float32x4_t d3 = tex_ane_clean_delta_f32x4(vcvt_f32_f16(vget_high_f16(dh1)), vdz, vmaxf16);

    float32x4_t f0 = vmulq_f32(vminq_f32(vmaxq_f32(vaddq_f32(b0, d0), vzero), vone), v255);
    float32x4_t f1 = vmulq_f32(vminq_f32(vmaxq_f32(vaddq_f32(b1, d1), vzero), vone), v255);
    float32x4_t f2 = vmulq_f32(vminq_f32(vmaxq_f32(vaddq_f32(b2, d2), vzero), vone), v255);
    float32x4_t f3 = vmulq_f32(vminq_f32(vmaxq_f32(vaddq_f32(b3, d3), vzero), vone), v255);

    return tex_ane_f32x4x4_to_u8x16(f0, f1, f2, f3);
}

static inline void tex_ane_accum_chan_f16x16_w(uint8x16_t base_u8, const _Float16 *delta_src,
                                               _Float16 *acc_dst, int first_visit,
                                               float32x4_t w0, float32x4_t w1, float32x4_t w2, float32x4_t w3,
                                               float32x4_t vinv255, float32x4_t vzero, float32x4_t vone,
                                               float32x4_t vdz, float32x4_t vmaxf16) {
    const float16_t *fs = (const float16_t *)(const void *)delta_src;
    float16_t *ad = (float16_t *)(void *)acc_dst;
    float16x8_t dh0 = vld1q_f16(fs);
    float16x8_t dh1 = vld1q_f16(fs + 8);
    uint16x8_t lo16 = vmovl_u8(vget_low_u8(base_u8));
    uint16x8_t hi16 = vmovl_u8(vget_high_u8(base_u8));

    float32x4_t b0 = vmulq_f32(vcvtq_f32_u32(vmovl_u16(vget_low_u16(lo16))), vinv255);
    float32x4_t b1 = vmulq_f32(vcvtq_f32_u32(vmovl_u16(vget_high_u16(lo16))), vinv255);
    float32x4_t b2 = vmulq_f32(vcvtq_f32_u32(vmovl_u16(vget_low_u16(hi16))), vinv255);
    float32x4_t b3 = vmulq_f32(vcvtq_f32_u32(vmovl_u16(vget_high_u16(hi16))), vinv255);

    float32x4_t d0 = tex_ane_clean_delta_f32x4(vcvt_f32_f16(vget_low_f16(dh0)), vdz, vmaxf16);
    float32x4_t d1 = tex_ane_clean_delta_f32x4(vcvt_f32_f16(vget_high_f16(dh0)), vdz, vmaxf16);
    float32x4_t d2 = tex_ane_clean_delta_f32x4(vcvt_f32_f16(vget_low_f16(dh1)), vdz, vmaxf16);
    float32x4_t d3 = tex_ane_clean_delta_f32x4(vcvt_f32_f16(vget_high_f16(dh1)), vdz, vmaxf16);

    float32x4_t v0 = vminq_f32(vmaxq_f32(vaddq_f32(b0, d0), vzero), vone);
    float32x4_t v1 = vminq_f32(vmaxq_f32(vaddq_f32(b1, d1), vzero), vone);
    float32x4_t v2 = vminq_f32(vmaxq_f32(vaddq_f32(b2, d2), vzero), vone);
    float32x4_t v3 = vminq_f32(vmaxq_f32(vaddq_f32(b3, d3), vzero), vone);

    float16x4_t o0, o1, o2, o3;
    if (first_visit) {
        o0 = vcvt_f16_f32(vmulq_f32(v0, w0));
        o1 = vcvt_f16_f32(vmulq_f32(v1, w1));
        o2 = vcvt_f16_f32(vmulq_f32(v2, w2));
        o3 = vcvt_f16_f32(vmulq_f32(v3, w3));
    } else {
        float16x8_t ah0 = vld1q_f16(ad);
        float16x8_t ah1 = vld1q_f16(ad + 8);
        o0 = vcvt_f16_f32(vfmaq_f32(vcvt_f32_f16(vget_low_f16(ah0)), v0, w0));
        o1 = vcvt_f16_f32(vfmaq_f32(vcvt_f32_f16(vget_high_f16(ah0)), v1, w1));
        o2 = vcvt_f16_f32(vfmaq_f32(vcvt_f32_f16(vget_low_f16(ah1)), v2, w2));
        o3 = vcvt_f16_f32(vfmaq_f32(vcvt_f32_f16(vget_high_f16(ah1)), v3, w3));
    }
    vst1q_f16(ad, vcombine_f16(o0, o1));
    vst1q_f16(ad + 8, vcombine_f16(o2, o3));
}

static inline void tex_ane_accum_chan_f16x16(uint8x16_t base_u8, const _Float16 *delta_src,
                                             _Float16 *acc_dst, int first_visit, float32x4_t vwy,
                                             float32x4_t vinv255, float32x4_t vzero, float32x4_t vone,
                                             float32x4_t vdz, float32x4_t vmaxf16) {
    tex_ane_accum_chan_f16x16_w(base_u8, delta_src, acc_dst, first_visit, vwy, vwy, vwy, vwy,
                                vinv255, vzero, vone, vdz, vmaxf16);
}
#endif

static void tex_ane_pack_tile_f16(const uint8_t *in_rgba, uint32_t w, uint32_t h,
                                  uint32_t x0, uint32_t y0, _Float16 *in_f16) {
    enum { TILE = 256 };
    const size_t plane = (size_t)TILE * TILE;
    const uint32_t valid_x = (x0 < w) ? ((w - x0 < TILE) ? (w - x0) : TILE) : 0u;
    const uint32_t valid_y = (y0 < h) ? ((h - y0 < TILE) ? (h - y0) : TILE) : 0u;
#if defined(__aarch64__) && defined(__ARM_FEATURE_FP16_VECTOR_ARITHMETIC)
    const float16x8_t vinv255 = vdupq_n_f16((float16_t)(1.0f / 255.0f));
#elif defined(__aarch64__)
    const float32x4_t vinv255 = vdupq_n_f32(1.0f / 255.0f);
#endif
    if (valid_x > 0u && valid_y > 0u &&
        dm_fast_rgba8_to_nchw4_f16_2d_try((uint16_t *)(void *)(in_f16 + 0u * plane),
                                          (uint16_t *)(void *)(in_f16 + 1u * plane),
                                          (uint16_t *)(void *)(in_f16 + 2u * plane),
                                          (uint16_t *)(void *)(in_f16 + 3u * plane),
                                          in_rgba + ((size_t)y0 * w + x0) * 4u,
                                          (size_t)w * 4u, TILE, valid_x, valid_y)) {
        if (valid_x < TILE) {
            for (uint32_t ly = 0; ly < valid_y; ly++) {
                size_t roff = (size_t)ly * TILE;
                _Float16 e0 = in_f16[0u * plane + roff + (valid_x - 1u)];
                _Float16 e1 = in_f16[1u * plane + roff + (valid_x - 1u)];
                _Float16 e2 = in_f16[2u * plane + roff + (valid_x - 1u)];
                _Float16 e3 = in_f16[3u * plane + roff + (valid_x - 1u)];
                for (uint32_t bx = valid_x; bx < TILE; bx++) {
                    size_t idx = roff + bx;
                    in_f16[0u * plane + idx] = e0;
                    in_f16[1u * plane + idx] = e1;
                    in_f16[2u * plane + idx] = e2;
                    in_f16[3u * plane + idx] = e3;
                }
            }
        }
    } else {
    for (uint32_t ly = 0; ly < valid_y; ly++) {
        const uint8_t *srow = in_rgba + (size_t)(y0 + ly) * w * 4u;
        size_t roff = (size_t)ly * TILE;
        uint32_t lx = 0;
#ifdef __aarch64__
        for (; lx + 16u <= valid_x; lx += 16u) {
            uint8x16x4_t px = vld4q_u8(srow + (size_t)(x0 + lx) * 4u);
            tex_ane_store_u8x16_to_f16(px.val[0], vinv255, in_f16 + 0u * plane + roff + lx);
            tex_ane_store_u8x16_to_f16(px.val[1], vinv255, in_f16 + 1u * plane + roff + lx);
            tex_ane_store_u8x16_to_f16(px.val[2], vinv255, in_f16 + 2u * plane + roff + lx);
            tex_ane_store_u8x16_to_f16(px.val[3], vinv255, in_f16 + 3u * plane + roff + lx);
        }
#endif
        for (; lx < valid_x; lx++) {
            const uint8_t *px = srow + (size_t)(x0 + lx) * 4u;
            size_t idx = roff + lx;
            in_f16[0u * plane + idx] = (_Float16)(px[0] * (1.0f / 255.0f));
            in_f16[1u * plane + idx] = (_Float16)(px[1] * (1.0f / 255.0f));
            in_f16[2u * plane + idx] = (_Float16)(px[2] * (1.0f / 255.0f));
            in_f16[3u * plane + idx] = (_Float16)(px[3] * (1.0f / 255.0f));
        }
        if (valid_x < TILE) {
            const uint8_t *edge = srow + (size_t)(w - 1u) * 4u;
            _Float16 e0 = (_Float16)(edge[0] * (1.0f / 255.0f));
            _Float16 e1 = (_Float16)(edge[1] * (1.0f / 255.0f));
            _Float16 e2 = (_Float16)(edge[2] * (1.0f / 255.0f));
            _Float16 e3 = (_Float16)(edge[3] * (1.0f / 255.0f));
            for (uint32_t bx = valid_x; bx < TILE; bx++) {
                size_t idx = roff + bx;
                in_f16[0u * plane + idx] = e0;
                in_f16[1u * plane + idx] = e1;
                in_f16[2u * plane + idx] = e2;
                in_f16[3u * plane + idx] = e3;
            }
        }
    }
    }
    if (valid_y > 0u && valid_y < TILE) {
        size_t src_roff = (size_t)(valid_y - 1u) * TILE;
        for (uint32_t ly = valid_y; ly < TILE; ly++) {
            size_t dst_roff = (size_t)ly * TILE;
            for (size_t c = 0; c < 4u; c++) {
                memcpy(in_f16 + c * plane + dst_roff,
                       in_f16 + c * plane + src_roff,
                       (size_t)TILE * sizeof(_Float16));
            }
        }
    }
}

// Persistent 64 B-aligned FP16 tile + multi-tile acc_rgb scratch buffers:
// borrowed lock-free via atomic_exchange so steady-state tex_ane avoids per-texture malloc/free,
// breaks L1D set conflicts with +64 _Float16 (+128 B) plane stride padding, and hits nvn_ane.m's
// zero-copy MLMultiArray slot cache on identical 64 B-aligned addresses.
_Alignas(128) static union { _Atomic(void *) ptr; char pad[128]; } g_tex_ane_tile_scratch;
_Alignas(128) static union { _Atomic(void *) ptr; char pad[128]; } g_tex_ane_acc_scratch;

static inline _Float16 *tex_ane_tile_take(size_t bytes) {
    void *p = atomic_exchange_explicit(&g_tex_ane_tile_scratch.ptr, NULL, memory_order_acq_rel);
    if (!p) {
        size_t aligned_bytes = (bytes + 16383u) & ~(size_t)16383u;
        if (posix_memalign(&p, 16384u, aligned_bytes) != 0) p = NULL;
    }
    return (_Float16 *)p;
}

#ifdef TEX_ANE_STANDALONE
__attribute__((weak)) void nvn_ane_clear_cache(nvn_ane_model_t *m) { (void)m; }
#endif

static inline void tex_ane_tile_put(nvn_ane_model_t *m, _Float16 *buf) {
    if (!buf) return;
    void *expected = NULL;
    if (!atomic_compare_exchange_strong_explicit(&g_tex_ane_tile_scratch.ptr, &expected, (void *)buf,
                                                 memory_order_release, memory_order_relaxed)) {
        if (m && nvn_ane_clear_cache) nvn_ane_clear_cache(m);
        free(buf);
    }
}

static inline _Float16 *tex_ane_acc_take(size_t bytes) {
    void *raw = atomic_exchange_explicit(&g_tex_ane_acc_scratch.ptr, NULL, memory_order_acq_rel);
    if (raw && ((const size_t *)raw)[0] >= bytes) {
        return (_Float16 *)(void *)((uint8_t *)raw + 64u);
    }
    free(raw);
    raw = NULL;
    if (posix_memalign(&raw, 64u, 64u + bytes) != 0 || !raw) return NULL;
    ((size_t *)raw)[0] = bytes;
    return (_Float16 *)(void *)((uint8_t *)raw + 64u);
}

static inline void tex_ane_acc_put(_Float16 *buf) {
    if (!buf) return;
    void *raw = (void *)((uint8_t *)(void *)buf - 64u);
    void *expected = NULL;
    if (!atomic_compare_exchange_strong_explicit(&g_tex_ane_acc_scratch.ptr, &expected, raw,
                                                 memory_order_release, memory_order_relaxed)) {
        free(raw);
    }
}

static inline void tex_ane_tile_free(void) {
    void *p = atomic_exchange_explicit(&g_tex_ane_tile_scratch.ptr, NULL, memory_order_acq_rel);
    free(p);
    void *a = atomic_exchange_explicit(&g_tex_ane_acc_scratch.ptr, NULL, memory_order_acq_rel);
    free(a);
}

static inline void tex_ane_norm_span(const _Float16 *acc_rgb, size_t acc_plane,
                                     const uint8_t *in_rgba, uint8_t *out_rgba,
                                     size_t prow, uint32_t x0, uint32_t x1,
                                     float row_sc, const float *inv_wx
#if defined(__aarch64__) && defined(__ARM_FEATURE_FP16_VECTOR_ARITHMETIC)
                                     , const _Float16 *inv_wx_h,
                                     float16x8_t vzero_h, float16x8_t v255_h
#elif defined(__aarch64__)
                                     , float32x4_t vzero_f, float32x4_t v255_f
#endif
                                     ) {
#if defined(__aarch64__) && defined(__ARM_FEATURE_FP16_VECTOR_ARITHMETIC)
    if (x1 > x0) {
        uint32_t span = x1 - x0;
        if (span >= 64u) {
            _Float16 rsc_h = (_Float16)row_sc;
            uint16_t rsc_u16;
            memcpy(&rsc_u16, &rsc_h, 2);
            size_t idx0 = prow + x0;
            if (dm_tex_ane_norm_rgba8(out_rgba + idx0 * 4u, in_rgba + idx0 * 4u,
                                      (const uint16_t *)(const void *)(acc_rgb + 0u * acc_plane + idx0),
                                      (const uint16_t *)(const void *)(acc_rgb + 1u * acc_plane + idx0),
                                      (const uint16_t *)(const void *)(acc_rgb + 2u * acc_plane + idx0),
                                      (const uint16_t *)(const void *)(inv_wx_h + x0),
                                      span, rsc_u16)) {
                return;
            }
        }
    }
#endif
    uint32_t x = x0;
#if defined(__aarch64__) && defined(__ARM_FEATURE_FP16_VECTOR_ARITHMETIC)
    const float16x8_t vrow_sc = vdupq_n_f16((float16_t)row_sc);
    const float16_t *iwx = (const float16_t *)(const void *)inv_wx_h;
    for (; x + 16u <= x1; x += 16u) {
        size_t idx = prow + x;
        float16x8_t sc0 = vmulq_f16(vld1q_f16(iwx + x), vrow_sc);
        float16x8_t sc1 = vmulq_f16(vld1q_f16(iwx + x + 8u), vrow_sc);
        uint8x16x4_t dst;
        for (size_t c = 0; c < 3u; c++) {
            const float16_t *ac = (const float16_t *)(const void *)(acc_rgb + c * acc_plane + idx);
            float16x8_t f0 = vminq_f16(vmaxq_f16(vmulq_f16(vld1q_f16(ac), sc0), vzero_h), v255_h);
            float16x8_t f1 = vminq_f16(vmaxq_f16(vmulq_f16(vld1q_f16(ac + 8), sc1), vzero_h), v255_h);
            dst.val[c] = tex_ane_f16x8x2_to_u8x16(f0, f1);
        }
        uint8x16x4_t base = vld4q_u8(in_rgba + idx * 4u);
        dst.val[3] = base.val[3];
        vst4q_u8(out_rgba + idx * 4u, dst);
    }
#elif defined(__aarch64__)
    const float32x4_t vrow_sc = vdupq_n_f32(row_sc);
    for (; x + 16u <= x1; x += 16u) {
        size_t idx = prow + x;
        float32x4_t sc0 = vmulq_f32(vld1q_f32(inv_wx + x + 0u), vrow_sc);
        float32x4_t sc1 = vmulq_f32(vld1q_f32(inv_wx + x + 4u), vrow_sc);
        float32x4_t sc2 = vmulq_f32(vld1q_f32(inv_wx + x + 8u), vrow_sc);
        float32x4_t sc3 = vmulq_f32(vld1q_f32(inv_wx + x + 12u), vrow_sc);
        uint8x16x4_t dst;
        for (size_t c = 0; c < 3u; c++) {
            const float16_t *ac = (const float16_t *)(const void *)(acc_rgb + c * acc_plane + idx);
            float16x8_t ch0 = vld1q_f16(ac);
            float16x8_t ch1 = vld1q_f16(ac + 8);
            float32x4_t f0 = vminq_f32(vmaxq_f32(vmulq_f32(vcvt_f32_f16(vget_low_f16(ch0)), sc0), vzero_f), v255_f);
            float32x4_t f1 = vminq_f32(vmaxq_f32(vmulq_f32(vcvt_f32_f16(vget_high_f16(ch0)), sc1), vzero_f), v255_f);
            float32x4_t f2 = vminq_f32(vmaxq_f32(vmulq_f32(vcvt_f32_f16(vget_low_f16(ch1)), sc2), vzero_f), v255_f);
            float32x4_t f3 = vminq_f32(vmaxq_f32(vmulq_f32(vcvt_f32_f16(vget_high_f16(ch1)), sc3), vzero_f), v255_f);
            dst.val[c] = tex_ane_f32x4x4_to_u8x16(f0, f1, f2, f3);
        }
        uint8x16x4_t base = vld4q_u8(in_rgba + idx * 4u);
        dst.val[3] = base.val[3];
        vst4q_u8(out_rgba + idx * 4u, dst);
    }
#endif
    for (; x < x1; x++) {
        size_t idx = prow + x;
        float sc = row_sc * inv_wx[x];
        for (int c = 0; c < 3; c++) {
            int v = (int)lrintf((float)acc_rgb[(size_t)c * acc_plane + idx] * sc);
            out_rgba[idx * 4u + (size_t)c] = (uint8_t)(v < 0 ? 0 : (v > 255 ? 255 : v));
        }
        out_rgba[idx * 4u + 3u] = in_rgba[idx * 4u + 3u];
    }
}

#ifndef TEX_ANE_STANDALONE
static int tex_ane_power_step_aside( void );
#endif

static int tex_ane_restore_rgba(nvn_ane_model_t *m, const uint8_t *in_rgba, uint32_t w, uint32_t h, uint8_t *out_rgba) {
    if (!m || !in_rgba || !out_rgba || !w || !h || !nvn_ane_eval_f16) return 0;
    enum { TILE = 256, OV = 16, STEP = TILE - OV };
    const size_t plane = (size_t)TILE * TILE;
    _Float16 *tile_buf = tex_ane_tile_take((plane * 7u * sizeof(_Float16) + 16383u) & ~(size_t)16383u);
    if (!tile_buf) return 0;
    _Float16 *in_f16 = tile_buf;
    _Float16 *out_f16 = tile_buf + plane * 4u;

    const int ish[4] = {1, 4, TILE, TILE};
    const int osh[4] = {1, 3, TILE, TILE};

#if defined(__aarch64__) && defined(__ARM_FEATURE_FP16_VECTOR_ARITHMETIC)
    const float16x8_t vinv255 = vdupq_n_f16((float16_t)(1.0f / 255.0f));
    const float16x8_t v255 = vdupq_n_f16((float16_t)255.0f);
    const float16x8_t vzero = vdupq_n_f16((float16_t)0.0f);
    const float16x8_t vone = vdupq_n_f16((float16_t)1.0f);
    const float16x8_t vdz = vdupq_n_f16((float16_t)0.004f);
    const float16x8_t vmaxf16 = vdupq_n_f16((float16_t)65504.0f);
#elif defined(__aarch64__)
    const float32x4_t vinv255 = vdupq_n_f32(1.0f / 255.0f);
    const float32x4_t v255 = vdupq_n_f32(255.0f);
    const float32x4_t vzero = vdupq_n_f32(0.0f);
    const float32x4_t vone = vdupq_n_f32(1.0f);
    const float32x4_t vdz = vdupq_n_f32(0.004f);
    const float32x4_t vmaxf16 = vdupq_n_f32(65504.0f);
#endif

    // Single-tile fast path (w <= 256 && h <= 256): zero acc_rgb allocation
    if (w <= TILE && h <= TILE) {
        tex_ane_pack_tile_f16(in_rgba, w, h, 0u, 0u, in_f16);
        int ok = nvn_ane_eval_f16(m, in_f16, ish, out_f16, osh) != 0;
        if (ok) {
            if (dm_fast_nchw_f16_delta_to_rgba8_2d_try(out_rgba, in_rgba, (size_t)w * 4u,
                                                       (const uint16_t *)(const void *)(out_f16 + 0u * plane),
                                                       (const uint16_t *)(const void *)(out_f16 + 1u * plane),
                                                       (const uint16_t *)(const void *)(out_f16 + 2u * plane),
                                                       TILE, w, h, TEX_ANE_DZ_MAX_F16_PACKED)) {
                tex_ane_tile_put(m, tile_buf);
                return ok;
            }
            for (uint32_t ly = 0; ly < h; ly++) {
                const uint8_t *in_row = in_rgba + (size_t)ly * w * 4u;
                uint8_t *out_row = out_rgba + (size_t)ly * w * 4u;
                size_t roff = (size_t)ly * TILE;
                uint32_t lx = 0;
#if defined(__aarch64__) && defined(__ARM_FEATURE_FP16_VECTOR_ARITHMETIC)
                for (; lx + 16u <= w; lx += 16u) {
                    uint8x16x4_t base = vld4q_u8(in_row + (size_t)lx * 4u);
                    uint8x16x4_t dst;
                    dst.val[0] = tex_ane_apply_chan_u8x16_f16(base.val[0], out_f16 + 0u * plane + roff + lx, v255, vzero, vdz, vmaxf16);
                    dst.val[1] = tex_ane_apply_chan_u8x16_f16(base.val[1], out_f16 + 1u * plane + roff + lx, v255, vzero, vdz, vmaxf16);
                    dst.val[2] = tex_ane_apply_chan_u8x16_f16(base.val[2], out_f16 + 2u * plane + roff + lx, v255, vzero, vdz, vmaxf16);
                    dst.val[3] = base.val[3];
                    vst4q_u8(out_row + (size_t)lx * 4u, dst);
                }
#elif defined(__aarch64__)
                for (; lx + 16u <= w; lx += 16u) {
                    uint8x16x4_t base = vld4q_u8(in_row + (size_t)lx * 4u);
                    uint8x16x4_t dst;
                    dst.val[0] = tex_ane_apply_chan_u8x16(base.val[0], out_f16 + 0u * plane + roff + lx, vinv255, v255, vzero, vone, vdz, vmaxf16);
                    dst.val[1] = tex_ane_apply_chan_u8x16(base.val[1], out_f16 + 1u * plane + roff + lx, vinv255, v255, vzero, vone, vdz, vmaxf16);
                    dst.val[2] = tex_ane_apply_chan_u8x16(base.val[2], out_f16 + 2u * plane + roff + lx, vinv255, v255, vzero, vone, vdz, vmaxf16);
                    dst.val[3] = base.val[3];
                    vst4q_u8(out_row + (size_t)lx * 4u, dst);
                }
#endif
                for (; lx < w; lx++) {
                    size_t tidx = roff + lx;
                    const uint8_t *px = in_row + (size_t)lx * 4u;
                    uint8_t *dst = out_row + (size_t)lx * 4u;
                    for (int c = 0; c < 3; c++) {
                        float base = px[c] * (1.0f / 255.0f);
                        float d = (float)out_f16[(size_t)c * plane + tidx];
                        if (!isfinite(d) || fabsf(d) < 0.004f) d = 0.0f;
                        float v = base + d;
                        if (v < 0.0f) v = 0.0f; else if (v > 1.0f) v = 1.0f;
                        int iv = (int)lrintf(v * 255.0f);
                        dst[c] = (uint8_t)(iv < 0 ? 0 : (iv > 255 ? 255 : iv));
                    }
                    dst[3] = px[3];
                }
            }
        }
        tex_ane_tile_put(m, tile_buf);
        return ok;
    }

    // Multi-tile path (w > 256 || h > 256): persistent +128 B-padded planar _Float16 acc_rgb +
    // exact separable weight reciprocals inv_wx[W] * inv_wy[H] (zero acc_w, zero FDIV) + FEAT_FP16.
    const size_t npix = (size_t)w * h;
    const size_t acc_plane = ((npix + 63u) & ~(size_t)63u) + 64u;
    _Float16 *acc_rgb = tex_ane_acc_take(acc_plane * 3u * sizeof(_Float16));
    if (!acc_rgb) {
        tex_ane_tile_put(m, tile_buf);
        return 0;
    }

    float inv_wx_stk[1024], inv_wy_stk[1024];
    uint8_t x_cnt_stk[1024], y_cnt_stk[1024];
#if defined(__aarch64__) && defined(__ARM_FEATURE_FP16_VECTOR_ARITHMETIC)
    _Float16 inv_wx_h_stk[1024];
    _Float16 *inv_wx_h = (w <= 1024u) ? inv_wx_h_stk : (_Float16 *)malloc((size_t)w * sizeof(_Float16));
#endif
    float *inv_wx = (w <= 1024u) ? inv_wx_stk : (float *)malloc((size_t)w * sizeof(float));
    float *inv_wy = (h <= 1024u) ? inv_wy_stk : (float *)malloc((size_t)h * sizeof(float));
    uint8_t *x_cnt = (w <= 1024u) ? x_cnt_stk : (uint8_t *)malloc((size_t)w);
    uint8_t *y_cnt = (h <= 1024u) ? y_cnt_stk : (uint8_t *)malloc((size_t)h);
    if (!inv_wx || !inv_wy || !x_cnt || !y_cnt
#if defined(__aarch64__) && defined(__ARM_FEATURE_FP16_VECTOR_ARITHMETIC)
        || !inv_wx_h
#endif
    ) {
        if (inv_wx != inv_wx_stk) free(inv_wx);
        if (inv_wy != inv_wy_stk) free(inv_wy);
        if (x_cnt != x_cnt_stk) free(x_cnt);
        if (y_cnt != y_cnt_stk) free(y_cnt);
#if defined(__aarch64__) && defined(__ARM_FEATURE_FP16_VECTOR_ARITHMETIC)
        if (inv_wx_h != inv_wx_h_stk) free(inv_wx_h);
#endif
        tex_ane_acc_put(acc_rgb);
        tex_ane_tile_put(m, tile_buf);
        return 0;
    }

    const uint32_t nty = (h <= TILE) ? 1u : ((h - OV + STEP - 1u) / STEP);
    const uint32_t ntx = (w <= TILE) ? 1u : ((w - OV + STEP - 1u) / STEP);
    memset(inv_wx, 0, (size_t)w * sizeof(float));
    memset(inv_wy, 0, (size_t)h * sizeof(float));
    memset(x_cnt, 0, (size_t)w);
    memset(y_cnt, 0, (size_t)h);
    for (uint32_t tx = 0; tx < ntx; tx++) {
        uint32_t x0 = (tx + 1u == ntx && w > TILE) ? (w - TILE) : (tx * STEP);
        uint32_t vx = (w - x0 < TILE) ? (w - x0) : TILE;
        for (uint32_t lx = 0; lx < vx; lx++) {
            float wx = 1.0f;
            if (tx > 0u && lx < OV) wx = (float)(lx + 1u) / (float)(OV + 1u);
            else if (tx + 1u < ntx && lx >= TILE - OV) wx = (float)(TILE - lx) / (float)(OV + 1u);
            inv_wx[x0 + lx] += wx;
            x_cnt[x0 + lx]++;
        }
    }
    for (uint32_t ty = 0; ty < nty; ty++) {
        uint32_t y0 = (ty + 1u == nty && h > TILE) ? (h - TILE) : (ty * STEP);
        uint32_t vy = (h - y0 < TILE) ? (h - y0) : TILE;
        for (uint32_t ly = 0; ly < vy; ly++) {
            float wy = 1.0f;
            if (ty > 0u && ly < OV) wy = (float)(ly + 1u) / (float)(OV + 1u);
            else if (ty + 1u < nty && ly >= TILE - OV) wy = (float)(TILE - ly) / (float)(OV + 1u);
            inv_wy[y0 + ly] += wy;
            y_cnt[y0 + ly]++;
        }
    }
    for (uint32_t x = 0; x < w; x++) {
        float iw = (inv_wx[x] > 1e-6f) ? (1.0f / inv_wx[x]) : 1.0f;
        inv_wx[x] = iw;
#if defined(__aarch64__) && defined(__ARM_FEATURE_FP16_VECTOR_ARITHMETIC)
        inv_wx_h[x] = (_Float16)iw;
#endif
    }
    for (uint32_t y = 0; y < h; y++) {
        inv_wy[y] = (inv_wy[y] > 1e-6f) ? (1.0f / inv_wy[y]) : 1.0f;
    }

#if defined(__aarch64__) && defined(__ARM_FEATURE_FP16_VECTOR_ARITHMETIC)
    static const _Float16 k_ramp_l_h[16] = {
        (_Float16)(1.0f/17.0f),  (_Float16)(2.0f/17.0f),  (_Float16)(3.0f/17.0f),  (_Float16)(4.0f/17.0f),
        (_Float16)(5.0f/17.0f),  (_Float16)(6.0f/17.0f),  (_Float16)(7.0f/17.0f),  (_Float16)(8.0f/17.0f),
        (_Float16)(9.0f/17.0f),  (_Float16)(10.0f/17.0f), (_Float16)(11.0f/17.0f), (_Float16)(12.0f/17.0f),
        (_Float16)(13.0f/17.0f), (_Float16)(14.0f/17.0f), (_Float16)(15.0f/17.0f), (_Float16)(16.0f/17.0f)
    };
    static const _Float16 k_ramp_r_h[16] = {
        (_Float16)(16.0f/17.0f), (_Float16)(15.0f/17.0f), (_Float16)(14.0f/17.0f), (_Float16)(13.0f/17.0f),
        (_Float16)(12.0f/17.0f), (_Float16)(11.0f/17.0f), (_Float16)(10.0f/17.0f), (_Float16)(9.0f/17.0f),
        (_Float16)(8.0f/17.0f),  (_Float16)(7.0f/17.0f),  (_Float16)(6.0f/17.0f),  (_Float16)(5.0f/17.0f),
        (_Float16)(4.0f/17.0f),  (_Float16)(3.0f/17.0f),  (_Float16)(2.0f/17.0f),  (_Float16)(1.0f/17.0f)
    };
    const float16x8_t rl0 = vld1q_f16((const float16_t *)(const void *)(k_ramp_l_h + 0));
    const float16x8_t rl1 = vld1q_f16((const float16_t *)(const void *)(k_ramp_l_h + 8));
    const float16x8_t rr0 = vld1q_f16((const float16_t *)(const void *)(k_ramp_r_h + 0));
    const float16x8_t rr1 = vld1q_f16((const float16_t *)(const void *)(k_ramp_r_h + 8));
#elif defined(__aarch64__)
    static const float k_ramp_l[16] = {
        1.0f/17.0f, 2.0f/17.0f, 3.0f/17.0f, 4.0f/17.0f,
        5.0f/17.0f, 6.0f/17.0f, 7.0f/17.0f, 8.0f/17.0f,
        9.0f/17.0f, 10.0f/17.0f, 11.0f/17.0f, 12.0f/17.0f,
        13.0f/17.0f, 14.0f/17.0f, 15.0f/17.0f, 16.0f/17.0f
    };
    static const float k_ramp_r[16] = {
        16.0f/17.0f, 15.0f/17.0f, 14.0f/17.0f, 13.0f/17.0f,
        12.0f/17.0f, 11.0f/17.0f, 10.0f/17.0f, 9.0f/17.0f,
        8.0f/17.0f, 7.0f/17.0f, 6.0f/17.0f, 5.0f/17.0f,
        4.0f/17.0f, 3.0f/17.0f, 2.0f/17.0f, 1.0f/17.0f
    };
    const float32x4_t rl0 = vld1q_f32(k_ramp_l + 0), rl1 = vld1q_f32(k_ramp_l + 4);
    const float32x4_t rl2 = vld1q_f32(k_ramp_l + 8), rl3 = vld1q_f32(k_ramp_l + 12);
    const float32x4_t rr0 = vld1q_f32(k_ramp_r + 0), rr1 = vld1q_f32(k_ramp_r + 4);
    const float32x4_t rr2 = vld1q_f32(k_ramp_r + 8), rr3 = vld1q_f32(k_ramp_r + 12);
#endif

    int ok = 1;
    for (uint32_t ty = 0; ok && ty < nty; ty++) {
        uint32_t y0 = (ty + 1u == nty && h > TILE) ? (h - TILE) : (ty * STEP);
        uint32_t prev_y_end = (ty == 0u) ? 0u : ((ty - 1u) * STEP + TILE);
        uint32_t next_y_start = (ty + 1u == nty) ? h : ((ty + 2u == nty && h > TILE) ? (h - TILE) : ((ty + 1u) * STEP));
        for (uint32_t tx = 0; ok && tx < ntx; tx++) {
#ifndef TEX_ANE_STANDALONE
            if (tex_ane_power_step_aside()) { ok = 0; break; }
#endif
            if (!dm_gov_ane_admit(NX_GOV_ANE_CLIENT_TEX) || tex_ane_gov_trim_tier() >= 1u) { ok = 0; break; }
            if ((ty > 0u || tx > 0u) && tex_ane_subtick_yield_wanted()) {
                usleep(1500);
            }
            uint32_t x0 = (tx + 1u == ntx && w > TILE) ? (w - TILE) : (tx * STEP);
            uint32_t prev_x_end = (tx == 0u) ? 0u : ((tx - 1u) * STEP + TILE);
            uint32_t next_x_start = (tx + 1u == ntx) ? w : ((tx + 2u == ntx && w > TILE) ? (w - TILE) : ((tx + 1u) * STEP));
            tex_ane_pack_tile_f16(in_rgba, w, h, x0, y0, in_f16);
            if (!nvn_ane_eval_f16(m, in_f16, ish, out_f16, osh)) { ok = 0; break; }
            const uint32_t valid_x = (w - x0 < TILE) ? (w - x0) : TILE;
            const uint32_t x_start = (tx > 0u) ? ((OV < valid_x) ? OV : valid_x) : 0u;
            const uint32_t x_end = (tx + 1u < ntx) ? (((TILE - OV) < valid_x) ? (TILE - OV) : valid_x) : valid_x;
            uint32_t solo_x0 = (prev_x_end > x0) ? (prev_x_end - x0) : 0u;
            if (solo_x0 < x_start) solo_x0 = x_start;
            if (solo_x0 > x_end) solo_x0 = x_end;
            uint32_t solo_x1 = (next_x_start > x0) ? (next_x_start - x0) : 0u;
            if (solo_x1 < solo_x0) solo_x1 = solo_x0;
            if (solo_x1 > x_end) solo_x1 = x_end;
            const uint32_t valid_y = (h - y0 < TILE) ? (h - y0) : TILE;
            uint32_t solo_y0 = (prev_y_end > y0) ? (prev_y_end - y0) : 0u;
            if (solo_y0 > valid_y) solo_y0 = valid_y;
            uint32_t solo_y1 = (next_y_start > y0) ? (next_y_start - y0) : 0u;
            if (solo_y1 < solo_y0) solo_y1 = solo_y0;
            if (solo_y1 > valid_y) solo_y1 = valid_y;
            int solo_2d_done = 0;
            if (solo_y0 < solo_y1 && solo_x0 < solo_x1) {
                size_t dst_off = ((size_t)(y0 + solo_y0) * w + (x0 + solo_x0)) * 4u;
                size_t tile_off = (size_t)solo_y0 * TILE + solo_x0;
                solo_2d_done = dm_fast_nchw_f16_delta_to_rgba8_2d_try(
                    out_rgba + dst_off, in_rgba + dst_off, (size_t)w * 4u,
                    (const uint16_t *)(const void *)(out_f16 + 0u * plane + tile_off),
                    (const uint16_t *)(const void *)(out_f16 + 1u * plane + tile_off),
                    (const uint16_t *)(const void *)(out_f16 + 2u * plane + tile_off),
                    TILE, solo_x1 - solo_x0, solo_y1 - solo_y0, TEX_ANE_DZ_MAX_F16_PACKED);
            }
            for (uint32_t ly = 0; ly < TILE && y0 + ly < h; ly++) {
                const uint32_t gy = y0 + ly;
                const int new_row = (gy >= prev_y_end);
                const int solo_y = (new_row && gy < next_y_start);
                const int has_solo = (solo_y && solo_x0 < solo_x1);
                float wy = 1.0f;
                if (ty > 0u && ly < OV) wy = (float)(ly + 1u) / (float)(OV + 1u);
                else if (ty + 1u < nty && ly >= TILE - OV) wy = (float)(TILE - ly) / (float)(OV + 1u);
                size_t roff = (size_t)ly * TILE;
                size_t prow = (size_t)gy * w;
#if defined(__aarch64__) && defined(__ARM_FEATURE_FP16_VECTOR_ARITHMETIC)
                const float16x8_t vwy = vdupq_n_f16((float16_t)wy);
#elif defined(__aarch64__)
                const float32x4_t vwy = vdupq_n_f32(wy);
#endif
                // Left overlap ramp [0, x_start)
                if (x_start == OV) {
#if defined(__aarch64__) && defined(__ARM_FEATURE_FP16_VECTOR_ARITHMETIC)
                    size_t tidx = roff;
                    size_t pidx = prow + x0;
                    uint8x16x4_t base = vld4q_u8(in_rgba + pidx * 4u);
                    float16x8_t w0 = vmulq_f16(rl0, vwy), w1 = vmulq_f16(rl1, vwy);
                    int fv = (new_row && x0 >= prev_x_end);
                    tex_ane_accum_chan_f16x16_w_f16(base.val[0], out_f16 + 0u * plane + tidx, acc_rgb + 0u * acc_plane + pidx, fv, w0, w1, vinv255, vzero, vone, vdz, vmaxf16);
                    tex_ane_accum_chan_f16x16_w_f16(base.val[1], out_f16 + 1u * plane + tidx, acc_rgb + 1u * acc_plane + pidx, fv, w0, w1, vinv255, vzero, vone, vdz, vmaxf16);
                    tex_ane_accum_chan_f16x16_w_f16(base.val[2], out_f16 + 2u * plane + tidx, acc_rgb + 2u * acc_plane + pidx, fv, w0, w1, vinv255, vzero, vone, vdz, vmaxf16);
#elif defined(__aarch64__)
                    size_t tidx = roff;
                    size_t pidx = prow + x0;
                    uint8x16x4_t base = vld4q_u8(in_rgba + pidx * 4u);
                    float32x4_t w0 = vmulq_f32(rl0, vwy), w1 = vmulq_f32(rl1, vwy);
                    float32x4_t w2 = vmulq_f32(rl2, vwy), w3 = vmulq_f32(rl3, vwy);
                    int fv = (new_row && x0 >= prev_x_end);
                    tex_ane_accum_chan_f16x16_w(base.val[0], out_f16 + 0u * plane + tidx, acc_rgb + 0u * acc_plane + pidx, fv, w0, w1, w2, w3, vinv255, vzero, vone, vdz, vmaxf16);
                    tex_ane_accum_chan_f16x16_w(base.val[1], out_f16 + 1u * plane + tidx, acc_rgb + 1u * acc_plane + pidx, fv, w0, w1, w2, w3, vinv255, vzero, vone, vdz, vmaxf16);
                    tex_ane_accum_chan_f16x16_w(base.val[2], out_f16 + 2u * plane + tidx, acc_rgb + 2u * acc_plane + pidx, fv, w0, w1, w2, w3, vinv255, vzero, vone, vdz, vmaxf16);
#else
                    for (uint32_t lx = 0; lx < x_start; lx++) {
                        float wt = ((float)(lx + 1u) / (float)(OV + 1u)) * wy;
                        size_t tidx = roff + lx;
                        size_t pidx = prow + (x0 + lx);
                        int fv = (new_row && (x0 + lx) >= prev_x_end);
                        const uint8_t *px = in_rgba + pidx * 4u;
                        for (int c = 0; c < 3; c++) {
                            float base = px[c] * (1.0f / 255.0f);
                            float d = (float)out_f16[(size_t)c * plane + tidx];
                            if (!isfinite(d) || fabsf(d) < 0.004f) d = 0.0f;
                            float v = base + d;
                            if (v < 0.0f) v = 0.0f; else if (v > 1.0f) v = 1.0f;
                            acc_rgb[(size_t)c * acc_plane + pidx] = (_Float16)((fv ? 0.0f : (float)acc_rgb[(size_t)c * acc_plane + pidx]) + v * wt);
                        }
                    }
#endif
                } else {
                    for (uint32_t lx = 0; lx < x_start; lx++) {
                        float wt = ((float)(lx + 1u) / (float)(OV + 1u)) * wy;
                        size_t tidx = roff + lx;
                        size_t pidx = prow + (x0 + lx);
                        int fv = (new_row && (x0 + lx) >= prev_x_end);
                        const uint8_t *px = in_rgba + pidx * 4u;
                        for (int c = 0; c < 3; c++) {
                            float base = px[c] * (1.0f / 255.0f);
                            float d = (float)out_f16[(size_t)c * plane + tidx];
                            if (!isfinite(d) || fabsf(d) < 0.004f) d = 0.0f;
                            float v = base + d;
                            if (v < 0.0f) v = 0.0f; else if (v > 1.0f) v = 1.0f;
                            acc_rgb[(size_t)c * acc_plane + pidx] = (_Float16)((fv ? 0.0f : (float)acc_rgb[(size_t)c * acc_plane + pidx]) + v * wt);
                        }
                    }
                }

                // Interior pre-solo accumulation [x_start, mid_acc_end)
                const uint32_t mid_acc_end = has_solo ? solo_x0 : x_end;
                uint32_t lx = x_start;
#if defined(__aarch64__) && defined(__ARM_FEATURE_FP16_VECTOR_ARITHMETIC)
                if (mid_acc_end > lx && (mid_acc_end - lx) >= 64u) {
                    const uint32_t gx0 = x0 + lx;
                    const uint32_t gx1 = x0 + mid_acc_end;
                    if (!new_row || gx0 >= prev_x_end || gx1 <= prev_x_end) {
                        int fv = (new_row && gx0 >= prev_x_end);
                        _Float16 wy_h = (_Float16)wy;
                        uint16_t wy_u16;
                        memcpy(&wy_u16, &wy_h, 2);
                        size_t tidx0 = roff + lx;
                        size_t pidx0 = prow + gx0;
                        if (dm_tex_ane_accum_f16((uint16_t *)(void *)(acc_rgb + 0u * acc_plane + pidx0),
                                                 (uint16_t *)(void *)(acc_rgb + 1u * acc_plane + pidx0),
                                                 (uint16_t *)(void *)(acc_rgb + 2u * acc_plane + pidx0),
                                                 in_rgba + pidx0 * 4u,
                                                 (const uint16_t *)(const void *)(out_f16 + 0u * plane + tidx0),
                                                 (const uint16_t *)(const void *)(out_f16 + 1u * plane + tidx0),
                                                 (const uint16_t *)(const void *)(out_f16 + 2u * plane + tidx0),
                                                 NULL, mid_acc_end - lx, wy_u16, fv, TEX_ANE_DZ_MAX_F16_PACKED)) {
                            lx = mid_acc_end;
                        }
                    }
                }
#endif
#ifdef __aarch64__
                for (; lx + 16u <= mid_acc_end; lx += 16u) {
                    const uint32_t gx = x0 + lx;
                    if (new_row && gx < prev_x_end && gx + 16u > prev_x_end) {
                        for (uint32_t k = 0; k < 16u; k++) {
                            size_t tidx = roff + lx + k;
                            size_t pidx = prow + (gx + k);
                            int fv = (gx + k >= prev_x_end);
                            const uint8_t *px = in_rgba + pidx * 4u;
                            for (int c = 0; c < 3; c++) {
                                float base = px[c] * (1.0f / 255.0f);
                                float d = (float)out_f16[(size_t)c * plane + tidx];
                                if (!isfinite(d) || fabsf(d) < 0.004f) d = 0.0f;
                                float v = base + d;
                                if (v < 0.0f) v = 0.0f; else if (v > 1.0f) v = 1.0f;
                                acc_rgb[(size_t)c * acc_plane + pidx] = (_Float16)((fv ? 0.0f : (float)acc_rgb[(size_t)c * acc_plane + pidx]) + v * wy);
                            }
                        }
                        continue;
                    }
                    int fv = (new_row && gx >= prev_x_end);
                    size_t tidx = roff + lx;
                    size_t pidx = prow + gx;
                    uint8x16x4_t base = vld4q_u8(in_rgba + pidx * 4u);
#if defined(__ARM_FEATURE_FP16_VECTOR_ARITHMETIC)
                    tex_ane_accum_chan_f16x16_f16(base.val[0], out_f16 + 0u * plane + tidx, acc_rgb + 0u * acc_plane + pidx, fv, vwy, vinv255, vzero, vone, vdz, vmaxf16);
                    tex_ane_accum_chan_f16x16_f16(base.val[1], out_f16 + 1u * plane + tidx, acc_rgb + 1u * acc_plane + pidx, fv, vwy, vinv255, vzero, vone, vdz, vmaxf16);
                    tex_ane_accum_chan_f16x16_f16(base.val[2], out_f16 + 2u * plane + tidx, acc_rgb + 2u * acc_plane + pidx, fv, vwy, vinv255, vzero, vone, vdz, vmaxf16);
#else
                    tex_ane_accum_chan_f16x16(base.val[0], out_f16 + 0u * plane + tidx, acc_rgb + 0u * acc_plane + pidx, fv, vwy, vinv255, vzero, vone, vdz, vmaxf16);
                    tex_ane_accum_chan_f16x16(base.val[1], out_f16 + 1u * plane + tidx, acc_rgb + 1u * acc_plane + pidx, fv, vwy, vinv255, vzero, vone, vdz, vmaxf16);
                    tex_ane_accum_chan_f16x16(base.val[2], out_f16 + 2u * plane + tidx, acc_rgb + 2u * acc_plane + pidx, fv, vwy, vinv255, vzero, vone, vdz, vmaxf16);
#endif
                }
#endif
                for (; lx < mid_acc_end; lx++) {
                    size_t tidx = roff + lx;
                    size_t pidx = prow + (x0 + lx);
                    int fv = (new_row && (x0 + lx) >= prev_x_end);
                    const uint8_t *px = in_rgba + pidx * 4u;
                    for (int c = 0; c < 3; c++) {
                        float base = px[c] * (1.0f / 255.0f);
                        float d = (float)out_f16[(size_t)c * plane + tidx];
                        if (!isfinite(d) || fabsf(d) < 0.004f) d = 0.0f;
                        float v = base + d;
                        if (v < 0.0f) v = 0.0f; else if (v > 1.0f) v = 1.0f;
                        acc_rgb[(size_t)c * acc_plane + pidx] = (_Float16)((fv ? 0.0f : (float)acc_rgb[(size_t)c * acc_plane + pidx]) + v * wy);
                    }
                }
                if (has_solo) {
                    if (!solo_2d_done) {
                        // Strictly non-overlapping single-tile interior: standalone NEON/scalar fallback
                        lx = solo_x0;
#if defined(__aarch64__) && defined(__ARM_FEATURE_FP16_VECTOR_ARITHMETIC)
                        for (; lx + 16u <= solo_x1; lx += 16u) {
                            size_t tidx = roff + lx;
                            size_t pidx = prow + (x0 + lx);
                            uint8x16x4_t base = vld4q_u8(in_rgba + pidx * 4u);
                            uint8x16x4_t dst;
                            dst.val[0] = tex_ane_apply_chan_u8x16_f16(base.val[0], out_f16 + 0u * plane + tidx, v255, vzero, vdz, vmaxf16);
                            dst.val[1] = tex_ane_apply_chan_u8x16_f16(base.val[1], out_f16 + 1u * plane + tidx, v255, vzero, vdz, vmaxf16);
                            dst.val[2] = tex_ane_apply_chan_u8x16_f16(base.val[2], out_f16 + 2u * plane + tidx, v255, vzero, vdz, vmaxf16);
                            dst.val[3] = base.val[3];
                            vst4q_u8(out_rgba + pidx * 4u, dst);
                        }
#elif defined(__aarch64__)
                        for (; lx + 16u <= solo_x1; lx += 16u) {
                            size_t tidx = roff + lx;
                            size_t pidx = prow + (x0 + lx);
                            uint8x16x4_t base = vld4q_u8(in_rgba + pidx * 4u);
                            uint8x16x4_t dst;
                            dst.val[0] = tex_ane_apply_chan_u8x16(base.val[0], out_f16 + 0u * plane + tidx, vinv255, v255, vzero, vone, vdz, vmaxf16);
                            dst.val[1] = tex_ane_apply_chan_u8x16(base.val[1], out_f16 + 1u * plane + tidx, vinv255, v255, vzero, vone, vdz, vmaxf16);
                            dst.val[2] = tex_ane_apply_chan_u8x16(base.val[2], out_f16 + 2u * plane + tidx, vinv255, v255, vzero, vone, vdz, vmaxf16);
                            dst.val[3] = base.val[3];
                            vst4q_u8(out_rgba + pidx * 4u, dst);
                        }
#endif
                        for (; lx < solo_x1; lx++) {
                            size_t tidx = roff + lx;
                            size_t pidx = prow + (x0 + lx);
                            const uint8_t *px = in_rgba + pidx * 4u;
                            uint8_t *dst = out_rgba + pidx * 4u;
                            for (int c = 0; c < 3; c++) {
                                float base = px[c] * (1.0f / 255.0f);
                                float d = (float)out_f16[(size_t)c * plane + tidx];
                                if (!isfinite(d) || fabsf(d) < 0.004f) d = 0.0f;
                                float v = base + d;
                                if (v < 0.0f) v = 0.0f; else if (v > 1.0f) v = 1.0f;
                                int iv = (int)lrintf(v * 255.0f);
                                dst[c] = (uint8_t)(iv < 0 ? 0 : (iv > 255 ? 255 : iv));
                            }
                            dst[3] = px[3];
                        }
                    }
                    // Remaining interior tail [solo_x1, x_end) overlapped with next tile in X (guaranteed first visit)
                    lx = solo_x1;
#ifdef __aarch64__
                    for (; lx + 16u <= x_end; lx += 16u) {
                        size_t tidx = roff + lx;
                        size_t pidx = prow + (x0 + lx);
                        uint8x16x4_t base = vld4q_u8(in_rgba + pidx * 4u);
#if defined(__ARM_FEATURE_FP16_VECTOR_ARITHMETIC)
                        tex_ane_accum_chan_f16x16_f16(base.val[0], out_f16 + 0u * plane + tidx, acc_rgb + 0u * acc_plane + pidx, 1, vwy, vinv255, vzero, vone, vdz, vmaxf16);
                        tex_ane_accum_chan_f16x16_f16(base.val[1], out_f16 + 1u * plane + tidx, acc_rgb + 1u * acc_plane + pidx, 1, vwy, vinv255, vzero, vone, vdz, vmaxf16);
                        tex_ane_accum_chan_f16x16_f16(base.val[2], out_f16 + 2u * plane + tidx, acc_rgb + 2u * acc_plane + pidx, 1, vwy, vinv255, vzero, vone, vdz, vmaxf16);
#else
                        tex_ane_accum_chan_f16x16(base.val[0], out_f16 + 0u * plane + tidx, acc_rgb + 0u * acc_plane + pidx, 1, vwy, vinv255, vzero, vone, vdz, vmaxf16);
                        tex_ane_accum_chan_f16x16(base.val[1], out_f16 + 1u * plane + tidx, acc_rgb + 1u * acc_plane + pidx, 1, vwy, vinv255, vzero, vone, vdz, vmaxf16);
                        tex_ane_accum_chan_f16x16(base.val[2], out_f16 + 2u * plane + tidx, acc_rgb + 2u * acc_plane + pidx, 1, vwy, vinv255, vzero, vone, vdz, vmaxf16);
#endif
                    }
#endif
                    for (; lx < x_end; lx++) {
                        size_t tidx = roff + lx;
                        size_t pidx = prow + (x0 + lx);
                        const uint8_t *px = in_rgba + pidx * 4u;
                        for (int c = 0; c < 3; c++) {
                            float base = px[c] * (1.0f / 255.0f);
                            float d = (float)out_f16[(size_t)c * plane + tidx];
                            if (!isfinite(d) || fabsf(d) < 0.004f) d = 0.0f;
                            float v = base + d;
                            if (v < 0.0f) v = 0.0f; else if (v > 1.0f) v = 1.0f;
                            acc_rgb[(size_t)c * acc_plane + pidx] = (_Float16)(v * wy);
                        }
                    }
                }
                // Right overlap ramp [x_end, valid_x)
                if (x_end == TILE - OV && valid_x == TILE) {
#ifdef __aarch64__
                    const uint32_t gx = x0 + x_end;
                    if (new_row && gx < prev_x_end && gx + 16u > prev_x_end) {
                        for (lx = x_end; lx < valid_x; lx++) {
                            float wt = ((float)(TILE - lx) / (float)(OV + 1u)) * wy;
                            size_t tidx = roff + lx;
                            size_t pidx = prow + (x0 + lx);
                            int fv = (x0 + lx >= prev_x_end);
                            const uint8_t *px = in_rgba + pidx * 4u;
                            for (int c = 0; c < 3; c++) {
                                float base = px[c] * (1.0f / 255.0f);
                                float d = (float)out_f16[(size_t)c * plane + tidx];
                                if (!isfinite(d) || fabsf(d) < 0.004f) d = 0.0f;
                                float v = base + d;
                                if (v < 0.0f) v = 0.0f; else if (v > 1.0f) v = 1.0f;
                                acc_rgb[(size_t)c * acc_plane + pidx] = (_Float16)((fv ? 0.0f : (float)acc_rgb[(size_t)c * acc_plane + pidx]) + v * wt);
                            }
                        }
                    } else {
                        int fv = (new_row && gx >= prev_x_end);
                        size_t tidx = roff + x_end;
                        size_t pidx = prow + gx;
                        uint8x16x4_t base = vld4q_u8(in_rgba + pidx * 4u);
#if defined(__ARM_FEATURE_FP16_VECTOR_ARITHMETIC)
                        float16x8_t w0 = vmulq_f16(rr0, vwy), w1 = vmulq_f16(rr1, vwy);
                        tex_ane_accum_chan_f16x16_w_f16(base.val[0], out_f16 + 0u * plane + tidx, acc_rgb + 0u * acc_plane + pidx, fv, w0, w1, vinv255, vzero, vone, vdz, vmaxf16);
                        tex_ane_accum_chan_f16x16_w_f16(base.val[1], out_f16 + 1u * plane + tidx, acc_rgb + 1u * acc_plane + pidx, fv, w0, w1, vinv255, vzero, vone, vdz, vmaxf16);
                        tex_ane_accum_chan_f16x16_w_f16(base.val[2], out_f16 + 2u * plane + tidx, acc_rgb + 2u * acc_plane + pidx, fv, w0, w1, vinv255, vzero, vone, vdz, vmaxf16);
#else
                        float32x4_t w0 = vmulq_f32(rr0, vwy), w1 = vmulq_f32(rr1, vwy);
                        float32x4_t w2 = vmulq_f32(rr2, vwy), w3 = vmulq_f32(rr3, vwy);
                        tex_ane_accum_chan_f16x16_w(base.val[0], out_f16 + 0u * plane + tidx, acc_rgb + 0u * acc_plane + pidx, fv, w0, w1, w2, w3, vinv255, vzero, vone, vdz, vmaxf16);
                        tex_ane_accum_chan_f16x16_w(base.val[1], out_f16 + 1u * plane + tidx, acc_rgb + 1u * acc_plane + pidx, fv, w0, w1, w2, w3, vinv255, vzero, vone, vdz, vmaxf16);
                        tex_ane_accum_chan_f16x16_w(base.val[2], out_f16 + 2u * plane + tidx, acc_rgb + 2u * acc_plane + pidx, fv, w0, w1, w2, w3, vinv255, vzero, vone, vdz, vmaxf16);
#endif
                    }
#else
                    for (lx = x_end; lx < valid_x; lx++) {
                        float wt = ((float)(TILE - lx) / (float)(OV + 1u)) * wy;
                        size_t tidx = roff + lx;
                        size_t pidx = prow + (x0 + lx);
                        int fv = (new_row && (x0 + lx) >= prev_x_end);
                        const uint8_t *px = in_rgba + pidx * 4u;
                        for (int c = 0; c < 3; c++) {
                            float base = px[c] * (1.0f / 255.0f);
                            float d = (float)out_f16[(size_t)c * plane + tidx];
                            if (!isfinite(d) || fabsf(d) < 0.004f) d = 0.0f;
                            float v = base + d;
                            if (v < 0.0f) v = 0.0f; else if (v > 1.0f) v = 1.0f;
                            acc_rgb[(size_t)c * acc_plane + pidx] = (_Float16)((fv ? 0.0f : (float)acc_rgb[(size_t)c * acc_plane + pidx]) + v * wt);
                        }
                    }
#endif
                } else {
                    for (lx = x_end; lx < valid_x; lx++) {
                        float wt = ((float)(TILE - lx) / (float)(OV + 1u)) * wy;
                        size_t tidx = roff + lx;
                        size_t pidx = prow + (x0 + lx);
                        int fv = (new_row && (x0 + lx) >= prev_x_end);
                        const uint8_t *px = in_rgba + pidx * 4u;
                        for (int c = 0; c < 3; c++) {
                            float base = px[c] * (1.0f / 255.0f);
                            float d = (float)out_f16[(size_t)c * plane + tidx];
                            if (!isfinite(d) || fabsf(d) < 0.004f) d = 0.0f;
                            float v = base + d;
                            if (v < 0.0f) v = 0.0f; else if (v > 1.0f) v = 1.0f;
                            acc_rgb[(size_t)c * acc_plane + pidx] = (_Float16)((fv ? 0.0f : (float)acc_rgb[(size_t)c * acc_plane + pidx]) + v * wt);
                        }
                    }
                }
            }
        }
    }

    if (ok) {
        // Precompute compact X overlap spans (x_cnt[x] > 1) so solo Y rows skip all solo X interiors in O(1).
        uint32_t ov_x0[16], ov_x1[16];
        uint32_t n_ov = 0;
        int ov_overflow = 0;
        for (uint32_t x = 0; x < w; ) {
            while (x < w && x_cnt[x] <= 1u) x++;
            if (x >= w) break;
            uint32_t s0 = x;
            while (x < w && x_cnt[x] > 1u) x++;
            if (n_ov < 16u) {
                ov_x0[n_ov] = s0;
                ov_x1[n_ov] = x;
                n_ov++;
            } else {
                ov_overflow = 1;
            }
        }
        for (uint32_t gy = 0; gy < h; gy++) {
            const size_t prow = (size_t)gy * w;
            const float row_sc = 255.0f * inv_wy[gy];
            if (y_cnt[gy] > 1u) {
                tex_ane_norm_span(acc_rgb, acc_plane, in_rgba, out_rgba, prow, 0u, w, row_sc, inv_wx
#if defined(__aarch64__) && defined(__ARM_FEATURE_FP16_VECTOR_ARITHMETIC)
                                  , inv_wx_h, vzero, v255
#elif defined(__aarch64__)
                                  , vzero, v255
#endif
                                  );
            } else if (!ov_overflow) {
                for (uint32_t k = 0; k < n_ov; k++) {
                    tex_ane_norm_span(acc_rgb, acc_plane, in_rgba, out_rgba, prow, ov_x0[k], ov_x1[k], row_sc, inv_wx
#if defined(__aarch64__) && defined(__ARM_FEATURE_FP16_VECTOR_ARITHMETIC)
                                      , inv_wx_h, vzero, v255
#elif defined(__aarch64__)
                                      , vzero, v255
#endif
                                      );
                }
            } else {
                for (uint32_t x = 0; x < w; ) {
                    while (x < w && x_cnt[x] <= 1u) x++;
                    if (x >= w) break;
                    uint32_t s0 = x;
                    while (x < w && x_cnt[x] > 1u) x++;
                    tex_ane_norm_span(acc_rgb, acc_plane, in_rgba, out_rgba, prow, s0, x, row_sc, inv_wx
#if defined(__aarch64__) && defined(__ARM_FEATURE_FP16_VECTOR_ARITHMETIC)
                                      , inv_wx_h, vzero, v255
#elif defined(__aarch64__)
                                      , vzero, v255
#endif
                                      );
                }
            }
        }
    }

    if (inv_wx != inv_wx_stk) free(inv_wx);
    if (inv_wy != inv_wy_stk) free(inv_wy);
    if (x_cnt != x_cnt_stk) free(x_cnt);
    if (y_cnt != y_cnt_stk) free(y_cnt);
#if defined(__aarch64__) && defined(__ARM_FEATURE_FP16_VECTOR_ARITHMETIC)
    if (inv_wx_h != inv_wx_h_stk) free(inv_wx_h);
#endif
    tex_ane_acc_put(acc_rgb);
    tex_ane_tile_put(m, tile_buf);
    return ok;
}

#ifndef TEX_ANE_STANDALONE
#include <strings.h>
int dm_thermal_now(void);
int dm_low_power_now(void);
int nvn_heat_rung(void);
int front_env_copy(const char *name, char *out, size_t cap);
void mtl_vc_drop(uint64_t ser);

#ifndef NX_DM_THERMAL_LEVEL_LINE_DECLARED
#define NX_DM_THERMAL_LEVEL_LINE_DECLARED 1
typedef union { _Atomic int v; char pad[128]; } nx_thermal_level_line_t;
__attribute__((weak)) nx_thermal_level_line_t dm_thermal_level_line_ __attribute__((aligned(128), used)) = {0};
#endif
#ifndef NX_THERMAL_LEVEL_NOW_DEFINED
#define NX_THERMAL_LEVEL_NOW_DEFINED 1
static inline int nx_thermal_level_now(void) {
    int t = atomic_load_explicit(&dm_thermal_level_line_.v, memory_order_relaxed);
    if (t > 0) return t;
    return dm_thermal_now();
}
#endif

typedef struct {
    __weak NvPkg *wpk;
    const void *mem;
    uint64_t lsize, stamp, serial, content_hash;
    uint32_t w, h;
    uint8_t *rgba;
} tex_ane_done_t;
static MTLTextureUsage tex_ane_lossy_usage(id<MTLDevice> dev);

enum { TEX_ANE_MAX_INFLIGHT = 4, TEX_ANE_READY_CAP = 8 };
static const uint64_t TEX_ANE_MAX_BYTES = 128ull << 20;
static dispatch_queue_t g_tex_ane_q;
static nvn_ane_model_t *g_tex_ane_model;
static _Atomic int g_tex_ane_model_state;   // 0 uninit, 1 loading, 2 ready, 3 unloading, -1 failed
DM_LINE(_Atomic int, g_tex_ane_inflight, 0);
#define g_tex_ane_inflight (g_tex_ane_inflight_line_.g_tex_ane_inflight)
static _Atomic uint64_t g_tex_ane_restored;
DM_LINE(_Atomic uint64_t, g_tex_ane_live_bytes, 0);
#define g_tex_ane_live_bytes (g_tex_ane_live_bytes_line_.g_tex_ane_live_bytes)
DM_LINE(_Atomic uint64_t, g_tex_ane_lossy_n, 0);
#define g_tex_ane_lossy_n (g_tex_ane_lossy_n_line_.g_tex_ane_lossy_n)
DM_LINE(_Atomic uint64_t, g_tex_ane_lossy_saved_bytes, 0);
#define g_tex_ane_lossy_saved_bytes (g_tex_ane_lossy_saved_bytes_line_.g_tex_ane_lossy_saved_bytes)
static _Atomic uint64_t g_tex_ane_power_at;
static _Atomic int g_tex_ane_th, g_tex_ane_lp, g_tex_ane_battery, g_tex_ane_aside;
#ifndef NX_TEX_ANE_TRACK_KEY_DECLARED
static char g_tex_ane_track_key;
#endif
static os_unfair_lock g_tex_ane_lk = OS_UNFAIR_LOCK_INIT;
static tex_ane_done_t g_tex_ane_ready[TEX_ANE_READY_CAP];
DM_LINE(_Atomic int, g_tex_ane_ready_n, 0);
#define g_tex_ane_ready_n (g_tex_ane_ready_n_line_.g_tex_ane_ready_n)

@interface NvTexAneTrack : NSObject { @public uint64_t bytes; } @end
@implementation NvTexAneTrack
- (void)dealloc {
    if (bytes) atomic_fetch_sub_explicit(&g_tex_ane_live_bytes, bytes, memory_order_relaxed);
}
@end

static int tex_ane_budget_ok(uint64_t add_bytes) {
    if ((dm_gov_rail_flags() & NX_GOV_RAIL_PAUSE_TEX_ANE) != 0u) return 0;
    if ((dm_gov_shield_flags() & NX_GOV_SHIELD_PRE_RAMP) != 0u) return 0;
    if (!dm_gov_ane_admit(NX_GOV_ANE_CLIENT_TEX)) return 0;
    uint32_t gov_av = dm_gov_avail_mb();
    if (gov_av > 0u && gov_av < 1850u) return 0;
    uint64_t cap = (gov_av > 0u && gov_av < 2400u) ? (48ull << 20) : TEX_ANE_MAX_BYTES;
    if (atomic_load_explicit(&g_tex_ane_live_bytes, memory_order_relaxed) + add_bytes > cap) return 0;
    if (g_rh_avail) {
        uint64_t avail = g_rh_avail();
        if (avail && avail < (1024ull << 20)) return 0;
    }
    return 1;
}

// Default 0 on all platforms (1 opt-in via DM_TEX_ANE=1; see docs/env_switches.tsv).
static int tex_ane_on(void) {
    static int v = -1;
    if (v >= 0) return v;
    const char *e = getenv("DM_TEX_ANE");
    if (e && *e) return v = (atoi(e) != 0);
    return v = 0;
}

static int tex_ane_power_step_aside(void) {
    uint64_t t = now_ns();
    uint64_t at = atomic_load_explicit(&g_tex_ane_power_at, memory_order_relaxed);
    if (!at || t < at || (t - at) >= 1000000000ull) {
        atomic_store_explicit(&g_tex_ane_power_at, t, memory_order_relaxed);
        int th = nx_thermal_level_now();
        int lp = dm_low_power_now();
        if (th < 0) {
            NSProcessInfo *pi = NSProcessInfo.processInfo;
            th = (int)pi.thermalState;
            lp = lp || pi.lowPowerModeEnabled;
        }
        atomic_store_explicit(&g_tex_ane_th, th, memory_order_relaxed);
        atomic_store_explicit(&g_tex_ane_lp, lp, memory_order_relaxed);
        char p[32] = "";
        int bat = front_env_copy("DM_PRESET", p, sizeof p) && !strcasecmp(p, "battery");
        atomic_store_explicit(&g_tex_ane_battery, bat, memory_order_relaxed);
    }
    int th = atomic_load_explicit(&g_tex_ane_th, memory_order_relaxed);
    int lp = atomic_load_explicit(&g_tex_ane_lp, memory_order_relaxed);
    int bat = atomic_load_explicit(&g_tex_ane_battery, memory_order_relaxed);
    int rung = nvn_heat_rung();
    int gov_pause = ((dm_gov_rail_flags() & NX_GOV_RAIL_PAUSE_TEX_ANE) != 0u) ||
                    !dm_gov_ane_admit(NX_GOV_ANE_CLIENT_TEX) ||
                    (tex_ane_gov_trim_tier() >= 1u);
    int aside = (th >= 2 || rung > 0 || lp != 0 || bat != 0 || gov_pause);
    int prev = atomic_exchange_explicit(&g_tex_ane_aside, aside, memory_order_relaxed);
    if (aside != prev) {
        MLOG("texture ANE: %s (thermal=%d, heat_rung=%d, low_power=%d, battery=%d, gov_pause=%d)",
             aside ? "steps aside under thermal/battery/governor pressure" : "resumed", th, rung, lp, bat, gov_pause);
    }
    return aside;
}

static void tex_ane_trim_model(void) {
    if (!g_tex_ane_q) {
        tex_ane_tile_free();
        return;
    }
    int expected = 2;
    if (!atomic_compare_exchange_strong_explicit(&g_tex_ane_model_state, &expected, 3,
                                                 memory_order_acq_rel, memory_order_acquire)) {
        return;
    }
    dispatch_async(g_tex_ane_q, ^{ @autoreleasepool {
        if (atomic_load_explicit(&g_tex_ane_inflight, memory_order_acquire) == 0 && g_tex_ane_model) {
            if (nvn_ane_free) nvn_ane_free(g_tex_ane_model);
            g_tex_ane_model = NULL;
            tex_ane_tile_free();
            atomic_store_explicit(&g_tex_ane_model_state, 0, memory_order_release);
            MLOG("texture ANE: TexAneRestoreNet unloaded on background/pressure trim (will reload from cache on demand)");
        } else {
            atomic_store_explicit(&g_tex_ane_model_state, g_tex_ane_model ? 2 : 0, memory_order_release);
        }
    } });
}

static void tex_ane_note_pkg_serials(NvPkg *pk, uint64_t fallback_serial) {
    smu_lock();
    int noted = 0;
    nvn_hmap *tables[] = {&g_by_serial, &g_ghost};
    for (unsigned j = 0; j < 2; j++) for (uint32_t i = 0; i < tables[j]->cap; i++) {
        if (tables[j]->vals[i] != (__bridge void *)pk) continue;
        uint64_t s; memcpy(&s, tables[j]->keys + (size_t)i * tables[j]->klen, sizeof s);
        ser_note(s); if (s == fallback_serial) noted = 1;
    }
    for (uint32_t i = 0; i < g_tex_pins.cap; i++) if (g_tex_pins.vals[i]) {
        tex_pin *pin = g_tex_pins.vals[i];
        if (pin->object != (__bridge void *)pk) continue;
        uint64_t s; memcpy(&s, g_tex_pins.keys + (size_t)i * g_tex_pins.klen, sizeof s);
        ser_note(s); if (s == fallback_serial) noted = 1;
    }
    if (!noted && fallback_serial) ser_note(fallback_serial);
    pthread_mutex_unlock(&g_smu);
}

static void tex_ane_maybe_enqueue(const tex_t *t, NvPkg *pk) {
    if (!tex_ane_on() || tex_ane_power_step_aside() || !t || !t->mem || !pk || !pk->tex || pk->sparse || pk->stored || pk->view || pk->ps) return;
    if (!nvn_ane_available || !nvn_ane_load_mlmodelc || !nvn_ane_eval_f16 || !nvn_ane_available()) return;
    int ms = atomic_load_explicit(&g_tex_ane_model_state, memory_order_acquire);
    if (ms < 0 || ms == 3) return;

    id<MTLTexture> tx = pk->tex;
    if (!tex_ane_eligible_desc(tx.textureType, tx.pixelFormat, tx.width, tx.height,
                               tx.mipmapLevelCount, tx.arrayLength, tx.sampleCount, pk->stored != 0)) {
        return;
    }
    if (!tex_ane_budget_ok((uint64_t)tx.width * tx.height * 4ull)) return;
    int cur = atomic_load_explicit(&g_tex_ane_inflight, memory_order_acquire);
    if (cur >= TEX_ANE_MAX_INFLIGHT) return;

    const int kind = tex_ane_fmt_kind(tx.pixelFormat);
    const uint32_t w = (uint32_t)tx.width, h = (uint32_t)tx.height;
    const uint32_t bpr = (w >> 2) * ((kind == 1) ? 8u : 16u);
    const size_t bc_bytes = (size_t)bpr * (h >> 2);
    uint8_t *bc_copy = (uint8_t *)malloc(bc_bytes);
    if (!bc_copy) return;
    if (nvn_deswizzle(&t->d, 0, 0, t->mem, bc_copy, bpr) != 0) {
        free(bc_copy);
        return;
    }
#ifdef NX_NVN_IO_INC
    const uint64_t chash = atomic_load_explicit(&g_tex_ane_slab_active, memory_order_acquire)
        ? tex_ane_fnv1a64(bc_copy, bc_bytes) : 0;
    if (chash && atomic_load_explicit(&g_tex_ane_slab_cnt, memory_order_acquire) > 0) {
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm_sRGB width:w height:h mipmapped:NO];
        td.storageMode = MTLStorageModePrivate;
        td.allowGPUOptimizedContents = YES;
        td.usage = MTLTextureUsageShaderRead;
        if (w >= 128u && h >= 128u && lossy_mode() >= 1 && lossy_gpu()) {
            MTLTextureUsage lu = tex_ane_lossy_usage(g_dev);
            if (lu) { td.usage = lu; td.compressionType = MTLTextureCompressionTypeLossy; }
        }
        id<MTLTexture> nt = [g_dev newTextureWithDescriptor:td];
        if (nt && tex_ane_slab_try_load(chash, w, h, nt, 1, NULL)) {
            NvTexAneTrack *tr = [NvTexAneTrack new];
            tr->bytes = nt.allocatedSize ? nt.allocatedSize : (uint64_t)w * (uint64_t)h * 4ull;
            atomic_fetch_add_explicit(&g_tex_ane_live_bytes, tr->bytes, memory_order_relaxed);
            objc_setAssociatedObject(nt, &g_tex_ane_track_key, tr, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            res_add(nt);
            res_commit();
            bg_pkg_note(nt);
            id<MTLTexture> old = pk->tex;
            pk->tex = nt;
            pk->tex_seq = 0; pk->tex_gen = 0; pk->direct_pkg = 0;
            if (old) defer_obj_release(old);
            tex_ane_note_pkg_serials(pk, t->serial);
            free(bc_copy);
            return;
        }
    }
#else
    const uint64_t chash = 0;
#endif

    static dispatch_once_t q_once;
    dispatch_once(&q_once, ^{
        dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0);
        g_tex_ane_q = dispatch_queue_create("nx18.tex.ane", attr);
#if TARGET_OS_IPHONE
        (void)[[NSNotificationCenter defaultCenter] addObserverForName:@"UIApplicationDidEnterBackgroundNotification"
                                                                object:nil
                                                                 queue:nil
                                                            usingBlock:^(NSNotification *note) {
            (void)note;
            tex_ane_trim_model();
        }];
#endif
    });
    // Pre-increment before dispatch_async using atomic inc/dec instead of racy dm_gov_note_tex_ane() absolute writes.
    atomic_fetch_add_explicit(&g_tex_ane_inflight, 1, memory_order_acq_rel);
    dm_gov_tex_ane_inc();
    __weak NvPkg *wpk = pk;
    const void *mem = t->mem;
    uint64_t lsize = t->L.size;
    uint64_t stamp = pk->stamp;
    uint64_t serial = t->serial;
    dispatch_async(g_tex_ane_q, ^{ @autoreleasepool {
        if (!tex_ane_power_step_aside() && dm_gov_ane_admit(NX_GOV_ANE_CLIENT_TEX)) {
            if (atomic_load_explicit(&g_tex_ane_model_state, memory_order_acquire) == 0) {
                nvn_ane_model_t *m = nvn_ane_load_mlmodelc("tex_restore", TEX_ANE_PKG_HASH, k_tex_ane_files, TEX_ANE_PKG_FILE_COUNT);
                if (m) {
                    g_tex_ane_model = m;
                    atomic_store_explicit(&g_tex_ane_model_state, 2, memory_order_release);
                    MLOG("texture ANE: TexAneRestoreNet (w6_pal, 256x256 DXT de-blocking) ready on dedicated ANE");
                } else {
                    atomic_store_explicit(&g_tex_ane_model_state, -1, memory_order_release);
                }
            }
            NvPkg *sp = wpk;
            if (sp && !tex_ane_power_step_aside() && dm_gov_ane_admit(NX_GOV_ANE_CLIENT_TEX) &&
                atomic_load_explicit(&g_tex_ane_model_state, memory_order_acquire) == 2 && g_tex_ane_model) {
                uint8_t *dec = (uint8_t *)malloc((size_t)w * h * 4u);
                uint8_t *out = (uint8_t *)malloc((size_t)w * h * 4u);
                if (dec && out) {
                    tex_ane_decode_bc(kind, bc_copy, w, h, dec);
                    if (tex_ane_restore_rgba(g_tex_ane_model, dec, w, h, out)) {
                        os_unfair_lock_lock(&g_tex_ane_lk);
                        int rn = atomic_load_explicit(&g_tex_ane_ready_n, memory_order_relaxed);
                        if (rn < TEX_ANE_READY_CAP) {
                            g_tex_ane_ready[rn] = (tex_ane_done_t){
                                .wpk = wpk, .mem = mem, .lsize = lsize, .stamp = stamp, .serial = serial, .content_hash = chash, .w = w, .h = h, .rgba = out
                            };
                            atomic_store_explicit(&g_tex_ane_ready_n, rn + 1, memory_order_release);
                            out = NULL;
                        }
                        os_unfair_lock_unlock(&g_tex_ane_lk);
                    }
                }
                free(dec);
                free(out);
            }
        }
        free(bc_copy);
        atomic_fetch_sub_explicit(&g_tex_ane_inflight, 1, memory_order_acq_rel);
        dm_gov_tex_ane_dec();
    } });
}

// P1-3: Probe once whether this Apple GPU grants 50% hardware lossy compression on RGBA8Unorm_sRGB
// ShaderRead textures directly, or requires ShaderRead | RenderTarget (both without PixelFormatView).
static MTLTextureUsage tex_ane_lossy_usage(id<MTLDevice> dev) {
    static _Atomic int probed = 0;
    static MTLTextureUsage cached = 0;
    if (!dev || !lossy_gpu()) return 0;
    if (atomic_load_explicit(&probed, memory_order_acquire)) return cached;
    MTLTextureUsage tries[2] = { MTLTextureUsageShaderRead, MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget };
    MTLTextureUsage found = 0;
    for (int k = 0; k < 2; k++) {
        MTLTextureDescriptor *pd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm_sRGB width:128 height:128 mipmapped:NO];
        pd.storageMode = MTLStorageModePrivate;
        pd.allowGPUOptimizedContents = YES;
        pd.usage = tries[k];
        pd.compressionType = MTLTextureCompressionTypeLossy;
        id<MTLTexture> pt = [dev newTextureWithDescriptor:pd];
        if (pt && pt.compressionType == MTLTextureCompressionTypeLossy) { found = tries[k]; break; }
    }
    cached = found;
    atomic_store_explicit(&probed, 1, memory_order_release);
    return found;
}

static inline int tex_ane_drain_limit(void) {
    if ((dm_gov_shield_flags() & NX_GOV_SHIELD_PRE_RAMP) != 0u) return 1;
    if (dm_gov_shield_defer_sweeps()) return 2;
    if (dm_gov_is_active()) {
        int32_t m_us = dm_gov_present_margin_us();
        if (m_us != 0 && m_us < 2000) return 2;
    }
    return TEX_ANE_READY_CAP;
}

static void tex_ane_drain_ready(void) {
    if (atomic_load_explicit(&g_mp_cur, memory_order_relaxed) >= 2 &&
        atomic_load_explicit(&g_tex_ane_inflight, memory_order_acquire) == 0 &&
        atomic_load_explicit(&g_tex_ane_model_state, memory_order_acquire) == 2) {
        tex_ane_trim_model();
    }
    if (!atomic_load_explicit(&g_tex_ane_ready_n, memory_order_acquire)) return;
    tex_ane_done_t batch[TEX_ANE_READY_CAP];
    int max_drain = tex_ane_drain_limit();
    int n = 0;
    os_unfair_lock_lock(&g_tex_ane_lk);
    int cur_n = g_tex_ane_ready_n;
    n = cur_n;
    if (n > max_drain) n = max_drain;
    for (int i = 0; i < n; i++) {
        batch[i] = g_tex_ane_ready[i];
    }
    int rem = cur_n - n;
    for (int i = 0; i < rem; i++) {
        g_tex_ane_ready[i] = g_tex_ane_ready[i + n];
    }
    for (int i = rem; i < cur_n; i++) {
        g_tex_ane_ready[i].wpk = nil;
        g_tex_ane_ready[i].rgba = NULL;
    }
    g_tex_ane_ready_n = rem;
    os_unfair_lock_unlock(&g_tex_ane_lk);

    int added = 0, up_opened = 0;
    for (int i = 0; i < n; i++) {
        NvPkg *pk = batch[i].wpk;
        size_t row = (size_t)batch[i].w * 4u;
        size_t bytes = row * (size_t)batch[i].h;
        if (pk && !pk->stored && !pk->sparse && !pk->view && !pk->ps && pk->stamp == batch[i].stamp && pk->tex
            && tex_ane_fmt_kind(pk->tex.pixelFormat)
            && tex_ane_budget_ok((uint64_t)bytes)
            && (!batch[i].mem || !gsb_held(batch[i].mem, batch[i].lsize))
            && (!pk->span || !batch[i].mem || !nvn_dirty_since_span(pk->span, batch[i].mem, batch[i].lsize, batch[i].stamp))) {
            MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm_sRGB
                                                                                          width:batch[i].w
                                                                                         height:batch[i].h
                                                                                      mipmapped:NO];
            td.storageMode = MTLStorageModePrivate;
            td.allowGPUOptimizedContents = YES;
            td.usage = MTLTextureUsageShaderRead;
            int want_lossy = (batch[i].w >= 128u && batch[i].h >= 128u && lossy_mode() >= 1 && lossy_gpu());
            if (want_lossy) {
                MTLTextureUsage lu = tex_ane_lossy_usage(g_dev);
                if (lu) {
                    td.usage = lu;
                    td.compressionType = MTLTextureCompressionTypeLossy;
                }
            }
            id<MTLTexture> nt = [g_dev newTextureWithDescriptor:td];
            if (nt) {
                if (nt.compressionType == MTLTextureCompressionTypeLossy) {
                    atomic_fetch_add_explicit(&g_tex_ane_lossy_n, 1, memory_order_relaxed);
                    uint64_t asz = (uint64_t)nt.allocatedSize;
                    if (asz && asz < (uint64_t)bytes) {
                        atomic_fetch_add_explicit(&g_tex_ane_lossy_saved_bytes, (uint64_t)bytes - asz, memory_order_relaxed);
                    }
                }
                up_begin();
                up_opened = 1;
                size_t stg_off = 0;
                id<MTLBuffer> stg = up_shared_alloc(bytes, &stg_off);
                if (!stg) {
                    stg = [g_dev newBufferWithLength:bytes options:MTLResourceStorageModeShared];
                    if (stg) { res_add(stg); [g_up_keep addObject:stg]; }
                }
                if (stg) {
                    memcpy((uint8_t *)stg.contents + stg_off, batch[i].rgba, bytes);
#ifdef NX_NVN_IO_INC
                    if (batch[i].content_hash) (void)tex_ane_slab_put(batch[i].content_hash, batch[i].w, batch[i].h, batch[i].rgba, bytes);
#endif
                    NvTexAneTrack *tr = [NvTexAneTrack new];
                    tr->bytes = nt.allocatedSize ? nt.allocatedSize : (uint64_t)bytes;
                    atomic_fetch_add_explicit(&g_tex_ane_live_bytes, tr->bytes, memory_order_relaxed);
                    objc_setAssociatedObject(nt, &g_tex_ane_track_key, tr, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                    res_add(nt);
                    bg_pkg_note(nt);
                    up_blit_add(stg, stg_off, row, bytes, MTLSizeMake(batch[i].w, batch[i].h, 1), nt, 0, 0);
                    added = 1;
                    id<MTLTexture> old = pk->tex;
                    pk->tex = nt;
                    pk->tex_seq = 0; pk->tex_gen = 0; pk->direct_pkg = 0;
                    if (pk->spare && pk->spare.pixelFormat != nt.pixelFormat) {
                        defer_obj_release(pk->spare);
                        pk->spare = nil; pk->spare_stamp = 0; pk->spare_seq = 0; pk->spare_gen = 0;
                    }
                    if (old) defer_obj_release(old);
                    tex_ane_note_pkg_serials(pk, batch[i].serial);
                    uint64_t cnt = atomic_fetch_add_explicit(&g_tex_ane_restored, 1, memory_order_relaxed) + 1;
                    if (cnt == 1) {
                        MLOG("texture ANE: first 2D sRGB DXT sprite/portrait (%ux%u) restored on dedicated ANE", batch[i].w, batch[i].h);
                    }
                }
            }
        }
        free(batch[i].rgba);
    }
    if (up_opened) up_flush();
    else if (added) res_commit();
}

static uint64_t tex_ane_trim_all(int level) {
    uint64_t freed = 0;
    tex_ane_done_t drop[TEX_ANE_READY_CAP];
    int ndrop = 0;
    os_unfair_lock_lock(&g_tex_ane_lk);
    ndrop = atomic_load_explicit(&g_tex_ane_ready_n, memory_order_acquire);
    for (int i = 0; i < ndrop; i++) {
        drop[i] = g_tex_ane_ready[i];
        g_tex_ane_ready[i].wpk = nil;
        g_tex_ane_ready[i].rgba = NULL;
    }
    atomic_store_explicit(&g_tex_ane_ready_n, 0, memory_order_release);
    os_unfair_lock_unlock(&g_tex_ane_lk);
    for (int i = 0; i < ndrop; i++) {
        freed += (uint64_t)drop[i].w * (uint64_t)drop[i].h * 4ull;
        free(drop[i].rgba);
    }
    int drained = (level == 3);
    int unload_model = (level == 1 || level == 2 || level == 3 || level == 4 || level == 6);
    int evict_live = (level == 2 || level == 3 || level == 4 || level == 6);
    if (unload_model) tex_ane_trim_model();
    if (evict_live && atomic_load_explicit(&g_tex_ane_live_bytes, memory_order_relaxed) > 0) {
        NSMutableArray<id<MTLTexture>> *evict = [NSMutableArray array];
        NSHashTable<id<MTLTexture>> *seen = [NSHashTable hashTableWithOptions:NSPointerFunctionsObjectPointerPersonality | NSPointerFunctionsStrongMemory];
        uint64_t drop_buf[64];
        uint64_t *drop_sers = drop_buf;
        uint32_t drop_n = 0, drop_cap = 64;
        CFMutableSetRef held = NULL;
        if (level == 2) {
            rmu_lock();
            held = treg_held_set();
            smu_lock();
            rmu_unlock();
        } else {
            smu_lock();
        }
        nvn_hmap *tables[] = {&g_by_serial, &g_ghost};
        for (unsigned j = 0; j < 2; j++) {
            for (uint32_t i = 0; i < tables[j]->cap; i++) {
                void *val = tables[j]->vals[i];
                if (!val) continue;
                id obj = (__bridge id)val;
                if (![obj isKindOfClass:[NvPkg class]]) continue;
                NvPkg *pk = (NvPkg *)obj;
                id<MTLTexture> tx = pk->tex;
                if (!tx || pk->stored || pk->sparse || pk->ps) continue;
                if (!objc_getAssociatedObject(tx, &g_tex_ane_track_key)) continue;
                // On TRIM_CRIT (level == 2), proactively evict cold unreferenced RGBA8 NvPkg entries so
                // their 4x RGBA8 backing is released behind fence and next draw re-uploads native 1x BC.
                if (level == 2 && j == 0 && held &&
                    !CFSetContainsValue(held, (__bridge const void *)tx) &&
                    !tex_object_pinned(pk) && !tex_object_pinned(tx) &&
                    (pk->sub == 0 || pk->sub + 120ull < g_sub_serial)) {
                    uint64_t ser = 0;
                    memcpy(&ser, tables[j]->keys + (size_t)i * tables[j]->klen, sizeof ser);
                    if (drop_n == drop_cap) {
                        drop_cap *= 2u;
                        uint64_t *nd = realloc(drop_sers == drop_buf ? NULL : drop_sers, (size_t)drop_cap * sizeof *nd);
                        if (nd) {
                            if (drop_sers == drop_buf) memcpy(nd, drop_buf, (size_t)drop_n * sizeof *nd);
                            drop_sers = nd;
                        } else {
                            drop_cap /= 2u;
                        }
                    }
                    if (drop_n < drop_cap) {
                        drop_sers[drop_n++] = ser;
                        if (![seen containsObject:tx]) {
                            [seen addObject:tx];
                            freed += tx.allocatedSize;
                        }
                        continue;
                    }
                }
                if (![seen containsObject:tx]) {
                    [seen addObject:tx];
                    [evict addObject:tx];
                    freed += tx.allocatedSize;
                }
            }
        }
        for (uint32_t k = 0; k < drop_n; k++) {
            id o = hm_get_id(&g_by_serial, &drop_sers[k]);
            if ([o isKindOfClass:[NvPkg class]]) {
                NvPkg *pk = (NvPkg *)o;
                if (pk->has_share_key) {
                    NvPkgRef *r = hm_get_id(&g_pkg_share, &pk->share_key);
                    if (r && r->pkg == pk) hm_del_id(&g_pkg_share, &pk->share_key);
                    pk->has_share_key = 0;
                }
            }
            live_del_locked(drop_sers[k]);
        }
        smu_unlock();
        if (held) CFRelease(held);
        for (uint32_t k = 0; k < drop_n; k++) {
            mtl_vc_drop(drop_sers[k]);
        }
        if (drop_sers != drop_buf) free(drop_sers);
        if (evict.count) {
            if (drained) {
                for (id<MTLTexture> tx in evict) [tx setPurgeableState:MTLPurgeableStateEmpty];
            }
            up_lost_add(evict);
            smu_lock(); ser_bump_bare(EPR_LOST); pthread_mutex_unlock(&g_smu);
        }
    }
    return freed;
}

static id<MTLTexture> tex_ane_ensure_native(const tex_t *t, id<MTLTexture> mt) {
    if (__builtin_expect(!t || !mt || !fmt_compressed(t->d.format) || mtl_fmt_block(mt.pixelFormat), 1)) return mt;
    id holder = tex_get_for(t);
    if (![holder isKindOfClass:[NvPkg class]]) return mt;
    NvPkg *pk = (NvPkg *)holder;
    uint64_t st = 0;
    id<MTLTexture> bc = pkg_upload(t, &st, nil, 0, NULL, pk, 0);
    if (!bc) return mt;
    id<MTLTexture> old = pk->tex;
    pk->tex = bc; pk->tex_seq = g_pkg_seq; pk->tex_gen = g_pkg_gen; pk->stamp = pk->seen = st;
    if (old) defer_obj_release(old);
    tex_ane_note_pkg_serials(pk, t->serial);
    return bc;
}
#endif
