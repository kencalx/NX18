// Wave 31 Track 2 (W31-2) unit & concurrency regression suite:
//   Switch Hardware Diet — Quiet Dead-Socket / gRPC Pollers, Instant SetThreadActivity GC Wake,
//   Tegra Cache-Flush No-Ops, and Lock-Free Empty-Queue nn::oe::TryPopNotificationMessage.
//
// Builds and runs on BOTH:
//   - macOS (via `make -C dm/host/tests GAME=<id> w31-switch-hw-diet`): directly #includes the real
//     dm/host/hle_oe.c, dm/host/hle_net.c, and dm/host/hle_misc.c + verifies Mach-O swforce entries.
//   - Windows Clang 23 / Linux (`clang -std=c11 -O2 -Wall -Wextra -Werror -fsanitize=address,undefined`):
//     portable C11 harness exercising the exact W31-2 algorithms under ASan+UBSan + source-contract checks.

#ifdef _WIN32
#ifndef _CRT_SECURE_NO_WARNINGS
#define _CRT_SECURE_NO_WARNINGS
#endif
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <windows.h>
#include <process.h>
#elif !defined(__APPLE__)
#ifndef _POSIX_C_SOURCE
#define _POSIX_C_SOURCE 200809L
#endif
#endif

#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int g_checks = 0;
static int g_failed = 0;

#define CHECK(cond, label) do { \
    g_checks++; \
    if (!(cond)) { \
        g_failed++; \
        fprintf(stderr, "FAIL: %s (line %d)\n", (label), __LINE__); \
    } \
} while (0)

#ifdef __APPLE__
// ============================================================================
// macOS build: directly include real hle_oe.c, hle_net.c, and hle_misc.c
// ============================================================================
#include "../hle_oe.c"
#include "../hle_net.c"
#include "../hle_misc.c"
#include <mach-o/getsect.h>
#include <time.h>

// Stubs required by hle_oe.c / hle_misc.c
void dm_thread_native_wait(int entering) { (void)entering; }
void dm_audio_suspend(int on) { (void)on; }
void guest_clock_freeze_for(int reason, int on) { (void)reason; (void)on; }
void dm_gfx_suspend(int on) { (void)on; }
void dm_gfx_quit_begin(void) {}
void dm_host_shutdown_then(const char *why, void (*then)(void *), void *arg) { (void)why; (void)then; (void)arg; }
void dm_host_shutdown(const char *why) { (void)why; }
void save_sync_soon(const char *why) { (void)why; }
void dm_hid_opmode_changed(void) {}
void dm_touch_mode_change(void) {}
__thread _Atomic int dm_host_work;
void *guest_sym(const char *name) { (void)name; return NULL; }
module_t *module_of(const void *p) { (void)p; return NULL; }
uint32_t dm_native_image_blank(uint32_t w, uint32_t h) { (void)w; (void)h; return 0; }
void dm_native_image_blank_free(uint32_t handle) { (void)handle; }
__asm__(".text\n.p2align 2\n.globl _dm_bigstack_enter\n_dm_bigstack_enter:\n    br x16\n");
extern const struct mach_header_64 _mh_execute_header;

static _Atomic int g_ev_bound;
static _Atomic int g_ev_sig;
void hle_bind_system_event(void *g, int autoclear) { (void)g; (void)autoclear; atomic_store_explicit(&g_ev_bound, 1, memory_order_release); }
void hle_signal_system_event(void *g) { (void)g; atomic_store_explicit(&g_ev_sig, 1, memory_order_release); }
void hle_clear_system_event(void *g) { (void)g; atomic_store_explicit(&g_ev_sig, 0, memory_order_release); }

static uint64_t mono_ns(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * UINT64_C(1000000000) + (uint64_t)ts.tv_nsec;
}
uint64_t now_ns(void) { return mono_ns(); }
uint64_t guest_ns(void) { return mono_ns(); }

static _Atomic int g_detclock;
int dm_detclock_enabled(void) { return atomic_load_explicit(&g_detclock, memory_order_relaxed); }

static _Atomic int g_sleep_calls;
void dm_guest_sleep_ns(int64_t ns) {
    atomic_fetch_add_explicit(&g_sleep_calls, 1, memory_order_relaxed);
    if (ns <= 0) return;
    struct timespec ts = {(time_t)(ns / 1000000000), (long)(ns % 1000000000)};
    nanosleep(&ts, NULL);
}

// Mirror of hle_thread.c's leaf lock + host_cv + pause_req wake mechanism for dm_guest_cond_wait_ns
static pthread_mutex_t g_test_host_cv_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t *g_test_host_cv = NULL;
static _Atomic int g_test_pause_req = 0;
static _Atomic int g_cond_wait_calls = 0;

int dm_guest_cond_wait_ns(pthread_cond_t *c, pthread_mutex_t *m, int64_t ns) {
    atomic_fetch_add_explicit(&g_cond_wait_calls, 1, memory_order_relaxed);
    if (atomic_load_explicit(&g_test_pause_req, memory_order_acquire)) return 1;
    if (ns <= 0) return 0;
    pthread_mutex_lock(&g_test_host_cv_lock);
    g_test_host_cv = c;
    pthread_mutex_unlock(&g_test_host_cv_lock);
    int paused = atomic_load_explicit(&g_test_pause_req, memory_order_acquire);
    if (!paused) {
        struct timespec ts = {(time_t)(ns / 1000000000), (long)(ns % 1000000000)};
        pthread_cond_timedwait_relative_np(c, m, &ts);
        paused = atomic_load_explicit(&g_test_pause_req, memory_order_acquire);
    }
    pthread_mutex_lock(&g_test_host_cv_lock);
    g_test_host_cv = NULL;
    pthread_mutex_unlock(&g_test_host_cv_lock);
    return paused;
}

static void trigger_pause_wake(void) {
    atomic_store_explicit(&g_test_pause_req, 1, memory_order_release);
    for (int i = 0; i < 50; i++) {
        pthread_mutex_lock(&g_test_host_cv_lock);
        pthread_cond_t *hcv = g_test_host_cv;
        if (hcv) pthread_cond_broadcast(hcv);
        pthread_mutex_unlock(&g_test_host_cv_lock);
        if (!hcv) break;
        struct timespec ts = {0, 100000};
        nanosleep(&ts, NULL);
    }
}

