// Mac front end: with DM_WINDOW=1 open a window (CAMetalLayer, for the graphics backend to present frames) + keyboard and controllers → dm_input; the guest runs on a large-stack thread instead and the main thread belongs to AppKit.
// Without DM_WINDOW: the guest runs directly on the current thread, behaving the same as with no front end (windowless tests use this), with the task role a focused app has (front_role.h).
// The window is fullscreen-capable (the green button and ⌃⌘F); DM_FULLSCREEN=1 starts it that way. ⌘Q quits, and so does a controller's Home button held for 2 s and
// confirmed with A (home_quit.h); the left mouse button is the touchscreen.
// The in-game menu (dm/mac/GameMenuMac.swift, the iPhone's panel over the game): a short press of the controller's Home, Escape, or the app menu's Game Menu… (⌘,) opens it;
// the settings the running game takes at once (dm_setting_live), the presets, Cheats and More. The game keeps running and its input waits while it is up (game_menu_input.h).
// Cheats (hle_cheats.c): the Cheats menu's rows toggle, reload (⌘R) and open the cheats folder; its first item "Show Cheats
// Window" (⌘⇧C, or DM_CHEATS_WINDOW=1 at launch) opens a Cheats panel beside the game: sections, search, the master switch,
// safe mode, values, details and the import of cheat files (see the code below).
// Key map (Nintendo layout): WASD left stick, arrow keys D-pad (with Shift held: the right stick, for the camera), J=A K=B U=X I=Y, Q=L E=R, Z=ZL C=ZR, F=press left stick G=press right stick, Return=+ Tab=−, Space=shake the controller.
// Controllers: face buttons as on the iPhone, by position (right A, bottom B, top X, left Y) or on a Nintendo pad by its labels (pad_apple.h), shoulders L R, triggers ZL ZR, Menu + Options −, both sticks and their presses.
// Each controller is a player of its own (local co-op): the first one connected is player 1, together with the keyboard, the next player 2, and so on up to 8 (pad_slots.h);
// DM_PAD_MERGE=1 merges every controller into player 1 instead, DM_KBD_PLAYER=own makes the keyboard player 1 on its own, with the controllers from player 2 on.
#import <Cocoa/Cocoa.h>
#import <QuartzCore/CAMetalLayer.h>
#import <Metal/Metal.h>
#import <GameController/GameController.h>
#include "dm.h"
#include "front_drawable.h"   // DM_DRAWABLE_COUNT
#include "front_role.h"   // DM_FOREGROUND_ROLE
#include "front_mac_input.h"   // keyboard / controller routing across focus (DM_PAD_BACKGROUND)
#include "dm_input.h"
#include "front.h"
#include "hle.h"
#include "dm_gov.h"
#include "pad_slots.h"
#include "haptics_apple.h"
#include "motion_apple.h"
#include "motion_pro_mac.h"
#include "pad_jc1_mac.h"
#include "pad_apple.h"
#include "pad_hid_mac.h"
#include "pad_switch2_apple.h"
#include "front_capture.h"   // the player's screenshots (mac_capture)
#include "replay_clip.h"     // 30-second instant replay clip buffer
#include "dm_stream.h"       // Beam Stream v1 (DM_STREAM_HEADLESS)
#include "dm_ioreport.h"     // sudoless Apple Silicon Energy Model telemetry
#include "social_bridge.h"   // in-game Friends & Invite bridge
#include "mii_db.h"          // in-game Mii Studio applet overlay (front_mii_applet)
static int s2pad_player(s2_pad *d);   // the Switch 2 pads' player slots (below, beside the raw HID pads')
static void s2pad_read(s2_pad *d);
static void (*g_merge_sink)(const dm_haptic_state *);   // DM_PAD_MERGE: where player 1's rumble goes, the pads last used (merge_rumble_to): NULL for GameController's
static void merge_rumble_to(void (*sink)(const dm_haptic_state *));
#include "home_quit.h"
#include "home_quit_mac.h"
#include "game_menu_input.h"   // the in-game menu's input (gm_*)
#include "front_setting.h"     // its rows' notes from the present (dm_setting_why)
#include "hle_haptics.h"       // dm_haptics_set_enabled: Game rumble from the menu
#include "save_sync.h"         // front_save_sync_fetch: macOS iCloud .icloud placeholder download
#include "ctrl_prompt.h"
#include <signal.h>
#include <math.h>
#include <strings.h>
#import <IOKit/ps/IOPowerSources.h>
#import <IOKit/ps/IOPSKeys.h>
// The power state for the power detail line (hle_nvn.c power_detail, DM_POWER_DETAIL): the internal battery's level and charging state (IOPowerSources; a Mac with no battery
// has none, and the line says so once) and Low Power Mode (NSProcessInfo). Both are safe off the main thread
int dm_power_source(int *pct, int *state, int *lpm) {
    int known = 2; *pct = -1; *state = 0; *lpm = NSProcessInfo.processInfo.lowPowerModeEnabled;
    CFTypeRef info = IOPSCopyPowerSourcesInfo(); if (!info) return known;
    CFArrayRef list = IOPSCopyPowerSourcesList(info);
    for (CFIndex i = 0, n = list ? CFArrayGetCount(list) : 0; i < n; i++) {
        CFDictionaryRef d = IOPSGetPowerSourceDescription(info, CFArrayGetValueAtIndex(list, i));
        CFStringRef type = d ? CFDictionaryGetValue(d, CFSTR(kIOPSTypeKey)) : NULL;
        if (!type || CFStringCompare(type, CFSTR(kIOPSInternalBatteryType), 0) != kCFCompareEqualTo) continue;
        int cur = -1, max = -1; CFNumberRef v;
        if ((v = CFDictionaryGetValue(d, CFSTR(kIOPSCurrentCapacityKey)))) CFNumberGetValue(v, kCFNumberIntType, &cur);
        if ((v = CFDictionaryGetValue(d, CFSTR(kIOPSMaxCapacityKey)))) CFNumberGetValue(v, kCFNumberIntType, &max);
        if (cur >= 0 && max > 0) *pct = (int)lround(100.0 * cur / max);
        CFStringRef src = CFDictionaryGetValue(d, CFSTR(kIOPSPowerSourceStateKey));
        CFBooleanRef chg = CFDictionaryGetValue(d, CFSTR(kIOPSIsChargingKey)), full = CFDictionaryGetValue(d, CFSTR(kIOPSIsChargedKey));
        int ac = src && CFStringCompare(src, CFSTR(kIOPSACPowerValue), 0) == kCFCompareEqualTo;
        *state = !ac ? 1 : chg && CFBooleanGetValue(chg) ? 2 : full && CFBooleanGetValue(full) ? 3 : 4;   // on AC, neither charging nor full: held below full (optimized charging)
        known |= 1; break;
    }
    if (list) CFRelease(list);
    CFRelease(info);
    return known;
}
#include <sys/stat.h>

static CAMetalLayer *g_layer;
static uint64_t g_btn;
static uint64_t g_mouse_pad_btn;   // R/ZR (or L/ZL in left-hand mode) mapped from mouse clicks while pointer capture is active
static int g_w, g_a, g_s, g_d;
static int g_rl, g_ru, g_rr, g_rd;   // arrow keys pressed with Shift held: the right stick (each goes back up as it went down, whatever Shift does meanwhile)
static front_mac_input g_in = {.key = 1, .kbd_on = 1, .pad_on = 1};   // main thread: keyboard/mouse and controller routing across focus, minimize and modal boxes (front_mac_input.h)
static int g_focus_keep;   // DM_FOCUS_KEEP=1: the game stays InFocus when the window resigns key

void *front_metal_layer(void) { return (__bridge void *)g_layer; }
static _Atomic int g_screen_fps;   // the window's screen's maximumFramesPerSecond, kept up to date when the window moves to another screen
int front_screen_max_fps(void) { return g_screen_fps; }
// The screen's own rate, kept while front_screen_match holds a mode it switched to (a ProMotion screen at a fixed 60 Hz for a 60 fps stretch is still a 120 Hz screen for 40 fps,
// hle_nvn.c fps40_refused; upstream 5fc927d5e). Written on the main thread where the screen's own mode is read: screen_refresh while no switch of this host's holds, and on a switch back
static _Atomic int g_screen_native_fps;
int front_screen_capable_fps(void) { int hz = g_screen_native_fps; return hz > 0 ? hz : g_screen_fps; }
static CGDisplayModeRef g_match_orig;   // below: the screen's own mode while this host holds a switch (NULL = none)
static _Atomic CGDirectDisplayID g_screen_id;   // the window's screen (screen_refresh); 0 until the window is up, then the main display stands in
int front_display_pixels(int *w, int *h) {
    CGDirectDisplayID id = g_screen_id; CGDisplayModeRef m = CGDisplayCopyDisplayMode(id ? id : CGMainDisplayID()); if (!m) return 0;
    int a = (int)CGDisplayModeGetPixelWidth(m), b = (int)CGDisplayModeGetPixelHeight(m); CGDisplayModeRelease(m);
    if (a <= 0 || b <= 0) return 0;
    *w = a; *h = b; return 1;
}
static _Atomic int g_screen_variable_refresh;
int front_screen_variable_refresh(void) { return g_screen_variable_refresh; }
void mtl_present_edr_headroom(float h);   // nvn_mtl.m: live display EDR headroom for Auto-HDR & Display P3 (DM_AUTO_HDR=1/2)
static int parse_auto_hdr(const char *v) {
    if (!v || !*v || !strcasecmp(v, "off")) return 0;
    if (!strcasecmp(v, "neural")) return 2;
    if (!strcasecmp(v, "curve")) return 1;
    int n = atoi(v);
    return n == 2 ? 2 : (n != 0 ? 1 : 0);
}
static void screen_refresh(NSScreen *screen) {   // main thread: refresh capabilities of the current screen and mode, including a mode change without moving the window
    if (!screen) return;
    g_screen_fps = (int)screen.maximumFramesPerSecond;
    if (!g_match_orig) g_screen_native_fps = g_screen_fps;
    g_screen_id = [screen.deviceDescription[@"NSScreenNumber"] unsignedIntValue];
    g_screen_variable_refresh = screen.minimumRefreshInterval > 0 && screen.maximumRefreshInterval > screen.minimumRefreshInterval;
    CGFloat edr = screen.maximumExtendedDynamicRangeColorComponentValue;
    if (edr > 0) mtl_present_edr_headroom((float)edr);
}
static _Atomic int g_fullscreen;   // the window is in fullscreen (set when it has entered and when it has left)
// The software keyboard input box is up (front_text_input). The game window is not key then, which is not a focus change the game should see: on hardware the inline keyboard is drawn inside
// the game, which keeps its focus, and ShowKeyboard's applet sends its own out-of-focus / in-focus pair (DM_APPLET). Monster Hunter Rise dropped the hunter's name after the round trip and asked again. Main thread only
static int g_text_box;
int front_fullscreen(void) { return g_fullscreen; }   // nvn_mtl.m link_latency: frame latency 2 in variable-refresh fullscreen
// The screen's refresh rate matched to the game's frame rate in fullscreen (front_screen_match, from PR #79; DM_SCREEN_MATCH=0 turns it off). 60 fps on a 144 Hz screen cannot be paced
// evenly: the display link counts a tick on the refresh nearest each 1/60 s slot (nvn_mtl.m link_range), so frames stay up 2 and 3 refreshes in turn (13.9 / 20.8 ms) and Apple's HUD shows
// the frame interval jumping between them. In fullscreen, a screen whose rate is not a multiple of the game's switches to the mode of the same size with the highest rate that is (144 → 120 Hz
// for 60 and 30 fps), for this app only: macOS switches it back when the host quits, crashes included, and leaving fullscreen or that screen switches it back at once. A window keeps the
// screen's rate, because the switch changes the whole screen for every app and most external screens go black for a second or more. A screen with no such mode keeps the virtual ticks.
// A variable-refresh screen (ProMotion) in fullscreen switches to a fixed-rate mode of the same size at a multiple of the game's rate (120 → 60 Hz for 60 and 30 fps), though its own
// rate is a multiple: there the display link at 60 Hz missed its targets (every present a 120 Hz refresh late and every other tick skipped, 40 fps on an M5 Pro at frame latency 2;
// 1 → 2 → 3 vsync steps at latency 1, issue #347), and the fixed 60 Hz mode held 60.0 fps at latency 1 (docs/reference/frame-rate.md). A screen with no such mode keeps its rate, and
// the 120 Hz link paces it (nvn_mtl.m link_vrr_120)
static NSWindow *g_win; static _Atomic int g_match_want;   // the game's window; the frame rate to match (0 = not known yet), written by the present thread only
// The window is covered (NSWindowDidChangeOcclusionStateNotification below): the Mac's GPU clock keeper stands down (nvn_gpu_keep.inc gk_allowed)
static _Atomic int g_win_covered;
int front_window_covered(void) { return g_win_covered; }
static CGDirectDisplayID g_match_id; static int g_match_orig_vrr;   // main thread: the screen this host switched (its own mode: g_match_orig above) and whether that mode is variable-refresh
static double mode_hz(CGDisplayModeRef m) { double hz = CGDisplayModeGetRefreshRate(m); return hz > 0 ? hz : 0; }   // 0 = not known (older built-in screens report none)
static int hz_multiple(double hz, int fps) { double k = round(hz / fps); return k >= 1 && fabs(hz / fps - k) < 0.01; }   // 59.94 Hz counts as 60
static CGError screen_set_mode(CGDirectDisplayID id, CGDisplayModeRef m) {   // for this app only (kCGConfigureForAppOnly)
    CGDisplayConfigRef cfg; CGError r = CGBeginDisplayConfiguration(&cfg);
    if (r != kCGErrorSuccess) return r;
    r = CGConfigureDisplayWithDisplayMode(cfg, id, m, NULL);
    if (r != kCGErrorSuccess) { CGCancelDisplayConfiguration(cfg); return r; }
    return CGCompleteDisplayConfiguration(cfg, kCGConfigureForAppOnly);
}
static void screen_match_restore(int on_it) {   // main thread: the screen this host switched gets its own mode again; on_it: the window is on that screen
    double hz = mode_hz(g_match_orig); CGError r = screen_set_mode(g_match_id, g_match_orig);
    LOG("front end: screen %s %.0f Hz", r == kCGErrorSuccess ? "back at" : "could not be switched back to", hz);
    if (r == kCGErrorSuccess && on_it) { if (hz > 0) g_screen_fps = g_screen_native_fps = (int)round(hz); g_screen_variable_refresh = g_match_orig_vrr; }   // the screen observer may not show the mode yet
    CGDisplayModeRelease(g_match_orig); g_match_orig = NULL;
}
static void screen_match_apply(void) {   // main thread: on a new frame rate, on entering and leaving fullscreen and on a move to another screen
    static int off = -1; if (off < 0) { const char *e = getenv("DM_SCREEN_MATCH"); off = e && !strcmp(e, "0"); if (off) LOG("front end: the screen keeps its refresh rate in fullscreen too (DM_SCREEN_MATCH=0)"); }
    NSScreen *scr = g_win.screen; int want = g_match_want, full = (g_win.styleMask & NSWindowStyleMaskFullScreen) != 0;
    CGDirectDisplayID id = scr ? [scr.deviceDescription[@"NSScreenNumber"] unsignedIntValue] : kCGNullDirectDisplay;
    if (g_match_orig && (!full || id != g_match_id)) screen_match_restore(id == g_match_id);
    if (off || !full || want <= 0 || !scr) return;
    CGDisplayModeRef cur = CGDisplayCopyDisplayMode(id);
    if (!cur) return;
    double hz = mode_hz(cur);
    // the current mode is variable-refresh: the screen's own mode as screen_refresh saw it; one this host switched to as it chose it (the screen observer may lag), so a
    // fixed mode is never left for the variable one at a rate it already matches
    int vrr = !g_match_orig ? g_screen_variable_refresh : CGDisplayModeGetIODisplayModeID(cur) == CGDisplayModeGetIODisplayModeID(g_match_orig) ? g_match_orig_vrr : 0;
    if (!vrr && (hz <= 0 || hz_multiple(hz, want))) {   // already a multiple, or not known
        if (g_match_orig && hz > 0) g_screen_fps = (int)round(hz);   // the screen this host switched: its rate from the mode, which maximumFramesPerSecond (the screen observer) may not show yet
        CGDisplayModeRelease(cur); return;
    }
    size_t w = CGDisplayModeGetWidth(cur), h = CGDisplayModeGetHeight(cur), pw = CGDisplayModeGetPixelWidth(cur), ph = CGDisplayModeGetPixelHeight(cur);
    CFArrayRef modes = CGDisplayCopyAllDisplayModes(id, (__bridge CFDictionaryRef)@{(__bridge NSString *)kCGDisplayShowDuplicateLowResolutionModes: @YES});
    CGDisplayModeRef pick = NULL; double pick_hz = 0;
    for (CFIndex i = 0; modes && i < CFArrayGetCount(modes); i++) {
        CGDisplayModeRef m = (CGDisplayModeRef)CFArrayGetValueAtIndex(modes, i); double r = mode_hz(m);
        if (CGDisplayModeGetWidth(m) != w || CGDisplayModeGetHeight(m) != h || CGDisplayModeGetPixelWidth(m) != pw || CGDisplayModeGetPixelHeight(m) != ph || !CGDisplayModeIsUsableForDesktopGUI(m)) continue;
        // on a variable-refresh screen only a fixed-rate mode: not the current one, nor one at its rate (the variable mode at the screen's top rate)
        if (vrr && (CGDisplayModeGetIODisplayModeID(m) == CGDisplayModeGetIODisplayModeID(cur) || (hz > 0 && fabs(r - hz) < 0.5))) continue;
        if (hz_multiple(r, want) && r > pick_hz) { pick = m; pick_hz = r; }
    }
    if (!pick && vrr && (hz <= 0 || hz_multiple(hz, want))) LOG("front end: variable-refresh screen at %.0f Hz has no fixed-rate mode of this size at a multiple of %d Hz: it keeps its rate", hz, want);
    else if (!pick) LOG("front end: screen at %.0f Hz has no mode of this size at a multiple of %d Hz: frames are paced on the nearest refreshes", hz, want);
    else {
        CGError r = screen_set_mode(id, pick);
        LOG("front end: %sscreen at %.0f Hz %s %s%.0f Hz for %d fps in fullscreen (DM_SCREEN_MATCH=0 keeps it)", vrr ? "variable-refresh " : "", hz, r == kCGErrorSuccess ? "switched to" : "could not be switched to", vrr ? "fixed " : "", pick_hz, want);
        if (r == kCGErrorSuccess) {
            if (!g_match_orig) { g_match_orig = CGDisplayModeRetain(cur); g_match_id = id; g_match_orig_vrr = vrr; }
            g_screen_fps = (int)round(pick_hz);   // the screen observer may not show the new mode yet: its rate, and whether it is variable (back to the screen's own mode: as that was)
            g_screen_variable_refresh = CGDisplayModeGetIODisplayModeID(pick) == CGDisplayModeGetIODisplayModeID(g_match_orig) ? g_match_orig_vrr : vrr ? 0 : g_screen_variable_refresh;
        }
    }
    if (modes) CFRelease(modes);
    CGDisplayModeRelease(cur);
}
void front_screen_match(int fps) {
    if (!g_layer || g_match_want == fps) return;   // no window (a windowless run's main thread runs the guest), or the rate as before
    g_match_want = fps; dispatch_async(dispatch_get_main_queue(), ^{ screen_match_apply(); });
}
// The pointer hides on game input while it is over the picture of the active game window (issue #675): AppKit shows it again when the mouse moves, and when
// the window loses focus. The title bar, other windows and other apps keep theirs; the mouse is the touch screen (DmGameView), and moving it shows the pointer
static void cursor_hide_for_input(void) {
    if (!g_win.isKeyWindow || !NSApp.isActive) return;
    NSView *v = g_win.contentView;
    if (NSPointInRect([v convertPoint:g_win.mouseLocationOutsideOfEventStream fromView:nil], v.bounds)) [NSCursor setHiddenUntilMouseMoves:YES];
}
static void push(void) {
    int32_t lx = (g_d - g_a) * 32767, ly = (g_w - g_s) * 32767;
    int32_t rx = (g_rr - g_rl) * 32767, ry = (g_ru - g_rd) * 32767;
    dm_input_set(g_btn | g_mouse_pad_btn, lx, ly, rx, ry);
}
static int key_bit(unsigned short code) {
    switch (code) {
        case 38: return 0;  case 40: return 1;  case 32: return 2;  case 34: return 3;    // J K U I → A B X Y
        case 3: return 4;   case 5: return 5;                                            // F G → press stick
        case 12: return 6;  case 14: return 7;  case 6: return 8;   case 8: return 9;    // Q E Z C → L R ZL ZR
        case 36: return 10; case 48: return 11;                                          // Return Tab → + −
        case 123: return 12; case 126: return 13; case 124: return 14; case 125: return 15; // ← ↑ → ↓
    }
    return -1;
}
// fn held with a letter: the arrow and function keys carry the same modifier flag, so the key must be a letter for this to be a Globe shortcut
static int fn_shortcut(NSEvent *e) {
    NSString *s = e.charactersIgnoringModifiers;
    return (e.modifierFlags & NSEventModifierFlagFunction) && s.length == 1 && [[NSCharacterSet letterCharacterSet] characterIsMember:[s characterAtIndex:0]];
}
static ctrl_prompt g_cp; static int g_cp_confirm, g_cp_cancel;   // the controller applet's prompt (front_ctrl_support) and a key pressed in it since its last step
static int cp_poll(void);
static gm_phase g_gm;   // the in-game menu (below, gm_open): while it is up, and until nothing is held after it, the controllers and the keyboard are its
static void gm_pad(int p, uint64_t m, int32_t lx, int32_t ly);
static int gm_key_event(NSEvent *e, int down);
static void gm_release(void);
static int g_mouse_captured;
static void mouse_capture_set(int on);
static void on_key(NSEvent *e, int down) {
    if (!g_in.kbd_on) return;
    unsigned short c = e.keyCode;
    if (cp_blocks_input(g_cp.phase)) {   // the prompt has the keyboard: Return or J (A) is done, Escape or K (B) closes it, no key reaches the game
        if (down && g_cp.phase == CP_OPEN) { if (c == 53 || c == 40) g_cp_cancel = 1; else if (c == 36 || c == 38) g_cp_confirm = 1; cp_poll(); }
        return;
    }
    if (down && c == GM_OPEN_KEY && g_mouse_captured) { mouse_capture_set(0); return; }   // first Escape releases pointer lock without opening the in-game menu
    if (gm_key_event(e, down)) return;   // the in-game menu's keys, or Escape opening it
    switch (c) { case 13: g_w = down; break; case 0: g_a = down; break; case 1: g_s = down; break; case 2: g_d = down; break; }
    // An arrow key pressed with Shift held is the right stick until it is released; without Shift, the D-pad. The keyboard had no right stick: a 3D game's camera
    // could be turned only with a controller (Donkey Kong Bananza)
    int *rs = c == 123 ? &g_rl : c == 126 ? &g_ru : c == 124 ? &g_rr : c == 125 ? &g_rd : NULL;
    if (rs && (down ? (e.modifierFlags & NSEventModifierFlagShift) != 0 : *rs)) { *rs = down; push(); return; }
    int b = key_bit(c);
    uint64_t m = b >= 0 ? 1ull << b : c == 49 ? DM_BTN_SHAKE : 0;   // Space: shaken while held
    g_btn = down ? (g_btn | m) : (g_btn & ~m);
    if (down && (m || c == 13 || c == 0 || c == 1 || c == 2)) cursor_hide_for_input();   // a key the game takes (WASD: the left stick)
    push();
}

