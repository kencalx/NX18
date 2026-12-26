"""Wave 47 Track 1 (W47-1): Ounce+ Metal 4 Fast-Path Diet.

Cross-platform static & invariant verification (runs everywhere including Windows PC):
  - Pure LF line endings (CR == 0) in nvn_mtl.m and this test file.
  - Zero new DM_* environment switches introduced in W47-1 code paths.
  - MLOG("memory trim (%s): ...") format string preserved verbatim in mtl_trim_at.
  - NvShader has_support + ab_psx, sh_lists_make hsup tracking, bl_live_ent float sc,
    and encode_args_ Ounce+ fast-path gating contracts.
  - Persistent 8-slot 32 MiB LRU scratch-texture pool (ns_copy_tex / ns_copy_trim /
    mtl_ns_copy_stats) wired into bcrt_trim_idle, mtl_trim_at, copy_t2b, and copy_b2t.
  - up_mfx_encode and dlss_eval Ounce+ 1.5x native-resolution scaling contracts.

Darwin-native compiled ObjC / Metal 4 harness (runs live on Apple Silicon under -O2 & MTL_DEBUG_LAYER=1):
  1. encode_args_ under g_native_scale = 1.5f:
     - !has_support fragment shader hits args_xpass across passes and args_partial on tex change.
     - has_support fragment shader reuses across same-scale 1.5x passes, re-encodes on 1.5x -> 1.0x.
     - bl_live_tex hit populates e->sc in O(1) and writes exact support_buf render_scale[]
       (including negative -1.5f sub-pixel match).
     - Before/after CPU ns/draw microbenchmark.
  2. ns_copy_tex LRU pool under g_native_scale = 1.5f:
     - 8 consecutive copy_b2t + copy_t2b round-trips on a 64x64 -> 96x96 scaled RGBA8 texture
       verify pixel accuracy, made == 1, reused >= 14, and mtl_trim(1) drops bytes == 0.
     - Cached vs uncached copy_b2t microbenchmark.
  3. up_mfx_encode under g_native_scale = 1.5f:
     - 1x 64x64 -> 128x128 push constants on 1.5x 96x96 -> 192x192 textures fill full 192x192
       output (bottom-right pixel (180, 180) matches input color, not 0).
     - Mixed-scale 1.5x input (96x96) -> 1x output (96x96) falls back cleanly to copy_t2t_draw.
  4. dlss_eval under g_native_scale = 1.5f:
     - 1x 128x72 -> 256x144 on 1.5x 192x108 -> 384x216 textures fill full 384x216 output
       (bottom-right pixel (360, 200) written) with MTL_DEBUG_LAYER=1 clean.
"""

from pathlib import Path
import os
import re
import subprocess
import sys
import tempfile
import unittest

REPO_ROOT = Path(__file__).resolve().parents[3]
NVN_DIR = REPO_ROOT / "dm" / "gfx" / "nvn"
TEX_DIR = REPO_ROOT / "dm" / "gfx" / "tex"
GFX_TESTS_DIR = REPO_ROOT / "dm" / "gfx" / "tests"
HOST_DIR = REPO_ROOT / "dm" / "host"
ZSTD_DIR = REPO_ROOT / "dm" / "third_party" / "zstd"
NVN_MTL_M = NVN_DIR / "nvn_mtl.m"
THIS_TEST = Path(__file__).resolve()


