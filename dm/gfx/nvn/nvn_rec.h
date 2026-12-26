// Deferred encoding (DM_NVN_ENC_THREAD=1; included by nvn_mtl.m only): the replay's Metal encoding runs on a worker thread while the submit thread goes on translating.
// About 40% of the submit thread's time was spent inside Metal itself: encoder creation, draw calls, state setters and argument table writes (Breath of the Wild: about 2.7 of 6.5 ms a frame).
// With this switch the replay talks to stand-ins for the main command buffer, its encoders and the argument tables it rewrites per draw. Each call becomes a fixed-size record (objects retained);
// records go to the encode thread in blocks, and the encode thread makes the same calls in the same order on the real objects. Commits of the main command buffer and of upload batches, and
// event signals, are records too, so the queue sees work in exactly the order it did before. The submit thread waits for the encode thread to finish (rec_drain) before anything that waits for
// the GPU or uses another queue, so nothing outside the submission can tell the difference; at the end of a submission it only hands its records over with a note of its fence (nvn_mtl.m
// mtl_sub_commit, g_sub_cmt), which a present of the game's own texture waits for (DM_NVN_SUB_DRAIN=1 drains there as before). A submission that ends while the GPU still has work
// may be held and committed with later ones (DM_NVN_SUB_MERGE, below).
// Everything else the replay creates (textures, views, pipelines, buffers, residency) stays on the submit thread: device calls, safe from any thread. Queue commits take the residency lock,
// since the submit thread may be adding to the set at the same time.
// A selector the stand-ins do not implement stops the host with its name (forwardingTargetForSelector), so a missing one cannot silently drop work.

// ---------- Copy queue: large uniform shadows (ubp_get) are filled by a worker thread ----------
// A shadow is the bytes of a uniform range as the GPU will read them at that point of the submission (nvn_mtl.m ubp_get): memory, or the previous shadow of the range, with the inline
// updates queued since laid over it. Breath of the Wild makes about 440 a frame, 14 MB of copies, a tenth of the submit thread's time. The submit thread queues the copies in order and
// goes on; one worker makes them in the same order (a shadow may start from the previous one). The GPU reads shadows only after its command buffer is committed, and every commit first
// waits for the copies queued before it (ubc_wait, from the encode thread when Metal encoding is deferred); a CPU read of a shadow waits for its own copies. DM_NVN_UB_COPY_THREAD=0
// copies on the submit thread as before
// Hand-off: the copy thread sleeps on g_ubc_head and a waiter on g_ubc_done (os_sync_wait_on_address: the kernel compares the word, so a change before the sleep is not lost),
// each woken only by the thread that advanced that word, after it did. A waker never clears the sleeper's flag; the sleeper does, once awake. A push whose wake call comes late
// can meet the flag the thread set for its next sleep, on a word that already includes that push: had the call taken the flag, the thread would sleep with it clear, the next
// push would not wake it and every later wait would hang (the waiting thread's commit never made, its fence never signalled). Waiters are counted for the same reason.
// No mutex: before, ubc_wait locked a mutex and signalled a condition on every spin while the thread slept, and the woken thread could not get that mutex back. Ocarina of
// Time on one build: the replay thread spent half its busy time there, the copy thread waited for the mutex 9 times as long as it copied, and translation took 170-330k
// instructions a draw against 32-48k
#include "../../host/dm_spin.h"   // the short waits' WFET (DM_HOST_SPIN)
#include "../../host/dm_line.h"   // DM_LINE (the queue words, g_cur_frame)
#include "../../host/dm_gov.h"    // Hyper-Governor poll & record free-list cap readers
#ifndef NX_DM_THERMAL_LEVEL_LINE_DECLARED
#define NX_DM_THERMAL_LEVEL_LINE_DECLARED 1
__attribute__((weak, aligned(128), used)) union { _Atomic int v; char pad[128]; } dm_thermal_level_line_ = {0};
#endif
static inline int nx_thermal_fast(void) {
    return atomic_load_explicit(&dm_thermal_level_line_.v, memory_order_relaxed);
}
static inline uint64_t ubc_poll_ns(void) { return dm_gov_poll_ns(nx_thermal_fast(), 2000); }
static inline uint64_t rec_poll_ns(void) { return dm_gov_poll_ns(nx_thermal_fast(), 2000); }
typedef struct { void *d; const void *s; size_t n; } ubc_op;
// The short waits on either side spin on WFET (DM_HOST_SPIN, dm_spin.h): the core stops until the watched word's line is written, at the yield spin's wake latency and about a
// half of its energy (M4 Max, t_host_spin: wake p50 42-83 ns; 32 against 57 µJ per 5 µs wait). They are bounded in time now, not in passes: UBC_SPIN yields took 1.7 µs on an
// M4 Max P core and 4-8 µs on its E cores, the copy thread's 2000 loads 0.8 / 2.2 µs. DM_HOST_SPIN=0 keeps the passes. A blocked thread's wake took 5.5 µs (p50) there, so a wait
// past the spin blocks as before. t_ubc_wait's replay-shaped run (30 submissions a frame, 15 copies of 1-64 KB each): 85-90% of the commits' waits end within 5 µs, 1.2-1.6 a frame
// sleep; the process's energy 0.76 mJ a frame against 1.34 with the yield spin, the copy thread's polls finding the next push 201 times a frame against 133 (it slept 92 against 147)
// DM_NVN_WAITS=1 counts the waits by length and the copy thread's polls in the [waits] line (ubc_stats)
enum { UBC_N = 8192, UBC_SPIN = 4096, UBC_SPIN_NS = 4000,   // UBC_SPIN_NS: "4 µs" in ubc_stats' text
       UBC_POLL = 2000, UBC_POLL_NS = 2000 };   // a waiter's spin before it sleeps (the copies it waits for are usually a few KB); the copy thread's poll after a burst
static inline uint64_t ubc_spin_ns(void) { return dm_gov_spin_scale_ns(UBC_SPIN_NS, dm_thermal_fast()); }
static ubc_op g_ubc[UBC_N];
DM_LINE(_Atomic uint64_t, g_ubc_head);   // ops queued (monotonic; the copy thread sleeps on it)
#define g_ubc_head (g_ubc_head_line_.g_ubc_head)
DM_LINE(_Atomic uint64_t, g_ubc_done);   // ops made (a waiter sleeps on it)
#define g_ubc_done (g_ubc_done_line_.g_ubc_done)
DM_LINE(_Atomic uint32_t, g_ubc_sleeping);   // the copy thread is asleep or about to be (it clears this itself)
#define g_ubc_sleeping (g_ubc_sleeping_line_.g_ubc_sleeping)
DM_LINE(_Atomic uint32_t, g_ubc_waiting);   // waiters asleep or about to be
#define g_ubc_waiting (g_ubc_waiting_line_.g_ubc_waiting)
DM_LINE(_Atomic uint64_t, g_ubc_wakes);   // wake calls made, both ways (t_ubc_wait)
#define g_ubc_wakes (g_ubc_wakes_line_.g_ubc_wakes)
// DM_NVN_WAITS=1: ubc_wait's waits that did not return at once, by length (<1, <2, <5, <10, <50, <500, more µs) and those that slept; the copy thread's polls after a burst that found
// the next push (and of them within 1 µs) or went to sleep (counted always: the copy thread's own words)
static _Atomic uint64_t g_ubc_hist[7], g_ubc_slept, g_ubc_poll_hit, g_ubc_poll_fast, g_ubc_poll_miss;
static inline void ubc_hist(uint64_t ns, int slept) {
    uint64_t us = ns / 1000; int b = us < 1 ? 0 : us < 2 ? 1 : us < 5 ? 2 : us < 10 ? 3 : us < 50 ? 4 : us < 500 ? 5 : 6;
    atomic_fetch_add_explicit(&g_ubc_hist[b], 1, memory_order_relaxed); if (slept) atomic_fetch_add_explicit(&g_ubc_slept, 1, memory_order_relaxed);
}
#ifndef UBC_T_SLEEPING   // t_ubc_wait: holds the copy thread on its way to sleep, so that a late wake call lands there
#define UBC_T_SLEEPING() ((void)0)
#endif
static int ubc_on(void) { static int v = -1; if (v < 0) { const char *e = getenv("DM_NVN_UB_COPY_THREAD"); v = !(e && !strcmp(e, "0")); } return v; }
// Wake the copy thread if it sleeps; only ubc_push, after its store to g_ubc_head (pushes between the wake and the thread clearing its flag make a call each, harmless)
static inline void ubc_kick(void) {
    if (atomic_load(&g_ubc_sleeping)) { atomic_fetch_add_explicit(&g_ubc_wakes, 1, memory_order_relaxed); os_sync_wake_by_address_any(&g_ubc_head, sizeof g_ubc_head, OS_SYNC_WAKE_BY_ADDRESS_NONE); }
}
static void *ubc_thread(void *arg) {
    (void)arg; pthread_setname_np("dm-ub-copy"); pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
    for (uint64_t t = 0;;) {
        uint64_t h = atomic_load_explicit(&g_ubc_head, memory_order_acquire);
        if (t == h) {   // a submission queues copies in bursts: stay awake a moment (WFET on g_ubc_head, or UBC_POLL loads with DM_HOST_SPIN=0)
            uint64_t pns = ubc_poll_ns();
            if (pns) {
                uint64_t p0 = ws_t0(); h = dm_spin_ne64(&g_ubc_head, t, pns, UBC_POLL);
                if (h != t) { atomic_fetch_add_explicit(&g_ubc_poll_hit, 1, memory_order_relaxed); if (ws_t0() - p0 < 1000) atomic_fetch_add_explicit(&g_ubc_poll_fast, 1, memory_order_relaxed); }
                else atomic_fetch_add_explicit(&g_ubc_poll_miss, 1, memory_order_relaxed);
            }
        }
        while (t == h) {   // the flag first, then the word (both sequentially consistent, as the pusher's store and flag load): a push sees the flag or this sees the push
            atomic_store(&g_ubc_sleeping, 1);
            if ((h = atomic_load(&g_ubc_head)) != t) break;
            UBC_T_SLEEPING();
            os_sync_wait_on_address(&g_ubc_head, t, sizeof g_ubc_head, OS_SYNC_WAIT_ON_ADDRESS_NONE);   // returns at once if the word is no longer t; EINTR and spurious returns loop
            atomic_store(&g_ubc_sleeping, 0);   // awake: set again before the next sleep's look at the word
            h = atomic_load(&g_ubc_head);
        }
        if (atomic_load_explicit(&g_ubc_sleeping, memory_order_relaxed)) atomic_store_explicit(&g_ubc_sleeping, 0, memory_order_relaxed);   // also when the look found a push; a store only when set (the line is the submit thread's to read on every push)
        for (; t < h; t++) { const ubc_op *o = &g_ubc[t % UBC_N]; memcpy(o->d, o->s, o->n); }
        atomic_store(&g_ubc_done, t);
        if (atomic_load(&g_ubc_waiting)) { atomic_fetch_add_explicit(&g_ubc_wakes, 1, memory_order_relaxed); os_sync_wake_by_address_all(&g_ubc_done, sizeof g_ubc_done, OS_SYNC_WAKE_BY_ADDRESS_NONE); }
    }
    return NULL;
}
// Wait until the first seq ops are made (the replay thread, or the encode thread at a commit): spin a moment, then sleep on g_ubc_done. The sleep ends at the 10 s mark once
// (os_sync_wait_on_address_with_timeout, up to the mark only) to say it with the site (nvn_mtl.m wait_say); a waker's call finds it asleep as before, and after the mark it is the
// plain sleep again. A timed-out sleep is a spurious return to this loop
static void ubc_wait_at(uint64_t seq, const char *site) {
    if (atomic_load_explicit(&g_ubc_done, memory_order_acquire) >= seq) return;
    uint64_t w0 = ws_t0(); wait_mark m = {0, 1}; int slept = 0;
    // the copies are queued, so the copy thread is awake or woken by their push: a short spin first (dm_spin.h), then sleep
    uint64_t spin_ns = ubc_spin_ns();
    if (!spin_ns || !dm_spin_ge64(&g_ubc_done, seq, spin_ns, UBC_SPIN)) for (;;) {
        if (!slept) { slept = 1; wait_mark_set(&m); }
        atomic_fetch_add(&g_ubc_waiting, 1);   // counted first, then the word (as the copy thread's store and count load): it sees this waiter or this sees its store
        uint64_t d = atomic_load(&g_ubc_done), left = m.told ? 0 : wait_mark_left(&m);
        if (d < seq) {
            if (m.told) os_sync_wait_on_address(&g_ubc_done, d, sizeof g_ubc_done, OS_SYNC_WAIT_ON_ADDRESS_NONE);
            else if (left) os_sync_wait_on_address_with_timeout(&g_ubc_done, d, sizeof g_ubc_done, OS_SYNC_WAIT_ON_ADDRESS_NONE, OS_CLOCK_MACH_ABSOLUTE_TIME, left);
        }
        atomic_fetch_sub(&g_ubc_waiting, 1);
        if (atomic_load_explicit(&g_ubc_done, memory_order_acquire) >= seq) break;
        if (wait_mark_due(&m)) {
            static _Atomic int n;
            wait_say(&n, "the uniform copies", site, "up to op %llu: made %llu of %llu queued; the copy thread %s", (unsigned long long)seq, (unsigned long long)atomic_load(&g_ubc_done),
                     (unsigned long long)atomic_load(&g_ubc_head), atomic_load(&g_ubc_sleeping) ? "sleeps" : "is awake");
        }
    }
    if (ws_on()) { ws_put(WS_UBC, w0, 1); ubc_hist(ws_t0() - w0, slept); }
}
#define ubc_wait(seq) ubc_wait_at(seq, LOCK_SITE)
// The [waits] line's part for the uniform copies (ws_report, DM_NVN_WAITS=1): the waits by length and the copy thread's polls since the last line, per frame
static size_t ubc_stats(char *out, size_t n, uint64_t frames) {
    uint64_t h[7], sl = atomic_exchange(&g_ubc_slept, 0), ph = atomic_exchange(&g_ubc_poll_hit, 0), pf = atomic_exchange(&g_ubc_poll_fast, 0), pm = atomic_exchange(&g_ubc_poll_miss, 0), all = 0;
    for (int i = 0; i < 7; i++) { h[i] = atomic_exchange(&g_ubc_hist[i], 0); all += h[i]; }
    if (!all && !ph && !pm) return 0;
    double f = frames ? (double)frames : 1;
    int w = snprintf(out, n, " uniform copy waits by length <1 µs %.2f / <2 %.2f / <5 %.2f / <10 %.2f / <50 %.2f / <500 %.2f / more %.2f (slept %.2f; spin: %s), copy thread polls after a burst found the next push %.2f (within 1 µs %.2f), went to sleep %.2f;",
                     h[0] / f, h[1] / f, h[2] / f, h[3] / f, h[4] / f, h[5] / f, h[6] / f, sl / f, dm_spin_wfet() ? "WFET up to 4 µs" : "4096 yields", ph / f, pf / f, pm / f);
    return w <= 0 ? 0 : (size_t)w < n ? (size_t)w : n - 1;
}
static inline uint64_t ubc_head(void) { return atomic_load_explicit(&g_ubc_head, memory_order_relaxed); }
// Queue a copy (submit thread only); returns the count of ops that must be made for it to be done
static uint64_t ubc_push(void *d, const void *s, size_t n) {
    static int started;
    if (!started) { pthread_t th; if (pthread_create(&th, NULL, ubc_thread, NULL)) MDIE("cannot start the uniform copy thread"); pthread_detach(th); started = 1; }
    uint64_t h = atomic_load_explicit(&g_ubc_head, memory_order_relaxed);
    if (h - atomic_load_explicit(&g_ubc_done, memory_order_acquire) >= UBC_N) ubc_wait(h - UBC_N + 1);
    g_ubc[h % UBC_N] = (ubc_op){d, s, n};
    atomic_store(&g_ubc_head, h + 1);
    ubc_kick();
    return h + 1;
}

enum {
    RO_CB_NEW, RO_CB_BEGIN, RO_CB_END, RO_COMMIT, RO_COMMIT_REAL, RO_COMMIT_UPLOAD_FB, RO_SIGNAL, RO_CB_BLOCK, RO_Q_BLOCK,
    RO_RE_BEGIN, RO_CE_BEGIN, RO_END,
    RO_BAR_QUEUE, RO_BAR_AFTER_STAGES, RO_BAR_ENCODER,
    RO_R_TABLE, RO_R_PSO, RO_R_DSS, RO_R_VIEWPORT, RO_R_SCISSOR, RO_R_VP_SC, RO_R_CULL, RO_R_WINDING, RO_R_FILL, RO_R_BIAS, RO_R_CLIP, RO_R_DBND, RO_R_SREF, RO_R_BLEND, RO_R_VIS, RO_R_AMP, RO_R_CMAP,
    RO_R_DRAW, RO_R_DRAW_INST, RO_R_DRAW_IND, RO_R_DRAW_IDX, RO_R_DRAW_IDX_ADDR, RO_R_DRAW_IDX_PSO, RO_R_DRAW_IDX_IND, RO_R_MESH, RO_R_MESH_IND, RO_R_EXEC_ICB, RO_R_STORE_C, RO_R_STORE_D, RO_R_STORE_S, RO_R_RESOLVE_C,
    RO_C_TABLE, RO_C_PSO, RO_C_DISPATCH, RO_C_DISPATCH_IND, RO_C_COPY_BB, RO_C_COPY_BT, RO_C_COPY_BT_OPT, RO_C_COPY_TB, RO_C_COPY_TB_OPT, RO_C_COPY_TT, RO_C_FILL,
    RO_T_ADDR, RO_T_ADDR2, RO_T_ADDR_BATCH, RO_T_TEX, RO_T_TEX_BATCH, RO_T_SAMP, RO_T_SAMP_BATCH,
    RO_LABEL, RO_R_TS, RO_C_TS,   // diagnostics: DM_NVN_ENC_LABEL, DM_NVN_GPUPROF
    RO_NOTE,   // a[0] an _Atomic uint64_t, a[1] a value: the encode thread has made every call before this one (rec_note_wait)
    RO_FLUSH,   // the held submissions go to the queue here (rec_flush_held: a present of the game's own texture)
};
typedef struct { uint32_t op, nobj; uint64_t a[15]; } rec_t;   // the first nobj slots hold retained objects (0 for nil), released once the call is made
enum { REC_BLK_OLD = 256, REC_BLK_DEFAULT = 1024, REC_BLK_MAX = 2048, REC_ALIGN = 128 };
// A record is one 128-byte cache line of Apple's cores, written by the submit thread and read by the encode thread: r[] starts on a line (it was at offset 16, so every record
// spanned two lines and each line moved between the cores twice), and blocks are allocated on a line (rec_blk_new: posix_memalign; malloc promises 16 bytes)
typedef struct rec_blk { struct rec_blk *next; int n; _Alignas(REC_ALIGN) rec_t r[]; } rec_blk;
_Static_assert(sizeof(rec_t) == REC_ALIGN && offsetof(rec_blk, r) % REC_ALIGN == 0, "a record is one cache line, and r[] starts on one");
// Records a block holds: DM_NVN_REC_BLK=<n> (16 to 2048; 0: 256, the old size), read once before the first block. A block goes to the encode thread when it is full, at a commit, a cut
// segment or a drain, and each hand-over to a sleeping encode thread is a wake (g_rb_wakes, the threads line). Upstream NXNative 6ccaca8e2 went from 256 to 2048; NX 18 takes 1024 by
// default, as a larger block also starts the encode thread later in a submission, so more of a submission's encoding is left after its commit
static int g_rec_blk;
static int rec_blk_n(void) {
    if (__builtin_expect(g_rec_blk > 0, 1)) return g_rec_blk;
    const char *e = getenv("DM_NVN_REC_BLK"); int v = e && *e ? atoi(e) : REC_BLK_DEFAULT; if (e && *e && !v) v = REC_BLK_OLD;
    g_rec_blk = v < 16 ? 16 : v > REC_BLK_MAX ? REC_BLK_MAX : v;
    if (e && *e) MLOG("DM_NVN_REC_BLK=%s: the encode thread's blocks hold %d records (%d by default)", e, g_rec_blk, REC_BLK_DEFAULT);
    return g_rec_blk;
}
static rec_blk *rec_blk_new(void) { void *p = NULL; if (posix_memalign(&p, REC_ALIGN, offsetof(rec_blk, r) + (size_t)rec_blk_n() * sizeof(rec_t))) MDIE("deferred encoding: out of memory"); return p; }

// On by default on iOS: Breath of the Wild on an iPhone 17 Pro Max (handheld, the Great Plateau) took about 8 ms of submit thread per frame without it and 3.3–4.5 ms with it
static int g_rec = -1;
static inline int rec_on(void) {
    if (__builtin_expect(g_rec >= 0, 1)) return g_rec;
    const char *e = getenv("DM_NVN_ENC_THREAD");
#if TARGET_OS_IPHONE
    g_rec = !e || atoi(e) > 0;
#else
    g_rec = e ? atoi(e) > 0 : DM_GAME_ENC_THREAD;   // the profile's enc_thread: Need for Speed: Hot Pursuit Remastered waits on its fence each frame, so encoding on its thread took its 60 fps frame from 18.1 to 16.7 ms
#endif
    if (g_rec) MLOG("Metal encoding runs on its own thread (DM_NVN_ENC_THREAD=0 turns it off)");
    return g_rec;
}
DM_LINE(pthread_mutex_t, g_rb_mu, PTHREAD_MUTEX_INITIALIZER);
#define g_rb_mu (g_rb_mu_line_.g_rb_mu)
static pthread_cond_t g_rb_work = PTHREAD_COND_INITIALIZER, g_rb_idle = PTHREAD_COND_INITIALIZER;
DM_LINE(rec_blk *, g_rb_cur);   // the submit thread's open block (touched on every rec_put: isolated from g_rb_mu / encode-thread queue state)
#define g_rb_cur (g_rb_cur_line_.g_rb_cur)
static rec_blk *g_rb_head, *g_rb_tail, *g_rb_free;              // blocks waiting for the encode thread; empty blocks
static int g_rb_busy, g_rb_started, g_rb_sleeping, g_rb_nfree;  // the encode thread is working through a block; the thread exists; it waits for work; free-list depth
static int g_rb_re_idx = -1;                                    // submit thread: index of open pass's RO_RE_BEGIN inside g_rb_cur (-1 if published/none)
enum { REC_POLL = 2000, REC_POLL_NS = 2000, REC_FREE_CAP = 64 }; // 2 us WFET burst poll before sleeping on g_rb_work; free-block list cap
DM_LINE(_Atomic int, g_rec_sub_depth);                          // queued/active submission depth (0 wakes rec_thread immediately to flush held commits)
#define g_rec_sub_depth (g_rec_sub_depth_line_.g_rec_sub_depth)
DM_LINE(_Atomic uint64_t, g_rb_has_work);                       // 1 while a block is queued or drain requested (isolated line for WFET poll)
#define g_rb_has_work (g_rb_has_work_line_.g_rb_has_work)
DM_LINE(_Atomic uint64_t, g_rb_wakes);                          // the encode thread's returns from its wait for work (rec_publish / rec_own_push signals, and spurious ones): the threads line (mtl_rec_wakes)
#define g_rb_wakes (g_rb_wakes_line_.g_rb_wakes)
uint64_t mtl_rec_wakes(void) { return atomic_load_explicit(&g_rb_wakes, memory_order_relaxed); }

static inline uint64_t rec_obj(id o) { return o ? (uint64_t)(uintptr_t)CFBridgingRetain(o) : 0; }
static inline uint64_t rec_ptr(__unsafe_unretained id o) { return (uint64_t)(uintptr_t)(__bridge void *)o; }
static inline id rec_id(uint64_t v) { return (__bridge id)(void *)(uintptr_t)v; }
static inline uint64_t rec_f(float f) { uint32_t u; memcpy(&u, &f, 4); return u; }
static inline float rec_fv(uint64_t v) { uint32_t u = (uint32_t)v; float f; memcpy(&f, &u, 4); return f; }

// Kept for nvn_mtl.m gpu_gone_release and legacy gfx tests; RO_NOTE and rec_note_wait_* are lock-free (WFET + os_sync_wait_on_address)
DM_LINE(pthread_mutex_t, g_note_mu, PTHREAD_MUTEX_INITIALIZER);
#define g_note_mu (g_note_mu_line_.g_note_mu)
static pthread_cond_t g_note_cv = PTHREAD_COND_INITIALIZER;
enum { REC_NOTE_SPIN = 4096, REC_NOTE_SPIN_NS = 4000, REC_NOTE_SLICE_NS = 50000000ull };
static inline uint64_t rec_note_spin_ns(void) { return dm_gov_spin_scale_ns(REC_NOTE_SPIN_NS, dm_thermal_fast()); }
DM_LINE(_Atomic uint32_t, g_note_waiting);                      // waiters asleep or entering os_sync_wait_on_address on a RO_NOTE word
#define g_note_waiting (g_note_waiting_line_.g_note_waiting)
static inline void rec_note_publish(_Atomic uint64_t *p, uint64_t v) {
    uint64_t cur = atomic_load_explicit(p, memory_order_relaxed);
    if (v > cur) {
        while (v > cur && !atomic_compare_exchange_weak_explicit(p, &cur, v, memory_order_seq_cst, memory_order_relaxed)) {}
    } else {
        atomic_thread_fence(memory_order_seq_cst);
    }
    if (__builtin_expect(atomic_load_explicit(&g_note_waiting, memory_order_seq_cst) != 0, 0))
        os_sync_wake_by_address_all((void *)p, sizeof(uint64_t), OS_SYNC_WAKE_BY_ADDRESS_NONE);
}

