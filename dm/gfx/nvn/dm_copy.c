// dm_copy_big (dm_copy.h): large host CPU copies through the SME unit in streaming-SVE mode (dm_copy_ssve.S), A20 audit item 3 (NX18-X2.0 a20-audit-2026-11-29.md,
// a20-items-2026-12-01.md). The system memcpy, on macOS and iOS 27 alike, is a NEON copy (LDNP / STNP) that never enters streaming mode; through the SME unit's own path
// to the L2 this copy measured, on an M4 Max from 128 KB up, 1.3-2.2x memcpy with the source in the caches, 1.0-1.1x from DRAM, and 0.8-1.05x into pages never touched
// (the page faults dominate). What the copy here does, from xnu's doc/arm/sme.md:
// - Chunks of DMC_CHUNK bytes, each one smstart sm ... smstop sm: a thread in streaming mode costs more at every kernel entry (its Z / P state is saved), so it leaves the mode
//   between chunks, and a chunk takes a few microseconds.
// - The pages of each chunk are touched before the switch (a byte of the source read, a byte of the destination written with the source's byte, per 16 KB page): a page fault
//   in streaming mode costs more, and a fresh destination (a malloc of megabytes) would fault on every page (untouched: 0.7x memcpy into fresh pages).
// - One thread at a time (g_busy): the SME unit is shared by the cores of a cluster and the priority control (SMPRI) is not set, so a second thread that finds it busy copies
//   with memcpy rather than queue behind the first.
// - ZA stays off (smstart sm, not smstart), so a context switch saves no ZA / ZT0 state, and no call is made in streaming mode.
// The first streaming instruction of a thread traps once while the kernel allocates its state; that is a one-off cost per thread.
// Switch DM_SSVE_COPY: 1 on (with SME2: hw.optional.arm.FEAT_SME2); unset or 0 memcpy everywhere (the default since 12-01: on the M4 Max it was 0.82-0.89x memcpy into fresh
// memory above 512 KB, the sparse gather's case, and no game run made a copy this large); read once. Energy per byte on the A20 is the open question: the phone A/B
// compares two sessions with the switch at 0 and at 1 (the power ticks' CPU energy, and this file's big-copy line in each tick that had copies).
#include "dm_copy.h"
#include "../../host/dm_line.h"
#if defined(__APPLE__)
#include <TargetConditionals.h>
#endif
#include <mach/mach_time.h>
#include <stdarg.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/sysctl.h>
#include <unistd.h>

// dm.h's log line without the game profile it includes: the host's dm_log replaces this weak one at link time, as dm.h's does
__attribute__((format(printf, 1, 2))) void dm_log(const char *fmt, ...);
__attribute__((weak)) void dm_log(const char *fmt, ...) { va_list ap; va_start(ap, fmt); flockfile(stderr); vfprintf(stderr, fmt, ap); fputc('\n', stderr); funlockfile(stderr); va_end(ap); }
#define LOG(...) dm_log("[dm] " __VA_ARGS__)

#define DMC_CHUNK (256u << 10)

#if defined(__aarch64__)
void dm_ssve_copy(void *dst, const void *src, size_t n);   // dm_copy_ssve.S
#else
size_t dm_ssve_zero_sparse(void *page_aligned_dst, size_t page_aligned_len) {
    uint8_t *p = (uint8_t *)page_aligned_dst;
    size_t len = page_aligned_len & ~(size_t)4095u, dirty = 0;
    for (size_t off = 0; off < len; off += 4096u) {
        const uint64_t *q = (const uint64_t *)(p + off);
        uint64_t acc = 0;
        for (size_t i = 0; i < 512u; i++) acc |= q[i];
        if (acc) { memset(p + off, 0, 4096u); dirty++; }
    }
    return dirty;
}
int dm_ssve_has_nonfinite(const void *data, size_t byte_len, int elem_bytes) {
    const uint8_t *p = (const uint8_t *)data;
    if (elem_bytes == 2) {
        for (size_t i = 0; i + 2u <= byte_len; i += 2u) {
            uint16_t v; memcpy(&v, p + i, 2u);
            if ((v & 0x7c00u) == 0x7c00u) return 1;
        }
    } else if (elem_bytes == 4) {
        for (size_t i = 0; i + 4u <= byte_len; i += 4u) {
            uint32_t v; memcpy(&v, p + i, 4u);
            if ((v & 0x7f800000u) == 0x7f800000u) return 1;
        }
    } else {
        return -1;
    }
    return 0;
}
void dm_ssve_deswizzle_gobs(uint8_t *dst_row0, size_t pitch, const uint8_t *gob_src, size_t num_gobs_x, size_t gob_stride) {
    static const uint16_t xoff[4] = {0, 32, 256, 288};
    static const uint16_t yoff[8] = {0, 16, 64, 80, 128, 144, 192, 208};
    for (size_t gx = 0; gx < num_gobs_x; gx++, dst_row0 += 64u, gob_src += gob_stride) {
        for (size_t r = 0; r < 8u; r++) {
            uint8_t *dst = dst_row0 + r * pitch;
            const uint8_t *src = gob_src + yoff[r];
            for (size_t c = 0; c < 4u; c++) memcpy(dst + c * 16u, src + xoff[c], 16u);
        }
    }
}
#endif

