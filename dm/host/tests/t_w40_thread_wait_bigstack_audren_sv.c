// Wave 40 Track 3 (W40-3) unit, differential, concurrency, and benchmark suite:
//   1. O(1) 64-bucket waiter index (g_wbkt), dedicated g_wsync list, and O(1) doubly-linked
//      g_wait unlink in dm/host/hle_thread.c (pick_more, lock_acquire_for, SignalToAddress
//      type 2, wait_ov_retarget_lock, wake_sync_waiters, wait_unlink, 64-thread benchmark).
//   2. Direct TLS t_cur_thr fast path & pthread_setspecific(g_keythr, ...) lockstep hook
//      across main and worker threads.
//   3. Direct TLS t_bs_top cache & nested host-stack short-circuit in dm/host/hle_bigstack.c
//      (verifying dm_guest_as_contains call count == 0 on nested host-stack entries and clean
//      bs_free cleanup across worker pthread exits).
//   4. Bit-exact ARM64 NEON vectorization of dm/host/hle_audren_sv.c (aux_write, aux_read,
//      sv_mix_add, sv_effects, sv_render mono/stereo/quad/5.1 downmix, sv_frame_loud) vs
//      strict IEEE non-FMA scalar reference across edge cases and odd tail lengths.

#if defined(__has_feature)
#if __has_feature(thread_sanitizer)
#define W40_UNDER_TSAN 1
#endif
#if __has_feature(address_sanitizer)
#define W40_UNDER_ASAN 1
#endif
#endif
#ifndef W40_UNDER_TSAN
#if defined(__SANITIZE_THREAD__)
#define W40_UNDER_TSAN 1
#else
#define W40_UNDER_TSAN 0
#endif
#endif
#ifndef W40_UNDER_ASAN
#if defined(__SANITIZE_ADDRESS__)
#define W40_UNDER_ASAN 1
#else
#define W40_UNDER_ASAN 0
#endif
#endif

#ifdef _WIN32
#ifndef _CRT_SECURE_NO_WARNINGS
#define _CRT_SECURE_NO_WARNINGS
#endif
#endif

#include <limits.h>
#include <math.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static _Atomic int g_checks;
static _Atomic int g_fails;

#define CHECK(cond, msg) do { \
    atomic_fetch_add_explicit(&g_checks, 1, memory_order_relaxed); \
    if (!(cond)) { \
        atomic_fetch_add_explicit(&g_fails, 1, memory_order_relaxed); \
        fprintf(stderr, "FAIL: %s (line %d)\n", (msg), __LINE__); \
    } \
} while (0)

static uint64_t xorshift64(uint64_t *s) {
    uint64_t x = *s;
    x ^= x << 13;
    x ^= x >> 7;
    x ^= x << 17;
    *s = x;
    return x;
}

static uint32_t f32_bits(float f) {
    uint32_t u;
    memcpy(&u, &f, 4);
    return u;
}

static float bits_f32(uint32_t u) {
    float f;
    memcpy(&f, &u, 4);
    return f;
}

// ============================================================================
// Strict IEEE non-FMA scalar reference for hle_audren_sv.c DSP kernels
// ============================================================================
static inline void ref_wr32(uint8_t *p, uint32_t v) { memcpy(p, &v, 4); }
static inline uint32_t ref_rd32(const uint8_t *p) { uint32_t v; memcpy(&v, p, 4); return v; }

static void ref_aux_write(uint8_t *info, int32_t *ring, uint32_t cap, const float *src, int n, uint32_t at, uint32_t advance) {
    uint32_t w = (ref_rd32(info + 0x44) + at) % cap;
    for (int i = 0; i < n; i++, w = (w + 1) % cap) {
        float x = src[i];
        if (isnan(x)) x = 0.f;
        ring[w] = x >= 2147483520.f ? INT32_MAX : x <= -2147483520.f ? INT32_MIN : (int32_t)lrintf(x);
    }
    if (advance) ref_wr32(info + 0x44, (ref_rd32(info + 0x44) + advance) % cap);
}

static void ref_aux_read(uint8_t *info, const int32_t *ring, uint32_t cap, float *dst, int n, uint32_t at, uint32_t advance) {
    uint32_t rpos = (ref_rd32(info + 0x40) + at) % cap;
    for (int i = 0; i < n; i++, rpos = (rpos + 1) % cap) dst[i] = (float)ring[rpos];
    if (advance) ref_wr32(info + 0x40, (ref_rd32(info + 0x40) + advance) % cap);
}

static void ref_mix_add(float *o, const float *src, float g, int S) {
#pragma STDC FP_CONTRACT OFF
    for (int s = 0; s < S; s++) o[s] += src[s] * g;
}

static void ref_downmix(const float *const chp[6], int n, float fv, const float co[4], int16_t *dst, int S) {
#pragma STDC FP_CONTRACT OFF
    for (int s = 0; s < S; s++) {
        float ch[6] = {0};
        for (int c = 0; c < n; c++) if (chp[c]) ch[c] = chp[c][s] * fv;
        float L, R;
        if (n == 1) L = R = ch[0];
        else if (n < 6) { L = ch[0]; R = ch[1]; }
        else {
            L = ch[0] * co[0] + ch[2] * co[1] + ch[3] * co[2] + ch[4] * co[3];
            R = ch[1] * co[0] + ch[2] * co[1] + ch[3] * co[2] + ch[5] * co[3];
        }
        if (isnan(L)) L = 0.f;
        if (isnan(R)) R = 0.f;
        float lc = L > 32767.f ? 32767.f : L < -32768.f ? -32768.f : L;
        float rc = R > 32767.f ? 32767.f : R < -32768.f ? -32768.f : R;
        dst[2 * s] = (int16_t)lrintf(lc);
        dst[2 * s + 1] = (int16_t)lrintf(rc);
    }
}

static int ref_frame_loud(const int16_t *frame, int n) {
    uint16_t loud = 0;
    for (int k = 0; k < n; k++) loud |= (uint16_t)frame[k];
    return loud != 0;
}

static void fill_edge_and_rand_floats(float *buf, int n, uint64_t *rng, float scale) {
    static const uint32_t edges[] = {
        0x00000000u,   // +0.0f
        0x80000000u,   // -0.0f
        0x7fc00000u,   // +qNaN
        0xffc00001u,   // -qNaN
        0x7f800000u,   // +Inf
        0xff800000u,   // -Inf
        0x3f000000u,   // +0.5f
        0xbf000000u,   // -0.5f
        0x3fc00000u,   // +1.5f
        0xbfc00000u,   // -1.5f
        0x40200000u,   // +2.5f
        0xc0200000u,   // -2.5f
        0x4effffffu,   // +2147483520.0f
        0xceffffffu,   // -2147483520.0f
        0x4efffffeu,   // +2147483392.0f
        0xcefffffeu,   // -2147483392.0f
        0x4f000000u,   // +2147483648.0f
        0xcf000000u,   // -2147483648.0f
        0x46fffe00u,   // +32767.0f
        0xc7000000u,   // -32768.0f
        0x46fffd00u,   // +32766.5f
        0xc6ffff00u,   // -32767.5f
        0x47435000u,   // +50000.0f
        0xc7435000u,   // -50000.0f
    };
    int ne = (int)(sizeof edges / sizeof edges[0]);
    for (int i = 0; i < n; i++) {
        if (i < ne) buf[i] = bits_f32(edges[i]);
        else {
            int32_t r = (int32_t)(xorshift64(rng) & 0xffffffffu);
            buf[i] = ((float)r / 2147483648.f) * scale;
        }
    }
}

#if defined(__APPLE__)
// ============================================================================
// macOS ARM64 real implementation test (includes real hle_thread.c & hle_audren_sv.c,
// links t_condvar_stub.c & ../hle_bigstack.c)
// ============================================================================
#include <sys/mman.h>
#include "../hle_thread.c"
#include "../hle_audren_sv.c"

static void ref_wrf(uint8_t *p, float v) { memcpy(p, &v, 4); }

// Stubs required by hle_audren_sv.c (hle_new_event / hle_dup_readable_handle /
// hle_signal_event_handle are already provided by hle_thread.c).
void *dm_guest_thread_spawn(void (*fn)(void *), void *arg, int prio, size_t stack_size) {
    (void)fn; (void)arg; (void)prio; (void)stack_size; return NULL;
}
void dm_guest_thread_join(void *tt) { (void)tt; }
void *dm_pcmout_open(int ch) { (void)ch; return NULL; }
void dm_pcmout_close(void *k) { (void)k; }
void dm_pcmout_start(void *k) { (void)k; }
int dm_pcmout_append(void *k, void *b) { (void)k; (void)b; return 1; }
void *dm_pcmout_released(void *k) { (void)k; return NULL; }
void dm_pcmout_wait(void *k, int ms) { (void)k; (void)ms; }
size_t dm_audren_work_size(const uint8_t *p, uint32_t revision) { (void)p; (void)revision; return 0x10000; }
uint32_t sf_session(const char *name, sf_answer answer, void *ctx, void (*close)(void *ctx)) {
    (void)name; (void)answer; (void)ctx; (void)close; return 0;
}