// Physical controllers (GameController) go to dm_pad_set_player, mapped as the iPhone's (DmGamepad.m read_pad, same layout); player 1's is ORed with the keyboard, a stick takes
// whichever is deflected more (hle_hid.c). DM_KEYS uses player 1's path, so player 1's controller touched during a script takes it over.
// Players: every controller with an extended gamepad profile holds a slot (pad_slots.h: player 1 first, a reconnected controller gets its player back), and hle_hid.c reports
// player n on its own npad while the slot is held (dm_pad_players). A one-player game that supports only No1 / Handheld still sees every controller as player 1 (hle_hid.c).
// With DM_PAD_MERGE=1 every controller is player 1, as before (the last one moved wins; when the last one goes away its buttons and sticks are released)
static pad_slots g_slots;
static GCController *g_held[DM_PLAYERS];   // the controller of each slot, kept alive while it holds it (the slot table keys on its pointer)
static int g_merge, g_kbd_own;
static int32_t pad_axis(float v) { return (int32_t)(fmaxf(-1.f, fminf(1.f, v)) * DM_STICK_MAX); }
// A controller's state for player p, GameController or raw HID: a pressed button or a stick past 15% hides the pointer (cursor_hide_for_input), a resting stick's drift does not.
// The game gets it through the player's controller map (pad_map.h: pad PAD_MAP_NINTENDO for a pad whose buttons match by label, own its own dead zone); the in-game menu gets it
// unmapped (gm_pad_route), as joining, the Home prompt and the controller prompt read it before this
static void pad_set(int p, unsigned pad, float own, uint64_t m, int32_t lx, int32_t ly, int32_t rx, int32_t ry) {
    int32_t s[4] = {lx, ly, rx, ry};
    pad_map pm = dm_pad_map();
    if (!gm_pad_route(g_gm, &pm, pad, own, &m, s)) { gm_pad(p, m, lx, ly); return; }   // the in-game menu has the controllers: none of it reaches the game
    const int32_t dead = DM_STICK_MAX * 15 / 100;
    if (m || abs(s[0]) > dead || abs(s[1]) > dead || abs(s[2]) > dead || abs(s[3]) > dead) cursor_hide_for_input();
    dm_pad_set_player(p, m, s[0], s[1], s[2], s[3]);
}
static void hq_poll(void);
static home_quit g_hq;   // the Home button's hold and quit prompt (home_quit.h): while the prompt is open the controllers' input goes to it, not to the game
static int g_press_to_join;   // DM_PAD_PRESS_TO_JOIN=1, below pad_read
static int pad_join(const void *owner, const char *name);
static const char *pad_name(GCController *c);
static void pad_lights(GCController *c, int p);
static void pads_motion_changed(GCController *gone);
// GameController's controllers that the host reads from their HID reports instead, so they stay unread here: identical pads (pad_hid_mac.h) and original Joy-Cons (pad_jc1_mac.h)
static int pad_gc_unread(GCController *c) { return hidpad_gc_unread(c) || jc1_gc_unread(c); }
static void pad_read(GCExtendedGamepad *g) {
    if (!g_in.pad_on) return;
    hq_poll(); if (hq_blocks_input(g_hq.phase)) return;
    if (pad_gc_unread(g.controller)) return;
    hidpad_gc_event(g.controller);
    int p = g_merge ? 0 : pad_slot_of(&g_slots, (__bridge const void *)g.controller);
    if (p < 0 && !g_press_to_join) return;
    uint64_t m = dm_pad_face(g);   // by position, a Nintendo pad by its labels
    #define K(btn, bit) if (btn.isPressed) m |= bit
    K(g.leftShoulder, DM_BTN_L); K(g.rightShoulder, DM_BTN_R); K(g.leftTrigger, DM_BTN_ZL); K(g.rightTrigger, DM_BTN_ZR);
    K(g.buttonMenu, DM_BTN_PLUS); K(g.buttonOptions, DM_BTN_MINUS); K(g.leftThumbstickButton, DM_BTN_LS); K(g.rightThumbstickButton, DM_BTN_RS);   // nil on pads without them: not pressed
    K(g.dpad.left, DM_BTN_LEFT); K(g.dpad.up, DM_BTN_UP); K(g.dpad.right, DM_BTN_RIGHT); K(g.dpad.down, DM_BTN_DOWN);
    #undef K
    if (p < 0) {   // DM_PAD_PRESS_TO_JOIN=1: it joins at its first button
        GCController *c = g.controller; if (!m || (p = pad_join((__bridge const void *)c, pad_name(c))) < 0) return;
        g_held[p] = c; pad_lights(c, p); dm_motion_attach(c, p); pads_motion_changed(nil);
    }
    if (cp_poll()) return;   // the controller applet's prompt has the controllers (front_ctrl_support)
    if (m) merge_rumble_to(NULL);   // DM_PAD_MERGE: a button on this controller takes player 1's rumble back from a Switch 2 pad or Joy-Cons read from HID
    dm_haptics_apple_controller(p, g.controller);
    int32_t s[4] = {pad_axis(g.leftThumbstick.xAxis.value), pad_axis(g.leftThumbstick.yAxis.value), pad_axis(g.rightThumbstick.xAxis.value), pad_axis(g.rightThumbstick.yAxis.value)};
    hidpad_kp20_sticks(g.controller, s);   // a Betop Kunpeng 20 in NS mode over USB: GameController's sticks read nothing, its report 0x30's do (pad_hid_mac.h)
    pad_set(p, dm_pad_map_pad(g.controller), 0, m, s[0], s[1], s[2], s[3]);
}
// The player's screenshot (captures-album.md): Capture on a controller, or the app menu's Take Screenshot (⇧⌘S). front_capture.h names the file in DM_ROOT/Captures (the
// game's Application Support folder, which Beam's Album reads) and the graphics side draws the game picture into it. A small notice shows at the window's top left for two seconds
static NSView *g_cap_notice;
static void mac_capture_notice(NSString *text) {
    NSView *host = g_win.contentView; if (!host) return;
    [g_cap_notice removeFromSuperview];
    NSTextField *l = [NSTextField labelWithString:text];
    l.font = dm_ui_font(14, NSFontWeightSemibold); l.textColor = NSColor.whiteColor; l.translatesAutoresizingMaskIntoConstraints = NO;
    NSView *pill = [NSView new]; pill.wantsLayer = YES; pill.translatesAutoresizingMaskIntoConstraints = NO;
    pill.layer.backgroundColor = [NSColor colorWithWhite:0.08 alpha:0.86].CGColor; pill.layer.cornerRadius = 12; pill.layer.cornerCurve = kCACornerCurveContinuous;
    [pill addSubview:l]; [host addSubview:pill];
    [NSLayoutConstraint activateConstraints:@[
        [pill.leadingAnchor constraintEqualToAnchor:host.safeAreaLayoutGuide.leadingAnchor constant:12], [pill.topAnchor constraintEqualToAnchor:host.safeAreaLayoutGuide.topAnchor constant:10],
        [l.leadingAnchor constraintEqualToAnchor:pill.leadingAnchor constant:14], [l.trailingAnchor constraintEqualToAnchor:pill.trailingAnchor constant:-14],
        [l.topAnchor constraintEqualToAnchor:pill.topAnchor constant:8], [l.bottomAnchor constraintEqualToAnchor:pill.bottomAnchor constant:-8]]];
    g_cap_notice = pill;
    NSAccessibilityPostNotificationWithUserInfo(NSApp, NSAccessibilityAnnouncementRequestedNotification, @{NSAccessibilityAnnouncementKey: text});
    __weak NSView *weak = pill;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        NSView *p = weak; if (!p) return;
        [NSAnimationContext runAnimationGroup:^(NSAnimationContext *c) { c.duration = 0.3; p.animator.alphaValue = 0; } completionHandler:^{ [p removeFromSuperview]; if (g_cap_notice == p) g_cap_notice = nil; }];
    });
}
static void mac_capture(void) {   // main thread
    if (!front_capture_screenshot(^(NSString *path, BOOL ok, CGImageRef thumb) { (void)path; (void)thumb; mac_capture_notice(ok ? @"Screenshot saved" : @"Couldn't save the screenshot"); }))
        LOG("capture: a screenshot is still being saved, or the Captures folder cannot be made");
}
void dm_mac_capture(void) { mac_capture(); }   // the in-game menu's Take Screenshot (GameMenu.swift macMoreRows), once the panel has gone
static void mac_clip_done_(void *ctx, const char *path, int ok) {
    (void)ctx; (void)path;
    mac_capture_notice(ok ? @"30-second clip saved" : @"Clip buffer warming up…");
}
static void mac_save_clip(void) {   // main thread
    NSString *path = front_capture_name(front_capture_dir(), @"mp4", NSDate.date);
    if (!path) { mac_capture_notice(@"Couldn't save clip"); return; }
    if (!dm_replay_clip_save(path.fileSystemRepresentation, mac_clip_done_, NULL))
        mac_capture_notice(@"Clip buffer warming up…");
}
void dm_mac_save_clip(void) { mac_save_clip(); }
void dm_menu_save_clip(void *anchor) { (void)anchor; mac_save_clip(); }

