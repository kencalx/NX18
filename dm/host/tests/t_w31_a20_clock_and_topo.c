// Portable C11 unit test & microbenchmark for Wave 31 Track 1 (W31-1):
//   1. Apple Silicon Guide 5.0 3-tier (Super + Performance) non-Efficiency core count
//      across simulated sysctl tables (M4 Max, M5, M5 Pro, M5 Max, M6, A17 Pro, A20 Pro,
//      unknown-tier & nperflevels fallback) + live Apple Silicon sysctlbyname under __APPLE__.
//   2. Direct HLE fast-path for nn::os::GetSystemTick & GetSystemTickFrequency with
//      acquire/release + relaxed clock atomics (dm_clock_reads, freeze/unfreeze continuity,
//      GFZ_WAIT_MASK blocking/wake + dm_host_work bypass, Switch 1 19.2 MHz vs Switch 2
//      Ounce 31.25 MHz, deterministic clock transition).
//   3. Lock-free per-thread covered-span seqlock fast-path for fl_add / fl_drop / nvn_flushed
//      parity (merging, splitting, ring-buffer repeated flushes, same-thread & peer-thread
//      TLS invalidation on fl_drop, address reuse, concurrent stress) + lock-free ft_flush
//      zero-check parity.
//   4. Optional `--bench` mode comparing lock-free vs mutex fl_add and GetSystemTick throughput.
//
// Build & run:
//   Windows (Clang 23): clang -std=c11 -O2 -Wall -Wextra -Werror -fsanitize=address,undefined \
//                       dm/host/tests/t_w31_a20_clock_and_topo.c -o t_w31_a20_clock_and_topo.exe
//   macOS (ARM64):      clang -std=c11 -O2 -Wall -Wextra -Werror -fsanitize=address,undefined \
//                       -pthread dm/host/tests/t_w31_a20_clock_and_topo.c -o t_w31_a20_clock_and_topo

#ifdef _WIN32
#ifndef _CRT_SECURE_NO_WARNINGS
#define _CRT_SECURE_NO_WARNINGS
#endif
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#else
#ifndef __APPLE__
#define _POSIX_C_SOURCE 200809L
#endif
#include <pthread.h>
#include <strings.h>
#include <time.h>
#include <unistd.h>
#ifdef __APPLE__
#include <mach/mach_time.h>
#include <sys/sysctl.h>
#endif
#endif

#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

// ---------------------------------------------------------------------------
// Portable threading, timing, and string helpers
// ---------------------------------------------------------------------------
#ifdef _WIN32
static int ascii_strcasecmp(const char *a, const char *b) { return _stricmp(a, b); }

typedef CRITICAL_SECTION t_mutex_t;
typedef CONDITION_VARIABLE t_cond_t;
typedef HANDLE t_thread_t;

static void t_mutex_init(t_mutex_t *m) { InitializeCriticalSection(m); }
static void t_mutex_destroy(t_mutex_t *m) { DeleteCriticalSection(m); }
static void t_mutex_lock(t_mutex_t *m) { EnterCriticalSection(m); }
static void t_mutex_unlock(t_mutex_t *m) { LeaveCriticalSection(m); }
static void t_cond_init(t_cond_t *c) { InitializeConditionVariable(c); }
static void t_cond_destroy(t_cond_t *c) { (void)c; }
static void t_cond_wait(t_cond_t *c, t_mutex_t *m) { (void)SleepConditionVariableCS(c, m, INFINITE); }
static void t_cond_broadcast(t_cond_t *c) { WakeAllConditionVariable(c); }
static void t_sleep_ms(unsigned ms) { Sleep(ms); }

typedef struct {
    void *(*fn)(void *);
    void *arg;
} win_thr_tramp_t;

static DWORD WINAPI win_thr_entry(LPVOID p) {
    win_thr_tramp_t *t = (win_thr_tramp_t *)p;
    void *(*fn)(void *) = t->fn;
    void *arg = t->arg;
    free(t);
    (void)fn(arg);
    return 0;
}

static int t_thread_create(t_thread_t *th, void *(*fn)(void *), void *arg) {
    win_thr_tramp_t *t = (win_thr_tramp_t *)malloc(sizeof *t);
    if (!t) return -1;
    t->fn = fn;
    t->arg = arg;
    HANDLE h = CreateThread(NULL, 0, win_thr_entry, t, 0, NULL);
    if (!h) {
        free(t);
        return -1;
    }
    *th = h;
    return 0;
}

static void t_thread_join(t_thread_t th) {
    (void)WaitForSingleObject(th, INFINITE);
    CloseHandle(th);
}

static uint64_t host_mono_ns(void) {
    static LARGE_INTEGER freq;
    static int init = 0;
    if (!init) {
        QueryPerformanceFrequency(&freq);
        init = 1;
    }
    LARGE_INTEGER now;
    QueryPerformanceCounter(&now);
    uint64_t q = (uint64_t)now.QuadPart;
    uint64_t f = (uint64_t)freq.QuadPart;
    uint64_t sec = q / f;
    uint64_t rem = q % f;
    return sec * UINT64_C(1000000000) + (rem * UINT64_C(1000000000)) / f;
}
#else
static int ascii_strcasecmp(const char *a, const char *b) { return strcasecmp(a, b); }

typedef pthread_mutex_t t_mutex_t;
typedef pthread_cond_t t_cond_t;
typedef pthread_t t_thread_t;

static void t_mutex_init(t_mutex_t *m) { pthread_mutex_init(m, NULL); }
static void t_mutex_destroy(t_mutex_t *m) { pthread_mutex_destroy(m); }
static void t_mutex_lock(t_mutex_t *m) { pthread_mutex_lock(m); }
static void t_mutex_unlock(t_mutex_t *m) { pthread_mutex_unlock(m); }
static void t_cond_init(t_cond_t *c) { pthread_cond_init(c, NULL); }
static void t_cond_destroy(t_cond_t *c) { pthread_cond_destroy(c); }
static void t_cond_wait(t_cond_t *c, t_mutex_t *m) { pthread_cond_wait(c, m); }
static void t_cond_broadcast(t_cond_t *c) { pthread_cond_broadcast(c); }
static void t_sleep_ms(unsigned ms) {
    struct timespec ts;
    ts.tv_sec = (time_t)(ms / 1000u);
    ts.tv_nsec = (long)((ms % 1000u) * 1000000u);
    nanosleep(&ts, NULL);
}
static int t_thread_create(t_thread_t *th, void *(*fn)(void *), void *arg) {
    return pthread_create(th, NULL, fn, arg);
}
static void t_thread_join(t_thread_t th) { (void)pthread_join(th, NULL); }

static uint64_t host_mono_ns(void) {
#ifdef __APPLE__
    static mach_timebase_info_data_t tb;
    if (!tb.denom) mach_timebase_info(&tb);
    uint64_t t = mach_absolute_time();
    return (uint64_t)(((__uint128_t)t * tb.numer) / tb.denom);
#else
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * UINT64_C(1000000000) + (uint64_t)ts.tv_nsec;
#endif
}
#endif

static _Atomic int g_checks = 0;
static _Atomic int g_failed = 0;

#define CHECK(cond, msg) do { \
    atomic_fetch_add_explicit(&g_checks, 1, memory_order_relaxed); \
    if (!(cond)) { \
        atomic_fetch_add_explicit(&g_failed, 1, memory_order_relaxed); \
        fprintf(stderr, "FAIL (line %d): %s\n", __LINE__, (msg)); \
    } \
} while (0)

