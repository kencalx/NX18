// Wave 25A unit + ASan/UBSan test for vectorized full-GOB Switch 1 (gob2=0) and Switch 2 (gob2=1)
// block-linear deswizzle, swizzle, deswizzle_from, and sparse 64 KB deswizzle_tile.
// Compiles cleanly standalone with:
//   clang -std=c11 -Wall -Wextra -Werror -fsanitize=address,undefined -g -O1 \
//     -Idm/gfx/nvn -Idm/gfx/tex dm/gfx/tests/t_w25_deswizzle_simd.c \
//     dm/gfx/tex/nvn_deswizzle.c dm/gfx/nvn/nvn_tex.c dm/gfx/tex/nvn_fmt_mtl.c
#include "../tex/nvn_deswizzle.h"
#include "../nvn/nvn_tex.h"
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static uint64_t g_checks, g_failed;

static void fail_msg(const char *msg) {
    g_failed++;
    fprintf(stderr, "FAIL: %s\n", msg);
}

#define CHECK(cond, msg) do { \
    g_checks++; \
    if (!(cond)) { fail_msg(msg); return; } \
} while (0)

static void fill_pattern(uint8_t *p, size_t n, uint32_t seed) {
    uint64_t s = 0x517cc1b727220a95ull ^ ((uint64_t)seed * 0x9e3779b97f4a7c15ull);
    for (size_t i = 0; i < n; i++) {
        s ^= s >> 12; s ^= s << 25; s ^= s >> 27;
        p[i] = (uint8_t)((s * 0x2545f4914f6cdd1dull) >> 56);
    }
}

static uint8_t *xmalloc(size_t n) {
    uint8_t *p = (uint8_t *)malloc(n ? n : 1);
    if (!p) { fprintf(stderr, "OOM (%zu)\n", n); exit(2); }
    return p;
}

// Reference scalar deswizzle using nvn_bl_offset directly (byte-by-byte ground truth).
static void ref_deswizzle_scalar(const nvn_texdesc *d, unsigned level, unsigned layer,
                                 const uint8_t *src, uint8_t *dst, size_t pitch) {
    uint32_t rb, rows, slices, bpb; uint64_t base; unsigned th, td;
    if (nvn_deswizzle_geom(d, level, layer, &rb, &rows, &slices, &base, &th, &td, &bpb)) exit(3);
    uint64_t lb64 = (uint64_t)nvn_tex_level_gobs(d, level) * 64;
    if (lb64 < rb) lb64 = rb;
    const uint8_t *bl = src + base;
    for (uint32_t z = 0; z < slices; z++) {
        for (uint32_t y = 0; y < rows; y++) {
            uint8_t *row = dst + ((size_t)z * rows + y) * pitch;
            for (uint32_t x = 0; x < rb; x++)
                row[x] = bl[nvn_bl_offset(x, y, z, (uint32_t)lb64, rows, th, td)];
        }
    }
}

// Reference scalar swizzle using nvn_bl_offset directly (preserves every padding byte untouched).
static void ref_swizzle_scalar(const nvn_texdesc *d, unsigned level, unsigned layer,
                               const uint8_t *src, size_t pitch, uint8_t *dst) {
    uint32_t rb, rows, slices, bpb; uint64_t base; unsigned th, td;
    if (nvn_deswizzle_geom(d, level, layer, &rb, &rows, &slices, &base, &th, &td, &bpb)) exit(3);
    uint64_t lb64 = (uint64_t)nvn_tex_level_gobs(d, level) * 64;
    if (lb64 < rb) lb64 = rb;
    uint8_t *bl = dst + base;
    for (uint32_t z = 0; z < slices; z++) {
        for (uint32_t y = 0; y < rows; y++) {
            const uint8_t *row = src + ((size_t)z * rows + y) * pitch;
            for (uint32_t x = 0; x < rb; x++)
                bl[nvn_bl_offset(x, y, z, (uint32_t)lb64, rows, th, td)] = row[x];
        }
    }
}

