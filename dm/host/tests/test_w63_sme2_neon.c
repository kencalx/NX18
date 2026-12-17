// Wave 63 Track 4 unit tests: FEAT_SME2 SSVE + wide-NEON kernels (TexAneNet accum/norm,
// BC7 modes 0-7 decode, I420->RGBA & UV interleave, vconv_fill, rgb3_pack, audren fused
// 48 kHz mix+clamp, LZ4 64B NEON bulk match copy, and seedds/nxnative 69ce536 movie cap-lift hysteresis).
#include "../hle.h"
#undef HLE_FORCE
#define HLE_FORCE(mangled, why, ret, cname, ...) static ret cname(__VA_ARGS__)
#define DM_COPY_BIG_WEAK_DEFINED 1
#define DM_FAST_NV12_TO_RGBA_WEAK_DEFINED 1
#define DM_FAST_I420_WEAK_DEFINED 1
#include "../../gfx/nvn/dm_copy.h"
#include "../hle_movie.c"

#define DM_TEST_AUDREN_SIMD 1
#include "../hle_audren.c"

#include <assert.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

// Stubs required by hle_movie.c + hle.c when compiled standalone with -Wl,-dead_strip
static uint64_t g_test_now_ns = 1000000000ull;
uint64_t now_ns(void) { return g_test_now_ns; }
__thread _Atomic int dm_host_work;
void dm_host_lock(pthread_mutex_t *m) { pthread_mutex_lock(m); }
void *dm_guest_thread_spawn(void (*fn)(void *), void *arg, int prio, size_t stack_size) { (void)fn; (void)arg; (void)prio; (void)stack_size; return NULL; }
void dm_host_helper_qos(qos_class_t q) { (void)q; }
void dm_guest_write_prepare(void *p, size_t n) { (void)p; (void)n; }
void mavc_drop(mavc *a) { (void)a; }
mavc *mavc_new(struct movie_vt_control *c) { (void)c; abort(); }
void mavc_free(mavc *a) { (void)a; abort(); }
void mavc_set_rgba(mavc *a) { (void)a; abort(); }
int mavc_decode(mavc *a, const uint8_t *p, int n, int64_t pts_us) { (void)a; (void)p; (void)n; (void)pts_us; abort(); }
int mavc_take(mavc *a, int flush, uint8_t *nv12, int w, int h, int64_t *pts_us) { (void)a; (void)flush; (void)nv12; (void)w; (void)h; (void)pts_us; abort(); }
mvpx *mvpx_new(int vp9, unsigned w, unsigned h, struct movie_vt_control *c) { (void)vp9; (void)w; (void)h; (void)c; abort(); }
void mvpx_free(mvpx *v) { (void)v; abort(); }
int mvpx_decode(mvpx *v, const uint8_t *p, size_t n, const vpx_image_t **out) { (void)v; (void)p; (void)n; (void)out; abort(); }
const char *mvpx_error(mvpx *v) { (void)v; return ""; }

// Direct symbol from dm/host/hle.c
extern int dm_lz4_decode_block(const char *src, char *dst, int compressedSize,
                               int targetOutputSize, int dstCapacity, int partial,
                               const char *dictStart, int dictSize);

static uint64_t g_rng = 0x9e3779b97f4a7c15ull;
static uint32_t xorshift32(void) {
    uint64_t x = g_rng;
    x ^= x << 13;
    x ^= x >> 7;
    x ^= x << 17;
    g_rng = x;
    return (uint32_t)(x >> 32);
}

static uint16_t f32_to_f16_u16(float v) {
    _Float16 h = (_Float16)v;
    uint16_t u;
    memcpy(&u, &h, 2);
    return u;
}

static float f16_u16_to_f32(uint16_t u) {
    _Float16 h;
    memcpy(&h, &u, 2);
    return (float)h;
}

static int g_pass = 0;

// ---------------------------------------------------------------------------
// 1. TexAneNet overlap-add accumulation & 1/w -> RGBA8 normalization
// ---------------------------------------------------------------------------
static void ref_tex_ane_accum(uint16_t *acc[3], const uint8_t *base,
                              const uint16_t *del[3], const uint16_t *wx,
                              size_t n, uint16_t wy_u16, int fv, uint32_t dz_max) {
    float dz = f16_u16_to_f32((uint16_t)(dz_max & 0xffffu));
    float mx = f16_u16_to_f32((uint16_t)(dz_max >> 16));
    float wy = f16_u16_to_f32(wy_u16);
    for (size_t i = 0; i < n; i++) {
        float w = wx ? (f16_u16_to_f32(wx[i]) * wy) : wy;
        for (int c = 0; c < 3; c++) {
            float d = f16_u16_to_f32(del[c][i]);
            float ad = fabsf(d);
            if (!isfinite(d) || ad < dz || ad > mx) d = 0.0f;
            float v = (float)base[i * 4 + c] * (1.0f / 255.0f) + d;
            if (v < 0.0f) v = 0.0f;
            if (v > 1.0f) v = 1.0f;
            float out = fv ? (v * w) : (f16_u16_to_f32(acc[c][i]) + v * w);
            acc[c][i] = f32_to_f16_u16(out);
        }
    }
}

static void ref_tex_ane_norm(uint8_t *dst, const uint8_t *base,
                             const uint16_t *acc[3], const uint16_t *inv_wx,
                             size_t n, uint16_t rsc_u16) {
    float rsc = f16_u16_to_f32(rsc_u16);
    for (size_t i = 0; i < n; i++) {
        float sc = inv_wx ? (f16_u16_to_f32(inv_wx[i]) * rsc) : rsc;
        for (int c = 0; c < 3; c++) {
            float v = f16_u16_to_f32(acc[c][i]) * sc;
            if (!isfinite(v) || v < 0.0f) v = 0.0f;
            if (v > 255.0f) v = 255.0f;
            dst[i * 4 + c] = (uint8_t)lrintf(v);
        }
        dst[i * 4 + 3] = base[i * 4 + 3];
    }
}

