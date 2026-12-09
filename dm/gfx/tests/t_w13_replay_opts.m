// Wave 13 unit tests & microbenchmarks:
//   - W13-1a: ub_live() 256B-aligned shortcut & ubd_conflict_sh() ubd_hits() gate before ub_live()
//   - W13-1b: gmem_discover_ptr() lock-free pool bounding box reject for non-pointer UBO data
//   - W13-2/3: NvProg::c_ad cache in ad_draw(), dss_get_ptr() zero-ARC cache, g_pso_state_gen + pso_fast[2]
//   - W13-4: cbsize_table() same-pool address-slide cache, fb_rt_alias_mask() g_rt_gen cache
//   - W13-5: stand_enqueue_locked() idempotent queue into g_stand_todo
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

        uint64_t sg0 = g_pso_state_gen;
        p_bind_program bp = {.stages = 1, .prog = NULL};
        state_op(OP_BIND_PROGRAM, &bp);
        CHECK("OP_BIND_PROGRAM does not bump g_pso_state_gen", g_pso_state_gen == sg0);
        p_rast_discard rd = {.on = 1};
        state_op(OP_RAST_DISCARD, &rd);
        CHECK("OP_RAST_DISCARD bumps g_pso_state_gen", g_pso_state_gen == sg0 + 1);
    }

    // 5. W13-4: fb_rt_alias_mask() g_rt_gen fast path
    {
        state_reset();
        uint64_t fg = atomic_load(&g_fbc_gen);
        uint16_t m0 = fb_rt_alias_mask(fg);
        uint16_t m1 = fb_rt_alias_mask(fg);
        g_rt_gen++;
        uint16_t m2 = fb_rt_alias_mask(fg);
        CHECK("fb_rt_alias_mask consistent across g_rt_gen fast path and refresh", m0 == 0 && m1 == 0 && m2 == 0);
    }

    // 6. W13-5: stand_enqueue_locked() idempotent bitset enqueue
    {
        unsigned n0 = g_stand_todo_n;
        stand_enqueue_locked(77);
        unsigned n1 = g_stand_todo_n;
        stand_enqueue_locked(77);
        CHECK("stand_enqueue_locked sets bit once without double-counting", n1 == n0 + 1 && g_stand_todo_n == n1 && ((g_stand_todo[77 >> 5] >> (77 & 31)) & 1));
        g_stand_todo[77 >> 5] &= ~(1u << (77 & 31)); g_stand_todo_n--;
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
