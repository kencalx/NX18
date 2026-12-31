// nn::audio AudioRenderer (audren) -- in-process rendering: use the complete renderer the game's SDK ships with, no mixer of our own.
// Newer SDKs link the renderer server side (nn::audio::server: InfoUpdater / CommandGenerator ...) and the CPU version of the DSP command processing (nn::audio::dsp::CommandListProcessor:
// ADPCM / PCM decoding, resampling, mixing, reverb / delay / biquad / limiter / compressor ...) into the application, for the "CPU rendering + manual execution" mode (AudioRendererParameter
// +0x2c renderingDevice = 1 CPU, +0x30 executionMode = 1 manual). In this mode OpenAudioRenderer goes through the in-process DFC manager (CreateAudioRendererManagerByDfc),
// RequestUpdate is parsed in-process, and rendering happens on the CPU of whichever thread calls nn::audio::ExecuteAudioRendererRendering, which then signals the renderer event (the renderer's own: ar_open).
// A game can open more than one renderer, as on Horizon (Mario & Luigi: Brothership: one at 48 kHz and Unreal's mixer at 32 kHz): each gets its own
// state (ar_t), PCM blocks, render thread and output, and the sound card mixes them.
// The host does three things:
//   1. Takes over GetAudioRendererWorkBufferSize / OpenAudioRenderer: preserves the DSP service's work-buffer requirement, then runs the SDK's CPU + manual renderer.
//      The local SDK uses a different command format whose storage can exceed the service's budget; that backend storage is supplied by the host. Explicit CPU renderers keep the SDK contract;
//   2. A render thread (a guest thread started by the host): fills each returned 5 ms buffer, spacing fresh renders if the output returns several buffers together;
//   3. Takes over AudioRendererImpl::ExecuteAudioRendererRendering (reached through the PLT): generates commands and runs CommandListProcessor like the original,
//      then finds the DeviceSink command in the command list (a no-op for the CPU processor) and queues its six channels and a stereo fold, each clamped after mixing, for AudioOut to select for the current route (hle_audio.c).
// Command list format (SDK 16): header +0x04 command count, +0x08 mix buffer address, +0x10 buffer count, +0x14 samples per frame, +0x18 sample rate, commands from +0x20;
//   each command +0x00 magic 0xcafebabe, +0x04 enabled, +0x05 command ID (DeviceSink = 0x13), +0x06 size; DeviceSink +0x128 upsampler buffer, +0x130 input count, +0x134 input indices (s16).
#ifndef DM_TEST_AUDREN_SIMD
#include "hle.h"
#include <mach/mach.h>
#include <mach/mach_time.h>
#include <mach/thread_policy.h>
#include <errno.h>
#include <math.h>
#include <stdatomic.h>
#include <os/lock.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>
#else
#include <limits.h>
#include <math.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>
#ifndef DM_AUDIO_SINK_CHANNELS
#define DM_AUDIO_SINK_CHANNELS 8
#endif
enum { FRAME_MAX = 1024, RS_T = 16 };
typedef struct {
    _Alignas(16) int32_t up_buf[DM_AUDIO_SINK_CHANNELS * (15 + FRAME_MAX)];
    _Alignas(16) float up_fbuf[(FRAME_MAX + RS_T) * DM_AUDIO_SINK_CHANNELS];
    uint32_t up_pos;
} ar_t;
#endif
#if defined(__aarch64__)
#include <arm_neon.h>
#endif
#if defined(__APPLE__) && defined(__aarch64__) && defined(DM_ACCELERATE)
#include <Accelerate/Accelerate.h>
#endif
#ifndef M_PI
#define M_PI 3.14159265358979323846
#endif

#ifndef DM_TEST_AUDREN_SIMD
void *dm_guest_thread_spawn(void (*fn)(void *), void *arg, int prio, size_t stack_size);
void dm_guest_thread_join(void *tt);
void *dm_pcmout_open(int ch);
void dm_pcmout_close(void *k);
void dm_pcmout_start(void *k);
int dm_pcmout_append(void *k, void *b);
void *dm_pcmout_released(void *k);
void dm_pcmout_wait(void *k, int ms);
__attribute__((weak)) void dm_pcmout_wake(void *k) { (void)k; }
#include "audio_io.h"   // DM_AUDIO_IO_MS: the blocks in flight
#include "dm_gov.h"
#include "dm_spin.h"

// P_SIZE: bytes of the game's AudioRendererParameter copied before the two fields are changed. SDK 16's struct is 0x38 bytes; SDK 8's (Link's Awakening) has one more word,
// its revision at +0x38: copying only 0x38 left the revision uninitialized and the SDK rejected it (CheckValidRevision, Result 0x499). The SDK reads only its own size of the copy
enum { P_DEVICE = 0x2c, P_MODE = 0x30, P_SIZE = 0x40, WORK_PAGE = 0x1000, FRAME_MAX = 1024, RS_T = 16, NBUF = AUDIO_IO_BLOCKS_MAX };   // NBUF blocks made, audio_io_blocks of them in flight (audio_io.h)
static void *gsym(const char *n) { void *p = guest_sym(n); if (!p) die("audren: missing SDK symbol %s", n); return p; }
static void cpu_manual(uint8_t *dst, const uint8_t *src) { memcpy(dst, src, P_SIZE); *(int32_t *)(dst + P_DEVICE) = 1; *(int32_t *)(dst + P_MODE) = 1; }

static size_t ar_align(size_t n, size_t alignment) { return (n + alignment - 1) & ~(alignment - 1); }
// Horizon's renderer service budget, through renderer revision 15. Its command/state representation is independent of the application's SDK: an older client still uses the
// service's compact commands. The SDK's local server instead sizes its own CPU command structures, so forwarding its size inflates the guest's service requirement.
// Derived from the service's sizing and revision gates; checked against its isolated machine-code execution. No firmware code is needed at runtime. Unknown revisions retain
// the SDK requirement. SDK 8 keeps the public parameter revision at +0x38, while SDK 9+ uses +0x34 (the copied parameter holds both).
// dm_audren_work_size: the same for a parameter whose revision the caller found (SDK 1.3.1's 0x34-byte parameter has it at +0x30: audren:u, hle_audren_sv.c)
size_t dm_audren_work_size(const uint8_t *p, uint32_t revision) {
    if ((revision & 0xffffff) != 0x564552 || revision < 0x31564552 || revision > 0x3f564552) return 0;
    unsigned r = (revision >> 24) - 0x30;
    size_t n[11];
    for (int i = 0; i < 11; i++) {
        if (i == 8) { n[i] = p[0x20]; continue; }   // voice-drop is a byte; the following public-struct padding is not initialized
        int32_t v = ((const int32_t *)p)[i];
        if (v < 0 || v > 0x100000) return 0;   // bound arithmetic even if the caller supplied an invalid parameter
        n[i] = (size_t)v;
    }
    size_t mix = n[2], sub = n[3], voices = n[4], sinks = n[5], effects = n[6], perf = n[7], splitters = n[9], dest = n[10], mixes = sub + 1;
    size_t size = ar_align(((sinks + sub) * 0x3c0 + n[1] * 4) * (mix + 6), 64);
    size += ar_align(mix * 4, 64) + sub * 0x400 + mixes * 0x940 + ar_align(mixes * 8, 16);
    size += voices * 0x1d0 + ar_align(voices * (r >= 15 ? 0x238 : 0x220), 16) + ar_align(voices * 8, 16);
    if (r >= 2) {
        size_t graph = mixes * mixes * 4 + mixes * 12 + 2 * ar_align(mixes, 64) / 8 + ar_align(mixes * mixes, 64) / 8;
        size += ar_align(graph, 16);
        size += splitters * 0x20 + ar_align(dest * (r >= 12 ? (r >= 15 ? 0x130 : 8) : 0xe0), 16);
        if (r < 5) size += ar_align(dest * 4, 16);
    }
    size += (effects + voices * 4) * 0x20 + 0x50;
    if (r >= 12 && splitters && dest) size += ar_align(dest * (r >= 14 ? 0xe0 : 0x80), 64);
    size = ar_align(size + (r >= 9 ? effects * 0x80 : 0), 64);
    size += (sinks + sub) * 0x280 + effects * (r >= 9 ? 0x530 : 0x4b0) + sinks * 0x170 + voices * 0x100 + 0x40;
    if (perf) {
        size_t frame = (sub + voices + sinks + effects + 1) * (r >= 5 ? 0x18 : 0x10) + (r >= 5 ? 0x990 : 0x658);
        size += ar_align(frame * (perf + 1), 64) + 0xc0;
    }
    size_t commands = 0x18000;
    if (r >= 5) commands = effects * 0x540 + sub * 0x3f24 + sinks * 0x130 + dest * 0x360
        + voices * (splitters * 0x50 + (r >= 8 ? 0x284 : 0x250)) + (voices + sub + effects + sinks + 0x65) * 0x28 + 0x2c4;
    return ar_align(size + commands + 0x7e, WORK_PAGE);
}

// An SDK without the renderer in the process (SDK 1.3.1, Rayman Legends: Definitive Edition: no ExecuteAudioRendererRendering, only CreateAudioRendererManagerByHipc) is only the client of
// audren:u, which the host serves (hle_audren_sv.c). Its work size, open and close go to the SDK as the game called them: the SDK's own client talks to the service
static int ar_in_process(void) {
    static int v = -1;
    if (v < 0) { v = guest_sym("_ZN2nn5audio29ExecuteAudioRendererRenderingENS0_19AudioRendererHandleE") != NULL; if (!v) LOG("audren: the SDK has no renderer of its own: its client talks to audren:u, served by the host"); }
    return v;
}
static size_t ar_service_work_size(const uint8_t *p) {
    uint32_t revision = *(const uint32_t *)(p + 0x34);
    if ((revision & 0xffffff) != 0x564552) revision = *(const uint32_t *)(p + 0x38);
    return dm_audren_work_size(p, revision);
}
HLE_FORCE("_ZN2nn5audio30GetAudioRendererWorkBufferSizeERKNS0_22AudioRendererParameterE", "renderer work buffer: DSP service budget, with extra local CPU backend storage supplied by the host",
          size_t, h_ar_WorkSize, const uint8_t *param) {
    static size_t (*orig)(const uint8_t *); if (!orig) orig = gsym("_ZN2nn5audio30GetAudioRendererWorkBufferSizeERKNS0_22AudioRendererParameterE");
    if (!ar_in_process()) return orig(param);
    uint8_t p[P_SIZE]; cpu_manual(p, param); size_t n = orig(p);
    size_t service = *(int32_t *)(param + P_DEVICE) == 0 ? ar_service_work_size(p) : 0;
    size_t guest_n = service ? service : n;
    { static int once; if (!once++) LOG("audren: work buffer guest %#zx, local CPU/manual renderer %#zx", guest_n, n); }
    return guest_n;
}
// ---------- rendering and output ----------
// One renderer's state. Only the render thread and the updates of this renderer touch it, apart from the one lock over all renderers' rendering (g_render_mu). Until 2026-11-04 this was one set of
// globals: a second renderer's updates rendered catch-up frames into the first one's output queue, about 10% of its frames (Mario & Luigi: Brothership), and its own frames were never rendered otherwise
enum { CQ = 4, AR_MAX = 4, RENDER_MIN_NS = 4500000 };   // AR_MAX as g_rev below; RENDER_MIN_NS: the least spacing of the render thread's fresh renders after its prefill (render_main)
typedef struct {
    void *handle[2];                         // AudioRendererHandle (renderer object, client state); handle[0] NULL: a free slot
    uint8_t *sys;                            // its AudioRenderSystem, from its first render or update (ar_of_sys)
    _Atomic int open;
    void *render_tt;                         // the render thread (ThreadType from dm_guest_thread_spawn): Close joins it before the SDK tears the renderer down
    int16_t frame[FRAME_MAX * DM_AUDIO_SINK_CHANNELS]; int frame_n;   // the latest frame (six channels plus their stereo fold)
    _Atomic uint64_t frames, nonsilent, updates, renders, catchups;
    uint64_t last_r; int updated, fx_dirty;    // the render count at the last update, once there was one; whether the last update carried a new effect record
    _Atomic uint64_t last_out_ns;            // monotonic timestamp when a block was last rendered or queued to AudioOut
    int16_t cq[CQ][FRAME_MAX * DM_AUDIO_SINK_CHANNELS]; int cq_n[CQ]; uint32_t cq_head, cq_tail;   // output queue of catch-up frames
    pthread_mutex_t cq_mu; pthread_cond_t cq_cv;   // serializes catch-up publication, dequeue and fresh renders; wake on enqueue, dequeue or close
    pthread_mutex_t render_mu;                     // per-renderer render lock (PTHREAD_PRIO_INHERIT): serializes render thread vs catch-up on this renderer only
    // DM_AUDREN_CQ_FREE: a render in progress outside cq_mu, set and cleared under it (and cq_cv broadcast when cleared): fresh, the render thread's own; busy, an update's catch-up
    // frame into the slot at cq_tail, published (cq_tail++) when done. At most one of the two at a time, so renders keep the order cq_mu gave them
    int fresh, busy;
    void *pcmout;                            // active dm_pcmout handle owned by render_main, woken on close (protected by cq_mu)
    os_unfair_lock cu_lk;                    // DM_AUDREN_CQ_FREE: held by the update rendering the busy catch-up frame, so the render thread waiting for it lends it its priority
    os_unfair_lock upd_lk;                   // DM_AUDREN_UPDATER_RT: held by an update while the SDK's Update runs (and holds the update lock); the render thread takes it around its own
    const void *wired; size_t wired_n;       // DM_AUDREN_WIRE: the work buffer's pages wired at the open, unwired at Close
    const void *sys_wired; size_t sys_wired_n; // DM_AUDREN_WIRE: AudioRenderSystem header page wired on first render when outside work buffer
    int sys_wire_tried;
    int sink_logged;
    uint64_t r_sum, r_mx, r_tune_mx, r_cnt;  // per-renderer render timing accumulators (protected by render_mu)
    _Alignas(16) int32_t up_buf[DM_AUDIO_SINK_CHANNELS * (15 + FRAME_MAX)]; uint32_t up_pos;   // up_3_2's last samples and position
    _Alignas(16) float up_fbuf[(FRAME_MAX + RS_T) * DM_AUDIO_SINK_CHANNELS];   // pre-converted float32 staging (history + input) for up_3_2
    _Alignas(16) int32_t st[FRAME_MAX * DM_AUDIO_SINK_CHANNELS];      // per-renderer capture scratch (under render_mu)
    _Alignas(16) int32_t st_up[FRAME_MAX * DM_AUDIO_SINK_CHANNELS];   // distinct output avoids in-place copy in up_3_2
    int16_t pcm[NBUF][FRAME_MAX * DM_AUDIO_SINK_CHANNELS]; aout_buf bufs[NBUF];   // the blocks its output plays from (six channels plus their stereo fold): AudioOut queues only the pointer and copies the samples when the sound card asks (issue #1336)
} ar_t;
static ar_t g_ar[AR_MAX];
static pthread_mutex_t g_ar_mu = PTHREAD_MUTEX_INITIALIZER;   // the slots' handle/sys fields and one-time SDK/layout init
static void ar_mutex_init_pi(pthread_mutex_t *mu) {
    pthread_mutexattr_t attr;
    if (pthread_mutexattr_init(&attr) == 0) {
        (void)pthread_mutexattr_setprotocol(&attr, PTHREAD_PRIO_INHERIT);
        if (pthread_mutex_init(mu, &attr) == 0) { pthread_mutexattr_destroy(&attr); return; }
        pthread_mutexattr_destroy(&attr);
    }
    pthread_mutex_init(mu, NULL);
}
typedef struct {
    _Alignas(128) _Atomic int syms_ready;
    _Atomic int layout_done;
    _Atomic int hist_logged;
    char pad[128 - 3 * sizeof(_Atomic int)];
} ar_once_line_t;
_Static_assert(sizeof(ar_once_line_t) == 128, "ar_once_line_t 128B");
static ar_once_line_t g_ar_once_line_ __attribute__((aligned(128), used));
static __thread ar_t *t_ar;                  // the renderer this render thread drives
static int ar_index(const ar_t *a) { return (int)(a - g_ar); }
typedef union {
    struct {
        _Atomic uint32_t seq;
        _Atomic(uint8_t *) sys;
        _Atomic(ar_t *) ar;
    } v;
    char pad[128];
} ar_sys_hit_line_t;
_Static_assert(sizeof(ar_sys_hit_line_t) == 128, "ar_sys_hit_line_t 128B");
static ar_sys_hit_line_t g_ar_sys_hit_line_ __attribute__((aligned(128), used));
static void ar_sys_hit_set_locked(uint8_t *sys, ar_t *a) {
    uint32_t s = atomic_load_explicit(&g_ar_sys_hit_line_.v.seq, memory_order_relaxed);
    atomic_store_explicit(&g_ar_sys_hit_line_.v.seq, s + 1u, memory_order_relaxed);
    atomic_thread_fence(memory_order_release);
    atomic_store_explicit(&g_ar_sys_hit_line_.v.sys, sys, memory_order_relaxed);
    atomic_store_explicit(&g_ar_sys_hit_line_.v.ar, a, memory_order_relaxed);
    atomic_store_explicit(&g_ar_sys_hit_line_.v.seq, s + 2u, memory_order_release);
}
static void ar_sys_hit_clear_locked(const ar_t *a) {
    if (a && atomic_load_explicit(&g_ar_sys_hit_line_.v.ar, memory_order_relaxed) != a) return;
    ar_sys_hit_set_locked(NULL, NULL);
}
// The renderer an AudioRenderSystem belongs to, for the SDK's calls that name only that. A system not seen yet belongs to the one open renderer whose system is not known: the render thread
// names its system at its first render, right after the open, and a game's first updates can come before that (two updates 0.04 ms apart at start-up, below)
static ar_t *ar_of_sys(uint8_t *sys) {
    if (sys) {
        uint32_t s1 = atomic_load_explicit(&g_ar_sys_hit_line_.v.seq, memory_order_acquire);
        if ((s1 & 1u) == 0u) {
            uint8_t *cs = atomic_load_explicit(&g_ar_sys_hit_line_.v.sys, memory_order_relaxed);
            ar_t *ca = (cs == sys) ? atomic_load_explicit(&g_ar_sys_hit_line_.v.ar, memory_order_relaxed) : NULL;
            atomic_thread_fence(memory_order_acquire);
            if (ca && atomic_load_explicit(&g_ar_sys_hit_line_.v.seq, memory_order_relaxed) == s1) return ca;
        }
    }
    pthread_mutex_lock(&g_ar_mu);
    ar_t *found = NULL, *unknown = NULL; int nunknown = 0;
    for (int i = 0; i < AR_MAX && !found; i++) {
        if (g_ar[i].sys == sys) found = &g_ar[i];
        else if (g_ar[i].handle[0] && !g_ar[i].sys) { unknown = &g_ar[i]; nunknown++; }
    }
    if (!found && nunknown == 1) { found = unknown; found->sys = sys; }
    if (found && sys) ar_sys_hit_set_locked(sys, found);
    pthread_mutex_unlock(&g_ar_mu);
    return found;
}

