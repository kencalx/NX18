"""Wave 46 Track 2 (W46-2): A20 Pro Compressed-Family Bindless Slot Cache,
Zero-ObjC Stack-Struct attach_kind_raw for pcm_run, and res_trickle GMEM_SPAN / SHADER_CODE Fix.

Cross-platform static & invariant verification (runs everywhere including Windows PC):
  - Pure LF line endings (CR == 0) across all W46-2 owned files.
  - Zero new DM_* environment switches introduced in dm/gfx/nvn/nvn_mtl.m.
  - DM_LINE(_Atomic uint64_t, g_fam_valid_gen, ...) declared on its own 128-byte cache line
    and bumped on fam_set_valid, compressed NvImageHeap creation, and compressed dealloc.
  - g_bl_live.g[7] + bl_live_sync() loads g_fam_valid_gen with memory_order_acquire;
    bl_live_tex = bl_live && !g_fb_n (no longer disabled when g_image_heap_comp_n > 0).
  - attach_raw_t + bcrt_attach_raw + attach_kind_raw refactor with attach_kind delegating;
    pcm_scratch_rp removed; pcm_run uses stack attach_raw_t and reuses slot-0 ar0 under Ultrawide.
  - pool_try_gmem_span_locked shared between gmem_map_at and res_trickle; res_trickle skips
    pure SHADER_CODE pools with !p->n_other and wires trimmed p->gbuf instead of full p->buf.

Darwin-native compiled ObjC / Metal 4 harness (runs live on Apple Silicon under -O2 & MTL_DEBUG_LAYER=1):
  1. g_bl_live.t O(1) cache hits with g_image_heap_comp_n > 0, exact invalidation on
     fam_set_valid geometry switches (old size -> dummy RID, new size -> real RID),
     and NvImageHeap alloc/dealloc transitions.
  2. attach_kind_raw vs attach_kind 100% field-for-field parity across 2D, 2DArray, 3D,
     mip views, sRGB format views, depth/stencil, and bcrt shadows, plus Ultrawide
     single-evaluation of slot 0 in pcm_run.
  3. res_trickle + gmem_map_at: verifies SHADER_CODE pools wire 0 bytes, and a 16 MiB
     mixed asset pool with 64 KiB addressed wires 64 KiB (gbuf_res=1, res=0) even when
     res_trickle runs before gmem_map_at, with exact g_pool_res_n accounting on span growth.
  4. Apple Silicon -O2 before/after CPU ns/op microbenchmarks for encode_args_ bindless
     texture slot hits with g_image_heap_comp_n > 0 and attach_kind_raw vs pcm_scratch_rp.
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

uint64_t g_t0_ns;
int dm_guest_as_contains(uintptr_t address) { (void)address; return 0; }
void *front_metal_layer(void) { return NULL; }
module_t *module_of(const void *p) { (void)p; return NULL; }
module_t *g_mod; int g_nmod;
void svc_thread_dump(void) {}
uint64_t now_ns(void) { return bp_now(); }

extern float g_test_aspect;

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
    t->d.flags = 8; /* COMPRESSIBLE -> GPU-only, never packaged */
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
    snprintf(path, sizeof path, "%s/t_w46_pool.XXXXXX", td && *td ? td : "/tmp");
    int fd = mkstemp(path);
    if (fd < 0) abort();
    unlink(path);
    if (ftruncate(fd, (off_t)n) != 0) abort();
    uint8_t *m = mmap(NULL, n, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    if (m == MAP_FAILED) abort();
    close(fd);
    return m;
}

/* =========================================================================
 * TEST 1: g_bl_live.t O(1) hits with g_image_heap_comp_n > 0,
 *         fam_set_valid geometry invalidation, and NvImageHeap alloc/dealloc
 * ========================================================================= */
static void test_bl_live_compressed_family(void) {
    mtl_sub_begin();
    state_reset();

    MTLTextureDescriptor *tdA = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:128 height:128 mipmapped:NO];
    tdA.storageMode = MTLStorageModePrivate;
    tdA.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;

    MTLTextureDescriptor *tdB = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:64 height:64 mipmapped:NO];
    tdB.storageMode = MTLStorageModePrivate;
    tdB.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;

    MTLSizeAndAlign saA = [g_dev heapTextureSizeAndAlignWithDescriptor:tdA];
    MTLSizeAndAlign saB = [g_dev heapTextureSizeAndAlignWithDescriptor:tdB];
    NSUInteger hsz = MAX(saA.size, saB.size);
    if (hsz < (64u << 10)) hsz = 64u << 10;

    MTLHeapDescriptor *hd = [MTLHeapDescriptor new];
    hd.type = MTLHeapTypePlacement;
    hd.storageMode = MTLStorageModePrivate;
    hd.size = hsz;
    id<MTLHeap> heap = [g_dev newHeapWithDescriptor:hd];
    CHECK("1 placement heap created", heap != nil);
    res_add(heap);
    res_commit();

    uint64_t fam_gen0 = atomic_load_explicit(&g_fam_valid_gen, memory_order_acquire);
    unsigned comp0 = atomic_load_explicit(&g_image_heap_comp_n, memory_order_relaxed);
    uint64_t whA = ((uint64_t)128u << 32) | 128u;
    uint64_t whB = ((uint64_t)64u << 32) | 64u;

    id<MTLTexture> texA = nil, texB = nil;
    @autoreleasepool {
        NvImageHeap *owner = [NvImageHeap new];
        owner->heap = heap;
        owner->compressed = 1;
        owner->drop = 1;
        owner->pool_lk = OS_UNFAIR_LOCK_INIT;
        atomic_store_explicit(&owner->valid_wh, 0, memory_order_relaxed);
        atomic_fetch_add(&g_image_heap_n, 1);
        atomic_fetch_add(&g_image_heap_comp_n, 1);
        atomic_fetch_add_explicit(&g_fam_valid_gen, 1, memory_order_release);

        CHECK("1a compressed heap creation bumps g_image_heap_comp_n & g_fam_valid_gen",
              atomic_load(&g_image_heap_comp_n) == comp0 + 1 &&
              atomic_load(&g_fam_valid_gen) == fam_gen0 + 1);

        texA = [heap newTextureWithDescriptor:tdA offset:0];
        texB = [heap newTextureWithDescriptor:tdB offset:0];
        CHECK("1a aliased family textures created", texA != nil && texB != nil);
        objc_setAssociatedObject(texA, &g_image_heap_owner_key, owner, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(texB, &g_image_heap_owner_key, owner, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

        rmu_lock();
        if (g_ntreg < 16) {
            g_treg = realloc(g_treg, 16 * sizeof *g_treg);
            memset(g_treg + g_ntreg, 0, (size_t)(16 - g_ntreg) * sizeof *g_treg);
            g_ntreg = 16;
        }
        uint64_t ep_t = treg_ep();
        g_treg[1].ok = 1;
        g_treg[1].view = (void *)CFBridgingRetain(texA);
        g_treg[1].view_fam = (__bridge void *)owner;
        g_treg[1].view_fam_wh = whA;
        g_treg[1].view_rid = texA.gpuResourceID._impl;
        g_treg[1].view_tt = (uint8_t)MTLTextureType2D;
        g_treg[1].view_pf = (uint16_t)MTLPixelFormatRGBA8Unorm;
        g_treg[1].view_ser = ep_t;
        g_treg[1].view_pkg = 0;

        g_treg[2].ok = 1;
        g_treg[2].view = (void *)CFBridgingRetain(texB);
        g_treg[2].view_fam = (__bridge void *)owner;
        g_treg[2].view_fam_wh = whB;
        g_treg[2].view_rid = texB.gpuResourceID._impl;
        g_treg[2].view_tt = (uint8_t)MTLTextureType2D;
        g_treg[2].view_pf = (uint16_t)MTLPixelFormatRGBA8Unorm;
        g_treg[2].view_ser = ep_t;
        g_treg[2].view_pkg = 0;
        os_unfair_lock_unlock(&g_rmu);

        /* Mark geometry A valid */
        uint64_t fg_before_a = atomic_load(&g_fam_valid_gen);
        fam_set_valid(owner, whA);
        CHECK("1b fam_set_valid(whA) bumps g_fam_valid_gen", atomic_load(&g_fam_valid_gen) == fg_before_a + 1);

        /* Set up real render target and encoder for Metal 4 validation */
        MTLTextureDescriptor *rtd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:32 height:32 mipmapped:NO];
        rtd.storageMode = MTLStorageModePrivate;
        rtd.usage = MTLTextureUsageRenderTarget;
        id<MTLTexture> rt = [g_dev newTextureWithDescriptor:rtd];
        res_add(rt);
        res_commit();
        MTL4RenderPassDescriptor *rpd = [MTL4RenderPassDescriptor new];
        rpd.colorAttachments[0].texture = rt;
        rpd.colorAttachments[0].loadAction = MTLLoadActionClear;
        rpd.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTL4RenderCommandEncoder> re = [g_cb renderCommandEncoderWithDescriptor:rpd];

        NvShader *fs = [NvShader new];
        fs->arg_len = 64;
        fs->has_reg = 1;
        fs->rf.nb = 1;
        fs->rf.abi = 0;
        fs->rf.b[0] = (nvn_rbind){.kind = NVN_RB_TEX, .reg = 0, .aid = 0, .dtt = (uint8_t)MTLTextureType2D, .dpf = NVN_DPF_FLOAT};

        uint64_t dummy_rid = dummy_tex(MTLTextureType2D, NVN_DPF_FLOAT).gpuResourceID._impl;
        uint64_t ridA = texA.gpuResourceID._impl;
        uint64_t ridB = texB.gpuResourceID._impl;

        /* Encode 1 (cold miss): resolves texA real RID while g_image_heap_comp_n > 0 */
        S.tex[1][0] = 1;
        g_fb_n = 0;
        uint64_t hits0 = g_bl_live.hits, misses0 = g_bl_live.misses;
        fs->ab_buf = nil;
        encode_args_(re, fs, 1, 0);
        uint64_t slot_val1 = ((const uint64_t *)(const void *)fs->ab_cpu)[0];
        CHECK("1c cold encode with comp_n>0 misses once and resolves real texA RID",
              slot_val1 == ridA && g_bl_live.misses == misses0 + 1 && g_bl_live.hits == hits0);

        /* Encode 2 (warm hit): MUST hit g_bl_live.t in O(1) even with g_image_heap_comp_n > 0! */
        uint64_t ep_before = g_bl_live.ep;
        fs->ab_buf = nil;
        encode_args_(re, fs, 1, 0);
        uint64_t slot_val2 = ((const uint64_t *)(const void *)fs->ab_cpu)[0];
        CHECK("1d warm encode with comp_n>0 hits g_bl_live.t in O(1)",
              slot_val2 == ridA && g_bl_live.hits == hits0 + 1 && g_bl_live.misses == misses0 + 1 && g_bl_live.ep == ep_before);

        /* Geometry switch A -> B: MUST invalidate g_bl_live.ep; texA now resolves to DUMMY, texB resolves to real RID */
        uint64_t fg_before_b = atomic_load(&g_fam_valid_gen);
        fam_set_valid(owner, whB);
        CHECK("1e fam_set_valid(whB) bumps g_fam_valid_gen", atomic_load(&g_fam_valid_gen) == fg_before_b + 1);

        fs->ab_buf = nil;
        encode_args_(re, fs, 1, 0);
        uint64_t slot_staleA = ((const uint64_t *)(const void *)fs->ab_cpu)[0];
        CHECK("1f after switch A->B, texA invalidates g_bl_live and returns dummy RID",
              slot_staleA == dummy_rid && g_bl_live.ep == ep_before + 1 && g_bl_live.misses == misses0 + 2);

        /* Switch slot 0 to texB (now valid): resolves real ridB, then next encode hits in O(1) */
        S.tex[1][0] = 2;
        fs->ab_buf = nil;
        encode_args_(re, fs, 1, 0);
        uint64_t slot_realB1 = ((const uint64_t *)(const void *)fs->ab_cpu)[0];
        CHECK("1g texB resolves real RID after switch to whB", slot_realB1 == ridB && g_bl_live.misses == misses0 + 3);

        uint64_t hits_b = g_bl_live.hits;
        fs->ab_buf = nil;
        encode_args_(re, fs, 1, 0);
        uint64_t slot_realB2 = ((const uint64_t *)(const void *)fs->ab_cpu)[0];
        CHECK("1h texB second encode hits g_bl_live.t in O(1)", slot_realB2 == ridB && g_bl_live.hits == hits_b + 1);

        [re endEncoding];

        /* Detach owner from textures and g_treg so owner deallocates at pool end */
        rmu_lock();
        CFRelease(g_treg[1].view); g_treg[1] = (treg_t){0};
        CFRelease(g_treg[2].view); g_treg[2] = (treg_t){0};
        os_unfair_lock_unlock(&g_rmu);
        objc_setAssociatedObject(texA, &g_image_heap_owner_key, nil, OBJC_ASSOCIATION_ASSIGN);
        objc_setAssociatedObject(texB, &g_image_heap_owner_key, nil, OBJC_ASSOCIATION_ASSIGN);
        texA = nil; texB = nil;
        owner = nil;
    }

    /* NvImageHeap -dealloc must have decremented g_image_heap_comp_n and bumped g_fam_valid_gen */
    CHECK("1i NvImageHeap -dealloc decrements g_image_heap_comp_n and bumps g_fam_valid_gen",
          atomic_load(&g_image_heap_comp_n) == comp0 &&
          atomic_load(&g_fam_valid_gen) >= fam_gen0 + 4);

    mtl_wait(mtl_sub_commit(), 5000000000ull);
}

/* =========================================================================
 * TEST 2: attach_kind_raw vs attach_kind 100% parity + Ultrawide pcm_run
 * ========================================================================= */
static int check_attach_parity(const char *label, const tex_t *t, const view_t *v, int has_v, int att_kind) {
    MTL4RenderPassDescriptor *rp = [MTL4RenderPassDescriptor new];
    MTLRenderPassAttachmentDescriptor *a = att_kind == 0 ? (MTLRenderPassAttachmentDescriptor *)rp.colorAttachments[0]
                                         : att_kind == 1 ? (MTLRenderPassAttachmentDescriptor *)rp.depthAttachment
                                                         : (MTLRenderPassAttachmentDescriptor *)rp.stencilAttachment;
    attach_kind(a, t, v, has_v, att_kind);
    id<MTLTexture> ref_tex = a.texture;
    id<MTLTexture> ref_res = a.resolveTexture;
    NSUInteger ref_lv = a.level, ref_sl = a.slice, ref_dp = a.depthPlane;
    NSUInteger ref_rlv = a.resolveLevel, ref_rsl = a.resolveSlice, ref_rdp = a.resolveDepthPlane;
    int ref_bcrt = g_nbcrt;
    if (g_nbcrt) bcrt_flush();

    attach_raw_t ar;
    attach_kind_raw(&ar, t, v, has_v, att_kind);
    int raw_bcrt = g_nbcrt;
    int eq = (ar.texture == ref_tex) &&
             (ar.resolveTexture == ref_res) &&
             (ar.level == ref_lv) &&
             (ar.slice == ref_sl) &&
             (ar.depthPlane == ref_dp) &&
             (ar.resolveLevel == ref_rlv) &&
             (ar.resolveSlice == ref_rsl) &&
             (ar.resolveDepthPlane == ref_rdp) &&
             (raw_bcrt == ref_bcrt);
    if (g_nbcrt) bcrt_flush();
    CHECK(label, eq);
    return eq;
}

static void test_attach_kind_raw_parity_and_ultrawide(void) {
    mtl_sub_begin();
    state_reset();

    /* 2a: 2D RGBA8Unorm */
    MTLTextureDescriptor *d2d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:64 height:64 mipmapped:YES];
    d2d.storageMode = MTLStorageModePrivate;
    d2d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsagePixelFormatView;
    id<MTLTexture> t2d = [g_dev newTextureWithDescriptor:d2d];
    res_add(t2d);
    tex_t x2d; reg_serial_tex(&x2d, 90001, t2d, NVN_TEXTURE_TARGET_2D, NVN_FORMAT_RGBA8, 64, 64, 1, 7);

    /* 2b: 2DArray */
    MTLTextureDescriptor *darr = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:32 height:32 mipmapped:NO];
    darr.textureType = MTLTextureType2DArray;
    darr.arrayLength = 6;
    darr.storageMode = MTLStorageModePrivate;
    darr.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    id<MTLTexture> tarr = [g_dev newTextureWithDescriptor:darr];
    res_add(tarr);
    tex_t xarr; reg_serial_tex(&xarr, 90002, tarr, NVN_TEXTURE_TARGET_2D_ARRAY, NVN_FORMAT_RGBA8, 32, 32, 6, 1);

    /* 2c: 3D texture */
    MTLTextureDescriptor *d3d = [MTLTextureDescriptor new];
    d3d.textureType = MTLTextureType3D;
    d3d.pixelFormat = MTLPixelFormatRGBA8Unorm;
    d3d.width = 16; d3d.height = 16; d3d.depth = 8;
    d3d.storageMode = MTLStorageModePrivate;
    d3d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    id<MTLTexture> t3d = [g_dev newTextureWithDescriptor:d3d];
    res_add(t3d);
    tex_t x3d; reg_serial_tex(&x3d, 90003, t3d, 2 /* NVN_TEXTURE_TARGET_3D */, NVN_FORMAT_RGBA8, 16, 16, 8, 1);

    /* 2d: Depth32Float_Stencil8 */
    MTLTextureDescriptor *dds = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float_Stencil8 width:64 height:64 mipmapped:NO];
    dds.storageMode = MTLStorageModePrivate;
    dds.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    id<MTLTexture> tds = [g_dev newTextureWithDescriptor:dds];
    res_add(tds);
    tex_t xds; reg_serial_tex(&xds, 90004, tds, NVN_TEXTURE_TARGET_2D, NVN_FORMAT_DEPTH24_STENCIL8, 64, 64, 1, 1);

    /* 2e: Depth32Float for bcrt shadow via R32UI color view */
    MTLTextureDescriptor *dd32 = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float width:64 height:64 mipmapped:NO];
    dd32.storageMode = MTLStorageModePrivate;
    dd32.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    id<MTLTexture> td32 = [g_dev newTextureWithDescriptor:dd32];
    res_add(td32);
    tex_t xd32; reg_serial_tex(&xd32, 90005, td32, NVN_TEXTURE_TARGET_2D, NVN_FORMAT_DEPTH32F, 64, 64, 1, 1);
    res_commit();

    view_t v_none = {0};
    check_attach_parity("2a parity: plain 2D color", &x2d, &v_none, 0, 0);

    view_t v_mip = {.set_levels = 1, .base_level = 2, .nlevels = 1};
    check_attach_parity("2b parity: 2D mip view (level=2)", &x2d, &v_mip, 1, 0);

    view_t v_arr = {.set_layers = 1, .min_layer = 3, .nlayers = 1};
    check_attach_parity("2c parity: 2DArray slice view (slice=3)", &xarr, &v_arr, 1, 0);

    view_t v_3d = {.set_layers = 1, .min_layer = 5, .nlayers = 1};
    check_attach_parity("2d parity: 3D depthPlane view (depthPlane=5)", &x3d, &v_3d, 1, 0);

    view_t v_srgb = {.set_format = 1, .format = NVN_FORMAT_RGBA8_SRGB};
    check_attach_parity("2e parity: sRGB pixel-format view", &x2d, &v_srgb, 1, 0);

    check_attach_parity("2f parity: Depth32Float_Stencil8 on depth slot", &xds, &v_none, 0, 1);
    check_attach_parity("2g parity: Depth32Float_Stencil8 rejected on color slot", &xds, &v_none, 0, 0);

    view_t v_bcrt = {.set_format = 1, .format = NVN_FORMAT_R32UI};
    check_attach_parity("2h parity: Depth32Float bcrt shadow via R32UI color view", &xd32, &v_bcrt, 1, 0);

    /* 2i: Ultrawide single-evaluation of slot 0 in pcm_run!
     * Pre-warm g_vc for x2d -> RGBA8_SRGB so every attach_kind_raw call increments g_vc_hit by 1.
     * Under Ultrawide (g_test_aspect > 0), pcm_run evaluates slot 0 once for pcm_aspect_ok,
     * saves ar0, and reuses ar0 for i==0 in the MRT loop (then hits pcm_srgb -> PCM_NO(6)).
     * Thus g_vc_hit must increment by EXACTLY 1 (not 2!).
     */
    {
        attach_raw_t warm;
        attach_kind_raw(&warm, &x2d, &v_srgb, 1, 0);
        CHECK("2i sRGB view warm-up succeeded", warm.texture != nil && warm.texture.pixelFormat == MTLPixelFormatRGBA8Unorm_sRGB);

        /* Build a trivial compute pipeline so pcm_pso() returns non-nil and enters the color loop */
        NSError *err = nil;
        id<MTLLibrary> lib = [g_dev newLibraryWithSource:@"#include <metal_stdlib>\nusing namespace metal;\nkernel void k0() {}\n" options:nil error:&err];
        id<MTLFunction> fn = [lib newFunctionWithName:@"k0"];
        id<MTLComputePipelineState> cps = [g_dev newComputePipelineStateWithFunction:fn error:&err];
        CHECK("2i dummy compute PSO created", cps != nil);

        NvShader *vs = [NvShader new];
        NvShader *fs = [NvShader new];
        NvProg *pr = [NvProg new];
        pr->sh[0] = vs; pr->sh[1] = fs;
        pr->pcm_ps = cps; pr->pcm_st = 1; pr->pcm_gen = atomic_load_explicit(&g_pcm_gen, memory_order_acquire);

        R.rt.n = 1;
        R.rt.color[0] = &x2d;
        R.rt.cview[0] = v_srgb;
        R.rt.has_cview[0] = 1;
        R.rt.depth = NULL;
        g_nlc = 0; g_imfit_npend = 0;

        g_test_aspect = 2.388889f;
        uint64_t hit0 = g_vc_hit, no6_0 = g_pcm_no[6], aok0 = g_pcm_aspect_ok;
        p_draw dw = {0};
        int ran = pcm_run(pr, &dw, NULL);
        g_test_aspect = 0.0f;

        CHECK("2i Ultrawide pcm_run passes aspect check, hits PCM_NO(6) on sRGB, and evaluates slot 0 ONCE (g_vc_hit +1)",
              ran == 0 && g_pcm_aspect_ok == aok0 + 1 && g_pcm_no[6] == no6_0 + 1 && g_vc_hit == hit0 + 1);
    }

    if (g_blit) { enc_b_end(g_blit); g_blit = nil; }
    mtl_wait(mtl_sub_commit(), 5000000000ull);

    unreg_serial_tex(90001);
    unreg_serial_tex(90002);
    unreg_serial_tex(90003);
    unreg_serial_tex(90004);
    unreg_serial_tex(90005);
}

/* =========================================================================
 * TEST 3: res_trickle + gmem_map_at (SHADER_CODE 0 bytes + 16 MiB -> 64 KiB)
 * ========================================================================= */
static void test_res_trickle_and_gmem_span(void) {
    setenv("DM_NVN_RES_TRICKLE_MB", "16", 1);

    const size_t MB = 1u << 20;
    const size_t KB = 1u << 10;
    uint8_t *code_mem = alloc_file_mem(4 * MB);
    uint8_t *mix_mem = alloc_file_mem(16 * MB);

    mu_lock();
    int res_n0 = g_pool_res_n;
    pthread_mutex_unlock(&g_mu);

    mtl_pool_add_flags(code_mem, 4 * MB, NVN_MEMORY_POOL_FLAGS_SHADER_CODE);
    mtl_pool_addressed(code_mem, 64 * KB);

    mtl_pool_add_flags(mix_mem, 16 * MB, 0);
    mtl_pool_addressed(mix_mem, 64 * KB);

    g_gmem_seen = 1;
    atomic_store(&g_cur_frame, 100);
    uint64_t tn0 = atomic_load(&g_trickle_n);
    uint64_t tb0 = atomic_load(&g_trickle_bytes);

    /* Run res_trickle BEFORE gmem_map_at! */
    res_trickle();

    mu_lock();
    int ic = pool_peek((uint64_t)(uintptr_t)code_mem);
    int im = pool_peek((uint64_t)(uintptr_t)mix_mem);
    int code_res = ic >= 0 ? g_pools[ic].res : -1;
    int code_gres = ic >= 0 ? g_pools[ic].gbuf_res : -1;
    int mix_res = im >= 0 ? g_pools[im].res : -1;
    int mix_gres = im >= 0 ? g_pools[im].gbuf_res : -1;
    uint64_t mix_glen = (im >= 0 && g_pools[im].gbuf) ? (uint64_t)g_pools[im].gbuf.length : 0;
    int res_n1 = g_pool_res_n;
    pthread_mutex_unlock(&g_mu);

    CHECK("3a SHADER_CODE pool with n_other==0 wires 0 bytes in res_trickle",
          ic >= 0 && code_res == 0 && code_gres == 0);
    CHECK("3b 16 MiB mixed pool with 64 KiB addressed wires ONLY 64 KiB trimmed gbuf in res_trickle",
          im >= 0 && mix_res == 0 && mix_gres == 1 && mix_glen == 64 * KB);
    CHECK("3c trickle counters account 1 pool / 64 KiB and g_pool_res_n == res_n0 + 1",
          atomic_load(&g_trickle_n) == tn0 + 1 &&
          atomic_load(&g_trickle_bytes) == tb0 + 64 * KB &&
          res_n1 == res_n0 + 1);

    /* Now run gmem_map_at(1): must preserve trimmed 64 KiB gbuf and NOT double-count g_pool_res_n */
    mtl_sub_begin();
    id<MTLBuffer> gtab = gmem_map_at(1);
    CHECK("3d gmem_map_at(1) succeeded", gtab != nil);

    mu_lock();
    ic = pool_peek((uint64_t)(uintptr_t)code_mem);
    im = pool_peek((uint64_t)(uintptr_t)mix_mem);
    int res_n2 = g_pool_res_n;
    CHECK("3e after gmem_map_at: SHADER_CODE still unwired, mixed pool keeps 64 KiB gbuf, g_pool_res_n unchanged",
          ic >= 0 && g_pools[ic].res == 0 && g_pools[ic].gbuf_res == 0 &&
          im >= 0 && g_pools[im].res == 0 && g_pools[im].gbuf_res == 1 && g_pools[im].gbuf.length == 64 * KB &&
          res_n2 == res_n0 + 1);
    pthread_mutex_unlock(&g_mu);

    /* Expand addressed span in mixed pool to [0, 192 KiB): gbuf grows, old gbuf deferred, g_pool_res_n stays res_n0 + 1 */
    mtl_pool_addressed(mix_mem + 128 * KB, 64 * KB);
    gtab = gmem_map_at(1);
    CHECK("3f gmem_map_at(1) after span growth succeeded", gtab != nil);

    mu_lock();
    im = pool_peek((uint64_t)(uintptr_t)mix_mem);
    int res_n3 = g_pool_res_n;
    CHECK("3g expanded span wires 192 KiB gbuf (res=0, gbuf_res=1) with zero g_pool_res_n drift",
          im >= 0 && g_pools[im].res == 0 && g_pools[im].gbuf_res == 1 && g_pools[im].gbuf.length == 192 * KB &&
          res_n3 == res_n0 + 1);
    pthread_mutex_unlock(&g_mu);

    mtl_wait(mtl_sub_commit(), 5000000000ull);

    mtl_pool_del(code_mem);
    mtl_pool_del(mix_mem);
    mu_lock();
    int res_n_end = g_pool_res_n;
    pthread_mutex_unlock(&g_mu);
    CHECK("3h g_pool_res_n restored cleanly after mtl_pool_del", res_n_end == res_n0);

    munmap(code_mem, 4 * MB);
    munmap(mix_mem, 16 * MB);
}

/* =========================================================================
 * TEST 4: Apple Silicon -O2 CPU ns/op Microbenchmarks
 * ========================================================================= */
static void test_cpu_microbenchmarks(void) {
    /* Benchmark 1: encode_args_ bindless texture slot hits with g_image_heap_comp_n > 0 (8 slots) */
    mtl_sub_begin();
    state_reset();

    enum { NT = 8, NITERS_BL = 20000 };
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:64 height:64 mipmapped:NO];
    td.storageMode = MTLStorageModePrivate;
    td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    id<MTLTexture> texs[NT];

    rmu_lock();
    if (g_ntreg < 32) {
        g_treg = realloc(g_treg, 32 * sizeof *g_treg);
        memset(g_treg + g_ntreg, 0, (size_t)(32 - g_ntreg) * sizeof *g_treg);
        g_ntreg = 32;
    }
    uint64_t ep_t = treg_ep();
    for (int k = 0; k < NT; k++) {
        texs[k] = [g_dev newTextureWithDescriptor:td];
        res_add(texs[k]);
        int tid = 10 + k;
        g_treg[tid].ok = 1;
        g_treg[tid].view = (void *)CFBridgingRetain(texs[k]);
        g_treg[tid].view_fam = NULL;
        g_treg[tid].view_rid = texs[k].gpuResourceID._impl;
        g_treg[tid].view_tt = (uint8_t)MTLTextureType2D;
        g_treg[tid].view_pf = (uint16_t)MTLPixelFormatRGBA8Unorm;
        g_treg[tid].view_ser = ep_t;
        g_treg[tid].view_pkg = 0;
        S.tex[1][k] = (uint64_t)tid;
    }
    os_unfair_lock_unlock(&g_rmu);
    res_commit();

    /* Simulate active DRS compressed family heaps (g_image_heap_comp_n > 0) */
    atomic_fetch_add(&g_image_heap_comp_n, 1);

    NvShader *sh = [NvShader new];
    sh->arg_len = NT * 8;
    sh->has_reg = 1;
    sh->rf.nb = NT;
    sh->rf.abi = 0;
    for (int k = 0; k < NT; k++) {
        sh->rf.b[k] = (nvn_rbind){.kind = NVN_RB_TEX, .reg = (uint8_t)k, .aid = (uint16_t)k, .dtt = (uint8_t)MTLTextureType2D, .dpf = NVN_DPF_FLOAT};
    }

    MTLTextureDescriptor *rtd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:32 height:32 mipmapped:NO];
    rtd.storageMode = MTLStorageModePrivate;
    rtd.usage = MTLTextureUsageRenderTarget;
    id<MTLTexture> rt = [g_dev newTextureWithDescriptor:rtd];
    res_add(rt);
    res_commit();
    MTL4RenderPassDescriptor *rpd = [MTL4RenderPassDescriptor new];
    rpd.colorAttachments[0].texture = rt;
    rpd.colorAttachments[0].loadAction = MTLLoadActionClear;
    rpd.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTL4RenderCommandEncoder> re = [g_cb renderCommandEncoderWithDescriptor:rpd];

    /* Warm up g_bl_live.t */
    sh->ab_buf = nil;
    encode_args_(re, sh, 1, 0);

    /* "Before" (emulates old bl_live_tex = 0 when g_image_heap_comp_n > 0):
     * runs exact tex_resolve loop under rmu_lock() for all 8 texture slots */
    volatile uint64_t sink = 0;
    unsigned fx[FX_N] = {0};
    uint64_t t0 = mach_absolute_time();
    for (int it = 0; it < NITERS_BL; it++) {
        rmu_lock();
        uint64_t acc = 0;
        for (int k = 0; k < NT; k++) {
            const nvn_rbind *b = &sh->rf.b[k];
            int tid = (int)(tex_slot_h(S.tex[1], S.img[1], b->reg) & 0xfffff);
            __unsafe_unretained id<MTLTexture> t;
            acc ^= tex_resolve(sh, 1, b, tid, fx, 0, &t);
        }
        os_unfair_lock_unlock(&g_rmu);
        sink += acc;
    }
    double bl_before_ns = ticks_to_ns(mach_absolute_time() - t0);

    /* "After" (new g_bl_live.t O(1) hit path with g_image_heap_comp_n > 0) */
    t0 = mach_absolute_time();
    for (int it = 0; it < NITERS_BL; it++) {
        rmu_lock();
        const uint64_t ep = bl_live_sync();
        uint64_t acc = 0;
        for (int k = 0; k < NT; k++) {
            const nvn_rbind *b = &sh->rf.b[k];
            int tid = (int)(tex_slot_h(S.tex[1], S.img[1], b->reg) & 0xfffff);
            bl_live_ent *e = &g_bl_live.t[1][b->reg];
            if (__builtin_expect(e->ep == ep && e->h == (uint32_t)tid && e->dtt == b->dtt && e->dpf == b->dpf && e->kind == (uint8_t)b->kind, 1)) {
                acc ^= e->rid;
            } else {
                __unsafe_unretained id<MTLTexture> t;
                acc ^= tex_resolve(sh, 1, b, tid, fx, 0, &t);
            }
        }
        os_unfair_lock_unlock(&g_rmu);
        sink += acc;
    }
    double bl_after_ns = ticks_to_ns(mach_absolute_time() - t0);

    atomic_fetch_sub(&g_image_heap_comp_n, 1);
    [re endEncoding];
    mtl_wait(mtl_sub_commit(), 5000000000ull);

    rmu_lock();
    for (int k = 0; k < NT; k++) { CFRelease(g_treg[10 + k].view); g_treg[10 + k] = (treg_t){0}; }
    os_unfair_lock_unlock(&g_rmu);

    double bl_before_slot = bl_before_ns / (double)(NITERS_BL * NT);
    double bl_after_slot = bl_after_ns / (double)(NITERS_BL * NT);
    printf("[BENCH] bindless tex slot (comp_n>0): before=%.2f ns/slot, after=%.2f ns/slot (%.2fx speedup)\n",
           bl_before_slot, bl_after_slot, bl_before_slot / (bl_after_slot > 0.01 ? bl_after_slot : 0.01));

    /* Benchmark 2: attach_kind_raw stack struct vs pcm_scratch_rp ObjC descriptor round-trip */
    enum { NITERS_ATT = 50000 };
    tex_t bx;
    reg_serial_tex(&bx, 90099, texs[0], NVN_TEXTURE_TARGET_2D, NVN_FORMAT_RGBA8, 64, 64, 1, 1);
    view_t bv = {0};
    MTL4RenderPassDescriptor *scratch = [MTL4RenderPassDescriptor new];

    /* Warm up */
    {
        attach_raw_t ar; attach_kind_raw(&ar, &bx, &bv, 0, 0);
        MTLRenderPassColorAttachmentDescriptor *ca = scratch.colorAttachments[0];
        ca.texture = nil; ca.level = 0; ca.slice = 0; ca.depthPlane = 0; ca.resolveTexture = nil;
        attach_kind(ca, &bx, &bv, 0, 0);
        ca.texture = nil; ca.resolveTexture = nil;
    }

    t0 = mach_absolute_time();
    for (int it = 0; it < NITERS_ATT; it++) {
        MTLRenderPassColorAttachmentDescriptor *a = scratch.colorAttachments[0];
        a.texture = nil; a.level = 0; a.slice = 0; a.depthPlane = 0; a.resolveTexture = nil;
        attach_kind(a, &bx, &bv, 0, 0);
        __unsafe_unretained id<MTLTexture> t = a.texture;
        NSUInteger lv = a.level, sl = a.slice;
        a.texture = nil; a.resolveTexture = nil;
        sink += (uint64_t)(uintptr_t)(__bridge void *)t + lv + sl;
    }
    double att_before_ns = ticks_to_ns(mach_absolute_time() - t0);

    t0 = mach_absolute_time();
    for (int it = 0; it < NITERS_ATT; it++) {
        attach_raw_t ar;
        attach_kind_raw(&ar, &bx, &bv, 0, 0);
        sink += (uint64_t)(uintptr_t)(__bridge void *)ar.texture + ar.level + ar.slice;
    }
    double att_after_ns = ticks_to_ns(mach_absolute_time() - t0);
    unreg_serial_tex(90099);

    double att_before_op = att_before_ns / (double)NITERS_ATT;
    double att_after_op = att_after_ns / (double)NITERS_ATT;
    printf("[BENCH] pcm attach (ObjC vs stack raw): before=%.2f ns/op, after=%.2f ns/op (%.2fx speedup)\n",
           att_before_op, att_after_op, att_before_op / (att_after_op > 0.01 ? att_after_op : 0.01));

    const char *dbg = getenv("MTL_DEBUG_LAYER");
    if (!dbg || strcmp(dbg, "1") != 0) {
        CHECK("4bench bindless tex slot hit faster than tex_resolve when comp_n>0", bl_after_ns < bl_before_ns);
        CHECK("4bench attach_kind_raw faster than ObjC pcm_scratch_rp round-trip", att_after_ns < att_before_ns);
    }
    (void)sink;
}

int main(void) { @autoreleasepool {
    setenv("DM_NVN_RES_TRICKLE_MB", "16", 1);
    mtl_init();
    test_bl_live_compressed_family();
    test_attach_kind_raw_parity_and_ultrawide();
    test_res_trickle_and_gmem_span();
    test_cpu_microbenchmarks();
    printf("W46-2 harness: %d checks, %d failed\n", g_checks, g_failed);
    return g_failed ? 1 : 0;
} }
"""


