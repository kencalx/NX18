// 30-second instant replay clip engine:
// - Lock-free 32s 48kHz stereo PCM16 audio ring (zero malloc/locks/ObjC on RT tap).
// - Lazy hardware HEVC VTCompressionSession (4 Mbps, RealTime, no B-frames, 1s GOP).
// - 31s GOP-aligned CMSampleBuffer ring (max 1024 entries).
// - Atomic AVAssetWriter MP4 export (HEVC passthrough + AAC 48kHz 2ch 128kbps).
#import <AVFoundation/AVFoundation.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <VideoToolbox/VideoToolbox.h>

#include "replay_clip.h"
#include "dm_line.h"
#include "dm_spin.h"
#include <os/lock.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#if defined(__aarch64__)
#include <arm_neon.h>
#endif

__asm__(".linker_option \"-framework\", \"AVFoundation\"");
__asm__(".linker_option \"-framework\", \"VideoToolbox\"");
__asm__(".linker_option \"-framework\", \"CoreMedia\"");
__asm__(".linker_option \"-framework\", \"CoreVideo\"");
__asm__(".linker_option \"-framework\", \"Metal\"");

__attribute__((weak)) int dm_low_power_now(void) { return 0; }
__attribute__((weak)) int front_env_copy(const char *name, char *out, size_t cap) {
    (void)name; (void)out; (void)cap;
    return 0;
}

enum {
    RC_AUD_RATE = 48000,
    RC_AUD_SECONDS = 32,
    RC_AUD_FRAMES = RC_AUD_RATE * RC_AUD_SECONDS, // 1,536,000 stereo frames (~6.1 MB)
    RC_RING_MAX = 1024,
    RC_MIN_FRAMES = 15,
    RC_BITRATE = 4000000,
    RC_BITRATE_FAIR = 2200000,
    RC_MODE_UNSET = -1,
    RC_MODE_OFF = 0,
    RC_MODE_AUTO = 1,
    RC_MODE_ON = 2,
    RC_POOL_MIN_BUFFERS = 3,
    RC_POOL_ALLOC_THRESHOLD = 4,
};

static const uint64_t RC_MIN_FRAME_GAP_NS = 32000000ULL;      // <= 30 fps
static const uint64_t RC_MIN_FRAME_GAP_FAIR_NS = 48000000ULL; // ~20 fps at thermal Fair
static const uint64_t RC_KEEP_NS = 31000000000ULL;            // 31 s ring retention
static const uint64_t RC_SAVE_NS = 30000000000ULL;            // 30 s clip export window
static const uint64_t RC_PAUSE_IDR_GAP_NS = 1000000000ULL;    // >1 s gap: force IDR keyframe
static const uint64_t RC_PAUSE_RESET_GAP_NS = 5000000000ULL;  // >5 s gap: drop stale video ring
static const uint64_t RC_PWR_REFRESH_NS = 1000000000ULL;      // 1 s cached power-state refresh

typedef int16_t *rc_s16_ptr_t;

DM_LINE(_Atomic int, g_rc_enabled, RC_MODE_UNSET);
#define g_rc_enabled (g_rc_enabled_line_.g_rc_enabled)
DM_LINE(_Atomic int, g_rc_pwr_paused, 0);
#define g_rc_pwr_paused (g_rc_pwr_paused_line_.g_rc_pwr_paused)
DM_LINE(_Atomic int, g_rc_pwr_fair, 0);
#define g_rc_pwr_fair (g_rc_pwr_fair_line_.g_rc_pwr_fair)
DM_LINE(_Atomic uint64_t, g_rc_pwr_last_ns, 0);
#define g_rc_pwr_last_ns (g_rc_pwr_last_ns_line_.g_rc_pwr_last_ns)
DM_LINE(_Atomic int, g_rc_saving, 0);
#define g_rc_saving (g_rc_saving_line_.g_rc_saving)
DM_LINE(_Atomic int, g_rc_inflight, 0);
#define g_rc_inflight (g_rc_inflight_line_.g_rc_inflight)
DM_LINE(_Atomic uint32_t, g_rc_vframes, 0);
#define g_rc_vframes (g_rc_vframes_line_.g_rc_vframes)
DM_LINE(_Atomic uint64_t, g_rc_last_submit_ns, 0);
#define g_rc_last_submit_ns (g_rc_last_submit_ns_line_.g_rc_last_submit_ns)
DM_LINE(_Atomic uint64_t, g_rc_aud_write, 0);
#define g_rc_aud_write (g_rc_aud_write_line_.g_rc_aud_write)
static os_unfair_lock g_rc_aud_tap_lk = OS_UNFAIR_LOCK_INIT;
DM_LINE(_Atomic rc_s16_ptr_t, g_rc_aud_ring, NULL);
#define g_rc_aud_ring (g_rc_aud_ring_line_.g_rc_aud_ring)
DM_LINE(_Atomic uint32_t, g_rc_aud_init, 0);
#define g_rc_aud_init (g_rc_aud_init_line_.g_rc_aud_init)
DM_LINE(_Atomic int, g_rc_aud_wanted, 0);
#define g_rc_aud_wanted (g_rc_aud_wanted_line_.g_rc_aud_wanted)
DM_LINE(_Atomic int, g_rc_paused_gap, 0);
#define g_rc_paused_gap (g_rc_paused_gap_line_.g_rc_paused_gap)

typedef struct {
    CMSampleBufferRef sbuf;
    uint64_t pts_ns;
    uint64_t aud_write;
    bool is_key;
} rc_entry_t;

typedef struct {
    uint64_t pts_ns;
    uint64_t aud_write;
} rc_frame_meta_t;

typedef struct {
    CVPixelBufferRef pb;
    CVMetalTextureRef cv_tex;
    uint64_t pts_ns;
    int width;
    int height;
} rc_metal_ticket_t;

DM_LINE(pthread_mutex_t, g_rc_mu, PTHREAD_MUTEX_INITIALIZER);
#define g_rc_mu (g_rc_mu_line_.g_rc_mu)
static rc_entry_t g_rc_ring[RC_RING_MAX];
static int g_rc_head;
static int g_rc_count;