// ---------------------------------------------------------------------------
// 1. Apple Silicon Guide 5.0 3-Tier (Super + Performance) Topology Summation
//    Mirrors dm/gfx/nvn/nvn_mtl.m (mtl_perf_physical_cpus),
//            dm/gfx/nvn/hle_nvn.c (nvn_host_pcores),
//            dm/ios/Sources/main.m (ios_perf_physical_cpus).
// ---------------------------------------------------------------------------
typedef struct {
    const char *key;
    int is_str;
    const char *str_val;
    int int_val;
} fake_sysctl_kv;

typedef struct {
    const fake_sysctl_kv *entries;
    size_t count;
} fake_sysctl_table;

static int fake_sysctlbyname(const fake_sysctl_table *tbl, const char *name, void *oldp, size_t *oldlenp) {
    for (size_t i = 0; i < tbl->count; i++) {
        if (strcmp(tbl->entries[i].key, name) != 0) continue;
        if (tbl->entries[i].is_str) {
            const char *s = tbl->entries[i].str_val;
            size_t len = strlen(s) + 1;
            if (*oldlenp < len) len = *oldlenp;
            if (len > 0) memcpy(oldp, s, len);
            *oldlenp = len;
            return 0;
        } else {
            if (*oldlenp < sizeof(int)) return -1;
            int v = tbl->entries[i].int_val;
            memcpy(oldp, &v, sizeof v);
            *oldlenp = sizeof v;
            return 0;
        }
    }
    return -1;
}

// Exact summation algorithm used in nvn_mtl.m / main.m (physicalcpu) and hle_nvn.c (logicalcpu).
static int topo_sum_perf_cpus(const fake_sysctl_table *tbl, const char *metric, int fallback_logical) {
    int levels = 0, sum = 0;
    size_t lsz = sizeof levels;
    if (fake_sysctlbyname(tbl, "hw.nperflevels", &levels, &lsz) == 0 && levels > 0) {
        if (levels > 8) levels = 8;
        for (int i = 0; i < levels; i++) {
            if (i > 0) {
                char key[48], name[64];
                snprintf(key, sizeof key, "hw.perflevel%d.name", i);
                size_t nsz = sizeof name;
                if (fake_sysctlbyname(tbl, key, name, &nsz) != 0 || nsz == 0) continue;
                name[nsz < sizeof name ? nsz : sizeof name - 1] = '\0';
                if (ascii_strcasecmp(name, "Efficiency") == 0) continue;
            }
            char key[48];
            snprintf(key, sizeof key, "hw.perflevel%d.%s", i, metric);
            int n = 0;
            size_t csz = sizeof n;
            if (fake_sysctlbyname(tbl, key, &n, &csz) == 0 && n > 0) sum += n;
        }
    }
    if (sum <= 0) {
        char key[48];
        snprintf(key, sizeof key, "hw.perflevel0.%s", metric);
        int n = 0;
        size_t csz = sizeof n;
        if (fake_sysctlbyname(tbl, key, &n, &csz) == 0 && n > 0) sum = n;
        else if (fallback_logical) {
            csz = sizeof n;
            if (fake_sysctlbyname(tbl, "hw.logicalcpu", &n, &csz) == 0 && n > 0) sum = n;
        }
    }
    return sum;
}

#define KV_I(k, v) { (k), 0, NULL, (v) }
#define KV_S(k, s) { (k), 1, (s), 0 }
#define ARR_LEN(a) (sizeof(a) / sizeof((a)[0]))

