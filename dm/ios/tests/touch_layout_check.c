// The touch layout's data and the combo buttons' presses (dm/ios/Sources/TouchLayout.h), on the Mac: test_touch_layout.py compiles and runs it.
//   The default layout table holds exactly the numbers DmGamepad.m always placed its controls by, and places them where its formulas did (a player who never edits sees no
//   change); a player's place is a fraction of the safe area, clamped to it; the all-zero layout is the default one; Hold, Toggle and Turbo press as documented, Turbo at its
//   three rates, a combo names the 16 Switch buttons only, and the one turbo timer is asked for only while a Turbo combo is held.
#include <stdio.h>
#include <string.h>
#include "TouchLayout.h"
#include "dm_input.h"   // DM_BTN_*: the bits a combo names

static int failed;
#define EXPECT(c, what) do { if (!(c)) { failed++; printf("FAIL %s (line %d)\n", what, __LINE__); } } while (0)
static int near(CGFloat a, CGFloat b) { return fabs(a - b) < 1e-9; }
static int near_pt(CGPoint a, CGPoint b) { return near(a.x, b.x) && near(a.y, b.y); }

int main(void) {
    // ---- The defaults are today's constants (DmGamepad.m before the editor: K_ZL_X = 44, K_ZL_Y = 40, K_ZL_R = 26, ...) ----
    struct { int item; CGFloat dx, dy, hw, hh; } was[] = {
        {TL_ZL, 44, 40, 26, 26}, {TL_L, 44, 108, 24, 24}, {TL_ZR, 44, 40, 26, 26}, {TL_R, 44, 108, 24, 24},
        {TL_MINUS, -52, 22, 25, 14}, {TL_PLUS, 52, 22, 25, 14},               // K_PILL_DX 52, K_PILL_Y 22, K_PILL_W 50, K_PILL_H 28
        {TL_L3, 102, 40, 17, 17}, {TL_R3, 102, 40, 17, 17},                   // K_CLICK_X 102 at K_ZL_Y, K_CLICK_R 17
        {TL_ABXY, 81, 82, 50 + 27, 50 + 27},                                  // K_FACE_X 81, K_PAD_Y 82, K_FACE_GAP 50 + K_FACE_R 27
        {TL_DPAD, 231, 64, 48, 48},                                           // K_LOW_X 231, K_LOW_Y 64, K_DPAD_R 48
        {TL_LSTICK, 81, 82, 77, 77},                                          // K_STICK_X 81, K_PAD_Y 82, K_STICK_R 77
        {TL_MENU, 0, 22, 15, 15},                                             // K_PILL_Y, K_MENU_R 15
    };
    for (size_t i = 0; i < sizeof was / sizeof *was; i++) {
        const tl_default *d = &tl_defaults[was[i].item];
        EXPECT(d->dx == was[i].dx && d->dy == was[i].dy && d->hw == was[i].hw && d->hh == was[i].hh, d->name);
    }
    EXPECT(TL_CORNER_IN == 0.5, "the corner controls reach halfway into the side inset (K_CORNER_IN)");
    EXPECT(!strcmp(tl_defaults[TL_ABXY].name, "abxy") && !strcmp(tl_defaults[TL_LSTICK].name, "lstick") && !strcmp(tl_defaults[TL_MENU].name, "menu"), "the file's names");
    EXPECT(tl_full_only(TL_L3) && tl_full_only(TL_R3) && tl_full_only(TL_DPAD) && !tl_full_only(TL_ABXY) && !tl_full_only(TL_ZL), "the 3D layout's own controls");

    // The default places, against DmGamepad.m's formulas for the overlay layout, on an iPhone 18 Pro Max in landscape (956 x 440, the Dynamic Island's inset at the left)
    // and on an iPad (1376 x 1032, no side insets), at Large and Small
    struct { CGFloat w, h, top, left, bottom, right, size; } screens[] = {{956, 440, 0, 62, 21, 62, 1}, {956, 440, 0, 62, 21, 62, 0.7}, {1376, 1032, 24, 0, 20, 0, 1}};
    for (size_t k = 0; k < sizeof screens / sizeof *screens; k++) {
        CGRect b = CGRectMake(0, 0, screens[k].w, screens[k].h);
        tl_geo g = tl_geo_make(b, screens[k].top, screens[k].left, screens[k].bottom, screens[k].right, screens[k].size);
        CGRect safe = CGRectMake(screens[k].left, screens[k].top, screens[k].w - screens[k].left - screens[k].right, screens[k].h - screens[k].top - screens[k].bottom);
        CGRect corner = CGRectMake(screens[k].left * 0.5, screens[k].top, screens[k].w - (screens[k].left + screens[k].right) * 0.5, screens[k].h - screens[k].top - screens[k].bottom);
        CGFloat u = fmin(screens[k].h / 430.0, 1.3) * screens[k].size;   // DmGamepad.m u
        EXPECT(near(g.u, u) && CGRectEqualToRect(g.safe, safe) && CGRectEqualToRect(g.corner, corner), "the rectangles and the unit");
        // DmGamepad.m: dropCenter (side(safe, right, X * u, minY + Y * u)), clickCenter, pillRect, faceCenter and stickHome (side(corner, ..., maxY - K_PAD_Y * u)), dpadCenter, menuCenter
        EXPECT(near_pt(tl_default_center(TL_ZL, g), CGPointMake(CGRectGetMinX(safe) + 44 * u, CGRectGetMinY(safe) + 40 * u)), "ZL");
        EXPECT(near_pt(tl_default_center(TL_R, g), CGPointMake(CGRectGetMaxX(safe) - 44 * u, CGRectGetMinY(safe) + 108 * u)), "R");
        EXPECT(near_pt(tl_default_center(TL_R3, g), CGPointMake(CGRectGetMaxX(safe) - 102 * u, CGRectGetMinY(safe) + 40 * u)), "R3");
        EXPECT(near_pt(tl_default_center(TL_MINUS, g), CGPointMake(CGRectGetMidX(safe) - 52 * u, CGRectGetMinY(safe) + 22 * u)), "minus");
        EXPECT(near_pt(tl_default_center(TL_PLUS, g), CGPointMake(CGRectGetMidX(safe) + 52 * u, CGRectGetMinY(safe) + 22 * u)), "plus");
        EXPECT(near_pt(tl_default_center(TL_ABXY, g), CGPointMake(CGRectGetMaxX(corner) - 81 * u, CGRectGetMaxY(corner) - 82 * u)), "the diamond");
        EXPECT(near_pt(tl_default_center(TL_LSTICK, g), CGPointMake(CGRectGetMinX(corner) + 81 * u, CGRectGetMaxY(corner) - 82 * u)), "the left stick");
        EXPECT(near_pt(tl_default_center(TL_DPAD, g), CGPointMake(CGRectGetMinX(corner) + 231 * u, CGRectGetMaxY(corner) - 64 * u)), "the D-pad");
        EXPECT(near_pt(tl_default_center(TL_MENU, g), CGPointMake(CGRectGetMidX(safe), CGRectGetMinY(safe) + 22 * u)), "the menu button");

        // ---- The all-zero layout is the default one: every control where it was, size 1, shown ----
        tl_layout l; memset(&l, 0, sizeof l);
        EXPECT(tl_is_default(&l) && tl_is_default(NULL), "all zero: the defaults");
        for (int i = 0; i < TL_N; i++) {
            EXPECT(near_pt(tl_center(&l, i, g), tl_default_center(i, g)) && tl_item_scale(&l, i) == 1 && !tl_item_hidden(&l, i), tl_defaults[i].name);
            CGRect r = tl_item_rect(&l, i, g);
            EXPECT(near(r.size.width, 2 * tl_defaults[i].hw * u) && near(r.size.height, 2 * tl_defaults[i].hh * u), "its extent");
        }

        // ---- A player's place: a fraction of the safe area, so the same layout fits another screen of the class; clamped inside it ----
        l.item[TL_ABXY] = (tl_item){1, 0, 0.25f, 0.5f, 1.2f};
        CGPoint p = tl_center(&l, TL_ABXY, g);
        EXPECT(near(p.x, CGRectGetMinX(safe) + (CGFloat)0.25f * safe.size.width) && near(p.y, CGRectGetMinY(safe) + 0.5 * safe.size.height), "placed at its fraction");
        EXPECT(near(tl_item_scale(&l, TL_ABXY), (CGFloat)1.2f) && !tl_is_default(&l), "its size, and the layout is the player's");
        CGPoint f = tl_fraction(g.safe, p);
        EXPECT(fabs(f.x - 0.25) < 1e-6 && fabs(f.y - 0.5) < 1e-6, "point and fraction round-trip");
        CGPoint out = tl_fraction(g.safe, CGPointMake(-500, 5000));
        EXPECT(out.x == 0 && out.y == 1, "a drag past the safe area stops at its edge");
        EXPECT(near_pt(tl_point(g.safe, 2, -1), CGPointMake(CGRectGetMaxX(safe), CGRectGetMinY(safe))), "a file's number out of range is clamped");
        l.item[TL_ABXY].scale = 9; EXPECT(tl_item_scale(&l, TL_ABXY) == TL_SCALE_MAX, "size clamped high");
        l.item[TL_ABXY].scale = 0.1f; EXPECT(tl_item_scale(&l, TL_ABXY) == TL_SCALE_MIN, "size clamped low");
        // Reset: the layout back to zero is the game's own again
        memset(&l, 0, sizeof l); l.item[TL_DPAD].hidden = 1; EXPECT(tl_item_hidden(&l, TL_DPAD) && !tl_is_default(&l), "a hidden control");
        memset(&l, 0, sizeof l); EXPECT(tl_is_default(&l), "reset");
        l.ncombo = 1; l.combo[0] = (tl_combo){DM_BTN_L | DM_BTN_R, TL_HOLD, 0, 0.5f, 0.5f, 1};
        CGRect cr = tl_combo_rect(&l.combo[0], g);
        EXPECT(near(cr.size.width, 2 * TL_COMBO_HW * u) && near(CGRectGetMidX(cr), CGRectGetMidX(safe)) && !tl_is_default(&l), "a combo button: its rectangle, and no longer the default");
    }

    // ---- Combo buttons ----
    tl_layout l; memset(&l, 0, sizeof l); tl_combo_state st[TL_COMBOS]; memset(st, 0, sizeof st);
    l.ncombo = 3;
    l.combo[0] = (tl_combo){DM_BTN_L | DM_BTN_R, TL_HOLD, 0, 0.5f, 0.5f, 1};
    l.combo[1] = (tl_combo){DM_BTN_A, TL_TOGGLE, 0, 0.5f, 0.5f, 1};
    l.combo[2] = (tl_combo){DM_BTN_ZL | DM_BTN_ZR | (1u << 20), TL_TURBO, TL_NORMAL, 0.5f, 0.5f, 1};   // a stray bit past Down: never sent
    EXPECT(tl_combos_buttons(&l, st, 10) == 0 && tl_combos_next_edge(&l, st, 10) < 0, "nothing touched: no press, no turbo timer");
    // Hold: pressed while touched, two fingers on it release with the last
    tl_combo_down(&l.combo[0], &st[0], 10); tl_combo_down(&l.combo[0], &st[0], 10.1);
    EXPECT(tl_combos_buttons(&l, st, 10.2) == (DM_BTN_L | DM_BTN_R) && tl_combo_lit(&l.combo[0], &st[0]), "Hold: L and R together");
    tl_combo_up(&st[0]); EXPECT(tl_combos_buttons(&l, st, 10.3) == (DM_BTN_L | DM_BTN_R), "Hold: still a finger on it");
    tl_combo_up(&st[0]); tl_combo_up(&st[0]); EXPECT(tl_combos_buttons(&l, st, 10.4) == 0 && !tl_combo_lit(&l.combo[0], &st[0]), "Hold: let go");
    EXPECT(tl_combos_next_edge(&l, st, 10.4) < 0, "Hold asks for no timer");
    // Toggle: a touch turns it on, it stays on after the finger leaves; the next touch turns it off
    tl_combo_down(&l.combo[1], &st[1], 11); tl_combo_up(&st[1]);
    EXPECT(tl_combos_buttons(&l, st, 12) == DM_BTN_A && tl_combo_lit(&l.combo[1], &st[1]), "Toggle: on after the tap");
    EXPECT(tl_combos_next_edge(&l, st, 12) < 0, "Toggle asks for no timer");
    tl_combo_down(&l.combo[1], &st[1], 13); EXPECT(tl_combos_buttons(&l, st, 13) == 0, "Toggle: off at the next touch");
    tl_combo_down(&l.combo[1], &st[1], 13.05); tl_combo_up(&st[1]); tl_combo_up(&st[1]);
    EXPECT(tl_combos_buttons(&l, st, 14) == 0, "Toggle: a second finger on it while held does not flip it again");
    // Turbo: pressed at once, then released and pressed again at its rate, while touched; one timer for the next edge
    tl_combo_down(&l.combo[2], &st[2], 20);
    double half = 1.0 / 8 / 2;
    EXPECT(tl_combos_buttons(&l, st, 20) == (DM_BTN_ZL | DM_BTN_ZR), "Turbo: pressed at the touch, the 16 buttons only");
    EXPECT(tl_combos_buttons(&l, st, 20 + half * 1.5) == 0, "Turbo: released after half a period");
    EXPECT(tl_combos_buttons(&l, st, 20 + half * 2.5) == (DM_BTN_ZL | DM_BTN_ZR), "Turbo: pressed again");
    EXPECT(fabs(tl_combos_next_edge(&l, st, 20) - half) < 1e-9, "the timer is armed for the next release");
    EXPECT(fabs(tl_combos_next_edge(&l, st, 20 + half * 0.25) - half * 0.75) < 1e-9, "and from part way through, the rest of it");
    tl_combo_up(&st[2]); EXPECT(tl_combos_buttons(&l, st, 20 + half * 2.5) == 0 && tl_combos_next_edge(&l, st, 21) < 0, "Turbo: let go, no press and no timer");
    // The three rates: presses a second over 1 s sampled at 1 kHz
    const double hz[3] = {5, 8, 12};
    for (int sp = TL_SLOW; sp <= TL_FAST; sp++) {
        int presses = 0, was_on = 0; double shortest = 1;
        double edge = 0;
        for (int ms = 0; ms < 1000; ms++) {
            int on = tl_turbo_on(sp, ms / 1000.0);
            if (on && !was_on) presses++;
            if (on != was_on && ms) { shortest = fmin(shortest, ms / 1000.0 - edge); edge = ms / 1000.0; }
            was_on = on;
        }
        EXPECT(presses == (int)hz[sp], "Turbo's presses a second (Slow 5, Normal 8, Fast 12)");
        EXPECT(shortest > 1.0 / 30, "each press and release lasts longer than a frame at 30 fps");
        EXPECT(fabs(tl_turbo_period(sp) - 1 / hz[sp]) < 1e-12, "its period");
    }
    EXPECT(tl_turbo_period(7) == tl_turbo_period(TL_NORMAL), "an unknown speed is Normal");
    // Two Turbo combos at different rates share the one timer: the sooner edge
    tl_layout two; memset(&two, 0, sizeof two); tl_combo_state s2[TL_COMBOS]; memset(s2, 0, sizeof s2);
    two.ncombo = 2; two.combo[0] = (tl_combo){DM_BTN_A, TL_TURBO, TL_SLOW, 0, 0, 1}; two.combo[1] = (tl_combo){DM_BTN_B, TL_TURBO, TL_FAST, 0, 0, 1};
    tl_combo_down(&two.combo[0], &s2[0], 0); tl_combo_down(&two.combo[1], &s2[1], 0);
    EXPECT(fabs(tl_combos_next_edge(&two, s2, 0) - 1.0 / 12 / 2) < 1e-9, "the faster one's edge first");
    EXPECT(tl_combos_buttons(&two, s2, 0.05) == DM_BTN_A, "Slow still pressed while Fast has released");

    printf("touch layout: %d failed\n", failed);
    return failed != 0;
}