static void test_tex_ane_accum_norm(void) {
    const size_t sizes[] = { 1, 7, 15, 16, 17, 63, 64, 65, 127, 128, 257, 4103 };
    const size_t nsz = sizeof(sizes) / sizeof(sizes[0]);
    const size_t maxn = 4200;
    uint8_t *base_raw = (uint8_t *)malloc(maxn * 4 + 16);
    uint8_t *out_got = (uint8_t *)malloc(maxn * 4 + 16);
    uint8_t *out_ref = (uint8_t *)malloc(maxn * 4 + 16);
    uint16_t *del_buf[3], *acc_got[3], *acc_ref[3];
    uint16_t *wx_buf = (uint16_t *)malloc((maxn + 8) * 2);
    uint16_t *iwx_buf = (uint16_t *)malloc((maxn + 8) * 2);
    for (int c = 0; c < 3; c++) {
        del_buf[c] = (uint16_t *)malloc((maxn + 8) * 2);
        acc_got[c] = (uint16_t *)malloc((maxn + 8) * 2);
        acc_ref[c] = (uint16_t *)malloc((maxn + 8) * 2);
    }

    for (size_t si = 0; si < nsz; si++) {
        size_t n = sizes[si];
        size_t mis = (si & 1u) ? 1u : 0u;
        uint8_t *base = base_raw + mis * 4u;
        uint8_t *og = out_got + mis * 4u;
        uint8_t *or_ = out_ref + mis * 4u;
        uint16_t *wx = wx_buf + mis;
        uint16_t *iwx = iwx_buf + mis;
        uint16_t *ag[3] = { acc_got[0] + mis, acc_got[1] + mis, acc_got[2] + mis };
        uint16_t *ar[3] = { acc_ref[0] + mis, acc_ref[1] + mis, acc_ref[2] + mis };
        const uint16_t *dl[3] = { del_buf[0] + mis, del_buf[1] + mis, del_buf[2] + mis };

        for (size_t i = 0; i < n; i++) {
            for (int c = 0; c < 4; c++) base[i * 4 + c] = (uint8_t)(xorshift32() & 0xffu);
            wx[i] = f32_to_f16_u16((float)((i % 16) + 1) / 17.0f);
            iwx[i] = f32_to_f16_u16(0.5f + 0.5f * ((float)(i % 17) / 16.0f));
            for (int c = 0; c < 3; c++) {
                float d;
                if ((i % 29) == 0) d = 0.002f;
                else if ((i % 31) == 0) d = NAN;
                else if ((i % 37) == 0) d = INFINITY;
                else if ((i % 41) == 0) d = -INFINITY;
                else d = ((float)(int32_t)(xorshift32() % 401u) - 200.0f) * 0.002f;
                del_buf[c][mis + i] = f32_to_f16_u16(d);
            }
        }
        uint16_t wy1 = f32_to_f16_u16(0.625f);
        uint16_t wy2 = f32_to_f16_u16(0.375f);
        uint16_t rsc = f32_to_f16_u16(255.0f);

        for (int use_wx = 0; use_wx < 2; use_wx++) {
            const uint16_t *wxp = use_wx ? wx : NULL;
            assert(dm_tex_ane_accum_f16(ag[0], ag[1], ag[2], base, dl[0], dl[1], dl[2], wxp, n, wy1, 1, DM_TEX_ANE_DZ_MAX_F16) == 1);
            ref_tex_ane_accum(ar, base, dl, wxp, n, wy1, 1, DM_TEX_ANE_DZ_MAX_F16);
            assert(dm_tex_ane_accum_f16(ag[0], ag[1], ag[2], base, dl[0], dl[1], dl[2], wxp, n, wy2, 0, DM_TEX_ANE_DZ_MAX_F16) == 1);
            ref_tex_ane_accum(ar, base, dl, wxp, n, wy2, 0, DM_TEX_ANE_DZ_MAX_F16);

            for (size_t i = 0; i < n; i++) {
                for (int c = 0; c < 3; c++) {
                    float fg = f16_u16_to_f32(ag[c][i]);
                    float fr = f16_u16_to_f32(ar[c][i]);
                    assert(isfinite(fg) && fabsf(fg - fr) <= 0.004f);
                }
            }

            const uint16_t *iwxp = use_wx ? iwx : NULL;
            const uint16_t *ar_c[3] = { ar[0], ar[1], ar[2] };
            assert(dm_tex_ane_norm_rgba8(og, base, ar[0], ar[1], ar[2], iwxp, n, rsc) == 1);
            ref_tex_ane_norm(or_, base, ar_c, iwxp, n, rsc);
            for (size_t i = 0; i < n; i++) {
                assert(og[i * 4 + 3] == base[i * 4 + 3]);
                for (int c = 0; c < 3; c++) assert(abs((int)og[i * 4 + c] - (int)or_[i * 4 + c]) <= 1);
            }
        }
    }
    free(base_raw); free(out_got); free(out_ref); free(wx_buf); free(iwx_buf);
    for (int c = 0; c < 3; c++) { free(del_buf[c]); free(acc_got[c]); free(acc_ref[c]); }
    printf("  [PASS] tex_ane_accum_f16 & tex_ane_norm_rgba8 (SSVE + NEON, 12 sizes incl. odd/unaligned)\n");
    g_pass++;
}

// ---------------------------------------------------------------------------
// 2. BC7 (modes 0-7 + invalid mode 0x00)
// ---------------------------------------------------------------------------
static uint32_t ref_bc7_bits(const uint8_t b[16], int *pos, int n) {
    uint32_t v = 0;
    for (int k = 0; k < n; k++) {
        int p = (*pos)++;
        v |= ((uint32_t)((b[p >> 3] >> (p & 7)) & 1u)) << k;
    }
    return v;
}