// Zero-copy IOSurface pool & Metal texture cache (guarded by g_rc_pool_mu).
DM_LINE(pthread_mutex_t, g_rc_pool_mu, PTHREAD_MUTEX_INITIALIZER);
#define g_rc_pool_mu (g_rc_pool_mu_line_.g_rc_pool_mu)
static CVPixelBufferPoolRef g_rc_pool;
static CVMetalTextureCacheRef g_rc_tex_cache;
static void *g_rc_pool_dev;
static int g_rc_pool_w;
static int g_rc_pool_h;
static uint32_t g_rc_cache_flush_ctr;

// Encoder state (owned strictly by g_rc_enc_q)
static dispatch_queue_t g_rc_enc_q;
static pthread_once_t g_rc_q_once = PTHREAD_ONCE_INIT;
static VTCompressionSessionRef g_rc_vt;
static int g_rc_vt_w;
static int g_rc_vt_h;
static int g_rc_vt_bitrate;
static uint64_t g_rc_last_enc_pts_ns;

static void rc_init_queues(void) {
    dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0);
    g_rc_enc_q = dispatch_queue_create("nx18.replay.enc", attr);
}

static dispatch_queue_t rc_enc_queue(void) {
    pthread_once(&g_rc_q_once, rc_init_queues);
    return g_rc_enc_q;
}

static int rc_mode(void) {
    int v = atomic_load_explicit(&g_rc_enabled, memory_order_relaxed);
    if (v >= 0) return v;
    const char *e = getenv("DM_REPLAY_BUFFER");
    int mode = RC_MODE_AUTO;
    if (e && *e) {
        if (!strcmp(e, "0") || !strcasecmp(e, "off")) mode = RC_MODE_OFF;
        else if (!strcmp(e, "1") || !strcasecmp(e, "on")) mode = RC_MODE_ON;
        else mode = RC_MODE_AUTO;
    }
    atomic_store_explicit(&g_rc_enabled, mode, memory_order_relaxed);
    return mode;
}

static bool rc_preset_is_battery(void) {
    char pbuf[32];
    if (front_env_copy("DM_PRESET", pbuf, sizeof pbuf)) {
        return !strcasecmp(pbuf, "battery");
    }
    const char *pe = getenv("DM_PRESET");
    return pe && !strcasecmp(pe, "battery");
}

static void rc_refresh_power_state(uint64_t now_ns) {
    uint64_t last = atomic_load_explicit(&g_rc_pwr_last_ns, memory_order_relaxed);
    if (last != 0 && now_ns >= last && (now_ns - last) < RC_PWR_REFRESH_NS) return;
    atomic_store_explicit(&g_rc_pwr_last_ns, now_ns ? now_ns : 1ULL, memory_order_relaxed);
    int mode = rc_mode();
    int th = dm_thermal_fast();
    int lp = dm_low_power_now();
    int paused = 0;
    int fair = 0;
    if (mode == RC_MODE_OFF) {
        paused = 1;
    } else if (mode == RC_MODE_ON) {
        paused = (th >= 3);
        fair = (th == 1 || th == 2);
    } else {
        paused = (th >= 2) || (lp != 0) || rc_preset_is_battery();
        fair = (!paused && th == 1);
    }
    if (paused) {
        atomic_store_explicit(&g_rc_paused_gap, 1, memory_order_relaxed);
    }
    atomic_store_explicit(&g_rc_pwr_paused, paused, memory_order_relaxed);
    atomic_store_explicit(&g_rc_pwr_fair, fair, memory_order_relaxed);
}

static uint64_t rc_min_frame_gap_ns(void) {
    return atomic_load_explicit(&g_rc_pwr_fair, memory_order_relaxed)
        ? RC_MIN_FRAME_GAP_FAIR_NS
        : RC_MIN_FRAME_GAP_NS;
}

bool dm_replay_clip_enabled(void) {
    return rc_mode() != RC_MODE_OFF;
}

bool dm_replay_clip_available(void) {
    if (!dm_replay_clip_enabled()) return false;
    return atomic_load_explicit(&g_rc_vframes, memory_order_acquire) >= RC_MIN_FRAMES;
}

bool dm_replay_clip_want_frame(uint64_t now_ns) {
    if (!dm_replay_clip_enabled()) return false;
    rc_refresh_power_state(now_ns);
    if (atomic_load_explicit(&g_rc_pwr_paused, memory_order_relaxed) != 0) return false;
    if (atomic_load_explicit(&g_rc_saving, memory_order_relaxed) != 0) return false;
    if (atomic_load_explicit(&g_rc_inflight, memory_order_relaxed) >= 2) return false;
    uint64_t last = atomic_load_explicit(&g_rc_last_submit_ns, memory_order_relaxed);
    if (last != 0 && now_ns >= last && (now_ns - last) < rc_min_frame_gap_ns()) return false;
    return true;
}

static void rc_ensure_audio_ring(void) {
    if (atomic_load_explicit(&g_rc_aud_ring, memory_order_acquire) != NULL) return;
    uint32_t expected = 0;
    if (!atomic_compare_exchange_strong_explicit(&g_rc_aud_init, &expected, 1, memory_order_acq_rel, memory_order_relaxed)) {
        return;
    }
    int16_t *mem = (int16_t *)calloc((size_t)RC_AUD_FRAMES * 2u, sizeof(int16_t));
    if (mem) {
        atomic_store_explicit(&g_rc_aud_ring, mem, memory_order_release);
    } else {
        atomic_store_explicit(&g_rc_aud_init, 0, memory_order_release);
    }
}

bool dm_replay_clip_try_begin_frame(uint64_t now_ns) {
    if (!dm_replay_clip_enabled()) return false;
    rc_refresh_power_state(now_ns);
    if (atomic_load_explicit(&g_rc_pwr_paused, memory_order_relaxed) != 0) return false;
    if (atomic_load_explicit(&g_rc_saving, memory_order_relaxed) != 0) return false;
    uint64_t gap = rc_min_frame_gap_ns();
    int inf = atomic_load_explicit(&g_rc_inflight, memory_order_relaxed);
    while (inf < 2) {
        if (atomic_compare_exchange_weak_explicit(&g_rc_inflight, &inf, inf + 1, memory_order_acq_rel, memory_order_relaxed)) {
            uint64_t last = atomic_load_explicit(&g_rc_last_submit_ns, memory_order_relaxed);
            if (last != 0 && now_ns >= last && (now_ns - last) < gap) {
                atomic_fetch_sub_explicit(&g_rc_inflight, 1, memory_order_release);
                return false;
            }
            atomic_store_explicit(&g_rc_last_submit_ns, now_ns, memory_order_relaxed);
            if (atomic_load_explicit(&g_rc_aud_ring, memory_order_relaxed) == NULL &&
                atomic_load_explicit(&g_rc_aud_wanted, memory_order_relaxed) != 0) {
                rc_ensure_audio_ring();
            }
            return true;
        }
    }
    return false;
}

