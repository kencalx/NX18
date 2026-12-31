// nn::audio AudioOut: the game (FMOD nx output layer) appends PCM buffers block by block; once played the system puts them back on the "released" queue and signals the event.
// Host: real audio output = CoreAudio AudioUnit (Mac DefaultOutput / iOS RemoteIO); silent sink = consumes buffers in real time (no sound, pacing matches the real device).
//       iOS defaults to real audio output (the product must have sound), tests that want silence set DM_AUDIO=0 explicitly; Mac defaults to the silent sink (replay / gate checks are silent), DM_AUDIO=1 for real audio output.
// The contents of AudioOut / AudioOutParameter are read and written only through the interfaces below; the host defines its own internal layout and only writes the front part of the structs (AudioOut: the SDK's own fields, au_info). AudioOutBuffer is the exception: it is the SDK's own struct (aout_buf, hle.h), filled and read by the SDK's own descriptor functions
#include "hle.h"
#include "audio_io.h"   // DM_AUDIO_IO_MS
#include "dm_gov.h"
#include "dm_spin.h"
#include "dm_line.h"
#define DM_SPATIAL_WEAK 1
#include "spatial_audio.h"
#define DM_REPLAY_CLIP_WEAK 1
#include "replay_clip.h"
#define DM_STREAM_WEAK 1
#include "dm_stream.h"
#include <math.h>
#if defined(__aarch64__)
#include <arm_neon.h>
#endif
#include <AudioToolbox/AudioToolbox.h>
#include <TargetConditionals.h>
#include <dispatch/dispatch.h>
#include <sched.h>
#include <stdatomic.h>
#include <unistd.h>
#if TARGET_OS_IPHONE
int dm_ios_output_channels(void);   // front_ios.m: the audio session's output channel count
#endif

enum { FMT_PCM16 = 2, STATE_STARTED = 0, STATE_STOPPED = 1, RATE = 48000, STAGED_FRAMES = RATE / 100 };
enum { BK_NONE, BK_AU, BK_NULL };   // what is consuming an output's queue right now (aout.backend)
enum { AU_IDLE, AU_STARTING, AU_CANCELED, AU_WAIT_CALLBACK, AU_STOPPING };   // AU_STOPPING: a worker is inside AudioOutputUnitStop, off g_aos_lock (au_stop_device); the device is held meanwhile
enum { AU_GUEST_AUDIO_OUT, AU_OUTPUT_STREAM, AU_PCM_OUT, AU_DEVICE_SINK };

#define QMAX 64
#define RELMAX QMAX                    // Released max = number of in-flight buffers (the game must take a buffer back before it can append again), same limit as pending
typedef struct { uint64_t calls, count, qsum, underruns, zero_bytes; uint32_t fmin, fmax; } audio_stats;
typedef struct {
    // Read-mostly / lifecycle configuration (set at open or under g_aos_lock)
    void *event;                       // Guest SystemEvent: signaled whenever a buffer is released
    int ch;                            // channels the guest writes (the AudioOut's channel count)
    int allow_early_release;           // Guest AudioOut can reuse a descriptor as soon as its PCM is copied
    _Atomic int tight_aout;            // Set when this stream triggered g_io_tight_aout; closing all tight streams clears it
    int sink_pcm;                      // host DeviceSink blocks contain six channels plus their pre-clamped stereo fold
    int dev_ch;                        // channels the AudioUnit takes; six-channel guest/DeviceSink outputs follow the route, other outputs keep their count
    AudioUnit au;
    int start_phase, reset_pending, mute;   // a reset during a start or a stop replaces the unit after the HAL call returns
    int unit_lost;                          // a new unit (media services reset, route change) could not be made: the next route change tries again
    int closed;                             // Close returned while a start was in flight: that start's worker frees the output
    uint64_t route_t, route_up;            // under g_aos_lock: a route change restarted the AudioUnit at route_t (au_route_restart), its start returned route_up ns later; the device is then the queue's only consumer
    uint32_t dev;                          // Mac: the AudioDeviceID the unit plays on (au_buffer), so a CurrentDevice notification for the same device is no route change
    int backend;                       // BK_*: the running consumer. Start, Stop and the background suspend change it only under g_aos_lock and act on it rather than re-deriving it from state and g_suspended
    pthread_t null_th; _Atomic int null_run;
    dispatch_semaphore_t notify_sem;
    pthread_t notify_th; _Atomic int notify_run, notify_pending, notify_armed;
    dispatch_semaphore_t rel_sem;      // Host outputs only (dm_pcmout_open): signaled for each release, so the in-process audio renderer blocks instead of polling (dm_pcmout_wait)
    struct aout_rel_box *rel_box;      // Refcounted teardown guard around rel_sem so dispatch_release never traps with SIGTRAP while a waiter is blocked
    _Atomic int freed;                 // Guards aout_free() idempotency across close / worker teardown races
    int id;                            // open sequence number (#N in the log; tells simultaneous outputs apart, e.g. Engage's Wwise and Unity's built-in FMOD)
    int nlog;                          // Start / Stop / Close lines logged so far (at most 32 per output)
    audio_stats st_report; _Atomic int st_pending; // one snapshot, consumed by the watchdog or Close under g_aos_lock
    uint64_t wd_n, wd_t;               // watchdog: callback count last seen and when it last moved (under g_aos_lock); after a healthy tick, the time of the last callback itself (wd_pass)
    int stalled, retry_ms; uint64_t retry_at;   // the device stopped calling back (or would not start): the silent sink stands in and the watchdog retries the AudioUnit at retry_at, backing off
    dm_spatial_ctx *spatial;           // AUSpatialMixer context for 5.1->2ch spatialization when hardware is stereo and DM_SPATIAL_AUDIO is active

    // Guest-producer cache line (128 B isolated from RT consumer fields to eliminate false sharing)
    _Alignas(128) pthread_mutex_t m;
    _Atomic uint32_t q_tail;           // Pending tail written by game side, read by RT consumer
    _Atomic uint32_t rel_head;         // Released head written by game side, read by RT consumer
    _Atomic int state;
    _Atomic uint32_t vol;              // SetAudioOutVolume gain as float bits (1.0 at open), applied to the samples as they are pulled
    aout_buf *q[QMAX];                 // Pending ring: written by game side, read by output side

    // RT-callback consumer cache line (128 B isolated from guest producer fields)
    _Alignas(128) _Atomic uint32_t q_head;
    _Atomic uint32_t q_played;         // Playback head; trails q_head by one while a guest block's tail is staged
    _Atomic uint32_t rel_tail;         // Released tail written by output side, read by game side; q_head == rel_tail once release publication completes
    uint32_t rt_load_ema_pm;           // RT callback load EMA (callback_ns / period_ns in permille [0..1000])
    _Atomic uint64_t played_bytes;     // PCM handed to the active consumer since open
    uint64_t pos;                      // Bytes already played of the current block
    size_t staged_pos, staged_size;    // Owned by the active consumer, like pos
    _Atomic int hold_device;           // callbacks output silence until the silent sink has joined
    _Atomic int in_render;             // 1 while au_render reads hold_device and pulls (seq_cst, against hold_quiesce): a holder knows no device pull is still in flight
    _Atomic uint64_t under_n, under_b; // underruns: times the pending queue was empty when the callback needed data / zero-filled bytes
    _Atomic uint64_t under_last_ns;    // now_ns() of the most recent post-boot non-null underrun, for Bowser's 2 s spatial DSP shield
    _Atomic uint64_t under_bypass_until_ns; // latched 2 s BYPASS_2C hold deadline so EMA decay during bypass does not oscillate
    _Atomic uint64_t cb_n;             // device callbacks of this output (the watchdog's evidence that the device still plays it)
    _Atomic uint64_t cb_t;             // now_ns() at the last device callback, stored before cb_n moves (release), so a watchdog that sees the count move sees this time too
    uint64_t st_calls, st_count, st_qsum, st_u0, st_ub0; uint32_t st_fmin, st_fmax;   // callback-owned accumulators
    aout_buf *rel[RELMAX];             // Released ring: written by output side, read by game side
    uint8_t staged[STAGED_FRAMES * sizeof(int16_t) * 8]; // Up to 10 ms of PCM for at most eight channels
} aout;

// Registry of open outputs: suspended / resumed all at once by the front-end lifecycle (going to background).
// g_aos_lock also serializes every backend change (Start / Stop / suspend / resume). Start used to mark the output started and pick its backend outside it: a suspend in between
// started a silent sink, then Start started a second one over the same single-consumer queues (or the AudioUnit beside it); a Stop racing a suspend joined a sink that never existed
#define AOMAX 8
static aout *g_aos[AOMAX];
static pthread_mutex_t g_aos_lock = PTHREAD_MUTEX_INITIALIZER;
// The watchdog waits on g_wd_cv with its tick as the timeout; a start that begins waiting for its first callback signals it (au_start_device, under g_aos_lock), so the handoff from the silent sink to
// the device never waits out a 250 ms tick (the device plays silence until the watchdog sees that callback). Its passes by the tick they waited, 50 ms or the healthy one, go on the callback statistics line
static pthread_cond_t g_wd_cv = PTHREAD_COND_INITIALIZER;
static _Atomic uint64_t g_wd_fast, g_wd_slow, g_wd_stale;   // passes by tick, and passes after a healthy tick whose last callback was over 50 ms old (a suspicion, wd_pass)
static int g_suspended;
enum { AO_CACHE_N = 16, AO_CACHE_MASK = 15 };
static struct { _Atomic(const void *) k; _Atomic(aout *) a; } g_ao_cache[AO_CACHE_N];
typedef union { _Atomic uint32_t seq; char pad[128]; } ao_cache_seq_line_t;
_Static_assert(sizeof(ao_cache_seq_line_t) == 128, "ao_cache_seq_line_t 128B");
_Alignas(128) static ao_cache_seq_line_t g_ao_cache_seq_line_ __attribute__((aligned(128), used)) = {0};
static inline unsigned ao_cache_slot(const void *g) {
    uintptr_t x = (uintptr_t)g;
    return (unsigned)(((x >> 4) ^ (x >> 11)) & AO_CACHE_MASK);
}
static void ao_cache_set_locked(const void *g, aout *a) {
    unsigned idx = ao_cache_slot(g);
    uint32_t s = atomic_load_explicit(&g_ao_cache_seq_line_.seq, memory_order_relaxed);
    atomic_store_explicit(&g_ao_cache_seq_line_.seq, s + 1u, memory_order_relaxed);
    atomic_thread_fence(memory_order_release);
    atomic_store_explicit(&g_ao_cache[idx].k, g, memory_order_relaxed);
    atomic_store_explicit(&g_ao_cache[idx].a, a, memory_order_relaxed);
    atomic_store_explicit(&g_ao_cache_seq_line_.seq, s + 2u, memory_order_release);
}
static void ao_cache_del_locked(const void *g) {
    unsigned idx = ao_cache_slot(g);
    if (atomic_load_explicit(&g_ao_cache[idx].k, memory_order_relaxed) != g) return;
    uint32_t s = atomic_load_explicit(&g_ao_cache_seq_line_.seq, memory_order_relaxed);
    atomic_store_explicit(&g_ao_cache_seq_line_.seq, s + 1u, memory_order_relaxed);
    atomic_thread_fence(memory_order_release);
    atomic_store_explicit(&g_ao_cache[idx].k, NULL, memory_order_relaxed);
    atomic_store_explicit(&g_ao_cache[idx].a, NULL, memory_order_relaxed);
    atomic_store_explicit(&g_ao_cache_seq_line_.seq, s + 2u, memory_order_release);
}
static void audio_mutex_init_pi(pthread_mutex_t *mu) {
    pthread_mutexattr_t attr;
    if (pthread_mutexattr_init(&attr) == 0) {
        (void)pthread_mutexattr_setprotocol(&attr, PTHREAD_PRIO_INHERIT);
        if (pthread_mutex_init(mu, &attr) == 0) { pthread_mutexattr_destroy(&attr); return; }
        pthread_mutexattr_destroy(&attr);
    }
    pthread_mutex_init(mu, NULL);
}
static aout *ao(const void *g) {
    unsigned idx = ao_cache_slot(g);
    uint32_t s1 = atomic_load_explicit(&g_ao_cache_seq_line_.seq, memory_order_acquire);
    if ((s1 & 1u) == 0u) {
        const void *ck = atomic_load_explicit(&g_ao_cache[idx].k, memory_order_relaxed);
        aout *ca = (ck == g) ? atomic_load_explicit(&g_ao_cache[idx].a, memory_order_relaxed) : NULL;
        atomic_thread_fence(memory_order_acquire);
        if (ca && atomic_load_explicit(&g_ao_cache_seq_line_.seq, memory_order_relaxed) == s1) return ca;
    }
    aout *a = objmap_get(g);
    if (!a) die("AudioOut %p was not created by the host", g);
    return a;
}
// the call site as "module+offset"; "host" when the host itself calls (in-process audio renderer)
static const char *site(void *lr, char *buf, size_t n) {
    module_t *m = lr ? module_of(lr) : NULL;
    if (m) snprintf(buf, n, "%s+%#llx", m->name, (unsigned long long)((uint8_t *)lr - m->base)); else snprintf(buf, n, "host");
    return buf;
}
// Start / Stop / Close: at most 32 lines per output; middleware calls them only at init, suspend and resume, more means it keeps toggling
static void au_note(aout *a, const char *what, void *lr) {
    char b[64];
    if (a->nlog < 32) { a->nlog++; LOG("audio #%d %s (call site %s)%s", a->id, what, site(lr, b, sizeof b), a->nlog == 32 ? "; not logged from here on" : ""); }
}

// DM_AUDIO_IO_MS (audio_io.h): read once; the granted duration as frames at 48 kHz, published when DM_AUDIO_IO_MS is set or adaptive 10 ms is active
DM_LINE(_Atomic uint32_t, g_io_frames, 0);
#define g_io_frames (g_io_frames_line_.g_io_frames)
DM_LINE(_Atomic int, g_io_tight_aout, 0);
#define g_io_tight_aout (g_io_tight_aout_line_.g_io_tight_aout)
DM_LINE(_Atomic int, g_io_adapt_ms, 5);
#define g_io_adapt_ms (g_io_adapt_ms_line_.g_io_adapt_ms)
DM_LINE(_Atomic uint64_t, g_io_cool_since_ns, 0);
#define g_io_cool_since_ns (g_io_cool_since_ns_line_.g_io_cool_since_ns)
DM_LINE(_Atomic uint32_t, g_io_tight_hits, 0);
#define g_io_tight_hits (g_io_tight_hits_line_.g_io_tight_hits)
__attribute__((weak)) int dm_low_power_now(void) { return 0; }
__attribute__((weak)) int front_env_copy(const char *name, char *out, size_t cap) {
    (void)name; (void)out; (void)cap;
    return 0;
}
static int audio_io_preset_battery(void) {
    char pbuf[32];
    if (front_env_copy("DM_PRESET", pbuf, sizeof pbuf)) return !strcasecmp(pbuf, "battery");
    const char *pe = getenv("DM_PRESET");
    return pe && !strcasecmp(pe, "battery");
}
int dm_audio_io_ms(void) {
    static _Atomic int v = -1; int r = atomic_load_explicit(&v, memory_order_relaxed);
    if (r < 0) {
        int bad; const char *e = getenv("DM_AUDIO_IO_MS"); r = audio_io_ms_parse(e, &bad);
        if (bad) LOG("[RED] DM_AUDIO_IO_MS=%s is not a whole number of milliseconds (5-20): the default 5 ms", e);
        atomic_store_explicit(&v, r, memory_order_relaxed);
    }
    return r;
}
int dm_audio_io_effective_ms(void) {
    int req = dm_audio_io_ms();
    if (req > 0) return req;
    if (atomic_load_explicit(&g_io_tight_aout, memory_order_relaxed) != 0) {
        atomic_store_explicit(&g_io_adapt_ms, AUDIO_IO_MS_DEFAULT, memory_order_relaxed);
        atomic_store_explicit(&g_io_cool_since_ns, 0, memory_order_relaxed);
        return AUDIO_IO_MS_DEFAULT;
    }
    int want_10 = (dm_low_power_now() != 0) || (dm_thermal_fast() >= 1) || audio_io_preset_battery();
    int cur = atomic_load_explicit(&g_io_adapt_ms, memory_order_relaxed);
    if (want_10) {
        atomic_store_explicit(&g_io_cool_since_ns, 0, memory_order_relaxed);
        if (cur != 10) atomic_store_explicit(&g_io_adapt_ms, 10, memory_order_relaxed);
        return 10;
    }
    if (cur == 10) {
        // 15 s hysteresis cooldown before stepping back from 10 ms to 5 ms.
        uint64_t t = now_ns();
        uint64_t cs = atomic_load_explicit(&g_io_cool_since_ns, memory_order_relaxed);
        if (!cs) {
            atomic_store_explicit(&g_io_cool_since_ns, t ? t : 1ull, memory_order_relaxed);
            return 10;
        }
        if (t >= cs && (t - cs) < 15000000000ull) return 10;
        atomic_store_explicit(&g_io_cool_since_ns, 0, memory_order_relaxed);
        atomic_store_explicit(&g_io_adapt_ms, AUDIO_IO_MS_DEFAULT, memory_order_relaxed);
    }
    return AUDIO_IO_MS_DEFAULT;
}
void dm_audio_io_granted(double seconds) {
    if (!(seconds > 0)) return;
    int req = dm_audio_io_ms();
    int eff = dm_audio_io_effective_ms();
    uint32_t f = (uint32_t)(seconds * RATE + 0.5), was = atomic_exchange_explicit(&g_io_frames, f, memory_order_relaxed);
    if (f != was) {
        if (req) LOG("audio I/O buffer (DM_AUDIO_IO_MS=%d): %.2f ms granted, %u frames; the host's audio renderer keeps %d blocks of 5 ms in flight", req, seconds * 1000, f, audio_io_blocks(f));
        else if (eff > AUDIO_IO_MS_DEFAULT) LOG("audio I/O buffer (adaptive %d ms): %.2f ms granted, %u frames; the host's audio renderer keeps %d blocks of 5 ms in flight", eff, seconds * 1000, f, audio_io_blocks(f));
        else if (audio_io_blocks(f) > 4 && audio_io_blocks(f) != audio_io_blocks(was)) LOG("audio I/O buffer: %.2f ms granted by route, %u frames; the host's audio renderer keeps %d blocks of 5 ms in flight", seconds * 1000, f, audio_io_blocks(f));
    }
}
uint32_t dm_audio_io_frames(void) { return atomic_load_explicit(&g_io_frames, memory_order_relaxed); }

static void notify_release(aout *a) {
    atomic_store_explicit(&a->notify_pending, 1, memory_order_release);
    if (atomic_exchange_explicit(&a->notify_armed, 1, memory_order_acq_rel) == 0)
        dispatch_semaphore_signal(a->notify_sem);
}

void dm_host_helper_qos(qos_class_t q);   // hle_thread.c: a helper thread sets its own class (a plain pthread_create gives the default one; DM_HELPER_QOS)
__attribute__((weak)) void dm_thread_promote_display_qos_below(int max_prio) { (void)max_prio; }   // hle_thread.c: keep guest AudioOut / OutputStream feeders at prio <= 45 at USER_INTERACTIVE under iOS DM_QOS_MAP
__attribute__((weak)) int dm_thread_promote_audio_qos_below(int max_prio) { (void)max_prio; return 0; }
static void *event_notify(void *p) {
    aout *a = p; dm_host_helper_qos(QOS_CLASS_USER_INTERACTIVE);   // the game's audio thread waits on the release event it signals
    for (;;) {
        dispatch_semaphore_wait(a->notify_sem, DISPATCH_TIME_FOREVER);
        if (atomic_exchange_explicit(&a->notify_pending, 0, memory_order_acq_rel) && a->event)
            hle_signal_system_event(a->event);
        // Acquire a producer that saw the old armed=1, so the pending recheck
        // cannot miss its release. Otherwise the producer or our re-arm posts.
        // A release-only store permits pending=1/armed=0 with both sides asleep.
        atomic_exchange_explicit(&a->notify_armed, 0, memory_order_acq_rel);
        if (!atomic_load_explicit(&a->notify_run, memory_order_acquire)) break;
        if (atomic_load_explicit(&a->notify_pending, memory_order_acquire) &&
            atomic_exchange_explicit(&a->notify_armed, 1, memory_order_acq_rel) == 0)
            dispatch_semaphore_signal(a->notify_sem);
    }
    return NULL;
}

