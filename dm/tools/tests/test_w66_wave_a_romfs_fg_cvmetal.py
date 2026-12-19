#!/usr/bin/env python3
"""Wave A verification suite (nx18-x3-preview):
- Wave A1: Bounded 2-worker QOS_CLASS_UTILITY parallel RomFS demand decompression
  + archive-local (ent_off, blk_idx) miss deduplication (ASan + UBSan).
- Wave A2: Fixed-canvas (<=1080p) MTL4FXFrameInterpolator across 2880x1620 Ounce-scale
  DRS steps, depth/motion normalization, drawable-res separable HUD composition
  (use_ui_present_hud), and hysteresis-backed 60->120 Hz GPU budget step-aside
  (live Metal 4, MTL_DEBUG_LAYER=1).
- Wave A3: Zero-copy CVMetalTextureCache NV12 -> RGBA8 Metal 4 compute conversion
  for nn::codec native-image movies vs md_rgba_strided bit-exact parity
  (live Metal 4, MTL_DEBUG_LAYER=1).
"""

import os
import pathlib
import subprocess
import sys
import tempfile
import unittest

REPO = pathlib.Path(__file__).resolve().parents[3]
HOST_DIR = REPO / "dm" / "host"
GFX_DIR = REPO / "dm" / "gfx"
TESTS_DIR = GFX_DIR / "tests"
ZSTD_DIR = REPO / "dm" / "third_party" / "zstd"


def _dev_env(extra=None):
    env = os.environ.copy()
    env.setdefault("DEVELOPER_DIR", "/Applications/Xcode.app/Contents/Developer")
    if extra:
        env.update(extra)
    return env


def _mtl_test_sources():
    nvn = GFX_DIR / "nvn"
    tex = GFX_DIR / "tex"
    gfx_files = []
    for folder in (nvn, tex):
        for pat in ("*.c", "*.m", "*.S"):
            gfx_files.extend(folder.glob(pat))
    gfx_files = sorted(
        p for p in gfx_files
        if p.name not in ("hle_nvn.c", "nvn_mtl.m")
    )
    return [
        str(TESTS_DIR / "t_present_rescue_focus.c"),
        str(nvn / "hle_nvn.c"),
        str(HOST_DIR / "crash.c"),
        str(HOST_DIR / "hle_bigstack.c"),
        str(TESTS_DIR / "t_host_stubs.c"),
        *(str(p) for p in gfx_files),
    ]


