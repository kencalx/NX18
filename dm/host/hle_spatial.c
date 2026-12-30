// Discrete 5.1 Spatial Audio via Apple's AUSpatialMixer (Personalized HRTF on headphones,
// crosstalk-cancelled virtual surround on built-in speakers) with lock-free Bowser DSP tiering.
//
// Design invariants:
// - Real-time safety: dm_spatial_render_s16 runs on the Core Audio I/O thread with zero allocations,
//   zero locks, zero Objective-C calls, zero AudioUnitSetProperty calls, and zero logging.
// - Empirical LFE calibration: AUSpatialMixer in AmbienceBed + MPEG_5_1_A applies a +10 dB (3.14x)
//   theatrical LFE boost and HRTF phase filtering. Switch titles author LFE at 0 dBFS expecting
//   audren's -12 dB (8224 / 32768) reference weight. We zero bus channel 3 (LFE) going into
//   AUSpatialMixer and sum LFE * (8224 / 32768) dual-mono phase-coherently post-render.
// - Zero-cost stereo fast path: when C | LFE | BL | BR are all zero for more than tail_need chunks
//   (16 in FULL, 2 in LIGHT), AudioUnitRender is skipped and [FL, FR] pass through directly (~0.15 us).
// - Bowser lock-free co-pilot: never wakes Bowser from 0 Hz Cold Sleep; steps aside via a 32-frame
//   (0.67 ms) click-free crossfade to NEON 6->2 fold on thermal >= 2, Low Power Mode, Battery Saver,
//   or recent underrun while keeping guest channel count at 6 so Wwise/FMOD never rebuild sinks.
#include "spatial_audio.h"
#include "front.h"
#include "dm_gov.h"
#include "dm_spin.h"
#include "dm_line.h"
#include "hle.h"
#include <AudioToolbox/AudioToolbox.h>
#include <TargetConditionals.h>
#if !TARGET_OS_IPHONE
#include <CoreAudio/CoreAudio.h>
#endif
#include <dispatch/dispatch.h>
#include <math.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#if defined(__aarch64__)
#include <arm_neon.h>
#endif

// Weak hooks so standalone C tests can link hle_spatial.c without the full host/front end.
__attribute__((weak)) int dm_low_power_now(void) { return 0; }
__attribute__((weak)) int front_env_copy(const char *name, char *out, size_t cap) {
    const char *e = getenv(name);
    if (cap) strlcpy(out, e ? e : "", cap);
    return e != NULL;
}
__attribute__((weak)) void dm_audio_route_changed(void) {}

// 128-byte cache-line isolated shared globals (line128.py / --audit-shared --strict).
DM_LINE(_Atomic int, g_sp_mode, -1);
#define g_sp_mode (g_sp_mode_line_.g_sp_mode)
DM_LINE(_Atomic int, g_sp_ios_port, DM_SP_PORT_SPEAKERS);
#define g_sp_ios_port (g_sp_ios_port_line_.g_sp_ios_port)
DM_LINE(_Atomic int, g_sp_last_port, DM_SP_PORT_UNKNOWN);
#define g_sp_last_port (g_sp_last_port_line_.g_sp_last_port)
DM_LINE(_Atomic int, g_sp_power_hold, 0);
#define g_sp_power_hold (g_sp_power_hold_line_.g_sp_power_hold)
DM_LINE(_Atomic int, g_sp_why, DM_SP_WHY_NONE);
#define g_sp_why (g_sp_why_line_.g_sp_why)
DM_LINE(_Atomic int, g_sp_logged_cfg, -1);
#define g_sp_logged_cfg (g_sp_logged_cfg_line_.g_sp_logged_cfg)

enum { SP_MAX_FRAMES = 256, SP_BLOCK = 128 };

typedef struct {
    UInt32 mNumberBuffers;
    AudioBuffer mBuffers[2];
} sp_abl2;

struct dm_spatial_ctx {
    AudioUnit mixer;
    double sample_rate;
    int out_type;           // kSpatialMixerOutputType_Headphones (1) or BuiltInSpeakers (2)
    int head_tracked;       // 0 or 1
    int personalized;       // 1 if Apple Personalized Spatial Audio HRTF is active
    uint32_t silent_tail;   // consecutive chunks with C | LFE | BL | BR == 0
    int was_bypass;         // 1 if previous chunk used BYPASS_2C stereo fold
    int was_silent_bypass;  // 1 if previous chunk used silent-surround front-LR passthrough
    Float64 sample_time;
    const float *pull_ptrs[6];
    unsigned pull_frames;
    _Alignas(64) float in_ch[6][SP_MAX_FRAMES];
    _Alignas(64) float lfe_scaled[SP_MAX_FRAMES];
    _Alignas(64) float out_l[SP_MAX_FRAMES];
    _Alignas(64) float out_r[SP_MAX_FRAMES];
    _Alignas(64) int16_t fold_lr[SP_MAX_FRAMES * 2];
};

static int sp_parse_mode(const char *s) {
    if (!s || !*s) return DM_SP_MODE_AUTO;
    if (!strcasecmp(s, "off") || !strcmp(s, "0")) return DM_SP_MODE_OFF;
    if (!strcasecmp(s, "fixed")) return DM_SP_MODE_FIXED;
    if (!strcasecmp(s, "tracked")) return DM_SP_MODE_TRACKED;
    if (!strcasecmp(s, "auto") || !strcmp(s, "1") || !strcasecmp(s, "on")) return DM_SP_MODE_AUTO;
    return DM_SP_MODE_AUTO;
}

int dm_spatial_mode_now(void) {
    int m = atomic_load_explicit(&g_sp_mode, memory_order_relaxed);
    if (m < 0) {
        char buf[32] = {0};
        (void)front_env_copy("DM_SPATIAL_AUDIO", buf, sizeof buf);
        m = sp_parse_mode(buf);
        int exp = -1;
        if (!atomic_compare_exchange_strong_explicit(&g_sp_mode, &exp, m, memory_order_acq_rel, memory_order_relaxed)) {
            m = exp;
        }
    }
    return m;
}

void dm_spatial_ios_route_set(int port_kind) {
    if (port_kind < DM_SP_PORT_UNKNOWN || port_kind > DM_SP_PORT_MULTICHANNEL) port_kind = DM_SP_PORT_UNKNOWN;
    atomic_store_explicit(&g_sp_ios_port, port_kind, memory_order_relaxed);
}

int dm_spatial_ios_port_now(void) {
    return atomic_load_explicit(&g_sp_ios_port, memory_order_relaxed);
}

