// Portable POSIX C11 concurrency & ThreadSanitizer regression suite for Wave 11 host fixes.
// Exercises the exact synchronization patterns hardened in hle_hid.c, hle_fs.c, and hle_thread.c
// under 16 threads without depending on Darwin-only Mach/GCD headers so it builds and passes on
// both Linux (Clang TSan / ASan+UBSan) and macOS.
//
// Build & verify:
//   clang -std=c11 -Wall -Wextra -Werror -fsanitize=thread -g -O1 -pthread t_w11_tsan.c -o t_w11_tsan && ./t_w11_tsan
//   clang -std=c11 -Wall -Wextra -Werror -fsanitize=address,undefined -g -O1 -pthread t_w11_tsan.c -o t_w11_asan && ./t_w11_asan

#define _POSIX_C_SOURCE 200809L
#include <pthread.h>
#include <sched.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

enum { W11_THREADS = 16 };

static void fail(const char *msg) {
    fprintf(stderr, "FAIL: %s\n", msg);
    exit(1);
}

// ---------------------------------------------------------------------------
// 1. Atomic lazy-init & mutex-serialized resettable init (ht_on, jcms_log_on,
//    dm_pad_map, ystorm_init/park_init, hle_bind_system_event)
// ---------------------------------------------------------------------------
typedef struct {
    int mode;
    uint64_t start;
    uint64_t cap;
} resettable_cfg_t;

static _Atomic int g_lazy_flag = -1;
static _Atomic int g_cfg_mode = -1;
static _Atomic uint64_t g_cfg_start = 500000;
static _Atomic uint64_t g_cfg_cap = 50000;
static pthread_mutex_t g_cfg_mu = PTHREAD_MUTEX_INITIALIZER;

static pthread_once_t g_map_once = PTHREAD_ONCE_INIT;
static int g_map_aux = 0;
static int g_map_val = 0;

static void map_init_once(void) {
    g_map_aux = 0x55aa;
    g_map_val = 0x1234;
}

static int lazy_flag_get(void) {
    int v = atomic_load_explicit(&g_lazy_flag, memory_order_relaxed);
    if (v < 0) {
        v = 1;
        atomic_store_explicit(&g_lazy_flag, v, memory_order_relaxed);
    }
    return v;
}

static resettable_cfg_t cfg_get(void) {
    int m = atomic_load_explicit(&g_cfg_mode, memory_order_acquire);
    if (m < 0) {
        pthread_mutex_lock(&g_cfg_mu);
        m = atomic_load_explicit(&g_cfg_mode, memory_order_acquire);
        if (m < 0) {
            atomic_store_explicit(&g_cfg_start, 250000, memory_order_relaxed);
            atomic_store_explicit(&g_cfg_cap, 25000, memory_order_relaxed);
            m = 2;
            atomic_store_explicit(&g_cfg_mode, m, memory_order_release);
        }
        pthread_mutex_unlock(&g_cfg_mu);
    }
    resettable_cfg_t out = {
        m,
        atomic_load_explicit(&g_cfg_start, memory_order_relaxed),
        atomic_load_explicit(&g_cfg_cap, memory_order_relaxed),
    };
    return out;
}

static void *w_lazy(void *arg) {
    int tid = (int)(uintptr_t)arg;
    for (int i = 0; i < 4000; i++) {
        if (lazy_flag_get() != 1) fail("lazy_flag mismatch");
        pthread_once(&g_map_once, map_init_once);
        if (g_map_val != 0x1234 || g_map_aux != 0x55aa) fail("pthread_once publication mismatch");
        resettable_cfg_t c = cfg_get();
        if (c.mode != 2 || c.start != 250000 || c.cap != 25000) fail("resettable cfg mismatch");
        if (tid == 0 && (i % 500 == 0)) {
            // Simulate test harness resetting mode under mutex (same as hle_thread.c test resets)
            pthread_mutex_lock(&g_cfg_mu);
            atomic_store_explicit(&g_cfg_mode, -1, memory_order_release);
            pthread_mutex_unlock(&g_cfg_mu);
        }
    }
    return NULL;
}

static void test_lazy_and_resettable_init(void) {
    pthread_t th[W11_THREADS];
    for (int i = 0; i < W11_THREADS; i++) pthread_create(&th[i], NULL, w_lazy, (void *)(uintptr_t)i);
    for (int i = 0; i < W11_THREADS; i++) pthread_join(th[i], NULL);
}

// ---------------------------------------------------------------------------
// 2. Mutex-snapshotted multi-field IMU env config (imu_env_reread vs imu_sample)
// ---------------------------------------------------------------------------
typedef struct {
    float acc_sign, gyro_sign;
    double noise_g, noise_dps;
    int perm[3];
    int sign[3];
    int det;
} imu_cfg_t;

