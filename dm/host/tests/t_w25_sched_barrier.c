// Track 2 / Wave 25 scheduler unit test against real dm/host/hle_thread.c:
//   1. Monotonic QOS_CLASS_UTILITY relative priority tiering (prio 44->0 .. >=52->-15)
//   2. Stall-triggered lockless barrier rescue (DM_BARRIER_RESCUE=1 trigger, cap=2,
//      target filtering, exit compaction, ystorm_close release, =0 disable)
//   3. Transitive mutex QoS override propagation (A(UI) -> B(UT 0) -> C(UT -15))
//   4. 64-entry WaitForAddress / WaitProcessWideKeyAtomic producer-hint QoS boost & cleanup
//   5. Foreground (prio <= 47) vs background (prio >= 48) park_progress() channel isolation
//   6. Low-priority UTILITY single-step sleep_precise() and UI/IN late-sleep split
#include "../dm.h"
#include <assert.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include "../hle_thread.c"

static int g_checks, g_failed;
#define CHECK(cond, msg) do { \
    g_checks++; \
    if (!(cond)) { g_failed++; fprintf(stderr, "FAIL: %s (line %d)\n", (msg), __LINE__); } \
} while (0)

static _Atomic int g_worker_stop;
static _Atomic int g_worker_ready;

static void *idle_worker_fn(void *arg) {
    thr_t *t = (thr_t *)arg;
    pthread_setspecific(g_keythr, t);
    g_lock();
    t->pt = pthread_self();
    t->started = 1;
    t->entered = 1;
    qos_apply(t);
    g_unlock();
    atomic_fetch_add(&g_worker_ready, 1);
    while (!atomic_load_explicit(&g_worker_stop, memory_order_acquire)) usleep(1000);
    return NULL;
}

static thr_t *spawn_dummy_worker(uint32_t handle, int prio, int sleeping, pthread_t *pt_out) {
    thr_t *t = thr_alloc();
    assert(t);
    t->handle = handle;
    t->prio = prio;
    t->core = 0;
    t->mask = 1;
    t->sleeping = sleeping;
    pthread_cond_init(&t->cv, NULL);
    pthread_cond_init(&t->pcv, NULL);
    g_lock();
    t->all = g_all;
    g_all = t;
    g_unlock();
    int before = atomic_load(&g_worker_ready);
    assert(!pthread_create(pt_out, NULL, idle_worker_fn, t));
    while (atomic_load(&g_worker_ready) == before) usleep(200);
    return t;
}

static void test_monotonic_rel_qos(void) {
    CHECK(prio_qos_rel(40, QOS_CLASS_UTILITY) == 0, "prio <= 44 UTILITY rel 0");
    CHECK(prio_qos_rel(44, QOS_CLASS_UTILITY) == 0, "prio 44 UTILITY rel 0");
    CHECK(prio_qos_rel(45, QOS_CLASS_UTILITY) == -2, "prio 45 UTILITY rel -2");
    CHECK(prio_qos_rel(46, QOS_CLASS_UTILITY) == -4, "prio 46 UTILITY rel -4");
    CHECK(prio_qos_rel(47, QOS_CLASS_UTILITY) == -6, "prio 47 UTILITY rel -6");
    CHECK(prio_qos_rel(48, QOS_CLASS_UTILITY) == -8, "prio 48 UTILITY rel -8");
    CHECK(prio_qos_rel(49, QOS_CLASS_UTILITY) == -10, "prio 49 UTILITY rel -10");
    CHECK(prio_qos_rel(50, QOS_CLASS_UTILITY) == -12, "prio 50 UTILITY rel -12");
    CHECK(prio_qos_rel(51, QOS_CLASS_UTILITY) == -14, "prio 51 UTILITY rel -14");
    CHECK(prio_qos_rel(52, QOS_CLASS_UTILITY) == QOS_MIN_RELATIVE_PRIORITY, "prio 52 UTILITY rel min (-15)");
    CHECK(prio_qos_rel(63, QOS_CLASS_UTILITY) == QOS_MIN_RELATIVE_PRIORITY, "prio 63 UTILITY rel min (-15)");
    CHECK(prio_qos_rel(50, QOS_CLASS_USER_INTERACTIVE) == 0, "non-UTILITY rel always 0");
    CHECK(prio_qos_rel(50, QOS_CLASS_USER_INITIATED) == 0, "USER_INITIATED rel always 0");
}

