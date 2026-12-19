#!/usr/bin/env python3
"""Wave B verification suite (nx18-x3-preview):
- Wave B1: Bounded Auto-HDR gain-map hold (<=9 frames, <=150 ms at thermal<=0),
  non-renewal on repeated misses, smooth analytical crossfade to auto_hdr_p3,
  and immediate invalidation on scene cut / loading / geometry change / thermal>=1
  (live Metal 4, MTL_DEBUG_LAYER=1).
- Wave B2: Decoupled Switch 1 DM_GUEST_FILE admission margin vs DM_NVN_NATIVE_SCALE,
  RomFS MADV_FREE_REUSABLE/REUSE proactive trim with 3-counter ledger and consecutive
  trim==0 (ASan + UBSan), Metal 3-counter trim ledger across unfinished GPU fence,
  and bounded frame-boundary proactive pre-Jetsam trim (live Metal 4, MTL_DEBUG_LAYER=1).
- Wave B3: Launch-time SDR P3 (BGR10A2Unorm, wantsExtendedDynamicRangeContent=NO) in
  Battery Saver / Low Power Mode without demoting native Switch 2 HDR; unconditional
  batteryMonitoringEnabled; dm_heat_charging_now() Unknown->1 / Unplugged->0 wired into
  hle_nvn.c; zero UIScreen.brightness writes in front_heat_dim; live Metal 4
  fs_heat_dim_linear (RGBA16Float) and fs_heat_dim_srgb (BGR10A2Unorm, BGRA8Unorm)
  0.88x linear-light parity and undimmed offscreen capture (MTL_DEBUG_LAYER=1).
"""

import os
import pathlib
import re
import subprocess
import sys
import tempfile
import unittest

REPO = pathlib.Path(__file__).resolve().parents[3]
HOST_DIR = REPO / "dm" / "host"
GFX_DIR = REPO / "dm" / "gfx"
NVN_DIR = GFX_DIR / "nvn"
MSL_DIR = GFX_DIR / "msl"
IOS_SRC = REPO / "dm" / "ios" / "Sources"
TESTS_DIR = GFX_DIR / "tests"
ZSTD_DIR = REPO / "dm" / "third_party" / "zstd"


def _dev_env(extra=None):
    env = os.environ.copy()
    env.setdefault("DEVELOPER_DIR", "/Applications/Xcode.app/Contents/Developer")
    env.setdefault("CCACHE_DISABLE", "1")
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


WAVE_B2_ROMFS_C = r"""
#define DM_ZSTD 1
#include "romfs_image.h"
#include <assert.h>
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

int main(void) {
    char path[] = "/tmp/w67_romfs_XXXXXX";
    int fd = mkstemp(path);
    assert(fd >= 0);
    FILE *f = fdopen(fd, "wb");
    assert(f != NULL);

    uint8_t hdr[48] = {0};
    memcpy(hdr, "DMROMFS2", 8);
    assert(fwrite(hdr, 1, sizeof hdr, f) == sizeof hdr);

    const uint32_t bsz = 65536u;
    const size_t data_len = (size_t)bsz * 4u;
    const size_t plain_len = 8192u;
    uint8_t *payload = (uint8_t *)malloc(data_len);
    uint8_t *plain = (uint8_t *)malloc(plain_len);
    assert(payload != NULL && plain != NULL);
    for (size_t i = 0; i < data_len; i++) payload[i] = (uint8_t)((i * 131u + 17u) & 0xffu);
    for (size_t i = 0; i < plain_len; i++) plain[i] = (uint8_t)((i * 53u + 9u) & 0xffu);

    uint64_t off_plain = (uint64_t)ftell(f);
    assert(fwrite(plain, 1, plain_len, f) == plain_len);
    uint64_t off_zstd = build_zstd_entry(f, payload, data_len, bsz);

    uint64_t ioff = (uint64_t)ftell(f);
    while (ioff & 7u) { fputc(0, f); ioff++; }
    const char *n0 = "a_plain.bin";
    const char *n1 = "b_zstd.bin";
    img_ent ents[3];
    memset(ents, 0, sizeof ents);
    ents[0] = (img_ent){ .a = 1, .b = 2, .name = 0, .nlen = 0, .type = 0, .flags = 0 };
    ents[1] = (img_ent){ .a = off_plain, .b = plain_len, .name = 0, .nlen = (uint16_t)strlen(n0), .type = 1, .flags = 0 };
    ents[2] = (img_ent){ .a = off_zstd, .b = data_len, .name = (uint32_t)strlen(n0), .nlen = (uint16_t)strlen(n1), .type = 1, .flags = IMG_ENT_ZSTD_BLK };
    assert(fwrite(ents, sizeof(img_ent), 3, f) == 3);
    assert(fwrite(n0, 1, strlen(n0), f) == strlen(n0));
    assert(fwrite(n1, 1, strlen(n1), f) == strlen(n1));
    uint64_t isz = (uint64_t)ftell(f) - ioff;
    uint64_t n = 3;
    memcpy(hdr + 8, &ioff, 8);
    memcpy(hdr + 16, &isz, 8);
    memcpy(hdr + 24, &n, 8);
    assert(fseek(f, 0, SEEK_SET) == 0);
    assert(fwrite(hdr, 1, sizeof hdr, f) == sizeof hdr);
    fclose(f);

    romfs_img *m = romfs_image_open_capped(path, 0);
    CHECK(m != NULL && m->map == NULL, "romfs_image_open_capped(0) opened DMROMFS2 without mmap");

    // 1. Small plain read (<64 KiB) + RFC 8878 Zstd block entry (populates cache_slab + zcache)
    uint8_t *out_p = (uint8_t *)calloc(1, plain_len);
    uint8_t *out = (uint8_t *)calloc(1, data_len);
    assert(out_p != NULL && out != NULL);
    ssize_t rp = romfs_image_read_ent(m, &m->e[1], out_p, plain_len, 0);
    CHECK(rp == (ssize_t)plain_len && memcmp(out_p, plain, plain_len) == 0, "small plain read matches byte-exactly");

    // 2. Populate zcache via RFC 8878 Zstd block entry (and ensure slab is populated via a tiny 64-byte read if bypassed)
    ssize_t rz = romfs_image_read_ent(m, &m->e[2], out, data_len, 0);
    CHECK(rz == (ssize_t)data_len && memcmp(out, payload, data_len) == 0, "initial Zstd read matches payload byte-exactly");
    CHECK(m->cache_slab != NULL && !m->cache_slab_reusable, "cache_slab allocated and populated");

    // 3. Proactive trim with budget advises slab MADV_FREE_REUSABLE, invalidates ways, and evicts zcache
    size_t budget = (size_t)ROMFS_CACHE_WAYS * (size_t)ROMFS_CACHE_BLK + (size_t)bsz * 2u;
    size_t got = romfs_image_trim_proactive(m, budget);
    uint64_t ret1 = atomic_load(&m->trim_retired_bytes);
    uint64_t rel1 = atomic_load(&m->trim_released_bytes);
    CHECK(got > 0 && ret1 >= got && rel1 >= got, "proactive trim reports retired and released bytes");
    CHECK(m->cache_slab_reusable == 1, "cache_slab marked MADV_FREE_REUSABLE");
    int all_inval = 1;
    for (int w = 0; w < ROMFS_CACHE_WAYS; w++) if (m->cache_blk_off[w] != UINT64_MAX) all_inval = 0;
    CHECK(all_inval, "all cache_slab ways invalidated after proactive trim");

    // 4. Consecutive romfs_image_trim must NOT double-count already-reusable slab
    (void)romfs_image_trim(m);
    size_t t3 = romfs_image_trim(m);
    CHECK(t3 == 0, "consecutive romfs_image_trim returns 0 (no double-count)");

    // 5. Re-read calls MADV_FREE_REUSE, increments trim_rebuilt_bytes, and returns exact data
    memset(out_p, 0, plain_len);
    memset(out, 0, data_len);
    CHECK(romfs_image_read_ent(m, &m->e[1], out_p, plain_len, 0) == (ssize_t)plain_len && memcmp(out_p, plain, plain_len) == 0,
          "plain re-read after proactive trim matches byte-exactly");
    CHECK(m->cache_slab_reusable == 0, "refill clears cache_slab_reusable via MADV_FREE_REUSE");
    CHECK(romfs_image_read_ent(m, &m->e[2], out, data_len, 0) == (ssize_t)data_len && memcmp(out, payload, data_len) == 0,
          "Zstd re-read payload matches byte-exactly after trim/reuse");
    CHECK(atomic_load(&m->trim_rebuilt_bytes) > 0, "trim_rebuilt_bytes incremented on slab/zcache refill");

    free(out);
    free(out_p);
    free(plain);
    free(payload);
    romfs_image_close(m);
    unlink(path);
    printf("wave_b2_romfs: %d checks, %d failed\n", checks, failed);
    return failed != 0;
}
"""