// Scale PCM16 samples in-place by SetAudioOutVolume gain bits (vb), saturating to int16.
static void dm_audio_scale_vol_s16(int16_t *s16, uint64_t ns, uint32_t vb) {
    if (vb == 0x3f800000u || !ns) return;
    float v; memcpy(&v, &vb, 4);
    if (!isfinite(v) || v <= 0.f) {
        memset(s16, 0, (size_t)ns * sizeof(int16_t));
        return;
    }
    uint64_t i = 0;
#if defined(__aarch64__)
    float32x4_t vf = vdupq_n_f32(v);
    float32x4_t vlo = vdupq_n_f32(-32768.f);
    float32x4_t vhi = vdupq_n_f32(32767.f);
    for (; i + 16 <= ns; i += 16) {
        int16x8_t sa = vld1q_s16(s16 + i);
        int16x8_t sb = vld1q_s16(s16 + i + 8);
        float32x4_t f0 = vminq_f32(vmaxq_f32(vmulq_f32(vcvtq_f32_s32(vmovl_s16(vget_low_s16(sa))), vf), vlo), vhi);
        float32x4_t f1 = vminq_f32(vmaxq_f32(vmulq_f32(vcvtq_f32_s32(vmovl_high_s16(sa)), vf), vlo), vhi);
        float32x4_t f2 = vminq_f32(vmaxq_f32(vmulq_f32(vcvtq_f32_s32(vmovl_s16(vget_low_s16(sb))), vf), vlo), vhi);
        float32x4_t f3 = vminq_f32(vmaxq_f32(vmulq_f32(vcvtq_f32_s32(vmovl_high_s16(sb)), vf), vlo), vhi);
        int16x8_t ra = vqmovn_high_s32(vqmovn_s32(vcvtq_s32_f32(f0)), vcvtq_s32_f32(f1));
        int16x8_t rb = vqmovn_high_s32(vqmovn_s32(vcvtq_s32_f32(f2)), vcvtq_s32_f32(f3));
        vst1q_s16(s16 + i, ra);
        vst1q_s16(s16 + i + 8, rb);
    }
    for (; i + 8 <= ns; i += 8) {
        int16x8_t s = vld1q_s16(s16 + i);
        float32x4_t f0 = vcvtq_f32_s32(vmovl_s16(vget_low_s16(s)));
        float32x4_t f1 = vcvtq_f32_s32(vmovl_high_s16(s));
        f0 = vminq_f32(vmaxq_f32(vmulq_f32(f0, vf), vlo), vhi);
        f1 = vminq_f32(vmaxq_f32(vmulq_f32(f1, vf), vlo), vhi);
        int16x4_t r0 = vqmovn_s32(vcvtq_s32_f32(f0));
        int16x8_t r = vqmovn_high_s32(r0, vcvtq_s32_f32(f1));
        vst1q_s16(s16 + i, r);
    }
#endif
    for (; i < ns; i++) {
        float x = (float)s16[i] * v;
        s16[i] = (int16_t)(x > 32767.f ? 32767.f : x < -32768.f ? -32768.f : x);
    }
}

// Downmix interleaved 5.1 PCM16 (FL, FR, C, LFE, BL, BR) to stereo using the audio renderer's default Q15 weights.
// Uses the exact overflow-free identity ((p0*32768 + p2*23167 + p3*8224 + p4*23167) >> 15) == p0 + ((p2*23167 + p3*8224 + p4*23167) >> 15)
// (|p2*23167 + p3*8224 + p4*23167| <= 32768 * 54558 = 1,787,756,544 < INT32_MAX).
static void dm_audio_downmix_6to2_s16(int16_t *out, const int16_t *src, uint64_t frames) {
    enum { CF = 32768, CC = 23167, CL = 8224, CB = 23167 };
    uint64_t i = 0;
#if defined(__aarch64__)
    if ((((uintptr_t)src) & 3u) == 0) {
        for (; i + 16 <= frames; i += 16) {
            for (uint64_t h = 0; h < 16; h += 8) {
                int32x4x3_t qa = vld3q_s32((const int32_t *)(const void *)(src + 6 * (i + h)));
                int32x4x3_t qb = vld3q_s32((const int32_t *)(const void *)(src + 6 * (i + h + 4)));
                int16x8_t a0 = vreinterpretq_s16_s32(qa.val[0]), b0 = vreinterpretq_s16_s32(qb.val[0]);
                int16x8_t a1 = vreinterpretq_s16_s32(qa.val[1]), b1 = vreinterpretq_s16_s32(qb.val[1]);
                int16x8_t a2 = vreinterpretq_s16_s32(qa.val[2]), b2 = vreinterpretq_s16_s32(qb.val[2]);
                int16x8_t fl = vuzp1q_s16(a0, b0), fr = vuzp2q_s16(a0, b0);
                int16x8_t c  = vuzp1q_s16(a1, b1), lfe = vuzp2q_s16(a1, b1);
                int16x8_t bl = vuzp1q_s16(a2, b2), br = vuzp2q_s16(a2, b2);
                int32x4_t c_lo = vmlal_n_s16(vmull_n_s16(vget_low_s16(c), (int16_t)CC), vget_low_s16(lfe), (int16_t)CL);
                int32x4_t c_hi = vmlal_high_n_s16(vmull_high_n_s16(c, (int16_t)CC), lfe, (int16_t)CL);
                int32x4_t l_lo = vaddw_s16(vshrq_n_s32(vmlal_n_s16(c_lo, vget_low_s16(bl), (int16_t)CB), 15), vget_low_s16(fl));
                int32x4_t l_hi = vaddw_high_s16(vshrq_n_s32(vmlal_high_n_s16(c_hi, bl, (int16_t)CB), 15), fl);
                int32x4_t r_lo = vaddw_s16(vshrq_n_s32(vmlal_n_s16(c_lo, vget_low_s16(br), (int16_t)CB), 15), vget_low_s16(fr));
                int32x4_t r_hi = vaddw_high_s16(vshrq_n_s32(vmlal_high_n_s16(c_hi, br, (int16_t)CB), 15), fr);
                int16x8_t lo_l = vqmovn_high_s32(vqmovn_s32(l_lo), l_hi);
                int16x8_t lo_r = vqmovn_high_s32(vqmovn_s32(r_lo), r_hi);
                int16x8x2_t st = {{ lo_l, lo_r }};
                vst2q_s16(out + 2 * (i + h), st);
            }
        }
        for (; i + 8 <= frames; i += 8) {
            int32x4x3_t qa = vld3q_s32((const int32_t *)(const void *)(src + 6 * i));
            int32x4x3_t qb = vld3q_s32((const int32_t *)(const void *)(src + 6 * (i + 4)));
            int16x8_t a0 = vreinterpretq_s16_s32(qa.val[0]), b0 = vreinterpretq_s16_s32(qb.val[0]);
            int16x8_t a1 = vreinterpretq_s16_s32(qa.val[1]), b1 = vreinterpretq_s16_s32(qb.val[1]);
            int16x8_t a2 = vreinterpretq_s16_s32(qa.val[2]), b2 = vreinterpretq_s16_s32(qb.val[2]);
            int16x8_t fl = vuzp1q_s16(a0, b0), fr = vuzp2q_s16(a0, b0);
            int16x8_t c  = vuzp1q_s16(a1, b1), lfe = vuzp2q_s16(a1, b1);
            int16x8_t bl = vuzp1q_s16(a2, b2), br = vuzp2q_s16(a2, b2);
            int32x4_t c_lo = vmlal_n_s16(vmull_n_s16(vget_low_s16(c), (int16_t)CC), vget_low_s16(lfe), (int16_t)CL);
            int32x4_t c_hi = vmlal_high_n_s16(vmull_high_n_s16(c, (int16_t)CC), lfe, (int16_t)CL);
            int32x4_t l_lo = vaddw_s16(vshrq_n_s32(vmlal_n_s16(c_lo, vget_low_s16(bl), (int16_t)CB), 15), vget_low_s16(fl));
            int32x4_t l_hi = vaddw_high_s16(vshrq_n_s32(vmlal_high_n_s16(c_hi, bl, (int16_t)CB), 15), fl);
            int32x4_t r_lo = vaddw_s16(vshrq_n_s32(vmlal_n_s16(c_lo, vget_low_s16(br), (int16_t)CB), 15), vget_low_s16(fr));
            int32x4_t r_hi = vaddw_high_s16(vshrq_n_s32(vmlal_high_n_s16(c_hi, br, (int16_t)CB), 15), fr);
            int16x8_t lo_l = vqmovn_high_s32(vqmovn_s32(l_lo), l_hi);
            int16x8_t lo_r = vqmovn_high_s32(vqmovn_s32(r_lo), r_hi);
            int16x8x2_t st = {{ lo_l, lo_r }};
            vst2q_s16(out + 2 * i, st);
        }
    }
#endif
    for (; i < frames; i++) {
        const int16_t *p = src + 6 * i;
        int64_t c = (int64_t)p[2] * CC + (int64_t)p[3] * CL;
        int64_t l = ((int64_t)p[0] * CF + c + (int64_t)p[4] * CB) >> 15;
        int64_t r = ((int64_t)p[1] * CF + c + (int64_t)p[5] * CB) >> 15;
        out[2 * i]     = (int16_t)(l > 32767 ? 32767 : l < -32768 ? -32768 : l);
        out[2 * i + 1] = (int16_t)(r > 32767 ? 32767 : r < -32768 ? -32768 : r);
    }
}

// Gate Bowser audio underrun telemetry on post-boot gameplay so pre-frame-1 pipeline-prepare stalls
// and 0-FPS loading screens do not dump thousands of boot underruns into the governor.
__attribute__((weak)) _Atomic uint64_t dm_present_done_ns;
static inline int audio_underrun_post_boot(void) {
    if (dm_gov_phase_now() == NX_GOV_PHASE_LOADING_0FPS) return 0;
    uint64_t p_ns = atomic_load_explicit(&dm_present_done_ns, memory_order_relaxed);
    uint32_t evals = 0u;
#ifndef NX_DM_GOV_STRONG
    if (&dm_gov_ctrl_line_)
#endif
    {
        evals = atomic_load_explicit(&dm_gov_ctrl_line_.evals, memory_order_relaxed);
    }
    return (p_ns != 0ull || evals > 0u);
}

// Copy PCM to the active consumer and return buffers once the host no longer needs their memory.
// When skip_copy is set (or output gain is <= 0 / non-finite), queue/release/played accounting runs identically
// without copying dead PCM bytes or running the SIMD volume scaler.
static void pull_pcm_ex(aout *a, uint8_t *dst, uint64_t n, int stage_tail, int skip_copy) {
    int released = 0;
    uint64_t requested = n;
    uint32_t vb = atomic_load_explicit(&a->vol, memory_order_relaxed);
    float vf; memcpy(&vf, &vb, 4);
    int gain_zero = (!isfinite(vf) || vf <= 0.f);
    int discard = skip_copy || gain_zero;
    int16_t *s16 = (int16_t *)dst; uint64_t ns = n / 2;
    if (discard && dst && n) memset(dst, 0, (size_t)n);
    uint32_t qh = atomic_load_explicit(&a->q_head, memory_order_relaxed);
    if (a->staged_pos < a->staged_size && atomic_load_explicit(&a->state, memory_order_acquire) == STATE_STARTED) {
        size_t ready = a->staged_size - a->staged_pos;
        size_t used = n < ready ? (size_t)n : ready;
        if (!discard && dst) memcpy(dst, a->staged + a->staged_pos, used);
        a->staged_pos += used;
        if (dst) dst += used;
        n -= used;
        if (a->staged_pos == a->staged_size)
            atomic_store_explicit(&a->q_played, qh, memory_order_release);
    }
    while (n) {
        uint32_t qt = atomic_load_explicit(&a->q_tail, memory_order_acquire);
        if (qh == qt || atomic_load_explicit(&a->state, memory_order_acquire) != STATE_STARTED) {
            if (qh == qt && atomic_load_explicit(&a->state, memory_order_acquire) == STATE_STARTED) {
                atomic_fetch_add(&a->under_n, 1);
                atomic_fetch_add(&a->under_b, n);
                if (!atomic_load_explicit(&a->null_run, memory_order_relaxed) && audio_underrun_post_boot()) {
                    uint64_t u_now = now_ns();
                    atomic_store_explicit(&a->under_last_ns, u_now, memory_order_relaxed);
                    if (a->rt_load_ema_pm >= 550u) {
                        atomic_store_explicit(&a->under_bypass_until_ns, u_now + 2000000000ull, memory_order_relaxed);
                    }
                    if (!dm_audio_io_ms() && a->allow_early_release && atomic_load_explicit(&g_io_adapt_ms, memory_order_relaxed) > AUDIO_IO_MS_DEFAULT) {
                        atomic_store_explicit(&a->tight_aout, 1, memory_order_relaxed);
                        atomic_store_explicit(&g_io_tight_aout, 1, memory_order_relaxed);
                    }
                    dm_gov_note_audio_underrun();
                }
            }
            if (!discard && dst) memset(dst, 0, n);
            break; }
        aout_buf *b = a->q[qh & (QMAX - 1)];
        uint64_t bsz = (b && b->ptr) ? b->size : 0;
        if (a->pos > bsz) a->pos = bsz;
        uint64_t k = bsz - a->pos; if (k > n) k = n;
        if (k && !discard && dst) memcpy(dst, (uint8_t *)b->ptr + a->pos, k);
        if (dst) dst += k;
        n -= k; a->pos += k;
        uint64_t tail = bsz - a->pos;
        // A request of any size can leave part of a block queued. Copy that tail before returning the guest buffer
        // so its producer has until the next callback to refill it, even when it only submits two blocks.
        if (!n && stage_tail && tail && tail <= sizeof a->staged &&
            tail <= STAGED_FRAMES * sizeof(int16_t) * (unsigned)a->ch) {
            memcpy(a->staged, (uint8_t *)b->ptr + a->pos, (size_t)tail);
            a->staged_pos = 0; a->staged_size = (size_t)tail;
            a->pos = bsz;
        }
        if (a->pos >= bsz) {
            uint32_t rw = atomic_load_explicit(&a->rel_tail, memory_order_relaxed);
            uint32_t rr = atomic_load_explicit(&a->rel_head, memory_order_acquire);
            if (rw - rr == RELMAX) die("AudioOut released queue overflow");
            a->rel[rw & (RELMAX - 1)] = b;
            qh++;
            atomic_store_explicit(&a->q_head, qh, memory_order_release);
            if (a->staged_pos == a->staged_size)
                atomic_store_explicit(&a->q_played, qh, memory_order_release);
            atomic_store_explicit(&a->rel_tail, rw + 1, memory_order_release);
            a->pos = 0; released = 1;
        }
    }
    if (requested != n)
        atomic_fetch_add_explicit(&a->played_bytes, requested - n, memory_order_relaxed);
    if (!discard && s16)
        dm_audio_scale_vol_s16(s16, ns, vb);   // the output's volume (SetAudioOutVolume), as the audout session applies it to the PCM16 it plays; saturating
    if (released) {
        if (a->event) notify_release(a);   // the notify thread only signals the guest's event: outputs without one (the host's renderer output, games that poll) need no wake-up
        if (a->rel_sem) dispatch_semaphore_signal(a->rel_sem);
    }
}

static void pull_pcm(aout *a, uint8_t *dst, uint64_t n, int stage_tail) { pull_pcm_ex(a, dst, n, stage_tail, 0); }
static void pull(aout *a, uint8_t *dst, uint64_t n) { pull_pcm_ex(a, dst, n, 0, 0); }

// The unit's channel count for this output and route. A six-channel output (front-left front-right center LFE back-left back-right) goes as six
// when the route offers six (dm_audio_output_channels: HDMI or a multichannel interface, or the iOS session on such a route), otherwise as stereo, downmixed in pull_device.
// Every other output goes as the guest writes it
static int unit_channels(const aout *a, int route) { return a->sink_pcm || a->ch == 6 ? route : a->ch; }
// A six-channel output on a stereo unit is downmixed with the audio renderer's default Q15 coefficients (hle_audren.c): Core Audio's own 6 → 2 mapping keeps only
// the front pair, so the center and the back channels would be silent. The queue takes the guest channels in blocks through a stack buffer (no allocation in the real-time callback)
// Gather ch channels starting at offset off from each 8-channel sink frame into out.
// On AArch64, stereo gather (ch == 2, off == 6 or 0) deinterleaves 4 frames per iteration via vld4q_u32.
_Static_assert(DM_AUDIO_SINK_CHANNELS == 8, "vld4q_u32 stereo gather assumes 8 sink channels");
static void dm_audio_sink_gather_s16(int16_t *out, const int16_t *scratch, unsigned n, int ch, int off) {
    unsigned i = 0;
#if defined(__aarch64__)
    if (ch == 2 && (off == 6 || off == 0) && (((uintptr_t)scratch & 3u) == 0) && (((uintptr_t)out & 3u) == 0)) {
        if (off == 6) {
            for (; i + 16 <= n; i += 16, out += 32) {
                uint32x4x4_t q0 = vld4q_u32((const uint32_t *)(const void *)(scratch + (i + 0)  * DM_AUDIO_SINK_CHANNELS));
                uint32x4x4_t q1 = vld4q_u32((const uint32_t *)(const void *)(scratch + (i + 4)  * DM_AUDIO_SINK_CHANNELS));
                uint32x4x4_t q2 = vld4q_u32((const uint32_t *)(const void *)(scratch + (i + 8)  * DM_AUDIO_SINK_CHANNELS));
                uint32x4x4_t q3 = vld4q_u32((const uint32_t *)(const void *)(scratch + (i + 12) * DM_AUDIO_SINK_CHANNELS));
                vst1q_u32((uint32_t *)(void *)(out + 0),  q0.val[3]);
                vst1q_u32((uint32_t *)(void *)(out + 8),  q1.val[3]);
                vst1q_u32((uint32_t *)(void *)(out + 16), q2.val[3]);
                vst1q_u32((uint32_t *)(void *)(out + 24), q3.val[3]);
            }
            for (; i + 4 <= n; i += 4, out += 8) {
                uint32x4x4_t q = vld4q_u32((const uint32_t *)(const void *)(scratch + i * DM_AUDIO_SINK_CHANNELS));
                vst1q_u32((uint32_t *)(void *)out, q.val[3]);
            }
        } else {
            for (; i + 16 <= n; i += 16, out += 32) {
                uint32x4x4_t q0 = vld4q_u32((const uint32_t *)(const void *)(scratch + (i + 0)  * DM_AUDIO_SINK_CHANNELS));
                uint32x4x4_t q1 = vld4q_u32((const uint32_t *)(const void *)(scratch + (i + 4)  * DM_AUDIO_SINK_CHANNELS));
                uint32x4x4_t q2 = vld4q_u32((const uint32_t *)(const void *)(scratch + (i + 8)  * DM_AUDIO_SINK_CHANNELS));
                uint32x4x4_t q3 = vld4q_u32((const uint32_t *)(const void *)(scratch + (i + 12) * DM_AUDIO_SINK_CHANNELS));
                vst1q_u32((uint32_t *)(void *)(out + 0),  q0.val[0]);
                vst1q_u32((uint32_t *)(void *)(out + 8),  q1.val[0]);
                vst1q_u32((uint32_t *)(void *)(out + 16), q2.val[0]);
                vst1q_u32((uint32_t *)(void *)(out + 24), q3.val[0]);
            }
            for (; i + 4 <= n; i += 4, out += 8) {
                uint32x4x4_t q = vld4q_u32((const uint32_t *)(const void *)(scratch + i * DM_AUDIO_SINK_CHANNELS));
                vst1q_u32((uint32_t *)(void *)out, q.val[0]);
            }
        }
    }
#endif
    for (; i < n; i++) {
        const int16_t *src = scratch + i * DM_AUDIO_SINK_CHANNELS + off;
        for (int j = 0; j < ch; j++) *out++ = src[j];
    }
}

