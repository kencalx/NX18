//     (x%64/32)·256 + (y%8/2)·64 + (x%32/16)·32 + (y%2)·16 + x%16
// Tegra X1 block-linear layout (public descriptions: deko3d / Ryujinx BlockLinearLayout):
//   GOB = 64 bytes × 8 rows = 512 bytes; offset of (x byte, y row) within a GOB =
//     (x%64/32)·256 + (y%8/2)·64 + (x%32/16)·32 + (y%2)·16 + x%16
//   The Switch 2 (NVN2) orders a GOB's 16-byte pieces otherwise: (x%64/32)·256 + (y%8/4)·128 + (x%32/16)·64 + (y%4/2)·32 + (y%2)·16 + x%16 (nvn_gob_switch2)
//   block = 1 GOB wide × 2^tileH GOBs high × 2^tileD GOBs deep, ordered y first then z within a block; blocks fill the level in x → y → z row-major order.
// Level / layer start offsets and the actual block height and block depth of this level come from nvn_tex.c; here we only do intra-level addressing and copying.
#include "nvn_deswizzle.h"
#include <string.h>

#if defined(__aarch64__) && defined(__APPLE__)
#include <sys/mman.h>
#include <unistd.h>
#endif

#if defined(__aarch64__)
// Weak fallbacks so standalone texture unit tests (e.g., dm/gfx/tex/tests/t_tex) link without dm_copy.c / dm_copy_ssve.S;
// overridden at link time by strong SME2 definitions in dm_copy.c and dm_copy_ssve.S in full host / GFX builds.
__attribute__((weak)) int dm_sme2_try_enter(void) { return 0; }
__attribute__((weak)) void dm_sme2_leave(void) {}
__attribute__((weak)) void dm_ssve_deswizzle_gobs(uint8_t *dst_row0, size_t pitch,
                                                   const uint8_t *gob_src, size_t num_gobs_x,
                                                   size_t gob_stride) {
    (void)dst_row0; (void)pitch; (void)gob_src; (void)num_gobs_x; (void)gob_stride;
}
__attribute__((weak)) void dm_ssve_deswizzle_gobs_sw2(uint8_t *dst_row0, size_t pitch,
                                                       const uint8_t *gob_src, size_t num_gobs_x,
                                                       size_t gob_stride) {
    (void)dst_row0; (void)pitch; (void)gob_src; (void)num_gobs_x; (void)gob_stride;
}
__attribute__((weak)) void dm_ssve_deswizzle_gobs_bands(uint8_t *dst_row0, size_t pitch,
                                                        const uint8_t *gob_src, size_t num_gobs_x,
                                                        size_t gob_stride, size_t num_bands,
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
__attribute__((weak)) void dm_ssve_deswizzle_gobs_sw2_bands(uint8_t *dst_row0, size_t pitch,
                                                            const uint8_t *gob_src, size_t num_gobs_x,
                                                            size_t gob_stride, size_t num_bands,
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
__attribute__((weak)) void dm_ssve_swizzle_gobs(uint8_t *gob_dst, const uint8_t *src_row0, size_t pitch,
                                                 size_t num_gobs_x, size_t gob_stride) {
    (void)gob_dst; (void)src_row0; (void)pitch; (void)num_gobs_x; (void)gob_stride;
}
__attribute__((weak)) void dm_ssve_swizzle_gobs_sw2(uint8_t *gob_dst, const uint8_t *src_row0, size_t pitch,
                                                     size_t num_gobs_x, size_t gob_stride) {
    (void)gob_dst; (void)src_row0; (void)pitch; (void)num_gobs_x; (void)gob_stride;
}
__attribute__((weak)) void dm_ssve_swizzle_gobs_bands(uint8_t *gob_dst, const uint8_t *src_row0, size_t pitch,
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
__attribute__((weak)) void dm_ssve_swizzle_gobs_sw2_bands(uint8_t *gob_dst, const uint8_t *src_row0, size_t pitch,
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

// Wave 61 Track 4: Full multi-chunk mincore() residency check before dm_sme2_try_enter() so:
// 1. Unfaulted anonymous mmap buffers stay on NEON without dirtying or faulting pages (Wave 58 invariant).
// 2. Buffers > 1 MiB (npages > 64) check EVERY 16 KiB page in 64-page chunks (closing the 3-page interior fault hole)
//    so zero kernel zero-fill page faults ever occur while PSTATE.SM == 1.
static int deswz_dst_resident(const void *dst, size_t n) {
    if (!dst || !n) return 0;
#if defined(__APPLE__)
    int p = getpagesize();
    size_t pg = p > 0 ? (size_t)p : 16384u;
    uintptr_t lo = (uintptr_t)dst & ~(uintptr_t)(pg - 1u);
    uintptr_t hi = ((uintptr_t)dst + n - 1u) & ~(uintptr_t)(pg - 1u);
    size_t npages = (size_t)((hi - lo) / pg) + 1u;
    char vec[64];
    size_t done = 0;
    while (done < npages) {
        size_t chunk = npages - done;
        if (chunk > sizeof vec) chunk = sizeof vec;
        if (mincore((const void *)(lo + done * pg), chunk * pg, vec) != 0) return 0;
        for (size_t i = 0; i < chunk; i++) {
            if (!(vec[i] & MINCORE_INCORE)) return 0;
        }
        done += chunk;
    }
#else
    (void)dst; (void)n;
#endif
    return 1;
}

static void deswz_src_pretouch(const void *src, size_t n) {
    if (!src || !n) return;
#if defined(__APPLE__)
    int p = getpagesize();
    size_t pg = p > 0 ? (size_t)p : 16384u;
    const volatile uint8_t *vp = (const volatile uint8_t *)src;
    uint8_t sink = 0;
    for (size_t off = 0; off < n; off += pg) sink ^= vp[off];
    sink ^= vp[n - 1u];
    (void)sink;
#else
    (void)src; (void)n;
#endif
}
#endif

#if defined(__aarch64__)
#include <arm_neon.h>
typedef uint8x16_t gob_v16;
static inline gob_v16 gob_load16(const uint8_t *p) { return vld1q_u8(p); }
static inline void    gob_store16(uint8_t *p, gob_v16 v) { vst1q_u8(p, v); }
#elif defined(__SSE2__)
#include <emmintrin.h>
typedef __m128i gob_v16;
static inline gob_v16 gob_load16(const uint8_t *p) { return _mm_loadu_si128((const void *)p); }
static inline void    gob_store16(uint8_t *p, gob_v16 v) { _mm_storeu_si128((void *)p, v); }
#else
typedef struct { uint8_t b[16]; } gob_v16;
static inline gob_v16 gob_load16(const uint8_t *p) { gob_v16 v; memcpy(v.b, p, 16); return v; }
static inline void    gob_store16(uint8_t *p, gob_v16 v) { memcpy(p, v.b, 16); }
#endif

int nvn_gob_switch2;   // see nvn_deswizzle.h

static uint32_t gob_off(uint32_t x, uint32_t y) {
    if (nvn_gob_switch2) return (x % 64 / 32) * 256 + (y % 8 / 4) * 128 + (x % 32 / 16) * 64 + (y % 4 / 2) * 32 + (y % 2) * 16 + x % 16;
    return (x % 64 / 32) * 256 + (y % 8 / 2) * 64 + (x % 32 / 16) * 32 + (y % 2) * 16 + x % 16;
}

// Byte offsets of a 16-byte segment in a GOB, split into its column (x%64 = 0/16/32/48) and its row (y%8): Tegra X1's order, then the Switch 2's (gob_off)
typedef struct { uint16_t x[4], y[8]; } gob_segments;
static const gob_segments g_segments[2] = {
    {{0, 32, 256, 288}, {0, 16, 64, 80, 128, 144, 192, 208}},   // (x%64/32)*256 + (x%32/16)*32; (y%8/2)*64 + (y%2)*16
    {{0, 64, 256, 320}, {0, 16, 32, 48, 128, 144, 160, 176}},   // (x%64/32)*256 + (x%32/16)*64; (y%8/4)*128 + (y%4/2)*32 + (y%2)*16
};

// Full-GOB (64 B x 8 rows = 512 B) vectorized kernels: process 4 rows at a time (y=0..3 at g, y=4..7 at g+128),
// keeping <= 16 live 128-bit vector registers (under Apple Silicon's <= 25 ASIMD rename limit and x86_64's 16 XMMs)
// with explicit base-pointer arithmetic and contiguous 64 B cache-line loads/stores.
static inline void gob_deswizzle_sw1_half(const uint8_t *g, uint8_t *r0, size_t pitch) {
    uint8_t *r1 = r0 + pitch, *r2 = r1 + pitch, *r3 = r2 + pitch;
    const uint8_t *g0 = g, *g1 = g + 256;
    gob_v16 v0 = gob_load16(g0 + 0),   v1 = gob_load16(g0 + 16);
    gob_v16 v2 = gob_load16(g0 + 32),  v3 = gob_load16(g0 + 48);
    gob_v16 u0 = gob_load16(g1 + 0),   u1 = gob_load16(g1 + 16);
    gob_v16 u2 = gob_load16(g1 + 32),  u3 = gob_load16(g1 + 48);
    gob_store16(r0 + 0, v0); gob_store16(r0 + 16, v2); gob_store16(r0 + 32, u0); gob_store16(r0 + 48, u2);
    gob_store16(r1 + 0, v1); gob_store16(r1 + 16, v3); gob_store16(r1 + 32, u1); gob_store16(r1 + 48, u3);
    gob_v16 v4 = gob_load16(g0 + 64),  v5 = gob_load16(g0 + 80);
    gob_v16 v6 = gob_load16(g0 + 96),  v7 = gob_load16(g0 + 112);
    gob_v16 u4 = gob_load16(g1 + 64),  u5 = gob_load16(g1 + 80);
    gob_v16 u6 = gob_load16(g1 + 96),  u7 = gob_load16(g1 + 112);
    gob_store16(r2 + 0, v4); gob_store16(r2 + 16, v6); gob_store16(r2 + 32, u4); gob_store16(r2 + 48, u6);
    gob_store16(r3 + 0, v5); gob_store16(r3 + 16, v7); gob_store16(r3 + 32, u5); gob_store16(r3 + 48, u7);
}

static inline void gob_swizzle_sw1_half(uint8_t *g, const uint8_t *r0, size_t pitch) {
    const uint8_t *r1 = r0 + pitch, *r2 = r1 + pitch, *r3 = r2 + pitch;
    uint8_t *g0 = g, *g1 = g + 256;
    gob_v16 a0 = gob_load16(r0 + 0), a1 = gob_load16(r0 + 16), a2 = gob_load16(r0 + 32), a3 = gob_load16(r0 + 48);
    gob_v16 b0 = gob_load16(r1 + 0), b1 = gob_load16(r1 + 16), b2 = gob_load16(r1 + 32), b3 = gob_load16(r1 + 48);
    gob_store16(g0 + 0,  a0); gob_store16(g0 + 16, b0); gob_store16(g0 + 32, a1); gob_store16(g0 + 48, b1);
    gob_store16(g1 + 0,  a2); gob_store16(g1 + 16, b2); gob_store16(g1 + 32, a3); gob_store16(g1 + 48, b3);
    gob_v16 c0 = gob_load16(r2 + 0), c1 = gob_load16(r2 + 16), c2 = gob_load16(r2 + 32), c3 = gob_load16(r2 + 48);
    gob_v16 d0 = gob_load16(r3 + 0), d1 = gob_load16(r3 + 16), d2 = gob_load16(r3 + 32), d3 = gob_load16(r3 + 48);
    gob_store16(g0 + 64, c0); gob_store16(g0 + 80, d0); gob_store16(g0 + 96, c1); gob_store16(g0 + 112, d1);
    gob_store16(g1 + 64, c2); gob_store16(g1 + 80, d2); gob_store16(g1 + 96, c3); gob_store16(g1 + 112, d3);
}

static inline void gob_deswizzle_sw2_half(const uint8_t *g, uint8_t *r0, size_t pitch) {
    uint8_t *r1 = r0 + pitch, *r2 = r1 + pitch, *r3 = r2 + pitch;
    const uint8_t *g0 = g, *g1 = g + 256;
    gob_v16 v0 = gob_load16(g0 + 0),   v1 = gob_load16(g0 + 16);
    gob_v16 v2 = gob_load16(g0 + 32),  v3 = gob_load16(g0 + 48);
    gob_v16 v4 = gob_load16(g0 + 64),  v5 = gob_load16(g0 + 80);
    gob_v16 v6 = gob_load16(g0 + 96),  v7 = gob_load16(g0 + 112);
    gob_v16 u0 = gob_load16(g1 + 0),   u1 = gob_load16(g1 + 16);
    gob_v16 u2 = gob_load16(g1 + 32),  u3 = gob_load16(g1 + 48);
    gob_v16 u4 = gob_load16(g1 + 64),  u5 = gob_load16(g1 + 80);
    gob_v16 u6 = gob_load16(g1 + 96),  u7 = gob_load16(g1 + 112);
    gob_store16(r0 + 0, v0); gob_store16(r0 + 16, v4); gob_store16(r0 + 32, u0); gob_store16(r0 + 48, u4);
    gob_store16(r1 + 0, v1); gob_store16(r1 + 16, v5); gob_store16(r1 + 32, u1); gob_store16(r1 + 48, u5);
    gob_store16(r2 + 0, v2); gob_store16(r2 + 16, v6); gob_store16(r2 + 32, u2); gob_store16(r2 + 48, u6);
    gob_store16(r3 + 0, v3); gob_store16(r3 + 16, v7); gob_store16(r3 + 32, u3); gob_store16(r3 + 48, u7);
}

static inline void gob_swizzle_sw2_half(uint8_t *g, const uint8_t *r0, size_t pitch) {
    const uint8_t *r1 = r0 + pitch, *r2 = r1 + pitch, *r3 = r2 + pitch;
    uint8_t *g0 = g, *g1 = g + 256;
    gob_v16 a0 = gob_load16(r0 + 0), a1 = gob_load16(r0 + 16), a2 = gob_load16(r0 + 32), a3 = gob_load16(r0 + 48);
    gob_v16 b0 = gob_load16(r1 + 0), b1 = gob_load16(r1 + 16), b2 = gob_load16(r1 + 32), b3 = gob_load16(r1 + 48);
    gob_v16 c0 = gob_load16(r2 + 0), c1 = gob_load16(r2 + 16), c2 = gob_load16(r2 + 32), c3 = gob_load16(r2 + 48);
    gob_v16 d0 = gob_load16(r3 + 0), d1 = gob_load16(r3 + 16), d2 = gob_load16(r3 + 32), d3 = gob_load16(r3 + 48);
    gob_store16(g0 + 0,  a0); gob_store16(g0 + 16, b0); gob_store16(g0 + 32, c0); gob_store16(g0 + 48, d0);
    gob_store16(g0 + 64, a1); gob_store16(g0 + 80, b1); gob_store16(g0 + 96, c1); gob_store16(g0 + 112, d1);
    gob_store16(g1 + 0,  a2); gob_store16(g1 + 16, b2); gob_store16(g1 + 32, c2); gob_store16(g1 + 48, d2);
    gob_store16(g1 + 64, a3); gob_store16(g1 + 80, b3); gob_store16(g1 + 96, c3); gob_store16(g1 + 112, d3);
}

// One row of bytes, unrolling full 64-byte (4-segment) GOB columns with vector loads/stores; a row whose
// byte count is not divisible by 16 (R8 or RGB formats at an odd width, a clipped tile edge) has a short tail, and nothing past it is written (ported from NXNative 992245621)
static inline void move_bl_row(uint8_t *bl, uint8_t *lin, uint32_t bytes, uint64_t block, const uint16_t x[4], int to_linear) {
    uint32_t ngobs = bytes >> 6, rem = bytes & 63u, rem_full = rem >> 4, tail = rem & 15u;
    uint16_t x0 = x[0], x1 = x[1], x2 = x[2], x3 = x[3];
    size_t boff = 0;
    if (to_linear) {
        for (uint32_t g = 0; g < ngobs; g++, boff += (size_t)block, lin += 64) {
            const uint8_t *p = bl + boff;
            gob_v16 v0 = gob_load16(p + x0), v1 = gob_load16(p + x1);
            gob_v16 v2 = gob_load16(p + x2), v3 = gob_load16(p + x3);
            gob_store16(lin + 0, v0);  gob_store16(lin + 16, v1);
            gob_store16(lin + 32, v2); gob_store16(lin + 48, v3);
        }
        if (rem) {
            const uint8_t *p = bl + boff;
            for (uint32_t s = 0; s < rem_full; s++, lin += 16) gob_store16(lin, gob_load16(p + x[s]));
            if (tail) memcpy(lin, p + x[rem_full], tail);
        }
    } else {
        for (uint32_t g = 0; g < ngobs; g++, boff += (size_t)block, lin += 64) {
            uint8_t *p = bl + boff;
            gob_v16 v0 = gob_load16(lin + 0),  v1 = gob_load16(lin + 16);
            gob_v16 v2 = gob_load16(lin + 32), v3 = gob_load16(lin + 48);
            gob_store16(p + x0, v0); gob_store16(p + x1, v1);
            gob_store16(p + x2, v2); gob_store16(p + x3, v3);
        }
        if (rem) {
            uint8_t *p = bl + boff;
            for (uint32_t s = 0; s < rem_full; s++, lin += 16) gob_store16(p + x[s], gob_load16(lin));
            if (tail) memcpy(p + x[rem_full], lin, tail);
        }
    }
}

// One 8-row GOB band across width_bytes: split into two 4-row phases (r0..r3, then r4..r7) so
// power-of-2 pitches (8192, 16384) keep <= 5 active cache lines per 8-way Apple Silicon L1D set
// (instead of 9+ active lines thrashing the set). Any right-edge partial column falls back to move_bl_row.
static inline void move_gob_band(uint8_t *band_bl, uint8_t *band_lin, uint32_t width_bytes, size_t pitch, uint64_t block, int sw2, int to_linear) {
    uint32_t ngobs = width_bytes >> 6, tail_bytes = width_bytes & 63u;
    if (to_linear) {
        if (!sw2) {
            size_t boff = 0; uint8_t *lin = band_lin;
            for (uint32_t gx = 0; gx < ngobs; gx++, boff += (size_t)block, lin += 64)
                gob_deswizzle_sw1_half(band_bl + boff, lin, pitch);
            boff = 0; lin = band_lin + 4 * pitch;
            for (uint32_t gx = 0; gx < ngobs; gx++, boff += (size_t)block, lin += 64)
                gob_deswizzle_sw1_half(band_bl + boff + 128, lin, pitch);
        } else {
            size_t boff = 0; uint8_t *lin = band_lin;
            for (uint32_t gx = 0; gx < ngobs; gx++, boff += (size_t)block, lin += 64)
                gob_deswizzle_sw2_half(band_bl + boff, lin, pitch);
            boff = 0; lin = band_lin + 4 * pitch;
            for (uint32_t gx = 0; gx < ngobs; gx++, boff += (size_t)block, lin += 64)
                gob_deswizzle_sw2_half(band_bl + boff + 128, lin, pitch);
        }
    } else {
        if (!sw2) {
            size_t boff = 0; uint8_t *lin = band_lin;
            for (uint32_t gx = 0; gx < ngobs; gx++, boff += (size_t)block, lin += 64)
                gob_swizzle_sw1_half(band_bl + boff, lin, pitch);
            boff = 0; lin = band_lin + 4 * pitch;
            for (uint32_t gx = 0; gx < ngobs; gx++, boff += (size_t)block, lin += 64)
                gob_swizzle_sw1_half(band_bl + boff + 128, lin, pitch);
        } else {
            size_t boff = 0; uint8_t *lin = band_lin;
            for (uint32_t gx = 0; gx < ngobs; gx++, boff += (size_t)block, lin += 64)
                gob_swizzle_sw2_half(band_bl + boff, lin, pitch);
            boff = 0; lin = band_lin + 4 * pitch;
            for (uint32_t gx = 0; gx < ngobs; gx++, boff += (size_t)block, lin += 64)
                gob_swizzle_sw2_half(band_bl + boff + 128, lin, pitch);
        }
    }
    if (tail_bytes) {
        const gob_segments *gob = &g_segments[sw2];
        uint8_t *tail_bl = band_bl + (size_t)ngobs * (size_t)block;
        uint8_t *tail_lin = band_lin + (size_t)ngobs * 64;
        for (uint32_t dy = 0; dy < 8; dy++)
            move_bl_row(tail_bl + gob->y[dy], tail_lin + (size_t)dy * pitch, tail_bytes, block, gob->x, to_linear);
    }
}

uint64_t nvn_bl_offset(uint32_t x, uint32_t y, uint32_t z, uint32_t row_bytes, uint32_t rows, unsigned th, unsigned td) {
    if (th > 15 || td > 15) return 0;
    uint64_t bh = 1ull << th, bd = 1ull << td;
    uint64_t gobs_x = ((uint64_t)row_bytes + 63) / 64, blocks_y = ((uint64_t)rows + 8 * bh - 1) / (8 * bh);
    uint64_t block = 512ull * bh * bd;                                  // bytes in one block
    return ((uint64_t)z / bd) * gobs_x * blocks_y * block               // which block layer (along depth)
         + ((uint64_t)y / (8 * bh)) * gobs_x * block                    // which block row
         + ((uint64_t)x / 64) * block                                   // which block column
         + (((uint64_t)z % bd) * bh + ((uint64_t)y % (8 * bh)) / 8) * 512ull   // which GOB within the block
         + gob_off(x, y);
}

static uint32_t mip(uint32_t s, unsigned l) { if (l >= 32) return 1; s >>= l; return s ? s : 1; }

// Geometry of this level: width-in-blocks byte count, block row count, slice count, and where this level and layer starts in storage; returns -1 for unsupported textures
static int deswizzle_geom_ex(const nvn_texdesc *d, unsigned level, unsigned layer,
                             uint32_t *row_bytes, uint32_t *rows, uint32_t *slices, uint64_t *base,
                             uint32_t *lvl_gobs, unsigned *th, unsigned *td, uint32_t *bpb) {
    if (!d || level >= 32 || !row_bytes || !rows || !slices || !base || !th || !td || !bpb) return -1;
    if (d->target == 5 || d->target == 6 || d->target == 10 || (d->flags & 0x50) || d->samples > 1) return -1;   // MS / BUFFER / LINEAR / LINEAR_RENDER_TARGET
    int bw, bh; *bpb = (uint32_t)nvn_fmt_bpb(d->format, &bw, &bh);
    if (!*bpb || level >= (d->levels ? d->levels : 1)) return -1;
    uint64_t layer_off = 0;
    if (layer > 0) {
        nvn_texlayout L; nvn_tex_layout(d, &L);
        if (layer >= L.layers) return -1;
        layer_off = (uint64_t)layer * L.layer_size;
    }
    int one_d = d->target == 0 || d->target == 3;
    uint32_t w = mip(d->width, level), h = one_d ? 1 : mip(d->height, level);
    *slices = d->target == 2 ? mip(d->depth ? d->depth : 1, level) : 1;
    uint64_t rb64 = ((uint64_t)w + (uint32_t)bw - 1) / (uint32_t)bw * *bpb;
    uint64_t rows64 = ((uint64_t)h + (uint32_t)bh - 1) / (uint32_t)bh;
    if (rb64 > UINT32_MAX || rows64 > UINT32_MAX) return -1;
    *row_bytes = (uint32_t)rb64; *rows = (uint32_t)rows64;
    uint64_t loff = 0;
    nvn_tex_level_info(d, level, &loff, lvl_gobs, th, td);
    *base = layer_off + loff;
    return 0;
}

int nvn_deswizzle_geom(const nvn_texdesc *d, unsigned level, unsigned layer,
                       uint32_t *row_bytes, uint32_t *rows, uint32_t *slices, uint64_t *base, unsigned *th, unsigned *td, uint32_t *bpb) {
    return deswizzle_geom_ex(d, level, layer, row_bytes, rows, slices, base, NULL, th, td, bpb);
}

static int move(const nvn_texdesc *d, unsigned level, unsigned layer, uint8_t *bl, uint64_t bl_at, uint8_t *lin, size_t pitch, int to_linear) {   // bl: the storage from byte bl_at on
    if (!d || !bl || !lin) return -1;
    uint32_t row_bytes, rows, slices, bpb, lvl_gobs = 0; uint64_t base; unsigned th, td;
    if (deswizzle_geom_ex(d, level, layer, &row_bytes, &rows, &slices, &base, &lvl_gobs, &th, &td, &bpb)) return -1;
    if (pitch < row_bytes || base < bl_at || th > 15 || td > 15) return -1;
    bl += base - bl_at; uint64_t lb64 = (uint64_t)lvl_gobs * 64;   // the row as laid out (padded in the tiled levels of a sparse texture or a packaged layout with width alignment)
    if (lb64 < row_bytes) lb64 = row_bytes;
    // Hoist nvn_bl_offset's slice and row terms out of the GOB/segment loops. The block height and depth are powers of two,
    // so their division / remainder become shifts and masks. Full 8-row x 64-byte GOBs take the vectorized full-GOB path,
    // visiting each 512 B GOB once instead of 8 separate times; right-edge partial GOBs and bottom partial rows use move_bl_row.
    int sw2 = nvn_gob_switch2 != 0;
    const gob_segments *gob = &g_segments[sw2];
    uint64_t bh = 1ull << th, bd = 1ull << td;
    uint64_t block = 512ull * bh * bd, gobs_x = (lb64 + 63) >> 6, blocks_y = ((uint64_t)rows + 8 * bh - 1) >> (3 + th);
    uint32_t full_rows = (row_bytes >= 64) ? (rows & ~7u) : 0;
#if defined(__aarch64__)
    // Wave 61 Track 4: Multi-band FEAT_SME2 Tegra X1 & Switch 2 (NVN2) GOB deswizzle (to_linear == 1) and
    // write-side GOB swizzle (to_linear == 0) for large full-GOB-width textures (>= 64 KiB).
    // Pre-touches all 16 KiB destination & source pages BEFORE dm_sme2_try_enter() so zero page faults occur
    // while PSTATE.SM == 1. Batches all safe contiguous 8-row bands per slice into a single smstart sm / smstop sm.
    int use_sme = 0;
    uint32_t ngobs_row = row_bytes >> 6;
    size_t dst_span = (size_t)slices * (size_t)rows * pitch;
    void (*deswz_1_fn)(uint8_t *, size_t, const uint8_t *, size_t, size_t) =
        sw2 ? dm_ssve_deswizzle_gobs_sw2 : dm_ssve_deswizzle_gobs;
    void (*deswz_b_fn)(uint8_t *, size_t, const uint8_t *, size_t, size_t, size_t, size_t, uint64_t) =
        sw2 ? dm_ssve_deswizzle_gobs_sw2_bands : dm_ssve_deswizzle_gobs_bands;
    void (*swz_1_fn)(uint8_t *, const uint8_t *, size_t, size_t, size_t) =
        sw2 ? dm_ssve_swizzle_gobs_sw2 : dm_ssve_swizzle_gobs;
    void (*swz_b_fn)(uint8_t *, const uint8_t *, size_t, size_t, size_t, size_t, size_t, uint64_t) =
        sw2 ? dm_ssve_swizzle_gobs_sw2_bands : dm_ssve_swizzle_gobs_bands;
    int align_ok = to_linear ? ((((uintptr_t)lin & 63u) == 0) && ((pitch & 63u) == 0))
                             : (((uintptr_t)bl & 63u) == 0);
    if (full_rows >= 8u && (row_bytes & 63u) == 0 && align_ok &&
        (uint64_t)slices * rows * row_bytes >= 65536ull) {
        uint32_t z_last = slices - 1u, y_last = full_rows - 8u;
        uint64_t bl_touch =
            ((uint64_t)(z_last >> td) * gobs_x * blocks_y * block) +
            ((uint64_t)(z_last & (bd - 1u)) * bh * 512ull) +
            ((uint64_t)(y_last >> (3u + th)) * gobs_x * block) +
            ((uint64_t)((y_last & (8u * bh - 1u)) >> 3u) * 512ull) +
            ((uint64_t)(ngobs_row - 1u) * block) + 512ull;
        int res_ok = 0;
        if (to_linear) {
            res_ok = deswz_dst_resident(lin, dst_span);
            if (res_ok) deswz_src_pretouch(bl, (size_t)bl_touch);
        } else {
            res_ok = deswz_dst_resident(bl, (size_t)bl_touch);
            if (res_ok) deswz_src_pretouch(lin, dst_span);
        }
        int (*enter_fn)(void) = dm_sme2_try_enter;
        void (*leave_fn)(void) = dm_sme2_leave;
        if (res_ok && enter_fn && leave_fn && enter_fn()) use_sme = 1;
    }
    size_t band_wrap_step = (size_t)(gobs_x * block - (bh - 1ull) * 512ull);
#endif
    for (uint32_t z = 0; z < slices; z++) {
        uint64_t zb = (uint64_t)(z >> td) * gobs_x * blocks_y * block + (uint64_t)(z & (bd - 1)) * bh * 512;
        uint8_t *slice_lin = lin + (size_t)z * rows * pitch;
        uint32_t y = 0;
#if defined(__aarch64__)
        uint32_t sme_y_lo = full_rows, sme_y_hi = 0;
        if (use_sme) {
            uintptr_t sbase = (uintptr_t)slice_lin;
            sme_y_lo = 0u;
            sme_y_hi = full_rows;
            if (full_rows < rows) {
                if (z > 0u) {
                    uintptr_t prev_end_pg = (sbase - 1u) & ~(uintptr_t)4095u;
                    while (sme_y_lo < sme_y_hi && sbase + (size_t)sme_y_lo * pitch < prev_end_pg + 4096u)
                        sme_y_lo += 8u;
                }
                uintptr_t tail_pg = (sbase + (size_t)full_rows * pitch) & ~(uintptr_t)4095u;
                while (sme_y_hi > sme_y_lo && sbase + (size_t)sme_y_hi * pitch > tail_pg)
                    sme_y_hi -= 8u;
                if (!to_linear) {
                    uint32_t blk_row_rows = (uint32_t)(8ull * bh);
                    uint32_t tail_blk_y = full_rows & ~(blk_row_rows - 1u);
                    if (sme_y_hi > tail_blk_y) sme_y_hi = tail_blk_y;
                }
            }
            if (sme_y_hi <= sme_y_lo) { sme_y_lo = full_rows; sme_y_hi = 0u; }
        }
        for (; y < sme_y_lo; y += 8) {
            uint64_t band = (uint64_t)(y >> (3 + th)) * gobs_x * block + (uint64_t)((y & (8 * bh - 1)) >> 3) * 512;
            move_gob_band(bl + zb + band, slice_lin + (size_t)y * pitch, row_bytes, pitch, block, sw2, to_linear);
        }
        if (use_sme && sme_y_hi > sme_y_lo) {
            uint32_t nbands = (sme_y_hi - sme_y_lo) >> 3;
            uint64_t band0 = (uint64_t)(sme_y_lo >> (3 + th)) * gobs_x * block +
                             (uint64_t)((sme_y_lo & (8 * bh - 1)) >> 3) * 512;
            uint32_t init_rem = (uint32_t)(bh - (((uint64_t)sme_y_lo >> 3) & (bh - 1ull)));
            uint64_t bh_and_rem = (((uint64_t)(uint32_t)bh) << 32) | (uint64_t)init_rem;
            if (to_linear) {
                if (nbands == 1u)
                    deswz_1_fn(slice_lin + (size_t)sme_y_lo * pitch, pitch, bl + zb + band0, ngobs_row, (size_t)block);
                else
                    deswz_b_fn(slice_lin + (size_t)sme_y_lo * pitch, pitch, bl + zb + band0, ngobs_row, (size_t)block,
                               nbands, band_wrap_step, bh_and_rem);
            } else {
                if (nbands == 1u)
                    swz_1_fn(bl + zb + band0, slice_lin + (size_t)sme_y_lo * pitch, pitch, ngobs_row, (size_t)block);
                else
                    swz_b_fn(bl + zb + band0, slice_lin + (size_t)sme_y_lo * pitch, pitch, ngobs_row, (size_t)block,
                             nbands, band_wrap_step, bh_and_rem);
            }
            y = sme_y_hi;
        }
        for (; y < full_rows; y += 8) {
            uint64_t band = (uint64_t)(y >> (3 + th)) * gobs_x * block + (uint64_t)((y & (8 * bh - 1)) >> 3) * 512;
            move_gob_band(bl + zb + band, slice_lin + (size_t)y * pitch, row_bytes, pitch, block, sw2, to_linear);
        }
#else
        for (; y < full_rows; y += 8) {
            uint64_t band = (uint64_t)(y >> (3 + th)) * gobs_x * block + (uint64_t)((y & (8 * bh - 1)) >> 3) * 512;
            uint8_t *row = slice_lin + (size_t)y * pitch;
            move_gob_band(bl + zb + band, row, row_bytes, pitch, block, sw2, to_linear);
        }
#endif
        for (; y < rows; y++) {
            uint64_t p = (uint64_t)(y >> (3 + th)) * gobs_x * block + (uint64_t)((y & (8 * bh - 1)) >> 3) * 512 + gob->y[y & 7];
            uint8_t *row = slice_lin + (size_t)y * pitch;
            move_bl_row(bl + zb + p, row, row_bytes, block, gob->x, to_linear);
        }
    }
#if defined(__aarch64__)
    if (use_sme) dm_sme2_leave();
#endif
    return 0;
}

int nvn_deswizzle(const nvn_texdesc *d, unsigned level, unsigned layer, const void *src, void *dst, size_t dst_pitch) {
    return move(d, level, layer, (uint8_t *)src, 0, (uint8_t *)dst, dst_pitch, 1);
}
int nvn_swizzle(const nvn_texdesc *d, unsigned level, unsigned layer, const void *src, size_t src_pitch, void *dst) {
    return move(d, level, layer, (uint8_t *)dst, 0, (uint8_t *)src, src_pitch, 0);
}

// Every step-th block of every step-th block row of a level and layer (2D, one slice), from half a step in: the block in the middle of each step x step cell. nx x ny blocks, rows of
// nx blocks in dst. A block lies in one 16-byte piece of the storage, so only block sizes of 1, 2, 4, 8 and 16 bytes (-1 for others, and what nvn_deswizzle refuses)
int nvn_deswizzle_pick(const nvn_texdesc *d, unsigned level, unsigned layer, const void *src, uint32_t step, void *dst, uint32_t nx, uint32_t ny) {
    if (!d || !src || !dst || !step) return -1;
    uint32_t row_bytes, rows, slices, bpb, lvl_gobs = 0; uint64_t base; unsigned th, td;
    if (deswizzle_geom_ex(d, level, layer, &row_bytes, &rows, &slices, &base, &lvl_gobs, &th, &td, &bpb) || slices != 1 || bpb > 16 || (bpb & (bpb - 1)) || th > 15 || td > 15) return -1;
    uint64_t lb64 = (uint64_t)lvl_gobs * 64;   // lb: the row as laid out (move)
    if (lb64 < row_bytes) lb64 = row_bytes;
    if (lb64 > UINT32_MAX) return -1;
    uint32_t lb = (uint32_t)lb64, bx = row_bytes / bpb;
    const uint8_t *bl = (const uint8_t *)src + base; uint8_t *o = dst;
    for (uint32_t j = 0; j < ny; j++) {
        uint64_t y64 = (uint64_t)j * step + step / 2; uint32_t y = y64 >= rows ? rows - 1 : (uint32_t)y64;
        for (uint32_t i = 0; i < nx; i++, o += bpb) {
            uint64_t x64 = (uint64_t)i * step + step / 2; uint32_t x = x64 >= bx ? bx - 1 : (uint32_t)x64;
            memcpy(o, bl + nvn_bl_offset(x * bpb, y, 0, lb, rows, th, td), bpb);
        }
    }
    return 0;
}

// One 64 KB tile of a sparse texture's tiled level (2D, one slice). Such a level is laid out with its width padded to whole tiles (nvn_tex.c level_walk), and a tile is one block row of
// 128 / block height GOB columns: 64 KB of its own, at the level's start + (ty × tiles across + tx) × 64 KB. So it decodes as a block-linear surface of that size; the part inside the level
// goes to dst (block rows of pitch bytes). *wb and *rows: the bytes and block rows written (0 for a tile past the level)
int nvn_deswizzle_tile(const nvn_texdesc *d, unsigned level, uint32_t tx, uint32_t ty, const void *tile, void *dst, size_t pitch, uint32_t *wb, uint32_t *nrows) {
    uint32_t row_bytes, rows, slices, bpb; uint64_t base; unsigned th, td;
    if (wb) *wb = 0;
    if (nrows) *nrows = 0;
    if (!d || !tile || !dst || !wb || !nrows) return -1;
    if (nvn_deswizzle_geom(d, level, 0, &row_bytes, &rows, &slices, &base, &th, &td, &bpb) || td || slices != 1 || th > 7) return -1;
    uint32_t trb = (128u >> th) * 64, trows = 8u << th;
    uint64_t x0 = (uint64_t)tx * trb, y0 = (uint64_t)ty * trows;
    if (x0 >= row_bytes || y0 >= rows) return 0;
    uint32_t w = row_bytes - (uint32_t)x0 < trb ? row_bytes - (uint32_t)x0 : trb, h = rows - (uint32_t)y0 < trows ? rows - (uint32_t)y0 : trows;
    if (pitch < w) return -1;
    // The tile is one block row: only the position within its GOB column varies with y; full 8-row GOB bands share move's vectorized full-GOB path
    int sw2 = nvn_gob_switch2 != 0;
    const gob_segments *gob = &g_segments[sw2];
    uint64_t block = 512ull << th;
    uint32_t y = 0, full_rows = (w >= 64) ? (h & ~7u) : 0;
#if defined(__aarch64__)
    int use_sme = 0;
    uint32_t sme_y_lo = full_rows, sme_y_hi = 0;
    void (*deswz_1_fn)(uint8_t *, size_t, const uint8_t *, size_t, size_t) =
        sw2 ? dm_ssve_deswizzle_gobs_sw2 : dm_ssve_deswizzle_gobs;
    void (*deswz_b_fn)(uint8_t *, size_t, const uint8_t *, size_t, size_t, size_t, size_t, uint64_t) =
        sw2 ? dm_ssve_deswizzle_gobs_sw2_bands : dm_ssve_deswizzle_gobs_bands;
    if (full_rows >= 8u && (w & 63u) == 0 &&
        ((uintptr_t)dst & 63u) == 0 && (pitch & 63u) == 0 &&
        (uint64_t)w * full_rows >= 8192ull &&
        deswz_dst_resident(dst, (size_t)h * pitch)) {
        deswz_src_pretouch(tile, 65536u);
        int (*enter_fn)(void) = dm_sme2_try_enter;
        void (*leave_fn)(void) = dm_sme2_leave;
        if (enter_fn && leave_fn && deswz_1_fn && deswz_b_fn && enter_fn()) {
            use_sme = 1;
            sme_y_lo = 0u;
            sme_y_hi = full_rows;
            if (full_rows < h) {
                uintptr_t sbase = (uintptr_t)dst;
                uintptr_t tail_pg = (sbase + (size_t)full_rows * pitch) & ~(uintptr_t)4095u;
                while (sme_y_hi > 0u && sbase + (size_t)sme_y_hi * pitch > tail_pg)
                    sme_y_hi -= 8u;
            }
            if (sme_y_hi <= sme_y_lo) { sme_y_lo = full_rows; sme_y_hi = 0u; }
        }
    }
    uint32_t ngobs_w = w >> 6;
    if (use_sme && sme_y_hi > sme_y_lo) {
        uint32_t nbands = (sme_y_hi - sme_y_lo) >> 3;
        uint32_t tile_bh = 1u << th;
        uint64_t bh_and_rem = (((uint64_t)tile_bh) << 32) | (uint64_t)tile_bh;
        if (nbands == 1u)
            deswz_1_fn((uint8_t *)dst + (size_t)sme_y_lo * pitch, pitch,
                       (const uint8_t *)tile + (size_t)(sme_y_lo >> 3) * 512, ngobs_w, (size_t)block);
        else
            deswz_b_fn((uint8_t *)dst + (size_t)sme_y_lo * pitch, pitch,
                       (const uint8_t *)tile + (size_t)(sme_y_lo >> 3) * 512, ngobs_w, (size_t)block,
                       nbands, 512u, bh_and_rem);
        y = sme_y_hi;
    }
    for (; y < full_rows; y += 8)
        move_gob_band((uint8_t *)tile + (size_t)(y >> 3) * 512, (uint8_t *)dst + (size_t)y * pitch, w, pitch, block, sw2, 1);
    if (use_sme) dm_sme2_leave();
#else
    for (; y < full_rows; y += 8)
        move_gob_band((uint8_t *)tile + (size_t)(y >> 3) * 512, (uint8_t *)dst + (size_t)y * pitch, w, pitch, block, sw2, 1);
#endif
    for (; y < h; y++) {
        uint64_t offset = (uint64_t)(y >> 3) * 512 + gob->y[y & 7];
        move_bl_row((uint8_t *)tile + offset, (uint8_t *)dst + (size_t)y * pitch, w, block, gob->x, 1);
    }
    *wb = w; *nrows = h;
    return 0;
}
// nvn_deswizzle with the storage given from byte src_at on (a sparse texture's mip tail gathered on its own): the level must lie at or after it
int nvn_deswizzle_from(const nvn_texdesc *d, unsigned level, unsigned layer, const void *src, uint64_t src_at, void *dst, size_t dst_pitch) {
    return move(d, level, layer, (uint8_t *)src, src_at, (uint8_t *)dst, dst_pitch, 1);
}

// Every addressable byte of a level and layer, as spans of the storage (upstream NXNative 401c7b09c): a dense level with no padding is one span;
// any other level invokes fn(gob, 512, ctx) directly for every interior full 64 B x 8 row GOB, slicing into 16-byte segments (+ row tail) only
// on right-edge and bottom boundary GOBs so padding is never read. 1 when fn returned non-zero (it stops there), 0 when every span returned 0,
// -1 for geometry nvn_deswizzle refuses. NX 18 takes the GOB order from nvn_gob_switch2, as move does
int nvn_deswizzle_visit(const nvn_texdesc *d, unsigned level, unsigned layer, const void *src,
                        int (*fn)(const uint8_t *p, size_t n, void *ctx), void *ctx) {
    if (!d || !src || !fn) return -1;
    uint32_t row_bytes, rows, slices, bpb, lvl_gobs = 0; uint64_t base; unsigned th, td;
    if (deswizzle_geom_ex(d, level, layer, &row_bytes, &rows, &slices, &base, &lvl_gobs, &th, &td, &bpb) || th > 15 || td > 15) return -1;
    const uint8_t *bl = (const uint8_t *)src + base;
    uint64_t lb64 = (uint64_t)lvl_gobs * 64;   // the row as laid out (move)
    if (lb64 < row_bytes) lb64 = row_bytes;
    uint64_t bh = 1ull << th, bd = 1ull << td;
    uint64_t block = 512ull * bh * bd, gobs_x = (lb64 + 63) >> 6, blocks_y = ((uint64_t)rows + 8 * bh - 1) >> (3 + th);
    // every GOB column, block row and block depth slice full: the level has no padding bytes
    if ((row_bytes & 63u) == 0 && lb64 == row_bytes && (rows & (8ull * bh - 1u)) == 0 && (slices & (bd - 1u)) == 0) {
        uint64_t total = (uint64_t)(slices >> td) * blocks_y * gobs_x * block;
        return total && fn(bl, (size_t)total, ctx) ? 1 : 0;
    }
    const gob_segments *gob = &g_segments[nvn_gob_switch2 != 0];
    uint32_t full_gobs_x = row_bytes >> 6, tail_bytes = row_bytes & 63u;
    uint32_t tail_full = tail_bytes >> 4, tail_rem = tail_bytes & 15u;
    uint32_t full_rows = rows & ~7u;
    uint32_t nfull = row_bytes >> 4, tail = row_bytes & 15u;
    for (uint32_t z = 0; z < slices; z++) {
        uint64_t zb = (uint64_t)(z >> td) * gobs_x * blocks_y * block + (uint64_t)(z & (bd - 1u)) * bh * 512;
        uint32_t y = 0;
        for (; y < full_rows; y += 8) {
            uint64_t band = (uint64_t)(y >> (3 + th)) * gobs_x * block + (uint64_t)((y & (8ull * bh - 1u)) >> 3) * 512;
            const uint8_t *band_bl = bl + zb + band;
            for (uint32_t gx = 0; gx < full_gobs_x; gx++)
                if (fn(band_bl + (uint64_t)gx * block, 512, ctx)) return 1;
            if (tail_bytes) {
                const uint8_t *edge = band_bl + (uint64_t)full_gobs_x * block;
                for (uint32_t dy = 0; dy < 8; dy++) {
                    const uint8_t *r = edge + gob->y[dy];
                    for (uint32_t s = 0; s < tail_full; s++)
                        if (fn(r + gob->x[s], 16, ctx)) return 1;
                    if (tail_rem && fn(r + gob->x[tail_full], tail_rem, ctx)) return 1;
                }
            }
        }
        for (; y < rows; y++) {
            uint64_t p = (uint64_t)(y >> (3 + th)) * gobs_x * block + (uint64_t)((y & (8u * bh - 1u)) >> 3) * 512 + gob->y[y & 7u];
            const uint8_t *r = bl + zb + p;
            for (uint32_t j = 0; j < nfull; j++)
                if (fn(r + (j >> 2) * block + gob->x[j & 3u], 16, ctx)) return 1;
            if (tail && fn(r + (nfull >> 2) * block + gob->x[nfull & 3u], tail, ctx)) return 1;
        }
    }
    return 0;
}