int dm_spatial_mac_port_kind(uint32_t device_id, int hw_ch) {
    if (hw_ch >= 6) return DM_SP_PORT_MULTICHANNEL;
#if !TARGET_OS_IPHONE
    AudioDeviceID d = (AudioDeviceID)device_id;
    if (d == kAudioObjectUnknown) return DM_SP_PORT_UNKNOWN;
    UInt32 tt = 0, sz = sizeof tt;
    AudioObjectPropertyAddress pa = {
        kAudioDevicePropertyTransportType,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    if (AudioObjectGetPropertyData(d, &pa, 0, NULL, &sz, &tt)) return DM_SP_PORT_UNKNOWN;
    if (tt == kAudioDeviceTransportTypeBluetooth || tt == kAudioDeviceTransportTypeBluetoothLE) {
        return DM_SP_PORT_HEADPHONES;
    }
    if (tt == kAudioDeviceTransportTypeBuiltIn || tt == kAudioDeviceTransportTypeUSB) {
        // Check data source first (macOS built-in jack reports 'hdpn' when headphones are plugged in).
        UInt32 ds = 0;
        sz = sizeof ds;
        AudioObjectPropertyAddress da = {
            kAudioDevicePropertyDataSource,
            kAudioObjectPropertyScopeOutput,
            kAudioObjectPropertyElementMain
        };
        if (!AudioObjectGetPropertyData(d, &da, 0, NULL, &sz, &ds)) {
            if (ds == 'hdpn') return DM_SP_PORT_HEADPHONES;
            if (ds == 'ispk') return DM_SP_PORT_SPEAKERS;
        }
        // Inspect the first output stream's terminal type.
        AudioObjectPropertyAddress sa = {
            kAudioDevicePropertyStreams,
            kAudioObjectPropertyScopeOutput,
            kAudioObjectPropertyElementMain
        };
        UInt32 ssz = 0;
        if (!AudioObjectGetPropertyDataSize(d, &sa, 0, NULL, &ssz) && ssz >= sizeof(AudioStreamID)) {
            AudioStreamID streams[8];
            if (ssz > sizeof streams) ssz = sizeof streams;
            if (!AudioObjectGetPropertyData(d, &sa, 0, NULL, &ssz, streams) && ssz >= sizeof(AudioStreamID)) {
                UInt32 term = 0;
                sz = sizeof term;
                AudioObjectPropertyAddress ta = {
                    kAudioStreamPropertyTerminalType,
                    kAudioObjectPropertyScopeGlobal,
                    kAudioObjectPropertyElementMain
                };
                if (!AudioObjectGetPropertyData(streams[0], &ta, 0, NULL, &sz, &term)) {
                    if (term == kAudioStreamTerminalTypeHeadphones ||
                        term == kAudioStreamTerminalTypeHeadsetMicrophone ||
                        term == 'hdpn') {
                        return DM_SP_PORT_HEADPHONES;
                    }
                    if (term == kAudioStreamTerminalTypeSpeaker) {
                        return DM_SP_PORT_SPEAKERS;
                    }
                }
            }
        }
        return (tt == kAudioDeviceTransportTypeBuiltIn) ? DM_SP_PORT_SPEAKERS : DM_SP_PORT_HEADPHONES;
    }
    return DM_SP_PORT_UNKNOWN;
#else
    (void)device_id;
    return DM_SP_PORT_UNKNOWN;
#endif
}

int dm_spatial_want_6ch(int port_kind) {
    if (port_kind == DM_SP_PORT_MULTICHANNEL) return 1;
    int mode = dm_spatial_mode_now();
    if (mode == DM_SP_MODE_OFF) return 0;
    if (mode == DM_SP_MODE_AUTO) {
#if TARGET_OS_IPHONE
        return port_kind == DM_SP_PORT_HEADPHONES_SYS_SPATIAL;
#else
        return port_kind == DM_SP_PORT_HEADPHONES_SYS_SPATIAL || port_kind == DM_SP_PORT_HEADPHONES;
#endif
    }
    // DM_SP_MODE_FIXED or DM_SP_MODE_TRACKED
    return port_kind == DM_SP_PORT_HEADPHONES_SYS_SPATIAL ||
           port_kind == DM_SP_PORT_HEADPHONES ||
           port_kind == DM_SP_PORT_SPEAKERS;
}

static int sp_compute_target(int mode, int port_kind, int *out_type, int *head_tracked) {
    *out_type = (int)kSpatialMixerOutputType_Headphones;
    *head_tracked = 0;
    if (port_kind == DM_SP_PORT_MULTICHANNEL) return 0;
    if (mode == DM_SP_MODE_OFF) return 0;
    if (port_kind == DM_SP_PORT_HEADPHONES_SYS_SPATIAL) {
        *out_type = (int)kSpatialMixerOutputType_Headphones;
        *head_tracked = (mode == DM_SP_MODE_FIXED) ? 0 : 1;
        return 1;
    }
    if (port_kind == DM_SP_PORT_HEADPHONES) {
#if TARGET_OS_IPHONE
        if (mode == DM_SP_MODE_AUTO) return 0;
#endif
        *out_type = (int)kSpatialMixerOutputType_Headphones;
        *head_tracked = (mode == DM_SP_MODE_FIXED) ? 0 : 1;
        return 1;
    }
    if (port_kind == DM_SP_PORT_SPEAKERS) {
        if (mode == DM_SP_MODE_AUTO) return 0;
        *out_type = (int)kSpatialMixerOutputType_BuiltInSpeakers;
        *head_tracked = 0;
        return 1;
    }
    return 0;
}

static int sp_inactive_why(int mode, int port_kind) {
    if (port_kind == DM_SP_PORT_MULTICHANNEL) return DM_SP_WHY_PASSTHROUGH_51;
    if (mode == DM_SP_MODE_OFF) return DM_SP_WHY_OFF;
    if (mode == DM_SP_MODE_AUTO) {
        if (port_kind == DM_SP_PORT_SPEAKERS) return DM_SP_WHY_SPEAKERS_STEREO;
#if TARGET_OS_IPHONE
        if (port_kind == DM_SP_PORT_HEADPHONES) return DM_SP_WHY_HEADPHONES_OFF;
#endif
    }
    return DM_SP_WHY_ROUTE_STEREO;
}

static int sp_active_why(const dm_spatial_ctx *ctx, int th, int pwr, int underrun_recent) {
    if (th >= 2) return DM_SP_WHY_HEAT;
    if (pwr == 1) return DM_SP_WHY_LOW_POWER;
    if (pwr == 2) return DM_SP_WHY_BATTERY;
    if (underrun_recent > 0) return DM_SP_WHY_UNDERRUN;
    if (ctx->out_type == (int)kSpatialMixerOutputType_BuiltInSpeakers) return DM_SP_WHY_ACTIVE_SPEAKERS;
    if (ctx->head_tracked) {
        return ctx->personalized ? DM_SP_WHY_ACTIVE_PERSONAL_TRACKED : DM_SP_WHY_ACTIVE_TRACKED;
    }
    return ctx->personalized ? DM_SP_WHY_ACTIVE_PERSONAL_FIXED : DM_SP_WHY_ACTIVE_FIXED;
}

int dm_spatial_power_hold_now(void) {
    return atomic_load_explicit(&g_sp_power_hold, memory_order_relaxed);
}

void dm_spatial_power_poll(void) {
    int hold = 0;
    if (dm_low_power_now() > 0) {
        hold = 1;
    } else {
        char p[32] = {0};
        if (front_env_copy("DM_PRESET", p, sizeof p) && !strcasecmp(p, "battery")) {
            hold = 2;
        }
    }
    atomic_store_explicit(&g_sp_power_hold, hold, memory_order_relaxed);
}

static void sp_route_kick(void *unused) {
    (void)unused;
    void (*fn)(void) = dm_audio_route_changed;
    if (fn) fn();
}

void dm_spatial_audio_set(const char *mode) {
    int m = sp_parse_mode(mode);
    atomic_store_explicit(&g_sp_mode, m, memory_order_release);
    dm_spatial_power_poll();
    int port = atomic_load_explicit(&g_sp_last_port, memory_order_relaxed);
    int ot = 0, ht = 0;
    if (!sp_compute_target(m, port, &ot, &ht)) {
        atomic_store_explicit(&g_sp_why, sp_inactive_why(m, port), memory_order_relaxed);
    }
    void (*fn)(void) = dm_audio_route_changed;
    if (fn) {
        dispatch_async_f(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), NULL, sp_route_kick);
    }
}

int dm_spatial_audio_why(void) {
    return atomic_load_explicit(&g_sp_why, memory_order_relaxed);
}

// ---------- AUSpatialMixer setup & lifecycle (never runs on RT thread) ----------

static OSStatus sp_input_cb(void *inRefCon, AudioUnitRenderActionFlags *ioActionFlags,
                            const AudioTimeStamp *inTimeStamp, UInt32 inBusNumber,
                            UInt32 inNumberFrames, AudioBufferList *ioData) {
    (void)ioActionFlags;
    (void)inTimeStamp;
    (void)inBusNumber;
    dm_spatial_ctx *ctx = (dm_spatial_ctx *)inRefCon;
    UInt32 nb = ioData->mNumberBuffers;
    if (nb > 6u) nb = 6u;
    unsigned copy_n = inNumberFrames < ctx->pull_frames ? inNumberFrames : ctx->pull_frames;
    for (UInt32 c = 0; c < nb; c++) {
        float *dst = (float *)ioData->mBuffers[c].mData;
        if (!dst) {
            ioData->mBuffers[c].mData = (void *)ctx->pull_ptrs[c];
            ioData->mBuffers[c].mDataByteSize = inNumberFrames * (UInt32)sizeof(float);
            continue;
        }
        if (copy_n) memcpy(dst, ctx->pull_ptrs[c], (size_t)copy_n * sizeof(float));
        if (copy_n < inNumberFrames) {
            memset(dst + copy_n, 0, (size_t)(inNumberFrames - copy_n) * sizeof(float));
        }
        ioData->mBuffers[c].mDataByteSize = inNumberFrames * (UInt32)sizeof(float);
    }
    return noErr;
}

static int sp_query_personalized(AudioUnit mixer) {
    UInt32 p = 0, sz = sizeof p;
    OSStatus st = AudioUnitGetProperty(mixer, kAudioUnitProperty_SpatialMixerAnyInputIsUsingPersonalizedHRTF,
                                       kAudioUnitScope_Global, 0, &p, &sz);
    return (!st && p != 0u) ? 1 : 0;
}

