// Host front end (Mac: front_mac.m; iOS: dm/ios separately implements the same-named interface).
#pragma once
#include <stdlib.h>
// Metal reads HUD switches when the first device is made. Called before host preload and again after the launcher applies its settings; explicit environment values win.
static inline void front_hud_env(void) {
    const char *e = getenv("DM_METAL_HUD");
    if (!e || !atoi(e)) return;
    setenv("MTL_HUD_ENABLED", "1", 0);
    // Spatial scaling has no temporal exposure: showing that HUD metric makes the MetalFX rows flicker.
    setenv("MTL_HUD_HIDE_METALFX_METRICS", "1", 0);
}
// An environment variable that a front end's menu may change while the game runs (the in-game menu: front_ios.m and front_mac.m dm_setting_env), for a host thread that reads it then:
// copied into out (cut to cap - 1 bytes) under the lock the menu sets it under, as a pointer from getenv may be rewritten or freed by that setenv. 1 set, 0 unset (out ""). nvn_mtl.m
// and hle_fctl.c have a weak plain getenv copy for the unit tests
int front_env_copy(const char *name, char *out, size_t cap);
// Run the guest: with a window the guest runs on its own thread and the main thread belongs to the system UI; without a window it runs directly on the current thread.
void front_run(void (*guest)(void));
// The CAMetalLayer the graphics backend presents frames to (NULL when there is no window)
void *front_metal_layer(void);
// The highest refresh rate of the window's screen in Hz, 0 = not known (Mac front_mac.m; iOS front_ios.m: the app window scene's screen, the phone's or iPad's own, whose rates are multiples of 60 Hz). Any thread
int front_screen_max_fps(void);
// The screen's own refresh rate before front_screen_match switched it to a lower fixed rate in fullscreen (front_mac.m; on iOS front_screen_max_fps). Any thread
int front_screen_capable_fps(void);
// The pixel size of the display the game is shown on: on the Mac the window's screen in its current mode (the main display before the window is up) (a scaled Retina mode's pixels), an iPhone's or iPad's screen (the app window scene's nativeBounds, cached on the main thread; a TV's scene does not change it).
// Returns 0 and leaves w, h alone when not known (no front end: graphics unit tests). Any thread
int front_display_pixels(int *w, int *h);
// Whether the window's current screen mode supports variable refresh (Mac front_mac.m; none on iOS). Any thread
int front_screen_variable_refresh(void);
// The frame rate the display link paces the game at (60, 30, 120; nvn_mtl.m link_sync): in fullscreen, a screen whose refresh rate is not a multiple of it is switched, while the game runs,
// to a mode of the same size whose rate is, and back when the window leaves fullscreen or that screen (front_mac.m; none on iOS). Called from the present thread
void front_screen_match(int fps);
// The shape of the picture the game presents (nvn_mtl.m present_now, present_shape: the layer's, not the crop's, w x h), called when its width / height changes: the front end
// lays the picture out in that shape instead of 16:9, so a profile with screen_aspect under DM_SCREEN_ASPECT (1920x1344) fills a 1.43:1 screen and touches map onto the picture
// as drawn. Before the first call the picture is 16:9. Called from the present thread; the front end switches to its main thread and does not block
void front_picture_shape(int w, int h);
// Ultrawide's camera (loader.c): the iOS front end gives the screen's width / height when Ultrawide is on and stretches the picture (startGame), before the game starts; a build
// with camera stubs (CAMERA_ASPECT) then draws that ratio. dm_game_aspect: the ratio the game's camera last drew (its stub's acknowledgement), 0 for the game's own 16:9; any thread
void dm_camera_aspect_screen(float ratio);
int dm_has_camera_aspect(void);
float dm_game_aspect(void);
// The pixel size the picture is rendered at (nvn_mtl.m present_now, present_size_step: the crop's pixels in present_shape's shape, the largest crop since the window texture took
// its size, so a dynamic resolution's smaller crops resize nothing), called at the first present and when a new size has held for 30 presents: the iOS front end sizes its drawable to it where the present scales bilinearly anyway (front_ios.m DmGameView),
// and Core Animation scales the layer to the view. Called from the present thread; the front end switches to its main thread and does not block. The Mac has none (a weak default)
void front_picture_size(int w, int h);
// What the live present last did with the picture settings the player can change while the game runs (nvn_mtl.m: written by the present thread at each live present, read on any
// thread), so the iOS in-game menu can say why a choice does nothing at the moment (front_ios.m dm_setting_why). Each is 0 before the first present, and a pick shows from the
// present after it. Upscaling: DM_FX_UPSCALED when MetalFX drew the picture, else why it did not (off, the picture not shown larger than it is rendered, stretched by
// Picture Stretch, or a size MetalFX makes no scaler for). Sharpening: 0 drawn or off, else why it was not drawn (the same bits as present_sharpen's log line). Anti-aliasing: DM_AA_RAN
// when edge smoothing ran, else off (or its kernels still being made), a swapchain format it does not handle, or no kernels or memory for it
enum { DM_FX_OFF, DM_FX_UPSCALED, DM_FX_NOT_LARGER, DM_FX_STRETCHED, DM_FX_REFUSED };
enum { DM_SHARP_METALFX = 1, DM_SHARP_GAME_UPSCALER = 2, DM_SHARP_FORMAT = 4, DM_SHARP_PIPELINE = 8 };
enum { DM_AA_OFF, DM_AA_RAN, DM_AA_FORMAT, DM_AA_FAILED };
enum { DM_POSTFX_OK = 0, DM_POSTFX_FORMAT, DM_POSTFX_FAILED };
int mtl_present_fx_why(void);
int mtl_present_sharp_why(void);
int mtl_present_aa_why(void);
int mtl_present_postfx_why(void);
void mtl_present_postfx_set(const char *mode);
// Frame generation's status for the in-game menu's Frame generation row (nvn_framegen.inc mtl_framegen_why, any thread; front_setting.h front_setting_framegen_why has the words):
// DM_FG_NONE while it did not start this run; DM_FG_REPEAT off with DM_PRESENT_REPEAT=1 from an env file (a profile's present repeat runs with it); DM_FG_WORKING when it generated for most frames of the last
// second; else why not, from the reason that held for most of them: the game not at its 30 fps cap (at 60, or another rate), heat, Low Power Mode, the Battery Saver preset,
// menus and movies (the game's own, which draw no upscale), no depth or motion from the game, a screen mode other than 60 Hz, a frame rate uneven at 30, no MetalFX frame
// interpolator, or getting ready (its first second, the interpolator being made, a history reset)
enum { DM_FG_NONE, DM_FG_REPEAT, DM_FG_WORKING, DM_FG_AT_60, DM_FG_NOT_30, DM_FG_HEAT, DM_FG_LOW_POWER, DM_FG_BATTERY, DM_FG_MENUS, DM_FG_NO_MOTION, DM_FG_SCREEN, DM_FG_UNEVEN,
       DM_FG_UNSUPPORTED, DM_FG_STARTING, DM_FG_WORKING_120, DM_FG_SCREEN_120, DM_FG_UNEVEN_120 };