// Verify deswizzle + swizzle round-trip + padding/canary preservation on tight ASan allocations.
static void verify_desc(const nvn_texdesc *d, unsigned level, unsigned layer,
                        size_t pitch_extra, size_t unalign_shift, uint32_t seed) {
    nvn_texlayout L;
    nvn_tex_layout(d, &L);
    uint32_t rb, rows, slices, bpb; uint64_t base; unsigned th, td;
    int rc = nvn_deswizzle_geom(d, level, layer, &rb, &rows, &slices, &base, &th, &td, &bpb);
    CHECK(rc == 0, "nvn_deswizzle_geom failed");

    size_t pitch = (size_t)rb + pitch_extra;
    size_t total_rows = (size_t)slices * rows;
    // Exact linear buffer size ending right at the last valid byte of the last row (no trailing padding),
    // so any 1-byte OOB write/read past row_bytes trips ASan immediately.
    size_t tight_lin_sz = (total_rows - 1) * pitch + rb;

    uint8_t *bl_raw  = xmalloc((size_t)L.size + unalign_shift);
    uint8_t *bl_src  = bl_raw + unalign_shift;
    uint8_t *lin_raw = xmalloc(tight_lin_sz + unalign_shift);
    uint8_t *lin_got = lin_raw + unalign_shift;
    uint8_t *lin_ref = xmalloc(tight_lin_sz);

    fill_pattern(bl_src, (size_t)L.size, seed);
    // Fill linear buffers with canary bytes (including inter-row pitch gaps [rb..pitch-1]).
    memset(lin_got, 0xA5, tight_lin_sz);
    memset(lin_ref, 0xA5, tight_lin_sz);

    rc = nvn_deswizzle(d, level, layer, bl_src, lin_got, pitch);
    CHECK(rc == 0, "nvn_deswizzle returned non-zero");
    ref_deswizzle_scalar(d, level, layer, bl_src, lin_ref, pitch);
    CHECK(memcmp(lin_got, lin_ref, tight_lin_sz) == 0,
          "nvn_deswizzle mismatch vs scalar nvn_bl_offset or pitch-gap canary clobbered");

    // Verify nvn_swizzle against scalar reference with sentinel padding bytes across entire L.size.
    uint8_t *sw_raw = xmalloc((size_t)L.size + unalign_shift);
    uint8_t *sw_got = sw_raw + unalign_shift;
    uint8_t *sw_ref = xmalloc((size_t)L.size);
    fill_pattern(sw_ref, (size_t)L.size, seed ^ 0x55AA55AAu);
    memcpy(sw_got, sw_ref, (size_t)L.size);

    rc = nvn_swizzle(d, level, layer, lin_got, pitch, sw_got);
    CHECK(rc == 0, "nvn_swizzle returned non-zero");
    ref_swizzle_scalar(d, level, layer, lin_got, pitch, sw_ref);
    CHECK(memcmp(sw_got, sw_ref, (size_t)L.size) == 0,
          "nvn_swizzle mismatch vs scalar nvn_bl_offset or GOB padding clobbered");

    // Verify full round-trip deswizzle(swizzle(lin)) == lin on tight buffer.
    uint8_t *lin_rt = xmalloc(tight_lin_sz);
    memset(lin_rt, 0xA5, tight_lin_sz);
    rc = nvn_deswizzle(d, level, layer, sw_got, lin_rt, pitch);
    CHECK(rc == 0 && memcmp(lin_rt, lin_ref, tight_lin_sz) == 0,
          "deswizzle(swizzle(lin)) round-trip mismatch");

    free(lin_rt);
    free(sw_ref);
    free(sw_raw);
    free(lin_ref);
    free(lin_raw);
    free(bl_raw);
}

// 1. Exhaustive widths 1..197 B x heights 1..25 rows for both gob2=0 and gob2=1.
static void test_widths_and_heights(void) {
    static const size_t extra_pitches[] = {0, 1, 3, 17, 63};
    uint32_t seed = 1;
    for (int gob2 = 0; gob2 <= 1; gob2++) {
        nvn_gob_switch2 = gob2;
        for (uint32_t w = 1; w <= 197; w++) {
            for (uint32_t h = 1; h <= 25; h++) {
                // Use R8 (format=0x01, 1 bpb) so row_bytes == w and rows == h exactly.
                nvn_texdesc d = {1, 0x01, 0, 1, w, h, 1, 1, 0, 0};
                size_t pext = extra_pitches[(w + h) % 5];
                size_t shift = (w + h) & 3u;
                verify_desc(&d, 0, 0, pext, shift, seed++);
            }
        }
        // Also sweep all odd pitches & alignments on critical GOB boundary widths (1, 15, 16, 17, 63, 64, 65, 127, 128, 129, 191, 192, 197)
        static const uint32_t crit_w[] = {1, 15, 16, 17, 31, 32, 33, 48, 63, 64, 65, 79, 80, 127, 128, 129, 191, 192, 197};
        static const uint32_t crit_h[] = {1, 4, 7, 8, 9, 15, 16, 17, 24, 25};
        for (size_t wi = 0; wi < sizeof(crit_w) / sizeof(crit_w[0]); wi++) {
            for (size_t hi = 0; hi < sizeof(crit_h) / sizeof(crit_h[0]); hi++) {
                nvn_texdesc d = {1, 0x01, 0, 1, crit_w[wi], crit_h[hi], 1, 1, 0, 0};
                for (size_t pi = 0; pi < sizeof(extra_pitches) / sizeof(extra_pitches[0]); pi++)
                    verify_desc(&d, 0, 0, extra_pitches[pi], pi, seed++);
            }
        }
    }
}