void dm_replay_clip_cancel_frame(void) {
    int prev = atomic_fetch_sub_explicit(&g_rc_inflight, 1, memory_order_release);
    if (prev <= 0) atomic_store_explicit(&g_rc_inflight, 0, memory_order_release);
}

void dm_replay_clip_init_audio_ring(void) {
    if (!dm_replay_clip_enabled()) return;
    atomic_store_explicit(&g_rc_aud_wanted, 1, memory_order_release);
    rc_refresh_power_state(clock_gettime_nsec_np(CLOCK_UPTIME_RAW));
    if (atomic_load_explicit(&g_rc_pwr_paused, memory_order_relaxed) == 0) {
        rc_ensure_audio_ring();
    }
}

static inline int16_t rc_clamp_s16(int32_t v) {
    if (v > 32767) return 32767;
    if (v < -32768) return -32768;
    return (int16_t)v;
}

static inline void rc_fold_6to2_chunk(int16_t *dst, const int16_t *src, uint32_t n, uint32_t ch) {
    uint32_t i = 0;
#if defined(__aarch64__)
    if (ch == 6 && (((uintptr_t)src) & 3u) == 0) {
        for (; i + 8 <= n; i += 8) {
            int32x4x3_t qa = vld3q_s32((const int32_t *)(const void *)(src + (size_t)i * 6u));
            int32x4x3_t qb = vld3q_s32((const int32_t *)(const void *)(src + (size_t)(i + 4u) * 6u));
            int16x8_t a0 = vreinterpretq_s16_s32(qa.val[0]), b0 = vreinterpretq_s16_s32(qb.val[0]);
            int16x8_t a1 = vreinterpretq_s16_s32(qa.val[1]), b1 = vreinterpretq_s16_s32(qb.val[1]);
            int16x8_t a2 = vreinterpretq_s16_s32(qa.val[2]), b2 = vreinterpretq_s16_s32(qb.val[2]);
            int16x8_t fl = vuzp1q_s16(a0, b0), fr = vuzp2q_s16(a0, b0);
            int16x8_t c  = vuzp1q_s16(a1, b1);
            int16x8_t ls = vuzp1q_s16(a2, b2), rs = vuzp2q_s16(a2, b2);
            int32x4_t c_lo = vshrq_n_s32(vmull_n_s16(vget_low_s16(c), 724), 10);
            int32x4_t c_hi = vshrq_n_s32(vmull_high_n_s16(c, 724), 10);
            int32x4_t ls_lo = vshrq_n_s32(vmull_n_s16(vget_low_s16(ls), 724), 10);
            int32x4_t ls_hi = vshrq_n_s32(vmull_high_n_s16(ls, 724), 10);
            int32x4_t rs_lo = vshrq_n_s32(vmull_n_s16(vget_low_s16(rs), 724), 10);
            int32x4_t rs_hi = vshrq_n_s32(vmull_high_n_s16(rs, 724), 10);
            int32x4_t l_lo = vaddq_s32(vaddw_s16(c_lo, vget_low_s16(fl)), ls_lo);
            int32x4_t l_hi = vaddq_s32(vaddw_high_s16(c_hi, fl), ls_hi);
            int32x4_t r_lo = vaddq_s32(vaddw_s16(c_lo, vget_low_s16(fr)), rs_lo);
            int32x4_t r_hi = vaddq_s32(vaddw_high_s16(c_hi, fr), rs_hi);
            int16x8x2_t st = {{ vqmovn_high_s32(vqmovn_s32(l_lo), l_hi), vqmovn_high_s32(vqmovn_s32(r_lo), r_hi) }};
            vst2q_s16(dst + (size_t)i * 2u, st);
        }
    }
#endif
    for (; i < n; i++) {
        const int16_t *f = src + (size_t)i * ch;
        int32_t l = (int32_t)f[0];
        int32_t r = (int32_t)f[1];
        int32_t c = ((int32_t)f[2] * 724) >> 10;
        int32_t ls = ((int32_t)f[4] * 724) >> 10;
        int32_t rs = ((int32_t)f[5] * 724) >> 10;
        dst[(size_t)i * 2u + 0u] = rc_clamp_s16(l + c + ls);
        dst[(size_t)i * 2u + 1u] = rc_clamp_s16(r + c + rs);
    }
}

// Realtime audio tap: zero malloc, zero ObjC; os_unfair_lock serializes concurrent multi-AudioOut taps.
void dm_replay_clip_tap_audio(const int16_t *pcm, uint32_t frames, uint32_t channels) {
    if (atomic_load_explicit(&g_rc_pwr_paused, memory_order_relaxed) != 0) return;
    int16_t *ring = atomic_load_explicit(&g_rc_aud_ring, memory_order_acquire);
    if (!ring || !pcm || frames == 0 || channels == 0) return;
    os_unfair_lock_lock(&g_rc_aud_tap_lk);
    uint64_t w = atomic_load_explicit(&g_rc_aud_write, memory_order_relaxed);
    if (frames > RC_AUD_FRAMES) {
        uint32_t drop = frames - RC_AUD_FRAMES;
        pcm += (size_t)drop * channels;
        w += drop;
        frames = RC_AUD_FRAMES;
    }
    uint32_t r0 = (uint32_t)(w % RC_AUD_FRAMES);
    uint32_t c1 = RC_AUD_FRAMES - r0;
    if (c1 > frames) c1 = frames;
    uint32_t c2 = frames - c1;
    int16_t *dst1 = ring + (size_t)r0 * 2u;
    if (channels == 2) {
        memcpy(dst1, pcm, (size_t)c1 * 2u * sizeof(int16_t));
        if (c2 > 0) memcpy(ring, pcm + (size_t)c1 * 2u, (size_t)c2 * 2u * sizeof(int16_t));
    } else if (channels >= 6) {
        // Fold L, R, C, LFE, Ls, Rs -> stereo using fixed-point 724/1024 (~0.707)
        rc_fold_6to2_chunk(dst1, pcm, c1, channels);
        if (c2 > 0) rc_fold_6to2_chunk(ring, pcm + (size_t)c1 * channels, c2, channels);
    } else if (channels == 1) {
        for (uint32_t i = 0; i < c1; i++) {
            int16_t s = pcm[i];
            dst1[(size_t)i * 2u + 0u] = s;
            dst1[(size_t)i * 2u + 1u] = s;
        }
        const int16_t *src2 = pcm + c1;
        for (uint32_t i = 0; i < c2; i++) {
            int16_t s = src2[i];
            ring[(size_t)i * 2u + 0u] = s;
            ring[(size_t)i * 2u + 1u] = s;
        }
    } else {
        for (uint32_t i = 0; i < c1; i++) {
            dst1[(size_t)i * 2u + 0u] = pcm[(size_t)i * channels + 0u];
            dst1[(size_t)i * 2u + 1u] = pcm[(size_t)i * channels + 1u];
        }
        const int16_t *src2 = pcm + (size_t)c1 * channels;
        for (uint32_t i = 0; i < c2; i++) {
            ring[(size_t)i * 2u + 0u] = src2[(size_t)i * channels + 0u];
            ring[(size_t)i * 2u + 1u] = src2[(size_t)i * channels + 1u];
        }
    }
    atomic_store_explicit(&g_rc_aud_write, w + frames, memory_order_release);
    os_unfair_lock_unlock(&g_rc_aud_tap_lk);
}

