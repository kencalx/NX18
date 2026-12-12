// Wave 41 Track 3 (W41-3) scheduler WFET isolation & evpoll power unit test + microbenchmark:
//   1. Foreground (prio 32) vs Background (prio 52) WFET progress-channel isolation, sticky
//      park_reg(me, 1) registration (no redundant global RMWs across repeated short_sleep_wfet /
//      barrier_spin_wfet calls, clean channel migration on prio change across 47<->48, zero
//      g_pk_sleep / g_pk_bg_sleep bumps), and cleanup on non-yield SVCs, long SleepThread,
//      dm_guest_sleep_ns, evpoll_sleep, and ystorm_close.
//   2. SHORT_WFET_CAP_NS == 10000 (10 us): uninterrupted 10 us wait holds up to 10 us in one
//      call on FEAT_WFxT, and wakes early (< 5 us) when a peer calls park_progress().
//   3. Single-shot calibrated word_wait timer step + tiny-tail WFET across 30 timed-out 1 ms
//      evpoll_sleep calls via EP_TEST_WAIT: average kernel wait calls <= 1.45, average elapsed
//      within [0.95 ms, 1.35 ms], and prompt wake-on-publish (EP_WOKEN).
//   4. 2-event same-SVC-epoch poll ring in dm_evpoll_note / evpoll_sleep: when ev0 changes
//      before SleepThread(1 ms), evpoll_sleep returns immediately with EP_READY (< 100 us).
#if defined(__has_feature)
#if __has_feature(thread_sanitizer)
#define W41_UNDER_TSAN 1
#endif
#endif
#ifndef W41_UNDER_TSAN
#if defined(__SANITIZE_THREAD__)
#define W41_UNDER_TSAN 1
#else
#define W41_UNDER_TSAN 0
#endif
#endif

#include "../dm.h"
#include <assert.h>
#include <pthread.h>
#include <pthread/qos.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static __thread uint64_t t_wait_calls;
#define EP_TEST_WAIT(start, step) ((void)(start), (void)(step), t_wait_calls++)
#include "../hle_thread.c"

_Static_assert(SHORT_WFET_CAP_NS == 10000, "SHORT_WFET_CAP_NS must be 10000 ns (10 us)");

static _Atomic int g_checks;
static _Atomic int g_failed;
#define CHECK(cond, msg) do { \
    atomic_fetch_add_explicit(&g_checks, 1, memory_order_relaxed); \
    if (!(cond)) { \
        atomic_fetch_add_explicit(&g_failed, 1, memory_order_relaxed); \
        fprintf(stderr, "FAIL: %s (line %d)\n", (msg), __LINE__); \
    } \
} while (0)

static int cmp_u64(const void *a, const void *b) {
    uint64_t x = *(const uint64_t *)a, y = *(const uint64_t *)b;
    return x < y ? -1 : x > y;
}
static void busy_until(uint64_t t) { while (now_ns() < t) { } }
static void gate_svc(int num, uint64_t x0, uint64_t x1) {
    uint64_t r[32] = {x0, x1};
    thr_svc_enter(r, 0x1000);
    svc_thread(num, r);
    thr_svc_leave();
}
static void gate_sleep(int64_t ns) { gate_svc(0x0B, (uint64_t)ns, 0); }
static void gate_other(void) { gate_svc(0x0C, 0, H_CUR_THREAD); }

// ---------------------------------------------------------------------------
// Peer worker for park_progress() and dm_evpoll_publish() wakeup tests
// ---------------------------------------------------------------------------
enum { PEER_NONE = 0, PEER_PROG_NOW = 1, PEER_PROG_AFTER = 2, PEER_EV_PUB = 3 };
static _Alignas(128) _Atomic uint32_t g_ev0;
static _Alignas(128) _Atomic uint32_t g_ev1;
static _Alignas(128) _Atomic uint64_t g_fence_word;
static _Alignas(128) _Atomic int g_peer_go, g_peer_done, g_peer_quit, g_peer_cmd, g_peer_prio;
static _Alignas(128) _Atomic uint64_t g_peer_delay_ns, g_peer_fire_ns;
static _Alignas(128) _Atomic uint32_t g_peer_ev_val;
static thr_t *g_peer_thr;

