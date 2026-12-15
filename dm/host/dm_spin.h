// Short host waits on a word another thread will change (DM_HOST_SPIN): WFET instead of a yield spin.
// Apple's tuning guide asks not to keep threads busy in yield loops. A wait that usually ends within a thread switch (on the M4 Max a blocked thread's wake took 5.5 µs at p50,
// os_sync_wait_on_address / os_sync_wake_by_address_any) is better spun than blocked, but a `yield` spin keeps the core running flat out. WFET (FEAT_WFxT, Apple M4 / A18 and later)
// arms the exclusive monitor on the watched line (LDAXR) and stops the core until another core writes that line, an event arrives (the kernel's event stream, about every 1.2 µs on
// the Mac) or the deadline in CNTVCT ticks passes. Measured on the M4 Max (dm/host/tests/t_host_spin.c --bench): wake latency after the store p50 42-83 ns, as the yield spin's
// 83 ns, against 5.5-6.1 µs blocked; the process's energy (both threads, RUSAGE_INFO_V6 ri_energy_nj) per 5 µs wait 32 µJ against 57 spinning on `yield` and 50 blocked, per 20 µs
// wait 127 against 233 and 108. xnu lets EL0 run WFE / WFET
// (SCTLR_EL1.nTWE is in SCTLR_EL1_REQUIRED). DM_HOST_SPIN=0 (or yield) keeps the old yield spins; without FEAT_WFxT the old spins run too.
// The thread stays on its core while it waits (the scheduler sees it running), so callers bound the wait to a few µs and block after it, as before.
#ifndef DM_SPIN_H
#define DM_SPIN_H
#include <stdatomic.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#if defined(__APPLE__)
#include <sys/sysctl.h>
#endif

// Lock-free 128 B cache-line-isolated global thermal level (strong definition in hle_os.c; weak fallback here so standalone tests link cleanly on Mach-O).
// 0 = Nominal, 1 = Fair, 2 = Serious, 3 = Critical.
#ifndef NX_DM_THERMAL_LEVEL_LINE_DECLARED
#define NX_DM_THERMAL_LEVEL_LINE_DECLARED 1
_Alignas(128) union { _Atomic int v; char pad[128]; } dm_thermal_level_line_ __attribute__((weak));
#endif
static inline int dm_thermal_fast(void) {
    return &dm_thermal_level_line_ ? atomic_load_explicit(&dm_thermal_level_line_.v, memory_order_relaxed) : 0;
}
static inline uint64_t dm_spin_scale_thermal(uint64_t ns) {
    int th = dm_thermal_fast();
    return th <= 0 ? ns : th == 1 ? (ns >> 2) : 0;
}

