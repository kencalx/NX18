// Frame generation (DM_FRAMEGEN, X2.0 item C6; off by default): the decision whether a game frame gets a generated frame before it, and the display-link tick
// sequencer that shows it (pure functions, shared by Mac / iOS; unit test tests/t_framegen.c). nvn_mtl.m ("Frame generation") does the Metal side.
// A game at a 30 fps cap on the 60 Hz link takes a frame on tick T and holds it through T+1 (g_link_hold_until). With frame generation the frame taken at T is preceded by
// G(n-1, n), MetalFX's midpoint between the previous real frame and this one, shown at T; the real frame F(n) is shown at T+1, the tick that held before. The game's own
// cadence is unchanged (it still waits two ticks per acquire) and F reaches the screen one tick (16.7 ms) later. Every per-ticket record (g_pres, g_pq_done, the present
// allocators, the link's tick record) follows F only. Where generation starts or stops that tick shifts the real frames' on-screen intervals (three ticks, then one), so the
// shift is recorded per ticket (mtl_presented_shift) and taken out where hle_nvn.c judges them: the frame step and the dropped frames still see two-tick intervals.
// fg_decide is asked once per frame the link takes. It turns generation off, with a reason the status line counts, whenever a midpoint would be wrong or unwanted: the switch off,
// no MetalFX interpolator, a movie (Ocarina of Time's opening is native 60 fps; its frames have no upscale), the host's in-game menu, a period other than two ticks (a game
// already at 60 has nothing to add; at three or more a midpoint paces unevenly), a link other than the 60 Hz one or its rescue, heat, Low Power Mode or a rung of the heat
// ladder (generation doubles the present work exactly when a phone is hot), the Battery Saver preset (the player chose battery over smoothness), a screenshot, no upscale event in this frame or no history of the last one, a change of sizes or formats, missing depth or motion.
// The first frame generated after any of those resets the interpolator's history (reset_history), as do a reset the game's upscaler asked for and the end of a movie.
#pragma once
#include <math.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

enum {   // why a frame is shown without a generated frame before it (FG_GEN: it gets one)
    FG_GEN, FG_OFF, FG_UNSUPPORTED, FG_MAKING, FG_MOVIE, FG_MENU, FG_PERIOD, FG_LINK, FG_THERMAL, FG_BATTERY, FG_SHOT, FG_FPS, FG_NO_SNAP, FG_NO_UPSCALE,
    FG_NO_HISTORY, FG_KEY, FG_NO_DEPTH, FG_NO_MOTION, FG_CROP, FG_STALE, FG_ENCODE, FG_WHY_N
};
static const char *const fg_why_name[FG_WHY_N] = {"generated", "off", "unsupported", "interpolator not made yet", "movie", "in-game menu", "period not 2 ticks", "link not 60 Hz",
    "heat or Low Power Mode", "Battery Saver", "screenshot", "no 30 fps cap", "no present snapshot", "no upscale", "no history", "sizes or formats changed", "no depth", "no motion", "crop out of bounds",
    "capture overwritten", "encode failed"};

typedef struct {
    int enabled;        // DM_FRAMEGEN on
    int supported;      // +[MTLFXFrameInterpolatorDescriptor supportsMetal4FX:]
    int ready;          // an interpolator exists for this frame's key (0: being made, or MetalFX made none: failed)
    int failed;         // MetalFX made no interpolator for this key
    int movie;          // a video's pictures are handed out (hle_movie.c dm_movie_playing: the movie library or an nn::codec decoder)
    int menu;           // the front end's menu is open (dm_front_menu_now; mtl_framegen_hold in the tests)
    int period;         // ticks this frame stays on screen
    int link_mode;      // 1 = the 60 Hz link; 0 = no link, 2 = 120 Hz, 3 = 30 Hz
    int rescue;         // the link is rescued (the present thread takes drawables itself)
    int thermal;        // thermal state serious or critical, or Low Power Mode (until both have been gone 30 s), or a rung of the heat ladder
    int battery;        // the Battery Saver preset (DM_PRESET=battery)
    int shot;           // a screenshot or capture takes this frame
    int fps30;          // the 30 fps cap is in force (the scope so far: a midpoint between two-tick frames)
    int snap;           // the frame lives in a present snapshot slot until its own tick
    int upscale;        // this frame carries an upscale event (a capture of depth and motion)
    int history;        // the previous real frame's colour is in the history, from the frame right before, with the same key
    int key_changed;    // the capture's sizes or formats differ from the previous capture's
    int depth, motion;  // the capture holds depth / motion (motion may be zero motion when allowed)
    int crop_full;      // the window crop is valid (a crop that is part of the window texture is copied out for the interpolator)
    int stale;          // the capture's ring slot was taken by a later frame before this one's tick
    int reset;          // the game's upscaler asked for a history reset (DLSS reset, a new scaler)
    int fps60;          // the 60 fps cap with DM_FRAMEGEN_120=1 (60 -> 120 Hz on a 120 Hz link)
    int mult4x;         // ZeroFG 4x Multi C.O.M.B.O. (30 -> 120 Hz on a 120 Hz link: period 4 ticks, 3 generated frames per real pair)
} fg_in;
typedef struct { int gen, why, reset_history; } fg_out;
typedef struct {
    int off;            // the last decision was not FG_GEN (the next generated frame resets the history)
    int movie_was;      // a movie was playing at the last decision
    uint64_t gen, real, why[FG_WHY_N];
} fg_gate;

