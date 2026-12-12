// Wave 46 Track W46-3: Zero-RMW clean_seqlock_try + 8-page NEON nvn_dirty_needed,
// 16-byte NEON PG_PROT fast skip + read-before-CAS protect_range_locked,
// rec_expand direct/NEON fast paths, and 32-slot DM_LINE nq_job freelist.
//
// Build & run (-O2):
//   clang -O2 -g -Wall -Wextra -Wno-unused-function -I../../nvn -I../../nvn/include \
//     -I../../../host -I../../../host/tests/memory_profile -fobjc-arc \
//     -o t_w46_dirty_queue_diet t_w46_dirty_queue_diet.m -framework Foundation -framework QuartzCore -lpthread
// TSan:
//   clang -O1 -g -fsanitize=thread -Wall -Wextra -Wno-unused-function -I../../nvn -I../../nvn/include \
//     -I../../../host -I../../../host/tests/memory_profile -fobjc-arc \
//     -o t_w46_dirty_queue_diet_tsan t_w46_dirty_queue_diet.m -framework Foundation -framework QuartzCore -lpthread
#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>
#include <mach/mach_time.h>
#include <os/lock.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>
#if defined(__aarch64__)
#include <arm_neon.h>
#endif

// Directly include the real nvn_dirty.c implementation so tests exercise the exact production code.
#include "../../nvn/nvn_dirty.c"
#include "../../nvn/nvn_obj.h"
#include "../../nvn/nvn_hmap.h"

void dm_fault_hook_register(int (*fn)(void *addr, int is_write, void *uc)) { (void)fn; }
void dm_guest_write_prep_register(void (*fn)(void *addr, size_t len)) { (void)fn; }

static _Atomic int g_checks = 0, g_fails = 0;
#define CHECK(cond, ...) do { \
    atomic_fetch_add_explicit(&g_checks, 1, memory_order_relaxed); \
    if (!(cond)) { \
        atomic_fetch_add_explicit(&g_fails, 1, memory_order_relaxed); \
        fprintf(stderr, "FAIL (line %d): ", __LINE__); \
        fprintf(stderr, __VA_ARGS__); \
        fputc('\n', stderr); \
    } \
} while (0)

static double ticks_to_ns_f(uint64_t ticks) {
    return (double)ticks * (double)g_tb.numer / (double)g_tb.denom;
}

static uint32_t xorshift32(uint32_t *s) {
    uint32_t x = *s;
    x ^= x << 13; x ^= x >> 17; x ^= x << 5;
    *s = x;
    return x;
}

// =============================================================================
// Part 1: nvn_dirty_needed exact parity vs scalar oracle + concurrent stress
// =============================================================================
static int needed_oracle(const range_t *r, uintptr_t a, size_t len, uint64_t stamp, uint64_t pnow, uint64_t limit) {
    if (!len) return 0;
    uintptr_t end = a + len;
    if (end < a || !pnow || !r) return 1;
    if (stamp < atomic_load_explicit(&r->born, memory_order_relaxed)) return 1;
    if (atomic_load_explicit(&r->last, memory_order_acquire) <= stamp) return 0;
    uintptr_t base = atomic_load_explicit(&r->base, memory_order_relaxed);
    uintptr_t p = (a - base) >> g_shift, q = (end - 1 - base) >> g_shift;
    for (uintptr_t i = p; i <= q; i++) {
        uint64_t g = atomic_load_explicit(&r->gen[i], memory_order_relaxed);
        if (g > stamp && (g <= limit || atomic_load_explicit(&r->pgen[i], memory_order_relaxed) > pnow)) return 1;
    }
    return 0;
}