static void *peer_main(void *arg) {
    (void)arg;
    thr_tls_set(g_peer_thr);
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
    int seen = 0;
    for (;;) {
        int go;
        while ((go = atomic_load_explicit(&g_peer_go, memory_order_acquire)) == seen &&
               !atomic_load_explicit(&g_peer_quit, memory_order_acquire)) {
        }
        if (atomic_load_explicit(&g_peer_quit, memory_order_acquire)) break;
        seen = go;
        __atomic_store_n(&g_peer_thr->prio, atomic_load_explicit(&g_peer_prio, memory_order_relaxed), __ATOMIC_RELAXED);
        int cmd = atomic_load_explicit(&g_peer_cmd, memory_order_relaxed);
        uint64_t delay = atomic_load_explicit(&g_peer_delay_ns, memory_order_relaxed);
        if (delay) busy_until(now_ns() + delay);
        if (cmd == PEER_PROG_NOW || cmd == PEER_PROG_AFTER) {
            atomic_store_explicit(&g_peer_fire_ns, now_ns(), memory_order_relaxed);
            park_progress();
        } else if (cmd == PEER_EV_PUB) {
            uint32_t v = atomic_load_explicit(&g_peer_ev_val, memory_order_relaxed);
            atomic_store_explicit(&g_peer_fire_ns, now_ns(), memory_order_relaxed);
            atomic_store_explicit(&g_ev0, v, memory_order_release);
            atomic_thread_fence(memory_order_seq_cst);
            dm_evpoll_publish((volatile uint32_t *)&g_ev0);
        }
        atomic_store_explicit(&g_peer_done, seen, memory_order_release);
    }
    thr_tls_set(NULL);
    return NULL;
}

static int peer_trigger(int cmd, int prio, uint64_t delay_ns, uint32_t ev_val) {
    atomic_store_explicit(&g_peer_cmd, cmd, memory_order_relaxed);
    atomic_store_explicit(&g_peer_prio, prio, memory_order_relaxed);
    atomic_store_explicit(&g_peer_delay_ns, delay_ns, memory_order_relaxed);
    atomic_store_explicit(&g_peer_ev_val, ev_val, memory_order_relaxed);
    return atomic_fetch_add_explicit(&g_peer_go, 1, memory_order_release) + 1;
}

static void peer_wait(int ticket) {
    while (atomic_load_explicit(&g_peer_done, memory_order_acquire) < ticket) { }
}

