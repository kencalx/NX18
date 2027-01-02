// ---------- Frame generation (DM_FRAMEGEN, X2.0 item C6; off by default) ----------
// Included by nvn_mtl.m before the display link's delegate. A game at a 30 fps cap on the 60 Hz display link shows 60 pictures a second: on the tick that takes frame n, MetalFX's
// frame interpolator (MTL4FXFrameInterpolator) makes G, the midpoint between frame n-1 and frame n, which goes through the same present pass as every frame (edge smoothing, MetalFX
// or bilinear scaling, Sharpening, picture fit, the touch controls drawn into the frame) onto that tick's drawable; F(n) itself is shown on the next tick, the one the 30 fps hold
// kept before (nvn_framegen.h has the decision and the tick order, t_framegen.c their tests). The interpolator needs depth and motion at the game's render size besides the
// colour. They are copied where NX 18 runs the game's upscaler, into a ring of host textures (fg_cap), so the game can reuse its own:
//   (a) NVN2's DLSS (dlss_eval): its depth and motion textures, motion scale, depth direction and reset, on the MetalFX temporal scaler's path only (the bilinear stand-in means
//       inputs are missing). Motion at the output's size (DLSS without MVLowRes) is left out: the interpolator takes depth and motion of one size;
//   (b) the NDSR networks (DM_GAME_UPSCALER_KEYS, up_mfx_named: agl_ndsr and its _vr / _vr_light variants, the other packs; drawn by the game's shader or by MetalFX with
//       DM_UPSCALER=metalfx): spatial networks, one texture in and one image out, so their push constants give only the input and output rectangles. Of a network's dispatches
//       only its last, the upscale, has them (the others hold floats there): a dispatch whose rectangles are not an upscale is not taken. Ocarina of Time plays with
//       agl_ndsr_vr_light (1536x864 into 2048x1152). The depth is the frame's scene depth found structurally (fg_depth_seen: the last depth attachment drawn this frame that
//       covers the input rectangle with the same shape, reversed when it was cleared to 0); there is no motion, so path (b) generates only with DM_FRAMEGEN_MOTION=zero (zero
//       motion: MetalFX estimates none, so G is close to a blend of the two pictures and ghosts when the camera moves). Host-built motion for it is the open next step.
// The colour is the presented picture F itself, from the present snapshot ring, which DM_FRAMEGEN turns on (mtl_snap_on): the HUD is interpolated with the scene (H0 in
// docs/reference/rendering.md, Frame generation); the interpolator keeps the previous colour itself (requiresPrevColorTexture NO, t_framegen_probe), and its history is
// reset by fg_decide after any frame shown without generation. t_framegen_probe found what this relies on: every colour, depth and motion format NVN games present or
// render with makes an interpolator; motion in input pixels pointing to the previous frame at scale 1 (DLSS's convention, as the MetalFX temporal scaler takes it); the
// content rectangle and offsets inside larger depth and motion textures; and the reset encode and the two after it give the current picture, not a midpoint.
// Not paired with DLSS's temporal scaler (MTLFXFrameInterpolatorDescriptor.scaler): t_framegen_probe found a paired interpolator follows the scaler's last evaluation, which
// here is the next frame's (the game runs a frame ahead of the display link), so its G lands far off the midpoint, at the same GPU time (docs/reference/rendering.md).
// It steps aside (real frames only, no captures, and the 30 Hz link where the 30 fps cap has it) whenever power comes first: thermal state serious or worse, Low Power Mode
// (both until they have been gone 30 s, as the thermal cap's hold; on the Mac, whose host reports neither, the system's own), any rung of the heat ladder (nvn_heat_rung,
// hle_nvn.c: the rungs on, the 30 fps heat hold's included, through their restore waits; Low Power Mode's own 30 fps cause is not one), and the Battery Saver preset
// (DM_PRESET=battery: the launcher sets it before the game starts, and the in-game menu after a preset change).
// With the profile's present repeat (present_repeat: Star Fox, Mario Kart World, Bananza) both run: generated frames take the ticks they are made for, the present repeat every
// tick generation leaves empty (nvn_present_repeat.inc). Only DM_PRESENT_REPEAT=1 in an env file or the launch turns it off altogether (rep_forced, the old behaviour for tests).
// Off (the default) it costs nothing: every hook in nvn_mtl.m asks fg_on(), one cached load, before doing anything; nothing is allocated (the ring, the interpolator, its
// output and command buffers are made on the first capture or generated frame) and no per-frame work runs. On, what it made goes again after FG_IDLE_FRAMES frames without a
// generated frame or a capture, at a memory trim while it is not generating, and going to the background (fg_trim), and is made again when it generates again (the interpolator
// only for a frame that would be generated once it is there). A game that never gives it a capture (DLSS without low-resolution motion, NDSR without DM_FRAMEGEN_MOTION=zero),
// a device without MetalFX's interpolator and an interpolator MetalFX would not make keep the 30 fps cap's 30 Hz link (fg_keeps_60hz). Vitals' fps field says "60 fps,
// 30 rendered" while it produces frames (mtl_framegen_frames, hle_nvn.c vitals_tick). No telemetry: the status line is the log's.
// Switches: DM_FRAMEGEN=1 (0 default); DM_FRAMEGEN_MOTION=zero lets path (b) run on zero motion; DM_FRAMEGEN_JITTER=1 passes DLSS's jitter (the colour the interpolator
// sees is the upscaled, de-jittered picture, so 0 by default); DM_FRAMEGEN_SHOT writes generated frames as PNGs. A status line every 600 frames the link took counts generated
// and real frames by reason, and gives the generated frames' command buffer GPU time (the interpolation and the present pass) as p50 / p95
#include "nvn_framegen.h"
#include "nvn_fg_coreai_pkg.h"
#include "nvn_ane.h"
#ifndef NX_DM_GOV_H
#include "../../host/dm_gov.h"
#endif
#define NX_FG_PRE_HUD_HOOKS 1

#ifndef NX_DM_THERMAL_LEVEL_LINE_DECLARED
#define NX_DM_THERMAL_LEVEL_LINE_DECLARED 1
typedef union { _Atomic int v; char pad[128]; } nx_thermal_level_line_t;
__attribute__((weak)) nx_thermal_level_line_t dm_thermal_level_line_ __attribute__((aligned(128), used)) = {0};
#endif
#ifndef NX_THERMAL_LEVEL_NOW_DEFINED
#define NX_THERMAL_LEVEL_NOW_DEFINED 1
static inline int nx_thermal_level_now(void) {
    int t = atomic_load_explicit(&dm_thermal_level_line_.v, memory_order_relaxed);
    if (t > 0) return t;
    return dm_thermal_now();
}
#endif
static int fg_on(void) {
    static int v = -1; if (v >= 0) return v;
    const char *e = getenv("DM_FRAMEGEN"); v = e && !strcmp(e, "1");
    if (e && *e && strcmp(e, "1") && strcmp(e, "0")) MLOG("[RED] DM_FRAMEGEN=%s: 1 or 0; off", e);
    if (v && rep_forced()) { v = 0; MLOG("frame generation: off, DM_PRESENT_REPEAT=1 (an env file or the launch) runs the present repeat alone"); }
    else if (v && rep_on()) MLOG("frame generation: with the profile's present repeat, which fills the ticks frame generation leaves");
    if (v) MLOG("frame generation (DM_FRAMEGEN=1): at the 30 fps cap on the 60 Hz display link a MetalFX midpoint frame is shown before each game frame; it steps aside for heat, Low Power Mode%s and Battery Saver",
                TARGET_OS_IPHONE ? "" : " (the Mac's own, from NSProcessInfo)");
    return v;
}
static int fg_motion_zero(void) { static int v = -1; if (v < 0) { const char *e = getenv("DM_FRAMEGEN_MOTION"); v = e && !strcmp(e, "zero"); } return v; }
static int fg_host_motion_on(void) {
    static int v = -1; if (v >= 0) return v;
    const char *e = getenv("DM_FRAMEGEN_HOST_MOTION");
    int rc = fg_host_motion_parse(e);
    if (rc < 0) { MLOG("[RED] DM_FRAMEGEN_HOST_MOTION=%s: 1, 0, on, off, or auto; on", e); v = 1; }
    else v = rc;
    if (fg_on() && !v) MLOG("frame generation: host GPU motion estimator disabled (DM_FRAMEGEN_HOST_MOTION=0); using zero motion");
    return v;
}
static int fg_jitter(void) { static int v = -1; if (v < 0) { const char *e = getenv("DM_FRAMEGEN_JITTER"); v = e && atoi(e); } return v; }
static _Atomic int g_fg_mode_eco;       // live-polled DM_FRAMEGEN_MODE=eco (when DM_FRAMEGEN_ECO is unset)
DM_LINE(_Atomic int, g_fg_mode_smfg);   // live-polled DM_FRAMEGEN_MODE=smfg (98 us MetalFG bidirectional warp)
#define g_fg_mode_smfg (g_fg_mode_smfg_line_.g_fg_mode_smfg)
DM_LINE(_Atomic int, g_fg_mode_zfg);    // live-polled DM_FRAMEGEN_MODE=zerofg (1: x2) or zerofg4x (2: x4 Multi C.O.M.B.O.)
#define g_fg_mode_zfg (g_fg_mode_zfg_line_.g_fg_mode_zfg)
static _Atomic int g_fg_mode_120 = -1;  // live-polled DM_FRAMEGEN_MODE 60->120 (-1 uninit, 0 off, 1 on; when DM_FRAMEGEN_120 is unset)
static _Atomic uint64_t g_fg_preset_at; // when power / mode env was last read (t_framegen_dlss clears it to read them again at once)
static int fg_power_why(void);
static inline int fg_mode_default_120(void) { return (!DM_GAME_FPS_TARGET && !DM_GAME_PRESENT_CHOICE) || DM_GAME_FPS_TARGET == 60 || DM_GAME_PRESENT_CHOICE == 2; }
static inline int fg_mode_is_120(const char *m) {
    if (!m || !*m) return fg_mode_default_120();
    return fg_120_allowed(NULL, m, !DM_GAME_FPS_TARGET && !DM_GAME_PRESENT_CHOICE);
}
static int fg_120_env(void) {   // -1 unset, 0 explicit off, 1 explicit on
    static int v = -2; if (v >= -1) return v;
    const char *e = getenv("DM_FRAMEGEN_120");
    if (e && *e) {
        v = !strcmp(e, "1");
        if (strcmp(e, "1") && strcmp(e, "0")) MLOG("[RED] DM_FRAMEGEN_120=%s: 1 or 0; off", e);
        if (v && fg_on()) MLOG("frame generation (DM_FRAMEGEN_120=1): 60 -> 120 Hz ProMotion frame generation enabled on 120 Hz displays");
    } else {
        v = -1;
        const char *m = getenv("DM_FRAMEGEN_MODE");
        if (m && *m && strcmp(m, "eco") && strcmp(m, "60") && strcmp(m, "120") && strcmp(m, "smfg") && strcmp(m, "zerofg") && strcmp(m, "zerofg4x")) {
            MLOG("[RED] DM_FRAMEGEN_MODE=%s: eco, 60, 120, smfg, zerofg or zerofg4x; 60", m);
        }
        if (m && !strcmp(m, "smfg")) {
            atomic_store_explicit(&g_fg_mode_smfg, 1, memory_order_relaxed);
            if (fg_on()) MLOG("frame generation (DM_FRAMEGEN_MODE=smfg): MetalFG SMFG 1.3 bidirectional warp + OpenFG static-UI mask enabled");
        }
        if (m && (!strcmp(m, "zerofg") || !strcmp(m, "zerofg4x"))) {
            int zm = !strcmp(m, "zerofg4x") ? 2 : 1;
            atomic_store_explicit(&g_fg_mode_zfg, zm, memory_order_relaxed);
            if (fg_on()) MLOG("frame generation (DM_FRAMEGEN_MODE=%s): ZeroFG 1.4 color-only %s enabled", m, zm == 2 ? "x4 Multi C.O.M.B.O. (30 -> 120 Hz)" : "x2");
        }
        int init120 = fg_mode_is_120(m);
        int expected = -1;
        if (atomic_compare_exchange_strong_explicit(&g_fg_mode_120, &expected, init120, memory_order_relaxed, memory_order_relaxed) && init120 && fg_on()) {
            MLOG("frame generation (DM_FRAMEGEN_MODE): 60 -> 120 Hz ProMotion frame generation enabled on 120 Hz displays");
        }
    }
    return v;
}
static int fg_120_on(void) {
    int ev = fg_120_env();
    if (ev >= 0) return ev;
    uint64_t t = now_ns(), at = atomic_load_explicit(&g_fg_preset_at, memory_order_relaxed);
    if (atomic_load_explicit(&g_fg_mode_120, memory_order_relaxed) < 0 || !at || (t >= at && t - at >= 1000000000ull)) {
        (void)fg_power_why();
    }
    return atomic_load_explicit(&g_fg_mode_120, memory_order_relaxed) > 0;
}
static int fg_eco_env(void) {   // -1 unset, 0 explicit off, 1 explicit on
    static int v = -2; if (v >= -1) return v;
    const char *e = getenv("DM_FRAMEGEN_ECO");
    if (e && *e) {
        v = !strcmp(e, "1");
        if (strcmp(e, "1") && strcmp(e, "0")) MLOG("[RED] DM_FRAMEGEN_ECO=%s: 1 or 0; off", e);
        if (v && fg_on()) MLOG("frame generation (DM_FRAMEGEN_ECO=1): Eco-60 low-power mode enabled (keeps 30 -> 60 in Battery Saver, Low Power Mode, and mild warmth; steps aside on serious/critical heat or R4)");
    } else {
        v = -1;
        const char *m = getenv("DM_FRAMEGEN_MODE");
        if (m && !strcmp(m, "eco")) {
            atomic_store_explicit(&g_fg_mode_eco, 1, memory_order_relaxed);
            if (fg_on()) MLOG("frame generation (DM_FRAMEGEN_MODE=eco): Eco-60 low-power mode enabled (keeps 30 -> 60 in Battery Saver, Low Power Mode, and mild warmth; steps aside on serious/critical heat or R4)");
        }
    }
    return v;
}
static int fg_eco_on(void) { int ev = fg_eco_env(); return ev >= 0 ? ev : atomic_load_explicit(&g_fg_mode_eco, memory_order_relaxed); }
static int fg_smfg_on(void) { (void)fg_120_env(); return atomic_load_explicit(&g_fg_mode_smfg, memory_order_relaxed); }
static int fg_zfg_mode(void) {
    (void)fg_120_env();
    uint64_t t = now_ns(), at = atomic_load_explicit(&g_fg_preset_at, memory_order_relaxed);
    if (!at || (t >= at && t - at >= 1000000000ull)) (void)fg_power_why();
    return atomic_load_explicit(&g_fg_mode_zfg, memory_order_relaxed);
}
static int fg_zfg_on(void) { return fg_zfg_mode() > 0; }
static int fg_zfg_4x_on(void) { return fg_zfg_mode() == 2 && front_screen_capable_fps() >= 120; }
static void fg_vel_scale(float *sx, float *sy) {
    static int init; static float vx = 1.0f, vy = 1.0f;
    if (!init) {
        init = 1;
        const char *e = getenv("DM_FRAMEGEN_VEL_SCALE");
        int rc = fg_vel_scale_parse(e, &vx, &vy);
        if (rc < 0) MLOG("[RED] DM_FRAMEGEN_VEL_SCALE=%s: expected sx,sy or s; using 1, 1", e);
        else if (rc > 0) MLOG("frame generation: velocity buffer motion scale %g, %g (DM_FRAMEGEN_VEL_SCALE)", vx, vy);
    }
    *sx = vx; *sy = vy;
}
static int fg_supported(void) {
    if (fg_zfg_on()) return g_dev != nil;
    static int v = -1; if (v < 0) v = g_dev && [MTLFXFrameInterpolatorDescriptor supportsMetal4FX:g_dev]; return v;
}
static _Atomic int g_fg_hold;   // a hold of the caller's (the tests' stand-in for the in-game menu); the front end's menu is dm_front_menu_now
void mtl_framegen_hold(int on) { atomic_store(&g_fg_hold, on != 0); }
int dm_movie_playing(void);   // hle_movie.c: the SDK's movie library or an nn::codec video decoder handed out a picture in the last half second
int dm_low_power_now(void);     // hle_nvn.c's weak 0 (the Mac), front_ios.m: Low Power Mode on
int nvn_heat_rung(void);   // hle_nvn.c: the heat ladder's rungs on (0: none), from the ladder (nvn_heat.h); no weak stand-in, as 31 graphics tests compile both files as one
int front_screen_capable_fps(void);   // nvn_mtl.m weak / front_mac.m: the screen's native refresh rate capability (for DM_FRAMEGEN_120)
static int g_link_mode;   // defined with the display link below
// Power first: FG_THERMAL (heat, Low Power Mode, a rung of the heat ladder), FG_BATTERY (the Battery Saver preset), FG_OFF (the player turned it off in game), 0 when generation may run. Asked on the display link's thread
// at each frame it takes and on the present thread at each link_sync, only while frame generation is on. A reader of its own, with no side effects: the thermal state and Low
// Power Mode (front_ios.m; the Mac's host reports neither, hle_nvn.c's weak -1 and 0, so there the system's own from NSProcessInfo) and the launcher's preset (DM_PRESET, copied
// under the in-game menu's lock, front_env_copy: the menu writes it after a preset change in game) are read once a second. Heat (serious or worse) or Low Power Mode keeps it
// aside until both have been gone g_fg_calm_ns, the thermal cap's own 30 s, so a thermal state at the edge does not turn it on and off. The thermal cap's hold itself is not
// sampled (hle_nvn.c thermal_capped logs and reports a hold, also for a game the host does not pace); the heat ladder's rungs are read at each call (nvn_heat_rung, one
// relaxed load of what the ladder's last 1 s sample published), so it stays aside through a rung's restore wait, the heat hold's backed-off calm included
static uint64_t g_fg_calm_ns = 30000000000ull;   // t_framegen_dlss shortens it
static _Atomic uint64_t g_fg_hot_ns, g_fg_hot_serious_ns;   // the last read that found heat or Low Power Mode (0: none); serious/critical heat only (Eco-60)
static _Atomic int g_fg_th, g_fg_lp;
static _Atomic int g_fg_battery, g_fg_heat_said, g_fg_power;   // the preset's answer; the heat line said; fg_power_why's last answer (no captures while it steps aside: fg_cap_wanted)
static _Atomic int g_fg_hot_lpm;   // the last read that found heat or Low Power Mode found Low Power Mode alone (the in-game menu's words, mtl_framegen_why)
// The player's Frame generation row turned off in the in-game menu (GameMenu.swift sets DM_FRAMEGEN=0 under its lock, dm_setting_env): it steps aside as for Battery Saver (FG_OFF),
// read with the preset once a second; on again, it is back within a second. A start with it off has fg_on() 0 and nothing here runs: turning it on in game waits for the next start
static _Atomic int g_fg_player_off;
static int fg_power_why(void) {
    uint64_t t = now_ns(), at = atomic_load_explicit(&g_fg_preset_at, memory_order_relaxed);
    if (!at || t - at >= 1000000000ull) {
        atomic_store_explicit(&g_fg_preset_at, t, memory_order_relaxed);
        int th = nx_thermal_level_now(), lp = dm_low_power_now();
        if (th < 0) { NSProcessInfo *pi = NSProcessInfo.processInfo; th = (int)pi.thermalState; lp = lp || pi.lowPowerModeEnabled; }   // the Mac
        atomic_store_explicit(&g_fg_th, th, memory_order_relaxed);
        atomic_store_explicit(&g_fg_lp, lp, memory_order_relaxed);
        if (th >= 2) atomic_store_explicit(&g_fg_hot_serious_ns, t, memory_order_relaxed);
        if (th >= 2 || lp) { atomic_store_explicit(&g_fg_hot_ns, t, memory_order_relaxed); atomic_store_explicit(&g_fg_hot_lpm, th < 2, memory_order_relaxed); }
        char e[16], me_buf[16];
        int has_m = front_env_copy("DM_FRAMEGEN_MODE", me_buf, sizeof me_buf);
        atomic_store_explicit(&g_fg_mode_smfg, has_m && !strcmp(me_buf, "smfg"), memory_order_relaxed);
        int zm = (has_m && !strcmp(me_buf, "zerofg4x")) ? 2 : (has_m && !strcmp(me_buf, "zerofg")) ? 1 : 0;
        atomic_store_explicit(&g_fg_mode_zfg, zm, memory_order_relaxed);
        if (fg_eco_env() < 0) {
            int me = has_m && !strcmp(me_buf, "eco");
            atomic_store_explicit(&g_fg_mode_eco, me, memory_order_relaxed);
        }
        if (fg_120_env() < 0) {
            int m120 = fg_mode_is_120(has_m ? me_buf : NULL);
            if (atomic_exchange_explicit(&g_fg_mode_120, m120, memory_order_relaxed) != m120 && fg_on()) {
                MLOG("frame generation (DM_FRAMEGEN_MODE): 60 -> 120 Hz ProMotion %s", m120 ? "enabled" : "disabled");
            }
        }
        int eco_now = fg_eco_on();
        int b = front_env_copy("DM_PRESET", e, sizeof e) && !strcmp(e, "battery");
        if (atomic_exchange_explicit(&g_fg_battery, b, memory_order_relaxed) != b) {
            if (!eco_now) MLOG("frame generation: %s (DM_PRESET)", b ? "steps aside for the Battery Saver preset" : "back, the preset is no longer Battery Saver");
            else if (b) MLOG("frame generation: Battery Saver preset active (Eco-60 stays on)");
        }
        int off = front_env_copy("DM_FRAMEGEN", e, sizeof e) && strcmp(e, "1");   // unset (a test's stand-in) is not off: fg_on() said on
        if (atomic_exchange_explicit(&g_fg_player_off, off, memory_order_relaxed) != off) MLOG("frame generation: %s (the in-game menu, DM_FRAMEGEN)", off ? "turned off: real frames only" : "back on");
    }
    int player_off = atomic_load_explicit(&g_fg_player_off, memory_order_relaxed);
    if (player_off) { atomic_store_explicit(&g_fg_power, FG_OFF, memory_order_relaxed); return FG_OFF; }
    int eco = fg_eco_on();
    int th = atomic_load_explicit(&g_fg_th, memory_order_relaxed), lp = atomic_load_explicit(&g_fg_lp, memory_order_relaxed);
    int rung = nvn_heat_rung(), battery = atomic_load_explicit(&g_fg_battery, memory_order_relaxed);
    // Thermal-smart Fair / R1 preference: shift non-Eco FrameGen into Eco/ANE mode on rung == 1 (mild heat) instead of shutting off 120 Hz interpolation.
    int eff_eco = eco || (rung == 1 && th < 2 && !lp && !battery);
    uint64_t hot = atomic_load_explicit(eff_eco ? &g_fg_hot_serious_ns : &g_fg_hot_ns, memory_order_relaxed);
    int hot_calm = hot && (t <= hot || t - hot < g_fg_calm_ns);
    int why = fg_eco_power_why(0, eff_eco, th, lp, rung, hot_calm, battery);
    int heat = fg_eco_power_why(0, eff_eco, th, lp, rung, hot_calm, 0) == FG_THERMAL;
    if (atomic_exchange_explicit(&g_fg_heat_said, heat, memory_order_relaxed) != heat) {
        if (heat) MLOG("frame generation: steps aside for %s", (eff_eco ? rung >= 4 : rung > 0) ? "a rung of the heat ladder" : eff_eco ? "serious or critical heat" : "heat or Low Power Mode");
        else MLOG("frame generation: back, no rung of the heat ladder and no %s for %g s", eff_eco ? "serious heat" : "heat or Low Power Mode", g_fg_calm_ns / 1e9);
    }
    atomic_store_explicit(&g_fg_power, why, memory_order_relaxed);
    return why;
}

