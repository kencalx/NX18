// Phase 1 Closeout (P1-2, P1-3, P1-4, P1-6) Metal 4 verification suite under MTL_DEBUG_LAYER=1:
// 1. P1-2: Lock-free GPU owner byte ledger (dm_gpu_owner_ledger) without double-counting heaps/ANE/deferred.
// 2. P1-3: TexAneNet 50% hardware lossy compression (>=128x128 2D sRGB), PSNR >= 35 dB, lazy pfv_cached_view upgrade.
// 3. P1-4: Disjoint-pass transient 1x RT MTLHeapTypePlacement aliasing + instant demotion + MTLHeapTypeAutomatic makeAliasable soundness.
// 4. P1-6: MTLIOCommandQueue direct NVMe-to-GPU buffer/texture streaming ordered on Metal 4 g_q4 via MTLSharedEvent, plus persistent TexAneNet disk slab reload.
#include "../nvn/nvn_mtl.m"
#include "t_mtl4.h"
#include <math.h>
#include <sys/mman.h>

void *front_metal_layer(void) { return NULL; }
module_t *module_of(const void *p) { (void)p; return NULL; }
module_t *g_mod; int g_nmod;
void svc_thread_dump(void) {}
uint64_t now_ns(void) { return bp_now(); }

static int checks, failed;
#define CHECK(c, label) do { checks++; if (!(c)) { failed++; fprintf(stderr, "FAIL: %s (line %d)\n", label, __LINE__); } else { printf("PASS: %s\n", label); } } while (0)

static tex_t make_2d_tex(pool_t *pool, uint64_t serial, int64_t off, int fmt, unsigned w, unsigned h) {
    tex_t t = {0};
    t.magic = MAGIC('T', 'E', 'X', 0);
    t.pool = pool;
    t.off = off;
    t.mem = pool->mem + off;
    t.serial = serial;
    t.d.target = NVN_TEXTURE_TARGET_2D;
    t.d.width = w;
    t.d.height = h;
    t.d.depth = 1;
    t.d.levels = 1;
    t.d.samples = 1;
    t.d.format = fmt;
    t.d.flags = 0;
    nvn_tex_layout(&t.d, &t.L);
    t.has_layout = 1;
    return t;
}

