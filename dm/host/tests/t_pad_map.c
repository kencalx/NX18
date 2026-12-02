// The player's controller map (pad_map.h): the identity leaves today's state exactly; the button layout both ways and a Nintendo pad left alone; swapped sticks with their
// presses; inverted axes; the round dead zone (none below it, no jump at its edge, full tilt still full, a diagonal keeps both axes, the larger of the pad's own and the row's);
// a Joy-Con read alone; the motion scale and motion off; the switches' values, a bad one falling back to its default
#include "../pad_map.h"
#include <stdio.h>

static int checks, fails;
#define CHECK(c, msg) do { checks++; if (!(c)) { fails++; fprintf(stderr, "FAIL: %s (line %d)\n", msg, __LINE__); } } while (0)

static pad_map parse(const char *layout, const char *swap, const char *invert, const char *dead, const char *motion, const char *scale, const char **bad) {
    return pad_map_parse(layout, swap, invert, dead, motion, scale, bad);
}
static int near(int32_t a, int32_t b, int32_t tol) { return a - b <= tol && b - a <= tol; }

int main(void) {
    const uint64_t all = DM_BTN_A | DM_BTN_B | DM_BTN_X | DM_BTN_Y | DM_BTN_LS | DM_BTN_RS | DM_BTN_L | DM_BTN_R | DM_BTN_ZL | DM_BTN_ZR | DM_BTN_PLUS | DM_BTN_MINUS |
                         DM_BTN_LEFT | DM_BTN_UP | DM_BTN_RIGHT | DM_BTN_DOWN | DM_BTN_SHAKE;

    // The identity: every button and every axis exactly as given, on every kind of pad
    pad_map id = PAD_MAP_IDENTITY;
    for (unsigned pad = 0; pad < 2; pad++) for (uint64_t bit = 1; bit; bit <<= 1) {
        uint64_t m = bit; int32_t s[4] = {123, -4567, DM_STICK_MAX, -DM_STICK_MAX};
        pad_map_apply(&id, pad, pad ? 0.1f : 0, &m, s);
        if (m != bit || s[0] != 123 || s[1] != -4567 || s[2] != DM_STICK_MAX || s[3] != -DM_STICK_MAX) { CHECK(0, "the identity changes nothing"); break; }
    }
    { const char *bad = "x"; pad_map m = parse(NULL, NULL, NULL, NULL, NULL, NULL, &bad); CHECK(!m.flags && m.motion == 100 && !bad, "no switches set: the identity"); }
    { const char *bad; pad_map m = parse("switch", "0", "none", "0", "1", "1", &bad); CHECK(!m.flags && !bad, "every default written out: the identity"); }
    { const char *bad; pad_map m = parse("", "", "", "", "", "", &bad); CHECK(!m.flags && !bad, "empty values: the identity"); }
    { const char *bad; pad_map m = parse(NULL, NULL, NULL, NULL, NULL, "1.0", &bad); CHECK(!m.flags && !bad, "100 % motion: no scale"); }

    // Button layout: As printed swaps A with B and X with Y (by position right A, bottom B; as printed on an Xbox pad the bottom button is A), nothing else
    pad_map printed = parse("printed", NULL, NULL, NULL, NULL, NULL, NULL);
    CHECK(printed.flags == PAD_MAP_PRINTED, "printed");
    { uint64_t m = DM_BTN_B; int32_t s[4] = {0}; pad_map_apply(&printed, 0, 0, &m, s); CHECK(m == DM_BTN_A, "as printed: the bottom button (Switch B by position) is A"); }
    { uint64_t m = DM_BTN_A; int32_t s[4] = {0}; pad_map_apply(&printed, 0, 0, &m, s); CHECK(m == DM_BTN_B, "as printed: the right button is B"); }
    { uint64_t m = DM_BTN_X; int32_t s[4] = {0}; pad_map_apply(&printed, 0, 0, &m, s); CHECK(m == DM_BTN_Y, "as printed: the top button is Y"); }
    { uint64_t m = DM_BTN_Y; int32_t s[4] = {0}; pad_map_apply(&printed, 0, 0, &m, s); CHECK(m == DM_BTN_X, "as printed: the left button is X"); }
    { uint64_t m = DM_BTN_A | DM_BTN_B; int32_t s[4] = {0}; pad_map_apply(&printed, 0, 0, &m, s); CHECK(m == (DM_BTN_A | DM_BTN_B), "both held: both"); }
    { uint64_t m = all & ~(uint64_t)(DM_BTN_A | DM_BTN_B | DM_BTN_X | DM_BTN_Y); int32_t s[4] = {1, 2, 3, 4};
      pad_map_apply(&printed, 0, 0, &m, s); CHECK(m == (all & ~(uint64_t)(DM_BTN_A | DM_BTN_B | DM_BTN_X | DM_BTN_Y)) && s[0] == 1 && s[3] == 4, "the other buttons and the sticks stay"); }
    { uint64_t m = DM_BTN_A | DM_BTN_X; int32_t s[4] = {0}; pad_map_apply(&printed, PAD_MAP_NINTENDO, 0, &m, s); CHECK(m == (DM_BTN_A | DM_BTN_X), "a Nintendo pad's labels already match: unchanged"); }
    { uint64_t m = DM_BTN_B; int32_t s[4] = {0}; pad_map sw = parse("SWITCH", NULL, NULL, NULL, NULL, NULL, NULL); pad_map_apply(&sw, 0, 0, &m, s); CHECK(m == DM_BTN_B, "Switch (by position): as today"); }

    // Swap sticks, their presses with them
    pad_map swap = parse(NULL, "1", NULL, NULL, NULL, NULL, NULL);
    { uint64_t m = DM_BTN_LS | DM_BTN_A; int32_t s[4] = {100, 200, -300, -400}; pad_map_apply(&swap, 0, 0, &m, s);
      CHECK(s[0] == -300 && s[1] == -400 && s[2] == 100 && s[3] == 200, "swapped sticks"); CHECK(m == (DM_BTN_RS | DM_BTN_A), "the left stick's press is the right one's"); }
    { uint64_t m = DM_BTN_LS | DM_BTN_RS; int32_t s[4] = {0}; pad_map_apply(&swap, 0, 0, &m, s); CHECK(m == (DM_BTN_LS | DM_BTN_RS), "both pressed: both"); }

    // Inversion, of the sticks the game gets (after the swap)
    pad_map cam = parse(NULL, NULL, "ry", NULL, NULL, NULL, NULL);
    CHECK(cam.flags == PAD_MAP_INV_RY, "Invert camera is ry");
    { uint64_t m = 0; int32_t s[4] = {1000, 2000, 3000, 4000}; pad_map_apply(&cam, 0, 0, &m, s); CHECK(s[0] == 1000 && s[1] == 2000 && s[2] == 3000 && s[3] == -4000, "only the camera's y"); }
    { uint64_t m = 0; int32_t s[4] = {0, 0, 0, -32768}; pad_map_apply(&cam, 0, 0, &m, s); CHECK(s[3] == DM_STICK_MAX, "-32768 inverted stays in range"); }
    pad_map four = parse(NULL, NULL, "lx,LY,rx,ry", NULL, NULL, NULL, NULL);
    { uint64_t m = 0; int32_t s[4] = {1, -2, 3, -4}; pad_map_apply(&four, 0, 0, &m, s); CHECK(s[0] == -1 && s[1] == 2 && s[2] == -3 && s[3] == 4, "every axis"); }
    pad_map both = parse(NULL, "1", "ry", NULL, NULL, NULL, NULL);
    { uint64_t m = 0; int32_t s[4] = {10, 20, 30, 40}; pad_map_apply(&both, 0, 0, &m, s); CHECK(s[2] == 10 && s[3] == -20 && s[0] == 30 && s[1] == 40, "swapped, the camera (now the physical left stick) inverted"); }

    // Dead zone: Small 8 %, Large 15 %
    pad_map large = parse(NULL, NULL, NULL, "0.15", NULL, NULL, NULL);
    CHECK(large.flags == PAD_MAP_DEAD && large.dead == 150, "Large is 150 thousandths");
    { uint64_t m = 0; int32_t s[4] = {DM_STICK_MAX / 10, DM_STICK_MAX / 20, -DM_STICK_MAX / 10, 0}; pad_map_apply(&large, 0, 0, &m, s); CHECK(!s[0] && !s[1] && !s[2] && !s[3], "drift inside the zone reads 0"); }
    { uint64_t m = 0; int32_t s[4] = {DM_STICK_MAX * 16 / 100, 0, 0, 0}; pad_map_apply(&large, 0, 0, &m, s); CHECK(s[0] > 0 && s[0] < DM_STICK_MAX / 50, "just past the edge: small, no jump"); }
    { uint64_t m = 0; int32_t s[4] = {DM_STICK_MAX, 0, 0, -DM_STICK_MAX}; pad_map_apply(&large, 0, 0, &m, s); CHECK(s[0] == DM_STICK_MAX && s[3] == -DM_STICK_MAX, "full tilt is still full"); }
    { uint64_t m = 0; int32_t s[4] = {DM_STICK_MAX, DM_STICK_MAX, 0, 0}; pad_map_apply(&large, 0, 0, &m, s); CHECK(s[0] == DM_STICK_MAX && s[1] == DM_STICK_MAX, "a square gate's corner: full x and y"); }
    { uint64_t m = 0; int32_t s[4] = {DM_STICK_MAX / 2, DM_STICK_MAX / 20, 0, 0}; pad_map_apply(&large, 0, 0, &m, s); CHECK(s[0] > 0 && s[1] > 0, "a diagonal keeps its small axis (round, not per axis)"); }
    {   // continuous: the output grows steadily from 0 at the edge, never stepping back
        int32_t last = 0, ok = 1;
        for (int32_t x = 0; x <= DM_STICK_MAX; x += 64) { uint64_t m = 0; int32_t s[4] = {x, 0, 0, 0}; pad_map_apply(&large, 0, 0, &m, s); if (s[0] < last || s[0] - last > 200) ok = 0; last = s[0]; }
        CHECK(ok, "no jump and no step back over the travel");
    }
    // A pad with a dead zone of its own (raw HID 12 %, Switch 2 10 %, Pro 7 %): the larger wins, they do not add
    { uint64_t m = 0; int32_t s[4] = {DM_STICK_MAX / 4, 0, 0, 0}; pad_map small = parse(NULL, NULL, NULL, "0.08", NULL, NULL, NULL);
      pad_map_apply(&small, 0, 0.12f, &m, s); CHECK(s[0] == DM_STICK_MAX / 4, "Small under a pad's own 12 %: nothing more"); }
    {   // Large over a pad's own 12 %: the pad's output is past its own zone, rescaled; the result is the 15 % zone over the raw travel
        const float own = 0.12f; int ok = 1;
        for (float raw = 0; raw <= 1.0f; raw += 0.01f) {
            float after_own = raw <= own ? 0 : (raw - own) / (1 - own);
            uint64_t m = 0; int32_t s[4] = {(int32_t)lrintf(after_own * DM_STICK_MAX), 0, 0, 0};
            pad_map_apply(&large, 0, own, &m, s);
            int32_t want = raw <= 0.15f ? 0 : (int32_t)lrintf((raw - 0.15f) / 0.85f * DM_STICK_MAX);
            if (!near(s[0], want, 40)) ok = 0;
        }
        CHECK(ok, "the larger zone over the raw travel, as if applied once");
    }
    CHECK(pad_map_dead_after(0.15f, 0) == 0.15f && pad_map_dead_after(0.08f, 0.1f) == 0 && pad_map_dead_after(0.1f, 0.1f) == 0, "dead_after: none of its own; its own larger or equal");

    // A Joy-Con read on its own: the dead zone and its own side's inversion
    { pad_map j = parse(NULL, "1", "ry", "0.15", NULL, NULL, NULL);
      int32_t x = 100, y = 100; pad_map_joy(&j, 1, 0, &x, &y); CHECK(!x && !y, "the right Joy-Con's drift");
      x = 0; y = DM_STICK_MAX; pad_map_joy(&j, 1, 0, &x, &y); CHECK(y == -DM_STICK_MAX, "the right Joy-Con is the camera: inverted");
      x = 0; y = DM_STICK_MAX; pad_map_joy(&j, 0, 0, &x, &y); CHECK(y == DM_STICK_MAX, "the left one is not");
      x = 5; y = 6; pad_map_joy(&id, 0, 0, &x, &y); CHECK(x == 5 && y == 6, "the identity"); }

    // Motion
    { float r[3] = {1, -2, 0.5f}; CHECK(pad_map_motion(&id, r) && r[0] == 1 && r[1] == -2 && r[2] == 0.5f, "100 %: the rate as given"); }
    { pad_map k = parse(NULL, NULL, NULL, NULL, NULL, "1.5", NULL); float r[3] = {1, -2, 0.5f};
      CHECK(k.flags == PAD_MAP_MOTION_SCALE && k.motion == 150, "150 %"); CHECK(pad_map_motion(&k, r) && r[0] == 1.5f && r[1] == -3 && r[2] == 0.75f, "scaled");
      uint64_t m = DM_BTN_A; int32_t s[4] = {7, 0, 0, 0}; pad_map_apply(&k, 0, 0, &m, s); CHECK(m == DM_BTN_A && s[0] == 7, "the motion parts leave buttons and sticks alone"); }
    { pad_map k = parse(NULL, NULL, NULL, NULL, "0", NULL, NULL); float r[3] = {1, 1, 1}; CHECK(k.flags == PAD_MAP_MOTION_OFF && !pad_map_motion(&k, r), "motion off: dropped"); }
    { pad_map k = parse(NULL, NULL, NULL, NULL, "1", NULL, NULL); CHECK(!(k.flags & PAD_MAP_MOTION_OFF), "motion on"); }

    // A value that cannot be read: that part keeps its default, the first such switch is named
    { const char *bad = NULL; pad_map m = parse("xbox", NULL, NULL, NULL, NULL, NULL, &bad); CHECK(!m.flags && bad && !strcmp(bad, "DM_PAD_LAYOUT"), "an unknown layout"); }
    { const char *bad = NULL; pad_map m = parse(NULL, "yes", NULL, NULL, NULL, NULL, &bad); CHECK(!m.flags && bad && !strcmp(bad, "DM_STICK_SWAP"), "swap not 0 or 1"); }
    { const char *bad = NULL; pad_map m = parse(NULL, NULL, "ry,up", NULL, NULL, NULL, &bad); CHECK(m.flags == PAD_MAP_INV_RY && bad && !strcmp(bad, "DM_STICK_INVERT"), "an unknown axis is skipped, the others kept"); }
    { const char *bad = NULL; pad_map m = parse(NULL, NULL, NULL, "0.9", NULL, NULL, &bad); CHECK(!m.flags && bad && !strcmp(bad, "DM_STICK_DEAD"), "a dead zone past half"); }
    { const char *bad = NULL; pad_map m = parse(NULL, NULL, NULL, "-0.1", NULL, NULL, &bad); CHECK(!m.flags && bad, "a negative dead zone"); }
    { const char *bad = NULL; pad_map m = parse(NULL, NULL, NULL, "8%", NULL, NULL, &bad); CHECK(!m.flags && bad, "a percent sign is not a share"); }
    { const char *bad = NULL; pad_map m = parse(NULL, NULL, NULL, NULL, NULL, "9", &bad); CHECK(!m.flags && m.motion == 100 && bad && !strcmp(bad, "DM_MOTION_SCALE"), "a sensitivity past 400 %"); }
    { const char *bad = NULL; pad_map m = parse("printed", "x", NULL, NULL, NULL, "abc", &bad); CHECK(m.flags == PAD_MAP_PRINTED && !strcmp(bad, "DM_STICK_SWAP"), "the first bad one named, the good ones kept"); }

    // The packed form the host stores with one atomic store
    { pad_map m = parse("printed", "1", "ry", "0.08", "0", "2", NULL); pad_map u = pad_map_unpack(pad_map_pack(m));
      CHECK(u.flags == m.flags && u.dead == 80 && u.motion == 200, "pack and unpack"); CHECK(pad_map_pack(m) != UINT64_MAX, "never the host's unread mark"); }
    CHECK(pad_map_env("DM_STICK_DEAD") && pad_map_env("DM_MOTION") && !pad_map_env("DM_MOTION_GAIN") && !pad_map_env(NULL), "the six switches");

    printf("t_pad_map: %d checks, %d failed\n", checks, fails);
    return fails != 0;
}