static dm_spatial_ctx *sp_open_mixer(int out_type, int head_tracked, double sample_rate) {
    AudioComponentDescription desc = {
        .componentType = kAudioUnitType_Mixer,
        .componentSubType = kAudioUnitSubType_SpatialMixer,
        .componentManufacturer = kAudioUnitManufacturer_Apple,
        .componentFlags = 0,
        .componentFlagsMask = 0
    };
    AudioComponent comp = AudioComponentFindNext(NULL, &desc);
    if (!comp) return NULL;
    dm_spatial_ctx *ctx = NULL;
    if (posix_memalign((void **)&ctx, 128, sizeof *ctx) != 0 || !ctx) return NULL;
    memset(ctx, 0, sizeof *ctx);
    OSStatus st = AudioComponentInstanceNew(comp, &ctx->mixer);
    if (st || !ctx->mixer) { free(ctx); return NULL; }

    ctx->sample_rate = sample_rate > 0.0 ? sample_rate : 48000.0;
    ctx->out_type = out_type;
    ctx->head_tracked = (out_type == (int)kSpatialMixerOutputType_Headphones && head_tracked) ? 1 : 0;

    UInt32 max_frames = SP_MAX_FRAMES;
    st = AudioUnitSetProperty(ctx->mixer, kAudioUnitProperty_MaximumFramesPerSlice,
                              kAudioUnitScope_Global, 0, &max_frames, sizeof max_frames);

    AudioStreamBasicDescription in_fmt = {
        .mSampleRate = ctx->sample_rate,
        .mFormatID = kAudioFormatLinearPCM,
        .mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
        .mBytesPerPacket = sizeof(float),
        .mFramesPerPacket = 1,
        .mBytesPerFrame = sizeof(float),
        .mChannelsPerFrame = 6,
        .mBitsPerChannel = 32
    };
    AudioStreamBasicDescription out_fmt = in_fmt;
    out_fmt.mChannelsPerFrame = 2;

    if (!st) st = AudioUnitSetProperty(ctx->mixer, kAudioUnitProperty_StreamFormat,
                                       kAudioUnitScope_Input, 0, &in_fmt, sizeof in_fmt);
    if (!st) st = AudioUnitSetProperty(ctx->mixer, kAudioUnitProperty_StreamFormat,
                                       kAudioUnitScope_Output, 0, &out_fmt, sizeof out_fmt);

    AudioChannelLayout in_lay = {.mChannelLayoutTag = kAudioChannelLayoutTag_MPEG_5_1_A};
    AudioChannelLayout out_lay = {.mChannelLayoutTag = kAudioChannelLayoutTag_Stereo};
    if (!st) st = AudioUnitSetProperty(ctx->mixer, kAudioUnitProperty_AudioChannelLayout,
                                       kAudioUnitScope_Input, 0, &in_lay, sizeof in_lay);
    if (!st) st = AudioUnitSetProperty(ctx->mixer, kAudioUnitProperty_AudioChannelLayout,
                                       kAudioUnitScope_Output, 0, &out_lay, sizeof out_lay);

    // AmbienceBed places the 6 discrete channels at standard ITU 5.1 positions around the listener.
    UInt32 src_mode = kSpatialMixerSourceMode_AmbienceBed;
    if (!st) st = AudioUnitSetProperty(ctx->mixer, kAudioUnitProperty_SpatialMixerSourceMode,
                                       kAudioUnitScope_Input, 0, &src_mode, sizeof src_mode);

    UInt32 alg = kSpatializationAlgorithm_UseOutputType;
    if (!st) st = AudioUnitSetProperty(ctx->mixer, kAudioUnitProperty_SpatializationAlgorithm,
                                       kAudioUnitScope_Input, 0, &alg, sizeof alg);

    // Internal reverb costs 2.3x CPU (14.1 us vs 6.1 us per 5 ms block) and muddies game mixes: keep off.
    UInt32 rev = 0;
    if (!st) (void)AudioUnitSetProperty(ctx->mixer, kAudioUnitProperty_UsesInternalReverb,
                                        kAudioUnitScope_Global, 0, &rev, sizeof rev);

    UInt32 hrtf = kSpatialMixerPersonalizedHRTFMode_Auto;
    if (!st) (void)AudioUnitSetProperty(ctx->mixer, kAudioUnitProperty_SpatialMixerPersonalizedHRTFMode,
                                        kAudioUnitScope_Global, 0, &hrtf, sizeof hrtf);

    UInt32 ot = (UInt32)ctx->out_type;
    if (!st) (void)AudioUnitSetProperty(ctx->mixer, kAudioUnitProperty_SpatialMixerOutputType,
                                        kAudioUnitScope_Global, 0, &ot, sizeof ot);

    UInt32 ht = (UInt32)ctx->head_tracked;
    if (!st) (void)AudioUnitSetProperty(ctx->mixer, kAudioUnitProperty_SpatialMixerEnableHeadTracking,
                                        kAudioUnitScope_Global, 0, &ht, sizeof ht);

    AURenderCallbackStruct cb = {.inputProc = sp_input_cb, .inputProcRefCon = ctx};
    if (!st) st = AudioUnitSetProperty(ctx->mixer, kAudioUnitProperty_SetRenderCallback,
                                       kAudioUnitScope_Input, 0, &cb, sizeof cb);

    if (!st) st = AudioUnitInitialize(ctx->mixer);
    if (st) {
        AudioUnitUninitialize(ctx->mixer);
        AudioComponentInstanceDispose(ctx->mixer);
        free(ctx);
        return NULL;
    }

    ctx->personalized = sp_query_personalized(ctx->mixer);
    return ctx;
}

void dm_spatial_dispose(dm_spatial_ctx **ctxp) {
    if (!ctxp || !*ctxp) return;
    dm_spatial_ctx *ctx = *ctxp;
    *ctxp = NULL;
    if (ctx->mixer) {
        AudioUnitUninitialize(ctx->mixer);
        AudioComponentInstanceDispose(ctx->mixer);
        ctx->mixer = NULL;
    }
    free(ctx);
}

void dm_spatial_sync(dm_spatial_ctx **ctxp, int port_kind, int is_six_source, double sample_rate) {
    if (!ctxp) return;
    dm_spatial_power_poll();
    atomic_store_explicit(&g_sp_last_port, port_kind, memory_order_relaxed);
    int mode = dm_spatial_mode_now();
    int want_ot = 0, want_ht = 0;
    int active = is_six_source && sp_compute_target(mode, port_kind, &want_ot, &want_ht);
    if (!active) {
        dm_spatial_dispose(ctxp);
        if (is_six_source) {
            atomic_store_explicit(&g_sp_why, sp_inactive_why(mode, port_kind), memory_order_relaxed);
        }
        int key = (mode << 4) | (port_kind & 0xf);
        if (is_six_source && atomic_exchange_explicit(&g_sp_logged_cfg, key, memory_order_relaxed) != key) {
            LOG("spatial audio: inactive (mode=%d, port=%d)", mode, port_kind);
        }
        return;
    }

    dm_spatial_ctx *ctx = *ctxp;
    if (!ctx) {
        ctx = sp_open_mixer(want_ot, want_ht, sample_rate);
        if (!ctx) {
            LOG("[RED] spatial audio: AUSpatialMixer setup failed (out_type=%d); falling back to stereo fold", want_ot);
            atomic_store_explicit(&g_sp_why, DM_SP_WHY_OFF, memory_order_relaxed);
            return;
        }
        *ctxp = ctx;
    } else if (ctx->out_type != want_ot || ctx->head_tracked != want_ht) {
        int ot_changed = (ctx->out_type != want_ot);
        ctx->out_type = want_ot;
        ctx->head_tracked = (want_ot == (int)kSpatialMixerOutputType_Headphones && want_ht) ? 1 : 0;
        UInt32 ot = (UInt32)ctx->out_type;
        UInt32 ht = (UInt32)ctx->head_tracked;
        (void)AudioUnitSetProperty(ctx->mixer, kAudioUnitProperty_SpatialMixerOutputType,
                                   kAudioUnitScope_Global, 0, &ot, sizeof ot);
        (void)AudioUnitSetProperty(ctx->mixer, kAudioUnitProperty_SpatialMixerEnableHeadTracking,
                                   kAudioUnitScope_Global, 0, &ht, sizeof ht);
        if (ot_changed) {
            (void)AudioUnitReset(ctx->mixer, kAudioUnitScope_Global, 0);
            ctx->silent_tail = 0;
            ctx->was_silent_bypass = 0;
        }
        ctx->personalized = sp_query_personalized(ctx->mixer);
    }

    int th = dm_thermal_fast();
    int pwr = atomic_load_explicit(&g_sp_power_hold, memory_order_relaxed);
    atomic_store_explicit(&g_sp_why, sp_active_why(ctx, th, pwr, 0), memory_order_relaxed);

    int key = 0x100 | (ctx->out_type << 4) | (ctx->head_tracked << 2) | (ctx->personalized << 1) | (mode & 1);
    if (atomic_exchange_explicit(&g_sp_logged_cfg, key, memory_order_relaxed) != key) {
        LOG("spatial audio: 5.1 AUSpatialMixer active (%s%s%s)",
            ctx->out_type == (int)kSpatialMixerOutputType_BuiltInSpeakers ? "BuiltInSpeakers" : "Headphones",
            ctx->personalized ? ", Personalized HRTF" : "",
            ctx->head_tracked ? ", Head Tracked" : ", Fixed");
    }
}

// ---------- Real-time render path (zero locks, zero allocs, zero ObjC, zero AudioUnitSetProperty) ----------

