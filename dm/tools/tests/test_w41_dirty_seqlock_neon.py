"""Wave 41 Track 4 (W41-4): Pin-free seqlock clean-range fast path and ARM64 NEON dirty-page scan.

Cross-platform static & contract verification (runs everywhere including Windows PC):
  - Verifies dm/gfx/nvn/nvn_dirty.c contains clean_seqlock_try, gen_span_dirty, DM_DIRTY_TSAN
    guard, 0x8000000000000000ull unsigned NEON sign-flip, atomic_thread_fence(memory_order_acquire),
    g_range_epoch validation, and pure LF line endings (CR == 0).
  - Verifies every runtime writer to r->gen[...] goes through stamp_page() which updates r->last
    via last_max() before advancing r->wseq.
  - Verifies dm/gfx/nvn/dmsh_chain.h matches 3f0ea7e08d2c.

Darwin-native compiled C stress test & microbenchmark (runs live on Apple Silicon):
  - Test A: Zero-RMW pin-free invariant (r->pins stays 0 and 0 atomic RMWs occur on r->pins during
    clean nvn_dirty_since_seq, nvn_dirty_since_last, and nvn_dirty_since_cached calls).
  - Test B: Exact boundary coverage of gen_span_dirty across page counts 1..64, alignment offsets,
    lane positions (first/middle/last), and extreme 64-bit unsigned boundary values.
  - Test C: Multi-threaded concurrent stress test (4 reader threads + 1 writer thread doing
    add_range / remove_range / stamp_page for 100,000 iterations) with zero stale-clean results.
  - Benchmark D: 4-thread clean lookup throughput (clean_seqlock_try vs pinned pin/unpin) and
    4096-page dirty scan throughput (gen_span_dirty NEON vs scalar seq_cst atomic_load).
"""

from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import unittest

REPO_ROOT = Path(__file__).resolve().parents[3]
NVN_DIR = REPO_ROOT / "dm" / "gfx" / "nvn"
HOST_DIR = REPO_ROOT / "dm" / "host"
NVN_DIRTY_C = NVN_DIR / "nvn_dirty.c"
DMSH_CHAIN_H = NVN_DIR / "dmsh_chain.h"


