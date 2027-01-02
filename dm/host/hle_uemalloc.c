// Unreal Engine's allocator on a host malloc zone. Unreal Engine 4 / 5's FMallocBinned3 reserves 37 GB of address space for its pools (74 of 512 MB), which an iPhone cannot give (about
// 5 GB without the extended virtual addressing entitlement), and its pools are too uneven to shrink. The rewriter finds it in any main without a build ID (dm/tools/ue_malloc.py: its name
// string, getter, vtable, constructor and the constructor's one call), cuts the call, puts observation gate OBS_UE_MALLOC on it and names the vtable and its slot layout in the fixups table
// (UE_MALLOC_VT, UE_MALLOC_SLOT). At the gate the host puts this vtable in the object instead (x0 there: made by GCreateMalloc, or a bss object in nninitStartup). Every FMemory allocation
// reaches it through the object (FPlatformMemory::BaseAllocator returns it, and the thread-local storage allocator calls its Malloc / Free slots), and the guest's own trivial functions stay
// in the slots that do nothing. The slot of the name getter (GetDescriptiveName) names the layout:
// Unreal Engine 5 (Octopath Traveler 0; the getter at slot 22: the engine's FMalloc interface, measured from the vtable and the thread-local callbacks): 0-1 destructors, 2-5 FExec, 6 Malloc, 7 TryMalloc, 8 Realloc, 9 TryRealloc, 10 Free, 11 QuantizeSize, 12 GetAllocationSize, 13 Trim, 14 SetupTLSCachesOnCurrentThread,
// 15 ClearAndDisableTLSCachesOnCurrentThread, 16 InitializeStatsMetadata, 17 UpdateStats, 18 GetAllocatorStats, 19 DumpAllocatorStats, 20 IsInternallyThreadSafe, 21 ValidateHeap,
// 22 GetDescriptiveName, 23-25 OnMallocInitialized / OnPreFork / OnPostFork (the thread-local callbacks main+0x12e80 / main+0x12ec0 call +0x30 and +0x50).
// Unreal Engine 4.26 and 4.27 (DRAGON QUEST VII Reimagined, Pikmin 4, OCTOPATH TRAVELER II; the getter at slot 19) have one FExec slot and no fork callbacks: 0-1 destructors, 2 Exec, 3 Malloc, 4 TryMalloc, 5 Realloc, 6 TryRealloc, 7 Free, 8 QuantizeSize,
// 9 GetAllocationSize, 10 Trim, 11 SetupTLSCachesOnCurrentThread, 12 ClearAndDisableTLSCachesOnCurrentThread, 13 InitializeStatsMetadata, 14 UpdateStats, 15 GetAllocatorStats,
// 16 DumpAllocatorStats, 17 IsInternallyThreadSafe, 18 ValidateHeap, 19 GetDescriptiveName, 20 OnMallocInitialized (main+0x5e4c0e8: TryMalloc / TryRealloc call +0x18 / +0x28, GCreateMalloc
// calls +0x88 and +0xa0; Free is main+0x10, which reads the pool base as GetAllocationSize does). OCTOPATH TRAVELER II's vtable has no OnMallocInitialized, so the 21st word copied
// is the next vtable's offset to top, which nothing calls
// Hogwarts Legacy's UE 4.27 (the getter at slot 23, its name a UTF-8 string; upstream fb7c1a308) keeps slots 0-9 of the other 4.27 layout, then adds two slots whose defaults answer false
// (10, 11; the guest's own), then 12 Trim, 13 schedule a trim, 14 wait for the trim (main+0x57b3bc8, +0x12e4940, +0x4322a0), 15-16 the TLS cache setup and teardown, and 17-24
// InitializeStatsMetadata through OnMallocInitialized, the guest's own. The host has no trim task: all five do nothing, as Trim and the TLS calls do in the other layouts
// Unreal Engine 5.6 (FINAL FANTASY RESONANCE; the getter at slot 26) adds MallocZeroed / TryMallocZeroed after Free and two TLS cache calls after the setup, and two cached-memory queries at the end: 0-1 destructors,
// 2-5 FExec, 6 Malloc, 7 TryMalloc, 8 Realloc, 9 TryRealloc, 10 Free, 11 MallocZeroed, 12 TryMallocZeroed, 13 QuantizeSize, 14 GetAllocationSize, 15 Trim, 16 SetupTLSCachesOnCurrentThread,
// 17 MarkTLSCachesAsUsedOnCurrentThread, 18 MarkTLSCachesAsUnusedOnCurrentThread, 19 ClearAndDisableTLSCachesOnCurrentThread, 20 InitializeStatsMetadata, 21 UpdateStats, 22 GetAllocatorStats,
// 23 DumpAllocatorStats, 24 IsInternallyThreadSafe, 25 ValidateHeap, 26 GetDescriptiveName, 27-29 OnMallocInitialized / OnPreFork / OnPostFork, 30-31 the free cached memory sizes (main+0x67df800;
// the base FMalloc vtable main+0x67dff48 has 0 for the three pure slots 6 / 8 / 10, its 7 / 9 call +0x30 / +0x40, and its 11 and 12 are one function: +0x30, then memset). The zeroed slots
// keep the guest's function, which calls Malloc through the vtable
// Unreal Engine 3 (Batman: Arkham Knight, with a backported binned allocator) takes UE3's 32-bit sizes (DWORD Count / Alignment) and has no TryMalloc / TryRealloc: 0-1 destructors, 2 Exec,
// 3 QuantizeSize, 4 Malloc, 5 Realloc, 6 Free (call sites by vtable offset: 4 / 5 / 6 at 8090 / 8423 / 20308; malloc main+0xb2e3d0 calls +0x20 with alignment 16), 13 the TLS cache flush,
// 14 IsInternallyThreadSafe (1), 20 GetAllocationSize (stores a 32-bit size), 21 the TLS cache setup, 22 Trim (main+0x329a408). Its object is in the bss and its constructor is inlined into
// the GMalloc setup, which the cut skips (the game's patches.py). It has no Binned3 name to find, so it keeps a row of fixed addresses, which runs only on the main build it was found in (AGENTS.md)
#include "hle.h"
#include <malloc/malloc.h>
#include <mach/mach.h>
#include <os/lock.h>
#include <pthread.h>
#include <stdatomic.h>
#include <time.h>
#include "dm_line.h"   // DM_LINE (g_fast, g_ue_trim_gen, g_ue_trim_ns)
#ifdef DM_RPMALLOC
#include <errno.h>
#include <sys/mman.h>
#include <unistd.h>
#if defined(__APPLE__)
#include <TargetConditionals.h>
#endif
#include "rpmalloc.h"
#endif
#define dm_uemalloc_trim dm_uemalloc_trim_weak_decl_
#include "dm_gov.h"
#undef dm_uemalloc_trim