static inline int audio_under_recent_check(aout *a, uint64_t ct) {
    uint64_t until = atomic_load_explicit(&a->under_bypass_until_ns, memory_order_relaxed);
    if (until && ct < until) return 1;
    uint64_t ul = atomic_load_explicit(&a->under_last_ns, memory_order_relaxed);
    if (ul && ct >= ul && ct - ul < 2000000000ull && a->rt_load_ema_pm >= 550u) {
        atomic_store_explicit(&a->under_bypass_until_ns, ct + 2000000000ull, memory_order_relaxed);
        return 1;
    }
    return 0;
}

static void pull_device(aout *a, uint8_t *dst, uint64_t bytes) {
    int (*sp_render)(dm_spatial_ctx *, int16_t *, const int16_t *, int, unsigned, int) = dm_spatial_render_s16;
    int under_recent = 0;
    if (a->spatial && sp_render) {
        uint64_t ct = atomic_load_explicit(&a->cb_t, memory_order_relaxed);
        under_recent = audio_under_recent_check(a, ct);
    }
    if (a->sink_pcm) {
        enum { BLOCK = 128 };
        _Alignas(16) int16_t scratch[BLOCK * DM_AUDIO_SINK_CHANNELS];
        int16_t *out = (int16_t *)dst;
        int ch = a->dev_ch;
        int off = (ch == 6) ? 0 : 6;
        uint64_t frames = bytes / (sizeof *out * (unsigned)ch);
        while (frames) {
            unsigned n = frames < BLOCK ? (unsigned)frames : BLOCK;
            pull(a, (uint8_t *)scratch, (uint64_t)n * sizeof scratch[0] * DM_AUDIO_SINK_CHANNELS);
            if (ch == 2 && a->spatial && sp_render) sp_render(a->spatial, out, scratch, DM_AUDIO_SINK_CHANNELS, n, under_recent);
            else dm_audio_sink_gather_s16(out, scratch, n, ch, off);
            out += (size_t)n * (unsigned)ch;
            frames -= n;
        }
        return;
    }
    // Even a nominal 5 ms device callback can leave a short tail of a guest block (a 320-frame block against 240-frame callbacks).
    // Copy it before returning the descriptor so the producer can refill during the next callback.
    if (a->ch != 6 || a->dev_ch == 6) {
        pull_pcm(a, dst, bytes, a->allow_early_release);
        return;
    }
    enum { BLOCK = 128 };
    _Alignas(16) int16_t scratch[BLOCK * 6];
    int16_t *out = (int16_t *)dst;
    uint64_t frames = bytes / (2 * sizeof *out);
    while (frames) {
        uint64_t n = frames < BLOCK ? frames : BLOCK;
        pull_pcm(a, (uint8_t *)scratch, n * 6 * sizeof *scratch, a->allow_early_release && n == frames);
        if (a->spatial && sp_render) sp_render(a->spatial, out, scratch, 6, (unsigned)n, under_recent);
        else dm_audio_downmix_6to2_s16(out, scratch, n);
        out += 2 * n;
        frames -= n;
    }
}