DARWIN_HARNESS_M = r"""
#include "../nvn/nvn_mtl.m"
#include "t_mtl4.h"

uint64_t g_t0_ns;
int dm_guest_as_contains(uintptr_t address) { (void)address; return 0; }
void *front_metal_layer(void) { return NULL; }
module_t *module_of(const void *p) { (void)p; return NULL; }
module_t *g_mod; int g_nmod;
void svc_thread_dump(void) {}
uint64_t now_ns(void) { return bp_now(); }

static int g_checks = 0, g_failed = 0;
#define CHECK(label, cond) do { \
    g_checks++; \
    if (!(cond)) { \
        g_failed++; \
        fprintf(stderr, "FAIL: %s (line %d)\n", (label), __LINE__); \
    } \
} while (0)

static double ticks_to_ns(uint64_t ticks) {
    static mach_timebase_info_data_t tb;
    if (!tb.denom) mach_timebase_info(&tb);
    return (double)ticks * (double)tb.numer / (double)tb.denom;
}

static void reg_serial_tex(tex_t *t, uint64_t serial, id<MTLTexture> mt, uint32_t target, uint32_t fmt, uint32_t w, uint32_t h, uint32_t d, uint32_t levels) {
    memset(t, 0, sizeof *t);
    t->magic = MAGIC('T', 'E', 'X', 0);
    t->serial = serial;
    t->d.target = target;
    t->d.format = fmt;
    t->d.width = w;
    t->d.height = h;
    t->d.depth = d;
    t->d.levels = levels;
    t->d.samples = 1;
    t->d.flags = NVN_TEXTURE_FLAGS_COMPRESSIBLE;
    nvn_tex_layout(&t->d, &t->L);
    smu_lock();
    hm_put_id(&g_by_serial, &serial, mt);
    nvn_hm_put(&g_tex_live, &serial, t);
    pthread_mutex_unlock(&g_smu);
}

static void unreg_serial_tex(uint64_t serial) {
    mtl_vc_drop(serial);
    smu_lock();
    hm_del_id(&g_by_serial, &serial);
    nvn_hm_del(&g_tex_live, &serial);
    pthread_mutex_unlock(&g_smu);
}

static uint8_t *alloc_file_mem(size_t n) {
    const char *td = getenv("TMPDIR");
    char path[512];
    snprintf(path, sizeof path, "%s/t_w47_pool.XXXXXX", td && *td ? td : "/tmp");
    int fd = mkstemp(path);
    if (fd < 0) abort();
    unlink(path);
    if (ftruncate(fd, (off_t)n) != 0) abort();
    uint8_t *m = mmap(NULL, n, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    if (m == MAP_FAILED) abort();
    close(fd);
    return m;
}

static const uint8_t *arena_cpu_for_gpu(uint64_t gpu) {
    if (g_cur_arena && gpu >= g_cur_arena->gpu && gpu < g_cur_arena->gpu + g_cur_arena->len) {
        return g_cur_arena->cpu + (size_t)(gpu - g_cur_arena->gpu);
    }
    for (NvArena *a in g_sub_arenas) {
        if (gpu >= a->gpu && gpu < a->gpu + a->len) {
            return a->cpu + (size_t)(gpu - a->gpu);
        }
    }
    return NULL;
}

static void fill_tex(id<MTLTexture> t, MTLClearColor c, int depth) {
    T4 *cb = t4_begin();
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    if (depth) {
        rp.depthAttachment.texture = t;
        rp.depthAttachment.loadAction = MTLLoadActionClear;
        rp.depthAttachment.storeAction = MTLStoreActionStore;
        rp.depthAttachment.clearDepth = 0.0;
    } else {
        rp.colorAttachments[0].texture = t;
        rp.colorAttachments[0].loadAction = MTLLoadActionClear;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        rp.colorAttachments[0].clearColor = c;
    }
    t4_end(cb, t4_pass(cb, rp));
    t4_wait(cb);
}

static void read_pixel_f16(id<MTLTexture> t, NSUInteger x, NSUInteger y, float out[4]) {
    id<MTLBuffer> b = [g_dev newBufferWithLength:16 options:MTLResourceStorageModeShared];
    T4 *cb = t4_begin();
    id<MTL4ComputeCommandEncoder> e = t4_copy(cb);
    t4_use(cb, t);
    t4_use(cb, b);
    [e copyFromTexture:t sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(x, y, 0)
            sourceSize:MTLSizeMake(1, 1, 1) toBuffer:b destinationOffset:0
      destinationBytesPerRow:8 destinationBytesPerImage:8];
    t4_end(cb, e);
    t4_wait(cb);
    const __fp16 *p = (const __fp16 *)b.contents;
    for (int i = 0; i < 4; i++) out[i] = (float)p[i];
}

/* =========================================================================
 * TEST A: encode_args_ Ounce+ Fast-Path Diet + Microbenchmark
 * ========================================================================= */
static void test_encode_args_ounce_diet(void) {
    g_native_scale = 1.5f;
    g_native_scale_init = 1;

    mtl_sub_begin();
    state_reset();

    MTLTextureDescriptor *td96 = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:96 height:96 mipmapped:NO];
    td96.storageMode = MTLStorageModePrivate;
    td96.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    id<MTLTexture> mt96 = [g_dev newTextureWithDescriptor:td96];

    MTLTextureDescriptor *td64 = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:64 height:64 mipmapped:NO];
    td64.storageMode = MTLStorageModePrivate;
    td64.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    id<MTLTexture> mt64 = [g_dev newTextureWithDescriptor:td64];

    MTLTextureDescriptor *rtd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:32 height:32 mipmapped:NO];
    rtd.storageMode = MTLStorageModePrivate;
    rtd.usage = MTLTextureUsageRenderTarget;
    id<MTLTexture> rt = [g_dev newTextureWithDescriptor:rtd];

    res_add(mt96); res_add(mt64); res_add(rt);
    res_commit();

    tex_t tx_sc, tx_1x;
    reg_serial_tex(&tx_sc, 47001, mt96, NVN_TEXTURE_TARGET_2D, NVN_FORMAT_RGBA8, 64, 64, 1, 1);
    reg_serial_tex(&tx_1x, 47002, mt64, NVN_TEXTURE_TARGET_2D, NVN_FORMAT_RGBA8, 64, 64, 1, 1);

    rmu_lock();
    if (g_ntreg < 16) {
        g_treg = realloc(g_treg, 16 * sizeof *g_treg);
        memset(g_treg + g_ntreg, 0, (size_t)(16 - g_ntreg) * sizeof *g_treg);
        g_ntreg = 16;
    }
    uint64_t ep_t = treg_ep();
    g_treg[1].ok = 1; g_treg[1].t = tx_sc;
    g_treg[1].view = (void *)CFBridgingRetain(mt96);
    g_treg[1].view_rid = mt96.gpuResourceID._impl;
    g_treg[1].view_tt = (uint8_t)MTLTextureType2D;
    g_treg[1].view_pf = (uint16_t)MTLPixelFormatRGBA8Unorm;
    g_treg[1].view_ser = ep_t; g_treg[1].view_pkg = 0;

    g_treg[2].ok = 1; g_treg[2].t = tx_1x;
    g_treg[2].view = (void *)CFBridgingRetain(mt64);
    g_treg[2].view_rid = mt64.gpuResourceID._impl;
    g_treg[2].view_tt = (uint8_t)MTLTextureType2D;
    g_treg[2].view_pf = (uint16_t)MTLPixelFormatRGBA8Unorm;
    g_treg[2].view_ser = ep_t; g_treg[2].view_pkg = 0;
    os_unfair_lock_unlock(&g_rmu);

    MTL4RenderPassDescriptor *rpd = [MTL4RenderPassDescriptor new];
    rpd.colorAttachments[0].texture = rt;
    rpd.colorAttachments[0].loadAction = MTLLoadActionClear;
    rpd.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTL4RenderCommandEncoder> re = [g_cb renderCommandEncoderWithDescriptor:rpd];
    g_enc = re;
    g_pass.serial = 100;
    g_pass.sx = 1.5; g_pass.sy = 1.5;
    g_pass.samples = 1;
    g_fb_n = 0;

    /* 1) Fragment shader WITHOUT NVN_RB_SUPPORT */
    NvShader *fs_nosup = [NvShader new];
    fs_nosup->stage = 1;
    fs_nosup->arg_len = 64;
    fs_nosup->rf.nb = 2;
    fs_nosup->rf.abi = 0;
    fs_nosup->rf.b[0] = (nvn_rbind){.kind = NVN_RB_TEX, .reg = 0, .aid = 0, .dtt = (uint8_t)MTLTextureType2D, .dpf = NVN_DPF_FLOAT};
    fs_nosup->rf.b[1] = (nvn_rbind){.kind = NVN_RB_TEX, .reg = 1, .aid = 1, .dtt = (uint8_t)MTLTextureType2D, .dpf = NVN_DPF_FLOAT};

    S.tex[1][0] = 1;
    S.tex[1][1] = 2;
    args_dirty_soft_w(AW_PASS);

    uint64_t enc0 = g_stat_args_enc, xp0 = g_stat_args_xpass, pt0 = g_stat_args_partial;
    encode_args_(re, fs_nosup, 1, 0);
    CHECK("A1 !has_support shader classified with has_support==0", fs_nosup->has_support == 0);
    CHECK("A2 cold encode of !has_support populates bl_live_ent.sc (1.5f, 1.0f)",
          g_stat_args_enc == enc0 + 1 &&
          fabsf(g_bl_live.t[1][0].sc - 1.5f) < 1e-4f &&
          fabsf(g_bl_live.t[1][1].sc - 1.0f) < 1e-4f);

    /* Cross-pass reuse under 1.5x (same scale) */
    g_pass.serial = 101;
    g_pass.sx = 1.5; g_pass.sy = 1.5;
    args_dirty_soft_w(AW_PASS);
    encode_args_(re, fs_nosup, 1, 0);
    CHECK("A3 !has_support hits args_xpass across 1.5x passes",
          g_stat_args_xpass == xp0 + 1 && g_stat_args_enc == enc0 + 1);

    /* Cross-pass reuse even when pass scale flips 1.5x -> 1.0x */
    g_pass.serial = 102;
    g_pass.sx = 1.0; g_pass.sy = 1.0;
    args_dirty_soft_w(AW_PASS);
    encode_args_(re, fs_nosup, 1, 0);
    CHECK("A4 !has_support hits args_xpass even across 1.5x->1.0x pass scale",
          g_stat_args_xpass == xp0 + 2 && g_stat_args_enc == enc0 + 1);

    /* Partial patch on texture slot 0 change under 1.5x */
    S.tex[1][0] = 2;
    args_dirty_pk(1, AW_TEX, PK_TEX, 1ull << 0, 0);
    encode_args_(re, fs_nosup, 1, 0);
    CHECK("A5 !has_support hits args_partial on PK_TEX under 1.5x",
          g_stat_args_partial == pt0 + 1 && g_stat_args_enc == enc0 + 1);

    /* Restore slot 0 = 1 (1.5x) and warm bl_live.t[1][0..1] */
    S.tex[1][0] = 1;
    S.tex[1][1] = 2;
    args_dirty_pk(1, AW_TEX, PK_TEX, 1ull << 0, 0);
    g_pass.serial = 200;
    g_pass.sx = 1.5; g_pass.sy = 1.5;
    args_dirty_soft_w(AW_PASS);

    /* 2) Fragment shader WITH NVN_RB_SUPPORT */
    NvShader *fs_sup = [NvShader new];
    fs_sup->stage = 1;
    fs_sup->arg_len = 64;
    fs_sup->rf.nb = 3;
    fs_sup->rf.abi = 0;
    fs_sup->rf.b[0] = (nvn_rbind){.kind = NVN_RB_TEX, .reg = 0, .aid = 0, .dtt = (uint8_t)MTLTextureType2D, .dpf = NVN_DPF_FLOAT};
    fs_sup->rf.b[1] = (nvn_rbind){.kind = NVN_RB_TEX, .reg = 1, .aid = 1, .dtt = (uint8_t)MTLTextureType2D, .dpf = NVN_DPF_FLOAT};
    fs_sup->rf.b[2] = (nvn_rbind){.kind = NVN_RB_SUPPORT, .reg = 0, .aid = 2};

    /* Prime bl_live.t[1][0] = 1 (1.5f) and [1][1] = 2 (1.0f) via fs_nosup fresh encode */
    fs_nosup->ab_buf = nil;
    encode_args_(re, fs_nosup, 1, 0);

    uint64_t bl_h0 = g_bl_live.hits, bl_m0 = g_bl_live.misses;
    uint64_t enc_s0 = g_stat_args_enc, xp_s0 = g_stat_args_xpass;
    encode_args_(re, fs_sup, 1, 0);
    CHECK("A6 has_support shader classified with has_support==1 and ab_psx==1.5f",
          fs_sup->has_support == 1 && fabsf(fs_sup->ab_psx - 1.5f) < 1e-4f);
    CHECK("A7 has_support encode hits bl_live_tex in O(1) (2 hits, 0 misses)",
          g_bl_live.hits == bl_h0 + 2 && g_bl_live.misses == bl_m0 && g_stat_args_enc == enc_s0 + 1);

    uint64_t sup_gpu1 = ((const uint64_t *)(const void *)fs_sup->ab_cpu)[2];
    const uint8_t *sup_cpu1 = arena_cpu_for_gpu(sup_gpu1);
    CHECK("A8 support_buf pointer resolved in arena", sup_cpu1 != NULL);
    if (sup_cpu1) {
        float rs0 = *(const float *)(sup_cpu1 + 192 + 0);
        float rs1 = *(const float *)(sup_cpu1 + 192 + 16);
        float rs2 = *(const float *)(sup_cpu1 + 192 + 32);
        CHECK("A9 support_buf render_scale[] exact {1.5f, -1.5f, 1.0f}",
              fabsf(rs0 - 1.5f) < 1e-4f && fabsf(rs1 - (-1.5f)) < 1e-4f && fabsf(rs2 - 1.0f) < 1e-4f);
    }

    /* Same-scale 1.5x cross-pass reuse for has_support shader */
    g_pass.serial = 201;
    g_pass.sx = 1.5; g_pass.sy = 1.5;
    args_dirty_soft_w(AW_PASS);
    encode_args_(re, fs_sup, 1, 0);
    CHECK("A10 has_support reuses across same-scale 1.5x passes",
          g_stat_args_xpass == xp_s0 + 1 && g_stat_args_enc == enc_s0 + 1);

    /* Pass scale change 1.5x -> 1.0x MUST force re-encode of has_support shader */
    g_pass.serial = 202;
    g_pass.sx = 1.0; g_pass.sy = 1.0;
    args_dirty_soft_w(AW_PASS);
    encode_args_(re, fs_sup, 1, 0);
    CHECK("A11 has_support re-encodes when pass scale switches 1.5x -> 1.0x",
          g_stat_args_enc == enc_s0 + 2 && fabsf(fs_sup->ab_psx - 1.0f) < 1e-4f);

    uint64_t sup_gpu2 = ((const uint64_t *)(const void *)fs_sup->ab_cpu)[2];
    const uint8_t *sup_cpu2 = arena_cpu_for_gpu(sup_gpu2);
    CHECK("A12 re-encoded support_buf pointer resolved in arena", sup_cpu2 != NULL);
    if (sup_cpu2) {
        float rs0 = *(const float *)(sup_cpu2 + 192 + 0);
        float rs1 = *(const float *)(sup_cpu2 + 192 + 16);
        float rs2 = *(const float *)(sup_cpu2 + 192 + 32);
        CHECK("A13 after 1.5x->1.0x switch render_scale[] is {1.0f, +1.5f, 1.0f}",
              fabsf(rs0 - 1.0f) < 1e-4f && fabsf(rs1 - 1.5f) < 1e-4f && fabsf(rs2 - 1.0f) < 1e-4f);
    }

    /* Microbenchmark: cross-pass !has_support encode_args_ (before: forced full encode vs after: cross-pass reuse) */
    const int N_BENCH = 20000;
    g_pass.sx = 1.5; g_pass.sy = 1.5;
    uint64_t t0 = mach_absolute_time();
    for (int i = 0; i < N_BENCH; i++) {
        g_pass.serial = (uint64_t)(1000 + i);
        args_dirty_soft_w(AW_PASS);
        fs_nosup->ab_buf = nil; /* emulates old cross=0 full encode every pass under g_native_scale > 1 */
        encode_args_(re, fs_nosup, 1, 0);
    }
    uint64_t t1 = mach_absolute_time();
    encode_args_(re, fs_nosup, 1, 0);
    uint64_t t2 = mach_absolute_time();
    for (int i = 0; i < N_BENCH; i++) {
        g_pass.serial = (uint64_t)(30000 + i);
        args_dirty_soft_w(AW_PASS);
        encode_args_(re, fs_nosup, 1, 0);
    }
    uint64_t t3 = mach_absolute_time();
    double ns_before = ticks_to_ns(t1 - t0) / (double)N_BENCH;
    double ns_after = ticks_to_ns(t3 - t2) / (double)N_BENCH;
    printf("BENCH encode_args_ (1.5x cross-pass !has_support): before=%.1f ns/draw after=%.1f ns/draw speedup=%.2fx\n",
           ns_before, ns_after, ns_before / (ns_after > 0.001 ? ns_after : 0.001));

    g_enc = nil;
    [re endEncoding];

    rmu_lock();
    CFRelease(g_treg[1].view); g_treg[1] = (treg_t){0};
    CFRelease(g_treg[2].view); g_treg[2] = (treg_t){0};
    os_unfair_lock_unlock(&g_rmu);
    unreg_serial_tex(47001);
    unreg_serial_tex(47002);
    mtl_wait(mtl_sub_commit(), 5000000000ull);
}

/* =========================================================================
 * TEST B: ns_copy_tex Persistent LRU Scratch Pool + Microbenchmark
 * ========================================================================= */
static void test_ns_copy_pool(void) {
    g_native_scale = 1.5f;
    g_native_scale_init = 1;

    mtl_trim(1);
    uint64_t made0 = 0, reused0 = 0, retired0 = 0, bytes0 = 0;
    mtl_ns_copy_stats(&made0, &reused0, &retired0, &bytes0);
    CHECK("B0 pool starts empty after trim", bytes0 == 0);

    /* Allocate file-backed guest pool for copy_b2t source and copy_t2b destination */
    const size_t pool_sz = 256u << 10;
    uint8_t *pool_mem = alloc_file_mem(pool_sz);
    mtl_pool_add(pool_mem, pool_sz);
    mtl_pool_addressed(pool_mem, pool_sz);

    const NSUInteger gw = 64, gh = 64, sw = 96, sh = 96;
    const size_t img_bytes = gw * gh * 4;
    uint8_t *src_buf = pool_mem;
    uint8_t *dst_buf = pool_mem + (64u << 10);

    MTLTextureDescriptor *td96 = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:sw height:sh mipmapped:NO];
    td96.storageMode = MTLStorageModePrivate;
    td96.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    id<MTLTexture> mt96 = [g_dev newTextureWithDescriptor:td96];
    res_add(mt96);
    res_commit();

    tex_t tx;
    reg_serial_tex(&tx, 47101, mt96, NVN_TEXTURE_TARGET_2D, NVN_FORMAT_RGBA8, (uint32_t)gw, (uint32_t)gh, 1, 1);

    int all_px_ok = 1;
    for (int round = 0; round < 8; round++) {
        uint8_t r = (uint8_t)(20 + round * 28);
        uint8_t g = (uint8_t)(240 - round * 25);
        uint8_t b = (uint8_t)(40 + round * 20);
        uint8_t a = 255;
        for (size_t i = 0; i < gw * gh; i++) {
            src_buf[i * 4 + 0] = r;
            src_buf[i * 4 + 1] = g;
            src_buf[i * 4 + 2] = b;
            src_buf[i * 4 + 3] = a;
        }
        memset(dst_buf, 0, img_bytes);

        p_copy_b2t cb2t = {0};
        cb2t.tex = &tx;
        cb2t.src = (uint64_t)(uintptr_t)src_buf;
        cb2t.r = (NVNcopyRegion){0, 0, 0, (int)gw, (int)gh, 1};

        p_copy_b2t ct2b = {0};
        ct2b.tex = &tx;
        ct2b.src = (uint64_t)(uintptr_t)dst_buf;
        ct2b.r = (NVNcopyRegion){0, 0, 0, (int)gw, (int)gh, 1};

        mtl_sub_begin();
        copy_b2t(&cb2t, sizeof cb2t);
        copy_t2b(&ct2b, sizeof ct2b);
        int w_ok = mtl_wait(mtl_sub_commit(), 5000000000ull) && !mtl_last_commit_error();
        if (!w_ok) { all_px_ok = 0; break; }

        /* Verify center pixel accuracy */
        const uint8_t *px = dst_buf + ((gh / 2) * gw + (gw / 2)) * 4;
        if (abs((int)px[0] - (int)r) > 2 || abs((int)px[1] - (int)g) > 2 ||
            abs((int)px[2] - (int)b) > 2 || abs((int)px[3] - (int)a) > 2) {
            fprintf(stderr, "B1 round %d mismatch: got (%u,%u,%u,%u) want (%u,%u,%u,%u)\n",
                    round, px[0], px[1], px[2], px[3], r, g, b, a);
            all_px_ok = 0;
        }
    }
    CHECK("B1 8x copy_b2t + copy_t2b scaled round-trips pixel-accurate", all_px_ok);

    uint64_t made1 = 0, reused1 = 0, retired1 = 0, bytes1 = 0;
    mtl_ns_copy_stats(&made1, &reused1, &retired1, &bytes1);
    CHECK("B2 ns_copy_tex made==1, reused>=14, bytes>0 across 8 round-trips",
          (made1 - made0) == 1 && (reused1 - reused0) >= 14 && bytes1 > 0);

    /* Microbenchmark: cached (ns_copy_tex) vs uncached (per-copy newTexture + res_add + res_commit + defer_obj_release) copy_b2t */
    const int N_COPY = 100;
    p_copy_b2t cb2t = {0};
    cb2t.tex = &tx;
    cb2t.src = (uint64_t)(uintptr_t)src_buf;
    cb2t.r = (NVNcopyRegion){0, 0, 0, (int)gw, (int)gh, 1};

    /* Warm up copy_b2t pipeline and residency set */
    mtl_sub_begin();
    copy_b2t(&cb2t, sizeof cb2t);
    mtl_wait(mtl_sub_commit(), 5000000000ull);

    /* Cached: ns_copy_tex reuses resident scratch texture (0 texture allocs, 0 residency commits) */
    uint64_t c_ticks = 0;
    for (int i = 0; i < N_COPY; i++) {
        mtl_sub_begin();
        uint64_t t0 = mach_absolute_time();
        copy_b2t(&cb2t, sizeof cb2t);
        res_commit();
        uint64_t t1 = mach_absolute_time();
        c_ticks += (t1 - t0);
        mtl_wait(mtl_sub_commit(), 5000000000ull);
    }

    /* Uncached: emulates pre-W47-1 per-copy Private texture alloc + res_add + res_commit + defer_obj_release */
    uint64_t u_ticks = 0;
    for (int i = 0; i < N_COPY; i++) {
        mtl_sub_begin();
        uint64_t t0 = mach_absolute_time();
        MTLTextureDescriptor *utd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:gw height:gh mipmapped:NO];
        utd.storageMode = MTLStorageModePrivate;
        utd.usage = MTLTextureUsageShaderRead;
        id<MTLTexture> ut = [g_dev newTextureWithDescriptor:utd];
        res_add(ut);
        id<MTL4ComputeCommandEncoder> b = blit();
        void *mb; uint64_t mo;
        mtl_addr(cb2t.src, img_bytes, &mb, &mo);
        enc_b_copy_buffer_texture(b, (__bridge id<MTLBuffer>)mb, mo, gw * 4, 0, MTLSizeMake(gw, gh, 1), ut, 0, 0, MTLOriginMake(0, 0, 0));
        NVNcopyRegion sr = {0, 0, 0, (int)gw, (int)gh, 1}, dr = {0, 0, 0, (int)sw, (int)sh, 1};
        copy_t2t_draw(ut, mt96, 0, 0, 0, 0, &sr, &dr, 1, 0);
        defer_obj_release(ut);
        res_commit();
        uint64_t t1 = mach_absolute_time();
        u_ticks += (t1 - t0);
        mtl_wait(mtl_sub_commit(), 5000000000ull);
    }

    double us_cached = ticks_to_ns(c_ticks) / (1000.0 * (double)N_COPY);
    double us_uncached = ticks_to_ns(u_ticks) / (1000.0 * (double)N_COPY);
    printf("BENCH copy_b2t (64x64->96x96 + res_commit): uncached=%.2f us/op cached=%.2f us/op speedup=%.2fx\n",
           us_uncached, us_cached, us_uncached / (us_cached > 0.001 ? us_cached : 0.001));

    /* Trim must drop pool to 0 bytes */
    uint64_t trimmed = mtl_trim(1);
    uint64_t made2 = 0, reused2 = 0, retired2 = 0, bytes2 = 0;
    mtl_ns_copy_stats(&made2, &reused2, &retired2, &bytes2);
    CHECK("B3 mtl_trim(1) drops ns_copy_tex pool bytes==0 and increments retired",
          bytes2 == 0 && retired2 > retired1 && trimmed >= bytes1);

    unreg_serial_tex(47101);
    mtl_pool_del(pool_mem);
    munmap(pool_mem, pool_sz);
}

/* =========================================================================
 * TEST C: up_mfx_encode under g_native_scale = 1.5f
 * ========================================================================= */
static void test_up_mfx_ounce_scaled(void) {
    g_native_scale = 1.5f;
    g_native_scale_init = 1;

    MTLTextureDescriptor *td_in = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float width:96 height:96 mipmapped:NO];
    td_in.storageMode = MTLStorageModePrivate;
    td_in.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    id<MTLTexture> in96 = [g_dev newTextureWithDescriptor:td_in];

    MTLTextureDescriptor *td_out = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float width:192 height:192 mipmapped:NO];
    td_out.storageMode = MTLStorageModePrivate;
    td_out.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    id<MTLTexture> out192 = [g_dev newTextureWithDescriptor:td_out];

    MTLTextureDescriptor *td_out1x = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float width:96 height:96 mipmapped:NO];
    td_out1x.storageMode = MTLStorageModePrivate;
    td_out1x.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    id<MTLTexture> out96_1x = [g_dev newTextureWithDescriptor:td_out1x];

    res_add(in96); res_add(out192); res_add(out96_1x);
    res_commit();

    tex_t t_in, t_out, t_out1x;
    reg_serial_tex(&t_in, 47201, in96, NVN_TEXTURE_TARGET_2D, NVN_FORMAT_RGBA16F, 64, 64, 1, 1);
    reg_serial_tex(&t_out, 47202, out192, NVN_TEXTURE_TARGET_2D, NVN_FORMAT_RGBA16F, 128, 128, 1, 1);
    reg_serial_tex(&t_out1x, 47203, out96_1x, NVN_TEXTURE_TARGET_2D, NVN_FORMAT_RGBA16F, 96, 96, 1, 1);

    const float want[4] = {0.75f, 0.25f, 0.50f, 1.0f};
    fill_tex(in96, MTLClearColorMake(want[0], want[1], want[2], want[3]), 0);
    fill_tex(out192, MTLClearColorMake(0, 0, 0, 0), 0);
    fill_tex(out96_1x, MTLClearColorMake(0, 0, 0, 0), 0);

    rmu_lock();
    if (g_ntreg < 16) {
        g_treg = realloc(g_treg, 16 * sizeof *g_treg);
        memset(g_treg + g_ntreg, 0, (size_t)(16 - g_ntreg) * sizeof *g_treg);
        g_ntreg = 16;
    }
    uint64_t ep_t = treg_ep();
    g_treg[3].ok = 1; g_treg[3].t = t_in;
    g_treg[3].view = (void *)CFBridgingRetain(in96);
    g_treg[3].view_rid = in96.gpuResourceID._impl;
    g_treg[3].view_tt = (uint8_t)MTLTextureType2D;
    g_treg[3].view_pf = (uint16_t)MTLPixelFormatRGBA16Float;
    g_treg[3].view_ser = ep_t;

    g_treg[4].ok = 1; g_treg[4].t = t_out;
    g_treg[4].view = (void *)CFBridgingRetain(out192);
    g_treg[4].view_rid = out192.gpuResourceID._impl;
    g_treg[4].view_tt = (uint8_t)MTLTextureType2D;
    g_treg[4].view_pf = (uint16_t)MTLPixelFormatRGBA16Float;
    g_treg[4].view_img_fl = 1;
    g_treg[4].view_ser = ep_t;

    g_treg[5].ok = 1; g_treg[5].t = t_out1x;
    g_treg[5].view = (void *)CFBridgingRetain(out96_1x);
    g_treg[5].view_rid = out96_1x.gpuResourceID._impl;
    g_treg[5].view_tt = (uint8_t)MTLTextureType2D;
    g_treg[5].view_pf = (uint16_t)MTLPixelFormatRGBA16Float;
    g_treg[5].view_img_fl = 1;
    g_treg[5].view_ser = ep_t;
    os_unfair_lock_unlock(&g_rmu);

    NvShader *cs = [NvShader new];
    cs->stage = 5;
    cs->up_color = 0; /* HDR linear */
    cs->rf.nb = 2;
    cs->rf.b[0] = (nvn_rbind){.kind = NVN_RB_TEX, .reg = 0, .aid = 0, .dtt = (uint8_t)MTLTextureType2D, .dpf = NVN_DPF_FLOAT};
    cs->rf.b[1] = (nvn_rbind){.kind = NVN_RB_IMG, .reg = 0, .aid = 1, .rw = 1, .dtt = (uint8_t)MTLTextureType2D, .dpf = NVN_DPF_FLOAT};

    /* 1x push constants: 64x64 -> 128x128 on 1.5x textures (96x96 -> 192x192) */
    uint32_t pc1[8] = {0, 0, 63, 63, 0, 0, 127, 127};
    mtl_sub_begin();
    state_reset();
    S.tex[5][0] = 3;
    S.img[5][0] = 4;
    memcpy(S.push[1], pc1, sizeof pc1);
    int drawn1 = up_mfx_encode(cs);
    int ok1 = mtl_wait(mtl_sub_commit(), 5000000000ull) && !mtl_last_commit_error();
    CHECK("C1 up_mfx_encode 1.5x 96x96->192x192 returns 1 and commits cleanly", drawn1 == 1 && ok1);

    float tl[4], br[4];
    read_pixel_f16(out192, 10, 10, tl);
    read_pixel_f16(out192, 180, 180, br);
    CHECK("C2 up_mfx_encode fills full 192x192 output including bottom-right (180,180)",
          fabsf(tl[0] - want[0]) < 0.04f && fabsf(tl[1] - want[1]) < 0.04f && fabsf(tl[2] - want[2]) < 0.04f &&
          fabsf(br[0] - want[0]) < 0.04f && fabsf(br[1] - want[1]) < 0.04f && fabsf(br[2] - want[2]) < 0.04f);

    /* Mixed-scale case: 1.5x input (64x64 -> 96x96) into 1x output (96x96 -> 96x96) */
    uint32_t pc2[8] = {0, 0, 63, 63, 0, 0, 95, 95};
    mtl_sub_begin();
    state_reset();
    S.tex[5][0] = 3;
    S.img[5][0] = 5;
    memcpy(S.push[1], pc2, sizeof pc2);
    int drawn2 = up_mfx_encode(cs);
    int ok2 = mtl_wait(mtl_sub_commit(), 5000000000ull) && !mtl_last_commit_error();
    CHECK("C3 up_mfx_encode mixed 1.5x->1x fallback draws via copy_t2t_draw cleanly", drawn2 == 1 && ok2);

    float br2[4];
    read_pixel_f16(out96_1x, 88, 88, br2);
    CHECK("C4 mixed 1.5x->1x output fills bottom-right (88,88)",
          fabsf(br2[0] - want[0]) < 0.04f && fabsf(br2[1] - want[1]) < 0.04f && fabsf(br2[2] - want[2]) < 0.04f);

    rmu_lock();
    CFRelease(g_treg[3].view); g_treg[3] = (treg_t){0};
    CFRelease(g_treg[4].view); g_treg[4] = (treg_t){0};
    CFRelease(g_treg[5].view); g_treg[5] = (treg_t){0};
    os_unfair_lock_unlock(&g_rmu);
    unreg_serial_tex(47201);
    unreg_serial_tex(47202);
    unreg_serial_tex(47203);
}

/* =========================================================================
 * TEST D: dlss_eval under g_native_scale = 1.5f
 * ========================================================================= */
static void test_dlss_ounce_scaled(void) {
    g_native_scale = 1.5f;
    g_native_scale_init = 1;

    MTLTextureDescriptor *td_col = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float width:192 height:108 mipmapped:NO];
    td_col.storageMode = MTLStorageModePrivate;
    td_col.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    id<MTLTexture> col = [g_dev newTextureWithDescriptor:td_col];

    MTLTextureDescriptor *td_dep = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float width:192 height:108 mipmapped:NO];
    td_dep.storageMode = MTLStorageModePrivate;
    td_dep.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    id<MTLTexture> dep = [g_dev newTextureWithDescriptor:td_dep];

    MTLTextureDescriptor *td_mot = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRG16Float width:192 height:108 mipmapped:NO];
    td_mot.storageMode = MTLStorageModePrivate;
    td_mot.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    id<MTLTexture> mot = [g_dev newTextureWithDescriptor:td_mot];

    MTLTextureDescriptor *td_out = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float width:384 height:216 mipmapped:NO];
    td_out.storageMode = MTLStorageModePrivate;
    td_out.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    id<MTLTexture> out = [g_dev newTextureWithDescriptor:td_out];

    res_add(col); res_add(dep); res_add(mot); res_add(out);
    res_commit();

    tex_t t_col, t_dep, t_mot, t_out;
    reg_serial_tex(&t_col, 47301, col, NVN_TEXTURE_TARGET_2D, NVN_FORMAT_RGBA16F, 128, 72, 1, 1);
    reg_serial_tex(&t_dep, 47302, dep, NVN_TEXTURE_TARGET_2D, NVN_FORMAT_DEPTH32F, 128, 72, 1, 1);
    reg_serial_tex(&t_mot, 47303, mot, NVN_TEXTURE_TARGET_2D, NVN_FORMAT_RG16F, 128, 72, 1, 1);
    reg_serial_tex(&t_out, 47304, out, NVN_TEXTURE_TARGET_2D, NVN_FORMAT_RGBA16F, 256, 144, 1, 1);

    const float want[4] = {0.60f, 0.30f, 0.80f, 0.50f};
    fill_tex(col, MTLClearColorMake(want[0], want[1], want[2], want[3]), 0);
    fill_tex(dep, MTLClearColorMake(0, 0, 0, 0), 1);
    fill_tex(mot, MTLClearColorMake(0, 0, 0, 0), 0);
    fill_tex(out, MTLClearColorMake(0, 0, 0, 0), 0);

    p_dlss c = {
        .tex = {&t_col, &t_dep, &t_mot, &t_out, NULL, NULL},
        .net = 47,
        .iw = 128, .ih = 72,
        .ow = 256, .oh = 144,
        .mv = {1.0f, 1.0f},
        .pre_exposure = 1.0f,
        .flags = DLSS_F_MV_LOW_RES | DLSS_F_DEPTH_INVERTED,
        .reset = 1,
    };

    int commits_ok = 1;
    for (int f = 0; f < 3; f++) {
        mtl_sub_begin();
        dlss_eval(&c);
        if (!mtl_wait(mtl_sub_commit(), 5000000000ull) || mtl_last_commit_error()) {
            commits_ok = 0;
            break;
        }
        c.reset = 0;
    }
    CHECK("D1 dlss_eval 1.5x (192x108 -> 384x216) commits cleanly", commits_ok);

    float mid[4], br[4];
    read_pixel_f16(out, 192, 108, mid);
    read_pixel_f16(out, 360, 200, br);
    CHECK("D2 dlss_eval fills full 384x216 output including bottom-right (360,200) and preserves alpha",
          fabsf(mid[0] - want[0]) < 0.05f && fabsf(mid[1] - want[1]) < 0.05f &&
          fabsf(mid[2] - want[2]) < 0.05f && fabsf(mid[3] - want[3]) < 0.03f &&
          fabsf(br[0] - want[0]) < 0.05f && fabsf(br[1] - want[1]) < 0.05f &&
          fabsf(br[2] - want[2]) < 0.05f && fabsf(br[3] - want[3]) < 0.03f);

    mtl_dlss_forget(47);
    dlss_retire_drain();
    unreg_serial_tex(47301);
    unreg_serial_tex(47302);
    unreg_serial_tex(47303);
    unreg_serial_tex(47304);
}

int main(void) {
    @autoreleasepool {
        mtl_init();
        test_encode_args_ounce_diet();
        test_ns_copy_pool();
        test_up_mfx_ounce_scaled();
        test_dlss_ounce_scaled();
        printf("w47_ounce_mtl4_diet: %d checks, %d failed\n", g_checks, g_failed);
        fflush(stdout);
        return g_failed ? 1 : 0;
    }
}
"""


