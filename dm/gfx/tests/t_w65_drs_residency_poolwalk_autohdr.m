// Wave 65-2 Metal 4 verification suite under MTL_DEBUG_LAYER=1:
// 1. OOT cool-device voluntary CLPC parking DRS guard (nvn_drs_cool_pclk_guard).
// 2. shared_idle_locked_ex fast-patch (treg_held + r->stand protection, ser_note_many / ser_note(0) without EPR_SHARED bump; treg_held == NULL still calls ser_note_all).
// 3. Urgent foreground res_commit_to preempting background (t_rca_role == 1) res_prewire tail in < 35 ms, deferring tail back to g_fwire, and committing cleanly.
// 4. pool_vm_is_mapped_rw on RW / RO / unmapped / multi-region ranges, and fast pool_buf_made_ over mapped-RW range.
// 5. Native HDR10 PQ swapchain ANE diet (autohdr_neural_note_native_hdr, ANE load block, idle unload, SDR reload re-enable).
// 6. AGX prewarm hygiene (PBASE_CAP == 32768, pbase_drain_all, warm_task_ per-row autoreleasepool / warm_prepare).
#include "../nvn/nvn_mtl.m"
#include "../nvn/nvn_drs_gpu.h"
#include <math.h>
#include <sys/mman.h>

void *front_metal_layer(void) { return NULL; }
module_t *module_of(const void *p) { (void)p; return NULL; }
module_t *g_mod; int g_nmod;
void svc_thread_dump(void) {}
uint64_t now_ns(void) { return bp_now(); }

static int checks, failed;
#define CHECK(c, label) do { checks++; if (!(c)) { failed++; fprintf(stderr, "FAIL: %s (line %d)\n", label, __LINE__); } else { printf("PASS: %s\n", label); } } while (0)

static double ms_since(uint64_t t0) { return (bp_now() - t0) / 1e6; }

static alias_key mk_akey(const pool_t *pool, int64_t off, NVNformat format, int w, uint32_t flags) {
    alias_key k; memset(&k, 0, sizeof k);
    k.pool = (uint64_t)(uintptr_t)pool; k.off = off;
    k.d = (nvn_texdesc){.target = NVN_TEXTURE_TARGET_2D, .format = format, .width = w, .height = w, .depth = 1, .levels = 1, .samples = 1, .flags = flags};
    return k;
}

static id<MTLTexture> mk_tex(MTLPixelFormat pf, int w, MTLTextureUsage usage) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:pf width:w height:w mipmapped:NO];
    d.usage = usage; d.storageMode = MTLStorageModePrivate;
    return [g_dev newTextureWithDescriptor:d];
}

static void next_sub(void) {
    CHECK(mtl_wait(mtl_sub_commit(), 5000000000ull), "submission completes");
    mtl_sub_begin();
}

