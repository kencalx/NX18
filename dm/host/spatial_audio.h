// Discrete 5.1 Spatial Audio (AUSpatialMixer) + Bowser lock-free DSP tiering interface.
// Implemented in hle_spatial.c; hle_audio.c declares these weak when DM_SPATIAL_WEAK is defined
// so standalone unit tests that #include "../hle_audio.c" (t_audio_device.c, etc.) keep working unchanged.
#pragma once
#include <stddef.h>
#include <stdint.h>
#if defined(__aarch64__)
#include <arm_neon.h>
#endif

// Downmix interleaved 5.1 PCM16 (FL, FR, C, LFE, BL, BR) to stereo using the audio renderer's default Q15 weights.
// Uses the exact overflow-free identity ((p0*32768 + p2*23167 + p3*8224 + p4*23167) >> 15) == p0 + ((p2*23167 + p3*8224 + p4*23167) >> 15)
// (|p2*23167 + p3*8224 + p4*23167| <= 32768 * 54558 = 1,787,756,544 < INT32_MAX).
static inline void dm_audio_downmix_6to2_s16(int16_t *out, const int16_t *src, uint64_t frames) {
    enum { CF = 32768, CC = 23167, CL = 8224, CB = 23167 };
    uint64_t i = 0;
#if defined(__aarch64__)
    if ((((uintptr_t)src) & 3u) == 0u) {
        for (; i + 16u <= frames; i += 16u) {
            for (uint64_t h = 0; h < 16u; h += 8u) {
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
        for (; i + 8u <= frames; i += 8u) {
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
    for (; i < frames; i++) {
        const int16_t *p = src + (size_t)i * 6u;
        int64_t c = (int64_t)p[2] * CC + (int64_t)p[3] * CL;
        int64_t l = ((int64_t)p[0] * CF + c + (int64_t)p[4] * CB) >> 15;
        int64_t r = ((int64_t)p[1] * CF + c + (int64_t)p[5] * CB) >> 15;
        out[2u * i]      = (int16_t)(l > 32767 ? 32767 : l < -32768 ? -32768 : l);
        out[2u * i + 1u] = (int16_t)(r > 32767 ? 32767 : r < -32768 ? -32768 : r);
    }
}

enum {
    DM_SP_MODE_OFF     = 0,
    DM_SP_MODE_AUTO    = 1,
    DM_SP_MODE_FIXED   = 2,
    DM_SP_MODE_TRACKED = 3
};

enum {
    DM_SP_PORT_UNKNOWN                = 0,
    DM_SP_PORT_SPEAKERS               = 1,  // Built-in stereo speakers (MacBook / iMac / iPhone / iPad)
    DM_SP_PORT_HEADPHONES             = 2,  // Wired / USB / BT headphones (or iOS headphones with system Spatial Audio off)
    DM_SP_PORT_HEADPHONES_SYS_SPATIAL = 3,  // iOS headphones / AirPods with port.isSpatialAudioEnabled == YES
    DM_SP_PORT_MULTICHANNEL           = 4   // >= 6 hardware output channels (HDMI / multichannel interface)
};

typedef struct dm_spatial_ctx dm_spatial_ctx;

#ifdef DM_SPATIAL_WEAK
__attribute__((weak)) int dm_spatial_mode_now(void) { return DM_SP_MODE_OFF; }
__attribute__((weak)) int dm_spatial_ios_port_now(void) { return DM_SP_PORT_UNKNOWN; }
__attribute__((weak)) int dm_spatial_mac_port_kind(uint32_t device_id, int hw_ch) { (void)device_id; return hw_ch >= 6 ? DM_SP_PORT_MULTICHANNEL : DM_SP_PORT_UNKNOWN; }
__attribute__((weak)) int dm_spatial_want_6ch(int port_kind) { return port_kind == DM_SP_PORT_MULTICHANNEL; }
__attribute__((weak)) void dm_spatial_power_poll(void) {}
__attribute__((weak)) int dm_spatial_power_hold_now(void) { return 0; }
__attribute__((weak)) void dm_spatial_sync(dm_spatial_ctx **ctxp, int port_kind, int is_six_source, double sample_rate) { (void)ctxp; (void)port_kind; (void)is_six_source; (void)sample_rate; }
__attribute__((weak)) void dm_spatial_dispose(dm_spatial_ctx **ctxp) { (void)ctxp; }
__attribute__((weak)) int dm_spatial_render_s16(dm_spatial_ctx *ctx, int16_t *out_lr, const int16_t *src, int src_stride, unsigned frames, int underrun_recent) { (void)ctx; (void)out_lr; (void)src; (void)src_stride; (void)frames; (void)underrun_recent; return 0; }
#else
extern int dm_spatial_mode_now(void);
extern int dm_spatial_ios_port_now(void);
extern int dm_spatial_mac_port_kind(uint32_t device_id, int hw_ch);
extern int dm_spatial_want_6ch(int port_kind);
extern void dm_spatial_power_poll(void);
extern int dm_spatial_power_hold_now(void);
extern void dm_spatial_sync(dm_spatial_ctx **ctxp, int port_kind, int is_six_source, double sample_rate);
extern void dm_spatial_dispose(dm_spatial_ctx **ctxp);
extern int dm_spatial_render_s16(dm_spatial_ctx *ctx, int16_t *out_lr, const int16_t *src, int src_stride, unsigned frames, int underrun_recent);
#endif
