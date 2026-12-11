// Wave 33 Track 2 (W33-2) unit, concurrency, and benchmark suite:
//   1. Dirty-page tracker O(log N) address-index adoption in nvn_dirty_open,
//      find_prefix_locked, next_range_start_locked (protect_span), and pin_prefix.
//   2. ARM64 NEON vectorization of 5.1 -> stereo Q15 downmix (dm_audio_downmix_6to2_s16)
//      and PCM16 volume scaling (dm_audio_scale_vol_s16) in hle_audio.c.
//
// Builds and runs on BOTH:
//   - macOS ARM64 (`make -C dm/host/tests GAME=<id> w33-dirty-audio-neon`):
//     directly #includes ../hle_audio.c and ../../gfx/nvn/nvn_dirty.c.
//   - Windows Clang 23 / Linux (`clang -std=c11 -O2 -g -Wall -Wextra -Werror
//     -fsanitize=address,undefined -fno-sanitize-recover=all`):
//     portable C11 harness exercising the exact audio math and dirty-index algorithms.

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
#include <pthread.h>
#include <time.h>
#endif

#include <float.h>
#include <math.h>
#include <stdatomic.h>
#include <stdbool.h>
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

// ============================================================================
// Platform glue & real implementation inclusion
// ============================================================================
#if defined(__APPLE__)
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>

#include "../hle_audio.c"
#include "../../gfx/nvn/nvn_dirty.c"

__thread _Atomic int dm_host_work;
uint64_t now_ns(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (uint64_t)t.tv_sec * 1000000000ull + (uint64_t)t.tv_nsec;
}
static struct { const void *k; void *v; } g_om[8];
void *objmap_get(const void *k) { for (int i = 0; i < 8; i++) if (g_om[i].k == k) return g_om[i].v; return NULL; }
void objmap_put(const void *k, void *v) { for (int i = 0; i < 8; i++) if (!g_om[i].k) { g_om[i].k = k; g_om[i].v = v; return; } }
void *objmap_del(const void *k) { for (int i = 0; i < 8; i++) if (g_om[i].k == k) { g_om[i].k = NULL; return g_om[i].v; } return NULL; }
void hle_signal_system_event(void *g) { (void)g; }
int hle_signal_bound_system_event(void *g) { (void)g; return 1; }
void hle_bind_system_event(void *g, int autoclear) { (void)g; (void)autoclear; }
module_t *module_of(const void *p) { (void)p; return NULL; }
int dm_guest_as_contains(uintptr_t a) { (void)a; return 0; }
void dm_host_helper_qos(qos_class_t q) { (void)q; }
void dm_audio_device_changed(void) {}

static int (*g_test_fault_hook)(void *, int, void *);
static void (*g_test_write_prep)(void *, size_t);
void dm_fault_hook_register(int (*fn)(void *, int, void *)) { g_test_fault_hook = fn; }
void dm_guest_write_prep_register(void (*fn)(void *, size_t)) { g_test_write_prep = fn; }

static uint64_t mono_ns(void) { return now_ns(); }
typedef pthread_t p_thread_t;
static int p_thread_create(p_thread_t *t, void *(*fn)(void *), void *arg) { return pthread_create(t, NULL, fn, arg); }
static void p_thread_join(p_thread_t t) { pthread_join(t, NULL); }

#else
// Portable C11 timing & threading for Windows / Linux
#ifdef _WIN32
typedef SRWLOCK p_mutex_t;
typedef HANDLE p_thread_t;
#define P_MUTEX_INIT SRWLOCK_INIT
static inline void p_mutex_lock(p_mutex_t *m) { AcquireSRWLockExclusive(m); }
static inline void p_mutex_unlock(p_mutex_t *m) { ReleaseSRWLockExclusive(m); }
static inline void p_yield(void) { SwitchToThread(); }
static uint64_t mono_ns(void) {
    static LARGE_INTEGER freq;
    if (!freq.QuadPart) QueryPerformanceFrequency(&freq);
    LARGE_INTEGER now;
    QueryPerformanceCounter(&now);
    uint64_t q = (uint64_t)now.QuadPart, f = (uint64_t)freq.QuadPart;
    return (q / f) * UINT64_C(1000000000) + ((q % f) * UINT64_C(1000000000)) / f;
}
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
    a->fn = fn;
    a->arg = arg;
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
#include <sched.h>
typedef pthread_mutex_t p_mutex_t;
typedef pthread_t p_thread_t;
#define P_MUTEX_INIT PTHREAD_MUTEX_INITIALIZER
static inline void p_mutex_lock(p_mutex_t *m) { pthread_mutex_lock(m); }
static inline void p_mutex_unlock(p_mutex_t *m) { pthread_mutex_unlock(m); }
static inline void p_yield(void) { sched_yield(); }
static uint64_t mono_ns(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (uint64_t)t.tv_sec * UINT64_C(1000000000) + (uint64_t)t.tv_nsec;
}
static int p_thread_create(p_thread_t *t, void *(*fn)(void *), void *arg) { return pthread_create(t, NULL, fn, arg); }
static void p_thread_join(p_thread_t t) { pthread_join(t, NULL); }
#endif

// Portable exact replicas of the W33-2 hle_audio.c kernels
static void dm_audio_scale_vol_s16(int16_t *s16, uint64_t ns, uint32_t vb) {
    if (vb == 0x3f800000u || !ns) return;
    float v; memcpy(&v, &vb, 4);
    if (!isfinite(v) || v <= 0.f) {
        memset(s16, 0, (size_t)ns * sizeof(int16_t));
        return;
    }
    uint64_t i = 0;
    for (; i + 8 <= ns; i += 8) {
        for (uint64_t k = 0; k < 8; k++) {
            float x = (float)s16[i + k] * v;
            x = x < -32768.f ? -32768.f : x;
            x = x > 32767.f ? 32767.f : x;
            int32_t qi = (int32_t)x;
            s16[i + k] = (int16_t)(qi > 32767 ? 32767 : qi < -32768 ? -32768 : qi);
        }
    }
    for (; i < ns; i++) {
        float x = (float)s16[i] * v;
        s16[i] = (int16_t)(x > 32767.f ? 32767.f : x < -32768.f ? -32768.f : x);
    }
}

static void dm_audio_downmix_6to2_s16(int16_t *out, const int16_t *src, uint64_t frames) {
    enum { CF = 32768, CC = 23167, CL = 8224, CB = 23167 };
    uint64_t i = 0;
    if ((((uintptr_t)src) & 3u) == 0) {
        // Exercises the exact overflow-free 32-bit identity used by the ARM64 NEON path
        for (; i + 8 <= frames; i += 8) {
            for (uint64_t k = 0; k < 8; k++) {
                const int16_t *p = src + 6 * (i + k);
                int32_t c = (int32_t)p[2] * CC + (int32_t)p[3] * CL;
                int32_t l = (int32_t)p[0] + ((c + (int32_t)p[4] * CB) >> 15);
                int32_t r = (int32_t)p[1] + ((c + (int32_t)p[5] * CB) >> 15);
                out[2 * (i + k)]     = (int16_t)(l > 32767 ? 32767 : l < -32768 ? -32768 : l);
                out[2 * (i + k) + 1] = (int16_t)(r > 32767 ? 32767 : r < -32768 ? -32768 : r);
            }
        }
    }
    for (; i < frames; i++) {
        const int16_t *p = src + 6 * i;
        int64_t c = (int64_t)p[2] * CC + (int64_t)p[3] * CL;
        int64_t l = ((int64_t)p[0] * CF + c + (int64_t)p[4] * CB) >> 15;
        int64_t r = ((int64_t)p[1] * CF + c + (int64_t)p[5] * CB) >> 15;
        out[2 * i]     = (int16_t)(l > 32767 ? 32767 : l < -32768 ? -32768 : l);
        out[2 * i + 1] = (int16_t)(r > 32767 ? 32767 : r < -32768 ? -32768 : r);
    }
}

// Portable exact model of nvn_dirty.c's index + W33-2 functions (for Windows/Linux ASan+UBSan testing)
enum { IDX_HITS = 32, IDX_TRIES = 8, MAX_RANGE = 8192 };
enum { PG_NONE = 0, PG_PROT = 1, PG_BUSY = 2, PG_OPEN = 3 };
static const uintptr_t g_pg = 16384, g_shift = 14;

typedef struct {
    _Atomic uintptr_t base;
    _Atomic uintptr_t end;
    uintptr_t mem;
    _Atomic uint8_t *state;
    size_t cap;
    _Atomic int live;
    _Atomic int pins;
} range_t;

