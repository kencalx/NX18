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
#include <stdarg.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/sysctl.h>
#include <time.h>
#include <unistd.h>

// dm.h's log line without the game profile it includes: the host's dm_log replaces this weak one at link time, as dm.h's does
__attribute__((format(printf, 1, 2))) void dm_log(const char *fmt, ...);
__attribute__((weak)) void dm_log(const char *fmt, ...) { va_list ap; va_start(ap, fmt); flockfile(stderr); vfprintf(stderr, fmt, ap); fputc('\n', stderr); funlockfile(stderr); va_end(ap); }
#define LOG(...) dm_log("[dm] " __VA_ARGS__)

#define DMC_CHUNK (256u << 10)

#if defined(__aarch64__)
void dm_ssve_copy(void *dst, const void *src, size_t n);   // dm_copy_ssve.S
#endif

static size_t g_pg = 16384;   // the VM page size (getpagesize, at the first streamed copy): 16 KB on arm64 macOS and iOS
// Read-mostly feature/mode switches isolated onto their own 128 B line (also TSan race-free).
typedef struct { _Atomic int force, hw, on; } dm_copy_cfg_t;
DM_LINE(dm_copy_cfg_t, g_cfg, { -1, -1, -1 });
#define g_cfg (g_cfg_line_.g_cfg)
// Isolate the cluster-wide SME gate and each per-site stat counter onto its own 128 B Shared LL cache line
// (Apple Silicon CPU Optimization Guide 5.0 Ch. 5) so concurrent threads never false-share g_busy or adjacent sites (~50 ns cross-cluster bounce).
DM_LINE(atomic_int, g_busy);
#define g_busy (g_busy_line_.g_busy)
typedef struct {
    _Alignas(128) _Atomic uint64_t calls;
    _Atomic uint64_t bytes, ns, streamed;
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
int dm_copy_ssve(void) {
    int cur = atomic_load_explicit(&g_cfg.on, memory_order_relaxed);
    if (cur < 0) {
        const char *e = getenv("DM_SSVE_COPY"); int want = e && !strcmp(e, "1"), hw = sme2_present();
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

static void ssve_chunks(uint8_t *d, const uint8_t *s, size_t n) {
#if defined(__aarch64__)
    // Pre-touch all pages once up front before entering streaming mode: faults happen outside SM (avoiding costly streaming-mode traps), and core stores are not
    // interleaved between SME chunks (Guide 5.0 Ch. 6.7.2-6.7.3: core-vs-SME memory ordering operates at 4 KiB granularity). One byte per 16 KiB host page, writing
    // the source's byte so dst never holds an unrelated value.
    for (size_t t = 0; t < n; t += g_pg) ((volatile uint8_t *)d)[t] = ((const volatile uint8_t *)s)[t];
    if (n) ((volatile uint8_t *)d)[n - 1] = ((const volatile uint8_t *)s)[n - 1];
    for (size_t o = 0; o < n;) {
        size_t k = n - o < DMC_CHUNK ? n - o : DMC_CHUNK;
        dm_ssve_copy(d + o, s + o, k);
        o += k;
    }
#else
    memcpy(d, s, n);
#endif
}

void dm_copy_big(void *dst, const void *src, size_t n, int site) {
    if (n < DMC_MIN) { memmove(dst, src, n); return; }
    uint8_t *d = dst; const uint8_t *s = src;
    if (d < s + n && s < d + n) { memmove(dst, src, n); return; }   // overlapping: memmove's semantics, never streamed
    if ((unsigned)site >= DMC_N) site = DMC_OTHER;
    uint64_t t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW); int streamed = 0;
    if (dm_copy_ssve()) {
        int idle = 0;
        if (atomic_compare_exchange_strong_explicit(&g_busy, &idle, 1, memory_order_acquire, memory_order_relaxed)) {
            static int pg; if (!pg) { pg = getpagesize(); if (pg > 0) g_pg = (size_t)pg; else pg = 1; }
            ssve_chunks(d, s, n); streamed = 1;
            atomic_store_explicit(&g_busy, 0, memory_order_release);
        }
    }
    if (!streamed) memcpy(d, s, n);
    uint64_t t1 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    atomic_fetch_add_explicit(&g_st[site].calls, 1, memory_order_relaxed); atomic_fetch_add_explicit(&g_st[site].bytes, n, memory_order_relaxed);
    atomic_fetch_add_explicit(&g_st[site].ns, t1 - t0, memory_order_relaxed);
    if (streamed) atomic_fetch_add_explicit(&g_st[site].streamed, n, memory_order_relaxed);
}

int dm_copy_big_text(char *out, size_t n) {
    static const char *const name[DMC_N] = {"sparse gathers", "linear texture rows", "pool tables", "unaligned vertex streams", "capture regions", "other"};
    static uint64_t last[DMC_N][4];   // the power tick's thread only
    size_t o = 0; int any = 0; if (n) out[0] = 0;
    for (int i = 0; i < DMC_N; i++) {
        uint64_t c = atomic_load_explicit(&g_st[i].calls, memory_order_relaxed), b = atomic_load_explicit(&g_st[i].bytes, memory_order_relaxed),
                 t = atomic_load_explicit(&g_st[i].ns, memory_order_relaxed), sb = atomic_load_explicit(&g_st[i].streamed, memory_order_relaxed);
        if (c == last[i][0]) continue;
        if (o < n) o += (size_t)snprintf(out + o, n - o, "%s%s %llu, %.1f MB in %.2f ms (%.1f MB streamed)", any ? "; " : "", name[i], (unsigned long long)(c - last[i][0]),
                                         (b - last[i][1]) / 1048576.0, (t - last[i][2]) / 1e6, (sb - last[i][3]) / 1048576.0);
        last[i][0] = c; last[i][1] = b; last[i][2] = t; last[i][3] = sb; any = 1;
    }
    if (any && o < n) snprintf(out + o, n - o, "; streaming SVE %s", dm_copy_ssve() ? "on" : "off");
    return any;
}
