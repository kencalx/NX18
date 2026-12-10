// Standalone portable C11 unit and regression suite for Wave 18-1:
//   1. Progress-armed bounded WFET on pre-park !moved barrier spins & short_sleep_wfet (dm/host/hle_thread.c)
//   2. 2-P-core USER_INTERACTIVE overcrowding relief via DM_QOS_UI_CAP (dm/host/hle_thread.c)
//   3. Frame workgroup dm_frame_wg_begin ordered after mtl_snap_acquire_wait() (dm/gfx/nvn/hle_nvn.c)
//   4. No backoff penalty on NVN_DRS_DOWN_CLOCK for prompt P-core recovery (dm/gfx/nvn/nvn_drs_gpu.h)
//
// Builds cleanly on Windows Clang 23, Linux, and macOS with ASan+UBSan (and TSan on POSIX):
//   clang -std=c11 -Wall -Wextra -Werror -fsanitize=address,undefined -g -O1 t_w18_power_and_sched.c -o t_w18_power_and_sched

#ifdef _WIN32
#ifndef _CRT_SECURE_NO_WARNINGS
#define _CRT_SECURE_NO_WARNINGS
#endif
#else
#define _POSIX_C_SOURCE 200809L
#include <pthread.h>
#include <sched.h>
#endif

#if defined(__clang__)
#pragma clang diagnostic push
#if __has_warning("-Wformat-truncation")
#pragma clang diagnostic ignored "-Wformat-truncation"
#endif
#elif defined(__GNUC__)
#pragma GCC diagnostic push
#pragma GCC diagnostic ignored "-Wformat-truncation"
#endif
#include "../../gfx/nvn/nvn_drs_gpu.h"
#if defined(__clang__)
#pragma clang diagnostic pop
#elif defined(__GNUC__)
#pragma GCC diagnostic pop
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

// ---------------------------------------------------------------------------
// 1. Progress-armed WFET for short_sleep_wfet and pre-park !moved barrier spins
//    (mirrors dm/host/hle_thread.c)
// ---------------------------------------------------------------------------
enum {
    SIM_SHORT_WFET_MIN_NS = 1000,
    SIM_SHORT_WFET_CAP_NS = 2000,
    SIM_BARRIER_WFET_NS = 1500
};

typedef struct {
    uint64_t ys_n;
    uint64_t nsched;
    int pk_reg;
} sim_yield_thr_t;

static _Atomic int s_pk_mode = 1;
static _Atomic uint32_t s_pk_word = 0;
static _Atomic int s_pk_reg = 0;
static _Atomic int s_pk_sleep = 0;
static _Atomic uint64_t s_pk_wakes = 0;
static _Atomic uint64_t s_short_wfet_n = 0;
static _Atomic uint64_t s_barrier_wfet_n = 0;
static int s_wfet_hw_on = 1;
static int s_yield_wfet_env = 1;
static uint64_t s_last_wfet_ns = 0;
static int s_wfet_reg_seen = 0;
static int s_wfet_woke_by_progress = 0;
static int s_sched_yield_calls = 0;
static void (*s_wfet_hook)(void) = NULL;

static void sim_park_progress(void) {
    if (atomic_load_explicit(&s_pk_mode, memory_order_relaxed) <= 0) return;
    atomic_thread_fence(memory_order_seq_cst);
    if (!atomic_load_explicit(&s_pk_reg, memory_order_relaxed)) return;
    atomic_fetch_add(&s_pk_word, 1);
    if (atomic_load(&s_pk_sleep)) {
        atomic_fetch_add_explicit(&s_pk_wakes, 1, memory_order_relaxed);
    }
}

static int sim_wfet_wait_progress_ns(uint64_t wait_ns) {
    if (!s_wfet_hw_on) return 0;
    if (!wait_ns) return 0;
    atomic_fetch_add_explicit(&s_pk_reg, 1, memory_order_seq_cst);
    uint32_t snap = atomic_load_explicit(&s_pk_word, memory_order_acquire);
    s_last_wfet_ns = wait_ns;
    s_wfet_reg_seen = atomic_load_explicit(&s_pk_reg, memory_order_acquire);
    if (s_wfet_hook) s_wfet_hook();
    uint32_t after = atomic_load_explicit(&s_pk_word, memory_order_acquire);
    s_wfet_woke_by_progress = (after != snap);
    atomic_fetch_sub_explicit(&s_pk_reg, 1, memory_order_relaxed);
    return 1;
}

static void sim_short_sleep_wfet(sim_yield_thr_t *me, int64_t short_ns) {
    if (short_ns < SIM_SHORT_WFET_MIN_NS || !me || me->ys_n < 2 || !s_yield_wfet_env) return;
    uint64_t wait_ns = (uint64_t)short_ns < SIM_SHORT_WFET_CAP_NS ? (uint64_t)short_ns : SIM_SHORT_WFET_CAP_NS;
    if (sim_wfet_wait_progress_ns(wait_ns)) atomic_fetch_add_explicit(&s_short_wfet_n, 1, memory_order_relaxed);
}

static int sim_barrier_spin_wfet(sim_yield_thr_t *me) {
    if (!me || me->ys_n < 3 || !s_yield_wfet_env) return 0;
    if (!sim_wfet_wait_progress_ns(SIM_BARRIER_WFET_NS)) return 0;
    atomic_fetch_add_explicit(&s_barrier_wfet_n, 1, memory_order_relaxed);
    return 1;
}

