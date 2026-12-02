// The player's controller map, phase 1 of controller remapping (the Controls page's Controller group, docs/settings.md): the button layout (Switch, by position, or As printed),
// swapped sticks, inverted stick axes, a stick dead zone, motion on or off and its sensitivity. Pure C with no state: each front end applies it to a controller's state just
// before dm_pad_set_player / dm_pad_set (DmGamepad.m read_pad and s2pad_read, front_mac.m pad_set: GameController, raw HID, Switch 2 and Joy-Con pads), after press-to-join, the
// controller prompt and the −/+ menu chord, so a pad can always join, answer the prompt and open the menu. The in-game menus and the Gate read the unmapped state (game_menu_input.h
// gm_pad_route on the Mac; GameController itself on the iPhone), so no choice here can lock the player out. hle_hid.c scales the motion (pad_map_motion) before motion_update.
// With every choice at its default the map is the identity: pad_map_apply is one flag test and returns, so play is exactly as before. Otherwise a few integer swaps and, for the
// dead zone, one sqrtf per stick. No timer, no thread, nothing resident.
// The host's current map (hle_hid.c dm_pad_map): read once from the environment (DM_PAD_LAYOUT, DM_STICK_SWAP, DM_STICK_INVERT, DM_STICK_DEAD, DM_MOTION, DM_MOTION_SCALE;
// docs/env_switches.tsv), and replaced whole by dm_pad_map_set with one atomic store when the in-game menu changes a row (front_setting.h front_setting_pad_map)
#pragma once
#include <math.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include "dm_input.h"

enum {
    PAD_MAP_PRINTED = 1u << 0,      // Button layout As printed: a pad's printed A is Switch A (an Xbox pad's bottom button); Nintendo pads are unchanged (PAD_MAP_NINTENDO)
    PAD_MAP_SWAP = 1u << 1,         // Swap sticks: the left stick is the right one and the other way round, their presses too
    PAD_MAP_INV_LX = 1u << 2, PAD_MAP_INV_LY = 1u << 3, PAD_MAP_INV_RX = 1u << 4, PAD_MAP_INV_RY = 1u << 5,   // inverted axes of the sticks the game gets (after the swap); Invert camera is RY
    PAD_MAP_DEAD = 1u << 6,         // a stick dead zone (pad_map.dead)
    PAD_MAP_PAD = 0x7Fu,            // any of the above: pad_map_apply has work to do
    PAD_MAP_MOTION_OFF = 1u << 7,   // Motion controls off: live motion samples are dropped (hle_hid.c), the sensor lies flat
    PAD_MAP_MOTION_SCALE = 1u << 8, // Motion sensitivity other than 100 %
};
// What the front end tells pad_map_apply about the pad
enum { PAD_MAP_NINTENDO = 1u << 0 };   // its buttons are already the Switch's by label (a Pro Controller, Joy-Con, a Switch 2 pad): the layout row does not apply

typedef struct {
    uint32_t flags;      // PAD_MAP_*
    uint16_t dead;       // the dead zone in thousandths of full travel (PAD_MAP_DEAD)
    uint16_t motion;     // the motion sensitivity in percent (100: as the controller reports it)
} pad_map;
_Static_assert(sizeof(pad_map) == 8, "pad_map fits one atomic 64-bit store");
#define PAD_MAP_IDENTITY ((pad_map){0, 0, 100})
#define PAD_MAP_DEAD_MAX 500    // half the travel: past it a stick would hardly move
#define PAD_MAP_MOTION_MIN 25   // the sensitivity the environment may set, in percent (the settings row offers 50 to 200)
#define PAD_MAP_MOTION_MAX 400

static inline uint64_t pad_map_pack(pad_map m) { uint64_t v; memcpy(&v, &m, sizeof v); return v; }
static inline pad_map pad_map_unpack(uint64_t v) { pad_map m; memcpy(&m, &v, sizeof m); return m; }

