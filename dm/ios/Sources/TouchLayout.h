// The touch controls' layout as data (the touch layout editor, docs/settings.md "Edit layout"): the default layout table DmGamepad.m places its controls by, the player's
// own layout over it (moved, resized, hidden controls and combo buttons, one per touch layout kind: 2D, 3D, Tap), and the combo buttons' presses (Hold, Toggle, Turbo).
// Pure C on Core Graphics' types: DmGamepad.m, the editor (TouchLayoutEditor.swift, through the bridging header) and the unit test (dm/ios/tests/touch_layout_check.c) share it.
//
// Positions: a control's default place is measured from an edge of one of two rectangles of the pad view, in units u (1 = 430 points tall, an iPhone Pro Max in landscape, times
// Touch control size): the safe area (the top row) or the corner rectangle (the safe area's side insets halved, the screen's bottom: the bottom-corner controls). A control the
// player placed is at a fraction of the safe area instead (0 left or top, 1 right or bottom: its centre), so a layout keeps its shape on another iPhone of the same kind; the iPad
// has layouts of its own. Sizes: a factor of the default (TL_SCALE_MIN to TL_SCALE_MAX). The custom layout applies to the full-screen (overlay) layout only: an iPhone Duo's split
// (portrait or tabletop, DmLayout.separated) keeps the defaults. The menu button is no item: it stays at the top centre, never moved or hidden.
#pragma once
#include <CoreGraphics/CoreGraphics.h>
#include <math.h>
#include <stdint.h>
#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

// The controls the player can move, resize and hide, in the file's order (TouchLayout.swift NX18TouchLayout.items has the same names)
enum { TL_ZL = 0, TL_L, TL_ZR, TL_R, TL_MINUS, TL_PLUS, TL_L3, TL_R3, TL_ABXY, TL_DPAD, TL_LSTICK, TL_N, TL_MENU = TL_N };
enum { TL_COMBOS = 8 };                    // combo buttons a layout holds at most
enum { TL_SAFE = 0, TL_CORNER = 1 };       // the rectangle a default place is measured in
enum { TL_LEFT = 0, TL_RIGHT = 1, TL_MID = 2 };   // dx from the left edge, the right edge (mirrored), or the midline
enum { TL_TOP = 0, TL_BOTTOM = 1 };        // dy from the top or the bottom
#define TL_SCALE_MIN 0.5
#define TL_SCALE_MAX 1.6

// One control's default: name (the file's), VoiceOver's name, where it is measured from, its centre's distances (u), its half width and half height (u: its drawing's extent,
// which the editor frames). These are the numbers DmGamepad.m always had (K_ZL_X = 44 and the rest); a player who never edits sees no change
typedef struct { const char *name, *label; uint8_t rect, hside, vside; CGFloat dx, dy, hw, hh; } tl_default;
static const tl_default tl_defaults[TL_N + 1] = {
    [TL_ZL]     = {"zl", "ZL", TL_SAFE, TL_LEFT, TL_TOP, 44, 40, 26, 26},          // ZL / ZR: centre from the outer edge and the top, radius (a teardrop, tip to the corner)
    [TL_L]      = {"l", "L", TL_SAFE, TL_LEFT, TL_TOP, 44, 108, 24, 24},           // L / R: the same column
    [TL_ZR]     = {"zr", "ZR", TL_SAFE, TL_RIGHT, TL_TOP, 44, 40, 26, 26},
    [TL_R]      = {"r", "R", TL_SAFE, TL_RIGHT, TL_TOP, 44, 108, 24, 24},
    [TL_MINUS]  = {"minus", "Minus", TL_SAFE, TL_MID, TL_TOP, -52, 22, 25, 14},    // − / +: centre from the midline and the top, half the pill's 50 x 28
    [TL_PLUS]   = {"plus", "Plus", TL_SAFE, TL_MID, TL_TOP, 52, 22, 25, 14},
    [TL_L3]     = {"l3", "L3", TL_SAFE, TL_LEFT, TL_TOP, 102, 40, 17, 17},         // L3 / R3: level with ZL / ZR, inward of them (the 3D layout only)
    [TL_R3]     = {"r3", "R3", TL_SAFE, TL_RIGHT, TL_TOP, 102, 40, 17, 17},
    [TL_ABXY]   = {"abxy", "A B X Y buttons", TL_CORNER, TL_RIGHT, TL_BOTTOM, 81, 82, 77, 77},   // the diamond: key distance 50 + key radius 27
    [TL_DPAD]   = {"dpad", "D-pad", TL_CORNER, TL_LEFT, TL_BOTTOM, 231, 64, 48, 48},  // inward of and below the left stick (the 3D layout only); arm outer edge
    [TL_LSTICK] = {"lstick", "Left stick", TL_CORNER, TL_LEFT, TL_BOTTOM, 81, 82, 77, 77},  // the ring
    [TL_MENU]   = {"menu", "Menu", TL_SAFE, TL_MID, TL_TOP, 0, 22, 15, 15},        // fixed: level with − / +
};
static inline tl_default tl_default_at(int item) { return tl_defaults[item >= 0 && item <= TL_N ? item : TL_MENU]; }   // for Swift, which reads a C array as a tuple
#define TL_COMBO_HW 37   // a combo button: 74 x 46 u, a rounded rectangle
#define TL_COMBO_HH 23
#define TL_CORNER_IN 0.5   // how far the bottom-corner controls reach into the side safe-area inset (DmGamepad.m K_CORNER_IN)