// 2. Explicit tileH = 0..5 across 2D heights tall enough to exercise every block height (including multi-block rows).
static void test_tile_heights(void) {
    static const uint32_t widths[] = {13, 64, 65, 128, 193, 256, 319};
    uint32_t seed = 0x20000;
    for (int gob2 = 0; gob2 <= 1; gob2++) {
        nvn_gob_switch2 = gob2;
        for (unsigned th = 0; th <= 5; th++) {
            // Heights: exact 1 block, 1 block + 1, 1 block + 7, 1 block + 8, 2 blocks + 3 (ensuring adj_tile keeps th).
            uint32_t bh_rows = 8u << th;
            uint32_t heights[4] = {
                bh_rows,
                bh_rows + 1,
                bh_rows + 7,
                bh_rows + 11,
            };
            for (size_t hi = 0; hi < 4; hi++) {
                for (size_t wi = 0; wi < sizeof(widths) / sizeof(widths[0]); wi++) {
                    // pkg_layout = 1 + tileH
                    nvn_texdesc d = {1, 0x01, 0, 1, widths[wi], heights[hi], 1, 1, 0, (int)(1u + th)};
                    uint32_t rb, rows, slices, bpb; uint64_t base; unsigned got_th, got_td;
                    int rc = nvn_deswizzle_geom(&d, 0, 0, &rb, &rows, &slices, &base, &got_th, &got_td, &bpb);
                    CHECK(rc == 0 && got_th == th && got_td == 0, "expected exact tileH in test_tile_heights");
                    verify_desc(&d, 0, 0, (wi + hi) & 1u ? 7 : 0, (wi & 3u), seed++);
                }
            }
        }
    }
}

// 3. 3D textures with tileD = 0..3 and tileH = 0..3 across non-power-of-two depths and odd pitches.
static void test_3d_slices(void) {
    static const uint32_t widths[] = {19, 64, 77, 128, 145};
    static const uint32_t heights[] = {7, 8, 13, 24, 35};
    uint32_t seed = 0x30000;
    for (int gob2 = 0; gob2 <= 1; gob2++) {
        nvn_gob_switch2 = gob2;
        for (unsigned td = 0; td <= 3; td++) {
            uint32_t bd = 1u << td;
            uint32_t depths[3] = {bd, bd + 1, bd + 3};
            for (unsigned th = 0; th <= 2; th++) {
                for (size_t di = 0; di < 3; di++) {
                    uint32_t w = widths[(td + th + di) % 5];
                    uint32_t h = heights[(td * 2 + th + di) % 5];
                    // Ensure h > 8 << (th - 1) if th > 0 so adj_tile keeps th
                    if (th > 0 && h <= (8u << (th - 1))) h = (8u << th) + 3;
                    int pkg = (int)(1u + th + (td << 4));
                    nvn_texdesc d = {2, 0x01, 0, 1, w, h, depths[di], 2, 0, pkg};
                    uint32_t rb, rows, slices, bpb; uint64_t base; unsigned got_th, got_td;
                    int rc = nvn_deswizzle_geom(&d, 0, 0, &rb, &rows, &slices, &base, &got_th, &got_td, &bpb);
                    CHECK(rc == 0 && got_td == td, "expected exact tileD in test_3d_slices");
                    verify_desc(&d, 0, 0, 5, 1, seed++);
                    verify_desc(&d, 1, 0, 3, 2, seed++);
                }
            }
        }
    }
}