static void test_topology_summation(void) {
    // M4 Max: 12P + 4E -> 12
    static const fake_sysctl_kv m4_max[] = {
        KV_I("hw.nperflevels", 2),
        KV_S("hw.perflevel0.name", "Performance"), KV_I("hw.perflevel0.physicalcpu", 12), KV_I("hw.perflevel0.logicalcpu", 12),
        KV_S("hw.perflevel1.name", "Efficiency"),  KV_I("hw.perflevel1.physicalcpu", 4),  KV_I("hw.perflevel1.logicalcpu", 4),
    };
    const fake_sysctl_table t_m4 = { m4_max, ARR_LEN(m4_max) };
    CHECK(topo_sum_perf_cpus(&t_m4, "physicalcpu", 0) == 12, "M4 Max 12P+4E physicalcpu == 12");
    CHECK(topo_sum_perf_cpus(&t_m4, "logicalcpu", 1) == 12, "M4 Max 12P+4E logicalcpu == 12");

    // Base M5: 4S + 6E -> 4
    static const fake_sysctl_kv base_m5[] = {
        KV_I("hw.nperflevels", 2),
        KV_S("hw.perflevel0.name", "Super"),      KV_I("hw.perflevel0.physicalcpu", 4), KV_I("hw.perflevel0.logicalcpu", 4),
        KV_S("hw.perflevel1.name", "Efficiency"), KV_I("hw.perflevel1.physicalcpu", 6), KV_I("hw.perflevel1.logicalcpu", 6),
    };
    const fake_sysctl_table t_m5 = { base_m5, ARR_LEN(base_m5) };
    CHECK(topo_sum_perf_cpus(&t_m5, "physicalcpu", 0) == 4, "Base M5 4S+6E physicalcpu == 4");
    CHECK(topo_sum_perf_cpus(&t_m5, "logicalcpu", 1) == 4, "Base M5 4S+6E logicalcpu == 4");

    // M5 Pro: 5S + 10P (NO E-cores!) -> 15
    static const fake_sysctl_kv m5_pro[] = {
        KV_I("hw.nperflevels", 2),
        KV_S("hw.perflevel0.name", "Super"),       KV_I("hw.perflevel0.physicalcpu", 5),  KV_I("hw.perflevel0.logicalcpu", 5),
        KV_S("hw.perflevel1.name", "Performance"), KV_I("hw.perflevel1.physicalcpu", 10), KV_I("hw.perflevel1.logicalcpu", 10),
    };
    const fake_sysctl_table t_m5p = { m5_pro, ARR_LEN(m5_pro) };
    CHECK(topo_sum_perf_cpus(&t_m5p, "physicalcpu", 0) == 15, "M5 Pro 5S+10P physicalcpu == 15");
    CHECK(topo_sum_perf_cpus(&t_m5p, "logicalcpu", 1) == 15, "M5 Pro 5S+10P logicalcpu == 15");

    // M5 Max: 6S + 12P (NO E-cores!) -> 18
    static const fake_sysctl_kv m5_max[] = {
        KV_I("hw.nperflevels", 2),
        KV_S("hw.perflevel0.name", "Super"),       KV_I("hw.perflevel0.physicalcpu", 6),  KV_I("hw.perflevel0.logicalcpu", 6),
        KV_S("hw.perflevel1.name", "Performance"), KV_I("hw.perflevel1.physicalcpu", 12), KV_I("hw.perflevel1.logicalcpu", 12),
    };
    const fake_sysctl_table t_m5x = { m5_max, ARR_LEN(m5_max) };
    CHECK(topo_sum_perf_cpus(&t_m5x, "physicalcpu", 0) == 18, "M5 Max 6S+12P physicalcpu == 18");
    CHECK(topo_sum_perf_cpus(&t_m5x, "logicalcpu", 1) == 18, "M5 Max 6S+12P logicalcpu == 18");

    // M6: 2S + 6P + 4E -> 8
    static const fake_sysctl_kv m6_3tier[] = {
        KV_I("hw.nperflevels", 3),
        KV_S("hw.perflevel0.name", "Super"),       KV_I("hw.perflevel0.physicalcpu", 2), KV_I("hw.perflevel0.logicalcpu", 2),
        KV_S("hw.perflevel1.name", "Performance"), KV_I("hw.perflevel1.physicalcpu", 6), KV_I("hw.perflevel1.logicalcpu", 6),
        KV_S("hw.perflevel2.name", "Efficiency"),  KV_I("hw.perflevel2.physicalcpu", 4), KV_I("hw.perflevel2.logicalcpu", 4),
    };
    const fake_sysctl_table t_m6 = { m6_3tier, ARR_LEN(m6_3tier) };
    CHECK(topo_sum_perf_cpus(&t_m6, "physicalcpu", 0) == 8, "M6 2S+6P+4E physicalcpu == 8");
    CHECK(topo_sum_perf_cpus(&t_m6, "logicalcpu", 1) == 8, "M6 2S+6P+4E logicalcpu == 8");

    // A17 Pro: 2P + 4E -> 2 (< 3 for iPad gate)
    static const fake_sysctl_kv a17_pro[] = {
        KV_I("hw.nperflevels", 2),
        KV_S("hw.perflevel0.name", "Performance"), KV_I("hw.perflevel0.physicalcpu", 2), KV_I("hw.perflevel0.logicalcpu", 2),
        KV_S("hw.perflevel1.name", "Efficiency"),  KV_I("hw.perflevel1.physicalcpu", 4), KV_I("hw.perflevel1.logicalcpu", 4),
    };
    const fake_sysctl_table t_a17 = { a17_pro, ARR_LEN(a17_pro) };
    int a17_pc = topo_sum_perf_cpus(&t_a17, "physicalcpu", 0);
    CHECK(a17_pc == 2 && a17_pc < 3, "A17 Pro 2P+4E physicalcpu == 2 (< 3 iPad check)");

    // A20 Pro: 2S + 4P -> 6 (>= 3) and 3-tier iPad 2S + 4P + 4E -> 6 (>= 3)
    static const fake_sysctl_kv a20_pro[] = {
        KV_I("hw.nperflevels", 2),
        KV_S("hw.perflevel0.name", "Super"),       KV_I("hw.perflevel0.physicalcpu", 2), KV_I("hw.perflevel0.logicalcpu", 2),
        KV_S("hw.perflevel1.name", "Performance"), KV_I("hw.perflevel1.physicalcpu", 4), KV_I("hw.perflevel1.logicalcpu", 4),
    };
    const fake_sysctl_table t_a20 = { a20_pro, ARR_LEN(a20_pro) };
    int a20_pc = topo_sum_perf_cpus(&t_a20, "physicalcpu", 0);
    CHECK(a20_pc == 6 && a20_pc >= 3, "A20 Pro 2S+4P physicalcpu == 6 (>= 3)");

    static const fake_sysctl_kv ipad_3tier[] = {
        KV_I("hw.nperflevels", 3),
        KV_S("hw.perflevel0.name", "Super"),       KV_I("hw.perflevel0.physicalcpu", 2),
        KV_S("hw.perflevel1.name", "Performance"), KV_I("hw.perflevel1.physicalcpu", 4),
        KV_S("hw.perflevel2.name", "efficiency"),  KV_I("hw.perflevel2.physicalcpu", 4),
    };
    const fake_sysctl_table t_ipad3 = { ipad_3tier, ARR_LEN(ipad_3tier) };
    CHECK(topo_sum_perf_cpus(&t_ipad3, "physicalcpu", 0) == 6, "3-tier iPad 2S+4P+4E (lowercase efficiency) == 6");

    // Unknown tier (hw.perflevel1.name missing) must NOT be counted
    static const fake_sysctl_kv missing_name[] = {
        KV_I("hw.nperflevels", 2),
        KV_S("hw.perflevel0.name", "Super"), KV_I("hw.perflevel0.physicalcpu", 4),
        KV_I("hw.perflevel1.physicalcpu", 8),
    };
    const fake_sysctl_table t_miss = { missing_name, ARR_LEN(missing_name) };
    CHECK(topo_sum_perf_cpus(&t_miss, "physicalcpu", 0) == 4, "unknown tier (missing perflevel1.name) ignored");

    // hw.nperflevels missing -> fallback to hw.perflevel0.{physicalcpu,logicalcpu}
    static const fake_sysctl_kv no_nlevels[] = {
        KV_I("hw.perflevel0.physicalcpu", 8),
        KV_I("hw.perflevel0.logicalcpu", 8),
    };
    const fake_sysctl_table t_fb0 = { no_nlevels, ARR_LEN(no_nlevels) };
    CHECK(topo_sum_perf_cpus(&t_fb0, "physicalcpu", 0) == 8, "nperflevels failure falls back to perflevel0.physicalcpu");
    CHECK(topo_sum_perf_cpus(&t_fb0, "logicalcpu", 1) == 8, "nperflevels failure falls back to perflevel0.logicalcpu");

    // Both nperflevels and perflevel0 missing -> nvn_host_pcores falls back to hw.logicalcpu
    static const fake_sysctl_kv only_logical[] = {
        KV_I("hw.logicalcpu", 10),
    };
    const fake_sysctl_table t_fbl = { only_logical, ARR_LEN(only_logical) };
    CHECK(topo_sum_perf_cpus(&t_fbl, "logicalcpu", 1) == 10, "perflevel0 failure falls back to hw.logicalcpu");
    CHECK(topo_sum_perf_cpus(&t_fbl, "physicalcpu", 0) == 0, "physicalcpu returns 0 when all sysctls fail");

#ifdef __APPLE__
    // Live Apple Silicon sysctlbyname verification
    {
        int levels = 0, sum_phys = 0, sum_log = 0;
        size_t lsz = sizeof levels;
        if (sysctlbyname("hw.nperflevels", &levels, &lsz, NULL, 0) == 0 && levels > 0) {
            if (levels > 8) levels = 8;
            for (int i = 0; i < levels; i++) {
                if (i > 0) {
                    char key[48], name[64];
                    snprintf(key, sizeof key, "hw.perflevel%d.name", i);
                    size_t nsz = sizeof name;
                    if (sysctlbyname(key, name, &nsz, NULL, 0) != 0 || nsz == 0) continue;
                    name[nsz < sizeof name ? nsz : sizeof name - 1] = '\0';
                    if (strcasecmp(name, "Efficiency") == 0) continue;
                }
                char k1[48], k2[48];
                snprintf(k1, sizeof k1, "hw.perflevel%d.physicalcpu", i);
                snprintf(k2, sizeof k2, "hw.perflevel%d.logicalcpu", i);
                int n1 = 0, n2 = 0;
                size_t s1 = sizeof n1, s2 = sizeof n2;
                if (sysctlbyname(k1, &n1, &s1, NULL, 0) == 0 && n1 > 0) sum_phys += n1;
                if (sysctlbyname(k2, &n2, &s2, NULL, 0) == 0 && n2 > 0) sum_log += n2;
            }
        }
        int p0 = 0, ptotal = 0;
        size_t s0 = sizeof p0, st = sizeof ptotal;
        if (sysctlbyname("hw.perflevel0.physicalcpu", &p0, &s0, NULL, 0) == 0 &&
            sysctlbyname("hw.physicalcpu", &ptotal, &st, NULL, 0) == 0) {
            CHECK(sum_phys >= p0 && sum_phys <= ptotal, "live Apple Silicon non-E physicalcpu in [perflevel0, total]");
            CHECK(sum_log >= p0 && sum_log <= ptotal, "live Apple Silicon non-E logicalcpu in [perflevel0, total]");
        }
    }
#endif
}

// ---------------------------------------------------------------------------
// 2. Guest Clock Acquire/Release + Relaxed Atomics & Direct GetSystemTick HLE
//    Mirrors dm/host/hle_os.c.
// ---------------------------------------------------------------------------
static _Atomic uint64_t g_fake_now_ns = 0;   // 0 => use real host_mono_ns()
static _Atomic int g_fake_ounce = 0;