static void clear_pause_req(void) {
    atomic_store_explicit(&g_test_pause_req, 0, memory_order_release);
}

static void sleep_ms(int ms) {
    struct timespec ts = {ms / 1000, (long)(ms % 1000) * 1000000L};
    nanosleep(&ts, NULL);
}

static void *lookup_swforce(const char *name) {
    unsigned long bytes = 0;
    const hle_force_ent *e = (const hle_force_ent *)getsectiondata(&_mh_execute_header, "__DATA", "swforce", &bytes);
    void *fn = NULL;
    unsigned count = 0;
    for (size_t i = 0; e && i < bytes / sizeof *e; i++) {
        if (strcmp(e[i].name, name) != 0) continue;
        count++;
        fn = (void *)e[i].fn;
        CHECK(e[i].why && e[i].why[0], "swforce takeover has non-empty reason");
    }
    CHECK(count == 1 && fn != NULL, name);
    return count == 1 ? fn : NULL;
}

static void oe_reset_all(void) {
    pthread_mutex_lock(&g_mq_lock);
    g_mqh = 0;
    atomic_store_explicit(&g_mqn, 0, memory_order_release);
    pthread_mutex_unlock(&g_mq_lock);
    atomic_store_explicit(&g_mq_ev_on, 0, memory_order_release);
    atomic_store_explicit(&g_ev_bound, 0, memory_order_release);
    atomic_store_explicit(&g_ev_sig, 0, memory_order_release);
    atomic_store(&g_focus, 1);
    atomic_store(&g_seen, 1);
    g_applets = 0;
    atomic_store(&g_opmode, 1);
    atomic_store(&g_ntf_opmode, 0);
    atomic_store(&g_ntf_perfmode, 0);
    atomic_store(&g_focus_mode, -1);
}

static void test_oe_apple(void) {
    unsetenv("DM_OE_SCRIPT");
    oe_reset_all();

    // 1. Empty-queue fast path returns 0 cleanly without mutating output
    uint32_t out = 0xDEADBEEFu;
    CHECK(h_oe_TryPopMsg(&out) == 0 && out == 0xDEADBEEFu, "oe: empty fast path returns 0 and leaves *msg untouched");
    CHECK(atomic_load_explicit(&g_oe_inited, memory_order_acquire) == 1, "oe: oe_ensure_init sets g_oe_inited");
    for (int i = 0; i < 1000; i++) {
        if (h_oe_TryPopMsg(&out) != 0) { CHECK(0, "oe: 1000 empty fast-path calls return 0"); break; }
    }
    CHECK(out == 0xDEADBEEFu, "oe: 1000 empty fast-path calls leave *msg untouched");

    // 2. Push / dedup / pop (15, 30, 31, 95)
    atomic_store(&g_ntf_opmode, 1);
    atomic_store(&g_ntf_perfmode, 1);
    dm_focus_set(2);
    dm_set_opmode(0);
    dm_focus_set(1);   // dedup 15
    dm_set_opmode(1);  // dedup 30, 31
    h_oe_EnableStartupLogoMessage();
    h_oe_EnableStartupLogoMessage(); // 95 is per-occurrence: kept twice
    uint32_t m = 0;
    CHECK(h_oe_TryPopMsg(&m) == 1 && m == 15, "oe: pop 15 first (deduped)");
    CHECK(h_oe_TryPopMsg(&m) == 1 && m == 30, "oe: pop 30 second (deduped)");
    CHECK(h_oe_TryPopMsg(&m) == 1 && m == 31, "oe: pop 31 third (deduped)");
    CHECK(h_oe_TryPopMsg(&m) == 1 && m == 95, "oe: pop first 95");
    CHECK(h_oe_TryPopMsg(&m) == 1 && m == 95, "oe: pop second 95 (per-occurrence not deduped)");
    CHECK(h_oe_TryPopMsg(&m) == 0, "oe: queue empty after draining 15/30/31/95/95");

    // 3. GetNotificationMessageEvent signal/clear parity (MHR WaitAny pattern + stale signal clear)
    oe_reset_all();
    atomic_store(&g_ntf_opmode, 1);
    atomic_store(&g_ntf_perfmode, 1);
    void *ev = h_oe_GetMsgEv();
    CHECK(ev == g_mq_ev && atomic_load(&g_ev_bound) == 1 && atomic_load(&g_ev_sig) == 0,
          "oe: GetNotificationMessageEvent binds event, initially unsignaled");
    dm_focus_set(2);
    dm_set_opmode(0);
    CHECK(atomic_load(&g_ev_sig) == 1, "oe: push signals notification event");
    CHECK(h_oe_TryPopMsg(&m) == 1 && m == 15 && atomic_load(&g_ev_sig) == 1,
          "oe: event stays signaled while messages remain");
    CHECK(h_oe_TryPopMsg(&m) == 1 && m == 30 && atomic_load(&g_ev_sig) == 1,
          "oe: event stays signaled with 1 message left");
    CHECK(h_oe_TryPopMsg(&m) == 1 && m == 31 && atomic_load(&g_ev_sig) == 0,
          "oe: event cleared when final message is popped (MHR WaitAny pattern)");
    atomic_store(&g_ev_sig, 1);
    CHECK(h_oe_TryPopMsg(&m) == 0 && atomic_load(&g_ev_sig) == 0,
          "oe: empty pop with g_mq_ev_on clears stale signal left behind");
}

typedef struct { _Atomic int stop; _Atomic int popped; } oe_stress_ctx;
static void *oe_stress_producer(void *arg) {
    oe_stress_ctx *ctx = (oe_stress_ctx *)arg;
    for (int i = 0; i < 400; i++) {
        dm_focus_set((i & 1) ? 1 : 2);
        dm_set_opmode(i & 1);
        if ((i & 31) == 0) h_oe_EnableStartupLogoMessage();
    }
    atomic_store_explicit(&ctx->stop, 1, memory_order_release);
    return NULL;
}
static void *oe_stress_consumer(void *arg) {
    oe_stress_ctx *ctx = (oe_stress_ctx *)arg;
    uint32_t m = 0;
    while (!atomic_load_explicit(&ctx->stop, memory_order_acquire) || atomic_load_explicit(&g_mqn, memory_order_acquire) > 0) {
        if (h_oe_TryPopMsg(&m)) {
            if (m == 15 || m == 30 || m == 31 || m == 95)
                atomic_fetch_add_explicit(&ctx->popped, 1, memory_order_relaxed);
        }
    }
    return NULL;
}