WAVE_B2_SVC_CHARGING_C = r"""
#include <assert.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

static int checks, failed;
#define CHECK(c, label) do { \
    checks++; \
    if (!(c)) { failed++; fprintf(stderr, "FAIL: %s (line %d)\n", label, __LINE__); } \
    else { printf("PASS: %s\n", label); } \
} while (0)

#define GUEST_HOST_PCT 50
static uint64_t env_size(const char *name, uint64_t def, uint64_t min_v) {
    const char *e = getenv(name);
    if (!e || !*e) return def;
    uint64_t v = strtoull(e, NULL, 0);
    return v && v < min_v ? min_v : v;
}

// Exact guest_host_margin / guest_file_admission_margin snippets injected from dm/host/hle_svc.c
__SVC_MARGIN_CODE__

// Exact dm_heat_charging_now snippet injected from dm/ios/Sources/front_ios.m
static _Atomic int g_bat_state;
__CHARGING_CODE__

int main(void) {
    // 1. Switch 1 DM_GUEST_FILE margin stays identical regardless of DM_NVN_NATIVE_SCALE=1.5
    unsetenv("DM_NVN_NATIVE_SCALE");
    uint64_t pool = 3072ull << 20;
    uint64_t m_base = guest_host_margin(pool);
    uint64_t f_base = guest_file_admission_margin(pool);
    setenv("DM_NVN_NATIVE_SCALE", "1.5", 1);
    uint64_t m_scaled = guest_host_margin(pool);
    uint64_t f_scaled = guest_file_admission_margin(pool);
    CHECK(m_base == m_scaled, "guest_host_margin independent of DM_NVN_NATIVE_SCALE");
    CHECK(f_base == m_base && f_scaled == m_base, "guest_file_admission_margin strictly decoupled from DM_NVN_NATIVE_SCALE");

    // 2. dm_heat_charging_now: Unknown(0)->1, Unplugged(1)->0, Charging(2)->1, Full(3)->1
    atomic_store(&g_bat_state, 0);
    CHECK(dm_heat_charging_now() == 1, "Unknown battery state ineligible for auto-dim (charging=1)");
    atomic_store(&g_bat_state, 1);
    CHECK(dm_heat_charging_now() == 0, "Unplugged battery state eligible for auto-dim (charging=0)");
    atomic_store(&g_bat_state, 2);
    CHECK(dm_heat_charging_now() == 1, "Charging battery state ineligible for auto-dim (charging=1)");
    atomic_store(&g_bat_state, 3);
    CHECK(dm_heat_charging_now() == 1, "Full battery state ineligible for auto-dim (charging=1)");

    printf("wave_b2_svc_charging: %d checks, %d failed\n", checks, failed);
    return failed != 0;
}
"""