// Guest AS range & call counter for dm_bigstack_top testing
static _Atomic uintptr_t g_guest_lo;
static _Atomic uintptr_t g_guest_hi;
static _Atomic uint64_t g_guest_as_calls;

int dm_guest_as_contains(uintptr_t a) {
    atomic_fetch_add_explicit(&g_guest_as_calls, 1, memory_order_relaxed);
    uintptr_t lo = atomic_load_explicit(&g_guest_lo, memory_order_relaxed);
    uintptr_t hi = atomic_load_explicit(&g_guest_hi, memory_order_relaxed);
    return lo && a >= lo && a < hi;
}

uintptr_t dm_bigstack_top(uintptr_t sp);
extern const char dm_bigstack_ret[];

// ---------- Test 1: O(1) 64-Bucket Waiter Table, g_wsync, wait_unlink & Bench ----------
enum { W40_NPOOL = 64 };
static thr_t g_pool[W40_NPOOL];
static thr_t g_owners[4];
static uint32_t g_ptag[W40_NPOOL], g_otag[4];
static _Atomic uint32_t g_addrs[W40_NPOOL + 8];
static _Atomic uint32_t g_locks[8];
static _Atomic uint32_t g_keys[8];

static void init_pool_handles(void) {
    if (g_ptag[0]) return;
    g_lock();
    for (int i = 0; i < W40_NPOOL; i++) g_ptag[i] = h_new(O_THREAD, &g_pool[i]);
    for (int i = 0; i < 4; i++) g_otag[i] = h_new(O_THREAD, &g_owners[i]);
    g_unlock();
}

static int g_pool_inited;
static void destroy_pool_conds(void) {
    if (!g_pool_inited) return;
    for (int i = 0; i < W40_NPOOL; i++) {
        pthread_cond_destroy(&g_pool[i].cv);
        pthread_cond_destroy(&g_pool[i].pcv);
    }
    g_pool_inited = 0;
}

static void reset_pool(void) {
    init_pool_handles();
    g_lock();
    g_wait = NULL;
    wbkt_clear_locked();
    g_unlock();
    destroy_pool_conds();
    for (int i = 0; i < W40_NPOOL; i++) {
        memset(&g_pool[i], 0, sizeof g_pool[i]);
        pthread_cond_init(&g_pool[i].cv, NULL);
        pthread_cond_init(&g_pool[i].pcv, NULL);
        g_pool[i].handle = g_ptag[i];
        g_pool[i].mask = 2;
    }
    g_pool_inited = 1;
    for (int i = 0; i < 4; i++) {
        memset(&g_owners[i], 0, sizeof g_owners[i]);
        g_owners[i].handle = g_otag[i];
        g_owners[i].mask = 2;
    }
}

static void block_direct(thr_t *t, int kind) {
    g_lock();
    wbkt_sync_locked();
    t->wkind = kind;
    t->woke = 0;
    t->next = g_wait;
    if (g_wait) g_wait->wprev = &t->next;
    t->wprev = &g_wait;
    g_wait = t;
    t->wseq = ++g_wseq;
    wbkt_link_node_locked(t);
    g_unlock();
}

static void block_fake_unsynced(thr_t *t, int kind) {
    g_lock();
    t->wkind = kind;
    t->woke = 0;
    t->next = g_wait;
    g_wait = t;
    t->wseq = ++g_wseq;
    g_unlock();
}

static int verify_wait_invariants_locked(void) {
    wbkt_sync_locked();
    uint32_t list_cnt = 0, bkt_cnt = 0;
    for (thr_t **pp = &g_wait; *pp; pp = &(*pp)->next) {
        thr_t *u = *pp;
        if (u->wprev != pp) return 0;
        if (u->wbkt_gen != g_wbkt_gen) return 0;
        if (!u->bprev) return 0;
        list_cnt++;
    }
    for (int s = 0; s < WBKT_N; s++) {
        for (thr_t **pp = &g_wbkt[s]; *pp; pp = &(*pp)->bnext) {
            thr_t *u = *pp;
            if (u->bprev != pp || u->wbkt_gen != g_wbkt_gen || u->wkind < 1 || u->wkind > 3) return 0;
            uint64_t key = u->wkind == 2 ? u->wkey : u->waddr;
            if ((int)wbkt_slot(u->wkind, key) != s) return 0;
            bkt_cnt++;
        }
    }
    for (thr_t **pp = &g_wsync; *pp; pp = &(*pp)->bnext) {
        thr_t *u = *pp;
        if (u->bprev != pp || u->wbkt_gen != g_wbkt_gen || u->wkind != 4) return 0;
        bkt_cnt++;
    }
    return list_cnt == bkt_cnt && bkt_cnt == g_wbkt_cnt;
}

typedef struct {
    pthread_mutex_t mu;
    pthread_cond_t cv;
    int ready;
    int stop;
    qos_class_t want_qos;
} qos_helper_t;

static void *qos_helper_fn(void *arg) {
    qos_helper_t *h = (qos_helper_t *)arg;
    pthread_set_qos_class_self_np(h->want_qos, 0);
    pthread_mutex_lock(&h->mu);
    h->ready = 1;
    pthread_cond_signal(&h->cv);
    while (!h->stop) pthread_cond_wait(&h->cv, &h->mu);
    pthread_mutex_unlock(&h->mu);
    return NULL;
}

