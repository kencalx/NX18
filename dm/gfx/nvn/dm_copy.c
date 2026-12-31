// dm_copy_big (dm_copy.h): large host CPU copies through the SME unit in streaming-SVE mode (dm_copy_ssve.S), A20 audit item 3 (NX18-X2.0 a20-audit-2026-11-29.md,
// a20-items-2026-12-01.md). The system memcpy, on macOS and iOS 27 alike, is a NEON copy (LDNP / STNP) that never enters streaming mode; through the SME unit's own path
// to the L2 this copy measured, on an M4 Max from 128 KB up, 1.3-2.2x memcpy with the source in the caches, 1.0-1.1x from DRAM, and 0.8-1.05x into pages never touched
// (the page faults dominate). What the copy here does, from xnu's doc/arm/sme.md:
// - Chunks of DMC_CHUNK bytes, each one smstart sm ... smstop sm: a thread in streaming mode costs more at every kernel entry (its Z / P state is saved), so it leaves the mode
//   between chunks, and a chunk takes a few microseconds.
// - The pages of each chunk are touched before the switch (a byte of the source read, a byte of the destination written with the source's byte, per 16 KB page): a page fault
//   in streaming mode costs more, and a fresh destination (a malloc of megabytes) would fault on every page (untouched: 0.7x memcpy into fresh pages).
// - One thread at a time (g_busy): the SME unit is shared by the cores of a cluster and the priority control (SMPRI) is not set, so a second thread that finds it busy copies
//   with memcpy rather than queue behind the first.
// - ZA stays off (smstart sm, not smstart), so a context switch saves no ZA / ZT0 state, and no call is made in streaming mode.
// The first streaming instruction of a thread traps once while the kernel allocates its state; that is a one-off cost per thread.
// Switch DM_SSVE_COPY: 1 on (with SME2: hw.optional.arm.FEAT_SME2); unset or 0 memcpy everywhere (the default since 12-01: on the M4 Max it was 0.82-0.89x memcpy into fresh
// memory above 512 KB, the sparse gather's case, and no game run made a copy this large); read once. Energy per byte on the A20 is the open question: the phone A/B
// compares two sessions with the switch at 0 and at 1 (the power ticks' CPU energy, and this file's big-copy line in each tick that had copies).
#include "dm_copy.h"
#include "../../host/dm_line.h"
#if defined(__APPLE__)
#include <TargetConditionals.h>
#endif
#include <mach/mach_time.h>
#include <stdarg.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <math.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/sysctl.h>
#include <unistd.h>
#if defined(__aarch64__)
#include <arm_neon.h>
#endif

// dm.h's log line without the game profile it includes: the host's dm_log replaces this weak one at link time, as dm.h's does
__attribute__((format(printf, 1, 2))) void dm_log(const char *fmt, ...);
__attribute__((weak)) void dm_log(const char *fmt, ...) { va_list ap; va_start(ap, fmt); flockfile(stderr); vfprintf(stderr, fmt, ap); fputc('\n', stderr); funlockfile(stderr); va_end(ap); }
#define LOG(...) dm_log("[dm] " __VA_ARGS__)

#define DMC_CHUNK (256u << 10)

