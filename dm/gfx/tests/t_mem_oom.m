// A GPU out-of-memory command buffer failure asks for a critical memory trim (nvn_mtl.m res_top_once, oom_trim_ask, DM_MEMORY_OOM_TRIM; ported from kid-with-sword-remake
// dd434b17, cheemu21, MIT). Another command buffer error asks nothing. The first out-of-memory failure raises the trim request to critical (2), and the next submission's start
// trims at level 2, once: the failures of the same burst inside the gap ask nothing more (counted as held), so they make one trim, not one each. A pending warning (1) or footprint
// cap trim (TRIM_FOOT) is raised to critical. With DM_MEMORY_OOM_TRIM=0, or DM_MEMORY_TRIM=0, nothing is asked. At most 32 failures in all: the 33rd within a minute ends the game.
// A critical trim gives malloc's free pages back (relief_at_critical, DM_MEMORY_RELIEF; the same kws commit) once a critical spell, on a utility queue: not again at the next
// critical trim, nor at a warning's; again after the pressure went back to normal (mtl_pressure(0)) or a minute after the last one. None with DM_MEMORY_RELIEF=0 or DM_MEMORY_TRIM=0
#include "../nvn/nvn_mtl.m"
void *front_metal_layer(void) { return NULL; }
module_t *module_of(const void *p) { (void)p; return NULL; }
module_t *g_mod; int g_nmod;
void svc_thread_dump(void) {}
uint64_t now_ns(void) { return bp_now(); }
static int checks, failed;
#define CHECK(c, label) do { checks++; if (!(c)) { failed++; fprintf(stderr, "FAIL: %s (line %d)\n", label, __LINE__); } else printf("PASS: %s\n", label); } while (0)
static NSError *cb_error(int oom) {   // the description Metal gives a command buffer that ran out of GPU memory, or another execution error
    return [NSError errorWithDomain:MTLCommandBufferErrorDomain code:oom ? MTLCommandBufferErrorOutOfMemory : MTLCommandBufferErrorInternal
                           userInfo:@{NSLocalizedDescriptionKey: oom ? @"Execution of the command buffer was aborted due to an error during execution. Insufficient Memory (00000008:kIOGPUCommandBufferCallbackErrorOutOfMemory)"
                                                                     : @"Execution of the command buffer was aborted due to an error during execution. Internal Error (0000000e:Internal Error)"}];
}
static void sub(void) { @autoreleasepool { mtl_sub_begin(); mtl_wait(mtl_sub_commit(), 5000000000ull); } }
static int relief_settled(uint64_t n) { for (int i = 0; i < 500 && atomic_load(&g_relief_done) < n; i++) usleep(2000); return atomic_load(&g_relief_done) == n; }   // the utility queue's relief has run
int main(void) { @autoreleasepool {
    mtl_init();
    int on = (!getenv("DM_MEMORY_OOM_TRIM") || atoi(getenv("DM_MEMORY_OOM_TRIM"))) && (!getenv("DM_MEMORY_TRIM") || atoi(getenv("DM_MEMORY_TRIM")));
    sub(); atomic_store(&g_trim_req, 0);
    uint64_t n0 = atomic_load(&g_trim_n);
    // 1. another error asks nothing
    res_top_once(cb_error(0));
    CHECK(atomic_load(&g_trim_req) == 0 && atomic_load(&g_oom_trim_n) == 0, "another command buffer error: no trim asked");
    // 2. the first out-of-memory failure asks for a critical trim, run at the next submission's start
    res_top_once(cb_error(1));
    CHECK(atomic_load(&g_trim_req) == (on ? 2 : 0) && atomic_load(&g_oom_trim_n) == (uint64_t)on, on ? "GPU out of memory: a critical trim is asked" : "off: no trim asked");
    CHECK(atomic_load(&g_trim_n) == n0, "nothing trimmed before a submission starts");
    // 3. the rest of the burst (20 more failures inside the gap): no more asks, counted as held
    for (int i = 0; i < 20; i++) res_top_once(cb_error(1));
    CHECK(atomic_load(&g_oom_trim_n) == (uint64_t)on && atomic_load(&g_oom_trim_held) == (on ? 20u : 0u), on ? "the same burst's 20 failures ask nothing more (held)" : "off: none held either");
    sub();
    CHECK(atomic_load(&g_trim_req) == 0, "the request is taken");
    CHECK(atomic_load(&g_trim_n) == n0 + (uint64_t)on && (!on || g_trim_last_lv == 2), on ? "the next submission's start trimmed once, at level 2 (critical)" : "off: no trim");
    sub(); sub();
    CHECK(atomic_load(&g_trim_n) == n0 + (uint64_t)on, "21 failures: one trim, not one each");
    // 4. after the gap: a pending footprint cap trim and a pending warning are raised to critical
    g_oom_trim_gap_ns = 1000000; usleep(3000);
    atomic_store(&g_trim_req, TRIM_FOOT);
    res_top_once(cb_error(1));
    CHECK(atomic_load(&g_trim_req) == (on ? 2 : TRIM_FOOT), on ? "after the gap: a pending footprint cap trim becomes critical" : "off: the footprint cap trim stays");
    CHECK(atomic_load(&g_oom_trim_n) == (on ? 2u : 0u) && atomic_load(&g_oom_trim_held) == 0, on ? "a new ask, the held count reset" : "off: no ask");
    usleep(3000); atomic_store(&g_trim_req, 1);
    res_top_once(cb_error(1));
    CHECK(atomic_load(&g_trim_req) == (on ? 2 : 1), on ? "a pending warning trim becomes critical" : "off: the warning stays");
    sub();
    CHECK(atomic_load(&g_trim_req) == 0 && atomic_load(&g_trim_n) == n0 + (on ? 2u : 1u) && g_trim_last_lv == (on ? 2 : 1), on ? "and runs at level 2" : "off: the warning trim runs at level 1");
    // 5. a critical request already there stays critical (a lower level does not lower it)
    usleep(3000); atomic_store(&g_trim_req, 2);
    res_top_once(cb_error(1));
    CHECK(atomic_load(&g_trim_req) == 2, "a pending critical request stays critical");
    atomic_store(&g_trim_req, 0);
    // 6. malloc's free pages at a critical trim, once a critical spell
    int trim_on = !getenv("DM_MEMORY_TRIM") || atoi(getenv("DM_MEMORY_TRIM")), rel = trim_on && (!getenv("DM_MEMORY_RELIEF") || atoi(getenv("DM_MEMORY_RELIEF")));
    relief_settled(atomic_load(&g_relief_n));   // the critical trims above gave theirs (the out-of-memory spell's): done before the counts start again
    mtl_pressure(0); atomic_store(&g_relief_n, 0); atomic_store(&g_relief_done, 0);
    { void *junk[256]; for (int i = 0; i < 256; i++) { junk[i] = malloc(64 << 10); memset(junk[i], 1, 64 << 10); } for (int i = 0; i < 256; i++) free(junk[i]); }   // 16 MB freed: pages malloc may keep
    mtl_pressure(2); sub();
    CHECK(atomic_load(&g_relief_n) == (uint64_t)rel && relief_settled(rel), rel ? "critical pressure: the trim has malloc give its free pages back, off the submit thread" : "off: no relief");
    printf("malloc gave back %.1f MB\n", atomic_load(&g_relief_bytes) / 1048576.0);
    mtl_pressure(2); sub();
    CHECK(atomic_load(&g_relief_n) == (uint64_t)rel, "a second critical trim in the same spell: no relief");
    mtl_pressure(1); sub();
    CHECK(atomic_load(&g_relief_n) == (uint64_t)rel, "a warning's trim: no relief");
    mtl_pressure(0); mtl_pressure(2); sub();
    CHECK(atomic_load(&g_relief_n) == 2u * rel && relief_settled(2u * rel), rel ? "back to normal, then critical again: a new spell, a new relief" : "off: none");
    atomic_store(&g_trim_req, 2); sub();
    CHECK(atomic_load(&g_relief_n) == 2u * rel, "an out-of-memory spell's next critical trim inside a minute: no relief");
    g_relief_t -= RELIEF_SPELL_NS; atomic_store(&g_trim_req, 2); sub();
    CHECK(atomic_load(&g_relief_n) == 3u * rel && relief_settled(3u * rel), rel ? "a minute after the last, with no back-to-normal: a new relief" : "off: none");
    printf("t_mem_oom: %d checks, %d failed\n", checks, failed);
    return failed != 0;
} }