// Slot layouts: which slots the host fills and which do nothing (up to 6; 0 ends the list); the others keep the guest's own functions
enum { UE5, UE4_27, UE5_6, UE3, UE4_27_ASYNC_TRIM, UE4_24 };
// name: the slot of the name getter, which the rewriter reports (UE_MALLOC_SLOT); size32: the size arguments and results are 32-bit (UE3); try_malloc / try_realloc 0: no such slot
static const struct { int name, nslot, malloc_, try_malloc, realloc_, try_realloc, free_, quantize, get_size, trim, nothing[6]; bool size32; } k_lay[] = {
    [UE5] = { 22, 26, 6, 7, 8, 9, 10, 11, 12, 13, { 14, 15, 19 } },      // the TLS cache setup and teardown, DumpAllocatorStats
    [UE4_27] = { 19, 21, 3, 4, 5, 6, 7, 8, 9, 10, { 11, 12, 16 } },
    [UE5_6] = { 26, 32, 6, 7, 8, 9, 10, 13, 14, 15, { 16, 17, 18, 19, 23 } },   // the four TLS cache calls, DumpAllocatorStats
    [UE3] = { -1, 25, 4, 0, 5, 0, 6, 3, 20, 22, { 13, 21 }, true },   // the TLS cache flush and setup
    [UE4_27_ASYNC_TRIM] = { 23, 25, 3, 4, 5, 6, 7, 8, 9, 12, { 13, 14, 15, 16 } },   // schedule and wait for a trim, the TLS cache setup and teardown
    [UE4_24] = { 17, 19, 3, 0, 4, 0, 5, 6, 7, 8, { 9, 10, 14 } },   // UE 4.18 / 4.24 (no TryMalloc / TryRealloc; 19 slots preserving OnMallocInitialized at slot 18)
};
static const struct { const char *build, *what; int layout; uint64_t obj, vtable, cut; uint32_t cut_insn; } k_ue[] = {   // cut_insn: the instruction the cut leaves
    // Batman: Arkham Knight 1.0.5: the allocator object (main+0x51818c0, bss), its vtable (main+0x329a408, 25 slots), the cut (main+0x192ec14: a branch past the inlined constructor)
    { "feae83dc9e9fb34c77d0a62f1fa9ae9f", "Batman: Arkham Knight 1.0.5", UE3, 0x51818c0, 0x329a408, 0x192ec14, 0x140004a4 },
};
enum { NSLOT = 32 };

