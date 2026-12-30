// 30-second instant replay clip engine:
// - Lock-free 32s 48kHz stereo PCM16 audio ring (zero malloc/locks/ObjC on RT tap).
// - Lazy hardware HEVC VTCompressionSession (4 Mbps, RealTime, no B-frames, 1s GOP).
// - 31s GOP-aligned CMSampleBuffer ring (max 1024 entries).
// - Atomic AVAssetWriter MP4 export (HEVC passthrough + AAC 48kHz 2ch 128kbps).
#import <AVFoundation/AVFoundation.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>
#import <VideoToolbox/VideoToolbox.h>

#include "replay_clip.h"
#include "dm_line.h"
#include <pthread.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

__asm__(".linker_option \"-framework\", \"AVFoundation\"");
__asm__(".linker_option \"-framework\", \"VideoToolbox\"");
__asm__(".linker_option \"-framework\", \"CoreMedia\"");
__asm__(".linker_option \"-framework\", \"CoreVideo\"");

enum {
    RC_AUD_RATE = 48000,
    RC_AUD_SECONDS = 32,
    RC_AUD_FRAMES = RC_AUD_RATE * RC_AUD_SECONDS, // 1,536,000 stereo frames (~6.1 MB)
    RC_RING_MAX = 1024,
    RC_MIN_FRAMES = 15,
    RC_BITRATE = 4000000,
};

static const uint64_t RC_MIN_FRAME_GAP_NS = 32000000ULL;    // <= 30 fps
static const uint64_t RC_KEEP_NS = 31000000000ULL;          // 31 s ring retention
static const uint64_t RC_SAVE_NS = 30000000000ULL;          // 30 s clip export window

typedef int16_t *rc_s16_ptr_t;

DM_LINE(_Atomic int, g_rc_enabled, -1);
#define g_rc_enabled (g_rc_enabled_line_.g_rc_enabled)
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
DM_LINE(_Atomic rc_s16_ptr_t, g_rc_aud_ring, NULL);
#define g_rc_aud_ring (g_rc_aud_ring_line_.g_rc_aud_ring)
DM_LINE(_Atomic uint32_t, g_rc_aud_init, 0);
#define g_rc_aud_init (g_rc_aud_init_line_.g_rc_aud_init)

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

DM_LINE(pthread_mutex_t, g_rc_mu, PTHREAD_MUTEX_INITIALIZER);
#define g_rc_mu (g_rc_mu_line_.g_rc_mu)
static rc_entry_t g_rc_ring[RC_RING_MAX];
static int g_rc_head;
static int g_rc_count;

// Encoder state (owned strictly by g_rc_enc_q)
static dispatch_queue_t g_rc_enc_q;
static pthread_once_t g_rc_q_once = PTHREAD_ONCE_INIT;
static VTCompressionSessionRef g_rc_vt;
static int g_rc_vt_w;
static int g_rc_vt_h;

static void rc_init_queues(void) {
    dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0);
    g_rc_enc_q = dispatch_queue_create("nx18.replay.enc", attr);
}

static dispatch_queue_t rc_enc_queue(void) {
    pthread_once(&g_rc_q_once, rc_init_queues);
    return g_rc_enc_q;
}

bool dm_replay_clip_enabled(void) {
    int v = atomic_load_explicit(&g_rc_enabled, memory_order_relaxed);
    if (v >= 0) return v != 0;
    const char *e = getenv("DM_REPLAY_BUFFER");
    int en = !(e && e[0] == '0' && e[1] == '\0');
    atomic_store_explicit(&g_rc_enabled, en, memory_order_relaxed);
    return en != 0;
}

bool dm_replay_clip_available(void) {
    if (!dm_replay_clip_enabled()) return false;
    return atomic_load_explicit(&g_rc_vframes, memory_order_acquire) >= RC_MIN_FRAMES;
}

bool dm_replay_clip_want_frame(uint64_t now_ns) {
    if (!dm_replay_clip_enabled()) return false;
    if (atomic_load_explicit(&g_rc_saving, memory_order_relaxed) != 0) return false;
    if (atomic_load_explicit(&g_rc_inflight, memory_order_relaxed) >= 2) return false;
    uint64_t last = atomic_load_explicit(&g_rc_last_submit_ns, memory_order_relaxed);
    if (last != 0 && now_ns >= last && (now_ns - last) < RC_MIN_FRAME_GAP_NS) return false;
    return true;
}

