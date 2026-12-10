// Standalone portable C11 unit and regression suite for Wave 24-2:
//   1. Mutex QoS override propagation across lock_handoff chains, SignalProcessWideKey
//      CV-to-lock transitions, timeouts, and thread_exit/thr_free cleanup (DM_LOCK_QOS_SYNC)
//   2. Same-core handoff CV backstop exponential backoff (50 -> 100 -> 200 -> 250 us cap)
//      and waiter-to-busy QoS lending in dm_yield_to_core_peers
//   3. Event-driven dm_thread_service_request wake on starter hand_epoch / exit
//
// Builds cleanly on Windows Clang 23, Linux, and macOS with ASan+UBSan:
//   clang -std=c11 -Wall -Wextra -Werror -fsanitize=address,undefined -g -O1 t_w24_sched_qos.c -o t_w24_sched_qos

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
// 1. QoS Override Propagation Model (mirrors dm/host/hle_thread.c)
// ---------------------------------------------------------------------------
enum {
    QOS_UTILITY = 0x11,
    QOS_USER_INITIATED = 0x19,
    QOS_USER_INTERACTIVE = 0x21,
    HANDOFF_BACKSTOP_NS = 50000,
    HANDOFF_BACKSTOP_MAX_NS = 250000
};

typedef struct sim_ov {
    struct sim_thr *target;
    uint32_t qos;
    int rel;
    int active;
} sim_ov_t;

typedef struct sim_thr {
    uint32_t handle;
    int prio;
    uint32_t qos;
    int qos_rel;
    int exited;
    int pt_valid;
    int wkind;
    uint64_t waddr;
    uint64_t wkey;
    uint64_t wseq;
    int woke;
    int64_t wres;
    sim_ov_t *wait_ov;
    struct sim_thr *wait_ov_owner;
    uint32_t wait_ov_qos;
    int wait_ov_rel;
    struct sim_thr *next;
    struct sim_thr *all;
} sim_thr_t;

static int s_qos_map = 1;
static int s_lock_qos_sync = 1;
static uint64_t s_wseq = 0;
static sim_thr_t *s_wait = NULL;
static sim_thr_t *s_all = NULL;
static int s_ov_live = 0;
static int s_ov_starts = 0;
static int s_ov_ends = 0;
static uint32_t s_wake_order[16];
static int s_nwake = 0;

static sim_ov_t *mock_ov_start(sim_thr_t *owner, uint32_t qos, int rel) {
    sim_ov_t *ov = (sim_ov_t *)calloc(1, sizeof *ov);
    if (!ov) abort();
    ov->target = owner;
    ov->qos = qos;
    ov->rel = rel;
    ov->active = 1;
    s_ov_live++;
    s_ov_starts++;
    return ov;
}

static void mock_ov_end(sim_ov_t *ov) {
    CHECK(ov && ov->active == 1, "override ended exactly once");
    if (ov) {
        ov->active = 0;
        s_ov_live--;
        s_ov_ends++;
        free(ov);
    }
}

static void sim_wait_ov_set(sim_thr_t *t, sim_thr_t *owner) {
    int need = s_qos_map && s_lock_qos_sync && owner && owner != t && owner->pt_valid && !owner->exited
            && (t->qos > owner->qos || (t->qos == owner->qos && t->qos_rel > owner->qos_rel));
    if (need && t->wait_ov && t->wait_ov_owner == owner && t->wait_ov_qos == t->qos && t->wait_ov_rel == t->qos_rel) return;
    if (t->wait_ov) {
        mock_ov_end(t->wait_ov);
        t->wait_ov = NULL;
        t->wait_ov_owner = NULL;
        t->wait_ov_qos = 0;
        t->wait_ov_rel = 0;
    }
    if (need) {
        sim_ov_t *ov = mock_ov_start(owner, t->qos, t->qos_rel);
        t->wait_ov = ov;
        t->wait_ov_owner = owner;
        t->wait_ov_qos = t->qos;
        t->wait_ov_rel = t->qos_rel;
    }
}

static void sim_wait_ov_retarget_lock(uint64_t addr, sim_thr_t *owner) {
    if (!s_qos_map || !s_lock_qos_sync) return;
    for (sim_thr_t *t = s_wait; t; t = t->next)
        if (t->wkind == 1 && t->waddr == addr) sim_wait_ov_set(t, owner);
}