static void rc_ring_pop_head_locked(void) {
    if (g_rc_count <= 0) return;
    rc_entry_t *e = &g_rc_ring[g_rc_head];
    if (e->sbuf) {
        CFRelease(e->sbuf);
        e->sbuf = NULL;
    }
    g_rc_head = (g_rc_head + 1) % RC_RING_MAX;
    g_rc_count--;
}

static void rc_ring_append(CMSampleBufferRef sbuf, uint64_t pts_ns, uint64_t aud_write, bool is_key) {
    pthread_mutex_lock(&g_rc_mu);
    if (g_rc_count >= RC_RING_MAX) {
        // Drop oldest GOP to keep head keyframe-aligned.
        rc_ring_pop_head_locked();
        while (g_rc_count > 0 && !g_rc_ring[g_rc_head].is_key) {
            rc_ring_pop_head_locked();
        }
    }
    // Wait until a keyframe arrives before populating an empty ring.
    if (g_rc_count == 0 && !is_key) {
        pthread_mutex_unlock(&g_rc_mu);
        return;
    }
    int tail = (g_rc_head + g_rc_count) % RC_RING_MAX;
    CFRetain(sbuf);
    g_rc_ring[tail].sbuf = sbuf;
    g_rc_ring[tail].pts_ns = pts_ns;
    g_rc_ring[tail].aud_write = aud_write;
    g_rc_ring[tail].is_key = is_key;
    g_rc_count++;

    // Prune GOPs strictly older than 31s while always keeping the head keyframe-aligned.
    if (pts_ns > RC_KEEP_NS) {
        uint64_t cutoff = pts_ns - RC_KEEP_NS;
        int next_key = -1;
        for (int i = 1; i < g_rc_count; i++) {
            int idx = (g_rc_head + i) % RC_RING_MAX;
            if (g_rc_ring[idx].is_key && g_rc_ring[idx].pts_ns <= cutoff) {
                next_key = i;
            }
        }
        if (next_key > 0) {
            for (int i = 0; i < next_key; i++) rc_ring_pop_head_locked();
        }
    }
    atomic_store_explicit(&g_rc_vframes, (uint32_t)g_rc_count, memory_order_release);
    pthread_mutex_unlock(&g_rc_mu);
}

static bool rc_sample_is_key(CMSampleBufferRef sbuf) {
    CFArrayRef atts = CMSampleBufferGetSampleAttachmentsArray(sbuf, false);
    if (!atts || CFArrayGetCount(atts) == 0) return true;
    CFDictionaryRef dict = (CFDictionaryRef)CFArrayGetValueAtIndex(atts, 0);
    if (!dict) return true;
    CFBooleanRef not_sync = (CFBooleanRef)CFDictionaryGetValue(dict, kCMSampleAttachmentKey_NotSync);
    if (!not_sync) return true;
    return !CFBooleanGetValue(not_sync);
}

static void rc_vt_output(void *outputCallbackRefCon, void *sourceFrameRefCon, OSStatus status,
                         VTEncodeInfoFlags infoFlags, CMSampleBufferRef sampleBuffer) {
    (void)outputCallbackRefCon;
    rc_frame_meta_t *meta = (rc_frame_meta_t *)sourceFrameRefCon;
    if (status == noErr && !(infoFlags & kVTEncodeInfo_FrameDropped) && sampleBuffer != NULL) {
        uint64_t pts_ns = meta ? meta->pts_ns : 0;
        uint64_t aud_w = meta ? meta->aud_write : 0;
        bool is_key = rc_sample_is_key(sampleBuffer);
        rc_ring_append(sampleBuffer, pts_ns, aud_w, is_key);
    }
    free(meta);
}

static void rc_vt_destroy_locked_q(void) {
    if (g_rc_vt) {
        VTCompressionSessionCompleteFrames(g_rc_vt, kCMTimeInvalid);
        VTCompressionSessionInvalidate(g_rc_vt);
        CFRelease(g_rc_vt);
        g_rc_vt = NULL;
    }
    g_rc_vt_w = 0;
    g_rc_vt_h = 0;
    g_rc_vt_bitrate = 0;
    g_rc_last_enc_pts_ns = 0;
}

static void rc_vt_apply_bitrate_on_q(int target_bitrate) {
    if (!g_rc_vt || g_rc_vt_bitrate == target_bitrate) return;
    CFNumberRef br = CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &target_bitrate);
    if (br) {
        VTSessionSetProperty(g_rc_vt, kVTCompressionPropertyKey_AverageBitRate, br);
        CFRelease(br);
    }
    int target_fps = (target_bitrate == RC_BITRATE_FAIR) ? 20 : 30;
    CFNumberRef fpsn = CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &target_fps);
    if (fpsn) {
        VTSessionSetProperty(g_rc_vt, kVTCompressionPropertyKey_ExpectedFrameRate, fpsn);
        CFRelease(fpsn);
    }
    g_rc_vt_bitrate = target_bitrate;
}

