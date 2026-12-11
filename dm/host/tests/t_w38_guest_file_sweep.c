// Wave 38 Track 2 (W38-2) unit & concurrency tests for guest_file_sweep():
//   1. Cross-word coalescing (96 MiB span -> <= 4 F_PUNCHHOLE calls, >= 24x reduction, zeroed on remap)
//   2. Word-boundary straddling + middle-page sparing + two-phase aging
//   3. Lock-window yielding + QOS_CLASS_UTILITY boost/restore + concurrent dm_guest_file_trim + 4 workers

#define DM_GAME_MEM_MAP_LIMIT 0
#include "../dm.h"
#include <errno.h>
#include <pthread.h>
#include <sched.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>
#ifdef __APPLE__
#include <pthread/qos.h>
#endif

static int test_pthread_create(pthread_t *thread, const pthread_attr_t *attr,
                               void *(*entry)(void *), void *arg);
#define pthread_create test_pthread_create
#include "../hle_svc.c"
#undef pthread_create

// Suppress the 10 s background watcher thread so unit tests deterministically control every sweep
// and exit cleanly under TSan without a detached daemon touching g_as during teardown.
static _Atomic int g_noop_done;
static void *noop_gf_thread(void *arg) {
    (void)arg;
    atomic_store_explicit(&g_noop_done, 1, memory_order_release);
    return NULL;
}
static int test_pthread_create(pthread_t *thread, const pthread_attr_t *attr,
                               void *(*entry)(void *), void *arg) {
    if (entry == guest_file_thread)
        return pthread_create(thread, attr, noop_gf_thread, NULL);
    return pthread_create(thread, attr, entry, arg);
}

// Required host stubs matching t_svc_memory.c
static module_t test_modules[2];
module_t *g_mod = test_modules;
int g_nmod;
struct dm_flags g_flag;
void hlecount_svc(int num) { (void)num; }
int svc_thread(int num, uint64_t *regs) { (void)num; (void)regs; return 0; }
void dm_backtrace(uint64_t fp) { (void)fp; }
void guest_clock_read_wait(void) {}
uint64_t guest_ns(void) { return 0; }
uint64_t guest_ticks(void) { return 0; }
uint64_t dm_entropy64(void) { return 0; }
int dm_sdk_ounce(void) { return 0; }
int thr_limit_used(void) { return 0; }
int dm_ue_heap_owns(uint64_t a, uint64_t n) { (void)a; (void)n; return 0; }
void gate_obs_set(int id, void (*fn)(uint64_t *, int)) { (void)id; (void)fn; }
module_t *module_of(const void *p) { (void)p; return NULL; }
void dm_guest_write_prepare(void *addr, size_t size) { (void)addr; (void)size; }

static _Atomic int g_checks;
static _Atomic int g_failed;

#define CHECK(cond, label) do { \
    atomic_fetch_add_explicit(&g_checks, 1, memory_order_relaxed); \
    if (!(cond)) { \
        atomic_fetch_add_explicit(&g_failed, 1, memory_order_relaxed); \
        fprintf(stderr, "FAIL: %s (line %d)\n", (label), __LINE__); \
    } \
} while (0)

static uintptr_t g_test_alias;

static uint64_t svc_call(unsigned svc, uint64_t x0, uint64_t x1, uint64_t x2) {
    uint64_t r[31] = {x0, x1, x2};
    svc_dispatch(svc, r, 0);
    return r[0];
}
static uint64_t map_alias(uintptr_t a, size_t n) { return svc_call(0x2c, a, n, 0); }
static uint64_t unmap_alias(uintptr_t a, size_t n) { return svc_call(0x2d, a, n, 0); }
static uint64_t get_info(unsigned id) {
    uint64_t r[31] = {0, id};
    svc_dispatch(0x29, r, 0);
    CHECK(r[0] == 0, "GetInfo succeeded");
    return r[1];
}