typedef struct { _Atomic uintptr_t base, end, maxend; _Atomic uint32_t slot; } ient_t;
typedef struct { _Atomic uint64_t seq; _Atomic uint32_t n; ient_t *e; } idx_t;

static range_t g_ranges[MAX_RANGE];
static _Atomic int g_nr;
static _Atomic int g_live;
static _Atomic uint64_t g_range_epoch;
static p_mutex_t g_slot_mu = P_MUTEX_INIT;
static idx_t g_idx[2];
static ient_t g_idx_buf[2][MAX_RANGE];
static _Atomic int g_idx_cur;
static _Atomic int g_idx_on;

typedef struct { range_t *r; uintptr_t p; } open_pg;
static open_pg g_open[4096];
static size_t g_nopen;

static inline range_t *rg(int i) { return &g_ranges[i]; }
static inline uintptr_t rb(range_t *r) { return atomic_load_explicit(&r->base, memory_order_relaxed); }
static inline uintptr_t re(range_t *r) { return atomic_load_explicit(&r->end, memory_order_relaxed); }
static inline int live_at(int i) { return atomic_load_explicit(&rg(i)->live, memory_order_acquire); }
static inline uintptr_t ild(_Atomic uintptr_t *v) { return atomic_load_explicit(v, memory_order_relaxed); }
static inline void ist(_Atomic uintptr_t *v, uintptr_t x) { atomic_store_explicit(v, x, memory_order_relaxed); }

static int pin(range_t *r) {
    atomic_fetch_add(&r->pins, 1);
    if (atomic_load(&r->live)) return 1;
    atomic_fetch_sub_explicit(&r->pins, 1, memory_order_release);
    return 0;
}
static void unpin(range_t *r) { atomic_fetch_sub_explicit(&r->pins, 1, memory_order_release); }

static int sort_hits(uint32_t *hit, int k) {
    if (k <= 1) return k;
    for (int i = 1; i < k; i++) {
        uint32_t v = hit[i];
        int j = i;
        while (j > 0 && hit[j - 1] > v) {
            hit[j] = hit[j - 1];
            j--;
        }
        hit[j] = v;
    }
    int u = 1;
    for (int i = 1; i < k; i++) {
        if (hit[i] != hit[u - 1]) hit[u++] = hit[i];
    }
    return u;
}

static int idx_find(uintptr_t a, uintptr_t e, uint32_t *hit) {
    if (!atomic_load_explicit(&g_idx_on, memory_order_acquire)) return -1;
    if (e <= a) return 0;
    for (int tries = 0; tries < IDX_TRIES; tries++) {
        idx_t *x = &g_idx[atomic_load_explicit(&g_idx_cur, memory_order_acquire) & 1];
        uint64_t s = atomic_load_explicit(&x->seq, memory_order_acquire);
        if (s & 1) continue;
        uint32_t n = atomic_load_explicit(&x->n, memory_order_relaxed);
        if (n > MAX_RANGE) continue;
        uint32_t lo = 0, hi = n;
        while (lo < hi) {
            uint32_t m = lo + (hi - lo) / 2;
            if (ild(&x->e[m].base) < e) lo = m + 1;
            else hi = m;
        }
        int k = 0, over = 0;
        for (uint32_t j = lo; j-- > 0; ) {
            if (ild(&x->e[j].maxend) <= a) break;
            if (ild(&x->e[j].end) > a) {
                if (k == IDX_HITS) { over = 1; break; }
                hit[k++] = atomic_load_explicit(&x->e[j].slot, memory_order_relaxed);
            }
        }
        atomic_thread_fence(memory_order_acquire);
        if (atomic_load_explicit(&x->seq, memory_order_relaxed) != s) continue;
        return over ? -1 : k;
    }
    return -1;
}

static void idx_edit(int add, uint32_t slot, uintptr_t base, uintptr_t end) {
    if (!atomic_load_explicit(&g_idx_on, memory_order_relaxed)) return;
    int c = atomic_load_explicit(&g_idx_cur, memory_order_relaxed) & 1;
    idx_t *src = &g_idx[c], *dst = &g_idx[!c];
    uint32_t n = atomic_load_explicit(&src->n, memory_order_relaxed), m = 0;
    uint64_t s = atomic_load_explicit(&dst->seq, memory_order_relaxed);
    atomic_store_explicit(&dst->seq, s + 1, memory_order_relaxed);
    atomic_thread_fence(memory_order_release);
    uintptr_t mx = 0;
    int put = !add;
    for (uint32_t i = 0; i <= n; i++) {
        uintptr_t b = i < n ? ild(&src->e[i].base) : UINTPTR_MAX;
        uint32_t sl = i < n ? atomic_load_explicit(&src->e[i].slot, memory_order_relaxed) : 0;
        if (!put && (b > base || (b == base && sl > slot) || i == n)) {
            put = 1;
            mx = end > mx ? end : mx;
            ist(&dst->e[m].base, base);
            ist(&dst->e[m].end, end);
            ist(&dst->e[m].maxend, mx);
            atomic_store_explicit(&dst->e[m].slot, slot, memory_order_relaxed);
            m++;
        }
        if (i == n) break;
        if (!add && sl == slot) continue;
        uintptr_t en = ild(&src->e[i].end);
        mx = en > mx ? en : mx;
        ist(&dst->e[m].base, b);
        ist(&dst->e[m].end, en);
        ist(&dst->e[m].maxend, mx);
        atomic_store_explicit(&dst->e[m].slot, sl, memory_order_relaxed);
        m++;
    }
    atomic_store_explicit(&dst->n, m, memory_order_relaxed);
    atomic_store_explicit(&dst->seq, s + 2, memory_order_release);
    atomic_store_explicit(&g_idx_cur, !c, memory_order_release);
}

static void model_init_idx(void) {
    if (!g_idx[0].e) {
        g_idx[0].e = g_idx_buf[0];
        g_idx[1].e = g_idx_buf[1];
        atomic_store_explicit(&g_idx_on, 1, memory_order_release);
    }
}

static void nvn_dirty_add_range(const void *mem, size_t size) {
    if (!mem || !size || (uintptr_t)mem + size < (uintptr_t)mem || (uintptr_t)mem + size > UINTPTR_MAX - (g_pg - 1)) return;
    p_mutex_lock(&g_slot_mu);
    model_init_idx();
    int n = atomic_load(&g_nr), slot = -1;
    for (int i = 0; i < n; i++) if (!live_at(i)) { slot = i; break; }
    if (slot < 0) {
        if (n >= MAX_RANGE) { p_mutex_unlock(&g_slot_mu); return; }
        slot = n;
    }
    atomic_fetch_add(&g_range_epoch, 1);
    atomic_fetch_add(&g_live, 1);
    range_t *r = rg(slot);
    while (atomic_load(&r->pins)) p_yield();
    uintptr_t base = (uintptr_t)mem & ~(g_pg - 1);
    uintptr_t end = ((uintptr_t)mem + size + g_pg - 1) & ~(g_pg - 1);
    size_t np = (end - base) >> g_shift;
    if (r->cap < np) {
        free((void *)r->state);
        r->state = (_Atomic uint8_t *)calloc(np, 1);
        r->cap = np;
    } else if (r->state) {
        memset((void *)r->state, 0, np);
    }
    atomic_store_explicit(&r->base, base, memory_order_relaxed);
    atomic_store_explicit(&r->end, end, memory_order_relaxed);
    r->mem = (uintptr_t)mem;
    if (slot == n) atomic_store(&g_nr, n + 1);
    atomic_store_explicit(&r->live, 1, memory_order_release);
    idx_edit(1, (uint32_t)slot, base, end);
    atomic_fetch_add(&g_range_epoch, 1);
    p_mutex_unlock(&g_slot_mu);
}

static void nvn_dirty_remove_range(const void *mem) {
    p_mutex_lock(&g_slot_mu);
    range_t *r = NULL;
    int n = atomic_load(&g_nr), slot = -1;
    for (int i = 0; i < n && !r; i++) if (live_at(i) && rg(i)->mem == (uintptr_t)mem) { r = rg(i); slot = i; }
    if (r) {
        atomic_fetch_add(&g_range_epoch, 1);
        atomic_store(&r->live, 0);
        idx_edit(0, (uint32_t)slot, 0, 0);
        atomic_fetch_sub(&g_live, 1);
        atomic_fetch_add(&g_range_epoch, 1);
    }
    p_mutex_unlock(&g_slot_mu);
}