static void test_barrier_rescue(void) {
    thr_t *me = pthread_getspecific(g_keythr);
    assert(me);
    g_lock();
    me->prio = 44;
    atomic_store_explicit(&me->display_qos, 1, memory_order_relaxed);
    qos_apply(me);
    g_unlock();
    CHECK(me->qos == (uint32_t)QOS_CLASS_USER_INTERACTIVE, "main thread is USER_INTERACTIVE");

    atomic_store(&g_worker_stop, 0);
    pthread_t pt[5];
    thr_t *w44_a = spawn_dummy_worker(0x2101, 44, 0, &pt[0]);
    thr_t *w44_b = spawn_dummy_worker(0x2102, 44, 0, &pt[1]);
    thr_t *w44_c = spawn_dummy_worker(0x2103, 44, 0, &pt[2]);
    thr_t *w47   = spawn_dummy_worker(0x2104, 47, 0, &pt[3]);
    thr_t *w44_s = spawn_dummy_worker(0x2105, 44, 1, &pt[4]);

    CHECK(w44_a->qos == (uint32_t)QOS_CLASS_UTILITY && w44_a->qos_rel == 0, "w44_a is UTILITY rel 0");
    CHECK(w47->qos == (uint32_t)QOS_CLASS_UTILITY && w47->qos_rel == -6, "w47 is UTILITY rel -6");

    // Below threshold (1 ms < 1.5 ms): no rescue
    uint64_t now = now_ns();
    me->ys_t0 = now - 1000000ull;
    uint64_t r0 = atomic_load(&g_br_rescues);
    barrier_rescue_try(me, now);
    CHECK(atomic_load(&me->br_n) == 0 && atomic_load(&g_br_rescues) == r0, "no rescue below 1.5 ms threshold");

    // Above threshold (2 ms >= 1.5 ms): rescues up to 2 runnable prio-44 UTILITY peers
    me->ys_t0 = now - 2000000ull;
    barrier_rescue_try(me, now);
    CHECK(atomic_load(&me->br_n) == 2, "rescued exactly BARRIER_RESCUE_MAX (2) peers");
    CHECK(atomic_load(&g_br_rescues) == r0 + 2, "g_br_rescues incremented by 2");
    for (int i = 0; i < 2; i++) {
        thr_t *tgt = me->br_target[i];
        CHECK(tgt != NULL && tgt != w47 && tgt != w44_s && tgt->prio == 44, "rescued target is runnable prio-44 peer");
        CHECK(tgt == w44_a || tgt == w44_b || tgt == w44_c, "rescued target is one of the 3 runnable p44 workers");
    }

    // Target exit compacts rescued list cleanly
    thr_t *first_tgt = me->br_target[0];
    g_lock();
    barrier_rescue_drop_target_locked(first_tgt);
    g_unlock();
    CHECK(atomic_load(&me->br_n) == 1 && me->br_target[0] != first_tgt && me->br_target[1] == NULL, "target drop compacts br_target");

    // ystorm_close releases remaining override
    me->ys_n = 1;
    ystorm_close(me);
    CHECK(atomic_load(&me->br_n) == 0 && me->br_ov[0] == NULL && me->br_target[0] == NULL, "ystorm_close releases all rescue overrides");

    // DM_BARRIER_RESCUE=0 disables rescue
    g_barrier_rescue = 0;
    barrier_rescue_try(me, now);
    CHECK(atomic_load(&me->br_n) == 0, "DM_BARRIER_RESCUE=0 suppresses rescue");
    g_barrier_rescue = 1;

    // Transitive mutex boost: A(me=UI) -> B(w44_a=UT 0) -> C(w47=UT -6)
    g_lock();
    w44_a->wkind = 1;
    wait_ov_set(w44_a, w47);
    CHECK(w44_a->wait_ov != NULL && w44_a->wait_ov_owner == w47 && w44_a->wait_ov_qos == (uint32_t)QOS_CLASS_UTILITY && w44_a->wait_ov_rel == 0,
          "B(UT 0) boosts C(UT -6) to UT 0");
    wait_ov_set(me, w44_a);
    CHECK(me->wait_ov != NULL && me->wait_ov_owner == w44_a && me->wait_ov_qos == (uint32_t)QOS_CLASS_USER_INTERACTIVE,
          "A(UI) boosts B(UT 0) to UI");
    CHECK(w44_a->wait_ov != NULL && w44_a->wait_ov_owner == w47 && w44_a->wait_ov_qos == (uint32_t)QOS_CLASS_USER_INTERACTIVE,
          "transitive propagation upgrades B->C override to UI");
    wait_ov_set(w44_a, NULL);
    wait_ov_set(me, NULL);
    w44_a->wkind = 0;
    CHECK(w44_a->wait_ov == NULL && me->wait_ov == NULL, "transitive overrides released cleanly");

    // Producer-hint boost on WaitForAddress / CV
    uint64_t fake_addr = 0x10004000ull;
    prod_hint_record(fake_addr, w47);
    prod_hint_boost(me, fake_addr, 5000000ll);
    CHECK(me->wait_ov != NULL && me->wait_ov_owner == w47 && me->wait_ov_qos == (uint32_t)QOS_CLASS_USER_INITIATED && me->wait_ov_rel == 0,
          "producer hint boosts runnable UTILITY signaller to USER_INITIATED");
    wait_ov_set(me, NULL);
    // Sleeping producer is not boosted
    prod_hint_record(fake_addr + 8, w44_s);
    prod_hint_boost(me, fake_addr + 8, 5000000ll);
    CHECK(me->wait_ov == NULL, "producer hint skips sleeping signaller");
    // Drop clears entries
    prod_hint_drop(w47);
    prod_hint_boost(me, fake_addr, 5000000ll);
    CHECK(me->wait_ov == NULL, "prod_hint_drop clears signaller entry");
    g_unlock();

    atomic_store_explicit(&g_worker_stop, 1, memory_order_release);
    for (int i = 0; i < 5; i++) pthread_join(pt[i], NULL);
    g_lock();
    thr_free(w44_a); thr_free(w44_b); thr_free(w44_c); thr_free(w47); thr_free(w44_s);
    g_unlock();
}