// Fast chunked verification (intercepted as range checks by ASan/TSan).
static size_t count_non_byte(const uint8_t *p, size_t len, uint8_t want) {
    uint8_t ref[16384];
    memset(ref, want, sizeof ref);
    size_t bad = 0;
    for (size_t off = 0; off < len; ) {
        size_t chunk = len - off < sizeof ref ? len - off : sizeof ref;
        if (memcmp(p + off, ref, chunk) != 0) {
            for (size_t i = 0; i < chunk; i++) {
                if (p[off + i] != want) bad++;
            }
        }
        off += chunk;
    }
    return bad;
}

static void drain_sweeps(void) {
    guest_file_sweep();
    guest_file_sweep();
}

// Test 1: Cross-word coalescing over a contiguous 96 MiB alias span.
static void test_cross_word_coalescing(size_t pg) {
    const size_t span = (size_t)96 << 20;
    // Start at a non-64-page-aligned page (page 17) to exercise partial-word starts and
    // max_pages (64 MiB) splits landing inside an all-ones bitmap word.
    uintptr_t a = g_test_alias + 17 * pg;

    drain_sweeps();
    CHECK(map_alias(a, span) == 0, "T1 map 96 MiB");
    memset((void *)a, 0x5A, span);
    CHECK(msync((void *)a, span, MS_SYNC) == 0, "T1 msync 96 MiB");
    CHECK(unmap_alias(a, span) == 0, "T1 unmap 96 MiB");

    uint64_t p0 = atomic_load(&g_gf_punched);
    uint64_t c0 = atomic_load(&g_gf_punch_calls);
    uint64_t y0 = atomic_load(&g_gf_sweep_yields);

    // Sweep 1: ages only, zero punches.
    guest_file_sweep();
    CHECK(atomic_load(&g_gf_punched) == p0, "T1 sweep 1 ages only (0 punched)");
    CHECK(atomic_load(&g_gf_punch_calls) == c0, "T1 sweep 1 issues 0 punch calls");
    CHECK(atomic_load(&g_gf_sweep_yields) == y0, "T1 sweep 1 yields 0 times");

    // Sweep 2: coalesced punch (96 MiB -> 64 MiB + 32 MiB = <= 4 F_PUNCHHOLE calls).
    guest_file_sweep();
    uint64_t punched = atomic_load(&g_gf_punched) - p0;
    uint64_t calls = atomic_load(&g_gf_punch_calls) - c0;
    uint64_t yields = atomic_load(&g_gf_sweep_yields) - y0;
    size_t words = span / (pg * 64);
    double ratio = calls ? (double)words / (double)calls : 0.0;

    printf("  T1 cross-word coalescing (96 MiB, pg=%zu, words=%zu): punched=%llu calls=%llu ratio=%.1fx yields=%llu\n",
           pg, words, (unsigned long long)punched, (unsigned long long)calls, ratio, (unsigned long long)yields);

    CHECK(punched == span, "T1 sweep 2 punched exact 96 MiB");
    CHECK(calls >= 1 && calls <= 4, "T1 sweep 2 punch calls <= 4 (>= 24x reduction)");
    CHECK(yields >= 1, "T1 sweep 2 yielded g_map_lock between 64 MiB windows");

    // Remap and verify all 96 MiB read zero.
    CHECK(map_alias(a, span) == 0, "T1 remap 96 MiB");
    CHECK(count_non_byte((const uint8_t *)a, span, 0x00) == 0, "T1 remapped 96 MiB reads all zeros");
    CHECK(unmap_alias(a, span) == 0, "T1 cleanup unmap 96 MiB");
    drain_sweeps();
}