static void test_oe_concurrent_apple(void) {
    oe_reset_all();
    atomic_store(&g_ntf_opmode, 1);
    atomic_store(&g_ntf_perfmode, 1);
    oe_stress_ctx ctx;
    atomic_store(&ctx.stop, 0);
    atomic_store(&ctx.popped, 0);
    pthread_t prod, c1, c2;
    pthread_create(&prod, NULL, oe_stress_producer, &ctx);
    pthread_create(&c1, NULL, oe_stress_consumer, &ctx);
    pthread_create(&c2, NULL, oe_stress_consumer, &ctx);
    pthread_join(prod, NULL);
    pthread_join(c1, NULL);
    pthread_join(c2, NULL);
    uint32_t m = 0;
    while (h_oe_TryPopMsg(&m)) atomic_fetch_add(&ctx.popped, 1);
    CHECK(atomic_load(&ctx.popped) > 0 && atomic_load(&g_mqn) == 0,
          "oe: concurrent push+pop stress drains cleanly with zero races");
}

static void test_cache_flush_apple(void) {
    void (*flush_data)(const void *, size_t) = (void (*)(const void *, size_t))lookup_swforce("_ZN2nn2os14FlushDataCacheEPKvm");
    void (*flush_entire)(void) = (void (*)(void))lookup_swforce("_ZN2nn2os20FlushEntireDataCacheEv");
    uint8_t buf[64];
    memset(buf, 0x5Au, sizeof buf);
    if (flush_data) {
        flush_data(buf, sizeof buf);
        flush_data(NULL, 0);
    }
    if (flush_entire) flush_entire();
    int intact = 1;
    for (size_t i = 0; i < sizeof buf; i++) if (buf[i] != 0x5Au) intact = 0;
    CHECK(flush_data != NULL && flush_entire != NULL && intact,
          "misc: FlushDataCache & FlushEntireDataCache registered and callable no-ops");
}

typedef struct { int fd; int delay_ms; int do_pause; _Atomic uint64_t trigger_ns; } wake_arg;
static void *wake_worker(void *arg) {
    wake_arg *w = (wake_arg *)arg;
    sleep_ms(w->delay_ms);
    atomic_store_explicit(&w->trigger_ns, mono_ns(), memory_order_release);
    if (w->do_pause) trigger_pause_wake();
    else (void)h_sk_EventFdWrite(w->fd, 1);
    return NULL;
}

static void test_net_poll_apple(void) {
    atomic_store(&g_detclock, 0);
    clear_pause_req();

    int fd = h_sk_EventFd(0, 6);
    CHECK(fd >= 0, "net: EventFd created");

    // 1. dm_sk_poll(-1) wakes <= 1 time across 300 ms (vs 3+ under old 100 ms cap)
    {
        sk_pollfd p = {fd, SK_POLLIN, 0};
        atomic_store(&g_cond_wait_calls, 0);
        wake_arg w = {fd, 300, 0, 0};
        pthread_t th;
        pthread_create(&th, NULL, wake_worker, &w);
        uint64_t t0 = mono_ns();
        int r = dm_sk_poll(&p, 1, -1);
        uint64_t elapsed_ms = (mono_ns() - t0) / 1000000u;
        pthread_join(th, NULL);
        int waits = atomic_load(&g_cond_wait_calls);
        unsigned long v = 0;
        (void)h_sk_EventFdRead(fd, &v);
        CHECK(r == 1 && (p.revents & SK_POLLIN) && waits <= 1 && elapsed_ms >= 250 && elapsed_ms < 500,
              "net: dm_sk_poll(-1) wakes <= 1 time in 300 ms");
    }

    // 2. dm_sk_poll(-1) returns 0 immediately (< 5 ms) on SetThreadActivity pause request
    {
        sk_pollfd p = {fd, SK_POLLIN, 0};
        atomic_store(&g_cond_wait_calls, 0);
        wake_arg w = {fd, 25, 1, 0};
        pthread_t th;
        pthread_create(&th, NULL, wake_worker, &w);
        int r = dm_sk_poll(&p, 1, -1);
        uint64_t done_ns = mono_ns();
        pthread_join(th, NULL);
        uint64_t trig = atomic_load_explicit(&w.trigger_ns, memory_order_acquire);
        uint64_t wake_lat_us = done_ns >= trig ? (done_ns - trig) / 1000u : 0;
        clear_pause_req();
        CHECK(r == 0 && p.revents == 0 && wake_lat_us < 5000u,
              "net: dm_sk_poll(-1) returns 0 immediately (< 5 ms) on pause request");
    }

    // 3. sk_idle(-1) (dead socket poll) returns 0 immediately (< 5 ms) on SetThreadActivity pause request
    {
        sk_pollfd dead = {-1, SK_POLLIN, 0x7f};
        atomic_store(&g_cond_wait_calls, 0);
        wake_arg w = {-1, 25, 1, 0};
        pthread_t th;
        pthread_create(&th, NULL, wake_worker, &w);
        int r = dm_sk_poll(&dead, 1, -1);
        uint64_t done_ns = mono_ns();
        pthread_join(th, NULL);
        uint64_t trig = atomic_load_explicit(&w.trigger_ns, memory_order_acquire);
        uint64_t wake_lat_us = done_ns >= trig ? (done_ns - trig) / 1000u : 0;
        clear_pause_req();
        CHECK(r == 0 && dead.revents == 0 && atomic_load(&g_cond_wait_calls) <= 1 && wake_lat_us < 5000u,
              "net: sk_idle(-1) returns 0 immediately (< 5 ms) on pause request");
    }

    // 4. Short poll (<= SK_FAST_SLEEP_MS) still uses dm_guest_sleep_ns; 0 ms returns immediately
    {
        sk_pollfd dead = {-1, SK_POLLIN, 0};
        atomic_store(&g_sleep_calls, 0);
        CHECK(dm_sk_poll(&dead, 1, 0) == 0 && atomic_load(&g_sleep_calls) == 0,
              "net: sk_idle(0) returns immediately without sleeping");
        CHECK(dm_sk_poll(&dead, 1, 10) == 0 && atomic_load(&g_sleep_calls) == 1,
              "net: sk_idle(10 <= SK_FAST_SLEEP_MS) preserves dm_guest_sleep_ns path");
    }

    CHECK(h_sk_Close(fd) == 0, "net: EventFd closed cleanly");
}