// Gather [6, 7] pre-clamped stereo fold from 8-ch DeviceSink frames or Q15 downmix 6-ch frames.
static void sp_fold_chunk_s16(int16_t *out, const int16_t *src, int src_stride, unsigned n) {
    unsigned i = 0;
    if (src_stride == 8) {
#if defined(__aarch64__)
        if ((((uintptr_t)src & 3u) == 0u) && (((uintptr_t)out & 3u) == 0u)) {
            for (; i + 16u <= n; i += 16u) {
                uint32x4x4_t q0 = vld4q_u32((const uint32_t *)(const void *)(src + (size_t)(i + 0u)  * 8u));
                uint32x4x4_t q1 = vld4q_u32((const uint32_t *)(const void *)(src + (size_t)(i + 4u)  * 8u));
                uint32x4x4_t q2 = vld4q_u32((const uint32_t *)(const void *)(src + (size_t)(i + 8u)  * 8u));
                uint32x4x4_t q3 = vld4q_u32((const uint32_t *)(const void *)(src + (size_t)(i + 12u) * 8u));
                vst1q_u32((uint32_t *)(void *)(out + 2u * (i + 0u)),  q0.val[3]);
                vst1q_u32((uint32_t *)(void *)(out + 2u * (i + 4u)),  q1.val[3]);
                vst1q_u32((uint32_t *)(void *)(out + 2u * (i + 8u)),  q2.val[3]);
                vst1q_u32((uint32_t *)(void *)(out + 2u * (i + 12u)), q3.val[3]);
            }
            for (; i + 4u <= n; i += 4u) {
                uint32x4x4_t q = vld4q_u32((const uint32_t *)(const void *)(src + (size_t)i * 8u));
                vst1q_u32((uint32_t *)(void *)(out + 2u * i), q.val[3]);
            }
        }
#endif
        for (; i < n; i++) {
            const int16_t *p = src + (size_t)i * 8u;
            out[2u * i]     = p[6];
            out[2u * i + 1u] = p[7];
        }
        return;
    }

    // Standard Switch audren Q15 6->2 downmix (matches hle_audio.c dm_audio_downmix_6to2_s16).
    enum { CF = 32768, CC = 23167, CL = 8224, CB = 23167 };
#if defined(__aarch64__)
    if ((((uintptr_t)src & 3u) == 0u)) {
        for (; i + 16u <= n; i += 16u) {
            for (unsigned h = 0; h < 16u; h += 8u) {
                int32x4x3_t qa = vld3q_s32((const int32_t *)(const void *)(src + (size_t)(i + h) * 6u));
                int32x4x3_t qb = vld3q_s32((const int32_t *)(const void *)(src + (size_t)(i + h + 4u) * 6u));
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
                vst2q_s16(out + 2u * (i + h), st);
            }
        }
        for (; i + 8u <= n; i += 8u) {
            int32x4x3_t qa = vld3q_s32((const int32_t *)(const void *)(src + (size_t)i * 6u));
            int32x4x3_t qb = vld3q_s32((const int32_t *)(const void *)(src + (size_t)(i + 4u) * 6u));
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
            vst2q_s16(out + 2u * i, st);
        }
    }
#endif
    for (; i < n; i++) {
        const int16_t *p = src + (size_t)i * 6u;
        int64_t c = (int64_t)p[2] * CC + (int64_t)p[3] * CL;
        int64_t l = ((int64_t)p[0] * CF + c + (int64_t)p[4] * CB) >> 15;
        int64_t r = ((int64_t)p[1] * CF + c + (int64_t)p[5] * CB) >> 15;
        out[2u * i]     = (int16_t)(l > 32767 ? 32767 : l < -32768 ? -32768 : l);
        out[2u * i + 1u] = (int16_t)(r > 32767 ? 32767 : r < -32768 ? -32768 : r);
    }
}

// Direct [FL, FR] copy when C, LFE, BL, BR have been silent past the impulse tail.
static void sp_copy_front_lr_s16(int16_t *out, const int16_t *src, int src_stride, unsigned n) {
    unsigned i = 0;
#if defined(__aarch64__)
    if (src_stride == 8 && (((uintptr_t)src & 3u) == 0u) && (((uintptr_t)out & 3u) == 0u)) {
        for (; i + 16u <= n; i += 16u) {
            uint32x4x4_t q0 = vld4q_u32((const uint32_t *)(const void *)(src + (size_t)(i + 0u)  * 8u));
            uint32x4x4_t q1 = vld4q_u32((const uint32_t *)(const void *)(src + (size_t)(i + 4u)  * 8u));
            uint32x4x4_t q2 = vld4q_u32((const uint32_t *)(const void *)(src + (size_t)(i + 8u)  * 8u));
            uint32x4x4_t q3 = vld4q_u32((const uint32_t *)(const void *)(src + (size_t)(i + 12u) * 8u));
            vst1q_u32((uint32_t *)(void *)(out + 2u * (i + 0u)),  q0.val[0]);
            vst1q_u32((uint32_t *)(void *)(out + 2u * (i + 4u)),  q1.val[0]);
            vst1q_u32((uint32_t *)(void *)(out + 2u * (i + 8u)),  q2.val[0]);
            vst1q_u32((uint32_t *)(void *)(out + 2u * (i + 12u)), q3.val[0]);
        }
        for (; i + 4u <= n; i += 4u) {
            uint32x4x4_t q = vld4q_u32((const uint32_t *)(const void *)(src + (size_t)i * 8u));
            vst1q_u32((uint32_t *)(void *)(out + 2u * i), q.val[0]);
        }
    } else if (src_stride == 6 && (((uintptr_t)src & 3u) == 0u) && (((uintptr_t)out & 3u) == 0u)) {
        for (; i + 16u <= n; i += 16u) {
            uint32x4x3_t q0 = vld3q_u32((const uint32_t *)(const void *)(src + (size_t)(i + 0u)  * 6u));
            uint32x4x3_t q1 = vld3q_u32((const uint32_t *)(const void *)(src + (size_t)(i + 4u)  * 6u));
            uint32x4x3_t q2 = vld3q_u32((const uint32_t *)(const void *)(src + (size_t)(i + 8u)  * 6u));
            uint32x4x3_t q3 = vld3q_u32((const uint32_t *)(const void *)(src + (size_t)(i + 12u) * 6u));
            vst1q_u32((uint32_t *)(void *)(out + 2u * (i + 0u)),  q0.val[0]);
            vst1q_u32((uint32_t *)(void *)(out + 2u * (i + 4u)),  q1.val[0]);
            vst1q_u32((uint32_t *)(void *)(out + 2u * (i + 8u)),  q2.val[0]);
            vst1q_u32((uint32_t *)(void *)(out + 2u * (i + 12u)), q3.val[0]);
        }
        for (; i + 4u <= n; i += 4u) {
            uint32x4x3_t q = vld3q_u32((const uint32_t *)(const void *)(src + (size_t)i * 6u));
            vst1q_u32((uint32_t *)(void *)(out + 2u * i), q.val[0]);
        }
    }
#endif
    for (; i < n; i++) {
        const int16_t *p = src + (size_t)i * (size_t)src_stride;
        out[2u * i]     = p[0];
        out[2u * i + 1u] = p[1];
    }
}

// Lightweight NEON silence/activity scan without int16->float32 deinterleaving or writing ctx->in_ch[].
// Used while already in silent bypass so silent surround / quiet head-tracked passages skip float conversion entirely.
static uint16_t sp_scan_activity_s16(const int16_t *src, int src_stride, unsigned n, uint16_t *front_out) {
    uint16_t surr_or = 0;
    uint16_t front_or = 0;
    unsigned i = 0;
#if defined(__aarch64__)
    uint16x8_t v_surr = vdupq_n_u16(0);
    uint16x8_t v_front = vdupq_n_u16(0);
    if (src_stride == 8 && (((uintptr_t)src & 3u) == 0u)) {
        for (; i + 8u <= n; i += 8u) {
            int32x4x4_t qa = vld4q_s32((const int32_t *)(const void *)(src + (size_t)i * 8u));
            int32x4x4_t qb = vld4q_s32((const int32_t *)(const void *)(src + (size_t)(i + 4u) * 8u));
            v_front = vorrq_u16(v_front, vreinterpretq_u16_s32(vorrq_s32(qa.val[0], qb.val[0])));
            v_surr = vorrq_u16(v_surr, vreinterpretq_u16_s32(
                vorrq_s32(vorrq_s32(qa.val[1], qb.val[1]), vorrq_s32(qa.val[2], qb.val[2]))));
        }
    } else if (src_stride == 6 && (((uintptr_t)src & 3u) == 0u)) {
        for (; i + 8u <= n; i += 8u) {
            int32x4x3_t qa = vld3q_s32((const int32_t *)(const void *)(src + (size_t)i * 6u));
            int32x4x3_t qb = vld3q_s32((const int32_t *)(const void *)(src + (size_t)(i + 4u) * 6u));
            v_front = vorrq_u16(v_front, vreinterpretq_u16_s32(vorrq_s32(qa.val[0], qb.val[0])));
            v_surr = vorrq_u16(v_surr, vreinterpretq_u16_s32(
                vorrq_s32(vorrq_s32(qa.val[1], qb.val[1]), vorrq_s32(qa.val[2], qb.val[2]))));
        }
    }
    surr_or = vmaxvq_u16(v_surr);
    front_or = vmaxvq_u16(v_front);
#endif
    for (; i < n; i++) {
        const int16_t *p = src + (size_t)i * (size_t)src_stride;
        front_or |= (uint16_t)p[0] | (uint16_t)p[1];
        surr_or |= (uint16_t)p[2] | (uint16_t)p[3] | (uint16_t)p[4] | (uint16_t)p[5];
    }
    if (front_out) *front_out = front_or;
    return surr_or;
}

