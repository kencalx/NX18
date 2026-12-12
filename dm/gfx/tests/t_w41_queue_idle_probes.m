// Wave 41 Track 2 (W41-2): Adaptive mapped_event_wait backoff with raw-store self-learning
// and coalesced Mach MIG traps (TASK_EVENTS_INFO + THREAD_BASIC_INFO) in nq_cost_begin / nq_cost_end_role.
//   1. Parked unlearned NQ_EVENT idle backoff: sleeps 140 ms on an un-signaled word, verifies
//      nq_event_polls increased by <= 9 (instead of ~130+ at fixed 1 ms), then signals via
//      nvn_event_publish and verifies wake latency < 5 ms without falsely learning the word.
//   2. Raw guest CPU memory store (*word = target without nvn_event_publish): verifies first
//      raw store wakes <= 15 ms, learns the word into nq_raw_words, and a second raw store
//      after 30 ms parked wakes <= 5 ms.
//   3. nq_cost_begin / nq_cost_end_role in mode 1 (10,000 iterations): verifies exact CPU ns,
//      retired instructions, cycles, >100x fewer Mach MIG traps, slow-scope (>= 250 us) trap
//      sampling, and clear ns/scope wall speedup vs mode 2 (DM_NVN_SUBMIT_PROBES=full).
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <mach/mach.h>
#include <stdlib.h>
#include <unistd.h>

static __thread unsigned t_thread_info_n, t_task_info_n;
#define thread_info(t, f, i, n) (t_thread_info_n++, (thread_info)(t, f, i, n))
#define task_info(t, f, i, n) (t_task_info_n++, (task_info)(t, f, i, n))

#define nvn_game_fps nvn_game_fps_mtl_default
#define nvn_game_present_itv nvn_game_present_itv_mtl_default
#include "../nvn/nvn_mtl.m"
#undef nvn_game_present_itv
#undef nvn_game_fps
#define g_ft g_ft_hle
#include "../nvn/hle_nvn.c"
#undef g_ft
#undef task_info
#undef thread_info

#define P(name) ((NVNT_##name)nvn_lookup(#name))
void *front_metal_layer(void) { return NULL; }
module_t *module_of(const void *p) { (void)p; return NULL; }
module_t *g_mod; int g_nmod;
void svc_thread_dump(void) {}
uint64_t now_ns(void) { return bp_now(); }

static int checks, failed;
#define CHECK(c, label) do { \
    int ok_ = !!(c); checks++; failed += !ok_; \
    printf("%s: %s\n", ok_ ? "PASS" : "FAIL", (label)); \
    fflush(stdout); \
} while (0)

static int wait_event_parked(volatile uint32_t *word, uint64_t timeout_ns) {
    uint64_t t0 = now_ns();
    for (;;) {
        int parked = 0;
        pthread_mutex_lock(&nq_mu);
        for (nq_queue *p = nq_queues; p; p = p->next) {
            nq_node *n = (p->first && p->first->first) ? p->first->first : NULL;
            if (n && n->kind == NQ_EVENT && n->waiting && n->event == word) { parked = 1; break; }
        }
        pthread_mutex_unlock(&nq_mu);
        if (parked) return 1;
        if (now_ns() - t0 >= timeout_ns) return 0;
        usleep(200);
    }
}

static int word_is_raw_known(volatile uint32_t *word) {
    pthread_mutex_lock(&nq_mu);
    int k = nq_raw_is_known(word);
    pthread_mutex_unlock(&nq_mu);
    return k;
}

static NVNcommandHandle record_wait_and_fence(NVNcommandBuffer *cb, NVNmemoryPool *pool, ptrdiff_t off,
                                              const NVNevent *ev, uint32_t target, NVNsync *sync) {
    P(nvnCommandBufferAddCommandMemory)(cb, pool, off, 4096);
    P(nvnCommandBufferBeginRecording)(cb);
    if (ev) P(nvnCommandBufferWaitEvent)(cb, ev, NVN_EVENT_WAIT_MODE_EQUAL, target);
    P(nvnCommandBufferFenceSync)(cb, sync, NVN_SYNC_CONDITION_ALL_GPU_COMMANDS_COMPLETE, 0);
    return P(nvnCommandBufferEndRecording)(cb);
}