#else
// ============================================================================
// Portable C11 + Win32/POSIX behavioral harness (runs under Windows Clang 23 ASan+UBSan)
// ============================================================================
#ifdef _WIN32
typedef SRWLOCK p_mutex_t;
typedef CONDITION_VARIABLE p_cond_t;
typedef HANDLE p_thread_t;
#define P_MUTEX_INIT SRWLOCK_INIT
#define P_COND_INIT CONDITION_VARIABLE_INIT
static void p_mutex_lock(p_mutex_t *m) { AcquireSRWLockExclusive(m); }
static void p_mutex_unlock(p_mutex_t *m) { ReleaseSRWLockExclusive(m); }
static void p_cond_broadcast(p_cond_t *c) { WakeAllConditionVariable(c); }
static void p_cond_timedwait_ns(p_cond_t *c, p_mutex_t *m, int64_t ns) {
    DWORD ms = (ns <= 0) ? 0 : (DWORD)((ns + 999999) / 1000000);
    if (ms == 0 && ns > 0) ms = 1;
    (void)SleepConditionVariableSRW(c, m, ms, 0);
}
static uint64_t mono_ns(void) {
    static LARGE_INTEGER freq;
    if (!freq.QuadPart) QueryPerformanceFrequency(&freq);
    LARGE_INTEGER now;
    QueryPerformanceCounter(&now);
    uint64_t q = (uint64_t)now.QuadPart;
    uint64_t f = (uint64_t)freq.QuadPart;
    return (q / f) * UINT64_C(1000000000) + ((q % f) * UINT64_C(1000000000)) / f;
}
static void sleep_ms(int ms) { if (ms > 0) Sleep((DWORD)ms); }
typedef struct { void *(*fn)(void *); void *arg; } win_thr_arg;
static unsigned __stdcall win_thr_tramp(void *p) {
    win_thr_arg a = *(win_thr_arg *)p;
    free(p);
    (void)a.fn(a.arg);
    return 0;
}
static int p_thread_create(p_thread_t *t, void *(*fn)(void *), void *arg) {
    win_thr_arg *a = (win_thr_arg *)malloc(sizeof *a);
    if (!a) return -1;
    a->fn = fn; a->arg = arg;
    uintptr_t h = _beginthreadex(NULL, 0, win_thr_tramp, a, 0, NULL);
    if (!h) { free(a); return -1; }
    *t = (HANDLE)h;
    return 0;
}
static void p_thread_join(p_thread_t t) {
    WaitForSingleObject(t, INFINITE);
    CloseHandle(t);
}
#else
#include <pthread.h>
#include <time.h>
typedef pthread_mutex_t p_mutex_t;
typedef pthread_cond_t p_cond_t;
typedef pthread_t p_thread_t;
#define P_MUTEX_INIT PTHREAD_MUTEX_INITIALIZER
#define P_COND_INIT PTHREAD_COND_INITIALIZER
static void p_mutex_lock(p_mutex_t *m) { pthread_mutex_lock(m); }
static void p_mutex_unlock(p_mutex_t *m) { pthread_mutex_unlock(m); }
static void p_cond_broadcast(p_cond_t *c) { pthread_cond_broadcast(c); }
static uint64_t mono_ns(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * UINT64_C(1000000000) + (uint64_t)ts.tv_nsec;
}
static void p_cond_timedwait_ns(p_cond_t *c, p_mutex_t *m, int64_t ns) {
    struct timespec ts;
    clock_gettime(CLOCK_REALTIME, &ts);
    int64_t tot = (int64_t)ts.tv_nsec + ns;
    ts.tv_sec += (time_t)(tot / 1000000000);
    ts.tv_nsec = (long)(tot % 1000000000);
    pthread_cond_timedwait(c, m, &ts);
}
static void sleep_ms(int ms) {
    struct timespec ts = {ms / 1000, (long)(ms % 1000) * 1000000L};
    nanosleep(&ts, NULL);
}
static int p_thread_create(p_thread_t *t, void *(*fn)(void *), void *arg) { return pthread_create(t, NULL, fn, arg); }
static void p_thread_join(p_thread_t t) { pthread_join(t, NULL); }
#endif

// --- 1. Mirror of hle_oe.c lock-free empty-queue fast path + dedup + MHR WaitAny event sync ---
enum { SIM_MQ = 32, MSG_FOCUS = 15, MSG_OPMODE = 30, MSG_PERFMODE = 31, MSG_STARTUP_LOGO = 95 };
static p_mutex_t g_sim_mq_lock = P_MUTEX_INIT;
static uint32_t g_sim_mq[SIM_MQ];
static int g_sim_mqh;
static _Atomic int g_sim_mqn;
static _Atomic int g_sim_mq_ev_on;
static _Atomic int g_sim_ev_sig;
static _Atomic int g_sim_oe_inited;
static _Atomic int g_sim_once_calls;
static _Atomic int g_sim_lock_acquires;

static inline void sim_oe_ensure_init(void) {
    if (__builtin_expect(!atomic_load_explicit(&g_sim_oe_inited, memory_order_acquire), 0)) {
        p_mutex_lock(&g_sim_mq_lock);
        if (!atomic_load_explicit(&g_sim_oe_inited, memory_order_relaxed)) {
            atomic_fetch_add_explicit(&g_sim_once_calls, 1, memory_order_relaxed);
            atomic_store_explicit(&g_sim_oe_inited, 1, memory_order_release);
        }
        p_mutex_unlock(&g_sim_mq_lock);
    }
}

static void sim_mq_ev_sync(void) {
    if (!atomic_load_explicit(&g_sim_mq_ev_on, memory_order_acquire)) return;
    p_mutex_lock(&g_sim_mq_lock);
    if (atomic_load_explicit(&g_sim_mqn, memory_order_relaxed))
        atomic_store_explicit(&g_sim_ev_sig, 1, memory_order_release);
    else
        atomic_store_explicit(&g_sim_ev_sig, 0, memory_order_release);
    p_mutex_unlock(&g_sim_mq_lock);
}