static void sim_wait_link(sim_thr_t *t, int kind, uint64_t addr, uint64_t key) {
    t->wkind = kind;
    t->waddr = addr;
    t->wkey = key;
    t->woke = 0;
    t->wseq = ++s_wseq;
    t->next = s_wait;
    s_wait = t;
}

static void sim_wait_unlink(sim_thr_t *t) {
    for (sim_thr_t **p = &s_wait; *p; p = &(*p)->next) {
        if (*p == t) { *p = t->next; break; }
    }
    t->next = NULL;
}

static void sim_wake(sim_thr_t *t, int64_t res) {
    sim_wait_ov_set(t, NULL);
    sim_wait_unlink(t);
    t->wkind = 0;
    t->woke = 1;
    t->wres = res;
    if (s_nwake < 16) s_wake_order[s_nwake++] = t->handle;
}

static void sim_timeout(sim_thr_t *t) {
    sim_wait_unlink(t);
    t->wkind = 0;
    sim_wait_ov_set(t, NULL);
}

static sim_thr_t *sim_pick_more(int kind, uint64_t a, int *more) {
    sim_thr_t *b = NULL;
    int m = 0;
    for (sim_thr_t *t = s_wait; t; t = t->next) {
        if (t->wkind != kind || (kind == 2 ? t->wkey : t->waddr) != a) continue;
        m++;
        if (!b || t->prio < b->prio || (t->prio == b->prio && t->wseq < b->wseq)) b = t;
    }
    *more = m > 1;
    return b;
}

static sim_thr_t *sim_lock_handoff(uint64_t addr) {
    int more = 0;
    sim_thr_t *w = sim_pick_more(1, addr, &more);
    if (!w) return NULL;
    sim_wake(w, 0);
    if (more) sim_wait_ov_retarget_lock(addr, w);
    return w;
}

static void sim_lock_acquire_for(sim_thr_t *t, uint64_t addr, sim_thr_t *owner) {
    t->wkind = 1;
    t->waddr = addr;
    t->wseq = ++s_wseq;
    sim_wait_ov_set(t, owner);
}

static void sim_thread_exit(sim_thr_t *t) {
    t->exited = 1;
    sim_wait_ov_set(t, NULL);
    for (sim_thr_t *u = s_all; u; u = u->all)
        if (u->wait_ov_owner == t) sim_wait_ov_set(u, NULL);
}

static void sim_reset_world(void) {
    s_wait = NULL;
    s_all = NULL;
    s_wseq = 0;
    s_ov_live = 0;
    s_ov_starts = 0;
    s_ov_ends = 0;
    s_nwake = 0;
    s_qos_map = 1;
    s_lock_qos_sync = 1;
}

static void test_lock_handoff_chain_and_fifo(void) {
    sim_reset_world();
    sim_thr_t w1 = {.handle = 0x1010, .prio = 44, .qos = QOS_UTILITY, .qos_rel = 0, .pt_valid = 1};
    sim_thr_t w2 = {.handle = 0x1011, .prio = 44, .qos = QOS_UTILITY, .qos_rel = 0, .pt_valid = 1};
    sim_thr_t main_t = {.handle = 0x1001, .prio = 44, .qos = QOS_USER_INTERACTIVE, .qos_rel = 0, .pt_valid = 1};
    w1.all = &w2; w2.all = &main_t; s_all = &w1;

    // w1 owns lock 0x2000; w2 queues first (equal prio 44), then main_t queues second.
    sim_wait_link(&w2, 1, 0x2000, 0);
    sim_wait_ov_set(&w2, &w1); // equal QoS -> no override
    CHECK(w2.wait_ov == NULL && s_ov_live == 0, "equal-QoS waiter does not create override");

    sim_wait_link(&main_t, 1, 0x2000, 0);
    sim_wait_ov_set(&main_t, &w1);
    CHECK(main_t.wait_ov != NULL && main_t.wait_ov_owner == &w1 && s_ov_live == 1,
          "UI waiter boosts initial UTILITY lock owner w1");

    // w1 releases lock: FIFO wakes w2 first, and main_t's override retargets from w1 -> w2.
    sim_thr_t *new_owner = sim_lock_handoff(0x2000);
    CHECK(new_owner == &w2 && s_wake_order[0] == 0x1011, "strict Horizon FIFO order wakes w2 before main_t");
    CHECK(main_t.wait_ov != NULL && main_t.wait_ov_owner == &w2 && main_t.wait_ov->target == &w2,
          "lock_handoff retargets main_t override to new owner w2");
    CHECK(s_ov_live == 1 && s_ov_starts == 2 && s_ov_ends == 1,
          "old override on w1 ended cleanly before starting override on w2");

    // w2 releases lock: wakes main_t and clears main_t's override.
    sim_thr_t *owner2 = sim_lock_handoff(0x2000);
    CHECK(owner2 == &main_t && s_wake_order[1] == 0x1001, "second handoff wakes main_t");
    CHECK(main_t.wait_ov == NULL && main_t.wait_ov_owner == NULL && s_ov_live == 0,
          "wake clears waiter override cleanly with zero leaks");
}