// The dead zone left to apply on a pad whose own already took `own` of the travel (the raw HID, Pro Controller, Joy-Con and Switch 2 paths, pad_hid.h, pad_pro.h,
// switch2_proto.h): the larger of the two wins and they do not add. Their output already starts at 0 at their edge, so the row's zone d over the raw travel is
// (d - own) / (1 - own) over that output, exactly; 0 when theirs is as large
static inline float pad_map_dead_after(float d, float own) {
    if (own <= 0) return d;
    return d > own && own < 1 ? (d - own) / (1 - own) : 0;
}
// One stick (±DM_STICK_MAX) through a round dead zone of d (0..1 of full travel), and past it the deflection scaled back to start at 0, as pad_hid_stick does: no jump at the
// zone's edge, a small movement keeps both axes, and each axis is clamped after the scale, so a square-gated stick still reaches full x and y in its corners
static inline void pad_map_stick(float d, int32_t *x, int32_t *y) {
    float fx = (float)*x / DM_STICK_MAX, fy = (float)*y / DM_STICK_MAX, r = sqrtf(fx * fx + fy * fy);
    if (r <= d) { *x = *y = 0; return; }
    float k = (r - d) / (1 - d) / r; fx *= k; fy *= k;
    *x = (int32_t)lrintf(fminf(fmaxf(fx, -1.f), 1.f) * DM_STICK_MAX); *y = (int32_t)lrintf(fminf(fmaxf(fy, -1.f), 1.f) * DM_STICK_MAX);
}
static inline int32_t pad_map_neg(int32_t v) { return v <= -DM_STICK_MAX ? DM_STICK_MAX : -v; }   // -32768 stays in range

// A controller's buttons (DM_BTN_*, the Switch's by position as dm_pad_face gives them) and sticks (lx, ly, rx, ry) as the game gets them. pad: PAD_MAP_NINTENDO or 0;
// own: the pad's own dead zone (0 when it has none: GameController pads)
static inline void pad_map_apply(const pad_map *m, unsigned pad, float own, uint64_t *buttons, int32_t s[4]) {
    uint32_t f = m->flags;
    if (!(f & PAD_MAP_PAD)) return;   // the identity: today's state, untouched
    uint64_t b = *buttons;
    if ((f & PAD_MAP_PRINTED) && !(pad & PAD_MAP_NINTENDO)) {   // by position, right A bottom B top X left Y; as printed on an Xbox pad, bottom A right B left X top Y
        uint64_t face = DM_BTN_A | DM_BTN_B | DM_BTN_X | DM_BTN_Y;
        b = (b & ~face) | (b & DM_BTN_A ? DM_BTN_B : 0) | (b & DM_BTN_B ? DM_BTN_A : 0) | (b & DM_BTN_X ? DM_BTN_Y : 0) | (b & DM_BTN_Y ? DM_BTN_X : 0);
    }
    if (f & PAD_MAP_DEAD) {
        float d = pad_map_dead_after(m->dead / 1000.f, own);
        if (d > 0) { pad_map_stick(d, &s[0], &s[1]); pad_map_stick(d, &s[2], &s[3]); }
    }
    if (f & PAD_MAP_SWAP) {
        int32_t t = s[0]; s[0] = s[2]; s[2] = t; t = s[1]; s[1] = s[3]; s[3] = t;
        uint64_t ls = b & DM_BTN_LS, rs = b & DM_BTN_RS;
        b = (b & ~(uint64_t)(DM_BTN_LS | DM_BTN_RS)) | (ls ? DM_BTN_RS : 0) | (rs ? DM_BTN_LS : 0);
    }
    for (int i = 0; i < 4; i++) if (f & (PAD_MAP_INV_LX << i)) s[i] = pad_map_neg(s[i]);
    *buttons = b;
}
// One Joy-Con read on its own (dm_joy_set; side 0 left, 1 right): its stick gets the dead zone and the inversion of the stick it is (a pair's left stick, or right stick). A
// swap between the two Joy-Cons of a pair is not made here: each is a device of its own; the pair's merged state (pad_map_apply) has it
static inline void pad_map_joy(const pad_map *m, int side, float own, int32_t *x, int32_t *y) {
    uint32_t f = m->flags;
    if (!(f & PAD_MAP_PAD)) return;
    if (f & PAD_MAP_DEAD) { float d = pad_map_dead_after(m->dead / 1000.f, own); if (d > 0) pad_map_stick(d, x, y); }
    if (f & (side ? PAD_MAP_INV_RX : PAD_MAP_INV_LX)) *x = pad_map_neg(*x);
    if (f & (side ? PAD_MAP_INV_RY : PAD_MAP_INV_LY)) *y = pad_map_neg(*y);
}
// A live motion sample's rotation rate (rad/s), before the fusion (hle_hid.c motion_update): 0 when motion is off (the sample is dropped), else 1 with the rate scaled
static inline int pad_map_motion(const pad_map *m, float rot[3]) {
    if (m->flags & PAD_MAP_MOTION_OFF) return 0;
    if (m->flags & PAD_MAP_MOTION_SCALE) { float k = m->motion / 100.f; rot[0] *= k; rot[1] *= k; rot[2] *= k; }
    return 1;
}