int mtl_framegen_why(void);
// Spatial Audio's status for the in-game menu's Spatial Audio row (hle_spatial.c dm_spatial_audio_why, any thread; front_setting.h front_setting_spatial_why has the words).
// dm_spatial_audio_set updates the live mode from the in-game menu; dm_spatial_ios_route_set publishes the iOS AVAudioSession output port kind (spatial_audio.h DM_SP_PORT_*).
enum {
    DM_SP_WHY_NONE,
    DM_SP_WHY_OFF,
    DM_SP_WHY_PASSTHROUGH_51,
    DM_SP_WHY_ACTIVE_PERSONAL_TRACKED,
    DM_SP_WHY_ACTIVE_PERSONAL_FIXED,
    DM_SP_WHY_ACTIVE_TRACKED,
    DM_SP_WHY_ACTIVE_FIXED,
    DM_SP_WHY_ACTIVE_SPEAKERS,
    DM_SP_WHY_SPEAKERS_STEREO,
    DM_SP_WHY_HEADPHONES_OFF,
    DM_SP_WHY_ROUTE_STEREO,
    DM_SP_WHY_HEAT,
    DM_SP_WHY_LOW_POWER,
    DM_SP_WHY_BATTERY,
    DM_SP_WHY_UNDERRUN
};
void dm_spatial_audio_set(const char *mode);
int dm_spatial_audio_why(void);
void dm_spatial_ios_route_set(int port_kind);
// DM_POWER_DETAIL (hle_nvn.c): whether the power detail line is on (unless =0); front_ios.m turns battery monitoring on only then
int dm_power_detail_on(void);
// Progress screen of the first-start prepare step (nvn_mtl.m warm_prepare: "Preparing shaders" while the pipelines of the prewarm lists are built before the game's first frame):
// title and done of total shown over the game's view (a dark screen, the title, a bar and a count), updated on each call; title NULL hides it. Any thread; the front end switches to its main
// thread and does not block. Nothing is shown without a window
void front_progress(const char *title, long done, long total);
// An app that hosts the game view and has a look of its own (a launcher holding several games) can draw that progress itself: set before the game starts, with a window the hook gets each
// front_progress call's values on the front end's main thread (title NULL when the step ends; the title is valid during the call) and the front end shows no screen of its own.
// NULL (the default): the front end's screen above
extern void (*front_progress_hook)(const char *title, long done, long total);
#include <stdint.h>
#include <stddef.h>
// Text input box (for the software keyboard swkbd): the main thread shows a native input box and the calling thread blocks until the user confirms / cancels.
// All text is UTF-8; max_chars is the maximum character count (0 = unlimited, only a hint for the front end; truncation is done uniformly by the caller hle_swkbd.c in UTF-16 units).
// Confirm returns 1 and writes the result into out (including the terminating 0); cancel returns 0;
// with no window (front_metal_layer() == NULL) nothing is shown and -1 is returned.
int front_text_input(const char *title, const char *sub, const char *guide, const char *initial, int max_chars, char *out, int out_cap);
// Controller applet prompt (hle_hid.c ctrl_support, ctrl_prompt.h; GitHub issue #1640): the game wants min to max players (max <= 0: no maximum) and sees fewer. The main thread shows a
// prompt over the game while controllers join and the calling thread blocks until it closes. 1: done (A or Return with the minimum in, the maximum in, or nobody left to join);
// 0: closed (B, Escape); -1 with no window: nothing shown, the caller answers as the player closing it
int front_ctrl_support(int min, int max);