// QoS alone does not give this producer a deadline: late wakeups drain the output even when mixing takes only 0.07 ms of a 5 ms block (upstream issue #3059, Ocarina of Time on an M4).
// The computation is a scheduling budget, not busy time. Output setup/teardown stay outside the real-time policy; the burst-refill pacing (RENDER_MIN_NS) is kept. The period stays
// 5 ms with DM_AUDIO_IO_MS too: fresh renders are still about one block apart, a callback's worth handed back at once is refilled at that spacing
static int render_rt(void) {
    const char *e = getenv("DM_AUDREN_RT");
    if (e && atoi(e) == 0) { LOG("audren: render thread keeps its default policy (DM_AUDREN_RT=0)"); return 0; }
    mach_timebase_info_data_t tb;
    kern_return_t kr = mach_timebase_info(&tb);
    if (kr == KERN_SUCCESS) {
        thread_time_constraint_policy_data_t p = {
            .period = (uint32_t)(5000000ull * tb.denom / tb.numer),
            .computation = (uint32_t)(1000000ull * tb.denom / tb.numer),
            .constraint = (uint32_t)(5000000ull * tb.denom / tb.numer), .preemptible = TRUE
        };
        kr = thread_policy_set(pthread_mach_thread_np(pthread_self()), THREAD_TIME_CONSTRAINT_POLICY, (thread_policy_t)&p, THREAD_TIME_CONSTRAINT_POLICY_COUNT);
    }
    LOG("%saudren: render thread time-constraint policy (requested period 5 ms, computation 1 ms) %s (%d)", kr == KERN_SUCCESS ? "" : "[RED] ",
        kr == KERN_SUCCESS ? "set" : "failed to set; keeping default policy", (int)kr);
    return kr == KERN_SUCCESS;
}
static void render_rt_end(void) {
    kern_return_t kr = thread_policy_set(pthread_mach_thread_np(pthread_self()), THREAD_STANDARD_POLICY, NULL, THREAD_STANDARD_POLICY_COUNT);
    if (kr != KERN_SUCCESS) LOG("[RED] audren: cannot restore render thread default policy (%d)", (int)kr);
}
static int audren_target_inflight(int base_inf, uint32_t *last_au, uint64_t *au_boost_until, uint64_t now) {
    uint32_t cur_au = *last_au;
#ifndef NX_DM_GOV_STRONG
    if (&dm_gov_telem_line_)
#endif
    {
        cur_au = atomic_load_explicit(&dm_gov_telem_line_.audio_underruns, memory_order_relaxed);
    }
    int boost = 0;
    if (cur_au != *last_au) {
        *au_boost_until = (now ? now : now_ns()) + 2000000000ull;
        *last_au = cur_au;
        boost = 1;
    } else if (*au_boost_until) {
        if ((now ? now : now_ns()) < *au_boost_until) boost = 1;
        else *au_boost_until = 0;
    }
    if (boost || dm_gov_shield_flags() != 0u || dm_thermal_fast() >= 2) {
        return base_inf + 2 <= NBUF ? base_inf + 2 : NBUF;
    }
    return base_inf;
}
static uint64_t audren_rt_comp_ns(uint64_t obs_ns) {
    int pfloor = (dm_gov_shield_flags() != 0u);
#ifdef NX_GOV_AHC_PCORE_FLOOR
    if (dm_gov_pcore_floor()) pfloor = 1;
#endif
    uint64_t comp_ns = obs_ns * 5ull / 2ull + 100000ull;
    if (pfloor && obs_ns > 250000ull) comp_ns = comp_ns * 3ull / 2ull;
    if (comp_ns < 250000ull) comp_ns = 250000ull;
    uint64_t max_comp_ns = pfloor ? 2000000ull : 1000000ull;
    if (comp_ns > max_comp_ns) comp_ns = max_comp_ns;
    if (!pfloor && obs_ns <= 320000ull && dm_gov_is_active() &&
        atomic_load_explicit(&dm_gov_ctrl_line_.rt_budget_delta_pct, memory_order_relaxed) <= -10 &&
        comp_ns > 600000ull) {
        comp_ns = 600000ull;
    }
    return comp_ns;
}
// The three load-time switches (Ocarina of Time's area loads: 88 ms of the output zero-padded behind one 102 ms render, NX18-X2.0 oot-load-hitch-2026-11-30.md section 3). Each is on
// unless set to 0; read once (a test resets them to -1)
static _Atomic int g_cq_free = -1, g_upd_rt = -1, g_wire = -1;   // the open reads all three before its render thread starts; atomic all the same (the render thread and the updates read them)
static int audren_sw(_Atomic int *v, const char *name, const char *off_line) {
    int m = atomic_load_explicit(v, memory_order_relaxed);
    if (m < 0) { const char *e = getenv(name); int want = !(e && *e && atoi(e) == 0); m = -1; if (atomic_compare_exchange_strong(v, &m, want) && !want) LOG("audren: %s=0: %s", name, off_line); m = atomic_load(v); }
    return m;
}
static int cq_free_on(void) { return audren_sw(&g_cq_free, "DM_AUDREN_CQ_FREE", "catch-up frames are rendered under the catch-up queue lock and fresh renders hold it, as before"); }
static int upd_rt_on(void) { return audren_sw(&g_upd_rt, "DM_AUDREN_UPDATER_RT", "the render thread waits for the update lock as before, lending the updating thread nothing"); }
static int wire_on(void) { return audren_sw(&g_wire, "DM_AUDREN_WIRE", "the renderer's work buffer is not wired, as before"); }
// DM_AUDREN_UPDATER_RT: the game thread in AudioRenderSystem::Update (the hook below) holds the SDK's update lock, which the render thread's command generation waits for. That
// thread runs at user-interactive like every guest thread, so during a load it queues for a core behind the loader's workers while the real-time render thread waits on it: the
// update lock is the guest's (ArbitrateLock), and a real-time waiter lends a guest owner nothing (its owner boost is DM_QOS_MAP's, class to class). So the hook holds a host lock of
// the renderer's (upd_lk, an os_unfair_lock) while the SDK's Update runs, and the render thread takes it, and lets it go, around its own taking of the update lock (render_once).
// While the render thread waits there, the kernel lends the owner its priority: on an M-series Mac a user-interactive owner went from 31 to 63 (the top of the user band) while a
// time-constraint waiter waited, and back to 31 after, its QoS class unchanged. The updater runs as before whenever the render thread is not waiting for it. Not a time-constraint
// policy for the updater's span: setting one takes a thread out of QoS for good (its class reads 0 after the standard policy comes back, and setting the class again is refused),
// so the game's audio thread would end at the default priority, below its user-interactive one. Nor a QoS override: it cannot lift a user-interactive thread. With
// DM_AUDREN_CQ_FREE the render thread waits for a catch-up render the same way, on cu_lk (render_main); without it, on cq_mu, a pthread mutex, which lends as well
// DM_AUDREN_WIRE: the renderer's work buffer (command generation and the CPU DSP read and write it every 5 ms; 0x2e7000 bytes in Ocarina of Time) wired for the renderer's life, so
// none of its pages is paged out and faulted back in behind a load's reads while the real-time render thread waits. Guest memory is file backed: an evicted page there is a read.
// Wave data is not covered (it is the game's, and much larger). A refused wire (a memory-lock limit) is one line and the pages are touched once instead. g_wire_lock / g_wire_unlock: a test's
static int (*g_wire_lock)(const void *, size_t), (*g_wire_unlock)(const void *, size_t);
static int wire_range(const void *p, size_t n, const void **wp, size_t *wn) {   // the whole pages under [p, p + n): 1 wired
    *wp = NULL; *wn = 0;
    if (!p || !n || !wire_on()) return 0;
    uintptr_t pg = (uintptr_t)getpagesize(), lo = (uintptr_t)p & ~(pg - 1), hi = ((uintptr_t)p + n + pg - 1) & ~(pg - 1);
    if ((g_wire_lock ? g_wire_lock : mlock)((const void *)lo, hi - lo)) {
        static int said; if (!said++) LOG("audren: the renderer's work buffer %p+%#zx could not be wired (errno %d): its pages are touched once instead", p, n, errno);
        for (uintptr_t a = lo; a < hi; a += pg) (void)*(volatile const uint8_t *)a;
        return 0;
    }
    *wp = (const void *)lo; *wn = hi - lo;
    static int said; if (!said++) LOG("audren: the renderer's work buffer %p+%#zx wired while the renderer is open (DM_AUDREN_WIRE)", p, n);
    return 1;
}
static void wire_drop(const void *p, size_t n) { if (p && n) (void)(g_wire_unlock ? g_wire_unlock : munlock)(p, n); }

static void render_main(void *arg) {
    ar_t *a = arg; t_ar = a;
    void (*exec)(void *, void *) = gsym("_ZN2nn5audio29ExecuteAudioRendererRenderingENS0_19AudioRendererHandleE");
    void *out = dm_pcmout_open_sink();
    pthread_mutex_lock(&a->cq_mu); a->pcmout = out; pthread_mutex_unlock(&a->cq_mu);
    aout_buf *free_list[NBUF]; int nfree = NBUF;
    for (int i = 0; i < NBUF; i++) { a->bufs[i] = (aout_buf){.ptr = a->pcm[i], .cap = sizeof a->pcm[i], .size = 0}; free_list[i] = &a->bufs[i]; }
    dm_pcmout_start(out);
    // In flight: 4 blocks, or with DM_AUDIO_IO_MS the device callback's worth and two more (audio_io_blocks), taken again at each block: a route change can grant another buffer
    int inflight = audio_io_blocks(dm_audio_io_frames());
    LOG("audren: render thread %d started (%d buffers in flight, paced by the output)", ar_index(a), inflight);
    // A device callback can hand back several blocks at once (always with DM_AUDIO_IO_MS past 5 ms). Rendering them back to back bunched the SDK's renderer events before the
    // game could update, which then rendered catch-up frames, heard as crackle (upstream issue #2981, Animal Crossing: New Horizons). After the first blocks in flight (prefill),
    // fresh renders are at least RENDER_MIN_NS apart, a little under a block's 5 ms so the renderer still keeps ahead of the output; queued catch-up output does not wait
    uint64_t next_exec = 0;
    int prefill = inflight;
    int rt = render_rt();
    uint32_t last_au = 0;
    uint64_t au_boost_until = 0;
    uint64_t last_comp_ns = 1000000ull;
    uint64_t next_rt_tune = 200;
    while (atomic_load(&a->open)) {
        int base_inf = audio_io_blocks(dm_audio_io_frames());
        inflight = audren_target_inflight(base_inf, &last_au, &au_boost_until, 0);
        uint64_t r_now = atomic_load_explicit(&a->renders, memory_order_relaxed);
        if (rt && r_now >= next_rt_tune) {
            pthread_mutex_lock(&a->render_mu);
            uint64_t obs_ns = a->r_tune_mx;
            a->r_tune_mx = 0;
            pthread_mutex_unlock(&a->render_mu);
            next_rt_tune = r_now + 400;
            if (obs_ns > 0) {
                uint64_t comp_ns = audren_rt_comp_ns(obs_ns);
                uint64_t diff = comp_ns > last_comp_ns ? comp_ns - last_comp_ns : last_comp_ns - comp_ns;
                if (diff >= 100000ull) {
                    mach_timebase_info_data_t tb;
                    if (mach_timebase_info(&tb) == KERN_SUCCESS) {
                        thread_time_constraint_policy_data_t p = {
                            .period = (uint32_t)(5000000ull * tb.denom / tb.numer),
                            .computation = (uint32_t)(comp_ns * tb.denom / tb.numer),
                            .constraint = (uint32_t)(5000000ull * tb.denom / tb.numer),
                            .preemptible = TRUE
                        };
                        if (thread_policy_set(pthread_mach_thread_np(pthread_self()), THREAD_TIME_CONSTRAINT_POLICY, (thread_policy_t)&p, THREAD_TIME_CONSTRAINT_POLICY_COUNT) == KERN_SUCCESS)
                            last_comp_ns = comp_ns;
                    }
                }
            }
        }
        while (NBUF - nfree >= inflight) {   // wait for the output to hand a block back (silent sink / sound card, one every 5 ms); it signals each release, so the thread sleeps until then (it used to poll every 1 ms)
            aout_buf *b = dm_pcmout_released(out);
            if (b) { free_list[nfree++] = b; continue; }
            dm_pcmout_wait(out, 10);
            if (!atomic_load(&a->open)) break;
        }
        if (NBUF - nfree >= inflight) break;
        pthread_mutex_lock(&a->cq_mu);
        while (!prefill && a->cq_head == a->cq_tail && atomic_load(&a->open)) {   // an update's catch-up frame (or Close) wakes it
            uint64_t now = now_ns();
            if (now >= next_exec) break;
            struct timespec delay = { .tv_nsec = (long)(next_exec - now) };
            pthread_cond_timedwait_relative_np(&a->cq_cv, &a->cq_mu, &delay);
        }
        // DM_AUDREN_CQ_FREE: an update's catch-up frame being rendered (busy) comes before any newer frame: with nothing queued the thread waits for it to be published (it was
        // blocked on cq_mu for that whole render before), and frames already queued play meanwhile
        // It waits on cu_lk, which the update holds through that render, so the wait lends the update this thread's priority as waiting on cq_mu did; then on cq_cv for the moment
        // between the render's end and its publication
        int cqf = cq_free_on();
        while (cqf && a->busy && a->cq_head == a->cq_tail && atomic_load(&a->open)) {
            pthread_mutex_unlock(&a->cq_mu); os_unfair_lock_lock(&a->cu_lk); os_unfair_lock_unlock(&a->cu_lk); pthread_mutex_lock(&a->cq_mu);
            if (a->busy && a->cq_head == a->cq_tail && atomic_load(&a->open)) pthread_cond_wait(&a->cq_cv, &a->cq_mu);
        }
        if (!atomic_load(&a->open)) { pthread_mutex_unlock(&a->cq_mu); break; }
        const int16_t *src; int got;
        int queued = a->cq_head != a->cq_tail;
        if (queued) {   // play queued catch-up output first; checked again after the wait, before a newer frame is rendered
            uint32_t slot = a->cq_head % CQ;
            src = a->cq[slot]; got = a->cq_n[slot];
        } else {
            next_exec = now_ns() + RENDER_MIN_NS;
            a->frame_n = 0;
            // DM_AUDREN_CQ_FREE: rendered with cq_mu released, fresh keeping updates' catch-up checks and their records of the render count out until it is done, as holding cq_mu did
            if (cqf) { a->fresh = 1; pthread_mutex_unlock(&a->cq_mu); }
            exec(a->handle[0], a->handle[1]);   // SDK: generate commands → CPU processing (output taken in the host takeover) → signal the game's renderer event
            if (cqf) { pthread_mutex_lock(&a->cq_mu); a->fresh = 0; pthread_cond_broadcast(&a->cq_cv); }
            src = a->frame; got = a->frame_n;
        }
        int n = got ? got : 240;
        aout_buf *b = free_list[--nfree];
        size_t bytes = (size_t)n * DM_AUDIO_SINK_CHANNELS * sizeof(int16_t);
        if (got) memcpy(b->ptr, src, bytes); else memset(b->ptr, 0, bytes);
        b->size = bytes;
        if (queued) { a->cq_head++; pthread_cond_broadcast(&a->cq_cv); }   // the slot is free for an update's next catch-up frame only once its PCM is copied
        pthread_mutex_unlock(&a->cq_mu);
        if (!dm_pcmout_append(out, b)) free_list[nfree++] = b;
        else { atomic_store_explicit(&a->last_out_ns, now_ns(), memory_order_release); if (prefill) prefill--; }
    }
    if (rt) render_rt_end();
    pthread_mutex_lock(&a->cq_mu); a->pcmout = NULL; pthread_mutex_unlock(&a->cq_mu);
    dm_pcmout_close(out);   // the output would otherwise keep its sound card callback or silent sink running and hold one of the AudioOut slots after the renderer closes
}