static range_t *find_span(uintptr_t start, size_t length) {
    uintptr_t end = start + length;
    if (!length || end < start) return NULL;
    uint64_t epoch = atomic_load_explicit(&g_range_epoch, memory_order_acquire);
    if (!(epoch & 1)) {
        uint32_t hit[IDX_HITS];
        int k = idx_find(start, end, hit), n = atomic_load(&g_nr);
        if (k >= 0) {
            int best = -1;
            for (int j = 0; j < k; j++) {
                int slot = (int)hit[j];
                if (slot >= n || (best >= 0 && slot >= best) || !live_at(slot)) continue;
                range_t *range = rg(slot);
                if (start >= rb(range) && end <= re(range)) best = slot;
            }
            if (atomic_load_explicit(&g_range_epoch, memory_order_acquire) == epoch)
                return best < 0 ? NULL : rg(best);
        }
    }
    int n = atomic_load(&g_nr);
    for (int slot = 0; slot < n; slot++) {
        range_t *range = rg(slot);
        if (!live_at(slot)) continue;
        if (start >= rb(range) && end <= re(range)) return range;
    }
    return NULL;
}

static void open_slot_locked(int sl, uintptr_t a, uintptr_t e) {
    range_t *r = rg(sl);
    if (!live_at(sl) || e <= rb(r) || a >= re(r)) return;
    uintptr_t lo = a > rb(r) ? a : rb(r), hi = e < re(r) ? e : re(r);
    uintptr_t p = (lo - rb(r)) >> g_shift, q = (hi - 1 - rb(r)) >> g_shift;
    for (uintptr_t i = p; i <= q; i++) {
        uint8_t st = atomic_load(&r->state[i]);
        if (st == PG_PROT && atomic_compare_exchange_strong(&r->state[i], &st, PG_BUSY)) {
            if (g_nopen < 4096) g_open[g_nopen++] = (open_pg){ r, i };
        }
    }
}

static void nvn_dirty_open(const void *addr, size_t len) {
    p_mutex_lock(&g_slot_mu);
    g_nopen = 0;
    uintptr_t a = (uintptr_t)addr, e = a + len;
    int n = atomic_load(&g_nr);
    if (len && e > a) {
        uint32_t hit[IDX_HITS];
        int k = idx_find(a, e, hit);
        if (k >= 0) {
            k = sort_hits(hit, k);
            for (int j = 0; j < k; j++) {
                int sl = (int)hit[j];
                if (sl < n) open_slot_locked(sl, a, e);
            }
        } else {
            for (int sl = 0; sl < n; sl++) open_slot_locked(sl, a, e);
        }
    }
    for (size_t j = 0; j < g_nopen; j++)
        atomic_store(&g_open[j].r->state[g_open[j].p], PG_OPEN);
}

static void nvn_dirty_close(void) {
    for (size_t j = 0; j < g_nopen; j++)
        atomic_store(&g_open[j].r->state[g_open[j].p], PG_PROT);
    g_nopen = 0;
    p_mutex_unlock(&g_slot_mu);
}

static range_t *find_prefix_locked(uintptr_t cur, uintptr_t end) {
    range_t *best = NULL;
    uintptr_t best_end = 0;
    int n = atomic_load(&g_nr);
    if (cur + 1 > cur) {
        uint32_t hit[IDX_HITS];
        int k = idx_find(cur, cur + 1, hit);
        if (k >= 0) {
            k = sort_hits(hit, k);
            for (int j = 0; j < k; j++) {
                int sl = (int)hit[j];
                if (sl >= n || !live_at(sl)) continue;
                range_t *r = rg(sl);
                uintptr_t b = rb(r), e = re(r);
                if (cur < b || cur >= e) continue;
                if (e >= end) return r;
                if (e > best_end) { best = r; best_end = e; }
            }
            return best;
        }
    }
    for (int i = 0; i < n; i++) {
        range_t *r = rg(i);
        if (!live_at(i)) continue;
        uintptr_t b = rb(r), e = re(r);
        if (cur < b || cur >= e) continue;
        if (e >= end) return r;
        if (e > best_end) { best = r; best_end = e; }
    }
    return best;
}

static uintptr_t next_range_start_locked(uintptr_t cur, uintptr_t end) {
    uintptr_t next = end;
    int n = atomic_load(&g_nr);
    if (atomic_load_explicit(&g_idx_on, memory_order_relaxed)) {
        idx_t *x = &g_idx[atomic_load_explicit(&g_idx_cur, memory_order_relaxed) & 1];
        uint32_t xn = atomic_load_explicit(&x->n, memory_order_relaxed);
        uint32_t lo = 0, hi = xn;
        while (lo < hi) {
            uint32_t m = lo + (hi - lo) / 2;
            if (ild(&x->e[m].base) <= cur) lo = m + 1;
            else hi = m;
        }
        for (uint32_t j = lo; j < xn && ild(&x->e[j].base) < next; j++) {
            int sl = (int)atomic_load_explicit(&x->e[j].slot, memory_order_relaxed);
            if (sl >= n || !live_at(sl)) continue;
            uintptr_t b = rb(rg(sl));
            if (b > cur && b < next) { next = b; break; }
        }
        return next;
    }
    for (int i = 0; i < n; i++) {
        range_t *c = rg(i);
        if (!live_at(i)) continue;
        uintptr_t b = rb(c);
        if (b > cur && b < next) next = b;
    }
    return next;
}

static range_t *pin_prefix(uintptr_t cur, uintptr_t end) {
    for (int tries = 0; tries < 4; tries++) {
        uint64_t epoch = atomic_load_explicit(&g_range_epoch, memory_order_acquire);
        if (!(epoch & 1) && cur + 1 > cur) {
            uint32_t hit[IDX_HITS];
            int k = idx_find(cur, cur + 1, hit), n = atomic_load(&g_nr);
            if (k >= 0) {
                k = sort_hits(hit, k);
                range_t *best = NULL;
                uintptr_t best_end = 0;
                for (int j = 0; j < k; j++) {
                    int sl = (int)hit[j];
                    if (sl >= n || !live_at(sl)) continue;
                    range_t *r = rg(sl);
                    uintptr_t b = rb(r), e = re(r);
                    if (cur < b || cur >= e) continue;
                    if (e >= end) { best = r; break; }
                    if (e > best_end) { best = r; best_end = e; }
                }
                if (atomic_load_explicit(&g_range_epoch, memory_order_acquire) == epoch) {
                    if (!best) return NULL;
                    if (pin(best)) {
                        if (cur >= rb(best) && cur < re(best)) return best;
                        unpin(best);
                    }
                    continue;
                }
            }
        }
        range_t *best = NULL;
        uintptr_t best_end = 0;
        int n = atomic_load(&g_nr);
        for (int i = 0; i < n; i++) {
            range_t *r = rg(i);
            if (!live_at(i)) continue;
            uintptr_t b = rb(r), e = re(r);
            if (cur < b || cur >= e) continue;
            if (e >= end) { best = r; break; }
            if (e > best_end) { best = r; best_end = e; }
        }
        if (!best) return NULL;
        if (pin(best)) {
            if (cur >= rb(best) && cur < re(best)) return best;
            unpin(best);
        }
    }
    return NULL;
}

static int nvn_dirty_tracked(const void *addr, size_t len) {
    if (!len) return 0;
    uintptr_t a = (uintptr_t)addr;
    if (find_span(a, len)) return 1;
    uintptr_t end = a + len;
    if (end < a) return 0;
    for (uintptr_t cur = a; cur < end; ) {
        range_t *r = pin_prefix(cur, end);
        if (!r) return 0;
        uintptr_t next = re(r);
        unpin(r);
        cur = next < end ? next : end;
    }
    return 1;
}

static void nvn_dirty_protect(const void *addr, size_t len) {
    if (!len) return;
    uintptr_t a = (uintptr_t)addr, end = a + len;
    if (end < a) return;
    p_mutex_lock(&g_slot_mu);
    range_t *r = find_span(a, len);
    if (r) {
        uintptr_t p = (a - rb(r)) >> g_shift, q = (end - 1 - rb(r)) >> g_shift;
        for (uintptr_t i = p; i <= q; i++) atomic_store(&r->state[i], PG_PROT);
    } else {
        for (uintptr_t cur = a; cur < end; ) {
            r = find_prefix_locked(cur, end);
            if (!r) {
                cur = next_range_start_locked(cur, end);
                continue;
            }
            uintptr_t next = re(r);
            if (next > end) next = end;
            uintptr_t p = (cur - rb(r)) >> g_shift, q = (next - 1 - rb(r)) >> g_shift;
            for (uintptr_t i = p; i <= q; i++) atomic_store(&r->state[i], PG_PROT);
            cur = next;
        }
    }
    p_mutex_unlock(&g_slot_mu);
}