// Read-mostly feature/mode switches and host page size isolated onto their own 128 B line (also TSan race-free).
typedef struct { _Atomic int force, hw, on; _Atomic size_t pg; } dm_copy_cfg_t;
DM_LINE(dm_copy_cfg_t, g_cfg, { -1, -1, -1, 0 });
#define g_cfg (g_cfg_line_.g_cfg)
// Isolate the cluster-wide SME gate (<= 2 concurrent streaming threads per cluster) and each per-site stat counter onto its own 128 B Shared LL cache line
// (Apple Silicon CPU Optimization Guide 5.0 Ch. 5 & 6) so concurrent threads never false-share g_busy or adjacent sites (~50 ns cross-cluster bounce).
DM_LINE(atomic_int, g_busy);
#define g_busy (g_busy_line_.g_busy)
typedef struct {
    _Alignas(128) _Atomic uint64_t calls;
    _Atomic uint64_t bytes, ticks, streamed;
} dm_copy_stat_t;
_Static_assert(sizeof(dm_copy_stat_t) == 128 && _Alignof(dm_copy_stat_t) == 128,
               "each dm_copy site stat occupies its own 128-byte Shared LL cache line");
DM_LINE_ARR(dm_copy_stat_t, g_st, [DMC_N]);
#define g_st (g_st_line_.g_st)

static int sme2_present(void) {   // read once
#if defined(__aarch64__)
    int cur = atomic_load_explicit(&g_cfg.hw, memory_order_relaxed);
    if (cur < 0) { int v = 0; size_t len = sizeof v; cur = sysctlbyname("hw.optional.arm.FEAT_SME2", &v, &len, NULL, 0) == 0 && v; atomic_store_explicit(&g_cfg.hw, cur, memory_order_relaxed); }
    return cur;
#else
    return 0;
#endif
}

int dm_sme2_available(void) { return sme2_present(); }

int dm_sme2_try_enter(void) {
    if (!sme2_present()) return 0;
    int cur = atomic_load_explicit(&g_busy, memory_order_relaxed);
    while (cur < 2) {
        if (atomic_compare_exchange_weak_explicit(&g_busy, &cur, cur + 1,
                                                  memory_order_acquire, memory_order_relaxed))
            return 1;
    }
    return 0;
}

void dm_sme2_leave(void) {
    atomic_fetch_sub_explicit(&g_busy, 1, memory_order_release);
}

static size_t host_page_size(void) {
    size_t pg = atomic_load_explicit(&g_cfg.pg, memory_order_relaxed);
    if (!pg) {
        int p = getpagesize();
        pg = p > 0 ? (size_t)p : 16384u;
        atomic_store_explicit(&g_cfg.pg, pg, memory_order_relaxed);
    }
    return pg;
}

