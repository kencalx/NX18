// Horizon kernel system calls (triggered by the SDK runtime once the SDK is loaded). Only what the P1 boot chain needs is implemented: memory layout + heap + query + debug output + timing.
// Register convention: inputs w1.. / outputs w0=Result, x1=value (GetInfo / SetHeapSize), consistent with the public Horizon ABI.
#include "dm.h"
#include "dm_line.h"
#define dm_guest_file_trim_urgent dm_guest_file_trim_urgent_weak_decl_
#include "dm_gov.h"
#undef dm_guest_file_trim_urgent
#include <sys/mman.h>
#include <sys/mount.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <errno.h>
#include <fcntl.h>
#include <unistd.h>
#include <sched.h>
#include <time.h>
#include <stdatomic.h>
#include <mach/mach.h>
#include <TargetConditionals.h>
#ifdef __APPLE__
#include <pthread/qos.h>
#endif
#include <CoreFoundation/CoreFoundation.h>   // the volume's free space with what the system can purge (guest_file_free_important)
#if TARGET_OS_IPHONE
#include <os/proc.h>   // os_proc_available_memory
#endif
#if defined(__aarch64__)
#include <arm_neon.h>
#endif
// hle_lifecycle.c's graceful exit; a fixture that includes this file alone still ends the process cleanly on svcExitProcess
__attribute__((weak)) void dm_host_shutdown(const char *why) { (void)why; _exit(0); }
#ifndef DM_GATE_ORIG_FOR_RET_WEAK_DEFINED
#define DM_GATE_ORIG_FOR_RET_WEAK_DEFINED 1
__attribute__((weak)) uint64_t dm_gate_orig_for_ret(uint64_t ret_addr) { return ret_addr; }
#endif
#ifndef DM_COPY_BIG_WEAK_DEFINED
#define DM_COPY_BIG_WEAK_DEFINED 1
__attribute__((weak)) void dm_copy_big(void *dst, const void *src, size_t n, int site) { (void)site; memcpy(dst, src, n); }
#endif
#ifndef DM_CLOCK_POLL_DEFINED
#define DM_CLOCK_POLL_DEFINED 1
__attribute__((weak)) void dm_clock_poll(uint64_t site, const uint64_t *regs) { (void)site; (void)regs; }
#endif
#ifndef DM_GAME_APP_CORES
#define DM_GAME_APP_CORES 0   // the profile's app_cores (game.py), 0 = by the SDK; fixtures with their own profile header lack it
#endif

#define SWITCH_ALIAS DM_SWITCH_ALIAS   // a Switch's alias region: 64 GB
// Reserve one whole block of guest address space, partitioned the Horizon way (address values are the real addresses returned by the host's mmap).
// It only takes address space, not memory.
// Size 5 GB: the game needs the first 1 GB (alias region, stacks) + one whole heap block (application memory pool of 3285 MiB, see APP_POOL below),
// about 4.2 GB in total; on iOS without the "extended virtual addressing" entitlement a single reservation can be at most 6 GB
// (read on a real device: 6 GB succeeds, 7 GB fails), so it cannot be made any wider --
// with an 8 GB reservation, builds from developer accounts that cannot sign that entitlement (free accounts) would exit at this step.
#define RESERVE DM_GAME_MEM_RESERVE   // SMBW: the heap needs only 1.47 GB, so the block stays at 5 GB (the total proven on a real device; a single 6 GB block can be reserved, but Metal etc. still need address space)
// Immutable region bases & capacities isolated on one 128 B read-only cache line away from mutated atomics.
typedef union {
    struct {
        uint8_t *g_as;
        size_t g_reserve;
        uint8_t *g_heap;
        size_t g_heap_cap;
        uint8_t *g_alias;
        size_t g_alias_cap;
        uint8_t *g_stack;
        size_t g_stack_cap;
        size_t g_big_bss_bytes;
        int g_big_bss_cached;
    } v;
    char pad[128];
} svc_as_ro_line_t;
_Static_assert(sizeof(svc_as_ro_line_t) == 128, "svc_as_ro_line_t must fill one 128 B cache line");
_Alignas(128) static svc_as_ro_line_t g_as_ro_line_ __attribute__((aligned(128), used));
#define g_as             (g_as_ro_line_.v.g_as)
#define g_reserve        (g_as_ro_line_.v.g_reserve)
#define g_heap           (g_as_ro_line_.v.g_heap)
#define g_heap_cap       (g_as_ro_line_.v.g_heap_cap)
#define g_alias          (g_as_ro_line_.v.g_alias)
#define g_alias_cap      (g_as_ro_line_.v.g_alias_cap)
#define g_stack          (g_as_ro_line_.v.g_stack)
#define g_stack_cap      (g_as_ro_line_.v.g_stack_cap)
#define g_big_bss_bytes  (g_as_ro_line_.v.g_big_bss_bytes)
#define g_big_bss_cached (g_as_ro_line_.v.g_big_bss_cached)

DM_LINE(_Atomic size_t, g_heap_cur);
#define g_heap_cur (g_heap_cur_line_.g_heap_cur)
DM_LINE(_Atomic size_t, g_heap_seen);   // the largest heap opened so far: with the guest in files, SetHeapSize zeroes a heap that grows back below it
#define g_heap_seen (g_heap_seen_line_.g_heap_seen)
// The address range lies entirely within the currently opened (readable and writable) part of the guest heap: such reads need no kernel trap to check, memcpy directly (used where guest memory is read every tick, such as diag.c tk_rd)
#define DM_GUEST_HEAP_READABLE_DEFINED 1
int dm_guest_heap_readable(uint64_t a, size_t n) { uint64_t b = (uint64_t)(uintptr_t)g_heap; size_t cur = atomic_load_explicit(&g_heap_cur, memory_order_acquire); return g_heap && a >= b && n <= cur && a - b <= cur - n; }
// The opened heap span for callers that address guest memory by region (hle_cheats.c region 1, like dmnt's heap extents): the
// reservation's base (guest address) and the length the game has actually opened with SetHeapSize right now, which grows and
// shrinks with it; both 0 until the game's first SetHeapSize. There is no lock: the caller uses the pair only to bounds-check and
// restarts the check on each access, so a concurrent resize can at worst give it an answer about the span a moment ago
void dm_guest_heap_range(uint64_t *base, size_t *open_len) {
    if (base) *base = (uint64_t)(uintptr_t)g_heap;
    if (open_len) *open_len = g_heap ? atomic_load_explicit(&g_heap_cur, memory_order_acquire) : 0;
}
static _Atomic uint64_t *g_alias_bits;   // alias region page bitmap (alias_pages)
static uint64_t *g_alias_exposed;   // one bit per host page ever opened; protected by g_map_lock
static uint64_t *g_alias_rel, *g_alias_aged;   // guest files: host pages of the alias region given back and not punched yet, and those of them already given back at the last sweep (g_map_lock)
static _Atomic uint64_t g_stack_hw;  // how far into the stack region MapMemory has mapped (its end's offset)
static _Atomic uint64_t g_alias_hw;  // how far into the alias region the game has mapped (its end's offset)
static size_t big_bss_bytes(void);
#define GF_SLICE_SHIFT 26u           // 64 MiB slices for bounded guest_file_dirty mincore skipping
#define GF_SLICE_BYTES (UINT64_C(1) << GF_SLICE_SHIFT)
static _Atomic uint64_t *g_as_slices; // atomic bitmap: 1 bit per 64 MiB slice of [g_as, g_as + g_reserve) ever mapped writable
static size_t g_as_nslices;

static void as_slices_mark(uintptr_t lo, uintptr_t hi) {
    if (!g_as_slices || hi <= lo) return;
    uintptr_t b0 = (uintptr_t)g_as, b1 = b0 + g_reserve;
    if (lo < b0) lo = b0;
    if (hi > b1) hi = b1;
    if (hi <= lo) return;
    size_t s0 = (size_t)((lo - b0) >> GF_SLICE_SHIFT);
    size_t s1 = (size_t)(((hi - 1u) - b0) >> GF_SLICE_SHIFT);
    if (s1 >= g_as_nslices) s1 = g_as_nslices - 1u;
    for (size_t s = s0; s <= s1; s++) {
        atomic_fetch_or_explicit(&g_as_slices[s >> 6], UINT64_C(1) << (s & 63u), memory_order_release);
    }
}
static void as_slices_try_clear(uintptr_t lo, uintptr_t hi, size_t heap_cur, size_t pg);
// The address lies in the guest address block (every guest thread stack is here: the game's own heap or the stack region); the big-stack entry (hle_bigstack.c) uses it to decide whether to switch stacks
_Alignas(128) uintptr_t dm_guest_as_base = 0;
size_t dm_guest_as_size = 0;
#define DM_GUEST_AS_CONTAINS_DEFINED 1
int dm_guest_as_contains(uintptr_t a) { uintptr_t b = (uintptr_t)g_as; return g_as && a >= b && a - b < g_reserve; }

// A size switch: bytes (decimal or 0x hex), or whole K / M / G (DM_GUEST_FILE_CHUNK=1G); 0 when unset. At least min, in whole units of align
static size_t env_size(const char *name, size_t min, size_t align) {
    const char *s = getenv(name);
    if (!s || !*s) return 0;
    char *end; unsigned long long v = strtoull(s, &end, 0); int sh = 0;
    switch (*end) { case 'G': case 'g': sh = 30; end++; break; case 'M': case 'm': sh = 20; end++; break; case 'K': case 'k': sh = 10; end++; break; default: break; }
    if (*end || v > (~0ull >> sh) || (v << sh) < min || ((v << sh) & (align - 1)))
        die("%s=%s: at least %zu MB, in whole %zu KB units (bytes, or whole K / M / G)", name, s, min >> 20, align >> 10);
    return (size_t)(v << sh);
}
// The guest's memory in files (DM_GUEST_FILE): sparse files, unlinked at once, mapped shared over the reservation at the same addresses. File pages do not count in phys_footprint, the figure iOS
// ends an app at, which otherwise charges every page the game has touched; they take the same memory while they stay in it, and the kernel can write them to the files when it needs the room, which it
// cannot do with an iPhone app's anonymous pages. A page never written reads 0, and mprotect (dirty tracking), vm_remap (virtual pools) and Metal's no-copy buffers work on them as on anonymous pages.
// The cost is disk: the files take up to what the game has touched, and the kernel writes them back as it does any file (Mario Kart World on a 16 GB Mac: 5.6 GB on disk and 8-10 GB of logical writes
// in 5.5 minutes). So a game that fits stays anonymous: on iOS the files are on when the game's memory pool and the host's margin are larger than the room to the memory limit at start (guest_file_wanted), and on the Mac,
// which can swap, only when asked. DM_GUEST_FILE=1 forces them on and 0 off.
// DM_GUEST_FILE_CHUNK=<size> sets each file's size (default 1G, at least 64M, raised to make at most GF_MAX files; one file when it is not under the block's size). The stall at the system's periodic
// flush, about every 30 s, grows with the file: threads touching the memory stalled 130-432 ms on an iPhone with one 20 GB file, and on a 16 GB M5 Mac with 1 GB touched up to 148 ms with one 20 GB
// file and 4 ms with 20 files of 1 GB. A pool across two files still gets one no-copy Metal buffer (played on iPhones with 512 MB and 1 GB files; a refused buffer stops the host, mtl_pool_add).
// Any failure leaves the guest anonymous, with a [RED] line: a file that cannot be made, unlinked, given class C on iOS (in a class that closes when the phone locks, its pages could not be read or
// written out while it is locked), sized or mapped; and a disk with less free space than DM_GUEST_FILE_MIN_FREE (default 2G; counting what the system can purge, guest_file_free_important), on the
// Mac that and 8 GB, as it can swap instead. A file is unlinked before it is sized, so one left behind holds nothing. guest_file_thread stops the game when the room left falls under the minimum later.
// What the game gives back goes PROT_NONE in the files and its blocks are punched out (guest_release, guest_file_punch; DM_GUEST_FILE_PUNCH=0 keeps them), and it reads 0 when it is opened again
// (alias_initialize, SetHeapSize)
int proc_pid_rusage(int pid, int flavor, rusage_info_t *buffer);   // libproc.h, which the iOS SDK does not have
#define GF_MAX 1024
#define GF_BSS_MAX 8
typedef struct { uint8_t *base; size_t size, chunk; int nfds; int *fds; } gf_bss_t;
static int g_gf_tab[GF_MAX];       // the g_as files, open for reading and writing
static int g_gf_n;                 // how many; 0 while the guest is anonymous. Set by mem_init_once, whose pthread_once orders it before every reader on a guest thread
static gf_bss_t g_gf_bss[GF_BSS_MAX];   // file-backed giant module .bss spans (loader.c map_image)
static _Atomic int g_gf_nbss;
static pthread_mutex_t g_gf_bss_mu = PTHREAD_MUTEX_INITIALIZER;
int dm_guest_file_active(void) { return g_gf_n != 0 || atomic_load_explicit(&g_gf_nbss, memory_order_acquire) != 0; }
static int g_gf_decided, g_gf_want;   // single process-wide DM_GUEST_FILE decision (shared by giant module .bss and g_as)
// Set last by mem_init_once (release): a sweep that is not ordered after its pthread_once (dm_guest_file_trim on the memory-pressure source's queue or the DM_CTL thread, which the
// front end starts before the game's first memory SVC) reads it (acquire) first, and does nothing before. It ran between the alias release bitmap's calloc and the aged one's
// and read the aged bitmap through NULL (t_svc_memory's sweep_in_init)
static atomic_int g_mem_ready;
static size_t g_gf_chunk;          // each g_as file's size; the last one holds the rest of the block
static size_t g_gf_chunk_pref;     // DM_GUEST_FILE_CHUNK (default 1G)
static uint64_t g_gf_min_free;     // DM_GUEST_FILE_MIN_FREE in bytes: the free space on the files' disk, less what the dirty pages may still take, under which the game is stopped; 0 = never
static int g_gf_punch = 1;         // DM_GUEST_FILE_PUNCH=0: what the game gives back keeps its disk blocks (only PROT_NONE), as before
static _Atomic uint64_t g_gf_punched;   // bytes given back as holes (guest_file_punch)
static _Atomic uint64_t g_gf_punch_calls, g_gf_sweep_yields;
DM_LINE(_Atomic uint32_t, g_gf_trim_seq);   // bumped by explicit dm_guest_file_trim[_urgent] to force an exact dirty recount
#define g_gf_trim_seq (g_gf_trim_seq_line_.g_gf_trim_seq)
static int g_gf_last_punch_ok = 1;          // protected by g_map_lock: 1 if the latest guest_file_punch succeeded on every chunk

// Give the files' blocks under [lo, hi) (whole host pages, inside the block) back to the disk with F_PUNCHHOLE. Over a mapped range it also drops the pages, written out or still dirty, and they read 0
// again (measured on the Mac: a 64 MB shared mapping, half written out: blocks 32 MB → 16 MB after punching a written and a dirty quarter, both read 0, and a later msync writes nothing for them). A
// wired page (mlock, as under a Metal no-copy buffer the GPU still holds) keeps its bytes and is written back later, so the caller still zeroes the range when it is opened again (guest_zero, which
// leaves a page that reads 0 untouched). Without it a range the game unmaps keeps its blocks until the end, and a range mapped elsewhere takes new ones: on the iPad the files held 6.6 GB with
// 2.5 GB of the alias region mapped, mapped up to +3.8 GB
static int guest_file_punch_unlocked(uintptr_t lo, uintptr_t hi) {
    int ok = 1;
    while (lo < hi) {
        size_t off = lo - (uintptr_t)g_as, k = off / g_gf_chunk, in = off - k * g_gf_chunk, fsz = (int)k == g_gf_n - 1 ? g_reserve - k * g_gf_chunk : g_gf_chunk;
        size_t len = hi - lo < fsz - in ? hi - lo : fsz - in;
        fpunchhole_t ph = {0}; ph.fp_offset = (off_t)in; ph.fp_length = (off_t)len;
        atomic_fetch_add_explicit(&g_gf_punch_calls, 1, memory_order_relaxed);
        if (!fcntl(g_gf_tab[k], F_PUNCHHOLE, &ph)) atomic_fetch_add(&g_gf_punched, len);
        else { ok = 0; static _Atomic int nred; if (atomic_fetch_add(&nred, 1) < 4) LOG("[RED] [mem] guest file: F_PUNCHHOLE file %zu +%#zx+%#zx failed (errno %d): the range keeps its disk blocks", k, in, len, errno); }
        lo += len;
    }
    return ok;
}
static int guest_file_punch(uintptr_t lo, uintptr_t hi) {
    int ok = guest_file_punch_unlocked(lo, hi);
    g_gf_last_punch_ok = ok;
    return ok;
}
// What the dirty pages of the files may still take on disk: the bytes of the block's resident pages that are modified (mincore), each counted whole, though one written out before and
// dirtied again takes no new block (SEEK_DATA cannot tell them apart: once a file has dirty mapped pages, APFS reports all of it as data). On the Mac the kernel writes nothing back unless
// it needs the room (0 GB allocated after 30 minutes of Zelda), so there this is what the files hold in effect; the iPad wrote 4 GB out within 10 s of the game touching them.
// mincore costs about 20 ms a gigabyte of address space on an M4 Mac, touched or not (259 ms for 12.5 GB), so only what the game has opened is asked: the heap up to g_heap_seen,
// the stack up to g_stack_hw and the alias region up to g_alias_hw, skipping 64 MiB slices in g_as_slices that were never mapped writable (never relying on st_blocks == 0, which on
// APFS is still 0 for dirty MAP_SHARED pages before writeback); the rest of vec reads 0. vec: one byte per host page of the block. -1 when mincore fails
// Count pages with MINCORE_MODIFIED set using 4-way unrolled ARM64 NEON (64 bytes/iter) with scalar tail.
static size_t count_mincore_modified(const char *buf, size_t n) {
    const uint8_t *p = (const uint8_t *)buf;
    size_t total = 0, i = 0;
#if defined(__aarch64__)
    const uint8x16_t mask_v = vdupq_n_u8((uint8_t)MINCORE_MODIFIED);
    const uint8x16_t zero_v = vdupq_n_u8(0);
    while (i + 64 <= n) {
        uint8x16_t acc0 = zero_v, acc1 = zero_v, acc2 = zero_v, acc3 = zero_v;
        size_t iters = (n - i) >> 6;
        if (iters > 255) iters = 255;
        for (size_t k = 0; k < iters; k++, i += 64) {
            uint8x16_t v0 = vld1q_u8(p + i);
            uint8x16_t v1 = vld1q_u8(p + i + 16);
            uint8x16_t v2 = vld1q_u8(p + i + 32);
            uint8x16_t v3 = vld1q_u8(p + i + 48);
            acc0 = vsubq_u8(acc0, vcgtq_u8(vandq_u8(v0, mask_v), zero_v));
            acc1 = vsubq_u8(acc1, vcgtq_u8(vandq_u8(v1, mask_v), zero_v));
            acc2 = vsubq_u8(acc2, vcgtq_u8(vandq_u8(v2, mask_v), zero_v));
            acc3 = vsubq_u8(acc3, vcgtq_u8(vandq_u8(v3, mask_v), zero_v));
        }
        uint16x8_t s01 = vaddq_u16(vpaddlq_u8(acc0), vpaddlq_u8(acc1));
        uint16x8_t s23 = vaddq_u16(vpaddlq_u8(acc2), vpaddlq_u8(acc3));
        total += (size_t)vaddlvq_u16(vaddq_u16(s01, s23));
    }
#endif
    for (; i < n; i++) total += (p[i] & MINCORE_MODIFIED) != 0;
    return total;
}

typedef struct { size_t lo, hi; } gf_span_t;

// Sort and coalesce overlapping physical file-backing page spans [lo, hi) so pages shared/aliased
// across g_heap, g_stack, and g_alias are scanned by mincore() at most once.
static size_t guest_file_dedup_spans(gf_span_t *spans, size_t n) {
    for (size_t i = 1; i < n; i++) {
        gf_span_t cur = spans[i];
        size_t j = i;
        while (j > 0 && (spans[j - 1].lo > cur.lo || (spans[j - 1].lo == cur.lo && spans[j - 1].hi > cur.hi))) {
            spans[j] = spans[j - 1];
            j--;
        }
        spans[j] = cur;
    }
    size_t out = 0;
    for (size_t i = 0; i < n; i++) {
        if (spans[i].hi <= spans[i].lo) continue;
        if (out > 0 && spans[i].lo <= spans[out - 1].hi) {
            if (spans[i].hi > spans[out - 1].hi) spans[out - 1].hi = spans[i].hi;
        } else {
            spans[out++] = spans[i];
        }
    }
    return out;
}