static inline int fg_why(const fg_in *in) {
    if (!in->enabled) return FG_OFF;
    if (!in->supported) return FG_UNSUPPORTED;
    if (in->movie) return FG_MOVIE;
    if (in->menu) return FG_MENU;
    if (in->shot) return FG_SHOT;
    if (in->thermal) return FG_THERMAL;
    if (in->battery) return FG_BATTERY;
    if (!in->fps30 && !in->fps60) return FG_FPS;
    int want_link = (in->mult4x || (in->fps60 && !in->fps30)) ? 2 : 1;
    if (in->link_mode != want_link || in->rescue) return FG_LINK;
    int want_period = in->mult4x ? 4 : 2;
    if (in->period != want_period) return FG_PERIOD;
    if (!in->snap) return FG_NO_SNAP;
    if (!in->upscale) return FG_NO_UPSCALE;
    if (in->stale) return FG_STALE;
    if (in->key_changed) return FG_KEY;
    if (!in->depth) return FG_NO_DEPTH;
    if (!in->motion) return FG_NO_MOTION;
    if (!in->crop_full) return FG_CROP;
    if (in->failed) return FG_UNSUPPORTED;
    if (!in->ready) return FG_MAKING;
    if (!in->history) return FG_NO_HISTORY;
    return FG_GEN;
}
static inline fg_out fg_decide(fg_gate *g, const fg_in *in) {
    fg_out o = {0, fg_why(in), 0};
    int movie_ended = g->movie_was && !in->movie; g->movie_was = in->movie;
    o.gen = o.why == FG_GEN;
    if (o.gen) { o.reset_history = g->off || in->reset || movie_ended; g->off = 0; g->gen++; }
    else { g->off = 1; g->real++; }
    g->why[o.why]++;
    return o;
}
// A generated frame that could not be encoded after fg_decide said FG_GEN (no drawable work, a failed encode): counted as real, and the next one resets the history
static inline void fg_undo(fg_gate *g) { g->gen--; g->real++; g->why[FG_GEN]--; g->why[FG_ENCODE]++; g->off = 1; }

// The tick sequencer. One call per display-link tick that counts (a tick of the link's own rate). pending: a real frame whose generated frame was shown on the tick before.
// A pending real frame beats both the hold and a newly queued frame, so it is never dropped for a generated one, and a missed tick (a link stall) just shows it on the next.
enum { FG_A_EMPTY, FG_A_HELD, FG_A_PENDING, FG_A_REAL, FG_A_GEN };
typedef struct { uint64_t ticket; int has; } fg_seq;
// queued: a frame waits in the present queue; held: the previous real frame's hold has not run out; gen: fg_decide's answer for the frame this tick would take
static inline int fg_tick(fg_seq *s, int queued, int held, int gen) {
    if (s->has) { s->has = 0; return FG_A_PENDING; }
    if (!queued) return FG_A_EMPTY;
    if (held) return FG_A_HELD;
    return gen ? FG_A_GEN : FG_A_REAL;
}
static inline void fg_pend(fg_seq *s, uint64_t ticket) { s->ticket = ticket; s->has = 1; }   // after FG_A_GEN presented the generated frame of ticket
// Suspend, a discard or a rescue: the pending real frame is not shown; returns its ticket (0 = none) for the caller's accounting
static inline uint64_t fg_flush(fg_seq *s) { uint64_t t = s->has ? s->ticket : 0; s->has = 0; return t; }

// One display-link tick shift in seconds for the generated-frame pair (1/120 s on the 120 Hz link, 1/60 s on the 60 Hz link)
static inline double fg_tick_shift_sec(int link_mode) { return link_mode == 2 ? (1.0 / 120.0) : (1.0 / 60.0); }