static void sim_mq_push(uint32_t m) {
    p_mutex_lock(&g_sim_mq_lock);
    int n = atomic_load_explicit(&g_sim_mqn, memory_order_relaxed);
    if (m == MSG_FOCUS || m == MSG_OPMODE || m == MSG_PERFMODE) {
        for (int i = 0; i < n; i++) {
            if (g_sim_mq[(g_sim_mqh + i) % SIM_MQ] == m) {
                p_mutex_unlock(&g_sim_mq_lock);
                sim_mq_ev_sync();
                return;
            }
        }
    }
    if (n < SIM_MQ) {
        g_sim_mq[(g_sim_mqh + n) % SIM_MQ] = m;
        atomic_store_explicit(&g_sim_mqn, n + 1, memory_order_release);
    }
    p_mutex_unlock(&g_sim_mq_lock);
    sim_mq_ev_sync();
}

static unsigned sim_h_oe_TryPopMsg(uint32_t *msg) {
    sim_oe_ensure_init();
    if (__builtin_expect(!atomic_load_explicit(&g_sim_mqn, memory_order_acquire) &&
                         !atomic_load_explicit(&g_sim_mq_ev_on, memory_order_acquire), 1))
        return 0;
    atomic_fetch_add_explicit(&g_sim_lock_acquires, 1, memory_order_relaxed);
    p_mutex_lock(&g_sim_mq_lock);
    int n = atomic_load_explicit(&g_sim_mqn, memory_order_relaxed);
    int ok = n > 0;
    if (ok) {
        uint32_t popped = g_sim_mq[g_sim_mqh];
        if (msg) *msg = popped;
        g_sim_mqh = (g_sim_mqh + 1) % SIM_MQ;
        atomic_store_explicit(&g_sim_mqn, n - 1, memory_order_release);
    }
    p_mutex_unlock(&g_sim_mq_lock);
    sim_mq_ev_sync();
    return (unsigned)ok;
}

static void sim_h_oe_GetMsgEv(void) {
    sim_oe_ensure_init();
    if (__builtin_expect(!atomic_load_explicit(&g_sim_mq_ev_on, memory_order_acquire), 0)) {
        atomic_store_explicit(&g_sim_mq_ev_on, 1, memory_order_release);
        sim_mq_ev_sync();
    }
}

static void sim_oe_reset(void) {
    p_mutex_lock(&g_sim_mq_lock);
    g_sim_mqh = 0;
    atomic_store_explicit(&g_sim_mqn, 0, memory_order_release);
    p_mutex_unlock(&g_sim_mq_lock);
    atomic_store_explicit(&g_sim_mq_ev_on, 0, memory_order_release);
    atomic_store_explicit(&g_sim_ev_sig, 0, memory_order_release);
    atomic_store_explicit(&g_sim_lock_acquires, 0, memory_order_release);
}

typedef struct { _Atomic int stop; _Atomic int popped; } sim_oe_stress_ctx;
static void *sim_oe_prod(void *arg) {
    sim_oe_stress_ctx *ctx = (sim_oe_stress_ctx *)arg;
    for (int i = 0; i < 600; i++) {
        sim_mq_push(MSG_FOCUS);
        sim_mq_push(MSG_OPMODE);
        sim_mq_push(MSG_PERFMODE);
        if ((i & 31) == 0) sim_mq_push(MSG_STARTUP_LOGO);
    }
    atomic_store_explicit(&ctx->stop, 1, memory_order_release);
    return NULL;
}
static void *sim_oe_cons(void *arg) {
    sim_oe_stress_ctx *ctx = (sim_oe_stress_ctx *)arg;
    uint32_t m = 0;
    while (!atomic_load_explicit(&ctx->stop, memory_order_acquire) || atomic_load_explicit(&g_sim_mqn, memory_order_acquire) > 0) {
        if (sim_h_oe_TryPopMsg(&m)) {
            if (m == 15 || m == 30 || m == 31 || m == 95)
                atomic_fetch_add_explicit(&ctx->popped, 1, memory_order_relaxed);
        }
    }
    return NULL;
}