class TestW47OunceMtl4DietStatic(unittest.TestCase):
    def test_pure_lf_line_endings(self):
        for p in (NVN_MTL_M, THIS_TEST):
            raw = p.read_bytes()
            self.assertEqual(raw.count(b"\r"), 0, f"CR byte found in {p}")

    def test_zero_new_dm_env_switches(self):
        src = NVN_MTL_M.read_text(encoding="utf-8", errors="replace")
        # Extract our new helper block and verify zero getenv("DM_...") inside it
        m_pool = re.search(
            r"enum \{ NS_COPY_CACHE = 8 \};(.+?)static void bcrt_trim_idle\(void\)",
            src,
            re.S,
        )
        assert m_pool is not None
        self.assertNotIn('getenv("DM_', m_pool.group(1))
        self.assertNotIn("sw_mode(", m_pool.group(1))

    def test_mlog_memory_trim_format_unchanged(self):
        src = NVN_MTL_M.read_text(encoding="utf-8", errors="replace")
        self.assertIn(
            'MLOG("memory trim (%s): %.1f MB in all: render targets drawn over %u (%.1f MB), '
            'render-target heaps waiting %d (%.1f MB), upload staging blocks %d (%.1f MB), '
            'packaged-texture spares %d (%.1f MB), feedback snapshots %d (%.1f MB), '
            'render-target shadows %d (%.1f MB), per-frame arena blocks %d (%.1f MB), '
            'kept vertex conversions %d (%.1f MB), unheld shared textures %u (%.1f MB), "',
            src,
        )
        self.assertIn("int nnsc = 0; uint64_t bnsc = ns_copy_trim(0, fence, &nnsc);", src)
        self.assertIn("uint64_t total = brt + brh + bup + bsp + bfb + bar + bvk + bbc + bnsc + bsi;", src)

    def test_encode_args_and_sh_lists_contracts(self):
        src = NVN_MTL_M.read_text(encoding="utf-8", errors="replace")
        self.assertIn("has_rw_ssbo, has_rw_img, has_support, cb_idx[20];", src)
        self.assertIn("float ab_psx;", src)
        self.assertIn("if (b->kind == NVN_RB_SUPPORT) hsup = 1;", src)
        self.assertIn("sh->has_support = (uint8_t)hsup;", src)
        self.assertIn("typedef struct { uint64_t rid, ep; uint32_t h; float sc; uint8_t dtt, dpf, kind, edge; } bl_live_ent;", src)
        self.assertIn("const int ns_raw = __builtin_expect(nvn_scale_active(), 0);", src)
        self.assertIn("if (ns_raw) sh_lists(sh);", src)
        self.assertIn("const float ns_rt_sc = (nvn_stage == 1 && fabs(g_pass.sx - 1.0) > 0.01) ? (float)g_pass.sx : 1.0f;", src)
        self.assertIn("const int ns_psx_stale = ns_raw && sh->has_support && nvn_stage == 1 && fabsf(sh->ab_psx - ns_rt_sc) >= 1e-4f;", src)
        self.assertIn("args_xpass_ok(sh, nvn_stage) && !ns_psx_stale;", src)
        self.assertIn(
            "if (ns_raw && ((sh->has_support && (pk & (PK_TEX | PK_IMG))) || (ns_psx_stale && (pk & (PK_X | PK_XSUB))))) pk = 0;",
            src,
        )
        self.assertIn("const int ns_sup = ns_raw && sh->has_support && !pk;", src)
        self.assertIn("if (ns_sup && ns_ntex < 72) ns_tex_sc[ns_ntex++] = e->sc;", src)
        self.assertIn("sh->ab_psx = ns_rt_sc;", src)

    def test_ns_copy_pool_contracts(self):
        src = NVN_MTL_M.read_text(encoding="utf-8", errors="replace")
        self.assertIn("enum { NS_COPY_CACHE = 8 };", src)
        self.assertIn("#define NS_COPY_CAP ((uint64_t)32 << 20)", src)
        self.assertIn("#define NS_COPY_IDLE_NS (5000000000ull)", src)
        self.assertIn("void mtl_ns_copy_stats(uint64_t *made, uint64_t *reused, uint64_t *retired, uint64_t *bytes)", src)
        self.assertIn("ns_copy_trim(NS_COPY_IDLE_NS, g_fence + 1, &n);", src)
        self.assertIn("ns_copy_tex(t.pixelFormat, (NSUInteger)c->r.width, (NSUInteger)c->r.height, MTLTextureUsageRenderTarget);", src)
        self.assertIn("ns_copy_tex(t.pixelFormat, (NSUInteger)c->r.width, (NSUInteger)c->r.height, MTLTextureUsageShaderRead);", src)

    def test_up_mfx_and_dlss_ounce_contracts(self):
        src = NVN_MTL_M.read_text(encoding="utf-8", errors="replace")
        self.assertIn("NSUInteger in_gw = 0, in_gh = 0, out_gw = 0, out_gh = 0;", src)
        self.assertIn("p_dlss uc = *c;", src)
        self.assertIn("a.mv[0] *= (float)((a.flags & DLSS_F_MV_LOW_RES) ? isx : osx);", src)
        self.assertIn("a.mv[1] *= (float)((a.flags & DLSS_F_MV_LOW_RES) ? isy : osy);", src)