// Both OpenAudioRenderer forms: CPU rendering + manual execution, then the host's render thread. With the event the game waits on it, which each render signals; without it the
// game paces its updates itself (Balatro: LÖVE's OpenAL Soft) and still needs the renderer to run every 5 ms: the form without an event used to start no render thread, so only the
// game's updates rendered (catch-up frames, which nothing played) and the game was silent.
// SDK 17.5.3's event form opens the renderer by calling the form without one through the PLT (sdk+0x1e489c, ROMANCE OF THE THREE KINGDOMS 8 REMAKE), which the loader binds to the
// hook below since that form has one (Balatro): the inner call started the render thread before the event form had created its event, and the outer call then logged a second
// renderer. The inner call (t_in_open) goes straight to the SDK with the host's copy of the parameter, as it did before the form without an event was hooked
static __thread int t_in_open;
// The renderer's own event (the write end the service keeps on Horizon). Every SDK's DSP open keeps no pointer to the game's SystemEventType: it stores NULL in the handle's event
// slot (SDK 3 sdk+0x17e004, SDK 12 sdk+0x4d2b4: handle[1]; SDK 18: *handle[1]) and attaches the service's readable handle to the game's object. The CPU + manual open the host
// substitutes stores the object in that slot instead (SDK 3 sdk+0x17dffc, SDK 12 sdk+0x4d274), and ExecuteAudioRendererRendering signals it after every render, so the game's
// object had to outlive the renderer, which Horizon never asks of it. LEGO Star Wars: The Skywalker Saga (SDK 12) passes one on its stack, Little Nightmares (SDK 3) reuses its
// memory, and the render thread's first SignalSystemEvent aborted on a state byte (+0x28) that was no longer the event's. The SDK now gets one of these, alive until Close
static struct { void *obj; uint8_t ev[0x80] __attribute__((aligned(16))); } g_rev[4];   // obj: the renderer (handle[0]) it belongs to, NULL when free
static pthread_mutex_t g_rev_mu = PTHREAD_MUTEX_INITIALIZER;
static void *rev_take(void) {
    pthread_mutex_lock(&g_rev_mu); void *ev = NULL;
    for (int i = 0; i < 4 && !ev; i++) if (!g_rev[i].obj) { g_rev[i].obj = (void *)1; memset(g_rev[i].ev, 0, sizeof g_rev[i].ev); ev = g_rev[i].ev; }
    pthread_mutex_unlock(&g_rev_mu); return ev;
}
static void rev_set(void *ev, void *obj) {   // obj NULL frees the slot
    pthread_mutex_lock(&g_rev_mu);
    for (int i = 0; i < 4; i++) if (g_rev[i].ev == ev) g_rev[i].obj = obj;
    pthread_mutex_unlock(&g_rev_mu);
}
static void *rev_find(void *obj) {
    pthread_mutex_lock(&g_rev_mu); void *ev = NULL;
    for (int i = 0; i < 4 && !ev; i++) if (g_rev[i].obj == obj) ev = g_rev[i].ev;
    pthread_mutex_unlock(&g_rev_mu); return ev;
}
static Result ar_open(void **handle, void *ev, const uint8_t *param, void *work, size_t sz, void *ra) {
    static Result (*orig_ev)(void **, void *, const uint8_t *, void *, size_t), (*orig)(void **, const uint8_t *, void *, size_t);
    if (!orig_ev) orig_ev = gsym("_ZN2nn5audio17OpenAudioRendererEPNS0_19AudioRendererHandleEPNS_2os11SystemEventERKNS0_22AudioRendererParameterEPvm");
    if (!orig) orig = gsym("_ZN2nn5audio17OpenAudioRendererEPNS0_19AudioRendererHandleERKNS0_22AudioRendererParameterEPvm");
    if (t_in_open || !ar_in_process()) return ev ? orig_ev(handle, ev, param, work, sz) : orig(handle, param, work, sz);
    uint8_t p[P_SIZE]; cpu_manual(p, param);
    LOG("audren: OpenAudioRenderer%s rate %d samples per frame %d mix buffers %d submixes %d voices %d sinks %d effects %d splitters %d (original device %d mode %d → CPU / manual) work buffer %p+%#zx",
        ev ? "" : " (no event)", *(int32_t *)param, *(int32_t *)(param + 4), *(int32_t *)(param + 8), *(int32_t *)(param + 0xc), *(int32_t *)(param + 0x10), *(int32_t *)(param + 0x14),
        *(int32_t *)(param + 0x18), *(int32_t *)(param + 0x24), *(int32_t *)(param + P_DEVICE), *(int32_t *)(param + P_MODE), work, sz);
    // The application's buffer follows the DSP service contract; the local server's larger CPU command representation is a backend cost. Keep a full-size caller buffer
    // when it fits the backend, otherwise supply the backend storage here. The nested no-event open receives this same buffer and starts no second thread.
    void *owned = NULL;
    if (*(int32_t *)(param + P_DEVICE) == 0 && work && !((uintptr_t)work & (WORK_PAGE - 1)) && sz >= WORK_PAGE && !(sz & (WORK_PAGE - 1))) {
        size_t (*size)(const uint8_t *) = gsym("_ZN2nn5audio30GetAudioRendererWorkBufferSizeERKNS0_22AudioRendererParameterE");
        size_t need = size(p);
        size_t service = ar_service_work_size(p), guest_need = service ? service : need;
        if (sz < guest_need) { LOG("[RED] audren: work buffer %#zx is smaller than the service requirement %#zx", sz, guest_need); return RES_FAIL; }
        if (need > sz) {
            if (posix_memalign(&owned, WORK_PAGE, need)) { LOG("[RED] audren: cannot allocate local renderer work buffer %#zx", need); return RES_FAIL; }
            memset(owned, 0, need); work = owned; sz = need;
            LOG("audren: host backs local renderer work buffer %p+%#zx", work, sz);
        }
    }
    // A game that opens a CPU renderer itself gets the SDK's contract: the SDK keeps its event, as on Horizon. The nested open (t_in_open) gets the outer open's event
    void *sev = ev && *(int32_t *)(param + P_DEVICE) == 0 ? rev_take() : NULL;
    if (ev && *(int32_t *)(param + P_DEVICE) == 0 && !sev) LOG("[RED] audren: all renderer events in use: the SDK keeps the game's event, which must then outlive the renderer");
    t_in_open = 1; Result r = ev ? orig_ev(handle, sev ? sev : ev, p, work, sz) : orig(handle, p, work, sz); t_in_open = 0;
    if (r) { free(owned); rev_set(sev, NULL); LOG("[RED] audren: SDK OpenAudioRenderer failed %#x", r); return r; }
    if (owned) objmap_put(handle[0], owned);   // Close releases it only after the render thread and the SDK have finished with it
    // The renderer event as the service gives it. With the DSP service (device 0, what the game asked for) OpenAudioRenderer attaches the service's kernel event (auto-clear,
    // AttachReadableHandleToSystemEvent); with CPU + manual it creates a local one instead (CreateSystemEvent(ev, AutoClear, false), SDK 4: sdk+0x190b6c). A signal of a local
    // auto-clear event wakes only its highest-priority waiter, a kernel event wakes every waiter (each tries ResetSignal). Donkey Kong Country: Tropical Freeze waits on it from
    // two threads: its audio thread (priority 29) every frame, and the main thread while CAudioMemoryPool::Shutdown detaches a pool as a level loads (main+0x6fa8c); the audio
    // thread took every wake and the main thread waited forever. So the renderer's own event becomes a kernel event (auto-clear), and the game's object gets a copy of its
    // readable handle, managed by the game as the service's copied handle is: the game may destroy or reuse its object at any time, and the renderer never touches it again
    if (ev && *(int32_t *)(param + P_DEVICE) == 0) {
        static void (*destroy)(void *); if (!destroy) destroy = gsym("_ZN2nn2os18DestroySystemEventEPNS0_15SystemEventTypeE");
        if (sev) {
            static void (*attach)(void *, uint32_t, int, int); static uint32_t (*getr)(const void *);
            if (!attach) { attach = gsym("_ZN2nn2os33AttachReadableHandleToSystemEventEPNS0_15SystemEventTypeEjbNS0_14EventClearModeE");
                           getr = gsym("_ZN2nn2os30GetReadableHandleOfSystemEventEPKNS0_15SystemEventTypeE"); }
            destroy(sev); hle_bind_system_event(sev, 1);
            attach(ev, hle_dup_readable_handle(getr(sev)), 1, 1);   // managed (the game's DestroySystemEvent closes its copy), EventClearMode_AutoClear
            rev_set(sev, handle[0]);
        } else { destroy(ev); hle_bind_system_event(ev, 1); }   // no free renderer event: the earlier behaviour, which needs the game's object to live
    }
    module_t *m = module_of(ra);
    (void)cq_free_on(); (void)upd_rt_on();   // the switches read before the render thread starts
    const void *wp; size_t wn; wire_range(work, sz, &wp, &wn);   // DM_AUDREN_WIRE: the buffer the SDK renders in (the host's own when it backs it), before the render thread starts
    pthread_mutex_lock(&g_ar_mu);
    ar_t *a = NULL;
    for (int i = 0; i < AR_MAX && !a; i++) if (!g_ar[i].handle[0]) a = &g_ar[i];
    if (a) {   // the slot's old contents are of a closed renderer, whose thread has ended; memset leaves no lock held
        memset(a, 0, sizeof *a);
        ar_mutex_init_pi(&a->cq_mu); pthread_cond_init(&a->cq_cv, NULL);
        ar_mutex_init_pi(&a->render_mu);
        a->handle[0] = handle[0]; a->handle[1] = handle[1]; a->wired = wp; a->wired_n = wn; atomic_store(&a->open, 1);
    }
    pthread_mutex_unlock(&g_ar_mu);
    LOG("audren: renderer %d opened from %s+%#llx", a ? ar_index(a) : -1, m ? m->name : "host", m ? (unsigned long long)((uint8_t *)ra - m->base) : 0ULL);
    if (!a) { wire_drop(wp, wn); LOG("[RED] audren: more than %d renderers: this one is not rendered", AR_MAX); return r; }
    a->render_tt = dm_guest_thread_spawn(render_main, a, 9, 0x10000);
    return r;
}
HLE_FORCE("_ZN2nn5audio17OpenAudioRendererEPNS0_19AudioRendererHandleEPNS_2os11SystemEventERKNS0_22AudioRendererParameterEPvm", "open the renderer (with event): CPU rendering + manual execution, the host starts a render thread",
          Result, h_ar_Open, void **handle, void *ev, const uint8_t *param, void *work, size_t sz) { return ar_open(handle, ev, param, work, sz, __builtin_return_address(0)); }
HLE_FORCE("_ZN2nn5audio17OpenAudioRendererEPNS0_19AudioRendererHandleERKNS0_22AudioRendererParameterEPvm", "open the renderer (no event): CPU rendering + manual execution, the host starts a render thread",
          Result, h_ar_Open0, void **handle, const uint8_t *param, void *work, size_t sz) { return ar_open(handle, NULL, param, work, sz, __builtin_return_address(0)); }
HLE_FORCE("_ZN2nn5audio18CloseAudioRendererENS0_19AudioRendererHandleE", "close the renderer: stop the host render thread first, then hand over to the SDK", void, h_ar_Close, void *obj, void *state) {
    static void (*orig)(void *, void *); if (!orig) orig = gsym("_ZN2nn5audio18CloseAudioRendererENS0_19AudioRendererHandleE");
    if (!ar_in_process()) { orig(obj, state); return; }
    // Join the render thread first (it checks open every round and at most every 10 ms while waiting for the output): it may be inside exec(), which uses the renderer the SDK is about to free.
    // A fixed 20 ms sleep used to stand in for this, and a renderer reopened inside that window ran a second thread over the first one's blocks
    ar_t *a = NULL;
    pthread_mutex_lock(&g_ar_mu);
    for (int i = 0; i < AR_MAX && !a; i++) if (g_ar[i].handle[0] == obj) a = &g_ar[i];
    pthread_mutex_unlock(&g_ar_mu);
    if (a && a->render_tt) {   // open cleared under cq_mu: the render thread's pacing wait and an update's wait for queue space both see it
        pthread_mutex_lock(&a->cq_mu);
        atomic_store(&a->open, 0);
        pthread_cond_broadcast(&a->cq_cv);
        void *wake_out = a->pcmout;
        while (a->busy) pthread_cond_wait(&a->cq_cv, &a->cq_mu);   // DM_AUDREN_CQ_FREE: an update's catch-up render outside cq_mu ends before the SDK frees the renderer
        pthread_mutex_unlock(&a->cq_mu);
        if (wake_out && dm_pcmout_wake) dm_pcmout_wake(wake_out);
        dm_guest_thread_join(a->render_tt);
        a->render_tt = NULL;
    }
    void *owned = objmap_del(obj), *sev = rev_find(obj);
    orig(obj, state);
    if (a) {
        wire_drop(a->wired, a->wired_n); a->wired = NULL; a->wired_n = 0;
        wire_drop(a->sys_wired, a->sys_wired_n); a->sys_wired = NULL; a->sys_wired_n = 0; a->sys_wire_tried = 0;
    }   // before the buffer goes back to the game (or is freed below)
    free(owned);
    if (a) {
        pthread_mutex_lock(&g_ar_mu);
        ar_sys_hit_clear_locked(a);
        a->handle[0] = NULL; a->sys = NULL;
        pthread_mutex_destroy(&a->render_mu);
        pthread_mutex_destroy(&a->cq_mu);
        pthread_cond_destroy(&a->cq_cv);
        pthread_mutex_unlock(&g_ar_mu);
    }
    if (sev) {   // the SDK's Close does not touch the event (SDK 3 to 18); destroying it closes the renderer's ends, and the game's copied read end stays the game's
        static void (*destroy)(void *); if (!destroy) destroy = gsym("_ZN2nn2os18DestroySystemEventEPNS0_15SystemEventTypeE");
        destroy(sev); rev_set(sev, NULL);
    }
}