static int dm_spin_v = -1;   // per translation unit: -1 not read yet, 0 yield spins, 1 WFET
#if defined(__aarch64__)
static int dm_spin_ecv_v = -1;   // per translation unit: -1 not read yet, 0 M1/A14 (isb + cntvct_el0), 1 M2+/A15+ (FEAT_ECV cntvctss_el0)
#endif
static inline int dm_spin_wfet(void) {
    int v = __atomic_load_n(&dm_spin_v, __ATOMIC_RELAXED);
    if (__builtin_expect(v >= 0, 1)) return v;
    const char *e = getenv("DM_HOST_SPIN");
    int on = !(e && (!strcmp(e, "0") || !strcmp(e, "yield") || !strcmp(e, "off")));
#if defined(__aarch64__) && defined(__APPLE__)
    int f = 0; size_t n = sizeof f;
    if (on && (sysctlbyname("hw.optional.arm.FEAT_WFxT", &f, &n, NULL, 0) || !f)) on = 0;
#else
    on = 0;
#endif
    __atomic_store_n(&dm_spin_v, on, __ATOMIC_RELAXED);
#if defined(__aarch64__)
    if (on) __atomic_store_n(&dm_spin_ecv_v, 1, __ATOMIC_RELAXED);   // FEAT_WFxT (M4/A18+) strictly implies FEAT_ECV
#endif
    return on;
}
// Exact overflow-free conversion from nanoseconds to counter ticks at `freq` Hz (1 GHz on M4+ under macOS 27, 24 MHz on older parts).
// 64-bit `(ns * f) / 1000000000ull` wrapped uint64_t at ns >= 768,614,336,405 (~768.6 s) on 24 MHz; 128-bit arithmetic is overflow-free for all uint64_t ns (freq <= 1 GHz).
static inline uint64_t dm_cnt_ticks_for_freq(uint64_t ns, uint64_t freq) {
    if (freq == 1000000000ull) return ns;
#if defined(__SIZEOF_INT128__)
    return (uint64_t)(((unsigned __int128)ns * (unsigned __int128)freq) / 1000000000ull);
#else
    return (ns / 1000000000ull) * freq + ((ns % 1000000000ull) * freq) / 1000000000ull;
#endif
}
#if defined(__aarch64__)
static inline int dm_spin_ecv(void) {
    int v = __atomic_load_n(&dm_spin_ecv_v, __ATOMIC_RELAXED);
    if (__builtin_expect(v >= 0, 1)) return v;
    int on = 0;
#if defined(__APPLE__)
    int f = 0; size_t n = sizeof f;
    if (!sysctlbyname("hw.optional.arm.FEAT_ECV", &f, &n, NULL, 0) && f) on = 1;
#endif
    __atomic_store_n(&dm_spin_ecv_v, on, __ATOMIC_RELAXED);
    return on;
}
// Self-synchronizing virtual counter (FEAT_ECV CNTVCTSS_EL0 = S3_3_C14_C0_6, encoding 0xd53be0c0; M2/A15+, implied by FEAT_WFxT on M4/A18+).
// Non-speculative with zero ISB pipeline flush, and assembles cleanly on -mcpu=apple-m1 baseline builds with no .arch overrides.
static inline uint64_t dm_cntvctss(void) {
    uint64_t v;
    __asm__ volatile("mrs %0, S3_3_C14_C0_6" : "=r"(v) : : "memory");
    return v;
}
static inline uint64_t dm_cntvct(void) {
    if (__builtin_expect(dm_spin_ecv(), 1)) return dm_cntvctss();
    uint64_t v;
    // M1/A14 fallback when FEAT_ECV (CNTVCTSS_EL0) is absent.
    __asm__ volatile(
        "isb\n\t"
        "mrs %0, cntvct_el0"
        : "=r"(v) : : "memory");
    return v;
}
// CNTVCT ticks for ns nanoseconds (1 GHz on the M4 Max under macOS 27, 24 MHz on older parts)
static inline uint64_t dm_cnt_ticks(uint64_t ns) {
    static uint64_t frq;
    uint64_t f = __atomic_load_n(&frq, __ATOMIC_RELAXED);
    if (!f) { __asm__ volatile("mrs %0, cntfrq_el0" : "=r"(f)); if (!f) f = 24000000; __atomic_store_n(&frq, f, __ATOMIC_RELAXED); }
    return dm_cnt_ticks_for_freq(ns, f);
}
static inline void dm_wfet(uint64_t deadline) { register uint64_t x0 __asm__("x0") = deadline; __asm__ volatile(".inst 0xd5031000" : : "r"(x0) : "memory"); }   // wfet x0
// One WFE-armed look at *p: returns its value now; when that is still old, first waits for a write to its line, an event or the deadline (CNTVCT ticks). Callers loop and check
static inline uint64_t dm_wfe_once64(_Atomic uint64_t *p, uint64_t old, uint64_t deadline) {
    uint64_t v; __asm__ volatile("ldaxr %0, [%1]" : "=r"(v) : "r"(p) : "memory");
    if (v == old) { dm_wfet(deadline); __asm__ volatile("ldar %0, [%1]" : "=r"(v) : "r"(p) : "memory"); }
    __asm__ volatile("clrex" : : : "memory");
    return v;
}
static inline uint32_t dm_wfe_once32(_Atomic uint32_t *p, uint32_t old, uint64_t deadline) {
    uint32_t v; __asm__ volatile("ldaxr %w0, [%1]" : "=r"(v) : "r"(p) : "memory");
    if (v == old) { dm_wfet(deadline); __asm__ volatile("ldar %w0, [%1]" : "=r"(v) : "r"(p) : "memory"); }
    __asm__ volatile("clrex" : : : "memory");
    return v;
}
#endif
// Pure-timer low-power wait until CNTVCTSS_EL0 >= deadline_ticks (no dummy exclusive-monitor cache line).
// Uses FEAT_WFxT WFET (.inst 0xd5031000 on x0) rather than WFIT (0xd5031020), because XNU traps WFIT at EL0
// with SIGILL (SCTLR_EL1.nTWI=0) while permitting WFET (SCTLR_EL1.nTWE=1); falls back to yield without FEAT_WFxT.
static inline void dm_wfit_until(uint64_t deadline_ticks) {
#if defined(__aarch64__)
    if (dm_spin_wfet()) {
        for (;;) {
            if (dm_cntvctss() >= deadline_ticks) return;
            register uint64_t r0 __asm__("x0") = deadline_ticks;
            __asm__ volatile(".inst 0xd5031000" : : "r"(r0) : "memory");
        }
    }
    while (dm_cntvct() < deadline_ticks) __builtin_arm_yield();
#else
    (void)deadline_ticks;
#endif
}
// Wait up to ns for *p to reach at least want (WFET, or the old yield spin with DM_HOST_SPIN=0): 1 if it did. iters: the old spin's count, used only by the yield spin
static inline int dm_spin_ge64(_Atomic uint64_t *p, uint64_t want, uint64_t ns, int iters) {
    uint64_t v = atomic_load_explicit(p, memory_order_acquire);
    if (v >= want) return 1;
#if defined(__aarch64__)
    if (dm_spin_wfet()) {
        uint64_t ticks = dm_cnt_ticks(ns);
        if (!ticks) return 0;
        uint64_t dl = dm_cntvctss() + ticks;
        for (;;) {
            v = dm_wfe_once64(p, v, dl);
            if (v >= want) return 1;
            if (dm_cntvctss() >= dl) return 0;
        }
    }
#endif
    (void)ns;
    for (int i = 0; i < iters; i++) {
#if defined(__aarch64__)
        __builtin_arm_yield();
#endif
        if (atomic_load_explicit(p, memory_order_acquire) >= want) return 1;
    }
    return atomic_load_explicit(p, memory_order_acquire) >= want;
}
// Wait up to ns for *p to differ from old: its value (old if it did not change). iters: the old poll's count of plain loads, used with DM_HOST_SPIN=0
static inline uint64_t dm_spin_ne64(_Atomic uint64_t *p, uint64_t old, uint64_t ns, int iters) {
    uint64_t v = atomic_load_explicit(p, memory_order_acquire);
    if (v != old) return v;
#if defined(__aarch64__)
    if (dm_spin_wfet()) {
        uint64_t ticks = dm_cnt_ticks(ns);
        if (!ticks) return v;
        uint64_t dl = dm_cntvctss() + ticks;
        for (;;) {
            v = dm_wfe_once64(p, v, dl);
            if (v != old || dm_cntvctss() >= dl) return v;
        }
    }
#endif
    (void)ns;
    for (int i = 0; i < iters && v == old; i++) v = atomic_load_explicit(p, memory_order_acquire);
    return v;
}
#endif