// Test 2: Word-boundary straddling + middle-page sparing + two-phase aging.
static void test_word_boundary_and_aging(size_t pg) {
    // Pages [48..147] (100 pages): word 0 bits 48..63, word 1 bits 0..63, word 2 bits 0..19.
    uintptr_t a_base = g_test_alias + 48 * pg;
    size_t a_len = 100 * pg;
    uintptr_t mid_page = g_test_alias + 64 * pg;   // word 1 bit 0
    // Separate un-aged 16-page range in word 4: pages [256..271].
    uintptr_t b_base = g_test_alias + 256 * pg;
    size_t b_len = 16 * pg;

    drain_sweeps();
    CHECK(map_alias(a_base, a_len) == 0, "T2 map 100-page span [48..147]");
    CHECK(map_alias(b_base, b_len) == 0, "T2 map 16-page span [256..271]");
    memset((void *)a_base, 0x3C, a_len);
    memset((void *)b_base, 0x6D, b_len);
    CHECK(msync((void *)a_base, a_len, MS_SYNC) == 0, "T2 msync span A");
    CHECK(msync((void *)b_base, b_len, MS_SYNC) == 0, "T2 msync span B");

    CHECK(unmap_alias(a_base, a_len) == 0, "T2 unmap all 100 pages of span A");

    uint64_t p0 = atomic_load(&g_gf_punched);
    uint64_t c0 = atomic_load(&g_gf_punch_calls);

    // Sweep 1: ages [48..147], punches nothing.
    guest_file_sweep();
    CHECK(atomic_load(&g_gf_punched) == p0, "T2 sweep 1 punches 0 bytes");
    CHECK(atomic_load(&g_gf_punch_calls) == c0, "T2 sweep 1 makes 0 punch calls");

    // Remap single middle page 64 via SVC 0x2C and write a live sentinel payload.
    CHECK(map_alias(mid_page, pg) == 0, "T2 remap middle page 64");
    CHECK(count_non_byte((const uint8_t *)mid_page, pg, 0x00) == 0, "T2 remapped page 64 zero-initialized");
    memset((void *)mid_page, 0x9E, pg);

    // Unmap the separate 16-page range B (un-aged during sweep 2).
    CHECK(unmap_alias(b_base, b_len) == 0, "T2 unmap un-aged 16-page span B");

    // Sweep 2: punches [48..63] and [65..147] in 2 calls (99 * pg), spares page 64, ages span B.
    guest_file_sweep();
    uint64_t p2 = atomic_load(&g_gf_punched) - p0;
    uint64_t c2 = atomic_load(&g_gf_punch_calls) - c0;
    printf("  T2 word-boundary + sparing: sweep2 punched=%llu (expect %zu) calls=%llu (expect 2)\n",
           (unsigned long long)p2, 99 * pg, (unsigned long long)c2);

    CHECK(p2 == 99 * pg, "T2 sweep 2 punched exact 99 * pg ([48..63] + [65..147])");
    CHECK(c2 == 2, "T2 sweep 2 issued exact 2 punch calls");
    CHECK(count_non_byte((const uint8_t *)mid_page, pg, 0x9E) == 0, "T2 page 64 spared with sentinel intact");

    // Remap punched halves and verify zeros.
    CHECK(map_alias(a_base, 16 * pg) == 0, "T2 remap [48..63]");
    CHECK(map_alias(g_test_alias + 65 * pg, 83 * pg) == 0, "T2 remap [65..147]");
    CHECK(count_non_byte((const uint8_t *)a_base, 16 * pg, 0x00) == 0, "T2 [48..63] reads all zeros");
    CHECK(count_non_byte((const uint8_t *)(g_test_alias + 65 * pg), 83 * pg, 0x00) == 0, "T2 [65..147] reads all zeros");

    // Sweep 3: span B was aged during sweep 2, so sweep 3 punches exact 16 * pg in 1 call.
    uint64_t p3_0 = atomic_load(&g_gf_punched);
    uint64_t c3_0 = atomic_load(&g_gf_punch_calls);
    guest_file_sweep();
    CHECK(atomic_load(&g_gf_punched) - p3_0 == 16 * pg, "T2 sweep 3 punched exact 16 * pg (span B)");
    CHECK(atomic_load(&g_gf_punch_calls) - c3_0 == 1, "T2 sweep 3 issued exact 1 punch call");

    CHECK(map_alias(b_base, b_len) == 0, "T2 remap span B");
    CHECK(count_non_byte((const uint8_t *)b_base, b_len, 0x00) == 0, "T2 span B reads all zeros");

    CHECK(unmap_alias(a_base, a_len) == 0, "T2 cleanup unmap span A");
    CHECK(unmap_alias(b_base, b_len) == 0, "T2 cleanup unmap span B");
    drain_sweeps();
}

