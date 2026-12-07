#include "../nvn/nvn_dirty.h"
#include "../../host/dm.h"
#include <sys/mman.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <stdatomic.h>

module_t *g_mod;
int g_nmod;
module_t *module_of(const void *p) { (void)p; return NULL; }
void crash_install(void);

static int g_fail;
#define EXPECT(name, want, got) do { \
    long long want_ = (long long)(want), got_ = (long long)(got); \
    printf("%-52s expected %-4lld → got %-4lld %s\n", name, want_, got_, want_ == got_ ? "✓" : "✗"); \
    if (want_ != got_) g_fail++; \
} while (0)

static void *page_map(void) {
    void *p = mmap(NULL, 4096, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    if (p == MAP_FAILED) { perror("mmap"); exit(2); }
    return p;
}

enum { GUEST_PAGE_SIZE = 0x1000, CACHE_PROBE_SIZE = 16 };
enum overlap_layout {
    EARLIER_RANGE_ENDS_SOONER,
    EARLIER_RANGE_STARTS_LATER,
};

// Adjacent pools can share a host page after rounding, but only a protected
// descriptor receives a generation on the write fault. Warming the other
// descriptor must not change which range a subsequent lookup selects.
static void *test_shared_page_cache(void *arg) {
    enum overlap_layout layout = (enum overlap_layout)(intptr_t)arg;
    size_t page_size = (size_t)getpagesize();
    size_t mapping_size = 4 * page_size;
    uint8_t *mapping = mmap(NULL, mapping_size, PROT_READ | PROT_WRITE,
                           MAP_PRIVATE | MAP_ANON, -1, 0);
    if (mapping == MAP_FAILED) {
        perror("mmap");
        exit(2);
    }

    uint8_t *first_pool;
    uint8_t *second_pool;
    const void *second_pool_only_span;
    size_t first_pool_size;
    size_t second_pool_size;
    const char *description;
    if (layout == EARLIER_RANGE_STARTS_LATER) {
        first_pool = mapping + 2 * page_size - GUEST_PAGE_SIZE;
        first_pool_size = GUEST_PAGE_SIZE;
        second_pool = mapping;
        second_pool_size = 2 * page_size - GUEST_PAGE_SIZE;
        second_pool_only_span = mapping;
        description = "earlier range starts later";
    } else {
        first_pool = mapping;
        first_pool_size = page_size - GUEST_PAGE_SIZE;
        second_pool = mapping + page_size - GUEST_PAGE_SIZE;
        second_pool_size = 2 * page_size;
        second_pool_only_span = mapping + page_size;
        description = "earlier range ends sooner";
    }

    nvn_dirty_add_range(first_pool, first_pool_size);
    // Establish the first descriptor before its overlapping neighbour exists,
    // so the fixture also works against a process-global last-range cache.
    const void *first_range = nvn_dirty_span(first_pool, CACHE_PROBE_SIZE);
    nvn_dirty_add_range(second_pool, second_pool_size);
    uint64_t stamp = nvn_dirty_now();
    nvn_dirty_protect(first_pool, CACHE_PROBE_SIZE);
    const void *other_range = nvn_dirty_span(second_pool_only_span, page_size);
    first_pool[0] = 7;

    printf("lookup cache, shared page (%s):\n", description);
    EXPECT("warmed a different containing descriptor", 1, first_range != other_range);
    EXPECT("cached lookup still detects the write", 1,
           nvn_dirty_since(first_pool, CACHE_PROBE_SIZE, stamp));
    EXPECT("cached lookup preserves the first containing range", 1,
           nvn_dirty_span(first_pool, CACHE_PROBE_SIZE) == first_range);

    nvn_dirty_remove_range(first_pool);
    nvn_dirty_remove_range(second_pool);
    munmap(mapping, mapping_size);
    return NULL;
}

enum cache_reuse_phase {
    CACHE_NOT_WARMED,
    CACHE_WARMED,
    REGISTRY_UPDATED,
};

typedef struct {
    const void *probe_address;
    const void *expected_range;
    _Atomic int phase;
    int matched;
} cache_reuse_test_t;

static void *cache_reuse_reader(void *arg) {
    cache_reuse_test_t *test = arg;
    // Warm this thread's cache while only the later slot contains the span.
    nvn_dirty_span(test->probe_address, CACHE_PROBE_SIZE);
    atomic_store(&test->phase, CACHE_WARMED);
    while (atomic_load(&test->phase) != REGISTRY_UPDATED) {
        usleep(100);
    }
    test->matched = nvn_dirty_span(test->probe_address, CACHE_PROBE_SIZE) == test->expected_range;
    return NULL;
}

static void test_cache_slot_reuse(void) {
    size_t page_size = (size_t)getpagesize();
    size_t mapping_size = 4 * page_size;
    uint8_t *mapping = mmap(NULL, mapping_size, PROT_READ | PROT_WRITE,
                           MAP_PRIVATE | MAP_ANON, -1, 0);
    if (mapping == MAP_FAILED) {
        perror("mmap");
        exit(2);
    }

    uint8_t *later_pool = mapping + 2 * page_size;
    nvn_dirty_add_range(mapping, page_size);
    nvn_dirty_add_range(later_pool, 2 * page_size);
    const void *first_slot = nvn_dirty_span(mapping, CACHE_PROBE_SIZE);
    const void *later_slot = nvn_dirty_span(later_pool, 2 * page_size);
    nvn_dirty_remove_range(mapping);

    uint8_t *replacement_pool = later_pool + GUEST_PAGE_SIZE;
    cache_reuse_test_t test = {
        .probe_address = replacement_pool,
        .expected_range = first_slot,
        .phase = CACHE_NOT_WARMED,
    };
    pthread_t reader;
    if (pthread_create(&reader, NULL, cache_reuse_reader, &test)) {
        exit(2);
    }
    while (atomic_load(&test.phase) != CACHE_WARMED) {
        usleep(100);
    }

    // Reuse the earlier slot with a pool overlapping the reader's cached range.
    nvn_dirty_add_range(replacement_pool, page_size - GUEST_PAGE_SIZE);
    atomic_store(&test.phase, REGISTRY_UPDATED);
    pthread_join(reader, NULL);
    EXPECT("slot reuse invalidates another thread's cached selection", 1, test.matched);
    EXPECT("reused earlier slot is the canonical match", 1,
           nvn_dirty_span(replacement_pool, CACHE_PROBE_SIZE) == first_slot);

    nvn_dirty_remove_range(replacement_pool);
    EXPECT("retiring a cached match falls back to the remaining range", 1,
           nvn_dirty_span(replacement_pool, CACHE_PROBE_SIZE) == later_slot);
    nvn_dirty_remove_range(later_pool);
    munmap(mapping, mapping_size);
}

// Sparse page-table walks coalesce consecutive physical pages even across
// adjacent memory pools; tracking, protection, sparse-write accounting, and
// dirty checks must cover every range in the run and still treat real gaps as
// untracked.
static void test_adjacent_multi_range_span(void) {
    size_t pg = (size_t)getpagesize();
    size_t map_sz = 6 * pg;
    uint8_t *blk = mmap(NULL, map_sz, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    if (blk == MAP_FAILED) { perror("mmap"); exit(2); }
    uint8_t *p1 = blk, *p2 = blk + 2 * pg, *p3 = blk + 5 * pg;
    nvn_dirty_add_range(p1, 2 * pg);
    nvn_dirty_add_range(p2, 2 * pg);
    nvn_dirty_add_range(p3, pg);

    EXPECT("contiguous multi-pool span is tracked", 1, nvn_dirty_tracked(blk, 4 * pg));
    EXPECT("span with an untracked gap is not tracked", 0, nvn_dirty_tracked(blk, 6 * pg));

    nvn_dirty_protect(blk, 4 * pg);
    uint64_t stamp = nvn_dirty_now();
    const void *span = NULL;
    EXPECT("clean contiguous multi-pool span reports clean", 0, nvn_dirty_since_cached(&span, blk, 4 * pg, stamp));
    EXPECT("span with an untracked gap stays conservatively dirty", 1, nvn_dirty_since_cached(&span, blk, 6 * pg, stamp));

    p2[8] = 0x42;
    EXPECT("CPU write in second pool of coalesced span faults and marks dirty", 1, nvn_dirty_since_cached(&span, blk, 4 * pg, stamp));

    nvn_dirty_protect(blk, 4 * pg);
    stamp = nvn_dirty_now();
    EXPECT("re-protected multi-pool span is clean again", 0, nvn_dirty_since_cached(&span, blk, 4 * pg, stamp));
    p1[8] = 0x24;
    EXPECT("CPU write in first pool of coalesced span faults and marks dirty", 1, nvn_dirty_since_cached(&span, blk, 4 * pg, stamp));

    uint64_t sw0 = nvn_dirty_sparse_writes();
    nvn_dirty_protect_sparse(blk, 4 * pg);
    stamp = nvn_dirty_now();
    p2[pg + 4] = 0x77;
    EXPECT("protect_sparse tracks writes in second pool of coalesced span", 1, nvn_dirty_sparse_writes() > sw0 && nvn_dirty_since(blk, 4 * pg, stamp));

    // Also cover a gap in protect_span: p3 after the gap still gets protected.
    nvn_dirty_protect(blk, 6 * pg);
    stamp = nvn_dirty_now();
    p3[4] = 0x99;
    EXPECT("protect across an untracked gap still protects trailing pool", 1, nvn_dirty_since(p3, pg, stamp));

    nvn_dirty_remove_range(p2);
    EXPECT("destroying second pool leaves multi-pool span untracked", 0, nvn_dirty_tracked(blk, 4 * pg));
    EXPECT("destroying second pool makes multi-pool span conservatively dirty", 1, nvn_dirty_since(blk, 4 * pg, nvn_dirty_now()));
    nvn_dirty_remove_range(p1);
    nvn_dirty_remove_range(p3);

    // Adjacent 4 KB-aligned pools sharing a host page in the middle of a multi-pool span.
    uint8_t *s1 = blk, *s2 = blk + pg + GUEST_PAGE_SIZE;
    nvn_dirty_add_range(s1, pg + GUEST_PAGE_SIZE);
    nvn_dirty_add_range(s2, 2 * pg - GUEST_PAGE_SIZE);
    EXPECT("page-sharing multi-pool span is tracked", 1, nvn_dirty_tracked(blk, 3 * pg));
    nvn_dirty_protect(blk, 3 * pg);
    stamp = nvn_dirty_now();
    EXPECT("page-sharing multi-pool span starts clean", 0, nvn_dirty_since(blk, 3 * pg, stamp));
    s2[0] = 0x55;
    EXPECT("write at shared host-page boundary marks multi-pool span dirty", 1, nvn_dirty_since(blk, 3 * pg, stamp));
    nvn_dirty_remove_range(s1);
    nvn_dirty_remove_range(s2);
    munmap(blk, map_sz);
}

static void test_hold_unhold(void) {
    size_t pg = (size_t)getpagesize();
    size_t map_sz = 8 * pg;
    uint8_t *blk = mmap(NULL, map_sz, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    if (blk == MAP_FAILED) { perror("mmap"); exit(2); }
    nvn_dirty_add_range(blk, map_sz);

    // 1. Basic hold + unhold: zero WP faults when writing released pages, and no spurious dirty stamp.
    uint64_t f0, p0, f1, p1, uc0, up0, uc1, up1;
    nvn_dirty_stats(&f0, &p0); nvn_dirty_unhold_stats(&uc0, &up0);
    nvn_dirty_hold h1 = {0};
    uint64_t st0 = nvn_dirty_now();
    EXPECT("hold_protect succeeds on single range", 1, nvn_dirty_hold_protect(blk, 4 * pg, NVN_WP_PKG_UP, &h1));
    nvn_dirty_unhold(&h1);
    EXPECT("unhold does not stamp pages dirty", 0, nvn_dirty_since(blk, 4 * pg, st0));
    for (size_t i = 0; i < 4; i++) blk[i * pg] = (uint8_t)(i + 1);
    nvn_dirty_stats(&f1, &p1); nvn_dirty_unhold_stats(&uc1, &up1);
    EXPECT("unheld pages take zero WP faults on write", 0, (long long)(f1 - f0));
    EXPECT("unhold stats count 1 call", 1, (long long)(uc1 - uc0));
    EXPECT("unhold stats count 4 pages", 4, (long long)(up1 - up0));

    // 2. Re-arm after unhold is a safe no-op (refcount is 0).
    nvn_dirty_reprotect_held(&h1, NVN_WP_PKG_UP);
    nvn_dirty_stats(&f0, &p0);
    blk[0] = 0x11;
    nvn_dirty_stats(&f1, &p1);
    EXPECT("reprotect_held after unhold does not re-protect dead pages", 0, (long long)(f1 - f0));

    // 3. Overlapping holders in the same range: releasing A leaves shared page protected for B.
    nvn_dirty_hold hA = {0}, hB = {0};
    EXPECT("hold A [0..4)", 1, nvn_dirty_hold_protect(blk, 4 * pg, NVN_WP_PKG_UP, &hA));
    EXPECT("hold B [3..7)", 1, nvn_dirty_hold_protect(blk + 3 * pg, 4 * pg, NVN_WP_PKG_UP, &hB));
    uint64_t stB = nvn_dirty_now();
    nvn_dirty_unhold(&hA);
    nvn_dirty_stats(&f0, &p0);
    blk[0 * pg] = 1; blk[1 * pg] = 2; blk[2 * pg] = 3;
    nvn_dirty_stats(&f1, &p1);
    EXPECT("non-shared pages of A take zero faults after A unholds", 0, (long long)(f1 - f0));
    blk[3 * pg] = 4;
    nvn_dirty_stats(&f0, &p0);
    EXPECT("shared page 3 still faults for live holder B", 1, (long long)(f0 - f1));
    EXPECT("shared page 3 marks dirty for holder B", 1, nvn_dirty_since(blk + 3 * pg, 4 * pg, stB));

    // 4. Fault while two holders active, re-arm, then one unholds: remaining holder stays protected.
    nvn_dirty_hold hC = {0};
    EXPECT("re-acquire hold C on page 3", 1, nvn_dirty_hold_protect(blk + 3 * pg, pg, NVN_WP_PKG_UP, &hC));
    blk[3 * pg] = 5;   // faults while both B and C hold page 3 (ref == 2)
    nvn_dirty_reprotect_held(&hB, NVN_WP_PKG_UP);   // re-arms without incrementing ref
    nvn_dirty_unhold(&hC);   // ref 2 -> 1
    nvn_dirty_stats(&f0, &p0);
    blk[3 * pg] = 6;
    nvn_dirty_stats(&f1, &p1);
    EXPECT("after fault + rearm + C unhold, page 3 still faults for B", 1, (long long)(f1 - f0));
    nvn_dirty_reprotect_held(&hB, NVN_WP_PKG_UP);
    nvn_dirty_unhold(&hB);   // ref 1 -> 0 across [3..7)
    nvn_dirty_stats(&f0, &p0);
    for (size_t i = 3; i < 7; i++) blk[i * pg] = (uint8_t)(0x20 + i);
    nvn_dirty_stats(&f1, &p1);
    EXPECT("after B unholds, all of [3..7) takes zero faults", 0, (long long)(f1 - f0));

    // 5. Sticky non-counted protector (NVN_WP_FT) prevents unhold from unprotecting its page.
    nvn_dirty_hold hS = {0};
    EXPECT("hold S [0..3)", 1, nvn_dirty_hold_protect(blk, 3 * pg, NVN_WP_PKG_UP, &hS));
    nvn_dirty_protect_tag(blk + 1 * pg, pg, NVN_WP_FT);
    nvn_dirty_unhold(&hS);
    nvn_dirty_stats(&f0, &p0);
    blk[0 * pg] = 7; blk[2 * pg] = 8;
    nvn_dirty_stats(&f1, &p1);
    EXPECT("non-sticky pages 0 and 2 take zero faults", 0, (long long)(f1 - f0));
    blk[1 * pg] = 9;
    nvn_dirty_stats(&f0, &p0);
    EXPECT("sticky NVN_WP_FT page 1 still faults after counted unhold", 1, (long long)(f0 - f1));

    // 6. Range removal + slot reuse at the exact same address: stale unhold is a no-op (born guard).
    nvn_dirty_hold hOld = {0}, hNew = {0};
    EXPECT("hold Old on pool 1", 1, nvn_dirty_hold_protect(blk, 2 * pg, NVN_WP_PKG_UP, &hOld));
    nvn_dirty_remove_range(blk);
    nvn_dirty_add_range(blk, map_sz);
    EXPECT("hold New on pool 2 at same address", 1, nvn_dirty_hold_protect(blk, 2 * pg, NVN_WP_PKG_UP, &hNew));
    nvn_dirty_unhold(&hOld);   // stale born: must not touch pool 2
    nvn_dirty_stats(&f0, &p0);
    blk[0] = 0x33;
    nvn_dirty_stats(&f1, &p1);
    EXPECT("stale unhold from removed pool does not unprotect new pool at same address", 1, (long long)(f1 - f0));
    nvn_dirty_unhold(&hNew);
    nvn_dirty_remove_range(blk);

    // 7. Adjacent 4 KB-aligned pools sharing a 16 KB host page: unholding pool 1 leaves shared page protected for pool 2.
    uint8_t *pA = blk, *pB = blk + pg + GUEST_PAGE_SIZE;
    nvn_dirty_add_range(pA, pg + GUEST_PAGE_SIZE);
    nvn_dirty_add_range(pB, 2 * pg - GUEST_PAGE_SIZE);
    nvn_dirty_hold hPA = {0}, hPB = {0};
    EXPECT("hold adjacent pool A", 1, nvn_dirty_hold_protect(pA, pg + GUEST_PAGE_SIZE, NVN_WP_PKG_UP, &hPA));
    EXPECT("hold adjacent pool B", 1, nvn_dirty_hold_protect(pB, 2 * pg - GUEST_PAGE_SIZE, NVN_WP_PKG_UP, &hPB));
    nvn_dirty_unhold(&hPA);
    nvn_dirty_stats(&f0, &p0);
    pA[0] = 0x41;   // exclusive page 0 of pool A
    nvn_dirty_stats(&f1, &p1);
    EXPECT("exclusive page of pool A takes zero faults after A unholds", 0, (long long)(f1 - f0));
    pB[0] = 0x42;   // shared host page 1 (also held by pool B)
    nvn_dirty_stats(&f0, &p0);
    EXPECT("shared boundary page still faults for adjacent pool B", 1, (long long)(f0 - f1) >= 1);
    nvn_dirty_reprotect_held(&hPB, NVN_WP_PKG_UP);
    nvn_dirty_unhold(&hPB);
    nvn_dirty_stats(&f0, &p0);
    pB[0] = 0x43; pB[pg] = 0x44;
    nvn_dirty_stats(&f1, &p1);
    EXPECT("after adjacent pool B unholds too, shared boundary page takes zero faults", 0, (long long)(f1 - f0));
    nvn_dirty_remove_range(pA);
    nvn_dirty_remove_range(pB);
    munmap(blk, map_sz);
}

int main(void) {
    crash_install();

    for (int i = 0; i < 65; i++) {
        void *p = page_map();
        nvn_dirty_add_range(p, 4096);
        nvn_dirty_remove_range(p);
        munmap(p, 4096);
    }

    void *reused = page_map();
    nvn_dirty_add_range(reused, 4096);
    nvn_dirty_protect(reused, 4096);
    uint64_t stamp = nvn_dirty_now();
    ((volatile uint8_t *)reused)[0] = 1;
    EXPECT("after 65 pool destroys in total, a write to a new pool is dirty", 1, nvn_dirty_since(reused, 4096, stamp));
    nvn_dirty_remove_range(reused);
    munmap(reused, 4096);

    // A pool destroyed and another registered over the same memory (the same slot): the new pool's data was written while the memory was in no pool, so no page fault and no
    // generation saw it, and the generations start again at 0. A stamp from the old pool's time must count as written (born): a kept index range of the vertex conversion
    // (nvn_mtl.m ix_range) is keyed by address and outlives its pool
    void *again = page_map();
    nvn_dirty_add_range(again, 4096);
    nvn_dirty_protect(again, 4096);
    stamp = nvn_dirty_now();
    const void *kept = nvn_dirty_span(again, 4096);
    EXPECT("a protected pool not written: clean", 0, nvn_dirty_since_span(kept, again, 4096, stamp));
    nvn_dirty_remove_range(again);
    ((volatile uint8_t *)again)[0] = 3;   // the next pool's data, written with no pool registered: no fault
    nvn_dirty_add_range(again, 4096);
    EXPECT("same memory, a new pool: an older stamp is dirty", 1, nvn_dirty_since(again, 4096, stamp));
    EXPECT("the same, through the handle kept from the old pool", 1, nvn_dirty_since_span(kept, again, 4096, stamp));
    EXPECT("the same, counted by nvn_dirty_since_except", 1, (long long)nvn_dirty_since_except(kept, again, 4096, stamp, NULL, 0, NULL));
    uint64_t stamp2 = nvn_dirty_now();
    EXPECT("a stamp taken after the new pool's registration: clean", 0, nvn_dirty_since(again, 4096, stamp2));
    nvn_dirty_remove_range(again);
    munmap(again, 4096);

    void *live[300];
    for (int i = 0; i < 300; i++) {
        live[i] = page_map();
        nvn_dirty_add_range(live[i], 4096);
    }
    void *overflow = live[299];
    nvn_dirty_protect(overflow, 4096);
    stamp = nvn_dirty_now();
    ((volatile uint8_t *)overflow)[0] = 2;
    EXPECT("pools beyond the live limit are conservatively dirty", 1, nvn_dirty_since(overflow, 4096, stamp));
    for (int i = 0; i < 300; i++) {
        nvn_dirty_remove_range(live[i]);
        munmap(live[i], 4096);
    }

    // More pools alive at once than the table's fixed 4,096 slots used to hold (Breath of the Wild reaches 4,006 in its first shrine): the table grows, and the last pool is still tracked
    enum { NMANY = 5000 };
    void **many = malloc(NMANY * sizeof *many);
    for (int i = 0; i < NMANY; i++) { many[i] = page_map(); nvn_dirty_add_range(many[i], 4096); }
    void *last = many[NMANY - 1];
    EXPECT("5000 live pools: the last one is tracked", 1, nvn_dirty_tracked(last, 4096));
    nvn_dirty_protect(last, 4096);
    stamp = nvn_dirty_now();
    EXPECT("pool 5000 not written after protect: clean", 0, nvn_dirty_since(last, 4096, stamp));
    ((volatile uint8_t *)last)[0] = 5;
    EXPECT("pool 5000 written by the game: dirty", 1, nvn_dirty_since(last, 4096, stamp));
    for (int i = 0; i < NMANY; i++) { nvn_dirty_remove_range(many[i]); munmap(many[i], 4096); }
    free(many);

    // Adjacent pools sharing a host page (pools are 4 KB aligned, host pages 16 KB): the first page of SMBW's ASTC texture pool is shared with a small preceding pool, and was judged untracked and re-uploaded on every use
    size_t pg = (size_t)getpagesize();
    uint8_t *blk = mmap(NULL, 4 * pg, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    if (blk == MAP_FAILED) { perror("mmap"); exit(2); }
    uint8_t *pa = blk, *pb = blk + pg - 0x1000;           // pool A covers the start of page 0, pool B starts in the last 4 KB of page 0
    size_t na = pg - 0x1000, nb = 2 * pg, tex = pg + 0x800;   // the texture in B spans the shared page and the next one
    nvn_dirty_add_range(pa, na);
    nvn_dirty_add_range(pb, nb);
    EXPECT("texture in the later of two page-sharing pools is tracked", 1, nvn_dirty_tracked(pb, tex));
    nvn_dirty_protect(pb, tex);
    stamp = nvn_dirty_now();
    EXPECT("page-sharing texture not written after protect: clean", 0, nvn_dirty_since(pb, tex, stamp));
    pb[0x10] = 3;
    EXPECT("game writes B's part of the shared page: B's texture dirty", 1, nvn_dirty_since(pb, tex, stamp));
    nvn_dirty_protect(pb, tex);
    stamp = nvn_dirty_now();
    pa[0x10] = 4;   // same physical page, A's part: the page is read-only, the fault must be claimed through B's range or it is treated as a crash
    EXPECT("game writes A's part of the shared page: B's texture conservatively dirty", 1, nvn_dirty_since(pb, tex, stamp));
    nvn_dirty_protect(pb, tex);
    stamp = nvn_dirty_now();
    dm_guest_write_prepare(pa, 0x20); pa[0x20] = 5;   // the host writes A on behalf of the GPU: the shared page must also release B's protection
    EXPECT("host unprotects the shared page before writing: B's texture dirty", 1, nvn_dirty_since(pb, tex, stamp));
    nvn_dirty_remove_range(pb);
    EXPECT("A still tracked after destroying B (ranges keyed by pool start)", 1, nvn_dirty_tracked(pa, na));
    EXPECT("B no longer tracked after destroying B", 0, nvn_dirty_tracked(pb, tex));
    nvn_dirty_remove_range(pa);
    munmap(blk, 4 * pg);

    // Written pages but those holding a byte of the host's own write (nvn_dirty_since_except: a GPU copy's bytes the host wrote into a texture's storage, nvn_mtl.m pkg_copy_absorb)
    uint8_t *st8 = mmap(NULL, 8 * pg, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    if (st8 == MAP_FAILED) { perror("mmap"); exit(2); }
    nvn_dirty_add_range(st8, 8 * pg);
    const void *span = nvn_dirty_span(st8, 8 * pg);
    nvn_dirty_protect(st8, 8 * pg);
    stamp = nvn_dirty_now();
    uintptr_t ex[2][2] = {{(uintptr_t)st8 + pg + 0x100, (uintptr_t)st8 + 3 * pg - 0x100}, {(uintptr_t)st8 + 6 * pg + 0x800, (uintptr_t)st8 + 6 * pg + 0x900}}, first = 0;
    EXPECT("nothing written: no page but the host's", 0, (long long)nvn_dirty_since_except(span, st8, 8 * pg, stamp, (const uintptr_t (*)[2])ex, 2, &first));
    dm_guest_write_prepare(st8 + pg + 0x100, 2 * pg - 0x200); memset(st8 + pg + 0x100, 6, 2 * pg - 0x200);
    dm_guest_write_prepare(st8 + 6 * pg + 0x800, 0x100); memset(st8 + 6 * pg + 0x800, 7, 0x100);
    EXPECT("only the host's own writes: none counted", 0, (long long)nvn_dirty_since_except(span, st8, 8 * pg, stamp, (const uintptr_t (*)[2])ex, 2, &first));
    EXPECT("the same writes without the exception: 3 pages", 3, (long long)nvn_dirty_since_except(span, st8, 8 * pg, stamp, NULL, 0, &first));
    EXPECT("... the first of them is page 1", 1, (long long)((first - (uintptr_t)st8) / pg));
    st8[4 * pg + 8] = 8;   // a game write beside them
    first = 0;
    EXPECT("a game write on another page is counted", 1, (long long)nvn_dirty_since_except(span, st8, 8 * pg, stamp, (const uintptr_t (*)[2])ex, 2, &first));
    EXPECT("... and found there", 4, (long long)((first - (uintptr_t)st8) / pg));
    EXPECT("a span the write is not in: none", 0, (long long)nvn_dirty_since_except(span, st8 + 5 * pg, 3 * pg, stamp, (const uintptr_t (*)[2])ex, 2, NULL));
    EXPECT("an untracked span: SIZE_MAX", 1, nvn_dirty_since_except(NULL, &stamp, sizeof stamp, 0, NULL, 0, NULL) == SIZE_MAX);
    nvn_dirty_remove_range(st8);
    munmap(st8, 8 * pg);
    for (int layout = EARLIER_RANGE_ENDS_SOONER; layout <= EARLIER_RANGE_STARTS_LATER; layout++) {
        // Each case starts on a new thread with an empty lookup cache.
        pthread_t reader;
        if (pthread_create(&reader, NULL, test_shared_page_cache, (void *)(intptr_t)layout)) {
            exit(2);
        }
        pthread_join(reader, NULL);
    }
    test_cache_slot_reuse();
    test_adjacent_multi_range_span();
    test_hold_unhold();
    {
        uint8_t *tp = mmap(NULL, 5 * pg, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
        if (tp == MAP_FAILED) { perror("mmap"); exit(2); }
        nvn_dirty_add_range(tp, 5 * pg);
        uint64_t f0[NVN_WP_N], p0[NVN_WP_N], f1[NVN_WP_N], p1[NVN_WP_N];
        nvn_dirty_fault_by(f0, p0);
        nvn_dirty_protect_tag(tp + 0 * pg, pg, NVN_WP_PKG_UP);
        nvn_dirty_protect_tag(tp + 1 * pg, pg, NVN_WP_GWS);
        nvn_dirty_protect_tag(tp + 2 * pg, pg, NVN_WP_FT);
        nvn_dirty_protect_sparse(tp + 3 * pg, pg);
        nvn_dirty_protect_tag(tp + 4 * pg, pg, NVN_WP_PKG_EDGE);
        tp[0 * pg] = 1;
        tp[1 * pg] = 2;
        tp[2 * pg] = 3;
        tp[3 * pg] = 4;
        dm_guest_write_prepare(tp + 4 * pg, pg); tp[4 * pg] = 5;   // host pre-write: must not count as a fault
        nvn_dirty_fault_by(f1, p1);
        EXPECT("tagged fault: pkg upload", 1, (long long)(f1[NVN_WP_PKG_UP] - f0[NVN_WP_PKG_UP]));
        EXPECT("tagged fault: gws", 1, (long long)(f1[NVN_WP_GWS] - f0[NVN_WP_GWS]));
        EXPECT("tagged fault: ft", 1, (long long)(f1[NVN_WP_FT] - f0[NVN_WP_FT]));
        EXPECT("tagged fault: sparse", 1, (long long)(f1[NVN_WP_SPARSE] - f0[NVN_WP_SPARSE]));
        EXPECT("host pre-write not counted as tagged fault", 0, (long long)(f1[NVN_WP_PKG_EDGE] - f0[NVN_WP_PKG_EDGE]));
        EXPECT("tagged protected pages: pkg upload", 1, (long long)(p1[NVN_WP_PKG_UP] - p0[NVN_WP_PKG_UP]));
        EXPECT("tagged protected pages: gws", 1, (long long)(p1[NVN_WP_GWS] - p0[NVN_WP_GWS]));
        EXPECT("tagged protected pages: edge", 1, (long long)(p1[NVN_WP_PKG_EDGE] - p0[NVN_WP_PKG_EDGE]));
        nvn_dirty_remove_range(tp);
        munmap(tp, 5 * pg);
    }
    return g_fail != 0;
}
