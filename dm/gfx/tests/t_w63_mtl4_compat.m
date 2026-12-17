// Wave 63 Track 3 (W63-3) Metal 4 compatibility, memory reclamation, present diet, parallel rec, and NVN compat test.
// Exercises:
//  1. Closed-pass color & depth feedback snapshot invalidation (seedds/nxnative 54fa3f8, 87100a3, MIT)
//  2. Atomic integer sibling views on non-integer R32Float TextureBuffers (seedds/nxnative a9190a7, MIT)
//  3. Dual-source (SRC1) + MRT MTL_DEBUG_LAYER=1 pipeline guard (seedds/nxnative 5784993, MIT)
//  4. Pre-fragment relaxed alias-scope flushes with beforeStages:MTLStageAll (seedds/nxnative 94730dc, MIT)
//  5. Excess-footprint TRIM_FOOT dead-RT reclamation, g_gov_foot_wait_ns backoff, & lz_cow_clear_should dense bypass (W62-OOT-2 + W63-3)
//  6. Present CB Diet: cmaa2_mpp_aa_indirect staticThreadgroupMemoryLength <= 10448 B (<= 10.2 KiB) & raw UNORM flat-tile classify
//  7. Runtime tile-fetch coord:'frag_pix' parsing, mid-CB rec_pick_par_split_range adaptive 500/180 threshold, & weak SIMD hooks
#include "../nvn/nvn_mtl.m"
#include "t_mtl4.h"

void *front_metal_layer(void) { return NULL; }
module_t *module_of(const void *p) { (void)p; return NULL; }
module_t *g_mod; int g_nmod;
void svc_thread_dump(void) {}
uint64_t now_ns(void) { return bp_now(); }

static int checks, failed;
#define CHECK(c, label) do { checks++; if (!(c)) { failed++; fprintf(stderr, "FAIL: %s (line %d)\n", label, __LINE__); } else { printf("PASS: %s\n", label); } } while (0)

static uint64_t g_mock_foot_bytes;
static uint64_t mock_foot(void) { return g_mock_foot_bytes; }

static tex_t make_rt(pool_t *pool, uint64_t serial, int64_t off, int fmt, unsigned w, unsigned h) {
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
    return t;
}

static void test_closed_pass_feedback_invalidation(pool_t *pool, id<MTLLibrary> lib) {
    printf("--- 1. Closed-pass color & depth feedback snapshot invalidation ---\n");
    state_reset(); memset(&R, 0, sizeof R);
    mtl_sub_begin();

    tex_t crt = make_rt(pool, 963001, 0, NVN_FORMAT_RGBA8, 32, 32);
    tex_t drt = make_rt(pool, 963002, 1 << 20, NVN_FORMAT_DEPTH32F, 32, 32);
    id<MTLTexture> cmt = tex_mtl(&crt);
    id<MTLTexture> dmt = tex_mtl(&drt);
    CHECK(cmt != nil && dmt != nil, "color & depth targets created");

    // Take a color snapshot and verify it is live
    int fresh = 0;
    fb_cache_t *ce = fb_snap(crt.serial, 0, 0, cmt.pixelFormat, 32, 32, 1, &fresh);
    CHECK(ce != NULL && fresh && fb_live(ce), "color snapshot created and live");
    ce->att_ser = crt.serial;
    ce->src_base = (__bridge const void *)cmt;

    // Open a pass targeting crt + drt, record a real draw write (sd_draw sets wrote=1, wwhy=2/4), then close pass (sd_finish)
    NvProg *pr = [NvProg new];
    NvShader *vs = [NvShader new], *fs = [NvShader new];
    vs->fn = fn4_note(t4_fn(lib, @"v_tri"), lib, @"v_tri", nil);
    fs->fn = fn4_note(t4_fn(lib, @"f_col"), lib, @"f_col", nil);
    fs->rf.color_known = 1; fs->rf.color_mask = 1;
    pr->sh[0] = vs; pr->sh[1] = fs;
    R.has_rt = 1; R.rt.n = 1; R.rt.color[0] = &crt; R.rt.depth = &drt;
    S.chmask.mask = 0xffffffffu; S.ds.dt = 1; S.ds.dw = 1;

    // Register drt at tid=901 and take a depth snapshot via production fb_depth_snap()
    mtl_reg_tex(901, &drt, NULL);
    nvn_rbind db = {0};
    db.kind = NVN_RB_TEX; db.reg = 0; db.aid = 0; db.dtt = (uint8_t)MTLTextureType2D;
    g_fb_n = 0;
    int d_ok = fb_depth_snap(fs, &db, 901, drt.serial, 1);
    id<MTLTexture> ds1 = (d_ok && g_fb_n > 0) ? g_fb_use[0] : nil;
    fb_cache_t *de = NULL;
    for (int i = 0; i < 8; i++) if (g_fbc[i].snap == ds1) { de = &g_fbc[i]; break; }
    CHECK(ds1 != nil && de != NULL && fb_live(de) && de->att_ser == drt.serial && de->src_base == (__bridge const void *)dmt,
          "depth snapshot created, live, and stamped with att_ser/src_base after rp_flush + copy");

    // Open pass, note a draw write on color + depth via clr_note (sets t->wrote=1, t->wwhy=2), then close pass via rp_end -> sd_finish
    R.clear_c[0] = 1; R.cc[0] = MTLClearColorMake(0.25, 0.5, 0.75, 1.0);
    R.clear_d = 1; R.cd = 0.5;
    CHECK(rp_begin() != nil, "render pass opens on crt + drt");
    clr_note(0, 1, 0);
    rp_end();
    CHECK(!fb_live(ce), "sd_finish invalidated closed-pass color snapshot");
    CHECK(!fb_live(de), "sd_finish invalidated closed-pass depth snapshot");

    // Verify direct write invalidation via fb_snap_inval_att (used by clear_tex / copy_b2t / copy_t2t / OP_CLEAR_COLOR)
    fb_cache_t *ce2 = fb_snap(crt.serial, 0, 0, cmt.pixelFormat, 32, 32, 1, &fresh);
    ce2->att_ser = crt.serial; ce2->src_base = (__bridge const void *)cmt;
    CHECK(fb_live(ce2), "fresh color snapshot live before direct write");
    fb_snap_inval_att(crt.serial, cmt);
    CHECK(!fb_live(ce2), "direct color-write invalidates cached snapshot");

    // Verify fb_depth_snap takes a fresh copy and re-stamps bar/sub after invalidation
    g_fb_n = 0;
    int d_ok2 = fb_depth_snap(fs, &db, 901, drt.serial, 1);
    id<MTLTexture> ds2 = (d_ok2 && g_fb_n > 0) ? g_fb_use[0] : nil;
    fb_cache_t *de2 = NULL;
    for (int i = 0; i < 8; i++) if (g_fbc[i].snap == ds2) { de2 = &g_fbc[i]; break; }
    CHECK(ds2 != nil && de2 != NULL && fb_live(de2) && de2->bar == g_fb_bar && de2->sub == g_sub_serial,
          "fb_depth_snap re-stamps bar/sub after invalidation");

    CHECK(mtl_wait(mtl_sub_commit(), 5000000000ull) && !mtl_last_commit_error(), "feedback invalidation submission completed cleanly");
    mtl_tex_release(&crt); mtl_tex_release(&drt);
}