// DeviceSink input mix buffers → int16 stereo. The command ID is 0x13 in SDK 16; SDK 20 inserted a command before it, making it 0x14 (written at sdk+0x233f44); SDK 8 (Link's Awakening)
//   has four fewer commands before it, making it 0x10. The layout is the same in all three: 0x148 bytes, +0x20 device name ("MainAudioOut"), +0x128 upsample buffer, +0x130 input count,
//   +0x134 input indices. render_once sets the ID by layout; when the first full command list has no command with that ID, its one 0x148-byte command with 1 to 6 inputs is the sink
//   (without this, Link's Awakening rendered every frame and played silence: the music and sound effects never reached the output, only the movies' own AudioOut did)
// SDK 6 (Fire Emblem: Three Houses, CommandListProcessor::Process at sdk+0xaaa00) lays out the command header differently: +0x04 size (s16), +0x06 command ID (s16), +0x10 enabled (u8),
//   where SDK 8–20 have +0x04 enabled (u8), +0x05 ID (u8), +0x06 size (s16); DeviceSink is ID 16 there (its case in Process is a no-op). Walked with the newer header, the first command's ID
//   was taken as its size, the second "command" had no magic and the game was silent. The first list that walks in a supported layout decides the header; an incomplete startup list decides nothing
// SDK 21 (Rhythm Heaven Groove, CommandListProcessor::Process at sdk+0x24fd50) has no magic: +0x00 enabled (bit 0), +0x01 command ID (u8), +0x02 size (s16), +0x04 estimated time, +0x08 node ID,
//   and every command body sits 8 bytes earlier. DeviceSink is still ID 0x14 but 0x140 bytes (written at sdk+0x23a7b0): +0x18 device name, +0x120 upsample buffer, +0x128 input count, +0x12c input
//   indices. Walked as SDK 20, the first command's enabled / ID / size bytes read as a magic of 0x181901 and the game was silent. With no magic, that walk must stay inside the generated list
// SDK 4.4.0 (Mario Kart 8 Deluxe, GenerateDeviceSinkCommand at sdk+0x19e690) has the SDK 6 header, and its DeviceSink is ID 0xf and 0x130 bytes: +0x14 device name, +0x118 upsample buffer,
//   +0x120 input count, +0x124 input indices as bytes (s8). No 0x148-byte command, so the first full command list's one 0x130-byte command with 1 to 6 inputs is the sink (g_sink4)
// SDK 5.4.0 (Bastion, GenerateDeviceSinkCommand at sdk+0x233890) has the SDK 6 header and SDK 4's DeviceSink (ID 0xf, the same offsets), but 0x138 bytes with the input indices as s16
//   (g_sink5). Its first list holds two commands, the first of ID 0x14 and 0x14 bytes, so it walks in the SDK 8–20 layout too (ID read as size): a list that walks in more than one
//   layout decides nothing either
static int g_sink_id = 0x13, g_hdr6, g_hdr21, g_sink4, g_sink5;
// Probing the wrong layout can advance by an unaligned size: decode wire fields without typed loads.
static int cmd_size(const uint8_t *q) { int16_t n; memcpy(&n, q + (g_hdr21 ? 2 : g_hdr6 ? 4 : 6), sizeof n); return n; }
static int cmd_id(const uint8_t *q) { int16_t id; if (g_hdr21) return q[1]; if (g_hdr6) { memcpy(&id, q + 6, sizeof id); return id; } return q[5]; }
static int cmd_on(const uint8_t *q) { return g_hdr21 ? q[0] & 1 : g_hdr6 ? q[0x10] : q[4]; }
static int cmd_ok(const uint8_t *q, const uint8_t *end) {
    size_t header = g_hdr21 ? 0x10 : g_hdr6 ? 0x11 : 8;
    if (q > end || (size_t)(end - q) < header) return 0;
    if (!g_hdr21) { uint32_t magic; memcpy(&magic, q, sizeof magic); if (magic != 0xcafebabeu) return 0; }
    int n = cmd_size(q);
    return n >= (int)header && (size_t)n <= (size_t)(end - q);
}
static int sink_body(void) { return g_hdr21 ? -8 : 0; }   // where DeviceSink's fields sit relative to SDK 8–20
static int cmd_walks(const uint8_t *cl, uint32_t ncmd, const uint8_t *end) {
    const uint8_t *q = cl + 0x20;
    for (uint32_t i = 0; i < ncmd; i++) { if (!cmd_ok(q, end)) return 0; q += cmd_size(q); }
    return 1;
}
// A renderer at 32 kHz (DRAGON QUEST VII Reimagined: 160 samples per 5 ms frame) has its DeviceSink upsampled to the output's 48 kHz by the SDK's upsampler, which AudioRenderSystem::
//   SetUpRenderResourceSet allocates only for the DSP (SDK 19: sdk+0x21eb6c, sample rate 0x7d00 and rendering device +0x48 == 0). With the host's CPU rendering there is no
//   UpsamplerManager, and the sink's command generation (GenerateSinkCommands, sdk+0x225a80) called Allocate on null and crashed in its mutex. The takeover below answers "no upsampler"
//   for a null manager (the generator then skips the upsample command, sdk+0x225b40), and the host upsamples the stereo downmix 3:2 itself: a windowed sinc (Blackman, 16 taps, cutoff 0.9 of
//   the input's Nyquist) in three phases, evaluated 8 input samples late so every tap is known, with the last 15 samples kept across frames
HLE_FORCE("_ZN2nn5audio6server16UpsamplerManager8AllocateEv", "upsampler for a DeviceSink below 48 kHz: none with CPU rendering (no manager), the host resamples its output",
          void *, h_up_Allocate, void *mgr) {
    static void *(*orig)(void *); if (!orig) orig = gsym("_ZN2nn5audio6server16UpsamplerManager8AllocateEv");
    return mgr ? orig(mgr) : NULL;
}
#endif /* !DM_TEST_AUDREN_SIMD */

// Channel order front-left front-right center LFE back-left back-right; 6 -> 2 with the system default downmix coefficients (front 1.0, center 0.707, LFE 0.251, back 0.707, Q15)
enum { AUDREN_CF = 32768, AUDREN_CC = 23167, AUDREN_CL = 8224, AUDREN_CB = 23167 };

#if defined(DM_TEST_AUDREN_SIMD) || !defined(__aarch64__)
static void audren_mix_frame_scalar(int32_t *st, const int32_t *const ch[6], uint32_t k, uint32_t samples) {
    for (uint32_t s = 0; s < samples; s++) {
        int32_t *f = st + DM_AUDIO_SINK_CHANNELS * s;
        if (k >= 6) {
            int32_t c0 = ch[0][s], c1 = ch[1][s], c2 = ch[2][s], c3 = ch[3][s], c4 = ch[4][s], c5 = ch[5][s];
            f[0] = c0; f[1] = c1; f[2] = c2; f[3] = c3; f[4] = c4; f[5] = c5;
            // Keep the existing stereo operation order, including the 32 kHz resampler: mix before resampling and clamp last.
            // Folding the clamped surround samples after an HDMI -> stereo switch loses cancellation between channels.
            int64_t c = (int64_t)c2 * AUDREN_CC + (int64_t)c3 * AUDREN_CL;
            f[6] = (int32_t)(((int64_t)c0 * AUDREN_CF + c + (int64_t)c4 * AUDREN_CB) >> 15);
            f[7] = (int32_t)(((int64_t)c1 * AUDREN_CF + c + (int64_t)c5 * AUDREN_CB) >> 15);
        } else {
            int32_t l = ch[0][s], r = k > 1 ? ch[1][s] : l;
            f[0] = l; f[1] = r; f[2] = 0; f[3] = 0; f[4] = 0; f[5] = 0; f[6] = l; f[7] = r;
        }
    }
}
static uint64_t audren_clamp_s16_scalar(int16_t *dst, const int32_t *st, uint32_t n_elems) {
    uint64_t loud = 0;
    for (uint32_t s = 0; s < n_elems; s++) {
        int32_t v = st[s];
        v = v > 32767 ? 32767 : v < -32768 ? -32768 : v;
        dst[s] = (int16_t)v;
        loud |= (uint64_t)(uint16_t)(int16_t)v;
    }
    return loud;
}

static uint64_t audren_mix_and_clamp_s16_scalar(int16_t *dst, const int32_t *const ch[6], uint32_t k, uint32_t samples) {
    uint64_t loud = 0;
    for (uint32_t s = 0; s < samples; s++) {
        int16_t *f = dst + DM_AUDIO_SINK_CHANNELS * s;
        if (k >= 6) {
            int32_t c0 = ch[0][s], c1 = ch[1][s], c2 = ch[2][s], c3 = ch[3][s], c4 = ch[4][s], c5 = ch[5][s];
            int64_t c = (int64_t)c2 * AUDREN_CC + (int64_t)c3 * AUDREN_CL;
            int32_t v[8] = {
                c0, c1, c2, c3, c4, c5,
                (int32_t)(((int64_t)c0 * AUDREN_CF + c + (int64_t)c4 * AUDREN_CB) >> 15),
                (int32_t)(((int64_t)c1 * AUDREN_CF + c + (int64_t)c5 * AUDREN_CB) >> 15)
            };
            for (int j = 0; j < 8; j++) {
                int32_t x = v[j] > 32767 ? 32767 : v[j] < -32768 ? -32768 : v[j];
                f[j] = (int16_t)x;
                loud |= (uint64_t)(uint16_t)(int16_t)x;
            }
        } else {
            int32_t l = ch[0][s], r = k > 1 ? ch[1][s] : l;
            int16_t sl = (int16_t)(l > 32767 ? 32767 : l < -32768 ? -32768 : l);
            int16_t sr = (int16_t)(r > 32767 ? 32767 : r < -32768 ? -32768 : r);
            f[0] = sl; f[1] = sr; f[2] = 0; f[3] = 0; f[4] = 0; f[5] = 0; f[6] = sl; f[7] = sr;
            loud |= (uint64_t)(uint16_t)sl | (uint64_t)(uint16_t)sr;
        }
    }
    return loud;
}
#endif

#if defined(__aarch64__)
static inline void audren_transpose_store4(int32_t *dst, int32x4_t a, int32x4_t b, int32x4_t c, int32x4_t d) {
    int32x4_t ab_lo = vzip1q_s32(a, b), cd_lo = vzip1q_s32(c, d);
    int32x4_t ab_hi = vzip2q_s32(a, b), cd_hi = vzip2q_s32(c, d);
    vst1q_s32(dst + 0,  vreinterpretq_s32_s64(vzip1q_s64(vreinterpretq_s64_s32(ab_lo), vreinterpretq_s64_s32(cd_lo))));
    vst1q_s32(dst + 8,  vreinterpretq_s32_s64(vzip2q_s64(vreinterpretq_s64_s32(ab_lo), vreinterpretq_s64_s32(cd_lo))));
    vst1q_s32(dst + 16, vreinterpretq_s32_s64(vzip1q_s64(vreinterpretq_s64_s32(ab_hi), vreinterpretq_s64_s32(cd_hi))));
    vst1q_s32(dst + 24, vreinterpretq_s32_s64(vzip2q_s64(vreinterpretq_s64_s32(ab_hi), vreinterpretq_s64_s32(cd_hi))));
}
static void audren_mix_frame(int32_t *st, const int32_t *const ch[6], uint32_t k, uint32_t samples) {
    uint32_t s = 0;
    if (k >= 6) {
        const int32_t *p0 = ch[0], *p1 = ch[1], *p2 = ch[2], *p3 = ch[3], *p4 = ch[4], *p5 = ch[5];
        for (; s + 4 <= samples; s += 4) {
            int32x4_t v0 = vld1q_s32(p0 + s), v1 = vld1q_s32(p1 + s);
            int32x4_t v2 = vld1q_s32(p2 + s), v3 = vld1q_s32(p3 + s);
            int32x4_t v4 = vld1q_s32(p4 + s), v5 = vld1q_s32(p5 + s);
            int64x2_t c_lo = vmlal_n_s32(vmull_n_s32(vget_low_s32(v2), AUDREN_CC), vget_low_s32(v3), AUDREN_CL);
            int64x2_t c_hi = vmlal_high_n_s32(vmull_high_n_s32(v2, AUDREN_CC), v3, AUDREN_CL);
            int64x2_t l_lo = vmlal_n_s32(vmlal_n_s32(c_lo, vget_low_s32(v0), AUDREN_CF), vget_low_s32(v4), AUDREN_CB);
            int64x2_t l_hi = vmlal_high_n_s32(vmlal_high_n_s32(c_hi, v0, AUDREN_CF), v4, AUDREN_CB);
            int64x2_t r_lo = vmlal_n_s32(vmlal_n_s32(c_lo, vget_low_s32(v1), AUDREN_CF), vget_low_s32(v5), AUDREN_CB);
            int64x2_t r_hi = vmlal_high_n_s32(vmlal_high_n_s32(c_hi, v1, AUDREN_CF), v5, AUDREN_CB);
            int32x4_t v6 = vshrn_high_n_s64(vshrn_n_s64(l_lo, 15), l_hi, 15);
            int32x4_t v7 = vshrn_high_n_s64(vshrn_n_s64(r_lo, 15), r_hi, 15);
            int32_t *dst = st + DM_AUDIO_SINK_CHANNELS * s;
            audren_transpose_store4(dst + 0, v0, v1, v2, v3);
            audren_transpose_store4(dst + 4, v4, v5, v6, v7);
        }
        for (; s < samples; s++) {
            int32_t *f = st + DM_AUDIO_SINK_CHANNELS * s;
            int32_t c0 = p0[s], c1 = p1[s], c2 = p2[s], c3 = p3[s], c4 = p4[s], c5 = p5[s];
            f[0] = c0; f[1] = c1; f[2] = c2; f[3] = c3; f[4] = c4; f[5] = c5;
            int64_t c = (int64_t)c2 * AUDREN_CC + (int64_t)c3 * AUDREN_CL;
            f[6] = (int32_t)(((int64_t)c0 * AUDREN_CF + c + (int64_t)c4 * AUDREN_CB) >> 15);
            f[7] = (int32_t)(((int64_t)c1 * AUDREN_CF + c + (int64_t)c5 * AUDREN_CB) >> 15);
        }
    } else {
        const int32_t *p0 = ch[0], *p1 = k > 1 ? ch[1] : ch[0];
        const int64x2_t z = vdupq_n_s64(0);
        for (; s + 4 <= samples; s += 4) {
            int32x4_t vl = vld1q_s32(p0 + s);
            int32x4_t vr = (k > 1) ? vld1q_s32(p1 + s) : vl;
            int64x2_t lr_lo = vreinterpretq_s64_s32(vzip1q_s32(vl, vr));
            int64x2_t lr_hi = vreinterpretq_s64_s32(vzip2q_s32(vl, vr));
            int32_t *dst = st + DM_AUDIO_SINK_CHANNELS * s;
            vst1q_s32(dst + 0,  vreinterpretq_s32_s64(vzip1q_s64(lr_lo, z)));
            vst1q_s32(dst + 4,  vreinterpretq_s32_s64(vzip1q_s64(z, lr_lo)));
            vst1q_s32(dst + 8,  vreinterpretq_s32_s64(vzip2q_s64(lr_lo, z)));
            vst1q_s32(dst + 12, vreinterpretq_s32_s64(vzip2q_s64(z, lr_lo)));
            vst1q_s32(dst + 16, vreinterpretq_s32_s64(vzip1q_s64(lr_hi, z)));
            vst1q_s32(dst + 20, vreinterpretq_s32_s64(vzip1q_s64(z, lr_hi)));
            vst1q_s32(dst + 24, vreinterpretq_s32_s64(vzip2q_s64(lr_hi, z)));
            vst1q_s32(dst + 28, vreinterpretq_s32_s64(vzip2q_s64(z, lr_hi)));
        }
        for (; s < samples; s++) {
            int32_t *f = st + DM_AUDIO_SINK_CHANNELS * s;
            int32_t l = p0[s], r = p1[s];
            f[0] = l; f[1] = r; f[2] = 0; f[3] = 0; f[4] = 0; f[5] = 0; f[6] = l; f[7] = r;
        }
    }
}
static uint64_t audren_clamp_s16(int16_t *dst, const int32_t *st, uint32_t n_elems) {
    uint32_t s = 0;
    uint16x8_t loud_v = vdupq_n_u16(0);
    for (; s + 8 <= n_elems; s += 8) {
        int16x8_t v16 = vqmovn_high_s32(vqmovn_s32(vld1q_s32(st + s)), vld1q_s32(st + s + 4));
        vst1q_s16(dst + s, v16);
        loud_v = vorrq_u16(loud_v, vreinterpretq_u16_s16(v16));
    }
    uint64_t loud = vmaxvq_u32(vreinterpretq_u32_u16(loud_v));
    for (; s < n_elems; s++) {
        int32_t v = st[s];
        v = v > 32767 ? 32767 : v < -32768 ? -32768 : v;
        dst[s] = (int16_t)v;
        loud |= (uint64_t)(uint16_t)(int16_t)v;
    }
    return loud;
}
// Wave 63 Track 4: fused 48 kHz wide-NEON mix + clamp directly from planar int32 mix buffers to interleaved int16 sink frames
// (eliminates intermediate a->st round-trip; 16 samples/iter vfmaq_f32 + vcvtq_s32_f32 + vqmovn_s32 + vst4q_u32 transpose).
static inline void audren_store8x8_s16(int16_t *dst, int16x8_t s0, int16x8_t s1, int16x8_t s2, int16x8_t s3,
                                       int16x8_t s4, int16x8_t s5, int16x8_t s6, int16x8_t s7) {
    uint32x4x4_t lo = {{
        vreinterpretq_u32_s16(vzip1q_s16(s0, s1)),
        vreinterpretq_u32_s16(vzip1q_s16(s2, s3)),
        vreinterpretq_u32_s16(vzip1q_s16(s4, s5)),
        vreinterpretq_u32_s16(vzip1q_s16(s6, s7))
    }};
    uint32x4x4_t hi = {{
        vreinterpretq_u32_s16(vzip2q_s16(s0, s1)),
        vreinterpretq_u32_s16(vzip2q_s16(s2, s3)),
        vreinterpretq_u32_s16(vzip2q_s16(s4, s5)),
        vreinterpretq_u32_s16(vzip2q_s16(s6, s7))
    }};
    uint32_t tmp[32];
    vst4q_u32(tmp, lo);
    vst4q_u32(tmp + 16, hi);
    memcpy(dst, tmp, sizeof tmp);
}

