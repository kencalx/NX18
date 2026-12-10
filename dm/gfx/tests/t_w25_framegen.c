// Wave 25 Sub-track B unit tests (nvn_framegen.h): full-res DLSS motion scaling (fg_dlss_mv_scale),
// structural velocity-buffer scale parsing & aspect matching (fg_vel_scale_parse, fg_rect_aspect_match),
// 60 -> 120 Hz ProMotion frame generation (fg_in.fps60, fg_why, fg_decide, fg_tick, fg_tick_shift_sec),
// and Eco-60 low-power mode power gating (fg_eco_power_why).
#include <math.h>
#include <stdio.h>
#include <string.h>
#include "../nvn/nvn_framegen.h"

static int checks, failed;
#define CHECK(c, label) do { checks++; if (!(c)) { failed++; fprintf(stderr, "FAIL: %s\n", label); } } while (0)

static int feq(float a, float b) { return fabsf(a - b) < 1e-5f; }
static int deq(double a, double b) { return fabs(a - b) < 1e-9; }

static fg_in eligible_120(void) {
    return (fg_in){
        .enabled = 1, .supported = 1, .ready = 1, .period = 2, .link_mode = 2,
        .fps30 = 0, .snap = 1, .upscale = 1, .history = 1, .depth = 1, .motion = 1, .crop_full = 1,
        .fps60 = 1,
    };
}

static void test_dlss_mv_scale(void) {
    float x = 0, y = 0;
    // Low-res motion vectors pass through unchanged
    fg_dlss_mv_scale(1.0f, 1.0f, 480, 270, 960, 540, 1, &x, &y);
    CHECK(feq(x, 1.0f) && feq(y, 1.0f), "dlss mv_low_res=1 preserves (1, 1)");
    fg_dlss_mv_scale(-480.0f, 270.0f, 480, 270, 1920, 1080, 1, &x, &y);
    CHECK(feq(x, -480.0f) && feq(y, 270.0f), "dlss mv_low_res=1 preserves negative/asymmetric scale");

    // Full-res motion vectors (!mv_low_res) scale by (iw/ow, ih/oh)
    fg_dlss_mv_scale(1.0f, 1.0f, 480, 270, 960, 540, 0, &x, &y);
    CHECK(feq(x, 0.5f) && feq(y, 0.5f), "dlss full-res 2x scales (1, 1) -> (0.5, 0.5)");
    fg_dlss_mv_scale(1.0f, 1.0f, 1280, 720, 1920, 1080, 0, &x, &y);
    CHECK(feq(x, 2.0f / 3.0f) && feq(y, 2.0f / 3.0f), "dlss full-res 1.5x scales (1, 1) -> (2/3, 2/3)");
    fg_dlss_mv_scale(-1920.0f, 1080.0f, 640, 360, 1920, 1080, 0, &x, &y);
    CHECK(feq(x, -640.0f) && feq(y, 360.0f), "dlss full-res 3x NDC scale (-1920, 1080) -> (-640, 360)");
    fg_dlss_mv_scale(2.0f, -3.0f, 960, 720, 1920, 1080, 0, &x, &y);
    CHECK(feq(x, 1.0f) && feq(y, -2.0f), "dlss full-res non-uniform aspect scales axes independently");

    // Zero-dimension guards and NULL outputs
    fg_dlss_mv_scale(1.5f, -2.5f, 480, 270, 0, 540, 0, &x, &y);
    CHECK(feq(x, 1.5f) && feq(y, -2.5f), "dlss full-res ow=0 guards against div-by-zero");
    fg_dlss_mv_scale(1.5f, -2.5f, 0, 270, 960, 540, 0, &x, &y);
    CHECK(feq(x, 1.5f) && feq(y, -2.5f), "dlss full-res iw=0 guards against zero collapse");
    fg_dlss_mv_scale(1.0f, 2.0f, 480, 270, 960, 540, 0, NULL, &y);
    CHECK(feq(y, 1.0f), "dlss mv_scale tolerates NULL out_x");
    fg_dlss_mv_scale(1.0f, 2.0f, 480, 270, 960, 540, 0, &x, NULL);
    CHECK(feq(x, 0.5f), "dlss mv_scale tolerates NULL out_y");
}

