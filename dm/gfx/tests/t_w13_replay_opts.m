// Wave 13 unit tests & microbenchmarks:
//   - W13-1a: ub_live() 256B-aligned shortcut & ubd_conflict_sh() ubd_hits() gate before ub_live()
//   - W13-1b: gmem_discover_ptr() lock-free pool bounding box reject for non-pointer UBO data
//   - W13-2/3: NvProg::c_ad cache in ad_draw(), dss_get_ptr() zero-ARC cache, lazy 128-bit pso_fixed_hash/pso_vert_hash + pso_fast[4]
//   - W13-4: cbsize_table() same-pool address-slide cache, fb_rt_alias_mask() g_rt_gen cache, slot-masked fb_slots_clean()
//   - W13-5: stand_enqueue_locked() & pool_stand_scan() file-backed per-frame cap (STAND_FILE_FRAME)
//   - W13b-4: same-frame cross-submission argument-block template patching (PK_XSUB / ab_tpl)
#include "../nvn/nvn_mtl.m"
uint64_t g_t0_ns;
int dm_guest_as_contains(uintptr_t address) { (void)address; return 0; }
void *front_metal_layer(void) { return NULL; }
module_t *module_of(const void *p) { (void)p; return NULL; }
module_t *g_mod; int g_nmod;
void svc_thread_dump(void) {}
uint64_t now_ns(void) { return bp_now(); }

static int checks, failed;
#define CHECK(label, c) do { checks++; if (!(c)) { failed++; fprintf(stderr, "FAIL: %s (line %d)\n", label, __LINE__); } } while (0)
static int fake_file_backed(const void *p, size_t n) { (void)p; (void)n; return 1; }
static uintptr_t g_fmem_lo, g_fmem_hi;
static int fmem_file_backed(const void *p, size_t n) { uintptr_t a = (uintptr_t)p; return a >= g_fmem_lo && a < g_fmem_hi && n <= g_fmem_hi - a ? 1 : 0; }

