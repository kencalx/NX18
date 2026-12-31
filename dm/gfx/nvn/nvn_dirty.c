// Write-protect dirty-page tracking for guest memory: pool pages of packaged textures (CPU writes, GPU reads) are set read-only after upload, and as soon as the game writes it faults -> mark dirty, unprotect;
// before use, check the write generation of the covered pages and re-upload if newer than at upload time. NVN semantics: a texture descriptor points to pool memory, and the GPU reads the current content every time
// (measured: the game writes streamed assets into texture storage that is still being sampled, without re-registering).
// Signal handler constraint: the page-fault path uses only atomic operations and mprotect, no allocation, no locks.
#include "nvn_dirty.h"
#include "../../host/dm.h"
#include "../../host/dm_line.h"   // DM_LINE: the hot shared words, each alone on its 128-byte line
#include <stdatomic.h>
#include <pthread.h>
#include <sys/mman.h>
#include <unistd.h>
#include <mach/mach_time.h>
#include <mach/mach.h>   // vm_region_64: a fault no range claims (page_writable)
#include <sched.h>
#if defined(__aarch64__)
#include <sys/sysctl.h>
#endif
#if defined(__SANITIZE_THREAD__)
#define DM_DIRTY_TSAN 1
#elif defined(__has_feature)
#if __has_feature(thread_sanitizer)
#define DM_DIRTY_TSAN 1
#else
#define DM_DIRTY_TSAN 0
#endif
#else
#define DM_DIRTY_TSAN 0
#endif
#if defined(__aarch64__) && !DM_DIRTY_TSAN
#include <arm_neon.h>
#endif

// Order of page state and mprotect: the side changing protection first sets the state to BUSY and sets the final state only after mprotect has landed; other threads wait when they see BUSY.
//   set read-only: NONE -> BUSY -> mprotect(read-only) -> PROT; unprotect: PROT -> BUSY -> mprotect(writable) -> NONE.
// Invariant: a page whose state is NONE is always writable, one whose state is PROT is always read-only. Setting read-only used to be "record PROT, then mprotect"; in between, another thread's unprotect-before-write
// (the movie decoder thread writing a frame into texture storage, a disk read into a guest buffer) could set the state back to NONE, then the mprotect landed => the page read-only with state NONE: a game thread writing it got only
// "re-execute" from the fault handler and spun forever; a host system call reading into it saw NONE in prep_write, skipped, and failed with EFAULT (reproduced by t_dirty_race).
// BUSY lasts at most one mprotect (plus a few atomic writes when setting read-only). The wait is capped at BUSY_WAIT_MS and reports red beyond it: in the fault handler it then returns "not our page" so the crash handler reports truthfully
// OPEN (nvn_dirty_open): protected, made writable for a moment without counting as written; a host write takes it as it takes a protected page.
enum { PG_NONE = 0, PG_PROT = 1, PG_BUSY = 2, PG_OPEN = 3 };
enum { BUSY_WAIT_MS = 2000 };
// Tracked ranges = the memory pools (registered by MemoryPoolInitialize). After a pool is destroyed its live=0 slot is reused; the signal handler scans without locks.
// The table grows in blocks of 1,024 slots, up to 262,144; a block is never moved or freed, so the signal handler reads it without locks. A pool past the end goes untracked: its textures count
// as dirty and are re-uploaded at every use. The table was a fixed 256 slots (Zelda has about 300 pools at the title), then a fixed 4,096, and Breath of the Wild reaches 4,006 pools in its first
// shrine. The scans only cover slots in use, so the capacity itself costs nothing
enum { BLK_SHIFT = 10, BLK = 1 << BLK_SHIFT, NBLK = 256, MAX_RANGE = BLK * NBLK };
// Ranges are rounded to host pages (16 KB) but guest memory pools are only 4 KB aligned: adjacent pools share their first / last pages, so one address can fall in several registered ranges.
// So: "is this texture tracked" looks for a range that holds its whole span; a fault / host pre-write unprotects and stamps every range covering that page; pool destruction identifies its range by the pool's exact start mem.
// (Previously the first range containing the address was always taken: two SMBW ASTC 6x5 textures whose pool's first page is shared with a small preceding pool were judged untracked and re-uploaded on every use, about 6 MB per frame)
// born: the clock when the range was registered. A page's generation starts at 0 then, so a stamp taken before that (content checked in a pool this memory held before, or while
// it was in no pool) could not see a write made in between: the old pool's pages were made writable when it was destroyed, and the game wrote the next pool's data into them
// without a fault. A stamp older than born therefore counts as written (nvn_dirty_since_cached, nvn_dirty_since_except).
// pins: the lock-free readers (the fault hook, the host pre-write hook, the dirty checks, describe) pin a slot before they read its fields past base and end, and add_range rewrites a
// retired slot for the next pool only once none holds it (pin). base and end are read before the pin, to pass over slots that cannot hold the address, so they are atomic
// Two 64-byte L1D halves inside one 128-byte LL line: read-mostly bounds and lookup pointers in [0..63], hot cross-thread atomics (pins/last/wseq) in [64..127]
typedef struct {
    _Alignas(128) _Atomic uintptr_t base;
    _Atomic uintptr_t end;
    uintptr_t mem;
    _Atomic uint8_t *state;
    _Atomic uint64_t *gen;
    size_t cap;
    _Atomic uint64_t born;
    _Atomic int live;
    _Alignas(64) _Atomic int pins;
    _Atomic uint64_t last, wseq;
    _Atomic uint64_t *pgen;
    _Atomic uint8_t *tag;
    uint16_t *ref;
    _Atomic(_Atomic uint8_t *) sparse;
} range_t;   // tag: NVN_WP_* caller that protected each page; ref: per-page counted hold count under g_slot_mu (REF_STICKY = non-counted protector, never unheld); sparse: per page, protected for a placement sparse tile (nvn_dirty_protect_sparse)
_Static_assert(sizeof(range_t) == 128 && offsetof(range_t, pins) == 64, "range_t fills one 128-byte line with hot atomics in the second 64-byte L1D half");
enum { REF_STICKY = 0xFFFF, PROT_STICKY = 0, PROT_HOLD = 1, PROT_REARM = 2 };
// last: the largest write generation of any page of the range (raised next to every generation store, stamp_page): a range not written since a stamp answers nvn_dirty_since_last without
// reading its pages (ported from S2Arm de791716, Apache-2.0)
// wseq: moved after every generation store of the range (stamp_page), at its registration and at its removal, each time to a value of the clock no other store takes: a reader that
// found the range's span clean with wseq at w knows nothing was written there since while wseq still reads w (nvn_dirty_since_seq; nvn_mtl.m's texture IDs, DM_NVN_TEX_SEQ)
// pgen: per page, the clock when a write to it was last hidden: the page protected again after a write (nvn_dirty_protect), or stamped on a change while open (nvn_dirty_close). gen holds only
// the first write since the last protect, so after a re-protect the writes before it leave no trace; a reader that judges when a page was written (nvn_dirty_needed) treats such a page as
// written at any time unless its own upload, which read those writes, came after (pnow)
static inline uintptr_t rb(range_t *r) { return atomic_load_explicit(&r->base, memory_order_relaxed); }
static inline uintptr_t re(range_t *r) { return atomic_load_explicit(&r->end, memory_order_relaxed); }
DM_LINE_ARR(_Atomic(range_t *), g_blk, [NBLK]);
#define g_blk (g_blk_line_.g_blk)
static inline range_t *rg(int i) { return &atomic_load_explicit(&g_blk[i >> BLK_SHIFT], memory_order_acquire)[i & (BLK - 1)]; }
DM_LINE(_Atomic int, g_nr);
#define g_nr (g_nr_line_.g_nr)
static uintptr_t g_pg, g_shift;
DM_LINE(_Atomic uint64_t, g_now, 1);
#define g_now (g_now_line_.g_now)
DM_LINE(_Atomic uint64_t, g_faults);
#define g_faults (g_faults_line_.g_faults)
DM_LINE_ARR(_Atomic uint64_t, g_fault_by, [NVN_WP_N]);
#define g_fault_by (g_fault_by_line_.g_fault_by)
DM_LINE_ARR(_Atomic uint64_t, g_prot_by, [NVN_WP_N]);
#define g_prot_by (g_prot_by_line_.g_prot_by)
DM_LINE(_Atomic uint64_t, g_unhold_calls);
#define g_unhold_calls (g_unhold_calls_line_.g_unhold_calls)
DM_LINE(_Atomic uint64_t, g_unhold_pages);
#define g_unhold_pages (g_unhold_pages_line_.g_unhold_pages)
DM_LINE(_Atomic uint64_t, g_preps);
#define g_preps (g_preps_line_.g_preps)
DM_LINE(_Atomic uint64_t, g_adds_total);
#define g_adds_total (g_adds_total_line_.g_adds_total)
DM_LINE(_Atomic int, g_live);   // number of registered pools and peak (for the memory readout line)
#define g_live (g_live_line_.g_live)
DM_LINE(_Atomic int, g_live_peak);
#define g_live_peak (g_live_peak_line_.g_live_peak)
void nvn_dirty_stat(int *live, int *peak, int *cap) { if (live) *live = atomic_load(&g_live); if (peak) *peak = atomic_load(&g_live_peak); if (cap) *cap = MAX_RANGE; }
DM_LINE(_Atomic int, g_overflow_logged);
#define g_overflow_logged (g_overflow_logged_line_.g_overflow_logged)
DM_LINE(pthread_mutex_t, g_slot_mu, PTHREAD_MUTEX_INITIALIZER);   // Pool creation, retirement and protection serialize descriptor lifetime; the page-fault path does not touch this mutex
#define g_slot_mu (g_slot_mu_line_.g_slot_mu)
// Even epochs describe a stable registry. Registration and retirement make the
// epoch odd while changing descriptors, invalidating every thread's lookup cache.
// This only validates selections: lock-free users still pin the selected range.
DM_LINE(_Atomic uint64_t, g_range_epoch);
#define g_range_epoch (g_range_epoch_line_.g_range_epoch)
DM_LINE(_Atomic uint64_t, g_mp_calls);   // This module's mprotect: call count, pages covered, time spent (mach timebase, safe in the page-fault path too)
#define g_mp_calls (g_mp_calls_line_.g_mp_calls)
DM_LINE(_Atomic uint64_t, g_mp_pages);
#define g_mp_pages (g_mp_pages_line_.g_mp_pages)
DM_LINE(_Atomic uint64_t, g_mp_ticks);
#define g_mp_ticks (g_mp_ticks_line_.g_mp_ticks)
DM_LINE(_Atomic uint64_t, g_mp_begun);   // this module's protection changes begun and finished: on_fault tells from them whether its scan saw the protection as it is
#define g_mp_begun (g_mp_begun_line_.g_mp_begun)
DM_LINE(_Atomic uint64_t, g_mp_done);
#define g_mp_done (g_mp_done_line_.g_mp_done)
static void mp(uintptr_t a, size_t len, int prot) {
    atomic_fetch_add(&g_mp_begun, 1);
    uint64_t t = mach_absolute_time(); mprotect((void *)a, len, prot); atomic_fetch_add(&g_mp_done, 1);
    atomic_fetch_add_explicit(&g_mp_ticks, mach_absolute_time() - t, memory_order_relaxed);
    atomic_fetch_add_explicit(&g_mp_calls, 1, memory_order_relaxed);
    atomic_fetch_add_explicit(&g_mp_pages, len >> g_shift, memory_order_relaxed);
}