static uint64_t clk_now_ns(void) {
    uint64_t f = atomic_load_explicit(&g_fake_now_ns, memory_order_relaxed);
    return f ? f : host_mono_ns();
}
static int clk_sdk_ounce(void) {
    return atomic_load_explicit(&g_fake_ounce, memory_order_relaxed);
}

static _Atomic uint64_t g_gfrozen, g_glag, g_gdet, g_guest_frame, g_gfz_thawed;
static _Atomic int g_gfz, g_gdet_on, g_gfz_wait;
static uint64_t g_gdet_step = 16666667ull;
static int g_detclock_on_cfg = 0;

static t_mutex_t g_gfz_mu;
static t_cond_t g_gfz_cv;
static unsigned g_gfz_reasons;
enum { GFZ_WAIT_MASK = (1u << 1) | (1u << 3) | (1u << 4) };

static _Thread_local uint64_t t_clock_reads;
static _Thread_local _Atomic int t_host_work;

static uint64_t clk_dm_guest_frame(void) {
    return atomic_load_explicit(&g_guest_frame, memory_order_relaxed);
}
static uint64_t clk_wall_guest_ns(void) {
    return atomic_load_explicit(&g_gfz, memory_order_acquire)
               ? atomic_load_explicit(&g_gfrozen, memory_order_relaxed)
               : clk_now_ns() - atomic_load_explicit(&g_glag, memory_order_relaxed);
}
static uint64_t clk_guest_ns(void) {
    return atomic_load_explicit(&g_gdet_on, memory_order_acquire)
               ? atomic_load_explicit(&g_gdet, memory_order_relaxed)
               : clk_wall_guest_ns();
}
static int clk_guest_clock_pinned(void) {
    return atomic_load_explicit(&g_gdet_on, memory_order_acquire) ||
           atomic_load_explicit(&g_gfz, memory_order_acquire);
}
static uint64_t clk_guest_ns_at_host_time(uint64_t host_ns) {
    if (atomic_load_explicit(&g_gdet_on, memory_order_acquire))
        return atomic_load_explicit(&g_gdet, memory_order_relaxed);
    if (atomic_load_explicit(&g_gfz, memory_order_acquire))
        return atomic_load_explicit(&g_gfrozen, memory_order_relaxed);
    uint64_t lag = atomic_load_explicit(&g_glag, memory_order_relaxed);
    return host_ns >= lag ? host_ns - lag : 0;
}
static uint64_t clk_guest_ticks(void) {
    return clk_sdk_ounce() ? clk_guest_ns() / 32 : clk_guest_ns() * 12 / 625;
}
static uint64_t clk_guest_tick_hz(void) {
    return clk_sdk_ounce() ? UINT64_C(31250000) : UINT64_C(19200000);
}
static void clk_guest_frame_tick(void) {
    atomic_fetch_add_explicit(&g_guest_frame, 1, memory_order_relaxed);
    if (!g_detclock_on_cfg) return;
    if (!atomic_load_explicit(&g_gdet_on, memory_order_relaxed)) {
        atomic_store_explicit(&g_gdet, clk_wall_guest_ns(), memory_order_relaxed);
        atomic_store_explicit(&g_gdet_on, 1, memory_order_release);
        return;
    }
    if (!atomic_load_explicit(&g_gfz, memory_order_acquire))
        atomic_fetch_add_explicit(&g_gdet, g_gdet_step, memory_order_relaxed);
}
static void clk_freeze_apply(int on) {
    if (on && !atomic_load_explicit(&g_gfz, memory_order_relaxed)) {
        atomic_store_explicit(&g_gfrozen, clk_now_ns() - atomic_load_explicit(&g_glag, memory_order_relaxed), memory_order_relaxed);
        atomic_store_explicit(&g_gfz, 1, memory_order_release);
    } else if (!on && atomic_load_explicit(&g_gfz, memory_order_relaxed)) {
        uint64_t now = clk_now_ns();
        atomic_store_explicit(&g_gfz_thawed, now, memory_order_relaxed);
        atomic_store_explicit(&g_glag, now - atomic_load_explicit(&g_gfrozen, memory_order_relaxed), memory_order_relaxed);
        atomic_store_explicit(&g_gfz, 0, memory_order_release);
    }
}
static int clk_guest_clock_frozen(uint64_t *thawed) {
    int fz = atomic_load_explicit(&g_gfz, memory_order_acquire);
    *thawed = atomic_load_explicit(&g_gfz_thawed, memory_order_relaxed);
    return fz;
}
static void clk_read_wait(void) {
    t_clock_reads++;
    if (__builtin_expect(!atomic_load_explicit(&g_gfz_wait, memory_order_acquire), 1) ||
        atomic_load_explicit(&t_host_work, memory_order_relaxed)) return;
    t_mutex_lock(&g_gfz_mu);
    while (g_gfz_reasons & GFZ_WAIT_MASK) t_cond_wait(&g_gfz_cv, &g_gfz_mu);
    t_mutex_unlock(&g_gfz_mu);
}
static uint64_t clk_h_os_GetSystemTick(void) {
    clk_read_wait();
    return clk_guest_ticks();
}
static uint64_t clk_h_os_GetSystemTickFrequency(void) {
    return clk_guest_tick_hz();
}
static void clk_freeze_for(int reason, int on) {
    t_mutex_lock(&g_gfz_mu);
    if (on) g_gfz_reasons |= 1u << reason;
    else g_gfz_reasons &= ~(1u << reason);
    clk_freeze_apply(g_gfz_reasons != 0);
    int wait = (g_gfz_reasons & GFZ_WAIT_MASK) != 0;
    atomic_store_explicit(&g_gfz_wait, wait, memory_order_release);
    if (!wait) t_cond_broadcast(&g_gfz_cv);
    t_mutex_unlock(&g_gfz_mu);
}

static void clk_reset(void) {
    atomic_store(&g_fake_now_ns, UINT64_C(1000000000));
    atomic_store(&g_fake_ounce, 0);
    atomic_store(&g_gfrozen, 0);
    atomic_store(&g_glag, 0);
    atomic_store(&g_gdet, 0);
    atomic_store(&g_guest_frame, 0);
    atomic_store(&g_gfz_thawed, 0);
    atomic_store(&g_gfz, 0);
    atomic_store(&g_gdet_on, 0);
    atomic_store(&g_gfz_wait, 0);
    g_detclock_on_cfg = 0;
    g_gfz_reasons = 0;
    t_clock_reads = 0;
    atomic_store(&t_host_work, 0);
}

typedef struct {
    _Atomic int entered;
    _Atomic int done;
    _Atomic uint64_t tick_out;
    _Atomic uint64_t reads_out;
} gfz_waiter_ctx;

static void *gfz_waiter_thread(void *arg) {
    gfz_waiter_ctx *c = (gfz_waiter_ctx *)arg;
    t_clock_reads = 0;
    atomic_store(&t_host_work, 0);
    atomic_store_explicit(&c->entered, 1, memory_order_release);
    uint64_t tk = clk_h_os_GetSystemTick();
    atomic_store_explicit(&c->tick_out, tk, memory_order_relaxed);
    atomic_store_explicit(&c->reads_out, t_clock_reads, memory_order_relaxed);
    atomic_store_explicit(&c->done, 1, memory_order_release);
    return NULL;
}