// The 3D layout's controls (DmGamepad.m fullOnly): the editor shows them only for 3D, as the game does
static inline bool tl_full_only(int item) { return item == TL_L3 || item == TL_R3 || item == TL_DPAD; }

// The pad view's two rectangles and its unit, for the overlay layout
typedef struct { CGRect safe, corner; CGFloat u; } tl_geo;
// bounds and its safe-area insets (top, left, bottom, right) and Touch control size, as DmGamepad.m computes them when the controls take the whole view
static inline tl_geo tl_geo_make(CGRect b, CGFloat top, CGFloat left, CGFloat bottom, CGFloat right, CGFloat touchSize) {
    tl_geo g;
    g.safe = CGRectMake(b.origin.x + left, b.origin.y + top, b.size.width - left - right, b.size.height - top - bottom);
    g.corner = CGRectMake(b.origin.x + left * TL_CORNER_IN, b.origin.y + top, b.size.width - (left + right) * TL_CORNER_IN, b.size.height - top - bottom);
    g.u = fmin(b.size.height / 430.0, 1.3) * touchSize;
    return g;
}
static inline CGPoint tl_default_center(int item, tl_geo g) {
    const tl_default *d = &tl_defaults[item];
    CGRect s = d->rect == TL_CORNER ? g.corner : g.safe;
    CGFloat x = d->hside == TL_LEFT ? CGRectGetMinX(s) + d->dx * g.u : d->hside == TL_RIGHT ? CGRectGetMaxX(s) - d->dx * g.u : CGRectGetMidX(s) + d->dx * g.u;
    CGFloat y = d->vside == TL_TOP ? CGRectGetMinY(s) + d->dy * g.u : CGRectGetMaxY(s) - d->dy * g.u;
    return CGPointMake(x, y);
}

// ---- The player's layout ----
typedef struct { uint8_t placed, hidden; float x, y, scale; } tl_item;   // placed: at (x, y), fractions of the safe area; scale 0: 1
enum { TL_HOLD = 0, TL_TOGGLE = 1, TL_TURBO = 2 };
enum { TL_SLOW = 0, TL_NORMAL = 1, TL_FAST = 2 };
typedef struct { uint32_t buttons; uint8_t mode, speed; float x, y, scale; } tl_combo;   // buttons: dm_input.h's DM_BTN_* bits (A = bit 0 ... Down = bit 15)
typedef struct { tl_item item[TL_N]; tl_combo combo[TL_COMBOS]; int ncombo; } tl_layout;   // all zero: the defaults, no combo

static inline CGFloat tl_clamp(CGFloat v, CGFloat lo, CGFloat hi) { return v < lo ? lo : v > hi ? hi : v; }
static inline CGFloat tl_scale_of(float s) { return s > 0 ? tl_clamp(s, TL_SCALE_MIN, TL_SCALE_MAX) : 1; }
static inline CGFloat tl_item_scale(const tl_layout *l, int item) { return l ? tl_scale_of(l->item[item].scale) : 1; }
static inline bool tl_item_hidden(const tl_layout *l, int item) { return l && l->item[item].hidden; }
// A fraction of the safe area as a point, and back (kept inside it: a control's centre never leaves the safe area)
static inline CGPoint tl_point(CGRect safe, CGFloat x, CGFloat y) {
    return CGPointMake(CGRectGetMinX(safe) + tl_clamp(x, 0, 1) * safe.size.width, CGRectGetMinY(safe) + tl_clamp(y, 0, 1) * safe.size.height);
}
static inline CGPoint tl_fraction(CGRect safe, CGPoint p) {
    if (safe.size.width <= 0 || safe.size.height <= 0) return CGPointMake(0.5, 0.5);
    return CGPointMake(tl_clamp((p.x - CGRectGetMinX(safe)) / safe.size.width, 0, 1), tl_clamp((p.y - CGRectGetMinY(safe)) / safe.size.height, 0, 1));
}
// Where a control is: the player's place, else its default
static inline CGPoint tl_center(const tl_layout *l, int item, tl_geo g) {
    if (l && item < TL_N && l->item[item].placed) return tl_point(g.safe, l->item[item].x, l->item[item].y);
    return tl_default_center(item, g);
}
static inline CGRect tl_item_rect(const tl_layout *l, int item, tl_geo g) {   // its drawing's extent
    CGPoint c = tl_center(l, item, g); CGFloat s = item < TL_N ? tl_item_scale(l, item) : 1, w = tl_defaults[item].hw * g.u * s, h = tl_defaults[item].hh * g.u * s;
    return CGRectMake(c.x - w, c.y - h, 2 * w, 2 * h);
}
static inline CGRect tl_combo_rect(const tl_combo *c, tl_geo g) {
    CGPoint p = tl_point(g.safe, c->x, c->y); CGFloat s = tl_scale_of(c->scale), w = TL_COMBO_HW * g.u * s, h = TL_COMBO_HH * g.u * s;
    return CGRectMake(p.x - w, p.y - h, 2 * w, 2 * h);
}
static inline bool tl_is_default(const tl_layout *l) {
    if (!l) return true;
    if (l->ncombo) return false;
    for (int i = 0; i < TL_N; i++) if (l->item[i].placed || l->item[i].hidden || tl_scale_of(l->item[i].scale) != 1) return false;
    return true;
}