// 1. P1-2: GPU owner byte ledger
static void test_gpu_owner_ledger(void) {
    printf("--- 1. P1-2 GPU owner footprint ledger ---\n");
    dm_gpu_owner_ledger_t base = {0};
    CHECK(dm_gpu_owner_ledger(&base) == 1, "dm_gpu_owner_ledger reports active NVN ledger");

    MTLTextureDescriptor *rtd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:256 height:256 mipmapped:NO];
    rtd.storageMode = MTLStorageModePrivate;
    rtd.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    id<MTLTexture> rt = [g_dev newTextureWithDescriptor:rtd];
    res_add(rt);

    MTLTextureDescriptor *std = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:256 height:256 mipmapped:NO];
    std.storageMode = MTLStorageModePrivate;
    std.usage = MTLTextureUsageShaderRead;
    id<MTLTexture> st = [g_dev newTextureWithDescriptor:std];
    uint64_t st_sz = (uint64_t)st.allocatedSize;
    res_add(st);

    id<MTLTexture> ane_t = [g_dev newTextureWithDescriptor:std];
    uint64_t ane_sz = (uint64_t)ane_t.allocatedSize;
    NvTexAneTrack *tr = [NvTexAneTrack new];
    tr->bytes = ane_sz;
    atomic_fetch_add_explicit(&g_tex_ane_live_bytes, ane_sz, memory_order_relaxed);
    objc_setAssociatedObject(ane_t, &g_tex_ane_track_key, tr, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    res_add(ane_t);

    MTLHeapDescriptor *hd = [MTLHeapDescriptor new];
    hd.type = MTLHeapTypePlacement;
    hd.storageMode = MTLStorageModePrivate;
    hd.hazardTrackingMode = MTLHazardTrackingModeUntracked;
    hd.size = 1u << 20;
    id<MTLHeap> heap = [g_dev newHeapWithDescriptor:hd];
    MTLTextureDescriptor *ptd = [rtd copy];
    ptd.hazardTrackingMode = MTLHazardTrackingModeUntracked;
    id<MTLTexture> placed = [heap newTextureWithDescriptor:ptd offset:0];
    res_add(heap);
    res_add(placed);

    id<MTLBuffer> buf = [g_dev newBufferWithLength:(256u << 10) options:MTLResourceStorageModePrivate];
    res_add(buf);

    dm_gpu_owner_ledger_t cur = {0};
    dm_gpu_owner_ledger(&cur);
    CHECK(cur.rt_bytes == base.rt_bytes + (uint64_t)rt.allocatedSize, "ledger counts standalone RT in rt_bytes without placed-child double count");
    CHECK(cur.tex_bytes == base.tex_bytes + st_sz, "ledger counts standalone sampled tex in tex_bytes without TexAneNet double count");
    CHECK(cur.tex_ane_bytes == base.tex_ane_bytes + ane_sz, "ledger counts TexAneNet texture in tex_ane_bytes");
    CHECK(cur.heap_bytes == base.heap_bytes + (uint64_t)heap.size, "ledger counts MTLHeap in heap_bytes");
    CHECK(cur.buf_bytes == base.buf_bytes + (uint64_t)buf.allocatedSize, "ledger counts standalone private MTLBuffer in buf_bytes");

    uint64_t saved_fence = atomic_load(&g_fence);
    uint64_t saved_done = atomic_load(&g_done);
    atomic_store(&g_fence, saved_fence + 10);
    atomic_store(&g_done, saved_fence + 9);
    @autoreleasepool {
        id<MTLTexture> tmp = st;
        st = nil;
        defer_obj_release(tmp);
    }
    dm_gpu_owner_ledger_t mid = {0};
    dm_gpu_owner_ledger(&mid);
    CHECK(mid.defer_bytes >= base.defer_bytes + st_sz, "defer_obj_release tracks pending retired bytes in defer_bytes");

    atomic_store(&g_done, saved_fence + 11);
    defer_drain();
    dm_gpu_owner_ledger_t after = {0};
    dm_gpu_owner_ledger(&after);
    CHECK(after.tex_bytes == base.tex_bytes, "defer_drain calls res_remove and returns tex_bytes to baseline");
    CHECK(after.defer_bytes == base.defer_bytes, "defer_drain releases NvDeferredRelease and returns defer_bytes to baseline");

    // Verify retiring an MTLHeap via defer_obj_at removes it from g_res_objects and decrements heap_bytes to baseline.
    uint64_t heap_sz = (uint64_t)heap.size;
    (void)heap_sz;
    res_remove(placed);
    placed = nil;
    atomic_store(&g_fence, saved_fence + 12);
    atomic_store(&g_done, saved_fence + 11);
    @autoreleasepool {
        id<MTLHeap> htmp = heap;
        heap = nil;
        defer_obj_at(htmp, 0, saved_fence + 12);
    }
    atomic_store(&g_done, saved_fence + 13);
    defer_drain();
    dm_gpu_owner_ledger_t after_heap = {0};
    dm_gpu_owner_ledger(&after_heap);
    CHECK(after_heap.heap_bytes == base.heap_bytes, "defer_drain calls res_remove for MTLHeap and returns heap_bytes to baseline");

    // Verify fb_snap_inval_att invalidates fb_live/dclr (even at g_fb_dclr == 0) without clobbering e->sub for fb_trim idle aging.
    uint64_t saved_sub = g_sub_serial;
    uint64_t saved_bar = g_fb_bar;
    uint64_t saved_dclr = g_fb_dclr;
    g_sub_serial = 1000;
    g_fb_bar = 42;
    g_fb_dclr = 0;
    MTLTextureDescriptor *fbd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:64 height:64 mipmapped:NO];
    fbd.storageMode = MTLStorageModePrivate;
    fbd.usage = MTLTextureUsageShaderRead;
    id<MTLTexture> fbs = [g_dev newTextureWithDescriptor:fbd];
    res_add(fbs);
    fb_cache_t saved_fbc0 = g_fbc[0];
    g_fbc[0] = (fb_cache_t){0};
    g_fbc[0].ser = 77777;
    g_fbc[0].bar = g_fb_bar;
    g_fbc[0].sub = g_sub_serial;
    g_fbc[0].dclr = 0;
    g_fbc[0].snap = fbs;
    CHECK(fb_live(&g_fbc[0]) == 1, "fb_live is true before fb_snap_inval_att");
    fb_snap_inval_att(77777, nil);
    CHECK(fb_live(&g_fbc[0]) == 0, "fb_snap_inval_att invalidates fb_live");
    CHECK(g_fbc[0].dclr != g_fb_dclr, "fb_snap_inval_att invalidates dclr even when g_fb_dclr == 0");
    CHECK(g_fbc[0].sub == 1000, "fb_snap_inval_att preserves e->sub for fb_trim idle aging");
    g_sub_serial = 1001;
    int trimmed = 0;
    (void)fb_trim(FB_SNAP_IDLE, saved_fence + 14, &trimmed);
    CHECK(trimmed == 0 && g_fbc[0].snap != nil, "fb_trim does not prematurely evict invalidated snapshot on next submission");
    g_fbc[0].snap = nil;
    g_fbc[0] = saved_fbc0;
    res_remove(fbs);
    g_sub_serial = saved_sub;
    g_fb_bar = saved_bar;
    g_fb_dclr = saved_dclr;

    atomic_store(&g_fence, saved_fence);
    atomic_store(&g_done, saved_done);

    res_remove(buf);
    res_remove(ane_t);
    res_remove(rt);
    res_commit();
    ane_t = nil;
    tr = nil;
}