static void model_cleanup_ranges(void) {
    int n = atomic_load(&g_nr);
    for (int i = 0; i < n; i++) {
        free((void *)g_ranges[i].state);
        g_ranges[i].state = NULL;
        g_ranges[i].cap = 0;
    }
}
#endif

// ============================================================================
// Reference scalar audio routines (exact pre-W33-2 formulas, no auto-vec hint)
// ============================================================================
static uint64_t xorshift64(uint64_t *s) {
    uint64_t x = *s;
    x ^= x << 13;
    x ^= x >> 7;
    x ^= x << 17;
    *s = x;
    return x;
}

static uint32_t flt_bits(float v) {
    uint32_t u = 0;
    memcpy(&u, &v, 4);
    return u;
}

#if defined(__clang__)
__attribute__((noinline))
#endif
static void ref_scale_vol_s16(int16_t *s16, uint64_t ns, uint32_t vb) {
    if (vb == 0x3f800000u || !ns) return;
    float v; memcpy(&v, &vb, 4);
    if (!isfinite(v) || v < 0.f) v = 0.f;
#if defined(__clang__)
    #pragma clang loop vectorize(disable) interleave(disable)
#endif
    for (uint64_t i = 0; i < ns; i++) {
        float x = (float)s16[i] * v;
        if (isnan(x)) x = 0.f;
        s16[i] = (int16_t)(x > 32767.f ? 32767.f : x < -32768.f ? -32768.f : x);
    }
}

#if defined(__clang__)
__attribute__((noinline))
#endif
static void ref_downmix_6to2_s16(int16_t *out, const int16_t *src, uint64_t frames) {
    enum { CF = 32768, CC = 23167, CL = 8224, CB = 23167 };
#if defined(__clang__)
    #pragma clang loop vectorize(disable) interleave(disable)
#endif
    for (uint64_t i = 0; i < frames; i++) {
        const int16_t *p = src + 6 * i;
        int64_t c = (int64_t)p[2] * CC + (int64_t)p[3] * CL;
        int64_t l = ((int64_t)p[0] * CF + c + (int64_t)p[4] * CB) >> 15;
        int64_t r = ((int64_t)p[1] * CF + c + (int64_t)p[5] * CB) >> 15;
        out[2 * i]     = (int16_t)(l > 32767 ? 32767 : l < -32768 ? -32768 : l);
        out[2 * i + 1] = (int16_t)(r > 32767 ? 32767 : r < -32768 ? -32768 : r);
    }
}

// ============================================================================
// Audio tests
// ============================================================================
static void test_audio_scale_vol(void) {
    const uint32_t gains[] = {
        0x3f800000u,            // +1.0f (no-op fast path)
        0x00000000u,            // +0.0f
        0x80000000u,            // -0.0f
        flt_bits(-0.5f),
        flt_bits(-1.0f),
        flt_bits(-FLT_MAX),
        0x7f800000u,            // +inf
        0xff800000u,            // -inf
        0x7fc00000u,            // qNaN
        0x7f800001u,            // sNaN
        0x00000001u,            // smallest subnormal
        0x00400000u,            // mid subnormal
        flt_bits(1e-6f),
        flt_bits(0.125f),
        flt_bits(0.5f),
        flt_bits(0.70710678f),
        flt_bits(0.99999994f),
        flt_bits(1.0000001f),
        flt_bits(1.5f),
        flt_bits(2.0f),
        flt_bits(4.0f),
        flt_bits(100.0f),
        flt_bits(1e20f),
        flt_bits(FLT_MAX),
    };
    const uint64_t lengths[] = { 0, 1, 2, 3, 7, 8, 9, 15, 16, 17, 31, 32, 33, 127, 128, 255, 256, 257, 1025 };

    // 1. All lengths & gains (both aligned and 2-byte misaligned pointers)
    uint64_t rng = UINT64_C(0x9e3779b97f4a7c15);
    int16_t a_buf[1030], b_buf[1030];
    int mismatches = 0;
    for (size_t gi = 0; gi < sizeof gains / sizeof gains[0]; gi++) {
        for (size_t li = 0; li < sizeof lengths / sizeof lengths[0]; li++) {
            uint64_t ns = lengths[li];
            for (int off = 0; off < 2; off++) {
                memset(a_buf, 0x5a, sizeof a_buf);
                memset(b_buf, 0x5a, sizeof b_buf);
                for (uint64_t i = 0; i < ns; i++) {
                    int16_t s = (i < 5)
                        ? (int16_t)(i == 0 ? -32768 : i == 1 ? -1 : i == 2 ? 0 : i == 3 ? 1 : 32767)
                        : (int16_t)(xorshift64(&rng) & 0xffffu);
                    a_buf[off + i] = s;
                    b_buf[off + i] = s;
                }
                dm_audio_scale_vol_s16(a_buf + off, ns, gains[gi]);
                ref_scale_vol_s16(b_buf + off, ns, gains[gi]);
                if (memcmp(a_buf, b_buf, sizeof a_buf) != 0) mismatches++;
            }
        }
    }
    CHECK(mismatches == 0, "audio_scale_vol: all gains x lengths x alignments match scalar reference");

    // 2. Exhaustive all 65,536 int16 inputs for representative gains
    int16_t *ex_a = (int16_t *)malloc(65536 * sizeof(int16_t));
    int16_t *ex_b = (int16_t *)malloc(65536 * sizeof(int16_t));
    CHECK(ex_a && ex_b, "audio_scale_vol: alloc exhaustive buffers");
    const uint32_t ex_gains[] = {
        flt_bits(0.0f), 0x80000000u, 0x7fc00000u, 0x7f800000u,
        flt_bits(0.5f), flt_bits(0.70710678f), 0x3f800000u,
        flt_bits(1.25f), flt_bits(2.5f), flt_bits(FLT_MAX)
    };
    int ex_bad = 0;
    for (size_t gi = 0; gi < sizeof ex_gains / sizeof ex_gains[0]; gi++) {
        for (int v = -32768; v <= 32767; v++) {
            ex_a[v + 32768] = (int16_t)v;
            ex_b[v + 32768] = (int16_t)v;
        }
        dm_audio_scale_vol_s16(ex_a, 65536, ex_gains[gi]);
        ref_scale_vol_s16(ex_b, 65536, ex_gains[gi]);
        if (memcmp(ex_a, ex_b, 65536 * sizeof(int16_t)) != 0) ex_bad++;
    }
    CHECK(ex_bad == 0, "audio_scale_vol: exhaustive 65536 int16 inputs match scalar reference");
    free(ex_a);
    free(ex_b);
}