// Reusable pthread barrier (Apple platforms do not provide pthread_barrier_t).
typedef struct {
    pthread_mutex_t mu;
    pthread_cond_t cv;
    unsigned arrived;
    unsigned target;
} sync_barrier_t;

static void barrier_init(sync_barrier_t *b, unsigned target) {
    pthread_mutex_init(&b->mu, NULL);
    pthread_cond_init(&b->cv, NULL);
    b->arrived = 0;
    b->target = target;
}
static void barrier_wait(sync_barrier_t *b) {
    pthread_mutex_lock(&b->mu);
    if (++b->arrived >= b->target) {
        pthread_cond_broadcast(&b->cv);
    } else {
        while (b->arrived < b->target)
            pthread_cond_wait(&b->cv, &b->mu);
    }
    pthread_mutex_unlock(&b->mu);
}
static void barrier_destroy(sync_barrier_t *b) {
    pthread_cond_destroy(&b->cv);
    pthread_mutex_destroy(&b->mu);
}

typedef struct {
    sync_barrier_t *start;
    int qos_set_rc;
#ifdef __APPLE__
    qos_class_t qos_before;
    qos_class_t qos_after;
    int rel_after;
#endif
} sweeper_ctx_t;

static void *sweeper_thread_fn(void *arg) {
    sweeper_ctx_t *ctx = (sweeper_ctx_t *)arg;
#ifdef __APPLE__
    ctx->qos_set_rc = pthread_set_qos_class_self_np(QOS_CLASS_UTILITY, 0);
    int rel0 = 0;
    (void)pthread_get_qos_class_np(pthread_self(), &ctx->qos_before, &rel0);
#else
    ctx->qos_set_rc = 0;
#endif
    barrier_wait(ctx->start);
    guest_file_sweep();
#ifdef __APPLE__
    (void)pthread_get_qos_class_np(pthread_self(), &ctx->qos_after, &ctx->rel_after);
#endif
    return NULL;
}

typedef struct {
    sync_barrier_t *start;
    uint64_t trimmed;
} trim_ctx_t;

static void *trim_thread_fn(void *arg) {
    trim_ctx_t *ctx = (trim_ctx_t *)arg;
    barrier_wait(ctx->start);
    ctx->trimmed = dm_guest_file_trim();
    return NULL;
}

typedef struct {
    sync_barrier_t *start;
    _Atomic int *sweep_done;
    _Atomic uint64_t *byte_mismatches;
    _Atomic uint64_t *svc_errors;
    uintptr_t base;
    size_t len;
    int tid;
    uint64_t iters;
} worker_ctx_t;

static void *worker_thread_fn(void *arg) {
    worker_ctx_t *w = (worker_ctx_t *)arg;
#ifdef __APPLE__
    (void)pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
#endif
    uint8_t sentinel = (uint8_t)(0xA0 + w->tid);
    barrier_wait(w->start);
    while ((!atomic_load_explicit(w->sweep_done, memory_order_acquire) && w->iters < 4096) ||
           w->iters < 64) {
        if (map_alias(w->base, w->len) != 0) {
            atomic_fetch_add_explicit(w->svc_errors, 1, memory_order_relaxed);
            break;
        }
        size_t nz = count_non_byte((const uint8_t *)w->base, w->len, 0x00);
        if (nz) atomic_fetch_add_explicit(w->byte_mismatches, nz, memory_order_relaxed);

        memset((void *)w->base, sentinel, w->len);
        sched_yield();

        size_t bad = count_non_byte((const uint8_t *)w->base, w->len, sentinel);
        if (bad) atomic_fetch_add_explicit(w->byte_mismatches, bad, memory_order_relaxed);

        if (unmap_alias(w->base, w->len) != 0) {
            atomic_fetch_add_explicit(w->svc_errors, 1, memory_order_relaxed);
            break;
        }
        w->iters++;
    }
    return NULL;
}