// ---------------------------------------------------------------------------
// Test 1: Foreground (prio 32) vs Background (prio 52) WFET channel isolation,
//         sticky park_reg registration, priority-cross migration, and cleanup.
// ---------------------------------------------------------------------------
static void test_wfet_channel_isolation_and_sticky_reg(thr_t *me) {
    setenv("DM_YIELD_PARK", "1", 1); g_pk_mode = -1;
    setenv("DM_YIELD_STORM", "count", 1); g_ys_mode = -1;
    setenv("DM_YIELD_WFET", "1", 1); atomic_store(&g_yield_wfet, -1);
    CHECK(park_mode() == 1 && ystorm_mode() == 1 && yield_wfet_on() == 1,
          "T1: park/ystorm/wfet modes enabled");

    gate_other();
    CHECK(me->pk_reg == 0 && atomic_load(&g_pk_reg) == 0 && atomic_load(&g_pk_bg_reg) == 0 &&
          atomic_load(&g_pk_sleep) == 0 && atomic_load(&g_pk_bg_sleep) == 0,
          "T1: clean initial registration and sleep counts");

    // Sticky park_reg + channel migration across prio 52 <-> 32 (works with or without FEAT_WFxT)
    __atomic_store_n(&me->prio, 52, __ATOMIC_RELAXED);
    CHECK(park_reg(me, 1) == 1, "T1: bg prio=52 initial park_reg(1) registers");
    CHECK(me->pk_reg == 1 && me->pk_bg == 1 && atomic_load(&g_pk_bg_reg) == 1 && atomic_load(&g_pk_reg) == 0,
          "T1: bg thread registered exclusively on g_pk_bg_reg");
    CHECK(park_reg(me, 1) == 0, "T1: repeated park_reg(1) is a zero-RMW no-op");
    CHECK(atomic_load(&g_pk_bg_reg) == 1 && atomic_load(&g_pk_reg) == 0,
          "T1: g_pk_bg_reg stays 1 on sticky repeat");

    // Dynamic SetThreadPriority crossing 48 -> 32 while registered migrates channels cleanly
    __atomic_store_n(&me->prio, 32, __ATOMIC_RELAXED);
    CHECK(park_reg(me, 1) == 1, "T1: prio change 52->32 triggers channel migration");
    CHECK(me->pk_reg == 1 && me->pk_bg == 0 && atomic_load(&g_pk_reg) == 1 && atomic_load(&g_pk_bg_reg) == 0,
          "T1: migrated cleanly from g_pk_bg_reg to g_pk_reg");
    CHECK(park_reg(me, 0) == 1 && me->pk_reg == 0 && atomic_load(&g_pk_reg) == 0 && atomic_load(&g_pk_bg_reg) == 0,
          "T1: unregister after migration balances both channels to 0");

    int have_wfet = dm_spin_wfet();
    if (have_wfet) {
        // Background thread (prio 52) running short_sleep_wfet / barrier_spin_wfet
        __atomic_store_n(&me->prio, 52, __ATOMIC_RELAXED);
        me->ys_n = 3;
        uint64_t sw0 = atomic_load(&g_short_wfet_n), bw0 = atomic_load(&g_barrier_wfet_n);
        short_sleep_wfet(me, 2000);
        CHECK(atomic_load(&g_short_wfet_n) == sw0 + 1, "T1: bg short_sleep_wfet executed WFET");
        CHECK(me->pk_reg == 1 && me->pk_bg == 1 && atomic_load(&g_pk_bg_reg) == 1 && atomic_load(&g_pk_reg) == 0,
              "T1: bg short_sleep_wfet arms g_pk_bg_reg==1 and keeps g_pk_reg==0");
        CHECK(atomic_load(&g_pk_bg_sleep) == 0 && atomic_load(&g_pk_sleep) == 0,
              "T1: short_sleep_wfet never touches g_pk_sleep / g_pk_bg_sleep");

        // Repeated calls keep sticky registration without bouncing g_pk_bg_reg
        for (int i = 0; i < 8; i++) {
            short_sleep_wfet(me, 1500);
            CHECK(barrier_spin_wfet(me) == 1, "T1: bg barrier_spin_wfet executed WFET");
            CHECK(me->pk_reg == 1 && me->pk_bg == 1 &&
                  atomic_load(&g_pk_bg_reg) == 1 && atomic_load(&g_pk_reg) == 0,
                  "T1: sticky bg registration holds across repeated WFET calls");
        }
        CHECK(atomic_load(&g_short_wfet_n) == sw0 + 9 && atomic_load(&g_barrier_wfet_n) == bw0 + 8,
              "T1: all repeated WFET calls counted");

        // Cleanup via non-yield SVC
        gate_other();
        CHECK(me->pk_reg == 0 && atomic_load(&g_pk_bg_reg) == 0 && atomic_load(&g_pk_reg) == 0,
              "T1: non-yield SVC clears sticky g_pk_bg_reg");

        // Real tight-run SleepThread(5 us) SVCs before g_pk_start keep sticky bg registration alive
        uint64_t ctr = 0;
        for (int attempt = 0; attempt < 3; attempt++) {
            gate_other();
            for (int i = 0; i < 4; i++) {
                uint64_t r[32] = {5000};
                r[19] = ++ctr; r[30] = 0x400000;
                svc_thread(0x0B, r);
            }
            if (me->ys_n >= 2) break;
        }
        CHECK(me->pk_reg == 1 && me->pk_bg == 1 && atomic_load(&g_pk_bg_reg) == 1 && atomic_load(&g_pk_reg) == 0,
              "T1: tight-run short SleepThread SVCs keep sticky bg registration before park start");

        // Cleanup via long SleepThread (> 20.1 us)
        gate_sleep(50000);
        CHECK(me->pk_reg == 0 && atomic_load(&g_pk_bg_reg) == 0 && atomic_load(&g_pk_reg) == 0,
              "T1: long SleepThread resets g_pk_bg_reg to 0");

        // Foreground thread (prio 32) isolation from background park_progress()
        __atomic_store_n(&me->prio, 32, __ATOMIC_RELAXED);
        me->ys_n = 3;
        short_sleep_wfet(me, 2000);
        CHECK(me->pk_reg == 1 && me->pk_bg == 0 && atomic_load(&g_pk_reg) == 1 && atomic_load(&g_pk_bg_reg) == 0,
              "T1: fg prio=32 short_sleep_wfet arms g_pk_reg==1 and keeps g_pk_bg_reg==0");
        uint32_t fg_w0 = atomic_load(&g_pk_word);
        int tk = peer_trigger(PEER_PROG_NOW, 52, 0, 0);
        peer_wait(tk);
        CHECK(atomic_load(&g_pk_word) == fg_w0,
              "T1: bg prio=52 peer park_progress() does not bump fg g_pk_word");
        gate_other();
        CHECK(me->pk_reg == 0 && atomic_load(&g_pk_reg) == 0 && atomic_load(&g_pk_bg_reg) == 0,
              "T1: fg cleanup after non-yield SVC leaves g_pk_reg==0");

        // Defensive me == NULL fallback
        CHECK(wfet_wait_progress_ns(NULL, 1000) == 1 &&
              atomic_load(&g_pk_reg) == 0 && atomic_load(&g_pk_bg_reg) == 0,
              "T1: wfet_wait_progress_ns(NULL, ...) falls back cleanly and restores g_pk_reg");
    } else {
        printf("  (note: FEAT_WFxT unavailable on this CPU; verified sticky park_reg & cleanup paths)\n");
    }

    // Verify all explicit cleanup hooks: dm_guest_sleep_ns, evpoll_sleep, ystorm_close
    __atomic_store_n(&me->prio, 52, __ATOMIC_RELAXED);
    park_reg(me, 1);
    dm_guest_sleep_ns(50000);
    CHECK(me->pk_reg == 0 && atomic_load(&g_pk_bg_reg) == 0, "T1: dm_guest_sleep_ns clears pk_reg");

    park_reg(me, 1);
    ystorm_close(me);
    CHECK(me->pk_reg == 0 && atomic_load(&g_pk_bg_reg) == 0, "T1: ystorm_close clears pk_reg");

    park_reg(me, 1);
    atomic_store(&g_ev0, 0);
    dm_evpoll_note((volatile uint32_t *)&g_ev0, 0);
    atomic_store(&g_ev0, 1);
    me->nsvc_any++;
    CHECK(evpoll_sleep(me, 1000000) == 1 && me->ep_how == EP_READY, "T1: evpoll_sleep direct ready");
    CHECK(me->pk_reg == 0 && atomic_load(&g_pk_bg_reg) == 0, "T1: evpoll_sleep clears pk_reg");

    __atomic_store_n(&me->prio, 32, __ATOMIC_RELAXED);
    gate_other();
    puts("PASS: T1 foreground/background WFET channel isolation, sticky registration, and cleanup");
}