static void sim_unmoved_prepark_yield(sim_yield_thr_t *me) {
    me->ys_n++;
    if (!sim_barrier_spin_wfet(me)) {
        me->nsched++;
        s_sched_yield_calls++;
    }
}

static void hook_fire_progress(void) {
    sim_park_progress();
}

static void test_wfet_progress_and_barrier(void) {
    atomic_store(&s_pk_mode, 1);
    atomic_store(&s_pk_word, 10);
    atomic_store(&s_pk_reg, 0);
    atomic_store(&s_pk_sleep, 0);
    atomic_store(&s_pk_wakes, 0);
    atomic_store(&s_short_wfet_n, 0);
    atomic_store(&s_barrier_wfet_n, 0);
    s_wfet_hw_on = 1;
    s_yield_wfet_env = 1;
    s_sched_yield_calls = 0;
    s_wfet_hook = NULL;

    // 1. Without WFET active and pk_reg == 0, park_progress() is a no-op
    sim_park_progress();
    CHECK(atomic_load(&s_pk_word) == 10, "park_progress skips g_pk_word bump when g_pk_reg == 0");

    // 2. Inside wfet_wait_progress_ns, g_pk_reg is temporarily 1 so park_progress() bumps g_pk_word
    //    and wakes WFET immediately, without touching me->pk_reg or g_pk_sleep (0 kernel wakes).
    s_wfet_hook = hook_fire_progress;
    CHECK(sim_wfet_wait_progress_ns(1500) == 1, "wfet_wait_progress_ns succeeds on FEAT_WFxT");
    CHECK(s_wfet_reg_seen == 1, "g_pk_reg was armed (== 1) inside WFET window");
    CHECK(s_wfet_woke_by_progress == 1, "park_progress bumped g_pk_word to wake WFET early");
    CHECK(atomic_load(&s_pk_word) == 11, "g_pk_word incremented by park_progress during WFET");
    CHECK(atomic_load(&s_pk_reg) == 0, "g_pk_reg restored cleanly to 0 after WFET returns");
    CHECK(atomic_load(&s_pk_sleep) == 0 && atomic_load(&s_pk_wakes) == 0,
          "g_pk_sleep stays 0 so no os_sync_wake_by_address_all syscall fires");

    // 3. Zero ticks / no FEAT_WFxT returns 0 without touching g_pk_reg
    CHECK(sim_wfet_wait_progress_ns(0) == 0 && atomic_load(&s_pk_reg) == 0,
          "wfet_wait_progress_ns(0) returns 0 cleanly");
    s_wfet_hw_on = 0;
    CHECK(sim_wfet_wait_progress_ns(1500) == 0 && atomic_load(&s_pk_reg) == 0,
          "wfet_wait_progress_ns returns 0 when dm_spin_wfet() is off");
    s_wfet_hw_on = 1;

    // 4. short_sleep_wfet gates and cap
    sim_yield_thr_t mt = {0};
    mt.ys_n = 1;
    sim_short_sleep_wfet(&mt, 1500);
    CHECK(atomic_load(&s_short_wfet_n) == 0, "short_sleep_wfet skips when ys_n < 2");
    mt.ys_n = 2;
    sim_short_sleep_wfet(&mt, 500);
    CHECK(atomic_load(&s_short_wfet_n) == 0, "short_sleep_wfet skips when short_ns < 1000");
    sim_short_sleep_wfet(&mt, 1500);
    CHECK(atomic_load(&s_short_wfet_n) == 1 && s_last_wfet_ns == 1500,
          "short_sleep_wfet waits exact short_ns within 1000..2000 ns");
    sim_short_sleep_wfet(&mt, 15000);
    CHECK(atomic_load(&s_short_wfet_n) == 2 && s_last_wfet_ns == 2000,
          "short_sleep_wfet caps wait at 2000 ns");
    CHECK(mt.pk_reg == 0 && atomic_load(&s_pk_reg) == 0 && atomic_load(&s_pk_sleep) == 0,
          "short_sleep_wfet never touches me->pk_reg or g_pk_sleep");

    // 5. Pre-park !moved barrier spins: ys_n <= 2 uses sched_yield(); ys_n >= 3 uses barrier_spin_wfet(1500)
    sim_yield_thr_t bt = {0};
    sim_unmoved_prepark_yield(&bt);   // ys_n == 1
    sim_unmoved_prepark_yield(&bt);   // ys_n == 2
    CHECK(bt.nsched == 2 && s_sched_yield_calls == 2 && atomic_load(&s_barrier_wfet_n) == 0,
          "first two !moved yields run sched_yield() for immediate handoff");
    sim_unmoved_prepark_yield(&bt);   // ys_n == 3
    sim_unmoved_prepark_yield(&bt);   // ys_n == 4
    CHECK(bt.nsched == 2 && s_sched_yield_calls == 2 && atomic_load(&s_barrier_wfet_n) == 2,
          "ys_n >= 3 pre-park !moved yields switch to barrier_spin_wfet instead of sched_yield");
    CHECK(s_last_wfet_ns == SIM_BARRIER_WFET_NS && bt.pk_reg == 0 && atomic_load(&s_pk_reg) == 0,
          "barrier_spin_wfet waits 1500 ns and leaves me->pk_reg and g_pk_reg intact");

    // 6. DM_YIELD_WFET=0 A/B fallback cleanly reverts to sched_yield()
    s_yield_wfet_env = 0;
    sim_unmoved_prepark_yield(&bt);   // ys_n == 5
    CHECK(bt.nsched == 3 && s_sched_yield_calls == 3 && atomic_load(&s_barrier_wfet_n) == 2,
          "DM_YIELD_WFET=0 restores sched_yield() fallback on ys_n >= 3");
    sim_short_sleep_wfet(&mt, 2000);
    CHECK(atomic_load(&s_short_wfet_n) == 2, "DM_YIELD_WFET=0 disables short_sleep_wfet");

    // 7. Non-FEAT_WFxT CPU fallback
    s_yield_wfet_env = 1;
    s_wfet_hw_on = 0;
    sim_unmoved_prepark_yield(&bt);   // ys_n == 6
    CHECK(bt.nsched == 4 && s_sched_yield_calls == 4 && atomic_load(&s_barrier_wfet_n) == 2,
          "non-FEAT_WFxT CPU falls back to sched_yield() on ys_n >= 3");
    s_wfet_hook = NULL;
    s_wfet_hw_on = 1;
}