// ---- Combo buttons (Hold, Toggle, Turbo) ----
// A combo sends plain Switch button presses through the touch gamepad's own path (dm_input_set), never through the player's controller map (pad_map.h, which maps physical
// controllers only): what it names is what the game gets. Hold: pressed while touched. Toggle: a touch turns it on, the next one off. Turbo: pressed and released over and over
// while touched, starting pressed: TL_TURBO_HZ presses a second (each half of a period at least 41 ms, longer than a frame at 30 fps, so a 30 fps game sees every press)
static const double tl_turbo_hz[3] = {5, 8, 12};   // Slow, Normal, Fast
static inline double tl_turbo_period(int speed) { return 1.0 / tl_turbo_hz[speed >= TL_SLOW && speed <= TL_FAST ? speed : TL_NORMAL]; }
static inline bool tl_turbo_on(int speed, double t) {   // t: seconds since the touch went down
    if (t < 0) return false;
    double p = tl_turbo_period(speed); return fmod(t, p) < p / 2;
}
static inline double tl_turbo_next(int speed, double t) {   // seconds from t to the next press or release
    double p = tl_turbo_period(speed), h = p / 2; if (t < 0) return -t;
    double r = fmod(t, h); return h - r;
}
typedef struct { uint8_t held, latched; double t0; } tl_combo_state;   // touches on it, Toggle's state, when the first touch went down (Turbo's start)
static inline void tl_combo_down(const tl_combo *c, tl_combo_state *s, double now) {
    if (s->held++ == 0) { s->t0 = now; if (c->mode == TL_TOGGLE) s->latched = !s->latched; }
}
static inline void tl_combo_up(tl_combo_state *s) { if (s->held) s->held--; }
static inline bool tl_combo_lit(const tl_combo *c, const tl_combo_state *s) { return c->mode == TL_TOGGLE ? s->latched : s->held > 0; }   // drawn pressed
static inline bool tl_combo_pressing(const tl_combo *c, const tl_combo_state *s, double now) {   // its buttons go to the game now
    if (c->mode == TL_TOGGLE) return s->latched;
    if (c->mode == TL_TURBO) return s->held && tl_turbo_on(c->speed, now - s->t0);
    return s->held > 0;
}
static inline uint64_t tl_combos_buttons(const tl_layout *l, const tl_combo_state *s, double now) {
    uint64_t m = 0; if (!l) return 0;
    for (int i = 0; i < l->ncombo && i < TL_COMBOS; i++) if (tl_combo_pressing(&l->combo[i], &s[i], now)) m |= l->combo[i].buttons & 0xffffu;   // the 16 buttons a combo may name
    return m;
}
// Seconds until the next turbo press or release of any held Turbo combo, -1 when none is held: the gamepad's one turbo timer is armed for it and stopped otherwise
static inline double tl_combos_next_edge(const tl_layout *l, const tl_combo_state *s, double now) {
    double best = -1; if (!l) return -1;
    for (int i = 0; i < l->ncombo && i < TL_COMBOS; i++) if (l->combo[i].mode == TL_TURBO && s[i].held) {
        double n = tl_turbo_next(l->combo[i].speed, now - s[i].t0); if (best < 0 || n < best) best = n;
    }
    return best;
}

// The touch layout kind a layout belongs to (DmGamepad.m padLayout, DM_GAME_PAD_LAYOUT's numbers): 0 = 2D, 1 = 3D, 2 = Tap
// TouchLayout.swift (iOS): this app's layout for the device class (ipad 0 or 1) and kind into out from the game's touch layout file; false (out all zero, the defaults) when it has none
bool dm_touch_layout_load(int ipad, int kind, tl_layout *out);
// DmGamepad.m, main thread: the editor opens (every touch released, the controls hidden, the game out of focus as under a system overlay) and closes (the layout read again)
void dm_gamepad_edit_begin(void);
void dm_gamepad_edit_end(void);
int dm_pad_layout_saved(void);   // the layout kind the game starts with: the player's last pick, else the profile's (no game view needed: the Gate)
bool dm_gamepad_geo(tl_geo *out);   // the running pad's overlay rectangles and unit; false with no pad, or in an iPhone Duo's split

#ifdef __cplusplus
}
#endif