// Test 3: Lock-window concurrency + QOS_CLASS_UTILITY promotion/restore + concurrent dm_guest_file_trim.
static void test_concurrency_and_qos(size_t pg) {
    const size_t span_sz = (size_t)8 << 20;
    const size_t stride = (size_t)16 << 20;
    const int nspans = 8;

    drain_sweeps();

    // Map + dirty + msync + unmap 8 disjoint 8 MiB spans (64 MiB total) at 16 MiB stride.
    for (int i = 0; i < nspans; i++) {
        uintptr_t a = g_test_alias + (size_t)i * stride;
        CHECK(map_alias(a, span_sz) == 0, "T3 map 8 MiB span");
        memset((void *)a, (uint8_t)(0x40 + i), span_sz);
        CHECK(msync((void *)a, span_sz, MS_SYNC) == 0, "T3 msync 8 MiB span");
        CHECK(unmap_alias(a, span_sz) == 0, "T3 unmap 8 MiB span");
    }

    uint64_t p_age0 = atomic_load(&g_gf_punched);
    guest_file_sweep();   // age all 8 spans
    CHECK(atomic_load(&g_gf_punched) == p_age0, "T3 aging sweep punched 0 bytes");

    uint64_t p0 = atomic_load(&g_gf_punched);
    uint64_t y0 = atomic_load(&g_gf_sweep_yields);
    uint64_t c0 = atomic_load(&g_gf_punch_calls);

    sync_barrier_t start;
    barrier_init(&start, 6);   // 1 sweeper + 1 trimmer + 4 workers
    _Atomic int sweep_done = 0;
    _Atomic uint64_t byte_mismatches = 0;
    _Atomic uint64_t svc_errors = 0;

    sweeper_ctx_t sctx = {.start = &start};
    trim_ctx_t tctx = {.start = &start};
    worker_ctx_t wctx[4];
    pthread_t th_sweep, th_trim, th_work[4];

    for (int i = 0; i < 4; i++) {
        wctx[i] = (worker_ctx_t){
            .start = &start,
            .sweep_done = &sweep_done,
            .byte_mismatches = &byte_mismatches,
            .svc_errors = &svc_errors,
            .base = g_test_alias + ((size_t)(128 + i * 16) << 20),
            .len = 8 * pg,
            .tid = i,
            .iters = 0,
        };
    }

    CHECK(pthread_create(&th_sweep, NULL, sweeper_thread_fn, &sctx) == 0, "T3 spawn sweeper thread");
    CHECK(pthread_create(&th_trim, NULL, trim_thread_fn, &tctx) == 0, "T3 spawn trim thread");
    for (int i = 0; i < 4; i++)
        CHECK(pthread_create(&th_work[i], NULL, worker_thread_fn, &wctx[i]) == 0, "T3 spawn worker thread");

    CHECK(pthread_join(th_sweep, NULL) == 0, "T3 join sweeper thread");
    CHECK(pthread_join(th_trim, NULL) == 0, "T3 join trim thread");
    atomic_store_explicit(&sweep_done, 1, memory_order_release);

    uint64_t total_iters = 0;
    for (int i = 0; i < 4; i++) {
        CHECK(pthread_join(th_work[i], NULL) == 0, "T3 join worker thread");
        total_iters += wctx[i].iters;
    }
    barrier_destroy(&start);

    uint64_t punched = atomic_load(&g_gf_punched) - p0;
    uint64_t yields = atomic_load(&g_gf_sweep_yields) - y0;
    uint64_t calls = atomic_load(&g_gf_punch_calls) - c0;
    uint64_t mm = atomic_load(&byte_mismatches);
    uint64_t errs = atomic_load(&svc_errors);

    printf("  T3 concurrency + QoS: punched=%llu calls=%llu yields=%llu trim_ret=%llu worker_iters=%llu mismatches=%llu\n",
           (unsigned long long)punched, (unsigned long long)calls, (unsigned long long)yields,
           (unsigned long long)tctx.trimmed, (unsigned long long)total_iters, (unsigned long long)mm);

    CHECK(yields >= 7, "T3 g_gf_sweep_yields >= 7 across 8 disjoint spans");
    CHECK(punched >= (uint64_t)nspans * span_sz, "T3 punched at least all 64 MiB of aged spans");
    CHECK(mm == 0, "T3 zero worker sentinel/zero byte mismatches");
    CHECK(errs == 0, "T3 zero MapPhysicalMemory/UnmapPhysicalMemory errors");
    CHECK(total_iters >= 256, "T3 all 4 workers completed >= 64 iterations each");
#ifdef __APPLE__
    CHECK(sctx.qos_set_rc == 0, "T3 sweeper set QOS_CLASS_UTILITY");
    CHECK(sctx.qos_before == QOS_CLASS_UTILITY, "T3 sweeper entered with QOS_CLASS_UTILITY");
    CHECK(sctx.qos_after == QOS_CLASS_UTILITY && sctx.rel_after == 0,
          "T3 sweeper restored QOS_CLASS_UTILITY after guest_file_sweep()");
#endif

    drain_sweeps();
}

