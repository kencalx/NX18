// The in-game menu: GameMenu.swift builds it, GameMenuPanel.swift draws it as NX 18's panel (or a UIMenu with DM_GAME_MENU=system), the gamepad's menu button at the top centre opens it (DmGamepad.m). It holds the controller layout, the launcher
// settings the running game takes at once (front_ios.m dm_setting_live) and the cheats; the other settings stay on the settings screen before the game starts.
#pragma once
#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif
void *dm_game_menu(void *button);   // GameMenu.swift: a retained UIMenu, rebuilt each time it opens (DM_GAME_MENU=system); button: the UIButton showing it (unretained), whose open menu is updated when the documents' listing returns
bool dm_game_panel_open(void *anchor);   // GameMenuPanel.swift: NX 18's panel over the view controller the menu button (anchor, a UIView) is in; false when it cannot show
void dm_game_panel_close(void);   // closes it: dm_gamepad_panel_closed at once, then a short fade (it takes no touch meanwhile)
bool dm_game_panel_shown(void);
uint64_t dm_fs_last_commit_ns(void);   // hle_fs.c: the game's last save commit (CLOCK_MONOTONIC), 0 none yet: the panel header's "Saved 2 min ago"
void dm_gamepad_panel_closed(void);   // DmGamepad.m: the panel is gone: the menu button's hide timer starts, the controllers go back to the game once their buttons are released
int dm_pad_layout(void);   // DmGamepad.m: 0 = 2D, 1 = 3D, 2 = Tap (DM_GAME_PAD_LAYOUT's numbers)
bool dm_pad_layout_offered(int layout);   // Tap only in handheld mode
void dm_pad_layout_set(int layout);   // releases every touch first, and is saved for the next start
void dm_gamepad_touch_feedback(bool on);   // DM_TOUCH_HAPTICS
void dm_gamepad_touch_look(const char *env, const char *value);   // DM_TOUCH_SIZE or DM_TOUCH_OPACITY, at once (DmGamepad.m)
void dm_gamepad_motion_changed(void);   // Motion controls changed in the in-game menu: the phone's motion sensors follow (DmGamepad.m sensors_apply)
double dm_gamepad_size(void);   // the touch controls' size factor (DM_TOUCH_SIZE; 1 = Large)
bool dm_setting_live(const char *env, const char *value);   // front_ios.m: value NULL asks whether the running game takes env at once; otherwise applies it
void dm_setting_env(const char *env, const char *value);   // front_ios.m: a pick into the environment, under the lock a host thread copies such a variable under (front.h front_env_copy)
bool dm_setting_held(const char *env);   // front_ios.m: the front end holds this live setting's value while the game runs (Picture under Ultrawide): its row is shown disabled
const char *dm_setting_held_value(const char *env);   // front_ios.m: the value it holds then (a static string: stretch), which the row ticks in place of the saved choice; NULL when not held
const char *dm_setting_why(const char *env);   // front_ios.m: why this live setting does nothing at the moment, as the running game knows it (a static string), or NULL
bool dm_setting_working(const char *env);   // front_ios.m: the running game says this live setting's choice took effect at the last present (MetalFX upscaled)
void dm_exit_to_gate(void);   // front_ios.m: Exit and return to Gate, confirmed: the game ends as a program hand-over ends it, and the Gate shows at the next start (iOS only)
bool dm_gamepad_panel_open_now(void);   // DmGamepad.m: NX 18's panel opens now (whatever DM_GAME_MENU says), for a document picked in the UIMenu; true once it shows (iPhone and iPad only)
void dm_gamepad_menu_open(void);   // DmGamepad.m: the menu button shows and opens the in-game menu, as a tap on it does (a Launcher or Guide home screen shortcut while the game runs, LauncherShortcuts.swift)
int dm_gamepad_touch_hidden(void);   // DmGamepad.m: 0 the touch controls are drawn, 1 hidden while a controller is connected, 2 the Tap layout draws none (main thread)
// The cheats (dm/host/hle_cheats.c, as dm.h declares them) that GameMenu.swift's Cheats submenu lists and toggles: the file of this build in the cheats folder, Documents/cheats on the iPhone (main.m).
// They show nothing until the host has loaded them (dm_cheats_init, on the preload thread); a string returned points into hle_cheats.c's static arrays, and the menu copies it at once
int dm_cheats_found(void);
int dm_cheats_ncheats(void);
const char *dm_cheats_build(void);
const char *dm_cheats_version(void);
const char *dm_cheats_dir_path(void);
int dm_cheats_nothers(void);
const char *dm_cheat_name_at(int i);
const char *dm_cheat_why_at(int i);
const char *dm_cheat_section_at(int i);
int dm_cheat_kind_at(int i);
int dm_cheat_flags_at(int i);
int dm_cheat_on_at(int i);
void dm_cheat_toggle(int i);
void dm_cheats_reload(void);
int dm_cheats_master(void);
void dm_cheats_master_set(int on);
// In-game Amiibo virtual NFC reader bridge (front_ios.m -> hle_sdk16.c / loader.c)
bool dm_menu_has_nfp(void);
bool dm_menu_amiibo_name(char *out, int cap);
bool dm_menu_amiibo_dir(char *out, int cap);
void dm_menu_amiibo_remove(void);
void dm_menu_amiibo_pick(void);
void dm_menu_amiibo_scan_path(const char *path);
void dm_amiibo_picker_teardown(void);
// Read-only multiplayer status for in-game menu & Vitals (hle_net.c; false when offline)
bool dm_menu_net_status(char *out_title, int title_cap, char *out_subtitle, int sub_cap);
// 30-second instant replay clip buffer (replay_clip.m; front_ios.m / front_mac.m)
bool dm_replay_clip_available(void);
void dm_menu_save_clip(void *anchor);
// In-game Friends & Invite bridge (dm/host/social_bridge.h; front_ios.m / front_mac.m)
int dm_menu_social_friend_count(void);
bool dm_menu_social_friend_at(int idx, char *out_code, int code_cap, char *out_name, int name_cap, char *out_status, int status_cap, bool *out_online);
bool dm_menu_social_room_url(char *out_url, int cap);
bool dm_menu_social_send_invite(const char *friend_code);
bool dm_menu_social_copy_room_link(void);
#if TARGET_OS_IPHONE
// 30 s Vitals benchmark trigger/readout (DmVitals.m)
void dm_vitals_bench_start(void);
int dm_vitals_bench_status(char *out_title, int title_cap, char *out_sub, int sub_cap);
// iPhone Duo fold-split Companion Deck bridge (DmGamepad.m, front_ios.m, DuoCompanionDeck.swift)
void dm_duo_touch_set(const float *pts, int count);
void dm_duo_shake_set(bool on);
void dm_duo_turbo_mask_set(uint64_t mask);
void dm_duo_screenshot(void);
bool dm_duo_companion_enabled(void);
void dm_duo_companion_sync(void *parent_vc, double x, double y, double w, double h, bool active);
void dm_duo_companion_teardown(void);
#endif
// A short note over the game (front_ios.m): an SF Symbol and one line, about 5 s, VoiceOver says it. Main thread. The low-battery note uses it (PlayRecord.swift)
#ifdef __OBJC__
#import <Foundation/Foundation.h>
void dm_game_toast(NSString *text, NSString *symbol);
#endif
#ifdef __cplusplus
}
#endif