static void test_audio_downmix_6to2(void) {
    // 1. Canonical 8 single-channel / saturation vectors
    const int16_t expected[8][2] = {
        {10000, 0}, {0, 10000}, {7070, 7070}, {2509, 2509},
        {7070, 0}, {0, 7070}, {32767, 32767}, {-32768, -32768}
    };
    int canon_bad = 0;
    for (int tc = 0; tc < 8; tc++) {
        _Alignas(16) int16_t in[24 * 6];
        int16_t out[24 * 2];
        for (int f = 0; f < 24; f++) {
            for (int ch = 0; ch < 6; ch++) {
                in[f * 6 + ch] = tc < 6 ? (tc == ch ? 10000 : 0) : tc == 6 ? 32767 : -32768;
            }
        }
        dm_audio_downmix_6to2_s16(out, in, 24);
        for (int f = 0; f < 24; f++) {
            if (out[f * 2] != expected[tc][0] || out[f * 2 + 1] != expected[tc][1]) canon_bad++;
        }
    }
    CHECK(canon_bad == 0, "audio_downmix_6to2: canonical 6-channel weights and saturation");

    // 2. All 5^6 = 15,625 combinations of {-32768, -1, 0, 1, 32767} across all 6 channels
    const int16_t vals[5] = { -32768, -1, 0, 1, 32767 };
    enum { NCOMB = 15625 };
    int16_t *in_c = (int16_t *)malloc((NCOMB * 6 + 4) * sizeof(int16_t));
    int16_t *out_a = (int16_t *)malloc((NCOMB * 2 + 4) * sizeof(int16_t));
    int16_t *out_b = (int16_t *)malloc((NCOMB * 2 + 4) * sizeof(int16_t));
    CHECK(in_c && out_a && out_b, "audio_downmix_6to2: alloc corner buffers");
    for (int idx = 0; idx < NCOMB; idx++) {
        int t = idx;
        for (int ch = 0; ch < 6; ch++) {
            in_c[idx * 6 + ch] = vals[t % 5];
            t /= 5;
        }
    }
    dm_audio_downmix_6to2_s16(out_a, in_c, NCOMB);
    ref_downmix_6to2_s16(out_b, in_c, NCOMB);
    CHECK(memcmp(out_a, out_b, NCOMB * 2 * sizeof(int16_t)) == 0,
          "audio_downmix_6to2: all 5^6 corner combinations bit-exact with 64-bit scalar");

    // 3. All lengths (aligned and misaligned src/out for UBSan verification)
    const uint64_t lengths[] = { 0, 1, 2, 3, 4, 7, 8, 9, 15, 16, 17, 127, 128, 129, 273, 1031 };
    uint64_t rng = UINT64_C(0x2545f4914f6cdd1d);
    int16_t *src_m = (int16_t *)malloc((1035 * 6 + 4) * sizeof(int16_t));
    int16_t *dst_a = (int16_t *)malloc((1035 * 2 + 4) * sizeof(int16_t));
    int16_t *dst_b = (int16_t *)malloc((1035 * 2 + 4) * sizeof(int16_t));
    CHECK(src_m && dst_a && dst_b, "audio_downmix_6to2: alloc length buffers");
    int len_bad = 0;
    for (size_t li = 0; li < sizeof lengths / sizeof lengths[0]; li++) {
        uint64_t nf = lengths[li];
        for (int soff = 0; soff < 2; soff++) {
            for (int doff = 0; doff < 2; doff++) {
                memset(dst_a, 0xa5, (1035 * 2 + 4) * sizeof(int16_t));
                memset(dst_b, 0xa5, (1035 * 2 + 4) * sizeof(int16_t));
                for (uint64_t j = 0; j < nf * 6; j++)
                    src_m[soff + j] = (int16_t)(xorshift64(&rng) & 0xffffu);
                dm_audio_downmix_6to2_s16(dst_a + doff, src_m + soff, nf);
                ref_downmix_6to2_s16(dst_b + doff, src_m + soff, nf);
                if (memcmp(dst_a, dst_b, (1035 * 2 + 4) * sizeof(int16_t)) != 0) len_bad++;
            }
        }
    }
    CHECK(len_bad == 0, "audio_downmix_6to2: all lengths x aligned/misaligned match 64-bit scalar");

    // 4. 100,000 random 5.1 frames
    enum { NRAND = 100000 };
    int16_t *rin = (int16_t *)malloc(NRAND * 6 * sizeof(int16_t));
    int16_t *ra  = (int16_t *)malloc(NRAND * 2 * sizeof(int16_t));
    int16_t *rb_ = (int16_t *)malloc(NRAND * 2 * sizeof(int16_t));
    CHECK(rin && ra && rb_, "audio_downmix_6to2: alloc random buffers");
    for (size_t j = 0; j < NRAND * 6; j++)
        rin[j] = (int16_t)(xorshift64(&rng) & 0xffffu);
    dm_audio_downmix_6to2_s16(ra, rin, NRAND);
    ref_downmix_6to2_s16(rb_, rin, NRAND);
    CHECK(memcmp(ra, rb_, NRAND * 2 * sizeof(int16_t)) == 0,
          "audio_downmix_6to2: 100,000 random 5.1 frames bit-exact with 64-bit scalar");

    free(rin); free(ra); free(rb_);
    free(src_m); free(dst_a); free(dst_b);
    free(in_c); free(out_a); free(out_b);

#if defined(__APPLE__)
    // 5. End-to-end au_render (pull_device + pull_pcm volume scaling + 6->2 downmix)
    enum { AFRAMES = 273, ASPLIT = 29 };
    int16_t ain[AFRAMES * 6], aref_scaled[AFRAMES * 6], aout_got[AFRAMES * 2], aout_want[AFRAMES * 2];
    for (int j = 0; j < AFRAMES * 6; j++) ain[j] = (int16_t)(xorshift64(&rng) & 0xffffu);
    const uint32_t test_vols[] = { 0x3f800000u, flt_bits(0.65f), flt_bits(2.25f), flt_bits(0.0f), 0x7fc00000u };
    int e2e_bad = 0;
    for (size_t vi = 0; vi < sizeof test_vols / sizeof test_vols[0]; vi++) {
        memcpy(aref_scaled, ain, sizeof ain);
        ref_scale_vol_s16(aref_scaled, AFRAMES * 6, test_vols[vi]);
        ref_downmix_6to2_s16(aout_want, aref_scaled, AFRAMES);
        memset(aout_got, 0x55, sizeof aout_got);
        aout_buf bufs[2] = {
            { .ptr = ain, .cap = ASPLIT * 12, .size = ASPLIT * 12 },
            { .ptr = ain + ASPLIT * 6, .cap = (AFRAMES - ASPLIT) * 12, .size = (AFRAMES - ASPLIT) * 12 }
        };
        aout ao_st = { .ch = 6, .dev_ch = 2 };
        atomic_init(&ao_st.state, STATE_STARTED);
        atomic_init(&ao_st.vol, test_vols[vi]);
        ao_st.q[0] = &bufs[0];
        ao_st.q[1] = &bufs[1];
        atomic_init(&ao_st.q_tail, 2);
        AudioBufferList bl = { .mNumberBuffers = 1, .mBuffers = {{ 2, sizeof aout_got, aout_got }} };
        au_render(&ao_st, NULL, NULL, 0, AFRAMES, &bl);
        if (memcmp(aout_got, aout_want, sizeof aout_want) != 0) e2e_bad++;
        if (atomic_load(&ao_st.q_head) != 2 || atomic_load(&ao_st.rel_tail) != 2) e2e_bad++;
    }
    CHECK(e2e_bad == 0, "au_render: end-to-end 6->2 downmix + volume scaling matches scalar reference");
#endif
}

// ============================================================================
// Dirty-index tests: sort_hits, find_prefix_locked, next_range_start_locked,
// pin_prefix, nvn_dirty_open, protect_span, concurrency
// ============================================================================
static void test_sort_hits(void) {
    uint32_t a0[1] = { 7 };
    CHECK(sort_hits(a0, 0) == 0, "sort_hits: k=0");
    CHECK(sort_hits(a0, 1) == 1 && a0[0] == 7, "sort_hits: k=1");

    uint32_t a1[6] = { 5, 2, 5, 1, 2, 9 };
    int u1 = sort_hits(a1, 6);
    CHECK(u1 == 4 && a1[0] == 1 && a1[1] == 2 && a1[2] == 5 && a1[3] == 9,
          "sort_hits: sorts and deduplicates mixed input");

    uint32_t a2[8] = { 42, 42, 42, 42, 42, 42, 42, 42 };
    CHECK(sort_hits(a2, 8) == 1 && a2[0] == 42, "sort_hits: all duplicates");

    uint32_t a3[IDX_HITS];
    for (int i = 0; i < IDX_HITS; i++) a3[i] = (uint32_t)(IDX_HITS - 1 - i);
    int u3 = sort_hits(a3, IDX_HITS);
    int ok3 = (u3 == IDX_HITS);
    for (int i = 0; i < IDX_HITS; i++) if (a3[i] != (uint32_t)i) ok3 = 0;
    CHECK(ok3, "sort_hits: reverse-sorted full IDX_HITS");

    // Fuzz 500 random arrays of sizes 1..IDX_HITS
    uint64_t rng = UINT64_C(0x1b873593abcdef01);
    int fuzz_bad = 0;
    for (int tc = 0; tc < 500; tc++) {
        int k = 1 + (int)(xorshift64(&rng) % IDX_HITS);
        uint32_t arr[IDX_HITS], orig[IDX_HITS];
        for (int i = 0; i < k; i++) {
            arr[i] = (uint32_t)(xorshift64(&rng) % 20);
            orig[i] = arr[i];
        }
        int u = sort_hits(arr, k);
        if (u < 1 || u > k) { fuzz_bad++; continue; }
        for (int i = 1; i < u; i++) if (arr[i] <= arr[i - 1]) fuzz_bad++;
        for (int i = 0; i < k; i++) {
            int found = 0;
            for (int j = 0; j < u; j++) if (arr[j] == orig[i]) { found = 1; break; }
            if (!found) fuzz_bad++;
        }
        for (int j = 0; j < u; j++) {
            int found = 0;
            for (int i = 0; i < k; i++) if (orig[i] == arr[j]) { found = 1; break; }
            if (!found) fuzz_bad++;
        }
    }
    CHECK(fuzz_bad == 0, "sort_hits: 500 random fuzz arrays strictly sorted & set-preserving");
}