WAVE_B_MTL4_M = r"""
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include "nvn_mtl.m"
#include "t_mtl4.h"

int test_focus = 1, test_fullscreen, test_variable_refresh, test_game_fps = 30, test_screen_hz = 120, test_match_fps;
uint64_t test_focus_since;
static _Atomic int test_thermal, test_low_power;
int dm_thermal_now(void) { return atomic_load(&test_thermal); }
int dm_low_power_now(void) { return atomic_load(&test_low_power); }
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

static double srgb_to_lin_d(double c) {
    return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4);
}
static double lin_to_srgb_d(double c) {
    if (c <= 0.0) return 0.0;
    return c <= 0.0031308 ? c * 12.92 : 1.055 * pow(c, 1.0 / 2.4) - 0.055;
}

static id<MTLTexture> make_tex2d(MTLPixelFormat pf, NSUInteger w, NSUInteger h, MTLTextureUsage usage) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:pf width:w height:h mipmapped:NO];
    d.storageMode = MTLStorageModePrivate;
    d.usage = usage;
    id<MTLTexture> t = [g_dev newTextureWithDescriptor:d];
    res_add(t);
    return t;
}

static void upload_rgba8(id<MTLTexture> t, uint8_t r, uint8_t g, uint8_t b, uint8_t a) {
    NSUInteger w = t.width, h = t.height, row = w * 4u, sz = row * h;
    uint8_t *px = (uint8_t *)malloc(sz);
    for (NSUInteger i = 0; i < w * h; i++) {
        px[i * 4 + 0] = b; px[i * 4 + 1] = g; px[i * 4 + 2] = r; px[i * 4 + 3] = a;
    }
    id<MTLBuffer> sb = [g_dev newBufferWithBytes:px length:sz options:MTLResourceStorageModeShared];
    res_add(sb);
    res_commit();
    id<MTL4CommandAllocator> al = [g_dev newCommandAllocator];
    id<MTL4CommandBuffer> cb = [g_dev newCommandBuffer];
    [cb beginCommandBufferWithAllocator:al];
    id<MTL4ComputeCommandEncoder> ce = [cb computeCommandEncoder];
    [ce copyFromBuffer:sb sourceOffset:0 sourceBytesPerRow:row sourceBytesPerImage:sz sourceSize:MTLSizeMake(w, h, 1)
             toTexture:t destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
    [ce endEncoding];
    [cb endCommandBuffer];
    id<MTL4CommandBuffer> arr[1] = {cb};
    [g_q4 commit:arr count:1];
    mtl_drain();
    res_remove(sb); res_commit();
    free(px);
}

static void read_tex_raw(id<MTLTexture> t, void *dst, NSUInteger bpp) {
    NSUInteger w = t.width, h = t.height, row = w * bpp, sz = row * h;
    id<MTLBuffer> sb = [g_dev newBufferWithLength:sz options:MTLResourceStorageModeShared];
    res_add(sb);
    res_commit();
    id<MTL4CommandAllocator> al = [g_dev newCommandAllocator];
    id<MTL4CommandBuffer> cb = [g_dev newCommandBuffer];
    [cb beginCommandBufferWithAllocator:al];
    id<MTL4ComputeCommandEncoder> ce = [cb computeCommandEncoder];
    [ce copyFromTexture:t sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(w, h, 1)
               toBuffer:sb destinationOffset:0 destinationBytesPerRow:row destinationBytesPerImage:sz];
    [ce endEncoding];
    [cb endCommandBuffer];
    id<MTL4CommandBuffer> arr[1] = {cb};
    [g_q4 commit:arr count:1];
    mtl_drain();
    memcpy(dst, sb.contents, sz);
    res_remove(sb); res_commit();
}

static id<MTLTexture> run_present_once(id<MTLTexture> src, MTLPixelFormat dst_pf, int live, float dim_val, int use_now) {
    id<MTLTexture> dst = make_tex2d(dst_pf, 128, 128, MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
    res_commit();
    id<MTL4CommandAllocator> al = [g_dev newCommandAllocator];
    id<MTL4CommandBuffer> cb = [g_dev newCommandBuffer];
    id<MTLBuffer> uvb = [g_dev newBufferWithLength:PRESENT_UV_FLOATS * sizeof(float) options:MTLResourceStorageModeShared];
    res_add(uvb);
    res_commit();
    if (use_now) mtl_present_heat_dim_set_now_for_test(dim_val);
    else mtl_present_heat_dim_target(dim_val);
    if (!g_present_args) {
        MTL4ArgumentTableDescriptor *ad = [MTL4ArgumentTableDescriptor new];
        ad.maxTextureBindCount = 2; ad.maxSamplerStateBindCount = 1; ad.maxBufferBindCount = 1; ad.initializeBindings = YES;
        NSError *pe = nil;
        g_present_args = [g_dev newArgumentTableWithDescriptor:ad error:&pe];
    }
    g_present_bvalid = 0;
    int crop[4] = {0, 0, (int)src.width, (int)src.height};
    [cb beginCommandBufferWithAllocator:al];
    int rc = present_encode_m4_ex(cb, src, dst, crop, uvb, live ? &g_fx_present : NULL, NULL, NULL, NULL, nil, nil);
    CHECK(rc != 0, "present_encode_m4_ex returned non-zero");
    [cb endCommandBuffer];
    id<MTL4CommandBuffer> arr[1] = {cb};
    [g_q4 commit:arr count:1];
    mtl_drain();
    res_remove(uvb); res_commit();
    return dst;
}

static void run_hold_probe(id<MTLTexture> src, NSUInteger r[4], id<MTLTexture> __strong *out_g, uint64_t *out_seq) {
    id<MTL4CommandAllocator> al = [g_dev newCommandAllocator];
    id<MTL4CommandBuffer> cb = [g_dev newCommandBuffer];
    [cb beginCommandBufferWithAllocator:al];
    autohdr_neural_set_src_tex(src);
    *out_g = autohdr_neural_encode(cb, src.gpuResourceID, src.width, src.height, r, 1, 0, out_seq);
    [cb endCommandBuffer];
    id<MTL4CommandBuffer> arr[1] = {cb};
    [g_q4 commit:arr count:1];
    mtl_drain();
    if (out_seq && *out_seq) autohdr_neural_note_done(*out_seq);
}

int main(void) { @autoreleasepool {
    setenv("DM_AUTO_HDR", "2", 1);
    setenv("DM_PRESENT_UPSCALE", "0", 1);
    setenv("DM_PRESENT_SHARPEN", "0", 1);
    setenv("DM_POST_AA", "0", 1);
    mtl_init();
    CHECK(g_dev != nil && g_q4 != nil, "Metal 4 device and queue ready");

    // ---- PART A: Wave B1 Auto-HDR encode_edr_param + crossfade + bounded ANE hold ----
    {
        autohdr_hold_set_weight(1.0f);
        float p1 = autohdr_neural_encode_edr_param(2.5f);
        CHECK(fabsf(p1 - 2.5f) < 1e-4f, "encode_edr_param returns raw headroom at weight 1.0");
        autohdr_hold_set_weight(0.5f);
        float p2 = autohdr_neural_encode_edr_param(2.5f);
        float q2 = floorf(p2 / 16.0f);
        CHECK(p2 >= 16.0f && fabsf(q2 / 4096.0f - 0.5f) < 0.002f && fabsf((p2 - 16.0f * q2) - 2.5f) < 1e-3f,
              "encode_edr_param packs quantized weight and headroom cleanly");
        autohdr_hold_set_weight(0.0f);
        float p3 = autohdr_neural_encode_edr_param(2.5f);
        CHECK(autohdr_hold_get_weight() == 0.0f && fabsf(p3 - 2.5f) < 1e-4f, "weight 0.0 reads back exact 0.0f and passes raw headroom to fs_edr");
        autohdr_hold_set_weight(1e-5f);
        float p_tiny = autohdr_neural_encode_edr_param(2.5f);
        CHECK(p_tiny >= 16.0f && floorf(p_tiny / 16.0f) == 1.0f, "encode_edr_param clamps tiny positive q floor");
        autohdr_hold_set_weight(1.0f);

        // Live GPU crossfade sanity via present.metallib: fs_edr_neural at w=1, w=0.5, w=0 vs fs_edr
        NSError *le = nil;
        id<MTLLibrary> plib = host_lib("present", &le);
        CHECK(plib != nil, "present metallib loaded");
        MTLPixelFormat f16 = MTLPixelFormatRGBA16Float;
        id<MTLRenderPipelineState> pso_edr = host_msl_rps(mtl_comp4(), plib, @"vs", @"fs_edr", 1, &f16, NULL, 1, &le);
        id<MTLRenderPipelineState> pso_n = host_msl_rps(mtl_comp4(), plib, @"vs", @"fs_edr_neural", 1, &f16, NULL, 1, &le);
        CHECK(pso_edr && pso_n, "fs_edr and fs_edr_neural pipelines compiled");
        id<MTLTexture> s_hi = make_tex2d(MTLPixelFormatBGRA8Unorm, 64, 64, MTLTextureUsageShaderRead);
        upload_rgba8(s_hi, 240, 240, 240, 255);
        MTLTextureDescriptor *gd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRG16Float width:64 height:64 mipmapped:NO];
        gd.storageMode = MTLStorageModeShared; gd.usage = MTLTextureUsageShaderRead;
        id<MTLTexture> gtex = [g_dev newTextureWithDescriptor:gd];
        res_add(gtex);
        __fp16 gpx[64 * 64 * 2];
        for (int i = 0; i < 64 * 64; i++) { gpx[i * 2] = (__fp16)1.0f; gpx[i * 2 + 1] = (__fp16)0.9f; }
        [gtex replaceRegion:MTLRegionMake2D(0, 0, 64, 64) mipmapLevel:0 withBytes:gpx bytesPerRow:64 * 4];
        id<MTLTexture> out_t = make_tex2d(f16, 64, 64, MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead);
        id<MTLBuffer> cb_buf = [g_dev newBufferWithLength:12 * sizeof(float) options:MTLResourceStorageModeShared];
        res_add(cb_buf);
        MTL4ArgumentTableDescriptor *atd = [MTL4ArgumentTableDescriptor new];
        atd.maxTextureBindCount = 2; atd.maxSamplerStateBindCount = 1; atd.maxBufferBindCount = 1; atd.initializeBindings = YES;
        id<MTL4ArgumentTable> at = [g_dev newArgumentTableWithDescriptor:atd error:&le];
        res_commit();
        float hr_vals[4] = { 3.0f, 16.0f * 4095.0f + 3.0f, 16.0f * 2048.0f + 3.0f, 16.0f * 1.0f + 3.0f };
        float lum[4] = {0};
        for (int k = 0; k < 4; k++) {
            float *cf = cb_buf.contents;
            cf[0] = 0; cf[1] = 0; cf[2] = 1; cf[3] = 1;
            cf[4] = 0.5f / 64.0f; cf[5] = 0.5f / 64.0f; cf[6] = 63.5f / 64.0f; cf[7] = 63.5f / 64.0f;
            cf[8] = 0; cf[9] = 1.0f / 64.0f; cf[10] = 1.0f / 64.0f; cf[11] = hr_vals[k];
            id<MTL4CommandAllocator> al = [g_dev newCommandAllocator];
            id<MTL4CommandBuffer> cb = [g_dev newCommandBuffer];
            [cb beginCommandBufferWithAllocator:al];
            MTL4RenderPassDescriptor *rp = [MTL4RenderPassDescriptor new];
            rp.colorAttachments[0].texture = out_t;
            rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
            rp.colorAttachments[0].storeAction = MTLStoreActionStore;
            id<MTL4RenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:rp];
            [re setArgumentTable:at atStages:MTLRenderStageFragment];
            [at setTexture:s_hi.gpuResourceID atIndex:0];
            if (k > 0) [at setTexture:gtex.gpuResourceID atIndex:1];
            [at setSamplerState:g_blit_samp.gpuResourceID atIndex:0];
            [at setAddress:cb_buf.gpuAddress atIndex:0];
            [re setRenderPipelineState:k == 0 ? pso_edr : pso_n];
            [re drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [re endEncoding];
            [cb endCommandBuffer];
            id<MTL4CommandBuffer> arr[1] = {cb};
            [g_q4 commit:arr count:1];
            mtl_drain();
            __fp16 px[64 * 64 * 4];
            read_tex_raw(out_t, px, 8);
            lum[k] = (float)px[(32 * 64 + 32) * 4];
            CHECK(isfinite(lum[k]) && lum[k] > 0.0f, "crossfade output finite and positive");
        }
        printf("autohdr_crossfade: curve=%.4f w1=%.4f w0.5=%.4f w0=%.4f\n", lum[0], lum[1], lum[2], lum[3]);
        CHECK(fabsf(lum[2] - 0.5f * (lum[0] + lum[1])) < 0.02f, "w=0.5 blends mid-way between auto_hdr_p3 and neural_out");
        CHECK(fabsf(lum[3] - lum[0]) < 0.02f, "w~0 matches auto_hdr_p3 curve output cleanly");
        res_remove(s_hi); res_remove(gtex); res_remove(out_t); res_remove(cb_buf); res_commit();

        // Bounded ANE deadline-miss hold state machine on real nvn_autohdr.inc
        setenv("DM_AUTOHDR_ANE", "1", 1);
        atomic_store_explicit(&dm_thermal_level_line_.v, 0, memory_order_relaxed);
        id<MTLTexture> ah_src = make_tex2d(MTLPixelFormatBGRA8Unorm, 256, 144, MTLTextureUsageShaderRead);
        upload_rgba8(ah_src, 200, 200, 200, 255);
        NSUInteger r[4] = {0, 0, 256, 144};
        id<MTLTexture> g_init = nil; uint64_t seq0 = 0, seq1 = 0;
        // Warm up 2 steady frames so st->cut == 0 (first frame sets cut=1) and g_ah_cad_has_stat == 1.
        run_hold_probe(ah_src, r, &g_init, &seq0);
        run_hold_probe(ah_src, r, &g_init, &seq1);
        if (g_init != nil && g_ah_pso_ml_pack != nil) {
            // Simulate active ANE with both slots busy / no new ready map (deadline miss).
            os_unfair_lock_lock(&g_ah_lk);
            atomic_store_explicit(&g_ah_ane_state, 2, memory_order_release);
            atomic_store_explicit(&g_ah_ane_ready_slot, -1, memory_order_release);
            atomic_store_explicit(&g_ah_ane_ready_seq, 0, memory_order_release);
            atomic_store_explicit(&g_ah_ane_busy[0], 1, memory_order_release);
            atomic_store_explicit(&g_ah_ane_busy[1], 1, memory_order_release);
            uint64_t base_ts = now_ns();
            g_ah_last_valid_ns = base_ts;
            g_ah_last_valid_seq = seq1;
            g_ah_last_valid_w = 256; g_ah_last_valid_h = 144;
            memcpy(g_ah_last_valid_r, r, sizeof r);
            g_ah_have_valid = 1;
            g_ah_in_dark_skip = 0;
            g_ah_hold_miss_frames = 0;
            g_ah_hold_expired_latch = 0;
            g_ah_ane_cut_seq = 0;
            uint64_t exp0 = atomic_load(&g_ah_hold_expired);
            uint64_t hit0 = atomic_load(&g_ah_hold_hits);
            uint64_t cinv0 = atomic_load(&g_ah_hold_cut_inval);
            os_unfair_lock_unlock(&g_ah_lk);

            float prev_w = 1.0f;
            int mono_ok = 1;
            for (int f = 1; f <= 9; f++) {
                id<MTLTexture> gh = nil; uint64_t sq = 0;
                run_hold_probe(ah_src, r, &gh, &sq);
                float wf = autohdr_hold_get_weight();
                if (wf > prev_w + 1e-4f) mono_ok = 0;
                prev_w = wf;
                CHECK(gh != nil && g_ah_last_valid_ns == base_ts, "miss frame holds gain map without renewing g_ah_last_valid_ns");
            }
            CHECK(mono_ok && atomic_load(&g_ah_hold_hits) == hit0 + 9u, "9 miss frames decayed monotonically and hit hold counter");

            // Frame 10 exceeds AUTOHDR_HOLD_MAX_FRAMES (9) -> expires and returns nil (fs_edr)
            id<MTLTexture> g10 = nil; uint64_t sq10 = 0;
            run_hold_probe(ah_src, r, &g10, &sq10);
            CHECK(g10 == nil && g_ah_hold_expired_latch == 1 && atomic_load(&g_ah_hold_expired) == exp0 + 1u && autohdr_hold_get_weight() == 0.0f,
                  "10th consecutive miss expires hold latch and falls back to fs_edr");

            // Verify 150 ms wall-time expiry even with only 1 miss frame
            os_unfair_lock_lock(&g_ah_lk);
            g_ah_hold_expired_latch = 0;
            g_ah_hold_miss_frames = 0;
            g_ah_last_valid_ns = now_ns() - (AUTOHDR_HOLD_MAX_NS + 5000000ull);
            g_ah_have_valid = 1;
            os_unfair_lock_unlock(&g_ah_lk);
            id<MTLTexture> gage = nil; uint64_t sqage = 0;
            run_hold_probe(ah_src, r, &gage, &sqage);
            CHECK(gage == nil && g_ah_hold_expired_latch == 1, "age > 150 ms expires hold immediately");

            // Verify geometry change & thermal >= 1 invalidations increment g_ah_hold_cut_inval
            os_unfair_lock_lock(&g_ah_lk);
            g_ah_hold_expired_latch = 0;
            g_ah_hold_miss_frames = 2;
            g_ah_last_valid_ns = now_ns();
            g_ah_have_valid = 1;
            os_unfair_lock_unlock(&g_ah_lk);
            NSUInteger r2[4] = {0, 0, 200, 144};
            id<MTLTexture> ggeo = nil; uint64_t sqgeo = 0;
            run_hold_probe(ah_src, r2, &ggeo, &sqgeo);
            CHECK(atomic_load(&g_ah_hold_cut_inval) >= cinv0 + 1u && g_ah_hold_miss_frames == 0,
                  "geometry/crop change invalidates hold and increments g_ah_hold_cut_inval");

            os_unfair_lock_lock(&g_ah_lk);
            g_ah_hold_miss_frames = 2;
            g_ah_last_valid_ns = now_ns();
            g_ah_last_valid_w = 256; g_ah_last_valid_h = 144;
            memcpy(g_ah_last_valid_r, r, sizeof r);
            g_ah_have_valid = 1;
            uint64_t cinv1 = atomic_load(&g_ah_hold_cut_inval);
            os_unfair_lock_unlock(&g_ah_lk);
            atomic_store_explicit(&dm_thermal_level_line_.v, 1, memory_order_relaxed);
            id<MTLTexture> gth = nil; uint64_t sqth = 0;
            run_hold_probe(ah_src, r, &gth, &sqth);
            CHECK(atomic_load(&g_ah_hold_cut_inval) >= cinv1 + 1u && g_ah_hold_miss_frames == 0,
                  "thermal >= 1 invalidates hold immediately");

            // Restore clean state
            atomic_store_explicit(&dm_thermal_level_line_.v, 0, memory_order_relaxed);
            os_unfair_lock_lock(&g_ah_lk);
            atomic_store_explicit(&g_ah_ane_busy[0], 0, memory_order_release);
            atomic_store_explicit(&g_ah_ane_busy[1], 0, memory_order_release);
            atomic_store_explicit(&g_ah_ane_state, 0, memory_order_release);
            autohdr_hold_reset_locked();
            os_unfair_lock_unlock(&g_ah_lk);
        } else {
            CHECK(0, "initial Auto-HDR MPP encode succeeded for hold test");
        }
        res_remove(ah_src); res_commit();
    }

    // ---- PART B: Wave B2 3-Counter Trim Ledger & Proactive Frame-Boundary Trim ----
    {
        uint64_t r0 = 0, l0 = 0, b0 = 0;
        mtl_trim_ledger_get(&r0, &l0, &b0);

        uint64_t saved_done = g_done;
        id<MTLBuffer> tmpb = [g_dev newBufferWithLength:(1u << 20) options:MTLResourceStorageModePrivate];
        uint64_t bsz = (uint64_t)tmpb.allocatedSize;
        res_add(tmpb); res_commit();
        t_in_trim_scope = 1;
        defer_obj_at(tmpb, 0, g_fence + 100u);
        tmpb = nil;
        t_in_trim_scope = 0;
        uint64_t r1 = 0, l1 = 0, b1 = 0;
        mtl_trim_ledger_get(&r1, &l1, &b1);
        CHECK(r1 == r0 + bsz && l1 == l0, "retired rises immediately behind unfinished fence while released waits");

        g_done = g_fence + 100u;
        defer_drain();
        g_done = saved_done;
        uint64_t r2 = 0, l2 = 0, b2 = 0;
        mtl_trim_ledger_get(&r2, &l2, &b2);
        CHECK(l2 >= l0 + bsz, "released catches up after fence completes and defer_drain runs");

        // mtl_proactive_headroom_floor scales with g_native_scale_eff=1.5
        float old_sc = atomic_load(&g_native_scale_eff);
        atomic_store(&g_native_scale_eff, 1.0f);
        uint64_t f10 = mtl_proactive_headroom_floor();
        atomic_store(&g_native_scale_eff, 1.5f);
        uint64_t f15 = mtl_proactive_headroom_floor();
        atomic_store(&g_native_scale_eff, old_sc);
        CHECK(f10 == TU_FOOT_HEADROOM && f15 > f10, "mtl_proactive_headroom_floor scales upward at 1.5x");

        // Proactive trim respects budget, frame boundary, and restores t_in_trim_scope
        atomic_store(&g_cur_frame, 100u);
        g_proactive_last_frame = 0;
        g_proactive_last_ns = 0;
        uint64_t pn0 = atomic_load(&g_proactive_trim_n);
        uint64_t saved_cap = (uint64_t)g_up_pool_cap;
        g_up_pool_cap = (int64_t)(128u << 20);
        id<MTLBuffer> pb1 = [g_dev newBufferWithLength:UP_BLOCK_SIZE options:MTLResourceStorageModePrivate];
        res_add(pb1); res_commit();
        (void)up_pool_put(pb1);
        pb1 = nil;
        atomic_store(&g_proactive_trim_budget, 64ull << 20);
        uint64_t got = mtl_proactive_trim_step();
        CHECK(t_in_trim_scope == 0 && got <= (64ull << 20), "proactive trim honors budget and restores t_in_trim_scope");
        if (got > 0) CHECK(atomic_load(&g_proactive_trim_n) == pn0 + 1u, "proactive trim increments g_proactive_trim_n");
        // Same frame must skip
        atomic_store(&g_proactive_trim_budget, 64ull << 20);
        CHECK(mtl_proactive_trim_step() == 0, "proactive trim skips duplicate call on same frame");
        atomic_store(&g_proactive_trim_budget, 0);
        int np = 0; (void)up_pool_release(&np); res_commit();
        g_up_pool_cap = (int64_t)saved_cap;
    }

    // ---- PART C: Wave B3 Live Metal 4 Tile-SRAM Linear-Light Dimming ----
    {
        setenv("DM_AUTO_HDR", "0", 1);
        id<MTLTexture> src = make_tex2d(MTLPixelFormatBGRA8Unorm, 128, 128, MTLTextureUsageShaderRead);
        upload_rgba8(src, 186, 128, 64, 255);

        // 1. RGBA16Float linear (fs_heat_dim_linear): live 0.88x vs live 1.0x vs offscreen 1.0x
        id<MTLTexture> l1 = run_present_once(src, MTLPixelFormatRGBA16Float, 1, 1.0f, 1);
        id<MTLTexture> ld = run_present_once(src, MTLPixelFormatRGBA16Float, 1, 0.88f, 1);
        id<MTLTexture> off = run_present_once(src, MTLPixelFormatRGBA16Float, 0, 0.88f, 1);
        __fp16 b_l1[128 * 128 * 4], b_ld[128 * 128 * 4], b_off[128 * 128 * 4];
        read_tex_raw(l1, b_l1, 8);
        read_tex_raw(ld, b_ld, 8);
        read_tex_raw(off, b_off, 8);
        int ci = (64 * 128 + 64) * 4;
        float r1 = (float)b_l1[ci], rd = (float)b_ld[ci], ro = (float)b_off[ci];
        float g1 = (float)b_l1[ci + 1], gd = (float)b_ld[ci + 1];
        printf("heat_dim_linear RGBA16F: base=(%.4f,%.4f) dim=(%.4f,%.4f) off=(%.4f)\n", r1, g1, rd, gd, ro);
        CHECK(fabsf(rd - r1 * 0.88f) < 0.006f && fabsf(gd - g1 * 0.88f) < 0.006f,
              "fs_heat_dim_linear scales RGBA16Float by 0.88x in linear light");
        CHECK(fabsf(ro - r1) < 0.004f, "offscreen capture stays undimmed (1.0x) even when dim target is 0.88x");
        res_remove(l1); res_remove(ld); res_remove(off);

        // 2. BGR10A2Unorm (fs_heat_dim_srgb): sRGB -> linear * 0.88 -> sRGB
        id<MTLTexture> b10_1 = run_present_once(src, MTLPixelFormatBGR10A2Unorm, 1, 1.0f, 1);
        id<MTLTexture> b10_d = run_present_once(src, MTLPixelFormatBGR10A2Unorm, 1, 0.88f, 1);
        uint32_t u10_1[128 * 128], u10_d[128 * 128];
        read_tex_raw(b10_1, u10_1, 4);
        read_tex_raw(b10_d, u10_d, 4);
        uint32_t p1 = u10_1[64 * 128 + 64], pd = u10_d[64 * 128 + 64];
        double rb10 = (double)((p1 >> 20) & 0x3ffu) / 1023.0;
        double rd10 = (double)((pd >> 20) & 0x3ffu) / 1023.0;
        double exp10 = lin_to_srgb_d(srgb_to_lin_d(rb10) * 0.88);
        printf("heat_dim_srgb BGR10A2: base=%.4f dim=%.4f exp=%.4f\n", rb10, rd10, exp10);
        CHECK(fabs(rd10 - exp10) < 0.005, "fs_heat_dim_srgb BGR10A2Unorm matches 0.88x linear-light parity");
        res_remove(b10_1); res_remove(b10_d);

        // 3. BGRA8Unorm (fs_heat_dim_srgb): sRGB -> linear * 0.88 -> sRGB
        id<MTLTexture> b8_1 = run_present_once(src, MTLPixelFormatBGRA8Unorm, 1, 1.0f, 1);
        id<MTLTexture> b8_d = run_present_once(src, MTLPixelFormatBGRA8Unorm, 1, 0.88f, 1);
        uint8_t u8_1[128 * 128 * 4], u8_d[128 * 128 * 4];
        read_tex_raw(b8_1, u8_1, 4);
        read_tex_raw(b8_d, u8_d, 4);
        double rb8 = (double)u8_1[(64 * 128 + 64) * 4 + 2] / 255.0;
        double rd8 = (double)u8_d[(64 * 128 + 64) * 4 + 2] / 255.0;
        double exp8 = lin_to_srgb_d(srgb_to_lin_d(rb8) * 0.88);
        printf("heat_dim_srgb BGRA8: base=%.4f dim=%.4f exp=%.4f\n", rb8, rd8, exp8);
        CHECK(fabs(rd8 - exp8) < 0.010, "fs_heat_dim_srgb BGRA8Unorm matches 0.88x linear-light parity");
        res_remove(b8_1); res_remove(b8_d); res_remove(src); res_commit();

        // 4. Slew + clamp verification
        mtl_present_heat_dim_set_now_for_test(1.0f);
        mtl_present_heat_dim_target(0.88f);
        float s1 = present_heat_dim_step(1);
        CHECK(s1 < 1.0f && s1 > 0.88f, "present_heat_dim_step slews smoothly without jumping");
        CHECK(heat_dim_clamp(NAN) == 1.0f && heat_dim_clamp(0.2f) == 0.50f && heat_dim_clamp(1.5f) == 1.0f,
              "heat_dim_clamp handles NaN, low floor, and high ceiling");
        mtl_present_heat_dim_set_now_for_test(1.0f);
    }

    CHECK(!gpu_gone(), "Metal 4 GPU stayed healthy with zero errors across Wave B1/B2/B3");
    printf("wave_b_mtl4: %d checks, %d failed\n", checks, failed);
    return failed != 0;
}}
"""


