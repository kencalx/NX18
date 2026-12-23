// Wave 32 Track 2 (W32-2) unit, concurrency, and benchmark suite:
//   HID & VI Per-Frame Diet — Read-Before-Exchange Latch Drain (take_latch),
//   Relaxed Per-Frame Npad Polling, os_unfair_lock + Out-of-Lock ListFrameHistory Snapshot.
//
// Builds and runs on BOTH:
//   - macOS (`make -C dm/host/tests GAME=<id> w32-hid-vi-diet`): directly #includes the real
//     dm/host/hle_hid.c and dm/gfx/hle_vi.c.
//   - Windows Clang 23 / Linux (`clang -std=c11 -O2 -Wall -Wextra -Werror -fsanitize=address,undefined`):
//     portable C11 harness exercising the exact W32-2 algorithms under ASan+UBSan + source-contract checks.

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

static void set_env_var(const char *name, const char *val) {
#ifdef _WIN32
    _putenv_s(name, val ? val : "");
#else
    if (val) setenv(name, val, 1);
    else unsetenv(name);
#endif
}

static uint64_t dbl_to_bits(double v) {
    uint64_t u = 0;
    memcpy(&u, &v, sizeof u);
    return u;
}

static double bits_to_dbl(uint64_t u) {
    double v = 0.0;
    memcpy(&v, &u, sizeof v);
    return v;
}