static pthread_mutex_t g_imu_mu = PTHREAD_MUTEX_INITIALIZER;
static imu_cfg_t g_imu = {1.0f, 1.0f, 0.00005, 0.1, {0, 1, 2}, {1, 1, 1}, 1};

static void *w_imu(void *arg) {
    int tid = (int)(uintptr_t)arg;
    for (int i = 0; i < 4000; i++) {
        if (tid < 2) {
            imu_cfg_t c;
            if ((i & 1) == 0) {
                c = (imu_cfg_t){1.0f, 1.0f, 0.00005, 0.1, {0, 1, 2}, {1, 1, 1}, 1};
            } else {
                c = (imu_cfg_t){-1.0f, -1.0f, 0.00020, 0.4, {1, 2, 0}, {1, -1, -1}, 1};
            }
            pthread_mutex_lock(&g_imu_mu);
            g_imu = c;
            pthread_mutex_unlock(&g_imu_mu);
        } else {
            pthread_mutex_lock(&g_imu_mu);
            imu_cfg_t snap = g_imu;
            pthread_mutex_unlock(&g_imu_mu);
            // Cross-field consistency check: no torn mix between the two configs
            if (snap.acc_sign > 0.0f) {
                if (snap.gyro_sign <= 0.0f || snap.perm[0] != 0 || snap.noise_dps > 0.2)
                    fail("torn imu_cfg snapshot (positive)");
            } else {
                if (snap.gyro_sign >= 0.0f || snap.perm[0] != 1 || snap.noise_dps < 0.3)
                    fail("torn imu_cfg snapshot (negative)");
            }
            if (snap.det != 1) fail("imu_cfg det mismatch");
        }
    }
    return NULL;
}

static void test_imu_env_snapshot(void) {
    pthread_t th[W11_THREADS];
    for (int i = 0; i < W11_THREADS; i++) pthread_create(&th[i], NULL, w_imu, (void *)(uintptr_t)i);
    for (int i = 0; i < W11_THREADS; i++) pthread_join(th[i], NULL);
}

// ---------------------------------------------------------------------------
// 3. CAS bitmask update vs concurrent clear/read (g_benched in ctrl_support)
// ---------------------------------------------------------------------------
static _Atomic uint32_t g_benched = 0;

static void *w_benched(void *arg) {
    int tid = (int)(uintptr_t)arg;
    for (int i = 0; i < 6000; i++) {
        if (tid < 8) {
            uint32_t cur = atomic_load_explicit(&g_benched, memory_order_relaxed);
            uint32_t want;
            do {
                want = (cur & ~1u) | (uint32_t)(i & 1);
            } while (!atomic_compare_exchange_weak_explicit(
                &g_benched, &cur, want, memory_order_relaxed, memory_order_relaxed));
        } else if (tid < 12) {
            uint32_t bit = 1u << ((tid - 8) + 1);
            if (i & 1) atomic_fetch_or_explicit(&g_benched, bit, memory_order_relaxed);
            else atomic_fetch_and_explicit(&g_benched, ~bit, memory_order_relaxed);
        } else {
            uint32_t m = atomic_load_explicit(&g_benched, memory_order_relaxed);
            if (m & ~0x1fu) fail("g_benched unexpected upper bits");
        }
    }
    return NULL;
}

static void test_cas_bitmask(void) {
    pthread_t th[W11_THREADS];
    for (int i = 0; i < W11_THREADS; i++) pthread_create(&th[i], NULL, w_benched, (void *)(uintptr_t)i);
    for (int i = 0; i < W11_THREADS; i++) pthread_join(th[i], NULL);
}

// ---------------------------------------------------------------------------
// 4. Release/acquire mount table growth + atomic fmode[] + fslog publication
//    (hle_fs.c: g_nmnt, g_fmode[], g_fslog_ready)
// ---------------------------------------------------------------------------
enum { MAX_MNT = 256, MAX_FD = 256 };
typedef struct {
    uint64_t magic;
    int id;
} mnt_ent_t;

static mnt_ent_t g_mnt[MAX_MNT];
static _Atomic int g_nmnt = 0;
static pthread_mutex_t g_mnt_mu = PTHREAD_MUTEX_INITIALIZER;
static _Atomic uint8_t g_fmode[MAX_FD];
static _Atomic int g_fslog_ready = 0;
static uint64_t g_fslog_val = 0;
static pthread_mutex_t g_fslog_mu = PTHREAD_MUTEX_INITIALIZER;