// ---------------------------------------------------------------------------
// 2. 2-P-core E-core worker QoS tiering + optional DM_QOS_UI_CAP
//    (mirrors dm/host/hle_thread.c qos_ui_cap_parse / prio_qos_rel / qos_apply / thread_exit)
// ---------------------------------------------------------------------------
enum {
    SIM_QOS_UNSPEC = 0x00u,
    SIM_QOS_UT = 0x11u,
    SIM_QOS_IN = 0x19u,
    SIM_QOS_UI = 0x21u,
    SIM_QOS_MID_REL = -7,
    SIM_QOS_MIN_REL = -15
};

typedef struct {
    int prio;
    _Atomic int display_qos;
    uint32_t qos;
    int qos_rel;
    uint8_t ui_slot;
} sim_qos_thr_t;

static int s_qos_map = 1;
static int s_qos_e1 = 43;
static int s_qos_e2 = 43;
static int s_qos_ui_cap = 0;
static _Atomic int s_ui_p44_n = 0;

static int sim_qos_ui_cap_parse(const char *e) {
    if (!e || !*e) return 0;
    char *end = NULL;
    long v = strtol(e, &end, 10);
    if (end == e || *end != '\0' || v < 0 || v > 64) return 0;
    return (int)v;
}

static uint32_t sim_prio_qos(int prio) {
    if (!s_qos_map) return SIM_QOS_UI;
    return prio <= s_qos_e1 ? SIM_QOS_UI : prio <= s_qos_e2 ? SIM_QOS_IN : SIM_QOS_UT;
}

static int sim_prio_qos_rel(int prio, uint32_t q) {
    if (q != SIM_QOS_UT || prio < 48) return 0;
    return prio < 50 ? SIM_QOS_MID_REL : SIM_QOS_MIN_REL;
}

static void sim_qos_ui_slot_release(sim_qos_thr_t *t) {
    if (t->ui_slot) {
        t->ui_slot = 0;
        atomic_fetch_sub_explicit(&s_ui_p44_n, 1, memory_order_relaxed);
    }
}

static void sim_qos_apply(sim_qos_thr_t *t) {
    uint32_t q;
    int cap_prio = s_qos_e1 >= 44 ? s_qos_e1 : 44;
    if (!s_qos_map) {
        sim_qos_ui_slot_release(t);
        q = SIM_QOS_UI;
    } else if (atomic_load_explicit(&t->display_qos, memory_order_relaxed)) {
        sim_qos_ui_slot_release(t);
        q = SIM_QOS_UI;
    } else if (s_qos_ui_cap > 0 && t->prio == cap_prio) {
        if (t->ui_slot) {
            q = SIM_QOS_UI;
        } else {
            int cur = atomic_load_explicit(&s_ui_p44_n, memory_order_relaxed);
            while (cur < s_qos_ui_cap) {
                if (atomic_compare_exchange_weak_explicit(&s_ui_p44_n, &cur, cur + 1, memory_order_relaxed, memory_order_relaxed)) {
                    t->ui_slot = 1;
                    break;
                }
            }
            q = t->ui_slot ? SIM_QOS_UI : SIM_QOS_UT;
        }
    } else {
        sim_qos_ui_slot_release(t);
        q = sim_prio_qos(t->prio);
    }
    t->qos = q;
    t->qos_rel = sim_prio_qos_rel(t->prio, q);
}

static int sim_needs_pi_boost(const sim_qos_thr_t *waiter, const sim_qos_thr_t *owner) {
    return s_qos_map && (waiter->qos > owner->qos || (waiter->qos == owner->qos && waiter->qos_rel > owner->qos_rel));
}

static void sim_thread_exit_qos(sim_qos_thr_t *t) {
    sim_qos_ui_slot_release(t);
}