DM_LINE(_Atomic uint64_t, g_render_calls, 0);   // Cumulative sound card callbacks (lifecycle verification: must keep growing after resume)
#define g_render_calls (g_render_calls_line_.g_render_calls)
#ifdef NX_GOV_AUDIO_RT_TELEM
// Packed (ts_ms32 << 32) | (surr << 16) | (sp_tier << 8) | load_q8 so concurrent 2-ch callbacks within 50 ms
// do not clobber an active 6-ch spatial stream's Bowser RT telemetry.
DM_LINE(_Atomic uint64_t, g_au_spatial_rt, 0);
#define g_au_spatial_rt (g_au_spatial_rt_line_.g_au_spatial_rt)
#endif
uint64_t dm_audio_render_calls(void) { return atomic_load_explicit(&g_render_calls, memory_order_relaxed); }
static unsigned queued_pcm_blocks(const aout *a) {
    // The consumer acquired a tail at least this far before publishing the playback head.
    uint32_t played = atomic_load_explicit(&a->q_played, memory_order_acquire);
    return atomic_load_explicit(&a->q_tail, memory_order_acquire) - played;
}
static OSStatus au_render(void *ctx, AudioUnitRenderActionFlags *f, const AudioTimeStamp *ts, UInt32 bus, UInt32 frames, AudioBufferList *bl) {
    (void)f; (void)ts; (void)bus;
    aout *a = ctx;
    uint64_t cb_t0 = now_ns();
    if (frames > 480u && frames <= 4096u) {
        uint32_t cur = atomic_load_explicit(&g_io_frames, memory_order_relaxed);
        while (frames > cur && !atomic_compare_exchange_weak_explicit(&g_io_frames, &cur, frames, memory_order_relaxed, memory_order_relaxed)) {}
    }
    atomic_fetch_add_explicit(&g_render_calls, 1, memory_order_relaxed);
    atomic_store_explicit(&a->cb_t, cb_t0, memory_order_relaxed); atomic_fetch_add_explicit(&a->cb_n, 1, memory_order_release);
    {
        // At each 2000-callback checkpoint publish a snapshot for the watchdog: LOG takes a stdio lock and must never run here or in the release-event notifier.
        // A busy logger leaves its mailbox full; keep accumulating then, rather than waiting, overwriting its snapshot or losing counts.
        uint32_t qd = queued_pcm_blocks(a);
        if (!a->st_calls || frames < a->st_fmin) a->st_fmin = frames; if (frames > a->st_fmax) a->st_fmax = frames; a->st_qsum += qd;
        a->st_count++;
        if (++a->st_calls % 2000 == 0 && !atomic_load_explicit(&a->st_pending, memory_order_acquire)) {
            uint64_t un = atomic_load(&a->under_n), ubb = atomic_load(&a->under_b);
            a->st_report = (audio_stats){a->st_calls, a->st_count, a->st_qsum, un - a->st_u0, ubb - a->st_ub0, a->st_fmin, a->st_fmax};
            atomic_store_explicit(&a->st_pending, 1, memory_order_release);
            a->st_fmin = ~0u; a->st_fmax = 0; a->st_qsum = a->st_count = 0; a->st_u0 = un; a->st_ub0 = ubb;
        } }
    // in_render brackets the hold check and the pull (a store and a load, both seq_cst, against hold_quiesce's): either the holder sees this callback in flight and waits, or this callback sees the hold
    atomic_store_explicit(&a->in_render, 1, memory_order_seq_cst);
    int held = atomic_load_explicit(&a->hold_device, memory_order_seq_cst);
    int has_spatial = !held && !a->mute && (a->spatial != NULL);
    uint32_t ch = a->ch;
    if (held) {
        memset(bl->mBuffers[0].mData, 0, bl->mBuffers[0].mDataByteSize);
    } else if (a->mute) {
        uint64_t dev_bytes = bl->mBuffers[0].mDataByteSize;
        uint64_t drain_bytes = dev_bytes;
        if (a->sink_pcm && a->dev_ch > 0) {
            drain_bytes = (dev_bytes / (sizeof(int16_t) * (unsigned)a->dev_ch)) * sizeof(int16_t) * DM_AUDIO_SINK_CHANNELS;
        } else if (a->ch == 6 && a->dev_ch != 6) {
            drain_bytes = (dev_bytes / (sizeof(int16_t) * 2u)) * sizeof(int16_t) * 6u;
        }
        pull_pcm_ex(a, NULL, drain_bytes, a->sink_pcm ? 0 : a->allow_early_release, 1);
        memset(bl->mBuffers[0].mData, 0, dev_bytes);
    } else {
        pull_device(a, bl->mBuffers[0].mData, bl->mBuffers[0].mDataByteSize);
        if (bl->mBuffers[0].mData != NULL && a->dev_ch > 0) {
            uint32_t tap_frames = (uint32_t)(bl->mBuffers[0].mDataByteSize / (sizeof(int16_t) * (unsigned)a->dev_ch));
            if (tap_frames > 0) {
                dm_replay_clip_tap_audio((const int16_t *)bl->mBuffers[0].mData, tap_frames, (uint32_t)a->dev_ch);
                dm_stream_tap_audio((const int16_t *)bl->mBuffers[0].mData, tap_frames, (uint32_t)a->dev_ch);
            }
            if (dm_stream_mute_local()) {
                memset(bl->mBuffers[0].mData, 0, bl->mBuffers[0].mDataByteSize);
            }
        }
    }
    atomic_store_explicit(&a->in_render, 0, memory_order_release);
    if (!held) {
        uint64_t cb_t1 = now_ns();
        uint64_t cb_dt = cb_t1 >= cb_t0 ? (cb_t1 - cb_t0) : 0ull;
        uint64_t period_ns = frames ? ((uint64_t)frames * 1000000000ull) / (uint64_t)RATE : 5000000ull;
        uint32_t load_pm = period_ns ? (uint32_t)((cb_dt * 1000ull) / period_ns) : 0u;
        if (load_pm > 1000u) load_pm = 1000u;
        uint32_t ema = (a->rt_load_ema_pm * 7u + load_pm + 4u) >> 3;
        a->rt_load_ema_pm = ema;
#ifdef NX_GOV_AUDIO_RT_TELEM
        uint32_t load_q8 = (ema * 255u + 500u) / 1000u;
        if (load_q8 > 255u) load_q8 = 255u;
        uint32_t sp_tier = (uint32_t)NX_GOV_SPATIAL_BYPASS_2C;
        int surr_active = 0;
        uint32_t now_ms32 = (uint32_t)(cb_t1 / 1000000ull);
        if (now_ms32 == 0u) now_ms32 = 1u;
        if (has_spatial) {
            int under_rec = audio_under_recent_check(a, cb_t1);
            int (*sp_pwr_fn)(void) = dm_spatial_power_hold_now;
            int low_pwr = (sp_pwr_fn && sp_pwr_fn() > 0) ? 1 : 0;
            sp_tier = (uint32_t)dm_gov_spatial_audio_tier_rt(dm_thermal_fast(), low_pwr, under_rec, (uint8_t)load_q8);
            surr_active = (sp_tier != (uint32_t)NX_GOV_SPATIAL_BYPASS_2C && ch >= 6) ? 1 : 0;
            uint64_t packed = ((uint64_t)now_ms32 << 32) | ((uint64_t)(surr_active ? 1u : 0u) << 16)
                            | ((uint64_t)(sp_tier & 0xFFu) << 8) | (uint64_t)(load_q8 & 0xFFu);
            atomic_store_explicit(&g_au_spatial_rt, packed, memory_order_relaxed);
        } else {
            uint64_t prev_sp = atomic_load_explicit(&g_au_spatial_rt, memory_order_relaxed);
            uint32_t sp_ms32 = (uint32_t)(prev_sp >> 32);
            int32_t dt_ms = (int32_t)(now_ms32 - sp_ms32);
            if (sp_ms32 != 0u && dt_ms >= -50 && dt_ms <= 50) {
                sp_tier = (uint32_t)((prev_sp >> 8) & 0xFFu);
                surr_active = (int)((prev_sp >> 16) & 1u);
                uint32_t sp_load = (uint32_t)(prev_sp & 0xFFu);
                if (sp_load > load_q8) load_q8 = sp_load;
            }
        }
        dm_gov_note_audio_rt_telemetry((uint8_t)load_q8, (uint8_t)sp_tier, surr_active);
#endif
    }
    return noErr;
}
// Hold the device (its callbacks output silence) and wait out a callback that read the hold before it was set: after this no device pull runs, so another consumer (the silent sink, Stop's
// au_release_pending) may take the queue. A route restart lets the device pull from its first callback, with no handoff, so a start that a Stop or suspend cancels can call back meanwhile
static void hold_quiesce(aout *a) {
    atomic_store_explicit(&a->hold_device, 1, memory_order_seq_cst);
    while (atomic_load_explicit(&a->in_render, memory_order_seq_cst)) sched_yield();
}
// A channel-count check off the calling thread (dm_audio_route_changed): once for a burst of requests, since the flag is cleared before the check reads the route
static _Atomic int g_route_queued;
static void route_check(void *unused) { (void)unused; atomic_store(&g_route_queued, 0); dm_audio_route_changed(); }
static void route_check_queue(void) { if (!atomic_exchange(&g_route_queued, 1)) dispatch_async_f(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), NULL, route_check); }
#if !TARGET_OS_IPHONE
// Mac DefaultOutput's default 512 device frames can exceed the PCM a game has queued, producing zero-filled gaps.
// Request about 5 ms of device frames (DM_AUDIO_IO_MS another duration, audio_io.h), as front_ios.m asks of the iOS audio session; reapply on device or output-rate changes within the supported range.
// DM_DBG_AU_FRAMES=N asks N frames instead (1024 = the iOS default, which reproduces the crackling)
// Returns the device the unit plays on (kAudioObjectUnknown when it has none)
static AudioDeviceID au_buffer(AudioUnit au, const char *why) {
    AudioDeviceID device = kAudioObjectUnknown; UInt32 sz = sizeof device;
    if (AudioUnitGetProperty(au, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &device, &sz) || device == kAudioObjectUnknown) return kAudioObjectUnknown;
    AudioStreamBasicDescription df; sz = sizeof df;
    OSStatus st = AudioUnitGetProperty(au, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 0, &df, &sz);
    if (st || !(df.mSampleRate > 0)) { LOG("[RED] audio device buffer: cannot read the output sample rate (status %d)", (int)st); return device; }
    const char *e = getenv("DM_DBG_AU_FRAMES"); int ms = dm_audio_io_effective_ms();   // DM_AUDIO_IO_MS or adaptive 5/10 ms (audio_io.h)
    UInt32 fr = e ? (UInt32)atoi(e) : (UInt32)(df.mSampleRate * ms / 1000 + 0.5);
    AudioValueRange range; sz = sizeof range;
    if (!e && !AudioUnitGetProperty(au, kAudioDevicePropertyBufferFrameSizeRange, kAudioUnitScope_Global, 0, &range, &sz)) {
        if (fr < range.mMinimum) fr = (UInt32)range.mMinimum;
        if (fr > range.mMaximum) fr = (UInt32)range.mMaximum;
    }
    // Changing the buffer can itself notify the stream-format listener. Do not write an unchanged value again.
    UInt32 actual = 0; sz = sizeof actual;
    st = AudioUnitGetProperty(au, kAudioDevicePropertyBufferFrameSize, kAudioUnitScope_Global, 0, &actual, &sz);
    if (st || actual != fr) st = AudioUnitSetProperty(au, kAudioDevicePropertyBufferFrameSize, kAudioUnitScope_Global, 0, &fr, sizeof fr);
    if (!st) { sz = sizeof actual; st = AudioUnitGetProperty(au, kAudioDevicePropertyBufferFrameSize, kAudioUnitScope_Global, 0, &actual, &sz); }
    LOG("%saudio device buffer: %u frames at %.0f Hz%s (requested %u, status %d)", st ? "[RED] " : "", actual, df.mSampleRate, why ? why : "", fr, (int)st);
    if (!st && !e) dm_audio_io_granted(actual / df.mSampleRate);
    return device;
}
static void route_post(AudioUnit au, uint32_t dev, int changed, const char *why);
// The DefaultOutput unit follows the system's default output device by itself and notifies CurrentDevice: that is the Mac's route change (route_post; the worker drops a notification for the device
// the output already plays on, and restarts a unit that plays on only if it stops calling back: ROUTE_PROBE_MS). Runs on a Core Audio notification thread: nothing here stops or starts the unit
static void au_device_changed(void *ctx, AudioUnit au, AudioUnitPropertyID id, AudioUnitScope scope, AudioUnitElement el) {
    (void)ctx;
    int device = id == kAudioOutputUnitProperty_CurrentDevice && scope == kAudioUnitScope_Global;
    if (el != 0 || !(device || (id == kAudioUnitProperty_StreamFormat && scope == kAudioUnitScope_Output))) return;
    AudioDeviceID dev = au_buffer(au, ", after output changed");
    if (device && dev != kAudioObjectUnknown) route_post(au, dev, 1, NULL);
    // The route may now take another channel count (the default output moved between HDMI and the speakers, or the device's format changed in Audio MIDI Setup).
    // The check replaces units, which must not happen inside a unit's own notification: it runs on a queue, once for a burst of notifications
    route_check_queue();
}
#endif
static void au_dispose(AudioUnit au) {
#if !TARGET_OS_IPHONE
    // Disposal clears CurrentDevice and notifies listeners. Remove them before the unit tears down its device.
    AudioUnitRemovePropertyListenerWithUserData(au, kAudioOutputUnitProperty_CurrentDevice, au_device_changed, NULL);
    AudioUnitRemovePropertyListenerWithUserData(au, kAudioUnitProperty_StreamFormat, au_device_changed, NULL);
#endif
    AudioUnitUninitialize(au); AudioComponentInstanceDispose(au);
}
#if !TARGET_OS_IPHONE
// The Mac's output device. DM_AUDIO_DEVICE=<part of a device name> plays on that device instead of the system default output (a virtual device such as BlackHole 16ch
// for tests); the unit then stays on it. Returns kAudioObjectUnknown when the variable is unset or matches nothing (the default output stands)
static AudioDeviceID env_out_device(void) {
    const char *want = getenv("DM_AUDIO_DEVICE");
    if (!want || !*want) return kAudioObjectUnknown;
    AudioObjectPropertyAddress pa = {kAudioHardwarePropertyDevices, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    UInt32 sz = 0; AudioDeviceID found = kAudioObjectUnknown;
    if (AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &pa, 0, NULL, &sz) || !sz) return kAudioObjectUnknown;
    AudioDeviceID *ids = malloc(sz);
    if (!ids || AudioObjectGetPropertyData(kAudioObjectSystemObject, &pa, 0, NULL, &sz, ids)) { free(ids); return kAudioObjectUnknown; }
    for (UInt32 i = 0; i < sz / sizeof *ids && found == kAudioObjectUnknown; i++) {
        AudioObjectPropertyAddress na = {kAudioObjectPropertyName, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
        CFStringRef name = NULL; UInt32 nsz = sizeof(CFStringRef); char buf[256] = {0};
        if (!AudioObjectGetPropertyData(ids[i], &na, 0, NULL, &nsz, &name) && name) {
            if (CFStringGetCString(name, buf, sizeof buf, kCFStringEncodingUTF8) && strstr(buf, want)) found = ids[i];
            CFRelease(name);
        }
    }
    free(ids);
    static _Atomic int told;   // once: the route is read at every open, route check and resume
    if (found == kAudioObjectUnknown && !atomic_exchange(&told, 1)) LOG("[RED] audio: DM_AUDIO_DEVICE=\"%s\" names no output device: the default output plays", want);
    return found;
}
static AudioDeviceID out_device(void) {
    AudioDeviceID d = env_out_device();
    if (d != kAudioObjectUnknown) return d;
    AudioObjectPropertyAddress pa = {kAudioHardwarePropertyDefaultOutputDevice, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    UInt32 sz = sizeof d; d = kAudioObjectUnknown;
    AudioObjectGetPropertyData(kAudioObjectSystemObject, &pa, 0, NULL, &sz, &d);
    return d;
}
// The device's output channels as its current stream format has them (HDMI: what the chosen format of the output's Audio MIDI Setup says), 0 when unknown
static int device_out_channels(AudioDeviceID d, char *name, size_t namesz) {
    if (name) name[0] = 0;
    if (d == kAudioObjectUnknown) return 0;
    AudioObjectPropertyAddress na = {kAudioObjectPropertyName, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    CFStringRef cn = NULL; UInt32 nsz = sizeof(CFStringRef);
    if (name && !AudioObjectGetPropertyData(d, &na, 0, NULL, &nsz, &cn) && cn) { CFStringGetCString(cn, name, namesz, kCFStringEncodingUTF8); CFRelease(cn); }
    AudioObjectPropertyAddress pa = {kAudioDevicePropertyStreamFormat, kAudioObjectPropertyScopeOutput, kAudioObjectPropertyElementMain};
    AudioStreamBasicDescription f; UInt32 sz = sizeof f;
    if (AudioObjectGetPropertyData(d, &pa, 0, NULL, &sz, &f)) return 0;
    return (int)f.mChannelsPerFrame;
}
#endif
// The route cache is updated by opens, resume and device listeners, including when no AudioUnit is open.
// HLE entries already run on the host stack; a separate thread just to read Core Audio is unnecessary.
static _Atomic int g_route;
DM_LINE(_Atomic int, g_hw_route, 0);
#define g_hw_route (g_hw_route_line_.g_hw_route)
DM_LINE(_Atomic int, g_port_kind, DM_SP_PORT_UNKNOWN);
#define g_port_kind (g_port_kind_line_.g_port_kind)
static int dm_audio_hw_channels(void) {
    int r = atomic_load_explicit(&g_hw_route, memory_order_relaxed);
    return r ? r : 2;
}
static pthread_mutex_t g_route_mu = PTHREAD_MUTEX_INITIALIZER;
static void route_notify(void *unused) { (void)unused; dm_audio_device_changed(); }
#if !TARGET_OS_IPHONE
static AudioDeviceID g_route_device;
static OSStatus route_device_changed(AudioObjectID id, UInt32 n, const AudioObjectPropertyAddress *pa, void *ctx) {
    (void)id; (void)n; (void)pa; (void)ctx; route_check_queue(); return noErr;
}
static void route_listen(void) {
    AudioObjectPropertyAddress pa = {kAudioHardwarePropertyDefaultOutputDevice, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    OSStatus st = AudioObjectAddPropertyListener(kAudioObjectSystemObject, &pa, route_device_changed, NULL);
    if (st) LOG("[RED] audio: cannot listen for the default output device (status %d)", (int)st);
}
#endif
int dm_audio_output_channels(void) {
    pthread_mutex_lock(&g_route_mu);
    int device_changed = 0;
    int (*want6_fn)(int) = dm_spatial_want_6ch;
#if TARGET_OS_IPHONE
    int hw_ch = dm_ios_output_channels() >= 6 ? 6 : 2;
    int (*ios_port_fn)(void) = dm_spatial_ios_port_now;
    int port = hw_ch == 6 ? DM_SP_PORT_MULTICHANNEL : (ios_port_fn ? ios_port_fn() : DM_SP_PORT_UNKNOWN);
    int want_sp = (hw_ch == 2 && want6_fn) ? want6_fn(port) : 0;
    int ch = (hw_ch == 6 || want_sp) ? 6 : 2;
#else
    static pthread_once_t listener = PTHREAD_ONCE_INIT; pthread_once(&listener, route_listen);
    AudioDeviceID device = out_device();
    AudioObjectPropertyAddress pa = {kAudioDevicePropertyStreamFormat, kAudioObjectPropertyScopeOutput, kAudioObjectPropertyElementMain};
    if (device != g_route_device) {
        if (g_route_device) AudioObjectRemovePropertyListener(g_route_device, &pa, route_device_changed, NULL);
        if (device) {
            OSStatus st = AudioObjectAddPropertyListener(device, &pa, route_device_changed, NULL);
            if (st) LOG("[RED] audio: cannot listen for output channels (status %d)", (int)st);
        }
        device_changed = g_route_device != 0; g_route_device = device;
    }
    char name[256]; int n = device_out_channels(device, name, sizeof name);
    int hw_ch = n >= 6 ? 6 : 2;
    int (*mac_port_fn)(uint32_t, int) = dm_spatial_mac_port_kind;
    int port = hw_ch == 6 ? DM_SP_PORT_MULTICHANNEL : (mac_port_fn ? mac_port_fn((uint32_t)device, n) : DM_SP_PORT_UNKNOWN);
    int want_sp = (hw_ch == 2 && want6_fn) ? want6_fn(port) : 0;
    int ch = (hw_ch == 6 || want_sp) ? 6 : 2;
#endif
    atomic_store_explicit(&g_hw_route, hw_ch, memory_order_relaxed);
    atomic_store_explicit(&g_port_kind, port, memory_order_relaxed);
    int old = atomic_exchange(&g_route, ch);
#if !TARGET_OS_IPHONE
    if (ch != old || device_changed) LOG("audio output route: \"%s\" has %d channels, the host plays %s", name, n, ch == 6 ? (want_sp ? "six (5.1 Spatial Audio)" : "six (5.1)") : "stereo");
#endif
    // Signaling a kernel event takes the guest scheduler lock. Do it off the AudioUnit/registry locks,
    // after the cache is published, so a woken game reads the new count without a lock-order cycle.
    if (old && (old != ch || device_changed)) dispatch_async_f(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), NULL, route_notify);
    pthread_mutex_unlock(&g_route_mu);
    return ch;
}
int dm_audio_route(void) {
    int r = atomic_load(&g_route);
    return r ? r : dm_audio_output_channels();
}
// The six channels in the order the guest writes them (front-left front-right center LFE back-left back-right), which is the Core Audio layout MPEG_5_1_A
static OSStatus au_set_layout6(AudioUnit au) {
    AudioChannelLayout l = {.mChannelLayoutTag = kAudioChannelLayoutTag_MPEG_5_1_A};
    return AudioUnitSetProperty(au, kAudioUnitProperty_AudioChannelLayout, kAudioUnitScope_Input, 0, &l, sizeof l);
}
static OSStatus au_create(aout *a, int route) {   // route: dm_audio_output_channels, read by the caller
    AudioComponentDescription d = {.componentType = kAudioUnitType_Output,
#if TARGET_OS_IPHONE
                                   .componentSubType = kAudioUnitSubType_RemoteIO,
#else
                                   .componentSubType = kAudioUnitSubType_DefaultOutput,
#endif
                                   .componentManufacturer = kAudioUnitManufacturer_Apple};
    AudioComponent c = AudioComponentFindNext(NULL, &d);
    a->au = NULL; if (!c || AudioComponentInstanceNew(c, &a->au)) { a->au = NULL; return -1; }
    a->dev_ch = unit_channels(a, route);
    unsigned ch = (unsigned)a->dev_ch;
    AudioStreamBasicDescription f = {.mSampleRate = RATE, .mFormatID = kAudioFormatLinearPCM,
                                     .mFormatFlags = kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
                                     .mBytesPerPacket = 2u * ch, .mFramesPerPacket = 1, .mBytesPerFrame = 2u * ch,
                                     .mChannelsPerFrame = ch, .mBitsPerChannel = 16};
    AURenderCallbackStruct cb = {au_render, a};
#if !TARGET_OS_IPHONE
    AudioDeviceID pinned = env_out_device();
    if (pinned != kAudioObjectUnknown) {
        OSStatus st = AudioUnitSetProperty(a->au, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &pinned, sizeof pinned);
        if (st) LOG("[RED] audio: cannot use the DM_AUDIO_DEVICE output (status %d): the default output plays", (int)st);
    }
    const AudioUnitPropertyID props[] = {kAudioOutputUnitProperty_CurrentDevice, kAudioUnitProperty_StreamFormat};
    for (unsigned i = 0; i < sizeof props / sizeof *props; i++) {
        OSStatus st = AudioUnitAddPropertyListener(a->au, props[i], au_device_changed, NULL);
        if (st) LOG("[RED] audio: cannot listen for output property %u (status %d)", (unsigned)props[i], (int)st);
    }
    a->dev = au_buffer(a->au, NULL);
#endif
    OSStatus st = AudioUnitSetProperty(a->au, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &f, sizeof f);
    if (!st && ch == 6) {
        OSStatus ls = au_set_layout6(a->au);   // the unit maps the six onto the device's own speaker layout; a failure leaves its default mapping
        if (ls) LOG("audio #%d: no 5.1 channel layout on the AudioUnit (status %d): its default mapping stands", a->id, (int)ls);
    }
    if (!st) st = AudioUnitSetProperty(a->au, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &cb, sizeof cb);
    if (!st) st = AudioUnitInitialize(a->au);
    if (!st) {
        void (*sp_sync)(dm_spatial_ctx **, int, int, double) = dm_spatial_sync;
        if (sp_sync) sp_sync(&a->spatial, atomic_load_explicit(&g_port_kind, memory_order_relaxed), a->sink_pcm || a->ch == 6, RATE);
    }
    if (st) { au_dispose(a->au); a->au = NULL; }
    return st;
}
// OpenAudioOut runs on the game's thread, and creating the AudioUnit takes about 24 KB of stack (measured on the Mac: component lookup, instance, Initialize), more than some game threads have
// left (Super Mario 3D World's save thread has 8 KB in all; Pokémon: Let's Go overflowed here at startup, PR #36). So it runs on a host thread, once per AudioOut (it predates the big-stack entry, which Start / Stop / Close use)
static void *au_create_th(void *a) { (void)dm_audio_output_channels(); return (void *)(intptr_t)au_create(a, dm_audio_hw_channels()); }
static void au_open(aout *a) {
    pthread_t t; void *r = NULL;
    if (pthread_create(&t, NULL, au_create_th, a) || dm_host_thread_join(t, &r)) die("AudioUnit setup: cannot start its thread");
    OSStatus st = (OSStatus)(intptr_t)r; if (st) die("AudioUnit setup failed (status %d)", (int)st);
}
// Silent sink: consumes in real time at 48 kHz every 5 ms. When more than 100 ms behind (iOS suspended the whole process in the background, SIGSTOP on the Mac), restart the count from now and do not make up the missed time --
// making it up would pull hundreds of times in one go (seconds' worth), releasing all of the game's buffers and logging hundreds of underruns; a suspended console does not play that stretch either
static void *null_sink(void *p) {
    aout *a = p; uint8_t scratch[RATE / 200 * 2 * 8]; dm_host_helper_qos(QOS_CLASS_USER_INTERACTIVE);   // paces the game's audio in real time (the audio renderer's real-time thread waits on its releases)
    int nch = a->ch < 1 ? 1 : a->ch > 8 ? 8 : a->ch;
    uint64_t bytes = (uint64_t)RATE / 200 * 2 * (uint64_t)nch, t = now_ns();
    while (atomic_load_explicit(&a->null_run, memory_order_acquire)) {
        t += 5000000; uint64_t now = now_ns();
        if (t > now) usleep((useconds_t)((t - now) / 1000)); else if (now - t > 100000000) t = now;
        pull(a, scratch, bytes);
        if (!a->mute) {
            uint32_t tap_frames = (uint32_t)(RATE / 200);
            dm_replay_clip_tap_audio((const int16_t *)scratch, tap_frames, (uint32_t)nch);
            dm_stream_tap_audio((const int16_t *)scratch, tap_frames, (uint32_t)nch);
        }
    }
    return NULL;
}
// Backend changes; callers hold g_aos_lock. pull() takes no lock, so joining a sink under it cannot deadlock
static void null_start(aout *a) { hold_quiesce(a); atomic_store_explicit(&a->null_run, 1, memory_order_release); pthread_create(&a->null_th, NULL, null_sink, a); a->backend = BK_NULL; }
static void null_stop(aout *a) { atomic_store_explicit(&a->null_run, 0, memory_order_release); pthread_join(a->null_th, NULL); a->backend = BK_NONE; }
static void au_request_stop(aout *a);
// The device stops consuming here and now: it is held (hold_quiesce: its callbacks output silence, none is still pulling), so the caller may take the queue or start the silent sink at
// once. The AudioUnit itself is stopped by a worker, off g_aos_lock (au_request_stop): no caller waits for Core Audio's stop
static void au_halt(aout *a) {
    if (a->route_t) { hold_quiesce(a); a->route_t = 0; }   // a route restart left the device pulling with no hold: a start this cancels may still call back
    if (a->start_phase == AU_STARTING) a->start_phase = AU_CANCELED;
    if (a->backend == BK_AU || a->start_phase == AU_WAIT_CALLBACK) {
        hold_quiesce(a);
        if (a->backend == BK_AU) a->backend = BK_NONE;
        au_request_stop(a);
    }
    a->stalled = 0; a->retry_ms = 0; a->retry_at = 0;
}
static int real_audio(void) {
    if (dm_stream_mute_local()) return 0;
    const char *e = getenv("DM_AUDIO");
    return e ? atoi(e) != 0 : TARGET_OS_IPHONE;
}
static void au_retry(aout *a, uint64_t now) {
    a->stalled = 1;
    a->retry_ms = a->retry_ms ? (a->retry_ms < 8000 ? a->retry_ms * 2 : 8000) : 1000;
    a->retry_at = now + (uint64_t)a->retry_ms * 1000000;
}
static void au_replace(aout *a, int route) {
    void (*sp_disp)(dm_spatial_ctx **) = dm_spatial_dispose;
    if (sp_disp) sp_disp(&a->spatial);
    au_dispose(a->au);
    OSStatus st = au_create(a, route);
    if (st) LOG("[RED] audio #%d: no AudioUnit after the media services reset or the route change (status %d): this output is silent until the next route change", a->id, (int)st);
    a->unit_lost = st != 0;
    a->reset_pending = 0;
}
typedef struct aout_rel_box {
    dispatch_semaphore_t sem;
    _Atomic int refs;
    _Atomic int waiters;
    _Atomic int closing;
} aout_rel_box;

static void sem_safe_release(dispatch_semaphore_t sem) {
    if (!sem) return;
    // libdispatch traps with SIGTRAP if a semaphore is disposed with count < initial (0 here, e.g. a waiter still blocked).
    // Signaling while threads are woken restores count >= 0 before dispatch_release.
    for (int n = 0; n < 64 && dispatch_semaphore_signal(sem) != 0; n++) {}
    dispatch_release(sem);
}
static void rel_box_wake(aout_rel_box *box) {
    if (!box || !box->sem) return;
    int w = atomic_load_explicit(&box->waiters, memory_order_acquire);
    for (int i = 0; i < w; i++) dispatch_semaphore_signal(box->sem);
    for (int n = 0; n < 64 && dispatch_semaphore_signal(box->sem) != 0; n++) {}
}
static void rel_box_release(aout_rel_box *box) {
    if (!box) return;
    if (atomic_fetch_sub_explicit(&box->refs, 1, memory_order_acq_rel) == 1) {
        sem_safe_release(box->sem);
        free(box);
    }
}
static void aout_free(aout *a) {
    if (!a || atomic_exchange_explicit(&a->freed, 1, memory_order_acq_rel)) return;
    void (*sp_disp)(dm_spatial_ctx **) = dm_spatial_dispose;
    if (sp_disp) sp_disp(&a->spatial);
    AudioUnit au = a->au; a->au = NULL;
    if (au) au_dispose(au);
    dispatch_semaphore_t notify_sem = a->notify_sem; a->notify_sem = NULL;
    aout_rel_box *rel_box = a->rel_box; a->rel_box = NULL;
    dispatch_semaphore_t rel_sem = a->rel_sem; a->rel_sem = NULL;
    if (notify_sem) sem_safe_release(notify_sem);
    if (rel_box) {
        atomic_store_explicit(&rel_box->closing, 1, memory_order_release);
        rel_box_wake(rel_box);
        rel_box_release(rel_box);
    } else if (rel_sem) {
        sem_safe_release(rel_sem);
    }
    pthread_mutex_destroy(&a->m); free(a);
}
static void au_request_start(aout *a);
// A HAL stop can block for seconds as a start can (issue #1030; upstream NXNative 1dae211a9): AudioOutputUnitStop called under g_aos_lock, before the silent sink was started, held
// every other output's Start / Stop / watchdog pass and the game's audio renderer for as long as a USB or HAL device blocked in it (upstream: Nintendo Switch Sports' own 61-frame
// audio watchdog then muted the game for good). The caller has held the device (hold_quiesce) and set AU_STOPPING under the lock; this runs the stop itself with no lock held, on a
// worker or on the start's worker. While AU_STOPPING nothing else touches the unit: no start (au_request_start wants AU_IDLE), no replacement (reset_pending, as for a start in
// flight), no route restart, and Close leaves the unit and the output to this function. When the stop returns, a unit that a reset or a route change asked for is made, and an
// output playing on the silent sink with no retry time pending starts again
static void au_stop_device(void *p) {
    aout *a = p;
    AudioOutputUnitStop(a->au);
    pthread_mutex_lock(&g_aos_lock);
    if (a->closed) {   // unregistered by Close, which no other path reaches: free outside the lock
        pthread_mutex_unlock(&g_aos_lock);
        aout_free(a);
        return;
    }
    a->start_phase = AU_IDLE;
    if (a->reset_pending) { (void)dm_audio_output_channels(); au_replace(a, dm_audio_hw_channels()); }
    if (a->backend == BK_NULL && !a->retry_at) au_request_start(a);
    pthread_mutex_unlock(&g_aos_lock);
}
// Under g_aos_lock, with the device held: the unit's stop goes to a worker
static void au_request_stop(aout *a) {
    if (!a->au || a->start_phase == AU_STOPPING) return;
    a->start_phase = AU_STOPPING;
    dispatch_async_f(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), a, au_stop_device);
}
// A HAL start can block for seconds. Each output keeps consuming on the silent sink while its
// own start is in flight. Stop/suspend cancel it without waiting; Close leaves the unit and the output to this worker.
static void au_start_device(void *p) {
    aout *a = p;
    OSStatus st = AudioOutputUnitStart(a->au);
    pthread_mutex_lock(&g_aos_lock);
    if (a->closed) {   // unregistered by Close, which no other path reaches: stop and free outside the lock
        pthread_mutex_unlock(&g_aos_lock);
        if (!st) AudioOutputUnitStop(a->au);
        aout_free(a);
        return;
    }
    if (a->start_phase == AU_CANCELED) {
        if (!st) {   // the unit did start: stop it on this worker, off the lock (the device is held: the silent sink, or the canceller's au_halt, took the queue)
            a->start_phase = AU_STOPPING;
            pthread_mutex_unlock(&g_aos_lock);
            au_stop_device(a);
            return;
        }
        a->start_phase = AU_IDLE;
        if (a->reset_pending) { (void)dm_audio_output_channels(); au_replace(a, dm_audio_hw_channels()); }
        if (a->backend == BK_NULL && !a->retry_at) au_request_start(a);   // started again meanwhile (Stop then Start, a suspend and resume): no wait for the watchdog's next pass
    } else if (st) {
        if (a->route_t) { a->route_t = 0; null_start(a); }   // a route restart had no silent sink running: it paces the game while the retries run
        if (!a->stalled) LOG("[RED] audio #%d: the AudioUnit did not start (status %d): the silent sink stands in, retrying", a->id, (int)st);
        a->start_phase = AU_IDLE; au_retry(a, now_ns());
    } else {
        a->wd_n = atomic_load_explicit(&a->cb_n, memory_order_relaxed);
        a->start_phase = AU_WAIT_CALLBACK; a->wd_t = now_ns();
        if (a->route_t) a->route_up = a->wd_t - a->route_t;
        pthread_cond_signal(&g_wd_cv);   // out of a 250 ms wait: 50 ms ticks from now on (wd_pass)
    }
    pthread_mutex_unlock(&g_aos_lock);
}
static void au_request_start(aout *a) {   // a stop in flight (AU_STOPPING) starts the output itself when it returns (au_stop_device)
    if (!a->au || g_suspended || a->start_phase != AU_IDLE) return;
    a->start_phase = AU_STARTING;
    dispatch_async_f(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), a, au_start_device);
}
// Watchdog (real output only): an AudioUnit that is started while the app is in focus must keep calling back. iOS stops calling back without telling the AudioUnit when another audio session takes over
// (Siri, an alarm, a call) or the media services reset; the output's buffers were then never released, and a game whose audio thread waits for them (Wwise's poll-only output, FMOD) stayed silent for good.
// After 200 ms without a callback the silent sink takes over (the game's audio keeps its real-time pace) and the AudioUnit is retried after 1, 2, 4, 8 s. A late wake-up of the watchdog itself (the whole process was stopped) only restarts the count.
// The time is read under g_aos_lock: the startup helper stamps wd_t under it too, and a watchdog time read before the lock was older than the stamp of an AudioUnit the return from the background had just
// started (DRAGON QUEST VII Reimagined on an iPhone: "has not called back for 18446744073662 ms", a restart of a running AudioUnit)
// The watchdog wakes every 50 ms while an output is starting, waiting for its first callback, standing on the silent sink or under suspicion, and every 250 ms (WD_HEALTHY_MS; DM_AUDIO_WD_MS sets it, 50 is the old
// fixed tick) while every playing output's device calls back and the others are stopped: about 16 fewer wakeups a second for the whole run of a game whose audio plays. A pass after a 250 ms tick measures from
// the time of the last callback itself (cb_t, which au_render stamps), not from its own time, which can come up to 250 ms after it: a last callback more than 50 ms old, or none since the last pass, only
// suspects a stall and falls back to 50 ms ticks, and the 50 ms passes decide as before, on more than 200 ms without a callback. So a real stall is caught 200-350 ms after its last callback (at most the healthy
// tick plus two 50 ms ticks; with a pass's own time it was up to 550 ms, and the log understated it), and a stop of the whole process (its I/O thread stopped too) is not taken for one: the device calls back
// again within the 50 ms that follow, and a pass more than 150 ms later than its tick only restarts the count
enum { WD_TICK_MS = 50, WD_HEALTHY_MS = 250, WD_STALL_MS = 200 };
static int wd_healthy_ms(void) {   // DM_AUDIO_WD_MS: 50-1000 ms
    const char *e = getenv("DM_AUDIO_WD_MS"); int v = e && *e ? atoi(e) : WD_HEALTHY_MS;
    return v < WD_TICK_MS ? WD_TICK_MS : v > 1000 ? 1000 : v;
}
typedef struct { audio_stats stats; int id, ch; } audio_report;
// Both consumers hold g_aos_lock. A local copy owns every log argument, so a slow log cannot hold up registry changes or retain a closed output.
static int stats_take(aout *a, audio_report *r) {
    if (!atomic_load_explicit(&a->st_pending, memory_order_acquire)) return 0;
    *r = (audio_report){a->st_report, a->id, a->ch};
    atomic_store_explicit(&a->st_pending, 0, memory_order_release);
    return 1;
}
static int audio_stats_on(void) {
    static int v = -1;
    int x = __atomic_load_n(&v, __ATOMIC_RELAXED);
    if (x < 0) {
        const char *e = getenv("DM_AUDIO_STATS");
        x = !(e && (!strcmp(e, "0") || !strcmp(e, "off")));
        __atomic_store_n(&v, x, __ATOMIC_RELAXED);
    }
    return x;
}
static void stats_log(const audio_report *r) {
    if (!audio_stats_on() && !dm_diag_on() && !r->stats.underruns) return;
    const audio_stats *s = &r->stats;
    LOG("audio #%d device callbacks %llu: %u–%u frames each, %.1f blocks queued on average at callback; in these %llu, %llu underruns, %.1f ms zero-padded; "
        "watchdog passes so far (all outputs) %llu on the 50 ms tick, %llu on the healthy one (%llu of them found the last callback over 50 ms old)", r->id,
        (unsigned long long)s->calls, s->fmin, s->fmax, (double)s->qsum / s->count, (unsigned long long)s->count,
        (unsigned long long)s->underruns, s->zero_bytes / (2.0 * r->ch) / (RATE / 1000.0),
        (unsigned long long)atomic_load_explicit(&g_wd_fast, memory_order_relaxed), (unsigned long long)atomic_load_explicit(&g_wd_slow, memory_order_relaxed),
        (unsigned long long)atomic_load_explicit(&g_wd_stale, memory_order_relaxed));
}
static void stats_drain(void) {
    audio_report reports[AOMAX]; int n = 0;
    pthread_mutex_lock(&g_aos_lock);
    for (int i = 0; i < AOMAX; i++) if (g_aos[i] && stats_take(g_aos[i], &reports[n])) n++;
    pthread_mutex_unlock(&g_aos_lock);
    for (int i = 0; i < n; i++) stats_log(&reports[i]);
}
// One pass over the outputs, under g_aos_lock: t is now, gap the time since the last pass, slept_ms the tick that pass slept. Returns whether the next tick may be the healthy one: at least one output's device
// called back since the last pass, and every other output with an AudioUnit is stopped (BK_NONE with no start in flight)
static int wd_pass(uint64_t t, uint64_t gap, int slept_ms) {
    int calling = 0, quiet = 1;
    // A late wake-up of the watchdog itself (the whole process was stopped) only restarts the count: one 150 ms past the tick it slept, the old 200 ms on a 50 ms tick and 400 ms on a 250 ms one. It was four
    // of the tick slept (1000 ms on a 250 ms tick), so a 600 ms stop of the process during one was only a suspicion, the next 50 ms pass compared against a time from before the stop, and the device, whose I/O
    // thread had not yet resumed, was stopped and the silent sink stood in for about a second
    uint64_t late = ((uint64_t)slept_ms + 150) * 1000000;
    for (int i = 0; i < AOMAX; i++) {
        aout *a = g_aos[i]; if (!a || !a->au) continue;
        uint64_t n = atomic_load_explicit(&a->cb_n, memory_order_acquire);
        if (a->start_phase != AU_IDLE || a->stalled) quiet = 0;
        if (a->route_t) {   // restarted for a route change (au_route_restart): the device pulls from its first callback and nothing else consumes the queue meanwhile
            if (n != a->wd_n) {
                a->wd_n = n; a->wd_t = t;
                if (a->start_phase == AU_WAIT_CALLBACK) {   // its start returned and it calls back: the device plays, as after an ordinary handoff
                    LOG("audio #%d: playing on the new route (the AudioUnit restarted %.0f ms after the route change)", a->id, a->route_up / 1e6);
                    a->backend = BK_AU; a->start_phase = AU_IDLE; a->route_t = 0;
                }
            } else if (gap > late) a->wd_t = t;
            else if (t - a->wd_t > WD_STALL_MS * 1000000ull) {   // the fallback: no callback for as long as the watchdog allows a playing device, and the game must not wait longer for its buffers
                LOG("[RED] audio #%d: no device callback %.0f ms after the route change: the silent sink stands in until the AudioUnit calls back", a->id, (t - a->route_t) / 1e6);
                a->route_t = 0; null_start(a);   // the start goes on as an ordinary one: the handoff on its first callback, or a retry after 1 s
            }
            continue;
        }
        if (a->start_phase == AU_WAIT_CALLBACK) {
            if (n != a->wd_n) {
                if (a->backend == BK_NULL) null_stop(a);
                atomic_store_explicit(&a->hold_device, 0, memory_order_release);
                if (a->stalled) LOG("audio #%d: AudioUnit restarted", a->id);
                a->backend = BK_AU; a->start_phase = AU_IDLE; a->stalled = a->retry_ms = 0;
                a->wd_n = n; a->wd_t = t;
            } else if (gap > late) a->wd_t = t;
            else if (t - a->wd_t >= 1000000000ull) {
                if (!a->stalled) LOG("[RED] audio #%d: no device callback after start; continuing on the silent sink", a->id);
                au_retry(a, t); au_request_stop(a);   // held since its silent sink started; the retry comes once the stop has returned and its time is due
            }
            continue;
        }
        if (a->backend == BK_NULL) {
            quiet = 0;
            if (t >= a->retry_at) au_request_start(a);
            continue;
        }
        if (a->backend != BK_AU) continue;
        if (gap <= late && n != a->wd_n && slept_ms > WD_TICK_MS) {   // called back during a healthy tick: from the last callback's own time, which a pass can come up to the tick after
            uint64_t c = atomic_load_explicit(&a->cb_t, memory_order_relaxed);   // cb_n's acquire load above orders it after the stamp of the callback it counted
            a->wd_n = n; a->wd_t = c && c < t ? c : t;
            if (t - a->wd_t > WD_TICK_MS * 1000000ull) { quiet = 0; atomic_fetch_add_explicit(&g_wd_stale, 1, memory_order_relaxed); }   // not in the last 50 ms: a suspicion
            else calling = 1;
        } else if (gap > late || n != a->wd_n) {
            if (n != a->wd_n) calling = 1; else quiet = 0;
            a->wd_n = n; a->wd_t = t;
        } else if (slept_ms > WD_TICK_MS) quiet = 0;   // no callback in a healthy tick: a suspicion, which the next 50 ms tick decides
        else if (t - a->wd_t > WD_STALL_MS * 1000000ull) {
            LOG("[RED] audio #%d: the device has not called back for %.0f ms while playing: the silent sink stands in, retrying the AudioUnit", a->id, (t - a->wd_t) / 1e6);
            a->backend = BK_NONE; null_start(a);   // holds the device first, so the silent sink has the queue before the stop is even asked for
            au_retry(a, t); au_request_stop(a); quiet = 0;
        } else quiet = 0;
    }
    return calling && quiet;
}
static void *au_watchdog(void *p) {
    (void)p;
    dm_host_helper_qos(QOS_CLASS_UTILITY);
    pthread_setname_np("dm audio watchdog");
    uint64_t last = now_ns(), sp_poll_at = 0; int healthy_ms = wd_healthy_ms(), tick = WD_TICK_MS;
#if !TARGET_OS_IPHONE
    int io_ms_was = dm_audio_io_effective_ms();
#endif
    LOG("audio watchdog: a %d ms tick, %d ms while every playing output's device calls back (DM_AUDIO_WD_MS)", WD_TICK_MS, healthy_ms);
    for (;;) {
        pthread_mutex_lock(&g_aos_lock);
        struct timespec rel = {tick / 1000, (long)(tick % 1000) * 1000000};
        pthread_cond_timedwait_relative_np(&g_wd_cv, &g_aos_lock, &rel);   // relative: a change of the wall clock cannot stretch it
        atomic_fetch_add_explicit(tick > WD_TICK_MS ? &g_wd_slow : &g_wd_fast, 1, memory_order_relaxed);
        uint64_t t = now_ns(), gap = t - last; last = t;
        tick = wd_pass(t, gap, tick) ? healthy_ms : WD_TICK_MS;
        pthread_mutex_unlock(&g_aos_lock);
        stats_drain();
        if (!sp_poll_at || t >= sp_poll_at + 1000000000ull) {
            sp_poll_at = t;
            void (*sp_poll)(void) = dm_spatial_power_poll;
            if (sp_poll) sp_poll();
#if !TARGET_OS_IPHONE
            int io_ms_now = dm_audio_io_effective_ms();
            if (io_ms_now != io_ms_was) {
                io_ms_was = io_ms_now;
                pthread_mutex_lock(&g_aos_lock);
                if (!g_suspended) {
                    for (int i = 0; i < AOMAX; i++) {
                        aout *a = g_aos[i];
                        if (a && a->au && a->backend == BK_AU) {
                            (void)au_buffer(a->au, ", adaptive I/O buffer");
                        }
                    }
                }
                pthread_mutex_unlock(&g_aos_lock);
            }
#endif
        }
    }
    return NULL;
}
static void au_watchdog_start(void) { pthread_t t; if (!pthread_create(&t, NULL, au_watchdog, NULL)) pthread_detach(t); }

// AudioOutParameter = { int32 sampleRate; uint16 channelCount; uint16 _r; ... }, 0 = system default (48 kHz / 2 channels)
HLE_FORCE("_ZN2nn5audio27InitializeAudioOutParameterEPNS0_17AudioOutParameterE", "audio output parameter defaults", void, h_au_InitParam, uint8_t *p) { memset(p, 0, 8); }
// AudioOutInfo = { char name[256] }
HLE_FORCE("_ZN2nn5audio13ListAudioOutsEPNS0_12AudioOutInfoEi", "audio output device list; 1 on the host", int, h_au_List, char *info, int n) {
    if (n < 1) return 0;
    memset(info, 0, 256); strcpy(info, "DeviceOut"); return 1;
}
// The front of the guest AudioOut as the SDK's OpenAudioOut fills it from the service's answer: sample rate, channel count, sample format, state (+0 / +4 / +8 / +0xc, the same in SDK 8, 12, 18 and 20;
// its GetAudioOutSampleRate / ChannelCount / SampleFormat are single loads from there); CloseAudioOut sets the state to stopped and leaves the rest. Code outside the SDK reads these fields too:
// middleware that checks the first word before it stops and closes its output skipped the close while the host left it zero, freed the PCM buffers and the host's consumer read freed memory (Luigi's Mansion 3, PR #109)
static void au_info(void *g, int ch, int state) { uint32_t *f = g; f[0] = RATE; f[1] = (uint32_t)ch; f[2] = FMT_PCM16; f[3] = (uint32_t)state; }
static void route_sync(int route);
static Result au_open_at(void *g, void *ev, const char *name, const uint8_t *param, void *lr, int source) {
    static _Atomic int nopen;
    int ch = *(const uint16_t *)(param + 4); int rate = *(const int32_t *)param;
    if (!ch) ch = 2;
    if (ch != 1 && ch != 2 && ch != 6 && !(source == AU_DEVICE_SINK && ch == DM_AUDIO_SINK_CHANNELS)) {
        char sb[64]; LOG("[RED] AudioOut channel count %d: unsupported, the open fails (call site %s)", ch, site(lr, sb, sizeof sb));
        return RES_FAIL;
    }
    if (rate && rate != RATE) {   // audout takes 0 (the default) or 48000 and refuses any other rate with ResultInvalidSampleRate, module 153 description 3 (upstream fa20b6a1afe)
        char sb[64]; LOG("[RED] AudioOut sample rate %d: audout takes 48 kHz only, the open fails with 0x699 (call site %s)", rate, site(lr, sb, sizeof sb));
        return 0x699u;
    }
    aout *a = NULL;
    if (posix_memalign((void **)&a, 128, sizeof *a) != 0 || !a) return RES_FAIL;
    memset(a, 0, sizeof *a);
    const char *mute = getenv("DM_AUDIO_MUTE"); a->mute = mute && atoi(mute);
    audio_mutex_init_pi(&a->m); a->event = ev; a->ch = ch; a->dev_ch = ch;
    a->sink_pcm = source == AU_DEVICE_SINK;
    a->allow_early_release = source == AU_GUEST_AUDIO_OUT;
    atomic_init(&a->state, STATE_STOPPED); atomic_init(&a->vol, 0x3f800000u);
    atomic_init(&a->q_head, 0); atomic_init(&a->q_tail, 0); atomic_init(&a->q_played, 0);
    atomic_init(&a->played_bytes, 0);
    atomic_init(&a->rel_head, 0); atomic_init(&a->rel_tail, 0);
    atomic_init(&a->null_run, 0); atomic_init(&a->notify_run, 0);
    atomic_init(&a->notify_pending, 0); atomic_init(&a->notify_armed, 0);
    atomic_init(&a->st_pending, 0);
    if (ev) {
        a->notify_sem = dispatch_semaphore_create(0);
        if (!a->notify_sem) {
            pthread_mutex_destroy(&a->m); free(a);
            return RES_FAIL;
        }
        atomic_store_explicit(&a->notify_run, 1, memory_order_relaxed);
        if (pthread_create(&a->notify_th, NULL, event_notify, a)) {
            dispatch_release(a->notify_sem);
            pthread_mutex_destroy(&a->m); free(a);
            return RES_FAIL;
        }
        hle_bind_system_event(ev, 1);   // Buffer release event: bind a kernel event on the guest thread (auto-clear), afterwards signaled by the audio thread
    }
    a->id = atomic_fetch_add(&nopen, 1);
    char sb[64]; int use_au = real_audio();
    LOG("audio #%d OpenAudioOut %s channels %d %s%s (call site %s)", a->id, name ? name : "(default)", ch, use_au ? "real output" : "silent sink", ev ? "" : ", no release event (the game polls)", site(lr, sb, sizeof sb));
    // The helper finishes (and is joined) before lifecycle/watchdog readers can find this output.
    // Keep construction outside g_aos_lock: joining the helper can yield the guest core.
    if (use_au) au_open(a);
    objmap_put(g, a);
    pthread_mutex_lock(&g_aos_lock);
    int slot = -1; for (int i = 0; i < AOMAX; i++) if (!g_aos[i]) { slot = i; break; }
    if (slot < 0) die("more than %d AudioOuts open at once", AOMAX);
    g_aos[slot] = a;
    ao_cache_set_locked(g, a);
    if (a->au) route_check_queue();   // a route change while the unit was made found no output to replace (queued: making a unit takes more stack than a game thread may have)
    pthread_mutex_unlock(&g_aos_lock);
    if (use_au) { static pthread_once_t wd = PTHREAD_ONCE_INIT; pthread_once(&wd, au_watchdog_start); }
    au_info(g, ch, STATE_STOPPED);
    return RES_OK;
}
HLE_FORCE("_ZN2nn5audio12OpenAudioOutEPNS0_8AudioOutEPNS_2os11SystemEventEPKcRKNS0_17AudioOutParameterE", "connect to the audout service; host AudioUnit / silent sink",
          Result, h_au_Open, void *g, void *ev, const char *name, const uint8_t *param) { return au_open_at(g, ev, name, param, __builtin_return_address(0), AU_GUEST_AUDIO_OUT); }
// The two default-device overloads (Engage, SDK 12): as OpenAudioOut with the default device name; the overload without an event binds no release event (the game polls GetReleasedAudioOutBuffer)
// SDK 22 dropped the release event from the parameter-carrying overload (Well Dweller calls this one; unbound it reached the SDK's audout session, which fails with 0xe15 and the game aborts)
HLE_FORCE("_ZN2nn5audio12OpenAudioOutEPNS0_8AudioOutEPKcRKNS0_17AudioOutParameterE", "connect to the audout service, no release event (SDK 22 overload)",
          Result, h_au_Open4, void *g, const char *name, const uint8_t *param) { return au_open_at(g, NULL, name, param, __builtin_return_address(0), AU_GUEST_AUDIO_OUT); }
HLE_FORCE("_ZN2nn5audio19OpenDefaultAudioOutEPNS0_8AudioOutEPNS_2os11SystemEventERKNS0_17AudioOutParameterE", "connect to the audout service (default device); same as OpenAudioOut",
          Result, h_au_OpenDef, void *g, void *ev, const uint8_t *param) { return au_open_at(g, ev, NULL, param, __builtin_return_address(0), AU_GUEST_AUDIO_OUT); }
HLE_FORCE("_ZN2nn5audio19OpenDefaultAudioOutEPNS0_8AudioOutERKNS0_17AudioOutParameterE", "connect to the audout service (default device, no event); same as OpenAudioOut",
          Result, h_au_OpenDef0, void *g, const uint8_t *param) { return au_open_at(g, NULL, NULL, param, __builtin_return_address(0), AU_GUEST_AUDIO_OUT); }
static Result au_start_at(void *g, void *lr) {
    aout *a = ao(g);
    dm_replay_clip_init_audio_ring();
    pthread_mutex_lock(&g_aos_lock);
    int was = atomic_exchange_explicit(&a->state, STATE_STARTED, memory_order_acq_rel);
    au_note(a, was == STATE_STARTED ? "Start (already playing)" : g_suspended ? "Start (app in the background: the silent sink takes over for now)" : "Start", lr);
    if (was != STATE_STARTED) {
        null_start(a); au_request_start(a);
    }
    pthread_mutex_unlock(&g_aos_lock);
    return RES_OK;
}
// Start, Stop and Close run on the game's thread and call into Core Audio, which needs far more stack than a game thread may have left; they run on the big host stack (hle_bigstack.c).
// The first AudioOutputUnitStart of the process sets up the Core Audio session (HALC_ProxyIOContext::StartIOProc -> +[AVAudioSession sharedInstance], which connects to the session service over XPC).
// On the guest stack that ran off the stack's bottom with SIGBUS, sp in the guest stack block, in a frame that varies between runs (CFString formatting under NSXPCInterface, the Swift runtime's type
// demangler under CAReporter); Arcade Archives RAINBOW ISLANDS 1.0.2, SDK 19.3.11, M1, macOS 27.2, PR #721. Stop (AudioOutputUnitStop) and Close (disposing the AudioUnit) talk to the same service.
// AudioOutputUnitStart itself now runs on a host worker (au_start_device, issue #1030).
// dm_bigstack_caller gives the game's call site back for the log line
HLE_FORCE_BIG("_ZN2nn5audio13StartAudioOutEPNS0_8AudioOutE", "start playback", Result, h_au_Start, void *g) { return au_start_at(g, dm_bigstack_caller(__builtin_return_address(0))); }
// After the backend stops, return even its partly played buffer. FMOD can wait for these releases before joining its output thread (Pokemon Brilliant Diamond 1.0.0, PR #190).
// The stopped backend excludes the consumer; m excludes append/reclaim. For Stop, buffers appended while already stopped belong to the next Start.
static bool au_release_pending(aout *a) {
    pthread_mutex_lock(&a->m);
    uint32_t qh = atomic_load_explicit(&a->q_head, memory_order_relaxed), qt = atomic_load_explicit(&a->q_tail, memory_order_acquire);
    uint32_t rr = atomic_load_explicit(&a->rel_head, memory_order_acquire), rw = atomic_load_explicit(&a->rel_tail, memory_order_relaxed);
    bool released = qh != qt;
    bool flushed = released || a->staged_pos != a->staged_size;
    while (qh != qt) {
        if (rw - rr >= RELMAX) die("AudioOut released queue overflow while stopping");
        a->rel[rw++ & (RELMAX - 1)] = a->q[qh++ & (QMAX - 1)];
    }
    atomic_store_explicit(&a->q_head, qh, memory_order_release); a->pos = 0;
    a->staged_pos = a->staged_size = 0;
    atomic_store_explicit(&a->q_played, qh, memory_order_release);
    atomic_store_explicit(&a->rel_tail, rw, memory_order_release);
    pthread_mutex_unlock(&a->m);
    if (released) { if (a->event) notify_release(a); if (a->rel_sem) dispatch_semaphore_signal(a->rel_sem); }
    return flushed;
}
static void au_stop_at(void *g, void *lr) {   // lr NULL: the stop inside Close, not logged separately
    aout *a = ao(g);
    pthread_mutex_lock(&g_aos_lock);
    int was = atomic_exchange_explicit(&a->state, STATE_STOPPED, memory_order_acq_rel);
    if (lr) au_note(a, was == STATE_STARTED ? "Stop" : "Stop (already stopped)", lr);
    au_halt(a);
    if (a->backend == BK_NULL) null_stop(a);
    if (was == STATE_STARTED) au_release_pending(a);
    pthread_mutex_unlock(&g_aos_lock);
}
HLE_FORCE_BIG("_ZN2nn5audio12StopAudioOutEPNS0_8AudioOutE", "stop playback", void, h_au_Stop, void *g) { au_stop_at(g, dm_bigstack_caller(__builtin_return_address(0))); }
// audout flushes a started output. Quiesce its consumer before returning descriptors and dropping staged PCM, then resume with the same guest playback state.
HLE_FORCE("_ZN2nn5audio20FlushAudioOutBuffersEPNS0_8AudioOutE", "flush queued audio while playing", bool, h_au_Flush, void *g) {
    aout *a = ao(g);
    pthread_mutex_lock(&g_aos_lock);
    bool flushed = false;
    if (atomic_load_explicit(&a->state, memory_order_acquire) == STATE_STARTED && queued_pcm_blocks(a)) {
        au_halt(a);
        if (a->backend == BK_NULL) null_stop(a);
        flushed = au_release_pending(a);
        null_start(a);
        au_request_start(a);
    }
    pthread_mutex_unlock(&g_aos_lock);
    return flushed;
}
static void au_close(void *g, void *lr) {
    au_note(ao(g), "Close", lr);
    au_stop_at(g, NULL);
    pthread_mutex_lock(&g_aos_lock);
    ao_cache_del_locked(g);
    pthread_mutex_unlock(&g_aos_lock);
    aout *a = objmap_del(g);
    if (!a) return;
    if (a->rel_box) {
        atomic_store_explicit(&a->rel_box->closing, 1, memory_order_release);
        rel_box_wake(a->rel_box);
    }
    if (a->notify_sem) {
        atomic_store_explicit(&a->notify_run, 0, memory_order_release);
        dispatch_semaphore_signal(a->notify_sem);
        pthread_join(a->notify_th, NULL);
    }
    audio_report report;
    pthread_mutex_lock(&g_aos_lock);
    for (int i = 0; i < AOMAX; i++) if (g_aos[i] == a) g_aos[i] = NULL;
    if (atomic_load_explicit(&a->tight_aout, memory_order_relaxed)) {
        int any_tight = 0;
        for (int i = 0; i < AOMAX; i++) {
            if (g_aos[i] && atomic_load_explicit(&g_aos[i]->tight_aout, memory_order_relaxed)) { any_tight = 1; break; }
        }
        if (!any_tight) {
            atomic_store_explicit(&g_io_tight_aout, 0, memory_order_relaxed);
            atomic_store_explicit(&g_io_tight_hits, 0, memory_order_relaxed);
        }
    }
    int have_report = stats_take(a, &report), ch = a->ch;
    // A start or a stop the driver still holds keeps using the unit. Waiting for it here held the game's thread as long as the driver blocked: hand the output to that worker instead
    int in_flight = a->start_phase == AU_CANCELED || a->start_phase == AU_STOPPING;
    a->closed = in_flight; a->reset_pending = 0;
    pthread_mutex_unlock(&g_aos_lock);
    if (have_report) stats_log(&report);
    if (!in_flight) aout_free(a);
    au_info(g, ch, STATE_STOPPED);
}
HLE_FORCE_BIG("_ZN2nn5audio13CloseAudioOutEPNS0_8AudioOutE", "close the audio output", void, h_au_Close, void *g) { au_close(g, dm_bigstack_caller(__builtin_return_address(0))); }
HLE_FORCE("_ZN2nn5audio16GetAudioOutStateEPKNS0_8AudioOutE", "playback state", int, h_au_State, const void *g) { return atomic_load_explicit(&ao(g)->state, memory_order_acquire); }
// Pokémon Legends: Z-A (SDK 19): Wwise's sink wakeup thread (main+0x30faae8) asks after every release event and marks the sink starved at 0; the SDK's own version read the audout session the host never made
HLE_FORCE("_ZN2nn5audio22GetAudioOutBufferCountEPKNS0_8AudioOutE", "buffers appended and not yet played to the end (the one playing included)", unsigned, h_au_BufCount, const void *g) {
    return queued_pcm_blocks(ao(g));
}
// The SDK looks up a service session that does not exist for host-owned outputs. Use the host
// consumer's count, shared by CoreAudio and the silent sink, including staged PCM only as it plays.
HLE_FORCE("_ZN2nn5audio28GetAudioOutPlayedSampleCountEPKNS0_8AudioOutE", "played PCM sample frames", uint64_t, h_au_Played, const void *g) {
    aout *a = ao(g);
    return atomic_load_explicit(&a->played_bytes, memory_order_relaxed) / (sizeof(int16_t) * a->ch);
}
HLE_FORCE("_ZN2nn5audio21GetAudioOutSampleRateEPKNS0_8AudioOutE", "sample rate", int, h_au_Rate, const void *g) { (void)ao(g); return RATE; }
HLE_FORCE("_ZN2nn5audio23GetAudioOutChannelCountEPKNS0_8AudioOutE", "channel count", int, h_au_Ch, const void *g) { return ao(g)->ch; }
HLE_FORCE("_ZN2nn5audio15GetAudioOutNameEPKNS0_8AudioOutE", "device name; the host has only the default device", const char *, h_au_Name, const void *g) { (void)g; return "DeviceOut"; }
HLE_FORCE("_ZN2nn5audio23GetAudioOutSampleFormatEPKNS0_8AudioOutE", "sample format; PCM16 only", int, h_au_Fmt, const void *g) { (void)ao(g); return FMT_PCM16; }
// STEINS;GATE RE:BOOT (SDK 20) sets its movie sound's output volume right after opening it; the SDK's versions call the audout session the host never made (a null read at sdk+0x1f2314)
HLE_FORCE("_ZN2nn5audio17SetAudioOutVolumeEPNS0_8AudioOutEf", "output volume; a gain on the samples the host plays", void, h_au_SetVol, void *g, float v) {
    if (!isfinite(v) || v < 0.f) v = 0.f;
    uint32_t b; memcpy(&b, &v, 4); atomic_store_explicit(&ao(g)->vol, b, memory_order_relaxed);
}
HLE_FORCE("_ZN2nn5audio17GetAudioOutVolumeEPKNS0_8AudioOutE", "output volume", float, h_au_GetVol, const void *g) {
    uint32_t b = atomic_load_explicit(&ao(g)->vol, memory_order_relaxed); float v; memcpy(&v, &b, 4); return v;
}

// The buffer descriptor functions (both SetAudioOutBufferInfo overloads, GetAudioOutBufferDataPointer / BufferSize / DataSize) only fill and read the game's own struct and run in
// the sdk, as AudioIn's do: aout_buf (hle.h) is that struct, so the host reads what they wrote. Until 2026-11 the host took three of them over to keep a private layout, and the ones
// it left (GetAudioOutBufferBufferSize, the overload without a buffer size) read it wrong (docs/reference/audio.md)
HLE_FORCE("_ZN2nn5audio20AppendAudioOutBufferEPNS0_8AudioOutEPNS0_14AudioOutBufferE", "append a buffer to play", unsigned, h_au_Append, void *g, aout_buf *b) {
    aout *a = ao(g);
    if (a->allow_early_release) dm_thread_promote_audio_qos_below(52);
    // Diagnostic switch DM_AUDIO_DUMP=<file>: every PCM block the game appends is written out as is (16-bit, 48 kHz, channel count per the OpenAudioOut log, usually 6). Used to judge "did a given sound play or not":
    // cross-correlate the original game's audio against it (this is how the tier-one drop sound was verified). The file is opened only when the variable is set; when unset this costs only one extra cached check
    { static FILE *df; static int on = -1; if (on < 0) { const char *e = getenv("DM_AUDIO_DUMP"); on = e != NULL; if (on && !(df = fopen(e, "wb"))) LOG("[RED] DM_AUDIO_DUMP cannot open %s", e); }
      if (df && b && b->ptr && b->size) fwrite(b->ptr, 1, (size_t)b->size, df); }
    pthread_mutex_lock(&a->m);
    uint32_t qt = atomic_load_explicit(&a->q_tail, memory_order_relaxed);
    uint32_t rr = atomic_load_explicit(&a->rel_head, memory_order_acquire);   // buffers still the host's: pending, playing, or released and not taken back yet (upstream cb08cd2dd)
    int ok = qt - rr < QMAX;
    if (ok) {
        a->q[qt & (QMAX - 1)] = b;
        atomic_store_explicit(&a->q_tail, qt + 1, memory_order_release);
        // Detect tight guest AudioOut queues (e.g., 4x240 = 960 frames = 20 ms FMOD/Wwise) so adaptive 10 ms pins back to 5 ms.
        if (a->allow_early_release && !atomic_load_explicit(&g_io_tight_aout, memory_order_relaxed) && b && b->ptr && a->ch > 0) {
            uint32_t qh = atomic_load_explicit(&a->q_head, memory_order_relaxed);
            uint32_t pending = (qt + 1) - qh;
            uint32_t buf_frames = (uint32_t)(b->size / ((uint64_t)a->ch * 2ull));
            if (pending <= 4u && buf_frames > 0u && buf_frames <= 256u && pending * buf_frames < 1200u) {
                if (atomic_fetch_add_explicit(&g_io_tight_hits, 1, memory_order_relaxed) >= 16u &&
                    atomic_load_explicit(&g_io_adapt_ms, memory_order_relaxed) > AUDIO_IO_MS_DEFAULT) {
                    atomic_store_explicit(&a->tight_aout, 1, memory_order_relaxed);
                    atomic_store_explicit(&g_io_tight_aout, 1, memory_order_relaxed);
                    LOG("audio I/O buffer: tight guest AudioOut queue (%u x %u frames); pinning adaptive buffer to 5 ms", pending, buf_frames);
                }
            }
        }
    }
    pthread_mutex_unlock(&a->m);
    return ok;      // bool: false when QMAX descriptors are already in flight (pending + unreleased)
}
static aout_buf *au_pop_released(aout *a, int *more) {
    aout_buf *b = NULL;
    int rem = 0;
    pthread_mutex_lock(&a->m);
    uint32_t rr = atomic_load_explicit(&a->rel_head, memory_order_relaxed);
    uint32_t rw = atomic_load_explicit(&a->rel_tail, memory_order_acquire);
    if (rr != rw) {
        b = a->rel[rr & (RELMAX - 1)];
        atomic_store_explicit(&a->rel_head, rr + 1, memory_order_release);
        rem = (rr + 1) != rw;
    }
    pthread_mutex_unlock(&a->m);
    if (more) *more = rem;
    return b;
}
HLE_FORCE("_ZN2nn5audio25GetReleasedAudioOutBufferEPNS0_8AudioOutE", "get a played buffer; NULL if none", aout_buf *, h_au_Released, void *g) {
    aout *a = ao(g);
    int more = 0;
    aout_buf *b = au_pop_released(a, &more);
    // Re-signal synchronously when released buffers remain so auto-clear loops reclaiming one buffer per WaitSystemEvent
    // (e.g. UE4 Switch AudioOut) recover after a stall, and immediate TryWaitSystemEvent sees the signal before return.
    if (more && a->event) hle_signal_bound_system_event(a->event);
    return b;
}

// Audio input (a microphone): the host has none. SDL3's Switch audio driver lists the input devices when its audio starts (Absolum); the SDK's versions reach the audin service.
// No device is listed and an open fails, so the calls that need an open AudioIn are never reached; they still answer without touching the guest object, in case a game ignores the open's result.
// The buffer descriptor functions (SetAudioInBufferInfo, GetAudioInBufferDataPointer / Size) only fill and read the game's own struct and run in the sdk
HLE_FORCE("_ZN2nn5audio12ListAudioInsEPNS0_11AudioInInfoEi", "audio input device list; the host has no microphone: 0 entries", int, h_ai_List, void *info, int n) { (void)info; (void)n; return 0; }
static Result ai_open(const char *name, void *lr) {
    static _Atomic int once; char sb[64];
    if (!atomic_exchange(&once, 1)) LOG("audio input %s: the host has no microphone, the open fails (call site %s)", name ? name : "(default)", site(lr, sb, sizeof sb));
    return RES_FAIL;
}
HLE_FORCE("_ZN2nn5audio11OpenAudioInEPNS0_7AudioInEPNS_2os11SystemEventEPKcRKNS0_16AudioInParameterE", "connect to the audin service; no microphone on the host: fails",
          Result, h_ai_Open, void *g, void *ev, const char *name, const void *param) { (void)g; (void)ev; (void)param; return ai_open(name, __builtin_return_address(0)); }
HLE_FORCE("_ZN2nn5audio11OpenAudioInEPNS0_7AudioInEPKcRKNS0_16AudioInParameterE", "connect to the audin service (no buffer event: Patrick's Parabox imports this one); no microphone on the host: fails",
          Result, h_ai_OpenNoEv, void *g, const char *name, const void *param) { (void)g; (void)param; return ai_open(name, __builtin_return_address(0)); }
HLE_FORCE("_ZN2nn5audio18OpenDefaultAudioInEPNS0_7AudioInEPNS_2os11SystemEventERKNS0_16AudioInParameterE", "connect to the audin service (default device); no microphone on the host: fails",
          Result, h_ai_OpenDef, void *g, void *ev, const void *param) { (void)g; (void)ev; (void)param; return ai_open(NULL, __builtin_return_address(0)); }
HLE_FORCE("_ZN2nn5audio12StartAudioInEPNS0_7AudioInE", "start recording; never opened on the host: fails", Result, h_ai_Start, void *g) { (void)g; return RES_FAIL; }
HLE_FORCE("_ZN2nn5audio11StopAudioInEPNS0_7AudioInE", "stop recording; never opened on the host", void, h_ai_Stop, void *g) { (void)g; }
HLE_FORCE("_ZN2nn5audio12CloseAudioInEPNS0_7AudioInE", "close the audio input; never opened on the host", void, h_ai_Close, void *g) { (void)g; }
HLE_FORCE("_ZN2nn5audio19AppendAudioInBufferEPNS0_7AudioInEPNS0_13AudioInBufferE", "append a recording buffer; never opened on the host: refused", unsigned, h_ai_Append, void *g, void *b) { (void)g; (void)b; return 0; }
HLE_FORCE("_ZN2nn5audio24GetReleasedAudioInBufferEPNS0_7AudioInE", "get a recorded buffer; never opened on the host: none", void *, h_ai_Released, void *g) { (void)g; return NULL; }
HLE_FORCE("_ZN2nn5audio20GetAudioInSampleRateEPKNS0_7AudioInE", "recording sample rate", int, h_ai_Rate, const void *g) { (void)g; return RATE; }
HLE_FORCE("_ZN2nn5audio22GetAudioInChannelCountEPKNS0_7AudioInE", "recording channel count", int, h_ai_Ch, const void *g) { (void)g; return 2; }
HLE_FORCE("_ZN2nn5audio22GetAudioInSampleFormatEPKNS0_7AudioInE", "recording sample format", int, h_ai_Fmt, const void *g) { (void)g; return FMT_PCM16; }

// ---------- SDK 21's OutputStream (Xenoblade Chronicles 2's Switch 2 Edition, SDK 21.4.4) ----------
// nn::audio::OpenOutputStream on a virtual output device (GetDefaultVirtualOutputDevice) takes a StreamFormat {sample format, channels, sample rate} and a capacity in frames; the game
// writes one period at a time with WriteOutputStream once GetOutputStreamFreeFrameCount covers it, and its audio thread waits on the stream's event with a short timeout between writes
// (main+0xad0860, main+0xad14c0, main+0xad15c0). Its frames are 32-bit float, interleaved (L, R, L, R), though main+0xad1684 zeroes an unfilled tail as if each channel had its own run of a
// period: read as planar, every 10 ms block's first half played as left and its second half as right, each at half speed, so all sound came out an octave low with a jump at each block.
// Host: each write becomes one 16-bit interleaved block on an AudioOut of the stream's own (the AudioOut machinery above: real output or silent sink, its release event the stream's),
// so the free count is the capacity less the frames still queued and the event fires as blocks play. States as the game reads them: 0 not open, 1 open (stopped), 2 started
// (main+0xad1310: a started stream is stopped, then purged and closed). Without these the SDK connected to auddmg:u itself and aborted with 0xa99 (sdk+0x221520)
enum { OS_NONE = 0, OS_STOPPED = 1, OS_STARTED = 2, OS_FLOAT = 5, OS_PCM16 = 2 };
typedef struct { int32_t format, channels, rate; } os_format;   // nn::audio::StreamFormat, 12 bytes
typedef struct { aout_buf b; int frames; int pool_idx; int16_t pcm[]; } oblock;
enum {
    OS_POOL_SLOTS = 32,
    OS_POOL_MAX_BYTES = 16384,
    OS_POOL_STRIDE = (int)((sizeof(oblock) + OS_POOL_MAX_BYTES + 15u) & ~15u)
};
typedef struct {
    uint8_t key[64];
    pthread_mutex_t m;
    os_format fmt;
    int cap, queued, nblk;
    _Atomic int state;
    _Atomic uint32_t writer_qos_done;
    uint8_t *pool_slab;       // pre-allocated slab of OS_POOL_SLOTS * OS_POOL_STRIDE bytes (0 heap malloc/free in steady state)
    uint32_t pool_free_mask;  // bit i = 1 means slab slot i is free (protected by o->m)
} ostream;   // key: the AudioOut's object (au_info writes its first 16 bytes)
static ostream *os_of(const void *g) { ostream *o = objmap_get(g); if (!o) die("OutputStream %p was not opened by the host", g); return o; }
static oblock *os_alloc_block(ostream *o, size_t pcm_bytes) {   // under o->m
    if (pcm_bytes <= OS_POOL_MAX_BYTES && o->pool_free_mask) {
        int idx = __builtin_ctz(o->pool_free_mask);
        o->pool_free_mask &= ~(1u << idx);
        oblock *k = (oblock *)(void *)(o->pool_slab + (size_t)idx * (size_t)OS_POOL_STRIDE);
        k->pool_idx = idx;
        return k;
    }
    oblock *k = malloc(sizeof *k + pcm_bytes);
    if (!k) die("OutputStream block malloc");
    k->pool_idx = -1;
    return k;
}
static void os_free_block(ostream *o, oblock *k) {   // under o->m
    if (!k) return;
    if (k->pool_idx >= 0 && k->pool_idx < OS_POOL_SLOTS) {
        o->pool_free_mask |= (1u << k->pool_idx);
    } else {
        free(k);
    }
}
static void os_reclaim(ostream *o) {   // under o->m: the blocks the output played
    aout *a = ao(o->key);
    aout_buf *b; while ((b = au_pop_released(a, NULL))) { oblock *k = (oblock *)b; o->queued -= k->frames; o->nblk--; os_free_block(o, k); }
}
// Convert interleaved float32 samples in [-1, 1] to clamped PCM16 (truncation toward zero, NaN -> 0).
// On AArch64, FCVTZS (vcvtq_s32_f32) truncates toward zero, maps NaN -> 0, and saturates to int32,
// and SQXTN (vqmovn_s32) saturates int32 to [-32768, 32767] bit-for-bit identically to the scalar loop.
static void dm_audio_f32_to_s16(int16_t *dst, const float *in, size_t n) {
    size_t i = 0;
#if defined(__aarch64__)
    float32x4_t scale = vdupq_n_f32(32767.0f);
    for (; i + 16 <= n; i += 16) {
        float32x4_t f0 = vmulq_f32(vld1q_f32(in + i), scale);
        float32x4_t f1 = vmulq_f32(vld1q_f32(in + i + 4), scale);
        float32x4_t f2 = vmulq_f32(vld1q_f32(in + i + 8), scale);
        float32x4_t f3 = vmulq_f32(vld1q_f32(in + i + 12), scale);
        int16x8_t r0 = vqmovn_high_s32(vqmovn_s32(vcvtq_s32_f32(f0)), vcvtq_s32_f32(f1));
        int16x8_t r1 = vqmovn_high_s32(vqmovn_s32(vcvtq_s32_f32(f2)), vcvtq_s32_f32(f3));
        vst1q_s16(dst + i, r0);
        vst1q_s16(dst + i + 8, r1);
    }
    for (; i + 8 <= n; i += 8) {
        float32x4_t f0 = vmulq_f32(vld1q_f32(in + i), scale);
        float32x4_t f1 = vmulq_f32(vld1q_f32(in + i + 4), scale);
        int16x8_t r = vqmovn_high_s32(vqmovn_s32(vcvtq_s32_f32(f0)), vcvtq_s32_f32(f1));
        vst1q_s16(dst + i, r);
    }
#endif
    for (; i < n; i++) {
        float v = in[i] * 32767.0f;
        if (isnan(v)) v = 0.0f;
        dst[i] = (int16_t)(v > 32767.0f ? 32767 : v < -32768.0f ? -32768 : v);
    }
}
enum { VDEV_NAME = 0x100 };   // nn::audio::AudioDeviceName
static const char VDEV_OUT[] = "AudioVirtualOutput";   // the host's one virtual output device, a name of the host's
HLE_FORCE("_ZN2nn5audio29GetDefaultVirtualOutputDeviceEPNS0_15AudioDeviceNameE", "connect to auddmg:u; the host has one output: its name", void, h_os_DefaultDev, char *name) {
    memset(name, 0, VDEV_NAME); strlcpy(name, VDEV_OUT, VDEV_NAME);
}
// The list of virtual output devices, the twin of ListVirtualInputDevices below (the SDK's GetDefaultVirtualOutputDevice is a list of one through auddmg:u): the host's one device
HLE_FORCE("_ZN2nn5audio24ListVirtualOutputDevicesEPNS0_15AudioDeviceNameEi", "connect to auddmg:u; the host has one output: its name", int, h_os_List, char *names, int n) {
    if (n <= 0 || !names) return 0;
    h_os_DefaultDev(names);
    for (int i = 1; i < n && i < 8; i++) names[i * VDEV_NAME] = '\0';
    return 1;
}
HLE_FORCE("_ZN2nn5audio42IsVirtualOutputDeviceStreamFormatSupportedERKNS0_15AudioDeviceNameERKNS0_12StreamFormatE",
          "query the formats of the host's virtual output device", Result, h_os_FmtSupported, const char *name, const int32_t *fmt) {
    if (!name || !fmt || strncmp(name, VDEV_OUT, VDEV_NAME)) return RES_FAIL;
    int f = fmt[0], ch = fmt[1], rate = fmt[2];
    return (f == OS_FLOAT || f == OS_PCM16) && (ch == 1 || ch == 2 || ch == 6) && rate == RATE ? RES_OK : RES_FAIL;
}
// nn::audio::VirtualDeviceProperties, 0x110 bytes, as audio::detail::GetVirtualOutputDeviceProperties fills it from the device manager's 0x228-byte profile (Nintendo Switch Sports
// Resort's sdk+0x224cd4; the input and injection twins at sdk+0x1f6314 and sdk+0x1f4db4 do the same): the name asked about, the profile's +0x218 at +0x100 and its +0x108 at +0x108.
// The profile's +0x218 is the shortest stream as a duration in ns: OutputStreamImpl::Open refuses a capacity under ceil(it x rate / 1e9) frames with 0x899 (sdk+0x225a94..0x225ad0,
// InputStreamImpl::Open the same at sdk+0x1f6928). Nothing in the sdk reads the +0x108 word; its meaning is open, 0 here. Both of Sports Resort's callers (main+0x5eda90, main+0x7a0414)
// and Donkey Kong Bananza's (main+0x57cadc, main+0x187cee4) only test the Result before opening a stream. Unhooked, the SDK connected to auddmg:u and aborted with 0xa99 (Sports Resort
// sdk+0x224d1c; Super Mario Bros. Wonder's Switch 2 Edition, SDK 21.4.1, sdk+0x22100c, called from main+0x2298688 on its MovieOperateThread as the first movie's audio opens)
#define OS_MIN_NS 10000000LL   // the host's AudioOut takes any block size and os_open sets no minimum: one 10 ms period, what Xenoblade Chronicles 2 and Star Fox write per block
typedef struct { char name[VDEV_NAME]; int64_t min_ns; uint32_t word_108, pad; } vdev_props;
_Static_assert(sizeof(vdev_props) == 0x110, "nn::audio::VirtualDeviceProperties is 0x110 bytes");
HLE_FORCE("_ZN2nn5audio32GetVirtualOutputDevicePropertiesEPNS0_23VirtualDevicePropertiesERKNS0_15AudioDeviceNameE", "connect to auddmg:u; the host's one output device",
          Result, h_os_Props, vdev_props *p, const char *name) {
    if (strncmp(name, VDEV_OUT, VDEV_NAME)) { LOG("[RED] virtual output device %.64s: the host has only %s, no properties", name, VDEV_OUT); return RES_FAIL; }
    memset(p, 0, sizeof *p); memcpy(p->name, name, sizeof p->name);
    p->min_ns = OS_MIN_NS;
    return RES_OK;
}
static Result os_open(void *g, void *ev, const int32_t *fmt, int frames, void *lr) {
    int f = fmt[0], ch = fmt[1], rate = fmt[2];
    if (f != OS_FLOAT && f != OS_PCM16) { LOG("[RED] OutputStream sample format %d: not supported, the open fails", f); return RES_FAIL; }
    if (rate && rate != RATE) { LOG("[RED] OutputStream sample rate %d: not supported (48 kHz only), the open fails", rate); return RES_FAIL; }
    if ((ch != 1 && ch != 2 && ch != 6) || frames <= 0) return RES_FAIL;
    ostream *o = calloc(1, sizeof *o); if (!o) die("OutputStream calloc");
    audio_mutex_init_pi(&o->m); o->fmt = (os_format){f, ch, RATE}; o->cap = frames; atomic_init(&o->state, OS_STOPPED);
    o->pool_slab = malloc((size_t)OS_POOL_SLOTS * (size_t)OS_POOL_STRIDE);
    o->pool_free_mask = o->pool_slab ? 0xffffffffu : 0u;
    uint8_t param[8] = {0}; *(int32_t *)param = RATE; *(uint16_t *)(param + 4) = (uint16_t)ch;
    Result r = au_open_at(o->key, ev, "OutputStream", param, lr, AU_OUTPUT_STREAM);
    if (r) { pthread_mutex_destroy(&o->m); free(o->pool_slab); free(o); return r; }
    objmap_put(g, o);
    return RES_OK;
}
HLE_FORCE("_ZN2nn5audio21GetOutputStreamFormatEPKNS0_16OutputStreamTypeE", "format reference of the open output stream", const os_format *, h_os_Format, const void *g) {
    return &os_of(g)->fmt;
}
HLE_FORCE("_ZN2nn5audio16OpenOutputStreamEPNS0_16OutputStreamTypeEPNS_2os11SystemEventEPvmRKNS0_15AudioDeviceNameERKNS0_12StreamFormatEiiNS_4util10BitFlagSetILi32ENS0_16OutputStreamFlagEEE",
          "connect to auddmg:u; an AudioOut of the host's", Result, h_os_Open, void *g, void *ev, void *buf, size_t size, const char *dev, const int32_t *fmt, int frames, int threshold, uint32_t flags) {
    (void)buf; (void)size; (void)dev; (void)threshold; (void)flags;
    return os_open(g, ev, fmt, frames, __builtin_return_address(0));
}
// The overload without flags (Nintendo Switch Sports Resort, main+0x5edb34): the SDK's (sdk+0x224740) is the one above with no flags (sdk+0x225d10)
HLE_FORCE("_ZN2nn5audio16OpenOutputStreamEPNS0_16OutputStreamTypeEPNS_2os11SystemEventEPvmRKNS0_15AudioDeviceNameERKNS0_12StreamFormatEii",
          "connect to auddmg:u (no flags); an AudioOut of the host's", Result, h_os_OpenNoFlags, void *g, void *ev, void *buf, size_t size, const char *dev, const int32_t *fmt, int frames, int threshold) {
    (void)buf; (void)size; (void)dev; (void)threshold;
    return os_open(g, ev, fmt, frames, __builtin_return_address(0));
}
HLE_FORCE("_ZN2nn5audio16OpenOutputStreamEPNS0_16OutputStreamTypeEPvmRKNS0_15AudioDeviceNameERKNS0_12StreamFormatEiNS_4util10BitFlagSetILi32ENS0_16OutputStreamFlagEEE",
          "connect to auddmg:u (no event: the game polls); an AudioOut of the host's", Result, h_os_OpenNoEv, void *g, void *buf, size_t size, const char *dev, const int32_t *fmt, int frames, uint32_t flags) {
    (void)buf; (void)size; (void)dev; (void)flags;
    return os_open(g, NULL, fmt, frames, __builtin_return_address(0));
}
HLE_FORCE("_ZN2nn5audio16OpenOutputStreamEPNS0_16OutputStreamTypeEPvmRKNS0_15AudioDeviceNameERKNS0_12StreamFormatEi",
          "open a polling output stream without flags", Result, h_os_OpenPoll, void *g, void *buf, size_t size, const char *dev, const int32_t *fmt, int frames) {
    (void)buf; (void)size; (void)dev;
    return os_open(g, NULL, fmt, frames, __builtin_return_address(0));
}
// A started stream with free room fires its event at once rather than waiting for a played block to release: eFootball Kick-Off! starts three
// empty 6-channel streams and waits on their events before its first write, so it stayed silent. A full pre-filled stream waits for playback.
// Signaled synchronously, off every audio lock
static void os_signal_if_room(ostream *o) {
    aout *a = ao(o->key);
    if (!a->event) return;
    pthread_mutex_lock(&o->m);
    os_reclaim(o);
    int room = o->nblk < QMAX - 1 && o->queued < o->cap;
    pthread_mutex_unlock(&o->m);
    if (room) hle_signal_bound_system_event(a->event);
}
static Result os_start_one(void *g, void *lr) {
    ostream *o = os_of(g);
    int was = atomic_exchange_explicit(&o->state, OS_STARTED, memory_order_acq_rel);
    Result r = au_start_at(o->key, lr);
    if (!r && was != OS_STARTED) os_signal_if_room(o);
    return r;
}
HLE_FORCE_BIG("_ZN2nn5audio17StartOutputStreamEPNS0_16OutputStreamTypeE", "start the stream's output", Result, h_os_Start, void *g) {
    return os_start_one(g, dm_bigstack_caller(__builtin_return_address(0)));
}
// Star Fox (Wwise 2024.1, main+0xbce9294) starts its main and passthrough streams together
HLE_FORCE_BIG("_ZN2nn5audio18StartOutputStreamsEPKPNS0_16OutputStreamTypeEi", "start several streams' outputs", Result, h_os_StartN, void *const *gs, int n) {
    void *lr = dm_bigstack_caller(__builtin_return_address(0));
    for (int i = 0; i < n; i++) {
        Result r = os_start_one(gs[i], lr);
        if (r) return r;
    }
    return RES_OK;
}
HLE_FORCE_BIG("_ZN2nn5audio16StopOutputStreamEPNS0_16OutputStreamTypeE", "stop the stream's output", void, h_os_Stop, void *g) {
    ostream *o = os_of(g); au_stop_at(o->key, dm_bigstack_caller(__builtin_return_address(0))); atomic_store_explicit(&o->state, OS_STOPPED, memory_order_release);
}
HLE_FORCE("_ZN2nn5audio17PurgeOutputStreamEPNS0_16OutputStreamTypeE", "drop the frames not yet played", void, h_os_Purge, void *g) {
    ostream *o = os_of(g);
    aout *a = ao(o->key);
    pthread_mutex_lock(&o->m); os_reclaim(o); pthread_mutex_unlock(&o->m);   // the released queue holds every block from here on, room for the pending ones too
    pthread_mutex_lock(&g_aos_lock);
    int started = atomic_load_explicit(&a->state, memory_order_acquire) == STATE_STARTED;
    if (started || a->backend == BK_AU) au_halt(a);
    if (a->backend == BK_NULL) null_stop(a);
    au_release_pending(a);
    if (started) {
        null_start(a);
        au_request_start(a);
    }
    pthread_mutex_unlock(&g_aos_lock);
    pthread_mutex_lock(&o->m); os_reclaim(o); pthread_mutex_unlock(&o->m);
}
HLE_FORCE_BIG("_ZN2nn5audio17CloseOutputStreamEPNS0_16OutputStreamTypeE", "close the stream's output", void, h_os_Close, void *g) {
    ostream *o = objmap_get(g); if (!o) return;
    au_stop_at(o->key, NULL);   // every block the output still held comes back as released
    pthread_mutex_lock(&o->m); os_reclaim(o); pthread_mutex_unlock(&o->m);
    au_close(o->key, dm_bigstack_caller(__builtin_return_address(0)));
    objmap_del(g); pthread_mutex_destroy(&o->m); free(o->pool_slab); free(o);
}
HLE_FORCE("_ZN2nn5audio20GetOutputStreamStateEPKNS0_16OutputStreamTypeE", "stream state: 0 not open, 1 stopped, 2 started", int, h_os_State, const void *g) {
    ostream *o = objmap_get(g); return o ? atomic_load_explicit(&o->state, memory_order_acquire) : OS_NONE;
}
HLE_FORCE("_ZN2nn5audio29GetOutputStreamFreeFrameCountEPKNS0_16OutputStreamTypeE", "frames the stream can take: the capacity less the frames queued", int, h_os_Free, const void *g) {
    ostream *o = os_of(g);
    pthread_mutex_lock(&o->m); os_reclaim(o);
    int n = o->nblk >= QMAX - 1 ? 0 : o->cap - o->queued;
    pthread_mutex_unlock(&o->m);
    return n < 0 ? 0 : n;
}
HLE_FORCE("_ZN2nn5audio17WriteOutputStreamEPNS0_16OutputStreamTypeEPKvi", "frames to play: one 16-bit interleaved block on the stream's AudioOut", int, h_os_Write, void *g, const void *data, int frames) {
    ostream *o = os_of(g);
    if (frames <= 0 || !data) return 0;
    if (!atomic_load_explicit(&o->writer_qos_done, memory_order_relaxed)) {
        if (dm_thread_promote_audio_qos_below(52))
            atomic_store_explicit(&o->writer_qos_done, 1u, memory_order_relaxed);
    }
    pthread_mutex_lock(&o->m); os_reclaim(o);
    if (o->nblk >= QMAX - 1 || frames > o->cap - o->queued) { pthread_mutex_unlock(&o->m); return 0; }   // the game writes only what the free count allows (main+0xad14f0)
    size_t n = (size_t)frames * o->fmt.channels;
    oblock *k = os_alloc_block(o, n * 2);
    if (o->fmt.format == OS_FLOAT) {
        dm_audio_f32_to_s16(k->pcm, (const float *)data, n);
    } else memcpy(k->pcm, data, n * 2);
    k->b.ptr = k->pcm; k->b.cap = k->b.size = n * 2; k->frames = frames;
    if (!h_au_Append(o->key, &k->b)) { os_free_block(o, k); pthread_mutex_unlock(&o->m); return 0; }
    o->queued += frames; o->nblk++;
    pthread_mutex_unlock(&o->m);
    return frames;
}
HLE_FORCE("_ZN2nn5audio19SetOutputStreamGainEPNS0_16OutputStreamTypeEfNS_8TimeSpanE", "stream gain: the AudioOut's volume (no fade)", void, h_os_Gain, void *g, float gain, int64_t fade) {
    (void)fade; h_au_SetVol(os_of(g)->key, gain);
}
HLE_FORCE("_ZN2nn5audio31GetOutputStreamFilledFrameCountEPKNS0_16OutputStreamTypeE", "frames written and not yet played", int, h_os_Filled, const void *g) {
    ostream *o = os_of(g);
    pthread_mutex_lock(&o->m); os_reclaim(o); int n = o->queued; pthread_mutex_unlock(&o->m);
    return n;
}
// The statistics, returned by value through x8, 24 bytes: Star Fox keeps them at sp with its stack canary right behind them at sp+0x18 (main+0xbce9b90), so a larger result ends in
// __stack_chk_fail on its audio thread. The game reads only +0x10 and treats a count above 0 as a glitch (Star Fox main+0xbce9ba0): the host reports none
typedef struct { int64_t a, b, c; } os_stats;
HLE_FORCE("_ZN2nn5audio25GetOutputStreamStatisticsEPNS0_16OutputStreamTypeEb", "stream statistics: none kept", os_stats, h_os_Stats, void *g, bool reset) {
    (void)g; (void)reset; os_stats s = {0}; return s;
}
// SDK 21's input streams (a microphone, GameChat; Star Fox imports them), as AudioIn above: no device is listed and an open fails, so the calls that need an open stream are never reached;
// they still answer without touching the guest object, in case a game ignores the open's result
HLE_FORCE("_ZN2nn5audio23ListVirtualInputDevicesEPNS0_15AudioDeviceNameEi", "connect to auddmg:u; the host has no microphone: no device", int, h_is_List, void *names, int n) { (void)names; (void)n; return 0; }
HLE_FORCE("_ZN2nn5audio31GetVirtualInputDevicePropertiesEPNS0_23VirtualDevicePropertiesERKNS0_15AudioDeviceNameE", "connect to auddmg:u; no such device", Result, h_is_Props, void *props, const char *name) { (void)props; (void)name; return RES_FAIL; }
HLE_FORCE("_ZN2nn5audio15OpenInputStreamEPNS0_15InputStreamTypeEPvmRKNS0_15AudioDeviceNameERKNS0_12StreamFormatEi", "connect to auddmg:u; no microphone on the host: fails", Result, h_is_Open,
          void *g, void *buf, size_t size, const char *dev, const void *fmt, int frames) { (void)g; (void)buf; (void)size; (void)dev; (void)fmt; (void)frames; return RES_FAIL; }
HLE_FORCE("_ZN2nn5audio16CloseInputStreamEPNS0_15InputStreamTypeE", "input stream, never open", void, h_is_Close, void *g) { (void)g; }
HLE_FORCE("_ZN2nn5audio16StartInputStreamEPNS0_15InputStreamTypeE", "input stream, never open", Result, h_is_Start, void *g) { (void)g; return RES_FAIL; }
HLE_FORCE("_ZN2nn5audio15StopInputStreamEPNS0_15InputStreamTypeE", "input stream, never open", void, h_is_Stop, void *g) { (void)g; }
HLE_FORCE("_ZN2nn5audio15ReadInputStreamEPNS0_15InputStreamTypeEPvi", "input stream, never open: nothing read", int, h_is_Read, void *g, void *buf, int frames) { (void)g; (void)buf; (void)frames; return 0; }
HLE_FORCE("_ZN2nn5audio30GetInputStreamFilledFrameCountEPKNS0_15InputStreamTypeE", "input stream, never open: nothing captured", int, h_is_Filled, const void *g) { (void)g; return 0; }
HLE_FORCE("_ZN2nn5audio20GetInputStreamFormatEPKNS0_15InputStreamTypeE", "input stream, never open: 48 kHz mono PCM16", os_format, h_is_Format, const void *g) { (void)g; return (os_format){OS_PCM16, 1, RATE}; }
// The rest of the input stream calls. The SDK passes them to the stream'"'"'s Impl pointer, which is null for a type that never opened (sdk+0x1f7040 reads [Impl+0x340] first: SIGSEGV at address 0x340),
// and only GetInputStreamState answers a null Impl itself (0, closed; sdk+0x1f6020). The Legend of Zelda: Ocarina of Time asks the state of its two microphone streams, purges them when they are not
// started (main+0x336ee7c, the crash when a song is played), and reads their statistics each update (main+0x336d5d4); it opens them only when a virtual input device is listed, so here never.
// The state is closed, a purge does nothing, the statistics are zero (InputStreamImpl::GetStatistics zeroes its result first, sdk+0x1f6ff4), the free and capacity counts 0, the gain 1
HLE_FORCE("_ZN2nn5audio19GetInputStreamStateEPKNS0_15InputStreamTypeE", "input stream, never open: closed (0)", int, h_is_State, const void *g) { (void)g; return 0; }
HLE_FORCE("_ZN2nn5audio16PurgeInputStreamEPNS0_15InputStreamTypeE", "input stream, never open: nothing buffered", void, h_is_Purge, void *g) { (void)g; }
HLE_FORCE("_ZN2nn5audio24GetInputStreamStatisticsEPNS0_15InputStreamTypeEb", "input stream, never open: zero", os_stats, h_is_Stats, void *g, bool reset) { (void)g; (void)reset; os_stats s = {0}; return s; }
HLE_FORCE("_ZN2nn5audio28GetInputStreamFreeFrameCountEPKNS0_15InputStreamTypeE", "input stream, never open: none", int, h_is_Free, const void *g) { (void)g; return 0; }
HLE_FORCE("_ZN2nn5audio32GetInputStreamCapacityFrameCountEPKNS0_15InputStreamTypeE", "input stream, never open: none", int, h_is_Capacity, const void *g) { (void)g; return 0; }
HLE_FORCE("_ZN2nn5audio18GetInputStreamGainEPKNS0_15InputStreamTypeE", "input stream, never open: 1", float, h_is_GetGain, const void *g) { (void)g; return 1.0f; }
HLE_FORCE("_ZN2nn5audio18SetInputStreamGainEPNS0_15InputStreamTypeEfNS_8TimeSpanE", "input stream, never open: nothing to ramp", void, h_is_SetGain, void *g, float gain, int64_t ramp_ns) { (void)g; (void)gain; (void)ramp_ns; }

// Host-internal PCM output (used by the in-process audio renderer, see hle_audren.c): the same AudioOut machinery (real output / silent sink / background take-over), keyed by a host-allocated dummy object
static void *pcmout_open(int ch, int sink_pcm) {
    void *key = calloc(1, 64); uint8_t param[8] = {0}; *(uint16_t *)(param + 4) = (uint16_t)ch;
    if (au_open_at(key, NULL, "AudioRenderer", param, NULL, sink_pcm ? AU_DEVICE_SINK : AU_PCM_OUT)) die("host PCM output cannot be opened");
    aout *a = ao(key);
    aout_rel_box *box = calloc(1, sizeof *box);
    if (!box || !(box->sem = dispatch_semaphore_create(0))) die("host PCM output semaphore");
    atomic_init(&box->refs, 1);
    atomic_init(&box->waiters, 0);
    atomic_init(&box->closing, 0);
    pthread_mutex_lock(&g_aos_lock);
    a->rel_box = box;
    a->rel_sem = box->sem;
    pthread_mutex_unlock(&g_aos_lock);
    return key;
}
void *dm_pcmout_open(int ch) { return pcmout_open(ch, 0); }
void *dm_pcmout_open_sink(void) { return pcmout_open(DM_AUDIO_SINK_CHANNELS, 1); }
// Wait until the output releases a block, at most ms milliseconds (spurious returns are fine: the caller checks dm_pcmout_released again)
void dm_pcmout_wait(void *k, int ms) {
    if (!k) return;
    aout_rel_box *box = NULL;
    pthread_mutex_lock(&g_aos_lock);
    aout *a = objmap_get(k);
    if (a && a->rel_box && !atomic_load_explicit(&a->rel_box->closing, memory_order_acquire)) {
        box = a->rel_box;
        atomic_fetch_add_explicit(&box->refs, 1, memory_order_acq_rel);
        atomic_fetch_add_explicit(&box->waiters, 1, memory_order_acq_rel);
    }
    pthread_mutex_unlock(&g_aos_lock);
    if (!box) return;
    if (!atomic_load_explicit(&box->closing, memory_order_acquire))
        dispatch_semaphore_wait(box->sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)ms * 1000000));
    atomic_fetch_sub_explicit(&box->waiters, 1, memory_order_acq_rel);
    rel_box_release(box);
}
void dm_pcmout_wake(void *k) {
    if (!k) return;
    pthread_mutex_lock(&g_aos_lock);
    aout *a = objmap_get(k);
    if (a && a->rel_sem) dispatch_semaphore_signal(a->rel_sem);
    pthread_mutex_unlock(&g_aos_lock);
}
void dm_pcmout_start(void *k) { au_start_at(k, NULL); }
void dm_pcmout_close(void *k) { if (!k) return; au_close(k, NULL); free(k); }   // stop, take it out of the registry (frees its AOMAX slot), free it and its key
int dm_pcmout_append(void *k, void *b) { return (int)h_au_Append(k, b); }
void *dm_pcmout_released(void *k) { return au_pop_released(ao(k), NULL); }