// 2. P1-3: TexAneNet 50% hardware lossy compression & lazy pfv_cached_view upgrade
static void test_tex_ane_lossy_and_pfv(pool_t *pool) {
    printf("--- 2. P1-3 TexAneNet 50%% hardware lossy compression & lazy PFV ---\n");
    int can_lossy = (lossy_mode() >= 1 && lossy_gpu());
    MTLTextureUsage lu = tex_ane_lossy_usage(g_dev);
    CHECK(!can_lossy || lu != 0, "tex_ane_lossy_usage finds lossy-capable usage on Apple Silicon GPU");

    tex_t t = make_2d_tex(pool, 9001, 0, 0x46, 256, 256);   // NVN_FORMAT_RGBA_DXT1_SRGB
    MTLTextureDescriptor *bcd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBC1_RGBA_sRGB width:256 height:256 mipmapped:NO];
    bcd.storageMode = MTLStorageModePrivate;
    bcd.usage = MTLTextureUsageShaderRead;
    id<MTLTexture> orig_bc = [g_dev newTextureWithDescriptor:bcd];
    res_add(orig_bc);

    NvPkg *pk = [NvPkg new];
    pk->tex = orig_bc;
    pk->stamp = 77;
    tex_put_in(t.serial, pk, pool, 0);

    const uint32_t w = 256, h = 256;
    const size_t bytes = (size_t)w * (size_t)h * 4u;
    uint8_t *grad = (uint8_t *)malloc(bytes);
    uint8_t *ref = (uint8_t *)malloc(bytes);
    for (uint32_t y = 0; y < h; y++) {
        for (uint32_t x = 0; x < w; x++) {
            size_t o = ((size_t)y * w + x) * 4u;
            grad[o + 0] = (uint8_t)x;
            grad[o + 1] = (uint8_t)y;
            grad[o + 2] = (uint8_t)((x + y) >> 1);
            grad[o + 3] = 255;
        }
    }
    memcpy(ref, grad, bytes);

    uint64_t n0 = atomic_load(&g_tex_ane_lossy_n);
    os_unfair_lock_lock(&g_tex_ane_lk);
    g_tex_ane_ready[g_tex_ane_ready_n++] = (tex_ane_done_t){
        .wpk = pk, .mem = NULL, .lsize = t.L.size, .stamp = pk->stamp, .serial = t.serial, .content_hash = 0, .w = w, .h = h, .rgba = grad
    };
    os_unfair_lock_unlock(&g_tex_ane_lk);

    tex_ane_drain_ready();
    CHECK(pk->tex != nil && pk->tex.pixelFormat == MTLPixelFormatRGBA8Unorm_sRGB, "tex_ane_drain_ready swaps NvPkg to RGBA8Unorm_sRGB");
    if (can_lossy && lu) {
        CHECK(pk->tex.compressionType == MTLTextureCompressionTypeLossy, "TexAneNet 256x256 sRGB uses MTLTextureCompressionTypeLossy");
        CHECK(atomic_load(&g_tex_ane_lossy_n) == n0 + 1, "g_tex_ane_lossy_n incremented");
        CHECK(pk->tex.allocatedSize < bytes, "lossy TexAneNet allocatedSize is strictly smaller than uncompressed RGBA8");
        CHECK((pk->tex.usage & MTLTextureUsagePixelFormatView) == 0, "lossy TexAneNet omits unconditional PixelFormatView");
    }

    // Read back restored texture on g_q4 and verify PSNR >= 35 dB
    id<MTLBuffer> rb = [g_dev newBufferWithLength:bytes options:MTLResourceStorageModeShared];
    res_add(rb);
    res_commit();
    mtl_sub_begin();
    id<MTL4ComputeCommandEncoder> ce = blit();
    enc_b_copy_texture_buffer(ce, pk->tex, 0, 0, MTLOriginMake(0, 0, 0), MTLSizeMake(w, h, 1), rb, 0, w * 4u, bytes);
    mtl_sub_commit();
    mtl_wait(atomic_load(&g_fence), UINT64_MAX);

    const uint8_t *got = (const uint8_t *)rb.contents;
    double mse = 0.0;
    for (size_t i = 0; i < bytes; i++) {
        double d = (double)got[i] - (double)ref[i];
        mse += d * d;
    }
    mse /= (double)bytes;
    double psnr = mse > 0.0 ? 10.0 * log10((255.0 * 255.0) / mse) : 99.0;
    printf("  TexAneNet lossy readback PSNR = %.2f dB (alloc=%lu B vs raw=%zu B)\n", psnr, (unsigned long)pk->tex.allocatedSize, bytes);
    CHECK(psnr >= 35.0, "TexAneNet lossy readback PSNR >= 35 dB");

    // Lazy PixelFormatView upgrade path under MTL_DEBUG_LAYER=1
    mtl_sub_begin();
    id<MTLTexture> vw = pfv_cached_view(&t, pk->tex, MTLPixelFormatRGBA8Unorm);
    CHECK(vw != nil && vw.pixelFormat == MTLPixelFormatRGBA8Unorm, "pfv_cached_view lazily upgrades lossy TexAneNet texture for linear RGBA8Unorm view");
    mtl_sub_commit();
    mtl_wait(atomic_load(&g_fence), UINT64_MAX);

    free(ref);
    res_remove(rb);
    res_commit();
}