static void test_dirty_needed_parity(void) {
    const size_t pg = (size_t)g_pg;
    const size_t np = 128;
    uint8_t *mem = mmap(NULL, np * pg, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    CHECK(mem != MAP_FAILED, "mmap 128 pages for nvn_dirty_needed");
    if (mem == MAP_FAILED) return;

    // Untracked checks
    CHECK(nvn_dirty_needed(NULL, mem, 0, 100, 0, 200) == 0, "len==0 returns 0 even when pnow==0 & untracked");
    CHECK(nvn_dirty_needed(NULL, mem, pg, 100, 10, 200) == 1, "untracked returns 1");
    CHECK(nvn_dirty_needed(NULL, mem, pg, 100, 0, 200) == 1, "untracked pnow==0 returns 1");
    CHECK(nvn_dirty_needed(NULL, (const void *)(UINTPTR_MAX - 16), 64, 100, 10, 200) == 1, "addr+len wrap returns 1");

    nvn_dirty_add_range(mem, np * pg);
    range_t *r = (range_t *)nvn_dirty_span(mem, np * pg);
    CHECK(r != NULL, "nvn_dirty_span found registered range");
    if (!r) { munmap(mem, np * pg); return; }

    uint64_t born = atomic_load_explicit(&r->born, memory_order_relaxed);
    uint64_t stamp_clean = born + 100;
    uint64_t pnow = 50;
    uint64_t limit = stamp_clean + 20;

    // Clean pool fast path (r->last == 0 <= stamp_clean)
    CHECK(nvn_dirty_needed(r, mem, np * pg, stamp_clean, pnow, limit) == 0, "clean pool with span returns 0");
    CHECK(nvn_dirty_needed(NULL, mem, np * pg, stamp_clean, pnow, limit) == 0, "clean pool without span returns 0");
    CHECK(nvn_dirty_needed(r, mem, np * pg, stamp_clean, 0, limit) == 1, "clean pool with !pnow returns 1");
    CHECK(nvn_dirty_needed(r, mem, np * pg, born - 1, pnow, limit) == 1, "stamp < born returns 1 even on clean pool");
    CHECK(nvn_dirty_needed(r, mem, 0, born - 1, 0, 0) == 0, "len==0 returns 0 even on stamp < born & !pnow");

    // Make pool dirty (r->last > stamp) so pinned NEON/scalar path runs
    const uint64_t base_stamp = born + 1000;
    const uint64_t base_pnow = 500;
    const uint64_t base_limit = base_stamp + 50;
    atomic_store_explicit(&r->last, base_stamp + 1000, memory_order_release);

    static const size_t lengths[] = {1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 15, 16, 17, 23, 24, 25, 31, 32, 33, 63, 64, 65};
    for (size_t p0 = 0; p0 < 16; p0++) {
        for (size_t li = 0; li < sizeof(lengths) / sizeof(lengths[0]); li++) {
            size_t len_p = lengths[li];
            if (p0 + len_p > np) continue;
            // Reset all pages in [0..np) to base_stamp - 5
            for (size_t k = 0; k < np; k++) {
                atomic_store_explicit(&r->gen[k], base_stamp - 5, memory_order_relaxed);
                atomic_store_explicit(&r->pgen[k], base_pnow + 99, memory_order_relaxed);
            }
            const void *sub = mem + p0 * pg;
            size_t sub_bytes = len_p * pg;

            // Clean subspan inside dirty pool
            int got = nvn_dirty_needed(r, sub, sub_bytes, base_stamp, base_pnow, base_limit);
            int exp = needed_oracle(r, (uintptr_t)sub, sub_bytes, base_stamp, base_pnow, base_limit);
            CHECK(got == exp && got == 0, "clean subspan p0=%zu len=%zu got=%d exp=%d", p0, len_p, got, exp);

            // Probe representative positions in [0..len_p)
            size_t probes[7] = {0, len_p / 2, len_p - 1, 7 < len_p ? 7 : 0, 8 < len_p ? 8 : 0, 15 < len_p ? 15 : 0, len_p > 1 ? len_p - 2 : 0};
            for (int pi = 0; pi < 7; pi++) {
                size_t idx = p0 + probes[pi];
                // Case A: gen == stamp (boundary: NOT dirty)
                atomic_store_explicit(&r->gen[idx], base_stamp, memory_order_relaxed);
                atomic_store_explicit(&r->pgen[idx], base_pnow + 100, memory_order_relaxed);
                got = nvn_dirty_needed(r, sub, sub_bytes, base_stamp, base_pnow, base_limit);
                exp = needed_oracle(r, (uintptr_t)sub, sub_bytes, base_stamp, base_pnow, base_limit);
                CHECK(got == exp && got == 0, "gen==stamp p0=%zu len=%zu idx=%zu", p0, len_p, idx);

                // Case B: gen == stamp + 1 <= limit, pgen == 0 (DIRTY via g <= limit)
                atomic_store_explicit(&r->gen[idx], base_stamp + 1, memory_order_relaxed);
                atomic_store_explicit(&r->pgen[idx], 0, memory_order_relaxed);
                got = nvn_dirty_needed(r, sub, sub_bytes, base_stamp, base_pnow, base_limit);
                exp = needed_oracle(r, (uintptr_t)sub, sub_bytes, base_stamp, base_pnow, base_limit);
                CHECK(got == exp && got == 1, "gen==stamp+1<=limit p0=%zu len=%zu idx=%zu", p0, len_p, idx);

                // Case C: gen == limit, pgen == 0 (boundary: DIRTY)
                atomic_store_explicit(&r->gen[idx], base_limit, memory_order_relaxed);
                atomic_store_explicit(&r->pgen[idx], 0, memory_order_relaxed);
                got = nvn_dirty_needed(r, sub, sub_bytes, base_stamp, base_pnow, base_limit);
                exp = needed_oracle(r, (uintptr_t)sub, sub_bytes, base_stamp, base_pnow, base_limit);
                CHECK(got == exp && got == 1, "gen==limit p0=%zu len=%zu idx=%zu", p0, len_p, idx);

                // Case D: gen == limit + 1, pgen == pnow (boundary: NOT dirty)
                atomic_store_explicit(&r->gen[idx], base_limit + 1, memory_order_relaxed);
                atomic_store_explicit(&r->pgen[idx], base_pnow, memory_order_relaxed);
                got = nvn_dirty_needed(r, sub, sub_bytes, base_stamp, base_pnow, base_limit);
                exp = needed_oracle(r, (uintptr_t)sub, sub_bytes, base_stamp, base_pnow, base_limit);
                CHECK(got == exp && got == 0, "gen==limit+1 pgen==pnow p0=%zu len=%zu idx=%zu", p0, len_p, idx);

                // Case E: gen == limit + 1, pgen == pnow + 1 (DIRTY via pgen > pnow)
                atomic_store_explicit(&r->gen[idx], base_limit + 1, memory_order_relaxed);
                atomic_store_explicit(&r->pgen[idx], base_pnow + 1, memory_order_relaxed);
                got = nvn_dirty_needed(r, sub, sub_bytes, base_stamp, base_pnow, base_limit);
                exp = needed_oracle(r, (uintptr_t)sub, sub_bytes, base_stamp, base_pnow, base_limit);
                CHECK(got == exp && got == 1, "gen==limit+1 pgen==pnow+1 p0=%zu len=%zu idx=%zu", p0, len_p, idx);

                // Restore clean
                atomic_store_explicit(&r->gen[idx], base_stamp - 5, memory_order_relaxed);
            }
        }
    }

    // Multi-chunk continuation: chunk 0 has g > stamp && g > limit && pgen <= pnow (not needed),
    // while chunk 3 has g == limit (needed!). Must NOT stop early with 0.
    for (size_t k = 0; k < 64; k++) {
        atomic_store_explicit(&r->gen[k], base_stamp - 1, memory_order_relaxed);
        atomic_store_explicit(&r->pgen[k], base_pnow, memory_order_relaxed);
    }
    atomic_store_explicit(&r->gen[2], base_limit + 10, memory_order_relaxed);
    atomic_store_explicit(&r->pgen[2], base_pnow, memory_order_relaxed);
    CHECK(nvn_dirty_needed(r, mem, 64 * pg, base_stamp, base_pnow, base_limit) == 0, "chunk 0 g>limit pgen<=pnow alone is 0");
    atomic_store_explicit(&r->gen[27], base_limit, memory_order_relaxed);
    CHECK(nvn_dirty_needed(r, mem, 64 * pg, base_stamp, base_pnow, base_limit) == 1, "chunk 3 hit after chunk 0 non-needed hit returns 1");

    // 64-bit unsigned high-bit boundary tests (verifies unsigned vcgtq_u64, no signed wraparound)
    static const uint64_t hi_stamps[] = {
        (UINT64_C(1) << 63) - 1,
        (UINT64_C(1) << 63),
        UINT64_MAX - 2
    };
    for (size_t hi = 0; hi < 3; hi++) {
        uint64_t st = hi_stamps[hi];
        atomic_store_explicit(&r->last, UINT64_MAX, memory_order_release);
        for (size_t k = 0; k < 24; k++) {
            atomic_store_explicit(&r->gen[k], st, memory_order_relaxed);
            atomic_store_explicit(&r->pgen[k], 1, memory_order_relaxed);
        }
        CHECK(nvn_dirty_needed(r, mem, 24 * pg, st, 10, st + 1) == 0, "u64 high-bit equal returns 0 (case %zu)", hi);
        atomic_store_explicit(&r->gen[13], st + 1, memory_order_relaxed);
        CHECK(nvn_dirty_needed(r, mem, 24 * pg, st, 10, st + 1) == 1, "u64 high-bit st+1 returns 1 (case %zu)", hi);
        atomic_store_explicit(&r->gen[13], st - 1, memory_order_relaxed);
        CHECK(nvn_dirty_needed(r, mem, 24 * pg, st, 10, st + 1) == 0, "u64 high-bit st-1 returns 0 (case %zu)", hi);
    }

    nvn_dirty_remove_range(mem);
    munmap(mem, np * pg);
    printf("PART1_DIRTY_NEEDED_PARITY_OK\n");
}

// Concurrent stress for nvn_dirty_needed (clean seqlock + dirty NEON/TSan scan + epoch churn)
typedef struct {
    uint8_t *clean_mem, *dirty_mem, *churn_mem;
    const void *clean_span, *dirty_span;
    size_t pg, dirty_pages;
    uint64_t clean_stamp, dirty_stamp, pnow, limit;
    _Atomic int stop;
    _Atomic uint64_t reads, stale_errs;
} needed_stress_ctx;

static void *needed_writer_fn(void *arg) {
    needed_stress_ctx *c = (needed_stress_ctx *)arg;
    range_t *dr = (range_t *)c->dirty_span;
    uint32_t rng = 0x51a7beefu;
    int iters = DM_DIRTY_TSAN ? 400 : 1200;
    for (int i = 0; i < iters; i++) {
        uintptr_t idx = (uintptr_t)(xorshift32(&rng) % (uint32_t)(c->dirty_pages - 1));
        if (idx == 0) idx = 1; // keep page 0 as monotonic sentinel
        stamp_page(dr, idx);
        if ((i & 7) == 0) {
            nvn_dirty_add_range(c->churn_mem, 4 * c->pg);
            nvn_dirty_remove_range(c->churn_mem);
        }
        if (i == iters / 2) {
            // Stamp sentinel page 0 once with g <= limit (actually limit is UINT64_MAX)
            stamp_page(dr, 0);
        }
    }
    atomic_store_explicit(&c->stop, 1, memory_order_release);
    return NULL;
}

static void *needed_reader_fn(void *arg) {
    needed_stress_ctx *c = (needed_stress_ctx *)arg;
    uint64_t local_reads = 0;
    while (!atomic_load_explicit(&c->stop, memory_order_acquire)) {
        // Clean pool must ALWAYS be 0
        int rc = nvn_dirty_needed(c->clean_span, c->clean_mem, 16 * c->pg, c->clean_stamp, c->pnow, c->limit);
        if (rc != 0) atomic_fetch_add_explicit(&c->stale_errs, 1, memory_order_relaxed);
        // Dirty pool check (exercises pinned NEON/TSan scan)
        (void)nvn_dirty_needed(c->dirty_span, c->dirty_mem, c->dirty_pages * c->pg, c->dirty_stamp, c->pnow, UINT64_MAX);
        // Uncached lookup
        rc = nvn_dirty_needed(NULL, c->clean_mem, 16 * c->pg, c->clean_stamp, c->pnow, c->limit);
        if (rc != 0) atomic_fetch_add_explicit(&c->stale_errs, 1, memory_order_relaxed);
        local_reads += 3;
    }
    atomic_fetch_add_explicit(&c->reads, local_reads, memory_order_relaxed);
    return NULL;
}

static void test_dirty_needed_stress(void) {
    const size_t pg = (size_t)g_pg;
    needed_stress_ctx ctx;
    memset(&ctx, 0, sizeof ctx);
    ctx.pg = pg;
    ctx.dirty_pages = 48;
    ctx.clean_mem = mmap(NULL, 16 * pg, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    ctx.dirty_mem = mmap(NULL, ctx.dirty_pages * pg, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    ctx.churn_mem = mmap(NULL, 4 * pg, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    CHECK(ctx.clean_mem != MAP_FAILED && ctx.dirty_mem != MAP_FAILED && ctx.churn_mem != MAP_FAILED, "mmap stress pools");
    if (ctx.clean_mem == MAP_FAILED || ctx.dirty_mem == MAP_FAILED || ctx.churn_mem == MAP_FAILED) return;

    nvn_dirty_add_range(ctx.clean_mem, 16 * pg);
    nvn_dirty_add_range(ctx.dirty_mem, ctx.dirty_pages * pg);
    ctx.clean_span = nvn_dirty_span(ctx.clean_mem, 16 * pg);
    ctx.dirty_span = nvn_dirty_span(ctx.dirty_mem, ctx.dirty_pages * pg);
    ctx.clean_stamp = nvn_dirty_now();
    ctx.dirty_stamp = nvn_dirty_now();
    ctx.pnow = nvn_dirty_now();
    ctx.limit = UINT64_MAX;

    pthread_t wr, rd[4];
    pthread_create(&wr, NULL, needed_writer_fn, &ctx);
    for (int i = 0; i < 4; i++) pthread_create(&rd[i], NULL, needed_reader_fn, &ctx);
    pthread_join(wr, NULL);
    for (int i = 0; i < 4; i++) pthread_join(rd[i], NULL);

    CHECK(atomic_load(&ctx.stale_errs) == 0, "zero errors on clean_seqlock_try under concurrent churn");
    CHECK(atomic_load(&ctx.reads) > 0, "readers executed (%llu)", (unsigned long long)atomic_load(&ctx.reads));
    // Sentinel page 0 was stamped after dirty_stamp with limit=UINT64_MAX: MUST return 1
    CHECK(nvn_dirty_needed(ctx.dirty_span, ctx.dirty_mem, ctx.dirty_pages * pg, ctx.dirty_stamp, ctx.pnow, UINT64_MAX) == 1,
          "sentinel page 0 detected as needed after stress");

    nvn_dirty_remove_range(ctx.clean_mem);
    nvn_dirty_remove_range(ctx.dirty_mem);
    munmap(ctx.clean_mem, 16 * pg);
    munmap(ctx.dirty_mem, ctx.dirty_pages * pg);
    munmap(ctx.churn_mem, 4 * pg);
    printf("PART1_DIRTY_NEEDED_STRESS_OK reads=%llu\n", (unsigned long long)atomic_load(&ctx.reads));
}

// =============================================================================
// Part 2: protect_range_locked 16-byte PG_PROT NEON skip + read-before-CAS
// =============================================================================
static void test_protect_range_functional(void) {
    const size_t pg = (size_t)g_pg;
    const size_t np = 128;
    uint8_t *mem = mmap(NULL, np * pg, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    CHECK(mem != MAP_FAILED, "mmap 128 pages for protect_range_locked");
    if (mem == MAP_FAILED) return;

    nvn_dirty_add_range(mem, np * pg);
    range_t *r = (range_t *)nvn_dirty_span(mem, np * pg);
    CHECK(r != NULL, "span registered");
    if (!r) { munmap(mem, np * pg); return; }

    // 1. Initial protect of all 128 pages -> 1 batched mprotect of 128 pages
    uint64_t mc0 = 0, mp0 = 0, mc1 = 0, mp1 = 0;
    nvn_dirty_mp_stats(&mc0, &mp0, NULL);
    nvn_dirty_protect(mem, np * pg);
    nvn_dirty_mp_stats(&mc1, &mp1, NULL);
    CHECK(mc1 - mc0 == 1 && mp1 - mp0 == np, "initial protect 1 mprotect of %zu pages (got calls=%llu pages=%llu)",
          np, (unsigned long long)(mc1 - mc0), (unsigned long long)(mp1 - mp0));
    int all_prot = 1;
    for (size_t i = 0; i < np; i++) if (atomic_load(&r->state[i]) != PG_PROT) all_prot = 0;
    CHECK(all_prot, "all 128 pages PG_PROT after initial protect");

    // 2. Re-protect already-PG_PROT range -> 16-byte NEON skip + read-before-CAS -> 0 mprotect calls!
    nvn_dirty_mp_stats(&mc0, &mp0, NULL);
    nvn_dirty_protect(mem, np * pg);
    nvn_dirty_mp_stats(&mc1, &mp1, NULL);
    CHECK(mc1 == mc0 && mp1 == mp0, "re-protecting already PG_PROT range issues 0 mprotects");

    // 3. Poke single-page holes at every 0..15 alignment and boundary, verify exact re-protect
    static const size_t holes[] = {0, 1, 7, 15, 16, 17, 31, 32, 47, 48, 63, 64, 111, 112, 126, 127};
    for (size_t hi = 0; hi < sizeof(holes) / sizeof(holes[0]); hi++) {
        size_t p = holes[hi];
        CHECK(on_fault(mem + p * pg, 1, NULL) == 1, "on_fault releases page %zu", p);
        CHECK(atomic_load(&r->state[p]) == PG_NONE, "page %zu is PG_NONE after on_fault", p);
        mem[p * pg] = (uint8_t)(hi + 1); // proves page is genuinely writable
        nvn_dirty_mp_stats(&mc0, &mp0, NULL);
        nvn_dirty_protect(mem, np * pg);
        nvn_dirty_mp_stats(&mc1, &mp1, NULL);
        CHECK(mc1 - mc0 == 1 && mp1 - mp0 == 1, "re-protect single hole at %zu: 1 call, 1 page (got %llu, %llu)",
              p, (unsigned long long)(mc1 - mc0), (unsigned long long)(mp1 - mp0));
        CHECK(atomic_load(&r->state[p]) == PG_PROT, "page %zu is PG_PROT again", p);
        CHECK(atomic_load(&r->pgen[p]) > 0, "page %zu pgen updated after write+reprotect", p);
    }

    // 4. Poke a 19-page run spanning 16-byte boundaries (pages 13..31) via prep_write
    prep_write(mem + 13 * pg, 19 * pg);
    for (size_t k = 13; k < 32; k++) CHECK(atomic_load(&r->state[k]) == PG_NONE, "prep_write released page %zu", k);
    nvn_dirty_mp_stats(&mc0, &mp0, NULL);
    nvn_dirty_protect(mem, np * pg);
    nvn_dirty_mp_stats(&mc1, &mp1, NULL);
    CHECK(mc1 - mc0 == 1 && mp1 - mp0 == 19, "re-protect 19-page run: 1 call, 19 pages (got %llu, %llu)",
          (unsigned long long)(mc1 - mc0), (unsigned long long)(mp1 - mp0));

    // 5. Hold / rearm (PROT_REARM) test on a separate 64-page pool
    uint8_t *hmem = mmap(NULL, 64 * pg, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    CHECK(hmem != MAP_FAILED, "mmap 64 pages for PROT_REARM");
    if (hmem != MAP_FAILED) {
        nvn_dirty_add_range(hmem, 64 * pg);
        range_t *hr = (range_t *)nvn_dirty_span(hmem, 64 * pg);
        nvn_dirty_hold h = {0};
        CHECK(nvn_dirty_hold_protect(hmem + 8 * pg, 32 * pg, NVN_WP_PKG_UP, &h) == 1, "hold_protect succeeded");
        // Re-arming when all 32 held pages are already PG_PROT -> 0 mprotects
        nvn_dirty_mp_stats(&mc0, &mp0, NULL);
        nvn_dirty_reprotect_held(&h, NVN_WP_PKG_UP);
        nvn_dirty_mp_stats(&mc1, &mp1, NULL);
        CHECK(mc1 == mc0 && mp1 == mp0, "reprotect_held on already-PG_PROT span issues 0 mprotects");
        // Fault pages 10 and 25, rearm -> 2 mprotect calls (2 pages)
        CHECK(on_fault(hmem + 10 * pg, 1, NULL) == 1, "on_fault held page 10");
        CHECK(on_fault(hmem + 25 * pg, 1, NULL) == 1, "on_fault held page 25");
        nvn_dirty_mp_stats(&mc0, &mp0, NULL);
        nvn_dirty_reprotect_held(&h, NVN_WP_PKG_UP);
        nvn_dirty_mp_stats(&mc1, &mp1, NULL);
        CHECK(mc1 - mc0 == 2 && mp1 - mp0 == 2, "reprotect_held re-arms exact 2 faulted pages");
        CHECK(atomic_load(&hr->state[10]) == PG_PROT && atomic_load(&hr->state[25]) == PG_PROT, "held pages PG_PROT");
        CHECK(atomic_load(&hr->state[0]) == PG_NONE && atomic_load(&hr->state[50]) == PG_NONE, "unheld pages stayed PG_NONE");
        nvn_dirty_unhold(&h);
        CHECK(atomic_load(&hr->state[10]) == PG_NONE && atomic_load(&hr->state[25]) == PG_NONE, "unhold released pages");
        nvn_dirty_remove_range(hmem);
        munmap(hmem, 64 * pg);
    }

    nvn_dirty_remove_range(mem);
    munmap(mem, np * pg);
    printf("PART2_PROTECT_FUNCTIONAL_OK\n");
}

typedef struct {
    uint8_t *mem;
    size_t pg, np;
    nvn_dirty_hold hold;
    _Atomic int stop;
    _Atomic uint64_t faults, preps, prots;
} prot_stress_ctx;

static void *prot_rearm_fn(void *arg) {
    prot_stress_ctx *c = (prot_stress_ctx *)arg;
    uint32_t rng = 0x13572468u;
    int iters = DM_DIRTY_TSAN ? 250 : 800;
    for (int i = 0; i < iters; i++) {
        if ((i & 3) == 0) {
            nvn_dirty_reprotect_held(&c->hold, NVN_WP_PKG_UP);
        } else {
            size_t p = xorshift32(&rng) % (uint32_t)(c->np - 8);
            size_t n = 1 + (xorshift32(&rng) % 24);
            if (p + n > c->np) n = c->np - p;
            nvn_dirty_hold sub = c->hold;
            sub.lo = (uintptr_t)(c->mem + p * c->pg);
            sub.hi = (uintptr_t)(c->mem + (p + n) * c->pg);
            nvn_dirty_reprotect_held(&sub, NVN_WP_PKG_UP);
        }
        atomic_fetch_add_explicit(&c->prots, 1, memory_order_relaxed);
    }
    atomic_store_explicit(&c->stop, 1, memory_order_release);
    return NULL;
}

static void *prot_fault_fn(void *arg) {
    prot_stress_ctx *c = (prot_stress_ctx *)arg;
    uint32_t rng = 0xdeadc0deu;
    while (!atomic_load_explicit(&c->stop, memory_order_acquire)) {
        size_t p = xorshift32(&rng) % (uint32_t)c->np;
        if (on_fault(c->mem + p * c->pg, 1, NULL))
            atomic_fetch_add_explicit(&c->faults, 1, memory_order_relaxed);
    }
    return NULL;
}

static void *prot_prep_fn(void *arg) {
    prot_stress_ctx *c = (prot_stress_ctx *)arg;
    uint32_t rng = 0xfaceb00cu;
    while (!atomic_load_explicit(&c->stop, memory_order_acquire)) {
        size_t p = xorshift32(&rng) % (uint32_t)(c->np - 4);
        size_t n = 1 + (xorshift32(&rng) % 6);
        if (p + n > c->np) n = c->np - p;
        prep_write(c->mem + p * c->pg, n * c->pg);
        atomic_fetch_add_explicit(&c->preps, 1, memory_order_relaxed);
    }
    return NULL;
}

static void test_protect_range_stress(void) {
    const size_t pg = (size_t)g_pg;
    prot_stress_ctx ctx;
    memset(&ctx, 0, sizeof ctx);
    ctx.pg = pg;
    ctx.np = 64;
    ctx.mem = mmap(NULL, ctx.np * pg, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    CHECK(ctx.mem != MAP_FAILED, "mmap 64 pages for protect stress");
    if (ctx.mem == MAP_FAILED) return;

    nvn_dirty_add_range(ctx.mem, ctx.np * pg);
    range_t *r = (range_t *)nvn_dirty_span(ctx.mem, ctx.np * pg);
    CHECK(nvn_dirty_hold_protect(ctx.mem, ctx.np * pg, NVN_WP_PKG_UP, &ctx.hold) == 1, "initial hold_protect");

    pthread_t tp, tf, tw;
    pthread_create(&tp, NULL, prot_rearm_fn, &ctx);
    pthread_create(&tf, NULL, prot_fault_fn, &ctx);
    pthread_create(&tw, NULL, prot_prep_fn, &ctx);
    pthread_join(tp, NULL);
    pthread_join(tf, NULL);
    pthread_join(tw, NULL);

    // Final sticky protect + reprotect must leave every single page PG_PROT (0 missed pages, 0 stuck BUSY)
    nvn_dirty_reprotect_held(&ctx.hold, NVN_WP_PKG_UP);
    int missed = 0;
    for (size_t i = 0; i < ctx.np; i++) {
        if (atomic_load(&r->state[i]) != PG_PROT) missed++;
    }
    CHECK(missed == 0, "0 missed pages after concurrent protect/fault/prep stress (missed=%d)", missed);

    // Now test sticky protect_range_locked (exercises 16-byte NEON PG_PROT skip under concurrent faults)
    atomic_store(&ctx.stop, 0);
    pthread_create(&tf, NULL, prot_fault_fn, &ctx);
    pthread_create(&tw, NULL, prot_prep_fn, &ctx);
    int sticky_iters = DM_DIRTY_TSAN ? 150 : 500;
    for (int i = 0; i < sticky_iters; i++) nvn_dirty_protect(ctx.mem, ctx.np * pg);
    atomic_store_explicit(&ctx.stop, 1, memory_order_release);
    pthread_join(tf, NULL);
    pthread_join(tw, NULL);

    nvn_dirty_protect(ctx.mem, ctx.np * pg);
    missed = 0;
    for (size_t i = 0; i < ctx.np; i++) {
        if (atomic_load(&r->state[i]) != PG_PROT) missed++;
    }
    CHECK(missed == 0, "0 missed pages after concurrent sticky NEON protect/fault/prep stress (missed=%d)", missed);

    nvn_dirty_remove_range(ctx.mem);
    munmap(ctx.mem, ctx.np * pg);
    printf("PART2_PROTECT_STRESS_OK prots=%llu faults=%llu preps=%llu\n",
           (unsigned long long)atomic_load(&ctx.prots),
           (unsigned long long)atomic_load(&ctx.faults),
           (unsigned long long)atomic_load(&ctx.preps));
}

// =============================================================================
// Part 3: rec_expand bit-for-bit parity (W45 ref vs W46) + nq_job 32-slot pool
// =============================================================================
static inline uint8_t *t_xrec_raw(uint8_t *out, size_t *n, uint32_t op, size_t payload) {
    uint32_t sz = (uint32_t)((8 + payload + 7) & ~(size_t)7);
    uint8_t *p = out + *n;
    op_hdr h = {op, sz};
    memcpy(p, &h, 8);
    size_t pad = (size_t)sz - 8 - payload;
    if (pad) memset(p + 8 + payload, 0, pad);
    *n += sz;
    return p + 8;
}
static inline uint32_t t_get32(const uint8_t **q) { uint32_t v; memcpy(&v, *q, 4); *q += 4; return v; }
static inline uint64_t t_get64(const uint8_t **q) { uint64_t v; memcpy(&v, *q, 8); *q += 8; return v; }

// Exact W45 reference implementation
static __attribute__((noinline)) size_t rec_expand_w45(const uint8_t *rec_, uint8_t *out) {
    op_hdr h; memcpy(&h, rec_, 8); uint32_t a = h.op >> 8; const uint8_t *q = rec_ + 8; size_t n = 0;
    size_t avail = h.size >= 8 ? (size_t)h.size - 8 : 0;
    switch (h.op & 0xff) {
    case OPC_DRAW: case OPC_DRAW_INST: case OPC_DRAW_IND: {
        size_t need = (h.op & 0xff) == OPC_DRAW_INST ? 16 : 8;
        if (avail < need) return 0;
        p_draw d = { .prim = (int32_t)(a & 0xff), .instances = 1 };
        if ((h.op & 0xff) == OPC_DRAW_IND) d.ind = t_get64(&q);
        else { d.first = (int32_t)t_get32(&q); d.count = (int32_t)t_get32(&q); if ((h.op & 0xff) == OPC_DRAW_INST) { d.base_instance = (int32_t)t_get32(&q); d.instances = (int32_t)t_get32(&q); } }
        size_t k = d.ind ? sizeof d : offsetof(p_draw, ind); memcpy(t_xrec_raw(out, &n, OP_DRAW, k), &d, k); break; }
    case OPC_HANDLES: {
        int cnt = (int)(a >> 17 & 0x3f);
        if (cnt > 32 || (size_t)cnt * 4 > avail) return 0;
        p_bind_handles *r = (p_bind_handles *)t_xrec_raw(out, &n, a & 0x3f, offsetof(p_bind_handles, h) + 8 * (size_t)cnt);
        r->stage = (int32_t)(a >> 6 & 7); r->first = (int32_t)(a >> 9 & 0xff); r->n = cnt; r->defer = 0; r->src = 0;
        for (int i = 0; i < cnt; i++) r->h[i] = t_get32(&q);
        break; }
    case OPC_UBO: {
        uint32_t st = a & 7, first = a >> 3 & 0xf, cnt = a >> 7 & 0x1f;
        if (cnt > 16 || (size_t)cnt * 8 > avail) return 0;
        const op_hdr uh = {OP_BIND_UBO_SMALL, (uint32_t)(8 + sizeof(p_bind_ubo_small))};
        uint8_t *dst = out;
        for (uint32_t i = 0; i < cnt; i++, dst += 8 + sizeof(p_bind_ubo_small)) {
            uint64_t v = t_get64(&q);
            p_bind_ubo_small u = {(uint16_t)st, (uint16_t)(first + i), (uint32_t)(v >> 40), (v & ((UINT64_C(1) << 40) - 1)) << 8};
            memcpy(dst, &uh, 8); memcpy(dst + 8, &u, sizeof u);
        }
        return (size_t)(dst - out); }
    case OPC_STATE: case OPC_STATE8: {
        size_t k = (h.op & 0xff) == OPC_STATE ? 4 : 8;
        if (k == 8 && avail < 8) return 0;
        p_bind_state *r = (p_bind_state *)t_xrec_raw(out, &n, OP_BIND_STATE, offsetof(p_bind_state, bytes) + k); r->kind = (int32_t)(a & 7);
        if (k == 4) { uint32_t v = a >> 3; memcpy(r->bytes, &v, 4); } else memcpy(r->bytes, q, 8);
        break; }
    default: abort();
    }
    return n;
}

// Exact mirror of W46 hle_nvn.c rec_expand fast paths
static __attribute__((noinline)) size_t rec_expand_w46(const uint8_t *rec_, uint8_t *out) {
    op_hdr h; memcpy(&h, rec_, 8); uint32_t a = h.op >> 8; const uint8_t *q = rec_ + 8; size_t n = 0;
    size_t avail = h.size >= 8 ? (size_t)h.size - 8 : 0;
    switch (h.op & 0xff) {
    case OPC_DRAW: {
        if (avail < 8) return 0;
        _Static_assert(offsetof(p_draw, ind) == 24 && offsetof(p_draw, base_instance) == 16, "OP_DRAW direct layout");
        const op_hdr dh = {OP_DRAW, (uint32_t)(8 + offsetof(p_draw, ind))};
        memcpy(out, &dh, 8);
        p_draw *d = (p_draw *)(out + 8);
        d->prim = (int32_t)(a & 0xff);
        d->first = (int32_t)t_get32(&q);
        d->count = (int32_t)t_get32(&q);
        d->instances = 1;
        d->base_instance = 0;
        memset(out + 8 + offsetof(p_draw, base_instance) + 4, 0, offsetof(p_draw, ind) - (offsetof(p_draw, base_instance) + 4));
        return 8 + offsetof(p_draw, ind); }
    case OPC_DRAW_INST: case OPC_DRAW_IND: {
        size_t need = (h.op & 0xff) == OPC_DRAW_INST ? 16 : 8;
        if (avail < need) return 0;
        p_draw d = { .prim = (int32_t)(a & 0xff), .instances = 1 };
        if ((h.op & 0xff) == OPC_DRAW_IND) d.ind = t_get64(&q);
        else { d.first = (int32_t)t_get32(&q); d.count = (int32_t)t_get32(&q); d.base_instance = (int32_t)t_get32(&q); d.instances = (int32_t)t_get32(&q); }
        size_t k = d.ind ? sizeof d : offsetof(p_draw, ind); memcpy(t_xrec_raw(out, &n, OP_DRAW, k), &d, k); break; }
    case OPC_HANDLES: {
        int cnt = (int)(a >> 17 & 0x3f);
        if (cnt > 32 || (size_t)cnt * 4 > avail) return 0;
        p_bind_handles *r = (p_bind_handles *)t_xrec_raw(out, &n, a & 0x3f, offsetof(p_bind_handles, h) + 8 * (size_t)cnt);
        r->stage = (int32_t)(a >> 6 & 7); r->first = (int32_t)(a >> 9 & 0xff); r->n = cnt; r->defer = 0; r->src = 0;
        int i = 0;
#if defined(__aarch64__)
        for (; i + 4 <= cnt; i += 4, q += 16) {
            uint32x4_t v = vld1q_u32((const uint32_t *)q);
            vst1q_u64(&r->h[i], vmovl_u32(vget_low_u32(v)));
            vst1q_u64(&r->h[i + 2], vmovl_high_u32(v));
        }
#endif
        for (; i < cnt; i++) r->h[i] = t_get32(&q);
        break; }
    case OPC_UBO: {
        uint32_t st = a & 7, first = a >> 3 & 0xf, cnt = a >> 7 & 0x1f;
        if (cnt > 16 || (size_t)cnt * 8 > avail) return 0;
        _Static_assert(sizeof(p_bind_ubo_small) == 16 && __BYTE_ORDER__ == __ORDER_LITTLE_ENDIAN__, "OP_BIND_UBO_SMALL direct layout");
        const uint64_t uh64 = (uint64_t)OP_BIND_UBO_SMALL | ((uint64_t)(8 + sizeof(p_bind_ubo_small)) << 32);
        uint8_t *dst = out;
        for (uint32_t i = 0; i < cnt; i++, dst += 8 + sizeof(p_bind_ubo_small)) {
            uint64_t v = t_get64(&q);
            uint64_t meta = (uint64_t)(uint16_t)st | ((uint64_t)(uint16_t)(first + i) << 16) | ((v >> 40) << 32);
            uint64_t addr = (v & ((UINT64_C(1) << 40) - 1)) << 8;
            memcpy(dst, &uh64, 8);
            memcpy(dst + 8, &meta, 8);
            memcpy(dst + 16, &addr, 8);
        }
        return (size_t)(dst - out); }
    case OPC_STATE: {
        _Static_assert(offsetof(p_bind_state, bytes) == 4, "OP_BIND_STATE direct layout");
        const op_hdr sh = {OP_BIND_STATE, 16};
        memcpy(out, &sh, 8);
        int32_t kind = (int32_t)(a & 7);
        uint32_t v = a >> 3;
        memcpy(out + 8, &kind, 4);
        memcpy(out + 12, &v, 4);
        return 16; }
    case OPC_STATE8: {
        if (avail < 8) return 0;
        const op_hdr sh = {OP_BIND_STATE, 24};
        memcpy(out, &sh, 8);
        int32_t kind = (int32_t)(a & 7);
        uint32_t pad = 0;
        memcpy(out + 8, &kind, 4);
        memcpy(out + 12, q, 8);
        memcpy(out + 20, &pad, 4);
        return 24; }
    default: abort();
    }
    return n;
}

static void check_expand_eq(const uint8_t *rec, const char *label) {
    _Alignas(16) uint8_t o45[REC_EXPAND_MAX], o46[REC_EXPAND_MAX];
    memset(o45, 0xAA, sizeof o45);
    memset(o46, 0x55, sizeof o46);
    size_t n45 = rec_expand_w45(rec, o45);
    size_t n46 = rec_expand_w46(rec, o46);
    CHECK(n45 == n46, "%s: size mismatch w45=%zu w46=%zu", label, n45, n46);
    if (n45 == n46 && n45 > 0) {
        CHECK(memcmp(o45, o46, n45) == 0, "%s: byte-for-byte mismatch (len=%zu)", label, n45);
    }
}

static void test_rec_expand_parity(void) {
    _Alignas(8) uint8_t rec[256];

    // 1. OPC_DRAW + truncation
    for (uint32_t prim = 0; prim < 10; prim++) {
        op_hdr h = {OPC_DRAW | (prim << 8), 16};
        int32_t args[2] = {(int32_t)(prim * 17 - 3), (int32_t)(300 + prim * 9)};
        memcpy(rec, &h, 8); memcpy(rec + 8, args, 8);
        check_expand_eq(rec, "OPC_DRAW");
    }
    { op_hdr h = {OPC_DRAW | (4u << 8), 8}; memcpy(rec, &h, 8); check_expand_eq(rec, "OPC_DRAW_trunc0"); CHECK(rec_expand_w46(rec, rec + 64) == 0, "OPC_DRAW trunc returns 0"); }
    { op_hdr h = {OPC_DRAW | (4u << 8), 12}; memcpy(rec, &h, 8); check_expand_eq(rec, "OPC_DRAW_trunc4"); CHECK(rec_expand_w46(rec, rec + 64) == 0, "OPC_DRAW trunc4 returns 0"); }

    // 2. OPC_DRAW_INST + truncation
    {
        op_hdr h = {OPC_DRAW_INST | (4u << 8), 24};
        int32_t args[4] = {12, 360, 5, 64};
        memcpy(rec, &h, 8); memcpy(rec + 8, args, 16);
        check_expand_eq(rec, "OPC_DRAW_INST");
        h.size = 16; memcpy(rec, &h, 8);
        check_expand_eq(rec, "OPC_DRAW_INST_trunc");
        CHECK(rec_expand_w46(rec, rec + 64) == 0, "OPC_DRAW_INST trunc returns 0");
    }

    // 3. OPC_DRAW_IND (ind==0 and ind!=0) + truncation
    {
        op_hdr h = {OPC_DRAW_IND | (5u << 8), 16};
        uint64_t ind = 0x123456789abc00ull;
        memcpy(rec, &h, 8); memcpy(rec + 8, &ind, 8);
        check_expand_eq(rec, "OPC_DRAW_IND_nz");
        ind = 0; memcpy(rec + 8, &ind, 8);
        check_expand_eq(rec, "OPC_DRAW_IND_zero");
        h.size = 12; memcpy(rec, &h, 8);
        check_expand_eq(rec, "OPC_DRAW_IND_trunc");
        CHECK(rec_expand_w46(rec, rec + 64) == 0, "OPC_DRAW_IND trunc returns 0");
    }

    // 4. OPC_HANDLES cnt=0..32 (all 4-wide NEON + scalar tails + high-bit u32 values) + truncation + cnt>32
    static const uint32_t handle_ops[3] = {OP_BIND_TEX, OP_BIND_SAMP, OP_BIND_IMG};
    for (int cnt = 0; cnt <= 32; cnt++) {
        uint32_t op = handle_ops[cnt % 3];
        uint32_t st = (uint32_t)(cnt % 5);
        uint32_t first = (uint32_t)((cnt * 3) & 0x7f);
        uint32_t a = op | (st << 6) | (first << 9) | ((uint32_t)cnt << 17);
        uint32_t sz = (uint32_t)((8 + (size_t)cnt * 4 + 7) & ~(size_t)7);
        op_hdr h = {OPC_HANDLES | (a << 8), sz};
        memcpy(rec, &h, 8);
        uint32_t hs[32];
        for (int i = 0; i < cnt; i++) {
            // Mix low values and high-bit values (bit 31 set) to verify unsigned zero extension
            hs[i] = (i & 1) ? (0x80000000u | ((uint32_t)i * 0x10101u + 0x5a5au)) : ((uint32_t)i * 73u + 1u);
        }
        if (cnt) memcpy(rec + 8, hs, (size_t)cnt * 4);
        check_expand_eq(rec, "OPC_HANDLES");
    }
    {
        uint32_t a_over = OP_BIND_TEX | (1u << 6) | (33u << 17);
        op_hdr h = {OPC_HANDLES | (a_over << 8), 8 + 33 * 4};
        memcpy(rec, &h, 8);
        check_expand_eq(rec, "OPC_HANDLES_cnt33");
        CHECK(rec_expand_w46(rec, rec + 160) == 0, "OPC_HANDLES cnt=33 returns 0");
        uint32_t a_ok = OP_BIND_TEX | (1u << 6) | (5u << 17);
        op_hdr ht = {OPC_HANDLES | (a_ok << 8), 8 + 16}; // needs 20 bytes
        memcpy(rec, &ht, 8);
        check_expand_eq(rec, "OPC_HANDLES_trunc");
        CHECK(rec_expand_w46(rec, rec + 160) == 0, "OPC_HANDLES trunc returns 0");
    }

    // 5. OPC_UBO cnt=0..16 + truncation + cnt>16
    for (uint32_t cnt = 0; cnt <= 16; cnt++) {
        uint32_t st = cnt % 6, first = (cnt * 5) & 0xf;
        uint32_t a = st | (first << 3) | (cnt << 7);
        op_hdr h = {OPC_UBO | (a << 8), 8 + cnt * 8};
        memcpy(rec, &h, 8);
        uint64_t ents[16];
        for (uint32_t i = 0; i < cnt; i++) {
            uint64_t addr40 = (i == 0) ? ((UINT64_C(1) << 40) - 1) : ((0x12345000ull + (uint64_t)i * 0x400) >> 8);
            uint64_t sz24 = (i == cnt - 1) ? 0xffffffull : (256ull + i * 64ull);
            ents[i] = (addr40 & ((UINT64_C(1) << 40) - 1)) | (sz24 << 40);
        }
        if (cnt) memcpy(rec + 8, ents, cnt * 8);
        check_expand_eq(rec, "OPC_UBO");
    }
    {
        uint32_t a_over = 1u | (17u << 7);
        op_hdr h = {OPC_UBO | (a_over << 8), 8 + 17 * 8};
        memcpy(rec, &h, 8);
        check_expand_eq(rec, "OPC_UBO_cnt17");
        CHECK(rec_expand_w46(rec, rec + 160) == 0, "OPC_UBO cnt=17 returns 0");
        uint32_t a_ok = 1u | (4u << 7);
        op_hdr ht = {OPC_UBO | (a_ok << 8), 8 + 24}; // needs 32 bytes
        memcpy(rec, &ht, 8);
        check_expand_eq(rec, "OPC_UBO_trunc");
        CHECK(rec_expand_w46(rec, rec + 160) == 0, "OPC_UBO trunc returns 0");
    }

    // 6. OPC_STATE (all kinds, edge 21-bit values) & OPC_STATE8 + truncation
    static const uint32_t svals[4] = {0u, 1u, 0x155555u, 0x1fffffu};
    for (uint32_t kind = 0; kind < 8; kind++) {
        for (int vi = 0; vi < 4; vi++) {
            uint32_t a = kind | (svals[vi] << 3);
            op_hdr h = {OPC_STATE | (a << 8), 8};
            memcpy(rec, &h, 8);
            check_expand_eq(rec, "OPC_STATE");
        }
        op_hdr h8 = {OPC_STATE8 | (kind << 8), 16};
        uint64_t st8 = 0xdeadbeef01234567ull ^ ((uint64_t)kind << 56);
        memcpy(rec, &h8, 8); memcpy(rec + 8, &st8, 8);
        check_expand_eq(rec, "OPC_STATE8");
    }
    {
        op_hdr ht = {OPC_STATE8 | (5u << 8), 12};
        memcpy(rec, &ht, 8);
        check_expand_eq(rec, "OPC_STATE8_trunc");
        CHECK(rec_expand_w46(rec, rec + 64) == 0, "OPC_STATE8 trunc returns 0");
    }

    printf("PART3_REC_EXPAND_PARITY_OK\n");
}

// Mirror of nvn_queue.inc nq_job + 32-slot DM_LINE freelist
typedef struct t_nq_job {
    struct t_nq_job *next;
    void *first, *last, *receipt, *owned;
    nvn_hmap objects;
    uint64_t last_prog_src;
    void *last_prog_owned;
    uint64_t frame, submitted, written, seq;
} t_nq_job;

DM_LINE(os_unfair_lock, t_nq_job_pool_lk, OS_UNFAIR_LOCK_INIT);
#define t_nq_job_pool_lk (t_nq_job_pool_lk_line_.t_nq_job_pool_lk)
enum { T_NQ_JOB_POOL_MAX = 32 };
static t_nq_job *t_nq_job_pool[T_NQ_JOB_POOL_MAX];
static unsigned t_nq_job_npool;

static t_nq_job *t_nq_job_alloc(void) {
    t_nq_job *j = NULL;
    os_unfair_lock_lock(&t_nq_job_pool_lk);
    if (t_nq_job_npool) j = t_nq_job_pool[--t_nq_job_npool];
    os_unfair_lock_unlock(&t_nq_job_pool_lk);
    if (j) return j;
    j = calloc(1, sizeof *j);
    if (!j) abort();
    return j;
}

static void t_nq_job_recycle(t_nq_job *j) {
    if (!j) return;
    memset(j, 0, sizeof *j);
    os_unfair_lock_lock(&t_nq_job_pool_lk);
    if (t_nq_job_npool < T_NQ_JOB_POOL_MAX) {
        t_nq_job_pool[t_nq_job_npool++] = j;
        j = NULL;
    }
    os_unfair_lock_unlock(&t_nq_job_pool_lk);
    free(j);
}

static void t_nq_job_pool_drain(void) {
    os_unfair_lock_lock(&t_nq_job_pool_lk);
    while (t_nq_job_npool) free(t_nq_job_pool[--t_nq_job_npool]);
    os_unfair_lock_unlock(&t_nq_job_pool_lk);
}

static int mem_is_zero(const void *p, size_t n) {
    const uint8_t *b = (const uint8_t *)p;
    for (size_t i = 0; i < n; i++) if (b[i]) return 0;
    return 1;
}

static void *job_pool_worker(void *arg) {
    uint64_t tid = (uint64_t)(uintptr_t)arg;
    const int iters = DM_DIRTY_TSAN ? 8000 : 25000;
    for (int i = 0; i < iters; i++) {
        t_nq_job *a = t_nq_job_alloc();
        t_nq_job *b = t_nq_job_alloc();
        CHECK(mem_is_zero(a, sizeof *a), "recycled job a is 100%% zeroed");
        CHECK(mem_is_zero(b, sizeof *b), "recycled job b is 100%% zeroed");
        a->frame = (tid << 32) | (uint64_t)i;
        a->seq = 0xabcdef0123456789ull ^ tid;
        b->written = a->frame ^ 0x55aa55aaull;
        b->submitted = (uint64_t)i + 1;
        CHECK(a->frame == ((tid << 32) | (uint64_t)i) && b->submitted == (uint64_t)i + 1, "no cross-thread aliasing");
        t_nq_job_recycle(a);
        t_nq_job_recycle(b);
    }
    return NULL;
}

static void test_nq_job_freelist(void) {
    CHECK(((uintptr_t)&t_nq_job_pool_lk_line_ & 127u) == 0, "DM_LINE nq_job_pool_lk is 128B aligned");
    CHECK(sizeof(t_nq_job_pool_lk_line_) >= 128, "DM_LINE nq_job_pool_lk occupies >= 128B");
    t_nq_job_pool_drain();

    // Fill 64 jobs, dirty every byte, recycle all 64 -> pool caps at 32
    t_nq_job *jobs[64];
    for (int i = 0; i < 64; i++) {
        jobs[i] = t_nq_job_alloc();
        CHECK(mem_is_zero(jobs[i], sizeof *jobs[i]), "fresh job %d zeroed", i);
        memset(jobs[i], 0xCC, sizeof *jobs[i]);
    }
    for (int i = 0; i < 64; i++) t_nq_job_recycle(jobs[i]);
    CHECK(t_nq_job_npool == T_NQ_JOB_POOL_MAX, "pool capped at 32 (got %u)", t_nq_job_npool);

    // Pop 32 recycled jobs and verify 100% zeroed
    for (int i = 0; i < 32; i++) {
        jobs[i] = t_nq_job_alloc();
        CHECK(mem_is_zero(jobs[i], sizeof *jobs[i]), "recycled job %d is 100%% zeroed", i);
    }
    CHECK(t_nq_job_npool == 0, "pool empty after 32 pops");
    for (int i = 0; i < 32; i++) t_nq_job_recycle(jobs[i]);

    // Multi-threaded 8-thread TSan stress
    pthread_t th[8];
    for (int i = 0; i < 8; i++) pthread_create(&th[i], NULL, job_pool_worker, (void *)(uintptr_t)(i + 1));
    for (int i = 0; i < 8; i++) pthread_join(th[i], NULL);
    CHECK(t_nq_job_npool <= T_NQ_JOB_POOL_MAX, "pool count <= 32 after MT stress (%u)", t_nq_job_npool);

    t_nq_job_pool_drain();
    printf("PART3_NQ_JOB_FREELIST_OK\n");
}

// =============================================================================
// Part 4: Apple Silicon -O2 Before/After Microbenchmarks
// =============================================================================
#if !DM_DIRTY_TSAN
static __attribute__((noinline)) int nvn_dirty_needed_w45_baseline(const void *span, const void *addr, size_t len, uint64_t stamp, uint64_t pnow, uint64_t limit) {
    if (!len) return 0;
    uintptr_t a = (uintptr_t)addr;
    if (a + len < a) return 1;
    range_t *r = pin_span((range_t *)span, a, len);
    if (!r) return 1;
    int w = stamp < atomic_load_explicit(&r->born, memory_order_relaxed) || !pnow;
    if (!w && atomic_load_explicit(&r->last, memory_order_acquire) > stamp) {
        uintptr_t p = (a - rb(r)) >> g_shift, q = (a + len - 1 - rb(r)) >> g_shift;
        for (uintptr_t i = p; i <= q && !w; i++) {
            uint64_t g = atomic_load_explicit(&r->gen[i], memory_order_relaxed);
            w = g > stamp && (g <= limit || atomic_load_explicit(&r->pgen[i], memory_order_relaxed) > pnow);
        }
        atomic_thread_fence(memory_order_acquire);
    }
    unpin(r);
    return w;
}

static __attribute__((noinline)) void protect_range_locked_w45_baseline(range_t *r, uintptr_t lo, uintptr_t hi, int src, int mode) {
    uintptr_t base = rb(r), p = (lo - base) >> g_shift, q = (hi - 1 - base) >> g_shift;
    uintptr_t run = 0; int open = 0;
    for (uintptr_t i = p; i <= q + 1; i++) {
        uint8_t st = PG_NONE;
        int want = i <= q && (mode != PROT_REARM || r->ref[i] > 0);
        int took = want && atomic_compare_exchange_strong(&r->state[i], &st, PG_BUSY);
        if (took && !open) { run = i; open = 1; }
        if (!took && open) { mp(rb(r) + (run << g_shift), (i - run) << g_shift, PROT_READ); uint64_t now = atomic_load(&g_now);
            atomic_fetch_add_explicit(&g_prot_by[src], i - run, memory_order_relaxed);
            for (uintptr_t k = run; k < i; k++) { if (atomic_load(&r->gen[k])) atomic_store(&r->pgen[k], now); atomic_store_explicit(&r->tag[k], (uint8_t)src, memory_order_relaxed); atomic_store(&r->state[k], PG_PROT); } open = 0; }
        if (!took && want && st == PG_BUSY && busy_wait(r, i)) i--;
    }
}

static __attribute__((noinline)) void protect_range_locked_w46_wrap(range_t *r, uintptr_t lo, uintptr_t hi, int src, int mode) {
    protect_range_locked(r, lo, hi, 0, src, mode);
}

static void run_benchmarks(void) {
    const size_t pg = (size_t)g_pg;
    const size_t np = 1024;
    uint8_t *mem = mmap(NULL, np * pg, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    if (mem == MAP_FAILED) return;
    nvn_dirty_add_range(mem, np * pg);
    range_t *r = (range_t *)nvn_dirty_span(mem, np * pg);
    uint64_t born = atomic_load_explicit(&r->born, memory_order_relaxed);
    uint64_t stamp = born + 100;
    volatile int sink = 0;

    // 1. nvn_dirty_needed on clean pool (pin/unpin RMW vs clean_seqlock_try)
    {
        const int iters = 2000000;
        for (int i = 0; i < 1000; i++) sink += nvn_dirty_needed(r, mem, np * pg, stamp, 10, stamp + 50);
        uint64_t t0 = mach_absolute_time();
        for (int i = 0; i < iters; i++) sink += nvn_dirty_needed_w45_baseline(r, mem, np * pg, stamp, 10, stamp + 50);
        double b_ns = ticks_to_ns_f(mach_absolute_time() - t0) / (double)iters;

        t0 = mach_absolute_time();
        for (int i = 0; i < iters; i++) sink += nvn_dirty_needed(r, mem, np * pg, stamp, 10, stamp + 50);
        double a_ns = ticks_to_ns_f(mach_absolute_time() - t0) / (double)iters;
        printf("BENCH_DIRTY_NEEDED_CLEAN before_ns=%.2f after_ns=%.2f speedup=%.2fx\n", b_ns, a_ns, b_ns / a_ns);
    }

    // 2. nvn_dirty_needed on 1024-page clean subspan in dirty pool (scalar vs 8-page NEON)
    {
        atomic_store_explicit(&r->last, stamp + 100, memory_order_release);
        for (size_t i = 0; i < np; i++) atomic_store_explicit(&r->gen[i], stamp - 1, memory_order_relaxed);
        const int iters = 200000;
        for (int i = 0; i < 100; i++) sink += nvn_dirty_needed(r, mem, np * pg, stamp, 10, stamp + 50);
        uint64_t t0 = mach_absolute_time();
        for (int i = 0; i < iters; i++) sink += nvn_dirty_needed_w45_baseline(r, mem, np * pg, stamp, 10, stamp + 50);
        double b_ns = ticks_to_ns_f(mach_absolute_time() - t0) / (double)iters;

        t0 = mach_absolute_time();
        for (int i = 0; i < iters; i++) sink += nvn_dirty_needed(r, mem, np * pg, stamp, 10, stamp + 50);
        double a_ns = ticks_to_ns_f(mach_absolute_time() - t0) / (double)iters;
        printf("BENCH_DIRTY_NEEDED_1024P before_ns=%.2f after_ns=%.2f speedup=%.2fx\n", b_ns, a_ns, b_ns / a_ns);
    }

    // 3. protect_range_locked on already-PG_PROT 1024-page range (unconditional CAS vs 16B NEON skip)
    {
        nvn_dirty_protect(mem, np * pg);
        const int iters = 50000;
        uintptr_t lo = (uintptr_t)mem, hi = lo + np * pg;
        pthread_mutex_lock(&g_slot_mu);
        for (int i = 0; i < 100; i++) protect_range_locked_w46_wrap(r, lo, hi, NVN_WP_OTHER, PROT_STICKY);
        uint64_t t0 = mach_absolute_time();
        for (int i = 0; i < iters; i++) protect_range_locked_w45_baseline(r, lo, hi, NVN_WP_OTHER, PROT_STICKY);
        double b_ns = ticks_to_ns_f(mach_absolute_time() - t0) / (double)iters;

        t0 = mach_absolute_time();
        for (int i = 0; i < iters; i++) protect_range_locked_w46_wrap(r, lo, hi, NVN_WP_OTHER, PROT_STICKY);
        double a_ns = ticks_to_ns_f(mach_absolute_time() - t0) / (double)iters;
        pthread_mutex_unlock(&g_slot_mu);
        printf("BENCH_PROTECT_PROT_1024P before_ns=%.2f after_ns=%.2f speedup=%.2fx\n", b_ns, a_ns, b_ns / a_ns);
    }

    nvn_dirty_remove_range(mem);
    munmap(mem, np * pg);

    // 4. rec_expand display-list stream (200 compact records: OPC_DRAW + OPC_HANDLES(8) + OPC_UBO(4) + OPC_STATE + OPC_STATE8)
    {
        enum { NREC = 200 };
        _Alignas(16) uint8_t stream[NREC * 64];
        size_t offs[NREC];
        size_t pos = 0;
        for (int i = 0; i < NREC; i++) {
            offs[i] = pos;
            uint8_t *p = stream + pos;
            switch (i % 5) {
            case 0: {
                op_hdr h = {OPC_DRAW | (4u << 8), 16};
                int32_t d[2] = {0, 360};
                memcpy(p, &h, 8); memcpy(p + 8, d, 8); pos += 16; break;
            }
            case 1: {
                uint32_t a = OP_BIND_TEX | (1u << 6) | (0u << 9) | (8u << 17);
                op_hdr h = {OPC_HANDLES | (a << 8), 40};
                uint32_t hs[8] = {10, 11, 12, 13, 14, 15, 16, 17};
                memcpy(p, &h, 8); memcpy(p + 8, hs, 32); pos += 40; break;
            }
            case 2: {
                uint32_t a = 1u | (0u << 3) | (4u << 7);
                op_hdr h = {OPC_UBO | (a << 8), 40};
                uint64_t u[4] = {(0x100000ull >> 8) | (256ull << 40), (0x101000ull >> 8) | (256ull << 40),
                                 (0x102000ull >> 8) | (512ull << 40), (0x103000ull >> 8) | (1024ull << 40)};
                memcpy(p, &h, 8); memcpy(p + 8, u, 32); pos += 40; break;
            }
            case 3: {
                uint32_t a = 1u | (0x12345u << 3);
                op_hdr h = {OPC_STATE | (a << 8), 8};
                memcpy(p, &h, 8); pos += 8; break;
            }
            default: {
                uint32_t a = 5u;
                op_hdr h = {OPC_STATE8 | (a << 8), 16};
                uint64_t v = 0x1122334455667788ull;
                memcpy(p, &h, 8); memcpy(p + 8, &v, 8); pos += 16; break;
            }
            }
        }
        _Alignas(16) uint8_t outbuf[REC_EXPAND_MAX];
        const int iters = 50000;
        volatile size_t bsink = 0;
        for (int it = 0; it < 200; it++) for (int i = 0; i < NREC; i++) bsink += rec_expand_w46(stream + offs[i], outbuf);

        uint64_t t0 = mach_absolute_time();
        for (int it = 0; it < iters; it++) {
            size_t acc = 0;
            for (int i = 0; i < NREC; i++) acc += rec_expand_w45(stream + offs[i], outbuf);
            bsink += acc;
        }
        double b_ns = ticks_to_ns_f(mach_absolute_time() - t0) / (double)(iters * NREC);

        t0 = mach_absolute_time();
        for (int it = 0; it < iters; it++) {
            size_t acc = 0;
            for (int i = 0; i < NREC; i++) acc += rec_expand_w46(stream + offs[i], outbuf);
            bsink += acc;
        }
        double a_ns = ticks_to_ns_f(mach_absolute_time() - t0) / (double)(iters * NREC);
        printf("BENCH_REC_EXPAND_STREAM before_ns=%.2f after_ns=%.2f speedup=%.2fx\n", b_ns, a_ns, b_ns / a_ns);
    }

    // 5. nq_job_alloc/recycle vs calloc/free
    {
        t_nq_job_pool_drain();
        // Prime 1 slot
        t_nq_job_recycle(t_nq_job_alloc());
        const int iters = 1000000;
        volatile uintptr_t psink = 0;
        uint64_t t0 = mach_absolute_time();
        for (int i = 0; i < iters; i++) {
            t_nq_job *j = calloc(1, sizeof *j);
            psink += (uintptr_t)j;
            free(j);
        }
        double b_ns = ticks_to_ns_f(mach_absolute_time() - t0) / (double)iters;

        t0 = mach_absolute_time();
        for (int i = 0; i < iters; i++) {
            t_nq_job *j = t_nq_job_alloc();
            psink += (uintptr_t)j;
            t_nq_job_recycle(j);
        }
        double a_ns = ticks_to_ns_f(mach_absolute_time() - t0) / (double)iters;
        t_nq_job_pool_drain();
        printf("BENCH_NQ_JOB_FREELIST before_ns=%.2f after_ns=%.2f speedup=%.2fx\n", b_ns, a_ns, b_ns / a_ns);
    }
    (void)sink;
}
#endif

int main(void) {
    @autoreleasepool {
        test_dirty_needed_parity();
        test_dirty_needed_stress();
        test_protect_range_functional();
        test_protect_range_stress();
        test_rec_expand_parity();
        test_nq_job_freelist();
#if !DM_DIRTY_TSAN
        run_benchmarks();
#endif
    }
    int checks = atomic_load(&g_checks), fails = atomic_load(&g_fails);
    printf("t_w46_dirty_queue_diet: %d/%d checks passed (%d failed)%s\n",
           checks - fails, checks, fails, DM_DIRTY_TSAN ? " [TSAN]" : "");
    return fails ? 1 : 0;
}