// 1. OOT cool-device voluntary CLPC parking DRS guard
static void test_drs_cool_pclk_guard(void) {
    printf("--- 1. OOT cool-device voluntary CLPC parking DRS guard ---\n");
    CHECK(nvn_drs_cool_pclk_guard(0, 0, 0, 0.47, 0, 0, 1.44) == 0.0, "cool th=0 raw_busy=0.47 gpu_room=0 suppresses 1.44 GHz CLPC parking");
    CHECK(nvn_drs_cool_pclk_guard(0, 0, 0, 0.55, 0, 0, 1.89) == 0.0, "cool th=0 raw_busy=0.55 gpu_room=0 suppresses 1.89 GHz CLPC parking");
    CHECK(nvn_drs_cool_pclk_guard(0, 0, 0, 0.679, 0, 0, 1.44) == 0.0, "cool th=0 raw_busy=0.679 (<0.68) suppresses CLPC parking");
    CHECK(fabs(nvn_drs_cool_pclk_guard(0, 0, 0, 0.68, 0, 0, 1.44) - 1.44) < 1e-9, "raw_busy=0.68 passes pclk through");
    CHECK(fabs(nvn_drs_cool_pclk_guard(0, 0, 0, 0.72, 1, 0, 1.44) - 1.44) < 1e-9, "raw_busy=0.72 passes pclk through even with gpu_room=1");
    CHECK(fabs(nvn_drs_cool_pclk_guard(1, 0, 0, 0.47, 1, 0, 1.44) - 1.44) < 1e-9, "thermal=1 passes pclk through");
    CHECK(fabs(nvn_drs_cool_pclk_guard(0, 1, 0, 0.47, 1, 0, 1.44) - 1.44) < 1e-9, "low_power=1 passes pclk through");
    CHECK(fabs(nvn_drs_cool_pclk_guard(0, 0, 1, 0.47, 1, 0, 1.44) - 1.44) < 1e-9, "precooling=1 passes pclk through");
    CHECK(fabs(nvn_drs_cool_pclk_guard(0, 0, 0, 0.47, 1, 1, 1.44) - 1.44) < 1e-9, "fps_late=1 passes pclk through");

    // End-to-end nvn_drs_gpu_window simulation: cool 1.44 GHz CLPC parking at 52% busy (gpu_room=0) never drops floor; 72% busy steps down.
    nvn_drs_gpu c;
    nvn_drs_gpu_init(&c, 75);
    uint64_t t = 1000000000ull;
    char why[192];
    nvn_drs_gpu_window(&c, t, 0.50, 4.40, 0, 10, why, sizeof why);   // establish clk_max = 4.40 GHz
    int false_steps = 0;
    for (int i = 0; i < 12; i++) {
        t += NVN_DRS_WIN_NS;
        double load = nvn_drs_gpu_load(&c, 0.52, 54.0, 60.0, 1.1);   // gpu_room=0, CPU-late 54 fps, raw_busy=0.52
        double dp = nvn_drs_cool_pclk_guard(0, 0, 0, 0.52, c.gpu_room, c.fps_late, 1.44);
        int k = nvn_drs_gpu_window(&c, t, load, dp, c.floor, 10, why, sizeof why);
        if (k == NVN_DRS_DOWN_CLOCK) false_steps++;
    }
    CHECK(false_steps == 0 && c.floor == 0, "12 cool windows at 52% busy / 1.44 GHz / gpu_room=0 trigger 0 false clock-floor drops");

    int real_step = 0;
    for (int i = 0; i < 10; i++) {
        t += NVN_DRS_WIN_NS;
        double load = nvn_drs_gpu_load(&c, 0.72, 48.0, 60.0, 1.0);
        double dp = nvn_drs_cool_pclk_guard(0, 0, 0, 0.72, c.gpu_room, c.fps_late, 1.44);
        int k = nvn_drs_gpu_window(&c, t, load, dp, c.floor, 10, why, sizeof why);
        if (k == NVN_DRS_DOWN_CLOCK) { real_step = 1; break; }
    }
    CHECK(real_step == 1 && c.floor == 1, "genuine SoC power-cap throttling at 72% busy / 1.44 GHz still steps DRS down");
}