static bool rc_vt_ensure_on_q(int width, int height) {
    int want_br = atomic_load_explicit(&g_rc_pwr_fair, memory_order_relaxed) ? RC_BITRATE_FAIR : RC_BITRATE;
    if (g_rc_vt && g_rc_vt_w == width && g_rc_vt_h == height) {
        rc_vt_apply_bitrate_on_q(want_br);
        return true;
    }
    rc_vt_destroy_locked_q();

    // Clear ring on resolution change so format hints stay consistent in one clip.
    pthread_mutex_lock(&g_rc_mu);
    while (g_rc_count > 0) rc_ring_pop_head_locked();
    atomic_store_explicit(&g_rc_vframes, 0, memory_order_release);
    pthread_mutex_unlock(&g_rc_mu);

    NSDictionary *enc_spec = nil;
#if TARGET_OS_OSX
    enc_spec = @{ (__bridge NSString *)kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: @YES };
#endif
    VTCompressionSessionRef sess = NULL;
    OSStatus st = VTCompressionSessionCreate(
        kCFAllocatorDefault,
        width,
        height,
        kCMVideoCodecType_HEVC,
        (__bridge CFDictionaryRef)enc_spec,
        NULL,
        NULL,
        rc_vt_output,
        NULL,
        &sess
    );
    if (st != noErr || !sess) return false;

    VTSessionSetProperty(sess, kVTCompressionPropertyKey_RealTime, kCFBooleanTrue);
    VTSessionSetProperty(sess, kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse);
    VTSessionSetProperty(sess, kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_HEVC_Main_AutoLevel);
    CFNumberRef br = CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &want_br);
    if (br) { VTSessionSetProperty(sess, kVTCompressionPropertyKey_AverageBitRate, br); CFRelease(br); }
    double max_gop_s = 1.0;
    CFNumberRef gop = CFNumberCreate(kCFAllocatorDefault, kCFNumberDoubleType, &max_gop_s);
    if (gop) { VTSessionSetProperty(sess, kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, gop); CFRelease(gop); }
    int fps = (want_br == RC_BITRATE_FAIR) ? 20 : 30;
    CFNumberRef fpsn = CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &fps);
    if (fpsn) { VTSessionSetProperty(sess, kVTCompressionPropertyKey_ExpectedFrameRate, fpsn); CFRelease(fpsn); }
    VTCompressionSessionPrepareToEncodeFrames(sess);

    g_rc_vt = sess;
    g_rc_vt_w = width;
    g_rc_vt_h = height;
    g_rc_vt_bitrate = want_br;
    return true;
}

static void rc_encode_pb_on_q(CVPixelBufferRef pb, int width, int height, uint64_t pts_ns, uint64_t aud_w) {
    if (!rc_vt_ensure_on_q(width, height)) return;
    bool had_pause = atomic_exchange_explicit(&g_rc_paused_gap, 0, memory_order_acq_rel) != 0;
    bool force_key = false;
    if (had_pause || (g_rc_last_enc_pts_ns != 0 && pts_ns > g_rc_last_enc_pts_ns && (pts_ns - g_rc_last_enc_pts_ns) > RC_PAUSE_RESET_GAP_NS)) {
        // Flush any in-flight pre-pause encodes before draining so their callbacks never repopulate the ring post-pause.
        if (g_rc_vt) VTCompressionSessionCompleteFrames(g_rc_vt, kCMTimeInvalid);
        // Drop stale pre-pause video frames so a clip never spans a pause or desyncs audio/video.
        pthread_mutex_lock(&g_rc_mu);
        while (g_rc_count > 0) rc_ring_pop_head_locked();
        atomic_store_explicit(&g_rc_vframes, 0, memory_order_release);
        pthread_mutex_unlock(&g_rc_mu);
        force_key = true;
    } else if (g_rc_last_enc_pts_ns != 0 && pts_ns > g_rc_last_enc_pts_ns && (pts_ns - g_rc_last_enc_pts_ns) > RC_PAUSE_IDR_GAP_NS) {
        force_key = true;
    }
    rc_frame_meta_t *meta = (rc_frame_meta_t *)malloc(sizeof(rc_frame_meta_t));
    if (!meta) return;
    meta->pts_ns = pts_ns;
    meta->aud_write = aud_w;
    CMTime pts = CMTimeMake((int64_t)(pts_ns / 1000ULL), 1000000);
    NSDictionary *frame_props = force_key
        ? @{ (__bridge NSString *)kVTEncodeFrameOptionKey_ForceKeyFrame: @YES }
        : nil;
    VTEncodeInfoFlags flags = 0;
    OSStatus st = VTCompressionSessionEncodeFrame(g_rc_vt, pb, pts, kCMTimeInvalid,
                                                  (__bridge CFDictionaryRef)frame_props, meta, &flags);
    if (st == noErr) {
        g_rc_last_enc_pts_ns = pts_ns;
    } else {
        free(meta);
    }
}

