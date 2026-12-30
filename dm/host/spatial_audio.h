// Discrete 5.1 Spatial Audio (AUSpatialMixer) + Bowser lock-free DSP tiering interface.
// Implemented in hle_spatial.c; hle_audio.c declares these weak when DM_SPATIAL_WEAK is defined
// so standalone unit tests that #include "../hle_audio.c" (t_audio_device.c, etc.) keep working unchanged.
#pragma once
#include <stdint.h>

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