static int sync_ok(NVNsyncWaitResult r) {
    return r == NVN_SYNC_WAIT_RESULT_ALREADY_SIGNALED || r == NVN_SYNC_WAIT_RESULT_CONDITION_SATISFIED;
}

int main(void) { @autoreleasepool {
    if (setvbuf(stdout, NULL, _IONBF, 0)) abort();
    setenv("DM_PSO_PREPARE", "0", 1);
    // Ensure diagnostic 1 ms EVWAIT_TRACE override is off so adaptive idle backoff is exercised.
    atomic_store_explicit(&nq_evt, 0, memory_order_relaxed);
    mtl_init();

    NVNdevice dev; NVNdeviceBuilder db = {0};
    P(nvnDeviceBuilderSetDefaults)(&db); P(nvnDeviceBuilderSetFlags)(&db, 0);
    CHECK(P(nvnDeviceInitialize)(&dev, &db), "device initialized");

    uint8_t *pool_mem = NULL;
    CHECK(!posix_memalign((void **)&pool_mem, (size_t)getpagesize(), 65536), "pool storage allocated");
    if (!pool_mem) return 2;
    memset(pool_mem, 0, 65536);

    NVNmemoryPool pool; NVNmemoryPoolBuilder pb = {0};
    P(nvnMemoryPoolBuilderSetDefaults)(&pb);
    P(nvnMemoryPoolBuilderSetDevice)(&pb, &dev);
    P(nvnMemoryPoolBuilderSetFlags)(&pb, 0x24);
    P(nvnMemoryPoolBuilderSetStorage)(&pb, pool_mem, 65536);
    CHECK(P(nvnMemoryPoolInitialize)(&pool, &pb), "memory pool initialized");

    NVNqueue q; NVNqueueBuilder qb = {0};
    P(nvnQueueBuilderSetDefaults)(&qb); P(nvnQueueBuilderSetDevice)(&qb, &dev);
    CHECK(P(nvnQueueInitialize)(&q, &qb), "NVN queue initialized");

    NVNcommandBuffer cb;
    CHECK(P(nvnCommandBufferInitialize)(&cb, &dev), "command buffer initialized");

    NVNevent ev1, ev2;
    NVNeventBuilder eb = {0};
    P(nvnEventBuilderSetDefaults)(&eb); P(nvnEventBuilderSetStorage)(&eb, &pool, 0x100);
    CHECK(P(nvnEventInitialize)(&ev1, &eb), "event 1 initialized");
    P(nvnEventBuilderSetDefaults)(&eb); P(nvnEventBuilderSetStorage)(&eb, &pool, 0x140);
    CHECK(P(nvnEventInitialize)(&ev2, &eb), "event 2 initialized");
    volatile uint32_t *w1 = ((ev_t *)&ev1)->val;
    volatile uint32_t *w2 = ((ev_t *)&ev2)->val;

    // Warm up nq_worker and mtl_prepare() before bounded latency checks.
    {
        NVNsync warm; P(nvnSyncInitialize)(&warm, &dev);
        NVNcommandHandle hw = record_wait_and_fence(&cb, &pool, 0x800, NULL, 0, &warm);
        P(nvnQueueSubmitCommands)(&q, 1, &hw);
        CHECK(sync_ok(P(nvnSyncWait)(&warm, 5000000000ull)), "queue worker warm-up completed");
        P(nvnSyncFinalize)(&warm);
    }

    // 1. Parked unlearned NQ_EVENT idle backoff + API publish wake latency
    {
        printf("CASE 1: parked unlearned NQ_EVENT idle backoff\n");
        atomic_store_explicit((_Atomic uint32_t *)w1, 0, memory_order_release);
        NVNsync sync1; P(nvnSyncInitialize)(&sync1, &dev);
        NVNcommandHandle h1 = record_wait_and_fence(&cb, &pool, 0x1000, &ev1, 1, &sync1);
        P(nvnQueueSubmitCommands)(&q, 1, &h1);

        CHECK(wait_event_parked(w1, 2000000000ull), "queue parked on un-signaled event word w1");
        uint64_t polls0 = atomic_load_explicit(&nq_event_polls, memory_order_relaxed);
        usleep(140000);
        uint64_t polls1 = atomic_load_explicit(&nq_event_polls, memory_order_relaxed);
        uint64_t delta_polls = polls1 - polls0;
        printf("  idle 140 ms: nq_event_polls delta = %llu (old fixed 1 ms: ~130+)\n", (unsigned long long)delta_polls);
        CHECK(delta_polls >= 1 && delta_polls <= 9, "idle 140 ms poll count backed off to <= 9");
        CHECK(!word_is_raw_known(w1), "un-signaled parked word is not in nq_raw_words");

        uint64_t t0 = now_ns();
        nvn_event_publish(w1, NVN_EVENT_SIGNAL_MODE_WRITE, 1);
        NVNsyncWaitResult r = P(nvnSyncWait)(&sync1, 5000000000ull);
        uint64_t wake_ns = now_ns() - t0;
        printf("  nvn_event_publish wake latency = %.3f ms\n", wake_ns / 1e6);
        CHECK(sync_ok(r), "API publish completed parked wait");
        CHECK(wake_ns < 5000000ull, "API publish wake latency < 5 ms");
        CHECK(!word_is_raw_known(w1), "API publish does not mark word as raw-store");
        P(nvnSyncFinalize)(&sync1);
    }

    // 2. Raw guest CPU memory store + self-learning into nq_raw_words
    {
        printf("CASE 2: raw guest CPU store wake and self-learning\n");
        atomic_store_explicit((_Atomic uint32_t *)w2, 0, memory_order_release);
        CHECK(!word_is_raw_known(w2), "fresh word w2 is not yet learned");

        NVNsync sync2a; P(nvnSyncInitialize)(&sync2a, &dev);
        NVNcommandHandle h2a = record_wait_and_fence(&cb, &pool, 0x2000, &ev2, 1, &sync2a);
        P(nvnQueueSubmitCommands)(&q, 1, &h2a);
        CHECK(wait_event_parked(w2, 2000000000ull), "queue parked on fresh raw-store word w2");
        usleep(1500);   // let nq_worker enter timedwait inside the initial 1 ms poll window

        uint64_t t0 = now_ns();
        atomic_store_explicit((_Atomic uint32_t *)w2, 1, memory_order_release);
        NVNsyncWaitResult ra = P(nvnSyncWait)(&sync2a, 5000000000ull);
        uint64_t wake1_ns = now_ns() - t0;
        printf("  first raw store wake latency = %.3f ms\n", wake1_ns / 1e6);
        CHECK(sync_ok(ra), "first raw CPU store completed wait");
        CHECK(wake1_ns <= 15000000ull, "first raw CPU store wake latency <= 15 ms");
        CHECK(word_is_raw_known(w2), "first raw CPU store learned w2 into nq_raw_words");
        P(nvnSyncFinalize)(&sync2a);

        // Second wait on the learned word: park for 30 ms, then raw store must still wake <= 5 ms.
        NVNsync sync2b; P(nvnSyncInitialize)(&sync2b, &dev);
        NVNcommandHandle h2b = record_wait_and_fence(&cb, &pool, 0x3000, &ev2, 2, &sync2b);
        P(nvnQueueSubmitCommands)(&q, 1, &h2b);
        CHECK(wait_event_parked(w2, 2000000000ull), "queue parked on learned word w2");
        uint64_t p0 = atomic_load_explicit(&nq_event_polls, memory_order_relaxed);
        usleep(30000);
        uint64_t p1 = atomic_load_explicit(&nq_event_polls, memory_order_relaxed);

        uint64_t t1 = now_ns();
        atomic_store_explicit((_Atomic uint32_t *)w2, 2, memory_order_release);
        NVNsyncWaitResult rb = P(nvnSyncWait)(&sync2b, 5000000000ull);
        uint64_t wake2_ns = now_ns() - t1;
        printf("  learned word 30 ms park polls = %llu, second raw store wake latency = %.3f ms\n",
               (unsigned long long)(p1 - p0), wake2_ns / 1e6);
        CHECK(p1 - p0 >= 15, "learned word kept 1 ms polling during 30 ms park");
        CHECK(sync_ok(rb), "second raw CPU store completed wait");
        CHECK(wake2_ns <= 5000000ull, "learned word raw CPU store wake latency <= 5 ms");
        P(nvnSyncFinalize)(&sync2b);
    }

    // 3. nq_cost_begin / nq_cost_end_role mode 1 vs mode 2 (10,000 iterations)
    {
        printf("CASE 3: nq_cost_begin / nq_cost_end_role coalesced MIG traps (10,000 scopes)\n");
        enum { N = 10000 };
        int saved_mode = atomic_load_explicit(&nq_probes_mode, memory_order_relaxed);

        // Mode 1 (default coalesced)
        atomic_store_explicit(&nq_probes_mode, 1, memory_order_relaxed);
        nq_mig_tls.valid = 0;
        uint64_t cpu0 = atomic_load(&g_cum_sub_cpu_ns);
        uint64_t ins0 = atomic_load(&g_cum_sub_instr);
        uint64_t cyc0 = atomic_load(&g_cum_sub_cyc);
        unsigned ti1_0 = t_thread_info_n, ta1_0 = t_task_info_n;
        volatile uint64_t sink = 1;
        uint64_t m1_t0 = now_ns();
        for (int i = 0; i < N; i++) {
            nq_cost c = nq_cost_begin();
            sink = sink * 6364136223846793005ull + (uint64_t)i;
            nq_cost_end_role(c, 1);
        }
        uint64_t m1_ns = now_ns() - m1_t0;
        uint64_t dcpu = atomic_load(&g_cum_sub_cpu_ns) - cpu0;
        uint64_t dins = atomic_load(&g_cum_sub_instr) - ins0;
        uint64_t dcyc = atomic_load(&g_cum_sub_cyc) - cyc0;
        unsigned m1_ti = t_thread_info_n - ti1_0, m1_ta = t_task_info_n - ta1_0;
        (void)sink;

        CHECK(dcpu > 0, "mode 1: g_cum_sub_cpu_ns > 0");
        CHECK(dins > 0, "mode 1: g_cum_sub_instr > 0");
        CHECK(dcyc > 0, "mode 1: g_cum_sub_cyc > 0");
        CHECK(m1_ti < 200 && m1_ta < 200, "mode 1: coalesced Mach MIG traps < 200 for 10,000 scopes");

        // Slow scope (>= 250 us) triggers immediate coalesced trap sample independent of 4 ms period
        nq_mig_tls.last_wall = now_ns();
        unsigned ti_slow0 = t_thread_info_n, ta_slow0 = t_task_info_n;
        {
            nq_cost c = nq_cost_begin();
            usleep(350);
            nq_cost_end_role(c, 1);
        }
        CHECK(t_thread_info_n - ti_slow0 == 1 && t_task_info_n - ta_slow0 == 1,
              "mode 1: slow scope (>= 250 us) samples thread_info and task_info once");

        // Mode 2 (full per-scope traps)
        atomic_store_explicit(&nq_probes_mode, 2, memory_order_relaxed);
        unsigned ti2_0 = t_thread_info_n, ta2_0 = t_task_info_n;
        uint64_t m2_t0 = now_ns();
        for (int i = 0; i < N; i++) {
            nq_cost c = nq_cost_begin();
            sink = sink * 6364136223846793005ull + (uint64_t)i;
            nq_cost_end_role(c, 1);
        }
        uint64_t m2_ns = now_ns() - m2_t0;
        unsigned m2_ti = t_thread_info_n - ti2_0, m2_ta = t_task_info_n - ta2_0;

        double m1_per = (double)m1_ns / N;
        double m2_per = (double)m2_ns / N;
        double speedup = m1_ns ? (double)m2_ns / (double)m1_ns : 0.0;
        printf("  mode 1: %.1f ns/scope (thread_info=%u, task_info=%u)\n", m1_per, m1_ti, m1_ta);
        printf("  mode 2: %.1f ns/scope (thread_info=%u, task_info=%u) -> %.2fx speedup\n", m2_per, m2_ti, m2_ta, speedup);
        CHECK(m2_ti == 2u * N && m2_ta == 2u * N, "mode 2: full mode preserves 2xN thread_info and task_info calls");
        CHECK(m1_ns < m2_ns, "mode 1 wall time strictly faster than mode 2 full");

        atomic_store_explicit(&nq_probes_mode, saved_mode, memory_order_relaxed);
    }

    P(nvnQueueFinish)(&q);
    P(nvnCommandBufferFinalize)(&cb);
    P(nvnQueueFinalize)(&q);
    P(nvnMemoryPoolFinalize)(&pool);
    P(nvnDeviceFinalize)(&dev);
    free(pool_mem);

    printf("t_w41_queue_idle_probes: %d checks, %d failed\n", checks, failed);
    return failed != 0;
}}