// Front-end lifecycle / audio session interruption: suspend real audio output, with the silent sink taking over real-time consumption meanwhile (pacing unbroken); switch back to the AudioUnit on resume.
// The front end calls with 1 on going to background / interruption began, and with 0 on returning to foreground / interruption ended (shouldResume).
void dm_audio_suspend(int on) {
    pthread_mutex_lock(&g_aos_lock);
    if (g_suspended != on) {
        g_suspended = on;
        if (!on) { (void)dm_audio_output_channels(); route_sync(dm_audio_hw_channels()); }   // the route may have changed while suspended; first, so the outputs restart at the route's count (a replaced unit is started there; the loop below then finds it starting)
        for (int i = 0; i < AOMAX; i++) {
            aout *a = g_aos[i];
            if (!a || !a->au) continue;
            // While suspended the silent sink consumes in real time instead: otherwise buffers are no longer released, the FMOD output thread waits forever and the game's audio pacing stalls (same for an incoming call interruption)
            if (on) {
                au_halt(a);
                if (a->backend == BK_NONE && atomic_load(&a->state) == STATE_STARTED) null_start(a);
            } else if (a->backend == BK_NULL) au_request_start(a);
        }
        LOG("audio %s", on ? "suspended (background / interruption)" : "resumed (foreground / interruption ended)");
    }
    pthread_mutex_unlock(&g_aos_lock);
}
// A new unit for the output, under g_aos_lock: the silent sink plays in the meantime and the new unit starts if the output was playing. A start the driver still holds keeps
// the old unit until it returns (au_start_device replaces it then). The callback reads dev_ch, which au_create sets only once the old unit is stopped and disposed
static void au_reopen(aout *a, int route) {
    au_halt(a);
    if (a->backend == BK_NONE && atomic_load(&a->state) == STATE_STARTED) null_start(a);
    if (a->start_phase == AU_CANCELED || a->start_phase == AU_STOPPING) a->reset_pending = 1;   // au_halt's stop is on its worker now: the unit is replaced when it returns
    else { au_replace(a, route); if (a->backend == BK_NULL) au_request_start(a); }
}
// An output whose new unit could not be made (unit_lost): try again, and start it if it plays on the silent sink. Under g_aos_lock
static void au_remake(aout *a, int route, const char *why) {
    if (au_create(a, route)) return;
    a->unit_lost = 0;
    LOG("audio #%d: the output has an AudioUnit again after %s (%d channels)", a->id, why, a->dev_ch);
    if (a->backend == BK_NULL) au_request_start(a);
}
// The media services were reset (iOS): every AudioUnit is invalid. Create each output's unit again and restart the ones that were playing; the front end has set the audio session up again first
void dm_audio_reset(void) {
    pthread_mutex_lock(&g_aos_lock);
    (void)dm_audio_output_channels();
    int route = dm_audio_hw_channels();
    for (int i = 0; i < AOMAX; i++) {
        aout *a = g_aos[i];
        if (a && a->au) au_reopen(a, route);
        else if (a && a->unit_lost && !a->reset_pending) au_remake(a, route, "the media services reset");
    }
    LOG("audio outputs set up again after the media services reset");
    pthread_mutex_unlock(&g_aos_lock);
}
// Route change: a six-channel output whose unit takes a different count from what the route takes now gets a new unit at that count. Without this a unit keeps the count of the route
// it was opened on: moved from HDMI 5.1 to the speakers or headphones, Core Audio's own 6 → 2 mapping keeps only the front pair (the center and the back channels go silent);
// moved the other way, the host's stereo downmix plays on the front pair of the 5.1 system. An output whose new unit could not be made gets another try. Under g_aos_lock, with
// the route read under it too, so of two checks the later read is the one applied; not while suspended (iOS may refuse a unit in the background or during an interruption, and
// the resume syncs instead). Outputs the guest opened with another count keep it: a game that wants six on the new route reopens its output after
// GetActiveAudioDeviceChannelCountForOutput says so, and host DeviceSink blocks already contain both representations (hle_audren.c)
static void route_sync(int route) {
    if (g_suspended) return;
    void (*sp_sync)(dm_spatial_ctx **, int, int, double) = dm_spatial_sync;
    int port = atomic_load_explicit(&g_port_kind, memory_order_relaxed);
    for (int i = 0; i < AOMAX; i++) {
        aout *a = g_aos[i]; if (!a || a->reset_pending) continue;
        if (!a->au) { if (a->unit_lost) au_remake(a, route, "the route change"); continue; }
        int want = unit_channels(a, route);
        if (want == a->dev_ch) {
            if (sp_sync && (a->sink_pcm || a->ch == 6)) {
                int was_held = atomic_load_explicit(&a->hold_device, memory_order_seq_cst);
                hold_quiesce(a);
                sp_sync(&a->spatial, port, 1, RATE);
                if (!was_held) atomic_store_explicit(&a->hold_device, 0, memory_order_seq_cst);
            }
            continue;
        }
        LOG("audio #%d: the output route takes %d channels now: the AudioUnit is replaced (%d → %d channels%s)", a->id, route, a->dev_ch, want, want == 2 && (a->sink_pcm || a->ch == 6) ? ", stereo fold by the host" : "");
        au_reopen(a, route);
    }
}
void dm_audio_route_changed(void) {
    pthread_mutex_lock(&g_aos_lock);
    (void)dm_audio_output_channels();   // a Core Audio / audio session read (it logs a change), as au_create makes under the lock too
    route_sync(dm_audio_hw_channels());
    pthread_mutex_unlock(&g_aos_lock);
}