// 4. nvn_deswizzle_from on tight sub-storage buffers (mip tails + multi-layer arrays).
static void test_deswizzle_from(void) {
    static const nvn_texdesc descs[] = {
        {1, 0x25, 0,    1, 137, 93,  1, 5, 0, 0},  // RGBA8 2D with mips
        {1, 0x4D, 0,    1, 253, 197, 1, 5, 0, 0},  // BC7 2D odd dimensions
        {4, 0x7D, 0x20, 1, 300, 200, 3, 4, 0, 0},  // ASTC 6x6 sparse 2D array
        {2, 0x25, 0,    1, 37,  29, 11, 3, 0, 0},  // RGBA8 3D with mips
    };
    uint32_t seed = 0x40000;
    for (int gob2 = 0; gob2 <= 1; gob2++) {
        nvn_gob_switch2 = gob2;
        for (size_t di = 0; di < sizeof(descs) / sizeof(descs[0]); di++) {
            const nvn_texdesc *d = &descs[di];
            nvn_texlayout L;
            nvn_tex_layout(d, &L);
            uint8_t *full_bl = xmalloc((size_t)L.size);
            fill_pattern(full_bl, (size_t)L.size, seed++);

            for (unsigned layer = 0; layer < L.layers; layer++) {
                for (unsigned lvl = 0; lvl < d->levels; lvl++) {
                    uint32_t rb, rows, slices, bpb; uint64_t base; unsigned th, td;
                    int rc = nvn_deswizzle_geom(d, lvl, layer, &rb, &rows, &slices, &base, &th, &td, &bpb);
                    CHECK(rc == 0, "deswizzle_from geom failed");
                    size_t pitch = (size_t)rb + 11;
                    size_t total_rows = (size_t)slices * rows;
                    size_t tight_lin_sz = (total_rows - 1) * pitch + rb;

                    // Allocate tight tail starting at exact `base` (any access before base trips ASan!)
                    size_t tail_sz = (size_t)(L.size - base);
                    uint8_t *tail_bl = xmalloc(tail_sz);
                    memcpy(tail_bl, full_bl + base, tail_sz);

                    uint8_t *got = xmalloc(tight_lin_sz);
                    uint8_t *ref = xmalloc(tight_lin_sz);
                    memset(got, 0x5C, tight_lin_sz);
                    memset(ref, 0x5C, tight_lin_sz);

                    rc = nvn_deswizzle_from(d, lvl, layer, tail_bl, base, got, pitch);
                    CHECK(rc == 0, "nvn_deswizzle_from returned non-zero");
                    ref_deswizzle_scalar(d, lvl, layer, full_bl, ref, pitch);
                    CHECK(memcmp(got, ref, tight_lin_sz) == 0, "nvn_deswizzle_from mismatch");

                    // Also verify negative error when src_at > base
                    if (base > 0) {
                        rc = nvn_deswizzle_from(d, lvl, layer, tail_bl, base + 1, got, pitch);
                        CHECK(rc == -1, "nvn_deswizzle_from should fail when src_at > base");
                    }

                    free(ref);
                    free(got);
                    free(tail_bl);
                }
            }
            free(full_bl);
        }
    }
}