static void test_vel_scale_and_aspect(void) {
    float sx = 0, sy = 0;
    CHECK(fg_vel_scale_parse(NULL, &sx, &sy) == 0 && feq(sx, 1.0f) && feq(sy, 1.0f), "vel_scale NULL defaults to (1, 1)");
    CHECK(fg_vel_scale_parse("", &sx, &sy) == 0 && feq(sx, 1.0f) && feq(sy, 1.0f), "vel_scale empty defaults to (1, 1)");
    CHECK(fg_vel_scale_parse("-1", &sx, &sy) == 1 && feq(sx, -1.0f) && feq(sy, -1.0f), "vel_scale single scalar -1");
    CHECK(fg_vel_scale_parse("0.5", &sx, &sy) == 1 && feq(sx, 0.5f) && feq(sy, 0.5f), "vel_scale single scalar 0.5");
    CHECK(fg_vel_scale_parse("-1,1", &sx, &sy) == 1 && feq(sx, -1.0f) && feq(sy, 1.0f), "vel_scale pair -1,1");
    CHECK(fg_vel_scale_parse("  1.25 , -2.5  ", &sx, &sy) == 1 && feq(sx, 1.25f) && feq(sy, -2.5f), "vel_scale pair with whitespace");
    CHECK(fg_vel_scale_parse("1920,-1080", &sx, &sy) == 1 && feq(sx, 1920.0f) && feq(sy, -1080.0f), "vel_scale NDC pixel pair");

    const char *bad[] = {"abc", "1,", ",2", "1,2,3", "1,abc", "1x", "nan", "inf", "1,-inf", "1,nan"};
    for (unsigned i = 0; i < sizeof bad / sizeof *bad; i++) {
        sx = 99.0f; sy = 99.0f;
        int rc = fg_vel_scale_parse(bad[i], &sx, &sy);
        CHECK(rc == -1 && feq(sx, 1.0f) && feq(sy, 1.0f), "vel_scale malformed input returns -1 and resets to (1, 1)");
    }

    // Aspect / coverage matching for velocity and depth buffers
    CHECK(fg_rect_aspect_match(1536, 864, 0, 0, 1536, 864), "exact 16:9 rect matches");
    CHECK(fg_rect_aspect_match(1920, 1080, 0, 0, 1536, 864), "larger same-aspect buffer covers rect");
    CHECK(fg_rect_aspect_match(1600, 900, 64, 36, 1536, 864), "offset rect covered within exact bounds");
    CHECK(!fg_rect_aspect_match(1535, 864, 0, 0, 1536, 864), "too narrow buffer rejected");
    CHECK(!fg_rect_aspect_match(1536, 863, 0, 0, 1536, 864), "too short buffer rejected");
    CHECK(!fg_rect_aspect_match(2048, 2048, 0, 0, 1536, 864), "square shadow map rejected (>10% aspect mismatch)");
    CHECK(!fg_rect_aspect_match(0, 864, 0, 0, 1536, 864), "zero-width buffer rejected");
}