// What the encode thread is doing, for the freeze detector's dump (nvn_mtl.m mtl_stall_dump): set where it may wait (for work, for the uniform copies, for the residency commit lock)
// and around its queue calls, with the time it entered the state (mach ticks); not per record, so a block's calls cost nothing more
enum { RX_IDLE, RX_BLOCK, RX_UBC, RX_RESLOCK, RX_COMMIT, RX_SIGNAL, RX_CB_BLOCK, RX_Q_BLOCK, RX_NOTE, RX_N };
static const char *const rx_name[RX_N] = {"waiting for work", "making a block's calls", "waiting for the uniform copies (ubc_wait)", "waiting for the residency commit lock",
    "in the queue's commit", "in the queue's event signal", "in a framework's encoding (RO_CB_BLOCK)", "in a queue operation (RO_Q_BLOCK)", "publishing a note"};
static _Atomic uint32_t g_rx_state; static _Atomic uint64_t g_rx_since;
static inline void rx_set(uint32_t s) { atomic_store_explicit(&g_rx_since, mach_absolute_time(), memory_order_relaxed); atomic_store_explicit(&g_rx_state, s, memory_order_relaxed); }
// The encode thread's state for a wait's 10 s line: what it does and for how long
static void rx_now(char *out, size_t size) {
    uint32_t st = atomic_load_explicit(&g_rx_state, memory_order_relaxed); uint64_t since = atomic_load_explicit(&g_rx_since, memory_order_relaxed), now = mach_absolute_time();
    snprintf(out, size, "the encode thread %s for %.1f s", rx_name[st < RX_N ? st : 0], since && now > since ? mach_s(now - since) : 0.0);
}
// Wait until the encode thread has passed a RO_NOTE of at least v on p (only the encode thread's progress through what is queued, never the GPU). At the 10 s mark it says so once,
// with the caller's site and what the encode thread is doing (nvn_mtl.m wait_say), and waits on. Under the suspend's limit (nvn_mtl.m t_drain_by: snap_drain in mtl_drain_by) it
// ends there; the caller reads the note again
static void rec_note_wait_at(_Atomic uint64_t *p, uint64_t v, const char *site) {
    if (atomic_load_explicit(p, memory_order_acquire) >= v) return;
    wn_in(WN_NOTE, v);
    uint64_t spin_ns = rec_note_spin_ns();
    if (spin_ns && dm_spin_ge64(p, v, spin_ns, REC_NOTE_SPIN)) {
        (void)atomic_load_explicit(p, memory_order_acquire);
    } else {
        wait_mark m; wait_mark_set(&m);   // the 10 s line, once; the wait is as long as before
        atomic_fetch_add_explicit(&g_note_waiting, 1, memory_order_seq_cst);
        for (;;) {
            uint64_t cur = atomic_load_explicit(p, memory_order_seq_cst);
            if (cur >= v || drain_over()) break;
            uint64_t step = REC_NOTE_SLICE_NS;   // <= 50 ms slice so gpu_gone() / external wakes never stall
            uint64_t dl = drain_left();
            if (dl < step) step = dl;
            if (!m.told) {
                uint64_t wl = wait_mark_left(&m);
                if (wl < step) step = wl;
            }
            if (step) os_sync_wait_on_address_with_timeout((void *)p, cur, sizeof(uint64_t), OS_SYNC_WAIT_ON_ADDRESS_NONE, OS_CLOCK_MACH_ABSOLUTE_TIME, step);
            cur = atomic_load_explicit(p, memory_order_acquire);
            if (cur >= v || drain_over()) break;
            if (wait_mark_due(&m)) { static _Atomic int n; char rx[160]; rx_now(rx, sizeof rx); wait_say(&n, "the encode thread's note", site, "value %llu, the note at %llu; %s", (unsigned long long)v, (unsigned long long)cur, rx); }
        }
        atomic_fetch_sub_explicit(&g_note_waiting, 1, memory_order_relaxed);
    }
    wn_out(WN_NOTE);
}
#define rec_note_wait(p, v) rec_note_wait_at(p, v, LOCK_SITE)
// Bounded wait for the display link callback (DM_NVN_LINK_NOWAIT): wait until p >= v or CACurrentMediaTime() reaches deadline. Returns 1 if p >= v, 0 if the deadline arrived first
static int rec_note_wait_until(_Atomic uint64_t *p, uint64_t v, double deadline) {
    if (!v || atomic_load_explicit(p, memory_order_acquire) >= v) return 1;
    if (deadline <= 0) { rec_note_wait(p, v); return 1; }
    wn_in(WN_NOTE, v);
    double rem = deadline - CACurrentMediaTime();
    if (rem > 0) {
        uint64_t cap_ns = rec_note_spin_ns();
        uint64_t spin_ns = rem * 1e9 < (double)cap_ns ? (uint64_t)(rem * 1e9) : cap_ns;
        if (!spin_ns || !dm_spin_ge64(p, v, spin_ns, REC_NOTE_SPIN)) {
            atomic_fetch_add_explicit(&g_note_waiting, 1, memory_order_seq_cst);
            for (;;) {
                uint64_t cur = atomic_load_explicit(p, memory_order_seq_cst);
                if (cur >= v || drain_over()) break;
                rem = deadline - CACurrentMediaTime();
                if (rem <= 0) break;
                if (rem > 0.01) rem = 0.01;
                uint64_t step_ns = (uint64_t)(rem * 1e9);
                if (step_ns < 1000) step_ns = 1000;
                os_sync_wait_on_address_with_timeout((void *)p, cur, sizeof(uint64_t), OS_SYNC_WAIT_ON_ADDRESS_NONE, OS_CLOCK_MACH_ABSOLUTE_TIME, step_ns);
            }
            atomic_fetch_sub_explicit(&g_note_waiting, 1, memory_order_relaxed);
        }
    }
    int ok = atomic_load_explicit(p, memory_order_acquire) >= v;
    wn_out(WN_NOTE);
    return ok;
}

// ---------- The encode thread ----------
// Parallel 2-P-core RO_* pass-boundary encoding (Wave 62):
// Twin MTL4ArgumentTable registry (g_rx_tabs / g_rx_tabs_aux) and lightweight shadow snapshot (rx_tab_snap_t)
// allow two independent rx_ctx_t instances to encode slice 0 (dm-encode) and slice 1 (g_rx_par_q) concurrently
// into two distinct MTL4CommandBuffers with zero shared mutable state, then submit [cb0, cb1] atomically.
enum { RX_TAB_MAX = 32, RX_TAB_BUF_SLOTS = 32, RX_TAB_TEX_SLOTS = 32, RX_TAB_SAMP_SLOTS = 16 };
typedef struct {
    uint32_t bmask, tmask;
    uint16_t smask;
    uint8_t  overflow;
    uint64_t buf[RX_TAB_BUF_SLOTS];
    uint64_t tex[RX_TAB_TEX_SLOTS];
    uint64_t samp[RX_TAB_SAMP_SLOTS];
} rx_tab_state_t;
typedef struct {
    int ntabs;
    rx_tab_state_t t[RX_TAB_MAX];
} rx_tab_snap_t;
typedef struct {
    uint32_t bmask[RX_TAB_MAX];
    uint32_t tmask[RX_TAB_MAX];
    uint16_t smask[RX_TAB_MAX];
} rx_tab_dirty_t;
typedef struct {
    __strong id *cb_slot;
    __strong id *enc_slot;
    __strong id *ce_slot;
    int *is_render_p;
    int *is_compute_p;
    int is_aux;
    __strong id *tabs;
    rx_tab_snap_t *tab_snap;
    rx_tab_dirty_t *tab_dirty;
    uint64_t res_add_seq;
} rx_ctx_t;

static id g_rx_cb, g_rx_enc, g_rx_ce;   // the encode thread's real command buffer and open encoder
static int g_rx_is_render, g_rx_is_compute;
DM_LINE(os_unfair_lock, g_rx_tabs_lk, OS_UNFAIR_LOCK_INIT);
#define g_rx_tabs_lk (g_rx_tabs_lk_line_.g_rx_tabs_lk)
static id g_rx_tabs[RX_TAB_MAX];
static id g_rx_tabs_aux[RX_TAB_MAX];
static MTL4ArgumentTableDescriptor *g_rx_tab_descs[RX_TAB_MAX];
static uint64_t g_rx_tabs_ptr[RX_TAB_MAX];
DM_LINE(_Atomic int, g_rx_tabs_n, 0);
#define g_rx_tabs_n (g_rx_tabs_n_line_.g_rx_tabs_n)
static rx_tab_snap_t g_rx_tab_shadow;
static rx_ctx_t g_rx_main = {
    .cb_slot = &g_rx_cb,
    .enc_slot = &g_rx_enc,
    .ce_slot = &g_rx_ce,
    .is_render_p = &g_rx_is_render,
    .is_compute_p = &g_rx_is_compute,
    .is_aux = 0,
    .tabs = g_rx_tabs,
    .tab_snap = &g_rx_tab_shadow,
    .tab_dirty = NULL,
    .res_add_seq = 0
};

static int g_rx_cb_begun;   // W63-3: encode thread only: 1 while g_rx_cb has begun with g_rx_alloc and not yet ended
static __strong id<MTL4CommandAllocator> g_rx_alloc;   // W63-3: encode thread only: allocator active on g_rx_cb (for mid-CB tail pass splitting)