typedef union { malloc_zone_t *g_zone; char pad[128]; } ue_zone_line_t;
_Static_assert(sizeof(ue_zone_line_t) == 128, "ue_zone_line_t must fill a 128 B cache line");
_Alignas(128) static ue_zone_line_t g_zone_line_ __attribute__((aligned(128), used));
#define g_zone (g_zone_line_.g_zone)
DM_LINE(_Atomic int64_t, g_used);   // bytes in use (usable sizes)
#define g_used (g_used_line_.g_used)
DM_LINE(_Atomic int64_t, g_peak);   // high-water mark, for the [mem] line (one per 256 MB of new peak)
#define g_peak (g_peak_line_.g_peak)
static void used(int64_t d) {
    int64_t prev = atomic_fetch_add_explicit(&g_used, d, memory_order_relaxed);
    int64_t after = (int64_t)((uint64_t)prev + (uint64_t)d), peak = atomic_load_explicit(&g_peak, memory_order_relaxed);
    if (__builtin_expect(after > peak, 0)) {
        while (after > peak && !atomic_compare_exchange_weak_explicit(&g_peak, &peak, after, memory_order_relaxed, memory_order_relaxed)) {}
        if (after > peak && after >> 28 != peak >> 28) LOG("[mem] Unreal heap (host malloc zone) up to %.2f GB in use", after / 1073741824.0);
    }
}
// Every FMemory allocation and free comes through here, from every Unreal thread, so its bookkeeping is per thread (DM_UE_HEAP_FAST, on by default; =0: as before, the shared
// counters and ring and malloc_size on every call). FINAL FANTASY RESONANCE's CPU rose 66 -> 79% of a core across the builds that added the freed-block ring: each call did a
// fetch_add, a load and a CAS on the two shared counters' cache line, malloc_size (a search of the registered zones) once or twice, and a fetch_add on the ring's shared index.
// With the switch: the zone's own size call (the block is this zone's), the used bytes kept per thread and added to the shared counters each 1 MiB of change (the [mem] line's
// 256 MB steps and the out-of-memory reports stay; a thread's pending change shows within 1 MiB), and the freed-block ring per thread (LATE_T blocks, with their sizes, so the
// block pushed out needs no size call), which a thread's exit gives back (ue_tls_exit). The SMT V read of a block just freed is the freeing thread's own (release), which other
// threads' frees no longer push out
enum { FREED_CLASSES = 12, FREED_SLOTS = 1080, USED_BATCH = 1 << 20 };
static const struct { uint16_t off, mask; } k_freed_ring[FREED_CLASSES] = {
    {    0, 511 },   // <= 16 B   (8 KiB)
    {  512, 255 },   // <= 32 B   (8 KiB)
    {  768, 127 },   // <= 64 B   (8 KiB)
    {  896,  63 },   // <= 128 B  (8 KiB)
    {  960,  31 },   // <= 256 B  (8 KiB)
    {  992,  15 },   // <= 512 B  (8 KiB)
    { 1008,  15 },   // <= 1 KiB  (16 KiB)
    { 1024,  15 },   // <= 2 KiB  (32 KiB)
    { 1040,  15 },   // <= 4 KiB  (64 KiB)
    { 1056,   7 },   // <= 8 KiB  (64 KiB)
    { 1064,   7 },   // <= 16 KiB (128 KiB)
    { 1072,   7 },   // <= 32 KiB (256 KiB)
};
typedef struct ue_tls_s {
    int64_t d;   // Strictly single-writer (owner thread only): zero atomic RMW on every FMemory alloc/free
    _Atomic uint32_t trim_gen;
    uint32_t next[FREED_CLASSES];
    struct { void *p; size_t n; } late[FREED_SLOTS];
    os_unfair_lock lock;
    malloc_zone_t *zone;
    int registered;
    struct ue_tls_s *prev;
    struct ue_tls_s *next_tls;
} ue_tls_t;
typedef union {
    struct {
        os_unfair_lock mu;
        ue_tls_t *head;
    } v;
    char pad[128];
} ue_tls_reg_line_t;
_Static_assert(sizeof(ue_tls_reg_line_t) == 128, "ue_tls_reg_line_t must fill a 128 B cache line");
_Alignas(128) static ue_tls_reg_line_t g_ue_tls_reg_line_ __attribute__((aligned(128), used)) = {
    .v = { .mu = OS_UNFAIR_LOCK_INIT, .head = NULL }
};
static unsigned freed_class(size_t n) {
    if (n <= 16) return 0;
    return (unsigned)(sizeof(unsigned) * 8 - 4 - (size_t)__builtin_clz((unsigned)(n - 1)));
}
DM_LINE(int, g_fast);   // set by zone_ready before guest code runs
#define g_fast (g_fast_line_.g_fast)
#ifdef DM_RPMALLOC
// Hybrid rpmalloc v1.4.5 fast-path (DM_UE_RPMALLOC, on by default when g_fast is active; =0 disables):
// - Small/medium allocations (n <= 28 KiB, alignment <= 4 KiB) come from rpmalloc's 64 KiB spans (128 B span header => (ptr & 0xFFFF) != 0 ALWAYS).
// - Large or > 4 KiB aligned allocations come from g_zone without forced 64 KiB padding below 64 KiB.
// - Ownership is tracked via custom memory_map/memory_unmap callbacks in a lock-free 2-level 64 KiB span bitmap
//   (48-bit VA => 32-bit span index = 16-bit dir x 16-bit 8 KiB leaf), so foreign/libc/stack/BSS pointers never dereference span headers.
enum {
    UE_RP_MAX = 28672,
    UE_RP_MAX_ALIGN = 4096,
    RP_SPAN_SIZE = 65536u,
    RP_SPAN_SHIFT = 16u,
    RP_DIR_LEN = 65536u,
    RP_LEAF_WORDS = 1024u,
};
DM_LINE(int, g_rp_on);
#define g_rp_on (g_rp_on_line_.g_rp_on)
static _Atomic int g_rp_inited;
static _Atomic uint32_t g_rp_flush_gen;
static _Atomic(_Atomic uint64_t *) g_rp_span_dir[RP_DIR_LEN];
static size_t g_rp_page_size;
static _Thread_local int t_rp_inited;
static _Thread_local uint32_t t_rp_flush_gen;

static int rp_span_mark_range(uintptr_t base, size_t size, int set) {
    if (size < RP_SPAN_SIZE) return 1;
    uintptr_t start = base >> RP_SPAN_SHIFT;
    size_t count = size >> RP_SPAN_SHIFT;
    for (size_t i = 0; i < count; i++) {
        uintptr_t span = start + i;
        if (span >= ((uintptr_t)1u << 32)) continue;
        size_t d1 = (size_t)(span >> 16);
        size_t word_idx = (size_t)((span >> 6) & (RP_LEAF_WORDS - 1u));
        uint64_t bit = (uint64_t)1u << (span & 63u);
        _Atomic uint64_t *leaf = atomic_load_explicit(&g_rp_span_dir[d1], memory_order_acquire);
        if (!leaf) {
            if (!set) continue;
            _Atomic uint64_t *fresh = calloc(RP_LEAF_WORDS, sizeof(*fresh));
            if (!fresh) {
                if (i > 0) rp_span_mark_range(base, i << RP_SPAN_SHIFT, 0);
                return 0;
            }
            _Atomic uint64_t *expected = NULL;
            if (!atomic_compare_exchange_strong_explicit(&g_rp_span_dir[d1], &expected, fresh,
                                                         memory_order_release, memory_order_acquire)) {
                free(fresh);
                leaf = expected;
            } else {
                leaf = fresh;
            }
        }
        if (set) atomic_fetch_or_explicit(&leaf[word_idx], bit, memory_order_release);
        else     atomic_fetch_and_explicit(&leaf[word_idx], ~bit, memory_order_release);
    }
    return 1;
}

static void *rp_mem_map(size_t size, size_t *offset) {
    size_t gran = g_rp_page_size;
    size_t padding = (size >= RP_SPAN_SIZE && RP_SPAN_SIZE > gran) ? RP_SPAN_SIZE : 0;
    int flags = MAP_PRIVATE | MAP_ANON;
#if defined(__APPLE__) && !TARGET_OS_IPHONE && !TARGET_OS_SIMULATOR
    int fd = (int)VM_MAKE_TAG(240U);
#else
    int fd = -1;
#endif
    void *raw = mmap(NULL, size + padding, PROT_READ | PROT_WRITE, flags, fd, 0);
    if (raw == MAP_FAILED || !raw) return NULL;
    void *ptr = raw;
    if (padding) {
        size_t final_padding = padding - ((uintptr_t)raw & (RP_SPAN_SIZE - 1u));
        ptr = (void *)((uintptr_t)raw + final_padding);
        *offset = final_padding >> 3;
    } else {
        *offset = 0;
    }
    if (size >= RP_SPAN_SIZE) {
        if (!rp_span_mark_range((uintptr_t)ptr, size, 1)) {
            munmap(raw, size + padding);
            return NULL;
        }
    }
    return ptr;
}