// Switch 2-style social toast pill over the Mac game window (triggered by DistributedNotificationCenter org.nx18.social.toast or in-game menu)
static NSView *g_social_toast; static uint64_t g_social_toast_gen;
static void mac_social_toast(NSString *text, NSString *symbol) {
    NSView *host = g_win.contentView; if (!host || !text.length) return;
    [g_social_toast removeFromSuperview];
    NSView *pill = [NSView new]; pill.wantsLayer = YES; pill.translatesAutoresizingMaskIntoConstraints = NO;
    pill.layer.backgroundColor = [NSColor colorWithWhite:0.08 alpha:0.88].CGColor;
    pill.layer.cornerRadius = 16; pill.layer.cornerCurve = kCACornerCurveContinuous;
    pill.layer.borderColor = [NSColor colorWithWhite:1.0 alpha:0.18].CGColor; pill.layer.borderWidth = 1;
    NSTextField *l = [NSTextField labelWithString:text];
    l.font = dm_ui_font(14, NSFontWeightSemibold); l.textColor = NSColor.whiteColor; l.translatesAutoresizingMaskIntoConstraints = NO;
    l.lineBreakMode = NSLineBreakByTruncatingTail;
    NSImage *sym = symbol.length ? [NSImage imageWithSystemSymbolName:symbol accessibilityDescription:nil] : nil;
    NSImageView *iv = sym ? [NSImageView imageViewWithImage:sym] : nil;
    if (iv) { iv.contentTintColor = [NSColor colorWithRed:1.0 green:0.55 blue:0.45 alpha:1]; iv.translatesAutoresizingMaskIntoConstraints = NO; [pill addSubview:iv]; }
    [pill addSubview:l]; [host addSubview:pill];
    NSMutableArray<NSLayoutConstraint *> *cs = [NSMutableArray arrayWithArray:@[
        [pill.leadingAnchor constraintEqualToAnchor:host.safeAreaLayoutGuide.leadingAnchor constant:14],
        [pill.topAnchor constraintEqualToAnchor:host.safeAreaLayoutGuide.topAnchor constant:12],
        [pill.widthAnchor constraintLessThanOrEqualToConstant:420],
        [l.trailingAnchor constraintEqualToAnchor:pill.trailingAnchor constant:-14],
        [l.topAnchor constraintEqualToAnchor:pill.topAnchor constant:9],
        [l.bottomAnchor constraintEqualToAnchor:pill.bottomAnchor constant:-9]]];
    if (iv) {
        [cs addObjectsFromArray:@[
            [iv.leadingAnchor constraintEqualToAnchor:pill.leadingAnchor constant:12],
            [iv.centerYAnchor constraintEqualToAnchor:pill.centerYAnchor],
            [iv.widthAnchor constraintEqualToConstant:18], [iv.heightAnchor constraintEqualToConstant:18],
            [l.leadingAnchor constraintEqualToAnchor:iv.trailingAnchor constant:8]]];
    } else {
        [cs addObject:[l.leadingAnchor constraintEqualToAnchor:pill.leadingAnchor constant:14]];
    }
    [NSLayoutConstraint activateConstraints:cs];
    g_social_toast = pill;
    NSAccessibilityPostNotificationWithUserInfo(NSApp, NSAccessibilityAnnouncementRequestedNotification, @{NSAccessibilityAnnouncementKey: text});
    uint64_t gen = ++g_social_toast_gen;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        if (gen != g_social_toast_gen) return;
        [NSAnimationContext runAnimationGroup:^(NSAnimationContext *c) { c.duration = 0.25; pill.animator.alphaValue = 0; } completionHandler:^{
            if (gen == g_social_toast_gen) { [pill removeFromSuperview]; g_social_toast = nil; }
        }];
    });
}
int dm_menu_social_friend_count(void) { return sb_friend_count(); }
bool dm_menu_social_friend_at(int idx, char *out_code, int code_cap, char *out_name, int name_cap, char *out_status, int status_cap, bool *out_online) {
    return sb_friend_at(idx, out_code, code_cap, out_name, name_cap, out_status, status_cap, out_online);
}
bool dm_menu_social_room_url(char *out_url, int cap) { return sb_room_url(out_url, cap); }
bool dm_menu_social_send_invite(const char *friend_code) {
    bool ok = sb_send_invite(friend_code);
    if (ok) dispatch_async(dispatch_get_main_queue(), ^{ mac_social_toast(@"Invite sent to Beam", @"paperplane.fill"); });
    return ok;
}
bool dm_menu_social_copy_room_link(void) {
    char buf[512];
    if (!sb_room_url(buf, (int)sizeof buf) || !buf[0]) return false;
    NSString *url = @(buf);
    dispatch_async(dispatch_get_main_queue(), ^{
        [NSPasteboard.generalPasteboard clearContents];
        [NSPasteboard.generalPasteboard setString:url forType:NSPasteboardTypeString];
        mac_social_toast(@"Room link copied", @"link");
    });
    return true;
}
// Home and Capture: without this macOS takes them as system gestures (Home opens the Games app). Capture takes a screenshot (mac_capture), Home quits when it is held (hq_poll).
// macOS 27 respects the claim when the Home button setting for apps lets the app decide (hq_log_setting names it in the log)
// A controller without Share may have its capture under another name (a phone-clip or third-party pad's screenshot button): any other button macOS ties to a system gesture
// that is not one of the game's buttons (DmGamepad.m pad_capture_button, the same rule)
static GCControllerButtonInput *pad_capture_button(GCController *c) {
    GCPhysicalInputProfile *pr = c.physicalInputProfile;
    if (pr.buttons[GCInputButtonShare]) return pr.buttons[GCInputButtonShare];
    NSSet<NSString *> *game = [NSSet setWithObjects:GCInputButtonA, GCInputButtonB, GCInputButtonX, GCInputButtonY, GCInputLeftShoulder, GCInputRightShoulder, GCInputLeftTrigger,
                               GCInputRightTrigger, GCInputButtonMenu, GCInputButtonOptions, GCInputLeftThumbstickButton, GCInputRightThumbstickButton, GCInputButtonHome, nil];
    for (NSString *n in pr.buttons) { GCControllerButtonInput *b = pr.buttons[n]; if (b.boundToSystemGesture && ![game intersectsSet:b.aliases]) return b; }
    return nil;
}
static void pad_keep_system_buttons(GCController *c) {
    for (NSString *n in c.physicalInputProfile.buttons) {
        GCControllerButtonInput *b = c.physicalInputProfile.buttons[n];
        if (b.boundToSystemGesture || [n isEqualToString:GCInputButtonHome] || [n isEqualToString:GCInputButtonShare]) b.preferredSystemGestureState = GCSystemGestureStateDisabled;
    }
    c.extendedGamepad.buttonHome.pressedChangedHandler = ^(GCControllerButtonInput *b, float v, BOOL down) { (void)b; (void)v; (void)down; if (g_in.pad_on) hq_poll(); };
    pad_capture_button(c).pressedChangedHandler = ^(GCControllerButtonInput *b, float v, BOOL down) {
        (void)b; (void)v;
        if (!g_in.pad_on || hq_blocks_input(g_hq.phase)) return;
        static CFTimeInterval cap_at; static BOOL cap_held; static NSUInteger cap_gen;
        if (down) {
            cap_at = CACurrentMediaTime(); cap_held = NO; NSUInteger mine = ++cap_gen;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                if (cap_gen != mine || cap_at == 0) return;
                cap_held = YES;
                mac_save_clip();
            });
            return;
        }
        if (cap_at == 0) return;
        BOOL was_held = cap_held; cap_at = 0;
        if (!was_held) mac_capture();
    };
}
static const char *pad_name(GCController *c) { return c.vendorName.UTF8String ?: "?"; }
// Player lights of player p (pad_apple.h), and a log line when it has a player
static void pad_lights(GCController *c, int p) {
    if (dm_pad_lights(c, p)) LOG("controller '%s': player lights %d", pad_name(c), p + 1);
    else if (p >= 0) LOG("controller '%s': player lights off (only players 1-4 have them)", pad_name(c));
}
static void npad_name(int p, char *out, size_t cap) { uint32_t id = dm_player_npad(p); if (id == 0x20) snprintf(out, cap, "handheld"); else snprintf(out, cap, "%u", id); }
// The players' raw HID motion source follows the controllers (gone: one just removed, still listed): a Pro Controller's (motion_pro_mac.h)
static void pads_motion_changed(GCController *gone) {
    int count = 0, player = -1;
    for (GCController *c in GCController.controllers) if (c != gone && c.extendedGamepad && [c.productCategory isEqualToString:@"Switch Pro Controller"]) {
        count++; player = g_merge ? 0 : pad_slot_of(&g_slots, (__bridge const void *)c);
    }
    dm_motion_pro_players(count, player);
}
static void pro_devices_changed(void) { pads_motion_changed(nil); }
// DM_PAD_PRESS_TO_JOIN=1: a controller is no player until one of its buttons is pressed, then it is the lowest player free, as a console's "press a button" screen.
// Whatever the port, the order of connection or the link (Bluetooth has no port), and for identical pads too: so the players pick their own order. Not with DM_PAD_MERGE
// A raw HID pad joins this way without the setting too (hidpad_first_press), and then takes its slot as a connecting controller does (pad_slot_take)
static int pad_join(const void *owner, const char *name) {
    int p = g_press_to_join ? pad_slot_take_lowest(&g_slots, owner, name) : pad_slot_take(&g_slots, owner, name); char nb[16];
    if (p < 0) { LOG("controller '%s': a button pressed, but all %d players are taken", name, DM_PLAYERS); return -1; }
    npad_name(p, nb, sizeof nb); LOG("controller '%s': a button pressed: player %d (npad %s)", name, p + 1, nb);
    dm_pad_players(pad_slot_mask(&g_slots));
    return p;
}
// DM_PAD_MERGE: whether a controller still plays player 1 (gone: one just removed, not counted), a GameController one or a raw HID pad (pad_hid_mac.h)
static int merge_pads_left(GCController *gone) {
    if (g_hidpads || g_jc1_pads || dm_switch2_pads()) return 1;
    for (GCController *c in GCController.controllers) if (c.extendedGamepad && c != gone) return 1;
    return 0;
}
// Called at start and on every connect / disconnect (gone: the controller that was just removed, nil on a connect)
static void pads_changed(GCController *gone) {
    if (g_merge) {
        int any = 0;
        for (GCController *c in GCController.controllers) if (jc1_gc_unread(c)) pad_keep_system_buttons(c);   // read from HID (pad_jc1_mac.h), a lone Joy-Con's too (no extended gamepad profile)
        for (GCController *c in GCController.controllers) if (c.extendedGamepad && c != gone) {
            if (pad_gc_unread(c)) { pad_keep_system_buttons(c); c.extendedGamepad.valueChangedHandler = nil; continue; }
            int fresh = !c.extendedGamepad.valueChangedHandler;
            any = 1; pad_keep_system_buttons(c);
            if (fresh) pad_lights(c, 0);
            c.extendedGamepad.valueChangedHandler = ^(GCExtendedGamepad *g, GCControllerElement *el) { (void)el; pad_read(g); };
            dm_motion_attach(c, 0);   // every controller is player 1: the last one moved drives its six-axis sensor
            pad_read(c.extendedGamepad);
        }
        if (gone) { if (!jc1_gc_unread(gone)) pad_lights(gone, -1); dm_motion_detach(gone, 0); }
        if (!any) { if (!g_hidpads && !g_jc1_pads && !dm_switch2_pads()) dm_pad_set(0, 0, 0, 0, 0); dm_haptics_apple_controller(0, nil); }   // a raw HID pad still plays player 1 (pad_hid_mac.h)
        hidpad_kp20_pair(gone);   // a Betop Kunpeng 20's sticks from its HID reports (pad_hid_mac.h)
        pads_motion_changed(gone);
        return;
    }
    hidpad_twins_eval(gone); hidpad_twins_release();   // identical pads (pad_hid_mac.h): those GameController lists them all of again go back to it first
    NSArray<GCController *> *now = GCController.controllers; char nb[16];
    for (GCController *c in now) if (c != gone && jc1_gc_unread(c)) pad_keep_system_buttons(c);   // read from HID (pad_jc1_mac.h), a lone Joy-Con's too (no extended gamepad profile)
    for (int p = 0; p < DM_PLAYERS; p++) if (g_held[p] && (g_held[p] == gone || ![now containsObject:g_held[p]] || pad_gc_unread(g_held[p]))) {
        npad_name(p, nb, sizeof nb); LOG("controller '%s' disconnected: player %d (npad %s) is free", pad_name(g_held[p]), p + 1, nb);
        g_held[p].extendedGamepad.valueChangedHandler = nil;
        if (!jc1_gc_unread(g_held[p])) pad_lights(g_held[p], -1);   // pad_jc1_mac.h drives an original Joy-Con's own lights over HID
        dm_motion_detach(g_held[p], p);
        dm_haptics_apple_controller(p, nil);
        pad_slot_free(&g_slots, (__bridge const void *)g_held[p]); g_held[p] = nil;
        dm_pad_set_player(p, 0, 0, 0, 0, 0);   // nothing stays pressed
    }
    for (GCController *c in now) if (c.extendedGamepad && c != gone && pad_slot_of(&g_slots, (__bridge const void *)c) < 0) {
        if (pad_gc_unread(c)) { pad_keep_system_buttons(c); c.extendedGamepad.valueChangedHandler = nil; continue; }   // read from IOKit; Home and Capture stay out of macOS's hands
        if (g_press_to_join) {   // a player at its first button (pad_read)
            pad_keep_system_buttons(c);
            if (!c.extendedGamepad.valueChangedHandler) {
                if (c.playerIndex != GCControllerPlayerIndexUnset) pad_lights(c, -1);
                LOG("controller '%s' connected: press a button to play (DM_PAD_PRESS_TO_JOIN)", pad_name(c));
            }
            c.extendedGamepad.valueChangedHandler = ^(GCExtendedGamepad *g, GCControllerElement *el) { (void)el; pad_read(g); };
            continue;
        }
        int p = pad_slot_take(&g_slots, (__bridge const void *)c, pad_name(c));
        if (p < 0) {
            if (c.playerIndex != GCControllerPlayerIndexUnset) pad_lights(c, -1);
            LOG("controller '%s' connected: all %d players are taken, not used", pad_name(c), DM_PLAYERS);
            continue;
        }
        g_held[p] = c; pad_keep_system_buttons(c); pad_lights(c, p);
        c.extendedGamepad.valueChangedHandler = ^(GCExtendedGamepad *g, GCControllerElement *el) { (void)el; pad_read(g); };
        dm_motion_attach(c, p);
        npad_name(p, nb, sizeof nb); LOG("controller '%s' connected: player %d (npad %s)%s", pad_name(c), p + 1, nb, c.motion.hasRotationRate ? ", with motion (gyro)" : "");
        pad_read(c.extendedGamepad);
    }
    hidpad_twins_take(gone);   // the pads of a model GameController lists fewer of, a player each
    dm_pad_players(pad_slot_mask(&g_slots));
    hidpad_kp20_pair(gone);   // a Betop Kunpeng 20's sticks from its HID reports (pad_hid_mac.h)
    pads_motion_changed(gone);
    cp_poll();   // a controller came or went while the controller applet's prompt is up
}
// Display sleep: macOS counts keyboard and mouse input as user activity, not a controller's, so in controller-only play the display dims and locks; the latency
// activity in front_run keeps the system awake, not the display. While the game window is key the display stays awake (NSActivityIdleDisplaySleepDisabled);
// losing focus or being minimized lets it sleep again. An explicit lock or sleep is not held off, and no input is synthesized
static id g_display_activity;
static void display_awake(int on) {
    if (on && !g_display_activity)
        g_display_activity = [NSProcessInfo.processInfo beginActivityWithOptions:NSActivityIdleDisplaySleepDisabled reason:@"NxNative active game window"];
    else if (!on && g_display_activity) { [NSProcessInfo.processInfo endActivity:g_display_activity]; g_display_activity = nil; }
}
// Focus: a window that is no longer key sees no key-up, mouse-up or controller release, so whatever is held when it loses focus (another app, the text box, minimized) would
// stay pressed in the game. The front end releases only what it pressed itself: scripted buttons and sticks have their own path, and the touch is also DM_KEYS / DM_CTL's (hle_hid.c).
// Out of focus a controller's changes are ignored, so back in focus each controller is read as it is now (a button still held, a stick still deflected)
static int g_mouse_down;   // touch owner in DmGameView: 0 = none, 1 = left mouse (1 finger), 2 = right mouse (2 fingers), 3 = trackpad pinch (2 fingers)
// Nothing the controllers pressed stays pressed (focus lost, the Home quit prompt open)
static void pads_release(void) {
    if (g_merge) { if (merge_pads_left(nil)) dm_pad_set(0, 0, 0, 0, 0); return; }
    for (int p = 0; p < DM_PLAYERS; p++) if (g_held[p]) dm_pad_set_player(p, 0, 0, 0, 0, 0);
    for (hid_pad *d = g_hidpads; d; d = d->next) { int p = pad_slot_of(&g_slots, d); if (p >= 0) dm_pad_set_player(p, 0, 0, 0, 0, 0); }
    for (s2_pad *d = dm_switch2_pads(); d; d = d->next) { int p = s2pad_player(d); if (p >= 0) { dm_pad_set_player(p, 0, 0, 0, 0, 0); dm_joy_set(p, 0, 0, 0, 0); dm_joy_set(p, 1, 0, 0, 0); } }
    for (jc1_pad *d = g_jc1_pads; d; d = d->next) { int p = jc1pad_player(d); if (p >= 0) { dm_pad_set_player(p, 0, 0, 0, 0, 0); dm_joy_set(p, 0, 0, 0, 0); dm_joy_set(p, 1, 0, 0, 0); } }
}
static void hidpad_motion_clear(void) {   // the gyro of identical or silent-GC Pro Controllers read from IOKit (pad_hid_mac.h)
    for (hid_pad *d = g_hidpads; d; d = d->next) { int p = hidpad_pro_active(d) ? pad_slot_of(&g_slots, d) : -1; if (p >= 0) dm_motion_clear_hid(p); }
}
// Each controller read as it is now (focus back, the Home quit prompt closed)
static void pads_reread(void) {
    if (g_merge) { for (GCController *c in GCController.controllers) if (c.extendedGamepad && !pad_gc_unread(c)) pad_read(c.extendedGamepad); }
    else for (int p = 0; p < DM_PLAYERS; p++) if (g_held[p].extendedGamepad) pad_read(g_held[p].extendedGamepad);
    for (hid_pad *d = g_hidpads; d; d = d->next) hidpad_read(d);
    for (s2_pad *d = dm_switch2_pads(); d; d = d->next) s2pad_read(d);
    for (jc1_pad *d = g_jc1_pads; d; d = d->next) jc1pad_read(d);
}
static uint32_t g_mac_mouse_btn;   // virtual Switch 2 Nmouse buttons currently held by Mac mouse events
static int g_mouse_cursor_hidden;
static int g_mac_mouse_hand;         // 0 = Right Joy-Con 2, 1 = Left Joy-Con 2, 2 = Dual Trackpad (Split L/R)
static NSMenuItem *g_mouse_capture_item;
static NSMenuItem *g_mouse_hand_items[3];
typedef struct { __strong id ident; int side; float x, y; } trk_touch_slot;
static trk_touch_slot g_trk_touches[10];
static void trackpad_touches_clear(void) {
    int had_side[2] = {0, 0};
    for (int i = 0; i < 10; i++) {
        if (g_trk_touches[i].ident) {
            had_side[g_trk_touches[i].side & 1] = 1;
            g_trk_touches[i].ident = nil;
        }
    }
    for (int s = 0; s < 2; s++)
        if (had_side[s]) dm_host_mouse_jcms(s, 0.f, 0.f, DM_HOST_MOUSE_FLAG_REL);
}
static void mouse_hand_init(void) {
    const char *e = getenv("DM_MOUSE_HAND");
    if (!e || !*e) g_mac_mouse_hand = 0;
    else if (!strcasecmp(e, "left")) g_mac_mouse_hand = 1;
    else if (!strcasecmp(e, "dual") || !strcasecmp(e, "both")) g_mac_mouse_hand = 2;
    else g_mac_mouse_hand = 0;
}
static int joy_mouse_host_active(void) {
    return g_in.kbd_on && !dm_joy_mouse_physical_active() && (dm_joy_mouse_wanted() || g_mouse_captured);
}
static void mouse_capture_set(int on) {
    if (on) {
        if (g_mouse_captured || !g_win || !g_win.isKeyWindow || g_win.miniaturized || g_text_box || g_gm != GM_CLOSED) return;
        NSScreen *primary = NSScreen.screens.firstObject;
        if (primary) {
            NSRect wf = g_win.frame;
            CGPoint center = CGPointMake(NSMidX(wf), primary.frame.size.height - NSMidY(wf));
            CGWarpMouseCursorPosition(center);
        }
        CGAssociateMouseAndMouseCursorPosition(false);
        if (!g_mouse_cursor_hidden) { [NSCursor hide]; g_mouse_cursor_hidden = 1; }
        g_mouse_captured = 1;
        g_win.title = [NSString stringWithFormat:@"%s — Mouse Captured (⌘⇧M or Esc to release)", DM_GAME_NAME];
        if (g_mouse_capture_item) g_mouse_capture_item.state = NSControlStateValueOn;
        return;
    }
    if (!g_mouse_captured && !g_mouse_cursor_hidden && !g_mouse_pad_btn) return;
    g_mouse_captured = 0;
    CGAssociateMouseAndMouseCursorPosition(true);
    if (g_mouse_cursor_hidden) { [NSCursor unhide]; g_mouse_cursor_hidden = 0; }
    if (g_mouse_pad_btn) { g_mouse_pad_btn = 0; push(); }
    if (g_mac_mouse_btn) {
        g_mac_mouse_btn = 0;
        dm_host_mouse(0.f, 0.f, 0.f, 0.f, 0, 0, 0, DM_HOST_MOUSE_FLAG_RESET);
    }
    if (g_win) g_win.title = @(DM_GAME_NAME);
    if (g_mouse_capture_item) g_mouse_capture_item.state = NSControlStateValueOff;
}
static void hq_close(void);
static void kbd_release(void) {
    g_btn = 0; g_mouse_pad_btn = 0; g_w = g_a = g_s = g_d = 0; g_rl = g_ru = g_rr = g_rd = 0; push();
    if (g_mouse_down) { g_mouse_down = 0; dm_touch_set(NULL, 0); }
    trackpad_touches_clear();
    if (g_mac_mouse_btn || dm_joy_mouse_wanted()) {
        g_mac_mouse_btn = 0;
        dm_host_mouse(0.f, 0.f, 0.f, 0.f, 0, 0, 0, DM_HOST_MOUSE_FLAG_RESET);
    }
}
// What a change of focus, minimize or modal state lets go and takes up again (front_mac_input.h). Without DM_PAD_BACKGROUND keyboard and controllers go together, as before;
// with it a window that is no longer key releases the keyboard and the mouse only, and GameController keeps delivering the controllers' events (button-ups included)
static void input_apply(front_mac_input_diff d) {
    if (d.gc_bg_changed) GCController.shouldMonitorBackgroundEvents = g_in.gc_bg ? YES : NO;
    if (d.kbd_release || d.pad_release) gm_release();   // the in-game menu stays up; what was held for it is let go (no key-up comes to a window that is not key)
    if (d.kbd_release) kbd_release();
    if (d.pad_release) {
        dm_motion_pro_active(0); hidpad_motion_clear();
        dm_switch2_active(0); dm_jc1_active(0);
        pads_release();
    }
    if (d.pad_resume) {
        dm_motion_pro_active(1);
        dm_switch2_active(1); dm_jc1_active(1);
        pads_reread();
    }
}
static void input_sync(int key, int miniaturized, int modal) { input_apply(front_mac_input_sync(&g_in, key, miniaturized, modal)); }
// The window stops taking input (no longer key, minimized, a modal box up): the prompt or the hold indicator closes, if one is up (the Games app the system opens for Home takes the focus too)
static void input_lost(void) { mouse_capture_set(0); hq_close(); [NSCursor setHiddenUntilMouseMoves:NO]; display_awake(0); }
static void input_modal_begin(void) {
    input_lost();
    g_text_box = 1;
    input_sync(g_win ? g_win.isKeyWindow : 0, g_win ? g_win.miniaturized : 0, 1);
    if (g_mac_mouse_btn || dm_joy_mouse_wanted()) {
        g_mac_mouse_btn = 0;
        dm_host_mouse(0.f, 0.f, 0.f, 0.f, 0, 0, 0, DM_HOST_MOUSE_FLAG_RESET);
    }
}
static void input_modal_end(void) {
    g_text_box = 0;
    int key = g_win && g_win.isKeyWindow;
    display_awake(key);
    input_sync(key, g_win ? g_win.miniaturized : 0, 0);
}
// Raw HID gamepads (pad_hid_mac.h): a player slot each, as a GameController controller, named by the device's product name. Identical pads that GameController lists
// fewer of are read the same way, an identical Pro Controller from its report 0x30.
// A HID device that declares a GamePad or Joystick collection only claims to be a controller: a keyboard and mouse receiver can declare one and never send a report through it
// (a Keychron Link, 3434:d030, GitHub issue #1657), and nothing in its descriptor tells it from a pad at rest. So a raw HID pad is a player from its first button press, not
// from its connection, with or without DM_PAD_PRESS_TO_JOIN: a device that never presses takes no player from a real controller. An identical pad (twin) is a model
// GameController lists, so it is a player at its connection unless the setting is on
static int hidpad_can_compare(void) { return g_in.pad_on && !hq_blocks_input(g_hq.phase); }
static int hidpad_first_press(const hid_pad *d) { return !g_merge && (g_press_to_join || (!d->twin && !d->silent_pro)); }
static void hidpad_read(hid_pad *d) {
    if (!g_in.pad_on || hq_blocks_input(g_hq.phase)) return;
    int p = g_merge ? 0 : pad_slot_of(&g_slots, d);
    int pro = hidpad_pro_active(d);
    if (p < 0 && (!hidpad_first_press(d) || !(pro ? d->pro_m : pad_hid_buttons(&d->st)) || (p = pad_join(d, d->name)) < 0)) return;   // joins at its first button
    if (cp_poll()) return;   // the controller applet's prompt has the controllers
    if (pro) { pad_set(p, PAD_MAP_NINTENDO, PAD_PRO_DEAD_PCT / 100.f, d->pro_m, d->pro_s[0], d->pro_s[1], d->pro_s[2], d->pro_s[3]); return; }   // an identical Pro Controller (pad_pro.h)
    int32_t s[4]; pad_hid_sticks(&d->st, s);
    pad_set(p, 0, PAD_HID_DEAD, pad_hid_buttons(&d->st), s[0], s[1], s[2], s[3]);   // by position, as a GameController pad: the Button layout row applies (D5)
}
static void hidpad_attach(hid_pad *d) {
    if (hidpad_first_press(d)) { LOG("controller '%s' (HID) connected: press a button to play%s", d->name, g_press_to_join ? " (DM_PAD_PRESS_TO_JOIN)" : ""); hidpad_read(d); return; }
    int p = g_merge ? 0 : pad_slot_take(&g_slots, d, d->name); char nb[16];
    if (p < 0) { LOG("controller '%s' (HID) connected: all %d players are taken, not used", d->name, DM_PLAYERS); return; }
    npad_name(p, nb, sizeof nb); LOG("controller '%s' (HID) connected: player %d (npad %s)", d->name, p + 1, nb);
    if (!g_merge) dm_pad_players(pad_slot_mask(&g_slots));   // merged, every controller is player 1, as pads_changed has it
    hidpad_read(d);
}
static void hidpad_motion(hid_pad *d, const pro_motion_sample *s, int n) {
    int p = g_in.pad_on && !g_merge ? pad_slot_of(&g_slots, d) : -1; if (p < 0) return;
    for (int i = 0; i < n; i++) dm_motion_set_hid(p, s[i].acc, s[i].rot, s[i].ns);
}
static void hidpad_models_changed(void) { pads_changed(nil); }
static void hidpad_kp20_moved(void) { if (g_kp20_gc.extendedGamepad) pad_read(g_kp20_gc.extendedGamepad); }   // GameController sends no change for sticks it does not read
static void hidpad_detach(hid_pad *d) {   // d is already off g_hidpads
    if (g_merge) {   // as pads_changed: released when the last controller goes away
        LOG("controller '%s' (HID) disconnected", d->name);
        if (!merge_pads_left(nil)) dm_pad_set(0, 0, 0, 0, 0);
        return;
    }
    int p = pad_slot_free(&g_slots, d); char nb[16]; if (p < 0) return;
    if (hidpad_pro_active(d)) dm_motion_clear_hid(p);
    npad_name(p, nb, sizeof nb); LOG("controller '%s' (HID) disconnected: player %d (npad %s) is free", d->name, p + 1, nb);
    dm_pad_set_player(p, 0, 0, 0, 0, 0);   // nothing stays pressed
    dm_pad_players(pad_slot_mask(&g_slots));
    cp_poll();   // one controller fewer to wait for, or one player fewer
}
// Switch 2 controllers over Bluetooth LE (pad_switch2_apple.h): a pad is a player's controller, as a GameController one or a raw HID pad
static int s2pad_player(s2_pad *d) { return g_merge ? 0 : pad_slot_of(&g_slots, d); }
// DM_PAD_MERGE: player 1's rumble follows the controller last used, as pad_read hands it to a GameController one
static void merge_rumble_to(void (*sink)(const dm_haptic_state *)) {
    if (!g_merge || g_merge_sink == sink) return;
    g_merge_sink = sink; dm_haptics_apple_set_sink(0, sink);
}
static int s2pad_blocked(void) { return !g_in.pad_on || hq_blocks_input(g_hq.phase) || cp_blocks_input(g_cp.phase); }   // no input to the game (controllers paused, the Home or controller prompt up): its Joy-Con states are not sent (pad_switch2_apple.m)
static const s2_pad *g_s2_capture_down[8];   // the Switch 2 pads whose Capture is held (dropped in s2pad_detach)
static int s2_capture_edge(const s2_pad *d, int held) {   // 1 at the press only
    int at = -1, free_at = -1;
    for (int i = 0; i < 8; i++) { if (g_s2_capture_down[i] == d) at = i; else if (!g_s2_capture_down[i] && free_at < 0) free_at = i; }
    if (!held) { if (at >= 0) g_s2_capture_down[at] = NULL; return 0; }
    if (at >= 0) return 0;
    if (free_at >= 0) g_s2_capture_down[free_at] = d;
    return 1;
}
static void s2pad_read(s2_pad *d) {
    if (!g_in.pad_on) return;
    hq_poll();   // Home and the prompt's A and B come from these pads too
    if (hq_blocks_input(g_hq.phase)) return;
    if (s2_capture_edge(d, s2_pad_capture(&d->st))) mac_capture();   // Capture's press: a screenshot
    int p = s2pad_player(d);
    uint64_t m; int32_t s[4]; if (!s2_pad_input(&d->st, &m, s)) return;
    if (p < 0) {   // DM_PAD_PRESS_TO_JOIN=1: joins at its first button
        if (!g_press_to_join || !m || (p = pad_join(d, d->name)) < 0) return;
        dm_haptics_apple_set_sink(p, dm_switch2_rumble);   // its rumble goes over Bluetooth, not to a Core Haptics engine
    }
    if (cp_poll()) return;   // the controller applet's prompt has the controllers
    if (m) merge_rumble_to(dm_switch2_rumble);
    pad_set(p, PAD_MAP_NINTENDO, S2_DEAD_SHARE, m, s[0], s[1], s[2], s[3]);   // a Nintendo pad with its own dead zone (switch2_proto.h)
}
static int s2pad_attach(s2_pad *d) {   // 1: kept (a player, or waiting for its first button press); 0: no free player (pad_switch2_apple.h)
    if (g_press_to_join && !g_merge) { LOG("controller '%s' (Bluetooth) connected: press a button to play (DM_PAD_PRESS_TO_JOIN)", d->name); cp_poll(); return 1; }
    int p = g_merge ? 0 : pad_slot_take(&g_slots, d, d->name); char nb[16];
    if (p < 0) { LOG("controller '%s' (Bluetooth) connected: all %d players are taken, not used", d->name, DM_PLAYERS); return 0; }
    npad_name(p, nb, sizeof nb); LOG("controller '%s' (Bluetooth) connected: player %d (npad %s)", d->name, p + 1, nb);
    if (!g_merge) { dm_pad_players(pad_slot_mask(&g_slots)); dm_haptics_apple_set_sink(p, dm_switch2_rumble); }   // its rumble goes over Bluetooth, not to a Core Haptics engine
    cp_poll();   // one controller fewer to wait for
    return 1;
}
static void s2pad_detach(s2_pad *d) {   // d is already off g_s2pads
    s2_capture_edge(d, 0);
    if (g_merge) {
        LOG("controller '%s' (Bluetooth) disconnected", d->name);
        if (!dm_switch2_pads() && g_merge_sink == dm_switch2_rumble) merge_rumble_to(NULL);
        if (!merge_pads_left(nil)) dm_pad_set(0, 0, 0, 0, 0);
        return;
    }
    int p = pad_slot_free(&g_slots, d); char nb[16]; if (p < 0) { cp_poll(); return; }   // one that had not joined: one fewer waiting
    dm_haptics_apple_set_sink(p, NULL);
    npad_name(p, nb, sizeof nb); LOG("controller '%s' (Bluetooth) disconnected: player %d (npad %s) is free", d->name, p + 1, nb);
    dm_pad_set_player(p, 0, 0, 0, 0, 0);
    dm_pad_players(pad_slot_mask(&g_slots));
    cp_poll();   // one player fewer
}
// Original Joy-Cons read from their HID reports (pad_jc1_mac.h): a pad is one Joy-Con or a left and a right one, a player from its first button press as a raw HID pad
// (hidpad_first_press: with or without DM_PAD_PRESS_TO_JOIN), whose rumble goes to the Joy-Cons themselves
static int jc1pad_player(jc1_pad *d) { return g_merge ? 0 : pad_slot_of(&g_slots, d); }
static int jc1pad_blocked(void) { return s2pad_blocked(); }
static void jc1pad_read(jc1_pad *d) {
    if (!g_in.pad_on) return;
    hq_poll();   // Home and the prompt's A and B come from these pads too
    if (hq_blocks_input(g_hq.phase)) return;
    int p = jc1pad_player(d);
    uint64_t m; int32_t s[4]; if (!jc1_pad_state(d, &m, s)) return;
    if (p < 0) {   // joins at its first button
        if (!m || (p = pad_join(d, d->name)) < 0) return;
        dm_haptics_apple_set_sink(p, dm_jc1_rumble);
    }
    if (cp_poll()) return;   // the controller applet's prompt has the controllers
    if (m) merge_rumble_to(dm_jc1_rumble);
    pad_set(p, PAD_MAP_NINTENDO, PAD_PRO_DEAD_PCT / 100.f, m, s[0], s[1], s[2], s[3]);   // Joy-Cons, their sticks through pad_pro.h's dead zone
}
static void jc1pad_attach(jc1_pad *d) {
    if (g_merge) LOG("controller '%s' (HID) connected: player 1 (DM_PAD_MERGE)", d->name);
    else { LOG("controller '%s' (HID) connected: press a button to play", d->name); cp_poll(); }   // one more controller waiting to join
    jc1pad_read(d);
}
static void jc1pad_detach(jc1_pad *d) {   // d is already off g_jc1_pads
    if (g_merge) {
        LOG("controller '%s' (HID) disconnected", d->name);
        if (!g_jc1_pads && g_merge_sink == dm_jc1_rumble) merge_rumble_to(NULL);
        if (!merge_pads_left(nil)) dm_pad_set(0, 0, 0, 0, 0);
        return;
    }
    int p = pad_slot_free(&g_slots, d); char nb[16]; if (p < 0) { cp_poll(); return; }   // one that had not joined: one fewer waiting
    dm_haptics_apple_set_sink(p, NULL);
    npad_name(p, nb, sizeof nb); LOG("controller '%s' (HID) disconnected: player %d (npad %s) is free", d->name, p + 1, nb);
    dm_pad_set_player(p, 0, 0, 0, 0, 0);
    dm_pad_players(pad_slot_mask(&g_slots));
    cp_poll();   // one player fewer
}
static void jc1_models_changed(void) { pads_changed(nil); }
// Quit with the Home button (home_quit.h, LNPANDY/NX2Apple#336): held for 2 s it opens the prompt (home_quit_mac.h) over the game's view, A quits through the same path as ⌘Q
// (NSApp terminate, so the save writer and the other exit handlers run as there), B or Home closes it. While the prompt is open the game is told it lost the focus, as the
// Switch's HOME menu does, and gets no controller input or touch; the keyboard and ⌘Q work as always. DM_HOME_QUIT=0 turns it off
static int g_hq_on;
static NSTimer *g_hq_timer;   // while Home is held: the time runs on without a button change
static NSView *g_hq_hold, *g_hq_prompt; static CAShapeLayer *g_hq_ring;
static char g_hq_text[HQ_TEXTS][256];
static void hq_start(void) {
    g_hq_on = hq_enabled(getenv("DM_HOME_QUIT"));
    g_hq.no_quit = !g_hq_on;   // a press still opens the in-game menu
    char title[256]; snprintf(title, sizeof title, "Quit %s?", DM_GAME_NAME);
    const char *def[HQ_TEXTS] = {"Keep holding to quit", title, "Unsaved progress will be lost.", "Quit", "Cancel"};
    const char *text = getenv("DM_HOME_QUIT_TEXT");   // a front end's, in the player's language: one line per text, in home_quit.h's order
    for (int i = 0; i < HQ_TEXTS; i++) hq_text_line(text, i, def[i], g_hq_text[i], sizeof g_hq_text[i]);
    LOG("front end: hold the Home button to quit %s; a short press opens the in-game menu", g_hq_on ? "is on" : "is off (DM_HOME_QUIT=0)");
}
// The Home button setting for apps, once, when the first controller is there (GameController reads it only while one is connected): "system" in the log
// explains a hold that does nothing, since the system keeps Home whatever the host asks. A front end reads the setting itself (GCControllerHomeButtonSettingsManager)
static void hq_log_setting(void) {
    static int done; if (done) return;
    int any = 0; for (GCController *c in GCController.controllers) if (c.extendedGamepad) any = 1;
    if (!any) return;
    done = 1;
    GCControllerHomeButtonSettingCustomizationStatus by = GCControllerHomeButtonSettingCustomizationDefault; NSError *err = nil;
    GCControllerHomeButtonSettingInAppAction v = [[GCControllerHomeButtonSettingsManager new] readControllerHomeButtonInAppAction:&by withError:&err];
    LOG("front end: Home button in apps: %s (%s)%s%s", hq_in_app_name((long)v), by == GCControllerHomeButtonSettingCustomizationUser ? "set by the player" : "the system's default",
        err ? ", " : "", err ? err.localizedDescription.UTF8String : "");
}
static void hq_buttons(int *home, int *a, int *b, GCController **holder) {
    *home = *a = *b = 0;
    for (GCController *c in GCController.controllers) {
        GCExtendedGamepad *g = c.extendedGamepad; if (!g) continue;
        if (g.buttonHome.isPressed) { *home = 1; if (!*holder) *holder = c; }
        *a |= g.buttonA.isPressed; *b |= g.buttonB.isPressed;
    }
    for (s2_pad *d = dm_switch2_pads(); d; d = d->next) { if (s2_pad_home(&d->st)) *home = 1; s2_pad_ab(&d->st, a, b); }   // Switch 2 controllers: no GCController, so no holder (the prompt shows the default A / B symbols)
    for (jc1_pad *d = g_jc1_pads; d; d = d->next) { if (jc1_pad_home(d)) *home = 1; jc1_pad_ab(d, a, b); }   // original Joy-Cons read from HID (pad_jc1_mac.h)
}
static void hq_fade(NSView *v, int in) {
    if (!v) return;
    if (in) v.alphaValue = 0;
    [NSAnimationContext runAnimationGroup:^(NSAnimationContext *ctx) { ctx.duration = 0.18; v.animator.alphaValue = in ? 1 : 0; }
                        completionHandler:^{ if (!in) [v removeFromSuperview]; }];
}
static void hq_hide_hold(void) { [g_hq_timer invalidate]; g_hq_timer = nil; [g_hq_hold removeFromSuperview]; g_hq_hold = nil; g_hq_ring = nil; }
static void hq_hide_prompt(void) { hq_fade(g_hq_prompt, 0); g_hq_prompt = nil; }
static void hq_changed(hq_phase was, hq_phase now, GCController *holder) {
    if (was == HQ_HOLDING) hq_hide_hold();
    NSView *cv = g_win.contentView;
    switch (now) {
    case HQ_HOLDING:
        g_hq_timer = [NSTimer scheduledTimerWithTimeInterval:1.0 / 60 repeats:YES block:^(NSTimer *t) { (void)t; hq_poll(); }];
        break;
    case HQ_PROMPT: {
        pads_release();   // nothing the game held stays pressed while the prompt has the controllers
        if (g_mouse_down) { g_mouse_down = 0; dm_touch_set(NULL, 0); }
        dm_focus_set(2);
        GCExtendedGamepad *g = holder.extendedGamepad;
        g_hq_prompt = hq_prompt_view(cv.bounds, @(g_hq_text[HQ_TEXT_TITLE]), @(g_hq_text[HQ_TEXT_NOTE]), @(g_hq_text[HQ_TEXT_QUIT]), @(g_hq_text[HQ_TEXT_CANCEL]),
                                     g.buttonA.sfSymbolsName, g.buttonB.sfSymbolsName);
        [cv addSubview:g_hq_prompt]; hq_fade(g_hq_prompt, 1);
        LOG("front end: Home held, quit prompt open");
        break;
    }
    case HQ_SETTLE:
        hq_hide_prompt(); if (g_win.isKeyWindow || g_focus_keep) dm_focus_set(1);   // with DM_PAD_BACKGROUND the prompt can close while another app is active
        LOG("front end: quit prompt closed, the game goes on");
        break;
    case HQ_IDLE:
        if (was == HQ_SETTLE) pads_reread();   // the game reads the controllers again, as they are now
        break;
    case HQ_QUIT:
        LOG("front end: quit from the Home button prompt");
        [NSApp terminate:nil];   // as ⌘Q
        break;
    }
}
static void gm_toggle(const char *by);
static void hq_poll(void) {
    static int busy; if (!g_win || busy) return;
    busy = 1;
    int home, a, b; GCController *holder = nil; hq_buttons(&home, &a, &b, &holder);
    if (gm_blocks_input(g_gm)) {   // the in-game menu is up (or settling): a new press of Home closes it, and no hold begins under it
        if (home && !g_hq.home && g_gm == GM_OPEN) gm_toggle("Home");
        g_hq.home = home; busy = 0; return;
    }
    double now = CACurrentMediaTime();
    hq_phase was = g_hq.phase, ph = hq_step(&g_hq, now, home, a, b);
    if (ph != was) hq_changed(was, ph, holder);
    if (hq_take_tap(&g_hq)) { busy = 0; gm_toggle("Home"); return; }   // a short press: the in-game menu
    double fill = hq_ring(&g_hq, now);
    if (fill >= 0) {
        if (!g_hq_hold) { NSView *cv = g_win.contentView; CAShapeLayer *ring = nil; g_hq_hold = hq_hold_view(cv.bounds, @(g_hq_text[HQ_TEXT_HOLD]), &ring); g_hq_ring = ring; [cv addSubview:g_hq_hold]; hq_fade(g_hq_hold, 1); }
        hq_hold_set(g_hq_ring, fill);
    }
    busy = 0;
}
static void hq_close(void) {
    if (g_hq.phase == HQ_IDLE || g_hq.phase == HQ_QUIT) return;
    if (g_hq.phase == HQ_PROMPT) LOG("front end: quit prompt closed, the window lost the focus");
    hq_cancel(&g_hq); hq_hide_hold(); hq_hide_prompt();
}
// The controller applet's prompt (front.h front_ctrl_support, ctrl_prompt.h; GitHub issue #1640): the game asked for more players than it sees, and the game's thread waits while
// the prompt is up over the game, as the Switch's player screen. A controller that joins meanwhile is a player at once (its first button with DM_PAD_PRESS_TO_JOIN, its
// connection without), and the count on the card follows. A and B are GameController's buttonA and buttonB on any controller, as the Home prompt's (a raw HID pad's A and B,
// pad_hid_mac.h); the press that makes a controller join does not count. Return or J is done, Escape or K closes it. The game gets no controller, keyboard or mouse input
// while it is up, nor until the A or B that closed it is let go. A front end passes the texts in the player's language as DM_CTRL_PROMPT_TEXT (cp_text)
static NSView *g_cp_view; static dispatch_semaphore_t g_cp_done; static int g_cp_ok, g_cp_shown_joined = -1, g_cp_shown_on = -1;
static void cp_buttons(int *a, int *b) {
    *a = *b = 0;
    for (GCController *c in GCController.controllers) { GCExtendedGamepad *g = c.extendedGamepad; if (g) { *a |= g.buttonA.isPressed; *b |= g.buttonB.isPressed; } }
    for (hid_pad *d = g_hidpads; d; d = d->next) { uint64_t m = hidpad_pro_active(d) ? d->pro_m : pad_hid_buttons(&d->st); *a |= !!(m & DM_BTN_A); *b |= !!(m & DM_BTN_B); }
    for (s2_pad *d = dm_switch2_pads(); d; d = d->next) s2_pad_ab(&d->st, a, b);   // Switch 2 controllers (pad_switch2_apple.h)
    for (jc1_pad *d = g_jc1_pads; d; d = d->next) jc1_pad_ab(d, a, b);             // original Joy-Cons read from HID (pad_jc1_mac.h)
}
static int cp_waiting(void) {   // connected controllers that are no player yet
    if (g_merge) return 0;
    int n = 0;
    for (GCController *c in GCController.controllers) if (c.extendedGamepad && !pad_gc_unread(c) && pad_slot_of(&g_slots, (__bridge const void *)c) < 0) n++;
    for (jc1_pad *d = g_jc1_pads; d; d = d->next) if (pad_slot_of(&g_slots, d) < 0) n++;
    for (hid_pad *d = g_hidpads; d; d = d->next) if (pad_slot_of(&g_slots, d) < 0) n++;
    for (s2_pad *d = dm_switch2_pads(); d; d = d->next) if (pad_slot_of(&g_slots, d) < 0) n++;
    return n;
}
static void cp_show(void) {   // the card, built again when its count or its done action changes
    int on = cp_can_confirm(&g_cp);
    if (g_cp_view && g_cp_shown_joined == g_cp.joined && g_cp_shown_on == on) return;
    const char *env = getenv("DM_CTRL_PROMPT_TEXT"); char t[CP_TEXTS][256];
    for (int i = 0; i < CP_TEXTS; i++) cp_text(env, i, &g_cp, t[i], sizeof t[i]);
    GCExtendedGamepad *g = nil; for (GCController *c in GCController.controllers) if ((g = c.extendedGamepad)) break;
    NSView *cv = g_win.contentView, *v = hq_card_view(cv.bounds, @(t[CP_TEXT_TITLE]), [NSString stringWithFormat:@"%s\n%s", t[CP_TEXT_HINT], t[CP_TEXT_COUNT]], @(t[CP_TEXT_DONE]),
                                                   @(t[CP_TEXT_CANCEL]), g.buttonA.sfSymbolsName, g.buttonB.sfSymbolsName, on);
    if (g_cp_view) [g_cp_view removeFromSuperview];
    [cv addSubview:v]; if (!g_cp_view) hq_fade(v, 1);
    g_cp_view = v; g_cp_shown_joined = g_cp.joined; g_cp_shown_on = on;
}
// One step of the prompt (a button, a key, a controller joining, coming or going); returns whether it keeps the game's input
static int cp_poll(void) {
    if (g_cp.phase == CP_IDLE) return 0;
    int a, b, joined = dm_players_reported(); cp_buttons(&a, &b);
    int confirm = g_cp_confirm, cancel = g_cp_cancel; g_cp_confirm = g_cp_cancel = 0;
    cp_phase was = g_cp.phase, ph = cp_step(&g_cp, joined, cp_waiting(), a, b, confirm, cancel);
    if (was == CP_OPEN && ph == CP_OPEN) cp_show();
    if (was == CP_OPEN && ph != CP_OPEN) {
        hq_fade(g_cp_view, 0); g_cp_view = nil;
        LOG("front end: controller prompt closed: %d players (%s)", joined, g_cp.ok ? "done" : "canceled");
        g_cp_ok = g_cp.ok; dispatch_semaphore_signal(g_cp_done);
        ph = cp_step(&g_cp, joined, 0, a, b, 0, 0);   // nothing held: the game has its input at once
    }
    if (ph == CP_IDLE) { pads_reread(); return 0; }   // each controller read as it is now
    return 1;
}
int front_ctrl_support(int min, int max) {
    if (!g_layer) return -1;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_main_queue(), ^{
        g_btn = 0; g_w = g_a = g_s = g_d = 0; g_rl = g_ru = g_rr = g_rd = 0; push();   // nothing the game held stays pressed while the prompt has the input
        if (g_mouse_down) { g_mouse_down = 0; dm_touch_set(NULL, 0); }
        pads_release();
        int a, b; cp_buttons(&a, &b);
        g_cp_done = done; cp_open(&g_cp, min, max, dm_players_reported(), a, b);
        LOG("front end: controller prompt open: %d to %d players wanted, %d in, %d controllers waiting to join", min, max, g_cp.joined, cp_waiting());
        cp_show(); cp_poll();
    });
    dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
    return g_cp_ok;
}
// ---------- The in-game menu: the iPhone's panel over the game (dm/mac/GameMenuMac.swift builds and draws it; GameMenu.swift's rows) ----------
// It opens with a short press of the controller's Home (hq_poll: a hold still quits), Escape (GM_OPEN_KEY, which the game's key map leaves free) and the app menu's Game Menu… (⌘,),
// and closes with Home and Game Menu… again, its own B, + and Close, or a click beside it. The game keeps running under it, as on the iPhone, and gets no controller, keyboard or
// mouse input meanwhile (pad_set, on_key): each controller's buttons and left stick, and the keys, are handed to the panel as GM_* bits whenever they change (game_menu_input.h),
// so nothing polls while it is shut or open. Once it closes the game reads its controllers again only when nothing is held (GM_SETTLE), so the press that closed it never reaches
// the game. The log says when it opens and closes (dm_front_menu_set, which also marks the frames made under it). The rows the game takes at once apply through dm_setting_live below
bool dm_mac_game_menu_open(void *view, uint32_t held);   // GameMenuMac.swift
void dm_mac_game_menu_close(void);
void dm_mac_game_menu_input(uint32_t bits);
static uint32_t g_gm_pad[DM_PLAYERS], g_gm_keys;   // each player's controller and the keyboard, as the panel reads them
static uint32_t gm_held(void) { uint32_t b = g_gm_keys; for (int p = 0; p < DM_PLAYERS; p++) b |= g_gm_pad[p]; return b; }
static void gm_changed(void) {   // an input changed while the menu has the input
    uint32_t held = gm_held();
    if (g_gm == GM_OPEN) { dm_mac_game_menu_input(held); return; }
    if ((g_gm = gm_settle(g_gm, held)) == GM_CLOSED) pads_reread();   // nothing held: the game reads each controller as it is now
}
static void gm_pad(int p, uint64_t m, int32_t lx, int32_t ly) {
    if (p < 0 || p >= DM_PLAYERS) return;
    uint32_t b = gm_bits(m, lx, ly);
    if (b == g_gm_pad[p]) return;
    g_gm_pad[p] = b; gm_changed();
}
static void gm_release(void) {
    if (g_gm == GM_CLOSED) return;
    memset(g_gm_pad, 0, sizeof g_gm_pad); g_gm_keys = 0;
    gm_changed();
}
static void gm_open(const char *by) {
    if (g_gm == GM_OPEN || !g_win || !g_in.kbd_on || cp_blocks_input(g_cp.phase) || hq_blocks_input(g_hq.phase)) return;
    mouse_capture_set(0);
    g_btn = 0; g_mouse_pad_btn = 0; g_w = g_a = g_s = g_d = 0; g_rl = g_ru = g_rr = g_rd = 0; push();   // nothing the game held stays pressed under the menu
    if (g_mouse_down) { g_mouse_down = 0; dm_touch_set(NULL, 0); }
    pads_release();
    g_gm = GM_OPEN; memset(g_gm_pad, 0, sizeof g_gm_pad); g_gm_keys = 0;
    pads_reread();   // each controller as it is now, into the menu's bits: a button held at the opening counts once it was let go
    if (!dm_mac_game_menu_open((__bridge void *)g_win.contentView, gm_held())) { g_gm = GM_CLOSED; pads_reread(); return; }
    dm_front_menu_set(1, by);
}
static void gm_toggle(const char *by) { if (g_gm == GM_OPEN) dm_mac_game_menu_close(); else if (g_gm == GM_CLOSED) gm_open(by); }
// GameMenuMac.swift: the panel closed (its B, +, Close, a click beside it, Home, Game Menu…, a row that closes it first): the game has its input once nothing is held
void dm_gamepad_panel_closed(void) {
    if (g_gm != GM_OPEN) return;
    g_gm = GM_SETTLE; dm_front_menu_set(0, "game menu");
    gm_changed();
}
// A key while the menu has the keyboard (its moves: gm_key), or Escape opening it; 1 when it took the key. A key that was down when the menu opened is let go into nothing
static int gm_key_event(NSEvent *e, int down) {
    if (g_gm == GM_CLOSED) {
        if (!down || e.keyCode != GM_OPEN_KEY) return 0;
        gm_open("Escape"); return 1;
    }
    uint32_t b = gm_key(e.keyCode);
    if (!b) return g_gm == GM_OPEN;   // a key the menu has no use for: nothing while it is up, the game's once it has closed
    uint32_t was = g_gm_keys;
    g_gm_keys = down ? (g_gm_keys | b) : (g_gm_keys & ~b);
    if (g_gm_keys != was) gm_changed();
    return 1;
}
@interface DmGameMenuTarget : NSObject @end
@implementation DmGameMenuTarget
- (void)gameMenu:(id)sender { (void)sender; gm_toggle("menu bar"); }   // the app menu's Game Menu… (⌘,)
@end
static DmGameMenuTarget *g_game_menu_target;
// A controller GameController does not list is there (a raw HID pad, a Switch 2 pad, Joy-Cons read from HID): the panel shows its ring and button hints
bool dm_mac_pads_any(void) { return g_hidpads || g_jc1_pads || dm_switch2_pads(); }