// 3. P1-4: Disjoint-pass transient 1x RT MTLHeapTypePlacement aliasing + MTLHeapTypeAutomatic makeAliasable
static void test_transient_rt_aliasing_and_scratch(void) {
    printf("--- 3. P1-4 Transient RT MTLHeap aliasing & makeAliasable soundness ---\n");
    MTLTextureDescriptor *sd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:256 height:256 mipmapped:NO];
    sd.storageMode = MTLStorageModePrivate;
    sd.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
    id<MTLTexture> sc = mtl_auto_scratch_tex(sd);
    CHECK(sc != nil && sc.heap != nil && sc.heap.type == MTLHeapTypeAutomatic, "mtl_auto_scratch_tex allocates from MTLHeapTypeAutomatic");
    ad_ent ae = {0};
    CHECK(ad_range_ex(sc, &ae, NULL, 0) == 1 && ae.aliased == 0, "ad_range_ex marks live non-aliasable automatic heap texture as aliased=0");
    mtl_auto_scratch_retire(sc);
    CHECK(ad_range_ex(sc, &ae, NULL, 0) == 1 && ae.aliased == 1 && ae.owner == (__bridge const void *)sc.heap, "ad_range_ex detects isAliasable after makeAliasable and sets aliased=1 + owner=heap");
    CHECK((resource_vis() & MTL4VisibilityOptionResourceAlias) != 0, "resource_vis includes MTL4VisibilityOptionResourceAlias when scratch/TRT heap exists");

    pool_t gpu_pool = {0};
    gpu_pool.magic = MAGIC('P', 'O', 'O', 'L');
    gpu_pool.mem = NULL;
    gpu_pool.size = 64u << 20;
    gpu_pool.flags = NVN_MEMORY_POOL_FLAGS_CPU_NO_ACCESS | NVN_MEMORY_POOL_FLAGS_GPU_CACHED;

    tex_t tA = {0}, tB = {0};
    tA.magic = MAGIC('T', 'E', 'X', 0); tA.serial = 9101; tA.pool = &gpu_pool; tA.off = 0;
    tA.d = (nvn_texdesc){.target = NVN_TEXTURE_TARGET_2D, .format = 0x25, .width = 1280, .height = 720, .depth = 1, .levels = 1, .samples = 1, .flags = NVN_TEXTURE_FLAGS_COMPRESSIBLE};
    mtl_tex_init(&tA);
    tB.magic = MAGIC('T', 'E', 'X', 0); tB.serial = 9102; tB.pool = &gpu_pool; tB.off = 16u << 20;
    tB.d = (nvn_texdesc){.target = NVN_TEXTURE_TARGET_2D, .format = 0x25, .width = 1280, .height = 720, .depth = 1, .levels = 1, .samples = 1, .flags = NVN_TEXTURE_FLAGS_COMPRESSIBLE};
    mtl_tex_init(&tB);

    mtl_sub_begin();
    id<MTLTexture> mtA = tex_mtl(&tA);
    id<MTLTexture> mtB = tex_mtl(&tB);
    mtl_sub_commit();
    mtl_drain();
    CHECK(mtA != nil && mtB != nil, "created two initial 1280x720 RGBA8 1x RTs");

    uint64_t p0 = g_trt_promoted, d0 = g_trt_demoted, s0 = g_trt_saved_bytes;
    for (uint64_t fr = 1; fr <= 5; fr++) {
        atomic_store(&g_cur_frame, fr);
        os_unfair_lock_lock(&g_trt_lk);
        g_trt_frame = fr; g_trt_pass_seq = 1;
        os_unfair_lock_unlock(&g_trt_lk);
        g_ls_attaching = 1; id<MTLTexture> curA = tex_mtl(&tA); g_ls_attaching = 0;
        mtA = trt_pass_attach(&tA, curA, MTLLoadActionClear, 1);

        os_unfair_lock_lock(&g_trt_lk);
        g_trt_pass_seq = 2;
        os_unfair_lock_unlock(&g_trt_lk);
        tu_stamp(mtA, 0);

        os_unfair_lock_lock(&g_trt_lk);
        g_trt_pass_seq = 3;
        os_unfair_lock_unlock(&g_trt_lk);
        g_ls_attaching = 1; id<MTLTexture> curB = tex_mtl(&tB); g_ls_attaching = 0;
        mtB = trt_pass_attach(&tB, curB, MTLLoadActionClear, 1);

        os_unfair_lock_lock(&g_trt_lk);
        g_trt_pass_seq = 4;
        os_unfair_lock_unlock(&g_trt_lk);
        tu_stamp(mtB, 0);
    }
    CHECK(g_trt_promoted >= p0 + 2, "both disjoint RTs promoted onto shared placement heap within 5 frames");
    CHECK(g_trt_saved_bytes > s0, "g_trt_saved_bytes recorded real aliased RT savings");
    CHECK(mtA.heap != nil && mtA.heap == mtB.heap, "disjoint RTs share the exact same MTLHeap");
    CHECK(mtA.heap.type == MTLHeapTypePlacement && mtA.heapOffset == 0 && mtB.heapOffset == 0, "both RTs are placed at offset 0 on MTLHeapTypePlacement");
    ad_ent aeA = {0};
    CHECK(ad_range_ex(mtA, &aeA, NULL, 1) == 1 && aeA.aliased == 1 && aeA.owner == (__bridge const void *)mtA.heap, "ad_range_ex emits ResourceAlias for shared TRT placement heap");

    // Frame 6: sudden MTLLoadActionLoad must instantly demote safely back to standalone Private texture
    atomic_store(&g_cur_frame, 6);
    os_unfair_lock_lock(&g_trt_lk);
    g_trt_frame = 6; g_trt_pass_seq = 1;
    os_unfair_lock_unlock(&g_trt_lk);
    id<MTLTexture> dem = trt_pass_attach(&tA, mtA, MTLLoadActionLoad, 1);
    CHECK(g_trt_demoted >= d0 + 1, "unexpected MTLLoadActionLoad triggers instant safe demotion");
    CHECK(dem != nil && dem != mtA && objc_getAssociatedObject(dem, &g_trt_owner_key) == nil, "demoted RT is a clean standalone Private texture without TRT owner tag");

    // Multi-serial (pool, off) aliasing regression (Xenoblade Switch 2 Edition pattern):
    // S_rt (identity swizzle, attached to SetRenderTargets, NOT in NVNtexturePool) shares (pool, off) with
    // S_samp != S_rt (swizzled (2, 3, 0, 1), registered in NVNtexturePool via mtl_reg_tex).
    tex_t tC_rt = {0}, tC_samp = {0}, tD_rt = {0}, tE_rt = {0};
    tC_rt.magic = MAGIC('T', 'E', 'X', 0); tC_rt.serial = 9103; tC_rt.pool = &gpu_pool; tC_rt.off = 32u << 20;
    tC_rt.d = (nvn_texdesc){.target = NVN_TEXTURE_TARGET_2D, .format = 0x25, .width = 848, .height = 480, .depth = 1, .levels = 1, .samples = 1, .flags = NVN_TEXTURE_FLAGS_COMPRESSIBLE};
    nvn_tex_layout(&tC_rt.d, &tC_rt.L); tC_rt.has_layout = 1;
    mtl_tex_init(&tC_rt);

    tC_samp = tC_rt;
    tC_samp.serial = 9104;
    tC_samp.set_swz = 1;
    tC_samp.swz = (uint16_t)(2 | (3 << 3) | (0 << 6) | (1 << 9));
    mtl_tex_init(&tC_samp);
    mtl_reg_tex(501, &tC_samp, NULL);

    tD_rt.magic = MAGIC('T', 'E', 'X', 0); tD_rt.serial = 9105; tD_rt.pool = &gpu_pool; tD_rt.off = 40u << 20;
    tD_rt.d = tC_rt.d; nvn_tex_layout(&tD_rt.d, &tD_rt.L); tD_rt.has_layout = 1;
    mtl_tex_init(&tD_rt);

    tE_rt.magic = MAGIC('T', 'E', 'X', 0); tE_rt.serial = 9106; tE_rt.pool = &gpu_pool; tE_rt.off = 48u << 20;
    tE_rt.d = tC_rt.d; nvn_tex_layout(&tE_rt.d, &tE_rt.L); tE_rt.has_layout = 1;
    mtl_tex_init(&tE_rt);

    mtl_sub_begin();
    id<MTLTexture> mtC_rt = tex_mtl(&tC_rt);
    id<MTLTexture> mtD_rt = tex_mtl(&tD_rt);
    id<MTLTexture> mtE_rt = tex_mtl(&tE_rt);
    mtl_sub_commit();
    mtl_drain();

    CHECK(ls_in_pool(tC_rt.serial) == 0, "ls_in_pool(S_rt) is 0 when only sibling serial S_samp is registered");
    CHECK(ls_tex_in_pool(&tC_rt) == 1, "ls_tex_in_pool(S_rt) detects sibling S_samp at same (pool, off)");
    CHECK(trt_eligible(&tC_rt, mtC_rt) == 0, "trt_eligible rejects RT whose (pool, off) has a pooled sibling serial");

    for (uint64_t fr = 10; fr <= 15; fr++) {
        atomic_store(&g_cur_frame, fr);
        mtl_sub_begin();
        // Pass 5: Clear tC_rt to green (0, 1, 0, 1) with NO tu_stamp afterwards (simulating g_treg shader read)
        os_unfair_lock_lock(&g_trt_lk); g_trt_frame = fr; g_trt_pass_seq = 5; os_unfair_lock_unlock(&g_trt_lk);
        g_ls_attaching = 1; id<MTLTexture> curC = tex_mtl(&tC_rt); g_ls_attaching = 0;
        mtC_rt = trt_pass_attach(&tC_rt, curC, MTLLoadActionClear, 1);
        MTL4RenderPassDescriptor *rpC = [MTL4RenderPassDescriptor new];
        rpC.colorAttachments[0].texture = mtC_rt;
        rpC.colorAttachments[0].loadAction = MTLLoadActionClear;
        rpC.colorAttachments[0].storeAction = MTLStoreActionStore;
        rpC.colorAttachments[0].clearColor = MTLClearColorMake(0.0, 1.0, 0.0, 1.0);
        res_commit();
        enc_r_end(enc_r_begin_frag(rpC));

        // Pass 6: Clear unpooled tD_rt to blue (0, 0, 1, 1) (disjoint from tB's [3, 4] on slot 0)
        os_unfair_lock_lock(&g_trt_lk); g_trt_pass_seq = 6; os_unfair_lock_unlock(&g_trt_lk);
        g_ls_attaching = 1; id<MTLTexture> curD = tex_mtl(&tD_rt); g_ls_attaching = 0;
        mtD_rt = trt_pass_attach(&tD_rt, curD, MTLLoadActionClear, 1);
        MTL4RenderPassDescriptor *rpD = [MTL4RenderPassDescriptor new];
        rpD.colorAttachments[0].texture = mtD_rt;
        rpD.colorAttachments[0].loadAction = MTLLoadActionClear;
        rpD.colorAttachments[0].storeAction = MTLStoreActionStore;
        rpD.colorAttachments[0].clearColor = MTLClearColorMake(0.0, 0.0, 1.0, 1.0);
        res_commit();
        enc_r_end(enc_r_begin_frag(rpD));

        // Pass 7: Clear unpooled tE_rt to blue (0, 0, 1, 1) (disjoint from tB [3, 4] and tD_rt [6, 6])
        os_unfair_lock_lock(&g_trt_lk); g_trt_pass_seq = 7; os_unfair_lock_unlock(&g_trt_lk);
        g_ls_attaching = 1; id<MTLTexture> curE = tex_mtl(&tE_rt); g_ls_attaching = 0;
        mtE_rt = trt_pass_attach(&tE_rt, curE, MTLLoadActionClear, 1);
        MTL4RenderPassDescriptor *rpE = [MTL4RenderPassDescriptor new];
        rpE.colorAttachments[0].texture = mtE_rt;
        rpE.colorAttachments[0].loadAction = MTLLoadActionClear;
        rpE.colorAttachments[0].storeAction = MTLStoreActionStore;
        rpE.colorAttachments[0].clearColor = MTLClearColorMake(0.0, 0.0, 1.0, 1.0);
        res_commit();
        enc_r_end(enc_r_begin_frag(rpE));
        mtl_sub_commit();
        mtl_wait(atomic_load(&g_fence), UINT64_MAX);
    }

    CHECK(mtD_rt.heap != nil && mtD_rt.heap == mtE_rt.heap && mtD_rt.heap.type == MTLHeapTypePlacement,
          "unpooled disjoint peers tD_rt and tE_rt still promote onto shared TRT placement heap");
    CHECK(objc_getAssociatedObject(mtC_rt, &g_trt_owner_key) == nil && mtC_rt.heap != mtD_rt.heap,
          "multi-serial pooled RT tC_rt is never promoted onto TRT placement heap");

    // Read back tC_samp's underlying storage on frame 15 and confirm green (0, 255, 0, 255), NOT blue!
    id<MTLBuffer> rbC = [g_dev newBufferWithLength:256 options:MTLResourceStorageModeShared];
    memset(rbC.contents, 0, 256);
    res_add(rbC);
    res_commit();
    mtl_sub_begin();
    id<MTLTexture> mtC_samp = tex_mtl(&tC_samp);
    id<MTLTexture> rawC = mtC_samp.parentTexture ? mtC_samp.parentTexture : mtC_samp;
    id<MTL4ComputeCommandEncoder> ceC = blit();
    enc_b_copy_texture_buffer(ceC, rawC, 0, 0, MTLOriginMake(0, 0, 0), MTLSizeMake(1, 1, 1), rbC, 0, 256, 256);
    mtl_sub_commit();
    mtl_wait(atomic_load(&g_fence), UINT64_MAX);
    const uint8_t *pxC = (const uint8_t *)rbC.contents;
    CHECK(rawC == mtC_rt && pxC[0] == 0 && pxC[1] == 255 && pxC[2] == 0 && pxC[3] == 255,
          "tC_samp shares intact green storage with tC_rt without TRT overwrite from tD_rt/tE_rt");
    res_remove(rbC);
    res_commit();

    // Case B: Late mtl_reg_tex registration of sibling serial S_samp at an already-promoted (pool, off)
    // must immediately demote tD_rt off g_trt_heaps and move g_alias to the standalone texture.
    tex_t tD_samp = tD_rt;
    tD_samp.serial = 9107;
    mtl_tex_init(&tD_samp);
    uint64_t dem_before = g_trt_demoted;
    mtl_reg_tex(502, &tD_samp, NULL);
    id<MTLTexture> afterD_rt = tex_mtl(&tD_rt);
    id<MTLTexture> afterD_samp = tex_mtl(&tD_samp);
    CHECK(g_trt_demoted >= dem_before + 1, "late mtl_reg_tex of sibling serial triggers immediate TRT demotion");
    CHECK(afterD_rt != nil && afterD_rt != mtD_rt && objc_getAssociatedObject(afterD_rt, &g_trt_owner_key) == nil,
          "demoted tD_rt is now a clean standalone texture off g_trt_heaps");
    CHECK(afterD_samp == afterD_rt, "trt_demote updated g_alias via tex_names_move so sibling tD_samp sees demoted texture");

    mtl_reg_tex(501, NULL, NULL);
    mtl_reg_tex(502, NULL, NULL);
}