static void test_120hz_promotion(void) {
    fg_gate g = {0};
    fg_in in = eligible_120();
    fg_out o = fg_decide(&g, &in);
    CHECK(o.gen && o.why == FG_GEN && !o.reset_history, "60->120 eligible frame generates on link_mode=2");

    // Link mode requirements for 60->120
    in = eligible_120(); in.link_mode = 1;
    CHECK(fg_why(&in) == FG_LINK, "60->120 rejects 60 Hz link (mode 1)");
    in = eligible_120(); in.link_mode = 3;
    CHECK(fg_why(&in) == FG_LINK, "60->120 rejects 30 Hz link (mode 3)");
    in = eligible_120(); in.link_mode = 0;
    CHECK(fg_why(&in) == FG_LINK, "60->120 rejects no link (mode 0)");
    in = eligible_120(); in.rescue = 1;
    CHECK(fg_why(&in) == FG_LINK, "60->120 rejects rescue");

    // Period requirements on 120 Hz link (2 ticks = 60 fps, 1 tick = 120 fps, 3 ticks = 40 fps/hitch)
    in = eligible_120(); in.period = 1;
    CHECK(fg_why(&in) == FG_PERIOD, "60->120 rejects native 120 fps (period 1)");
    in = eligible_120(); in.period = 3;
    CHECK(fg_why(&in) == FG_PERIOD, "60->120 rejects 40 fps / hitch (period 3)");

    // Neither fps30 nor fps60 active
    in = eligible_120(); in.fps60 = 0;
    CHECK(fg_why(&in) == FG_FPS, "neither fps30 nor fps60 -> FG_FPS");

    // 30->60 still requires link_mode=1 even when link_mode=2 is passed
    in = eligible_120(); in.fps30 = 1; in.fps60 = 0; in.link_mode = 2;
    CHECK(fg_why(&in) == FG_LINK, "30->60 rejects 120 Hz link (mode 2)");
    in.link_mode = 1;
    CHECK(fg_why(&in) == FG_GEN, "30->60 accepts 60 Hz link (mode 1)");

    // Tick shift durations
    CHECK(deq(fg_tick_shift_sec(1), 1.0 / 60.0), "60 Hz link shift is 1/60 s");
    CHECK(deq(fg_tick_shift_sec(2), 1.0 / 120.0), "120 Hz link shift is 1/120 s");
    CHECK(deq(fg_tick_shift_sec(3), 1.0 / 60.0), "fallback link shift is 1/60 s");

    // Simulate steady 60 -> 120 Hz display-link sequence (16 ticks at 120 Hz = 8 game frames)
    fg_seq s = {0};
    fg_gate g120 = {0};
    char seq[17];
    int shown_tick[16], shown_shift[16], nshown = 0;
    int queued = 0, held_until = 0, frame = 0;
    uint64_t tk = 0;
    const char *arrive = "1010101010101010";
    for (int t = 0; t < 16; t++) {
        if (arrive[t] == '1') { queued++; frame++; }
        int held = t < held_until;
        int a = fg_tick(&s, queued > 0, held, 0);
        if (a == FG_A_REAL) {
            fg_in fi = eligible_120();
            if (frame - queued == 0) fi.history = 0;
            fg_out fo = fg_decide(&g120, &fi);
            if (fo.gen) a = FG_A_GEN;
            queued--; tk++; held_until = t + 2;
            if (a == FG_A_GEN) fg_pend(&s, tk);
        }
        seq[t] = a == FG_A_GEN ? 'g' : a == FG_A_PENDING ? 'p' : a == FG_A_REAL ? 'r' : a == FG_A_HELD ? 'h' : '.';
        if (a == FG_A_REAL || a == FG_A_PENDING) {
            shown_tick[nshown] = t;
            shown_shift[nshown++] = (a == FG_A_PENDING);
        }
    }
    seq[16] = 0;
    CHECK(!strcmp(seq, "r.gpgpgpgpgpgpgp"), "steady 60->120 alternates generated and real every 1/120 s");
    CHECK(g120.gen == 7 && g120.real == 1 && g120.why[FG_NO_HISTORY] == 1, "steady 60->120 counts 7 generated + 1 initial real");
    int all_two = (nshown == 8);
    for (int i = 1; i < nshown; i++) {
        double dt_raw = (shown_tick[i] - shown_tick[i - 1]) / 120.0;
        double dt_adj = dt_raw - (shown_shift[i] ? fg_tick_shift_sec(2) : 0.0) + (shown_shift[i - 1] ? fg_tick_shift_sec(2) : 0.0);
        if (!deq(dt_adj, 2.0 / 120.0)) all_two = 0;
    }
    CHECK(all_two, "steady 60->120 shifted intervals read exact 1/60 s (2 ticks of 120 Hz)");
}