static void test_park_fg_bg_split(void) {
    thr_t *me = pthread_getspecific(g_keythr);
    assert(me);
    setenv("DM_YIELD_PARK", "1", 1);
    g_pk_mode = -1;
    CHECK(park_mode() == 1, "park_mode enabled");

    thr_t *bg = thr_alloc();
    assert(bg);
    bg->handle = 0x2201;
    bg->prio = 50;
    me->prio = 44;

    park_reg(me, 1);
    CHECK(me->pk_reg == 1 && me->pk_bg == 0 && atomic_load(&g_pk_reg) == 1 && atomic_load(&g_pk_bg_reg) == 0,
          "fg thread registers on g_pk_reg");

    // Background thread calling park_progress() must NOT move g_pk_word
    uint32_t fg0 = atomic_load(&g_pk_word);
    pthread_setspecific(g_keythr, bg);
    park_progress();
    CHECK(atomic_load(&g_pk_word) == fg0, "bg prio 50 park_progress does not bump fg g_pk_word");

    // Register bg thread on bg channel; fg progress wakes BOTH, bg progress wakes ONLY bg
    park_reg(bg, 1);
    CHECK(bg->pk_reg == 1 && bg->pk_bg == 1 && atomic_load(&g_pk_bg_reg) == 1, "bg thread registers on g_pk_bg_reg");

    uint32_t bg0 = atomic_load(&g_pk_bg_word);
    park_progress();   // currently bg thread
    CHECK(atomic_load(&g_pk_word) == fg0, "bg progress leaves fg word untouched");
    CHECK(atomic_load(&g_pk_bg_word) == bg0 + 1, "bg progress bumps bg word");

    pthread_setspecific(g_keythr, me);
    park_progress();   // currently fg thread
    CHECK(atomic_load(&g_pk_word) == fg0 + 1, "fg progress bumps fg word");
    CHECK(atomic_load(&g_pk_bg_word) == bg0 + 2, "fg progress also bumps bg word");

    // Priority crossing 47<->48 while registered still unregisters cleanly from original channel
    bg->prio = 44;
    park_reg(bg, 0);
    park_reg(me, 0);
    CHECK(atomic_load(&g_pk_reg) == 0 && atomic_load(&g_pk_bg_reg) == 0, "unregistration balanced after prio change");
    free(bg);
}

static void *low_ut_sleep_worker(void *arg) {
    thr_t *t = (thr_t *)arg;
    pthread_setspecific(g_keythr, t);
    g_lock();
    t->pt = pthread_self();
    t->started = 1;
    qos_apply(t);
    g_unlock();
    uint64_t s0 = atomic_load(&g_sp_steps);
    uint64_t hi0 = atomic_load(&g_sp_late_hi);
    sleep_precise(now_ns() + 2000000ull);   // 2 ms sleep at UTILITY rel -6
    uint64_t ds = atomic_load(&g_sp_steps) - s0;
    uint64_t dhi = atomic_load(&g_sp_late_hi) - hi0;
    CHECK(ds == 1, "low-prio UTILITY sleep_precise takes single nanosleep step");
    CHECK(dhi == 0, "low-prio UTILITY late sleep does not increment g_sp_late_hi");
    return NULL;
}

static void test_utility_sleep_precise(void) {
    thr_t *w = thr_alloc();
    assert(w);
    w->handle = 0x2301;
    w->prio = 47;   // UTILITY rel -6 under edges 43,43
    pthread_cond_init(&w->cv, NULL);
    pthread_cond_init(&w->pcv, NULL);
    g_lock();
    w->all = g_all;
    g_all = w;
    g_unlock();
    pthread_t pt;
    assert(!pthread_create(&pt, NULL, low_ut_sleep_worker, w));
    pthread_join(pt, NULL);
    g_lock();
    thr_free(w);
    g_unlock();
}

int main(void) {
    alarm(30);
    setenv("DM_QOS_MAP", "1", 1);
    setenv("DM_QOS_EDGES", "43,43", 1);
    setenv("DM_BARRIER_RESCUE", "1", 1);
    setenv("DM_LOCK_QOS_SYNC", "1", 1);
    svc_thread_main_init();

    test_monotonic_rel_qos();
    test_barrier_rescue();
    test_park_fg_bg_split();
    test_utility_sleep_precise();

    printf("t_w25_sched_barrier: %d checks, %d failed\n", g_checks, g_failed);
    return g_failed ? 1 : 0;
}