// ---------------------------------------------------------------------------
// Test 2: SHORT_WFET_CAP_NS == 10000 waits up to 10 us in one call and wakes
//         early (< 5 us) when a peer calls park_progress().
// ---------------------------------------------------------------------------
static void test_short_wfet_cap_and_early_wake(thr_t *me) {
    CHECK(SHORT_WFET_CAP_NS == 10000, "T2: SHORT_WFET_CAP_NS == 10000");
    if (!dm_spin_wfet()) {
        printf("  (note: FEAT_WFxT unavailable on this CPU; skipping live 10 us WFET timing)\n");
        puts("PASS: T2 SHORT_WFET_CAP_NS == 10000 verified (non-WFxT CPU)");
        return;
    }

    __atomic_store_n(&me->prio, 32, __ATOMIC_RELAXED);
    gate_other();
    me->ys_n = 2;

    // 2a: Uninterrupted 10 us wait (and 20 us clamped to 10 us)
    enum { N_HOLD = 20 };
    uint64_t hold10[N_HOLD], hold20[N_HOLD];
    for (int i = 0; i < N_HOLD; i++) {
        uint64_t t0 = now_ns();
        short_sleep_wfet(me, 10000);
        hold10[i] = now_ns() - t0;
    }
    for (int i = 0; i < N_HOLD; i++) {
        uint64_t t0 = now_ns();
        short_sleep_wfet(me, 20000);
        hold20[i] = now_ns() - t0;
    }
    qsort(hold10, N_HOLD, sizeof hold10[0], cmp_u64);
    qsort(hold20, N_HOLD, sizeof hold20[0], cmp_u64);
    uint64_t p50_10 = hold10[N_HOLD / 2], p50_20 = hold20[N_HOLD / 2];
    printf("  T2 uninterrupted short_sleep_wfet: 10 us p50=%.2f us, 20 us (capped) p50=%.2f us\n",
           p50_10 / 1e3, p50_20 / 1e3);
    CHECK(p50_10 >= 8000 && p50_10 < (W41_UNDER_TSAN ? 200000ull : 50000ull),
          "T2: 10 us short_sleep_wfet holds near 10 us in one call");
    CHECK(p50_20 >= 8000 && p50_20 < (W41_UNDER_TSAN ? 200000ull : 50000ull),
          "T2: 20 us short_sleep_wfet clamps to 10 us cap");

    // 2b: Early wake when foreground peer calls park_progress() ~1.5 us into a 10 us wait
    enum { N_WAKE = 40 };
    uint64_t tot[N_WAKE], lat[N_WAKE];
    for (int i = 0; i < N_WAKE; i++) {
        int tk = peer_trigger(PEER_PROG_AFTER, 32, 1500, 0);
        uint64_t t0 = now_ns();
        short_sleep_wfet(me, 10000);
        uint64_t t1 = now_ns();
        peer_wait(tk);
        uint64_t tf = atomic_load_explicit(&g_peer_fire_ns, memory_order_relaxed);
        tot[i] = t1 - t0;
        lat[i] = t1 > tf ? t1 - tf : 0;
    }
    qsort(tot, N_WAKE, sizeof tot[0], cmp_u64);
    qsort(lat, N_WAKE, sizeof lat[0], cmp_u64);
    uint64_t p50_tot = tot[N_WAKE / 2], p50_lat = lat[N_WAKE / 2];
    printf("  T2 early wake on park_progress: total p50=%.2f us, wake-after-progress p50=%.2f us\n",
           p50_tot / 1e3, p50_lat / 1e3);
#if W41_UNDER_TSAN
    CHECK(p50_tot < 50000ull && p50_lat < 50000ull, "T2: early wake on park_progress under TSan");
#else
    CHECK(p50_tot < 5000ull, "T2: 10 us short_sleep_wfet wakes early (< 5 us) on peer park_progress");
    CHECK(p50_lat < 5000ull, "T2: wake latency after park_progress < 5 us");
#endif
    gate_other();
    CHECK(me->pk_reg == 0 && atomic_load(&g_pk_reg) == 0, "T2: registration cleared after test");
    puts("PASS: T2 SHORT_WFET_CAP_NS == 10000 holds 10 us and wakes early on park_progress()");
}