// Scale DLSS motion vectors into the interpolator's input pixel space (iw x ih).
// When mv_low_res is 0 (full-resolution output motion vectors at ow x oh, resampled down to iw x ih), scale by (iw/ow, ih/oh).
static inline void fg_dlss_mv_scale(float mvx, float mvy, uint64_t iw, uint64_t ih, uint64_t ow, uint64_t oh, int mv_low_res, float *out_x, float *out_y) {
    float sx = mvx, sy = mvy;
    if (!mv_low_res && iw > 0 && ih > 0 && ow > 0 && oh > 0) {
        sx = mvx * ((float)iw / (float)ow);
        sy = mvy * ((float)ih / (float)oh);
    }
    if (out_x) *out_x = sx;
    if (out_y) *out_y = sy;
}

// Parse DM_FRAMEGEN_VEL_SCALE ("sx,sy" or single "s"). Returns 0 when unset/empty, 1 when valid, -1 when malformed (falling back to 1.0f, 1.0f).
static inline int fg_vel_scale_parse(const char *env, float *sx, float *sy) {
    float x = 1.0f, y = 1.0f;
    int rc = 0;
    if (env && *env) {
        char *e1 = NULL;
        float a = strtof(env, &e1);
        if (e1 == env || !isfinite(a)) {
            rc = -1;
        } else {
            while (*e1 == ' ' || *e1 == '\t') e1++;
            if (*e1 == '\0') {
                x = a; y = a; rc = 1;
            } else if (*e1 == ',') {
                const char *p2 = e1 + 1;
                char *e2 = NULL;
                float b = strtof(p2, &e2);
                if (e2 == p2 || !isfinite(b)) {
                    rc = -1;
                } else {
                    while (*e2 == ' ' || *e2 == '\t') e2++;
                    if (*e2 == '\0') { x = a; y = b; rc = 1; }
                    else rc = -1;
                }
            } else {
                rc = -1;
            }
        }
    }
    if (sx) *sx = x;
    if (sy) *sy = y;
    return rc;
}

// Whether a texture of dimensions (tw, th) covers the content rect (x, y, w, h) with aspect ratio matching (x+w)/(y+h) within 10%.
static inline int fg_rect_aspect_match(uint64_t tw, uint64_t th, uint64_t x, uint64_t y, uint64_t w, uint64_t h) {
    if (!tw || !th || !w || !h) return 0;
    if (tw < x + w || th < y + h) return 0;
    double ra = (double)tw / (double)th, rr = (double)(x + w) / (double)(y + h);
    return fabs(ra / rr - 1.0) <= 0.1;
}

// Power/thermal step-aside decision (default vs Eco-60 low-power mode DM_FRAMEGEN_ECO=1).
// eco == 0: exact default behaviour (player off -> FG_OFF; any rung, hot/LPM calm, serious/critical heat or LPM -> FG_THERMAL; Battery Saver -> FG_BATTERY).
// eco == 1: keeps 30->60 active in Battery Saver, Low Power Mode (while th < 2), and mild warmth (th <= 1, rung < 4); steps aside at serious/critical heat, serious calm, or heat ladder R4 (rung >= 4).
static inline int fg_eco_power_why(int player_off, int eco, int th, int lp, int rung, int hot_calm, int battery) {
    if (player_off) return FG_OFF;
    if (!eco) {
        if (rung > 0 || hot_calm || th >= 2 || lp) return FG_THERMAL;
        if (battery) return FG_BATTERY;
        return 0;
    }
    if (th >= 2 || hot_calm || rung >= 4) return FG_THERMAL;
    return 0;
}

// Switch 1 / non-upscaler present-time depth candidate (tracked per depth attachment across render passes).
typedef struct {
    uint64_t frame;
    uint32_t draws;
    uint64_t tw, th;
    uint64_t rx, ry, rw, rh;
} fg_depth_cand;