static void test_atomic_r32f_tbuf_sibling(pool_t *pool, id<MTLLibrary> lib) {
    printf("--- 2. R32Float atomic TextureBuffer zero-copy sibling view ---\n");
    uint32_t *words = (uint32_t *)(pool->mem + (2 << 20));
    words[0] = 0x3f800000u; // 1.0f bit pattern
    words[1] = 0x40000000u; // 2.0f bit pattern

    tex_t bt = {0};
    bt.magic = MAGIC('T', 'E', 'X', 0);
    bt.pool = pool;
    bt.off = 2 << 20;
    bt.mem = pool->mem + bt.off;
    bt.serial = 963050;
    bt.d.target = NVN_TEXTURE_TARGET_BUFFER;
    bt.d.width = 16; bt.d.height = 1; bt.d.depth = 1;
    bt.d.levels = 1; bt.d.samples = 1;
    bt.d.format = NVN_FORMAT_R32F;
    bt.d.flags = NVN_TEXTURE_FLAGS_IMAGE;

    id<MTLTexture> base = tex_mtl(&bt);
    CHECK(base != nil && base.textureType == MTLTextureTypeTextureBuffer && base.pixelFormat == MTLPixelFormatR32Float,
          "R32Float TextureBuffer created via production tex_mtl()");
    int tid = 900;
    mtl_reg_image(tid, &bt, NULL);

    nvn_rbind b = {0};
    b.kind = NVN_RB_IMG;
    b.dtt = (uint8_t)MTLTextureTypeTextureBuffer;
    b.dpf = NVN_DPF_UINT;
    b.atom = 1;
    uint64_t rid = 0; int real = 0;
    os_unfair_lock_lock(&g_rmu);
    id<MTLTexture> sib = img_binding(tid, &b, &rid, &real);
    os_unfair_lock_unlock(&g_rmu);
    CHECK(real && sib != nil && sib != base, "img_binding created atomic sibling view for R32Float TextureBuffer");
    CHECK(sib.textureType == MTLTextureTypeTextureBuffer && sib.pixelFormat == MTLPixelFormatR32Uint,
          "sibling view is TextureBuffer R32Uint");
    CHECK(tex_atomic_capable(sib), "sibling view has MTLTextureUsageShaderAtomic");
    CHECK(sib.buffer == base.buffer && sib.bufferOffset == base.bufferOffset && sib.width == base.width,
          "sibling view is zero-copy alias on same MTLBuffer");
    CHECK(tbuf_lead(tid, sib) == tbuf_lead(tid, base), "tbuf_lead maps sibling view and base TextureBuffer to same canonical lead");

    // Verify second call hits cached sibling
    uint64_t rid2 = 0; int real2 = 0;
    os_unfair_lock_lock(&g_rmu);
    id<MTLTexture> sib2 = img_binding(tid, &b, &rid2, &real2);
    os_unfair_lock_unlock(&g_rmu);
    CHECK(sib2 == sib && rid2 == rid && rid != 0, "second img_binding reuses cached atomic sibling view");

    // Dispatch a real Metal 4 compute shader executing atomic_fetch_add on the sibling view under MTL_DEBUG_LAYER=1
    NSError *err = nil;
    id<MTLFunction> fn = t4_fn(lib, @"c_tbuf_atom");
    CHECK(fn != nil, "atomic TextureBuffer compute kernel loaded");
    id<MTLComputePipelineState> cps = t4_cps(fn, &err);
    CHECK(cps != nil, "atomic TextureBuffer compute pipeline compiled");
    if (cps && sib) {
        MTL4ArgumentTableDescriptor *atd = [MTL4ArgumentTableDescriptor new];
        atd.maxBufferBindCount = 4; atd.maxTextureBindCount = 4;
        id<MTL4ArgumentTable> at = [g_dev newArgumentTableWithDescriptor:atd error:&err];
        T4 *cb = t4_begin();
        id<MTL4ComputeCommandEncoder> ce = t4_copy(cb);
        t4_use(cb, sib); t4_use(cb, sib.buffer);
        [ce setComputePipelineState:cps];
        [at setTexture:sib.gpuResourceID atIndex:0];
        [ce setArgumentTable:at];
        [ce dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
        t4_end(cb, ce);
        t4_wait(cb);
        CHECK(cb->status == MTLCommandBufferStatusCompleted, "atomic TextureBuffer compute dispatch completed under MTL_DEBUG_LAYER=1");
        CHECK(words[0] == 0x3f800001u, "atomic_fetch_add on R32Uint sibling mutated backing R32Float buffer in place");
    }

    mtl_tex_release(&bt);
}

static void test_src1_mrt_guard(id<MTLLibrary> lib) {
    printf("--- 3. Dual-source (SRC1) + MRT guard ---\n");
    NvShader *vs = [NvShader new], *fs = [NvShader new];
    vs->fn = fn4_note(t4_fn(lib, @"v_tri"), lib, @"v_tri", nil);
    fs->fn = fn4_note(t4_fn(lib, @"f_mrt"), lib, @"f_mrt", nil);
    fs->fn_d = fn4_note(t4_fn(lib, @"f_dual"), lib, @"f_dual", nil);
    fs->rf.color_known = 1; fs->rf.color_mask = 3;

    // Case A: SRC1 on target 0 + target 1 active with writeMask=None (dual-source entry point)
    pso_key k = {0};
    k.samples = 1; k.chmask = 0xffu; k.blend_en = 3;
    k.cfmt[0] = MTLPixelFormatRGBA16Float; k.cfmt[1] = MTLPixelFormatRGBA16Float;
    k.blend[0] = (blend_st){.src_rgb = NVN_BLEND_FUNC_SRC1_COLOR, .dst_rgb = NVN_BLEND_FUNC_ONE_MINUS_SRC1_COLOR,
                            .src_a = NVN_BLEND_FUNC_ONE, .dst_a = NVN_BLEND_FUNC_ZERO, .eq_rgb = 1, .eq_a = 1};
    k.blend[1] = (blend_st){.src_rgb = NVN_BLEND_FUNC_SRC1_ALPHA, .dst_rgb = NVN_BLEND_FUNC_ONE_MINUS_SRC1_ALPHA,
                            .src_a = NVN_BLEND_FUNC_ONE, .dst_a = NVN_BLEND_FUNC_ZERO, .eq_rgb = 1, .eq_a = 1};
    MTLRenderPipelineDescriptor *d = pso_desc(&k, vs, fs, nil, 0);
    CHECK(pso_desc_has_src1_mrt(d), "pso_desc_has_src1_mrt detects SRC1 on target 0 with MRT target 1 format set");
    MTLRenderPipelineDescriptor *gd = pso_desc_guard_src1_mrt(d);
    CHECK(!pso_desc_has_src1_mrt(gd), "pso_desc_guard_src1_mrt clears SRC1+MRT hazard");
    CHECK(gd.colorAttachments[1].pixelFormat == MTLPixelFormatRGBA16Float &&
          gd.colorAttachments[0].sourceRGBBlendFactor == MTLBlendFactorZero &&
          gd.colorAttachments[0].destinationRGBBlendFactor == MTLBlendFactorOne,
          "MRT target 1 format preserved for framebuffer validation while SRC1 is folded on target 0");

    // Case B: PSO_WHOLE build under MTL_DEBUG_LAYER=1 (must not SIGABRT in validateWithDevice:5101)
    d.label = PSO_WHOLE;
    NSError *err = nil;
    id<MTLRenderPipelineState> ps_whole = pso_build(d, 0, &err);
    CHECK(ps_whole != nil, "PSO_WHOLE with SRC1+MRT builds cleanly under MTL_DEBUG_LAYER=1");

    // Case C: Mesh (!vs) pipeline descriptor path in pso_desc
    MTLRenderPipelineDescriptor *dm = pso_desc(&k, nil, fs, nil, 0);
    CHECK(!pso_desc_has_src1_mrt(dm), "mesh (!vs) pso_desc automatically guards SRC1+MRT");

    // Case D: Target 1 actively written + SRC1 on target 0 -> folds SRC1 on target 0 so both MRT targets stay active
    MTLRenderPipelineDescriptor *d2 = [d copy];
    d2.colorAttachments[1].pixelFormat = MTLPixelFormatRGBA16Float;
    d2.colorAttachments[1].writeMask = MTLColorWriteMaskAll;
    d2.colorAttachments[1].blendingEnabled = YES;
    d2.colorAttachments[1].sourceRGBBlendFactor = MTLBlendFactorSource1Color;
    d2.colorAttachments[1].destinationRGBBlendFactor = MTLBlendFactorOneMinusSource1Color;
    MTLRenderPipelineDescriptor *gd2 = pso_desc_guard_src1_mrt(d2);
    CHECK(!pso_desc_has_src1_mrt(gd2), "actively-written MRT target 1 + SRC1 guarded cleanly");
    CHECK(gd2.colorAttachments[0].sourceRGBBlendFactor == MTLBlendFactorZero &&
          gd2.colorAttachments[0].destinationRGBBlendFactor == MTLBlendFactorOne &&
          gd2.colorAttachments[1].sourceRGBBlendFactor == MTLBlendFactorZero &&
          gd2.colorAttachments[1].pixelFormat == MTLPixelFormatRGBA16Float,
          "active MRT folds SRC1 factors on target 0 and target >= 1 while preserving MRT target 1");

    // Case E: Execute ps_whole in an MRT render pass under MTL_DEBUG_LAYER=1
    if (ps_whole) {
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float width:4 height:4 mipmapped:NO];
        td.usage = MTLTextureUsageRenderTarget; td.storageMode = MTLStorageModePrivate;
        id<MTLTexture> c0 = [g_dev newTextureWithDescriptor:td], c1 = [g_dev newTextureWithDescriptor:td];
        MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
        rp.colorAttachments[0].texture = c0; rp.colorAttachments[0].loadAction = MTLLoadActionClear; rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        rp.colorAttachments[1].texture = c1; rp.colorAttachments[1].loadAction = MTLLoadActionClear; rp.colorAttachments[1].storeAction = MTLStoreActionStore;
        T4 *cb = t4_begin();
        id<MTL4RenderCommandEncoder> e = t4_pass(cb, rp);
        [e setRenderPipelineState:t4_keep(cb, ps_whole)];
        [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        t4_end(cb, e);
        t4_wait(cb);
        CHECK(cb->status == MTLCommandBufferStatusCompleted, "SRC1-guarded PSO_WHOLE draws cleanly in 2-target MRT pass under MTL_DEBUG_LAYER=1");
    }
}

static void test_pre_fragment_alias_scope_flush(void) {
    printf("--- 4. Pre-fragment relaxed alias-scope flushes ---\n");
    NvShader *vs = [NvShader new];
    vs->rf.nb = 1;
    vs->rf.b[0] = (nvn_rbind){.kind = NVN_RB_TEXU, .reg = 0, .rw = 0};
    uint8_t lw = 0, lbl = 0, ad_fl = 0;
    ad_sh_scan(vs, 0, &lw, &lbl, &ad_fl);
    CHECK(lbl == 1, "ad_sh_scan flags bindless texture reads on pre-fragment vertex stage");

    NvShader *vs_sb = [NvShader new];
    vs_sb->rf.nb = 1;
    vs_sb->rf.b[0] = (nvn_rbind){.kind = NVN_RB_SBUFP, .reg = 0, .rw = 0};
    lw = lbl = ad_fl = 0;
    ad_sh_scan(vs_sb, 0, &lw, &lbl, &ad_fl);
    CHECK((ad_fl & 0x20) != 0, "ad_sh_scan flags buffer-alias reads on pre-fragment vertex stage");

    // Verify ad_draw emits RO_BAR_QUEUE with beforeStages:MTLStageAll when MTL4VisibilityOptionResourceAlias is set
    unsigned saved_ih = atomic_load(&g_image_heap_n);
    atomic_store(&g_image_heap_n, saved_ih + 1); // ensures resource_vis() includes MTL4VisibilityOptionResourceAlias
    NvProg *pr = [NvProg new];
    pr->sh[0] = vs; pr->sh[1] = nil; // vertex-only bindless read (pre-fragment)
    S.rast_discard = 0;
    rec_blk *saved_cur = g_rb_cur;
    rec_blk *blk = rec_blk_new();
    g_rb_cur = blk;
    id<MTL4RenderCommandEncoder> saved_enc = g_enc;
    id saved_rec_enc = g_rec_enc_cur;
    id fake_enc = [NSObject new];
    g_rec_enc_cur = fake_enc;
    g_enc = (id<MTL4RenderCommandEncoder>)fake_enc;
    g_ad_relaxed = 1;
    g_ad_flushed = 0;
    g_ad_all = 1; g_ad_buf_only = 0; g_ad_all_stages = MTLStageFragment; g_ad_all_alias = 1; g_ad_n = 0;
    ad_draw(pr);
    g_ad_relaxed = 0;
    g_enc = saved_enc;
    g_rec_enc_cur = saved_rec_enc;
    g_rb_cur = saved_cur;
    atomic_store(&g_image_heap_n, saved_ih);

    CHECK(blk->n >= 1 && blk->r[0].op == RO_BAR_QUEUE, "ad_draw recorded RO_BAR_QUEUE for pre-fragment bindless alias flush");
    CHECK(blk->n >= 1 && (blk->r[0].a[2] & MTL4VisibilityOptionResourceAlias) != 0, "RO_BAR_QUEUE carries MTL4VisibilityOptionResourceAlias");
    CHECK(blk->n >= 1 && blk->r[0].a[1] == MTLStageAll, "RO_BAR_QUEUE uses beforeStages:MTLStageAll for relaxed alias-scope visibility");
    free(blk);
}

static void test_excess_footprint_and_w62_oot2(pool_t *pool) {
    printf("--- 5. Excess-footprint TRIM_FOOT reclamation & W62-OOT-2 guards ---\n");
    int64_t saved_mb = g_tidle_foot_mb;
    uint64_t (*saved_tu_foot)(void) = g_tu_foot;
    uint64_t (*saved_tidle_foot)(void) = g_tidle_foot;

    g_tidle_foot_mb = 0;
    CHECK(!foot_excess_now(4096ull << 20), "foot_excess_now returns 0 when fcap == 0 (desktop / unit tests)");
    g_tidle_foot_mb = 512;
    CHECK(!foot_excess_now(895ull << 20), "foot_excess_now returns 0 below fcap + 384 MiB");
    CHECK(foot_excess_now(896ull << 20), "foot_excess_now returns 1 at fcap + 384 MiB");

    // Test g_gov_foot_wait_ns exponential backoff: 5s -> 10s -> 20s -> 40s -> 60s -> reset 5s
    atomic_store(&g_gov_foot_wait_ns, GOV_FOOT_BASE_NS);
    tidle_trim_done(0);
    CHECK(atomic_load(&g_gov_foot_wait_ns) == 10000000000ull, "g_gov_foot_wait_ns backs off 5s -> 10s on < 32 MB freed");
    tidle_trim_done(16ull << 20);
    CHECK(atomic_load(&g_gov_foot_wait_ns) == 20000000000ull, "g_gov_foot_wait_ns backs off 10s -> 20s on < 32 MB freed");
    tidle_trim_done(31ull << 20);
    CHECK(atomic_load(&g_gov_foot_wait_ns) == 40000000000ull, "g_gov_foot_wait_ns backs off 20s -> 40s on < 32 MB freed");
    tidle_trim_done(0);
    CHECK(atomic_load(&g_gov_foot_wait_ns) == 60000000000ull, "g_gov_foot_wait_ns caps backoff at 60s");
    tidle_trim_done(32ull << 20);
    CHECK(atomic_load(&g_gov_foot_wait_ns) == 5000000000ull, "g_gov_foot_wait_ns resets to 5s when >= 32 MB freed");

    // Test excess-footprint TRIM_FOOT bounded dead-RT pass + immediate drop (not recycled into g_rh)
    // Use g_tidle_foot_mb = 1 so real mem_footprint() (~400+ MB) triggers foot_excess_now(fp0) == 1
    g_tidle_foot_mb = 1;
    g_mock_foot_bytes = 1024ull << 20;
    g_tu_foot = mock_foot;
    g_tidle_foot = mock_foot;
    g_tu_manual = 1;
    g_tu_now = 100;
    pool_t rt_pool = {.magic = MAGIC('P', 'O', 'O', 'L'), .flags = NVN_MEMORY_POOL_FLAGS_CPU_NO_ACCESS | NVN_MEMORY_POOL_FLAGS_GPU_CACHED | NVN_MEMORY_POOL_FLAGS_COMPRESSIBLE, .mem = pool->mem, .size = pool->size};
    tex_t dead1 = make_rt(&rt_pool, 963101, 4 << 20, NVN_FORMAT_RGBA8, 256, 256);
    dead1.d.samples = 0; dead1.d.flags = NVN_TEXTURE_FLAGS_COMPRESSIBLE; nvn_tex_layout(&dead1.d, &dead1.L); mtl_tex_init(&dead1);
    tex_t over1 = make_rt(&rt_pool, 963102, 4 << 20, NVN_FORMAT_R32F, 256, 256);
    over1.d.samples = 0; over1.d.flags = NVN_TEXTURE_FLAGS_COMPRESSIBLE; nvn_tex_layout(&over1.d, &over1.L); mtl_tex_init(&over1);
    @autoreleasepool {
        id<MTLTexture> t1 = tex_mtl(&dead1);
        tu_wrote(t1);
        g_tu_now = 101;
        id<MTLTexture> t2 = tex_mtl(&over1);
        tu_wrote(t2);
    }
    for (int f = 0; f <= ALIAS_IDLE + 1; f++) {
        g_tu_now += 10;
        uint64_t fr = atomic_fetch_add(&g_cur_frame, 1) + 1;
        tu_frame_note(fr, g_tu_now);
        mtl_sub_begin(); mtl_wait(mtl_sub_commit(), 5000000000ull);
    }
    g_tu_now += 100;
    uint64_t rh_n0 = g_rh_n;
    (void)mtl_trim_at(TRIM_FOOT, g_fence);
    CHECK(tex_get(dead1.serial) == nil, "excess-footprint TRIM_FOOT reclaims dead RT");
    CHECK(g_rh_n <= rh_n0, "excess-footprint TRIM_FOOT drops dead RT heap instead of growing g_rh");
    mtl_tex_release(&dead1); mtl_tex_release(&over1);

    // Test lz_cow_clear_should dense bypass on shadow atlas (4096x4096)
    NvLazy *z = [NvLazy new];
    z->w = 4096; z->h = 4096; z->pf = MTLPixelFormatDepth32Float;
    z->nx = 32; z->ny = 32; z->tw = 128; z->th = 128; z->bytes = 64ull << 20;
    z->cow_n = 1024;
    CHECK(lz_cow_clear_should(z) == 1, "lz_cow_clear_should returns 1 on COW-backed texture before dense note");
    lz_cow_dense_note(4096, 4096, MTLPixelFormatDepth32Float);
    CHECK(lz_cow_clear_should(z) == 0, "lz_cow_clear_should bypasses lazy CoW after dense shadow atlas noted");

    // Restore globals
    g_tidle_foot_mb = saved_mb;
    g_tu_foot = saved_tu_foot;
    g_tidle_foot = saved_tidle_foot;
}

static void test_present_cb_diet(void) {
    printf("--- 6. Present CB Diet: cmaa2_mpp_aa_indirect TG SRAM <= 10448 B & UNORM classify ---\n");
    NSError *err = nil;
    id<MTLLibrary> cmaa_lib = host_msl_lib(g_dev, "cmaa2", &err);
    CHECK(cmaa_lib != nil, "host_msl cmaa2 library loaded");
    if (!cmaa_lib) return;

    MTLFunctionConstantValues *cv_ind = [MTLFunctionConstantValues new];
    bool c_false = false, sh_false = false;
    [cv_ind setConstantValue:&c_false type:MTLDataTypeBool atIndex:0];
    [cv_ind setConstantValue:&sh_false type:MTLDataTypeBool atIndex:1];
    id<MTLComputePipelineState> p_ind = host_cps_simd(cmaa_lib, @"cmaa2_mpp_aa_indirect", cv_ind, &err);
    CHECK(p_ind != nil, "cmaa2_mpp_aa_indirect pipeline compiled");
    if (p_ind) {
        NSUInteger tg_bytes = p_ind.staticThreadgroupMemoryLength;
        printf("  cmaa2_mpp_aa_indirect staticThreadgroupMemoryLength = %lu bytes (limit 10448)\n", (unsigned long)tg_bytes);
        CHECK(tg_bytes <= 10448, "cmaa2_mpp_aa_indirect staticThreadgroupMemoryLength <= 10448 B (<= 10.2 KiB)");
    }

    // Verify cmaa2_mpp_classify copies a flat constant UNORM tile bit-exact (no sRGB round-trip error)
    MTLFunctionConstantValues *cv_cls = [MTLFunctionConstantValues new];
    [cv_cls setConstantValue:&c_false type:MTLDataTypeBool atIndex:0];
    id<MTLComputePipelineState> p_cls = host_cps_simd(cmaa_lib, @"cmaa2_mpp_classify", cv_cls, &err);
    CHECK(p_cls != nil, "cmaa2_mpp_classify pipeline compiled");
    if (p_cls) {
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:16 height:16 mipmapped:NO];
        td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        td.storageMode = MTLStorageModeShared;
        id<MTLTexture> src = [g_dev newTextureWithDescriptor:td], dst = [g_dev newTextureWithDescriptor:td];
        uint8_t px[16 * 16 * 4];
        for (int i = 0; i < 16 * 16; i++) { px[i*4+0] = 73; px[i*4+1] = 127; px[i*4+2] = 211; px[i*4+3] = 255; }
        [src replaceRegion:MTLRegionMake2D(0, 0, 16, 16) mipmapLevel:0 withBytes:px bytesPerRow:64];
        id<MTLBuffer> tiles = [g_dev newBufferWithLength:64 options:MTLResourceStorageModeShared];
        id<MTLBuffer> disp = [g_dev newBufferWithLength:64 options:MTLResourceStorageModeShared];
        memset(disp.contents, 0, 64);
        struct { uint32_t ox, oy, sx, sy, px, py, r0, r1; } p = {0, 0, 16, 16, 0, 0, 0, 0};
        id<MTLBuffer> cb_arg = [g_dev newBufferWithBytes:&p length:sizeof p options:MTLResourceStorageModeShared];
        MTL4ArgumentTableDescriptor *atd = [MTL4ArgumentTableDescriptor new];
        atd.maxBufferBindCount = 4; atd.maxTextureBindCount = 4;
        id<MTL4ArgumentTable> at = [g_dev newArgumentTableWithDescriptor:atd error:&err];

        T4 *cb = t4_begin();
        id<MTL4ComputeCommandEncoder> ce = t4_copy(cb);
        t4_use(cb, src); t4_use(cb, dst); t4_use(cb, tiles); t4_use(cb, disp); t4_use(cb, cb_arg);
        [ce setComputePipelineState:p_cls];
        [at setTexture:src.gpuResourceID atIndex:0];
        [at setTexture:dst.gpuResourceID atIndex:1];
        [at setAddress:cb_arg.gpuAddress atIndex:0];
        [at setAddress:disp.gpuAddress atIndex:1];
        [at setAddress:tiles.gpuAddress atIndex:2];
        [ce setArgumentTable:at];
        [ce dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(128, 1, 1)];
        t4_end(cb, ce);
        t4_wait(cb);
        uint8_t out[16 * 16 * 4] = {0};
        [dst getBytes:out bytesPerRow:64 fromRegion:MTLRegionMake2D(0, 0, 16, 16) mipmapLevel:0];
        uint32_t *disp_u = (uint32_t *)disp.contents;
        CHECK(cb->status == MTLCommandBufferStatusCompleted && disp_u[0] == 0 && memcmp(px, out, sizeof px) == 0,
              "cmaa2_mpp_classify skips flat tiles (0 active) and copies raw UNORM pixels bit-exact");
    }
}