static void fslog_publish(void) {
    if (atomic_load_explicit(&g_fslog_ready, memory_order_acquire)) return;
    pthread_mutex_lock(&g_fslog_mu);
    if (!atomic_load_explicit(&g_fslog_ready, memory_order_relaxed)) {
        g_fslog_val = 0xfeedfacecafebeefull;
        atomic_store_explicit(&g_fslog_ready, 1, memory_order_release);
    }
    pthread_mutex_unlock(&g_fslog_mu);
}

static void *w_fs(void *arg) {
    int tid = (int)(uintptr_t)arg;
    for (int i = 0; i < 3000; i++) {
        if (tid == 0 && i < MAX_MNT) {
            pthread_mutex_lock(&g_mnt_mu);
            int idx = atomic_load_explicit(&g_nmnt, memory_order_relaxed);
            if (idx < MAX_MNT) {
                g_mnt[idx].magic = 0xabcdef0000000000ull | (uint64_t)idx;
                g_mnt[idx].id = idx;
                atomic_store_explicit(&g_nmnt, idx + 1, memory_order_release);
            }
            pthread_mutex_unlock(&g_mnt_mu);
        } else if (tid < 5) {
            int n = atomic_load_explicit(&g_nmnt, memory_order_acquire);
            for (int k = n > 8 ? n - 8 : 0; k < n; k++) {
                if (g_mnt[k].id != k || g_mnt[k].magic != (0xabcdef0000000000ull | (uint64_t)k))
                    fail("mount entry not published before g_nmnt release");
            }
        } else if (tid < 10) {
            int fd = (tid * 17 + i) % MAX_FD;
            atomic_store_explicit(&g_fmode[fd], (uint8_t)((i & 3) + 1), memory_order_relaxed);
            uint8_t m = atomic_load_explicit(&g_fmode[fd], memory_order_relaxed);
            if (m > 4) fail("g_fmode out of range");
        } else {
            if (tid == 10 && i == 10) fslog_publish();
            if (atomic_load_explicit(&g_fslog_ready, memory_order_acquire)) {
                if (g_fslog_val != 0xfeedfacecafebeefull) fail("g_fslog_val not visible after acquire");
            }
        }
    }
    return NULL;
}

static void test_fs_table_and_fmode(void) {
    pthread_t th[W11_THREADS];
    for (int i = 0; i < W11_THREADS; i++) pthread_create(&th[i], NULL, w_fs, (void *)(uintptr_t)i);
    for (int i = 0; i < W11_THREADS; i++) pthread_join(th[i], NULL);
    if (atomic_load_explicit(&g_nmnt, memory_order_acquire) != MAX_MNT) fail("g_nmnt final count");
}

// ---------------------------------------------------------------------------
// 5. Single-writer relaxed telemetry + atomic nhand (hle_thread.c)
// ---------------------------------------------------------------------------
#define STAT_LOAD(f)   __atomic_load_n(&(f), __ATOMIC_RELAXED)
#define STAT_ADD(f, d) __atomic_store_n(&(f), __atomic_load_n(&(f), __ATOMIC_RELAXED) + (uint64_t)(d), __ATOMIC_RELAXED)

enum { NGUEST = 12, NOBS = 4, ITERS_PER_GUEST = 8000 };

typedef struct {
    uint64_t nyield, nyield_seen;
    uint64_t tight_ns, tight_ns_seen;
    uint64_t ys_hist[6], ys_hist_seen[6];
    uint64_t nsleep, nsleep_seen;
    uint64_t nho, nho_seen;
    int ho_svc;
    int nhand;
    int host_owned;
} sim_thr_t;

static sim_thr_t g_thr[NGUEST];
static pthread_mutex_t g_G = PTHREAD_MUTEX_INITIALIZER;
static _Atomic int g_guests_done = 0;
static _Atomic uint64_t g_obs_yield_sum = 0;