// ---------------------------------------------------------------------------
// Test 3: word_wait calibrated single-shot timer step across 30 timed-out
//         1 ms evpoll_sleep calls + wake-on-publish check.
// ---------------------------------------------------------------------------
static void test_word_wait_calibrated_timer_and_wake(thr_t *me) {
    setenv("DM_NVN_EVPOLL_WAKE", "1", 1); g_ep_mode = -1;
    CHECK(ep_mode() == 1, "T3: DM_NVN_EVPOLL_WAKE enabled");

    g_ep_over_ns = 60000;
    atomic_store(&g_ev0, 0);

    enum { N_POLLS = 30 };
    uint64_t total_calls = 0, total_ns = 0;
    int collected = 0, attempts = 0;
    while (collected < N_POLLS && attempts < N_POLLS + 10) {
        attempts++;
        gate_other();
        uint32_t v = atomic_load_explicit(&g_ev0, memory_order_acquire);
        dm_evpoll_note((volatile uint32_t *)&g_ev0, v);
        me->ep_how = -1;
        t_wait_calls = 0;
        uint64_t t0 = now_ns();
        gate_sleep(1000000);
        uint64_t dt = now_ns() - t0;
        if (me->ep_how == EP_SLEPT) {
            total_calls += t_wait_calls;
            total_ns += dt;
            collected++;
        }
    }
    double avg_calls = collected ? (double)total_calls / (double)collected : 99.0;
    double avg_ms = collected ? (double)total_ns / (double)collected / 1e6 : 0.0;
    printf("  T3 30 timed-out 1 ms evpoll_sleep calls: collected=%d avg_wait_calls=%.2f avg_elapsed=%.3f ms final_ema=%u ns\n",
           collected, avg_calls, avg_ms, (unsigned)g_ep_over_ns);
    CHECK(collected == N_POLLS, "T3: collected all 30 timed-out evpoll_sleep calls");
#if W41_UNDER_TSAN
    CHECK(avg_calls <= 2.0, "T3: average kernel timer calls <= 2.0 under TSan");
    CHECK(avg_ms >= 0.90 && avg_ms <= 3.0, "T3: average elapsed reasonable under TSan");
#else
    CHECK(avg_calls <= 1.45, "T3: average os_sync_wait_on_address_with_timeout calls <= 1.45");
    CHECK(avg_ms >= 0.95 && avg_ms <= 1.35, "T3: average elapsed time within [0.95 ms, 1.35 ms]");
#endif

    // Wake-on-publish still wakes promptly as EP_WOKEN
    enum { N_PUB = 20 };
    uint64_t w0 = atomic_load(&g_ep_n[EP_WOKEN]);
    uint64_t pub_total_ns = 0;
    int woken_ok = 0;
    for (int i = 0; i < N_PUB; i++) {
        uint32_t ev_cur = (uint32_t)(i * 2);
        atomic_store(&g_ev0, ev_cur);
        gate_other();
        dm_evpoll_note((volatile uint32_t *)&g_ev0, ev_cur);
        me->ep_how = -1;
        int tk = peer_trigger(PEER_EV_PUB, 32, 250000, ev_cur + 1);
        uint64_t t0 = now_ns();
        gate_sleep(1000000);
        uint64_t dt = now_ns() - t0;
        peer_wait(tk);
        pub_total_ns += dt;
        if (me->ep_how == EP_WOKEN) woken_ok++;
    }
    double avg_pub_us = (double)pub_total_ns / (double)N_PUB / 1e3;
    printf("  T3 wake-on-publish (250 us into 1 ms): woken=%d/%d (delta=%llu) avg_elapsed=%.1f us\n",
           woken_ok, N_PUB, (unsigned long long)(atomic_load(&g_ep_n[EP_WOKEN]) - w0), avg_pub_us);
    CHECK(woken_ok >= N_PUB / 2 && atomic_load(&g_ep_n[EP_WOKEN]) > w0,
          "T3: publish wakes evpoll_sleep as EP_WOKEN");
#if !W41_UNDER_TSAN
    CHECK(avg_pub_us < 800.0, "T3: wake-on-publish ends well before 1 ms timeout");
#endif
    puts("PASS: T3 calibrated word_wait cuts timer calls to ~1/poll and wakes promptly on publish");
}