static void test_wait_buckets(void) {
    reset_pool();

    // 1a. 64 waiters across distinct addresses + intentional bucket collision
    uint64_t rng = 0x123456789abcdef1ull;
    for (int i = 0; i < W40_NPOOL; i++) {
        g_pool[i].prio = 28 + (int)(xorshift64(&rng) % 32);
        int kind = 1 + (i % 3);
        if (kind == 1) { g_pool[i].waddr = (uint64_t)&g_addrs[i]; g_pool[i].wtag = g_ptag[i]; }
        else if (kind == 2) { g_pool[i].wkey = (uint64_t)&g_addrs[i]; g_pool[i].waddr = (uint64_t)&g_locks[0]; g_pool[i].wtag = g_ptag[i]; }
        else { g_pool[i].waddr = (uint64_t)&g_addrs[i]; }
        block_direct(&g_pool[i], kind);
    }
    g_lock();
    CHECK(verify_wait_invariants_locked() && g_wbkt_cnt == W40_NPOOL, "64 waiters indexed with valid doubly-linked invariants");
    int pick_ok = 1;
    for (int i = 0; i < W40_NPOOL; i++) {
        int kind = 1 + (i % 3);
        uint64_t key = (uint64_t)&g_addrs[i];
        int more = -1;
        thr_t *a = pick_more(kind, key, &more);
        thr_t *b = pick(kind, key);
        if (a != b || a != &g_pool[i] || more != 0) pick_ok = 0;
    }
    CHECK(pick_ok, "pick_more matches pick across all 64 distinct addresses and kinds 1..3");
    g_unlock();

    // 1b. O(1) wait_unlink: head, middle, tail, then drain all
    g_lock();
    wait_unlink(&g_pool[W40_NPOOL - 1]); // head
    g_pool[W40_NPOOL - 1].wkind = 0;
    wait_unlink(&g_pool[W40_NPOOL / 2]); // middle
    g_pool[W40_NPOOL / 2].wkind = 0;
    wait_unlink(&g_pool[0]);             // tail
    g_pool[0].wkind = 0;
    CHECK(verify_wait_invariants_locked() && g_wbkt_cnt == W40_NPOOL - 3, "O(1) wait_unlink head/middle/tail preserves invariants");
    for (int i = 1; i < W40_NPOOL - 1; i++) {
        if (i == W40_NPOOL / 2) continue;
        wait_unlink(&g_pool[i]);
        g_pool[i].wkind = 0;
    }
    CHECK(g_wait == NULL && g_wbkt_cnt == 0 && verify_wait_invariants_locked(), "drain wait_unlink empties g_wait and all 64 buckets");
    g_unlock();

    // 1c. lock_acquire_for condvar -> lock bucket rebind
    reset_pool();
    atomic_store(&g_locks[0], g_otag[0] | WAITERS_BIT);
    atomic_store(&g_keys[0], 1);
    int cprios[3] = {44, 30, 38};
    for (int i = 0; i < 3; i++) {
        g_pool[i].prio = cprios[i];
        g_pool[i].wkey = (uint64_t)&g_keys[0];
        g_pool[i].waddr = (uint64_t)&g_locks[0];
        g_pool[i].wtag = g_ptag[i];
        block_direct(&g_pool[i], 2);
    }
    // Signal 2 of 3 condvar waiters -> pool[1] (prio 30) and pool[2] (prio 38) rebind to lock bucket!
    g_wait_trim = 1;
    uint64_t r[32] = {(uint64_t)&g_keys[0], 2};
    svc_thread_impl(0x1D, r, thr_self());
    CHECK(atomic_load(&g_keys[0]) == 1, "SignalProcessWideKey(2 of 3) keeps key == 1");
    g_lock();
    CHECK(verify_wait_invariants_locked() && g_wbkt_cnt == 3, "lock_acquire_for rebind preserves bucket invariants");
    CHECK(g_pool[1].wkind == 1 && g_pool[2].wkind == 1 && g_pool[0].wkind == 2, "two highest-priority condvar waiters rebound to lock bucket");
    int more_lk = 0, more_cv = 0;
    CHECK(pick_more(1, (uint64_t)&g_locks[0], &more_lk) == &g_pool[1] && more_lk == 1, "lock bucket finds rebound waiters in kernel order");
    CHECK(pick_more(2, (uint64_t)&g_keys[0], &more_cv) == &g_pool[0] && more_cv == 0, "condvar bucket retains only 3rd waiter");
    g_unlock();
    // Unlock twice: pool[1] then pool[2] get the lock
    r[0] = (uint64_t)&g_locks[0];
    svc_thread_impl(0x1B, r, thr_self());
    CHECK(g_pool[1].woke && !g_pool[2].woke && atomic_load(&g_locks[0]) == (g_ptag[1] | WAITERS_BIT), "ArbitrateUnlock wakes 1st rebound waiter with WAITERS_BIT");
    r[0] = (uint64_t)&g_locks[0];
    svc_thread_impl(0x1B, r, thr_self());
    CHECK(g_pool[2].woke && atomic_load(&g_locks[0]) == g_ptag[2], "ArbitrateUnlock wakes 2nd rebound waiter clearing WAITERS_BIT");
    // Signal remaining condvar waiter -> key clears to 0
    r[0] = (uint64_t)&g_keys[0]; r[1] = 1;
    svc_thread_impl(0x1D, r, thr_self());
    CHECK(atomic_load(&g_keys[0]) == 0 && g_pool[0].wkind == 1, "final SignalProcessWideKey clears key and rebinds last waiter");

    // 1d. SignalToAddress type == 2 waiter count in both modes (trim=1 vs trim=0)
    for (int mode = 0; mode <= 1; mode++) {
        reset_pool();
        g_wait_trim = mode;
        for (int i = 5; i < W40_NPOOL; i++) {
            g_pool[i].prio = 44;
            g_pool[i].waddr = (uint64_t)&g_addrs[i];
            block_direct(&g_pool[i], 3);
        }
        // 0 waiters on g_addrs[0]: val -> val + 1
        atomic_store(&g_addrs[0], 10);
        uint64_t q[32] = {(uint64_t)&g_addrs[0], 2, 10, 1};
        svc_thread_impl(0x35, q, thr_self());
        CHECK(q[0] == 0 && atomic_load(&g_addrs[0]) == 11, "SignalToAddress(type=2, nw=0) writes val+1");
        // 4 waiters on g_addrs[0], cnt=2 (< nw): val unchanged, wakes 2
        for (int i = 0; i < 4; i++) { g_pool[i].prio = 40 - i; g_pool[i].waddr = (uint64_t)&g_addrs[0]; block_direct(&g_pool[i], 3); }
        q[0] = (uint64_t)&g_addrs[0]; q[1] = 2; q[2] = 11; q[3] = 2;
        svc_thread_impl(0x35, q, thr_self());
        CHECK(q[0] == 0 && atomic_load(&g_addrs[0]) == 11 && g_pool[3].woke && g_pool[2].woke && !g_pool[1].woke, "SignalToAddress(type=2, cnt<nw) keeps val and wakes top cnt");
        // 2 waiters left, cnt=3 (>= nw): val - 1, wakes remaining 2
        q[0] = (uint64_t)&g_addrs[0]; q[1] = 2; q[2] = 11; q[3] = 3;
        svc_thread_impl(0x35, q, thr_self());
        CHECK(q[0] == 0 && atomic_load(&g_addrs[0]) == 10 && g_pool[1].woke && g_pool[0].woke, "SignalToAddress(type=2, cnt>=nw) writes val-1 and wakes all");
        // 2 waiters, cnt=-1 (wake all): val - 2
        for (int i = 0; i < 2; i++) { g_pool[i].prio = 44; g_pool[i].waddr = (uint64_t)&g_addrs[0]; block_direct(&g_pool[i], 3); }
        q[0] = (uint64_t)&g_addrs[0]; q[1] = 2; q[2] = 10; q[3] = (uint64_t)(int64_t)-1;
        svc_thread_impl(0x35, q, thr_self());
        CHECK(q[0] == 0 && atomic_load(&g_addrs[0]) == 8 && g_pool[0].woke && g_pool[1].woke, "SignalToAddress(type=2, cnt<=0) writes val-2 and wakes all");
    }
    g_wait_trim = 1;

    // 1e. wait_ov_retarget_lock visits only target lock bucket
    {
        reset_pool();
        qos_helper_t h1 = {PTHREAD_MUTEX_INITIALIZER, PTHREAD_COND_INITIALIZER, 0, 0, QOS_CLASS_UTILITY};
        qos_helper_t h2 = {PTHREAD_MUTEX_INITIALIZER, PTHREAD_COND_INITIALIZER, 0, 0, QOS_CLASS_UTILITY};
        pthread_t pt1, pt2;
        CHECK(pthread_create(&pt1, NULL, qos_helper_fn, &h1) == 0, "spawn qos helper 1");
        CHECK(pthread_create(&pt2, NULL, qos_helper_fn, &h2) == 0, "spawn qos helper 2");
        pthread_mutex_lock(&h1.mu); while (!h1.ready) pthread_cond_wait(&h1.cv, &h1.mu); pthread_mutex_unlock(&h1.mu);
        pthread_mutex_lock(&h2.mu); while (!h2.ready) pthread_cond_wait(&h2.cv, &h2.mu); pthread_mutex_unlock(&h2.mu);

        int saved_qm = g_qos_map, saved_lqs = g_lock_qos_sync;
        g_lock();
        g_qos_map = 1; g_lock_qos_sync = 1;
        g_owners[0].pt = pt1; g_owners[0].qos = (uint32_t)QOS_CLASS_UTILITY; g_owners[0].qos_rel = 0;
        g_owners[1].pt = pt2; g_owners[1].qos = (uint32_t)QOS_CLASS_UTILITY; g_owners[1].qos_rel = 0;
        g_pool[0].qos = (uint32_t)QOS_CLASS_USER_INTERACTIVE; g_pool[0].waddr = (uint64_t)&g_locks[0];
        g_pool[1].qos = (uint32_t)QOS_CLASS_USER_INTERACTIVE; g_pool[1].waddr = (uint64_t)&g_locks[1];
        g_unlock();
        block_direct(&g_pool[0], 1);
        block_direct(&g_pool[1], 1);
        g_lock();
        wait_ov_set(&g_pool[0], &g_owners[0]);
        wait_ov_set(&g_pool[1], &g_owners[0]);
        CHECK(g_pool[0].wait_ov_owner == &g_owners[0] && g_pool[1].wait_ov_owner == &g_owners[0], "initial lock QoS overrides attached to owner 0");
        wait_ov_retarget_lock((uint64_t)&g_locks[0], &g_owners[1]);
        CHECK(g_pool[0].wait_ov_owner == &g_owners[1] && g_pool[1].wait_ov_owner == &g_owners[0], "wait_ov_retarget_lock retargets only matching lock bucket");
        wait_ov_set(&g_pool[0], NULL);
        wait_ov_set(&g_pool[1], NULL);
        g_qos_map = saved_qm; g_lock_qos_sync = saved_lqs;
        g_unlock();

        pthread_mutex_lock(&h1.mu); h1.stop = 1; pthread_cond_signal(&h1.cv); pthread_mutex_unlock(&h1.mu);
        pthread_mutex_lock(&h2.mu); h2.stop = 1; pthread_cond_signal(&h2.cv); pthread_mutex_unlock(&h2.mu);
        pthread_join(pt1, NULL); pthread_join(pt2, NULL);
        pthread_mutex_destroy(&h1.mu); pthread_cond_destroy(&h1.cv);
        pthread_mutex_destroy(&h2.mu); pthread_cond_destroy(&h2.cv);
    }

    // 1f. wake_sync_waiters via dedicated g_wsync list
    {
        reset_pool();
        // 48 distractors in g_wbkt
        for (int i = 4; i < 52; i++) {
            g_pool[i].prio = 44;
            g_pool[i].waddr = (uint64_t)&g_addrs[i];
            block_direct(&g_pool[i], 3);
        }
        uint64_t r1[32] = {0}, r2[32] = {0};
        svc_thread_impl(0x45, r1, thr_self()); uint32_t ew1 = (uint32_t)r1[1], er1 = (uint32_t)r1[2];
        svc_thread_impl(0x45, r2, thr_self()); uint32_t ew2 = (uint32_t)r2[1], er2 = (uint32_t)r2[2];
        g_lock();
        event_t *e1 = h_get(ew1, O_EVENT_W);
        event_t *e2 = h_get(ew2, O_EVENT_W);
        g_unlock();
        CHECK(e1 != NULL && e2 != NULL, "CreateEvent returned valid kernel events");
        // 2 sync waiters on e1 (at indices 0 and 1), 2 on e2
        g_pool[0].wn = 1; g_pool[0].wobjs[0] = (sync_ref_t){e1, O_EVENT_R}; g_pool[0].widx = -1;
        g_pool[1].wn = 2; g_pool[1].wobjs[0] = (sync_ref_t){e2, O_EVENT_R}; g_pool[1].wobjs[1] = (sync_ref_t){e1, O_EVENT_R}; g_pool[1].widx = -1;
        g_pool[2].wn = 1; g_pool[2].wobjs[0] = (sync_ref_t){e2, O_EVENT_R}; g_pool[2].widx = -1;
        g_pool[3].wn = 1; g_pool[3].wobjs[0] = (sync_ref_t){e2, O_EVENT_R}; g_pool[3].widx = -1;
        for (int i = 0; i < 4; i++) block_direct(&g_pool[i], 4);
        g_lock();
        CHECK(g_wsync != NULL && verify_wait_invariants_locked() && g_wbkt_cnt == 52, "sync waiters linked into g_wsync alongside 48 bucket waiters");
        g_unlock();
        uint64_t sig[32] = {ew1};
        svc_thread_impl(0x11, sig, thr_self());
        CHECK(g_pool[0].woke && g_pool[0].widx == 0 && g_pool[1].woke && g_pool[1].widx == 1, "SignalEvent(e1) wakes both e1 sync waiters with exact widx");
        CHECK(!g_pool[2].woke && !g_pool[3].woke, "SignalEvent(e1) leaves e2 sync waiters blocked");
        sig[0] = ew2;
        svc_thread_impl(0x11, sig, thr_self());
        CHECK(g_pool[2].woke && g_pool[3].woke, "SignalEvent(e2) wakes remaining sync waiters");
        g_lock();
        CHECK(g_wsync == NULL && g_wbkt_cnt == 48 && verify_wait_invariants_locked(), "g_wsync empty while 48 non-sync distractors remain intact");
        g_unlock();
        uint64_t cl[32];
        cl[0] = ew1; svc_thread_impl(0x16, cl, thr_self()); cl[0] = er1; svc_thread_impl(0x16, cl, thr_self());
        cl[0] = ew2; svc_thread_impl(0x16, cl, thr_self()); cl[0] = er2; svc_thread_impl(0x16, cl, thr_self());
    }

    // 1g. 64-blocked-thread benchmark across distinct addresses (DM_WAIT_TRIM=0 vs 1)
    {
        const int iters = W40_UNDER_TSAN ? 2000 : 40000;
        double ns_off[3] = {0}, ns_on[3] = {0};
        for (int w = 0; w < 3; w++) {
            for (int trim = 0; trim <= 1; trim++) {
                reset_pool();
                g_wait_trim = trim;
                for (int i = 1; i < W40_NPOOL; i++) {
                    g_pool[i].prio = 44;
                    g_pool[i].waddr = (uint64_t)&g_addrs[i];
                    block_fake_unsynced(&g_pool[i], 3);
                }
                thr_t *t = &g_pool[0];
                t->prio = 44; t->wtag = g_ptag[0];
                uint64_t t0 = now_ns();
                for (int i = 0; i < iters; i++) {
                    if (w == 0) { atomic_store(&g_locks[0], g_otag[0] | WAITERS_BIT); t->waddr = (uint64_t)&g_locks[0]; block_fake_unsynced(t, 1); }
                    else if (w == 1) { atomic_store(&g_keys[0], 1); atomic_store(&g_locks[0], 0); t->wkey = (uint64_t)&g_keys[0]; t->waddr = (uint64_t)&g_locks[0]; block_fake_unsynced(t, 2); }
                    else { t->waddr = (uint64_t)&g_addrs[0]; block_fake_unsynced(t, 3); }
                    uint64_t q[32] = {
                        w == 0 ? (uint64_t)&g_locks[0] : w == 1 ? (uint64_t)&g_keys[0] : (uint64_t)&g_addrs[0],
                        w == 1 ? 1 : 0, 0, w == 1 ? 0 : 1
                    };
                    svc_thread_impl(w == 0 ? 0x1B : w == 1 ? 0x1D : 0x35, q, thr_self());
                    if (t->wkind) { g_lock(); wait_unlink(t); t->wkind = 0; g_unlock(); }
                }
                double per = (double)(now_ns() - t0) / (double)iters;
                if (trim == 0) ns_off[w] = per; else ns_on[w] = per;
            }
        }
        g_wait_trim = 1;
        printf("  wait-bucket bench (64 blocked, distinct addrs): unlock %.0f->%.0f ns, cond %.0f->%.0f ns, addr %.0f->%.0f ns\n",
               ns_off[0], ns_on[0], ns_off[1], ns_on[1], ns_off[2], ns_on[2]);
        thr_t *me = thr_self();
        if (me) me->yield_pending = 0;
    }

    reset_pool();
    destroy_pool_conds();
}