// The front end's own menu over the running game (hle_oe.c; diagnostics only, the game sees nothing): the iOS front end reports its in-game menu (the gear button's, DmGamepad.m)
// opening and closing, the Mac front end a menu of its menu bar (where = "menu bar"; NULL or "" names nothing). Each change is one log line, "front end: in-game menu open" or
// "... closed after N s"; a repeat of the same state is ignored. Call it on the main thread. dm_front_menu_now: 1 while the menu is open and for half a second after it closes
// (its dismissal is still drawn), from any thread; the present path tags its long frames and its 300-frame windows with it (hle_nvn.c front_ui)
void dm_front_menu_set(int open, const char *where);
int dm_front_menu_now(void);

// Early start of host loading (main.c): reading the NSO / relocation / forced takeover / prefetch start are moved to a background thread, in parallel with the front end (UIKit launch chain, Metal view);
// the dm_main / main called afterwards waits for it to finish. For call timing and preconditions see the comments in main.c (set DM_ROMFS and the other environment variables and the cwd first; arguments identical item by item to those of the later main).
void dm_host_preload_start(int argc, char **argv);
// iOS: names the loaded image that carries the game's embedded module sections (loader.c map_image, nro_pieces), for an app that links them into a framework it dlopens from its signed bundle.
// Set it before dm_host_preload_start, once: the loader reads it on the preload thread and at every later NRO load. Not set, they are read from the executable
void dm_set_game_image_header(const void *mh);
const void *dm_get_game_image_header(void);

// Touchscreen (implemented by the host's hle_touch.c; called by the iOS / Mac front end): whenever the set of touch points changes (down / move / up / cancel) the whole set is pushed once; n = 0 = all lifted.
// id = finger slot number 0–15 (the lowest free slot on down, unchanged until up; used directly as finger_id); x / y = normalized coordinates [0,1) on the output frame, origin at top left.
// The host converts to the panel coordinates the game reads, 1280x720 (x·1280, y·720), and latches short taps (a down and up between two reads is reported at least once). May be called from any thread.
typedef struct { uint32_t id; float x, y; } dm_touch;
void dm_touch_set(const dm_touch *t, int n);
void dm_touch_script(const dm_touch *t, int n);   // scripted touches (DM_KEYS, DM_CTL; hle_hid.c): as dm_touch_set, but never recorded by DM_REC
#ifndef DM_HOST_MOUSE_DEFINED
#define DM_HOST_MOUSE_DEFINED
enum { DM_HOST_MOUSE_LEFT = 1u << 0, DM_HOST_MOUSE_RIGHT = 1u << 1, DM_HOST_MOUSE_MIDDLE = 1u << 2 };
enum {
    DM_HOST_MOUSE_FLAG_ABS = 1u << 0,
    DM_HOST_MOUSE_FLAG_REL = 1u << 1,
    DM_HOST_MOUSE_FLAG_SURFACE = 1u << 2,
    DM_HOST_MOUSE_FLAG_RESET = 1u << 3,
    DM_HOST_MOUSE_FLAG_LEFT_HAND = 1u << 4,
    DM_HOST_MOUSE_FLAG_BOTH_HANDS = 1u << 5,
};
void dm_host_mouse(float nx, float ny, float dx, float dy, int wheel_x, int wheel_y, uint32_t buttons, uint32_t flags);
// Drive a single virtual Joy-Con 2 Jcms optical sensor directly (side 0 = Left, 1 = Right) without affecting the opposite hand or merged Nmouse cursor.
void dm_host_mouse_jcms(int side, float dx, float dy, uint32_t flags);
#endif