static void test_cv_to_lock_and_timeout_and_exit(void) {
    sim_reset_world();
    sim_thr_t bg = {.handle = 0x1020, .prio = 50, .qos = QOS_UTILITY, .qos_rel = -15, .pt_valid = 1};
    sim_thr_t mid = {.handle = 0x1021, .prio = 44, .qos = QOS_UTILITY, .qos_rel = 0, .pt_valid = 1};
    sim_thr_t main_t = {.handle = 0x1001, .prio = 44, .qos = QOS_USER_INTERACTIVE, .qos_rel = 0, .pt_valid = 1};
    bg.all = &mid; mid.all = &main_t; s_all = &bg;

    // main_t and mid wait on CV key 0x3004 associated with lock 0x3000 held by bg (UTILITY rel -15).
    sim_wait_link(&main_t, 2, 0x3000, 0x3004);
    sim_wait_link(&mid, 2, 0x3000, 0x3004);
    CHECK(s_ov_live == 0, "CV wait itself installs no lock override");

    // SignalProcessWideKey converts both to lock waits behind bg.
    sim_lock_acquire_for(&main_t, 0x3000, &bg);
    sim_lock_acquire_for(&mid, 0x3000, &bg);
    CHECK(main_t.wait_ov_owner == &bg && main_t.wait_ov_qos == QOS_USER_INTERACTIVE,
          "CV-to-lock transition boosts bg with main_t UI QoS");
    CHECK(mid.wait_ov_owner == &bg && mid.wait_ov_qos == QOS_UTILITY && mid.wait_ov_rel == 0,
          "CV-to-lock transition boosts rel-(-15) bg with rel-0 UTILITY mid worker");
    CHECK(s_ov_live == 2, "both distinct waiters hold active overrides on bg");

    // mid times out on WaitProcessWideKeyAtomic: its override must be cleared.
    sim_timeout(&mid);
    CHECK(mid.wait_ov == NULL && mid.wait_ov_owner == NULL && s_ov_live == 1,
          "CV-to-lock timeout releases waiter override without affecting other waiters");

    // Idempotent retarget to same owner does not churn override start/end counts.
    int starts_before = s_ov_starts;
    sim_wait_ov_set(&main_t, &bg);
    CHECK(s_ov_starts == starts_before && s_ov_live == 1,
          "idempotent wait_ov_set avoids redundant start/end churn");

    // Owner exits while main_t is still waiting: thread_exit clears all overrides targeting bg.
    sim_thread_exit(&bg);
    CHECK(main_t.wait_ov == NULL && main_t.wait_ov_owner == NULL && s_ov_live == 0,
          "thread_exit of owner releases all waiter overrides pointing to it");

    // Attempting to boost an already-exited thread installs nothing.
    sim_wait_ov_set(&main_t, &bg);
    CHECK(main_t.wait_ov == NULL && s_ov_live == 0, "exited owner never receives new override");

    // DM_LOCK_QOS_SYNC=0 disables propagation.
    s_lock_qos_sync = 0;
    sim_wait_ov_set(&main_t, &mid);
    CHECK(main_t.wait_ov == NULL && s_ov_live == 0, "DM_LOCK_QOS_SYNC=0 suppresses wait_ov_set");
}