// 5. nvn_deswizzle_tile on full 64 KB sparse tiles AND clipped right/bottom/corner edge tiles + OOB tiles.
static void test_deswizzle_tile(void) {
    // Test sparse textures covering tileH = 0..5 (via packaged layout and automatic sparse tile shapes)
    // and widths/heights that produce full tiles, partial right-edge tiles (<64 B, 64..trb-1 B, odd byte widths),
    // partial bottom-edge tiles (1..7, 8..trows-1 rows), and corner-clipped tiles.
    struct {
        int fmt;
        uint32_t w, h;
        int pkg;
    } cases[] = {
        {0x25, 192,  140, 0},          // RGBA8 auto sparse (th=4, trb=512 B, trows=128) -> clipped right & bottom
        {0x4D, 533,  301, 0},          // BC7 auto sparse (th=3, trb=1024 B, trows=64) -> odd block edges
        {0x01, 300,  270, 0},          // R8 auto sparse (th=5, trb=256 B, trows=256) -> clipped right (44 B) & bottom (14 rows)
        {0x01, 256 + 1,   256 + 1, 0}, // R8 1-byte right clip & 1-row bottom clip
        {0x01, 256 + 63,  256 + 7, 0}, // R8 63-byte right clip & 7-row bottom clip
        {0x01, 256 + 65,  256 + 9, 0}, // R8 65-byte right clip (1 full GOB + 1 B) & 9-row bottom clip
        {0x01, 8200, 9,   1 + 0},      // th=0 (trb=8192 B, trows=8) -> full tile + 8 B right clip + 1 row bottom clip
        {0x01, 4165, 25,  1 + 1},      // th=1 (trb=4096 B, trows=16) -> 69 B right clip + 9 row bottom clip
        {0x01, 2113, 41,  1 + 2},      // th=2 (trb=2048 B, trows=32) -> 65 B right clip + 9 row bottom clip
        {0x01, 1088, 75,  1 + 3},      // th=3 (trb=1024 B, trows=64) -> 64 B right clip + 11 row bottom clip
        {0x01, 577,  135, 1 + 4},      // th=4 (trb=512 B, trows=128) -> 65 B right clip + 7 row bottom clip
        {0x01, 323,  265, 1 + 5},      // th=5 (trb=256 B, trows=256) -> 67 B right clip + 9 row bottom clip
    };
    uint32_t seed = 0x50000;
    for (int gob2 = 0; gob2 <= 1; gob2++) {
        nvn_gob_switch2 = gob2;
        for (size_t ci = 0; ci < sizeof(cases) / sizeof(cases[0]); ci++) {
            nvn_texdesc d = {1, cases[ci].fmt, 0x20, 1, cases[ci].w, cases[ci].h, 1, 1, 0, cases[ci].pkg};
            uint32_t rb, rows, slices, bpb; uint64_t base; unsigned th, td;
            int rc = nvn_deswizzle_geom(&d, 0, 0, &rb, &rows, &slices, &base, &th, &td, &bpb);
            CHECK(rc == 0 && td == 0, "sparse tile geom failed");
            uint32_t trb = (128u >> th) * 64, trows = 8u << th;
            uint32_t tiles_x = (rb + trb - 1) / trb;
            uint32_t tiles_y = (rows + trows - 1) / trows;

            // Test every tile (including full, right-edge, bottom-edge, corner) + 1 out-of-bounds tile in x & y
            for (uint32_t ty = 0; ty <= tiles_y; ty++) {
                for (uint32_t tx = 0; tx <= tiles_x; tx++) {
                    uint8_t *tile = xmalloc(65536);
                    fill_pattern(tile, 65536, seed++);

                    uint64_t x0 = (uint64_t)tx * trb, y0 = (uint64_t)ty * trows;
                    if (x0 >= rb || y0 >= rows) {
                        uint8_t dummy[64];
                        uint32_t wb = 99, nr = 99;
                        rc = nvn_deswizzle_tile(&d, 0, tx, ty, tile, dummy, 64, &wb, &nr);
                        CHECK(rc == 0 && wb == 0 && nr == 0, "OOB tile should return 0 with wb=0, nrows=0");
                        free(tile);
                        continue;
                    }

                    uint32_t exp_w = (rb - (uint32_t)x0 < trb) ? (rb - (uint32_t)x0) : trb;
                    uint32_t exp_h = (rows - (uint32_t)y0 < trows) ? (rows - (uint32_t)y0) : trows;
                    size_t pitch = (size_t)exp_w + ((tx + ty) & 1u ? 13 : 0);
                    size_t tight_sz = (size_t)(exp_h - 1) * pitch + exp_w;

                    uint8_t *got = xmalloc(tight_sz);
                    uint8_t *ref = xmalloc(tight_sz);
                    memset(got, 0x3C, tight_sz);
                    memset(ref, 0x3C, tight_sz);

                    uint32_t wb = 0, nr = 0;
                    rc = nvn_deswizzle_tile(&d, 0, tx, ty, tile, got, pitch, &wb, &nr);
                    CHECK(rc == 0 && wb == exp_w && nr == exp_h, "nvn_deswizzle_tile dims/rc mismatch");

                    // Scalar reference using nvn_bl_offset on a single-tile surface of (trb x trows, th, td=0)
                    for (uint32_t y = 0; y < exp_h; y++) {
                        uint8_t *row = ref + (size_t)y * pitch;
                        for (uint32_t x = 0; x < exp_w; x++)
                            row[x] = tile[nvn_bl_offset(x, y, 0, trb, trows, th, 0)];
                    }
                    CHECK(memcmp(got, ref, tight_sz) == 0, "nvn_deswizzle_tile mismatch vs scalar nvn_bl_offset");

                    free(ref);
                    free(got);
                    free(tile);
                }
            }
        }
    }
}

int main(void) {
    test_widths_and_heights();
    test_tile_heights();
    test_3d_slices();
    test_deswizzle_from();
    test_deswizzle_tile();
    printf("t_w25_deswizzle_simd: %llu checks, %llu failed\n",
           (unsigned long long)g_checks, (unsigned long long)g_failed);
    return g_failed ? 1 : 0;
}