static void test_frag_pix_parallel_rec_and_weak_hooks(void) {
    printf("--- 7. coord:'frag_pix', mid-CB parallel rec threshold, & weak SIMD hooks ---\n");
    NSDictionary *j = @{
        @"route": @"B",
        @"bindings": @[],
        @"fetch": @{@"calls": @[@{@"fc": @0, @"tex_reg": @0, @"tiled": @1, @"coord": @"frag_pix"}]}
    };
    nvn_refl rf = {0};
    char errbuf[256] = {0};
    int rc = nvn_refl_from_json(j, &rf, errbuf, sizeof errbuf);
    CHECK(rc == 0 && (rf.fc_fpix & 1u) != 0 && (rf.fc_tiled & 1u) != 0 && rf.nfc == 1 && rf.fc && rf.fc->fc_locn[0] == 0xfd,
          "nvn_refl_from_json parses coord:'frag_pix' + tiled:1 into fc_fpix and locn=0xfd");
    nvn_refl_free(&rf);

    // Mid-CB parallel rec_t adaptive 500/180 split check across two 260-draw passes (520 total draws)
    enum { P1 = 260, P2 = 260 };
    rec_t ops[P1 + P2 + 8];
    const rec_t *ptrs[P1 + P2 + 8];
    int n = 0;
    memset(ops, 0, sizeof ops);
    ops[n].op = RO_RE_BEGIN; ptrs[n] = &ops[n]; n++;
    for (int i = 0; i < P1; i++) { ops[n].op = RO_R_DRAW; ptrs[n] = &ops[n]; n++; }
    ops[n].op = RO_END; ptrs[n] = &ops[n]; n++;
    int pass2_start = n;
    ops[n].op = RO_RE_BEGIN; ptrs[n] = &ops[n]; n++;
    for (int i = 0; i < P2; i++) { ops[n].op = RO_R_DRAW; ptrs[n] = &ops[n]; n++; }
    ops[n].op = RO_END; ptrs[n] = &ops[n]; n++;
    int cb_end = n;
    ops[n].op = RO_CB_END; ptrs[n] = &ops[n]; n++;
    ops[n].op = RO_COMMIT; ptrs[n] = &ops[n]; n++;

    int saved_depth = g_rec_sub_depth;
    g_rec_sub_depth = 0;
    int split_idx = -1, tot_d = 0, s0_d = 0, s1_d = 0;
    int picked = rec_pick_par_split_range(ptrs, 0, cb_end, &split_idx, &tot_d, &s0_d, &s1_d);
    g_rec_sub_depth = saved_depth;
    CHECK(picked == 1 && split_idx == pass2_start && tot_d == P1 + P2 && s0_d == P1 && s1_d == P2,
          "rec_pick_par_split_range splits 520-draw mid-CB 2-pass span at adaptive 500/180 threshold");

    // Weak SIMD hooks & VRR cadence hook linkability (both standalone unlinked and merged strong-linked)
    uint8_t dummy_src[64] = {1,2,3,255, 4,5,6,255, 7,8,9,255, 10,11,12,255}, dummy_dst[64] = {0};
    int vc_r = dm_fast_vconv_fill_try ? dm_fast_vconv_fill_try(dummy_dst, dummy_src, 4, 16, 16, 0) : 0;
    CHECK(vc_r == 0, "weak dm_fast_vconv_fill_try links and returns 0 on unknown fmt 0");
    int rgb_ok = !dm_fast_rgba4_to_rgb3_try || (dm_fast_rgba4_to_rgb3_try(dummy_dst, dummy_src, 4, 1) == 1 && dummy_dst[0] == 1 && dummy_dst[2] == 3 && dummy_dst[3] == 4 && dummy_dst[11] == 12);
    CHECK(rgb_ok, "weak dm_fast_rgba4_to_rgb3_try links and packs 4->3 RGB cleanly");
    int vrr_r = nvn_gov_vrr_cadence_ok ? nvn_gov_vrr_cadence_ok() : 1;
    CHECK(vrr_r == 0 || vrr_r == 1, "weak nvn_gov_vrr_cadence_ok links and returns valid bool");
}

