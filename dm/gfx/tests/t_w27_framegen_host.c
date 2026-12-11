// Wave 27 Track A host unit tests (nvn_framegen.h): Switch 1 DRS active sub-viewport & draw-weighted
// scene depth selection (fg_pick_present_depth), fixed-rate 60->120 Hz policy (fg_120_allowed),
// DM_FRAMEGEN_HOST_MOTION parsing (fg_host_motion_parse), and host GPU motion estimator luma pyramid
// dimensions (fg_me_pyramid_dims).
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include "../nvn/nvn_framegen.h"

static int checks, failed;
#define CHECK(c, label) do { checks++; if (!(c)) { failed++; fprintf(stderr, "FAIL: %s\n", label); } } while (0)

static void test_pick_present_depth(void) {
    uint64_t r[4] = {0};

    // Guard cases
    CHECK(fg_pick_present_depth(NULL, 1, 10, 1920, 1080, r) == -1, "pick_depth: NULL cands -> -1");
    fg_depth_cand empty = {0};
    CHECK(fg_pick_present_depth(&empty, 0, 10, 1920, 1080, r) == -1, "pick_depth: n == 0 -> -1");
    CHECK(fg_pick_present_depth(&empty, -1, 10, 1920, 1080, r) == -1, "pick_depth: n < 0 -> -1");
    CHECK(fg_pick_present_depth(&empty, 1, 10, 0, 1080, r) == -1, "pick_depth: pw == 0 -> -1");
    CHECK(fg_pick_present_depth(&empty, 1, 10, 1920, 0, r) == -1, "pick_depth: ph == 0 -> -1");
    CHECK(fg_pick_present_depth(&empty, 1, 10, 1920, 1080, r) == -1, "pick_depth: zero-sized tex -> -1");

    // Draw-weighted scene depth selection: scene pass (slot 0, 240 draws) beats late post-pass/minimap (slot 1, 3 draws)
    {
        fg_depth_cand cs[2] = {
            {.frame = 10, .draws = 240, .tw = 1920, .th = 1080, .rx = 0, .ry = 0, .rw = 1920, .rh = 1080},
            {.frame = 10, .draws = 3,   .tw = 1920, .th = 1080, .rx = 0, .ry = 0, .rw = 1920, .rh = 1080},
        };
        int idx = fg_pick_present_depth(cs, 2, 10, 1920, 1080, r);
        CHECK(idx == 0 && r[0] == 0 && r[1] == 0 && r[2] == 1920 && r[3] == 1080,
              "pick_depth: higher draw count (scene depth) beats newer low-draw depth in same frame");
    }

    // Tie-breaking to newest slot index when draws are equal (synthetic draws == 0 and equal non-zero draws)
    {
        fg_depth_cand cs[3] = {
            {.frame = 10, .draws = 0, .tw = 1280, .th = 720},
            {.frame = 10, .draws = 0, .tw = 1600, .th = 900},
            {.frame = 10, .draws = 0, .tw = 1920, .th = 1080},
        };
        int idx = fg_pick_present_depth(cs, 3, 10, 1920, 1080, r);
        CHECK(idx == 2 && r[2] == 1920 && r[3] == 1080,
              "pick_depth: draws==0 tie breaks to newest slot index");
        cs[0].draws = 50; cs[1].draws = 50; cs[2].draws = 50;
        idx = fg_pick_present_depth(cs, 3, 10, 1920, 1080, r);
        CHECK(idx == 2, "pick_depth: equal non-zero draws tie breaks to newest slot index");
    }

    // Newest eligible frame beats previous frame even if previous frame had more draws
    {
        fg_depth_cand cs[2] = {
            {.frame = 9,  .draws = 500, .tw = 1920, .th = 1080},
            {.frame = 10, .draws = 40,  .tw = 1280, .th = 720},
        };
        int idx = fg_pick_present_depth(cs, 2, 10, 1920, 1080, r);
        CHECK(idx == 1 && r[2] == 1280 && r[3] == 720,
              "pick_depth: newest eligible frame (cur_frame) beats cur_frame-1 regardless of draws");
    }

    // Previous frame (cur_frame - 1) is eligible when current frame has none; cur_frame - 2 is stale
    {
        fg_depth_cand cs[2] = {
            {.frame = 8, .draws = 999, .tw = 1920, .th = 1080},
            {.frame = 9, .draws = 12,  .tw = 1280, .th = 720},
        };
        int idx = fg_pick_present_depth(cs, 2, 10, 1920, 1080, r);
        CHECK(idx == 1, "pick_depth: cur_frame-1 accepted while cur_frame-2 rejected as stale");
        cs[1].frame = 7;
        idx = fg_pick_present_depth(cs, 2, 10, 1920, 1080, r);
        CHECK(idx == -1, "pick_depth: all stale candidates rejected");
    }

    // Frame 0 / UINT64_MAX underflow safety
    {
        fg_depth_cand c0 = {.frame = 0, .draws = 10, .tw = 1280, .th = 720};
        CHECK(fg_pick_present_depth(&c0, 1, 0, 1280, 720, NULL) == 0, "pick_depth: frame 0 at cur_frame 0 accepted (NULL out_rect)");
        CHECK(fg_pick_present_depth(&c0, 1, 1, 1280, 720, NULL) == 0, "pick_depth: frame 0 at cur_frame 1 accepted");
        CHECK(fg_pick_present_depth(&c0, 1, 2, 1280, 720, NULL) == -1, "pick_depth: frame 0 at cur_frame 2 stale");
        fg_depth_cand cm = {.frame = UINT64_MAX, .draws = 10, .tw = 1280, .th = 720};
        CHECK(fg_pick_present_depth(&cm, 1, UINT64_MAX, 1280, 720, NULL) == 0, "pick_depth: UINT64_MAX frame safe");
    }

    // DRS active sub-viewport extraction & clamping
    {
        fg_depth_cand cs[2] = {
            {.frame = 20, .draws = 180, .tw = 1920, .th = 1080, .rx = 0, .ry = 0, .rw = 1280, .rh = 720},
            {.frame = 20, .draws = 5,   .tw = 1920, .th = 1080, .rx = 0, .ry = 0, .rw = 1920, .rh = 1080},
        };
        int idx = fg_pick_present_depth(cs, 2, 20, 1920, 1080, r);
        CHECK(idx == 0 && r[0] == 0 && r[1] == 0 && r[2] == 1280 && r[3] == 720,
              "pick_depth: DRS sub-viewport (1280x720 inside 1920x1080) extracted cleanly");

        fg_depth_cand off = {.frame = 20, .draws = 50, .tw = 1920, .th = 1080, .rx = 160, .ry = 90, .rw = 1280, .rh = 720};
        idx = fg_pick_present_depth(&off, 1, 20, 1920, 1080, r);
        CHECK(idx == 0 && r[0] == 160 && r[1] == 90 && r[2] == 1280 && r[3] == 720,
              "pick_depth: offset DRS sub-viewport preserved");

        fg_depth_cand clamp_c = {.frame = 20, .draws = 50, .tw = 1280, .th = 720, .rx = 64, .ry = 36, .rw = 2000, .rh = 1000};
        idx = fg_pick_present_depth(&clamp_c, 1, 20, 1280, 720, r);
        CHECK(idx == 0 && r[0] == 64 && r[1] == 36 && r[2] == 1216 && r[3] == 684,
              "pick_depth: oversized DRS rect clamped to texture bounds");
    }

    // Aspect ratio and minimum size filtering (shadow maps, tiny UI/minimap targets)
    {
        fg_depth_cand cs[5] = {
            {.frame = 30, .draws = 900, .tw = 2048, .th = 2048},                                            // square shadow map
            {.frame = 30, .draws = 800, .tw = 1920, .th = 1440},                                            // 4:3 mismatch vs 16:9
            {.frame = 30, .draws = 700, .tw = 319,  .th = 180},                                             // too narrow
            {.frame = 30, .draws = 600, .tw = 1920, .th = 1080, .rx = 0, .ry = 0, .rw = 640, .rh = 640},    // square sub-viewport
            {.frame = 30, .draws = 15,  .tw = 1600, .th = 960},                                             // 1.667 vs 1.778 (~6.25% <= 10%)
        };
        int idx = fg_pick_present_depth(cs, 5, 30, 1920, 1080, r);
        CHECK(idx == 4 && r[2] == 1600 && r[3] == 960,
              "pick_depth: rejects shadow maps, wrong-aspect, too-small, and wrong-aspect sub-viewports; accepts <=10% aspect match");
    }
}