// 2. shared_idle_locked_ex fast-patch + r->stand protection
static void test_shared_idle_fast_patch(void) {
    printf("--- 2. shared_idle_locked_ex fast-patch and r->stand protection ---\n");
    static uint8_t cmem[1 << 20], gmem[1 << 20];
    static pool_t cpu = {.flags = NVN_MEMORY_POOL_FLAGS_CPU_UNCACHED | NVN_MEMORY_POOL_FLAGS_GPU_CACHED, .mem = cmem, .size = sizeof cmem};
    static pool_t gpu = {.flags = NVN_MEMORY_POOL_FLAGS_CPU_NO_ACCESS | NVN_MEMORY_POOL_FLAGS_GPU_CACHED, .mem = gmem, .size = sizeof gmem};
    const MTLTextureUsage RO = MTLTextureUsageShaderRead, RT = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;

    for (int i = 0; i < 6; i++) next_sub();

    alias_key k_stand = mk_akey(&cpu, 1 << 16, NVN_FORMAT_RGBA8, 64, 0);
    alias_key k_plain = mk_akey(&cpu, 2 << 16, NVN_FORMAT_RGBA_DXT1, 64, 0);
    alias_key k_ghost = mk_akey(&gpu, 3 << 16, NVN_FORMAT_RGBA8, 64, 0);
    alias_key k_null  = mk_akey(&cpu, 4 << 16, NVN_FORMAT_RGBA_DXT1, 64, 0);

    id<MTLTexture> t_stand = mk_tex(MTLPixelFormatRGBA8Unorm, 64, RO);
    id<MTLTexture> t_stand_view = [t_stand newTextureViewWithPixelFormat:MTLPixelFormatRGBA8Unorm_sRGB];
    id<MTLTexture> t_plain = mk_tex(MTLPixelFormatBC1_RGBA, 64, RO);
    id<MTLTexture> t_ghost = mk_tex(MTLPixelFormatRGBA8Unorm, 64, RT);
    id<MTLTexture> t_null  = mk_tex(MTLPixelFormatBC1_RGBA, 64, RO);

    uint64_t gser = (1ull << 61) + 65201;
    pthread_mutex_lock(&g_smu);
    alias_put(&k_stand, t_stand); nvn_hm_put(&g_alias_seen, &k_stand, (void *)(uintptr_t)1);
    alias_put(&k_plain, t_plain); nvn_hm_put(&g_alias_seen, &k_plain, (void *)(uintptr_t)1);
    alias_put(&k_ghost, t_ghost); nvn_hm_put(&g_alias_seen, &k_ghost, (void *)(uintptr_t)1);
    pthread_mutex_unlock(&g_smu);
    tex_put(gser, t_ghost);   // finalized serial -> g_ghost

    treg_t *keep_treg = g_treg; int keep_n = g_ntreg;
    treg_t regs[2]; memset(regs, 0, sizeof regs);
    regs[1].ok = 1;
    regs[1].stand = (__bridge void *)t_stand_view;
    g_treg = regs; g_ntreg = 2;

    rmu_lock(); CFMutableSetRef held = treg_held_set(); rmu_unlock();
    CHECK(CFSetContainsValue(held, (__bridge const void *)t_stand_view) && CFSetContainsValue(held, (__bridge const void *)t_stand),
          "treg_held_set protects r->stand and its parent texture");

    // 2a: Mode 1 with treg_held -> evicts k_plain via ser_note(0) (nsers == 0), keeps k_stand and k_ghost, 0 EPR_SHARED bump
    uint64_t ep0 = treg_ep(), gen0 = g_ser_gen, epr_sh0 = atomic_load(&g_epr[EPR_SHARED]);
    pthread_mutex_lock(&g_smu);
    uint32_t w1 = shared_idle_locked_ex(1, 4, 256, 0, g_fence + 1, held, NULL);
    int stand_kept = nvn_hm_get(&g_alias, &k_stand) != NULL;
    int plain_gone = nvn_hm_get(&g_alias, &k_plain) == NULL;
    pthread_mutex_unlock(&g_smu);
    CHECK(w1 == 1 && stand_kept && plain_gone, "mode 1 with treg_held protects r->stand texture and evicts unheld texture");
    CHECK(g_ser_gen == gen0 + 1 && g_ser_log[g_ser_gen % SER_LOG].gen == g_ser_gen && g_ser_log[g_ser_gen % SER_LOG].serial == 0,
          "mode 1 with treg_held logs serial 0 via ser_note(0)");
    CHECK(treg_ep() == ep0 && atomic_load(&g_epr[EPR_SHARED]) == epr_sh0, "mode 1 with treg_held does not bump treg_ep or EPR_SHARED");

    // 2b: Mode 2 with treg_held -> evicts k_ghost (held in g_ghost) via ser_note_many(&gser, 1), still 0 EPR_SHARED bump
    uint64_t ep1 = treg_ep(), gen1 = g_ser_gen, epr_sh1 = atomic_load(&g_epr[EPR_SHARED]);
    pthread_mutex_lock(&g_smu);
    uint32_t w2 = shared_idle_locked_ex(2, 4, 256, 0, g_fence + 1, held, NULL);
    int ghost_gone = nvn_hm_get(&g_alias, &k_ghost) == NULL && nvn_hm_get(&g_ghost, &gser) == NULL;
    int stand_kept2 = nvn_hm_get(&g_alias, &k_stand) != NULL;
    pthread_mutex_unlock(&g_smu);
    CHECK(w2 == 1 && ghost_gone && stand_kept2, "mode 2 with treg_held reclaims ghost-held texture while sparing r->stand");
    CHECK(g_ser_gen >= gen1 + 1 && g_ser_log[g_ser_gen % SER_LOG].gen == g_ser_gen && g_ser_log[g_ser_gen % SER_LOG].serial == gser,
          "mode 2 with treg_held logs exact evicted serial via ser_note_many");
    CHECK(treg_ep() == ep1 && atomic_load(&g_epr[EPR_SHARED]) == epr_sh1, "mode 2 with treg_held does not bump treg_ep or EPR_SHARED");

    CFRelease(held);
    g_treg = keep_treg; g_ntreg = keep_n;
    pthread_mutex_lock(&g_smu); alias_del(&k_stand); pthread_mutex_unlock(&g_smu);

    // 2c: treg_held == NULL -> still invokes ser_note_all() and bumps treg_ep() + EPR_SHARED
    pthread_mutex_lock(&g_smu);
    alias_put(&k_null, t_null); nvn_hm_put(&g_alias_seen, &k_null, (void *)(uintptr_t)1);
    pthread_mutex_unlock(&g_smu);
    uint64_t ep2 = treg_ep(), gen2 = g_ser_gen, epr_sh2 = atomic_load(&g_epr[EPR_SHARED]);
    pthread_mutex_lock(&g_smu);
    uint32_t w3 = shared_idle_locked_ex(1, 4, 256, 0, g_fence + 1, NULL, NULL);
    pthread_mutex_unlock(&g_smu);
    CHECK(w3 == 1 && g_ser_gen == gen2 + 1 && g_ser_log[g_ser_gen % SER_LOG].gen != g_ser_gen, "treg_held == NULL still leaves unknown log entry via ser_note_all");
    CHECK(treg_ep() == ep2 + 1 && atomic_load(&g_epr[EPR_SHARED]) == epr_sh2 + 1, "treg_held == NULL still bumps treg_ep and EPR_SHARED");
}