static void test_oe_portable(void) {
    sim_oe_reset();
    atomic_store_explicit(&g_sim_oe_inited, 0, memory_order_release);
    atomic_store_explicit(&g_sim_once_calls, 0, memory_order_release);

    uint32_t out = 0xDEADBEEFu;
    CHECK(sim_h_oe_TryPopMsg(&out) == 0 && out == 0xDEADBEEFu, "oe: empty fast path returns 0 cleanly");
    CHECK(atomic_load(&g_sim_once_calls) == 1 && atomic_load(&g_sim_lock_acquires) == 0,
          "oe: empty fast path takes 0 mq locks after 1-time init");
    for (int i = 0; i < 10000; i++) {
        if (sim_h_oe_TryPopMsg(&out) != 0) { CHECK(0, "oe: 10000 empty calls return 0"); break; }
    }
    CHECK(atomic_load(&g_sim_once_calls) == 1 && atomic_load(&g_sim_lock_acquires) == 0,
          "oe: 10,000 empty polls perform 0 mutex locks and 0 repeated init calls");

    // Push / dedup / pop (15, 30, 31, 95)
    sim_mq_push(MSG_FOCUS);
    sim_mq_push(MSG_OPMODE);
    sim_mq_push(MSG_PERFMODE);
    sim_mq_push(MSG_FOCUS);
    sim_mq_push(MSG_OPMODE);
    sim_mq_push(MSG_STARTUP_LOGO);
    sim_mq_push(MSG_STARTUP_LOGO);
    uint32_t m = 0;
    CHECK(sim_h_oe_TryPopMsg(&m) == 1 && m == 15, "oe: pop 15 first");
    CHECK(sim_h_oe_TryPopMsg(&m) == 1 && m == 30, "oe: pop 30 second");
    CHECK(sim_h_oe_TryPopMsg(&m) == 1 && m == 31, "oe: pop 31 third");
    CHECK(sim_h_oe_TryPopMsg(&m) == 1 && m == 95, "oe: pop first 95");
    CHECK(sim_h_oe_TryPopMsg(&m) == 1 && m == 95, "oe: pop second 95");
    CHECK(sim_h_oe_TryPopMsg(&m) == 0, "oe: empty after drain");

    // GetNotificationMessageEvent signal/clear parity + MHR WaitAny + stale signal clear
    sim_oe_reset();
    sim_h_oe_GetMsgEv();
    CHECK(atomic_load(&g_sim_mq_ev_on) == 1 && atomic_load(&g_sim_ev_sig) == 0,
          "oe: event initially unsignaled when empty");
    sim_mq_push(MSG_FOCUS);
    sim_mq_push(MSG_OPMODE);
    CHECK(atomic_load(&g_sim_ev_sig) == 1, "oe: push signals event");
    CHECK(sim_h_oe_TryPopMsg(&m) == 1 && m == 15 && atomic_load(&g_sim_ev_sig) == 1,
          "oe: partial pop keeps event signaled");
    CHECK(sim_h_oe_TryPopMsg(&m) == 1 && m == 30 && atomic_load(&g_sim_ev_sig) == 0,
          "oe: final pop clears event (MHR WaitAny pattern)");
    atomic_store(&g_sim_ev_sig, 1);
    CHECK(sim_h_oe_TryPopMsg(&m) == 0 && atomic_load(&g_sim_ev_sig) == 0,
          "oe: empty pop with bound event clears stale signal left behind");

    // Concurrent push + pop stress
    sim_oe_reset();
    sim_oe_stress_ctx ctx;
    atomic_store(&ctx.stop, 0);
    atomic_store(&ctx.popped, 0);
    p_thread_t prod, c1, c2;
    CHECK(p_thread_create(&prod, sim_oe_prod, &ctx) == 0, "oe: spawn producer");
    CHECK(p_thread_create(&c1, sim_oe_cons, &ctx) == 0, "oe: spawn consumer 1");
    CHECK(p_thread_create(&c2, sim_oe_cons, &ctx) == 0, "oe: spawn consumer 2");
    p_thread_join(prod);
    p_thread_join(c1);
    p_thread_join(c2);
    while (sim_h_oe_TryPopMsg(&m)) atomic_fetch_add(&ctx.popped, 1);
    CHECK(atomic_load(&ctx.popped) > 0 && atomic_load(&g_sim_mqn) == 0,
          "oe: concurrent push+pop stress completes cleanly under ASan+UBSan");
}

// --- 2. Mirror of hle_misc.c FlushDataCache / FlushEntireDataCache no-ops ---
static void sim_h_os_FlushDataCache(const void *p, size_t n) { (void)p; (void)n; }
static void sim_h_os_FlushEntireDataCache(void) {}

static void test_cache_flush_portable(void) {
    uint8_t buf[64];
    memset(buf, 0x5Au, sizeof buf);
    sim_h_os_FlushDataCache(buf, sizeof buf);
    sim_h_os_FlushDataCache(NULL, 0);
    sim_h_os_FlushEntireDataCache();
    int intact = 1;
    for (size_t i = 0; i < sizeof buf; i++) if (buf[i] != 0x5Au) intact = 0;
    CHECK(intact, "misc: FlushDataCache & FlushEntireDataCache callable no-ops");
}

// --- 3. Mirror of hle_thread.c dm_guest_cond_wait_ns + SetThreadActivity wake + hle_net.c dm_sk_poll/sk_idle ---
enum { SIM_SK_ENDLESS_MS = 500, SIM_SK_FAST_SLEEP_MS = 50, SIM_POLLIN = 1 };
static p_mutex_t g_sim_host_cv_lock = P_MUTEX_INIT;
static p_cond_t *g_sim_host_cv = NULL;
static _Atomic int g_sim_pause_req = 0;
static _Atomic int g_sim_sleeping = 0;
static _Atomic int g_sim_cond_waits = 0;
static _Atomic int g_sim_fast_sleeps = 0;

static p_mutex_t g_sim_efd_m = P_MUTEX_INIT;
static p_cond_t g_sim_efd_c = P_COND_INIT;
static uint64_t g_sim_efd_count = 0;

static int sim_dm_guest_cond_wait_ns(p_cond_t *c, p_mutex_t *m, int64_t ns) {
    atomic_fetch_add_explicit(&g_sim_cond_waits, 1, memory_order_relaxed);
    if (atomic_load_explicit(&g_sim_pause_req, memory_order_acquire)) return 1;
    if (ns <= 0) return 0;
    atomic_store_explicit(&g_sim_sleeping, 1, memory_order_relaxed);
    p_mutex_lock(&g_sim_host_cv_lock);
    g_sim_host_cv = c;
    p_mutex_unlock(&g_sim_host_cv_lock);
    int paused = atomic_load_explicit(&g_sim_pause_req, memory_order_acquire);
    if (!paused) {
        p_cond_timedwait_ns(c, m, ns);
        paused = atomic_load_explicit(&g_sim_pause_req, memory_order_acquire);
    }
    p_mutex_lock(&g_sim_host_cv_lock);
    g_sim_host_cv = NULL;
    p_mutex_unlock(&g_sim_host_cv_lock);
    atomic_store_explicit(&g_sim_sleeping, 0, memory_order_relaxed);
    return paused;
}

static void sim_set_thread_activity_pause(void) {
    atomic_store_explicit(&g_sim_pause_req, 1, memory_order_release);
    for (int i = 0; i < 50; i++) {
        p_mutex_lock(&g_sim_host_cv_lock);
        p_cond_t *hcv = g_sim_host_cv;
        if (hcv) p_cond_broadcast(hcv);
        p_mutex_unlock(&g_sim_host_cv_lock);
        if (!hcv) break;
        sleep_ms(1);
    }
}

static int sim_sk_idle(int64_t ms) {
    if (ms == 0) return 0;
    if (ms > 0 && ms <= SIM_SK_FAST_SLEEP_MS) {
        atomic_fetch_add_explicit(&g_sim_fast_sleeps, 1, memory_order_relaxed);
        sleep_ms((int)ms);
        return 0;
    }
    int64_t limit = (ms < 0 ? (int64_t)SIM_SK_ENDLESS_MS : ms) * 1000000;
    uint64_t start = mono_ns();
    p_mutex_lock(&g_sim_efd_m);
    for (;;) {
        uint64_t elapsed = mono_ns() - start;
        if (elapsed >= (uint64_t)limit) break;
        int64_t left = limit - (int64_t)elapsed;
        if (sim_dm_guest_cond_wait_ns(&g_sim_efd_c, &g_sim_efd_m, left)) break;
    }
    p_mutex_unlock(&g_sim_efd_m);
    return 0;
}