// ---------------------------------------------------------------------------
// Test 4: 2-event same-SVC-epoch poll ring in dm_evpoll_note / evpoll_sleep
// ---------------------------------------------------------------------------
static void test_two_event_poll_ring(thr_t *me) {
    setenv("DM_NVN_EVPOLL_WAKE", "1", 1); g_ep_mode = -1;
    CHECK(ep_mode() == 1, "T4: DM_NVN_EVPOLL_WAKE enabled");

    // 4a: Same SVC epoch dm_evpoll_note(ev0) + dm_evpoll_note(ev1), then ev0 changes before 1 ms sleep
    atomic_store(&g_ev0, 10);
    atomic_store(&g_ev1, 20);
    gate_other();
    dm_evpoll_note((volatile uint32_t *)&g_ev0, 10);
    dm_evpoll_note((volatile uint32_t *)&g_ev1, 20);
    CHECK(me->ep_word == (volatile void *)&g_ev1 && me->ep_val == 20 &&
          me->ep_word2 == (volatile void *)&g_ev0 && me->ep_val2 == 10,
          "T4a: 2-event ring retains prior same-epoch event word and value");

    // Change ev0 (leaving ev1 unchanged) before SleepThread(1 ms)
    atomic_store_explicit(&g_ev0, 11, memory_order_release);
    uint64_t r0 = atomic_load(&g_ep_n[EP_READY]);
    me->ep_how = -1;
    uint64_t t0 = now_ns();
    gate_sleep(1000000);
    uint64_t dt = now_ns() - t0;
    printf("  T4a 2-event ring ev0 changed before 1 ms sleep: how=%d elapsed=%.2f us\n", me->ep_how, dt / 1e3);
    CHECK(me->ep_how == EP_READY && atomic_load(&g_ep_n[EP_READY]) == r0 + 1,
          "T4a: evpoll_sleep returns immediately with EP_READY when ev0 changed");
    CHECK(dt < (W41_UNDER_TSAN ? 1000000ull : 100000ull),
          "T4a: 2-event EP_READY completes in < 100 us instead of sleeping 1 ms");
    CHECK(me->ep_word == NULL && me->ep_word2 == NULL,
          "T4a: both ep_word and ep_word2 consumed once");

    // 4b: Different SVC epochs clear ep_word2
    gate_other();
    dm_evpoll_note((volatile uint32_t *)&g_ev0, 11);
    gate_other();
    dm_evpoll_note((volatile uint32_t *)&g_ev1, 20);
    CHECK(me->ep_word == (volatile void *)&g_ev1 && me->ep_word2 == NULL,
          "T4b: SVC between notes clears ep_word2");

    // 4c: Same word noted twice in one SVC epoch clears ep_word2
    gate_other();
    dm_evpoll_note((volatile uint32_t *)&g_ev0, 11);
    dm_evpoll_note((volatile uint32_t *)&g_ev0, 11);
    CHECK(me->ep_word == (volatile void *)&g_ev0 && me->ep_word2 == NULL,
          "T4c: duplicate note of same word does not populate ep_word2");

    // 4d: dm_syncpoll_note and dm_vihist_note clear ep_word2
    atomic_store(&g_fence_word, 1);
    gate_other();
    dm_evpoll_note((volatile uint32_t *)&g_ev0, 11);
    dm_evpoll_note((volatile uint32_t *)&g_ev1, 20);
    CHECK(me->ep_word2 == (volatile void *)&g_ev0, "T4d: ep_word2 armed before syncpoll_note");
    dm_syncpoll_note((const volatile uint64_t *)&g_fence_word, 10);
    CHECK(me->ep_word2 == NULL, "T4d: dm_syncpoll_note clears ep_word2");

    gate_other();
    dm_evpoll_note((volatile uint32_t *)&g_ev0, 11);
    dm_evpoll_note((volatile uint32_t *)&g_ev1, 20);
    CHECK(me->ep_word2 == (volatile void *)&g_ev0, "T4d: ep_word2 armed before vihist_note");
    dm_vihist_note((const volatile uint64_t *)&g_fence_word, 10);
    CHECK(me->ep_word2 == NULL, "T4d: dm_vihist_note clears ep_word2");

    // 4e: Negative control — neither ev0 nor ev1 changes -> sleeps full 1 ms (EP_SLEPT)
    atomic_store(&g_ev0, 30);
    atomic_store(&g_ev1, 40);
    gate_other();
    dm_evpoll_note((volatile uint32_t *)&g_ev0, 30);
    dm_evpoll_note((volatile uint32_t *)&g_ev1, 40);
    me->ep_how = -1;
    t0 = now_ns();
    gate_sleep(1000000);
    dt = now_ns() - t0;
    CHECK(me->ep_how == EP_SLEPT && dt >= 1000000 - SP_NEAR_NS,
          "T4e: unchanged 2-event ring sleeps full 1 ms (EP_SLEPT)");
    puts("PASS: T4 2-event poll ring returns EP_READY in < 100 us when first polled event signals");
}