// The in-game menu's picks go into the environment under one lock (dm_setting_env, from GameMenu.swift), and a host thread that reads one of those variables while the game runs
// copies it under the same lock (front_env_copy, front.h), as on the iPhone (front_ios.m): DM_PRESENT_UPSCALE, DM_PRESENT_SHARPEN and DM_POST_AA on the present thread, DM_PRESET,
// DM_FRAMEGEN and DM_FPS_CTL once a second (nvn_framegen.inc, hle_fctl.c), DM_NVN_LOSSY at most once a second as render targets are made (nvn_mtl.m lossy_mode). The others the Mac's menu sets are read on the main thread
static pthread_mutex_t g_env_lock = PTHREAD_MUTEX_INITIALIZER;
void dm_setting_env(const char *env, const char *value) { pthread_mutex_lock(&g_env_lock); setenv(env, value, 1); pthread_mutex_unlock(&g_env_lock); }
int front_env_copy(const char *name, char *out, size_t cap) {
    pthread_mutex_lock(&g_env_lock);
    const char *e = getenv(name);
    if (cap) strlcpy(out, e ? e : "", cap);
    pthread_mutex_unlock(&g_env_lock);
    return e != NULL;
}
void mtl_present_upscale_set(const char *mode);   // nvn_mtl.m: the present thread takes each at its next present
void mtl_present_sharpen_set(const char *level);
void mtl_present_aa_set(const char *mode);
static NSMenuItem *g_stick_motion_item;   // Controls → Right Stick Motion menu bar item, synced with in-game menu
// The settings the Mac's in-game menu offers (GameMenu.swift), each taking effect while the game runs; the others wait for the next start, as the menu says. value NULL: only whether
// env is one of them; otherwise apply it (the menu has saved it and put it in the environment, dm_setting_env). The iPhone's list (front_ios.m) less what the Mac has no row for
// (Picture, Vitals, the touch controls, Low Power Mode's hold) and with Display mode, which enters or leaves full screen. Console mode changes as on a Switch put in or taken out
// of its dock. Main thread
bool dm_setting_live(const char *env, const char *value) {
    if (!env || !g_win) return false;
    if (!strcmp(env, "DM_OPMODE")) {
        if (value) { int m = atoi(value) ? 1 : 0; dm_set_opmode(m); LOG("front end: console mode %s (in-game menu)", m ? "docked" : "handheld"); }
        return true;
    }
    if (!strcmp(env, "DM_PRESENT_UPSCALE")) { if (value) { mtl_present_upscale_set(value); LOG("front end: upscaling %s (in-game menu)", value); } return true; }
    if (!strcmp(env, "DM_PRESENT_SHARPEN")) { if (value) { mtl_present_sharpen_set(value); LOG("front end: sharpening %s (in-game menu)", value); } return true; }
    if (!strcmp(env, "DM_POST_AA")) { if (value) { mtl_present_aa_set(value); LOG("front end: anti-aliasing %s (in-game menu)", value); } return true; }
    if (!strcmp(env, "DM_POST_FX")) { if (value) { mtl_present_postfx_set(value); LOG("front end: visual filter %s (in-game menu)", value); } return true; }
    if (!strcmp(env, "DM_RUMBLE")) { if (value) { dm_haptics_set_enabled(atoi(value) != 0); LOG("front end: game rumble %s (in-game menu)", atoi(value) ? "on" : "off"); } return true; }
    if (pad_map_env(env)) { if (value) dm_pad_map_reload(front_env_copy); return true; }   // the Controller rows: the host's map replaced at once (pad_map.h)
    if (!strcmp(env, "DM_STICK_MOTION")) {
        if (value) {
            int on = atoi(value) != 0;
            dm_stick_motion_set(on);
            if (g_stick_motion_item) g_stick_motion_item.state = on ? NSControlStateValueOn : NSControlStateValueOff;
            LOG("front end: right-stick motion %s (in-game menu)", on ? "on" : "off");
        }
        return true;
    }
    if (!strcmp(env, "DM_FRAMEGEN")) { if (value) LOG("front end: frame generation %s (in-game menu)%s", strcmp(value, "1") ? "off" : "on", mtl_framegen_why() == DM_FG_NONE ? ", from the next start" : ""); return true; }   // as on the iPhone (front_ios.m): nvn_framegen.inc reads it once a second
    if (!strcmp(env, "DM_FRAMEGEN_MODE")) { if (value) LOG("front end: frame generation mode %s (in-game menu)", value); return true; }
    if (!strcmp(env, "DM_SPATIAL_AUDIO")) { if (value) { dm_spatial_audio_set(value); LOG("front end: spatial audio %s (in-game menu)", value); } return true; }
    if (!strcmp(env, "DM_FULLSCREEN")) {
        if (value) {
            int want = strcmp(value, "0") != 0, full = (g_win.styleMask & NSWindowStyleMaskFullScreen) != 0;
            if (want != full) [g_win toggleFullScreen:nil];
            LOG("front end: display mode %s (in-game menu)", want ? "fullscreen" : "window");
        }
        return true;
    }
    return false;
}
// Nothing the Mac's front end holds while the game runs (the iPhone's Picture under Ultrawide)
bool dm_setting_held(const char *env) { (void)env; return false; }
const char *dm_setting_held_value(const char *env) { (void)env; return NULL; }
// Why a live setting does nothing at the moment, as only the running game knows it: the present's last outcome for Upscaling, Sharpening and Anti-aliasing, and Frame generation's
// status (front_setting.h)
const char *dm_setting_why(const char *env) {
    if (!g_win) return NULL;
    if (env && !strcmp(env, "DM_FRAMEGEN")) { char v[4]; int want = front_env_copy("DM_FRAMEGEN", v, sizeof v) && !strcmp(v, "1"); return front_setting_framegen_why(mtl_framegen_why(), want, "Mac"); }   // the row's status (front_setting.h)
    if (env && !strcmp(env, "DM_MOTION")) return front_setting_motion_why(env, dm_pad_map_motion_started_off(), !(dm_pad_map().flags & PAD_MAP_MOTION_OFF));
    if (front_spatial_audio_env(env)) return front_setting_spatial_why(dm_spatial_audio_why(), "Mac");
    if (env && !strcmp(env, "DM_POST_FX")) return front_setting_postfx_why(env, mtl_present_postfx_why(), 0);
    return front_setting_present_why(env, mtl_present_fx_why(), mtl_present_sharp_why(), mtl_present_aa_why(), 0);
}
// MetalFX upscaled at the last present: the menu leaves out the launcher's hint for the row
bool dm_setting_working(const char *env) { return env && g_win && !strcmp(env, "DM_PRESENT_UPSCALE") && mtl_present_fx_why() == DM_FX_UPSCALED; }

static void pads_start(void) {
    const char *e = getenv("DM_PAD_MERGE"); g_merge = e && atoi(e);
    e = getenv("DM_KBD_PLAYER"); g_kbd_own = !g_merge && e && !strcmp(e, "own");
    e = getenv("DM_PAD_PRESS_TO_JOIN"); g_press_to_join = !g_merge && e && atoi(e);
    front_mac_input_init(&g_in, front_mac_pad_background(getenv("DM_PAD_BACKGROUND")), g_win ? g_win.isKeyWindow : 1, g_win ? g_win.miniaturized : 0);
    if (g_in.gc_bg) GCController.shouldMonitorBackgroundEvents = YES;
    static const char kbd = 0;
    if (g_kbd_own) pad_slot_take(&g_slots, &kbd, "keyboard");   // holds player 1 for good
    LOG("front end: %s", g_merge ? "every controller is player 1 (DM_PAD_MERGE)" : g_kbd_own ? "the keyboard is player 1, each controller a player of its own from player 2 on (DM_KBD_PLAYER=own)"
                                                                           : "each controller is a player of its own, the keyboard plays with player 1");
    if (g_press_to_join) LOG("front end: a controller becomes a player at its first button press, the lowest player free (DM_PAD_PRESS_TO_JOIN)");
    if (g_in.pad_bg) LOG("front end: controllers stay active while another app is in front (DM_PAD_BACKGROUND); minimizing the window still releases them");
    hq_start();
    (void)dm_pad_map();   // the player's controller map (pad_map.h) read from the environment now, on the main thread before the in-game menu can change it (dm_setting_live)
    pads_changed(nil);
    hq_log_setting();
    dm_motion_pro_start(pro_devices_changed);
    dm_jc1_start(g_merge);
    hidpad_start();
    static const dm_switch2_front s2front = {s2pad_attach, s2pad_detach, s2pad_read, s2pad_player, s2pad_blocked};
    dm_switch2_start(&s2front);
    if (!g_in.pad_on) { dm_motion_pro_active(0); dm_switch2_active(0); dm_jc1_active(0); }
}

// Left drag is one finger. Right drag mirrors a second finger across the picture centre for pinches.
// The first button down owns the touches until it lifts. The content view takes the clicks,
// not a window-wide event monitor, so clicks on the title bar, the window buttons and the resize edges still reach AppKit.
// The picture's width / height (front.h front_picture_shape; 16:9 until the first present), which the present fits into the view
static _Atomic double g_picture_aspect = 16.0 / 9.0;
void front_picture_shape(int w, int h) { if (w > 0 && h > 0) g_picture_aspect = (double)w / h; }
@interface DmGameView : NSView @end
@implementation DmGameView
- (instancetype)initWithFrame:(NSRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.allowedTouchTypes = NSTouchTypeMaskIndirect;
        self.wantsRestingTouches = NO;
    }
    return self;
}
- (void)toggleStickMotion:(NSMenuItem *)sender {   // Controls → Right Stick Motion (⌘⇧G): hle_hid.c dm_stick_motion_set
    int enabled = !dm_stick_motion_enabled();
    dm_stick_motion_set(enabled);
    sender.state = enabled ? NSControlStateValueOn : NSControlStateValueOff;
}
- (void)toggleMouseCapture:(NSMenuItem *)sender {   // Controls → Capture Mouse for Joy-Con 2 (⌘⇧M)
    (void)sender;
    mouse_capture_set(!g_mouse_captured);
}
- (void)selectMouseHand:(NSMenuItem *)sender {   // Controls → Joy-Con 2 Mouse submenu
    int next = (int)sender.tag;
    if (next < 0 || next > 2) next = 0;
    if (g_mac_mouse_hand == 2 && next != 2) trackpad_touches_clear();
    g_mac_mouse_hand = next;
    for (int i = 0; i < 3; i++)
        if (g_mouse_hand_items[i]) g_mouse_hand_items[i].state = (i == next) ? NSControlStateValueOn : NSControlStateValueOff;
}
- (BOOL)picturePoint:(NSEvent *)e nx:(float *)nx ny:(float *)ny {
    NSPoint p = [self convertPoint:e.locationInWindow fromView:nil]; NSSize b = self.bounds.size;
    double w = b.width, h = b.height;
    if (w <= 0 || h <= 0) return NO;
    double a = g_picture_aspect; if (w / h > a) w = h * a; else h = w / a;   // the centered picture the present fits into the view (16:9, or a taller one under DM_SCREEN_ASPECT)
    double x0 = (b.width - w) / 2, y0 = (b.height - h) / 2;
    *nx = (float)fmin(fmax((p.x - x0) / w, 0), 0.999);
    *ny = (float)fmin(fmax(1 - (p.y - y0) / h, 0), 0.999);   // AppKit view origin is at bottom left, touchscreen / Nmouse origin is top left
    return YES;
}
- (void)sendNmouse:(NSEvent *)e wheelX:(int)wx wheelY:(int)wy {
    if (!g_in.kbd_on || !dm_joy_mouse_wanted() || dm_joy_mouse_physical_active()) return;
    uint32_t handFlag = (g_mac_mouse_hand == 1) ? DM_HOST_MOUSE_FLAG_LEFT_HAND : 0u;
    if (g_mouse_captured) {
        dm_host_mouse(0.f, 0.f, (float)e.deltaX, (float)e.deltaY, wx, wy, g_mac_mouse_btn,
                      DM_HOST_MOUSE_FLAG_REL | DM_HOST_MOUSE_FLAG_SURFACE | handFlag);
        return;
    }
    float nx, ny;
    if (![self picturePoint:e nx:&nx ny:&ny]) return;
    dm_host_mouse(nx, ny, (float)e.deltaX, (float)e.deltaY, wx, wy, g_mac_mouse_btn,
                  DM_HOST_MOUSE_FLAG_ABS | DM_HOST_MOUSE_FLAG_REL | DM_HOST_MOUSE_FLAG_SURFACE | handFlag);
}
- (void)handleTrackpadTouches:(NSEvent *)e ended:(BOOL)ended {
    if (!g_in.kbd_on || g_mac_mouse_hand != 2 || !dm_joy_mouse_wanted() || dm_joy_mouse_physical_active()) return;
    NSSet<NSTouch *> *touches = [e touchesMatchingPhase:ended ? (NSTouchPhaseEnded | NSTouchPhaseCancelled) : (NSTouchPhaseBegan | NSTouchPhaseMoved) inView:self];
    if (!touches.count) return;
    float sum_dx[2] = {0, 0}, sum_dy[2] = {0, 0};
    int moved_side[2] = {0, 0};
    int ended_side[2] = {0, 0};
    for (NSTouch *t in touches) {
        if (t.type != NSTouchTypeIndirect) continue;
        NSPoint pos = t.normalizedPosition;
        int idx = -1;
        for (int i = 0; i < 10; i++) {
            if (g_trk_touches[i].ident && [g_trk_touches[i].ident isEqual:t.identity]) { idx = i; break; }
        }
        if (ended) {
            if (idx >= 0) {
                ended_side[g_trk_touches[idx].side & 1] = 1;
                g_trk_touches[idx].ident = nil;
            }
            continue;
        }
        if (t.phase == NSTouchPhaseBegan || idx < 0) {
            if (idx < 0) {
                for (int i = 0; i < 10; i++) {
                    if (!g_trk_touches[i].ident) { idx = i; break; }
                }
            }
            if (idx < 0) continue;
            int side = (pos.x < 0.5) ? 0 : 1;
            g_trk_touches[idx].ident = t.identity;
            g_trk_touches[idx].side = side;
            g_trk_touches[idx].x = (float)pos.x;
            g_trk_touches[idx].y = (float)pos.y;
            moved_side[side] = 1;
        } else {
            int side = g_trk_touches[idx].side & 1;
            sum_dx[side] += ((float)pos.x - g_trk_touches[idx].x) * 420.0f;
            sum_dy[side] += (g_trk_touches[idx].y - (float)pos.y) * 420.0f;   // AppKit trackpad y grows upward; mouse dy grows downward
            g_trk_touches[idx].x = (float)pos.x;
            g_trk_touches[idx].y = (float)pos.y;
            moved_side[side] = 1;
        }
    }
    for (int s = 0; s < 2; s++) {
        if (moved_side[s]) dm_host_mouse_jcms(s, sum_dx[s], sum_dy[s], DM_HOST_MOUSE_FLAG_REL | DM_HOST_MOUSE_FLAG_SURFACE);
        if (ended_side[s]) {
            int still = 0;
            for (int i = 0; i < 10; i++)
                if (g_trk_touches[i].ident && (g_trk_touches[i].side & 1) == s) { still = 1; break; }
            if (!still) dm_host_mouse_jcms(s, 0.f, 0.f, DM_HOST_MOUSE_FLAG_REL);
        }
    }
}
- (void)touchesBeganWithEvent:(NSEvent *)e { [self handleTrackpadTouches:e ended:NO]; }
- (void)touchesMovedWithEvent:(NSEvent *)e { [self handleTrackpadTouches:e ended:NO]; }
- (void)touchesEndedWithEvent:(NSEvent *)e { [self handleTrackpadTouches:e ended:YES]; }
- (void)touchesCancelledWithEvent:(NSEvent *)e { [self handleTrackpadTouches:e ended:YES]; }
- (void)touchMouse:(NSEvent *)e fingers:(int)n {
    if (!g_in.kbd_on || (g_mouse_down && g_mouse_down != n)) return;
    float nx, ny;
    if (![self picturePoint:e nx:&nx ny:&ny]) return;
    dm_touch touches[] = {{0, nx, ny}, {1, fminf(1 - nx, 0.999f), fminf(1 - ny, 0.999f)}};
    dm_touch_set(touches, n); g_mouse_down = n;
}
// A trackpad pinch holds two fingers side by side around the pointer and spreads or closes them with the gesture.
// It owns the touches as g_mouse_down == 3 until the gesture ends.
static dm_touch g_pinch_centre;
static double g_pinch_scale;
- (void)magnifyWithEvent:(NSEvent *)e {
    if (!g_in.kbd_on) return;
    if (e.phase == NSEventPhaseBegan) {
        float nx, ny;
        if (g_mouse_down || ![self picturePoint:e nx:&nx ny:&ny]) return;
        g_pinch_centre = (dm_touch){0, nx, ny}; g_pinch_scale = 1; g_mouse_down = 3;
    }
    if (g_mouse_down != 3) return;
    if (e.phase == NSEventPhaseEnded || e.phase == NSEventPhaseCancelled) { g_mouse_down = 0; dm_touch_set(NULL, 0); return; }
    g_pinch_scale = fmin(fmax(g_pinch_scale * (1 + e.magnification), 0.2), 4);
    float d = (float)(0.08 * g_pinch_scale);   // half the finger spread, in picture widths
    dm_touch touches[] = {{0, fmaxf(g_pinch_centre.x - d, 0), g_pinch_centre.y}, {1, fminf(g_pinch_centre.x + d, 0.999f), g_pinch_centre.y}};
    dm_touch_set(touches, 2);
}
- (void)mouseMoved:(NSEvent *)e { [self sendNmouse:e wheelX:0 wheelY:0]; }
- (void)mouseDown:(NSEvent *)e {
    if (!g_in.kbd_on) return;
    g_mac_mouse_btn |= DM_HOST_MOUSE_LEFT;
    if (g_mouse_captured) { g_mouse_pad_btn |= (g_mac_mouse_hand == 1) ? DM_BTN_L : DM_BTN_R; push(); }
    [self sendNmouse:e wheelX:0 wheelY:0];
    if (!joy_mouse_host_active() || (e.modifierFlags & NSEventModifierFlagOption))
        [self touchMouse:e fingers:1];
}
- (void)mouseDragged:(NSEvent *)e {
    if (!g_in.kbd_on) return;
    [self sendNmouse:e wheelX:0 wheelY:0];
    if (g_mouse_down == 1) [self touchMouse:e fingers:1];
}
- (void)mouseUp:(NSEvent *)e {
    g_mac_mouse_btn &= ~DM_HOST_MOUSE_LEFT;
    if (g_mouse_pad_btn) { g_mouse_pad_btn &= ~(g_mac_mouse_hand == 1 ? DM_BTN_L : DM_BTN_R); push(); }
    [self sendNmouse:e wheelX:0 wheelY:0];
    if (g_mouse_down == 1) { g_mouse_down = 0; dm_touch_set(NULL, 0); }
}
- (void)rightMouseDown:(NSEvent *)e {
    if (!g_in.kbd_on) return;
    g_mac_mouse_btn |= DM_HOST_MOUSE_RIGHT;
    if (g_mouse_captured) { g_mouse_pad_btn |= (g_mac_mouse_hand == 1) ? DM_BTN_ZL : DM_BTN_ZR; push(); }
    [self sendNmouse:e wheelX:0 wheelY:0];
    if (!joy_mouse_host_active() || (e.modifierFlags & NSEventModifierFlagOption))
        [self touchMouse:e fingers:2];
}
- (void)rightMouseDragged:(NSEvent *)e {
    if (!g_in.kbd_on) return;
    [self sendNmouse:e wheelX:0 wheelY:0];
    if (g_mouse_down == 2) [self touchMouse:e fingers:2];
}
- (void)rightMouseUp:(NSEvent *)e {
    g_mac_mouse_btn &= ~DM_HOST_MOUSE_RIGHT;
    if (g_mouse_pad_btn) { g_mouse_pad_btn &= ~(g_mac_mouse_hand == 1 ? DM_BTN_ZL : DM_BTN_ZR); push(); }
    [self sendNmouse:e wheelX:0 wheelY:0];
    if (g_mouse_down == 2) { g_mouse_down = 0; dm_touch_set(NULL, 0); }
}
- (void)otherMouseDown:(NSEvent *)e { if (!g_in.kbd_on) return; if (e.buttonNumber == 2) { g_mac_mouse_btn |= DM_HOST_MOUSE_MIDDLE; [self sendNmouse:e wheelX:0 wheelY:0]; } }
- (void)otherMouseDragged:(NSEvent *)e { if (e.buttonNumber == 2) [self sendNmouse:e wheelX:0 wheelY:0]; }
- (void)otherMouseUp:(NSEvent *)e { if (e.buttonNumber == 2) { g_mac_mouse_btn &= ~DM_HOST_MOUSE_MIDDLE; [self sendNmouse:e wheelX:0 wheelY:0]; } }
- (void)scrollWheel:(NSEvent *)e { [self sendNmouse:e wheelX:(int)lrint(e.scrollingDeltaX) wheelY:(int)lrint(e.scrollingDeltaY)]; }
// The drawable follows the view in pixels: a layer assigned to a layer-backed view kept the drawable at the first window's 1280x720 in fullscreen too, so the game picture was
// scaled down to it and up again by the compositor
- (void)fitDrawable {
    CAMetalLayer *l = (CAMetalLayer *)self.layer; if (![l isKindOfClass:CAMetalLayer.class] || !self.window) return;
    l.contentsScale = self.window.backingScaleFactor;
    NSSize px = [self convertSizeToBacking:self.bounds.size]; if (px.width < 1 || px.height < 1 || CGSizeEqualToSize(l.drawableSize, px)) return;
    l.drawableSize = px; LOG("front end: drawable %.0fx%.0f", px.width, px.height);
}
- (void)setFrameSize:(NSSize)s { [super setFrameSize:s]; [self fitDrawable]; }
- (void)viewDidChangeBackingProperties { [super viewDidChangeBackingProperties]; [self fitDrawable]; }
@end

