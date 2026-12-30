// The frame workgroup (frame_wg.h; profile key frame_wg, DM_FRAME_WG=1, armed by hle_nvn.c frame_wg_on, which needs DM_RT on). One os_workgroup interval of the audio type, made by
// AudioWorkIntervalCreate (the public way for an app to get an interval of its own; for frames it is off-label, os/workgroup_interval.h), told each frame's start and deadline by the
// thread that acquires the window texture: finished just before the acquire's pacing wait and started just after it, once per frame (hle_nvn.c). The acquiring thread joins it
// when its time-constraint policy is first set (set_time_constraint_comp), the replay threads at their first declaration (rtw_declare). It is the only public lever on the
// performance controller beside the time-constraint policy; whether a deadline keeps the burst clocks is what the test measures (docs/reference/frame-rate.md, A frame deadline
// told through a work interval). libdispatch's rules, each of which ends the process with os_crash when broken:
// - os_workgroup_interval_start / _finish on a thread that is not a member: only a thread whose own os_workgroup_join returned 0 calls them (t_state, thread-local); on any other
//   neither is called, and the frame is counted as skipped (once, at its begin)
// - a second join on a member thread returns EALREADY: each thread joins once, and keeps the first answer
// - releasing the last reference while an interval is started: the interval is made once and never released
// - a thread that exits still a member ("Thread exiting without leaving workgroup"): a key destructor of this file leaves on the way out. Destructors of keys made with
//   pthread_key_create run before libdispatch's own (t_framewg checks it on a thread that joins and ends). A member never leaves otherwise
// Start and deadline are mach_absolute_time ticks (OS_CLOCK_MACH_ABSOLUTE_TIME); a start after now, or a deadline before the start, is EINVAL
#include "frame_wg.h"
#include "dm.h"
#include "dm_line.h"
#include <AudioToolbox/AudioWorkInterval.h>
#include <os/lock.h>
#include <os/workgroup.h>
#include <mach/mach_time.h>
#include <stdatomic.h>

static os_workgroup_interval_t g_wg;   // made once, never released
static pthread_once_t g_once = PTHREAD_ONCE_INIT;
static pthread_key_t g_leave_key; static int g_leave_ok;   // the thread's join token, left by leave_on_exit when the thread ends
static mach_timebase_info_data_t g_tb;
static __thread int t_state, t_err;   // this thread: 0 = no join tried, 1 = a member, -1 = the join failed (t_err)
static __thread uint64_t t_rearm_seen;
DM_LINE(struct { _Atomic uint64_t started; _Atomic uint64_t fin_late; _Atomic uint64_t skipped; _Atomic uint64_t start_err; _Atomic uint64_t finish_err; _Atomic int last_err; }, g_wg_stats);
#define g_started    (g_wg_stats_line_.g_wg_stats.started)
#define g_fin_late   (g_wg_stats_line_.g_wg_stats.fin_late)
#define g_skipped    (g_wg_stats_line_.g_wg_stats.skipped)
#define g_start_err  (g_wg_stats_line_.g_wg_stats.start_err)
#define g_finish_err (g_wg_stats_line_.g_wg_stats.finish_err)
#define g_last_err   (g_wg_stats_line_.g_wg_stats.last_err)
DM_LINE(_Atomic uint64_t, g_rearm_gen, 0);
#define g_rearm_gen (g_rearm_gen_line_.g_rearm_gen)
DM_LINE(_Atomic uint64_t, g_rearmed, 0);
#define g_rearmed (g_rearmed_line_.g_rearmed)
typedef union {
    struct {
        os_unfair_lock g_wg_lock;
        os_workgroup_interval_data_s data;
    } v;
    char pad[128];
} wg_state_line_t;
_Static_assert(sizeof(wg_state_line_t) == 128, "wg_state_line_t must fill a 128 B cache line");
_Alignas(128) static wg_state_line_t g_wg_state_line_ __attribute__((aligned(128), used)) = {
    .v = { .g_wg_lock = OS_UNFAIR_LOCK_INIT, .data = OS_WORKGROUP_INTERVAL_DATA_INITIALIZER }
};
#define g_wg_lock (g_wg_state_line_.v.g_wg_lock)
#define g_wg_data (g_wg_state_line_.v.data)
DM_LINE(struct { _Atomic int open; _Atomic uint64_t deadline; }, g_wg_open_state);
#define g_wg_open  (g_wg_open_state_line_.g_wg_open_state.open)
#define g_deadline (g_wg_open_state_line_.g_wg_open_state.deadline)