DARWIN_HARNESS_C = r"""
#include <stdatomic.h>
#include <stdint.h>
#include <stddef.h>

static const void *g_watch_pins = NULL;
static _Atomic uint64_t g_pin_rmws = 0;

#undef atomic_fetch_add
#define atomic_fetch_add(object, operand) ({ \
    __auto_type _obj = (object); \
    if (__builtin_expect(g_watch_pins != NULL && (const void *)_obj == g_watch_pins, 0)) \
        __c11_atomic_fetch_add(&g_pin_rmws, 1, __ATOMIC_RELAXED); \
    __c11_atomic_fetch_add(_obj, (operand), __ATOMIC_SEQ_CST); \
})

#include "nvn_dirty.c"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

void dm_fault_hook_register(int (*fn)(void *addr, int is_write, void *uc)) { (void)fn; }
void dm_guest_write_prep_register(void (*fn)(void *addr, size_t len)) { (void)fn; }

static int g_fail = 0;
#define CHECK(cond, msg) do { \
    if (!(cond)) { \
        fprintf(stderr, "FAIL: %s (line %d)\n", (msg), __LINE__); \
        g_fail++; \
    } \
} while (0)

static double ticks_to_ns_f(uint64_t ticks) {
    return (double)ticks * (double)g_tb.numer / (double)g_tb.denom;
}

/* ---- Test A: Zero-RMW pin-free invariant on clean lookups ---- */
static void test_a_pinfree_clean(void) {
    size_t np = 64;
    size_t bytes = np * (size_t)g_pg;
    uint8_t *buf = mmap(NULL, bytes, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    CHECK(buf != MAP_FAILED, "mmap test A");
    if (buf == MAP_FAILED) return;

    nvn_dirty_add_range(buf, bytes);
    range_t *r = find_span((uintptr_t)buf, bytes);
    CHECK(r != NULL, "test A find_span");
    if (!r) { munmap(buf, bytes); return; }

    uint64_t stamp = nvn_dirty_now();
    g_watch_pins = (const void *)&r->pins;
    atomic_store_explicit(&g_pin_rmws, 0, memory_order_relaxed);

    const void *span = r;
    for (int i = 0; i < 1000; i++) {
        const void *wp = NULL;
        uint64_t w = 0;
        int d = nvn_dirty_since_seq(span, buf, 4 * (size_t)g_pg, stamp, &wp, &w);
        CHECK(d == 0, "since_seq clean");
        CHECK(wp == (const void *)&r->wseq, "since_seq wp");
        CHECK(nvn_dirty_seq_same(wp, w) == 1, "since_seq seq_same");
    }
    CHECK(atomic_load(&r->pins) == 0, "since_seq r->pins == 0");
    CHECK(atomic_load_explicit(&g_pin_rmws, memory_order_relaxed) == 0, "since_seq zero pin RMWs");

    const void *span_last = r;
    for (int i = 0; i < 1000; i++) {
        int d = nvn_dirty_since_last(&span_last, buf + (size_t)g_pg, 8 * (size_t)g_pg, stamp);
        CHECK(d == 0, "since_last clean");
        CHECK(span_last == r, "since_last span kept");
    }
    CHECK(atomic_load(&r->pins) == 0, "since_last r->pins == 0");
    CHECK(atomic_load_explicit(&g_pin_rmws, memory_order_relaxed) == 0, "since_last zero pin RMWs");

    const void *span_cached = r;
    for (int i = 0; i < 1000; i++) {
        int d = nvn_dirty_since_cached(&span_cached, buf + 2 * (size_t)g_pg, 16 * (size_t)g_pg, stamp);
        CHECK(d == 0, "since_cached clean");
        CHECK(span_cached == r, "since_cached span kept");
    }
    CHECK(atomic_load(&r->pins) == 0, "since_cached r->pins == 0");
    CHECK(atomic_load_explicit(&g_pin_rmws, memory_order_relaxed) == 0, "since_cached zero pin RMWs");

    /* Cold span (NULL) clean lookups must also stay pin-free */
    const void *cold_span = NULL;
    CHECK(nvn_dirty_since_cached(&cold_span, buf, 4 * (size_t)g_pg, stamp) == 0, "cold since_cached clean");
    CHECK(cold_span == r, "cold since_cached populates span");
    cold_span = NULL;
    CHECK(nvn_dirty_since_last(&cold_span, buf, 4 * (size_t)g_pg, stamp) == 0, "cold since_last clean");
    CHECK(cold_span == r, "cold since_last populates span");
    {
        const void *wp = NULL; uint64_t w = 0;
        CHECK(nvn_dirty_since_seq(NULL, buf, 4 * (size_t)g_pg, stamp, &wp, &w) == 0, "cold since_seq clean");
        CHECK(wp == (const void *)&r->wseq, "cold since_seq wp");
    }
    CHECK(atomic_load(&r->pins) == 0, "cold clean r->pins == 0");
    CHECK(atomic_load_explicit(&g_pin_rmws, memory_order_relaxed) == 0, "cold clean zero pin RMWs");

    /* Negative control: stamp page 0 -> dirty fallback pins and detects dirty; untouched sub-span still clean */
    stamp_page(r, 0);
    CHECK(nvn_dirty_since_cached(&span_cached, buf, 2 * (size_t)g_pg, stamp) == 1, "dirty page 0 detected");
    CHECK(atomic_load_explicit(&g_pin_rmws, memory_order_relaxed) > 0, "dirty fallback exercised pin()");
    CHECK(atomic_load(&r->pins) == 0, "r->pins back to 0 after dirty fallback");
    CHECK(nvn_dirty_since_cached(&span_cached, buf + 4 * (size_t)g_pg, 8 * (size_t)g_pg, stamp) == 0, "untouched sub-span still clean");
    CHECK(atomic_load(&r->pins) == 0, "r->pins back to 0 after sub-span scan");

    /* New stamp after write -> clean again and zero pin RMWs */
    uint64_t stamp2 = nvn_dirty_now();
    atomic_store_explicit(&g_pin_rmws, 0, memory_order_relaxed);
    CHECK(nvn_dirty_since_cached(&span_cached, buf, bytes, stamp2) == 0, "clean after new stamp");
    CHECK(nvn_dirty_since_last(&span_last, buf, bytes, stamp2) == 0, "last clean after new stamp");
    {
        const void *wp = NULL; uint64_t w = 0;
        CHECK(nvn_dirty_since_seq(r, buf, bytes, stamp2, &wp, &w) == 0, "seq clean after new stamp");
    }
    CHECK(atomic_load_explicit(&g_pin_rmws, memory_order_relaxed) == 0, "zero pin RMWs after new stamp");

    g_watch_pins = NULL;
    nvn_dirty_remove_range(buf);
    munmap(buf, bytes);
    printf("TEST_A_OK\n");
}

/* ---- Test B: gen_span_dirty boundary & 64-bit unsigned edge-case coverage ---- */
static void test_b_gen_span_dirty(void) {
    static const size_t counts[] = {1, 2, 3, 4, 5, 7, 8, 9, 15, 16, 63, 64};
    static const struct { uint64_t stamp, dirty_v, clean_v; } cases[] = {
        {0ull,                    1ull,                    0ull},
        {1ull,                    2ull,                    1ull},
        {0x7ffffffffffffffeull,   0x7fffffffffffffffull,   0x7ffffffffffffffeull},
        {0x7fffffffffffffffull,   0x8000000000000000ull,   0x7fffffffffffffffull},
        {0x7fffffffffffffffull,   0xffffffffffffffffull,   0ull},
        {0x8000000000000000ull,   0x8000000000000001ull,   0x8000000000000000ull},
        {0x8000000000000000ull,   0xffffffffffffffffull,   0x7fffffffffffffffull},
        {0xfffffffffffffffeull,   0xffffffffffffffffull,   0xfffffffffffffffeull},
        {0xffffffffffffffffull,   0xffffffffffffffffull,   0xffffffffffffffffull},
    };
    _Atomic uint64_t buf[128];

    for (size_t ci = 0; ci < sizeof(counts) / sizeof(counts[0]); ci++) {
        size_t cnt = counts[ci];
        for (size_t off = 1; off <= 3; off++) {
            uintptr_t p = off;
            uintptr_t q = off + cnt - 1;
            for (size_t vi = 0; vi < sizeof(cases) / sizeof(cases[0]); vi++) {
                uint64_t stamp = cases[vi].stamp;
                uint64_t dv = cases[vi].dirty_v;
                uint64_t cv = cases[vi].clean_v;
                for (size_t k = 0; k < 128; k++) atomic_store_explicit(&buf[k], UINT64_MAX, memory_order_relaxed);
                for (uintptr_t k = p; k <= q; k++) atomic_store_explicit(&buf[k], cv, memory_order_relaxed);

                /* All clean (with UINT64_MAX sentinels immediately before p and after q) */
                CHECK(gen_span_dirty(buf, p, q, stamp) == 0, "gen_span_dirty all-clean");

                if (dv > stamp) {
                    uintptr_t probes[12];
                    size_t np = 0;
                    probes[np++] = p;
                    probes[np++] = p + cnt / 2;
                    probes[np++] = q;
                    if (cnt > 1) probes[np++] = p + 1;
                    if (cnt > 2) probes[np++] = p + 2;
                    if (cnt > 3) probes[np++] = p + 3;
                    if (cnt > 4) probes[np++] = q - 1;
                    if (cnt > 5) probes[np++] = q - 2;
                    if (cnt > 6) probes[np++] = q - 3;
                    for (size_t pi = 0; pi < np; pi++) {
                        uintptr_t pos = probes[pi];
                        atomic_store_explicit(&buf[pos], dv, memory_order_relaxed);
                        CHECK(gen_span_dirty(buf, p, q, stamp) == 1, "gen_span_dirty detects dirty lane");
                        atomic_store_explicit(&buf[pos], cv, memory_order_relaxed);
                    }
                }
            }
        }
    }
    printf("TEST_B_OK\n");
}

/* ---- Test C: 4 readers + 1 writer 100k concurrent stress test ---- */
enum { C_READERS = 4, C_ITERS = 100000, C_CHURN_PAGES = 32, C_SENT_PAGES = 16 };
static uint8_t *g_c_churn = NULL;
static uint8_t *g_c_sent = NULL;
static _Atomic int g_c_stop = 0;
static _Atomic uint64_t g_c_stale = 0;
static _Atomic uint64_t g_c_reads = 0;
static _Atomic uint64_t g_c_sent_pre_stamp = 0;
static _Atomic uintptr_t g_c_sent_dirty_pg = 0;
static _Atomic int g_c_sent_ready = 0;

static uint32_t xorshift32(uint32_t *s) {
    uint32_t x = *s;
    x ^= x << 13; x ^= x >> 17; x ^= x << 5;
    *s = x;
    return x;
}

static void *stress_writer(void *arg) {
    (void)arg;
    uint32_t rng = 0x13579bdfu;
    size_t pg = (size_t)g_pg;
    uint8_t *cur_churn = g_c_churn;
    nvn_dirty_add_range(cur_churn, 8 * pg);
    nvn_dirty_add_range(g_c_sent, C_SENT_PAGES * pg);
    range_t *rs = find_span((uintptr_t)g_c_sent, C_SENT_PAGES * pg);

    for (int it = 0; it < C_ITERS; it++) {
        /* Periodically retire & re-add churn pool with varying offset & size (forces slot reuse + gen realloc) */
        if ((it & 63) == 0) {
            nvn_dirty_remove_range(cur_churn);
            size_t start_p = xorshift32(&rng) % (C_CHURN_PAGES / 2);
            size_t len_p = 1 + (xorshift32(&rng) % (C_CHURN_PAGES / 2));
            cur_churn = g_c_churn + start_p * pg;
            nvn_dirty_add_range(cur_churn, len_p * pg);
        } else {
            range_t *rc = find_span((uintptr_t)cur_churn, pg);
            if (rc && pin(rc)) {
                uintptr_t np = (re(rc) - rb(rc)) >> g_shift;
                if (np > 0) stamp_page(rc, xorshift32(&rng) % np);
                unpin(rc);
            }
        }

        /* Stamp a sentinel page AFTER recording a pre-stamp; once published, readers must never see clean for pre-stamp */
        if ((it & 7) == 0 && rs) {
            uint64_t pre = nvn_dirty_now();
            uintptr_t spg = (uintptr_t)(xorshift32(&rng) % (C_SENT_PAGES - 4));
            stamp_page(rs, spg);
            atomic_store_explicit(&g_c_sent_dirty_pg, spg, memory_order_relaxed);
            atomic_store_explicit(&g_c_sent_pre_stamp, pre, memory_order_release);
            atomic_store_explicit(&g_c_sent_ready, 1, memory_order_release);
        }
    }

    atomic_store_explicit(&g_c_stop, 1, memory_order_release);
    nvn_dirty_remove_range(cur_churn);
    return NULL;
}

static void *stress_reader(void *arg) {
    int id = (int)(intptr_t)arg;
    uint32_t rng = 0x2468ace1u ^ ((uint32_t)id * 0x9e3779b9u);
    size_t pg = (size_t)g_pg;
    const void *churn_span = NULL;
    const void *sent_span = NULL;
    uint64_t local_reads = 0;

    while (!atomic_load_explicit(&g_c_stop, memory_order_acquire)) {
        /* 1. Exercise churning arena across all 3 lookup APIs */
        size_t p = xorshift32(&rng) % (C_CHURN_PAGES - 1);
        const void *addr = g_c_churn + p * pg;
        uint64_t now = nvn_dirty_now();
        int mode = (int)(xorshift32(&rng) % 3);
        if (mode == 0) {
            const void *wp = NULL; uint64_t w = 0;
            (void)nvn_dirty_since_seq(churn_span, addr, pg, now, &wp, &w);
            /* stamp == 0 is always < born: must NEVER return clean */
            if (nvn_dirty_since_seq(churn_span, addr, pg, 0, &wp, &w) == 0)
                atomic_fetch_add_explicit(&g_c_stale, 1, memory_order_relaxed);
        } else if (mode == 1) {
            (void)nvn_dirty_since_last(&churn_span, addr, pg, now);
            if (nvn_dirty_since_last(&churn_span, addr, pg, 0) == 0)
                atomic_fetch_add_explicit(&g_c_stale, 1, memory_order_relaxed);
        } else {
            (void)nvn_dirty_since_cached(&churn_span, addr, pg, now);
            if (nvn_dirty_since_cached(&churn_span, addr, pg, 0) == 0)
                atomic_fetch_add_explicit(&g_c_stale, 1, memory_order_relaxed);
        }

        /* 2. Check sentinel published dirty page: must NEVER return clean against pre-stamp */
        if (atomic_load_explicit(&g_c_sent_ready, memory_order_acquire)) {
            uint64_t pre = atomic_load_explicit(&g_c_sent_pre_stamp, memory_order_acquire);
            uintptr_t spg = atomic_load_explicit(&g_c_sent_dirty_pg, memory_order_relaxed);
            /* Wait: writer may advance pre/spg concurrently, so test entire stamped prefix [0..C_SENT_PAGES-4)
               which ALWAYS contains the stamped page for any pre <= current published pre */
            size_t span_bytes = (C_SENT_PAGES - 4) * pg;
            (void)spg;
            if (nvn_dirty_since_cached(&sent_span, g_c_sent, span_bytes, pre) == 0)
                atomic_fetch_add_explicit(&g_c_stale, 1, memory_order_relaxed);
            if (nvn_dirty_since_last(&sent_span, g_c_sent, span_bytes, pre) == 0)
                atomic_fetch_add_explicit(&g_c_stale, 1, memory_order_relaxed);
            {
                const void *wp = NULL; uint64_t w = 0;
                if (nvn_dirty_since_seq(sent_span, g_c_sent, span_bytes, pre, &wp, &w) == 0)
                    atomic_fetch_add_explicit(&g_c_stale, 1, memory_order_relaxed);
            }
        }
        local_reads += 6;
    }
    atomic_fetch_add_explicit(&g_c_reads, local_reads, memory_order_relaxed);
    return NULL;
}

static void test_c_concurrent_stress(void) {
    size_t pg = (size_t)g_pg;
    g_c_churn = mmap(NULL, C_CHURN_PAGES * pg, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    g_c_sent = mmap(NULL, C_SENT_PAGES * pg, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    CHECK(g_c_churn != MAP_FAILED && g_c_sent != MAP_FAILED, "mmap test C");
    if (g_c_churn == MAP_FAILED || g_c_sent == MAP_FAILED) return;

    pthread_t wt, rts[C_READERS];
    CHECK(pthread_create(&wt, NULL, stress_writer, NULL) == 0, "create stress writer");
    for (int i = 0; i < C_READERS; i++)
        CHECK(pthread_create(&rts[i], NULL, stress_reader, (void *)(intptr_t)i) == 0, "create stress reader");
    pthread_join(wt, NULL);
    for (int i = 0; i < C_READERS; i++) pthread_join(rts[i], NULL);

    nvn_dirty_remove_range(g_c_sent);
    uint64_t stale = atomic_load(&g_c_stale);
    uint64_t reads = atomic_load(&g_c_reads);
    CHECK(stale == 0, "zero stale-clean results under concurrent stress");
    CHECK(reads > 0, "stress readers executed checks");
    printf("TEST_C_OK writer_iters=%d reader_checks=%llu stale=%llu\n",
           C_ITERS, (unsigned long long)reads, (unsigned long long)stale);

    munmap(g_c_churn, C_CHURN_PAGES * pg);
    munmap(g_c_sent, C_SENT_PAGES * pg);
}

/* ---- Benchmark D: 4-thread clean lookup & 4096-page NEON dirty scan ---- */
enum { BENCH_THREADS = 4, BENCH_CLEAN_ITERS = 2000000, BENCH_SCAN_PAGES = 4096, BENCH_SCAN_ITERS = 100000 };

static int pinned_since_seq_baseline(const void *span, const void *addr, size_t len, uint64_t stamp, const void **wp, uint64_t *w) {
    if (wp) *wp = NULL;
    if (w) *w = 0;
    if (!len) return 0;
    uintptr_t a = (uintptr_t)addr, end = a + len;
    if (end < a) return 1;
    range_t *r = pin_span((range_t *)span, a, len);
    if (!r) return 1;
    uint64_t s = atomic_load(&r->wseq);
    int wr = stamp < atomic_load_explicit(&r->born, memory_order_relaxed);
    if (!wr && atomic_load(&r->last) > stamp) {
        uintptr_t p = (a - rb(r)) >> g_shift, q = (end - 1 - rb(r)) >> g_shift;
        for (uintptr_t i = p; i <= q && !wr; i++) wr = atomic_load(&r->gen[i]) > stamp;
    }
    if (!wr) { if (wp) *wp = (const void *)&r->wseq; if (w) *w = s; }
    unpin(r);
    return wr;
}

static int scalar_seqcst_scan_baseline(const _Atomic uint64_t *gen, uintptr_t p, uintptr_t q, uint64_t stamp) {
    for (uintptr_t i = p; i <= q; i++)
        if (atomic_load(&gen[i]) > stamp) return 1;
    return 0;
}

typedef struct {
    const void *span;
    const void *addr;
    size_t len;
    uint64_t stamp;
    int use_seqlock;
    uint64_t acc;
} bench_arg_t;

static _Atomic int g_b_go = 0;
static _Atomic int g_b_ready = 0;

static void *bench_clean_worker(void *p) {
    bench_arg_t *arg = (bench_arg_t *)p;
    atomic_fetch_add(&g_b_ready, 1);
    while (!atomic_load_explicit(&g_b_go, memory_order_acquire)) {}
    uint64_t acc = 0;
    for (int i = 0; i < BENCH_CLEAN_ITERS; i++) {
        const void *wp = NULL; uint64_t w = 0;
        int d = arg->use_seqlock
            ? nvn_dirty_since_seq(arg->span, arg->addr, arg->len, arg->stamp, &wp, &w)
            : pinned_since_seq_baseline(arg->span, arg->addr, arg->len, arg->stamp, &wp, &w);
        acc += (uint64_t)(d == 0) + (w & 1u);
    }
    arg->acc = acc;
    return NULL;
}

static double run_clean_bench(int use_seqlock, const void *span, const void *addr, size_t len, uint64_t stamp) {
    pthread_t th[BENCH_THREADS];
    bench_arg_t args[BENCH_THREADS];
    atomic_store(&g_b_go, 0);
    atomic_store(&g_b_ready, 0);
    for (int i = 0; i < BENCH_THREADS; i++) {
        args[i] = (bench_arg_t){ span, addr, len, stamp, use_seqlock, 0 };
        pthread_create(&th[i], NULL, bench_clean_worker, &args[i]);
    }
    while (atomic_load(&g_b_ready) < BENCH_THREADS) sched_yield();
    uint64_t t0 = mach_absolute_time();
    atomic_store_explicit(&g_b_go, 1, memory_order_release);
    for (int i = 0; i < BENCH_THREADS; i++) pthread_join(th[i], NULL);
    uint64_t t1 = mach_absolute_time();
    uint64_t total_ops = (uint64_t)BENCH_THREADS * BENCH_CLEAN_ITERS;
    uint64_t sum = 0;
    for (int i = 0; i < BENCH_THREADS; i++) sum += args[i].acc;
    CHECK(sum >= total_ops, "bench clean all returned clean");
    return ticks_to_ns_f(t1 - t0) / (double)total_ops;
}

static void benchmark_d(void) {
    size_t pg = (size_t)g_pg;
    uint8_t *buf = mmap(NULL, 16 * pg, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    CHECK(buf != MAP_FAILED, "mmap bench D");
    if (buf == MAP_FAILED) return;
    nvn_dirty_add_range(buf, 16 * pg);
    const void *span = nvn_dirty_span(buf, 16 * pg);
    uint64_t stamp = nvn_dirty_now();

    double pinned_ns = run_clean_bench(0, span, buf, 4 * pg, stamp);
    double seqlock_ns = run_clean_bench(1, span, buf, 4 * pg, stamp);
    double clean_speedup = seqlock_ns > 0.0 ? pinned_ns / seqlock_ns : 0.0;
    printf("BENCH_CLEAN_4T pinned=%.2f ns/op seqlock=%.2f ns/op speedup=%.2fx\n",
           pinned_ns, seqlock_ns, clean_speedup);

    nvn_dirty_remove_range(buf);
    munmap(buf, 16 * pg);

    _Atomic uint64_t *gen = calloc(BENCH_SCAN_PAGES, sizeof(*gen));
    CHECK(gen != NULL, "calloc bench scan");
    if (!gen) return;
    for (size_t i = 0; i < BENCH_SCAN_PAGES; i++) atomic_store_explicit(&gen[i], 100ull, memory_order_relaxed);
    uint64_t scan_stamp = 200ull;

    volatile int sink = 0;
    uint64_t s0 = mach_absolute_time();
    for (int it = 0; it < BENCH_SCAN_ITERS; it++)
        sink += scalar_seqcst_scan_baseline(gen, 0, BENCH_SCAN_PAGES - 1, scan_stamp);
    uint64_t s1 = mach_absolute_time();

    uint64_t n0 = mach_absolute_time();
    for (int it = 0; it < BENCH_SCAN_ITERS; it++)
        sink += gen_span_dirty(gen, 0, BENCH_SCAN_PAGES - 1, scan_stamp);
    uint64_t n1 = mach_absolute_time();

    CHECK(sink == 0, "bench scan returned 0");
    double scalar_ns = ticks_to_ns_f(s1 - s0) / (double)BENCH_SCAN_ITERS;
    double neon_ns = ticks_to_ns_f(n1 - n0) / (double)BENCH_SCAN_ITERS;
    double scan_speedup = neon_ns > 0.0 ? scalar_ns / neon_ns : 0.0;
    printf("BENCH_SCAN_4096P scalar_seqcst=%.1f ns/scan neon=%.1f ns/scan speedup=%.2fx\n",
           scalar_ns, neon_ns, scan_speedup);
    free((void *)gen);
}

int main(void) {
    test_a_pinfree_clean();
    test_b_gen_span_dirty();
    test_c_concurrent_stress();
    benchmark_d();
    if (g_fail) {
        fprintf(stderr, "TOTAL FAILURES: %d\n", g_fail);
        return 1;
    }
    printf("ALL_W41_4_TESTS_PASSED\n");
    return 0;
}
"""