DM_LINE(_Atomic uint64_t, g_rx_par_commits, 0);
#define g_rx_par_commits (g_rx_par_commits_line_.g_rx_par_commits)
enum { RX_PAR_MIN_DRAWS_DEF = 1200, RX_PAR_MIN_SLICE_DEF = 300, RX_PAR_MIN_DRAWS_LOW = 500, RX_PAR_MIN_SLICE_LOW = 180 };
static int g_rx_par_min_draws = RX_PAR_MIN_DRAWS_DEF;
static int g_rx_par_min_slice = RX_PAR_MIN_SLICE_DEF;
static void rec_par_set_thresholds(int min_draws, int min_slice) {
    g_rx_par_min_draws = min_draws > 0 ? min_draws : 1200;
    g_rx_par_min_slice = min_slice > 0 ? min_slice : 300;
}
static inline int rx_tab_find(uint64_t ptr) {
    if (!ptr) return -1;
    // g_rx_tabs_ptr[] is append-only (entries are never removed or reassigned), so a 1-entry TLS MRU cache
    // avoids repeated memory_order_acquire loads and linear scans on hot RO_T_* / RO_R_TABLE records.
    static __thread uint64_t t_last_ptr;
    static __thread int t_last_ti = -1;
    if (__builtin_expect(ptr == t_last_ptr && t_last_ti >= 0, 1)) return t_last_ti;
    int n = atomic_load_explicit(&g_rx_tabs_n, memory_order_acquire);
    for (int i = 0; i < n; i++) {
        if (g_rx_tabs_ptr[i] == ptr) { t_last_ptr = ptr; t_last_ti = i; return i; }
    }
    return -1;
}
static void rx_tab_register(id real, MTL4ArgumentTableDescriptor *desc) {
    if (!real) return;
    uint64_t ptr = (uint64_t)(uintptr_t)(__bridge void *)real;
    os_unfair_lock_lock(&g_rx_tabs_lk);
    int n = atomic_load_explicit(&g_rx_tabs_n, memory_order_relaxed);
    for (int i = 0; i < n; i++) {
        if (g_rx_tabs_ptr[i] == ptr) {
            if (desc && !g_rx_tab_descs[i]) g_rx_tab_descs[i] = [desc copy];
            os_unfair_lock_unlock(&g_rx_tabs_lk);
            return;
        }
    }
    if (n < RX_TAB_MAX) {
        g_rx_tabs[n] = real;
        g_rx_tabs_aux[n] = nil;
        g_rx_tabs_ptr[n] = ptr;
        if (desc) {
            g_rx_tab_descs[n] = [desc copy];
        } else {
            MTL4ArgumentTableDescriptor *fd = [MTL4ArgumentTableDescriptor new];
            fd.maxBufferBindCount = 31;
            fd.maxTextureBindCount = RX_TAB_TEX_SLOTS;
            fd.maxSamplerStateBindCount = RX_TAB_SAMP_SLOTS;
            fd.initializeBindings = YES;
            g_rx_tab_descs[n] = fd;
        }
        atomic_store_explicit(&g_rx_tabs_n, n + 1, memory_order_release);
    }
    os_unfair_lock_unlock(&g_rx_tabs_lk);
}
static int rx_tabs_ensure_aux(void) {
    if (!g_dev) return 0;
    int n = atomic_load_explicit(&g_rx_tabs_n, memory_order_acquire);
    for (int i = 0; i < n; i++) {
        if (g_rx_tabs_aux[i]) continue;
        os_unfair_lock_lock(&g_rx_tabs_lk);
        if (!g_rx_tabs_aux[i] && g_rx_tab_descs[i]) {
            g_rx_tabs_aux[i] = [g_dev newArgumentTableWithDescriptor:g_rx_tab_descs[i] error:nil];
        }
        id aux = g_rx_tabs_aux[i];
        os_unfair_lock_unlock(&g_rx_tabs_lk);
        if (!aux) return 0;
    }
    return 1;
}
static dispatch_queue_t rx_par_q(void) {
    static dispatch_once_t once;
    static dispatch_queue_t g_rx_par_q;
    dispatch_once(&once, ^{
        dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0);
        g_rx_par_q = dispatch_queue_create("dm.nvn.rec.par", attr);
    });
    return g_rx_par_q;
}
static dispatch_group_t rx_par_grp(void) {
    static dispatch_once_t once;
    static dispatch_group_t grp;
    dispatch_once(&once, ^{ grp = dispatch_group_create(); });
    return grp;
}
static inline void rx_snap_note_buf(rx_tab_snap_t *snap, rx_tab_dirty_t *dirty, int ti, uint64_t val, NSUInteger idx) {
    if (!snap || ti < 0 || ti >= RX_TAB_MAX) return;
    if (ti >= snap->ntabs) snap->ntabs = ti + 1;
    if (idx < RX_TAB_BUF_SLOTS) {
        snap->t[ti].buf[idx] = val;
        snap->t[ti].bmask |= (1u << idx);
        if (dirty) dirty->bmask[ti] |= (1u << idx);
    } else {
        snap->t[ti].overflow = 1;
    }
}
static inline void rx_snap_note_tex(rx_tab_snap_t *snap, rx_tab_dirty_t *dirty, int ti, uint64_t val, NSUInteger idx) {
    if (!snap || ti < 0 || ti >= RX_TAB_MAX) return;
    if (ti >= snap->ntabs) snap->ntabs = ti + 1;
    if (idx < RX_TAB_TEX_SLOTS) {
        snap->t[ti].tex[idx] = val;
        snap->t[ti].tmask |= (1u << idx);
        if (dirty) dirty->tmask[ti] |= (1u << idx);
    } else {
        snap->t[ti].overflow = 1;
    }
}
static inline void rx_snap_note_samp(rx_tab_snap_t *snap, rx_tab_dirty_t *dirty, int ti, uint64_t val, NSUInteger idx) {
    if (!snap || ti < 0 || ti >= RX_TAB_MAX) return;
    if (ti >= snap->ntabs) snap->ntabs = ti + 1;
    if (idx < RX_TAB_SAMP_SLOTS) {
        snap->t[ti].samp[idx] = val;
        snap->t[ti].smask |= (uint16_t)(1u << idx);
        if (dirty) dirty->smask[ti] |= (uint16_t)(1u << idx);
    } else {
        snap->t[ti].overflow = 1;
    }
}
static inline void rx_snap_apply_rec(rx_tab_snap_t *snap, const rec_t *r) {
    const uint64_t *a = r->a;
    switch (r->op) {
    case RO_T_ADDR:
    case RO_R_DRAW_IDX_ADDR: {
        int ti = rx_tab_find(a[0]);
        if (ti >= 0) rx_snap_note_buf(snap, NULL, ti, a[1], (NSUInteger)a[2]);
        break;
    }
    case RO_T_ADDR2: {
        int ti0 = rx_tab_find(a[0]), ti1 = rx_tab_find(a[3]);
        if (ti0 >= 0) rx_snap_note_buf(snap, NULL, ti0, a[1], (NSUInteger)a[2]);
        if (ti1 >= 0) rx_snap_note_buf(snap, NULL, ti1, a[4], (NSUInteger)a[5]);
        break;
    }
    case RO_T_ADDR_BATCH: {
        int ti = rx_tab_find(a[0]);
        if (ti >= 0) {
            uint64_t hdr = a[1]; unsigned cnt = (unsigned)(hdr & 0xf);
            for (unsigned k = 0; k < cnt; k++) rx_snap_note_buf(snap, NULL, ti, a[2 + k], (NSUInteger)((hdr >> (4 + 5 * k)) & 0x1f));
        }
        break;
    }
    case RO_T_TEX: {
        int ti = rx_tab_find(a[0]);
        if (ti >= 0) rx_snap_note_tex(snap, NULL, ti, a[1], (NSUInteger)a[2]);
        break;
    }
    case RO_T_TEX_BATCH: {
        int ti = rx_tab_find(a[0]);
        if (ti >= 0) {
            uint64_t hdr = a[1]; unsigned cnt = (unsigned)(hdr & 0xf);
            for (unsigned k = 0; k < cnt; k++) rx_snap_note_tex(snap, NULL, ti, a[2 + k], (NSUInteger)((hdr >> (4 + 7 * k)) & 0x7f));
        }
        break;
    }
    case RO_T_SAMP: {
        int ti = rx_tab_find(a[0]);
        if (ti >= 0) rx_snap_note_samp(snap, NULL, ti, a[1], (NSUInteger)a[2]);
        break;
    }
    case RO_T_SAMP_BATCH: {
        int ti = rx_tab_find(a[0]);
        if (ti >= 0) {
            uint64_t hdr = a[1]; unsigned cnt = (unsigned)(hdr & 0xf);
            for (unsigned k = 0; k < cnt; k++) rx_snap_note_samp(snap, NULL, ti, a[2 + k], (NSUInteger)((hdr >> (4 + 7 * k)) & 0x7f));
        }
        break;
    }
    default: break;
    }
}
// ---------- Submissions committed together ----------
// A submission's commit is held while the GPU still runs a main command buffer committed earlier: its command buffer is ended and kept, the next submissions' go into command buffers
// of their own, and the held ones reach the queue in one commit call, in order. A game that splits its frame at every event signal makes many small submissions (Ocarina of Time 22
// to 30 a frame, each cut again at its waits, signals and fences by the queue scheduler), and they all reach the queue within a few milliseconds, behind the frame's first one.
// Command buffers queued behind running work are the condition for the kernel's stall (docs/reference/frame-rate.md, "The GPU idles with the next command buffer already
// committed"): on upstream's iPhone 17, with the GPU at a low clock, the second command buffer of a frame started 22 to 37 ms after the first had ended in three frames of four, the GPU
// then read 55 to 75 % busy and its governor never raised the clock again (5 to 12 fps where the same scene holds 30). The held ones are committed when the GPU runs out of work (read at the
// end of an encoder, and every 50 us while nothing is recorded, for half a millisecond at most), when the submit thread drains the encode thread, at a present without a snapshot (RO_FLUSH), and before anything else goes to the queue
// (an upload batch, a snapshot copy, a one-off command buffer in order, a queue operation, a signal of its own): each command buffer keeps its place among those exactly as when it was
// committed on its own. Upstream's first version put the next submissions into the held command buffer itself; an upload batch recorded inside a submission then went to the queue after
// the draws of that submission recorded before it, which sampled the textures before their upload (pink and dark flashes on the iPhone, and a GPU error and recovery). Each held
// submission's feedback gets its own part of the commit's GPU time, from the stamp its successor's first encoder writes (ts_sub_begin) where there is one, so a counter report that falls
// back to its command buffer's times (rep_ticks) reads what it read on its own. DM_NVN_SUB_MERGE=0 commits every submission on its own again (ab: alternates with the DM_AB phases)
// Whether the GPU still has work is read from an event the encode thread signals after each of its commits (g_rx_ev: the GPU has run out of its work once that reads g_rx_seq):
// the GPU writes it as it gets there, about 0.04 ms after the work's end on upstream's M6, where the commit feedback runs 0.08-1.2 ms after it, and nothing woke the encode thread for it
// (it looked at the end of its next encoder or after a 150 us wait), so each held batch sat that long in front of an idle GPU. An upload batch or a snapshot copy counts as
// work too. DM_NVN_SUB_IDLE_FB=1 reads the commit feedback's count instead, as upstream's first version did (ab: alternates with the DM_AB phases, for measurement)
enum { RX_PEND_MAX = 48 };
static id g_rx_held_cb[RX_PEND_MAX]; static DmCommitFB *g_rx_fb[RX_PEND_MAX]; static id g_rx_stamp_heap[RX_PEND_MAX]; static int g_rx_stamp[RX_PEND_MAX], g_rx_npend;   // the held submissions, oldest first; stamp: the heap slot of the boundary after it (-1: none)
static int g_rx_after, g_rx_want_stamp;   // the last record was a held commit (or its signal or note); the next boundary stamp is the last held submission's end
static uint64_t g_rx_ubc;   // the newest uniform shadow the held submissions read (ubc_wait at the commit)
static struct { uint64_t v; _Atomic uint64_t *p; } g_rx_post[2 * RX_PEND_MAX + 4]; static id g_rx_post_ev[2 * RX_PEND_MAX + 4]; static int g_rx_npost;   // the signals (an event) and notes that followed held commits: made after the real one, in order
DM_LINE(_Atomic int, g_rx_fly);       // main command buffers committed and not reported back (Metal feedback queue + encode thread)
#define g_rx_fly (g_rx_fly_line_.g_rx_fly)
DM_LINE(_Atomic int, g_rx_held);      // commits are held (rec_drain waits for them)
#define g_rx_held (g_rx_held_line_.g_rx_held)
DM_LINE(_Atomic int, g_rx_drain);     // rec_drain callers waiting (submit thread + encode thread)
#define g_rx_drain (g_rx_drain_line_.g_rx_drain)
static _Atomic int g_rx_busy_hold;    // tests: the GPU counts as busy
static id<MTLSharedEvent> g_rx_ev; static uint64_t g_rx_seq;   // signalled with ++g_rx_seq after every commit of the encode thread (rx_mark)
static uint64_t g_rx_merged, g_rx_cbs; static int g_rx_last_nb;   // submissions held and committed with a later one; commit calls of main command buffers; command buffers in the last one
static int sw_mode(const char *name, int dflt); static inline int sw_on(int m);
static void rca_queue_guard(uint64_t seq);   // nvn_mtl.m: commits what the replay handed off (DM_NVN_RES_ASYNC), before the encode thread's queue commits
static uint64_t res_seq_now(void);   // nvn_mtl.m: the next residency change's number; a record that commits keeps it, so its guard needs only the changes before it (DM_NVN_RES_PREWIRE)
static uint64_t g_rx_res_seq;   // the largest of those numbers among the main command buffers rx_commit commits next (held ones included); 0 none yet
static int rx_merge_on(void) {
    static int v = -1;
    if (v < 0) { const char *e = getenv("DM_NVN_SUB_MERGE"); v = e && !strncmp(e, "ab", 2) ? sw_mode("DM_NVN_SUB_MERGE", 0) : !(e && !strcmp(e, "0"));
        if (!v) MLOG("DM_NVN_SUB_MERGE=0: every submission is committed on its own"); }
    return sw_on(v);
}
// The replay's cut decision (nvn_mtl.m sub_cut, pass_split_try; DM_NVN_CUT_EVENT) reads the same event from its own thread: g_rx_seq_pub is g_rx_seq once its signal is queued,
// g_rx_made the main command buffers the encode thread has put on the queue (held ones count when they go), g_rec_cmts the ones the replay recorded (the replay thread only)
DM_LINE(_Atomic uint64_t, g_rx_seq_pub);
#define g_rx_seq_pub (g_rx_seq_pub_line_.g_rx_seq_pub)
DM_LINE(_Atomic uint64_t, g_rx_made);
#define g_rx_made (g_rx_made_line_.g_rx_made)
static uint64_t g_rec_cmts;
static void rx_mark(void) { if (!g_rx_ev) g_rx_ev = [g_dev newSharedEvent]; [g_q4 signalEvent:g_rx_ev value:++g_rx_seq]; atomic_store_explicit(&g_rx_seq_pub, g_rx_seq, memory_order_release); }   // after a commit, under the residency commit lock
static int rx_busy(void) {   // the GPU still runs work the encode thread committed
    static int fbm = -1; if (fbm < 0) fbm = sw_mode("DM_NVN_SUB_IDLE_FB", 0);
    if (atomic_load_explicit(&g_rx_busy_hold, memory_order_relaxed)) return 1;
    if (fbm && sw_on(fbm)) return atomic_load(&g_rx_fly) > 0;
    return g_rx_ev && g_rx_ev.signaledValue < g_rx_seq;
}
static double rx_stamp_s(id heap, int slot) {   // a boundary stamp in seconds on the Mach clock, as a commit feedback's GPU times are; 0 when it was not written
    if (!heap || slot < 0) return 0;
    NSData *d = [(id<MTL4CounterHeap>)heap resolveCounterRange:NSMakeRange((NSUInteger)slot, 1)]; const MTL4TimestampHeapEntry *en = d.bytes;
    if (!en || d.length < sizeof *en || !en->timestamp) return 0;
    MTLTimestamp cpu = 0, gpu = 0; [g_dev sampleTimestamps:&cpu gpuTimestamp:&gpu];
    static double scale; if (!scale) { uint64_t hz = [g_dev queryTimestampFrequency]; scale = hz ? 1e9 / (double)hz : 1; }
    double ago = (double)gpu - (double)en->timestamp * scale;
    return cpu && ago >= 0 && ago < 2e9 ? ((double)cpu - ago) / 1e9 : 0;
}
// Pooled fixed-size feedback/timestamp batch for multi-CB rx_commit(): eliminates NSMutableArray/NSMutableData heap churn per merged commit.
typedef struct rx_batch {
    struct rx_batch *next;
    CFTypeRef fbs[RX_PEND_MAX + 1];
    CFTypeRef heaps[RX_PEND_MAX];
    int stamps[RX_PEND_MAX];
    int n, cnt;
} rx_batch;
DM_LINE(os_unfair_lock, g_rx_batch_lk, OS_UNFAIR_LOCK_INIT);
#define g_rx_batch_lk (g_rx_batch_lk_line_.g_rx_batch_lk)
enum { RX_BATCH_POOL_MAX = 16 };
static inline int rx_batch_pool_cap(void) {
    int cap = dm_gov_rec_free_cap(64);
    if (cap <= 16) return 4;
    if (cap <= 32) return 8;
    return RX_BATCH_POOL_MAX;
}
static inline uint64_t rx_hold_window_ns(void) {
    uint64_t hold_ns = 500000ull;
    if ((dm_gov_shield_flags() & NX_GOV_SHIELD_BURST_BOOST) != 0u || (dm_gov_is_active() && dm_gov_present_margin_us() < 0)) {
        hold_ns = 120000ull;
    } else if (dm_gov_is_precooling() && dm_gov_present_margin_us() > 4000) {
        hold_ns = 650000ull;
    }
    return hold_ns;
}
static rx_batch *g_rx_batch_free;
static int g_rx_batch_nfree;
static inline rx_batch *rx_batch_take(void) {
    rx_batch *b = NULL;
    os_unfair_lock_lock(&g_rx_batch_lk);
    if (g_rx_batch_free) { b = g_rx_batch_free; g_rx_batch_free = b->next; g_rx_batch_nfree--; }
    os_unfair_lock_unlock(&g_rx_batch_lk);
    if (!b) { b = (rx_batch *)calloc(1, sizeof *b); if (!b) MDIE("deferred encoding: out of memory"); }
    return b;
}
static inline void rx_batch_put(rx_batch *b) {
    if (!b) return;
    for (int i = 0; i < b->cnt; i++) if (b->fbs[i]) { CFRelease(b->fbs[i]); b->fbs[i] = NULL; }
    for (int i = 0; i < b->n; i++) if (b->heaps[i]) { CFRelease(b->heaps[i]); b->heaps[i] = NULL; }
    b->n = 0; b->cnt = 0;
    const int cap = rx_batch_pool_cap();
    os_unfair_lock_lock(&g_rx_batch_lk);
    if (g_rx_batch_nfree < cap) { b->next = g_rx_batch_free; g_rx_batch_free = b; g_rx_batch_nfree++; b = NULL; }
    os_unfair_lock_unlock(&g_rx_batch_lk);
    free(b);
}
// One commit call: the held command buffers, then (cur) the encode thread's own, ended by the caller, with its feedback own (nil: none). The held ones' feedback comes first
static void rx_commit(int cur, DmCommitFB *own, uint64_t ubc) {
    int n = g_rx_npend, nb = n + (cur != 0), cnt = nb; if (!nb) return;
    id<MTL4CommandBuffer> buffers[RX_PEND_MAX + 1];
    MTL4CommitOptions *o = [MTL4CommitOptions new];
    if (nb == 1) {
        // Single-CB fast path (covers both n == 0 and a single held CB flush): zero Foundation/heap allocations
        DmCommitFB *own_fb;
        if (n == 1) {
            buffers[0] = g_rx_held_cb[0];
            own_fb = g_rx_fb[0];
            g_rx_held_cb[0] = nil; g_rx_fb[0] = nil; g_rx_stamp_heap[0] = nil;
            g_rx_npend = 0; atomic_store(&g_rx_held, 0);
        } else {
            buffers[0] = g_rx_cb;
            own_fb = own;
        }
        if (g_rx_ubc > ubc) ubc = g_rx_ubc;
        g_rx_ubc = 0; g_rx_want_stamp = 0;
        rx_set(RX_UBC); ubc_wait(ubc);
        atomic_fetch_add(&g_rx_fly, 1);
        [o addFeedbackHandler:^(id<MTL4CommitFeedback> f) {
            atomic_fetch_sub(&g_rx_fly, 1);
            if (own_fb) for (void (^b)(id<MTL4CommitFeedback>) in own_fb->blocks) b(f);
        }];
    } else {
        rx_batch *batch = rx_batch_take();
        batch->n = n; batch->cnt = cnt;
        for (int i = 0; i < n; i++) {
            buffers[i] = g_rx_held_cb[i];
            batch->fbs[i] = g_rx_fb[i] ? CFBridgingRetain(g_rx_fb[i]) : NULL;
            batch->heaps[i] = g_rx_stamp_heap[i] ? CFBridgingRetain(g_rx_stamp_heap[i]) : NULL;
            batch->stamps[i] = g_rx_stamp[i];
            g_rx_held_cb[i] = nil; g_rx_fb[i] = nil; g_rx_stamp_heap[i] = nil;
        }
        if (cur) { buffers[n] = g_rx_cb; batch->fbs[n] = own ? CFBridgingRetain(own) : NULL; }
        if (g_rx_ubc > ubc) ubc = g_rx_ubc;
        g_rx_ubc = 0; g_rx_npend = 0; g_rx_want_stamp = 0; atomic_store(&g_rx_held, 0);
        rx_set(RX_UBC); ubc_wait(ubc);   // the uniform shadows these command buffers read
        atomic_fetch_add(&g_rx_fly, 1);
        [o addFeedbackHandler:^(id<MTL4CommitFeedback> f) {
            atomic_fetch_sub(&g_rx_fly, 1);
            double t[RX_PEND_MAX + 2]; t[0] = f.GPUStartTime; t[batch->cnt] = f.GPUEndTime;
            for (int i = 1; i < batch->cnt; i++) {
                double at = i - 1 < batch->n && batch->heaps[i - 1] ? rx_stamp_s((__bridge id)batch->heaps[i - 1], batch->stamps[i - 1]) : 0;
                t[i] = at > 0 && at >= t[0] && at <= t[batch->cnt] ? at : -1;
            }
            for (int i = batch->cnt - 1; i >= 1; i--) if (t[i] < 0 || t[i] > t[i + 1]) t[i] = t[i + 1];   // no stamp (an encoder with no work writes none): the submission ends where the next known boundary is
            for (int i = 0; i < batch->cnt; i++) {
                if (!batch->fbs[i]) continue;
                DmPartFB *part = [DmPartFB new]; part->t0 = t[i]; part->t1 = t[i + 1]; part->err = f.error;
                DmCommitFB *fbi = (__bridge DmCommitFB *)batch->fbs[i];
                for (void (^b)(id<MTL4CommitFeedback>) in fbi->blocks) b((id<MTL4CommitFeedback>)part);
            }
            rx_batch_put(batch);
        }];
    }
    rx_set(RX_RESLOCK);
    rca_queue_guard(g_rx_res_seq); g_rx_res_seq = 0;   // what the replay handed to the residency commit worker is in the set first (DM_NVN_RES_ASYNC, nvn_mtl.m res_commit_soon)
    res_commit_lock();   // apart from the residency set's commit, as the present snapshot's queue commit (nvn_mtl.m res_commit)
    rx_set(RX_COMMIT);
    Q4_COMMIT_TIMED(nb > 1 ? "the encode thread (RO_COMMIT, held main command buffers)" : "the encode thread (RO_COMMIT, a main command buffer)", [g_q4 commit:buffers count:(NSUInteger)nb options:o]);   // a commit of 100 ms or more says so (nvn_mtl.m q4_commit_slow)
    rx_mark(); res_commit_unlock();
    atomic_fetch_add_explicit(&g_rx_made, (uint64_t)nb, memory_order_release);
    rx_set(RX_BLOCK);
    if (cur) g_rx_cb = nil;
    g_rx_cbs++; g_rx_merged += (uint64_t)n; g_rx_last_nb = nb;
    for (int i = 0; i < g_rx_npost; i++) {   // what followed the held commits
        if (g_rx_post_ev[i]) { rx_set(RX_SIGNAL); [g_q4 signalEvent:g_rx_post_ev[i] value:g_rx_post[i].v]; g_rx_post_ev[i] = nil; rx_set(RX_BLOCK); }
        else rec_note_publish(g_rx_post[i].p, g_rx_post[i].v);
    }
    g_rx_npost = 0;
    if (g_rx_cbs % 20000 == 0) MLOG("held submissions: %llu commits of main command buffers so far, %llu submissions committed with a later one (DM_NVN_SUB_MERGE)", (unsigned long long)g_rx_cbs, (unsigned long long)g_rx_merged);
}
static void rx_flush(void) { if (g_rx_npend) rx_commit(0, nil, 0); }   // the held command buffers go to the queue now
static int rx_cut_hold_flush(void) { static int v = -1; if (v < 0) { const char *e = getenv("DM_NVN_CUT_HOLD"); v = !(e && !strcmp(e, "0")); } return v; }   // the block-start look (rec_thread) goes with DM_NVN_CUT_HOLD
// ---------- Repeated passes (DM_NVN_PASS_REPEAT=1; measurement only) ----------
DM_LINE(_Atomic uint64_t, g_cur_frame);   // the replay's frame (mtl_set_frame): the encode thread's policy tick and the repeated passes' frames
#define g_cur_frame (g_cur_frame_line_.g_cur_frame)
// Whether indirect command buffers could save encode time: per frame, the share of render passes whose recorded stream (every record between the pass's begin and its end: the
// op and the arguments it uses, object pointers included; the begin with its descriptor, a new object each frame, labels and timestamps left out) is byte-identical to a pass of the previous frame, with their draws and the encode
// thread's time in them. Hashed on the encode thread as it makes the records (each record's words folded with a rotation apiece, then one multiply into the pass's hash). Logged every 300 frames: "[pass repeat] up to frame N, per frame: ...".
// Off by default: t_pass_repeat measured the raw hashing at 3.3 ns a record on an M4 Max P core, 0.07 ms for a 20,000-record frame (about three times that on the iPhone's capped
// cores), over the 0.05 ms a frame an always-on count may cost; with L1 and L2 (below) 5.6-8.3 ns a record, and on the replay thread 0.07-0.09 ms a frame.
// Counts the encode thread's records only: DM_NVN_ENC_THREAD=0 gives no line
// The raw hash is a lower bound: argument blocks and uniform shadows live in the per-frame arena, so a pass that binds the same things at new addresses does not match. Two more
// hashes go beside it (the line's "normalized" part):
// - L1, structure: op codes, pipeline and depth-stencil states (cached objects: their pointers are their identities), fixed-function values and draw parameters; for an argument
//   table write (RO_T_ADDR / RO_T_TEX / RO_T_SAMP) only the slot, for a table bound (RO_R_TABLE) its stages and, at the next draw, which slots it holds; the index and
//   indirect buffers' addresses left out.
// - L2, bindings: L1 plus what is bound, by identity. An address in a frame arena (nvn_mtl.m pr_addr_id): its allocation's size, the offset into it and a hash of its bytes (up to
//   4 KB), where an arena address among those bytes (a uniform shadow, a handle table) counts by its size and offset only: an indirect command buffer reads the uniforms' contents as
//   it draws, so they may change. Any other address is a guest memory pool's buffer or another kept one, at a fixed address: the address is (pool, offset). A texture or sampler, in
//   a table write or inside a block, by its Metal resource ID, which is fixed for the view's or the sampler's life: the registration's view, the sampler key's state. The replay
//   computes an address's identity as it records (arena bytes are its own), into a word the record does not use otherwise (a[3] of RO_T_ADDR, a[13] / a[14] of a draw), only
//   with the switch on. A table's slots are kept per table as written (also between passes), and the first draw after a table is bound folds what the table then holds: a
//   slot the pass rewrites before drawing counts as rewritten, one it leaves counts as carried in.
// - The replay thread's CPU time (CLOCK_THREAD_CPUTIME_ID, as nvn_rtw_tick reads it) from a render pass's begin to its end, carried by the pass's RO_END record (a[0], with
//   PR_RP_MAGIC in a[1]), so the line can say how much of the translation falls in L1- and L2-identical passes. That is the time an indirect command buffer's reuse could save.
static int g_pr = -1;   // -1 not read, 0 off, 1 on
static int g_pr_rp = -1;   // the replay thread's copy (pr_rp_init: before its first record and its first arena); its per-record cost with the switch off is this one test
static uint64_t g_pr_rp_t0; static int g_pr_rp_open;   // the replay thread's CPU time at the open render pass's begin
enum { PR_RP_MAGIC = 0x5052 };
static void pr_rp_init(void) { if (g_pr_rp < 0) { const char *e = getenv("DM_NVN_PASS_REPEAT"); g_pr_rp = e && atoi(e) > 0; } }
static uint64_t pr_addr_id(uint64_t gpu);   // nvn_mtl.m: an address's identity for L2 (replay thread)
static inline void pr_rp_begin(void) { g_pr_rp_t0 = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID); g_pr_rp_open = 1; }
static inline void pr_rp_end(rec_t *r) {
    if (g_pr_rp_open) { r->a[0] = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - g_pr_rp_t0; r->a[1] = PR_RP_MAGIC; g_pr_rp_open = 0; } else r->a[1] = 0;
}
static uint8_t g_pr_nargs[RO_FLUSH + 1];   // the argument words an op uses (pr_init); 0 for ops that are not part of a pass's stream
static uint8_t g_pr_skip[RO_FLUSH + 1];    // the words L1 leaves out (addresses, tables), as a bit mask
enum { PR_MAX = 2048, PR_TABS = 16, PR_TSLOTS = 32 };
static uint64_t g_pr_h, g_pr_h1, g_pr_h2, g_pr_t0, g_pr_frame, g_pr_prev[3][PR_MAX], g_pr_this[3][PR_MAX];
static int g_pr_open, g_pr_draws, g_pr_nprev, g_pr_nthis, g_pr_frames;
static uint64_t g_pr_passes, g_pr_rep, g_pr_draws_all, g_pr_draws_rep, g_pr_ns, g_pr_ns_rep;
static uint64_t g_pr_rep1, g_pr_rep2, g_pr_draws_rep1, g_pr_draws_rep2, g_pr_rns, g_pr_rns1, g_pr_rns2;   // L1, L2; the replay thread's ns in passes, in L1- and L2-identical ones
// An argument table's slots as written (encode thread): buffers, textures, samplers by identity, and which are set
typedef struct { uint64_t t; uint32_t mb, mx, ms; uint64_t b[PR_TSLOTS], x[PR_TSLOTS], s[PR_TSLOTS]; } pr_tab;
static pr_tab g_pr_tab[PR_TABS]; static int g_pr_ntab, g_pr_tnext;
static struct { uint64_t t, s; } g_pr_pend[4]; static int g_pr_npend;   // tables bound in the open pass and not yet folded (by stages)
static pr_tab *pr_tab_of(uint64_t t) {
    for (int i = 0; i < g_pr_ntab; i++) if (g_pr_tab[i].t == t) return &g_pr_tab[i];
    pr_tab *p = &g_pr_tab[g_pr_ntab < PR_TABS ? g_pr_ntab++ : g_pr_tnext++ % PR_TABS];
    memset(p, 0, sizeof *p); p->t = t; return p;
}
static void pr_init(void) {
    const char *e = getenv("DM_NVN_PASS_REPEAT"); g_pr = e && atoi(e) > 0;
    static const struct { uint8_t op, n, skip; } na[] = {
        {RO_BAR_QUEUE, 3, 0}, {RO_BAR_AFTER_STAGES, 3, 0}, {RO_BAR_ENCODER, 3, 0},
        {RO_R_TABLE, 2, 1}, {RO_R_PSO, 1, 0}, {RO_R_DSS, 1, 0}, {RO_R_VIEWPORT, 6, 0}, {RO_R_SCISSOR, 4, 0}, {RO_R_CULL, 1, 0}, {RO_R_WINDING, 1, 0}, {RO_R_FILL, 1, 0}, {RO_R_BIAS, 3, 0}, {RO_R_CLIP, 1, 0},
        {RO_R_DBND, 2, 0}, {RO_R_SREF, 2, 0}, {RO_R_BLEND, 4, 0}, {RO_R_VIS, 2, 0}, {RO_R_AMP, 3, 0}, {RO_R_CMAP, 1, 0},
        {RO_R_DRAW, 3, 0}, {RO_R_DRAW_INST, 5, 0}, {RO_R_DRAW_IND, 2, 2}, {RO_R_DRAW_IDX, 8, 8}, {RO_R_DRAW_IDX_IND, 5, 4 | 16}, {RO_R_MESH, 3, 0}, {RO_R_MESH_IND, 3, 1}, {RO_R_EXEC_ICB, 2, 2},
        {RO_R_STORE_C, 2, 0}, {RO_R_STORE_D, 1, 0}, {RO_R_STORE_S, 1, 0}, {RO_T_ADDR, 3, 3}, {RO_T_TEX, 3, 3}, {RO_T_SAMP, 3, 3}};
    for (size_t i = 0; i < sizeof na / sizeof *na; i++) { g_pr_nargs[na[i].op] = na[i].n; g_pr_skip[na[i].op] = na[i].skip; }
    if (g_pr) MLOG("DM_NVN_PASS_REPEAT=1: render passes recorded byte for byte as one of the previous frame are counted, and as the same structure (L1) and bindings (L2) at new addresses (the [pass repeat] line every 300 frames)");
}
static int pr_cmp(const void *a, const void *b) { uint64_t x = *(const uint64_t *)a, y = *(const uint64_t *)b; return x < y ? -1 : x > y; }
static int pr_seen(int k, uint64_t h) {   // in the previous frame's (sorted) set: 0 raw, 1 L1, 2 L2
    const uint64_t *s = g_pr_prev[k]; int lo = 0, hi = g_pr_nprev - 1;
    while (lo <= hi) { int m = (lo + hi) / 2; if (s[m] == h) return 1; if (s[m] < h) lo = m + 1; else hi = m - 1; }
    return 0;
}
static void pr_frame(uint64_t f) {   // a new frame's first pass: this frame's sets become the previous ones; the line every 300 frames
    for (int k = 0; k < 3; k++) { memcpy(g_pr_prev[k], g_pr_this[k], (size_t)g_pr_nthis * sizeof **g_pr_this); qsort(g_pr_prev[k], (size_t)g_pr_nthis, sizeof **g_pr_prev, pr_cmp); }
    g_pr_nprev = g_pr_nthis; g_pr_nthis = 0;
    g_pr_frame = f;
    if (++g_pr_frames < 300) return;
    double nf = g_pr_frames, np = g_pr_passes ? 100.0 / g_pr_passes : 0.0, nd = g_pr_draws_all ? 100.0 / g_pr_draws_all : 0.0;
    MLOG("[pass repeat] up to frame %llu, per frame: render passes %.1f, %.1f%% of them byte-identical to a pass of the previous frame; draws %.1f, %.1f%% in those passes; "
         "encode thread time in render passes %.3f ms, %.3f ms of it in the identical ones; normalized: L1 %.1f%% of passes / %.1f%% of draws, L2 %.1f%% / %.1f%%; "
         "replay thread time in render passes %.3f ms, %.3f ms in L1-identical, %.3f ms in L2-identical", (unsigned long long)f, g_pr_passes / nf, g_pr_rep * np,
         g_pr_draws_all / nf, g_pr_draws_rep * nd, mach_s(g_pr_ns) * 1e3 / nf, mach_s(g_pr_ns_rep) * 1e3 / nf,
         g_pr_rep1 * np, g_pr_draws_rep1 * nd, g_pr_rep2 * np, g_pr_draws_rep2 * nd, g_pr_rns / nf / 1e6, g_pr_rns1 / nf / 1e6, g_pr_rns2 / nf / 1e6);
    g_pr_frames = 0; g_pr_passes = g_pr_rep = g_pr_draws_all = g_pr_draws_rep = g_pr_ns = g_pr_ns_rep = 0;
    g_pr_rep1 = g_pr_rep2 = g_pr_draws_rep1 = g_pr_draws_rep2 = g_pr_rns = g_pr_rns1 = g_pr_rns2 = 0;
}
static inline uint64_t pr_fold(uint64_t h, uint64_t x) { h = (h ^ x) * 0xff51afd7ed558ccdull; return h ^ (h >> 29); }
static inline uint64_t pr_mix(uint64_t x) { x ^= x >> 31; x *= 0x7fb5d329728ea185ull; return x ^ (x >> 27); }
static uint64_t pr_tab_l2(const pr_tab *p) {   // what a table holds, by identity (RO_R_TABLE's L2 part)
    uint64_t h = 0x7ab1e;
    for (uint32_t m = p->mb; m; m &= m - 1) { int i = __builtin_ctz(m); h = pr_fold(h, p->b[i] + (uint64_t)i); }
    for (uint32_t m = p->mx; m; m &= m - 1) { int i = __builtin_ctz(m); h = pr_fold(h, p->x[i] + ((uint64_t)i << 8)); }
    for (uint32_t m = p->ms; m; m &= m - 1) { int i = __builtin_ctz(m); h = pr_fold(h, p->s[i] + ((uint64_t)i << 16)); }
    return h;
}
static void pr_note(const rec_t *r) {
    uint32_t op = r->op;
    if (op == RO_T_ADDR_BATCH) {
        pr_tab *p = pr_tab_of(r->a[0]); uint64_t hdr = r->a[1]; unsigned cnt = (unsigned)(hdr & 0xf);
        for (unsigned k = 0; k < cnt; k++) { uint64_t idx = (hdr >> (4 + 5 * k)) & 0x1f; if (idx < PR_TSLOTS) { p->b[idx] = 0; p->mb |= 1u << idx; } }
    } else if (op == RO_T_TEX_BATCH || op == RO_T_SAMP_BATCH) {
        pr_tab *p = pr_tab_of(r->a[0]); uint64_t hdr = r->a[1]; unsigned cnt = (unsigned)(hdr & 0xf);
        for (unsigned k = 0; k < cnt; k++) { uint64_t idx = (hdr >> (4 + 7 * k)) & 0x7f; if (idx < PR_TSLOTS) {
            if (op == RO_T_TEX_BATCH) { p->x[idx] = r->a[2 + k]; p->mx |= 1u << idx; } else { p->s[idx] = r->a[2 + k]; p->ms |= 1u << idx; } } }
    } else if (op == RO_T_ADDR || op == RO_T_TEX || op == RO_T_SAMP) {   // a table's slot, by identity: kept whether a pass is open or not (the tables persist across encoders)
        uint64_t i = r->a[2];
        if (i < PR_TSLOTS) { pr_tab *p = pr_tab_of(r->a[0]); uint32_t bit = 1u << i;
            if (op == RO_T_ADDR) { p->b[i] = r->a[3]; p->mb |= bit; } else if (op == RO_T_TEX) { p->x[i] = r->a[1]; p->mx |= bit; } else { p->s[i] = r->a[1]; p->ms |= bit; } }
    }
    if (op == RO_RE_BEGIN) {
        uint64_t f = atomic_load_explicit(&g_cur_frame, memory_order_relaxed);
        if (f != g_pr_frame) pr_frame(f);
        g_pr_open = 1; g_pr_h = g_pr_h1 = g_pr_h2 = 0xcbf29ce484222325ull; g_pr_draws = 0; g_pr_npend = 0; g_pr_t0 = mach_absolute_time();
        return;
    }
    if (!g_pr_open) return;
    if (op == RO_END) {
        uint64_t dt = mach_absolute_time() - g_pr_t0, rns = r->a[1] == PR_RP_MAGIC ? r->a[0] : 0; int rep = pr_seen(0, g_pr_h), rep1 = pr_seen(1, g_pr_h1), rep2 = pr_seen(2, g_pr_h2);
        if (g_pr_nthis < PR_MAX) { g_pr_this[0][g_pr_nthis] = g_pr_h; g_pr_this[1][g_pr_nthis] = g_pr_h1; g_pr_this[2][g_pr_nthis] = g_pr_h2; g_pr_nthis++; }
        g_pr_passes++; g_pr_draws_all += (uint64_t)g_pr_draws; g_pr_ns += dt; g_pr_rns += rns;
        if (rep) { g_pr_rep++; g_pr_draws_rep += (uint64_t)g_pr_draws; g_pr_ns_rep += dt; }
        if (rep1) { g_pr_rep1++; g_pr_draws_rep1 += (uint64_t)g_pr_draws; g_pr_rns1 += rns; }
        if (rep2) { g_pr_rep2++; g_pr_draws_rep2 += (uint64_t)g_pr_draws; g_pr_rns2 += rns; }
        g_pr_open = 0;
        return;
    }
    if (op > RO_FLUSH) return;
    uint64_t x = op; int n = g_pr_nargs[op];   // the record's words folded with a rotation each (no carried chain), then one multiply into the pass's hash
    for (int i = 0; i < n; i++) x += __builtin_rotateleft64(r->a[i], 9 * i + 1) ^ (0x9e3779b97f4a7c15ull * (uint64_t)(i + 1));
    uint64_t h = (g_pr_h ^ x) * 0xff51afd7ed558ccdull; g_pr_h = h ^ (h >> 29);
    // L1: the same words without the addresses and tables; L2: L1 and the identities of what they bind
    uint64_t x1 = x, x2; unsigned skip = g_pr_skip[op];
    if (skip) { x1 = op; for (int i = 0; i < n; i++) x1 += __builtin_rotateleft64(skip >> i & 1 ? 0 : r->a[i], 9 * i + 1) ^ (0x9e3779b97f4a7c15ull * (uint64_t)(i + 1)); }
    switch (op) {
    case RO_R_TABLE: {   // what the table holds is folded at the next draw: slots written between the bind and the draw count as written
        int k = 0; while (k < g_pr_npend && g_pr_pend[k].s != r->a[1]) k++;
        if (k < 4) { g_pr_pend[k].t = r->a[0]; g_pr_pend[k].s = r->a[1]; if (k == g_pr_npend) g_pr_npend++; }
        x2 = x1; break; }
    case RO_T_ADDR: x2 = x1 + pr_mix(r->a[3]); break;
    case RO_T_TEX: case RO_T_SAMP: x2 = x1 + pr_mix(r->a[1]); break;
    case RO_R_DRAW_IND: case RO_R_DRAW_IDX: case RO_R_MESH_IND: case RO_R_EXEC_ICB: x2 = x1 + pr_mix(r->a[13]); break;
    case RO_R_DRAW_IDX_IND: x2 = x1 + pr_mix(r->a[13]) + pr_mix(r->a[14] ^ 1); break;
    default: x2 = x1;
    }
    if (g_pr_npend && op >= RO_R_DRAW && op <= RO_R_EXEC_ICB) {   // the tables bound since the last draw: which slots they hold (L1), and what (L2)
        for (int k = 0; k < g_pr_npend; k++) { const pr_tab *p = pr_tab_of(g_pr_pend[k].t); uint64_t m = pr_mix(p->mb | (uint64_t)p->mx << 32) ^ pr_mix(p->ms + g_pr_pend[k].s); x1 += m; x2 += m + pr_tab_l2(p); }
        g_pr_npend = 0;
    }
    g_pr_h1 = pr_fold(g_pr_h1, x1); g_pr_h2 = pr_fold(g_pr_h2, x2);
    if (op >= RO_R_DRAW && op <= RO_R_EXEC_ICB) g_pr_draws++;
}
// Cached IMP dispatch tables for dm-encode hot paths (render encoder + compute/copy encoder + argument table): eliminates objc_msgSend on E/P-cores.
// Guarded by e != nil, encoder-kind flags, and object_getClass(e) == cls so nil-encoder unit tests (t_rec_align.m) and mock encoders fall back safely.
static struct {
    Class cls; int ok;
    SEL s_end, s_barQ, s_barA, s_barE, s_tbl, s_pso, s_dss, s_vp, s_sc, s_cull, s_wind, s_fill, s_bias, s_clip, s_dbnd, s_sref, s_blend, s_vis, s_amp, s_cmap;
    SEL s_draw, s_drawI, s_drawInd, s_drawIdx, s_drawIdxInd, s_mesh, s_meshInd, s_storeC, s_storeD, s_storeS;
    void (*end)(id, SEL);
    void (*barQ)(id, SEL, MTLStages, MTLStages, MTL4VisibilityOptions);
    void (*barA)(id, SEL, MTLStages, MTLStages, MTL4VisibilityOptions);
    void (*barE)(id, SEL, MTLStages, MTLStages, MTL4VisibilityOptions);
    void (*tbl)(id, SEL, id, MTLRenderStages);
    void (*pso)(id, SEL, id);
    void (*dss)(id, SEL, id);
    void (*vp)(id, SEL, MTLViewport);
    void (*sc)(id, SEL, MTLScissorRect);
    void (*cull)(id, SEL, MTLCullMode);
    void (*wind)(id, SEL, MTLWinding);
    void (*fill)(id, SEL, MTLTriangleFillMode);
    void (*bias)(id, SEL, float, float, float);
    void (*clip)(id, SEL, MTLDepthClipMode);
    void (*dbnd)(id, SEL, float, float);
    void (*sref)(id, SEL, uint32_t, uint32_t);
    void (*blend)(id, SEL, float, float, float, float);
    void (*vis)(id, SEL, MTLVisibilityResultMode, NSUInteger);
    void (*amp)(id, SEL, NSUInteger, const MTLVertexAmplificationViewMapping *);
    void (*cmap)(id, SEL, MTLLogicalToPhysicalColorAttachmentMap *);
    void (*draw)(id, SEL, MTLPrimitiveType, NSUInteger, NSUInteger);
    void (*drawI)(id, SEL, MTLPrimitiveType, NSUInteger, NSUInteger, NSUInteger, NSUInteger);
    void (*drawInd)(id, SEL, MTLPrimitiveType, uint64_t);
    void (*drawIdx)(id, SEL, MTLPrimitiveType, NSUInteger, MTLIndexType, uint64_t, NSUInteger, NSUInteger, NSInteger, NSUInteger);
    void (*drawIdxInd)(id, SEL, MTLPrimitiveType, MTLIndexType, uint64_t, NSUInteger, uint64_t);
    void (*mesh)(id, SEL, MTLSize, MTLSize, MTLSize);
    void (*meshInd)(id, SEL, MTLGPUAddress, MTLSize, MTLSize);
    void (*storeC)(id, SEL, MTLStoreAction, NSUInteger);
    void (*storeD)(id, SEL, MTLStoreAction);
    void (*storeS)(id, SEL, MTLStoreAction);
} g_rx_re_imp;
DM_LINE(_Atomic int, g_rx_re_imp_ready, 0);
#define g_rx_re_imp_ready (g_rx_re_imp_ready_line_.g_rx_re_imp_ready)
static inline void rx_re_imp_ensure(id e) {
    if (!e) return;
    Class c = object_getClass(e);
    if (__builtin_expect(c == g_rx_re_imp.cls, 1)) return;
    g_rx_re_imp.cls = c;
    g_rx_re_imp.s_end = @selector(endEncoding);
    g_rx_re_imp.s_barQ = @selector(barrierAfterQueueStages:beforeStages:visibilityOptions:);
    g_rx_re_imp.s_barA = @selector(barrierAfterStages:beforeQueueStages:visibilityOptions:);
    g_rx_re_imp.s_barE = @selector(barrierAfterEncoderStages:beforeEncoderStages:visibilityOptions:);
    g_rx_re_imp.s_tbl = @selector(setArgumentTable:atStages:);
    g_rx_re_imp.s_pso = @selector(setRenderPipelineState:);
    g_rx_re_imp.s_dss = @selector(setDepthStencilState:);
    g_rx_re_imp.s_vp = @selector(setViewport:);
    g_rx_re_imp.s_sc = @selector(setScissorRect:);
    g_rx_re_imp.s_cull = @selector(setCullMode:);
    g_rx_re_imp.s_wind = @selector(setFrontFacingWinding:);
    g_rx_re_imp.s_fill = @selector(setTriangleFillMode:);
    g_rx_re_imp.s_bias = @selector(setDepthBias:slopeScale:clamp:);
    g_rx_re_imp.s_clip = @selector(setDepthClipMode:);
    g_rx_re_imp.s_dbnd = @selector(setDepthTestMinBound:maxBound:);
    g_rx_re_imp.s_sref = @selector(setStencilFrontReferenceValue:backReferenceValue:);
    g_rx_re_imp.s_blend = @selector(setBlendColorRed:green:blue:alpha:);
    g_rx_re_imp.s_vis = @selector(setVisibilityResultMode:offset:);
    g_rx_re_imp.s_amp = @selector(setVertexAmplificationCount:viewMappings:);
    g_rx_re_imp.s_cmap = @selector(setColorAttachmentMap:);
    g_rx_re_imp.s_draw = @selector(drawPrimitives:vertexStart:vertexCount:);
    g_rx_re_imp.s_drawI = @selector(drawPrimitives:vertexStart:vertexCount:instanceCount:baseInstance:);
    g_rx_re_imp.s_drawInd = @selector(drawPrimitives:indirectBuffer:);
    g_rx_re_imp.s_drawIdx = @selector(drawIndexedPrimitives:indexCount:indexType:indexBuffer:indexBufferLength:instanceCount:baseVertex:baseInstance:);
    g_rx_re_imp.s_drawIdxInd = @selector(drawIndexedPrimitives:indexType:indexBuffer:indexBufferLength:indirectBuffer:);
    g_rx_re_imp.s_mesh = @selector(drawMeshThreadgroups:threadsPerObjectThreadgroup:threadsPerMeshThreadgroup:);
    g_rx_re_imp.s_meshInd = @selector(drawMeshThreadgroupsWithIndirectBuffer:threadsPerObjectThreadgroup:threadsPerMeshThreadgroup:);
    g_rx_re_imp.s_storeC = @selector(setColorStoreAction:atIndex:);
    g_rx_re_imp.s_storeD = @selector(setDepthStoreAction:);
    g_rx_re_imp.s_storeS = @selector(setStencilStoreAction:);
    #define RX_IMP(f, sel) (g_rx_re_imp.f = [c instancesRespondToSelector:g_rx_re_imp.sel] ? (__typeof__(g_rx_re_imp.f))class_getMethodImplementation(c, g_rx_re_imp.sel) : NULL)
    int ok = RX_IMP(end, s_end) && RX_IMP(barQ, s_barQ) && RX_IMP(barA, s_barA) && RX_IMP(tbl, s_tbl)
        && RX_IMP(pso, s_pso) && RX_IMP(dss, s_dss) && RX_IMP(vp, s_vp) && RX_IMP(sc, s_sc)
        && RX_IMP(cull, s_cull) && RX_IMP(wind, s_wind) && RX_IMP(fill, s_fill) && RX_IMP(bias, s_bias)
        && RX_IMP(clip, s_clip) && RX_IMP(sref, s_sref) && RX_IMP(blend, s_blend) && RX_IMP(vis, s_vis)
        && RX_IMP(draw, s_draw) && RX_IMP(drawI, s_drawI) && RX_IMP(drawInd, s_drawInd)
        && RX_IMP(drawIdx, s_drawIdx) && RX_IMP(drawIdxInd, s_drawIdxInd);
    RX_IMP(barE, s_barE);
    RX_IMP(dbnd, s_dbnd);
    RX_IMP(amp, s_amp);
    RX_IMP(cmap, s_cmap);
    RX_IMP(mesh, s_mesh);
    RX_IMP(meshInd, s_meshInd);
    RX_IMP(storeC, s_storeC);
    RX_IMP(storeD, s_storeD);
    RX_IMP(storeS, s_storeS);
    #undef RX_IMP
    g_rx_re_imp.ok = ok;
    atomic_store_explicit(&g_rx_re_imp_ready, ok, memory_order_release);
}
static struct {
    Class cls; int ok;
    SEL s_end, s_barQ, s_barA, s_barE, s_tbl, s_pso, s_disp, s_dispInd;
    SEL s_copyBB, s_copyBT, s_copyBTOpt, s_copyTB, s_copyTBOpt, s_copyTT, s_fill;
    void (*end)(id, SEL);
    void (*barQ)(id, SEL, MTLStages, MTLStages, MTL4VisibilityOptions);
    void (*barA)(id, SEL, MTLStages, MTLStages, MTL4VisibilityOptions);
    void (*barE)(id, SEL, MTLStages, MTLStages, MTL4VisibilityOptions);
    void (*tbl)(id, SEL, id);
    void (*pso)(id, SEL, id);
    void (*disp)(id, SEL, MTLSize, MTLSize);
    void (*dispInd)(id, SEL, MTLGPUAddress, MTLSize);
    void (*copyBB)(id, SEL, id, NSUInteger, id, NSUInteger, NSUInteger);
    void (*copyBT)(id, SEL, id, NSUInteger, NSUInteger, NSUInteger, MTLSize, id, NSUInteger, NSUInteger, MTLOrigin);
    void (*copyBTOpt)(id, SEL, id, NSUInteger, NSUInteger, NSUInteger, MTLSize, id, NSUInteger, NSUInteger, MTLOrigin, MTLBlitOption);
    void (*copyTB)(id, SEL, id, NSUInteger, NSUInteger, MTLOrigin, MTLSize, id, NSUInteger, NSUInteger, NSUInteger);
    void (*copyTBOpt)(id, SEL, id, NSUInteger, NSUInteger, MTLOrigin, MTLSize, id, NSUInteger, NSUInteger, NSUInteger, MTLBlitOption);
    void (*copyTT)(id, SEL, id, NSUInteger, NSUInteger, MTLOrigin, MTLSize, id, NSUInteger, NSUInteger, MTLOrigin);
    void (*fill)(id, SEL, id, NSRange, uint8_t);
} g_rx_ce_imp;
static inline void rx_ce_imp_ensure(id e) {
    if (!e) return;
    Class c = object_getClass(e);
    if (__builtin_expect(c == g_rx_ce_imp.cls, 1)) return;
    g_rx_ce_imp.cls = c;
    g_rx_ce_imp.s_end = @selector(endEncoding);
    g_rx_ce_imp.s_barQ = @selector(barrierAfterQueueStages:beforeStages:visibilityOptions:);
    g_rx_ce_imp.s_barA = @selector(barrierAfterStages:beforeQueueStages:visibilityOptions:);
    g_rx_ce_imp.s_barE = @selector(barrierAfterEncoderStages:beforeEncoderStages:visibilityOptions:);
    g_rx_ce_imp.s_tbl = @selector(setArgumentTable:);
    g_rx_ce_imp.s_pso = @selector(setComputePipelineState:);
    g_rx_ce_imp.s_disp = @selector(dispatchThreadgroups:threadsPerThreadgroup:);
    g_rx_ce_imp.s_dispInd = @selector(dispatchThreadgroupsWithIndirectBuffer:threadsPerThreadgroup:);
    g_rx_ce_imp.s_copyBB = @selector(copyFromBuffer:sourceOffset:toBuffer:destinationOffset:size:);
    g_rx_ce_imp.s_copyBT = @selector(copyFromBuffer:sourceOffset:sourceBytesPerRow:sourceBytesPerImage:sourceSize:toTexture:destinationSlice:destinationLevel:destinationOrigin:);
    g_rx_ce_imp.s_copyBTOpt = @selector(copyFromBuffer:sourceOffset:sourceBytesPerRow:sourceBytesPerImage:sourceSize:toTexture:destinationSlice:destinationLevel:destinationOrigin:options:);
    g_rx_ce_imp.s_copyTB = @selector(copyFromTexture:sourceSlice:sourceLevel:sourceOrigin:sourceSize:toBuffer:destinationOffset:destinationBytesPerRow:destinationBytesPerImage:);
    g_rx_ce_imp.s_copyTBOpt = @selector(copyFromTexture:sourceSlice:sourceLevel:sourceOrigin:sourceSize:toBuffer:destinationOffset:destinationBytesPerRow:destinationBytesPerImage:options:);
    g_rx_ce_imp.s_copyTT = @selector(copyFromTexture:sourceSlice:sourceLevel:sourceOrigin:sourceSize:toTexture:destinationSlice:destinationLevel:destinationOrigin:);
    g_rx_ce_imp.s_fill = @selector(fillBuffer:range:value:);
    #define RX_CIMP(f, sel) (g_rx_ce_imp.f = [c instancesRespondToSelector:g_rx_ce_imp.sel] ? (__typeof__(g_rx_ce_imp.f))class_getMethodImplementation(c, g_rx_ce_imp.sel) : NULL)
    int ok = RX_CIMP(end, s_end) && RX_CIMP(barQ, s_barQ) && RX_CIMP(barA, s_barA) && RX_CIMP(barE, s_barE)
        && RX_CIMP(tbl, s_tbl) && RX_CIMP(pso, s_pso) && RX_CIMP(disp, s_disp) && RX_CIMP(dispInd, s_dispInd)
        && RX_CIMP(copyBB, s_copyBB) && RX_CIMP(copyBT, s_copyBT) && RX_CIMP(copyBTOpt, s_copyBTOpt)
        && RX_CIMP(copyTB, s_copyTB) && RX_CIMP(copyTBOpt, s_copyTBOpt) && RX_CIMP(copyTT, s_copyTT)
        && RX_CIMP(fill, s_fill);
    #undef RX_CIMP
    g_rx_ce_imp.ok = ok;
}
#define RX_RE_OK(e) (__builtin_expect((e) != nil && g_rx_re_imp.ok && g_rx_is_render && object_getClass(e) == g_rx_re_imp.cls, 1))
#define RX_CE_OK(e) (__builtin_expect((e) != nil && g_rx_ce_imp.ok && g_rx_is_compute && object_getClass(e) == g_rx_ce_imp.cls, 1))
#define RX_CTX_CE_OK(ctx, e) (__builtin_expect((e) != nil && g_rx_ce_imp.ok && *(ctx)->is_compute_p && object_getClass(e) == g_rx_ce_imp.cls, 1))
static struct {
    Class cls; int ok;
    SEL s_addr, s_tex, s_samp;
    void (*addr)(id, SEL, uint64_t, NSUInteger);
    void (*tex)(id, SEL, MTLResourceID, NSUInteger);
    void (*samp)(id, SEL, MTLResourceID, NSUInteger);
} g_rx_at_imp;
DM_LINE(_Atomic int, g_rx_at_imp_ready, 0);
#define g_rx_at_imp_ready (g_rx_at_imp_ready_line_.g_rx_at_imp_ready)
static inline void rx_at_imp_ensure(id t) {
    if (!t) return;
    Class c = object_getClass(t);
    if (__builtin_expect(c == g_rx_at_imp.cls, 1)) return;
    g_rx_at_imp.cls = c;
    g_rx_at_imp.s_addr = @selector(setAddress:atIndex:);
    g_rx_at_imp.s_tex = @selector(setTexture:atIndex:);
    g_rx_at_imp.s_samp = @selector(setSamplerState:atIndex:);
    g_rx_at_imp.addr = (__typeof__(g_rx_at_imp.addr))class_getMethodImplementation(c, g_rx_at_imp.s_addr);
    g_rx_at_imp.tex = (__typeof__(g_rx_at_imp.tex))class_getMethodImplementation(c, g_rx_at_imp.s_tex);
    g_rx_at_imp.samp = (__typeof__(g_rx_at_imp.samp))class_getMethodImplementation(c, g_rx_at_imp.s_samp);
    g_rx_at_imp.ok = g_rx_at_imp.addr && g_rx_at_imp.tex && g_rx_at_imp.samp;
    atomic_store_explicit(&g_rx_at_imp_ready, g_rx_at_imp.ok, memory_order_release);
}
static inline id rx_ctx_tab(const rx_ctx_t *ctx, uint64_t raw_ptr, int *out_ti) {
    int ti = rx_tab_find(raw_ptr);
    if (out_ti) *out_ti = ti;
    if (ti >= 0 && ctx->tabs) return ctx->tabs[ti];
    return rec_id(raw_ptr);
}
static inline void rx_seed_tabs_from_snap(__strong id *dst_tabs, const rx_tab_snap_t *snap, const rx_tab_dirty_t *only_dirty) {
    if (!dst_tabs || !snap) return;
    int at_ok = atomic_load_explicit(&g_rx_at_imp_ready, memory_order_acquire) && g_rx_at_imp.ok;
    for (int ti = 0; ti < snap->ntabs && ti < RX_TAB_MAX; ti++) {
        id t = dst_tabs[ti];
        if (!t) continue;
        uint32_t bm = only_dirty ? only_dirty->bmask[ti] : snap->t[ti].bmask;
        uint32_t tm = only_dirty ? only_dirty->tmask[ti] : snap->t[ti].tmask;
        uint16_t sm = only_dirty ? only_dirty->smask[ti] : snap->t[ti].smask;
        if (!bm && !tm && !sm) continue;
        int fast = at_ok && object_getClass(t) == g_rx_at_imp.cls;
        while (bm) {
            unsigned idx = (unsigned)__builtin_ctz(bm);
            bm &= bm - 1u;
            uint64_t v = snap->t[ti].buf[idx];
            if (fast) g_rx_at_imp.addr(t, g_rx_at_imp.s_addr, v, idx);
            else [(id<MTL4ArgumentTable>)t setAddress:v atIndex:idx];
        }
        while (tm) {
            unsigned idx = (unsigned)__builtin_ctz(tm);
            tm &= tm - 1u;
            uint64_t v = snap->t[ti].tex[idx];
            if (fast) g_rx_at_imp.tex(t, g_rx_at_imp.s_tex, (MTLResourceID){v}, idx);
            else [(id<MTL4ArgumentTable>)t setTexture:(MTLResourceID){v} atIndex:idx];
        }
        while (sm) {
            unsigned idx = (unsigned)__builtin_ctz((unsigned)sm);
            sm &= (uint16_t)(sm - 1u);
            uint64_t v = snap->t[ti].samp[idx];
            if (fast) g_rx_at_imp.samp(t, g_rx_at_imp.s_samp, (MTLResourceID){v}, idx);
            else [(id<MTL4ArgumentTable>)t setSamplerState:(MTLResourceID){v} atIndex:idx];
        }
    }
}
static inline void rx_merge_dirty_snap(rx_tab_snap_t *dst, const rx_tab_snap_t *src, const rx_tab_dirty_t *dirty) {
    if (!dst || !src || !dirty) return;
    if (src->ntabs > dst->ntabs) dst->ntabs = src->ntabs;
    for (int ti = 0; ti < src->ntabs && ti < RX_TAB_MAX; ti++) {
        uint32_t bm = dirty->bmask[ti], tm = dirty->tmask[ti];
        uint16_t sm = dirty->smask[ti];
        if (src->t[ti].overflow) dst->t[ti].overflow = 1;
        while (bm) {
            unsigned idx = (unsigned)__builtin_ctz(bm);
            bm &= bm - 1u;
            dst->t[ti].buf[idx] = src->t[ti].buf[idx];
            dst->t[ti].bmask |= (1u << idx);
        }
        while (tm) {
            unsigned idx = (unsigned)__builtin_ctz(tm);
            tm &= tm - 1u;
            dst->t[ti].tex[idx] = src->t[ti].tex[idx];
            dst->t[ti].tmask |= (1u << idx);
        }
        while (sm) {
            unsigned idx = (unsigned)__builtin_ctz((unsigned)sm);
            sm &= (uint16_t)(sm - 1u);
            dst->t[ti].samp[idx] = src->t[ti].samp[idx];
            dst->t[ti].smask |= (uint16_t)(1u << idx);
        }
    }
}
static void rec_run_one(rx_ctx_t *ctx, const rec_t *r) {
    const int is_aux = ctx->is_aux;
    if (!is_aux && __builtin_expect(g_pr != 0, 0)) { if (g_pr < 0) pr_init(); if (g_pr) pr_note(r); }
    const uint64_t *a = r->a; id e = *ctx->enc_slot;
    const int is_r = *ctx->is_render_p, is_c = *ctx->is_compute_p;
    const int re_imp_ok = is_aux ? (atomic_load_explicit(&g_rx_re_imp_ready, memory_order_acquire) && g_rx_re_imp.ok) : g_rx_re_imp.ok;
    const int at_imp_ok = is_aux ? (atomic_load_explicit(&g_rx_at_imp_ready, memory_order_acquire) && g_rx_at_imp.ok) : g_rx_at_imp.ok;
    int after = 0;
    if (!is_aux) {
        after = g_rx_after;
        if (r->op != RO_SIGNAL && r->op != RO_NOTE) g_rx_after = 0;
    }
    switch (r->op) {
    case RO_CB_NEW: *ctx->cb_slot = [g_dev newCommandBuffer]; *ctx->is_render_p = 0; *ctx->is_compute_p = 0; *ctx->ce_slot = nil; if (!is_aux) { g_rx_cb_begun = 0; g_rx_alloc = nil; } break;
    case RO_CB_BEGIN: { id<MTL4CommandAllocator> al_ = rec_id(a[0]); [(id<MTL4CommandBuffer>)*ctx->cb_slot beginCommandBufferWithAllocator:al_]; if (!is_aux) { g_rx_cb_begun = 1; g_rx_alloc = al_; } break; }
    case RO_CB_END: [(id<MTL4CommandBuffer>)*ctx->cb_slot endCommandBuffer]; if (!is_aux) { g_rx_cb_begun = 0; g_rx_alloc = nil; } break;
    case RO_CB_BLOCK: rx_set(RX_CB_BLOCK); ((void (^)(id<MTL4CommandBuffer>))rec_id(a[0]))(*ctx->cb_slot); rx_set(RX_BLOCK); break;
    case RO_COMMIT: {   // a main command buffer (ended): a[0] its feedback, a[2] its uniform shadows, a[5] the submission ends with it, a[6] res_seq_now as it was put
        if (!is_aux) { g_rx_cb_begun = 0; g_rx_alloc = nil; }
        DmCommitFB *fb = rec_id(a[0]);
        if (a[6] > g_rx_res_seq) g_rx_res_seq = a[6];
        if (a[5] && fb && g_rx_npend < RX_PEND_MAX && rx_busy() && !atomic_load(&g_rx_drain) && rx_merge_on()) {   // held: the GPU has work (a[5] 1 a submission's end, 2 a segment cut, DM_NVN_CUT_HOLD)
            g_rx_held_cb[g_rx_npend] = *ctx->cb_slot; g_rx_fb[g_rx_npend] = fb; g_rx_stamp[g_rx_npend] = -1; g_rx_stamp_heap[g_rx_npend] = nil; g_rx_npend++; if (a[2] > g_rx_ubc) g_rx_ubc = a[2];
            *ctx->cb_slot = nil; g_rx_after = 1; g_rx_want_stamp = 1; atomic_store(&g_rx_held, 1);
            break; }
        rx_commit(1, fb, a[2]);
        break; }
    case RO_COMMIT_UPLOAD_FB: {   // an upload batch carrying DmCommitFB* in a[0] (distinct opcode from RO_COMMIT_REAL: recycled rec_blk slots retain stale a[] words, so a[0]'s type must never depend on a flag word); a[1] CB, a[2] res_seq_now as it was put
        DmCommitFB *fb = rec_id(a[0]); id<MTL4CommandBuffer> ucb = rec_id(a[1]);
        if (a[2] > g_rx_res_seq) g_rx_res_seq = a[2];
        if (fb && g_rx_npend > 0 && g_rx_npend < RX_PEND_MAX - 1 && rx_busy() && !atomic_load(&g_rx_drain) && rx_merge_on() && atomic_load(&g_up_pending) < (int)g_up_nslots - 1) {
            // Hold the upload batch in queue order behind pending CBs instead of shattering DM_NVN_SUB_MERGE with a busy-GPU double commit
            g_rx_held_cb[g_rx_npend] = ucb; g_rx_fb[g_rx_npend] = fb; g_rx_stamp[g_rx_npend] = -1; g_rx_stamp_heap[g_rx_npend] = nil; g_rx_npend++;
            g_rx_want_stamp = 0; atomic_store(&g_rx_held, 1);
            break;
        }
        if (fb && g_rx_npend > 0 && g_rx_npend < RX_PEND_MAX) {
            // Coalesce pending CBs + this upload batch into ONE single [g_q4 commit:] call
            g_rx_held_cb[g_rx_npend] = ucb; g_rx_fb[g_rx_npend] = fb; g_rx_stamp[g_rx_npend] = -1; g_rx_stamp_heap[g_rx_npend] = nil; g_rx_npend++;
            rx_flush();
            break;
        }
        rx_flush();
        id<MTL4CommandBuffer> buffers[] = {ucb}; MTL4CommitOptions *o = commit_opts(fb);
        rx_set(RX_RESLOCK); rca_queue_guard(g_rx_res_seq); g_rx_res_seq = 0; res_commit_lock(); rx_set(RX_COMMIT);
        Q4_COMMIT_TIMED("the encode thread (RO_COMMIT_UPLOAD_FB)", if (o) [g_q4 commit:buffers count:1 options:o]; else [g_q4 commit:buffers count:1]);
        rx_mark(); res_commit_unlock(); rx_set(RX_BLOCK);
        break; }
    case RO_COMMIT_REAL: {   // a snapshot copy, a one-off command buffer in order, or an upload batch with MTL4CommitOptions*: a whole command buffer after everything recorded before it; a[0] MTL4CommitOptions* (or 0), a[1] CB, a[2] res_seq_now as it was put
        rx_flush();
        id<MTL4CommandBuffer> buffers[] = {rec_id(a[1])}; MTL4CommitOptions *o = rec_id(a[0]);
        rx_set(RX_RESLOCK);
        rca_queue_guard(a[2]);   // as rx_commit's
        res_commit_lock();   // apart from the residency set's commit, as the present snapshot's queue commit (nvn_mtl.m res_commit)
        rx_set(RX_COMMIT);
        Q4_COMMIT_TIMED("the encode thread (RO_COMMIT_REAL)", if (o) [g_q4 commit:buffers count:1 options:o]; else [g_q4 commit:buffers count:1]);   // a commit of 100 ms or more says so (nvn_mtl.m q4_commit_slow)
        rx_mark(); res_commit_unlock();
        rx_set(RX_BLOCK);
        break; }
    case RO_SIGNAL:
        if (after && g_rx_npend && g_rx_npost < (int)(sizeof g_rx_post / sizeof *g_rx_post)) { g_rx_post_ev[g_rx_npost] = rec_id(a[0]); g_rx_post[g_rx_npost].v = a[1]; g_rx_post[g_rx_npost++].p = NULL; g_rx_after = 1; break; }   // its command buffer is not committed yet
        rx_flush(); rx_set(RX_SIGNAL); [g_q4 signalEvent:rec_id(a[0]) value:a[1]]; rx_set(RX_BLOCK); break;
    case RO_FLUSH: rx_flush(); break;
    case RO_Q_BLOCK: rx_flush(); rx_set(RX_RESLOCK); rca_queue_guard(a[1]); rx_set(RX_Q_BLOCK); ((void (^)(void))rec_id(a[0]))(); rx_set(RX_BLOCK); break;   // rca_queue_guard: a sparse mapping update's heap in the set first, as before a queue commit
    case RO_RE_BEGIN: {
        MTL4RenderPassDescriptor *pd = rec_id(a[0]);
        id re = [(id<MTL4CommandBuffer>)*ctx->cb_slot renderCommandEncoderWithDescriptor:pd];
        *ctx->enc_slot = re;
        *ctx->ce_slot = nil;
        *ctx->is_render_p = re != nil; *ctx->is_compute_p = 0;
        if (a[1]) rp_desc_put(pd);
        if (!is_aux && re) rx_re_imp_ensure(re);
        break;
    }
    case RO_CE_BEGIN: {
        id ce = [(id<MTL4CommandBuffer>)*ctx->cb_slot computeCommandEncoder];
        *ctx->enc_slot = ce; *ctx->ce_slot = ce; *ctx->is_render_p = 0; *ctx->is_compute_p = ce != nil;
        if (!is_aux && ce) rx_ce_imp_ensure(ce);
        break;
    }
    case RO_END:
        if (__builtin_expect(e != nil && re_imp_ok && is_r && object_getClass(e) == g_rx_re_imp.cls, 1)) g_rx_re_imp.end(e, g_rx_re_imp.s_end);
        else if (!is_aux && RX_CTX_CE_OK(ctx, e)) g_rx_ce_imp.end(e, g_rx_ce_imp.s_end);
        else [(id<MTL4CommandEncoder>)e endEncoding];
        *ctx->enc_slot = nil; *ctx->ce_slot = nil; *ctx->is_render_p = 0; *ctx->is_compute_p = 0;
        if (!is_aux) {
            g_rx_want_stamp = 0;
            if (g_rx_npend && (atomic_load(&g_rx_drain) || !rx_busy())) rx_flush();   // the GPU has run out of work (or the submit thread waits): the held ones go to it
        }
        break;
    case RO_BAR_QUEUE:
        if (__builtin_expect(e != nil && re_imp_ok && is_r && object_getClass(e) == g_rx_re_imp.cls, 1)) g_rx_re_imp.barQ(e, g_rx_re_imp.s_barQ, a[0], a[1], a[2]);
        else if (!is_aux && RX_CTX_CE_OK(ctx, e)) g_rx_ce_imp.barQ(e, g_rx_ce_imp.s_barQ, a[0], a[1], a[2]);
        else [(id<MTL4CommandEncoder>)e barrierAfterQueueStages:a[0] beforeStages:a[1] visibilityOptions:a[2]];
        break;
    case RO_BAR_AFTER_STAGES:
        if (__builtin_expect(e != nil && re_imp_ok && is_r && object_getClass(e) == g_rx_re_imp.cls, 1)) g_rx_re_imp.barA(e, g_rx_re_imp.s_barA, a[0], a[1], a[2]);
        else if (!is_aux && RX_CTX_CE_OK(ctx, e)) g_rx_ce_imp.barA(e, g_rx_ce_imp.s_barA, a[0], a[1], a[2]);
        else [(id<MTL4CommandEncoder>)e barrierAfterStages:a[0] beforeQueueStages:a[1] visibilityOptions:a[2]];
        break;
    case RO_BAR_ENCODER:
        if (__builtin_expect(e != nil && !is_c && re_imp_ok && g_rx_re_imp.barE && object_getClass(e) == g_rx_re_imp.cls, 1)) g_rx_re_imp.barE(e, g_rx_re_imp.s_barE, a[0], a[1], a[2]);
        else if (!is_aux && RX_CTX_CE_OK(ctx, e)) g_rx_ce_imp.barE(e, g_rx_ce_imp.s_barE, a[0], a[1], a[2]);
        else [(id<MTL4CommandEncoder>)e barrierAfterEncoderStages:a[0] beforeEncoderStages:a[1] visibilityOptions:a[2]];
        break;
    case RO_R_TABLE: { id tb = rx_ctx_tab(ctx, a[0], NULL);
        if (__builtin_expect(e != nil && re_imp_ok && is_r && object_getClass(e) == g_rx_re_imp.cls, 1)) g_rx_re_imp.tbl(e, g_rx_re_imp.s_tbl, tb, a[1]);
        else [(id<MTL4RenderCommandEncoder>)e setArgumentTable:tb atStages:a[1]]; break; }
    case RO_R_PSO: if (__builtin_expect(e != nil && re_imp_ok && is_r && object_getClass(e) == g_rx_re_imp.cls, 1)) g_rx_re_imp.pso(e, g_rx_re_imp.s_pso, rec_id(a[0])); else [(id<MTL4RenderCommandEncoder>)e setRenderPipelineState:rec_id(a[0])]; break;
    case RO_R_DSS: if (__builtin_expect(e != nil && re_imp_ok && is_r && object_getClass(e) == g_rx_re_imp.cls, 1)) g_rx_re_imp.dss(e, g_rx_re_imp.s_dss, rec_id(a[0])); else [(id<MTL4RenderCommandEncoder>)e setDepthStencilState:rec_id(a[0])]; break;
    case RO_R_VIEWPORT: { MTLViewport v; memcpy(&v, a, sizeof v); if (__builtin_expect(e != nil && re_imp_ok && is_r && object_getClass(e) == g_rx_re_imp.cls, 1)) g_rx_re_imp.vp(e, g_rx_re_imp.s_vp, v); else [(id<MTL4RenderCommandEncoder>)e setViewport:v]; break; }
    case RO_R_SCISSOR: { MTLScissorRect s; memcpy(&s, a, sizeof s); if (__builtin_expect(e != nil && re_imp_ok && is_r && object_getClass(e) == g_rx_re_imp.cls, 1)) g_rx_re_imp.sc(e, g_rx_re_imp.s_sc, s); else [(id<MTL4RenderCommandEncoder>)e setScissorRect:s]; break; }
    case RO_R_VP_SC: { MTLViewport v; MTLScissorRect s; memcpy(&v, a, sizeof v); memcpy(&s, a + 6, sizeof s);
        if (__builtin_expect(e != nil && re_imp_ok && is_r && object_getClass(e) == g_rx_re_imp.cls, 1)) { g_rx_re_imp.vp(e, g_rx_re_imp.s_vp, v); g_rx_re_imp.sc(e, g_rx_re_imp.s_sc, s); }
        else { [(id<MTL4RenderCommandEncoder>)e setViewport:v]; [(id<MTL4RenderCommandEncoder>)e setScissorRect:s]; }
        break; }
    case RO_R_CULL: if (__builtin_expect(e != nil && re_imp_ok && is_r && object_getClass(e) == g_rx_re_imp.cls, 1)) g_rx_re_imp.cull(e, g_rx_re_imp.s_cull, a[0]); else [(id<MTL4RenderCommandEncoder>)e setCullMode:a[0]]; break;
    case RO_R_WINDING: if (__builtin_expect(e != nil && re_imp_ok && is_r && object_getClass(e) == g_rx_re_imp.cls, 1)) g_rx_re_imp.wind(e, g_rx_re_imp.s_wind, a[0]); else [(id<MTL4RenderCommandEncoder>)e setFrontFacingWinding:a[0]]; break;
    case RO_R_FILL: if (__builtin_expect(e != nil && re_imp_ok && is_r && object_getClass(e) == g_rx_re_imp.cls, 1)) g_rx_re_imp.fill(e, g_rx_re_imp.s_fill, a[0]); else [(id<MTL4RenderCommandEncoder>)e setTriangleFillMode:a[0]]; break;
    case RO_R_BIAS: if (__builtin_expect(e != nil && re_imp_ok && is_r && object_getClass(e) == g_rx_re_imp.cls, 1)) g_rx_re_imp.bias(e, g_rx_re_imp.s_bias, rec_fv(a[0]), rec_fv(a[1]), rec_fv(a[2])); else [(id<MTL4RenderCommandEncoder>)e setDepthBias:rec_fv(a[0]) slopeScale:rec_fv(a[1]) clamp:rec_fv(a[2])]; break;
    case RO_R_CLIP: if (__builtin_expect(e != nil && re_imp_ok && is_r && object_getClass(e) == g_rx_re_imp.cls, 1)) g_rx_re_imp.clip(e, g_rx_re_imp.s_clip, a[0]); else [(id<MTL4RenderCommandEncoder>)e setDepthClipMode:a[0]]; break;
    case RO_R_DBND: if (__builtin_expect(e != nil && re_imp_ok && g_rx_re_imp.dbnd && is_r && object_getClass(e) == g_rx_re_imp.cls, 1)) g_rx_re_imp.dbnd(e, g_rx_re_imp.s_dbnd, rec_fv(a[0]), rec_fv(a[1])); else [(id<MTL4RenderCommandEncoder>)e setDepthTestMinBound:rec_fv(a[0]) maxBound:rec_fv(a[1])]; break;
    case RO_R_SREF: if (__builtin_expect(e != nil && re_imp_ok && is_r && object_getClass(e) == g_rx_re_imp.cls, 1)) g_rx_re_imp.sref(e, g_rx_re_imp.s_sref, (uint32_t)a[0], (uint32_t)a[1]); else [(id<MTL4RenderCommandEncoder>)e setStencilFrontReferenceValue:(uint32_t)a[0] backReferenceValue:(uint32_t)a[1]]; break;   // front, back
    case RO_R_BLEND: if (__builtin_expect(e != nil && re_imp_ok && is_r && object_getClass(e) == g_rx_re_imp.cls, 1)) g_rx_re_imp.blend(e, g_rx_re_imp.s_blend, rec_fv(a[0]), rec_fv(a[1]), rec_fv(a[2]), rec_fv(a[3])); else [(id<MTL4RenderCommandEncoder>)e setBlendColorRed:rec_fv(a[0]) green:rec_fv(a[1]) blue:rec_fv(a[2]) alpha:rec_fv(a[3])]; break;
    case RO_R_VIS: if (__builtin_expect(e != nil && re_imp_ok && is_r && object_getClass(e) == g_rx_re_imp.cls, 1)) g_rx_re_imp.vis(e, g_rx_re_imp.s_vis, a[0], a[1]); else [(id<MTL4RenderCommandEncoder>)e setVisibilityResultMode:a[0] offset:a[1]]; break;
    case RO_R_AMP: { MTLVertexAmplificationViewMapping m = {(uint32_t)a[1], (uint32_t)a[2]};
        if (__builtin_expect(e != nil && re_imp_ok && g_rx_re_imp.amp && is_r && object_getClass(e) == g_rx_re_imp.cls, 1)) g_rx_re_imp.amp(e, g_rx_re_imp.s_amp, a[0], a[0] ? &m : NULL);
        else [(id<MTL4RenderCommandEncoder>)e setVertexAmplificationCount:a[0] viewMappings:a[0] ? &m : NULL]; break; }   // count 0 or 1 (slice-merged passes)
    case RO_R_CMAP: { MTLLogicalToPhysicalColorAttachmentMap *cm = (__bridge MTLLogicalToPhysicalColorAttachmentMap *)(void *)(uintptr_t)a[0];
        if (__builtin_expect(e != nil && re_imp_ok && g_rx_re_imp.cmap && is_r && object_getClass(e) == g_rx_re_imp.cls, 1)) g_rx_re_imp.cmap(e, g_rx_re_imp.s_cmap, cm);
        else [(id<MTL4RenderCommandEncoder>)e setColorAttachmentMap:cm]; break; }   // one of nvn_mtl.m's g_fsp_map, kept for the process (face-split draws)
    case RO_R_DRAW: if (__builtin_expect(e != nil && re_imp_ok && is_r && object_getClass(e) == g_rx_re_imp.cls, 1)) g_rx_re_imp.draw(e, g_rx_re_imp.s_draw, a[0], a[1], a[2]); else [(id<MTL4RenderCommandEncoder>)e drawPrimitives:a[0] vertexStart:a[1] vertexCount:a[2]]; break;
    case RO_R_DRAW_INST: if (__builtin_expect(e != nil && re_imp_ok && is_r && object_getClass(e) == g_rx_re_imp.cls, 1)) g_rx_re_imp.drawI(e, g_rx_re_imp.s_drawI, a[0], a[1], a[2], a[3], a[4]); else [(id<MTL4RenderCommandEncoder>)e drawPrimitives:a[0] vertexStart:a[1] vertexCount:a[2] instanceCount:a[3] baseInstance:a[4]]; break;
    case RO_R_DRAW_IND: if (__builtin_expect(e != nil && re_imp_ok && is_r && object_getClass(e) == g_rx_re_imp.cls, 1)) g_rx_re_imp.drawInd(e, g_rx_re_imp.s_drawInd, a[0], a[1]); else [(id<MTL4RenderCommandEncoder>)e drawPrimitives:a[0] indirectBuffer:a[1]]; break;
    case RO_R_DRAW_IDX: if (__builtin_expect(e != nil && re_imp_ok && is_r && object_getClass(e) == g_rx_re_imp.cls, 1)) g_rx_re_imp.drawIdx(e, g_rx_re_imp.s_drawIdx, a[0], a[1], a[2], a[3], a[4], a[5], (NSInteger)a[6], a[7]); else [(id<MTL4RenderCommandEncoder>)e drawIndexedPrimitives:a[0] indexCount:a[1] indexType:a[2] indexBuffer:a[3] indexBufferLength:a[4] instanceCount:a[5] baseVertex:(NSInteger)a[6] baseInstance:a[7]]; break;
    case RO_R_DRAW_IDX_ADDR: { int ti = -1; id t = rx_ctx_tab(ctx, a[0], &ti);
        if (ti >= 0) rx_snap_note_buf(ctx->tab_snap, ctx->tab_dirty, ti, a[1], (NSUInteger)a[2]);
        if (__builtin_expect(t != nil, 1)) {
            if (!is_aux) rx_at_imp_ensure(t);
            if (__builtin_expect(at_imp_ok && object_getClass(t) == g_rx_at_imp.cls, 1)) g_rx_at_imp.addr(t, g_rx_at_imp.s_addr, a[1], a[2]);
            else [(id<MTL4ArgumentTable>)t setAddress:a[1] atIndex:a[2]];
        }
        if (__builtin_expect(e != nil && re_imp_ok && is_r && object_getClass(e) == g_rx_re_imp.cls, 1)) g_rx_re_imp.drawIdx(e, g_rx_re_imp.s_drawIdx, a[3], a[4], a[5], a[6], a[7], a[8], (NSInteger)a[9], a[10]);
        else [(id<MTL4RenderCommandEncoder>)e drawIndexedPrimitives:a[3] indexCount:a[4] indexType:a[5] indexBuffer:a[6] indexBufferLength:a[7] instanceCount:a[8] baseVertex:(NSInteger)a[9] baseInstance:a[10]];
        break; }
    case RO_R_DRAW_IDX_PSO:
        if (__builtin_expect(e != nil && re_imp_ok && is_r && object_getClass(e) == g_rx_re_imp.cls, 1)) {
            g_rx_re_imp.pso(e, g_rx_re_imp.s_pso, rec_id(a[0]));
            g_rx_re_imp.drawIdx(e, g_rx_re_imp.s_drawIdx, a[1], a[2], a[3], a[4], a[5], a[6], (NSInteger)a[7], a[8]);
        } else {
            [(id<MTL4RenderCommandEncoder>)e setRenderPipelineState:rec_id(a[0])];
            [(id<MTL4RenderCommandEncoder>)e drawIndexedPrimitives:a[1] indexCount:a[2] indexType:a[3] indexBuffer:a[4] indexBufferLength:a[5] instanceCount:a[6] baseVertex:(NSInteger)a[7] baseInstance:a[8]];
        }
        break;
    case RO_R_DRAW_IDX_IND: if (__builtin_expect(e != nil && re_imp_ok && is_r && object_getClass(e) == g_rx_re_imp.cls, 1)) g_rx_re_imp.drawIdxInd(e, g_rx_re_imp.s_drawIdxInd, a[0], a[1], a[2], a[3], a[4]); else [(id<MTL4RenderCommandEncoder>)e drawIndexedPrimitives:a[0] indexType:a[1] indexBuffer:a[2] indexBufferLength:a[3] indirectBuffer:a[4]]; break;
    case RO_R_MESH: { MTLSize g_ = MTLSizeMake(a[0], 1, 1), o_ = MTLSizeMake(a[2] ? a[2] : 1, 1, 1), m_ = MTLSizeMake(a[1], 1, 1);
        if (__builtin_expect(e != nil && re_imp_ok && g_rx_re_imp.mesh && is_r && object_getClass(e) == g_rx_re_imp.cls, 1)) g_rx_re_imp.mesh(e, g_rx_re_imp.s_mesh, g_, o_, m_);
        else [(id<MTL4RenderCommandEncoder>)e drawMeshThreadgroups:g_ threadsPerObjectThreadgroup:o_ threadsPerMeshThreadgroup:m_]; break; }
    case RO_R_MESH_IND: { MTLSize o_ = MTLSizeMake(a[2] ? a[2] : 1, 1, 1), m_ = MTLSizeMake(a[1], 1, 1);
        if (__builtin_expect(e != nil && re_imp_ok && g_rx_re_imp.meshInd && is_r && object_getClass(e) == g_rx_re_imp.cls, 1)) g_rx_re_imp.meshInd(e, g_rx_re_imp.s_meshInd, a[0], o_, m_);
        else [(id<MTL4RenderCommandEncoder>)e drawMeshThreadgroupsWithIndirectBuffer:a[0] threadsPerObjectThreadgroup:o_ threadsPerMeshThreadgroup:m_]; break; }   // PR #1312's indirect task / mesh draws: the encode thread (iOS) aborted on the selector
    case RO_R_EXEC_ICB: [(id<MTL4RenderCommandEncoder>)e executeCommandsInBuffer:rec_id(a[0]) indirectBuffer:a[1]]; break;
    case RO_R_STORE_C: if (__builtin_expect(e != nil && re_imp_ok && g_rx_re_imp.storeC && is_r && object_getClass(e) == g_rx_re_imp.cls, 1)) g_rx_re_imp.storeC(e, g_rx_re_imp.s_storeC, (MTLStoreAction)a[0], (NSUInteger)a[1]); else [(id<MTL4RenderCommandEncoder>)e setColorStoreAction:(MTLStoreAction)a[0] atIndex:(NSUInteger)a[1]]; break;
    case RO_R_STORE_D: if (__builtin_expect(e != nil && re_imp_ok && g_rx_re_imp.storeD && is_r && object_getClass(e) == g_rx_re_imp.cls, 1)) g_rx_re_imp.storeD(e, g_rx_re_imp.s_storeD, (MTLStoreAction)a[0]); else [(id<MTL4RenderCommandEncoder>)e setDepthStoreAction:(MTLStoreAction)a[0]]; break;
    case RO_R_STORE_S: if (__builtin_expect(e != nil && re_imp_ok && g_rx_re_imp.storeS && is_r && object_getClass(e) == g_rx_re_imp.cls, 1)) g_rx_re_imp.storeS(e, g_rx_re_imp.s_storeS, (MTLStoreAction)a[0]); else [(id<MTL4RenderCommandEncoder>)e setStencilStoreAction:(MTLStoreAction)a[0]]; break;
    case RO_R_RESOLVE_C: if (__builtin_expect(e != nil && re_imp_ok && g_rx_re_imp.storeC && is_r && object_getClass(e) == g_rx_re_imp.cls, 1)) g_rx_re_imp.storeC(e, g_rx_re_imp.s_storeC, (MTLStoreAction)a[4], (NSUInteger)a[1]); else [(id<MTL4RenderCommandEncoder>)e setColorStoreAction:(MTLStoreAction)a[4] atIndex:(NSUInteger)a[1]]; break;
    case RO_C_TABLE: if (RX_CTX_CE_OK(ctx, e)) g_rx_ce_imp.tbl(e, g_rx_ce_imp.s_tbl, rec_id(a[0])); else [(id<MTL4ComputeCommandEncoder>)e setArgumentTable:rec_id(a[0])]; break;
    case RO_C_PSO: if (RX_CTX_CE_OK(ctx, e)) g_rx_ce_imp.pso(e, g_rx_ce_imp.s_pso, rec_id(a[0])); else [(id<MTL4ComputeCommandEncoder>)e setComputePipelineState:rec_id(a[0])]; break;
    case RO_C_DISPATCH: if (RX_CTX_CE_OK(ctx, e)) g_rx_ce_imp.disp(e, g_rx_ce_imp.s_disp, MTLSizeMake(a[0], a[1], a[2]), MTLSizeMake(a[3], a[4], a[5])); else [(id<MTL4ComputeCommandEncoder>)e dispatchThreadgroups:MTLSizeMake(a[0], a[1], a[2]) threadsPerThreadgroup:MTLSizeMake(a[3], a[4], a[5])]; break;
    case RO_C_DISPATCH_IND: if (RX_CTX_CE_OK(ctx, e)) g_rx_ce_imp.dispInd(e, g_rx_ce_imp.s_dispInd, a[0], MTLSizeMake(a[1], a[2], a[3])); else [(id<MTL4ComputeCommandEncoder>)e dispatchThreadgroupsWithIndirectBuffer:a[0] threadsPerThreadgroup:MTLSizeMake(a[1], a[2], a[3])]; break;
    case RO_C_COPY_BB: if (RX_CTX_CE_OK(ctx, e)) g_rx_ce_imp.copyBB(e, g_rx_ce_imp.s_copyBB, rec_id(a[0]), a[2], rec_id(a[1]), a[3], a[4]); else [(id<MTL4ComputeCommandEncoder>)e copyFromBuffer:rec_id(a[0]) sourceOffset:a[2] toBuffer:rec_id(a[1]) destinationOffset:a[3] size:a[4]]; break;
    case RO_C_COPY_BT:
        if (RX_CTX_CE_OK(ctx, e)) g_rx_ce_imp.copyBT(e, g_rx_ce_imp.s_copyBT, rec_id(a[0]), a[2], a[3], a[4], MTLSizeMake(a[5], a[6], a[7]), rec_id(a[1]), a[8], a[9], MTLOriginMake(a[10], a[11], a[12]));
        else [(id<MTL4ComputeCommandEncoder>)e copyFromBuffer:rec_id(a[0]) sourceOffset:a[2] sourceBytesPerRow:a[3] sourceBytesPerImage:a[4] sourceSize:MTLSizeMake(a[5], a[6], a[7])
              toTexture:rec_id(a[1]) destinationSlice:a[8] destinationLevel:a[9] destinationOrigin:MTLOriginMake(a[10], a[11], a[12])];
        break;
    case RO_C_COPY_BT_OPT:
        if (RX_CTX_CE_OK(ctx, e)) g_rx_ce_imp.copyBTOpt(e, g_rx_ce_imp.s_copyBTOpt, rec_id(a[0]), a[2], a[3], a[4], MTLSizeMake(a[5], a[6], a[7]), rec_id(a[1]), a[8], a[9], MTLOriginMake(a[10], a[11], a[12]), (MTLBlitOption)a[13]);
        else [(id<MTL4ComputeCommandEncoder>)e copyFromBuffer:rec_id(a[0]) sourceOffset:a[2] sourceBytesPerRow:a[3] sourceBytesPerImage:a[4] sourceSize:MTLSizeMake(a[5], a[6], a[7])
              toTexture:rec_id(a[1]) destinationSlice:a[8] destinationLevel:a[9] destinationOrigin:MTLOriginMake(a[10], a[11], a[12]) options:(MTLBlitOption)a[13]];
        break;
    case RO_C_COPY_TB:
        if (RX_CTX_CE_OK(ctx, e)) g_rx_ce_imp.copyTB(e, g_rx_ce_imp.s_copyTB, rec_id(a[0]), a[2], a[3], MTLOriginMake(a[4], a[5], a[6]), MTLSizeMake(a[7], a[8], a[9]), rec_id(a[1]), a[10], a[11], a[12]);
        else [(id<MTL4ComputeCommandEncoder>)e copyFromTexture:rec_id(a[0]) sourceSlice:a[2] sourceLevel:a[3] sourceOrigin:MTLOriginMake(a[4], a[5], a[6]) sourceSize:MTLSizeMake(a[7], a[8], a[9])
              toBuffer:rec_id(a[1]) destinationOffset:a[10] destinationBytesPerRow:a[11] destinationBytesPerImage:a[12]];
        break;
    case RO_C_COPY_TB_OPT:
        if (RX_CTX_CE_OK(ctx, e)) g_rx_ce_imp.copyTBOpt(e, g_rx_ce_imp.s_copyTBOpt, rec_id(a[0]), a[2], a[3], MTLOriginMake(a[4], a[5], a[6]), MTLSizeMake(a[7], a[8], a[9]), rec_id(a[1]), a[10], a[11], a[12], (MTLBlitOption)a[13]);
        else [(id<MTL4ComputeCommandEncoder>)e copyFromTexture:rec_id(a[0]) sourceSlice:a[2] sourceLevel:a[3] sourceOrigin:MTLOriginMake(a[4], a[5], a[6]) sourceSize:MTLSizeMake(a[7], a[8], a[9])
              toBuffer:rec_id(a[1]) destinationOffset:a[10] destinationBytesPerRow:a[11] destinationBytesPerImage:a[12] options:(MTLBlitOption)a[13]];
        break;
    case RO_C_COPY_TT:
        if (RX_CTX_CE_OK(ctx, e)) g_rx_ce_imp.copyTT(e, g_rx_ce_imp.s_copyTT, rec_id(a[0]), a[2], a[3], MTLOriginMake(a[4], a[5], a[6]), MTLSizeMake(a[7], a[8], a[9]), rec_id(a[1]), a[10], a[11], MTLOriginMake(a[12], a[13], a[14]));
        else [(id<MTL4ComputeCommandEncoder>)e copyFromTexture:rec_id(a[0]) sourceSlice:a[2] sourceLevel:a[3] sourceOrigin:MTLOriginMake(a[4], a[5], a[6]) sourceSize:MTLSizeMake(a[7], a[8], a[9])
              toTexture:rec_id(a[1]) destinationSlice:a[10] destinationLevel:a[11] destinationOrigin:MTLOriginMake(a[12], a[13], a[14])];
        break;
    case RO_C_FILL: if (RX_CTX_CE_OK(ctx, e)) g_rx_ce_imp.fill(e, g_rx_ce_imp.s_fill, rec_id(a[0]), NSMakeRange(a[1], a[2]), (uint8_t)a[3]); else [(id<MTL4ComputeCommandEncoder>)e fillBuffer:rec_id(a[0]) range:NSMakeRange(a[1], a[2]) value:(uint8_t)a[3]]; break;
    case RO_T_ADDR: { int ti = -1; id t = rx_ctx_tab(ctx, a[0], &ti);
        if (ti >= 0) rx_snap_note_buf(ctx->tab_snap, ctx->tab_dirty, ti, a[1], (NSUInteger)a[2]);
        if (__builtin_expect(t != nil, 1)) {
            if (!is_aux) rx_at_imp_ensure(t);
            if (__builtin_expect(at_imp_ok && object_getClass(t) == g_rx_at_imp.cls, 1)) g_rx_at_imp.addr(t, g_rx_at_imp.s_addr, a[1], a[2]);
            else [(id<MTL4ArgumentTable>)t setAddress:a[1] atIndex:a[2]];
        } break; }
    case RO_T_ADDR2: { int ti0 = -1, ti1 = -1; id t0 = rx_ctx_tab(ctx, a[0], &ti0), t1 = rx_ctx_tab(ctx, a[3], &ti1);
        if (ti0 >= 0) rx_snap_note_buf(ctx->tab_snap, ctx->tab_dirty, ti0, a[1], (NSUInteger)a[2]);
        if (ti1 >= 0) rx_snap_note_buf(ctx->tab_snap, ctx->tab_dirty, ti1, a[4], (NSUInteger)a[5]);
        if (__builtin_expect(t0 != nil, 1)) {
            if (!is_aux) rx_at_imp_ensure(t0);
            if (__builtin_expect(at_imp_ok && object_getClass(t0) == g_rx_at_imp.cls, 1)) g_rx_at_imp.addr(t0, g_rx_at_imp.s_addr, a[1], a[2]);
            else [(id<MTL4ArgumentTable>)t0 setAddress:a[1] atIndex:a[2]];
        }
        if (__builtin_expect(t1 != nil, 1)) {
            if (!is_aux) rx_at_imp_ensure(t1);
            if (__builtin_expect(at_imp_ok && object_getClass(t1) == g_rx_at_imp.cls, 1)) g_rx_at_imp.addr(t1, g_rx_at_imp.s_addr, a[4], a[5]);
            else [(id<MTL4ArgumentTable>)t1 setAddress:a[4] atIndex:a[5]];
        }
        break; }
    case RO_T_ADDR_BATCH: { int ti = -1; id t = rx_ctx_tab(ctx, a[0], &ti); uint64_t hdr = a[1]; unsigned cnt = (unsigned)(hdr & 0xf);
        if (ti >= 0 && ctx->tab_snap && ti < RX_TAB_MAX) {
            rx_tab_snap_t *snap = ctx->tab_snap; rx_tab_dirty_t *dirty = ctx->tab_dirty;
            if (ti >= snap->ntabs) snap->ntabs = ti + 1;
            rx_tab_state_t *ts = &snap->t[ti];
            for (unsigned k = 0; k < cnt; k++) {
                NSUInteger idx = (NSUInteger)((hdr >> (4 + 5 * k)) & 0x1f);
                if (idx < RX_TAB_BUF_SLOTS) { ts->buf[idx] = a[2 + k]; ts->bmask |= (1u << idx); if (dirty) dirty->bmask[ti] |= (1u << idx); }
                else ts->overflow = 1;
            }
        }
        if (__builtin_expect(t != nil, 1)) {
            if (!is_aux) rx_at_imp_ensure(t);
            if (__builtin_expect(at_imp_ok && object_getClass(t) == g_rx_at_imp.cls, 1)) { for (unsigned k = 0; k < cnt; k++) g_rx_at_imp.addr(t, g_rx_at_imp.s_addr, a[2 + k], (NSUInteger)((hdr >> (4 + 5 * k)) & 0x1f)); }
            else { for (unsigned k = 0; k < cnt; k++) [(id<MTL4ArgumentTable>)t setAddress:a[2 + k] atIndex:(NSUInteger)((hdr >> (4 + 5 * k)) & 0x1f)]; } }
        break; }
    case RO_T_TEX: { int ti = -1; id t = rx_ctx_tab(ctx, a[0], &ti);
        if (ti >= 0) rx_snap_note_tex(ctx->tab_snap, ctx->tab_dirty, ti, a[1], (NSUInteger)a[2]);
        if (__builtin_expect(t != nil, 1)) {
            if (!is_aux) rx_at_imp_ensure(t);
            if (__builtin_expect(at_imp_ok && object_getClass(t) == g_rx_at_imp.cls, 1)) g_rx_at_imp.tex(t, g_rx_at_imp.s_tex, (MTLResourceID){a[1]}, a[2]);
            else [(id<MTL4ArgumentTable>)t setTexture:(MTLResourceID){a[1]} atIndex:a[2]];
        } break; }
    case RO_T_TEX_BATCH: { int ti = -1; id t = rx_ctx_tab(ctx, a[0], &ti); uint64_t hdr = a[1]; unsigned cnt = (unsigned)(hdr & 0xf);
        if (ti >= 0 && ctx->tab_snap && ti < RX_TAB_MAX) {
            rx_tab_snap_t *snap = ctx->tab_snap; rx_tab_dirty_t *dirty = ctx->tab_dirty;
            if (ti >= snap->ntabs) snap->ntabs = ti + 1;
            rx_tab_state_t *ts = &snap->t[ti];
            for (unsigned k = 0; k < cnt; k++) {
                NSUInteger idx = (NSUInteger)((hdr >> (4 + 7 * k)) & 0x7f);
                if (idx < RX_TAB_TEX_SLOTS) { ts->tex[idx] = a[2 + k]; ts->tmask |= (1u << idx); if (dirty) dirty->tmask[ti] |= (1u << idx); }
                else ts->overflow = 1;
            }
        }
        if (__builtin_expect(t != nil, 1)) {
            if (!is_aux) rx_at_imp_ensure(t);
            if (__builtin_expect(at_imp_ok && object_getClass(t) == g_rx_at_imp.cls, 1)) { for (unsigned k = 0; k < cnt; k++) g_rx_at_imp.tex(t, g_rx_at_imp.s_tex, (MTLResourceID){a[2 + k]}, (NSUInteger)((hdr >> (4 + 7 * k)) & 0x7f)); }
            else { for (unsigned k = 0; k < cnt; k++) [(id<MTL4ArgumentTable>)t setTexture:(MTLResourceID){a[2 + k]} atIndex:(NSUInteger)((hdr >> (4 + 7 * k)) & 0x7f)]; } }
        break; }
    case RO_T_SAMP: { int ti = -1; id t = rx_ctx_tab(ctx, a[0], &ti);
        if (ti >= 0) rx_snap_note_samp(ctx->tab_snap, ctx->tab_dirty, ti, a[1], (NSUInteger)a[2]);
        if (__builtin_expect(t != nil, 1)) {
            if (!is_aux) rx_at_imp_ensure(t);
            if (__builtin_expect(at_imp_ok && object_getClass(t) == g_rx_at_imp.cls, 1)) g_rx_at_imp.samp(t, g_rx_at_imp.s_samp, (MTLResourceID){a[1]}, a[2]);
            else [(id<MTL4ArgumentTable>)t setSamplerState:(MTLResourceID){a[1]} atIndex:a[2]];
        } break; }
    case RO_T_SAMP_BATCH: { int ti = -1; id t = rx_ctx_tab(ctx, a[0], &ti); uint64_t hdr = a[1]; unsigned cnt = (unsigned)(hdr & 0xf);
        if (ti >= 0 && ctx->tab_snap && ti < RX_TAB_MAX) {
            rx_tab_snap_t *snap = ctx->tab_snap; rx_tab_dirty_t *dirty = ctx->tab_dirty;
            if (ti >= snap->ntabs) snap->ntabs = ti + 1;
            rx_tab_state_t *ts = &snap->t[ti];
            for (unsigned k = 0; k < cnt; k++) {
                NSUInteger idx = (NSUInteger)((hdr >> (4 + 7 * k)) & 0x7f);
                if (idx < RX_TAB_SAMP_SLOTS) { ts->samp[idx] = a[2 + k]; ts->smask |= (uint16_t)(1u << idx); if (dirty) dirty->smask[ti] |= (uint16_t)(1u << idx); }
                else ts->overflow = 1;
            }
        }
        if (__builtin_expect(t != nil, 1)) {
            if (!is_aux) rx_at_imp_ensure(t);
            if (__builtin_expect(at_imp_ok && object_getClass(t) == g_rx_at_imp.cls, 1)) { for (unsigned k = 0; k < cnt; k++) g_rx_at_imp.samp(t, g_rx_at_imp.s_samp, (MTLResourceID){a[2 + k]}, (NSUInteger)((hdr >> (4 + 7 * k)) & 0x7f)); }
            else { for (unsigned k = 0; k < cnt; k++) [(id<MTL4ArgumentTable>)t setSamplerState:(MTLResourceID){a[2 + k]} atIndex:(NSUInteger)((hdr >> (4 + 7 * k)) & 0x7f)]; } }
        break; }
    case RO_LABEL: if (e) [(id<MTL4CommandEncoder>)e setLabel:rec_id(a[0])]; break;
    case RO_R_TS: [(id<MTL4RenderCommandEncoder>)e writeTimestampWithGranularity:a[1] afterStage:a[2] intoHeap:rec_id(a[0]) atIndex:a[3]];
        if (!is_aux && g_rx_want_stamp && g_rx_npend && rec_id(a[0]) == (id)g_ts_heap) { g_rx_stamp_heap[g_rx_npend - 1] = rec_id(a[0]); g_rx_stamp[g_rx_npend - 1] = (int)a[3]; g_rx_want_stamp = 0; }   // the submission's begin stamp: where the held one before it ends
        break;
    case RO_C_TS: [(id<MTL4ComputeCommandEncoder>)e writeTimestampWithGranularity:a[1] intoHeap:rec_id(a[0]) atIndex:a[2]];
        if (!is_aux && g_rx_want_stamp && g_rx_npend && rec_id(a[0]) == (id)g_ts_heap) { g_rx_stamp_heap[g_rx_npend - 1] = rec_id(a[0]); g_rx_stamp[g_rx_npend - 1] = (int)a[2]; g_rx_want_stamp = 0; }
        break;
    case RO_NOTE: { _Atomic uint64_t *p = (_Atomic uint64_t *)(uintptr_t)a[0];
        if (after && g_rx_npend && g_rx_npost < (int)(sizeof g_rx_post / sizeof *g_rx_post)) { g_rx_post_ev[g_rx_npost] = nil; g_rx_post[g_rx_npost].v = a[1]; g_rx_post[g_rx_npost++].p = p; g_rx_after = 1; break; }   // noted once its command buffer is committed
        rec_note_publish(p, a[1]); break; }
    default: MDIE("deferred encoding: unknown record %u", r->op);
    }
    for (uint32_t i = 0; i < r->nobj; i++) if (a[i]) CFRelease((CFTypeRef)(uintptr_t)a[i]);
}
static void rec_exec(const rec_t *r) {
    rec_run_one(&g_rx_main, r);
}
static inline int rx_op_is_draw(uint32_t op) {
    return op >= RO_R_DRAW && op <= RO_R_EXEC_ICB;
}
static inline int rx_rec_pure_render(const rec_t *r) {
    switch (r->op) {
    case RO_RE_BEGIN:
    case RO_END:
    case RO_BAR_QUEUE:
    case RO_BAR_AFTER_STAGES:
    case RO_BAR_ENCODER:
    case RO_R_PSO: case RO_R_DSS: case RO_R_VIEWPORT: case RO_R_SCISSOR: case RO_R_VP_SC:
    case RO_R_CULL: case RO_R_WINDING: case RO_R_FILL: case RO_R_BIAS: case RO_R_CLIP:
    case RO_R_DBND: case RO_R_SREF: case RO_R_BLEND: case RO_R_VIS: case RO_R_AMP: case RO_R_CMAP:
    case RO_R_DRAW: case RO_R_DRAW_INST: case RO_R_DRAW_IND: case RO_R_DRAW_IDX:
    case RO_R_DRAW_IDX_PSO: case RO_R_DRAW_IDX_IND: case RO_R_MESH: case RO_R_MESH_IND: case RO_R_EXEC_ICB:
    case RO_R_STORE_C: case RO_R_STORE_D: case RO_R_STORE_S: case RO_R_RESOLVE_C:
    case RO_LABEL:
        return 1;
    case RO_R_TABLE:
        return r->nobj == 0 && rx_tab_find(r->a[0]) >= 0;
    case RO_R_DRAW_IDX_ADDR:
        return rx_tab_find(r->a[0]) >= 0 && r->a[2] < RX_TAB_BUF_SLOTS;
    case RO_T_ADDR:
        return rx_tab_find(r->a[0]) >= 0 && r->a[2] < RX_TAB_BUF_SLOTS;
    case RO_T_ADDR2:
        return rx_tab_find(r->a[0]) >= 0 && r->a[2] < RX_TAB_BUF_SLOTS && rx_tab_find(r->a[3]) >= 0 && r->a[5] < RX_TAB_BUF_SLOTS;
    case RO_T_ADDR_BATCH: {
        if (rx_tab_find(r->a[0]) < 0) return 0;
        uint64_t hdr = r->a[1]; unsigned cnt = (unsigned)(hdr & 0xf);
        for (unsigned k = 0; k < cnt; k++) if (((hdr >> (4 + 5 * k)) & 0x1f) >= RX_TAB_BUF_SLOTS) return 0;
        return 1;
    }
    case RO_T_TEX:
        return rx_tab_find(r->a[0]) >= 0 && r->a[2] < RX_TAB_TEX_SLOTS;
    case RO_T_TEX_BATCH: {
        if (rx_tab_find(r->a[0]) < 0) return 0;
        uint64_t hdr = r->a[1]; unsigned cnt = (unsigned)(hdr & 0xf);
        for (unsigned k = 0; k < cnt; k++) if (((hdr >> (4 + 7 * k)) & 0x7f) >= RX_TAB_TEX_SLOTS) return 0;
        return 1;
    }
    case RO_T_SAMP:
        return rx_tab_find(r->a[0]) >= 0 && r->a[2] < RX_TAB_SAMP_SLOTS;
    case RO_T_SAMP_BATCH: {
        if (rx_tab_find(r->a[0]) < 0) return 0;
        uint64_t hdr = r->a[1]; unsigned cnt = (unsigned)(hdr & 0xf);
        for (unsigned k = 0; k < cnt; k++) if (((hdr >> (4 + 7 * k)) & 0x7f) >= RX_TAB_SAMP_SLOTS) return 0;
        return 1;
    }
    default:
        return 0;
    }
}
// Select a clean RO_RE_BEGIN pass-boundary split index inside [first_idx, cb_end_idx) for parallel 2-CB encoding.
// Returns 1 if a valid split exists (populating *out_split_idx, *out_total_draws, *out_s0_draws, *out_s1_draws), 0 otherwise.
static int rec_pick_par_split_range(const rec_t *const *recs, int first_idx, int cb_end_idx,
                                    int *out_split_idx, int *out_total_draws, int *out_s0_draws, int *out_s1_draws) {
    if (!recs || first_idx < 0 || cb_end_idx <= first_idx) return 0;
    if (dm_thermal_fast() >= 2 || g_pr > 0) return 0;
    int min_total = g_rx_par_min_draws;
    int min_slice = g_rx_par_min_slice;
    // W63-3: when submit queue depth is 0 (encode thread on critical path), lower adaptive threshold to 500 draws (180/slice).
    if (min_total == RX_PAR_MIN_DRAWS_DEF && min_slice == RX_PAR_MIN_SLICE_DEF &&
        atomic_load_explicit(&g_rec_sub_depth, memory_order_relaxed) <= 0) {
        min_total = RX_PAR_MIN_DRAWS_LOW;
        min_slice = RX_PAR_MIN_SLICE_LOW;
    }
    int total_draws = 0, n_rpasses = 0, enc_depth = 0;
    for (int i = first_idx; i < cb_end_idx; i++) {
        uint32_t op = recs[i]->op;
        if (op == RO_RE_BEGIN) { if (enc_depth != 0) return 0; enc_depth = 1; n_rpasses++; }
        else if (op == RO_CE_BEGIN) { if (enc_depth != 0) return 0; enc_depth = 1; }
        else if (op == RO_END) { if (enc_depth <= 0) return 0; enc_depth = 0; }
        else if (rx_op_is_draw(op)) total_draws++;
    }
    if (enc_depth != 0 || total_draws < min_total || n_rpasses < 2) return 0;
    // Find the last impure (non-pure-render) record index; any split MUST be strictly after it.
    int last_impure = first_idx - 1;
    for (int i = first_idx; i < cb_end_idx; i++) {
        if (!rx_rec_pure_render(recs[i])) last_impure = i;
    }
    int best_idx = -1, best_diff = total_draws + 1, best_s0 = 0, best_s1 = 0;
    int draws_so_far = 0;
    enc_depth = 0;
    for (int i = first_idx; i < cb_end_idx; i++) {
        uint32_t op = recs[i]->op;
        if (op == RO_RE_BEGIN && enc_depth == 0 && i > last_impure) {
            int s0 = draws_so_far, s1 = total_draws - draws_so_far;
            if (s0 >= min_slice && s1 >= min_slice) {
                int diff = s0 > s1 ? s0 - s1 : s1 - s0;
                if (diff < best_diff) {
                    best_diff = diff; best_idx = i; best_s0 = s0; best_s1 = s1;
                }
            }
        }
        if (op == RO_RE_BEGIN || op == RO_CE_BEGIN) enc_depth = 1;
        else if (op == RO_END) enc_depth = 0;
        else if (rx_op_is_draw(op)) draws_so_far++;
    }
    if (best_idx < 0) return 0;
    if (out_split_idx) *out_split_idx = best_idx;
    if (out_total_draws) *out_total_draws = total_draws;
    if (out_s0_draws) *out_s0_draws = best_s0;
    if (out_s1_draws) *out_s1_draws = best_s1;
    return 1;
}
static int rec_pick_par_split(const rec_t *const *recs, int begin_idx, int cb_end_idx,
                              int *out_split_idx, int *out_total_draws, int *out_s0_draws, int *out_s1_draws) {
    if (begin_idx < 0) return 0;
    return rec_pick_par_split_range(recs, begin_idx + 1, cb_end_idx, out_split_idx, out_total_draws, out_s0_draws, out_s1_draws);
}
static int rx_exec_par_span(const rec_t *const *recs, int begin_idx, int split_idx, int cb_end_idx, int commit_idx) {
    if (!g_rx_cb || g_rx_enc) return 0;
    int mid_cb = (recs[begin_idx]->op == RO_RE_BEGIN);
    int first_idx = mid_cb ? begin_idx : begin_idx + 1;
    if (mid_cb ? !g_rx_cb_begun : g_rx_cb_begun) return 0;
    const rec_t *r_begin = !mid_cb ? recs[begin_idx] : NULL;
    const rec_t *r_commit = recs[commit_idx];
    id<MTL4CommandAllocator> alloc0 = mid_cb ? g_rx_alloc : (r_begin ? rec_id(r_begin->a[0]) : nil);
    id<MTL4CommandAllocator> alloc1 = rx_alloc_aux_for(alloc0);
    if (!alloc0 || !alloc1) return 0;
    if (!rx_tabs_ensure_aux()) return 0;
    id<MTL4CommandBuffer> cb0 = g_rx_cb;
    id<MTL4CommandBuffer> cb1 = [g_dev newCommandBuffer];
    if (!cb1) return 0;
    // Check shadow table overflow before splitting
    for (int ti = 0; ti < g_rx_tab_shadow.ntabs && ti < RX_TAB_MAX; ti++) {
        if (g_rx_tab_shadow.t[ti].overflow) return 0;
    }
    // Prepare slice 1's initial argument table snapshot (reuse static scratch buffers instead of ~21 KB stack + __block heap copy;
    // safe because rx_exec_par_span is single-threaded on dm-encode and joins grp synchronously before returning).
    static rx_tab_snap_t s1_snap_buf;
    static rx_tab_dirty_t s1_dirty_buf;
    static int s1_prev_nt;
    int nt_copy = g_rx_tab_shadow.ntabs;
    if (nt_copy > RX_TAB_MAX) nt_copy = RX_TAB_MAX;
    s1_snap_buf.ntabs = nt_copy;
    if (nt_copy > 0) memcpy(s1_snap_buf.t, g_rx_tab_shadow.t, (size_t)nt_copy * sizeof(rx_tab_state_t));
    if (s1_prev_nt > nt_copy)
        memset(&s1_snap_buf.t[nt_copy], 0, (size_t)(s1_prev_nt - nt_copy) * sizeof(rx_tab_state_t));
    s1_prev_nt = nt_copy;
    for (int i = first_idx; i < split_idx; i++) rx_snap_apply_rec(&s1_snap_buf, recs[i]);
    if (s1_snap_buf.ntabs > s1_prev_nt) s1_prev_nt = s1_snap_buf.ntabs;
    for (int ti = 0; ti < s1_snap_buf.ntabs && ti < RX_TAB_MAX; ti++) {
        if (s1_snap_buf.t[ti].overflow) return 0;
    }
    // Flush any previously held submissions in order and run rca_queue_guard ONCE before splitting
    rx_flush();
    if (r_commit->a[6] > g_rx_res_seq) g_rx_res_seq = r_commit->a[6];
    rx_set(RX_RESLOCK);
    rca_queue_guard(g_rx_res_seq);
    g_rx_res_seq = 0;
    rx_set(RX_BLOCK);

    // Parallel 2-P-core encoding: slice 1 on g_rx_par_q, slice 0 on dm-encode
    rx_tab_snap_t *s1_snap = &s1_snap_buf;
    rx_tab_dirty_t *s1_dirty = &s1_dirty_buf;
    memset(s1_dirty, 0, sizeof *s1_dirty);
    dispatch_group_t grp = rx_par_grp();
    dispatch_group_async(grp, rx_par_q(), ^{ @autoreleasepool {
        rx_seed_tabs_from_snap(g_rx_tabs_aux, s1_snap, NULL);
        [cb1 beginCommandBufferWithAllocator:alloc1];
        id cb1_l = cb1, enc1 = nil, ce1 = nil;
        int is_r1 = 0, is_c1 = 0;
        rx_ctx_t ctx1 = {
            .cb_slot = &cb1_l, .enc_slot = &enc1, .ce_slot = &ce1,
            .is_render_p = &is_r1, .is_compute_p = &is_c1, .is_aux = 1,
            .tabs = g_rx_tabs_aux, .tab_snap = s1_snap, .tab_dirty = s1_dirty,
            .res_add_seq = 0
        };
        for (int i = split_idx; i < cb_end_idx; i++) rec_run_one(&ctx1, recs[i]);
        [cb1 endCommandBuffer];
    } });

    // Concurrently encode slice 0 on dm-encode (if mid_cb, cb0 is already begun with alloc0)
    if (!mid_cb) [cb0 beginCommandBufferWithAllocator:alloc0];
    for (int i = first_idx; i < split_idx; i++) rec_run_one(&g_rx_main, recs[i]);
    [cb0 endCommandBuffer];

    // Join slice 1 and sync slice 1's table mutations back onto primary g_rx_tabs + g_rx_tab_shadow
    dispatch_group_wait(grp, DISPATCH_TIME_FOREVER);
    if (s1_snap_buf.ntabs > s1_prev_nt) s1_prev_nt = s1_snap_buf.ntabs;
    rx_seed_tabs_from_snap(g_rx_tabs, s1_snap, s1_dirty);
    rx_merge_dirty_snap(&g_rx_tab_shadow, s1_snap, s1_dirty);

    // Release retained objects carried by RO_CB_BEGIN (when !mid_cb) and RO_COMMIT
    DmCommitFB *fb = rec_id(r_commit->a[0]);
    if (r_begin && r_begin->nobj && r_begin->a[0]) CFRelease((CFTypeRef)(uintptr_t)r_begin->a[0]);
    if (r_commit->nobj && r_commit->a[0]) CFRelease((CFTypeRef)(uintptr_t)r_commit->a[0]);

    // Wait for uniform shadow copies, then atomically submit [cb0, cb1]
    uint64_t ubc = r_commit->a[2];
    if (g_rx_ubc > ubc) ubc = g_rx_ubc;
    g_rx_ubc = 0; g_rx_want_stamp = 0;
    rx_set(RX_UBC); ubc_wait(ubc);
    id<MTL4CommandBuffer> cbs[2] = { cb0, cb1 };
    MTL4CommitOptions *o = [MTL4CommitOptions new];
    atomic_fetch_add(&g_rx_fly, 1);
    [o addFeedbackHandler:^(id<MTL4CommitFeedback> f) {
        atomic_fetch_sub(&g_rx_fly, 1);
        if (fb) for (void (^b)(id<MTL4CommitFeedback>) in fb->blocks) b(f);
    }];
    res_commit_lock();
    rx_set(RX_COMMIT);
    Q4_COMMIT_TIMED("the encode thread (RO_COMMIT, parallel 2-CB)", [g_q4 commit:cbs count:2 options:o]);
    rx_mark();
    res_commit_unlock();
    // CRITICAL INVARIANT: +1 per logical RO_COMMIT (NOT +2!) so rec_gpu_busy() stays 100% exact
    atomic_fetch_add_explicit(&g_rx_made, 1, memory_order_release);
    atomic_fetch_add_explicit(&g_rx_par_commits, 1, memory_order_release);
    rx_set(RX_BLOCK);
    g_rx_cb = nil;
    g_rx_cb_begun = 0;
    g_rx_alloc = nil;
    g_rx_cbs++;
    g_rx_last_nb = 2;
    return 1;
}
static void rec_exec_blocks(rec_blk *head) {
    if (!head) return;
    int total = 0;
    for (rec_blk *p = head; p; p = p->next) total += p->n;
    if (!total) return;
    // Fast direct-iteration path when parallel pass splitting cannot trigger: skips building the pointer array
    // (up to 16 KB) and eliminates one indirect pointer dereference per record.
    int min_par_recs = g_rx_par_min_draws < RX_PAR_MIN_DRAWS_LOW ? g_rx_par_min_draws : RX_PAR_MIN_DRAWS_LOW;
    if (dm_thermal_fast() >= 2 || g_pr > 0 || (total < min_par_recs && !g_rx_cb_begun)) {
        for (rec_blk *p = head; p; p = p->next) {
            const rec_t *r = p->r;
            for (int i = 0, n = p->n; i < n; i++) rec_run_one(&g_rx_main, &r[i]);
        }
        return;
    }
    const rec_t *stack_ptrs[REC_BLK_MAX];
    const rec_t **recs = total <= REC_BLK_MAX ? stack_ptrs : (const rec_t **)malloc((size_t)total * sizeof *recs);
    if (!recs) MDIE("deferred encoding: out of memory");
    int pos = 0;
    for (rec_blk *p = head; p; p = p->next) {
        for (int i = 0; i < p->n; i++) recs[pos++] = &p->r[i];
    }
    int i = 0;
    while (i < total) {
        if (!g_rx_enc && dm_thermal_fast() < 2 && g_pr <= 0) {
            if (recs[i]->op == RO_CB_BEGIN && g_rx_cb && !g_rx_cb_begun) {
                int cb_end = -1, commit_idx = -1;
                for (int j = i + 1; j < total; j++) {
                    uint32_t op = recs[j]->op;
                    if (op == RO_CB_END) {
                        if (j + 1 < total && recs[j + 1]->op == RO_COMMIT) { cb_end = j; commit_idx = j + 1; }
                        break;
                    }
                    if (op == RO_CB_NEW || op == RO_CB_BEGIN || op == RO_COMMIT) break;
                }
                if (cb_end > i + 1 && commit_idx > cb_end) {
                    int split_idx = -1;
                    if (rec_pick_par_split(recs, i, cb_end, &split_idx, NULL, NULL, NULL) &&
                        rx_exec_par_span(recs, i, split_idx, cb_end, commit_idx)) {
                        i = commit_idx + 1;
                        continue;
                    }
                }
            } else if (g_rx_cb && g_rx_cb_begun && g_rx_alloc && recs[i]->op == RO_RE_BEGIN) {
                // W63-3: Mid-CB tail render-pass splitting across subsequent rec_blk blocks:
                // Worker 0 finishes slice 0 in g_rx_cb, Worker 1 encodes slice 1 in cb1, committed atomically as [g_rx_cb, cb1].
                int cb_end = -1, commit_idx = -1;
                for (int j = i + 1; j < total; j++) {
                    uint32_t op = recs[j]->op;
                    if (op == RO_CB_END) {
                        if (j + 1 < total && recs[j + 1]->op == RO_COMMIT) { cb_end = j; commit_idx = j + 1; }
                        break;
                    }
                    if (op == RO_CB_NEW || op == RO_CB_BEGIN || op == RO_COMMIT) break;
                }
                if (cb_end > i && commit_idx > cb_end) {
                    int split_idx = -1;
                    if (rec_pick_par_split_range(recs, i, cb_end, &split_idx, NULL, NULL, NULL) &&
                        rx_exec_par_span(recs, i, split_idx, cb_end, commit_idx)) {
                        i = commit_idx + 1;
                        continue;
                    }
                }
            }
        }
        rec_run_one(&g_rx_main, recs[i]);
        i++;
    }
    if (recs != stack_ptrs) free(recs);
}
// The encode thread's time-constraint policy (nvn_rt.h; profile key replay_rt, DM_REPLAY_RT): ticked after each block at the replay's frame (mtl_set_frame), when that moved on
extern void nvn_frame_wg_join_worker(const char *who);
static nvn_rtw g_rec_rtw = {.name = "dm-encode"};
static void *rec_thread(void *arg) {
    (void)arg; pthread_setname_np("dm-encode");
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
    nvn_frame_wg_join_worker("dm-encode");
    const int rt = nvn_replay_rt();
    rec_blk *b = NULL;
    int last_partial = 0;
    for (;;) {
        if (!b) {
            rx_set(RX_IDLE);
            pthread_mutex_lock(&g_rb_mu);
            int polled = 0;
            while (!g_rb_head) {
                if (g_rx_npend) {   // held commits and nothing more to encode: sleep once until submit depth hits 0 (signaled by rec_sub_depth_set) or 500 us expires, instead of 4 staircase wakes
                    if (!atomic_load(&g_rx_drain) && rx_busy() &&
                        (atomic_load_explicit(&g_rec_sub_depth, memory_order_acquire) > 0 || atomic_load_explicit(&g_rx_busy_hold, memory_order_relaxed) > 0)) {
                        uint64_t hold_ns = rx_hold_window_ns();
                        struct timespec ts = {0, (long)hold_ns};
                        g_rb_sleeping = 1;
                        pthread_cond_timedwait_relative_np(&g_rb_work, &g_rb_mu, &ts);
                        g_rb_sleeping = 0;
                    }
                    if (g_rb_head) break;
                    g_rb_busy = 1; pthread_mutex_unlock(&g_rb_mu);
                    rx_set(RX_BLOCK);
                    @autoreleasepool { rx_flush(); }
                    rx_set(RX_IDLE);
                    pthread_mutex_lock(&g_rb_mu); g_rb_busy = 0;
                    if (!g_rb_head && atomic_load_explicit(&g_rx_drain, memory_order_relaxed) > 0) pthread_cond_broadcast(&g_rb_idle);
                    polled = 0;
                    continue;
                }
                uint64_t pns = last_partial ? 0 : rec_poll_ns();
                if (!polled && pns && !atomic_load_explicit(&g_rx_drain, memory_order_relaxed)) {
                    polled = 1;
                    atomic_store_explicit(&g_rb_has_work, 0, memory_order_relaxed);
                    pthread_mutex_unlock(&g_rb_mu);
                    dm_spin_ne64(&g_rb_has_work, 0, pns, REC_POLL);   // 2 us WFET burst poll before kernel sleep (0 on partial commit or thermal >= Fair)
                    pthread_mutex_lock(&g_rb_mu);
                    continue;
                }
                last_partial = 0;
                g_rb_sleeping = 1; pthread_cond_wait(&g_rb_work, &g_rb_mu); g_rb_sleeping = 0; atomic_fetch_add_explicit(&g_rb_wakes, 1, memory_order_relaxed);
            }
            b = g_rb_head; g_rb_head = NULL; g_rb_tail = NULL; g_rb_busy = 1;
            pthread_mutex_unlock(&g_rb_mu);
            rx_set(RX_BLOCK);
        }
        rec_blk *btail = b;
        while (btail->next) btail = btail->next;
        @autoreleasepool {
            if (g_rx_npend && !rx_busy() && rx_cut_hold_flush()) rx_flush();   // a long pass's records: the held ones go once the GPU has run out, without waiting for the encoder's end (DM_NVN_CUT_HOLD)
            rec_exec_blocks(b);
        }
        { uint64_t f = atomic_load_explicit(&g_cur_frame, memory_order_relaxed);
          if (rt && (!g_rec_rtw.started || f > g_rec_rtw.frame)) nvn_rtw_tick(&g_rec_rtw, f);
          dm_tcore_sample(DM_TCORE_ENCODE, f); }   // the threads line's core placement (at most once a frame)
        last_partial = (btail->n < g_rec_blk);
        pthread_mutex_lock(&g_rb_mu);
        for (rec_blk *p = b, *nx; p; p = nx) {
            nx = p->next;
            p->n = 0;
            if (g_rb_nfree < dm_gov_rec_free_cap(REC_FREE_CAP)) { p->next = g_rb_free; g_rb_free = p; g_rb_nfree++; }
            else free(p);
        }
        b = g_rb_head;
        if (b) {
            g_rb_head = NULL; g_rb_tail = NULL;
        } else {
            g_rb_busy = 0;
            if (atomic_load_explicit(&g_rx_drain, memory_order_relaxed) > 0) pthread_cond_broadcast(&g_rb_idle);
        }
        pthread_mutex_unlock(&g_rb_mu);
    }
    return NULL;
}