static void test_qos_ui_cap(void) {
    // 1. Parser checks (default is 0 on both iOS and Mac; explicit 1..64 accepted)
    CHECK(sim_qos_ui_cap_parse(NULL) == 0, "default without DM_QOS_UI_CAP is 0");
    CHECK(sim_qos_ui_cap_parse("") == 0, "empty DM_QOS_UI_CAP is 0");
    CHECK(sim_qos_ui_cap_parse("0") == 0, "DM_QOS_UI_CAP=0 disables cap");
    CHECK(sim_qos_ui_cap_parse("4") == 4, "explicit DM_QOS_UI_CAP=4 accepted");
    CHECK(sim_qos_ui_cap_parse("64") == 64, "DM_QOS_UI_CAP=64 upper bound accepted");
    CHECK(sim_qos_ui_cap_parse("-1") == 0, "negative DM_QOS_UI_CAP rejected -> 0");
    CHECK(sim_qos_ui_cap_parse("65") == 0, "DM_QOS_UI_CAP > 64 rejected -> 0");
    CHECK(sim_qos_ui_cap_parse("6x") == 0, "trailing junk rejected -> 0");
    CHECK(sim_qos_ui_cap_parse("abc") == 0, "non-numeric rejected -> 0");

    // 2. W19 iOS default (edges 43,43, cap=0): E-core worker placement + rel-prio tiering + PI boost
    s_qos_map = 1; s_qos_e1 = 43; s_qos_e2 = 43; s_qos_ui_cap = 0;
    atomic_store(&s_ui_p44_n, 0);

    sim_qos_thr_t main_t = {.prio = 44};
    atomic_store(&main_t.display_qos, 1);
    sim_qos_apply(&main_t);
    CHECK(main_t.qos == SIM_QOS_UI && main_t.qos_rel == 0 && main_t.ui_slot == 0,
          "iOS default: main thread (display_qos=1) stays UI rel 0 on P-cores");

    sim_qos_thr_t audio_t = {.prio = 32};
    sim_qos_thr_t hi_t = {.prio = 43};
    sim_qos_apply(&audio_t);
    sim_qos_apply(&hi_t);
    CHECK(audio_t.qos == SIM_QOS_UI && audio_t.qos_rel == 0 && hi_t.qos == SIM_QOS_UI && hi_t.qos_rel == 0,
          "iOS default: audio/high-prio (<= 43) stay UI rel 0 on P-cores");

    sim_qos_thr_t frame_w = {.prio = 44};
    sim_qos_thr_t mid_w = {.prio = 47};
    sim_qos_thr_t bg_res = {.prio = 48};
    sim_qos_thr_t bg_res49 = {.prio = 49};
    sim_qos_thr_t bg_load50 = {.prio = 50};
    sim_qos_thr_t bg_load = {.prio = 55};
    sim_qos_apply(&frame_w);
    sim_qos_apply(&mid_w);
    sim_qos_apply(&bg_res);
    sim_qos_apply(&bg_res49);
    sim_qos_apply(&bg_load50);
    sim_qos_apply(&bg_load);
    CHECK(frame_w.qos == SIM_QOS_UT && frame_w.qos_rel == 0,
          "iOS default: prio 44 intra-frame worker runs UT rel 0 on E-cores");
    CHECK(mid_w.qos == SIM_QOS_UT && mid_w.qos_rel == 0,
          "iOS default: prio 47 worker runs UT rel 0 on E-cores");
    CHECK(bg_res.qos == SIM_QOS_UT && bg_res.qos_rel == SIM_QOS_MID_REL,
          "iOS default: prio 48 Resource Control runs UT rel -7 on E-cores");
    CHECK(bg_res49.qos == SIM_QOS_UT && bg_res49.qos_rel == SIM_QOS_MID_REL,
          "iOS default: prio 49 streaming worker runs UT rel -7 on E-cores");
    CHECK(bg_load50.qos == SIM_QOS_UT && bg_load50.qos_rel == SIM_QOS_MIN_REL,
          "iOS default: prio 50 deep background worker runs UT rel -15 on E-cores");
    CHECK(bg_load.qos == SIM_QOS_UT && bg_load.qos_rel == SIM_QOS_MIN_REL,
          "iOS default: prio 55 OptimizeChangeBanc runs UT rel -15 on E-cores");
    CHECK(sim_needs_pi_boost(&frame_w, &bg_res) && !sim_needs_pi_boost(&bg_res, &frame_w),
          "PI boost elevates UT rel -7 streaming owner when UT rel 0 frame worker waits");
    CHECK(sim_needs_pi_boost(&bg_res, &bg_load) && !sim_needs_pi_boost(&bg_load, &bg_res),
          "PI boost elevates UT rel -15 deep loader when UT rel -7 streaming worker waits");
    CHECK(sim_needs_pi_boost(&frame_w, &bg_load) && !sim_needs_pi_boost(&bg_load, &frame_w),
          "PI boost elevates UT rel -15 background owner when UT rel 0 frame worker waits");
    CHECK(sim_needs_pi_boost(&main_t, &frame_w) && !sim_needs_pi_boost(&frame_w, &main_t),
          "PI boost elevates UT frame worker owner when UI main thread waits");

    // 3. Explicit DM_QOS_UI_CAP=6 override (under 43,43): first 6 claim UI, overflow goes to UT (E-cores, NOT IN)
    s_qos_map = 1; s_qos_e1 = 43; s_qos_e2 = 43; s_qos_ui_cap = 6;
    atomic_store(&s_ui_p44_n, 0);

    sim_qos_apply(&main_t);
    CHECK(main_t.qos == SIM_QOS_UI && main_t.ui_slot == 0 && atomic_load(&s_ui_p44_n) == 0,
          "main thread (display_qos=1) gets UI without consuming a p44 slot");
    sim_qos_apply(&audio_t);
    sim_qos_apply(&hi_t);
    CHECK(audio_t.qos == SIM_QOS_UI && audio_t.ui_slot == 0 && hi_t.qos == SIM_QOS_UI && hi_t.ui_slot == 0 && atomic_load(&s_ui_p44_n) == 0,
          "audio/high-prio (<= 43) threads get UI without consuming a p44 slot");

    // Spawn 14 prio-44 workers
    sim_qos_thr_t w[14];
    memset(w, 0, sizeof w);
    for (int i = 0; i < 14; i++) {
        w[i].prio = 44;
        sim_qos_apply(&w[i]);
    }
    int n_ui = 0, n_ut = 0, n_slot = 0;
    for (int i = 0; i < 14; i++) {
        if (w[i].qos == SIM_QOS_UI) n_ui++;
        if (w[i].qos == SIM_QOS_UT && w[i].qos_rel == 0) n_ut++;
        if (w[i].ui_slot) n_slot++;
    }
    CHECK(n_ui == 6 && n_ut == 8 && n_slot == 6 && atomic_load(&s_ui_p44_n) == 6,
          "first 6 prio-44 workers claim UI slots; remaining 8 overflow to UTILITY rel 0 (E-cores)");

    // Re-applying qos_apply to an existing slot holder is idempotent
    sim_qos_apply(&w[0]);
    CHECK(w[0].qos == SIM_QOS_UI && w[0].ui_slot == 1 && atomic_load(&s_ui_p44_n) == 6,
          "re-applying qos_apply to slot holder does not double-count");

    // Promoting slot holder w[1] to display_qos releases its p44 slot, allowing w[6] to claim it
    atomic_store(&w[1].display_qos, 1);
    sim_qos_apply(&w[1]);
    CHECK(w[1].qos == SIM_QOS_UI && w[1].ui_slot == 0 && atomic_load(&s_ui_p44_n) == 5,
          "display_qos promotion releases p44 slot while keeping UI");
    sim_qos_apply(&w[6]);
    CHECK(w[6].qos == SIM_QOS_UI && w[6].ui_slot == 1 && atomic_load(&s_ui_p44_n) == 6,
          "overflow worker w[6] claims slot freed by display promotion");

    // Priority change away from 44 (both higher 43 and lower 48) releases slot
    w[2].prio = 43;
    sim_qos_apply(&w[2]);
    CHECK(w[2].qos == SIM_QOS_UI && w[2].qos_rel == 0 && w[2].ui_slot == 0 && atomic_load(&s_ui_p44_n) == 5,
          "raising prio to 43 releases p44 slot while keeping UI");
    w[3].prio = 48;
    sim_qos_apply(&w[3]);
    CHECK(w[3].qos == SIM_QOS_UT && w[3].qos_rel == SIM_QOS_MID_REL && w[3].ui_slot == 0 && atomic_load(&s_ui_p44_n) == 4,
          "lowering prio to 48 releases p44 slot and drops to UTILITY rel -7");

    // Thread exit releases slot cleanly and is idempotent
    sim_thread_exit_qos(&w[4]);
    CHECK(w[4].ui_slot == 0 && atomic_load(&s_ui_p44_n) == 3, "thread_exit releases p44 slot");
    sim_thread_exit_qos(&w[4]);
    CHECK(atomic_load(&s_ui_p44_n) == 3, "second slot release on same thread is a no-op");

    // Release remaining slots cleanly
    sim_thread_exit_qos(&w[0]);
    sim_thread_exit_qos(&w[5]);
    sim_thread_exit_qos(&w[6]);
    CHECK(atomic_load(&s_ui_p44_n) == 0, "all p44 slots returned to 0 after exits");

    // Explicit DM_QOS_EDGES=44,47 with cap=0 restores classic UI for prio 44
    s_qos_e1 = 44; s_qos_e2 = 47; s_qos_ui_cap = 0;
    for (int i = 0; i < 4; i++) {
        sim_qos_thr_t u = {.prio = 44};
        sim_qos_apply(&u);
        CHECK(u.qos == SIM_QOS_UI && u.ui_slot == 0, "explicit edges 44,47 with cap=0 gives prio-44 UI without slots");
    }
    CHECK(atomic_load(&s_ui_p44_n) == 0, "uncapped mode keeps g_ui_p44_n == 0");

    // DM_QOS_MAP=0 releases any held slot and forces UI rel 0
    s_qos_e1 = 43; s_qos_e2 = 43; s_qos_ui_cap = 6;
    sim_qos_thr_t m0 = {.prio = 44};
    sim_qos_apply(&m0);
    CHECK(m0.ui_slot == 1 && atomic_load(&s_ui_p44_n) == 1, "slot acquired before map disable");
    s_qos_map = 0;
    sim_qos_apply(&m0);
    CHECK(m0.qos == SIM_QOS_UI && m0.qos_rel == 0 && m0.ui_slot == 0 && atomic_load(&s_ui_p44_n) == 0,
          "DM_QOS_MAP=0 releases ui_slot and sets UI rel 0");
}