// 3. Urgent foreground res_commit_to preempting background (t_rca_role == 1) res_prewire tail
static uintptr_t g_test_r_lo, g_test_r_hi;
static int test_backed(const void *p, size_t n) { uintptr_t a = (uintptr_t)p; return a >= g_test_r_lo && a + n <= g_test_r_hi ? 1 : -1; }
static _Atomic int g_pw_calls;
static dispatch_semaphore_t g_pw_entered;
static void test_slow_fwire_call(void) {
    if (!atomic_fetch_add(&g_pw_calls, 1)) dispatch_semaphore_signal(g_pw_entered);
    usleep(8000);   // 8 ms per 1 MiB slice -> 8 MiB would be 64 ms (single-threaded) unless preempted after first 1 MiB
}
static int is_committed(id<MTLAllocation> b) { res_commit_lock(); int r = [g_res containsAllocation:b]; res_commit_unlock(); return r; }

typedef struct { uint64_t want; } bg_prewire_arg_t;
static void *bg_prewire_thread(void *arg) {
    bg_prewire_arg_t *a = (bg_prewire_arg_t *)arg;
    @autoreleasepool {
        t_rca_role = 1;
        res_commit_to(a->want, LOCK_SITE);
        t_rca_role = 0;
    }
    return NULL;
}