WAVE_A1_C = r"""
#define DM_ZSTD 1
#include "romfs_image.h"
#include <assert.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static int checks, failed;
#define CHECK(c, label) do { \
    checks++; \
    if (!(c)) { failed++; fprintf(stderr, "FAIL: %s (line %d)\n", label, __LINE__); } \
    else { printf("PASS: %s\n", label); } \
} while (0)

static void write_u32(FILE *f, uint32_t v) { assert(fwrite(&v, 1, 4, f) == 4); }

static uint64_t build_lz4_entry(FILE *f, const uint8_t *src, size_t len, uint32_t bsz, int raw_blk) {
    uint64_t start = (uint64_t)ftell(f);
    uint32_t nblk = (uint32_t)((len + bsz - 1u) / bsz);
    uint64_t *ends = (uint64_t *)calloc(nblk, sizeof *ends);
    assert(ends != NULL);
    write_u32(f, bsz);
    write_u32(f, nblk);
    uint64_t tbl_off = (uint64_t)ftell(f);
    assert(fwrite(ends, sizeof *ends, nblk, f) == nblk);

    uint64_t rel = 0;
    size_t cap = (size_t)bsz + (size_t)(bsz / 255u) + 128u;
    uint8_t *tmp = (uint8_t *)malloc(cap);
    assert(tmp != NULL);
    for (uint32_t bi = 0; bi < nblk; bi++) {
        size_t off = (size_t)bi * bsz;
        size_t blen = (len - off < bsz) ? (len - off) : bsz;
        size_t cn = 0;
        if ((int)bi != raw_blk) {
            cn = compression_encode_buffer(tmp, cap, src + off, blen, NULL, COMPRESSION_LZ4_RAW);
        }
        if (cn > 0 && cn < blen) {
            assert(fwrite(tmp, 1, cn, f) == cn);
            rel += cn;
            ends[bi] = rel;
        } else {
            assert(fwrite(src + off, 1, blen, f) == blen);
            rel += blen;
            ends[bi] = rel | IMG_ZBLK_RAW_BIT;
        }
    }
    uint64_t end_pos = (uint64_t)ftell(f);
    assert(fseek(f, (long)tbl_off, SEEK_SET) == 0);
    assert(fwrite(ends, sizeof *ends, nblk, f) == nblk);
    assert(fseek(f, (long)end_pos, SEEK_SET) == 0);
    free(tmp);
    free(ends);
    return start;
}

// Emit valid RFC 8878 Zstd frames (4-byte FCS + raw block) decoded natively by zstddeclib.c.
static uint64_t build_zstd_entry(FILE *f, const uint8_t *src, size_t len, uint32_t bsz) {
    uint64_t start = (uint64_t)ftell(f);
    uint32_t nblk = (uint32_t)((len + bsz - 1u) / bsz);
    uint64_t *ends = (uint64_t *)calloc(nblk, sizeof *ends);
    assert(ends != NULL);
    write_u32(f, bsz);
    write_u32(f, nblk);
    uint64_t tbl_off = (uint64_t)ftell(f);
    assert(fwrite(ends, sizeof *ends, nblk, f) == nblk);

    uint64_t rel = 0;
    for (uint32_t bi = 0; bi < nblk; bi++) {
        size_t off = (size_t)bi * bsz;
        uint32_t blen = (uint32_t)((len - off < bsz) ? (len - off) : bsz);
        uint8_t hdr[12];
        // Zstd magic 0xFD2FB528 LE
        hdr[0] = 0x28; hdr[1] = 0xB5; hdr[2] = 0x2F; hdr[3] = 0xFD;
        // FHD: FCS_Flag=2 (4-byte FCS) | Single_Segment_Flag=1 -> 0xA0
        hdr[4] = 0xA0;
        memcpy(hdr + 5, &blen, 4);
        // Block_Header (3 bytes LE): Last_Block=1, Block_Type=0 (raw), Block_Size=blen
        uint32_t bh = 1u | (0u << 1) | (blen << 3);
        hdr[9] = (uint8_t)(bh & 0xFFu);
        hdr[10] = (uint8_t)((bh >> 8) & 0xFFu);
        hdr[11] = (uint8_t)((bh >> 16) & 0xFFu);
        assert(fwrite(hdr, 1, 12, f) == 12);
        assert(fwrite(src + off, 1, blen, f) == blen);
        rel += 12u + (uint64_t)blen;
        ends[bi] = rel;
    }
    uint64_t end_pos = (uint64_t)ftell(f);
    assert(fseek(f, (long)tbl_off, SEEK_SET) == 0);
    assert(fwrite(ends, sizeof *ends, nblk, f) == nblk);
    assert(fseek(f, (long)end_pos, SEEK_SET) == 0);
    free(ends);
    return start;
}

typedef struct {
    pthread_mutex_t mu;
    pthread_cond_t cv;
    int arrived;
    int target;
    int phase;
} simple_barrier_t;

static void bar_wait(simple_barrier_t *b) {
    pthread_mutex_lock(&b->mu);
    int p = b->phase;
    if (++b->arrived >= b->target) {
        b->arrived = 0;
        b->phase++;
        pthread_cond_broadcast(&b->cv);
    } else {
        while (b->phase == p) pthread_cond_wait(&b->cv, &b->mu);
    }
    pthread_mutex_unlock(&b->mu);
}

typedef struct {
    romfs_img *m;
    const img_ent *e_lz4;
    const img_ent *e_zstd;
    const uint8_t *ref_lz4;
    size_t len_lz4;
    const uint8_t *ref_zstd;
    size_t len_zstd;
    simple_barrier_t *bar;
    int tid;
    int bad;
} thr_ctx_t;

static void *par_worker_test(void *arg) {
    thr_ctx_t *w = (thr_ctx_t *)arg;
    uint8_t *buf = (uint8_t *)malloc(w->len_lz4);
    assert(buf != NULL);
    for (int round = 0; round < 6; round++) {
        bar_wait(w->bar);
        // Simultaneous overlapping multi-block reads across all 8 threads to hammer dedup + 2-worker stealing.
        ssize_t g1 = romfs_image_read_ent(w->m, w->e_lz4, buf, w->len_lz4, 0);
        if (g1 != (ssize_t)w->len_lz4 || memcmp(buf, w->ref_lz4, w->len_lz4) != 0) { w->bad = 1; break; }
        bar_wait(w->bar);
        size_t off = (size_t)((w->tid * 19333u + (unsigned)round * 4099u) % (w->len_zstd - 180000u));
        size_t len = 131072u + (size_t)((w->tid * 997u) % 45000u);
        ssize_t g2 = romfs_image_read_ent(w->m, w->e_zstd, buf, len, off);
        if (g2 != (ssize_t)len || memcmp(buf, w->ref_zstd + off, len) != 0) { w->bad = 2; break; }
        if (w->tid == 0) (void)romfs_image_trim(w->m);
    }
    free(buf);
    return NULL;
}

int main(void) {
    const uint32_t bsz = 65536u;
    const size_t len_lz4 = 20u * bsz + 12345u;
    const size_t len_zstd = 16u * bsz;
    uint8_t *ref_lz4 = (uint8_t *)malloc(len_lz4);
    uint8_t *ref_zstd = (uint8_t *)malloc(len_zstd);
    uint8_t *got = (uint8_t *)malloc(len_lz4);
    assert(ref_lz4 && ref_zstd && got);

    uint32_t rng = 0xA1B2C3D4u;
    for (size_t i = 0; i < len_lz4; i++) {
        size_t bi = i / bsz;
        if (bi == 5) {
            rng = rng * 1664525u + 1013904223u;
            ref_lz4[i] = (uint8_t)(rng >> 24);
        } else {
            ref_lz4[i] = (uint8_t)((bi * 31u + (i & 63u)) & 0xFFu);
        }
    }
    for (size_t i = 0; i < len_zstd; i++) {
        ref_zstd[i] = (uint8_t)(((i / bsz) * 17u + (i & 127u)) & 0xFFu);
    }

    char tmpl[] = "/tmp/w66_romfs_XXXXXX";
    int fd = mkstemp(tmpl);
    assert(fd >= 0);
    FILE *f = fdopen(fd, "wb");
    assert(f != NULL);
    uint8_t hdr[48] = {0};
    memcpy(hdr, "DMROMFS2", 8);
    assert(fwrite(hdr, 1, 48, f) == 48);

    uint64_t off_lz4 = build_lz4_entry(f, ref_lz4, len_lz4, bsz, 5);
    uint64_t off_zstd = build_zstd_entry(f, ref_zstd, len_zstd, bsz);

    uint64_t ioff = (uint64_t)ftell(f);
    while (ioff & 7u) { fputc(0, f); ioff++; }
    const char *n0 = "a_lz4.bin";
    const char *n1 = "b_zstd.bin";
    img_ent ents[3];
    memset(ents, 0, sizeof ents);
    ents[0] = (img_ent){ .a = 1, .b = 2, .name = 0, .nlen = 0, .type = 0, .flags = 0 };
    ents[1] = (img_ent){ .a = off_lz4, .b = len_lz4, .name = 0, .nlen = (uint16_t)strlen(n0), .type = 1, .flags = IMG_ENT_LZ4_BLK };
    ents[2] = (img_ent){ .a = off_zstd, .b = len_zstd, .name = (uint32_t)strlen(n0), .nlen = (uint16_t)strlen(n1), .type = 1, .flags = IMG_ENT_ZSTD_BLK };
    assert(fwrite(ents, sizeof(img_ent), 3, f) == 3);
    assert(fwrite(n0, 1, strlen(n0), f) == strlen(n0));
    assert(fwrite(n1, 1, strlen(n1), f) == strlen(n1));
    uint64_t isz = (uint64_t)ftell(f) - ioff;
    uint64_t n = 3;
    memcpy(hdr + 8, &ioff, 8);
    memcpy(hdr + 16, &isz, 8);
    memcpy(hdr + 24, &n, 8);
    assert(fseek(f, 0, SEEK_SET) == 0);
    assert(fwrite(hdr, 1, 48, f) == 48);
    fclose(f);

    // 1. Default raw open (async_prefetch == 0): deterministic serial decode, 0 worker dispatch.
    romfs_img *m0 = romfs_image_open_capped(tmpl, 0);
    CHECK(m0 != NULL, "romfs_image_open_capped(0) opened DMROMFS2");
    ssize_t r0 = romfs_image_read_ent(m0, &m0->e[2], got, len_zstd, 0);
    CHECK(r0 == (ssize_t)len_zstd && memcmp(got, ref_zstd, len_zstd) == 0, "default async_prefetch=0 Zstd multi-block read byte-exact");
    CHECK(atomic_load(&m0->pf_dispatched) == 0 && atomic_load(&m0->par_decoded) == 0 && atomic_load(&m0->dedup_hits) == 0,
          "default raw open keeps pf_dispatched==0, par_decoded==0, dedup_hits==0");
    romfs_image_close(m0);

    // 2. Mounted RomFS mode (async_prefetch == 1): bounded 2-worker parallel demand + dedup under 8 threads.
    romfs_img *m1 = romfs_image_open_capped(tmpl, 0);
    CHECK(m1 != NULL, "reopened DMROMFS2 for parallel demand test");
    romfs_image_set_prefetch(m1, 1);
    ssize_t r1 = romfs_image_read_ent(m1, &m1->e[2], got, len_zstd, 0);
    CHECK(r1 == (ssize_t)len_zstd && memcmp(got, ref_zstd, len_zstd) == 0, "single-thread 16-block Zstd parallel demand read byte-exact");
    uint64_t par1 = atomic_load(&m1->par_decoded);
    printf("single-thread 16-block Zstd: par_decoded=%llu pf_dispatched=%llu\n",
           (unsigned long long)par1, (unsigned long long)atomic_load(&m1->pf_dispatched));
    CHECK(par1 > 0, "bounded 2-worker QOS_CLASS_UTILITY pool participated in multi-block demand read");

    // Evict zcache so all 8 threads hit the exact same 20 uncached LZ4 blocks simultaneously.
    (void)romfs_image_trim(m1);
    simple_barrier_t bar = { PTHREAD_MUTEX_INITIALIZER, PTHREAD_COND_INITIALIZER, 0, 8, 0 };
    pthread_t tids[8];
    thr_ctx_t ctx[8];
    for (int i = 0; i < 8; i++) {
        ctx[i] = (thr_ctx_t){ m1, &m1->e[1], &m1->e[2], ref_lz4, len_lz4, ref_zstd, len_zstd, &bar, i, 0 };
        assert(pthread_create(&tids[i], NULL, par_worker_test, &ctx[i]) == 0);
    }
    int any_bad = 0;
    for (int i = 0; i < 8; i++) {
        pthread_join(tids[i], NULL);
        if (ctx[i].bad) any_bad = ctx[i].bad;
    }
    uint64_t par_tot = atomic_load(&m1->par_decoded);
    uint64_t dedup_tot = atomic_load(&m1->dedup_hits);
    printf("8-thread concurrent stress: par_decoded=%llu dedup_hits=%llu pf_dispatched=%llu\n",
           (unsigned long long)par_tot, (unsigned long long)dedup_tot, (unsigned long long)atomic_load(&m1->pf_dispatched));
    CHECK(any_bad == 0, "8-thread concurrent LZ4+Zstd parallel demand reads all matched byte-for-byte");
    CHECK(par_tot > par1, "parallel workers decoded demand blocks across concurrent readers");
    CHECK(dedup_tot > 0, "archive-local inflight deduplication coalesced duplicate concurrent misses");

    romfs_image_close(m1);
    unlink(tmpl);
    free(ref_lz4); free(ref_zstd); free(got);
    printf("wave_a1_romfs: %d checks, %d failed\n", checks, failed);
    return failed != 0;
}
"""