bool dm_replay_clip_acquire_metal_target(void *mtl_device, int width, int height, uint64_t now_ns,
                                         void **out_mtl_tex, void **out_ticket) {
    if (out_mtl_tex) *out_mtl_tex = NULL;
    if (out_ticket) *out_ticket = NULL;
    if (!mtl_device || width <= 0 || height <= 0 || !out_mtl_tex || !out_ticket) return false;
    if (!dm_replay_clip_try_begin_frame(now_ns)) return false;

    CVPixelBufferRef pb = NULL;
    CVMetalTextureRef cv_tex = NULL;

    pthread_mutex_lock(&g_rc_pool_mu);
    if (g_rc_pool_dev != mtl_device || g_rc_pool_w != width || g_rc_pool_h != height || !g_rc_pool || !g_rc_tex_cache) {
        if (g_rc_tex_cache) { CFRelease(g_rc_tex_cache); g_rc_tex_cache = NULL; }
        if (g_rc_pool) { CVPixelBufferPoolRelease(g_rc_pool); g_rc_pool = NULL; }
        g_rc_pool_dev = mtl_device;
        g_rc_pool_w = width;
        g_rc_pool_h = height;
        g_rc_cache_flush_ctr = 0;

        NSDictionary *pool_attrs = @{
            (__bridge NSString *)kCVPixelBufferPoolMinimumBufferCountKey: @(RC_POOL_MIN_BUFFERS),
        };
        NSDictionary *pb_attrs = @{
            (__bridge NSString *)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA),
            (__bridge NSString *)kCVPixelBufferWidthKey: @(width),
            (__bridge NSString *)kCVPixelBufferHeightKey: @(height),
            (__bridge NSString *)kCVPixelBufferIOSurfacePropertiesKey: @{},
            (__bridge NSString *)kCVPixelBufferMetalCompatibilityKey: @YES,
        };
        CVReturn pcr = CVPixelBufferPoolCreate(kCFAllocatorDefault,
                                               (__bridge CFDictionaryRef)pool_attrs,
                                               (__bridge CFDictionaryRef)pb_attrs,
                                               &g_rc_pool);
        if (pcr == kCVReturnSuccess && g_rc_pool) {
            id<MTLDevice> dev = (__bridge id<MTLDevice>)mtl_device;
            CVReturn ccr = CVMetalTextureCacheCreate(kCFAllocatorDefault, NULL, dev, NULL, &g_rc_tex_cache);
            if (ccr != kCVReturnSuccess || !g_rc_tex_cache) {
                CVPixelBufferPoolRelease(g_rc_pool);
                g_rc_pool = NULL;
            }
        } else {
            g_rc_pool = NULL;
        }
    }
    if (g_rc_pool && g_rc_tex_cache) {
        NSDictionary *aux = @{
            (__bridge NSString *)kCVPixelBufferPoolAllocationThresholdKey: @(RC_POOL_ALLOC_THRESHOLD),
        };
        CVReturn pbr = CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(
            kCFAllocatorDefault, g_rc_pool, (__bridge CFDictionaryRef)aux, &pb);
        if (pbr == kCVReturnSuccess && pb) {
            NSDictionary *tex_attrs = @{
                (__bridge NSString *)kCVMetalTextureUsage: @(MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead),
            };
            CVReturn tcr = CVMetalTextureCacheCreateTextureFromImage(
                kCFAllocatorDefault,
                g_rc_tex_cache,
                pb,
                (__bridge CFDictionaryRef)tex_attrs,
                MTLPixelFormatBGRA8Unorm,
                (size_t)width,
                (size_t)height,
                0,
                &cv_tex);
            if (tcr != kCVReturnSuccess || !cv_tex) {
                CFRelease(pb);
                pb = NULL;
                cv_tex = NULL;
            }
        }
        if ((++g_rc_cache_flush_ctr & 63u) == 0u) {
            if (g_rc_tex_cache) CVMetalTextureCacheFlush(g_rc_tex_cache, 0);
        }
    }
    pthread_mutex_unlock(&g_rc_pool_mu);

    if (!pb || !cv_tex) {
        if (cv_tex) CFRelease(cv_tex);
        if (pb) CFRelease(pb);
        dm_replay_clip_cancel_frame();
        return false;
    }
    id<MTLTexture> tex = CVMetalTextureGetTexture(cv_tex);
    if (!tex) {
        CFRelease(cv_tex);
        CFRelease(pb);
        dm_replay_clip_cancel_frame();
        return false;
    }
    rc_metal_ticket_t *tk = (rc_metal_ticket_t *)malloc(sizeof(rc_metal_ticket_t));
    if (!tk) {
        CFRelease(cv_tex);
        CFRelease(pb);
        dm_replay_clip_cancel_frame();
        return false;
    }
    tk->pb = pb;
    tk->cv_tex = cv_tex;
    tk->pts_ns = now_ns;
    tk->width = width;
    tk->height = height;
    *out_mtl_tex = (__bridge void *)tex;
    *out_ticket = tk;
    return true;
}

void dm_replay_clip_submit_metal_target(void *ticket, bool gpu_ok) {
    rc_metal_ticket_t *tk = (rc_metal_ticket_t *)ticket;
    if (!tk) {
        dm_replay_clip_cancel_frame();
        return;
    }
    CVPixelBufferRef pb = tk->pb;
    CVMetalTextureRef cv_tex = tk->cv_tex;
    uint64_t pts_ns = tk->pts_ns;
    int width = tk->width;
    int height = tk->height;
    free(tk);

    // Release the Metal wrapper immediately; the GPU commit has completed and res_remove already ran.
    if (cv_tex) CFRelease(cv_tex);
    if (!pb || !gpu_ok || !dm_replay_clip_enabled()) {
        if (pb) CFRelease(pb);
        dm_replay_clip_cancel_frame();
        return;
    }
    uint64_t aud_w = atomic_load_explicit(&g_rc_aud_write, memory_order_acquire);
    dispatch_async(rc_enc_queue(), ^{
        @autoreleasepool {
            rc_encode_pb_on_q(pb, width, height, pts_ns, aud_w);
            CFRelease(pb);
            dm_replay_clip_cancel_frame();
        }
    });
}

static CMSampleBufferRef rc_rebase_sbuf(CMSampleBufferRef src, uint64_t base_pts_ns) {
    CMTime base = CMTimeMake((int64_t)(base_pts_ns / 1000ULL), 1000000);
    CMItemCount count = 0;
    if (CMSampleBufferGetSampleTimingInfoArray(src, 0, NULL, &count) != noErr || count <= 0) return NULL;
    CMSampleTimingInfo *ti = (CMSampleTimingInfo *)calloc((size_t)count, sizeof(CMSampleTimingInfo));
    if (!ti) return NULL;
    CMSampleBufferRef out = NULL;
    if (CMSampleBufferGetSampleTimingInfoArray(src, count, ti, &count) == noErr) {
        for (CMItemCount i = 0; i < count; i++) {
            if (CMTIME_IS_NUMERIC(ti[i].presentationTimeStamp)) {
                CMTime shifted = CMTimeSubtract(ti[i].presentationTimeStamp, base);
                ti[i].presentationTimeStamp = CMTimeCompare(shifted, kCMTimeZero) < 0 ? kCMTimeZero : shifted;
            }
            if (CMTIME_IS_NUMERIC(ti[i].decodeTimeStamp)) {
                CMTime shifted = CMTimeSubtract(ti[i].decodeTimeStamp, base);
                ti[i].decodeTimeStamp = CMTimeCompare(shifted, kCMTimeZero) < 0 ? kCMTimeZero : shifted;
            }
        }
        CMSampleBufferCreateCopyWithNewTiming(kCFAllocatorDefault, src, count, ti, &out);
    }
    free(ti);
    return out;
}