int dm_copy_ssve(void) {
    int cur = atomic_load_explicit(&g_cfg.on, memory_order_relaxed);
    if (cur < 0) {
        const char *e = getenv("DM_SSVE_COPY");
        int want;
        if (e && e[0]) want = !strcmp(e, "1");
        else {
#if defined(TARGET_OS_IPHONE) && TARGET_OS_IPHONE && !(defined(TARGET_OS_MACCATALYST) && TARGET_OS_MACCATALYST)
            want = 1;
#else
            want = 0;
#endif
        }
        int hw = sme2_present();
        cur = want && hw;
        int exp = -1;
        if (atomic_compare_exchange_strong_explicit(&g_cfg.on, &exp, cur, memory_order_relaxed, memory_order_relaxed)) {
            LOG("DM_SSVE_COPY: copies of %u KB and more %s", DMC_MIN >> 10, cur ? "through the SME unit in streaming-SVE mode (on)" :
                !want ? "with memcpy (the default; =1 for streaming)" : "with memcpy: this CPU has no SME2");
        }
    }
    int f = atomic_load_explicit(&g_cfg.force, memory_order_relaxed);
    return f >= 0 ? f && sme2_present() : cur;
}
void dm_copy_big_force(int mode) { atomic_store_explicit(&g_cfg.force, mode < 0 ? -1 : !!mode, memory_order_relaxed); }

static int ssve_chunks(uint8_t *d, const uint8_t *s, size_t n) {
#if defined(__aarch64__)
    size_t head = (4096u - ((uintptr_t)d & 4095u)) & 4095u;
    if (head >= n) return 0;
    size_t tail = (n - head) & 4095u;
    size_t mid = n - head - tail;
    if (mid < 16384u) return 0;

    // Zero-store residency check via mincore() over host-page-aligned [lo, hi):
    // For <= 64 host pages (<= 1 MiB on 16 KiB pages), a single mincore() syscall checks every page (including interior holes);
    // for > 64 host pages, an O(1) 3-page probe (first, middle, last) avoids walking thousands of pages on already-resident staging buffers.
    // If any checked page is !MINCORE_INCORE, auto mode (force < 0) falls back immediately to memcpy (zero fresh-page regression),
    // while forced test/bench mode (force == 1) scans in 1024-page (16 MiB) windows and faults only the missing pages before streaming.
    size_t pg = host_page_size();
    uintptr_t lo = (uintptr_t)d & ~(pg - 1u);
    uintptr_t hi = ((uintptr_t)d + n + pg - 1u) & ~(pg - 1u);
    size_t npages = (size_t)((hi - lo) / pg);
    int forced = atomic_load_explicit(&g_cfg.force, memory_order_relaxed) == 1;
    int all_incore = 1;
    if (npages <= 64u) {
        char vec64[64];
        if (mincore((const void *)lo, hi - lo, vec64) != 0) {
            all_incore = 0;
        } else {
            for (size_t i = 0; i < npages; i++) {
                if (!(vec64[i] & MINCORE_INCORE)) {
                    all_incore = 0;
                    break;
                }
            }
        }
    } else {
        char pv = 0;
        uintptr_t last_pg = hi - pg;
        uintptr_t mid_pg = lo + (npages >> 1) * pg;
        if (mincore((const void *)lo, pg, &pv) != 0 || !(pv & MINCORE_INCORE)) all_incore = 0;
        else if (last_pg > lo && (mincore((const void *)last_pg, pg, &pv) != 0 || !(pv & MINCORE_INCORE))) all_incore = 0;
        else if (mid_pg > lo && mid_pg < last_pg && (mincore((const void *)mid_pg, pg, &pv) != 0 || !(pv & MINCORE_INCORE))) all_incore = 0;
    }
    if (!all_incore) {
        if (!forced) return 0;
        char vec[1024];
        for (uintptr_t p = lo; p < hi;) {
            size_t rem_pg = (size_t)((hi - p) / pg);
            size_t win_pg = rem_pg < sizeof(vec) ? rem_pg : sizeof(vec);
            if (mincore((const void *)p, win_pg * pg, vec) != 0) {
                for (size_t i = 0; i < win_pg; i++) {
                    uintptr_t pg_addr = p + i * pg;
                    uintptr_t touch = pg_addr < (uintptr_t)d ? (uintptr_t)d : pg_addr;
                    if (touch < (uintptr_t)d + n) {
                        size_t off = (size_t)(touch - (uintptr_t)d);
                        ((volatile uint8_t *)d)[off] = ((const volatile uint8_t *)s)[off];
                    }
                }
                p += win_pg * pg;
                continue;
            }
            for (size_t i = 0; i < win_pg; i++) {
                if (!(vec[i] & MINCORE_INCORE)) {
                    uintptr_t pg_addr = p + i * pg;
                    uintptr_t touch = pg_addr < (uintptr_t)d ? (uintptr_t)d : pg_addr;
                    if (touch < (uintptr_t)d + n) {
                        size_t off = (size_t)(touch - (uintptr_t)d);
                        ((volatile uint8_t *)d)[off] = ((const volatile uint8_t *)s)[off];
                    }
                }
            }
            p += win_pg * pg;
        }
    }

    // Peel unaligned head/tail outside the 4 KiB-aligned interior so core memcpy never shares a 4 KiB page with dm_ssve_copy.
    if (head) memcpy(d, s, head);
    uint8_t *dm = d + head;
    const uint8_t *sm = s + head;
    for (size_t o = 0; o < mid;) {
        size_t k = mid - o < DMC_CHUNK ? mid - o : DMC_CHUNK;
        dm_ssve_copy(dm + o, sm + o, k);
        o += k;
    }
    if (tail) memcpy(dm + mid, sm + mid, tail);
    return 1;
#else
    (void)d; (void)s; (void)n;
    return 0;
#endif
}