// ---------------------------------------------------------------------------
// 3. acq_pace dm_frame_wg_begin ordered AFTER mtl_snap_acquire_wait()
//    (mirrors dm/gfx/nvn/hle_nvn.c acq_pace)
// ---------------------------------------------------------------------------
enum {
    EVT_WG_END = 1,
    EVT_LINK_WAIT = 2,
    EVT_SNAP_WAIT = 3,
    EVT_WG_BEGIN = 4
};

static int s_evts[16];
static int s_nevt = 0;
static uint64_t s_wg_frame = UINT64_MAX;
static uint64_t s_frame = 0;
static uint64_t s_wg_longer = 0;
static uint64_t s_wg_last_period = 0;

static void evt_push(int e) {
    if (s_nevt < 16) s_evts[s_nevt++] = e;
}

static uint64_t sim_acq_pace(int det, int wg_on, uint64_t period, uint64_t rtp, uint64_t rtp_own,
                             uint64_t link_wait_ns, uint64_t snap_wait_ns) {
    uint64_t pace_ns = 0;
    int wgb = 0;
    if (!det) {
        wgb = wg_on && s_frame != s_wg_frame;
        if (wgb) {
            s_wg_frame = s_frame;
            evt_push(EVT_WG_END);
        }
        evt_push(EVT_LINK_WAIT);
        pace_ns = link_wait_ns;
    }
    evt_push(EVT_SNAP_WAIT);
    pace_ns += snap_wait_ns;
    if (!det && wgb) {
        if (rtp_own > rtp) s_wg_longer++;
        s_wg_last_period = rtp ? rtp : period ? period : 16666667ull;
        evt_push(EVT_WG_BEGIN);
    }
    return pace_ns;
}