static void test_120_allowed(void) {
    // Explicit DM_FRAMEGEN_120 always overrides DM_FRAMEGEN_MODE and fixed_rate
    CHECK(fg_120_allowed("1", "eco", 0) == 1, "120_allowed: explicit 120=1 beats eco & non-fixed");
    CHECK(fg_120_allowed("1", "60", 0) == 1, "120_allowed: explicit 120=1 beats mode=60");
    CHECK(fg_120_allowed("0", "120", 1) == 0, "120_allowed: explicit 120=0 beats mode=120 & fixed_rate");
    CHECK(fg_120_allowed("bad", "120", 1) == 0, "120_allowed: malformed explicit 120 returns 0");

    // DM_FRAMEGEN_120 unset/empty -> DM_FRAMEGEN_MODE + fixed_rate rules
    CHECK(fg_120_allowed(NULL, "120", 0) == 1, "120_allowed: mode=120 allows 120 Hz on non-fixed game");
    CHECK(fg_120_allowed("",   "120", 1) == 1, "120_allowed: mode=120 allows 120 Hz on fixed game");
    CHECK(fg_120_allowed(NULL, "eco", 1) == 0, "120_allowed: mode=eco disables 120 Hz even on fixed game");
    CHECK(fg_120_allowed(NULL, "eco", 0) == 0, "120_allowed: mode=eco disables 120 Hz on non-fixed game");
    CHECK(fg_120_allowed(NULL, "60",  1) == 1, "120_allowed: mode=60 allows fixed-rate 60->120 (gated by present_itv<=1 in link_sync)");
    CHECK(fg_120_allowed(NULL, "60",  0) == 0, "120_allowed: mode=60 keeps non-fixed game at 30->60");
    CHECK(fg_120_allowed(NULL, NULL,  1) == 1, "120_allowed: unset mode defaults to 60 -> fixed_rate=1 allowed");
    CHECK(fg_120_allowed(NULL, "",    0) == 0, "120_allowed: empty mode defaults to 60 -> fixed_rate=0 disallowed");
    CHECK(fg_120_allowed(NULL, "bogus", 1) == 1, "120_allowed: unrecognized mode falls back to 60 (fixed_rate=1)");
    CHECK(fg_120_allowed(NULL, "bogus", 0) == 0, "120_allowed: unrecognized mode falls back to 60 (fixed_rate=0)");
}