static void leave_on_exit(void *p) {
    os_workgroup_join_token_t tok = p;
    os_workgroup_leave(g_wg, tok); free(tok);
}
static void create(void) {
    mach_timebase_info(&g_tb);
    g_leave_ok = pthread_key_create(&g_leave_key, leave_on_exit) == 0;
    g_wg = g_leave_ok ? AudioWorkIntervalCreate("nx18-frame", OS_CLOCK_MACH_ABSOLUTE_TIME, NULL) : NULL;   // without the key a member that ends would crash: no interval then
    LOG("[nvn] frame workgroup: interval 'nx18-frame' (AudioWorkIntervalCreate, mach absolute time) %s", g_wg ? "made" : g_leave_ok ? "not made: threads will not join" : "not made: no thread key for leaving at thread exit");
}
int dm_frame_wg_join(const char *who) {
    if (t_state) return t_state > 0 ? 0 : t_err;
    pthread_once(&g_once, create);
    int r = -1;
    if (g_wg) {
        os_workgroup_join_token_t tok = calloc(1, sizeof *tok);
        r = tok ? os_workgroup_join(g_wg, tok) : ENOMEM;
        if (!r && pthread_setspecific(g_leave_key, tok)) { os_workgroup_leave(g_wg, tok); r = ENOMEM; }   // not a member without a way to leave at thread exit
        if (r) free(tok);
    }
    t_state = r ? -1 : 1; t_err = r;
    t_rearm_seen = atomic_load_explicit(&g_rearm_gen, memory_order_acquire);
    LOG("[nvn] frame workgroup: '%s' %s (%d%s%s)", who ? who : "?", r ? "did not join; its starts and finishes are skipped" : "joined", r, r > 0 ? ": " : "", r > 0 ? strerror(r) : r < 0 ? ": no interval" : "");
    return r;
}
// Pre-allocate a join token outside g_wg_lock when a re-arm is pending (never allocates on steady-state frames).
static os_workgroup_join_token_t rearm_prealloc(void) {
    if (t_state <= 0 || !g_wg) return NULL;
    uint64_t want = atomic_load_explicit(&g_rearm_gen, memory_order_relaxed);
    if (__builtin_expect(t_rearm_seen == want, 1)) return NULL;
    os_workgroup_join_token_t tok = NULL;
    return calloc(1, sizeof *tok);
}
// Re-arm workgroup membership on the calling member thread itself (never cross-thread). Caller holds g_wg_lock.
// Alloc/free never happen under g_wg_lock: caller supplies preallocated *new_tok_io and frees *free_out after unlock.
static void rearm_self_locked(os_workgroup_join_token_t *new_tok_io, os_workgroup_join_token_t *free_out) {
    if (t_state <= 0 || !g_wg) return;
    uint64_t want = atomic_load_explicit(&g_rearm_gen, memory_order_acquire);
    if (t_rearm_seen == want) return;
    os_workgroup_join_token_t old_tok = pthread_getspecific(g_leave_key);
    os_workgroup_join_token_t new_tok = *new_tok_io;
    if (!old_tok) {
        t_rearm_seen = want;
        return;
    }
    if (!new_tok) return;   // retry on next boundary with a preallocated token (never call calloc under os_unfair_lock)
    *new_tok_io = NULL;
    os_workgroup_leave(g_wg, old_tok);
    int r = os_workgroup_join(g_wg, new_tok);
    if (!r && !pthread_setspecific(g_leave_key, new_tok)) {
        *free_out = old_tok;
        t_rearm_seen = want;
        atomic_fetch_add_explicit(&g_rearmed, 1, memory_order_relaxed);
    } else {
        if (!r) os_workgroup_leave(g_wg, new_tok);
        *new_tok_io = new_tok;
        pthread_setspecific(g_leave_key, NULL);
        *free_out = old_tok;
        t_state = -1;
        t_err = r ? r : ENOMEM;
        t_rearm_seen = want;
    }
}
void dm_frame_wg_request_rearm(void) {
    atomic_fetch_add_explicit(&g_rearm_gen, 1, memory_order_acq_rel);
}
void dm_frame_wg_poll_rearm(void) {
    if (t_state <= 0) return;
    uint64_t want = atomic_load_explicit(&g_rearm_gen, memory_order_relaxed);
    if (__builtin_expect(t_rearm_seen == want, 1)) return;
    os_workgroup_join_token_t new_tok = calloc(1, sizeof *new_tok);
    os_workgroup_join_token_t free_tok = NULL;
    os_unfair_lock_lock(&g_wg_lock);
    rearm_self_locked(&new_tok, &free_tok);
    os_unfair_lock_unlock(&g_wg_lock);
    free(new_tok);
    free(free_tok);
}
uint64_t dm_frame_wg_rearm_count(void) {
    return atomic_load_explicit(&g_rearmed, memory_order_relaxed);
}
static uint64_t wg_ns_to_ticks(uint64_t ns) {
    if (!g_tb.numer || g_tb.numer == g_tb.denom) return ns;
#if defined(__SIZEOF_INT128__)
    return (uint64_t)(((unsigned __int128)ns * (unsigned __int128)g_tb.denom) / (unsigned __int128)g_tb.numer);
#else
    return (ns / g_tb.numer) * g_tb.denom + ((ns % g_tb.numer) * g_tb.denom) / g_tb.numer;
#endif
}
void dm_frame_wg_end(void) {
    if (t_state <= 0 || !atomic_load_explicit(&g_wg_open, memory_order_acquire)) return;
    os_workgroup_join_token_t new_tok = rearm_prealloc(), free_tok = NULL;
    os_unfair_lock_lock(&g_wg_lock);
    if (!atomic_load_explicit(&g_wg_open, memory_order_relaxed)) {
        os_unfair_lock_unlock(&g_wg_lock);
        free(new_tok);
        return;
    }
    uint64_t now = mach_absolute_time();
    int r = os_workgroup_interval_finish(g_wg, &g_wg_data);
    if (r) {
        atomic_fetch_add_explicit(&g_finish_err, 1, memory_order_relaxed);
        atomic_store_explicit(&g_last_err, r, memory_order_relaxed);
        if (r == EINVAL) {
            atomic_store_explicit(&g_wg_open, 0, memory_order_release);   // no interval started (os/workgroup_interval.h): the next begin starts one rather than every frame failing here
            rearm_self_locked(&new_tok, &free_tok);
        }
        os_unfair_lock_unlock(&g_wg_lock);
        free(new_tok);
        free(free_tok);
        return;
    }
    // Pack (finished:32 | late:32 << 32) into one 64-bit atomic so dm_frame_wg_counts_read never observes torn pairs.
    uint64_t fl_inc = 1ull | (now > atomic_load_explicit(&g_deadline, memory_order_relaxed) ? (1ull << 32) : 0ull);
    atomic_fetch_add_explicit(&g_fin_late, fl_inc, memory_order_relaxed);
    atomic_store_explicit(&g_wg_open, 0, memory_order_release);
    rearm_self_locked(&new_tok, &free_tok);
    os_unfair_lock_unlock(&g_wg_lock);
    free(new_tok);
    free(free_tok);
}
void dm_frame_wg_begin(uint64_t period_ns) {
    if (t_state <= 0) { atomic_fetch_add_explicit(&g_skipped, 1, memory_order_relaxed); return; }   // not a member: one skip a frame (its end counts none)
    os_workgroup_join_token_t new_tok = rearm_prealloc(), free_tok = NULL;
    os_unfair_lock_lock(&g_wg_lock);
    if (atomic_load_explicit(&g_wg_open, memory_order_relaxed)) {
        os_unfair_lock_unlock(&g_wg_lock);
        free(new_tok);
        return;   // still open (e.g. a concurrent finish failed with EBUSY): a start would be EINVAL
    }
    rearm_self_locked(&new_tok, &free_tok);
    if (t_state <= 0) {
        os_unfair_lock_unlock(&g_wg_lock);
        free(new_tok);
        free(free_tok);
        atomic_fetch_add_explicit(&g_skipped, 1, memory_order_relaxed);
        return;
    }
    uint64_t s = mach_absolute_time(), d = s + wg_ns_to_ticks(period_ns);   // ticks, as the interval's clock: nanoseconds would put the deadline about 41 times as far on an iPhone (24 MHz ticks)
    g_wg_data = (os_workgroup_interval_data_s)OS_WORKGROUP_INTERVAL_DATA_INITIALIZER;
    int r = os_workgroup_interval_start(g_wg, s, d, &g_wg_data);
    if (r) {
        atomic_fetch_add_explicit(&g_start_err, 1, memory_order_relaxed);
        atomic_store_explicit(&g_last_err, r, memory_order_relaxed);
        os_unfair_lock_unlock(&g_wg_lock);
        free(new_tok);
        free(free_tok);
        return;
    }
    atomic_fetch_add_explicit(&g_started, 1, memory_order_relaxed);
    atomic_store_explicit(&g_deadline, d, memory_order_relaxed);
    atomic_store_explicit(&g_wg_open, 1, memory_order_release);
    os_unfair_lock_unlock(&g_wg_lock);
    free(new_tok);
    free(free_tok);
}
void dm_frame_wg_counts_read(dm_frame_wg_counts *c) {
    uint64_t fl = atomic_load_explicit(&g_fin_late, memory_order_relaxed);
    c->started = atomic_load_explicit(&g_started, memory_order_relaxed);
    c->finished = (uint64_t)(uint32_t)fl;
    c->late = (uint64_t)(uint32_t)(fl >> 32);
    c->skipped = atomic_load_explicit(&g_skipped, memory_order_relaxed);
    c->start_err = atomic_load_explicit(&g_start_err, memory_order_relaxed); c->finish_err = atomic_load_explicit(&g_finish_err, memory_order_relaxed);
    c->last_err = atomic_load_explicit(&g_last_err, memory_order_relaxed);
}