static void test_acq_pace_wg_order(void) {
    s_wg_frame = UINT64_MAX;
    s_frame = 1;
    s_wg_longer = 0;
    s_wg_last_period = 0;
    s_nevt = 0;

    // 1. Real-time frame: WG_END -> LINK_WAIT -> SNAP_WAIT -> WG_BEGIN
    uint64_t p = sim_acq_pace(0, 1, 16666667ull, 16666666ull, 33333333ull, 4000000ull, 2500000ull);
    CHECK(p == 6500000ull, "pace_ns sums display link wait + mtl_snap_acquire_wait");
    CHECK(s_nevt == 4 && s_evts[0] == EVT_WG_END && s_evts[1] == EVT_LINK_WAIT &&
          s_evts[2] == EVT_SNAP_WAIT && s_evts[3] == EVT_WG_BEGIN,
          "dm_frame_wg_begin runs strictly AFTER mtl_snap_acquire_wait()");
    CHECK(s_wg_last_period == 16666666ull && s_wg_longer == 1,
          "dm_frame_wg_begin uses rtp and counts g_wg_longer when rtp_own > rtp");

    // 2. Second acquire in same frame: no WG_END or WG_BEGIN, still waits on snap ring
    s_nevt = 0;
    p = sim_acq_pace(0, 1, 16666667ull, 16666666ull, 33333333ull, 1000000ull, 500000ull);
    CHECK(p == 1500000ull && s_nevt == 2 && s_evts[0] == EVT_LINK_WAIT && s_evts[1] == EVT_SNAP_WAIT,
          "duplicate acquire on same frame skips WG_END/WG_BEGIN");
    CHECK(s_wg_longer == 1, "duplicate acquire on same frame does not double-bump g_wg_longer");

    // 3. Next frame with rtp == 0 falls back to period, then 16666667 ns
    s_frame = 2;
    s_nevt = 0;
    (void)sim_acq_pace(0, 1, 33333333ull, 0, 0, 0, 1000000ull);
    CHECK(s_nevt == 4 && s_evts[2] == EVT_SNAP_WAIT && s_evts[3] == EVT_WG_BEGIN && s_wg_last_period == 33333333ull,
          "rtp == 0 falls back to present_period after snap wait");
    s_frame = 3;
    s_nevt = 0;
    (void)sim_acq_pace(0, 1, 0, 0, 0, 0, 0);
    CHECK(s_wg_last_period == 16666667ull, "rtp == 0 && period == 0 falls back to 16666667 ns");

    // 4. Deterministic clock mode never invokes WG_END or WG_BEGIN
    s_frame = 4;
    s_nevt = 0;
    p = sim_acq_pace(1, 1, 16666667ull, 16666666ull, 33333333ull, 0, 750000ull);
    CHECK(p == 750000ull && s_nevt == 1 && s_evts[0] == EVT_SNAP_WAIT,
          "detclock mode calls mtl_snap_acquire_wait() without WG_END or WG_BEGIN");
}

