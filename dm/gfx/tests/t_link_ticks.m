// The acquire's waits on the display link, counted in its own ticks (mtl_link_wait_ticks) or in the game's 60 Hz vsyncs (mtl_link_wait_tick): a 120 Hz link takes two of its
// ticks per vsync, so present_interval display at DM_PRESENT_HZ=120 needs the first to reach one frame per tick. The real acquire also covers fractional rates and the game/step
// pacing branches. A controlled clock and timed wait deliver one tick per wake: a sleeping ticker can miss the acquire's real deadline on a busy CI runner
#import <Foundation/Foundation.h>
#include <pthread.h>
#include <time.h>
#include <errno.h>
#include <spawn.h>
#include <sys/wait.h>
static uint64_t test_now = 10000000000ull;
static unsigned test_waits, test_spurious;
static int test_silent;
static int test_clock_gettime(clockid_t clock, struct timespec *t) {
    (void)clock;
    *t = (struct timespec){.tv_sec = test_now / 1000000000ull, .tv_nsec = test_now % 1000000000ull};
    return 0;
}
static int test_pthread_cond_timedwait(pthread_cond_t *, pthread_mutex_t *, const struct timespec *);
#define clock_gettime test_clock_gettime
#define pthread_cond_timedwait test_pthread_cond_timedwait
#define nvn_game_fps nvn_game_fps_mtl_default
#include "../nvn/nvn_mtl.m"
#undef nvn_game_fps
#undef pthread_cond_timedwait
#undef clock_gettime
#define g_ft g_ft_hle
#undef DM_GAME_FPS_MAX
static int test_fps_max = 120;
#define DM_GAME_FPS_MAX test_fps_max
#include "../nvn/hle_nvn.c"
#undef g_ft
int test_screen_hz, test_capable_hz, test_low_power;   // t_link_ticks_screen.c: the screen's current / native rate (0 = not known) and Low Power Mode
static void *test_layer;   // a window only while the 40 fps screen check runs (fps40_refused); the acquires below run without one
void *front_metal_layer(void) { return test_layer; }
module_t *module_of(const void *p) { (void)p; return NULL; }
module_t *g_mod; int g_nmod;
void svc_thread_dump(void) {}
uint64_t now_ns(void) { return test_now; }
static int checks, failed;
#define CHECK(c, label) do { checks++; if (!(c)) { failed++; fprintf(stderr, "FAIL: %s\n", label); } } while (0)
// Only the OS wait is replaced: the production wait loop, timeout calculation,
// tick history and acquire conversion all run. No other thread advances time.
static int test_pthread_cond_timedwait(pthread_cond_t *cond, pthread_mutex_t *mutex, const struct timespec *deadline) {
    if (cond != &g_link_cv || mutex != &g_link_mu) { fprintf(stderr, "unexpected timed wait\n"); abort(); }
    test_waits++;
    if (test_spurious) { test_spurious--; return 0; }
    uint64_t end = (uint64_t)deadline->tv_sec * 1000000000ull + deadline->tv_nsec;
    if (test_silent || test_now + 2000000ull >= end) { test_now = end; return ETIMEDOUT; }
    test_now += 2000000ull; g_link_tick_n++;
    return 0;
}
// Ticks per wait over 50 waits of the given kind (frames that take no time: each wait is the whole frame)
static double per_wait(int own, int n) {
    uint64_t t0 = g_link_tick_n;
    for (int i = 0; i < 50; i++) own ? mtl_link_wait_ticks(n, 100000000ull) : mtl_link_wait_tick(n, 100000000ull);
    return (g_link_tick_n - t0) / 50.0;
}
// Exercise the real acquire so the conversion from the requested frame rate to link ticks is covered too.
static double per_acquire(int hz, int display, int interval) {
    nvn_present_config(hz, display);
    win_t win = {.interval = interval}; int idx;
    uint64_t t0 = g_link_tick_n;
    for (int i = 0; i < 60; i++) h_nvnWindowAcquireTexture((NVNwindow *)&win, NULL, &idx);
    return (g_link_tick_n - t0) / 60.0;
}
static void acquire_ticks(int hz, int display, int interval, double want, const char *label) {
    double got = per_acquire(hz, display, interval);
    printf("%s: %.2f ticks per acquire (expected %.2f)\n", label, got, want);
    CHECK(got == want, label);
}
static void acquire_lateness(void) {
    char *rows = NULL;
    size_t size = 0;
    FILE *tsv = open_memstream(&rows, &size);
    CHECK(tsv != NULL, "open a capture for the acquire timing rows");
    if (!tsv) return;
    g_tsv = tsv;
    g_link_mode = 1;
    nvn_present_config(60, 0);
    win_t win = {.interval = 1, .ntex = 1}; int idx;
    // The test wait delivers each link tick 2 ms after entering the acquire.
    win.avail[0] = test_now + 3000000ull;
    h_nvnWindowAcquireTexture((NVNwindow *)&win, NULL, &idx);
    win.avail[0] = test_now + 750000ull;
    h_nvnWindowAcquireTexture((NVNwindow *)&win, NULL, &idx);
    g_tsv = NULL;
    const char *line_end = fclose(tsv) == 0 && rows ? strchr(rows, '\n') : NULL;
    const char early[] = "0\t@late_ms\t0.000\n";
    CHECK(line_end && !strncmp(rows, early, sizeof early - 1), "a link wake 1 ms before the slot logs zero lateness");
    CHECK(line_end && !strcmp(line_end + 1, "0\t@late_ms\t1.250\n"), "a link wake 1.25 ms after the slot logs 1.250 ms");
    free(rows);
}
// The deferred acquire (DM_NVN_ACQ_DEFER; upstream c17a54984's cases, hand-ported, plus NX 18's arming, caps and frame step): once the game has waited on an acquire's sync on the CPU,
// an acquire with a sync returns at once and the display link's wait is the first nvnSyncWait's on it, or the window's next acquire's when none came; a null sync keeps the
// acquire's own wait; a frame cap is read when the wait runs. Ticks are counted per wait: one wait per frame in every case
static uint64_t ticks_since(uint64_t t0) { return g_link_tick_n - t0; }
static void deferred_acquire(void) {
    g_link_mode = 1; nvn_present_config(60, 0);
    win_t win = {.interval = 2, .ntex = 2}; NVNsync s; h_nvnSyncInitialize(&s, NULL); int idx = -1;
    mtl_link_wait_ticks(1, 100000000ull);   // a tick wait now, so the next acquire's ticks count from here
    uint64_t t0 = g_link_tick_n; unsigned w0;
    CHECK(!g_acq_armed, "deferral not armed before the game waits on an acquire's sync");
    h_nvnWindowAcquireTexture((NVNwindow *)&win, &s, &idx);
    CHECK(ticks_since(t0) == 2 && ((sync_t *)&s)->fenced != 4, "not armed: the acquire takes its two ticks at interval 2 itself, as before");
    CHECK(h_nvnSyncWait(&s, 0) == NVN_SYNC_WAIT_RESULT_ALREADY_SIGNALED && !g_acq_armed, "a poll (timeout 0) on the acquire's sync does not arm it");
    sync_t other = {MAGIC('S', 'Y', 'N', 'C'), 2, 0}; h_nvnSyncWait((NVNsync *)&other, UINT64_MAX);
    CHECK(!g_acq_armed, "a CPU wait on another sync does not arm it");
    h_nvnSyncWait(&s, UINT64_MAX);
    CHECK(g_acq_armed, "a CPU wait with a timeout on the acquire's sync arms it");
    t0 = g_link_tick_n; w0 = test_waits;
    CHECK(h_nvnWindowAcquireTexture((NVNwindow *)&win, &s, &idx) == NVN_WINDOW_ACQUIRE_TEXTURE_RESULT_SUCCESS && ticks_since(t0) == 0 && test_waits == w0, "armed: the acquire returns at once (no tick, no wait)");
    CHECK(((sync_t *)&s)->fenced == 4 && win.pending_acq, "and its sync holds the deferred wait (fenced 4), as does the window");
    CHECK(h_nvnSyncWait(&s, UINT64_MAX) == NVN_SYNC_WAIT_RESULT_CONDITION_SATISFIED && ticks_since(t0) == 2, "the game's nvnSyncWait takes the two ticks of interval 2");
    t0 = g_link_tick_n; w0 = test_waits;
    CHECK(h_nvnSyncWait(&s, 0) == NVN_SYNC_WAIT_RESULT_ALREADY_SIGNALED && ticks_since(t0) == 0 && test_waits == w0, "a second wait is signalled at once");
    t0 = g_link_tick_n;
    h_nvnWindowAcquireTexture((NVNwindow *)&win, &s, &idx);
    CHECK(ticks_since(t0) == 0, "the next acquire finds the wait taken: nothing to run");
    g_link_tick_n += 2; w0 = test_waits;
    CHECK(h_nvnSyncWait(&s, UINT64_MAX) == NVN_SYNC_WAIT_RESULT_ALREADY_SIGNALED && test_waits == w0, "ticks already passed: the wait blocks on nothing");
    // A game that waits on the sync only on the GPU (or not at all): the window's next acquire takes the wait, so each frame still waits once
    t0 = g_link_tick_n; uint64_t dr = g_acq_drained;
    h_nvnWindowAcquireTexture((NVNwindow *)&win, &s, &idx);
    CHECK(ticks_since(t0) == 0, "an acquire no CPU wait follows takes no tick");
    h_nvnWindowAcquireTexture((NVNwindow *)&win, &s, &idx);
    CHECK(ticks_since(t0) == 2 && g_acq_drained == dr + 1, "the next acquire takes the first one's two ticks");
    t0 = g_link_tick_n;
    CHECK(h_nvnSyncWait(&s, UINT64_MAX) == NVN_SYNC_WAIT_RESULT_CONDITION_SATISFIED && ticks_since(t0) == 2, "and the second one's wait is its sync's");
    // A poll or a short wait on a deferred acquire whose wait has not run runs it whole: what the acquire took before
    t0 = g_link_tick_n;
    h_nvnWindowAcquireTexture((NVNwindow *)&win, &s, &idx);
    NVNsyncWaitResult r = h_nvnSyncWait(&s, 0);
    CHECK(r == NVN_SYNC_WAIT_RESULT_CONDITION_SATISFIED && ticks_since(t0) == 2, "a poll on a deferred acquire not yet waited for takes its ticks and is satisfied");
    // A null sync keeps the acquire's own wait while armed (nvnQueueAcquireTexture, NVN 53)
    t0 = g_link_tick_n;
    h_nvnWindowAcquireTexture((NVNwindow *)&win, NULL, &idx);
    CHECK(ticks_since(t0) == 2 && !win.pending_acq, "armed, a null sync: the acquire waits its two ticks itself");
    // A frame cap is read when the wait runs: the 30 fps cap (Battery Saver; the heat ladder's 30 fps hold takes the same present cap) still caps
    setenv("DM_FPS_TARGET", "30", 1); g_present_cap = -1; g_link_mode = 2;
    win.interval = 1; nvn_present_config(120, 1);
    mtl_link_wait_ticks(1, 100000000ull); t0 = g_link_tick_n;
    h_nvnWindowAcquireTexture((NVNwindow *)&win, &s, &idx);
    CHECK(ticks_since(t0) == 0, "30 fps cap: the deferred acquire returns at once");
    h_nvnSyncWait(&s, UINT64_MAX);
    CHECK(ticks_since(t0) == 4, "30 fps cap: the game's wait takes four 120 Hz ticks");
    setenv("DM_FPS_TARGET", "0", 1); g_present_cap = -1;
    _Alignas(8) float state[10] = {30}; dm_fps_state = (uint8_t *)state;   // the host's frame step at 30 (a frame-step game's 30 fps)
    mtl_link_wait_ticks(1, 100000000ull); t0 = g_link_tick_n;
    h_nvnWindowAcquireTexture((NVNwindow *)&win, &s, &idx); h_nvnSyncWait(&s, UINT64_MAX);
    CHECK(ticks_since(t0) == 4, "the 30 fps frame step: the deferred wait keeps two 60 Hz vsyncs");
    dm_fps_state = NULL; g_link_mode = 1; nvn_present_config(60, 0); win.interval = 2;
    // The window's finalize lets a deferred acquire go: a wait on its sync later is signalled without a tick
    mtl_link_wait_ticks(1, 100000000ull); t0 = g_link_tick_n;
    h_nvnWindowAcquireTexture((NVNwindow *)&win, &s, &idx);
    h_nvnWindowFinalize((NVNwindow *)&win);
    w0 = test_waits;
    CHECK(!win.pending_acq && h_nvnSyncWait(&s, 0) == NVN_SYNC_WAIT_RESULT_ALREADY_SIGNALED && ticks_since(t0) == 0 && test_waits == w0, "after the window's finalize the sync is signalled without a wait");
    // Fencing the sync again lets it go too; the window's next acquire still takes the wait
    h_nvnWindowAcquireTexture((NVNwindow *)&win, &s, &idx);
    nvn_sync_release((sync_t *)&s);
    CHECK(((sync_t *)&s)->fenced == 0 && win.pending_acq, "a sync set again lets go of the deferred acquire; the window keeps it");
    t0 = g_link_tick_n;
    h_nvnWindowAcquireTexture((NVNwindow *)&win, NULL, &idx);
    CHECK(ticks_since(t0) == 4, "and the window's next acquire takes its wait before its own: two frames, two waits");
    h_nvnSyncFinalize(&s);
    printf("deferred acquire: %llu deferred, %llu taken by the next acquire\n", (unsigned long long)g_acq_deferred, (unsigned long long)g_acq_drained);
}
// DM_NVN_ACQ_DEFER=0 (decided once per process: run as "t_link_ticks defer-off"): a CPU wait on the acquire's sync does not arm it, and the acquire keeps its wait
static int defer_off_case(void) {
    setenv("DM_RT", "0", 1); setenv("DM_PRESENT_SNAP", "0", 1); setenv("DM_FPS_TARGET", "0", 1); setenv("DM_NVN_ACQ_DEFER", "0", 1);
    g_dm_present_link = 1; g_link = (CAMetalDisplayLink *)[NSObject new]; g_link_mode = 1; nvn_present_config(60, 0);
    win_t win = {.interval = 2, .ntex = 2}; NVNsync s; h_nvnSyncInitialize(&s, NULL); int idx;
    h_nvnWindowAcquireTexture((NVNwindow *)&win, &s, &idx); h_nvnSyncWait(&s, UINT64_MAX);
    mtl_link_wait_ticks(1, 100000000ull); uint64_t t0 = g_link_tick_n;
    h_nvnWindowAcquireTexture((NVNwindow *)&win, &s, &idx);
    CHECK(!g_acq_armed && ticks_since(t0) == 2 && ((sync_t *)&s)->fenced != 4, "defer off: the acquire keeps its two ticks after a CPU wait on its sync");
    printf("t_link_ticks defer-off: %d checks, %d failed\n", checks, failed); return failed != 0;
}
// Present snapshots (mtl_snap_on, fixed for the process: run as "t_link_ticks snap"): the acquire takes the display link's wait as without them, the ring slot wait only on top.
// It used to wait for a free slot alone, and the link frees slots by dropping frames, so a game ran ahead of its present interval (Donkey Kong Bananza at the 30 fps cap: 43-65 fps).
// While the link is stalled the slot time paces instead (no link wait)
static int snap_case(void) {
    setenv("DM_RT", "0", 1); setenv("DM_PRESENT_SNAP", "2", 1); setenv("DM_FPS_TARGET", "0", 1);
    g_dm_present_link = 1; g_link = (CAMetalDisplayLink *)[NSObject new]; g_link_mode = 1;
    CHECK(mtl_snap_on() && mtl_link_active() && !mtl_link_stalled(), "snapshots on, the link active and ticking");
    acquire_ticks(60, 0, 2, 2, "snapshots: game interval 2 waits two ticks of a 60 Hz link");
    acquire_ticks(60, 0, 1, 1, "snapshots: game interval 1 waits one tick");
    g_stall_t0 = 1;
    acquire_ticks(60, 0, 2, 0, "snapshots with the link stalled: no link wait");
    g_stall_t0 = 0;
    {   // the deferred acquire with snapshots (frame generation and present repeat turn them on): the game's wait takes the link's ticks as the acquire did
        nvn_present_config(60, 0); win_t win = {.interval = 2, .ntex = 2}; NVNsync s; h_nvnSyncInitialize(&s, NULL); int idx;
        atomic_store(&g_acq_armed, 1);
        mtl_link_wait_ticks(1, 100000000ull); uint64_t t0 = g_link_tick_n;
        h_nvnWindowAcquireTexture((NVNwindow *)&win, &s, &idx);
        CHECK(ticks_since(t0) == 0, "snapshots: the deferred acquire returns at once");
        h_nvnSyncWait(&s, UINT64_MAX);
        CHECK(ticks_since(t0) == 2, "snapshots: the game's wait takes the two ticks of interval 2");
        h_nvnWindowFinalize((NVNwindow *)&win); h_nvnSyncFinalize(&s);
    }
    printf("t_link_ticks snap: %d checks, %d failed\n", checks, failed); return failed != 0;
}
// DM_FPS_HOLD=off at 120 fps (fstep_hold caches the setting once per process: run as "t_link_ticks hold-off"; upstream 0a554d79f):
// kmax stays at the cap's ticks (1 at 120, 2 when capped to 60 by a movie, a 60 Hz screen, or thermal state) instead of always returning 2.
static int hold_off_case(void) {
    setenv("DM_FPS_TARGET", "120", 1); setenv("DM_FPS_HOLD", "off", 1);
    g_present_cap = -1; g_fps_high = -1;
    CHECK(fps_high(), "hold-off: a game checked at 120 takes the 120 fps target");
    CHECK(fstep_kmax(120) == 1, "hold-off at 120 fps: kmax is 1 tick (frames are not held longer than the cap)");
    CHECK(fstep_kmax(60) == 2, "hold-off at 120 fps with a 60 cap: kmax stays 2 ticks");
    printf("t_link_ticks hold-off: %d checks, %d failed\n", checks, failed); return failed != 0;
}
int main(int argc, char **argv) { @autoreleasepool {
    if (argc > 1 && !strcmp(argv[1], "snap")) return snap_case();
    if (argc > 1 && !strcmp(argv[1], "hold-off")) return hold_off_case();
    if (argc > 1 && !strcmp(argv[1], "defer-off")) return defer_off_case();
    setenv("DM_RT", "0", 1); setenv("DM_PRESENT_SNAP", "0", 1);
    // Test uncapped display pacing independently of the selected game's default.
    setenv("DM_FPS_TARGET", "0", 1);
    g_dm_present_link = 2; g_link = (CAMetalDisplayLink *)[NSObject new];   // a link is "on" while the object is set; nothing calls it here
    CHECK(mtl_link_active(), "the link counts as active");
    g_link_mode = 2;
    CHECK(mtl_link_rate() == 120, "a 120 Hz link reports 120");
    double a = per_wait(0, 1), b = per_wait(1, 1), c = per_wait(1, 2);
    printf("120 Hz link: interval 1 waits %.2f ticks, one own tick %.2f, two own ticks %.2f\n", a, b, c);
    CHECK(a == 2, "a 60 Hz vsync is two ticks of a 120 Hz link");
    CHECK(b == 1, "one own tick per frame: 120 frames a second");
    CHECK(c == 2, "two own ticks");
    acquire_ticks(120, 1, 2, 1, "display 120 Hz ignores the game's interval");
    acquire_ticks(90, 1, 1, 4. / 3, "display 90 Hz preserves fractional ticks");
    acquire_ticks(75, 1, 1, 1.6, "display 75 Hz preserves fractional ticks");
    acquire_ticks(120, 0, 2, 4, "game mode keeps interval 2 in 60 Hz vsyncs");
    acquire_ticks(60, 0, 0, 0, "game interval 0 waits for no tick (no vsync on Horizon)");
    acquire_ticks(60, 1, 0, 2, "display mode paces interval 0 at 60 Hz: two ticks of a 120 Hz link");
    acquire_ticks(60, 1, 2, 2, "display 60 Hz ignores the game's interval");
    acquire_ticks(240, 1, 1, 1, "a rate above the link's waits one tick");
    setenv("DM_FPS_TARGET", "30", 1); g_present_cap = -1;
    acquire_ticks(120, 1, 1, 4, "native 30 fps cap waits four 120 Hz ticks");
    CHECK(nvn_game_fps() == 30, "native 30 fps cap configures the display link");
    setenv("DM_FPS_TARGET", "60", 1); g_present_cap = -1;
    acquire_ticks(120, 1, 1, 2, "native 60 fps cap waits two 120 Hz ticks");
    CHECK(nvn_game_fps() == 60, "native 60 fps cap configures the display link");
    setenv("DM_FPS_TARGET", "0", 1); g_present_cap = -1;
    _Alignas(8) float state[32] = {60}; dm_fps_state = (uint8_t *)state;   // include the fixed-step flag at +0x24 read by rt_period_ns, and the step's unit at +0x38 (0: vsyncs)
    acquire_ticks(120, 1, 1, 2, "the 60 fps frame step keeps 60 Hz vsyncs");
    acquire_ticks(60, 0, 0, 2, "the 60 fps frame step paces game interval 0: two 120 Hz ticks");
    state[0] = 30;
    acquire_ticks(120, 1, 1, 4, "the 30 fps frame step keeps two 60 Hz vsyncs");
    state[0] = 40;
    CHECK(fps_step_cap() == 30 && nvn_game_fps() == 30, "40 in a page in vsyncs (no FRAME_STEP_120 stub): the frame step holds 30");
    // 40 fps (upstream 5fc927d5e): a page whose step is in ticks of 1/120 s (+0x38 120, a FRAME_STEP_120 stub). Headless (no window) the pacer's clock holds 25 ms
    uint32_t unit = 120; memcpy((uint8_t *)state + FSTEP_UNIT_OFF, &unit, 4);
    CHECK(fstep_t120() && fstep_hz() == 120 && fstep_kv() == 2, "a page in ticks: the frame step counts 120 a second");
    CHECK(fps_step_cap() == 40 && nvn_game_fps() == 40, "40 fps without a window: cap 40, the target the display link reads (t_nvn: mtl_fps_target)");
    setenv("DM_FPS_HOLD", "on", 1);   // read once (fstep_hold): the 120 fps cases below take it on too
    CHECK(fstep_kmax(40) == 4 && fstep_kmax(60) == 6 && fstep_kmax(30) == 4, "  Hold frames on: 40 falls back to 4 ticks (30), 60 up to 6 (20), 30 holds 4 (its 30 Hz link)");
    g_link_mode = 2;
    acquire_ticks(120, 0, 1, 3, "40 fps: each acquire waits 3 ticks of a 120 Hz link (25 ms), whatever interval the game asks for");
    acquire_ticks(120, 0, 2, 3, "  game interval 2 too");
    win_t w40 = {.interval = 1}; nvn_present_config(120, 0);
    CHECK(present_itv(&w40) == 3 && present_period(&w40) == 25000000ull && rt_period_ns(&w40, 25000000ull) == 25000000ull, "  present interval 3 ticks, period 25 ms, the scheduler's deadline 25 ms");
    atomic_store(&g_fs_k, 4);
    acquire_ticks(120, 0, 1, 4, "  40 falling back to 30 under load (hold 4): four ticks");
    CHECK(rt_period_ns(&w40, present_period(&w40)) == present_period(&w40), "  the scheduler declares the hold period while steady under load (CLPC)");
    g_fs.probe = 1;
    CHECK(rt_period_ns(&w40, present_period(&w40)) == 25000000ull, "  the scheduler keeps the 40 fps deadline while probing back up");
    g_fs.probe = 0;
    atomic_store(&g_fs_k, 3); g_link_mode = 1;
    acquire_ticks(120, 0, 1, 2, "  a 60 Hz link (while the link changes to 120): 3 ticks round up to 2 refreshes (33 ms), never 1 (16.7 ms)");
    g_link_mode = 2; atomic_store(&g_fs_k, 0);
    state[0] = 60; acquire_ticks(120, 0, 1, 2, "60 fps in ticks: two 120 Hz ticks");
    g_link_mode = 1; acquire_ticks(120, 0, 1, 1, "  one tick of a 60 Hz link, as in vsyncs");
    atomic_store(&g_fs_k, 4); acquire_ticks(120, 0, 1, 2, "  hold 4 ticks (30 under load): two ticks of a 60 Hz link, as hold 2 in vsyncs");
    atomic_store(&g_fs_k, 0);
    g_link_mode = 3; state[0] = 30; acquire_ticks(120, 0, 1, 1, "30 fps in ticks: one tick of the 30 Hz link");
    CHECK(nvn_game_fps() == 30, "  30 fps in ticks configures the 30 Hz link");
    atomic_store(&g_fs_k, 2); CHECK(nvn_game_fps() == 60, "  a hold of one vsync (2 ticks) at the 30 cap keeps the 60 Hz link, as hold 1 in vsyncs");
    atomic_store(&g_fs_k, 0);
    g_link_mode = 2; acquire_ticks(120, 0, 1, 4, "  four ticks of a 120 Hz link");
    // The screen check with a window: a screen at a multiple of 120 Hz shows 40; 60 Hz, 144 Hz, Low Power Mode and DM_PRESENT_LINK=1 hold 30; a Mac ProMotion screen
    // switched to a fixed 60 Hz (capable 120 Hz) still allows 40
    state[0] = 40; int dummy_layer; test_layer = &dummy_layer;
    test_screen_hz = 120; test_capable_hz = 0; CHECK(fps_step_cap() == 40, "a window on a 120 Hz screen: 40");
    test_screen_hz = 240; CHECK(fps_step_cap() == 40, "  on a 240 Hz screen: 40");
    test_screen_hz = 60; CHECK(fps_step_cap() == 30, "  on a 60 Hz screen: 30 (a line says why)");
    test_screen_hz = 60; test_capable_hz = 120; CHECK(fps_step_cap() == 40, "  ProMotion switched to a fixed 60 Hz (capable 120 Hz): 40");
    test_capable_hz = 0; test_screen_hz = 144; CHECK(fps_step_cap() == 30, "  on a 144 Hz screen: 30 (25 ms is not a whole number of its refreshes)");
    test_screen_hz = 120; test_low_power = 1; CHECK(fps_step_cap() == 30, "  in Low Power Mode: 30");
    test_low_power = 0; CHECK(fps_step_cap() == 40, "  out of it: 40 again");
    setenv("DM_PRESENT_LINK", "1", 1); CHECK(fps_step_cap() == 30, "  DM_PRESENT_LINK=1 (pinned 60 Hz link): 30");
    setenv("DM_PRESENT_LINK", "2", 1); CHECK(fps_step_cap() == 40, "  DM_PRESENT_LINK=2 (120 Hz link): 40");
    unsetenv("DM_PRESENT_LINK");
    // The heat ladder's 40 fps rung at a 60 target: the cap goes to 40 where the screen shows it, 30 where it does not, and back to 60 when the rung ends
    state[0] = 60; atomic_store(&g_heat_40, 1);
    CHECK(fps_step_cap() == 40, "the heat ladder's 40 fps rung at a 60 target: cap 40");
    test_screen_hz = 60; CHECK(fps_step_cap() == 30, "  on a 60 Hz screen: 30");
    test_screen_hz = 120; atomic_store(&g_heat_40, 0); CHECK(fps_step_cap() == 60, "  the rung ends: 60 again");
    test_layer = NULL; test_screen_hz = 0; test_capable_hz = 0;
    state[0] = 0; CHECK(!fstep_t120() && fstep_hz() == 60, "a target of 0 (the game's own interval logic): vsyncs, as before");
    g_link_mode = 2; nvn_present_config(120, 0);
    dm_fps_state = NULL;
    // 120 fps: the frame step's hold is in ticks of 1/120 s, whatever interval the game asks for, and the target the host writes follows it
    setenv("DM_FPS_TARGET", "120", 1); setenv("DM_FPS_HOLD", "on", 1); g_present_cap = -1; g_fps_high = -1;
    CHECK(fps_high(), "a game checked at 120 takes the 120 fps target");
    CHECK(fstep_kmax(120) == 2, "120 fps, fps_hold on: kmax is 2 ticks");
    CHECK(fstep_kmax(60) == 2, "120 fps, fps_hold on, cap 60: kmax is 2 ticks");
    atomic_store(&g_high_cap, 120); atomic_store(&g_fs_k, 1);
    acquire_ticks(120, 0, 2, 1, "120 fps: hold 1 is one tick, whatever interval the game asks for");
    CHECK(nvn_game_fps() == 120 && nvn_fps_high_now() == 120, "120 fps: hold 1 sets a target of 120");
    atomic_store(&g_fs_k, 2);
    acquire_ticks(120, 0, 1, 2, "120 fps: hold 2 is two ticks");
    CHECK(nvn_fps_high_now() == 60, "120 fps: hold 2 sets a target of 60, so the game's step doubles with the time on screen");
    atomic_store(&g_high_cap, 60); g_link_mode = 1;
    acquire_ticks(120, 0, 1, 1, "a screen below 120 Hz: hold 2 is one tick of a 60 Hz link");
    CHECK(nvn_game_fps() == 60, "a screen below 120 Hz configures a 60 Hz link");
    g_link_mode = 2; test_fps_max = 60; g_present_cap = -1; g_fps_high = -1;
    CHECK(!fps_high(), "a game not checked at 120 does not take it");
    atomic_store(&g_fs_k, 0);
    acquire_ticks(60, 0, 1, 2, "a game not checked at 120 presents at 60");
    CHECK(nvn_game_fps() == 60, "a game not checked at 120 reports 60");
    test_fps_max = 120; setenv("DM_FPS_TARGET", "0", 1); g_present_cap = -1; g_fps_high = -1;
    g_link_mode = 1;
    CHECK(mtl_link_rate() == 60, "a 60 Hz link reports 60");
    a = per_wait(0, 1);
    CHECK(a == 1, "a 60 Hz link: one tick per vsync");
    acquire_ticks(120, 1, 1, 1, "a 60 Hz link limits display 120 Hz to one tick");
    g_link_mode = 3;
    CHECK(mtl_link_rate() == 30, "the 30 Hz power-saving link reports 30");
    acquire_ticks(120, 1, 1, 1, "a 30 Hz link limits display 120 Hz to one tick");
    acquire_ticks(60, 0, 2, 1, "a 30 Hz link keeps game interval 2 at one tick");
    acquire_ticks(60, 0, 3, 2, "a 30 Hz link rounds game interval 3 up to two ticks");
    unsigned waits = test_waits; g_link_tick_n += 4;
    CHECK(mtl_link_wait_ticks(2, 10000000ull) && test_waits == waits, "already elapsed ticks need no wait");
    uint64_t tick = g_link_tick_n; waits = test_waits; test_spurious = 1;
    CHECK(mtl_link_wait_ticks(2, 10000000ull) && g_link_tick_n - tick == 2 && test_waits - waits == 3, "a spurious wake cannot finish a tick wait");
    test_silent = 1; tick = g_link_tick_n; uint64_t start = test_now;
    CHECK(!mtl_link_wait_ticks(1, 5000000ull), "a silent link times out");
    CHECK(g_link_tick_n == tick && test_now - start == 5000000ull, "timeout reaches its deadline without inventing ticks");
    test_silent = 0;
    CHECK(mtl_link_wait_ticks(2, 10000000ull) && g_link_tick_n - tick == 2, "ticks resume from the last successful wait after timeout");
    // The acquire gives the acquiring guest thread's core away only while one of its waits blocks (nvn_acquire_block → hle_thread.c dm_thread_display_wait), so a same-core
    // handoff that made it runnable lets its waker go then: a link wait that blocks enters once an acquire and the acquire's return leaves; one whose ticks have already passed
    // (the frame is behind) keeps the core, as on Horizon; a link wait outside an acquire changes nothing
    {
        g_link_mode = 1; nvn_present_config(60, 0); win_t win = {.interval = 1}; int idx;
        uint64_t b0 = g_acq_blocks; waits = test_waits;
        h_nvnWindowAcquireTexture((NVNwindow *)&win, NULL, &idx);
        CHECK(test_waits > waits && g_acq_blocks == b0 + 1 && !t_acq_blocked && !t_acq_in, "an acquire whose link wait blocks takes the display wait once and leaves it on return");
        g_link_tick_n += 4; b0 = g_acq_blocks; waits = test_waits;
        h_nvnWindowAcquireTexture((NVNwindow *)&win, NULL, &idx);
        CHECK(test_waits == waits && g_acq_blocks == b0 && !t_acq_blocked, "an acquire whose tick has already passed keeps its core");
        b0 = g_acq_blocks;
        CHECK(mtl_link_wait_ticks(1, 10000000ull) && g_acq_blocks == b0 && !t_acq_blocked, "a link wait outside an acquire takes no display wait");
        win.interval = 0; b0 = g_acq_blocks;
        h_nvnWindowAcquireTexture((NVNwindow *)&win, NULL, &idx);
        CHECK(g_acq_blocks == b0, "present interval 0 waits for nothing and keeps its core");
    }
    acquire_lateness();
    deferred_acquire();
    pid_t pid; int st = 1; extern char **environ;   // the snapshot and hold-off cases in processes of their own (mtl_snap_on and fstep_hold are decided once)
    CHECK(!posix_spawn(&pid, argv[0], NULL, NULL, (char *[]){argv[0], "snap", NULL}, environ) && waitpid(pid, &st, 0) == pid && WIFEXITED(st) && !WEXITSTATUS(st), "the snapshot cases pass");
    CHECK(!posix_spawn(&pid, argv[0], NULL, NULL, (char *[]){argv[0], "hold-off", NULL}, environ) && waitpid(pid, &st, 0) == pid && WIFEXITED(st) && !WEXITSTATUS(st), "the hold-off at 120 fps cases pass");
    CHECK(!posix_spawn(&pid, argv[0], NULL, NULL, (char *[]){argv[0], "defer-off", NULL}, environ) && waitpid(pid, &st, 0) == pid && WIFEXITED(st) && !WEXITSTATUS(st), "the DM_NVN_ACQ_DEFER=0 case passes");
    printf("t_link_ticks: %d checks, %d failed\n", checks, failed); return failed != 0;
} }