static double guest_file_dirty(char *vec, size_t pg, int want_vec) {
    size_t all = 0;
    char svec[4096];
    uint64_t visited_chunks[64] = {0};   // 4,096 full chunk_pg blocks (~256 GiB at 16 KiB pg) deduplicated per scan
    int fill_vec = want_vec && vec != NULL;
    if (g_gf_n && (!want_vec || vec)) {
        size_t np = g_reserve / pg;
        size_t heap_seen = atomic_load_explicit(&g_heap_seen, memory_order_acquire);
        size_t stack_hw = (size_t)atomic_load_explicit(&g_stack_hw, memory_order_acquire);
        size_t alias_hw = (size_t)atomic_load_explicit(&g_alias_hw, memory_order_acquire);
        if (heap_seen > g_heap_cap) heap_seen = g_heap_cap;
        if (stack_hw > g_stack_cap) stack_hw = g_stack_cap;
        if (alias_hw > g_alias_cap) alias_hw = g_alias_cap;
        struct { uint8_t *a; size_t n; } r[3] = {{g_heap, heap_seen}, {g_stack, stack_hw}, {g_alias, alias_hw}};
        gf_span_t spans[3];
        size_t nspans = 0;
        for (int i = 0; i < 3; i++) {
            if (!r[i].a || !r[i].n) continue;
            size_t lo = (size_t)(r[i].a - g_as) / pg, hi = ((size_t)(r[i].a - g_as) + r[i].n + pg - 1) / pg;
            if (hi > np) hi = np;
            if (hi > lo) spans[nspans++] = (gf_span_t){lo, hi};
        }
        nspans = guest_file_dedup_spans(spans, nspans);
        if (fill_vec) memset(vec, 0, np);
        size_t spg = (size_t)(GF_SLICE_BYTES / pg);
        size_t chunk_pg = spg ? spg : sizeof svec;
        if (chunk_pg > sizeof svec) chunk_pg = sizeof svec;
        for (size_t i = 0; i < nspans; i++) {
            size_t lo = spans[i].lo, hi = spans[i].hi;
            if (!g_as_slices || !spg) {
                for (size_t pos = lo; pos < hi; ) {
                    size_t step = hi - pos;
                    size_t rem_blk = chunk_pg - (pos % chunk_pg);
                    if (step > rem_blk) step = rem_blk;
                    size_t blk = pos / chunk_pg;
                    int full_blk = (step == chunk_pg) && ((pos % chunk_pg) == 0) && (blk < sizeof visited_chunks * 8u);
                    if (full_blk && (visited_chunks[blk >> 6] & (UINT64_C(1) << (blk & 63u)))) {
                        pos += step;
                        continue;
                    }
                    char *dst = fill_vec ? vec + pos : svec;
                    if (mincore(g_as + pos * pg, step * pg, dst)) return -1;
                    all += count_mincore_modified(dst, step);
                    if (full_blk) visited_chunks[blk >> 6] |= (UINT64_C(1) << (blk & 63u));
                    pos += step;
                }
                continue;
            }
            size_t s = (lo * pg) >> GF_SLICE_SHIFT;
            size_t s_end = ((hi * pg - 1u) >> GF_SLICE_SHIFT) + 1u;
            if (s_end > g_as_nslices) s_end = g_as_nslices;
            while (s < s_end) {
                uint64_t w = atomic_load_explicit(&g_as_slices[s >> 6], memory_order_acquire);
                if (!(w & (UINT64_C(1) << (s & 63u)))) { s++; continue; }
                size_t s0 = s++;
                while (s < s_end) {
                    uint64_t w2 = atomic_load_explicit(&g_as_slices[s >> 6], memory_order_acquire);
                    if (!(w2 & (UINT64_C(1) << (s & 63u)))) break;
                    s++;
                }
                size_t run_lo = s0 * spg, run_hi = s * spg;
                if (run_lo < lo) run_lo = lo;
                if (run_hi > hi) run_hi = hi;
                for (size_t pos = run_lo; pos < run_hi; ) {
                    size_t step = run_hi - pos;
                    size_t rem_blk = chunk_pg - (pos % chunk_pg);
                    if (step > rem_blk) step = rem_blk;
                    size_t blk = pos / chunk_pg;
                    int full_blk = (step == chunk_pg) && ((pos % chunk_pg) == 0) && (blk < sizeof visited_chunks * 8u);
                    if (full_blk && (visited_chunks[blk >> 6] & (UINT64_C(1) << (blk & 63u)))) {
                        pos += step;
                        continue;
                    }
                    char *dst = fill_vec ? vec + pos : svec;
                    if (mincore(g_as + pos * pg, step * pg, dst)) return -1;
                    all += count_mincore_modified(dst, step);
                    if (full_blk) visited_chunks[blk >> 6] |= (UINT64_C(1) << (blk & 63u));
                    pos += step;
                }
            }
        }
    }
    pthread_mutex_lock(&g_gf_bss_mu);
    int nb = atomic_load_explicit(&g_gf_nbss, memory_order_relaxed);
    for (int b = 0; b < nb; b++) {
        char bvec[4096];
        for (size_t off = 0; off < g_gf_bss[b].size; ) {
            size_t pages = (g_gf_bss[b].size - off) / pg;
            if (pages > sizeof bvec) pages = sizeof bvec;
            if (mincore(g_gf_bss[b].base + off, pages * pg, bvec)) { pthread_mutex_unlock(&g_gf_bss_mu); return -1; }
            all += count_mincore_modified(bvec, pages);
            off += pages * pg;
        }
    }
    pthread_mutex_unlock(&g_gf_bss_mu);
    return (double)all * pg;
}
// DM_GUEST_FILE_SCAN=1 (a diagnostic): every 30 s, the dirty pages by region and how many of them read all 0 (read with pread from the files, so a PROT_NONE page needs no access): a zero page
// written by the game or the host takes a block for nothing
static void guest_file_scan(const char *vec, size_t pg) {
    const double M = 1048576.0; enum { R_HEAP, R_ALIAS, R_STACK, R_BSS, R_OTHER, NR }; static const char *nm[NR] = {"heap", "alias", "stack", "bss", "other"};
    double dirty[NR] = {0}, zero[NR] = {0}; uint64_t *buf = malloc(pg); struct timespec t0, t1; clock_gettime(CLOCK_MONOTONIC, &t0);
    if (!buf) return;
    if (g_gf_n && vec) {
        for (size_t i = 0, np = g_reserve / pg; i < np; i++) {
            if (!(vec[i] & MINCORE_MODIFIED)) continue;
            uint8_t *a = g_as + i * pg; size_t off = i * pg, k = off / g_gf_chunk;
            int r = a >= g_heap && a < g_heap + g_heap_cap ? R_HEAP : a >= g_alias && a < g_alias + g_alias_cap ? R_ALIAS : a >= g_stack && a < g_stack + g_stack_cap ? R_STACK : R_OTHER;
            dirty[r] += pg;
            if (pread(g_gf_tab[k], buf, pg, (off_t)(off - k * g_gf_chunk)) != (ssize_t)pg) continue;
            uint64_t any = 0; for (size_t j = 0; j < pg / 8 && !any; j++) any = buf[j];
            if (!any) zero[r] += pg;
        }
    }
    pthread_mutex_lock(&g_gf_bss_mu);
    int nb = atomic_load_explicit(&g_gf_nbss, memory_order_relaxed);
    for (int b = 0; b < nb; b++) {
        char bvec[4096];
        for (size_t off = 0; off < g_gf_bss[b].size; ) {
            size_t pages = (g_gf_bss[b].size - off) / pg;
            if (pages > sizeof bvec) pages = sizeof bvec;
            if (mincore(g_gf_bss[b].base + off, pages * pg, bvec)) break;
            for (size_t i = 0; i < pages; i++) {
                if (!(bvec[i] & MINCORE_MODIFIED)) continue;
                size_t poff = off + i * pg, k = poff / g_gf_bss[b].chunk;
                dirty[R_BSS] += pg;
                if (pread(g_gf_bss[b].fds[k], buf, pg, (off_t)(poff - k * g_gf_bss[b].chunk)) != (ssize_t)pg) continue;
                uint64_t any = 0; for (size_t j = 0; j < pg / 8 && !any; j++) any = buf[j];
                if (!any) zero[R_BSS] += pg;
            }
            off += pages * pg;
        }
    }
    pthread_mutex_unlock(&g_gf_bss_mu);
    free(buf); clock_gettime(CLOCK_MONOTONIC, &t1);
    char line[256]; size_t at = 0; line[0] = 0;
    for (int r = 0; r < NR && at + 1 < sizeof line; r++) {
        int w = snprintf(line + at, sizeof line - at, "%s%s %.0f (%.0f)", r ? ", " : "", nm[r], dirty[r] / M, zero[r] / M);
        if (w > 0) at += (size_t)w < sizeof line - at ? (size_t)w : sizeof line - 1 - at;
    }
    LOG("[mem] guest file scan: dirty MB (of them all 0): %s; %.0f ms", line, (t1.tv_sec - t0.tv_sec) * 1e3 + (t1.tv_nsec - t0.tv_nsec) / 1e6);
}

static void guest_file_sweep(void);
// The free space on the files' disk with what the system can purge on demand (caches, offloadable data): NSURLVolumeAvailableCapacityForImportantUsageKey, through CFURL, the figure an app is
// meant to check before writing what the user asked for, and close to what Settings shows as available; f_bavail leaves that space out (on the iPad that stopped at 5.0 GB f_bavail).
// The query asks the system's cache-delete service: 4-65 ms on the Mac, where it gave 14.73 GB for 14.71 of f_bavail (little is purgeable there). -1 when it fails
static char g_gf_dir[1024];
static double guest_file_free_important(void) {
    CFURLRef u = CFURLCreateFromFileSystemRepresentation(NULL, (const UInt8 *)g_gf_dir, (CFIndex)strlen(g_gf_dir), true);   // a new URL each time: one caches the values it gave
    double r = -1; int64_t x; CFTypeRef v = NULL;
    if (!u) return r;
    if (CFURLCopyResourcePropertyForKey(u, kCFURLVolumeAvailableCapacityForImportantUsageKey, &v, NULL) && v) {
        if (CFGetTypeID(v) == CFNumberGetTypeID() && CFNumberGetValue((CFNumberRef)v, kCFNumberSInt64Type, &x) && x >= 0) r = (double)x;
        CFRelease(v);
    }
    CFRelease(u); return r;
}
// Every second the room left on the files' disk (they all lie on one volume): its free space less what the files' dirty pages may take when the kernel writes them out. Under
// DM_GUEST_FILE_MIN_FREE (default 2G) the game is stopped (exit code 87; the memory watchdog's is 86, hle_nvn.c), before a full disk leaves the kernel no room to write the guest's pages out.
// What a full disk does, measured on the Mac (an APFS image of 300 MB, 600 MB of a shared file mapping written): msync returns 0 with 291 MB written, the other 309 MB stay dirty in memory
// (mincore), so the kernel can never drop them again (on the iPad, memory taken from everything else until something is killed), and every other write to the disk fails with ENOSPC
// (saves, Metal's shader cache, the system's own files). The room counts f_bavail first; only when that is short does it ask for the free space with what the system can purge
// (guest_file_free_important, at most every 10 s), and goes on on that while f_bavail's own room stays above half the minimum, since the system purges only as the disk fills.
// Every 10th second one line, [RED] with under a gigabyte to the minimum: what the disk cost so far and the footprint's parts.
// The dirty count (guest_file_dirty) takes 190-275 ms on an iPhone for a 9 GB pool (every Switch 2 title), so it runs every 10 s only while it can matter: while the disk's free space,
// less the whole block (dirty pages are file pages of the block, so they never take more), is within a gigabyte of the minimum (GF_COUNT_NEAR; the [RED] line's margin), and at once
// when the disk first comes that near. Farther from it no count can stop the game or turn the line red, and the count runs every GF_COUNT_FAR for the log alone (the round's logs had
// 360 GB free). DM_GUEST_FILE_SCAN counts afresh before each scan
enum { GF_COUNT_NEAR = 10, GF_COUNT_FAR = 60, GF_COUNT_AMPLE = 300 };
static unsigned guest_file_count_every(double avail, double reserve, uint64_t min_free) {
    if (!min_free) return GF_COUNT_FAR;   // DM_GUEST_FILE_MIN_FREE=0: nothing to stop
    return avail < 0 || avail - reserve < (double)min_free + 1073741824.0 ? GF_COUNT_NEAR : GF_COUNT_FAR;   // fstatfs failed: as near
}
static int guest_file_disk_ample(double avail, double reserve, uint64_t min_free) {
    return avail >= 0.0 && avail > reserve + (double)min_free + (double)(16ull << 30);
}
static unsigned guest_file_count_interval(double avail, double reserve, uint64_t min_free,
                                          int scan, int has_cached, double last_count_avail,
                                          int trim_pending) {
    unsigned base = guest_file_count_every(avail, reserve, min_free);
    if (base != GF_COUNT_FAR || scan || !has_cached || trim_pending) return base;
    if (!guest_file_disk_ample(avail, reserve, min_free)) return base;
    if (last_count_avail >= 0.0 && avail + (double)(4ull << 30) < last_count_avail) return base;
    return GF_COUNT_AMPLE;
}
static double guest_file_cached_dirty(double last_dirty, uint64_t punched_at_count, uint64_t punched_now) {
    if (last_dirty < 0.0) return last_dirty;
    uint64_t delta = punched_now >= punched_at_count ? (punched_now - punched_at_count) : 0ull;
    double est = last_dirty - (double)delta;
    return est > 0.0 ? est : 0.0;
}
__attribute__((weak)) void mtl_unwire_report(void) {}   // nvn_mtl.m's takes its place; this one for builds without the graphics layer (the host tests)
#ifdef __APPLE__
extern void *objc_autoreleasePoolPush(void);
extern void objc_autoreleasePoolPop(void *);
#endif
static inline int guest_file_should_defer(int disk_tight, unsigned defer_secs) {
    return !disk_tight && defer_secs < 2u && dm_gov_shield_defer_sweeps();
}
static void *guest_file_thread(void *arg) {
    (void)arg; const double G = 1073741824.0; size_t pg = (size_t)getpagesize();
    const char *sc = getenv("DM_GUEST_FILE_SCAN"); int scan = sc && atoi(sc) > 0, purge_told = 0;
    char *vec = (g_gf_n && scan) ? malloc(g_reserve / pg + 1) : NULL;
    double imp = -1, dirty = -1, g_gf_last_dirty = -1, last_count_avail = -1, count_ms = 0;
    uint64_t last_count_punched = 0;
    uint32_t last_trim_seq = atomic_load_explicit(&g_gf_trim_seq, memory_order_acquire);
    unsigned imp_at = 0, count_at = 0, every = GF_COUNT_NEAR, counts = 0;
    unsigned sweep_due = 10, sweep_defer = 0, dirty_defer = 0;
    pthread_set_qos_class_self_np(QOS_CLASS_UTILITY, 0);
    for (unsigned sec = 1;; sec++) {
        sleep(1);
#ifdef __APPLE__
        void *arp = objc_autoreleasePoolPush();
#endif
        struct statfs fs; struct rusage_info_v4 ru; task_vm_info_data_t vi; mach_msg_type_number_t n = TASK_VM_INFO_COUNT; struct stat st; struct timespec t0, t1;
        int fs_ok = 0;
        if (g_gf_n) fs_ok = !fstatfs(g_gf_tab[0], &fs);
        else {
            pthread_mutex_lock(&g_gf_bss_mu);
            int nb = atomic_load_explicit(&g_gf_nbss, memory_order_relaxed);
            if (nb > 0 && g_gf_bss[0].nfds > 0) fs_ok = !fstatfs(g_gf_bss[0].fds[0], &fs);
            pthread_mutex_unlock(&g_gf_bss_mu);
        }
        double avail = fs_ok ? (double)fs.f_bavail * fs.f_bsize : -1;
        uint32_t cur_trim_seq = atomic_load_explicit(&g_gf_trim_seq, memory_order_acquire);
        int trim_pending = (cur_trim_seq != last_trim_seq);
        unsigned base_every = guest_file_count_every(avail, (double)g_reserve, g_gf_min_free);
        unsigned was = every;
        every = guest_file_count_interval(avail, (double)g_reserve, g_gf_min_free, scan,
                                          count_at > 0 && g_gf_last_dirty >= 0.0, last_count_avail, trim_pending);
        int disk_tight = g_gf_min_free && (!fs_ok || base_every == GF_COUNT_NEAR);
        int disk_ample = guest_file_disk_ample(avail, (double)g_reserve, g_gf_min_free);
        int avail_dropped = (!disk_ample && count_at > 0 && last_count_avail >= 0.0 && avail >= 0.0 && avail + (double)(512ull << 20) < last_count_avail);
        if (g_gf_n && sec >= sweep_due) {
            if (guest_file_should_defer(disk_tight, sweep_defer)) {
                sweep_defer++;
            } else {
                guest_file_sweep();
                sweep_defer = 0;
                sweep_due = sec + 10;
            }
        }
        // From the first second; then every `every` seconds (stretched to GF_COUNT_AMPLE = 300 s when disk is amply free
        // and steady), immediately on low-disk drop (>= 512 MiB), explicit dm_guest_file_trim, or DM_GUEST_FILE_SCAN.
        if (!count_at || sec - count_at >= every || every < was || trim_pending || avail_dropped || (scan && sec % 30 == 0)) {
            int want_vec = scan && sec % 30 == 0;
            if (count_at && !want_vec && !trim_pending && !avail_dropped && guest_file_should_defer(disk_tight, dirty_defer)) {
                dirty_defer++;
            } else {
                clock_gettime(CLOCK_MONOTONIC, &t0);
                dirty = (!want_vec || !g_gf_n || vec) ? guest_file_dirty(vec, pg, want_vec) : -1;
                count_at = sec; counts++; dirty_defer = 0;
                g_gf_last_dirty = dirty;
                last_count_avail = avail;
                last_count_punched = atomic_load_explicit(&g_gf_punched, memory_order_acquire);
                last_trim_seq = cur_trim_seq;
                clock_gettime(CLOCK_MONOTONIC, &t1); count_ms = (t1.tv_sec - t0.tv_sec) * 1e3 + (t1.tv_nsec - t0.tv_nsec) / 1e6;
            }
        } else if (g_gf_last_dirty >= 0.0) {
            dirty = guest_file_cached_dirty(g_gf_last_dirty, last_count_punched, atomic_load_explicit(&g_gf_punched, memory_order_acquire));
        }
        double need = dirty > 0 ? dirty : 0, held = 0, room = avail - need;
        if (fs_ok && g_gf_min_free && room < (double)g_gf_min_free) {
            if (imp < 0 || sec - imp_at >= 10) { imp = guest_file_free_important(); imp_at = sec; }
            if (room < g_gf_min_free / 2.0 || imp - need < (double)g_gf_min_free) {
                LOG("[RED] [mem] guest file: %.1f GB free on its disk (%.1f with what the system can purge), %.1f GB of it still to be taken by dirty pages: under %.1f GB left, stopping the game",
                    avail / G, imp / G, need / G, g_gf_min_free / G);
                _exit(87);
            }
            if (!purge_told) { purge_told = 1; LOG("[mem] guest file: %.1f GB free on its disk, less %.1f GB for dirty pages, is under %.1f GB, but %.1f GB with what the system can purge: going on (stopping under %.1f GB of f_bavail)",
                                                    avail / G, need / G, g_gf_min_free / G, imp / G, g_gf_min_free / 2.0 / G); }
        }
        if (sec % 10 == 0) {
            if (sec - imp_at >= 10) { imp = guest_file_free_important(); imp_at = sec; }
            if (scan && dirty >= 0 && sec % 30 == 0 && vec) guest_file_scan(vec, pg);
            for (int i = 0; i < g_gf_n; i++) if (!fstat(g_gf_tab[i], &st)) held += st.st_blocks * 512.0;
            pthread_mutex_lock(&g_gf_bss_mu);
            int nb = atomic_load_explicit(&g_gf_nbss, memory_order_relaxed);
            for (int b = 0; b < nb; b++) for (int i = 0; i < g_gf_bss[b].nfds; i++) if (!fstat(g_gf_bss[b].fds[i], &st)) held += st.st_blocks * 512.0;
            pthread_mutex_unlock(&g_gf_bss_mu);
            int ru_ok = !proc_pid_rusage(getpid(), RUSAGE_INFO_V4, (rusage_info_t *)&ru);
            if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vi, &n) != KERN_SUCCESS) memset(&vi, 0, sizeof vi);
            LOG("%s[mem] guest file: %.2f GB allocated on disk, %.2f GB dirty in memory (counted %u s ago in %.0f ms, every %u s: %s; %u counts), %.2f GB given back as holes; process read %.2f GB, %llu page-ins, logical writes %.2f GB; "
                "footprint %.2f GB (internal %.2f, compressed %.2f, peak so far %.2f), file pages mapped (external) %.2f GB; %.1f GB free on its disk (%.1f with what the system can purge)",
                g_gf_min_free && fs_ok && (imp > avail ? imp : avail) - need < g_gf_min_free + G ? "[RED] " : "", held / G, dirty / G, sec - count_at, count_ms, every,
                every == GF_COUNT_NEAR ? "the disk is near the minimum" : "far from the minimum", counts, atomic_load(&g_gf_punched) / G,
                ru_ok ? ru.ri_diskio_bytesread / G : -1, ru_ok ? (unsigned long long)ru.ri_pageins : 0ull,
                ru_ok ? ru.ri_logical_writes / G : -1, vi.phys_footprint / G, vi.internal / G, vi.compressed / G, ru_ok ? ru.ri_lifetime_max_phys_footprint / G : -1, vi.external / G, avail / G, imp / G);
            mtl_unwire_report();   // beside it: the pools the upload-only unwire took out of the residency set (DM_NVN_UNWIRE_UP), and the resident pools by class
        }
#ifdef __APPLE__
        objc_autoreleasePoolPop(arp);
