// Beam Stream v1 host engine interface (Mac dmhost -> encrypted UDP/FEC -> iOS/desktop/Android clients).
#pragma once
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#ifdef DM_STREAM_WEAK
__attribute__((weak)) void dm_stream_init(void) {}
__attribute__((weak)) void dm_stream_shutdown(void) {}
__attribute__((weak)) int dm_stream_active(void) { return 0; }
__attribute__((weak)) int dm_stream_mute_local(void) { return 0; }
__attribute__((weak)) bool dm_stream_want_frame(uint64_t now_ns) { (void)now_ns; return false; }
__attribute__((weak)) void dm_stream_target_size(int *out_w, int *out_h) {
    if (out_w) *out_w = 0;
    if (out_h) *out_h = 0;
}
__attribute__((weak)) bool dm_stream_acquire_metal_target(void *mtl_device, int width, int height, uint64_t now_ns,
                                                          void **out_mtl_tex, void **out_ticket) {
    (void)mtl_device; (void)width; (void)height; (void)now_ns; (void)out_mtl_tex; (void)out_ticket;
    return false;
}
__attribute__((weak)) void dm_stream_submit_metal_target(void *ticket, bool gpu_ok) {
    (void)ticket; (void)gpu_ok;
}
__attribute__((weak)) void dm_stream_tap_audio(const int16_t *pcm, uint32_t frames, uint32_t channels) {
    (void)pcm; (void)frames; (void)channels;
}
__attribute__((weak)) void dm_stream_haptics_send(int player, uint32_t epoch,
                                                  const float amp_low[2], const float freq_low[2],
                                                  const float amp_high[2], const float freq_high[2]) {
    (void)player; (void)epoch; (void)amp_low; (void)freq_low; (void)amp_high; (void)freq_high;
}
#else
void dm_stream_init(void);
void dm_stream_shutdown(void);
int dm_stream_active(void);
int dm_stream_mute_local(void);
bool dm_stream_want_frame(uint64_t now_ns);
void dm_stream_target_size(int *out_w, int *out_h);
bool dm_stream_acquire_metal_target(void *mtl_device, int width, int height, uint64_t now_ns,
                                    void **out_mtl_tex, void **out_ticket);
void dm_stream_submit_metal_target(void *ticket, bool gpu_ok);
void dm_stream_tap_audio(const int16_t *pcm, uint32_t frames, uint32_t channels);
void dm_stream_haptics_send(int player, uint32_t epoch,
                            const float amp_low[2], const float freq_low[2],
                            const float amp_high[2], const float freq_high[2]);
#endif

#ifdef __cplusplus
}
#endif