// ---- the capture ring (written on the submit thread at the upscale, read on the display link's thread) ----
enum { FG_RING = 4, FG_PATH_DLSS = 1, FG_PATH_NDSR = 2, FG_PATH_PRESENT = 3 };
typedef struct {
    id<MTLTexture> dep, mot;      // the copies the interpolator reads (mot: the zero-motion texture on path (b))
    id<MTLTexture> ring_mot;      // the slot's own motion texture (kept while the slot holds zero motion)
    id<MTLTexture> scene_col;     // Mode H1 pre-HUD scene colour snapshot S_n (pooled in ring_scene_col)
    id<MTLTexture> ring_scene_col;
    uint8_t has_scene_col;        // 1 when scene_col holds a valid pre-HUD snapshot for this capture
    NSUInteger cw, ch, dox, doy, mox, moy, iw, ih;   // content size and its corners in the depth and motion textures; the interpolator's input size
    float mvx, mvy, jx, jy;
    int rev, reset, path, busy, is_zero_mot;   // busy: the display link is encoding a generated frame from this slot (a capture skips it)
    uint64_t v;                   // the capture's version (g_fg_cap_v), 0 = empty
    NSUInteger key[6];            // depth and motion formats, input size, path: the interpolator's inputs
} fg_cap;
static fg_cap g_fg_cap[FG_RING];
static os_unfair_lock g_fg_lk = OS_UNFAIR_LOCK_INIT;
static __strong id<MTLTexture> g_fg_prehud_target;   // active ow x oh post-upscale / post-tonemap canvas awaiting pre-HUD snap; under g_fg_lk
static NSUInteger g_fg_prehud_w, g_fg_prehud_h;
static uint64_t g_fg_prehud_frame;
static uint8_t g_fg_prehud_snapped;
static _Atomic uint64_t g_fg_cap_v, g_fg_cap_used;   // the newest capture (present_enqueue attaches it to the frame's present) and the last one consumed by present_enqueue
static inline int fg_has_new_capture(void) { return atomic_load(&g_fg_cap_v) != atomic_load(&g_fg_cap_used); }
static inline int fg_has_dlss_capture(void) {
    uint64_t v = atomic_load(&g_fg_cap_v);
    if (v == atomic_load(&g_fg_cap_used)) return 0;
    os_unfair_lock_lock(&g_fg_lk);
    fg_cap *s = &g_fg_cap[v % FG_RING];
    int ok = s->v == v && s->path == FG_PATH_DLSS;
    os_unfair_lock_unlock(&g_fg_lk);
    return ok;
}
static uint64_t g_fg_cap_skipped;
enum { FG_IDLE_FRAMES = 300 };   // frames without a generated frame (the display link's) or without a capture (the submit thread's) before what they use goes: 10 s at 30 fps
static uint64_t g_fg_idle_frames = FG_IDLE_FRAMES;   // t_framegen_dlss lowers it
static inline uint64_t fg_idle_frames_limit(void) {
    uint64_t lim = g_fg_idle_frames;
    uint32_t av = dm_gov_avail_mb();
    if (av > 0u && av < 2200u && lim > 60ull) lim = 60ull;
    return lim;
}
static _Atomic int g_fg_fps30 = 1;   // link_sync: the 30 fps cap is in force, and not in variable-refresh fullscreen's 30 Hz fallback (1 until it says: the tests call no link_sync)
static _Atomic int g_fg_captured;    // a capture was made this run: the game's upscaler gives generation its depth and motion (fg_keeps_60hz)
// Whether an upscale is captured: not while generation steps aside for power, away from the 30 fps cap or in its variable-refresh fallback to the 30 Hz link (link_sync), or
// without MetalFX's interpolator, where nothing would be generated from it (each capture is two copies at the game's render size). The first frame back captures again; its
// generated frame resets the interpolator's history (fg_decide)
static int fg_ane_active_wanted(void) __attribute__((unused));
static inline int fg_vrr_mid_target(int tgt) {
    (void)tgt;
    return 0;
}
static int fg_cap_wanted(void) {
    if (fg_zfg_on()) return 0;   // ZeroFG 1.4 is 100% color-only; skip depth/motion capture copies on the submit thread
    return fg_supported() && (atomic_load_explicit(&g_fg_fps30, memory_order_relaxed) || fg_vrr_mid_target(mtl_fps_target())) && !atomic_load_explicit(&g_fg_power, memory_order_relaxed);
}
static void fg_cap_idle(void);   // an upscale not captured (below)
static uint64_t g_fg_cap_idle_n, g_fg_cap_idle_frame;   // submit thread: frames in a row whose upscale was not captured, and the last of them
static id<MTLTexture> g_fg_zero;   // the zero-motion texture (path (b)); submit thread
// A ring texture shaped like src (2D, its format, usage and level-0 size); the old one goes once the GPU is past the submissions that may still use it
static id<MTLTexture> fg_ring_tex_ex(id<MTLTexture> old, MTLPixelFormat pf, NSUInteger w, NSUInteger h, MTLTextureUsage usage, const char *what) {
    if (old && old.pixelFormat == pf && old.width == w && old.height == h && (old.usage & usage) == usage) return old;
    if (old) defer_obj_release(old);
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:pf width:w height:h mipmapped:NO];
    d.storageMode = MTLStorageModePrivate; d.usage = usage;
    id<MTLTexture> t = [g_dev newTextureWithDescriptor:d];
    if (!t) { RED_ONCE(176, "frame generation: no %lux%lu %s texture of format %lu", (unsigned long)w, (unsigned long)h, what, (unsigned long)pf); return nil; }
    t.label = [NSString stringWithFormat:@"framegen %s", what]; res_add(t); res_commit();
    return t;
}
static id<MTLTexture> fg_ring_tex(id<MTLTexture> old, MTLPixelFormat pf, NSUInteger w, NSUInteger h, const char *what) {
    return fg_ring_tex_ex(old, pf, w, h, MTLTextureUsageShaderRead, what);
}
// Lazily-compiled compute pass that resamples output-resolution DLSS motion vectors (!(flags & MV_LOW_RES)) down to the input size (iw x ih RG16Float)
typedef struct {
    float mox, moy, sx, sy, inv_sw, inv_sh;
    uint32_t iw, ih;
    float min_u, min_v, max_u, max_v;
} fg_rs_params;
static id<MTLComputePipelineState> g_fg_rs_pso;
static id<MTL4ArgumentTable> g_fg_rs_at, g_fg_rs_pat;   // submit-thread and present-thread argument tables
static id<MTLSamplerState> g_fg_rs_samp;
static id<MTLBuffer> g_fg_rs_pbuf;   // FG_RING * 256-byte shared param ring for fg_capture_present resampling
static pthread_mutex_t g_fg_rs_mu = PTHREAD_MUTEX_INITIALIZER;
static _Atomic int g_fg_rs_state;   // 0 uninit, 1 ok, 2 failed
static int fg_resample_motion_init(void) {
    int st = atomic_load_explicit(&g_fg_rs_state, memory_order_acquire);
    if (st) return st == 1;
    if (!g_dev) return 0;
    pthread_mutex_lock(&g_fg_rs_mu);
    st = atomic_load_explicit(&g_fg_rs_state, memory_order_relaxed);
    if (st) { pthread_mutex_unlock(&g_fg_rs_mu); return st == 1; }
    NSError *e = nil;
    id<MTLLibrary> lib = host_msl_lib(g_dev, "framegen", &e);
    id<MTL4Compiler> comp = mtl_comp4();
    id<MTLComputePipelineState> pso = (lib && comp) ? host_msl_cps_simd(comp, lib, @"fg_resample_motion", nil, &e) : nil;
    MTL4ArgumentTableDescriptor *ad = [MTL4ArgumentTableDescriptor new];
    ad.maxTextureBindCount = 2; ad.maxSamplerStateBindCount = 1; ad.maxBufferBindCount = 1; ad.initializeBindings = YES;
    id<MTL4ArgumentTable> at = pso ? [g_dev newArgumentTableWithDescriptor:ad error:&e] : nil;
    id<MTL4ArgumentTable> pat = at ? [g_dev newArgumentTableWithDescriptor:ad error:&e] : nil;
    MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new];
    sd.minFilter = sd.magFilter = MTLSamplerMinMagFilterNearest;
    sd.sAddressMode = sd.tAddressMode = MTLSamplerAddressModeClampToEdge;
    sd.supportArgumentBuffers = YES;
    id<MTLSamplerState> samp = pat ? [g_dev newSamplerStateWithDescriptor:sd] : nil;
    id<MTLBuffer> pbuf = samp ? [g_dev newBufferWithLength:FG_RING * 256 options:MTLResourceStorageModeShared] : nil;
    if (!pso || !at || !pat || !samp || !pbuf) {
        atomic_store_explicit(&g_fg_rs_state, 2, memory_order_release);
        pthread_mutex_unlock(&g_fg_rs_mu);
        MLOG("[RED] frame generation: cannot create fg_resample_motion compute pipeline: %s", e ? e.localizedDescription.UTF8String : "no error given");
        return 0;
    }
    pbuf.label = @"framegen resample params"; res_add(pbuf); res_commit();
    g_fg_rs_pso = pso; g_fg_rs_at = at; g_fg_rs_pat = pat; g_fg_rs_samp = samp; g_fg_rs_pbuf = pbuf;
    atomic_store_explicit(&g_fg_rs_state, 1, memory_order_release);
    pthread_mutex_unlock(&g_fg_rs_mu);
    return 1;
}
// A zero motion texture (RG16F) of at least w x h, made once in shared memory (Apple GPUs) and filled by the CPU
static id<MTLTexture> fg_zero_motion(NSUInteger w, NSUInteger h) {
    os_unfair_lock_lock(&g_fg_lk);
    id<MTLTexture> z = g_fg_zero;
    os_unfair_lock_unlock(&g_fg_lk);
    if (z && z.width >= w && z.height >= h) return z;
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRG16Float width:w height:h mipmapped:NO];
    d.storageMode = MTLStorageModeShared; d.usage = MTLTextureUsageShaderRead;
    id<MTLTexture> nz = [g_dev newTextureWithDescriptor:d]; if (!nz) return nil;
    void *zeros = calloc(w * h, 4);
    if (!zeros) return nil;
    [nz replaceRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0 withBytes:zeros bytesPerRow:w * 4]; free(zeros);
    nz.label = @"framegen zero motion"; res_add(nz); res_commit();
    os_unfair_lock_lock(&g_fg_lk);
    id<MTLTexture> old = g_fg_zero;
    g_fg_zero = nz;
    os_unfair_lock_unlock(&g_fg_lk);
    if (old) defer_obj_release(old);
    return nz;
}
// Copy the frame's depth (and motion, nil for zero motion; when rs_ow/rs_oh > 0, resample full-res motion [mofs, rs_ow x rs_oh] into cw x ch RG16F) into the next ring slot
static void fg_capture_ex(int path, id<MTLTexture> dep, id<MTLTexture> mot, NSUInteger cw, NSUInteger ch, const NSUInteger dofs[2], const NSUInteger mofs[2], float mvx, float mvy, float jx, float jy, int rev, int reset, NSUInteger rs_ow, NSUInteger rs_oh) {
    if (!dep || dep.sampleCount != 1 || (dep.textureType != MTLTextureType2D && dep.textureType != MTLTextureType2DArray)) return;
    if (mot && (mot.sampleCount != 1 || (mot.textureType != MTLTextureType2D && mot.textureType != MTLTextureType2DArray))) return;
    int resample = mot != nil && rs_ow > 0 && rs_oh > 0;
    if (resample) {
        if (!cw || !ch || mot.textureType != MTLTextureType2D || !(mot.usage & MTLTextureUsageShaderRead) || mofs[0] + rs_ow > mot.width || mofs[1] + rs_oh > mot.height) return;
        if (!fg_resample_motion_init()) return;
    }
    uint64_t v = atomic_load(&g_fg_cap_v) + 1; fg_cap *s = &g_fg_cap[v % FG_RING];
    id<MTLTexture> old_dep = nil, old_mot = nil;
    os_unfair_lock_lock(&g_fg_lk);
    int busy = s->busy;
    if (!busy) { s->v = 0; old_dep = s->dep; old_mot = s->ring_mot; s->dep = nil; s->mot = nil; s->ring_mot = nil; s->scene_col = nil; s->has_scene_col = 0; }
    os_unfair_lock_unlock(&g_fg_lk);   // emptied while it is refilled: a frame still pointing at it is stale
    if (busy) { g_fg_cap_skipped++; return; }
    id<MTLTexture> d = fg_ring_tex(old_dep, dep.pixelFormat, dep.width, dep.height, "depth");
    id<MTLTexture> m = resample ? fg_ring_tex_ex(old_mot, MTLPixelFormatRG16Float, cw, ch, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite, "motion")
                                : mot ? fg_ring_tex(old_mot, mot.pixelFormat, mot.width, mot.height, "motion") : fg_zero_motion(dep.width, dep.height);
    if (!d || !m) {
        if (d) defer_obj_release(d);
        if (mot && m) defer_obj_release(m);
        if (!mot && old_mot) defer_obj_release(old_mot);
        return;
    }
    id<MTLBuffer> pb = nil; size_t po = 0;
    if (resample) {
        po = arena_alloc(sizeof(fg_rs_params), &pb);
        if (!pb) { defer_obj_release(d); defer_obj_release(m); return; }
    }
    rp_end();
    enc_b_copy_texture(blit(), dep, 0, 0, MTLOriginMake(0, 0, 0), MTLSizeMake(dep.width, dep.height, 1), d, 0, 0, MTLOriginMake(0, 0, 0));
    if (mot && !resample) enc_b_copy_texture(blit(), mot, 0, 0, MTLOriginMake(0, 0, 0), MTLSizeMake(mot.width, mot.height, 1), m, 0, 0, MTLOriginMake(0, 0, 0));
    if (g_blit) { enc_b_end(g_blit); g_blit = nil; }
    if (resample) {
        fg_rs_params *p = (fg_rs_params *)((uint8_t *)pb.contents + po);
        float inv_sw = 1.0f / (float)mot.width, inv_sh = 1.0f / (float)mot.height;
        *p = (fg_rs_params){
            .mox = (float)mofs[0], .moy = (float)mofs[1],
            .sx = (float)rs_ow / (float)cw, .sy = (float)rs_oh / (float)ch,
            .inv_sw = inv_sw, .inv_sh = inv_sh,
            .iw = (uint32_t)cw, .ih = (uint32_t)ch,
            .min_u = ((float)mofs[0] + 0.5f) * inv_sw, .min_v = ((float)mofs[1] + 0.5f) * inv_sh,
            .max_u = ((float)mofs[0] + (float)rs_ow - 0.5f) * inv_sw, .max_v = ((float)mofs[1] + (float)rs_oh - 0.5f) * inv_sh,
        };
        MTL4VisibilityOptions vis = resource_vis();
        id<MTLComputePipelineState> pso = g_fg_rs_pso; id<MTL4ArgumentTable> at = g_fg_rs_at; id<MTLSamplerState> samp = g_fg_rs_samp;
        NSUInteger rw = cw, rh = ch, tw = 16, th = 16;
        if (tw * th > pso.maxTotalThreadsPerThreadgroup) { tw = 8; th = 8; }
        rec_cb_block(g_cb, ^(id<MTL4CommandBuffer> cb) {
            id<MTL4ComputeCommandEncoder> ce = [cb computeCommandEncoder];
            [ce barrierAfterQueueStages:MTLStageAll beforeStages:MTLStageDispatch visibilityOptions:vis];
            [ce setComputePipelineState:pso];
            [ce setArgumentTable:at];
            [at setTexture:mot.gpuResourceID atIndex:0];
            [at setTexture:m.gpuResourceID atIndex:1];
            [at setSamplerState:samp.gpuResourceID atIndex:0];
            [at setAddress:pb.gpuAddress + po atIndex:0];
            [ce dispatchThreadgroups:MTLSizeMake((rw + tw - 1) / tw, (rh + th - 1) / th, 1) threadsPerThreadgroup:MTLSizeMake(tw, th, 1)];
            [ce barrierAfterStages:MTLStageDispatch beforeQueueStages:MTLStageAll visibilityOptions:MTL4VisibilityOptionDevice];
            [ce endEncoding];
        });
        atomic_store_explicit(&g_last_end_relaxed, 0, memory_order_relaxed);
    }
    NSUInteger iw = MIN(d.width, m.width), ih = MIN(d.height, m.height);
    os_unfair_lock_lock(&g_fg_lk);
    s->dep = d; s->mot = m; s->ring_mot = mot ? m : old_mot; s->is_zero_mot = (mot == nil);
    s->scene_col = nil; s->has_scene_col = 0;
    s->cw = MIN(cw, iw); s->ch = MIN(ch, ih); s->dox = dofs[0]; s->doy = dofs[1]; s->mox = (mot && !resample) ? mofs[0] : 0; s->moy = (mot && !resample) ? mofs[1] : 0;
    s->iw = iw; s->ih = ih; s->mvx = mvx; s->mvy = mvy; s->jx = jx; s->jy = jy; s->rev = rev; s->reset = reset; s->path = path; s->v = v;
    NSUInteger key[6] = {d.pixelFormat, m.pixelFormat, iw, ih, (NSUInteger)path, 0}; memcpy(s->key, key, sizeof key);
    os_unfair_lock_unlock(&g_fg_lk);
    atomic_store(&g_fg_cap_v, v); atomic_store_explicit(&g_fg_captured, 1, memory_order_relaxed); g_fg_cap_idle_n = 0;
    static int said[4]; if (!said[path]++) MLOG("frame generation: first capture on the %s path, depth %lux%lu format %lu, motion %lux%lu format %lu%s, content %lux%lu, motion scale %g, %g, depth %s",
        path == FG_PATH_DLSS ? "DLSS" : path == FG_PATH_NDSR ? "NDSR" : "present", (unsigned long)dep.width, (unsigned long)dep.height, (unsigned long)dep.pixelFormat, (unsigned long)m.width, (unsigned long)m.height,
        (unsigned long)m.pixelFormat, resample ? " (resampled)" : mot ? "" : " (zero motion)", (unsigned long)cw, (unsigned long)ch, mvx, mvy, rev ? "reversed" : "forward");
}
static void fg_capture(int path, id<MTLTexture> dep, id<MTLTexture> mot, NSUInteger cw, NSUInteger ch, const NSUInteger dofs[2], const NSUInteger mofs[2], float mvx, float mvy, float jx, float jy, int rev, int reset) {
    fg_capture_ex(path, dep, mot, cw, ch, dofs, mofs, mvx, mvy, jx, jy, rev, reset, 0, 0);
}
// Mode H1 pre-HUD separation hooks (NX_FG_PRE_HUD_HOOKS): track the post-upscale / post-tonemap canvas and snapshot the HUD-free scene S_n into the current capture slot's pooled Private scene_col right before the first alpha-blended / sub-viewport 2D HUD draw.
static inline int fg_prehud_valid_tex(id<MTLTexture> t) {
    return t != nil && t.textureType == MTLTextureType2D && t.sampleCount == 1 && !mtl_fmt_depth(t.pixelFormat) && t.width >= 320 && t.height >= 180;
}
static void __attribute__((unused)) nx_fg_note_upscale_out_cb(id<MTL4CommandBuffer> cb, id<MTLTexture> out) {
    if (!fg_on() || !fg_cap_wanted() || !fg_prehud_valid_tex(out)) return;
    uint64_t f = atomic_load(&g_cur_frame);
    uint64_t v = atomic_load(&g_fg_cap_v);
    id<MTLTexture> old_sc = nil;
    int can_snap = 0;
    os_unfair_lock_lock(&g_fg_lk);
    g_fg_prehud_target = out;
    g_fg_prehud_w = out.width;
    g_fg_prehud_h = out.height;
    g_fg_prehud_frame = f;
    g_fg_prehud_snapped = 0;
    if (cb && v && v != atomic_load(&g_fg_cap_used)) {
        fg_cap *s = &g_fg_cap[v % FG_RING];
        if (s->v == v && !s->busy) {
            old_sc = s->ring_scene_col;
            s->ring_scene_col = nil;
            s->scene_col = nil;
            s->has_scene_col = 0;
            can_snap = 1;
        }
    }
    os_unfair_lock_unlock(&g_fg_lk);
    if (!can_snap) return;
    id<MTLTexture> sc = fg_ring_tex_ex(old_sc, out.pixelFormat, out.width, out.height,
                                       MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget, "scene color");
    if (!sc) return;
    id<MTL4ComputeCommandEncoder> ce = [cb computeCommandEncoder];
    if (!ce) { defer_obj_release(sc); return; }
    [ce barrierAfterQueueStages:MTLStageAll beforeStages:MTLStageBlit visibilityOptions:resource_vis()];
    [ce copyFromTexture:out sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
             sourceSize:MTLSizeMake(out.width, out.height, 1)
              toTexture:sc destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
    [ce barrierAfterStages:MTLStageBlit beforeQueueStages:MTLStageAll visibilityOptions:MTL4VisibilityOptionDevice];
    [ce endEncoding];
    os_unfair_lock_lock(&g_fg_lk);
    fg_cap *s = &g_fg_cap[v % FG_RING];
    if (s->v == v && !s->busy) {
        s->ring_scene_col = sc;
        s->scene_col = sc;
        s->has_scene_col = 1;
    } else {
        os_unfair_lock_unlock(&g_fg_lk);
        defer_obj_release(sc);
        return;
    }
    os_unfair_lock_unlock(&g_fg_lk);
}
static void __attribute__((unused)) nx_fg_note_upscale_out(id<MTLTexture> out) {
    nx_fg_note_upscale_out_cb(nil, out);
}
static void __attribute__((unused)) nx_fg_note_full_overwrite(id<MTLTexture> target) {
    if (!fg_on() || !fg_cap_wanted() || !fg_prehud_valid_tex(target)) return;
    uint64_t f = atomic_load(&g_cur_frame);
    os_unfair_lock_lock(&g_fg_lk);
    if ((g_fg_prehud_w == target.width && g_fg_prehud_h == target.height) || (!g_fg_prehud_w && fg_has_new_capture())) {
        g_fg_prehud_target = target;
        g_fg_prehud_w = target.width;
        g_fg_prehud_h = target.height;
        g_fg_prehud_frame = f;
        g_fg_prehud_snapped = 0;
    }
    os_unfair_lock_unlock(&g_fg_lk);
}
static void __attribute__((unused)) nx_fg_maybe_snap_pre_hud(id<MTLTexture> target) {
    if (!fg_on() || !fg_cap_wanted() || !fg_prehud_valid_tex(target)) return;
    uint64_t v = atomic_load(&g_fg_cap_v);
    if (!v || v == atomic_load(&g_fg_cap_used)) return;
    id<MTLTexture> old_sc = nil;
    int do_snap = 0;
    os_unfair_lock_lock(&g_fg_lk);
    if (g_fg_prehud_target == target && !g_fg_prehud_snapped) {
        fg_cap *s = &g_fg_cap[v % FG_RING];
        if (s->v == v && !s->busy) {
            g_fg_prehud_snapped = 1;
            old_sc = s->ring_scene_col;
            s->ring_scene_col = nil;
            s->scene_col = nil;
            s->has_scene_col = 0;
            do_snap = 1;
        }
    }
    os_unfair_lock_unlock(&g_fg_lk);
    if (!do_snap) return;
    id<MTLTexture> sc = fg_ring_tex_ex(old_sc, target.pixelFormat, target.width, target.height,
                                       MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget, "scene color");
    if (!sc) return;
    rp_end();
    enc_b_copy_texture(blit(), target, 0, 0, MTLOriginMake(0, 0, 0), MTLSizeMake(target.width, target.height, 1),
                       sc, 0, 0, MTLOriginMake(0, 0, 0));
    if (g_blit) { enc_b_end(g_blit); g_blit = nil; }
    os_unfair_lock_lock(&g_fg_lk);
    fg_cap *s = &g_fg_cap[v % FG_RING];
    if (s->v == v && !s->busy) {
        s->ring_scene_col = sc;
        s->scene_col = sc;
        s->has_scene_col = 1;
    } else {
        os_unfair_lock_unlock(&g_fg_lk);
        defer_obj_release(sc);
        return;
    }
    os_unfair_lock_unlock(&g_fg_lk);
}
// Path (a): DLSS evaluated through MetalFX's temporal scaler (dlss_eval). Full-res motion (!(flags & MV_LOW_RES)) is resampled to iw x ih and scaled into input pixels
static void fg_capture_dlss(const p_dlss *a, id<MTLTexture> dep, id<MTLTexture> mot, NSUInteger iw, NSUInteger ih, NSUInteger ow, NSUInteger oh, int reset) {
    enum { MV_LOW_RES = 1 << 1, DEPTH_INVERTED = 1 << 3 };
    if (!fg_cap_wanted()) { fg_cap_idle(); return; }
    int low_res = (a->flags & MV_LOW_RES) != 0;
    NSUInteger dofs[2] = {(NSUInteger)a->base[DLSS_DEPTH][0], (NSUInteger)a->base[DLSS_DEPTH][1]}, mofs[2] = {(NSUInteger)a->base[DLSS_MOTION][0], (NSUInteger)a->base[DLSS_MOTION][1]};
    float mvx = a->mv[0], mvy = a->mv[1];
    fg_dlss_mv_scale(a->mv[0], a->mv[1], iw, ih, ow, oh, low_res, &mvx, &mvy);
    if (!low_res) {
        static int once;
        if (!once++) MLOG("frame generation: DLSS full-resolution motion (%lux%lu -> %lux%lu, flags %#x) resampled to input size (scale %g, %g -> %g, %g)",
                          (unsigned long)ow, (unsigned long)oh, (unsigned long)iw, (unsigned long)ih, a->flags, a->mv[0], a->mv[1], mvx, mvy);
    }
    fg_capture_ex(FG_PATH_DLSS, dep, mot, iw, ih, dofs, mofs, mvx, mvy, fg_jitter() ? a->jitter[0] : 0, fg_jitter() ? a->jitter[1] : 0, (a->flags & DEPTH_INVERTED) != 0, reset, low_res ? 0 : ow, low_res ? 0 : oh);
}
// Path (b): the scene depth, the last depth attachment this frame drew into (rp_begin_ex), kept with its clear value, draw count and active DRS viewport rect, plus structurally-detected 2-channel velocity buffers
enum { FG_DC = 4 };
static __strong id<MTLTexture> g_fg_dc_t[FG_DC]; static float g_fg_dc_clear[FG_DC]; static uint64_t g_fg_dc_frame[FG_DC];   // the newest last; under g_fg_lk
static NSUInteger g_fg_dc_rect[FG_DC][4]; static uint32_t g_fg_dc_draws[FG_DC];
static int g_fg_dc_n;
static void fg_dc_drop(int i) {
    for (; i + 1 < g_fg_dc_n; i++) {
        g_fg_dc_t[i] = g_fg_dc_t[i + 1]; g_fg_dc_clear[i] = g_fg_dc_clear[i + 1]; g_fg_dc_frame[i] = g_fg_dc_frame[i + 1];
        memcpy(g_fg_dc_rect[i], g_fg_dc_rect[i + 1], sizeof g_fg_dc_rect[i]); g_fg_dc_draws[i] = g_fg_dc_draws[i + 1];
    }
    --g_fg_dc_n;
    g_fg_dc_t[g_fg_dc_n] = nil; g_fg_dc_draws[g_fg_dc_n] = 0; memset(g_fg_dc_rect[g_fg_dc_n], 0, sizeof g_fg_dc_rect[g_fg_dc_n]);
}
static void fg_depth_seen(id<MTLTexture> t, int cleared, double clear) {
    if (!t || t.sampleCount != 1 || t.textureType != MTLTextureType2D) return;
    uint64_t f = atomic_load(&g_cur_frame);
    os_unfair_lock_lock(&g_fg_lk);
    float cv = -1; uint32_t dr = 0; NSUInteger rc[4] = {0, 0, 0, 0};
    for (int i = 0; i < g_fg_dc_n; i++) if (g_fg_dc_t[i] == t) {
        cv = g_fg_dc_clear[i];
        if (!cleared && g_fg_dc_frame[i] == f) { dr = g_fg_dc_draws[i]; memcpy(rc, g_fg_dc_rect[i], sizeof rc); }
        fg_dc_drop(i);
        break;
    }
    if (cleared) { cv = (float)clear; dr = 0; memset(rc, 0, sizeof rc); }
    if (g_fg_dc_n == FG_DC) fg_dc_drop(0);
    g_fg_dc_t[g_fg_dc_n] = t; g_fg_dc_clear[g_fg_dc_n] = cv; g_fg_dc_frame[g_fg_dc_n] = f;
    g_fg_dc_draws[g_fg_dc_n] = dr; memcpy(g_fg_dc_rect[g_fg_dc_n], rc, sizeof rc);
    g_fg_dc_n++;
    os_unfair_lock_unlock(&g_fg_lk);
}
static void fg_depth_pass_end(id<MTLTexture> t, uint32_t draws, const NSUInteger rect[4]) {
    if (!t || !draws) return;
    os_unfair_lock_lock(&g_fg_lk);
    for (int i = g_fg_dc_n - 1; i >= 0; i--) {
        if (g_fg_dc_t[i] != t) continue;
        g_fg_dc_draws[i] += draws;
        if (rect && rect[2] && rect[3]) {
            NSUInteger rx0 = rect[0], ry0 = rect[1], rx1 = rect[0] + rect[2], ry1 = rect[1] + rect[3];
            if (g_fg_dc_rect[i][2] && g_fg_dc_rect[i][3]) {
                NSUInteger ex0 = g_fg_dc_rect[i][0], ey0 = g_fg_dc_rect[i][1];
                NSUInteger ex1 = ex0 + g_fg_dc_rect[i][2], ey1 = ey0 + g_fg_dc_rect[i][3];
                if (ex0 < rx0) rx0 = ex0;
                if (ey0 < ry0) ry0 = ey0;
                if (ex1 > rx1) rx1 = ex1;
                if (ey1 > ry1) ry1 = ey1;
            }
            if (rx1 > t.width) rx1 = t.width;
            if (ry1 > t.height) ry1 = t.height;
            if (rx1 > rx0 && ry1 > ry0) {
                g_fg_dc_rect[i][0] = rx0; g_fg_dc_rect[i][1] = ry0;
                g_fg_dc_rect[i][2] = rx1 - rx0; g_fg_dc_rect[i][3] = ry1 - ry0;
            }
        }
        break;
    }
    os_unfair_lock_unlock(&g_fg_lk);
}
static __strong id<MTLTexture> g_fg_vc_t[FG_DC]; static int g_fg_vc_cleared[FG_DC]; static uint64_t g_fg_vc_frame[FG_DC];   // newest last; under g_fg_lk
static int g_fg_vc_n;
static void fg_vc_drop(int i) { for (; i + 1 < g_fg_vc_n; i++) { g_fg_vc_t[i] = g_fg_vc_t[i + 1]; g_fg_vc_cleared[i] = g_fg_vc_cleared[i + 1]; g_fg_vc_frame[i] = g_fg_vc_frame[i + 1]; } g_fg_vc_t[--g_fg_vc_n] = nil; }
static int fg_depth_size_match(NSUInteger w, NSUInteger h) {
    os_unfair_lock_lock(&g_fg_lk);
    int ok = 0;
    if (g_fg_dc_n) {
        uint64_t f = atomic_load(&g_cur_frame);
        int last = g_fg_dc_n - 1;
        ok = g_fg_dc_frame[last] == f && g_fg_dc_t[last] && g_fg_dc_t[last].width == w && g_fg_dc_t[last].height == h;
    }
    os_unfair_lock_unlock(&g_fg_lk);
    return ok;
}
static void fg_velocity_seen(id<MTLTexture> t, int cleared) {
    if (!t || t.sampleCount != 1 || t.textureType != MTLTextureType2D) return;
    os_unfair_lock_lock(&g_fg_lk);
    int cl = cleared != 0;
    for (int i = 0; i < g_fg_vc_n; i++) if (g_fg_vc_t[i] == t) { cl |= g_fg_vc_cleared[i]; fg_vc_drop(i); break; }
    if (g_fg_vc_n == FG_DC) fg_vc_drop(0);
    g_fg_vc_t[g_fg_vc_n] = t; g_fg_vc_cleared[g_fg_vc_n] = cl; g_fg_vc_frame[g_fg_vc_n++] = atomic_load(&g_cur_frame);
    os_unfair_lock_unlock(&g_fg_lk);
}
static inline int fg_vc_is_float(id<MTLTexture> t) {
    MTLPixelFormat pf = t.pixelFormat;
    return pf == MTLPixelFormatRG16Float || pf == MTLPixelFormatRG32Float;
}
static int fg_find_ndsr_depth_vel(const NVNcopyRegion *ir, id<MTLTexture> __strong *dep_out, id<MTLTexture> __strong *vel_out, int *depth_rev_out) {
    if (!ir || !dep_out || !vel_out) return 0;
    *dep_out = nil; *vel_out = nil;
    if (depth_rev_out) *depth_rev_out = 0;
    uint64_t f = atomic_load(&g_cur_frame);
    NSUInteger x = (NSUInteger)ir->xoffset, y = (NSUInteger)ir->yoffset, w = (NSUInteger)ir->width, h = (NSUInteger)ir->height;
    id<MTLTexture> dep = nil, vel = nil; float dclear = -1.0f;
    os_unfair_lock_lock(&g_fg_lk);
    for (int i = g_fg_dc_n - 1; i >= 0; i--) {
        id<MTLTexture> t = g_fg_dc_t[i];
        if (!t || g_fg_dc_frame[i] != f) continue;
        if (x + w > t.width || y + h > t.height) continue;
        if (!fg_rect_aspect_match(t.width, t.height, x, y, w, h)) continue;
        for (int j = g_fg_vc_n - 1; j >= 0; j--) {
            id<MTLTexture> vt = g_fg_vc_t[j];
            if (g_fg_vc_frame[j] != f || !vt || !fg_vc_is_float(vt)) continue;
            if (vt.width == t.width && vt.height == t.height) { dep = t; vel = vt; dclear = g_fg_dc_clear[i]; break; }
        }
        if (dep && vel) break;
    }
    os_unfair_lock_unlock(&g_fg_lk);
    if (!dep || !vel) return 0;
    *dep_out = dep; *vel_out = vel;
    if (depth_rev_out) *depth_rev_out = (dclear == 0.0f);
    return 1;
}
static void fg_capture_ndsr(NvShader *cs) {
    if (!up_mfx_named(cs) && cs->up_mfx != 1) return;
    if (fg_has_dlss_capture()) return;   // DLSS already captured this frame's exact depth, motion vectors, scale, and reset flag; do not clobber it with NDSR's heuristic capture
    uint32_t v[8]; memcpy(v, S.push[1], sizeof v);   // the input rectangle (origin, last texel relative to it), then the output's
    uint64_t f = atomic_load(&g_cur_frame);
    if (v[0] > 16384 || v[1] > 16384 || v[2] >= 16384 || v[3] >= 16384 || v[4] > 16384 || v[5] > 16384 || v[6] >= 16384 || v[7] >= 16384 || v[6] < v[2] || v[7] < v[3] || (v[6] == v[2] && v[7] == v[3])) return;   // not the upscale
    if (!fg_cap_wanted()) { fg_cap_idle(); return; }
    NSUInteger gx = v[0], gy = v[1], gw = (NSUInteger)v[2] + 1, gh = (NSUInteger)v[3] + 1;
    double isx = 1.0, isy = 1.0;
    NSUInteger in_gw = 0, in_gh = 0, in_tw = 0, in_th = 0;
    NSUInteger sx = gx, sy = gy, sw = gw, sh = gh;
    if (__builtin_expect(nvn_scale_active(), 0)) {
        int ti = -1, oi = -1;
        if (up_mfx_1tex_1img(cs, &ti, &oi)) {
            int tin = (int)(tex_slot_h(S.tex[5], S.img[5], cs->rf.b[ti].reg) & 0xfffff);
            rmu_lock();
            if (tin > 0 && tin < g_ntreg && g_treg[tin].ok) {
                id<MTLTexture> in = tex_by_id(tin);
                if (in) {
                    const tex_t *gt = &g_treg[tin].t;
                    in_gw = gt->d.width; in_gh = gt->d.height;
                    in_tw = in.width; in_th = in.height;
                    isx = tex_scale_x(gt, in); isy = tex_scale_y(gt, in);
                }
            }
            os_unfair_lock_unlock(&g_rmu);
        }
        if (fabs(isx - 1.0) > 0.01 || fabs(isy - 1.0) > 0.01) {
            sx = (NSUInteger)lround((double)gx * isx);
            sy = (NSUInteger)lround((double)gy * isy);
            sw = (!gx && gw == in_gw && in_tw) ? in_tw : (NSUInteger)MAX(lround((double)(gx + gw) * isx) - (long)sx, 1L);
            sh = (!gy && gh == in_gh && in_th) ? in_th : (NSUInteger)MAX(lround((double)(gy + gh) * isy) - (long)sy, 1L);
        }
    }
    NSUInteger x = gx, y = gy, w = gw, h = gh;
    id<MTLTexture> dep = nil, vel = nil; float dclear = -1;
    os_unfair_lock_lock(&g_fg_lk);
    for (int i = g_fg_dc_n - 1; i >= 0; i--) {   // the newest depth of this frame that covers the input rectangle in its shape (not a shadow map, not a half-size buffer)
        id<MTLTexture> t = g_fg_dc_t[i]; if (!t || g_fg_dc_frame[i] != f) continue;
        if (__builtin_expect(nvn_scale_active(), 0)) {
            float fg_ns_now = mtl_native_scale_now();
            if ((fabs(isx - 1.0) > 0.01 || fabs(isy - 1.0) > 0.01) &&
                fg_rect_aspect_match(t.width, t.height, sx, sy, sw, sh) &&
                (!g_fg_dc_rect[i][2] || llabs((long long)g_fg_dc_rect[i][2] - (long long)sw) <= llabs((long long)g_fg_dc_rect[i][2] - (long long)gw))) {
                x = sx; y = sy; w = sw; h = sh;
            } else if (g_fg_dc_rect[i][2] && g_fg_dc_rect[i][3] &&
                       ((fabs((double)g_fg_dc_rect[i][2] - (double)gw * (double)fg_ns_now) <= 2.0 &&
                         fabs((double)g_fg_dc_rect[i][3] - (double)gh * (double)fg_ns_now) <= 2.0) ||
                        (fabs((double)g_fg_dc_rect[i][2] - (double)gw * (double)g_native_scale) <= 2.0 &&
                         fabs((double)g_fg_dc_rect[i][3] - (double)gh * (double)g_native_scale) <= 2.0)) &&
                       fg_rect_aspect_match(t.width, t.height, g_fg_dc_rect[i][0], g_fg_dc_rect[i][1], g_fg_dc_rect[i][2], g_fg_dc_rect[i][3])) {
                x = g_fg_dc_rect[i][0]; y = g_fg_dc_rect[i][1]; w = g_fg_dc_rect[i][2]; h = g_fg_dc_rect[i][3];
            } else if (fg_rect_aspect_match(t.width, t.height, gx, gy, gw, gh)) {
                x = gx; y = gy; w = gw; h = gh;
            } else {
                continue;
            }
        } else {
            if (!fg_rect_aspect_match(t.width, t.height, gx, gy, gw, gh)) continue;
            x = gx; y = gy; w = gw; h = gh;
        }
        dep = t; dclear = g_fg_dc_clear[i];
        // Prefer floating-point velocity targets (RG16F/RG32F) over RG16Snorm at each size tier so trailing RG16Snorm G-buffer/normal passes cannot hijack a float velocity buffer
        for (int want_f = 1; want_f >= 0 && !vel; want_f--) {
            for (int j = g_fg_vc_n - 1; j >= 0 && !vel; j--) {
                id<MTLTexture> vt = g_fg_vc_t[j];
                if (g_fg_vc_frame[j] == f && vt && fg_vc_is_float(vt) == want_f && vt.width == t.width && vt.height == t.height) vel = vt;
            }
        }
        for (int want_f = 1; want_f >= 0 && !vel; want_f--) {
            for (int j = g_fg_vc_n - 1; j >= 0 && !vel; j--) {
                id<MTLTexture> vt = g_fg_vc_t[j];
                if (g_fg_vc_frame[j] == f && vt && fg_vc_is_float(vt) == want_f && fg_rect_aspect_match(vt.width, vt.height, x, y, w, h)) vel = vt;
            }
        }
        if (w != gw || h != gh) {
            for (int want_f = 1; want_f >= 0 && !vel; want_f--) {
                for (int j = g_fg_vc_n - 1; j >= 0 && !vel; j--) {
                    id<MTLTexture> vt = g_fg_vc_t[j];
                    if (g_fg_vc_frame[j] == f && vt && fg_vc_is_float(vt) == want_f && fg_rect_aspect_match(vt.width, vt.height, gx, gy, gw, gh)) vel = vt;
                }
            }
        }
        break;
    }
    os_unfair_lock_unlock(&g_fg_lk);
    if (dep) {
        id<MTLTexture> ndsr_out = nil;
        int ti = -1, oi = -1;
        if (up_mfx_1tex_1img(cs, &ti, &oi) && oi >= 0) {
            const nvn_rbind *ob = &cs->rf.b[oi];
            int oid = ob->reg < 32 ? (int)(S.img[5][ob->reg] & 0xfffff) : 0;
            rmu_lock();
            if (oid > 0 && oid < g_ntreg && g_treg[oid].ok) {
                uint64_t rid = 0; int real = 0;
                ndsr_out = img_binding(oid, ob, &rid, &real);
                if (!real) ndsr_out = nil;
            }
            os_unfair_lock_unlock(&g_rmu);
        }
        if (vel && (vel.width != dep.width || vel.height != dep.height) && (vel.width != w || vel.height != h) &&
            (vel.textureType != MTLTextureType2D || !(vel.usage & MTLTextureUsageShaderRead))) {
            vel = nil;
        }
        if (vel) {
            float vsx = 1.0f, vsy = 1.0f; fg_vel_scale(&vsx, &vsy);
            if (w != gw || h != gh) {
                vsx *= (float)w / (float)gw;
                vsy *= (float)h / (float)gh;
            }
            NSUInteger o[2] = {x, y}, zo[2] = {0, 0};
            static int vel_once; if (!vel_once++) MLOG("frame generation: NDSR %s auto-captured velocity buffer %lux%lu format %lu (scale %g, %g)", cs->key, (unsigned long)vel.width, (unsigned long)vel.height, (unsigned long)vel.pixelFormat, vsx, vsy);
            if (vel.width == dep.width && vel.height == dep.height)
                fg_capture(FG_PATH_NDSR, dep, vel, w, h, o, o, vsx, vsy, 0, 0, dclear == 0, 0);
            else if (vel.width == w && vel.height == h)
                fg_capture(FG_PATH_NDSR, dep, vel, w, h, o, zo, vsx, vsy, 0, 0, dclear == 0, 0);
            else
                fg_capture_ex(FG_PATH_NDSR, dep, vel, w, h, o, zo, vsx, vsy, 0, 0, dclear == 0, 0, vel.width, vel.height);
            if (ndsr_out) nx_fg_note_upscale_out(ndsr_out);
            return;
        }
        if (!fg_motion_zero() && !fg_host_motion_on()) { static int once; if (!once++) MLOG("frame generation: NDSR %s found the scene depth %lux%lu, but no motion (DM_FRAMEGEN_MOTION=zero runs on zero motion); real frames only", cs->key, (unsigned long)dep.width, (unsigned long)dep.height); return; }
        NSUInteger o[2] = {x, y}, zo[2] = {0, 0};
        fg_capture(FG_PATH_NDSR, dep, nil, w, h, o, zo, 1, 1, 0, 0, dclear == 0, 0);
        if (ndsr_out) nx_fg_note_upscale_out(ndsr_out);
        return;
    }
    static int once; if (!once++) MLOG("frame generation: NDSR %s: no depth attachment of this frame covers its %lux%lu input; real frames only", cs->key, (unsigned long)w, (unsigned long)h);
}
// Path (c): present-time structural depth + velocity capture for Switch 1 titles and any NVN game without DLSS/NDSR.
// Encodes copies (and optional aspect-matched velocity resampling) directly inside snap_take's already-open compute encoder when neither DLSS nor NDSR captured this frame.
// Returns 1 when copies/dispatches were encoded into ce (populating keep_out[0..3] with dep, vel, d, m so snap_take retains them until completion), 0 otherwise.
static int fg_capture_present(id<MTL4ComputeCommandEncoder> ce, NSUInteger pw, NSUInteger ph, id __strong keep_out[4]) {
    if (keep_out) keep_out[0] = keep_out[1] = keep_out[2] = keep_out[3] = nil;
    if (!fg_on() || !ce || !pw || !ph || fg_has_new_capture()) return 0;
    if (!fg_cap_wanted()) { fg_cap_idle(); return 0; }
    uint64_t f = atomic_load(&g_cur_frame);
    fg_depth_cand cands[FG_DC]; int nc = 0, idx_map[FG_DC];
    id<MTLTexture> dep = nil, vel = nil; float dclear = -1;
    uint64_t rect[4] = {0, 0, 0, 0};
    os_unfair_lock_lock(&g_fg_lk);
    for (int i = 0; i < g_fg_dc_n; i++) {
        id<MTLTexture> t = g_fg_dc_t[i];
        if (!t || t.sampleCount != 1 || t.textureType != MTLTextureType2D) continue;
        idx_map[nc] = i;
        cands[nc++] = (fg_depth_cand){
            .frame = g_fg_dc_frame[i], .draws = g_fg_dc_draws[i],
            .tw = t.width, .th = t.height,
            .rx = g_fg_dc_rect[i][0], .ry = g_fg_dc_rect[i][1],
            .rw = g_fg_dc_rect[i][2], .rh = g_fg_dc_rect[i][3],
        };
    }
    int pick = fg_pick_present_depth(cands, nc, f, pw, ph, rect);
    if (pick >= 0) {
        int di = idx_map[pick];
        dep = g_fg_dc_t[di]; dclear = g_fg_dc_clear[di]; uint64_t df = g_fg_dc_frame[di];
        for (int want_f = 1; want_f >= 0 && !vel; want_f--) {
            for (int j = g_fg_vc_n - 1; j >= 0 && !vel; j--) {
                id<MTLTexture> vt = g_fg_vc_t[j];
                if (g_fg_vc_frame[j] == df && vt && fg_vc_is_float(vt) == want_f && vt.width == rect[2] && vt.height == rect[3]) vel = vt;
            }
        }
        for (int want_f = 1; want_f >= 0 && !vel; want_f--) {
            for (int j = g_fg_vc_n - 1; j >= 0 && !vel; j--) {
                id<MTLTexture> vt = g_fg_vc_t[j];
                if (g_fg_vc_frame[j] == df && vt && fg_vc_is_float(vt) == want_f && vt.width == dep.width && vt.height == dep.height) vel = vt;
            }
        }
        for (int want_f = 1; want_f >= 0 && !vel; want_f--) {
            for (int j = g_fg_vc_n - 1; j >= 0 && !vel; j--) {
                id<MTLTexture> vt = g_fg_vc_t[j];
                if (g_fg_vc_frame[j] == df && vt && fg_vc_is_float(vt) == want_f && vt.sampleCount == 1 && vt.textureType == MTLTextureType2D) {
                    double ra = (double)rect[2] / (double)rect[3], va = (double)vt.width / (double)vt.height;
                    if (fg_rect_aspect_match(vt.width, vt.height, 0, 0, rect[2], rect[3]) ||
                        (vt.width >= 320 && vt.height >= 180 && fabs(va - ra) <= ra * 0.1)) vel = vt;
                }
            }
        }
    }
    os_unfair_lock_unlock(&g_fg_lk);
    if (!dep) return 0;
    NSUInteger rx = (NSUInteger)rect[0], ry = (NSUInteger)rect[1], rw = (NSUInteger)rect[2], rh = (NSUInteger)rect[3];
    if (!rw || !rh || rx + rw > dep.width || ry + rh > dep.height) return 0;
    int vel_crop = vel != nil && vel.width == dep.width && vel.height == dep.height && rx + rw <= vel.width && ry + rh <= vel.height;
    int resample = vel != nil && !vel_crop && (vel.width != rw || vel.height != rh);
    if (resample) {
        if (vel.textureType != MTLTextureType2D || !(vel.usage & MTLTextureUsageShaderRead) || !fg_resample_motion_init()) {
            vel = nil; resample = 0;
        }
    }
    if (!vel && !fg_motion_zero() && !fg_host_motion_on()) {
        static int once; if (!once++) MLOG("frame generation: present path found scene depth %lux%lu (active %lux%lu), but no velocity buffer (DM_FRAMEGEN_MOTION=zero runs on zero motion); real frames only", (unsigned long)dep.width, (unsigned long)dep.height, (unsigned long)rw, (unsigned long)rh);
        return 0;
    }
    uint64_t v = atomic_load(&g_fg_cap_v) + 1; fg_cap *s = &g_fg_cap[v % FG_RING];
    id<MTLTexture> old_dep = nil, old_mot = nil;
    os_unfair_lock_lock(&g_fg_lk);
    int busy = s->busy;
    if (!busy) { s->v = 0; old_dep = s->dep; old_mot = s->ring_mot; s->dep = nil; s->mot = nil; s->ring_mot = nil; s->scene_col = nil; s->has_scene_col = 0; }
    os_unfair_lock_unlock(&g_fg_lk);
    if (busy) { g_fg_cap_skipped++; return 0; }
    id<MTLTexture> d = fg_ring_tex(old_dep, dep.pixelFormat, rw, rh, "depth");
    id<MTLTexture> m = resample ? fg_ring_tex_ex(old_mot, MTLPixelFormatRG16Float, rw, rh, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite, "motion")
                                : vel ? fg_ring_tex(old_mot, vel.pixelFormat, rw, rh, "motion") : fg_zero_motion(rw, rh);
    if (!d || !m) {
        if (d) defer_obj_release(d);
        if (vel && m) defer_obj_release(m);
        if (!vel && old_mot) defer_obj_release(old_mot);
        return 0;
    }
    [ce copyFromTexture:dep sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(rx, ry, 0) sourceSize:MTLSizeMake(rw, rh, 1) toTexture:d destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
    if (vel && !resample) {
        [ce copyFromTexture:vel sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(vel_crop ? rx : 0, vel_crop ? ry : 0, 0) sourceSize:MTLSizeMake(rw, rh, 1) toTexture:m destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
    } else if (vel && resample) {
        size_t po = (size_t)(v % FG_RING) * 256;
        fg_rs_params *p = (fg_rs_params *)((uint8_t *)g_fg_rs_pbuf.contents + po);
        float inv_sw = 1.0f / (float)vel.width, inv_sh = 1.0f / (float)vel.height;
        *p = (fg_rs_params){
            .mox = 0.0f, .moy = 0.0f,
            .sx = (float)vel.width / (float)rw, .sy = (float)vel.height / (float)rh,
            .inv_sw = inv_sw, .inv_sh = inv_sh,
            .iw = (uint32_t)rw, .ih = (uint32_t)rh,
            .min_u = 0.5f * inv_sw, .min_v = 0.5f * inv_sh,
            .max_u = ((float)vel.width - 0.5f) * inv_sw, .max_v = ((float)vel.height - 0.5f) * inv_sh,
        };
        NSUInteger tw = 16, th = 16;
        if (tw * th > g_fg_rs_pso.maxTotalThreadsPerThreadgroup) { tw = 8; th = 8; }
        [ce barrierAfterQueueStages:MTLStageAll beforeStages:MTLStageDispatch visibilityOptions:resource_vis()];
        [ce setComputePipelineState:g_fg_rs_pso];
        [ce setArgumentTable:g_fg_rs_pat];
        [g_fg_rs_pat setTexture:vel.gpuResourceID atIndex:0];
        [g_fg_rs_pat setTexture:m.gpuResourceID atIndex:1];
        [g_fg_rs_pat setSamplerState:g_fg_rs_samp.gpuResourceID atIndex:0];
        [g_fg_rs_pat setAddress:g_fg_rs_pbuf.gpuAddress + po atIndex:0];
        [ce dispatchThreadgroups:MTLSizeMake((rw + tw - 1) / tw, (rh + th - 1) / th, 1) threadsPerThreadgroup:MTLSizeMake(tw, th, 1)];
        [ce barrierAfterStages:MTLStageDispatch beforeQueueStages:MTLStageAll visibilityOptions:MTL4VisibilityOptionDevice];
    }
    float vsx = 1.0f, vsy = 1.0f; if (vel) fg_vel_scale(&vsx, &vsy);
    NSUInteger iw = MIN(d.width, m.width), ih = MIN(d.height, m.height);
    os_unfair_lock_lock(&g_fg_lk);
    s->dep = d; s->mot = m; s->ring_mot = vel ? m : old_mot; s->is_zero_mot = (vel == nil);
    s->scene_col = nil; s->has_scene_col = 0;
    s->cw = iw; s->ch = ih; s->dox = 0; s->doy = 0; s->mox = 0; s->moy = 0;
    s->iw = iw; s->ih = ih; s->mvx = vsx; s->mvy = vsy; s->jx = 0; s->jy = 0; s->rev = (dclear == 0.0f); s->reset = 0; s->path = FG_PATH_PRESENT; s->v = v;
    NSUInteger key[6] = {d.pixelFormat, m.pixelFormat, iw, ih, (NSUInteger)FG_PATH_PRESENT, 0}; memcpy(s->key, key, sizeof key);
    os_unfair_lock_unlock(&g_fg_lk);
    atomic_store(&g_fg_cap_v, v); atomic_store_explicit(&g_fg_captured, 1, memory_order_relaxed); g_fg_cap_idle_n = 0;
    if (keep_out) { keep_out[0] = dep; keep_out[1] = vel; keep_out[2] = d; keep_out[3] = m; }
    static int said; if (!said++) MLOG("frame generation: first capture on the present path, depth %lux%lu (active %lu,%lu %lux%lu) format %lu, motion %lux%lu format %lu%s, motion scale %g, %g, depth %s",
        (unsigned long)dep.width, (unsigned long)dep.height, (unsigned long)rx, (unsigned long)ry, (unsigned long)rw, (unsigned long)rh, (unsigned long)dep.pixelFormat, (unsigned long)m.width, (unsigned long)m.height,
        (unsigned long)m.pixelFormat, resample ? " (auto velocity resampled)" : vel ? " (auto velocity)" : fg_host_motion_on() ? " (host GPU motion)" : " (zero motion)", vsx, vsy, dclear == 0.0f ? "reversed" : "forward");
    return 1;
}
// The capture ring's textures, the zero-motion texture and the depth/velocity attachments path (b) remembers, let go: on the submit thread, where captures are made (FG_IDLE_FRAMES frames
// without one, or a memory trim at a submission's start), or with it stopped (the trim going to the background). A slot the display link is encoding a generated frame from is
// kept; the rest wait for fence, which no generated frame committed before outlasts on the queue. The next capture makes them again. Returns the bytes, *n the textures
static uint64_t fg_ring_release(uint64_t fence, int *n) {
    id<MTLTexture> drop[3 * FG_RING + 1]; int k = 0, zero_busy = 0; uint64_t b = 0;
    os_unfair_lock_lock(&g_fg_lk);
    for (int i = 0; i < FG_RING; i++) {
        fg_cap *s = &g_fg_cap[i];
        if (s->busy) { zero_busy |= s->mot && s->mot == g_fg_zero; continue; }
        if (s->dep) drop[k++] = s->dep;
        if (s->ring_mot) drop[k++] = s->ring_mot;
        if (s->ring_scene_col) drop[k++] = s->ring_scene_col;
        s->dep = s->mot = s->ring_mot = s->scene_col = s->ring_scene_col = nil; s->has_scene_col = 0; s->v = 0; s->is_zero_mot = 0;
    }
    g_fg_prehud_target = nil; g_fg_prehud_w = g_fg_prehud_h = 0; g_fg_prehud_snapped = 0;
    if (g_fg_zero && !zero_busy) { drop[k++] = g_fg_zero; g_fg_zero = nil; }
    for (int i = 0; i < g_fg_dc_n; i++) { g_fg_dc_t[i] = nil; g_fg_dc_draws[i] = 0; memset(g_fg_dc_rect[i], 0, sizeof g_fg_dc_rect[i]); }   // the game's own depth textures, which a reference here kept alive
    g_fg_dc_n = 0;
    for (int i = 0; i < g_fg_vc_n; i++) g_fg_vc_t[i] = nil;   // the game's own velocity textures
    g_fg_vc_n = 0;
    os_unfair_lock_unlock(&g_fg_lk);
    for (int i = 0; i < k; i++) { b += drop[i].allocatedSize; defer_obj_at(drop[i], 0, fence); }
    *n = k; return b;
}
// An upscale not captured (fg_cap_wanted said no; submit thread): after FG_IDLE_FRAMES frames of them in a row the ring goes (a long step-aside: Battery Saver, heat)
static void fg_cap_idle(void) {
    uint64_t f = atomic_load(&g_cur_frame);
    if (f == g_fg_cap_idle_frame) return;   // one count a frame (a network may run more than once)
    g_fg_cap_idle_frame = f;
    uint64_t lim = fg_idle_frames_limit();
    if (++g_fg_cap_idle_n < lim) return;
    int n = 0; uint64_t b = fg_ring_release(g_fence + 1, &n);
    if (n) MLOG("frame generation: no capture for %llu frames (%s): the capture ring's %d textures released (%.1f MB)", (unsigned long long)g_fg_cap_idle_n,
                atomic_load(&g_fg_power) == FG_THERMAL ? "heat or Low Power Mode" : atomic_load(&g_fg_power) == FG_BATTERY ? "Battery Saver" : atomic_load(&g_fg_power) == FG_OFF ? "turned off in game" : !fg_supported() ? "no MetalFX frame interpolator" : "no 30 fps cap on the 60 Hz link", n, b / 1048576.0);
}

// ---- the display link's side ----
static fg_gate g_fg_gate;
static fg_seq g_fg_seq;   // under g_pq_mu
// The ticket of the last frame fg_present_gen decided on (0: none, or its real frame was dropped). The interpolator keeps the colour of the frames it encoded, so a frame whose
// ticket does not follow it (frames the link dropped as old, frames the present thread showed in a rescue, a suspend) has no history: a midpoint across that gap would blend
// pictures more than one frame apart
static _Atomic uint64_t g_fg_prev_ticket;
static NSUInteger g_fg_last_key[9];
typedef struct { id<MTL4FXFrameInterpolator> fi; NSUInteger key[9]; bool has_ui; int state; } fg_interp;   // state 1 being made, 2 made, 3 MetalFX made none
static fg_interp g_fg_fi;   // under g_fg_lk
enum { FG_FI_CACHE = 16 };
typedef struct { id<MTL4FXFrameInterpolator> fi; NSUInteger key[9]; bool has_ui; uint64_t used; } fg_fi_ent;
// Persistent cache of created MTL4FXFrameInterpolator objects (under g_fg_lk). Releasing an encoded MTL4FXFrameInterpolator frees 0 MB of IOGPU memory on macOS/iOS 27.3 and recreating it leaks ~50-80 MB permanently; retaining and reusing covering instances across DRS oscillations and idle/trim cycles prevents unbounded IOGPU growth and Jetsam kills.
static fg_fi_ent g_fg_fi_cache[FG_FI_CACHE];
static uint64_t g_fg_fi_use_seq;
static _Atomic uint64_t g_fg_fi_created, g_fg_fi_cache_hits, g_fg_fi_cover_hits;
static id<MTLTexture> g_fg_out, g_fg_out_raw, g_fg_in, g_fg_win;   // the generated frame (and its linear backing when sRGB); the crop of the presented frame; G put back at that crop
static id<MTLTexture> g_fg_norm_dep, g_fg_norm_mot;                // fixed-canvas (<= 1080p) normalized depth & motion when c.cw/ch > fg_w/h
static id<MTLRenderPipelineState> g_fg_ds_dep_pso;
static id<MTLDepthStencilState> g_fg_ds_dep_dss;
static id<MTL4ArgumentTable> g_fg_ds_dep_at, g_fg_rs_norm_at, g_fg_pres_hud_at;
static MTL4RenderPassDescriptor *g_fg_ds_dep_rp;
static id<MTLBuffer> g_fg_norm_u[3];                               // 256 B per ring slot: [0..47] FgDepDsParams, [128..175] fg_rs_params
typedef struct { float rect[4]; float edge[4]; uint32_t rev, pad0, pad1, pad2; } fg_dep_ds_params;
_Static_assert(sizeof(fg_dep_ds_params) == 48, "fg_dep_ds_params size mismatch with FgDepDsParams");
enum { FG_HUD_PSO_MAX = 8 };
typedef struct {
    MTLPixelFormat fmt;
    int hdr_to_sdr;
    id<MTLRenderPipelineState> pso, rcas_pso, neural_pso, rcas_neural_pso;
} fg_hud_pso_slot;
static fg_hud_pso_slot g_fg_hud_psos[FG_HUD_PSO_MAX];
static int g_fg_hud_pso_n;
// Hysteresis-backed 60 -> 120 Hz GPU budget step-aside (120 Hz refresh tick = 8.33 ms):
// 16-sample rolling window under g_pq_mu; >= 12/16 over 8.0 ms steps aside to native 60 fps for 15 s (doubling up to 120 s).
enum { FG_120_BUDGET_WIN = 16, FG_120_BUDGET_TRIP = 12 };
static double g_fg_120_win[FG_120_BUDGET_WIN];
static uint32_t g_fg_120_win_n, g_fg_120_win_pos, g_fg_120_ok_streak, g_fg_120_trips;
static _Atomic uint64_t g_fg_120_backoff_until_ns;
static inline int fg_120_overbudget_now(void) {
    uint64_t until = atomic_load_explicit(&g_fg_120_backoff_until_ns, memory_order_relaxed);
    return until != 0ull && now_ns() < until;
}
static void fg_120_budget_reset_locked(void) {
    g_fg_120_win_n = 0; g_fg_120_win_pos = 0; g_fg_120_ok_streak = 0; g_fg_120_trips = 0;
    atomic_store_explicit(&g_fg_120_backoff_until_ns, 0ull, memory_order_relaxed);
}
static int fg_120_budget_note_locked(double ms, uint64_t t_now) {
    if (!(ms > 0.0 && ms < 1000.0)) return 0;
    g_fg_120_win[g_fg_120_win_pos % FG_120_BUDGET_WIN] = ms;
    g_fg_120_win_pos++;
    if (g_fg_120_win_n < FG_120_BUDGET_WIN) g_fg_120_win_n++;
    if (ms <= 6.5) {
        if (++g_fg_120_ok_streak >= FG_120_BUDGET_WIN) g_fg_120_trips = 0;
    } else {
        g_fg_120_ok_streak = 0;
    }
    if (g_fg_120_win_n < FG_120_BUDGET_WIN) return 0;
    uint32_t over = 0;
    double sum = 0.0;
    for (uint32_t i = 0; i < FG_120_BUDGET_WIN; i++) {
        sum += g_fg_120_win[i];
        if (g_fg_120_win[i] > 8.0) over++;
    }
    if (over < FG_120_BUDGET_TRIP) return 0;
    uint32_t shift = g_fg_120_trips > 3u ? 3u : g_fg_120_trips;
    uint64_t backoff_s = 15ull << shift;
    if (backoff_s > 120ull) backoff_s = 120ull;
    g_fg_120_trips++;
    g_fg_120_win_n = 0;
    g_fg_120_win_pos = 0;
    g_fg_120_ok_streak = 0;
    atomic_store_explicit(&g_fg_120_backoff_until_ns, t_now + backoff_s * 1000000000ull, memory_order_relaxed);
    MLOG("frame generation: 60 -> 120 Hz GPU cost %.2f ms avg exceeds 8.33 ms 120 Hz budget (%u/%u over 8.0 ms); stepping aside to native 60 fps for %llu s",
         sum / (double)FG_120_BUDGET_WIN, over, (unsigned)FG_120_BUDGET_WIN, (unsigned long long)backoff_s);
    return 1;
}
static id<MTL4CommandAllocator> g_fg_alloc[3], g_fg_pres_alloc[3]; static id<MTL4CommandBuffer> g_fg_cb[3], g_fg_pres_cb[3]; static id<MTLBuffer> g_fg_uv[3];
// Host Metal 4 GPU hierarchical luma+depth motion estimator & scene-cut guard (DM_FRAMEGEN_HOST_MOTION, default 1; display-link thread under g_fg_res_mu)
typedef struct { uint32_t sum_sad, hi_cnt, total_cnt, cut, nz_cnt, pad0, pad1, pad2; } fg_me_stat;
typedef struct { uint32_t vertexCount, instanceCount, vertexStart, baseInstance; } fg_me_indirect;
_Static_assert(sizeof(fg_me_indirect) == sizeof(MTLDrawPrimitivesIndirectArguments), "fg_me_indirect size mismatch");
typedef struct {
    uint32_t w0, h0, iw, ih, cw, ch, dox, doy, dep_w, dep_h, rev, has_prev_m2;
    uint32_t ml_in_stride, ml_out_stride, w1, h1;
    float pyr_u0, pyr_v0, pyr_du, pyr_dv, pyr_umin, pyr_vmin, pyr_umax, pyr_vmax;
} fg_me_params;
_Static_assert(sizeof(fg_me_params) == 96, "fg_me_params size mismatch with FgMeParams");
static inline void fg_fill_pyr_uv(fg_me_params *mp, uint32_t sw, uint32_t sh, const NSUInteger r[4], int partial) {
    if (!partial || !sw || !sh) {
        mp->pyr_u0 = 0.0f; mp->pyr_v0 = 0.0f;
        mp->pyr_du = 1.0f; mp->pyr_dv = 1.0f;
        mp->pyr_umin = 0.0f; mp->pyr_vmin = 0.0f;
        mp->pyr_umax = 1.0f; mp->pyr_vmax = 1.0f;
        return;
    }
    float inv_w = 1.0f / (float)sw, inv_h = 1.0f / (float)sh;
    float umin = ((float)r[0] + 0.5f) * inv_w;
    float vmin = ((float)r[1] + 0.5f) * inv_h;
    float umax = ((float)(r[0] + r[2]) - 0.5f) * inv_w;
    float vmax = ((float)(r[1] + r[3]) - 0.5f) * inv_h;
    if (umax < umin) umax = umin;
    if (vmax < vmin) vmax = vmin;
    mp->pyr_u0 = (float)r[0] * inv_w;
    mp->pyr_v0 = (float)r[1] * inv_h;
    mp->pyr_du = (float)r[2] * inv_w;
    mp->pyr_dv = (float)r[3] * inv_h;
    mp->pyr_umin = umin;
    mp->pyr_vmin = vmin;
    mp->pyr_umax = umax;
    mp->pyr_vmax = vmax;
}
static id<MTLComputePipelineState> g_fg_me_pso_pyr, g_fg_me_pso_coarse, g_fg_me_pso_refine, g_fg_me_pso_solve, g_fg_me_pso_up_m0, g_fg_me_pso_up, g_fg_me_pso_guard;
static id<MTLComputePipelineState> g_fg_me_pso_ml_pack, g_fg_me_pso_ml_apply, g_fg_me_pso_mpp_flow;
static id<MTLComputePipelineState> g_fg_me_pso_ane_pack, g_fg_me_pso_ane_pack_strided, g_fg_me_pso_ane_unpack;
enum { FG_ANE_W = 240, FG_ANE_H = 135, FG_ANE_STRIDE = 256 };
static _Atomic int g_fg_ane_state;   // 0 uninit, 1 loading, 2 ready, 3 unloading, -1 disabled/failed
static nvn_ane_model_t *g_fg_ane_model;
static dispatch_queue_t g_fg_ane_q;
static dispatch_queue_t g_fg_ane_eval_q;
static id<MTLBuffer> g_fg_ane_in[2], g_fg_ane_out[2];
static _Atomic int g_fg_ane_busy[2];
DM_LINE(_Atomic int, g_fg_ane_ready_slot, -1);
#define g_fg_ane_ready_slot (g_fg_ane_ready_slot_line_.g_fg_ane_ready_slot)
static int g_fg_ane_next_slot;
static _Atomic uint64_t g_fg_ane_gen;
static _Atomic uint64_t g_fg_ane_seq, g_fg_ane_cut_seq, g_fg_ane_slot_seq[2], g_fg_ane_used_seq;
static _Atomic int g_fg_ane_logged_zc;
DM_LINE(_Atomic uint64_t, g_fg_ane_hits, 0);
#define g_fg_ane_hits (g_fg_ane_hits_line_.g_fg_ane_hits)
DM_LINE(_Atomic uint64_t, g_fg_ane_misses, 0);
#define g_fg_ane_misses (g_fg_ane_misses_line_.g_fg_ane_misses)
DM_LINE(_Atomic uint64_t, g_fg_ane_last_packed_seq, 0);
#define g_fg_ane_last_packed_seq (g_fg_ane_last_packed_seq_line_.g_fg_ane_last_packed_seq)

typedef struct {
    int use_slot;
    int pack_slot;
    uint64_t pack_seq;
} fg_ane_pick_t;

static inline void fg_ane_note_cut(void) {
    uint64_t s = atomic_fetch_add_explicit(&g_fg_ane_seq, 1, memory_order_acq_rel) + 1;
    uint64_t prev = atomic_load_explicit(&g_fg_ane_cut_seq, memory_order_acquire);
    while (s > prev &&
           !atomic_compare_exchange_weak_explicit(&g_fg_ane_cut_seq, &prev, s,
                                                  memory_order_release, memory_order_acquire)) {
    }
    atomic_store_explicit(&g_fg_ane_ready_slot, -1, memory_order_release);
}

static fg_ane_pick_t fg_ane_pick_slots(int cut_now, int prev_still) {
    fg_ane_pick_t out = { .use_slot = -1, .pack_slot = -1, .pack_seq = 0 };
    uint64_t cur_seq = atomic_fetch_add_explicit(&g_fg_ane_seq, 1, memory_order_acq_rel) + 1;
    int rslot = atomic_load_explicit(&g_fg_ane_ready_slot, memory_order_acquire);
    if (rslot >= 0 && rslot < 2 &&
        !cut_now && !prev_still &&
        !atomic_load_explicit(&g_fg_ane_busy[rslot], memory_order_acquire)) {
        uint64_t sseq = atomic_load_explicit(&g_fg_ane_slot_seq[rslot], memory_order_acquire);
        uint64_t cut_seq = atomic_load_explicit(&g_fg_ane_cut_seq, memory_order_acquire);
        uint64_t used_seq = atomic_load_explicit(&g_fg_ane_used_seq, memory_order_acquire);
        if (sseq > cut_seq && sseq > used_seq && cur_seq >= sseq && (cur_seq - sseq) <= 2ull) {
            out.use_slot = rslot;
            atomic_store_explicit(&g_fg_ane_used_seq, sseq, memory_order_release);
        }
    }
    if (cut_now || prev_still) {
        return out;
    }
    int cand = (out.use_slot >= 0) ? (out.use_slot ^ 1) : (g_fg_ane_next_slot & 1);
    if (cand != out.use_slot && !atomic_load_explicit(&g_fg_ane_busy[cand], memory_order_acquire)) {
        out.pack_slot = cand;
        out.pack_seq = cur_seq;
        g_fg_ane_next_slot = cand ^ 1;
    } else if (out.use_slot < 0) {
        int alt = cand ^ 1;
        if (!atomic_load_explicit(&g_fg_ane_busy[alt], memory_order_acquire)) {
            out.pack_slot = alt;
            out.pack_seq = cur_seq;
            g_fg_ane_next_slot = alt ^ 1;
        }
    }
    return out;
}

static int g_fg_ane_explicit_off;
static int fg_ane_on(void) {
    static int v = -1;
    if (v >= 0) return v;
    const char *e = getenv("DM_FRAMEGEN_ANE");
    if (e && *e) {
        v = (atoi(e) != 0);
        g_fg_ane_explicit_off = (v == 0);
        return v;
    }
    g_fg_ane_explicit_off = 0;
    v = (TARGET_OS_IPHONE && !TARGET_OS_MACCATALYST) ? 1 : 0;
    return v;
}

static int fg_ane_explicit_off(void) {
    (void)fg_ane_on();
    return g_fg_ane_explicit_off;
}

static int fg_ane_active_wanted(void) {
    return fg_ane_on() || (!fg_ane_explicit_off() && (dm_gov_rail_flags() & NX_GOV_RAIL_PREFER_ANE) != 0u);
}

static void fg_ane_load_async(void) {
    if (!fg_ane_active_wanted()) return;
    if (!nvn_ane_available || !nvn_ane_load_mlmodelc || (!nvn_ane_eval_f16_strided && !nvn_ane_eval_f16_zero_copy) || !nvn_ane_available()) {
        atomic_store(&g_fg_ane_state, -1);
        return;
    }
    int z = 0;
    if (!atomic_compare_exchange_strong(&g_fg_ane_state, &z, 1)) return;
    if (!g_fg_ane_q) {
        dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0);
        g_fg_ane_q = dispatch_queue_create("nx18.framegen.ane", attr);
    }
    if (!g_fg_ane_eval_q) {
        dispatch_queue_attr_t eattr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0);
        g_fg_ane_eval_q = dispatch_queue_create("nx18.framegen.ane.eval", eattr);
    }
    dispatch_async(g_fg_ane_q, ^{ @autoreleasepool {
        uint64_t t0 = now_ns();
        nvn_ane_model_t *m = nvn_ane_load_mlmodelc("fg_flow", FG_ANE_PKG_HASH, k_fg_ane_files, FG_ANE_PKG_FILE_COUNT);
        if (!m) {
            atomic_store(&g_fg_ane_state, -1);
            MLOG("frame generation ANE: FgAneFlowNet failed to load; keeping GPU MPP flow");
            return;
        }
        dispatch_queue_t eval_q = g_fg_ane_eval_q;
        if (eval_q) {
            dispatch_sync(eval_q, ^{ g_fg_ane_model = m; });
        } else {
            g_fg_ane_model = m;
        }
        atomic_store_explicit(&g_fg_ane_state, 2, memory_order_release);
        MLOG("frame generation ANE: FgAneFlowNet (w6_pal, [1,6,135,240]->[1,3,135,240]) ready on dedicated ANE (%.1f ms)", (now_ns() - t0) / 1e6);
    } });
}

static void fg_ane_trim_model(void) {
    atomic_fetch_add_explicit(&g_fg_ane_gen, 1, memory_order_acq_rel);
    fg_ane_note_cut();
    atomic_store_explicit(&g_fg_ane_slot_seq[0], 0, memory_order_release);
    atomic_store_explicit(&g_fg_ane_slot_seq[1], 0, memory_order_release);
    atomic_store_explicit(&g_fg_ane_last_packed_seq, 0, memory_order_release);
    if (!g_fg_ane_q) return;
    int expected = 2;
    if (!atomic_compare_exchange_strong_explicit(&g_fg_ane_state, &expected, 3,
                                                 memory_order_acq_rel, memory_order_acquire)) {
        return;
    }
    dispatch_queue_t eval_q = g_fg_ane_eval_q;
    dispatch_async(g_fg_ane_q, ^{ @autoreleasepool {
        if (eval_q) dispatch_sync(eval_q, ^{});
        void (^do_free)(void) = ^{
            if (!atomic_load_explicit(&g_fg_ane_busy[0], memory_order_acquire) &&
                !atomic_load_explicit(&g_fg_ane_busy[1], memory_order_acquire) &&
                g_fg_ane_model) {
                if (nvn_ane_free) nvn_ane_free(g_fg_ane_model);
                g_fg_ane_model = NULL;
                atomic_store_explicit(&g_fg_ane_logged_zc, 0, memory_order_relaxed);
                atomic_store_explicit(&g_fg_ane_state, 0, memory_order_release);
                MLOG("frame generation ANE: FgAneFlowNet unloaded on background trim (will reload from cache on demand)");
            } else {
                atomic_store_explicit(&g_fg_ane_state, g_fg_ane_model ? 2 : 0, memory_order_release);
            }
        };
        if (eval_q) dispatch_sync(eval_q, do_free);
        else do_free();
    } });
}

static int fg_ane_ensure_bufs(void) {
    if (g_fg_ane_in[0] && g_fg_ane_out[0] && g_fg_ane_in[1] && g_fg_ane_out[1]) return 1;
    const size_t in_b = (size_t)6 * FG_ANE_H * FG_ANE_STRIDE * 2u;
    const size_t out_bytes = (size_t)3 * FG_ANE_H * FG_ANE_STRIDE * 2u;
    const NSUInteger out_b = ((NSUInteger)out_bytes + 63u) & ~(NSUInteger)63u;
    id<MTLBuffer> in_arr[2] = { g_fg_ane_in[0], g_fg_ane_in[1] };
    id<MTLBuffer> out_arr[2] = { g_fg_ane_out[0], g_fg_ane_out[1] };
    for (int s = 0; s < 2; s++) {
        if (!in_arr[s]) in_arr[s] = [g_dev newBufferWithLength:in_b options:MTLResourceStorageModeShared];
        if (!out_arr[s]) out_arr[s] = [g_dev newBufferWithLength:out_b options:MTLResourceStorageModeShared];
        if (!in_arr[s] || !out_arr[s]) return 0;
    }
    for (int s = 0; s < 2; s++) {
        if (!g_fg_ane_in[s]) { g_fg_ane_in[s] = in_arr[s]; res_add(g_fg_ane_in[s]); }
        if (!g_fg_ane_out[s]) { g_fg_ane_out[s] = out_arr[s]; res_add(g_fg_ane_out[s]); }
    }
    res_commit();
    return 1;
}
static id<MTL4ArgumentTable> g_fg_me_at, g_fg_cut_at;
static id<MTLSamplerState> g_fg_me_samp;
enum { FG_CUT_PSO_MAX = 8 };
static struct { MTLPixelFormat pf; id<MTLRenderPipelineState> pso; } g_fg_out_cut_pso[FG_CUT_PSO_MAX];
static int g_fg_out_cut_pso_n;
static struct { MTLPixelFormat pf; id<MTLRenderPipelineState> pso; } g_fg_ds_pso[FG_CUT_PSO_MAX];
static int g_fg_ds_pso_n;
static id<MTL4ArgumentTable> g_fg_ds_at;
static id<MTLSamplerState> g_fg_ds_samp;
static id<MTLBuffer> g_fg_ds_uv[3];
static MTL4RenderPassDescriptor *g_fg_ds_rp;
static MTLRenderPassColorAttachmentDescriptor *g_fg_ds_ca0;
static MTL4RenderPassDescriptor *g_fg_cut_rp;
static MTLRenderPassColorAttachmentDescriptor *g_fg_cut_ca0;
static MTL4RenderPassDescriptor *g_fg_pres_rp;
static MTLRenderPassColorAttachmentDescriptor *g_fg_pres_ca0;
static int g_fg_me_init_state;   // 0 uninit, 1 ok, 2 failed
static int g_fg_me_up_256;       // cached (g_fg_me_pso_up_m0.maxTotalThreadsPerThreadgroup >= 256)
static id<MTLBuffer> g_fg_mpp_wbuf;
static int g_fg_mpp_init_state;   // 0 uninit, 1 ok, 2 failed
static _Atomic uint64_t g_fg_mpp_runs;
static int g_fg_force_ml_enc;     // 0: default inline MPPTensorOpsConvolution2d; 1: force MTL4MachineLearningCommandEncoder
static id<MTLLibrary> g_fg_ml_lib;
static id<MTL4ArgumentTable> g_fg_ml_at;
static id<MTL4MachineLearningPipelineState> g_fg_ml_pso;
static id<MTLHeap> g_fg_ml_heap;
static id<MTLBuffer> g_fg_ml_in_buf[3], g_fg_ml_out_buf[3];
static id<MTLTensor> g_fg_ml_in_ten[3], g_fg_ml_out_ten[3];
static id<MTLTexture> g_fg_me_m1_ml;
static NSUInteger g_fg_ml_w1, g_fg_ml_h1, g_fg_ml_in_stride, g_fg_ml_out_stride;
static int g_fg_ml_init_state;   // 0 uninit, 1 ok, 2 failed
static _Atomic uint64_t g_fg_ml_runs, g_fg_ml_still_skips, g_fg_ml_deadline_skips;
enum { FG_OUT_RING = 3, FG_TVP_WAYS = 4, FG_TVP_SLOTS = 16, FG_TEX_TAG_N = 4 };
_Static_assert(FG_OUT_RING * FG_TVP_WAYS <= FG_TVP_SLOTS, "g_fg_tvp slots must fit FG_OUT_RING * FG_TVP_WAYS");
typedef struct { const void *tex; uint64_t tex_rid; MTLPixelFormat pf; MTLResourceID view_rid; uint32_t stamp; } fg_tvp_tag_t;
typedef struct { uint32_t w, h; MTLPixelFormat pf, raw_pf; MTLTextureUsage usage; MTLResourceID rid, raw_rid; } fg_owned_tag_t;
typedef struct { const void *ptr; uint64_t rid; uint32_t w, h; MTLPixelFormat pf; MTLTextureType tt; MTLTextureUsage usage; } fg_tex_tag_t;
typedef struct {
    uint32_t l0w, l0h, l1w, l1h, l2w, l2h, iw, ih;
    MTLTextureUsage mot_use;
    MTLResourceID l0_rid[2], l1_rid[2], l2_rid[2], m2_rid[2], m1_rid, m0_rid, cut_l0_rid, mot_rid;
    uint32_t m1_ml_w, m1_ml_h;
    MTLResourceID m1_ml_rid;
    uint64_t stat_gpu[FG_OUT_RING], u_gpu[FG_OUT_RING], ind_gpu[FG_OUT_RING], tiles_gpu[FG_OUT_RING];
    void *stat_ptr[FG_OUT_RING], *u_ptr[FG_OUT_RING], *ind_ptr[FG_OUT_RING];
    uint32_t tiles_cap[FG_OUT_RING];
} fg_me_tag_t;
static id<MTLTextureViewPool> g_fg_tvp;   // dedicated 16-slot (3x4 partitioned) display-link view pool for sRGB col_raw (indexed by ai * 4 + way)
static MTLTextureViewDescriptor *g_fg_tvp_desc;
static fg_tvp_tag_t g_fg_tvp_tag[FG_OUT_RING][FG_TVP_WAYS];
static uint32_t g_fg_tvp_clock;
static _Atomic uint64_t g_fg_tvp_hits, g_fg_tvp_cache_hits, g_fg_tvp_cache_misses;
static fg_owned_tag_t g_fg_out_tag, g_fg_in_tag, g_fg_win_tag;
static fg_tex_tag_t g_fg_src_tag[FG_TEX_TAG_N], g_fg_dep_tag[FG_TEX_TAG_N];
static uint32_t g_fg_src_tag_next, g_fg_dep_tag_next;
static fg_me_tag_t g_fg_me_tag;
static struct { const void *fi; MTLTextureUsage out_u, col_u, mot_u; } g_fg_fi_usage_tag;
static MTLResourceID g_fg_me_samp_rid;
static uint64_t g_fg_mpp_wbuf_gpu;
static uint64_t g_fg_res_need;
static inline const fg_tex_tag_t *fg_tex_tag_get(fg_tex_tag_t cache[FG_TEX_TAG_N], uint32_t *next_slot, id<MTLTexture> t) {
    if (!t) return NULL;
    const void *p = (__bridge const void *)t;
    uint64_t rid = t.gpuResourceID._impl;
    if (rid != 0) {
        for (int i = 0; i < FG_TEX_TAG_N; i++) {
            if (cache[i].ptr == p && cache[i].rid == rid) return &cache[i];
        }
    }
    uint32_t slot = (*next_slot)++ & (FG_TEX_TAG_N - 1u);
    cache[slot] = (fg_tex_tag_t){
        .ptr = p, .rid = rid,
        .w = (uint32_t)t.width, .h = (uint32_t)t.height,
        .pf = t.pixelFormat, .tt = t.textureType, .usage = t.usage,
    };
    return &cache[slot];
}
static inline int fg_crop_rect(uint32_t sw, uint32_t sh, const int crop[4], NSUInteger r[4]) {
    r[0] = 0; r[1] = 0; r[2] = sw; r[3] = sh;
    if (!crop || !(crop[2] || crop[3])) return 1;
    if (crop[0] < 0 || crop[1] < 0 || crop[2] <= 0 || crop[3] <= 0 ||
        (uint64_t)crop[0] + (uint64_t)crop[2] > sw || (uint64_t)crop[1] + (uint64_t)crop[3] > sh) {
        MLOG("[RED] present crop out of bounds: %d,%d %dx%d / source texture %ux%u", crop[0], crop[1], crop[2], crop[3], sw, sh);
        return 0;
    }
    r[0] = (NSUInteger)crop[0]; r[1] = (NSUInteger)crop[1]; r[2] = (NSUInteger)crop[2]; r[3] = (NSUInteger)crop[3];
    return 1;
}
static inline MTLResourceID fg_tvp_cached_view_rid(int ai, id<MTLTexture> tex, uint64_t trid, MTLPixelFormat pf) {
    if (ai < 0 || ai >= FG_OUT_RING || !tex) return (MTLResourceID){0};
    if (!g_fg_tvp) {
        MTLResourceViewPoolDescriptor *vpd = [MTLResourceViewPoolDescriptor new];
        vpd.resourceViewCount = FG_TVP_SLOTS;
        vpd.label = @"framegen col_raw tvp";
        NSError *ve = nil;
        g_fg_tvp = [g_dev newTextureViewPoolWithDescriptor:vpd error:&ve];
        memset(g_fg_tvp_tag, 0, sizeof g_fg_tvp_tag);
        g_fg_tvp_clock = 0;
        if (!g_fg_tvp) return (MTLResourceID){0};
    }
    const void *tp = (__bridge const void *)tex;
    fg_tvp_tag_t *row = g_fg_tvp_tag[ai];
    int empty = -1, victim = 0;
    uint32_t oldest = UINT32_MAX;
    for (int way = 0; way < FG_TVP_WAYS; way++) {
        if (row[way].tex == tp && row[way].tex_rid == trid && trid != 0 && row[way].pf == pf && row[way].view_rid._impl != 0) {
            if (++g_fg_tvp_clock == 0) g_fg_tvp_clock = 1;
            row[way].stamp = g_fg_tvp_clock;
            atomic_fetch_add_explicit(&g_fg_tvp_hits, 1, memory_order_relaxed);
            atomic_fetch_add_explicit(&g_fg_tvp_cache_hits, 1, memory_order_relaxed);
            return row[way].view_rid;
        }
        if (row[way].view_rid._impl == 0) {
            if (empty < 0) empty = way;
        } else if (row[way].stamp < oldest) {
            oldest = row[way].stamp;
            victim = way;
        }
    }
    int way = empty >= 0 ? empty : victim;
    if (!g_fg_tvp_desc) g_fg_tvp_desc = [MTLTextureViewDescriptor new];
    g_fg_tvp_desc.pixelFormat = pf;
    g_fg_tvp_desc.textureType = tex.textureType;
    g_fg_tvp_desc.levelRange = NSMakeRange(0, tex.mipmapLevelCount);
    g_fg_tvp_desc.sliceRange = NSMakeRange(0, tex.arrayLength);
    g_fg_tvp_desc.swizzle = MTLTextureSwizzleChannelsDefault;
    MTLResourceID rid = [g_fg_tvp setTextureView:tex descriptor:g_fg_tvp_desc atIndex:(NSUInteger)(ai * FG_TVP_WAYS + way)];
    if (++g_fg_tvp_clock == 0) g_fg_tvp_clock = 1;
    row[way] = (fg_tvp_tag_t){ .tex = tp, .tex_rid = trid, .pf = pf, .view_rid = rid, .stamp = g_fg_tvp_clock };
    atomic_fetch_add_explicit(&g_fg_tvp_hits, 1, memory_order_relaxed);
    atomic_fetch_add_explicit(&g_fg_tvp_cache_misses, 1, memory_order_relaxed);
    return rid;
}
static inline MTLResourceID fg_tvp_cached_view(int ai, id<MTLTexture> tex, MTLPixelFormat pf) {
    if (!tex) return (MTLResourceID){0};
    return fg_tvp_cached_view_rid(ai, tex, tex.gpuResourceID._impl, pf);
}
static id<MTLTexture> g_fg_me_l0[2], g_fg_me_l1[2], g_fg_me_l2[2];
static id<MTLTexture> g_fg_me_m2[2], g_fg_me_m1, g_fg_me_m0, g_fg_me_cut_l0, g_fg_me_mot;
static id<MTLTexture> g_fg_prev_col, g_fg_ui_persist[2];
static id<MTLComputePipelineState> g_fg_me_pso_ui_mask;
static struct { MTLPixelFormat pf; id<MTLRenderPipelineState> pso; } g_fg_smfg_pso[FG_CUT_PSO_MAX];
static int g_fg_smfg_pso_n;
static id<MTL4ArgumentTable> g_fg_smfg_at;
static id<MTLBuffer> g_fg_smfg_u[3];
static MTL4RenderPassDescriptor *g_fg_smfg_rp;
static int g_fg_prev_col_valid, g_fg_ui_flip, g_fg_ui_reset, g_fg_mfx_warmup;
typedef struct { uint32_t w, h; float inv_full[2], mv_scale[2], mv_uv_scale[2], disocc_thr; uint32_t flags; } fg_smfg_params_t;
static id<MTLBuffer> g_fg_me_stat[3], g_fg_me_u[3], g_fg_me_indirect[3], g_fg_me_tiles[3];
static int g_fg_me_prev_valid, g_fg_me_prev_slot;
static int g_fg_me_m2_valid, g_fg_me_prewarmed;
static uint64_t g_fg_me_prev_ticket;
static _Atomic int g_fg_cut_reset, g_fg_me_prev_still;
static _Atomic uint64_t g_fg_me_runs, g_fg_me_cuts;
static int fg_me_init(void) {
    if (g_fg_me_init_state) {
        const int has_ane_pack = (g_fg_me_pso_ane_pack_strided != nil && nvn_ane_eval_f16_strided != NULL) ||
                                 (g_fg_me_pso_ane_pack != nil);
        if (g_fg_me_init_state == 1 && has_ane_pack && g_fg_me_pso_ane_unpack &&
            fg_ane_active_wanted() && atomic_load_explicit(&g_fg_ane_state, memory_order_acquire) == 0) {
            fg_ane_load_async();
        }
        return g_fg_me_init_state == 1;
    }
    if (!g_dev) return 0;
    NSError *e = nil;
    id<MTLLibrary> lib = host_msl_lib(g_dev, "framegen", &e);
    id<MTL4Compiler> comp = mtl_comp4();
    if (!lib || !comp) {
        g_fg_me_init_state = 2;
        MLOG("[RED] frame generation: cannot load precompiled host GPU motion estimator library: %s", e ? e.localizedDescription.UTF8String : "no error given");
        return 0;
    }
    static NSString *const names[7] = {
        @"fg_me_pyramid", @"fg_me_coarse", @"fg_me_refine_l1",
        @"fg_me_solve_l0", @"fg_me_upsample_m0", @"fg_me_upsample_mot", @"fg_me_cut_guard"
    };
    static const int use_simd[7] = { 1, 1, 1, 1, 1, 1, 1 };
    id<MTLComputePipelineState> psos[7] = {nil};
    for (int i = 0; i < 7; i++) {
        psos[i] = use_simd[i] ? host_msl_cps_simd(comp, lib, names[i], nil, &e)
                              : host_msl_cps(comp, lib, names[i], nil, &e);
        if (!psos[i]) {
            g_fg_me_init_state = 2;
            MLOG("[RED] frame generation: cannot create %s compute pipeline: %s", names[i].UTF8String, e ? e.localizedDescription.UTF8String : "no error given");
            return 0;
        }
    }
    if (psos[0].maxTotalThreadsPerThreadgroup < 256 || psos[1].maxTotalThreadsPerThreadgroup < 64 || psos[2].maxTotalThreadsPerThreadgroup < 64 ||
        psos[3].maxTotalThreadsPerThreadgroup < 64 || psos[4].maxTotalThreadsPerThreadgroup < 64 || psos[5].maxTotalThreadsPerThreadgroup < 64 ||
        psos[6].maxTotalThreadsPerThreadgroup < 64) {
        g_fg_me_init_state = 2;
        MLOG("[RED] frame generation: host GPU motion estimator threadgroup capacity too small (pyr=%lu coarse=%lu refine=%lu solve=%lu up_m0=%lu up=%lu guard=%lu)",
             (unsigned long)psos[0].maxTotalThreadsPerThreadgroup,
             (unsigned long)psos[1].maxTotalThreadsPerThreadgroup,
             (unsigned long)psos[2].maxTotalThreadsPerThreadgroup,
             (unsigned long)psos[3].maxTotalThreadsPerThreadgroup,
             (unsigned long)psos[4].maxTotalThreadsPerThreadgroup,
             (unsigned long)psos[5].maxTotalThreadsPerThreadgroup,
             (unsigned long)psos[6].maxTotalThreadsPerThreadgroup);
        return 0;
    }
    MTL4ArgumentTableDescriptor *ad = [MTL4ArgumentTableDescriptor new];
    ad.maxTextureBindCount = 6; ad.maxSamplerStateBindCount = 1; ad.maxBufferBindCount = 4; ad.initializeBindings = YES;
    id<MTL4ArgumentTable> at = [g_dev newArgumentTableWithDescriptor:ad error:&e];
    MTL4ArgumentTableDescriptor *cad = [MTL4ArgumentTableDescriptor new];
    cad.maxTextureBindCount = 2; cad.maxSamplerStateBindCount = 1; cad.maxBufferBindCount = 2; cad.initializeBindings = YES;
    id<MTL4ArgumentTable> cut_at = at ? [g_dev newArgumentTableWithDescriptor:cad error:&e] : nil;
    MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new];
    sd.minFilter = sd.magFilter = MTLSamplerMinMagFilterLinear;
    sd.sAddressMode = sd.tAddressMode = MTLSamplerAddressModeClampToEdge;
    sd.supportArgumentBuffers = YES;
    id<MTLSamplerState> samp = cut_at ? [g_dev newSamplerStateWithDescriptor:sd] : nil;
    if (!at || !cut_at || !samp) {
        g_fg_me_init_state = 2;
        MLOG("[RED] frame generation: cannot create host GPU motion estimator table/sampler: %s", e ? e.localizedDescription.UTF8String : "no error given");
        return 0;
    }
    g_fg_me_pso_pyr = psos[0]; g_fg_me_pso_coarse = psos[1];
    g_fg_me_pso_refine = psos[2]; g_fg_me_pso_solve = psos[3];
    g_fg_me_pso_up_m0 = psos[4]; g_fg_me_pso_up = psos[5]; g_fg_me_pso_guard = psos[6];
    g_fg_me_pso_ane_pack_strided = host_msl_cps(comp, lib, @"fg_ane_pack_l1_strided", nil, &e);
    if (!g_fg_me_pso_ane_pack_strided || !nvn_ane_eval_f16_strided) {
        g_fg_me_pso_ane_pack = host_msl_cps(comp, lib, @"fg_ane_pack_l1", nil, &e);
    }
    g_fg_me_pso_ane_unpack = host_msl_cps_simd(comp, lib, @"fg_ane_unpack_m1", nil, &e);
    g_fg_me_pso_ui_mask = host_msl_cps(comp, lib, @"fg_openfg_ui_mask", nil, &e);
    if (g_fg_me_pso_ui_mask && g_fg_me_pso_ui_mask.maxTotalThreadsPerThreadgroup < 128) g_fg_me_pso_ui_mask = nil;
    MTL4ArgumentTableDescriptor *smad = [MTL4ArgumentTableDescriptor new];
    smad.maxTextureBindCount = 4; smad.maxBufferBindCount = 1; smad.initializeBindings = YES;
    g_fg_smfg_at = [g_dev newArgumentTableWithDescriptor:smad error:&e];
    g_fg_me_up_256 = psos[4].maxTotalThreadsPerThreadgroup >= 256;
    g_fg_me_at = at; g_fg_cut_at = cut_at; g_fg_me_samp = samp; g_fg_me_samp_rid = samp.gpuResourceID; g_fg_me_init_state = 1;
    if (((g_fg_me_pso_ane_pack_strided && nvn_ane_eval_f16_strided) || g_fg_me_pso_ane_pack) &&
        g_fg_me_pso_ane_unpack && fg_ane_active_wanted()) fg_ane_load_async();
    MLOG("frame generation: host Metal 4 GPU hierarchical luma+depth motion estimator & active-tile render cut-guard initialized (DM_FRAMEGEN_HOST_MOTION=1)");
    return 1;
}
static id<MTLRenderPipelineState> fg_cut_pso_for(MTLPixelFormat pf) {
    if (!pf || !g_dev) return nil;
    for (int i = 0; i < g_fg_out_cut_pso_n; i++) {
        if (g_fg_out_cut_pso[i].pf == pf) return g_fg_out_cut_pso[i].pso;
    }
    NSError *e = nil;
    id<MTLLibrary> lib = host_msl_lib(g_dev, "framegen", &e);
    id<MTL4Compiler> comp = lib ? mtl_comp4() : nil;
    if (!lib || !comp) return nil;
    MTL4LibraryFunctionDescriptor *vs = [MTL4LibraryFunctionDescriptor new];
    vs.library = lib; vs.name = @"fg_cut_guard_vs";
    MTL4LibraryFunctionDescriptor *fs = [MTL4LibraryFunctionDescriptor new];
    fs.library = lib; fs.name = @"fg_cut_guard_fs";
    MTL4RenderPipelineDescriptor *d = [MTL4RenderPipelineDescriptor new];
    d.vertexFunctionDescriptor = vs;
    d.fragmentFunctionDescriptor = fs;
    d.rasterSampleCount = 1;
    d.label = [NSString stringWithFormat:@"fg_cut_guard/%lu", (unsigned long)pf];
    MTL4RenderPipelineColorAttachmentDescriptor *ca = d.colorAttachments[0];
    ca.pixelFormat = pf;
    ca.writeMask = MTLColorWriteMaskAll;
    ca.blendingState = MTL4BlendStateEnabled;
    ca.sourceRGBBlendFactor = MTLBlendFactorSourceAlpha;
    ca.destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
    ca.rgbBlendOperation = MTLBlendOperationAdd;
    ca.sourceAlphaBlendFactor = MTLBlendFactorSourceAlpha;
    ca.destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
    ca.alphaBlendOperation = MTLBlendOperationAdd;
    id<MTLRenderPipelineState> pso = [comp newRenderPipelineStateWithDescriptor:d compilerTaskOptions:nil error:&e];
    if (!pso) {
        MLOG("[RED] frame generation: cannot create fg_cut_guard render pipeline for format %lu: %s",
             (unsigned long)pf, e ? e.localizedDescription.UTF8String : "no error given");
        return nil;
    }
    if (g_fg_out_cut_pso_n < FG_CUT_PSO_MAX) {
        g_fg_out_cut_pso[g_fg_out_cut_pso_n].pf = pf;
        g_fg_out_cut_pso[g_fg_out_cut_pso_n].pso = pso;
        g_fg_out_cut_pso_n++;
    } else {
        defer_obj_unref(g_fg_out_cut_pso[0].pso);
        g_fg_out_cut_pso[0].pf = pf;
        g_fg_out_cut_pso[0].pso = pso;
    }
    return pso;
}
static id<MTLRenderPipelineState> fg_smfg_pso_for(MTLPixelFormat pf) {
    if (!pf || !g_dev) return nil;
    for (int i = 0; i < g_fg_smfg_pso_n; i++) {
        if (g_fg_smfg_pso[i].pf == pf) return g_fg_smfg_pso[i].pso;
    }
    NSError *e = nil;
    id<MTLLibrary> lib = host_msl_lib(g_dev, "framegen", &e);
    id<MTL4Compiler> comp = lib ? mtl_comp4() : nil;
    if (!lib || !comp) return nil;
    MTL4LibraryFunctionDescriptor *vs = [MTL4LibraryFunctionDescriptor new];
    vs.library = lib; vs.name = @"fg_smfg_vs";
    MTL4LibraryFunctionDescriptor *fs = [MTL4LibraryFunctionDescriptor new];
    fs.library = lib; fs.name = @"fg_smfg_fs";
    MTL4RenderPipelineDescriptor *d = [MTL4RenderPipelineDescriptor new];
    d.vertexFunctionDescriptor = vs; d.fragmentFunctionDescriptor = fs; d.rasterSampleCount = 1;
    d.label = [NSString stringWithFormat:@"fg_smfg/%lu", (unsigned long)pf];
    d.colorAttachments[0].pixelFormat = pf;
    d.colorAttachments[0].writeMask = MTLColorWriteMaskAll;
    id<MTLRenderPipelineState> pso = [comp newRenderPipelineStateWithDescriptor:d compilerTaskOptions:nil error:&e];
    if (!pso) {
        MLOG("[RED] frame generation: cannot create fg_smfg render pipeline for format %lu: %s",
             (unsigned long)pf, e ? e.localizedDescription.UTF8String : "no error given");
        return nil;
    }
    if (g_fg_smfg_pso_n < FG_CUT_PSO_MAX) {
        g_fg_smfg_pso[g_fg_smfg_pso_n].pf = pf;
        g_fg_smfg_pso[g_fg_smfg_pso_n].pso = pso;
        g_fg_smfg_pso_n++;
    } else {
        defer_obj_unref(g_fg_smfg_pso[0].pso);
        g_fg_smfg_pso[0].pf = pf;
        g_fg_smfg_pso[0].pso = pso;
    }
    return pso;
}
static id<MTLRenderPipelineState> fg_ds_pso_for(MTLPixelFormat pf) {
    if (!pf || !g_dev) return nil;
    if (!g_fg_ds_at) {
        MTL4ArgumentTableDescriptor *ad = [MTL4ArgumentTableDescriptor new];
        ad.maxTextureBindCount = 1; ad.maxSamplerStateBindCount = 1; ad.maxBufferBindCount = 1;
        ad.label = @"fg_ds_at";
        g_fg_ds_at = [g_dev newArgumentTableWithDescriptor:ad error:nil];
    }
    if (!g_fg_ds_samp) {
        MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new];
        sd.minFilter = MTLSamplerMinMagFilterLinear; sd.magFilter = MTLSamplerMinMagFilterLinear;
        sd.sAddressMode = MTLSamplerAddressModeClampToEdge; sd.tAddressMode = MTLSamplerAddressModeClampToEdge;
        sd.supportArgumentBuffers = YES;
        g_fg_ds_samp = [g_dev newSamplerStateWithDescriptor:sd];
    }
    if (!g_fg_ds_at || !g_fg_ds_samp) return nil;
    for (int i = 0; i < g_fg_ds_pso_n; i++) {
        if (g_fg_ds_pso[i].pf == pf) return g_fg_ds_pso[i].pso;
    }
    NSError *e = nil;
    id<MTLLibrary> lib = host_lib("present", &e);
    id<MTLRenderPipelineState> pso = lib ? host_rps(lib, @"vs", @"fs", 1, &pf, nil, 1, &e) : nil;
    if (!pso) {
        MLOG("[RED] frame generation: cannot create downsample render pipeline for format %lu: %s",
             (unsigned long)pf, e ? e.localizedDescription.UTF8String : "no error given");
        return nil;
    }
    if (g_fg_ds_pso_n < FG_CUT_PSO_MAX) {
        g_fg_ds_pso[g_fg_ds_pso_n].pf = pf;
        g_fg_ds_pso[g_fg_ds_pso_n].pso = pso;
        g_fg_ds_pso_n++;
    } else {
        defer_obj_unref(g_fg_ds_pso[0].pso);
        g_fg_ds_pso[0].pf = pf;
        g_fg_ds_pso[0].pso = pso;
    }
    return pso;
}
static int fg_ds_dep_init(void) {
    if (g_fg_ds_dep_pso && g_fg_ds_dep_dss && g_fg_ds_dep_at) return 1;
    if (!g_dev) return 0;
    NSError *e = nil;
    id<MTLLibrary> lib = host_msl_lib(g_dev, "framegen", &e);
    id<MTL4Compiler> comp = lib ? mtl_comp4() : nil;
    if (!lib || !comp) return 0;
    if (!g_fg_ds_dep_pso) {
        MTL4LibraryFunctionDescriptor *vs = [MTL4LibraryFunctionDescriptor new];
        vs.library = lib; vs.name = @"fg_ds_dep_vs";
        MTL4LibraryFunctionDescriptor *fs = [MTL4LibraryFunctionDescriptor new];
        fs.library = lib; fs.name = @"fg_ds_dep_fs";
        MTL4RenderPipelineDescriptor *d = [MTL4RenderPipelineDescriptor new];
        d.vertexFunctionDescriptor = vs;
        d.fragmentFunctionDescriptor = fs;
        d.rasterSampleCount = 1;
        d.label = @"fg_ds_dep";
        g_fg_ds_dep_pso = [comp newRenderPipelineStateWithDescriptor:d compilerTaskOptions:nil error:&e];
        if (!g_fg_ds_dep_pso) {
            MLOG("[RED] frame generation: cannot create fg_ds_dep depth downsample pipeline: %s", e ? e.localizedDescription.UTF8String : "no error given");
            return 0;
        }
    }
    if (!g_fg_ds_dep_dss) {
        MTLDepthStencilDescriptor *dsd = [MTLDepthStencilDescriptor new];
        dsd.depthWriteEnabled = YES;
        dsd.depthCompareFunction = MTLCompareFunctionAlways;
        g_fg_ds_dep_dss = [g_dev newDepthStencilStateWithDescriptor:dsd];
    }
    if (!g_fg_ds_dep_at) {
        MTL4ArgumentTableDescriptor *ad = [MTL4ArgumentTableDescriptor new];
        ad.maxTextureBindCount = 1; ad.maxBufferBindCount = 1; ad.initializeBindings = YES;
        ad.label = @"fg_ds_dep_at";
        g_fg_ds_dep_at = [g_dev newArgumentTableWithDescriptor:ad error:&e];
    }
    return g_fg_ds_dep_pso && g_fg_ds_dep_dss && g_fg_ds_dep_at;
}
static const fg_hud_pso_slot *fg_hud_pipeline_for(MTLPixelFormat format, int hdr_to_sdr) {
    hdr_to_sdr = hdr_to_sdr ? 1 : 0;
    for (int i = 0; i < g_fg_hud_pso_n; i++) {
        if (g_fg_hud_psos[i].fmt == format && g_fg_hud_psos[i].hdr_to_sdr == hdr_to_sdr) return &g_fg_hud_psos[i];
    }
    if (!g_dev) return NULL;
    NSError *e = nil;
    id<MTLLibrary> lib = host_lib("present", &e);
    if (!lib) return NULL;
    int edr = format == MTLPixelFormatRGBA16Float;
    int p3 = format == MTLPixelFormatBGR10A2Unorm || format == MTLPixelFormatBGR10_XR;
    id<MTLRenderPipelineState> pso = nil, rcas_pso = nil, neural_pso = nil, rcas_neural_pso = nil;
    if (hdr_to_sdr && !edr) {
        pso = host_rps(lib, @"vs", @"fs_hdr_to_sdr_fg_hud", 1, &format, nil, 1, &e);
        if (pso) rcas_pso = host_rps(lib, @"vs", @"fs_rcas_hdr_to_sdr_fg_hud", 1, &format, nil, 1, &e);
    }
    if (!pso) {
        NSString *fs_name = edr ? @"fs_edr_fg_hud" : p3 ? @"fs_p3_fg_hud" : @"fs_fg_hud";
        NSString *rcas_name = edr ? @"fs_rcas_edr_fg_hud" : p3 ? @"fs_rcas_p3_fg_hud" : @"fs_rcas_fg_hud";
        pso = host_rps(lib, @"vs", fs_name, 1, &format, nil, 1, &e);
        if (!pso) return NULL;
        rcas_pso = host_rps(lib, @"vs", rcas_name, 1, &format, nil, 1, &e);
    }
    if (edr && !hdr_to_sdr && autohdr_neural_wanted()) {
        neural_pso = host_rps(lib, @"vs", @"fs_edr_neural_fg_hud", 1, &format, nil, 1, &e);
        rcas_neural_pso = neural_pso ? host_rps(lib, @"vs", @"fs_rcas_edr_neural_fg_hud", 1, &format, nil, 1, &e) : nil;
    }
    int idx = g_fg_hud_pso_n < FG_HUD_PSO_MAX ? g_fg_hud_pso_n++ : (FG_HUD_PSO_MAX - 1);
    g_fg_hud_psos[idx] = (fg_hud_pso_slot){
        .fmt = format, .hdr_to_sdr = hdr_to_sdr,
        .pso = pso, .rcas_pso = rcas_pso,
        .neural_pso = neural_pso, .rcas_neural_pso = rcas_neural_pso,
    };
    return &g_fg_hud_psos[idx];
}
static int fg_max_1080_on(void) {
    static int v = -1;
    if (v < 0) {
        const char *e = getenv("DM_FRAMEGEN_MAX_1080");
#if TARGET_OS_IPHONE
        v = (e && *e) ? (atoi(e) != 0) : 1;
#else
        v = (e && *e) ? (atoi(e) != 0) : 0;
#endif
    }
    return v;
}
static void fg_work_dims(const fg_cap *c, uint32_t src_w, uint32_t src_h, const NSUInteger r[4], NSUInteger *out_w, NSUInteger *out_h) {
    NSUInteger base_w = r[2], base_h = r[3];
    *out_w = base_w; *out_h = base_h;
    if (!c || !fg_max_1080_on()) return;
    // Anchor same-aspect DRS sub-crops inside a >1080p swapchain (e.g. 1.5x Ounce 2880x1620) to one stable <=1080p canvas.
    if ((src_w > 1920u || src_h > 1080u) && r[0] == 0 && r[1] == 0 && base_w > 0 && base_h > 0 &&
        fg_rect_aspect_match(src_w, src_h, 0, 0, base_w, base_h)) {
        base_w = src_w; base_h = src_h;
    } else if (base_w <= 1920 && base_h <= 1080 && r[0] == 0 && r[1] == 0 && (base_w < src_w || base_h < src_h) &&
               base_w > 0 && base_h > 0 && fg_rect_aspect_match(src_w, src_h, 0, 0, base_w, base_h)) {
        // Reuse an already-created larger same-aspect <=1080p interpolator across downward DRS oscillations (while keeping fixed 720p handheld at 720p).
        NSUInteger best_w = 0, best_h = 0;
        os_unfair_lock_lock(&g_fg_lk);
        if ((g_fg_fi.state == 1 || g_fg_fi.state == 2) &&
            g_fg_fi.key[1] > base_w && g_fg_fi.key[1] <= 1920 &&
            g_fg_fi.key[2] > base_h && g_fg_fi.key[2] <= 1080 &&
            fg_rect_aspect_match(g_fg_fi.key[1], g_fg_fi.key[2], 0, 0, base_w, base_h)) {
            best_w = g_fg_fi.key[1]; best_h = g_fg_fi.key[2];
        } else {
            for (int i = 0; i < FG_FI_CACHE; i++) {
                if (!g_fg_fi_cache[i].fi) continue;
                NSUInteger cw = g_fg_fi_cache[i].key[1], ch = g_fg_fi_cache[i].key[2];
                if (cw > base_w && cw <= 1920 && ch > base_h && ch <= 1080 &&
                    fg_rect_aspect_match(cw, ch, 0, 0, base_w, base_h)) {
                    if (!best_w || cw * ch > best_w * best_h) { best_w = cw; best_h = ch; }
                }
            }
        }
        os_unfair_lock_unlock(&g_fg_lk);
        if (best_w && best_h) { *out_w = best_w; *out_h = best_h; return; }
    }
    if (base_w <= 1920 && base_h <= 1080) { *out_w = base_w; *out_h = base_h; return; }
    double sx = 1920.0 / (double)base_w, sy = 1080.0 / (double)base_h;
    double s = sx < sy ? sx : sy;
    NSUInteger w = ((NSUInteger)lround((double)base_w * s) + 1u) & ~(NSUInteger)1u;
    NSUInteger h = ((NSUInteger)lround((double)base_h * s) + 1u) & ~(NSUInteger)1u;
    if (w > 1920) w = 1920;
    if (h > 1080) h = 1080;
    if (w >= 64 && h >= 64) { *out_w = w; *out_h = h; }
}
static id<MTLTexture> fg_me_tex(id<MTLTexture> old, MTLPixelFormat pf, NSUInteger w, NSUInteger h, MTLTextureUsage use, NSString *label) {
    if (old && old.pixelFormat == pf && old.width == w && old.height == h && (old.usage & use) == use) return old;
    if (old) defer_obj_release(old);
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:pf width:w height:h mipmapped:NO];
    d.storageMode = MTLStorageModePrivate; d.usage = use;
    id<MTLTexture> t = [g_dev newTextureWithDescriptor:d];
    if (t) { t.label = label; res_add(t); }
    return t;
}
static inline int fg_me_ensure_m1_ml(NSUInteger w1, NSUInteger h1) {
    if (g_fg_me_m1_ml && g_fg_me_tag.m1_ml_w == w1 && g_fg_me_tag.m1_ml_h == h1) return 1;
    MTLTextureUsage rw = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    g_fg_me_m1_ml = fg_me_tex(g_fg_me_m1_ml, MTLPixelFormatRG16Float, w1, h1, rw, @"framegen me m1 ml");
    if (g_fg_me_m1_ml) {
        g_fg_me_tag.m1_ml_w = (uint32_t)w1;
        g_fg_me_tag.m1_ml_h = (uint32_t)h1;
        g_fg_me_tag.m1_ml_rid = g_fg_me_m1_ml.gpuResourceID;
        return 1;
    }
    g_fg_me_tag.m1_ml_w = 0; g_fg_me_tag.m1_ml_h = 0; g_fg_me_tag.m1_ml_rid = (MTLResourceID){0};
    return 0;
}
static int fg_me_ensure_res(NSUInteger w0, NSUInteger h0, NSUInteger w1, NSUInteger h1, NSUInteger w2, NSUInteger h2, NSUInteger iw, NSUInteger ih, MTLTextureUsage mot_use, int ai) {
    MTLTextureUsage rw = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    MTLTextureUsage want_mot_use = mot_use | rw;
    int pyr_ok = g_fg_me_l0[0] && g_fg_me_l0[1] && g_fg_me_l1[0] && g_fg_me_l1[1] && g_fg_me_l2[0] && g_fg_me_l2[1]
              && g_fg_me_m2[0] && g_fg_me_m2[1] && g_fg_me_m1 && g_fg_me_m0 && g_fg_me_cut_l0 && g_fg_me_mot
              && g_fg_me_tag.l0w == w0 && g_fg_me_tag.l0h == h0
              && g_fg_me_tag.l1w == w1 && g_fg_me_tag.l1h == h1
              && g_fg_me_tag.l2w == w2 && g_fg_me_tag.l2h == h2
              && g_fg_me_tag.iw == iw && g_fg_me_tag.ih == ih
              && (g_fg_me_tag.mot_use & want_mot_use) == want_mot_use;
    if (!pyr_ok) {
        if (!g_fg_me_l0[0] || g_fg_me_tag.l0w != w0 || g_fg_me_tag.l0h != h0) { g_fg_me_prev_valid = 0; g_fg_me_prewarmed = 0; }
        if (!g_fg_me_m2[0] || g_fg_me_tag.l2w != w2 || g_fg_me_tag.l2h != h2) g_fg_me_m2_valid = 0;
        for (int i = 0; i < 2; i++) {
            g_fg_me_l0[i] = fg_me_tex(g_fg_me_l0[i], MTLPixelFormatR8Unorm, w0, h0, rw, @"framegen me l0");
            g_fg_me_l1[i] = fg_me_tex(g_fg_me_l1[i], MTLPixelFormatR8Unorm, w1, h1, rw, @"framegen me l1");
            g_fg_me_l2[i] = fg_me_tex(g_fg_me_l2[i], MTLPixelFormatR8Unorm, w2, h2, rw, @"framegen me l2");
            g_fg_me_m2[i] = fg_me_tex(g_fg_me_m2[i], MTLPixelFormatRG16Float, w2, h2, rw, @"framegen me m2");
        }
        g_fg_me_m1 = fg_me_tex(g_fg_me_m1, MTLPixelFormatRG16Float, w1, h1, rw, @"framegen me m1");
        g_fg_me_m0 = fg_me_tex(g_fg_me_m0, MTLPixelFormatRG16Float, w0, h0, rw, @"framegen me m0");
        g_fg_me_cut_l0 = fg_me_tex(g_fg_me_cut_l0, MTLPixelFormatR8Unorm, w0, h0, rw, @"framegen me cut l0");
        g_fg_me_mot = fg_me_tex(g_fg_me_mot, MTLPixelFormatRG16Float, iw, ih, want_mot_use, @"framegen me mot");
        if (g_fg_me_l0[0] && g_fg_me_l0[1] && g_fg_me_l1[0] && g_fg_me_l1[1] && g_fg_me_l2[0] && g_fg_me_l2[1]
            && g_fg_me_m2[0] && g_fg_me_m2[1] && g_fg_me_m1 && g_fg_me_m0 && g_fg_me_cut_l0 && g_fg_me_mot) {
            g_fg_me_tag.l0w = (uint32_t)w0; g_fg_me_tag.l0h = (uint32_t)h0;
            g_fg_me_tag.l1w = (uint32_t)w1; g_fg_me_tag.l1h = (uint32_t)h1;
            g_fg_me_tag.l2w = (uint32_t)w2; g_fg_me_tag.l2h = (uint32_t)h2;
            g_fg_me_tag.iw = (uint32_t)iw; g_fg_me_tag.ih = (uint32_t)ih;
            g_fg_me_tag.mot_use = g_fg_me_mot.usage;
            for (int i = 0; i < 2; i++) {
                g_fg_me_tag.l0_rid[i] = g_fg_me_l0[i].gpuResourceID;
                g_fg_me_tag.l1_rid[i] = g_fg_me_l1[i].gpuResourceID;
                g_fg_me_tag.l2_rid[i] = g_fg_me_l2[i].gpuResourceID;
                g_fg_me_tag.m2_rid[i] = g_fg_me_m2[i].gpuResourceID;
            }
            g_fg_me_tag.m1_rid = g_fg_me_m1.gpuResourceID;
            g_fg_me_tag.m0_rid = g_fg_me_m0.gpuResourceID;
            g_fg_me_tag.cut_l0_rid = g_fg_me_cut_l0.gpuResourceID;
            g_fg_me_tag.mot_rid = g_fg_me_mot.gpuResourceID;
            pyr_ok = 1;
        } else {
            g_fg_me_tag.l0w = g_fg_me_tag.l0h = g_fg_me_tag.l2w = g_fg_me_tag.l2h = 0;
        }
    }
    if (!g_fg_me_stat[ai]) {
        g_fg_me_stat[ai] = [g_dev newBufferWithLength:sizeof(fg_me_stat) options:MTLResourceStorageModeShared];
        if (g_fg_me_stat[ai]) {
            g_fg_me_stat[ai].label = @"framegen me stat";
            res_add(g_fg_me_stat[ai]);
            g_fg_me_tag.stat_gpu[ai] = g_fg_me_stat[ai].gpuAddress;
            g_fg_me_tag.stat_ptr[ai] = g_fg_me_stat[ai].contents;
        }
    }
    if (!g_fg_me_u[ai]) {
        g_fg_me_u[ai] = [g_dev newBufferWithLength:256 options:MTLResourceStorageModeShared];
        if (g_fg_me_u[ai]) {
            g_fg_me_u[ai].label = @"framegen me params";
            res_add(g_fg_me_u[ai]);
            g_fg_me_tag.u_gpu[ai] = g_fg_me_u[ai].gpuAddress;
            g_fg_me_tag.u_ptr[ai] = g_fg_me_u[ai].contents;
        }
    }
    if (!g_fg_me_indirect[ai]) {
        g_fg_me_indirect[ai] = [g_dev newBufferWithLength:256 options:MTLResourceStorageModeShared];
        if (g_fg_me_indirect[ai]) {
            g_fg_me_indirect[ai].label = @"framegen me indirect";
            res_add(g_fg_me_indirect[ai]);
            g_fg_me_tag.ind_gpu[ai] = g_fg_me_indirect[ai].gpuAddress;
            g_fg_me_tag.ind_ptr[ai] = g_fg_me_indirect[ai].contents;
        }
    }
    NSUInteger need_tiles = ((w0 + 7ul) / 8ul) * ((h0 + 7ul) / 8ul);
    if (!g_fg_me_tiles[ai] || g_fg_me_tag.tiles_cap[ai] < need_tiles) {
        if (g_fg_me_tiles[ai]) defer_obj_release(g_fg_me_tiles[ai]);
        g_fg_me_tiles[ai] = nil;
        g_fg_me_tag.tiles_gpu[ai] = 0;
        g_fg_me_tag.tiles_cap[ai] = 0;
        NSUInteger cap = need_tiles < 2048ul ? 2048ul : need_tiles;
        NSUInteger bytes = (cap * 4ul + 255ul) & ~255ul;
        g_fg_me_tiles[ai] = [g_dev newBufferWithLength:bytes options:MTLResourceStorageModePrivate];
        if (g_fg_me_tiles[ai]) {
            g_fg_me_tiles[ai].label = @"framegen me tiles";
            res_add(g_fg_me_tiles[ai]);
            g_fg_me_tag.tiles_gpu[ai] = g_fg_me_tiles[ai].gpuAddress;
            g_fg_me_tag.tiles_cap[ai] = (uint32_t)cap;
        }
    }
    return pyr_ok && g_fg_me_stat[ai] && g_fg_me_u[ai] && g_fg_me_indirect[ai] && g_fg_me_tiles[ai];
}
// Initialize inline Metal 4.1 MPPTensorOpsConvolution2d L1 flow refiner PSO + resident 8 KB FP16 HWIO weights buffer
static int fg_mpp_init(void) {
    if (g_fg_mpp_init_state) return g_fg_mpp_init_state == 1;
    if (!g_dev) return 0;
    NSError *e = nil;
    id<MTLLibrary> lib = host_msl_lib(g_dev, "framegen", &e);
    id<MTL4Compiler> comp = lib ? mtl_comp4() : nil;
    id<MTLComputePipelineState> pso = comp ? host_msl_cps_simd(comp, lib, @"fg_mpp_flow_l1", nil, &e) : nil;
    if (!pso || pso.maxTotalThreadsPerThreadgroup < 128) {
        g_fg_mpp_init_state = 2;
        MLOG("frame generation: inline MPPTensorOpsConvolution2d L1 flow refiner unavailable (%s); falling back to Core AI ML encoder",
             e ? e.localizedDescription.UTF8String : "threadgroup capacity < 128");
        return 0;
    }
    NSUInteger wbytes = (FG_MPP_WEIGHT_HALFS * sizeof(uint16_t) + 255ul) & ~255ul;
    if (wbytes < 8192ul) wbytes = 8192ul;
    id<MTLBuffer> wbuf = [g_dev newBufferWithLength:wbytes options:MTLResourceStorageModeShared];
    if (!wbuf) {
        g_fg_mpp_init_state = 2;
        MLOG("frame generation: cannot allocate %lu B inline MPP flow weight buffer", (unsigned long)wbytes);
        return 0;
    }
    memset(wbuf.contents, 0, wbytes);
    memcpy(wbuf.contents, k_fg_mpp_weights_fp16, sizeof(k_fg_mpp_weights_fp16));
    wbuf.label = @"framegen mpp flow weights";
    res_add(wbuf);
    res_commit();
    g_fg_me_pso_mpp_flow = pso;
    g_fg_mpp_wbuf = wbuf;
    g_fg_mpp_wbuf_gpu = wbuf.gpuAddress;
    g_fg_mpp_init_state = 1;
    MLOG("frame generation: inline Metal 4.1 MPPTensorOpsConvolution2d L1 flow refiner initialized (%u FP16 weights, %lu B resident)",
         FG_MPP_WEIGHT_HALFS, (unsigned long)wbytes);
    return 1;
}
// Unpack embedded Core AI .mtlpackage once atomically into NSTemporaryDirectory and compile pack/apply shaders
static int fg_ml_init(void) {
    if (g_fg_ml_init_state) return g_fg_ml_init_state == 1;
    if (!g_dev) return 0;
    NSError *e = nil;
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *dst = [NSTemporaryDirectory() stringByAppendingPathComponent:@("nx18_fg_coreai_" FG_COREAI_PKG_HASH ".mtlpackage")];
    NSString *manifest = [dst stringByAppendingPathComponent:@"manifest.json"];
    BOOL dst_ok = [fm fileExistsAtPath:dst];
    if (dst_ok) {
        for (unsigned i = 0; i < FG_COREAI_PKG_FILE_COUNT; i++) {
            NSString *rel = [NSString stringWithUTF8String:k_fg_coreai_files[i].rel_path];
            NSString *full = [dst stringByAppendingPathComponent:rel];
            BOOL is_dir = NO;
            NSDictionary *attrs = [fm fileExistsAtPath:full isDirectory:&is_dir] && !is_dir
                ? [fm attributesOfItemAtPath:full error:nil] : nil;
            if (!attrs || [attrs fileSize] != (unsigned long long)k_fg_coreai_files[i].len) {
                dst_ok = NO;
                break;
            }
        }
    }
    if (!dst_ok) {
        [fm removeItemAtPath:dst error:nil];
        NSString *tmp = [NSString stringWithFormat:@"%@.tmp.%d.%llu", dst, (int)getpid(), (unsigned long long)now_ns()];
        BOOL ok = [fm createDirectoryAtPath:tmp withIntermediateDirectories:YES attributes:nil error:&e];
        for (unsigned i = 0; ok && i < FG_COREAI_PKG_FILE_COUNT; i++) {
            NSString *rel = [NSString stringWithUTF8String:k_fg_coreai_files[i].rel_path];
            NSString *full = [tmp stringByAppendingPathComponent:rel];
            NSString *parent = [full stringByDeletingLastPathComponent];
            ok = [fm createDirectoryAtPath:parent withIntermediateDirectories:YES attributes:nil error:&e];
            if (ok) {
                NSData *d = [NSData dataWithBytesNoCopy:(void *)k_fg_coreai_files[i].data length:k_fg_coreai_files[i].len freeWhenDone:NO];
                ok = [d writeToFile:full options:0 error:&e];
            }
        }
        if (ok) {
            if (rename(tmp.fileSystemRepresentation, dst.fileSystemRepresentation) != 0) {
                [fm removeItemAtPath:tmp error:nil];
                ok = [fm fileExistsAtPath:manifest];
            }
        } else {
            [fm removeItemAtPath:tmp error:nil];
        }
        if (!ok) {
            g_fg_ml_init_state = 2;
            MLOG("frame generation: Core AI L1 flow refiner package unpack failed (%s); using block-match L1", e ? e.localizedDescription.UTF8String : "io error");
            return 0;
        }
    }
    id<MTLLibrary> mllib = [g_dev newLibraryWithURL:[NSURL fileURLWithPath:dst isDirectory:YES] error:&e];
    id<MTLLibrary> lib = mllib ? host_msl_lib(g_dev, "framegen", &e) : nil;
    id<MTL4Compiler> comp = lib ? mtl_comp4() : nil;
    id<MTLComputePipelineState> p_pack = comp ? host_msl_cps_simd(comp, lib, @"fg_ml_pack_l1", nil, &e) : nil;
    id<MTLComputePipelineState> p_apply = p_pack ? host_msl_cps_simd(comp, lib, @"fg_ml_apply_l1", nil, &e) : nil;
    MTL4ArgumentTableDescriptor *ad = [MTL4ArgumentTableDescriptor new];
    ad.maxBufferBindCount = 2; ad.initializeBindings = YES;
    id<MTL4ArgumentTable> mlat = p_apply ? [g_dev newArgumentTableWithDescriptor:ad error:&e] : nil;
    if (!mllib || !p_pack || !p_apply || !mlat || p_apply.maxTotalThreadsPerThreadgroup < 256) {
        g_fg_ml_init_state = 2;
        MLOG("frame generation: Core AI L1 flow refiner unavailable (%s); using block-match L1", e ? e.localizedDescription.UTF8String : "no error given");
        return 0;
    }
    g_fg_ml_lib = mllib; g_fg_me_pso_ml_pack = p_pack; g_fg_me_pso_ml_apply = p_apply; g_fg_ml_at = mlat;
    g_fg_ml_init_state = 1;
    MLOG("frame generation: Core AI Metal 4 L1 optical-flow refiner initialized (pkg %s, %s, %u B)", FG_COREAI_PKG_HASH, FG_COREAI_COMPRESSION, FG_COREAI_PKG_TOTAL_BYTES);
    return 1;
}
static int fg_ml_make_tensor_slot(NSUInteger w1, NSUInteger h1, NSUInteger s1, NSUInteger ch,
                                  __strong id<MTLBuffer> *buf_out, __strong id<MTLTensor> *ten_out, NSString *label) {
    MTLTensorDescriptor *td = [MTLTensorDescriptor new];
    td.dataType = MTLTensorDataTypeFloat16;
    td.usage = MTLTensorUsageMachineLearning | MTLTensorUsageCompute;
    td.storageMode = MTLStorageModePrivate;
    NSInteger dims[4] = {(NSInteger)w1, (NSInteger)h1, (NSInteger)ch, 1};
    NSInteger strides[4] = {1, (NSInteger)s1, (NSInteger)(s1 * h1), (NSInteger)(s1 * h1 * ch)};
    td.dimensions = [[MTLTensorExtents alloc] initWithRank:4 values:dims];
    td.strides = [[MTLTensorExtents alloc] initWithRank:4 values:strides];
    MTLSizeAndAlign sa = [g_dev tensorSizeAndAlignWithDescriptor:td];
    NSUInteger sz = sa.size < 4096ul ? 4096ul : sa.size;
    id<MTLBuffer> buf = [g_dev newBufferWithLength:sz options:MTLResourceStorageModePrivate];
    if (!buf) return 0;
    buf.label = label;
    NSError *e = nil;
    id<MTLTensor> ten = [buf newTensorWithDescriptor:td offset:0 error:&e];
    if (!ten) return 0;
    ten.label = label;
    res_add(buf); res_add(ten);
    *buf_out = buf; *ten_out = ten;
    return 1;
}
static int fg_ml_ensure_res(NSUInteger w1, NSUInteger h1, int ai) {
    if (w1 < 8 || h1 < 8 || w1 > 1024 || h1 > 1024) return 0;
    NSUInteger s1 = (w1 + 63ul) & ~63ul;   // 128-byte aligned row stride (64 FP16 elements)
    if (!g_fg_ml_pso || g_fg_ml_w1 != w1 || g_fg_ml_h1 != h1) {
        if (g_fg_ml_pso) defer_obj_unref(g_fg_ml_pso);
        if (g_fg_ml_heap) defer_obj_release(g_fg_ml_heap);
        g_fg_ml_pso = nil; g_fg_ml_heap = nil;
        for (int i = 0; i < 3; i++) {
            if (g_fg_ml_in_ten[i]) defer_obj_release(g_fg_ml_in_ten[i]);
            if (g_fg_ml_out_ten[i]) defer_obj_release(g_fg_ml_out_ten[i]);
            if (g_fg_ml_in_buf[i]) defer_obj_release(g_fg_ml_in_buf[i]);
            if (g_fg_ml_out_buf[i]) defer_obj_release(g_fg_ml_out_buf[i]);
            g_fg_ml_in_ten[i] = nil; g_fg_ml_out_ten[i] = nil;
            g_fg_ml_in_buf[i] = nil; g_fg_ml_out_buf[i] = nil;
        }
        MTL4LibraryFunctionDescriptor *fn = [MTL4LibraryFunctionDescriptor new];
        fn.library = g_fg_ml_lib; fn.name = @"main";
        MTL4MachineLearningPipelineDescriptor *md = [MTL4MachineLearningPipelineDescriptor new];
        md.machineLearningFunctionDescriptor = fn;
        NSInteger in_dims[4] = {(NSInteger)w1, (NSInteger)h1, 6, 1};
        [md setInputDimensions:[[MTLTensorExtents alloc] initWithRank:4 values:in_dims] atBufferIndex:0];
        NSError *e = nil;
        id<MTL4Compiler> comp = mtl_comp4();
        id<MTL4MachineLearningPipelineState> pso = comp ? [comp newMachineLearningPipelineStateWithDescriptor:md error:&e] : nil;
        if (!pso) {
            MLOG("frame generation: Core AI ML pipeline build failed for %lux%lu (%s)", (unsigned long)w1, (unsigned long)h1, e ? e.localizedDescription.UTF8String : "no error");
            return 0;
        }
        NSUInteger hsz = pso.intermediatesHeapSize;
        if (hsz < 16384ul) hsz = 16384ul;
        MTLHeapDescriptor *hd = [MTLHeapDescriptor new];
        hd.type = MTLHeapTypePlacement; hd.storageMode = MTLStorageModePrivate; hd.size = hsz;
        id<MTLHeap> heap = [g_dev newHeapWithDescriptor:hd];
        if (!heap) return 0;
        heap.label = @"framegen coreai heap"; res_add(heap);
        g_fg_ml_pso = pso; g_fg_ml_heap = heap;
        g_fg_ml_w1 = w1; g_fg_ml_h1 = h1; g_fg_ml_in_stride = s1; g_fg_ml_out_stride = s1;
    }
    if (!fg_me_ensure_m1_ml(w1, h1)) return 0;
    if (!g_fg_ml_in_ten[ai] && !fg_ml_make_tensor_slot(w1, h1, s1, 6, &g_fg_ml_in_buf[ai], &g_fg_ml_in_ten[ai], @"framegen coreai in")) return 0;
    if (!g_fg_ml_out_ten[ai] && !fg_ml_make_tensor_slot(w1, h1, s1, 3, &g_fg_ml_out_buf[ai], &g_fg_ml_out_ten[ai], @"framegen coreai out")) return 0;
    return g_fg_ml_pso && g_fg_ml_heap && g_fg_me_m1_ml && g_fg_ml_in_buf[ai] && g_fg_ml_in_ten[ai] && g_fg_ml_out_buf[ai] && g_fg_ml_out_ten[ai];
}
static inline void fg_me_dispatch_2d(id<MTL4ComputeCommandEncoder> ce, id<MTLComputePipelineState> pso, NSUInteger w, NSUInteger h) {
    NSUInteger tw = 16, th = 16;
    if (tw * th > pso.maxTotalThreadsPerThreadgroup) { tw = 8; th = 8; }
    [ce setComputePipelineState:pso];
    [ce dispatchThreadgroups:MTLSizeMake((w + tw - 1) / tw, (h + th - 1) / th, 1) threadsPerThreadgroup:MTLSizeMake(tw, th, 1)];
}
static uint64_t g_fg_fence[3], g_fg_done[3], g_fg_early_fence[3], g_fg_early_done[3], g_fg_early_ms_seq[3], g_fg_n;   // g_fg_done / g_fg_early_*: under g_pq_mu
static double g_fg_early_ms[3];   // under g_pq_mu
static _Atomic uint64_t g_fg_early_cb_commits;
static double g_fg_gpu[600]; static int g_fg_gpu_n;   // under g_pq_mu
// The last generated frame whose present pass ran the live present's MetalFX scaler or edge smoothing (g_fx_present, g_aa_present; under g_pq_mu): present_fx_idle releases
// neither while that frame is still on the GPU, as it waits for the last real present that ran them
static int g_fg_fx_ai, g_fg_aa_ai, g_fg_pfx_ai; static uint64_t g_fg_fx_seq, g_fg_aa_seq, g_fg_pfx_seq;
static int fg_pfx_busy(void) {
    pthread_mutex_lock(&g_pq_mu);
    int b = g_fg_pfx_seq && g_fg_done[g_fg_pfx_ai] < g_fg_pfx_seq;
    pthread_mutex_unlock(&g_pq_mu);
    return b;
}
static _Atomic uint64_t g_fg_idle;   // frames the display link took in a row without a generated frame
// A memory trim's request that the display link's side let go at its next frame without a generated frame: the generated frames counted when it was made (g_fg_gen_n), + 1; 0:
// none. A generated frame takes it back (fg_present_gen), and one made from a g_fg_idle read before a generated frame lapses (fg_idle_tick): generation runs again, all of it in use
static _Atomic uint64_t g_fg_trim_req, g_fg_gen_n;
static int fg_effect_busy(int aa) {   // aa: edge smoothing, else MetalFX or active FrameGen generation
    if (!fg_on()) return 0;
    pthread_mutex_lock(&g_pq_mu);
    int b;
    if (aa) {
        b = g_fg_aa_seq && g_fg_done[g_fg_aa_ai] < g_fg_aa_seq;
    } else {
        b = (g_fg_fx_seq && g_fg_done[g_fg_fx_ai] < g_fg_fx_seq) ||
            (atomic_load_explicit(&g_fg_idle, memory_order_relaxed) == 0 &&
             atomic_load_explicit(&g_fg_gen_n, memory_order_relaxed) > 0);
        for (int i = 0; !b && i < 3; i++) {
            if (g_fg_early_done[i] < g_fg_early_fence[i] || g_fg_done[i] < g_fg_fence[i]) b = 1;
        }
    }
    pthread_mutex_unlock(&g_pq_mu);
    return b;
}
// link_sync, at the 30 fps cap: whether frame generation keeps the 60 Hz link, where its generated frames take the ticks between. Only where it can generate: not while it steps
// aside for power, not before the game's upscaler gave it a capture (a game whose upscaler gives it nothing, DLSS without low-resolution motion or NDSR without
// DM_FRAMEGEN_MOTION=zero, never does), not without MetalFX's frame interpolator, and not while MetalFX made none for the capture's sizes and formats. There the 30 fps cap keeps its
// 30 Hz power-saving link. A movie, the menu or frames without an upscale keep the 60 Hz link once captures came: generation comes back on the next frame, without a change of rate
static int fg_zfg_link_held(void);
static void fg_zfg_release_working(int64_t *bytes_out);
static void fg_clear_multi_pending_locked(void);
static int g_zfg_init_state;
static int fg_keeps_60hz(void) {
    if (!fg_supported()) return 0;
    if (fg_zfg_on()) {
        if (fg_power_why() || g_zfg_init_state == 2) return 0;
        if (dm_movie_playing() && dm_gov_phase_now() == NX_GOV_PHASE_FMV_VIDEO) return 0;
        return 1;
    }
    if (fg_power_why() || !atomic_load_explicit(&g_fg_captured, memory_order_relaxed)) return 0;
    if (dm_movie_playing() && dm_gov_phase_now() == NX_GOV_PHASE_FMV_VIDEO) return 0;
    os_unfair_lock_lock(&g_fg_lk); int failed = g_fg_fi.state == 3; os_unfair_lock_unlock(&g_fg_lk);
    return !failed;
}
static int fg_keeps_120hz(void) {
    int tgt = mtl_fps_target();
    if (fg_zfg_on()) {
        int want_z120 = fg_zfg_4x_on() || (fg_zfg_on() && tgt == 60);
        return want_z120 && !fg_120_overbudget_now() && front_screen_capable_fps() >= 120 && fg_keeps_60hz();
    }
    int vrr_mid = fg_vrr_mid_target(tgt);
    int want_60_to_120 = fg_120_on() && !fg_120_overbudget_now();
    return (want_60_to_120 || vrr_mid) && front_screen_capable_fps() >= 120 && fg_keeps_60hz();
}
// What the display link's side made, let go after FG_IDLE_FRAMES frames it took without a generated frame, at a memory trim while it is not generating, or going to the background
// (fg_trim): G's output, the crop copy and the window-sized texture, its command allocators, command buffers and uv buffers, and the interpolator (one MetalFX did not make, or
// one being made, stays). g_fg_res_mu, which fg_present_gen holds, guards them: a trim going to the background takes it, as the link calls back nothing there
static pthread_mutex_t g_fg_res_mu = PTHREAD_MUTEX_INITIALIZER;
static int fg_link_held(void) {
    if (g_fg_out || g_fg_out_raw || g_fg_in || g_fg_win || g_fg_norm_dep || g_fg_norm_mot || g_fg_pres_rp || g_fg_ds_dep_rp
        || g_fg_alloc[0] || g_fg_alloc[1] || g_fg_alloc[2]
        || g_fg_pres_alloc[0] || g_fg_pres_alloc[1] || g_fg_pres_alloc[2]
        || g_fg_me_mot || g_fg_me_l0[0] || g_fg_me_m0 || g_fg_me_cut_l0 || g_fg_me_stat[0]
        || g_fg_prev_col || g_fg_ui_persist[0] || g_fg_smfg_u[0]
        || g_fg_me_indirect[0] || g_fg_me_tiles[0] || g_fg_tvp
        || g_fg_ml_pso || g_fg_ml_heap || g_fg_me_m1_ml || g_fg_ml_in_buf[0] || g_fg_ml_out_buf[0]
        || fg_zfg_link_held()) return 1;
    os_unfair_lock_lock(&g_fg_lk); int made = g_fg_fi.state == 2; os_unfair_lock_unlock(&g_fg_lk);
    return made;
}
// Under g_fg_res_mu, which fg_present_gen holds from its decision through its commit (no generated frame is being encoded meanwhile): whether a generated frame committed so far
// is still on the GPU, after waiting up to wait_ns for its feedback handler
static int fg_gen_in_flight(uint64_t wait_ns) {
    uint64_t until = now_ns() + wait_ns; int busy;
    pthread_mutex_lock(&g_pq_mu);
    for (;;) {
        busy = 0; for (int i = 0; i < 3; i++) busy |= (g_fg_early_done[i] < g_fg_early_fence[i]) || (g_fg_done[i] < g_fg_fence[i]);
        uint64_t t = now_ns(); if (!busy || t >= until) break;
        struct timespec ts = {(time_t)((until - t) / 1000000000ull), (long)((until - t) % 1000000000ull)};
        pthread_cond_timedwait_relative_np(&g_pq_cv, &g_pq_mu, &ts);
    }
    pthread_mutex_unlock(&g_pq_mu);
    return busy;
}
static int64_t fg_link_release(void) {   // under g_fg_res_mu: the bytes of the textures let go; -1 while a generated frame is still on the GPU (nothing let go)
    if (fg_gen_in_flight(0)) return -1;
    int64_t b = 0;
    id<MTLTexture> t[21] = {
        g_fg_out, g_fg_in, g_fg_win, g_fg_norm_dep, g_fg_norm_mot,
        g_fg_me_l0[0], g_fg_me_l0[1], g_fg_me_l1[0], g_fg_me_l1[1], g_fg_me_l2[0], g_fg_me_l2[1],
        g_fg_me_m2[0], g_fg_me_m2[1], g_fg_me_m1, g_fg_me_m1_ml, g_fg_me_m0, g_fg_me_cut_l0, g_fg_me_mot,
        g_fg_prev_col, g_fg_ui_persist[0], g_fg_ui_persist[1]
    };
    for (int i = 0; i < 21; i++) if (t[i]) { b += (int64_t)t[i].allocatedSize; res_remove(t[i]); }
    g_fg_out = g_fg_out_raw = g_fg_in = g_fg_win = g_fg_norm_dep = g_fg_norm_mot = nil;
    g_fg_me_l0[0] = g_fg_me_l0[1] = g_fg_me_l1[0] = g_fg_me_l1[1] = g_fg_me_l2[0] = g_fg_me_l2[1] = nil;
    g_fg_me_m2[0] = g_fg_me_m2[1] = g_fg_me_m1 = g_fg_me_m1_ml = g_fg_me_m0 = g_fg_me_cut_l0 = g_fg_me_mot = nil;
    g_fg_prev_col = g_fg_ui_persist[0] = g_fg_ui_persist[1] = nil;
    g_fg_smfg_rp = nil;
    g_fg_prev_col_valid = 0; g_fg_ui_flip = 0; g_fg_ui_reset = 1; g_fg_mfx_warmup = 0;
    if (g_fg_ml_heap) { b += (int64_t)g_fg_ml_heap.currentAllocatedSize; res_remove(g_fg_ml_heap); g_fg_ml_heap = nil; }
    g_fg_ml_pso = nil; g_fg_ml_w1 = g_fg_ml_h1 = g_fg_ml_in_stride = g_fg_ml_out_stride = 0;
    g_fg_tvp = nil; g_fg_tvp_desc = nil;
    g_fg_pres_rp = nil; g_fg_pres_ca0 = nil; g_fg_ds_dep_rp = nil;
    memset(g_fg_tvp_tag, 0, sizeof g_fg_tvp_tag); g_fg_tvp_clock = 0;
    g_fg_out_tag = (fg_owned_tag_t){0}; g_fg_in_tag = (fg_owned_tag_t){0}; g_fg_win_tag = (fg_owned_tag_t){0};
    memset(g_fg_src_tag, 0, sizeof g_fg_src_tag); g_fg_src_tag_next = 0;
    memset(g_fg_dep_tag, 0, sizeof g_fg_dep_tag); g_fg_dep_tag_next = 0;
    g_fg_me_tag = (fg_me_tag_t){0};
    g_fg_fi_usage_tag.fi = NULL;
    g_fg_res_need = 0;
    g_fg_me_prev_valid = 0; g_fg_me_prev_slot = 0; g_fg_me_m2_valid = 0; g_fg_me_prewarmed = 0; g_fg_me_prev_ticket = 0;
    atomic_store_explicit(&g_fg_cut_reset, 0, memory_order_relaxed);
    atomic_store_explicit(&g_fg_me_prev_still, 0, memory_order_relaxed);
    atomic_fetch_add_explicit(&g_fg_ane_gen, 1, memory_order_acq_rel);
    fg_ane_note_cut();
    atomic_store_explicit(&g_fg_ane_slot_seq[0], 0, memory_order_release);
    atomic_store_explicit(&g_fg_ane_slot_seq[1], 0, memory_order_release);
    atomic_store_explicit(&g_fg_ane_used_seq, 0, memory_order_release);
    atomic_store_explicit(&g_fg_ane_last_packed_seq, 0, memory_order_release);
    id<MTLBuffer> hold_in[2] = {nil, nil}, hold_out[2] = {nil, nil};
    id<MTLBuffer> ret_in[2] = {nil, nil}, ret_out[2] = {nil, nil};
    int need_ane_clear = 0;
    for (int s = 0; s < 2; s++) {
        if (!atomic_load_explicit(&g_fg_ane_busy[s], memory_order_acquire)) {
            if (g_fg_ane_in[s]) { b += (int64_t)g_fg_ane_in[s].allocatedSize; hold_in[s] = g_fg_ane_in[s]; res_remove(g_fg_ane_in[s]); g_fg_ane_in[s] = nil; need_ane_clear = 1; }
            if (g_fg_ane_out[s]) { b += (int64_t)g_fg_ane_out[s].allocatedSize; hold_out[s] = g_fg_ane_out[s]; res_remove(g_fg_ane_out[s]); g_fg_ane_out[s] = nil; need_ane_clear = 1; }
        } else if (g_fg_ane_in[s] || g_fg_ane_out[s]) {
            if (g_fg_ane_in[s]) { b += (int64_t)g_fg_ane_in[s].allocatedSize; ret_in[s] = g_fg_ane_in[s]; g_fg_ane_in[s] = nil; }
            if (g_fg_ane_out[s]) { b += (int64_t)g_fg_ane_out[s].allocatedSize; ret_out[s] = g_fg_ane_out[s]; g_fg_ane_out[s] = nil; }
            need_ane_clear = 1;
        }
    }
    if (need_ane_clear) {
        dispatch_queue_t eq = g_fg_ane_eval_q;
        id<MTLBuffer> h0i = hold_in[0], h0o = hold_out[0], h1i = hold_in[1], h1o = hold_out[1];
        id<MTLBuffer> r0i = ret_in[0], r0o = ret_out[0], r1i = ret_in[1], r1o = ret_out[1];
        void (^ane_cleanup)(void) = ^{ @autoreleasepool {
            if (g_fg_ane_model && nvn_ane_clear_cache) {
                nvn_ane_clear_cache(g_fg_ane_model);
            }
            (void)h0i; (void)h0o; (void)h1i; (void)h1o;
            int rem = 0;
            if (r0i) { res_remove(r0i); rem = 1; }
            if (r0o) { res_remove(r0o); rem = 1; }
            if (r1i) { res_remove(r1i); rem = 1; }
            if (r1o) { res_remove(r1o); rem = 1; }
            if (rem) res_commit();
        } };
        if (eq) dispatch_async(eq, ane_cleanup);
        else ane_cleanup();
    }
    for (int i = 0; i < 3; i++) {
        if (g_fg_uv[i]) res_remove(g_fg_uv[i]);
        if (g_fg_ds_uv[i]) res_remove(g_fg_ds_uv[i]);
        if (g_fg_norm_u[i]) res_remove(g_fg_norm_u[i]);
        if (g_fg_me_stat[i]) res_remove(g_fg_me_stat[i]);
        if (g_fg_me_u[i]) res_remove(g_fg_me_u[i]);
        if (g_fg_me_indirect[i]) res_remove(g_fg_me_indirect[i]);
        if (g_fg_smfg_u[i]) res_remove(g_fg_smfg_u[i]);
        if (g_fg_me_tiles[i]) { b += (int64_t)g_fg_me_tiles[i].allocatedSize; res_remove(g_fg_me_tiles[i]); }
        if (g_fg_ml_in_ten[i]) res_remove(g_fg_ml_in_ten[i]);
        if (g_fg_ml_out_ten[i]) res_remove(g_fg_ml_out_ten[i]);
        if (g_fg_ml_in_buf[i]) { b += (int64_t)g_fg_ml_in_buf[i].allocatedSize; res_remove(g_fg_ml_in_buf[i]); }
        if (g_fg_ml_out_buf[i]) { b += (int64_t)g_fg_ml_out_buf[i].allocatedSize; res_remove(g_fg_ml_out_buf[i]); }
        g_fg_alloc[i] = nil; g_fg_cb[i] = nil; g_fg_pres_alloc[i] = nil; g_fg_pres_cb[i] = nil; g_fg_uv[i] = nil; g_fg_ds_uv[i] = nil; g_fg_norm_u[i] = nil; g_fg_me_stat[i] = nil; g_fg_me_u[i] = nil;
        g_fg_me_indirect[i] = nil; g_fg_me_tiles[i] = nil; g_fg_smfg_u[i] = nil;
        g_fg_ml_in_ten[i] = nil; g_fg_ml_out_ten[i] = nil; g_fg_ml_in_buf[i] = nil; g_fg_ml_out_buf[i] = nil;
    }
    os_unfair_lock_lock(&g_fg_lk);
    if (g_fg_fi.state == 2) {
        if (g_fg_fi.fi) {
            g_fg_fi.fi.colorTexture = nil; g_fg_fi.fi.prevColorTexture = nil; g_fg_fi.fi.uiTexture = nil;
            g_fg_fi.fi.depthTexture = nil; g_fg_fi.fi.motionTexture = nil; g_fg_fi.fi.outputTexture = nil;
        }
        g_fg_fi.fi = nil; memset(g_fg_fi.key, 0, sizeof g_fg_fi.key); g_fg_fi.has_ui = false; g_fg_fi.state = 0;
    }
    for (int i = 0; i < FG_FI_CACHE; i++) {
        if (g_fg_fi_cache[i].fi) {
            g_fg_fi_cache[i].fi.colorTexture = nil; g_fg_fi_cache[i].fi.prevColorTexture = nil; g_fg_fi_cache[i].fi.uiTexture = nil;
            g_fg_fi_cache[i].fi.depthTexture = nil; g_fg_fi_cache[i].fi.motionTexture = nil; g_fg_fi_cache[i].fi.outputTexture = nil;
        }
    }
    os_unfair_lock_unlock(&g_fg_lk);
    memset(g_fg_last_key, 0, sizeof g_fg_last_key); atomic_store(&g_fg_prev_ticket, 0);   // the next one starts with no history (fg_decide resets the new interpolator's)
    fg_zfg_release_working(&b);
    pthread_mutex_lock(&g_pq_mu); fg_clear_multi_pending_locked(); fg_120_budget_reset_locked(); pthread_mutex_unlock(&g_pq_mu);
    res_commit();
    return b;
}
// The display link's thread, under g_fg_res_mu: a frame it took without a generated frame
static void fg_idle_tick(void) {
    uint64_t n = atomic_fetch_add(&g_fg_idle, 1) + 1, r = atomic_load(&g_fg_trim_req);
    int req = r && r == atomic_load(&g_fg_gen_n) + 1;
    if (r && !req) atomic_compare_exchange_strong(&g_fg_trim_req, &r, 0);   // made before a generated frame: lapsed (a newer one the trim stores meanwhile stays)
    if (n < fg_idle_frames_limit() && !req) return;
    if (!fg_link_held()) { if (req) atomic_compare_exchange_strong(&g_fg_trim_req, &r, 0); return; }
    int64_t b = fg_link_release(); if (b < 0) return;   // a generated frame still on the GPU: at the next frame
    atomic_store(&g_fg_trim_req, 0);
    if (req) MLOG("frame generation: a memory trim, while it is not generating: its output and window textures (%.1f MB), command allocators and interpolator released (made again when it generates)", b / 1048576.0);
    else MLOG("frame generation: no generated frame for %llu frames: its output and window textures (%.1f MB), command allocators and interpolator released (made again when it generates)", (unsigned long long)n, b / 1048576.0);
}
// A memory trim (mtl_trim_at: a pressure warning or critical at a submission's start, on the submit thread; going to the background, with every submission and present drained):
// frame generation's memory while it is not generating (the display link's last frame was real), and all of it going to the background, where the link calls back nothing and the
// return starts with a new interpolator. The capture ring here; the display link's side here going to the background, else at its next frame without a generated frame.
// A pressure trim's ring waits for the next submission's fence, which the queue orders after every generated frame committed before it. Going to the background the fence has
// passed, but a display-link callback that took its frame before the drain looked may have committed a generated frame after it: g_fg_res_mu keeps one from being encoded
// meanwhile, one still on the GPU is waited for a moment (g_fg_bg_wait_ns), and one still there then keeps what it reads: the ring behind the next submission's fence, the
// display link's side at its next frame without a generated one
static uint64_t g_fg_bg_wait_ns = 50000000ull;
static void fg_trim(int level, uint64_t fence) {
    if (!fg_on() || level <= 0) return;
    int drained = (level == 3);
    uint64_t gn = atomic_load(&g_fg_gen_n);   // before g_fg_idle, which a generated frame zeroes before it counts itself: a request made from a stale g_fg_idle lapses
    if (!drained && !atomic_load(&g_fg_idle)) return;   // generating: all of it is in use
    int n = 0, held = 0, busy = 0; uint64_t b; int64_t lb = -1;
    if (drained) {
        pthread_mutex_lock(&g_fg_res_mu);
        busy = fg_gen_in_flight(g_fg_bg_wait_ns);
        b = fg_ring_release(busy ? g_fence + 1 : fence, &n);
        held = fg_link_held(); lb = !held ? 0 : busy ? -1 : fg_link_release();
        if (!busy) fg_ane_trim_model();
        pthread_mutex_unlock(&g_fg_res_mu);
    } else b = fg_ring_release(fence, &n);
    if (lb < 0) atomic_store(&g_fg_trim_req, gn + 1);   // fg_idle_tick says what it lets go
    const char *why = drained ? "going to the background" : "while it is not generating";
    if (held && lb >= 0) MLOG("frame generation: memory trim (%s): the capture ring's %d textures (%.1f MB), its output and window textures (%.1f MB), command allocators and interpolator released", why, n, b / 1048576.0, lb / 1048576.0);
    else if (n) MLOG("frame generation: memory trim (%s): the capture ring's %d textures released (%.1f MB)%s%s", why, n, b / 1048576.0, busy ? " once a generated frame still on the GPU is done" : "",
                     lb < 0 ? "; the display link's side at its next frame without a generated one" : "");
}
// Descriptor-level key match (key[0..7] = colorFmt, outW, outH, depthFmt, motFmt, inW, inH, has_ui; key[8] = capture path, not a MetalFX descriptor field).
// An interpolator created with inW <= outW && inH <= outH covers any smaller DRS input via fi.contentWidth/contentHeight without recreation or history reset.
static inline int fg_key_same_desc(const NSUInteger a[9], const NSUInteger b[9]) {
    return a[0] == b[0] && a[1] == b[1] && a[2] == b[2] && a[3] == b[3] && a[4] == b[4] && a[7] == b[7];
}
static inline int fg_key_covers(const NSUInteger held[9], const NSUInteger req[9]) {
    if (!fg_key_same_desc(held, req)) return 0;
    if (held[5] == req[5] && held[6] == req[6]) return 1;
    return req[5] <= held[5] && req[6] <= held[6] && held[5] <= held[1] && held[6] <= held[2];
}
static int fg_fi_cache_find_locked(const NSUInteger req[9]) {
    int best = -1;
    uint64_t best_area = 0;
    for (int i = 0; i < FG_FI_CACHE; i++) {
        if (!g_fg_fi_cache[i].fi || !fg_key_covers(g_fg_fi_cache[i].key, req)) continue;
        uint64_t area = (uint64_t)g_fg_fi_cache[i].key[5] * (uint64_t)g_fg_fi_cache[i].key[6];
        if (best < 0 || area > best_area) { best = i; best_area = area; }
    }
    return best;
}
static void fg_fi_cache_put_locked(const NSUInteger k[9], id<MTL4FXFrameInterpolator> fi) {
    if (!fi) return;
    int slot = -1;
    for (int i = 0; i < FG_FI_CACHE; i++) {
        if (g_fg_fi_cache[i].fi && !memcmp(g_fg_fi_cache[i].key, k, 8 * sizeof(NSUInteger))) { slot = i; break; }
        if (!g_fg_fi_cache[i].fi && slot < 0) slot = i;
    }
    if (slot < 0) {
        uint64_t oldest = UINT64_MAX;
        for (int i = 0; i < FG_FI_CACHE; i++) {
            if (g_fg_fi_cache[i].fi == g_fg_fi.fi) continue;
            if (g_fg_fi_cache[i].used < oldest) { oldest = g_fg_fi_cache[i].used; slot = i; }
        }
        if (slot < 0) slot = 0;
    }
    g_fg_fi_cache[slot].fi = fi;
    memcpy(g_fg_fi_cache[slot].key, k, 8 * sizeof(NSUInteger));
    g_fg_fi_cache[slot].key[8] = 0;
    g_fg_fi_cache[slot].has_ui = (k[7] != 0);
    g_fg_fi_cache[slot].used = ++g_fg_fi_use_seq;
}
static void fg_fi_target_key_locked(const NSUInteger req[9], NSUInteger out[9]) {
    memcpy(out, req, 9 * sizeof(NSUInteger));
    if (g_fg_fi.state == 2 && g_fg_fi.fi && fg_key_covers(g_fg_fi.key, req)) {
        out[5] = g_fg_fi.key[5]; out[6] = g_fg_fi.key[6];
        return;
    }
    if (g_fg_fi.state == 1 && fg_key_covers(g_fg_fi.key, req)) {
        out[5] = g_fg_fi.key[5]; out[6] = g_fg_fi.key[6];
        return;
    }
    int ci = fg_fi_cache_find_locked(req);
    if (ci >= 0) {
        out[5] = g_fg_fi_cache[ci].key[5]; out[6] = g_fg_fi_cache[ci].key[6];
        return;
    }
    // Upward DRS staircase cap: on iPhone promote immediately (drs_n >= 0) to outW x outH to prevent 100-160 MiB permanent IOGPU leak across DRS steps;
    // on macOS keep exact input size for the first two DRS levels and promote at drs_n >= 2.
    if (req[5] <= req[1] && req[6] <= req[2]) {
#if TARGET_OS_IPHONE
        out[5] = req[1]; out[6] = req[2];
#else
        int drs_n = 0;
        for (int i = 0; i < FG_FI_CACHE; i++) {
            if (g_fg_fi_cache[i].fi && fg_key_same_desc(g_fg_fi_cache[i].key, req)
                && g_fg_fi_cache[i].key[5] <= g_fg_fi_cache[i].key[1] && g_fg_fi_cache[i].key[6] <= g_fg_fi_cache[i].key[2]) {
                drs_n++;
            }
        }
        if (drs_n >= 2) { out[5] = req[1]; out[6] = req[2]; }
#endif
    }
}
// The interpolator for key, made on a queue of its own the first time (its pipelines take 0.1-0.5 s): until then the frames are real (FG_MAKING)
static id<MTL4FXFrameInterpolator> fg_interp_for(const NSUInteger key[9], int *failed) {
    static dispatch_queue_t q; static dispatch_once_t once; dispatch_once(&once, ^{
        dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0);
        q = dispatch_queue_create("nx18.framegen.make", attr);
    });
    os_unfair_lock_lock(&g_fg_lk);
    if (g_fg_fi.state == 2 && g_fg_fi.fi && fg_key_covers(g_fg_fi.key, key)) {
        if (g_fg_fi.key[5] != key[5] || g_fg_fi.key[6] != key[6])
            atomic_fetch_add_explicit(&g_fg_fi_cover_hits, 1, memory_order_relaxed);
        id<MTL4FXFrameInterpolator> fi = g_fg_fi.fi; *failed = 0;
        os_unfair_lock_unlock(&g_fg_lk); return fi;
    }
    if (g_fg_fi.state == 3 && !memcmp(g_fg_fi.key, key, 8 * sizeof(NSUInteger))) {
        os_unfair_lock_unlock(&g_fg_lk); *failed = 1; return nil;
    }
    if (g_fg_fi.state == 1) { os_unfair_lock_unlock(&g_fg_lk); *failed = 0; return nil; }   // another key being made: this one after it
    int ci = fg_fi_cache_find_locked(key);
    if (ci >= 0) {
        g_fg_fi_cache[ci].used = ++g_fg_fi_use_seq;
        memcpy(g_fg_fi.key, g_fg_fi_cache[ci].key, 8 * sizeof(NSUInteger));
        g_fg_fi.key[8] = key[8];
        g_fg_fi.has_ui = g_fg_fi_cache[ci].has_ui;
        g_fg_fi.fi = g_fg_fi_cache[ci].fi;
        g_fg_fi.state = 2;
        NSUInteger rk[9]; memcpy(rk, g_fg_fi.key, sizeof rk);
        atomic_fetch_add_explicit(&g_fg_fi_cache_hits, 1, memory_order_relaxed);
        if (rk[5] != key[5] || rk[6] != key[6])
            atomic_fetch_add_explicit(&g_fg_fi_cover_hits, 1, memory_order_relaxed);
        id<MTL4FXFrameInterpolator> fi = g_fg_fi.fi; *failed = 0;
        os_unfair_lock_unlock(&g_fg_lk);
        MLOG("frame generation: MetalFX frame interpolator %lux%lu → %lux%lu reused from cache (colour format %lu, depth %lu, motion %lu, ui %d)",
             (unsigned long)rk[5], (unsigned long)rk[6], (unsigned long)rk[1], (unsigned long)rk[2],
             (unsigned long)rk[0], (unsigned long)rk[3], (unsigned long)rk[4], (int)(rk[7] != 0));
        return fi;
    }
    NSUInteger build_key[9];
    fg_fi_target_key_locked(key, build_key);
    memcpy(g_fg_fi.key, build_key, sizeof g_fg_fi.key); g_fg_fi.has_ui = (build_key[7] != 0); g_fg_fi.state = 1; g_fg_fi.fi = nil;
    os_unfair_lock_unlock(&g_fg_lk);
    struct { NSUInteger v[9]; } kb; memcpy(kb.v, build_key, sizeof kb.v);
    dispatch_async(q, ^{ @autoreleasepool {
        const NSUInteger *k = kb.v;
        bool has_ui = (k[7] != 0);
        uint64_t t0 = now_ns();
        MTLFXFrameInterpolatorDescriptor *d = [MTLFXFrameInterpolatorDescriptor new];
        d.colorTextureFormat = (MTLPixelFormat)k[0]; d.outputTextureFormat = (MTLPixelFormat)k[0]; d.depthTextureFormat = (MTLPixelFormat)k[3]; d.motionTextureFormat = (MTLPixelFormat)k[4];
        d.uiTextureFormat = has_ui ? (MTLPixelFormat)k[0] : MTLPixelFormatInvalid;
        d.outputWidth = k[1]; d.outputHeight = k[2]; d.inputWidth = k[5]; d.inputHeight = k[6]; d.requiresPrevColorTexture = NO;
        id<MTL4Compiler> comp = mtl_comp4();
        id<MTL4FXFrameInterpolator> fi = comp ? [d newFrameInterpolatorWithDevice:g_dev compiler:comp] : nil;
        MLOG("%sframe generation: MetalFX frame interpolator %lux%lu → %lux%lu, colour format %lu, depth %lu, motion %lu, ui %s%s, %.0f ms", fi ? "" : "[RED] ", (unsigned long)k[5], (unsigned long)k[6],
             (unsigned long)k[1], (unsigned long)k[2], (unsigned long)k[0], (unsigned long)k[3], (unsigned long)k[4], has_ui ? "H1" : "H0", fi ? "" : ": MetalFX made none; real frames only", (now_ns() - t0) / 1e6);
        os_unfair_lock_lock(&g_fg_lk);
        if (fi) {
            fg_fi_cache_put_locked(k, fi);
            atomic_fetch_add_explicit(&g_fg_fi_created, 1, memory_order_relaxed);
        }
        if (!memcmp(g_fg_fi.key, k, 8 * sizeof(NSUInteger))) { g_fg_fi.fi = fi; g_fg_fi.has_ui = has_ui; g_fg_fi.state = fi ? 2 : 3; }
        os_unfair_lock_unlock(&g_fg_lk);
    } });
    *failed = 0; return nil;
}
// The on-screen time of every picture while frame generation is on, generated and real (their drawables' presented handlers): the status line's interval percentiles are those
// of the screen itself, which the per-frame rows (@presented_ms, real frames only) cannot show. A picture the system did not show (presentedTime 0) is counted, not timed
enum { FG_SHOWN = 1024 };
static struct { double t; int gen; } g_fg_shown[FG_SHOWN];
static uint64_t g_fg_shown_n, g_fg_shown_lost[2];
static os_unfair_lock g_fg_shown_lk = OS_UNFAIR_LOCK_INIT;
static _Atomic uint64_t g_fg_gen_shown;   // generated pictures handed to the screen (their presents committed), for Vitals' "N fps, M rendered"
uint64_t mtl_framegen_frames(void) { return atomic_load_explicit(&g_fg_gen_shown, memory_order_relaxed); }   // hle_nvn.c vitals_tick: generated pictures so far (0 while off)
static void fg_shown(double t, int gen) {
    if (gen && t > 0) atomic_fetch_add_explicit(&g_fg_gen_shown, 1, memory_order_relaxed);   // as Vitals counts real frames: those the system says it showed
    os_unfair_lock_lock(&g_fg_shown_lk);
    if (t > 0) { g_fg_shown[g_fg_shown_n % FG_SHOWN].t = t; g_fg_shown[g_fg_shown_n % FG_SHOWN].gen = gen; g_fg_shown_n++; } else g_fg_shown_lost[gen != 0]++;
    os_unfair_lock_unlock(&g_fg_shown_lk);
}
static int fg_dbl_cmp(const void *a, const void *b) { double x = *(const double *)a, y = *(const double *)b; return x < y ? -1 : x > y; }
// The intervals between consecutive pictures of the last 600 shown (ms, nearest-rank p50 / p95 / p99), how many lasted two ticks or more (> 25 ms) and less than half a tick (< 8 ms)
static void fg_shown_line(char *out, size_t cap) {
    static double t[FG_SHOWN], d[FG_SHOWN]; int m = 0, g = 0, nd = 0, longer = 0, shorter = 0; uint64_t lost[2];
    int hz120 = g_link_mode == 2; double hi_ms = hz120 ? 12.5 : 25.0, lo_ms = hz120 ? 4.0 : 8.0;
    os_unfair_lock_lock(&g_fg_shown_lk);
    uint64_t n = g_fg_shown_n, from = n > 600 ? n - 600 : 0;
    for (uint64_t i = from; i < n; i++) { t[m++] = g_fg_shown[i % FG_SHOWN].t; g += g_fg_shown[i % FG_SHOWN].gen; }
    memcpy(lost, g_fg_shown_lost, sizeof lost);
    os_unfair_lock_unlock(&g_fg_shown_lk);
    qsort(t, m, sizeof *t, fg_dbl_cmp);
    for (int i = 1; i < m; i++) { double x = (t[i] - t[i - 1]) * 1e3; if (x <= 0 || x > 1000) continue; d[nd++] = x; longer += x > hi_ms; shorter += x < lo_ms; }
    qsort(d, nd, sizeof *d, fg_dbl_cmp);
    #define FG_P(p) (nd ? d[MIN(nd - 1, MAX(0, (int)ceil((p) / 100.0 * nd) - 1))] : 0)
    snprintf(out, cap, "on screen: the last %d pictures (%d generated), interval p50 %.2f / p95 %.2f / p99 %.2f / max %.2f ms, %d over %.3g ms, %d under %.3g ms; not shown by the system: generated %llu, real %llu",
             m, g, FG_P(50), FG_P(95), FG_P(99), nd ? d[nd - 1] : 0, longer, hi_ms, shorter, lo_ms, (unsigned long long)lost[1], (unsigned long long)lost[0]);
    #undef FG_P
}
// Each picture's display-link target time and its present command buffer's GPU end (the commit feedback): the target intervals show whether every tick got a picture, and a GPU
// end after its target is a picture that would miss its refresh. Measurable with no screen to show on (a locked Mac, DM_LINK_SIM)
static struct { double target, end; int gen; } g_fg_paced[FG_SHOWN];
static uint64_t g_fg_paced_n;
static void fg_paced(double target, double end, int gen) {
    if (target <= 0 || end <= 0) return;
    double mg_us = (target - end) * 1e6;
    if (isfinite(mg_us)) {
        if (mg_us > 100000.0) mg_us = 100000.0;
        else if (mg_us < -100000.0) mg_us = -100000.0;
        uint32_t fg120 = (g_link_mode == 2 && (gen || atomic_load_explicit(&g_fg_idle, memory_order_relaxed) == 0)) ? 1u : 0u;
        dm_gov_note_present_margin_us((int32_t)llround(mg_us), fg120);
    }
    os_unfair_lock_lock(&g_fg_shown_lk);
    g_fg_paced[g_fg_paced_n % FG_SHOWN].target = target; g_fg_paced[g_fg_paced_n % FG_SHOWN].end = end; g_fg_paced[g_fg_paced_n % FG_SHOWN].gen = gen; g_fg_paced_n++;
    os_unfair_lock_unlock(&g_fg_shown_lk);
}
static void fg_paced_line(char *out, size_t cap) {
    static double t[FG_SHOWN], d[FG_SHOWN], mg[FG_SHOWN]; int m = 0, nd = 0, longer = 0, late = 0;
    int hz120 = g_link_mode == 2; double hi_ms = hz120 ? 12.5 : 25.0;
    os_unfair_lock_lock(&g_fg_shown_lk);
    uint64_t n = g_fg_paced_n, from = n > 600 ? n - 600 : 0;
    for (uint64_t i = from; i < n; i++) { t[m] = g_fg_paced[i % FG_SHOWN].target; mg[m] = (g_fg_paced[i % FG_SHOWN].target - g_fg_paced[i % FG_SHOWN].end) * 1e3; late += mg[m] < 0; m++; }
    os_unfair_lock_unlock(&g_fg_shown_lk);
    qsort(t, m, sizeof *t, fg_dbl_cmp); qsort(mg, m, sizeof *mg, fg_dbl_cmp);
    for (int i = 1; i < m; i++) { double x = (t[i] - t[i - 1]) * 1e3; if (x <= 0 || x > 1000) continue; d[nd++] = x; longer += x > hi_ms; }
    qsort(d, nd, sizeof *d, fg_dbl_cmp);
    #define FG_Q(a, k, p) ((k) ? (a)[MIN((k) - 1, MAX(0, (int)ceil((p) / 100.0 * (k)) - 1))] : 0)
    snprintf(out, cap, "targets: the last %d pictures, target interval p50 %.2f / p95 %.2f / p99 %.2f / max %.2f ms, %d over %.3g ms; GPU done before its target p50 %.2f / p5 %.2f / min %.2f ms, %d after it",
             m, FG_Q(d, nd, 50), FG_Q(d, nd, 95), FG_Q(d, nd, 99), nd ? d[nd - 1] : 0, longer, hi_ms, FG_Q(mg, m, 50), FG_Q(mg, m, 5), m ? mg[0] : 0, late);
    #undef FG_Q
}
// The in-game menu's status of the Frame generation row (mtl_framegen_why, front.h DM_FG_*; front_setting.h has the words): the reason that held for most frames the link took
// over the last second, published once a second on the display link's thread, so the menu, which reads it when it builds its rows, says why it is not generating right now.
// Frames under the front end's own menu are not counted (every frame is FG_MENU while it is open): what it says is the second before the menu opened. One add per frame
static uint32_t g_fg_now_n[FG_WHY_N]; static uint64_t g_fg_now_t;   // display-link thread
static _Atomic int g_fg_now = -1;   // the reason published (-1: none yet)
static void fg_now_note(int why) {
    if (why != FG_MENU && why >= 0 && why < FG_WHY_N) g_fg_now_n[why]++;
    uint64_t t = now_ns();
    if (!g_fg_now_t) g_fg_now_t = t;
    if (t - g_fg_now_t < 1000000000ull) return;
    g_fg_now_t = t;
    uint32_t total = 0, most = 0; int best = -1;
    for (int i = 0; i < FG_WHY_N; i++) { total += g_fg_now_n[i]; if (g_fg_now_n[i] > most) { most = g_fg_now_n[i]; best = i; } }
    if (total) atomic_store_explicit(&g_fg_now, g_fg_now_n[FG_GEN] * 2 >= total ? FG_GEN : best, memory_order_relaxed);   // generating for half the frames or more: on (each G pairs with an F)
    memset(g_fg_now_n, 0, sizeof g_fg_now_n);
}
// front.h: the row's status in the player's terms (DM_FG_*), from the reason published above, the power reason's kind and whether the game's upscaler ever gave a capture.
// DM_FG_NONE while frame generation did not start this run (fg_on() 0: off at the start; DM_FG_REPEAT off with DM_PRESENT_REPEAT=1 from an env file or the launch). Any thread
int mtl_framegen_why(void) {
    if (!fg_on()) { char v[4]; return front_env_copy("DM_FRAMEGEN", v, sizeof v) && !strcmp(v, "1") && rep_forced() ? DM_FG_REPEAT : DM_FG_NONE; }
    int why = atomic_load_explicit(&g_fg_now, memory_order_relaxed), captured = atomic_load_explicit(&g_fg_captured, memory_order_relaxed);
    int fps_tgt = mtl_fps_target();
    int want_120 = (fg_120_on() && fps_tgt == 60) || fg_vrr_mid_target(fps_tgt);
    switch (why) {
    case -1: case FG_OFF: return DM_FG_STARTING;   // nothing published yet; turned off in game (the row says Off, and on again it is back within a second)
    case FG_GEN: return g_link_mode == 2 ? DM_FG_WORKING_120 : DM_FG_WORKING;
    case FG_UNSUPPORTED: return DM_FG_UNSUPPORTED;
    case FG_THERMAL: return !nvn_heat_rung() && atomic_load_explicit(&g_fg_hot_lpm, memory_order_relaxed) ? DM_FG_LOW_POWER : DM_FG_HEAT;
    case FG_BATTERY: return DM_FG_BATTERY;
    case FG_FPS: return (fps_tgt == 60 || fg_vrr_mid_target(fps_tgt)) ? (want_120 ? DM_FG_UNEVEN_120 : DM_FG_AT_60) : DM_FG_NOT_30;
    case FG_MOVIE: return DM_FG_MENUS;
    case FG_NO_DEPTH: case FG_NO_MOTION: return DM_FG_NO_MOTION;
    case FG_NO_UPSCALE: return captured ? DM_FG_MENUS : DM_FG_NO_MOTION;   // the game's own menus and loading draw no upscale; a game whose upscaler never gave one has no motion data
    case FG_LINK:
        if (want_120) return (captured || front_screen_capable_fps() < 120) ? DM_FG_SCREEN_120 : DM_FG_NO_MOTION;
        return captured ? DM_FG_SCREEN : DM_FG_NO_MOTION;   // before a capture the 30 fps cap keeps its 30 Hz link (fg_keeps_60hz)
    case FG_PERIOD: return !captured ? DM_FG_NO_MOTION : (want_120 ? DM_FG_UNEVEN_120 : DM_FG_UNEVEN);
    default: return DM_FG_STARTING;   // the interpolator being made, a history reset, a change of sizes: a frame or two
    }
}
static void fg_status(void) {   // every 600 frames the link took while frame generation is on (display-link thread)
    static uint64_t n; if (++n % 600) return;
    char shown[400], paced[400]; fg_shown_line(shown, sizeof shown); fg_paced_line(paced, sizeof paced);
    char why[600] = {0}; size_t at = 0;
    for (int i = 1; i < FG_WHY_N; i++) if (g_fg_gate.why[i]) at += snprintf(why + at, sizeof why - at, "%s%s %llu", at ? ", " : "", fg_why_name[i], (unsigned long long)g_fg_gate.why[i]);
    pthread_mutex_lock(&g_pq_mu); int m = g_fg_gpu_n < 600 ? g_fg_gpu_n : 600; double a[600]; memcpy(a, g_fg_gpu, m * sizeof *a); pthread_mutex_unlock(&g_pq_mu);
    for (int i = 1; i < m; i++) { double x = a[i]; int j = i - 1; while (j >= 0 && a[j] > x) { a[j + 1] = a[j]; j--; } a[j + 1] = x; }
    MLOG("frame generation up to frame %llu: generated %llu, real %llu (%s); generated frame command buffer GPU time (interpolation and present pass) p50 %.3f ms, p95 %.3f ms over %d; captures skipped %llu; %s; %s",
         (unsigned long long)n, (unsigned long long)g_fg_gate.gen, (unsigned long long)g_fg_gate.real, at ? why : "no fallbacks", m ? a[m / 2] : 0, m ? a[m * 95 / 100] : 0, m, (unsigned long long)g_fg_cap_skipped, shown, paced);
}
// DM_FRAMEGEN_SHOT=<path prefix>:<count> (diagnostic; also set while running with DM_CTL's `env`): the next <count> generated frames are written as <prefix>_<k>_G.png, each
// with the real frame it leads into as <prefix>_<k>_F.png (the interpolator's colour input, the crop). G(k) lies between F(k-1) and F(k). Both are copied inside the generated
// frame's command buffer (fg_shot_copy) and written on a queue of their own once it completes, so neither the link nor the game waits: the frames shot are the frames shown
static void shot(id<MTLTexture> src, const char *path, int screen, const int crop[4]);
static struct { char prefix[480]; char last[512]; int left, k; } g_fg_shot;   // display-link thread
static id<MTLTexture> fg_shot_tex(id<MTLTexture> like) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:like.pixelFormat width:like.width height:like.height mipmapped:NO];
    d.storageMode = MTLStorageModePrivate; d.usage = MTLTextureUsageShaderRead;
    id<MTLTexture> t = [g_dev newTextureWithDescriptor:d]; if (t) { t.label = @"framegen shot"; res_add(t); res_commit(); }
    return t;
}
// Before the generated frame's command buffer ends: when a shot is due, copies of G and of its colour input (out: the two textures, nil when none is due)
static void fg_shot_copy(id<MTL4CommandBuffer> cb, id<MTLTexture> col, __strong id<MTLTexture> out[2]) {
    out[0] = out[1] = nil;
    const char *e = getenv("DM_FRAMEGEN_SHOT");
    if (e && strcmp(e, g_fg_shot.last)) {
        snprintf(g_fg_shot.last, sizeof g_fg_shot.last, "%s", e); const char *c = strrchr(e, ':');
        if (c && atoi(c + 1) > 0) { snprintf(g_fg_shot.prefix, sizeof g_fg_shot.prefix, "%.*s", (int)(c - e), e); g_fg_shot.left = atoi(c + 1); g_fg_shot.k = 0; MLOG("frame generation: writing the next %d generated frames and their real ones as %s_<k>_G.png / _F.png", g_fg_shot.left, g_fg_shot.prefix); }
    }
    if (g_fg_shot.left <= 0) return;
    id<MTLTexture> g = fg_shot_tex(g_fg_out), f = g ? fg_shot_tex(col) : nil;
    if (!g || !f) {
        if (g) { res_remove(g); res_commit(); }
        if (f) { res_remove(f); res_commit(); }
        return;
    }
    id<MTL4ComputeCommandEncoder> ce = [cb computeCommandEncoder];
    [ce barrierAfterQueueStages:MTLStageAll beforeStages:MTLStageBlit visibilityOptions:resource_vis()];
    [ce copyFromTexture:g_fg_out toTexture:g]; [ce copyFromTexture:col toTexture:f];
    [ce endEncoding];
    out[0] = g; out[1] = f;
}
// After the commit: the PNGs, written once the command buffer has completed
static void fg_shot_write(int ai, uint64_t seq, __strong id<MTLTexture> t[2]) {
    if (!t[0]) return;
    static dispatch_queue_t q; static dispatch_once_t once; dispatch_once(&once, ^{ q = dispatch_queue_create("nx18.framegen.shot", DISPATCH_QUEUE_SERIAL); });
    char pg[600], pf[600]; snprintf(pg, sizeof pg, "%s_%d_G.png", g_fg_shot.prefix, g_fg_shot.k); snprintf(pf, sizeof pf, "%s_%d_F.png", g_fg_shot.prefix, g_fg_shot.k);
    g_fg_shot.k++; g_fg_shot.left--;
    id<MTLTexture> g = t[0], f = t[1]; NSString *sg = @(pg), *sf = @(pf);
    dispatch_async(q, ^{ @autoreleasepool {
        pthread_mutex_lock(&g_pq_mu); while (g_fg_early_done[ai] < seq && !gpu_gone()) pthread_cond_wait(&g_pq_cv, &g_pq_mu); pthread_mutex_unlock(&g_pq_mu);
        shot(g, sg.UTF8String, 0, NULL); shot(f, sf.UTF8String, 0, NULL);
        res_remove(g); res_remove(f); res_commit();
    } });
}
// Direct-live present of crop-sized g_fg_out without allocating or blitting into a window-sized g_fg_win:
// uses win_src for aspect fitting (present_fit) and DRS crop tracking (present_crop_note), while sampling full g_fg_out (tw x th).
static int fg_present_direct_crop_hud_m4_ex(id<MTL4CommandBuffer> cb, id<MTLTexture> win_src, id<MTLTexture> fg_out, id<MTLTexture> dst, const NSUInteger crop_r[4], id<MTLBuffer> uvb,
                                            int ai, id<MTLTexture> hud_full_s, id<MTLBuffer> hud_uvb, id<MTLTexture> __strong *out_gain) {
    if (out_gain) *out_gain = nil;
    if (!cb || !win_src || !fg_out || !dst || !crop_r || !crop_r[2] || !crop_r[3] || !uvb) return 0;
    MTLPixelFormat dst_pf = dst.pixelFormat;
    int src_hdr = present_src_hdr_kind(fg_out.pixelFormat);
    int native_hdr = (dst_pf == MTLPixelFormatRGBA16Float) && src_hdr > 0;
    int hdr_to_sdr = (dst_pf != MTLPixelFormatRGBA16Float) && src_hdr > 0;
    const present_pso_slot *pp = present_pipeline_for(dst_pf, hdr_to_sdr);
    double dw = dst.width, dh = dst.height;
    MTLViewport vp = present_fit(win_src, dw, dh);
    g_touch_drew = 0;
    touch_frame tf; double pic[4];
    int touch = touch_frame_now(&tf, dw, dh);
    if (touch && touch_picture_px(&tf, dw, dh, pic)) vp = (MTLViewport){pic[0], pic[1], pic[2], pic[3], 0, 1};
    int full = vp.originX == 0 && vp.originY == 0 && vp.width == dw && vp.height == dh;
    present_crop_note(win_src, crop_r);
    aa_outcome(1, DM_AA_OFF);
    atomic_store_explicit(&g_fx_why, DM_FX_OFF, memory_order_relaxed);
    NSUInteger tw = fg_out.width, th = fg_out.height;
    MTLPixelFormat tex_pf = fg_out.pixelFormat;
    MTLResourceID trid = {0};
    if (!present_direct_srgb_rid(fg_out, uvb, &tex_pf, &trid)) {
        id<MTLTexture> tex = present_raw_src(fg_out);
        tw = tex.width; th = tex.height; tex_pf = tex.pixelFormat; trid = tex.gpuResourceID;
    }
    float sharp = present_sharpen(1, 0, tex_pf, pp->rcas_pso != nil);
    id<MTLTexture> gain = (dst_pf == MTLPixelFormatRGBA16Float && !native_hdr && pp->neural_pso) ? autohdr_neural_reuse_tex() : nil;
    int use_hud = (hud_full_s != nil && hud_uvb != nil && ai >= 0 && ai < FG_OUT_RING);
    const fg_hud_pso_slot *hpp = NULL;
    if (use_hud) {
        if (!g_fg_pres_hud_at) {
            MTL4ArgumentTableDescriptor *had = [MTL4ArgumentTableDescriptor new];
            had.maxTextureBindCount = 4; had.maxSamplerStateBindCount = 1; had.maxBufferBindCount = 2; had.initializeBindings = YES;
            had.label = @"fg_pres_hud_at";
            g_fg_pres_hud_at = [g_dev newArgumentTableWithDescriptor:had error:nil];
        }
        hpp = g_fg_pres_hud_at ? fg_hud_pipeline_for(dst_pf, hdr_to_sdr) : NULL;
        if (!hpp || (gain && !hpp->neural_pso)) use_hud = 0;
    }
    if (!g_fg_pres_rp) {
        g_fg_pres_rp = [MTL4RenderPassDescriptor new];
        g_fg_pres_ca0 = g_fg_pres_rp.colorAttachments[0];
        g_fg_pres_ca0.storeAction = MTLStoreActionStore;
        g_fg_pres_ca0.clearColor = MTLClearColorMake(0, 0, 0, 1);
    }
    g_fg_pres_ca0.texture = dst;
    g_fg_pres_ca0.loadAction = full ? MTLLoadActionDontCare : MTLLoadActionClear;
    id<MTL4RenderCommandEncoder> en = [cb renderCommandEncoderWithDescriptor:g_fg_pres_rp];
    g_fg_pres_ca0.texture = nil;
    if (!en) { MLOG("[RED] failed to create the M4 framegen direct crop present render encoder"); return 0; }
    [en barrierAfterQueueStages:MTLStageAll beforeStages:hb_on() ? MTLStageFragment : MTLStageAll visibilityOptions:MTL4VisibilityOptionDevice];
    float *uv = uvb.contents;
    uv[0] = 0.0f; uv[1] = 0.0f; uv[2] = 1.0f; uv[3] = 1.0f;
    uv[4] = 0.5f / (float)tw; uv[5] = 0.5f / (float)th;
    uv[6] = ((float)tw - 0.5f) / (float)tw; uv[7] = ((float)th - 0.5f) / (float)th;
    uv[8] = sharp; uv[9] = 1.0f / (float)tw; uv[10] = 1.0f / (float)th;
    uv[11] = hdr_to_sdr ? (src_hdr == 2 ? -1.0f : 1.0f) : present_edr_param(tex_pf, dst_pf, 1);
    int flip_ll = atomic_load_explicit(&g_origin_ll, memory_order_relaxed) != 0;
    if (flip_ll) { uv[1] += uv[3]; uv[3] = -uv[3]; }
    MTLResourceID srid = g_blit_samp.gpuResourceID;
    uint64_t uaddr = uvb.gpuAddress;
    id<MTLRenderPipelineState> pres_pso = nil;
    if (use_hud) {
        NSUInteger sw = win_src.width, sh = win_src.height;
        float *huv = (float *)hud_uvb.contents + 8;   // bytes 32..63 (disjoint from early_cb's 0..31)
        huv[0] = (float)crop_r[0] / (float)sw; huv[1] = (float)crop_r[1] / (float)sh;
        huv[2] = (float)crop_r[2] / (float)sw; huv[3] = (float)crop_r[3] / (float)sh;
        huv[4] = ((float)crop_r[0] + 0.5f) / (float)sw; huv[5] = ((float)crop_r[1] + 0.5f) / (float)sh;
        huv[6] = ((float)crop_r[0] + (float)crop_r[2] - 0.5f) / (float)sw; huv[7] = ((float)crop_r[1] + (float)crop_r[3] - 0.5f) / (float)sh;
        if (flip_ll) { huv[1] += huv[3]; huv[3] = -huv[3]; }
        MTLPixelFormat lin_pf = pf_srgb_linear(win_src.pixelFormat);
        MTLResourceID ff_rid = (lin_pf != MTLPixelFormatInvalid && (win_src.usage & MTLTextureUsagePixelFormatView)) ? fg_tvp_cached_view(ai, win_src, lin_pf) : win_src.gpuResourceID;
        if (lin_pf != MTLPixelFormatInvalid && !ff_rid._impl) ff_rid = present_raw_src(win_src).gpuResourceID;
        MTLResourceID fs_rid = (lin_pf != MTLPixelFormatInvalid && (hud_full_s.usage & MTLTextureUsagePixelFormatView)) ? fg_tvp_cached_view(ai, hud_full_s, lin_pf) : hud_full_s.gpuResourceID;
        if (lin_pf != MTLPixelFormatInvalid && !fs_rid._impl) fs_rid = present_raw_src(hud_full_s).gpuResourceID;
        id<MTL4ArgumentTable> hat = g_fg_pres_hud_at;
        [en setArgumentTable:hat atStages:MTLRenderStageFragment];
        [hat setTexture:trid atIndex:0];
        if (gain) [hat setTexture:gain.gpuResourceID atIndex:1];
        [hat setTexture:ff_rid atIndex:2];
        [hat setTexture:fs_rid atIndex:3];
        [hat setSamplerState:srid atIndex:0];
        [hat setAddress:uaddr atIndex:0];
        [hat setAddress:hud_uvb.gpuAddress + 32ull atIndex:1];
        pres_pso = gain
            ? (sharp > 0 && hpp->rcas_neural_pso ? hpp->rcas_neural_pso : hpp->neural_pso)
            : (sharp > 0 && hpp->rcas_pso ? hpp->rcas_pso : hpp->pso);
    } else {
        id<MTL4ArgumentTable> pat = g_present_args;
        [en setArgumentTable:pat atStages:MTLRenderStageFragment];
        if (!g_vbuf_cache || !(g_present_bvalid & 1u) || g_present_trid != trid._impl) { [pat setTexture:trid atIndex:0]; g_present_trid = trid._impl; g_present_bvalid |= 1u; }
        if (!g_vbuf_cache || !(g_present_bvalid & 2u) || g_present_srid != srid._impl) { [pat setSamplerState:srid atIndex:0]; g_present_srid = srid._impl; g_present_bvalid |= 2u; }
        if (!g_vbuf_cache || !(g_present_bvalid & 4u) || g_present_uaddr != uaddr) { [pat setAddress:uaddr atIndex:0]; g_present_uaddr = uaddr; g_present_bvalid |= 4u; }
        if (gain) {
            MTLResourceID grid = gain.gpuResourceID;
            if (!g_vbuf_cache || !(g_present_bvalid & 8u) || g_present_grid != grid._impl) { [pat setTexture:grid atIndex:1]; g_present_grid = grid._impl; g_present_bvalid |= 8u; }
        }
        pres_pso = gain
            ? (sharp > 0 && pp->rcas_neural_pso ? pp->rcas_neural_pso : pp->neural_pso)
            : (sharp > 0 && pp->rcas_pso ? pp->rcas_pso : pp->pso);
    }
    [en setViewport:vp];
    [en setRenderPipelineState:pres_pso];
    [en drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    if (touch) touch_draw(en, &tf, uvb, dst_pf, dw, dh);
    { float dim_lin = present_heat_dim_step(1); if (dim_lin < 0.9995f) present_heat_dim_draw(en, uvb, dst_pf, dw, dh, dim_lin); }
    m4_end_present(en);
    if (out_gain) *out_gain = gain;
    return sharp > 0 ? PRESENT_SHARPENED : PRESENT_STANDARD;
}
static int fg_present_direct_crop_m4_ex(id<MTL4CommandBuffer> cb, id<MTLTexture> win_src, id<MTLTexture> fg_out, id<MTLTexture> dst, const NSUInteger crop_r[4], id<MTLBuffer> uvb, id<MTLTexture> __strong *out_gain) {
    return fg_present_direct_crop_hud_m4_ex(cb, win_src, fg_out, dst, crop_r, uvb, -1, nil, nil, out_gain);
}
static int fg_present_direct_crop_m4(id<MTL4CommandBuffer> cb, id<MTLTexture> win_src, id<MTLTexture> fg_out, id<MTLTexture> dst, const NSUInteger crop_r[4], id<MTLBuffer> uvb) {
    return fg_present_direct_crop_m4_ex(cb, win_src, fg_out, dst, crop_r, uvb, NULL);
}
#include "nvn_framegen_zerofg.inc"
// The frame the display link takes on this tick (ticket, its item): when fg_decide says so, encode G and present it on dr. 1: G presented, the real frame is pending for the
// next tick; 0: present the real frame now, as without frame generation
static int fg_present_gen_(const pq_item *it, uint64_t ticket, id<CAMetalDrawable> dr, double target_ts);
static int fg_present_gen(const pq_item *it, uint64_t ticket, id<CAMetalDrawable> dr, double target_ts) {
    pthread_mutex_lock(&g_fg_res_mu);
    if (!fg_zfg_on() && fg_zfg_link_held() && !fg_gen_in_flight(0)) {
        fg_zfg_release_working(NULL);
        res_commit();
    }
    int gen = fg_zfg_on() ? fg_present_gen_zfg_(it, ticket, dr, target_ts) : fg_present_gen_(it, ticket, dr, target_ts);
    if (gen) { atomic_store(&g_fg_idle, 0); atomic_fetch_add(&g_fg_gen_n, 1); atomic_store(&g_fg_trim_req, 0); }   // generating again: a trim's request is taken back (in this order: fg_trim)
    else fg_idle_tick();
    pthread_mutex_unlock(&g_fg_res_mu);
    return gen;
}
static int fg_present_gen_(const pq_item *it, uint64_t ticket, id<CAMetalDrawable> dr, double target_ts) {
    id<MTLTexture> src = (__bridge id<MTLTexture>)it->src;   // resolved at enqueue (present_enqueue), never on the display link's thread
    int power = fg_power_why();
    int link_rate = g_link_mode == 2 ? 120 : 60;
    int fps_tgt = mtl_fps_target();
    int vrr_mid = fg_vrr_mid_target(fps_tgt);
    int fg_period = (vrr_mid && g_link_mode == 2 && it->period >= 0.018 && it->period <= 0.030)
                    ? 2 : (int)lround(it->period * (double)link_rate);
    fg_in in = {.enabled = power != FG_OFF, .supported = fg_supported(), .movie = dm_movie_playing(), .menu = atomic_load(&g_fg_hold) || dm_front_menu_now(), .period = fg_period,
                .link_mode = (g_dm_present_link == 1 || g_dm_present_link == 2) ? g_link_mode : 0, .rescue = atomic_load(&g_rescue_mode) != 0, .thermal = power == FG_THERMAL, .battery = power == FG_BATTERY,
                .fps30 = fps_tgt == 30,
                .snap = it->snap_v != 0, .upscale = it->fg_v != 0,
                .fps60 = (fg_120_on() && !fg_120_overbudget_now() && fps_tgt == 60 && nvn_game_present_itv() <= 1) || vrr_mid};
    uint64_t prev = atomic_exchange(&g_fg_prev_ticket, ticket); in.history = prev && ticket == prev + 1;
    pthread_mutex_lock(&g_shotq_mu); in.shot = g_nshotq > 0 || g_grab_cb != nil; pthread_mutex_unlock(&g_shotq_mu);
    fg_cap c = {0}; fg_cap *s = it->fg_v ? &g_fg_cap[it->fg_v % FG_RING] : NULL;
    if (s) { os_unfair_lock_lock(&g_fg_lk); if (s->v == it->fg_v) { c = *s; s->busy = 1; } else in.stale = 1; os_unfair_lock_unlock(&g_fg_lk); }
    NSUInteger r[4] = {0}, key[9] = {0}, eff_key[9] = {0};
    NSUInteger fg_w = 0, fg_h = 0, eff_cw = 0, eff_ch = 0, eff_iw = 0, eff_ih = 0;
    int scale_in = 0, norm_dm = 0;
    const fg_tex_tag_t *src_t = NULL, *dep_t = NULL;
    id<MTLTexture> scene_col = nil;
    int use_ui_h1 = 0, use_ui_present_hud = 0;
    if (src && c.v) {
        in.depth = c.dep != nil; in.motion = c.mot != nil; in.reset = c.reset;
        if (atomic_exchange_explicit(&g_fg_cut_reset, 0, memory_order_relaxed)) in.reset = 1;
        if (in.reset) fg_ane_note_cut();
        src_t = fg_tex_tag_get(g_fg_src_tag, &g_fg_src_tag_next, src);
        in.crop_full = fg_crop_rect(src_t->w, src_t->h, it->crop, r);   // a valid crop (a partial one is copied out first, below)
        fg_work_dims(&c, src_t->w, src_t->h, r, &fg_w, &fg_h);
        scale_in = (fg_w != r[2] || fg_h != r[3]);
        norm_dm = (c.cw > fg_w || c.ch > fg_h);
        eff_cw = norm_dm ? fg_w : c.cw;
        eff_ch = norm_dm ? fg_h : c.ch;
        eff_iw = norm_dm ? fg_w : c.iw;
        eff_ih = norm_dm ? fg_h : c.ih;
        MTLPixelFormat eff_dep_pf = norm_dm ? MTLPixelFormatDepth32Float : (MTLPixelFormat)c.key[0];
        MTLPixelFormat eff_mot_pf = norm_dm ? MTLPixelFormatRG16Float : (MTLPixelFormat)c.key[1];
        if (!scale_in && c.has_scene_col && c.scene_col &&
            c.scene_col.width == fg_w && c.scene_col.height == fg_h &&
            c.scene_col.pixelFormat == src_t->pf) {
            scene_col = c.scene_col;
            use_ui_h1 = 1;
        } else if (scale_in && c.has_scene_col && c.scene_col &&
                   c.scene_col.width == src_t->w && c.scene_col.height == src_t->h &&
                   c.scene_col.pixelFormat == src_t->pf) {
            scene_col = c.scene_col;
            use_ui_present_hud = 1;
        }
        NSUInteger k[9] = {src_t->pf, fg_w, fg_h, (NSUInteger)eff_dep_pf, (NSUInteger)eff_mot_pf, eff_iw, eff_ih, (NSUInteger)(use_ui_h1 ? 1 : 0), c.key[4]}; memcpy(key, k, sizeof key);
        os_unfair_lock_lock(&g_fg_lk);
        fg_fi_target_key_locked(key, eff_key);
        os_unfair_lock_unlock(&g_fg_lk);
        in.key_changed = g_fg_last_key[0] && memcmp(eff_key, g_fg_last_key, sizeof eff_key) != 0;
        memcpy(g_fg_last_key, eff_key, sizeof eff_key);
    }
    // The interpolator is asked for (and made, the first time) only for a frame that would be generated once it is there: everything but its being made, its history and
    // MetalFX's answer says FG_GEN. Under the menu, a movie, a screenshot, power, another link or period, a stale capture or a change of sizes none is made, so what a long
    // stretch without generated frames let go (fg_idle_tick) stays let go until generation can run again, and is not made and let go over and over while captures keep coming
    // An interpolator MetalFX would not make for another key (sizes or formats since changed: the menu's docked/handheld, another render size) is tried for this one: that
    // refusal is what gave the 30 fps cap its 30 Hz link (fg_keeps_60hz), so the link and period are not held against it; a key it refused is not tried again
    int retry = 0;
    if (src && c.v) { os_unfair_lock_lock(&g_fg_lk); retry = g_fg_fi.state == 3 && memcmp(g_fg_fi.key, eff_key, 8 * sizeof(NSUInteger)) != 0; os_unfair_lock_unlock(&g_fg_lk); }
    fg_in can = in; can.ready = 1; can.history = 1; can.failed = 0;
    if (retry) { can.link_mode = (can.fps60 && !can.fps30) ? 2 : 1; can.rescue = 0; can.period = 2; }
    id<MTL4FXFrameInterpolator> fi = src && c.v && fg_why(&can) == FG_GEN ? fg_interp_for(key, &in.failed) : nil;
    in.ready = fi != nil;
    fg_out o = fg_decide(&g_fg_gate, &in);
    fg_now_note(o.why);
    fg_status();
    if (!o.gen) {
        fg_ane_note_cut();
        g_fg_me_prewarmed = 0;
        if ((o.why == FG_NO_HISTORY || o.why == FG_KEY) && fi != nil && src && c.v && c.is_zero_mot && fg_host_motion_on()) {
            dep_t = c.dep ? fg_tex_tag_get(g_fg_dep_tag, &g_fg_dep_tag_next, c.dep) : NULL;
            if (dep_t && dep_t->tt == MTLTextureType2D && mtl_fmt_depth(dep_t->pf) && fg_me_init()) {
                uint64_t me_w[3] = {0}, me_h[3] = {0};
                fg_me_pyramid_dims(fg_w, fg_h, me_w, me_h);
                uint32_t src_w = src_t->w, src_h = src_t->h;
                MTLResourceID src_rid = (MTLResourceID){src_t->rid};
                MTLResourceID pyr_rid = (use_ui_h1 || use_ui_present_hud) ? scene_col.gpuResourceID : src_rid;
                int partial = r[0] || r[1] || r[2] != src_w || r[3] != src_h;
                int pyr_partial = use_ui_h1 ? 0 : partial;
                uint32_t pyr_w = use_ui_h1 ? (uint32_t)fg_w : src_w, pyr_h = use_ui_h1 ? (uint32_t)fg_h : src_h;
                if (g_fg_fi_usage_tag.fi != (__bridge const void *)fi) {
                    g_fg_fi_usage_tag.fi = (__bridge const void *)fi;
                    g_fg_fi_usage_tag.out_u = fi.outputTextureUsage;
                    g_fg_fi_usage_tag.col_u = fi.colorTextureUsage;
                    g_fg_fi_usage_tag.mot_u = fi.motionTextureUsage;
                }
                int ai = (int)(g_fg_n++ % FG_OUT_RING);
                uint64_t seq = g_fg_n;
                uint64_t fg_tseq0 = t_res_add_seq;
                if (!g_fg_alloc[ai]) {
                    g_fg_alloc[ai] = [g_dev newCommandAllocator]; g_fg_cb[ai] = [g_dev newCommandBuffer];
                }
                if (!g_fg_uv[ai]) {
                    g_fg_uv[ai] = [g_dev newBufferWithLength:sizeof(float) * PRESENT_UV_FLOATS options:MTLResourceStorageModeShared];
                    if (g_fg_uv[ai]) res_add(g_fg_uv[ai]);
                }
                int res_ok = g_fg_alloc[ai] && g_fg_cb[ai] &&
                             fg_me_ensure_res((NSUInteger)me_w[0], (NSUInteger)me_h[0], (NSUInteger)me_w[1], (NSUInteger)me_h[1], (NSUInteger)me_w[2], (NSUInteger)me_h[2], eff_iw, eff_ih, g_fg_fi_usage_tag.mot_u, ai);
                uint64_t fg_tseq1 = t_res_add_seq;
                if (fg_tseq1 > fg_tseq0 && fg_tseq1 > g_fg_res_need) g_fg_res_need = fg_tseq1;
                if (res_ok) {
                    if (g_fg_res_need && atomic_load_explicit(&g_res_done, memory_order_acquire) < g_fg_res_need)
                        res_commit_to(g_fg_res_need, LOCK_SITE);
                    if (atomic_load_explicit(&g_res_done, memory_order_acquire) < res_seq_now()) {
                        res_commit_for(src, LOCK_SITE);
                        if ((use_ui_h1 || use_ui_present_hud) && scene_col) res_commit_for(scene_col, LOCK_SITE);
                    }
                    pthread_mutex_lock(&g_pq_mu); while ((g_fg_early_done[ai] < g_fg_early_fence[ai] || g_fg_done[ai] < g_fg_fence[ai]) && !gpu_gone()) pthread_cond_wait(&g_pq_cv, &g_pq_mu); pthread_mutex_unlock(&g_pq_mu);
                    if (!gpu_gone()) {
                        fg_me_params *mp = (fg_me_params *)g_fg_me_tag.u_ptr[ai];
                        *mp = (fg_me_params){
                            .w0 = (uint32_t)me_w[0], .h0 = (uint32_t)me_h[0],
                            .iw = (uint32_t)eff_iw, .ih = (uint32_t)eff_ih,
                            .cw = (uint32_t)eff_cw, .ch = (uint32_t)eff_ch,
                            .dox = norm_dm ? 0u : (uint32_t)c.dox, .doy = norm_dm ? 0u : (uint32_t)c.doy,
                            .dep_w = norm_dm ? (uint32_t)eff_iw : dep_t->w, .dep_h = norm_dm ? (uint32_t)eff_ih : dep_t->h,
                            .rev = (uint32_t)c.rev, .has_prev_m2 = 0u,
                            .ml_in_stride = 0u, .ml_out_stride = 0u,
                            .w1 = (uint32_t)me_w[1], .h1 = (uint32_t)me_h[1],
                        };
                        fg_fill_pyr_uv(mp, pyr_w, pyr_h, r, pyr_partial);
                        [g_fg_alloc[ai] reset];
                        id<MTL4CommandBuffer> early_cb = g_fg_cb[ai];
                        [early_cb beginCommandBufferWithAllocator:g_fg_alloc[ai]];
                        id<MTL4ComputeCommandEncoder> ce = [early_cb computeCommandEncoder];
                        [ce barrierAfterQueueStages:MTLStageAll beforeStages:MTLStageDispatch visibilityOptions:resource_vis()];
                        id<MTL4ArgumentTable> at = g_fg_me_at;
                        [ce setArgumentTable:at];
                        [at setTexture:pyr_rid atIndex:0];
                        [at setTexture:g_fg_me_tag.l0_rid[0] atIndex:1];
                        [at setTexture:g_fg_me_tag.l1_rid[0] atIndex:2];
                        [at setTexture:g_fg_me_tag.l2_rid[0] atIndex:3];
                        [at setSamplerState:g_fg_me_samp_rid atIndex:0];
                        [at setAddress:g_fg_me_tag.u_gpu[ai] atIndex:0];
                        NSUInteger pw = (NSUInteger)me_w[0], ph = (NSUInteger)me_h[0];
                        if ((NSUInteger)me_w[1] * 2 > pw) pw = (NSUInteger)me_w[1] * 2;
                        if ((NSUInteger)me_w[2] * 4 > pw) pw = (NSUInteger)me_w[2] * 4;
                        if ((NSUInteger)me_h[1] * 2 > ph) ph = (NSUInteger)me_h[1] * 2;
                        if ((NSUInteger)me_h[2] * 4 > ph) ph = (NSUInteger)me_h[2] * 4;
                        [ce setComputePipelineState:g_fg_me_pso_pyr];
                        [ce dispatchThreadgroups:MTLSizeMake((pw + 15) / 16, (ph + 15) / 16, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
                        [ce barrierAfterStages:MTLStageDispatch beforeQueueStages:MTLStageAll visibilityOptions:MTL4VisibilityOptionDevice];
                        [ce endEncoding];
                        [early_cb endCommandBuffer];
                        MTL4CommitOptions *early_op = [MTL4CommitOptions new];
                        id<MTLTexture> keep_src = src, keep_scene_col = (use_ui_h1 || use_ui_present_hud) ? scene_col : nil;
                        id<MTLTexture> keep_l0c = g_fg_me_l0[0], keep_l1c = g_fg_me_l1[0], keep_l2c = g_fg_me_l2[0];
                        id<MTLBuffer> keep_me_u = g_fg_me_u[ai];
                        [early_op addFeedbackHandler:^(id<MTL4CommitFeedback> f) {
                            fb_in("generated frame prewarm");
                            (void)keep_src; (void)keep_scene_col; (void)keep_l0c; (void)keep_l1c; (void)keep_l2c; (void)keep_me_u;
                            gpu_busy_note(f.GPUStartTime, f.GPUEndTime);
                            if (f.error) { MLOG("[RED] frame generation: pyramid prewarm command buffer error: %s", f.error.description.UTF8String); gpu_lost_check(f.error, "generated frame prewarm"); }
                            pthread_mutex_lock(&g_pq_mu);
                            if (seq > g_fg_early_done[ai]) g_fg_early_done[ai] = seq;
                            g_pq_inflight--;
                            pthread_cond_broadcast(&g_pq_cv);
                            pthread_mutex_unlock(&g_pq_mu);
                            fb_out();
                        }];
                        pthread_mutex_lock(&g_pq_mu); g_pq_inflight++; pthread_mutex_unlock(&g_pq_mu);
                        if (gpu_gone()) {
                            gpu_gone_skip();
                            pthread_mutex_lock(&g_pq_mu); g_pq_inflight--; pthread_cond_broadcast(&g_pq_cv); pthread_mutex_unlock(&g_pq_mu);
                        } else {
                            id<MTL4CommandBuffer> early_bufs[] = {early_cb};
                            [g_q4 commit:early_bufs count:1 options:early_op];
                            g_fg_early_fence[ai] = seq;
                            g_fg_me_prev_valid = 1;
                            g_fg_me_prev_slot = 0;
                            g_fg_me_prev_ticket = ticket;
                            g_fg_me_m2_valid = 0;
                            g_fg_me_prewarmed = 1;
                            atomic_store_explicit(&g_fg_me_prev_still, 0, memory_order_relaxed);
                        }
                    } else {
                        gpu_gone_skip();
                    }
                }
            }
        }
        if (s) { os_unfair_lock_lock(&g_fg_lk); s->busy = 0; os_unfair_lock_unlock(&g_fg_lk); }
        return 0;
    }
    // G's own command allocators (three, used in turn), split into early_cb (ME + MetalFX + cut-guard + history, committed before waitForDrawable) and pres_cb (drawable blit)
    int ai = (int)(g_fg_n++ % FG_OUT_RING);
    uint64_t fg_tseq0 = t_res_add_seq;
    if (!g_fg_alloc[ai]) {
        g_fg_alloc[ai] = [g_dev newCommandAllocator]; g_fg_cb[ai] = [g_dev newCommandBuffer];
    }
    if (!g_fg_uv[ai]) {
        g_fg_uv[ai] = [g_dev newBufferWithLength:sizeof(float) * PRESENT_UV_FLOATS options:MTLResourceStorageModeShared];
        if (g_fg_uv[ai]) res_add(g_fg_uv[ai]);
    }
    if (scale_in && !g_fg_ds_uv[ai]) {
        g_fg_ds_uv[ai] = [g_dev newBufferWithLength:64 options:MTLResourceStorageModeShared];
        if (g_fg_ds_uv[ai]) res_add(g_fg_ds_uv[ai]);
    }
    if (norm_dm && !g_fg_norm_u[ai]) {
        g_fg_norm_u[ai] = [g_dev newBufferWithLength:256 options:MTLResourceStorageModeShared];
        if (g_fg_norm_u[ai]) res_add(g_fg_norm_u[ai]);
    }
    if (!g_fg_pres_alloc[ai]) {
        g_fg_pres_alloc[ai] = [g_dev newCommandAllocator]; g_fg_pres_cb[ai] = [g_dev newCommandBuffer];
    }
    // The interpolator works on the crop: a crop that is part of the window texture (Ocarina of Time's 2048x1152 of 2560x1440) is copied out first, and G is the crop's size
    // (the interpolator maps its content rectangle onto the whole of its colour and output). G is then copied back to the crop's place in a texture of the window texture's
    // size and presented with the frame's own crop, so the present pass sees G as it sees the real frames: the MetalFX present scaler, whose input is the window texture's
    // size (fx_input_size), and the crop's statistics are not made over at every generated frame
    uint32_t src_w = src_t->w, src_h = src_t->h;
    MTLPixelFormat src_pf = src_t->pf;
    MTLResourceID src_rid = (MTLResourceID){src_t->rid};
    int partial = r[0] || r[1] || r[2] != src_w || r[3] != src_h;
    dep_t = c.dep ? fg_tex_tag_get(g_fg_dep_tag, &g_fg_dep_tag_next, c.dep) : NULL;
    int want_host_me = c.is_zero_mot && fg_host_motion_on() && dep_t && dep_t->tt == MTLTextureType2D && mtl_fmt_depth(dep_t->pf);
    int out_is_srgb = pf_srgb_linear(src_pf) != MTLPixelFormatInvalid;
    if (g_fg_fi_usage_tag.fi != (__bridge const void *)fi) {
        g_fg_fi_usage_tag.fi = (__bridge const void *)fi;
        g_fg_fi_usage_tag.out_u = fi.outputTextureUsage;
        g_fg_fi_usage_tag.col_u = fi.colorTextureUsage;
        g_fg_fi_usage_tag.mot_u = fi.motionTextureUsage;
    }
    // Allocate g_fg_out directly in src_pf without MTLTextureUsageShaderWrite so Apple GPU lossless compression
    // stays enabled; keep MTLTextureUsagePixelFormatView only when sRGB (required by present_direct_srgb_rid / present_raw_src).
    MTLTextureUsage out_use = g_fg_fi_usage_tag.out_u | MTLTextureUsageShaderRead
                            | (out_is_srgb ? MTLTextureUsagePixelFormatView : 0)
                            | ((want_host_me || fg_smfg_on()) ? MTLTextureUsageRenderTarget : 0);
    if (!g_fg_out || g_fg_out_tag.w != fg_w || g_fg_out_tag.h != fg_h || g_fg_out_tag.pf != src_pf || (g_fg_out_tag.usage & out_use) != out_use) {
        if (g_fg_out) defer_obj_release(g_fg_out);
        g_fg_out = nil; g_fg_out_raw = nil; g_fg_out_tag = (fg_owned_tag_t){0};
        MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:src_pf width:fg_w height:fg_h mipmapped:NO];
        d.storageMode = MTLStorageModePrivate; d.usage = out_use;
        g_fg_out = [g_dev newTextureWithDescriptor:d];
        if (g_fg_out) {
            g_fg_out.label = @"framegen output"; res_add(g_fg_out);
            g_fg_out_raw = g_fg_out;
            g_fg_out_tag = (fg_owned_tag_t){
                .w = (uint32_t)fg_w, .h = (uint32_t)fg_h,
                .pf = src_pf, .raw_pf = src_pf, .usage = g_fg_out.usage,
                .rid = g_fg_out.gpuResourceID, .raw_rid = g_fg_out.gpuResourceID,
            };
        }
    }
    int need_fg_in = partial || scale_in;
    MTLTextureUsage in_use = g_fg_fi_usage_tag.col_u | MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView
                           | (scale_in ? MTLTextureUsageRenderTarget : 0);
    if (need_fg_in && (!g_fg_in || g_fg_in_tag.w != fg_w || g_fg_in_tag.h != fg_h || g_fg_in_tag.pf != src_pf || (g_fg_in_tag.usage & in_use) != in_use)) {
        if (g_fg_in) defer_obj_release(g_fg_in);
        g_fg_in = nil; g_fg_in_tag = (fg_owned_tag_t){0};
        MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:src_pf width:fg_w height:fg_h mipmapped:NO];
        d.storageMode = MTLStorageModePrivate; d.usage = in_use;
        g_fg_in = [g_dev newTextureWithDescriptor:d];
        if (g_fg_in) {
            g_fg_in.label = @"framegen crop"; res_add(g_fg_in);
            g_fg_in_tag = (fg_owned_tag_t){ .w = (uint32_t)fg_w, .h = (uint32_t)fg_h, .pf = src_pf, .raw_pf = src_pf, .usage = g_fg_in.usage, .rid = g_fg_in.gpuResourceID };
        }
    }
    int want_aa = aa_mode(1) != AA_OFF;
    int fxm = fx_mode(1);
    int want_pfx = (postfx_mode(1) != POSTFX_OFF) && !dm_movie_playing() && !(dm_heat_fx_off && dm_heat_fx_off());
    int want_fg_win = partial && !scale_in && (want_aa || fxm != UP_OFF || want_pfx);
    if (want_fg_win) {
        if (!g_fg_win || g_fg_win_tag.w != src_w || g_fg_win_tag.h != src_h || g_fg_win_tag.pf != src_pf) {
            if (g_fg_win) defer_obj_release(g_fg_win);
            g_fg_win = nil; g_fg_win_tag = (fg_owned_tag_t){0};
            MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:src_pf width:src_w height:src_h mipmapped:NO];
            d.storageMode = MTLStorageModePrivate; d.usage = MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView;
            g_fg_win = [g_dev newTextureWithDescriptor:d];
            if (g_fg_win) {
                g_fg_win.label = @"framegen window"; res_add(g_fg_win);
                g_fg_win_tag = (fg_owned_tag_t){ .w = src_w, .h = src_h, .pf = src_pf, .raw_pf = src_pf, .usage = g_fg_win.usage, .rid = g_fg_win.gpuResourceID };
            }
        }
    } else if (g_fg_win) {
        defer_obj_release(g_fg_win);
        g_fg_win = nil; g_fg_win_tag = (fg_owned_tag_t){0};
    }
    id<MTLRenderPipelineState> ds_pso = scale_in ? fg_ds_pso_for(src_pf) : nil;
    int norm_dep_ok = 1;
    if (norm_dm) {
        if (!dep_t || dep_t->tt != MTLTextureType2D || !fg_ds_dep_init() || !g_fg_norm_u[ai]) {
            norm_dep_ok = 0;
        } else {
            MTLTextureUsage du = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
            g_fg_norm_dep = fg_me_tex(g_fg_norm_dep, MTLPixelFormatDepth32Float, eff_iw, eff_ih, du, @"framegen norm depth");
            if (!g_fg_norm_dep) norm_dep_ok = 0;
        }
    }
    id<MTLTexture> col = need_fg_in ? g_fg_in : src;
    CAMetalLayer *layer = (__bridge CAMetalLayer *)front_metal_layer();
    if (!g_fg_out || !g_fg_out_raw || !col || (scale_in && (!ds_pso || !g_fg_ds_uv[ai])) || !norm_dep_ok || (want_fg_win && !g_fg_win) || !g_fg_alloc[ai] || !g_fg_cb[ai] || !g_fg_pres_alloc[ai] || !g_fg_pres_cb[ai] || !g_fg_uv[ai] || !layer) {
        if (t_res_add_seq > fg_tseq0 && t_res_add_seq > g_fg_res_need) g_fg_res_need = t_res_add_seq;
        fg_undo(&g_fg_gate); os_unfair_lock_lock(&g_fg_lk); s->busy = 0; os_unfair_lock_unlock(&g_fg_lk); return 0;
    }
    uint64_t me_w[3] = {0}, me_h[3] = {0};
    int use_host_me = 0, me_have_prev = 0, me_have_prev_m2 = 0, me_cur_slot = 0, me_prev_slot = 0, use_ml = 0, use_mpp = 0;
    if (want_host_me && fg_me_init()) {
        fg_me_pyramid_dims(fg_w, fg_h, me_w, me_h);
        if (fg_me_ensure_res((NSUInteger)me_w[0], (NSUInteger)me_h[0], (NSUInteger)me_w[1], (NSUInteger)me_h[1], (NSUInteger)me_w[2], (NSUInteger)me_h[2], eff_iw, eff_ih, g_fg_fi_usage_tag.mot_u, ai)) {
            use_host_me = 1;
            me_prev_slot = g_fg_me_prev_slot;
            me_cur_slot = g_fg_me_prev_valid ? (me_prev_slot ^ 1) : 0;
            int me_prewarmed = g_fg_me_prewarmed;
            g_fg_me_prewarmed = 0;
            me_have_prev = g_fg_me_prev_valid && (!o.reset_history || (me_prewarmed && !in.reset)) && ticket == g_fg_me_prev_ticket + 1;
            me_have_prev_m2 = me_have_prev && g_fg_me_m2_valid;
            if (!me_have_prev || (o.reset_history && !me_prewarmed)) {
                atomic_store_explicit(&g_fg_me_prev_still, 0, memory_order_relaxed);
                fg_ane_note_cut();
            }
            int fg_th = nx_thermal_level_now();
            if (fg_th < 0) fg_th = atomic_load_explicit(&g_fg_th, memory_order_relaxed);
            // Thermal-smart Fair (1) ANE preference: suppress ~2 W GPU MPP / ML flow fallback when thermal >= 1 or rung >= 1, keeping < 0.2 W FgAneFlowNet active.
            int fg_thermal_eco = fg_eco_on() || fg_th >= 1 || nvn_heat_rung() >= 1;
            if ((dm_gov_rail_flags() & NX_GOV_RAIL_SUPPRESS_GPU_ML) != 0u) fg_thermal_eco = 1;
            if (me_have_prev && !fg_thermal_eco) {
                double min_slack_s = (g_link_mode == 2) ? 0.002 : 0.0025;
                int tight_budget = (g_link_mode == 2 || g_link_mode == 1) && g_lk_deadline > 0 && (g_lk_deadline - CACurrentMediaTime()) < min_slack_s;
                if (!tight_budget && (g_link_mode == 2 || g_link_mode == 1) && dm_gov_is_active()) {
                    int32_t m_us = dm_gov_present_margin_us();
                    int32_t lim_us = (g_link_mode == 2) ? 1500 : 1200;
                    if (m_us != 0 && m_us < lim_us) tight_budget = 1;
                }
                if (atomic_load_explicit(&g_fg_me_prev_still, memory_order_relaxed)) {
                    atomic_fetch_add_explicit(&g_fg_ml_still_skips, 1, memory_order_relaxed);
                } else if (tight_budget) {
                    atomic_fetch_add_explicit(&g_fg_ml_deadline_skips, 1, memory_order_relaxed);
                } else if (!g_fg_force_ml_enc && fg_mpp_init()) {
                    if (fg_me_ensure_m1_ml((NSUInteger)me_w[1], (NSUInteger)me_h[1])) use_mpp = 1;
                } else if (fg_ml_init() && fg_ml_ensure_res((NSUInteger)me_w[1], (NSUInteger)me_h[1], ai)) {
                    use_ml = 1;
                }
            }
            if (me_have_prev && fg_ane_active_wanted() && dm_gov_ane_admit(NX_GOV_ANE_CLIENT_FG) && atomic_load_explicit(&g_fg_ane_state, memory_order_acquire) == 2) {
                (void)fg_me_ensure_m1_ml((NSUInteger)me_w[1], (NSUInteger)me_h[1]);
                (void)fg_ane_ensure_bufs();
            }
        }
    }
    int use_me_mot = use_host_me && me_have_prev;
    if (o.reset_history) { g_fg_mfx_warmup = 2; g_fg_prev_col_valid = 0; g_fg_ui_reset = 1; }
    int want_smfg_mode = fg_smfg_on();
    if (want_smfg_mode && !use_host_me) {
        static int smfg_no_me_said;
        if (!smfg_no_me_said++) {
            MLOG("frame generation: DM_FRAMEGEN_MODE=smfg requires host GPU motion estimation (inactive on game-supplied motion/DLSS titles); using MetalFX frame interpolator");
        }
    }
    int want_smfg_warmup = (g_fg_mfx_warmup > 0 && !o.reset_history);
    int need_smfg_hist = use_host_me && (want_smfg_mode || g_fg_mfx_warmup > 0);
    if (!need_smfg_hist) {
        g_fg_prev_col_valid = 0;
        g_fg_ui_reset = 1;
    }
    id<MTLRenderPipelineState> smfg_pso = ((want_smfg_mode || want_smfg_warmup) && use_me_mot) ? fg_smfg_pso_for(src_pf) : nil;
    if (need_smfg_hist && (!g_fg_prev_col || g_fg_prev_col.width != fg_w || g_fg_prev_col.height != fg_h || g_fg_prev_col.pixelFormat != src_pf)) {
        g_fg_prev_col = fg_me_tex(g_fg_prev_col, src_pf, fg_w, fg_h, MTLTextureUsageShaderRead, @"framegen prev color");
        g_fg_prev_col_valid = 0;
        g_fg_ui_reset = 1;
    }
    NSUInteger ui_w = (fg_w + 7) / 8, ui_h = (fg_h + 7) / 8;
    if (need_smfg_hist && g_fg_me_pso_ui_mask && (!g_fg_ui_persist[0] || g_fg_ui_persist[0].width != ui_w || g_fg_ui_persist[0].height != ui_h)) {
        for (int u = 0; u < 2; u++) g_fg_ui_persist[u] = fg_me_tex(g_fg_ui_persist[u], MTLPixelFormatR16Float, ui_w, ui_h, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite, @"framegen openfg ui persist");
        g_fg_ui_flip = 0;
        g_fg_ui_reset = 1;
    }
    if (need_smfg_hist && !g_fg_smfg_u[ai]) {
        g_fg_smfg_u[ai] = [g_dev newBufferWithLength:256 options:MTLResourceStorageModeShared];
        if (g_fg_smfg_u[ai]) { g_fg_smfg_u[ai].label = @"framegen smfg params"; res_add(g_fg_smfg_u[ai]); }
    }
    int use_smfg = need_smfg_hist && smfg_pso != nil && g_fg_smfg_at != nil && g_fg_smfg_u[ai] != nil && g_fg_prev_col_valid && g_fg_prev_col != nil;
    int run_ui_mask = need_smfg_hist && g_fg_me_pso_ui_mask != nil && g_fg_smfg_at != nil && g_fg_smfg_u[ai] != nil && g_fg_prev_col_valid && g_fg_prev_col != nil && g_fg_ui_persist[0] != nil && g_fg_ui_persist[1] != nil;
    int ui_in_idx = g_fg_ui_flip & 1, ui_out_idx = (g_fg_ui_flip ^ 1) & 1;
    if (run_ui_mask) g_fg_ui_flip ^= 1;
    id<MTLTexture> norm_mot_tex = nil;
    int run_norm_mot_rs = 0;
    if (norm_dm && !use_me_mot) {
        if (c.is_zero_mot) {
            norm_mot_tex = fg_zero_motion(eff_iw, eff_ih);
        } else if (c.mot && c.mot.textureType == MTLTextureType2D && (c.mot.usage & MTLTextureUsageShaderRead) && fg_resample_motion_init()) {
            if (!g_fg_rs_norm_at) {
                MTL4ArgumentTableDescriptor *rad = [MTL4ArgumentTableDescriptor new];
                rad.maxTextureBindCount = 2; rad.maxSamplerStateBindCount = 1; rad.maxBufferBindCount = 1; rad.initializeBindings = YES;
                rad.label = @"fg_rs_norm_at";
                g_fg_rs_norm_at = [g_dev newArgumentTableWithDescriptor:rad error:nil];
            }
            MTLTextureUsage mu = g_fg_fi_usage_tag.mot_u | MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
            g_fg_norm_mot = fg_me_tex(g_fg_norm_mot, MTLPixelFormatRG16Float, eff_iw, eff_ih, mu, @"framegen norm motion");
            if (g_fg_rs_norm_at && g_fg_norm_mot) {
                norm_mot_tex = g_fg_norm_mot;
                run_norm_mot_rs = 1;
            }
        }
        if (!norm_mot_tex) {
            if (t_res_add_seq > fg_tseq0 && t_res_add_seq > g_fg_res_need) g_fg_res_need = t_res_add_seq;
            fg_undo(&g_fg_gate); os_unfair_lock_lock(&g_fg_lk); s->busy = 0; os_unfair_lock_unlock(&g_fg_lk); return 0;
        }
    }
    if (g_present_layer_resident != layer) { [g_q4 addResidencySet:layer.residencySet]; g_present_layer_resident = layer; }
    uint64_t fg_tseq1 = t_res_add_seq;
    if (fg_tseq1 > fg_tseq0 && fg_tseq1 > g_fg_res_need) g_fg_res_need = fg_tseq1;
    if (g_fg_res_need && atomic_load_explicit(&g_res_done, memory_order_acquire) < g_fg_res_need)
        res_commit_to(g_fg_res_need, LOCK_SITE);
    if (atomic_load_explicit(&g_res_done, memory_order_acquire) < res_seq_now()) {
        res_commit_for(src, LOCK_SITE);
        if ((use_ui_h1 || use_ui_present_hud) && scene_col) res_commit_for(scene_col, LOCK_SITE);
        res_commit_for(c.dep, LOCK_SITE);
        if (!use_me_mot && c.mot) res_commit_for(c.mot, LOCK_SITE);
    }
    pthread_mutex_lock(&g_pq_mu); while ((g_fg_early_done[ai] < g_fg_early_fence[ai] || g_fg_done[ai] < g_fg_fence[ai]) && !gpu_gone()) pthread_cond_wait(&g_pq_cv, &g_pq_mu); pthread_mutex_unlock(&g_pq_mu);
    if (gpu_gone()) { gpu_gone_skip(); os_unfair_lock_lock(&g_fg_lk); s->busy = 0; os_unfair_lock_unlock(&g_fg_lk); fg_undo(&g_fg_gate); return 0; }
    const int use_ane_strided = (g_fg_me_pso_ane_pack_strided != nil && nvn_ane_eval_f16_strided != NULL);
    if (use_host_me) {
        memset(g_fg_me_tag.stat_ptr[ai], 0, sizeof(fg_me_stat));
        *(fg_me_indirect *)g_fg_me_tag.ind_ptr[ai] = (fg_me_indirect){
            .vertexCount = 6u, .instanceCount = 0u, .vertexStart = 0u, .baseInstance = 0u,
        };
        fg_me_params *mp = (fg_me_params *)g_fg_me_tag.u_ptr[ai];
        *mp = (fg_me_params){
            .w0 = (uint32_t)me_w[0], .h0 = (uint32_t)me_h[0],
            .iw = (uint32_t)eff_iw, .ih = (uint32_t)eff_ih,
            .cw = (uint32_t)eff_cw, .ch = (uint32_t)eff_ch,
            .dox = norm_dm ? 0u : (uint32_t)c.dox, .doy = norm_dm ? 0u : (uint32_t)c.doy,
            .dep_w = norm_dm ? (uint32_t)eff_iw : dep_t->w, .dep_h = norm_dm ? (uint32_t)eff_ih : dep_t->h,
            .rev = (uint32_t)c.rev, .has_prev_m2 = (uint32_t)me_have_prev_m2,
            .ml_in_stride = use_ml ? (uint32_t)g_fg_ml_in_stride : 0u,
            .ml_out_stride = use_ml ? (uint32_t)g_fg_ml_out_stride : 0u,
            .w1 = (uint32_t)me_w[1], .h1 = (uint32_t)me_h[1],
        };
        if (scale_in) {
            NSUInteger zr[4] = {0, 0, fg_w, fg_h};
            fg_fill_pyr_uv(mp, (uint32_t)fg_w, (uint32_t)fg_h, zr, 0);
        } else {
            fg_fill_pyr_uv(mp, use_ui_h1 ? (uint32_t)fg_w : src_w, use_ui_h1 ? (uint32_t)fg_h : src_h, r, use_ui_h1 ? 0 : partial);
        }
        // Dedicated 128 B-aligned ANE params slice inside g_fg_me_u[ai] (256 B total) with 256-stride (512 B/row)
        // so fg_me_refine_l1 at offset 0 keeps ml_in_stride == 0 when !use_ml while ANE pack/unpack use 256.
        fg_me_params *mp_ane = (fg_me_params *)((uint8_t *)g_fg_me_tag.u_ptr[ai] + 128u);
        *mp_ane = *mp;
        mp_ane->ml_in_stride = use_ane_strided ? FG_ANE_STRIDE : 0u;
        mp_ane->ml_out_stride = use_ane_strided ? FG_ANE_STRIDE : 0u;
    }
    MTLResourceID col_rid = need_fg_in ? g_fg_in_tag.rid : src_rid;
    MTLResourceID pyr_src_rid = use_ui_h1 ? scene_col.gpuResourceID : scale_in ? col_rid : src_rid;
    [g_fg_alloc[ai] reset];
    [g_fg_pres_alloc[ai] reset];
    id<MTL4CommandBuffer> early_cb = g_fg_cb[ai];
    [early_cb beginCommandBufferWithAllocator:g_fg_alloc[ai]];
    if (scale_in) {
        static int ds_logged;
        if (!ds_logged++) MLOG("frame generation: downsampling %lux%lu -> %lux%lu for MetalFX interpolation (depth %lux%lu; DM_FRAMEGEN_MAX_1080=0 disables)",
                               (unsigned long)r[2], (unsigned long)r[3], (unsigned long)fg_w, (unsigned long)fg_h, (unsigned long)c.iw, (unsigned long)c.ih);
        float *duv = (float *)g_fg_ds_uv[ai].contents;
        duv[0] = (float)r[0] / (float)src_w; duv[1] = (float)r[1] / (float)src_h;
        duv[2] = (float)r[2] / (float)src_w; duv[3] = (float)r[3] / (float)src_h;
        duv[4] = ((float)r[0] + 0.5f) / (float)src_w; duv[5] = ((float)r[1] + 0.5f) / (float)src_h;
        duv[6] = ((float)r[0] + (float)r[2] - 0.5f) / (float)src_w; duv[7] = ((float)r[1] + (float)r[3] - 0.5f) / (float)src_h;
        if (!g_fg_ds_rp) {
            g_fg_ds_rp = [MTL4RenderPassDescriptor new];
            g_fg_ds_ca0 = g_fg_ds_rp.colorAttachments[0];
            g_fg_ds_ca0.loadAction = MTLLoadActionDontCare;
            g_fg_ds_ca0.storeAction = MTLStoreActionStore;
        }
        g_fg_ds_ca0.texture = col;
        id<MTL4RenderCommandEncoder> dre = [early_cb renderCommandEncoderWithDescriptor:g_fg_ds_rp];
        g_fg_ds_ca0.texture = nil;
        if (dre) {
            [dre barrierAfterQueueStages:MTLStageAll beforeStages:MTLStageFragment visibilityOptions:resource_vis()];
            [dre setViewport:(MTLViewport){0.0, 0.0, (double)fg_w, (double)fg_h, 0.0, 1.0}];
            [dre setRenderPipelineState:ds_pso];
            [dre setArgumentTable:g_fg_ds_at atStages:MTLRenderStageFragment];
            [g_fg_ds_at setTexture:(use_ui_present_hud ? scene_col.gpuResourceID : src_rid) atIndex:0];
            [g_fg_ds_at setSamplerState:g_fg_ds_samp.gpuResourceID atIndex:0];
            [g_fg_ds_at setAddress:g_fg_ds_uv[ai].gpuAddress atIndex:0];
            [dre drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [dre barrierAfterStages:MTLStageFragment beforeQueueStages:MTLStageAll visibilityOptions:MTL4VisibilityOptionDevice];
            [dre endEncoding];
        }
    }
    if (norm_dm) {
        fg_dep_ds_params *dp = (fg_dep_ds_params *)g_fg_norm_u[ai].contents;
        float inv_dw = 1.0f / (float)dep_t->w, inv_dh = 1.0f / (float)dep_t->h;
        dp->rect[0] = (float)c.dox * inv_dw; dp->rect[1] = (float)c.doy * inv_dh;
        dp->rect[2] = (float)c.cw * inv_dw; dp->rect[3] = (float)c.ch * inv_dh;
        dp->edge[0] = ((float)c.dox + 0.5f) * inv_dw; dp->edge[1] = ((float)c.doy + 0.5f) * inv_dh;
        dp->edge[2] = ((float)c.dox + (float)c.cw - 0.5f) * inv_dw; dp->edge[3] = ((float)c.doy + (float)c.ch - 0.5f) * inv_dh;
        dp->rev = (uint32_t)(c.rev != 0);
        dp->pad0 = dp->pad1 = dp->pad2 = 0u;
        if (!g_fg_ds_dep_rp) {
            g_fg_ds_dep_rp = [MTL4RenderPassDescriptor new];
            g_fg_ds_dep_rp.depthAttachment.loadAction = MTLLoadActionDontCare;
            g_fg_ds_dep_rp.depthAttachment.storeAction = MTLStoreActionStore;
        }
        g_fg_ds_dep_rp.depthAttachment.texture = g_fg_norm_dep;
        id<MTL4RenderCommandEncoder> ddre = [early_cb renderCommandEncoderWithDescriptor:g_fg_ds_dep_rp];
        g_fg_ds_dep_rp.depthAttachment.texture = nil;
        if (ddre) {
            [ddre barrierAfterQueueStages:MTLStageAll beforeStages:MTLStageFragment visibilityOptions:resource_vis()];
            [ddre setViewport:(MTLViewport){0.0, 0.0, (double)eff_iw, (double)eff_ih, 0.0, 1.0}];
            [ddre setRenderPipelineState:g_fg_ds_dep_pso];
            [ddre setDepthStencilState:g_fg_ds_dep_dss];
            [ddre setArgumentTable:g_fg_ds_dep_at atStages:MTLRenderStageFragment];
            [g_fg_ds_dep_at setTexture:(MTLResourceID){dep_t->rid} atIndex:0];
            [g_fg_ds_dep_at setAddress:g_fg_norm_u[ai].gpuAddress atIndex:0];
            [ddre drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [ddre barrierAfterStages:MTLStageFragment beforeQueueStages:MTLStageAll visibilityOptions:MTL4VisibilityOptionDevice];
            [ddre endEncoding];
        }
    }
    MTLResourceID eff_dep_rid = norm_dm ? g_fg_norm_dep.gpuResourceID : (MTLResourceID){dep_t ? dep_t->rid : 0};
    id<MTL4ComputeCommandEncoder> ce = [early_cb computeCommandEncoder];   // MetalFX opens encoders of its own, which take no barrier: this one orders it after the frame's work and the presents before
    [ce barrierAfterQueueStages:MTLStageAll beforeStages:((use_host_me || run_norm_mot_rs) ? (MTLStageBlit | MTLStageDispatch) : MTLStageBlit) visibilityOptions:resource_vis()];
    if (partial && !scale_in) {
        [ce copyFromTexture:src sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(r[0], r[1], 0) sourceSize:MTLSizeMake(r[2], r[3], 1) toTexture:col destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
    }
    if (run_norm_mot_rs) {
        fg_rs_params *rp = (fg_rs_params *)((uint8_t *)g_fg_norm_u[ai].contents + 128u);
        float inv_sw = 1.0f / (float)c.mot.width, inv_sh = 1.0f / (float)c.mot.height;
        *rp = (fg_rs_params){
            .mox = (float)c.mox, .moy = (float)c.moy,
            .sx = (float)c.cw / (float)eff_iw, .sy = (float)c.ch / (float)eff_ih,
            .inv_sw = inv_sw, .inv_sh = inv_sh,
            .iw = (uint32_t)eff_iw, .ih = (uint32_t)eff_ih,
            .min_u = ((float)c.mox + 0.5f) * inv_sw, .min_v = ((float)c.moy + 0.5f) * inv_sh,
            .max_u = ((float)c.mox + (float)c.cw - 0.5f) * inv_sw, .max_v = ((float)c.moy + (float)c.ch - 0.5f) * inv_sh,
        };
        NSUInteger rtw = 16, rth = 16;
        if (rtw * rth > g_fg_rs_pso.maxTotalThreadsPerThreadgroup) { rtw = 8; rth = 8; }
        [ce setComputePipelineState:g_fg_rs_pso];
        [ce setArgumentTable:g_fg_rs_norm_at];
        [g_fg_rs_norm_at setTexture:c.mot.gpuResourceID atIndex:0];
        [g_fg_rs_norm_at setTexture:norm_mot_tex.gpuResourceID atIndex:1];
        [g_fg_rs_norm_at setSamplerState:g_fg_rs_samp.gpuResourceID atIndex:0];
        [g_fg_rs_norm_at setAddress:g_fg_norm_u[ai].gpuAddress + 128ull atIndex:0];
        [ce dispatchThreadgroups:MTLSizeMake((eff_iw + rtw - 1) / rtw, (eff_ih + rth - 1) / rth, 1) threadsPerThreadgroup:MTLSizeMake(rtw, rth, 1)];
    }
    int ane_pack_slot = -1, ane_use_slot = -1;
    uint64_t ane_pack_seq = 0;
    uint64_t ane_gen_snap = atomic_load_explicit(&g_fg_ane_gen, memory_order_acquire);
    if (use_host_me) {
        id<MTL4ArgumentTable> at = g_fg_me_at;
        [ce setArgumentTable:at];
        // Build 3-level luma pyramid (L0, L1, L2) from HUD-free scene_col (Mode H1) or src sub-crop (Mode H0)
        [at setTexture:pyr_src_rid atIndex:0];
        [at setTexture:g_fg_me_tag.l0_rid[me_cur_slot] atIndex:1];
        [at setTexture:g_fg_me_tag.l1_rid[me_cur_slot] atIndex:2];
        [at setTexture:g_fg_me_tag.l2_rid[me_cur_slot] atIndex:3];
        [at setSamplerState:g_fg_me_samp_rid atIndex:0];
        [at setAddress:g_fg_me_tag.u_gpu[ai] atIndex:0];
        NSUInteger pw = (NSUInteger)me_w[0], ph = (NSUInteger)me_h[0];
        if ((NSUInteger)me_w[1] * 2 > pw) pw = (NSUInteger)me_w[1] * 2;
        if ((NSUInteger)me_w[2] * 4 > pw) pw = (NSUInteger)me_w[2] * 4;
        if ((NSUInteger)me_h[1] * 2 > ph) ph = (NSUInteger)me_h[1] * 2;
        if ((NSUInteger)me_h[2] * 4 > ph) ph = (NSUInteger)me_h[2] * 4;
        [ce setComputePipelineState:g_fg_me_pso_pyr];
        [ce dispatchThreadgroups:MTLSizeMake((pw + 15) / 16, (ph + 15) / 16, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
        if (me_have_prev) {
            const int ane_avail = fg_ane_active_wanted() && dm_gov_ane_admit(NX_GOV_ANE_CLIENT_FG) &&
                                  atomic_load_explicit(&g_fg_ane_state, memory_order_acquire) == 2 &&
                                  (use_ane_strided || g_fg_me_pso_ane_pack) && g_fg_me_pso_ane_unpack && fg_ane_ensure_bufs();
            const int cut_now = in.reset || atomic_load_explicit(&g_fg_cut_reset, memory_order_relaxed);
            const int prev_still = atomic_load_explicit(&g_fg_me_prev_still, memory_order_relaxed);
            const uint64_t lps = atomic_load_explicit(&g_fg_ane_last_packed_seq, memory_order_acquire);
            const uint64_t cut_s = atomic_load_explicit(&g_fg_ane_cut_seq, memory_order_acquire);
            const uint64_t used_s = atomic_load_explicit(&g_fg_ane_used_seq, memory_order_acquire);
            const int ane_expected_ready = (lps > cut_s && lps > used_s);
            if (ane_avail) {
                fg_ane_pick_t pick = fg_ane_pick_slots(cut_now, prev_still);
                ane_use_slot = pick.use_slot;
                ane_pack_slot = pick.pack_slot;
                ane_pack_seq = pick.pack_seq;
            }
            if (ane_use_slot >= 0 && !fg_me_ensure_m1_ml((NSUInteger)me_w[1], (NSUInteger)me_h[1])) ane_use_slot = -1;
            if (t_res_add_seq > g_fg_res_need) {
                g_fg_res_need = t_res_add_seq;
                res_commit_to(g_fg_res_need, LOCK_SITE);
            }
            [ce barrierAfterEncoderStages:MTLStageDispatch beforeEncoderStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice];
            if (ane_pack_slot >= 0) {
                [at setTexture:g_fg_me_tag.l1_rid[me_cur_slot] atIndex:0];
                [at setTexture:g_fg_me_tag.l1_rid[me_prev_slot] atIndex:1];
                [at setSamplerState:g_fg_me_samp_rid atIndex:0];
                [at setAddress:g_fg_ane_in[ane_pack_slot].gpuAddress atIndex:0];
                if (use_ane_strided) {
                    [at setAddress:g_fg_me_tag.u_gpu[ai] + 128u atIndex:1];
                    [ce setComputePipelineState:g_fg_me_pso_ane_pack_strided];
                } else {
                    [ce setComputePipelineState:g_fg_me_pso_ane_pack];
                }
                [ce dispatchThreadgroups:MTLSizeMake((FG_ANE_W + 15u) / 16u, (FG_ANE_H + 15u) / 16u, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
            }
            MTLResourceID m1_src_rid = g_fg_me_tag.m1_rid;
            if (ane_use_slot >= 0) {
                // Dedicated ANE hit: skip fg_me_coarse + fg_me_refine_l1 + fg_mpp_flow_l1 on GPU!
                [at setTexture:g_fg_me_tag.l1_rid[me_cur_slot] atIndex:0];
                [at setTexture:g_fg_me_tag.l1_rid[me_prev_slot] atIndex:1];
                [at setTexture:g_fg_me_tag.m1_ml_rid atIndex:2];
                [at setSamplerState:g_fg_me_samp_rid atIndex:0];
                [at setAddress:g_fg_ane_out[ane_use_slot].gpuAddress atIndex:0];
                [at setAddress:g_fg_me_tag.u_gpu[ai] + 128u atIndex:1];
                [at setAddress:g_fg_me_tag.stat_gpu[ai] atIndex:2];
                [ce setComputePipelineState:g_fg_me_pso_ane_unpack];
                [ce dispatchThreadgroups:MTLSizeMake(((NSUInteger)me_w[1] + 15) / 16, ((NSUInteger)me_h[1] + 15) / 16, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
                m1_src_rid = g_fg_me_tag.m1_ml_rid;
                uint64_t hits = atomic_fetch_add_explicit(&g_fg_ane_hits, 1, memory_order_relaxed) + 1;
                dm_gov_note_fg_ane((uint32_t)hits, (uint32_t)atomic_load_explicit(&g_fg_ane_misses, memory_order_relaxed));
            } else {
                if (ane_avail && !cut_now && !prev_still) {
                    if (ane_expected_ready) {
                        uint64_t misses = atomic_fetch_add_explicit(&g_fg_ane_misses, 1, memory_order_relaxed) + 1;
                        dm_gov_note_fg_ane((uint32_t)atomic_load_explicit(&g_fg_ane_hits, memory_order_relaxed), (uint32_t)misses);
                    }
                }
                // Coarse block match on L2 with 10x10 cur + 20x20 motion-anchored prev TG-SRAM + 2-step diamond + parabolic fit (fixed 8x8 threadgroup)
                [at setTexture:g_fg_me_tag.l2_rid[me_cur_slot] atIndex:0];
                [at setTexture:g_fg_me_tag.l2_rid[me_prev_slot] atIndex:1];
                [at setTexture:g_fg_me_tag.m2_rid[me_cur_slot] atIndex:2];
                [at setTexture:g_fg_me_tag.m2_rid[me_have_prev_m2 ? me_prev_slot : me_cur_slot] atIndex:3];
                [at setAddress:g_fg_me_tag.stat_gpu[ai] atIndex:0];
                [at setAddress:g_fg_me_tag.u_gpu[ai] atIndex:1];
                [ce setComputePipelineState:g_fg_me_pso_coarse];
                [ce dispatchThreadgroups:MTLSizeMake(((NSUInteger)me_w[2] + 7) / 8, ((NSUInteger)me_h[2] + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
                [ce barrierAfterEncoderStages:MTLStageDispatch beforeEncoderStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice];
                // Refine on L1 with inline scene-cut & still verdict, 10x10 cur + 24x24 motion-anchored prev TG-SRAM, 2-step diamond, parabolic fit, and fused 6-ch Core AI tensor pack (fixed 8x8 threadgroup)
                [at setTexture:g_fg_me_tag.l1_rid[me_cur_slot] atIndex:0];
                [at setTexture:g_fg_me_tag.l1_rid[me_prev_slot] atIndex:1];
                [at setTexture:g_fg_me_tag.m2_rid[me_cur_slot] atIndex:2];
                [at setTexture:g_fg_me_tag.m1_rid atIndex:3];
                [at setAddress:g_fg_me_tag.stat_gpu[ai] atIndex:0];
                [at setAddress:g_fg_me_tag.u_gpu[ai] atIndex:1];
                [at setAddress:(use_ml ? g_fg_ml_in_buf[ai].gpuAddress : g_fg_me_tag.stat_gpu[ai]) atIndex:2];
                [ce setComputePipelineState:g_fg_me_pso_refine];
                [ce dispatchThreadgroups:MTLSizeMake(((NSUInteger)me_w[1] + 7) / 8, ((NSUInteger)me_h[1] + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
                if (use_mpp) {
                    [ce barrierAfterEncoderStages:MTLStageDispatch beforeEncoderStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice];
                    [at setTexture:g_fg_me_tag.l1_rid[me_cur_slot] atIndex:0];
                    [at setTexture:g_fg_me_tag.l1_rid[me_prev_slot] atIndex:1];
                    [at setTexture:g_fg_me_tag.m1_rid atIndex:2];
                    [at setTexture:g_fg_me_tag.m1_ml_rid atIndex:3];
                    [at setAddress:g_fg_mpp_wbuf_gpu atIndex:0];
                    [at setAddress:g_fg_me_tag.u_gpu[ai] atIndex:1];
                    [at setAddress:g_fg_me_tag.stat_gpu[ai] atIndex:2];
                    [ce setComputePipelineState:g_fg_me_pso_mpp_flow];
                    [ce dispatchThreadgroups:MTLSizeMake(((NSUInteger)me_w[1] + 7) / 8, ((NSUInteger)me_h[1] + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(32, 4, 1)];
                    m1_src_rid = g_fg_me_tag.m1_ml_rid;
                } else if (use_ml) {
                    [ce barrierAfterStages:(MTLStageBlit | MTLStageDispatch) beforeQueueStages:MTLStageMachineLearning visibilityOptions:MTL4VisibilityOptionDevice];
                    [ce endEncoding];
                    id<MTL4MachineLearningCommandEncoder> mle = [early_cb machineLearningCommandEncoder];
                    [mle setPipelineState:g_fg_ml_pso];
                    [mle setArgumentTable:g_fg_ml_at];
                    [g_fg_ml_at setResource:g_fg_ml_in_ten[ai].gpuResourceID atBufferIndex:0];
                    [g_fg_ml_at setResource:g_fg_ml_out_ten[ai].gpuResourceID atBufferIndex:1];
                    [mle dispatchNetworkWithIntermediatesHeap:g_fg_ml_heap];
                    [mle barrierAfterStages:MTLStageMachineLearning beforeQueueStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice];
                    [mle endEncoding];
                    ce = [early_cb computeCommandEncoder];
                    [ce setArgumentTable:at];
                    [at setTexture:g_fg_me_tag.l1_rid[me_cur_slot] atIndex:0];
                    [at setTexture:g_fg_me_tag.l1_rid[me_prev_slot] atIndex:1];
                    [at setTexture:g_fg_me_tag.m1_rid atIndex:2];
                    [at setTexture:g_fg_me_tag.m1_ml_rid atIndex:3];
                    [at setSamplerState:g_fg_me_samp_rid atIndex:0];
                    [at setAddress:g_fg_ml_out_buf[ai].gpuAddress atIndex:0];
                    [at setAddress:g_fg_me_tag.u_gpu[ai] atIndex:1];
                    [at setAddress:g_fg_me_tag.stat_gpu[ai] atIndex:2];
                    [ce setComputePipelineState:g_fg_me_pso_ml_apply];
                    [ce dispatchThreadgroups:MTLSizeMake(((NSUInteger)me_w[1] + 15) / 16, ((NSUInteger)me_h[1] + 15) / 16, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
                    m1_src_rid = g_fg_me_tag.m1_ml_rid;
                }
            }
            [ce barrierAfterEncoderStages:MTLStageDispatch beforeEncoderStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice];
            // L0 5-candidate SAD solve + L0 cut-guard alpha map + active-tile indirect compaction (fixed 8x8 threadgroup)
            [at setTexture:g_fg_me_tag.l0_rid[me_cur_slot] atIndex:0];
            [at setTexture:g_fg_me_tag.l0_rid[me_prev_slot] atIndex:1];
            [at setTexture:m1_src_rid atIndex:2];
            [at setTexture:g_fg_me_tag.m0_rid atIndex:3];
            [at setTexture:g_fg_me_tag.cut_l0_rid atIndex:4];
            [at setTexture:eff_dep_rid atIndex:5];
            [at setAddress:g_fg_me_tag.u_gpu[ai] atIndex:0];
            [at setAddress:g_fg_me_tag.stat_gpu[ai] atIndex:1];
            [at setAddress:g_fg_me_tag.ind_gpu[ai] atIndex:2];
            [at setAddress:g_fg_me_tag.tiles_gpu[ai] atIndex:3];
            [ce setComputePipelineState:g_fg_me_pso_solve];
            [ce dispatchThreadgroups:MTLSizeMake(((NSUInteger)me_w[0] + 7) / 8, ((NSUInteger)me_h[0] + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
            [ce barrierAfterEncoderStages:MTLStageDispatch beforeEncoderStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice];
            // 2x2 pixel-per-thread zero-TG-SRAM, zero-barrier exact4x/register-cached depth-guided bilateral gather of L0 motion into eff_iw x eff_ih RG16F motion texture
            [at setTexture:g_fg_me_tag.m0_rid atIndex:0];
            [at setTexture:eff_dep_rid atIndex:1];
            [at setTexture:g_fg_me_tag.mot_rid atIndex:2];
            [at setAddress:g_fg_me_tag.u_gpu[ai] atIndex:0];
            [at setAddress:g_fg_me_tag.stat_gpu[ai] atIndex:1];
            [ce setComputePipelineState:g_fg_me_pso_up_m0];
            if (g_fg_me_up_256) {
                [ce dispatchThreadgroups:MTLSizeMake((eff_iw + 31) / 32, (eff_ih + 31) / 32, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
            } else {
                fg_me_dispatch_2d(ce, g_fg_me_pso_up_m0, (eff_iw + 1) / 2, (eff_ih + 1) / 2);
            }
        }
    }
    if (run_ui_mask || use_smfg) {
        fg_smfg_params_t *sp = (fg_smfg_params_t *)g_fg_smfg_u[ai].contents;
        *sp = (fg_smfg_params_t){
            .w = (uint32_t)fg_w, .h = (uint32_t)fg_h,
            .inv_full = {1.0f / (float)fg_w, 1.0f / (float)fg_h},
            .mv_scale = {(float)fg_w / (float)eff_cw, (float)fg_h / (float)eff_ch},
            .mv_uv_scale = {eff_iw ? ((float)eff_cw / (float)eff_iw) : 1.0f, eff_ih ? ((float)eff_ch / (float)eff_ih) : 1.0f},
            .disocc_thr = 0.12f,
            .flags = (g_fg_ui_reset ? 1u : 0u) | (run_ui_mask ? 2u : 0u),
        };
    }
    if (run_ui_mask) {
        [ce barrierAfterEncoderStages:MTLStageDispatch | MTLStageBlit beforeEncoderStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice];
        [ce setComputePipelineState:g_fg_me_pso_ui_mask];
        [ce setArgumentTable:g_fg_smfg_at];
        [g_fg_smfg_at setTexture:col_rid atIndex:0];
        [g_fg_smfg_at setTexture:g_fg_prev_col.gpuResourceID atIndex:1];
        [g_fg_smfg_at setTexture:g_fg_ui_persist[ui_in_idx].gpuResourceID atIndex:2];
        [g_fg_smfg_at setTexture:g_fg_ui_persist[ui_out_idx].gpuResourceID atIndex:3];
        [g_fg_smfg_at setAddress:g_fg_smfg_u[ai].gpuAddress atIndex:0];
        [ce dispatchThreadgroups:MTLSizeMake((ui_w + 15) / 16, (ui_h + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(16, 8, 1)];
        g_fg_ui_reset = 0;
    }
    [ce barrierAfterStages:((use_host_me || run_norm_mot_rs || run_ui_mask) ? (MTLStageBlit | MTLStageDispatch) : MTLStageBlit) beforeQueueStages:MTLStageAll visibilityOptions:resource_vis()];   // kept wide (12-01 barrier audit): MetalFX's encoders take no barrier and their stages are not ours to know
    [ce endEncoding];
    // Encode MetalFX unless DM_FRAMEGEN_MODE=smfg replaces it full-time (during 2-frame warmup, MetalFX still warms up silently while SMFG draws the clean midpoint below!)
    if (!(want_smfg_mode && use_smfg)) {
        if (use_ui_h1) {
            fi.colorTexture = scene_col; fi.uiTexture = col; fi.uiTextureComposited = YES;
        } else {
            fi.colorTexture = col; fi.uiTexture = nil; fi.uiTextureComposited = NO;
        }
        float eff_mvx = (norm_dm && !c.is_zero_mot && c.cw) ? (c.mvx * ((float)eff_cw / (float)c.cw)) : c.mvx;
        float eff_mvy = (norm_dm && !c.is_zero_mot && c.ch) ? (c.mvy * ((float)eff_ch / (float)c.ch)) : c.mvy;
        fi.prevColorTexture = nil; fi.depthTexture = norm_dm ? g_fg_norm_dep : c.dep; fi.motionTexture = use_me_mot ? g_fg_me_mot : (norm_dm ? norm_mot_tex : c.mot); fi.outputTexture = g_fg_out;
        fi.contentWidth = eff_cw; fi.contentHeight = eff_ch; fi.depthContentOffsetX = norm_dm ? 0 : c.dox; fi.depthContentOffsetY = norm_dm ? 0 : c.doy;
        fi.motionContentOffsetX = (use_me_mot || norm_dm) ? 0 : c.mox; fi.motionContentOffsetY = (use_me_mot || norm_dm) ? 0 : c.moy;
        fi.outputOffsetX = 0; fi.outputOffsetY = 0;
        fi.motionVectorScaleX = use_me_mot ? 1.0f : eff_mvx; fi.motionVectorScaleY = use_me_mot ? 1.0f : eff_mvy; fi.jitterOffsetX = c.jx; fi.jitterOffsetY = c.jy;
        fi.deltaTime = (float)it->period; fi.depthReversed = c.rev; fi.shouldResetHistory = o.reset_history;
        fi.nearPlane = 0.1f; fi.farPlane = 1000.0f; fi.fieldOfView = 60.0f; fi.aspectRatio = eff_ch ? (float)eff_cw / (float)eff_ch : 16.0f / 9.0f;   // not known generically (no matrices: "not supplied")
        [fi encodeToCommandBuffer:early_cb];
        fi.colorTexture = nil; fi.prevColorTexture = nil; fi.uiTexture = nil; fi.depthTexture = nil; fi.motionTexture = nil; fi.outputTexture = nil;
    }
    if (use_smfg) {
        if (!g_fg_smfg_rp) {
            g_fg_smfg_rp = [MTL4RenderPassDescriptor new];
            g_fg_smfg_rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
            g_fg_smfg_rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        }
        g_fg_smfg_rp.colorAttachments[0].texture = g_fg_out;
        id<MTL4RenderCommandEncoder> sre = [early_cb renderCommandEncoderWithDescriptor:g_fg_smfg_rp];
        g_fg_smfg_rp.colorAttachments[0].texture = nil;
        if (sre) {
            [sre barrierAfterQueueStages:MTLStageAll beforeStages:MTLStageFragment visibilityOptions:resource_vis()];
            [sre setViewport:(MTLViewport){0.0, 0.0, (double)fg_w, (double)fg_h, 0.0, 1.0}];
            [sre setRenderPipelineState:smfg_pso];
            [sre setArgumentTable:g_fg_smfg_at atStages:MTLRenderStageFragment];
            [g_fg_smfg_at setTexture:g_fg_prev_col.gpuResourceID atIndex:0];
            [g_fg_smfg_at setTexture:col_rid atIndex:1];
            [g_fg_smfg_at setTexture:g_fg_me_tag.mot_rid atIndex:2];
            id<MTLTexture> smfg_ui_tex = (run_ui_mask && g_fg_ui_persist[ui_out_idx]) ? g_fg_ui_persist[ui_out_idx] : g_fg_prev_col;
            [g_fg_smfg_at setTexture:smfg_ui_tex.gpuResourceID atIndex:3];
            [g_fg_smfg_at setAddress:g_fg_smfg_u[ai].gpuAddress atIndex:0];
            [sre drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [sre barrierAfterStages:MTLStageFragment beforeQueueStages:MTLStageAll visibilityOptions:MTL4VisibilityOptionDevice];
            [sre endEncoding];
        }
    }
    if (g_fg_mfx_warmup > 0 && !o.reset_history) g_fg_mfx_warmup--;
    int copy_prev_col = use_host_me && (want_smfg_mode || g_fg_mfx_warmup > 0) && g_fg_prev_col != nil;
    if (copy_prev_col) {
        id<MTL4ComputeCommandEncoder> pce = [early_cb computeCommandEncoder];
        [pce barrierAfterQueueStages:MTLStageAll beforeStages:MTLStageBlit visibilityOptions:MTL4VisibilityOptionDevice];
        [pce copyFromTexture:col sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(fg_w, fg_h, 1)
                   toTexture:g_fg_prev_col destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
        [pce barrierAfterStages:MTLStageBlit beforeQueueStages:MTLStageAll visibilityOptions:MTL4VisibilityOptionDevice];
        [pce endEncoding];
        g_fg_prev_col_valid = 1;
    } else if (!want_smfg_mode && g_fg_mfx_warmup == 0) {
        g_fg_prev_col_valid = 0;
        g_fg_ui_reset = 1;
    }
    id<MTLRenderPipelineState> cut_pso = use_me_mot ? fg_cut_pso_for(src_pf) : nil;
    int run_cut_guard = use_me_mot && cut_pso != nil && g_fg_cut_at != nil;
    int cut_guarded = 0;
    if (run_cut_guard) {
        if (!g_fg_cut_rp) {
            g_fg_cut_rp = [MTL4RenderPassDescriptor new];
            g_fg_cut_ca0 = g_fg_cut_rp.colorAttachments[0];
            g_fg_cut_ca0.loadAction = MTLLoadActionLoad;
            g_fg_cut_ca0.storeAction = MTLStoreActionStore;
        }
        g_fg_cut_ca0.texture = g_fg_out;
        id<MTL4RenderCommandEncoder> re = [early_cb renderCommandEncoderWithDescriptor:g_fg_cut_rp];
        g_fg_cut_ca0.texture = nil;
        if (re) {
            [re barrierAfterQueueStages:MTLStageAll beforeStages:(MTLStageVertex | MTLStageFragment) visibilityOptions:resource_vis()];
            [re setViewport:(MTLViewport){0.0, 0.0, (double)fg_w, (double)fg_h, 0.0, 1.0}];
            [re setRenderPipelineState:cut_pso];
            [re setArgumentTable:g_fg_cut_at atStages:(MTLRenderStageVertex | MTLRenderStageFragment)];
            [g_fg_cut_at setAddress:g_fg_me_tag.u_gpu[ai] atIndex:0];
            [g_fg_cut_at setAddress:g_fg_me_tag.tiles_gpu[ai] atIndex:1];
            [g_fg_cut_at setTexture:g_fg_me_tag.cut_l0_rid atIndex:0];
            [g_fg_cut_at setTexture:col_rid atIndex:1];
            [g_fg_cut_at setSamplerState:g_fg_me_samp_rid atIndex:0];
            [re drawPrimitives:MTLPrimitiveTypeTriangle indirectBuffer:g_fg_me_tag.ind_gpu[ai]];
            [re barrierAfterStages:MTLStageFragment beforeQueueStages:MTLStageAll visibilityOptions:MTL4VisibilityOptionDevice];
            [re endEncoding];
            cut_guarded = 1;
        }
    }
    if (want_fg_win) {   // G to the crop's place in g_fg_win (only when present edge-AA or MetalFX spatial upscale is active)
        ce = [early_cb computeCommandEncoder];
        if (!cut_guarded) [ce barrierAfterQueueStages:MTLStageAll beforeStages:MTLStageBlit visibilityOptions:MTL4VisibilityOptionDevice];
        [ce copyFromTexture:g_fg_out sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(r[2], r[3], 1) toTexture:g_fg_win destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(r[0], r[1], 0)];
        [ce barrierAfterStages:MTLStageBlit beforeQueueStages:MTLStageAll visibilityOptions:MTL4VisibilityOptionDevice];
        [ce endEncoding];
    }
    id<MTLTexture> shots[2]; fg_shot_copy(early_cb, col, shots);
    [early_cb endCommandBuffer];
    uint64_t seq = g_fg_n;
    MTL4CommitOptions *early_op = [MTL4CommitOptions new];
    // A Metal 4 command buffer retains nothing: what early_cb reads and writes lives until early_cb completes.
    id<MTLTexture> keep_dep = c.dep, keep_mot = use_me_mot ? g_fg_me_mot : c.mot, keep_src = src, keep_col = col, keep_scene_col = (use_ui_h1 || use_ui_present_hud) ? scene_col : nil, keep_out = g_fg_out, keep_win = want_fg_win ? g_fg_win : nil;
    id<MTLTexture> keep_norm_dep = norm_dm ? g_fg_norm_dep : nil, keep_norm_mot = norm_dm ? norm_mot_tex : nil;
    id<MTLBuffer> keep_norm_u = norm_dm ? g_fg_norm_u[ai] : nil;
    id<MTLTexture> keep_l0c = use_host_me ? g_fg_me_l0[me_cur_slot] : nil, keep_l1c = use_host_me ? g_fg_me_l1[me_cur_slot] : nil, keep_l2c = use_host_me ? g_fg_me_l2[me_cur_slot] : nil;
    id<MTLTexture> keep_l0p = use_me_mot ? g_fg_me_l0[me_prev_slot] : nil, keep_l1p = use_me_mot ? g_fg_me_l1[me_prev_slot] : nil, keep_l2p = use_me_mot ? g_fg_me_l2[me_prev_slot] : nil;
    id<MTLTexture> keep_m2c = use_me_mot ? g_fg_me_m2[me_cur_slot] : nil, keep_m2p = (use_me_mot && me_have_prev_m2) ? g_fg_me_m2[me_prev_slot] : nil, keep_m1 = use_me_mot ? g_fg_me_m1 : nil, keep_m1_ml = (use_ml || use_mpp || ane_use_slot >= 0) ? g_fg_me_m1_ml : nil;
    id<MTLTexture> keep_m0 = use_me_mot ? g_fg_me_m0 : nil, keep_cut_l0 = use_me_mot ? g_fg_me_cut_l0 : nil;
    id<MTLTexture> keep_prev_col = (copy_prev_col || use_smfg || run_ui_mask) ? g_fg_prev_col : nil;
    id<MTLTexture> keep_ui0 = (run_ui_mask || use_smfg) ? g_fg_ui_persist[0] : nil, keep_ui1 = (run_ui_mask || use_smfg) ? g_fg_ui_persist[1] : nil;
    id<MTLBuffer> keep_smfg_u = (run_ui_mask || use_smfg) ? g_fg_smfg_u[ai] : nil;
    id<MTLRenderPipelineState> keep_smfg_pso = use_smfg ? smfg_pso : nil;
    id<MTLBuffer> keep_me_stat = use_me_mot ? g_fg_me_stat[ai] : nil, keep_me_u = use_host_me ? g_fg_me_u[ai] : nil, keep_mpp_wbuf = use_mpp ? g_fg_mpp_wbuf : nil;
    id<MTLBuffer> keep_me_ind = use_me_mot ? g_fg_me_indirect[ai] : nil, keep_me_tiles = use_me_mot ? g_fg_me_tiles[ai] : nil;
    id<MTLRenderPipelineState> keep_cut_pso = run_cut_guard ? cut_pso : nil;
    id<MTLRenderPipelineState> keep_ds_pso = scale_in ? ds_pso : nil;
    id<MTLBuffer> keep_ds_uv = scale_in ? g_fg_ds_uv[ai] : nil;
    id<MTL4MachineLearningPipelineState> keep_ml_pso = use_ml ? g_fg_ml_pso : nil;
    id<MTLHeap> keep_ml_heap = use_ml ? g_fg_ml_heap : nil;
    id<MTLBuffer> keep_ml_in_buf = use_ml ? g_fg_ml_in_buf[ai] : nil, keep_ml_out_buf = use_ml ? g_fg_ml_out_buf[ai] : nil;
    id<MTLTensor> keep_ml_in_ten = use_ml ? g_fg_ml_in_ten[ai] : nil, keep_ml_out_ten = use_ml ? g_fg_ml_out_ten[ai] : nil;
    id<MTLBuffer> keep_ane_in = (use_host_me && ane_pack_slot >= 0) ? g_fg_ane_in[ane_pack_slot] : nil;
    id<MTLBuffer> keep_ane_out_p = (use_host_me && ane_pack_slot >= 0) ? g_fg_ane_out[ane_pack_slot] : nil;
    id<MTLBuffer> keep_ane_out_u = (use_host_me && ane_use_slot >= 0) ? g_fg_ane_out[ane_use_slot] : nil;
    if (keep_ane_in) {
        atomic_store_explicit(&g_fg_ane_busy[ane_pack_slot], 1, memory_order_release);
        atomic_store_explicit(&g_fg_ane_last_packed_seq, ane_pack_seq, memory_order_release);
    }
    id<MTL4FXFrameInterpolator> keep_fi = fi;
    id<MTLTexture> keep_shot0 = shots[0], keep_shot1 = shots[1];
    [early_op addFeedbackHandler:^(id<MTL4CommitFeedback> f) {
        fb_in("generated frame early");
        (void)keep_dep; (void)keep_mot; (void)keep_src; (void)keep_col; (void)keep_scene_col; (void)keep_out; (void)keep_win; (void)keep_fi;
        (void)keep_norm_dep; (void)keep_norm_mot; (void)keep_norm_u;
        (void)keep_l0c; (void)keep_l1c; (void)keep_l2c; (void)keep_l0p; (void)keep_l1p; (void)keep_l2p; (void)keep_m2c; (void)keep_m2p; (void)keep_m1; (void)keep_m1_ml; (void)keep_m0; (void)keep_cut_l0;
        (void)keep_me_u; (void)keep_me_ind; (void)keep_me_tiles; (void)keep_cut_pso; (void)keep_ds_pso; (void)keep_ds_uv; (void)keep_mpp_wbuf;
        (void)keep_prev_col; (void)keep_ui0; (void)keep_ui1; (void)keep_smfg_u; (void)keep_smfg_pso;
        (void)keep_ml_pso; (void)keep_ml_heap; (void)keep_ml_in_buf; (void)keep_ml_out_buf; (void)keep_ml_in_ten; (void)keep_ml_out_ten;
        (void)keep_ane_out_u; (void)keep_shot0; (void)keep_shot1;
        int is_cut_fb = 0;
        if (keep_me_stat) {
            const fg_me_stat *st = (const fg_me_stat *)keep_me_stat.contents;
            int is_still = st->total_cnt > 0u && st->hi_cnt == 0u && st->nz_cnt == 0u &&
                           (float)st->sum_sad <= (float)st->total_cnt * (0.003f * 256.0f);
            atomic_store_explicit(&g_fg_me_prev_still, is_still, memory_order_relaxed);
            int is_cut = st->cut != 0u || (st->total_cnt > 0u &&
                         ((float)st->sum_sad / ((float)st->total_cnt * 256.0f)) > 0.18f &&
                         ((float)st->hi_cnt / (float)st->total_cnt) > 0.55f);
            if (is_cut) {
                is_cut_fb = 1;
                atomic_store_explicit(&g_fg_cut_reset, 1, memory_order_relaxed);
                fg_ane_note_cut();
                atomic_fetch_add_explicit(&g_fg_me_cuts, 1, memory_order_relaxed);
            }
        }
        if (keep_ane_in && keep_ane_out_p) {
            if (!f.error && !is_cut_fb && g_fg_ane_eval_q &&
                dm_gov_ane_admit(NX_GOV_ANE_CLIENT_FG) &&
                atomic_load_explicit(&g_fg_ane_state, memory_order_acquire) == 2 &&
                atomic_load_explicit(&g_fg_ane_gen, memory_order_acquire) == ane_gen_snap) {
                int pslot = ane_pack_slot;
                uint64_t pseq = ane_pack_seq;
                uint64_t gsnap = ane_gen_snap;
                dispatch_async(g_fg_ane_eval_q, ^{ @autoreleasepool {
                    const uint32_t ish_u[4] = {1u, 6u, FG_ANE_H, FG_ANE_W};
                    const uint32_t osh_u[4] = {1u, 3u, FG_ANE_H, FG_ANE_W};
                    const int ish[4] = {1, 6, FG_ANE_H, FG_ANE_W};
                    const int osh[4] = {1, 3, FG_ANE_H, FG_ANE_W};
                    int was_zc = 0;
                    int eval_ok = 0;
                    nvn_ane_model_t *am = g_fg_ane_model;
                    if (am && atomic_load_explicit(&g_fg_ane_gen, memory_order_acquire) == gsnap &&
                        pseq > atomic_load_explicit(&g_fg_ane_cut_seq, memory_order_acquire)) {
                        if (use_ane_strided && nvn_ane_eval_f16_strided) {
                            eval_ok = nvn_ane_eval_f16_strided(am, keep_ane_in.contents, ish_u, FG_ANE_STRIDE,
                                                               keep_ane_out_p.contents, osh_u, FG_ANE_STRIDE,
                                                               keep_ane_out_p.length, &was_zc);
                        } else if (nvn_ane_eval_f16_zero_copy) {
                            eval_ok = nvn_ane_eval_f16_zero_copy(am, keep_ane_in.contents, ish,
                                                                 keep_ane_out_p.contents, osh, &was_zc);
                        }
                    }
                    if (eval_ok) {
                        if (!atomic_exchange_explicit(&g_fg_ane_logged_zc, 1, memory_order_relaxed)) {
                            MLOG("frame generation ANE: first eval completed (zero_copy=%d)", was_zc);
                        }
                        if (atomic_load_explicit(&g_fg_ane_gen, memory_order_acquire) == gsnap &&
                            pseq > atomic_load_explicit(&g_fg_ane_cut_seq, memory_order_acquire)) {
                            atomic_store_explicit(&g_fg_ane_slot_seq[pslot], pseq, memory_order_release);
                            atomic_store_explicit(&g_fg_ane_ready_slot, pslot, memory_order_release);
                        }
                    }
                    atomic_store_explicit(&g_fg_ane_busy[pslot], 0, memory_order_release);
                } });
            } else {
                atomic_store_explicit(&g_fg_ane_busy[ane_pack_slot], 0, memory_order_release);
            }
        }
        gpu_busy_note(f.GPUStartTime, f.GPUEndTime);
        if (f.error) { MLOG("[RED] frame generation: generated frame early command buffer error: %s", f.error.description.UTF8String); gpu_lost_check(f.error, "generated frame early"); }
        double ems = (f.GPUEndTime - f.GPUStartTime) * 1e3;
        pthread_mutex_lock(&g_pq_mu);
        if (seq > g_fg_early_done[ai]) g_fg_early_done[ai] = seq;
        if (ems > 0 && ems < 1000) { g_fg_early_ms[ai] = ems; g_fg_early_ms_seq[ai] = seq; }
        g_pq_inflight--;
        pthread_cond_broadcast(&g_pq_cv);
        pthread_mutex_unlock(&g_pq_mu);
        fb_out();
    }];
    pthread_mutex_lock(&g_pq_mu); g_pq_inflight++; pthread_mutex_unlock(&g_pq_mu);
    if (gpu_gone()) {
        if (keep_ane_in) atomic_store_explicit(&g_fg_ane_busy[ane_pack_slot], 0, memory_order_release);
        gpu_gone_skip();
        pthread_mutex_lock(&g_pq_mu); g_pq_inflight--; pthread_cond_broadcast(&g_pq_cv); pthread_mutex_unlock(&g_pq_mu);
        os_unfair_lock_lock(&g_fg_lk); s->busy = 0; os_unfair_lock_unlock(&g_fg_lk); fg_undo(&g_fg_gate); return 0;
    }
    // Commit all drawable-independent work (ME + MetalFX + cut-guard + window/shot copy) BEFORE waiting on the display drawable
    id<MTL4CommandBuffer> early_bufs[] = {early_cb};
    [g_q4 commit:early_bufs count:1 options:early_op];
    atomic_fetch_add_explicit(&g_fg_early_cb_commits, 1, memory_order_relaxed);
    g_fg_early_fence[ai] = seq;
    if (use_host_me) {
        g_fg_me_prev_valid = 1; g_fg_me_prev_slot = me_cur_slot; g_fg_me_prev_ticket = ticket; g_fg_me_m2_valid = use_me_mot;
        if (use_me_mot) atomic_fetch_add_explicit(&g_fg_me_runs, 1, memory_order_relaxed);
        if (use_ml || use_mpp) atomic_fetch_add_explicit(&g_fg_ml_runs, 1, memory_order_relaxed);
        if (use_mpp) atomic_fetch_add_explicit(&g_fg_mpp_runs, 1, memory_order_relaxed);
    }
    os_unfair_lock_lock(&g_fg_lk); s->busy = 0; os_unfair_lock_unlock(&g_fg_lk);   // early_cb committed: capture slot can now be safely reused after early_cb on g_q4
    fg_shot_write(ai, seq, shots);

    // Headless / no-drawable or GPU-lost guard: never touch dr; early_cb still drains cleanly via g_fg_early_fence/done
    if (!dr || !dr.texture || gpu_gone()) {
        if (gpu_gone()) gpu_gone_skip();
        fg_undo(&g_fg_gate);
        return 0;
    }
    id<MTL4CommandBuffer> pres_cb = g_fg_pres_cb[ai];
    [pres_cb beginCommandBufferWithAllocator:g_fg_pres_alloc[ai]];
    id<MTLTexture> pres_src = want_fg_win ? g_fg_win : g_fg_out;
    id<MTLTexture> ah_gain = nil;
    uint64_t ah_seq = 0;
    g_present_reuse_gain = 1;
    int fg_pfx_crop[4] = {0, 0, (int)g_fg_out.width, (int)g_fg_out.height};
    const int *fg_pres_crop = (scale_in && !want_fg_win && want_pfx) ? fg_pfx_crop : it->crop;
    int kind = ((partial || scale_in) && !want_fg_win && !want_pfx)
        ? fg_present_direct_crop_hud_m4_ex(pres_cb, src, g_fg_out, dr.texture, r, g_fg_uv[ai], ai,
                                           use_ui_present_hud ? scene_col : nil,
                                           use_ui_present_hud ? g_fg_ds_uv[ai] : nil, &ah_gain)
        : present_encode_m4_ex(pres_cb, pres_src, dr.texture, fg_pres_crop, g_fg_uv[ai], &g_fx_present, &g_aa_present, &ah_gain, &ah_seq, nil, nil, NULL);
    int fg_pfx_ran = t_postfx_ran_last;
    g_present_reuse_gain = 0;
    [pres_cb endCommandBuffer];
#ifdef NX_AUTOHDR_OFFSCREEN_GUARD
    int ah_reuse_tracked = (ah_gain != nil && !ah_seq);
    if (ah_reuse_tracked) autohdr_neural_offscreen_begin();
#endif
    if (!kind || gpu_gone()) {
        if (ah_seq) autohdr_neural_note_done(ah_seq);
#ifdef NX_AUTOHDR_OFFSCREEN_GUARD
        if (ah_reuse_tracked) autohdr_neural_offscreen_end();
#endif
        if (gpu_gone()) gpu_gone_skip();
        fg_undo(&g_fg_gate);
        return 0;
    }
    MTL4CommitOptions *pres_op = [MTL4CommitOptions new];
    id<MTLTexture> keep_pres_src = pres_src, keep_gain = ah_gain;
    id<MTLTexture> keep_hud_win = use_ui_present_hud ? src : nil, keep_hud_scene = use_ui_present_hud ? scene_col : nil;
    id<MTLBuffer> keep_uv = g_fg_uv[ai], keep_hud_uv = use_ui_present_hud ? g_fg_ds_uv[ai] : nil;
    int track_120_budget = (g_link_mode == 2 && !vrr_mid);
    [pres_op addFeedbackHandler:^(id<MTL4CommitFeedback> f) {
        fb_in("generated frame");
        (void)keep_pres_src; (void)keep_gain; (void)keep_uv; (void)keep_hud_win; (void)keep_hud_scene; (void)keep_hud_uv;
        if (ah_seq) autohdr_neural_note_done(ah_seq);
#ifdef NX_AUTOHDR_OFFSCREEN_GUARD
        if (ah_reuse_tracked) autohdr_neural_offscreen_end();
#endif
        gpu_busy_note(f.GPUStartTime, f.GPUEndTime);   // Vitals' GPU busy counts the generated frames' work too
        if (f.error) { MLOG("[RED] frame generation: generated frame command buffer error: %s", f.error.description.UTF8String); gpu_lost_check(f.error, "generated frame"); }
        pthread_mutex_lock(&g_pq_mu); if (seq > g_fg_done[ai]) g_fg_done[ai] = seq; g_pq_inflight--;
        double pms = (f.GPUEndTime - f.GPUStartTime) * 1e3;
        double ems = (g_fg_early_ms_seq[ai] == seq) ? g_fg_early_ms[ai] : 0.0;
        double ms = (pms > 0 && pms < 1000) ? (pms + ems) : ems;
        if (ms > 0 && ms < 1000) {
            g_fg_gpu[g_fg_gpu_n++ % 600] = ms;
            if (track_120_budget) fg_120_budget_note_locked(ms, now_ns());
        }
        fg_paced(target_ts, f.GPUEndTime, 1);
        pthread_cond_broadcast(&g_pq_cv); pthread_mutex_unlock(&g_pq_mu);
        fb_out();
    }];
    pthread_mutex_lock(&g_pq_mu); g_pq_inflight++;
    if (kind & PRESENT_AA) { g_fg_aa_ai = ai; g_fg_aa_seq = seq; }   // present_fx_idle keeps them until this command buffer has completed (fg_effect_busy)
    if ((kind & ~PRESENT_AA) == PRESENT_METALFX) { g_fg_fx_ai = ai; g_fg_fx_seq = seq; }
    if (fg_pfx_ran) { g_fg_pfx_ai = ai; g_fg_pfx_seq = seq; }
    pthread_mutex_unlock(&g_pq_mu);
    if (gpu_gone()) {   // nothing more is sent to a GPU taken as lost; roll back inflight without touching dr
        if (ah_seq) autohdr_neural_note_done(ah_seq);
#ifdef NX_AUTOHDR_OFFSCREEN_GUARD
        if (ah_reuse_tracked) autohdr_neural_offscreen_end();
#endif
        gpu_gone_skip();
        pthread_mutex_lock(&g_pq_mu); g_pq_inflight--; pthread_cond_broadcast(&g_pq_cv); pthread_mutex_unlock(&g_pq_mu);
        fg_undo(&g_fg_gate); return 0;
    }
    id<MTL4CommandBuffer> pres_bufs[] = {pres_cb};
    [g_q4 waitForDrawable:dr];
    [g_q4 commit:pres_bufs count:1 options:pres_op];
    g_fg_fence[ai] = seq;
    [g_q4 signalDrawable:dr];
    [dr addPresentedHandler:^(id<MTLDrawable> d) { fg_shown(d.presentedTime, 1); }];
    [dr present];   // on the tick's own target time (the display link's drawable); no presented-time record: g_pres follows the real frames
    static int said; if (!said++) MLOG("frame generation: first generated frame shown (frame %llu, ticket %llu)", (unsigned long long)it->frame, (unsigned long long)ticket);
    return 1;
}
// The frame present_enqueue queues: the newest capture since the last present (this frame's upscale), 0 when none came (present_enqueue's thread)
static uint64_t fg_frame_capture(void) { uint64_t v = atomic_load(&g_fg_cap_v); if (v == atomic_load(&g_fg_cap_used)) return 0; atomic_store(&g_fg_cap_used, v); return v; }
static pq_item g_fg_pend_it;
static int g_fg_pend_link_mode;
// A real frame shown after its generated frame reaches the screen one tick after the tick that took it. The per-ticket records follow it: the link's (g_link_ring: its target is
// the tick that shows F, so @pres_at_ms - @link_target_ms stays how late the system showed it), and this shift (under g_pq_mu, read 8 presents later as g_pres is), which
// hle_nvn.c takes out of the real frames' on-screen intervals (pres_shifted_ms: the frame step's screen verdict, the dropped frames, Vitals' gap, @presented_ms). Without it each
// switch between generated and real frames read as a late frame (three ticks) and a short one (one tick), though a picture was on screen at every tick
typedef struct { uint64_t n; double s; } fg_shift_ent;
static fg_shift_ent g_fg_shift[PRING];
static void fg_shift_note_sec(uint64_t ticket, double sec) { g_fg_shift[ticket % PRING] = (fg_shift_ent){ticket, sec}; }
static void fg_shift_note_mode(uint64_t ticket, int link_mode) { fg_shift_note_sec(ticket, fg_tick_shift_sec(link_mode)); }   // one tick of the active display link (1/60 s or 1/120 s)
static void fg_shift_note(uint64_t ticket) { fg_shift_note_mode(ticket, g_link_mode); }
double mtl_presented_shift(uint64_t n) { if (!fg_on()) return 0; fg_shift_ent e = g_fg_shift[n % PRING]; return e.n == n ? e.s : 0; }   // seconds; 0 for a frame shown on its own tick
// The display link's tick, under g_pq_mu with a real frame pending behind the generated frame the tick before showed: shows it on this tick (dr, at target_ts; cb the callback's
// time), before the hold and before a newer frame, and unlocks g_pq_mu. Returns 0 (still locked) when the link is not the one that showed the generated frame (stopped or rescued:
// the present thread takes the pending frame first, present_main)
static int fg_take_pending(id<CAMetalDrawable> dr, double target_ts, double cb) {
    if (!g_dm_present_link || g_rescue_mode) return 0;
    if (g_fg_multi_next < g_fg_multi_total && g_fg_seq.has) {
        int slot = g_fg_multi_next++;
        id<MTLTexture> msrc = g_fg_multi_src;
        int mpart = g_fg_multi_partial, mscale = g_fg_multi_scale_in;
        NSUInteger mr[4]; memcpy(mr, g_fg_multi_r, sizeof mr);
        int mcrop[4]; memcpy(mcrop, g_fg_multi_crop, sizeof mcrop);
        pthread_mutex_unlock(&g_pq_mu);
        @autoreleasepool { fg_present_zfg_cached_slot(slot, msrc, mpart, mscale, mr, mcrop, dr, target_ts); }
        return 1;
    }
    int shift_ticks = g_fg_multi_total > 1 ? g_fg_multi_total : 1;
    fg_clear_multi_pending_locked();
    if (fg_tick(&g_fg_seq, 0, 0, 0) != FG_A_PENDING) return 0;
    pq_item it = g_fg_pend_it; g_fg_pend_it.src = NULL; uint64_t ticket = g_fg_seq.ticket; int lm = g_fg_pend_link_mode ? g_fg_pend_link_mode : g_link_mode; g_fg_pend_link_mode = 0; g_link_it_tin = it.t_in;   // this copy owns its texture now
    link_ent *le = &g_link_ring[ticket % PRING]; if (le->n == ticket) { le->target = target_ts; le->lead_ms = (target_ts - cb) * 1e3; }   // ticks and gap stay the take tick's
    fg_shift_note_sec(ticket, (double)shift_ticks * fg_tick_shift_sec(lm));
    pthread_mutex_unlock(&g_pq_mu);
    int submitted; @autoreleasepool { submitted = pq_present(&it, ticket, dr, target_ts); }
    if (rep_on()) rep_note(&it, ticket, submitted);   // the present repeat shows this real frame again on the ticks after it that take no frame (a hitch, a clock kick's hold)
    if (!submitted) { pthread_mutex_lock(&g_pq_mu); if (ticket > g_pq_done) g_pq_done = ticket; pthread_cond_broadcast(&g_pq_cv); dm_vihist_publish(&g_pq_done); pthread_mutex_unlock(&g_pq_mu); }
    return 1;
}
// Under g_pq_mu: a pending real frame that will not be shown (a suspend, a discard, a stall): counted as dropped, its texture unpinned. Returns its ticket (0: none)
static uint64_t fg_drop_pending_locked(void) {
    fg_clear_multi_pending_locked();
    uint64_t t = fg_flush(&g_fg_seq);
    g_fg_pend_link_mode = 0;
    if (t) { g_pres[t % PRING] = (pres_ent){t, -1}; pq_release(&g_fg_pend_it); g_link_dropped++; if (g_pq_done < t) g_pq_done = t; atomic_store(&g_fg_prev_ticket, 0); pthread_cond_broadcast(&g_pq_cv); dm_vihist_publish(&g_pq_done); }
    return t;
}