// Save not written (called by the host's hle_fs.c; the iOS front end provides a strong implementation of the same name that shows the native prompt "Not enough storage. Progress was not saved"; the default weak implementation only logs).
// Timing: when a save write fails (disk full etc.) within one of the game's save transactions (between two Commits), so that this Commit is refused and the previously committed save is unchanged, it is called once per refused transaction;
// the next transaction that succeeds commits as usual, and the front end need not do any recovery. err = the first failing errno (ENOSPC = 28 means out of space). Called on the game thread; the front end switches to the main thread itself and must not block
void front_save_failed(int err);

// GPU lost (called by the graphics backend, once): mtl_gpu_lost_why() says why. 1: the first command buffer came back MTL4CommandQueueErrorAccessRevoked (nvn_mtl.m gpu_lost_check),
// so macOS runs none of the process's GPU work any more and nothing is drawn again. 2: with work waiting, no GPU work finished for DM_GPU_LOST_S seconds (nvn_mtl.m gpu_watch, a hang).
// 3: a command buffer came back out of GPU memory (gpu_lost_check), and the residency set is emptied at once.
// By then presents have stopped and the game's waits for the GPU are released (from 2 on nothing more is sent to the GPU), so the game runs on with nothing on screen until the front
// end ends it. The Mac front end leaves full screen, says why in an alert and quits with exit status 70; without a window it ends the run as the default weak implementation (nvn_mtl.m)
// does: a FATAL line and an abort. The iOS front end saves and quits: a line in place of the picture, the graceful exit (the cloud save sent, the pipeline archive written), and a note
// at the next launch. Called on Metal's feedback queue or the watchdog's; the front end switches threads itself and must not block
void front_gpu_lost(void);
int mtl_gpu_lost_why(void);   // nvn_mtl.m: 0 not lost, 1 access revoked, 2 no GPU work finished (DM_GPU_LOST_S), 3 GPU memory full

// Offline HTML pages (the web applet's offline pages; hle_web.c): a web view over the game picture (web_apple.m, Mac and iPhone). Called from guest threads; the front end works on its main
// thread. front_web_open: dir = the folder the document path is relative to (an HtmlDocument's html-document), path = the document path with its query, callback = the URL prefix whose
// loading ends the page (exit reason 3, the URL as the last URL), hidden = loaded without being shown until front_web_show. 0 = opened; -1 = no web view (no window): the caller's
// stand-in answers. front_web_send hands the page a content message (its nx "message" event); front_web_close removes the page. The defaults (hle_web.c, weak) have no web view
typedef struct { uint32_t repeat_delay, repeat_pulse; } dm_web_opts;   // key repeat in frames (the argument's SetKeyRepeatFrame); 0 = the browser's default
int front_web_open(const char *dir, const char *path, const char *callback, int hidden, const dm_web_opts *opts);
void front_web_show(void);
void front_web_send(const char *msg, size_t n);
void front_web_close(void);
void front_web_shot(const char *path);
// The front end's reports (any thread): a content message from the page (nx.sendMessage); the page ended (exit reason 0 end, 1 back, 3 callback URL; url NULL = none); it could not be loaded
void dm_web_message(const char *msg, size_t n);
void dm_web_ended(uint32_t reason, const char *url);
void dm_web_failed(const char *why);

// The program an oe::ExecuteProgram or oe::RequestToRelaunchApplication recorded starts at the app's next start (the iOS app, DM_EXEC_OUT, hle_oe.c): called on the guest thread after the record is
// written and before the graceful exit. index = the program, name = its profile's name. The iOS front end names it on screen for about 1.5 s and schedules a local notification that opens the app
// again, when the player allowed notifications (else it asks on screen to open the app again); it returns when the notification is scheduled. With no DM_EXEC_OUT (an app of one program, which asks to start itself again) it asks the player on
// screen to open the app again. The default (hle_oe.c, weak) returns at once
void front_program_handoff(int index, const char *name);
// The save icon (the owner's console touches, X2.0): 1 when a Commit of the game's save went through (hle_fs.c), 2 when the save reached the cloud folder
// (save_sync.c, after a send). Called from the host's threads: the front end only queues its drawing. The default does nothing (the Mac)
void front_save_event(int kind);

// MiiEdit library applet overlay (hle_mii.c): mode 0 = ShowMiiEdit, 1 = AppendMii, 2 = EditAndUpdateMii.
// inout_charinfo points to a 0x58-byte mii_charinfo struct (NULL allowed for mode 0).
// Returns 1 if confirmed (inout_charinfo populated/updated), 0 if cancelled, -1 if headless / no window.
int front_mii_applet(int mode, void *inout_charinfo);