#endif
    }
    return NULL;
}
// The host's own memory to come, which the room at start (os_proc_available_memory, read before the game runs) has to hold beside the guest's pages: mostly graphics memory, Metal's
// copies of the game's textures (Metal cannot sample the guest's block-linear storage), render targets and upload staging, then malloc. It follows what the game keeps in its pool, from
// a tenth of the pool to all of it, while the guest touches only part of its pool; what has to fit is the two together. Upstream's measurements (nxnative fb26adfc9, a 16 GB Mac with the
// guest in files, host memory = footprint less DM_MEMSTAT's guest class, as a share of the pool): The Binding of Isaac 0.21, Mario Golf: Super Rush 1.23, Fast Fusion at least 0.77, Ocarina
// of Time about 1.24, and Mario Kart World at least 1.33, where iOS ended it on an iPad with 11.97 GB of room after 28 minutes, the guest anonymous because its pool alone fitted
// (nxnative issue #1184). Half the pool covers them all, and with it a Switch game's 3.21 GB pool stays anonymous with 6 and 8 GB limits while every 9 GB pool goes in files on iOS.
// DM_GUEST_FILE_HOST=<size> sets the margin instead (0 for none, the rule before it)
#define GUEST_HOST_PCT 50
static uint64_t guest_host_margin(uint64_t pool) {
    const char *h = getenv("DM_GUEST_FILE_HOST");
    return h && *h ? env_size("DM_GUEST_FILE_HOST", 0, 0x100000) : pool * GUEST_HOST_PCT / 100;
}
// Decoupled Switch 1 DM_GUEST_FILE admission margin: never fold DM_NVN_NATIVE_SCALE render-target headroom into
// guest_file_decide(), so Switch 1 titles (3.21 GB pool) stay anonymous under higher native scale while nvn_mtl.m
// raises its proactive frame-boundary trim floor independently (mtl_proactive_headroom_floor).
static uint64_t guest_file_admission_margin(uint64_t pool) {
    return guest_host_margin(pool);
}
// Whether the guest goes in files: DM_GUEST_FILE when it is set, otherwise when the game's memory pool and the host's margin (guest_host_margin) do not fit the room to the memory limit
// (room 0: no limit known, as on the Mac)
static int guest_file_wanted(const char *e, uint64_t pool, uint64_t host, uint64_t room) { return e && *e ? atoi(e) > 0 : room && pool + host > room; }
// A new file of this process's own, never a link's target (O_EXCL, O_NOFOLLOW): one a dead process with the same number left is replaced
static int guest_file_open(const char *path) {
    const int fl = O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC;
    for (int i = 0;; i++) {
#if TARGET_OS_IPHONE
        // Protection class C (PROTECTION_CLASS_C, which the SDK's headers do not name), whose key stays from the first unlock until the phone restarts; also the class an app's files get by default, hence the plain open
        int fd = open_dprotected_np(path, fl, 3, 0, 0600);
        if (fd < 0 && errno != EEXIST) fd = open(path, fl, 0600);
#else
        int fd = open(path, fl, 0600);
#endif
        if (fd >= 0 || errno != EEXIST || i) return fd;
        unlink(path);
    }
}
#if TARGET_OS_IPHONE
// Class C or D, setting C while the file is empty when it has another one; 0 with the class in why otherwise
static int guest_file_class(int fd, char *why, size_t nwhy) {
    int was = fcntl(fd, F_GETPROTECTIONCLASS), cls = was, err = 0;
    if (cls != 3 && cls != 4) {
#ifdef F_SETPROTECTIONCLASS
        err = fcntl(fd, F_SETPROTECTIONCLASS, 3) ? errno : 0;
        cls = fcntl(fd, F_GETPROTECTIONCLASS);
#else
        err = ENOTSUP;   // an SDK without F_SETPROTECTIONCLASS
#endif
    }
    if (cls == 3 || cls == 4) return 1;
    snprintf(why, nwhy, "protection class %d, not C (3) or D (4), and %d after setting C (errno %d)", was, cls, err);
    return 0;
}
#endif
// Decide once per process whether guest memory (both giant module .bss and g_as) goes in sparse files and load the shared settings
static int guest_file_decide(void) {
    pthread_mutex_lock(&g_gf_bss_mu);
    if (g_gf_decided) { int w = g_gf_want; pthread_mutex_unlock(&g_gf_bss_mu); return w; }
    const char *e = getenv("DM_GUEST_FILE"), *d = getenv("DM_GUEST_FILE_DIR"), *mf = getenv("DM_GUEST_FILE_MIN_FREE");
#if TARGET_OS_IPHONE
    const double G = 1073741824.0;
    uint64_t room = os_proc_available_memory(), host = guest_file_admission_margin(DM_GAME_APP_POOL);
    int want = guest_file_wanted(e, DM_GAME_APP_POOL, host, room);
    LOG("[mem] guest memory: memory pool %.2f GB and the host's margin %.2f GB (%s), room to the memory limit %.2f GB, DM_GUEST_FILE %s: %s", DM_GAME_APP_POOL / G, host / G,
        getenv("DM_GUEST_FILE_HOST") && *getenv("DM_GUEST_FILE_HOST") ? "DM_GUEST_FILE_HOST" : "half the pool", room / G, e && *e ? e : "unset", want ? "in files" : "anonymous");
#else
    int want = guest_file_wanted(e, DM_GAME_APP_POOL, guest_file_admission_margin(DM_GAME_APP_POOL), 0);   // no limit known: only the switch
#endif
    if (want) {
        g_gf_min_free = mf && *mf ? env_size("DM_GUEST_FILE_MIN_FREE", 0, 0x100000) : (uint64_t)2 << 30;
        g_gf_chunk_pref = env_size("DM_GUEST_FILE_CHUNK", (size_t)64 << 20, 0x100000);
#if TARGET_OS_IPHONE
        // Default 128 MB chunks on iOS: breaks up XNU's 30 s periodic vnode dirty-page flush lock (72-125 ms stalls with 1 GB chunks -> eliminated with 128 MB chunks).
        if (!g_gf_chunk_pref) g_gf_chunk_pref = (size_t)128 << 20;
#else
        if (!g_gf_chunk_pref) g_gf_chunk_pref = (size_t)1 << 30;
#endif
        { const char *pu = getenv("DM_GUEST_FILE_PUNCH"); if (pu && *pu) g_gf_punch = atoi(pu) > 0; }
        if (d && *d) snprintf(g_gf_dir, sizeof g_gf_dir, "%s", d);
        else if (!confstr(_CS_DARWIN_USER_TEMP_DIR, g_gf_dir, sizeof g_gf_dir)) {
            LOG("[RED] [mem] guest memory: anonymous (DM_GUEST_FILE: no temporary folder, errno %d)", errno);
            want = 0;
        }
    }
    g_gf_want = want;
    g_gf_decided = 1;
    pthread_mutex_unlock(&g_gf_bss_mu);
    return want;
}
// Map [base, base + total) over n sparse unlinked files of chunk bytes (the last holding the rest) with protection prot:
// returns 1 with the open descriptors in fds; 0 with why filled in, every file closed, and any already-mapped prefix restored to anonymous memory with prot
static int guest_files_map_range(const char *tag, uint8_t *base, size_t total, int prot, size_t chunk, int n, int *fds, struct statfs *fs, char *why, size_t nwhy) {
    const double G = 1073741824.0; char path[1100]; int made = 0, ok = 1; size_t mapped = 0;
    const char *sep = g_gf_dir[0] && g_gf_dir[strlen(g_gf_dir) - 1] == '/' ? "" : "/";
    for (int k = 0; ok && k < n; k++) {
        if (tag && *tag) snprintf(path, sizeof path, "%s%sguest-%d-%s-%d.mem", g_gf_dir, sep, (int)getpid(), tag, k);
        else snprintf(path, sizeof path, "%s%sguest-%d-%d.mem", g_gf_dir, sep, (int)getpid(), k);
        if ((fds[k] = guest_file_open(path)) < 0) { snprintf(why, nwhy, "cannot create %s, errno %d", path, errno); ok = 0; break; }
        made++;
        if (unlink(path)) { snprintf(why, nwhy, "cannot unlink %s, errno %d", path, errno); ok = 0; break; }
#if TARGET_OS_IPHONE
        ok = guest_file_class(fds[k], why, nwhy);
#endif
    }
    if (ok && fstatfs(fds[0], fs)) { snprintf(why, nwhy, "cannot read their disk's free space, errno %d", errno); ok = 0; }
    if (ok) {
#if TARGET_OS_IPHONE
        uint64_t want = g_gf_min_free;   // under it guest_file_thread would stop the game at once
#else
        uint64_t want = g_gf_min_free + ((uint64_t)8 << 30);
#endif
        double avail = (double)fs->f_bavail * fs->f_bsize, imp = avail < want ? guest_file_free_important() : -1;   // the purgeable space counts as in guest_file_thread
        if (avail < want && (imp < want || avail < g_gf_min_free / 2.0)) { snprintf(why, nwhy, "%.1f GB free on their disk (%.1f with what the system can purge), under %.1f", avail / G, imp / G, want / G); ok = 0; }
    }
    for (int k = 0; ok && k < n; k++) {
        size_t sz = k == n - 1 ? total - (size_t)k * chunk : chunk; uint8_t *at = base + (size_t)k * chunk;
        if (ftruncate(fds[k], (off_t)sz)) { snprintf(why, nwhy, "cannot size file %d to %.2f GB, errno %d", k, sz / G, errno); ok = 0; }
        else if (mmap(at, sz, prot, MAP_SHARED | MAP_FIXED, fds[k], 0) != at) { snprintf(why, nwhy, "cannot map file %d, errno %d", k, errno); ok = 0; }
        else mapped += sz;
    }
    if (ok) return 1;
    for (int k = 0; k < made; k++) close(fds[k]);
    if (mapped && mmap(base, mapped, prot, MAP_PRIVATE | MAP_ANON | MAP_FIXED, -1, 0) != base)
        die("restore anonymous range after DM_GUEST_FILE failure (errno %d)", errno);
    return 0;
}
static size_t guest_file_chunk_for(size_t total, int *n_out) {
    size_t chunk = g_gf_chunk_pref;
    size_t max_files = GF_MAX;
    struct rlimit rl;
    if (!getrlimit(RLIMIT_NOFILE, &rl) && rl.rlim_cur != RLIM_INFINITY) {
        size_t cap = (size_t)(rl.rlim_cur / 4);
        if (cap < 16) cap = 16;
        if (cap < max_files) max_files = cap;
    }
    if ((total + chunk - 1) / chunk > max_files) chunk = ((total + max_files - 1) / max_files + 0xfffff) & ~(size_t)0xfffff;
    *n_out = (int)((total + chunk - 1) / chunk);
    return chunk;
}
// Back a front-patch module's giant .bss ([base, base + len), 16 KB host-page aligned) with sparse unlinked guest files when DM_GUEST_FILE is active.
int dm_guest_file_map_bss(const char *name, void *base, size_t len) {
    if (!base || !len) return 0;
    size_t pg = (size_t)getpagesize();
    if (((uintptr_t)base & (pg - 1)) || (len & (pg - 1))) {
        LOG("[RED] [mem] guest memory (%s bss): anonymous (DM_GUEST_FILE: range %p+%#zx is not %zu-byte aligned)", name ? name : "mod", base, len, pg);
        return 0;
    }
    if (!guest_file_decide()) return 0;
    if (atomic_load_explicit(&g_gf_nbss, memory_order_acquire) >= GF_BSS_MAX) {
        LOG("[RED] [mem] guest memory (%s bss): anonymous (DM_GUEST_FILE: more than %d file-backed module bss ranges)", name ? name : "mod", GF_BSS_MAX);
        return 0;
    }
    int n = 0; size_t chunk = guest_file_chunk_for(len, &n);
    int *fds = calloc((size_t)n, sizeof *fds);
    if (!fds) { LOG("[RED] [mem] guest memory (%s bss): anonymous (DM_GUEST_FILE: out of memory)", name ? name : "mod"); return 0; }
    char tag[64], why[1400]; struct statfs fs;
    snprintf(tag, sizeof tag, "bss-%s", name && *name ? name : "mod");
    if (!guest_files_map_range(tag, (uint8_t *)base, len, PROT_READ | PROT_WRITE, chunk, n, fds, &fs, why, sizeof why)) {
        free(fds);
        LOG("[RED] [mem] guest memory (%s bss): anonymous (DM_GUEST_FILE: %s)", name ? name : "mod", why);
        return 0;
    }
    pthread_mutex_lock(&g_gf_bss_mu);
    int idx = atomic_load_explicit(&g_gf_nbss, memory_order_relaxed);
    if (idx >= GF_BSS_MAX) {
        pthread_mutex_unlock(&g_gf_bss_mu);
        for (int k = 0; k < n; k++) close(fds[k]);
        free(fds);
        if (mmap(base, len, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON | MAP_FIXED, -1, 0) != base)
            die("restore anonymous bss range after table limit (errno %d)", errno);
        LOG("[RED] [mem] guest memory (%s bss): anonymous (DM_GUEST_FILE: more than %d file-backed module bss ranges)", name ? name : "mod", GF_BSS_MAX);
        return 0;
    }
    g_gf_bss[idx] = (gf_bss_t){(uint8_t *)base, len, chunk, n, fds};
    atomic_store_explicit(&g_gf_nbss, idx + 1, memory_order_release);
    pthread_mutex_unlock(&g_gf_bss_mu);
    const double G = 1073741824.0;
    double avail = (double)fs.f_bavail * fs.f_bsize, imp = guest_file_free_important();
    size_t shown_chunk = (n == 1 && len < chunk) ? len : chunk;
    LOG("[mem] guest memory (%s bss): %d files of %.2f GB in %s (unlinked, sparse, shared), %.2f GB in all, on the %s volume, %.1f GB free on it (%.1f with what the system can purge)",
        name ? name : "mod", n, shown_chunk / G, g_gf_dir, len / G, fs.f_fstypename, avail / G, imp / G);
    return 1;
}
static void guest_file_init(void) {
    if (!guest_file_decide()) return;
    int n = 0; size_t chunk = guest_file_chunk_for(g_reserve, &n);
    char why[1400]; struct statfs fs;
    if (!guest_files_map_range(NULL, g_as, g_reserve, PROT_NONE, chunk, n, g_gf_tab, &fs, why, sizeof why)) {
        LOG("[RED] [mem] guest memory: anonymous (DM_GUEST_FILE: %s)", why);
        return;
    }
    g_gf_n = n; g_gf_chunk = chunk;
    const double G = 1073741824.0;
    double avail = (double)fs.f_bavail * fs.f_bsize, imp = guest_file_free_important(), most = avail > imp ? avail : imp;
    LOG("[mem] guest memory: %d files of %.2f GB in %s (unlinked, sparse, shared), %.2f GB in all, on the %s volume, %.1f GB free on it (%.1f with what the system can purge); holes punched where the game gives memory back: %s",
        n, chunk / G, g_gf_dir, g_reserve / G, fs.f_fstypename, avail / G, imp / G, g_gf_punch ? "on" : "off (DM_GUEST_FILE_PUNCH=0)");
    // The files take up to what the game touches, at most about its memory pool while what it gives back is punched out
    if (g_gf_min_free && most < DM_GAME_APP_POOL + g_gf_min_free)
        LOG("[RED] [mem] guest file: the files may take up to the memory pool, %.1f GB, and %.1f GB is free: the game is stopped if under %.1f GB is left", DM_GAME_APP_POOL / G, most / G, g_gf_min_free / G);
    if (strcmp(fs.f_fstypename, "apfs") || !(fs.f_flags & MNT_LOCAL)) LOG("[RED] [mem] guest file: not on a local APFS volume, where it may not be sparse, or be slow");
}

static void *alias_windows_thread(void *arg);
static void *regions_thread(void *arg);

#define IOS_PROBE_ALIAS    UINT64_C(0x400000000)   // 16 GiB alias target when iOS provides large VA
#define IOS_PROBE_HEADROOM UINT64_C(0x400000000)   // 16 GiB contiguous VA headroom verified beside the guest block

#if TARGET_OS_IPHONE
static int ios_alias_expand_allowed(const char *alias_env, uint64_t sys_resource, size_t base_alias) {
    return !(alias_env && *alias_env) && sys_resource != 0 && base_alias > 0x10000000 && base_alias < IOS_PROBE_ALIAS;
}
static int ios_stack_expand_allowed(const char *stack_env, size_t base_stack) {
    return !(stack_env && *stack_env) && base_stack < DM_SWITCH_STACK;
}
static int ios_heap_expand_allowed(int ounce, size_t base_heap, size_t want_heap) {
    return ounce && !DM_GAME_MEM_39BIT && want_heap > base_heap;
}
#endif
static uint8_t *try_probe_guest_as(size_t heap, size_t stack, size_t alias,
                                   size_t *heap_out, size_t *stack_out, size_t *alias_out) {
    if (heap > SIZE_MAX - 0x10000000) return MAP_FAILED;
    size_t stack_off = 0x10000000 + heap;
    if (stack_off > SIZE_MAX - stack || alias > SIZE_MAX - (stack_off + stack)) return MAP_FAILED;
    size_t need = stack_off + stack + alias;
    if (IOS_PROBE_HEADROOM > SIZE_MAX - need) return MAP_FAILED;
    void *probe = mmap(NULL, need + IOS_PROBE_HEADROOM, PROT_NONE, MAP_PRIVATE | MAP_ANON, -1, 0);
    if (probe == MAP_FAILED) return MAP_FAILED;
    if (munmap((uint8_t *)probe + need, IOS_PROBE_HEADROOM))
        die("trim iOS VA probe headroom (errno %d)", errno);
    *heap_out = heap;
    *stack_out = stack;
    *alias_out = alias;
    return probe;
}
static uint8_t *reserve_guest_as(size_t base_heap, size_t want_heap_target, size_t base_stack, size_t base_alias,
                                 int expand_heap, int expand_stack, int expand_alias,
                                 size_t *heap_out, size_t *stack_out, size_t *alias_out) {
    size_t want_heap = expand_heap && want_heap_target > base_heap ? want_heap_target : base_heap;
    size_t want_stack = expand_stack && base_stack < DM_SWITCH_STACK ? DM_SWITCH_STACK : base_stack;
    size_t want_alias = expand_alias && base_alias < IOS_PROBE_ALIAS ? IOS_PROBE_ALIAS : base_alias;
    if (want_heap > base_heap || want_stack > base_stack || want_alias > base_alias) {
        uint8_t *probe = try_probe_guest_as(want_heap, want_stack, want_alias, heap_out, stack_out, alias_out);
        if (probe != MAP_FAILED) return probe;
        // Prioritize expanding the Switch 2 heap region even when full stack/alias expansion cannot fit.
        if (want_heap > base_heap && (want_stack > base_stack || want_alias > base_alias)) {
            probe = try_probe_guest_as(want_heap, base_stack, base_alias, heap_out, stack_out, alias_out);
            if (probe != MAP_FAILED) return probe;
        }
    }
    if (base_heap > SIZE_MAX - 0x10000000) die("guest address-space reservation is too large");
    size_t stack_offset = 0x10000000 + base_heap;
    if (stack_offset > SIZE_MAX - base_stack || base_alias > SIZE_MAX - (stack_offset + base_stack))
        die("guest address-space reservation is too large");
    *heap_out = base_heap;
    *stack_out = base_stack;
    *alias_out = base_alias;
    return mmap(NULL, stack_offset + base_stack + base_alias, PROT_NONE, MAP_PRIVATE | MAP_ANON, -1, 0);
}

#ifndef DM_GAME_MEM_39BIT
#define DM_GAME_MEM_39BIT 0
#endif
#if !TARGET_OS_IPHONE
// mem_39bit: titles that tag or select allocators by address bits 16-38 (e.g. CryEngine lock-free lists, Frostbite in EA SPORTS FC 26)
// require the guest block to stay below 2^39. Try the largest alias size in [floor, want] that fits below 2^39 via a 4 GiB hint.
static uint8_t *reserve_below_2_39(size_t front, size_t padding, size_t want, size_t floor, size_t *alias_out) {
    const uint64_t top = UINT64_C(1) << 39, lo_hint = UINT64_C(4) << 30;
    size_t sizes[] = {want, (size_t)32 << 30, (size_t)16 << 30, (size_t)8 << 30, (size_t)4 << 30, (size_t)2 << 30, floor};
    size_t tried = 0;
    for (size_t k = 0; k < sizeof sizes / sizeof *sizes; k++) {
        size_t a = sizes[k];
        if (a > want || a < floor || (tried && a >= tried)) continue;
        tried = a;
        if (front > SIZE_MAX - a || padding > SIZE_MAX - (front + a)) continue;
        size_t total = front + a + padding;
        if ((uint64_t)total > top - lo_hint) continue;
        uint8_t *p = mmap((void *)(uintptr_t)lo_hint, total, PROT_NONE, MAP_PRIVATE | MAP_ANON, -1, 0);
        if (p == MAP_FAILED) continue;
        if ((uint64_t)(uintptr_t)p <= top - (uint64_t)total) { *alias_out = a; return p; }
        munmap(p, total);
    }
    return MAP_FAILED;
}
#endif

static void fast_info_populate(void);
__attribute__((weak)) void dm_clock_fast_refresh(void) {}
__attribute__((weak)) int guest_clock_pinned(void) { return 0; }

static void mem_init_once(void) {
    size_t pg = (size_t)getpagesize();
    if (RESERVE < 0x10000000 || DM_GAME_MEM_ALIAS > RESERVE - 0x10000000 ||
        DM_GAME_MEM_STACK > RESERVE - 0x10000000 - DM_GAME_MEM_ALIAS ||
        ((RESERVE | DM_GAME_MEM_ALIAS | DM_GAME_MEM_STACK) & (pg - 1)))
        die("guest address-space profile has invalid native boundaries");
    size_t base_heap = RESERVE - DM_GAME_MEM_ALIAS - DM_GAME_MEM_STACK - 0x10000000;
    size_t heap_cap = base_heap;
    size_t base_stack = dm_stack_size(), stack = base_stack;
    size_t base_alias = dm_alias_size_for(dm_sdk_ounce()), alias = base_alias;
#if TARGET_OS_IPHONE
    size_t want_heap_target = ((size_t)DM_GAME_APP_POOL + pg - 1) & ~(pg - 1);
    int expand_heap = ios_heap_expand_allowed(dm_sdk_ounce(), base_heap, want_heap_target);
    int expand_stack = ios_stack_expand_allowed(getenv("DM_STACK_SIZE"), base_stack);
    int expand_alias = ios_alias_expand_allowed(getenv("DM_ALIAS_SIZE"), DM_GAME_SYS_RESOURCE, base_alias);
#else
    size_t want_heap_target = base_heap;
    int expand_heap = 0, expand_stack = 0, expand_alias = 0;
#endif
    int below_39 = 0;
    g_as = MAP_FAILED;
#if !TARGET_OS_IPHONE
    if (DM_GAME_MEM_39BIT) {
        size_t stack_offset = 0x10000000 + base_heap;
        const char *as = getenv("DM_ALIAS_SIZE");
        size_t floor = (as && *as) ? base_alias : (DM_GAME_MEM_ALIAS < base_alias ? DM_GAME_MEM_ALIAS : base_alias);
        g_as = reserve_below_2_39(stack_offset + base_stack, 0, base_alias, floor, &alias);
        // The Mac's extra stack space can push even the smallest alias layout past bit 39.
        // Give up that extra space before giving up the address limit. Keep explicit sizes exact.
        const char *ss = getenv("DM_STACK_SIZE");
        for (size_t s = base_stack; g_as == MAP_FAILED && !(ss && *ss) && s > DM_GAME_MEM_STACK; ) {
            s = s / 2 < DM_GAME_MEM_STACK ? DM_GAME_MEM_STACK : s / 2;
            g_as = reserve_below_2_39(stack_offset + s, 0, floor, floor, &alias);
            if (g_as != MAP_FAILED) stack = s;
        }
        if (g_as == MAP_FAILED) LOG("[RED] [mem] mem_39bit: no room below 2^39 for the heap, stacks and a %.2f GB alias region; the block may cross the game's address limit", floor / 1073741824.0);
        else below_39 = 1, LOG("[mem] mem_39bit: the heap, stacks and a %.2f GB alias region (of %.2f GB) stay below 2^39, which the game's pointers need", alias / 1073741824.0, base_alias / 1073741824.0);
    }
#endif
    if (g_as == MAP_FAILED) g_as = reserve_guest_as(base_heap, want_heap_target, base_stack, base_alias, expand_heap, expand_stack, expand_alias, &heap_cap, &stack, &alias);
    size_t stack_offset = 0x10000000 + heap_cap;
    size_t alias_offset = stack_offset + stack;
    g_reserve = alias_offset + alias;
    if (g_as == MAP_FAILED) die("reserve guest AS");
    dm_guest_as_base = (uintptr_t)g_as;
    __atomic_store_n(&dm_guest_as_size, g_reserve, __ATOMIC_RELEASE);
    guest_file_init();
    g_heap  = g_as + 0x10000000; g_heap_cap = heap_cap;
    g_stack = g_heap + g_heap_cap; g_stack_cap = stack;
    g_alias = g_stack + g_stack_cap; g_alias_cap = alias;
    if (!(g_alias_bits = calloc((g_alias_cap >> 18) + 1, sizeof *g_alias_bits))) die("alias region page bitmap calloc");
    if (!(g_alias_exposed = calloc(g_alias_cap / pg / 64 + 1, sizeof *g_alias_exposed))) die("alias exposure bitmap calloc");
    if (!(g_alias_rel = calloc(g_alias_cap / pg / 64 + 1, sizeof *g_alias_rel)) || !(g_alias_aged = calloc(g_alias_cap / pg / 64 + 1, sizeof *g_alias_aged))) die("alias release bitmap calloc");
    g_as_nslices = (size_t)((g_reserve + GF_SLICE_BYTES - 1u) >> GF_SLICE_SHIFT);
    if (!(g_as_slices = calloc((g_as_nslices + 63u) / 64u + 1u, sizeof *g_as_slices))) die("AS slice bitmap calloc");
    g_big_bss_bytes = big_bss_bytes();
    g_big_bss_cached = g_nmod > 0;
    fast_info_populate();
    dm_clock_fast_refresh();
    atomic_store_explicit(&g_mem_ready, 1, memory_order_release);
    if (dm_guest_file_active()) {
        pthread_t th; int rc = pthread_create(&th, NULL, guest_file_thread, NULL);
        if (!rc) pthread_detach(th);
        else LOG("[RED] [mem] guest file: no thread to watch it (error %d): no 10-s line, and nothing stops the game when its disk fills", rc);
    }
    LOG("guest AS %p +%#llx  heap %p +%#llx alias %p +%#llx (%.2f GB) stack %p +%#llx (%.2f GB)",
        g_as, (unsigned long long)g_reserve, g_heap, (unsigned long long)g_heap_cap,
        g_alias, (unsigned long long)g_alias_cap, g_alias_cap / 1073741824.0,
        g_stack, (unsigned long long)g_stack_cap, g_stack_cap / 1073741824.0);
    if (heap_cap != base_heap && !below_39)
        LOG("[mem] iOS heap region expanded %.2f GB -> %.2f GB (block %.2f GB)",
            base_heap / 1073741824.0, heap_cap / 1073741824.0, g_reserve / 1073741824.0);
    if (alias != base_alias && !below_39)
        LOG("[mem] iOS alias region expanded %.2f GB -> %.2f GB (block %.2f GB; DM_ALIAS_SIZE overrides)",
            base_alias / 1073741824.0, alias / 1073741824.0, g_reserve / 1073741824.0);
    if (stack != base_stack && !below_39)
        LOG("[mem] iOS stack region expanded %.2f GB -> %.2f GB (block %.2f GB; DM_STACK_SIZE overrides)",
            base_stack / 1073741824.0, stack / 1073741824.0, g_reserve / 1073741824.0);
    if ((uint64_t)(uintptr_t)g_alias > UINT64_C(1) << 39) LOG("[mem] the heap and stacks reach past 2^39, which a Switch's addresses never do: a crash on a cut-off pointer points here (DM_ALIAS_SIZE=<profile's mem_alias> keeps them lower)");
    const char *aw = getenv("DM_ALIAS_WINDOWS");
    if (aw && atoi(aw) > 0) { pthread_t th; if (!pthread_create(&th, NULL, alias_windows_thread, (void *)(uintptr_t)atoi(aw))) pthread_detach(th); }
    const char *rf = getenv("DM_REGIONS");
    if (rf && *rf) { pthread_t th; if (!pthread_create(&th, NULL, regions_thread, (void *)rf)) pthread_detach(th); }
    if (dm_mem_ready_hook) dm_mem_ready_hook();   // after the block: a mapping made now (the bundled pipeline archive's, 4.6 GB for Ocarina of Time) cannot take the room it needs
}
void (*dm_mem_ready_hook)(void);
static void mem_init(void) {
    static pthread_once_t once = PTHREAD_ONCE_INIT;
    pthread_once(&once, mem_init_once);
}