static uint64_t rec_trim_free(void) {
    rec_blk *drop = NULL;
    int n = 0;
    pthread_mutex_lock(&g_rb_mu);
    drop = g_rb_free; g_rb_free = NULL; n = g_rb_nfree; g_rb_nfree = 0;
    pthread_mutex_unlock(&g_rb_mu);
    uint64_t blk_sz = offsetof(rec_blk, r) + (uint64_t)(g_rec_blk > 0 ? g_rec_blk : REC_BLK_DEFAULT) * sizeof(rec_t);
    while (drop) { rec_blk *nx = drop->next; free(drop); drop = nx; }
    return (uint64_t)n * blk_sz;
}

static inline void rec_sub_depth_set(int d) {
    int prev = atomic_exchange_explicit(&g_rec_sub_depth, d, memory_order_acq_rel);
    if (d <= 0 && prev > 0 && atomic_load_explicit(&g_rx_held, memory_order_acquire)) {
        pthread_mutex_lock(&g_rb_mu);
        if (g_rb_sleeping) pthread_cond_signal(&g_rb_work);
        pthread_mutex_unlock(&g_rb_mu);
    }
}

// ---------- The submit thread's side ----------
static void rec_publish(void) {
    if (!g_rb_cur || !g_rb_cur->n) return;
    g_rb_re_idx = -1;
    pthread_mutex_lock(&g_rb_mu);
    g_rb_cur->next = NULL; if (g_rb_tail) g_rb_tail->next = g_rb_cur; else g_rb_head = g_rb_cur; g_rb_tail = g_rb_cur; g_rb_cur = NULL;
    atomic_store_explicit(&g_rb_has_work, 1, memory_order_release);
    if (g_rb_sleeping) pthread_cond_signal(&g_rb_work);
    pthread_mutex_unlock(&g_rb_mu);
}
static __attribute__((noinline)) rec_t *rec_put_slow(uint32_t op, uint32_t nobj);
static inline rec_t *rec_put(uint32_t op, uint32_t nobj) {
    rec_blk *b = g_rb_cur;
    if (__builtin_expect(b && b->n < g_rec_blk, 1)) { rec_t *r = &b->r[b->n++]; r->op = op; r->nobj = nobj; return r; }
    return rec_put_slow(op, nobj);
}
static __attribute__((noinline)) rec_t *rec_put_slow(uint32_t op, uint32_t nobj) {
    rec_blk *pub = (g_rb_cur && g_rb_cur->n >= rec_blk_n()) ? g_rb_cur : NULL;
    if (pub || !g_rb_cur) {
        (void)rec_blk_n();
        pthread_mutex_lock(&g_rb_mu);
        if (!g_rb_started) { pthread_t th; pr_rp_init(); pthread_attr_t at; if (!g_rx_ev) g_rx_ev = [g_dev newSharedEvent]; /* made before the thread: the replay reads it too (rec_gpu_busy) */ pthread_attr_init(&at); pthread_attr_setstacksize(&at, 1 << 20);
            if (pthread_create(&th, &at, rec_thread, NULL)) MDIE("deferred encoding: cannot start the encode thread"); pthread_attr_destroy(&at); g_rb_started = 1; }
        if (pub) {
            g_rb_re_idx = -1;
            pub->next = NULL; if (g_rb_tail) g_rb_tail->next = pub; else g_rb_head = pub; g_rb_tail = pub;
            atomic_store_explicit(&g_rb_has_work, 1, memory_order_release);
            if (g_rb_sleeping) pthread_cond_signal(&g_rb_work);
        }
        g_rb_cur = g_rb_free; if (g_rb_cur) { g_rb_free = g_rb_cur->next; g_rb_nfree--; }
        pthread_mutex_unlock(&g_rb_mu);
        if (!g_rb_cur) g_rb_cur = rec_blk_new();
        g_rb_cur->n = 0;
    }
    rec_t *r = &g_rb_cur->r[g_rb_cur->n++]; r->op = op; r->nobj = nobj; return r;
}
// Hand over what is recorded and wait until the encode thread has made every call. The drains, the blocked ones and their wall time are counted for the translation detail line
// (mtl_wait_stats; a clock is read only when the drain blocks); DM_NVN_WAITS=1's ledger counts them too, with the time of every drain
static _Atomic uint64_t g_drains, g_drains_blocked, g_drain_ns;
static void rec_drain_at(const char *site) {
    if (!g_rb_started) return;
    rec_publish();
    uint64_t w0 = ws_t0(), b0 = 0; int blocked = 0; wait_mark m = {0, 1};
    pthread_mutex_lock(&g_rb_mu);
    atomic_fetch_add(&g_rx_drain, 1); atomic_store_explicit(&g_rb_has_work, 1, memory_order_release); if (g_rb_sleeping) pthread_cond_signal(&g_rb_work);   // held commits go now (DM_NVN_SUB_MERGE)
    while (g_rb_head || g_rb_busy || atomic_load(&g_rx_held)) {
        if (!blocked) { b0 = now_ns(); wn_in(WN_DRAIN, 0); wait_mark_set(&m); }   // the 10 s line, once; the wait is as long as before
        blocked = 1;
        if (atomic_load(&g_rx_held)) { struct timespec ts = {0, 2000000}; pthread_cond_timedwait_relative_np(&g_rb_idle, &g_rb_mu, &ts); if (g_rb_sleeping) pthread_cond_signal(&g_rb_work); }   // a wake the encode thread missed is made again
        else wait_mark_sleep(&g_rb_idle, &g_rb_mu, &m);
        if ((g_rb_head || g_rb_busy || atomic_load(&g_rx_held)) && wait_mark_due(&m)) {
            static _Atomic int n; char rx[160]; rx_now(rx, sizeof rx); int blocks = 0; for (rec_blk *b = g_rb_head; b; b = b->next) blocks++;
            wait_say(&n, "the encode thread to drain", site, "%d blocks queued, %d submissions held, %s; fences completed %llu, submitted %llu", blocks, g_rx_npend, rx, (unsigned long long)atomic_load(&g_done), (unsigned long long)atomic_load(&g_fence));
        }
    }
    atomic_fetch_sub(&g_rx_drain, 1);
    if (blocked) wn_out(WN_DRAIN);
    pthread_mutex_unlock(&g_rb_mu);
    atomic_fetch_add_explicit(&g_drains, 1, memory_order_relaxed);
    if (blocked) { atomic_fetch_add_explicit(&g_drains_blocked, 1, memory_order_relaxed); atomic_fetch_add_explicit(&g_drain_ns, now_ns() - b0, memory_order_relaxed); }
    if (ws_on()) ws_put(WS_DRAIN, w0, blocked);
}
#define rec_drain() rec_drain_at(LOCK_SITE)
// Whether the GPU still has main work, as the replay sees it with the encode thread on (nvn_mtl.m cut_busy, DM_NVN_CUT_EVENT): a commit recorded and not yet on the queue (still in
// the records, or held by the encode thread), or one on the queue whose event the GPU has not written yet. The commit feedback the replay read before (g_seg_inflight) comes
// 0.08-1.2 ms after the GPU's end, where the event is written about 0.04 ms after it (see rx_busy); an upload batch on the queue counts as work too, as it does for rx_busy
static int rec_gpu_busy(void) {
    if (atomic_load_explicit(&g_rx_busy_hold, memory_order_relaxed)) return 1;
    if (atomic_load_explicit(&g_rx_made, memory_order_acquire) < g_rec_cmts) return 1;
    uint64_t s = atomic_load_explicit(&g_rx_seq_pub, memory_order_acquire);
    return s && g_rx_ev.signaledValue < s;
}
// The held submissions go to the queue at this point of what is recorded, and with them their notes (g_sub_cmt). A present of the game's own texture without a snapshot records it:
// its display command buffer goes to the queue straight from the present thread once the encode thread has noted the frame's last submission (sub_commit_wait). Held until the GPU ran
// out of work, that submission went with the next frame's first ones, the present thread waited for the GPU to go idle, and the display command buffer, which waits for all earlier work
// on the queue, followed part of the next frame. Upstream's present goes through the encode thread's queue, which sends the held ones there too
static void rec_flush_held(void) { if (rec_on() && g_rb_started) { rec_put(RO_FLUSH, 0); rec_publish(); } }
// A block of records from another thread than the submit thread (the present snapshot's copy): it goes in one piece behind every block published so far. Everything the game
// submitted before it presents is published by then (a submission publishes its records before it returns), so the block runs after the frame's work, and the presenting thread
// does not wait for the encode thread
static rec_blk *rec_own_begin(void) {
    pthread_mutex_lock(&g_rb_mu); rec_blk *b = g_rb_free; if (b) { g_rb_free = b->next; g_rb_nfree--; } pthread_mutex_unlock(&g_rb_mu);
    if (!b) b = rec_blk_new();
    b->n = 0; return b;
}
static rec_t *rec_own_put(rec_blk *b, uint32_t op, uint32_t nobj) { if (b->n >= rec_blk_n()) MDIE("deferred encoding: an own block is full"); rec_t *r = &b->r[b->n++]; r->op = op; r->nobj = nobj; memset(r->a, 0, sizeof r->a); return r; }
static void rec_own_push(rec_blk *b) {
    pthread_mutex_lock(&g_rb_mu);
    b->next = NULL; if (g_rb_tail) g_rb_tail->next = b; else g_rb_head = b; g_rb_tail = b;
    atomic_store_explicit(&g_rb_has_work, 1, memory_order_release);
    if (g_rb_sleeping) pthread_cond_signal(&g_rb_work);
    pthread_mutex_unlock(&g_rb_mu);
}
static __attribute__((noreturn)) void rec_missing(id o, SEL s) { MDIE("deferred encoding: %s has no stand-in for -%s (DM_NVN_ENC_THREAD=0 runs without it)", object_getClassName(o), sel_getName(s)); }