bool dm_replay_clip_try_begin_frame(uint64_t now_ns) {
    if (!dm_replay_clip_enabled()) return false;
    if (atomic_load_explicit(&g_rc_saving, memory_order_relaxed) != 0) return false;
    int inf = atomic_load_explicit(&g_rc_inflight, memory_order_relaxed);
    while (inf < 2) {
        if (atomic_compare_exchange_weak_explicit(&g_rc_inflight, &inf, inf + 1, memory_order_acq_rel, memory_order_relaxed)) {
            uint64_t last = atomic_load_explicit(&g_rc_last_submit_ns, memory_order_relaxed);
            if (last != 0 && now_ns >= last && (now_ns - last) < RC_MIN_FRAME_GAP_NS) {
                atomic_fetch_sub_explicit(&g_rc_inflight, 1, memory_order_release);
                return false;
            }
            atomic_store_explicit(&g_rc_last_submit_ns, now_ns, memory_order_relaxed);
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

static inline int16_t rc_clamp_s16(int32_t v) {
    if (v > 32767) return 32767;
    if (v < -32768) return -32768;
    return (int16_t)v;
}

// Realtime audio tap: zero malloc, zero locks, zero ObjC.
void dm_replay_clip_tap_audio(const int16_t *pcm, uint32_t frames, uint32_t channels) {
    int16_t *ring = atomic_load_explicit(&g_rc_aud_ring, memory_order_acquire);
    if (!ring || !pcm || frames == 0 || channels == 0) return;
    uint64_t w = atomic_load_explicit(&g_rc_aud_write, memory_order_relaxed);
    if (channels == 2) {
        for (uint32_t i = 0; i < frames; i++) {
            uint64_t idx = (w + i) % RC_AUD_FRAMES;
            ring[idx * 2u + 0u] = pcm[i * 2u + 0u];
            ring[idx * 2u + 1u] = pcm[i * 2u + 1u];
        }
    } else if (channels >= 6) {
        // Fold L, R, C, LFE, Ls, Rs -> stereo using fixed-point 724/1024 (~0.707)
        for (uint32_t i = 0; i < frames; i++) {
            const int16_t *f = pcm + (size_t)i * channels;
            int32_t l = (int32_t)f[0];
            int32_t r = (int32_t)f[1];
            int32_t c = ((int32_t)f[2] * 724) >> 10;
            int32_t ls = ((int32_t)f[4] * 724) >> 10;
            int32_t rs = ((int32_t)f[5] * 724) >> 10;
            uint64_t idx = (w + i) % RC_AUD_FRAMES;
            ring[idx * 2u + 0u] = rc_clamp_s16(l + c + ls);
            ring[idx * 2u + 1u] = rc_clamp_s16(r + c + rs);
        }
    } else if (channels == 1) {
        for (uint32_t i = 0; i < frames; i++) {
            uint64_t idx = (w + i) % RC_AUD_FRAMES;
            int16_t s = pcm[i];
            ring[idx * 2u + 0u] = s;
            ring[idx * 2u + 1u] = s;
        }
    } else {
        for (uint32_t i = 0; i < frames; i++) {
            uint64_t idx = (w + i) % RC_AUD_FRAMES;
            ring[idx * 2u + 0u] = pcm[(size_t)i * channels + 0u];
            ring[idx * 2u + 1u] = pcm[(size_t)i * channels + 1u];
        }
    }
    atomic_store_explicit(&g_rc_aud_write, w + frames, memory_order_release);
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
}

static bool rc_vt_ensure_on_q(int width, int height) {
    if (g_rc_vt && g_rc_vt_w == width && g_rc_vt_h == height) return true;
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
    int bitrate = RC_BITRATE;
    CFNumberRef br = CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &bitrate);
    if (br) { VTSessionSetProperty(sess, kVTCompressionPropertyKey_AverageBitRate, br); CFRelease(br); }
    double max_gop_s = 1.0;
    CFNumberRef gop = CFNumberCreate(kCFAllocatorDefault, kCFNumberDoubleType, &max_gop_s);
    if (gop) { VTSessionSetProperty(sess, kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, gop); CFRelease(gop); }
    int fps = 30;
    CFNumberRef fpsn = CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &fps);
    if (fpsn) { VTSessionSetProperty(sess, kVTCompressionPropertyKey_ExpectedFrameRate, fpsn); CFRelease(fpsn); }
    VTCompressionSessionPrepareToEncodeFrames(sess);

    g_rc_vt = sess;
    g_rc_vt_w = width;
    g_rc_vt_h = height;
    return true;
}

void dm_replay_clip_submit_bgra(const void *bgra, int width, int height, size_t bytes_per_row, uint64_t pts_ns) {
    if (!bgra || width <= 0 || height <= 0 || bytes_per_row < (size_t)width * 4u) {
        dm_replay_clip_cancel_frame();
        return;
    }
    if (!dm_replay_clip_enabled()) {
        dm_replay_clip_cancel_frame();
        return;
    }
    uint64_t aud_w = atomic_load_explicit(&g_rc_aud_write, memory_order_acquire);

    // Copy into CVPixelBuffer immediately so the caller's Metal shared buffer can be released.
    CVPixelBufferRef pb = NULL;
    NSDictionary *attrs = @{
        (__bridge NSString *)kCVPixelBufferIOSurfacePropertiesKey: @{},
    };
    CVReturn cr = CVPixelBufferCreate(
        kCFAllocatorDefault,
        (size_t)width,
        (size_t)height,
        kCVPixelFormatType_32BGRA,
        (__bridge CFDictionaryRef)attrs,
        &pb
    );
    if (cr != kCVReturnSuccess || !pb) {
        dm_replay_clip_cancel_frame();
        return;
    }
    if (CVPixelBufferLockBaseAddress(pb, 0) != kCVReturnSuccess) {
        CFRelease(pb);
        dm_replay_clip_cancel_frame();
        return;
    }
    uint8_t *dst = (uint8_t *)CVPixelBufferGetBaseAddress(pb);
    size_t dst_bpr = CVPixelBufferGetBytesPerRow(pb);
    size_t row_bytes = (size_t)width * 4u;
    const uint8_t *src = (const uint8_t *)bgra;
    if (dst_bpr == bytes_per_row && bytes_per_row == row_bytes) {
        memcpy(dst, src, row_bytes * (size_t)height);
    } else {
        for (int y = 0; y < height; y++) {
            memcpy(dst + (size_t)y * dst_bpr, src + (size_t)y * bytes_per_row, row_bytes);
        }
    }
    CVPixelBufferUnlockBaseAddress(pb, 0);

    dispatch_async(rc_enc_queue(), ^{
        @autoreleasepool {
            if (rc_vt_ensure_on_q(width, height)) {
                rc_frame_meta_t *meta = (rc_frame_meta_t *)malloc(sizeof(rc_frame_meta_t));
                if (meta) {
                    meta->pts_ns = pts_ns;
                    meta->aud_write = aud_w;
                    CMTime pts = CMTimeMake((int64_t)(pts_ns / 1000ULL), 1000000);
                    VTEncodeInfoFlags flags = 0;
                    OSStatus st = VTCompressionSessionEncodeFrame(g_rc_vt, pb, pts, kCMTimeInvalid, NULL, meta, &flags);
                    if (st != noErr) free(meta);
                }
            }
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

                        dispatch_group_enter(grp);
                        __block NSUInteger vi = 0;
                        [vIn requestMediaDataWhenReadyOnQueue:mux_q usingBlock:^{
                            while (vIn.readyForMoreMediaData && vi < vSamples.count) {
                                CMSampleBufferRef raw = (__bridge CMSampleBufferRef)vSamples[vi++];
                                CMSampleBufferRef rebased = rc_rebase_sbuf(raw, base_pts_ns);
                                if (rebased) {
                                    [vIn appendSampleBuffer:rebased];
                                    CFRelease(rebased);
                                }
                            }
                            if (vi >= vSamples.count) {
                                [vIn markAsFinished];
                                dispatch_group_leave(grp);
                            }
                        }];

                        if (aIn && pcmFmt) {
                            dispatch_group_enter(grp);
                            __block uint32_t af = 0;
                            [aIn requestMediaDataWhenReadyOnQueue:mux_q usingBlock:^{
                                while (aIn.readyForMoreMediaData && af < aud_frames) {
                                    uint32_t chunk = aud_frames - af;
                                    if (chunk > 1024) chunk = 1024;
                                    CMSampleBufferRef sb = rc_make_pcm_sbuf(aud_pcm + (size_t)af * 2u, chunk, af, pcmFmt);
                                    if (sb) {
                                        [aIn appendSampleBuffer:sb];
                                        CFRelease(sb);
                                    }
                                    af += chunk;
                                }
                                if (af >= aud_frames) {
                                    [aIn markAsFinished];
                                    dispatch_group_leave(grp);
                                }
                            }];
                        }

                        dispatch_group_wait(grp, DISPATCH_TIME_FOREVER);
                        dispatch_semaphore_t fin = dispatch_semaphore_create(0);
                        [writer finishWritingWithCompletionHandler:^{
                            dispatch_semaphore_signal(fin);
                        }];
                        dispatch_semaphore_wait(fin, DISPATCH_TIME_FOREVER);
                        if (writer.status == AVAssetWriterStatusCompleted) {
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
