// Bare zero-timeout nvnSyncWait poll loops held on their fence (hle_nvn.c ssw_hold, sync_wait_plain; DM_NVN_SYNCSPIN_WAKE; NX18-X2.0 s1-ghidra-2026-11-29.md E7), on the real NVN
// sync wait, the real fence wait (nvn_mtl.m mtl_wait) and real threads. A "game" thread polls nvnSyncWait(sync, 0) in a loop with nothing between, as Bayonetta 3's readback job does
// (main+0xb986d4..+0xb986dc around main+0xd02e80). Checked:
//  1. =0 (the negative control of the switch): every poll answers at once, none gives its core away;
//  2. on (unset): the first SSW_K polls of a run answer at once; from the next, each unreached poll waits for its fence, its core given away, up to 1 ms, then TIMEOUT_EXPIRED;
//  3. a fence behind a gate on the Metal queue (the GPU's own signal): the poll loop ends soon after the gate opens, in a handful of polls, not thousands;
//  4. what starts a new run is no hold: an SVC between two polls (dm_thread_svc_seq, a stand-in here), another fence, a gap of more than 50 µs;
//  5. no lost wakeup: 2,000 rounds whose completion (post_complete, the one place the fence word moves) lands 0-40 µs after the held poll begins, or at once as it begins: a held poll whose
//     wait ended at its timer and only then found its fence reached, though the completion had returned well before, is a lost wakeup (a test hook, MW_TEST_TIMEDOUT, tells it from a
//     waiter that ran late);
//  6. the detector's negative control: the fence word moved without post_complete's broadcast (a wake left out on purpose) is caught by the same check (most of 20: a completer run
//     late on a loaded machine can store after the bound), so the check in 5 can see a lost wakeup;
//  7. the "[nvn] sync poll holds" text counts the holds by how they ended, then starts again.
// The bounds are loose enough for a loaded machine
static __thread int t_timedout;   // the fence wait's last pass ended at its timer, not by a broadcast (nvn_mtl.m MW_TEST_TIMEDOUT)
#define MW_TEST_TIMEDOUT() (t_timedout = 1)
#define nvn_game_fps nvn_game_fps_mtl_default
#include "../nvn/nvn_mtl.m"
#include "t_mtl4.h"
#undef nvn_game_fps
#define g_ft g_ft_hle
#include "../nvn/hle_nvn.c"
#undef g_ft
void *front_metal_layer(void) { return NULL; }
module_t *module_of(const void *p) { (void)p; return NULL; }
module_t *g_mod; int g_nmod;
void svc_thread_dump(void) {}
uint64_t now_ns(void) { return bp_now(); }
extern _Atomic int gw_enter, gw_leave, dw_enter, dw_leave, gw_det; extern _Atomic unsigned gw_hold_us; extern _Atomic uint64_t gw_enter_ns;
extern _Atomic uint64_t gw_svc_seq;   // t_gpu_wait_hold.c's dm_thread_svc_seq (hle_thread.c's per-thread SVC count): bumped where the "game" makes an SVC between two polls
static int checks, failed;
#define CHECK(c, ...) do { checks++; int ok_ = !!(c); failed += !ok_; printf("%s ", ok_ ? "PASS" : "FAIL"); printf(__VA_ARGS__); printf("\n"); } while (0)
static NVNdevice dev; static NVNqueue queue;
static void ssw_set(const char *v) { if (v) setenv("DM_NVN_SYNCSPIN_WAKE", v, 1); else unsetenv("DM_NVN_SYNCSPIN_WAKE"); atomic_store(&g_ssw_mode, -1); t_ssw_n = 0; }
static NVNsyncWaitResult poll(sync_t *s) { return h_nvnSyncWait((NVNsync *)s, 0); }
// A fence the queue never submitted: its wait is the completion lock's (post_complete's store and broadcast under g_mu), not the GPU's signal
static uint64_t next_far(void) { return atomic_load(&g_done) > g_fence ? atomic_load(&g_done) + 1 : g_fence + 1; }