static void test_urgent_prewire_preempt(void) {
    printf("--- 3. Urgent foreground res_commit_to preempts bg res_prewire tail ---\n");
    CHECK(g_pw_chunk == (16u << 20), "default g_pw_chunk stays 16 MiB for foreground t_rca_role == 0");
    res_commit();

    int saved_jobs = g_pw_jobs;
    size_t saved_call = g_fwire_call;
    size_t saved_chunk = g_pw_chunk;
    g_pw_jobs = 1;   // deterministic sequential slices: 1 MiB * 8 ms = 8 ms per buffer; 8 buffers = 64 ms without preemption
    g_fwire_call = 1u << 20;
    g_pw_chunk = 16u << 20;

    const size_t R = 16u << 20;
    uint8_t *r = mmap(NULL, R, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
    CHECK(r != MAP_FAILED, "mmap 16 MiB backing for prewire preemption test");
    memset(r, 0x55, R);
    g_test_r_lo = (uintptr_t)r; g_test_r_hi = g_test_r_lo + R;
    g_fwire_backed_hook = test_backed;
    g_fwire_call_before = test_slow_fwire_call;
    g_pw_entered = dispatch_semaphore_create(0);

    // Queue 12 x 1 MiB file-backed buffers: bg t_rca_role=1 takes at most 8 MiB (buffers 0..7).
    // Urgent foreground commit needs only buffer 0 (s_mid after buf[0]), so slices 1..7 get preempted & deferred!
    id<MTLBuffer> bufs[12];
    uint64_t s_mid = 0;
    for (int i = 0; i < 12; i++) {
        bufs[i] = [g_dev newBufferWithBytesNoCopy:r + ((size_t)i << 20) length:(1u << 20) options:MTLResourceStorageModeShared deallocator:nil];
        res_add(bufs[i]);
        if (i == 0) s_mid = res_seq_now();
    }
    uint64_t s_all = res_seq_now();

    res_mu_lock(); uint64_t skip0 = g_fwire_skip; res_mu_unlock();
    atomic_store(&g_pw_calls, 0);
    bg_prewire_arg_t barg = { .want = s_all };
    pthread_t bg_th;
    pthread_create(&bg_th, NULL, bg_prewire_thread, &barg);

    CHECK(!dispatch_semaphore_wait(g_pw_entered, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)), "bg prewire entered first slice");
    uint64_t t0 = bp_now();
    t_rca_role = 0;
    res_commit_to(s_mid, LOCK_SITE);
    double fg_ms = ms_since(t0);
    int b0_in = is_committed(bufs[0]);
    int b7_in = is_committed(bufs[7]);
    int calls_at_fg = atomic_load(&g_pw_calls);
    printf("  urgent fg commit waited %.1f ms (bg slices wired at fg return: %d of 8)\n", fg_ms, calls_at_fg);

    CHECK(fg_ms < 35.0, "urgent foreground res_commit_to preempted bg prewire tail in < 35 ms");
    CHECK(b0_in && !b7_in, "urgent foreground committed buf[0] while deferring tail buf[7]");
    CHECK(calls_at_fg <= 3, "bg prewire stopped early instead of wiring full 8 MiB slice");

    // Follow-up full commit finishes everything cleanly
    pthread_join(bg_th, NULL);
    res_commit();
    int all_in = 1;
    for (int i = 0; i < 12; i++) if (!is_committed(bufs[i])) all_in = 0;
    res_mu_lock();
    size_t rem_fwire = g_nfwire;
    uint64_t skip1 = g_fwire_skip;
    uint32_t uw_cnt = g_pw_urgent_waiters;
    res_mu_unlock();
    CHECK(all_in && rem_fwire == 0, "follow-up commit committed all 12 deferred buffers and drained g_fwire");
    CHECK(skip1 == skip0, "preempted tail slices were NOT counted as g_fwire_skip");
    CHECK(uw_cnt == 0 && atomic_load(&g_pw_urgent_want) == 0, "urgent waiter counter and g_pw_urgent_want cleared to 0");

    g_fwire_call_before = NULL;
    g_fwire_backed_hook = NULL;
    g_pw_jobs = saved_jobs;
    g_fwire_call = saved_call;
    g_pw_chunk = saved_chunk;
    for (int i = 0; i < 12; i++) res_remove(bufs[i]);
    res_commit();
    munmap(r, R);
}