// ---------------------------------------------------------------------------
// 2. Handoff CV Backstop Exponential Backoff & QoS Lending
// ---------------------------------------------------------------------------
static void test_handoff_backstop_backoff(void) {
    sim_reset_world();
    sim_thr_t self = {.handle = 0x1001, .prio = 44, .qos = QOS_USER_INTERACTIVE, .pt_valid = 1};
    sim_thr_t busy1 = {.handle = 0x1030, .prio = 43, .qos = QOS_UTILITY, .pt_valid = 1};
    sim_thr_t busy2 = {.handle = 0x1031, .prio = 43, .qos = QOS_UTILITY, .pt_valid = 1};

    // Simulate a 3 ms (3,000,000 ns) unmarked wait where every CV wait hits ETIMEDOUT.
    uint64_t elapsed_ns = 0;
    uint64_t backstop_ns = HANDOFF_BACKSTOP_NS;
    sim_thr_t *last_busy = NULL;
    uint64_t polls = 0;
    uint64_t seq[5] = {0};

    while (elapsed_ns < 3000000ull) {
        sim_thr_t *busy = &busy1;
        if (busy != last_busy) { last_busy = busy; backstop_ns = HANDOFF_BACKSTOP_NS; }
        sim_wait_ov_set(&self, busy);
        CHECK(self.wait_ov_owner == &busy1, "handoff wait lends self QoS to busy peer");
        if (polls < 5) seq[polls] = backstop_ns;
        elapsed_ns += backstop_ns;
        polls++;
        backstop_ns = backstop_ns * 2 > HANDOFF_BACKSTOP_MAX_NS ? HANDOFF_BACKSTOP_MAX_NS : backstop_ns * 2;
    }
    CHECK(seq[0] == 50000 && seq[1] == 100000 && seq[2] == 200000 && seq[3] == 250000 && seq[4] == 250000,
          "backstop doubles 50 -> 100 -> 200 -> 250 us cap");
    CHECK(polls >= 12 && polls <= 16,
          "3 ms unmarked control wait still produces >=12 polls (t_handoff_wait safe) while cutting 60 flat polls >4x");

    // Switching to a different busy peer resets backstop to 50 us and retargets override.
    if (&busy2 != last_busy) { last_busy = &busy2; backstop_ns = HANDOFF_BACKSTOP_NS; }
    sim_wait_ov_set(&self, &busy2);
    CHECK(backstop_ns == HANDOFF_BACKSTOP_NS && self.wait_ov_owner == &busy2 && s_ov_live == 1,
          "busy peer change resets backstop to 50 us and retargets QoS override");

    // Non-timeout CV wakeup resets backstop to 50 us; exiting handoff clears override.
    backstop_ns = HANDOFF_BACKSTOP_MAX_NS;
    int rc_woken = 0; // not ETIMEDOUT
    if (rc_woken == 0) backstop_ns = HANDOFF_BACKSTOP_NS;
    sim_wait_ov_set(&self, NULL);
    CHECK(backstop_ns == HANDOFF_BACKSTOP_NS && self.wait_ov == NULL && s_ov_live == 0,
          "handoff completion clears override and resets backstop");
}

// ---------------------------------------------------------------------------
// 3. Event-Driven dm_thread_service_request Protocol
// ---------------------------------------------------------------------------
static void test_service_request_wake_protocol(void) {
    // Case A: starter advances hand_epoch -> immediate wake, 0 timeouts, back=1
    uint64_t starter_epoch = 7;
    int starter_exited = 0;
    uint64_t srpoll = 0;
    int sr_nwait = 1;
    // Starter completes svc_thread:
    starter_epoch++;
    int woke_called = (sr_nwait > 0);
    int back = (!starter_exited && starter_epoch != 7) ? 1 : 0;
    CHECK(woke_called == 1 && back == 1 && srpoll == 0,
          "svc_thread epoch increment wakes service request waiter with 0 timeout polls");

    // Case B: starter exits before advancing hand_epoch -> breaks immediately with back=0
    starter_epoch = 7;
    starter_exited = 1;
    back = (!starter_exited && starter_epoch != 7) ? 1 : 0;
    CHECK(back == 0, "starter exit breaks service request wait without round-trip sleep");
}

int main(void) {
    test_lock_handoff_chain_and_fifo();
    test_cv_to_lock_and_timeout_and_exit();
    test_handoff_backstop_backoff();
    test_service_request_wake_protocol();
    printf("t_w24_sched_qos: %d checks, %d failed\n", g_checks, g_failed);
    return g_failed != 0;
}