int main(void) { @autoreleasepool {
    setvbuf(stdout, NULL, _IONBF, 0);
    mtl_init();

    NSError *err = nil;
    NSString *src = @"#include <metal_stdlib>\nusing namespace metal;\n"
        "vertex float4 v_tri(uint i [[vertex_id]]) { return float4(i == 1 ? 3.0 : -1.0, i == 2 ? 3.0 : -1.0, 0.5, 1.0); }\n"
        "fragment float4 f_col() { return float4(0.25, 0.5, 0.75, 1.0); }\n"
        "struct DualO { float4 a [[color(0)]]; float4 b [[color(0), index(1)]]; };\n"
        "fragment DualO f_dual() { return {float4(0.25, 0.5, 0.75, 1.0), float4(0.5, 0.5, 0.5, 1.0)}; }\n"
        "struct MrtO { float4 a [[color(0)]]; float4 b [[color(1)]]; };\n"
        "fragment MrtO f_mrt() { return {float4(0.25, 0.5, 0.75, 1.0), float4(0.1, 0.2, 0.3, 1.0)}; }\n"
        "kernel void c_tbuf_atom(texture_buffer<uint, access::read_write> tb [[texture(0)]]) {\n"
        "    tb.atomic_fetch_add(0u, uint4(1u, 0u, 0u, 0u));\n"
        "}\n";
    MTLCompileOptions *opt = [MTLCompileOptions new];
    opt.languageVersion = MTLLanguageVersion3_2;
    id<MTLLibrary> lib = t4_lib(src, opt, &err);
    if (!lib) fprintf(stderr, "shader err: %s\n", err.localizedDescription.UTF8String);
    CHECK(lib != nil, "test Metal shader library compiled");
    if (!lib) return 1;

    size_t plen = 16u << 20;
    uint8_t *mem = mmap(NULL, plen, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
    CHECK(mem != MAP_FAILED, "test memory pool mmap succeeded");
    pool_t pool = {.magic = MAGIC('P', 'O', 'O', 'L'), .flags = NVN_MEMORY_POOL_FLAGS_CPU_CACHED | NVN_MEMORY_POOL_FLAGS_GPU_CACHED, .mem = mem, .size = plen};
    mtl_pool_add(mem, plen);

    test_closed_pass_feedback_invalidation(&pool, lib);
    test_atomic_r32f_tbuf_sibling(&pool, lib);
    test_src1_mrt_guard(lib);
    test_pre_fragment_alias_scope_flush();
    test_excess_footprint_and_w62_oot2(&pool);
    test_present_cb_diet();
    test_frag_pix_parallel_rec_and_weak_hooks();

    mtl_pool_retire(mem, plen, 0);
    munmap(mem, plen);
    printf("t_w63_mtl4_compat: %d checks, %d failed\n", checks, failed);
    return failed ? 1 : 0;
} }
