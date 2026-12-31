// The in-game menu's notes that only the running game knows, shared by the iPhone's front end (front_ios.m dm_setting_why) and the Mac's (front_mac.m): why Upscaling,
// Sharpening or Anti-aliasing does nothing at the moment, from the present's last outcome (nvn_mtl.m, front.h DM_FX_* and the others). A short line for the row's note, or NULL.
// The menu reads it each time it builds its rows (GameMenu.swift gameMenuRow). Pure: the outcomes are passed in
#pragma once
#include <string.h>
#include "front.h"

// env: the setting's variable; fx, sharp, aa: mtl_present_fx_why(), mtl_present_sharp_why(), mtl_present_aa_why(); log: where the player finds the log ("Share log", "Show log")
static inline const char *front_setting_present_why(const char *env, int fx, int sharp, int aa, int share_log) {
    if (!env) return NULL;
    const char *failed = share_log ? "Couldn't start: see Share log" : "Couldn't start: see Show log";   // a pipeline that failed to build (a [RED] line in the log)
    if (!strcmp(env, "DM_PRESENT_UPSCALE")) switch (fx) {
        case DM_FX_STRETCHED: return "Not upscaling: picture is stretched";
        case DM_FX_NOT_LARGER: return "Not upscaling: picture isn't shown larger";
        case DM_FX_REFUSED: return "Not upscaling: MetalFX can't take this size";
        default: return NULL;   // upscaling, or Standard
    }
    if (!strcmp(env, "DM_PRESENT_SHARPEN")) switch (sharp) {
        case DM_SHARP_METALFX: return "Off while MetalFX upscales";
        case DM_SHARP_GAME_UPSCALER: return "Off while MetalFX runs the game's upscaler";
        case DM_SHARP_FORMAT: return "Not supported for this game's picture";
        case DM_SHARP_PIPELINE: return failed;
        default: return NULL;
    }
    if (!strcmp(env, "DM_POST_AA")) switch (aa) {
        case DM_AA_FORMAT: return "Not supported for this game's picture";
        case DM_AA_FAILED: return failed;
        default: return NULL;
    }
    return NULL;
}
static inline const char *front_setting_postfx_why(const char *env, int postfx, int share_log) {
    if (!env || strcmp(env, "DM_POST_FX")) return NULL;
    switch (postfx) {
    case DM_POSTFX_FORMAT: return "Not supported for this game's picture";
    case DM_POSTFX_FAILED: return share_log ? "Couldn't start: see Share log" : "Couldn't start: see Show log";
    default: return NULL;
    }
}

// The Frame generation row's status line (DM_FRAMEGEN): what it does right now, from the host's DM_FG_* (mtl_framegen_why) while it runs this start, else whether the player's
// choice made in game waits for the next start (on: the host decides at the start; off in game steps aside within a second, so that needs no line). want: the row's value now
// (DM_FRAMEGEN is 1); device: "phone", "iPad" or "Mac", for the heat line. Plain words, no switches (the owner's rule)
static inline const char *front_setting_framegen_why(int fg, int want, const char *device) {
    switch (fg) {
    case DM_FG_NONE: return want ? "Turns on at the next start" : NULL;
    case DM_FG_REPEAT: return want ? "Off: an env file runs the present repeat" : NULL;   // a test build whose env.txt forces the present repeat; a profile's present repeat runs with frame generation
    default: break;
    }
    if (!want) return NULL;   // turned off in game: real frames within a second
    switch (fg) {
    case DM_FG_WORKING: return "On: 60 pictures a second";
    case DM_FG_WORKING_120: return "On: 120 pictures a second";
    case DM_FG_AT_60: return "Waiting: the game is at 60 fps";
    case DM_FG_NOT_30: return "Waiting: works when the game runs at 30 fps";
    case DM_FG_HEAT: return device && !strcmp(device, "Mac") ? "Paused: the Mac is warm" : device && !strcmp(device, "iPad") ? "Paused: the iPad is warm" : "Paused: the phone is warm";
    case DM_FG_LOW_POWER: return "Paused: Low Power Mode";
    case DM_FG_BATTERY: return "Paused: Battery Saver";
    case DM_FG_MENUS: return "Off in menus and movies";
    case DM_FG_NO_MOTION: return "This game gives no motion data yet";
    case DM_FG_SCREEN: return "Waiting: needs a 60 Hz screen";
    case DM_FG_SCREEN_120: return "Waiting: needs a 120 Hz screen";
    case DM_FG_UNEVEN: return "Waiting: the game isn't steady at 30 fps";
    case DM_FG_UNEVEN_120: return "Waiting: the game isn't steady at 60 fps";
    case DM_FG_UNSUPPORTED: return "Not supported on this device";
    case DM_FG_STARTING: return "Getting ready";
    default: return NULL;
    }
}
// Motion controls (the Controls page's Controller group, pad_map.h): turned on in game after a start with motion off, it waits for the next start, since the front ends start their
// controllers' and the phone's motion sensors only at the start (DM_MOTION=0 never starts them). started_off: dm_pad_map_motion_started_off(); on: the map's motion is on now
static inline const char *front_setting_motion_why(const char *env, int started_off, int on) {
    return env && !strcmp(env, "DM_MOTION") && started_off && on ? "Turns on at the next start" : NULL;
}
// Spatial Audio (DM_SPATIAL_AUDIO, hle_spatial.c dm_spatial_audio_why): live status for both the iOS and Mac in-game menus.
// Plain words, no switch names, <= 60 chars (settings.py WHY_MAX).
static inline int front_spatial_audio_env(const char *env) {
    return env && !strcmp(env, "DM_SPATIAL_AUDIO");
}
static inline const char *front_setting_spatial_why(int why, const char *device) {
    switch (why) {
    case DM_SP_WHY_PASSTHROUGH_51: return "Direct 5.1 output on this audio device";
    case DM_SP_WHY_ACTIVE_PERSONAL_TRACKED: return "On: 5.1 Personalized Spatial Audio (head tracked)";
    case DM_SP_WHY_ACTIVE_PERSONAL_FIXED: return "On: 5.1 Personalized Spatial Audio (fixed)";
    case DM_SP_WHY_ACTIVE_TRACKED: return "On: 5.1 Spatial Audio (head tracked)";
    case DM_SP_WHY_ACTIVE_FIXED: return "On: 5.1 Spatial Audio (fixed)";
    case DM_SP_WHY_ACTIVE_SPEAKERS: return "On: 5.1 virtual surround on speakers";
    case DM_SP_WHY_SPEAKERS_STEREO: return "Stereo on speakers (pick Fixed for surround)";
    case DM_SP_WHY_HEADPHONES_OFF: return "Off for these headphones in Control Center";
    case DM_SP_WHY_ROUTE_STEREO: return "Waiting for headphones or a 5.1 device";
    case DM_SP_WHY_HEAT: return device && !strcmp(device, "Mac") ? "Paused: the Mac is warm" : device && !strcmp(device, "iPad") ? "Paused: the iPad is warm" : "Paused: the phone is warm";
    case DM_SP_WHY_LOW_POWER: return "Paused: Low Power Mode";
    case DM_SP_WHY_BATTERY: return "Paused: Battery Saver";
    case DM_SP_WHY_UNDERRUN: return "Paused: audio underrun protection";
    default: return NULL;
    }
}