// Route changes: AirPods or headphones connecting or going, an override, a category change (iOS: AVAudioSessionRouteChangeNotification, front_ios.m calls dm_audio_route_change); the system's
// default output device changing (Mac: the DefaultOutput unit's CurrentDevice listener). Before, nothing reacted: the device stopped calling back while the route switched, the watchdog stood the silent
// sink in after 200-350 ms (the game's sound consumed unheard), retried the AudioUnit a second later, and the device played silence until the watchdog's next tick handed over (Persona 4 Golden on an
// iPhone, AirPods connecting: "has not called back for 212 ms", 280 ms zero-padded in the 2000 callbacks after the restart).
// Now each playing output's AudioUnit is stopped and started again at once on the new route, and its first callback plays the queue: no silent sink and no handoff tick, so nothing of the game's
// sound is consumed unheard and the queue is as full as the game keeps it when the device resumes (the game waits for its buffers meanwhile, as it does while a device catches up). The stall state
// and its back-off are cleared, so an output standing on the silent sink is retried on the new route at once. The watchdog stays the fallback: a restarted unit that has not called back after 200 ms
// gets the silent sink as before. The work runs on a serial queue of its own, never on the notification's thread or under its locks. DM_AUDIO_ROUTE=0 only logs the change (the behaviour before)
static int route_enabled(void) { const char *e = getenv("DM_AUDIO_ROUTE"); return !e || !*e || atoi(e) != 0; }
// Under g_aos_lock: 1 when the output was restarted. An output that is stopped, suspended, or whose start is still in flight on the worker (it comes up on the new route) is left as it is
static int au_route_restart(aout *a, uint64_t t) {
    if (!a->au || a->closed || g_suspended || atomic_load_explicit(&a->state, memory_order_acquire) != STATE_STARTED) return 0;
    if (a->start_phase == AU_STARTING || a->start_phase == AU_CANCELED || a->start_phase == AU_STOPPING) return 0;   // a stop in flight: its worker starts the output again, on the new route
    if (a->backend == BK_AU || a->start_phase == AU_WAIT_CALLBACK) AudioOutputUnitStop(a->au);
    if (a->backend == BK_NULL) null_stop(a);
    a->backend = BK_NONE; a->start_phase = AU_IDLE;
    while (atomic_load_explicit(&a->in_render, memory_order_seq_cst)) sched_yield();   // a callback of the stopped unit still in flight finishes before the restarted one may pull
    a->stalled = a->retry_ms = 0; a->retry_at = 0;
    a->route_t = t; a->route_up = 0; a->wd_n = atomic_load_explicit(&a->cb_n, memory_order_acquire); a->wd_t = t;
    if (!dm_audio_io_ms() && dm_audio_io_effective_ms() <= AUDIO_IO_MS_DEFAULT) atomic_store_explicit(&g_io_frames, 0u, memory_order_relaxed);
    atomic_store_explicit(&a->hold_device, 0, memory_order_release);   // the device is the only consumer from its first callback
    au_request_start(a);
    pthread_cond_signal(&g_wd_cv);   // out of a 250 ms wait: the fallback is timed on 50 ms ticks
    return 1;
}
typedef struct { AudioUnit au; uint32_t dev; int changed; char why[256]; } route_msg;   // au: the Mac unit that followed the default device to dev; NULL: iOS, every output
#if !TARGET_OS_IPHONE
// The kind of device (kAudioDevicePropertyTransportType), never its name, which the owner chooses
static const char *transport(uint32_t dev, char *b, size_t n) {
    UInt32 tt = 0, sz = sizeof tt; AudioObjectPropertyAddress pa = {kAudioDevicePropertyTransportType, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    if (dev == kAudioObjectUnknown) return "none";
    if (AudioObjectGetPropertyData(dev, &pa, 0, NULL, &sz, &tt)) return "unknown";
    switch (tt) {
    case kAudioDeviceTransportTypeBuiltIn: return "built-in"; case kAudioDeviceTransportTypeUSB: return "USB";
    case kAudioDeviceTransportTypeBluetooth: return "Bluetooth"; case kAudioDeviceTransportTypeBluetoothLE: return "Bluetooth LE";
    case kAudioDeviceTransportTypeHDMI: return "HDMI"; case kAudioDeviceTransportTypeDisplayPort: return "DisplayPort";
    case kAudioDeviceTransportTypeAirPlay: return "AirPlay"; case kAudioDeviceTransportTypeVirtual: return "virtual";
    case kAudioDeviceTransportTypeAggregate: return "aggregate"; case kAudioDeviceTransportTypeThunderbolt: return "Thunderbolt";
    default: snprintf(b, n, "'%c%c%c%c'", (char)(tt >> 24), (char)(tt >> 16), (char)(tt >> 8), (char)tt); return b;
    }
}
#endif
// Mac: the DefaultOutput unit has already moved to the new device by itself when it notifies CurrentDevice, and keeps playing there. Stopping and starting it again then only added a gap, and a
// new device whose start blocks (HDMI, Bluetooth: issue #1030) let the 200 ms fallback consume the game's sound unheard. A unit playing on its device is watched this long first and restarted only
// when it did not call back at least twice in that time (a Bluetooth device's 1024-frame buffer is about 21 ms)
enum { ROUTE_PROBE_MS = 50 };
static void route_work(void *p) {
    route_msg *m = p; int on = route_enabled(), restarted = 0, followed = 0, id = -1, susp; uint32_t old = 0; aout *probe = NULL; uint64_t n0 = 0;
    pthread_mutex_lock(&g_aos_lock);
    if (!m->au) { (void)dm_audio_output_channels(); route_sync(dm_audio_hw_channels()); }   // iOS: first a unit at the new route's channel count for an output whose count changes (upstream's route_sync; it starts that unit)
    uint64_t t = now_ns(); susp = g_suspended;
    for (int i = 0; i < AOMAX; i++) {
        aout *a = g_aos[i]; if (!a || !a->au || (m->au && a->au != m->au)) continue;
        if (m->au) {
            if (a->dev == m->dev) break;   // the same device: no route change
            old = a->dev; a->dev = m->dev; id = a->id;
            if (m->changed && on && a->backend == BK_AU && a->start_phase == AU_IDLE && !a->route_t) { probe = a; n0 = atomic_load_explicit(&a->cb_n, memory_order_acquire); break; }
        }
        if (m->changed && on) restarted += au_route_restart(a, t);
    }
    pthread_mutex_unlock(&g_aos_lock);
    if (probe) {   // on this serial queue only, never under g_aos_lock
        usleep(ROUTE_PROBE_MS * 1000);
        pthread_mutex_lock(&g_aos_lock);
        for (int i = 0; i < AOMAX; i++) if (g_aos[i] == probe && probe->au == m->au) {   // still open: Close unregisters an output under the lock before it frees it
            if (atomic_load_explicit(&probe->cb_n, memory_order_acquire) - n0 >= 2 && probe->backend == BK_AU && !probe->route_t) followed = 1;
            else restarted += au_route_restart(probe, now_ns());
        }
        susp = g_suspended;
        pthread_mutex_unlock(&g_aos_lock);
    }
    const char *what = !m->changed ? "the output is unchanged: nothing restarted" : !on ? "DM_AUDIO_ROUTE=0: left to the watchdog" :
                       followed ? "the unit followed the new device and plays on: nothing restarted" :
                       restarted ? "restarted on the new route" : susp ? "outputs suspended: they start on the new route on resume" : "nothing playing to restart";
    (void)id; (void)old;   // the Mac's line only
#if !TARGET_OS_IPHONE
    if (m->au) {
        char ob[8], nb[8];
        if (id >= 0) LOG("audio #%d route change (default output device): %s -> %s (device %u -> %u): %s", id, transport(old, ob, sizeof ob), transport(m->dev, nb, sizeof nb),
                         (unsigned)old, (unsigned)m->dev, what);
        free(m); return;
    }
#endif
    if (restarted) LOG("audio route change (%s): %d playing output%s %s", m->why, restarted, restarted == 1 ? "" : "s", what);
    else LOG("audio route change (%s): %s", m->why, what);
    free(m);
}
static void route_q_init(void *q) { *(dispatch_queue_t *)q = dispatch_queue_create("dm.audio.route", DISPATCH_QUEUE_SERIAL); }
static dispatch_queue_t route_queue(void) {   // serial: changes are handled in the order they came (the unit tests drain it with dispatch_sync_f)
    static dispatch_once_t once; static dispatch_queue_t q;
    dispatch_once_f(&once, &q, route_q_init);
    return q;
}
static void route_post(AudioUnit au, uint32_t dev, int changed, const char *why) {
    route_msg *m = calloc(1, sizeof *m); if (!m) return;
    m->au = au; m->dev = dev; m->changed = changed; snprintf(m->why, sizeof m->why, "%s", why ? why : "");
    dispatch_async_f(route_queue(), m, route_work);
}
// The front end's route change: why says the reason and the old and new outputs (port types, not the names their owner gave them); changed is 0 when the outputs are the same ones
void dm_audio_route_change(const char *why, int changed) { route_post(NULL, 0, changed, why); }