// AppKit reports a refused fullscreen request only to the window delegate (there is no notification for it)
static void (^g_fs_failed)(void);
@interface DmWinDelegate : NSObject <NSWindowDelegate> @end
@implementation DmWinDelegate
- (void)windowDidFailToEnterFullScreen:(NSWindow *)w { (void)w; if (g_fs_failed) g_fs_failed(); }
@end

typedef struct { void (*fn)(void); } guest_arg;
static void *guest_tramp(void *p) {
    static char alt[65536];                       // The signal alternate stack is per thread; crash printing must also work on the guest thread
    stack_t ss = {.ss_sp = alt, .ss_size = sizeof alt}; sigaltstack(&ss, 0);
    ((guest_arg *)p)->fn(); LOG("guest thread finished"); exit(0);
}

// Metal reads MTL_HUD_ENABLED when the process makes its first device, which can be before the window: set from DM_METAL_HUD before main (set in front_run, the HUD did not show)
__attribute__((constructor)) static void hud_env(void) { front_hud_env(); }

// ---------- Cheats: the menu and the panel (hle_cheats.c holds every state; these only show it and call it) ----------

// A string of the engine as an NSString that is never nil: cheat names, sections and notes come from the player's files,
// which may be Shift-JIS or Latin-1, and a UTF-8 name cut at the engine's buffer size may end in half a character. UTF-8
// first, then UTF-8 without up to three trailing bytes, then Shift-JIS, then Windows-1252 (which decodes any byte)
static NSString *engine_str(const char *s) {
    if (!s) return @"";
    size_t n = strlen(s);
    for (size_t cut = 0; cut <= 3 && cut <= n; cut++) {
        NSString *u = [[NSString alloc] initWithBytes:s length:n - cut encoding:NSUTF8StringEncoding];
        if (u) return u;
    }
    return [[NSString alloc] initWithBytes:s length:n encoding:NSShiftJISStringEncoding]
        ?: [[NSString alloc] initWithBytes:s length:n encoding:NSWindowsCP1252StringEncoding] ?: @"";
}

// A path quoted for the shell (single quotes; a quote inside becomes '\'')
static NSString *shell_quote(NSString *p) { return [NSString stringWithFormat:@"'%@'", [p stringByReplacingOccurrencesOfString:@"'" withString:@"'\\''"]]; }

// The name a row shows: the on half of an on / off pair loses its " - on" (the pair is one switch, its off half has no row)
static NSString *cheat_display_name(int i) {
    NSString *n = engine_str(dm_cheat_name_at(i));
    if (!(dm_cheat_flags_at(i) & DM_CHEAT_PAIR_ON)) return n;
    static NSRegularExpression *re;
    if (!re) re = [NSRegularExpression regularExpressionWithPattern:@"(\\s*[-:_]\\s*|\\s+|\\s*[(\\[]\\s*)on\\s*[)\\]]?\\s*$" options:NSRegularExpressionCaseInsensitive error:nil];
    NSString *base = [re stringByReplacingMatchesInString:n options:0 range:NSMakeRange(0, n.length) withTemplate:@""];
    return base.length ? base : n;
}

// Does entry i get a row of its own? Not the off half of a pair (its on half is the switch) and not a section marker
// (the section shows as a header above its entries)
static BOOL cheat_has_row(int i) {
    int f = dm_cheat_flags_at(i);
    return !(f & (DM_CHEAT_PAIR_OFF | DM_CHEAT_SECTION_START | DM_CHEAT_SECTION_END));
}

// The row's whole title, the same string the menu's row carries: the name, plus the run-time reason when there is one,
// "— master code (always on)" for a master code, "(nxnative only)" for a cheat this host runs itself (never-decrease)
static NSString *cheat_row_title(int i) {
    const char *why = dm_cheat_why_at(i);
    int kind = dm_cheat_kind_at(i), f = dm_cheat_flags_at(i);
    NSString *n = cheat_display_name(i);
    if (kind == 1) return [n stringByAppendingString:@" — master code (always on)"];
    if (why && *why) return [n stringByAppendingString:engine_str(why)];
    if (f & DM_CHEAT_HOST) return [n stringByAppendingString:@" (nxnative only)"];
    return n;
}

// The row's tooltip: the title, the meta file's note (how scripts/cheat_anchor.py compiled it), what a host-only or a
// one-pass cheat does
static NSString *cheat_row_tip(int i) {
    NSMutableString *t = [cheat_row_title(i) mutableCopy];
    int f = dm_cheat_flags_at(i);
    const char *note = dm_cheat_note_at(i);
    if (note && *note) [t appendFormat:@"\n%@", engine_str(note)];
    if (f & DM_CHEAT_HOST) [t appendString:@"\nRun by nxnative itself: it keeps the highest value seen since it was turned on; other engines see an empty entry."];
    if (f & DM_CHEAT_ONCE) [t appendString:@"\nApplied once: it writes one pass, then turns itself off."];
    if (f & DM_CHEAT_PAIR_ON) [t appendString:@"\nSwitching it off puts the game's original code back."];
    if (f & DM_CHEAT_WEAK) [t appendString:@"\nResolved weakly for this build: check its effect."];
    return t;
}

// The row's state as hle_cheats.c has it: a plain cheat carries its own on state, a master code is always on, and a
// disabled row (unsupported opcode, malformed, or killed at run time) or a label is off, its checkbox not clickable
static NSControlStateValue cheat_row_state(int i) {
    int kind = dm_cheat_kind_at(i);
    return kind == 1 || (kind == 0 && dm_cheat_on_at(i)) ? NSControlStateValueOn : NSControlStateValueOff;
}

// A build's name for a player: "1.0.3 (build E1D8B399B787AE41)", or the build ID alone when its version is unknown
static NSString *build_label(const char *bid, const char *ver) {
    return ver && *ver ? [NSString stringWithFormat:@"%@ (build %@)", engine_str(ver), engine_str(bid)] : [NSString stringWithFormat:@"build %@", engine_str(bid)];
}

// "Open cheats folder": the menu's and the panel's action, one helper — create the folder when missing, then reveal it in Finder
static void cheats_open_folder(void) {
    const char *dir = dm_cheats_dir_path();
    if (dir && *dir) { mkdir(dir, 0755); [[NSWorkspace sharedWorkspace] openURL:[NSURL fileURLWithPath:@(dir)]]; }
}

// The Cheats panel (the menu's "Show Cheats Window", ⌘⇧C, or DM_CHEATS_WINDOW=1 at launch): a utility NSPanel that stays
// open beside the game window, toggles applied live, scrollable. It never takes the key window from the game for a click
// (becomesKeyOnlyIfNeeded, shown with orderFront), so the game keeps the keyboard and the controllers; it becomes key only
// while the player types in its search field or a value field, and Return or Escape there hands the keyboard back.
// Created once lazily and kept for the process's lifetime, closed only to hide (its place and size survive in the frame
// autosave "DmCheatsPanel"). Every row comes from the C API (dm_cheat* in dm.h); the class holds no cheats state of its own
// beyond the controls. Top to bottom:
//   - the header (game build and version, counts) and, when it applies, a line about safe mode with Restore;
//   - Cheats On (the master switch), Select All / Deselect All and the search field;
//   - the rows: section headers, labels, one row per cheat (an on / off pair is one row; a "set" cheat has an Apply button
//     instead of a checkbox; an "ask" cheat a value field; ⓘ shows its details), then the cheats the compiler left out,
//     the other builds' files, and the anchored sources not compiled for this build;
//   - a details line (a cheat's dry run and note, or the load report);
//   - Reload, Open folder, Find Cheats… (in Ryujinx, the yuzu family and SD cards) and Report.
// A .txt or a .cheats.toml dropped on the panel is copied into the cheats folder (import below; the drop works from a
// background Finder window, see DmCheatsDropView). The rows are rebuilt
// when what they were built from changes (a reload, the search text), updated in place otherwise; a ~1 s timer runs only
// while the panel is visible
@interface DmCheatsPanel : NSObject <NSWindowDelegate, NSTextFieldDelegate, NSSearchFieldDelegate>
- (void)show;      // create the panel if needed, order it front (not key) and refresh
- (void)refresh;   // the one refresh for every trigger: shown, a click, Reload, a Cheats-menu toggle, the 1 s timer
- (BOOL)importFiles:(NSArray<NSURL *> *)urls;   // copy dropped / found cheat files into the cheats folder, reload
@end
static DmCheatsPanel *g_cheats_panel;   // created on the first Show Cheats Window, kept for the process's lifetime

// The panel class: a panel may become key (its search and value fields need the keyboard); becomesKeyOnlyIfNeeded keeps a
// checkbox click from making it key
@interface DmCheatsNSPanel : NSPanel @end
@implementation DmCheatsNSPanel
- (BOOL)canBecomeKeyWindow { return YES; }
@end

// The panel's content view: it takes dropped files (a .txt or .cheats.toml) for the import. The utility panel hides while
// another app is in front, so a drop works from a Finder window dragged without activating Finder first (a background
// window), not after clicking into Finder; Find Cheats… covers the usual places without a drag
@interface DmCheatsDropView : NSView @end
@implementation DmCheatsDropView
// A drag enters: accept it as a copy when it carries a cheat file
- (NSDragOperation)draggingEntered:(id<NSDraggingInfo>)info {
    NSArray *urls = [info.draggingPasteboard readObjectsForClasses:@[NSURL.class] options:@{NSPasteboardURLReadingFileURLsOnlyKey: @YES}];
    for (NSURL *u in urls) {
        NSString *e = u.lastPathComponent.lowercaseString;
        if ([e hasSuffix:@".txt"] || [e hasSuffix:@".cheats.toml"]) return NSDragOperationCopy;
    }
    return NSDragOperationNone;
}
// The drop: the import runs a main-queue turn later, so its questions (modal alerts) do not hold Finder's drag session open
- (BOOL)performDragOperation:(id<NSDraggingInfo>)info {
    NSArray *urls = [info.draggingPasteboard readObjectsForClasses:@[NSURL.class] options:@{NSPasteboardURLReadingFileURLsOnlyKey: @YES}];
    if (!urls.count || !g_cheats_panel) return NO;
    dispatch_async(dispatch_get_main_queue(), ^{ [g_cheats_panel importFiles:urls]; });
    return YES;
}
@end

// The scroll view's document view: flipped, so the stack view's rows start at the top and the scroll position counts
// downward like the rows (unflipped, everything would sit at the bottom of the document view)
@interface DmCheatsDocView : NSView @end
@implementation DmCheatsDocView
- (BOOL)isFlipped { return YES; }
@end

// The Cheats menu of the game window (hle_cheats.c's rows, only meaningful with a window): rebuilt on every open, so the
// loaded file's state, the menu's toggles and the cheats the VM disabled at run time are what the player sees. Rows: Show
// Cheats Window (⌘⇧C), Cheats On (the master switch) and, in safe mode, Restore Saved Cheats; then the panel's rows in
// short (section headers, labels, one row per cheat, a pair as one row, "set" cheats applied on click), the other builds'
// files when none of this build is loaded, and Reload cheats (⌘R) / Open cheats folder. A click here also refreshes the
// panel when one exists, so the two never disagree
@interface DmCaptureTarget : NSObject
@end
@implementation DmCaptureTarget
- (void)takeScreenshot:(id)sender { (void)sender; mac_capture(); }
- (void)saveClip:(id)sender { (void)sender; mac_save_clip(); }
@end
static DmCaptureTarget *g_capture_target;
@interface DmCheatsMenuDelegate : NSObject <NSMenuDelegate>
@end
@implementation DmCheatsMenuDelegate
// Rebuild the menu's rows from the engine (every open, and once at launch so its key equivalents exist)
- (void)menuNeedsUpdate:(NSMenu *)menu {
    [menu removeAllItems];
    NSMenuItem *sh = [menu addItemWithTitle:@"Show Cheats Window" action:@selector(showPanel:) keyEquivalent:@"c"];
    sh.target = self;
    sh.keyEquivalentModifierMask = NSEventModifierFlagCommand | NSEventModifierFlagShift;   // ⌘⇧C (the plain "c" already maps ZR)
    NSMenuItem *ms = [menu addItemWithTitle:@"Cheats On" action:@selector(toggleMaster:) keyEquivalent:@""];
    ms.target = self; ms.state = dm_cheats_master() ? NSControlStateValueOn : NSControlStateValueOff;
    if (dm_cheats_safe()) [menu addItemWithTitle:@"Restore Saved Cheats (safe mode)" action:@selector(restoreSafe:) keyEquivalent:@""].target = self;
    [menu addItem:NSMenuItem.separatorItem];
    const char *sec = "";
    for (int i = 0, n = dm_cheats_ncheats(); i < n; i++) {
        if (!cheat_has_row(i)) continue;
        const char *s = dm_cheat_section_at(i);
        if (strcmp(s, sec)) {   // a section header before its first entry
            sec = s;
            if (*s) [menu addItemWithTitle:[NSString stringWithFormat:@"— %@ —", engine_str(s)] action:nil keyEquivalent:@""].enabled = NO;
        }
        int kind = dm_cheat_kind_at(i), f = dm_cheat_flags_at(i);
        NSString *title = cheat_row_title(i);
        if (f & DM_CHEAT_ONCE) title = [title stringByAppendingString:@" (apply once)"];
        NSMenuItem *it = [menu addItemWithTitle:title action:nil keyEquivalent:@""];
        if (kind == 0) { it.target = self; it.action = @selector(toggleCheat:); it.tag = i; }
        it.enabled = kind == 0;
        it.state = cheat_row_state(i);
        it.toolTip = cheat_row_tip(i);
    }
    for (int i = 0, n = dm_cheats_nothers(); i < n; i++)   // .txt files of other builds, lightly disabled (the brief's wording)
        [menu addItemWithTitle:[NSString stringWithFormat:@"Cheats for %@ (another version of the game)", build_label(dm_cheats_other(i), dm_cheats_other_version(i))] action:nil keyEquivalent:@""].enabled = NO;
    if (!dm_cheats_found())
        [menu addItemWithTitle:[NSString stringWithFormat:@"No cheats for %@", build_label(dm_cheats_build(), dm_cheats_version())] action:nil keyEquivalent:@""].enabled = NO;
    [menu addItem:[NSMenuItem separatorItem]];
    NSMenuItem *re = [menu addItemWithTitle:@"Reload cheats" action:@selector(reloadCheats:) keyEquivalent:@"r"];
    re.target = self;
    const char *dir = dm_cheats_dir_path();
    NSMenuItem *op = [menu addItemWithTitle:@"Open cheats folder" action:dir && *dir ? @selector(openCheatsFolder:) : nil keyEquivalent:@""];
    op.target = self;
    op.enabled = dir && *dir != 0;
}
// A cheat row: toggle it (a "set" cheat runs one pass)
- (void)toggleCheat:(NSMenuItem *)it {
    dm_cheat_toggle((int)it.tag);
    it.state = dm_cheat_on_at((int)it.tag) ? NSControlStateValueOn : NSControlStateValueOff;   // The new state right now; a run-time [RED] kill shows its reason when the menu next opens
    if (g_cheats_panel) [g_cheats_panel refresh];   // the panel (if created) follows the menu so the two never disagree; its visibility is checked there
}
// Cheats On: the master switch
- (void)toggleMaster:(NSMenuItem *)it { (void)it; dm_cheats_master_set(!dm_cheats_master()); if (g_cheats_panel) [g_cheats_panel refresh]; }
// Restore Saved Cheats: leave safe mode
- (void)restoreSafe:(NSMenuItem *)it { (void)it; dm_cheats_safe_restore(); if (g_cheats_panel) [g_cheats_panel refresh]; }
// Reload cheats (⌘R): re-read the file in place
- (void)reloadCheats:(NSMenuItem *)it { (void)it; dm_cheats_reload(); if (g_cheats_panel) [g_cheats_panel refresh]; }
// Open cheats folder: create it when missing, reveal it in Finder
- (void)openCheatsFolder:(NSMenuItem *)it { (void)it; cheats_open_folder(); }
// Lazily create the panel on the first Show Cheats Window (it is kept for the process's lifetime) and order it front:
// orderFront keeps the game the key window
- (void)showPanel:(NSMenuItem *)it {
    (void)it;
    if (!g_cheats_panel) g_cheats_panel = [DmCheatsPanel new];   // created here, on the first Show Cheats Window
    [g_cheats_panel show];
}
@end
// The Amiibo menu (hle_sdk16.c), rebuilt on every open
@interface DmAmiiboMenuDelegate : NSObject <NSMenuDelegate>
@end
@implementation DmAmiiboMenuDelegate
- (void)menuNeedsUpdate:(NSMenu *)menu {
    [menu removeAllItems];
    NSMenuItem *scan = [menu addItemWithTitle:@"Scan Amiibo…" action:@selector(scanAmiibo:) keyEquivalent:@"a"];
    scan.target = self; scan.keyEquivalentModifierMask = NSEventModifierFlagCommand | NSEventModifierFlagShift;
    char name[128]; int have = dm_amiibo_name(name, sizeof name);
    NSMenuItem *rm = [menu addItemWithTitle:have ? [NSString stringWithFormat:@"Remove %@", @(name)] : @"No amiibo on the reader" action:have ? @selector(removeAmiibo:) : nil keyEquivalent:@""];
    rm.target = self; rm.enabled = have != 0;
}
- (void)scanAmiibo:(NSMenuItem *)it {
    (void)it; NSOpenPanel *panel = [NSOpenPanel openPanel];
    panel.message = @"Choose an amiibo dump (.bin)"; panel.allowsMultipleSelection = NO; panel.canChooseDirectories = NO;
    [panel beginWithCompletionHandler:^(NSModalResponse r) {
        if (r != NSModalResponseOK || !panel.URL) return;
        int rc = dm_amiibo_scan(panel.URL.fileSystemRepresentation);
        if (rc <= 0) {
            NSAlert *a = [NSAlert new];
            a.messageText = rc < 0 ? @"Amiibo already on the reader" : @"Not an amiibo dump";
            a.informativeText = rc < 0 ? @"Remove the current amiibo or wait for the game to finish reading it before scanning another."
                                       : @"The file is not a raw amiibo image (a .bin of 520 to 572 bytes).";
            [a runModal];
        }
    }];
}
- (void)removeAmiibo:(NSMenuItem *)it { (void)it; dm_amiibo_remove(); }
@end
static DmAmiiboMenuDelegate *g_amiibo_menu;
static DmCheatsMenuDelegate *g_cheats_menu;   // NSMenu keeps its delegate unretained

@implementation DmCheatsPanel {
    NSPanel *_panel;              // created once in show, kept for the process's lifetime
    NSTextField *_header;         // the one-line status line above the rows
    NSStackView *_safeRow;        // safe mode's line and Restore, hidden otherwise
    NSButton *_master;            // Cheats On: the master switch
    NSButton *_selectAll;         // enabled while some plain cheat is off
    NSButton *_deselectAll;       // enabled while some plain cheat is on
    NSSearchField *_search;       // filters the rows by name and section
    NSScrollView *_scroll;        // scrolls the rows
    NSStackView *_stack;          // the rows (vertical, leading alignment), inside _doc
    NSView *_doc;                 // the flipped document view the stack is pinned to
    NSTextField *_details;        // a cheat's dry run and note, or the load report
    NSButton *_openFolder;        // disabled while dm_cheats_dir_path() is empty
    NSMutableDictionary<NSNumber *, NSButton *> *_checks;   // cheat index -> its checkbox (or Apply button), to update in place
    NSMutableDictionary<NSNumber *, NSTextField *> *_values; // cheat index -> its value field
    NSMutableDictionary<NSNumber *, NSTextField *> *_labels; // cheat index -> the name label of a "set" cheat's row
    BOOL _rebuilding;             // the rows are being replaced: a field's end of editing then applies nothing
    NSString *_rows_sig;          // what the rows on screen were built from: a change rebuilds
    int _detailsFor;              // the cheat whose details are shown (-1: the report, -2: nothing)
    NSTimer *_refreshTimer;       // ~1 s, scheduled only while the panel is on screen; invalidated when it hides
    BOOL _upOnDeactivate;         // the panel was on screen when the app was deactivated: AppKit brings it back on activation
    BOOL _finding;                // a Find Cheats… scan is running on a background queue: another click does not start a second one
}

// A button of the panel's rows, styled once at its control size (dm_ui_control makes a font each call)
static NSButton *panel_button(NSString *title, id target, SEL action, NSControlSize size) {
    NSButton *b = [NSButton buttonWithTitle:title target:target action:action]; b.controlSize = size; dm_ui_control(b); return b;
}

// A horizontal row of views, leading-aligned
static NSStackView *panel_hrow(NSArray<NSView *> *views) {
    NSStackView *s = [NSStackView stackViewWithViews:views];
    s.orientation = NSUserInterfaceLayoutOrientationHorizontal; s.spacing = 8; s.translatesAutoresizingMaskIntoConstraints = NO;
    return s;
}

// A secondary-colour label that truncates instead of widening the panel, its whole text in the tooltip
static NSTextField *panel_note(NSString *text) {
    NSTextField *l = [NSTextField labelWithString:text];
    l.textColor = NSColor.secondaryLabelColor; l.lineBreakMode = NSLineBreakByTruncatingTail; l.toolTip = text; dm_ui_control(l);
    [l setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationHorizontal];
    return l;
}

