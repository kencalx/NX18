// Write-protect dirty-page tracking for guest memory (nvn_dirty.c)
#pragma once
#include <stddef.h>
#include <stdint.h>

void nvn_dirty_add_range(const void *mem, size_t size);           // Register a memory pool as a tracked range (the page-fault hook and the host pre-write hook are registered when the host loads)
void nvn_dirty_stat(int *live, int *peak, int *cap);                // number of registered memory pools, peak, tracking table capacity (for the memory readout line)
void nvn_dirty_remove_range(const void *mem);                     // Pool destruction: restore protected pages to writable and mark invalid
void nvn_dirty_open(const void *addr, size_t len);                 // Make the covered protected pages writable, not counted as written, and hold off protection until nvn_dirty_close: around making a zero-copy buffer the GPU writes through
void nvn_dirty_close(void);                                        // Protect them again; those whose bytes changed meanwhile count as written
void nvn_dirty_open_stats(uint64_t *opened, uint64_t *changed);    // Cumulative: pages nvn_dirty_open opened, and those of them that changed while open
int nvn_dirty_tracked(const void *addr, size_t len);
enum { NVN_WP_OTHER = 0, NVN_WP_PKG_UP = 1, NVN_WP_PKG_EDGE = 2, NVN_WP_FT = 3, NVN_WP_GWS = 4, NVN_WP_SPARSE = 5, NVN_WP_VC = 6, NVN_WP_U0 = 7, NVN_WP_N = 8 };
void nvn_dirty_protect(const void *addr, size_t len);              // Set the covered pages read-only
void nvn_dirty_protect_tag(const void *addr, size_t len, int src); // The same, tagging newly-protected pages with caller source src (NVN_WP_*)
typedef struct { const void *span; uint64_t born; uintptr_t lo, hi; } nvn_dirty_hold; // Refcounted protection lease on a single tracked range (safe across range removal/reuse via born)
int nvn_dirty_hold_protect(const void *addr, size_t len, int src, nvn_dirty_hold *out); // Protect and acquire one refcount hold; returns 1 if held (caller must pair with nvn_dirty_unhold), 0 if sticky fallback
void nvn_dirty_reprotect_held(const nvn_dirty_hold *h, int src);   // Re-arm read-only protection on an already-held span without incrementing its refcount
void nvn_dirty_unhold(const nvn_dirty_hold *h);                    // Release one refcount hold; batch-unprotects pages whose refcount hits 0 (and no overlapping range holds) without stamping
void nvn_dirty_unhold_stats(uint64_t *calls, uint64_t *pages);     // Cumulative: nvn_dirty_unhold calls that unprotected pages, and pages unprotected on release
void nvn_dirty_protect_sparse(const void *addr, size_t len);       // The same, for the pages behind a placement sparse tile: a later write to one moves nvn_dirty_sparse_writes
uint64_t nvn_dirty_sparse_writes(void);                            // Writes so far to pages protected that way
uint64_t nvn_dirty_u0_gen(void);                                     // Monotonic generation bumped when any NVN_WP_U0 page faults or is unprotected before a host write
int nvn_dirty_covers(const void *base, size_t len);                  // 1 when [base, base+len) is covered by registered guest dirty-tracking ranges
uint64_t nvn_dirty_now(void);                                      // Current generation: take the content's stamp before nvn_dirty_protect and before reading it
void nvn_dirty_tick(void);                                         // Move the clock with no write: caches that kept a value of it look again (nvn_mtl.m's deferred re-uploads)
int nvn_dirty_since(const void *addr, size_t len, uint64_t stamp); // Covered pages were written after the stamp -> 1
const void *nvn_dirty_span(const void *addr, size_t len);          // The tracked range holding the span (a handle to keep; NULL = untracked)
int nvn_dirty_since_cached(const void **span, const void *addr, size_t len, uint64_t stamp);   // nvn_dirty_since keeping the last range found in *span
int nvn_dirty_since_last(const void **span, const void *addr, size_t len, uint64_t stamp);   // nvn_dirty_since_cached, answered from the range's largest write generation when it is not past the stamp
int nvn_dirty_since_span(const void *span, const void *addr, size_t len, uint64_t stamp);   // nvn_dirty_since through a kept handle (rechecked, scanned again only if it no longer holds the span)
int nvn_dirty_since_seq(const void *span, const void *addr, size_t len, uint64_t stamp, const void **wp, uint64_t *w);   // nvn_dirty_since_span (with the range's last write first); when clean, the range's write sequence (*wp) and its value then (*w)
static inline int nvn_dirty_seq_same(const void *wp, uint64_t w) { return wp && __atomic_load_n((const uint64_t *)wp, __ATOMIC_ACQUIRE) == w; }   // nothing written to that range since nvn_dirty_since_seq answered clean
int nvn_dirty_needed(const void *span, const void *addr, size_t len, uint64_t stamp, uint64_t pnow, uint64_t limit);   // a page written since the stamp at or before limit, or one whose write time is lost since pnow (protected again by another upload): 1
// Pages of [addr, addr+len) written after the stamp that hold no byte of the ranges ex[0..nex) (a host write the caller accounts for): how many, the first one's address in *first
// (when not NULL); SIZE_MAX when the span is untracked
size_t nvn_dirty_since_except(const void *span, const void *addr, size_t len, uint64_t stamp, const uintptr_t (*ex)[2], int nex, uintptr_t *first);
void nvn_dirty_stats(uint64_t *faults, uint64_t *preps);           // Cumulative: number of page faults triggered by game writes, number of pages unprotected before host writes
void nvn_dirty_fault_by(uint64_t faults[NVN_WP_N], uint64_t prot_pages[NVN_WP_N]); // Cumulative WP faults and newly-protected pages by caller tag (NVN_WP_*)
void nvn_dirty_fault_stats(uint64_t *calls, uint64_t *ns);         // Cumulative: write faults the page-fault hook was called for (this module's or not) and the time spent in it, mprotect included
int nvn_dirty_index_on(void);                                      // 1 = the hooks find ranges through the address index (DM_NVN_DIRTY_INDEX, on by default from the first registration); 0 = they scan every range
void nvn_dirty_mp_stats(uint64_t *calls, uint64_t *pages, uint64_t *ns);   // Cumulative: this module's mprotect call count, pages covered, time spent
void nvn_dirty_slot_stats(int *live, int *used_slots, uint64_t *adds_total); // Currently live slots, slot table high-water mark, total number of registrations