@unittest.skipUnless(sys.platform == "darwin", "ObjC/Metal 4 live harness requires macOS Apple Silicon")
class TestW47OunceMtl4DietDarwin(unittest.TestCase):
    def test_darwin_metal4_harness_o2_and_validation(self):
        game = os.environ.get("GAME") or os.environ.get("DM_GAME") or "0400486024DEC000"
        env = dict(os.environ, GAME=game)
        subprocess.run(["make", "-s", "-C", str(HOST_DIR), "game_profile", "host_msl", f"GAME={game}"], check=True, env=env)
        subprocess.run(["make", "-s", "-C", str(GFX_TESTS_DIR), "zstddeclib.o", f"GAME={game}"], check=True, env=env)

        game_h_dir = HOST_DIR / "gen" / game
        msl_h_dir = HOST_DIR / "gen" / "msl-macosx"
        zstd_obj = GFX_TESTS_DIR / "zstddeclib.o"

        gfx_srcs = []
        for pat in ("*.c", "*.m", "*.S"):
            for p in sorted(NVN_DIR.glob(pat)):
                if p.name in ("hle_nvn.c", "nvn_mtl.m"):
                    continue
                gfx_srcs.append(str(p))
            for p in sorted(TEX_DIR.glob(pat)):
                gfx_srcs.append(str(p))

        with tempfile.TemporaryDirectory(prefix="w47_mtl_") as td:
            td_path = Path(td)
            src_m = td_path / "t_w47_harness.m"
            exe = td_path / "t_w47_harness"
            src_m.write_text(DARWIN_HARNESS_M, encoding="utf-8", newline="\n")
            cmd = [
                "clang",
                "-O2",
                "-g",
                "-Wall",
                "-Wno-unused-function",
                "-fobjc-arc",
                "-DDM_ZSTD=1",
                f"-I{GFX_TESTS_DIR}",
                f"-I{ZSTD_DIR}",
                f"-I{NVN_DIR / 'include'}",
                f"-I{game_h_dir}",
                f"-I{msl_h_dir}",
                "-o",
                str(exe),
                str(src_m),
                str(NVN_DIR / "hle_nvn.c"),
                str(HOST_DIR / "crash.c"),
                str(HOST_DIR / "hle_bigstack.c"),
                str(GFX_TESTS_DIR / "t_host_stubs.c"),
                str(zstd_obj),
                *gfx_srcs,
                "-framework", "Metal",
                "-framework", "MetalFX",
                "-framework", "Foundation",
                "-framework", "IOKit",
                "-framework", "QuartzCore",
                "-framework", "ImageIO",
                "-framework", "CoreGraphics",
                "-framework", "UniformTypeIdentifiers",
            ]
            comp = subprocess.run(cmd, capture_output=True, text=True)
            self.assertEqual(comp.returncode, 0, f"Compile failed:\n{comp.stderr}")

            # 1) Clean -O2 run (functional + CPU benchmarks)
            run_env_o2 = dict(os.environ)
            run_env_o2.pop("MTL_DEBUG_LAYER", None)
            res_o2 = subprocess.run([str(exe)], capture_output=True, text=True, env=run_env_o2)
            if res_o2.stdout:
                sys.stdout.write("\n[O2]\n" + res_o2.stdout)
                sys.stdout.flush()
            self.assertEqual(res_o2.returncode, 0, f"O2 harness failed:\nSTDOUT:\n{res_o2.stdout}\nSTDERR:\n{res_o2.stderr}")
            self.assertIn("0 failed", res_o2.stdout)

            # 2) Metal API validation layer run (MTL_DEBUG_LAYER=1)
            run_env_val = dict(os.environ, MTL_DEBUG_LAYER="1")
            res_val = subprocess.run([str(exe)], capture_output=True, text=True, env=run_env_val)
            if res_val.stdout:
                sys.stdout.write("\n[MTL_DEBUG_LAYER=1]\n" + res_val.stdout)
                sys.stdout.flush()
            self.assertEqual(res_val.returncode, 0, f"MTL_DEBUG_LAYER=1 harness failed:\nSTDOUT:\n{res_val.stdout}\nSTDERR:\n{res_val.stderr}")
            self.assertIn("0 failed", res_val.stdout)


if __name__ == "__main__":
    unittest.main()