def _extract_fn_block(text: str, marker: str) -> str:
    idx = text.index(marker)
    brace = text.index("{", idx)
    depth = 0
    for i in range(brace, len(text)):
        if text[i] == "{":
            depth += 1
        elif text[i] == "}":
            depth -= 1
            if depth == 0:
                return text[idx:i + 1]
    raise AssertionError(f"Unclosed function block for {marker}")


class TestWaveBAutoHdrTrimBattery(unittest.TestCase):
    def test_w67_b2_romfs_proactive_trim_asan(self) -> None:
        with tempfile.TemporaryDirectory(prefix="w67_b2_romfs_") as td:
            src = pathlib.Path(td) / "t_romfs.c"
            exe = pathlib.Path(td) / "t_romfs"
            src.write_text(WAVE_B2_ROMFS_C, encoding="utf-8")
            cmd = [
                "clang", "-O2", "-g", "-fsanitize=address,undefined",
                "-Wall", "-Wno-unused-function", "-DDM_ZSTD=1",
                f"-I{HOST_DIR}", f"-I{ZSTD_DIR}",
                str(src), str(ZSTD_DIR / "zstddeclib.c"),
                "-lpthread", "-lcompression", "-o", str(exe),
            ]
            cc = subprocess.run(cmd, capture_output=True, text=True, env=_dev_env(), cwd=REPO)
            self.assertEqual(cc.returncode, 0, f"RomFS compile failed:\n{cc.stderr}")
            rr = subprocess.run([str(exe)], capture_output=True, text=True, env=_dev_env(), cwd=REPO, timeout=60)
            self.assertEqual(rr.returncode, 0, f"RomFS run failed:\nSTDOUT:\n{rr.stdout}\nSTDERR:\n{rr.stderr}")
            self.assertIn("0 failed", rr.stdout)

    def test_w67_b2_svc_margin_and_b3_charging_asan(self) -> None:
        svc_src = (HOST_DIR / "hle_svc.c").read_text(encoding="utf-8")
        front_src = (IOS_SRC / "front_ios.m").read_text(encoding="utf-8")
        margin_code = (
            _extract_fn_block(svc_src, "static uint64_t guest_host_margin(uint64_t pool)")
            + "\n"
            + _extract_fn_block(svc_src, "static uint64_t guest_file_admission_margin(uint64_t pool)")
        )
        charging_code = _extract_fn_block(front_src, "int dm_heat_charging_now(void)")
        c_src = (
            WAVE_B2_SVC_CHARGING_C
            .replace("__SVC_MARGIN_CODE__", margin_code)
            .replace("__CHARGING_CODE__", charging_code)
        )
        with tempfile.TemporaryDirectory(prefix="w67_b2_svc_") as td:
            src = pathlib.Path(td) / "t_svc_chg.c"
            exe = pathlib.Path(td) / "t_svc_chg"
            src.write_text(c_src, encoding="utf-8")
            cc = subprocess.run(
                ["clang", "-O2", "-g", "-fsanitize=address,undefined", "-Wall", str(src), "-o", str(exe)],
                capture_output=True, text=True, env=_dev_env(), cwd=REPO,
            )
            self.assertEqual(cc.returncode, 0, f"SVC/charging compile failed:\n{cc.stderr}")
            rr = subprocess.run([str(exe)], capture_output=True, text=True, env=_dev_env(), cwd=REPO, timeout=30)
            self.assertEqual(rr.returncode, 0, f"SVC/charging run failed:\nSTDOUT:\n{rr.stdout}\nSTDERR:\n{rr.stderr}")
            self.assertIn("0 failed", rr.stdout)

    def test_w67_b3_source_and_hygiene_invariants(self) -> None:
        main_src = (HOST_DIR / "main.c").read_text(encoding="utf-8")
        front_src = (IOS_SRC / "front_ios.m").read_text(encoding="utf-8")
        vitals_src = (IOS_SRC / "DmVitals.m").read_text(encoding="utf-8")
        hle_nvn_src = (NVN_DIR / "hle_nvn.c").read_text(encoding="utf-8")
        ah_src = (NVN_DIR / "nvn_autohdr.inc").read_text(encoding="utf-8")
        mtl_src = (NVN_DIR / "nvn_mtl.m").read_text(encoding="utf-8")
        rep_src = (NVN_DIR / "nvn_present_repeat.inc").read_text(encoding="utf-8")
        fg_src = (NVN_DIR / "nvn_framegen.inc").read_text(encoding="utf-8")
        pm_src = (MSL_DIR / "present.metal").read_text(encoding="utf-8")

        # Wave B1 static invariants
        self.assertIn("AUTOHDR_HOLD_MAX_FRAMES = 9u", ah_src)
        self.assertIn("AUTOHDR_HOLD_MAX_NS = 150000000ull", ah_src)
        for name, txt in (("nvn_mtl.m", mtl_src), ("nvn_present_repeat.inc", rep_src), ("nvn_framegen.inc", fg_src)):
            self.assertIn("NX_AUTOHDR_OFFSCREEN_GUARD", txt, name)
        # No unsuffixed float literals or pow() in present.metal (matches test_w48_neural_autohdr.py)
        pm_code = re.sub(r"/\*.*?\*/", "", pm_src, flags=re.S)
        pm_code = re.sub(r"//.*", "", pm_code)
        self.assertEqual(re.findall(r"\b\d+(?:\.\d+[eE][+-]?\d+|\.\d+|[eE][+-]?\d+)(?![fFhH\w])", pm_code), [])
        self.assertEqual(re.findall(r"\bpow\s*\(", pm_code), [])

        # Wave B2: mtl_gov_request_trim does not reference g_native_scale
        gov_fn = _extract_fn_block(mtl_src, "void mtl_gov_request_trim(int tier)")
        self.assertNotIn("g_native_scale", gov_fn)

        # Wave B3: main.c preload wait + native HDR capability
        self.assertIn("void dm_host_preload_wait(void)", main_src)
        self.assertIn("g_pre.joined", main_src)
        self.assertIn("int dm_host_native_hdr_capable(void)", main_src)
        self.assertIn('dm_game_imports("_ZN2nn2vi21QueryDisplayHdrStatus")', main_src)

        # Wave B3: front_ios.m launch SDR demotion + unconditional battery monitoring + zero UIScreen.brightness in dim
        init_fn = _extract_fn_block(front_src, "- (instancetype)initWithFrame:(CGRect)f")
        self.assertIn("dm_host_preload_wait();", init_fn)
        self.assertIn("dm_host_native_hdr_capable();", init_fn)
        self.assertIn("l.wantsExtendedDynamicRangeContent = NO;", init_fn)
        self.assertIn("l.pixelFormat = MTLPixelFormatBGR10A2Unorm;", init_fn)
        self.assertIn("l.pixelFormat = MTLPixelFormatRGBA16Float;", init_fn)

        pw_fn = _extract_fn_block(front_src, "static void front_ios_power_watch(void) {")
        self.assertNotIn("if (dm_power_detail_on())", pw_fn)
        self.assertIn("UIDevice.currentDevice.batteryMonitoringEnabled = YES;", pw_fn)
        self.assertIn("front_ios_heat_dim_sync();", pw_fn)
        self.assertIn("dm_heat_poke();", pw_fn)

        dim_sync = _extract_fn_block(front_src, "static void front_ios_heat_dim_sync(void) {")
        dim_fn = _extract_fn_block(front_src, "void front_heat_dim(int level)")
        self.assertNotIn("brightness", dim_sync.lower())
        self.assertNotIn("brightness", dim_fn.lower())

        vit_bat = _extract_fn_block(vitals_src, "static void vit_battery_watch(int on)")
        self.assertNotIn("batteryMonitoringEnabled = NO", vit_bat)

        self.assertIn(".charging = dm_heat_charging_now()", hle_nvn_src)

        # Pure LF check across all touched files + AGENTS.md + this test
        touched = [
            REPO / "AGENTS.md",
            HOST_DIR / "main.c",
            HOST_DIR / "hle_svc.c",
            HOST_DIR / "romfs_image.h",
            HOST_DIR / "hle_fs.c",
            NVN_DIR / "hle_nvn.c",
            NVN_DIR / "nvn_mtl.h",
            NVN_DIR / "nvn_mtl.m",
            NVN_DIR / "nvn_autohdr.inc",
            NVN_DIR / "nvn_present_repeat.inc",
            NVN_DIR / "nvn_framegen.inc",
            MSL_DIR / "present.metal",
            IOS_SRC / "front_ios.m",
            IOS_SRC / "DmVitals.m",
            pathlib.Path(__file__),
        ]
        for p in touched:
            self.assertNotIn(b"\r", p.read_bytes(), f"CR found in {p}")

    @unittest.skipUnless(sys.platform == "darwin", "Metal 4 GPU tests require macOS Apple Silicon")
    def test_w67_b1_b2_b3_metal4_gpu_validation(self) -> None:
        game = "0400486024DEC000"
        game_h_dir = HOST_DIR / "gen" / game
        msl_h_dir = HOST_DIR / "gen" / "msl-macosx"
        self.assertTrue((msl_h_dir / "host_msl_gen.h").exists(), "host_msl_gen.h must be built first")
        self.assertTrue((game_h_dir / "game_profile.h").exists(), "game_profile.h must be built first")

        with tempfile.TemporaryDirectory(prefix="w67_mtl4_") as td:
            src = pathlib.Path(td) / "t_wave_b_mtl4.m"
            zobj = pathlib.Path(td) / "zstddeclib.o"
            exe = pathlib.Path(td) / "t_wave_b_mtl4"
            src.write_text(WAVE_B_MTL4_M, encoding="utf-8")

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
                f"-I{ZSTD_DIR}", f"-I{NVN_DIR / 'include'}", f"-I{NVN_DIR}",
                f"-I{TESTS_DIR}", f"-I{game_h_dir}", f"-I{msl_h_dir}",
                "-o", str(exe), str(src), *_mtl_test_sources(), str(zobj),
                "-framework", "Metal", "-framework", "MetalFX", "-framework", "Foundation",
                "-framework", "IOKit", "-framework", "QuartzCore", "-framework", "ImageIO",
                "-framework", "CoreGraphics", "-framework", "UniformTypeIdentifiers",
                "-framework", "CoreML", "-framework", "CoreVideo", "-framework", "IOSurface",
            ]
            cc = subprocess.run(cmd, capture_output=True, text=True, env=_dev_env(), cwd=REPO)
            self.assertEqual(cc.returncode, 0, f"Wave B Metal 4 compile failed:\n{cc.stderr}")

            env = _dev_env({"MTL_DEBUG_LAYER": "1", "DM_NVN_ENC_THREAD": "0"})
            rr = subprocess.run([str(exe)], capture_output=True, text=True, env=env, cwd=REPO, timeout=120)
            self.assertEqual(
                rr.returncode, 0,
                f"Wave B Metal 4 test failed:\nSTDOUT:\n{rr.stdout}\nSTDERR:\n{rr.stderr}",
            )
            self.assertIn("0 failed", rr.stdout)
            self.assertNotIn("validation failed", rr.stderr.lower())


if __name__ == "__main__":
    unittest.main()
