// Bridging declarations for NX 18 Beam for iOS dual-mode boot (Gameplay Mode vs. Console Mode).
#pragma once

#include <stddef.h>
#include <stdint.h>

#ifdef __OBJC__
#import <UIKit/UIKit.h>
#endif

#ifdef __cplusplus
extern "C" {
#endif

// Host runtime hooks (weakly stubbed in HostBridgeWeak.c until linked with the dynamic host).
void dm_set_game_image_header(const void * _Nullable mh);
void dm_host_preload_start(int argc, char * _Nullable * _Nullable argv);
int dm_main(int argc, char * _Nullable * _Nullable argv);

#ifdef __OBJC__
UIViewController * _Nullable front_ios_root(void);
void front_ios_scene(UIWindowScene * _Nullable scene);
#else
void *front_ios_root(void);
void front_ios_scene(void *scene);
#endif
void front_ios_focus_event(int ev);
void front_ios_boot(void);
int front_ios_boot_ok(void);

// Active cartridge metadata exported during Gameplay Mode (NULL/empty in Console Mode or standalone apps).
const char * _Nullable dm_active_title_id(void);
const char * _Nullable dm_active_game_name(void);
const char * _Nullable dm_active_game_version(void);
void dm_profile_env(void);
int dm_apply_saved_game_settings(const char * _Nonnull title_id, const char * _Nonnull dm_dir);

// Dual-mode boot state exported to Swift Console UI.
int beam_ios_is_gameplay_mode(void);
int beam_ios_has_real_host(void);
const char * _Nonnull beam_ios_active_title_id(void);
const char * _Nonnull beam_ios_boot_diagnostic(void);

// Tears down Console Mode UI and launches the specified cartridge immediately in-process on the main thread
// with zero Console UI resident overhead. Returns 0 on transition (even if cartridge shows boot diagnostic),
// or negative error code if arguments/thread/window state prevented transition.
int beam_ios_launch_cartridge_now(const char * _Nonnull title_id, int skip_gate, int program_index);

// Writes Documents/active_cartridge.json atomically for zero-overhead Gameplay Mode handoff.
// Returns 0 on success, non-zero on error.
int beam_ios_write_active_cartridge(const char * _Nonnull title_id, int skip_gate, int program_index);

// Writes Documents/active_cartridge.json, schedules a local handoff notification,
// and optionally terminates cleanly after a brief delay so the next launch cold-boots Gameplay Mode.
int beam_ios_request_cartridge_handoff(const char * _Nonnull title_id,
                                       const char * _Nullable game_title,
                                       int skip_gate,
                                       int program_index,
                                       int exit_after_schedule);

// Embedded ZeroTier (libzt) offline identity provisioning for Console Settings UI.
int dm_zt_compiled(void);
int dm_zt_provision_identity(const char * _Nonnull storage_dir, char * _Nonnull out_node_id, int generate_if_missing);
int beam_ios_zerotier_node_id(char * _Nonnull out_buf, size_t out_cap, int generate_if_missing);

#ifdef __cplusplus
}
#endif