// Create the panel, the content view and the fixed layout once (header, safe-mode line, toolbar, scrolled rows, details,
// bottom buttons); refresh fills the rows afterwards
- (void)makePanel {
    _panel = [[DmCheatsNSPanel alloc] initWithContentRect:NSMakeRect(0, 0, 480, 560)
                                                styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskResizable
                                                        | NSWindowStyleMaskUtilityWindow
                                                  backing:NSBackingStoreBuffered defer:NO];
    _panel.title = @"Cheats";
    _panel.releasedWhenClosed = NO;         // the close button only hides (windowShouldClose)
    _panel.floatingPanel = YES;             // above the game window
    _panel.becomesKeyOnlyIfNeeded = YES;    // a checkbox click never takes the key window: the game keeps keyboard and controllers
    _panel.collectionBehavior = NSWindowCollectionBehaviorFullScreenAuxiliary;   // shows over the fullscreen game too
    _panel.frameAutosaveName = @"DmCheatsPanel";   // place and size remembered (set after the frame is read back: makePanel's end)
    _panel.minSize = NSMakeSize(360, 260);
    _panel.delegate = self;
    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    [nc addObserver:self selector:@selector(appResignedActive:) name:NSApplicationDidResignActiveNotification object:NSApp];
    [nc addObserver:self selector:@selector(appBecameActive:) name:NSApplicationDidBecomeActiveNotification object:NSApp];
    DmCheatsDropView *content = [[DmCheatsDropView alloc] initWithFrame:NSMakeRect(0, 0, 480, 560)];
    [content registerForDraggedTypes:@[NSPasteboardTypeFileURL]];
    _panel.contentView = content;

    _header = [NSTextField labelWithString:@""];
    _header.translatesAutoresizingMaskIntoConstraints = NO;
    _header.lineBreakMode = NSLineBreakByTruncatingTail; dm_ui_control(_header);
    [_header setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationHorizontal];
    NSTextField *safeText = panel_note(@"Last run ended unexpectedly with cheats on: all are off.");
    safeText.textColor = NSColor.systemOrangeColor;
    _safeRow = panel_hrow(@[safeText, panel_button(@"Restore", self, @selector(restoreSafe:), NSControlSizeRegular)]);
    _master = [NSButton checkboxWithTitle:@"Cheats On" target:self action:@selector(toggleMaster:)]; dm_ui_control(_master);
    _selectAll = panel_button(@"Select All", self, @selector(selectAllCheats:), NSControlSizeRegular);
    _deselectAll = panel_button(@"Deselect All", self, @selector(deselectAllCheats:), NSControlSizeRegular);
    _search = [NSSearchField new];
    _search.placeholderString = @"Search"; dm_ui_control(_search);
    _search.delegate = self;
    _search.sendsSearchStringImmediately = YES;
    [_search setContentHuggingPriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationHorizontal];
    NSStackView *tools = panel_hrow(@[_master, _selectAll, _deselectAll, _search]);

    _scroll = [[NSScrollView alloc] initWithFrame:NSZeroRect];
    _scroll.hasVerticalScroller = YES; _scroll.autohidesScrollers = YES;
    _scroll.translatesAutoresizingMaskIntoConstraints = NO;
    _doc = [[DmCheatsDocView alloc] initWithFrame:NSZeroRect];
    _doc.translatesAutoresizingMaskIntoConstraints = NO;
    _scroll.documentView = _doc;
    _stack = [[NSStackView alloc] initWithFrame:NSZeroRect];
    _stack.orientation = NSUserInterfaceLayoutOrientationVertical;
    _stack.alignment = NSLayoutAttributeLeading;
    _stack.spacing = 4;
    _stack.edgeInsets = NSEdgeInsetsMake(8, 8, 8, 8);
    _stack.translatesAutoresizingMaskIntoConstraints = NO;
    [_doc addSubview:_stack];
    [NSLayoutConstraint activateConstraints:@[
        [_stack.topAnchor constraintEqualToAnchor:_doc.topAnchor],
        [_stack.leadingAnchor constraintEqualToAnchor:_doc.leadingAnchor],
        [_stack.trailingAnchor constraintEqualToAnchor:_doc.trailingAnchor],
        [_doc.leadingAnchor constraintEqualToAnchor:_scroll.contentView.leadingAnchor],
        [_doc.widthAnchor constraintEqualToAnchor:_scroll.contentView.widthAnchor],     // no horizontal scrolling
        [_doc.topAnchor constraintEqualToAnchor:_scroll.contentView.topAnchor],
        [_doc.bottomAnchor constraintEqualToAnchor:_stack.bottomAnchor],
    ]];

    _details = [NSTextField wrappingLabelWithString:@""];
    _details.translatesAutoresizingMaskIntoConstraints = NO;
    _details.selectable = NO;   // a selectable label would make the panel key on a click and keep the keyboard from the game
    _details.font = [NSFont monospacedSystemFontOfSize:NSFont.smallSystemFontSize weight:NSFontWeightRegular];
    _details.maximumNumberOfLines = 8;
    [_details setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationHorizontal];
    _detailsFor = -2;

    _openFolder = panel_button(@"Open Folder", self, @selector(openFolder:), NSControlSizeRegular);
    NSStackView *bottom = panel_hrow(@[panel_button(@"Reload", self, @selector(reload:), NSControlSizeRegular), _openFolder,
                                       panel_button(@"Find Cheats…", self, @selector(findCheats:), NSControlSizeRegular), panel_button(@"Report", self, @selector(showReport:), NSControlSizeRegular)]);
    // the header, the safe-mode line and the toolbar in one column: a stack view detaches a hidden view, so the safe-mode
    // line takes no room while it is hidden
    NSStackView *top = [NSStackView stackViewWithViews:@[_header, _safeRow, tools]];
    top.orientation = NSUserInterfaceLayoutOrientationVertical; top.alignment = NSLayoutAttributeLeading; top.spacing = 6;
    top.translatesAutoresizingMaskIntoConstraints = NO;
    for (NSView *v in @[top, _scroll, _details, bottom]) [content addSubview:v];
    [NSLayoutConstraint activateConstraints:@[
        [top.topAnchor constraintEqualToAnchor:content.topAnchor constant:10],
        [top.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:8],
        [top.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-8],
        [_header.trailingAnchor constraintEqualToAnchor:top.trailingAnchor],
        [tools.trailingAnchor constraintEqualToAnchor:top.trailingAnchor],
        [_scroll.topAnchor constraintEqualToAnchor:top.bottomAnchor constant:8],
        [_scroll.leadingAnchor constraintEqualToAnchor:content.leadingAnchor],
        [_scroll.trailingAnchor constraintEqualToAnchor:content.trailingAnchor],
        [_scroll.bottomAnchor constraintEqualToAnchor:_details.topAnchor constant:-6],
        [_details.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:8],
        [_details.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-8],
        [_details.bottomAnchor constraintEqualToAnchor:bottom.topAnchor constant:-6],
        [bottom.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:8],
        [bottom.trailingAnchor constraintLessThanOrEqualToAnchor:content.trailingAnchor constant:-8],
        [bottom.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-8],
    ]];
    _checks = [NSMutableDictionary dictionary];
    _values = [NSMutableDictionary dictionary];
    _labels = [NSMutableDictionary dictionary];
    _rows_sig = @"";
    if (![_panel setFrameUsingName:@"DmCheatsPanel"] && g_win) {   // first use: beside the game window, not the screen's corner
        NSRect g = g_win.frame, f = _panel.frame;
        [_panel setFrameOrigin:NSMakePoint(NSMaxX(g) + 8, NSMaxY(g) - f.size.height)];
    }
}

// The panel became key: keep it only while one of its fields is being edited (a click elsewhere, Full Keyboard Access
// on a button, the search field's clear button); otherwise the keyboard goes back to the game a main-queue turn later,
// once the click has settled the first responder
- (void)windowDidBecomeKey:(NSNotification *)n {
    (void)n;
    dispatch_async(dispatch_get_main_queue(), ^{ if (![self editing]) [self giveKeyBack]; });
}

// Is the search field or a value field being edited (its field editor is the panel's first responder)?
- (BOOL)editing {
    if (_search.currentEditor) return YES;
    for (NSTextField *v in _values.allValues) if (v.currentEditor) return YES;
    return NO;
}

// Give the keyboard back to the game: after typing in the search or a value field (Return, Escape, the end of editing)
- (void)giveKeyBack {
    if (g_win && _panel.isKeyWindow) [g_win makeKeyWindow];
}

// ---- the actions ----

// Open Folder: create the cheats folder when missing, reveal it in Finder
- (void)openFolder:(NSButton *)b { (void)b; cheats_open_folder(); }
// Reload: re-read the file in place (edits during play need no re-launch)
- (void)reload:(NSButton *)b { (void)b; dm_cheats_reload(); [self refresh]; }
// Cheats On: the master switch (off stops every cheat without touching the toggles)
- (void)toggleMaster:(NSButton *)b { (void)b; dm_cheats_master_set(!dm_cheats_master()); [self refresh]; }
// Restore (safe mode): the saved toggles and the masters come back
- (void)restoreSafe:(NSButton *)b { (void)b; dm_cheats_safe_restore(); [self refresh]; }
// Report: the load report in the details line
- (void)showReport:(NSButton *)b { (void)b; _detailsFor = -1; [self fillDetails]; }

// Select All / Deselect All: flip every plain cheat (kind 0) that is not already in the wanted state, then one refresh.
// The loop over dm_cheat_toggle instead of a bulk call keeps the C API small; each toggle rewrites <build ID>.enabled once
// (a few tiny writes), and a pass between two toggles sees a mix for one frame, which is harmless. Masters, disabled
// cheats, labels and "set" cheats (Select All must not fire them) are never touched, nor the off half of a pair
// (hle_cheats.c switches it with its on half)
- (void)setPlainCheatsOn:(BOOL)on {
    for (int i = 0, n = dm_cheats_ncheats(); i < n; i++) {
        if (dm_cheat_kind_at(i) != 0 || (dm_cheat_flags_at(i) & (DM_CHEAT_PAIR_OFF | DM_CHEAT_ONCE))) continue;
        if (!!dm_cheat_on_at(i) == on) continue;
        dm_cheat_toggle(i);
    }
    [self refresh];
}
// The two buttons behind setPlainCheatsOn:
- (void)selectAllCheats:(NSButton *)b   { (void)b; [self setPlainCheatsOn:YES]; }
- (void)deselectAllCheats:(NSButton *)b { (void)b; [self setPlainCheatsOn:NO]; }

// A checkbox click (or an Apply button: a "set" cheat runs one pass and turns itself off): flip the cheat (hle_cheats.c
// also rewrites <build ID>.enabled), then refresh — the state comes back from the model
- (void)cheatClicked:(NSButton *)b {
    int i = (int)b.tag;
    BOOL apply = i >= 0 && i < dm_cheats_ncheats() && (dm_cheat_flags_at(i) & DM_CHEAT_ONCE);
    if (apply && dm_cheat_on_at(i)) return;   // Apply only applies: one already waiting for its pass is not cancelled
    if (i >= 0 && i < dm_cheats_ncheats()) dm_cheat_toggle(i);
    if (_detailsFor == i) [self fillDetails];
    [self refresh];
}

// ⓘ: show the cheat's details below the rows (its dry run now, its note)
- (void)infoClicked:(NSButton *)b { _detailsFor = (int)b.tag; [self fillDetails]; }

// A field's edit ended. A value field (still the row's own: a rebuild ends edits without applying them) sets its value;
// a refused one beeps and shows the current value again. The keyboard goes back to the game only for Return (or the
// search field's Escape), not when the player moved on to another field of the panel (Tab, a click)
- (void)controlTextDidEndEditing:(NSNotification *)n {
    NSTextField *f = n.object;
    NSInteger how = [n.userInfo[@"NSTextMovement"] integerValue];
    BOOL done = how == NSTextMovementReturn || how == NSTextMovementCancel;
    if (f != (id)_search && !_rebuilding && _values[@(f.tag)] == f) {
        int i = (int)f.tag;
        if (dm_cheat_value_set(i, f.stringValue.UTF8String)) {
            NSBeep();
            char v[64]; if (dm_cheat_value_get(i, v, sizeof v)) f.stringValue = @(v);
        }
        if (_detailsFor == i) [self fillDetails];
    }
    if (done) [self giveKeyBack];
}

// The search text changed: the rows are filtered again (the signature includes it, so refresh rebuilds)
- (void)controlTextDidChange:(NSNotification *)n { if (n.object == _search) [self refresh]; }

// Escape: in a value field it abandons the typed text (the current value comes back, nothing is applied); in the search
// field it clears the search as usual. Either way the keyboard goes back to the game (Return ends editing,
// controlTextDidEndEditing)
- (BOOL)control:(NSControl *)c textView:(NSTextView *)tv doCommandBySelector:(SEL)sel {
    (void)tv;
    if (sel != @selector(cancelOperation:)) return NO;
    if (c == (id)_search) { dispatch_async(dispatch_get_main_queue(), ^{ [self giveKeyBack]; }); return NO; }
    NSTextField *f = (NSTextField *)c;
    [f abortEditing];
    char v[64]; if (dm_cheat_value_get((int)f.tag, v, sizeof v)) f.stringValue = @(v);
    [self giveKeyBack];
    return YES;
}

// ---- Find Cheats… and the import ----

// The cheat files of this game the usual places hold, this build's own first:
//   - Ryujinx: mods/contents/<title ID>/cheats/ and its mods' own cheats folders (mods/contents/<title ID>/<mod>/cheats/);
//   - the yuzu family: load/<title ID>/<mod>/cheats/;
//   - the Atmosphère tree of a mounted local volume (an SD card); network volumes are not listed (a stall even off the main thread).
// Only the .txt files named after a build ID count (not Ryujinx's enabled.txt); each folder is read once whatever case
// the path came in. build: this build's ID (read from the engine on the main thread by the caller). Runs on a background
// queue (findCheats:): it touches only the file system and Foundation, never AppKit or the cheats engine
static NSArray<NSURL *> *found_cheat_files(NSString *build) {
    NSString *tid = [NSString stringWithFormat:@"%016llX", (unsigned long long)DM_GAME_PROGRAM_ID];
    NSString *as = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support"];
    NSMutableArray<NSString *> *dirs = [NSMutableArray array];
    NSFileManager *fm = NSFileManager.defaultManager;
    for (NSString *t in @[tid.lowercaseString, tid]) {
        NSString *mods = [as stringByAppendingFormat:@"/Ryujinx/mods/contents/%@", t];
        [dirs addObject:[mods stringByAppendingString:@"/cheats"]];
        for (NSString *m in [fm contentsOfDirectoryAtPath:mods error:nil] ?: @[]) [dirs addObject:[mods stringByAppendingFormat:@"/%@/cheats", m]];
    }
    for (NSString *emu in @[@"yuzu", @"citron", @"eden", @"sudachi", @"suyu"]) {
        NSString *load = [as stringByAppendingFormat:@"/%@/load/%@", emu, tid];
        for (NSString *m in [fm contentsOfDirectoryAtPath:load error:nil] ?: @[]) [dirs addObject:[load stringByAppendingFormat:@"/%@/cheats", m]];
    }
    for (NSURL *vol in [fm mountedVolumeURLsIncludingResourceValuesForKeys:@[NSURLVolumeIsLocalKey] options:NSVolumeEnumerationSkipHiddenVolumes] ?: @[]) {
        NSNumber *local = nil; [vol getResourceValue:&local forKey:NSURLVolumeIsLocalKey error:nil];
        NSString *root = vol.path;   // nil for a volume without a file-system path: nothing to look in
        if (local.boolValue && root) [dirs addObject:[root stringByAppendingFormat:@"/atmosphere/contents/%@/cheats", tid]];
    }
    NSMutableArray<NSURL *> *mine = [NSMutableArray array], *rest = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    NSCharacterSet *nothex = [NSCharacterSet characterSetWithCharactersInString:@"0123456789abcdefABCDEF"].invertedSet;
    for (NSString *d in dirs) {
        NSString *real = [d stringByResolvingSymlinksInPath].lowercaseString;   // one folder however its path was spelled
        if ([seen containsObject:real]) continue;
        [seen addObject:real];
        for (NSString *f in [fm contentsOfDirectoryAtPath:d error:nil] ?: @[]) {
            if (f.length != 20 || ![f.lowercaseString hasSuffix:@".txt"] || [[f substringToIndex:16] rangeOfCharacterFromSet:nothex].location != NSNotFound) continue;
            NSURL *u = [NSURL fileURLWithPath:[d stringByAppendingPathComponent:f]];
            [([f.uppercaseString hasPrefix:build] ? mine : rest) addObject:u];
        }
    }
    [mine addObjectsFromArray:rest];
    return mine;
}

// Find Cheats…: a menu of the files found, under the button; picking one imports it. The folders are read on a background
// queue, since a sleeping external disk can take seconds to answer and the main thread would beachball the game window
// meanwhile; the button reads "Looking…" and is disabled until the scan ends, and _finding keeps a second click (or an
// action sent while disabled) from starting another scan. The menu is built and shown on the main queue, and only while
// the panel is still on screen (it hides when the app is deactivated): a menu popping up out of nowhere would be worse
- (void)findCheats:(NSButton *)b {
    if (_finding) return;
    _finding = YES;
    NSString *title = b.title;
    b.title = @"Looking…"; b.enabled = NO;
    NSString *build = engine_str(dm_cheats_build());   // the engine's state is read here, on the main thread, not by the scan
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSArray<NSURL *> *found = found_cheat_files(build);
        dispatch_async(dispatch_get_main_queue(), ^{
            self->_finding = NO;
            b.title = title; b.enabled = YES;
            if (b.window.visible) [self showFound:found under:b];
        });
    });
}
// The files a Find Cheats… scan found, as a menu under its button (main thread)
- (void)showFound:(NSArray<NSURL *> *)found under:(NSButton *)b {
    NSMenu *m = [NSMenu new];
    if (!found.count) [m addItemWithTitle:@"No cheat files of this game in Ryujinx, the yuzu family or an SD card" action:nil keyEquivalent:@""].enabled = NO;
    for (NSURL *u in found) {
        NSString *parent = u.URLByDeletingLastPathComponent.path.stringByAbbreviatingWithTildeInPath;
        NSMenuItem *it = [m addItemWithTitle:[NSString stringWithFormat:@"%@ — %@", u.lastPathComponent, parent] action:@selector(importFound:) keyEquivalent:@""];
        it.target = self; it.representedObject = u;
    }
    [m popUpMenuPositioningItem:nil atLocation:NSMakePoint(0, b.bounds.size.height) inView:b];
}
// A file picked in Find Cheats…: import it
- (void)importFound:(NSMenuItem *)it { if (it.representedObject) [self importFiles:@[it.representedObject]]; }

// A yes / no question as a modal alert, answered before returning (the import is the player's own action, so a modal
// question is fine; the keyboard goes back to the game after it): YES for the first button
- (BOOL)ask:(NSString *)text info:(NSString *)info yes:(NSString *)yes {
    NSAlert *a = [NSAlert new];
    a.messageText = text; a.informativeText = info ?: @"";
    [a addButtonWithTitle:yes]; [a addButtonWithTitle:@"Cancel"];
    BOOL r = [a runModal] == NSAlertFirstButtonReturn;
    [self giveKeyBack];
    return r;
}

// Copy cheat files into the cheats folder, then reload: a .cheats.toml (an anchored source) keeps its name; a .txt keeps a
// build ID name, and a file named otherwise (a Ryujinx list such as "all cheats.txt") becomes this build's after the
// player confirms it is for this build. A file already there is kept as <name>.bak (asked first). Returns whether
// something was imported
- (BOOL)importFiles:(NSArray<NSURL *> *)urls {
    const char *dirc = dm_cheats_dir_path();
    if (!dirc || !*dirc || strlen(dm_cheats_build()) != 16) { NSBeep(); return NO; }   // no folder, or no build ID to name a file by
    NSString *dir = engine_str(dirc), *build = engine_str(dm_cheats_build());
    NSString *tid = [NSString stringWithFormat:@"%016llX", (unsigned long long)DM_GAME_PROGRAM_ID];
    NSFileManager *fm = NSFileManager.defaultManager;
    [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    BOOL any = NO;
    for (NSURL *u in urls) {
        NSString *name = u.lastPathComponent, *dest;
        if ([name.lowercaseString hasSuffix:@".cheats.toml"]) dest = name;
        else if (![name.lowercaseString hasSuffix:@".txt"]) continue;
        else {
            NSString *stem = name.length >= 16 ? [name substringToIndex:16].uppercaseString : @"";
            BOOL hex = stem.length == 16 && [stem rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@"0123456789ABCDEF"].invertedSet].location == NSNotFound;
            if (hex && ![stem isEqualToString:tid]) dest = [stem stringByAppendingString:@".txt"];   // a title ID name says no build
            else {
                if (![self ask:[NSString stringWithFormat:@"Is “%@” for this version of the game?", name]
                          info:[NSString stringWithFormat:@"Its name does not say which build it is for. It will be used as the cheats of %@.", build_label(dm_cheats_build(), dm_cheats_version())]
                           yes:@"Use for This Build"]) continue;
                dest = [build stringByAppendingString:@".txt"];
            }
        }
        NSString *path = [dir stringByAppendingPathComponent:dest];
        if ([u.path.stringByStandardizingPath.lowercaseString isEqualToString:path.stringByStandardizingPath.lowercaseString]) continue;   // already the folder's own file
        if ([fm fileExistsAtPath:path]) {
            if (![self ask:[NSString stringWithFormat:@"Replace %@?", dest] info:[NSString stringWithFormat:@"The current one is kept as %@.bak (an older %@.bak is replaced).", dest, dest] yes:@"Replace"]) continue;
            NSString *bak = [path stringByAppendingString:@".bak"];
            [fm removeItemAtPath:bak error:nil];
            [fm moveItemAtPath:path toPath:bak error:nil];
        }
        NSError *e = nil;
        if ([fm copyItemAtURL:u toURL:[NSURL fileURLWithPath:path] error:&e]) any = YES;
        else LOG("[RED] cheats: cannot copy %s into the cheats folder: %s", u.path.UTF8String, e.localizedDescription.UTF8String);
    }
    if (any) { dm_cheats_reload(); _detailsFor = -1; [self refresh]; [self fillDetails]; }
    return any;
}

// ---- the rows ----

// A row of one cheat: its checkbox (or, for a "set" cheat, its name and an Apply button), its value field for an "ask"
// cheat, and ⓘ. The title truncates and is whole in the tooltip, so a long one never widens the panel
- (NSView *)cheatRow:(int)i {
    int kind = dm_cheat_kind_at(i), f = dm_cheat_flags_at(i);
    NSString *title = cheat_row_title(i), *tip = cheat_row_tip(i);
    NSMutableArray<NSView *> *views = [NSMutableArray array];
    NSButton *b;
    if (f & DM_CHEAT_ONCE) {
        NSTextField *l = [NSTextField labelWithString:title];
        l.lineBreakMode = NSLineBreakByTruncatingTail; l.toolTip = tip; dm_ui_control(l);
        _labels[@(i)] = l;
        [l setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationHorizontal];
        [views addObject:l];
        b = panel_button(@"Apply", self, @selector(cheatClicked:), NSControlSizeSmall);
    } else {
        b = [NSButton checkboxWithTitle:title target:self action:@selector(cheatClicked:)];
        ((NSButtonCell *)b.cell).lineBreakMode = NSLineBreakByTruncatingTail; dm_ui_control(b);
        [b setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationHorizontal];
        b.state = cheat_row_state(i);
    }
    b.tag = i; b.enabled = kind == 0; b.toolTip = tip;
    _checks[@(i)] = b;
    if (!(f & DM_CHEAT_ONCE)) [views addObject:b];
    if (f & DM_CHEAT_ASK) {
        NSTextField *v = [NSTextField textFieldWithString:@""];
        char cur[64]; if (dm_cheat_value_get(i, cur, sizeof cur)) v.stringValue = @(cur);
        v.placeholderString = @(dm_cheat_value_bounds(i));
        v.toolTip = [NSString stringWithFormat:@"Value (%s, %s)", dm_cheat_type_at(i), dm_cheat_value_bounds(i)];
        v.tag = i; v.delegate = self; v.controlSize = NSControlSizeSmall; dm_ui_control(v);
        [v.widthAnchor constraintEqualToConstant:90].active = YES;
        _values[@(i)] = v;
        [views addObject:v];
    }
    if (f & DM_CHEAT_ONCE) [views addObject:b];
    NSImage *icon = [NSImage imageWithSystemSymbolName:@"info.circle" accessibilityDescription:@"Details"];   // nil only if the symbol is gone
    NSButton *info = icon ? [NSButton buttonWithImage:icon target:self action:@selector(infoClicked:)] : [NSButton buttonWithTitle:@"i" target:self action:@selector(infoClicked:)];
    info.bordered = NO; info.tag = i; info.toolTip = @"Show what it writes now, and its note";
    [views addObject:info];
    return panel_hrow(views);
}

// A section header: the section's name in bold
- (NSView *)sectionRow:(const char *)name {
    NSTextField *l = [NSTextField labelWithString:engine_str(name)];
    l.font = dm_ui_heading(NSFont.systemFontSize);
    return l;
}

// Does entry i pass the search text (its name or its section contains it, any case)?
- (BOOL)matches:(int)i {
    NSString *q = _search.stringValue;
    if (!q.length) return YES;
    return [cheat_display_name(i) rangeOfString:q options:NSCaseInsensitiveSearch].location != NSNotFound
        || [engine_str(dm_cheat_section_at(i)) rangeOfString:q options:NSCaseInsensitiveSearch].location != NSNotFound;
}

// What the rows on screen were built from: the signature rebuilt on every refresh, the rows rebuilt when it differs (the
// list, the flags that choose a row's controls, the search text). States and titles are not in it: they change per cheat
// and the update path carries them in place
- (NSString *)rowsSig {
    NSMutableString *s = [NSMutableString stringWithFormat:@"%d/%d/%@/", dm_cheats_ncheats(), dm_cheats_found(), _search.stringValue];
    for (int i = 0, n = dm_cheats_ncheats(); i < n; i++) [s appendFormat:@"%@:%d|", engine_str(dm_cheat_name_at(i)), dm_cheat_flags_at(i)];
    for (int i = 0, n = dm_cheats_nothers(); i < n; i++) [s appendFormat:@"%@:%@|", engine_str(dm_cheats_other(i)), engine_str(dm_cheats_other_version(i))];
    for (int i = 0, n = dm_cheats_nskipped(); i < n; i++) [s appendFormat:@"%@|", engine_str(dm_cheats_skipped_name(i))];
    for (int i = 0, n = dm_cheats_nsources(); i < n; i++) [s appendFormat:@"%@|", engine_str(dm_cheats_source(i))];
    return s;
}

// Rebuild all rows (a reload, a first fill, a new search), keeping the scroll position as far as possible
- (void)rebuildRows {
    NSClipView *clip = _scroll.contentView;
    CGFloat keepY = clip.bounds.origin.y;
    _rebuilding = YES;   // an edit in progress ends now without being applied (its row may be another cheat after a reload)
    for (NSTextField *v in _values.allValues) if (v.currentEditor) [v abortEditing];
    for (NSView *v in [_stack.arrangedSubviews copy]) [v removeFromSuperview];
    _rebuilding = NO;
    [_checks removeAllObjects]; [_values removeAllObjects]; [_labels removeAllObjects];
    const char *sec = "";
    for (int i = 0, n = dm_cheats_ncheats(); i < n; i++) {
        if (!cheat_has_row(i) || ![self matches:i]) continue;
        const char *s = dm_cheat_section_at(i);
        if (strcmp(s, sec)) { sec = s; if (*s) [_stack addArrangedSubview:[self sectionRow:s]]; }
        if (dm_cheat_kind_at(i) == 3) [_stack addArrangedSubview:panel_note(cheat_display_name(i))];   // a label: credits and the like
        else [_stack addArrangedSubview:[self cheatRow:i]];
    }
    for (int i = 0, n = dm_cheats_nskipped(); i < n; i++)
        [_stack addArrangedSubview:panel_note([NSString stringWithFormat:@"Left out of this build: %@ — %@", engine_str(dm_cheats_skipped_name(i)), engine_str(dm_cheats_skipped_why(i))])];
    for (int i = 0, n = dm_cheats_nothers(); i < n; i++)
        [_stack addArrangedSubview:panel_note([NSString stringWithFormat:@"Cheats for %@: another version of the game, its addresses do not fit this one",
                                                build_label(dm_cheats_other(i), dm_cheats_other_version(i))])];
    if (!dm_cheats_found())
        for (int i = 0, n = dm_cheats_nsources(); i < n; i++) {
            NSButton *copy = panel_button(@"Copy Command", self, @selector(copyCompile:), NSControlSizeSmall); copy.tag = i;
            [_stack addArrangedSubview:panel_hrow(@[panel_note([NSString stringWithFormat:@"%@: anchored cheats, not compiled for this build yet", engine_str(dm_cheats_source(i))]), copy])];
        }
    _rows_sig = [self rowsSig];
    if (keepY <= 0) return;   // at the top already: the new rows start at the top too
    __weak DmCheatsPanel *wself = self;   // one main-queue tick later: the panel may be hidden by then
    dispatch_async(dispatch_get_main_queue(), ^{
        DmCheatsPanel *s = wself;
        if (!s || !s->_panel || !s->_panel.isVisible) return;
        NSClipView *c = s->_scroll.contentView;
        CGFloat max = fmax(0, s->_doc.frame.size.height - c.bounds.size.height);
        [c setBoundsOrigin:NSMakePoint(0, fmin(keepY, max))];
    });
}

// Copy Command: the command that compiles an anchored source for this build (scripts/cheat_anchor.py, run from the
// nxnative repository's folder; the build's ExeFS/main is the one the NSP script extracted), paths quoted for the shell
- (void)copyCompile:(NSButton *)b {
    NSString *dir = engine_str(dm_cheats_dir_path());
    NSString *cmd = [NSString stringWithFormat:@"python3 scripts/cheat_anchor.py compile %@ --nso '<the ExeFS/main of build %@>' -o %@",
                     shell_quote([dir stringByAppendingPathComponent:engine_str(dm_cheats_source((int)b.tag))]), engine_str(dm_cheats_build()), shell_quote(dir)];
    [NSPasteboard.generalPasteboard clearContents];
    [NSPasteboard.generalPasteboard setString:cmd forType:NSPasteboardTypeString];
    _detailsFor = -2;   // the timer leaves this text alone
    _details.stringValue = [@"Copied (run it in the nxnative folder): " stringByAppendingString:cmd];
}