static void ref_bc7_block(const uint8_t blk[16], uint8_t out[64]) {
    static const uint16_t p2[64] = {
        0xccccu,0x8888u,0xeeeeu,0xecc8u,0xc880u,0xfeecu,0xfec8u,0xec80u,
        0xc800u,0xffecu,0xfe80u,0xe800u,0xffe8u,0xff00u,0xfff0u,0xf000u,
        0xf710u,0x008eu,0x7100u,0x08ceu,0x008cu,0x7310u,0x3100u,0x8cceu,
        0x088cu,0x3110u,0x6666u,0x366cu,0x17e8u,0x0ff0u,0x718eu,0x399cu,
        0xaaaau,0xf0f0u,0x5a5au,0x33ccu,0x3c3cu,0x55aau,0x9696u,0xa55au,
        0x73ceu,0x13c8u,0x324cu,0x3bdcu,0x6996u,0xc33cu,0x9966u,0x0660u,
        0x0272u,0x04e4u,0x4e40u,0x2720u,0xc936u,0x936cu,0x39c6u,0x639cu,
        0x9336u,0x9cc6u,0x817eu,0xe718u,0xccf0u,0x0fccu,0x7744u,0xee22u,
    };
    static const uint32_t p3[64] = {
        0xaa685050u,0x6a5a5040u,0x5a5a4200u,0x5450a0a8u,0xa5a50000u,0xa0a05050u,0x5555a0a0u,0x5a5a5050u,
        0xaa550000u,0xaa555500u,0xaaaa5500u,0x90909090u,0x94949494u,0xa4a4a4a4u,0xa9a59450u,0x2a0a4250u,
        0xa5945040u,0x0a425054u,0xa5a5a500u,0x55a0a0a0u,0xa8a85454u,0x6a6a4040u,0xa4a45000u,0x1a1a0500u,
        0x0050a4a4u,0xaaa59090u,0x14696914u,0x69691400u,0xa08585a0u,0xaa821414u,0x50a4a450u,0x6a5a0200u,
        0xa9a58000u,0x5090a0a8u,0xa8a09050u,0x24242424u,0x00aa5500u,0x24924924u,0x24499224u,0x50a50a50u,
        0x500aa550u,0xaaaa4444u,0x66660000u,0xa5a0a5a0u,0x50a050a0u,0x69286928u,0x44aaaa44u,0x66666600u,
        0xaa444444u,0x54a854a8u,0x95809580u,0x96969600u,0xa85454a8u,0x80959580u,0xaa141414u,0x96960000u,
        0xaaaa1414u,0xa05050a0u,0xa0a5a5a0u,0x96000000u,0x40804080u,0xa9a8a9a8u,0xaaaaaa44u,0x2a4a5254u,
    };
    static const uint8_t a2[64] = {
        15,15,15,15,15,15,15,15, 15,15,15,15,15,15,15,15,
        15, 2, 8, 2, 2, 8, 8,15,  2, 8, 2, 2, 8, 8, 2, 2,
        15,15, 6, 8, 2, 8,15,15,  2, 8, 2, 2, 2,15,15, 6,
         6, 2, 6, 8,15,15, 2, 2, 15,15,15,15,15, 2, 2,15,
    };
    static const uint8_t a3a[64] = {
         3, 3,15,15, 8, 3,15,15,  8, 8, 6, 6, 6, 5, 3, 3,
         3, 3, 8,15, 3, 3, 6,10,  5, 8, 8, 6, 8, 5,15,15,
         8,15, 3, 5, 6,10, 8,15, 15, 3,15, 5,15,15,15,15,
         3,15, 5, 5, 5, 8, 5,10,  5,10, 8,13,15,12, 3, 3,
    };
    static const uint8_t a3b[64] = {
        15, 8, 8, 3,15,15, 3, 8, 15,15,15,15,15,15,15, 8,
        15, 8,15, 3,15, 8,15, 8,  3,15, 6,10,15,15,10, 8,
        15, 3,15,10,10, 8, 9,10,  6,15, 8,15, 3, 6, 6, 8,
        15, 3,15,15,15,15,15,15, 15,15,15,15, 3,15,15, 8,
    };
    static const uint8_t w2[4] = {0,21,43,64}, w3[8] = {0,9,18,27,37,46,55,64}, w4[16] = {0,4,9,13,17,21,26,30,34,38,43,47,51,55,60,64};
    static const int cfg[8][10] = {
        {3,4,0,0,4,0,1,0,3,0}, {2,6,0,0,6,0,0,1,3,0}, {3,6,0,0,5,0,0,0,2,0}, {2,6,0,0,7,0,1,0,2,0},
        {1,0,2,1,5,6,0,0,2,3}, {1,0,2,0,7,8,0,0,2,2}, {1,0,0,0,7,7,1,0,4,0}, {2,6,0,0,5,5,1,0,2,0},
    };
    if (blk[0] == 0) { memset(out, 0, 64); return; }
    int mode = __builtin_ctz(blk[0]), pos = mode + 1;
    int ns=cfg[mode][0], pb=cfg[mode][1], rb=cfg[mode][2], isb=cfg[mode][3];
    int cb=cfg[mode][4], ab=cfg[mode][5], epb=cfg[mode][6], spb=cfg[mode][7], ib=cfg[mode][8], ib2=cfg[mode][9];
    uint32_t part = pb ? ref_bc7_bits(blk, &pos, pb) : 0;
    uint32_t rot  = rb ? ref_bc7_bits(blk, &pos, rb) : 0;
    uint32_t isel = isb ? ref_bc7_bits(blk, &pos, isb) : 0;
    uint32_t r[6], g[6], b[6], a[6];
    for (int i = 0; i < 2 * ns; i++) r[i] = ref_bc7_bits(blk, &pos, cb);
    for (int i = 0; i < 2 * ns; i++) g[i] = ref_bc7_bits(blk, &pos, cb);
    for (int i = 0; i < 2 * ns; i++) b[i] = ref_bc7_bits(blk, &pos, cb);
    for (int i = 0; i < 2 * ns; i++) a[i] = ab ? ref_bc7_bits(blk, &pos, ab) : 255;
    if (epb) {
        for (int i = 0; i < 2 * ns; i++) {
            uint32_t p = ref_bc7_bits(blk, &pos, 1);
            r[i] = (r[i] << 1) | p; g[i] = (g[i] << 1) | p; b[i] = (b[i] << 1) | p;
            if (ab) a[i] = (a[i] << 1) | p;
        }
    } else if (spb) {
        for (int s = 0; s < ns; s++) {
            uint32_t p = ref_bc7_bits(blk, &pos, 1);
            for (int e = 0; e < 2; e++) {
                r[2*s+e] = (r[2*s+e]<<1)|p; g[2*s+e] = (g[2*s+e]<<1)|p; b[2*s+e] = (b[2*s+e]<<1)|p;
            }
        }
    }
    int cbits = cb + epb + spb, abits = ab ? ab + epb + spb : 8;
    for (int i = 0; i < 2 * ns; i++) {
        r[i] = (r[i] << (8 - cbits)) | (r[i] >> (2 * cbits - 8));
        g[i] = (g[i] << (8 - cbits)) | (g[i] >> (2 * cbits - 8));
        b[i] = (b[i] << (8 - cbits)) | (b[i] >> (2 * cbits - 8));
        if (ab) a[i] = (a[i] << (8 - abits)) | (a[i] >> (2 * abits - 8));
    }
    int an1 = (ns == 2) ? a2[part] : (ns == 3) ? a3a[part] : -1;
    int an2 = (ns == 3) ? a3b[part] : -1;
    uint32_t idx1[16], idx2[16];
    for (int i = 0; i < 16; i++) idx1[i] = ref_bc7_bits(blk, &pos, ib - ((i==0||i==an1||i==an2)?1:0));
    if (ib2) for (int i = 0; i < 16; i++) idx2[i] = ref_bc7_bits(blk, &pos, ib2 - ((i==0)?1:0));
    assert(pos == 128);
    const uint8_t *wt1 = ib==2?w2:ib==3?w3:w4;
    const uint8_t *wt2 = ib2==2?w2:w3;
    for (int i = 0; i < 16; i++) {
        int s = (ns == 1) ? 0 : (ns == 2) ? (int)((p2[part] >> i) & 1u) : (int)((p3[part] >> (2 * i)) & 3u);
        uint32_t wc = ib2 ? (isel ? wt2[idx2[i]] : wt1[idx1[i]]) : wt1[idx1[i]];
        uint32_t wa = ib2 ? (isel ? wt1[idx1[i]] : wt2[idx2[i]]) : wt1[idx1[i]];
        uint8_t rv = (uint8_t)(((64-wc)*r[2*s] + wc*r[2*s+1] + 32) >> 6);
        uint8_t gv = (uint8_t)(((64-wc)*g[2*s] + wc*g[2*s+1] + 32) >> 6);
        uint8_t bv = (uint8_t)(((64-wc)*b[2*s] + wc*b[2*s+1] + 32) >> 6);
        uint8_t av = ab ? (uint8_t)(((64-wa)*a[2*s] + wa*a[2*s+1] + 32) >> 6) : 255;
        if (rot == 1) { uint8_t t=rv; rv=av; av=t; }
        else if (rot == 2) { uint8_t t=gv; gv=av; av=t; }
        else if (rot == 3) { uint8_t t=bv; bv=av; av=t; }
        out[i*4+0] = rv; out[i*4+1] = gv; out[i*4+2] = bv; out[i*4+3] = av;
    }
}