static uint64_t audren_mix_and_clamp_s16(int16_t *dst, const int32_t *const ch[6], uint32_t k, uint32_t samples) {
    uint32_t s = 0;
    uint16x8_t loud_v = vdupq_n_u16(0);
    if (k >= 6) {
        const int32_t *p0 = ch[0], *p1 = ch[1], *p2 = ch[2], *p3 = ch[3], *p4 = ch[4], *p5 = ch[5];
        for (; s + 16u <= samples; s += 16u) {
            for (uint32_t h = 0; h < 16u; h += 8u) {
                uint32_t off = s + h;
                int32x4_t c0a = vld1q_s32(p0 + off), c0b = vld1q_s32(p0 + off + 4);
                int32x4_t c1a = vld1q_s32(p1 + off), c1b = vld1q_s32(p1 + off + 4);
                int32x4_t c2a = vld1q_s32(p2 + off), c2b = vld1q_s32(p2 + off + 4);
                int32x4_t c3a = vld1q_s32(p3 + off), c3b = vld1q_s32(p3 + off + 4);
                int32x4_t c4a = vld1q_s32(p4 + off), c4b = vld1q_s32(p4 + off + 4);
                int32x4_t c5a = vld1q_s32(p5 + off), c5b = vld1q_s32(p5 + off + 4);
                int16x8_t s0 = vqmovn_high_s32(vqmovn_s32(c0a), c0b);
                int16x8_t s1 = vqmovn_high_s32(vqmovn_s32(c1a), c1b);
                int16x8_t s2 = vqmovn_high_s32(vqmovn_s32(c2a), c2b);
                int16x8_t s3 = vqmovn_high_s32(vqmovn_s32(c3a), c3b);
                int16x8_t s4 = vqmovn_high_s32(vqmovn_s32(c4a), c4b);
                int16x8_t s5 = vqmovn_high_s32(vqmovn_s32(c5a), c5b);
                int64x2_t ca0 = vmlal_n_s32(vmull_n_s32(vget_low_s32(c2a), AUDREN_CC), vget_low_s32(c3a), AUDREN_CL);
                int64x2_t ca1 = vmlal_high_n_s32(vmull_high_n_s32(c2a, AUDREN_CC), c3a, AUDREN_CL);
                int64x2_t cb0 = vmlal_n_s32(vmull_n_s32(vget_low_s32(c2b), AUDREN_CC), vget_low_s32(c3b), AUDREN_CL);
                int64x2_t cb1 = vmlal_high_n_s32(vmull_high_n_s32(c2b, AUDREN_CC), c3b, AUDREN_CL);
                int32x4_t la = vshrn_high_n_s64(vshrn_n_s64(vmlal_n_s32(vmlal_n_s32(ca0, vget_low_s32(c0a), AUDREN_CF), vget_low_s32(c4a), AUDREN_CB), 15),
                                                vmlal_high_n_s32(vmlal_high_n_s32(ca1, c0a, AUDREN_CF), c4a, AUDREN_CB), 15);
                int32x4_t lb = vshrn_high_n_s64(vshrn_n_s64(vmlal_n_s32(vmlal_n_s32(cb0, vget_low_s32(c0b), AUDREN_CF), vget_low_s32(c4b), AUDREN_CB), 15),
                                                vmlal_high_n_s32(vmlal_high_n_s32(cb1, c0b, AUDREN_CF), c4b, AUDREN_CB), 15);
                int32x4_t ra = vshrn_high_n_s64(vshrn_n_s64(vmlal_n_s32(vmlal_n_s32(ca0, vget_low_s32(c1a), AUDREN_CF), vget_low_s32(c5a), AUDREN_CB), 15),
                                                vmlal_high_n_s32(vmlal_high_n_s32(ca1, c1a, AUDREN_CF), c5a, AUDREN_CB), 15);
                int32x4_t rb = vshrn_high_n_s64(vshrn_n_s64(vmlal_n_s32(vmlal_n_s32(cb0, vget_low_s32(c1b), AUDREN_CF), vget_low_s32(c5b), AUDREN_CB), 15),
                                                vmlal_high_n_s32(vmlal_high_n_s32(cb1, c1b, AUDREN_CF), c5b, AUDREN_CB), 15);
                int16x8_t s6 = vqmovn_high_s32(vqmovn_s32(la), lb);
                int16x8_t s7 = vqmovn_high_s32(vqmovn_s32(ra), rb);
                int16x8_t m = vorrq_s16(vorrq_s16(vorrq_s16(s0, s1), vorrq_s16(s2, s3)),
                                        vorrq_s16(vorrq_s16(s4, s5), vorrq_s16(s6, s7)));
                loud_v = vorrq_u16(loud_v, vreinterpretq_u16_s16(m));
                audren_store8x8_s16(dst + DM_AUDIO_SINK_CHANNELS * off, s0, s1, s2, s3, s4, s5, s6, s7);
            }
        }
        uint64_t loud = vmaxvq_u32(vreinterpretq_u32_u16(loud_v));
        for (; s < samples; s++) {
            int16_t *f = dst + DM_AUDIO_SINK_CHANNELS * s;
            int32_t c0 = p0[s], c1 = p1[s], c2 = p2[s], c3 = p3[s], c4 = p4[s], c5 = p5[s];
            int64_t c = (int64_t)c2 * AUDREN_CC + (int64_t)c3 * AUDREN_CL;
            int32_t v[8] = {
                c0, c1, c2, c3, c4, c5,
                (int32_t)(((int64_t)c0 * AUDREN_CF + c + (int64_t)c4 * AUDREN_CB) >> 15),
                (int32_t)(((int64_t)c1 * AUDREN_CF + c + (int64_t)c5 * AUDREN_CB) >> 15)
            };
            for (int j = 0; j < 8; j++) {
                int32_t x = v[j] > 32767 ? 32767 : v[j] < -32768 ? -32768 : v[j];
                f[j] = (int16_t)x;
                loud |= (uint64_t)(uint16_t)(int16_t)x;
            }
        }
        return loud;
    } else {
        const int32_t *p0 = ch[0], *p1 = k > 1 ? ch[1] : ch[0];
        const int16x8_t vz = vdupq_n_s16(0);
        for (; s + 16u <= samples; s += 16u) {
            for (uint32_t h = 0; h < 16u; h += 8u) {
                uint32_t off = s + h;
                int16x8_t sl = vqmovn_high_s32(vqmovn_s32(vld1q_s32(p0 + off)), vld1q_s32(p0 + off + 4));
                int16x8_t sr = (k > 1) ? vqmovn_high_s32(vqmovn_s32(vld1q_s32(p1 + off)), vld1q_s32(p1 + off + 4)) : sl;
                loud_v = vorrq_u16(loud_v, vreinterpretq_u16_s16(vorrq_s16(sl, sr)));
                audren_store8x8_s16(dst + DM_AUDIO_SINK_CHANNELS * off, sl, sr, vz, vz, vz, vz, sl, sr);
            }
        }
        uint64_t loud = vmaxvq_u32(vreinterpretq_u32_u16(loud_v));
        for (; s < samples; s++) {
            int16_t *f = dst + DM_AUDIO_SINK_CHANNELS * s;
            int32_t l = p0[s], r = p1[s];
            int16_t sl = (int16_t)(l > 32767 ? 32767 : l < -32768 ? -32768 : l);
            int16_t sr = (int16_t)(r > 32767 ? 32767 : r < -32768 ? -32768 : r);
            f[0] = sl; f[1] = sr; f[2] = 0; f[3] = 0; f[4] = 0; f[5] = 0; f[6] = sl; f[7] = sr;
            loud |= (uint64_t)(uint16_t)sl | (uint64_t)(uint16_t)sr;
        }
        return loud;
    }
}
static inline int32x4_t audren_f32_to_s32_sat(float32x4_t v) {
    const float32x4_t hi_lim = vdupq_n_f32(2147483520.f);
    const float32x4_t lo_lim = vdupq_n_f32(-2147483520.f);
    int32x4_t r = vcvtnq_s32_f32(v);
    r = vbslq_s32(vcgeq_f32(v, hi_lim), vdupq_n_s32(INT32_MAX), r);
    r = vbslq_s32(vcleq_f32(v, lo_lim), vdupq_n_s32(INT32_MIN), r);
    return r;
}
#else
static void audren_mix_frame(int32_t *st, const int32_t *const ch[6], uint32_t k, uint32_t samples) {
    audren_mix_frame_scalar(st, ch, k, samples);
}
static uint64_t audren_clamp_s16(int16_t *dst, const int32_t *st, uint32_t n_elems) {
    return audren_clamp_s16_scalar(dst, st, n_elems);
}

static uint64_t audren_mix_and_clamp_s16(int16_t *dst, const int32_t *const ch[6], uint32_t k, uint32_t samples) {
    return audren_mix_and_clamp_s16_scalar(dst, ch, k, samples);
}
#endif

// Precomputed 3-phase 16-tap Blackman-windowed sinc coefficients (fc = 0.9, normalized per phase) as static const float.
static const float g_up_3_2_h[3][RS_T] = {
    { 0x1.1a2a8ep-11f, -0x1.b77220p-9f,  0x1.6701b0p-7f,  -0x1.a59c9ap-6f,
      0x1.862144p-5f,  -0x1.286b56p-4f,  0x1.7a22ccp-4f,   0x1.ccd186p-1f,
      0x1.7a22ccp-4f,  -0x1.286b56p-4f,  0x1.862144p-5f,  -0x1.a59c9ap-6f,
      0x1.6701b0p-7f,  -0x1.b77220p-9f,  0x1.1a2a8ep-11f,  0x1.7f3116p-62f },
    { 0x1.118f56p-12f, -0x1.d558bcp-10f, 0x1.2ae7e2p-8f,  -0x1.9ccbeep-8f,
      0x1.36c1c4p-56f,  0x1.e60f12p-6f, -0x1.00a908p-3f,   0x1.88d08cp-1f,
      0x1.c4218cp-2f,  -0x1.47905cp-3f,  0x1.24f95cp-4f,  -0x1.d582cep-6f,
      0x1.22c55ap-7f,  -0x1.afee78p-10f,-0x1.1779b4p-60f,  0x1.4e05e8p-16f },
    { 0x1.4e05e8p-16f, -0x1.1779b4p-60f,-0x1.afee78p-10f,  0x1.22c55ap-7f,
     -0x1.d582cep-6f,   0x1.24f95cp-4f, -0x1.47905cp-3f,   0x1.c4218cp-2f,
      0x1.88d08cp-1f,  -0x1.00a908p-3f,  0x1.e60f12p-6f,   0x1.36c1c4p-56f,
     -0x1.9ccbeep-8f,   0x1.2ae7e2p-8f, -0x1.d558bcp-10f,  0x1.118f56p-12f },
};
#if defined(DM_TEST_AUDREN_SIMD) || !defined(__aarch64__)
static uint32_t up_3_2_scalar(ar_t *a, const int32_t *in, uint32_t n, int32_t *out, int nch) {
    int32_t *buf = a->up_buf; uint32_t pos = a->up_pos;
    memcpy(buf + (size_t)nch * (RS_T - 1), in, (size_t)n * (size_t)nch * 4);
    uint32_t m = 0;
    for (; pos < 3 * n; pos += 2, m++) {
        const int32_t *x = buf + (size_t)nch * (pos / 3); const float *c = g_up_3_2_h[pos % 3];
        for (int j = 0; j < nch; j++) {
            float v = 0.f;
            for (int k = 0; k < RS_T; k++) v = fmaf(c[k], (float)x[(size_t)nch * k + j], v);
            if (isnan(v)) v = 0.f;
            out[(size_t)nch * m + j] = v >= 2147483520.f ? INT32_MAX : v <= -2147483520.f ? INT32_MIN : (int32_t)lrintf(v);
        }
    }
    a->up_pos = pos - 3 * n;
    memmove(buf, buf + (size_t)nch * n, (size_t)(RS_T - 1) * (size_t)nch * 4);
    return m;
}
#endif
#if defined(__aarch64__)
static inline void audren_s32_to_f32(float *dst, const int32_t *src, size_t count) {
#if defined(__APPLE__) && defined(DM_ACCELERATE)
    vDSP_vflt32((const int *)src, 1, dst, 1, (vDSP_Length)count);
#else
    size_t i = 0;
    for (; i + 8 <= count; i += 8) {
        vst1q_f32(dst + i + 0, vcvtq_f32_s32(vld1q_s32(src + i + 0)));
        vst1q_f32(dst + i + 4, vcvtq_f32_s32(vld1q_s32(src + i + 4)));
    }
    for (; i + 4 <= count; i += 4) {
        vst1q_f32(dst + i, vcvtq_f32_s32(vld1q_s32(src + i)));
    }
    for (; i < count; i++) dst[i] = (float)src[i];
#endif
}
#endif
static uint32_t up_3_2(ar_t *a, const int32_t *in, uint32_t n, int32_t *out, int nch) {   // nch interleaved channels
#if defined(__aarch64__)
    enum { AR_HIST = RS_T - 1 };
    int32_t *buf = a->up_buf; uint32_t pos = a->up_pos;   // pos: the next output's position in thirds of an input sample, from the frame start
    if ((nch == DM_AUDIO_SINK_CHANNELS || nch == 2) && n >= 16u && n <= FRAME_MAX) {
        // Pre-convert history + input once into contiguous float32 staging (vDSP_vflt32 on Apple Accelerate,
        // else NEON vcvtq_f32_s32), eliminating 24x redundant int32->float conversions per input sample while
        // keeping exact k = 0..15 FMA accumulation order (0-bit diff vs up_3_2_scalar) and in-place safety.
        float *fbuf = a->up_fbuf;
        audren_s32_to_f32(fbuf, buf, (size_t)AR_HIST * (size_t)nch);
        audren_s32_to_f32(fbuf + (size_t)AR_HIST * (size_t)nch, in, (size_t)n * (size_t)nch);
        memcpy(buf, in + (size_t)nch * (n - AR_HIST), (size_t)AR_HIST * (size_t)nch * 4u);
        uint32_t m = 0;
        if (nch == DM_AUDIO_SINK_CHANNELS) {
            for (; pos < 3 * n; pos += 2, m++) {
                uint32_t idx = pos / 3u;
                const float *xf = fbuf + (size_t)DM_AUDIO_SINK_CHANNELS * idx;
                const float *c = g_up_3_2_h[pos % 3u];
                float32x4_t c0 = vld1q_f32(c + 0), c1 = vld1q_f32(c + 4);
                float32x4_t c2 = vld1q_f32(c + 8), c3 = vld1q_f32(c + 12);
                float32x4_t v0 = vdupq_n_f32(0.f), v1 = vdupq_n_f32(0.f);
                #define AUDREN_TAP_F(k, cv, lane) do { \
                    v0 = vfmaq_laneq_f32(v0, vld1q_f32(xf + 8 * (k) + 0), (cv), (lane)); \
                    v1 = vfmaq_laneq_f32(v1, vld1q_f32(xf + 8 * (k) + 4), (cv), (lane)); \
                } while (0)
                AUDREN_TAP_F(0,  c0, 0); AUDREN_TAP_F(1,  c0, 1); AUDREN_TAP_F(2,  c0, 2); AUDREN_TAP_F(3,  c0, 3);
                AUDREN_TAP_F(4,  c1, 0); AUDREN_TAP_F(5,  c1, 1); AUDREN_TAP_F(6,  c1, 2); AUDREN_TAP_F(7,  c1, 3);
                AUDREN_TAP_F(8,  c2, 0); AUDREN_TAP_F(9,  c2, 1); AUDREN_TAP_F(10, c2, 2); AUDREN_TAP_F(11, c2, 3);
                AUDREN_TAP_F(12, c3, 0); AUDREN_TAP_F(13, c3, 1); AUDREN_TAP_F(14, c3, 2); AUDREN_TAP_F(15, c3, 3);
                #undef AUDREN_TAP_F
                int32_t *dst = out + (size_t)DM_AUDIO_SINK_CHANNELS * m;
                vst1q_s32(dst + 0, audren_f32_to_s32_sat(v0));
                vst1q_s32(dst + 4, audren_f32_to_s32_sat(v1));
            }
        } else {
            for (; pos + 2u < 3 * n; pos += 4u, m += 2u) {
                uint32_t idx0 = pos / 3u, idx1 = (pos + 2u) / 3u;
                const float *x0 = fbuf + 2u * (size_t)idx0;
                const float *x1 = fbuf + 2u * (size_t)idx1;
                const float *ca = g_up_3_2_h[pos % 3u], *cb = g_up_3_2_h[(pos + 2u) % 3u];
                float32x4_t acc = vdupq_n_f32(0.f);
                for (int k = 0; k < RS_T; k += 4) {
                    float32x4_t va = vld1q_f32(ca + k), vb = vld1q_f32(cb + k);
                    #define AUDREN_ST_TAP_F(dk, lane) do { \
                        float32x4_t xk = vcombine_f32(vld1_f32(x0 + 2 * (k + (dk))), vld1_f32(x1 + 2 * (k + (dk)))); \
                        float32x4_t ck = vcombine_f32(vdup_laneq_f32(va, (lane)), vdup_laneq_f32(vb, (lane))); \
                        acc = vfmaq_f32(acc, ck, xk); \
                    } while (0)
                    AUDREN_ST_TAP_F(0, 0); AUDREN_ST_TAP_F(1, 1); AUDREN_ST_TAP_F(2, 2); AUDREN_ST_TAP_F(3, 3);
                    #undef AUDREN_ST_TAP_F
                }
                vst1q_s32(out + 2u * (size_t)m, audren_f32_to_s32_sat(acc));
            }
            for (; pos < 3 * n; pos += 2u, m++) {
                uint32_t idx = pos / 3u;
                const float *xf = fbuf + 2u * (size_t)idx;
                const float *c = g_up_3_2_h[pos % 3u];
                float32x2_t acc = vdup_n_f32(0.f);
                for (int k = 0; k < RS_T; k += 4) {
                    float32x4_t cv = vld1q_f32(c + k);
                    acc = vfma_laneq_f32(acc, vld1_f32(xf + 2 * (k + 0)), cv, 0);
                    acc = vfma_laneq_f32(acc, vld1_f32(xf + 2 * (k + 1)), cv, 1);
                    acc = vfma_laneq_f32(acc, vld1_f32(xf + 2 * (k + 2)), cv, 2);
                    acc = vfma_laneq_f32(acc, vld1_f32(xf + 2 * (k + 3)), cv, 3);
                }
                int32x4_t r = audren_f32_to_s32_sat(vcombine_f32(acc, acc));
                vst1_s32(out + 2u * (size_t)m, vget_low_s32(r));
            }
        }
        a->up_pos = pos - 3 * n;
        return m;
    }
    const uint32_t nout_est = pos < 3 * n ? ((3 * n - pos + 1u) / 2u) : 0u;
    const uintptr_t in_lo = (uintptr_t)in, in_hi = in_lo + (size_t)n * (size_t)nch * 4u;
    const uintptr_t out_lo = (uintptr_t)out, out_hi = out_lo + (size_t)nout_est * (size_t)nch * 4u;
    const int overlap = (out_lo < in_hi) && (in_lo < out_hi);
    // Avoid copying the entire input buffer when out does not alias in: stitch only the AR_HIST boundary
    // frames after history in a->up_buf and read interior frames directly from in.
    if (overlap) {
        memcpy(buf + (size_t)nch * AR_HIST, in, (size_t)n * (size_t)nch * 4u);
    } else {
        uint32_t stitch = n < AR_HIST ? n : AR_HIST;
        if (stitch) memcpy(buf + (size_t)nch * AR_HIST, in, (size_t)stitch * (size_t)nch * 4u);
    }
    uint32_t m = 0;
    if (nch == DM_AUDIO_SINK_CHANNELS) {
        for (; pos < 3 * n; pos += 2, m++) {
            uint32_t idx = pos / 3u;
            const int32_t *x = (overlap || idx < AR_HIST)
                ? (buf + (size_t)DM_AUDIO_SINK_CHANNELS * idx)
                : (in + (size_t)DM_AUDIO_SINK_CHANNELS * (idx - AR_HIST));
            const float *c = g_up_3_2_h[pos % 3u];
            float32x4_t c0 = vld1q_f32(c + 0), c1 = vld1q_f32(c + 4);
            float32x4_t c2 = vld1q_f32(c + 8), c3 = vld1q_f32(c + 12);
            float32x4_t v0 = vdupq_n_f32(0.f), v1 = vdupq_n_f32(0.f);
            #define AUDREN_TAP(k, cv, lane) do { \
                v0 = vfmaq_laneq_f32(v0, vcvtq_f32_s32(vld1q_s32(x + 8 * (k) + 0)), (cv), (lane)); \
                v1 = vfmaq_laneq_f32(v1, vcvtq_f32_s32(vld1q_s32(x + 8 * (k) + 4)), (cv), (lane)); \
            } while (0)
            AUDREN_TAP(0,  c0, 0); AUDREN_TAP(1,  c0, 1); AUDREN_TAP(2,  c0, 2); AUDREN_TAP(3,  c0, 3);
            AUDREN_TAP(4,  c1, 0); AUDREN_TAP(5,  c1, 1); AUDREN_TAP(6,  c1, 2); AUDREN_TAP(7,  c1, 3);
            AUDREN_TAP(8,  c2, 0); AUDREN_TAP(9,  c2, 1); AUDREN_TAP(10, c2, 2); AUDREN_TAP(11, c2, 3);
            AUDREN_TAP(12, c3, 0); AUDREN_TAP(13, c3, 1); AUDREN_TAP(14, c3, 2); AUDREN_TAP(15, c3, 3);
            #undef AUDREN_TAP
            int32_t *dst = out + (size_t)DM_AUDIO_SINK_CHANNELS * m;
            vst1q_s32(dst + 0, audren_f32_to_s32_sat(v0));
            vst1q_s32(dst + 4, audren_f32_to_s32_sat(v1));
        }
    } else if (nch == 2) {
        // Stereo 16-tap polyphase dot-product: process 2 output frames at once in float32x4_t via vfmaq_f32
        // in exact k = 0..15 order (0-bit difference vs scalar).
        for (; pos + 2u < 3 * n; pos += 4u, m += 2u) {
            uint32_t idx0 = pos / 3u, idx1 = (pos + 2u) / 3u;
            const int32_t *x0 = (overlap || idx0 < AR_HIST) ? (buf + 2u * (size_t)idx0) : (in + 2u * (size_t)(idx0 - AR_HIST));
            const int32_t *x1 = (overlap || idx1 < AR_HIST) ? (buf + 2u * (size_t)idx1) : (in + 2u * (size_t)(idx1 - AR_HIST));
            const float *ca = g_up_3_2_h[pos % 3u], *cb = g_up_3_2_h[(pos + 2u) % 3u];
            float32x4_t acc = vdupq_n_f32(0.f);
            for (int k = 0; k < RS_T; k += 4) {
                float32x4_t va = vld1q_f32(ca + k), vb = vld1q_f32(cb + k);
                #define AUDREN_ST_TAP(dk, lane) do { \
                    float32x4_t xk = vcvtq_f32_s32(vcombine_s32(vld1_s32(x0 + 2 * (k + (dk))), vld1_s32(x1 + 2 * (k + (dk))))); \
                    float32x4_t ck = vcombine_f32(vdup_laneq_f32(va, (lane)), vdup_laneq_f32(vb, (lane))); \
                    acc = vfmaq_f32(acc, ck, xk); \
                } while (0)
                AUDREN_ST_TAP(0, 0); AUDREN_ST_TAP(1, 1); AUDREN_ST_TAP(2, 2); AUDREN_ST_TAP(3, 3);
                #undef AUDREN_ST_TAP
            }
            vst1q_s32(out + 2u * (size_t)m, audren_f32_to_s32_sat(acc));
        }
        for (; pos < 3 * n; pos += 2u, m++) {
            uint32_t idx = pos / 3u;
            const int32_t *x = (overlap || idx < AR_HIST) ? (buf + 2u * (size_t)idx) : (in + 2u * (size_t)(idx - AR_HIST));
            const float *c = g_up_3_2_h[pos % 3u];
            float32x2_t acc = vdup_n_f32(0.f);
            for (int k = 0; k < RS_T; k += 4) {
                float32x4_t cv = vld1q_f32(c + k);
                acc = vfma_laneq_f32(acc, vcvt_f32_s32(vld1_s32(x + 2 * (k + 0))), cv, 0);
                acc = vfma_laneq_f32(acc, vcvt_f32_s32(vld1_s32(x + 2 * (k + 1))), cv, 1);
                acc = vfma_laneq_f32(acc, vcvt_f32_s32(vld1_s32(x + 2 * (k + 2))), cv, 2);
                acc = vfma_laneq_f32(acc, vcvt_f32_s32(vld1_s32(x + 2 * (k + 3))), cv, 3);
            }
            int32x4_t r = audren_f32_to_s32_sat(vcombine_f32(acc, acc));
            vst1_s32(out + 2u * (size_t)m, vget_low_s32(r));
        }
    } else {
        for (; pos < 3 * n; pos += 2, m++) {
            uint32_t idx = pos / 3u;
            const int32_t *x = (overlap || idx < AR_HIST)
                ? (buf + (size_t)nch * idx)
                : (in + (size_t)nch * (idx - AR_HIST));
            const float *c = g_up_3_2_h[pos % 3u];
            for (int j = 0; j < nch; j++) {
                float v = 0.f;
                for (int k = 0; k < RS_T; k++) v = fmaf(c[k], (float)x[(size_t)nch * k + j], v);
                if (isnan(v)) v = 0.f;
                out[(size_t)nch * m + j] = v >= 2147483520.f ? INT32_MAX : v <= -2147483520.f ? INT32_MIN : (int32_t)lrintf(v);
            }
        }
    }
    a->up_pos = pos - 3 * n;
    if (!overlap && n >= AR_HIST) {
        memcpy(buf, in + (size_t)nch * (n - AR_HIST), (size_t)AR_HIST * (size_t)nch * 4u);
    } else {
        memmove(buf, buf + (size_t)nch * n, (size_t)AR_HIST * (size_t)nch * 4u);
    }
    return m;