int main(void) {
    // Normalize DM_ALIAS_SIZE if passed with a unit suffix (e.g. "256M") since dm_alias_size_for()
    // parses bytes via strtoull(..., 0); default to 256 MiB when unset.
    const char *as = getenv("DM_ALIAS_SIZE");
    if (!as || !*as) {
        setenv("DM_ALIAS_SIZE", "0x10000000", 1);
    } else {
        char *end = NULL;
        unsigned long long v = strtoull(as, &end, 0);
        if (end && (*end == 'M' || *end == 'm' || *end == 'G' || *end == 'g')) {
            unsigned sh = (*end == 'G' || *end == 'g') ? 30u : 20u;
            char buf[32];
            snprintf(buf, sizeof buf, "0x%llx", v << sh);
            setenv("DM_ALIAS_SIZE", buf, 1);
        }
    }
    if (!getenv("DM_GUEST_FILE")) setenv("DM_GUEST_FILE", "1", 1);
    if (!getenv("DM_GUEST_FILE_MIN_FREE")) setenv("DM_GUEST_FILE_MIN_FREE", "0", 1);
    if (!getenv("DM_GUEST_FILE_DIR")) {
        const char *td = getenv("TMPDIR");
        if (td && *td) setenv("DM_GUEST_FILE_DIR", td, 1);
    }

    // Early-exit safety before mem_init(): g_mem_ready == 0 must return immediately.
    guest_file_sweep();
    CHECK(atomic_load(&g_gf_punch_calls) == 0 && atomic_load(&g_gf_sweep_yields) == 0,
          "pre-init guest_file_sweep() is a safe no-op");

    g_test_alias = (uintptr_t)get_info(I_AliasAddr);
    size_t pg = (size_t)getpagesize();

    CHECK(g_gf_n > 0, "DM_GUEST_FILE active (g_gf_n > 0)");
    CHECK(g_alias_cap >= ((size_t)256 << 20), "alias region >= 256 MiB");

    if (g_gf_n > 0 && g_alias_cap >= ((size_t)256 << 20)) {
        // Ensure noop_gf_thread has completed before starting tests.
        while (!atomic_load_explicit(&g_noop_done, memory_order_acquire)) sched_yield();
        test_cross_word_coalescing(pg);
        test_word_boundary_and_aging(pg);
        test_concurrency_and_qos(pg);
    }

    CHECK(atomic_load(&g_alias_mapped) == 0, "no alias pages left mapped at teardown");
    free(g_alias_bits);
    free(g_alias_exposed);
    free(g_alias_rel);
    free(g_alias_aged);
    CHECK(munmap(g_as, g_reserve) == 0, "munmap guest AS");

    int checks = atomic_load(&g_checks);
    int failed = atomic_load(&g_failed);
    printf("w38-guest-file-sweep: %d/%d checks passed (pg=%zu, guest files=%d)\n",
           checks - failed, checks, pg, g_gf_n);
    return failed ? 1 : 0;
}