// Update the rows in place (a click, a timer tick, a menu toggle): each control's state, enabled flag and title; a value
// field the player is editing is left alone
- (void)updateRows {
    [_checks enumerateKeysAndObjectsUsingBlock:^(NSNumber *k, NSButton *b, BOOL *stop) {
        (void)stop; int i = k.intValue;
        BOOL once = (dm_cheat_flags_at(i) & DM_CHEAT_ONCE) != 0;
        b.enabled = dm_cheat_kind_at(i) == 0 && (!once || (dm_cheats_master() && !dm_cheat_on_at(i)));   // Apply: not while one waits
        if (once) {
            NSTextField *l = self->_labels[k];
            NSString *full = cheat_row_title(i);
            if (l && ![l.stringValue isEqualToString:full]) { l.stringValue = full; l.toolTip = cheat_row_tip(i); }
        } else {
            b.state = cheat_row_state(i);
            NSString *full = cheat_row_title(i);
            if (![b.title isEqualToString:full]) { b.title = full; b.toolTip = cheat_row_tip(i); }
        }
    }];
    [_values enumerateKeysAndObjectsUsingBlock:^(NSNumber *k, NSTextField *v, BOOL *stop) {
        (void)stop;
        if (v.currentEditor) return;
        char cur[64]; if (dm_cheat_value_get(k.intValue, cur, sizeof cur) && ![v.stringValue isEqualToString:@(cur)]) v.stringValue = @(cur);
    }];
}

// The details line: the shown cheat's dry run and note, or the load report
- (void)fillDetails {
    if (_detailsFor == -1) { _details.stringValue = engine_str(dm_cheats_report()); return; }
    if (_detailsFor < 0 || _detailsFor >= dm_cheats_ncheats()) { _details.stringValue = @""; return; }
    char pv[1024]; dm_cheat_preview(_detailsFor, pv, sizeof pv);
    NSMutableString *t = [NSMutableString stringWithFormat:@"%@\n%@", cheat_display_name(_detailsFor), engine_str(pv)];
    const char *note = dm_cheat_note_at(_detailsFor);
    if (note && *note) [t appendString:engine_str(note)];
    _details.stringValue = [t stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
}

// The Select All / Deselect All buttons' enable state: Select All while some switchable plain cheat is off, Deselect All
// while one is on (the same cheats setPlainCheatsOn: flips); both off while Cheats On is off
- (void)updateSelectButtons {
    BOOL someOff = NO, someOn = NO;
    for (int i = 0, n = dm_cheats_ncheats(); i < n; i++) {
        if (dm_cheat_kind_at(i) != 0 || (dm_cheat_flags_at(i) & (DM_CHEAT_PAIR_OFF | DM_CHEAT_ONCE))) continue;
        if (dm_cheat_on_at(i)) someOn = YES; else someOff = YES;
        if (someOn && someOff) break;
    }
    _selectAll.enabled = someOff && dm_cheats_master();
    _deselectAll.enabled = someOn && dm_cheats_master();
}

// The header's one line (the folder missing, the counts and the build's version, or no file of this build) and the
// master switch and safe-mode controls
- (void)fillHeader {
    const char *dir = dm_cheats_dir_path();
    int n = 0, on = 0, masters = 0;   // switchable cheats and those on; master codes are counted apart (always on)
    for (int i = 0, c = dm_cheats_ncheats(); i < c; i++) {
        int kind = dm_cheat_kind_at(i);
        if (!cheat_has_row(i) || kind == 3) continue;
        if (kind == 1) { masters++; continue; }
        n++; on += kind == 0 && dm_cheat_on_at(i);
    }
    NSString *build = build_label(dm_cheats_build(), dm_cheats_version());
    if (!dir || !*dir) _header.stringValue = @"Cheats are off: no cheats folder (DM_CHEATS or DM_ROOT is not set)";
    else if (dm_cheats_found()) _header.stringValue = [NSString stringWithFormat:@"%@: %d cheats, %d on%@", build, n, on,
                                                        masters ? [NSString stringWithFormat:@", %d master", masters] : @""];
    else _header.stringValue = [NSString stringWithFormat:@"No cheats for %@", build];
    _header.toolTip = engine_str(dm_cheats_report());
    _master.state = dm_cheats_master() ? NSControlStateValueOn : NSControlStateValueOff;
    _safeRow.hidden = !dm_cheats_safe();
}

// The one refresh: the header and the buttons always, the rows rebuilt when what they show changed, only updated when it
// did not. Nothing happens while the panel is not on screen — it fills itself in show
- (void)refresh {
    if (!_panel || !_panel.isVisible) return;
    [self fillHeader];
    [self updateSelectButtons];
    _openFolder.enabled = ({ const char *d = dm_cheats_dir_path(); d && *d; });
    if (![_rows_sig isEqualToString:[self rowsSig]]) [self rebuildRows];
    else [self updateRows];
}

// Arm the ~1 s refresh unless it is already running: called by show and by the app's return to the foreground
- (void)startTimer {
    if (_refreshTimer.isValid) return;
    _refreshTimer = [NSTimer scheduledTimerWithTimeInterval:1.0 target:self selector:@selector(tick) userInfo:nil repeats:YES];
}

// One timer tick: refresh the rows (and the details of a shown cheat, whose dry run changes with the game), and stop for a
// panel that is no longer on screen
- (void)tick {
    if (!_panel.isVisible) { [_refreshTimer invalidate]; _refreshTimer = nil; return; }
    [self refresh];
    if (_detailsFor >= 0) [self fillDetails];
}

// The app was deactivated: the utility panel goes off screen with it, so the refresh timer stops until the app comes back
- (void)appResignedActive:(NSNotification *)n {
    (void)n;
    _upOnDeactivate = _panel.isVisible;
    [_refreshTimer invalidate];
    _refreshTimer = nil;
}

// The app is active again: AppKit brings back a panel that was up, so the timer is armed a main-queue turn later
- (void)appBecameActive:(NSNotification *)n {
    (void)n;
    dispatch_async(dispatch_get_main_queue(), ^{ if (_upOnDeactivate) [self startTimer]; });
}

// Shown: order the panel front (created first if needed) — orderFront, not makeKeyAndOrderFront, so the game window stays
// key. While the panel is on screen a ~1 s timer refreshes it
- (void)show {
    if (!_panel) [self makePanel];
    [_panel orderFront:self];
    [self refresh];
    [self startTimer];
}

// The close button: hide instead of close (the panel object and its autosaved frame stay), and stop the refresh timer
- (BOOL)windowShouldClose:(NSWindow *)w {
    if (w != _panel) return YES;
    [_refreshTimer invalidate];
    _refreshTimer = nil;
    for (NSTextField *v in _values.allValues) if (v.currentEditor) [v abortEditing];   // an unfinished value is abandoned
    [self giveKeyBack];   // while the panel is still key
    [_panel orderOut:nil];
    return NO;
}
@end

void dm_fs_memory_pressure(int level) __attribute__((weak));
__attribute__((weak)) void dm_fs_memory_pressure(int level) { (void)level; }

void front_run(void (*guest)(void)) {
    dm_ioreport_start();
    atexit(dm_ioreport_stop);
    // A game: tell macOS its work is latency-critical, so the system does not trade its frame time for power while the frame rate is capped
    static id activity; activity = [[NSProcessInfo processInfo] beginActivityWithOptions:NSActivityUserInitiated | NSActivityLatencyCritical reason:@"game"];
    (void)activity;
    // Global lock-free thermal level (hle_os.c / dm_spin.h): initialize at startup and keep synced on thermal state changes.
    dm_thermal_set((int)NSProcessInfo.processInfo.thermalState);
    [NSNotificationCenter.defaultCenter addObserverForName:NSProcessInfoThermalStateDidChangeNotification object:nil queue:nil usingBlock:^(NSNotification *n) {
        (void)n; dm_thermal_set((int)NSProcessInfo.processInfo.thermalState);
    }];
    // The system's memory pressure (memory_pressure -S -l warn simulates it), with a window or without: dm_gfx_pressure (hle_nvn.c) logs the footprint and the system's free memory and gives back idle memory (DM_MEMORY_TRIM=0: logged only)
    static dispatch_source_t mp;
    mp = dispatch_source_create(DISPATCH_SOURCE_TYPE_MEMORYPRESSURE, 0, DISPATCH_MEMORYPRESSURE_NORMAL | DISPATCH_MEMORYPRESSURE_WARN | DISPATCH_MEMORYPRESSURE_CRITICAL, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
    dispatch_source_set_event_handler(mp, ^{
        unsigned long d = dispatch_source_get_data(mp);
        int level = d & DISPATCH_MEMORYPRESSURE_CRITICAL ? 2 : d & DISPATCH_MEMORYPRESSURE_WARN ? 1 : 0;
        dm_gov_note_os_memory_pressure(level);
        dm_gfx_pressure(level);
        if (level >= 1 && dm_fs_memory_pressure) dm_fs_memory_pressure(level);
    });
    dispatch_resume(mp);
    const char *sh_env = getenv("DM_STREAM_HEADLESS");
    int stream_headless = dm_stream_active() && !(sh_env && !strcmp(sh_env, "0"));
    if (!getenv("DM_WINDOW") || stream_headless) {   // no window: the role a focused app has, which a process started from a shell lacks (front_role.h; audio underruns without it)
        if (stream_headless) {
            @autoreleasepool {
                [NSApplication sharedApplication];
                [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
                [NSApp finishLaunching];
            }
        }
        kern_return_t kr; int fg = front_foreground_role(getenv("DM_FOREGROUND_ROLE"), &kr);
        if (fg > 0) LOG("front end: no window%s; the foreground-application task role, as a focused app has (DM_FOREGROUND_ROLE=0 keeps the shell's)", stream_headless ? " (Beam Stream headless)" : "");
        else if (fg < 0) LOG("front end: no window; the foreground-application task role was refused (%d): the game's threads run at the default priority", kr);
        else LOG("front end: no window; the shell's task role kept (DM_FOREGROUND_ROLE=0)");
        if (stream_headless) {
            static guest_arg ga; ga.fn = guest;
            pthread_attr_t a; pthread_attr_init(&a); pthread_attr_setstacksize(&a, 64u << 20);
            pthread_t th;
            int rc = pthread_create(&th, &a, guest_tramp, &ga);
            pthread_attr_destroy(&a);
            if (rc) die("pthread_create guest");
            CFRunLoopRun();
            dm_ioreport_stop();
            return;
        }
        guest();
        dm_ioreport_stop();
        return;
    }
    @autoreleasepool {
        dm_ui_font_register(NULL);   // the UI font the launcher hands over (DM_UI_FONT, ui_font.h), for the prompts, the progress screen and the Cheats window
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
        NSRect r = NSMakeRect(0, 0, 1280, 720);
        NSWindow *win = [[NSWindow alloc] initWithContentRect:r
                                                    styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskResizable
                                                      backing:NSBackingStoreBuffered defer:NO];
        win.title = @(DM_GAME_NAME);   // the game profile's name (game name label)
        // Fullscreen: without FullScreenPrimary the green button only zooms the window. The present path already scales
        // the game picture to fit the drawable with black bars around it, so fullscreen keeps the game's aspect ratio.
        win.collectionBehavior = NSWindowCollectionBehaviorFullScreenPrimary;
        win.acceptsMouseMovedEvents = YES;
        NSView *v = win.contentView = [[DmGameView alloc] initWithFrame:r];
        v.wantsLayer = YES;
        g_layer = [CAMetalLayer layer];
        g_layer.device = MTLCreateSystemDefaultDevice();
        int autoHdr = parse_auto_hdr(getenv("DM_AUTO_HDR"));
        const char *s8 = getenv("DM_SDR_8BIT"); BOOL sdr8 = s8 && atoi(s8) != 0;
        if (autoHdr) {
            g_layer.pixelFormat = MTLPixelFormatRGBA16Float;
            g_layer.wantsExtendedDynamicRangeContent = YES;
            CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceExtendedLinearDisplayP3);
            if (cs) { g_layer.colorspace = cs; CGColorSpaceRelease(cs); }
            LOG("front end: Auto-HDR & Display P3 on (RGBA16Float, ExtendedLinearDisplayP3, DM_AUTO_HDR=%d (%s))",
                autoHdr, autoHdr == 2 ? "Neural" : "Curve");
        } else if (sdr8) {
            g_layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
            LOG("front end: 8-bit sRGB SDR (BGRA8Unorm, DM_SDR_8BIT=1)");
        } else {
            g_layer.pixelFormat = MTLPixelFormatBGR10A2Unorm;
            CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceDisplayP3);
            if (cs) { g_layer.colorspace = cs; CGColorSpaceRelease(cs); }
            LOG("front end: 10-bit Display P3 SDR on (BGR10A2Unorm, DisplayP3)");
        }
        g_layer.contentsScale = win.backingScaleFactor;
        { const char *dc = getenv("DM_DRAWABLE_COUNT"); int n = front_drawable_count(g_layer, dc);   // front_drawable.h: unset keeps Metal's 3
          if (n > 0) LOG("front end: %d drawables (DM_DRAWABLE_COUNT)", n); else if (n < 0) LOG("[RED] front end: DM_DRAWABLE_COUNT=%s is not 2 or 3: Metal's 3 drawables", dc); }
        // Apple's HUD over the game (frame rate, frame and GPU time, memory): front_hud_env turns it on before the first device. The layer's developerHUDProperties
        // stay unset: mode=default forces this layer's HUD on, so the Metal HUD menu's Hide HUD left it on screen
        if (getenv("DM_METAL_HUD") && atoi(getenv("DM_METAL_HUD"))) LOG("front end: Metal performance HUD on (DM_METAL_HUD)");
        v.layer = g_layer; [(DmGameView *)v fitDrawable];
        [win center];
        [win makeKeyAndOrderFront:nil];
        screen_refresh(win.screen ?: NSScreen.mainScreen);
        g_win = win;
        [NSApp activateIgnoringOtherApps:YES];
        // A host another process starts (scripts/regress.py) is not activated (its focus state stays 2), so its window opened wherever it landed in the window order, and behind
        // another app's window macOS fires its display link about once a second: Breath of the Wild stepped up to 3 vsyncs at boot and never came back (20 fps runs).
        // DM_WINDOW_TOP=1 orders it in front without activation and keeps it above other apps' windows; the log names every change of the window's visibility either way
        if (getenv("DM_WINDOW_TOP") && atoi(getenv("DM_WINDOW_TOP"))) { win.level = NSFloatingWindowLevel; [win orderFrontRegardless]; LOG("front end: window kept in front (DM_WINDOW_TOP)"); }
        [[NSNotificationCenter defaultCenter] addObserverForName:NSWindowDidChangeOcclusionStateNotification object:win queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) {
            (void)n; static int vis = -1; int v = (win.occlusionState & NSWindowOcclusionStateVisible) != 0; if (v == vis) return; vis = v; g_win_covered = !v;
            extern void dm_gfx_window_occluded(int on) __attribute__((weak));
            if (dm_gfx_window_occluded) dm_gfx_window_occluded(!v);
            else if (dm_gov_note_lifecycle_pause) dm_gov_note_lifecycle_pause(!v);
            if (v) LOG("front end: window visible"); else LOG("front end: window covered (its display link fires about once a second: frame times measure nothing)"); }];
        // Main menu: AppKit runs ⌘ shortcuts only through menu items, so ⌘Q quits and ⌃⌘F toggles fullscreen from here (AppKit shows the item as Globe-F and keeps ⌃⌘F as a hidden twin)
        NSMenu *bar = [NSMenu new], *app = [NSMenu new], *wm = [[NSMenu alloc] initWithTitle:@"Window"];
        [[bar addItemWithTitle:@"" action:nil keyEquivalent:@""] setSubmenu:app];
        [app addItemWithTitle:@"Game Menu…" action:@selector(gameMenu:) keyEquivalent:@","].target = g_game_menu_target = [DmGameMenuTarget new];   // ⌘,: the in-game menu (gm_toggle)
        [app addItem:NSMenuItem.separatorItem];
        [app addItemWithTitle:@"Take Screenshot" action:@selector(takeScreenshot:) keyEquivalent:@"S"].target = g_capture_target = [DmCaptureTarget new];   // ⇧⌘S (the capital S adds Shift)
        NSMenuItem *clipItem = [app addItemWithTitle:@"Save Last 30 Seconds" action:@selector(saveClip:) keyEquivalent:@"s"];
        clipItem.keyEquivalentModifierMask = NSEventModifierFlagOption | NSEventModifierFlagShift | NSEventModifierFlagCommand;
        clipItem.target = g_capture_target;
        [[NSDistributedNotificationCenter defaultCenter] addObserverForName:@"org.nx18.social.toast" object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) {
            NSDictionary *u = n.userInfo;
            if (![u isKindOfClass:NSDictionary.class]) return;
            NSNumber *targetPID = u[@"pid"];
            if (targetPID && targetPID.intValue > 0 && targetPID.intValue != NSProcessInfo.processInfo.processIdentifier) return;
            NSString *text = u[@"text"];
            NSString *sym = u[@"symbol"];
            if ([text isKindOfClass:NSString.class] && text.length > 0) mac_social_toast(text, [sym isKindOfClass:NSString.class] ? sym : @"person.2.fill");
        }];
        [app addItem:NSMenuItem.separatorItem];
        [app addItemWithTitle:[@"Quit " stringByAppendingString:@(DM_GAME_NAME)] action:@selector(terminate:) keyEquivalent:@"q"];
        // Cheats (hle_cheats.c): the rows rebuild on every open through the delegate, the same rows the file reload changes
        g_cheats_menu = [DmCheatsMenuDelegate new];
        NSMenu *cm = [[NSMenu alloc] initWithTitle:@"Cheats"];
        cm.delegate = g_cheats_menu;
        cm.autoenablesItems = NO;   // the delegate sets enabled on every row itself
        // Fill the rows now: AppKit matches a key equivalent (⌘R, ⌘⇧C) only against items that exist, and it calls the
        // delegate's menuNeedsUpdate: when the menu is opened, not at launch, so without this neither works until the
        // Cheats menu has been opened once. Every open rebuilds them through the delegate as before
        [g_cheats_menu menuNeedsUpdate:cm];
        [[bar addItemWithTitle:@"Cheats" action:nil keyEquivalent:@""] setSubmenu:cm];
        if (dm_game_imports("_ZN2nn3nfp")) {
            g_amiibo_menu = [DmAmiiboMenuDelegate new];
            NSMenu *am = [[NSMenu alloc] initWithTitle:@"Amiibo"];
            am.delegate = g_amiibo_menu; am.autoenablesItems = NO;
            [g_amiibo_menu menuNeedsUpdate:am];   // so that the key equivalent exists before the menu is first opened
            [[bar addItemWithTitle:@"Amiibo" action:nil keyEquivalent:@""] setSubmenu:am];
        }
        if (getenv("DM_CHEATS_WINDOW") && atoi(getenv("DM_CHEATS_WINDOW")))   // the Cheats panel open from the start (beside the game, not key)
            dispatch_async(dispatch_get_main_queue(), ^{ [g_cheats_menu showPanel:nil]; });
        [[bar addItemWithTitle:@"Window" action:nil keyEquivalent:@""] setSubmenu:wm];
        [wm addItemWithTitle:@"Enter Full Screen" action:@selector(toggleFullScreen:) keyEquivalent:@"f"].keyEquivalentModifierMask = NSEventModifierFlagControl | NSEventModifierFlagCommand;
        // Controls, before Window: Right Stick Motion for a controller with no gyro (hle_hid.c stick_motion_sample; upstream NXNative 96b0cc329)
        NSMenu *controls = [[NSMenu alloc] initWithTitle:@"Controls"];
        NSMenuItem *stickMotion = [controls addItemWithTitle:@"Right Stick Motion" action:@selector(toggleStickMotion:) keyEquivalent:@"g"];
        stickMotion.target = v;
        stickMotion.keyEquivalentModifierMask = NSEventModifierFlagCommand | NSEventModifierFlagShift;
        stickMotion.state = dm_stick_motion_enabled() ? NSControlStateValueOn : NSControlStateValueOff;
        g_stick_motion_item = stickMotion;
        [controls addItem:NSMenuItem.separatorItem];
        mouse_hand_init();
        NSMenuItem *captureMouse = [controls addItemWithTitle:@"Capture Mouse for Joy-Con 2" action:@selector(toggleMouseCapture:) keyEquivalent:@"m"];
        captureMouse.target = v;
        captureMouse.keyEquivalentModifierMask = NSEventModifierFlagCommand | NSEventModifierFlagShift;
        captureMouse.state = NSControlStateValueOff;
        g_mouse_capture_item = captureMouse;
        NSMenu *handMenu = [[NSMenu alloc] initWithTitle:@"Joy-Con 2 Mouse"];
        static NSString *const handTitles[3] = {@"Right Hand (Default)", @"Left Hand", @"Dual Trackpad (Split L/R)"};
        for (int i = 0; i < 3; i++) {
            NSMenuItem *hi = [handMenu addItemWithTitle:handTitles[i] action:@selector(selectMouseHand:) keyEquivalent:@""];
            hi.target = v;
            hi.tag = i;
            hi.state = (i == g_mac_mouse_hand) ? NSControlStateValueOn : NSControlStateValueOff;
            g_mouse_hand_items[i] = hi;
        }
        [controls addItemWithTitle:@"Joy-Con 2 Mouse" action:nil keyEquivalent:@""].submenu = handMenu;
        [[bar insertItemWithTitle:@"Controls" action:nil keyEquivalent:@"" atIndex:bar.numberOfItems - 1] setSubmenu:controls];
        NSApp.mainMenu = bar;
        // A menu of this menu bar (Cheats, Window) opened over the game counts as a menu over the game too (the in-game menu itself is gm_open's): diagnostics only, the log says
        // when one opens and closes ("front end: in-game menu open (menu bar)", hle_oe.c dm_front_menu_set) and the long-frame lines and 300-frame windows count the frames made
        // while it was open (hle_nvn.c front_ui), so a hitch while the player read a menu is not taken for the game's. AppKit posts both notifications with the main menu as their
        // object for any of its menus, on the main thread; a key equivalent (⌘R, ⌘Q) opens no menu and posts neither. Not while the in-game menu is up: its own open and close count
        [NSNotificationCenter.defaultCenter addObserverForName:NSMenuDidBeginTrackingNotification object:bar queue:nil usingBlock:^(NSNotification *n) { (void)n; mouse_capture_set(0); if (g_gm == GM_CLOSED) dm_front_menu_set(1, "menu bar"); }];
        [NSNotificationCenter.defaultCenter addObserverForName:NSMenuDidEndTrackingNotification object:bar queue:nil usingBlock:^(NSNotification *n) { (void)n; if (g_gm == GM_CLOSED) dm_front_menu_set(0, "menu bar"); }];
        const char *fs = getenv("DM_FULLSCREEN");   // 1 (or any value but 0): start in fullscreen; 0, the settings window's Window, or unset: a window
        if (fs && strcmp(fs, "0")) {
            // A game opened from a fullscreen app starts while macOS leaves that Space. Wait for activation and for the window to reach the active Space before asking for fullscreen
            // (whichever happens last), and repeat a refused startup request once. Only a request made here owns a retry; a later player request must never restart startup handling
            static DmWinDelegate *wd; wd = [DmWinDelegate new]; win.delegate = wd;
            __block int want = 1, retried = 0, entering = 0;
            void (^enter)(void) = ^{
                if (!want || (win.styleMask & NSWindowStyleMaskFullScreen) || !NSApp.isActive || !win.isOnActiveSpace) return;
                want = 0; entering = 1; [win toggleFullScreen:nil]; };
            g_fs_failed = ^{
                if (!entering) return;
                entering = 0;
                LOG("front end: fullscreen was refused (app active %d, window on the active Space %d)%s", NSApp.isActive, win.isOnActiveSpace, retried ? "" : ", asking once more");
                if (retried) return;
                retried = 1; want = 1; dispatch_async(dispatch_get_main_queue(), enter); };
            [NSNotificationCenter.defaultCenter addObserverForName:NSApplicationDidBecomeActiveNotification object:nil queue:nil usingBlock:^(NSNotification *n) { (void)n; enter(); }];
            [NSWorkspace.sharedWorkspace.notificationCenter addObserverForName:NSWorkspaceActiveSpaceDidChangeNotification object:nil queue:nil usingBlock:^(NSNotification *n) { (void)n; enter(); }];
            for (NSNotificationName nm in @[NSWindowWillEnterFullScreenNotification, NSWindowWillExitFullScreenNotification])
                [NSNotificationCenter.defaultCenter addObserverForName:nm object:win queue:nil usingBlock:^(NSNotification *n) {
                    (void)n; want = 0;
                    if (!entering) g_fs_failed = nil; }];   // the player took over while startup was waiting; our own transition has entering set
            [NSNotificationCenter.defaultCenter addObserverForName:NSWindowDidEnterFullScreenNotification object:win queue:nil usingBlock:^(NSNotification *n) {
                (void)n; want = 0; entering = 0; g_fs_failed = nil; }];   // startup succeeded: later manual refusals have no startup request to retry
            dispatch_async(dispatch_get_main_queue(), enter);
        }
        for (NSNotificationName nm in @[GCControllerDidConnectNotification, GCControllerDidDisconnectNotification])
            [NSNotificationCenter.defaultCenter addObserverForName:nm object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) {
                GCController *c = n.object; int conn = n.name == GCControllerDidConnectNotification;
                if (!c.extendedGamepad || g_merge) LOG("controller %s: %s%s", conn ? "connected" : "disconnected", pad_name(c), c.extendedGamepad ? "" : " (no extended gamepad profile: not used)");
                if (conn) hidpad_gc_connected(c);   // a HID pad of its name that only waited for it (pad_hid_mac.h)
                else hidpad_gc_disconnected(c);
                pads_changed(conn ? nil : c);
                if (conn) hq_log_setting(); }];
        dm_haptics_apple_init();
        pads_start();
        [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskKeyDown | NSEventMaskKeyUp handler:^NSEvent *(NSEvent *e) {
            if (e.window != win) return e;   // Only swallow keys for the game window; other windows such as the software keyboard input box receive typing as usual
            if (e.type == NSEventTypeKeyDown && (e.modifierFlags & NSEventModifierFlagCommand)) return e;   // ⌘ shortcuts go to the menu; a key released while ⌘ is held still reaches the game, or it would stay pressed
            if (e.type == NSEventTypeKeyDown && fn_shortcut(e)) return e;   // fn (Globe) + a letter is the system's (fn+F full screen, GitHub issue #873), not the game's F
            if (!e.isARepeat) on_key(e, e.type == NSEventTypeKeyDown);
            return nil;   // Swallow it to avoid the system beep
        }];
        [[NSNotificationCenter defaultCenter] addObserverForName:NSWindowWillCloseNotification object:win queue:nil
                                                      usingBlock:^(NSNotification *n) { (void)n; exit(0); }];
        // Lifecycle (hle.h / dm.h): focus lost → 2, focus regained → 1; minimized → 3 + audio paused + GPU suspended, restored → resume (followed by focus regained → 1).
        // Input is released when the window stops being key (and when it is minimized) and taken up again when it is key again
        NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
        [nc addObserverForName:NSWindowDidChangeScreenNotification object:win queue:nil usingBlock:^(NSNotification *n) { (void)n; screen_refresh(win.screen); if (win.screen) g_layer.contentsScale = win.backingScaleFactor; screen_match_apply(); }];
        [nc addObserverForName:NSApplicationDidChangeScreenParametersNotification object:nil queue:nil usingBlock:^(NSNotification *n) { (void)n; screen_refresh(win.screen); }];
        // Entering and leaving fullscreen: the layer is layer-backed, so its frame (and with it the drawable) follows the
        // content view by itself; only the scale factor has to be carried over to the screen the window ended up on. The screen's rate is matched in fullscreen only (screen_match_apply)
        [nc addObserverForName:NSWindowDidEnterFullScreenNotification object:win queue:nil usingBlock:^(NSNotification *n) { (void)n; screen_refresh(win.screen); g_fullscreen = 1; g_layer.contentsScale = win.backingScaleFactor; screen_match_apply(); }];
        [nc addObserverForName:NSWindowDidExitFullScreenNotification object:win queue:nil usingBlock:^(NSNotification *n) { (void)n; g_fullscreen = 0; screen_refresh(win.screen); g_layer.contentsScale = win.backingScaleFactor; screen_match_apply(); }];
        // DM_FOCUS_KEEP=1 (scripts/regress.py): the game stays in focus while its window is up, whichever app is active. Tears of the Kingdom stops presenting out of focus, so
        // another app taking the key window during an unattended run read as a hang (no frame after the last focus change)
        g_focus_keep = getenv("DM_FOCUS_KEEP") && atoi(getenv("DM_FOCUS_KEEP"));
        [nc addObserverForName:NSWindowDidResignKeyNotification object:win queue:nil usingBlock:^(NSNotification *n) { (void)n; input_lost(); input_sync(0, win.miniaturized, g_text_box); if (!win.miniaturized && !g_text_box && !g_focus_keep) dm_focus_set(2); }];
        [nc addObserverForName:NSWindowDidBecomeKeyNotification object:win queue:nil usingBlock:^(NSNotification *n) { (void)n; if (!g_text_box) display_awake(1); input_sync(1, win.miniaturized, g_text_box); dm_focus_set(1); }];
        [nc addObserverForName:NSWindowDidMiniaturizeNotification object:win queue:nil usingBlock:^(NSNotification *n) { (void)n; input_lost(); input_sync(win.isKeyWindow, 1, g_text_box); dm_focus_set(3); dm_audio_suspend(1); dm_gfx_suspend(1); }];
        [nc addObserverForName:NSWindowDidDeminiaturizeNotification object:win queue:nil usingBlock:^(NSNotification *n) { (void)n; dm_gfx_suspend(0); dm_audio_suspend(0); dm_focus_set(2); input_sync(win.isKeyWindow, 0, g_text_box); }];
        display_awake(win.isKeyWindow);   // the window may have become key (makeKeyAndOrderFront above) before these observers were installed
        input_sync(win.isKeyWindow, win.miniaturized, g_text_box);
        // Guest thread: 64 MiB stack (the Switch main thread stack is specified by npdm; the host gives plenty)
        static guest_arg ga; ga.fn = guest;
        pthread_attr_t a; pthread_attr_init(&a); pthread_attr_setstacksize(&a, 64u << 20);
        pthread_t th;
        int rc = pthread_create(&th, &a, guest_tramp, &ga);
        pthread_attr_destroy(&a);
        if (rc) die("pthread_create guest");
        [NSApp run];
        dm_ioreport_stop();
    }
}