// The map from the six switches' values (NULL: not set). A value that cannot be read leaves that part at its default and names its switch in *bad (the first one), for a log
// line. DM_PAD_LAYOUT switch | printed; DM_STICK_SWAP 0 | 1; DM_STICK_INVERT a comma list of lx, ly, rx, ry (none or 0: none); DM_STICK_DEAD the dead zone as a share of the
// travel, 0 to 0.5 (0.08 Small, 0.15 Large); DM_MOTION 0 turns live motion off, as it always did; DM_MOTION_SCALE the sensitivity, 0.25 to 4 (1: 100 %)
static inline pad_map pad_map_parse(const char *layout, const char *swap, const char *invert, const char *dead, const char *motion, const char *scale, const char **bad) {
    pad_map m = PAD_MAP_IDENTITY;
    const char *b = NULL;
    if (layout && *layout) {
        if (!strcasecmp(layout, "printed")) m.flags |= PAD_MAP_PRINTED;
        else if (strcasecmp(layout, "switch")) b = b ? b : "DM_PAD_LAYOUT";
    }
    if (swap && *swap) {
        char *end; long v = strtol(swap, &end, 10);
        if (*end || (v != 0 && v != 1)) b = b ? b : "DM_STICK_SWAP"; else if (v) m.flags |= PAD_MAP_SWAP;
    }
    if (invert && *invert && strcasecmp(invert, "none") && strcmp(invert, "0")) {
        static const char *const axes[4] = {"lx", "ly", "rx", "ry"};
        for (const char *s = invert; *s; ) {
            const char *e = strchr(s, ','); size_t n = e ? (size_t)(e - s) : strlen(s); int hit = 0;
            for (int i = 0; i < 4; i++) if (n == 2 && !strncasecmp(s, axes[i], 2)) { m.flags |= PAD_MAP_INV_LX << i; hit = 1; }
            if (!hit) b = b ? b : "DM_STICK_INVERT";
            s += n; if (*s == ',') s++;
        }
    }
    if (dead && *dead) {
        char *end; double v = strtod(dead, &end);
        if (*end || !(v >= 0 && v * 1000 <= PAD_MAP_DEAD_MAX)) b = b ? b : "DM_STICK_DEAD";
        else if ((m.dead = (uint16_t)lrint(v * 1000))) m.flags |= PAD_MAP_DEAD;
    }
    if (motion && *motion && !atoi(motion)) m.flags |= PAD_MAP_MOTION_OFF;   // as hle_hid.c and the front ends have always read DM_MOTION
    if (scale && *scale) {
        char *end; double v = strtod(scale, &end);
        if (*end || !(v * 100 >= PAD_MAP_MOTION_MIN && v * 100 <= PAD_MAP_MOTION_MAX)) b = b ? b : "DM_MOTION_SCALE";
        else if ((m.motion = (uint16_t)lrint(v * 100)) != 100) m.flags |= PAD_MAP_MOTION_SCALE;
    }
    if (bad) *bad = b;
    return m;
}

// The six switches, in pad_map_parse's order: the rows of the Controls page's Controller group (settings.tsv)
static const char *const pad_map_envs[6] = {"DM_PAD_LAYOUT", "DM_STICK_SWAP", "DM_STICK_INVERT", "DM_STICK_DEAD", "DM_MOTION", "DM_MOTION_SCALE"};
static inline int pad_map_env(const char *env) {   // 1: env is one of them
    for (int i = 0; env && i < 6; i++) if (!strcmp(env, pad_map_envs[i])) return 1;
    return 0;
}

// The host's map (hle_hid.c): any thread. dm_pad_map reads it with one atomic load (the environment the first time); dm_pad_map_set replaces it (the in-game menu)
pad_map dm_pad_map(void);
void dm_pad_map_set(pad_map m);
// The in-game menu's pick (front_ios.m and front_mac.m dm_setting_live): the six switches read again through copy (front.h front_env_copy: under the menu's lock) and the map
// replaced. A value that cannot be read keeps that part's default, as at the start
void dm_pad_map_reload(int (*copy)(const char *name, char *out, size_t cap));
int dm_pad_map_motion_started_off(void);   // 1: live motion was off when the game started (DM_MOTION=0): the front ends never started their sensors, so On waits for the next start