static CMSampleBufferRef rc_make_pcm_sbuf(const int16_t *stereo_pcm, uint32_t frames, uint64_t frame_offset,
                                          CMAudioFormatDescriptionRef fmt) {
    size_t bytes = (size_t)frames * 2u * sizeof(int16_t);
    CMBlockBufferRef block = NULL;
    if (CMBlockBufferCreateWithMemoryBlock(kCFAllocatorDefault, NULL, bytes, kCFAllocatorDefault, NULL, 0, bytes,
                                           kCMBlockBufferAssureMemoryNowFlag, &block) != noErr || !block) {
        return NULL;
    }
    if (CMBlockBufferReplaceDataBytes(stereo_pcm, block, 0, bytes) != noErr) {
        CFRelease(block);
        return NULL;
    }
    CMSampleBufferRef sbuf = NULL;
    CMSampleTimingInfo ti = {
        .duration = CMTimeMake(1, RC_AUD_RATE),
        .presentationTimeStamp = CMTimeMake((int64_t)frame_offset, RC_AUD_RATE),
        .decodeTimeStamp = kCMTimeInvalid,
    };
    size_t sample_size = 2u * sizeof(int16_t);
    OSStatus st = CMSampleBufferCreateReady(kCFAllocatorDefault, block, fmt, (CMItemCount)frames, 1, &ti, 1, &sample_size, &sbuf);
    CFRelease(block);
    if (st != noErr) return NULL;
    return sbuf;
}