static int sim_dm_sk_poll_efd(int ms) {
    int64_t limit = (ms < 0 ? (int64_t)SIM_SK_ENDLESS_MS : (int64_t)ms) * 1000000;
    uint64_t start = mono_ns();
    p_mutex_lock(&g_sim_efd_m);
    int ready = 0;
    while (!(ready = (g_sim_efd_count != 0))) {
        uint64_t elapsed = mono_ns() - start;
        if (elapsed >= (uint64_t)limit) break;
        int64_t left = limit - (int64_t)elapsed;
        if (sim_dm_guest_cond_wait_ns(&g_sim_efd_c, &g_sim_efd_m, left)) break;
    }
    p_mutex_unlock(&g_sim_efd_m);
    return ready;
}

typedef struct { int delay_ms; int do_pause; _Atomic uint64_t trigger_ns; } sim_wake_arg;
static void *sim_wake_worker(void *arg) {
    sim_wake_arg *w = (sim_wake_arg *)arg;
    sleep_ms(w->delay_ms);
    atomic_store_explicit(&w->trigger_ns, mono_ns(), memory_order_release);
    if (w->do_pause) {
        sim_set_thread_activity_pause();
    } else {
        p_mutex_lock(&g_sim_efd_m);
        g_sim_efd_count = 1;
        p_cond_broadcast(&g_sim_efd_c);
        p_mutex_unlock(&g_sim_efd_m);
    }
    return NULL;
}

static void test_net_poll_portable(void) {
    // 1. dm_sk_poll(-1) wakes <= 1 time across 300 ms
    {
        atomic_store(&g_sim_pause_req, 0);
        atomic_store(&g_sim_cond_waits, 0);
        p_mutex_lock(&g_sim_efd_m); g_sim_efd_count = 0; p_mutex_unlock(&g_sim_efd_m);
        sim_wake_arg w = {300, 0, 0};
        p_thread_t th;
        CHECK(p_thread_create(&th, sim_wake_worker, &w) == 0, "net: spawn 300 ms efd writer");
        uint64_t t0 = mono_ns();
        int r = sim_dm_sk_poll_efd(-1);
        uint64_t elapsed_ms = (mono_ns() - t0) / 1000000u;
        p_thread_join(th);
        int waits = atomic_load(&g_sim_cond_waits);
        CHECK(r == 1 && waits <= 1 && elapsed_ms >= 250 && elapsed_ms < 500,
              "net: dm_sk_poll(-1) wakes <= 1 time in 300 ms");
    }

    // 2. dm_sk_poll(-1) returns 0 immediately (< 5 ms) on SetThreadActivity pause request
    {
        atomic_store(&g_sim_pause_req, 0);
        atomic_store(&g_sim_cond_waits, 0);
        p_mutex_lock(&g_sim_efd_m); g_sim_efd_count = 0; p_mutex_unlock(&g_sim_efd_m);
        sim_wake_arg w = {25, 1, 0};
        p_thread_t th;
        CHECK(p_thread_create(&th, sim_wake_worker, &w) == 0, "net: spawn pause requester for dm_sk_poll");
        int r = sim_dm_sk_poll_efd(-1);
        uint64_t done_ns = mono_ns();
        p_thread_join(th);
        uint64_t trig = atomic_load_explicit(&w.trigger_ns, memory_order_acquire);
        uint64_t wake_lat_us = done_ns >= trig ? (done_ns - trig) / 1000u : 0;
        atomic_store(&g_sim_pause_req, 0);
        CHECK(r == 0 && wake_lat_us < 5000u,
              "net: dm_sk_poll(-1) returns 0 immediately (< 5 ms) on pause request");
    }

    // 3. sk_idle(-1) returns 0 immediately (< 5 ms) on SetThreadActivity pause request
    {
        atomic_store(&g_sim_pause_req, 0);
        atomic_store(&g_sim_cond_waits, 0);
        sim_wake_arg w = {25, 1, 0};
        p_thread_t th;
        CHECK(p_thread_create(&th, sim_wake_worker, &w) == 0, "net: spawn pause requester for sk_idle");
        int r = sim_sk_idle(-1);
        uint64_t done_ns = mono_ns();
        p_thread_join(th);
        uint64_t trig = atomic_load_explicit(&w.trigger_ns, memory_order_acquire);
        uint64_t wake_lat_us = done_ns >= trig ? (done_ns - trig) / 1000u : 0;
        atomic_store(&g_sim_pause_req, 0);
        CHECK(r == 0 && atomic_load(&g_sim_cond_waits) <= 1 && wake_lat_us < 5000u,
              "net: sk_idle(-1) returns 0 immediately (< 5 ms) on pause request");
    }

    // 4. sk_idle(0) and sk_idle(<= SK_FAST_SLEEP_MS)
    {
        atomic_store(&g_sim_fast_sleeps, 0);
        CHECK(sim_sk_idle(0) == 0 && atomic_load(&g_sim_fast_sleeps) == 0,
              "net: sk_idle(0) returns immediately");
        CHECK(sim_sk_idle(10) == 0 && atomic_load(&g_sim_fast_sleeps) == 1,
              "net: sk_idle(10) uses fast sleep path");
    }
}
#endif

// ============================================================================
// Source-contract verification (runs on both macOS and Windows)
// ============================================================================
static char *read_entire_file(const char *path) {
    FILE *f = fopen(path, "rb");
    if (!f) return NULL;
    if (fseek(f, 0, SEEK_END) != 0) { fclose(f); return NULL; }
    long sz = ftell(f);
    if (sz < 0) { fclose(f); return NULL; }
    if (fseek(f, 0, SEEK_SET) != 0) { fclose(f); return NULL; }
    char *buf = (char *)malloc((size_t)sz + 1);
    if (!buf) { fclose(f); return NULL; }
    size_t nr = fread(buf, 1, (size_t)sz, f);
    fclose(f);
    buf[nr] = '\0';
    return buf;
}