// Application memory pool = the 3285 MB the Switch (4 GB model) gives applications. At startup (main+0x1b66160) the game sets the whole total reported by QueryMemoryInfo as the heap, retrying with 2 MB less on failure,
// and hands the whole block to its own StandardAllocator (main+0x32137a0) -- so heap size = pool − image footprint, it has only as much as the host reports.
// Previously 3 GB was reported here and SetHeapSize never failed: the heap was about 150 MB smaller than on the real device, at the run entry peak the main heap had only about 18 MB left, and under high local load a timing shift made a 128 KB request return null,
// which the guest writes to without a null check (CRASH main+0x1b36138, re-verified after merge with inv_tap).
#define APP_POOL DM_GAME_APP_POOL   // game profile app_pool (Mario 0xCD500000)
// Original Switch NSO image size of one module (text + ro + data + bss, 16 KB aligned), excluding the host key/state pages and rewriter patch areas
// (trampolines, gates, x18_rename loop copies). On Horizon only the guest image counts against the application pool; front-patch (patch_off < 0) modules already left
// their front patch area out of m->size, and excluding appended / back patch areas keeps rewriter growth from failing SetHeapSize (Hyrule Warriors: Age of Imprisonment).
static size_t mod_image_bytes(const module_t *m) {
    if (m->key_page_off && m->key_page_off <= m->size) return (size_t)m->key_page_off;
    if (m->patch_off > 0 && (size_t)m->patch_off <= m->size) return (size_t)m->patch_off;
    return m->size > m->back_len ? m->size - m->back_len : 0;
}
static size_t image_bytes(void) { size_t n = 0; for (int i = 0; i < g_nmod; i++) if (!g_mod[i].nro) n += mod_image_bytes(&g_mod[i]);   // an NRO lives in memory the game allocated (its image and bss buffers)
    return (n + 0x1fffff) & ~(size_t)0x1fffff; }
// Giant bss (modules with the patch area before the base, patch_nso.py FAR): the image bytes beyond the file part. Used memory was reported as "heap + 64 MB", where the 64 MB covers ordinary modules' code and data (Mario's two modules are about 74 MB together,
// and the heap it opens = pool − 64 MB − 1.75 GB virtual address memory − 1 MB = 0x5be00000, as on hardware); Metroid Dread's main has about 1.8 GB of bss, the engine's static heap, which the Switch counts as used;
// without it the game asks for pool − 64 MB = 3.15 GB of heap
// Like image_bytes, exclude NROs: their buffers already belong to the game's heap. Counting every offline-mapped NRO's bss made FFX/X-2's used memory exceed its pool before any LoadModule.
static size_t big_bss_bytes(void) {
    size_t n = 0;
    for (int i = 0; i < g_nmod; i++) if (!g_mod[i].nro && g_mod[i].patch_off < 0) {
        size_t img = mod_image_bytes(&g_mod[i]);
        if (img > g_mod[i].file_image_len) n += img - g_mod[i].file_image_len;
    }
    return n;
}

// For memory accounting (memstat.m): the range of the whole guest address space block (base = NULL when not initialized)
void svc_guest_range(uint8_t **base, size_t *size) { *base = g_as; *size = g_reserve; }
void svc_alias_range(uint8_t **base, size_t *size) { *base = g_alias; *size = g_alias_cap; }   // the alias region (GetInfo's), NULL before mem_init

enum { I_CoreMask=0, I_PriorityMask=1, I_AliasAddr=2, I_AliasSize=3, I_HeapAddr=4, I_HeapSize=5,
       I_TotalMem=6, I_UsedMem=7, I_DebuggerAttached=8, I_ResourceLimit=9, I_IdleTick=10, I_RandomEntropy=11,
       I_AslrAddr=12, I_AslrSize=13, I_StackAddr=14, I_StackSize=15, I_SysResTotal=16, I_SysResUsed=17,
       I_ProgramId=18, I_InitProcIdRange=19, I_UserExcAddr=20, I_TotalNonSys=21, I_UsedNonSys=22, I_IsApplication=23, I_FreeThreadCount=24,
       I_ThreadTickCount=25, I_IsSvcPermitted=26, I_IoRegionHint=27, I_AliasExtraSize=28,
       I_RemoteAddr=29, I_RemoteSize=30, I_RemoteUsage0=31, I_RemoteUsage1=32, I_PageSize=33, I_TransferMemoryHint=34,
       I_AddressSpaceSize=36, I_ShadowStackAddr=37, I_ShadowStackSize=38, I_ThreadTickCountDeprecated=0xf0000002u };

// Constant GetInfo (0x29) fast table read by entry.S _dm_fast_gate for immutable id < 32.
// Populated once at the end of mem_init_once() before publishing dm_fast_info_mask with release semantics.
// Both symbols occupy full 128-byte Apple Silicon cache lines so adjacent mutable globals cannot false-share them.
_Alignas(128) uint64_t dm_fast_info_val[32];
typedef union { _Atomic uint32_t val; char pad[128]; } dm_fast_info_mask_line_t;
_Static_assert(sizeof(dm_fast_info_mask_line_t) == 128 && offsetof(dm_fast_info_mask_line_t, val) == 0,
               "dm_fast_info_mask must occupy a full 128-byte cache line");
__attribute__((aligned(128), used)) dm_fast_info_mask_line_t dm_fast_info_mask_slot_ __asm__("_dm_fast_info_mask") = {0};
#define dm_fast_info_mask (dm_fast_info_mask_slot_.val)
static _Alignas(0x1000) uint8_t g_user_exc_ctx[0x1000];
static uint64_t svc_program_id(void) {
    static _Atomic uint64_t pid;
    uint64_t v = atomic_load_explicit(&pid, memory_order_relaxed);
    if (!v) {
        const char *e = getenv("DM_PROGRAM_ID");
        v = e ? strtoull(e, NULL, 16) : DM_GAME_PROGRAM_ID;
        atomic_store_explicit(&pid, v, memory_order_relaxed);
    }
    return v;
}
static void fast_info_populate(void) {
    uint32_t m = 0;
    #define FI_SET(id, val) do { dm_fast_info_val[(id)] = (uint64_t)(val); m |= 1u << (id); } while (0)
    FI_SET(I_CoreMask, DM_GAME_APP_CORES > 0 && DM_GAME_APP_CORES <= 6 ? (1ull << DM_GAME_APP_CORES) - 1 : dm_sdk_ounce() ? 0x3f : 0x7);
    FI_SET(I_PriorityMask, 0);
    FI_SET(I_AliasAddr, (uintptr_t)g_alias);
    FI_SET(I_AliasSize, g_alias_cap);
    FI_SET(I_HeapAddr, (uintptr_t)g_heap);
    FI_SET(I_HeapSize, g_heap_cap);
    FI_SET(I_TotalMem, APP_POOL);
    FI_SET(I_DebuggerAttached, 0);
    FI_SET(I_AslrAddr, (uintptr_t)g_as);
    FI_SET(I_AslrSize, g_reserve);
    FI_SET(I_StackAddr, (uintptr_t)g_stack);
    FI_SET(I_StackSize, g_stack_cap);
    FI_SET(I_SysResTotal, DM_GAME_SYS_RESOURCE);
    FI_SET(I_SysResUsed, DM_GAME_SYS_RESOURCE ? 0x400000 : 0);
    FI_SET(I_ProgramId, svc_program_id());
    FI_SET(I_UserExcAddr, (uintptr_t)g_user_exc_ctx);
    FI_SET(I_TotalNonSys, APP_POOL);
    FI_SET(I_IsApplication, 1);
    FI_SET(I_ThreadTickCount, 0);
    FI_SET(I_IsSvcPermitted, 0);
    FI_SET(I_IoRegionHint, 0);
    FI_SET(I_AliasExtraSize, 0);
    FI_SET(I_RemoteAddr, 0);
    FI_SET(I_RemoteSize, 0);
    FI_SET(I_RemoteUsage0, 0);
    #undef FI_SET
    atomic_store_explicit(&dm_fast_info_mask, m, memory_order_release);
}

static uint8_t g_seen[256];

// Stack destinations and their borrowed sources. Physical alias commits live in
// g_alias_bits. One lock covers memory validation, protections, copying, budgets
// and publication; QueryMemory and used-memory queries take the same snapshot.
// g_map_lock is held over a whole lookup + check + change (and over QueryMemory's reads): map_find's index is only valid under it, since map_del moves the last entry into the freed slot.
// The lock used to cover only the add and the delete, so two threads unmapping at once (stacks of exiting threads) could delete through a stale index and drop another live mapping
#define MAX_MAP 4096
static struct { uint64_t base, size, src; uint32_t state; } g_map[MAX_MAP];
static int g_nmap;
static pthread_mutex_t g_map_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_mutex_t g_gf_sweep_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_gf_punch_cv = PTHREAD_COND_INITIALIZER;
static uintptr_t g_gf_punch_lo, g_gf_punch_hi;   // guarded by g_map_lock: range currently undergoing off-lock F_PUNCHHOLE
// Punch the alias region's host pages that the game gave back before the last sweep and has not mapped again since (g_alias_aged), then age the ones given back since.
// Coalesces contiguous runs across 64-page bitmap words (capped at 64 MiB per window) under g_map_lock, then issues fcntl(F_PUNCHHOLE) outside g_map_lock while
// serializing only overlapping MapPhysicalMemory remaps via g_gf_punch_lo/hi + g_gf_punch_cv so non-overlapping guest memory SVCs never stall behind APFS I/O.
// Serialized by g_gf_sweep_mu (always taken before g_map_lock); temporarily boosts Utility/Background callers to User-Initiated to prevent priority inversion on g_map_lock.
static void guest_file_sweep(void) {
    if (!atomic_load_explicit(&g_mem_ready, memory_order_acquire) || !g_gf_punch || !g_alias_rel) return;
    size_t pg = (size_t)getpagesize(), nw = g_alias_cap / pg / 64 + 1;
    size_t max_pages = (64ull << 20) / pg;
    if (max_pages < 64) max_pages = 64;
#ifdef __APPLE__
    qos_class_t prev_qos = QOS_CLASS_DEFAULT;
    int prev_rel = 0;
    int boost_qos = (pthread_get_qos_class_np(pthread_self(), &prev_qos, &prev_rel) == 0 &&
                     (prev_qos == QOS_CLASS_UTILITY || prev_qos == QOS_CLASS_BACKGROUND));
    if (boost_qos) (void)pthread_set_qos_class_self_np(QOS_CLASS_USER_INITIATED, 0);
#endif
    pthread_mutex_lock(&g_gf_sweep_mu);
    pthread_mutex_lock(&g_map_lock);
    size_t w = 0;
    while (w < nw) {
        uint64_t a = g_alias_aged[w];
        if (!a) { g_alias_aged[w] = g_alias_rel[w]; w++; continue; }
        unsigned b = (unsigned)__builtin_ctzll(a);
        unsigned run = (a >> b) == ~UINT64_C(0) ? 64u - b : (unsigned)__builtin_ctzll(~(a >> b));
        unsigned e = b + run;
        uint64_t mask = (e == 64 ? ~UINT64_C(0) : ((UINT64_C(1) << e) - 1)) & (~UINT64_C(0) << b);
        g_alias_aged[w] &= ~mask;
        g_alias_rel[w] &= ~mask;
        size_t p0 = w * 64 + b, p1 = w * 64 + e;
        if (!g_alias_aged[w]) { g_alias_aged[w] = g_alias_rel[w]; w++; }
        if (e == 64) {
            while (w < nw && (p1 - p0) < max_pages && (g_alias_aged[w] & 1)) {
                size_t rem = max_pages - (p1 - p0);
                if (rem >= 64 && g_alias_aged[w] == ~UINT64_C(0)) {
                    g_alias_aged[w] = 0; g_alias_rel[w] = 0; p1 += 64; w++;
                    continue;
                }
                unsigned e2 = g_alias_aged[w] == ~UINT64_C(0) ? 64u : (unsigned)__builtin_ctzll(~g_alias_aged[w]);
                if ((size_t)e2 > rem) e2 = (unsigned)rem;
                uint64_t m2 = e2 == 64 ? ~UINT64_C(0) : ((UINT64_C(1) << e2) - 1);
                g_alias_aged[w] &= ~m2;
                g_alias_rel[w] &= ~m2;
                p1 += e2;
                if (!g_alias_aged[w]) { g_alias_aged[w] = g_alias_rel[w]; w++; }
                break;
            }
        }
        size_t lo_off = p0 * pg, hi_off = p1 * pg;
        if (hi_off > g_alias_cap) hi_off = g_alias_cap;
        if (hi_off > lo_off) {
            uintptr_t punch_lo = (uintptr_t)g_alias + lo_off;
            uintptr_t punch_hi = (uintptr_t)g_alias + hi_off;
            g_gf_punch_lo = punch_lo;
            g_gf_punch_hi = punch_hi;
            pthread_mutex_unlock(&g_map_lock);
            atomic_fetch_add_explicit(&g_gf_sweep_yields, 1, memory_order_relaxed);
            int ok = guest_file_punch_unlocked(punch_lo, punch_hi);
            pthread_mutex_lock(&g_map_lock);
            g_gf_last_punch_ok = ok;
            g_gf_punch_lo = 0;
            g_gf_punch_hi = 0;
            pthread_cond_broadcast(&g_gf_punch_cv);
            if (ok)
                as_slices_try_clear(punch_lo, punch_hi, atomic_load_explicit(&g_heap_cur, memory_order_relaxed), pg);
        } else if (w < nw) {
            pthread_mutex_unlock(&g_map_lock);
            atomic_fetch_add_explicit(&g_gf_sweep_yields, 1, memory_order_relaxed);
            pthread_mutex_lock(&g_map_lock);
        }
    }
    pthread_mutex_unlock(&g_map_lock);
    pthread_mutex_unlock(&g_gf_sweep_mu);
#ifdef __APPLE__
    if (boost_qos) (void)pthread_set_qos_class_self_np(prev_qos, prev_rel);
#endif
}
// One sweep now, for memory pressure or going to the background (hle_nvn.c dm_gfx_pressure, dm_gfx_trim): the same step as guest_file_thread's every 10 s, so the pages given back since the
// last sweep only age and are punched at the next. The bytes punched; 0 while the guest is anonymous
uint64_t dm_guest_file_trim(void) {
    if (!atomic_load_explicit(&g_mem_ready, memory_order_acquire) || !g_gf_n) return 0;
    uint64_t b0 = atomic_load(&g_gf_punched);
    guest_file_sweep();
    atomic_fetch_add_explicit(&g_gf_trim_seq, 1u, memory_order_release);
    return atomic_load(&g_gf_punched) - b0;
}
// Urgent trim for critical memory pressure (Wave 57): when urgent != 0, run a second sweep pass
// so newly released g_alias_rel pages are immediately aged and punched in one urgent call.
uint64_t dm_guest_file_trim_urgent(int urgent);
uint64_t dm_guest_file_trim_urgent(int urgent) {
    if (!atomic_load_explicit(&g_mem_ready, memory_order_acquire) || !g_gf_n) return 0;
    uint64_t b0 = atomic_load(&g_gf_punched);
    uint64_t r = dm_guest_file_trim();
    if (urgent != 0) {
        guest_file_sweep();
        atomic_fetch_add_explicit(&g_gf_trim_seq, 1u, memory_order_release);
        r = atomic_load(&g_gf_punched) - b0;
    }
    return r;
}
// The files' pages under [p, p + n) asked for ahead (F_RDADVISE): the kernel reads what is not in memory into the file cache and returns before the reads complete. Nothing is mapped,
// wired or dirtied (a mapped page that comes in this way stays clean), and a hole reads as a clean zero page. For a shared buffer over the files about to join the residency set (nvn_mtl.m
// fwire_advise_run: merged ranges, in batches on a queue of its own with no lock held), so the mlock calls before its commit find the pages in memory or on their way. Any thread,
// after the guest's memory is made (g_mem_ready); the files stay open for the run. The bytes asked for; 0 while the guest is anonymous or for a range outside the block
static uint64_t guest_file_advise_span(uintptr_t b0, size_t bsz, size_t chunk, const int *fds, int nfds, uintptr_t a, uintptr_t end) {
    if (!nfds || !bsz || !chunk) return 0;
    uintptr_t b1 = b0 + bsz;
    uintptr_t lo = a < b0 ? b0 : a, hi = end > b1 ? b1 : end;
    uint64_t asked = 0;
    while (lo < hi) {
        size_t off = lo - b0, k = off / chunk, in = off - k * chunk, fsz = (int)k == nfds - 1 ? bsz - k * chunk : chunk;
        size_t len = hi - lo < fsz - in ? hi - lo : fsz - in; if (len > ((size_t)1 << 30)) len = (size_t)1 << 30;   // ra_count is an int
        struct radvisory ra = {(off_t)in, (int)len};
        if (!fcntl(fds[k], F_RDADVISE, &ra)) asked += len;
        lo += len;
    }
    return asked;
}
uint64_t dm_guest_file_advise(const void *p, size_t n) {
    if (!n) return 0;
    uintptr_t a = (uintptr_t)p;
    uintptr_t end = n > UINTPTR_MAX - a ? UINTPTR_MAX : a + n;
    uint64_t asked = 0;
    if (atomic_load_explicit(&g_mem_ready, memory_order_acquire) && g_gf_n)
        asked += guest_file_advise_span((uintptr_t)g_as, g_reserve, g_gf_chunk, g_gf_tab, g_gf_n, a, end);
    int nb = atomic_load_explicit(&g_gf_nbss, memory_order_acquire);
    for (int i = 0; i < nb; i++)
        asked += guest_file_advise_span((uintptr_t)g_gf_bss[i].base, g_gf_bss[i].size, g_gf_bss[i].chunk, g_gf_bss[i].fds, g_gf_bss[i].nfds, a, end);
    return asked;
}
// Whether [p, p + n) lies in the guest's files, from the block's layout alone: 1 wholly inside a file-backed giant module .bss or the block with the guest in files, 0 wholly inside the block with the guest anonymous, -1
// not wholly inside any of them, or before the guest's memory is made (the caller asks the kernel). With the files, every page of the block is MAP_SHARED over them from guest_files_map
// to the end: what the game gives back is only protected and punched (guest_release), MapMemory copies, and nothing maps anonymous memory over them. For the residency's
// pre-wire (nvn_mtl.m fwire_range, under g_res_mu and often g_mu, for every shared buffer that joins the set): a few loads and no system call, where the kernel's look at a
// buffer's mapping took 0.1-3.7 ms an add on a 1 GB file (memory.md, "The residency commit froze over the guest's files"). Any thread, as dm_guest_file_advise
int dm_guest_file_backed(const void *p, size_t n) {
    uintptr_t a = (uintptr_t)p;
    int nb = atomic_load_explicit(&g_gf_nbss, memory_order_acquire);
    for (int i = 0; i < nb; i++) {
        uintptr_t b0 = (uintptr_t)g_gf_bss[i].base;
        if (a >= b0 && a - b0 < g_gf_bss[i].size && n <= g_gf_bss[i].size - (a - b0)) return 1;
    }
    if (!atomic_load_explicit(&g_mem_ready, memory_order_acquire)) return -1;
    uintptr_t b0 = (uintptr_t)g_as;
    if (a < b0 || a - b0 >= g_reserve || n > g_reserve - (a - b0)) return -1;
    return g_gf_n != 0;
}
// A hole-free read / write of guest heap bytes for the cheat VM (hle_cheats.c): under g_map_lock no concurrent SetHeapSize
// can mprotect the span away between the bounds check and the copy (both hold this same lock), so a live heap address cannot
// turn into a fault while the cheat VM touches it. Both return 0 when every byte was inside the currently opened (readable
// and writable) span, 1 otherwise. The address is the guest heap address the cheat VM computed (heap base + rel + offset register)
int dm_guest_heap_write(uint64_t addr, const void *src, size_t len) {
    pthread_mutex_lock(&g_map_lock);
    int out = !dm_guest_heap_readable(addr, len);
    if (!out) { dm_guest_write_prepare((void *)(uintptr_t)addr, len); memcpy((void *)(uintptr_t)addr, src, len); }
    pthread_mutex_unlock(&g_map_lock);
    return out;
}
int dm_guest_heap_read(uint64_t addr, void *out, size_t len) {
    pthread_mutex_lock(&g_map_lock);
    int bad = !dm_guest_heap_readable(addr, len);
    if (!bad) memcpy(out, (void *)(uintptr_t)addr, len);
    pthread_mutex_unlock(&g_map_lock);
    return bad;
}
static int map_find(uint64_t a, uint64_t n) {       // returns a 1-based index, 0 = no overlap; caller holds g_map_lock
    for (int i = 0; i < g_nmap; i++) if (a < g_map[i].base + g_map[i].size && g_map[i].base < a + n) return i + 1;
    return 0;
}
static void map_add(uint64_t b, uint64_t n, uint64_t src, uint32_t st) {   // caller holds g_map_lock
    if (g_nmap >= MAX_MAP) die("mapping table full");
    g_map[g_nmap++] = (typeof(g_map[0])){b, n, src, st};
}
static void map_del(int i) { g_map[i] = g_map[--g_nmap]; }   // caller holds g_map_lock

// One bit per 4 KB page of the alias region (mapped = 1): Map sets bits, Unmap clears them; returns the number of pages whose state really changed (signed: positive for Map, negative for Unmap)
static int64_t alias_pages(uint64_t off, uint64_t n, int map) {
    int64_t ch = 0;
    for (uint64_t p = off >> 12, e = (off + n + 0xFFF) >> 12; p < e; ) {
        uint64_t sh = p & 63, k = 64 - sh < e - p ? 64 - sh : e - p, m = (k == 64 ? ~0ull : (1ull << k) - 1) << sh;
        uint64_t old = map ? atomic_fetch_or(&g_alias_bits[p >> 6], m) : atomic_fetch_and(&g_alias_bits[p >> 6], ~m);
        ch += __builtin_popcountll((map ? ~old : old) & m);
        p += k;
    }
    return map ? ch : -ch;
}
// Pages of the range not mapped yet (the bitmap is left alone)
static int64_t alias_unmapped(uint64_t off, uint64_t n) {
    int64_t c = 0;
    for (uint64_t p = off >> 12, e = (off + n + 0xFFF) >> 12; p < e; ) {
        uint64_t sh = p & 63, k = 64 - sh < e - p ? 64 - sh : e - p, m = (k == 64 ? ~0ull : (1ull << k) - 1) << sh;
        c += __builtin_popcountll(~atomic_load(&g_alias_bits[p >> 6]) & m);
        p += k;
    }
    return c;
}
DM_LINE(_Atomic int64_t, g_alias_mapped);   // bytes mapped in the alias region (page bitmap)
#define g_alias_mapped (g_alias_mapped_line_.g_alias_mapped)
// What the game holds now, for the allocator retries' red line (hle_thread.c alloc_retry_note): the heap it opened, the pages mapped in its alias region, and the application pool
void svc_mem_held(uint64_t *heap, uint64_t *alias, uint64_t *pool) { *heap = atomic_load(&g_heap_cur); int64_t a = atomic_load(&g_alias_mapped); *alias = a > 0 ? (uint64_t)a : 0; *pool = APP_POOL; }