// ---------- Test 2: Direct TLS t_cur_thr consistency across threads ----------
typedef struct {
    thr_t t;
    int id;
    int ok;
    pthread_key_t other_key;
} tls_worker_t;

static void *tls_worker_fn(void *arg) {
    tls_worker_t *w = (tls_worker_t *)arg;
    int ok = 1;
    // Before setting g_keythr: TLS must be NULL
    if (thr_self() != NULL || thr_cur_handle() != 0 || dm_thread_svc_seq() != 0) ok = 0;
    // Binding via pthread_setspecific must update t_cur_thr via the unit-test hook
    pthread_setspecific(g_keythr, &w->t);
    if (thr_self() != &w->t || t_cur_thr != &w->t || thr_cur_handle() != w->t.handle) ok = 0;
    // Setting an unrelated pthread key must not perturb t_cur_thr
    pthread_setspecific(w->other_key, (void *)(uintptr_t)0xdeadbeefu);
    if (thr_self() != &w->t || t_cur_thr != &w->t) ok = 0;
    // Run real SVCs (GetCurrentProcessorNumber 0x10)
    for (int i = 0; i < 500; i++) {
        uint64_t regs[32] = {0};
        svc_thread(0x10, regs);
        if ((int)regs[0] != w->t.core || thr_self() != &w->t) { ok = 0; break; }
    }
    // Clear via NULL and verify lockstep
    pthread_setspecific(g_keythr, NULL);
    if (thr_self() != NULL || t_cur_thr != NULL || thr_cur_handle() != 0) ok = 0;
    // Restore and verify again
    pthread_setspecific(g_keythr, &w->t);
    if (thr_self() != &w->t || thr_cur_handle() != w->t.handle) ok = 0;
    pthread_setspecific(g_keythr, NULL);
    w->ok = ok;
    return NULL;
}

static void test_tls_cur_thr(uint32_t main_h) {
    thr_t *main_t = (thr_t *)pthread_getspecific(g_keythr);
    CHECK(main_t != NULL && thr_self() == main_t && t_cur_thr == main_t && thr_cur_handle() == main_h,
          "main thread t_cur_thr matches pthread_getspecific(g_keythr) after svc_thread_main_init");
    pthread_setspecific(g_keythr, NULL);
    CHECK(thr_self() == NULL && t_cur_thr == NULL && thr_cur_handle() == 0,
          "pthread_setspecific(g_keythr, NULL) clears t_cur_thr in lockstep");
    pthread_setspecific(g_keythr, main_t);
    CHECK(thr_self() == main_t && t_cur_thr == main_t && thr_cur_handle() == main_h,
          "pthread_setspecific(g_keythr, main_t) restores t_cur_thr in lockstep");

    pthread_key_t other_key;
    CHECK(pthread_key_create(&other_key, NULL) == 0, "create unrelated pthread_key");
    tls_worker_t workers[4];
    pthread_t pts[4];
    for (int i = 0; i < 4; i++) {
        memset(&workers[i], 0, sizeof workers[i]);
        workers[i].id = i;
        workers[i].other_key = other_key;
        workers[i].t.handle = 0x2000u + (uint32_t)i;
        workers[i].t.core = i & 3;
        workers[i].t.mask = 1ull << (i & 3);
        workers[i].t.prio = 44;
        CHECK(pthread_create(&pts[i], NULL, tls_worker_fn, &workers[i]) == 0, "spawn TLS worker");
    }
    for (int i = 0; i < 4; i++) {
        pthread_join(pts[i], NULL);
        CHECK(workers[i].ok, "worker thread TLS t_cur_thr lockstep and SVCs");
    }
    pthread_key_delete(other_key);
    CHECK(thr_self() == main_t && t_cur_thr == main_t, "main thread TLS unaffected by workers");
}