#else
    return up_3_2_scalar(a, in, n, out, nch);
#endif
}

#ifndef DM_TEST_AUDREN_SIMD
static int capture(ar_t *a, const uint8_t *cl, size_t len, int16_t *dst) {   // six sink channels, then the stereo fold, per sample
    if (len < 0x20) return 0;
    uint32_t ncmd, samples, rate; int16_t buf_cnt; uintptr_t mix_u;
    memcpy(&ncmd, cl + 4, sizeof ncmd); memcpy(&mix_u, cl + 8, sizeof mix_u); memcpy(&buf_cnt, cl + 0x10, sizeof buf_cnt);
    memcpy(&samples, cl + 0x14, sizeof samples); memcpy(&rate, cl + 0x18, sizeof rate);
    const int32_t *mix = (const int32_t *)mix_u; const uint8_t *cend = cl + len;
    static int logged;
    if (!atomic_load_explicit(&g_ar_once_line_.layout_done, memory_order_acquire) && ncmd) {   // the header layout, from the first list that walks in exactly one (SDK 21's first lists have 4 commands or fewer, which the old layout would report as malformed)
        pthread_mutex_lock(&g_ar_mu);
        if (!atomic_load_explicit(&g_ar_once_line_.layout_done, memory_order_relaxed)) {
            // A list generated before the game's first update need not walk in any layout: Mario Kart 8 Deluxe's (SDK 4.4.0) first list, made by the render thread before the first
            // RequestUpdate, ends in a zeroed command (first word 0). Taken as the layout, it left the SDK 6 headers read in the newer layout and the game silent; such a list is skipped
            int w16 = cmd_walks(cl, ncmd, cend), w6, w21;
            g_hdr6 = 1; w6 = cmd_walks(cl, ncmd, cend); g_hdr6 = 0;
            g_hdr21 = 1; w21 = cmd_walks(cl, ncmd, cend); g_hdr21 = 0;
            if (w16 + w6 + w21 == 1) {
                if (w6) { g_hdr6 = 1; g_sink_id = 0x10; LOG("audren: command headers in the SDK 6 layout (+4 size, +6 command ID, +0x10 enabled), DeviceSink is ID 0x10"); }
                if (w21) { g_hdr21 = 1; LOG("audren: command headers in the SDK 21 layout (no magic: +0 enabled, +1 command ID, +2 size), DeviceSink 0x140 bytes"); }
                atomic_store_explicit(&g_ar_once_line_.layout_done, 1, memory_order_release);
            } else {
                static int skipped; if (!skipped++) LOG("audren: command list %u commands long walks in %s header layout (generated before the first update?): silent frame, the layout is taken from a later list", ncmd, w16 + w6 + w21 ? "more than one" : "no");
                pthread_mutex_unlock(&g_ar_mu);
                return 0;
            }
        }
        pthread_mutex_unlock(&g_ar_mu);
    }
    if (!atomic_load_explicit(&g_ar_once_line_.layout_done, memory_order_acquire)) return 0;
    // A later list can be incomplete too. Validate every command before consuming the
    // one-time sink scan or returning PCM from a sink that precedes a malformed tail,
    // recording the first enabled DeviceSink during this single walk to avoid a second pass.
    const uint8_t *c = cl + 0x20, *dev_sink = NULL;
    int dev_sink_sz = 0;
    for (uint32_t i = 0; i < ncmd; i++) {
        if (!cmd_ok(c, cend)) { if (!logged++) LOG("[RED] audren: command %u in the command list is malformed (offset %#zx, list %#zx bytes)", i, (size_t)(c - cl), len); return 0; }
        int sz = cmd_size(c);
        if (!dev_sink && cmd_id(c) == g_sink_id && cmd_on(c)) { dev_sink = c; dev_sink_sz = sz; }
        c += sz;
    }
    if (!atomic_load_explicit(&g_ar_once_line_.hist_logged, memory_order_acquire) && ncmd > 4) {   // first full command list: command ID histogram and the sink ID check
        pthread_mutex_lock(&g_ar_mu);
        if (!atomic_load_explicit(&g_ar_once_line_.hist_logged, memory_order_relaxed)) {
            int prev_sink_id = g_sink_id;
            int hist[64] = {0}, cand = -1, ncand = 0, cand4 = -1, ncand4 = 0, sink_sz = 0x148 + sink_body(); const uint8_t *q = cl + 0x20; char line[512] = {0}; size_t o = 0;
            for (uint32_t i = 0; i < ncmd; i++) {
                int sz = cmd_size(q); hist[cmd_id(q) & 63]++;
                uint32_t nin_c = 0;
                if (sz == sink_sz) { memcpy(&nin_c, q + 0x130 + sink_body(), sizeof nin_c); if (nin_c - 1 < 6) { cand = cmd_id(q); ncand++; } }
                if (g_hdr6 && (sz == 0x130 || sz == 0x138)) { memcpy(&nin_c, q + 0x120, sizeof nin_c); if (nin_c - 1 < 6) { cand4 = cmd_id(q); ncand4++; g_sink5 = sz == 0x138; } }
                q += sz;
            }
            for (int k = 0; k < 64; k++) if (hist[k]) {
                int n = snprintf(line + o, sizeof line - o, " %d×%d", k, hist[k]);
                // snprintf returns the untruncated length: keep only complete entries and
                // never advance the next write past the available buffer.
                if (n < 0 || (size_t)n >= sizeof line - o) { line[o] = 0; break; }
                o += (size_t)n;
            }
            LOG("audren: first-frame commands %u, by command ID: %s", ncmd, line);
            if (!hist[g_sink_id & 63] && ncand == 1) { LOG("audren: no command with ID %#x in the command list; the only 0x148-byte command is ID %#x, taking it as DeviceSink", g_sink_id, cand); g_sink_id = cand; }
            else if (!hist[g_sink_id & 63] && !ncand && ncand4 == 1) { LOG("audren: no command with ID %#x in the command list; the only %#x-byte command is ID %#x, taking it as the SDK %d DeviceSink", g_sink_id, g_sink5 ? 0x138 : 0x130, cand4, g_sink5 ? 5 : 4); g_sink_id = cand4; g_sink4 = 1; }
            else if (!hist[g_sink_id & 63]) LOG("[RED] audren: no DeviceSink (ID %#x) in the command list, %d commands of %#x bytes: the game will have no sound", g_sink_id, ncand, sink_sz);
            atomic_store_explicit(&g_ar_once_line_.hist_logged, 1, memory_order_release);
            if (g_sink_id != prev_sink_id) {
                dev_sink = NULL; dev_sink_sz = 0;
                c = cl + 0x20;
                for (uint32_t i = 0; i < ncmd; i++) {
                    int sz = cmd_size(c);
                    if (cmd_id(c) == g_sink_id && cmd_on(c)) { dev_sink = c; dev_sink_sz = sz; break; }
                    c += sz;
                }
            }
        }
        pthread_mutex_unlock(&g_ar_mu);
    }
    if (!dev_sink) return 0;
    {
        int need_sz = (g_sink4 ? (g_sink5 ? 0x130 : 0x12a) : 0x140) + sink_body();
        if (dev_sink_sz < need_sz) return 0;
        const uint8_t *b = dev_sink + sink_body();
        uint32_t nin; uintptr_t up_u; int16_t in[6];
        memcpy(&nin, b + (g_sink4 ? 0x120 : 0x130), sizeof nin);
        if (g_sink4 && !g_sink5) { for (uint32_t j = 0; j < 6; j++) { uint8_t u = b[0x124 + j]; in[j] = (int16_t)(u >= 0x80u ? (int)u - 256 : (int)u); } }
        else memcpy(in, b + (g_sink4 ? 0x124 : 0x134), sizeof in);
        memcpy(&up_u, b + (g_sink4 ? 0x118 : 0x128), sizeof up_u);
        const int32_t *up = (const int32_t *)up_u;
        if (!a->sink_logged++) LOG("audren: DeviceSink inputs %u (%d %d …) rate %u samples per frame %u mix buffer %p upsample buffer %p%s", nin, nin ? in[0] : -1, nin > 1 ? in[1] : -1, rate, samples, (void *)mix, (void *)up,
                           rate == 32000 ? " (32 kHz: resampled to 48 kHz on the host)" : "");
        if (!mix || !nin || !samples || samples > (rate == 48000 ? FRAME_MAX : FRAME_MAX * 2 / 3 - 1)) return 0;
        if (rate != 48000 && rate != 32000) { static int once; if (!once++) LOG("[RED] audren: renderer sample rate %u (the SDK takes 32000 or 48000): no sound", rate); return 0; }
        // Input buffers: the mix buffers the DeviceSink inputs name, at the renderer's rate (with CPU rendering the SDK makes no upsampler, below)
        const int32_t *ch[6]; uint32_t k = nin > 6 ? 6 : nin;
        for (uint32_t j = 0; j < k; j++) {
            if (in[j] < 0 || (buf_cnt > 0 && in[j] >= buf_cnt)) return 0;
            ch[j] = mix + (size_t)in[j] * samples;
        }
        uint32_t nout;
        uint64_t loud;
        if (rate == 48000) {
            nout = samples;
            loud = audren_mix_and_clamp_s16(dst, ch, k, samples);
        } else {
            audren_mix_frame(a->st, ch, k, samples);
            nout = up_3_2(a, a->st, samples, a->st_up, DM_AUDIO_SINK_CHANNELS);
            loud = audren_clamp_s16(dst, a->st_up, nout * DM_AUDIO_SINK_CHANNELS);
        }
        atomic_fetch_add(&a->frames, 1); if (loud) atomic_fetch_add(&a->nonsilent, 1);
        uint64_t f = atomic_load(&a->frames); if (f == 200 || f % 12000 == 0) LOG("audren: renderer %d rendered %llu frames, %llu of them not silent", ar_index(a), (unsigned long long)f, (unsigned long long)atomic_load(&a->nonsilent));
        return (int)nout;
    }
}
// Render one frame (generate commands + CPU processing); dst = output (six channels and their stereo fold, *nout samples).
// Per-renderer lock (a->render_mu, PTHREAD_PRIO_INHERIT) serializes the render thread and catch-up on this renderer without contending across renderers.
// SDK 20's AudioRenderSystem (The Legend of Zelda: Breath of the Wild 1.9.0) has another layout: the member functions for mode / device / command buffer are inlined (sdk+0x22a70c ExecuteAudioRendererRendering:
//   +0x48 rendering device and +0x4c execution mode, both must be 1; +0xf8 / +0x100 command buffer start / length), GenerateCommand takes a Span<std::byte> and returns a Span (x0 start, x1 length: the generated command list),
//   and the update lock sits further on (update_lock). The layout is recognized by the presence of the Span version of GenerateCommand
typedef struct { uint8_t *p; size_t n; } span_t;
// The update lock is read off the SDK's own code. Before SDK 19 AudioRenderSystem::Update takes it at its start: nn::os::LockMutex(MutexType*) at +0x1f8 in SDK 3.5.1 (OCTOPATH TRAVELER), +0x1d0 in SDK 4.4.0 (Mario Kart 8 Deluxe)
//   and at +0x1d8 in SDK 6.4–8.2, SdkMutexType::Lock at +0x1d8 in SDK 10.4–11.4, +0x1f0 in 13.3–16.2, +0x1f8 in 17.5, +0x208 in 18.3 (the sdk builds of the games on hand). From SDK 19 Update reads the system tick and calls
//   UpdateImpl, which takes it: SdkMutexType::Lock at +0x2d0 in 19.3–21.4, +0x2d8 in 22.2. A fixed offset taken for another SDK wrote a lock word into another field and excluded nothing: on The Legend of Zelda: Ocarina of Time (22.2.8,
//   +0x2d0) the game's RequestUpdate rewrote a voice while its commands were generated, and AddressInfo::GetReference read a memory pool pointer that had just become null. The prologue copies `this`, adds the offset into a register
//   and moves it to x0 before the first bl, a PLT stub whose GOT slot the loader bound to one of the two functions
static void *plt_target(const uint32_t *pc) {   // adrp x16, page; ldr x17, [x16, #off]; …; br x17 → the function the GOT slot holds; else the address itself
    uint32_t a = pc[0], l = pc[1];
    if ((a & 0x9f00001fu) != 0x90000010u || (l & 0xffc003ffu) != 0xf9400211u) return (void *)pc;
    int64_t imm = (int64_t)((uint64_t)((((a >> 5) & 0x7ffff) << 2) | ((a >> 29) & 3)) << 43) >> 31;   // immhi:immlo, sign-extended, × 4 KB
    uint64_t page = ((uint64_t)pc & ~0xfffull) + (uint64_t)imm;
    return *(void **)(page + ((l >> 10) & 0xfff) * 8);
}
static int lock_in(const char *fn, size_t *off, int *os_mutex) {
    const uint32_t *f = guest_sym(fn);
    void *lock_mutex = guest_sym("_ZN2nn2os9LockMutexEPNS0_9MutexTypeE"), *sdk_lock = guest_sym("_ZN2nn2os12SdkMutexType4LockEv");
    if (!f) return 0;
    uint32_t self = 1u << 0; int64_t add[32]; for (int r = 0; r < 32; r++) add[r] = -1;
    int64_t x0 = -1;
    for (int i = 0; i < 24; i++) {
        uint32_t w = f[i]; int rd = w & 31, rn = (w >> 5) & 31, rm = (w >> 16) & 31;
        if ((w & 0xffe0ffe0u) == 0xaa0003e0u) {   // mov xd, xm
            if (self >> rm & 1) self |= 1u << rd;
            if (rd == 0) x0 = add[rm];
            else add[rd] = add[rm];
        } else if ((w & 0xffc00000u) == 0x91000000u && rn != 31 && (self >> rn & 1)) {   // add xd, x<this>, #imm12
            add[rd] = (w >> 10) & 0xfff; if (rd == 0) x0 = add[rd];
        } else if ((w & 0xfc000000u) == 0x94000000u) {   // the first bl
            void *t = plt_target(f + i + (int32_t)(w << 6) / 64);
            if (x0 < 0 || !t || (t != lock_mutex && t != sdk_lock)) return 0;
            *off = (size_t)x0; *os_mutex = t == lock_mutex; return 1;
        }
    }
    return 0;
}
// Update, then UpdateImpl: *off and *os_mutex stay as they are when neither takes a lock it can read, which leaves the caller's guess and may exclude nothing, so that is a red line
static int update_lock(size_t *off, int *os_mutex) {
    if (lock_in("_ZN2nn5audio6server17AudioRenderSystem6UpdateEPvmS3_mPKvm", off, os_mutex) || lock_in("_ZN2nn5audio6server17AudioRenderSystem10UpdateImplEPvmS3_mPKvm", off, os_mutex)) return 1;
    LOG("[RED] audren: no update lock read off AudioRenderSystem::Update or UpdateImpl: keeping +%#zx, where command generation may race the game's RequestUpdate", *off);
    return 0;
}
static void update_lock_lent(ar_t *a, void (*lock)(void *), void *mu) {
    int lend = t_ar == a && upd_rt_on();
    if (lend) os_unfair_lock_lock(&a->upd_lk);
    lock(mu);
    if (lend) os_unfair_lock_unlock(&a->upd_lk);
}
static Result render_once(ar_t *a, uint8_t *sys, int16_t *dst, int *nout) {
    static int (*mode)(void *), (*device)(void *); static uint8_t *(*cbuf)(void *); static size_t (*cbsz)(void *), (*gen)(void *, void *, size_t);
    static span_t (*gen20)(void *, void *, size_t); static size_t mu_off;
    static void (*tmax)(void *, uint32_t), (*setup)(void *, const void *, size_t), (*process)(void *), (*lock)(void *), (*unlock)(void *);
    if (!atomic_load_explicit(&g_ar_once_line_.syms_ready, memory_order_acquire)) {
        pthread_mutex_lock(&g_ar_mu);
        if (!atomic_load_explicit(&g_ar_once_line_.syms_ready, memory_order_relaxed)) {
            gen20 = guest_sym("_ZN2nn5audio6server17AudioRenderSystem15GenerateCommandENS_4SpanISt4byteEE");
            if (!gen20) {
                mode = gsym("_ZNK2nn5audio6server17AudioRenderSystem16GetExecutionModeEv"); device = gsym("_ZNK2nn5audio6server17AudioRenderSystem18GetRenderingDeviceEv");
                cbuf = gsym("_ZNK2nn5audio6server17AudioRenderSystem26GetCommandBufferWorkBufferEv"); cbsz = gsym("_ZNK2nn5audio6server17AudioRenderSystem30GetCommandBufferWorkBufferSizeEv");
                gen = gsym("_ZN2nn5audio6server17AudioRenderSystem15GenerateCommandEPvm");
            }
            mu_off = gen20 ? 0x2d0 : 0x1f0; g_sink_id = gen20 ? 0x14 : 0x13;
            int os_mutex = 0;
            // SdkMutexType is looked up only when the SDK uses it: SDK 3.5.1 has none (OCTOPATH TRAVELER: LockMutex at +0x1f8)
            if (update_lock(&mu_off, &os_mutex) && os_mutex) { lock = gsym("_ZN2nn2os9LockMutexEPNS0_9MutexTypeE"); unlock = gsym("_ZN2nn2os11UnlockMutexEPNS0_9MutexTypeE"); }
            else { lock = gsym("_ZN2nn2os12SdkMutexType4LockEv"); unlock = gsym("_ZN2nn2os12SdkMutexType6UnlockEv"); }
            LOG("audren: AudioRenderSystem in the SDK %s layout (update lock %s at +%#zx)", gen20 ? "20" : "16", os_mutex ? "nn::os::MutexType" : "SdkMutexType", mu_off);
            tmax = gsym("_ZN2nn5audio3dsp20CommandListProcessor17SetProcessTimeMaxEj"); setup = gsym("_ZN2nn5audio3dsp20CommandListProcessor5SetupEPKvm");
            process = gsym("_ZN2nn5audio3dsp20CommandListProcessor7ProcessEv");
            atomic_store_explicit(&g_ar_once_line_.syms_ready, 1, memory_order_release);
        }
        pthread_mutex_unlock(&g_ar_mu);
    }
    int md = gen20 ? *(int32_t *)(sys + 0x4c) : mode(sys), dv = gen20 ? *(int32_t *)(sys + 0x48) : device(sys);
    if (md != 1 || dv != 1) return 0x40299;   // same as the original: manual rendering needs CPU + manual mode
    pthread_mutex_lock(&a->render_mu);
    if (!a->sys_wired && !a->sys_wire_tried && wire_on()) {
        a->sys_wire_tried = 1;
        uintptr_t s_lo = (uintptr_t)sys;
        uintptr_t w_lo = (uintptr_t)a->wired;
        int inside_work = (a->wired != NULL && a->wired_n >= 0x1000u &&
                           s_lo >= w_lo && s_lo - w_lo <= a->wired_n - 0x1000u);
        if (!inside_work) wire_range(sys, 0x1000, &a->sys_wired, &a->sys_wired_n);
    }
    uint64_t t0 = now_ns();
    // Command generation must exclude the game thread's RequestUpdate (AudioRenderSystem::Update, which holds the mutex at mu_off): the original system thread (SendCommandToDsp) generates under the same lock. Processing (the CPU DSP) stays outside the lock, as in the original.
    uint8_t *cl; size_t n;
    // DM_AUDREN_UPDATER_RT: the render thread takes the update lock behind upd_lk, which an update holds while the SDK's Update holds the update lock: waiting for it here lends that
    // thread the render thread's priority (the guest's lock lends nothing). Lock order a->render_mu, upd_lk, the update lock; the update takes upd_lk without a->render_mu
    update_lock_lent(a, lock, sys + mu_off);
    if (gen20) { span_t sp = gen20(sys, *(uint8_t **)(sys + 0xf8), *(size_t *)(sys + 0x100)); cl = sp.p; n = sp.n; }
    else { cl = cbuf(sys); n = gen(sys, cl, cbsz(sys)); }
    unlock(sys + mu_off);
    atomic_fetch_add(&a->renders, 1);
    atomic_store_explicit(&a->last_out_ns, now_ns(), memory_order_release);
    uint64_t proc[16] __attribute__((aligned(16))) = {0};   // CommandListProcessor (0x58 bytes; 0x60 in SDK 21, whose Process reads +0x58)
    tmax(proc, 0xffffffffu); setup(proc, cl, n); process(proc);
    if (dst) *nout = capture(a, cl, n, dst);
    // render time per frame (budget: 5 ms per frame): mean / max every 2000 frames
    uint64_t d = now_ns() - t0; a->r_sum += d; if (d > a->r_mx) a->r_mx = d; if (d > a->r_tune_mx) a->r_tune_mx = d;
    if (++a->r_cnt == 2000) { LOG("audren: render time mean %.2f ms / max %.2f ms (5 ms budget per frame, last 2000 frames); catch-up renders so far %llu", a->r_sum / 2000 / 1e6, a->r_mx / 1e6, (unsigned long long)atomic_load(&a->catchups)); a->r_sum = a->r_mx = a->r_cnt = 0; }
    pthread_mutex_unlock(&a->render_mu);
    return RES_OK;
}
// Where the AudioRenderSystem sits inside AudioRendererImpl, read off the SDK's own ExecuteAudioRendererRendering: its prologue adds the offset to `this` (x0) before the first branch.
//   +0x60 in SDK 16 and 20 (`add x0, x0, #0x60` and a jump), +0x50 in SDK 3.4 (SteamWorld Dig: `add x19, x0, #0x50`, sdk+0x188a10). SDK 16's +0x60 taken for SDK 3.4 read other fields as
//   the execution mode and rendering device, so every render of the render thread failed with 0x40299 and played silence; only the game's updates rendered (catch-up frames, one per
//   update at 60 Hz), heard as chopped sound. Anything not found keeps +0x60
static size_t impl_sys_off(void) {
    static _Atomic size_t found;   // the offset + 1 once looked up: an `add xd, x0, #0` gives +0
    size_t k = atomic_load(&found);
    if (k) return k - 1;
    size_t off = 0x60;
    const uint32_t *f = guest_sym("_ZN2nn5audio6server24AudioRendererManagerImpl17AudioRendererImpl29ExecuteAudioRendererRenderingEv");
    for (int i = 0; f && i < 16; i++) {
        uint32_t w = f[i];
        if ((w & 0xffc003e0u) == 0x91000000u) { off = (w >> 10) & 0xfff; break; }   // add xd, x0, #imm12
        if ((w & 0x7c000000u) == 0x14000000u) break;   // b / bl: no offset before the first branch
    }
    if (!atomic_exchange(&found, off + 1)) LOG("audren: AudioRenderSystem at +%#zx in AudioRendererImpl", off);
    return off;
}
// A render from the host's render thread names the thread's renderer and its system; a game that executes its own CPU renderer renders into that renderer's frame, which nothing plays, as before
static Result ar_exec(uint8_t *sys) {
    ar_t *a = t_ar;
    if (a && !a->sys) { pthread_mutex_lock(&g_ar_mu); a->sys = sys; if (sys) ar_sys_hit_set_locked(sys, a); pthread_mutex_unlock(&g_ar_mu); }
    if (!a) a = ar_of_sys(sys);
    if (!a) { LOG("[RED] audren: a render of a renderer the host did not open"); return RES_FAIL; }
    return render_once(a, sys, a->frame, &a->frame_n);
}
HLE_FORCE("_ZN2nn5audio6server24AudioRendererManagerImpl17AudioRendererImpl29ExecuteAudioRendererRenderingEv", "render one frame manually: SDK generates commands + CPU processing, the host takes the DeviceSink output",
          Result, h_ar_ImplExec, uint8_t *impl) { return ar_exec(impl + impl_sys_off()); }