static void test_bc7_decode(void) {
    const uint32_t nblk = 256;
    uint8_t blocks[256 * 16];
    for (uint32_t b = 0; b < nblk; b++) {
        for (int j = 0; j < 16; j++) blocks[b * 16 + j] = (uint8_t)(xorshift32() & 0xffu);
        if (b == 0) {
            blocks[0] = 0;
        } else {
            int mode = (int)((b - 1) & 7u);
            blocks[b * 16 + 0] = (uint8_t)((blocks[b * 16 + 0] & ~(uint8_t)((1u << (mode + 1)) - 1u)) | (1u << mode));
        }
    }
    uint8_t got[64 * 64 * 4], ref[64 * 64 * 4];
    assert(dm_fast_decode_bc7_try(got, 64 * 4, blocks, 64, 64) == 1);
    for (uint32_t by = 0; by < 16; by++) {
        for (uint32_t bx = 0; bx < 16; bx++) {
            uint8_t tmp[64];
            ref_bc7_block(blocks + (by * 16 + bx) * 16, tmp);
            for (uint32_t ty = 0; ty < 4; ty++)
                memcpy(ref + ((by * 4 + ty) * 64 + bx * 4) * 4, tmp + ty * 16, 16);
        }
    }
    assert(memcmp(got, ref, sizeof(got)) == 0);

    uint8_t odd_got[19 * 132], odd_ref[19 * 132];
    memset(odd_got, 0x5a, sizeof odd_got);
    memset(odd_ref, 0x5a, sizeof odd_ref);
    assert(dm_fast_decode_bc7_try(odd_got, 132, blocks, 29, 19) == 1);
    for (uint32_t by = 0; by < 5; by++) {
        for (uint32_t bx = 0; bx < 8; bx++) {
            uint8_t tmp[64];
            ref_bc7_block(blocks + (by * 8 + bx) * 16, tmp);
            uint32_t my = (19 - by * 4 < 4) ? (19 - by * 4) : 4;
            uint32_t mx = (29 - bx * 4 < 4) ? (29 - bx * 4) : 4;
            for (uint32_t ty = 0; ty < my; ty++)
                memcpy(odd_ref + (by * 4 + ty) * 132 + bx * 16, tmp + ty * 16, mx * 4);
        }
    }
    assert(memcmp(odd_got, odd_ref, sizeof odd_got) == 0);
    printf("  [PASS] dm_fast_decode_bc7_try (modes 0-7 + invalid mode + 29x19 odd tail: 0-bit exact)\n");
    g_pass++;
}

