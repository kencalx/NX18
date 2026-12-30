// 30-second instant replay clip engine (HEVC VideoToolbox ring + lock-free PCM audio ring + AVAssetWriter MP4 mux).
#pragma once
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#ifdef DM_REPLAY_CLIP_WEAK
__attribute__((weak)) void dm_replay_clip_init_audio_ring(void) {}
__attribute__((weak)) void dm_replay_clip_tap_audio(const int16_t *pcm, uint32_t frames, uint32_t channels) {
    (void)pcm; (void)frames; (void)channels;
}
#else
bool dm_replay_clip_enabled(void);
bool dm_replay_clip_available(void);
bool dm_replay_clip_want_frame(uint64_t now_ns);
bool dm_replay_clip_try_begin_frame(uint64_t now_ns);
void dm_replay_clip_cancel_frame(void);

void dm_replay_clip_init_audio_ring(void);
void dm_replay_clip_tap_audio(const int16_t *pcm, uint32_t frames, uint32_t channels);

// Copies BGRA8 pixels into a CVPixelBuffer and queues HEVC hardware encoding.
// Safe to call from any non-realtime queue; consumes one inflight frame ticket
// acquired via dm_replay_clip_try_begin_frame().
void dm_replay_clip_submit_bgra(const void *bgra, int width, int height, size_t bytes_per_row, uint64_t pts_ns);

// Zero-copy Metal IOSurface target acquisition & submission for replay capture.
// Acquires one inflight ticket, pulls a BGRA8 IOSurface buffer from a bounded
// CVPixelBufferPool, and wraps it with CVMetalTextureCache for direct GPU render.
// Always pair a true return with dm_replay_clip_submit_metal_target(ticket, gpu_ok).
bool dm_replay_clip_acquire_metal_target(void *mtl_device, int width, int height, uint64_t now_ns,
                                         void **out_mtl_tex, void **out_ticket);
void dm_replay_clip_submit_metal_target(void *ticket, bool gpu_ok);

// Snapshots up to the last 30s (starting at a keyframe, >= 15 frames) plus matching
// stereo PCM audio and atomically writes an MP4 to out_mp4_path. Invokes done on main queue.
bool dm_replay_clip_save(const char *out_mp4_path, void (*done)(void *ctx, const char *path, int ok), void *ctx);
#endif

#ifdef __cplusplus
}
#endif