// 4. P1-6: MTLIOCommandQueue direct NVMe-to-GPU streaming + TexAneNet disk slab
static void test_mtl_io_streaming_and_slab(void) {
    printf("--- 4. P1-6 MTLIOCommandQueue streaming & TexAneNet disk slab ---\n");
    const uint32_t w = 256, h = 256;
    const size_t bytes = (size_t)w * (size_t)h * 4u;   // 256 KiB
    uint8_t *pat = (uint8_t *)malloc(bytes);
    for (size_t i = 0; i < bytes; i++) pat[i] = (uint8_t)((i * 131u + (i >> 8) * 17u + 37u) & 0xffu);

    char path[] = "/tmp/nx18_w65_io_XXXXXX";
    int fd = mkstemp(path);
    CHECK(fd >= 0, "created temp streaming pattern file");
    ssize_t nw = write(fd, pat, bytes);
    close(fd);
    CHECK(nw == (ssize_t)bytes, "wrote 256 KiB test pattern");

    int slot = mtl_io_open_file(path, 0, 1);
    CHECK(slot >= 0, "mtl_io_open_file opened MTLIOFileHandle");

    id<MTLBuffer> priv_buf = [g_dev newBufferWithLength:bytes options:MTLResourceStorageModePrivate];
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:w height:h mipmapped:NO];
    td.storageMode = MTLStorageModePrivate;
    td.usage = MTLTextureUsageShaderRead;
    id<MTLTexture> priv_tex = [g_dev newTextureWithDescriptor:td];
    id<MTLBuffer> rb_buf = [g_dev newBufferWithLength:bytes options:MTLResourceStorageModeShared];
    id<MTLBuffer> rb_tex = [g_dev newBufferWithLength:bytes options:MTLResourceStorageModeShared];
    memset(rb_buf.contents, 0, bytes);
    memset(rb_tex.contents, 0, bytes);
    res_add(priv_buf); res_add(priv_tex); res_add(rb_buf); res_add(rb_tex);
    res_commit();

    uint64_t ev1 = 0, ev2 = 0;
    CHECK(mtl_io_load_buffer(slot, 0, priv_buf, 0, bytes, 1, &ev1) == 1, "mtl_io_load_buffer queued NVMe->Private MTLBuffer with g_q4 event wait");
    CHECK(mtl_io_load_texture(slot, 0, priv_tex, 0, 0, MTLSizeMake(w, h, 1), w * 4u, bytes, MTLOriginMake(0, 0, 0), 1, &ev2) == 1,
          "mtl_io_load_texture queued NVMe->Private MTLTexture with g_q4 event wait");
    CHECK(ev1 > 0 && ev2 > ev1, "MTLSharedEvent values advance monotonically");

    // Copy back on g_q4 WITHOUT CPU wait on ev1/ev2, proving GPU-queue [g_q4 waitForEvent:value:] ordering!
    mtl_sub_begin();
    id<MTL4ComputeCommandEncoder> ce = blit();
    enc_b_copy_buffer(ce, priv_buf, 0, rb_buf, 0, bytes);
    enc_b_copy_texture_buffer(ce, priv_tex, 0, 0, MTLOriginMake(0, 0, 0), MTLSizeMake(w, h, 1), rb_tex, 0, w * 4u, bytes);
    mtl_sub_commit();
    mtl_wait(atomic_load(&g_fence), UINT64_MAX);

    CHECK(memcmp(rb_buf.contents, pat, bytes) == 0, "MTLIOCommandQueue buffer load read back 100% byte-exact on g_q4");
    CHECK(memcmp(rb_tex.contents, pat, bytes) == 0, "MTLIOCommandQueue texture load read back 100% byte-exact on g_q4");

    // Persistent TexAneNet disk slab round-trip via MTLIOCommandQueue
    char slab_path[] = "/tmp/nx18_w65_slab_XXXXXX";
    int sfd = mkstemp(slab_path);
    close(sfd);
    tex_ane_slab_set_path(slab_path);
    const uint32_t sw = 128, sh = 128;
    const size_t sbytes = (size_t)sw * (size_t)sh * 4u;
    const uint64_t shash = UINT64_C(0x123456789abcdef0);
    CHECK(tex_ane_slab_put(shash, sw, sh, pat, sbytes) == 1, "tex_ane_slab_put appended 4 KiB-aligned RGBA8 payload");

    MTLTextureDescriptor *std = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm_sRGB width:sw height:sh mipmapped:NO];
    std.storageMode = MTLStorageModePrivate;
    std.usage = MTLTextureUsageShaderRead;
    id<MTLTexture> slab_tex = [g_dev newTextureWithDescriptor:std];
    id<MTLBuffer> rb_slab = [g_dev newBufferWithLength:sbytes options:MTLResourceStorageModeShared];
    memset(rb_slab.contents, 0, sbytes);
    res_add(slab_tex); res_add(rb_slab);
    res_commit();

    uint64_t h0 = atomic_load(&g_tex_ane_slab_hits);
    CHECK(tex_ane_slab_try_load(shash, sw, sh, slab_tex, 1, NULL) == 1, "tex_ane_slab_try_load streamed RGBA8 slab directly into Private MTLTexture");
    CHECK(atomic_load(&g_tex_ane_slab_hits) == h0 + 1, "g_tex_ane_slab_hits incremented");

    mtl_sub_begin();
    id<MTL4ComputeCommandEncoder> sce = blit();
    enc_b_copy_texture_buffer(sce, slab_tex, 0, 0, MTLOriginMake(0, 0, 0), MTLSizeMake(sw, sh, 1), rb_slab, 0, sw * 4u, sbytes);
    mtl_sub_commit();
    mtl_wait(atomic_load(&g_fence), UINT64_MAX);
    CHECK(memcmp(rb_slab.contents, pat, sbytes) == 0, "TexAneNet disk slab MTLIO reload read back 100% byte-exact");

    tex_ane_slab_set_path(NULL);
    unlink(slab_path);
    unlink(path);
    free(pat);
    res_remove(priv_buf); res_remove(priv_tex); res_remove(rb_buf); res_remove(rb_tex); res_remove(slab_tex); res_remove(rb_slab);
    res_commit();
}

int main(void) {
    @autoreleasepool {
        mtl_init();
        if (!g_dev) { fprintf(stderr, "No Metal device\n"); return 1; }
        size_t psz = 16u << 20;
        void *pmem = mmap(NULL, psz, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
        if (pmem == MAP_FAILED) { fprintf(stderr, "mmap failed\n"); return 1; }
        memset(pmem, 0, psz);
        pool_t pool = {0};
        pool.magic = MAGIC('P', 'O', 'O', 'L');
        pool.mem = (uint8_t *)pmem;
        pool.size = psz;
        pool.flags = NVN_MEMORY_POOL_FLAGS_CPU_UNCACHED | NVN_MEMORY_POOL_FLAGS_GPU_CACHED;
        mtl_pool_add(pmem, psz);

        test_gpu_owner_ledger();
        test_tex_ane_lossy_and_pfv(&pool);
        test_transient_rt_aliasing_and_scratch();
        test_mtl_io_streaming_and_slab();

        mtl_pool_retire(pmem, psz, 0);
        munmap(pmem, psz);
    }
    printf("\nPhase 1 Closeout Metal 4 test summary: %d/%d passed (%d failed)\n", checks - failed, checks, failed);
    return failed ? 1 : 0;
}