static _Atomic uint64_t pub_at, pub_ns, pub_f; static _Atomic int pub_go, quit, pub_plain;   // the completer: fence pub_f at pub_at; pub_ns when its store was done; pub_plain: no broadcast
static void *completer(void *arg) {
    (void)arg;
    while (!atomic_load(&quit)) {
        if (!atomic_load(&pub_go)) continue;
        uint64_t at = atomic_load(&pub_at); while (bp_now() < at) { }
        if (atomic_load(&pub_plain)) { pthread_mutex_lock(&g_mu); g_done = atomic_load(&pub_f); pthread_mutex_unlock(&g_mu); }   // the word moved, its broadcast left out
        else post_complete(atomic_load(&pub_f), 0, 0);
        atomic_store(&pub_ns, bp_now()); atomic_store(&pub_go, 0);
    }
    return NULL;
}
// One round: SSW_K quick polls of fence f, then the held poll with the completion at `delay` ns after it begins (negative: at once). 1 when that hold was lost: its wait ended at its
// timer (MW_TEST_TIMEDOUT), not by the completion's broadcast, and found the fence reached then, though the completion had returned more than 300 µs before that timer was due. A
// waiter woken by the broadcast but run late on a loaded machine is not counted (its wait returned by the broadcast), nor a hold that expired (its last look under the lock came
// before the store). *how 0 reached at once, 1 reached in the hold, 2 expired
static int round_once(sync_t *s, int64_t delay, int *how) {
    uint64_t f = s->fence;
    for (int k = 0; k < SSW_K; k++) if (poll(s) != NVN_SYNC_WAIT_RESULT_TIMEOUT_EXPIRED) { *how = 0; return 0; }
    uint64_t t0 = bp_now(); atomic_store(&pub_f, f); atomic_store(&pub_at, (uint64_t)((int64_t)t0 + delay)); atomic_store(&pub_go, 1);
    t_timedout = 0; NVNsyncWaitResult r = poll(s); uint64_t t1 = bp_now();
    while (atomic_load(&pub_go)) { }
    uint64_t p = atomic_load(&pub_ns);
    *how = r == NVN_SYNC_WAIT_RESULT_TIMEOUT_EXPIRED ? 2 : t1 - t0 < 20000 && p <= t0 ? 0 : 1;
    if (r == NVN_SYNC_WAIT_RESULT_TIMEOUT_EXPIRED) while (poll(s) == NVN_SYNC_WAIT_RESULT_TIMEOUT_EXPIRED) { }   // completed after the bound: the next poll finds it
    return r != NVN_SYNC_WAIT_RESULT_TIMEOUT_EXPIRED && t_timedout && p + 300000 < t0 + SSW_BOUND_NS;
}