int main(void) {
    alarm(120);
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
    svc_thread_main_init();
    pthread_key_create(&g_key18, NULL);
    thr_t *me = thr_self();
    assert(me);

    g_peer_thr = thr_alloc();
    assert(g_peer_thr);
    g_peer_thr->handle = 0x2401;
    g_peer_thr->prio = 32;
    g_peer_thr->core = 0;
    g_peer_thr->mask = 1;
    pthread_cond_init(&g_peer_thr->cv, NULL);
    pthread_cond_init(&g_peer_thr->pcv, NULL);
    g_lock();
    g_peer_thr->all = g_all;
    g_all = g_peer_thr;
    g_unlock();

    pthread_t pt;
    assert(!pthread_create(&pt, NULL, peer_main, NULL));

    test_wfet_channel_isolation_and_sticky_reg(me);
    test_short_wfet_cap_and_early_wake(me);
    test_word_wait_calibrated_timer_and_wake(me);
    test_two_event_poll_ring(me);

    atomic_store_explicit(&g_peer_quit, 1, memory_order_release);
    pthread_join(pt, NULL);
    g_lock();
    thr_free(g_peer_thr);
    g_unlock();

    int c = atomic_load(&g_checks), f = atomic_load(&g_failed);
    printf("t_w41_sched_power_evpoll: %d checks, %d failed\n", c, f);
    return f ? 1 : 0;
}
