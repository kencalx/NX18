#ifndef NX18_RAY_FFI_H
#define NX18_RAY_FFI_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct RayByteBuf {
    uint8_t *ptr;
    size_t len;
    size_t cap;
} RayByteBuf;

void nx18_ray_string_free(char *ptr);
void nx18_ray_bytes_free(RayByteBuf buf);

char *nx18_ray_init(const char *files_dir);

// Profile & Friends
char *nx18_ray_get_profile_json(void);
char *nx18_ray_set_profile_name(const char *name);
char *nx18_ray_set_profile_avatar(const uint8_t *bytes, size_t len);
char *nx18_ray_sync_profile_with_mac(void);
char *nx18_ray_reset_standalone_identity(void);
char *nx18_ray_get_friends_snapshot_json(void);
char *nx18_ray_refresh_social_now(void);
char *nx18_ray_add_friend(const char *code_or_link);
char *nx18_ray_accept_friend(const char *code);
char *nx18_ray_send_chat_message(const char *friend_code, const char *text);

// Mac Beam Link
char *nx18_ray_pair_with_mac(const char *host, uint16_t port, const char *code, const char *device_name);
char *nx18_ray_get_mac_status_json(void);
char *nx18_ray_unpair_mac(void);
char *nx18_ray_list_mac_games_json(void);
RayByteBuf nx18_ray_fetch_mac_game_art(const char *title_id);
RayByteBuf nx18_ray_fetch_mac_game_logo(const char *title_id);

// Beam Stream v1
char *nx18_ray_start_stream_session(
    const char *title_id,
    uint16_t width,
    uint16_t height,
    uint16_t fps,
    uint32_t bitrate_kbps,
    const char *codec,
    bool hdr,
    bool mute_mac
);
char *nx18_ray_join_gameshare_party(const char *host, uint16_t port, const char *join_code, const char *device_name);
RayByteBuf nx18_ray_poll_video_packet(void);
RayByteBuf nx18_ray_poll_audio_pcm(void);
char *nx18_ray_poll_haptics_json(void);
void nx18_ray_send_input_state(
    uint64_t buttons,
    int32_t lx,
    int32_t ly,
    int32_t rx,
    int32_t ry,
    bool has_motion,
    float ax,
    float ay,
    float az,
    float gx,
    float gy,
    float gz,
    const float *touch_floats,
    size_t touch_float_count
);
void nx18_ray_note_frame_decoded(uint64_t decode_us);
void nx18_ray_request_stream_idr(void);
char *nx18_ray_get_stream_stats_json(void);
char *nx18_ray_stop_stream_session(void);

// Virtual Carts & Diagnostics
char *nx18_ray_inspect_nx_json(const char *nx_path);
char *nx18_ray_build_virtual_cart_json(const char *spec_json);
char *nx18_ray_get_build_progress_json(void);
char *nx18_ray_start_local_cart_server(const char *cart_dir, uint16_t port);
char *nx18_ray_stop_local_cart_server(void);
char *nx18_ray_get_tester_report_json(const char *codec_summary, const char *extra_notes, const char *log_tail);

#ifdef __cplusplus
}
#endif

#endif