static uint8_t *alloc_test_arena(size_t bytes) {
#if defined(__APPLE__)
    void *p = mmap(NULL, bytes, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    return p == MAP_FAILED ? NULL : (uint8_t *)p;
#else
    // Over-allocate by g_pg to return a page-aligned base
    uint8_t *raw = (uint8_t *)calloc(1, bytes + g_pg);
    return raw;
#endif
}

static void free_test_arena(uint8_t *raw, size_t bytes) {
#if defined(__APPLE__)
    if (raw) munmap(raw, bytes);
#else
    (void)bytes;
    free(raw);
#endif
}

static uint8_t *arena_aligned(uint8_t *raw) {
    uintptr_t p = ((uintptr_t)raw + g_pg - 1) & ~(g_pg - 1);
    return (uint8_t *)p;
}

static void test_dirty_index_parity(void) {
    enum { NPOOL = 300, NOV = 40 };
    const size_t arena_sz = (size_t)(NPOOL + 64) * 4 * g_pg;
    uint8_t *raw = alloc_test_arena(arena_sz);
    CHECK(raw != NULL, "dirty_parity: alloc test arena");
    if (!raw) return;
    uint8_t *arena = arena_aligned(raw);

    uint8_t *pools[NPOOL + NOV + 16];
    size_t plens[NPOOL + NOV + 16];
    int np = 0;
    uint64_t rng = UINT64_C(0xfeedfacecafebeef);

    // 1. Mix of contiguous pools, gapped pools, and 4 KB overlapping-page pools
    size_t off = 2 * g_pg;
    for (int i = 0; i < NPOOL; i++) {
        size_t len = (1 + (size_t)(xorshift64(&rng) % 6)) * 4096;
        pools[np] = arena + off;
        plens[np] = len;
        nvn_dirty_add_range(pools[np], plens[np]);
        np++;
        // Every 5th pool leaves a 2-page gap; others are adjacent (sharing host pages)
        off += len + ((i % 5 == 0) ? 2 * g_pg : 0);
    }

    // 2. Nested / duplicate-base / tie-break pools at known offsets
    size_t tie_off = 4 * g_pg;
    pools[np] = arena + tie_off + 1024; plens[np] = 2 * g_pg; nvn_dirty_add_range(pools[np], plens[np]); np++;
    pools[np] = arena + tie_off + 2048; plens[np] = 5 * g_pg; nvn_dirty_add_range(pools[np], plens[np]); np++;
    pools[np] = arena + tie_off + 3072; plens[np] = 5 * g_pg; nvn_dirty_add_range(pools[np], plens[np]); np++;

    // 3. > IDX_HITS (40) overlapping pools at one hotspot to force idx_find() == -1 fallback
    size_t ov_off = off + 4 * g_pg;
    for (int i = 0; i < NOV; i++) {
        pools[np] = arena + ov_off + (size_t)i * 64;
        plens[np] = g_pg * (1 + (size_t)(i % 3));
        nvn_dirty_add_range(pools[np], plens[np]);
        np++;
    }
    size_t total_end = ov_off + 8 * g_pg;

    // 4. Retire and re-register 80 random pools (from the first NPOOL) to scramble slot IDs vs addresses
    for (int k = 0; k < 80; k++) {
        int j = (int)(xorshift64(&rng) % NPOOL);
        nvn_dirty_remove_range(pools[j]);
        size_t roff = 2 * g_pg + (size_t)(xorshift64(&rng) % ((off - 4 * g_pg) / 4096)) * 4096 + (size_t)(k & 3) * 1024;
        size_t rlen = (1 + (size_t)(xorshift64(&rng) % 8)) * 4096;
        pools[j] = arena + roff;
        plens[j] = rlen;
        nvn_dirty_add_range(pools[j], plens[j]);
    }

    // 5. Compare find_prefix_locked, next_range_start_locked, pin_prefix, and nvn_dirty_tracked
    //    between g_idx_on=1 and g_idx_on=0 across edges, gaps, nested regions, overflow hotspot, and random spans.
    int had_idx = atomic_load(&g_idx_on);
    int prefix_bad = 0, next_bad = 0, pin_bad = 0, track_bad = 0;
    for (int step = 0; step < 2000; step++) {
        uintptr_t cur, end;
        if (step < np) {
            cur = (uintptr_t)pools[step];
            end = cur + plens[step] + (size_t)(step & 3) * g_pg;
        } else if (step < np + 20) {
            // Directly probe the > IDX_HITS overflow cluster
            cur = (uintptr_t)arena + ov_off + (size_t)(step - np) * 128;
            end = cur + 2 * g_pg;
        } else if (step == np + 20) {
            // Before all pools
            cur = (uintptr_t)arena;
            end = (uintptr_t)arena + total_end;
        } else if (step == np + 21) {
            // Past all pools
            cur = (uintptr_t)arena + total_end + g_pg;
            end = cur + 4 * g_pg;
        } else {
            size_t o = (size_t)(xorshift64(&rng) % total_end);
            size_t l = 1 + (size_t)(xorshift64(&rng) % (6 * g_pg));
            cur = (uintptr_t)arena + o;
            end = cur + l;
        }

        // find_prefix_locked & next_range_start_locked (under g_slot_mu)
#if defined(__APPLE__)
        pthread_mutex_lock(&g_slot_mu);
#else
        p_mutex_lock(&g_slot_mu);
#endif
        atomic_store(&g_idx_on, had_idx);
        range_t *p1 = find_prefix_locked(cur, end);
        uintptr_t n1 = next_range_start_locked(cur, end);
        atomic_store(&g_idx_on, 0);
        range_t *p0 = find_prefix_locked(cur, end);
        uintptr_t n0 = next_range_start_locked(cur, end);
        atomic_store(&g_idx_on, had_idx);
#if defined(__APPLE__)
        pthread_mutex_unlock(&g_slot_mu);
#else
        p_mutex_unlock(&g_slot_mu);
#endif
        if (p1 != p0) prefix_bad++;
        if (n1 != n0) next_bad++;

        // pin_prefix & nvn_dirty_tracked (lock-free)
        atomic_store(&g_idx_on, had_idx);
        range_t *pp1 = pin_prefix(cur, end);
        if (pp1) unpin(pp1);
        int tr1 = nvn_dirty_tracked((const void *)cur, (size_t)(end - cur));

        atomic_store(&g_idx_on, 0);
        range_t *pp0 = pin_prefix(cur, end);
        if (pp0) unpin(pp0);
        int tr0 = nvn_dirty_tracked((const void *)cur, (size_t)(end - cur));
        atomic_store(&g_idx_on, had_idx);

        if (pp1 != pp0) pin_bad++;
        if (tr1 != tr0) track_bad++;
    }

    CHECK(prefix_bad == 0, "find_prefix_locked: 100% parity (index ON vs OFF, incl. ties & >32 overlap)");
    CHECK(next_bad == 0, "next_range_start_locked: 100% parity (index ON vs OFF, incl. gaps & edges)");
    CHECK(pin_bad == 0, "pin_prefix: 100% parity (index ON vs OFF, incl. untracked & >32 overlap)");
    CHECK(track_bad == 0, "nvn_dirty_tracked: 100% parity (index ON vs OFF, multi-pool & untracked)");

    // Address wrap-around safety checks
    CHECK(nvn_dirty_tracked((const void *)(UINTPTR_MAX - 15), 32) == 0, "nvn_dirty_tracked: wraparound returns 0");
    CHECK(nvn_dirty_tracked(arena, 0) == 0, "nvn_dirty_tracked: len=0 returns 0");

    // 6. Clean up all pools
    for (int i = 0; i < np; i++) nvn_dirty_remove_range(pools[i]);
    CHECK(atomic_load(&g_live) == 0, "dirty_parity: all pools retired cleanly");
    free_test_arena(raw, arena_sz);
}

static void test_dirty_open_and_protect_span(void) {
    // Build: [pool A: 2 pages][pool B: 2 pages contiguous with A][1 page gap][pool C: 2 pages]
    // plus pool D sharing page 0 with pool A (4 KB offset)
    const size_t arena_sz = 12 * g_pg;
    uint8_t *raw = alloc_test_arena(arena_sz);
    CHECK(raw != NULL, "dirty_open: alloc arena");
    if (!raw) return;
    uint8_t *arena = arena_aligned(raw);

    uint8_t *pA = arena + 1 * g_pg;
    uint8_t *pB = arena + 3 * g_pg;
    uint8_t *pC = arena + 6 * g_pg;
    uint8_t *pD = arena + 2 * g_pg + g_pg - 4096; // shares page 2 with pA and extends into pB

    nvn_dirty_add_range(pA, 2 * g_pg);
    nvn_dirty_add_range(pB, 2 * g_pg);
    nvn_dirty_add_range(pC, 2 * g_pg);
    nvn_dirty_add_range(pD, g_pg);
    int had_idx = atomic_load(&g_idx_on);

    // Multi-pool tracked check
    CHECK(nvn_dirty_tracked(pA, 4 * g_pg) == 1, "nvn_dirty_tracked: contiguous A+B tracked");
    CHECK(nvn_dirty_tracked(pA, 6 * g_pg) == 0, "nvn_dirty_tracked: A+B+gap+C untracked due to gap");

    // Multi-pool + gap protect_span: exercises find_prefix_locked AND next_range_start_locked,
    // plus shared-page dual-range protection on pD (covers host pages 2 & 3, leaving page 4 solely in pB).
#if defined(__APPLE__)
    uint64_t stamp = nvn_dirty_now();
    uint64_t opened0 = 0, changed0 = 0;
    nvn_dirty_open_stats(&opened0, &changed0);
#endif
    nvn_dirty_protect(pA, 7 * g_pg);
    nvn_dirty_protect(pD, g_pg);

    // Compare nvn_dirty_open g_open list order with index ON vs index OFF
    atomic_store(&g_idx_on, had_idx);
    nvn_dirty_open(pA, 7 * g_pg);
    size_t nopen_idx = g_nopen;
    range_t *ord_r[64];
    uintptr_t ord_p[64];
    for (size_t j = 0; j < nopen_idx && j < 64; j++) { ord_r[j] = g_open[j].r; ord_p[j] = g_open[j].p; }
#if defined(__APPLE__)
    // Modify one page in B while open; leave pages in A and C unchanged
    pB[g_pg + 128] = 0x77;
#endif
    nvn_dirty_close();

#if defined(__APPLE__)
    uint64_t opened1 = 0, changed1 = 0;
    nvn_dirty_open_stats(&opened1, &changed1);
    CHECK(opened1 - opened0 == nopen_idx && nopen_idx >= 8, "nvn_dirty_open: opened all protected pages across A,B,C,D");
    CHECK(changed1 - changed0 == 1, "nvn_dirty_close: detected exactly 1 changed page while open");
    CHECK(nvn_dirty_since(pA, 2 * g_pg, stamp) == 0, "nvn_dirty_close: untouched pool A remains clean");
    CHECK(nvn_dirty_since(pB, g_pg, stamp) == 0, "nvn_dirty_close: untouched page 0 of pool B remains clean");
    CHECK(nvn_dirty_since(pB + g_pg, g_pg, stamp) == 1, "nvn_dirty_close: modified page 1 of pool B marked dirty");
    CHECK(nvn_dirty_since(pC, 2 * g_pg, stamp) == 0, "nvn_dirty_close: untouched pool C (past gap) remains clean");
#endif

    // Verify exact same (r, p) open list order when index is OFF
    atomic_store(&g_idx_on, 0);
    nvn_dirty_open(pA, 7 * g_pg);
    size_t nopen_scan = g_nopen;
    int order_ok = (nopen_scan == nopen_idx);
    for (size_t j = 0; order_ok && j < nopen_scan && j < 64; j++) {
        if (g_open[j].r != ord_r[j] || g_open[j].p != ord_p[j]) order_ok = 0;
    }
    nvn_dirty_close();
    atomic_store(&g_idx_on, had_idx);
    CHECK(order_ok && nopen_idx >= 8, "nvn_dirty_open: exact (range, page) slot order parity (index ON vs OFF)");

    // Verify > IDX_HITS (36 overlapping ranges) fallback in nvn_dirty_open
    uint8_t *ov_pools[36];
    for (int i = 0; i < 36; i++) {
        ov_pools[i] = arena + 9 * g_pg + (size_t)i * 64;
        nvn_dirty_add_range(ov_pools[i], g_pg);
    }
    nvn_dirty_protect(arena + 9 * g_pg, g_pg);
    nvn_dirty_open(arena + 9 * g_pg, g_pg);
    CHECK(g_nopen >= 1, "nvn_dirty_open: >IDX_HITS overlap falls back cleanly to linear scan");
    nvn_dirty_close();

    for (int i = 0; i < 36; i++) nvn_dirty_remove_range(ov_pools[i]);
    nvn_dirty_remove_range(pD);
    nvn_dirty_remove_range(pC);
    nvn_dirty_remove_range(pB);
    nvn_dirty_remove_range(pA);
    CHECK(atomic_load(&g_live) == 0, "dirty_open: all ranges cleaned up");
    free_test_arena(raw, arena_sz);
}

// ============================================================================
// Concurrent pin_prefix / nvn_dirty_tracked under epoch churn
// ============================================================================
typedef struct {
    uint8_t *arena;
    uint8_t *stable_a;
    uint8_t *untracked_a;
    size_t churn_base;
    int rounds;
    _Atomic int stop;
    _Atomic uint64_t reads;
    _Atomic uint64_t bad;
} churn_ctx_t;

static void *churn_writer_fn(void *arg) {
    churn_ctx_t *ctx = (churn_ctx_t *)arg;
    enum { K = 8 };
    uint8_t *live[K] = { 0 };
    uint64_t rng = UINT64_C(0xdeadbeef12345678);
    for (int r = 0; r < ctx->rounds; r++) {
        int j = r % K;
        if (live[j]) nvn_dirty_remove_range(live[j]);
        size_t o = ctx->churn_base + (size_t)(xorshift64(&rng) % 32) * g_pg + (size_t)(j * 512);
        live[j] = ctx->arena + o;
        nvn_dirty_add_range(live[j], 2 * g_pg);
    }
    for (int j = 0; j < K; j++) if (live[j]) nvn_dirty_remove_range(live[j]);
    atomic_store_explicit(&ctx->stop, 1, memory_order_release);
    return NULL;
}

static void *churn_reader_fn(void *arg) {
    churn_ctx_t *ctx = (churn_ctx_t *)arg;
    uint64_t rng = UINT64_C(0xabcdef9876543210) ^ (uintptr_t)&rng;
    while (!atomic_load_explicit(&ctx->stop, memory_order_acquire)) {
        // Stable multi-pool span must ALWAYS report tracked=1
        if (!nvn_dirty_tracked(ctx->stable_a, 3 * g_pg))
            atomic_fetch_add(&ctx->bad, 1);
        // Untracked span must ALWAYS report tracked=0
        if (nvn_dirty_tracked(ctx->untracked_a, 2 * g_pg))
            atomic_fetch_add(&ctx->bad, 1);
        // Churning span: just exercise lock-free pin_prefix safety under concurrent epoch flips
        size_t o = ctx->churn_base + (size_t)(xorshift64(&rng) % 32) * g_pg;
        (void)nvn_dirty_tracked(ctx->arena + o, 2 * g_pg);
        atomic_fetch_add(&ctx->reads, 3);
    }
    return NULL;
}

static void test_pin_prefix_concurrency(void) {
    enum { NBG = 256 };
    const size_t arena_sz = (NBG + 64) * 2 * g_pg;
    uint8_t *raw = alloc_test_arena(arena_sz);
    CHECK(raw != NULL, "dirty_conc: alloc arena");
    if (!raw) return;
    uint8_t *arena = arena_aligned(raw);

    uint8_t *bg[NBG];
    for (int i = 0; i < NBG; i++) {
        bg[i] = arena + (size_t)i * 2 * g_pg;
        nvn_dirty_add_range(bg[i], g_pg);
    }
    // Three contiguous stable pools
    uint8_t *st0 = arena + (NBG + 4) * 2 * g_pg;
    uint8_t *st1 = st0 + g_pg;
    uint8_t *st2 = st0 + 2 * g_pg;
    nvn_dirty_add_range(st0, g_pg);
    nvn_dirty_add_range(st1, g_pg);
    nvn_dirty_add_range(st2, g_pg);

    churn_ctx_t ctx;
    memset(&ctx, 0, sizeof ctx);
    ctx.arena = arena;
    ctx.stable_a = st0;
    ctx.untracked_a = st0 + 6 * g_pg;
    ctx.churn_base = (NBG + 16) * 2 * g_pg;
    ctx.rounds = 1500;

    p_thread_t tw, tr0, tr1;
    CHECK(p_thread_create(&tr0, churn_reader_fn, &ctx) == 0, "dirty_conc: spawn reader 0");
    CHECK(p_thread_create(&tr1, churn_reader_fn, &ctx) == 0, "dirty_conc: spawn reader 1");
    CHECK(p_thread_create(&tw, churn_writer_fn, &ctx) == 0, "dirty_conc: spawn churn writer");
    p_thread_join(tw);
    p_thread_join(tr0);
    p_thread_join(tr1);

    CHECK(atomic_load(&ctx.bad) == 0, "dirty_conc: zero misclassifications under concurrent epoch churn");
    CHECK(atomic_load(&ctx.reads) > 0, "dirty_conc: concurrent readers ran");

    nvn_dirty_remove_range(st2);
    nvn_dirty_remove_range(st1);
    nvn_dirty_remove_range(st0);
    for (int i = 0; i < NBG; i++) nvn_dirty_remove_range(bg[i]);
    CHECK(atomic_load(&g_live) == 0, "dirty_conc: all ranges retired cleanly");
    free_test_arena(raw, arena_sz);
}

// ============================================================================
// Benchmark mode (--bench)
// ============================================================================
static void run_bench(void) {
    printf("=== W33-2 Benchmark ===\n");
    uint64_t rng = UINT64_C(0x0123456789abcdef);

    // 1. Audio 6->2 downmix benchmark
    {
        enum { FRAMES = 4096, ITERS = 4000 };
        int16_t *in = (int16_t *)malloc(FRAMES * 6 * sizeof(int16_t));
        int16_t *out = (int16_t *)malloc(FRAMES * 2 * sizeof(int16_t));
        for (size_t i = 0; i < FRAMES * 6; i++) in[i] = (int16_t)(xorshift64(&rng) & 0xffffu);

        volatile int16_t sink = 0;
        uint64_t t0 = mono_ns();
        for (int it = 0; it < ITERS; it++) { ref_downmix_6to2_s16(out, in, FRAMES); sink ^= out[it & 1023]; }
        double scalar_ns = (double)(mono_ns() - t0) / ((double)ITERS * FRAMES);

        t0 = mono_ns();
        for (int it = 0; it < ITERS; it++) { dm_audio_downmix_6to2_s16(out, in, FRAMES); sink ^= out[it & 1023]; }
        double fast_ns = (double)(mono_ns() - t0) / ((double)ITERS * FRAMES);
        (void)sink;
        printf("  audio_downmix_6to2: scalar %.3f ns/frame, fast %.3f ns/frame (%.2fx)\n",
               scalar_ns, fast_ns, fast_ns > 0.0 ? scalar_ns / fast_ns : 0.0);
        free(in); free(out);
    }

    // 2. Audio volume scaling benchmark
    {
        enum { SAMPLES = 8192, ITERS = 4000 };
        int16_t *orig = (int16_t *)malloc(SAMPLES * sizeof(int16_t));
        int16_t *buf = (int16_t *)malloc(SAMPLES * sizeof(int16_t));
        for (size_t i = 0; i < SAMPLES; i++) orig[i] = (int16_t)(xorshift64(&rng) & 0xffffu);
        uint32_t vb = flt_bits(0.75f);

        volatile int16_t sink = 0;
        memcpy(buf, orig, SAMPLES * sizeof(int16_t));
        uint64_t t0 = mono_ns();
        for (int it = 0; it < ITERS; it++) { ref_scale_vol_s16(buf, SAMPLES, vb); sink ^= buf[it & 1023]; }
        double scalar_ns = (double)(mono_ns() - t0) / ((double)ITERS * SAMPLES);

        memcpy(buf, orig, SAMPLES * sizeof(int16_t));
        t0 = mono_ns();
        for (int it = 0; it < ITERS; it++) { dm_audio_scale_vol_s16(buf, SAMPLES, vb); sink ^= buf[it & 1023]; }
        double fast_ns = (double)(mono_ns() - t0) / ((double)ITERS * SAMPLES);
        (void)sink;
        printf("  audio_scale_vol:    scalar %.3f ns/sample, fast %.3f ns/sample (%.2fx)\n",
               scalar_ns, fast_ns, fast_ns > 0.0 ? scalar_ns / fast_ns : 0.0);
        free(orig); free(buf);
    }

    // 3. 4,096-pool nvn_dirty_tracked (untracked & multi-pool) and nvn_dirty_open (index ON vs OFF)
    {
        enum { NPOOL = 4096 };
        const size_t arena_sz = (size_t)(NPOOL + 16) * 2 * g_pg;
        uint8_t *raw = alloc_test_arena(arena_sz);
        if (raw) {
            uint8_t *arena = arena_aligned(raw);
            uint8_t **pools = (uint8_t **)malloc(NPOOL * sizeof(uint8_t *));
            for (int i = 0; i < NPOOL; i++) {
                pools[i] = arena + (size_t)i * 2 * g_pg;
                // First two pools contiguous for multi-pool tracked probe; rest spaced by 2 pages
                size_t len = (i < 2) ? 2 * g_pg : g_pg;
                nvn_dirty_add_range(pools[i], len);
            }
            uint8_t *untracked_p = arena + (size_t)(NPOOL + 4) * 2 * g_pg;
            uint8_t *multi_p = pools[0];
            uint8_t *open_p = pools[NPOOL / 2];

            volatile int sink = 0;
            int had_idx = atomic_load(&g_idx_on);
            double tr_untracked[2] = { 0, 0 }, tr_multi[2] = { 0, 0 }, open_t[2] = { 0, 0 };
            for (int mode = 0; mode < 2; mode++) {
                if (mode && !had_idx) continue;
                atomic_store(&g_idx_on, mode);
                int nq = mode ? 200000 : 5000;
                uint64_t t0 = mono_ns();
                for (int i = 0; i < nq; i++) sink += nvn_dirty_tracked(untracked_p, g_pg);
                tr_untracked[mode] = (double)(mono_ns() - t0) / nq;

                t0 = mono_ns();
                for (int i = 0; i < nq; i++) sink += nvn_dirty_tracked(multi_p, 4 * g_pg);
                tr_multi[mode] = (double)(mono_ns() - t0) / nq;

                int nopen_q = mode ? 50000 : 2000;
                t0 = mono_ns();
                for (int i = 0; i < nopen_q; i++) { nvn_dirty_open(open_p, g_pg); nvn_dirty_close(); }
                open_t[mode] = (double)(mono_ns() - t0) / nopen_q;
            }
            atomic_store(&g_idx_on, had_idx);
            (void)sink;

            printf("  4096-pool nvn_dirty_tracked (untracked):  scan %.1f ns -> index %.1f ns (%.1fx)\n",
                   tr_untracked[0], tr_untracked[1], tr_untracked[1] > 0.0 ? tr_untracked[0] / tr_untracked[1] : 0.0);
            printf("  4096-pool nvn_dirty_tracked (multi-pool): scan %.1f ns -> index %.1f ns (%.1fx)\n",
                   tr_multi[0], tr_multi[1], tr_multi[1] > 0.0 ? tr_multi[0] / tr_multi[1] : 0.0);
            printf("  4096-pool nvn_dirty_open+close:           scan %.1f ns -> index %.1f ns (%.1fx)\n",
                   open_t[0], open_t[1], open_t[1] > 0.0 ? open_t[0] / open_t[1] : 0.0);

            for (int i = 0; i < NPOOL; i++) nvn_dirty_remove_range(pools[i]);
            free(pools);
            free_test_arena(raw, arena_sz);
        }
    }
}

int main(int argc, char **argv) {
    int bench = 0;
    for (int i = 1; i < argc; i++) {
        if (!strcmp(argv[i], "--bench")) bench = 1;
    }

    test_audio_scale_vol();
    test_audio_downmix_6to2();
    test_sort_hits();
    test_dirty_index_parity();
    test_dirty_open_and_protect_span();
    test_pin_prefix_concurrency();

    if (bench) run_bench();

#if !defined(__APPLE__)
    model_cleanup_ranges();
#endif

    printf("t_w33_dirty_audio_neon: %d checks, %d failed (%s)\n",
           g_checks, g_failed, g_failed ? "FAIL" : "ok");
    return g_failed != 0;
}