class TestW41DirtySeqlockNeon(unittest.TestCase):
    def test_nvn_dirty_pure_lf(self) -> None:
        raw = NVN_DIRTY_C.read_bytes()
        self.assertEqual(raw.count(b"\r"), 0, "nvn_dirty.c must have pure LF line endings (CR == 0)")

    def test_dmsh_chain_hash(self) -> None:
        text = DMSH_CHAIN_H.read_text(encoding="utf-8")
        self.assertIn("3f0ea7e08d2c", text)

    def test_seqlock_and_neon_source_contract(self) -> None:
        src = NVN_DIRTY_C.read_text(encoding="utf-8")
        # TSan guard and NEON include
        self.assertIn("DM_DIRTY_TSAN", src)
        self.assertIn("__SANITIZE_THREAD__", src)
        self.assertIn("thread_sanitizer", src)
        self.assertIn("#if defined(__aarch64__) && !DM_DIRTY_TSAN", src)
        self.assertIn("#include <arm_neon.h>", src)

        # Pin-free seqlock clean fast path
        self.assertIn("static inline int clean_seqlock_try(", src)
        self.assertIn("g_range_epoch", src)
        self.assertIn("atomic_thread_fence(memory_order_acquire)", src)

        # Extract clean_seqlock_try body and verify exact epoch/live/wseq/last validation
        m_seq = re.search(r"static inline int clean_seqlock_try\([^)]*\)\s*\{(.*?)\n\}", src, re.DOTALL)
        self.assertIsNotNone(m_seq, "clean_seqlock_try definition must be present")
        seq_body = m_seq.group(1)
        self.assertIn("ep0 & 1u", seq_body)
        self.assertIn("&r->live", seq_body)
        self.assertIn("&r->wseq", seq_body)
        self.assertIn("&r->born", seq_body)
        self.assertIn("&r->last", seq_body)
        self.assertIn("atomic_thread_fence(memory_order_acquire)", seq_body)
        self.assertIn("!= ep0", seq_body)
        self.assertNotIn("r->pins", seq_body, "clean_seqlock_try must never touch r->pins")
        self.assertNotIn("r->gen", seq_body, "clean_seqlock_try must never dereference r->gen")

        # NEON sign-bit flip unsigned 64-bit scan helper
        m_gen = re.search(r"static inline int gen_span_dirty\([^)]*\)\s*\{(.*?)\n\}", src, re.DOTALL)
        self.assertIsNotNone(m_gen, "gen_span_dirty definition must be present")
        gen_body = m_gen.group(1)
        self.assertIn("0x8000000000000000ull", gen_body)
        self.assertIn("vld1q_u64", gen_body)
        self.assertIn("veorq_u64", gen_body)
        self.assertIn("vcgtq_s64", gen_body)
        self.assertIn("vmaxvq_u32", gen_body)
        self.assertIn("atomic_thread_fence(memory_order_acquire)", gen_body)

        # Wired into range_dirty, nvn_dirty_since_cached, nvn_dirty_since_seq, nvn_dirty_since_last
        for fn_name in (
            "range_dirty",
            "nvn_dirty_since_cached",
            "nvn_dirty_since_seq",
            "nvn_dirty_since_last",
        ):
            m_fn = re.search(rf"{fn_name}\s*\([^)]*\)\s*\{{(.*?)\n\}}", src, re.DOTALL)
            self.assertIsNotNone(m_fn, f"{fn_name} definition must be present")
            body = m_fn.group(1)
            if fn_name == "range_dirty":
                self.assertIn("&r->last", body)
                self.assertIn("gen_span_dirty(", body)
            elif fn_name == "nvn_dirty_since_cached":
                self.assertIn("clean_seqlock_try(", body)
            else:
                self.assertIn("clean_seqlock_try(", body)
                self.assertIn("gen_span_dirty(", body)

    def test_every_gen_writer_updates_last_before_wseq(self) -> None:
        src = NVN_DIRTY_C.read_text(encoding="utf-8")
        # Only stamp_page writes runtime r->gen[p] elements (add_range only allocates/zeroes the array)
        gen_stores = re.findall(r"atomic_store[^(]*\(\s*&[A-Za-z0-9_>-]*\bgen\[", src)
        self.assertEqual(len(gen_stores), 1, f"Expected exactly 1 runtime atomic_store to gen[], found: {gen_stores}")
        m_stamp = re.search(r"static void stamp_page\([^)]*\)\s*\{(.*?)\n\}", src, re.DOTALL)
        self.assertIsNotNone(m_stamp)
        stamp_body = m_stamp.group(1)
        idx_gen = stamp_body.index("r->gen[p]")
        idx_last = stamp_body.index("last_max(r, g)")
        idx_wseq = stamp_body.index("&r->wseq")
        self.assertLess(idx_gen, idx_last)
        self.assertLess(idx_last, idx_wseq)

    @unittest.skipUnless(sys.platform == "darwin", "Darwin-native compiled ARM64 test & benchmark runs on macOS")
    def test_darwin_compiled_stress_and_benchmark(self) -> None:
        clang = shutil.which("clang")
        self.assertIsNotNone(clang, "clang must be installed on macOS")
        with tempfile.TemporaryDirectory(prefix="w41_4_dirty_") as tmp:
            tmp_path = Path(tmp)
            (tmp_path / "game_profile.h").write_text("/* stub for standalone dirty harness */\n", encoding="utf-8")
            src_file = tmp_path / "t_w41_4_dirty.c"
            bin_file = tmp_path / "t_w41_4_dirty"
            src_file.write_text(DARWIN_HARNESS_C, encoding="utf-8")

            compile_cmd = [
                clang,
                "-std=c11",
                "-O2",
                "-Wall",
                "-Wno-unused-function",
                f"-I{tmp_path}",
                f"-I{NVN_DIR}",
                f"-I{HOST_DIR}",
                str(src_file),
                "-o",
                str(bin_file),
                "-lpthread",
            ]
            comp = subprocess.run(compile_cmd, capture_output=True, text=True)
            self.assertEqual(
                comp.returncode,
                0,
                f"clang failed ({comp.returncode}):\nSTDOUT:\n{comp.stdout}\nSTDERR:\n{comp.stderr}",
            )

            run = subprocess.run([str(bin_file)], capture_output=True, text=True, timeout=120)
            self.assertEqual(
                run.returncode,
                0,
                f"harness failed ({run.returncode}):\nSTDOUT:\n{run.stdout}\nSTDERR:\n{run.stderr}",
            )
            self.assertIn("TEST_A_OK", run.stdout)
            self.assertIn("TEST_B_OK", run.stdout)
            self.assertIn("TEST_C_OK", run.stdout)
            self.assertIn("BENCH_CLEAN_4T", run.stdout)
            self.assertIn("BENCH_SCAN_4096P", run.stdout)
            self.assertIn("ALL_W41_4_TESTS_PASSED", run.stdout)
            print("\n" + run.stdout.strip())


if __name__ == "__main__":
    unittest.main()