// Deinterleave 6-ch or 8-ch PCM16 into planar float32 buses [FL, FR, C, 0(LFE), BL, BR]
// plus lfe_scaled = LFE * (8224 / 32768^2). Returns non-zero if any C/LFE/BL/BR sample is non-zero;
// writes non-zero to *front_out if any FL/FR sample is non-zero.
static uint16_t sp_deinterleave_chunk(dm_spatial_ctx *ctx, const int16_t *src, int src_stride,
                                      unsigned n, float c_gain, uint16_t *front_out) {
    const float kInv32768 = 1.0f / 32768.0f;
    const float kLfeScale = (8224.0f / 32768.0f) * kInv32768;
    uint16_t surr_or = 0;
    uint16_t front_or = 0;
    unsigned i = 0;

#if defined(__aarch64__)
    const float32x4_t v_inv = vdupq_n_f32(kInv32768);
    const float32x4_t v_cg  = vdupq_n_f32(c_gain);
    const float32x4_t v_lfe = vdupq_n_f32(kLfeScale);
    uint16x8_t v_surr = vdupq_n_u16(0);
    uint16x8_t v_front = vdupq_n_u16(0);

    if (src_stride == 8 && (((uintptr_t)src & 3u) == 0u)) {
        for (; i + 16u <= n; i += 16u) {
            for (unsigned h = 0; h < 16u; h += 8u) {
                unsigned off = i + h;
                int32x4x4_t qa = vld4q_s32((const int32_t *)(const void *)(src + (size_t)off * 8u));
                int32x4x4_t qb = vld4q_s32((const int32_t *)(const void *)(src + (size_t)(off + 4u) * 8u));
                int16x8_t a0 = vreinterpretq_s16_s32(qa.val[0]), b0 = vreinterpretq_s16_s32(qb.val[0]);
                int16x8_t a1 = vreinterpretq_s16_s32(qa.val[1]), b1 = vreinterpretq_s16_s32(qb.val[1]);
                int16x8_t a2 = vreinterpretq_s16_s32(qa.val[2]), b2 = vreinterpretq_s16_s32(qb.val[2]);
                int16x8_t fl  = vuzp1q_s16(a0, b0), fr  = vuzp2q_s16(a0, b0);
                int16x8_t c   = vuzp1q_s16(a1, b1), lfe = vuzp2q_s16(a1, b1);
                int16x8_t bl  = vuzp1q_s16(a2, b2), br  = vuzp2q_s16(a2, b2);
                v_front = vorrq_u16(v_front, vreinterpretq_u16_s16(vorrq_s16(fl, fr)));
                v_surr = vorrq_u16(v_surr, vorrq_u16(vreinterpretq_u16_s16(vorrq_s16(c, lfe)),
                                                     vreinterpretq_u16_s16(vorrq_s16(bl, br))));
                vst1q_f32(ctx->in_ch[0] + off,     vmulq_f32(vcvtq_f32_s32(vmovl_s16(vget_low_s16(fl))), v_inv));
                vst1q_f32(ctx->in_ch[0] + off + 4, vmulq_f32(vcvtq_f32_s32(vmovl_high_s16(fl)), v_inv));
                vst1q_f32(ctx->in_ch[1] + off,     vmulq_f32(vcvtq_f32_s32(vmovl_s16(vget_low_s16(fr))), v_inv));
                vst1q_f32(ctx->in_ch[1] + off + 4, vmulq_f32(vcvtq_f32_s32(vmovl_high_s16(fr)), v_inv));
                vst1q_f32(ctx->in_ch[2] + off,     vmulq_f32(vcvtq_f32_s32(vmovl_s16(vget_low_s16(c))), v_cg));
                vst1q_f32(ctx->in_ch[2] + off + 4, vmulq_f32(vcvtq_f32_s32(vmovl_high_s16(c)), v_cg));
                vst1q_f32(ctx->lfe_scaled + off,     vmulq_f32(vcvtq_f32_s32(vmovl_s16(vget_low_s16(lfe))), v_lfe));
                vst1q_f32(ctx->lfe_scaled + off + 4, vmulq_f32(vcvtq_f32_s32(vmovl_high_s16(lfe)), v_lfe));
                vst1q_f32(ctx->in_ch[4] + off,     vmulq_f32(vcvtq_f32_s32(vmovl_s16(vget_low_s16(bl))), v_inv));
                vst1q_f32(ctx->in_ch[4] + off + 4, vmulq_f32(vcvtq_f32_s32(vmovl_high_s16(bl)), v_inv));
                vst1q_f32(ctx->in_ch[5] + off,     vmulq_f32(vcvtq_f32_s32(vmovl_s16(vget_low_s16(br))), v_inv));
                vst1q_f32(ctx->in_ch[5] + off + 4, vmulq_f32(vcvtq_f32_s32(vmovl_high_s16(br)), v_inv));
            }
        }
        for (; i + 8u <= n; i += 8u) {
            int32x4x4_t qa = vld4q_s32((const int32_t *)(const void *)(src + (size_t)i * 8u));
            int32x4x4_t qb = vld4q_s32((const int32_t *)(const void *)(src + (size_t)(i + 4u) * 8u));
            int16x8_t a0 = vreinterpretq_s16_s32(qa.val[0]), b0 = vreinterpretq_s16_s32(qb.val[0]);
            int16x8_t a1 = vreinterpretq_s16_s32(qa.val[1]), b1 = vreinterpretq_s16_s32(qb.val[1]);
            int16x8_t a2 = vreinterpretq_s16_s32(qa.val[2]), b2 = vreinterpretq_s16_s32(qb.val[2]);
            int16x8_t fl  = vuzp1q_s16(a0, b0), fr  = vuzp2q_s16(a0, b0);
            int16x8_t c   = vuzp1q_s16(a1, b1), lfe = vuzp2q_s16(a1, b1);
            int16x8_t bl  = vuzp1q_s16(a2, b2), br  = vuzp2q_s16(a2, b2);
            v_front = vorrq_u16(v_front, vreinterpretq_u16_s16(vorrq_s16(fl, fr)));
            v_surr = vorrq_u16(v_surr, vorrq_u16(vreinterpretq_u16_s16(vorrq_s16(c, lfe)),
                                                 vreinterpretq_u16_s16(vorrq_s16(bl, br))));

            vst1q_f32(ctx->in_ch[0] + i,     vmulq_f32(vcvtq_f32_s32(vmovl_s16(vget_low_s16(fl))), v_inv));
            vst1q_f32(ctx->in_ch[0] + i + 4, vmulq_f32(vcvtq_f32_s32(vmovl_high_s16(fl)), v_inv));
            vst1q_f32(ctx->in_ch[1] + i,     vmulq_f32(vcvtq_f32_s32(vmovl_s16(vget_low_s16(fr))), v_inv));
            vst1q_f32(ctx->in_ch[1] + i + 4, vmulq_f32(vcvtq_f32_s32(vmovl_high_s16(fr)), v_inv));
            vst1q_f32(ctx->in_ch[2] + i,     vmulq_f32(vcvtq_f32_s32(vmovl_s16(vget_low_s16(c))), v_cg));
            vst1q_f32(ctx->in_ch[2] + i + 4, vmulq_f32(vcvtq_f32_s32(vmovl_high_s16(c)), v_cg));
            // ctx->in_ch[3] stays zero from ctx initialization (LFE is summed post-mix).
            vst1q_f32(ctx->lfe_scaled + i,     vmulq_f32(vcvtq_f32_s32(vmovl_s16(vget_low_s16(lfe))), v_lfe));
            vst1q_f32(ctx->lfe_scaled + i + 4, vmulq_f32(vcvtq_f32_s32(vmovl_high_s16(lfe)), v_lfe));
            vst1q_f32(ctx->in_ch[4] + i,     vmulq_f32(vcvtq_f32_s32(vmovl_s16(vget_low_s16(bl))), v_inv));
            vst1q_f32(ctx->in_ch[4] + i + 4, vmulq_f32(vcvtq_f32_s32(vmovl_high_s16(bl)), v_inv));
            vst1q_f32(ctx->in_ch[5] + i,     vmulq_f32(vcvtq_f32_s32(vmovl_s16(vget_low_s16(br))), v_inv));
            vst1q_f32(ctx->in_ch[5] + i + 4, vmulq_f32(vcvtq_f32_s32(vmovl_high_s16(br)), v_inv));
        }
    } else if (src_stride == 6 && (((uintptr_t)src & 3u) == 0u)) {
        for (; i + 16u <= n; i += 16u) {
            for (unsigned h = 0; h < 16u; h += 8u) {
                unsigned off = i + h;
                int32x4x3_t qa = vld3q_s32((const int32_t *)(const void *)(src + (size_t)off * 6u));
                int32x4x3_t qb = vld3q_s32((const int32_t *)(const void *)(src + (size_t)(off + 4u) * 6u));
                int16x8_t a0 = vreinterpretq_s16_s32(qa.val[0]), b0 = vreinterpretq_s16_s32(qb.val[0]);
                int16x8_t a1 = vreinterpretq_s16_s32(qa.val[1]), b1 = vreinterpretq_s16_s32(qb.val[1]);
                int16x8_t a2 = vreinterpretq_s16_s32(qa.val[2]), b2 = vreinterpretq_s16_s32(qb.val[2]);
                int16x8_t fl  = vuzp1q_s16(a0, b0), fr  = vuzp2q_s16(a0, b0);
                int16x8_t c   = vuzp1q_s16(a1, b1), lfe = vuzp2q_s16(a1, b1);
                int16x8_t bl  = vuzp1q_s16(a2, b2), br  = vuzp2q_s16(a2, b2);
                v_front = vorrq_u16(v_front, vreinterpretq_u16_s16(vorrq_s16(fl, fr)));
                v_surr = vorrq_u16(v_surr, vorrq_u16(vreinterpretq_u16_s16(vorrq_s16(c, lfe)),
                                                     vreinterpretq_u16_s16(vorrq_s16(bl, br))));
                vst1q_f32(ctx->in_ch[0] + off,     vmulq_f32(vcvtq_f32_s32(vmovl_s16(vget_low_s16(fl))), v_inv));
                vst1q_f32(ctx->in_ch[0] + off + 4, vmulq_f32(vcvtq_f32_s32(vmovl_high_s16(fl)), v_inv));
                vst1q_f32(ctx->in_ch[1] + off,     vmulq_f32(vcvtq_f32_s32(vmovl_s16(vget_low_s16(fr))), v_inv));
                vst1q_f32(ctx->in_ch[1] + off + 4, vmulq_f32(vcvtq_f32_s32(vmovl_high_s16(fr)), v_inv));
                vst1q_f32(ctx->in_ch[2] + off,     vmulq_f32(vcvtq_f32_s32(vmovl_s16(vget_low_s16(c))), v_cg));
                vst1q_f32(ctx->in_ch[2] + off + 4, vmulq_f32(vcvtq_f32_s32(vmovl_high_s16(c)), v_cg));
                vst1q_f32(ctx->lfe_scaled + off,     vmulq_f32(vcvtq_f32_s32(vmovl_s16(vget_low_s16(lfe))), v_lfe));
                vst1q_f32(ctx->lfe_scaled + off + 4, vmulq_f32(vcvtq_f32_s32(vmovl_high_s16(lfe)), v_lfe));
                vst1q_f32(ctx->in_ch[4] + off,     vmulq_f32(vcvtq_f32_s32(vmovl_s16(vget_low_s16(bl))), v_inv));
                vst1q_f32(ctx->in_ch[4] + off + 4, vmulq_f32(vcvtq_f32_s32(vmovl_high_s16(bl)), v_inv));
                vst1q_f32(ctx->in_ch[5] + off,     vmulq_f32(vcvtq_f32_s32(vmovl_s16(vget_low_s16(br))), v_inv));
                vst1q_f32(ctx->in_ch[5] + off + 4, vmulq_f32(vcvtq_f32_s32(vmovl_high_s16(br)), v_inv));
            }
        }
        for (; i + 8u <= n; i += 8u) {
            int32x4x3_t qa = vld3q_s32((const int32_t *)(const void *)(src + (size_t)i * 6u));
            int32x4x3_t qb = vld3q_s32((const int32_t *)(const void *)(src + (size_t)(i + 4u) * 6u));
            int16x8_t a0 = vreinterpretq_s16_s32(qa.val[0]), b0 = vreinterpretq_s16_s32(qb.val[0]);
            int16x8_t a1 = vreinterpretq_s16_s32(qa.val[1]), b1 = vreinterpretq_s16_s32(qb.val[1]);
            int16x8_t a2 = vreinterpretq_s16_s32(qa.val[2]), b2 = vreinterpretq_s16_s32(qb.val[2]);
            int16x8_t fl  = vuzp1q_s16(a0, b0), fr  = vuzp2q_s16(a0, b0);
            int16x8_t c   = vuzp1q_s16(a1, b1), lfe = vuzp2q_s16(a1, b1);
            int16x8_t bl  = vuzp1q_s16(a2, b2), br  = vuzp2q_s16(a2, b2);
            v_front = vorrq_u16(v_front, vreinterpretq_u16_s16(vorrq_s16(fl, fr)));
            v_surr = vorrq_u16(v_surr, vorrq_u16(vreinterpretq_u16_s16(vorrq_s16(c, lfe)),
                                                 vreinterpretq_u16_s16(vorrq_s16(bl, br))));

            vst1q_f32(ctx->in_ch[0] + i,     vmulq_f32(vcvtq_f32_s32(vmovl_s16(vget_low_s16(fl))), v_inv));
            vst1q_f32(ctx->in_ch[0] + i + 4, vmulq_f32(vcvtq_f32_s32(vmovl_high_s16(fl)), v_inv));
            vst1q_f32(ctx->in_ch[1] + i,     vmulq_f32(vcvtq_f32_s32(vmovl_s16(vget_low_s16(fr))), v_inv));
            vst1q_f32(ctx->in_ch[1] + i + 4, vmulq_f32(vcvtq_f32_s32(vmovl_high_s16(fr)), v_inv));
            vst1q_f32(ctx->in_ch[2] + i,     vmulq_f32(vcvtq_f32_s32(vmovl_s16(vget_low_s16(c))), v_cg));
            vst1q_f32(ctx->in_ch[2] + i + 4, vmulq_f32(vcvtq_f32_s32(vmovl_high_s16(c)), v_cg));
            vst1q_f32(ctx->lfe_scaled + i,     vmulq_f32(vcvtq_f32_s32(vmovl_s16(vget_low_s16(lfe))), v_lfe));
            vst1q_f32(ctx->lfe_scaled + i + 4, vmulq_f32(vcvtq_f32_s32(vmovl_high_s16(lfe)), v_lfe));
            vst1q_f32(ctx->in_ch[4] + i,     vmulq_f32(vcvtq_f32_s32(vmovl_s16(vget_low_s16(bl))), v_inv));
            vst1q_f32(ctx->in_ch[4] + i + 4, vmulq_f32(vcvtq_f32_s32(vmovl_high_s16(bl)), v_inv));
            vst1q_f32(ctx->in_ch[5] + i,     vmulq_f32(vcvtq_f32_s32(vmovl_s16(vget_low_s16(br))), v_inv));
            vst1q_f32(ctx->in_ch[5] + i + 4, vmulq_f32(vcvtq_f32_s32(vmovl_high_s16(br)), v_inv));
        }
    }
    surr_or = vmaxvq_u16(v_surr);
    front_or = vmaxvq_u16(v_front);
#endif
    for (; i < n; i++) {
        const int16_t *p = src + (size_t)i * (size_t)src_stride;
        front_or |= (uint16_t)p[0] | (uint16_t)p[1];
        surr_or |= (uint16_t)p[2] | (uint16_t)p[3] | (uint16_t)p[4] | (uint16_t)p[5];
        ctx->in_ch[0][i]   = (float)p[0] * kInv32768;
        ctx->in_ch[1][i]   = (float)p[1] * kInv32768;
        ctx->in_ch[2][i]   = (float)p[2] * c_gain;
        ctx->lfe_scaled[i] = (float)p[3] * kLfeScale;
        ctx->in_ch[4][i]   = (float)p[4] * kInv32768;
        ctx->in_ch[5][i]   = (float)p[5] * kInv32768;
    }
    if (front_out) *front_out = front_or;
    return surr_or;
}