// Argument tables: every stand-in is made once and kept for good (rec_table), so the real table is passed without a retain
@interface DmRecTable : NSObject { @public id real; } @end
static inline void rec_table_op(uint32_t op, id t, uint64_t v, NSUInteger i) {
    uint64_t tp = (uint64_t)(uintptr_t)(__bridge void *)((DmRecTable *)t)->real;
    if (op == RO_T_ADDR && __builtin_expect(!g_pr_rp && g_pr <= 0, 1) && g_rb_cur && g_rb_cur->n > 0) {
        rec_t *prev = &g_rb_cur->r[g_rb_cur->n - 1];
        if (prev->op == RO_T_ADDR && prev->nobj == 0) {
            if (prev->a[0] == tp && i < 32 && prev->a[2] < 32) {
                uint64_t v0 = prev->a[1], i0 = prev->a[2];
                prev->op = RO_T_ADDR_BATCH;
                prev->a[1] = 2ull | (i0 << 4) | ((uint64_t)i << 9);
                prev->a[2] = v0; prev->a[3] = v;
                return;
            }
            if (prev->a[0] != tp) {
                prev->op = RO_T_ADDR2;
                prev->a[3] = tp; prev->a[4] = v; prev->a[5] = i;
                return;
            }
        }
        if (prev->op == RO_T_ADDR_BATCH && prev->a[0] == tp && i < 32) {
            unsigned cnt = (unsigned)(prev->a[1] & 0xf);
            if (cnt < 12) {
                prev->a[1] = (prev->a[1] & ~0xfull) | (uint64_t)(cnt + 1) | ((uint64_t)i << (4 + 5 * cnt));
                prev->a[2 + cnt] = v;
                return;
            }
        }
    } else if ((op == RO_T_TEX || op == RO_T_SAMP) && i < 128 && __builtin_expect(!g_pr_rp && g_pr <= 0, 1) && g_rb_cur && g_rb_cur->n > 0) {
        uint32_t bop = (op == RO_T_TEX) ? RO_T_TEX_BATCH : RO_T_SAMP_BATCH;
        rec_t *prev = &g_rb_cur->r[g_rb_cur->n - 1];
        if (prev->op == op && prev->a[0] == tp && prev->a[2] < 128) {
            uint64_t v0 = prev->a[1], i0 = prev->a[2];
            prev->op = bop;
            prev->a[1] = 2ull | (i0 << 4) | ((uint64_t)i << 11);
            prev->a[2] = v0; prev->a[3] = v;
            return;
        }
        if (prev->op == bop && prev->a[0] == tp) {
            unsigned cnt = (unsigned)(prev->a[1] & 0xf);
            if (cnt < 8) {
                prev->a[1] = (prev->a[1] & ~0xfull) | (uint64_t)(cnt + 1) | ((uint64_t)i << (4 + 7 * cnt));
                prev->a[2 + cnt] = v;
                return;
            }
        }
    }
    rec_t *r = rec_put(op, 0); r->a[0] = tp; r->a[1] = v; r->a[2] = i;
    if (__builtin_expect(g_pr_rp > 0, 0) && op == RO_T_ADDR) r->a[3] = pr_addr_id(v); }   // DM_NVN_PASS_REPEAT: the address's identity (L2)