static void test_host_motion_parse(void) {
    CHECK(fg_host_motion_parse(NULL) == 1, "host_motion_parse: NULL -> 1 (default on)");
    CHECK(fg_host_motion_parse("") == 1, "host_motion_parse: empty -> 1 (default on)");
    CHECK(fg_host_motion_parse("1") == 1, "host_motion_parse: 1 -> 1");
    CHECK(fg_host_motion_parse("on") == 1, "host_motion_parse: on -> 1");
    CHECK(fg_host_motion_parse("auto") == 1, "host_motion_parse: auto -> 1");
    CHECK(fg_host_motion_parse("0") == 0, "host_motion_parse: 0 -> 0");
    CHECK(fg_host_motion_parse("off") == 0, "host_motion_parse: off -> 0");

    const char *bad[] = {"2", "yes", "no", "true", "false", "zero", "ON", "OFF", "1 ", " 0"};
    for (unsigned i = 0; i < sizeof bad / sizeof *bad; i++) {
        CHECK(fg_host_motion_parse(bad[i]) == -1, "host_motion_parse: malformed value -> -1");
    }
}

static void test_me_pyramid_dims(void) {
    uint64_t w[3], h[3];

    // Standard 16:9 resolutions
    fg_me_pyramid_dims(1920, 1080, w, h);
    CHECK(w[0] == 480 && h[0] == 270 && w[1] == 240 && h[1] == 135 && w[2] == 120 && h[2] == 68,
          "me_pyramid: 1920x1080 -> 480x270 / 240x135 / 120x68");
    fg_me_pyramid_dims(1280, 720, w, h);
    CHECK(w[0] == 480 && h[0] == 270 && w[1] == 240 && h[1] == 135 && w[2] == 120 && h[2] == 68,
          "me_pyramid: 1280x720 -> 480x270 / 240x135 / 120x68");
    fg_me_pyramid_dims(960, 540, w, h);
    CHECK(w[0] == 480 && h[0] == 270 && w[1] == 240 && h[1] == 135 && w[2] == 120 && h[2] == 68,
          "me_pyramid: 960x540 -> 480x270 / 240x135 / 120x68");
    fg_me_pyramid_dims(480, 270, w, h);
    CHECK(w[0] == 480 && h[0] == 270 && w[1] == 240 && h[1] == 135 && w[2] == 120 && h[2] == 68,
          "me_pyramid: 480x270 -> 480x270 / 240x135 / 120x68");
    fg_me_pyramid_dims(320, 180, w, h);
    CHECK(w[0] == 320 && h[0] == 180 && w[1] == 160 && h[1] == 90 && w[2] == 80 && h[2] == 45,
          "me_pyramid: 320x180 -> 320x180 / 160x90 / 80x45");

    // Non-16:9 aspect-preserving resolutions
    fg_me_pyramid_dims(2560, 1080, w, h);
    CHECK(w[0] == 480 && h[0] == 202 && w[1] == 240 && h[1] == 101 && w[2] == 120 && h[2] == 51,
          "me_pyramid: 2560x1080 (21:9) -> 480x202 / 240x101 / 120x51");
    fg_me_pyramid_dims(1024, 768, w, h);
    CHECK(w[0] == 360 && h[0] == 270 && w[1] == 180 && h[1] == 135 && w[2] == 90 && h[2] == 68,
          "me_pyramid: 1024x768 (4:3) -> 360x270 / 180x135 / 90x68");

    // Tiny and zero-dimension guards
    fg_me_pyramid_dims(16, 16, w, h);
    CHECK(w[0] == 32 && h[0] == 18 && w[1] == 16 && h[1] == 16 && w[2] == 8 && h[2] == 8,
          "me_pyramid: 16x16 clamped to minimum 32x18 / 16x16 / 8x8");
    fg_me_pyramid_dims(0, 1080, w, h);
    CHECK(w[0] == 32 && h[0] == 18 && w[1] == 16 && h[1] == 16 && w[2] == 8 && h[2] == 8,
          "me_pyramid: cw==0 falls back safely to 32x18 / 16x16 / 8x8");
    fg_me_pyramid_dims(1920, 0, w, h);
    CHECK(w[0] == 32 && h[0] == 18 && w[1] == 16 && h[1] == 16 && w[2] == 8 && h[2] == 8,
          "me_pyramid: ch==0 falls back safely to 32x18 / 16x16 / 8x8");
    fg_me_pyramid_dims(1920, 1080, NULL, h);
    CHECK(h[0] == 270, "me_pyramid: NULL out_w tolerated");
    fg_me_pyramid_dims(1920, 1080, w, NULL);
    CHECK(w[0] == 480, "me_pyramid: NULL out_h tolerated");

    // Broad invariant sweep across varied aspect ratios and sizes
    const uint64_t cases[][2] = {
        {1, 1}, {33, 19}, {100, 2000}, {2000, 100}, {640, 360}, {854, 480},
        {1152, 648}, {1366, 768}, {1440, 810}, {1536, 864}, {1600, 900},
        {2048, 1152}, {2560, 1440}, {3840, 2160}, {1080, 1920}, {720, 720},
    };
    int all_ok = 1;
    for (unsigned i = 0; i < sizeof cases / sizeof *cases; i++) {
        fg_me_pyramid_dims(cases[i][0], cases[i][1], w, h);
        if ((w[0] & 1) || (h[0] & 1)) all_ok = 0;
        if (w[0] < 32 || w[0] > 480 || h[0] < 18 || h[0] > 270) all_ok = 0;
        if (w[1] < 16 || h[1] < 16 || w[2] < 8 || h[2] < 8) all_ok = 0;
        if (w[0] < w[1] || w[1] < w[2] || h[0] < h[1] || h[1] < h[2]) all_ok = 0;
    }
    CHECK(all_ok, "me_pyramid: all 16 swept resolutions satisfy even L0, bounds, and monotonic pyramid invariants");
}

int main(void) {
    test_pick_present_depth();
    test_120_allowed();
    test_host_motion_parse();
    test_me_pyramid_dims();
    printf("t_w27_framegen_host: %d checks, %d failed\n", checks, failed);
    return failed != 0;
}