// Sum post-render dual-mono LFE, scale by 32768, clamp to int16_t, and interleave [L, R].
static void sp_mix_lfe_out_s16(int16_t *out_lr, const float *out_l, const float *out_r,
                               const float *lfe, unsigned n) {
    unsigned i = 0;
#if defined(__aarch64__)
    const float32x4_t v_scale = vdupq_n_f32(32768.0f);
    const float32x4_t v_lo    = vdupq_n_f32(-32768.0f);
    const float32x4_t v_hi    = vdupq_n_f32(32767.0f);
    const float32x4_t v_z     = vdupq_n_f32(0.0f);
    for (; i + 16u <= n; i += 16u) {
        for (unsigned h = 0; h < 16u; h += 8u) {
            unsigned off = i + h;
            float32x4_t lf0 = vld1q_f32(lfe + off);
            float32x4_t lf1 = vld1q_f32(lfe + off + 4u);
            float32x4_t l0 = vmulq_f32(vaddq_f32(vld1q_f32(out_l + off),      lf0), v_scale);
            float32x4_t l1 = vmulq_f32(vaddq_f32(vld1q_f32(out_l + off + 4u), lf1), v_scale);
            float32x4_t r0 = vmulq_f32(vaddq_f32(vld1q_f32(out_r + off),      lf0), v_scale);
            float32x4_t r1 = vmulq_f32(vaddq_f32(vld1q_f32(out_r + off + 4u), lf1), v_scale);
            l0 = vminq_f32(vmaxq_f32(vbslq_f32(vceqq_f32(l0, l0), l0, v_z), v_lo), v_hi);
            l1 = vminq_f32(vmaxq_f32(vbslq_f32(vceqq_f32(l1, l1), l1, v_z), v_lo), v_hi);
            r0 = vminq_f32(vmaxq_f32(vbslq_f32(vceqq_f32(r0, r0), r0, v_z), v_lo), v_hi);
            r1 = vminq_f32(vmaxq_f32(vbslq_f32(vceqq_f32(r1, r1), r1, v_z), v_lo), v_hi);
            int16x8_t s_l = vqmovn_high_s32(vqmovn_s32(vcvtnq_s32_f32(l0)), vcvtnq_s32_f32(l1));
            int16x8_t s_r = vqmovn_high_s32(vqmovn_s32(vcvtnq_s32_f32(r0)), vcvtnq_s32_f32(r1));
            int16x8x2_t st = {{ s_l, s_r }};
            vst2q_s16(out_lr + 2u * off, st);
        }
    }
    for (; i + 8u <= n; i += 8u) {
        float32x4_t lf0 = vld1q_f32(lfe + i);
        float32x4_t lf1 = vld1q_f32(lfe + i + 4);
        float32x4_t l0 = vmulq_f32(vaddq_f32(vld1q_f32(out_l + i),     lf0), v_scale);
        float32x4_t l1 = vmulq_f32(vaddq_f32(vld1q_f32(out_l + i + 4), lf1), v_scale);
        float32x4_t r0 = vmulq_f32(vaddq_f32(vld1q_f32(out_r + i),     lf0), v_scale);
        float32x4_t r1 = vmulq_f32(vaddq_f32(vld1q_f32(out_r + i + 4), lf1), v_scale);
        l0 = vbslq_f32(vceqq_f32(l0, l0), l0, v_z);
        l1 = vbslq_f32(vceqq_f32(l1, l1), l1, v_z);
        r0 = vbslq_f32(vceqq_f32(r0, r0), r0, v_z);
        r1 = vbslq_f32(vceqq_f32(r1, r1), r1, v_z);
        l0 = vminq_f32(vmaxq_f32(l0, v_lo), v_hi);
        l1 = vminq_f32(vmaxq_f32(l1, v_lo), v_hi);
        r0 = vminq_f32(vmaxq_f32(r0, v_lo), v_hi);
        r1 = vminq_f32(vmaxq_f32(r1, v_lo), v_hi);
        int16x8_t s_l = vqmovn_high_s32(vqmovn_s32(vcvtnq_s32_f32(l0)), vcvtnq_s32_f32(l1));
        int16x8_t s_r = vqmovn_high_s32(vqmovn_s32(vcvtnq_s32_f32(r0)), vcvtnq_s32_f32(r1));
        int16x8x2_t st = {{ s_l, s_r }};
        vst2q_s16(out_lr + 2u * i, st);
    }
#endif
    for (; i < n; i++) {
        float l = (out_l[i] + lfe[i]) * 32768.0f;
        float r = (out_r[i] + lfe[i]) * 32768.0f;
        if (isnan(l)) l = 0.0f;
        if (isnan(r)) r = 0.0f;
        l = l > 32767.0f ? 32767.0f : l < -32768.0f ? -32768.0f : l;
        r = r > 32767.0f ? 32767.0f : r < -32768.0f ? -32768.0f : r;
        out_lr[2u * i]     = (int16_t)lrintf(l);
        out_lr[2u * i + 1u] = (int16_t)lrintf(r);
    }
}