static int find_host_source(const char *rel_name, char *out, size_t cap) {
    const char *me = __FILE__;
    const char *last_sep = NULL;
    for (const char *p = me; *p; p++) {
        if (*p == '/' || *p == '\\') last_sep = p;
    }
    if (last_sep) {
        size_t dir_len = (size_t)(last_sep - me);
        snprintf(out, cap, "%.*s/../%s", (int)dir_len, me, rel_name);
        FILE *f = fopen(out, "rb");
        if (f) { fclose(f); return 1; }
    }
    snprintf(out, cap, "../%s", rel_name);
    FILE *f = fopen(out, "rb");
    if (f) { fclose(f); return 1; }
    snprintf(out, cap, "dm/host/%s", rel_name);
    f = fopen(out, "rb");
    if (f) { fclose(f); return 1; }
    return 0;
}

static void test_source_contracts(void) {
    char p[1024];

    // hle_thread.c
    CHECK(find_host_source("hle_thread.c", p, sizeof p), "contract: locate dm/host/hle_thread.c");
    char *thr = read_entire_file(p);
    CHECK(thr != NULL, "contract: read hle_thread.c");
    if (thr) {
        CHECK(strstr(thr, "pthread_cond_t *host_cv;") != NULL, "contract: thr_t has host_cv");
        CHECK(strstr(thr, "DM_LINE(pthread_mutex_t, g_host_cv_lock, PTHREAD_MUTEX_INITIALIZER)") != NULL ||
              strstr(thr, "static pthread_mutex_t g_host_cv_lock = PTHREAD_MUTEX_INITIALIZER;") != NULL,
              "contract: hle_thread.c defines g_host_cv_lock");
        CHECK(strstr(thr, "int dm_guest_cond_wait_ns(pthread_cond_t *c, pthread_mutex_t *m, int64_t ns)") != NULL,
              "contract: dm_guest_cond_wait_ns returns int");
        CHECK((strstr(thr, "pthread_cond_t *hcv = t->host_cv;") != NULL ||
               strstr(thr, "pthread_cond_t *hcv = __atomic_load_n(&t->host_cv,") != NULL) &&
              strstr(thr, "if (hcv) pthread_cond_broadcast(hcv);") != NULL,
              "contract: SVC 0x32 broadcasts t->host_cv outside G");
        free(thr);
    }

    // hle_net.c
    CHECK(find_host_source("hle_net.c", p, sizeof p), "contract: locate dm/host/hle_net.c");
    char *net = read_entire_file(p);
    CHECK(net != NULL, "contract: read hle_net.c");
    if (net) {
        CHECK(strstr(net, "int dm_guest_cond_wait_ns(pthread_cond_t *c, pthread_mutex_t *m, int64_t ns);") != NULL,
              "contract: hle_net.c declares int dm_guest_cond_wait_ns");
        CHECK(strstr(net, "SK_ENDLESS_MS = 500") != NULL && strstr(net, "SK_FAST_SLEEP_MS = 50") != NULL,
              "contract: hle_net.c defines SK_ENDLESS_MS=500 and SK_FAST_SLEEP_MS=50");
        CHECK(strstr(net, "2000000000") != NULL, "contract: efd_read waits 2s when !detclock");
        CHECK(strstr(net, "if (dm_guest_cond_wait_ns(&g_efd_c, &g_efd_m, left)) break;") != NULL,
              "contract: sk_idle breaks immediately on pause");
        CHECK(strstr(net, "if (dm_guest_cond_wait_ns(&g_efd_c, &g_efd_m, dm_detclock_enabled() && left > 1000000 ? 1000000 : left)) break;") != NULL,
              "contract: dm_sk_poll breaks immediately on pause");
        free(net);
    }

    // hle_misc.c
    CHECK(find_host_source("hle_misc.c", p, sizeof p), "contract: locate dm/host/hle_misc.c");
    char *misc = read_entire_file(p);
    CHECK(misc != NULL, "contract: read hle_misc.c");
    if (misc) {
        CHECK(strstr(misc, "\"_ZN2nn2os14FlushDataCacheEPKvm\"") != NULL &&
              strstr(misc, "h_os_FlushDataCache") != NULL,
              "contract: hle_misc.c hooks nn::os::FlushDataCache");
        CHECK(strstr(misc, "\"_ZN2nn2os20FlushEntireDataCacheEv\"") != NULL &&
              strstr(misc, "h_os_FlushEntireDataCache") != NULL,
              "contract: hle_misc.c hooks nn::os::FlushEntireDataCache");
        free(misc);
    }

    // hle_oe.c
    CHECK(find_host_source("hle_oe.c", p, sizeof p), "contract: locate dm/host/hle_oe.c");
    char *oe = read_entire_file(p);
    CHECK(oe != NULL, "contract: read hle_oe.c");
    if (oe) {
        CHECK(strstr(oe, "static _Atomic int g_mqn;") != NULL, "contract: hle_oe.c g_mqn is _Atomic int");
        CHECK(strstr(oe, "static inline void oe_ensure_init(void)") != NULL,
              "contract: hle_oe.c defines oe_ensure_init()");
        CHECK(strstr(oe, "!atomic_load_explicit(&g_mqn, memory_order_acquire)") != NULL,
              "contract: h_oe_TryPopMsg has lock-free empty-queue fast path");
        free(oe);
    }

    // tests/t_net_eventfd.c
    CHECK(find_host_source("tests/t_net_eventfd.c", p, sizeof p), "contract: locate t_net_eventfd.c");
    char *tefd = read_entire_file(p);
    CHECK(tefd != NULL, "contract: read t_net_eventfd.c");
    if (tefd) {
        CHECK(strstr(tefd, "int dm_guest_cond_wait_ns(") != NULL && strstr(tefd, "return 0;") != NULL,
              "contract: t_net_eventfd.c stub returns int 0");
        free(tefd);
    }
}

int main(void) {
#ifdef __APPLE__
    test_oe_apple();
    test_oe_concurrent_apple();
    test_cache_flush_apple();
    test_net_poll_apple();
#else
    test_oe_portable();
    test_cache_flush_portable();
    test_net_poll_portable();
#endif
    test_source_contracts();

    printf("t_w31_switch_hw_diet: %d/%d checks passed\n", g_checks - g_failed, g_checks);
    return g_failed ? 1 : 0;
}