#ifdef _WIN32
typedef SRWLOCK p_mutex_t;
typedef HANDLE p_thread_t;
#define P_MUTEX_INIT SRWLOCK_INIT
static inline void p_mutex_lock(p_mutex_t *m) { AcquireSRWLockExclusive(m); }
static inline void p_mutex_unlock(p_mutex_t *m) { ReleaseSRWLockExclusive(m); }
static uint64_t mono_ns(void) {
    static LARGE_INTEGER freq;
    if (!freq.QuadPart) QueryPerformanceFrequency(&freq);
    LARGE_INTEGER now;
    QueryPerformanceCounter(&now);
    uint64_t q = (uint64_t)now.QuadPart;
    uint64_t f = (uint64_t)freq.QuadPart;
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
#include <pthread.h>
#include <time.h>
typedef pthread_mutex_t p_mutex_t;
typedef pthread_t p_thread_t;
#define P_MUTEX_INIT PTHREAD_MUTEX_INITIALIZER
static inline void p_mutex_lock(p_mutex_t *m) { pthread_mutex_lock(m); }
static inline void p_mutex_unlock(p_mutex_t *m) { pthread_mutex_unlock(m); }
static uint64_t mono_ns(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * UINT64_C(1000000000) + (uint64_t)ts.tv_nsec;
}
static int p_thread_create(p_thread_t *t, void *(*fn)(void *), void *arg) {
    return pthread_create(t, NULL, fn, arg);
}
static void p_thread_join(p_thread_t t) {
    pthread_join(t, NULL);
}
#endif

#ifdef __APPLE__
// ============================================================================
// macOS build: directly include real dm/host/hle_hid.c and dm/gfx/hle_vi.c
// ============================================================================
#include "../hle_hid.c"
#include "../../gfx/hle_vi.c"

// Shared test state & stubs for hle_hid.c + hle_vi.c + hle_bigstack.c
static _Atomic int g_t_opmode = 1;
static _Atomic uint64_t g_t_gns = UINT64_C(5000000000);
static _Atomic uint64_t g_t_hns = UINT64_C(9000000000);
static _Atomic uint64_t g_t_frame = 0;

static _Atomic uint64_t g_vi_count = 0;
static _Atomic uint64_t g_vi_in = 0;
static _Atomic uint64_t g_vi_done = 0;
static _Atomic uint64_t g_vi_pt_bits[256];
static _Atomic uint64_t g_vi_note_tk = 0;
static _Atomic uint64_t g_vi_notes = 0;
static _Atomic int g_vi_check_unlocked = 0;
static _Atomic int g_vi_lock_held_during_pt = 0;

void dm_oe_execute(int index, const void *param, size_t n) { (void)index; (void)param; (void)n; }
void front_web_shot(const char *path) { (void)path; }
int dm_amiibo_scan(const char *path) { (void)path; return 0; }
void dm_amiibo_remove(void) {}
int front_ctrl_support(int min, int max) { (void)min; (void)max; return -1; }
int dm_opmode(void) { return atomic_load_explicit(&g_t_opmode, memory_order_relaxed); }
uint64_t guest_ns(void) { return atomic_load_explicit(&g_t_gns, memory_order_relaxed); }
uint64_t now_ns(void) { return atomic_load_explicit(&g_t_hns, memory_order_relaxed); }
uint64_t guest_ns_at_host_time(uint64_t host_ns) {
    return host_ns + guest_ns() - now_ns();
}
int guest_clock_pinned(void) { return 0; }
uint64_t dm_guest_frame(void) { return atomic_load_explicit(&g_t_frame, memory_order_relaxed); }
void (*_Atomic dm_touch_observer)(const dm_touch *t, int n);
void dm_touch_set(const dm_touch *t, int n) { (void)t; (void)n; }
void dm_touch_script(const dm_touch *t, int n) { (void)t; (void)n; }
int touch_fill_n(void *out, int max, uint64_t now, int points) { (void)out; (void)max; (void)now; (void)points; return 0; }
int gesture_fill(void *out, int n, uint64_t now) { (void)out; (void)n; (void)now; return 0; }
void dm_gfx_shot_at(long frame, const char *path) { (void)frame; (void)path; }
void hle_bind_system_event(void *g, int autoclear) { (void)g; (void)autoclear; }
void hle_signal_system_event(void *g) { (void)g; }
int hle_signal_bound_system_event(void *g) { (void)g; return 1; }
void dm_gfx_texlist(int target) { (void)target; }
int dm_guest_as_contains(uintptr_t a) { (void)a; return 0; }
void dm_gfx_restop(void) {}
void dm_gfx_pressure(int level) { (void)level; }
void dm_gfx_addr_note(uint64_t a, char *note, size_t n) { (void)a; if (n) note[0] = 0; }
void dm_gfx_bufsnap(const char *key, uint64_t a, size_t n, const char *path) { (void)key; (void)a; (void)n; (void)path; }
void probe_atrace(uint64_t lo, uint64_t n) { (void)lo; (void)n; }
void dm_gfx_texraw(uint64_t serial, const char *path) { (void)serial; (void)path; }
void dm_ctl_peek(uint64_t a, int n) { (void)a; (void)n; }
void dm_ctl_scale(double f) { (void)f; }
void crash_dump_now(const char *why) { (void)why; }
void dm_ctl_memdump(uint64_t a, uint64_t n, const char *path) { (void)a; (void)n; (void)path; }
void dm_ctl_cvar_i32(uint64_t off, int32_t v) { (void)off; (void)v; }
void dm_ctl_cvar_f32(uint64_t off, float v) { (void)off; (void)v; }
void dm_gfx_texdump_next(const char *path) { (void)path; }
void dm_gfx_passdump_next(long n) { (void)n; }
void dm_applet_enter(const char *name) { (void)name; }
void dm_applet_leave(void) {}

uint64_t dm_nvn_frame_count(void) { return atomic_load_explicit(&g_vi_count, memory_order_acquire); }
void mtl_present_progress(uint64_t *q, uint64_t *d) {
    *q = atomic_load_explicit(&g_vi_in, memory_order_acquire);
    *d = atomic_load_explicit(&g_vi_done, memory_order_acquire);
}
double mtl_presented_time(uint64_t n) {
    if (atomic_load_explicit(&g_vi_check_unlocked, memory_order_relaxed)) {
        if (os_unfair_lock_trylock(&g_vfh_lk)) os_unfair_lock_unlock(&g_vfh_lk);
        else atomic_fetch_add_explicit(&g_vi_lock_held_during_pt, 1, memory_order_relaxed);
    }
    return bits_to_dbl(atomic_load_explicit(&g_vi_pt_bits[n & 255u], memory_order_acquire));
}
const volatile uint64_t *mtl_pq_done_word(void) { return (const volatile uint64_t *)&g_vi_done; }
void dm_vihist_note(const volatile uint64_t *d, uint64_t ticket) {
    (void)d;
    atomic_store_explicit(&g_vi_note_tk, ticket, memory_order_release);
    atomic_fetch_add_explicit(&g_vi_notes, 1, memory_order_relaxed);
}
void mtl_present_layer(uint32_t w, uint32_t h) { (void)w; (void)h; }
void nvn_set_vi_ext_interval_60hz(int v) { (void)v; }
int dm_sdk_ounce(void) { return 0; }
int front_env_copy(const char *name, char *out, size_t cap) {
    const char *e = getenv(name);
    if (cap) snprintf(out, cap, "%s", e ? e : "");
    return e != NULL;
}

static void vi_set_pt(uint64_t ticket, double pt) {
    atomic_store_explicit(&g_vi_pt_bits[ticket & 255u], dbl_to_bits(pt), memory_order_release);
}
static void vi_present_call(void) {
    uint64_t f = atomic_fetch_add_explicit(&g_vi_count, 1, memory_order_acq_rel) + 1;
    dm_vi_frame_queued(f);
}
static void vi_present_worker(uint64_t frame) {
    uint64_t tk = atomic_fetch_add_explicit(&g_vi_in, 1, memory_order_acq_rel) + 1;
    dm_vi_frame_ticket(frame, tk);
}
static void vi_present_both(void) {
    vi_present_call();
    vi_present_worker(atomic_load_explicit(&g_vi_count, memory_order_acquire));
}
static void vi_restart(const char *ticket_env) {
    vfh_lock();
    memset(g_vfh, 0, sizeof g_vfh);
    vfh_unlock();
    atomic_store_explicit(&g_vi_count, 0, memory_order_release);
    atomic_store_explicit(&g_vi_in, 0, memory_order_release);
    atomic_store_explicit(&g_vi_done, 0, memory_order_release);
    for (int i = 0; i < 256; i++) atomic_store_explicit(&g_vi_pt_bits[i], 0, memory_order_release);
    atomic_store_explicit(&g_vi_note_tk, 0, memory_order_release);
    atomic_store_explicit(&g_vi_notes, 0, memory_order_release);
    set_env_var("DM_VI_FRAME_TICKET", ticket_env);
    atomic_store_explicit(&g_vfh_worker, -1, memory_order_release);
}
static uint64_t vi_ticks(uint64_t ns) { return ns * 12 / 625; }

#else
// ============================================================================
// Portable C11 mirror of hle_hid.c & hle_vi.c W32-2 logic (Windows Clang / Linux)
// ============================================================================
enum {
    DM_BTN_A = 1u << 0, DM_BTN_B = 1u << 1, DM_BTN_X = 1u << 2, DM_BTN_Y = 1u << 3,
    DM_BTN_L = 1u << 6, DM_BTN_R = 1u << 7,
    DM_BTN_LSL = 1u << 24, DM_BTN_RSR = 1u << 27
};
#define DM_BTN_SHAKE (UINT64_C(1) << 63)
#define DM_PLAYERS 8
enum { NPAD_NO1 = 0, STYLE_FULLKEY = 1u << 0, STYLE_JOYDUAL = 1u << 2, STICK_THRESH = 0x4000 };
enum { ATTR_CONNECTED = 1u << 0, ATTR_LEFT_CONN = 1u << 2, ATTR_RIGHT_CONN = 1u << 4 };

typedef struct { int64_t sampling; uint64_t buttons; int32_t lx, ly, rx, ry; uint32_t attributes, _pad; } NpadState;
_Static_assert(sizeof(NpadState) == 0x28, "NpadState");

static _Atomic uint64_t g_btn, g_axes, g_latch, g_sc_btn, g_sc_axes, g_sc_latch;
static _Atomic uint64_t g_pad_btn[DM_PLAYERS], g_pad_axes[DM_PLAYERS], g_pad_latch[DM_PLAYERS];
static _Atomic uint64_t g_joy_btn[DM_PLAYERS][2], g_joy_latch[DM_PLAYERS][2], g_joy_axes[DM_PLAYERS][2];
static _Atomic uint64_t g_peek_latch;
static _Atomic int g_hold;
static _Atomic int64_t g_sampling = 1 << 16;
static _Atomic int g_shake_on;
static _Atomic uint64_t g_shake_exchanges;

static uint64_t pack(int32_t lx, int32_t ly, int32_t rx, int32_t ry) {
    return (uint64_t)(uint16_t)lx | (uint64_t)(uint16_t)ly << 16 |
           (uint64_t)(uint16_t)rx << 32 | (uint64_t)(uint16_t)ry << 48;
}
static int32_t ax(uint64_t v, int i) { return (int16_t)(v >> (16 * i)); }
static int32_t pick(int32_t a, int32_t b) {
    int64_t aa = a < 0 ? -(int64_t)a : (int64_t)a;
    int64_t bb = b < 0 ? -(int64_t)b : (int64_t)b;
    return aa >= bb ? a : b;
}

// Exact W32-2 take_latch helper
static inline uint64_t take_latch(_Atomic uint64_t *l) {
    return __builtin_expect(atomic_load_explicit(l, memory_order_relaxed) != 0, 0)
        ? atomic_exchange_explicit(l, 0, memory_order_acq_rel) : 0;
}

static void shake_note(void) {
    int on = ((atomic_load_explicit(&g_btn, memory_order_relaxed) |
               atomic_load_explicit(&g_sc_btn, memory_order_relaxed) |
               atomic_load_explicit(&g_pad_btn[0], memory_order_relaxed)) & DM_BTN_SHAKE) != 0;
    if (atomic_load_explicit(&g_shake_on, memory_order_relaxed) == on) return;
    atomic_fetch_add_explicit(&g_shake_exchanges, 1, memory_order_relaxed);
    if (atomic_exchange_explicit(&g_shake_on, on, memory_order_acq_rel) == on) return;
}

static void dm_input_set(uint64_t buttons, int32_t lx, int32_t ly, int32_t rx, int32_t ry) {
    uint64_t old = atomic_exchange_explicit(&g_btn, buttons, memory_order_acq_rel), edge = buttons & ~old;
    if (edge) {
        atomic_fetch_or_explicit(&g_latch, edge, memory_order_acq_rel);
        atomic_fetch_or_explicit(&g_peek_latch, edge, memory_order_acq_rel);
    }
    atomic_store_explicit(&g_axes, pack(lx, ly, rx, ry), memory_order_release);
    shake_note();
}

static void dm_pad_set_player(int p, uint64_t buttons, int32_t lx, int32_t ly, int32_t rx, int32_t ry) {
    if (p < 0 || p >= DM_PLAYERS) return;
    uint64_t old = atomic_exchange_explicit(&g_pad_btn[p], buttons, memory_order_acq_rel), edge = buttons & ~old;
    if (edge) {
        atomic_fetch_or_explicit(&g_pad_latch[p], edge, memory_order_acq_rel);
        atomic_fetch_or_explicit(&g_peek_latch, edge, memory_order_acq_rel);
    }
    atomic_store_explicit(&g_pad_axes[p], pack(lx, ly, rx, ry), memory_order_release);
    if (!p) shake_note();
}

static void dm_pad_set(uint64_t buttons, int32_t lx, int32_t ly, int32_t rx, int32_t ry) {
    dm_pad_set_player(0, buttons, lx, ly, rx, ry);
}

static void script_set(uint64_t buttons, int32_t lx, int32_t ly, int32_t rx, int32_t ry) {
    uint64_t old = atomic_exchange_explicit(&g_sc_btn, buttons, memory_order_acq_rel), edge = buttons & ~old;
    if (edge) {
        atomic_fetch_or_explicit(&g_sc_latch, edge, memory_order_acq_rel);
        atomic_fetch_or_explicit(&g_peek_latch, edge, memory_order_acq_rel);
    }
    atomic_store_explicit(&g_sc_axes, pack(lx, ly, rx, ry), memory_order_release);
    shake_note();
}

static void dm_joy_set(int p, int side, uint64_t buttons, int32_t sx, int32_t sy) {
    if (p < 0 || p >= DM_PLAYERS || (side != 0 && side != 1)) return;
    uint64_t old = atomic_exchange_explicit(&g_joy_btn[p][side], buttons, memory_order_acq_rel), edge = buttons & ~old;
    if (edge) atomic_fetch_or_explicit(&g_joy_latch[p][side], edge, memory_order_acq_rel);
    atomic_store_explicit(&g_joy_axes[p][side], pack(sx, sy, 0, 0), memory_order_release);
}

static void dm_input_hold(int on) {
    if (atomic_exchange_explicit(&g_hold, on, memory_order_acq_rel) == on) return;
    atomic_store_explicit(&g_latch, 0, memory_order_release);
    atomic_store_explicit(&g_sc_latch, 0, memory_order_release);
    for (int p = 0; p < DM_PLAYERS; p++) atomic_store_explicit(&g_pad_latch[p], 0, memory_order_release);
}

static void dm_input_peek(uint64_t *buttons, int32_t axes[4]) {
    if (!buttons || !axes) return;
    uint64_t b = atomic_load_explicit(&g_btn, memory_order_relaxed) |
                 atomic_load_explicit(&g_sc_btn, memory_order_relaxed) |
                 take_latch(&g_peek_latch),
             k = atomic_load_explicit(&g_axes, memory_order_relaxed),
             c = atomic_load_explicit(&g_sc_axes, memory_order_relaxed);
    for (int i = 0; i < 4; i++) axes[i] = pick(ax(k, i), ax(c, i));
    for (int p = 0; p < DM_PLAYERS; p++) {
        b |= atomic_load_explicit(&g_pad_btn[p], memory_order_relaxed);
        uint64_t v = atomic_load_explicit(&g_pad_axes[p], memory_order_relaxed);
        for (int i = 0; i < 4; i++) axes[i] = pick(axes[i], ax(v, i));
    }
    *buttons = b & 0xffffull;
}

static uint64_t dm_input_samples(void) {
    return (uint64_t)atomic_load_explicit(&g_sampling, memory_order_relaxed);
}

static uint64_t dm_cheats_keys(void) {
    uint64_t b = 0;
    int32_t a[4] = {0};
    b |= atomic_load_explicit(&g_btn, memory_order_relaxed);
    for (int p = 0; p < DM_PLAYERS; p++) {
        b |= atomic_load_explicit(&g_pad_btn[p], memory_order_relaxed);
        uint64_t v = atomic_load_explicit(&g_pad_axes[p], memory_order_relaxed);
        for (int i = 0; i < 4; i++) a[i] = pick(a[i], ax(v, i));
    }
    uint64_t k = atomic_load_explicit(&g_axes, memory_order_relaxed);
    for (int i = 0; i < 4; i++) a[i] = pick(a[i], ax(k, i));
    b &= 0xffffull;
    if (a[0] < -STICK_THRESH) b |= 1u << 16;
    if (a[1] > STICK_THRESH) b |= 1u << 17;
    if (a[0] > STICK_THRESH) b |= 1u << 18;
    if (a[1] < -STICK_THRESH) b |= 1u << 19;
    if (a[2] < -STICK_THRESH) b |= 1u << 20;
    if (a[3] > STICK_THRESH) b |= 1u << 21;
    if (a[2] > STICK_THRESH) b |= 1u << 22;
    if (a[3] < -STICK_THRESH) b |= 1u << 23;
    return b;
}

static void fill(NpadState *s, uint32_t id, uint32_t style) {
    (void)id;
    memset(s, 0, sizeof *s);
    s->sampling = atomic_fetch_add_explicit(&g_sampling, 1, memory_order_relaxed) + 1;
    if (style == STYLE_JOYDUAL) {
        uint64_t b = 0;
        int32_t a[4] = {0};
        for (int side = 0; side < 2; side++) {
            b |= atomic_load_explicit(&g_joy_btn[0][side], memory_order_relaxed) | take_latch(&g_joy_latch[0][side]);
            uint64_t v = atomic_load_explicit(&g_joy_axes[0][side], memory_order_relaxed);
            a[2 * side] = ax(v, 0);
            a[2 * side + 1] = ax(v, 1);
        }
        s->lx = a[0]; s->ly = a[1]; s->rx = a[2]; s->ry = a[3];
        s->buttons = b & 0x0f00ffffull;
        s->attributes = ATTR_CONNECTED | ATTR_LEFT_CONN | ATTR_RIGHT_CONN;
        return;
    }
    uint64_t b = atomic_load_explicit(&g_btn, memory_order_relaxed) | take_latch(&g_latch);
    int32_t a[4] = {0};
    uint64_t k = atomic_load_explicit(&g_axes, memory_order_relaxed);
    for (int i = 0; i < 4; i++) a[i] = ax(k, i);
    b |= atomic_load_explicit(&g_pad_btn[0], memory_order_relaxed) | take_latch(&g_pad_latch[0]);
    uint64_t v = atomic_load_explicit(&g_pad_axes[0], memory_order_relaxed);
    for (int i = 0; i < 4; i++) a[i] = pick(a[i], ax(v, i));
    b |= atomic_load_explicit(&g_sc_btn, memory_order_relaxed) | take_latch(&g_sc_latch);
    uint64_t c = atomic_load_explicit(&g_sc_axes, memory_order_relaxed);
    for (int i = 0; i < 4; i++) a[i] = pick(a[i], ax(c, i));
    if (__builtin_expect(atomic_load_explicit(&g_hold, memory_order_acquire), 0)) {
        b = 0;
        memset(a, 0, sizeof a);
    }
    s->lx = a[0]; s->ly = a[1]; s->rx = a[2]; s->ry = a[3];
    b &= 0xffffull;
    if (s->lx < -STICK_THRESH) b |= 1u << 16;
    if (s->ly > STICK_THRESH) b |= 1u << 17;
    if (s->lx > STICK_THRESH) b |= 1u << 18;
    if (s->ly < -STICK_THRESH) b |= 1u << 19;
    if (s->rx < -STICK_THRESH) b |= 1u << 20;
    if (s->ry > STICK_THRESH) b |= 1u << 21;
    if (s->rx > STICK_THRESH) b |= 1u << 22;
    if (s->ry < -STICK_THRESH) b |= 1u << 23;
    s->buttons = b;
    s->attributes = ATTR_CONNECTED | ATTR_LEFT_CONN | ATTR_RIGHT_CONN;
}

// --- Portable mirror of dm/gfx/hle_vi.c ListFrameHistory + snapshot ---
#define VFH 8
#define VFH_UNSENT UINT64_MAX
typedef struct { uint64_t frame, ticket, queued_ns, seen_ns; } vfh_ent;
static vfh_ent g_vfh[VFH];
static p_mutex_t g_vfh_lk = P_MUTEX_INIT;
static _Atomic int g_vfh_lock_depth = 0;
static _Atomic uint64_t g_vfh_lock_acquires = 0;
static inline void vfh_lock(void) {
    p_mutex_lock(&g_vfh_lk);
    atomic_fetch_add_explicit(&g_vfh_lock_acquires, 1, memory_order_relaxed);
    atomic_fetch_add_explicit(&g_vfh_lock_depth, 1, memory_order_relaxed);
}
static inline void vfh_unlock(void) {
    atomic_fetch_sub_explicit(&g_vfh_lock_depth, 1, memory_order_relaxed);
    p_mutex_unlock(&g_vfh_lk);
}

static _Atomic int g_vfh_worker = -1;
static _Atomic uint64_t g_t_gns = UINT64_C(5000000000);
static _Atomic uint64_t g_t_hns = UINT64_C(9000000000);
static _Atomic uint64_t g_vi_count = 0;
static _Atomic uint64_t g_vi_in = 0;
static _Atomic uint64_t g_vi_done = 0;
static _Atomic uint64_t g_vi_pt_bits[256];
static _Atomic uint64_t g_vi_note_tk = 0;
static _Atomic uint64_t g_vi_notes = 0;
static _Atomic int g_vi_check_unlocked = 0;
static _Atomic int g_vi_lock_held_during_pt = 0;

static uint64_t guest_ns(void) { return atomic_load_explicit(&g_t_gns, memory_order_relaxed); }
static uint64_t now_ns(void) { return atomic_load_explicit(&g_t_hns, memory_order_relaxed); }
static uint64_t dm_nvn_frame_count(void) { return atomic_load_explicit(&g_vi_count, memory_order_acquire); }
static void mtl_present_progress(uint64_t *q, uint64_t *d) {
    *q = atomic_load_explicit(&g_vi_in, memory_order_acquire);
    *d = atomic_load_explicit(&g_vi_done, memory_order_acquire);
}
static double mtl_presented_time(uint64_t n) {
    if (atomic_load_explicit(&g_vi_check_unlocked, memory_order_relaxed)) {
        if (atomic_load_explicit(&g_vfh_lock_depth, memory_order_relaxed) != 0)
            atomic_fetch_add_explicit(&g_vi_lock_held_during_pt, 1, memory_order_relaxed);
    }
    return bits_to_dbl(atomic_load_explicit(&g_vi_pt_bits[n & 255u], memory_order_acquire));
}
static void dm_vihist_note(const volatile uint64_t *d, uint64_t ticket) {
    (void)d;
    atomic_store_explicit(&g_vi_note_tk, ticket, memory_order_release);
    atomic_fetch_add_explicit(&g_vi_notes, 1, memory_order_relaxed);
}
static int vfh_worker_ticket(void) {
    int v = atomic_load_explicit(&g_vfh_worker, memory_order_acquire);
    if (__builtin_expect(v >= 0, 1)) return v;
    const char *e = getenv("DM_VI_FRAME_TICKET");
    v = !(e && !strcmp(e, "0"));
    (void)atomic_exchange_explicit(&g_vfh_worker, v, memory_order_acq_rel);
    return v;
}
static void dm_vi_frame_queued(uint64_t frame) {
    uint64_t tk = VFH_UNSENT;
    if (!vfh_worker_ticket()) {
        uint64_t q, d;
        mtl_present_progress(&q, &d);
        tk = q;
    }
    vfh_lock();
    vfh_ent *e = &g_vfh[frame % VFH];
    if (tk == VFH_UNSENT && e->frame == frame) tk = e->ticket;
    *e = (vfh_ent){frame, tk, guest_ns(), 0};
    vfh_unlock();
}
static void dm_vi_frame_ticket(uint64_t frame, uint64_t ticket) {
    if (!vfh_worker_ticket()) return;
    vfh_lock();
    vfh_ent *e = &g_vfh[frame % VFH];
    if (e->frame > frame) { vfh_unlock(); return; }
    if (e->frame != frame) *e = (vfh_ent){frame, ticket, guest_ns(), 0};
    else e->ticket = ticket;
    vfh_unlock();
}
static uint64_t vi_ticks(uint64_t ns) { return ns * 12 / 625; }
static int h_vi_FrameHist(void *out, int n, const void *layer) {
    (void)layer;
    if (!out || n <= 0) return VFH;
    uint64_t q, d;
    mtl_present_progress(&q, &d);
    (void)q;
    uint64_t gnow = guest_ns(), hnow = now_ns(), latest = dm_nvn_frame_count();
    vfh_ent snap[VFH];
    int m = 0;
    if (latest) {
        vfh_lock();
        for (uint64_t f = latest; f > 0 && latest - f < VFH && m < n; f--) {
            vfh_ent *e = &g_vfh[f % VFH];
            if (e->frame != f) continue;
            snap[m++] = *e;
        }
        vfh_unlock();
    }
    uint64_t queued_tk = 0;
    for (int i = 0; i < m; i++) {
        uint64_t *o = (uint64_t *)out + 5 * i, shown = 0;
        double pt = snap[i].ticket <= d ? mtl_presented_time(snap[i].ticket) : 0;
        if (pt > 0) {
            uint64_t pt_ns = (uint64_t)(pt * 1e9);
            uint64_t ago = hnow > pt_ns ? hnow - pt_ns : 0;
            shown = gnow > ago ? gnow - ago : 1;
        } else if (snap[i].ticket <= d) {
            if (snap[i].seen_ns) shown = snap[i].seen_ns;
            else {
                vfh_lock();
                vfh_ent *e = &g_vfh[snap[i].frame % VFH];
                if (e->frame == snap[i].frame) { if (!e->seen_ns) e->seen_ns = gnow; shown = e->seen_ns; }
                else shown = gnow;
                vfh_unlock();
            }
        }
        o[0] = shown ? 2 : 1;
        o[1] = snap[i].frame;
        o[2] = vi_ticks(snap[i].queued_ns);
        o[3] = o[4] = shown ? vi_ticks(shown) : 0;
        if (i == 0 && !shown && snap[i].ticket != VFH_UNSENT) queued_tk = snap[i].ticket;
    }
    if (queued_tk) dm_vihist_note((const volatile uint64_t *)&g_vi_done, queued_tk);
    return m;
}

static void vi_set_pt(uint64_t ticket, double pt) {
    atomic_store_explicit(&g_vi_pt_bits[ticket & 255u], dbl_to_bits(pt), memory_order_release);
}
static void vi_present_call(void) {
    uint64_t f = atomic_fetch_add_explicit(&g_vi_count, 1, memory_order_acq_rel) + 1;
    dm_vi_frame_queued(f);
}
static void vi_present_worker(uint64_t frame) {
    uint64_t tk = atomic_fetch_add_explicit(&g_vi_in, 1, memory_order_acq_rel) + 1;
    dm_vi_frame_ticket(frame, tk);
}
static void vi_present_both(void) {
    vi_present_call();
    vi_present_worker(atomic_load_explicit(&g_vi_count, memory_order_acquire));
}
static void vi_restart(const char *ticket_env) {
    vfh_lock();
    memset(g_vfh, 0, sizeof g_vfh);
    vfh_unlock();
    atomic_store_explicit(&g_vi_count, 0, memory_order_release);
    atomic_store_explicit(&g_vi_in, 0, memory_order_release);
    atomic_store_explicit(&g_vi_done, 0, memory_order_release);
    for (int i = 0; i < 256; i++) atomic_store_explicit(&g_vi_pt_bits[i], 0, memory_order_release);
    atomic_store_explicit(&g_vi_note_tk, 0, memory_order_release);
    atomic_store_explicit(&g_vi_notes, 0, memory_order_release);
    set_env_var("DM_VI_FRAME_TICKET", ticket_env);
    atomic_store_explicit(&g_vfh_worker, -1, memory_order_release);
}
#endif

// ============================================================================
// 1. HID Functional + Multi-Threaded 100,000-Tap Zero-Loss Tests
// ============================================================================
static void test_hid_functional(void) {
#ifdef __APPLE__
    atomic_store_explicit(&g_t_opmode, 1, memory_order_relaxed);
    dm_pad_players(1);
    dm_joy_attach(0, 0);
    h_hid_SetStyles(0xffffffffu);
    CHECK(ht_on() == 0, "hid: ht_on() fast path returns 0 when DM_HID_TRACE unset");
#endif
    dm_input_hold(0);
    dm_input_set(0, 0, 0, 0, 0);
    dm_pad_set(0, 0, 0, 0, 0);
    script_set(0, 0, 0, 0, 0);
    NpadState s;
    fill(&s, NPAD_NO1, STYLE_FULLKEY); // drain any prior latches

    // 1a. Tap capture (press -> release before poll): returns bit once, next poll returns 0
    uint64_t samp0 = dm_input_samples();
    dm_input_set(DM_BTN_A, 0, 0, 0, 0);
    dm_input_set(0, 0, 0, 0, 0);
    fill(&s, NPAD_NO1, STYLE_FULLKEY);
    CHECK((s.buttons & DM_BTN_A) == DM_BTN_A && s.sampling == (int64_t)(samp0 + 1),
          "hid: keyboard tap (press->release before poll) captured via take_latch(&g_latch)");
    fill(&s, NPAD_NO1, STYLE_FULLKEY);
    CHECK((s.buttons & 0xffffull) == 0 && dm_input_samples() == samp0 + 2,
          "hid: next poll after tap returns 0 and advances g_sampling");

    // Pad tap & scripted tap
    dm_pad_set(DM_BTN_B, 0, 0, 0, 0);
    dm_pad_set(0, 0, 0, 0, 0);
    fill(&s, NPAD_NO1, STYLE_FULLKEY);
    CHECK((s.buttons & DM_BTN_B) == DM_BTN_B, "hid: pad tap captured via take_latch(&g_pad_latch[0])");
    fill(&s, NPAD_NO1, STYLE_FULLKEY);
    CHECK((s.buttons & 0xffffull) == 0, "hid: pad tap drained after one poll");

    script_set(DM_BTN_X, 0, 0, 0, 0);
    script_set(0, 0, 0, 0, 0);
    fill(&s, NPAD_NO1, STYLE_FULLKEY);
    CHECK((s.buttons & DM_BTN_X) == DM_BTN_X, "hid: scripted tap captured via take_latch(&g_sc_latch)");
    fill(&s, NPAD_NO1, STYLE_FULLKEY);
    CHECK((s.buttons & 0xffffull) == 0, "hid: scripted tap drained after one poll");

    // dm_input_peek drains g_peek_latch once
    uint64_t pb = 0;
    int32_t pa[4] = {0};
    dm_input_peek(&pb, pa); // drain earlier peeks
    dm_input_set(DM_BTN_Y, 12000, -8000, 0, 0);
    dm_input_set(0, 0, 0, 0, 0);
    dm_input_peek(&pb, pa);
    CHECK((pb & DM_BTN_Y) == DM_BTN_Y, "hid: dm_input_peek captures tap via take_latch(&g_peek_latch)");
    dm_input_peek(&pb, pa);
    CHECK(pb == 0, "hid: second dm_input_peek returns 0 after latch drained");
    fill(&s, NPAD_NO1, STYLE_FULLKEY); // drain g_latch

    // 1b. Held button persistence + dm_cheats_keys non-destructive read
    dm_input_set(DM_BTN_L, 20000, 0, 0, 0);
    uint64_t samp_before = dm_input_samples();
    uint64_t ck = dm_cheats_keys();
    CHECK((ck & DM_BTN_L) == DM_BTN_L && (ck & (1u << 18)) != 0 && dm_input_samples() == samp_before,
          "hid: dm_cheats_keys sees held button + stick pseudo-button without bumping g_sampling");
    fill(&s, NPAD_NO1, STYLE_FULLKEY);
    CHECK((s.buttons & DM_BTN_L) == DM_BTN_L && s.lx == 20000, "hid: held button persists on poll 1");
    fill(&s, NPAD_NO1, STYLE_FULLKEY);
    CHECK((s.buttons & DM_BTN_L) == DM_BTN_L && s.lx == 20000, "hid: held button persists on poll 2");
    dm_input_set(0, 0, 0, 0, 0);
    fill(&s, NPAD_NO1, STYLE_FULLKEY);
    CHECK((s.buttons & 0xffffull) == 0 && s.lx == 0, "hid: release clears held button and stick");

    // 1c. Joy-Con take_latch(&g_joy_latch[pad][side]) tap capture
#ifdef __APPLE__
    dm_joy_attach(0, 3);
#endif
    dm_joy_set(0, 0, DM_BTN_L | DM_BTN_LSL, 0, 0);
    dm_joy_set(0, 0, 0, 0, 0);
    dm_joy_set(0, 1, DM_BTN_R | DM_BTN_RSR, 0, 0);
    dm_joy_set(0, 1, 0, 0, 0);
    fill(&s, NPAD_NO1, STYLE_JOYDUAL);
    CHECK((s.buttons & (DM_BTN_L | DM_BTN_LSL | DM_BTN_R | DM_BTN_RSR)) ==
          (DM_BTN_L | DM_BTN_LSL | DM_BTN_R | DM_BTN_RSR),
          "hid: fill_joy captures both left & right Joy-Con taps via take_latch");
    fill(&s, NPAD_NO1, STYLE_JOYDUAL);
    CHECK((s.buttons & 0x0f00ffffull) == 0, "hid: fill_joy latches drained on next poll");
#ifdef __APPLE__
    dm_joy_attach(0, 0);
#endif

    // 1d. dm_input_hold(1) clears latches and masks reads; dm_input_hold(0) does not leak applet taps
    dm_input_set(DM_BTN_A, 15000, 0, 0, 0);
    dm_input_hold(1);
    fill(&s, NPAD_NO1, STYLE_FULLKEY);
    CHECK(s.buttons == 0 && s.lx == 0, "hid: dm_input_hold(1) masks buttons and axes to 0");
    dm_input_set(DM_BTN_B, -15000, 0, 0, 0);
    dm_input_set(0, 0, 0, 0, 0);
    dm_input_hold(0);
    fill(&s, NPAD_NO1, STYLE_FULLKEY);
    CHECK((s.buttons & 0xffffull) == 0 && s.lx == 0,
          "hid: dm_input_hold(0) clears applet-time latches so game sees 0");

    // 1e. shake_note read-before-exchange guard
    dm_input_set(0, 0, 0, 0, 0);
#ifndef __APPLE__
    atomic_store_explicit(&g_shake_exchanges, 0, memory_order_relaxed);
#endif
    for (int i = 0; i < 64; i++) dm_input_set((i & 1) ? DM_BTN_A : 0, i * 100, 0, 0, 0);
    CHECK(atomic_load_explicit(&g_shake_on, memory_order_relaxed) == 0, "hid: shake stays off for non-shake updates");
#ifndef __APPLE__
    CHECK(atomic_load_explicit(&g_shake_exchanges, memory_order_relaxed) == 0,
          "hid: shake_note performs 0 atomic_exchange calls when shake state unchanged");
#endif
    dm_input_set(DM_BTN_SHAKE, 0, 0, 0, 0);
    CHECK(atomic_load_explicit(&g_shake_on, memory_order_relaxed) == 1, "hid: DM_BTN_SHAKE turns shake on");
    dm_input_set(0, 0, 0, 0, 0);
    CHECK(atomic_load_explicit(&g_shake_on, memory_order_relaxed) == 0, "hid: releasing DM_BTN_SHAKE turns shake off");
    fill(&s, NPAD_NO1, STYLE_FULLKEY);
}

// Multi-threaded 100,000-tap zero-loss producer/consumer verification for take_latch
enum { LATCH_EXACT_TAPS = 100000, LATCH_RACE_WAVES = 2000 };

typedef struct {
    _Atomic uint64_t latch;
    _Atomic uint64_t phase_prod;
    _Atomic uint64_t phase_cons;
    _Atomic uint64_t observed_exact;
    _Atomic uint64_t spurious_exact;
} latch_exact_ctx;

static void *latch_exact_producer(void *arg) {
    latch_exact_ctx *ctx = (latch_exact_ctx *)arg;
    for (uint64_t i = 0; i < LATCH_EXACT_TAPS; i++) {
        uint64_t bit = UINT64_C(1) << (i & 63u);
        atomic_fetch_or_explicit(&ctx->latch, bit, memory_order_acq_rel);
        atomic_store_explicit(&ctx->phase_prod, i + 1, memory_order_release);
        while (atomic_load_explicit(&ctx->phase_cons, memory_order_acquire) < i + 1) {
        }
    }
    return NULL;
}

static void *latch_exact_consumer(void *arg) {
    latch_exact_ctx *ctx = (latch_exact_ctx *)arg;
    uint64_t seen = 0, spurious = 0;
    for (uint64_t i = 0; i < LATCH_EXACT_TAPS; i++) {
        uint64_t expect = UINT64_C(1) << (i & 63u);
        uint64_t v = 0;
        while ((v = take_latch(&ctx->latch)) == 0) {
        }
        if (v == expect) seen++;
        else spurious++;
        atomic_store_explicit(&ctx->phase_cons, i + 1, memory_order_release);
    }
    atomic_store_explicit(&ctx->observed_exact, seen, memory_order_release);
    atomic_store_explicit(&ctx->spurious_exact, spurious, memory_order_release);
    return NULL;
}

// Unthrottled wave race: producer blasts 64 distinct bits per wave (128,000 fetch_or taps total)
// while consumer continuously calls take_latch; every single bit in every wave must be observed.
typedef struct {
    _Atomic uint64_t latch;
    _Atomic uint64_t wave_go;
    _Atomic uint64_t wave_done;
    _Atomic uint64_t total_bits_seen;
    _Atomic uint64_t missing_waves;
} latch_wave_ctx;

static void *latch_wave_producer(void *arg) {
    latch_wave_ctx *ctx = (latch_wave_ctx *)arg;
    for (uint64_t w = 1; w <= LATCH_RACE_WAVES; w++) {
        atomic_store_explicit(&ctx->wave_go, w, memory_order_release);
        for (unsigned b = 0; b < 64; b++) {
            atomic_fetch_or_explicit(&ctx->latch, UINT64_C(1) << b, memory_order_acq_rel);
        }
        while (atomic_load_explicit(&ctx->wave_done, memory_order_acquire) < w) {
        }
    }
    return NULL;
}

static void *latch_wave_consumer(void *arg) {
    latch_wave_ctx *ctx = (latch_wave_ctx *)arg;
    uint64_t total = 0, missing = 0;
    for (uint64_t w = 1; w <= LATCH_RACE_WAVES; w++) {
        while (atomic_load_explicit(&ctx->wave_go, memory_order_acquire) < w) {
        }
        uint64_t mask = 0;
        while (mask != UINT64_MAX) {
            uint64_t v = take_latch(&ctx->latch);
            if (v) {
                uint64_t fresh = v & ~mask;
                mask |= v;
                total += (uint64_t)__builtin_popcountll(fresh);
            }
        }
        if (mask != UINT64_MAX) missing++;
        atomic_store_explicit(&ctx->wave_done, w, memory_order_release);
    }
    atomic_store_explicit(&ctx->total_bits_seen, total, memory_order_release);
    atomic_store_explicit(&ctx->missing_waves, missing, memory_order_release);
    return NULL;
}

static void test_hid_concurrent_latch(void) {
    // Part A: 100,000 exact 1-to-1 cross-thread taps
    latch_exact_ctx ectx;
    atomic_init(&ectx.latch, 0);
    atomic_init(&ectx.phase_prod, 0);
    atomic_init(&ectx.phase_cons, 0);
    atomic_init(&ectx.observed_exact, 0);
    atomic_init(&ectx.spurious_exact, 0);
    p_thread_t tp, tc;
    CHECK(p_thread_create(&tp, latch_exact_producer, &ectx) == 0, "hid: spawn exact latch producer");
    CHECK(p_thread_create(&tc, latch_exact_consumer, &ectx) == 0, "hid: spawn exact latch consumer");
    p_thread_join(tp);
    p_thread_join(tc);
    CHECK(atomic_load(&ectx.observed_exact) == LATCH_EXACT_TAPS &&
          atomic_load(&ectx.spurious_exact) == 0 &&
          atomic_load(&ectx.latch) == 0,
          "hid: 100,000 concurrent fetch_or vs take_latch taps deliver 100,000/100,000 with 0 lost or spurious bits");

    // Part B: 2,000 unthrottled 64-bit waves (128,000 concurrent fetch_or racing with take_latch)
    latch_wave_ctx wctx;
    atomic_init(&wctx.latch, 0);
    atomic_init(&wctx.wave_go, 0);
    atomic_init(&wctx.wave_done, 0);
    atomic_init(&wctx.total_bits_seen, 0);
    atomic_init(&wctx.missing_waves, 0);
    CHECK(p_thread_create(&tp, latch_wave_producer, &wctx) == 0, "hid: spawn wave latch producer");
    CHECK(p_thread_create(&tc, latch_wave_consumer, &wctx) == 0, "hid: spawn wave latch consumer");
    p_thread_join(tp);
    p_thread_join(tc);
    CHECK(atomic_load(&wctx.total_bits_seen) == (uint64_t)LATCH_RACE_WAVES * 64u &&
          atomic_load(&wctx.missing_waves) == 0 &&
          atomic_load(&wctx.latch) == 0,
          "hid: 128,000 unthrottled concurrent fetch_or taps vs take_latch lose 0 bits");
}

// ============================================================================
// 2. VI ListFrameHistory Snapshot Parity + Out-of-Lock + Concurrent Stress
// ============================================================================
static void test_vi_functional(void) {
    uint64_t fi[10][5];
    atomic_store_explicit(&g_t_gns, UINT64_C(5000000000), memory_order_relaxed);
    atomic_store_explicit(&g_t_hns, UINT64_C(9000000000), memory_order_relaxed);
    atomic_store_explicit(&g_vi_lock_held_during_pt, 0, memory_order_relaxed);
    atomic_store_explicit(&g_vi_check_unlocked, 1, memory_order_relaxed);

    vi_restart(NULL);
    CHECK(h_vi_FrameHist(NULL, 0, NULL) == 8 && h_vi_FrameHist(fi, 0, NULL) == 8,
          "vi: count query returns VFH=8");
    CHECK(h_vi_FrameHist(fi, 10, NULL) == 0, "vi: empty history returns 0");

    // 2a. Frames 1..10, tickets 1..10, done=7; pt > 0 (ticket 7), pt == -1 (ticket 6), pt == 0 (ticket 5)
    for (int i = 0; i < 10; i++) {
        vi_present_both();
        atomic_fetch_add_explicit(&g_t_gns, 16666667ull, memory_order_relaxed);
        atomic_fetch_add_explicit(&g_t_hns, 16666667ull, memory_order_relaxed);
    }
    uint64_t gnow1 = guest_ns(), hnow1 = now_ns();
    atomic_store_explicit(&g_vi_done, 7, memory_order_release);
    vi_set_pt(7, (double)(hnow1 - 100000000ull) / 1e9);
    vi_set_pt(6, -1.0); // dropped by host
    vi_set_pt(5, 0.0);  // headless (no presented time)
    memset(fi, 0xa5, sizeof fi);
    int n = h_vi_FrameHist(fi, 10, NULL);
    CHECK(n == 8, "vi: returns last 8 frames (10 down to 3)");
    int desc_ok = 1;
    for (int k = 0; k < n; k++) if (fi[k][1] != (uint64_t)(10 - k)) desc_ok = 0;
    CHECK(desc_ok, "vi: frame numbers strictly descending 10..3");
    CHECK(fi[0][0] == 1 && fi[1][0] == 1 && fi[2][0] == 1 &&
          fi[0][3] == 0 && fi[1][3] == 0 && fi[2][3] == 0,
          "vi: frames 10, 9, 8 still queued (status 1, zero present ticks)");
    CHECK(fi[3][0] == 2 && fi[3][3] == fi[3][4] && fi[3][3] == vi_ticks(gnow1 - 100000000ull),
          "vi: pt > 0 maps presented time onto guest clock");
    CHECK(fi[4][0] == 2 && fi[4][3] == vi_ticks(gnow1),
          "vi: pt == -1 (dropped) marked shown at first-seen gnow");
    CHECK(fi[5][0] == 2 && fi[5][3] == vi_ticks(gnow1),
          "vi: pt == 0 (headless) marked shown at first-seen gnow");
    CHECK(fi[8][0] == UINT64_C(0xa5a5a5a5a5a5a5a5), "vi: nothing written past returned entries");
    CHECK(atomic_load(&g_vi_notes) == 1 && atomic_load(&g_vi_note_tk) == 10,
          "vi: dm_vihist_note fired for newest queued frame with ticket 10");
    CHECK(atomic_load(&g_vi_lock_held_during_pt) == 0,
          "vi: mtl_presented_time called strictly OUTSIDE g_vfh_lk");

    // Second read after guest clock advances: headless/dropped seen_ns stays latched, zero extra lock
    atomic_fetch_add_explicit(&g_t_gns, 1000000000ull, memory_order_relaxed);
#ifndef __APPLE__
    uint64_t lk_before = atomic_load_explicit(&g_vfh_lock_acquires, memory_order_relaxed);
#endif
    n = h_vi_FrameHist(fi, 10, NULL);
#ifndef __APPLE__
    uint64_t lk_delta = atomic_load_explicit(&g_vfh_lock_acquires, memory_order_relaxed) - lk_before;
    CHECK(lk_delta == 1, "vi: repeat headless read takes only 1 snapshot lock (0 re-locks for seen_ns)");
#endif
    CHECK(n == 8 && fi[4][3] == vi_ticks(gnow1) && fi[5][3] == vi_ticks(gnow1),
          "vi: first-seen latch persists across subsequent ListFrameHistory calls");
    CHECK(h_vi_FrameHist(fi, 2, NULL) == 2 && fi[0][1] == 10 && fi[1][1] == 9,
          "vi: smaller caller buffer (n=2) returns 2 newest frames");

    // 2b. Out-of-order worker/call + 8-slot wraparound
    vi_restart(NULL);
    vi_present_call(); // frame 1, no ticket yet
    CHECK(h_vi_FrameHist(fi, 8, NULL) == 1 && fi[0][1] == 1 && fi[0][0] == 1 && atomic_load(&g_vi_notes) == 0,
          "vi: queued without ticket is status 1 and triggers no dm_vihist_note");
    vi_present_worker(1);
    CHECK(h_vi_FrameHist(fi, 1, NULL) == 1 && fi[0][0] == 1 && atomic_load(&g_vi_notes) == 1 && atomic_load(&g_vi_note_tk) == 1,
          "vi: worker supplies ticket 1, still queued until done >= 1");
    atomic_store_explicit(&g_vi_done, 1, memory_order_release);
    vi_set_pt(1, (double)(now_ns() - 5000000ull) / 1e9);
    CHECK(h_vi_FrameHist(fi, 1, NULL) == 1 && fi[0][0] == 2 && fi[0][3] == vi_ticks(guest_ns() - 5000000ull),
          "vi: frame 1 shown once done >= 1");

    // Worker arrives BEFORE present_call (frame 2)
    atomic_fetch_add_explicit(&g_t_gns, 16666667ull, memory_order_relaxed);
    uint64_t worker_at = guest_ns();
    vi_present_worker(2);
    CHECK(g_vfh[2].frame == 2 && g_vfh[2].ticket == 2 && g_vfh[2].queued_ns == worker_at,
          "vi: worker before call creates entry with ticket and queue time");
    atomic_fetch_add_explicit(&g_t_gns, 1000000ull, memory_order_relaxed);
    vi_present_call();
    CHECK(g_vfh[2].ticket == 2 && g_vfh[2].queued_ns == guest_ns() &&
          h_vi_FrameHist(fi, 1, NULL) == 1 && fi[0][1] == 2 && fi[0][0] == 1,
          "vi: call after worker preserves ticket and updates queued_ns");

    // 8-slot wraparound: frames 3..16 fill & reuse every slot, frame 17 reuses frame 9's slot
    for (int i = 0; i < 14; i++) vi_present_both();
    atomic_store_explicit(&g_vi_done, atomic_load(&g_vi_in) - 1, memory_order_release);
    vi_present_call(); // frame 17 in slot 1 (was frame 9, ticket 9 <= done)
    CHECK(h_vi_FrameHist(fi, 1, NULL) == 1 && fi[0][1] == 17 && fi[0][0] == 1,
          "vi: 8-slot wraparound does not inherit old ticket from 8 frames earlier");

    // 2c. Lagged worker (> 8 frames behind)
    vi_restart(NULL);
    for (int i = 0; i < 9; i++) vi_present_call(); // frames 1..9 queued, slot 1 holds frame 9
    uint64_t q9 = g_vfh[1].queued_ns;
    atomic_fetch_add_explicit(&g_t_gns, 1000000ull, memory_order_relaxed);
    vi_present_worker(1); // lagged worker delivers ticket for stale frame 1
    CHECK(g_vfh[1].frame == 9 && g_vfh[1].ticket == VFH_UNSENT && g_vfh[1].queued_ns == q9,
          "vi: lagged worker (>8 behind) leaves newer frame 9 in slot 1 untouched");
    atomic_store_explicit(&g_vi_done, atomic_load(&g_vi_in), memory_order_release);
    CHECK(h_vi_FrameHist(fi, 8, NULL) == 8 && fi[0][1] == 9 && fi[0][0] == 1,
          "vi: frame 9 remains newest and queued after stale frame 1 ticket");

    // 2d. DM_VI_FRAME_TICKET=0 compatibility
    vi_restart("0");
    vi_present_call();
    CHECK(g_vfh[1].ticket == 0 && h_vi_FrameHist(fi, 1, NULL) == 1 && fi[0][1] == 1 && fi[0][0] == 2,
          "vi: DM_VI_FRAME_TICKET=0 reads queue count at call (ticket 0 -> shown immediately)");
    vi_present_worker(1);
    CHECK(g_vfh[1].ticket == 0, "vi: DM_VI_FRAME_TICKET=0 ignores worker ticket");
    vi_restart(NULL);
    CHECK(atomic_load(&g_vi_lock_held_during_pt) == 0,
          "vi: zero mtl_presented_time calls ever observed g_vfh_lk held");
}

// Multi-threaded concurrent dm_vi_frame_queued + dm_vi_frame_ticket + ListFrameHistory stress
enum { VI_STRESS_FRAMES = 40000 };

typedef struct {
    _Atomic int stop;
    _Atomic uint64_t polls;
    _Atomic uint64_t bad_order;
    _Atomic uint64_t bad_status;
    _Atomic uint64_t bad_ticks;
} vi_stress_ctx;

static void *vi_stress_queuer(void *arg) {
    (void)arg;
    for (uint64_t f = 1; f <= VI_STRESS_FRAMES; f++) {
        atomic_fetch_add_explicit(&g_t_gns, 16666667ull, memory_order_relaxed);
        atomic_fetch_add_explicit(&g_t_hns, 16666667ull, memory_order_relaxed);
        atomic_store_explicit(&g_vi_count, f, memory_order_release);
        dm_vi_frame_queued(f);
    }
    return NULL;
}

static void *vi_stress_worker(void *arg) {
    (void)arg;
    for (uint64_t f = 1; f <= VI_STRESS_FRAMES; f++) {
        while (atomic_load_explicit(&g_vi_count, memory_order_acquire) < f) {
        }
        atomic_store_explicit(&g_vi_in, f, memory_order_release);
        dm_vi_frame_ticket(f, f);
        // Mix of pt > 0, pt == -1 (dropped), and pt == 0 (headless)
        double pt = (f % 7 == 0) ? 0.0 : (f % 11 == 0) ? -1.0 : (double)(now_ns() - 500000ull) / 1e9;
        vi_set_pt(f, pt);
        atomic_store_explicit(&g_vi_done, f, memory_order_release);
    }
    return NULL;
}

static void *vi_stress_reader(void *arg) {
    vi_stress_ctx *ctx = (vi_stress_ctx *)arg;
    uint64_t fi[8][5];
    uint64_t polls = 0, bad_order = 0, bad_status = 0, bad_ticks = 0;
    while (!atomic_load_explicit(&ctx->stop, memory_order_acquire)) {
        int n = h_vi_FrameHist(fi, 8, NULL);
        polls++;
        if (n < 0 || n > 8) { bad_status++; continue; }
        for (int i = 0; i < n; i++) {
            if (i > 0 && fi[i - 1][1] <= fi[i][1]) bad_order++;
            if (fi[i][0] != 1 && fi[i][0] != 2) bad_status++;
            if (fi[i][0] == 1 && (fi[i][3] != 0 || fi[i][4] != 0)) bad_ticks++;
            if (fi[i][0] == 2 && (fi[i][3] == 0 || fi[i][3] != fi[i][4])) bad_ticks++;
        }
    }
    atomic_store_explicit(&ctx->polls, polls, memory_order_release);
    atomic_store_explicit(&ctx->bad_order, bad_order, memory_order_release);
    atomic_store_explicit(&ctx->bad_status, bad_status, memory_order_release);
    atomic_store_explicit(&ctx->bad_ticks, bad_ticks, memory_order_release);
    return NULL;
}

static void test_vi_concurrent(void) {
    vi_restart(NULL);
    atomic_store_explicit(&g_vi_check_unlocked, 0, memory_order_relaxed);
    atomic_store_explicit(&g_t_gns, UINT64_C(5000000000), memory_order_relaxed);
    atomic_store_explicit(&g_t_hns, UINT64_C(9000000000), memory_order_relaxed);

    vi_stress_ctx ctx;
    atomic_init(&ctx.stop, 0);
    atomic_init(&ctx.polls, 0);
    atomic_init(&ctx.bad_order, 0);
    atomic_init(&ctx.bad_status, 0);
    atomic_init(&ctx.bad_ticks, 0);

    p_thread_t tq, tw, tr;
    CHECK(p_thread_create(&tr, vi_stress_reader, &ctx) == 0, "vi: spawn concurrent reader");
    CHECK(p_thread_create(&tq, vi_stress_queuer, NULL) == 0, "vi: spawn concurrent queuer");
    CHECK(p_thread_create(&tw, vi_stress_worker, NULL) == 0, "vi: spawn concurrent worker");
    p_thread_join(tq);
    p_thread_join(tw);
    atomic_store_explicit(&ctx.stop, 1, memory_order_release);
    p_thread_join(tr);

    CHECK(atomic_load(&ctx.polls) > 0 &&
          atomic_load(&ctx.bad_order) == 0 &&
          atomic_load(&ctx.bad_status) == 0 &&
          atomic_load(&ctx.bad_ticks) == 0,
          "vi: 40,000-frame concurrent queued+ticket+ListFrameHistory stress preserves strict invariants");
}

// ============================================================================
// 3. --bench Mode: take_latch vs unconditional atomic_exchange & ListFrameHistory
// ============================================================================
static volatile uint64_t g_bench_sink;

static void run_bench(void) {
    const uint64_t N_HID = 10000000ull;
    const uint64_t N_VI  = 2000000ull;
    _Atomic uint64_t l0 = 0, l1 = 0, l2 = 0;

    // Warmup
    uint64_t acc = 0;
    for (uint64_t i = 0; i < 100000ull; i++) {
        acc |= take_latch(&l0) | take_latch(&l1) | take_latch(&l2);
    }

    uint64_t t0 = mono_ns();
    for (uint64_t i = 0; i < N_HID; i++) {
        acc |= atomic_exchange(&l0, 0) | atomic_exchange(&l1, 0) | atomic_exchange(&l2, 0);
    }
    uint64_t dt_xchg = mono_ns() - t0;

    t0 = mono_ns();
    for (uint64_t i = 0; i < N_HID; i++) {
        acc |= take_latch(&l0) | take_latch(&l1) | take_latch(&l2);
    }
    uint64_t dt_take = mono_ns() - t0;
    g_bench_sink = acc;

    double ns_xchg = (double)dt_xchg / (double)N_HID;
    double ns_take = (double)dt_take / (double)N_HID;
    printf("BENCH hid_poll_3x_latch: atomic_exchange=%.2f ns/op  take_latch=%.2f ns/op  speedup=%.2fx\n",
           ns_xchg, ns_take, ns_take > 0.0 ? ns_xchg / ns_take : 0.0);

    // ListFrameHistory benchmark (8 populated shown frames)
    vi_restart(NULL);
    atomic_store_explicit(&g_vi_check_unlocked, 0, memory_order_relaxed);
    atomic_store_explicit(&g_t_gns, UINT64_C(5000000000), memory_order_relaxed);
    atomic_store_explicit(&g_t_hns, UINT64_C(9000000000), memory_order_relaxed);
    for (int i = 1; i <= 8; i++) {
        vi_present_both();
        vi_set_pt((uint64_t)i, (double)(now_ns() - 1000000ull) / 1e9);
        atomic_fetch_add_explicit(&g_t_gns, 16666667ull, memory_order_relaxed);
        atomic_fetch_add_explicit(&g_t_hns, 16666667ull, memory_order_relaxed);
    }
    atomic_store_explicit(&g_vi_done, 8, memory_order_release);
    uint64_t fi[8][5];
    uint64_t vi_acc = 0;
    t0 = mono_ns();
    for (uint64_t i = 0; i < N_VI; i++) {
        int m = h_vi_FrameHist(fi, 8, NULL);
        vi_acc += (uint64_t)m + fi[0][3];
    }
    uint64_t dt_vi = mono_ns() - t0;
    g_bench_sink = vi_acc;
    printf("BENCH vi_ListFrameHistory_8: %.2f ns/op\n", (double)dt_vi / (double)N_VI);
}

// ============================================================================
// 4. Source-Contract Verification (runs on both macOS and Windows)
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

static int find_dm_source(const char *rel_from_dm, char *out, size_t cap) {
    const char *me = __FILE__;
    const char *last_sep = NULL;
    for (const char *p = me; *p; p++) {
        if (*p == '/' || *p == '\\') last_sep = p;
    }
    if (last_sep) {
        size_t dir_len = (size_t)(last_sep - me);
        snprintf(out, cap, "%.*s/../../%s", (int)dir_len, me, rel_from_dm);
        FILE *f = fopen(out, "rb");
        if (f) { fclose(f); return 1; }
    }
    snprintf(out, cap, "../../%s", rel_from_dm);
    FILE *f = fopen(out, "rb");
    if (f) { fclose(f); return 1; }
    snprintf(out, cap, "dm/%s", rel_from_dm);
    f = fopen(out, "rb");
    if (f) { fclose(f); return 1; }
    return 0;
}

static void test_source_contracts(void) {
    char p[1024];

    // dm/host/hle_hid.c
    CHECK(find_dm_source("host/hle_hid.c", p, sizeof p), "contract: locate dm/host/hle_hid.c");
    char *hid = read_entire_file(p);
    CHECK(hid != NULL, "contract: read dm/host/hle_hid.c");
    if (hid) {
        CHECK(strstr(hid, "static inline uint64_t take_latch(_Atomic uint64_t *l)") != NULL,
              "contract: hle_hid.c defines take_latch");
        CHECK(strstr(hid, "take_latch(&g_latch)") != NULL, "contract: fill_ uses take_latch(&g_latch)");
        CHECK(strstr(hid, "take_latch(&g_pad_latch[p])") != NULL, "contract: fill_ uses take_latch(&g_pad_latch[p])");
        CHECK(strstr(hid, "take_latch(&g_sc_latch)") != NULL, "contract: fill_ uses take_latch(&g_sc_latch)");
        CHECK(strstr(hid, "take_latch(&g_joy_latch[r.pad][side])") != NULL, "contract: fill_joy uses take_latch(&g_joy_latch[r.pad][side])");
        CHECK(strstr(hid, "take_latch(&g_peek_latch)") != NULL, "contract: dm_input_peek uses take_latch(&g_peek_latch)");
        CHECK(strstr(hid, "if (atomic_load_explicit(&g_shake_on, memory_order_relaxed) == on) return;") != NULL,
              "contract: shake_note has relaxed read-before-exchange guard");
        CHECK(strstr(hid, "atomic_fetch_add_explicit(&g_sampling, 1, memory_order_relaxed) + 1") != NULL,
              "contract: fill_ uses relaxed atomic_fetch_add on g_sampling");
        CHECK(strstr(hid, "atomic_load_explicit(&g_sampling, memory_order_relaxed)") != NULL,
              "contract: dm_input_samples uses relaxed load on g_sampling");
        CHECK(strstr(hid, "atomic_load_explicit(&g_hold, memory_order_acquire)") != NULL,
              "contract: fill_ uses acquire load on g_hold");
        CHECK(strstr(hid, "atomic_exchange_explicit(&g_hold, on, memory_order_acq_rel)") != NULL,
              "contract: dm_input_hold uses acq_rel exchange on g_hold");
        free(hid);
    }

    // dm/gfx/hle_vi.c
    CHECK(find_dm_source("gfx/hle_vi.c", p, sizeof p), "contract: locate dm/gfx/hle_vi.c");
    char *vi = read_entire_file(p);
    CHECK(vi != NULL, "contract: read dm/gfx/hle_vi.c");
    if (vi) {
        CHECK(strstr(vi, "static vfh_ent g_vfh[VFH];") != NULL,
              "contract: hle_vi.c preserves static vfh_ent g_vfh[VFH] for t_vi_history");
        CHECK(strstr(vi, "static _Atomic int g_vfh_worker = -1;") != NULL,
              "contract: hle_vi.c preserves static _Atomic int g_vfh_worker = -1 for t_vi_history");
        CHECK(strstr(vi, "#include <os/lock.h>") != NULL &&
              strstr(vi, "static os_unfair_lock g_vfh_lk = OS_UNFAIR_LOCK_INIT;") != NULL,
              "contract: hle_vi.c uses os_unfair_lock on Apple");
        CHECK(strstr(vi, "vfh_ent snap[VFH];") != NULL,
              "contract: h_vi_FrameHist snapshots entries onto stack under vfh_lock");
        const char *fh = strstr(vi, "h_vi_FrameHist");
        const char *unlock_pos = fh ? strstr(fh, "vfh_unlock();") : NULL;
        const char *pt_pos = fh ? strstr(fh, "mtl_presented_time(snap[i].ticket)") : NULL;
        CHECK(unlock_pos != NULL && pt_pos != NULL && unlock_pos < pt_pos,
              "contract: h_vi_FrameHist calls mtl_presented_time outside vfh_lock");
        CHECK(strstr(vi, "atomic_load_explicit(&g_vfh_worker, memory_order_acquire)") != NULL &&
              strstr(vi, "atomic_exchange_explicit(&g_vfh_worker, v, memory_order_acq_rel)") != NULL,
              "contract: vfh_worker_ticket uses acquire/acq_rel atomics");
        free(vi);
    }
}

int main(int argc, char **argv) {
    int bench = 0;
    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--bench") == 0) bench = 1;
    }

    test_hid_functional();
    test_hid_concurrent_latch();
    test_vi_functional();
    test_vi_concurrent();
    test_source_contracts();

    if (bench) run_bench();

    printf("t_w32_hid_vi_diet: %d/%d checks passed\n", g_checks - g_failed, g_checks);
    return g_failed ? 1 : 0;
}