// Linear crossfade over the first xf frames: out = a * (1 - w) + b * w.
static void sp_crossfade_s16(int16_t *out, const int16_t *a, const int16_t *b, unsigned n, unsigned xf) {
    if (xf > n) xf = n;
    const float inv = xf ? (1.0f / (float)xf) : 1.0f;
    unsigned k = 0;
#if defined(__aarch64__)
    const float32x4_t v_inv  = vdupq_n_f32(inv);
    const float32x4_t v_one  = vdupq_n_f32(1.0f);
    const float32x4_t v_lo   = vdupq_n_f32(-32768.0f);
    const float32x4_t v_hi   = vdupq_n_f32(32767.0f);
    const float32x4_t v_step = {0.0f, 1.0f, 2.0f, 3.0f};
    const float32x4_t v_step4 = {4.0f, 5.0f, 6.0f, 7.0f};
    for (; k + 16u <= xf; k += 16u) {
        for (unsigned h = 0; h < 16u; h += 8u) {
            unsigned off = k + h;
            int16x8x2_t sa = vld2q_s16(a + 2u * off);
            int16x8x2_t sb = vld2q_s16(b + 2u * off);
            float32x4_t vk = vdupq_n_f32((float)off);
            float32x4_t wb0 = vmulq_f32(vaddq_f32(vk, v_step), v_inv);
            float32x4_t wb1 = vmulq_f32(vaddq_f32(vk, v_step4), v_inv);
            float32x4_t wa0 = vsubq_f32(v_one, wb0);
            float32x4_t wa1 = vsubq_f32(v_one, wb1);
            float32x4_t l0 = vfmaq_f32(vmulq_f32(vcvtq_f32_s32(vmovl_s16(vget_low_s16(sa.val[0]))), wa0),
                                       vcvtq_f32_s32(vmovl_s16(vget_low_s16(sb.val[0]))), wb0);
            float32x4_t l1 = vfmaq_f32(vmulq_f32(vcvtq_f32_s32(vmovl_high_s16(sa.val[0])), wa1),
                                       vcvtq_f32_s32(vmovl_high_s16(sb.val[0])), wb1);
            float32x4_t r0 = vfmaq_f32(vmulq_f32(vcvtq_f32_s32(vmovl_s16(vget_low_s16(sa.val[1]))), wa0),
                                       vcvtq_f32_s32(vmovl_s16(vget_low_s16(sb.val[1]))), wb0);
            float32x4_t r1 = vfmaq_f32(vmulq_f32(vcvtq_f32_s32(vmovl_high_s16(sa.val[1])), wa1),
                                       vcvtq_f32_s32(vmovl_high_s16(sb.val[1])), wb1);
            l0 = vminq_f32(vmaxq_f32(l0, v_lo), v_hi);
            l1 = vminq_f32(vmaxq_f32(l1, v_lo), v_hi);
            r0 = vminq_f32(vmaxq_f32(r0, v_lo), v_hi);
            r1 = vminq_f32(vmaxq_f32(r1, v_lo), v_hi);
            int16x8x2_t so = {{
                vqmovn_high_s32(vqmovn_s32(vcvtnq_s32_f32(l0)), vcvtnq_s32_f32(l1)),
                vqmovn_high_s32(vqmovn_s32(vcvtnq_s32_f32(r0)), vcvtnq_s32_f32(r1))
            }};
            vst2q_s16(out + 2u * off, so);
        }
    }
    for (; k + 4u <= xf; k += 4u) {
        int16x4x2_t sa = vld2_s16(a + 2u * k);
        int16x4x2_t sb = vld2_s16(b + 2u * k);
        float32x4_t wb = vmulq_f32(vaddq_f32(vdupq_n_f32((float)k), v_step), v_inv);
        float32x4_t wa = vsubq_f32(v_one, wb);
        float32x4_t al = vcvtq_f32_s32(vmovl_s16(sa.val[0]));
        float32x4_t ar = vcvtq_f32_s32(vmovl_s16(sa.val[1]));
        float32x4_t bl = vcvtq_f32_s32(vmovl_s16(sb.val[0]));
        float32x4_t br = vcvtq_f32_s32(vmovl_s16(sb.val[1]));
        float32x4_t l  = vfmaq_f32(vmulq_f32(al, wa), bl, wb);
        float32x4_t r  = vfmaq_f32(vmulq_f32(ar, wa), br, wb);
        l = vminq_f32(vmaxq_f32(l, v_lo), v_hi);
        r = vminq_f32(vmaxq_f32(r, v_lo), v_hi);
        int16x4x2_t so = {{ vqmovn_s32(vcvtnq_s32_f32(l)), vqmovn_s32(vcvtnq_s32_f32(r)) }};
        vst2_s16(out + 2u * k, so);
    }
#endif
    for (; k < xf; k++) {
        float wb = (float)k * inv;
        float wa = 1.0f - wb;
        float l = (float)a[2u * k]      * wa + (float)b[2u * k]      * wb;
        float r = (float)a[2u * k + 1u] * wa + (float)b[2u * k + 1u] * wb;
        out[2u * k]      = (int16_t)lrintf(l > 32767.0f ? 32767.0f : l < -32768.0f ? -32768.0f : l);
        out[2u * k + 1u] = (int16_t)lrintf(r > 32767.0f ? 32767.0f : r < -32768.0f ? -32768.0f : r);
    }
    if (xf < n && out != b) {
        memcpy(out + 2u * xf, b + 2u * xf, (size_t)(n - xf) * 2u * sizeof(int16_t));
    }
}