static mach_timebase_info_data_t g_tb;   // obtained when the host loads (dirty_init; the fault path only multiplies and divides)
#if defined(__aarch64__)
static int g_dirty_has_ecv;
static uint64_t g_dirty_cntfrq;
static inline uint64_t dirty_fault_now(void) {
    uint64_t v;
    if (__builtin_expect(g_dirty_has_ecv, 1)) {
        __asm__ volatile("mrs %0, S3_3_C14_C0_6" : "=r"(v) : : "memory");
    } else {
        __asm__ volatile("isb\n\tmrs %0, cntvct_el0" : "=r"(v) : : "memory");
    }
    return v;
}
#else
static inline uint64_t dirty_fault_now(void) { return mach_absolute_time(); }
#endif
static inline uint64_t ticks_to_ns(uint64_t ticks, uint32_t numer, uint32_t denom) {
    if (!denom) return 0;
    return (ticks / denom) * numer + ((ticks % denom) * numer) / denom;
}
DM_LINE(_Atomic int, g_busy_red);
#define g_busy_red (g_busy_red_line_.g_busy_red)
// Wait for this page to leave BUSY. Returns 1 = it has left; 0 = waited past the limit (reported red once). Usable in a signal handler: only atomic reads, mach_absolute_time and sched_yield
static int busy_wait(range_t *r, uintptr_t p) {
    uint64_t t0 = 0;
    for (unsigned n = 1; atomic_load(&r->state[p]) == PG_BUSY; n++) {
        if (n & 0x3ff) {
#if defined(__aarch64__)
            __builtin_arm_yield();
#endif
            continue;
        }
        uint64_t now = mach_absolute_time(); if (!t0) t0 = now;
        if (ticks_to_ns(now - t0, g_tb.numer, g_tb.denom) > (uint64_t)BUSY_WAIT_MS * 1000000ull) {
            if (!atomic_exchange(&g_busy_red, 1)) LOG("[RED] dirty-page tracking: page %p stuck 'busy' for over %d ms (the thread changing its protection has not finished), no longer waiting", (void *)(rb(r) + (p << g_shift)), BUSY_WAIT_MS);
            return 0; }
        sched_yield();
    }
    return 1;
}
static int live_at(int i) { return atomic_load_explicit(&rg(i)->live, memory_order_acquire); }
// Pin a slot found live, so that it is not registered again for another pool while this reader uses its fields and arrays. A reader that found it live, then had it retired and
// registered again over other memory (add_range picks the first free slot, so the one just retired), read the new pool's end with the old start: the page index went past the
// arrays (the fault hook wrote there), or a dirty check read the old born with the new zeroed generations and called a written page clean (PR #2225 follow-up; t_dirty_reuse).
// Both sides are seq_cst: the pin is counted before live is read, and nvn_dirty_remove_range clears live before add_range reads the count, so either add_range sees the pin and
// waits, or this reader sees live clear (or set again, with the new pool's fields complete). Returns 0, unpinned, when the slot is not live. Usable in the signal handler
static int pin(range_t *r) {
    if (!atomic_load_explicit(&r->live, memory_order_relaxed)) return 0;
    atomic_fetch_add(&r->pins, 1);
    if (atomic_load(&r->live)) return 1;
    atomic_fetch_sub_explicit(&r->pins, 1, memory_order_release); return 0;
}
static void unpin(range_t *r) { atomic_fetch_sub_explicit(&r->pins, 1, memory_order_release); }
// r pinned when it is live and holds all of [a, a+len); NULL otherwise
static range_t *pin_holding(range_t *r, uintptr_t a, size_t len) {
    uintptr_t end = a + len;
    if (!r || end < a || !pin(r)) return NULL;
    if (a >= rb(r) && end <= re(r)) return r;
    unpin(r); return NULL;
}
typedef struct {
    range_t *range;
    uintptr_t base;
    uintptr_t end;
    // Exclusive bounds that keep earlier registry entries from containing a hit.
    uintptr_t start_upper_bound;
    uintptr_t end_lower_bound;
    uint64_t epoch;
} cached_span_t;

// Keep a power-of-two capacity so the insertion counter can wrap naturally.
enum { SPAN_CACHE_SIZE = 8, SPAN_CACHE_MASK = SPAN_CACHE_SIZE - 1 };

enum { IDX_HITS = 32, IDX_TRIES = 8 };
static int idx_find(uintptr_t a, uintptr_t e, uint32_t *hit);   // the address index, below