// Word-at-a-time boundaries of the bitmap run containing p (guest page index).
static uint64_t alias_mask(unsigned n) { return n == 64 ? UINT64_MAX : (UINT64_C(1) << n) - 1; }
// 64-bit word-wise bitmap operations over half-open bit range [lo, hi) with exact partial-word masking.
static inline void svc_bitmap_mark(uint64_t *bm, uint64_t lo, uint64_t hi, int set) {
    for (uint64_t b = lo; b < hi; ) {
        unsigned sh = (unsigned)(b & 63u);
        unsigned n = (unsigned)(hi - b < 64u - sh ? hi - b : 64u - sh);
        uint64_t m = alias_mask(n) << sh;
        if (set) bm[b >> 6] |= m;
        else bm[b >> 6] &= ~m;
        b += n;
    }
}
static inline int svc_bitmap_test_any(const uint64_t *bm, uint64_t lo, uint64_t hi) {
    for (uint64_t b = lo; b < hi; ) {
        unsigned sh = (unsigned)(b & 63u);
        unsigned n = (unsigned)(hi - b < 64u - sh ? hi - b : 64u - sh);
        uint64_t m = alias_mask(n) << sh;
        if (bm[b >> 6] & m) return 1;
        b += n;
    }
    return 0;
}
static inline uint64_t svc_bitmap_find_free(const uint64_t *bm, uint64_t lo, uint64_t hi) {
    for (uint64_t b = lo; b < hi; ) {
        unsigned sh = (unsigned)(b & 63u);
        unsigned n = (unsigned)(hi - b < 64u - sh ? hi - b : 64u - sh);
        uint64_t m = alias_mask(n) << sh;
        uint64_t free_bits = (~bm[b >> 6]) & m;
        if (free_bits) return (b & ~UINT64_C(63)) + (uint64_t)__builtin_ctzll(free_bits);
        b += n;
    }
    return hi;
}
static inline int svc_atomic_bitmap_test_any(const _Atomic uint64_t *bm, uint64_t lo, uint64_t hi) {
    for (uint64_t b = lo; b < hi; ) {
        unsigned sh = (unsigned)(b & 63u);
        unsigned n = (unsigned)(hi - b < 64u - sh ? hi - b : 64u - sh);
        uint64_t m = alias_mask(n) << sh;
        if (atomic_load_explicit(&bm[b >> 6], memory_order_relaxed) & m) return 1;
        b += n;
    }
    return 0;
}
// Return 1 if 64 MiB slice s of [g_as, g_as + g_reserve) still contains any live or unpunched pages.
// Caller MUST hold g_map_lock.
static int as_slice_has_live(size_t s, size_t heap_cur, size_t pg) {
    uintptr_t b0 = (uintptr_t)g_as;
    uintptr_t s_lo = b0 + ((uintptr_t)s << GF_SLICE_SHIFT);
    uintptr_t s_hi = s_lo + GF_SLICE_BYTES;
    if (s_hi > b0 + g_reserve || s_hi < s_lo) s_hi = b0 + g_reserve;
    if (heap_cur > 0) {
        uintptr_t h_lo = (uintptr_t)g_heap, h_hi = h_lo + heap_cur;
        if (s_lo < h_hi && h_lo < s_hi) return 1;
    }
    if (g_stack_cap > 0) {
        uintptr_t st_lo = (uintptr_t)g_stack, st_hi = st_lo + g_stack_cap;
        if (s_lo < st_hi && st_lo < s_hi && map_find((uint64_t)s_lo, (uint64_t)(s_hi - s_lo))) return 1;
    }
    if (g_alias_cap > 0) {
        uintptr_t a_lo = (uintptr_t)g_alias, a_hi = a_lo + g_alias_cap;
        uintptr_t o_lo = s_lo > a_lo ? s_lo : a_lo;
        uintptr_t o_hi = s_hi < a_hi ? s_hi : a_hi;
        if (o_lo < o_hi) {
            uint64_t rel_lo = (uint64_t)(o_lo - a_lo);
            uint64_t rel_hi = (uint64_t)(o_hi - a_lo);
            uint64_t gp0 = rel_lo >> 12, gp1 = (rel_hi + 0xFFFull) >> 12, gp_max = g_alias_cap >> 12;
            if (gp1 > gp_max) gp1 = gp_max;
            if (g_alias_bits && gp0 < gp1 && svc_atomic_bitmap_test_any(g_alias_bits, gp0, gp1)) return 1;
            if (g_gf_n && g_alias_rel && g_alias_aged) {
                uint64_t hp0 = rel_lo / pg, hp1 = (rel_hi + pg - 1u) / pg, hp_max = g_alias_cap / pg;
                if (hp1 > hp_max) hp1 = hp_max;
                if (hp0 < hp1 && (svc_bitmap_test_any(g_alias_rel, hp0, hp1) || svc_bitmap_test_any(g_alias_aged, hp0, hp1))) return 1;
            }
        }
    }
    return 0;
}
// Clear 64 MiB slice bits in g_as_slices for any slice overlapped by [lo, hi) that is now completely
// unmapped and punched so guest_file_dirty() skips it in O(1) without calling mincore(). Caller holds g_map_lock.
static void as_slices_try_clear(uintptr_t lo, uintptr_t hi, size_t heap_cur, size_t pg) {
    if (!g_as_slices || hi <= lo) return;
    if (g_gf_n && !g_gf_punch) return;   // unpunched file pages remain dirty in memory
    uintptr_t b0 = (uintptr_t)g_as, b1 = b0 + g_reserve;
    if (lo < b0) lo = b0;
    if (hi > b1) hi = b1;
    if (hi <= lo) return;
    size_t s0 = (size_t)((lo - b0) >> GF_SLICE_SHIFT);
    size_t s1 = (size_t)(((hi - 1u) - b0) >> GF_SLICE_SHIFT);
    if (s1 >= g_as_nslices) s1 = g_as_nslices - 1u;
    for (size_t s = s0; s <= s1; s++) {
        uint64_t bit = UINT64_C(1) << (s & 63u);
        if (!(atomic_load_explicit(&g_as_slices[s >> 6], memory_order_relaxed) & bit)) continue;
        if (!as_slice_has_live(s, heap_cur, pg)) {
            atomic_fetch_and_explicit(&g_as_slices[s >> 6], ~bit, memory_order_release);
        }
    }
}
static uint64_t alias_run_end(uint64_t p, uint64_t end, int mapped) {
    for (uint64_t first = p + 1; first < end;) {
        unsigned shift = first & 63, n = (unsigned)(end - first < 64 - shift ? end - first : 64 - shift);
        uint64_t bits = atomic_load(&g_alias_bits[first >> 6]);
        uint64_t different = (mapped ? ~bits : bits) & (alias_mask(n) << shift);
        if (different) return (first & ~UINT64_C(63)) + __builtin_ctzll(different);
        first += n;
    }
    return end;
}
static void alias_query(uint64_t addr, uint64_t *base, uint64_t *size, int *mapped) {
    uint64_t p = (addr - (uintptr_t)g_alias) >> 12, lo = p;
    *mapped = (atomic_load(&g_alias_bits[p >> 6]) >> (p & 63)) & 1;
    while (lo) {
        uint64_t first = (lo - 1) & ~UINT64_C(63);
        uint64_t bits = atomic_load(&g_alias_bits[first >> 6]);
        uint64_t different = (*mapped ? ~bits : bits) & alias_mask((unsigned)(lo - first));
        if (different) { lo = first + 64 - __builtin_clzll(different); break; }
        lo = first;
    }
    uint64_t hi = alias_run_end(p, g_alias_cap >> 12, *mapped);
    *base = (uintptr_t)g_alias + (lo << 12); *size = (hi - lo) << 12;
}
// Give guest memory back to the system: a fresh inaccessible mapping over [lo, hi), whole host pages. mprotect(PROT_NONE) alone keeps every page resident and dirty, only
// out of phys_footprint, and madvise(MADV_FREE) does nothing to pages that are not writable, though it returns 0 (1 GiB on the Mac: 1,024 MiB still resident and dirty; this: 0).
// A memory pool's no-copy buffer over the range keeps the old pages for the GPU work still using it until the buffer goes. Returns 1 when the range now holds zero pages;
// on failure the range is only inaccessible, with its old bytes.
// With the guest in files (DM_GUEST_FILE), an anonymous mapping over the range would turn it into anonymous memory, which phys_footprint charges again as soon as the game maps
// it back, so the files' range goes PROT_NONE and its blocks are punched out (guest_file_punch): the pages are dropped and the disk gets the room back. A wired page can keep its old
// bytes, so the call returns 0 and alias_initialize zeroes what does not read 0 when they are mapped again
// alias: the range lies in the alias region, where the game maps and unmaps the same ranges every frame (Zelda: about 0.5 GB a second): punching those at once would make every page fault
// in again from a hole; they are only marked (g_alias_rel), and guest_file_sweep punches those still given back after a whole sweep interval. The heap's are punched at once
static int guest_release(uintptr_t lo, uintptr_t hi, int alias) {
    if (g_gf_n) {
        if (mprotect((void *)lo, hi - lo, PROT_NONE)) die("guest_release mprotect %#lx+%#lx errno=%d", (unsigned long)lo, (unsigned long)(hi - lo), errno);
        if (g_gf_punch && !alias) guest_file_punch(lo, hi);
        else if (g_gf_punch) { size_t pg = (size_t)getpagesize(); svc_bitmap_mark(g_alias_rel, (lo - (uintptr_t)g_alias) / pg, (hi - (uintptr_t)g_alias) / pg, 1); }
        return 0;
    }
    if (mmap((void *)lo, hi - lo, PROT_NONE, MAP_PRIVATE | MAP_ANON | MAP_FIXED, -1, 0) != MAP_FAILED) return 1;
    static _Atomic int nred; if (atomic_fetch_add(&nred, 1) < 8) LOG("[RED] guest memory %#lx+%#lx not given back (errno %d): it stays resident", (unsigned long)lo, (unsigned long)(hi - lo), errno);
    if (mprotect((void *)lo, hi - lo, PROT_NONE)) die("guest_release mprotect %#lx+%#lx errno=%d", (unsigned long)lo, (unsigned long)(hi - lo), errno);
    return 0;
}
// Weak SME2 sparse-zero hooks (overridden by strong definitions in dm_copy.c / dm_copy_ssve.S when linked; no-op fallbacks keep Mach-O linking cleanly).
extern int dm_sme2_try_enter(void) __attribute__((weak));
extern void dm_sme2_leave(void) __attribute__((weak));
extern size_t dm_ssve_zero_sparse(void *p, size_t n) __attribute__((weak));
__attribute__((weak)) int dm_sme2_try_enter(void) { return 0; }
__attribute__((weak)) void dm_sme2_leave(void) {}
__attribute__((weak)) size_t dm_ssve_zero_sparse(void *p, size_t n) { (void)p; (void)n; return 0; }

// Zero the 4 KB pages [a, a + n) over the files: one that reads 0 already is left as it is, since reading a hole maps a clean zero page and dirties nothing, where the memset would dirty it and the
// kernel then write zeros back, as it would for all of a range the game mapped and unmapped without touching it
static void guest_zero(uint8_t *a, uint64_t n) {
#if defined(__aarch64__)
    if (n >= 16384u && (((uintptr_t)a | (uintptr_t)n) & 4095u) == 0 &&
        dm_sme2_try_enter && dm_sme2_leave && dm_ssve_zero_sparse && dm_sme2_try_enter()) {
        (void)dm_ssve_zero_sparse(a, (size_t)n);
        dm_sme2_leave();
        return;
    }
#endif
    for (uint8_t *e = a + n; a < e; a += 4096) {
#if defined(__aarch64__)
        uint32_t any = 0;
        for (size_t i = 0; i < 4096; i += 512) {
            uint64x2_t acc = vdupq_n_u64(0);
            const uint8_t *p = a + i;
            for (size_t j = 0; j < 512; j += 64) {
                uint64x2_t v0 = vld1q_u64((const uint64_t *)(const void *)(p + j));
                uint64x2_t v1 = vld1q_u64((const uint64_t *)(const void *)(p + j + 16));
                uint64x2_t v2 = vld1q_u64((const uint64_t *)(const void *)(p + j + 32));
                uint64x2_t v3 = vld1q_u64((const uint64_t *)(const void *)(p + j + 48));
                acc = vorrq_u64(acc, vorrq_u64(vorrq_u64(v0, v1), vorrq_u64(v2, v3)));
            }
            any = vmaxvq_u32(vreinterpretq_u32_u64(acc));
            if (any) break;
        }
        if (any) memset(a, 0, 4096);
#else
        uint64_t w[8], any = 0;
        for (size_t i = 0; !any && i < 4096; i += sizeof w) { memcpy(w, a + i, sizeof w); any = w[0] | w[1] | w[2] | w[3] | w[4] | w[5] | w[6] | w[7]; }
        if (any) memset(a, 0, 4096);
#endif
    }
}
static void alias_zero(uint64_t p, uint64_t q) {
    if (g_gf_n) guest_zero(g_alias + (p << 12), (q - p) << 12);
    else memset(g_alias + (p << 12), 0, (q - p) << 12);
}
// Initialize holes using the OLD commit bitmap. Fresh anonymous host pages stay
// lazy; after any exposure, even an untouched 4 KiB sibling may hold stale bytes.
static void alias_initialize(uint64_t off, size_t size) {
    size_t pg = (size_t)getpagesize(), ratio = pg >> 12;
    uint64_t end = (off + size) >> 12;
    for (uint64_t p = off >> 12; p < end;) {
        int mapped = (atomic_load(&g_alias_bits[p >> 6]) >> (p & 63)) & 1;
        uint64_t next = alias_run_end(p, end, mapped);
        if (!mapped) {
            uint64_t clear = p;
            for (uint64_t q = p; q < next;) {
                uint64_t host = q / ratio, stop = (host + 1) * ratio;
                if (stop > next) stop = next;
                if (!(g_alias_exposed[host >> 6] & (UINT64_C(1) << (host & 63)))) {
                    if (clear < q) alias_zero(clear, q);
                    clear = stop;
                }
                q = stop;
            }
            if (clear < next) alias_zero(clear, next);
        }
        p = next;
    }
    svc_bitmap_mark(g_alias_exposed, off / pg, (off + size - 1) / pg + 1, 1);
}
// Keep alias host-page exposure and pending-punch bitmaps synchronized whenever a remap installs
// accessible backing overlapping [g_alias, g_alias + g_alias_cap) (first reported by the S2Arm project):
// marks overlapping host pages exposed so unmapped 4 KiB siblings are zeroed rather than assumed pristine,
// and clears delayed-punch bits so live remapped pages are never discarded or zeroed. Caller holds g_map_lock.
static void alias_sync_on_remap(uintptr_t lo, uintptr_t hi) {
    if (!g_alias_cap || hi <= lo) return;
    uintptr_t a_lo = (uintptr_t)g_alias, a_hi = a_lo + g_alias_cap;
    uintptr_t o_lo = lo > a_lo ? lo : a_lo, o_hi = hi < a_hi ? hi : a_hi;
    if (o_lo >= o_hi) return;
    size_t pg = (size_t)getpagesize();
    uint64_t h0 = (uint64_t)(o_lo - a_lo) / pg;
    uint64_t h1 = (uint64_t)(o_hi - 1u - a_lo) / pg + 1u;
    if (g_alias_exposed) svc_bitmap_mark(g_alias_exposed, h0, h1, 1);
    if (g_gf_n) {
        if (g_alias_rel) svc_bitmap_mark(g_alias_rel, h0, h1, 0);
        if (g_alias_aged) svc_bitmap_mark(g_alias_aged, h0, h1, 0);
    }
}