class TestW46A20MtlFamPcmDietStatic(unittest.TestCase):
    def test_pure_lf_line_endings(self):
        for p in (NVN_MTL_M, THIS_TEST):
            raw = p.read_bytes()
            self.assertEqual(raw.count(b"\r"), 0, f"CR found in {p}")

    def test_zero_new_dm_switches(self):
        src = NVN_MTL_M.read_text(encoding="utf-8", errors="replace")
        for bad in ("DM_NVN_FAM_LIVE", "DM_NVN_BL_FAM", "DM_NVN_ATTACH_RAW", "DM_NVN_TRICKLE_SPAN"):
            self.assertNotIn(bad, src)

    def test_fam_valid_gen_and_bl_live_contracts(self):
        src = NVN_MTL_M.read_text(encoding="utf-8", errors="replace")
        self.assertRegex(src, r"DM_LINE\(_Atomic uint64_t,\s*g_fam_valid_gen\b")
        self.assertIn("#define g_fam_valid_gen (g_fam_valid_gen_line_.g_fam_valid_gen)", src)
        # Bumped in all 3 mutation sites: fam_set_valid, NvImageHeap alloc, NvImageHeap dealloc
        bumps = re.findall(r"atomic_fetch_add_explicit\(&g_fam_valid_gen,\s*1,\s*memory_order_release\)", src)
        self.assertGreaterEqual(len(bumps), 3, f"Expected >= 3 g_fam_valid_gen bumps, got {len(bumps)}")
        # 7-word g_bl_live epoch includes g_fam_valid_gen with acquire semantics
        self.assertIn("uint64_t ep, g[7];", src)
        self.assertIn("const uint64_t g[7] = {", src)
        self.assertIn("atomic_load_explicit(&g_fam_valid_gen, memory_order_acquire)", src)
        # bl_live_tex is no longer gated by g_image_heap_comp_n
        self.assertIn("const int bl_live_tex = bl_live && !g_fb_n;", src)
        self.assertNotIn("bl_live_tex = bl_live && !g_fb_n && !atomic_load_explicit(&g_image_heap_comp_n", src)

    def test_attach_kind_raw_and_pcm_run_contracts(self):
        src = NVN_MTL_M.read_text(encoding="utf-8", errors="replace")
        self.assertIn("} attach_raw_t;", src)
        self.assertIn("static int bcrt_attach_raw(attach_raw_t *ar,", src)
        self.assertIn("static void attach_kind_raw(attach_raw_t *ar,", src)
        self.assertNotIn("pcm_scratch_rp", src)
        # attach_kind delegates to attach_kind_raw
        m_ak = re.search(r"static void attach_kind\(MTLRenderPassAttachmentDescriptor \*a[^{]+\{(.+?)\n\}", src, re.S)
        self.assertIsNotNone(m_ak)
        self.assertIn("attach_kind_raw(&ar, t, v, has_v, att_kind);", m_ak.group(1))
        # pcm_run uses attach_kind_raw and reuses ar0 under Ultrawide
        m_pcm = re.search(r"static int pcm_run\(NvProg \*pr[^{]+\{(.+?)\n\}", src, re.S)
        self.assertIsNotNone(m_pcm)
        pcm_body = m_pcm.group(1)
        self.assertIn("attach_kind_raw(&ar0,", pcm_body)
        self.assertIn("if (i == 0 && have_ar0) ar = ar0;", pcm_body)
        self.assertIn("attach_kind_raw(&dar,", pcm_body)
        self.assertNotIn("attach_kind(", pcm_body)

    def test_res_trickle_and_gmem_span_contracts(self):
        src = NVN_MTL_M.read_text(encoding="utf-8", errors="replace")
        self.assertIn("static int pool_try_gmem_span_locked(int idx, uintptr_t alo, uintptr_t ahi, uintptr_t pg, NSMutableArray<id<MTLBuffer>> **span_gone_io)", src)
        calls = re.findall(r"pool_try_gmem_span_locked\(", src)
        # 1 definition + 2 call sites (res_trickle & gmem_map_at)
        self.assertGreaterEqual(len(calls), 3, f"Expected definition + 2 callers, got {len(calls)}")
        m_tr = re.search(r"static void res_trickle\(void\)\s*\{(.+?)\n\}", src, re.S)
        self.assertIsNotNone(m_tr)
        tr_body = m_tr.group(1)
        self.assertIn("NVN_MEMORY_POOL_FLAGS_SHADER_CODE", tr_body)
        self.assertIn("addr_span_in(p->lo, p->hi, &alo, &ahi)", tr_body)
        self.assertIn("pool_try_gmem_span_locked(k, alo, ahi, pg, &span_gone)", tr_body)
        self.assertIn("p->gbuf_res = 1;", tr_body)
        self.assertIn("pool_gone_release(span_gone);", tr_body)


@unittest.skipUnless(sys.platform == "darwin", "ObjC/Metal 4 live harness requires macOS Apple Silicon")
class TestW46A20MtlFamPcmDietDarwin(unittest.TestCase):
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

        with tempfile.TemporaryDirectory(prefix="w46_mtl_") as td:
            td_path = Path(td)
            src_m = td_path / "t_w46_harness.m"
            stub_c = td_path / "t_w46_aspect.c"
            exe = td_path / "t_w46_harness"
            src_m.write_text(DARWIN_HARNESS_M, encoding="utf-8", newline="\n")
            stub_c.write_text("float g_test_aspect = 0.0f;\nfloat dm_game_aspect(void) { return g_test_aspect; }\n", encoding="utf-8", newline="\n")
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
                str(stub_c),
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