// SDK 20 (The Legend of Zelda: Breath of the Wild 1.9.0): the public ExecuteAudioRendererRendering (sdk+0x221e90) calls the AudioRendererImpl version through the vtable (sdk+0x22ca88, just x0 += 0x60 and a jump through the PLT to here),
// so the takeover above is never reached. The original generates commands here without the update lock; with the render thread on the original and the game thread's RequestUpdate rendering catch-up frames ("nothing rendered since the last update"),
// both sides wrote the same command buffer at once and CommandListProcessor::Process sometimes read a half-written command list and crashed (once at 60 s and once at 134 s in the shrine). Taken over here, so rendering goes through the host's locked render as well
HLE_FORCE("_ZN2nn5audio6server17AudioRenderSystem29ExecuteAudioRendererRenderingEv", "render one frame manually (SDK 20, reached through the PLT): same as above, through the host's locked rendering",
          Result, h_ars_Exec, uint8_t *sys) { return ar_exec(sys); }

// At least one rendered frame between two RequestUpdates. An effect's "needs initialization" is set only by the update in which the game flags it as new (e.g. LightLimiterInfo::Update: isNew → parameter status 0);
// the next update overwrites it with the game's value; if no commands were generated in between, the DSP never receives the initialization and ApplyLightLimiterEffect later reads a null pointer. The real renderer produces a frame every 5 ms on its own
// and the game waits on the renderer event, so normally it is one update per frame; but at start-up the game updates twice in a row (0.04 ms apart), and with real audio output the sound card opens slowly and the first frame comes late, leaving no frame in between.
// Here, when nothing has been rendered since the last update, one catch-up frame is rendered on the current thread first; its output is queued and played by the render thread in place of its next render.
// Catch-up frames keep real time: when the queue is full the update waits for the render thread to play one (at most 50 ms). Square Enix's sound driver (DRAGON QUEST XI S,
// SQEX::Sd::Driver::Core::CoreAudioOut, main+0x442c5c0) refills its voices in a loop: append a wave buffer, RequestUpdate, take the next released buffer, and it waits on the renderer
// event only when none is released. Every update there renders a catch-up frame, which releases the buffer just appended, so the loop never waits: discarding catch-up output when the
// queue was full ran it at 11,000 updates a second on one core, the game's sound about 50 times faster than the output. Waiting keeps the queue full instead: the render thread then
// only plays queued frames, and the driver's own updates render every frame. A queued frame does not signal the renderer event: the SDK signals it in each render, and a game woken by a
// queued frame updated with nothing rendered since, which rendered the next catch-up frame, and so on (Big Brain Academy: Brain vs. Brain, one catch-up per update instead of 37 a run)
static int update_has_new_effects(const void *in, size_t inn) {
    if (!in || inn < 0x40) return 1;   // unknown/synthetic caller (e.g. t_audren_layout): conservatively assume effect init
    const uint8_t *b = (const uint8_t *)in;
    uint32_t rev = 0, beh = 0, mp = 0, vo = 0, cr = 0, fx = 0;
    memcpy(&rev, b + 0x00, 4);
    uint32_t magic = rev & 0xffffffu, rbyte = rev >> 24;
    // CheckValidRevision: 'REV1'..'REV?' (revisions 1..15) and 'REv1'..'REv?' (revisions 16..30, SDK 20+).
    if ((magic != 0x564552u && magic != 0x764552u) || rbyte < 0x31u || rbyte > 0x3fu) return 1;
    uint32_t rev_num = (magic == 0x764552u ? 15u : 0u) + (rbyte - 0x30u);
    memcpy(&beh, b + 0x04, 4);
    memcpy(&mp,  b + 0x08, 4);
    memcpy(&vo,  b + 0x0c, 4);
    memcpy(&cr,  b + 0x10, 4);
    memcpy(&fx,  b + 0x14, 4);
    if (fx == 0u) return 0;
    if ((fx % 0xc0u) != 0u) return 1;
    uint64_t fxs_off = 0x40ull + (uint64_t)beh + (uint64_t)mp + (uint64_t)cr + (uint64_t)vo;
    if (fxs_off > inn || (uint64_t)fx > inn - fxs_off) return 1;
    const uint8_t *fxs = b + fxs_off;
    for (uint32_t off = 0; off < fx; off += 0xc0u) {
        uint8_t type = fxs[off + 0];
        if (type == 0u) continue;
        if (type > 9u || fxs[off + 1] != 0u) return 1;   // unknown type, or Effect::UpdateData isNew (+0x01)
        // EffectManager::UpdateEffectsInParameter resets one-shot parameter.status to 2 (and statistics reset to 0) on the client right after copying into `in`.
        switch (type) {
            case 3u: if (fxs[off + 0x54] != 2u) return 1; break;
            case 4u: if (fxs[off + 0x60] != 2u) return 1; break;
            case 5u: if (fxs[off + 0x68] != 2u) return 1; break;
            case 6u: if (fxs[off + (rev_num >= 15u ? 0x45u : 0x37u)] != 2u) return 1; break;
            case 7u: if (fxs[off + 0x60] != 2u || fxs[off + 0x62] != 0u) return 1; break;
            case 9u: if (fxs[off + 0x54] != 2u || fxs[off + 0x57] != 0u) return 1; break;
            default: break;
        }
    }
    return 0;
}
HLE_FORCE("_ZN2nn5audio6server17AudioRenderSystem6UpdateEPvmS3_mPKvm", "renderer update: if nothing was rendered since the last update, render a catch-up frame first (so effects get initialized), then hand over to the SDK",
          Result, h_ars_Update, uint8_t *sys, void *o, size_t on, void *p, size_t pn, const void *in, size_t inn) {
    static Result (*orig)(void *, void *, size_t, void *, size_t, const void *, size_t); if (!orig) orig = gsym("_ZN2nn5audio6server17AudioRenderSystem6UpdateEPvmS3_mPKvm");
    ar_t *a = ar_of_sys(sys);
    if (!a) return orig(sys, o, on, p, pn, in, inn);   // two renderers just opened, neither has rendered: at most one catch-up frame less
    uint64_t u = atomic_fetch_add(&a->updates, 1) + 1;
    int cqf = cq_free_on();
    // Under cq_mu: the render thread's fresh render and this check cannot interleave, and a queued frame is published (cq_tail) only once its PCM is written.
    // DM_AUDREN_CQ_FREE: neither holds cq_mu while it renders; this waits instead for a fresh render (or another update's catch-up) in progress to end, as it waited for cq_mu
    pthread_mutex_lock(&a->cq_mu);
    while (cqf && (a->fresh || a->busy)) pthread_cond_wait(&a->cq_cv, &a->cq_mu);
    uint64_t last_o_ns = atomic_load_explicit(&a->last_out_ns, memory_order_acquire);
    int need_catchup = a->fx_dirty || (a->cq_head == a->cq_tail && (last_o_ns == 0 || now_ns() - last_o_ns >= 15000000ull));
    if (atomic_load(&a->open) && a->updated && atomic_load(&a->renders) == a->last_r && need_catchup) {
        a->fx_dirty = 0;
        uint64_t c = atomic_fetch_add(&a->catchups, 1) + 1;
        if (c <= 3) LOG("audren: renderer %d: no frame rendered before update %llu, rendering a catch-up frame first (%llu so far)", ar_index(a), (unsigned long long)u, (unsigned long long)c);
        if (a->cq_tail - a->cq_head >= CQ) {   // queue full: wait for the render thread to play one (every 5 ms), so catch-up frames keep real time; at most 50 ms (an output that stopped)
            uint64_t end_ns = now_ns() + 50000000ull;
            while (atomic_load(&a->open) && a->cq_tail - a->cq_head >= CQ) {
                uint64_t cur = now_ns();
                if (cur >= end_ns) break;
                uint64_t rem = end_ns - cur;
                struct timespec rel = { (time_t)(rem / 1000000000ull), (long)(rem % 1000000000ull) };
                if (pthread_cond_timedwait_relative_np(&a->cq_cv, &a->cq_mu, &rel) == ETIMEDOUT) break;
            }
            // the wait released cq_mu: the render thread may have played the queue out and begun a fresh render, or another update rendered a catch-up; either ends first
            while (cqf && (a->fresh || a->busy)) pthread_cond_wait(&a->cq_cv, &a->cq_mu);
        }
        if (atomic_load(&a->open)) {
            if (a->cq_tail - a->cq_head < CQ) {
                uint32_t slot = a->cq_tail % CQ;
                if (cqf) {   // the slot is this update's (busy) until it is published: the render thread plays only slots before it, and renders nothing newer meanwhile
                    os_unfair_lock_lock(&a->cu_lk); a->busy = 1; pthread_mutex_unlock(&a->cq_mu);   // (the render thread takes cu_lk only without cq_mu, and lets it go at once)
                    render_once(a, sys, a->cq[slot], &a->cq_n[slot]);
                    os_unfair_lock_unlock(&a->cu_lk); pthread_mutex_lock(&a->cq_mu); a->busy = 0;
                } else render_once(a, sys, a->cq[slot], &a->cq_n[slot]);
                a->cq_tail++;
                pthread_cond_broadcast(&a->cq_cv);   // a render thread pacing its next fresh render plays it now
            } else if (cqf) {   // still full (the output stopped): render anyway, output discarded
                os_unfair_lock_lock(&a->cu_lk); a->busy = 1; pthread_mutex_unlock(&a->cq_mu);
                render_once(a, sys, NULL, NULL);
                os_unfair_lock_unlock(&a->cu_lk); pthread_mutex_lock(&a->cq_mu); a->busy = 0; pthread_cond_broadcast(&a->cq_cv);
            } else render_once(a, sys, NULL, NULL);
        }
    }
    static int tr = -1; if (tr < 0) tr = getenv("DM_AUDREN_TRACE") != NULL;
    if (tr && u < 200) LOG("audren update #%llu t=%.3f ms, %llu frames rendered since the last update", (unsigned long long)u, now_ns() / 1e6, (unsigned long long)(atomic_load(&a->renders) - (a->updated ? a->last_r : 0)));
    pthread_mutex_unlock(&a->cq_mu);
    // DM_AUDREN_UPDATER_RT: upd_lk held while the SDK's Update holds the update lock, so a render thread waiting for that lends this thread its priority (render_once)
    int lend = upd_rt_on();
    if (lend) os_unfair_lock_lock(&a->upd_lk);
    Result res = orig(sys, o, on, p, pn, in, inn);
    if (lend) os_unfair_lock_unlock(&a->upd_lk);
    pthread_mutex_lock(&a->cq_mu);
    while (cqf && (a->fresh || a->busy)) pthread_cond_wait(&a->cq_cv, &a->cq_mu);   // a render in progress counts as before this record, as when it held cq_mu
    uint64_t r_after = atomic_load(&a->renders);
    if (r_after != a->last_r) a->fx_dirty = 0;
    a->last_r = r_after;
    a->updated = 1;
    if (update_has_new_effects(in, inn)) a->fx_dirty = 1;
    pthread_mutex_unlock(&a->cq_mu);
    return res;
}