static int memory_contains(uint64_t base, uint64_t capacity, uint64_t addr, uint64_t size) {
    return addr >= base && size <= capacity && addr - base <= capacity - size;
}
static uint32_t map_arguments(uint64_t dst, uint64_t src, uint64_t size) {
    if ((dst | src) & 0xfff) return 0xCC01;
    if (!size || (size & 0xfff)) return 0xCA01;
    if (size > UINT64_MAX - src || size > UINT64_MAX - dst) return 0xD401;
    return memory_contains((uintptr_t)g_stack, g_stack_cap, dst, size) ? 0 : 0xDC01;
}
static int map_source_busy(uint64_t addr, uint64_t size) { // g_map_lock held; nonwrapping ranges
    for (int i = 0; i < g_nmap; ++i)
        if (addr < g_map[i].src + g_map[i].size && g_map[i].src < addr + size) return 1;
    return 0;
}
// Device-shared memory. On Horizon, NVN gives a memory pool's storage to the GPU through nvmap, whose device mapping (svcMapDeviceAddressSpaceAligned, KPageTableBase::LockForMapDeviceAddressSpace)
// sets KMemoryAttribute_DeviceShared on those pages and counts each mapping. UnmapPhysicalMemory and a SetHeapSize that shrinks refuse any page with an attribute set (ResultInvalidCurrentMemory,
// 0xD401; Atmosphère's KPageTableBase::UnmapPhysicalMemory and SetHeapSize), so the pages stay mapped until the pool is finalized. Without this, the host gave such pages back (guest_release put
// fresh pages under them) while the pool's zero-copy Metal buffer still held the old ones: the CPU then wrote one copy and the GPU read the other. PR #1616 found that on Monster Jam Steel Titans 2,
// whose light-grid compute shaders read stale counts from the pool and hung the GPU. hle_nvn.c registers each pool's storage at nvnMemoryPoolInitialize and removes it at nvnMemoryPoolFinalize;
// a range registered twice (two pools over the same storage) stays shared until both are gone
typedef struct { uint64_t lo, hi, max_hi; uint32_t n; } dshare_t;
static dshare_t *g_dshare; static int g_ndshare, g_cdshare;
static pthread_mutex_t g_dshare_mu = PTHREAD_MUTEX_INITIALIZER;   // a leaf: taken under g_map_lock by the checks, alone by dm_device_share
// Lock-free 4,096-bit (512 B) coarse filter covering [0, 64 GiB) at 16 MiB/bit so non-shared unmaps reject in O(1) without acquiring g_dshare_mu.
// Addresses >= 64 GiB fall through directly to the O(log N) sorted prefix-max binary search under g_dshare_mu.
#define DSHARE_BMAP_SHIFT 24u
#define DSHARE_BMAP_WORDS 64u
#define DSHARE_BMAP_LIMIT (UINT64_C(1) << 36)   // 64 GiB = 4,096 * 16 MiB
DM_LINE_ARR(_Atomic uint64_t, g_dshare_bmap, [DSHARE_BMAP_WORDS]);
#define g_dshare_bmap (g_dshare_bmap_line_.g_dshare_bmap)
static inline void dshare_bmap_or_range(uint64_t *dst, uint64_t lo, uint64_t hi) {
    if (lo >= DSHARE_BMAP_LIMIT || hi <= lo) return;
    uint64_t cap_hi = hi <= DSHARE_BMAP_LIMIT ? hi : DSHARE_BMAP_LIMIT;
    unsigned b0 = (unsigned)(lo >> DSHARE_BMAP_SHIFT), b1 = (unsigned)((cap_hi - 1) >> DSHARE_BMAP_SHIFT);
    unsigned w0 = b0 >> 6, w1 = b1 >> 6;
    for (unsigned w = w0; w <= w1; w++) {
        unsigned lb = (w == w0) ? (b0 & 63u) : 0u;
        unsigned hb = (w == w1) ? (b1 & 63u) : 63u;
        uint64_t mask = (~UINT64_C(0) >> (63u - (hb - lb))) << lb;
        dst[w] |= mask;
    }
}
static inline void dshare_bmap_publish_or(uint64_t lo, uint64_t hi) {
    if (lo >= DSHARE_BMAP_LIMIT || hi <= lo) return;
    uint64_t cap_hi = hi <= DSHARE_BMAP_LIMIT ? hi : DSHARE_BMAP_LIMIT;
    unsigned b0 = (unsigned)(lo >> DSHARE_BMAP_SHIFT), b1 = (unsigned)((cap_hi - 1) >> DSHARE_BMAP_SHIFT);
    unsigned w0 = b0 >> 6, w1 = b1 >> 6;
    for (unsigned w = w0; w <= w1; w++) {
        unsigned lb = (w == w0) ? (b0 & 63u) : 0u;
        unsigned hb = (w == w1) ? (b1 & 63u) : 63u;
        uint64_t mask = (~UINT64_C(0) >> (63u - (hb - lb))) << lb;
        atomic_fetch_or_explicit(&g_dshare_bmap[w], mask, memory_order_release);
    }
}
static void dshare_max_hi_fixup(int from) {
    uint64_t mx = from > 0 ? g_dshare[from - 1].max_hi : 0;
    for (int i = from; i < g_ndshare; i++) {
        if (g_dshare[i].hi > mx) mx = g_dshare[i].hi;
        g_dshare[i].max_hi = mx;
    }
}
static int dshare_lower_bound(uint64_t lo, uint64_t hi) {
    int l = 0, r = g_ndshare;
    while (l < r) {
        int m = l + ((r - l) >> 1);
        if (g_dshare[m].lo < lo || (g_dshare[m].lo == lo && g_dshare[m].hi < hi)) l = m + 1;
        else r = m;
    }
    return l;
}
void dm_device_share(const void *p, uint64_t size, int share) {
    uint64_t lo = (uintptr_t)p, hi = lo + size;
    if (!size || hi < lo) return;
    pthread_mutex_lock(&g_dshare_mu);
    int pos = dshare_lower_bound(lo, hi);
    int match = pos < g_ndshare && g_dshare[pos].lo == lo && g_dshare[pos].hi == hi;
    if (share) {
        if (!match) {
            if (g_ndshare == g_cdshare) { g_cdshare = g_cdshare ? 2 * g_cdshare : 64; if (!(g_dshare = realloc(g_dshare, (size_t)g_cdshare * sizeof *g_dshare))) die("device-shared range table"); } // NOLINT(bugprone-suspicious-realloc-usage): die aborts on allocation failure
            if (pos < g_ndshare) memmove(&g_dshare[pos + 1], &g_dshare[pos], (size_t)(g_ndshare - pos) * sizeof *g_dshare);
            g_dshare[pos] = (dshare_t){lo, hi, hi, 0};
            g_ndshare++;
            dshare_max_hi_fixup(pos);
        }
        g_dshare[pos].n++;
        dshare_bmap_publish_or(lo, hi);
    } else if (match) {
        if (!--g_dshare[pos].n) {
            if (pos + 1 < g_ndshare) memmove(&g_dshare[pos], &g_dshare[pos + 1], (size_t)(g_ndshare - pos - 1) * sizeof *g_dshare);
            g_ndshare--;
            dshare_max_hi_fixup(pos);
            uint64_t tmp[DSHARE_BMAP_WORDS];
            memset(tmp, 0, sizeof tmp);
            for (int i = 0; i < g_ndshare; i++) dshare_bmap_or_range(tmp, g_dshare[i].lo, g_dshare[i].hi);
            for (unsigned w = 0; w < DSHARE_BMAP_WORDS; w++)
                atomic_store_explicit(&g_dshare_bmap[w], tmp[w], memory_order_release);
        }
    } else {
        static int nred; if (nred++ < 8) LOG("[RED] device-shared memory %#llx+%#llx removed but never registered", (unsigned long long)lo, (unsigned long long)size);
    }
    pthread_mutex_unlock(&g_dshare_mu);
}
// Whether [addr, addr + size) holds a device-shared page; says which (and what refused it) the first few times
static int device_shared(uint64_t addr, uint64_t size, const char *what) {
    if (!size || addr > UINT64_MAX - size) return 0;
    uint64_t end = addr + size;
    if (end <= DSHARE_BMAP_LIMIT) {
        unsigned b0 = (unsigned)(addr >> DSHARE_BMAP_SHIFT), b1 = (unsigned)((end - 1) >> DSHARE_BMAP_SHIFT);
        unsigned w0 = b0 >> 6, w1 = b1 >> 6;
        int maybe = 0;
        for (unsigned w = w0; w <= w1; w++) {
            unsigned lb = (w == w0) ? (b0 & 63u) : 0u;
            unsigned hb = (w == w1) ? (b1 & 63u) : 63u;
            uint64_t mask = (~UINT64_C(0) >> (63u - (hb - lb))) << lb;
            if (atomic_load_explicit(&g_dshare_bmap[w], memory_order_acquire) & mask) { maybe = 1; break; }
        }
        if (!maybe) return 0;
    }
    uint64_t lo = 0, hi = 0;
    pthread_mutex_lock(&g_dshare_mu);
    // Upper bound on lo < end: all entries at index >= hi_idx have lo >= end (cannot overlap).
    int l = 0, r = g_ndshare;
    while (l < r) {
        int m = l + ((r - l) >> 1);
        if (g_dshare[m].lo < end) l = m + 1;
        else r = m;
    }
    int hi_idx = l;
    if (hi_idx > 0 && g_dshare[hi_idx - 1].max_hi > addr) {
        // Smallest k < hi_idx with max_hi > addr is guaranteed to have g_dshare[k].hi > addr && g_dshare[k].lo < end.
        l = 0; r = hi_idx;
        while (l < r) {
            int m = l + ((r - l) >> 1);
            if (g_dshare[m].max_hi <= addr) l = m + 1;
            else r = m;
        }
        lo = g_dshare[l].lo;
        hi = g_dshare[l].hi;
    }
    pthread_mutex_unlock(&g_dshare_mu);
    static _Atomic int nlog;
    if (hi && atomic_fetch_add(&nlog, 1) < 8) LOG("[mem] %s %#llx+%#llx refused: it holds device-shared memory (an NVN memory pool's storage %#llx..%#llx), ResultInvalidCurrentMemory as on Horizon",
                                                  what, (unsigned long long)addr, (unsigned long long)size, (unsigned long long)lo, (unsigned long long)hi);
    return hi != 0;
}
// Loader text/patch seals use 16 KiB boundaries, independently of host page size.
static void module_readonly_run(uint64_t off, uint64_t start, uint64_t end,
                                uint64_t *lo, uint64_t *hi, uint64_t *perm) {
    if (start >= end) return;
    if (off < start) { if (start < *hi) *hi = start; }
    else if (off >= end) { if (end > *lo) *lo = end; }
    else { if (start > *lo) *lo = start; if (end < *hi) *hi = end; *perm &= ~UINT64_C(2); }
}
static void module_data_query(const module_t *m, uint64_t off, uint64_t *lo, uint64_t *hi, uint64_t *perm) {
    module_readonly_run(off, 0, (m->text_end + 0x3fff) & ~UINT64_C(0x3fff), lo, hi, perm);
    if (m->patch_off > 0) module_readonly_run(off, (uint64_t)m->patch_off & ~UINT64_C(0x3fff), m->size, lo, hi, perm);
    if (m->back_len) module_readonly_run(off, m->back_off, m->back_off + m->back_len, lo, hi, perm);
    module_readonly_run(off, m->key_page_off, m->key_page_off + m->key_page_size, lo, hi, perm);
}
static int map_source_backed(uint64_t src, uint64_t size) {
    if (memory_contains((uintptr_t)g_heap, g_heap_cur, src, size)) return 1;
    int dm_ue_heap_owns(uint64_t a, uint64_t n);   // Unreal's heap on a host malloc zone outside the guest block (hle_uemalloc.c): Unreal allocates its threads' stacks there
    if (dm_ue_heap_owns(src, size)) return 1;
    if (memory_contains((uintptr_t)g_alias, g_alias_cap, src, size))
        return !alias_unmapped(src - (uintptr_t)g_alias, size);
    module_t *m = module_of((void *)(uintptr_t)src);
    // Active NRO data is valid backing too (FFX/X-2's launcher allocates thread stacks from its bss). Deactivation below checks borrowers under this same lock before reload can restore it.
    if (!m || !m->loaded || !memory_contains((uintptr_t)m->base, m->size, src, size)) return 0;
    uint64_t lo = m->data_off ? m->data_off : (m->ro_off ? m->ro_off : m->text_end);
    uint64_t hi = m->patch_off > 0 ? (uint64_t)m->patch_off : m->back_len ? m->back_off : m->size;
    uint64_t off = src - (uintptr_t)m->base, perm = 3;
    module_data_query(m, off, &lo, &hi, &perm);
    return perm == 3 && hi >= lo && memory_contains(lo, hi - lo, off, size);
}
int svc_nro_deactivate(module_t *m) {
    pthread_mutex_lock(&g_map_lock);
    uint64_t base = (uintptr_t)m->base;
    for (int i = 0; i < g_nmap; i++)
        if (g_map[i].src < base + m->size && base < g_map[i].src + g_map[i].size) {
            pthread_mutex_unlock(&g_map_lock); return 0;
        }
    m->loaded = 0;
    pthread_mutex_unlock(&g_map_lock); return 1;
}
static void map_source_query(uint64_t addr, uint64_t *base, uint64_t *size, uint32_t *attr, uint64_t *perm) {
    uint64_t lo = *base, remaining = *size; // the final free page can end at 2^64
    for (int i = 0; i < g_nmap; ++i) {
        uint64_t src = g_map[i].src, end = src + g_map[i].size;
        uint64_t lower = lo, upper = remaining;
        if (addr >= src && addr < end) {
            if (src > lower) lower = src;
            if (end - lo < upper) upper = end - lo;
            *attr = 1; *perm = 0; // Locked / IsBorrowed, not PermissionLocked (bit 4)
        } else if (end <= addr && end > lower) lower = end;
        else if (src > addr && src - lo < upper) upper = src - lo;
        remaining = upper - (lower - lo); lo = lower;
    }
    *base = lo; *size = remaining;
}

// Diagnostic DM_ALIAS_WINDOWS=<window MB>: every 30 s, the mapped memory of each window of that size in the alias region (windows aligned to the size in absolute addresses, counted from the page
// bitmap; windows with nothing mapped are left out). For sizing an allocator that reserves fixed, aligned windows and commits pages from each window's start: Unreal's FMallocBinned3 takes
// 74 pools of 512 MB (Octopath Traveler 0, main+0x9f748)
static void *alias_windows_thread(void *arg) {
    uint64_t win = (uint64_t)(uintptr_t)arg << 20, a0 = (uint64_t)(uintptr_t)g_alias, a1 = a0 + g_alias_cap;
    for (;;) {
        sleep(30);
        char line[8192] = {0}; size_t o = 0; uint64_t tot = 0;
        pthread_mutex_lock(&g_map_lock);
        for (uint64_t w = a0 & ~(win - 1); w < a1 && o < sizeof line - 64; w += win) {
            uint64_t n = 0, p0 = (w > a0 ? w - a0 : 0) >> 12, p1 = ((w + win < a1 ? w + win : a1) - a0) >> 12;
            for (uint64_t p = p0; p < p1; ) {
                unsigned sh = (unsigned)(p & 63u);
                unsigned k = (unsigned)(p1 - p < 64u - sh ? p1 - p : 64u - sh);
                n += (uint64_t)__builtin_popcountll(atomic_load(&g_alias_bits[p >> 6]) & (alias_mask(k) << sh));
                p += k;
            }
            if (n) { int nw = snprintf(line + o, sizeof line - o, " +%#llx:%.1f", (unsigned long long)(w - (a0 & ~(win - 1))), n * 4096 / 1048576.0);
                     if (nw > 0) o += (size_t)nw < sizeof line - o ? (size_t)nw : sizeof line - 1 - o;
                     tot += n; }
        }
        pthread_mutex_unlock(&g_map_lock);
        LOG("[mem] alias windows of %llu MB (window offset:MB mapped), %.1f MB in all:%s", (unsigned long long)(win >> 20), tot * 4096 / 1048576.0, line);
    }
    return NULL;
}

// ---- Address regions ----
// The SDK's VammManager hands out the alias region as address regions. The rewriter's observation gates in the sdk (patch_nso.py "Address regions", placed by its symbols in any
// build) show each one: its size, where the request returns to in the game (the first return address outside the sdk on the frame chain: the function that asked, or its caller
// when it tail-called the SDK API, whose frame is gone by then), the SDK API it came through (such as StandardAllocator) and its address. With the page bitmaps that gives how much of each region a game uses, which decides how its reservations can fit an iPhone's alias region.
// A region of 256 MB or more is logged when made; DM_REGIONS=<file> writes the live table every 2 s (the NSP script's heap check reads it, with a Switch-sized DM_ALIAS_SIZE)
typedef struct { uint64_t off, size, via; char who[40]; } region_t;   // via: the outermost sdk return address on the way (the SDK API the request came through)
static region_t *g_rgn; static int g_nrgn, g_rgn_cap; static pthread_mutex_t g_rgn_lock = PTHREAD_MUTEX_INITIALIZER;   // grows as needed: Unity 6 takes all its memory as regions
static _Thread_local uint64_t t_rgn_size, t_rgn_via; static _Thread_local char t_rgn_who[40];
// Where a request at an sdk function's entry gate returns to in the game: buf gets "main+0x…", *via the outermost sdk return address on the way (0 = none)
static void guest_caller(const uint64_t *r, char *buf, size_t n, uint64_t *via) {
    // at the function's entry the return address is the x30 the gate block pushed (at the block's sp, regs[99]: x29, x30; entry.S), x30 itself holds the gate's own
    uint64_t lr = ((const uint64_t *)(uintptr_t)r[99])[1], fp = r[29]; module_t *m = module_of((void *)(uintptr_t)lr);
    *via = 0;
    for (int i = 0; i < 32 && m && !strcmp(m->name, "sdk"); i++) {
        *via = lr - (uint64_t)(uintptr_t)m->base;   // AArch64 frame records: [fp] = the caller's fp, [fp + 8] = its return address
        uint64_t rec[2]; vm_size_t got = 0;   // read safely: static constructors run on the host's main thread, whose stack is outside the guest block
        if (!fp || (fp & 15) || vm_read_overwrite(mach_task_self(), (vm_address_t)fp, sizeof rec, (vm_address_t)rec, &got) || got != sizeof rec) break;
        lr = rec[1]; fp = rec[0]; m = module_of((void *)(uintptr_t)lr);
    }
    if (m) snprintf(buf, n, "%s+%#llx", m->name, (unsigned long long)(lr - (uint64_t)(uintptr_t)m->base));
    else snprintf(buf, n, "%#llx", (unsigned long long)lr);
}
// A request the alias region cannot hold: a [RED] line when it is asked (more than the alias region has free in all, past the SDK's node area: no hole can fit it), and one when a
// request got no address (the next request on its thread came, or the game crashed, before its address was stored). A game that does not check gets a null region and writes to
// it later, far from the cause: Xenoblade Chronicles X Switch 2 Edition's 60 GB reservation in a 4.375 GB alias region ended in a memset to null in nninitStartup. At most 8 of each
#define RGN_NODE_AREA 0x3e00000ull   // the SDK's node area with the SDK-wide cut (sdk_patches.py), at the start of the alias region
static _Atomic int g_rgn_refused, g_rgn_unanswered;
static struct { _Atomic uint64_t size; _Atomic uintptr_t thread; char who[40]; } g_rgn_open;   // the last request not yet given an address (size 0: none); read by the crash handler
// What the alias region has free in all: its size less the node area and every live region (holes included, so a request above it cannot fit anywhere)
static uint64_t alias_free_total(void) {
    uint64_t used = RGN_NODE_AREA;
    pthread_mutex_lock(&g_rgn_lock);
    for (int i = 0; i < g_nrgn; i++) used = g_rgn[i].size > UINT64_MAX - used ? UINT64_MAX : used + g_rgn[i].size;
    pthread_mutex_unlock(&g_rgn_lock);
    return g_alias_cap > used ? g_alias_cap - used : 0;
}
static void region_unanswered(uint64_t size, const char *who, const char *when) {
    if (atomic_fetch_add(&g_rgn_unanswered, 1) < 8)
        LOG("[RED] [mem] address region of %.3f GB asked, returning to %s, got no address (%s): the SDK refused it; a game that does not check it uses a null region",
            size / 1073741824.0, who, when);
}
static void region_ask(uint64_t *r, int param) {
    (void)param;
    mem_init();
    uintptr_t me = (uintptr_t)pthread_self();
    t_rgn_size = r[2]; guest_caller(r, t_rgn_who, sizeof t_rgn_who, &t_rgn_via);
    uint64_t prev_open = 0; char prev_who[40] = {0};
    pthread_mutex_lock(&g_rgn_lock);
    uint64_t open = atomic_load_explicit(&g_rgn_open.size, memory_order_relaxed);
    if (open && atomic_load_explicit(&g_rgn_open.thread, memory_order_relaxed) == me) {
        prev_open = open; memcpy(prev_who, g_rgn_open.who, sizeof prev_who);
    }
    atomic_store_explicit(&g_rgn_open.size, 0, memory_order_release);
    memcpy(g_rgn_open.who, t_rgn_who, sizeof t_rgn_who);
    atomic_store_explicit(&g_rgn_open.thread, me, memory_order_relaxed);
    atomic_store_explicit(&g_rgn_open.size, t_rgn_size, memory_order_release);
    pthread_mutex_unlock(&g_rgn_lock);
    if (prev_open) region_unanswered(prev_open, prev_who, "the next request on its thread came first");
    uint64_t room = alias_free_total();
    if (t_rgn_size > room && atomic_fetch_add(&g_rgn_refused, 1) < 8)
        LOG("[RED] [mem] address region of %.3f GB asked, returning to %s: the alias region (%.3f GB, profile mem_alias on an iPhone; a Switch's is 64 GB) has %.3f GB free in all, so it cannot hold it",
            t_rgn_size / 1073741824.0, t_rgn_who, g_alias_cap / 1073741824.0, room / 1073741824.0);
}
// For the crash handler (crash.c): the request the crash may come from. Only atomics and fprintf
void dm_region_crash_note(FILE *f) {
    uint64_t open = atomic_load_explicit(&g_rgn_open.size, memory_order_acquire);
    if (open) fprintf(f, "[dm] [RED] [mem] the last address region asked, %.3f GB returning to %.40s, got no address before the crash\n", open / 1073741824.0, g_rgn_open.who);
}
static void region_got(uint64_t *r, int param) {
    mem_init();
    uint64_t a = param >= 0 && param < 31 ? r[param] : 0, ab = (uint64_t)(uintptr_t)g_alias;
    if (a && atomic_load(&g_rgn_open.thread) == (uintptr_t)pthread_self()) atomic_store(&g_rgn_open.size, 0);   // answered (a null stored through the out pointer is no address)
    if (a < ab || a - ab >= g_alias_cap) return;
    pthread_mutex_lock(&g_rgn_lock);
    if (g_nrgn == g_rgn_cap) {
        region_t *t = realloc(g_rgn, sizeof *t * (size_t)(g_rgn_cap ? 2 * g_rgn_cap : 256));
        if (t) { g_rgn = t; g_rgn_cap = g_rgn_cap ? 2 * g_rgn_cap : 256; }
    }
    int kept = g_nrgn < g_rgn_cap;
    if (kept) { g_rgn[g_nrgn].off = a - ab; g_rgn[g_nrgn].size = t_rgn_size; g_rgn[g_nrgn].via = t_rgn_via; memcpy(g_rgn[g_nrgn].who, t_rgn_who, sizeof t_rgn_who); g_nrgn++; }
    pthread_mutex_unlock(&g_rgn_lock);
    if (!kept) { static _Atomic int once; if (!atomic_fetch_add(&once, 1)) LOG("[RED] address region table: out of memory at %d regions, later ones are not in it", g_nrgn); }
    if (t_rgn_size >= 0x10000000) LOG("[mem] address region %.2f GB at alias +%.2f GB, returning to %s", t_rgn_size / 1073741824.0, (a - ab) / 1073741824.0, t_rgn_who);
}
static void region_free(uint64_t *r, int param) {
    (void)param;
    uint64_t off = r[1] - (uint64_t)(uintptr_t)g_alias;
    pthread_mutex_lock(&g_rgn_lock);
    for (int i = 0; i < g_nrgn; i++) if (g_rgn[i].off == off) { g_rgn[i] = g_rgn[--g_nrgn]; break; }
    pthread_mutex_unlock(&g_rgn_lock);
}
// ---- StandardAllocator's address space ----
// With virtual address memory, StandardAllocator::Initialize(nullptr, size) takes a region of size from the alias region and lays its heap out over all of it (CentralHeap), and
// games pass sizes made for the Switch's 64 GB alias region: Pokémon Legends: Z-A 12 GB, Pokémon Scarlet 12 GB, Paper Mario: The Thousand-Year Door 62 GB, Absolum 40 GB. Where the
// size is more than the alias region has room for, the request would fail (an nn::diag abort in nninitStartup), so the gate at the function's entry (patch_nso.py) gives it the room
// instead: the alias region less the regions already made (at least the SDK's 62 MB node area) and 256 MB for regions made later, in 32 MB steps; the profile key stdalloc_cap sets
// it instead (Absolum's .NET garbage collector takes 1.5 GB after it). The SDK lays the region out from that size, so it holds; the pool, not the region, bounds what the heap
// can map. A workaround for the iPhone's address space, not the game: with room for the request (the Mac's 64 GB) nothing changes. Found by symbol in every sdk
#define STDALLOC_LATER 0x10000000ull
// What the alias region has room for in one more region: past the end of the regions made so far, less STDALLOC_LATER for those made later, in 32 MB steps (0 = none)
static uint64_t alias_room(void) {
    mem_init();
    uint64_t reach = 0x3e00000;   // the node area with the SDK-wide cut (sdk_patches.py); a build without it keeps 1 GB, and a 12 GB request fails there as before
    pthread_mutex_lock(&g_rgn_lock);
    for (int i = 0; i < g_nrgn; i++) {
        uint64_t end = g_rgn[i].size > UINT64_MAX - g_rgn[i].off ? UINT64_MAX : g_rgn[i].off + g_rgn[i].size;
        if (end > reach) reach = end;
    }
    pthread_mutex_unlock(&g_rgn_lock);
    return reach <= g_alias_cap && g_alias_cap - reach > STDALLOC_LATER ? (g_alias_cap - reach - STDALLOC_LATER) & ~0x1ffffffull : 0;
}
static void stdalloc_init(uint64_t *r, int param) {
    (void)param;
    if (r[1]) return;   // a heap over memory the game passes in: no address region
    uint64_t cap = DM_GAME_STDALLOC_CAP ? DM_GAME_STDALLOC_CAP : alias_room();
    if (!cap || r[2] <= cap) return;
    char who[40]; uint64_t via; guest_caller(r, who, sizeof who, &via);
    LOG("[mem] StandardAllocator::Initialize(nullptr, %.2f GB) returning to %s: %.2f GB of address space, %s", r[2] / 1073741824.0, who, cap / 1073741824.0,
        DM_GAME_STDALLOC_CAP ? "the profile's stdalloc_cap" : "what the alias region has room for (the profile key stdalloc_cap sets it)");
    r[2] = cap;
}
// ---- Unreal's engine region ----
// Unreal Engine 4 / 5's nninitStartup reserves one address region for the engine, which the engine hands out itself: 62 GB by default (16 GB in Unreal Engine 4.18), made for the
// Switch's 64 GB alias region. The rewriter's gate on the store of its size right before the reservation (dm/tools/ue_region.py, in any Unreal main) gives it what the alias region
// has room for, as StandardAllocator's gate above: the size variable (the register the gate number names) and the request (x1) both take it, so the engine lays the region out from
// the size it got. -SwitchVirtualAddressSpaceSize= gives a size too, but UE 4.26 then skips the reservation (Pikmin 4); a smaller size given that way stays. A workaround for the
// iPhone's address space, not the game: with room for the request (the Mac's 64 GB) nothing changes
static void ue_region(uint64_t *r, int param) {
    if (param < 1 || param > 28 || param == 18) return;
    uint64_t cap = alias_room();
    if (!cap || r[param] <= cap) return;
    LOG("[mem] Unreal's engine region: %.2f GB asked, %.2f GB of address space, what the alias region has room for", r[param] / 1073741824.0, cap / 1073741824.0);
    r[param] = r[1] = cap;
}
// ---- Snowdrop's three-pool page allocator ----
// Snowdrop's constructor reserves one 12 GB region (4 GB large + 4 GB 512 KB + 4 GB 64 KB) and initializes the large allocator with a 65,536-page (4 GB) limit.
// Mac (64 GB alias) and entitled iOS (16 GB alias) hold the untouched 12 GB layout. When the alias region cannot hold 12 GB, shrink the three stored range fields
// ([xS + field .. +0x10]: 64 KB, 512 KB, large), the reservation/end registers (x0, xB) and the large allocator's page count (w5) together to the profile's snowdrop_pools.
#ifndef DM_GAME_SNOWDROP_LARGE
#define DM_GAME_SNOWDROP_LARGE (2048ull << 20)
#define DM_GAME_SNOWDROP_512K  (512ull << 20)
#define DM_GAME_SNOWDROP_64K   (1280ull << 20)
#endif
#define SNOWDROP_POOL_ORIG  UINT64_C(0x100000000)   // 4 GB per range
#define SNOWDROP_TOTAL_ORIG UINT64_C(0x300000000)   // 12 GB combined
static _Atomic uint64_t g_snowdrop_large_pages = SNOWDROP_POOL_ORIG >> 16;   // 65,536 pages (4 GB)
static void snowdrop_pools(uint64_t *r, int param) {
    unsigned xs = (unsigned)param & 31u, xb = ((unsigned)param >> 5) & 31u;
    size_t field = (size_t)((unsigned)param >> 10) << 3;
    if (xs < 19 || xs > 28 || xb < 19 || xb > 28) die("OBS_SNOWDROP_POOLS bad registers xs=%u xb=%u", xs, xb);
    const char *keep = getenv("DM_KEEP_ALIAS_CUTS");
    int force_compact = keep && *keep && strcmp(keep, "0") != 0;
    uint64_t room = alias_room();
    if (!force_compact && room >= SNOWDROP_TOTAL_ORIG) {
        r[0] = r[xb] = SNOWDROP_TOTAL_ORIG;
        atomic_store(&g_snowdrop_large_pages, SNOWDROP_POOL_ORIG >> 16);
        LOG("[mem] Snowdrop three-pool allocator: keeping native 12.00 GB (4 + 4 + 4 GB; %.2f GB alias room)", room / 1073741824.0);
        return;
    }
    uint64_t *sizes = (uint64_t *)(uintptr_t)(r[xs] + field);
    if (sizes[0] != SNOWDROP_POOL_ORIG || sizes[1] != SNOWDROP_POOL_ORIG || sizes[2] != SNOWDROP_POOL_ORIG) {
        LOG("[RED] [mem] Snowdrop three-pool allocator fields at +%#zx do not hold 4 GB (%#llx %#llx %#llx); keeping native 12.00 GB",
            field, (unsigned long long)sizes[0], (unsigned long long)sizes[1], (unsigned long long)sizes[2]);
        r[0] = r[xb] = SNOWDROP_TOTAL_ORIG;
        atomic_store(&g_snowdrop_large_pages, SNOWDROP_POOL_ORIG >> 16);
        return;
    }
    uint64_t large = DM_GAME_SNOWDROP_LARGE, p512 = DM_GAME_SNOWDROP_512K, p64 = DM_GAME_SNOWDROP_64K;
    uint64_t total = large + p512 + p64;
    sizes[0] = p64; sizes[1] = p512; sizes[2] = large;
    r[0] = r[xb] = total;
    atomic_store(&g_snowdrop_large_pages, large >> 16);
    LOG("[mem] Snowdrop three-pool allocator: %.2f GB (large %llu MB, 512 KB %llu MB, 64 KB %llu MB; %.2f GB alias room%s)",
        total / 1073741824.0, (unsigned long long)(large >> 20), (unsigned long long)(p512 >> 20), (unsigned long long)(p64 >> 20),
        room / 1073741824.0, force_compact ? ", DM_KEEP_ALIAS_CUTS" : "");
}
static void snowdrop_pages(uint64_t *r, int param) {
    (void)param;
    r[5] = atomic_load(&g_snowdrop_large_pages);
}
// ---- Switch 2 RE Engine virtual allocator (32 GB) and GPU pool budget cap (16 GB) ----
// Switch 2 RE Engine titles (Resident Evil Village, Resident Evil Requiem, PRAGMATA, Resident Evil 7, Devil May Cry 5, Monster Hunter Stories 3)
// reserve a 32 GB virtual-allocator region and a ~6.3-6.9 GB GPU pool computed by two QueryMemoryInfo functions clamping min(avail, 16 GB) to 4 MB
// (startup precomputed QMI fn 1 runs before the VA reservation; on-demand QMI fn 2 runs after). OBS_RE_ENGINE_REGION replaces all three mov loads
// without replaying them (param = reg | (is_gpu_cap << 5)) and decides both limits once from the initial alias_room():
//   - Mac / large alias (room >= 32 GB + app_pool, unless DM_KEEP_ALIAS_CUTS=1): untouched 32 GB VA and 16 GB GPU cap.
//   - Compact / unentitled iOS (4.375 GB alias or DM_KEEP_ALIAS_CUTS=1): 1.25 GB VA and 2.75 GB GPU cap (+4.14 GB reach).
//   - Entitled iOS / intermediate alias (e.g. 16 GB probed alias, room ~15.69 GB): split alias_room() (~7/15 to GPU cap aligned to 4 MB, clamped
//     to [2.75 GB, app_pool] and restored to 16 GB once it reaches app_pool; remainder to VA aligned to 32 MB, clamped to [1.25 GB, 32 GB]).
//     Inside 16 GB entitled iOS with 9 GB app_pool this gives 8.34 GB VA and a 7.32 GB GPU cap (above every title's native 6.27-6.92 GB).
#define RE_ENGINE_VA_ORIG      UINT64_C(0x800000000)   // 32 GB
#define RE_ENGINE_GPU_ORIG     UINT64_C(0x400000000)   // 16 GB
#define RE_ENGINE_VA_COMPACT   UINT64_C(0x50000000)    // 1.25 GB
#define RE_ENGINE_GPU_COMPACT  UINT64_C(0xb0000000)    // 2.75 GB
#define RE_ENGINE_COMPACT_ROOM UINT64_C(0x108000000)   // 4.125 GB (covers 4.375 GB alias room = 4.0625 GB)
static _Atomic uint64_t g_re_va_size;
static _Atomic uint64_t g_re_gpu_cap;
static void re_engine_region(uint64_t *r, int param) {
    unsigned reg = (unsigned)param & 31u;
    int is_gpu = ((unsigned)param >> 5) & 1;
    if (reg > 28 || reg == 18) die("OBS_RE_ENGINE_REGION bad register x%u", reg);
    uint64_t va = atomic_load_explicit(&g_re_va_size, memory_order_acquire);
    uint64_t gpu = atomic_load_explicit(&g_re_gpu_cap, memory_order_acquire);
    if (!va) {
        const char *keep = getenv("DM_KEEP_ALIAS_CUTS");
        int force_compact = keep && *keep && strcmp(keep, "0") != 0;
        uint64_t room = alias_room();
        uint64_t pool_bound = (uint64_t)DM_GAME_APP_POOL;
        if (!pool_bound || pool_bound > RE_ENGINE_GPU_ORIG) pool_bound = RE_ENGINE_GPU_ORIG;
        if (!force_compact && room >= RE_ENGINE_VA_ORIG + pool_bound) {
            va = RE_ENGINE_VA_ORIG;
            gpu = RE_ENGINE_GPU_ORIG;
        } else if (force_compact || room <= RE_ENGINE_COMPACT_ROOM) {
            va = RE_ENGINE_VA_COMPACT;
            gpu = RE_ENGINE_GPU_COMPACT;
        } else {
            uint64_t gpu_share = ((room * 7) / 15) & ~UINT64_C(0x3fffff);
            if (gpu_share < RE_ENGINE_GPU_COMPACT) gpu_share = RE_ENGINE_GPU_COMPACT;
            if (gpu_share >= pool_bound) {
                gpu = RE_ENGINE_GPU_ORIG;
                gpu_share = pool_bound;
            } else {
                gpu = gpu_share;
            }
            va = room > gpu_share ? ((room - gpu_share) & ~UINT64_C(0x1ffffff)) : RE_ENGINE_VA_COMPACT;
            if (va < RE_ENGINE_VA_COMPACT) va = RE_ENGINE_VA_COMPACT;
            if (va > RE_ENGINE_VA_ORIG) va = RE_ENGINE_VA_ORIG;
        }
        uint64_t expect = 0;
        // Publish gpu before va with release ordering so concurrent readers seeing va != 0 always read the decided gpu.
        pthread_mutex_lock(&g_rgn_lock);
        if (!atomic_load_explicit(&g_re_va_size, memory_order_relaxed)) {
            atomic_store_explicit(&g_re_gpu_cap, gpu, memory_order_relaxed);
            atomic_store_explicit(&g_re_va_size, va, memory_order_release);
            expect = 1;
        } else {
            va = atomic_load_explicit(&g_re_va_size, memory_order_acquire);
            gpu = atomic_load_explicit(&g_re_gpu_cap, memory_order_relaxed);
        }
        pthread_mutex_unlock(&g_rgn_lock);
        if (expect) {
            if (va == RE_ENGINE_VA_ORIG && gpu == RE_ENGINE_GPU_ORIG)
                LOG("[mem] RE Engine Switch 2 allocator: keeping native 32.00 GB VA and 16.00 GB GPU cap (%.2f GB alias room)",
                    room / 1073741824.0);
            else
                LOG("[mem] RE Engine Switch 2 allocator: %.2f GB VA and %.2f GB GPU cap (%.2f GB alias room%s)",
                    va / 1073741824.0, gpu / 1073741824.0, room / 1073741824.0,
                    force_compact ? ", DM_KEEP_ALIAS_CUTS" : "");
        }
    }
    r[reg] = is_gpu ? gpu : va;
}
__attribute__((constructor)) static void regions_attach(void) {
    gate_obs_set(OBS_REGION_ASK, region_ask); gate_obs_set(OBS_REGION_GOT, region_got); gate_obs_set(OBS_REGION_FREE, region_free);
    gate_obs_set(OBS_STDALLOC_INIT, stdalloc_init); gate_obs_set(OBS_UE_REGION, ue_region);
    gate_obs_set(OBS_SNOWDROP_POOLS, snowdrop_pools); gate_obs_set(OBS_SNOWDROP_PAGES, snowdrop_pages);
    gate_obs_set(OBS_RE_ENGINE_REGION, re_engine_region);
}
// Pages set in a bitmap's bits [lo, hi), a word at a time: a 62 GB region is 16 million pages, counted under g_map_lock, which every MapPhysicalMemory takes
static uint64_t bits_set(_Atomic uint64_t *b, uint64_t lo, uint64_t hi) {
    uint64_t n = 0;
    for (; lo < hi && (lo & 63); lo++) n += atomic_load(&b[lo >> 6]) >> (lo & 63) & 1;
    for (; lo + 64 <= hi; lo += 64) n += (uint64_t)__builtin_popcountll(atomic_load(&b[lo >> 6]));
    for (; lo < hi; lo++) n += atomic_load(&b[lo >> 6]) >> (lo & 63) & 1;
    return n;
}
// The first and last bit set in [lo, hi) (-1 when none), skipping empty words
static void bits_span(const uint64_t *b, uint64_t lo, uint64_t hi, int64_t *first, int64_t *last) {
    *first = *last = -1;
    for (uint64_t i = lo; i < hi; ) {
        uint64_t w = b[i >> 6] >> (i & 63);
        if (!w) { i = (i | 63) + 1; continue; }
        i += (uint64_t)__builtin_ctzll(w);
        if (i >= hi) break;
        if (*first < 0) *first = (int64_t)i;
        *last = (int64_t)i; i++;
    }
}
// The table: alias offset, size, where the request returns to, bytes mapped now (4 KB pages), the part ever opened (host pages: from its first to its last, region-relative),
// the sdk offset it came through
static void *regions_thread(void *arg) {
    const char *path = arg; char tmp[1024]; snprintf(tmp, sizeof tmp, "%s.partial", path);
    uint64_t hpg = (uint64_t)getpagesize();
    for (;;) {
        FILE *f = fopen(tmp, "w");
        if (f) {
            fprintf(f, "# alias region %#llx; offset\tsize\treturns to\tmapped\tfirst opened\tend of the last opened (region-relative; - = none)\tvia (sdk offset)\n", (unsigned long long)g_alias_cap);
            pthread_mutex_lock(&g_rgn_lock); int n = g_nrgn; region_t *t = malloc(sizeof *t * (size_t)(n ? n : 1)); if (t && n) memcpy(t, g_rgn, sizeof *t * (size_t)n); pthread_mutex_unlock(&g_rgn_lock);
            pthread_mutex_lock(&g_map_lock);
            for (int i = 0; t && i < n; i++) {
                uint64_t lo = t[i].off, hi = t[i].off + t[i].size > g_alias_cap ? g_alias_cap : t[i].off + t[i].size, mapped = bits_set(g_alias_bits, lo >> 12, hi >> 12);
                int64_t first, last; bits_span(g_alias_exposed, lo / hpg, (hi + hpg - 1) / hpg, &first, &last);
                char fo[24] = "-", lo2[24] = "-";
                if (first >= 0) { snprintf(fo, sizeof fo, "%#llx", (unsigned long long)((uint64_t)first * hpg > lo ? (uint64_t)first * hpg - lo : 0));
                                  snprintf(lo2, sizeof lo2, "%#llx", (unsigned long long)((uint64_t)(last + 1) * hpg - lo)); }
                fprintf(f, "%#llx\t%#llx\t%s\t%#llx\t%s\t%s\t%#llx\n", (unsigned long long)t[i].off, (unsigned long long)t[i].size, t[i].who, (unsigned long long)mapped * 4096, fo, lo2,
                        (unsigned long long)t[i].via);
            }
            pthread_mutex_unlock(&g_map_lock); free(t);
            fclose(f); rename(tmp, path);
        }
        sleep(2);
    }
    return NULL;
}