static void test_clock_fast_path(void) {
    clk_reset();

    // Switch 1 (19.2 MHz) vs Switch 2 Ounce (31.25 MHz) dynamic flip
    atomic_store(&g_fake_now_ns, UINT64_C(1000000000)); // 1.0 s
    atomic_store(&g_fake_ounce, 0);
    CHECK(clk_h_os_GetSystemTickFrequency() == UINT64_C(19200000), "Switch 1 GetSystemTickFrequency == 19.2 MHz");
    CHECK(t_clock_reads == 0, "GetSystemTickFrequency does not increment dm_clock_reads");
    CHECK(clk_h_os_GetSystemTick() == UINT64_C(19200000), "Switch 1 GetSystemTick at 1.0s == 19,200,000");
    CHECK(t_clock_reads == 1, "GetSystemTick increments dm_clock_reads");

    atomic_store(&g_fake_ounce, 1);
    CHECK(clk_h_os_GetSystemTickFrequency() == UINT64_C(31250000), "Switch 2 Ounce GetSystemTickFrequency == 31.25 MHz");
    CHECK(clk_h_os_GetSystemTick() == UINT64_C(31250000), "Switch 2 Ounce GetSystemTick at 1.0s == 31,250,000");
    CHECK(t_clock_reads == 2, "second GetSystemTick increments dm_clock_reads to 2");

    // Non-blocking freeze (reason 0 + reason 2) & continuity across thaw
    clk_freeze_for(0, 1);
    CHECK(clk_guest_clock_pinned() == 1, "clock pinned while frozen");
    uint64_t thawed = 999;
    CHECK(clk_guest_clock_frozen(&thawed) == 1 && thawed == 0, "guest_clock_frozen reports frozen, thawed==0");
    atomic_store(&g_fake_now_ns, UINT64_C(3500000000)); // +2.5 s wall time passes while frozen
    CHECK(clk_h_os_GetSystemTick() == UINT64_C(31250000), "GetSystemTick does not advance while frozen (reason 0)");
    CHECK(clk_guest_ns_at_host_time(UINT64_C(9999000000)) == UINT64_C(1000000000), "guest_ns_at_host_time pinned while frozen");

    // Add reason 2, lift reason 0 -> still frozen until reason 2 lifts
    clk_freeze_for(2, 1);
    clk_freeze_for(0, 0);
    atomic_store(&g_fake_now_ns, UINT64_C(4000000000)); // +3.0 s total frozen
    CHECK(clk_guest_clock_frozen(&thawed) == 1, "remains frozen while second reason (2) still held");
    CHECK(clk_h_os_GetSystemTick() == UINT64_C(31250000), "tick remains frozen with reason 2");

    // Lift reason 2 -> thaws continuously (lag == 3.0 s)
    clk_freeze_for(2, 0);
    CHECK(clk_guest_clock_pinned() == 0, "clock unpinned after all freeze reasons lifted");
    CHECK(clk_guest_clock_frozen(&thawed) == 0 && thawed == UINT64_C(4000000000), "thawed timestamp updated");
    CHECK(clk_h_os_GetSystemTick() == UINT64_C(31250000), "tick continuous immediately after thaw (no jump)");
    atomic_store(&g_fake_now_ns, UINT64_C(5000000000)); // +1.0 s after thaw -> guest = 2.0 s
    CHECK(clk_h_os_GetSystemTick() == UINT64_C(62500000), "tick advances 1.0s after thaw (62.5M)");
    CHECK(clk_guest_ns_at_host_time(UINT64_C(5000000000)) == UINT64_C(2000000000), "guest_ns_at_host_time subtracts lag");

    // GFZ_WAIT_MASK (reason 1 = background): guest thread blocks, dm_host_work bypasses
    clk_freeze_for(1, 1);
    atomic_store(&t_host_work, 1);
    CHECK(clk_h_os_GetSystemTick() == UINT64_C(62500000), "dm_host_work bypasses GFZ_WAIT_MASK block");
    atomic_store(&t_host_work, 0);

    gfz_waiter_ctx wctx = {0};
    t_thread_t wt;
    CHECK(t_thread_create(&wt, gfz_waiter_thread, &wctx) == 0, "spawn GFZ_WAIT_MASK waiter thread");
    while (!atomic_load_explicit(&wctx.entered, memory_order_acquire)) t_sleep_ms(1);
    t_sleep_ms(20);
    CHECK(atomic_load_explicit(&wctx.done, memory_order_acquire) == 0, "guest thread blocks while GFZ_WAIT_MASK held");

    // Advance wall clock by 5s during background freeze, then resume -> guest time stays continuous at 2s (62.5M ticks)
    atomic_store(&g_fake_now_ns, UINT64_C(10000000000));
    clk_freeze_for(1, 0);
    t_thread_join(wt);
    CHECK(atomic_load_explicit(&wctx.done, memory_order_acquire) == 1, "guest thread wakes on GFZ_WAIT_MASK release");
    CHECK(atomic_load_explicit(&wctx.reads_out, memory_order_relaxed) == 1, "waiter incremented its own dm_clock_reads");
    CHECK(atomic_load_explicit(&wctx.tick_out, memory_order_relaxed) == UINT64_C(62500000), "waiter sees continuous guest time on wake");

    // Deterministic clock (DM_DETCLOCK) acquire/release transition
    g_detclock_on_cfg = 1;
    g_gdet_step = UINT64_C(32000000); // 1,000,000 Ounce ticks per frame
    clk_guest_frame_tick();
    CHECK(clk_dm_guest_frame() == 1, "dm_guest_frame incremented to 1");
    CHECK(clk_guest_clock_pinned() == 1, "clock pinned when detclock active");
    CHECK(clk_h_os_GetSystemTick() == UINT64_C(62500000), "detclock starts from current guest_ns without jump");
    clk_guest_frame_tick();
    CHECK(clk_dm_guest_frame() == 2, "dm_guest_frame incremented to 2");
    CHECK(clk_h_os_GetSystemTick() == UINT64_C(63500000), "detclock advances exactly 1M Ounce ticks on next frame");
}

// ---------------------------------------------------------------------------
// 3. Lock-Free Per-Thread Covered-Span Seqlock Fast-Path (fl_add / fl_drop / nvn_flushed)
//    + Reference Mutex-Only Implementation + Lock-Free ft_flush Zero Check
//    Mirrors dm/gfx/nvn/hle_nvn.c.
// ---------------------------------------------------------------------------
typedef struct { const uint8_t *lo, *hi; } fl_span;

static fl_span *g_fl;
static size_t g_nfl, g_cfl;
static t_mutex_t g_fl_mu;
static _Atomic uint64_t g_fl_drop_gen;
static _Thread_local const uint8_t *t_fl_lo, *t_fl_hi;
static _Thread_local uint64_t t_fl_gen;
static _Atomic uint64_t g_fl_slow_locks;

static size_t fl_find(const uint8_t *a, int touch) {
    size_t l = 0, h = g_nfl;
    while (l < h) {
        size_t m = (l + h) / 2;
        if (g_fl[m].hi < a || (!touch && g_fl[m].hi == a)) l = m + 1;
        else h = m;
    }
    return l;
}

