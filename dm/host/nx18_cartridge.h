// Shared on-device Single-App Cartridge & Dynamic Host Profile contract for NX 18 Beam for iOS.
// Layout under the app's Documents directory:
//   Documents/active_cartridge.json          one-shot boot handoff token:
//                                            {"title_id":"0100...","skip_gate":true,"program":0}
//   Documents/Games/<UPPERCASE_TITLE_ID>/
//     cartridge.json                         metadata (schema, title_id, name, version, build_id,
//                                            is_switch2, framework_relpath, signed_mode,
//                                            romfs_relpath, msl_relpath, pso_relpath,
//                                            last_played, installed_at)
//     Game_<TITLE_ID>.framework/Game_<TITLE_ID>
//                                            arm64-apple-ios MH_DYLIB carrying rewritten NSO sections
//                                            (also mirrored in <App>/Frameworks/ for SideStore mode)
//     dm/                                    profile.json, launcher.json, *.fixups.tsv, *.gates.bin,
//                                            *.gates.tsv, *.cuts.tsv, *.obs.tsv, nro.tsv,
//                                            shader_map.tsv, c1_full.tsv, cb_extent.tsv,
//                                            shader_pairs.tsv, pso_manifest.tsv
//     msl/                                   b-<DMSH_CHAIN>.img (or b-<DMSH_CHAIN>/ folder)
//     pso/                                   optional offline pipeline archive
//     romfs.img                              flat decrypted RomFS (default) or romfs.parts/
//     aoc/                                   optional add-on content (DLC)
//     save/                                  per-game save directory
//     cheats/                                Atmosphère cheat files
//     Companion/                             per-game user documents
//     captures/                              screenshots and video recordings
//     art/                                   icon.png, art.jpg, logo.png
//     log.txt                                per-game host log
#pragma once

#define NX18_CARTRIDGE_SCHEMA 1
#define NX18_GAMES_REL_DIR "Games"
#define NX18_ACTIVE_CARTRIDGE_FILE "active_cartridge.json"
#define NX18_CARTRIDGE_META_FILE "cartridge.json"
#define NX18_PROFILE_JSON_REL "dm/profile.json"

#ifdef __cplusplus
extern "C" {
#endif

// Load a game's runtime profile (dm/profile.json, emitted by dm/games/game.py runtime_json)
// into the universal DM_GAME_DYNAMIC host before dm_host_preload_start.
// Returns 0 on success, non-zero on error.
int dm_runtime_profile_load(const char *json_path);

// Returns 1 if a dynamic runtime profile has been loaded via dm_runtime_profile_load, else 0.
int dm_runtime_profile_loaded(void);

#ifdef __cplusplus
}
#endif