static void *w_thr(void *arg) {
    int tid = (int)(uintptr_t)arg;
    if (tid < NGUEST) {
        sim_thr_t *me = &g_thr[tid];
        pthread_mutex_lock(&g_G);
        me->host_owned = (tid & 1);
        pthread_mutex_unlock(&g_G);
        for (int i = 0; i < ITERS_PER_GUEST; i++) {
            STAT_ADD(me->nyield, 1);
            STAT_ADD(me->tight_ns, 50);
            STAT_ADD(me->ys_hist[i % 6], 1);
            if ((i & 7) == 0) STAT_ADD(me->nsleep, 1);
            if ((i & 31) == 0) {
                STAT_ADD(me->nho, 1);
                __atomic_store_n(&me->ho_svc, 0x0b, __ATOMIC_RELAXED);
            }
            if (__atomic_load_n(&me->nhand, __ATOMIC_RELAXED)) {
                pthread_mutex_lock(&g_G);
                __atomic_store_n(&me->nhand, 0, __ATOMIC_RELAXED);
                pthread_mutex_unlock(&g_G);
            }
        }
        atomic_fetch_add_explicit(&g_guests_done, 1, memory_order_release);
    } else {
        while (atomic_load_explicit(&g_guests_done, memory_order_acquire) < NGUEST) {
            pthread_mutex_lock(&g_G);
            for (int k = 0; k < NGUEST; k++) {
                sim_thr_t *t = &g_thr[k];
                uint64_t ny = STAT_LOAD(t->nyield);
                if (ny < t->nyield_seen) fail("non-monotonic nyield");
                uint64_t dy = ny - t->nyield_seen;
                t->nyield_seen = ny;
                atomic_fetch_add_explicit(&g_obs_yield_sum, dy, memory_order_relaxed);

                uint64_t tn = STAT_LOAD(t->tight_ns);
                if (tn < t->tight_ns_seen) fail("non-monotonic tight_ns");
                t->tight_ns_seen = tn;

                for (int b = 0; b < 6; b++) {
                    uint64_t hv = STAT_LOAD(t->ys_hist[b]);
                    if (hv < t->ys_hist_seen[b]) fail("non-monotonic ys_hist");
                    t->ys_hist_seen[b] = hv;
                }
                int svc = __atomic_load_n(&t->ho_svc, __ATOMIC_RELAXED);
                if (svc != 0 && svc != 0x0b) fail("corrupt ho_svc");
                if (t->host_owned == 0 && (k & 1) == 0) {
                    __atomic_store_n(&t->nhand, 1, __ATOMIC_RELAXED);
                }
            }
            pthread_mutex_unlock(&g_G);
            sched_yield();
        }
    }
    return NULL;
}

static void test_telemetry_and_nhand(void) {
    pthread_t th[W11_THREADS];
    for (int i = 0; i < W11_THREADS; i++) pthread_create(&th[i], NULL, w_thr, (void *)(uintptr_t)i);
    for (int i = 0; i < W11_THREADS; i++) pthread_join(th[i], NULL);
    // Final sweep under G must account for 100% of guest yields
    pthread_mutex_lock(&g_G);
    for (int k = 0; k < NGUEST; k++) {
        uint64_t ny = STAT_LOAD(g_thr[k].nyield);
        atomic_fetch_add_explicit(&g_obs_yield_sum, ny - g_thr[k].nyield_seen, memory_order_relaxed);
        g_thr[k].nyield_seen = ny;
    }
    pthread_mutex_unlock(&g_G);
    uint64_t total = atomic_load_explicit(&g_obs_yield_sum, memory_order_relaxed);
    if (total != (uint64_t)NGUEST * ITERS_PER_GUEST) fail("lost yield count in final sweep");
}

// ---------------------------------------------------------------------------
// 6. Generation-counter spin-wait / wake (dm_spin.h pattern)
// ---------------------------------------------------------------------------
enum { SPIN_STEPS = 256 };
static _Atomic uint64_t g_gen = 0;
static uint64_t g_payload[SPIN_STEPS + 1];

static void *w_spin(void *arg) {
    int tid = (int)(uintptr_t)arg;
    if (tid == 0) {
        for (uint64_t step = 1; step <= SPIN_STEPS; step++) {
            g_payload[step] = step * 0x10101ull;
            atomic_store_explicit(&g_gen, step, memory_order_release);
            sched_yield();
        }
    } else {
        uint64_t seen = 0;
        while (seen < SPIN_STEPS) {
            uint64_t cur = atomic_load_explicit(&g_gen, memory_order_acquire);
            if (cur > seen) {
                for (uint64_t s = seen + 1; s <= cur; s++) {
                    if (g_payload[s] != s * 0x10101ull) fail("spin payload visibility violation");
                }
                seen = cur;
            } else {
                sched_yield();
            }
        }
    }
    return NULL;
}

static void test_spin_wait_wake(void) {
    pthread_t th[W11_THREADS];
    for (int i = 0; i < W11_THREADS; i++) pthread_create(&th[i], NULL, w_spin, (void *)(uintptr_t)i);
    for (int i = 0; i < W11_THREADS; i++) pthread_join(th[i], NULL);
}

int main(void) {
    test_lazy_and_resettable_init();
    test_imu_env_snapshot();
    test_cas_bitmask();
    test_fs_table_and_fmode();
    test_telemetry_and_nhand();
    test_spin_wait_wake();
    printf("t_w11_tsan: PASS (6/6 16-thread concurrency checks)\n");
    return 0;
}