// ---------------------------------------------------------------------------
// 4. Real nvn_drs_gpu.h: no backoff penalty on NVN_DRS_DOWN_CLOCK
// ---------------------------------------------------------------------------
static void test_drs_gpu_clock_recovery(void) {
    const uint64_t WIN = NVN_DRS_WIN_NS;
    // 1. Two NVN_DRS_DOWN_CLOCK steps (0 -> 1 -> 2) during 1.44 GHz dips keep backoff[0..1] == 0
    {
        nvn_drs_gpu c;
        nvn_drs_gpu_init(&c, 75);
        uint64_t t = 1000000000ull;
        CHECK(nvn_drs_gpu_window(&c, t, 0.55, 4.75, 0, 10, NULL, 0) == NVN_DRS_NONE,
              "DRS peak clock primed at 4.75 GHz");
        int s1 = 0;
        for (int i = 0; i < 8 && !s1; i++) {
            t += WIN;
            if (nvn_drs_gpu_window(&c, t, 0.60, 1.44, c.floor, 10, NULL, 0) == NVN_DRS_DOWN_CLOCK) s1 = 1;
        }
        CHECK(s1 && c.floor == 1 && c.backoff[0] == 0 && c.trip_at[0] == 0,
              "first NVN_DRS_DOWN_CLOCK steps 0 -> 1 with backoff[0] == 0");
        for (int i = 0; i < 4; i++) {
            t += WIN;
            nvn_drs_gpu_window(&c, t, 0.65, 3.57, c.floor, 10, NULL, 0);
        }
        int s2 = 0;
        for (int i = 0; i < 12 && !s2; i++) {
            t += WIN;
            if (nvn_drs_gpu_window(&c, t, 0.60, 1.44, c.floor, 10, NULL, 0) == NVN_DRS_DOWN_CLOCK) s2 = 1;
        }
        CHECK(s2 && c.floor == 2 && c.backoff[0] == 0 && c.backoff[1] == 0 && c.trip_at[0] == 0 && c.trip_at[1] == 0,
              "second NVN_DRS_DOWN_CLOCK steps 1 -> 2 with backoff[0..1] == 0 and trip_at[0..1] == 0");
        uint64_t t_rec = t, t_up1 = 0, t_up2 = 0;
        for (int i = 0; i < 32 && c.floor > 0; i++) {
            t += WIN;
            if (nvn_drs_gpu_window(&c, t, 0.50, 3.57, c.floor, 10, NULL, 0) == NVN_DRS_UP) {
                if (!t_up1) t_up1 = t;
                else if (!t_up2) t_up2 = t;
            }
        }
        CHECK(c.floor == 0 && t_up1 > t_rec && t_up2 > t_up1 &&
              (t_up1 - t_rec) <= 4500000000ull && (t_up2 - t_up1) <= 4500000000ull,
              "DRS steps 2 -> 1 -> 0 promptly (<= 4.5 s per step) after 3.57 GHz / 50% recovery");
    }

    // 2. Repeated 1.44 GHz dip at level 0 within 60 s recovers to floor == 0 within 4.5 s (no 10-60 s backoff)
    {
        nvn_drs_gpu c;
        nvn_drs_gpu_init(&c, 75);
        uint64_t t = 1000000000ull;
        nvn_drs_gpu_window(&c, t, 0.55, 4.75, 0, 10, NULL, 0);
        for (int cyc = 0; cyc < 2; cyc++) {
            int down = 0;
            for (int i = 0; i < 16 && !down; i++) {
                t += WIN;
                if (nvn_drs_gpu_window(&c, t, 0.60, 1.44, c.floor, 10, NULL, 0) == NVN_DRS_DOWN_CLOCK) down = 1;
            }
            CHECK(down && c.floor == 1 && c.backoff[0] == 0,
                  "repeated clock-floor dip keeps backoff[0] == 0");
            uint64_t t_rec = t;
            for (int i = 0; i < 20 && c.floor > 0; i++) {
                t += WIN;
                nvn_drs_gpu_window(&c, t, 0.50, 3.57, c.floor, 10, NULL, 0);
            }
            CHECK(c.floor == 0 && (t - t_rec) <= 4500000000ull,
                  "repeated clock-floor recovery reaches floor == 0 within 4.5 s");
        }
    }

    // 3. Negative control: NVN_DRS_DOWN_BUSY keeps 5 s -> 10 s backoff
    {
        nvn_drs_gpu c;
        nvn_drs_gpu_init(&c, 75);
        uint64_t t = 1000000000ull;
        nvn_drs_gpu_window(&c, t, 0.55, 4.75, 0, 10, NULL, 0);
        int d1 = 0;
        for (int i = 0; i < 8 && !d1; i++) {
            t += WIN;
            if (nvn_drs_gpu_window(&c, t, 0.90, 4.75, c.floor, 10, NULL, 0) == NVN_DRS_DOWN_BUSY) d1 = 1;
        }
        CHECK(d1 && c.backoff[0] == NVN_DRS_BACKOFF0 && c.trip_at[0] == t,
              "NVN_DRS_DOWN_BUSY still trips 5 s backoff[0]");
    }

    // 4. W19-2: 2-step clock-floor probe escalation breaks CLPC hysteresis at level 2 without no-gain revert,
    //    and a pure CPU cap still reverts cleanly all the way back to chk_origin (0).
    {
        nvn_drs_gpu c;
        nvn_drs_gpu_init(&c, 75);
        uint64_t t = 1000000000ull;
        nvn_drs_gpu_window(&c, t, 0.55, 4.75, 0, 10, NULL, 0);
        int steps = 0, undos = 0, reached_l2 = 0, freed_at_l2 = 0;
        for (int i = 0; i < 60; i++) {
            t += WIN;
            // Level 1 does NOT break CLPC hysteresis; level 2 breaks it 3 windows after arrival
            if (c.floor == 2) reached_l2++;
            double pclk = (reached_l2 >= 4) ? 2.80 : 1.44;
            int k = nvn_drs_gpu_window(&c, t, 0.60, pclk, c.floor, 10, NULL, 0);
            if (k == NVN_DRS_DOWN_CLOCK) steps++;
            if (k == NVN_DRS_UNDO) undos++;
            if (reached_l2 >= 4 && c.chk_level == -1) { freed_at_l2 = 1; break; }
        }
        CHECK(steps == 2 && undos == 0 && c.floor == 2 && freed_at_l2,
              "W19-2: 1-level stall escalates 0 -> 1 -> 2 and stands once level 2 frees CLPC");

        // Pure CPU cap: escalates 0 -> 1 -> 2, still pinned after 12 windows -> reverts 2 -> 0 in one UNDO
        nvn_drs_gpu d;
        nvn_drs_gpu_init(&d, 75);
        t = 1000000000ull;
        nvn_drs_gpu_window(&d, t, 0.55, 4.75, 0, 10, NULL, 0);
        int d_steps = 0, d_undos = 0, d_hi = 0;
        for (int i = 0; i < 40; i++) {
            t += WIN;
            int k = nvn_drs_gpu_window(&d, t, 0.60, 1.44, d.floor, 10, NULL, 0);
            if (k == NVN_DRS_DOWN_CLOCK) d_steps++;
            if (k == NVN_DRS_UNDO) d_undos++;
            if (d.floor > d_hi) d_hi = d.floor;
        }
        CHECK(d_steps == 2 && d_undos == 1 && d_hi == 2 && d.floor == 0 && d.clock_steps == 0,
              "W19-2: pure CPU cap probes 0 -> 1 -> 2 then reverts cleanly to 0 with nogain hold");

        // Idle GPU during level-1 check (cbpm < 50%) does NOT escalate to level 2
        nvn_drs_gpu e;
        nvn_drs_gpu_init(&e, 75);
        t = 1000000000ull;
        nvn_drs_gpu_window(&e, t, 0.55, 4.75, 0, 10, NULL, 0);
        int e_steps = 0, e_undos = 0;
        for (int i = 0; i < 30; i++) {
            t += WIN;
            double busy = (e.floor == 0) ? 0.60 : 0.20;   // GPU goes idle once at level 1
            int k = nvn_drs_gpu_window(&e, t, busy, 1.44, e.floor, 10, NULL, 0);
            if (k == NVN_DRS_DOWN_CLOCK) e_steps++;
            if (k == NVN_DRS_UNDO) e_undos++;
        }
        CHECK(e_steps == 1 && e_undos == 1 && e.floor == 0,
              "W19-2: idle GPU during level-1 check reverts to 0 without escalating to level 2");
    }
}