WAVE_A2_A3_M = r"""
#include "../nvn/nvn_mtl.m"
#include "t_mtl4.h"
#include <CoreVideo/CoreVideo.h>
#include <math.h>
#include <objc/runtime.h>

int test_focus = 1, test_fullscreen, test_variable_refresh, test_game_fps = 30, test_screen_hz = 120, test_match_fps;
uint64_t test_focus_since;

static _Atomic int test_thermal, test_low_power;
int dm_thermal_now(void) { return atomic_load(&test_thermal); }
int dm_low_power_now(void) { return atomic_load(&test_low_power); }

@interface FakeLinkUpdateW66 : NSObject
@property id<CAMetalDrawable> drawable;
@property CFTimeInterval targetPresentationTimestamp;
@property CFTimeInterval targetTimestamp;
@end
@implementation FakeLinkUpdateW66
@end

static CAMetalLayer *g_test_layer;
void *front_metal_layer(void) { return (__bridge void *)g_test_layer; }
module_t *module_of(const void *p) { (void)p; return NULL; }
module_t *g_mod; int g_nmod;
void svc_thread_dump(void) {}
uint64_t now_ns(void) { return bp_now(); }

static int checks, failed;
#define CHECK(c, label) do { \
    checks++; \
    if (!(c)) { failed++; fprintf(stderr, "FAIL: %s (line %d)\n", label, __LINE__); } \
    else { printf("PASS: %s\n", label); } \
} while (0)

// Exact reference md_rgba_strided scalar conversion matching dm/host/hle_movie.c
static void ref_nv12_to_rgba(const uint8_t *py, size_t y_stride, const uint8_t *puv, size_t uv_stride,
                             uint32_t src_w, uint32_t src_h, uint8_t *dst, uint32_t dst_w, uint32_t dst_h,
                             size_t dst_stride, int cs_code, int full) {
    int b2020 = (cs_code == 3);
    int b709 = !b2020 && (cs_code == 2 || (cs_code == 0 && dst_h >= 720u));
    double ky = full ? 1.0 : 255.0 / 219.0, kc = full ? 1.0 : 255.0 / 224.0;
    double rv = b2020 ? 1.4746 : b709 ? 1.5748 : 1.402;
    double gu = b2020 ? 0.1646 : b709 ? 0.1873 : 0.3441;
    double gv = b2020 ? 0.5714 : b709 ? 0.4681 : 0.7141;
    double bu = b2020 ? 1.8814 : b709 ? 1.8556 : 1.772;
    int Y = (int)(ky * 65536.0), RV = (int)(rv * kc * 65536.0), GU = (int)(gu * kc * 65536.0),
        GV = (int)(gv * kc * 65536.0), BU = (int)(bu * kc * 65536.0), y0 = full ? 0 : 16;
    uint32_t cw = src_w < dst_w ? src_w : dst_w;
    uint32_t ch = src_h < dst_h ? src_h : dst_h;
    for (uint32_t y = 0; y < dst_h; y++) {
        uint8_t *o = dst + (size_t)y * dst_stride;
        for (uint32_t x = 0; x < dst_w; x++) {
            if (x >= cw || y >= ch) {
                o[4 * x + 0] = 0; o[4 * x + 1] = 0; o[4 * x + 2] = 0; o[4 * x + 3] = 255;
                continue;
            }
            int l = ((int)py[(size_t)y * y_stride + x] - y0) * Y;
            const uint8_t *uv = puv + (size_t)(y >> 1) * uv_stride + (size_t)(x >> 1) * 2u;
            int u = (int)uv[0] - 128, v = (int)uv[1] - 128;
            int r = (l + RV * v + 32768) >> 16;
            int g = (l - GU * u - GV * v + 32768) >> 16;
            int b = (l + BU * u + 32768) >> 16;
            o[4 * x + 0] = (uint8_t)(r < 0 ? 0 : r > 255 ? 255 : r);
            o[4 * x + 1] = (uint8_t)(g < 0 ? 0 : g > 255 ? 255 : g);
            o[4 * x + 2] = (uint8_t)(b < 0 ? 0 : b > 255 ? 255 : b);
            o[4 * x + 3] = 255;
        }
    }
}

static CVPixelBufferRef make_iosurface_cvpb(uint32_t w, uint32_t h, OSType pf, uint32_t seed) {
    NSDictionary *attrs = @{ (id)kCVPixelBufferIOSurfacePropertiesKey : @{} };
    CVPixelBufferRef pb = NULL;
    CVReturn r = CVPixelBufferCreate(kCFAllocatorDefault, w, h, pf, (__bridge CFDictionaryRef)attrs, &pb);
    if (r != kCVReturnSuccess || !pb) return NULL;
    if (pf == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ||
        pf == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange) {
        CVPixelBufferLockBaseAddress(pb, 0);
        uint8_t *py = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(pb, 0);
        uint8_t *puv = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(pb, 1);
        size_t sy = CVPixelBufferGetBytesPerRowOfPlane(pb, 0);
        size_t suv = CVPixelBufferGetBytesPerRowOfPlane(pb, 1);
        for (uint32_t y = 0; y < h; y++) {
            for (uint32_t x = 0; x < w; x++) {
                py[y * sy + x] = (uint8_t)(((x * 3u + y * 5u + seed * 17u) % 220u) + 16u);
            }
        }
        for (uint32_t y = 0; y < h / 2u; y++) {
            for (uint32_t x = 0; x < w / 2u; x++) {
                puv[y * suv + 2u * x + 0u] = (uint8_t)(40u + ((x * 7u + seed * 13u) % 176u));
                puv[y * suv + 2u * x + 1u] = (uint8_t)(40u + ((y * 11u + seed * 23u) % 176u));
            }
        }
        CVPixelBufferUnlockBaseAddress(pb, 0);
    }
    return pb;
}

static void wait_cv_mtl_idle(uint64_t seq) {
    uint64_t t0 = now_ns();
    while (g_cv_mtl_ev && g_cv_mtl_ev.signaledValue < seq && (now_ns() - t0) < 5000000000ull) {
        usleep(500);
    }
    // Wait for feedback handlers to publish slot->done as well.
    for (int i = 0; i < 200; i++) {
        int all_done = 1;
        for (int s = 0; s < CV_MTL_RING; s++) {
            if (atomic_load_explicit(&g_cv_mtl_slots[s].done, memory_order_acquire) < g_cv_mtl_slots[s].fence) all_done = 0;
        }
        if (all_done) break;
        usleep(500);
    }
}

enum { OW = 2880, OH = 1620, SQ = 192, DX = 96, DY = 48 };
static int sq_x(int k) { return 480 + k * DX; }
static int sq_y(int k) { return 360 + k * DY; }

static tex_t make_tex(uint64_t serial, unsigned w, unsigned h, int format) {
    tex_t t = {.magic = MAGIC('T', 'E', 'X', 0), .serial = serial, .off = serial << 24};
    t.d = (nvn_texdesc){.target = NVN_TEXTURE_TARGET_2D, .format = format, .width = w, .height = h, .depth = 1, .levels = 1, .samples = 1, .flags = NVN_TEXTURE_FLAGS_IMAGE};
    nvn_tex_layout(&t.d, &t.L);
    return t;
}

static void upload_tex_bytes(id<MTLTexture> t, const void *p, NSUInteger bpp) {
    NSUInteger row = t.width * bpp, n = row * t.height;
    id<MTLBuffer> b = [g_dev newBufferWithLength:n options:MTLResourceStorageModeShared];
    memcpy(b.contents, p, n);
    T4 *cb = t4_begin(); id<MTL4ComputeCommandEncoder> e = t4_copy(cb); t4_use(cb, b); t4_use(cb, t);
    [e copyFromBuffer:b sourceOffset:0 sourceBytesPerRow:row sourceBytesPerImage:n sourceSize:MTLSizeMake(t.width, t.height, 1) toTexture:t destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
    t4_end(cb, e); t4_wait(cb);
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
static int g_tick;

static id<CAMetalDrawable> step_tick(void) {
    id<CAMetalDrawable> dr = next_dr();
    FakeLinkUpdateW66 *u = [FakeLinkUpdateW66 new];
    u.drawable = dr;
    u.targetPresentationTimestamp = g_ts + g_tick++ / 60.0;
    @autoreleasepool { [g_delegate metalDisplayLink:(CAMetalDisplayLink *)(id)u needsUpdate:(CAMetalDisplayLinkUpdate *)u]; }
    return dr;
}

static void settle(void) {
    pthread_mutex_lock(&g_pq_mu);
    struct timespec ts; clock_gettime(CLOCK_REALTIME, &ts); ts.tv_sec += 5;
    while (g_pq_inflight && pthread_cond_timedwait(&g_pq_cv, &g_pq_mu, &ts) != ETIMEDOUT) {}
    pthread_mutex_unlock(&g_pq_mu);
}

static int interp_state(void) {
    os_unfair_lock_lock(&g_fg_lk);
    int st = g_fg_fi.state;
    os_unfair_lock_unlock(&g_fg_lk);
    return st;
}

static uint8_t *readback_bgra(id<MTLTexture> t) {
    NSUInteger row = t.width * 4, sz = row * t.height;
    id<MTLBuffer> b = [g_dev newBufferWithLength:sz options:MTLResourceStorageModeShared];
    T4 *cb = t4_begin(); id<MTL4ComputeCommandEncoder> e = t4_copy(cb); t4_use(cb, t); t4_use(cb, b);
    [e copyFromTexture:t sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(t.width, t.height, 1) toBuffer:b destinationOffset:0 destinationBytesPerRow:row destinationBytesPerImage:sz];
    t4_end(cb, e); t4_wait(cb);
    uint8_t *out = (uint8_t *)malloc(sz);
    memcpy(out, b.contents, sz);
    return out;
}

// Draw moving red square + exact RG16F velocity + reversed depth at 2880x1620,
// plus optional pre-HUD scene snapshot vs full-res HUD (crisp cyan bar + 50% dark translucent box).
static void draw_ounce_frame(int k, NSUInteger cw, NSUInteger ch, int with_hud,
                             id<MTLTexture> win, id<MTLTexture> scene_tex, id<MTLTexture> dep, id<MTLTexture> vel) {
    static uint8_t *wbuf, *sbuf;
    static float *dbuf;
    static __fp16 *vbuf;
    if (!wbuf) {
        wbuf = (uint8_t *)malloc((size_t)OW * OH * 4u);
        sbuf = (uint8_t *)malloc((size_t)OW * OH * 4u);
        dbuf = (float *)malloc((size_t)OW * OH * 4u);
        vbuf = (__fp16 *)malloc((size_t)OW * OH * 4u);
    }
    int x = sq_x(k), y = sq_y(k);
    // Scale square coordinates into active crop (cw x ch) so moving square spans crop consistently across DRS steps.
    double sx_f = (double)cw / (double)OW, sy_f = (double)ch / (double)OH;
    int cx0 = (int)lround(x * sx_f), cy0 = (int)lround(y * sy_f);
    int csq_w = (int)lround(SQ * sx_f), csq_h = (int)lround(SQ * sy_f);
    float mv_x = (float)(-DX * sx_f), mv_y = (float)(-DY * sy_f);
    __fp16 h_mvx = (__fp16)mv_x, h_mvy = (__fp16)mv_y, h_zero = (__fp16)0.0f;

    memset(sbuf, 28, (size_t)OW * OH * 4u);
    memset(dbuf, 0, (size_t)OW * OH * 4u);
    memset(vbuf, 0, (size_t)OW * OH * 4u);
    for (int j = 0; j < (int)ch; j++) {
        uint8_t *sr = sbuf + (size_t)j * OW * 4u;
        float *dr = dbuf + (size_t)j * OW;
        __fp16 *vr = vbuf + (size_t)j * OW * 2u;
        int in_y = (j >= cy0 && j < cy0 + csq_h);
        for (int i = 0; i < (int)cw; i++) {
            sr[4 * i + 3] = 255;
            if (in_y && i >= cx0 && i < cx0 + csq_w) {
                sr[4 * i + 0] = 240; sr[4 * i + 1] = 24; sr[4 * i + 2] = 24; sr[4 * i + 3] = 255;
                dr[i] = 0.75f;
                vr[2 * i + 0] = h_mvx;
                vr[2 * i + 1] = h_mvy;
            } else {
                vr[2 * i + 0] = h_zero;
                vr[2 * i + 1] = h_zero;
            }
        }
    }
    memcpy(wbuf, sbuf, (size_t)OW * OH * 4u);
    if (with_hud) {
        // 1. Crisp 2-px bright cyan HUD bar at fixed (120..360, 120..121)
        for (int j = 120; j < 122; j++) {
            for (int i = 120; i < 360; i++) {
                uint8_t *q = wbuf + ((size_t)j * OW + (size_t)i) * 4u;
                q[0] = 0; q[1] = 255; q[2] = 255; q[3] = 255;
            }
        }
        // 2. 50% translucent dark HUD box covering a horizontal strip across the moving square's path
        for (int j = 500; j < 820; j++) {
            for (int i = 700; i < 1400; i++) {
                uint8_t *q = wbuf + ((size_t)j * OW + (size_t)i) * 4u;
                q[0] = (uint8_t)(q[0] / 2);
                q[1] = (uint8_t)(q[1] / 2);
                q[2] = (uint8_t)(q[2] / 2);
            }
        }
    }
    upload_tex_bytes(win, wbuf, 4);
    if (scene_tex) upload_tex_bytes(scene_tex, sbuf, 4);
    upload_tex_bytes(dep, dbuf, 4);
    upload_tex_bytes(vel, vbuf, 4);
}

int main(void) { @autoreleasepool {
    alarm(180); setbuf(stdout, NULL);
    setenv("DM_FRAMEGEN", "1", 1);
    setenv("DM_FRAMEGEN_MAX_1080", "1", 1);
    setenv("DM_FRAMEGEN_HOST_MOTION", "0", 1);
    setenv("DM_PRESENT_REPEAT", "0", 1);
    setenv("DM_FPS", "30", 1);
    setenv("DM_PRESENT_HZ", "0", 1);
    setenv("DM_PRESENT_TRIM", "0", 1);
    setenv("DM_PRESENT_SNAP", "0", 1);
    setenv("DM_PRESENT_SHARPEN", "0", 1);
    setenv("DM_PRESENT_UPSCALE", "off", 1);
    setenv("DM_POST_AA", "off", 1);
    setenv("DM_PSO_PREPARE", "0", 1);
    unsetenv("DM_PRESET");

    mtl_init();
    if (!fg_supported()) {
        printf("wave_a2_a3: no Metal 4 MetalFX frame interpolator on %s; skipped\n", g_dev ? g_dev.name.UTF8String : "(nil)");
        return 0;
    }

    // ---- PART A: Wave A2 fg_work_dims unit checks across all 3 paths & DRS steps ----
    {
        const int paths[3] = { FG_PATH_PRESENT, FG_PATH_NDSR, FG_PATH_DLSS };
        const NSUInteger drs[4][4] = {
            {0, 0, 2880, 1620},
            {0, 0, 2400, 1350},
            {0, 0, 1920, 1080},
            {0, 0, 1600, 900},
        };
        int all_1080 = 1;
        for (int p = 0; p < 3; p++) {
            fg_cap c = {0};
            c.path = paths[p]; c.iw = 2880; c.ih = 1620; c.cw = 2880; c.ch = 1620;
            for (int d = 0; d < 4; d++) {
                NSUInteger fw = 0, fh = 0;
                fg_work_dims(&c, 2880, 1620, drs[d], &fw, &fh);
                if (fw != 1920 || fh != 1080) all_1080 = 0;
            }
        }
        CHECK(all_1080, "fg_work_dims normalizes all 3 paths (PRESENT/NDSR/DLSS) & 4 DRS crops inside 2880x1620 to fixed 1920x1080");
    }

    // ---- PART B: Wave A2 Live Metal 4 2880x1620 Fixed-Canvas + DRS + Drawable-Res HUD ----
    g_test_layer = offscreen_layer();
    mtl_present_layer(OW, OH);
    g_dm_present_link = 1; g_link_started = 1; g_link_owns_layer = 1;
    g_delegate = [NvMetalDisplayLinkDelegate new];
    g_ts = CACurrentMediaTime() + 1.0;

    tex_t win = make_tex(98001, OW, OH, NVN_FORMAT_RGBA8);
    tex_t dep = make_tex(98002, OW, OH, NVN_FORMAT_DEPTH32F);
    tex_t vel = make_tex(98003, OW, OH, NVN_FORMAT_RG16F);
    mtl_tex_init(&win); mtl_tex_init(&dep); mtl_tex_init(&vel);

    MTLTextureDescriptor *sd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:OW height:OH mipmapped:NO];
    sd.storageMode = MTLStorageModePrivate;
    sd.usage = MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView;
    id<MTLTexture> scene_snap = [g_dev newTextureWithDescriptor:sd];
    res_add(scene_snap); res_commit();

    const double per = 2.0 / 60.0;
    id<MTLTexture> wt = tex_mtl(&win), dt = tex_mtl(&dep), vt = tex_mtl(&vel);
    uint64_t created0 = atomic_load(&g_fg_fi_created);

    id<CAMetalDrawable> (^run_ounce_frame)(int, NSUInteger, NSUInteger, int, id<CAMetalDrawable> *) =
        ^id<CAMetalDrawable>(int k, NSUInteger cw, NSUInteger ch, int with_hud, id<CAMetalDrawable> *second) {
            atomic_fetch_add(&g_cur_frame, 1);
            draw_ounce_frame(k, cw, ch, with_hud, wt, with_hud ? scene_snap : nil, dt, vt);
            NSUInteger rect[4] = {0, 0, cw, ch};
            fg_depth_seen(dt, 1, 0.0);
            fg_depth_pass_end(dt, 120, rect);
            fg_velocity_seen(vt, 1);
            int crop[4] = {0, 0, (int)cw, (int)ch};
            present_enqueue(&win, per, (cw != OW || ch != OH) ? crop : NULL, NULL);
            if (with_hud) {
                uint64_t v = atomic_load(&g_fg_cap_v);
                os_unfair_lock_lock(&g_fg_lk);
                fg_cap *slot = &g_fg_cap[v % FG_RING];
                if (slot->v == v) { slot->scene_col = scene_snap; slot->has_scene_col = 1; }
                os_unfair_lock_unlock(&g_fg_lk);
            }
            id<CAMetalDrawable> a = step_tick();
            *second = step_tick();
            settle();
            return a;
        };

    id<CAMetalDrawable> d1 = nil, d0 = nil;
    // Warm up and create the single 1920x1080 -> 1920x1080 interpolator at 2880x1620
    d0 = run_ounce_frame(0, 2880, 1620, 0, &d1);
    d0 = run_ounce_frame(1, 2880, 1620, 0, &d1);
    for (int i = 0; i < 500 && interp_state() < 2; i++) usleep(10000);
    CHECK(interp_state() == 2, "MetalFX 1920x1080 interpolator created for 2880x1620 Ounce-scale capture");

    // Step across 2880x1620 -> 2400x1350 -> 2880x1620 and verify 100% single interpolator reuse + midpoint accuracy
    for (int k = 2; k <= 5; k++) d0 = run_ounce_frame(k, 2880, 1620, 0, &d1);
    d0 = run_ounce_frame(6, 2400, 1350, 0, &d1);
    d0 = run_ounce_frame(7, 2880, 1620, 0, &d1);
    uint64_t created1 = atomic_load(&g_fg_fi_created);
    CHECK(created1 - created0 == 1, "single fixed 1920x1080 interpolator reused across 2880x1620 <-> 2400x1350 DRS (g_fg_fi_created == 1)");
    CHECK(g_fg_norm_dep != nil && g_fg_norm_dep.width == 1920 && g_fg_norm_dep.height == 1080 && g_fg_norm_dep.pixelFormat == MTLPixelFormatDepth32Float,
          "g_fg_norm_dep normalized 2880x1620 depth -> 1920x1080 Depth32Float");
    CHECK(g_fg_norm_mot != nil && g_fg_norm_mot.width == 1920 && g_fg_norm_mot.height == 1080 && g_fg_norm_mot.pixelFormat == MTLPixelFormatRG16Float,
          "g_fg_norm_mot normalized 2880x1620 motion -> 1920x1080 RG16Float");

    // Measure moving square midpoint on frame 7 generated drawable (2880x1620)
    {
        uint8_t *px = readback_bgra(d0.texture);
        double sx = 0, sy = 0, cnt = 0;
        for (int j = 0; j < OH; j++) {
            for (int i = 0; i < OW; i++) {
                const uint8_t *q = px + ((size_t)j * OW + (size_t)i) * 4u;
                if (q[2] > 160 && q[1] < 80 && q[0] < 80) { sx += i; sy += j; cnt += 1.0; }
            }
        }
        free(px);
        double cx = cnt > 0 ? sx / cnt + 0.5 : -1.0;
        double cy = cnt > 0 ? sy / cnt + 0.5 : -1.0;
        double mx = sq_x(7) - DX / 2.0 + SQ / 2.0;
        double my = sq_y(7) - DY / 2.0 + SQ / 2.0;
        printf("ounce 2880x1620 frame 7 midpoint: got=(%.1f, %.1f) expect=(%.1f, %.1f) red_px=%.0f\n", cx, cy, mx, my, cnt);
        CHECK(fabs(cx - mx) <= 5.0 && fabs(cy - my) <= 5.0 && cnt >= SQ * SQ * 0.75,
              "2880x1620 -> 1920x1080 normalized depth & scaled velocity placed square at true midpoint");
    }

    // Drawable-resolution separable HUD test at 2880x1620 (scale_in == 1, use_ui_present_hud == 1)
    for (int k = 8; k <= 10; k++) d0 = run_ounce_frame(k, 2880, 1620, 1, &d1);
    {
        uint8_t *px = readback_bgra(d0.texture);
        // 1. Crisp cyan 2-px HUD bar at (120..360, 120..121) must stay sharp full-res cyan (B=255, G=255, R=0)
        double max_bar_err = 0.0;
        for (int j = 120; j < 122; j++) {
            for (int i = 130; i < 350; i++) {
                const uint8_t *q = px + ((size_t)j * OW + (size_t)i) * 4u;   // BGRA
                double eb = fabs((double)q[0] - 255.0) / 255.0;
                double eg = fabs((double)q[1] - 255.0) / 255.0;
                double er = fabs((double)q[2] - 0.0) / 255.0;
                double e = fmax(eb, fmax(eg, er));
                if (e > max_bar_err) max_bar_err = e;
            }
        }
        // 2. Inside 50% dark box (x in 700..1400, y in 500..820):
        //    For k=10: F(10) square is at x=1440 (outside box!), wait -> check where k=8..10 squares are:
        //    k=8: x=480+8*96=1248, y=360+8*48=744 (inside box! x=1248..1440, y=744..936 -> overlap x=1248..1400, y=744..820)
        //    Let's test k=6 with_hud directly so F(6) square is at x=1056..1248, y=648..840 (strictly inside x=700..1400, y=500..820)!
        free(px);
        printf("drawable-res HUD cyan bar max_err=%.4f\n", max_bar_err);
        CHECK(max_bar_err < 0.02, "drawable-res separable HUD preserved crisp 2-px native 2880x1620 HUD bar");
    }
    // Run translucent 50% box test where moving square crosses inside box (k=4 -> 5 -> 6):
    // k=5: x=960..1152, y=600..792; k=6: x=1056..1248, y=648..840; midpoint=(1008..1200, 624..816)
    for (int k = 4; k <= 6; k++) d0 = run_ounce_frame(k, 2880, 1620, 1, &d1);
    {
        uint8_t *px = readback_bgra(d0.texture);
        // Sample inside darkened midpoint square (x=1080, y=700): should be ~50% of red (R ~ 120)
        const uint8_t *q_mid = px + ((size_t)700 * OW + (size_t)1080) * 4u;
        // Sample inside F(6)-only right strip (x=1230, y=740) which is NOT at midpoint (midpoint ends at x=1200)
        // Must be dark background (~14), NOT a bright ghost of F(6) (R~120) or inverted shadow!
        const uint8_t *q_ghost = px + ((size_t)740 * OW + (size_t)1230) * 4u;
        printf("50%% translucent HUD box: mid_rgb=(%u,%u,%u) non_mid_fn_pos_rgb=(%u,%u,%u)\n",
               q_mid[2], q_mid[1], q_mid[0], q_ghost[2], q_ghost[1], q_ghost[0]);
        CHECK(q_mid[2] >= 95 && q_mid[2] <= 145 && q_mid[1] < 35, "50% dark translucent HUD box darkened interpolated midpoint square cleanly");
        CHECK(q_ghost[2] < 45 && q_ghost[1] < 45 && q_ghost[0] < 45, "50% dark translucent HUD box left zero silhouette ghost of F(n) old position");
        free(px);
    }

    // ---- PART C: 60 -> 120 Hz GPU Over-Budget Step-Aside + fg_link_release cleanup ----
    {
        // Enable 60 -> 120 Hz mode
        atomic_store(&g_fg_mode_120, 1);
        atomic_store(&g_fg_captured, 1);
        setenv("DM_FPS", "60", 1);
        CHECK(fg_keeps_120hz() == 1, "60 -> 120 Hz enabled before over-budget samples");
        pthread_mutex_lock(&g_pq_mu);
        fg_120_budget_reset_locked();
        uint64_t t0 = now_ns();
        int tripped_early = 0;
        for (int i = 0; i < 11; i++) tripped_early |= fg_120_budget_note_locked(14.5, t0);
        for (int i = 0; i < 5; i++) tripped_early |= fg_120_budget_note_locked(5.0, t0);
        pthread_mutex_unlock(&g_pq_mu);
        CHECK(!tripped_early && !fg_120_overbudget_now() && fg_keeps_120hz() == 1,
              "11/16 samples > 8.0 ms does not prematurely trip 60 -> 120 Hz step-aside");

        pthread_mutex_lock(&g_pq_mu);
        int tripped = 0;
        for (int i = 0; i < 12; i++) tripped |= fg_120_budget_note_locked(22.9, t0);
        for (int i = 0; i < 4; i++) tripped |= fg_120_budget_note_locked(5.5, t0);
        uint64_t until1 = atomic_load(&g_fg_120_backoff_until_ns);
        pthread_mutex_unlock(&g_pq_mu);
        CHECK(tripped && fg_120_overbudget_now() && !fg_keeps_120hz() && (until1 - t0) == 15000000000ull,
              "12/16 samples > 8.0 ms (22.9 ms) trips 15 s backoff and steps aside to native 60 fps");

        // Second trip doubles backoff to 30 s
        pthread_mutex_lock(&g_pq_mu);
        int tripped2 = 0;
        for (int i = 0; i < 16; i++) tripped2 |= fg_120_budget_note_locked(13.7, t0);
        uint64_t until2 = atomic_load(&g_fg_120_backoff_until_ns);
        pthread_mutex_unlock(&g_pq_mu);
        CHECK(tripped2 && (until2 - t0) == 30000000000ull, "consecutive 60 -> 120 Hz over-budget trip doubles backoff to 30 s");

        // fg_link_release releases g_fg_norm_dep/g_fg_norm_mot and resets budget window
        settle();
        pthread_mutex_lock(&g_fg_res_mu);
        int64_t rel_b = fg_link_release();
        pthread_mutex_unlock(&g_fg_res_mu);
        CHECK(rel_b >= 0 && !g_fg_norm_dep && !g_fg_norm_mot && !fg_120_overbudget_now() && fg_keeps_120hz() == 1,
              "fg_link_release freed g_fg_norm_dep + g_fg_norm_mot and cleared 120 Hz backoff");
    }

    // ---- PART D: Wave A3 Zero-Copy CVMetalTextureCache NV12 -> RGBA8 Parity ----
    {
        const size_t pool_sz = 8u * 1024u * 1024u;
        void *pool_mem = NULL;
        assert(posix_memalign(&pool_mem, 16384u, pool_sz) == 0 && pool_mem != NULL);
        memset(pool_mem, 0x5A, pool_sz);
        mtl_pool_add(pool_mem, pool_sz);
        res_commit();

        struct { uint32_t sw, sh, dw, dh; OSType pf; int cs, full; const char *name; } cases[5] = {
            { 640,  360,  640,  360, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, 1, 0, "420v 640x360 BT.601" },
            { 1280, 720,  1280, 720, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, 2, 0, "420v 1280x720 BT.709" },
            { 1280, 720,  1280, 720, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, 3, 0, "420v 1280x720 BT.2020" },
            { 1280, 720,  1280, 720, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,  2, 1, "420f 1280x720 BT.709 full" },
            { 620,  350,  640,  360, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, 0, 0, "420v 620x350->640x360 padded" },
        };
        uint64_t g0 = atomic_load(&g_cv_mtl_gpu_frames);
        for (int ci = 0; ci < 5; ci++) {
            uint32_t sw = cases[ci].sw, sh = cases[ci].sh, dw = cases[ci].dw, dh = cases[ci].dh;
            uint32_t stride = (dw * 4u + 63u) & ~63u;
            uint8_t *dst = (uint8_t *)pool_mem;
            memset(dst, 0xCC, (size_t)stride * dh);
            CVPixelBufferRef pb = make_iosurface_cvpb(sw, sh, cases[ci].pf, (uint32_t)(ci + 1));
            CHECK(pb != NULL, cases[ci].name);
            int ok = mtl_cv_nv12_to_rgba_try(pb, sw, sh, dst, dw, dh, stride, cases[ci].cs, cases[ci].full);
            CHECK(ok == 1, "mtl_cv_nv12_to_rgba_try dispatched zero-copy GPU conversion");
            wait_cv_mtl_idle(g_cv_mtl_seq);

            uint8_t *ref = (uint8_t *)malloc((size_t)stride * dh);
            memset(ref, 0xCC, (size_t)stride * dh);
            CVPixelBufferLockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
            ref_nv12_to_rgba(
                (const uint8_t *)CVPixelBufferGetBaseAddressOfPlane(pb, 0),
                CVPixelBufferGetBytesPerRowOfPlane(pb, 0),
                (const uint8_t *)CVPixelBufferGetBaseAddressOfPlane(pb, 1),
                CVPixelBufferGetBytesPerRowOfPlane(pb, 1),
                sw, sh, ref, dw, dh, stride, cases[ci].cs, cases[ci].full);
            CVPixelBufferUnlockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);

            int max_diff = 0;
            for (uint32_t y = 0; y < dh; y++) {
                const uint8_t *gr = dst + (size_t)y * stride;
                const uint8_t *rr = ref + (size_t)y * stride;
                for (uint32_t x = 0; x < dw * 4u; x++) {
                    int d = abs((int)gr[x] - (int)rr[x]);
                    if (d > max_diff) max_diff = d;
                }
            }
            printf("cv_nv12_to_rgba [%s]: max_abs_diff=%d\n", cases[ci].name, max_diff);
            CHECK(max_diff == 0, "GPU CVMetalTextureCache NV12->RGBA8 matches CPU md_rgba_strided bit-exactly (max_abs_diff == 0)");
            free(ref);
            CVPixelBufferRelease(pb);
        }
        CHECK(atomic_load(&g_cv_mtl_gpu_frames) - g0 == 5u, "all 5 8-bit NV12 cases ran on zero-copy GPU path");

        // 10-bit bi-planar must cleanly return 0 (CPU fallback)
        CVPixelBufferRef pb10 = make_iosurface_cvpb(640, 360, kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, 99);
        if (pb10) {
            uint64_t fb0 = atomic_load(&g_cv_mtl_cpu_fallbacks);
            int r10 = mtl_cv_nv12_to_rgba_try(pb10, 640, 360, pool_mem, 640, 360, 640 * 4u, 3, 0);
            CHECK(r10 == 0 && atomic_load(&g_cv_mtl_cpu_fallbacks) == fb0 + 1u,
                  "10-bit x420 CVPixelBuffer cleanly rejected to CPU fallback");
            CVPixelBufferRelease(pb10);
        }
        cv_mtl_trim(1);
        CHECK(!gpu_gone(), "Metal 4 GPU stayed healthy with zero errors across Wave A2 + Wave A3");
        mtl_pool_del(pool_mem);
        free(pool_mem);
    }

    res_remove(scene_snap); res_commit();
    printf("wave_a2_a3_mtl4: %d checks, %d failed\n", checks, failed);
    return failed != 0;
}}
"""