#if defined(__aarch64__)
void dm_ssve_copy(void *dst, const void *src, size_t n);   // dm_copy_ssve.S
#else
size_t dm_ssve_zero_sparse(void *page_aligned_dst, size_t page_aligned_len) {
    uint8_t *p = (uint8_t *)page_aligned_dst;
    size_t len = page_aligned_len & ~(size_t)4095u, dirty = 0;
    for (size_t off = 0; off < len; off += 4096u) {
        const uint64_t *q = (const uint64_t *)(p + off);
        uint64_t acc = 0;
        for (size_t i = 0; i < 512u; i++) acc |= q[i];
        if (acc) { memset(p + off, 0, 4096u); dirty++; }
    }
    return dirty;
}
int dm_ssve_has_nonfinite(const void *data, size_t byte_len, int elem_bytes) {
    const uint8_t *p = (const uint8_t *)data;
    if (elem_bytes == 2) {
        for (size_t i = 0; i + 2u <= byte_len; i += 2u) {
            uint16_t v; memcpy(&v, p + i, 2u);
            if ((v & 0x7c00u) == 0x7c00u) return 1;
        }
    } else if (elem_bytes == 4) {
        for (size_t i = 0; i + 4u <= byte_len; i += 4u) {
            uint32_t v; memcpy(&v, p + i, 4u);
            if ((v & 0x7f800000u) == 0x7f800000u) return 1;
        }
    } else {
        return -1;
    }
    return 0;
}
void dm_ssve_deswizzle_gobs(uint8_t *dst_row0, size_t pitch, const uint8_t *gob_src, size_t num_gobs_x, size_t gob_stride) {
    static const uint16_t xoff[4] = {0, 32, 256, 288};
    static const uint16_t yoff[8] = {0, 16, 64, 80, 128, 144, 192, 208};
    for (size_t gx = 0; gx < num_gobs_x; gx++, dst_row0 += 64u, gob_src += gob_stride) {
        for (size_t r = 0; r < 8u; r++) {
            uint8_t *dst = dst_row0 + r * pitch;
            const uint8_t *src = gob_src + yoff[r];
            for (size_t c = 0; c < 4u; c++) memcpy(dst + c * 16u, src + xoff[c], 16u);
        }
    }
}
void dm_ssve_deswizzle_gobs_sw2(uint8_t *dst_row0, size_t pitch, const uint8_t *gob_src, size_t num_gobs_x, size_t gob_stride) {
    static const uint16_t xoff[4] = {0, 64, 256, 320};
    static const uint16_t yoff[8] = {0, 16, 32, 48, 128, 144, 160, 176};
    for (size_t gx = 0; gx < num_gobs_x; gx++, dst_row0 += 64u, gob_src += gob_stride) {
        for (size_t r = 0; r < 8u; r++) {
            uint8_t *dst = dst_row0 + r * pitch;
            const uint8_t *src = gob_src + yoff[r];
            for (size_t c = 0; c < 4u; c++) memcpy(dst + c * 16u, src + xoff[c], 16u);
        }
    }
}
void dm_ssve_deswizzle_gobs_bands(uint8_t *dst_row0, size_t pitch, const uint8_t *gob_src,
                                  size_t num_gobs_x, size_t gob_stride, size_t num_bands,
                                  size_t band_wrap_step, uint64_t bh_and_rem) {
    uint32_t bh = (uint32_t)(bh_and_rem >> 32);
    uint32_t rem = (uint32_t)(bh_and_rem & 0xFFFFFFFFu);
    if (!bh) bh = 1u;
    if (!rem) rem = bh;
    for (size_t b = 0; b < num_bands; b++) {
        dm_ssve_deswizzle_gobs(dst_row0, pitch, gob_src, num_gobs_x, gob_stride);
        dst_row0 += 8u * pitch;
        if (--rem == 0u) { rem = bh; gob_src += band_wrap_step; }
        else gob_src += 512u;
    }
}
void dm_ssve_deswizzle_gobs_sw2_bands(uint8_t *dst_row0, size_t pitch, const uint8_t *gob_src,
                                      size_t num_gobs_x, size_t gob_stride, size_t num_bands,
                                      size_t band_wrap_step, uint64_t bh_and_rem) {
    uint32_t bh = (uint32_t)(bh_and_rem >> 32);
    uint32_t rem = (uint32_t)(bh_and_rem & 0xFFFFFFFFu);
    if (!bh) bh = 1u;
    if (!rem) rem = bh;
    for (size_t b = 0; b < num_bands; b++) {
        dm_ssve_deswizzle_gobs_sw2(dst_row0, pitch, gob_src, num_gobs_x, gob_stride);
        dst_row0 += 8u * pitch;
        if (--rem == 0u) { rem = bh; gob_src += band_wrap_step; }
        else gob_src += 512u;
    }
}
void dm_ssve_swizzle_gobs(uint8_t *gob_dst, const uint8_t *src_row0, size_t pitch,
                          size_t num_gobs_x, size_t gob_stride) {
    static const uint16_t xoff[4] = {0, 32, 256, 288};
    static const uint16_t yoff[8] = {0, 16, 64, 80, 128, 144, 192, 208};
    for (size_t gx = 0; gx < num_gobs_x; gx++, src_row0 += 64u, gob_dst += gob_stride) {
        for (size_t r = 0; r < 8u; r++) {
            const uint8_t *src = src_row0 + r * pitch;
            uint8_t *dst = gob_dst + yoff[r];
            for (size_t c = 0; c < 4u; c++) memcpy(dst + xoff[c], src + c * 16u, 16u);
        }
    }
}
void dm_ssve_swizzle_gobs_sw2(uint8_t *gob_dst, const uint8_t *src_row0, size_t pitch,
                              size_t num_gobs_x, size_t gob_stride) {
    static const uint16_t xoff[4] = {0, 64, 256, 320};
    static const uint16_t yoff[8] = {0, 16, 32, 48, 128, 144, 160, 176};
    for (size_t gx = 0; gx < num_gobs_x; gx++, src_row0 += 64u, gob_dst += gob_stride) {
        for (size_t r = 0; r < 8u; r++) {
            const uint8_t *src = src_row0 + r * pitch;
            uint8_t *dst = gob_dst + yoff[r];
            for (size_t c = 0; c < 4u; c++) memcpy(dst + xoff[c], src + c * 16u, 16u);
        }
    }
}
void dm_ssve_swizzle_gobs_bands(uint8_t *gob_dst, const uint8_t *src_row0, size_t pitch,
                                size_t num_gobs_x, size_t gob_stride, size_t num_bands,
                                size_t band_wrap_step, uint64_t bh_and_rem) {
    uint32_t bh = (uint32_t)(bh_and_rem >> 32);
    uint32_t rem = (uint32_t)(bh_and_rem & 0xFFFFFFFFu);
    if (!bh) bh = 1u;
    if (!rem) rem = bh;
    for (size_t b = 0; b < num_bands; b++) {
        dm_ssve_swizzle_gobs(gob_dst, src_row0, pitch, num_gobs_x, gob_stride);
        src_row0 += 8u * pitch;
        if (--rem == 0u) { rem = bh; gob_dst += band_wrap_step; }
        else gob_dst += 512u;
    }
}
void dm_ssve_swizzle_gobs_sw2_bands(uint8_t *gob_dst, const uint8_t *src_row0, size_t pitch,
                                    size_t num_gobs_x, size_t gob_stride, size_t num_bands,
                                    size_t band_wrap_step, uint64_t bh_and_rem) {
    uint32_t bh = (uint32_t)(bh_and_rem >> 32);
    uint32_t rem = (uint32_t)(bh_and_rem & 0xFFFFFFFFu);
    if (!bh) bh = 1u;
    if (!rem) rem = bh;
    for (size_t b = 0; b < num_bands; b++) {
        dm_ssve_swizzle_gobs_sw2(gob_dst, src_row0, pitch, num_gobs_x, gob_stride);
        src_row0 += 8u * pitch;
        if (--rem == 0u) { rem = bh; gob_dst += band_wrap_step; }
        else gob_dst += 512u;
    }
}
void dm_ssve_swizzle_rb_u8(uint8_t *dst, const uint8_t *src, size_t npixels) {
    for (size_t i = 0; i < npixels; i++) {
        size_t k = i * 4u;
        uint8_t r = src[k], g = src[k + 1], b = src[k + 2], a = src[k + 3];
        dst[k] = b; dst[k + 1] = g; dst[k + 2] = r; dst[k + 3] = a;
    }
}
void dm_ssve_nv12_to_rgba(uint8_t *dst_rgba, size_t dst_stride, const uint8_t *y_plane, size_t y_stride,
                          const uint8_t *uv_plane, size_t uv_stride, uint32_t width, uint32_t height,
                          const int32_t coeffs[6]) {
    if (!dst_rgba || !y_plane || !uv_plane || !coeffs) return;
    uint32_t w64 = width & ~63u, h2 = height & ~1u;
    int Y = coeffs[0], RV = coeffs[1], GU = coeffs[2], GV = coeffs[3], BU = coeffs[4], y0 = coeffs[5];
    for (uint32_t y = 0; y < h2; y++) {
        const uint8_t *py = y_plane + (size_t)y * y_stride;
        const uint8_t *puv = uv_plane + (size_t)(y >> 1) * uv_stride;
        uint8_t *o = dst_rgba + (size_t)y * dst_stride;
        for (uint32_t x = 0; x < w64; x++) {
            int l = ((int)py[x] - y0) * Y;
            int u = (int)puv[(x & ~1u)] - 128, v = (int)puv[(x & ~1u) + 1u] - 128;
            int r = (l + RV * v + 32768) >> 16;
            int g = (l - GU * u - GV * v + 32768) >> 16;
            int b = (l + BU * u + 32768) >> 16;
            o[4u * x] = (uint8_t)(r < 0 ? 0 : r > 255 ? 255 : r);
            o[4u * x + 1u] = (uint8_t)(g < 0 ? 0 : g > 255 ? 255 : g);
            o[4u * x + 2u] = (uint8_t)(b < 0 ? 0 : b > 255 ? 255 : b);
            o[4u * x + 3u] = 255;
        }
    }
}
static inline uint8_t dm_bc_div3_(uint32_t x) { return (uint8_t)((x * 21846u) >> 16u); }
static inline uint8_t dm_bc_div5_(uint32_t x) { return (uint8_t)((x * 13108u) >> 16u); }
static inline uint8_t dm_bc_div7_(uint32_t x) { return (uint8_t)((x * 9363u) >> 16u); }
static inline void dm_bc_rgb565_(uint16_t c, uint8_t rgb[3]) {
    uint32_t r = (c >> 11) & 31u, g = (c >> 5) & 63u, b = c & 31u;
    rgb[0] = (uint8_t)((r << 3) | (r >> 2));
    rgb[1] = (uint8_t)((g << 2) | (g >> 4));
    rgb[2] = (uint8_t)((b << 3) | (b >> 2));
}
void dm_ssve_decode_bc_blocks(uint8_t *dst_blocks_rgba64, const uint8_t *src_bc, size_t nblocks, int bc_type) {
    if (!dst_blocks_rgba64 || !src_bc || !nblocks || bc_type < 1 || bc_type > 3) return;
    const size_t bpb = (bc_type == 1) ? 8u : 16u;
    for (size_t b = 0; b < nblocks; b++) {
        const uint8_t *blk = src_bc + b * bpb;
        const uint8_t *cblk = (bc_type == 1) ? blk : (blk + 8);
        uint8_t alpha[16];
        if (bc_type == 1) {
            memset(alpha, 255, 16);
        } else if (bc_type == 2) {
            for (int i = 0; i < 8; i++) {
                alpha[i * 2 + 0] = (uint8_t)((blk[i] & 0x0Fu) * 17u);
                alpha[i * 2 + 1] = (uint8_t)((blk[i] >> 4) * 17u);
            }
        } else {
            uint8_t a0 = blk[0], a1 = blk[1], ap[8];
            ap[0] = a0; ap[1] = a1;
            if (a0 > a1) {
                ap[2] = dm_bc_div7_(6u * a0 + 1u * a1 + 3u);
                ap[3] = dm_bc_div7_(5u * a0 + 2u * a1 + 3u);
                ap[4] = dm_bc_div7_(4u * a0 + 3u * a1 + 3u);
                ap[5] = dm_bc_div7_(3u * a0 + 4u * a1 + 3u);
                ap[6] = dm_bc_div7_(2u * a0 + 5u * a1 + 3u);
                ap[7] = dm_bc_div7_(1u * a0 + 6u * a1 + 3u);
            } else {
                ap[2] = dm_bc_div5_(4u * a0 + 1u * a1 + 2u);
                ap[3] = dm_bc_div5_(3u * a0 + 2u * a1 + 2u);
                ap[4] = dm_bc_div5_(2u * a0 + 3u * a1 + 2u);
                ap[5] = dm_bc_div5_(1u * a0 + 4u * a1 + 2u);
                ap[6] = 0u; ap[7] = 255u;
            }
            uint64_t abits = 0;
            for (int i = 0; i < 6; i++) abits |= ((uint64_t)blk[2 + i]) << (i * 8);
            for (int i = 0; i < 16; i++) alpha[i] = ap[(abits >> (i * 3)) & 7u];
        }
        uint16_t c0 = (uint16_t)cblk[0] | ((uint16_t)cblk[1] << 8);
        uint16_t c1 = (uint16_t)cblk[2] | ((uint16_t)cblk[3] << 8);
        uint8_t pal[4][4];
        dm_bc_rgb565_(c0, pal[0]); pal[0][3] = 255;
        dm_bc_rgb565_(c1, pal[1]); pal[1][3] = 255;
        if (bc_type != 1 || c0 > c1) {
            for (int ch = 0; ch < 3; ch++) {
                pal[2][ch] = dm_bc_div3_(2u * pal[0][ch] + pal[1][ch] + 1u);
                pal[3][ch] = dm_bc_div3_(pal[0][ch] + 2u * pal[1][ch] + 1u);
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
        uint8_t *out = dst_blocks_rgba64 + b * 64u;
        for (uint32_t i = 0; i < 16u; i++) {
            uint32_t sel = (bits >> (i * 2u)) & 3u;
            out[i * 4u + 0u] = pal[sel][0];
            out[i * 4u + 1u] = pal[sel][1];
            out[i * 4u + 2u] = pal[sel][2];
            out[i * 4u + 3u] = (bc_type == 1) ? pal[sel][3] : alpha[i];
        }
    }
}
static inline void dm_bc45_chan_scalar_(const uint8_t *ch, int is_snorm, uint8_t out16[16]) {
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
        pal[2] = dm_bc_div7_(6u * u0 + 1u * u1 + 3u);
        pal[3] = dm_bc_div7_(5u * u0 + 2u * u1 + 3u);
        pal[4] = dm_bc_div7_(4u * u0 + 3u * u1 + 3u);
        pal[5] = dm_bc_div7_(3u * u0 + 4u * u1 + 3u);
        pal[6] = dm_bc_div7_(2u * u0 + 5u * u1 + 3u);
        pal[7] = dm_bc_div7_(1u * u0 + 6u * u1 + 3u);
    } else {
        pal[2] = dm_bc_div5_(4u * u0 + 1u * u1 + 2u);
        pal[3] = dm_bc_div5_(3u * u0 + 2u * u1 + 2u);
        pal[4] = dm_bc_div5_(2u * u0 + 3u * u1 + 2u);
        pal[5] = dm_bc_div5_(1u * u0 + 4u * u1 + 2u);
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
void dm_ssve_decode_bc45_blocks(uint8_t *dst_blocks_rgba64, const uint8_t *src_bc, size_t nblocks, int bc_type) {
    if (!dst_blocks_rgba64 || !src_bc || !nblocks || bc_type < DM_BC4_UNORM || bc_type > DM_BC5_SNORM) return;
    const int is_snorm = (bc_type & 1) != 0;
    const int is_bc5 = (bc_type >= DM_BC5_UNORM);
    const size_t bpb = is_bc5 ? 16u : 8u;
    for (size_t b = 0; b < nblocks; b++) {
        const uint8_t *blk = src_bc + b * bpb;
        uint8_t r16[16], g16[16];
        dm_bc45_chan_scalar_(blk, is_snorm, r16);
        if (is_bc5) dm_bc45_chan_scalar_(blk + 8, is_snorm, g16);
        else memset(g16, 0, sizeof(g16));
        uint8_t *out = dst_blocks_rgba64 + b * 64u;
        for (uint32_t i = 0; i < 16u; i++) {
            out[i * 4u + 0u] = r16[i];
            out[i * 4u + 1u] = g16[i];
            out[i * 4u + 2u] = 0u;
            out[i * 4u + 3u] = 255u;
        }
    }
}
static inline float dm_f16_bits_to_f32_(uint16_t h) {
    uint32_t sign = ((uint32_t)(h & 0x8000u)) << 16;
    uint32_t exp = (h >> 10) & 0x1Fu;
    uint32_t mant = h & 0x3FFu;
    uint32_t f;
    if (exp == 0u) {
        if (mant == 0u) { f = sign; }
        else {
            exp = 127u - 14u;
            while ((mant & 0x400u) == 0u) { mant <<= 1; exp--; }
            mant &= 0x3FFu;
            f = sign | (exp << 23) | (mant << 13);
        }
    } else if (exp == 31u) {
        f = sign | 0x7F800000u | (mant << 13);
    } else {
        f = sign | ((exp + (127u - 15u)) << 23) | (mant << 13);
    }
    float out; memcpy(&out, &f, 4u);
    return out;
}
static inline uint16_t dm_f32_to_f16_bits_(float val) {
    uint32_t f; memcpy(&f, &val, 4u);
    uint16_t sign = (uint16_t)((f >> 16) & 0x8000u);
    int32_t exp = (int32_t)((f >> 23) & 0xFFu) - 127 + 15;
    uint32_t mant = f & 0x7FFFFFu;
    if (exp <= 0) {
        if (exp < -10) return sign;
        mant |= 0x800000u;
        uint32_t sh = (uint32_t)(14 - exp);
        uint32_t half = 1u << (sh - 1u);
        uint32_t rem = mant & ((1u << sh) - 1u);
        uint32_t res = mant >> sh;
        if (rem > half || (rem == half && (res & 1u))) res++;
        return (uint16_t)(sign | res);
    }
    if (exp >= 31) return (uint16_t)(sign | 0x7C00u | (mant ? 0x0200u : 0u));
    uint32_t rem = mant & 0x1FFFu;
    uint32_t res = mant >> 13;
    if (rem > 0x1000u || (rem == 0x1000u && (res & 1u))) {
        res++;
        if (res == 0x400u) { res = 0u; exp++; if (exp >= 31) return (uint16_t)(sign | 0x7C00u); }
    }
    return (uint16_t)(sign | ((uint32_t)exp << 10) | res);
}
void dm_ssve_rgba8_to_nchw_f16(uint16_t *dst_r, uint16_t *dst_g, uint16_t *dst_b, const uint8_t *src_rgba, size_t npixels) {
    if (!dst_r || !dst_g || !dst_b || !src_rgba) return;
    const float inv255 = dm_f16_bits_to_f32_(0x1C04u);
    for (size_t i = 0; i < npixels; i++) {
        dst_r[i] = dm_f32_to_f16_bits_((float)src_rgba[i * 4u + 0u] * inv255);
        dst_g[i] = dm_f32_to_f16_bits_((float)src_rgba[i * 4u + 1u] * inv255);
        dst_b[i] = dm_f32_to_f16_bits_((float)src_rgba[i * 4u + 2u] * inv255);
    }
}
void dm_ssve_nchw_f16_delta_to_rgba8(uint8_t *dst_rgba, const uint8_t *base_rgba,
                                     const uint16_t *delta_r, const uint16_t *delta_g, const uint16_t *delta_b,
                                     size_t npixels, uint32_t dz_max_f16_packed) {
    if (!dst_rgba || !base_rgba || !delta_r || !delta_g || !delta_b) return;
    uint16_t dz_bits = dz_max_f16_packed ? (uint16_t)(dz_max_f16_packed & 0xFFFFu) : 0x1C19u;
    uint16_t max_bits = (uint16_t)(dz_max_f16_packed >> 16);
    if (!max_bits) max_bits = 0x7BFFu;
    float dz = dm_f16_bits_to_f32_(dz_bits);
    float maxf = dm_f16_bits_to_f32_(max_bits);
    const uint16_t *dp[3] = { delta_r, delta_g, delta_b };
    for (size_t i = 0; i < npixels; i++) {
        uint8_t a = base_rgba[i * 4u + 3u];
        for (int c = 0; c < 3; c++) {
            uint16_t dh = dp[c][i];
            float d = ((dh & 0x7C00u) == 0x7C00u) ? 0.0f : dm_f16_bits_to_f32_(dh);
            float ad = d < 0.0f ? -d : d;
            if (ad < dz || ad > maxf) d = 0.0f;
            float v = (float)base_rgba[i * 4u + (size_t)c] + d * 255.0f;
            if (v < 0.0f) v = 0.0f; else if (v > 255.0f) v = 255.0f;
            int iv = (int)(v + 0.5f);
            dst_rgba[i * 4u + (size_t)c] = (uint8_t)(iv < 0 ? 0 : (iv > 255 ? 255 : iv));
        }
        dst_rgba[i * 4u + 3u] = a;
    }
}
void dm_ssve_rgba8_to_nchw4_f16_2d(uint16_t *const dst_planes[4], const uint8_t *src_rgba,
                                   size_t src_stride_bytes, size_t dst_row_stride_elems,
                                   uint32_t row_px, uint32_t nrows) {
    if (!dst_planes || !src_rgba || !row_px || !nrows) return;
    if (!dst_planes[0] || !dst_planes[1] || !dst_planes[2] || !dst_planes[3]) return;
    const float inv255 = dm_f16_bits_to_f32_(0x1C04u);
    for (uint32_t y = 0; y < nrows; y++) {
        const uint8_t *sr = src_rgba + (size_t)y * src_stride_bytes;
        size_t doff = (size_t)y * dst_row_stride_elems;
        for (uint32_t x = 0; x < row_px; x++) {
            dst_planes[0][doff + x] = dm_f32_to_f16_bits_((float)sr[(size_t)x * 4u + 0u] * inv255);
            dst_planes[1][doff + x] = dm_f32_to_f16_bits_((float)sr[(size_t)x * 4u + 1u] * inv255);
            dst_planes[2][doff + x] = dm_f32_to_f16_bits_((float)sr[(size_t)x * 4u + 2u] * inv255);
            dst_planes[3][doff + x] = dm_f32_to_f16_bits_((float)sr[(size_t)x * 4u + 3u] * inv255);
        }
    }
}
void dm_ssve_nchw_f16_delta_to_rgba8_2d(uint8_t *dst_rgba, const uint8_t *base_rgba,
                                        size_t rgba_stride_bytes,
                                        const uint16_t *const delta_planes[3],
                                        size_t delta_row_stride_elems,
                                        uint32_t row_px, uint32_t nrows,
                                        uint32_t dz_max_f16_packed) {
    if (!dst_rgba || !base_rgba || !delta_planes || !row_px || !nrows) return;
    if (!delta_planes[0] || !delta_planes[1] || !delta_planes[2]) return;
    for (uint32_t y = 0; y < nrows; y++) {
        size_t doff = (size_t)y * delta_row_stride_elems;
        dm_ssve_nchw_f16_delta_to_rgba8(dst_rgba + (size_t)y * rgba_stride_bytes,
                                        base_rgba + (size_t)y * rgba_stride_bytes,
                                        delta_planes[0] + doff, delta_planes[1] + doff, delta_planes[2] + doff,
                                        row_px, dz_max_f16_packed);
    }
}

void dm_ssve_tex_ane_accum_f16(uint16_t *const acc_planes[3], const uint8_t *base_rgba,
                               const uint16_t *const delta_planes[3], const uint16_t *wx_f16,
                               size_t npixels, uint32_t wy_and_flags, uint32_t dz_max_f16_packed) {
    if (!acc_planes || !base_rgba || !delta_planes || !npixels) return;
    if (!acc_planes[0] || !acc_planes[1] || !acc_planes[2]) return;
    if (!delta_planes[0] || !delta_planes[1] || !delta_planes[2]) return;
    uint16_t dz_u16 = (uint16_t)(dz_max_f16_packed & 0xffffu);
    uint16_t max_u16 = (uint16_t)(dz_max_f16_packed >> 16);
    if (!dz_u16 && !max_u16) { dz_u16 = 0x1c19u; max_u16 = 0x7bffu; }
    else if (!max_u16) { max_u16 = 0x7bffu; }
    float dz_f = dm_f16_bits_to_f32_(dz_u16);
    float max_f = dm_f16_bits_to_f32_(max_u16);
    float wy = dm_f16_bits_to_f32_((uint16_t)(wy_and_flags & 0xffffu));
    int first_visit = (wy_and_flags >> 16) & 1u;
    const float inv255 = 1.0f / 255.0f;
    for (size_t i = 0; i < npixels; i++) {
        float w = wx_f16 ? (dm_f16_bits_to_f32_(wx_f16[i]) * wy) : wy;
        for (int c = 0; c < 3; c++) {
            float d = dm_f16_bits_to_f32_(delta_planes[c][i]);
            float ad = d < 0.0f ? -d : d;
            if (!(ad >= dz_f && ad <= max_f)) d = 0.0f;
            float v = (float)base_rgba[i * 4u + (size_t)c] * inv255 + d;
            if (v < 0.0f) v = 0.0f; else if (v > 1.0f) v = 1.0f;
            float out = first_visit ? (v * w) : (dm_f16_bits_to_f32_(acc_planes[c][i]) + v * w);
            acc_planes[c][i] = dm_f32_to_f16_bits_(out);
        }
    }
}

void dm_ssve_tex_ane_norm_rgba8(uint8_t *dst_rgba, const uint8_t *base_rgba,
                                const uint16_t *const acc_planes[3], const uint16_t *inv_wx_f16,
                                size_t npixels, uint16_t row_sc_f16) {
    if (!dst_rgba || !base_rgba || !acc_planes || !npixels) return;
    if (!acc_planes[0] || !acc_planes[1] || !acc_planes[2]) return;
    float row_sc = dm_f16_bits_to_f32_(row_sc_f16);
    for (size_t i = 0; i < npixels; i++) {
        float sc = inv_wx_f16 ? (dm_f16_bits_to_f32_(inv_wx_f16[i]) * row_sc) : row_sc;
        uint8_t a = base_rgba[i * 4u + 3u];
        for (int c = 0; c < 3; c++) {
            float v = dm_f16_bits_to_f32_(acc_planes[c][i]) * sc;
            if (!(v > 0.0f)) v = 0.0f; else if (v > 255.0f) v = 255.0f;
            dst_rgba[i * 4u + (size_t)c] = (uint8_t)lrintf(v);
        }
        dst_rgba[i * 4u + 3u] = a;
    }
}

void dm_ssve_i420_to_rgba(uint8_t *dst_rgba, size_t dst_stride,
                          const uint8_t *const yuv_planes[3], const size_t yuv_strides[3],
                          uint32_t width, uint32_t height, const int32_t coeffs[6]) {
    if (!dst_rgba || !yuv_planes || !yuv_strides || !coeffs) return;
    if (!yuv_planes[0] || !yuv_planes[1] || !yuv_planes[2]) return;
    uint32_t w = width & ~63u, h = height & ~1u;
    int Y = coeffs[0], RV = coeffs[1], GU = coeffs[2], GV = coeffs[3], BU = coeffs[4], y0 = coeffs[5];
    for (uint32_t y = 0; y < h; y++) {
        const uint8_t *py = yuv_planes[0] + (size_t)y * yuv_strides[0];
        const uint8_t *pu = yuv_planes[1] + (size_t)(y >> 1) * yuv_strides[1];
        const uint8_t *pv = yuv_planes[2] + (size_t)(y >> 1) * yuv_strides[2];
        uint8_t *o = dst_rgba + (size_t)y * dst_stride;
        for (uint32_t x = 0; x < w; x++) {
            int l = ((int)py[x] - y0) * Y;
            int u = (int)pu[x >> 1] - 128, v = (int)pv[x >> 1] - 128;
            int r = (l + RV * v + 32768) >> 16;
            int g = (l - GU * u - GV * v + 32768) >> 16;
            int b = (l + BU * u + 32768) >> 16;
            o[(size_t)x * 4u + 0u] = (uint8_t)(r < 0 ? 0 : r > 255 ? 255 : r);
            o[(size_t)x * 4u + 1u] = (uint8_t)(g < 0 ? 0 : g > 255 ? 255 : g);
            o[(size_t)x * 4u + 2u] = (uint8_t)(b < 0 ? 0 : b > 255 ? 255 : b);
            o[(size_t)x * 4u + 3u] = 255u;
        }
    }
}

void dm_ssve_i420_uv_interleave(uint8_t *dst_uv, size_t dst_stride,
                                const uint8_t *u_plane, size_t u_stride,
                                const uint8_t *v_plane, size_t v_stride,
                                uint32_t pairs_per_row, uint32_t nrows) {
    if (!dst_uv || !u_plane || !v_plane || !pairs_per_row || !nrows) return;
    for (uint32_t y = 0; y < nrows; y++) {
        uint8_t *o = dst_uv + (size_t)y * dst_stride;
        const uint8_t *u = u_plane + (size_t)y * u_stride;
        const uint8_t *v = v_plane + (size_t)y * v_stride;
        for (uint32_t x = 0; x < pairs_per_row; x++) {
            o[(size_t)x * 2u + 0u] = u[x];
            o[(size_t)x * 2u + 1u] = v[x];
        }
    }
}
#endif

// Read-mostly feature/mode switches and host page size isolated onto their own 128 B line (also TSan race-free).
typedef struct { _Atomic int force, hw, on; _Atomic size_t pg; } dm_copy_cfg_t;
DM_LINE(dm_copy_cfg_t, g_cfg, { -1, -1, -1, 0 });
#define g_cfg (g_cfg_line_.g_cfg)
// Isolate the cluster-wide SME gate (<= 2 concurrent streaming threads per cluster) and each per-site stat counter onto its own 128 B Shared LL cache line
// (Apple Silicon CPU Optimization Guide 5.0 Ch. 5 & 6) so concurrent threads never false-share g_busy or adjacent sites (~50 ns cross-cluster bounce).
DM_LINE(atomic_int, g_busy);
#define g_busy (g_busy_line_.g_busy)
// Wave 61 Track 4: lock-free 1-slot 16 KiB-aligned 64 KiB staging buffer pool for dm_fast_decode_bc,
// isolated on its own 128 B Shared LL cache line to eliminate per-call posix_memalign/free & false sharing.
typedef _Atomic(void *) dm_atomic_ptr_t;
DM_LINE(dm_atomic_ptr_t, g_bc_stage_pool);
#define g_bc_stage_pool (g_bc_stage_pool_line_.g_bc_stage_pool)
typedef struct {
    _Alignas(128) _Atomic uint64_t calls;
    _Atomic uint64_t bytes, ticks, streamed;
} dm_copy_stat_t;
_Static_assert(sizeof(dm_copy_stat_t) == 128 && _Alignof(dm_copy_stat_t) == 128,
               "each dm_copy site stat occupies its own 128-byte Shared LL cache line");
DM_LINE_ARR(dm_copy_stat_t, g_st, [DMC_N]);
#define g_st (g_st_line_.g_st)

static int sme2_present(void) {   // read once
#if defined(__aarch64__)
    int cur = atomic_load_explicit(&g_cfg.hw, memory_order_relaxed);
    if (cur < 0) { int v = 0; size_t len = sizeof v; cur = sysctlbyname("hw.optional.arm.FEAT_SME2", &v, &len, NULL, 0) == 0 && v; atomic_store_explicit(&g_cfg.hw, cur, memory_order_relaxed); }
    return cur;
#else
    return 0;
#endif
}

int dm_sme2_available(void) { return sme2_present(); }

int dm_sme2_try_enter(void) {
    if (!sme2_present()) return 0;
    int cur = atomic_load_explicit(&g_busy, memory_order_relaxed);
    while (cur < 2) {
        if (atomic_compare_exchange_weak_explicit(&g_busy, &cur, cur + 1,
                                                  memory_order_acquire, memory_order_relaxed))
            return 1;
    }
    return 0;
}

void dm_sme2_leave(void) {
    atomic_fetch_sub_explicit(&g_busy, 1, memory_order_release);
}

static size_t host_page_size(void) {
    size_t pg = atomic_load_explicit(&g_cfg.pg, memory_order_relaxed);
    if (!pg) {
        int p = getpagesize();
        pg = p > 0 ? (size_t)p : 16384u;
        atomic_store_explicit(&g_cfg.pg, pg, memory_order_relaxed);
    }
    return pg;
}

int dm_copy_ssve(void) {
    int cur = atomic_load_explicit(&g_cfg.on, memory_order_relaxed);
    if (cur < 0) {
        const char *e = getenv("DM_SSVE_COPY");
        int want;
        if (e && e[0]) want = !strcmp(e, "1");
        else {
#if defined(TARGET_OS_IPHONE) && TARGET_OS_IPHONE && !(defined(TARGET_OS_MACCATALYST) && TARGET_OS_MACCATALYST)
            want = 1;
#else
            want = 0;
#endif
        }
        int hw = sme2_present();
        cur = want && hw;
        int exp = -1;
        if (atomic_compare_exchange_strong_explicit(&g_cfg.on, &exp, cur, memory_order_relaxed, memory_order_relaxed)) {
            LOG("DM_SSVE_COPY: copies of %u KB and more %s", DMC_MIN >> 10, cur ? "through the SME unit in streaming-SVE mode (on)" :
                !want ? "with memcpy (the default; =1 for streaming)" : "with memcpy: this CPU has no SME2");
        }
    }
    int f = atomic_load_explicit(&g_cfg.force, memory_order_relaxed);
    return f >= 0 ? f && sme2_present() : cur;
}
void dm_copy_big_force(int mode) { atomic_store_explicit(&g_cfg.force, mode < 0 ? -1 : !!mode, memory_order_relaxed); }

static int ssve_chunks(uint8_t *d, const uint8_t *s, size_t n) {
#if defined(__aarch64__)
    size_t head = (4096u - ((uintptr_t)d & 4095u)) & 4095u;
    if (head >= n) return 0;
    size_t tail = (n - head) & 4095u;
    size_t mid = n - head - tail;
    if (mid < 16384u) return 0;

    // Zero-store residency check via mincore() over host-page-aligned [lo, hi):
    // For <= 64 host pages (<= 1 MiB on 16 KiB pages), a single mincore() syscall checks every page (including interior holes);
    // for > 64 host pages, an O(1) 3-page probe (first, middle, last) avoids walking thousands of pages on already-resident staging buffers.
    // If any checked page is !MINCORE_INCORE, auto mode (force < 0) falls back immediately to memcpy (zero fresh-page regression),
    // while forced test/bench mode (force == 1) scans in 1024-page (16 MiB) windows and faults only the missing pages before streaming.
    size_t pg = host_page_size();
    uintptr_t lo = (uintptr_t)d & ~(pg - 1u);
    uintptr_t hi = ((uintptr_t)d + n + pg - 1u) & ~(pg - 1u);
    size_t npages = (size_t)((hi - lo) / pg);
    int forced = atomic_load_explicit(&g_cfg.force, memory_order_relaxed) == 1;
    int all_incore = 1;
    if (npages <= 64u) {
        char vec64[64];
        if (mincore((const void *)lo, hi - lo, vec64) != 0) {
            all_incore = 0;
        } else {
            for (size_t i = 0; i < npages; i++) {
                if (!(vec64[i] & MINCORE_INCORE)) {
                    all_incore = 0;
                    break;
                }
            }
        }
    } else {
        char pv = 0;
        uintptr_t last_pg = hi - pg;
        uintptr_t mid_pg = lo + (npages >> 1) * pg;
        if (mincore((const void *)lo, pg, &pv) != 0 || !(pv & MINCORE_INCORE)) all_incore = 0;
        else if (last_pg > lo && (mincore((const void *)last_pg, pg, &pv) != 0 || !(pv & MINCORE_INCORE))) all_incore = 0;
        else if (mid_pg > lo && mid_pg < last_pg && (mincore((const void *)mid_pg, pg, &pv) != 0 || !(pv & MINCORE_INCORE))) all_incore = 0;
    }
    if (!all_incore) {
        if (!forced) return 0;
        char vec[1024];
        for (uintptr_t p = lo; p < hi;) {
            size_t rem_pg = (size_t)((hi - p) / pg);
            size_t win_pg = rem_pg < sizeof(vec) ? rem_pg : sizeof(vec);
            if (mincore((const void *)p, win_pg * pg, vec) != 0) {
                for (size_t i = 0; i < win_pg; i++) {
                    uintptr_t pg_addr = p + i * pg;
                    uintptr_t touch = pg_addr < (uintptr_t)d ? (uintptr_t)d : pg_addr;
                    if (touch < (uintptr_t)d + n) {
                        size_t off = (size_t)(touch - (uintptr_t)d);
                        ((volatile uint8_t *)d)[off] = ((const volatile uint8_t *)s)[off];
                    }
                }
                p += win_pg * pg;
                continue;
            }
            for (size_t i = 0; i < win_pg; i++) {
                if (!(vec[i] & MINCORE_INCORE)) {
                    uintptr_t pg_addr = p + i * pg;
                    uintptr_t touch = pg_addr < (uintptr_t)d ? (uintptr_t)d : pg_addr;
                    if (touch < (uintptr_t)d + n) {
                        size_t off = (size_t)(touch - (uintptr_t)d);
                        ((volatile uint8_t *)d)[off] = ((const volatile uint8_t *)s)[off];
                    }
                }
            }
            p += win_pg * pg;
        }
    }

    // Peel unaligned head/tail outside the 4 KiB-aligned interior so core memcpy never shares a 4 KiB page with dm_ssve_copy.
    if (head) memcpy(d, s, head);
    uint8_t *dm = d + head;
    const uint8_t *sm = s + head;
    for (size_t o = 0; o < mid;) {
        size_t k = mid - o < DMC_CHUNK ? mid - o : DMC_CHUNK;
        dm_ssve_copy(dm + o, sm + o, k);
        o += k;
    }
    if (tail) memcpy(dm + mid, sm + mid, tail);
    return 1;
#else
    (void)d; (void)s; (void)n;
    return 0;
#endif
}

void dm_copy_big(void *dst, const void *src, size_t n, int site) {
    if (n < DMC_MIN) { memmove(dst, src, n); return; }
    uint8_t *d = dst; const uint8_t *s = src;
    if (d < s + n && s < d + n) { memmove(dst, src, n); return; }   // overlapping: memmove's semantics, never streamed
    if ((unsigned)site >= DMC_N) site = DMC_OTHER;
    uint64_t t0 = mach_absolute_time(); int streamed = 0;
    if (dm_copy_ssve() && dm_sme2_try_enter()) {
        streamed = ssve_chunks(d, s, n);
        dm_sme2_leave();
    }
    if (!streamed) memcpy(d, s, n);
    uint64_t t1 = mach_absolute_time();
    atomic_fetch_add_explicit(&g_st[site].calls, 1, memory_order_relaxed); atomic_fetch_add_explicit(&g_st[site].bytes, n, memory_order_relaxed);
    atomic_fetch_add_explicit(&g_st[site].ticks, t1 - t0, memory_order_relaxed);
    if (streamed) atomic_fetch_add_explicit(&g_st[site].streamed, n, memory_order_relaxed);
}

int dm_copy_big_text(char *out, size_t n) {
    static const char *const name[DMC_N] = {"sparse gathers", "linear texture rows", "pool tables", "unaligned vertex streams", "capture regions", "other"};
    static uint64_t last[DMC_N][4];   // the power tick's thread only
    static mach_timebase_info_data_t tb;
    if (!tb.denom) mach_timebase_info(&tb);
    double tick_to_ms = tb.denom ? (double)tb.numer / ((double)tb.denom * 1e6) : 0.0;
    size_t o = 0; int any = 0; if (n) out[0] = 0;
    for (int i = 0; i < DMC_N; i++) {
        uint64_t c = atomic_load_explicit(&g_st[i].calls, memory_order_relaxed), b = atomic_load_explicit(&g_st[i].bytes, memory_order_relaxed),
                 t = atomic_load_explicit(&g_st[i].ticks, memory_order_relaxed), sb = atomic_load_explicit(&g_st[i].streamed, memory_order_relaxed);
        if (c == last[i][0]) continue;
        if (o < n) o += (size_t)snprintf(out + o, n - o, "%s%s %llu, %.1f MB in %.2f ms (%.1f MB streamed)", any ? "; " : "", name[i], (unsigned long long)(c - last[i][0]),
                                         (b - last[i][1]) / 1048576.0, (double)(t - last[i][2]) * tick_to_ms, (sb - last[i][3]) / 1048576.0);
        last[i][0] = c; last[i][1] = b; last[i][2] = t; last[i][3] = sb; any = 1;
    }
    if (any && o < n) snprintf(out + o, n - o, "; streaming SVE %s", dm_copy_ssve() ? "on" : "off");
    return any;
}

#if defined(__aarch64__)
static int dm_dst_resident(const void *dst, size_t n) {
#if defined(__APPLE__)
    if (!dst || !n) return 0;
    size_t pg = host_page_size();
    uintptr_t lo = (uintptr_t)dst & ~(pg - 1u);
    uintptr_t end = (uintptr_t)dst + n;
    if (end < (uintptr_t)dst) return 0;
    uintptr_t hi = (end + pg - 1u) & ~(pg - 1u);
    if (hi <= lo) return 0;
    size_t npages = (size_t)((hi - lo) / pg);
    if (npages <= 64u) {
        char vec64[64];
        if (mincore((const void *)lo, hi - lo, vec64) != 0) return 0;
        for (size_t i = 0; i < npages; i++) {
            if (!(vec64[i] & MINCORE_INCORE)) return 0;
        }
        return 1;
    }
    char pv = 0;
    uintptr_t last_pg = hi - pg;
    uintptr_t mid_pg = lo + (npages >> 1) * pg;
    if (mincore((const void *)lo, pg, &pv) != 0 || !(pv & MINCORE_INCORE)) return 0;
    if (last_pg > lo && (mincore((const void *)last_pg, pg, &pv) != 0 || !(pv & MINCORE_INCORE))) return 0;
    if (mid_pg > lo && mid_pg < last_pg && (mincore((const void *)mid_pg, pg, &pv) != 0 || !(pv & MINCORE_INCORE))) return 0;
    return 1;
#else
    (void)dst; (void)n;
    return 1;
#endif
}
#endif

void dm_fast_swizzle_rb_u8(uint8_t *dst, const uint8_t *src, size_t npixels) {
    if (!dst || !src || !npixels || npixels > SIZE_MAX / 4u) return;
    size_t nbytes = npixels * 4u;
    int safe_vec = (dst == src) || (dst + nbytes <= src) || (src + nbytes <= dst);
#if defined(__aarch64__)
    if (safe_vec && npixels >= 4096u && dm_dst_resident(dst, nbytes) && dm_sme2_try_enter()) {
        dm_ssve_swizzle_rb_u8(dst, src, npixels);
        dm_sme2_leave();
        return;
    }
#endif
    if (!safe_vec && dst > src && dst < src + nbytes) {
        for (size_t i = npixels; i > 0; i--) {
            size_t k = (i - 1u) * 4u;
            uint8_t r = src[k], g = src[k + 1], b = src[k + 2], a = src[k + 3];
            dst[k] = b; dst[k + 1] = g; dst[k + 2] = r; dst[k + 3] = a;
        }
        return;
    }
    size_t k = 0;
#if defined(__aarch64__)
    if (safe_vec) {
        for (; k + 64u <= nbytes; k += 64u) {
            uint8x16x4_t px = vld4q_u8(src + k);
            uint8x16_t tmp = px.val[0];
            px.val[0] = px.val[2];
            px.val[2] = tmp;
            vst4q_u8(dst + k, px);
        }
    }
#endif
    for (; k + 4u <= nbytes; k += 4u) {
        uint8_t r = src[k], g = src[k + 1], b = src[k + 2], a = src[k + 3];
        dst[k] = b; dst[k + 1] = g; dst[k + 2] = r; dst[k + 3] = a;
    }
}

static void dm_nv12_to_rgba_rows(uint8_t *dst_rgba, size_t dst_stride, const uint8_t *y_plane, size_t y_stride,
                                 const uint8_t *uv_plane, size_t uv_stride, uint32_t width, uint32_t height,
                                 const int32_t coeffs[6]) {
    int Y = coeffs[0], RV = coeffs[1], GU = coeffs[2], GV = coeffs[3], BU = coeffs[4], y0 = coeffs[5];
#if defined(__aarch64__)
    int16x8_t v_y0 = vdupq_n_s16((int16_t)y0), v_128 = vdupq_n_s16(128);
    int32x4_t v_Y = vdupq_n_s32(Y), v_RV = vdupq_n_s32(RV), v_GU = vdupq_n_s32(GU), v_GV = vdupq_n_s32(GV);
    int32x4_t v_BU = vdupq_n_s32(BU), v_half = vdupq_n_s32(32768);
    uint8x16_t v_a = vdupq_n_u8(255);
#endif
    for (uint32_t y = 0; y < height; y++) {
        const uint8_t *py = y_plane + (size_t)y * y_stride;
        const uint8_t *puv = uv_plane + (size_t)(y >> 1) * uv_stride;
        uint8_t *o = dst_rgba + (size_t)y * dst_stride;
        uint32_t x = 0;
#if defined(__aarch64__)
        for (; x + 16u <= width; x += 16u) {
            uint8x16_t yv = vld1q_u8(py + x);
            int16x8_t y_lo = vsubq_s16(vreinterpretq_s16_u16(vmovl_u8(vget_low_u8(yv))), v_y0);
            int16x8_t y_hi = vsubq_s16(vreinterpretq_s16_u16(vmovl_u8(vget_high_u8(yv))), v_y0);
            int32x4_t l0 = vmlaq_s32(v_half, vmovl_s16(vget_low_s16(y_lo)), v_Y);
            int32x4_t l1 = vmlaq_s32(v_half, vmovl_s16(vget_high_s16(y_lo)), v_Y);
            int32x4_t l2 = vmlaq_s32(v_half, vmovl_s16(vget_low_s16(y_hi)), v_Y);
            int32x4_t l3 = vmlaq_s32(v_half, vmovl_s16(vget_high_s16(y_hi)), v_Y);
            uint8x8x2_t uv = vld2_u8(puv + x);
            int16x8_t u16 = vsubq_s16(vreinterpretq_s16_u16(vmovl_u8(uv.val[0])), v_128);
            int16x8_t v16 = vsubq_s16(vreinterpretq_s16_u16(vmovl_u8(uv.val[1])), v_128);
            int32x4_t u_lo = vmovl_s16(vget_low_s16(u16)), u_hi = vmovl_s16(vget_high_s16(u16));
            int32x4_t v_lo = vmovl_s16(vget_low_s16(v16)), v_hi = vmovl_s16(vget_high_s16(v16));
            int32x4_t cr_lo = vmulq_s32(v_lo, v_RV), cr_hi = vmulq_s32(v_hi, v_RV);
            int32x4_t cg_lo = vnegq_s32(vmlaq_s32(vmulq_s32(u_lo, v_GU), v_lo, v_GV));
            int32x4_t cg_hi = vnegq_s32(vmlaq_s32(vmulq_s32(u_hi, v_GU), v_hi, v_GV));
            int32x4_t cb_lo = vmulq_s32(u_lo, v_BU), cb_hi = vmulq_s32(u_hi, v_BU);
            uint8x16_t r8 = vcombine_u8(
                vqmovn_u16(vcombine_u16(vqmovun_s32(vshrq_n_s32(vaddq_s32(l0, vzip1q_s32(cr_lo, cr_lo)), 16)),
                                        vqmovun_s32(vshrq_n_s32(vaddq_s32(l1, vzip2q_s32(cr_lo, cr_lo)), 16)))),
                vqmovn_u16(vcombine_u16(vqmovun_s32(vshrq_n_s32(vaddq_s32(l2, vzip1q_s32(cr_hi, cr_hi)), 16)),
                                        vqmovun_s32(vshrq_n_s32(vaddq_s32(l3, vzip2q_s32(cr_hi, cr_hi)), 16)))));
            uint8x16_t g8 = vcombine_u8(
                vqmovn_u16(vcombine_u16(vqmovun_s32(vshrq_n_s32(vaddq_s32(l0, vzip1q_s32(cg_lo, cg_lo)), 16)),
                                        vqmovun_s32(vshrq_n_s32(vaddq_s32(l1, vzip2q_s32(cg_lo, cg_lo)), 16)))),
                vqmovn_u16(vcombine_u16(vqmovun_s32(vshrq_n_s32(vaddq_s32(l2, vzip1q_s32(cg_hi, cg_hi)), 16)),
                                        vqmovun_s32(vshrq_n_s32(vaddq_s32(l3, vzip2q_s32(cg_hi, cg_hi)), 16)))));
            uint8x16_t b8 = vcombine_u8(
                vqmovn_u16(vcombine_u16(vqmovun_s32(vshrq_n_s32(vaddq_s32(l0, vzip1q_s32(cb_lo, cb_lo)), 16)),
                                        vqmovun_s32(vshrq_n_s32(vaddq_s32(l1, vzip2q_s32(cb_lo, cb_lo)), 16)))),
                vqmovn_u16(vcombine_u16(vqmovun_s32(vshrq_n_s32(vaddq_s32(l2, vzip1q_s32(cb_hi, cb_hi)), 16)),
                                        vqmovun_s32(vshrq_n_s32(vaddq_s32(l3, vzip2q_s32(cb_hi, cb_hi)), 16)))));
            uint8x16x4_t out = { { r8, g8, b8, v_a } };
            vst4q_u8(o + (size_t)x * 4u, out);
        }
#endif
        for (; x < width; x++) {
            int l = ((int)py[x] - y0) * Y;
            int u = (int)puv[x & ~1u] - 128, v = (int)puv[(x & ~1u) + 1u] - 128;
            int r = (l + RV * v + 32768) >> 16;
            int g = (l - GU * u - GV * v + 32768) >> 16;
            int b = (l + BU * u + 32768) >> 16;
            o[(size_t)x * 4u] = (uint8_t)(r < 0 ? 0 : r > 255 ? 255 : r);
            o[(size_t)x * 4u + 1u] = (uint8_t)(g < 0 ? 0 : g > 255 ? 255 : g);
            o[(size_t)x * 4u + 2u] = (uint8_t)(b < 0 ? 0 : b > 255 ? 255 : b);
            o[(size_t)x * 4u + 3u] = 255;
        }
    }
}

int dm_fast_nv12_to_rgba_try(uint8_t *dst_rgba, size_t dst_stride, const uint8_t *y_plane, size_t y_stride,
                             const uint8_t *uv_plane, size_t uv_stride, uint32_t width, uint32_t height,
                             const int32_t coeffs[6]) {
#if defined(__aarch64__)
    if (!dst_rgba || !y_plane || !uv_plane || !coeffs || width < 64u || height < 2u) return 0;
    if ((uint64_t)width * (uint64_t)height < 4096ull) return 0;
    if (dst_stride < (size_t)width * 4u || y_stride < (size_t)width || uv_stride < (size_t)((width + 1u) & ~1u)) return 0;
    if (!dm_dst_resident(dst_rgba, (size_t)height * dst_stride)) return 0;
    if (!dm_sme2_try_enter()) return 0;
    uint32_t w64 = width & ~63u, h2 = height & ~1u;
    dm_ssve_nv12_to_rgba(dst_rgba, dst_stride, y_plane, y_stride, uv_plane, uv_stride, w64, h2, coeffs);
    dm_sme2_leave();
    if (w64 < width) {
        dm_nv12_to_rgba_rows(dst_rgba + (size_t)w64 * 4u, dst_stride, y_plane + w64, y_stride,
                             uv_plane + w64, uv_stride, width - w64, h2, coeffs);
    }
    if (h2 < height) {
        dm_nv12_to_rgba_rows(dst_rgba + (size_t)h2 * dst_stride, dst_stride, y_plane + (size_t)h2 * y_stride, y_stride,
                             uv_plane + (size_t)(h2 >> 1) * uv_stride, uv_stride, width, height - h2, coeffs);
    }
    return 1;
#else
    (void)dst_rgba; (void)dst_stride; (void)y_plane; (void)y_stride;
    (void)uv_plane; (void)uv_stride; (void)width; (void)height; (void)coeffs;
    return 0;
#endif
}

void dm_fast_nv12_to_rgba(uint8_t *dst_rgba, size_t dst_stride, const uint8_t *y_plane, size_t y_stride,
                          const uint8_t *uv_plane, size_t uv_stride, uint32_t width, uint32_t height,
                          const int32_t coeffs[6]) {
    if (!dst_rgba || !y_plane || !uv_plane || !width || !height) return;
    static const int32_t k_bt601_studio[6] = { 76309, 104597, 25674, 53278, 132201, 16 };
    const int32_t *c = coeffs ? coeffs : k_bt601_studio;
    if (dm_fast_nv12_to_rgba_try(dst_rgba, dst_stride, y_plane, y_stride, uv_plane, uv_stride, width, height, c))
        return;
    dm_nv12_to_rgba_rows(dst_rgba, dst_stride, y_plane, y_stride, uv_plane, uv_stride, width, height, c);
}

// --- Wave 60 Track 4: FEAT_SME2 SSVE + wide-NEON BC1/BC2/BC3 decode & TexAneNet RGBA8 <-> NCHW FP16 ---

static inline uint8_t dm_bc_div3(uint32_t x) { return (uint8_t)((x * 21846u) >> 16u); }
static inline uint8_t dm_bc_div5(uint32_t x) { return (uint8_t)((x * 13108u) >> 16u); }
static inline uint8_t dm_bc_div7(uint32_t x) { return (uint8_t)((x * 9363u) >> 16u); }

static inline void dm_bc_rgb565(uint16_t c, uint8_t rgb[3]) {
    uint32_t r = (c >> 11) & 31u;
    uint32_t g = (c >> 5) & 63u;
    uint32_t b = c & 31u;
    rgb[0] = (uint8_t)((r << 3) | (r >> 2));
    rgb[1] = (uint8_t)((g << 2) | (g >> 4));
    rgb[2] = (uint8_t)((b << 3) | (b >> 2));
}

#if defined(__aarch64__)
static void dm_pretouch_ro(const void *ptr, size_t nbytes) {
    if (!ptr || !nbytes) return;
    size_t pg = host_page_size();
    const volatile uint8_t *p = (const volatile uint8_t *)ptr;
    uint8_t sink = 0;
    for (size_t off = 0; off < nbytes; off += pg) sink ^= p[off];
    sink ^= p[nbytes - 1u];
    (void)sink;
}

static void dm_pretouch_rw(void *ptr, size_t nbytes) {
    if (!ptr || !nbytes) return;
    size_t pg = host_page_size();
    volatile uint8_t *p = (volatile uint8_t *)ptr;
    for (size_t off = 0; off < nbytes; off += pg) {
        uint8_t v = p[off];
        p[off] = v;
    }
    uint8_t last = p[nbytes - 1u];
    p[nbytes - 1u] = last;
}
#endif

static void dm_neon_decode_bc(uint8_t *dst_rgba, size_t dst_stride, const uint8_t *src_bc,
                              uint32_t w, uint32_t h, int bc_type) {
    const uint32_t bw = (w + 3u) >> 2;
    const uint32_t bh = (h + 3u) >> 2;
    const size_t bpb = (bc_type == 1) ? 8u : 16u;
#if defined(__aarch64__)
    static const uint32_t k_pal_idx[4] = { 0x03020100u, 0x07060504u, 0x0B0A0908u, 0x0F0E0D0Cu };
    const uint8x16_t v_amask = vreinterpretq_u8_u32(vdupq_n_u32(0xFF000000u));
    const uint8x8_t v_n0f = vdup_n_u8(0x0Fu);
    const uint8x8_t v_17 = vdup_n_u8(17u);
#endif
    for (uint32_t by = 0; by < bh; by++) {
        const uint32_t y0 = by * 4u;
        const uint32_t rem_y = (h - y0 < 4u) ? (h - y0) : 4u;
        for (uint32_t bx = 0; bx < bw; bx++) {
            const uint32_t x0 = bx * 4u;
            const uint32_t rem_x = (w - x0 < 4u) ? (w - x0) : 4u;
            const uint8_t *blk = src_bc + ((size_t)by * bw + bx) * bpb;
            const uint8_t *cblk = (bc_type == 1) ? blk : (blk + 8);

            uint8_t alpha[16];
            if (bc_type == 2) {
#if defined(__aarch64__)
                uint8x8_t ab = vld1_u8(blk);
                uint8x8_t lo = vmul_u8(vand_u8(ab, v_n0f), v_17);
                uint8x8_t hi = vmul_u8(vshr_n_u8(ab, 4), v_17);
                uint8x8x2_t zp = vzip_u8(lo, hi);
                vst1_u8(alpha, zp.val[0]);
                vst1_u8(alpha + 8, zp.val[1]);
#else
                for (int i = 0; i < 8; i++) {
                    alpha[i * 2 + 0] = (uint8_t)((blk[i] & 0x0Fu) * 17u);
                    alpha[i * 2 + 1] = (uint8_t)((blk[i] >> 4) * 17u);
                }
#endif
            } else if (bc_type == 3) {
                uint8_t a0 = blk[0], a1 = blk[1];
                uint8_t ap[16];
                memset(ap, 0, sizeof(ap));
                ap[0] = a0; ap[1] = a1;
                if (a0 > a1) {
                    ap[2] = dm_bc_div7(6u * a0 + 1u * a1 + 3u);
                    ap[3] = dm_bc_div7(5u * a0 + 2u * a1 + 3u);
                    ap[4] = dm_bc_div7(4u * a0 + 3u * a1 + 3u);
                    ap[5] = dm_bc_div7(3u * a0 + 4u * a1 + 3u);
                    ap[6] = dm_bc_div7(2u * a0 + 5u * a1 + 3u);
                    ap[7] = dm_bc_div7(1u * a0 + 6u * a1 + 3u);
                } else {
                    ap[2] = dm_bc_div5(4u * a0 + 1u * a1 + 2u);
                    ap[3] = dm_bc_div5(3u * a0 + 2u * a1 + 2u);
                    ap[4] = dm_bc_div5(2u * a0 + 3u * a1 + 2u);
                    ap[5] = dm_bc_div5(1u * a0 + 4u * a1 + 2u);
                    ap[6] = 0u; ap[7] = 255u;
                }
                uint64_t abits = 0;
                for (int i = 0; i < 6; i++) abits |= ((uint64_t)blk[2 + i]) << (i * 8);
#if defined(__aarch64__)
                uint8_t aidx[16];
                for (int i = 0; i < 16; i++) aidx[i] = (uint8_t)((abits >> (i * 3)) & 7u);
                uint8x16_t vap = vld1q_u8(ap);
                uint8x16_t va = vqtbl1q_u8(vap, vld1q_u8(aidx));
                vst1q_u8(alpha, va);
#else
                for (int i = 0; i < 16; i++) alpha[i] = ap[(abits >> (i * 3)) & 7u];
#endif
            }

            uint16_t c0 = (uint16_t)cblk[0] | ((uint16_t)cblk[1] << 8);
            uint16_t c1 = (uint16_t)cblk[2] | ((uint16_t)cblk[3] << 8);
            uint8_t pal[4][4];
            dm_bc_rgb565(c0, pal[0]); pal[0][3] = 255;
            dm_bc_rgb565(c1, pal[1]); pal[1][3] = 255;
            if (bc_type != 1 || c0 > c1) {
                for (int ch = 0; ch < 3; ch++) {
                    pal[2][ch] = dm_bc_div3(2u * pal[0][ch] + pal[1][ch] + 1u);
                    pal[3][ch] = dm_bc_div3(pal[0][ch] + 2u * pal[1][ch] + 1u);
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
#if defined(__aarch64__)
            if (rem_x == 4u && rem_y == 4u) {
                uint8x16_t vpal = vld1q_u8(&pal[0][0]);
                for (uint32_t ty = 0; ty < 4u; ty++) {
                    uint32_t rb = (bits >> (ty * 8u)) & 0xFFu;
                    uint32_t idx4[4] = {
                        k_pal_idx[(rb >> 0) & 3u],
                        k_pal_idx[(rb >> 2) & 3u],
                        k_pal_idx[(rb >> 4) & 3u],
                        k_pal_idx[(rb >> 6) & 3u]
                    };
                    uint8x16_t row_px = vqtbl1q_u8(vpal, vreinterpretq_u8_u32(vld1q_u32(idx4)));
                    if (bc_type != 1) {
                        uint32_t a4[4] = {
                            (uint32_t)alpha[ty * 4u + 0u] << 24,
                            (uint32_t)alpha[ty * 4u + 1u] << 24,
                            (uint32_t)alpha[ty * 4u + 2u] << 24,
                            (uint32_t)alpha[ty * 4u + 3u] << 24
                        };
                        row_px = vbslq_u8(v_amask, vreinterpretq_u8_u32(vld1q_u32(a4)), row_px);
                    }
                    vst1q_u8(dst_rgba + (size_t)(y0 + ty) * dst_stride + (size_t)x0 * 4u, row_px);
                }
                continue;
            }
#endif
            for (uint32_t ty = 0; ty < rem_y; ty++) {
                uint8_t *row = dst_rgba + (size_t)(y0 + ty) * dst_stride + (size_t)x0 * 4u;
                for (uint32_t tx = 0; tx < rem_x; tx++) {
                    uint32_t idx = ty * 4u + tx;
                    uint32_t sel = (bits >> (idx * 2u)) & 3u;
                    row[tx * 4u + 0u] = pal[sel][0];
                    row[tx * 4u + 1u] = pal[sel][1];
                    row[tx * 4u + 2u] = pal[sel][2];
                    row[tx * 4u + 3u] = (bc_type == 1) ? pal[sel][3] : alpha[idx];
                }
            }
        }
    }
}

void dm_fast_decode_bc(uint8_t *dst_rgba, size_t dst_stride, const uint8_t *src_bc,
                       uint32_t w, uint32_t h, int bc_type) {
    if (!dst_rgba || !src_bc || !w || !h || bc_type < 1 || bc_type > 3) return;
    if (dst_stride < (size_t)w * 4u) return;
#if defined(__aarch64__)
    const uint32_t bw = (w + 3u) >> 2;
    const uint32_t bh = (h + 3u) >> 2;
    const size_t nblocks = (size_t)bw * (size_t)bh;
    const size_t bpb = (bc_type == 1) ? 8u : 16u;
    if (nblocks >= 64u && dm_sme2_available()) {
        enum { BATCH_BLOCKS = 1024, STAGE_BYTES = BATCH_BLOCKS * 64 }; // 64 KiB (4 x 16 KiB pages), 16 KiB-aligned off-stack for 4 KiB core<->SME isolation
        void *raw = atomic_exchange_explicit(&g_bc_stage_pool, NULL, memory_order_acq_rel);
        int from_pool = (raw != NULL);
        if (!raw) {
            if (posix_memalign(&raw, 16384u, STAGE_BYTES) != 0) raw = NULL;
        }
        if (raw) {
            uint8_t *blk_buf = (uint8_t *)raw;
            if (!from_pool) dm_pretouch_rw(blk_buf, STAGE_BYTES);
            dm_pretouch_ro(src_bc, nblocks * bpb);
            if (dm_sme2_try_enter()) {
                size_t blk_idx = 0;
                uint32_t bx = 0, by = 0;
                while (blk_idx < nblocks) {
                    size_t batch = nblocks - blk_idx;
                    if (batch > BATCH_BLOCKS) batch = BATCH_BLOCKS;
                    const uint8_t *src_batch = src_bc + blk_idx * bpb;
                    dm_ssve_decode_bc_blocks(blk_buf, src_batch, batch, bc_type);
                    for (size_t i = 0; i < batch; i++) {
                        uint32_t y0 = by * 4u;
                        uint32_t x0 = bx * 4u;
                        const uint8_t *bsrc = blk_buf + i * 64u;
                        uint8_t *bdst = dst_rgba + (size_t)y0 * dst_stride + (size_t)x0 * 4u;
                        if (x0 + 4u <= w && y0 + 4u <= h) {
                            vst1q_u8(bdst + 0u * dst_stride, vld1q_u8(bsrc + 0u));
                            vst1q_u8(bdst + 1u * dst_stride, vld1q_u8(bsrc + 16u));
                            vst1q_u8(bdst + 2u * dst_stride, vld1q_u8(bsrc + 32u));
                            vst1q_u8(bdst + 3u * dst_stride, vld1q_u8(bsrc + 48u));
                        } else {
                            uint32_t rem_y = (h - y0 < 4u) ? (h - y0) : 4u;
                            uint32_t rem_x = (w - x0 < 4u) ? (w - x0) : 4u;
                            for (uint32_t ty = 0; ty < rem_y; ty++) {
                                memcpy(bdst + (size_t)ty * dst_stride, bsrc + (size_t)ty * 16u, (size_t)rem_x * 4u);
                            }
                        }
                        if (++bx == bw) { bx = 0; by++; }
                    }
                    blk_idx += batch;
                }
                dm_sme2_leave();
                void *expected = NULL;
                if (!atomic_compare_exchange_strong_explicit(&g_bc_stage_pool, &expected, raw,
                                                             memory_order_release, memory_order_relaxed)) {
                    free(raw);
                }
                return;
            }
            void *expected = NULL;
            if (!atomic_compare_exchange_strong_explicit(&g_bc_stage_pool, &expected, raw,
                                                         memory_order_release, memory_order_relaxed)) {
                free(raw);
            }
        }
    }
#endif
    dm_neon_decode_bc(dst_rgba, dst_stride, src_bc, w, h, bc_type);
}

int dm_fast_decode_bc_try(uint8_t *dst_rgba, size_t dst_stride, const uint8_t *src_bc,
                          uint32_t w, uint32_t h, int bc_type) {
    if (!dst_rgba || !src_bc || !w || !h || bc_type < 1 || bc_type > 3 || dst_stride < (size_t)w * 4u) return 0;
    dm_fast_decode_bc(dst_rgba, dst_stride, src_bc, w, h, bc_type);
    return 1;
}

// --- Wave 62 Track 4: FEAT_SME2 SSVE + wide-NEON BC4 (UNORM/SNORM) & BC5 (UNORM/SNORM) decode ---

static inline void dm_bc45_build_pal(const uint8_t *ch, int is_snorm, uint8_t pal[8]) {
    uint32_t u0 = is_snorm ? (uint32_t)(ch[0] ^ 0x80u) : (uint32_t)ch[0];
    uint32_t u1 = is_snorm ? (uint32_t)(ch[1] ^ 0x80u) : (uint32_t)ch[1];
    if (is_snorm) {
        if (u0 == 0u) u0 = 1u;
        if (u1 == 0u) u1 = 1u;
    }
    pal[0] = (uint8_t)u0;
    pal[1] = (uint8_t)u1;
    if (u0 > u1) {
        pal[2] = dm_bc_div7(6u * u0 + 1u * u1 + 3u);
        pal[3] = dm_bc_div7(5u * u0 + 2u * u1 + 3u);
        pal[4] = dm_bc_div7(4u * u0 + 3u * u1 + 3u);
        pal[5] = dm_bc_div7(3u * u0 + 4u * u1 + 3u);
        pal[6] = dm_bc_div7(2u * u0 + 5u * u1 + 3u);
        pal[7] = dm_bc_div7(1u * u0 + 6u * u1 + 3u);
    } else {
        pal[2] = dm_bc_div5(4u * u0 + 1u * u1 + 2u);
        pal[3] = dm_bc_div5(3u * u0 + 2u * u1 + 2u);
        pal[4] = dm_bc_div5(2u * u0 + 3u * u1 + 2u);
        pal[5] = dm_bc_div5(1u * u0 + 4u * u1 + 2u);
        pal[6] = is_snorm ? 1u : 0u;
        pal[7] = 255u;
    }
    if (is_snorm) {
        for (int i = 0; i < 8; i++) pal[i] = (uint8_t)((pal[i] - 1u) + (pal[i] >> 7));
    }
}

static void dm_neon_decode_bc45(uint8_t *dst_rgba, size_t dst_stride, const uint8_t *src_bc,
                                uint32_t w, uint32_t h, int bc_type) {
    const uint32_t bw = (w + 3u) >> 2;
    const uint32_t bh = (h + 3u) >> 2;
    const int is_snorm = (bc_type & 1) != 0;
    const int is_bc5 = (bc_type >= DM_BC5_UNORM);
    const size_t bpb = is_bc5 ? 16u : 8u;
#if defined(__aarch64__)
    const uint8x8_t v_zero = vdup_n_u8(0u);
    const uint8x8_t v_255 = vdup_n_u8(255u);
#endif
    for (uint32_t by = 0; by < bh; by++) {
        const uint32_t y0 = by * 4u;
        const uint32_t rem_y = (h - y0 < 4u) ? (h - y0) : 4u;
        for (uint32_t bx = 0; bx < bw; bx++) {
            const uint32_t x0 = bx * 4u;
            const uint32_t rem_x = (w - x0 < 4u) ? (w - x0) : 4u;
            const uint8_t *blk = src_bc + ((size_t)by * bw + bx) * bpb;
            uint8_t rpal[8];
            dm_bc45_build_pal(blk, is_snorm, rpal);
            uint32_t rlo24 = (uint32_t)blk[2] | ((uint32_t)blk[3] << 8) | ((uint32_t)blk[4] << 16);
            uint32_t rhi24 = (uint32_t)blk[5] | ((uint32_t)blk[6] << 8) | ((uint32_t)blk[7] << 16);
#if defined(__aarch64__)
            uint8_t ridx[16];
            for (int i = 0; i < 8; i++) {
                ridx[i] = (uint8_t)((rlo24 >> (i * 3)) & 7u);
                ridx[8 + i] = (uint8_t)((rhi24 >> (i * 3)) & 7u);
            }
            uint8x8_t vrpal = vld1_u8(rpal);
            uint8x8_t r_lo = vtbl1_u8(vrpal, vld1_u8(ridx));
            uint8x8_t r_hi = vtbl1_u8(vrpal, vld1_u8(ridx + 8));
            uint8x8_t g_lo = v_zero, g_hi = v_zero;
            if (is_bc5) {
                const uint8_t *gblk = blk + 8;
                uint8_t gpal[8], gidx[16];
                dm_bc45_build_pal(gblk, is_snorm, gpal);
                uint32_t glo24 = (uint32_t)gblk[2] | ((uint32_t)gblk[3] << 8) | ((uint32_t)gblk[4] << 16);
                uint32_t ghi24 = (uint32_t)gblk[5] | ((uint32_t)gblk[6] << 8) | ((uint32_t)gblk[7] << 16);
                for (int i = 0; i < 8; i++) {
                    gidx[i] = (uint8_t)((glo24 >> (i * 3)) & 7u);
                    gidx[8 + i] = (uint8_t)((ghi24 >> (i * 3)) & 7u);
                }
                uint8x8_t vgpal = vld1_u8(gpal);
                g_lo = vtbl1_u8(vgpal, vld1_u8(gidx));
                g_hi = vtbl1_u8(vgpal, vld1_u8(gidx + 8));
            }
            uint8_t tmp[64];
            uint8x8x4_t p01 = { { r_lo, g_lo, v_zero, v_255 } };
            uint8x8x4_t p23 = { { r_hi, g_hi, v_zero, v_255 } };
            vst4_u8(tmp, p01);
            vst4_u8(tmp + 32, p23);
            uint8_t *bdst = dst_rgba + (size_t)y0 * dst_stride + (size_t)x0 * 4u;
            if (rem_x == 4u && rem_y == 4u) {
                vst1q_u8(bdst + 0u * dst_stride, vld1q_u8(tmp + 0u));
                vst1q_u8(bdst + 1u * dst_stride, vld1q_u8(tmp + 16u));
                vst1q_u8(bdst + 2u * dst_stride, vld1q_u8(tmp + 32u));
                vst1q_u8(bdst + 3u * dst_stride, vld1q_u8(tmp + 48u));
            } else {
                for (uint32_t ty = 0; ty < rem_y; ty++) {
                    memcpy(bdst + (size_t)ty * dst_stride, tmp + (size_t)ty * 16u, (size_t)rem_x * 4u);
                }
            }
#else
            uint8_t r16[16], g16[16];
            for (int i = 0; i < 8; i++) {
                r16[i] = rpal[(rlo24 >> (i * 3)) & 7u];
                r16[8 + i] = rpal[(rhi24 >> (i * 3)) & 7u];
            }
            if (is_bc5) {
                const uint8_t *gblk = blk + 8;
                uint8_t gpal[8];
                dm_bc45_build_pal(gblk, is_snorm, gpal);
                uint32_t glo24 = (uint32_t)gblk[2] | ((uint32_t)gblk[3] << 8) | ((uint32_t)gblk[4] << 16);
                uint32_t ghi24 = (uint32_t)gblk[5] | ((uint32_t)gblk[6] << 8) | ((uint32_t)gblk[7] << 16);
                for (int i = 0; i < 8; i++) {
                    g16[i] = gpal[(glo24 >> (i * 3)) & 7u];
                    g16[8 + i] = gpal[(ghi24 >> (i * 3)) & 7u];
                }
            } else {
                memset(g16, 0, sizeof(g16));
            }
            for (uint32_t ty = 0; ty < rem_y; ty++) {
                uint8_t *row = dst_rgba + (size_t)(y0 + ty) * dst_stride + (size_t)x0 * 4u;
                for (uint32_t tx = 0; tx < rem_x; tx++) {
                    uint32_t idx = ty * 4u + tx;
                    row[tx * 4u + 0u] = r16[idx];
                    row[tx * 4u + 1u] = g16[idx];
                    row[tx * 4u + 2u] = 0u;
                    row[tx * 4u + 3u] = 255u;
                }
            }
#endif
        }
    }
}

void dm_fast_decode_bc45(uint8_t *dst_rgba, size_t dst_stride, const uint8_t *src_bc,
                         uint32_t w, uint32_t h, int bc_type) {
    if (!dst_rgba || !src_bc || !w || !h || bc_type < DM_BC4_UNORM || bc_type > DM_BC5_SNORM) return;
    if (dst_stride < (size_t)w * 4u) return;
#if defined(__aarch64__)
    const uint32_t bw = (w + 3u) >> 2;
    const uint32_t bh = (h + 3u) >> 2;
    const size_t nblocks = (size_t)bw * (size_t)bh;
    const size_t bpb = (bc_type >= DM_BC5_UNORM) ? 16u : 8u;
    if (nblocks >= 64u && dm_sme2_available()) {
        enum { BATCH_BLOCKS = 1024, STAGE_BYTES = BATCH_BLOCKS * 64 };
        void *raw = atomic_exchange_explicit(&g_bc_stage_pool, NULL, memory_order_acq_rel);
        int from_pool = (raw != NULL);
        if (!raw) {
            if (posix_memalign(&raw, 16384u, STAGE_BYTES) != 0) raw = NULL;
        }
        if (raw) {
            uint8_t *blk_buf = (uint8_t *)raw;
            if (!from_pool) dm_pretouch_rw(blk_buf, STAGE_BYTES);
            dm_pretouch_ro(src_bc, nblocks * bpb);
            if (dm_sme2_try_enter()) {
                size_t blk_idx = 0;
                uint32_t bx = 0, by = 0;
                while (blk_idx < nblocks) {
                    size_t batch = nblocks - blk_idx;
                    if (batch > BATCH_BLOCKS) batch = BATCH_BLOCKS;
                    const uint8_t *src_batch = src_bc + blk_idx * bpb;
                    dm_ssve_decode_bc45_blocks(blk_buf, src_batch, batch, bc_type);
                    for (size_t i = 0; i < batch; i++) {
                        uint32_t y0 = by * 4u;
                        uint32_t x0 = bx * 4u;
                        const uint8_t *bsrc = blk_buf + i * 64u;
                        uint8_t *bdst = dst_rgba + (size_t)y0 * dst_stride + (size_t)x0 * 4u;
                        if (x0 + 4u <= w && y0 + 4u <= h) {
                            vst1q_u8(bdst + 0u * dst_stride, vld1q_u8(bsrc + 0u));
                            vst1q_u8(bdst + 1u * dst_stride, vld1q_u8(bsrc + 16u));
                            vst1q_u8(bdst + 2u * dst_stride, vld1q_u8(bsrc + 32u));
                            vst1q_u8(bdst + 3u * dst_stride, vld1q_u8(bsrc + 48u));
                        } else {
                            uint32_t rem_y = (h - y0 < 4u) ? (h - y0) : 4u;
                            uint32_t rem_x = (w - x0 < 4u) ? (w - x0) : 4u;
                            for (uint32_t ty = 0; ty < rem_y; ty++) {
                                memcpy(bdst + (size_t)ty * dst_stride, bsrc + (size_t)ty * 16u, (size_t)rem_x * 4u);
                            }
                        }
                        if (++bx == bw) { bx = 0; by++; }
                    }
                    blk_idx += batch;
                }
                dm_sme2_leave();
                void *expected = NULL;
                if (!atomic_compare_exchange_strong_explicit(&g_bc_stage_pool, &expected, raw,
                                                             memory_order_release, memory_order_relaxed)) {
                    free(raw);
                }
                return;
            }
            void *expected = NULL;
            if (!atomic_compare_exchange_strong_explicit(&g_bc_stage_pool, &expected, raw,
                                                         memory_order_release, memory_order_relaxed)) {
                free(raw);
            }
        }
    }
#endif
    dm_neon_decode_bc45(dst_rgba, dst_stride, src_bc, w, h, bc_type);
}

int dm_fast_decode_bc45_try(uint8_t *dst_rgba, size_t dst_stride, const uint8_t *src_bc,
                            uint32_t w, uint32_t h, int bc_type) {
    if (!dst_rgba || !src_bc || !w || !h || bc_type < DM_BC4_UNORM || bc_type > DM_BC5_SNORM ||
        dst_stride < (size_t)w * 4u) return 0;
    dm_fast_decode_bc45(dst_rgba, dst_stride, src_bc, w, h, bc_type);
    return 1;
}

int dm_fast_rgba8_to_nchw_f16_try(uint16_t *dst_r, uint16_t *dst_g, uint16_t *dst_b,
                                  const uint8_t *src_rgba, size_t npixels) {
#if defined(__aarch64__)
    if (!dst_r || !dst_g || !dst_b || !src_rgba || npixels < 64u || npixels > SIZE_MAX / 4u) return 0;
    if (!dm_sme2_try_enter()) return 0;
    size_t f16_bytes = npixels * 2u;
    dm_pretouch_ro(src_rgba, npixels * 4u);
    dm_pretouch_rw(dst_r, f16_bytes);
    dm_pretouch_rw(dst_g, f16_bytes);
    dm_pretouch_rw(dst_b, f16_bytes);
    dm_ssve_rgba8_to_nchw_f16(dst_r, dst_g, dst_b, src_rgba, npixels);
    dm_sme2_leave();
    return 1;
#else
    (void)dst_r; (void)dst_g; (void)dst_b; (void)src_rgba; (void)npixels;
    return 0;
#endif
}

int dm_fast_nchw_f16_delta_to_rgba8_try(uint8_t *dst_rgba, const uint8_t *base_rgba,
                                        const uint16_t *delta_r, const uint16_t *delta_g, const uint16_t *delta_b,
                                        size_t npixels, uint32_t dz_max_f16_packed) {
#if defined(__aarch64__)
    if (!dst_rgba || !base_rgba || !delta_r || !delta_g || !delta_b || npixels < 64u || npixels > SIZE_MAX / 4u) return 0;
    size_t rgba_bytes = npixels * 4u;
    int safe_vec = (dst_rgba == base_rgba) || (dst_rgba + rgba_bytes <= base_rgba) || (base_rgba + rgba_bytes <= dst_rgba);
    if (!safe_vec) return 0;
    if (!dm_sme2_try_enter()) return 0;
    size_t f16_bytes = npixels * 2u;
    dm_pretouch_ro(base_rgba, rgba_bytes);
    dm_pretouch_ro(delta_r, f16_bytes);
    dm_pretouch_ro(delta_g, f16_bytes);
    dm_pretouch_ro(delta_b, f16_bytes);
    dm_pretouch_rw(dst_rgba, rgba_bytes);
    dm_ssve_nchw_f16_delta_to_rgba8(dst_rgba, base_rgba, delta_r, delta_g, delta_b, npixels, dz_max_f16_packed);
    dm_sme2_leave();
    return 1;
#else
    (void)dst_rgba; (void)base_rgba; (void)delta_r; (void)delta_g; (void)delta_b;
    (void)npixels; (void)dz_max_f16_packed;
    return 0;
#endif
}

// --- Wave 61 Track 4: 2D Tile-Batched 4-Channel TexAneNet Pack & Delta-Restore (SME2 + wide-NEON fallback) ---

#if defined(__aarch64__)
#if defined(__ARM_FEATURE_FP16_VECTOR_ARITHMETIC)
static inline void dm_neon_store_u8x16_to_f16(uint8x16_t v, float16x8_t vinv255, uint16_t *dst) {
    float16_t *fd = (float16_t *)(void *)dst;
    float16x8_t h0 = vmulq_f16(vcvtq_f16_u16(vmovl_u8(vget_low_u8(v))), vinv255);
    float16x8_t h1 = vmulq_f16(vcvtq_f16_u16(vmovl_u8(vget_high_u8(v))), vinv255);
    vst1q_f16(fd, h0);
    vst1q_f16(fd + 8, h1);
}

static inline uint8x16_t dm_neon_apply_delta_u8x16_f16(uint8x16_t base_u8, const uint16_t *delta_u16,
                                                       float16x8_t v255, float16x8_t vzero,
                                                       float16x8_t vdz, float16x8_t vmaxf16) {
    const float16_t *fs = (const float16_t *)(const void *)delta_u16;
    float16x8_t d0 = vld1q_f16(fs);
    float16x8_t d1 = vld1q_f16(fs + 8);
    float16x8_t ad0 = vabsq_f16(d0);
    uint16x8_t ok0 = vandq_u16(vcgeq_f16(ad0, vdz), vcleq_f16(ad0, vmaxf16));
    d0 = vreinterpretq_f16_u16(vandq_u16(ok0, vreinterpretq_u16_f16(d0)));
    float16x8_t ad1 = vabsq_f16(d1);
    uint16x8_t ok1 = vandq_u16(vcgeq_f16(ad1, vdz), vcleq_f16(ad1, vmaxf16));
    d1 = vreinterpretq_f16_u16(vandq_u16(ok1, vreinterpretq_u16_f16(d1)));
    float16x8_t b0 = vcvtq_f16_u16(vmovl_u8(vget_low_u8(base_u8)));
    float16x8_t b1 = vcvtq_f16_u16(vmovl_u8(vget_high_u8(base_u8)));
    float16x8_t f0 = vminnmq_f16(vmaxnmq_f16(vfmaq_f16(b0, d0, v255), vzero), v255);
    float16x8_t f1 = vminnmq_f16(vmaxnmq_f16(vfmaq_f16(b1, d1, v255), vzero), v255);
    return vcombine_u8(vqmovn_u16(vcvtnq_u16_f16(f0)), vqmovn_u16(vcvtnq_u16_f16(f1)));
}
#else
static inline void dm_neon_store_u8x16_to_f16(uint8x16_t v, float32x4_t vinv255, uint16_t *dst) {
    uint16x8_t lo16 = vmovl_u8(vget_low_u8(v));
    uint16x8_t hi16 = vmovl_u8(vget_high_u8(v));
    float16x4_t h0 = vcvt_f16_f32(vmulq_f32(vcvtq_f32_u32(vmovl_u16(vget_low_u16(lo16))), vinv255));
    float16x4_t h1 = vcvt_f16_f32(vmulq_f32(vcvtq_f32_u32(vmovl_u16(vget_high_u16(lo16))), vinv255));
    float16x4_t h2 = vcvt_f16_f32(vmulq_f32(vcvtq_f32_u32(vmovl_u16(vget_low_u16(hi16))), vinv255));
    float16x4_t h3 = vcvt_f16_f32(vmulq_f32(vcvtq_f32_u32(vmovl_u16(vget_high_u16(hi16))), vinv255));
    float16_t *fd = (float16_t *)(void *)dst;
    vst1q_f16(fd, vcombine_f16(h0, h1));
    vst1q_f16(fd + 8, vcombine_f16(h2, h3));
}

static inline float32x4_t dm_neon_clean_delta_f32x4(float32x4_t d, float32x4_t vdz, float32x4_t vmaxf16) {
    float32x4_t ad = vabsq_f32(d);
    uint32x4_t ok = vandq_u32(vcgeq_f32(ad, vdz), vcleq_f32(ad, vmaxf16));
    return vreinterpretq_f32_u32(vandq_u32(ok, vreinterpretq_u32_f32(d)));
}

static inline uint8x16_t dm_neon_apply_delta_u8x16_f32(uint8x16_t base_u8, const uint16_t *delta_u16,
                                                       float32x4_t v255, float32x4_t vzero,
                                                       float32x4_t vdz, float32x4_t vmaxf16) {
    const float16_t *fs = (const float16_t *)(const void *)delta_u16;
    float16x8_t dh0 = vld1q_f16(fs), dh1 = vld1q_f16(fs + 8);
    uint16x8_t lo16 = vmovl_u8(vget_low_u8(base_u8)), hi16 = vmovl_u8(vget_high_u8(base_u8));
    float32x4_t b0 = vcvtq_f32_u32(vmovl_u16(vget_low_u16(lo16)));
    float32x4_t b1 = vcvtq_f32_u32(vmovl_u16(vget_high_u16(lo16)));
    float32x4_t b2 = vcvtq_f32_u32(vmovl_u16(vget_low_u16(hi16)));
    float32x4_t b3 = vcvtq_f32_u32(vmovl_u16(vget_high_u16(hi16)));
    float32x4_t d0 = dm_neon_clean_delta_f32x4(vcvt_f32_f16(vget_low_f16(dh0)), vdz, vmaxf16);
    float32x4_t d1 = dm_neon_clean_delta_f32x4(vcvt_f32_f16(vget_high_f16(dh0)), vdz, vmaxf16);
    float32x4_t d2 = dm_neon_clean_delta_f32x4(vcvt_f32_f16(vget_low_f16(dh1)), vdz, vmaxf16);
    float32x4_t d3 = dm_neon_clean_delta_f32x4(vcvt_f32_f16(vget_high_f16(dh1)), vdz, vmaxf16);
    float32x4_t f0 = vminnmq_f32(vmaxnmq_f32(vfmaq_f32(b0, d0, v255), vzero), v255);
    float32x4_t f1 = vminnmq_f32(vmaxnmq_f32(vfmaq_f32(b1, d1, v255), vzero), v255);
    float32x4_t f2 = vminnmq_f32(vmaxnmq_f32(vfmaq_f32(b2, d2, v255), vzero), v255);
    float32x4_t f3 = vminnmq_f32(vmaxnmq_f32(vfmaq_f32(b3, d3, v255), vzero), v255);
    uint16x8_t p01 = vcombine_u16(vqmovn_u32(vcvtq_u32_f32(vrndnq_f32(f0))), vqmovn_u32(vcvtq_u32_f32(vrndnq_f32(f1))));
    uint16x8_t p23 = vcombine_u16(vqmovn_u32(vcvtq_u32_f32(vrndnq_f32(f2))), vqmovn_u32(vcvtq_u32_f32(vrndnq_f32(f3))));
    return vcombine_u8(vqmovn_u16(p01), vqmovn_u16(p23));
}
#endif

static void dm_neon_rgba8_to_nchw4_f16_2d(uint16_t *dst_r, uint16_t *dst_g, uint16_t *dst_b, uint16_t *dst_a,
                                          const uint8_t *src_rgba, size_t src_stride_bytes,
                                          size_t dst_row_stride_elems, uint32_t row_px, uint32_t nrows) {
    uint16_t inv255_bits = 0x1C04u;
    _Float16 inv255_h;
    memcpy(&inv255_h, &inv255_bits, 2u);
#if defined(__ARM_FEATURE_FP16_VECTOR_ARITHMETIC)
    const float16x8_t vinv255 = vreinterpretq_f16_u16(vdupq_n_u16(inv255_bits));
#else
    const float32x4_t vinv255 = vdupq_n_f32((float)inv255_h);
#endif
    for (uint32_t y = 0; y < nrows; y++) {
        const uint8_t *srow = src_rgba + (size_t)y * src_stride_bytes;
        size_t doff = (size_t)y * dst_row_stride_elems;
        uint32_t x = 0;
        for (; x + 16u <= row_px; x += 16u) {
            uint8x16x4_t px = vld4q_u8(srow + (size_t)x * 4u);
            dm_neon_store_u8x16_to_f16(px.val[0], vinv255, dst_r + doff + x);
            dm_neon_store_u8x16_to_f16(px.val[1], vinv255, dst_g + doff + x);
            dm_neon_store_u8x16_to_f16(px.val[2], vinv255, dst_b + doff + x);
            dm_neon_store_u8x16_to_f16(px.val[3], vinv255, dst_a + doff + x);
        }
        for (; x < row_px; x++) {
            const uint8_t *px = srow + (size_t)x * 4u;
            _Float16 hr = (_Float16)((_Float16)px[0] * inv255_h);
            _Float16 hg = (_Float16)((_Float16)px[1] * inv255_h);
            _Float16 hb = (_Float16)((_Float16)px[2] * inv255_h);
            _Float16 ha = (_Float16)((_Float16)px[3] * inv255_h);
            memcpy(dst_r + doff + x, &hr, 2u);
            memcpy(dst_g + doff + x, &hg, 2u);
            memcpy(dst_b + doff + x, &hb, 2u);
            memcpy(dst_a + doff + x, &ha, 2u);
        }
    }
}

static void dm_neon_nchw_f16_delta_to_rgba8_2d(uint8_t *dst_rgba, const uint8_t *base_rgba,
                                               size_t rgba_stride_bytes,
                                               const uint16_t *delta_r, const uint16_t *delta_g, const uint16_t *delta_b,
                                               size_t delta_row_stride_elems, uint32_t row_px, uint32_t nrows,
                                               uint32_t dz_max_f16_packed) {
    uint16_t dz_bits = dz_max_f16_packed ? (uint16_t)(dz_max_f16_packed & 0xFFFFu) : 0x1C19u;
    uint16_t max_bits = (uint16_t)(dz_max_f16_packed >> 16);
    if (!max_bits) max_bits = 0x7BFFu;
#if defined(__ARM_FEATURE_FP16_VECTOR_ARITHMETIC)
    const float16x8_t v255 = vreinterpretq_f16_u16(vdupq_n_u16(0x5BF8u));
    const float16x8_t vzero = vdupq_n_f16((float16_t)0.0f);
    const float16x8_t vdz = vreinterpretq_f16_u16(vdupq_n_u16(dz_bits));
    const float16x8_t vmaxf16 = vreinterpretq_f16_u16(vdupq_n_u16(max_bits));
#else
    _Float16 dz_h, max_h;
    memcpy(&dz_h, &dz_bits, 2u);
    memcpy(&max_h, &max_bits, 2u);
    const float dz_f = (float)dz_h, max_f = (float)max_h;
    const float32x4_t v255 = vdupq_n_f32(255.0f);
    const float32x4_t vzero = vdupq_n_f32(0.0f);
    const float32x4_t vdz = vdupq_n_f32(dz_f);
    const float32x4_t vmaxf16 = vdupq_n_f32(max_f);
#endif
    const uint16_t *dp[3] = { delta_r, delta_g, delta_b };
    for (uint32_t y = 0; y < nrows; y++) {
        uint8_t *drow = dst_rgba + (size_t)y * rgba_stride_bytes;
        const uint8_t *brow = base_rgba + (size_t)y * rgba_stride_bytes;
        size_t doff = (size_t)y * delta_row_stride_elems;
        uint32_t x = 0;
        for (; x + 16u <= row_px; x += 16u) {
            uint8x16x4_t base = vld4q_u8(brow + (size_t)x * 4u);
            uint8x16x4_t out;
#if defined(__ARM_FEATURE_FP16_VECTOR_ARITHMETIC)
            out.val[0] = dm_neon_apply_delta_u8x16_f16(base.val[0], delta_r + doff + x, v255, vzero, vdz, vmaxf16);
            out.val[1] = dm_neon_apply_delta_u8x16_f16(base.val[1], delta_g + doff + x, v255, vzero, vdz, vmaxf16);
            out.val[2] = dm_neon_apply_delta_u8x16_f16(base.val[2], delta_b + doff + x, v255, vzero, vdz, vmaxf16);
#else
            out.val[0] = dm_neon_apply_delta_u8x16_f32(base.val[0], delta_r + doff + x, v255, vzero, vdz, vmaxf16);
            out.val[1] = dm_neon_apply_delta_u8x16_f32(base.val[1], delta_g + doff + x, v255, vzero, vdz, vmaxf16);
            out.val[2] = dm_neon_apply_delta_u8x16_f32(base.val[2], delta_b + doff + x, v255, vzero, vdz, vmaxf16);
#endif
            out.val[3] = base.val[3];
            vst4q_u8(drow + (size_t)x * 4u, out);
        }
        for (; x < row_px; x++) {
            uint8_t a = brow[(size_t)x * 4u + 3u];
            for (int c = 0; c < 3; c++) {
                uint16_t dh_bits = dp[c][doff + x];
#if defined(__ARM_FEATURE_FP16_VECTOR_ARITHMETIC)
                float16x8_t d0 = vreinterpretq_f16_u16(vdupq_n_u16(dh_bits));
                float16x8_t ad0 = vabsq_f16(d0);
                uint16x8_t ok0 = vandq_u16(vcgeq_f16(ad0, vdz), vcleq_f16(ad0, vmaxf16));
                d0 = vreinterpretq_f16_u16(vandq_u16(ok0, vreinterpretq_u16_f16(d0)));
                float16x8_t b0 = vcvtq_f16_u16(vdupq_n_u16((uint16_t)brow[(size_t)x * 4u + (size_t)c]));
                float16x8_t f0 = vminnmq_f16(vmaxnmq_f16(vfmaq_f16(b0, d0, v255), vzero), v255);
                drow[(size_t)x * 4u + (size_t)c] = (uint8_t)vgetq_lane_u16(vcvtnq_u16_f16(f0), 0);
#else
                _Float16 dh;
                memcpy(&dh, &dh_bits, 2u);
                float d = ((dh_bits & 0x7C00u) == 0x7C00u) ? 0.0f : (float)dh;
                float ad = d < 0.0f ? -d : d;
                if (ad < dz_f || ad > max_f) d = 0.0f;
                float v = __builtin_fmaf(d, 255.0f, (float)brow[(size_t)x * 4u + (size_t)c]);
                if (v < 0.0f) v = 0.0f; else if (v > 255.0f) v = 255.0f;
                drow[(size_t)x * 4u + (size_t)c] = (uint8_t)lrintf(v);
#endif
            }
            drow[(size_t)x * 4u + 3u] = a;
        }
    }
}
#endif

int dm_fast_rgba8_to_nchw4_f16_2d_try(uint16_t *dst_r, uint16_t *dst_g, uint16_t *dst_b, uint16_t *dst_a,
                                      const uint8_t *src_rgba, size_t src_stride_bytes,
                                      size_t dst_row_stride_elems, uint32_t row_px, uint32_t nrows) {
#if defined(__aarch64__)
    if (!dst_r || !dst_g || !dst_b || !dst_a || !src_rgba || !row_px || !nrows) return 0;
    if (src_stride_bytes < (size_t)row_px * 4u || dst_row_stride_elems < (size_t)row_px) return 0;
    if (dst_row_stride_elems > SIZE_MAX / 2u) return 0;
    uint64_t total_px = (uint64_t)row_px * (uint64_t)nrows;
    if (total_px >= 64ull && dm_sme2_available()) {
        size_t src_span = (size_t)(nrows - 1u) * src_stride_bytes + (size_t)row_px * 4u;
        size_t dst_span = ((size_t)(nrows - 1u) * dst_row_stride_elems + (size_t)row_px) * 2u;
        dm_pretouch_ro(src_rgba, src_span);
        dm_pretouch_rw(dst_r, dst_span);
        dm_pretouch_rw(dst_g, dst_span);
        dm_pretouch_rw(dst_b, dst_span);
        dm_pretouch_rw(dst_a, dst_span);
        if (dm_sme2_try_enter()) {
            uint16_t *const planes[4] = { dst_r, dst_g, dst_b, dst_a };
            dm_ssve_rgba8_to_nchw4_f16_2d(planes, src_rgba, src_stride_bytes, dst_row_stride_elems, row_px, nrows);
            dm_sme2_leave();
            return 1;
        }
    }
    dm_neon_rgba8_to_nchw4_f16_2d(dst_r, dst_g, dst_b, dst_a, src_rgba, src_stride_bytes, dst_row_stride_elems, row_px, nrows);
    return 1;
#else
    (void)dst_r; (void)dst_g; (void)dst_b; (void)dst_a;
    (void)src_rgba; (void)src_stride_bytes; (void)dst_row_stride_elems; (void)row_px; (void)nrows;
    return 0;
#endif
}

int dm_fast_nchw_f16_delta_to_rgba8_2d_try(uint8_t *dst_rgba, const uint8_t *base_rgba,
                                           size_t rgba_stride_bytes,
                                           const uint16_t *delta_r, const uint16_t *delta_g, const uint16_t *delta_b,
                                           size_t delta_row_stride_elems, uint32_t row_px, uint32_t nrows,
                                           uint32_t dz_max_f16_packed) {
#if defined(__aarch64__)
    if (!dst_rgba || !base_rgba || !delta_r || !delta_g || !delta_b || !row_px || !nrows) return 0;
    if (rgba_stride_bytes < (size_t)row_px * 4u || delta_row_stride_elems < (size_t)row_px) return 0;
    if (delta_row_stride_elems > SIZE_MAX / 2u) return 0;
    size_t rgba_span = (size_t)(nrows - 1u) * rgba_stride_bytes + (size_t)row_px * 4u;
    int safe_vec = (dst_rgba == base_rgba) || (dst_rgba + rgba_span <= base_rgba) || (base_rgba + rgba_span <= dst_rgba);
    if (!safe_vec) return 0;
    uint64_t total_px = (uint64_t)row_px * (uint64_t)nrows;
    if (total_px >= 64ull && dm_sme2_available()) {
        size_t delta_span = ((size_t)(nrows - 1u) * delta_row_stride_elems + (size_t)row_px) * 2u;
        dm_pretouch_ro(base_rgba, rgba_span);
        dm_pretouch_ro(delta_r, delta_span);
        dm_pretouch_ro(delta_g, delta_span);
        dm_pretouch_ro(delta_b, delta_span);
        dm_pretouch_rw(dst_rgba, rgba_span);
        if (dm_sme2_try_enter()) {
            const uint16_t *const planes[3] = { delta_r, delta_g, delta_b };
            dm_ssve_nchw_f16_delta_to_rgba8_2d(dst_rgba, base_rgba, rgba_stride_bytes, planes,
                                               delta_row_stride_elems, row_px, nrows, dz_max_f16_packed);
            dm_sme2_leave();
            return 1;
        }
    }
    dm_neon_nchw_f16_delta_to_rgba8_2d(dst_rgba, base_rgba, rgba_stride_bytes, delta_r, delta_g, delta_b,
                                       delta_row_stride_elems, row_px, nrows, dz_max_f16_packed);
    return 1;
#else
    (void)dst_rgba; (void)base_rgba; (void)rgba_stride_bytes;
    (void)delta_r; (void)delta_g; (void)delta_b;
    (void)delta_row_stride_elems; (void)row_px; (void)nrows; (void)dz_max_f16_packed;
    return 0;
#endif
}
// ============================================================================
// Wave 63 Track 4 (W63-4): FEAT_SME2 SSVE + wide-NEON TexAneRestoreNet
// overlap-add accum/norm, BC7 decode (modes 0-7), I420->RGBA & UV interleave,
// and NEON vertex conversion (vconv_fill) + 3-component RGB expand/pack.
// ============================================================================

static inline float dm_w63_f16_to_f32(uint16_t h) {
#if defined(__aarch64__)
    _Float16 f;
    memcpy(&f, &h, 2);
    return (float)f;
#else
    uint32_t sign = ((uint32_t)h & 0x8000u) << 16;
    uint32_t exp = (h >> 10) & 0x1fu;
    uint32_t mant = h & 0x03ffu;
    uint32_t out;
    if (exp == 0u) {
        if (mant == 0u) out = sign;
        else {
            exp = 113u;
            while ((mant & 0x0400u) == 0u) { mant <<= 1; exp--; }
            mant &= 0x03ffu;
            out = sign | (exp << 23) | (mant << 13);
        }
    } else if (exp == 31u) {
        out = sign | 0x7f800000u | (mant << 13);
    } else {
        out = sign | ((exp + 112u) << 23) | (mant << 13);
    }
    float res;
    memcpy(&res, &out, 4);
    return res;
#endif
}

static inline uint16_t dm_w63_f32_to_f16(float val) {
#if defined(__aarch64__)
    _Float16 f = (_Float16)val;
    uint16_t h;
    memcpy(&h, &f, 2);
    return h;
#else
    uint32_t x;
    memcpy(&x, &val, 4);
    uint32_t sign = (x >> 16) & 0x8000u;
    uint32_t absx = x & 0x7fffffffu;
    if (absx >= 0x7f800000u) return (uint16_t)(sign | 0x7c00u | ((absx > 0x7f800000u) ? 0x0200u : 0u));
    if (absx > 0x477fefffu) return (uint16_t)(sign | 0x7bffu);
    if (absx < 0x38800000u) {
        if (absx < 0x33000000u) return (uint16_t)sign;
        uint32_t shift = 126u - (absx >> 23);
        uint32_t mant = (absx & 0x007fffffu) | 0x00800000u;
        uint32_t round_bit = 1u << (shift - 1u);
        uint32_t q = (mant + round_bit - 1u + ((mant >> shift) & 1u)) >> shift;
        return (uint16_t)(sign | q);
    }
    uint32_t exp = (absx >> 23) - 112u;
    uint32_t mant = absx & 0x007fffffu;
    uint32_t q = (exp << 10) | (mant >> 13);
    uint32_t rem = mant & 0x1fffu;
    if (rem > 0x1000u || (rem == 0x1000u && (q & 1u))) q++;
    return (uint16_t)(sign | q);
#endif
}

static void dm_neon_tex_ane_accum_f16(uint16_t *acc_r, uint16_t *acc_g, uint16_t *acc_b,
                                      const uint8_t *base_rgba,
                                      const uint16_t *delta_r, const uint16_t *delta_g, const uint16_t *delta_b,
                                      const uint16_t *wx_f16, size_t npixels, uint16_t wy_f16,
                                      int first_visit, uint32_t dz_max_f16_packed) {
    uint16_t dz_u16 = (uint16_t)(dz_max_f16_packed & 0xffffu);
    uint16_t max_u16 = (uint16_t)(dz_max_f16_packed >> 16);
    if (!dz_u16 && !max_u16) { dz_u16 = 0x1c19u; max_u16 = 0x7bffu; }
    else if (!max_u16) { max_u16 = 0x7bffu; }
    size_t i = 0;
#if defined(__aarch64__) && defined(__ARM_FEATURE_FP16_VECTOR_ARITHMETIC)
    _Float16 dz_h, max_h, wy_h;
    memcpy(&dz_h, &dz_u16, 2);
    memcpy(&max_h, &max_u16, 2);
    memcpy(&wy_h, &wy_f16, 2);
    const float16x8_t vinv255 = vdupq_n_f16((float16_t)(1.0f / 255.0f));
    const float16x8_t vzero = vdupq_n_f16((float16_t)0.0f);
    const float16x8_t vone = vdupq_n_f16((float16_t)1.0f);
    const float16x8_t vdz = vdupq_n_f16((float16_t)dz_h);
    const float16x8_t vmax = vdupq_n_f16((float16_t)max_h);
    const float16x8_t vwy = vdupq_n_f16((float16_t)wy_h);
    uint16_t *const accs[3] = { acc_r, acc_g, acc_b };
    const uint16_t *const dels[3] = { delta_r, delta_g, delta_b };
    for (; i + 16u <= npixels; i += 16u) {
        uint8x16x4_t base = vld4q_u8(base_rgba + i * 4u);
        float16x8_t w0 = wx_f16 ? vmulq_f16(vld1q_f16((const float16_t *)(const void *)(wx_f16 + i)), vwy) : vwy;
        float16x8_t w1 = wx_f16 ? vmulq_f16(vld1q_f16((const float16_t *)(const void *)(wx_f16 + i + 8u)), vwy) : vwy;
        for (int c = 0; c < 3; c++) {
            float16x8_t d0 = vld1q_f16((const float16_t *)(const void *)(dels[c] + i));
            float16x8_t d1 = vld1q_f16((const float16_t *)(const void *)(dels[c] + i + 8u));
            float16x8_t ad0 = vabsq_f16(d0), ad1 = vabsq_f16(d1);
            uint16x8_t m0 = vandq_u16(vcgeq_f16(ad0, vdz), vcleq_f16(ad0, vmax));
            uint16x8_t m1 = vandq_u16(vcgeq_f16(ad1, vdz), vcleq_f16(ad1, vmax));
            d0 = vbslq_f16(m0, d0, vzero);
            d1 = vbslq_f16(m1, d1, vzero);
            float16x8_t b0 = vcvtq_f16_u16(vmovl_u8(vget_low_u8(base.val[c])));
            float16x8_t b1 = vcvtq_f16_u16(vmovl_u8(vget_high_u8(base.val[c])));
            float16x8_t v0 = vminq_f16(vmaxq_f16(vfmaq_f16(d0, b0, vinv255), vzero), vone);
            float16x8_t v1 = vminq_f16(vmaxq_f16(vfmaq_f16(d1, b1, vinv255), vzero), vone);
            float16_t *ad = (float16_t *)(void *)(accs[c] + i);
            if (first_visit) {
                vst1q_f16(ad,      vmulq_f16(v0, w0));
                vst1q_f16(ad + 8u, vmulq_f16(v1, w1));
            } else {
                vst1q_f16(ad,      vfmaq_f16(vld1q_f16(ad),      v0, w0));
                vst1q_f16(ad + 8u, vfmaq_f16(vld1q_f16(ad + 8u), v1, w1));
            }
        }
    }
#elif defined(__aarch64__)
    const float dz_f = dm_w63_f16_to_f32(dz_u16);
    const float max_f = dm_w63_f16_to_f32(max_u16);
    const float wy_f = dm_w63_f16_to_f32(wy_f16);
    const float32x4_t vinv255 = vdupq_n_f32(1.0f / 255.0f);
    const float32x4_t vzero = vdupq_n_f32(0.0f);
    const float32x4_t vone = vdupq_n_f32(1.0f);
    const float32x4_t vdz = vdupq_n_f32(dz_f);
    const float32x4_t vmax = vdupq_n_f32(max_f);
    const float32x4_t vwy = vdupq_n_f32(wy_f);
    uint16_t *const accs[3] = { acc_r, acc_g, acc_b };
    const uint16_t *const dels[3] = { delta_r, delta_g, delta_b };
    for (; i + 16u <= npixels; i += 16u) {
        uint8x16x4_t base = vld4q_u8(base_rgba + i * 4u);
        float32x4_t w0 = vwy, w1 = vwy, w2 = vwy, w3 = vwy;
        if (wx_f16) {
            float16x8_t wh0 = vld1q_f16((const float16_t *)(const void *)(wx_f16 + i));
            float16x8_t wh1 = vld1q_f16((const float16_t *)(const void *)(wx_f16 + i + 8u));
            w0 = vmulq_f32(vcvt_f32_f16(vget_low_f16(wh0)), vwy);
            w1 = vmulq_f32(vcvt_f32_f16(vget_high_f16(wh0)), vwy);
            w2 = vmulq_f32(vcvt_f32_f16(vget_low_f16(wh1)), vwy);
            w3 = vmulq_f32(vcvt_f32_f16(vget_high_f16(wh1)), vwy);
        }
        for (int c = 0; c < 3; c++) {
            float16x8_t dh0 = vld1q_f16((const float16_t *)(const void *)(dels[c] + i));
            float16x8_t dh1 = vld1q_f16((const float16_t *)(const void *)(dels[c] + i + 8u));
            float32x4_t d0 = dm_neon_clean_delta_f32x4(vcvt_f32_f16(vget_low_f16(dh0)), vdz, vmax);
            float32x4_t d1 = dm_neon_clean_delta_f32x4(vcvt_f32_f16(vget_high_f16(dh0)), vdz, vmax);
            float32x4_t d2 = dm_neon_clean_delta_f32x4(vcvt_f32_f16(vget_low_f16(dh1)), vdz, vmax);
            float32x4_t d3 = dm_neon_clean_delta_f32x4(vcvt_f32_f16(vget_high_f16(dh1)), vdz, vmax);
            uint16x8_t lo16 = vmovl_u8(vget_low_u8(base.val[c]));
            uint16x8_t hi16 = vmovl_u8(vget_high_u8(base.val[c]));
            float32x4_t v0 = vminq_f32(vmaxq_f32(vfmaq_f32(d0, vcvtq_f32_u32(vmovl_u16(vget_low_u16(lo16))), vinv255), vzero), vone);
            float32x4_t v1 = vminq_f32(vmaxq_f32(vfmaq_f32(d1, vcvtq_f32_u32(vmovl_u16(vget_high_u16(lo16))), vinv255), vzero), vone);
            float32x4_t v2 = vminq_f32(vmaxq_f32(vfmaq_f32(d2, vcvtq_f32_u32(vmovl_u16(vget_low_u16(hi16))), vinv255), vzero), vone);
            float32x4_t v3 = vminq_f32(vmaxq_f32(vfmaq_f32(d3, vcvtq_f32_u32(vmovl_u16(vget_high_u16(hi16))), vinv255), vzero), vone);
            float16_t *ad = (float16_t *)(void *)(accs[c] + i);
            if (first_visit) {
                vst1q_f16(ad,      vcombine_f16(vcvt_f16_f32(vmulq_f32(v0, w0)), vcvt_f16_f32(vmulq_f32(v1, w1))));
                vst1q_f16(ad + 8u, vcombine_f16(vcvt_f16_f32(vmulq_f32(v2, w2)), vcvt_f16_f32(vmulq_f32(v3, w3))));
            } else {
                float16x8_t ah0 = vld1q_f16(ad), ah1 = vld1q_f16(ad + 8u);
                vst1q_f16(ad,      vcombine_f16(vcvt_f16_f32(vfmaq_f32(vcvt_f32_f16(vget_low_f16(ah0)),  v0, w0)),
                                                vcvt_f16_f32(vfmaq_f32(vcvt_f32_f16(vget_high_f16(ah0)), v1, w1))));
                vst1q_f16(ad + 8u, vcombine_f16(vcvt_f16_f32(vfmaq_f32(vcvt_f32_f16(vget_low_f16(ah1)),  v2, w2)),
                                                vcvt_f16_f32(vfmaq_f32(vcvt_f32_f16(vget_high_f16(ah1)), v3, w3))));
            }
        }
    }
#endif
    const float dz_s = dm_w63_f16_to_f32(dz_u16);
    const float max_s = dm_w63_f16_to_f32(max_u16);
    const float wy_s = dm_w63_f16_to_f32(wy_f16);
    uint16_t *const accs_s[3] = { acc_r, acc_g, acc_b };
    const uint16_t *const dels_s[3] = { delta_r, delta_g, delta_b };
    for (; i < npixels; i++) {
        float w = wx_f16 ? (dm_w63_f16_to_f32(wx_f16[i]) * wy_s) : wy_s;
        for (int c = 0; c < 3; c++) {
            float d = dm_w63_f16_to_f32(dels_s[c][i]);
            float ad = d < 0.0f ? -d : d;
            if (!(ad >= dz_s && ad <= max_s)) d = 0.0f;
            float v = (float)base_rgba[i * 4u + (size_t)c] * (1.0f / 255.0f) + d;
            if (v < 0.0f) v = 0.0f; else if (v > 1.0f) v = 1.0f;
            float out = first_visit ? (v * w) : (dm_w63_f16_to_f32(accs_s[c][i]) + v * w);
            accs_s[c][i] = dm_w63_f32_to_f16(out);
        }
    }
}

int dm_tex_ane_accum_f16(uint16_t *acc_r, uint16_t *acc_g, uint16_t *acc_b,
                         const uint8_t *base_rgba,
                         const uint16_t *delta_r, const uint16_t *delta_g, const uint16_t *delta_b,
                         const uint16_t *wx_f16, size_t npixels, uint16_t wy_f16,
                         int first_visit, uint32_t dz_max_f16_packed) {
    if (!acc_r || !acc_g || !acc_b || !base_rgba || !delta_r || !delta_g || !delta_b || !npixels) return 0;
#if defined(__aarch64__)
    if (npixels >= 64u && dm_sme2_available()) {
        size_t f16_bytes = npixels * 2u;
        dm_pretouch_ro(base_rgba, npixels * 4u);
        dm_pretouch_ro(delta_r, f16_bytes);
        dm_pretouch_ro(delta_g, f16_bytes);
        dm_pretouch_ro(delta_b, f16_bytes);
        if (wx_f16) dm_pretouch_ro(wx_f16, f16_bytes);
        dm_pretouch_rw(acc_r, f16_bytes);
        dm_pretouch_rw(acc_g, f16_bytes);
        dm_pretouch_rw(acc_b, f16_bytes);
        if (dm_sme2_try_enter()) {
            uint16_t *const accs[3] = { acc_r, acc_g, acc_b };
            const uint16_t *const dels[3] = { delta_r, delta_g, delta_b };
            dm_ssve_tex_ane_accum_f16(accs, base_rgba, dels, wx_f16, npixels,
                                      DM_TEX_ANE_ACCUM_FLAGS(wy_f16, first_visit), dz_max_f16_packed);
            dm_sme2_leave();
            return 1;
        }
    }
#endif
    dm_neon_tex_ane_accum_f16(acc_r, acc_g, acc_b, base_rgba, delta_r, delta_g, delta_b,
                              wx_f16, npixels, wy_f16, first_visit, dz_max_f16_packed);
    return 1;
}

static void dm_neon_tex_ane_norm_rgba8(uint8_t *dst_rgba, const uint8_t *base_rgba,
                                       const uint16_t *acc_r, const uint16_t *acc_g, const uint16_t *acc_b,
                                       const uint16_t *inv_wx_f16, size_t npixels, uint16_t row_sc_f16) {
    size_t i = 0;
#if defined(__aarch64__) && defined(__ARM_FEATURE_FP16_VECTOR_ARITHMETIC)
    _Float16 rsc_h;
    memcpy(&rsc_h, &row_sc_f16, 2);
    const float16x8_t vrow_sc = vdupq_n_f16((float16_t)rsc_h);
    const float16x8_t vzero = vdupq_n_f16((float16_t)0.0f);
    const float16x8_t v255 = vdupq_n_f16((float16_t)255.0f);
    const uint16_t *const accs[3] = { acc_r, acc_g, acc_b };
    for (; i + 16u <= npixels; i += 16u) {
        float16x8_t sc0 = inv_wx_f16 ? vmulq_f16(vld1q_f16((const float16_t *)(const void *)(inv_wx_f16 + i)), vrow_sc) : vrow_sc;
        float16x8_t sc1 = inv_wx_f16 ? vmulq_f16(vld1q_f16((const float16_t *)(const void *)(inv_wx_f16 + i + 8u)), vrow_sc) : vrow_sc;
        uint8x16x4_t dst;
        for (int c = 0; c < 3; c++) {
            float16x8_t f0 = vminnmq_f16(vmaxnmq_f16(vmulq_f16(vld1q_f16((const float16_t *)(const void *)(accs[c] + i)), sc0), vzero), v255);
            float16x8_t f1 = vminnmq_f16(vmaxnmq_f16(vmulq_f16(vld1q_f16((const float16_t *)(const void *)(accs[c] + i + 8u)), sc1), vzero), v255);
            dst.val[c] = vcombine_u8(vmovn_u16(vcvtnq_u16_f16(f0)), vmovn_u16(vcvtnq_u16_f16(f1)));
        }
        uint8x16x4_t base = vld4q_u8(base_rgba + i * 4u);
        dst.val[3] = base.val[3];
        vst4q_u8(dst_rgba + i * 4u, dst);
    }
#elif defined(__aarch64__)
    const float row_sc = dm_w63_f16_to_f32(row_sc_f16);
    const float32x4_t vrow_sc = vdupq_n_f32(row_sc);
    const float32x4_t vzero = vdupq_n_f32(0.0f);
    const float32x4_t v255 = vdupq_n_f32(255.0f);
    const uint16_t *const accs[3] = { acc_r, acc_g, acc_b };
    for (; i + 16u <= npixels; i += 16u) {
        float32x4_t sc0 = vrow_sc, sc1 = vrow_sc, sc2 = vrow_sc, sc3 = vrow_sc;
        if (inv_wx_f16) {
            float16x8_t sh0 = vld1q_f16((const float16_t *)(const void *)(inv_wx_f16 + i));
            float16x8_t sh1 = vld1q_f16((const float16_t *)(const void *)(inv_wx_f16 + i + 8u));
            sc0 = vmulq_f32(vcvt_f32_f16(vget_low_f16(sh0)), vrow_sc);
            sc1 = vmulq_f32(vcvt_f32_f16(vget_high_f16(sh0)), vrow_sc);
            sc2 = vmulq_f32(vcvt_f32_f16(vget_low_f16(sh1)), vrow_sc);
            sc3 = vmulq_f32(vcvt_f32_f16(vget_high_f16(sh1)), vrow_sc);
        }
        uint8x16x4_t dst;
        for (int c = 0; c < 3; c++) {
            float16x8_t ah0 = vld1q_f16((const float16_t *)(const void *)(accs[c] + i));
            float16x8_t ah1 = vld1q_f16((const float16_t *)(const void *)(accs[c] + i + 8u));
            float32x4_t f0 = vminnmq_f32(vmaxnmq_f32(vmulq_f32(vcvt_f32_f16(vget_low_f16(ah0)), sc0), vzero), v255);
            float32x4_t f1 = vminnmq_f32(vmaxnmq_f32(vmulq_f32(vcvt_f32_f16(vget_high_f16(ah0)), sc1), vzero), v255);
            float32x4_t f2 = vminnmq_f32(vmaxnmq_f32(vmulq_f32(vcvt_f32_f16(vget_low_f16(ah1)), sc2), vzero), v255);
            float32x4_t f3 = vminnmq_f32(vmaxnmq_f32(vmulq_f32(vcvt_f32_f16(vget_high_f16(ah1)), sc3), vzero), v255);
            uint16x8_t u0 = vcombine_u16(vqmovn_u32(vcvtnq_u32_f32(f0)), vqmovn_u32(vcvtnq_u32_f32(f1)));
            uint16x8_t u1 = vcombine_u16(vqmovn_u32(vcvtnq_u32_f32(f2)), vqmovn_u32(vcvtnq_u32_f32(f3)));
            dst.val[c] = vcombine_u8(vmovn_u16(u0), vmovn_u16(u1));
        }
        uint8x16x4_t base = vld4q_u8(base_rgba + i * 4u);
        dst.val[3] = base.val[3];
        vst4q_u8(dst_rgba + i * 4u, dst);
    }
#endif
    const float row_sc_s = dm_w63_f16_to_f32(row_sc_f16);
    const uint16_t *const accs_s[3] = { acc_r, acc_g, acc_b };
    for (; i < npixels; i++) {
        float sc = inv_wx_f16 ? (dm_w63_f16_to_f32(inv_wx_f16[i]) * row_sc_s) : row_sc_s;
        uint8_t a = base_rgba[i * 4u + 3u];
        for (int c = 0; c < 3; c++) {
            float v = dm_w63_f16_to_f32(accs_s[c][i]) * sc;
            if (!(v > 0.0f)) v = 0.0f; else if (v > 255.0f) v = 255.0f;
            dst_rgba[i * 4u + (size_t)c] = (uint8_t)lrintf(v);
        }
        dst_rgba[i * 4u + 3u] = a;
    }
}

int dm_tex_ane_norm_rgba8(uint8_t *dst_rgba, const uint8_t *base_rgba,
                          const uint16_t *acc_r, const uint16_t *acc_g, const uint16_t *acc_b,
                          const uint16_t *inv_wx_f16, size_t npixels, uint16_t row_sc_f16) {
    if (!dst_rgba || !base_rgba || !acc_r || !acc_g || !acc_b || !npixels) return 0;
    size_t rgba_bytes = npixels * 4u;
    int safe_vec = (dst_rgba == base_rgba) || (dst_rgba + rgba_bytes <= base_rgba) || (base_rgba + rgba_bytes <= dst_rgba);
    if (!safe_vec) return 0;
#if defined(__aarch64__)
    if (npixels >= 64u && dm_sme2_available()) {
        size_t f16_bytes = npixels * 2u;
        dm_pretouch_ro(base_rgba, rgba_bytes);
        dm_pretouch_ro(acc_r, f16_bytes);
        dm_pretouch_ro(acc_g, f16_bytes);
        dm_pretouch_ro(acc_b, f16_bytes);
        if (inv_wx_f16) dm_pretouch_ro(inv_wx_f16, f16_bytes);
        dm_pretouch_rw(dst_rgba, rgba_bytes);
        if (dm_sme2_try_enter()) {
            const uint16_t *const accs[3] = { acc_r, acc_g, acc_b };
            dm_ssve_tex_ane_norm_rgba8(dst_rgba, base_rgba, accs, inv_wx_f16, npixels, row_sc_f16);
            dm_sme2_leave();
            return 1;
        }
    }
#endif
    dm_neon_tex_ane_norm_rgba8(dst_rgba, base_rgba, acc_r, acc_g, acc_b, inv_wx_f16, npixels, row_sc_f16);
    return 1;
}

// --- Vectorized BC7 (BPTC UNORM, modes 0-7) block texture decoder ---
static const uint16_t k_bc7_part2[64] = {
    0xccccu, 0x8888u, 0xeeeeu, 0xecc8u, 0xc880u, 0xfeecu, 0xfec8u, 0xec80u,
    0xc800u, 0xffecu, 0xfe80u, 0xe800u, 0xffe8u, 0xff00u, 0xfff0u, 0xf000u,
    0xf710u, 0x008eu, 0x7100u, 0x08ceu, 0x008cu, 0x7310u, 0x3100u, 0x8cceu,
    0x088cu, 0x3110u, 0x6666u, 0x366cu, 0x17e8u, 0x0ff0u, 0x718eu, 0x399cu,
    0xaaaau, 0xf0f0u, 0x5a5au, 0x33ccu, 0x3c3cu, 0x55aau, 0x9696u, 0xa55au,
    0x73ceu, 0x13c8u, 0x324cu, 0x3bdcu, 0x6996u, 0xc33cu, 0x9966u, 0x0660u,
    0x0272u, 0x04e4u, 0x4e40u, 0x2720u, 0xc936u, 0x936cu, 0x39c6u, 0x639cu,
    0x9336u, 0x9cc6u, 0x817eu, 0xe718u, 0xccf0u, 0x0fccu, 0x7744u, 0xee22u,
};
static const uint32_t k_bc7_part3[64] = {
    0xaa685050u, 0x6a5a5040u, 0x5a5a4200u, 0x5450a0a8u, 0xa5a50000u, 0xa0a05050u, 0x5555a0a0u, 0x5a5a5050u,
    0xaa550000u, 0xaa555500u, 0xaaaa5500u, 0x90909090u, 0x94949494u, 0xa4a4a4a4u, 0xa9a59450u, 0x2a0a4250u,
    0xa5945040u, 0x0a425054u, 0xa5a5a500u, 0x55a0a0a0u, 0xa8a85454u, 0x6a6a4040u, 0xa4a45000u, 0x1a1a0500u,
    0x0050a4a4u, 0xaaa59090u, 0x14696914u, 0x69691400u, 0xa08585a0u, 0xaa821414u, 0x50a4a450u, 0x6a5a0200u,
    0xa9a58000u, 0x5090a0a8u, 0xa8a09050u, 0x24242424u, 0x00aa5500u, 0x24924924u, 0x24499224u, 0x50a50a50u,
    0x500aa550u, 0xaaaa4444u, 0x66660000u, 0xa5a0a5a0u, 0x50a050a0u, 0x69286928u, 0x44aaaa44u, 0x66666600u,
    0xaa444444u, 0x54a854a8u, 0x95809580u, 0x96969600u, 0xa85454a8u, 0x80959580u, 0xaa141414u, 0x96960000u,
    0xaaaa1414u, 0xa05050a0u, 0xa0a5a5a0u, 0x96000000u, 0x40804080u, 0xa9a8a9a8u, 0xaaaaaa44u, 0x2a4a5254u,
};
static const uint8_t k_bc7_anchor2[64] = {
    15,15,15,15,15,15,15,15, 15,15,15,15,15,15,15,15,
    15, 2, 8, 2, 2, 8, 8,15,  2, 8, 2, 2, 8, 8, 2, 2,
    15,15, 6, 8, 2, 8,15,15,  2, 8, 2, 2, 2,15,15, 6,
     6, 2, 6, 8,15,15, 2, 2, 15,15,15,15,15, 2, 2,15,
};
static const uint8_t k_bc7_anchor3a[64] = {
     3, 3,15,15, 8, 3,15,15,  8, 8, 6, 6, 6, 5, 3, 3,
     3, 3, 8,15, 3, 3, 6,10,  5, 8, 8, 6, 8, 5,15,15,
     8,15, 3, 5, 6,10, 8,15, 15, 3,15, 5,15,15,15,15,
     3,15, 5, 5, 5, 8, 5,10,  5,10, 8,13,15,12, 3, 3,
};
static const uint8_t k_bc7_anchor3b[64] = {
    15, 8, 8, 3,15,15, 3, 8, 15,15,15,15,15,15,15, 8,
    15, 8,15, 3,15, 8,15, 8,  3,15, 6,10,15,15,10, 8,
    15, 3,15,10,10, 8, 9,10,  6,15, 8,15, 3, 6, 6, 8,
    15, 3,15,15,15,15,15,15, 15,15,15,15, 3,15,15, 8,
};
static const uint8_t k_bc7_w2[4]  = { 0, 21, 43, 64 };
static const uint8_t k_bc7_w3[8]  = { 0, 9, 18, 27, 37, 46, 55, 64 };
static const uint8_t k_bc7_w4[16] = { 0, 4, 9, 13, 17, 21, 26, 30, 34, 38, 43, 47, 51, 55, 60, 64 };

typedef struct { uint8_t ns, pb, rb, isb, cb, ab, epb, spb, ib, ib2; } dm_bc7_mode_t;
static const dm_bc7_mode_t k_bc7_modes[8] = {
    { 3, 4, 0, 0, 4, 0, 1, 0, 3, 0 },
    { 2, 6, 0, 0, 6, 0, 0, 1, 3, 0 },
    { 3, 6, 0, 0, 5, 0, 0, 0, 2, 0 },
    { 2, 6, 0, 0, 7, 0, 1, 0, 2, 0 },
    { 1, 0, 2, 1, 5, 6, 0, 0, 2, 3 },
    { 1, 0, 2, 0, 7, 8, 0, 0, 2, 2 },
    { 1, 0, 0, 0, 7, 7, 1, 0, 4, 0 },
    { 2, 6, 0, 0, 5, 5, 1, 0, 2, 0 },
};

static inline uint32_t dm_bc7_getbits(uint64_t lo, uint64_t hi, int *pos, int n) {
    int p = *pos;
    *pos = p + n;
    uint32_t mask = (1u << n) - 1u;
    if (p + n <= 64) return (uint32_t)(lo >> p) & mask;
    if (p >= 64) return (uint32_t)(hi >> (p - 64)) & mask;
    int low_n = 64 - p;
    return (uint32_t)((lo >> p) | (hi << low_n)) & mask;
}

static inline uint8_t dm_bc7_unquant(uint32_t v, int bits) {
    return (uint8_t)((v << (8 - bits)) | (v >> (2 * bits - 8)));
}

static inline void dm_bc7_decode_block(const uint8_t *blk, uint8_t out_rgba[64]) {
    uint64_t lo, hi;
    memcpy(&lo, blk, 8);
    memcpy(&hi, blk + 8, 8);
    uint8_t b0 = (uint8_t)lo;
    if (b0 == 0u) {
        memset(out_rgba, 0, 64);
        return;
    }
    int mode = __builtin_ctz((unsigned)b0);
    const dm_bc7_mode_t *mi = &k_bc7_modes[mode];
    int pos = mode + 1;
    uint32_t part = mi->pb ? dm_bc7_getbits(lo, hi, &pos, mi->pb) : 0u;
    uint32_t rot = mi->rb ? dm_bc7_getbits(lo, hi, &pos, mi->rb) : 0u;
    uint32_t isel = mi->isb ? dm_bc7_getbits(lo, hi, &pos, mi->isb) : 0u;

    uint32_t ep_r[6], ep_g[6], ep_b[6], ep_a[6];
    int nep = mi->ns * 2;
    for (int i = 0; i < nep; i++) ep_r[i] = dm_bc7_getbits(lo, hi, &pos, mi->cb);
    for (int i = 0; i < nep; i++) ep_g[i] = dm_bc7_getbits(lo, hi, &pos, mi->cb);
    for (int i = 0; i < nep; i++) ep_b[i] = dm_bc7_getbits(lo, hi, &pos, mi->cb);
    if (mi->ab) {
        for (int i = 0; i < nep; i++) ep_a[i] = dm_bc7_getbits(lo, hi, &pos, mi->ab);
    } else {
        for (int i = 0; i < nep; i++) ep_a[i] = 255u;
    }

    int cbits = mi->cb + mi->epb + mi->spb;
    int abits = mi->ab ? (mi->ab + mi->epb + mi->spb) : 8;
    if (mi->epb) {
        for (int i = 0; i < nep; i++) {
            uint32_t pb = dm_bc7_getbits(lo, hi, &pos, 1);
            ep_r[i] = (ep_r[i] << 1) | pb;
            ep_g[i] = (ep_g[i] << 1) | pb;
            ep_b[i] = (ep_b[i] << 1) | pb;
            if (mi->ab) ep_a[i] = (ep_a[i] << 1) | pb;
        }
    } else if (mi->spb) {
        for (int s = 0; s < mi->ns; s++) {
            uint32_t pb = dm_bc7_getbits(lo, hi, &pos, 1);
            for (int e = 0; e < 2; e++) {
                int idx = s * 2 + e;
                ep_r[idx] = (ep_r[idx] << 1) | pb;
                ep_g[idx] = (ep_g[idx] << 1) | pb;
                ep_b[idx] = (ep_b[idx] << 1) | pb;
            }
        }
    }

    uint8_t r0[4] = {0}, r1[4] = {0}, g0[4] = {0}, g1[4] = {0};
    uint8_t b0c[4] = {0}, b1c[4] = {0}, a0[4] = {255,255,255,255}, a1[4] = {255,255,255,255};
    for (int s = 0; s < mi->ns; s++) {
        r0[s] = dm_bc7_unquant(ep_r[s * 2 + 0], cbits);
        r1[s] = dm_bc7_unquant(ep_r[s * 2 + 1], cbits);
        g0[s] = dm_bc7_unquant(ep_g[s * 2 + 0], cbits);
        g1[s] = dm_bc7_unquant(ep_g[s * 2 + 1], cbits);
        b0c[s] = dm_bc7_unquant(ep_b[s * 2 + 0], cbits);
        b1c[s] = dm_bc7_unquant(ep_b[s * 2 + 1], cbits);
        if (mi->ab) {
            a0[s] = dm_bc7_unquant(ep_a[s * 2 + 0], abits);
            a1[s] = dm_bc7_unquant(ep_a[s * 2 + 1], abits);
        }
    }

    uint8_t sub[16];
    int anch1 = -1, anch2 = -1;
    if (mi->ns == 1) {
        memset(sub, 0, 16);
    } else if (mi->ns == 2) {
        uint16_t pm = k_bc7_part2[part];
        anch1 = k_bc7_anchor2[part];
        for (int i = 0; i < 16; i++) sub[i] = (uint8_t)((pm >> i) & 1u);
    } else {
        uint32_t pm = k_bc7_part3[part];
        anch1 = k_bc7_anchor3a[part];
        anch2 = k_bc7_anchor3b[part];
        for (int i = 0; i < 16; i++) sub[i] = (uint8_t)((pm >> (2 * i)) & 3u);
    }

    const uint8_t *wt1 = (mi->ib == 2) ? k_bc7_w2 : (mi->ib == 3) ? k_bc7_w3 : k_bc7_w4;
    uint8_t w1_arr[16], w2_arr[16];
    for (int i = 0; i < 16; i++) {
        int nb = mi->ib - ((i == 0 || i == anch1 || i == anch2) ? 1 : 0);
        w1_arr[i] = wt1[dm_bc7_getbits(lo, hi, &pos, nb)];
    }
    const uint8_t *wc_ptr = w1_arr;
    const uint8_t *wa_ptr = w1_arr;
    if (mi->ib2) {
        const uint8_t *wt2 = (mi->ib2 == 2) ? k_bc7_w2 : k_bc7_w3;
        for (int i = 0; i < 16; i++) {
            int nb = mi->ib2 - ((i == 0) ? 1 : 0);
            w2_arr[i] = wt2[dm_bc7_getbits(lo, hi, &pos, nb)];
        }
        if (isel) { wc_ptr = w2_arr; wa_ptr = w1_arr; }
        else { wc_ptr = w1_arr; wa_ptr = w2_arr; }
    }

#if defined(__aarch64__)
    uint8x16_t vwc = vld1q_u8(wc_ptr);
    uint8x16_t vwa = vld1q_u8(wa_ptr);
    uint8x16_t v64 = vdupq_n_u8(64);
    uint8x16_t vwc0 = vsubq_u8(v64, vwc);
    uint8x16_t vwa0 = vsubq_u8(v64, vwa);
    uint8x16_t vr0, vr1, vg0, vg1, vb0, vb1, va0, va1;
    if (mi->ns == 1) {
        vr0 = vdupq_n_u8(r0[0]); vr1 = vdupq_n_u8(r1[0]);
        vg0 = vdupq_n_u8(g0[0]); vg1 = vdupq_n_u8(g1[0]);
        vb0 = vdupq_n_u8(b0c[0]); vb1 = vdupq_n_u8(b1c[0]);
        va0 = vdupq_n_u8(a0[0]); va1 = vdupq_n_u8(a1[0]);
    } else {
        uint8x16_t vsub = vld1q_u8(sub);
        uint8_t tbl_rg[16] = { r0[0], r0[1], r0[2], 0, r1[0], r1[1], r1[2], 0, g0[0], g0[1], g0[2], 0, g1[0], g1[1], g1[2], 0 };
        uint8_t tbl_ba[16] = { b0c[0], b0c[1], b0c[2], 0, b1c[0], b1c[1], b1c[2], 0, a0[0], a0[1], a0[2], 255, a1[0], a1[1], a1[2], 255 };
        uint8x16_t trg = vld1q_u8(tbl_rg), tba = vld1q_u8(tbl_ba);
        vr0 = vqtbl1q_u8(trg, vsub);
        vr1 = vqtbl1q_u8(trg, vaddq_u8(vsub, vdupq_n_u8(4)));
        vg0 = vqtbl1q_u8(trg, vaddq_u8(vsub, vdupq_n_u8(8)));
        vg1 = vqtbl1q_u8(trg, vaddq_u8(vsub, vdupq_n_u8(12)));
        vb0 = vqtbl1q_u8(tba, vsub);
        vb1 = vqtbl1q_u8(tba, vaddq_u8(vsub, vdupq_n_u8(4)));
        va0 = vqtbl1q_u8(tba, vaddq_u8(vsub, vdupq_n_u8(8)));
        va1 = vqtbl1q_u8(tba, vaddq_u8(vsub, vdupq_n_u8(12)));
    }
    uint8x16_t cr = vcombine_u8(
        vrshrn_n_u16(vmlal_u8(vmull_u8(vget_low_u8(vwc0), vget_low_u8(vr0)), vget_low_u8(vwc), vget_low_u8(vr1)), 6),
        vrshrn_n_u16(vmlal_high_u8(vmull_high_u8(vwc0, vr0), vwc, vr1), 6));
    uint8x16_t cg = vcombine_u8(
        vrshrn_n_u16(vmlal_u8(vmull_u8(vget_low_u8(vwc0), vget_low_u8(vg0)), vget_low_u8(vwc), vget_low_u8(vg1)), 6),
        vrshrn_n_u16(vmlal_high_u8(vmull_high_u8(vwc0, vg0), vwc, vg1), 6));
    uint8x16_t cb = vcombine_u8(
        vrshrn_n_u16(vmlal_u8(vmull_u8(vget_low_u8(vwc0), vget_low_u8(vb0)), vget_low_u8(vwc), vget_low_u8(vb1)), 6),
        vrshrn_n_u16(vmlal_high_u8(vmull_high_u8(vwc0, vb0), vwc, vb1), 6));
    uint8x16_t ca = mi->ab ? vcombine_u8(
        vrshrn_n_u16(vmlal_u8(vmull_u8(vget_low_u8(vwa0), vget_low_u8(va0)), vget_low_u8(vwa), vget_low_u8(va1)), 6),
        vrshrn_n_u16(vmlal_high_u8(vmull_high_u8(vwa0, va0), vwa, va1), 6)) : vdupq_n_u8(255);
    if (rot == 1u) { uint8x16_t t = cr; cr = ca; ca = t; }
    else if (rot == 2u) { uint8x16_t t = cg; cg = ca; ca = t; }
    else if (rot == 3u) { uint8x16_t t = cb; cb = ca; ca = t; }
    uint8x16x4_t out = {{ cr, cg, cb, ca }};
    vst4q_u8(out_rgba, out);
#else
    for (int i = 0; i < 16; i++) {
        int s = sub[i];
        uint32_t wc = wc_ptr[i], wa = wa_ptr[i];
        uint8_t r = (uint8_t)(((64u - wc) * r0[s] + wc * r1[s] + 32u) >> 6);
        uint8_t g = (uint8_t)(((64u - wc) * g0[s] + wc * g1[s] + 32u) >> 6);
        uint8_t b = (uint8_t)(((64u - wc) * b0c[s] + wc * b1c[s] + 32u) >> 6);
        uint8_t a = mi->ab ? (uint8_t)(((64u - wa) * a0[s] + wa * a1[s] + 32u) >> 6) : 255u;
        if (rot == 1u) { uint8_t t = r; r = a; a = t; }
        else if (rot == 2u) { uint8_t t = g; g = a; a = t; }
        else if (rot == 3u) { uint8_t t = b; b = a; a = t; }
        out_rgba[i * 4 + 0] = r;
        out_rgba[i * 4 + 1] = g;
        out_rgba[i * 4 + 2] = b;
        out_rgba[i * 4 + 3] = a;
    }
#endif
}

void dm_fast_decode_bc7(uint8_t *dst_rgba, size_t dst_stride, const uint8_t *src_bc, uint32_t w, uint32_t h) {
    if (!dst_rgba || !src_bc || !w || !h || dst_stride < (size_t)w * 4u) return;
    uint32_t bw = (w + 3u) >> 2, bh = (h + 3u) >> 2;
    uint8_t blk_rgba[64];
    for (uint32_t by = 0; by < bh; by++) {
        uint32_t max_ty = (h - by * 4u < 4u) ? (h - by * 4u) : 4u;
        for (uint32_t bx = 0; bx < bw; bx++) {
            const uint8_t *blk = src_bc + ((size_t)by * bw + bx) * 16u;
            dm_bc7_decode_block(blk, blk_rgba);
            uint32_t max_tx = (w - bx * 4u < 4u) ? (w - bx * 4u) : 4u;
            size_t row_bytes = (size_t)max_tx * 4u;
            for (uint32_t ty = 0; ty < max_ty; ty++) {
                memcpy(dst_rgba + (size_t)(by * 4u + ty) * dst_stride + (size_t)bx * 16u,
                       blk_rgba + (size_t)ty * 16u, row_bytes);
            }
        }
    }
}

int dm_fast_decode_bc7_try(uint8_t *dst_rgba, size_t dst_stride, const uint8_t *src_bc, uint32_t w, uint32_t h) {
    if (!dst_rgba || !src_bc || !w || !h || dst_stride < (size_t)w * 4u) return 0;
    dm_fast_decode_bc7(dst_rgba, dst_stride, src_bc, w, h);
    return 1;
}

// --- I420 -> RGBA8 and I420 UV -> NV12 interleave (FEAT_SME2 SSVE + wide-NEON fallback) ---
static void dm_i420_to_rgba_rows(uint8_t *dst_rgba, size_t dst_stride,
                                 const uint8_t *y_plane, size_t y_stride,
                                 const uint8_t *u_plane, size_t u_stride,
                                 const uint8_t *v_plane, size_t v_stride,
                                 uint32_t width, uint32_t height, const int32_t coeffs[6]) {
    int Y = coeffs[0], RV = coeffs[1], GU = coeffs[2], GV = coeffs[3], BU = coeffs[4], y0 = coeffs[5];
#if defined(__aarch64__)
    int16x8_t v_y0 = vdupq_n_s16((int16_t)y0), v_128 = vdupq_n_s16(128);
    int32x4_t v_Y = vdupq_n_s32(Y), v_RV = vdupq_n_s32(RV), v_GU = vdupq_n_s32(GU), v_GV = vdupq_n_s32(GV);
    int32x4_t v_BU = vdupq_n_s32(BU), v_half = vdupq_n_s32(32768);
    uint8x16_t v_a = vdupq_n_u8(255);
#endif
    for (uint32_t y = 0; y < height; y++) {
        const uint8_t *py = y_plane + (size_t)y * y_stride;
        const uint8_t *pu = u_plane + (size_t)(y >> 1) * u_stride;
        const uint8_t *pv = v_plane + (size_t)(y >> 1) * v_stride;
        uint8_t *o = dst_rgba + (size_t)y * dst_stride;
        uint32_t x = 0;
#if defined(__aarch64__)
        for (; x + 16u <= width; x += 16u) {
            uint8x16_t yv = vld1q_u8(py + x);
            int16x8_t y_lo = vsubq_s16(vreinterpretq_s16_u16(vmovl_u8(vget_low_u8(yv))), v_y0);
            int16x8_t y_hi = vsubq_s16(vreinterpretq_s16_u16(vmovl_u8(vget_high_u8(yv))), v_y0);
            int32x4_t l0 = vmlaq_s32(v_half, vmovl_s16(vget_low_s16(y_lo)), v_Y);
            int32x4_t l1 = vmlaq_s32(v_half, vmovl_s16(vget_high_s16(y_lo)), v_Y);
            int32x4_t l2 = vmlaq_s32(v_half, vmovl_s16(vget_low_s16(y_hi)), v_Y);
            int32x4_t l3 = vmlaq_s32(v_half, vmovl_s16(vget_high_s16(y_hi)), v_Y);
            uint8x8_t u8 = vld1_u8(pu + (x >> 1));
            uint8x8_t v8 = vld1_u8(pv + (x >> 1));
            int16x8_t u16 = vsubq_s16(vreinterpretq_s16_u16(vmovl_u8(u8)), v_128);
            int16x8_t v16 = vsubq_s16(vreinterpretq_s16_u16(vmovl_u8(v8)), v_128);
            int32x4_t u_lo = vmovl_s16(vget_low_s16(u16)), u_hi = vmovl_s16(vget_high_s16(u16));
            int32x4_t v_lo = vmovl_s16(vget_low_s16(v16)), v_hi = vmovl_s16(vget_high_s16(v16));
            int32x4_t cr_lo = vmulq_s32(v_lo, v_RV), cr_hi = vmulq_s32(v_hi, v_RV);
            int32x4_t cg_lo = vnegq_s32(vmlaq_s32(vmulq_s32(u_lo, v_GU), v_lo, v_GV));
            int32x4_t cg_hi = vnegq_s32(vmlaq_s32(vmulq_s32(u_hi, v_GU), v_hi, v_GV));
            int32x4_t cb_lo = vmulq_s32(u_lo, v_BU), cb_hi = vmulq_s32(u_hi, v_BU);
            uint8x16_t r8 = vcombine_u8(
                vqmovn_u16(vcombine_u16(vqmovun_s32(vshrq_n_s32(vaddq_s32(l0, vzip1q_s32(cr_lo, cr_lo)), 16)),
                                        vqmovun_s32(vshrq_n_s32(vaddq_s32(l1, vzip2q_s32(cr_lo, cr_lo)), 16)))),
                vqmovn_u16(vcombine_u16(vqmovun_s32(vshrq_n_s32(vaddq_s32(l2, vzip1q_s32(cr_hi, cr_hi)), 16)),
                                        vqmovun_s32(vshrq_n_s32(vaddq_s32(l3, vzip2q_s32(cr_hi, cr_hi)), 16)))));
            uint8x16_t g8 = vcombine_u8(
                vqmovn_u16(vcombine_u16(vqmovun_s32(vshrq_n_s32(vaddq_s32(l0, vzip1q_s32(cg_lo, cg_lo)), 16)),
                                        vqmovun_s32(vshrq_n_s32(vaddq_s32(l1, vzip2q_s32(cg_lo, cg_lo)), 16)))),
                vqmovn_u16(vcombine_u16(vqmovun_s32(vshrq_n_s32(vaddq_s32(l2, vzip1q_s32(cg_hi, cg_hi)), 16)),
                                        vqmovun_s32(vshrq_n_s32(vaddq_s32(l3, vzip2q_s32(cg_hi, cg_hi)), 16)))));
            uint8x16_t b8 = vcombine_u8(
                vqmovn_u16(vcombine_u16(vqmovun_s32(vshrq_n_s32(vaddq_s32(l0, vzip1q_s32(cb_lo, cb_lo)), 16)),
                                        vqmovun_s32(vshrq_n_s32(vaddq_s32(l1, vzip2q_s32(cb_lo, cb_lo)), 16)))),
                vqmovn_u16(vcombine_u16(vqmovun_s32(vshrq_n_s32(vaddq_s32(l2, vzip1q_s32(cb_hi, cb_hi)), 16)),
                                        vqmovun_s32(vshrq_n_s32(vaddq_s32(l3, vzip2q_s32(cb_hi, cb_hi)), 16)))));
            uint8x16x4_t out = {{ r8, g8, b8, v_a }};
            vst4q_u8(o + (size_t)x * 4u, out);
        }
#endif
        for (; x < width; x++) {
            int l = ((int)py[x] - y0) * Y;
            int u = (int)pu[x >> 1] - 128, v = (int)pv[x >> 1] - 128;
            int r = (l + RV * v + 32768) >> 16;
            int g = (l - GU * u - GV * v + 32768) >> 16;
            int b = (l + BU * u + 32768) >> 16;
            o[(size_t)x * 4u + 0u] = (uint8_t)(r < 0 ? 0 : r > 255 ? 255 : r);
            o[(size_t)x * 4u + 1u] = (uint8_t)(g < 0 ? 0 : g > 255 ? 255 : g);
            o[(size_t)x * 4u + 2u] = (uint8_t)(b < 0 ? 0 : b > 255 ? 255 : b);
            o[(size_t)x * 4u + 3u] = 255u;
        }
    }
}

int dm_i420_to_rgba(uint8_t *dst_rgba, size_t dst_stride,
                    const uint8_t *y_plane, size_t y_stride,
                    const uint8_t *u_plane, size_t u_stride,
                    const uint8_t *v_plane, size_t v_stride,
                    uint32_t width, uint32_t height, const int32_t coeffs[6]) {
    if (!dst_rgba || !y_plane || !u_plane || !v_plane || !width || !height) return 0;
    if (dst_stride < (size_t)width * 4u || y_stride < (size_t)width) return 0;
    uint32_t cw = (width + 1u) >> 1;
    if (u_stride < (size_t)cw || v_stride < (size_t)cw) return 0;
    static const int32_t k_bt709_studio[6] = { 76309, 117489, 13975, 34925, 138438, 16 };
    const int32_t *c = coeffs ? coeffs : k_bt709_studio;
#if defined(__aarch64__)
    uint32_t w_vec = width & ~63u, h_vec = height & ~1u;
    if (w_vec >= 64u && h_vec >= 2u && (uint64_t)w_vec * h_vec >= 4096ull && dm_sme2_available()) {
        size_t dst_span = (size_t)(h_vec - 1u) * dst_stride + (size_t)w_vec * 4u;
        size_t y_span = (size_t)(h_vec - 1u) * y_stride + (size_t)w_vec;
        size_t u_span = (size_t)((h_vec >> 1) - 1u) * u_stride + (size_t)(w_vec >> 1);
        size_t v_span = (size_t)((h_vec >> 1) - 1u) * v_stride + (size_t)(w_vec >> 1);
        dm_pretouch_ro(y_plane, y_span);
        dm_pretouch_ro(u_plane, u_span);
        dm_pretouch_ro(v_plane, v_span);
        dm_pretouch_rw(dst_rgba, dst_span);
        if (dm_sme2_try_enter()) {
            const uint8_t *const planes[3] = { y_plane, u_plane, v_plane };
            const size_t strides[3] = { y_stride, u_stride, v_stride };
            dm_ssve_i420_to_rgba(dst_rgba, dst_stride, planes, strides, w_vec, h_vec, c);
            dm_sme2_leave();
            if (w_vec < width) {
                dm_i420_to_rgba_rows(dst_rgba + (size_t)w_vec * 4u, dst_stride,
                                     y_plane + w_vec, y_stride,
                                     u_plane + (w_vec >> 1), u_stride,
                                     v_plane + (w_vec >> 1), v_stride,
                                     width - w_vec, h_vec, c);
            }
            if (h_vec < height) {
                dm_i420_to_rgba_rows(dst_rgba + (size_t)h_vec * dst_stride, dst_stride,
                                     y_plane + (size_t)h_vec * y_stride, y_stride,
                                     u_plane + (size_t)(h_vec >> 1) * u_stride, u_stride,
                                     v_plane + (size_t)(h_vec >> 1) * v_stride, v_stride,
                                     width, height - h_vec, c);
            }
            return 1;
        }
    }
#endif
    dm_i420_to_rgba_rows(dst_rgba, dst_stride, y_plane, y_stride, u_plane, u_stride, v_plane, v_stride, width, height, c);
    return 1;
}

static void dm_neon_i420_uv_interleave(uint8_t *dst_uv, size_t dst_stride,
                                       const uint8_t *u_plane, size_t u_stride,
                                       const uint8_t *v_plane, size_t v_stride,
                                       uint32_t pairs_per_row, uint32_t nrows) {
    for (uint32_t y = 0; y < nrows; y++) {
        uint8_t *o = dst_uv + (size_t)y * dst_stride;
        const uint8_t *u = u_plane + (size_t)y * u_stride;
        const uint8_t *v = v_plane + (size_t)y * v_stride;
        uint32_t x = 0;
#if defined(__aarch64__)
        for (; x + 32u <= pairs_per_row; x += 32u) {
            uint8x16x2_t a = {{ vld1q_u8(u + x),        vld1q_u8(v + x) }};
            uint8x16x2_t b = {{ vld1q_u8(u + x + 16u),  vld1q_u8(v + x + 16u) }};
            vst2q_u8(o + (size_t)x * 2u, a);
            vst2q_u8(o + (size_t)(x + 16u) * 2u, b);
        }
        for (; x + 16u <= pairs_per_row; x += 16u) {
            uint8x16x2_t a = {{ vld1q_u8(u + x), vld1q_u8(v + x) }};
            vst2q_u8(o + (size_t)x * 2u, a);
        }
#endif
        for (; x < pairs_per_row; x++) {
            o[(size_t)x * 2u + 0u] = u[x];
            o[(size_t)x * 2u + 1u] = v[x];
        }
    }
}

int dm_i420_uv_interleave(uint8_t *dst_uv, size_t dst_stride,
                          const uint8_t *u_plane, size_t u_stride,
                          const uint8_t *v_plane, size_t v_stride,
                          uint32_t pairs_per_row, uint32_t nrows) {
    if (!dst_uv || !u_plane || !v_plane || !pairs_per_row || !nrows) return 0;
    if (dst_stride < (size_t)pairs_per_row * 2u || u_stride < (size_t)pairs_per_row || v_stride < (size_t)pairs_per_row) return 0;
#if defined(__aarch64__)
    if ((uint64_t)pairs_per_row * nrows >= 2048ull && dm_sme2_available()) {
        size_t d_span = (size_t)(nrows - 1u) * dst_stride + (size_t)pairs_per_row * 2u;
        size_t u_span = (size_t)(nrows - 1u) * u_stride + (size_t)pairs_per_row;
        size_t v_span = (size_t)(nrows - 1u) * v_stride + (size_t)pairs_per_row;
        dm_pretouch_ro(u_plane, u_span);
        dm_pretouch_ro(v_plane, v_span);
        dm_pretouch_rw(dst_uv, d_span);
        if (dm_sme2_try_enter()) {
            dm_ssve_i420_uv_interleave(dst_uv, dst_stride, u_plane, u_stride, v_plane, v_stride, pairs_per_row, nrows);
            dm_sme2_leave();
            return 1;
        }
    }
#endif
    dm_neon_i420_uv_interleave(dst_uv, dst_stride, u_plane, u_stride, v_plane, v_stride, pairs_per_row, nrows);
    return 1;
}

// --- NEON vectorized vertex attribute conversion (vconv_fill) ---
static inline float dm_vconv_uf_scalar(uint32_t v, int mbits) {
    uint32_t e = (v >> mbits) & 31u, m = v & ((1u << mbits) - 1u);
    uint32_t exp_norm = (e + 112u) + (e == 31u ? 112u : 0u);
    uint32_t bits_norm = (exp_norm << 23) | (m << (23 - mbits));
    uint32_t scale_bits = (uint32_t)(113 - mbits) << 23;
    float f_norm, f_scale;
    memcpy(&f_norm, &bits_norm, 4);
    memcpy(&f_scale, &scale_bits, 4);
    return e ? f_norm : (float)m * f_scale;
}

#if defined(__aarch64__)
static inline float32x4_t dm_vconv_uf11_neon(uint32x4_t v) {
    uint32x4_t e = vshrq_n_u32(v, 6);
    uint32x4_t m = vandq_u32(v, vdupq_n_u32(63u));
    uint32x4_t is_inf = vceqq_u32(e, vdupq_n_u32(31u));
    uint32x4_t exp_norm = vaddq_u32(vaddq_u32(e, vdupq_n_u32(112u)), vandq_u32(is_inf, vdupq_n_u32(112u)));
    uint32x4_t bits_norm = vorrq_u32(vshlq_n_u32(exp_norm, 23), vshlq_n_u32(m, 17));
    float32x4_t f_sub = vmulq_f32(vcvtq_f32_u32(m), vdupq_n_f32(0x1.0p-20f));
    return vbslq_f32(vtstq_u32(e, e), vreinterpretq_f32_u32(bits_norm), f_sub);
}

static inline float32x4_t dm_vconv_uf10_neon(uint32x4_t v) {
    uint32x4_t e = vshrq_n_u32(v, 5);
    uint32x4_t m = vandq_u32(v, vdupq_n_u32(31u));
    uint32x4_t is_inf = vceqq_u32(e, vdupq_n_u32(31u));
    uint32x4_t exp_norm = vaddq_u32(vaddq_u32(e, vdupq_n_u32(112u)), vandq_u32(is_inf, vdupq_n_u32(112u)));
    uint32x4_t bits_norm = vorrq_u32(vshlq_n_u32(exp_norm, 23), vshlq_n_u32(m, 18));
    float32x4_t f_sub = vmulq_f32(vcvtq_f32_u32(m), vdupq_n_f32(0x1.0p-19f));
    return vbslq_f32(vtstq_u32(e, e), vreinterpretq_f32_u32(bits_norm), f_sub);
}

static inline void dm_vconv_store4_f32(uint8_t *dst, uint32_t dst_stride, float32x4x4_t out) {
    if (dst_stride == 16u) {
        vst4q_f32((float *)(void *)dst, out);
    } else {
        float tmp[16];
        vst4q_f32(tmp, out);
        for (int k = 0; k < 4; k++) memcpy(dst + (size_t)k * dst_stride, tmp + k * 4, 16);
    }
}

static inline void dm_vconv_store4_u32(uint8_t *dst, uint32_t dst_stride, uint32x4x4_t out) {
    if (dst_stride == 16u) {
        vst4q_u32((uint32_t *)(void *)dst, out);
    } else {
        uint32_t tmp[16];
        vst4q_u32(tmp, out);
        for (int k = 0; k < 4; k++) memcpy(dst + (size_t)k * dst_stride, tmp + k * 4, 16);
    }
}

static inline uint32x4_t dm_vconv_load4_u32(const uint8_t *p, uint32_t stride) {
    if (stride == 4u) {
        uint32_t w[4];
        memcpy(w, p, 16);
        return vld1q_u32(w);
    }
    uint32_t w[4];
    for (int k = 0; k < 4; k++) memcpy(&w[k], p + (size_t)k * stride, 4);
    return vld1q_u32(w);
}
#endif

static inline int dm_vconv_int_info(uint32_t f, int *bits, int *sgn) {
    static const uint8_t T[256] = {
        [0x03] = 0x01, [0x04] = 0x21, [0x08] = 0x11, [0x09] = 0x31,
        [0x0F] = 0x02, [0x10] = 0x22, [0x14] = 0x12, [0x15] = 0x32,
        [0x1B] = 0x03, [0x1C] = 0x23, [0x20] = 0x13, [0x21] = 0x33,
        [0x27] = 0x04, [0x28] = 0x24, [0x2C] = 0x14, [0x2D] = 0x34,
    };
    unsigned e = f < 256u ? T[f] : 0u;
    if (!e) return 0;
    *bits = (e & 0x10u) ? 16 : 8;
    *sgn = (int)((e >> 5) & 1u);
    return (int)(e & 7u);
}

static inline int dm_vconv_i2f_info(uint32_t f, int *bits, int *sgn) {
    if (f < 0x51u || f > 0x68u) return 0;
    int idx = (int)(f - 0x51u) >> 1;
    *sgn = (int)((f - 0x51u) & 1u);
    *bits = 8 << (idx % 3);
    return idx / 3 + 1;
}

int dm_fast_vconv_fill_try(void *dst, const void *src, uint32_t count, uint32_t src_stride, uint32_t dst_stride, uint32_t fmt) {
    if (!dst || !src) return 0;
    if (dst_stride == 0u) dst_stride = 16u;
    if (dst_stride < 16u) return 0;
    if (count == 0u) return 1;

    uint8_t *d = (uint8_t *)dst;
    const uint8_t *p = (const uint8_t *)src;
    uint32_t i = 0;

    // 1. Packed 32-bit formats: R11G11B10F (0x3F), RGB9E5 (0x40), RGB10A2_{UNORM,UINT,SNORM,SINT,UI2F,I2F}
    if (fmt == 0x3Fu || fmt == 0x40u || fmt == 0x3Du || fmt == 0x3Eu ||
        fmt == 0x69u || fmt == 0x6Au || fmt == 0x6Bu || fmt == 0x6Cu) {
#if defined(__aarch64__)
        const float32x4_t vone = vdupq_n_f32(1.0f);
        const float32x4_t vneg1 = vdupq_n_f32(-1.0f);
        const float32x4_t v1023 = vdupq_n_f32(1023.0f);
        const float32x4_t v511 = vdupq_n_f32(511.0f);
        const float32x4_t v3 = vdupq_n_f32(3.0f);
        for (; i + 4u <= count; i += 4u, p += (size_t)src_stride * 4u, d += (size_t)dst_stride * 4u) {
            uint32x4_t w = dm_vconv_load4_u32(p, src_stride);
            if (fmt == 0x3Fu) {
                float32x4_t r = dm_vconv_uf11_neon(vandq_u32(w, vdupq_n_u32(0x7ffu)));
                float32x4_t g = dm_vconv_uf11_neon(vandq_u32(vshrq_n_u32(w, 11), vdupq_n_u32(0x7ffu)));
                float32x4_t b = dm_vconv_uf10_neon(vshrq_n_u32(w, 22));
                dm_vconv_store4_f32(d, dst_stride, (float32x4x4_t){{ r, g, b, vone }});
            } else if (fmt == 0x40u) {
                uint32x4_t e = vshrq_n_u32(w, 27);
                float32x4_t sc = vreinterpretq_f32_u32(vshlq_n_u32(vaddq_u32(e, vdupq_n_u32(103u)), 23));
                float32x4_t r = vmulq_f32(vcvtq_f32_u32(vandq_u32(w, vdupq_n_u32(0x1ffu))), sc);
                float32x4_t g = vmulq_f32(vcvtq_f32_u32(vandq_u32(vshrq_n_u32(w, 9), vdupq_n_u32(0x1ffu))), sc);
                float32x4_t b = vmulq_f32(vcvtq_f32_u32(vandq_u32(vshrq_n_u32(w, 18), vdupq_n_u32(0x1ffu))), sc);
                dm_vconv_store4_f32(d, dst_stride, (float32x4x4_t){{ r, g, b, vone }});
            } else if (fmt == 0x3Du || fmt == 0x3Eu || fmt == 0x6Bu) {
                uint32x4_t ur = vandq_u32(w, vdupq_n_u32(0x3ffu));
                uint32x4_t ug = vandq_u32(vshrq_n_u32(w, 10), vdupq_n_u32(0x3ffu));
                uint32x4_t ub = vandq_u32(vshrq_n_u32(w, 20), vdupq_n_u32(0x3ffu));
                uint32x4_t ua = vshrq_n_u32(w, 30);
                if (fmt == 0x3Eu) {
                    dm_vconv_store4_u32(d, dst_stride, (uint32x4x4_t){{ ur, ug, ub, ua }});
                } else if (fmt == 0x6Bu) {
                    dm_vconv_store4_f32(d, dst_stride, (float32x4x4_t){{
                        vcvtq_f32_u32(ur), vcvtq_f32_u32(ug), vcvtq_f32_u32(ub), vcvtq_f32_u32(ua) }});
                } else {
                    dm_vconv_store4_f32(d, dst_stride, (float32x4x4_t){{
                        vdivq_f32(vcvtq_f32_u32(ur), v1023), vdivq_f32(vcvtq_f32_u32(ug), v1023),
                        vdivq_f32(vcvtq_f32_u32(ub), v1023), vdivq_f32(vcvtq_f32_u32(ua), v3) }});
                }
            } else {
                int32x4_t sw = vreinterpretq_s32_u32(w);
                int32x4_t sr = vshrq_n_s32(vshlq_n_s32(sw, 22), 22);
                int32x4_t sg = vshrq_n_s32(vshlq_n_s32(sw, 12), 22);
                int32x4_t sb = vshrq_n_s32(vshlq_n_s32(sw, 2), 22);
                int32x4_t sa = vshrq_n_s32(sw, 30);
                if (fmt == 0x6Au) {
                    dm_vconv_store4_u32(d, dst_stride, (uint32x4x4_t){{
                        vreinterpretq_u32_s32(sr), vreinterpretq_u32_s32(sg),
                        vreinterpretq_u32_s32(sb), vreinterpretq_u32_s32(sa) }});
                } else if (fmt == 0x6Cu) {
                    dm_vconv_store4_f32(d, dst_stride, (float32x4x4_t){{
                        vcvtq_f32_s32(sr), vcvtq_f32_s32(sg), vcvtq_f32_s32(sb), vcvtq_f32_s32(sa) }});
                } else {
                    dm_vconv_store4_f32(d, dst_stride, (float32x4x4_t){{
                        vmaxq_f32(vdivq_f32(vcvtq_f32_s32(sr), v511), vneg1),
                        vmaxq_f32(vdivq_f32(vcvtq_f32_s32(sg), v511), vneg1),
                        vmaxq_f32(vdivq_f32(vcvtq_f32_s32(sb), v511), vneg1),
                        vmaxq_f32(vcvtq_f32_s32(sa), vneg1) }});
                }
            }
        }
#endif
        for (; i < count; i++, p += src_stride, d += dst_stride) {
            uint32_t w;
            memcpy(&w, p, 4);
            if (fmt == 0x3Fu) {
                float o[4] = {
                    dm_vconv_uf_scalar(w & 0x7ffu, 6),
                    dm_vconv_uf_scalar((w >> 11) & 0x7ffu, 6),
                    dm_vconv_uf_scalar(w >> 22, 5), 1.0f };
                memcpy(d, o, 16);
            } else if (fmt == 0x40u) {
                uint32_t e = w >> 27;
                uint32_t sc_bits = (e + 103u) << 23;
                float sc;
                memcpy(&sc, &sc_bits, 4);
                float o[4] = { (float)(w & 0x1ffu) * sc, (float)((w >> 9) & 0x1ffu) * sc,
                               (float)((w >> 18) & 0x1ffu) * sc, 1.0f };
                memcpy(d, o, 16);
            } else if (fmt == 0x3Eu) {
                uint32_t o[4] = { w & 0x3ffu, (w >> 10) & 0x3ffu, (w >> 20) & 0x3ffu, w >> 30 };
                memcpy(d, o, 16);
            } else if (fmt == 0x6Au) {
                int32_t sw = (int32_t)w;
                int32_t o[4] = { (sw << 22) >> 22, (sw << 12) >> 22, (sw << 2) >> 22, sw >> 30 };
                memcpy(d, o, 16);
            } else if (fmt == 0x3Du) {
                float o[4] = { (float)(w & 0x3ffu) / 1023.0f, (float)((w >> 10) & 0x3ffu) / 1023.0f,
                               (float)((w >> 20) & 0x3ffu) / 1023.0f, (float)(w >> 30) / 3.0f };
                memcpy(d, o, 16);
            } else if (fmt == 0x69u) {
                int32_t sw = (int32_t)w;
                float o[4] = { fmaxf((float)((sw << 22) >> 22) / 511.0f, -1.0f),
                               fmaxf((float)((sw << 12) >> 22) / 511.0f, -1.0f),
                               fmaxf((float)((sw << 2) >> 22) / 511.0f, -1.0f),
                               fmaxf((float)(sw >> 30), -1.0f) };
                memcpy(d, o, 16);
            } else if (fmt == 0x6Bu) {
                float o[4] = { (float)(w & 0x3ffu), (float)((w >> 10) & 0x3ffu),
                               (float)((w >> 20) & 0x3ffu), (float)(w >> 30) };
                memcpy(d, o, 16);
            } else {
                int32_t sw = (int32_t)w;
                float o[4] = { (float)((sw << 22) >> 22), (float)((sw << 12) >> 22),
                               (float)((sw << 2) >> 22), (float)(sw >> 30) };
                memcpy(d, o, 16);
            }
        }
        return 1;
    }

    // 2. FP16 formats: R16F (0x05), RG16F (0x11), RGB16F (0x1D), RGBA16F (0x29)
    if (fmt == 0x05u || fmt == 0x11u || fmt == 0x1Du || fmt == 0x29u) {
        int nc = (fmt == 0x05u) ? 1 : (fmt == 0x11u) ? 2 : (fmt == 0x1Du) ? 3 : 4;
#if defined(__aarch64__)
        const float32x4_t vzero = vdupq_n_f32(0.0f);
        const float32x4_t vone = vdupq_n_f32(1.0f);
        for (; i + 4u <= count; i += 4u, p += (size_t)src_stride * 4u, d += (size_t)dst_stride * 4u) {
            uint16_t h[4][4] = {{0}};
            for (int k = 0; k < 4; k++) {
                const uint8_t *pk = p + (size_t)k * src_stride;
                for (int c = 0; c < nc; c++) memcpy(&h[c][k], pk + 2 * c, 2);
            }
            float32x4_t c0 = vcvt_f32_f16(vreinterpret_f16_u16(vld1_u16(h[0])));
            float32x4_t c1 = (nc > 1) ? vcvt_f32_f16(vreinterpret_f16_u16(vld1_u16(h[1]))) : vzero;
            float32x4_t c2 = (nc > 2) ? vcvt_f32_f16(vreinterpret_f16_u16(vld1_u16(h[2]))) : vzero;
            float32x4_t c3 = (nc > 3) ? vcvt_f32_f16(vreinterpret_f16_u16(vld1_u16(h[3]))) : vone;
            dm_vconv_store4_f32(d, dst_stride, (float32x4x4_t){{ c0, c1, c2, c3 }});
        }
#endif
        for (; i < count; i++, p += src_stride, d += dst_stride) {
            float o[4] = { 0.0f, 0.0f, 0.0f, 1.0f };
            for (int c = 0; c < nc; c++) {
                uint16_t h;
                memcpy(&h, p + 2 * c, 2);
                o[c] = dm_w63_f16_to_f32(h);
            }
            memcpy(d, o, 16);
        }
        return 1;
    }

    // 3. 8/16-bit integer widening (UINT/SINT -> u32/s32 register bits, missing = 0,0,0,1)
    int ib = 0, is = 0;
    int nc = dm_vconv_int_info(fmt, &ib, &is);
    if (nc > 0) {
#if defined(__aarch64__)
        const uint32x4_t vzero = vdupq_n_u32(0u);
        const uint32x4_t vone = vdupq_n_u32(1u);
        for (; i + 4u <= count; i += 4u, p += (size_t)src_stride * 4u, d += (size_t)dst_stride * 4u) {
            uint32x4_t ch[4] = { vzero, vzero, vzero, vone };
            if (ib == 8) {
                uint8_t b[4][8] = {{0}};
                for (int k = 0; k < 4; k++) {
                    const uint8_t *pk = p + (size_t)k * src_stride;
                    for (int c = 0; c < nc; c++) b[c][k] = pk[c];
                }
                for (int c = 0; c < nc; c++) {
                    if (is) ch[c] = vreinterpretq_u32_s32(vmovl_s16(vget_low_s16(vmovl_s8(vreinterpret_s8_u8(vld1_u8(b[c]))))));
                    else ch[c] = vmovl_u16(vget_low_u16(vmovl_u8(vld1_u8(b[c]))));
                }
            } else {
                uint16_t h[4][4] = {{0}};
                for (int k = 0; k < 4; k++) {
                    const uint8_t *pk = p + (size_t)k * src_stride;
                    for (int c = 0; c < nc; c++) memcpy(&h[c][k], pk + 2 * c, 2);
                }
                for (int c = 0; c < nc; c++) {
                    if (is) ch[c] = vreinterpretq_u32_s32(vmovl_s16(vreinterpret_s16_u16(vld1_u16(h[c]))));
                    else ch[c] = vmovl_u16(vld1_u16(h[c]));
                }
            }
            dm_vconv_store4_u32(d, dst_stride, (uint32x4x4_t){{ ch[0], ch[1], ch[2], ch[3] }});
        }
#endif
        for (; i < count; i++, p += src_stride, d += dst_stride) {
            uint32_t u[4] = { 0u, 0u, 0u, 1u };
            for (int c = 0; c < nc; c++) {
                if (ib == 8) u[c] = is ? (uint32_t)(int32_t)(int8_t)p[c] : (uint32_t)p[c];
                else { uint16_t h; memcpy(&h, p + 2 * c, 2); u[c] = is ? (uint32_t)(int32_t)(int16_t)h : (uint32_t)h; }
            }
            memcpy(d, u, 16);
        }
        return 1;
    }

    // 4. 8/16/32-bit integer-read-as-float (*_UI2F / *_I2F: 0x51..0x68)
    nc = dm_vconv_i2f_info(fmt, &ib, &is);
    if (nc > 0) {
#if defined(__aarch64__)
        const float32x4_t vzero = vdupq_n_f32(0.0f);
        const float32x4_t vone = vdupq_n_f32(1.0f);
        for (; i + 4u <= count; i += 4u, p += (size_t)src_stride * 4u, d += (size_t)dst_stride * 4u) {
            float32x4_t ch[4] = { vzero, vzero, vzero, vone };
            if (ib == 8) {
                uint8_t b[4][8] = {{0}};
                for (int k = 0; k < 4; k++) {
                    const uint8_t *pk = p + (size_t)k * src_stride;
                    for (int c = 0; c < nc; c++) b[c][k] = pk[c];
                }
                for (int c = 0; c < nc; c++) {
                    if (is) ch[c] = vcvtq_f32_s32(vmovl_s16(vget_low_s16(vmovl_s8(vreinterpret_s8_u8(vld1_u8(b[c]))))));
                    else ch[c] = vcvtq_f32_u32(vmovl_u16(vget_low_u16(vmovl_u8(vld1_u8(b[c])))));
                }
            } else if (ib == 16) {
                uint16_t h[4][4] = {{0}};
                for (int k = 0; k < 4; k++) {
                    const uint8_t *pk = p + (size_t)k * src_stride;
                    for (int c = 0; c < nc; c++) memcpy(&h[c][k], pk + 2 * c, 2);
                }
                for (int c = 0; c < nc; c++) {
                    if (is) ch[c] = vcvtq_f32_s32(vmovl_s16(vreinterpret_s16_u16(vld1_u16(h[c]))));
                    else ch[c] = vcvtq_f32_u32(vmovl_u16(vld1_u16(h[c])));
                }
            } else {
                uint32_t w[4][4] = {{0}};
                for (int k = 0; k < 4; k++) {
                    const uint8_t *pk = p + (size_t)k * src_stride;
                    for (int c = 0; c < nc; c++) memcpy(&w[c][k], pk + 4 * c, 4);
                }
                for (int c = 0; c < nc; c++) {
                    if (is) ch[c] = vcvtq_f32_s32(vreinterpretq_s32_u32(vld1q_u32(w[c])));
                    else ch[c] = vcvtq_f32_u32(vld1q_u32(w[c]));
                }
            }
            dm_vconv_store4_f32(d, dst_stride, (float32x4x4_t){{ ch[0], ch[1], ch[2], ch[3] }});
        }
#endif
        for (; i < count; i++, p += src_stride, d += dst_stride) {
            float o[4] = { 0.0f, 0.0f, 0.0f, 1.0f };
            for (int c = 0; c < nc; c++) {
                if (ib == 8) o[c] = is ? (float)(int8_t)p[c] : (float)p[c];
                else if (ib == 16) { uint16_t h; memcpy(&h, p + 2 * c, 2); o[c] = is ? (float)(int16_t)h : (float)h; }
                else { uint32_t w; memcpy(&w, p + 4 * c, 4); o[c] = is ? (float)(int32_t)w : (float)w; }
            }
            memcpy(d, o, 16);
        }
        return 1;
    }

    // 5. 8/16-bit UNORM / SNORM + BGRA8_UNORM (0x9A) + R32F/RG32F/RGB32F
    int is_norm = 0, is_bgra = 0, is_f32 = 0;
    switch (fmt) {
        case 0x01u: nc = 1; ib = 8;  is = 0; is_norm = 1; break;
        case 0x0Du: nc = 2; ib = 8;  is = 0; is_norm = 1; break;
        case 0x19u: nc = 3; ib = 8;  is = 0; is_norm = 1; break;
        case 0x25u: nc = 4; ib = 8;  is = 0; is_norm = 1; break;
        case 0x02u: nc = 1; ib = 8;  is = 1; is_norm = 1; break;
        case 0x0Eu: nc = 2; ib = 8;  is = 1; is_norm = 1; break;
        case 0x1Au: nc = 3; ib = 8;  is = 1; is_norm = 1; break;
        case 0x26u: nc = 4; ib = 8;  is = 1; is_norm = 1; break;
        case 0x06u: nc = 1; ib = 16; is = 0; is_norm = 1; break;
        case 0x12u: nc = 2; ib = 16; is = 0; is_norm = 1; break;
        case 0x1Eu: nc = 3; ib = 16; is = 0; is_norm = 1; break;
        case 0x2Au: nc = 4; ib = 16; is = 0; is_norm = 1; break;
        case 0x07u: nc = 1; ib = 16; is = 1; is_norm = 1; break;
        case 0x13u: nc = 2; ib = 16; is = 1; is_norm = 1; break;
        case 0x1Fu: nc = 3; ib = 16; is = 1; is_norm = 1; break;
        case 0x2Bu: nc = 4; ib = 16; is = 1; is_norm = 1; break;
        case 0x9Au: nc = 4; ib = 8;  is = 0; is_norm = 1; is_bgra = 1; break;
        case 0x0Au: nc = 1; is_f32 = 1; break;
        case 0x16u: nc = 2; is_f32 = 1; break;
        case 0x22u: nc = 3; is_f32 = 1; break;
        default: return 0;
    }

    if (is_f32) {
#if defined(__aarch64__)
        const float32x4_t vzero = vdupq_n_f32(0.0f);
        const float32x4_t vone = vdupq_n_f32(1.0f);
        for (; i + 4u <= count; i += 4u, p += (size_t)src_stride * 4u, d += (size_t)dst_stride * 4u) {
            float f[4][4] = {{0}};
            for (int k = 0; k < 4; k++) {
                const uint8_t *pk = p + (size_t)k * src_stride;
                for (int c = 0; c < nc; c++) memcpy(&f[c][k], pk + 4 * c, 4);
            }
            float32x4_t c0 = vld1q_f32(f[0]);
            float32x4_t c1 = (nc > 1) ? vld1q_f32(f[1]) : vzero;
            float32x4_t c2 = (nc > 2) ? vld1q_f32(f[2]) : vzero;
            dm_vconv_store4_f32(d, dst_stride, (float32x4x4_t){{ c0, c1, c2, vone }});
        }
#endif
        for (; i < count; i++, p += src_stride, d += dst_stride) {
            float o[4] = { 0.0f, 0.0f, 0.0f, 1.0f };
            for (int c = 0; c < nc; c++) memcpy(&o[c], p + 4 * c, 4);
            memcpy(d, o, 16);
        }
        return 1;
    }

    if (is_norm) {
        const float denom = (ib == 8) ? (is ? 127.0f : 255.0f) : (is ? 32767.0f : 65535.0f);
#if defined(__aarch64__)
        const float32x4_t vzero = vdupq_n_f32(0.0f);
        const float32x4_t vone = vdupq_n_f32(1.0f);
        const float32x4_t vneg1 = vdupq_n_f32(-1.0f);
        const float32x4_t vden = vdupq_n_f32(denom);
        for (; i + 4u <= count; i += 4u, p += (size_t)src_stride * 4u, d += (size_t)dst_stride * 4u) {
            float32x4_t ch[4] = { vzero, vzero, vzero, vone };
            if (ib == 8) {
                uint8_t b[4][8] = {{0}};
                for (int k = 0; k < 4; k++) {
                    const uint8_t *pk = p + (size_t)k * src_stride;
                    if (is_bgra) {
                        b[0][k] = pk[2]; b[1][k] = pk[1]; b[2][k] = pk[0]; b[3][k] = pk[3];
                    } else {
                        for (int c = 0; c < nc; c++) b[c][k] = pk[c];
                    }
                }
                for (int c = 0; c < nc; c++) {
                    if (is) {
                        float32x4_t f = vcvtq_f32_s32(vmovl_s16(vget_low_s16(vmovl_s8(vreinterpret_s8_u8(vld1_u8(b[c]))))));
                        ch[c] = vmaxq_f32(vdivq_f32(f, vden), vneg1);
                    } else {
                        float32x4_t f = vcvtq_f32_u32(vmovl_u16(vget_low_u16(vmovl_u8(vld1_u8(b[c])))));
                        ch[c] = vdivq_f32(f, vden);
                    }
                }
            } else {
                uint16_t h[4][4] = {{0}};
                for (int k = 0; k < 4; k++) {
                    const uint8_t *pk = p + (size_t)k * src_stride;
                    for (int c = 0; c < nc; c++) memcpy(&h[c][k], pk + 2 * c, 2);
                }
                for (int c = 0; c < nc; c++) {
                    if (is) {
                        float32x4_t f = vcvtq_f32_s32(vmovl_s16(vreinterpret_s16_u16(vld1_u16(h[c]))));
                        ch[c] = vmaxq_f32(vdivq_f32(f, vden), vneg1);
                    } else {
                        float32x4_t f = vcvtq_f32_u32(vmovl_u16(vld1_u16(h[c])));
                        ch[c] = vdivq_f32(f, vden);
                    }
                }
            }
            dm_vconv_store4_f32(d, dst_stride, (float32x4x4_t){{ ch[0], ch[1], ch[2], ch[3] }});
        }
#endif
        for (; i < count; i++, p += src_stride, d += dst_stride) {
            float o[4] = { 0.0f, 0.0f, 0.0f, 1.0f };
            if (is_bgra) {
                o[0] = (float)p[2] / 255.0f; o[1] = (float)p[1] / 255.0f;
                o[2] = (float)p[0] / 255.0f; o[3] = (float)p[3] / 255.0f;
            } else if (ib == 8) {
                for (int c = 0; c < nc; c++) o[c] = is ? fmaxf((float)(int8_t)p[c] / 127.0f, -1.0f) : ((float)p[c] / 255.0f);
            } else {
                for (int c = 0; c < nc; c++) {
                    uint16_t h; memcpy(&h, p + 2 * c, 2);
                    o[c] = is ? fmaxf((float)(int16_t)h / 32767.0f, -1.0f) : ((float)h / 65535.0f);
                }
            }
            memcpy(d, o, 16);
        }
        return 1;
    }
    return 0;
}

// --- NEON 3-component RGB -> 4-component RGBA expand & RGBA -> RGB pack ---
int dm_fast_rgb3_expand_alpha_try(void *dst, const void *src, size_t pixels, uint32_t bpc, uint32_t alpha_bits) {
    if (!dst || !src || (bpc != 1u && bpc != 2u && bpc != 4u)) return 0;
    if (pixels == 0u) return 1;
    uint8_t *d8 = (uint8_t *)dst;
    const uint8_t *s8 = (const uint8_t *)src;
    const size_t sbytes = pixels * 3u * (size_t)bpc;
    const size_t dbytes = pixels * 4u * (size_t)bpc;
    int overlap = (d8 < s8 + sbytes) && (s8 < d8 + dbytes);
    // Backward in-place expansion is only non-clobbering when dst >= src (d8 + 4*bpc*x >= s8 + 3*bpc*x for all x).
    if (overlap && d8 < s8) return 0;

    if (bpc == 1u) {
        uint8_t a = (uint8_t)alpha_bits;
        if (overlap) {
            size_t x = pixels;
#if defined(__aarch64__)
            uint8x16_t va = vdupq_n_u8(a);
            while (x >= 16u) {
                x -= 16u;
                uint8x16x3_t s = vld3q_u8(s8 + 3u * x);
                uint8x16x4_t d = {{ s.val[0], s.val[1], s.val[2], va }};
                vst4q_u8(d8 + 4u * x, d);
            }
#endif
            while (x-- > 0u) {
                uint8_t c0 = s8[3u * x], c1 = s8[3u * x + 1u], c2 = s8[3u * x + 2u];
                d8[4u * x] = c0; d8[4u * x + 1u] = c1; d8[4u * x + 2u] = c2; d8[4u * x + 3u] = a;
            }
        } else {
            size_t x = 0;
#if defined(__aarch64__)
            uint8x16_t va = vdupq_n_u8(a);
            for (; x + 32u <= pixels; x += 32u) {
                uint8x16x3_t s0 = vld3q_u8(s8 + 3u * x);
                uint8x16x3_t s1 = vld3q_u8(s8 + 3u * (x + 16u));
                vst4q_u8(d8 + 4u * x,          ((uint8x16x4_t){{ s0.val[0], s0.val[1], s0.val[2], va }}));
                vst4q_u8(d8 + 4u * (x + 16u),  ((uint8x16x4_t){{ s1.val[0], s1.val[1], s1.val[2], va }}));
            }
            for (; x + 16u <= pixels; x += 16u) {
                uint8x16x3_t s0 = vld3q_u8(s8 + 3u * x);
                vst4q_u8(d8 + 4u * x, ((uint8x16x4_t){{ s0.val[0], s0.val[1], s0.val[2], va }}));
            }
#endif
            for (; x < pixels; x++) {
                d8[4u * x] = s8[3u * x]; d8[4u * x + 1u] = s8[3u * x + 1u];
                d8[4u * x + 2u] = s8[3u * x + 2u]; d8[4u * x + 3u] = a;
            }
        }
        return 1;
    }
    if (bpc == 2u) {
        uint16_t a = (uint16_t)alpha_bits;
        if (overlap) {
            size_t x = pixels;
#if defined(__aarch64__)
            uint16x8_t va = vdupq_n_u16(a);
            while (x >= 8u) {
                x -= 8u;
                uint16x8x3_t s = vld3q_u16((const uint16_t *)(const void *)(s8 + 6u * x));
                uint16x8x4_t d = {{ s.val[0], s.val[1], s.val[2], va }};
                vst4q_u16((uint16_t *)(void *)(d8 + 8u * x), d);
            }
#endif
            while (x-- > 0u) {
                uint16_t c[4];
                memcpy(c, s8 + 6u * x, 6); c[3] = a;
                memcpy(d8 + 8u * x, c, 8);
            }
        } else {
            size_t x = 0;
#if defined(__aarch64__)
            uint16x8_t va = vdupq_n_u16(a);
            for (; x + 16u <= pixels; x += 16u) {
                uint16x8x3_t s0 = vld3q_u16((const uint16_t *)(const void *)(s8 + 6u * x));
                uint16x8x3_t s1 = vld3q_u16((const uint16_t *)(const void *)(s8 + 6u * (x + 8u)));
                vst4q_u16((uint16_t *)(void *)(d8 + 8u * x),         ((uint16x8x4_t){{ s0.val[0], s0.val[1], s0.val[2], va }}));
                vst4q_u16((uint16_t *)(void *)(d8 + 8u * (x + 8u)),  ((uint16x8x4_t){{ s1.val[0], s1.val[1], s1.val[2], va }}));
            }
            for (; x + 8u <= pixels; x += 8u) {
                uint16x8x3_t s0 = vld3q_u16((const uint16_t *)(const void *)(s8 + 6u * x));
                vst4q_u16((uint16_t *)(void *)(d8 + 8u * x), ((uint16x8x4_t){{ s0.val[0], s0.val[1], s0.val[2], va }}));
            }
#endif
            for (; x < pixels; x++) {
                uint16_t c[4];
                memcpy(c, s8 + 6u * x, 6); c[3] = a;
                memcpy(d8 + 8u * x, c, 8);
            }
        }
        return 1;
    }
    // bpc == 4u
    uint32_t a = alpha_bits;
    if (overlap) {
        size_t x = pixels;
#if defined(__aarch64__)
        uint32x4_t va = vdupq_n_u32(a);
        while (x >= 4u) {
            x -= 4u;
            uint32x4x3_t s = vld3q_u32((const uint32_t *)(const void *)(s8 + 12u * x));
            uint32x4x4_t d = {{ s.val[0], s.val[1], s.val[2], va }};
            vst4q_u32((uint32_t *)(void *)(d8 + 16u * x), d);
        }
#endif
        while (x-- > 0u) {
            uint32_t c[4];
            memcpy(c, s8 + 12u * x, 12); c[3] = a;
            memcpy(d8 + 16u * x, c, 16);
        }
    } else {
        size_t x = 0;
#if defined(__aarch64__)
        uint32x4_t va = vdupq_n_u32(a);
        for (; x + 8u <= pixels; x += 8u) {
            uint32x4x3_t s0 = vld3q_u32((const uint32_t *)(const void *)(s8 + 12u * x));
            uint32x4x3_t s1 = vld3q_u32((const uint32_t *)(const void *)(s8 + 12u * (x + 4u)));
            vst4q_u32((uint32_t *)(void *)(d8 + 16u * x),         ((uint32x4x4_t){{ s0.val[0], s0.val[1], s0.val[2], va }}));
            vst4q_u32((uint32_t *)(void *)(d8 + 16u * (x + 4u)),  ((uint32x4x4_t){{ s1.val[0], s1.val[1], s1.val[2], va }}));
        }
        for (; x + 4u <= pixels; x += 4u) {
            uint32x4x3_t s0 = vld3q_u32((const uint32_t *)(const void *)(s8 + 12u * x));
            vst4q_u32((uint32_t *)(void *)(d8 + 16u * x), ((uint32x4x4_t){{ s0.val[0], s0.val[1], s0.val[2], va }}));
        }
#endif
        for (; x < pixels; x++) {
            uint32_t c[4];
            memcpy(c, s8 + 12u * x, 12); c[3] = a;
            memcpy(d8 + 16u * x, c, 16);
        }
    }
    return 1;
}

int dm_fast_rgb3_pack_try(void *dst, const void *src, size_t pixels, uint32_t bpc) {
    if (bpc != 1u && bpc != 2u && bpc != 4u) return 0;
    uint32_t alpha_bits = (bpc == 1u) ? 0xFFu : (bpc == 2u) ? 0xFFFFu : 0x3F800000u;
    return dm_fast_rgb3_expand_alpha_try(dst, src, pixels, bpc, alpha_bits);
}

int dm_fast_rgba4_to_rgb3_try(void *dst, const void *src, size_t pixels, uint32_t bpc) {
    if (!dst || !src || (bpc != 1u && bpc != 2u && bpc != 4u)) return 0;
    if (pixels == 0u) return 1;
    uint8_t *d8 = (uint8_t *)dst;
    const uint8_t *s8 = (const uint8_t *)src;
    size_t x = 0;
    if (bpc == 1u) {
#if defined(__aarch64__)
        for (; x + 16u <= pixels; x += 16u) {
            uint8x16x4_t s = vld4q_u8(s8 + 4u * x);
            vst3q_u8(d8 + 3u * x, ((uint8x16x3_t){{ s.val[0], s.val[1], s.val[2] }}));
        }
#endif
        for (; x < pixels; x++) {
            d8[3u * x] = s8[4u * x]; d8[3u * x + 1u] = s8[4u * x + 1u]; d8[3u * x + 2u] = s8[4u * x + 2u];
        }
        return 1;
    }
    if (bpc == 2u) {
#if defined(__aarch64__)
        for (; x + 8u <= pixels; x += 8u) {
            uint16x8x4_t s = vld4q_u16((const uint16_t *)(const void *)(s8 + 8u * x));
            vst3q_u16((uint16_t *)(void *)(d8 + 6u * x), ((uint16x8x3_t){{ s.val[0], s.val[1], s.val[2] }}));
        }
#endif
        for (; x < pixels; x++) memcpy(d8 + 6u * x, s8 + 8u * x, 6);
        return 1;
    }
#if defined(__aarch64__)
    for (; x + 4u <= pixels; x += 4u) {
        uint32x4x4_t s = vld4q_u32((const uint32_t *)(const void *)(s8 + 16u * x));
        vst3q_u32((uint32_t *)(void *)(d8 + 12u * x), ((uint32x4x3_t){{ s.val[0], s.val[1], s.val[2] }}));
    }
#endif
    for (; x < pixels; x++) memcpy(d8 + 12u * x, s8 + 16u * x, 12);
    return 1;
}