// ---------------------------------------------------------------------------
// 5. POSIX concurrency stress (Linux/macOS TSan + ASan/UBSan)
// ---------------------------------------------------------------------------
#ifndef _WIN32
static pthread_mutex_t s_con_g = PTHREAD_MUTEX_INITIALIZER;

static void *w18_con_worker(void *arg) {
    int id = (int)(uintptr_t)arg;
    sim_qos_thr_t t = {.prio = 44};
    for (int i = 0; i < 200; i++) {
        pthread_mutex_lock(&s_con_g);
        if ((i & 7) == 0 && (id & 3) == 0) t.prio = 48;
        else t.prio = 44;
        sim_qos_apply(&t);
        pthread_mutex_unlock(&s_con_g);
        if ((id & 1) == 0) {
            atomic_fetch_add_explicit(&s_pk_reg, 1, memory_order_seq_cst);
            (void)atomic_load_explicit(&s_pk_word, memory_order_acquire);
            atomic_fetch_sub_explicit(&s_pk_reg, 1, memory_order_relaxed);
        } else {
            sim_park_progress();
        }
        if ((i & 15) == 0) sched_yield();
    }
    pthread_mutex_lock(&s_con_g);
    sim_thread_exit_qos(&t);
    pthread_mutex_unlock(&s_con_g);
    return NULL;
}

static void test_concurrency_posix(void) {
    s_qos_map = 1; s_qos_e1 = 44; s_qos_e2 = 47; s_qos_ui_cap = 6;
    atomic_store(&s_ui_p44_n, 0);
    atomic_store(&s_pk_mode, 1);
    atomic_store(&s_pk_reg, 0);
    atomic_store(&s_pk_sleep, 0);
    pthread_t th[12];
    for (int i = 0; i < 12; i++) CHECK(pthread_create(&th[i], NULL, w18_con_worker, (void *)(uintptr_t)i) == 0, "spawn W18 worker");
    for (int i = 0; i < 12; i++) CHECK(pthread_join(th[i], NULL) == 0, "join W18 worker");
    CHECK(atomic_load(&s_ui_p44_n) == 0, "concurrent claim/release leaves g_ui_p44_n == 0");
    CHECK(atomic_load(&s_pk_reg) == 0 && atomic_load(&s_pk_sleep) == 0,
          "concurrent WFET arm/disarm leaves g_pk_reg == 0 and g_pk_sleep == 0");
}
#endif

int main(void) {
    test_wfet_progress_and_barrier();
    test_qos_ui_cap();
    test_acq_pace_wg_order();
    test_drs_gpu_clock_recovery();
#ifndef _WIN32
    test_concurrency_posix();
#endif
    printf("t_w18_power_and_sched: %d checks, %d failed\n", g_checks, g_failed);
    return g_failed != 0;
}