@implementation DmRecTable
- (void)setAddress:(uint64_t)gpu atIndex:(NSUInteger)i { rec_table_op(RO_T_ADDR, self, gpu, i); }
- (void)setTexture:(MTLResourceID)t atIndex:(NSUInteger)i { rec_table_op(RO_T_TEX, self, t._impl, i); }
- (void)setSamplerState:(MTLResourceID)t atIndex:(NSUInteger)i { rec_table_op(RO_T_SAMP, self, t._impl, i); }
- (id)forwardingTargetForSelector:(SEL)s { rec_missing(self, s); }
@end
static inline id rec_table_real(id t) { return [t isKindOfClass:[DmRecTable class]] ? ((DmRecTable *)t)->real : t; }

@interface DmRecEnc : NSObject @end
static DmRecEnc *g_rec_enc_pool[8];
static unsigned g_rec_enc_next;
static __unsafe_unretained id g_rec_enc_cur;
static __unsafe_unretained id g_rec_cb_cur;
static inline id rec_enc_take(void) {
    unsigned i = g_rec_enc_next++ & 7u;
    if (__builtin_expect(!g_rec_enc_pool[i], 0)) g_rec_enc_pool[i] = [DmRecEnc new];
    g_rec_enc_cur = g_rec_enc_pool[i];
    return g_rec_enc_cur;
}
static inline void rec_end_fast(void) { g_rec_enc_cur = nil; g_rb_re_idx = -1; rec_t *r = rec_put(RO_END, 0); if (__builtin_expect(g_pr_rp > 0, 0)) pr_rp_end(r); }
@implementation DmRecEnc
- (BOOL)conformsToProtocol:(Protocol *)p { return p == @protocol(MTL4CommandEncoder) || p == @protocol(MTL4RenderCommandEncoder) || p == @protocol(MTL4ComputeCommandEncoder) || [super conformsToProtocol:p]; }
- (id)forwardingTargetForSelector:(SEL)s { rec_missing(self, s); }
- (void)endEncoding { if (g_rec_enc_cur == self) g_rec_enc_cur = nil; g_rb_re_idx = -1; rec_t *r = rec_put(RO_END, 0); if (__builtin_expect(g_pr_rp > 0, 0)) pr_rp_end(r); }   // DM_NVN_PASS_REPEAT: the replay thread's time in a render pass
- (void)barrierAfterQueueStages:(MTLStages)a beforeStages:(MTLStages)b visibilityOptions:(MTL4VisibilityOptions)v { rec_t *r = rec_put(RO_BAR_QUEUE, 0); r->a[0] = a; r->a[1] = b; r->a[2] = v; }
- (void)barrierAfterStages:(MTLStages)a beforeQueueStages:(MTLStages)b visibilityOptions:(MTL4VisibilityOptions)v { rec_t *r = rec_put(RO_BAR_AFTER_STAGES, 0); r->a[0] = a; r->a[1] = b; r->a[2] = v; }
- (void)barrierAfterEncoderStages:(MTLStages)a beforeEncoderStages:(MTLStages)b visibilityOptions:(MTL4VisibilityOptions)v { rec_t *r = rec_put(RO_BAR_ENCODER, 0); r->a[0] = a; r->a[1] = b; r->a[2] = v; }
// Render
- (void)setArgumentTable:(id)t atStages:(MTLRenderStages)s { id x = rec_table_real(t); int keep = x != t; rec_t *r = rec_put(RO_R_TABLE, !keep); r->a[0] = keep ? (uint64_t)(uintptr_t)(__bridge void *)x : rec_obj(x); r->a[1] = s; }
- (void)setRenderPipelineState:(id)p { rec_t *r = rec_put(RO_R_PSO, 1); r->a[0] = rec_obj(p); }
- (void)setDepthStencilState:(id)s { rec_t *r = rec_put(RO_R_DSS, 1); r->a[0] = rec_obj(s); }
- (void)setViewport:(MTLViewport)v { rec_t *r = rec_put(RO_R_VIEWPORT, 0); memcpy(r->a, &v, sizeof v); }
- (void)setScissorRect:(MTLScissorRect)s {
    if (__builtin_expect(!g_pr_rp && g_pr <= 0, 1) && g_rb_cur && g_rb_cur->n > 0) {
        rec_t *prev = &g_rb_cur->r[g_rb_cur->n - 1];
        if (prev->op == RO_R_VIEWPORT && prev->nobj == 0) { prev->op = RO_R_VP_SC; memcpy(&prev->a[6], &s, sizeof s); return; }
    }
    rec_t *r = rec_put(RO_R_SCISSOR, 0); memcpy(r->a, &s, sizeof s);
}
- (void)setCullMode:(MTLCullMode)m { rec_put(RO_R_CULL, 0)->a[0] = m; }
- (void)setFrontFacingWinding:(MTLWinding)w { rec_put(RO_R_WINDING, 0)->a[0] = w; }
- (void)setTriangleFillMode:(MTLTriangleFillMode)m { rec_put(RO_R_FILL, 0)->a[0] = m; }
- (void)setDepthBias:(float)u slopeScale:(float)s clamp:(float)c { rec_t *r = rec_put(RO_R_BIAS, 0); r->a[0] = rec_f(u); r->a[1] = rec_f(s); r->a[2] = rec_f(c); }
- (void)setDepthClipMode:(MTLDepthClipMode)m { rec_put(RO_R_CLIP, 0)->a[0] = m; }
- (void)setDepthTestMinBound:(float)lo maxBound:(float)hi { rec_t *r = rec_put(RO_R_DBND, 0); r->a[0] = rec_f(lo); r->a[1] = rec_f(hi); }
- (void)setStencilReferenceValue:(uint32_t)v { rec_t *r = rec_put(RO_R_SREF, 0); r->a[0] = r->a[1] = v; }
- (void)setStencilFrontReferenceValue:(uint32_t)f backReferenceValue:(uint32_t)b { rec_t *r = rec_put(RO_R_SREF, 0); r->a[0] = f; r->a[1] = b; }
- (void)setBlendColorRed:(float)r_ green:(float)g blue:(float)b alpha:(float)a { rec_t *r = rec_put(RO_R_BLEND, 0); r->a[0] = rec_f(r_); r->a[1] = rec_f(g); r->a[2] = rec_f(b); r->a[3] = rec_f(a); }
- (void)setVisibilityResultMode:(MTLVisibilityResultMode)m offset:(NSUInteger)o { rec_t *r = rec_put(RO_R_VIS, 0); r->a[0] = m; r->a[1] = o; }
- (void)setVertexAmplificationCount:(NSUInteger)n viewMappings:(const MTLVertexAmplificationViewMapping *)m { rec_t *r = rec_put(RO_R_AMP, 0); r->a[0] = n; r->a[1] = n && m ? m[0].viewportArrayIndexOffset : 0; r->a[2] = n && m ? m[0].renderTargetArrayIndexOffset : 0; }
- (void)setColorAttachmentMap:(MTLLogicalToPhysicalColorAttachmentMap *)m { rec_put(RO_R_CMAP, 0)->a[0] = (uint64_t)(uintptr_t)(__bridge void *)m; }
- (void)drawPrimitives:(MTLPrimitiveType)p vertexStart:(NSUInteger)v vertexCount:(NSUInteger)n { rec_t *r = rec_put(RO_R_DRAW, 0); r->a[0] = p; r->a[1] = v; r->a[2] = n; }
- (void)drawPrimitives:(MTLPrimitiveType)p vertexStart:(NSUInteger)v vertexCount:(NSUInteger)n instanceCount:(NSUInteger)i baseInstance:(NSUInteger)b {
    rec_t *r = rec_put(RO_R_DRAW_INST, 0); r->a[0] = p; r->a[1] = v; r->a[2] = n; r->a[3] = i; r->a[4] = b; }