// Find the first registered range containing [start, start + length).
// Cache descriptors, never page generations or dirty/clean results.
static range_t *find_span(uintptr_t start, size_t length) {
    static _Thread_local _Alignas(64) cached_span_t mru_span;
    static _Thread_local cached_span_t recent_spans[SPAN_CACHE_SIZE];
    static _Thread_local unsigned next_cache_slot;
    uintptr_t end = start + length;
    if (!length || end < start) return NULL;
    uint64_t epoch = atomic_load_explicit(&g_range_epoch, memory_order_acquire);

    if (__builtin_expect(!(epoch & 1), 1)) {
        // 1-entry MRU fast check (single 64-byte L1D cache line) before scanning all 8 slots.
        if (__builtin_expect(mru_span.epoch == epoch && mru_span.range &&
                             start >= mru_span.base && end <= mru_span.end &&
                             start < mru_span.start_upper_bound && end > mru_span.end_lower_bound, 1)) {
            if (__builtin_expect(atomic_load_explicit(&g_range_epoch, memory_order_acquire) == epoch, 1)) {
                return mru_span.range;
            }
        } else {
            // Search newest entries first; promote any hit into mru_span so repeated lookups take the 1-entry fast path.
            for (unsigned offset = 0; offset < SPAN_CACHE_SIZE; offset++) {
                unsigned slot = (next_cache_slot - 1 - offset) & SPAN_CACHE_MASK;
                const cached_span_t *entry = &recent_spans[slot];
                if (!entry->range || entry->epoch != epoch) {
                    continue;
                }
                if (start < entry->base || end > entry->end) {
                    continue;
                }
                // A containing range is not enough: every earlier slot must still
                // fail to contain this span, or we could read the wrong generation.
                if (start >= entry->start_upper_bound || end <= entry->end_lower_bound) {
                    continue;
                }
                if (atomic_load_explicit(&g_range_epoch, memory_order_acquire) == epoch) {
                    mru_span = *entry;
                    return entry->range;
                }
                break;
            }
        }
    }

    // The address index (DM_NVN_DIRTY_INDEX) instead of a scan of every slot: the ranges overlapping the span, of which the lowest slot that holds it whole is the one
    // the scan returns (ported from S2Arm 985c4fae, Apache-2.0, where this scan was 4.5% of a phone's replay thread; about 4,300 ranges in a Mario Kart World race). Only
    // against a registry that did not change during the read (epoch even and the same after it); otherwise, or when the index cannot answer, the scan below
    if (!(epoch & 1)) {
        uint32_t hit[IDX_HITS]; int k = idx_find(start, end, hit), n = atomic_load(&g_nr);
        if (k >= 0) {
            int best = -1;
            for (int j = 0; j < k; j++) {
                int slot = (int)hit[j]; if (slot >= n || (best >= 0 && slot >= best) || !live_at(slot)) continue;
                range_t *range = rg(slot); if (start >= rb(range) && end <= re(range)) best = slot;
            }
            if (atomic_load_explicit(&g_range_epoch, memory_order_acquire) == epoch) {
                if (best < 0) return NULL;
                range_t *range = rg(best);
                // Cached for spans that hold this one: a lower slot holding such a span would hold this one too, and the index found none
                if (length > 0) {
                    cached_span_t cached = { .range = range, .base = rb(range), .end = re(range),
                        .start_upper_bound = start + 1, .end_lower_bound = end - 1, .epoch = epoch };
                    mru_span = cached;
                    recent_spans[next_cache_slot & SPAN_CACHE_MASK] = cached;
                    next_cache_slot++;
                }
                return range;
            }
        }
    }

    uintptr_t start_upper_bound = UINTPTR_MAX;
    uintptr_t end_lower_bound = 0;
    int range_count = atomic_load(&g_nr);
    for (int slot = 0; slot < range_count; slot++) {
        range_t *range = rg(slot);
        if (!live_at(slot)) {
            continue;
        }
        uintptr_t base = rb(range);
        uintptr_t limit = re(range);
        if (start < base) {
            // Future hits must keep starting before this excluded range.
            if (base < start_upper_bound) {
                start_upper_bound = base;
            }
            continue;
        }
        if (end > limit) {
            // Future hits must keep ending beyond this excluded range.
            if (limit > end_lower_bound) {
                end_lower_bound = limit;
            }
            continue;
        }

        // Only cache a selection made against one unchanged, stable registry.
        if (length > 0 && !(epoch & 1) && atomic_load_explicit(&g_range_epoch, memory_order_acquire) == epoch) {
            cached_span_t cached = {
                .range = range,
                .base = base,
                .end = limit,
                .start_upper_bound = start_upper_bound,
                .end_lower_bound = end_lower_bound,
                .epoch = epoch,
            };
            mru_span = cached;
            recent_spans[next_cache_slot & SPAN_CACHE_MASK] = cached;
            next_cache_slot++;
        }
        return range;
    }
    return NULL;
}
// find_span for a reader outside g_slot_mu: the range pinned (the caller unpins it), trying the caller's kept range first. NULL = untracked, or retired at every try
static range_t *pin_span(range_t *kept, uintptr_t a, size_t len) {
    range_t *r = pin_holding(kept, a, len);
    for (int tries = 0; !r && tries < 4; tries++) { range_t *f = find_span(a, len); if (!f) return NULL; r = pin_holding(f, a, len); }
    return r;
}
static inline void last_max(range_t *r, uint64_t g) { uint64_t c = atomic_load(&r->last); while (c < g && !atomic_compare_exchange_weak(&r->last, &c, g)) {} }   // atomics only: the fault path calls it
static void stamp_page(range_t *r, uintptr_t p) {
    uint64_t g = atomic_fetch_add(&g_now, 1) + 1;
    atomic_store(&r->gen[p], g); last_max(r, g);   // last before the clock moves again below: a checker that read the clock before this sees it moved and looks again
    // Publish completion after the generation: a checker may have cached "clean" using the incremented clock before the generation store. Both fault and host-write paths
    // must invalidate that cached clock, as the page stays writable until the next upload protects it again. The range's own sequence moves with it (wseq: a value of the clock no other store takes)
    atomic_store(&r->wseq, atomic_fetch_add(&g_now, 1) + 1);
}
// Batch stamp for a contiguous run [p, q_excl) unprotected by one mprotect: allocates one seq_cst clock value for all
// pages in the run and executes a single last_max + wseq publish, eliminating O(pages) global g_now cache-line bounces.
static void stamp_run(range_t *r, uintptr_t p, uintptr_t q_excl) {
    if (p >= q_excl) return;
    if (q_excl == p + 1) { stamp_page(r, p); return; }
    uint64_t g = atomic_fetch_add(&g_now, 1) + 1;
    for (uintptr_t k = p; k < q_excl; k++) atomic_store_explicit(&r->gen[k], g, memory_order_relaxed);
    last_max(r, g);
    atomic_store(&r->wseq, atomic_fetch_add(&g_now, 1) + 1);
}
DM_LINE(_Atomic uint64_t, g_sparse_writes);   // writes to pages protected for a placement sparse tile (nvn_dirty_sparse_writes)
#define g_sparse_writes (g_sparse_writes_line_.g_sparse_writes)
DM_LINE(_Atomic uint64_t, g_u0_wp_gen);       // bumped when any NVN_WP_U0 page faults or is unprotected before a host write (nvn_dirty_u0_gen)
#define g_u0_wp_gen (g_u0_wp_gen_line_.g_u0_wp_gen)
static void sparse_note(range_t *r, uintptr_t p) { _Atomic uint8_t *sp = atomic_load(&r->sparse); if (sp && atomic_exchange(&sp[p], 0)) atomic_fetch_add(&g_sparse_writes, 1); }
static void unprotect_page(range_t *r, uintptr_t p, uint64_t *rw_seq, int is_fault) {   // The caller has already changed the state from PROT to BUSY
    uint8_t src = atomic_load_explicit(&r->tag[p], memory_order_relaxed);
    if (!rw_seq || !*rw_seq || atomic_load(&g_mp_begun) != *rw_seq) {
        uint64_t b0 = atomic_load(&g_mp_done), d0 = atomic_load(&g_mp_begun);
        mp(rb(r) + (p << g_shift), g_pg, PROT_READ | PROT_WRITE);
        if (rw_seq) *rw_seq = (b0 == d0 && atomic_load(&g_mp_begun) == b0 + 1) ? b0 + 1 : 0;
    }
    stamp_page(r, p); sparse_note(r, p);
    if (src == NVN_WP_U0) atomic_fetch_add_explicit(&g_u0_wp_gen, 1, memory_order_release);
    if (is_fault) atomic_fetch_add_explicit(&g_fault_by[src < NVN_WP_N ? src : 0], 1, memory_order_relaxed);
    atomic_store(&r->state[p], PG_NONE);
}
// Take a protected or open page for unprotecting (-> BUSY): 1 = taken; 0 = not, with the state found in *st
static int take_page(range_t *r, uintptr_t p, uint8_t *st) {
    *st = PG_PROT;
    if (atomic_compare_exchange_strong(&r->state[p], st, PG_BUSY)) return 1;
    return *st == PG_OPEN && atomic_compare_exchange_strong(&r->state[p], st, PG_BUSY);
}
// Unprotect one page of a range: if protected, unprotect and stamp it; if another thread is changing its protection, wait for it to finish and look again -- if the other side was setting read-only, the page is PROT after the wait and still has to be unprotected
// (an unprotect-before-write never reaches the fault handler, so it must be done here). Returns 1 = this page was protected by this module and is writable now; 0 = it was already NONE or the wait on BUSY timed out
static int release_page(range_t *r, uintptr_t p, _Atomic uint64_t *count, uint64_t *rw_seq) {
    for (;;) {
        uint8_t st;
        if (take_page(r, p, &st)) { unprotect_page(r, p, rw_seq, count == &g_faults); if (count) atomic_fetch_add(count, 1); return 1; }
        if (st != PG_BUSY) return 0;   // already NONE: either another thread just unprotected it (on_fault checks page_writable), or a read-only protection is not this module's (claiming it would loop forever)
        if (!busy_wait(r, p)) return 0;
    }
}
// Address index of the live ranges for the fault hook and the host pre-write hook (DM_NVN_DIRTY_INDEX, on by default; =0 scans every slot as before). Both hooks scanned every slot
// in use: Ocarina of Time takes about 1.28 M write faults a run (~49 a frame) with about 5,000 pools live, each fault reading every slot's start and end on the faulting game thread
// (NX18-X2.0 oot-alldata-analysis.md, item 9). The index lists each live range as (start, end, slot), sorted by start, with the largest end of each entry and those before it
// (maxend): the ranges holding an address are found by a binary search for the last start at or below it and a walk back while maxend is past it, so overlapping ranges (adjacent
// pools share their rounded first / last host page; nested ones too) are all found, as the scan found them. It only names candidates: each is checked as before (live, pinned, its
// own start and end), so a stale entry is passed over and the claims are the scan's.
// Two buffers, rewritten under g_slot_mu by registration and retirement only (a whole copy with the one change, O(n), no sort): the change goes into the buffer readers are not
// pointed at, which then becomes current. A reader in the signal handler takes no lock and never waits for the writer: each buffer has a sequence (odd while written), and a read
// whose sequence moved (a reader still in the buffer two changes later) is made again. Buffers are reserved once for MAX_RANGE entries (virtual, only the pages used are touched)
// and never freed, so a reader can never touch freed memory; every load of an entry is atomic (relaxed) and bounded by the capacity, so a torn read is harmless and then discarded.
// No malloc, no lock, no Objective-C on the read side. A reader that cannot get a stable read in a few tries, or finds more than IDX_HITS candidates, scans the slots as before.
// Staleness: a range is in the index before nvn_dirty_add_range returns, so before anything protects a page of it; a fault read against an older index that finds no claim
// goes through on_fault's retry below (a protection change of this module since its scan began: scanned again, the index read again)
typedef struct { _Atomic uintptr_t base, end, maxend; _Atomic uint32_t slot; } ient_t;
typedef struct { _Atomic uint64_t seq; _Atomic uint32_t n; ient_t *e; } idx_t;
static idx_t g_idx[2];
DM_LINE(_Atomic int, g_idx_cur);     // the buffer readers use
#define g_idx_cur (g_idx_cur_line_.g_idx_cur)
DM_LINE(_Atomic int, g_idx_on);      // set (release) once both buffers exist and the index lists every live range; read by the hooks (acquire)
#define g_idx_on (g_idx_on_line_.g_idx_on)
static int g_idx_mode = -1;       // DM_NVN_DIRTY_INDEX, read at the first registration (after env.txt is applied); g_slot_mu held
DM_LINE(_Atomic uint64_t, g_idx_edits);   // index rewrites and their time (mach ticks), for the benchmark
#define g_idx_edits (g_idx_edits_line_.g_idx_edits)
DM_LINE(_Atomic uint64_t, g_idx_ticks);
#define g_idx_ticks (g_idx_ticks_line_.g_idx_ticks)
static inline uintptr_t ild(_Atomic uintptr_t *v) { return atomic_load_explicit(v, memory_order_relaxed); }
static inline void ist(_Atomic uintptr_t *v, uintptr_t x) { atomic_store_explicit(v, x, memory_order_relaxed); }
// Slots whose indexed range overlaps [a, e), at most IDX_HITS of them, in hit[]: how many; -1 when the index cannot answer (off, changing under every try, or too many). Usable in the signal handler
static int idx_find(uintptr_t a, uintptr_t e, uint32_t *hit) {
    if (!atomic_load_explicit(&g_idx_on, memory_order_acquire)) return -1;
    if (e <= a) return 0;
    for (int tries = 0; tries < IDX_TRIES; tries++) {
        idx_t *x = &g_idx[atomic_load_explicit(&g_idx_cur, memory_order_acquire) & 1];
        uint64_t s = atomic_load_explicit(&x->seq, memory_order_acquire);
        if (s & 1) continue;
        uint32_t n = atomic_load_explicit(&x->n, memory_order_relaxed); if (n > MAX_RANGE) continue;
        uint32_t lo = 0, hi = n;   // the first entry starting at or past e
        while (lo < hi) { uint32_t m = lo + (hi - lo) / 2; if (ild(&x->e[m].base) < e) lo = m + 1; else hi = m; }
        int k = 0, over = 0;
        for (uint32_t j = lo; j-- > 0; ) {
            if (ild(&x->e[j].maxend) <= a) break;   // neither this entry nor any before it reaches a
            if (ild(&x->e[j].end) > a) { if (k == IDX_HITS) { over = 1; break; } hit[k++] = atomic_load_explicit(&x->e[j].slot, memory_order_relaxed); }
        }
        atomic_thread_fence(memory_order_acquire);
        if (atomic_load_explicit(&x->seq, memory_order_relaxed) != s) continue;
        return over ? -1 : k;
    }
    return -1;
}
// Rewrite the index with range slot added (add = 1: [base, end)) or taken out (add = 0). g_slot_mu held, so the current buffer does not change under it
static void idx_edit(int add, uint32_t slot, uintptr_t base, uintptr_t end) {
    if (!atomic_load_explicit(&g_idx_on, memory_order_relaxed)) return;
    uint64_t t = mach_absolute_time();
    int c = atomic_load_explicit(&g_idx_cur, memory_order_relaxed) & 1;
    idx_t *src = &g_idx[c], *dst = &g_idx[!c];
    uint32_t n = atomic_load_explicit(&src->n, memory_order_relaxed), m = 0;
    uint64_t s = atomic_load_explicit(&dst->seq, memory_order_relaxed);
    atomic_store_explicit(&dst->seq, s + 1, memory_order_relaxed);   // odd: a reader still in it reads again
    atomic_thread_fence(memory_order_release);
    uintptr_t mx = 0; int put = !add;
    for (uint32_t i = 0; i <= n; i++) {
        uintptr_t b = i < n ? ild(&src->e[i].base) : UINTPTR_MAX; uint32_t sl = i < n ? atomic_load_explicit(&src->e[i].slot, memory_order_relaxed) : 0;
        if (!put && (b > base || (b == base && sl > slot) || i == n)) {   // the new entry, before the first that sorts after it
            put = 1; mx = end > mx ? end : mx;
            ist(&dst->e[m].base, base); ist(&dst->e[m].end, end); ist(&dst->e[m].maxend, mx); atomic_store_explicit(&dst->e[m].slot, slot, memory_order_relaxed); m++;
        }
        if (i == n) break;
        if (!add && sl == slot) continue;   // the entry taken out
        uintptr_t en = ild(&src->e[i].end); mx = en > mx ? en : mx;
        ist(&dst->e[m].base, b); ist(&dst->e[m].end, en); ist(&dst->e[m].maxend, mx); atomic_store_explicit(&dst->e[m].slot, sl, memory_order_relaxed); m++;
    }
    atomic_store_explicit(&dst->n, m, memory_order_relaxed);
    atomic_store_explicit(&dst->seq, s + 2, memory_order_release);
    atomic_store_explicit(&g_idx_cur, !c, memory_order_release);
    atomic_fetch_add_explicit(&g_idx_ticks, mach_absolute_time() - t, memory_order_relaxed); atomic_fetch_add_explicit(&g_idx_edits, 1, memory_order_relaxed);
}
// At the first registration (g_slot_mu held): read the switch and, on, reserve both buffers. The index then starts empty, as the table does
static void idx_init(void) {
    if (g_idx_mode >= 0) return;
    const char *v = getenv("DM_NVN_DIRTY_INDEX"); g_idx_mode = !(v && !strcmp(v, "0"));
    if (!g_idx_mode) return;
    size_t bytes = (size_t)MAX_RANGE * sizeof(ient_t);
    for (int k = 0; k < 2; k++) {
        void *p = mmap(NULL, bytes, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
        if (p == MAP_FAILED) { LOG("[RED] dirty-page tracking: the address index could not be reserved (%zu bytes), scanning every range instead", bytes); g_idx_mode = 0; return; }
        g_idx[k].e = p;
    }
    atomic_store_explicit(&g_idx_on, 1, memory_order_release);
}
// The kernel's protection of the host page at a now: writable (and not executable). One vm_region call, made only for a fault no range claimed
static int page_writable(uintptr_t a) {
    vm_address_t pg = a & ~(g_pg - 1), va = pg; vm_size_t vs = 0; vm_region_basic_info_data_64_t bi; mach_msg_type_number_t cnt = VM_REGION_BASIC_INFO_COUNT_64; mach_port_t obj = MACH_PORT_NULL;
    if (vm_region_64(mach_task_self(), &va, &vs, VM_REGION_BASIC_INFO_64, (vm_region_info_t)&bi, &cnt, &obj) != KERN_SUCCESS || va > pg) return 0;
    return (bi.protection & (VM_PROT_WRITE | VM_PROT_EXECUTE)) == VM_PROT_WRITE;
}
// A write that faulted on a protected page may be handled only after a pool over it was retired: nvn_dirty_remove_range makes the pages writable, then drops the range, and the
// scan then found no range to claim the fault, so the crash handler stopped the host on a write that was the tracker's (t_dirty_reuse). So a fault no range claims is re-executed
// when the page is writable by now; and when it is not, but a protection change of this module ran during the scan (a pool registered over the page and protected it, say),
// the scan runs again. Only a scan and look with no change of this module during them hands the fault on as not ours (the next hook, or the crash path)
// Release slot i's page at a when its range is live and holds a (the scan's test, also for an index candidate: a stale entry fails it)
static int fault_slot(int i, uintptr_t a, uint64_t *rw_seq) {
    range_t *r = rg(i); int ours = 0;
    if (live_at(i) && a >= rb(r) && a < re(r) && pin(r)) { if (a >= rb(r) && a < re(r)) ours = release_page(r, (a - rb(r)) >> g_shift, &g_faults, rw_seq); unpin(r); }
    return ours;
}
// Sequential NVN_WP_PKG_UP write-fault batching: when a single non-overlapping range takes consecutive sequential faults on NVN_WP_PKG_UP pages
// (e.g., streaming texture compaction memcpy across hundreds of pages), unprotect 2..32 contiguous NVN_WP_PKG_UP pages in one mprotect() syscall,
// stopping immediately at any non-PKG_UP, sparse, unprotected, or overlapping-range boundary.
static int fault_slot_seq(int i, uintptr_t a, uint64_t *rw_seq) {
    static _Thread_local uintptr_t t_base, t_next_p; static _Thread_local uint64_t t_born; static _Thread_local uint32_t t_run;
    range_t *r = rg(i);
    if (!live_at(i) || a < rb(r) || a >= re(r) || !pin(r)) return 0;
    uintptr_t base = rb(r), end = re(r);
    if (a < base || a >= end) { unpin(r); return 0; }
    uintptr_t p = (a - base) >> g_shift, np = (end - base) >> g_shift;
    uint64_t born = atomic_load_explicit(&r->born, memory_order_relaxed);
    uint8_t src = atomic_load_explicit(&r->tag[p], memory_order_relaxed);
    if (src == NVN_WP_PKG_UP && base == t_base && born == t_born && p == t_next_p) {
        uint32_t batch = t_run < 32 ? t_run * 2 : 32;
        if (p + batch > np) batch = (uint32_t)(np - p);
        uint32_t hit2[IDX_HITS];
        uintptr_t pa = base + (p << g_shift);
        uint64_t ep = atomic_load_explicit(&g_range_epoch, memory_order_acquire);
        if (!(ep & 1) && batch > 1 && idx_find(pa, pa + ((uintptr_t)batch << g_shift), hit2) == 1 && (int)hit2[0] == i &&
            atomic_load_explicit(&g_range_epoch, memory_order_acquire) == ep) {
            uint8_t st = PG_NONE;
            if (take_page(r, p, &st)) {
                _Atomic uint8_t *sp = atomic_load(&r->sparse);
                uint32_t cnt = 1;
                while (cnt < batch) {
                    uintptr_t q = p + cnt;
                    if (atomic_load_explicit(&r->tag[q], memory_order_relaxed) != NVN_WP_PKG_UP) break;
                    if (sp && atomic_load_explicit(&sp[q], memory_order_relaxed)) break;
                    uint8_t qst = PG_PROT;
                    if (!atomic_compare_exchange_strong(&r->state[q], &qst, PG_BUSY)) break;
                    cnt++;
                }
                if (atomic_load_explicit(&g_range_epoch, memory_order_acquire) != ep) {
                    for (uint32_t c = 1; c < cnt; c++) atomic_store(&r->state[p + c], PG_PROT);
                    atomic_store(&r->state[p], st);
                    unpin(r);
                    return -1;
                }
                mp(pa, (size_t)cnt << g_shift, PROT_READ | PROT_WRITE);
                stamp_run(r, p, p + cnt);
                for (uint32_t c = 0; c < cnt; c++) { sparse_note(r, p + c); atomic_store(&r->state[p + c], PG_NONE); }
                // Lock-free (signal-safe) post-mprotect overlap cleanup: if a concurrent pool registration landed
                // on any boundary/overlapping page between the pre-check and mp(), stamp and release its pages too
                // so it is never left with state=PG_PROT on an unprotected writable page.
                if (atomic_load_explicit(&g_range_epoch, memory_order_acquire) != ep) {
                    uintptr_t pe = pa + ((uintptr_t)cnt << g_shift);
                    uint32_t ov[IDX_HITS];
                    int nk = idx_find(pa, pe, ov);
                    int nall = atomic_load(&g_nr);
                    int lim = nk >= 0 ? nk : nall;
                    for (int t = 0; t < lim; t++) {
                        int j = nk >= 0 ? (int)ov[t] : t;
                        if (j == i || j >= nall) continue;
                        range_t *r2 = rg(j);
                        if (!live_at(j) || rb(r2) >= pe || re(r2) <= pa || !pin(r2)) continue;
                        uintptr_t b2 = rb(r2), e2 = re(r2);
                        uintptr_t lo2 = pa > b2 ? pa : b2, hi2 = pe < e2 ? pe : e2;
                        for (uintptr_t qa = lo2; qa < hi2; qa += g_pg)
                            release_page(r2, (qa - b2) >> g_shift, NULL, NULL);
                        unpin(r2);
                    }
                }
                atomic_fetch_add(&g_faults, 1);
                atomic_fetch_add_explicit(&g_fault_by[NVN_WP_PKG_UP], 1, memory_order_relaxed);
                t_next_p = p + cnt; t_run = batch;
                unpin(r);
                return 1;
            }
        }
    }
    int ours = release_page(r, p, &g_faults, rw_seq);
    if (ours && src == NVN_WP_PKG_UP) { t_base = base; t_born = born; t_next_p = p + 1; t_run = 1; }
    else if (ours) { t_run = 0; }
    unpin(r);
    return ours;
}
DM_LINE(_Atomic uint64_t, g_fault_calls);   // write faults the hook was called for (claimed or not) and the time spent in it (mach ticks): nvn_dirty_fault_stats
#define g_fault_calls (g_fault_calls_line_.g_fault_calls)
DM_LINE(_Atomic uint64_t, g_fault_ticks);
#define g_fault_ticks (g_fault_ticks_line_.g_fault_ticks)
static int on_fault_(uintptr_t a) {
    if (a == UINTPTR_MAX) return 0;
    for (int tries = 0; tries < 1000; tries++) {
        uint64_t done = atomic_load(&g_mp_done), rw_seq = 0; int ours = 0;
        uint32_t hit[IDX_HITS]; int k = idx_find(a, a + 1, hit), n = atomic_load(&g_nr);   // an indexed slot is below g_nr (counted before it is indexed)
        if (k == 1 && (int)hit[0] < n) { int r = fault_slot_seq((int)hit[0], a, &rw_seq); if (r < 0) continue; ours = r; }
        else if (k >= 0) { for (int j = 0; j < k; j++) if ((int)hit[j] < n) ours |= fault_slot((int)hit[j], a, &rw_seq); }
        else for (int i = 0; i < n; i++) ours |= fault_slot(i, a, &rw_seq);   // Every range sharing the page must be released: releasing only one leaves the other range's state at "protected", and later writes no longer fault and are missed
        if (ours) return 1;
        if (page_writable(a)) return 1;
        if (atomic_load(&g_mp_begun) == done) return 0;   // none begun since the scan began, none in flight then: the page's protection is not this module's
    }
    return 0;
}
static int on_fault(void *addr, int is_write, void *uc) {
    (void)uc;
    if (!is_write) return 0;
    uint64_t t = dirty_fault_now();
    int ours = on_fault_((uintptr_t)addr);
    atomic_fetch_add_explicit(&g_fault_ticks, dirty_fault_now() - t, memory_order_relaxed); atomic_fetch_add_explicit(&g_fault_calls, 1, memory_order_relaxed);
    return ours;
}
// Unprotect pages p..q of a range with one mprotect per run of protected pages (a host write over a whole texture, e.g. WriteTexels, used to make one system call per 16 KB page:
// Link's Awakening, about 275 a frame). Pages another thread is changing are handled one by one after the run so far is finished, so no BUSY page is held while waiting
static void release_pages(range_t *r, uintptr_t p, uintptr_t q, _Atomic uint64_t *count) {
    uintptr_t run = 0; int open = 0;
    for (uintptr_t i = p; i <= q + 1; i++) {
        uint8_t st = PG_NONE; int took = i <= q && take_page(r, i, &st);
        if (took) { if (!open) { run = i; open = 1; } continue; }
        if (open) {
            mp(rb(r) + (run << g_shift), (i - run) << g_shift, PROT_READ | PROT_WRITE);
            int u0_hit = 0;
            stamp_run(r, run, i);
            for (uintptr_t k = run; k < i; k++) {
                if (atomic_load_explicit(&r->tag[k], memory_order_relaxed) == NVN_WP_U0) u0_hit = 1;
                sparse_note(r, k); atomic_store(&r->state[k], PG_NONE);
            }
            if (u0_hit) atomic_fetch_add_explicit(&g_u0_wp_gen, 1, memory_order_release);
            if (count) atomic_fetch_add(count, i - run);
            open = 0;
        }
        if (i <= q && st == PG_BUSY) release_page(r, i, count, NULL);   // another thread is changing it: wait, then unprotect it if it ended up protected
    }
}
static void prep_slot(int i, uintptr_t a, uintptr_t e) {
    range_t *r = rg(i);
    if (!live_at(i) || e <= rb(r) || a >= re(r) || !pin(r)) return;
    uintptr_t base = rb(r), end = re(r);   // pinned: these hold until the unpin
    if (e > base && a < end) {
        uintptr_t lo = a > base ? a : base, hi = e < end ? e : end;
        release_pages(r, (lo - base) >> g_shift, (hi - 1 - base) >> g_shift, &g_preps);
    }
    unpin(r);
}
static void prep_write(void *addr, size_t len) {
    uintptr_t a = (uintptr_t)addr, e = a + len;
    if (!len || e < a) return;
    uint32_t hit[IDX_HITS]; int k = idx_find(a, e, hit), n = atomic_load(&g_nr);   // the ranges overlapping the write, by the address index; else every slot
    if (k >= 0) { for (int j = 0; j < k; j++) if ((int)hit[j] < n) prep_slot((int)hit[j], a, e); }
    else for (int i = 0; i < n; i++) prep_slot(i, a, e);
}

// Page geometry, the timebase and both hooks are set when the host loads, on one thread before main: every pool registration, fault and host pre-write sees them complete.
// They were set by the first nvn_dirty_add_range behind a plain flag, published before the geometry and the hooks and with no lock: a pool registered on another thread
// at that moment could get zero geometry or return before the hooks existed, and a host write into guest memory (hle_fs.c reading a file on a game thread) read crash.c's
// hook table while it grew (PR #2225). With no pool registered the hooks scan an empty table, so a game that never makes one pays nothing for them.
// The fault hook is now registered before DM_PROBE_WATCH's (probe.c), so a watched page inside a tracked pool reaches the dirty hook first
__attribute__((constructor)) static void dirty_init(void) {
    g_pg = (uintptr_t)getpagesize(); g_shift = __builtin_ctzl(g_pg); mach_timebase_info(&g_tb);
#if defined(__aarch64__)
    {
        int ecv = 0; size_t ecv_sz = sizeof ecv;
        if (!sysctlbyname("hw.optional.arm.FEAT_ECV", &ecv, &ecv_sz, NULL, 0) && ecv) g_dirty_has_ecv = 1;
        uint64_t frq = 0;
        __asm__ volatile("mrs %0, cntfrq_el0" : "=r"(frq));
        g_dirty_cntfrq = frq ? frq : 24000000ull;
    }
#endif
    dm_fault_hook_register(on_fault); dm_guest_write_prep_register(prep_write);
}

void nvn_dirty_add_range(const void *mem, size_t size) {
    if (!mem || !size || (uintptr_t)mem + size < (uintptr_t)mem || (uintptr_t)mem + size > UINTPTR_MAX - (g_pg - 1)) return;
    atomic_fetch_add(&g_adds_total, 1);
    pthread_mutex_lock(&g_slot_mu);
    idx_init();
    int n = atomic_load(&g_nr);
    int slot = -1, pinned_slot = -1;
    for (int i = 0; i < n; i++) {
        if (live_at(i)) continue;
        if (!atomic_load(&rg(i)->pins)) { slot = i; break; }
        if (pinned_slot < 0) pinned_slot = i;
    }
    if (slot < 0 && n >= MAX_RANGE) slot = pinned_slot;
    if (slot < 0) {
        if (n >= MAX_RANGE) {
            int expected = 0;
            if (atomic_compare_exchange_strong(&g_overflow_logged, &expected, 1)) LOG("[RED] dirty-page tracking ranges are full (%d), pool %p not tracked", MAX_RANGE, mem);
            pthread_mutex_unlock(&g_slot_mu); return;
        }
        slot = n;
        if (!atomic_load_explicit(&g_blk[n >> BLK_SHIFT], memory_order_acquire)) {   // published before g_nr counts the slot (the scans read g_nr first)
            void *bp = NULL;
            if (posix_memalign(&bp, 128, BLK * sizeof(range_t)) != 0 || !bp) die("dirty-page tracking range table allocation failed (block %d)", n >> BLK_SHIFT);
            memset(bp, 0, BLK * sizeof(range_t));
            atomic_store_explicit(&g_blk[n >> BLK_SHIFT], (range_t *)bp, memory_order_release);
        }
    }
    atomic_fetch_add(&g_range_epoch, 1);
    { int lv = atomic_fetch_add(&g_live, 1) + 1, pk = atomic_load(&g_live_peak); while (lv > pk && !atomic_compare_exchange_weak(&g_live_peak, &pk, lv)) {} }
    range_t *r = rg(slot);
    while (atomic_load(&r->pins)) sched_yield();   // a reader that found the retired pool live still uses its fields (pin); one in the fault hook may wait out a BUSY page (BUSY_WAIT_MS at most)
    uintptr_t base = (uintptr_t)mem & ~(g_pg - 1), end = ((uintptr_t)mem + size + g_pg - 1) & ~(g_pg - 1);
    size_t np = (end - base) >> g_shift;
    _Atomic uint8_t *state = r->state, *tag = r->tag;
    uint16_t *ref = r->ref;
    _Atomic uint64_t *gen = r->gen, *pgen = r->pgen;
    if (r->cap < np) {
        free((void *)state); free((void *)tag); free(ref); free((void *)gen); free((void *)pgen); free((void *)atomic_load(&r->sparse));   // no reader holds them: none is pinned, and a reader pins before it reads the pointers
        state = calloc(np, 1); tag = calloc(np, 1); ref = calloc(np, sizeof *ref); gen = calloc(np, sizeof *gen); pgen = calloc(np, sizeof *pgen);
        if (!state || !tag || !ref || !gen || !pgen) die("dirty-page table allocation failed (%zu pages)", np);
        atomic_store(&r->sparse, NULL);   // sized for the old cap
        r->cap = np;
    } else {
        memset((void *)state, 0, np); memset((void *)tag, 0, np); memset(ref, 0, np * sizeof *ref); memset((void *)gen, 0, np * sizeof *gen); memset((void *)pgen, 0, np * sizeof *pgen);
        _Atomic uint8_t *sp = atomic_load(&r->sparse); if (sp) memset((void *)sp, 0, np);
    }
    atomic_store_explicit(&r->base, base, memory_order_relaxed); atomic_store_explicit(&r->end, end, memory_order_relaxed); r->mem = (uintptr_t)mem; r->state = state; r->tag = tag; r->ref = ref; r->gen = gen; r->pgen = pgen;
    atomic_store(&r->last, 0); atomic_store_explicit(&r->born, atomic_fetch_add(&g_now, 1) + 1, memory_order_relaxed); atomic_store(&r->wseq, atomic_fetch_add(&g_now, 1) + 1);   // published by the release store of live below; stamps taken from now on are past it
    if (slot == n) atomic_store(&g_nr, n + 1);
    atomic_store_explicit(&r->live, 1, memory_order_release);
    idx_edit(1, (uint32_t)slot, base, end);   // indexed before this returns, so before any page of it is protected
    atomic_fetch_add(&g_range_epoch, 1);
    pthread_mutex_unlock(&g_slot_mu);
}
// Pool destruction: first restore still-protected pages to writable (the pool memory may be reused for something else once returned to the game), then mark invalid
void nvn_dirty_remove_range(const void *mem) {
    pthread_mutex_lock(&g_slot_mu);
    range_t *r = NULL; int n = atomic_load(&g_nr), slot = -1;
    for (int i = 0; i < n && !r; i++) if (live_at(i) && rg(i)->mem == (uintptr_t)mem) { r = rg(i); slot = i; }   // Match by the pool's exact start: an adjacent pool sharing a page may have the same rounded base
    if (r) {
        atomic_fetch_add(&g_range_epoch, 1);
        prep_write((void *)rb(r), re(r) - rb(r));
        atomic_store(&r->live, 0);   // seq_cst: against pin (the reuse in add_range reads the pin count)
        atomic_store(&r->wseq, atomic_fetch_add(&g_now, 1) + 1);   // a reader's kept wseq no longer holds (nvn_dirty_since_seq)
        idx_edit(0, (uint32_t)slot, 0, 0);
        atomic_fetch_sub(&g_live, 1);
        atomic_fetch_add(&g_range_epoch, 1);
    }
    pthread_mutex_unlock(&g_slot_mu);
}
// A zero-copy Metal buffer made while any of its pages is read-only drops every GPU write through it, with no error, even to pages never protected and even once its pages are writable again;
// one made over writable pages keeps working when they are protected later (M4 Pro probe; LEGO Star Wars: The Skywalker Saga's font copies inside its 1.4 GB pool, issue #1591). So the protected
// pages of [addr, addr + len) are opened for the buffer: nvn_dirty_open makes them writable without counting them as written, the buffer is made, and nvn_dirty_close protects them again and
// counts as written only the pages whose bytes changed meanwhile (a write to an open page does not fault, so their hash before and after is what sees it). Counting every opened page as written
// (2d544e0d) read every packaged texture there again, though nothing wrote it: 34 on Ocarina of Time's village walk, 4,038 in its first load on a contributor's build that makes chunks there,
// and storage the GPU drew into lost its content (LEGO's 3D picture went black). A host write to an open page takes it as a protected one (stamped, left writable, not protected again). No protection starts between open and close:
// protection and pool retirement wait meanwhile (g_slot_mu, under which a page cannot become protected); the page-fault path takes no lock and is not held up
typedef struct { range_t *r; uintptr_t p; uint64_t h; } open_pg;
static open_pg *g_open; static size_t g_nopen, g_copen;   // the pages nvn_dirty_open opened, by range and then page; g_slot_mu held
DM_LINE(_Atomic uint64_t, g_opened);
#define g_opened (g_opened_line_.g_opened)
DM_LINE(_Atomic uint64_t, g_open_changed);
#define g_open_changed (g_open_changed_line_.g_open_changed)
static uint64_t page_hash(const void *page) {   // xxHash64's rounds over a page's four lanes: a change to any word changes it, and changes to several cancel only by chance (2^-64)
    const uint64_t P1 = 0x9E3779B185EBCA87ull, P2 = 0xC2B2AE3D27D4EB4Full, *w = page;
    uint64_t a = P1 + P2, b = P2, c = 0, d = -P1;
    for (size_t i = 0, n = g_pg / 8; i < n; i += 4) {
        a = __builtin_rotateleft64(a + w[i] * P2, 31) * P1; b = __builtin_rotateleft64(b + w[i + 1] * P2, 31) * P1;
        c = __builtin_rotateleft64(c + w[i + 2] * P2, 31) * P1; d = __builtin_rotateleft64(d + w[i + 3] * P2, 31) * P1;
    }
    uint64_t h = __builtin_rotateleft64(a, 1) + __builtin_rotateleft64(b, 7) + __builtin_rotateleft64(c, 12) + __builtin_rotateleft64(d, 18);
    h ^= h >> 33; h *= P2; h ^= h >> 29; h *= P1; return h ^ (h >> 32);
}
static void open_add(range_t *r, uintptr_t p, uint64_t h) {
    if (g_nopen == g_copen) {
        size_t cap = g_copen ? 2 * g_copen : 1024; open_pg *grown = realloc(g_open, cap * sizeof *g_open);
        if (!grown) die("dirty-page tracking: out of memory for %zu open pages", cap);
        g_open = grown; g_copen = cap;
    }
    g_open[g_nopen++] = (open_pg){r, p, h};
}
// Sort idx_find slot candidates in ascending slot order and drop any duplicates (small k <= IDX_HITS).
static int sort_hits(uint32_t *hit, int k) {
    if (k <= 1) return k;
    for (int i = 1; i < k; i++) {
        uint32_t v = hit[i];
        int j = i;
        while (j > 0 && hit[j - 1] > v) {
            hit[j] = hit[j - 1];
            j--;
        }
        hit[j] = v;
    }
    int u = 1;
    for (int i = 1; i < k; i++) {
        if (hit[i] != hit[u - 1]) hit[u++] = hit[i];
    }
    return u;
}
static void open_slot_locked(int sl, uintptr_t a, uintptr_t e) {
    range_t *r = rg(sl);
    if (!live_at(sl) || e <= rb(r) || a >= re(r)) return;
    uintptr_t lo = a > rb(r) ? a : rb(r), hi = e < re(r) ? e : re(r), p = (lo - rb(r)) >> g_shift, q = (hi - 1 - rb(r)) >> g_shift;
    for (uintptr_t i = p; i <= q; i++) {
        uint8_t st = atomic_load(&r->state[i]);
        if (st == PG_PROT) {
            uint64_t h = page_hash((const void *)(rb(r) + (i << g_shift)));
            if (atomic_compare_exchange_strong(&r->state[i], &st, PG_BUSY)) open_add(r, i, h);
        }
        if (st == PG_BUSY) busy_wait(r, i);   // another thread's unprotect: it finishes without taking g_slot_mu or waiting for another page
    }
}
void nvn_dirty_open(const void *addr, size_t len) {
    pthread_mutex_lock(&g_slot_mu);
    g_nopen = 0;
    uintptr_t a = (uintptr_t)addr, e = a + len; int n = atomic_load(&g_nr);
    // Every range's protected pages are hashed and taken before any page is opened, so each hash is of a read-only page: adjacent pools share their first / last host page, and opening one
    // range's pages before hashing the next let a write to the shared page into that range's first hash, which then matched at the close (the write missed; t_dirty_race open_shared_page).
    // The taken pages stay BUSY meanwhile: a fault or host write on one waits for the open below, and neither holds a BUSY page of its own while it waits
    if (len && e > a) {
        uint32_t hit[IDX_HITS];
        int k = idx_find(a, e, hit);
        if (k >= 0) {
            k = sort_hits(hit, k);
            for (int j = 0; j < k; j++) {
                int sl = (int)hit[j];
                if (sl < n) open_slot_locked(sl, a, e);
            }
        } else {
            for (int sl = 0; sl < n; sl++) open_slot_locked(sl, a, e);
        }
    }
    for (size_t j = 0; j < g_nopen; ) {
        range_t *r = g_open[j].r; size_t s = j++;
        while (j < g_nopen && g_open[j].r == r && g_open[j].p == g_open[s].p + (j - s)) j++;
        mp(rb(r) + (g_open[s].p << g_shift), (j - s) << g_shift, PROT_READ | PROT_WRITE);
        for (size_t k = s; k < j; k++) atomic_store(&r->state[g_open[k].p], PG_OPEN);
    }
    atomic_fetch_add(&g_opened, g_nopen);
}
void nvn_dirty_close(void) {
    size_t changed = 0;
    for (size_t j = 0; j < g_nopen; ) {
        // A run: one range's consecutive pages still open. A page a host write took meanwhile (stamped, left writable) ends the run and is left as it is
        range_t *r = g_open[j].r; size_t s = j;
        for (uint8_t st = PG_OPEN; j < g_nopen && g_open[j].r == r && g_open[j].p == g_open[s].p + (j - s) && atomic_compare_exchange_strong(&r->state[g_open[j].p], &st, PG_BUSY); st = PG_OPEN) j++;
        if (j == s) { j++; continue; }
        mp(rb(r) + (g_open[s].p << g_shift), (j - s) << g_shift, PROT_READ);   // protected again first: a write from here on faults as usual, and the bytes stay as hashed below
        for (size_t k = s; k < j; k++) atomic_store(&r->state[g_open[k].p], PG_PROT);
        for (size_t k = s; k < j; k++)
            if (page_hash((const void *)(rb(r) + (g_open[k].p << g_shift))) != g_open[k].h) { stamp_page(r, g_open[k].p); atomic_store(&r->pgen[g_open[k].p], atomic_load(&g_now)); sparse_note(r, g_open[k].p); changed++; }
    }
    atomic_fetch_add(&g_open_changed, changed);
    g_nopen = 0;
    pthread_mutex_unlock(&g_slot_mu);
}
void nvn_dirty_open_stats(uint64_t *opened, uint64_t *changed) { if (opened) *opened = atomic_load(&g_opened); if (changed) *changed = atomic_load(&g_open_changed); }
// Find a live range containing cur, preferring one that covers all of [cur, end)
// or otherwise the one extending furthest toward end. Caller holds g_slot_mu.
static range_t *find_prefix_locked(uintptr_t cur, uintptr_t end) {
    range_t *best = NULL;
    uintptr_t best_end = 0;
    int n = atomic_load(&g_nr);
    if (cur + 1 > cur) {
        uint32_t hit[IDX_HITS];
        int k = idx_find(cur, cur + 1, hit);
        if (k >= 0) {
            k = sort_hits(hit, k);
            for (int j = 0; j < k; j++) {
                int sl = (int)hit[j];
                if (sl >= n || !live_at(sl)) continue;
                range_t *r = rg(sl);
                uintptr_t b = rb(r), e = re(r);
                if (cur < b || cur >= e) continue;
                if (e >= end) return r;
                if (e > best_end) { best = r; best_end = e; }
            }
            return best;
        }
    }
    for (int i = 0; i < n; i++) {
        range_t *r = rg(i);
        if (!live_at(i)) continue;
        uintptr_t b = rb(r), e = re(r);
        if (cur < b || cur >= e) continue;
        if (e >= end) return r;
        if (e > best_end) { best = r; best_end = e; }
    }
    return best;
}
// Smallest live range base in (cur, end), or end if none. Caller holds g_slot_mu.
static uintptr_t next_range_start_locked(uintptr_t cur, uintptr_t end) {
    uintptr_t next = end;
    int n = atomic_load(&g_nr);
    if (atomic_load_explicit(&g_idx_on, memory_order_relaxed)) {
        idx_t *x = &g_idx[atomic_load_explicit(&g_idx_cur, memory_order_relaxed) & 1];
        uint32_t xn = atomic_load_explicit(&x->n, memory_order_relaxed);
        uint32_t lo = 0, hi = xn;
        while (lo < hi) {
            uint32_t m = lo + (hi - lo) / 2;
            if (ild(&x->e[m].base) <= cur) lo = m + 1;
            else hi = m;
        }
        for (uint32_t j = lo; j < xn && ild(&x->e[j].base) < next; j++) {
            int sl = (int)atomic_load_explicit(&x->e[j].slot, memory_order_relaxed);
            if (sl >= n || !live_at(sl)) continue;
            uintptr_t b = rb(rg(sl));
            if (b > cur && b < next) { next = b; break; }
        }
        return next;
    }
    for (int i = 0; i < n; i++) {
        range_t *c = rg(i);
        if (!live_at(i)) continue;
        uintptr_t b = rb(c);
        if (b > cur && b < next) next = b;
    }
    return next;
}
// Lock-free counterpart to find_prefix_locked: pin the live range containing cur
// that extends furthest toward end (or immediately covers all of [cur, end)).
static range_t *pin_prefix(uintptr_t cur, uintptr_t end) {
    for (int tries = 0; tries < 4; tries++) {
        uint64_t epoch = atomic_load_explicit(&g_range_epoch, memory_order_acquire);
        if (!(epoch & 1) && cur + 1 > cur) {
            uint32_t hit[IDX_HITS];
            int k = idx_find(cur, cur + 1, hit), n = atomic_load(&g_nr);
            if (k >= 0) {
                k = sort_hits(hit, k);
                range_t *best = NULL;
                uintptr_t best_end = 0;
                for (int j = 0; j < k; j++) {
                    int sl = (int)hit[j];
                    if (sl >= n || !live_at(sl)) continue;
                    range_t *r = rg(sl);
                    uintptr_t b = rb(r), e = re(r);
                    if (cur < b || cur >= e) continue;
                    if (e >= end) { best = r; break; }
                    if (e > best_end) { best = r; best_end = e; }
                }
                if (atomic_load_explicit(&g_range_epoch, memory_order_acquire) == epoch) {
                    if (!best) return NULL;
                    if (pin(best)) {
                        if (cur >= rb(best) && cur < re(best)) return best;
                        unpin(best);
                    }
                    continue;
                }
            }
        }
        range_t *best = NULL;
        uintptr_t best_end = 0;
        int n = atomic_load(&g_nr);
        for (int i = 0; i < n; i++) {
            range_t *r = rg(i);
            if (!live_at(i)) continue;
            uintptr_t b = rb(r), e = re(r);
            if (cur < b || cur >= e) continue;
            if (e >= end) { best = r; break; }
            if (e > best_end) { best = r; best_end = e; }
        }
        if (!best) return NULL;
        if (pin(best)) {
            if (cur >= rb(best) && cur < re(best)) return best;
            unpin(best);
        }
    }
    return NULL;
}
int nvn_dirty_tracked(const void *addr, size_t len) {
    if (!len) return 0;
    uintptr_t a = (uintptr_t)addr;
    if (find_span(a, len)) return 1;
    uintptr_t end = a + len;
    if (end < a) return 0;
    for (uintptr_t cur = a; cur < end; ) {
        range_t *r = pin_prefix(cur, end);
        if (!r) return 0;
        uintptr_t next = re(r);
        unpin(r);
        cur = next < end ? next : end;
    }
    return 1;
}
int nvn_dirty_covers(const void *base, size_t len) { return nvn_dirty_tracked(base, len); }
uint64_t nvn_dirty_u0_gen(void) { return atomic_load_explicit(&g_u0_wp_gen, memory_order_acquire); }
// The tracked range holding [addr, addr+len), as a handle a caller keeps (packaged textures: the scan over every range ran twice per texture lookup). NULL = untracked
const void *nvn_dirty_span(const void *addr, size_t len) { return len ? find_span((uintptr_t)addr, len) : NULL; }
// Set read-only over [lo, hi) within r (caller holds g_slot_mu): mark the pages BUSY first and mark them PROT only after mprotect has landed (for the order and the invariant see the state notes at the top of the file)
static void protect_range_locked(range_t *r, uintptr_t lo, uintptr_t hi, int sparse, int src, int mode) {
    uintptr_t base = rb(r), p = (lo - base) >> g_shift, q = (hi - 1 - base) >> g_shift;
    if (sparse) {
        _Atomic uint8_t *sp = atomic_load(&r->sparse);
        if (!sp) { sp = calloc(r->cap, 1); atomic_store(&r->sparse, sp); }
        if (sp) for (uintptr_t i = p; i <= q; i++) atomic_store(&sp[i], 1);
    }
    if (mode == PROT_STICKY) {
        for (uintptr_t i = p; i <= q; i++) r->ref[i] = REF_STICKY;
    } else if (mode == PROT_HOLD) {
        for (uintptr_t i = p; i <= q; i++) if (r->ref[i] < REF_STICKY) r->ref[i]++;
    }
    // Consecutive pages are merged into one mprotect (per-page calls reach thousands per frame on the first upload of large textures; character select page startup frame 5: 4888 calls).
    // Pages already PROT / BUSY break the consecutive run: do not protect again, and do not touch pages another thread is changing.
    // A BUSY page is waited out (the run so far is protected first, so none of ours is BUSY meanwhile) and looked at again: an unprotect in progress leaves the page writable
    // with a generation the caller's stamp may cover, so skipped, its later writes never faulted and the texture stayed stale (MacNativeGames a166602)
    _Static_assert(sizeof(_Atomic uint8_t) == 1 && _Alignof(_Atomic uint8_t) == 1,
                   "state[] must have plain uint8_t layout for ARM64 NEON PG_PROT skip");
    uintptr_t run = 0; int open = 0;
#if defined(__aarch64__) && !DM_DIRTY_TSAN
    const uint8x16_t vprot = vdupq_n_u8(PG_PROT);
#endif
    for (uintptr_t i = p; i <= q + 1; i++) {
#if defined(__aarch64__) && !DM_DIRTY_TSAN
        if (!open && mode != PROT_REARM) {
            while (i + 15 <= q &&
                   vminvq_u8(vceqq_u8(vld1q_u8((const uint8_t *)&r->state[i]), vprot)) != 0) {
                i += 16;
            }
            if (i > q) break;
        }
#endif
        uint8_t st = PG_NONE;
        int want = i <= q && (mode != PROT_REARM || r->ref[i] > 0);
        int took = 0;
        if (want) {
            uint8_t cur = atomic_load_explicit(&r->state[i], memory_order_acquire);
            if (cur == PG_NONE) took = atomic_compare_exchange_strong(&r->state[i], &st, PG_BUSY);
            else st = cur;
        }
        if (took && !open) { run = i; open = 1; }
        if (!took && open) { mp(rb(r) + (run << g_shift), (i - run) << g_shift, PROT_READ); uint64_t now = atomic_load(&g_now);
            atomic_fetch_add_explicit(&g_prot_by[src], i - run, memory_order_relaxed);
            for (uintptr_t k = run; k < i; k++) { if (atomic_load(&r->gen[k])) atomic_store(&r->pgen[k], now); atomic_store_explicit(&r->tag[k], (uint8_t)src, memory_order_relaxed); atomic_store(&r->state[k], PG_PROT); } open = 0; }   // pgen: a page written before (never-written pages hide nothing)
        if (!took && want && st == PG_BUSY && busy_wait(r, i)) i--;   // this page again
    }
}
static void protect_span(const void *addr, size_t len, int sparse, int src) {
    if (!len) return;
    if (src < 0 || src >= NVN_WP_N) src = NVN_WP_OTHER;
    uintptr_t a = (uintptr_t)addr, end = a + len;
    if (end < a) return;
    // Keep each descriptor live through the last mprotect. Retirement restores
    // RW under this same mutex; it must not finish between lookup and PG_BUSY.
    pthread_mutex_lock(&g_slot_mu);
    range_t *r = find_span(a, len);
    if (r) {
        protect_range_locked(r, a, end, sparse, src, PROT_STICKY);
    } else {
        // Contiguous runs across adjacent physical pools (e.g. vpt_walk_locked) span multiple ranges: protect every covered segment.
        for (uintptr_t cur = a; cur < end; ) {
            r = find_prefix_locked(cur, end);
            if (!r) {
                cur = next_range_start_locked(cur, end);
                continue;
            }
            uintptr_t next = re(r);
            if (next > end) next = end;
            protect_range_locked(r, cur, next, sparse, src, PROT_STICKY);
            cur = next;
        }
    }
    pthread_mutex_unlock(&g_slot_mu);
}
static void unhold_range_locked(range_t *r, uintptr_t lo, uintptr_t hi) {
    uintptr_t base = rb(r), p = (lo - base) >> g_shift, q = (hi - 1 - base) >> g_shift;
    uintptr_t z0 = q + 1, z1 = 0;
    for (uintptr_t i = p; i <= q; i++) {
        uint16_t c = r->ref[i];
        if (c && c != REF_STICKY) {
            r->ref[i] = --c;
            if (!c) { if (i < z0) z0 = i; z1 = i; }
        }
    }
    if (z0 > q) return;
    uintptr_t alo = base + (z0 << g_shift), ahi = base + ((z1 + 1) << g_shift);
    range_t *ov_s[32], **ov = ov_s; size_t nov = 0, cov = 32;
    uint32_t hit[IDX_HITS]; int k = idx_find(alo, ahi, hit), n = atomic_load(&g_nr);
    if (k >= 0) {
        for (int j = 0; j < k; j++) {
            int sl = (int)hit[j]; if (sl >= n || !live_at(sl)) continue;
            range_t *o = rg(sl); if (o == r || rb(o) >= ahi || re(o) <= alo) continue;
            if (nov == cov) { cov *= 2; range_t **nw = ov == ov_s ? malloc(cov * sizeof *ov) : realloc(ov, cov * sizeof *ov); if (!nw) die("dirty-page tracking: out of memory for overlap list"); if (ov == ov_s) memcpy(nw, ov_s, nov * sizeof *ov); ov = nw; }
            ov[nov++] = o;
        }
    } else {
        for (int i = 0; i < n; i++) {
            if (!live_at(i)) continue;
            range_t *o = rg(i); if (o == r || rb(o) >= ahi || re(o) <= alo) continue;
            if (nov == cov) { cov *= 2; range_t **nw = ov == ov_s ? malloc(cov * sizeof *ov) : realloc(ov, cov * sizeof *ov); if (!nw) die("dirty-page tracking: out of memory for overlap list"); if (ov == ov_s) memcpy(nw, ov_s, nov * sizeof *ov); ov = nw; }
            ov[nov++] = o;
        }
    }
    uint64_t freed = 0;
    uintptr_t run = 0; int open = 0;
    for (uintptr_t i = z0; i <= z1 + 1; i++) {
        int can_batch = 0, has_ov = 0;
        uintptr_t pa = base + (i << g_shift);
        if (i <= z1 && r->ref[i] == 0) {
            for (size_t j = 0; j < nov; j++) if (pa >= rb(ov[j]) && pa < re(ov[j])) { has_ov = 1; break; }
            can_batch = !has_ov;
        }
        uint8_t st = PG_NONE;
        int took = can_batch && take_page(r, i, &st);
        if (took) { if (!open) { run = i; open = 1; } continue; }
        if (open) {
            mp(base + (run << g_shift), (i - run) << g_shift, PROT_READ | PROT_WRITE);
            for (uintptr_t m = run; m < i; m++) atomic_store(&r->state[m], PG_NONE);
            freed += i - run;
            open = 0;
        }
        if (can_batch && st == PG_BUSY) {
            busy_wait(r, i);
        } else if (has_ov) {
            int held_other = 0;
            for (size_t j = 0; j < nov; j++) {
                range_t *o = ov[j];
                if (pa < rb(o) || pa >= re(o)) continue;
                if (o->ref[(pa - rb(o)) >> g_shift]) { held_other = 1; break; }
            }
            if (!held_other) {
                int did_mp = 0;
                if (take_page(r, i, &st)) { mp(pa, g_pg, PROT_READ | PROT_WRITE); atomic_store(&r->state[i], PG_NONE); did_mp = 1; freed++; }
                else if (st == PG_BUSY) busy_wait(r, i);
                for (size_t j = 0; j < nov; j++) {
                    range_t *o = ov[j];
                    if (pa < rb(o) || pa >= re(o)) continue;
                    uintptr_t op = (pa - rb(o)) >> g_shift;
                    uint8_t ost = PG_NONE;
                    if (take_page(o, op, &ost)) {
                        if (!did_mp) { mp(pa, g_pg, PROT_READ | PROT_WRITE); did_mp = 1; freed++; }
                        atomic_store(&o->state[op], PG_NONE);
                    } else if (ost == PG_BUSY) {
                        busy_wait(o, op);
                    }
                }
            }
        }
    }
    if (ov != ov_s) free(ov);
    if (freed) { atomic_fetch_add_explicit(&g_unhold_calls, 1, memory_order_relaxed); atomic_fetch_add_explicit(&g_unhold_pages, freed, memory_order_relaxed); }
}
void nvn_dirty_protect(const void *addr, size_t len) { protect_span(addr, len, 0, NVN_WP_OTHER); }
void nvn_dirty_protect_tag(const void *addr, size_t len, int src) { protect_span(addr, len, 0, src); }
int nvn_dirty_hold_protect(const void *addr, size_t len, int src, nvn_dirty_hold *out) {
    if (out) *out = (nvn_dirty_hold){0};
    if (!len) return 0;
    if (src < 0 || src >= NVN_WP_N) src = NVN_WP_OTHER;
    uintptr_t a = (uintptr_t)addr, end = a + len;
    if (end < a) return 0;
    pthread_mutex_lock(&g_slot_mu);
    range_t *r = find_span(a, len);
    if (r) {
        protect_range_locked(r, a, end, 0, src, PROT_HOLD);
        if (out) *out = (nvn_dirty_hold){ .span = r, .born = atomic_load_explicit(&r->born, memory_order_relaxed), .lo = a, .hi = end };
        pthread_mutex_unlock(&g_slot_mu);
        return 1;
    }
    pthread_mutex_unlock(&g_slot_mu);
    protect_span(addr, len, 0, src);   // multi-range or untracked: fall back to sticky protection
    return 0;
}
void nvn_dirty_reprotect_held(const nvn_dirty_hold *h, int src) {
    if (!h || !h->span || h->hi <= h->lo) return;
    if (src < 0 || src >= NVN_WP_N) src = NVN_WP_OTHER;
    pthread_mutex_lock(&g_slot_mu);
    range_t *r = (range_t *)h->span;
    if (atomic_load_explicit(&r->live, memory_order_acquire) && atomic_load_explicit(&r->born, memory_order_relaxed) == h->born && h->lo >= rb(r) && h->hi <= re(r))
        protect_range_locked(r, h->lo, h->hi, 0, src, PROT_REARM);
    pthread_mutex_unlock(&g_slot_mu);
}
void nvn_dirty_unhold(const nvn_dirty_hold *h) {
    if (!h || !h->span || h->hi <= h->lo) return;
    pthread_mutex_lock(&g_slot_mu);
    range_t *r = (range_t *)h->span;
    if (atomic_load_explicit(&r->live, memory_order_acquire) && atomic_load_explicit(&r->born, memory_order_relaxed) == h->born && h->lo >= rb(r) && h->hi <= re(r))
        unhold_range_locked(r, h->lo, h->hi);
    pthread_mutex_unlock(&g_slot_mu);
}
void nvn_dirty_unhold_stats(uint64_t *calls, uint64_t *pages) {
    if (calls) *calls = atomic_load_explicit(&g_unhold_calls, memory_order_relaxed);
    if (pages) *pages = atomic_load_explicit(&g_unhold_pages, memory_order_relaxed);
}
// As nvn_dirty_protect, for the pages behind a placement sparse tile: a write to one of them moves nvn_dirty_sparse_writes, which nothing else moves, so its textures need no look at their tiles
// until one is written (the page table's walk per look is what this replaces; nvn_mtl.m sparse_look)
void nvn_dirty_protect_sparse(const void *addr, size_t len) { protect_span(addr, len, 1, NVN_WP_SPARSE); }
uint64_t nvn_dirty_sparse_writes(void) { return atomic_load(&g_sparse_writes); }
uint64_t nvn_dirty_now(void) { return atomic_load(&g_now); }
void nvn_dirty_tick(void) { atomic_fetch_add(&g_now, 1); }   // no page is stamped: what compares the clock with a kept value looks again
// As nvn_dirty_since, with the caller's last range kept in *span (rechecked, scanned again only if it no longer holds the span; a slot reused by another pool over the same memory
// holds it too, and a stamp older than that pool's registration then counts as written: born): a packaged texture keeps its handle (the scan over every range ran twice per texture lookup), and a sparse texture's page-table walk (hle_nvn.c vpt_walk) asks once per run of
// physical pages, which mostly lie in one pool, where find_span scans every registered range (about 4,300 in a Mario Kart World race)
// Zero-RMW pin-free seqlock clean-range fast path: range blocks (g_blk) are never freed and
// add_range / remove_range bracket all metadata changes inside g_range_epoch (odd while mutating,
// even when stable), while every gen[i] write goes through stamp_page (gen -> last_max -> wseq).
// Only _Atomic fields embedded directly in range_t are read (never dereferencing r->gen/state/etc.),
// so concurrent slot reuse or page-array reallocation is both memory-safe and TSan-clean.
static inline int clean_seqlock_try(range_t *r, uintptr_t a, uintptr_t end, uint64_t stamp, uint64_t *wseq_out) {
    if (!r) return 0;
    uint64_t ep0 = atomic_load_explicit(&g_range_epoch, memory_order_acquire);
    if (ep0 & 1u) return 0;
    if (!atomic_load_explicit(&r->live, memory_order_acquire)) return 0;
    uintptr_t base = rb(r), hi = re(r);
    if (a < base || end > hi) return 0;
    uint64_t s0 = atomic_load_explicit(&r->wseq, memory_order_acquire);
    uint64_t born = atomic_load_explicit(&r->born, memory_order_relaxed);
    uint64_t last = atomic_load_explicit(&r->last, memory_order_acquire);
    if (stamp < born || last > stamp) return 0;
    atomic_thread_fence(memory_order_acquire);
    if (atomic_load_explicit(&r->wseq, memory_order_relaxed) != s0) return 0;
    if (!atomic_load_explicit(&r->live, memory_order_relaxed)) return 0;
    if (atomic_load_explicit(&g_range_epoch, memory_order_relaxed) != ep0) return 0;
    if (wseq_out) *wseq_out = s0;
    return 1;
}
// Vectorized / relaxed-batch scan of page generations r->gen[p..q] for any page > stamp.
// On non-TSan ARM64, scans 8 x uint64_t (64 B = one Apple Silicon L1D cache line) per iteration using
// native unsigned vcgtq_u64 (CMHI.2D) + vorrq_u64 tree with early exit and explicit pointer increments,
// followed by a 4-page NEON step and scalar tail, ending with an acquire fence.
static inline int gen_span_dirty(const _Atomic uint64_t *gen, uintptr_t p, uintptr_t q, uint64_t stamp) {
    _Static_assert(sizeof(_Atomic uint64_t) == sizeof(uint64_t) && _Alignof(_Atomic uint64_t) == _Alignof(uint64_t),
                   "gen[] must have plain uint64_t layout for ARM64 single-copy atomic NEON loads");
    uintptr_t i = p;
#if defined(__aarch64__) && !DM_DIRTY_TSAN
    size_t n = (size_t)(q - p) + 1;
    if (n >= 4) {
        const uint64_t *gp = (const uint64_t *)&gen[p];
        const uint64x2_t vstamp = vdupq_n_u64(stamp);
        for (; n >= 8; n -= 8, gp += 8) {
            uint64x2_t a0 = vld1q_u64(gp);
            uint64x2_t a1 = vld1q_u64(gp + 2);
            uint64x2_t a2 = vld1q_u64(gp + 4);
            uint64x2_t a3 = vld1q_u64(gp + 6);
            uint64x2_t c01 = vorrq_u64(vcgtq_u64(a0, vstamp), vcgtq_u64(a1, vstamp));
            uint64x2_t c23 = vorrq_u64(vcgtq_u64(a2, vstamp), vcgtq_u64(a3, vstamp));
            if (__builtin_expect(vmaxvq_u32(vreinterpretq_u32_u64(vorrq_u64(c01, c23))) != 0, 0)) {
                atomic_thread_fence(memory_order_acquire);
                return 1;
            }
        }
        if (n >= 4) {
            uint64x2_t a0 = vld1q_u64(gp);
            uint64x2_t a1 = vld1q_u64(gp + 2);
            uint64x2_t c01 = vorrq_u64(vcgtq_u64(a0, vstamp), vcgtq_u64(a1, vstamp));
            if (__builtin_expect(vmaxvq_u32(vreinterpretq_u32_u64(c01)) != 0, 0)) {
                atomic_thread_fence(memory_order_acquire);
                return 1;
            }
            gp += 4;
        }
        i = (uintptr_t)(gp - (const uint64_t *)gen);
    }
#else
    for (; i + 3 <= q; i += 4) {
        uint64_t g0 = atomic_load_explicit(&gen[i], memory_order_relaxed);
        uint64_t g1 = atomic_load_explicit(&gen[i + 1], memory_order_relaxed);
        uint64_t g2 = atomic_load_explicit(&gen[i + 2], memory_order_relaxed);
        uint64_t g3 = atomic_load_explicit(&gen[i + 3], memory_order_relaxed);
        if (g0 > stamp || g1 > stamp || g2 > stamp || g3 > stamp) {
            atomic_thread_fence(memory_order_acquire);
            return 1;
        }
    }
#endif
    for (; i <= q; i++) {
        if (atomic_load_explicit(&gen[i], memory_order_relaxed) > stamp) {
            atomic_thread_fence(memory_order_acquire);
            return 1;
        }
    }
    atomic_thread_fence(memory_order_acquire);
    return 0;
}
static int range_dirty(range_t *r, uintptr_t lo, uintptr_t hi, uint64_t stamp) {
    if (stamp < atomic_load_explicit(&r->born, memory_order_relaxed)) return 1;   // checked before this pool was registered over the memory: what was written there in between left no generation (born)
    if (atomic_load_explicit(&r->last, memory_order_acquire) <= stamp) return 0;   // every gen[i] writer goes through stamp_page -> last_max
    uintptr_t base = rb(r), p = (lo - base) >> g_shift, q = (hi - 1 - base) >> g_shift;
    return gen_span_dirty(r->gen, p, q, stamp);   // The generation of the last write before upload is <= the stamp; any later write must be > the stamp
}
int nvn_dirty_since_cached(const void **span, const void *addr, size_t len, uint64_t stamp) {
    if (!len) return 0;
    const void *local_span = NULL;
    if (!span) span = &local_span;
    uintptr_t a = (uintptr_t)addr, end = a + len;
    if (end < a) return 1;
    range_t *cand = *span ? (range_t *)*span : find_span(a, len);
    if (clean_seqlock_try(cand, a, end, stamp, NULL)) {
        *span = cand;
        return 0;
    }
    range_t *r = pin_span(cand, a, len);
    if (r) {
        *span = r;
        int w = range_dirty(r, a, end, stamp);
        unpin(r);
        return w;
    }
    // No single range covers [a, end): step across adjacent registered ranges (e.g. a sparse texture mapped contiguously across physical pools).
    for (uintptr_t cur = a; cur < end; ) {
        r = pin_prefix(cur, end);
        if (!r) { *span = NULL; return 1; }   // When untracked, conservatively treat as dirty: better to upload more than to show stale content
        uintptr_t next = re(r);
        if (next > end) next = end;
        int w = range_dirty(r, cur, next, stamp);
        *span = r;
        unpin(r);
        if (w) return 1;
        cur = next;
    }
    return 0;
}
int nvn_dirty_since_span(const void *span, const void *addr, size_t len, uint64_t stamp) { return nvn_dirty_since_cached(&span, addr, len, stamp); }
// nvn_dirty_since_span answered from the range's largest write generation when it is not past the stamp (as nvn_dirty_since_last), and, when clean, the range's write sequence as it was
// before the pages were read: *wp the sequence (NULL when written, untracked or not answered clean), *w its value. While *wp reads w, nothing was written to the range since this answer:
// every generation store moves it after the store (stamp_page), so a store this look did not see moves it past w for good (each value is a fresh one of the clock), and so do the
// range's removal and its registration over other memory. A texture ID keeps the pair to skip its next look (nvn_mtl.m tex_by_id, DM_NVN_TEX_SEQ)
int nvn_dirty_since_seq(const void *span, const void *addr, size_t len, uint64_t stamp, const void **wp, uint64_t *w) {
    if (wp) *wp = NULL;
    if (w) *w = 0;
    if (!len) return 0;
    uintptr_t a = (uintptr_t)addr, end = a + len;
    if (end < a) return 1;
    range_t *cand = span ? (range_t *)span : find_span(a, len);
    uint64_t s = 0;
    if (clean_seqlock_try(cand, a, end, stamp, &s)) {
        if (wp) *wp = (const void *)&cand->wseq;
        if (w) *w = s;
        return 0;
    }
    range_t *r = pin_span(cand, a, len);
    if (!r) return 1;   // untracked: dirty, as nvn_dirty_since_cached
    s = atomic_load(&r->wseq);   // before the pages are read: a store they miss moves it after
    int wr = stamp < atomic_load_explicit(&r->born, memory_order_relaxed);   // (born, as nvn_dirty_since_cached)
    if (!wr && atomic_load(&r->last) > stamp) {
        uintptr_t p = (a - rb(r)) >> g_shift, q = (end - 1 - rb(r)) >> g_shift;
        wr = gen_span_dirty(r->gen, p, q, stamp);
    }
    if (!wr) { if (wp) *wp = (const void *)&r->wseq; if (w) *w = s; }   // the slot's memory stays for the run (range blocks are never freed)
    unpin(r);
    return wr;
}
// As nvn_dirty_since_cached, answered from the range's largest write generation (last) when nothing in the whole range was written after the stamp: a sparse texture's runs of physical
// memory (hle_nvn.c nvn_sparse_since_runs, nvn_mtl.m pkg_sparse_clean) mostly lie in pools the game does not write between two looks, and each run read every page's generation
int nvn_dirty_since_last(const void **span, const void *addr, size_t len, uint64_t stamp) {
    if (!len) return 0;
    const void *local_span = NULL;
    if (!span) span = &local_span;
    uintptr_t a = (uintptr_t)addr, end = a + len;
    if (end < a) return 1;
    range_t *cand = *span ? (range_t *)*span : find_span(a, len);
    if (clean_seqlock_try(cand, a, end, stamp, NULL)) {
        *span = cand;
        return 0;
    }
    range_t *r = pin_span(cand, a, len); *span = r;
    if (!r) return 1;   // untracked: dirty, as nvn_dirty_since_cached
    int w = stamp < atomic_load_explicit(&r->born, memory_order_relaxed);   // (born, as there)
    if (!w && atomic_load(&r->last) > stamp) {
        uintptr_t p = (a - rb(r)) >> g_shift, q = (end - 1 - rb(r)) >> g_shift;
        w = gen_span_dirty(r->gen, p, q, stamp);
    }
    unpin(r);
    return w;
}
int nvn_dirty_since(const void *addr, size_t len, uint64_t stamp) { return nvn_dirty_since_span(NULL, addr, len, stamp); }
// Whether a reader that needs the writes made up to `limit` must read the span again, given content read at `stamp` with its pages protected by then (pnow: the clock after that protect).
// A page counts if its first write since the protect came at or before limit, or if a write to it may have been hidden since pnow (pgen: protected again after a write by another upload,
// or changed while open), or if the span is untracked or the range was registered after the stamp (born). A page whose first write since is past limit, with nothing hidden, had no write
// up to limit: the writes made later in it reach a later reader. The packaged textures' coalesced re-uploads (nvn_mtl.m reup_needed)
static inline int gen_span_needed(const _Atomic uint64_t *gen, const _Atomic uint64_t *pgen,
                                  uintptr_t p, uintptr_t q, uint64_t stamp, uint64_t pnow, uint64_t limit) {
    uintptr_t i = p;
#if defined(__aarch64__) && !DM_DIRTY_TSAN
    size_t n = (size_t)(q - p) + 1;
    if (n >= 8) {
        const uint64_t *gp = (const uint64_t *)&gen[p];
        const uint64x2_t vstamp = vdupq_n_u64(stamp);
        for (; n >= 8; n -= 8, gp += 8, i += 8) {
            uint64x2_t a0 = vld1q_u64(gp);
            uint64x2_t a1 = vld1q_u64(gp + 2);
            uint64x2_t a2 = vld1q_u64(gp + 4);
            uint64x2_t a3 = vld1q_u64(gp + 6);
            uint64x2_t c01 = vorrq_u64(vcgtq_u64(a0, vstamp), vcgtq_u64(a1, vstamp));
            uint64x2_t c23 = vorrq_u64(vcgtq_u64(a2, vstamp), vcgtq_u64(a3, vstamp));
            if (__builtin_expect(vmaxvq_u32(vreinterpretq_u32_u64(vorrq_u64(c01, c23))) != 0, 0)) {
                for (uintptr_t k = 0; k < 8; k++) {
                    uint64_t g = atomic_load_explicit(&gen[i + k], memory_order_relaxed);
                    if (g > stamp && (g <= limit || atomic_load_explicit(&pgen[i + k], memory_order_relaxed) > pnow)) {
                        atomic_thread_fence(memory_order_acquire);
                        return 1;
                    }
                }
            }
        }
    }
#endif
    for (; i <= q; i++) {
        uint64_t g = atomic_load_explicit(&gen[i], memory_order_relaxed);
        if (g > stamp && (g <= limit || atomic_load_explicit(&pgen[i], memory_order_relaxed) > pnow)) {
            atomic_thread_fence(memory_order_acquire);
            return 1;
        }
    }
    atomic_thread_fence(memory_order_acquire);
    return 0;
}
int nvn_dirty_needed(const void *span, const void *addr, size_t len, uint64_t stamp, uint64_t pnow, uint64_t limit) {
    if (!len) return 0;
    uintptr_t a = (uintptr_t)addr, end = a + len;
    if (end < a || !pnow) return 1;
    range_t *cand = span ? (range_t *)span : find_span(a, len);
    if (clean_seqlock_try(cand, a, end, stamp, NULL)) return 0;
    range_t *r = pin_span(cand, a, len);
    if (!r) return 1;
    int w = stamp < atomic_load_explicit(&r->born, memory_order_relaxed);
    if (!w && atomic_load_explicit(&r->last, memory_order_acquire) > stamp) {
        uintptr_t base = rb(r), p = (a - base) >> g_shift, q = (end - 1 - base) >> g_shift;
        w = gen_span_needed(r->gen, r->pgen, p, q, stamp, pnow, limit);
    }
    unpin(r);
    return w;
}
// A page counts unless it holds a byte of an excepted range: a write the caller accounts for itself and judges any other write into those pages (none can be told from it by
// the page's generation). nvn_mtl.m's DM_NVN_REUPLOADS line counts with no exception
size_t nvn_dirty_since_except(const void *span, const void *addr, size_t len, uint64_t stamp, const uintptr_t (*ex)[2], int nex, uintptr_t *first) {
    if (!len) return 0;
    uintptr_t a = (uintptr_t)addr;
    if (a + len < a) return SIZE_MAX;
    range_t *r = pin_span((range_t *)span, a, len);
    if (!r) return SIZE_MAX;
    uintptr_t p = (a - rb(r)) >> g_shift, q = (a + len - 1 - rb(r)) >> g_shift; size_t n = 0; int before = stamp < atomic_load_explicit(&r->born, memory_order_relaxed);   // every page counts (born)
    if (!before && atomic_load_explicit(&r->last, memory_order_acquire) <= stamp) { unpin(r); return 0; }
    for (uintptr_t i = p; i <= q; i++) {
        if (!before && atomic_load(&r->gen[i]) <= stamp) continue;
        uintptr_t lo = rb(r) + (i << g_shift), hi = lo + g_pg; int mine = 0;
        if (ex && nex > 0) for (int k = 0; k < nex && !mine; k++) mine = ex[k][0] < ex[k][1] && ex[k][0] < hi && ex[k][1] > lo;
        if (mine) continue;
        if (!n++ && first) *first = lo < a ? a : lo;
    }
    unpin(r);
    return n;
}
void nvn_dirty_slot_stats(int *live, int *used_slots, uint64_t *adds_total) {
    int n = atomic_load(&g_nr), active = 0;
    for (int i = 0; i < n; i++) active += live_at(i) != 0;
    if (live) *live = active; if (used_slots) *used_slots = n; if (adds_total) *adds_total = atomic_load(&g_adds_total);
}
void nvn_dirty_fault_stats(uint64_t *calls, uint64_t *ns) {
    if (calls) *calls = atomic_load_explicit(&g_fault_calls, memory_order_relaxed);
    if (ns) {
        uint64_t tk = atomic_load_explicit(&g_fault_ticks, memory_order_relaxed);
#if defined(__aarch64__)
        uint64_t f = g_dirty_cntfrq ? g_dirty_cntfrq : 24000000ull;
        *ns = (tk / f) * 1000000000ull + ((tk % f) * 1000000000ull) / f;
#else
        *ns = ticks_to_ns(tk, g_tb.numer, g_tb.denom);
#endif
    }
}
int nvn_dirty_index_on(void) { return atomic_load(&g_idx_on); }
void nvn_dirty_stats(uint64_t *faults, uint64_t *preps) { if (faults) *faults = atomic_load(&g_faults); if (preps) *preps = atomic_load(&g_preps); }
void nvn_dirty_fault_by(uint64_t faults[NVN_WP_N], uint64_t prot_pages[NVN_WP_N]) {
    for (int i = 0; i < NVN_WP_N; i++) {
        if (faults) faults[i] = atomic_load_explicit(&g_fault_by[i], memory_order_relaxed);
        if (prot_pages) prot_pages[i] = atomic_load_explicit(&g_prot_by[i], memory_order_relaxed);
    }
}
void nvn_dirty_mp_stats(uint64_t *calls, uint64_t *pages, uint64_t *ns) {
    if (calls) *calls = atomic_load(&g_mp_calls); if (pages) *pages = atomic_load(&g_mp_pages);
    if (ns) *ns = ticks_to_ns(atomic_load(&g_mp_ticks), g_tb.numer, g_tb.denom);
}