static int sp_render_mixer_chunk(dm_spatial_ctx *ctx, int16_t *out_lr, unsigned n) {
    for (int c = 0; c < 6; c++) ctx->pull_ptrs[c] = ctx->in_ch[c];
    ctx->pull_frames = n;
    sp_abl2 abl = {
        .mNumberBuffers = 2,
        .mBuffers = {
            { .mNumberChannels = 1, .mDataByteSize = n * (UInt32)sizeof(float), .mData = ctx->out_l },
            { .mNumberChannels = 1, .mDataByteSize = n * (UInt32)sizeof(float), .mData = ctx->out_r }
        }
    };
    AudioUnitRenderActionFlags flags = 0;
    AudioTimeStamp ts = {
        .mSampleTime = ctx->sample_time,
        .mFlags = kAudioTimeStampSampleTimeValid
    };
    ctx->sample_time += (Float64)n;
    OSStatus st = AudioUnitRender(ctx->mixer, &flags, &ts, 0, n, (AudioBufferList *)&abl);
    if (st != noErr) return 0;
    sp_mix_lfe_out_s16(out_lr, ctx->out_l, ctx->out_r, ctx->lfe_scaled, n);
    return 1;
}

int dm_spatial_render_s16(dm_spatial_ctx *ctx, int16_t *out_lr, const int16_t *src,
                          int src_stride, unsigned frames, int underrun_recent) {
    if (!ctx || !ctx->mixer) return 0;
    if (!frames) return 1;

#if defined(__aarch64__)
    uint64_t saved_fpcr = 0;
    int restore_fpcr = 0;
    {
        __asm__ volatile("mrs %0, fpcr" : "=r"(saved_fpcr));
        const uint64_t fz = (1ULL << 24) | (1ULL << 19); // FPCR.FZ | FPCR.FZ16
        if ((saved_fpcr & fz) != fz) {
            uint64_t nf = saved_fpcr | fz;
            __asm__ volatile("msr fpcr, %0" : : "r"(nf));
            restore_fpcr = 1;
        }
    }
#endif

    int th = dm_thermal_fast();
    int pwr = atomic_load_explicit(&g_sp_power_hold, memory_order_relaxed);
    int tier = dm_gov_spatial_audio_tier(th, pwr, underrun_recent);
    int why = sp_active_why(ctx, th, pwr, underrun_recent);
    if (atomic_load_explicit(&g_sp_why, memory_order_relaxed) != why) {
        atomic_store_explicit(&g_sp_why, why, memory_order_relaxed);
    }

    const float kInv32768 = 1.0f / 32768.0f;
    // +1.0 dB Center clarity boost during 5.1 FMV playback when Bowser is in FULL tier.
    const float c_gain = (tier == NX_GOV_SPATIAL_FULL && dm_gov_phase_now() == NX_GOV_PHASE_FMV_VIDEO)
                       ? (1.12201845f * kInv32768)
                       : kInv32768;
    const uint32_t tail_need = (tier == NX_GOV_SPATIAL_LIGHT) ? 2u : 16u;

    while (frames) {
        unsigned n = frames < SP_BLOCK ? frames : SP_BLOCK;

        if (tier == NX_GOV_SPATIAL_BYPASS_2C) {
            if (!ctx->was_bypass) {
                if (ctx->was_silent_bypass) {
                    // AUSpatialMixer was already AudioUnitReset and outputting dry [FL, FR];
                    // skip waking the cold mixer (5-sample startup transient) and crossfade directly to fold_lr.
                    sp_fold_chunk_s16(ctx->fold_lr, src, src_stride, n);
                    sp_copy_front_lr_s16(out_lr, src, src_stride, n);
                    sp_crossfade_s16(out_lr, out_lr, ctx->fold_lr, n, 32u);
                } else {
                    (void)sp_deinterleave_chunk(ctx, src, src_stride, n, kInv32768, NULL);
                    sp_fold_chunk_s16(ctx->fold_lr, src, src_stride, n);
                    if (sp_render_mixer_chunk(ctx, out_lr, n)) {
                        sp_crossfade_s16(out_lr, out_lr, ctx->fold_lr, n, 32u);
                    } else {
                        memcpy(out_lr, ctx->fold_lr, (size_t)n * 2u * sizeof(int16_t));
                    }
                }
                ctx->was_bypass = 1;
                ctx->was_silent_bypass = 0;
                ctx->silent_tail = 0;
            } else {
                sp_fold_chunk_s16(out_lr, src, src_stride, n);
            }
        } else {
            uint16_t front = 0;
            uint16_t surr = 0;
            if (!ctx->was_bypass && ctx->was_silent_bypass) {
                // Fast path: scan int16 activity without float conversion or ctx->in_ch[] writes while silent bypass holds.
                surr = sp_scan_activity_s16(src, src_stride, n, &front);
                if (surr == 0u && (!ctx->head_tracked || front == 0u)) {
                    if (front == 0u) memset(out_lr, 0, (size_t)n * 2u * sizeof(int16_t));
                    else sp_copy_front_lr_s16(out_lr, src, src_stride, n);
                    out_lr += (size_t)n * 2u;
                    src += (size_t)n * (size_t)src_stride;
                    frames -= n;
                    continue;
                }
            }
            surr = sp_deinterleave_chunk(ctx, src, src_stride, n, c_gain, &front);
            // In Head Tracked mode, [FL, FR] are room-anchored virtual speakers (+/-30 deg) with IMU panning
            // and HRTF filtering; dropping to raw dry stereo while [FL, FR] is active collapses head tracking
            // and pumps BGM level by -2.4 dB. Only bypass in Head Tracked mode when all 6 channels are silent.
            int can_silent_bypass = (surr == 0u) && (!ctx->head_tracked || front == 0u);
            int waking_silent = 0;
            if (can_silent_bypass) {
                if (ctx->silent_tail < 1000u) ctx->silent_tail++;
            } else {
                waking_silent = ctx->was_silent_bypass;
                ctx->silent_tail = 0;
                ctx->was_silent_bypass = 0;
            }

            if (!ctx->was_bypass && can_silent_bypass && ctx->silent_tail > tail_need) {
                if (!ctx->was_silent_bypass) {
                    // Crossfade the final active-to-silent tail chunk into front-LR passthrough, then reset
                    // AUSpatialMixer delay lines once so no trapped filter energy pops on resume.
                    sp_copy_front_lr_s16(ctx->fold_lr, src, src_stride, n);
                    if (sp_render_mixer_chunk(ctx, out_lr, n)) {
                        sp_crossfade_s16(out_lr, out_lr, ctx->fold_lr, n, 32u);
                    } else {
                        memcpy(out_lr, ctx->fold_lr, (size_t)n * 2u * sizeof(int16_t));
                    }
                    (void)AudioUnitReset(ctx->mixer, kAudioUnitScope_Global, 0);
                    ctx->was_silent_bypass = 1;
                } else {
                    sp_copy_front_lr_s16(out_lr, src, src_stride, n);
                }
            } else if (ctx->was_bypass) {
                sp_fold_chunk_s16(ctx->fold_lr, src, src_stride, n);
                if (sp_render_mixer_chunk(ctx, out_lr, n)) {
                    sp_crossfade_s16(out_lr, ctx->fold_lr, out_lr, n, 32u);
                } else {
                    memcpy(out_lr, ctx->fold_lr, (size_t)n * 2u * sizeof(int16_t));
                }
                ctx->was_bypass = 0;
                ctx->was_silent_bypass = 0;
            } else if (waking_silent) {
                // Smoothly bridge AUSpatialMixer's 5-sample HRTF delay-line startup after AudioUnitReset over 32 frames (0.67 ms).
                sp_copy_front_lr_s16(ctx->fold_lr, src, src_stride, n);
                if (sp_render_mixer_chunk(ctx, out_lr, n)) {
                    sp_crossfade_s16(out_lr, ctx->fold_lr, out_lr, n, 32u);
                } else {
                    memcpy(out_lr, ctx->fold_lr, (size_t)n * 2u * sizeof(int16_t));
                }
            } else {
                if (!sp_render_mixer_chunk(ctx, out_lr, n)) {
                    sp_fold_chunk_s16(out_lr, src, src_stride, n);
                }
            }
        }

        out_lr += (size_t)n * 2u;
        src += (size_t)n * (size_t)src_stride;
        frames -= n;
    }
#if defined(__aarch64__)
    if (restore_fpcr) {
        __asm__ volatile("msr fpcr, %0" : : "r"(saved_fpcr));
    }
#endif
    return 1;
}