- (void)drawPrimitives:(MTLPrimitiveType)p indirectBuffer:(uint64_t)g { rec_t *r = rec_put(RO_R_DRAW_IND, 0); r->a[0] = p; r->a[1] = g; if (__builtin_expect(g_pr_rp > 0, 0)) r->a[13] = pr_addr_id(g); }
- (void)drawIndexedPrimitives:(MTLPrimitiveType)p indexCount:(NSUInteger)n indexType:(MTLIndexType)t indexBuffer:(uint64_t)g indexBufferLength:(NSUInteger)len instanceCount:(NSUInteger)i baseVertex:(NSInteger)bv baseInstance:(NSUInteger)bi {
    if (__builtin_expect(!g_pr_rp && g_pr <= 0, 1) && g_rb_cur && g_rb_cur->n > 0) {
        rec_t *prev = &g_rb_cur->r[g_rb_cur->n - 1];
        if (prev->op == RO_T_ADDR && prev->nobj == 0) {
            prev->op = RO_R_DRAW_IDX_ADDR;
            prev->a[3] = p; prev->a[4] = n; prev->a[5] = t; prev->a[6] = g; prev->a[7] = len; prev->a[8] = i; prev->a[9] = (uint64_t)bv; prev->a[10] = bi;
            return;
        }
        if (prev->op == RO_R_PSO && prev->nobj == 0) {
            prev->op = RO_R_DRAW_IDX_PSO;
            prev->a[1] = p; prev->a[2] = n; prev->a[3] = t; prev->a[4] = g; prev->a[5] = len; prev->a[6] = i; prev->a[7] = (uint64_t)bv; prev->a[8] = bi;
            return;
        }
    }
    rec_t *r = rec_put(RO_R_DRAW_IDX, 0); r->a[0] = p; r->a[1] = n; r->a[2] = t; r->a[3] = g; r->a[4] = len; r->a[5] = i; r->a[6] = (uint64_t)bv; r->a[7] = bi; if (__builtin_expect(g_pr_rp > 0, 0)) r->a[13] = pr_addr_id(g); }