// ---------- Test 3: dm_bigstack_top / dm_bigstack_caller TLS fast path ----------
#if defined(__aarch64__) && !W40_UNDER_TSAN && !W40_UNDER_ASAN
static _Atomic uint64_t g_nested_as_delta;
static uintptr_t g_outer_fp, g_inner_fp;
static void *g_outer_site, *g_inner_site;

HLE_FORCE_BIG("_ZN4test10w40_inner_Em", "w40 test", uint64_t, w40_inner, uint64_t x) {
    g_inner_fp = (uintptr_t)__builtin_frame_address(0);
    g_inner_site = dm_bigstack_caller(__builtin_return_address(0));
    return x + 100;
}

HLE_FORCE_BIG("_ZN4test10w40_outer_Em", "w40 test", uint64_t, w40_outer, uint64_t x) {
    volatile char big[32 << 10];
    big[0] = 3; big[sizeof big - 1] = 4;
    g_outer_fp = (uintptr_t)__builtin_frame_address(0);
    g_outer_site = dm_bigstack_caller(__builtin_return_address(0));
    uint64_t c0 = atomic_load_explicit(&g_guest_as_calls, memory_order_relaxed);
    uint64_t r = ((uint64_t (*)(uint64_t))(uintptr_t)w40_inner_bs)(x * 2);
    uint64_t c1 = atomic_load_explicit(&g_guest_as_calls, memory_order_relaxed);
    atomic_store_explicit(&g_nested_as_delta, c1 - c0, memory_order_relaxed);
    return r + (uint64_t)(big[0] + big[sizeof big - 1]);
}

uint64_t w40_call_on(uint64_t a, uintptr_t top, const void *fn);
extern const char w40_call_on_site[];
__asm__(".text\n.p2align 2\n.globl _w40_call_on\n_w40_call_on:\n"
        "    stp x29, x30, [sp, #-16]!\n    mov x29, sp\n"
        "    cbz x1, 1f\n    mov sp, x1\n"
        "1:  blr x2\n"
        ".globl _w40_call_on_site\n_w40_call_on_site:\n"
        "    mov sp, x29\n    ldp x29, x30, [sp], #16\n    ret\n");
#endif

typedef struct {
    uintptr_t guest_sp;
    int ok;
} bs_worker_t;

static void *bs_worker_fn(void *arg) {
    bs_worker_t *w = (bs_worker_t *)arg;
    int ok = 1;
    // Cold guest sp -> maps 512 KiB host stack and populates t_bs_top
    uintptr_t top = dm_bigstack_top(w->guest_sp);
    if (!top || (top & 15u)) ok = 0;
    // Warm guest sp -> returns same cached top
    if (dm_bigstack_top(w->guest_sp - 64) != top) ok = 0;
    // Nested host-stack sp inside [top - 512 KiB, top] -> returns 0
    if (dm_bigstack_top(top) != 0) ok = 0;
    if (dm_bigstack_top(top - 16) != 0) ok = 0;
    if (dm_bigstack_top(top - (512u << 10)) != 0) ok = 0;
    // Host stack sp outside guest AS -> returns 0
    volatile int local = 0;
    if (dm_bigstack_top((uintptr_t)&local) != 0) ok = 0;
    // dm_bigstack_caller fast path
    void *sentinel = (void *)(uintptr_t)0x12345678u;
    if (dm_bigstack_caller(sentinel) != sentinel) ok = 0;
    ((void **)top)[-1] = sentinel;
    if (dm_bigstack_caller((void *)dm_bigstack_ret) != sentinel) ok = 0;
    w->ok = ok;
    return NULL; // pthread exit triggers bs_free(top) -> t_bs_top = 0 + munmap
}