static void fl_add(const uint8_t *a, uint64_t n) {
    if (!a || !n || n > UINTPTR_MAX - (uintptr_t)a) return;
    const uint8_t *b = a + n;
    uint64_t gen = atomic_load_explicit(&g_fl_drop_gen, memory_order_acquire);
    if (__builtin_expect(!(gen & 1) && t_fl_lo && gen == t_fl_gen && t_fl_lo <= a && b <= t_fl_hi, 1)) return;
    atomic_fetch_add_explicit(&g_fl_slow_locks, 1, memory_order_relaxed);
    t_mutex_lock(&g_fl_mu);
    size_t i = fl_find(a, 1), j = i;
    if (i < g_nfl && g_fl[i].lo <= a && b <= g_fl[i].hi) {
        t_fl_lo = g_fl[i].lo;
        t_fl_hi = g_fl[i].hi;
        t_fl_gen = atomic_load_explicit(&g_fl_drop_gen, memory_order_relaxed);
        t_mutex_unlock(&g_fl_mu);
        return;
    }
    while (j < g_nfl && g_fl[j].lo <= b) {
        if (g_fl[j].lo < a) a = g_fl[j].lo;
        if (g_fl[j].hi > b) b = g_fl[j].hi;
        j++;
    }
    if (i == j) {
        if (g_nfl == g_cfl) {
            size_t nc = g_cfl ? 2 * g_cfl : 256;
            fl_span *p = (fl_span *)realloc(g_fl, nc * sizeof *g_fl);
            if (!p) abort();
            g_fl = p;
            g_cfl = nc;
        }
        memmove(g_fl + i + 1, g_fl + i, (g_nfl - i) * sizeof *g_fl);
        g_nfl++;
    } else if (j > i + 1) {
        memmove(g_fl + i + 1, g_fl + j, (g_nfl - j) * sizeof *g_fl);
        g_nfl -= j - i - 1;
    }
    g_fl[i] = (fl_span){ a, b };
    t_fl_lo = g_fl[i].lo;
    t_fl_hi = g_fl[i].hi;
    t_fl_gen = atomic_load_explicit(&g_fl_drop_gen, memory_order_relaxed);
    t_mutex_unlock(&g_fl_mu);
}

static void fl_drop(const uint8_t *a, uint64_t n) {
    if (!a || !n || n > UINTPTR_MAX - (uintptr_t)a) return;
    const uint8_t *b = a + n;
    t_mutex_lock(&g_fl_mu);
    atomic_fetch_add_explicit(&g_fl_drop_gen, 1, memory_order_release);
    for (size_t i = fl_find(a, 0); i < g_nfl && g_fl[i].lo < b;) {
        fl_span s = g_fl[i];
        if (s.lo < a && s.hi > b) {
            if (g_nfl == g_cfl) {
                size_t nc = g_cfl ? 2 * g_cfl : 256;
                fl_span *p = (fl_span *)realloc(g_fl, nc * sizeof *g_fl);
                if (!p) abort();
                g_fl = p;
                g_cfl = nc;
            }
            memmove(g_fl + i + 2, g_fl + i + 1, (g_nfl - i - 1) * sizeof *g_fl);
            g_nfl++;
            g_fl[i].hi = a;
            g_fl[i + 1] = (fl_span){ b, s.hi };
            break;
        }
        if (s.lo < a) { g_fl[i].hi = a; i++; }
        else if (s.hi > b) { g_fl[i].lo = b; break; }
        else { memmove(g_fl + i, g_fl + i + 1, (g_nfl - i - 1) * sizeof *g_fl); g_nfl--; }
    }
    atomic_fetch_add_explicit(&g_fl_drop_gen, 1, memory_order_release);
    t_fl_lo = t_fl_hi = NULL;
    t_mutex_unlock(&g_fl_mu);
}

static int fl_is_flushed(const void *p, uint64_t n) {
    if (!p || !n || n > UINTPTR_MAX - (uintptr_t)p) return 0;
    const uint8_t *a = (const uint8_t *)p;
    t_mutex_lock(&g_fl_mu);
    size_t i = fl_find(a, 0);
    int r = i < g_nfl && g_fl[i].lo < a + n;
    t_mutex_unlock(&g_fl_mu);
    return r;
}

// Reference mutex-only baseline for bit-for-bit parity & microbenchmark comparison
static fl_span *g_ref_fl;
static size_t g_ref_nfl, g_ref_cfl;
static t_mutex_t g_ref_mu;

static size_t ref_find(const uint8_t *a, int touch) {
    size_t l = 0, h = g_ref_nfl;
    while (l < h) {
        size_t m = (l + h) / 2;
        if (g_ref_fl[m].hi < a || (!touch && g_ref_fl[m].hi == a)) l = m + 1;
        else h = m;
    }
    return l;
}

static void ref_fl_add(const uint8_t *a, uint64_t n) {
    if (!a || !n || n > UINTPTR_MAX - (uintptr_t)a) return;
    const uint8_t *b = a + n;
    t_mutex_lock(&g_ref_mu);
    size_t i = ref_find(a, 1), j = i;
    if (i < g_ref_nfl && g_ref_fl[i].lo <= a && b <= g_ref_fl[i].hi) { t_mutex_unlock(&g_ref_mu); return; }
    while (j < g_ref_nfl && g_ref_fl[j].lo <= b) {
        if (g_ref_fl[j].lo < a) a = g_ref_fl[j].lo;
        if (g_ref_fl[j].hi > b) b = g_ref_fl[j].hi;
        j++;
    }
    if (i == j) {
        if (g_ref_nfl == g_ref_cfl) {
            size_t nc = g_ref_cfl ? 2 * g_ref_cfl : 256;
            fl_span *p = (fl_span *)realloc(g_ref_fl, nc * sizeof *g_ref_fl);
            if (!p) abort();
            g_ref_fl = p;
            g_ref_cfl = nc;
        }
        memmove(g_ref_fl + i + 1, g_ref_fl + i, (g_ref_nfl - i) * sizeof *g_ref_fl);
        g_ref_nfl++;
    } else if (j > i + 1) {
        memmove(g_ref_fl + i + 1, g_ref_fl + j, (g_ref_nfl - j) * sizeof *g_ref_fl);
        g_ref_nfl -= j - i - 1;
    }
    g_ref_fl[i] = (fl_span){ a, b };
    t_mutex_unlock(&g_ref_mu);
}

static void ref_fl_drop(const uint8_t *a, uint64_t n) {
    if (!a || !n || n > UINTPTR_MAX - (uintptr_t)a) return;
    const uint8_t *b = a + n;
    t_mutex_lock(&g_ref_mu);
    for (size_t i = ref_find(a, 0); i < g_ref_nfl && g_ref_fl[i].lo < b;) {
        fl_span s = g_ref_fl[i];
        if (s.lo < a && s.hi > b) {
            if (g_ref_nfl == g_ref_cfl) {
                size_t nc = g_ref_cfl ? 2 * g_ref_cfl : 256;
                fl_span *p = (fl_span *)realloc(g_ref_fl, nc * sizeof *g_ref_fl);
                if (!p) abort();
                g_ref_fl = p;
                g_ref_cfl = nc;
            }
            memmove(g_ref_fl + i + 2, g_ref_fl + i + 1, (g_ref_nfl - i - 1) * sizeof *g_ref_fl);
            g_ref_nfl++;
            g_ref_fl[i].hi = a;
            g_ref_fl[i + 1] = (fl_span){ b, s.hi };
            break;
        }
        if (s.lo < a) { g_ref_fl[i].hi = a; i++; }
        else if (s.hi > b) { g_ref_fl[i].lo = b; break; }
        else { memmove(g_ref_fl + i, g_ref_fl + i + 1, (g_ref_nfl - i - 1) * sizeof *g_ref_fl); g_ref_nfl--; }
    }
    t_mutex_unlock(&g_ref_mu);
}

static int fl_tables_equal(void) {
    if (g_nfl != g_ref_nfl) return 0;
    for (size_t i = 0; i < g_nfl; i++) {
        if (g_fl[i].lo != g_ref_fl[i].lo || g_fl[i].hi != g_ref_fl[i].hi) return 0;
    }
    return 1;
}

static int fl_table_invariant_ok(void) {
    t_mutex_lock(&g_fl_mu);
    int ok = 1;
    for (size_t i = 0; i < g_nfl; i++) {
        if (g_fl[i].lo >= g_fl[i].hi) { ok = 0; break; }
        if (i > 0 && g_fl[i - 1].hi >= g_fl[i].lo) { ok = 0; break; }
    }
    t_mutex_unlock(&g_fl_mu);
    return ok;
}