// Select the scene depth candidate for fg_capture_present:
// - Not stale: cur_frame <= c.frame + 1 (or c.frame >= cur_frame).
// - Effective active rect (ex, ey, ew, eh) = (c.rw && c.rh) ? clamped (c.rx, c.ry, c.rw, c.rh) : (0, 0, c.tw, c.th).
// - Size >= 320x180 and aspect ratio matches pw/ph within 10% (fabs(da - pa) <= pa * 0.1).
// - Among eligible candidates from the newest eligible frame, picks the highest draw count (tie-breaking to newest slot index).
// Returns the winning index in [0, n) or -1 if none qualify; writes (ex, ey, ew, eh) to out_rect[4] when non-NULL.
static inline int fg_pick_present_depth(const fg_depth_cand *cands, int n, uint64_t cur_frame, uint64_t pw, uint64_t ph, uint64_t *out_rect) {
    if (!cands || n <= 0 || !pw || !ph) return -1;
    int best = -1;
    uint64_t best_frame = 0;
    uint32_t best_draws = 0;
    uint64_t best_rect[4] = {0, 0, 0, 0};
    double pa = (double)pw / (double)ph;
    for (int i = 0; i < n; i++) {
        const fg_depth_cand *c = &cands[i];
        if (!c->tw || !c->th) continue;
        if (cur_frame > c->frame && cur_frame - c->frame > 1) continue;
        uint64_t ex = 0, ey = 0, ew = c->tw, eh = c->th;
        if (c->rw && c->rh && c->rx < c->tw && c->ry < c->th) {
            ex = c->rx; ey = c->ry;
            ew = (c->rx + c->rw <= c->tw) ? c->rw : (c->tw - c->rx);
            eh = (c->ry + c->rh <= c->th) ? c->rh : (c->th - c->ry);
        }
        if (ew < 320 || eh < 180) continue;
        double da = (double)ew / (double)eh;
        if (fabs(da - pa) > pa * 0.1) continue;
        if (best < 0 || c->frame > best_frame ||
            (c->frame == best_frame && c->draws >= best_draws)) {
            best = i;
            best_frame = c->frame;
            best_draws = c->draws;
            best_rect[0] = ex; best_rect[1] = ey;
            best_rect[2] = ew; best_rect[3] = eh;
        }
    }
    if (best >= 0 && out_rect) {
        out_rect[0] = best_rect[0]; out_rect[1] = best_rect[1];
        out_rect[2] = best_rect[2]; out_rect[3] = best_rect[3];
    }
    return best;
}

// Whether 60 -> 120 Hz ProMotion frame generation is allowed by env switches and fixed-rate game policy.
// Actual 120 Hz link promotion in link_sync() additionally requires nvn_game_present_itv() <= 1 and mtl_fps_target() == 60.
static inline int fg_120_allowed(const char *env_120, const char *env_mode, int fixed_rate) {
    if (env_120 && *env_120) return !strcmp(env_120, "1");
    if (env_mode && !strcmp(env_mode, "120")) return 1;
    if (env_mode && (!strcmp(env_mode, "eco") || !strcmp(env_mode, "60"))) return 0;
    return fixed_rate ? 1 : 0;
}

// Parse DM_FRAMEGEN_HOST_MOTION: returns 1 when unset/empty/"1"/"on"/"auto", 0 when "0"/"off", -1 when malformed.
static inline int fg_host_motion_parse(const char *env) {
    if (!env || !*env || !strcmp(env, "1") || !strcmp(env, "on") || !strcmp(env, "auto")) return 1;
    if (!strcmp(env, "0") || !strcmp(env, "off")) return 0;
    return -1;
}

// Compute 3-level luma pyramid dimensions for the host Metal 4 GPU motion estimator:
// L0: aspect-preserving, capped at <= 480x270, minimum 32x18, even dimensions.
// L1: max(16, (L0+1)/2), L2: max(8, (L1+1)/2).
static inline void fg_me_pyramid_dims(uint64_t cw, uint64_t ch, uint64_t out_w[3], uint64_t out_h[3]) {
    if (!cw || !ch) {
        if (out_w) { out_w[0] = 32; out_w[1] = 16; out_w[2] = 8; }
        if (out_h) { out_h[0] = 18; out_h[1] = 16; out_h[2] = 8; }
        return;
    }
    double s = 1.0;
    if (cw > 480) { double sx = 480.0 / (double)cw; if (sx < s) s = sx; }
    if (ch > 270) { double sy = 270.0 / (double)ch; if (sy < s) s = sy; }
    uint64_t w0 = (uint64_t)llround((double)cw * s) & ~1ull;
    uint64_t h0 = (uint64_t)llround((double)ch * s) & ~1ull;
    if (w0 < 32) w0 = 32;
    if (h0 < 18) h0 = 18;
    if (w0 > 480) w0 = 480;
    if (h0 > 270) h0 = 270;
    uint64_t w1 = (w0 + 1) / 2, h1 = (h0 + 1) / 2;
    if (w1 < 16) w1 = 16;
    if (h1 < 16) h1 = 16;
    uint64_t w2 = (w1 + 1) / 2, h2 = (h1 + 1) / 2;
    if (w2 < 8) w2 = 8;
    if (h2 < 8) h2 = 8;
    if (out_w) { out_w[0] = w0; out_w[1] = w1; out_w[2] = w2; }
    if (out_h) { out_h[0] = h0; out_h[1] = h1; out_h[2] = h2; }
}
