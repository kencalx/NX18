// Buffer textures share one view by storage (nvn_mtl.m tex_mtl_, tex_buffer, tbuf_usage; upstream NXNative 0929dd69e, MIT): texture objects made again over the same range of a
// pool with the same description, as Unreal does every frame (FINAL FANTASY RESONANCE added and removed about 79,000 views every 300 frames on an iPhone), resolve to one view,
// which the residency set holds once; it is made with every usage it can take, so an image object and a plain one share it; another range or format makes its own; an RGBA8 one
// (BGRA8 storage takes read only) is made too. make GAME=<id> t_tbuf_share
#include "../nvn/nvn_mtl.m"
void *front_metal_layer(void) { return NULL; }
module_t *module_of(const void *p) { (void)p; return NULL; }
module_t *g_mod; int g_nmod;
void svc_thread_dump(void) {}
uint64_t now_ns(void) { return bp_now(); }
static int checks, failed;
#define CHECK(c, label) do { checks++; if (!(c)) { failed++; fprintf(stderr, "FAIL: %s (line %d)\n", label, __LINE__); } else printf("PASS: %s\n", label); } while (0)
enum { POOL = 1 << 20, W = 256 };
static tex_t buffer_texture_n(pool_t *pool, uint64_t off, uint64_t serial, uint32_t format, uint32_t flags, uint32_t width) {
    tex_t t = {.magic = MAGIC('T','E','X',0), .serial = serial, .pool = pool, .mem = pool->mem + off, .off = (int64_t)off};
    t.d = (nvn_texdesc){.target = NVN_TEXTURE_TARGET_BUFFER, .format = format, .flags = flags, .width = width, .height = 1, .depth = 1, .levels = 1, .samples = 1};
    nvn_tex_layout(&t.d, &t.L); mtl_tex_init(&t);
    return t;
}
static tex_t buffer_texture(pool_t *pool, uint64_t off, uint64_t serial, uint32_t format, uint32_t flags) {
    return buffer_texture_n(pool, off, serial, format, flags, W);
}
static unsigned in_set(void) { res_mu_lock(); unsigned n = (unsigned)g_res_objects.count; res_mu_unlock(); return n; }
int main(void) { @autoreleasepool {
    setvbuf(stdout, NULL, _IONBF, 0);
    mtl_init(); mtl_sub_begin();
    uint8_t *mem; if (posix_memalign((void **)&mem, (size_t)getpagesize(), POOL)) abort();
    memset(mem, 0, POOL); mtl_pool_add(mem, POOL);
    pool_t pool = {.magic = MAGIC('P','O','O','L'), .mem = mem, .size = POOL, .flags = NVN_MEMORY_POOL_FLAGS_CPU_UNCACHED | NVN_MEMORY_POOL_FLAGS_GPU_CACHED};
    tex_t a = buffer_texture(&pool, 0x1000, 997001, NVN_FORMAT_R32UI, 0);
    id<MTLTexture> va = tex_mtl(&a);
    CHECK(va && va.textureType == MTLTextureTypeTextureBuffer, "a buffer texture resolves to a texture-buffer view");
    // tbuf_usage asks for the atomic usage too for R32 integer formats; Metal does not keep it on a texture-buffer view (usage 0x13 on an M4 Max), as upstream's view had it
    CHECK(va && (va.usage & MTLTextureUsageShaderWrite) && (va.usage & MTLTextureUsagePixelFormatView), "made with write and format-view usage, whatever its IMAGE flag");
    unsigned n0 = in_set();
    // Unreal's way: a new object over the same range every frame
    int same = 1;
    for (int i = 0; i < 64; i++) { tex_t b = buffer_texture(&pool, 0x1000, 997100 + (uint64_t)i, NVN_FORMAT_R32UI, i & 1 ? NVN_TEXTURE_FLAGS_IMAGE : 0); same &= tex_mtl(&b) == va; mtl_tex_release(&b); }
    CHECK(same, "64 objects made again over the same range, image ones among them, resolve to the same view");
    CHECK(in_set() == n0, "and add nothing to the residency set");
    tex_t c = buffer_texture(&pool, 0x2000, 997200, NVN_FORMAT_R32UI, 0), f = buffer_texture(&pool, 0x1000, 997201, NVN_FORMAT_R32F, 0);
    id<MTLTexture> vc = tex_mtl(&c), vf = tex_mtl(&f);
    CHECK(vc && vc != va && vf && vf != va && vf.pixelFormat == MTLPixelFormatR32Float, "another range or another format makes its own view");
    tex_t g = buffer_texture(&pool, 0x4000, 997202, NVN_FORMAT_BGRA8, 0);
    id<MTLTexture> vg = tex_mtl(&g);
    CHECK(!vg || !(vg.usage & MTLTextureUsageShaderWrite), "a BGRA8 view takes read usage only (Metal makes no writable BGRA8Unorm texture buffer)");

    // Regression 1: zero-copy buffer-texture views own 0 dedicated VRAM bytes and are skipped by shared_idle_locked_ex
    // (must not report backing pool size as freed MB or consume the trim eviction budget).
    CHECK(rh_tex_bytes(va, 0) == 0, "rh_tex_bytes returns 0 for a zero-copy buffer texture view");
    mtl_tex_release(&a);
    {
        uint64_t si_bytes = 999;
        smu_lock();
        uint32_t evicted = shared_idle_locked_ex(2, 0, 1024, 1, g_fence + 1, NULL, &si_bytes);
        smu_unlock();
        CHECK(evicted == 0 && si_bytes == 0, "shared_idle_locked_ex skips zero-copy buffer texture views and reports 0 bytes");
    }

    // Regression 2: pool_buffer_view shares one NvTbufFloatView per base across descriptor retire/drop cycles
    // and retires it from g_res_objects cleanly when the base texture is dropped.
    {
        tex_t pbt = buffer_texture(&pool, 0x6000, 997300, NVN_FORMAT_R32UI, 0);
        mtl_reg_tex(10, &pbt, NULL);
        id<MTLTexture> vbase = tex_mtl(&pbt);
        unsigned before_pbv = in_set();
        uint64_t rid1 = 0, rid2 = 0;
        rmu_lock();
        id<MTLTexture> fv1 = pool_buffer_view(10, vbase, NVN_DPF_FLOAT, &rid1);
        treg_drop_views(&g_treg[10]);
        id<MTLTexture> fv2 = pool_buffer_view(10, vbase, NVN_DPF_FLOAT, &rid2);
        treg_drop_views(&g_treg[10]);
        rmu_unlock();
        CHECK(fv1 && fv1 == fv2 && rid1 == rid2 && fv1.pixelFormat == MTLPixelFormatR32Float,
              "pool_buffer_view shares one resident float reinterpret view across descriptor drops");
        CHECK(in_set() == before_pbv + 1, "pool_buffer_view adds the float view to g_res_objects exactly once");
        // Clear local strong refs before testing alias_put / pool finalize teardown.
        fv1 = nil; fv2 = nil; vbase = nil;
        mtl_tex_release(&pbt);
    }

    // Regression 3: alias_put overwriting an existing key retires the displaced view (and its NvTbufFloatView) from g_res_objects.
    {
        tex_t rep = buffer_texture(&pool, 0x8000, 997400, NVN_FORMAT_R32UI, 0);
        id<MTLTexture> v1 = tex_mtl(&rep);
        mtl_reg_tex(11, &rep, NULL);
        uint64_t r1 = 0;
        rmu_lock();
        (void)pool_buffer_view(11, v1, NVN_DPF_FLOAT, &r1);
        treg_drop_views(&g_treg[11]);
        rmu_unlock();
        mtl_tex_release(&rep);
        unsigned n_before_rep = in_set();
        // Overwrite the same alias_key with a fresh buffer texture view (as sparse_buf_tex_refresh does on run remap).
        id<MTLTexture> v2 = tex_buffer(&rep);
        res_add(v2);
        alias_key ak = tex_alias_key(&rep);
        smu_lock();
        alias_put(&ak, v2);
        smu_unlock();
        v1 = nil; v2 = nil;
        mtl_sub_commit();
        mtl_finish();
        defer_drain_wait();
        mtl_sub_begin();
        // Both v1 and its attached NvTbufFloatView left g_res_objects; only v2 remains (+1 - 2 = -1).
        CHECK(in_set() == n_before_rep - 1, "alias_put overwrite retires displaced buffer texture and its NvTbufFloatView from g_res_objects");
    }

    // Regression 4: retired NvSparseTbuf keeps its view across RETIRED_KEEP submissions, and targeted alias_put
    // invalidates pool_walk via NvTbufSerials without firing ser_note_all() (g_stat_pool_nopatch[3] unchanged, DM_RES_CHECK clean).
    {
        g_retired_keep = RETIRED_KEEP;
        tex_t st = buffer_texture(&pool, 0xA000, 997500, NVN_FORMAT_R32UI, 0);
        id<MTLTexture> sv1 = tex_mtl(&st);
        CHECK(sv1 != nil, "sparse-tagged buffer texture created");
        objc_setAssociatedObject(sv1, &g_tbuf_sparse_key, (id)kCFBooleanTrue, OBJC_ASSOCIATION_ASSIGN);
        mtl_reg_tex(12, &st, NULL);
        mtl_tex_release(&st);
        __unsafe_unretained id<MTLBuffer> pbuf = nil;
        rmu_lock();
        (void)pool_gpu(0, (int)MTLTextureTypeTextureBuffer, NVN_DPF_UINT, 0, &pbuf);
        int kept_ret = g_treg[12].retired && g_treg[12].view != NULL && g_treg[12].transient_sub > g_sub_serial;
        rmu_unlock();
        CHECK(kept_ret, "retired NvSparseTbuf receives RETIRED_KEEP window");
        CHECK(pbuf != nil, "type 9 UINT pool table built for retired NvSparseTbuf");
        const uint64_t *pe0 = (const uint64_t *)((const uint8_t *)pbuf.contents + DMSH_POOL_HEAD);
        uint64_t rid_v1 = pe0[12];
        CHECK(rid_v1 == sv1.gpuResourceID._impl, "pool table slot 12 initially holds v1");
        mtl_sub_commit();
        mtl_sub_begin();
        rmu_lock();
        int still_kept = g_treg[12].retired && g_treg[12].view != NULL;
        rmu_unlock();
        CHECK(still_kept, "retired NvSparseTbuf keeps r->view across treg_finish_submission()");
        // Overwrite alias_key with a fresh buffer texture and verify targeted patch with zero ser_note_all().
        uint64_t np3_before = g_stat_pool_nopatch[3];
        os_unfair_lock_lock(&g_snote_lk);
        int snote_all_before = g_snote_all;
        os_unfair_lock_unlock(&g_snote_lk);
        id<MTLTexture> sv2 = tex_buffer(&st);
        res_add(sv2);
        alias_key ak = tex_alias_key(&st);
        smu_lock();
        alias_put(&ak, sv2);
        smu_unlock();
        os_unfair_lock_lock(&g_snote_lk);
        int snote_all_after = g_snote_all;
        os_unfair_lock_unlock(&g_snote_lk);
        CHECK(snote_all_after == snote_all_before, "alias_put overwrite does not set g_snote_all");
        rmu_lock();
        (void)pool_gpu(0, (int)MTLTextureTypeTextureBuffer, NVN_DPF_UINT, 0, &pbuf);
        int how = g_pw_how;
        rmu_unlock();
        const uint64_t *pe1 = (const uint64_t *)((const uint8_t *)pbuf.contents + DMSH_POOL_HEAD);
        CHECK(how == PW_PATCHED && pe1[12] == sv2.gpuResourceID._impl && pe1[12] != rid_v1,
              "pool_walk patches slot 12 from displaced v1 to fresh v2");
        CHECK(g_stat_pool_nopatch[3] == np3_before, "alias_put overwrite keeps g_stat_pool_nopatch[3] unchanged");
        int prev_rc = g_res_check_on;
        g_res_check_on = 1;
        g_res_missing = 0;
        treg_res_check();
        CHECK(g_res_missing == 0, "treg_res_check reports 0 missing/stale resources after targeted alias_put");
        g_res_check_on = prev_rc;
        sv1 = nil; sv2 = nil;
        mtl_reg_tex(12, NULL, NULL);
    }

    // Regression 5: alias_take_over evicting an unheld transient RT (nsers == 0) emits zero ser_note_all().
    {
        pool_t gpool = {.magic = MAGIC('P','O','O','L'), .mem = mem, .size = POOL, .flags = NVN_MEMORY_POOL_FLAGS_CPU_NO_ACCESS | NVN_MEMORY_POOL_FLAGS_GPU_CACHED};
        tex_t rt_old = {.magic = MAGIC('T','E','X',0), .serial = 997600, .pool = &gpool, .mem = mem + 0x10000, .off = 0x10000};
        rt_old.d = (nvn_texdesc){.target = NVN_TEXTURE_TARGET_2D, .format = NVN_FORMAT_RGBA8, .flags = NVN_TEXTURE_FLAGS_COMPRESSIBLE, .width = 64, .height = 64, .depth = 1, .levels = 1, .samples = 1};
        nvn_tex_layout(&rt_old.d, &rt_old.L); mtl_tex_init(&rt_old);
        id<MTLTexture> ro = tex_mtl(&rt_old);
        CHECK(ro != nil, "transient RT created for alias_take_over test");
        mtl_tex_release(&rt_old);
        smu_lock();
        ghost_evict(rt_old.serial);   // drop ghost holder so nsers == 0 when evicted
        alias_key ak_old = tex_alias_key(&rt_old);
        nvn_hm_put(&g_alias_seen, &ak_old, (void *)1);
        smu_unlock();
        for (int i = 0; i < ALIAS_IDLE + 1; i++) { mtl_sub_commit(); mtl_sub_begin(); }
        uint64_t taken_before = g_alias_taken;
        uint64_t np3_before = g_stat_pool_nopatch[3];
        os_unfair_lock_lock(&g_snote_lk);
        int snote_all_before = g_snote_all;
        os_unfair_lock_unlock(&g_snote_lk);
        tex_t rt_new = {.magic = MAGIC('T','E','X',0), .serial = 997601, .pool = &gpool, .mem = mem + 0x10000, .off = 0x10000};
        rt_new.d = (nvn_texdesc){.target = NVN_TEXTURE_TARGET_2D, .format = NVN_FORMAT_RGBA16F, .flags = NVN_TEXTURE_FLAGS_COMPRESSIBLE, .width = 64, .height = 64, .depth = 1, .levels = 1, .samples = 1};
        nvn_tex_layout(&rt_new.d, &rt_new.L); mtl_tex_init(&rt_new);
        id<MTLTexture> rn = tex_mtl(&rt_new);
        os_unfair_lock_lock(&g_snote_lk);
        int snote_all_after = g_snote_all;
        os_unfair_lock_unlock(&g_snote_lk);
        CHECK(rn != nil && g_alias_taken > taken_before, "alias_take_over evicted unheld transient RT");
        CHECK(snote_all_after == snote_all_before && g_stat_pool_nopatch[3] == np3_before,
              "alias_take_over evicting unheld transient RT does not fire ser_note_all()");
        ro = nil; rn = nil;
        mtl_tex_release(&rt_new);
    }

    // Regression 6: pool_walk for MTLTextureTypeTextureBuffer drains p->left even when pool_budget_full() is true,
    // and re-attaching a view to an already-created buffer texture (r->tt1 != 0) ignores POOL_WALK_UNSEEN_NS.
    {
        if (!g_seen_buf) g_seen_buf = [g_dev newBufferWithLength:POOL_SEEN_WORDS * 4 options:MTLResourceStorageModeShared];
        id<MTLBuffer> hog = [g_dev newBufferWithLength:pool_budget() + (1u << 20) options:MTLResourceStorageModePrivate];
        CHECK(hog != nil && pool_budget_full(), "over pool budget for TARGET_BUFFER walk_on test");
        tex_t bt = buffer_texture(&pool, 0x20000, 997700, NVN_FORMAT_R32UI, 0);
        mtl_reg_tex(15, &bt, NULL);
        mtl_set_frame(100);
        g_walk_unseen_sub = g_sub_serial;
        g_walk_unseen_ns = POOL_WALK_UNSEEN_NS;
        __unsafe_unretained id<MTLBuffer> pbuf = nil;
        rmu_lock();
        (void)pool_walk(0, (int)MTLTextureTypeTextureBuffer, NVN_DPF_UINT, 0, &pbuf);
        pool_snap *ps = NULL;
        for (int k = 0; k < POOL_SNAPS; k++)
            if (g_psnap[k].buf && !g_psnap[k].samp && g_psnap[k].dtt == (int)MTLTextureTypeTextureBuffer && g_psnap[k].dpf == NVN_DPF_UINT && !g_psnap[k].base) { ps = &g_psnap[k]; break; }
        int left1 = ps ? ps->left : -1;
        uint32_t nn = *(const uint32_t *)pbuf.contents;
        const uint64_t *pe1 = (const uint64_t *)((const uint8_t *)pbuf.contents + DMSH_POOL_HEAD);
        uint64_t dmy = pe1[nn], slot1 = pe1[15];
        rmu_unlock();
        CHECK(slot1 == dmy && left1 > 0, "capped unseen buffer texture initially gets dummy and sets p->left > 0");
        mtl_sub_commit();
        mtl_sub_begin();
        mtl_set_frame(101);
        rmu_lock();
        (void)pool_walk(0, (int)MTLTextureTypeTextureBuffer, NVN_DPF_UINT, 0, &pbuf);
        int left2 = ps ? ps->left : -1;
        const uint64_t *pe2 = (const uint64_t *)((const uint8_t *)pbuf.contents + DMSH_POOL_HEAD);
        uint64_t dmy2 = pe2[*(const uint32_t *)pbuf.contents], slot2 = pe2[15];
        int tt1_set = g_treg[15].tt1 == (uint8_t)MTLTextureTypeTextureBuffer + 1;
        rmu_unlock();
        CHECK(left2 == 0 && slot2 != dmy2 && tt1_set, "pool_walk drains deferred TARGET_BUFFER IDs next frame even when pool_budget_full()");
        // Finalize slot 15, drop its view to simulate RETIRED_KEEP expiry, cap g_walk_unseen_ns, and verify pool_entry_ex still resolves it.
        mtl_tex_release(&bt);
        rmu_lock();
        treg_drop_views(&g_treg[15]);
        g_walk_unseen_sub = g_sub_serial;
        g_walk_unseen_ns = POOL_WALK_UNSEEN_NS;
        int gone = 0, left = 0, left_req = 0, dead = 0; uint64_t tr_sub = 0;
        uint64_t rid_re = pool_entry_ex(0, (int)MTLTextureTypeTextureBuffer, NVN_DPF_UINT, 15, 0, &gone, &left, &left_req, &tr_sub, &dead, NULL);
        rmu_unlock();
        CHECK(rid_re != 0 && left == 0, "re-attaching retired buffer texture (r->tt1 != 0) ignores POOL_WALK_UNSEEN_NS");
        mtl_reg_tex(15, NULL, NULL);
        hog = nil;
    }

    // Regression 7: live overhanging tbuf_as_2d shares by backing across transient serials, resolves ad_range_ex back to src pool buffer,
    // and releases both view and shared padded alias buffer when its pool is finalized.
    {
        mtl_sub_commit(); mtl_finish(); defer_drain_wait(); mtl_sub_begin();
        size_t pg = (size_t)getpagesize(), olen = (0x14000 + pg - 1) & ~(pg - 1), off = 0x100;
        uint8_t *om = NULL; if (posix_memalign((void **)&om, pg, olen)) abort();
        memset(om, 0, olen);
        mtl_pool_add(om, olen);
        pool_t opool = {.magic = MAGIC('P','O','O','L'), .mem = om, .size = olen, .flags = NVN_MEMORY_POOL_FLAGS_CPU_UNCACHED | NVN_MEMORY_POOL_FLAGS_GPU_CACHED};
        uint32_t width = (uint32_t)((olen - off) / 4);
        tex_t ot = buffer_texture_n(&opool, off, 997800, NVN_FORMAT_R32UI, 0, width);
        unsigned base_set = in_set();
        unsigned alias0 = atomic_load(&g_rows_alias_n);
        int pad0 = atomic_load(&g_tb2_pad_n);
        int gone0 = atomic_load(&g_tb2_gone_n);
        __weak id<MTLBuffer> weak_alias = nil;
        __weak id<MTLTexture> weak_vrows = nil;
        int made_alias = 0, ad_hit_src = 0, reused_transient = 0;
        uint64_t made_after_first = 0;
        @autoreleasepool {
            mtl_reg_tex(20, &ot, NULL);
            id<MTLTexture> vt = tex_mtl(&ot);
            id<MTLBuffer> pbuf = vt.buffer;
            uint64_t rid = 0; unsigned pf = 0;
            rmu_lock();
            void *vp = tbuf_as_2d(nil, 20, vt, vt.gpuResourceID._impl, NVN_DPF_FLOAT, &rid, &pf);
            id<MTLTexture> vrows = (__bridge id<MTLTexture>)vp;
            rmu_unlock();
            if (vrows && pbuf && vrows.buffer && vrows.buffer != pbuf && atomic_load(&g_rows_alias_n) == alias0 + 1) made_alias = 1;
            made_after_first = g_tb2_made;
            weak_alias = vrows.buffer;
            weak_vrows = vrows;
            if (vrows && pbuf) {
                ad_clear();
                ad_note_buf((__bridge void *)pbuf, off, off + 0x100, MTLStageDispatch, 1);
                ad_hit_src = ad_overlaps_tex(vrows);
                ad_clear();
            }
            vrows = nil; vt = nil; pbuf = nil;
            mtl_tex_release(&ot);
            mtl_reg_tex(20, NULL, NULL);

            // Second transient live serial over the exact same (pool, off, width) must reuse the cached view and alias buffer.
            tex_t ot2 = buffer_texture_n(&opool, off, 997801, NVN_FORMAT_R32UI, 0, width);
            mtl_reg_tex(20, &ot2, NULL);
            id<MTLTexture> vt2 = tex_mtl(&ot2);
            rmu_lock();
            void *vp2 = tbuf_as_2d(nil, 20, vt2, vt2.gpuResourceID._impl, NVN_DPF_FLOAT, &rid, &pf);
            id<MTLTexture> vrows2 = (__bridge id<MTLTexture>)vp2;
            rmu_unlock();
            reused_transient = vrows2 && vrows2 == weak_vrows && vrows2.buffer == weak_alias
                && g_tb2_made == made_after_first
                && atomic_load(&g_rows_alias_n) == alias0 + 1
                && atomic_load(&g_tb2_pad_n) == pad0 + 1
                && atomic_load(&g_tb2_gone_n) == gone0 + 1;
            vrows2 = nil; vt2 = nil;
            mtl_tex_release(&ot2);
            mtl_reg_tex(20, NULL, NULL);
        }
        CHECK(made_alias, "live overhanging tbuf_as_2d creates an aliased 2D-row buffer");
        CHECK(ad_hit_src, "ad_range_ex resolves NvRowsAlias view back to its source pool buffer range");
        CHECK(reused_transient, "transient live serial over same backing reuses cached 2D-row view and shared alias buffer");
        mtl_alias_drop_pool(&opool);
        mtl_pool_del(om);
        mtl_sub_commit(); mtl_finish(); defer_drain_wait(); res_commit(); mtl_sub_begin();
        if (!(weak_vrows == nil && weak_alias == nil && atomic_load(&g_rows_alias_n) == alias0 && atomic_load(&g_tb2_pad_n) == pad0 && atomic_load(&g_tb2_gone_n) == gone0))
            fprintf(stderr, "  diag reg7: weak_vrows=%p weak_alias=%p rows_alias_n=%u (want %u) pad_n=%d (want %d) gone_n=%d (want %d)\n",
                    weak_vrows, weak_alias, atomic_load(&g_rows_alias_n), alias0, atomic_load(&g_tb2_pad_n), pad0, atomic_load(&g_tb2_gone_n), gone0);
        CHECK(weak_vrows == nil && weak_alias == nil && atomic_load(&g_rows_alias_n) == alias0 && atomic_load(&g_tb2_pad_n) == pad0 && atomic_load(&g_tb2_gone_n) == gone0,
              "finalizing the backing pool retires the shared 2D-row view and its g_tb2_pads alias buffer");
        CHECK(in_set() == base_set, "live overhanging teardown returns g_res_objects count to baseline");
        free(om);
    }

    // Regression 8: finalized overhanging tbuf_as_2d in g_tb2_gone survives 64 unrelated SHADER_CODE pool finalizes (zero thrash/leak),
    // then drops cleanly when its own pool is finalized.
    {
        mtl_sub_commit(); mtl_finish(); defer_drain_wait(); mtl_sub_begin();
        size_t pg = (size_t)getpagesize(), olen = (0x14000 + pg - 1) & ~(pg - 1), off = 0x100;
        uint8_t *om = NULL; if (posix_memalign((void **)&om, pg, olen)) abort();
        memset(om, 0, olen);
        mtl_pool_add(om, olen);
        pool_t opool = {.magic = MAGIC('P','O','O','L'), .mem = om, .size = olen, .flags = NVN_MEMORY_POOL_FLAGS_CPU_UNCACHED | NVN_MEMORY_POOL_FLAGS_GPU_CACHED};
        tex_t ot = buffer_texture_n(&opool, off, 997900, NVN_FORMAT_R32UI, 0, (uint32_t)((olen - off) / 4));
        unsigned base_set = in_set();
        unsigned alias0 = atomic_load(&g_rows_alias_n);
        int gone0 = atomic_load(&g_tb2_gone_n);
        __weak id<MTLBuffer> weak_alias = nil;
        uint64_t made_before = 0, gen_before = 0; unsigned set_during = 0;
        int entered_gone = 0, no_thrash = 1, set_flat = 1;
        @autoreleasepool {
            id<MTLTexture> vt = tex_mtl(&ot);
            id<MTLBuffer> pbuf = vt.buffer;
            mtl_reg_tex(21, &ot, NULL);
            mtl_tex_release(&ot);
            smu_lock(); ghost_evict(ot.serial); smu_unlock();
            rmu_lock(); treg_drop_views(&g_treg[21]); rmu_unlock();
            uint64_t rid = 0; unsigned pf = 0;
            rmu_lock();
            void *vp = tbuf_as_2d(nil, 21, vt, vt.gpuResourceID._impl, NVN_DPF_FLOAT, &rid, &pf);
            id<MTLTexture> vrows = (__bridge id<MTLTexture>)vp;
            rmu_unlock();
            weak_alias = vrows.buffer;
            entered_gone = vrows && pbuf && vrows.buffer != pbuf
                && atomic_load(&g_tb2_gone_n) == gone0 + 1
                && atomic_load(&g_rows_alias_n) == alias0 + 1;
            made_before = g_tb2_made; gen_before = g_tb2_gen; set_during = in_set();
            for (int i = 0; i < 64; i++) {
                uint8_t *cm = NULL; if (posix_memalign((void **)&cm, pg, pg)) abort();
                mtl_pool_add_flags(cm, pg, NVN_MEMORY_POOL_FLAGS_SHADER_CODE);
                pool_t cpool = {.magic = MAGIC('P','O','O','L'), .mem = cm, .size = pg, .flags = NVN_MEMORY_POOL_FLAGS_SHADER_CODE};
                mtl_alias_drop_pool(&cpool);
                mtl_pool_del(cm);
                free(cm);
                rmu_lock();
                (void)tbuf_as_2d(nil, 21, vt, vt.gpuResourceID._impl, NVN_DPF_FLOAT, &rid, &pf);
                rmu_unlock();
                if (g_tb2_made != made_before || g_tb2_gen != gen_before) no_thrash = 0;
                if (in_set() != set_during) set_flat = 0;
            }
            vrows = nil; vt = nil; pbuf = nil;
        }
        CHECK(entered_gone, "finalized overhanging tbuf_as_2d enters g_tb2_gone with its nvn_rows_alias buffer");
        CHECK(no_thrash && set_flat, "64 unrelated SHADER_CODE pool finalizes do not clear g_tb2_gone or grow g_res_objects");
        mtl_alias_drop_pool(&opool);
        mtl_pool_del(om);
        mtl_sub_commit(); mtl_finish(); defer_drain_wait(); res_commit(); mtl_sub_begin();
        if (!(atomic_load(&g_tb2_gone_n) == gone0 && weak_alias == nil && atomic_load(&g_rows_alias_n) == alias0))
            fprintf(stderr, "  diag reg8: tb2_gone_n=%d (want %d) weak_alias=%p rows_alias_n=%u (want %u)\n", atomic_load(&g_tb2_gone_n), gone0, weak_alias, atomic_load(&g_rows_alias_n), alias0);
        CHECK(atomic_load(&g_tb2_gone_n) == gone0 && weak_alias == nil && atomic_load(&g_rows_alias_n) == alias0,
              "finalizing the backing pool drops its g_tb2_gone entry and releases the nvn_rows_alias buffer");
        CHECK(in_set() == base_set, "g_tb2_gone pool finalize returns g_res_objects count to baseline");
        mtl_reg_tex(21, NULL, NULL);
        free(om);
    }

    // Regression 9: pool buffer deleted via mtl_pool_del alone (without mtl_alias_drop_pool) is reaped by tb2_gone_reap_dead_pools
    {
        mtl_sub_commit(); mtl_finish(); defer_drain_wait(); mtl_sub_begin();
        size_t pg = (size_t)getpagesize(), olen = (0x14000 + pg - 1) & ~(pg - 1), off = 0x100;
        uint8_t *om = NULL; if (posix_memalign((void **)&om, pg, olen)) abort();
        memset(om, 0, olen);
        mtl_pool_add(om, olen);
        pool_t opool = {.magic = MAGIC('P','O','O','L'), .mem = om, .size = olen, .flags = NVN_MEMORY_POOL_FLAGS_CPU_UNCACHED | NVN_MEMORY_POOL_FLAGS_GPU_CACHED};
        tex_t ot = buffer_texture_n(&opool, off, 998000, NVN_FORMAT_R32UI, 0, (uint32_t)((olen - off) / 4));
        unsigned base_set = in_set();
        unsigned alias0 = atomic_load(&g_rows_alias_n);
        int gone0 = atomic_load(&g_tb2_gone_n);
        __weak id<MTLBuffer> weak_alias = nil;
        int entered_gone = 0;
        @autoreleasepool {
            id<MTLTexture> vt = tex_mtl(&ot);
            id<MTLBuffer> pbuf = vt.buffer;
            mtl_reg_tex(22, &ot, NULL);
            mtl_tex_release(&ot);
            smu_lock(); ghost_evict(ot.serial); smu_unlock();
            rmu_lock(); treg_drop_views(&g_treg[22]); rmu_unlock();
            uint64_t rid = 0; unsigned pf = 0;
            rmu_lock();
            void *vp = tbuf_as_2d(nil, 22, vt, vt.gpuResourceID._impl, NVN_DPF_FLOAT, &rid, &pf);
            id<MTLTexture> vrows = (__bridge id<MTLTexture>)vp;
            rmu_unlock();
            weak_alias = vrows.buffer;
            entered_gone = vrows && pbuf && vrows.buffer != pbuf
                && atomic_load(&g_tb2_gone_n) == gone0 + 1
                && atomic_load(&g_rows_alias_n) == alias0 + 1;
            vrows = nil; vt = nil; pbuf = nil;
        }
        CHECK(entered_gone, "g_tb2_gone holds overhanging alias before mtl_pool_del");
        mtl_pool_del(om);
        mtl_reg_tex(22, NULL, NULL);
        mtl_sub_commit(); mtl_finish(); defer_drain_wait(); res_commit(); mtl_sub_begin();
        mtl_sub_commit(); mtl_finish(); defer_drain_wait(); res_commit(); mtl_sub_begin();
        if (!(atomic_load(&g_tb2_gone_n) == gone0 && weak_alias == nil && atomic_load(&g_rows_alias_n) == alias0))
            fprintf(stderr, "  diag reg9: tb2_gone_n=%d (want %d) weak_alias=%p rows_alias_n=%u (want %u)\n", atomic_load(&g_tb2_gone_n), gone0, weak_alias, atomic_load(&g_rows_alias_n), alias0);
        CHECK(atomic_load(&g_tb2_gone_n) == gone0 && weak_alias == nil && atomic_load(&g_rows_alias_n) == alias0,
              "tb2_gone_reap_dead_pools reaps g_tb2_gone entry after mtl_pool_del without mtl_alias_drop_pool");
        mtl_alias_drop_pool(&opool);
        mtl_sub_commit(); mtl_finish(); defer_drain_wait(); res_commit(); mtl_sub_begin();
        CHECK(in_set() == base_set, "tb2_gone_reap_dead_pools returns g_res_objects count to baseline");
        free(om);
    }

    // Regression 10: 128 sub-allocated aligned offsets of overhanging buffer textures in one 1 MB pool share ONE padded alias buffer.
    {
        mtl_sub_commit(); mtl_finish(); defer_drain_wait(); res_commit(); mtl_sub_begin();
        size_t pg = (size_t)getpagesize(), olen = 1u << 20;
        uint8_t *om = NULL; if (posix_memalign((void **)&om, pg, olen)) abort();
        memset(om, 0, olen);
        mtl_pool_add(om, olen);
        pool_t opool = {.magic = MAGIC('P','O','O','L'), .mem = om, .size = olen, .flags = NVN_MEMORY_POOL_FLAGS_CPU_UNCACHED | NVN_MEMORY_POOL_FLAGS_GPU_CACHED};
        unsigned base_set = in_set();
        unsigned alias0 = atomic_load(&g_rows_alias_n);
        int pad0 = atomic_load(&g_tb2_pad_n);
        int gone0 = atomic_load(&g_tb2_gone_n);
        int all_shared = 1, all_ad_exact = 1, all_off_ok = 1;
        __weak id<MTLBuffer> first_ab = nil;
        @autoreleasepool {
            for (int k = 0; k < 128; k++) {
                uint64_t off_k = 0x100ull * (uint64_t)(k + 1);
                uint32_t w_k = (uint32_t)((olen - off_k) / 4);
                tex_t ot = buffer_texture_n(&opool, off_k, 999000 + (uint64_t)k, NVN_FORMAT_R32UI, 0, w_k);
                mtl_reg_tex(23, &ot, NULL);
                id<MTLTexture> vt = tex_mtl(&ot);
                id<MTLBuffer> pbuf = vt.buffer;
                uint64_t rid = 0; unsigned pf = 0;
                rmu_lock();
                void *vp = tbuf_as_2d(nil, 23, vt, vt.gpuResourceID._impl, NVN_DPF_FLOAT, &rid, &pf);
                id<MTLTexture> vrows = (__bridge id<MTLTexture>)vp;
                rmu_unlock();
                if (!vrows || !pbuf || !vrows.buffer || vrows.buffer == pbuf) { all_shared = 0; }
                else {
                    if (!first_ab) first_ab = vrows.buffer;
                    else if (vrows.buffer != first_ab) all_shared = 0;
                    if (vrows.bufferOffset != off_k) all_off_ok = 0;
                    ad_clear();
                    ad_note_buf((__bridge void *)pbuf, off_k, off_k + 64, MTLStageDispatch, 1);
                    if (!ad_overlaps_tex(vrows)) all_ad_exact = 0;
                    ad_clear();
                    ad_note_buf((__bridge void *)pbuf, 0, 64, MTLStageDispatch, 1);
                    if (ad_overlaps_tex(vrows)) all_ad_exact = 0;
                    ad_clear();
                }
                vrows = nil; vt = nil; pbuf = nil;
                mtl_tex_release(&ot);
                mtl_reg_tex(23, NULL, NULL);
            }
        }
        CHECK(all_shared && atomic_load(&g_rows_alias_n) == alias0 + 1 && atomic_load(&g_tb2_pad_n) == pad0 + 1,
              "128 overhanging sub-allocated offsets share one single padded alias MTLBuffer");
        CHECK(all_off_ok && all_ad_exact,
              "all 128 shared-alias views carry exact bufferOffset and exact ad_range_ex overlap");
        mtl_alias_drop_pool(&opool);
        mtl_pool_del(om);
        mtl_sub_commit(); mtl_finish(); defer_drain_wait(); res_commit(); mtl_sub_begin();
        CHECK(first_ab == nil && atomic_load(&g_rows_alias_n) == alias0 && atomic_load(&g_tb2_pad_n) == pad0 && atomic_load(&g_tb2_gone_n) == gone0,
              "finalizing the 1 MB pool drops all 128 views and the single shared alias buffer");
        CHECK(in_set() == base_set, "128-offset shared alias teardown returns g_res_objects count to baseline");
        free(om);
    }

    // Regression 11: dual NVN_DPF_FLOAT + NVN_DPF_UINT binds on the same overhanging buffer texture ID hit separate tb2 slots
    // with zero gvf hash collision, zero extra view creation, zero g_alt_gen/g_tb2_gen bumps, and zero deferred queue growth.
    {
        mtl_sub_commit(); mtl_finish(); defer_drain_wait(); res_commit(); mtl_sub_begin();
        size_t pg = (size_t)getpagesize(), olen = (0x14000 + pg - 1) & ~(pg - 1), off = 0x100;
        uint8_t *om = NULL; if (posix_memalign((void **)&om, pg, olen)) abort();
        memset(om, 0, olen);
        mtl_pool_add(om, olen);
        pool_t opool = {.magic = MAGIC('P','O','O','L'), .mem = om, .size = olen, .flags = NVN_MEMORY_POOL_FLAGS_CPU_UNCACHED | NVN_MEMORY_POOL_FLAGS_GPU_CACHED};
        tex_t ot = buffer_texture_n(&opool, off, 999500, NVN_FORMAT_R32UI, 0, (uint32_t)((olen - off) / 4));
        unsigned base_set = in_set();
        unsigned alias0 = atomic_load(&g_rows_alias_n);
        int pad0 = atomic_load(&g_tb2_pad_n);
        int gone0 = atomic_load(&g_tb2_gone_n);
        int two_views_one_alias = 0, no_ping_pong = 0;
        @autoreleasepool {
            mtl_reg_tex(24, &ot, NULL);
            id<MTLTexture> vt = tex_mtl(&ot);
            uint64_t trid = vt.gpuResourceID._impl, rid_f = 0, rid_u = 0;
            unsigned pf_f = 0, pf_u = 0;
            rmu_lock();
            id<MTLTexture> vf = (__bridge id<MTLTexture>)tbuf_as_2d(nil, 24, vt, trid, NVN_DPF_FLOAT, &rid_f, &pf_f);
            id<MTLTexture> vu = (__bridge id<MTLTexture>)tbuf_as_2d(nil, 24, vt, trid, NVN_DPF_UINT, &rid_u, &pf_u);
            rmu_unlock();
            two_views_one_alias = vf && vu && vf != vu
                && pf_f == MTLPixelFormatR32Float && pf_u == MTLPixelFormatR32Uint
                && vf.buffer == vu.buffer && atomic_load(&g_rows_alias_n) == alias0 + 1;
            uint64_t made0 = g_tb2_made, alt0 = g_alt_gen, gen0 = g_tb2_gen;
            pthread_mutex_lock(&g_deferred_mu); NSUInteger def0 = g_deferred.count; pthread_mutex_unlock(&g_deferred_mu);
            int same_ptrs = 1;
            for (int i = 0; i < 64; i++) {
                uint64_t r1 = 0, r2 = 0; unsigned p1 = 0, p2 = 0;
                rmu_lock();
                void *a = tbuf_as_2d(nil, 24, vt, trid, NVN_DPF_FLOAT, &r1, &p1);
                void *b = tbuf_as_2d(nil, 24, vt, trid, NVN_DPF_UINT, &r2, &p2);
                rmu_unlock();
                if (a != (__bridge void *)vf || b != (__bridge void *)vu || r1 != rid_f || r2 != rid_u) same_ptrs = 0;
            }
            pthread_mutex_lock(&g_deferred_mu); NSUInteger def1 = g_deferred.count; pthread_mutex_unlock(&g_deferred_mu);
            no_ping_pong = same_ptrs && g_tb2_made == made0 && g_alt_gen == alt0 && g_tb2_gen == gen0 && def1 == def0;
            vf = nil; vu = nil; vt = nil;
            mtl_tex_release(&ot);
            mtl_reg_tex(24, NULL, NULL);
        }
        CHECK(two_views_one_alias, "dual FLOAT and UINT binds produce distinct views over one shared padded alias buffer");
        CHECK(no_ping_pong, "64 alternating FLOAT/UINT binds on one ID cause zero remakes, zero gen bumps, and zero deferred unrefs");
        mtl_alias_drop_pool(&opool);
        mtl_pool_del(om);
        mtl_sub_commit(); mtl_finish(); defer_drain_wait(); res_commit(); mtl_sub_begin();
        CHECK(atomic_load(&g_rows_alias_n) == alias0 && atomic_load(&g_tb2_pad_n) == pad0 && atomic_load(&g_tb2_gone_n) == gone0 && in_set() == base_set,
              "dual-format overhanging teardown returns alias, pad, gone, and residency counts to baseline");
        free(om);
    }

    // Regression 12: 1,500 retired g_alias buffer textures (> POOL_IDS_LIST = 1,024) stay resident across RETIRED_KEEP
    // via TREG_KEEP_ALIAS with zero trans_ovf rebuilds, patch cleanly on alias_put overwrite, and clear on pool finalize.
    {
        mtl_sub_commit(); mtl_finish(); defer_drain_wait(); res_commit(); mtl_sub_begin();
        enum { NBUF = 1500, BASE_ID = 100, STRIDE = 0x400, BPOOL = 2u << 20 };
        size_t pg = (size_t)getpagesize();
        uint8_t *bm = NULL; if (posix_memalign((void **)&bm, pg, BPOOL)) abort();
        memset(bm, 0, BPOOL);
        mtl_pool_add(bm, BPOOL);
        pool_t bpool = {.magic = MAGIC('P','O','O','L'), .mem = bm, .size = BPOOL, .flags = NVN_MEMORY_POOL_FLAGS_CPU_UNCACHED | NVN_MEMORY_POOL_FLAGS_GPU_CACHED};
        int keep_was = g_retired_keep; g_retired_keep = RETIRED_KEEP;
        int ids_max_was = g_pool_ids_max; g_pool_ids_max = POOL_IDS_LIST;
        tex_t first_t = {0};
        for (int i = 0; i < NBUF; i++) {
            tex_t bt = buffer_texture_n(&bpool, (uint64_t)i * STRIDE, 1100000ull + (uint64_t)i, NVN_FORMAT_R32UI, 0, W);
            if (i == 0) first_t = bt;
            id<MTLTexture> bv = tex_mtl(&bt);
            (void)bv;
            mtl_reg_tex(BASE_ID + i, &bt, NULL);
            mtl_tex_release(&bt);
        }
        uint64_t np4_0 = g_stat_pool_nopatch[4];
        __unsafe_unretained id<MTLBuffer> pb = nil;
        rmu_lock();
        (void)pool_gpu(0, (int)MTLTextureTypeTextureBuffer, NVN_DPF_UINT, 0, &pb);
        rmu_unlock();
        uint64_t builds0 = g_stat_pool_builds;
        int all_alias_kept = 1;
        for (int i = 0; i < NBUF; i++) {
            const treg_t *r = &g_treg[BASE_ID + i];
            if (!r->retired || !r->view || r->transient_sub != TREG_KEEP_ALIAS) { all_alias_kept = 0; break; }
        }
        CHECK(all_alias_kept, "1,500 retired g_alias buffer textures receive TREG_KEEP_ALIAS");
        int fast_ok = 1;
        for (int s = 0; s < RETIRED_KEEP + 8; s++) {
            mtl_sub_commit();
            mtl_sub_begin();
            rmu_lock();
            (void)pool_gpu(0, (int)MTLTextureTypeTextureBuffer, NVN_DPF_UINT, 0, &pb);
            if (g_pw_how != PW_FAST) fast_ok = 0;
            rmu_unlock();
        }
        CHECK(fast_ok && g_stat_pool_nopatch[4] == np4_0 && g_stat_pool_builds == builds0,
              "1,500 retired g_alias buffer textures stay PW_FAST across RETIRED_KEEP+8 with zero trans_ovf or whole builds");
        // Overwrite slot BASE_ID's alias_key with a fresh texture and verify targeted patch + clean treg_res_check.
        const uint64_t *e0 = (const uint64_t *)((const uint8_t *)pb.contents + DMSH_POOL_HEAD);
        uint64_t old_rid = e0[BASE_ID];
        id<MTLTexture> nv = tex_buffer(&first_t);
        res_add(nv);
        alias_key ak = tex_alias_key(&first_t);
        smu_lock(); alias_put(&ak, nv); smu_unlock();
        rmu_lock();
        (void)pool_gpu(0, (int)MTLTextureTypeTextureBuffer, NVN_DPF_UINT, 0, &pb);
        int how_ov = g_pw_how;
        rmu_unlock();
        const uint64_t *e1 = (const uint64_t *)((const uint8_t *)pb.contents + DMSH_POOL_HEAD);
        int prev_rc = g_res_check_on; g_res_check_on = 1; g_res_missing = 0;
        treg_res_check();
        int miss_ov = g_res_missing;
        g_res_check_on = prev_rc;
        CHECK(how_ov == PW_PATCHED && e1[BASE_ID] == nv.gpuResourceID._impl && e1[BASE_ID] != old_rid && miss_ov == 0,
              "alias_put overwrite patches slot via PW_PATCHED with zero missing/stale resources");
        mtl_alias_drop_pool(&bpool);
        int all_cleared = 1;
        for (int i = 0; i < NBUF; i++) {
            const treg_t *r = &g_treg[BASE_ID + i];
            if (!r->gone || r->view != NULL) { all_cleared = 0; break; }
            mtl_reg_tex(BASE_ID + i, NULL, NULL);
        }
        CHECK(all_cleared, "mtl_alias_drop_pool clears all 1,500 TREG_KEEP_ALIAS views cleanly");
        nv = nil;
        mtl_pool_del(bm);
        mtl_sub_commit(); mtl_finish(); defer_drain_wait(); res_commit(); mtl_sub_begin();
        g_retired_keep = keep_was;
        g_pool_ids_max = ids_max_was;
        free(bm);
    }

    printf("t_tbuf_share: %d checks, %d failed\n", checks, failed); return failed != 0;
} }