static void fl_reset_all(void) {
    free(g_fl); g_fl = NULL; g_nfl = g_cfl = 0;
    free(g_ref_fl); g_ref_fl = NULL; g_ref_nfl = g_ref_cfl = 0;
    atomic_store(&g_fl_drop_gen, 0);
    atomic_store(&g_fl_slow_locks, 0);
    t_fl_lo = t_fl_hi = NULL;
    t_fl_gen = 0;
}

// Peer-thread invalidation test context
typedef struct {
    const uint8_t *pool;
    size_t pool_sz;
    _Atomic int phase; // 0: start, 1: peer warmed TLS, 2: main dropped pool, 3: peer re-flushed
} peer_drop_ctx;

static void *peer_drop_worker(void *arg) {
    peer_drop_ctx *c = (peer_drop_ctx *)arg;
    // 1. Warm TLS cache on [pool, pool + pool_sz)
    fl_add(c->pool, c->pool_sz);
    // Repeated sub-range flush hits TLS fast-path (0 mutex locks)
    uint64_t before = atomic_load_explicit(&g_fl_slow_locks, memory_order_relaxed);
    for (size_t off = 0; off < c->pool_sz; off += 256) fl_add(c->pool + off, 256);
    CHECK(atomic_load_explicit(&g_fl_slow_locks, memory_order_relaxed) == before,
          "peer thread sub-range ring flushes take 0 mutex locks");
    atomic_store_explicit(&c->phase, 1, memory_order_release);

    // 2. Wait for main thread to call fl_drop(pool, pool_sz) (pool finalize + address reuse)
    while (atomic_load_explicit(&c->phase, memory_order_acquire) < 2) t_sleep_ms(1);

    // 3. Re-flush reused address: MUST miss stale TLS cache due to g_fl_drop_gen increment
    uint64_t before2 = atomic_load_explicit(&g_fl_slow_locks, memory_order_relaxed);
    fl_add(c->pool + 512, 512);
    CHECK(atomic_load_explicit(&g_fl_slow_locks, memory_order_relaxed) == before2 + 1,
          "peer thread misses stale TLS cache after peer fl_drop");
    atomic_store_explicit(&c->phase, 3, memory_order_release);
    return NULL;
}

typedef struct {
    const uint8_t *arena;
    size_t arena_sz;
    int tid;
    _Atomic int *stop;
} stress_ctx;

static uint64_t rng64(uint64_t *s) {
    uint64_t x = *s;
    x ^= x >> 12; x ^= x << 25; x ^= x >> 27;
    *s = x;
    return x * UINT64_C(0x2545F4914F6CDD1D);
}

static void *stress_flusher_thread(void *arg) {
    stress_ctx *c = (stress_ctx *)arg;
    uint64_t seed = UINT64_C(0x9E3779B97F4A7C15) ^ (uint64_t)(c->tid + 1) * UINT64_C(0xBF58476D1CE4E5B9);
    for (int iter = 0; iter < 5000; iter++) {
        size_t off = (size_t)(rng64(&seed) % (c->arena_sz - 256));
        size_t len = 64 + (size_t)(rng64(&seed) % 192);
        fl_add(c->arena + off, len);
        if ((iter & 63) == 0) (void)fl_is_flushed(c->arena + off, len);
    }
    return NULL;
}

static void *stress_dropper_thread(void *arg) {
    stress_ctx *c = (stress_ctx *)arg;
    uint64_t seed = UINT64_C(0xD1B54A32D192ED03);
    while (!atomic_load_explicit(c->stop, memory_order_acquire)) {
        size_t off = (size_t)(rng64(&seed) % (c->arena_sz - 4096));
        size_t len = 512 + (size_t)(rng64(&seed) % 3584);
        fl_drop(c->arena + off, len);
        t_sleep_ms(0);
    }
    return NULL;
}

// Lock-free ft_flush zero-check parity (mirrors hle_nvn.c ft_add / ft_erase_locked / ft_flush)
typedef struct { const uint8_t *mem; uint64_t size; int hit; } fake_ft;
static fake_ft g_ft[16];
static size_t g_nft;
static t_mutex_t g_ft_mu;
static _Atomic uint64_t g_ft_locks;

static void fake_ft_add(const uint8_t *mem, uint64_t size) {
    t_mutex_lock(&g_ft_mu);
    g_ft[g_nft] = (fake_ft){ mem, size, 0 };
    __atomic_store_n(&g_nft, g_nft + 1, __ATOMIC_RELEASE);
    t_mutex_unlock(&g_ft_mu);
}

static void fake_ft_erase_locked(size_t i) {
    size_t next = g_nft - 1;
    g_ft[i] = g_ft[next];
    __atomic_store_n(&g_nft, next, __ATOMIC_RELEASE);
}

static int fake_ft_flush(const uint8_t *a, uint64_t n) {
    if (!a || !n || n > UINTPTR_MAX - (uintptr_t)a) return 0;
    if (__builtin_expect(__atomic_load_n(&g_nft, __ATOMIC_ACQUIRE) == 0, 1)) return 0;
    atomic_fetch_add_explicit(&g_ft_locks, 1, memory_order_relaxed);
    int hits = 0;
    t_mutex_lock(&g_ft_mu);
    for (size_t i = 0; i < g_nft;) {
        if (g_ft[i].mem < a + n && a < g_ft[i].mem + g_ft[i].size) {
            hits++;
            fake_ft_erase_locked(i);
        } else {
            i++;
        }
    }
    t_mutex_unlock(&g_ft_mu);
    return hits;
}