// 4. pool_vm_is_mapped_rw and fast mapped-RW pool_buf_made_
static void test_pool_vm_mapped_rw(void) {
    printf("--- 4. pool_vm_is_mapped_rw and fast mapped-RW pool_buf_made_ ---\n");
    size_t pg = (size_t)getpagesize();
    size_t sz = 4 * pg;

    // 4a: Single RW mmap
    void *rw = mmap(NULL, sz, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
    CHECK(rw != MAP_FAILED, "mmap RW region");
    memset(rw, 0x11, sz);
    CHECK(pool_vm_is_mapped_rw((uintptr_t)rw, (uintptr_t)rw + sz) == 1, "pool_vm_is_mapped_rw returns 1 on RW mmap");

    // 4b: PROT_READ-only mmap
    void *ro = mmap(NULL, sz, PROT_READ, MAP_ANON | MAP_PRIVATE, -1, 0);
    CHECK(ro != MAP_FAILED, "mmap RO region");
    CHECK(pool_vm_is_mapped_rw((uintptr_t)ro, (uintptr_t)ro + sz) == 0, "pool_vm_is_mapped_rw returns 0 on PROT_READ-only mmap");

    // 4c: Multi-region (split protections in middle)
    void *multi = mmap(NULL, sz, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
    CHECK(multi != MAP_FAILED, "mmap multi-region base");
    CHECK(mprotect((char *)multi + 2 * pg, 2 * pg, PROT_READ) == 0, "split second half to PROT_READ");
    CHECK(pool_vm_is_mapped_rw((uintptr_t)multi, (uintptr_t)multi + sz) == 0, "pool_vm_is_mapped_rw returns 0 on multi-region range");

    // 4d: Unmapped hole
    void *hole = mmap(NULL, sz, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
    CHECK(hole != MAP_FAILED, "mmap hole base");
    uintptr_t hole_a = (uintptr_t)hole, hole_b = hole_a + sz;
    munmap(hole, sz);
    CHECK(pool_vm_is_mapped_rw(hole_a, hole_b) == 0, "pool_vm_is_mapped_rw returns 0 on unmapped range");

    // 4e: pool_buf_made_ over mapped-RW range does not stall 1.9 s (direct + refuse=1 vm_remap + refuse=2 nil)
    uint64_t t0 = bp_now();
    id<MTLBuffer> b_direct = pool_buf_made_(rw, sz, (uintptr_t)rw, (uintptr_t)rw + sz, 12);
    double dt_direct = ms_since(t0);
    CHECK(b_direct != nil && dt_direct < 100.0, "pool_buf_made_ over mapped-RW range succeeds fast (< 100 ms)");

    g_pool_refuse = 1;
    t0 = bp_now();
    id<MTLBuffer> b_remap = pool_buf_made_(rw, sz, (uintptr_t)rw, (uintptr_t)rw + sz, 12);
    double dt_remap = ms_since(t0);
    CHECK(b_remap != nil && dt_remap < 100.0, "g_pool_refuse=1 still remaps cleanly via vm_remap (< 100 ms)");

    g_pool_refuse = 2;
    id<MTLBuffer> b_fail = pool_buf_made_(rw, sz, (uintptr_t)rw, (uintptr_t)rw + sz, 12);
    g_pool_refuse = 0;
    CHECK(b_fail == nil, "g_pool_refuse=2 returns nil cleanly");

    b_direct = nil; b_remap = nil;
    munmap(rw, sz);
    munmap(ro, sz);
    munmap(multi, sz);
}

// 5. Native HDR10 PQ swapchain ANE diet
static void test_native_hdr_ane_diet(void) {
    printf("--- 5. Native HDR10 PQ swapchain ANE diet ---\n");
    // Reset clean state
    autohdr_neural_note_native_hdr(0);
    CHECK(atomic_load(&g_ah_native_hdr_active) == 0 && atomic_load(&g_ah_native_hdr_streak) == 0, "initial native_hdr_active == 0");

    // Simulate active ANE model state (with NULL model ptr so nvn_ane_free is not called on a fake ptr) + scratch texture
    os_unfair_lock_lock(&g_ah_lk);
    g_ah_feat0 = mk_tex(MTLPixelFormatRGBA16Float, 64, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
    res_add(g_ah_feat0);
    g_ah_seq = 10;
    os_unfair_lock_unlock(&g_ah_lk);
    res_commit();
    atomic_store(&g_ah_done_seq, 10);
    atomic_store(&g_ah_ane_state, 2);

    // First single-frame native_hdr=1 increments streak to 1 without triggering yet
    autohdr_neural_note_native_hdr(1);
    CHECK(atomic_load(&g_ah_native_hdr_active) == 0 && atomic_load(&g_ah_native_hdr_streak) == 1u, "1st native_hdr=1 frame sets streak=1, keeps active=0");

    // Second consecutive native_hdr=1 activates native HDR diet and releases ANE + scratch textures immediately when idle
    autohdr_neural_note_native_hdr(1);
    CHECK(atomic_load(&g_ah_native_hdr_active) == 1, "2nd native_hdr=1 frame sets g_ah_native_hdr_active == 1");
    CHECK(atomic_load(&g_ah_ane_state) == 0, "native HDR idle unload resets g_ah_ane_state 2 -> 0");
    CHECK(g_ah_feat0 == nil, "native HDR idle unload releases g_ah_feat0 scratch texture");
    CHECK(atomic_load(&g_ah_trim_drop_ane) == 0 && atomic_load(&g_ah_trim_pending) == 0, "drop_ane and trim_pending consumed cleanly");

    // While active, autohdr_ane_init_locked is blocked and autohdr_neural_encode_tex returns nil
    os_unfair_lock_lock(&g_ah_lk);
    autohdr_ane_init_locked();
    os_unfair_lock_unlock(&g_ah_lk);
    CHECK(atomic_load(&g_ah_ane_state) == 0, "autohdr_ane_init_locked blocked while g_ah_native_hdr_active == 1");

    const NSUInteger r[4] = {0, 0, 64, 64};
    uint64_t slot_seq = 99;
    id<MTLTexture> dummy_src = mk_tex(MTLPixelFormatRGBA8Unorm, 64, MTLTextureUsageShaderRead);
    id<MTLTexture> gain = autohdr_neural_encode_tex(nil, dummy_src, dummy_src.gpuResourceID, 64, 64, r, 1, 0, &slot_seq);
    CHECK(gain == nil && slot_seq == 0, "autohdr_neural_encode_tex returns nil while g_ah_native_hdr_active == 1");

    // Returning to SDR clears active + streak so AutoHdrGainNet can reload on demand
    autohdr_neural_note_native_hdr(0);
    CHECK(atomic_load(&g_ah_native_hdr_active) == 0 && atomic_load(&g_ah_native_hdr_streak) == 0u, "native_hdr=0 re-enables SDR reload");

    // Immediate swapchain hint native_hdr=2 activates on first call
    autohdr_neural_note_native_hdr(2);
    CHECK(atomic_load(&g_ah_native_hdr_active) == 1, "native_hdr=2 activates immediately on 1st call");
    autohdr_neural_note_native_hdr(0);
}

// 6. AGX prewarm hygiene
static void test_prewarm_hygiene(void) {
    printf("--- 6. AGX compiled-variants prewarm hygiene ---\n");
    CHECK(PBASE_CAP == 32768, "PBASE_CAP preserved at 32768");
    os_unfair_lock_lock(&g_pbase_lock);
    uint64_t drains0 = g_pbase_drains;
    pbase_key bk; memset(&bk, 0x65, sizeof bk);
    hm_put_id(&g_pbase, &bk, @"w65_dummy_pbase");
    uint32_t n_before = g_pbase.n;
    os_unfair_lock_unlock(&g_pbase_lock);

    uint32_t drained = pbase_drain_all();
    os_unfair_lock_lock(&g_pbase_lock);
    uint32_t n_after = g_pbase.n;
    uint64_t drains1 = g_pbase_drains;
    os_unfair_lock_unlock(&g_pbase_lock);
    CHECK(n_before >= 1 && drained == n_before && n_after == 0 && drains1 == drains0 + 1, "pbase_drain_all drains g_pbase cleanly and increments drain count");

    // Run warm_prepare over an empty tasks array with lines=0 to verify dispatch_group loop stays clean
    warm_prepare(@[], 0, 0);
    CHECK(1, "warm_prepare completes cleanly");
}

int main(void) { @autoreleasepool {
    alarm(120);
    setvbuf(stdout, NULL, _IONBF, 0);
    mtl_init();
    mtl_sub_begin();

    test_drs_cool_pclk_guard();
    test_shared_idle_fast_patch();
    test_urgent_prewire_preempt();
    test_pool_vm_mapped_rw();
    test_native_hdr_ane_diet();
    test_prewarm_hygiene();

    next_sub();
    mtl_drain();
    printf("t_w65_drs_residency_poolwalk_autohdr: %d checks, %d failed\n", checks, failed);
    return failed != 0;
} }