// ---------------------------------------------------------------------------
// 3. I420 -> RGBA8 and I420 UV -> NV12 interleave (SSVE + NEON)
// ---------------------------------------------------------------------------
static void test_i420_kernels(void) {
    static const int32_t coeffs_list[2][6] = {
        { 76309, 117489, 13975, 34925, 138438, 16 },
        { 65536,  91881, 22553, 46802, 116130,  0 },
    };
    const uint32_t dims[][2] = {
        { 1, 1 }, { 15, 3 }, { 17, 5 }, { 63, 3 }, { 64, 64 }, { 65, 65 }, { 128, 64 }, { 131, 67 }
    };
    for (size_t di = 0; di < sizeof(dims) / sizeof(dims[0]); di++) {
        uint32_t w = dims[di][0], h = dims[di][1];
        uint32_t cw = (w + 1) >> 1, ch = (h + 1) >> 1;
        size_t ystr = w + 13, ustr = cw + 7, vstr = cw + 11, dstr = (size_t)w * 4 + 20;
        uint8_t *yp = (uint8_t *)malloc(ystr * h + 16);
        uint8_t *up = (uint8_t *)malloc(ustr * ch + 16);
        uint8_t *vp = (uint8_t *)malloc(vstr * ch + 16);
        uint8_t *got = (uint8_t *)calloc(dstr * h + 16, 1);
        uint8_t *ref = (uint8_t *)calloc(dstr * h + 16, 1);
        for (size_t i = 0; i < ystr * h; i++) yp[i] = (uint8_t)(xorshift32() & 0xffu);
        for (size_t i = 0; i < ustr * ch; i++) up[i] = (uint8_t)(xorshift32() & 0xffu);
        for (size_t i = 0; i < vstr * ch; i++) vp[i] = (uint8_t)(xorshift32() & 0xffu);

        const int32_t *c = coeffs_list[di & 1u];
        assert(dm_i420_to_rgba(got, dstr, yp, ystr, up, ustr, vp, vstr, w, h, c) == 1);
        for (uint32_t y = 0; y < h; y++) {
            for (uint32_t x = 0; x < w; x++) {
                int l = ((int)yp[y * ystr + x] - c[5]) * c[0];
                int u = (int)up[(y >> 1) * ustr + (x >> 1)] - 128;
                int v = (int)vp[(y >> 1) * vstr + (x >> 1)] - 128;
                int r = (l + c[1] * v + 32768) >> 16;
                int g = (l - c[2] * u - c[3] * v + 32768) >> 16;
                int b = (l + c[4] * u + 32768) >> 16;
                uint8_t *o = ref + y * dstr + x * 4;
                o[0] = (uint8_t)(r < 0 ? 0 : r > 255 ? 255 : r);
                o[1] = (uint8_t)(g < 0 ? 0 : g > 255 ? 255 : g);
                o[2] = (uint8_t)(b < 0 ? 0 : b > 255 ? 255 : b);
                o[3] = 255;
            }
        }
        assert(memcmp(got, ref, dstr * h) == 0);

        size_t uvstr = (size_t)cw * 2 + 19;
        uint8_t *uv_got = (uint8_t *)calloc(uvstr * ch + 16, 1);
        uint8_t *uv_ref = (uint8_t *)calloc(uvstr * ch + 16, 1);
        assert(dm_i420_uv_interleave(uv_got, uvstr, up, ustr, vp, vstr, cw, ch) == 1);
        for (uint32_t y = 0; y < ch; y++) {
            for (uint32_t x = 0; x < cw; x++) {
                uv_ref[y * uvstr + x * 2 + 0] = up[y * ustr + x];
                uv_ref[y * uvstr + x * 2 + 1] = vp[y * vstr + x];
            }
        }
        assert(memcmp(uv_got, uv_ref, uvstr * ch) == 0);
        free(yp); free(up); free(vp); free(got); free(ref); free(uv_got); free(uv_ref);
    }
    // Large SSVE UV interleave (>= 2048 pairs, odd width & height)
    {
        uint32_t pairs = 131, nrows = 33;
        size_t ustr = 141, vstr = 147, dstr = 277;
        uint8_t *u = (uint8_t *)malloc(ustr * nrows);
        uint8_t *v = (uint8_t *)malloc(vstr * nrows);
        uint8_t *g = (uint8_t *)calloc(dstr * nrows, 1);
        uint8_t *r = (uint8_t *)calloc(dstr * nrows, 1);
        for (size_t i = 0; i < ustr * nrows; i++) u[i] = (uint8_t)(xorshift32() & 0xffu);
        for (size_t i = 0; i < vstr * nrows; i++) v[i] = (uint8_t)(xorshift32() & 0xffu);
        assert(dm_i420_uv_interleave(g, dstr, u, ustr, v, vstr, pairs, nrows) == 1);
        for (uint32_t y = 0; y < nrows; y++)
            for (uint32_t x = 0; x < pairs; x++) { r[y*dstr+x*2]=u[y*ustr+x]; r[y*dstr+x*2+1]=v[y*vstr+x]; }
        assert(memcmp(g, r, dstr * nrows) == 0);
        free(u); free(v); free(g); free(r);
    }
    printf("  [PASS] dm_i420_to_rgba & dm_i420_uv_interleave (SSVE + NEON, BT.709/BT.601, odd/unaligned: 0-bit exact)\n");
    g_pass++;
}

// ---------------------------------------------------------------------------
// 4. dm_fast_vconv_fill_try & dm_fast_rgb3_pack_try
// ---------------------------------------------------------------------------
static float ref_uf(uint32_t v, int mbits) {
    uint32_t e = (v >> mbits) & 31u, m = v & ((1u << mbits) - 1u);
    uint32_t exp_norm = (e + 112u) + (e == 31u ? 112u : 0u);
    uint32_t bits_norm = (exp_norm << 23) | (m << (23 - mbits));
    uint32_t scale_bits = (uint32_t)(113 - mbits) << 23;
    float fn, fs; memcpy(&fn, &bits_norm, 4); memcpy(&fs, &scale_bits, 4);
    return e ? fn : (float)m * fs;
}