static void test_fl_seqlock_and_ft_flush(void) {
    fl_reset_all();
    uint8_t *pool = (uint8_t *)calloc(1, 65536);
    CHECK(pool != NULL, "allocate 64 KiB test pool");

    // 1. Merging, overlapping, splitting, trimming parity vs reference
    fl_add(pool + 0x1000, 0x100); ref_fl_add(pool + 0x1000, 0x100);
    CHECK(fl_tables_equal() && g_nfl == 1, "single span matches reference");
    fl_add(pool + 0x1100, 0x100); ref_fl_add(pool + 0x1100, 0x100);
    CHECK(fl_tables_equal() && g_nfl == 1, "touching span merges identically");
    fl_add(pool + 0x3000, 0x200); ref_fl_add(pool + 0x3000, 0x200);
    CHECK(fl_tables_equal() && g_nfl == 2, "disjoint span inserts identically");

    // Repeated sub-range flushes inside [0x3000, 0x3200) must take 0 locks
    uint64_t locks0 = atomic_load(&g_fl_slow_locks);
    for (int i = 0; i < 500; i++) fl_add(pool + 0x3000 + (size_t)(i % 8) * 32, 32);
    CHECK(atomic_load(&g_fl_slow_locks) == locks0, "partial-pool ring buffer repeated flushes take 0 mutex locks");

    // Flushing already-covered earlier span [0x1000, 0x1200) misses once (populates TLS), then hits 0 locks
    locks0 = atomic_load(&g_fl_slow_locks);
    fl_add(pool + 0x1040, 0x40);
    CHECK(atomic_load(&g_fl_slow_locks) == locks0 + 1, "switching to another already-covered span populates TLS once");
    for (int i = 0; i < 200; i++) fl_add(pool + 0x1000 + (size_t)(i % 4) * 64, 64);
    CHECK(atomic_load(&g_fl_slow_locks) == locks0 + 1, "already-covered branch populates TLS for subsequent fast-path hits");

    // Merge across both spans + drop middle (split) + address reuse on same thread
    fl_add(pool, 0x4000); ref_fl_add(pool, 0x4000);
    CHECK(fl_tables_equal() && g_nfl == 1, "bridge flush merges into 1 span");
    fl_drop(pool + 0x1000, 0x1000); ref_fl_drop(pool + 0x1000, 0x1000);
    CHECK(fl_tables_equal() && g_nfl == 2, "fl_drop splits span identically");
    CHECK(!fl_is_flushed(pool + 0x1000, 0x1000), "dropped hole is not flushed");
    CHECK(fl_is_flushed(pool + 0x0fff, 1) && fl_is_flushed(pool + 0x2000, 1), "neighbors survive split");

    // Same-thread address reuse after fl_drop MUST re-insert (TLS invalidated)
    fl_add(pool + 0x1200, 0x100); ref_fl_add(pool + 0x1200, 0x100);
    CHECK(fl_tables_equal() && g_nfl == 3 && fl_is_flushed(pool + 0x1200, 0x100),
          "same-thread address reuse after fl_drop re-inserts cleanly");

    // Full drop + edge guards (NULL, 0, overflow)
    fl_drop(pool, 0x4000); ref_fl_drop(pool, 0x4000);
    CHECK(fl_tables_equal() && g_nfl == 0, "full pool drop clears all spans");
    fl_add(NULL, 64); fl_add(pool, 0); fl_add(pool, UINT64_MAX);
    fl_drop(NULL, 64); fl_drop(pool, 0); fl_drop(pool, UINT64_MAX);
    CHECK(g_nfl == 0 && !fl_is_flushed(NULL, 64) && !fl_is_flushed(pool, 0) && !fl_is_flushed(pool, UINT64_MAX),
          "NULL/zero/overflow guards preserve empty state");

    // 2. Peer-thread TLS invalidation on pool finalize (fl_drop) + address reuse
    fl_reset_all();
    peer_drop_ctx pctx = { pool, 4096, 0 };
    t_thread_t pt;
    CHECK(t_thread_create(&pt, peer_drop_worker, &pctx) == 0, "spawn peer TLS invalidation worker");
    while (atomic_load_explicit(&pctx.phase, memory_order_acquire) < 1) t_sleep_ms(1);
    CHECK(fl_is_flushed(pool, 4096), "main sees peer thread flush");
    fl_drop(pool, 4096);
    CHECK(!fl_is_flushed(pool, 4096), "main fl_drop removes span");
    CHECK((atomic_load(&g_fl_drop_gen) & 1) == 0 && atomic_load(&g_fl_drop_gen) == 2,
          "g_fl_drop_gen advances by 2 (even) after fl_drop");
    atomic_store_explicit(&pctx.phase, 2, memory_order_release);
    t_thread_join(pt);
    CHECK(atomic_load_explicit(&pctx.phase, memory_order_acquire) == 3, "peer finished re-flush");
    CHECK(fl_is_flushed(pool + 512, 512) && !fl_is_flushed(pool, 512) && !fl_is_flushed(pool + 1024, 512),
          "peer re-flush after fl_drop accurately re-inserts only [512, 1024)");

    // 3. Multi-threaded concurrent fl_add + fl_drop stress test
    fl_reset_all();
    _Atomic int stop = 0;
    t_thread_t flushers[4], dropper;
    stress_ctx sctx[4];
    stress_ctx dctx = { pool, 65536, -1, &stop };
    CHECK(t_thread_create(&dropper, stress_dropper_thread, &dctx) == 0, "spawn stress dropper");
    for (int i = 0; i < 4; i++) {
        sctx[i] = (stress_ctx){ pool, 65536, i, &stop };
        CHECK(t_thread_create(&flushers[i], stress_flusher_thread, &sctx[i]) == 0, "spawn stress flusher");
    }
    for (int i = 0; i < 4; i++) t_thread_join(flushers[i]);
    atomic_store_explicit(&stop, 1, memory_order_release);
    t_thread_join(dropper);
    CHECK(fl_table_invariant_ok(), "g_fl remains strictly sorted and disjoint after concurrent stress");
    CHECK((atomic_load(&g_fl_drop_gen) & 1) == 0, "g_fl_drop_gen ends even after concurrent stress");

    // 4. Lock-free ft_flush zero-check parity
    atomic_store(&g_ft_locks, 0);
    __atomic_store_n(&g_nft, 0, __ATOMIC_RELAXED);
    CHECK(fake_ft_flush(pool, 4096) == 0 && atomic_load(&g_ft_locks) == 0,
          "ft_flush with g_nft==0 takes 0 mutex locks");
    fake_ft_add(pool + 1024, 512);
    CHECK(fake_ft_flush(pool, 512) == 0 && atomic_load(&g_ft_locks) == 1,
          "ft_flush with g_nft>0 takes mutex and misses non-overlapping texture");
    CHECK(fake_ft_flush(pool + 1280, 64) == 1 && atomic_load(&g_ft_locks) == 2,
          "ft_flush matches overlapping texture and erases it");
    CHECK(fake_ft_flush(pool + 1280, 64) == 0 && atomic_load(&g_ft_locks) == 2,
          "ft_flush returns to 0 mutex locks once g_nft drops back to 0");

    fl_reset_all();
    free(pool);
}

// ---------------------------------------------------------------------------
// 4. Optional `--bench` Microbenchmark
// ---------------------------------------------------------------------------
static void run_bench(void) {
    const uint64_t N = 5000000ull;
    uint8_t *pool = (uint8_t *)calloc(1, 65536);
    if (!pool) abort();
    fl_reset_all();
    fl_add(pool, 65536);
    ref_fl_add(pool, 65536);

    uint64_t t0 = host_mono_ns();
    for (uint64_t i = 0; i < N; i++) fl_add(pool + (size_t)((i & 255u) * 256u), 256);
    uint64_t t1 = host_mono_ns();

    uint64_t t2 = host_mono_ns();
    for (uint64_t i = 0; i < N; i++) ref_fl_add(pool + (size_t)((i & 255u) * 256u), 256);
    uint64_t t3 = host_mono_ns();

    clk_reset();
    atomic_store(&g_fake_now_ns, 0); // real monotonic clock
    atomic_store(&g_fake_ounce, 1);
    volatile uint64_t sink = 0;
    uint64_t t4 = host_mono_ns();
    for (uint64_t i = 0; i < N; i++) sink += clk_h_os_GetSystemTick();
    uint64_t t5 = host_mono_ns();
    (void)sink;

    double lf_ns = (double)(t1 - t0) / (double)N;
    double mu_ns = (double)(t3 - t2) / (double)N;
    double tk_ns = (double)(t5 - t4) / (double)N;
    printf("[bench] fl_add lock-free: %.2f ns/op | fl_add mutex: %.2f ns/op (%.2fx) | GetSystemTick: %.2f ns/op\n",
           lf_ns, mu_ns, lf_ns > 0.0 ? mu_ns / lf_ns : 0.0, tk_ns);

    fl_reset_all();
    free(pool);
}

int main(int argc, char **argv) {
    t_mutex_init(&g_gfz_mu);
    t_cond_init(&g_gfz_cv);
    t_mutex_init(&g_fl_mu);
    t_mutex_init(&g_ref_mu);
    t_mutex_init(&g_ft_mu);

    test_topology_summation();
    test_clock_fast_path();
    test_fl_seqlock_and_ft_flush();

    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--bench") == 0) run_bench();
    }

    t_mutex_destroy(&g_ft_mu);
    t_mutex_destroy(&g_ref_mu);
    t_mutex_destroy(&g_fl_mu);
    t_cond_destroy(&g_gfz_cv);
    t_mutex_destroy(&g_gfz_mu);

    int checks = atomic_load(&g_checks), failed = atomic_load(&g_failed);
    printf("t_w31_a20_clock_and_topo: %d/%d checks passed\n", checks - failed, checks);
    return failed ? 1 : 0;
}