int main(void) { @autoreleasepool {
    mtl_init();
    const size_t REGION = 1u << 16;
    const size_t n = 4u << 20;
    uint8_t *mem = mmap(NULL, n, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
    if (mem == MAP_FAILED) abort();
    uint64_t A = ((uint64_t)(uintptr_t)mem + REGION - 1) & ~(uint64_t)(REGION - 1);
    const size_t a_size = 4 * REGION;
    mtl_pool_add((void *)(uintptr_t)A, a_size);
    mtl_pc_claim();

    // 1. W13-1a: ub_live() skips pool lookup when size is already a multiple of 256, and still rounds/clamps non-aligned sizes
    {
        void *mb; uint64_t mo, gpu;
        mtl_gpu_addr(A, 16, &mb, &mo, &gpu);   // prime last entry
        uint64_t h0 = g_stat_pc_last;
        p_bind_buf u_aligned = {.stage = 1, .index = 0, .addr = A + 0x1000, .size = 0x400};
        CHECK("ub_live aligned 256B returns size without pool lookup", ub_live(&u_aligned) == 0x400 && g_stat_pc_last == h0);
        p_bind_buf u_unaligned = {.stage = 1, .index = 0, .addr = A + 0x1000, .size = 0x40};
        CHECK("ub_live unaligned inside pool rounds up to 256", ub_live(&u_unaligned) == 0x100);
        p_bind_buf u_edge = {.stage = 1, .index = 0, .addr = A + a_size - 0x40, .size = 0x40};
        CHECK("ub_live unaligned at pool end clamps to bound size", ub_live(&u_edge) == 0x40);
    }

    // 2. W13-4: cbsize_table() moving ring-buffer addresses inside the same pool skip ub_live() and reuse the table
    {
        mtl_sub_begin(); state_reset();
        for (int r = 0; r < 4; r++) S.ubo[1][r] = (p_bind_buf){.stage = 1, .index = r, .addr = A + 0x1000 * (uint64_t)r, .size = 0x90};
        __unsafe_unretained id<MTLBuffer> u0 = nil, u1 = nil;
        uint64_t g0 = cbsize_table(1, &u0);
        CHECK("cbsize_table initial unaligned slots rounded to 0x100", g0 && g_cbsc[1].d[0] == 0x100 && g_cbsc[1].plo[0] == A && g_cbsc[1].phi[0] == A + a_size);
        uint64_t pc0 = g_stat_pc_last, r0 = g_stat_cbs_reuse;
        // Slide all 4 UBO addresses by +0x100 within the same pool (Castle Town draw-to-draw ring-buffer pattern)
        for (int r = 0; r < 4; r++) S.ubo[1][r].addr += 0x100;
        uint64_t g1 = cbsize_table(1, &u1);
        CHECK("cbsize_table same-pool address slide reuses table with ZERO pool lookups", g1 == g0 && u1 == u0 && g_stat_cbs_reuse == r0 + 1 && g_stat_pc_last == pc0);
        // Move slot 0 to pool edge where rounded 0x100 no longer fits: must detect clamp to 0x90 and emit new table
        S.ubo[1][0].addr = A + a_size - 0x90;
        uint64_t g2 = cbsize_table(1, &u1);
        CHECK("cbsize_table pool-edge clamp invalidates cache and emits new table", g2 != g0 && g_cbsc[1].d[0] == 0x90);
        mtl_wait(mtl_sub_commit(), 5000000000ull);
    }

    // 3. W13-1b: gmem_discover_ptr() rejects non-pointer float/int qwords outside [g_pool_min_lo, g_pool_max_hi)
    {
        uintptr_t lo = atomic_load_explicit(&g_pool_min_lo, memory_order_relaxed);
        uintptr_t hi = atomic_load_explicit(&g_pool_max_hi, memory_order_relaxed);
        CHECK("pool bounding box covers pool A", lo <= A && hi >= A + a_size);
        uint64_t m0 = g_gptr_memo, add0 = g_gptr_added;
        gmem_discover_ptr(0x3f8000003f800000ull);   // (1.0f, 1.0f) float pair
        gmem_discover_ptr(0x42c8000041200000ull);   // (100.0f, 10.0f) float pair
        gmem_discover_ptr(0x0000000000020000ull);   // below min_lo
        CHECK("non-pointer qwords rejected without memo/pool addition", g_gptr_memo == m0 && g_gptr_added == add0);
        gmem_discover_ptr(A + 0x200);   // 1st call addresses pool A (bumps g_pool_gen)
        gmem_discover_ptr(A + 0x400);   // 2nd call records pool A in memo
        gmem_discover_ptr(A + 0x600);   // 3rd call hits memo
        CHECK("valid pool pointer hits memo after addressing", g_gptr_memo > m0);
    }

    // 4. W13-2/3: NvProg::c_ad cache in ad_draw(), dss_get_ptr(), g_pso_state_gen
    {
        NvProg *pr = [NvProg new];
        NvShader *vs = [NvShader new], *fs = [NvShader new];
        pr->sh[0] = vs; pr->sh[1] = fs;
        g_ad_all = 0;
        CHECK("NvProg c_ad starts uncached", pr->c_ad == 0);
        ad_draw(pr);
        CHECK("ad_draw caches c_ad valid bit with zero writes", !barrier_game() || (pr->c_ad == 0x80 && g_ad_all == 0));
        NvProg *pr_w = [NvProg new];
        NvShader *fs_w = [NvShader new];
        fs_w->rf.nb = 1; fs_w->rf.b[0] = (nvn_rbind){.kind = NVN_RB_SBUFP, .rw = 1};
        pr_w->sh[0] = vs; pr_w->sh[1] = fs_w;
        ad_draw(pr_w);
        CHECK("ad_draw detects storage write and caches lw bit 1", !barrier_game() || ((pr_w->c_ad & 0x82) == 0x82 && g_ad_all == 1));
        g_ad_all = 0;

        state_reset();
        void *d0 = dss_get_ptr(1, 0), *d1 = dss_get_ptr(1, 0);
        CHECK("dss_get_ptr returns stable non-null borrowed pointer", d0 != NULL && d0 == d1);

        CHECK("pso_fast[4] fits in 128B Apple Silicon cache line", sizeof(pso_fast_ent) == 32 && sizeof(pr->pso_fast) == 128);
        uint64_t hf0 = pso_fixed_hash(), hv0 = pso_vert_hash();
        p_bind_program bp = {.stages = 1, .prog = NULL};
        state_op(OP_BIND_PROGRAM, &bp);
        CHECK("OP_BIND_PROGRAM leaves lazy PSO state hashes clean", !g_pso_hfix_dirty && !g_pso_hvert_dirty && pso_fixed_hash() == hf0 && pso_vert_hash() == hv0);
        // Alternating materials (blend + vattr) must hash back to identical (hfix, hvert)
        p_bind_vattr va1 = {.n = 2, .st = {1u | (0u << 8) | (0u << 27), 2u | (12u << 8) | (0u << 27)}};
        p_bind_vattr va2 = {.n = 2, .st = {1u | (0u << 8) | (0u << 27), 3u | (16u << 8) | (1u << 27)}};
        state_op(OP_BIND_VATTR, &va1);
        uint64_t hv_a = pso_vert_hash();
        CHECK("OP_BIND_VATTR dirties only vert hash, not fixed hash", !g_pso_hfix_dirty && hv_a != hv0);
        state_op(OP_BIND_VATTR, &va2);
        uint64_t hv_b = pso_vert_hash();
        CHECK("second vattr produces distinct vert hash", hv_b != hv_a);
        state_op(OP_BIND_VATTR, &va1);
        CHECK("returning to first vattr restores exact vert hash for pso_fast[4] hit", pso_vert_hash() == hv_a);
        // Modifying disabled blend target must leave fixed hash unchanged
        S.color.blend_en = 1; pso_fix_dirty();
        uint64_t hf_en0 = pso_fixed_hash();
        S.blend[1].src_rgb = NVN_BLEND_FUNC_SRC_ALPHA; pso_fix_dirty();
        CHECK("disabled blend target change keeps pso_fixed_hash identical", pso_fixed_hash() == hf_en0);
        S.blend[0].src_rgb = NVN_BLEND_FUNC_SRC_ALPHA; pso_fix_dirty();
        CHECK("enabled blend target change alters pso_fixed_hash", pso_fixed_hash() != hf_en0);
        p_rast_discard rd = {.on = 1};
        state_op(OP_RAST_DISCARD, &rd);
        CHECK("OP_RAST_DISCARD changes pso_fixed_hash", pso_fixed_hash() != hf_en0);
        rd.on = 0; state_op(OP_RAST_DISCARD, &rd);
    }

    // 5. W13-4 & W13b-4b: fb_rt_alias_mask() g_rt_gen fast path + slot-masked fb_slots_clean()
    {
        state_reset();
        uint64_t fg = atomic_load(&g_fbc_gen);
        uint16_t m0 = fb_rt_alias_mask(fg);
        uint16_t m1 = fb_rt_alias_mask(fg);
        g_rt_gen++;
        uint16_t m2 = fb_rt_alias_mask(fg);
        CHECK("fb_rt_alias_mask consistent across g_rt_gen fast path and refresh", m0 == 0 && m1 == 0 && m2 == 0);

        NvShader *fs = [NvShader new];
        fs->rf.nb = 2;
        fs->rf.b[0] = (nvn_rbind){.kind = NVN_RB_TEX, .reg = 0, .dtt = MTLTextureType2D};
        fs->rf.b[1] = (nvn_rbind){.kind = NVN_RB_IMG, .reg = 2, .dtt = MTLTextureType2D};
        sh_lists(fs);
        CHECK("sh_lists populates fb_tmask and fb_imask", fs->fb_tmask == 1ull && fs->fb_imask == (1u << 2));
        uint64_t agen = g_fb_tgen[1];
        // Bind an unrelated texture slot (slot 5) -> g_fb_tgen[1] bumps, but fs stays clean
        p_bind_handles bh = {.stage = 1, .first = 5, .n = 1, .h = {123}};
        state_op(OP_BIND_TEX, &bh);
        CHECK("unrelated texture slot bind keeps fb_slots_clean true", g_fb_tgen[1] > agen && fb_slots_clean(fs, agen) == 1);
        // Bind an unrelated image slot (slot 3) -> fs stays clean
        p_bind_handles bi = {.stage = 1, .first = 3, .n = 1, .h = {456}};
        state_op(OP_BIND_IMG, &bi);
        CHECK("unrelated image slot bind keeps fb_slots_clean true", fb_slots_clean(fs, agen) == 1);
        // Bind slot 0 (used by fs) -> invalidates
        bh.first = 0; bh.h[0] = 789;
        state_op(OP_BIND_TEX, &bh);
        CHECK("bound texture slot 0 invalidates fb_slots_clean", fb_slots_clean(fs, agen) == 0);
        agen = g_fb_tgen[1];
        // Bind image slot 2 (used by fs) -> invalidates
        bi.first = 2; bi.h[0] = 999;
        state_op(OP_BIND_IMG, &bi);
        CHECK("bound image slot 2 invalidates fb_slots_clean", fb_slots_clean(fs, agen) == 0);
        agen = g_fb_tgen[1];
        args_dirty_w(1, AW_RESTORE);
        CHECK("AW_RESTORE invalidates fb_slots_clean", fb_slots_clean(fs, agen) == 0);
    }

    // 6. W13-5 & W13b-1: stand_enqueue_locked() + pool_stand_scan() file-backed per-frame cap (STAND_FILE_FRAME)
    {
        unsigned n0 = g_stand_todo_n;
        stand_enqueue_locked(77);
        unsigned n1 = g_stand_todo_n;
        stand_enqueue_locked(77);
        CHECK("stand_enqueue_locked sets bit once without double-counting", n1 == n0 + 1 && g_stand_todo_n == n1 && ((g_stand_todo[77 >> 5] >> (77 & 31)) & 1));
        g_stand_todo[77 >> 5] &= ~(1u << (77 & 31)); g_stand_todo_n--;

        // Register 10 live file-backed textures and enqueue all 10; pool_stand_scan must cap at STAND_FILE_FRAME (4) per frame
        pool_t p = {.magic = MAGIC('P', 'O', 'O', 'L'), .mem = (void *)(uintptr_t)A, .size = a_size, .flags = NVN_MEMORY_POOL_FLAGS_CPU_UNCACHED | NVN_MEMORY_POOL_FLAGS_GPU_CACHED};
        tex_t tx[10] = {0};
        for (int i = 0; i < 10; i++) {
            tx[i].magic = MAGIC('T', 'E', 'X', 0); tx[i].has_layout = 1; tx[i].serial = 880100 + i; tx[i].pool = &p; tx[i].off = (size_t)i * 4096; tx[i].mem = (uint8_t *)(uintptr_t)A + tx[i].off;
            tx[i].d = (nvn_texdesc){.target = NVN_TEXTURE_TARGET_2D, .format = NVN_FORMAT_RGBA8, .width = 16, .height = 16, .depth = 1, .levels = 1, .samples = 1};
            nvn_tex_layout(&tx[i].d, &tx[i].L);
            mtl_reg_tex(200 + i, &tx[i], NULL);
            stand_enqueue_locked(200 + i);
        }
        g_fwire_backed_hook = fake_file_backed;
        atomic_fetch_add(&g_cur_frame, 1);
        uint32_t forked = 0;
        os_unfair_lock_lock(&g_rmu);
        pool_stand_scan(&forked);
        unsigned left1 = g_stand_todo_n, fn1 = g_stand_file_n;
        pool_stand_scan(&forked);   // second submission in the same frame must be O(1) no-op
        unsigned left1b = g_stand_todo_n;
        atomic_fetch_add(&g_cur_frame, 1);
        pool_stand_scan(&forked);
        unsigned left2 = g_stand_todo_n;
        os_unfair_lock_unlock(&g_rmu);
        g_fwire_backed_hook = NULL;
        CHECK("pool_stand_scan caps file-backed drain at <= STAND_FILE_FRAME on frame 1", fn1 >= 1 && fn1 <= STAND_FILE_FRAME && left1 == 10 - fn1);
        CHECK("pool_stand_scan second call in same frame drains 0 more", left1b == left1);
        CHECK("pool_stand_scan next frame resumes draining remaining items", left2 < left1);
        for (int i = 0; i < 10; i++) {
            if ((g_stand_todo[(200 + i) >> 5] >> ((200 + i) & 31)) & 1) { g_stand_todo[(200 + i) >> 5] &= ~(1u << ((200 + i) & 31)); g_stand_todo_n--; }
            mtl_reg_tex(200 + i, NULL, NULL);
        }
    }

    // 7. W13b-4a & W14: cross-submission argument-block template patching (PK_XSUB / ab_tpl, 1.0 s g_tu_now window)
    {
        mtl_sub_begin(); state_reset();
        NvShader *fs = [NvShader new];
        fs->stage = 1; fs->arg_len = 32;
        fs->rf.nb = 2;
        fs->rf.b[0] = (nvn_rbind){.kind = NVN_RB_CBUF, .reg = 0, .aid = 0};
        fs->rf.b[1] = (nvn_rbind){.kind = NVN_RB_SUPPORT, .reg = 0, .aid = 1};
        S.ubo[1][0] = (p_bind_buf){.stage = 1, .index = 0, .addr = A + 0x2000, .size = 0x100};
        // Simulate clean encode in submission 1
        sh_lists(fs);
        args_pkind(fs);
        uint64_t tpl_data[4] = {0x1111, support_gpu(), 0, 0};
        fs->ab_buf = zero_bank();
        fs->ab_tpl = malloc(32); fs->ab_tpl_len = 32; memcpy(fs->ab_tpl, tpl_data, 32);
        fs->ab_tpl_ok = 1; fs->ab_xok = 1; fs->ab_sub = g_sub_serial; fs->ab_pass = g_pass.serial;
        fs->ab_hgen = g_args_hgen[1]; fs->ab_pkh = g_args_hgen[1]; fs->ab_gen = g_args_gen[1];
        fs->ab_ugen = g_args_ugen[1]; fs->ab_ub_seq = g_args_ugen[1]; fs->ab_ub_pgen = ub_pgen_now();
        fs->ab_sgen = g_args_ser_gen; fs->ab_dgen = g_args_dirty_gen; fs->ab_rck = g_args_seq;
        fs->ab_tu = g_tu_now; fs->ab_alt = g_alt_gen; fs->ab_vg = nvn_sparse_gen();
        // Advance submission serial, frame, and buffer write epochs (ab_xok == 1 has no copies / uniform handles): PK_XSUB must still fire within 1.0 s
        g_sub_serial++; g_pass.serial++; g_wr_epoch++; g_sbw_gen++; g_npend++;
        atomic_fetch_add(&g_cur_frame, 1);
        g_tu_now += 5;
        uint64_t tm = 0, sm = 0; uint32_t im = 0;
        int pk1 = args_partial_ex(fs, 1, 1, 0, &tm, &sm, &im);
        CHECK("cross-sub within 1.0s with wr/sbw/npend moves still returns PK_XSUB + PK_UBO", (pk1 & (PK_XSUB | PK_X | PK_UBO)) == (PK_XSUB | PK_X | PK_UBO) && !(pk1 & PK_SAME));
        // W15: pool add/remove (ub_pgen_now move) must keep PK_XSUB alive and force PK_SSBO alongside PK_UBO
        atomic_fetch_add_explicit(&g_pool_gen, 1, memory_order_release);
        int pk2 = args_partial_ex(fs, 1, 1, 0, &tm, &sm, &im);
        CHECK("cross-sub with ub_pgen_now move still returns PK_XSUB + PK_UBO + PK_SSBO", (pk2 & (PK_XSUB | PK_UBO | PK_SSBO)) == (PK_XSUB | PK_UBO | PK_SSBO));
        fs->ab_ub_pgen = ub_pgen_now();
        // If g_alt_gen moves across submissions: must safely fall back to 0 (full encode)
        g_alt_gen++;
        CHECK("g_alt_gen move invalidates cross-sub template", args_partial_ex(fs, 1, 1, 0, &tm, &sm, &im) == 0);
        fs->ab_alt = g_alt_gen;
        // Past 1.0 s (10 ds): must safely fall back to 0 so active shaders refresh treg.used well before 3 s idle eviction
        g_tu_now = fs->ab_tu + 10;
        CHECK("1.0s g_tu_now age invalidates cross-sub template to refresh texture used stamps", args_partial_ex(fs, 1, 1, 0, &tm, &sm, &im) == 0);
        g_npend--;
        mtl_wait(mtl_sub_commit(), 5000000000ull);
    }

    // 8. W15: adaptive alias_idle_now() spares 1-frame-old transient RTs at 18 submissions/frame while still evicting stale ones
    {
        CHECK("alias_idle_now defaults to ALIAS_IDLE before mtl_set_frame", alias_idle_now() == ALIAS_IDLE);
        uint64_t f0 = g_fence;
        mtl_set_frame(100);
        g_fence = f0 + 18;
        mtl_set_frame(101);
        CHECK("alias_idle_now scales to 72 (4 frames) at 18 submissions/frame", alias_idle_now() == 72);
        // Place a shared texture in g_alias at pool A, offset 0, seen at g_fence + 1
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:64 height:64 mipmapped:NO];
        td.storageMode = MTLStorageModePrivate; td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        id<MTLTexture> t_old = [g_dev newTextureWithDescriptor:td];
        alias_key k_old = {.pool = A, .off = 0, .d = {.target = NVN_TEXTURE_TARGET_2D, .format = NVN_FORMAT_RGBA8, .width = 64, .height = 64, .depth = 1, .levels = 1, .samples = 1}};
        alias_key k_new = {.pool = A, .off = 0, .d = {.target = NVN_TEXTURE_TARGET_2D, .format = NVN_FORMAT_RGBA16F, .width = 64, .height = 64, .depth = 1, .levels = 1, .samples = 1}};
        smu_lock();
        alias_put(&k_old, t_old);
        uint64_t t_seen = g_fence + 1;
        nvn_hm_put(&g_alias_seen, &k_old, (void *)(uintptr_t)t_seen);
        // Advance 18 submissions (1 full OOT frame, > old ALIAS_IDLE=16 but < adaptive 72): must be SPARED
        g_fence += 18;
        uint64_t taken0 = g_alias_taken;
        alias_take_over(&k_new);
        CHECK("alias_take_over spares 1-frame-old (18 sub) overlapping RT under adaptive window", g_alias_taken == taken0 && nvn_hm_get(&g_alias, &k_old) != NULL);
        // Advance past 72 submissions (5 frames idle): must be EVICTED
        g_fence += 60;
        alias_take_over(&k_new);
        CHECK("alias_take_over evicts 5-frame-old (78 sub) overlapping RT", g_alias_taken == taken0 + 1 && nvn_hm_get(&g_alias, &k_old) == NULL);
        smu_unlock();
        // Huge loading-screen burst must clamp to ALIAS_IDLE_MAX (128)
        g_fence += 500;
        mtl_set_frame(102);
        CHECK("alias_idle_now clamps burst at ALIAS_IDLE_MAX", alias_idle_now() <= ALIAS_IDLE_MAX);
        // Restore fence baseline for clean process exit
        g_fence = f0;
    }

    // 9. W15 #2: (a) hot in-core file-backed upload copy skips mlock/res_add; (b1) deferred UBO snapshot keeps PK_XSUB; (b2) args_dirty_ck filters unrelated AW_GWRITE
    {
        // (b1) ab_xok == 2 from deferred UBO copy still triggers PK_XSUB across submissions with wr/npend moves
        mtl_sub_begin(); state_reset();
        NvShader *fs = [NvShader new];
        fs->stage = 1; fs->arg_len = 32;
        fs->rf.nb = 2;
        fs->rf.b[0] = (nvn_rbind){.kind = NVN_RB_CBUF, .reg = 0, .aid = 0};
        fs->rf.b[1] = (nvn_rbind){.kind = NVN_RB_SUPPORT, .reg = 0, .aid = 1};
        S.ubo[1][0] = (p_bind_buf){.stage = 1, .index = 0, .addr = A + 0x2000, .size = 0x100};
        sh_lists(fs); args_pkind(fs);
        uint64_t tpl_data[4] = {0x2222, support_gpu(), 0, 0};
        fs->ab_buf = zero_bank();
        fs->ab_tpl = malloc(32); fs->ab_tpl_len = 32; memcpy(fs->ab_tpl, tpl_data, 32);
        fs->ab_tpl_ok = 1; fs->ab_xok = 2; args_xpass_stamp(fs);
        fs->ab_sub = g_sub_serial; fs->ab_pass = g_pass.serial;
        fs->ab_hgen = g_args_hgen[1]; fs->ab_pkh = g_args_hgen[1]; fs->ab_gen = g_args_gen[1];
        fs->ab_ugen = g_args_ugen[1]; fs->ab_ub_seq = g_args_ugen[1]; fs->ab_ub_pgen = ub_pgen_now();
        fs->ab_sgen = g_args_ser_gen; fs->ab_dgen = g_args_dirty_gen; fs->ab_rck = g_args_seq;
        fs->ab_tu = g_tu_now; fs->ab_alt = g_alt_gen; fs->ab_vg = nvn_sparse_gen();
        g_sub_serial++; g_pass.serial++; g_wr_epoch++; g_npend++;
        uint64_t tm = 0, sm = 0; uint32_t im = 0;
        int pk_ubo_snap = args_partial_ex(fs, 1, 1, 0, &tm, &sm, &im);
        CHECK("PK_XSUB stays active across deferred UBO copy (ab_xok == 2 with ab_tpl_ok == 1)", (pk_ubo_snap & (PK_XSUB | PK_UBO)) == (PK_XSUB | PK_UBO));
        g_npend--;

        // (b2) args_dirty_ck: clean non-packaged texture passes after unrelated nvn_dirty_now() tick; dirtied WP-tracked packaged texture fails
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:16 height:16 mipmapped:NO];
        td.storageMode = MTLStorageModePrivate; td.usage = MTLTextureUsageShaderRead;
        id<MTLTexture> clean_mt = [g_dev newTextureWithDescriptor:td];
        tex_t t_clean = {.magic = MAGIC('T', 'E', 'X', 0), .has_layout = 1, .serial = 889901};
        t_clean.d = (nvn_texdesc){.target = NVN_TEXTURE_TARGET_2D, .format = NVN_FORMAT_RGBA8, .width = 16, .height = 16, .depth = 1, .levels = 1, .samples = 1};
        nvn_tex_layout(&t_clean.d, &t_clean.L);
        res_add(clean_mt); serial_put(t_clean.serial, clean_mt);
        mtl_reg_tex(301, &t_clean, NULL);
        // Resolve once so g_treg[301].view is populated (non-packaged: view_pkg == 0)
        void *tv = NULL; unsigned tt = 0, tpf = 0;
        rmu_lock(); tex_fast_rid_tp(301, &tv, &tt, &tpf); rmu_unlock();
        NvShader *f_tex = [NvShader new];
        f_tex->stage = 1; f_tex->arg_len = 16;
        f_tex->rf.nb = 1; f_tex->rf.b[0] = (nvn_rbind){.kind = NVN_RB_TEX, .reg = 0, .aid = 0, .dtt = MTLTextureType2D};
        S.tex[1][0] = 301;
        nvn_dirty_tick();
        uint64_t h0 = g_stat_args_dck_hit, m0 = g_stat_args_dck_miss;
        CHECK("args_dirty_ck passes for clean non-packaged texture after unrelated dirty tick", args_dirty_ck(f_tex, 1) == 1 && g_stat_args_dck_hit == h0 + 1);
        // Simulate a dirtied WP-tracked packaged texture (view_pkg == 1, view_dirty stale, view_wp == NULL -> seq mismatch)
        rmu_lock(); g_treg[301].view_pkg = 1; g_treg[301].view_dirty = 0; g_treg[301].view_wp = NULL; rmu_unlock();
        CHECK("args_dirty_ck fails when bound packaged texture WP span is not clean", args_dirty_ck(f_tex, 1) == 0 && g_stat_args_dck_miss == m0 + 1);
        mtl_reg_tex(301, NULL, NULL);
        mtl_wait(mtl_sub_commit(), 5000000000ull);

        // (a) Hot in-core file-backed up_big_src copies into pooled shared block (0 mlock/fwire) vs cold invalidated file pages using zero-copy + fwire
        size_t big_sz = BIG_MIN;
        char fpath[] = "/tmp/t_w15_upsrc.XXXXXX"; int fd = mkstemp(fpath);
        CHECK("created temp file for up_big_src test", fd >= 0);
        if (fd >= 0) {
            unlink(fpath);
            if (ftruncate(fd, (off_t)big_sz) == 0) {
                uint8_t *fmem = mmap(NULL, big_sz, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
                if (fmem != MAP_FAILED) {
                    mtl_pool_add(fmem, big_sz);
                    g_fmem_lo = (uintptr_t)fmem; g_fmem_hi = g_fmem_lo + big_sz;
                    g_fwire_backed_hook = fmem_file_backed;
                    // Touch 1 MiB hot range so every page is MINCORE_INCORE
                    size_t up_len = 1u << 20;
                    memset(fmem, 0x5c, up_len);
                    mtl_sub_begin(); up_begin();
                    uint64_t copy0 = atomic_load(&g_up_src_copy_n), zc0 = g_up_big_srcs;
                    res_mu_lock(); size_t fw0 = g_nfwire; res_mu_unlock();
                    uint64_t mo = 0;
                    id<MTLBuffer> b_hot = up_big_src((uint64_t)(uintptr_t)fmem, up_len, &mo, 1);
                    res_mu_lock(); size_t fw1 = g_nfwire; res_mu_unlock();
                    CHECK("hot in-core file-backed up_big_src copies into shared block with 0 fwire/zero-copy", b_hot != nil && atomic_load(&g_up_src_copy_n) == copy0 + 1 && g_up_big_srcs == zc0 && fw1 == fw0);
                    CHECK("copied shared block bytes match guest memory", b_hot && ((const uint8_t *)b_hot.contents)[mo] == 0x5c && ((const uint8_t *)b_hot.contents)[mo + up_len - 1] == 0x5c);
                    // Invalidate a second 1 MiB region so pages are cold (not MINCORE_INCORE) -> must fall back to zero-copy + fwire
                    uint8_t *cold = fmem + (4u << 20);
                    memset(cold, 0x3a, up_len); msync(cold, up_len, MS_SYNC); msync(cold, up_len, MS_INVALIDATE);
                    id<MTLBuffer> b_cold = up_big_src((uint64_t)(uintptr_t)cold, up_len, &mo, 1);
                    res_mu_lock(); size_t fw2 = g_nfwire; res_mu_unlock();
                    CHECK("cold file-backed up_big_src falls back to zero-copy + fwire", b_cold != nil && g_up_big_srcs == zc0 + 1 && fw2 > fw1);
                    up_flush();
                    mtl_wait(mtl_sub_commit(), 5000000000ull);
                    mtl_drain();
                    g_fwire_backed_hook = NULL;
                    int np = 0; up_src_pool_release(&np); res_commit();
                    mtl_pool_del(fmem); mtl_drain();
                    munmap(fmem, big_sz);
                }
            }
            close(fd);
        }
    }

    // 7. Microbenchmark (T_W13_BENCH=1)
    if (getenv("T_W13_BENCH")) {
        mtl_sub_begin(); state_reset();
        for (int r = 0; r < 4; r++) S.ubo[1][r] = (p_bind_buf){.stage = 1, .index = r, .addr = A + 0x1000 * (uint64_t)r, .size = 0x90};
        __unsafe_unretained id<MTLBuffer> u = nil;
        cbsize_table(1, &u);
        enum { N = 200000 };
        uint64_t t0 = bp_now(), acc = 0;
        for (int i = 0; i < N; i++) {
            for (int r = 0; r < 4; r++) S.ubo[1][r].addr = A + (((uint64_t)(i + r) * 256u) & 0x1ff00u);
            acc += cbsize_table(1, &u);
        }
        double cb_ns = (double)(bp_now() - t0) / N;

        uint64_t words[512];
        for (int i = 0; i < 512; i++) words[i] = (i & 63) == 0 ? (A + (uint64_t)i * 8) : (0x3f80000000000000ull | (uint64_t)i);
        t0 = bp_now();
        for (int iter = 0; iter < 5000; iter++)
            for (int i = 0; i < 512; i++) gmem_discover_ptr(words[i]);
        double gptr_ns = (double)(bp_now() - t0) / (5000.0 * 512.0);

        t0 = bp_now();
        for (int i = 0; i < N; i++) acc += (uintptr_t)dss_get_ptr(1, 0);
        double dss_ns = (double)(bp_now() - t0) / N;

        mtl_wait(mtl_sub_commit(), 5000000000ull);
        if (!acc) printf(" ");
        printf("t_w13_replay_opts bench: sliding cbsize_table %.1f ns/call, gmem_discover_ptr(mixed) %.2f ns/word, dss_get_ptr %.1f ns/call\n", cb_ns, gptr_ns, dss_ns);
    }

    mtl_pool_del((void *)(uintptr_t)A);
    munmap(mem, n);
    printf("t_w13_replay_opts: %d checks, %d failed\n", checks, failed);
    return failed != 0;
} }