static void test_vconv_and_rgb3(void) {
    const uint32_t fmts[] = {
        0x3Fu, 0x40u, 0x3Du, 0x3Eu, 0x69u, 0x6Au, 0x6Bu, 0x6Cu,
        0x05u, 0x11u, 0x1Du, 0x29u,
        0x01u, 0x02u, 0x03u, 0x04u, 0x06u, 0x07u, 0x08u, 0x09u, 0x0Au,
        0x0Du, 0x0Eu, 0x0Fu, 0x10u, 0x12u, 0x13u, 0x14u, 0x15u, 0x16u,
        0x19u, 0x1Au, 0x1Bu, 0x1Cu, 0x1Eu, 0x1Fu, 0x20u, 0x21u, 0x22u,
        0x25u, 0x26u, 0x27u, 0x28u, 0x2Au, 0x2Bu, 0x2Cu, 0x2Du,
        0x51u, 0x52u, 0x53u, 0x54u, 0x55u, 0x56u, 0x57u, 0x58u, 0x63u, 0x68u, 0x9Au
    };
    const uint32_t counts[] = { 0, 1, 3, 4, 5, 17, 65 };
    uint8_t src[65 * 28];
    for (size_t i = 0; i < sizeof src; i++) src[i] = (uint8_t)(xorshift32() & 0xffu);

    for (size_t fi = 0; fi < sizeof(fmts) / sizeof(fmts[0]); fi++) {
        uint32_t fmt = fmts[fi];
        for (size_t ci = 0; ci < sizeof(counts) / sizeof(counts[0]); ci++) {
            uint32_t cnt = counts[ci];
            uint32_t sstride = (ci & 1u) ? 27u : 16u;
            uint32_t dstride = (ci & 1u) ? 20u : 16u;
            uint8_t got[65 * 20];
            memset(got, 0, sizeof got);
            assert(dm_fast_vconv_fill_try(got, src, cnt, sstride, dstride, fmt) == 1);
            for (uint32_t k = 0; k < cnt; k++) {
                const uint8_t *p = src + (size_t)k * sstride;
                const uint8_t *g = got + (size_t)k * dstride;
                if (fmt == 0x3Fu) {
                    uint32_t w; memcpy(&w, p, 4);
                    float exp[4] = { ref_uf(w & 0x7ffu, 6), ref_uf((w >> 11) & 0x7ffu, 6), ref_uf(w >> 22, 5), 1.0f };
                    float gv[4]; memcpy(gv, g, 16);
                    for (int c = 0; c < 4; c++) {
                        if (isnan(exp[c])) assert(isnan(gv[c]));
                        else assert(memcmp(&exp[c], &gv[c], 4) == 0);
                    }
                } else if (fmt == 0x40u) {
                    uint32_t w; memcpy(&w, p, 4);
                    uint32_t scb = ((w >> 27) + 103u) << 23;
                    float sc; memcpy(&sc, &scb, 4);
                    float exp[4] = { (float)(w & 0x1ffu) * sc, (float)((w >> 9) & 0x1ffu) * sc,
                                     (float)((w >> 18) & 0x1ffu) * sc, 1.0f };
                    assert(memcmp(exp, g, 16) == 0);
                } else if (fmt == 0x3Du) {
                    uint32_t w; memcpy(&w, p, 4);
                    float exp[4] = { (float)(w & 0x3ffu)/1023.0f, (float)((w>>10)&0x3ffu)/1023.0f,
                                     (float)((w>>20)&0x3ffu)/1023.0f, (float)(w>>30)/3.0f };
                    assert(memcmp(exp, g, 16) == 0);
                } else if (fmt == 0x69u) {
                    uint32_t w; memcpy(&w, p, 4); int32_t sw = (int32_t)w;
                    float exp[4] = { fmaxf((float)((sw<<22)>>22)/511.0f,-1.0f), fmaxf((float)((sw<<12)>>22)/511.0f,-1.0f),
                                     fmaxf((float)((sw<<2)>>22)/511.0f,-1.0f), fmaxf((float)(sw>>30),-1.0f) };
                    assert(memcmp(exp, g, 16) == 0);
                } else if (fmt == 0x3Eu) {
                    uint32_t w; memcpy(&w, p, 4);
                    uint32_t exp[4] = { w & 0x3ffu, (w>>10)&0x3ffu, (w>>20)&0x3ffu, w>>30 };
                    assert(memcmp(exp, g, 16) == 0);
                } else if (fmt == 0x6Au) {
                    uint32_t w; memcpy(&w, p, 4); int32_t sw = (int32_t)w;
                    int32_t exp[4] = { (sw<<22)>>22, (sw<<12)>>22, (sw<<2)>>22, sw>>30 };
                    assert(memcmp(exp, g, 16) == 0);
                } else if (fmt == 0x29u) {
                    float exp[4];
                    for (int c = 0; c < 4; c++) { uint16_t h; memcpy(&h, p + 2 * c, 2); exp[c] = f16_u16_to_f32(h); }
                    float gv[4]; memcpy(gv, g, 16);
                    for (int c = 0; c < 4; c++) { if (isnan(exp[c])) assert(isnan(gv[c])); else assert(memcmp(&exp[c], &gv[c], 4) == 0); }
                } else if (fmt == 0x9Au) {
                    float exp[4] = { p[2]/255.0f, p[1]/255.0f, p[0]/255.0f, p[3]/255.0f };
                    assert(memcmp(exp, g, 16) == 0);
                } else if (fmt == 0x2Du) {
                    int32_t exp[4];
                    for (int c = 0; c < 4; c++) { int16_t s; memcpy(&s, p + 2 * c, 2); exp[c] = (int32_t)s; }
                    assert(memcmp(exp, g, 16) == 0);
                }
            }
        }
    }

    const size_t px_counts[] = { 0, 1, 3, 7, 8, 15, 16, 17, 31, 32, 33, 131 };
    const uint32_t bpcs[] = { 1u, 2u, 4u };
    for (size_t bi = 0; bi < 3; bi++) {
        uint32_t bpc = bpcs[bi];
        uint32_t exp_a = (bpc == 1u) ? 0xFFu : (bpc == 2u) ? 0xFFFFu : 0x3F800000u;
        for (size_t pi = 0; pi < sizeof(px_counts) / sizeof(px_counts[0]); pi++) {
            size_t n = px_counts[pi];
            uint8_t sbuf[132 * 16], oop[132 * 16], inp[132 * 16], back[132 * 16];
            for (size_t i = 0; i < n * 3u * bpc; i++) sbuf[i] = (uint8_t)(xorshift32() & 0xffu);
            memcpy(inp, sbuf, n * 3u * bpc);
            assert(dm_fast_rgb3_pack_try(oop, sbuf, n, bpc) == 1);
            assert(dm_fast_rgb3_pack_try(inp, inp, n, bpc) == 1);
            assert(memcmp(oop, inp, n * 4u * bpc) == 0);
            for (size_t x = 0; x < n; x++) {
                assert(memcmp(oop + x * 4u * bpc, sbuf + x * 3u * bpc, 3u * bpc) == 0);
                uint32_t a = 0;
                memcpy(&a, oop + x * 4u * bpc + 3u * bpc, bpc);
                assert(a == exp_a);
            }
            assert(dm_fast_rgba4_to_rgb3_try(back, oop, n, bpc) == 1);
            assert(memcmp(back, sbuf, n * 3u * bpc) == 0);
        }
    }
    printf("  [PASS] dm_fast_vconv_fill_try (58 formats) & dm_fast_rgb3_pack_try (bpc 1/2/4 in-place & OOP: bit-exact)\n");
    g_pass++;
}