- (void)drawIndexedPrimitives:(MTLPrimitiveType)p indexType:(MTLIndexType)t indexBuffer:(uint64_t)g indexBufferLength:(NSUInteger)len indirectBuffer:(uint64_t)ind {
    rec_t *r = rec_put(RO_R_DRAW_IDX_IND, 0); r->a[0] = p; r->a[1] = t; r->a[2] = g; r->a[3] = len; r->a[4] = ind; if (__builtin_expect(g_pr_rp > 0, 0)) { r->a[13] = pr_addr_id(g); r->a[14] = pr_addr_id(ind); } }
- (void)drawMeshThreadgroups:(MTLSize)g threadsPerObjectThreadgroup:(MTLSize)o threadsPerMeshThreadgroup:(MTLSize)m { rec_t *r = rec_put(RO_R_MESH, 0); r->a[0] = g.width; r->a[1] = m.width; r->a[2] = o.width; }
- (void)drawMeshThreadgroupsWithIndirectBuffer:(MTLGPUAddress)ib threadsPerObjectThreadgroup:(MTLSize)o threadsPerMeshThreadgroup:(MTLSize)m { rec_t *r = rec_put(RO_R_MESH_IND, 0); r->a[0] = ib; r->a[1] = m.width; r->a[2] = o.width; if (__builtin_expect(g_pr_rp > 0, 0)) r->a[13] = pr_addr_id(ib); }
- (void)executeCommandsInBuffer:(id<MTLIndirectCommandBuffer>)icb indirectBuffer:(MTLGPUAddress)g { rec_t *r = rec_put(RO_R_EXEC_ICB, 1); r->a[0] = rec_obj(icb); r->a[1] = g; if (__builtin_expect(g_pr_rp > 0, 0)) r->a[13] = pr_addr_id(g); }
- (void)setColorStoreAction:(MTLStoreAction)a atIndex:(NSUInteger)i { rec_t *r = rec_put(RO_R_STORE_C, 0); r->a[0] = a; r->a[1] = i; }
- (void)setDepthStoreAction:(MTLStoreAction)a { rec_put(RO_R_STORE_D, 0)->a[0] = a; }
- (void)setStencilStoreAction:(MTLStoreAction)a { rec_put(RO_R_STORE_S, 0)->a[0] = a; }
// Compute and copies (Metal 4 copies are on the compute encoder)
- (void)setArgumentTable:(id)t { id x = rec_table_real(t); int keep = x != t; rec_t *r = rec_put(RO_C_TABLE, !keep); r->a[0] = keep ? (uint64_t)(uintptr_t)(__bridge void *)x : rec_obj(x); }
- (void)setComputePipelineState:(id)p { rec_t *r = rec_put(RO_C_PSO, 1); r->a[0] = rec_obj(p); }
- (void)dispatchThreadgroups:(MTLSize)n threadsPerThreadgroup:(MTLSize)t { rec_t *r = rec_put(RO_C_DISPATCH, 0); r->a[0] = n.width; r->a[1] = n.height; r->a[2] = n.depth; r->a[3] = t.width; r->a[4] = t.height; r->a[5] = t.depth; }
- (void)dispatchThreadgroupsWithIndirectBuffer:(uint64_t)g threadsPerThreadgroup:(MTLSize)t { rec_t *r = rec_put(RO_C_DISPATCH_IND, 0); r->a[0] = g; r->a[1] = t.width; r->a[2] = t.height; r->a[3] = t.depth; }
- (void)copyFromBuffer:(id)s sourceOffset:(NSUInteger)so toBuffer:(id)d destinationOffset:(NSUInteger)doff size:(NSUInteger)n {
    rec_t *r = rec_put(RO_C_COPY_BB, 2); r->a[0] = rec_obj(s); r->a[1] = rec_obj(d); r->a[2] = so; r->a[3] = doff; r->a[4] = n; }
- (void)copyFromBuffer:(id)s sourceOffset:(NSUInteger)so sourceBytesPerRow:(NSUInteger)row sourceBytesPerImage:(NSUInteger)img sourceSize:(MTLSize)z toTexture:(id)d destinationSlice:(NSUInteger)sl destinationLevel:(NSUInteger)lv destinationOrigin:(MTLOrigin)o {
    rec_t *r = rec_put(RO_C_COPY_BT, 2); r->a[0] = rec_obj(s); r->a[1] = rec_obj(d); r->a[2] = so; r->a[3] = row; r->a[4] = img; r->a[5] = z.width; r->a[6] = z.height; r->a[7] = z.depth;
    r->a[8] = sl; r->a[9] = lv; r->a[10] = o.x; r->a[11] = o.y; r->a[12] = o.z; }
// The two copies with blit options move one plane of a combined depth / stencil texture through a buffer (the depth plane copy, nvn_mtl.m enc_b_copy_*_opt); without their stand-ins
// the encode thread stopped there (t_unwritten_store with DM_NVN_ENC_THREAD=1, the iOS default)
- (void)copyFromBuffer:(id)s sourceOffset:(NSUInteger)so sourceBytesPerRow:(NSUInteger)row sourceBytesPerImage:(NSUInteger)img sourceSize:(MTLSize)z toTexture:(id)d destinationSlice:(NSUInteger)sl destinationLevel:(NSUInteger)lv destinationOrigin:(MTLOrigin)o options:(MTLBlitOption)opt {
    rec_t *r = rec_put(RO_C_COPY_BT_OPT, 2); r->a[0] = rec_obj(s); r->a[1] = rec_obj(d); r->a[2] = so; r->a[3] = row; r->a[4] = img; r->a[5] = z.width; r->a[6] = z.height; r->a[7] = z.depth;
    r->a[8] = sl; r->a[9] = lv; r->a[10] = o.x; r->a[11] = o.y; r->a[12] = o.z; r->a[13] = opt; }
- (void)copyFromTexture:(id)s sourceSlice:(NSUInteger)sl sourceLevel:(NSUInteger)lv sourceOrigin:(MTLOrigin)o sourceSize:(MTLSize)z toBuffer:(id)d destinationOffset:(NSUInteger)doff destinationBytesPerRow:(NSUInteger)row destinationBytesPerImage:(NSUInteger)img {
    rec_t *r = rec_put(RO_C_COPY_TB, 2); r->a[0] = rec_obj(s); r->a[1] = rec_obj(d); r->a[2] = sl; r->a[3] = lv; r->a[4] = o.x; r->a[5] = o.y; r->a[6] = o.z; r->a[7] = z.width; r->a[8] = z.height; r->a[9] = z.depth;
    r->a[10] = doff; r->a[11] = row; r->a[12] = img; }
- (void)copyFromTexture:(id)s sourceSlice:(NSUInteger)sl sourceLevel:(NSUInteger)lv sourceOrigin:(MTLOrigin)o sourceSize:(MTLSize)z toBuffer:(id)d destinationOffset:(NSUInteger)doff destinationBytesPerRow:(NSUInteger)row destinationBytesPerImage:(NSUInteger)img options:(MTLBlitOption)opt {
    rec_t *r = rec_put(RO_C_COPY_TB_OPT, 2); r->a[0] = rec_obj(s); r->a[1] = rec_obj(d); r->a[2] = sl; r->a[3] = lv; r->a[4] = o.x; r->a[5] = o.y; r->a[6] = o.z; r->a[7] = z.width; r->a[8] = z.height; r->a[9] = z.depth;
    r->a[10] = doff; r->a[11] = row; r->a[12] = img; r->a[13] = opt; }
- (void)copyFromTexture:(id)s sourceSlice:(NSUInteger)sl sourceLevel:(NSUInteger)lv sourceOrigin:(MTLOrigin)o sourceSize:(MTLSize)z toTexture:(id)d destinationSlice:(NSUInteger)dsl destinationLevel:(NSUInteger)dlv destinationOrigin:(MTLOrigin)dorg {
    rec_t *r = rec_put(RO_C_COPY_TT, 2); r->a[0] = rec_obj(s); r->a[1] = rec_obj(d); r->a[2] = sl; r->a[3] = lv; r->a[4] = o.x; r->a[5] = o.y; r->a[6] = o.z; r->a[7] = z.width; r->a[8] = z.height; r->a[9] = z.depth;
    r->a[10] = dsl; r->a[11] = dlv; r->a[12] = dorg.x; r->a[13] = dorg.y; r->a[14] = dorg.z; }
- (void)fillBuffer:(id)b range:(NSRange)rg value:(uint8_t)v { rec_t *r = rec_put(RO_C_FILL, 1); r->a[0] = rec_obj(b); r->a[1] = rg.location; r->a[2] = rg.length; r->a[3] = v; }
// Diagnostics: encoder labels (DM_NVN_ENC_LABEL) and timestamps into a counter heap (DM_NVN_GPUPROF); the render form names a stage, the compute form none
- (void)setLabel:(NSString *)l { rec_put(RO_LABEL, 1)->a[0] = rec_obj(l); }
- (void)writeTimestampWithGranularity:(MTL4TimestampGranularity)g afterStage:(MTLRenderStages)st intoHeap:(id)h atIndex:(NSUInteger)i { rec_t *r = rec_put(RO_R_TS, 1); r->a[0] = rec_obj(h); r->a[1] = g; r->a[2] = st; r->a[3] = i; }
- (void)writeTimestampWithGranularity:(MTL4TimestampGranularity)g intoHeap:(id)h atIndex:(NSUInteger)i { rec_t *r = rec_put(RO_C_TS, 1); r->a[0] = rec_obj(h); r->a[1] = g; r->a[2] = i; }
@end

@interface DmRecCB : NSObject @end
@implementation DmRecCB
- (id)forwardingTargetForSelector:(SEL)s { rec_missing(self, s); }
- (void)beginCommandBufferWithAllocator:(id)a { rec_put(RO_CB_BEGIN, 1)->a[0] = rec_obj(a); }
- (void)endCommandBuffer { rec_put(RO_CB_END, 0); }
- (id)renderCommandEncoderWithDescriptor:(MTL4RenderPassDescriptor *)d { rec_t *r = rec_put(RO_RE_BEGIN, 1); r->a[0] = rec_obj([d copy]); r->a[1] = 0; if (__builtin_expect(g_pr_rp > 0, 0)) pr_rp_begin(); return rec_enc_take(); }   // copied: the replay may reuse or change the descriptor afterwards
- (id)computeCommandEncoder { rec_put(RO_CE_BEGIN, 0); return rec_enc_take(); }
@end

// Render pass begin fast path on the current recorded command buffer.
// When transfer == 1, caller hands ownership of a pooled MTL4RenderPassDescriptor directly to RO_RE_BEGIN (zero [d copy]),
// and the encode thread returns it via rp_desc_put() immediately after renderCommandEncoderWithDescriptor:.
static inline id rec_begin_rp_pooled(id cb, MTL4RenderPassDescriptor *d, int transfer) {
    if (__builtin_expect(rec_on() && g_rec_cb_cur && cb == g_rec_cb_cur, 1)) {
        rec_t *r = rec_put(RO_RE_BEGIN, 1);
        g_rb_re_idx = g_rb_cur ? g_rb_cur->n - 1 : -1;
        r->a[0] = rec_obj(transfer ? d : [d copy]);
        r->a[1] = (uint64_t)(transfer != 0);
        if (__builtin_expect(g_pr_rp > 0, 0)) pr_rp_begin();
        return rec_enc_take();
    }
    return [(id<MTL4CommandBuffer>)cb renderCommandEncoderWithDescriptor:d];
}
// Patch the open render pass's descriptor in-place (if RO_RE_BEGIN is still un-published in g_rb_cur) and emit RO_R_RESOLVE_C.
// Returns 1 if resolveTexture is attached on the pass (either already attached at rp_begin_ex_ or patched here), 0 if RO_RE_BEGIN was already published without it.
static inline int rec_r_resolve_c(NSUInteger slot, id<MTLTexture> dst, NSUInteger level, NSUInteger slice, MTLStoreAction sa, int already_attached) {
    if (!already_attached) {
        if (!rec_on() || !g_rb_cur || g_rb_re_idx < 0 || g_rb_re_idx >= g_rb_cur->n || g_rb_cur->r[g_rb_re_idx].op != RO_RE_BEGIN) return 0;
        MTL4RenderPassDescriptor *pd = (MTL4RenderPassDescriptor *)rec_id(g_rb_cur->r[g_rb_re_idx].a[0]);
        if (!pd) return 0;
        MTLRenderPassColorAttachmentDescriptor *ca = pd.colorAttachments[slot];
        ca.resolveTexture = dst; ca.resolveLevel = level; ca.resolveSlice = slice;
    }
    if (rec_on()) {
        rec_t *r = rec_put(RO_R_RESOLVE_C, 1);
        r->a[0] = rec_obj(dst); r->a[1] = slot; r->a[2] = level; r->a[3] = slice; r->a[4] = sa;
    }
    return 1;
}
static inline id rec_begin_rp_owned(id cb, MTL4RenderPassDescriptor *d) {
    return rec_begin_rp_pooled(cb, d, 0);
}

// The replay's entry points
static id rec_cb_new(void) { if (!rec_on()) { g_rec_cb_cur = nil; return [g_dev newCommandBuffer]; } rec_put(RO_CB_NEW, 0); id cb = [DmRecCB new]; g_rec_cb_cur = cb; return cb; }
// Work a framework encodes itself (MetalFX's scalers) needs the real command buffer: on the encoding thread, in order with the recorded encoders
static void rec_cb_block(id cb, void (^block)(id<MTL4CommandBuffer>)) {
    if ([cb isKindOfClass:[DmRecCB class]]) rec_put(RO_CB_BLOCK, 1)->a[0] = rec_obj([block copy]);
    else block(cb);
}
static id rec_table_d(id t, MTL4ArgumentTableDescriptor *d) { if (!t) return t; rx_tab_register(t, d); if (!rec_on()) return t; DmRecTable *s = [DmRecTable new]; s->real = t; return s; }
static id rec_table(id t) { return rec_table_d(t, nil); }
// The replay's main command buffer: committed once the uniform shadows queued so far are made (ubc_wait). end: the submission ends with this command buffer (the encode thread may hold
// it and commit it with the next ones: held submissions)
static void rec_commit(id cb, DmCommitFB *fb, int end) {
    if (cb == g_rec_cb_cur) g_rec_cb_cur = nil;
    if ([cb isKindOfClass:[DmRecCB class]]) { g_rec_cmts++; rec_t *r = rec_put(RO_COMMIT, 1); r->a[0] = rec_obj(fb); r->a[2] = ubc_head(); r->a[5] = (uint64_t)end; r->a[6] = res_seq_now(); return; }
    ubc_wait(ubc_head());
    id<MTL4CommandBuffer> buffers[] = {cb}; MTL4CommitOptions *o = commit_opts(fb);
    Q4_COMMIT_TIMED("rec_commit (a main command buffer, no encode thread)", if (o) [g_q4 commit:buffers count:1 options:o]; else [g_q4 commit:buffers count:1]);
}
// An upload batch: its place in the queue is after what is recorded so far (it reads no uniform shadow)
static void rec_commit_upload(id cb, MTL4CommitOptions *o) {
    if (rec_on() && g_rb_started) { rec_t *r = rec_put(RO_COMMIT_REAL, 2); r->a[0] = rec_obj(o); r->a[1] = rec_obj(cb); r->a[2] = res_seq_now(); return; }
    id<MTL4CommandBuffer> buffers[] = {cb};
    Q4_COMMIT_TIMED("rec_commit_upload (an upload batch, no encode thread)", if (o) [g_q4 commit:buffers count:1 options:o]; else [g_q4 commit:buffers count:1]);
}
static void rec_commit_upload_fb(id cb, DmCommitFB *fb) {
    if (rec_on() && g_rb_started) { rec_t *r = rec_put(RO_COMMIT_UPLOAD_FB, 2); r->a[0] = rec_obj(fb); r->a[1] = rec_obj(cb); r->a[2] = res_seq_now(); return; }
    id<MTL4CommandBuffer> buffers[] = {cb}; MTL4CommitOptions *o = commit_opts(fb);
    Q4_COMMIT_TIMED("rec_commit_upload (an upload batch, no encode thread)", if (o) [g_q4 commit:buffers count:1 options:o]; else [g_q4 commit:buffers count:1]);
}
// A queue operation (a sparse texture's mapping update, nvn_mtl.m sparse_*): on the encoding thread in its place among the recorded commits, so it reaches the queue before the upload batch
// committed after it and after the command buffers committed before it
static void rec_queue_block(void (^block)(void)) { if (rec_on() && g_rb_started) { rec_t *r = rec_put(RO_Q_BLOCK, 1); r->a[0] = rec_obj([block copy]); r->a[1] = res_seq_now(); } else block(); }
static void rec_signal(id ev, uint64_t v) { if (rec_on() && g_rb_started) { rec_t *r = rec_put(RO_SIGNAL, 1); r->a[0] = rec_obj(ev); r->a[1] = v; } else [g_q4 signalEvent:ev value:v]; }