// Progress screen of the prepare step (front.h front_progress): a dark view over the game's, the title, a bar and a count, centered; AppKit views, so it draws while the game's thread waits
static NSView *g_prog; static NSTextField *g_prog_title, *g_prog_count; static NSProgressIndicator *g_prog_bar;
static NSTextField *prog_label(NSRect r, CGFloat size, NSFontWeight w, NSColor *c) {
    NSTextField *t = [NSTextField labelWithString:@""]; t.frame = r; t.alignment = NSTextAlignmentCenter; t.textColor = c;
    t.font = dm_ui_mono_digits(size, w); return t;
}
void (*front_progress_hook)(const char *title, long done, long total);
void front_progress(const char *title, long done, long total) {
    if (!g_layer) return;
    NSString *tt = title ? @(title) : nil;
    void (*hook)(const char *, long, long) = front_progress_hook;
    if (hook) { dispatch_async(dispatch_get_main_queue(), ^{ hook(tt.UTF8String, done, total); }); return; }   // the host app draws it (front.h)
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!tt) { [g_prog removeFromSuperview]; g_prog = nil; return; }
        if (!g_prog) {
            NSView *cv = g_win.contentView;
            g_prog = [[NSView alloc] initWithFrame:cv.bounds]; g_prog.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
            g_prog.wantsLayer = YES; g_prog.layer.backgroundColor = [NSColor colorWithWhite:0.06 alpha:0.94].CGColor;
            NSView *box = [[NSView alloc] initWithFrame:NSMakeRect(floor((cv.bounds.size.width - 400) / 2), floor((cv.bounds.size.height - 96) / 2), 400, 96)];
            box.autoresizingMask = NSViewMinXMargin | NSViewMaxXMargin | NSViewMinYMargin | NSViewMaxYMargin;
            g_prog_title = prog_label(NSMakeRect(0, 62, 400, 30), 20, NSFontWeightSemibold, NSColor.whiteColor);
            g_prog_bar = [[NSProgressIndicator alloc] initWithFrame:NSMakeRect(20, 36, 360, 20)];
            g_prog_bar.style = NSProgressIndicatorStyleBar; g_prog_bar.indeterminate = NO; g_prog_bar.minValue = 0;
            g_prog_count = prog_label(NSMakeRect(0, 4, 400, 22), 13, NSFontWeightRegular, [NSColor colorWithWhite:0.72 alpha:1]);
            [box addSubview:g_prog_title]; [box addSubview:g_prog_bar]; [box addSubview:g_prog_count]; [g_prog addSubview:box];
            [cv addSubview:g_prog];
        }
        g_prog_title.stringValue = tt; g_prog_bar.maxValue = total > 0 ? (double)total : 1; g_prog_bar.doubleValue = (double)done;
        g_prog_count.stringValue = [NSString stringWithFormat:@"%@ of %@", [NSNumberFormatter localizedStringFromNumber:@(done) numberStyle:NSNumberFormatterDecimalStyle],
                                    [NSNumberFormatter localizedStringFromNumber:@(total) numberStyle:NSNumberFormatterDecimalStyle]];
    });
}

// Offline HTML pages (web_apple.m): the page's view covers the game view and resizes with it; it is the first responder while shown (front_web_show), and the game view again after
void front_web_attach(NSView *box) { NSView *v = g_win.contentView; box.frame = v.bounds; [v addSubview:box]; }
void front_web_detach(NSView *box) { if (box.window && box.window.firstResponder != box.window.contentView) [box.window makeFirstResponder:box.window.contentView]; }

// Software keyboard input box (front.h): the main thread shows an NSAlert + text field and the guest thread waits synchronously for the result. Not shown in windowless mode (returns -1, the caller treats it as cancel)
extern int g_swkbd_min_chars;   // hle_swkbd.c: this input's minimum length from ShowKeyboardArg; the applet keeps OK disabled until the text is long enough
int front_text_input(const char *title, const char *sub, const char *guide, const char *initial, int max_chars, char *out, int out_cap) {
    if (!g_layer) return -1;
    __block int r = 0;
    __block NSString *text = nil;
    dispatch_sync(dispatch_get_main_queue(), ^{
        // The box takes the keyboard and the mouse, so the game window never sees the key-up of the button or the touch-up of the click that opened it: nothing may stay pressed
        // while it is up, or the game reads the stuck button / touch the moment the box closes (Stardew Valley's character creation re-opened the keyboard endlessly)
        input_modal_begin();
        dm_touch_set(NULL, 0);
        int min_chars = g_swkbd_min_chars > 0 ? g_swkbd_min_chars : 0;
        NSString *info = [NSString stringWithFormat:@"%s%s%s", sub ? sub : "", sub && *sub && guide && *guide ? "\n" : "", guide ? guide : ""];
        for (;;) {
            NSAlert *a = [NSAlert new];
            a.messageText = title && *title ? @(title) : @"Input";
            a.informativeText = info;
            [a addButtonWithTitle:@"OK"]; [a addButtonWithTitle:@"Cancel"];
            NSTextField *f = [[NSTextField alloc] initWithFrame:NSMakeRect(0, 0, 300, 24)];
            f.stringValue = text ?: (initial ? @(initial) : @"");
            if (guide && *guide) f.placeholderString = @(guide);
            a.accessoryView = f; a.window.initialFirstResponder = f;
            r = [a runModal] == NSAlertFirstButtonReturn;
            text = f.stringValue;
            if (!r || (int)text.length >= min_chars) break;
            // On hardware the applet would not have accepted the shorter text (OK stayed disabled); a game that rejects it re-opens the keyboard for ever, so the box comes back with the rule instead
            info = [info stringByAppendingFormat:@"\nAt least %d characters are needed here.", min_chars];
        }
        input_modal_end();
    });
    if (!r) return 0;
    (void)max_chars;                              // Truncation is done uniformly in hle_swkbd.c in UTF-16 units
    snprintf(out, out_cap, "%s", text.UTF8String);
    return 1;
}

// In-game Mii applet overlay (front.h front_mii_applet; called by hle_mii.c inside DM_APPLET("Mii editor")).
// Shows an AppKit modal sheet/alert letting the player pick an existing Mii from the shared NX 18 Mii database,
// edit its nickname/gender/favorite color, or randomize a new Mii without leaving the game.
@interface DmMiiAppletHelper : NSObject
@property (nonatomic) mii_charinfo work;
@property (nonatomic) int editMode;
@property (nonatomic, strong) NSPopUpButton *picker;
@property (nonatomic, strong) NSTextField *nameField;
@property (nonatomic, strong) NSSegmentedControl *genderControl;
@property (nonatomic, strong) NSPopUpButton *colorPicker;
- (void)loadFromCharInfo:(const mii_charinfo *)info;
- (void)pickerChanged:(id)sender;
- (void)randomizeTapped:(id)sender;
@end

static NSString *dm_mii_decode_name(const mii_charinfo *c) {
    if (!c) return @"Player";
    unichar buf[11];
    NSUInteger n = 0;
    for (int i = 0; i < 10; i++) {
        uint16_t ch = c->nickname[i];
        if (!ch) break;
        buf[n++] = ch;
    }
    if (!n) return @"Player";
    return [NSString stringWithCharacters:buf length:n];
}

static void dm_mii_encode_name(mii_charinfo *c, NSString *s) {
    if (!c) return;
    memset(c->nickname, 0, sizeof(c->nickname));
    NSString *clean = s ?: @"";
    NSUInteger len = clean.length;
    NSUInteger out = 0;
    for (NSUInteger i = 0; i < len && out < 10; i++) {
        unichar ch = [clean characterAtIndex:i];
        if (ch < 0x20 || (ch >= 0xD800 && ch <= 0xDFFF) || ch >= 0xFFFE) continue;
        c->nickname[out++] = (uint16_t)ch;
    }
    if (out == 0) {
        static const uint16_t fallback[] = { 'P', 'l', 'a', 'y', 'e', 'r' };
        memcpy(c->nickname, fallback, sizeof(fallback));
    }
}

@implementation DmMiiAppletHelper
- (void)loadFromCharInfo:(const mii_charinfo *)info {
    if (!info) return;
    _work = *info;
    dm_mii_sanitize(&_work);
    self.nameField.stringValue = dm_mii_decode_name(&_work);
    self.genderControl.selectedSegment = _work.gender ? 1 : 0;
    NSInteger col = _work.favorite_color < 12 ? (NSInteger)_work.favorite_color : 0;
    [self.colorPicker selectItemAtIndex:col];
}

- (void)pickerChanged:(id)sender {
    (void)sender;
    NSInteger idx = self.picker.indexOfSelectedItem;
    int count = dm_mii_db_count();
    if (idx >= 0 && idx < count) {
        mii_charinfo entry;
        if (dm_mii_db_get((int)idx, &entry)) {
            [self loadFromCharInfo:&entry];
            return;
        }
    }
    mii_charinfo fresh;
    const char *nm = self.nameField.stringValue.UTF8String;
    dm_mii_build_random(&fresh, (int)self.genderControl.selectedSegment, (int)self.colorPicker.indexOfSelectedItem, nm && *nm ? nm : "Player");
    [self loadFromCharInfo:&fresh];
}

- (void)randomizeTapped:(id)sender {
    (void)sender;
    uint8_t saved_id[16];
    int preserve_id = (self.editMode == MII_APPLET_EDIT);
    if (preserve_id) memcpy(saved_id, _work.create_id, sizeof(saved_id));
    NSString *nm = self.nameField.stringValue;
    int g = (int)self.genderControl.selectedSegment;
    int col = (int)self.colorPicker.indexOfSelectedItem;
    dm_mii_build_random(&_work, g, col, nm.UTF8String && *nm.UTF8String ? nm.UTF8String : "Player");
    if (preserve_id) memcpy(_work.create_id, saved_id, sizeof(saved_id));
    dm_mii_sanitize(&_work);
    self.nameField.stringValue = dm_mii_decode_name(&_work);
    self.genderControl.selectedSegment = _work.gender ? 1 : 0;
    [self.colorPicker selectItemAtIndex:(_work.favorite_color < 12 ? (NSInteger)_work.favorite_color : 0)];
}
@end

int front_mii_applet(int mode, void *inout_charinfo) {
    if (!g_layer || !inout_charinfo) return -1;
    __block int r = 0;
    __block mii_charinfo result;
    memcpy(&result, inout_charinfo, sizeof(result));
    dispatch_sync(dispatch_get_main_queue(), ^{
        input_modal_begin();
        dm_touch_set(NULL, 0);

        NSAlert *a = [NSAlert new];
        a.messageText = @"Mii Studio";
        a.informativeText = mode == MII_APPLET_APPEND
            ? @"Create a new Mii or pick one from your NX 18 Mii database."
            : mode == MII_APPLET_EDIT
                ? @"Edit this Mii's name, gender, favorite color, or randomize its look."
                : @"Select a Mii from your NX 18 Mii database or create a new one.";
        [a addButtonWithTitle:@"OK"];
        [a addButtonWithTitle:@"Cancel"];

        NSView *box = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 320, 128)];
        DmMiiAppletHelper *helper = [DmMiiAppletHelper new];
        helper.editMode = mode;

        NSTextField *pickLbl = [NSTextField labelWithString:@"Mii:"];
        pickLbl.frame = NSMakeRect(0, 100, 68, 22);
        NSPopUpButton *picker = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(72, 98, 248, 26) pullsDown:NO];
        int count = dm_mii_db_count();
        int match_idx = -1;
        for (int i = 0; i < count; i++) {
            mii_charinfo entry;
            if (!dm_mii_db_get(i, &entry)) continue;
            NSString *label = [NSString stringWithFormat:@"%d. %@", i + 1, dm_mii_decode_name(&entry)];
            [picker addItemWithTitle:label];
            if (match_idx < 0 && memcmp(entry.create_id, result.create_id, sizeof(entry.create_id)) == 0) {
                match_idx = i;
            }
        }
        [picker addItemWithTitle:@"+ New Mii"];

        NSTextField *nameLbl = [NSTextField labelWithString:@"Nickname:"];
        nameLbl.frame = NSMakeRect(0, 68, 68, 22);
        NSTextField *nameField = [[NSTextField alloc] initWithFrame:NSMakeRect(72, 66, 248, 24)];
        nameField.placeholderString = @"1-10 characters";

        NSTextField *genderLbl = [NSTextField labelWithString:@"Gender:"];
        genderLbl.frame = NSMakeRect(0, 36, 68, 22);
        NSSegmentedControl *genderControl = [NSSegmentedControl segmentedControlWithLabels:@[@"Male", @"Female"]
                                                                              trackingMode:NSSegmentSwitchTrackingSelectOne
                                                                                    target:nil
                                                                                    action:nil];
        genderControl.frame = NSMakeRect(72, 34, 130, 24);

        NSButton *randBtn = [NSButton buttonWithTitle:@"Randomize Look" target:helper action:@selector(randomizeTapped:)];
        randBtn.frame = NSMakeRect(208, 32, 112, 28);

        NSTextField *colorLbl = [NSTextField labelWithString:@"Color:"];
        colorLbl.frame = NSMakeRect(0, 4, 68, 22);
        NSPopUpButton *colorPicker = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(72, 2, 248, 26) pullsDown:NO];
        [colorPicker addItemsWithTitles:@[@"Red", @"Orange", @"Yellow", @"Lime", @"Forest", @"Blue", @"Sky", @"Pink", @"Purple", @"Brown", @"White", @"Black"]];

        helper.picker = picker;
        helper.nameField = nameField;
        helper.genderControl = genderControl;
        helper.colorPicker = colorPicker;
        picker.target = helper;
        picker.action = @selector(pickerChanged:);

        if (mode == MII_APPLET_EDIT) {
            if (match_idx >= 0) [picker selectItemAtIndex:match_idx];
            else [picker selectItemAtIndex:picker.numberOfItems - 1];
            [helper loadFromCharInfo:&result];
        } else if (mode == MII_APPLET_APPEND || count == 0) {
            [picker selectItemAtIndex:picker.numberOfItems - 1];
            mii_charinfo fresh;
            dm_mii_build_random(&fresh, 0, 5, "Player");
            [helper loadFromCharInfo:&fresh];
        } else {
            int start_idx = match_idx >= 0 ? match_idx : 0;
            [picker selectItemAtIndex:start_idx];
            mii_charinfo entry;
            if (dm_mii_db_get(start_idx, &entry)) [helper loadFromCharInfo:&entry];
            else [helper loadFromCharInfo:&result];
        }

        [box addSubview:pickLbl];
        [box addSubview:picker];
        [box addSubview:nameLbl];
        [box addSubview:nameField];
        [box addSubview:genderLbl];
        [box addSubview:genderControl];
        [box addSubview:randBtn];
        [box addSubview:colorLbl];
        [box addSubview:colorPicker];
        a.accessoryView = box;
        a.window.initialFirstResponder = nameField;

        r = ([a runModal] == NSAlertFirstButtonReturn) ? 1 : 0;
        if (r) {
            mii_charinfo out = helper.work;
            dm_mii_encode_name(&out, nameField.stringValue);
            out.gender = genderControl.selectedSegment == 1 ? 1 : 0;
            NSInteger col = colorPicker.indexOfSelectedItem;
            out.favorite_color = (uint8_t)((col >= 0 && col < 12) ? col : 0);
            dm_mii_sanitize(&out);
            result = out;
        }
        input_modal_end();
    });
    if (!r) return 0;
    memcpy(inout_charinfo, &result, sizeof(result));
    if (mode == MII_APPLET_SHOW) {
        dm_mii_db_upsert(&result, 0, NULL);
    }
    return 1;
}

// GPU lost (front.h): macOS runs none of the game's GPU work any more and nothing is drawn again. In full screen the frozen game held the whole screen (#1326: WindowServer froze for 40 s
// and its watchdog killed it), so the window leaves full screen first and the alert comes once it has, or after 3 s if it has not. Then the app quits with exit status 70
// (EX_SOFTWARE), so a launcher or script that runs it sees a failed run: exit() runs the same atexit handlers as ⌘Q's terminate (the one will-terminate
// observer, haptics_apple.m's, is an atexit handler too), whose exit status is 0
void front_gpu_lost(void) {
    int why = mtl_gpu_lost_why(), hang = why == 2, oom = why == 3;   // no GPU work finished for DM_GPU_LOST_S seconds (nvn_mtl.m gpu_watch), the GPU's memory full, or a revoked access
    if (!g_layer && hang) die("GPU lost: no GPU work finished for DM_GPU_LOST_S seconds with work waiting");
    if (!g_layer && oom) die("GPU lost: a command buffer came back out of GPU memory");
    if (!g_layer) die("GPU access revoked: macOS runs none of this process's GPU work any more");
    LOG("front end: the GPU no longer runs the game's work; telling the player and quitting");
    dispatch_async(dispatch_get_main_queue(), ^{
        __block int told = 0;
        void (^tell)(void) = ^{
            if (told++) return;
            NSAlert *a = [NSAlert new];
            a.alertStyle = NSAlertStyleCritical;
            a.messageText = [@"The GPU stopped running " stringByAppendingString:@(DM_GAME_NAME)];   // @(): the name is UTF-8, which %s would not read as such
            a.informativeText = [NSString stringWithFormat:@"%@ The log has the details. Please report it on GitHub with python3 scripts/bug_report.py %@, which collects the log.",
                                 oom ? @"The GPU ran out of memory, so the game quits rather than fill it further."
                                 : hang ? @"The GPU finished none of the game's work for several seconds, so the game quits rather than stay frozen."
                                      : @"After a GPU error, macOS stopped running the game's GPU work, so nothing more can be drawn and the game quits.", @(DM_GAME_ID)];
            [a addButtonWithTitle:@"Quit"];
            // An app opened in the background would leave the alert behind other apps' windows, and DM_WINDOW_TOP's floating game window would cover it
            [NSApp activateIgnoringOtherApps:YES];
            [a layout]; NSWindow *game = g_win; if (game && a.window.level <= game.level) a.window.level = game.level + 1;
            [a runModal];
            exit(70);
        };
        NSWindow *win = g_win;
        if (!(win.styleMask & NSWindowStyleMaskFullScreen)) { tell(); return; }
        [NSNotificationCenter.defaultCenter addObserverForName:NSWindowDidExitFullScreenNotification object:win queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) { (void)n; tell(); }];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC), dispatch_get_main_queue(), tell);
        [win toggleFullScreen:nil];
    });
}

// Cloud saves on macOS (dm/host/save_sync.h): fast POSIX copy when the file is already present on disk
// (FileProvider materializes dataless files automatically on open), and explicit startDownloadingUbiquitousItem +
// NSFileCoordinator read when iCloud Drive has only listed a .<name>.icloud placeholder (e.g. under Optimize Mac
// Storage or after a first start with no save). Never logs folder paths.
static const char *mac_sync_shown(const char *path) { const char *s = strrchr(path, '/'); return s ? s + 1 : path; }
static NSString *mac_sync_why(NSError *e) {
    if (!e) return @"no reason given";
    NSError *u = e.userInfo[NSUnderlyingErrorKey];
    return u ? [NSString stringWithFormat:@"%@ %ld, %@ %ld", e.domain, (long)e.code, u.domain, (long)u.code]
             : [NSString stringWithFormat:@"%@ %ld", e.domain, (long)e.code];
}

int front_save_sync_fetch(const char *cloud, const char *local) {
    @autoreleasepool {
        NSFileManager *fm = [NSFileManager new];
        NSURL *src = [NSURL fileURLWithPath:@(cloud)], *dst = [NSURL fileURLWithPath:@(local)];
        if ([fm fileExistsAtPath:src.path]) {
            int in = open(cloud, O_RDONLY);
            if (in < 0) return errno == ENOENT ? 0 : -1;
            int out = open(local, O_WRONLY | O_CREAT | O_TRUNC, 0644);
            if (out < 0) { close(in); return -1; }
            uint8_t *buf = malloc(1 << 16);
            int err = buf ? 0 : 1;
            while (!err) {
                ssize_t n = read(in, buf, 1 << 16);
                if (n == 0) break;
                if (n < 0) { if (errno == EINTR) continue; err = 1; break; }
                for (ssize_t off = 0; off < n; ) {
                    ssize_t w = write(out, buf + off, (size_t)(n - off));
                    if (w < 0) { if (errno == EINTR) continue; err = 1; break; }
                    if (w == 0) { err = 1; break; }
                    off += w;
                }
            }
            free(buf); close(in);
            if (close(out)) err = 1;
            if (err) { unlink(local); return -1; }
            return 1;
        }
        NSString *placeholder = [src.URLByDeletingLastPathComponent
            URLByAppendingPathComponent:[NSString stringWithFormat:@".%@.icloud", src.lastPathComponent]].path;
        if (![fm fileExistsAtPath:placeholder]) return 0;

        NSDate *start = [NSDate date];
        NSError *ask = nil;
        BOOL asked = [fm startDownloadingUbiquitousItemAtURL:src error:&ask];
        if (!asked) fprintf(stderr, "[dm] save sync: iCloud did not take the download request (%s); reading the cloud's save as it is\n", mac_sync_why(ask).UTF8String);
        NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:60];
        while (asked && ![fm fileExistsAtPath:src.path]) {
            NSError *failed = nil;
            [src removeAllCachedResourceValues];
            [src getResourceValue:&failed forKey:NSURLUbiquitousItemDownloadingErrorKey error:nil];
            if (failed || [deadline timeIntervalSinceNow] <= 0) {
                fprintf(stderr, "[dm] save sync: the cloud's save did not download in %.0f s%s%s\n", -[start timeIntervalSinceNow],
                        failed ? ": " : "", failed ? mac_sync_why(failed).UTF8String : "");
                return -1;
            }
            usleep([start timeIntervalSinceNow] > -10 ? 150 * 1000 : 500 * 1000);
        }
        if (asked) fprintf(stderr, "[dm] save sync: the cloud's save downloaded in %.1f s\n", -[start timeIntervalSinceNow]);

        __block int r = -1;
        NSError *error = nil;
        [[[NSFileCoordinator alloc] initWithFilePresenter:nil] coordinateReadingItemAtURL:src options:0 error:&error byAccessor:^(NSURL *u) {
            NSError *e = nil;
            [fm removeItemAtURL:dst error:nil];
            if ([fm copyItemAtURL:u toURL:dst error:&e]) r = 1;
            else if ([e.domain isEqualToString:NSCocoaErrorDomain] && e.code == NSFileReadNoSuchFileError) r = 0;
            else fprintf(stderr, "[dm] [RED] save sync: copying %s from the cloud failed: %s\n", mac_sync_shown(cloud), mac_sync_why(e).UTF8String);
        }];
        if (error) fprintf(stderr, "[dm] [RED] save sync: reading %s from the cloud failed: %s\n", mac_sync_shown(cloud), mac_sync_why(error).UTF8String);
        return r;
    }
}