// ---------------------------------------------------------------------------
// 5. audren_mix_and_clamp_s16 (fused 48 kHz wide-NEON)
// ---------------------------------------------------------------------------
static void test_audren_fused(void) {
    const uint32_t lens[] = { 1, 7, 15, 16, 17, 33, 240 };
    int32_t ch_buf[6][240];
    const int32_t *ch[6] = { ch_buf[0], ch_buf[1], ch_buf[2], ch_buf[3], ch_buf[4], ch_buf[5] };
    int16_t got[240 * 8], ref[240 * 8];

    memset(ch_buf, 0, sizeof ch_buf);
    assert(audren_mix_and_clamp_s16(got, ch, 6, 240) == 0);
    for (int i = 0; i < 240 * 8; i++) assert(got[i] == 0);

    for (size_t li = 0; li < sizeof(lens) / sizeof(lens[0]); li++) {
        uint32_t n = lens[li];
        for (int c = 0; c < 6; c++) {
            for (uint32_t s = 0; s < n; s++) {
                int32_t v = (int32_t)(xorshift32() % 100000u) - 50000;
                if (s == 0 && c == 0) v = 100000000;
                if (s == 1 && c == 1) v = -100000000;
                ch_buf[c][s] = v;
            }
        }
        for (uint32_t k = 1; k <= 6; k = (k == 1 ? 2 : k == 2 ? 6 : 7)) {
            uint64_t lg = audren_mix_and_clamp_s16(got, ch, k, n);
            uint64_t lr = audren_mix_and_clamp_s16_scalar(ref, ch, k, n);
            assert((lg != 0) == (lr != 0));
            for (uint32_t s = 0; s < n; s++) {
                for (int j = 0; j < 8; j++) {
                    int diff = abs((int)got[s * 8 + j] - (int)ref[s * 8 + j]);
                    if (k < 6 || j < 6) assert(diff == 0);
                    else assert(diff <= 1);
                }
            }
        }
    }
    printf("  [PASS] audren_mix_and_clamp_s16 (48 kHz fused wide-NEON 16 samples/iter: <= 1 LSB, 0-bit on ch 0-5 & stereo)\n");
    g_pass++;
}

// ---------------------------------------------------------------------------
// 6. dm_lz4_decode_block (64B NEON non-overlapping offset >= 16 bulk match copy)
// ---------------------------------------------------------------------------
static size_t emit_lz4_len(uint8_t *p, size_t extra) {
    size_t n = 0;
    while (extra >= 255) { p[n++] = 255; extra -= 255; }
    p[n++] = (uint8_t)extra;
    return n;
}

static void test_lz4_64b(void) {
    uint8_t raw[1024], comp[512], dst[1024 + 32];
    uint8_t *cp = comp;
    size_t rpos = 0;

    // Sequence 1: 80 literals + match(off=80, mlen=210) -> off >= 64
    *cp++ = (15u << 4) | 15u;
    cp += emit_lz4_len(cp, 80 - 15);
    for (int i = 0; i < 80; i++) { uint8_t b = (uint8_t)(0x20 + i); *cp++ = b; raw[rpos++] = b; }
    *cp++ = 80; *cp++ = 0;
    cp += emit_lz4_len(cp, 210 - 19);
    for (int i = 0; i < 210; i++) { raw[rpos] = raw[rpos - 80]; rpos++; }

    // Sequence 2: 0 literals + match(off=16, mlen=145) -> 16 <= off < 64
    *cp++ = (0u << 4) | 15u;
    *cp++ = 16; *cp++ = 0;
    cp += emit_lz4_len(cp, 145 - 19);
    for (int i = 0; i < 145; i++) { raw[rpos] = raw[rpos - 16]; rpos++; }

    // Sequence 3: 5 literals + match(off=3, mlen=55) -> overlapping
    *cp++ = (5u << 4) | 15u;
    for (int i = 0; i < 5; i++) { uint8_t b = (uint8_t)(0xa0 + i); *cp++ = b; raw[rpos++] = b; }
    *cp++ = 3; *cp++ = 0;
    cp += emit_lz4_len(cp, 55 - 19);
    for (int i = 0; i < 55; i++) { raw[rpos] = raw[rpos - 3]; rpos++; }

    // Sequence 4: 0 literals + match(off=1, mlen=33) -> RLE
    *cp++ = (0u << 4) | 15u;
    *cp++ = 1; *cp++ = 0;
    cp += emit_lz4_len(cp, 33 - 19);
    for (int i = 0; i < 33; i++) { raw[rpos] = raw[rpos - 1]; rpos++; }

    // Sequence 5: 19 literals + match(off=64, mlen=79) -> off >= 64
    *cp++ = (15u << 4) | 15u;
    cp += emit_lz4_len(cp, 19 - 15);
    for (int i = 0; i < 19; i++) { uint8_t b = (uint8_t)(0xe0 + i); *cp++ = b; raw[rpos++] = b; }
    *cp++ = 64; *cp++ = 0;
    cp += emit_lz4_len(cp, 79 - 19);
    for (int i = 0; i < 79; i++) { raw[rpos] = raw[rpos - 64]; rpos++; }

    // Final sequence: 7 literals
    *cp++ = (7u << 4);
    for (int i = 0; i < 7; i++) { uint8_t b = (uint8_t)(0x11 + i); *cp++ = b; raw[rpos++] = b; }

    int csize = (int)(cp - comp);
    memset(dst, 0xcc, sizeof dst);
    int dec = dm_lz4_decode_block((const char *)comp, (char *)dst, csize, (int)rpos, (int)rpos, 0, NULL, 0);
    assert(dec == (int)rpos);
    assert(memcmp(dst, raw, rpos) == 0);
    for (size_t k = rpos; k < rpos + 32; k++) assert(dst[k] == 0xcc);

    size_t part_target = 80 + 137;
    memset(dst, 0xdd, sizeof dst);
    int pdec = dm_lz4_decode_block((const char *)comp, (char *)dst, csize, (int)part_target, (int)rpos, 1, NULL, 0);
    assert(pdec == (int)part_target);
    assert(memcmp(dst, raw, part_target) == 0);
    for (size_t k = part_target; k < part_target + 32; k++) assert(dst[k] == 0xdd);
    printf("  [PASS] dm_lz4_decode_block (off>=64, 16<=off<64, off<16, RLE, partial+canary: 0-bit exact)\n");
    g_pass++;
}