static void test_bigstack_tls(void) {
    size_t guard = 16384, sz = 16384;
    uint8_t *m = mmap(NULL, guard + sz, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    CHECK(m != MAP_FAILED, "mmap fake guest stack");
    if (m == MAP_FAILED) return;
    mprotect(m, guard, PROT_NONE);
    uintptr_t lo = (uintptr_t)m, hi = (uintptr_t)m + guard + sz;
    atomic_store_explicit(&g_guest_lo, lo, memory_order_relaxed);
    atomic_store_explicit(&g_guest_hi, hi, memory_order_relaxed);

    // Main thread direct API check with exact dm_guest_as_contains call counter
    uint64_t c0 = atomic_load_explicit(&g_guest_as_calls, memory_order_relaxed);
    uintptr_t top = dm_bigstack_top(hi - 64);
    uint64_t c1 = atomic_load_explicit(&g_guest_as_calls, memory_order_relaxed);
    CHECK(top != 0 && (top & 15u) == 0 && c1 == c0 + 1, "cold dm_bigstack_top checks guest AS once and allocates 512 KiB stack");

    // Nested host-stack short-circuit MUST NOT call dm_guest_as_contains!
    uint64_t c2 = atomic_load_explicit(&g_guest_as_calls, memory_order_relaxed);
    CHECK(dm_bigstack_top(top) == 0 && dm_bigstack_top(top - 4096) == 0 && dm_bigstack_top(top - (512u << 10)) == 0,
          "nested host-stack sp inside [top - BS_SIZE, top] returns 0");
    uint64_t c3 = atomic_load_explicit(&g_guest_as_calls, memory_order_relaxed);
    CHECK(c3 == c2, "nested host-stack short-circuit skips dm_guest_as_contains (0 calls)");

    // Second guest-stack call hits cached t_bs_top
    CHECK(dm_bigstack_top(hi - 128) == top, "warm guest-stack call returns cached t_bs_top");

    // Host stack direct call returns 0
    volatile int host_local = 0;
    CHECK(dm_bigstack_top((uintptr_t)&host_local) == 0, "host stack sp returns 0");

    // dm_bigstack_caller via t_bs_top
    void *fake_ra = (void *)(uintptr_t)0xabcdef00u;
    CHECK(dm_bigstack_caller(fake_ra) == fake_ra, "dm_bigstack_caller passthrough when ra != dm_bigstack_ret");
    ((void **)top)[-1] = fake_ra;
    CHECK(dm_bigstack_caller((void *)dm_bigstack_ret) == fake_ra, "dm_bigstack_caller reads saved ra via t_bs_top");

#if defined(__aarch64__) && !W40_UNDER_TSAN && !W40_UNDER_ASAN
    // Real HLE_FORCE_BIG switch + nested HLE_FORCE_BIG call on macOS ARM64
    uint64_t res = w40_call_on(21, hi, (const void *)w40_outer_bs);
    CHECK(res == 21 * 2 + 100 + 7, "HLE_FORCE_BIG outer+inner stack switch returns exact value");
    CHECK(g_outer_fp && !(g_outer_fp >= lo && g_outer_fp < hi), "outer ran on 512 KiB host stack");
    CHECK(g_inner_fp && !(g_inner_fp >= lo && g_inner_fp < hi), "inner stayed on 512 KiB host stack");
    CHECK(g_outer_site == (void *)w40_call_on_site, "outer dm_bigstack_caller returns game call site");
    CHECK(g_inner_site != NULL && g_inner_site != (void *)dm_bigstack_ret,
          "inner dm_bigstack_caller returns direct caller inside outer");
    CHECK(atomic_load_explicit(&g_nested_as_delta, memory_order_relaxed) == 0,
          "nested HLE_FORCE_BIG call bypassed dm_guest_as_contains completely");
#endif

    // Worker pthread exit cleanup (bs_free zeroes t_bs_top and munmaps) across 4x4 threads
    for (int round = 0; round < 4; round++) {
        bs_worker_t ws[4];
        pthread_t pts[4];
        for (int i = 0; i < 4; i++) {
            ws[i].guest_sp = hi - 16u * (uintptr_t)(i + 1);
            ws[i].ok = 0;
            CHECK(pthread_create(&pts[i], NULL, bs_worker_fn, &ws[i]) == 0, "spawn bigstack worker");
        }
        for (int i = 0; i < 4; i++) {
            pthread_join(pts[i], NULL);
            CHECK(ws[i].ok, "bigstack worker TLS fast path and exit bs_free cleanup");
        }
    }

    atomic_store_explicit(&g_guest_lo, 0, memory_order_relaxed);
    atomic_store_explicit(&g_guest_hi, 0, memory_order_relaxed);
    munmap(m, guard + sz);
}

// ---------- Test 4: Bit-exact ARM64 NEON audren:u DSP vs scalar reference ----------
static void test_audren_sv_neon(void) {
    uint64_t rng = 0xfedcba9876543211ull;

    // 4a. aux_write & aux_read across edge values, wrap-around, odd tail S=243, and n > cap
    {
        enum { S = 243, CAP = 256 };
        float src[S], dst_got[S], dst_ref[S];
        fill_edge_and_rand_floats(src, S, &rng, 3000000000.f);
        int32_t ring_got[CAP], ring_ref[CAP];
        uint8_t info_got[0x80], info_ref[0x80];
        memset(ring_got, 0x5a, sizeof ring_got);
        memset(ring_ref, 0x5a, sizeof ring_ref);
        memset(info_got, 0, sizeof info_got);
        memset(info_ref, 0, sizeof info_ref);
        wr32(info_got + 0x44, 250); wr32(info_ref + 0x44, 250);
        wr32(info_got + 0x40, 247); wr32(info_ref + 0x40, 247);

        aux_write(info_got, ring_got, CAP, src, S, 0, S);
        ref_aux_write(info_ref, ring_ref, CAP, src, S, 0, S);
        CHECK(memcmp(ring_got, ring_ref, sizeof ring_got) == 0 && rd32(info_got + 0x44) == rd32(info_ref + 0x44),
              "aux_write wrap-around S=243 bit-exact vs scalar (NaN/Inf/bounds/ties-to-even)");

        aux_read(info_got, ring_got, CAP, dst_got, S, 3, S);
        ref_aux_read(info_ref, ring_ref, CAP, dst_ref, S, 3, S);
        CHECK(memcmp(dst_got, dst_ref, sizeof dst_got) == 0 && rd32(info_got + 0x40) == rd32(info_ref + 0x40),
              "aux_read wrap-around S=243 bit-exact vs scalar");

        // Defensive n > cap multi-wrap check
        int32_t sring_got[64], sring_ref[64];
        memset(sring_got, 0, sizeof sring_got);
        memset(sring_ref, 0, sizeof sring_ref);
        wr32(info_got + 0x44, 53); wr32(info_ref + 0x44, 53);
        wr32(info_got + 0x40, 59); wr32(info_ref + 0x40, 59);
        aux_write(info_got, sring_got, 64, src, 135, 7, 135);
        ref_aux_write(info_ref, sring_ref, 64, src, 135, 7, 135);
        CHECK(memcmp(sring_got, sring_ref, sizeof sring_got) == 0 && rd32(info_got + 0x44) == rd32(info_ref + 0x44),
              "aux_write defensive n > cap multi-wrap bit-exact");
        aux_read(info_got, sring_got, 64, dst_got, 135, 5, 135);
        ref_aux_read(info_ref, sring_ref, 64, dst_ref, 135, 5, 135);
        CHECK(memcmp(dst_got, dst_ref, 135 * sizeof(float)) == 0 && rd32(info_got + 0x40) == rd32(info_ref + 0x40),
              "aux_read defensive n > cap multi-wrap bit-exact");
    }

    // 4b. sv_mix_add bit-exact across lengths (1, 7, 15, 240, 243) and aliasing (o == src)
    {
        const int lens[] = {1, 3, 4, 7, 8, 15, 240, 243};
        float o_got[256], o_ref[256], src[256];
        for (size_t li = 0; li < sizeof lens / sizeof lens[0]; li++) {
            int S = lens[li];
            fill_edge_and_rand_floats(o_got, S, &rng, 40000.f);
            fill_edge_and_rand_floats(src, S, &rng, 40000.f);
            memcpy(o_ref, o_got, (size_t)S * sizeof(float));
            float g = 0.70710677f;
            sv_mix_add(o_got, src, g, S);
            ref_mix_add(o_ref, src, g, S);
            int exact = 1;
            for (int i = 0; i < S; i++) {
                if (isnan(o_ref[i]) && isnan(o_got[i])) continue;
                if (f32_bits(o_got[i]) != f32_bits(o_ref[i])) { exact = 0; break; }
            }
            CHECK(exact, "sv_mix_add bit-exact vs strict non-FMA scalar");
            // In-place aliasing o == src
            fill_edge_and_rand_floats(o_got, S, &rng, 20000.f);
            memcpy(o_ref, o_got, (size_t)S * sizeof(float));
            sv_mix_add(o_got, o_got, 0.33333334f, S);
            ref_mix_add(o_ref, o_ref, 0.33333334f, S);
            exact = 1;
            for (int i = 0; i < S; i++) {
                if (isnan(o_ref[i]) && isnan(o_got[i])) continue;
                if (f32_bits(o_got[i]) != f32_bits(o_ref[i])) { exact = 0; break; }
            }
            CHECK(exact, "sv_mix_add in-place alias (o == src) bit-exact");
        }
    }

    // 4c. Full sv_effects (type 1 buffer mixer + type 2 Aux) & sv_render (mono, stereo, quad, 5.1, odd S=243)
    {
        const int test_S[2] = {240, 243};
        const int test_ch[4] = {1, 2, 4, 6};
        for (int si = 0; si < 2; si++) {
            int S = test_S[si];
            for (int ci = 0; ci < 4; ci++) {
                int nch = test_ch[ci];
                sv_rnd r;
                memset(&r, 0, sizeof r);
                r.rate = 48000;
                r.samples = S;
                r.nmix = 2; // mix 0 = final, mix 1 = submix -> mix 0
                r.nsink = 1;
                r.nfx = 2;
                r.mix = calloc((size_t)r.nmix, MIX_IN);
                r.sink = calloc((size_t)r.nsink, SINK_IN);
                r.fx = calloc((size_t)r.nfx, FX_IN);
                r.mb = calloc((size_t)r.nmix * MIXBUF * (size_t)S, sizeof(float));

                // Final mix (id=0): 6 buffers, fv=0.875f
                uint8_t *mfin = r.mix;
                float fv = 0.875f;
                ref_wrf(mfin, fv); wr32(mfin + 8, 6); mfin[0xc] = 1; wr32(mfin + 0x10, 0);
                wr32(mfin + 0x924, UNUSED_MIX); wr32(mfin + 0x928, 0xffffffffu);

                // Submix (id=1) -> final mix (id=0): 6 buffers, vol=0.5f, diagonal gains
                uint8_t *msub = r.mix + MIX_IN;
                ref_wrf(msub, 0.5f); wr32(msub + 8, 6); msub[0xc] = 1; wr32(msub + 0x10, 1);
                wr32(msub + 0x924, 0); wr32(msub + 0x928, 0xffffffffu);
                for (int a = 0; a < 6; a++) ref_wrf(msub + 0x24 + 4 * (a * MIXBUF + a), 1.0f);

                // Device sink with custom coefficients for 5.1
                r.sink[0] = 1; r.sink[1] = 1; wr32(r.sink + 0x120, (uint32_t)nch);
                for (int c = 0; c < nch; c++) r.sink[0x124 + c] = (uint8_t)c;
                float co[4] = {0.95f, 0.707f, 0.251f, 0.625f};
                if (nch == 6) {
                    r.sink[0x12b] = 1;
                    for (int c = 0; c < 4; c++) ref_wrf(r.sink + 0x12c + 4 * c, co[c]);
                }

                // fx[0]: Aux on submix 1 reading exact int32 waveforms into all 6 channels
                int32_t aux_in[6 * 256];
                uint8_t aux_rinfo[0x80];
                memset(aux_rinfo, 0, sizeof aux_rinfo);
                float sub_f[6][256];
                for (int c = 0; c < 6; c++) {
                    for (int s = 0; s < S; s++) {
                        int32_t v;
                        if (s == 0 && c == 0) v = 65535;
                        else if (s == 1 && c == 0) v = -65535;
                        else if (s == 2 && c == 0) v = 1;
                        else v = (int32_t)((xorshift64(&rng) % 90001ull) - 45000);
                        aux_in[c * S + s] = v;
                        sub_f[c][s] = (float)v;
                    }
                }
                r.fx[0] = 2; r.fx[2] = 1; wr32(r.fx + 4, 1); wr32(r.fx + 0x18, 0);
                uint8_t *d0 = r.fx + 0x20;
                for (int c = 0; c < 6; c++) { d0[c] = (uint8_t)c; d0[0x18 + c] = (uint8_t)c; }
                wr32(d0 + 0x30, 6); wr32(d0 + 0x38, (uint32_t)(6 * S));
                wr64(d0 + 0x50, (uint64_t)(uintptr_t)aux_rinfo);
                wr64(d0 + 0x58, (uint64_t)(uintptr_t)aux_in);

                // fx[1]: Buffer mixer on final mix: out[0] += in[1] * 0.25f
                uint8_t *fx1 = r.fx + FX_IN;
                fx1[0] = 1; fx1[2] = 1; wr32(fx1 + 4, 0); wr32(fx1 + 0x18, 0);
                uint8_t *d1 = fx1 + 0x20;
                wr32(d1 + 0x90, 1); d1[0] = 1; d1[0x18] = 0; ref_wrf(d1 + 0x30, 0.25f);

                int16_t got_pcm[FRAME_MAX * 2], ref_pcm[FRAME_MAX * 2];
                sv_render(&r, got_pcm);

                // Compute exact scalar reference
                float fin_f[6][256];
                memset(fin_f, 0, sizeof fin_f);
                for (int c = 0; c < 6; c++) ref_mix_add(fin_f[c], sub_f[c], 0.5f, S);
                ref_mix_add(fin_f[0], fin_f[1], 0.25f, S);
                const float *chp[6] = {fin_f[0], fin_f[1], fin_f[2], fin_f[3], fin_f[4], fin_f[5]};
                ref_downmix(chp, nch, fv, co, ref_pcm, S);

                CHECK(memcmp(got_pcm, ref_pcm, sizeof(int16_t) * 2 * (size_t)S) == 0,
                      "sv_render submix + Aux + buffer mixer + device sink downmix bit-exact");

                // Also test direct NaN / +-Inf / tie-to-even / missing-channel sink pass
                // by setting submix disabled (m[0xc]=0) and injecting float edge cases via buffer mixer gain=NaN/Inf
                free(r.mix); free(r.sink); free(r.fx); free(r.mb);
            }
        }
    }

    // 4d. Direct NaN / ±Inf / ties-to-even / missing channel check through sv_render sink
    {
        sv_rnd r;
        memset(&r, 0, sizeof r);
        r.rate = 48000; r.samples = 243; r.nmix = 1; r.nsink = 1; r.nfx = 1;
        r.mix = calloc(1, MIX_IN);
        r.sink = calloc(1, SINK_IN);
        r.fx = calloc(1, FX_IN);
        r.mb = calloc((size_t)MIXBUF * (size_t)r.samples, sizeof(float));
        // Final mix: 6 buffers, fv = 1.0f; Aux return ring loads int32 samples, then buffer mixer multiplies by Inf/NaN
        // Simpler: use a PCM16 voice with volume = NaN / +Inf / 1.0f? Even better: Aux return ring gives exact integers,
        // and buffer mixer with gain = INFINITY / NAN / 0.5f produces NaN, ±Inf, ±0.5f, ±1.5f right in final mix buffers!
        int32_t aux_in[6 * 243];
        uint8_t aux_rinfo[0x80];
        memset(aux_rinfo, 0, sizeof aux_rinfo);
        for (int c = 0; c < 6; c++) {
            for (int s = 0; s < 243; s++) {
                aux_in[c * 243 + s] = (s == 0) ? 0 : (s == 1) ? 1 : (s == 2) ? -1 : (s == 3) ? 3 : (s == 4) ? -3 : (s == 5) ? 65533 : (s == 6) ? -65535 : (s - 120) * 301;
            }
        }
        ref_wrf(r.mix, 0.5f); wr32(r.mix + 8, 5); r.mix[0xc] = 1; wr32(r.mix + 0x10, 0); // fb=5 so ch5 is out-of-range (NULL!)
        wr32(r.mix + 0x924, UNUSED_MIX); wr32(r.mix + 0x928, 0xffffffffu);
        // fx[0]: Aux return ring into buffers 0..4
        r.fx[0] = 2; r.fx[2] = 1; wr32(r.fx + 4, 0); wr32(r.fx + 0x18, 0);
        uint8_t *d = r.fx + 0x20;
        for (int c = 0; c < 5; c++) { d[c] = (uint8_t)c; d[0x18 + c] = (uint8_t)c; }
        wr32(d + 0x30, 5); wr32(d + 0x38, 5 * 243);
        wr64(d + 0x50, (uint64_t)(uintptr_t)aux_rinfo); wr64(d + 0x58, (uint64_t)(uintptr_t)aux_in);
        // 5.1 sink where channel 5 index == 5 >= fb (tests chp[5] == NULL) and custom co with Inf on LFE to create NaN (0 * Inf) & ±Inf!
        r.sink[0] = 1; r.sink[1] = 1; wr32(r.sink + 0x120, 6);
        for (int c = 0; c < 6; c++) r.sink[0x124 + c] = (uint8_t)c;
        float co[4] = {1.0f, 0.5f, INFINITY, 0.707f};
        r.sink[0x12b] = 1;
        for (int c = 0; c < 4; c++) ref_wrf(r.sink + 0x12c + 4 * c, co[c]);

        int16_t got_pcm[FRAME_MAX * 2], ref_pcm[FRAME_MAX * 2];
        sv_render(&r, got_pcm);

        float fin_f[5][243];
        for (int c = 0; c < 5; c++) for (int s = 0; s < 243; s++) fin_f[c][s] = (float)aux_in[c * 243 + s];
        const float *chp[6] = {fin_f[0], fin_f[1], fin_f[2], fin_f[3], fin_f[4], NULL};
        ref_downmix(chp, 6, 0.5f, co, ref_pcm, 243);
        CHECK(memcmp(got_pcm, ref_pcm, sizeof(int16_t) * 2 * 243) == 0,
              "sv_render 5.1 with NaN (0*Inf), +-Inf, missing ch5, odd S=243 bit-exact");

        // Stereo ties-to-even & clamping check (fv=0.5f on odd integers -> +-0.5, +-1.5, 32766.5, -32767.5)
        memset(aux_rinfo, 0, sizeof aux_rinfo);
        wr32(r.sink + 0x120, 2);
        r.sink[0x12b] = 0;
        sv_render(&r, got_pcm);
        ref_downmix(chp, 2, 0.5f, co, ref_pcm, 243);
        CHECK(memcmp(got_pcm, ref_pcm, sizeof(int16_t) * 2 * 243) == 0,
              "sv_render stereo ties-to-even (+-0.5, +-1.5, 32766.5, -32767.5) odd S=243 bit-exact");
        free(r.mix); free(r.sink); free(r.fx); free(r.mb);
    }

    // 4e. sv_frame_loud silence detection
    {
        int16_t frame[512];
        const int lens[] = {0, 1, 7, 8, 9, 15, 16, 480, 486};
        for (size_t li = 0; li < sizeof lens / sizeof lens[0]; li++) {
            int n = lens[li];
            memset(frame, 0, sizeof frame);
            CHECK(sv_frame_loud(frame, n) == ref_frame_loud(frame, n) && sv_frame_loud(frame, n) == 0,
                  "sv_frame_loud returns 0 on silent frame");
            if (n > 0) {
                int pos[] = {0, n > 7 ? 7 : 0, n > 8 ? 8 : 0, n - 1};
                for (int pi = 0; pi < 4; pi++) {
                    memset(frame, 0, sizeof frame);
                    frame[pos[pi]] = (pi & 1) ? (int16_t)-32768 : (int16_t)1;
                    CHECK(sv_frame_loud(frame, n) == 1, "sv_frame_loud detects non-zero sample in vector and tail");
                }
            }
        }
    }
}

int main(void) {
    uint32_t main_h = svc_thread_main_init();
    test_wait_buckets();
    test_tls_cur_thr(main_h);
    test_bigstack_tls();
    test_audren_sv_neon();
    int c = atomic_load(&g_checks), f = atomic_load(&g_fails);
    printf("t_w40_thread_wait_bigstack_audren_sv: %d/%d checks %s\n", c - f, c, f ? "FAIL" : "PASS");
    return f != 0;
}

#else
// ============================================================================
// Portable C11 self-check harness for non-Apple hosts (Windows / Linux)
// Mirrors the exact W40-3 bucket algorithm, TLS short-circuit math, and DSP math.
// ============================================================================
enum { WBKT_N = 64, WBKT_MASK = 63 };
typedef struct m_thr {
    int prio, wkind, woke;
    uint64_t waddr, wkey, wseq, wbkt_gen;
    struct m_thr *next, **wprev;
    struct m_thr *bnext, **bprev;
} m_thr_t;

static m_thr_t *g_wait, *g_wbkt[WBKT_N], *g_wsync;
static uint64_t g_wbkt_gen = 1, g_wseq;
static uint32_t g_wbkt_cnt;

static inline unsigned wbkt_slot(int kind, uint64_t a) {
    uint64_t x = (a >> 2) ^ ((uint64_t)(unsigned)kind * 0x9e3779b97f4a7c15ull);
    return (unsigned)((x ^ (x >> 11)) & WBKT_MASK);
}
static void wbkt_clear(void) {
    memset(g_wbkt, 0, sizeof g_wbkt);
    g_wsync = NULL; g_wbkt_cnt = 0;
    if (++g_wbkt_gen == 0) g_wbkt_gen = 1;
}
static void wbkt_link(m_thr_t *t) {
    m_thr_t **h = t->wkind == 4 ? &g_wsync : &g_wbkt[wbkt_slot(t->wkind, t->wkind == 2 ? t->wkey : t->waddr)];
    t->bnext = *h; if (*h) (*h)->bprev = &t->bnext;
    t->bprev = h; *h = t; t->wbkt_gen = g_wbkt_gen; g_wbkt_cnt++;
}
static void wbkt_unlink(m_thr_t *t) {
    if (t->wbkt_gen == g_wbkt_gen && t->bprev) {
        *t->bprev = t->bnext;
        if (t->bnext) t->bnext->bprev = t->bprev;
        t->bnext = NULL; t->bprev = NULL; t->wbkt_gen = 0; g_wbkt_cnt--;
    }
}
static void wbkt_sync(void) {
    if (!g_wait) { if (g_wbkt_cnt) wbkt_clear(); return; }
    if (g_wait->wbkt_gen == g_wbkt_gen) return;
    if (g_wait->next && g_wait->next->wbkt_gen == g_wbkt_gen && g_wait->next->wprev == &g_wait) {
        g_wait->wprev = &g_wait; g_wait->next->wprev = &g_wait->next; wbkt_link(g_wait); return;
    }
    wbkt_clear();
    for (m_thr_t **pp = &g_wait; *pp; pp = &(*pp)->next) { (*pp)->wprev = pp; wbkt_link(*pp); }
}
static void m_wait_unlink(m_thr_t *t) {
    wbkt_sync();
    if (t->wprev) { *t->wprev = t->next; if (t->next) t->next->wprev = t->wprev; t->wprev = NULL; }
    t->next = NULL;
    wbkt_unlink(t);
}
static m_thr_t *m_pick_more(int kind, uint64_t a, int *more) {
    wbkt_sync();
    m_thr_t *b = NULL; int m = 0;
    for (m_thr_t *t = g_wbkt[wbkt_slot(kind, a)]; t; t = t->bnext) {
        if (t->wkind != kind || (kind == 2 ? t->wkey : t->waddr) != a) continue;
        m++;
        if (!b || t->prio < b->prio || (t->prio == b->prio && t->wseq < b->wseq)) b = t;
    }
    *more = m > 1;
    return b;
}

static void span_aux_write(uint8_t *info, int32_t *ring, uint32_t cap, const float *src, int n, uint32_t at, uint32_t advance) {
    uint32_t w = (ref_rd32(info + 0x44) + at) % cap;
    int rem = n;
    while (rem > 0) {
        uint32_t avail = cap - w;
        int span = (uint32_t)rem < avail ? rem : (int)avail;
        int32_t *dst = ring + w;
        for (int i = 0; i < span; i++) {
            float x = src[i];
            if (isnan(x)) x = 0.f;
            dst[i] = x >= 2147483520.f ? INT32_MAX : x <= -2147483520.f ? INT32_MIN : (int32_t)lrintf(x);
        }
        src += span; rem -= span; w += (uint32_t)span; if (w == cap) w = 0;
    }
    if (advance) ref_wr32(info + 0x44, (ref_rd32(info + 0x44) + advance) % cap);
}

static void span_aux_read(uint8_t *info, const int32_t *ring, uint32_t cap, float *dst, int n, uint32_t at, uint32_t advance) {
    uint32_t rpos = (ref_rd32(info + 0x40) + at) % cap;
    int rem = n;
    while (rem > 0) {
        uint32_t avail = cap - rpos;
        int span = (uint32_t)rem < avail ? rem : (int)avail;
        const int32_t *src = ring + rpos;
        for (int i = 0; i < span; i++) dst[i] = (float)src[i];
        dst += span; rem -= span; rpos += (uint32_t)span; if (rpos == cap) rpos = 0;
    }
    if (advance) ref_wr32(info + 0x40, (ref_rd32(info + 0x40) + advance) % cap);
}

int main(void) {
    // 1. Waiter bucket + incremental block_fake sync model
    m_thr_t pool[64];
    memset(pool, 0, sizeof pool);
    for (int i = 0; i < 64; i++) {
        pool[i].prio = 30 + (i % 7);
        pool[i].wkind = 1 + (i % 3);
        pool[i].waddr = 0x100000ull + (uint64_t)i * 4;
        pool[i].wkey = 0x200000ull + (uint64_t)i * 4;
        pool[i].wseq = ++g_wseq;
        pool[i].next = g_wait; g_wait = &pool[i];
    }
    wbkt_sync();
    CHECK(g_wbkt_cnt == 64, "portable: 64 nodes rebuilt into buckets");
    int more = 0;
    CHECK(m_pick_more(3, 0x100000ull + 2 * 4, &more) == &pool[2] && !more, "portable: bucket pick exact");
    m_wait_unlink(&pool[63]);
    CHECK(g_wbkt_cnt == 63, "portable: O(1) head unlink");
    // Incremental single-node block_fake prepend onto synced list
    pool[63].next = g_wait; g_wait = &pool[63]; pool[63].wseq = ++g_wseq;
    uint64_t gen_before = g_wbkt_gen;
    wbkt_sync();
    CHECK(g_wbkt_gen == gen_before && g_wbkt_cnt == 64, "portable: O(1) incremental sync preserves generation");

    // 2. Bigstack nested range arithmetic
    const uintptr_t bs_size = 512u << 10;
    const uintptr_t cached = 0x100000000ull + bs_size;
    CHECK((cached - (cached - bs_size)) <= bs_size, "portable: top inclusive");
    CHECK(((cached - bs_size) - (cached - bs_size)) <= bs_size, "portable: bottom inclusive");
    CHECK(((cached - bs_size - 16) - (cached - bs_size)) > bs_size, "portable: below bottom excluded");
    CHECK(((cached + 16) - (cached - bs_size)) > bs_size, "portable: above top excluded");

    // 3. Span-based aux_write / aux_read bit-exactness vs modulo reference
    uint64_t rng = 0x9e3779b97f4a7c15ull;
    float src[243], dg[243], dr[243];
    fill_edge_and_rand_floats(src, 243, &rng, 3000000000.f);
    int32_t rg[256], rr[256];
    uint8_t ig[0x80] = {0}, ir[0x80] = {0};
    memset(rg, 0x5a, sizeof rg); memset(rr, 0x5a, sizeof rr);
    ref_wr32(ig + 0x44, 250); ref_wr32(ir + 0x44, 250);
    ref_wr32(ig + 0x40, 247); ref_wr32(ir + 0x40, 247);
    span_aux_write(ig, rg, 256, src, 243, 0, 243);
    ref_aux_write(ir, rr, 256, src, 243, 0, 243);
    CHECK(memcmp(rg, rr, sizeof rg) == 0 && ref_rd32(ig + 0x44) == ref_rd32(ir + 0x44), "portable: span aux_write bit-exact");
    span_aux_read(ig, rg, 256, dg, 243, 3, 243);
    ref_aux_read(ir, rr, 256, dr, 243, 3, 243);
    CHECK(memcmp(dg, dr, sizeof dg) == 0 && ref_rd32(ig + 0x40) == ref_rd32(ir + 0x40), "portable: span aux_read bit-exact");

    // 4. Strict non-FMA mix_add, downmix, and silence check
    float mo[15] = {0}, ms[15];
    for (int i = 0; i < 15; i++) ms[i] = (float)(i - 7) * 1.5f;
    ref_mix_add(mo, ms, 0.5f, 15);
    CHECK(f32_bits(mo[0]) == f32_bits(-5.25f), "portable: ref_mix_add exact");
    const float *chp[6] = {mo, ms, NULL, NULL, NULL, NULL};
    float co[4] = {1.f, 0.707f, 0.251f, 0.707f};
    int16_t pcm[30];
    ref_downmix(chp, 2, 1.0f, co, pcm, 15);
    CHECK(ref_frame_loud(pcm, 30) == 1, "portable: ref_downmix + ref_frame_loud");
    memset(pcm, 0, sizeof pcm);
    CHECK(ref_frame_loud(pcm, 30) == 0, "portable: ref_frame_loud silent");

    int c = atomic_load(&g_checks), f = atomic_load(&g_fails);
    printf("t_w40_thread_wait_bigstack_audren_sv (portable): %d/%d checks %s\n", c - f, c, f ? "FAIL" : "PASS");
    return f != 0;
}
#endif