void dm_copy_big(void *dst, const void *src, size_t n, int site) {
    if (n < DMC_MIN) { memmove(dst, src, n); return; }
    uint8_t *d = dst; const uint8_t *s = src;
    if (d < s + n && s < d + n) { memmove(dst, src, n); return; }   // overlapping: memmove's semantics, never streamed
    if ((unsigned)site >= DMC_N) site = DMC_OTHER;
    uint64_t t0 = mach_absolute_time(); int streamed = 0;
    if (dm_copy_ssve() && dm_sme2_try_enter()) {
        streamed = ssve_chunks(d, s, n);
        dm_sme2_leave();
    }
    if (!streamed) memcpy(d, s, n);
    uint64_t t1 = mach_absolute_time();
    atomic_fetch_add_explicit(&g_st[site].calls, 1, memory_order_relaxed); atomic_fetch_add_explicit(&g_st[site].bytes, n, memory_order_relaxed);
    atomic_fetch_add_explicit(&g_st[site].ticks, t1 - t0, memory_order_relaxed);
    if (streamed) atomic_fetch_add_explicit(&g_st[site].streamed, n, memory_order_relaxed);
}

int dm_copy_big_text(char *out, size_t n) {
    static const char *const name[DMC_N] = {"sparse gathers", "linear texture rows", "pool tables", "unaligned vertex streams", "capture regions", "other"};
    static uint64_t last[DMC_N][4];   // the power tick's thread only
    static mach_timebase_info_data_t tb;
    if (!tb.denom) mach_timebase_info(&tb);
    double tick_to_ms = tb.denom ? (double)tb.numer / ((double)tb.denom * 1e6) : 0.0;
    size_t o = 0; int any = 0; if (n) out[0] = 0;
    for (int i = 0; i < DMC_N; i++) {
        uint64_t c = atomic_load_explicit(&g_st[i].calls, memory_order_relaxed), b = atomic_load_explicit(&g_st[i].bytes, memory_order_relaxed),
                 t = atomic_load_explicit(&g_st[i].ticks, memory_order_relaxed), sb = atomic_load_explicit(&g_st[i].streamed, memory_order_relaxed);
        if (c == last[i][0]) continue;
        if (o < n) o += (size_t)snprintf(out + o, n - o, "%s%s %llu, %.1f MB in %.2f ms (%.1f MB streamed)", any ? "; " : "", name[i], (unsigned long long)(c - last[i][0]),
                                         (b - last[i][1]) / 1048576.0, (double)(t - last[i][2]) * tick_to_ms, (sb - last[i][3]) / 1048576.0);
        last[i][0] = c; last[i][1] = b; last[i][2] = t; last[i][3] = sb; any = 1;
    }
    if (any && o < n) snprintf(out + o, n - o, "; streaming SVE %s", dm_copy_ssve() ? "on" : "off");
    return any;
}