bool dm_replay_clip_save(const char *out_mp4_path, void (*done)(void *ctx, const char *path, int ok), void *ctx) {
    if (!dm_replay_clip_enabled() || !out_mp4_path || !out_mp4_path[0]) return false;
    int expected = 0;
    if (!atomic_compare_exchange_strong_explicit(&g_rc_saving, &expected, 1, memory_order_acq_rel, memory_order_relaxed)) {
        return false;
    }
    NSString *outPath = [NSString stringWithUTF8String:out_mp4_path];
    if (!outPath.length) {
        atomic_store_explicit(&g_rc_saving, 0, memory_order_release);
        return false;
    }

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        @autoreleasepool {
            int ok = 0;
            // Flush pending encodes queued before save started.
            dispatch_sync(rc_enc_queue(), ^{
                if (g_rc_vt) VTCompressionSessionCompleteFrames(g_rc_vt, kCMTimeInvalid);
            });

            NSMutableArray *vSamples = nil;
            uint64_t base_pts_ns = 0;
            int16_t *aud_pcm = NULL;
            uint32_t aud_frames = 0;
            CMFormatDescriptionRef videoFmt = NULL;

            pthread_mutex_lock(&g_rc_mu);
            if (g_rc_count >= RC_MIN_FRAMES) {
                int last_idx = (g_rc_head + g_rc_count - 1) % RC_RING_MAX;
                uint64_t end_pts = g_rc_ring[last_idx].pts_ns;
                uint64_t start_cutoff = end_pts > RC_SAVE_NS ? end_pts - RC_SAVE_NS : 0;

                int start_rel = -1;
                for (int i = 0; i < g_rc_count; i++) {
                    int idx = (g_rc_head + i) % RC_RING_MAX;
                    if (g_rc_ring[idx].is_key && g_rc_ring[idx].pts_ns >= start_cutoff) {
                        start_rel = i;
                        break;
                    }
                }
                if (start_rel < 0) {
                    for (int i = 0; i < g_rc_count; i++) {
                        int idx = (g_rc_head + i) % RC_RING_MAX;
                        if (g_rc_ring[idx].is_key) { start_rel = i; break; }
                    }
                }
                if (start_rel >= 0 && (g_rc_count - start_rel) >= RC_MIN_FRAMES) {
                    int first_idx = (g_rc_head + start_rel) % RC_RING_MAX;
                    base_pts_ns = g_rc_ring[first_idx].pts_ns;
                    uint64_t a0 = g_rc_ring[first_idx].aud_write;
                    uint64_t a1 = g_rc_ring[last_idx].aud_write;

                    int n = g_rc_count - start_rel;
                    vSamples = [NSMutableArray arrayWithCapacity:(NSUInteger)n];
                    for (int i = 0; i < n; i++) {
                        int idx = (g_rc_head + start_rel + i) % RC_RING_MAX;
                        CMSampleBufferRef sb = g_rc_ring[idx].sbuf;
                        if (!sb) continue;
                        if (!videoFmt) {
                            videoFmt = CMSampleBufferGetFormatDescription(sb);
                            if (videoFmt) CFRetain(videoFmt);
                        }
                        CFRetain(sb);
                        [vSamples addObject:(__bridge_transfer id)sb];
                    }

                    int16_t *ring = atomic_load_explicit(&g_rc_aud_ring, memory_order_acquire);
                    uint64_t cur_w = atomic_load_explicit(&g_rc_aud_write, memory_order_acquire);
                    if (ring && a1 > a0) {
                        uint64_t oldest_valid = cur_w > RC_AUD_FRAMES ? cur_w - RC_AUD_FRAMES : 0;
                        if (a0 < oldest_valid) a0 = oldest_valid;
                        if (a1 > cur_w) a1 = cur_w;
                        if (a1 > a0) {
                            aud_frames = (uint32_t)(a1 - a0);
                            aud_pcm = (int16_t *)malloc((size_t)aud_frames * 2u * sizeof(int16_t));
                            if (aud_pcm) {
                                uint64_t r0 = a0 % RC_AUD_FRAMES;
                                uint64_t first_chunk = RC_AUD_FRAMES - r0;
                                if (first_chunk > aud_frames) first_chunk = aud_frames;
                                memcpy(aud_pcm, ring + r0 * 2u, (size_t)first_chunk * 2u * sizeof(int16_t));
                                uint64_t rem = aud_frames - first_chunk;
                                if (rem > 0) {
                                    memcpy(aud_pcm + first_chunk * 2u, ring, (size_t)rem * 2u * sizeof(int16_t));
                                }
                            } else {
                                aud_frames = 0;
                            }
                        }
                    }
                }
            }
            pthread_mutex_unlock(&g_rc_mu);

            NSString *partPath = [outPath stringByAppendingString:@".part.mp4"];
            if (vSamples.count >= RC_MIN_FRAMES && videoFmt) {
                unlink(partPath.fileSystemRepresentation);
                NSError *err = nil;
                AVAssetWriter *writer = [AVAssetWriter assetWriterWithURL:[NSURL fileURLWithPath:partPath]
                                                                 fileType:AVFileTypeMPEG4
                                                                    error:&err];
                if (writer && !err) {
                    AVAssetWriterInput *vIn = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo
                                                                                 outputSettings:nil
                                                                               sourceFormatHint:videoFmt];
                    vIn.expectsMediaDataInRealTime = NO;
                    if ([writer canAddInput:vIn]) [writer addInput:vIn];

                    AVAssetWriterInput *aIn = nil;
                    CMAudioFormatDescriptionRef pcmFmt = NULL;
                    if (aud_pcm && aud_frames > 0) {
                        AudioStreamBasicDescription asbd = {
                            .mSampleRate = RC_AUD_RATE,
                            .mFormatID = kAudioFormatLinearPCM,
                            .mFormatFlags = kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
                            .mBytesPerPacket = 4,
                            .mFramesPerPacket = 1,
                            .mBytesPerFrame = 4,
                            .mChannelsPerFrame = 2,
                            .mBitsPerChannel = 16,
                        };
                        if (CMAudioFormatDescriptionCreate(kCFAllocatorDefault, &asbd, 0, NULL, 0, NULL, NULL, &pcmFmt) == noErr) {
                            NSDictionary *aSettings = @{
                                AVFormatIDKey: @(kAudioFormatMPEG4AAC),
                                AVSampleRateKey: @(RC_AUD_RATE),
                                AVNumberOfChannelsKey: @2,
                                AVEncoderBitRateKey: @128000,
                            };
                            AVAssetWriterInput *cand = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeAudio
                                                                                          outputSettings:aSettings];
                            cand.expectsMediaDataInRealTime = NO;
                            if ([writer canAddInput:cand]) {
                                [writer addInput:cand];
                                aIn = cand;
                            }
                        }
                    }

                    if ([writer startWriting]) {
                        [writer startSessionAtSourceTime:kCMTimeZero];
                        dispatch_group_t grp = dispatch_group_create();
                        dispatch_queue_t mux_q = dispatch_queue_create("nx18.replay.mux", DISPATCH_QUEUE_SERIAL);
                        BOOL hasAudio = (aIn != nil && pcmFmt != NULL);

                        dispatch_group_enter(grp);
                        if (hasAudio) dispatch_group_enter(grp);

                        __block NSUInteger vi = 0;
                        __block uint32_t af = 0;
                        __block BOOL vDone = NO;
                        __block BOOL aDone = !hasAudio;
                        __block BOOL muxFailed = NO;

                        void (^finishVideo)(void) = ^{
                            if (vDone) return;
                            vDone = YES;
                            if (writer.status == AVAssetWriterStatusWriting) [vIn markAsFinished];
                            dispatch_group_leave(grp);
                        };
                        void (^finishAudio)(void) = ^{
                            if (aDone) return;
                            aDone = YES;
                            if (aIn && writer.status == AVAssetWriterStatusWriting) [aIn markAsFinished];
                            dispatch_group_leave(grp);
                        };

                        [vIn requestMediaDataWhenReadyOnQueue:mux_q usingBlock:^{
                            if (vDone) return;
                            if (writer.status != AVAssetWriterStatusWriting) muxFailed = YES;
                            while (!muxFailed && vIn.readyForMoreMediaData && vi < vSamples.count) {
                                CMSampleBufferRef raw = (__bridge CMSampleBufferRef)vSamples[vi++];
                                CMSampleBufferRef rebased = rc_rebase_sbuf(raw, base_pts_ns);
                                if (rebased) {
                                    BOOL appended = [vIn appendSampleBuffer:rebased];
                                    CFRelease(rebased);
                                    if (!appended || writer.status != AVAssetWriterStatusWriting) {
                                        muxFailed = YES;
                                        break;
                                    }
                                }
                            }
                            if (muxFailed) {
                                finishVideo();
                                finishAudio();
                            } else if (vi >= vSamples.count) {
                                finishVideo();
                            }
                        }];

                        if (hasAudio) {
                            [aIn requestMediaDataWhenReadyOnQueue:mux_q usingBlock:^{
                                if (aDone) return;
                                if (writer.status != AVAssetWriterStatusWriting) muxFailed = YES;
                                while (!muxFailed && aIn.readyForMoreMediaData && af < aud_frames) {
                                    uint32_t chunk = aud_frames - af;
                                    if (chunk > 1024) chunk = 1024;
                                    CMSampleBufferRef sb = rc_make_pcm_sbuf(aud_pcm + (size_t)af * 2u, chunk, af, pcmFmt);
                                    if (sb) {
                                        BOOL appended = [aIn appendSampleBuffer:sb];
                                        CFRelease(sb);
                                        if (!appended || writer.status != AVAssetWriterStatusWriting) {
                                            muxFailed = YES;
                                            break;
                                        }
                                    }
                                    af += chunk;
                                }
                                if (muxFailed) {
                                    finishAudio();
                                    finishVideo();
                                } else if (af >= aud_frames) {
                                    finishAudio();
                                }
                            }];
                        }

                        dispatch_group_wait(grp, DISPATCH_TIME_FOREVER);
                        dispatch_semaphore_t fin = dispatch_semaphore_create(0);
                        [writer finishWritingWithCompletionHandler:^{
                            dispatch_semaphore_signal(fin);
                        }];
                        dispatch_semaphore_wait(fin, DISPATCH_TIME_FOREVER);
                        if (!muxFailed && writer.status == AVAssetWriterStatusCompleted) {
                            if (rename(partPath.fileSystemRepresentation, outPath.fileSystemRepresentation) == 0) {
                                ok = 1;
                            } else {
                                unlink(partPath.fileSystemRepresentation);
                            }
                        } else {
                            unlink(partPath.fileSystemRepresentation);
                        }
                    }
                    if (pcmFmt) CFRelease(pcmFmt);
                }
            }

            if (videoFmt) CFRelease(videoFmt);
            free(aud_pcm);
            atomic_store_explicit(&g_rc_saving, 0, memory_order_release);

            if (done) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    done(ctx, outPath.fileSystemRepresentation, ok);
                });
            }
        }
    });
    return true;
}
