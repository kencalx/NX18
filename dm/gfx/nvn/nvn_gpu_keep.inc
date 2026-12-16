// ---------- GPU clock keeper (Mac; ported from NXNative e227582a5, PR #3586) ----------
// Included by nvn_mtl.m after mtl_present_discard. macOS lowers the GPU's clock when frames held for two vsyncs leave it idle half the time, and a game's frame-rate controller
// that waits for its frames to fit one vsync again then stays at 30 fps (nvn_gpu_keep.h has the case and the decisions; Donkey Kong Bananza). The host already declares the
// shorter deadline to the CPU scheduler for the same reason (hle_nvn.c rt_period_ns); this is the GPU's side. The thread is started lazily on the first longer hold, and its
// compute kernel is compiled lazily on the first probe, so games that stay at their shortest hold, Vulkan/GL games and unit tests pay zero thread or compiler cost. While a
// probe runs it keeps one threadgroup of 32 threads spinning on a Metal 4 command queue of its own (gk_spin_make, gk_spin_once), only while the game's queue has nothing in flight (gk_inflight: fences committed
// past the shared event's signaled value), each spin about 0.8 ms at the top clock, so the GPU never idles and its clock rises, and the spin never stands in front of a frame
// for long. Every GK_TICK_NS it checks whether it may run (gk_allowed): the window focused (dm_focus_now 1: not out of focus, minimized or suspended) and not covered
// (front_mac.m front_window_covered), a present in the last GK_PRESENT_NS, graphics not suspended (mtl_gpu_keep_suspend, from dm_gfx_suspend) and presents not discarded
// (g_present_discard), GPU access not lost (g_gpu_lost), thermal pressure under heavy and thermal state under serious, Low Power Mode off, and the host not holding the rate
// itself (below). Suspend (dm_gfx_suspend -> mtl_gpu_keep_suspend(1)) waits for any active spin command buffer to finish; quit (atexit and mtl_warm_stop / dm_gfx_quit_begin)
// stops and joins the thread.
// NX 18: the host has its own answers to a stuck GPU clock, the GPU clock kick (hle_nvn.c clock_kick_tick, the profile's clock_kick; Bananza 120 ms) with the present repeat,
// and the clock rescue / cool-down (clock_rescue_tick). They were made for the iPhone but are not platform-gated, so on the Mac they run beside the keeper. The kick holds the
// game at a present so the GPU drains to idle; a spin then would undo exactly what the kick is for, so while a kick's hold is under way (mtl_gpu_keep_hold GK_HOLD_KICK) the
// keeper stands down and an active spin stops before its next command buffer; a probe under way ends as stopped, not lost. The cool-down wants a light GPU load for its seconds
// (GK_HOLD_COOL) and stands it down the same way. The host's own 30 fps holds (Battery Saver's hold30, the frame step's cap of 30, a movie; hle_nvn.c dm_gfx_keep_held) are
// chosen rates no clock lifts, so the keeper does not probe them either. The kick needs the clock stuck for 2 s (probe 2.3x, 45% busy) before it acts; a keeper probe that wins
// within its 0.3-0.7 s leaves it nothing to do. On iOS none of this runs (stubs below): the kick, the present repeat and the rescue stay exactly as they were.
// Mac Game Mode: NX 18 packs LSSupportsGameMode true again since the macOS 27.3 recheck (frame-rate.md "macOS Game Mode holds the GPU at its lowest clock"). On 27.2 Game Mode
// pinned the GPU at its lowest clock (DPS 2) whatever the load, and the keeper's spin could not lift it: every probe would be lost and the keeper would back off to DONE.
// The thermal pressure level (gk_pressure: kOSThermalNotificationPressureLevelName through notify(3); nominal, moderate, heavy, trapping, sleeping) is what powermetrics -s
// thermal and menu bar monitors show; heavy is macOS slowing the Mac for heat. NSProcessInfo's thermal state is coarser and its mapping to those levels is not documented, so
// it stays as a backstop only. While frames are held longer, a line says when heat or Low Power Mode starts and stops holding the keeper back, and each probe's line names the
// pressure level. DM_GPU_KEEP=0 turns it off
__attribute__((weak)) int front_window_covered(void) { return 0; }   // front_mac.m; graphics unit tests and iOS have none
#if TARGET_OS_OSX
enum { GK_SPIN = 35000, GK_LINES = 40 };
#define GK_TICK_NS 50000000ull
#define GK_PRESENT_NS 250000000ull
static nvn_gpu_keep g_gk;   // under g_gk_mu
static pthread_mutex_t g_gk_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_gk_cv = PTHREAD_COND_INITIALIZER, g_gk_idle_cv = PTHREAD_COND_INITIALIZER;
static _Atomic int g_gk_on, g_gk_stop, g_gk_susp, g_gk_hold;   // g_gk_susp: graphics suspended (mtl_gpu_keep_suspend); g_gk_hold: GK_HOLD_* bits (mtl_gpu_keep_hold)
static _Atomic uint64_t g_gk_present_ns;
static int g_gk_started, g_gk_joined, g_gk_busy;   // under g_gk_mu
static dispatch_semaphore_t g_gk_done;             // under g_gk_mu
static void *gpu_keep_main(void *arg);
static uint64_t gk_inflight(void) {   // the game's committed fences the GPU has not signaled yet (g_ev is signaled on the GPU at each fence; g_done lags it by the feedback)
    const uint64_t f = atomic_load_explicit(&g_fence, memory_order_relaxed), d = g_ev ? g_ev.signaledValue : atomic_load(&g_done);
    return f > d ? f - d : 0;
}
static _Atomic int g_present_cap_fps;   // active host frame-rate cap from hle_nvn.c (0 = uncapped)
void mtl_set_present_cap_fps(int fps) {
    int v = fps > 0 ? fps : 0;
    if (atomic_load_explicit(&g_present_cap_fps, memory_order_relaxed) != v)
        atomic_store_explicit(&g_present_cap_fps, v, memory_order_relaxed);
}
static int mtl_present_cap_fps(void) { return atomic_load_explicit(&g_present_cap_fps, memory_order_relaxed); }
static void gpu_keep_note(double period) {   // present_now, each present
    if (!atomic_load_explicit(&g_gk_on, memory_order_relaxed)) return;
    uint64_t now = now_ns();
    atomic_store_explicit(&g_gk_present_ns, now, memory_order_relaxed);
    int cap_fps = mtl_present_cap_fps();
    double cap_period = cap_fps > 0 ? 1.0 / cap_fps : 0;
    pthread_mutex_lock(&g_gk_mu);
    int was = nvn_gpu_keep_longer(&g_gk);
    nvn_gpu_keep_cap(&g_gk, cap_period);
    nvn_gpu_keep_period(&g_gk, period, now);
    int now_longer = nvn_gpu_keep_longer(&g_gk);
    int wake = was != now_longer || g_gk.cap_raised;
    if (now_longer && !g_gk_started && !atomic_load(&g_gk_stop)) {
        g_gk_done = dispatch_semaphore_create(0);
        pthread_t th;
        if (!pthread_create(&th, NULL, gpu_keep_main, NULL)) {
            pthread_detach(th); g_gk_started = 1; atexit(gpu_keep_quit);
        } else {
            g_gk_done = nil; atomic_store(&g_gk_on, 0); MLOG("[RED] GPU clock keeper: cannot start its thread; off");
        }
    }
    int signal = wake && g_gk_started;
    pthread_mutex_unlock(&g_gk_mu);
    if (signal) pthread_cond_signal(&g_gk_cv);
}
static void gpu_keep_wake(void) {
    if (!atomic_load_explicit(&g_gk_on, memory_order_relaxed)) return;
    pthread_mutex_lock(&g_gk_mu);
    if (g_gk_started) pthread_cond_broadcast(&g_gk_cv);
    pthread_mutex_unlock(&g_gk_mu);
}
static void gpu_keep_drain(void) {
    pthread_mutex_lock(&g_gk_mu);
    while (g_gk_busy) pthread_cond_wait(&g_gk_idle_cv, &g_gk_mu);
    pthread_mutex_unlock(&g_gk_mu);
}
// dm_gfx_suspend (hle_nvn.c), first: on 1 the keeper stands down and any spin command buffer on the GPU finishes before the suspend's own drain; on 0 it may run again
void mtl_gpu_keep_suspend(int on) {
    atomic_store(&g_gk_susp, on != 0);
    if (on) { gpu_keep_wake(); gpu_keep_drain(); }
}
// The host's own clock measures (hle_nvn.c): GK_HOLD_KICK around a GPU clock kick's hold, GK_HOLD_COOL while the clock rescue's cool-down is under way. While any is set the
// keeper does not probe, and a spin stops before its next command buffer (the kick's idle GPU is the point of the kick)
void mtl_gpu_keep_hold(int bit, int on) {
    if (on) atomic_fetch_or(&g_gk_hold, bit); else atomic_fetch_and(&g_gk_hold, ~bit);
    if (on) gpu_keep_wake();
}
static int gk_pressure(void) {   // the thermal pressure level (kOSThermalPressureLevel*: 0 nominal .. 4 sleeping on the Mac), -1 when not known; the keeper's thread only
    static int tok, reg = -1;
    if (reg < 0) reg = notify_register_check(kOSThermalNotificationPressureLevelName, &tok) == NOTIFY_STATUS_OK;
    uint64_t st = 0;
    return reg && notify_get_state(tok, &st) == NOTIFY_STATUS_OK && st <= 4 ? (int)st : -1;
}
static const char *gk_pressure_name(int p) {
    static const char *const names[] = {"nominal", "moderate", "heavy", "trapping", "sleeping"};
    return p >= 0 && p <= 4 ? names[p] : "not known";
}
static const char GK_WHY_HEAVY[] = "the thermal pressure is heavy or worse", GK_WHY_SERIOUS[] = "the thermal state is serious", GK_WHY_LOW_POWER[] = "Low Power Mode is on";   // compared by address (gk_why_held)
static const char *gk_allowed(uint64_t now, int pressure) {   // NULL when the keeper may run, else why not
    if (dm_focus_now() != 1) return "the window is not focused";
    if (front_window_covered()) return "the window is covered";
    if (atomic_load(&g_gk_susp)) return "graphics are suspended";
    if (atomic_load(&g_present_discard)) return "the app is being suspended";
    if (atomic_load(&g_gpu_lost)) return "the GPU was lost";
    const int hold = atomic_load(&g_gk_hold);
    if (hold & GK_HOLD_KICK) return "a GPU clock kick holds the game";
    if (hold & GK_HOLD_COOL) return "the GPU clock cool-down is under way";
    const char *host = dm_gfx_keep_held(); if (host) return host;
    if (dm_gov_is_precooling()) return "the thermal governor is pre-cooling";
    if (dm_gov_rail_flags() & NX_GOV_RAIL_SUPPRESS_GPU_ML) return "the governor suppressed auxiliary GPU load";
    uint64_t p = atomic_load_explicit(&g_gk_present_ns, memory_order_relaxed);   // a present may stamp a time after now was read
    if (p < now && now - p > GK_PRESENT_NS) return "nothing is presented";
    if (pressure >= kOSThermalPressureLevelHeavy) return GK_WHY_HEAVY;   // macOS is slowing the Mac for heat: spinning would add to it
    NSProcessInfo *pi = NSProcessInfo.processInfo;
    if (pi.thermalState >= NSProcessInfoThermalStateSerious) return GK_WHY_SERIOUS;
    if (pi.lowPowerModeEnabled) return GK_WHY_LOW_POWER;
    return NULL;
}
static int gk_why_held(const char *why) { return why == GK_WHY_HEAVY || why == GK_WHY_SERIOUS || why == GK_WHY_LOW_POWER; }   // heat or Low Power Mode, not the window
static double gk_gpu_ms(void) {   // a frame's GPU time over the last 30 frames, 8 frames back as the timing line takes it (< 0: not known)
    uint64_t f = atomic_load(&g_cur_frame); double sum = 0; int n = 0;
    for (uint64_t d = 8; d < 38 && f > d; d++) { double g = mtl_gpu_ms(f - d); if (g >= 0) { sum += g; n++; } }
    return n >= 4 ? sum / n : -1;
}
static void gk_log(int ev, const nvn_gpu_keep *k, double gpu, const char *why, double spun_ms, double probe_s, int pressure) {
    static unsigned lines, slines;
    if (ev == GPU_KEEP_EV_NONE) return;
    double f = k->period * 1e3, s = nvn_gpu_keep_min(k) * 1e3;
    if (ev == GPU_KEEP_EV_SUSTAIN || ev == GPU_KEEP_EV_SUSTAIN_END) {   // the first GK_LINES, then at sustains 64, 128, ...
        if (slines++ >= GK_LINES && (k->sustains & (k->sustains - 1))) return;
        if (ev == GPU_KEEP_EV_SUSTAIN) MLOG("GPU clock keeper: sustain %u: a frame's GPU time %.1f ms at the shortest hold (%.1f ms) after a won probe; keeping the clock up", k->sustains, gpu, s);
        else if (!why && nvn_gpu_keep_scripted(k)) MLOG("GPU clock keeper: sustain %u ended after %.1f s, %.0f ms of spinning: frames held %.1f ms, %.1f times the shortest, a hold the game chose", k->sustains, probe_s, spun_ms, f, f / s);
        else if (!why && nvn_gpu_keep_longer(k)) MLOG("GPU clock keeper: sustain %u ended after %.1f s, %.0f ms of spinning: frames held %.1f ms anyway%s", k->sustains, probe_s, spun_ms, f,
                                              k->armed ? "" : "; it did not hold the shortest hold, so it is disarmed");
        else MLOG("GPU clock keeper: sustain %u ended after %.1f s, %.0f ms of spinning: %s", k->sustains, probe_s, spun_ms, why ? why : "the GPU stayed light");
        return;
    }
    if (lines++ >= GK_LINES && (k->probes & (k->probes - 1))) return;   // the first GK_LINES events, then at probes 64, 128, ...
    if (ev == GPU_KEEP_EV_START) MLOG("GPU clock keeper: probe %u: frames held %.1f ms against %.1f ms at the shortest, a frame's GPU time %.1f ms, thermal pressure %s; keeping the GPU busy",
                                      k->probes, f, s, gpu, gk_pressure_name(pressure));
    else if (ev == GPU_KEEP_EV_WON) MLOG("GPU clock keeper: probe %u won: frames back to %.1f ms after %.1f s, %.0f ms of spinning (%u won, %u lost so far)%s", k->probes, f, probe_s, spun_ms, k->won, k->lost,
                                         k->state == GPU_KEEP_SUSTAIN ? "; sustaining the clock at the shortest hold" : "");
    else if (ev == GPU_KEEP_EV_LOST) MLOG("GPU clock keeper: probe %u lost: frames still held %.1f ms, a frame's GPU time %.1f ms, %.0f ms of spinning; %s (%u won, %u lost so far)", k->probes, f, gpu, spun_ms,
                                          k->state == GPU_KEEP_DONE ? "no more tries until the hold shortens" : "next try after a wait", k->won, k->lost);
    else if (ev == GPU_KEEP_EV_SCRIPTED) MLOG("GPU clock keeper: probe %u stopped: frames held %.1f ms, %.1f times the shortest, a hold the game chose (not probed)", k->probes, f, f / s);
    else MLOG("GPU clock keeper: probe %u stopped: %s", k->probes, why ? why : "?");
}
// The spin's Metal objects, the keeper's thread's only (gk_spin_make, once, on the first probe). NX 18 draws through Metal 4 only (upstream's keeper compiled its kernel from
// source and spun on a classic queue): the kernel is the host's own library dm/gfx/msl/gpu_keep.metal, compiled with the host (host_lib) and made a pipeline by the Metal 4
// compiler (host_cps); the queue is an MTL4CommandQueue of the keeper's own, beside the game's g_q4, so a spin is never in the game's queue in front of a frame, is not counted in the
// GPU's busy time or a frame's GPU time (gpu_busy_note, mtl_gpu_ms: the kick and the keeper's own decisions read those), and needs nothing of the host's residency set: its two
// buffers are in a residency set of its own. One command buffer and allocator, used again for each spin once the last has completed
static id<MTLComputePipelineState> g_gk_ps; static id<MTL4CommandQueue> g_gk_q; static id<MTLResidencySet> g_gk_res; static id<MTL4CommandAllocator> g_gk_al;
static id<MTL4CommandBuffer> g_gk_cb; static id<MTL4ArgumentTable> g_gk_at; static id<MTLBuffer> g_gk_out, g_gk_n;
static int gk_spin_make(NSError **err) {
    NSError *e = nil; id<MTLLibrary> lib = host_lib("gpu_keep", &e);
    id<MTLComputePipelineState> ps = lib ? host_cps_simd(lib, @"dm_keep", nil, &e) : nil;
    MTL4CommandQueueDescriptor *qd = [MTL4CommandQueueDescriptor new]; qd.label = @"GPU clock keeper";
    id<MTL4CommandQueue> q = ps ? [g_dev newMTL4CommandQueueWithDescriptor:qd error:&e] : nil;
    MTLResidencySetDescriptor *rd = [MTLResidencySetDescriptor new]; rd.label = @"GPU clock keeper"; rd.initialCapacity = 2;
    id<MTLResidencySet> res = q ? [g_dev newResidencySetWithDescriptor:rd error:&e] : nil;
    MTL4ArgumentTableDescriptor *ad = [MTL4ArgumentTableDescriptor new]; ad.maxBufferBindCount = 2; ad.initializeBindings = YES;
    id<MTL4ArgumentTable> at = res ? [g_dev newArgumentTableWithDescriptor:ad error:&e] : nil;
    id<MTLBuffer> o = at ? [g_dev newBufferWithLength:4096 options:MTLResourceStorageModePrivate] : nil;
    const uint32_t n = GK_SPIN; id<MTLBuffer> nb = o ? [g_dev newBufferWithBytes:&n length:sizeof n options:MTLResourceStorageModeShared] : nil;
    id<MTL4CommandAllocator> al = nb ? [g_dev newCommandAllocator] : nil; id<MTL4CommandBuffer> cb = al ? [g_dev newCommandBuffer] : nil;
    if (!cb) { if (err) *err = e; return 0; }
    o.label = @"GPU clock keeper"; nb.label = @"GPU clock keeper count";
    [res addAllocation:o]; [res addAllocation:nb]; [res commit]; [q addResidencySet:res];
    [at setAddress:o.gpuAddress atIndex:0]; [at setAddress:nb.gpuAddress atIndex:1];
    g_gk_ps = ps; g_gk_q = q; g_gk_res = res; g_gk_at = at; g_gk_out = o; g_gk_n = nb; g_gk_al = al; g_gk_cb = cb;
    return 1;
}
// One spin, waited for: 1 with its time added to *ns and the GPU's error, if any, in *err; 0 when it could not be encoded
static int gk_spin_once(uint64_t *ns, NSError **err) {
    [g_gk_al reset]; [g_gk_cb beginCommandBufferWithAllocator:g_gk_al];
    id<MTL4ComputeCommandEncoder> ce = [g_gk_cb computeCommandEncoder];
    if (!ce) { [g_gk_cb endCommandBuffer]; return 0; }
    [ce setComputePipelineState:g_gk_ps]; [ce setArgumentTable:g_gk_at];
    [ce dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(32, 1, 1)]; [ce endEncoding];
    [g_gk_cb endCommandBuffer];
    dispatch_semaphore_t done = dispatch_semaphore_create(0); __block NSError *gpu_err = nil;
    MTL4CommitOptions *opt = [MTL4CommitOptions new];
    [opt addFeedbackHandler:^(id<MTL4CommitFeedback> f) { gpu_err = f.error; dispatch_semaphore_signal(done); }];
    const id<MTL4CommandBuffer> cbs[] = {g_gk_cb};
    uint64_t t0 = now_ns(); [g_gk_q commit:cbs count:1 options:opt];
    dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER); *ns += now_ns() - t0;
    *err = gpu_err;
    return 1;
}
static void *gpu_keep_main(void *arg) {
    (void)arg; pthread_setname_np("dm-gpu-keep");
    uint64_t next = 0, probe_t0 = 0, spun_ns = 0; int spin = 0, held = 0; unsigned held_lines = 0;
    while (!atomic_load(&g_gk_stop)) { @autoreleasepool {
        uint64_t now = now_ns();
        if (now >= next) {
            int pressure = gk_pressure(); const char *why = gk_allowed(now, pressure); double gpu = gk_gpu_ms();
            pthread_mutex_lock(&g_gk_mu);
            int was_armed = g_gk.armed; uint32_t was_rearms = g_gk.rearms;
            int cap_raised = g_gk.cap_raised;
            int ev = nvn_gpu_keep_step(&g_gk, now, gpu, !why); nvn_gpu_keep k = g_gk;
            spin = nvn_gpu_keep_spin(&g_gk);
            pthread_mutex_unlock(&g_gk_mu);
            if (ev == GPU_KEEP_EV_START) {
                if (!g_gk_ps) {   // made once, on the first probe, off the game and present threads
                    NSError *e = nil;
                    if (!gk_spin_make(&e)) {
                        atomic_store(&g_gk_on, 0); MLOG("[RED] GPU clock keeper: cannot make its kernel (%s); off", e ? e.localizedDescription.UTF8String : "no error");
                        break;
                    }
                    probe_t0 = now_ns();
                    pthread_mutex_lock(&g_gk_mu); if (g_gk.state == GPU_KEEP_PROBE) g_gk.t_state = probe_t0; pthread_mutex_unlock(&g_gk_mu);
                    if (atomic_load(&g_gk_stop)) break;
                } else {
                    probe_t0 = now;
                }
                spun_ns = 0;
            }
            if (k.armed && !was_armed && k.relapses + k.rearms <= GK_LINES) {   // before the probe's line: the lapse or relapse is why the next win sustains
                if (k.rearms != was_rearms) MLOG("GPU clock keeper: sustain armed again: a won probe after a lapse (re-arm %u)", k.rearms);
                else MLOG("GPU clock keeper: sustain armed: frames held %.1f ms again %.1f s after a won probe (relapse %u)", k.period * 1e3, k.relapse_s, k.relapses);
            }
            gk_log(ev, &k, gpu, why ? why : (cap_raised ? "the frame rate cap changed" : NULL), spun_ns / 1e6, now >= probe_t0 ? (now - probe_t0) / 1e9 : 0, pressure);   // before any sleep below: a won probe's line waited for the next longer hold, never written when none came
            if (!k.armed && was_armed && k.relapses + k.rearms <= GK_LINES) {
                if (k.t_block > now) MLOG("GPU clock keeper: sustain disarmed: %d sustains in a row were stepped out of within %.0f s; not armed again for %.0f s",
                                          GPU_KEEP_SUSTAIN_TRIES, GPU_KEEP_RELAPSE_NS / 1e9, k.block_ns / 1e9);
                else MLOG("GPU clock keeper: sustain disarmed: %.0f s at the shortest hold with nothing to keep up; the next won probe arms it again", GPU_KEEP_ARMED_NS / 1e9);
            }
            if (ev == GPU_KEEP_EV_SUSTAIN || (ev == GPU_KEEP_EV_WON && k.state == GPU_KEEP_SUSTAIN)) { probe_t0 = now; spun_ns = 0; }   // a sustain's own time and spinning
            else if (ev == GPU_KEEP_EV_SUSTAIN_END) spun_ns = 0;   // its total is logged; a probe that follows sets its own start
            if (nvn_gpu_keep_longer(&k)) {   // only while frames are held longer, where it would act: heat or Low Power Mode holding it back, logged as it starts and ends (the window's reasons come and go with the player, not logged)
                int h = gk_why_held(why);
                if (h != held && held_lines++ < GK_LINES * 2) {
                    if (h) MLOG("GPU clock keeper: held back: %s (thermal pressure %s); frames held %.1f ms, a frame's GPU time %.1f ms", why, gk_pressure_name(pressure), k.period * 1e3, gpu);
                    else MLOG("GPU clock keeper: no longer held back by heat or Low Power Mode (thermal pressure %s)", gk_pressure_name(pressure));
                }
                held = h;
            }
            if (!spin) {   // no probe or sustain: asleep at the shortest hold until a longer one, else until the next check (both looked at again under the lock: gpu_keep_note signals under it)
                if (ev == GPU_KEEP_EV_SUSTAIN_END && nvn_gpu_keep_longer(&k) && !nvn_gpu_keep_scripted(&k)) { next = 0; continue; }   // stepped out of a sustain: let the probe decide right away without a 200 ms idle gap
                pthread_mutex_lock(&g_gk_mu);
                if (atomic_load(&g_gk_stop) || nvn_gpu_keep_spin(&g_gk)) {}
                else if (!nvn_gpu_keep_longer(&g_gk) && !g_gk.armed) pthread_cond_wait(&g_gk_cv, &g_gk_mu);   // armed sustain is checked every 4 ticks at the shortest hold, until it starts or lapses (GPU_KEEP_ARMED_NS)
                else { struct timespec ts = {0, (long)(GK_TICK_NS * 4)}; pthread_cond_timedwait_relative_np(&g_gk_cv, &g_gk_mu, &ts); }
                pthread_mutex_unlock(&g_gk_mu);
            }
            next = spin ? now_ns() + GK_TICK_NS : 0;   // after a sleep, check again at once
            continue;
        }
        if (!spin) continue;
        if (gk_inflight() > 0) { usleep(500); continue; }   // the game's work keeps the GPU busy itself
        pthread_mutex_lock(&g_gk_mu);   // looked at under the lock mtl_gpu_keep_suspend's drain takes: a suspend that found no spin busy sees none start after it
        int abort_spin = atomic_load(&g_gk_stop) || atomic_load(&g_gk_susp) || atomic_load(&g_gk_hold) || atomic_load(&g_present_discard) || atomic_load(&g_gpu_lost) || g_gk.cap_raised || dm_gov_is_precooling() || (dm_gov_rail_flags() & NX_GOV_RAIL_SUPPRESS_GPU_ML) || (!nvn_gpu_keep_longer(&g_gk) && g_gk.state != GPU_KEEP_SUSTAIN);   // at the shortest hold only a sustain spins
        if (!abort_spin) g_gk_busy = 1;
        pthread_mutex_unlock(&g_gk_mu);
        if (abort_spin) { next = 0; continue; }
        NSError *err = nil;
        if (!gk_spin_once(&spun_ns, &err)) {
            pthread_mutex_lock(&g_gk_mu); g_gk_busy = 0; pthread_cond_broadcast(&g_gk_idle_cv); pthread_mutex_unlock(&g_gk_mu);
            atomic_store(&g_gk_on, 0); MLOG("[RED] GPU clock keeper: cannot encode spin command buffer; off");
            break;
        }
        pthread_mutex_lock(&g_gk_mu); g_gk_busy = 0; pthread_cond_broadcast(&g_gk_idle_cv); pthread_mutex_unlock(&g_gk_mu);
        if (err) {   // the keeper goes off; a revoked access or an out-of-memory error is the GPU's loss for the whole host (gpu_lost_check)
            MLOG("[RED] GPU clock keeper: spin command buffer failed (%s); off", err.localizedDescription.UTF8String);
            gpu_lost_check(err, "GPU clock keeper");
            atomic_store(&g_gk_on, 0);
            break;
        }
    } }
    dispatch_semaphore_signal(g_gk_done);
    return NULL;
}
static void gpu_keep_quit(void) {   // atexit and mtl_warm_stop (dm_gfx_quit_begin): no spin left running or committed as the process goes
    pthread_mutex_lock(&g_gk_mu);
    atomic_store(&g_gk_stop, 1);
    int wait = g_gk_started && !g_gk_joined;
    if (wait) g_gk_joined = 1;
    dispatch_semaphore_t done = wait ? g_gk_done : nil;
    if (g_gk_started) pthread_cond_broadcast(&g_gk_cv);
    pthread_mutex_unlock(&g_gk_mu);
    if (done && dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 200 * NSEC_PER_MSEC)))
        MLOG("GPU clock keeper: its thread did not stop within 200 ms at quit");
}
static void gpu_keep_init(void) {   // mtl_init_once, after the device (thread and kernel stay uncreated until a longer hold arrives)
    const char *e = getenv("DM_GPU_KEEP");
    if (e && !strcmp(e, "0")) { MLOG("GPU clock keeper: off (DM_GPU_KEEP=0)"); return; }
    g_gk.sustain = e && !strcmp(e, "sustain");
    atomic_store(&g_gk_on, 1);
    MLOG("GPU clock keeper: on%s; it keeps the GPU busy for a few seconds when frames are held longer than the shortest hold and their GPU time may not fit it at the lowered clock%s (DM_GPU_KEEP=0 turns it off%s)",
         g_gk.sustain ? " (DM_GPU_KEEP=sustain)" : "",
         g_gk.sustain ? ", and once the frames step back to the longer hold soon after a won probe, keeps the clock up at the shortest hold while the GPU stays loaded" : "",
         g_gk.sustain ? "" : ", DM_GPU_KEEP=sustain also keeps the clock up at the shortest hold after a relapse");
}
#else
static void gpu_keep_init(void) {}   // the Mac's only: an iPhone's heat and battery were not measured with it, and NX 18's iPhone has the clock kick, the present repeat and the rescue
static void gpu_keep_note(double period) { (void)period; }
static void gpu_keep_wake(void) {}
static void gpu_keep_quit(void) {}
void mtl_gpu_keep_suspend(int on) { (void)on; }
void mtl_gpu_keep_hold(int bit, int on) { (void)bit; (void)on; }
void mtl_set_present_cap_fps(int fps) { (void)fps; }
#endif