class TestWaveARomfsFgCvMetal(unittest.TestCase):
    def test_wave_a1_romfs_parallel_demand_and_dedup_asan(self) -> None:
        with tempfile.TemporaryDirectory(prefix="w66_a1_") as td:
            src = pathlib.Path(td) / "t_wave_a1.c"
            exe = pathlib.Path(td) / "t_wave_a1"
            src.write_text(WAVE_A1_C, encoding="utf-8")
            cmd = [
                "clang", "-O2", "-g", "-fsanitize=address,undefined",
                "-Wall", "-Wno-unused-function", "-DDM_ZSTD=1",
                f"-I{HOST_DIR}", f"-I{ZSTD_DIR}",
                str(src), str(ZSTD_DIR / "zstddeclib.c"),
                "-lpthread", "-lcompression", "-o", str(exe),
            ]
            c_res = subprocess.run(cmd, capture_output=True, text=True, env=_dev_env(), cwd=REPO)
            self.assertEqual(c_res.returncode, 0, f"Wave A1 compile failed:\n{c_res.stderr}")
            r_res = subprocess.run([str(exe)], capture_output=True, text=True, env=_dev_env(), cwd=REPO, timeout=60)
            self.assertEqual(
                r_res.returncode, 0,
                f"Wave A1 runtime failed:\nSTDOUT:\n{r_res.stdout}\nSTDERR:\n{r_res.stderr}",
            )
            self.assertIn("0 failed", r_res.stdout)

    @unittest.skipUnless(sys.platform == "darwin", "Metal 4 GPU tests require macOS Apple Silicon")
    def test_wave_a2_and_a3_metal4_gpu_validation(self) -> None:
        game = "0400486024DEC000"
        game_h_dir = HOST_DIR / "gen" / game
        msl_h_dir = HOST_DIR / "gen" / "msl-macosx"
        self.assertTrue((msl_h_dir / "host_msl_gen.h").exists(), "host_msl_gen.h must be built first")
        self.assertTrue((game_h_dir / "game_profile.h").exists(), "game_profile.h must be built first")

        with tempfile.TemporaryDirectory(prefix="w66_a23_") as td:
            src = pathlib.Path(td) / "t_wave_a23.m"
            zobj = pathlib.Path(td) / "zstddeclib.o"
            exe = pathlib.Path(td) / "t_wave_a23"
            src.write_text(WAVE_A2_A3_M, encoding="utf-8")

            zc = subprocess.run(
                [
                    "clang", "-O2", "-g", "-Wno-unused-function", "-Wno-unused-const-variable",
                    f"-I{ZSTD_DIR}", "-c", str(ZSTD_DIR / "zstddeclib.c"), "-o", str(zobj),
                ],
                capture_output=True, text=True, env=_dev_env(), cwd=REPO,
            )
            self.assertEqual(zc.returncode, 0, f"zstd compile failed:\n{zc.stderr}")

            cmd = [
                "clang", "-O1", "-g", "-Wall", "-Wno-unused-function",
                "-DDM_ZSTD=1", "-fobjc-arc",
                f"-I{ZSTD_DIR}", f"-I{GFX_DIR / 'nvn' / 'include'}",
                f"-I{TESTS_DIR}", f"-I{game_h_dir}", f"-I{msl_h_dir}",
                "-o", str(exe), str(src), *_mtl_test_sources(), str(zobj),
                "-framework", "Metal", "-framework", "MetalFX", "-framework", "Foundation",
                "-framework", "IOKit", "-framework", "QuartzCore", "-framework", "ImageIO",
                "-framework", "CoreGraphics", "-framework", "UniformTypeIdentifiers",
                "-framework", "CoreML", "-framework", "CoreVideo", "-framework", "IOSurface",
            ]
            cc = subprocess.run(cmd, capture_output=True, text=True, env=_dev_env(), cwd=REPO)
            self.assertEqual(cc.returncode, 0, f"Wave A2/A3 compile failed:\n{cc.stderr}")

            env = _dev_env({"MTL_DEBUG_LAYER": "1", "DM_NVN_ENC_THREAD": "0"})
            rr = subprocess.run([str(exe)], capture_output=True, text=True, env=env, cwd=REPO, timeout=120)
            self.assertEqual(
                rr.returncode, 0,
                f"Wave A2/A3 Metal 4 test failed:\nSTDOUT:\n{rr.stdout}\nSTDERR:\n{rr.stderr}",
            )
            self.assertIn("0 failed", rr.stdout)
            self.assertNotIn("validation failed", rr.stderr.lower())


if __name__ == "__main__":
    unittest.main()