// Output device: one logical output, with the current route's channels (the audio device service still goes through IPC; the host answers directly)
enum { DEVNAME = 0x100 };
static void out_devname(char *out) { memset(out, 0, DEVNAME); strlcpy(out, "AudioBuiltInSpeakerOutput", DEVNAME); }
HLE_FORCE("_ZN2nn5audio25ListAudioOutputDeviceNameEPNS0_15AudioDeviceNameEi", "output device list: 1 built-in speaker", int, h_ad_List, char *names, int n) { if (n <= 0 || !names) return 0; out_devname(names); return 1; }
HLE_FORCE("_ZN2nn5audio30GetActiveAudioOutputDeviceNameEPNS0_15AudioDeviceNameE", "active output device: built-in speaker", void, h_ad_Active, char *name) { out_devname(name); }
// The SDK 12 names (Engage): the same service, the same answers
HLE_FORCE("_ZN2nn5audio19ListAudioDeviceNameEPNS0_15AudioDeviceNameEi", "output device list (SDK 12 name): 1 built-in speaker", int, h_ad_List12, char *names, int n) { return h_ad_List(names, n); }
HLE_FORCE("_ZN2nn5audio24GetActiveAudioDeviceNameEPNS0_15AudioDeviceNameE", "active output device (SDK 12 name): built-in speaker", void, h_ad_Active12, char *name) { out_devname(name); }
HLE_FORCE("_ZN2nn5audio41GetActiveAudioDeviceChannelCountForOutputEv", "output channel count: the route's (6 on a six-channel device, else 2)", int, h_ad_Channels, void) { return dm_audio_route(); }
// Device volume: kept and read back (DRAGON QUEST VII Reimagined reads it at boot, main+0xee8edc), not applied: the host's output has the system's own volume
static _Atomic float g_dev_vol = 1.0f;
HLE_FORCE("_ZN2nn5audio26SetAudioDeviceOutputVolumeEPKNS0_15AudioDeviceNameEf", "device volume; kept for the getter, not applied by the host", void, h_ad_SetVol, const char *name, float v) { (void)name; atomic_store(&g_dev_vol, v); }
HLE_FORCE("_ZN2nn5audio26GetAudioDeviceOutputVolumeEPKNS0_15AudioDeviceNameE", "device volume: what the game last set (1.0 at start)", float, h_ad_GetVol, const char *name) { (void)name; return atomic_load(&g_dev_vol); }
// Output volume auto-tune (Switch 2 SDKs, through the audio device service the host does not serve; Donkey Kong Bananza reads it at boot, main+0x57dc7c): kept and read back, off at start
static atomic_uchar g_dev_autotune;
HLE_FORCE("_ZN2nn5audio40SetDeviceOutputVolumeAutoTuneModeEnabledEb", "device volume auto-tune; kept for the getter, not applied by the host", void, h_ad_SetAutoTune, unsigned on) { atomic_store(&g_dev_autotune, on & 1); }
HLE_FORCE("_ZN2nn5audio39IsDeviceOutputVolumeAutoTuneModeEnabledEv", "device volume auto-tune: what the game last set (off at start)", unsigned, h_ad_AutoTune, void) { return atomic_load(&g_dev_autotune); }
// Returns a Result (Metroid Dread's sdk+0x534a0): 0, or 0x499 when the notification is already acquired (a flag the SDK keeps for the process), before which it binds nothing
enum { AD_FREE, AD_BOUND, AD_CHANGING };
static atomic_int g_ad_notify;
static _Atomic uint64_t g_ad_binding, g_ad_switch_binding;
void dm_audio_device_changed(void) {
    hle_signal_system_event_binding(atomic_load(&g_ad_binding));
    hle_signal_system_event_binding(atomic_load(&g_ad_switch_binding));
}
HLE_FORCE("_ZN2nn5audio39AcquireAudioDeviceNotificationForOutputEPNS_2os11SystemEventE", "output device change notification: signaled when the host route changes", Result, h_ad_Notify, void *ev) {
    int expected = AD_FREE;
    if (!atomic_compare_exchange_strong(&g_ad_notify, &expected, AD_CHANGING)) return 0x499;
    dm_audio_route();   // start watching the route before publishing the subscriber
    hle_bind_system_event(ev, 0);
    atomic_store(&g_ad_binding, hle_system_event_binding(ev));
    atomic_store(&g_ad_notify, AD_BOUND);
    return RES_OK;
}
// SDK 21's name of the same call (Splatoon Raiders' main+0x353b4d8; it tests the Result as above). Fire Emblem Fortune's Weave's sdk (SDK 22.2.0) calls it on an audio thread at
// start (main+0xe7b9c): unserved, its user session with aud:u aborted (Result 0xe15). That sdk's version (sdk+0x1f1e00) keeps no per-process flag and attaches the event AutoClear;
// the two differ only on a second acquire (0x499 here), which no game has been seen to make
HLE_FORCE("_ZN2nn5audio36AcquireAudioOutputDeviceNotificationEPNS_2os11SystemEventE", "output device change notification (SDK 21 name): follows the host route", Result, h_ad_Notify21, void *ev) { return h_ad_Notify(ev); }
// Its release (Nintendo Switch Sports Resort, main+0x3af119c). The SDK's (sdk+0x1f2ac0) asks aud:u through the device session coordinator (unserved: it would abort as the acquire did),
// then destroys the event; the game destroys the event itself only if it is still initialized afterwards (main+0x3af11a0). The host destroys the event it bound, which drops the
// binding, and clears the flag so a later acquire binds again; with nothing acquired there is nothing to destroy. Returns nothing (the SDK aborts on a failed release)
HLE_FORCE("_ZN2nn5audio36ReleaseAudioOutputDeviceNotificationEPNS_2os11SystemEventE", "release the output device change notification (SDK 21 name): the event is destroyed",
          void, h_ad_NotifyRelease21, void *ev) {
    int expected = AD_BOUND;
    if (!atomic_compare_exchange_strong(&g_ad_notify, &expected, AD_CHANGING)) return;
    // Keep another acquire out until destruction is complete; it must not publish a binding that this release clears.
    atomic_store(&g_ad_binding, 0);
    static void (*destroy)(void *); if (!destroy) destroy = gsym("_ZN2nn2os18DestroySystemEventEPNS0_15SystemEventTypeE");
    destroy(ev);
    atomic_store(&g_ad_notify, AD_FREE);
}
// The input twin (Portal 2's main+0x19f37c, on its audio thread at start): the same shape with a flag of its own (SDK 13.3.0 sdk+0x56300: +0x851, the output's +0x852)
static atomic_int g_ad_notify_in;
HLE_FORCE("_ZN2nn5audio38AcquireAudioDeviceNotificationForInputEPNS_2os11SystemEventE", "input device change notification: bound, never signaled (the host has no microphone)", Result, h_ad_NotifyIn, void *ev) {
    if (atomic_exchange(&g_ad_notify_in, 1)) return 0x499;
    hle_bind_system_event(ev, 0); return RES_OK;
}
// SDK 7 names of the two above (Super Mario Odyssey): the device-switch event and the active channel count
HLE_FORCE("_ZN2nn5audio36AcquireAudioDeviceSwitchNotificationEPNS_2os11SystemEventE", "output device switch notification (SDK 7 name): follows the host route", void, h_ad_Notify7, void *ev) {
    dm_audio_route(); hle_bind_system_event(ev, 0);
    atomic_store(&g_ad_switch_binding, hle_system_event_binding(ev));
}
HLE_FORCE("_ZN2nn5audio21GetActiveChannelCountEv", "output channel count (SDK 7 name): the route's", int, h_ad_Channels7, void) { return dm_audio_route(); }
#endif /* !DM_TEST_AUDREN_SIMD */