int main(void) { @autoreleasepool {
    alarm(120); setbuf(stdout, NULL);
    setenv("DM_PRESENT_SNAP", "0", 1); setenv("DM_PRESENT_HZ", "0", 1); setenv("DM_RT", "0", 1); setenv("DM_FRAME_WG", "0", 1);
    mtl_init();
    NVNdeviceBuilder db = {0}; h_nvnDeviceBuilderSetDefaults(&db); CHECK(h_nvnDeviceInitialize(&dev, &db), "device initialized");
    NVNqueueBuilder qb = {0}; h_nvnQueueBuilderSetDefaults(&qb); h_nvnQueueBuilderSetDevice(&qb, &dev);
    CHECK(h_nvnQueueInitialize(&queue, &qb), "queue initialized");
    mtl_sub_begin(); CHECK(mtl_wait(mtl_sub_commit(), 2000000000ull), "a first submission completed");

    // 1. =0: a poll loop on an unreached fence answers every poll at once and keeps its core
    ssw_set("0");
    sync_t far = {MAGIC('S', 'Y', 'N', 'C'), 1, next_far()};
    int e0 = gw_enter; uint64_t t0 = bp_now(); int expired = 0;
    for (int i = 0; i < 200; i++) expired += poll(&far) == NVN_SYNC_WAIT_RESULT_TIMEOUT_EXPIRED;
    uint64_t took = bp_now() - t0;
    CHECK(expired == 200 && gw_enter == e0 && took < 20000000ull, "=0: 200 polls of an unreached fence answer at once (%.2f ms in all) and none gives its core away", took / 1e6);

    // 2. on: the first SSW_K at once, then each held up to its bound
    ssw_set(NULL); e0 = gw_enter;
    uint64_t q[SSW_K + 3]; NVNsyncWaitResult qr[SSW_K + 3];
    for (int i = 0; i < SSW_K + 3; i++) { uint64_t a = bp_now(); qr[i] = poll(&far); q[i] = bp_now() - a; }
    int quick = 1; for (int i = 0; i < SSW_K; i++) quick &= qr[i] == NVN_SYNC_WAIT_RESULT_TIMEOUT_EXPIRED && q[i] < 200000;
    int held = 1; for (int i = SSW_K; i < SSW_K + 3; i++) held &= qr[i] == NVN_SYNC_WAIT_RESULT_TIMEOUT_EXPIRED && q[i] >= 900000 && q[i] < 6000000;
    CHECK(quick, "on: the first %d polls of a run answer at once (the longest %.1f µs)", SSW_K, (q[0] > q[SSW_K - 1] ? q[0] : q[SSW_K - 1]) / 1e3);
    CHECK(held && gw_enter == e0 + 3 && gw_leave >= e0 + 3, "  the next three each wait for the fence up to 1 ms (%.2f, %.2f, %.2f ms), their core given away, then TIMEOUT_EXPIRED", q[SSW_K] / 1e6, q[SSW_K + 1] / 1e6, q[SSW_K + 2] / 1e6);
    char line[160]; nvn_ssw_text(line, sizeof line);

    // 3. the GPU's signal: a fence behind a gate on the Metal queue; the loop ends soon after the gate opens, in few polls
    {
        id<MTLSharedEvent> gate = [g_dev newSharedEvent]; if (!gate) exit(2);
        [g_q4 waitForEvent:gate value:1]; mtl_sub_begin(); uint64_t f = mtl_sub_commit();
        sync_t s = {MAGIC('S', 'Y', 'N', 'C'), 1, f}; t_ssw_n = 0;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 20000000ll), dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ gate.signaledValue = 1; });
        uint64_t a = bp_now(); int n = 0; NVNsyncWaitResult r;
        do { r = poll(&s); n++; } while (r == NVN_SYNC_WAIT_RESULT_TIMEOUT_EXPIRED && bp_now() - a < 2000000000ull);
        double ms = (bp_now() - a) / 1e6;
        CHECK(r == NVN_SYNC_WAIT_RESULT_ALREADY_SIGNALED && n <= SSW_K + (int)ms + 8, "the GPU's signal: a loop on a fence behind a gate opened at 20 ms ends at %.1f ms after %d polls (a spin would make thousands)", ms, n);
    }

    // 4. no hold where a run starts again: an SVC between, another fence, a gap
    {
        sync_t s = {MAGIC('S', 'Y', 'N', 'C'), 1, next_far()}; t_ssw_n = 0; e0 = gw_enter;
        uint64_t a = bp_now();
        for (int i = 0; i < 40; i++) { poll(&s); atomic_fetch_add(&gw_svc_seq, 1); }
        CHECK(gw_enter == e0 && bp_now() - a < 20000000ull, "an SVC between each two polls: no poll held");
        sync_t s2 = {MAGIC('S', 'Y', 'N', 'C'), 1, s.fence + 1}; a = bp_now();
        for (int i = 0; i < 40; i++) poll(i & 1 ? &s2 : &s);
        CHECK(gw_enter == e0 && bp_now() - a < 20000000ull, "two fences polled in turn: no poll held");
        a = bp_now();
        for (int i = 0; i < 12; i++) { poll(&s); uint64_t u = bp_now(); while (bp_now() - u < 80000) { } }
        CHECK(gw_enter == e0, "a gap of 80 µs between polls: no poll held (%.2f ms)", (bp_now() - a) / 1e6);
    }

    // 5. no lost wakeup: the completion races the held poll's start
    pthread_t th; pthread_create(&th, NULL, completer, NULL);
    int rounds = 2000, lost = 0, n_how[3] = {0}; uint64_t c0 = g_ssw_n[0], c1 = g_ssw_n[1];
    for (int i = 0; i < rounds; i++) {
        sync_t s = {MAGIC('S', 'Y', 'N', 'C'), 1, next_far()}; t_ssw_n = 0;
        int64_t d = i % 4 == 3 ? -(int64_t)(arc4random_uniform(20000)) : (int64_t)(i & 1 ? arc4random_uniform(40000) : arc4random_uniform(5000));
        int how; lost += round_once(&s, d, &how); n_how[how]++;
    }
    printf("  %d racing rounds: reached at the held poll's start %d, in its hold %d, expired %d; lost %d; holds counted reached %llu, expired %llu\n", rounds, n_how[0], n_how[1], n_how[2], lost,
           (unsigned long long)(g_ssw_n[0] - c0), (unsigned long long)(g_ssw_n[1] - c1));
    CHECK(lost == 0 && n_how[1] > rounds / 2 && n_how[2] < rounds / 20, "no lost wakeup in %d rounds with the completion on both sides of the hold's start", rounds);

    // 6. the detector's negative control: the word moved with its broadcast left out is found late, at the hold's bound
    atomic_store(&pub_plain, 1); int caught = 0;
    for (int i = 0; i < 20; i++) { sync_t s = {MAGIC('S', 'Y', 'N', 'C'), 1, next_far()}; t_ssw_n = 0; int how; caught += round_once(&s, 50000, &how); }
    atomic_store(&pub_plain, 0); atomic_store(&quit, 1); pthread_join(th, NULL);
    CHECK(caught >= 14, "negative control: a completion without its wake is found late by the same check (%d of 20)", caught);

    // 7. the holds' text
    size_t n = nvn_ssw_text(line, sizeof line); printf("  text: \"%s\"\n", line);
    CHECK(n && strstr(line, "polls held: the fence reached in ") && strstr(line, "still unreached after 1 ms in "), "the sync poll holds text counts the holds by how they ended");
    CHECK(nvn_ssw_text(line, sizeof line) == 0, "  and starts again");
    printf("t_syncspin_wake: %d checks, %d failed\n", checks, failed); return failed != 0;
} }