static void test_eco60_power_policy(void) {
    // eco == 0 (default): exact legacy power-first rules
    CHECK(fg_eco_power_why(1, 0, 0, 0, 0, 0, 0) == FG_OFF, "default: player_off -> FG_OFF");
    CHECK(fg_eco_power_why(1, 0, 3, 1, 4, 1, 1) == FG_OFF, "default: player_off beats thermal & battery");
    CHECK(fg_eco_power_why(0, 0, 0, 0, 0, 0, 0) == 0, "default: nominal cool -> allowed");
    CHECK(fg_eco_power_why(0, 0, 1, 0, 0, 0, 0) == 0, "default: fair warmth with no rung -> allowed");
    CHECK(fg_eco_power_why(0, 0, 2, 0, 0, 0, 0) == FG_THERMAL, "default: serious heat -> FG_THERMAL");
    CHECK(fg_eco_power_why(0, 0, 3, 0, 0, 0, 0) == FG_THERMAL, "default: critical heat -> FG_THERMAL");
    CHECK(fg_eco_power_why(0, 0, 0, 1, 0, 0, 0) == FG_THERMAL, "default: Low Power Mode -> FG_THERMAL");
    CHECK(fg_eco_power_why(0, 0, 0, 0, 1, 0, 0) == FG_THERMAL, "default: rung 1 -> FG_THERMAL");
    CHECK(fg_eco_power_why(0, 0, 0, 0, 4, 0, 0) == FG_THERMAL, "default: rung 4 -> FG_THERMAL");
    CHECK(fg_eco_power_why(0, 0, 0, 0, 0, 1, 0) == FG_THERMAL, "default: hot calm -> FG_THERMAL");
    CHECK(fg_eco_power_why(0, 0, 0, 0, 0, 0, 1) == FG_BATTERY, "default: Battery Saver -> FG_BATTERY");
    CHECK(fg_eco_power_why(0, 0, 0, 1, 0, 1, 1) == FG_THERMAL, "default: thermal precedes Battery Saver");

    // eco == 1 (DM_FRAMEGEN_ECO=1): stays active to save SoC power vs native 60
    CHECK(fg_eco_power_why(1, 1, 0, 0, 0, 0, 0) == FG_OFF, "eco: player_off -> FG_OFF");
    CHECK(fg_eco_power_why(1, 1, 3, 1, 4, 1, 1) == FG_OFF, "eco: player_off beats thermal");
    CHECK(fg_eco_power_why(0, 1, 0, 0, 0, 0, 1) == 0, "eco: Battery Saver stays active");
    CHECK(fg_eco_power_why(0, 1, 0, 1, 0, 0, 0) == 0, "eco: Low Power Mode (th=0) stays active");
    CHECK(fg_eco_power_why(0, 1, 1, 1, 0, 0, 1) == 0, "eco: fair warmth + LPM + Battery Saver stays active");
    CHECK(fg_eco_power_why(0, 1, 1, 1, 1, 0, 1) == 0, "eco: rung 1 + fair + LPM + Battery stays active");
    CHECK(fg_eco_power_why(0, 1, 1, 1, 2, 0, 1) == 0, "eco: rung 2 + fair + LPM + Battery stays active");
    CHECK(fg_eco_power_why(0, 1, 1, 1, 3, 0, 1) == 0, "eco: rung 3 + fair + LPM + Battery stays active");
    CHECK(fg_eco_power_why(0, 1, 2, 0, 0, 0, 0) == FG_THERMAL, "eco: serious heat (th=2) -> FG_THERMAL");
    CHECK(fg_eco_power_why(0, 1, 3, 1, 0, 0, 1) == FG_THERMAL, "eco: critical heat (th=3) -> FG_THERMAL");
    CHECK(fg_eco_power_why(0, 1, 1, 0, 0, 1, 0) == FG_THERMAL, "eco: serious heat calm wait -> FG_THERMAL");
    CHECK(fg_eco_power_why(0, 1, 1, 0, 4, 0, 0) == FG_THERMAL, "eco: heat ladder R4 (rung 4) -> FG_THERMAL");
    CHECK(fg_eco_power_why(0, 1, 0, 0, 5, 0, 0) == FG_THERMAL, "eco: rung >= 4 -> FG_THERMAL");
}

int main(void) {
    test_dlss_mv_scale();
    test_vel_scale_and_aspect();
    test_120hz_promotion();
    test_eco60_power_policy();
    printf("t_w25_framegen: %d checks, %d failed\n", checks, failed);
    return failed != 0;
}