// ---------------------------------------------------------------------------
// 7. dm_movie_hz() starvation hysteresis (seedds/nxnative 69ce536, MIT)
// ---------------------------------------------------------------------------
static void test_movie_hz_hysteresis(void) {
    const uint64_t itv60 = 16666667ull;
    const uint64_t itv30 = 33333333ull;
    uint64_t wall = 10000000000ull;
    uint64_t dwait = 0;

    dm_movie_stopped();
    assert(dm_movie_hz() == 0);

    // Case 1: 30 fps stream under 30 fps target -> 30
    for (int i = 0; i < 10; i++) {
        dm_movie_present(30);
        wall += 33333333ull;
        dwait += 1000000ull;
        dm_movie_picture_ex(itv30, wall, dwait);
    }
    assert(dm_movie_hz() == 30);

    // Case 2: 60 fps stream under 60 fps target -> 60 immediately
    dm_movie_stopped();
    dm_movie_present(60);
    wall += 1000000000ull;
    dm_movie_picture_ex(itv60, wall, dwait);
    assert(dm_movie_hz() == 60);

    // Case 3: 60 fps stream under 30 fps target, starved (0.50x), 1 pic/present, 3% decode wait
    dm_movie_stopped();
    wall += 1000000000ull;
    for (int i = 0; i < 7; i++) {
        dm_movie_present(30);
        wall += 33333333ull;
        dwait += 1000000ull;
        dm_movie_picture_ex(itv60, wall, dwait);
        assert(dm_movie_hz() == 30);
    }
    dm_movie_present(30);
    wall += 33333333ull;
    dwait += 1000000ull;
    dm_movie_picture_ex(itv60, wall, dwait);
    assert(dm_movie_hz() == 60);

    // Hysteresis: after lifting to 60 fps (16.67 ms/pic, 1 pic/present), stays 60 without oscillating
    for (int i = 0; i < 10; i++) {
        dm_movie_present(30);
        wall += 16666667ull;
        dwait += 1000000ull;
        dm_movie_picture_ex(itv60, wall, dwait);
        assert(dm_movie_hz() == 60);
    }

    // Case 4: Self-paced (2 pics/present, 1.0x RT) -> stays 30
    dm_movie_stopped();
    wall += 1000000000ull;
    for (int i = 0; i < 10; i++) {
        if ((i & 1) == 0) dm_movie_present(30);
        wall += 16666667ull;
        dwait += 1000000ull;
        dm_movie_picture_ex(itv60, wall, dwait);
        assert(dm_movie_hz() == 30);
    }

    // Case 5: Single longest wall gap (250 ms hitch) excluded -> stays 30
    dm_movie_stopped();
    wall += 1000000000ull;
    for (int i = 0; i < 8; i++) {
        dm_movie_present(30);
        wall += (i == 4) ? 250000000ull : 16666667ull;
        dwait += 1000000ull;
        dm_movie_picture_ex(itv60, wall, dwait);
        assert(dm_movie_hz() == 30);
    }

    // Case 6: Decode-bound (20 ms decode wait out of 33.3 ms wall = 60% >= 50%) -> stays 30
    dm_movie_stopped();
    wall += 1000000000ull;
    for (int i = 0; i < 10; i++) {
        dm_movie_present(30);
        wall += 33333333ull;
        dwait += 20000000ull;
        dm_movie_picture_ex(itv60, wall, dwait);
        assert(dm_movie_hz() == 30);
    }

    dm_movie_stopped();
    assert(dm_movie_hz() == 0);
    printf("  [PASS] dm_movie_hz starvation hysteresis (seedds/nxnative 69ce536 MIT: 6/6 scenarios)\n");
    g_pass++;
}

int main(void) {
    printf("=== W63-4 SME2 SSVE + Wide-NEON + Audio/Media Unit Tests (SME2=%d) ===\n", dm_sme2_available());
    test_tex_ane_accum_norm();
    test_bc7_decode();
    test_i420_kernels();
    // Also exercise Wide-NEON ASIMD fallbacks when the SME2 cluster gate is saturated (2 concurrent slots held):
    if (dm_sme2_available()) {
        int e1 = dm_sme2_try_enter(), e2 = dm_sme2_try_enter();
        assert(e1 == 1 && e2 == 1);
        test_tex_ane_accum_norm();
        test_i420_kernels();
        dm_sme2_leave();
        dm_sme2_leave();
    }
    test_vconv_and_rgb3();
    test_audren_fused();
    test_lz4_64b();
    test_movie_hz_hysteresis();
    printf("=== ALL %d W63-4 TEST GROUPS PASSED ===\n", g_pass);
    return 0;
}