int svc_thread(int num, uint64_t *regs);   // hle_thread.c: thread and synchronization kind

uint64_t svc_dispatch(int num, uint64_t *regs, uint64_t orig_addr) {
#if !defined(TARGET_OS_IPHONE) || !TARGET_OS_IPHONE
    { void hlecount_svc(int); hlecount_svc(num); }   // DM_HLECOUNT: svc counts by number
#endif
    if (svc_thread(num, regs)) return regs[0];
    if (__builtin_expect(!atomic_load_explicit(&g_mem_ready, memory_order_acquire), 0)) mem_init();
    switch (num) {
    case 0x01: {  // SetHeapSize(out_addr*, size)  → x1 = heap base
        size_t size = regs[1], pg = (size_t)getpagesize();
        if (size & (pg - 1)) { regs[0] = 0xCA01; return 0; }
        // Larger than the heap region: ResultOutOfMemory (0xD001), as Horizon's KPageTable::SetHeapSize returns. nn::os::SetMemoryHeapSize turns only that, 103 and LimitReached into
        // os::ResultOutOfMemory and aborts on anything else; Donkey Kong Country: Tropical Freeze finds its heap size by a binary search between 3 and 6 GB, which needs the error back
        if (size > g_heap_cap) { LOG("SetHeapSize OOM: req %#zx > cap %#zx", size, g_heap_cap); regs[0] = 0xD001; return 0; }
        pthread_mutex_lock(&g_map_lock);
        size_t previous = g_heap_cur, image = image_bytes();
        if (size < previous && (map_source_busy((uintptr_t)g_heap + size, previous - size) || device_shared((uintptr_t)g_heap + size, previous - size, "SetHeapSize shrinking over"))) {
            pthread_mutex_unlock(&g_map_lock); regs[0] = 0xD401; return 0;
        }
        if (image > APP_POOL || size > APP_POOL - image) {   // ResultLimitReached; games retry in 2 MB decrements
            // Logged once (Mario's retries would repeat it): a game that sizes its heap as pool − used memory and does not retry stops here when its modules are larger than the used memory reported
            // (profile mem_used; the NSP script's probe boot reads this line, and sets mem_used when no SetHeapSize succeeds afterwards)
            static int once; if (!once++) LOG("[mem] SetHeapSize %#zx + modules %#zx > app pool %#llx (used memory reported %#llx + bss %#zx)", size, image - big_bss_bytes(),
                                              (unsigned long long)APP_POOL, (unsigned long long)DM_GAME_MEM_USED, big_bss_bytes());
            pthread_mutex_unlock(&g_map_lock); regs[0] = 0x10801; return 0;
        }
        int64_t am = atomic_load(&g_alias_mapped);
        uint64_t charged = (uint64_t)DM_GAME_MEM_USED + big_bss_bytes() + (am > 0 ? (uint64_t)am : 0);
        if (DM_GAME_MEM_MAP_LIMIT && (charged > APP_POOL || size > APP_POOL - charged)) {
            pthread_mutex_unlock(&g_map_lock); regs[0] = 0x10801; return 0;
        }
        int rc = 0, rel_ok = 0;
        if (size > g_heap_cur) rc = mprotect(g_heap + g_heap_cur, size - g_heap_cur, PROT_READ | PROT_WRITE);
        else if (size < g_heap_cur) rel_ok = guest_release((uintptr_t)g_heap + size, (uintptr_t)g_heap + g_heap_cur, 0);
        if (rc) die("SetHeapSize mprotect failed: req=%#zx errno=%d", size, errno);
        if (size > g_heap_cur) as_slices_mark((uintptr_t)g_heap + g_heap_cur, (uintptr_t)g_heap + size);
        // With the guest in files a heap given back kept its old bytes (guest_release): one that grows back over them reads 0 there, as the fresh mapping reads without the files
        size_t seen = atomic_load_explicit(&g_heap_seen, memory_order_relaxed);
        if (size > g_heap_cur && seen > g_heap_cur && g_gf_n) guest_zero(g_heap + g_heap_cur, (size < seen ? size : seen) - g_heap_cur);
        if (size > seen) atomic_store_explicit(&g_heap_seen, size, memory_order_release);
        if (g_flag.svc) LOG("SetHeapSize %#zx -> base %p mprotect=%d errno=%d", size, g_heap, rc, errno);
        else if (size > g_heap_cur) LOG("[mem] heap %.2f GB (heap region %.2f GB)", size / 1073741824.0, g_heap_cap / 1073741824.0);
        atomic_store_explicit(&g_heap_cur, size, memory_order_release);
        if (size < previous && (g_gf_n ? (g_gf_punch && g_gf_last_punch_ok) : rel_ok))
            as_slices_try_clear((uintptr_t)g_heap + size, (uintptr_t)g_heap + previous, size, pg);
        pthread_mutex_unlock(&g_map_lock);
        regs[0] = 0; regs[1] = (uint64_t)g_heap; return 0;
    }
    case 0x02: case 0x03: { // Permission/attribute stubs must not modify a borrowed source.
        uint64_t addr = regs[0], size = regs[1];
        pthread_mutex_lock(&g_map_lock);
        int busy = size > UINT64_MAX - addr || (size && map_source_busy(addr, size));
        pthread_mutex_unlock(&g_map_lock);
        regs[0] = busy ? 0xD401 : 0; return 0;
    }
    case 0x04: {  // MapMemory(dst, src, size): when creating a thread the SDK moves the stack on the heap into the stack region
        uint64_t dst = regs[0], src = regs[1], size = regs[2];
        uint32_t result = map_arguments(dst, src, size);
        if (result) { regs[0] = result; return 0; }
        pthread_mutex_lock(&g_map_lock);
        if (map_find(dst, size) || map_source_busy(src, size) || !map_source_backed(src, size)) result = 0xD401;
        else if (g_nmap == MAX_MAP) result = 0xCE01;
        if (result) { pthread_mutex_unlock(&g_map_lock); regs[0] = result; LOG("[RED] MapMemory refused (%#x): %#llx <- %#llx +%#llx", result, (unsigned long long)dst, (unsigned long long)src, (unsigned long long)size); return 0; }
        // Apple pages are 16K, Horizon pages 4K: the accessible region is extended to a 16K boundary (the extra pages opened are unused pages of the same region, semantics unaffected)
        uint64_t mask = (size_t)getpagesize() - 1;
        uint64_t lo = dst & ~mask, hi = (dst + size + mask) & ~mask;
        if (mprotect((void *)lo, hi - lo, PROT_READ | PROT_WRITE)) die("MapMemory mprotect errno=%d", errno);
        alias_sync_on_remap((uintptr_t)lo, (uintptr_t)hi);
        as_slices_mark((uintptr_t)lo, (uintptr_t)hi);
        { uint64_t send = (uint64_t)(hi - (uintptr_t)g_stack); if (send > g_stack_cap) send = g_stack_cap;
          uint64_t sold = atomic_load_explicit(&g_stack_hw, memory_order_relaxed);
          while (send > sold && !atomic_compare_exchange_weak_explicit(&g_stack_hw, &sold, send, memory_order_release, memory_order_relaxed)) {} }
        dm_guest_write_prepare((void *)lo, hi - lo);
        if (size >= 65536u) dm_copy_big((void *)dst, (const void *)src, (size_t)size, 5);
        else memcpy((void *)dst, (const void *)src, (size_t)size);   // move semantics: the source region is not accessed while mapped (Horizon makes it inaccessible)
        map_add(dst, size, src, 0x0B /*MappedMemory*/);
        pthread_mutex_unlock(&g_map_lock);
        if (g_flag.svc) LOG("MapMemory %#llx <- %#llx +%#llx", dst, src, size);
        regs[0] = 0; return 0;
    }
    case 0x05: {  // UnmapMemory(dst, src, size): contents are moved back to the source region; unreferenced 16 KiB host pages in [dst, dst + size) are released
        uint64_t dst = regs[0], src = regs[1], size = regs[2];
        uint32_t result = map_arguments(dst, src, size);
        if (result) { regs[0] = result; return 0; }
        pthread_mutex_lock(&g_map_lock);
        int k = map_find(dst, size);
        if (!k || g_map[k - 1].base != dst || g_map[k - 1].size != size || g_map[k - 1].src != src) {
            pthread_mutex_unlock(&g_map_lock); LOG("UnmapMemory does not match a mapping %#llx+%#llx", dst, size); regs[0] = 0xD401; return 0; }
        dm_guest_write_prepare((void *)src, size);
        if (size >= 65536u) dm_copy_big((void *)src, (const void *)dst, (size_t)size, 5);
        else memcpy((void *)src, (const void *)dst, (size_t)size);
        alias_sync_on_remap((uintptr_t)src, (uintptr_t)src + size);
        map_del(k - 1);
        uint64_t pg = (uint64_t)getpagesize();
        uint64_t rel_lo = dst & ~(pg - 1u);
        uint64_t rel_hi = (dst + size + pg - 1u) & ~(pg - 1u);
        if (rel_hi > rel_lo && map_find(rel_lo, pg)) rel_lo += pg;
        if (rel_hi > rel_lo && map_find(rel_hi - pg, pg)) rel_hi -= pg;
        if (rel_hi > rel_lo) {
            int rel_ok = guest_release((uintptr_t)rel_lo, (uintptr_t)rel_hi, 0);
            if (g_gf_n ? (g_gf_punch && g_gf_last_punch_ok) : rel_ok)
                as_slices_try_clear((uintptr_t)rel_lo, (uintptr_t)rel_hi, atomic_load_explicit(&g_heap_cur, memory_order_relaxed), (size_t)pg);
        }
        pthread_mutex_unlock(&g_map_lock);
        regs[0] = 0; return 0;
    }
    case 0x06: {  // QueryMemory(MemoryInfo* out, PageInfo* pout, addr) → x1 = pageinfo
        uint64_t mi = regs[0], addr = regs[2];
        // MemoryInfo: base(0) size(8) state(0x10) attr(0x14) perm(0x18) ...
        uint8_t *a = (uint8_t *)addr;
        uint64_t base, size, state, perm;
        uint32_t attr = 0;
        int k;
        module_t *mm = NULL;
        // Lock-free fast path for immutable non-NRO NSO code/rodata [0, da): never inside g_as, never a stack mapping or borrowed source.
        if (!(g_as && a >= g_as && a < g_as + g_reserve)) {
            mm = module_of(a);
            if (mm && !mm->nro && a >= mm->base) {
                uint64_t off = (uint64_t)(a - mm->base), mb = (uint64_t)mm->base;
                uint64_t ro = mm->ro_off ? mm->ro_off : mm->text_end;
                if (ro > mm->size) ro = mm->size;
                uint64_t da = mm->data_off ? mm->data_off : ro;
                if (da < ro) da = ro;
                if (da > mm->size) da = mm->size;
                if (off < da) {
                    if (off < ro) { base = mb; size = ro; state = 3/*Code*/; perm = 5; }
                    else          { base = mb + ro; size = da - ro; state = 3/*Code*/; perm = 1; }
                    if (mi) {
                        struct { uint64_t base, size; uint32_t state, attr, perm, ipc, device, reserved; }
                            out = {base, size, (uint32_t)state, 0, (uint32_t)perm, 0, 0, 0};
                        memcpy((void *)(uintptr_t)mi, &out, sizeof out);
                    }
                    regs[0] = 0; regs[1] = 0; return 0;
                }
            }
        }
        pthread_mutex_lock(&g_map_lock);   // the registry branches read g_map; the other branches are cheap, so the lock simply spans the whole chain
        uint64_t ab = (uintptr_t)g_alias, ae = ab + g_alias_cap, rb = 0, rn = 0;
        int mapped = 0, in_alias = addr >= ab && addr < ae;
        if (in_alias) alias_query(addr, &rb, &rn, &mapped);
        if (a >= g_heap && a < g_heap + g_heap_cur) { base=(uint64_t)g_heap; size=g_heap_cur; state=5/*Heap*/; perm=3; }
        else if ((k = map_find(addr, 1))) { base=g_map[k-1].base; size=g_map[k-1].size; state=g_map[k-1].state; perm=3; }
        else if (in_alias && mapped) { base=rb; size=rn; state=5; perm=3; }
        else if (a >= g_as && a < g_as + g_reserve) {   // free: up to the adjacent mapping/heap boundary
            uint64_t lo = (uint64_t)g_as, hi = (uint64_t)g_as + g_reserve;
            if (a >= g_heap) lo = (uint64_t)g_heap + g_heap_cur;
            else if (hi > (uint64_t)g_heap) hi = (uint64_t)g_heap;
            if (in_alias) {
                if (rb > ab && rb > lo) lo = rb;
                if (rb + rn < ae && rb + rn < hi) hi = rb + rn;
            } else if (g_alias_cap && addr < ab) {
                alias_query(ab, &rb, &rn, &mapped);
                uint64_t edge = mapped ? ab : rb + rn;
                if ((mapped || edge < ae) && edge < hi) hi = edge;
            } else if (g_alias_cap) {
                alias_query(ae - 1, &rb, &rn, &mapped);
                uint64_t edge = mapped ? ae : rb;
                if ((mapped || edge > ab) && edge > lo) lo = edge;
            }
            for (int i = 0; i < g_nmap; i++) {
                uint64_t e = g_map[i].base + g_map[i].size;
                if (e <= addr && e > lo) lo = e;
                if (g_map[i].base > addr && g_map[i].base < hi) hi = g_map[i].base;
            }
            base=lo; size=hi-lo; state=0; perm=0; }
        else if ((mm = module_of(a))) {
            // Loaded module: report the regions in Horizon's layout -- code [0, ro) Code+RX, read-only [ro, data) Code+R, data and bss [data, patch area) CodeData+RW.
            // The SDK's C++ exception unwinding (nn::ro::detail::GetExceptionInfo) walks back from the PC over "Code+RX" regions to find the module start, forward over Code then CodeData to find its end, then reads MOD0 at the module start for .eh_frame_hdr.
            // Previously "the 4 KiB page around it, Code+RX" was reported: the backward walk ran on into other memory, found no MOD0 and aborted (Engage's IL2CPP throws a C++ exception for every managed exception).
            // The rewriter's patch area is reported as CodeData+RX: modules sit back to back in the host, and an executable patch area reported as Code+RX would merge the previous module into the backward walk
            // Modules with the patch area before the base (patch_off < 0): the patch area is reported alone as CodeData+RX, and data and bss run to the end of the image, or to a back patch area
            // (patch_nso.py TWO), which is reported as CodeData+RX like a patch area after the image
            uint64_t off = (uint64_t)(a - mm->base), mb = (uint64_t)mm->base;
            uint64_t ro = mm->ro_off ? mm->ro_off : mm->text_end;
            if (ro > mm->size) ro = mm->size;
            uint64_t da = mm->data_off ? mm->data_off : ro;
            if (da < ro) da = ro;
            if (da > mm->size) da = mm->size;
            uint64_t pa = mm->patch_off > 0 ? (uint64_t)mm->patch_off : mm->back_len ? mm->back_off : mm->size;
            if (pa < da) pa = da;
            if (pa > mm->size) pa = mm->size;
            if (a < mm->base)  { base = mb + mm->patch_off; size = mm->patch_len; state = 4/*CodeData*/; perm = 5; }
            else if (off < ro) { base = mb;      size = ro;            state = 3/*Code*/;     perm = 5; }
            else if (off < da) { base = mb + ro; size = da - ro;       state = 3/*Code*/;     perm = 1; }
            else if (off < pa) { base = mb + da; size = pa - da;       state = 4/*CodeData*/; perm = 3; }
            else               { base = mb + pa; size = mm->size - pa; state = 4/*CodeData*/; perm = 5; }
            if (state == 4 && perm == 3) {
                uint64_t lo = base - mb, hi = lo + size;
                module_data_query(mm, off, &lo, &hi, &perm);
                base = mb + lo; size = hi >= lo ? hi - lo : 0;
            }
        }
        else {
            // The address lies in "the current host thread's stack": report the whole stack (state 0xB = stack). When the SDK initializes the main thread record it queries here with the sp at that moment and takes the reported range as the main thread stack;
            // later nn::os::GetCurrentStackInfo asserts that sp is still inside that range and aborts if not. Previously every address outside the guest address space was reported as "the 4 KiB page containing it",
            // so the main thread stack was recorded as one page. Whether the sp at init and a later sp share a page depends on the absolute position of the host stack top, which moves with the total length of environment variables / launch arguments (a different environment occasionally aborts at startup).
            uint64_t top = (uint64_t)pthread_get_stackaddr_np(pthread_self()), ssz = pthread_get_stacksize_np(pthread_self());
            if (top >= ssz && addr < top && addr >= top - ssz) { base = top - ssz; size = ssz; state = 0xB/*Stack*/; perm = 3; }
            // Other host memory: report "free, no permissions" (the 4 KiB page around it) as Horizon does for unmapped addresses. It used to report Code+RX, and GetExceptionInfo walking back from main merged on through host memory down to 0
            else { base=addr & ~0xFFFull; size=0x1000; state=0/*Free*/; perm=0; } }
        map_source_query(addr, &base, &size, &attr, &perm);
        pthread_mutex_unlock(&g_map_lock);
        if (mi) {
            struct { uint64_t base, size; uint32_t state, attr, perm, ipc, device, reserved; }
                out = {base, size, (uint32_t)state, attr, (uint32_t)perm, 0, 0, 0};
            _Static_assert(sizeof out == 40, "MemoryInfo ABI size");
            memcpy((void *)(uintptr_t)mi, &out, sizeof out);
        }
        regs[0] = 0; regs[1] = 0; return 0;
    }
    case 0x2C: case 0x2D: {  // MapPhysicalMemory / UnmapPhysicalMemory(addr, size): only allowed inside the alias region (used by the SDK's VammManager)
        uintptr_t a = regs[0]; size_t size = regs[1];
        if (!size || ((a | size) & 0xfff) || !memory_contains((uintptr_t)g_alias, g_alias_cap, a, size)) {
            LOG("SVC %#x outside the alias region %p+%#zx", num, (void *)a, size); regs[0] = 0xD401; return 0;
        }
        uintptr_t pg = (uintptr_t)getpagesize(), lo = (uintptr_t)a, hi = (uintptr_t)a + size;
        uintptr_t mlo = lo & ~(pg - 1), mhi = (hi + pg - 1) & ~(pg - 1);
        pthread_mutex_lock(&g_map_lock);
        if (num == 0x2C && g_gf_n) {
            while (g_gf_punch_lo < mhi && mlo < g_gf_punch_hi)
                pthread_cond_wait(&g_gf_punch_cv, &g_map_lock);
        }
        // The SDK extends committed windows across borrowed stack sources
        // (Raging Loop, StandardAllocator). Recommit preserves every live byte;
        // only decommit can invalidate backing required for eventual copyback.
        if (num == 0x2D && (map_source_busy(a, size) || device_shared(a, size, "UnmapPhysicalMemory"))) { pthread_mutex_unlock(&g_map_lock); regs[0] = 0xD401; return 0; }
        uint64_t off = a - (uintptr_t)g_alias;
        int64_t need = alias_unmapped(off, size) * 4096;
        // Profile mem_map_limit: a map that would take the process past the application pool fails with ResultLimitReached, as on Horizon (the pool less the used memory GetInfo reports).
        // Pokémon Legends: Z-A's nninitStartup allocates and frees everything allocatable (pool − 64 MB, mapped at the top of its StandardAllocator region: 12 GB, 4 GB after the cut in its patches.py); the SDK keeps the freed pages mapped
        // and maps new ones for later allocations, until a map fails: then it unmaps the cached block and retries (measured on the Mac: the refused 4 MB map at +0x43e2c000 was followed by
        // UnmapPhysicalMemory of the 3.15 GB block and the same map again). Without the limit the mapped total went past the pool in the first minute and the freed block stayed mapped.
        // Off by default: Ace Attorney Investigations Collection maps a little more than the 1 GB pool its profile reports
        if (DM_GAME_MEM_MAP_LIMIT && num == 0x2C) {
            int64_t room = (int64_t)APP_POOL - (int64_t)(g_heap_cur + DM_GAME_MEM_USED + big_bss_bytes()) - atomic_load(&g_alias_mapped);
            if (need && need > room) {
                pthread_mutex_unlock(&g_map_lock);
                static _Atomic int nref; if (atomic_fetch_add(&nref, 1) < 8) LOG("[mem] MapPhysicalMemory +%#zx refused: %.2f GB mapped, the application pool is full (ResultLimitReached, the SDK frees cached pages and retries)",
                                                                       size, atomic_load(&g_alias_mapped) / 1073741824.0);
                regs[0] = 0x10801; return 0;
            }
        }
        // Host pages are 16 KB, Horizon pages 4 KB: a map is rounded out to host pages (the extra neighboring 4K pages are inside the alias region and merely become writable early, harmless);
        // An edge host page is reclaimed only when no live logical neighbor remains.
        int commit = num == 0x2C;
        int64_t changed = commit ? need : (int64_t)size - need;
        if (!commit) {
            if ((lo - mlo) / 4096 != (uint64_t)alias_unmapped(mlo - (uintptr_t)g_alias, lo - mlo)) mlo += pg;
            if ((mhi - hi) / 4096 != (uint64_t)alias_unmapped(hi - (uintptr_t)g_alias, mhi - hi)) mhi -= pg;
        }
        int rel_ok = 0;
        if (changed && mhi > mlo) {
            if (commit) {
                if (mprotect((void *)mlo, mhi - mlo, PROT_READ | PROT_WRITE))
                    die("SVC %#x mprotect %p+%#zx errno=%d", num, (void *)a, size, errno);
                as_slices_mark(mlo, mhi);
                dm_guest_write_prepare((void *)mlo, mhi - mlo);
                if (g_gf_n) {   // in use again: not to be punched
                    uint64_t h0 = (mlo - (uintptr_t)g_alias) / pg, h1 = (mhi - (uintptr_t)g_alias) / pg;
                    svc_bitmap_mark(g_alias_rel, h0, h1, 0);
                    svc_bitmap_mark(g_alias_aged, h0, h1, 0);
                }
            } else if ((rel_ok = guest_release(mlo, mhi, 1)) != 0) {   // fresh zero pages: alias_initialize has nothing to clear when they are mapped again
                svc_bitmap_mark(g_alias_exposed, (mlo - (uintptr_t)g_alias) / pg, (mhi - 1 - (uintptr_t)g_alias) / pg + 1, 0);
            }
        }
        if (commit && changed) alias_initialize(off, size);
        if (g_flag.svc) LOG("%sPhysicalMemory %p+%#zx", commit ? "Map" : "Unmap", (void *)a, size);
        // how deep the alias region is used (one line per 256 MB crossed): for sizing the reservation and alias region (iOS caps a single reservation at 6 GB)
        if (num == 0x2C) { _Atomic uint64_t *hw = &g_alias_hw; uint64_t end = off + size, old = atomic_load(hw);
            while (end > old && !atomic_compare_exchange_weak(hw, &old, end)) {}
            if (end > old && end >> 28 != old >> 28) LOG("[mem] alias region mapped up to +%.2f GB (alias region %.2f GB)", end / 1073741824.0, g_alias_cap / 1073741824.0); }
        // Total actually mapped in the alias region (one line per 256 MB crossed, up or down): how much physical memory the game uses and whether it keeps growing. Counted with a page bitmap, only pages whose state really changed --
        // the SDK maps pages that are already mapped and unmaps ranges larger than what it mapped (Engage unmaps 0x1000000 and then 0x103f000 at the same address), so counting requested sizes went negative
        { int64_t d = alias_pages(off, size, commit) * 4096, before = atomic_fetch_add(&g_alias_mapped, d), after = before + d;
          if (!commit && changed && mhi > mlo && !g_gf_n && rel_ok)
              as_slices_try_clear(mlo, mhi, atomic_load_explicit(&g_heap_cur, memory_order_relaxed), (size_t)pg);
          pthread_mutex_unlock(&g_map_lock);
          if (before >> 28 != after >> 28) {
              int emit = dm_diag_on();
              if (!emit && after > 0) {
                  static _Atomic size_t peak_slot;
                  size_t slot = (size_t)(after >> 28), prev = atomic_load_explicit(&peak_slot, memory_order_relaxed);
                  while (slot > prev && !atomic_compare_exchange_weak_explicit(&peak_slot, &prev, slot, memory_order_relaxed, memory_order_relaxed)) {}
                  emit = slot > prev;
              }
              if (emit) LOG("[mem] alias region mapped %.2f GB (application pool %.2f GB)", after / 1073741824.0, APP_POOL / 1073741824.0);
          } }
        regs[0] = 0; return 0;
    }
    case 0x15: {  // CreateTransferMemory(→w1 handle; x1 address, x2 size, w3 permission): the memory stays where it is in this one address space, and the only receivers are host services
        // (audren:u, hle_audren_sv.c), which read nothing through it. A handle outside the kernel handle table: CloseHandle passes over it. The placeholder answer left the address in w1
        // as the handle, and a CloseHandle of an address whose low word fell in the table would have closed another object
        static _Atomic uint32_t next;
        { static int once; if (!once++) LOG("svc CreateTransferMemory %#llx+%#llx: a handle outside the kernel table (host services only)", regs[1], regs[2]); }
        regs[0] = 0; regs[1] = 0xd1000000u | (atomic_fetch_add(&next, 1) & 0xffffu); return 0;
    }
    case 0x26: {  // Break(reason, ptr, size): SDK fatal abort
        uint32_t res = 0;
        if (regs[1] >= 0x1000 && regs[2] >= 4) {
            vm_size_t got = 0;
            if (vm_read_overwrite(mach_task_self(), (vm_address_t)regs[1], sizeof res, (vm_address_t)&res, &got) != KERN_SUCCESS || got != sizeof res)
                res = 0;
        }
        module_t *mm = module_of((void *)regs[30]);
        static int nb;
        uint64_t break_orig = dm_gate_orig_for_ret(orig_addr);
        LOG("Break#%d reason=%#llx Result=%#x svc at %s+%#llx", ++nb, regs[0], res, mm ? mm->name : "?", break_orig);
        dm_backtrace(regs[29]);
        if (regs[0] & 0x80000000ull) return 0;   // notification only, can continue
        _exit(42);
    }
    case 0x1E: guest_clock_read_wait(); dm_clock_poll(orig_addr, regs); if (!guest_clock_pinned()) dm_clock_fast_refresh(); regs[0] = 0; regs[1] = guest_ticks(); return 0;   // GetSystemTick
    case 0x27: {  // OutputDebugString(str, len)
        if (g_flag.dbg && regs[0] >= 0x1000 && regs[1]) {
            size_t len = regs[1] > 4096 ? 4096 : (size_t)regs[1];
            char buf[4096]; vm_size_t got = 0;
            if (vm_read_overwrite(mach_task_self(), (vm_address_t)regs[0], len, (vm_address_t)buf, &got) == KERN_SUCCESS && got > 0)
                fprintf(stderr, "[guest] %.*s\n", (int)got, buf);
        }
        regs[0] = 0; return 0;
    }
    case 0x29: {  // GetInfo(out*, id, handle, subid) → x1 = value
        uint32_t id = (uint32_t)regs[1]; uint64_t v = 0;   // InfoType is 32 bits wide
        switch (id) {
        // The application has cores 0–5 on Switch 2 and 0–2 on Switch (the NPDM thread capabilities).
        // A profile's app_cores overrides it (DM_GAME_APP_CORES): Hyrule Warriors: Age of Imprisonment (NPDM cores 0-5) crashes about 3 s in with six on this host
        // (a null from its allocator, main+0x289bc) and runs with three, as before f0183b60a; the cause in the game is not known yet (2026-12-04)
        case I_CoreMask: v = DM_GAME_APP_CORES > 0 && DM_GAME_APP_CORES <= 6 ? (1ull << DM_GAME_APP_CORES) - 1 : dm_sdk_ounce() ? 0x3f : 0x7; break;
        case I_PriorityMask: v = 0; break;
        case I_AliasAddr: v = (uint64_t)g_alias; break;   case I_AliasSize: v = g_alias_cap; break;
        case I_HeapAddr:  v = (uint64_t)g_heap;  break;   case I_HeapSize:  v = g_heap_cap;  break;
        case I_AslrAddr:  v = (uint64_t)g_as;    break;   case I_AslrSize:  v = g_reserve;   break;
        case I_StackAddr: v = (uint64_t)g_stack; break;   case I_StackSize: v = g_stack_cap; break;
        case I_TotalMem: case I_TotalNonSys: v = APP_POOL; break;
        case I_UsedMem:  case I_UsedNonSys: {
            size_t bss = g_big_bss_cached ? g_big_bss_bytes : (g_nmod ? big_bss_bytes() : 0);
            v = atomic_load_explicit(&g_heap_cur, memory_order_acquire) + DM_GAME_MEM_USED + bss;
            // with mem_map_limit, the pages mapped in the alias region count too, as on Horizon (the limit in MapPhysicalMemory is the pool less this)
            if (DM_GAME_MEM_MAP_LIMIT) { int64_t am = atomic_load_explicit(&g_alias_mapped, memory_order_acquire); if (am > 0) v += (uint64_t)am; }
            break;
        }
        // the system resource the NPDM declares (profile sys_resource; 32 MB without the key). The SDK's IsVirtualAddressMemoryEnabled is "total != 0": Big Brain Academy's nninitStartup
        // asks StandardAllocator for 60 GB of virtual address memory when it is, and sets a heap only when it is not (its NPDM declares none)
        case I_SysResTotal: v = DM_GAME_SYS_RESOURCE; break; case I_SysResUsed: v = DM_GAME_SYS_RESOURCE ? 0x400000 : 0; break;
        case I_DebuggerAttached: v = 0; break;
        case I_RandomEntropy: { uint64_t dm_entropy64(void); v = dm_entropy64(); break; }   // a deterministic stream when DM_DETCLOCK is on (hle_os.c)
        case I_ProgramId: v = svc_program_id(); break;   // default from the game profile's program_id; DM_PROGRAM_ID=hex overrides
        case I_IsApplication: v = 1; break;
        // nn::os::GetFreeThreadCount (SDK 11+): the thread resource limit less the threads alive, as the kernel answers it (Atmosphère kern_svc_info.cpp). pm gives an application a limit of
        // 96 threads (pm_spec.cpp BaseApplicationThreads; a boost raises it to 256). Monster Train 2's Unity 2022.3 player creates a thread only when this is at least 1: the 0 it got here
        // left its main thread waiting at boot for a thread it never created (main+0x3e1ac4)
        case I_FreeThreadCount: { int thr_limit_used(void); int u = thr_limit_used(); v = u < 96 ? 96 - u : 0; break; }
        case I_UserExcAddr: v = (uint64_t)(uintptr_t)g_user_exc_ctx; break;   // user exception context area: newer SDKs' SetDyingMessageRegion writes to +0x1c0 (0 would write through a null pointer)
        // The kernel's page size (Switch 2 SDKs): nn::ro::ProtectRelro takes it as the alignment of the RELRO bounds (value − 1 as a mask, 0 aborts), the VammManager maps that much up front.
        // Horizon's pages are 4 KB, the alignment of every module's segments (Donkey Kong Bananza)
        case I_PageSize: v = 0x1000; break;
        // Horizon's other types (Atmosphère kern_svc_info.cpp), answered 0 as before they were named: no thread tick count, no SVC permission bits, no I/O region, and no extra alias
        // region size (SDK 18 and later ask for it; only a process created with the extra-size flag has one)
        case I_ThreadTickCount: case I_IsSvcPermitted: case I_IoRegionHint: case I_AliasExtraSize: v = 0; break;
        // The Switch 2's remote region: nnosInitialize builds nn::os::detail::RemoteRegionManager's address space allocator over [type 29, type 29 + type 30), and
        // nn::os::GetRemoteMemoryUsage returns types 31 and 32. The SDK's only user is the GPU driver's boot (nv::InitializeGraphics → nn::gs::sdk::BootGraphicsSystem →
        // BootWithRemoteMemory), which the host's own nv::InitializeGraphics replaces (dm/gfx/hle_nv.c), so the process has no remote region and no remote memory (Donkey Kong Bananza)
        case I_RemoteAddr: case I_RemoteSize: case I_RemoteUsage0: case I_RemoteUsage1: v = 0; break;
        case I_ThreadTickCountDeprecated: v = 0; break;
        case I_ResourceLimit: case I_IdleTick: case I_InitProcIdRange: case I_TransferMemoryHint:
        case I_AddressSpaceSize: case I_ShadowStackAddr: case I_ShadowStackSize: {   // real info types the host has no answer for: 0, as before, with a red line
            static uint8_t seen[I_ShadowStackSize + 1];
            if (!seen[id]) { seen[id] = 1; LOG("[RED] svc GetInfo: unimplemented info type %u (answered 0)", id); }
            break;
        }
        default: {
            // An invalid info type fails before the kernel writes the value: the caller's x1 survives the SVC (upstream 499ae2e3b: NBA 2K26 1.10 stopped at its cover screen on a 0 there)
            static uint8_t seen[64]; if (id < 64 && !seen[id]) { seen[id] = 1; LOG("svc GetInfo: invalid info type %u (ResultInvalidEnumValue, x1 kept)", id); }
            regs[0] = 0xf001;   // ResultInvalidEnumValue (kernel module 1, description 120)
            return 0;
        }
        }
        regs[0] = 0; regs[1] = v; return 0;
    }
    case 0x07: // ExitProcess(): no arguments; the SDK's exit/_exit path ends with it. Returning 0 would run on into post-Finalize code (nn::diag::Abort, Portal 2's LAN exit)
        // The graceful exit (dm_host_shutdown) rather than a bare _exit(0): the pipeline archive, the cloud save and DM_HLECOUNT are written as on a quit (upstream 79c22ce40)
        LOG("svcExitProcess: the guest ended the process");
        dm_host_shutdown("svcExitProcess");
        for (;;) pause();   // dm_host_shutdown returns only to a second caller while the first one ends the process
    case 0x21: case 0x22: { // SendSyncRequest / SendSyncRequestWithUserBuffer: raw HIPC is unserved; fail explicitly instead of leaving an empty TLS response
        if (!g_seen[num & 0xff]) { g_seen[num & 0xff] = 1; LOG("[RED] SVC %#x (SendSyncRequest*) on unhooked handle %#llx: returning ResultInvalidHandle (0xe401)", num, (unsigned long long)regs[0]); }
        regs[0] = 0xe401; return 0;
    }
    default:
        if (!g_seen[num & 0xff]) { g_seen[num & 0xff] = 1; LOG("[RED] SVC %#x x0=%#llx x1=%#llx x2=%#llx (placeholder returns success)", num, regs[0], regs[1], regs[2]); }
        regs[0] = 0; return 0;
    }
}