static void rp_mem_unmap(void *address, size_t size, size_t offset, size_t release) {
    if (release) {
        if (release >= RP_SPAN_SIZE) rp_span_mark_range((uintptr_t)address, release, 0);
        size_t gran = g_rp_page_size;
        if (offset) {
            address = (void *)((uintptr_t)address - (offset << 3));
            if (release >= RP_SPAN_SIZE && RP_SPAN_SIZE > gran) release += RP_SPAN_SIZE;
        }
        munmap(address, release);
    } else {
#if defined(MADV_FREE_REUSABLE)
        int ret;
        while ((ret = madvise(address, size, MADV_FREE_REUSABLE)) == -1 && errno == EAGAIN) errno = 0;
#else
        madvise(address, size, MADV_DONTNEED);
#endif
    }
}

static void rp_global_init(void) {
    long ps = sysconf(_SC_PAGESIZE);
    g_rp_page_size = ps > 0 ? (size_t)ps : 16384u;
    rpmalloc_config_t cfg;
    memset(&cfg, 0, sizeof cfg);
    cfg.memory_map = rp_mem_map;
    cfg.memory_unmap = rp_mem_unmap;
#if defined(__APPLE__) && TARGET_OS_IPHONE
    cfg.span_map_count = 16;   // 1 MiB virtual chunks on iOS (vs 4 MiB default)
#endif
    if (rpmalloc_initialize_config(&cfg) == 0) atomic_store_explicit(&g_rp_inited, 1, memory_order_release);
}
static inline void rp_thread_ensure(void) {
    if (__builtin_expect(!t_rp_inited, 0)) {
        rpmalloc_thread_initialize();
        t_rp_flush_gen = atomic_load_explicit(&g_rp_flush_gen, memory_order_acquire);
        t_rp_inited = 1;
    }
}
static void rp_tls_maybe_flush(void) {
    if (!g_rp_on) return;
    uint32_t fg = atomic_load_explicit(&g_rp_flush_gen, memory_order_acquire);
    if (t_rp_flush_gen != fg) {
        t_rp_flush_gen = fg;
        if (t_rp_inited) {
            rpmalloc_thread_finalize(1);
            t_rp_inited = 0;
        }
    }
}
static inline int is_rp_ptr(const void *p) {
    if (!g_rp_on || !p) return 0;
    uintptr_t addr = (uintptr_t)p;
    if ((addr & (RP_SPAN_SIZE - 1u)) == 0) return 0;
    uintptr_t span = addr >> RP_SPAN_SHIFT;
    if (__builtin_expect(span >= ((uintptr_t)1u << 32), 0)) return 0;
    _Atomic uint64_t *leaf = atomic_load_explicit(&g_rp_span_dir[span >> 16], memory_order_acquire);
    if (__builtin_expect(!leaf, 0)) return 0;
    uint64_t word = atomic_load_explicit(&leaf[(span >> 6) & (RP_LEAF_WORDS - 1u)], memory_order_acquire);
    return (int)((word >> (span & 63u)) & 1u);
}
#endif
DM_LINE(_Atomic uint32_t, g_ue_trim_gen);
#define g_ue_trim_gen (g_ue_trim_gen_line_.g_ue_trim_gen)
DM_LINE(_Atomic uint64_t, g_ue_trim_ns);
#define g_ue_trim_ns (g_ue_trim_ns_line_.g_ue_trim_ns)
static pthread_key_t g_ue_key;
static _Thread_local ue_tls_t *t_ue_tls;
static size_t sz(const void *p) {
#ifdef DM_RPMALLOC
    if (is_rp_ptr(p)) return rpmalloc_usable_size((void *)p);
#endif
    return g_fast ? g_zone->size(g_zone, p) : malloc_size(p);
}
static inline void free_block(malloc_zone_t *z, void *p) {
#ifdef DM_RPMALLOC
    // rpfree() handles foreign-thread frees lock-free via span->free_list_deferred without a caller heap_t;
    // never call rp_thread_ensure() here so governor/GCD threads trimming UE rings do not leak a heap_t.
    if (is_rp_ptr(p)) { rpfree(p); return; }
#endif
    if (z) malloc_zone_free(z, p);
}
static void ue_tls_reg_add(ue_tls_t *s) {
    os_unfair_lock_lock(&g_ue_tls_reg_line_.v.mu);
    s->prev = NULL;
    s->next_tls = g_ue_tls_reg_line_.v.head;
    if (g_ue_tls_reg_line_.v.head) g_ue_tls_reg_line_.v.head->prev = s;
    g_ue_tls_reg_line_.v.head = s;
    s->registered = 1;
    os_unfair_lock_unlock(&g_ue_tls_reg_line_.v.mu);
}
static void ue_tls_reg_del(ue_tls_t *s) {
    os_unfair_lock_lock(&g_ue_tls_reg_line_.v.mu);
    if (s->registered) {
        if (s->prev) s->prev->next_tls = s->next_tls;
        else g_ue_tls_reg_line_.v.head = s->next_tls;
        if (s->next_tls) s->next_tls->prev = s->prev;
        s->prev = s->next_tls = NULL;
        s->registered = 0;
    }
    os_unfair_lock_unlock(&g_ue_tls_reg_line_.v.mu);
}
static void ue_tls_trim_large(ue_tls_t *s, uint32_t gen) {
    os_unfair_lock_lock(&s->lock);
    malloc_zone_t *z = g_zone;
    if (!z || s->zone != z) {
        atomic_store_explicit(&s->trim_gen, gen, memory_order_release);
        os_unfair_lock_unlock(&s->lock);
        return;
    }
    atomic_store_explicit(&s->trim_gen, gen, memory_order_release);
    int64_t freed_bytes = 0;
    // SMT V safety: ONLY drain large quarantined classes c = 6..11 (>= 1 KiB, slots 1008..1079); NEVER touch small classes c = 0..5 (<= 512 B, slots 0..1007).
    for (int i = k_freed_ring[6].off; i < FREED_SLOTS; i++) {
        void *p = s->late[i].p;
        if (p) {
            size_t n = s->late[i].n;
            s->late[i].p = NULL;
            s->late[i].n = 0;
            freed_bytes += (int64_t)n;
            free_block(z, p);
        }
    }
    os_unfair_lock_unlock(&s->lock);
    // Adjust global g_used solely for blocks trimmed here; leave owner-thread s->d untouched (single-writer).
    if (freed_bytes) used(-freed_bytes);
}
static void ue_tls_give_back(ue_tls_t *s) {   // the held blocks to the zone and the pending count to the shared one
    if (!s) return;
    if (t_ue_tls == NULL) ue_tls_reg_del(s);
    os_unfair_lock_lock(&s->lock);
    malloc_zone_t *z = g_zone;
    int64_t freed_bytes = 0;
    for (int i = 0; i < FREED_SLOTS; i++) if (s->late[i].p) {
        freed_bytes += (int64_t)s->late[i].n;
        if (z && s->zone == z) free_block(z, s->late[i].p);
        s->late[i].p = NULL;
        s->late[i].n = 0;
    }
    os_unfair_lock_unlock(&s->lock);
    int64_t pending = s->d - freed_bytes;
    s->d = 0;
    if (pending) used(pending);
}
static void ue_tls_exit(void *p) {
    t_ue_tls = NULL;
    ue_tls_give_back(p);
    free(p);
#ifdef DM_RPMALLOC
    if (t_rp_inited) {
        rpmalloc_thread_finalize(1);
        t_rp_inited = 0;
    }
#endif
}
static ue_tls_t *ue_tls(void) {
    if (__builtin_expect(t_ue_tls != NULL, 1)) return t_ue_tls;
    ue_tls_t *s = pthread_getspecific(g_ue_key);
    if (__builtin_expect(!s, 0)) {
        s = calloc(1, sizeof *s); if (!s) die("Unreal heap: no memory for a thread's state");
        s->lock = OS_UNFAIR_LOCK_INIT;
        s->zone = g_zone;
        s->d = 0;
        atomic_init(&s->trim_gen, atomic_load_explicit(&g_ue_trim_gen, memory_order_relaxed));
#ifndef DM_TEST_UE_NO_EXIT_FLUSH
        if (pthread_setspecific(g_ue_key, s) == 0) ue_tls_reg_add(s);
#endif
    }
    t_ue_tls = s;
    return s;
}
static inline void used_fast(int64_t d) {
    ue_tls_t *s = ue_tls();
    int64_t cur = s->d + d;
    if (__builtin_expect(cur >= USED_BATCH || cur <= -USED_BATCH, 0)) {
        s->d = 0;
        used(cur);
    } else {
        s->d = cur;
    }
}
static void count(int64_t d) { if (g_fast) used_fast(d); else used(d); }
static int64_t used_now(void) {
    if (g_fast) {
        ue_tls_t *s = ue_tls();
        int64_t batch = s->d;
        s->d = 0;
        if (batch) used(batch);
    }
    return atomic_load_explicit(&g_used, memory_order_relaxed);
}   // with this thread's pending change
// The zone is made (fill) or a test set it: the switch, and the key of the per-thread state
static void zone_ready(void) {
    const char *e = getenv("DM_UE_HEAP_FAST");
    g_fast = !e || atoi(e) != 0;
    if (g_fast && pthread_key_create(&g_ue_key, ue_tls_exit)) g_fast = 0;
#ifdef DM_RPMALLOC
    const char *rpe = getenv("DM_UE_RPMALLOC");
    int want_rp = g_fast && (!rpe || atoi(rpe) != 0);
    if (want_rp) {
        static pthread_once_t rp_once = PTHREAD_ONCE_INIT;
        pthread_once(&rp_once, rp_global_init);
        g_rp_on = atomic_load_explicit(&g_rp_inited, memory_order_acquire);
        if (g_rp_on) rp_thread_ensure();
    } else {
        g_rp_on = 0;
    }
#endif
}
// Unreal's virtual allocator provides a 64 KiB-aligned base for span-sized blocks. Wwise masks an
// interior pointer to that boundary to find its header, even though it requests only 4 KiB alignment.
static size_t align_of(size_t n, uint32_t a) {
    size_t minimum = n >= 0x10000 ? 0x10000 : 16;
    size_t align = a > minimum ? (size_t)a : minimum;
    if (align & (align - 1)) {
        if (align > ((size_t)1 << 30)) return (size_t)1 << 30;
        align = (size_t)1 << (64 - __builtin_clzll((uint64_t)(align - 1)));
    }
    return align;
}
static void *alloc(size_t n, uint32_t a) {
    if (!g_zone) return NULL;
    if (g_fast) {
        ue_tls_t *s = ue_tls();
        if (__builtin_expect(s->zone != g_zone, 0)) { os_unfair_lock_lock(&s->lock); s->zone = g_zone; os_unfair_lock_unlock(&s->lock); }
        uint32_t tg = atomic_load_explicit(&g_ue_trim_gen, memory_order_acquire);
        if (__builtin_expect(atomic_load_explicit(&s->trim_gen, memory_order_relaxed) != tg, 0)) ue_tls_trim_large(s, tg);
#ifdef DM_RPMALLOC
        if (__builtin_expect(t_rp_inited && t_rp_flush_gen != atomic_load_explicit(&g_rp_flush_gen, memory_order_relaxed), 0)) rp_tls_maybe_flush();
#endif
    }
    size_t alignment = align_of(n, a);
#ifdef DM_RPMALLOC
    if (g_rp_on && n <= UE_RP_MAX && alignment <= UE_RP_MAX_ALIGN && (alignment <= 16 || n + alignment <= UE_RP_MAX)) {
        rp_thread_ensure();
        size_t req = n ? n : 1;
        void *p = alignment <= 16 ? rpmalloc(req) : rpaligned_alloc(alignment, req);
        if (__builtin_expect(p != NULL, 1)) {
            if (__builtin_expect(((uintptr_t)p & 0xFFFFu) != 0, 1)) {
                count((int64_t)rpmalloc_usable_size(p));
                return p;
            }
            rpfree(p);
        }
    }
#endif
    void *p = alignment == 16 ? malloc_zone_malloc(g_zone, n ? n : 1) : malloc_zone_memalign(g_zone, alignment, n ? n : 1);
    if (p) count((int64_t)(g_fast ? g_zone->size(g_zone, p) : malloc_size(p)));
    return p;
}
// Freed small blocks keep their contents for a while (the last LATE_N frees of blocks up to LATE_MAX bytes go to the zone only when later frees push them out). Unreal's
// FMallocBinned3 leaves a freed small block as it was until the block is handed out again, and the zone zeroes it at once, so a game that reads a block just after freeing it worked
// on the Switch and read zeros here. SHIN MEGAMI TENSEI V: Vengeance's battle tasks (BattleActionTaskFactory's AddPoolTaskListInner, main+0xe704f8): it appends the new task to its
// wait group's list in place, then TMap::Add(Key, *Found) with that reference into the map's own elements; when Add needs a new slot the elements are reallocated and the value is
// copied from the freed block, so the group's list read as empty, the waiting task (the attack's battle message) never started, and every landed hit or escape left the battle
// waiting forever (upstream issues #1034 and #2345). Binned3's small blocks end at 64 KiB; larger ones are the OS's on the Switch too and are freed at once. At most LATE_N x LATE_MAX
// (8 MiB) is held, in practice a few KiB
enum { LATE_N = 256, LATE_MAX = 32768 };
static void *_Atomic g_late[LATE_N];
DM_LINE(_Atomic unsigned, g_late_i);
#define g_late_i (g_late_i_line_.g_late_i)
static void release_n(void *p, size_t n) {   // n: p's size (sz)
    if (g_fast) {
        ue_tls_t *s = ue_tls();
        if (__builtin_expect(s->zone != g_zone, 0)) { os_unfair_lock_lock(&s->lock); s->zone = g_zone; os_unfair_lock_unlock(&s->lock); }
        uint32_t tg = atomic_load_explicit(&g_ue_trim_gen, memory_order_acquire);
        if (__builtin_expect(atomic_load_explicit(&s->trim_gen, memory_order_relaxed) != tg, 0)) ue_tls_trim_large(s, tg);
#ifdef DM_RPMALLOC
        if (__builtin_expect(t_rp_inited && t_rp_flush_gen != atomic_load_explicit(&g_rp_flush_gen, memory_order_relaxed), 0)) rp_tls_maybe_flush();
#endif
        if (n <= LATE_MAX) {
            unsigned c = freed_class(n);
            unsigned i = k_freed_ring[c].off + (s->next[c]++ & k_freed_ring[c].mask);
            void *q; size_t qn;
            if (c >= 6u) {
                os_unfair_lock_lock(&s->lock);
                q = s->late[i].p; qn = s->late[i].n;
                s->late[i].p = p; s->late[i].n = n;
                os_unfair_lock_unlock(&s->lock);
            } else {
                q = s->late[i].p; qn = s->late[i].n;
                s->late[i].p = p; s->late[i].n = n;
            }
            if (!q) return;
            p = q; n = qn;
        }
        used_fast(-(int64_t)n); free_block(g_zone, p);
        return;
    }
    if (n <= LATE_MAX) {
        p = atomic_exchange(&g_late[atomic_fetch_add(&g_late_i, 1) % LATE_N], p);
        if (!p) return;
        n = malloc_size(p);
    }
    used(-(int64_t)n); malloc_zone_free(g_zone, p);
}
static void release(void *p) { if (!p || !g_zone) return; size_t n = sz(p); if (!n) return; release_n(p, n); }
void dm_uemalloc_trim(int level);
void dm_uemalloc_trim(int level) {
    if (!g_zone || level <= 0) return;
    atomic_store_explicit(&g_ue_trim_ns, clock_gettime_nsec_np(CLOCK_UPTIME_RAW), memory_order_relaxed);
#ifdef DM_RPMALLOC
    uint32_t rp_fg = 0;
    if (g_rp_on && level >= 2) {
        rp_fg = atomic_fetch_add_explicit(&g_rp_flush_gen, 1u, memory_order_acq_rel) + 1u;
    }
#endif
    uint32_t gen = atomic_fetch_add_explicit(&g_ue_trim_gen, 1u, memory_order_release) + 1u;
    if (g_fast) {
        // Immediately drain large quarantined classes c = 6..11 (>= 1 KiB) across all registered live threads matching g_zone
        // BEFORE malloc_zone_pressure_relief, while leaving small classes c = 0..5 (<= 512 B) strictly untouched (SMT V safety).
        os_unfair_lock_lock(&g_ue_tls_reg_line_.v.mu);
        for (ue_tls_t *s = g_ue_tls_reg_line_.v.head; s; s = s->next_tls) {
            if (s->zone == g_zone) ue_tls_trim_large(s, gen);
        }
        os_unfair_lock_unlock(&g_ue_tls_reg_line_.v.mu);
        if (t_ue_tls && !t_ue_tls->registered && t_ue_tls->zone == g_zone) ue_tls_trim_large(t_ue_tls, gen);
    } else {
        for (int i = 0; i < LATE_N; i++) {
            void *p = atomic_exchange_explicit(&g_late[i], NULL, memory_order_acq_rel);
            if (!p) continue;
            size_t n = malloc_size(p);
            if (n > 512) {
                used(-(int64_t)n);
                malloc_zone_free(g_zone, p);
            } else {
                // SMT V safety: keep <= 512 B blocks quarantined.
                void *expected = NULL;
                if (!atomic_compare_exchange_strong_explicit(&g_late[i], &expected, p, memory_order_acq_rel, memory_order_relaxed)) {
                    void *evicted = atomic_exchange_explicit(&g_late[atomic_fetch_add_explicit(&g_late_i, 1, memory_order_relaxed) % LATE_N], p, memory_order_acq_rel);
                    if (evicted) {
                        size_t en = malloc_size(evicted);
                        used(-(int64_t)en);
                        malloc_zone_free(g_zone, evicted);
                    }
                }
            }
        }
    }
    malloc_zone_pressure_relief(g_zone, 0);
#ifdef DM_RPMALLOC
    if (g_rp_on && level >= 2 && t_rp_inited) {
        t_rp_flush_gen = rp_fg;
        rpmalloc_thread_finalize(1);
        t_rp_inited = 0;
    }
#endif
}
static void late_flush(void) {   // tests: give every held block to the zone (with the switch, the calling thread's)
    if (g_fast) { ue_tls_give_back(ue_tls()); return; }
    for (int i = 0; i < LATE_N; i++) { void *p = atomic_exchange(&g_late[i], NULL); if (p) { used(-(int64_t)malloc_size(p)); malloc_zone_free(g_zone, p); } }
}
static void *realloc_aligned(void *p, size_t n, uint32_t a) {
    if (!p) return alloc(n, a);
    if (!n) { release(p); return NULL; }
    // A small block is moved by hand, so the old one is released as above and keeps its contents: a block that still holds the new size at its boundary stays where it is
    // (unless it would be more than half empty), as Binned3's realloc keeps a block whose bin holds the new size
    size_t have = sz(p);
#ifdef DM_RPMALLOC
    if (is_rp_ptr(p) || have <= LATE_MAX) {
#else
    if (have <= LATE_MAX) {
#endif
        size_t alignment = align_of(n, a);
        if (n <= have && n * 2 >= have && !((uintptr_t)p & (alignment - 1))) return p;
        void *r = alloc(n, a); if (!r) return NULL;
        memcpy(r, p, have < n ? have : n);
        if (g_fast) release_n(p, have); else release(p);
        return r;
    }
    // The zone's realloc first: it grows in place and gives back what a shrink leaves, and an in-place block keeps its boundary. Only a block it leaves off the boundary is copied
    size_t old = g_fast ? have : malloc_size(p), alignment = align_of(n, a);
    void *q = malloc_zone_realloc(g_zone, p, n); if (!q) return NULL;
    size_t qsz = g_fast ? g_zone->size(g_zone, q) : malloc_size(q);
    count((int64_t)qsz - (int64_t)old);
    if (!((uintptr_t)q & (alignment - 1))) return q;
    void *r = alloc(n, a);
    if (!r) {
        if (q == p) return NULL;   // resized in place: the caller's pointer still holds its contents
        die("Unreal heap: out of memory aligning a moved block (%zu bytes, alignment %zu, %.2f GB in use)", n, alignment, atomic_load(&g_used) / 1073741824.0);   // the caller's pointer is gone, so NULL would leave it dangling
    }
    memcpy(r, q, old < n ? old : n);
    count(-(int64_t)qsz);
    malloc_zone_free(g_zone, q);
    return r;
}

static void *m_Malloc(void *self, size_t n, uint32_t a) {
    (void)self; void *p = alloc(n, a);
    if (!p) die("Unreal heap: out of memory (%zu bytes, alignment %u, %.2f GB in use)", n, a, atomic_load(&g_used) / 1073741824.0);
    return p;
}
static void *m_TryMalloc(void *self, size_t n, uint32_t a) { (void)self; return alloc(n, a); }
static void *m_Realloc(void *self, void *p, size_t n, uint32_t a) {
    (void)self; void *q = realloc_aligned(p, n, a);
    if (!q && n) die("Unreal heap: out of memory in Realloc (%zu bytes, alignment %u, %.2f GB in use)", n, a, atomic_load(&g_used) / 1073741824.0);
    return q;
}
static void *m_TryRealloc(void *self, void *p, size_t n, uint32_t a) { (void)self; return realloc_aligned(p, n, a); }
static void m_Free(void *self, void *p) { (void)self; release(p); }
static size_t m_QuantizeSize(void *self, size_t n, uint32_t a) { (void)self; (void)a; return malloc_good_size(n); }
static bool m_GetAllocationSize(void *self, void *p, size_t *out) { (void)self; if (!p || !out || !g_zone) return false; size_t s = sz(p); if (!s) return false; *out = s; return true; }
static void *m_Malloc32(void *self, uint32_t n, uint32_t a) { return m_Malloc(self, n, a); }
static void *m_Realloc32(void *self, void *p, uint32_t n, uint32_t a) { return m_Realloc(self, p, n, a); }
static uint32_t m_QuantizeSize32(void *self, uint32_t n, uint32_t a) { (void)self; (void)a; size_t q = malloc_good_size(n); return q > UINT32_MAX ? n : (uint32_t)q; }
static bool m_GetAllocationSize32(void *self, void *p, uint32_t *out) { (void)self; if (!p || !out || !g_zone) return false; size_t s = sz(p); if (!s) return false; *out = s > UINT32_MAX ? UINT32_MAX : (uint32_t)s; return true; }
static void m_Trim(void *self, int trim_thread_caches) {
    (void)self;
    int tc = (trim_thread_caches & 0xff) != 0;
    uint32_t av = dm_gov_avail_mb();
    if (!g_zone || (!tc && !(av > 0u && av < 2250u))) return;
    uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    uint64_t prev = atomic_load_explicit(&g_ue_trim_ns, memory_order_relaxed);
    if (prev && now >= prev && now - prev < 2000000000ull) return;
    if (!atomic_compare_exchange_strong_explicit(&g_ue_trim_ns, &prev, now, memory_order_relaxed, memory_order_relaxed)) return;
    dm_uemalloc_trim(1);
}
static void m_Nothing(void *self) { (void)self; }   // the thread-local cache setup and teardown, DumpAllocatorStats
// The host's vtable with the two words before its address point: Itanium's offset to top and RTTI, copied from the guest's, so code that reads the allocator's type (a dynamic_cast,
// typeid) still finds FMallocBinned3's typeinfo; the guest's vtable may carry it (ue_malloc.py), and a bare array put zeros or other data there
static struct {
    void *header[2];   // Itanium offset to top and RTTI, immediately before the address point
    void *slots[NSLOT];
} g_vtable;
static const char *g_what;

// Observation gate OBS_UE_MALLOC, on the cut constructor call: the object in the register the gate number's upper bits name (x0), before anything calls it
static void obj_made(uint64_t *regs, int param) {
    if (!regs || param < 0 || param >= 31 || !regs[param]) return;
    *(void **)(uintptr_t)regs[param] = g_vtable.slots;
    static int once; if (!once++) LOG("%s: Unreal's allocator (FMallocBinned3 at %#llx) runs on a host malloc zone", g_what, (unsigned long long)regs[param]);
}

// Whether [a, a + n) may be Unreal heap memory: with the host allocator installed, a range outside the guest block that the host has mapped readable and writable.
// Unreal allocates the stacks of the threads it creates with FMemory (OCTOPATH TRAVELER II's game thread: nnMain at main+0x544 mallocs it with 4 KB alignment; its
// FRunnableThreads take theirs from inside larger allocations, so a stack is not always a block start, and malloc has no cheap lookup from an interior pointer), and
// nn::os::CreateThread moves such a stack into the stack region with svcMapMemory, whose source must be backed memory (hle_svc.c map_source_backed): this heap lives
// outside the guest block, so the check refused it and the SDK aborted in MapAliasStack before the game started (the caller has already checked the guest block's own regions)
int dm_ue_heap_owns(uint64_t a, uint64_t n) {
    if (!g_zone || !a || !n || n > UINT64_MAX - a) return 0;
    int dm_guest_as_contains(uintptr_t a);   // hle_svc.c
    if (dm_guest_as_contains((uintptr_t)a) || dm_guest_as_contains((uintptr_t)(a + n - 1))) return 0;   // inside the guest block: not this heap
    vm_address_t at = (vm_address_t)a; vm_size_t sz = 0; vm_region_basic_info_data_64_t info; mach_msg_type_number_t cnt = VM_REGION_BASIC_INFO_COUNT_64; mach_port_t obj;
    if (vm_region_64(mach_task_self(), &at, &sz, VM_REGION_BASIC_INFO_64, (vm_region_info_t)&info, &cnt, &obj) != KERN_SUCCESS) return 0;   // vm_region_64: iOS has no mach_vm.h
    return at <= a && (a - at) <= sz && n <= sz - (a - at) && (info.protection & (VM_PROT_READ | VM_PROT_WRITE)) == (VM_PROT_READ | VM_PROT_WRITE);
}

// The host's vtable over the guest's (the trivial slots stay the guest's), and the zone behind it
static void fill(const uint8_t *vtable, int L, const char *what) {
    memcpy(g_vtable.header, vtable - sizeof g_vtable.header, sizeof g_vtable.header);
    void **slots = g_vtable.slots;
    memcpy(slots, vtable, sizeof slots[0] * k_lay[L].nslot);
    bool s32 = k_lay[L].size32;
    slots[k_lay[L].malloc_] = s32 ? (void *)m_Malloc32 : (void *)m_Malloc; slots[k_lay[L].realloc_] = s32 ? (void *)m_Realloc32 : (void *)m_Realloc;
    if (k_lay[L].try_malloc) slots[k_lay[L].try_malloc] = (void *)m_TryMalloc;
    if (k_lay[L].try_realloc) slots[k_lay[L].try_realloc] = (void *)m_TryRealloc;
    slots[k_lay[L].free_] = (void *)m_Free;
    slots[k_lay[L].quantize] = s32 ? (void *)m_QuantizeSize32 : (void *)m_QuantizeSize; slots[k_lay[L].get_size] = s32 ? (void *)m_GetAllocationSize32 : (void *)m_GetAllocationSize;
    if (k_lay[L].trim) slots[k_lay[L].trim] = (void *)m_Trim;
    for (int s = 0; s < 6 && k_lay[L].nothing[s]; s++) slots[k_lay[L].nothing[s]] = (void *)m_Nothing;
    g_zone = malloc_create_zone(0, 0); malloc_set_zone_name(g_zone, "guest Unreal heap"); g_what = what; zone_ready();
}

// Called once the modules are loaded and relocated, before any guest code runs
void dm_ue_malloc_install(void) {
    for (int i = 0; i < g_nmod; i++) if (!strcmp(g_mod[i].name, "main")) {
        const module_t *m = &g_mod[i]; uint8_t *b = m->base;
        if (m->ue_malloc_vt) {   // found by the rewriter (ue_malloc.py)
            int L = -1;
            for (int k = 0; k < (int)(sizeof k_lay / sizeof k_lay[0]); k++) if (k_lay[k].name == (int)m->ue_malloc_slot) L = k;
            if (L < 0) { LOG("[RED] main: Unreal's FMallocBinned3 has its name getter at slot %u, a layout the host does not know: Unreal's own allocator runs on cut code", m->ue_malloc_slot); return; }
            if (!gate_obs_present(OBS_UE_MALLOC)) { LOG("[RED] main: the fixups name Unreal's FMallocBinned3 but main has no allocator gate: the allocator would have no vtable"); return; }
            if (!b || m->ue_malloc_vt < sizeof g_vtable.header || m->ue_malloc_vt > m->size ||
                m->size - m->ue_malloc_vt < sizeof(void *) * (size_t)k_lay[L].nslot) {
                LOG("[RED] main: Unreal's FMallocBinned3 vtable offset %#llx is out of bounds for image size %#zx", (unsigned long long)m->ue_malloc_vt, m->size);
                return;
            }
            static char what[64]; snprintf(what, sizeof what, "main %.8s", m->build_id);
            fill(b + m->ue_malloc_vt, L, what);
            gate_obs_set(OBS_UE_MALLOC, obj_made);
            return;
        }
        for (int k = 0; k < (int)(sizeof k_ue / sizeof k_ue[0]); k++) if (!strcmp(m->build_id, k_ue[k].build)) {
            int L = k_ue[k].layout;
            if (!b || k_ue[k].cut + 4 > m->size || k_ue[k].obj + sizeof(void *) > m->size ||
                k_ue[k].vtable < sizeof g_vtable.header || k_ue[k].vtable > m->size ||
                m->size - k_ue[k].vtable < sizeof(void *) * (size_t)k_lay[L].nslot) return;
            if (*(uint32_t *)(b + k_ue[k].cut) != (k_ue[k].cut_insn ? k_ue[k].cut_insn : 0xd503201f)) { LOG("[RED] %s: main is rewritten without the allocator cut (its patches.py): Unreal's own allocator runs", k_ue[k].what); return; }
            fill(b + k_ue[k].vtable, L, k_ue[k].what);
            *(void **)(b + k_ue[k].obj) = g_vtable.slots;
            LOG("%s: Unreal's allocator (main+%#llx) runs on a host malloc zone", k_ue[k].what, (unsigned long long)k_ue[k].obj);
        }
    }
}
