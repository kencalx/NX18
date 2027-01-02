// The in-game menu's Upscaling pick (../nvn/nvn_upscale_pick.h, as nvn_mtl.m fx_mode uses it), on any machine: DM_PRESENT_UPSCALE's values (and Sharpening's), the first present deciding the mode
// from the environment, a pick taken by the live present alone and only once, whether a pick changed the mode in force, a capture never taking a pick, and a main thread posting
// picks while a present thread takes them (make t_upscale_pick_tsan): the present thread ends on the last pick, and the changes it reports are exactly those of the mode it runs
#include "../nvn/nvn_upscale_pick.h"
#include <pthread.h>
#include <stdio.h>

static int checks, failed;
#define EXPECT(name, want, got) do { long long w_ = (want), g_ = (got); checks++; if (w_ != g_) { fprintf(stderr, "%s: expected %lld, got %lld\n", name, w_, g_); failed++; } } while (0)

static _Atomic int mode = -1, req = -1;
static int env_mode = UP_OFF;   // what DM_PRESENT_UPSCALE says, for the first decision
static int switches;   // the changes of the mode in force that up_set reported to the live present
static int present(int live) {   // fx_mode, without the GPU check and the log
    int want = -1, v = up_now(&mode, &req, live, &want);
    if (v >= 0) return v;
    v = want >= 0 ? want : env_mode;
    if (up_set(&mode, v) && live) switches++;
    return v;
}

static _Atomic int done;
static int changes;   // the modes the present thread ran, changed (its own count)
static void *present_thread(void *unused) {   // presents until the main thread's last pick is in force
    (void)unused; int last = atomic_load(&mode);
    for (;;) {
        int fin = atomic_load(&done), v = present(1);
        if (v != last) { changes++; last = v; }
        if (fin && atomic_load_explicit(&req, memory_order_relaxed) < 0 && v == UP_METALFX) break;
    }
    return NULL;
}

int main(void) {
    EXPECT("metalfx", UP_METALFX, up_parse("metalfx")); EXPECT("1 is metalfx", UP_METALFX, up_parse("1"));
    EXPECT("sgsr", UP_SGSR1, up_parse("sgsr")); EXPECT("sgsr1", UP_SGSR1, up_parse("sgsr1"));
    EXPECT("catmull", UP_CATMULL, up_parse("catmull")); EXPECT("bicubic", UP_CATMULL, up_parse("bicubic"));
    EXPECT("fsr", UP_FSR1, up_parse("fsr")); EXPECT("fsr1", UP_FSR1, up_parse("fsr1"));
    EXPECT("omniscale", UP_OMNISCALE, up_parse("omniscale")); EXPECT("pixel", UP_OMNISCALE, up_parse("pixel"));
    EXPECT("artcnn", UP_ARTCNN, up_parse("artcnn")); EXPECT("neural", UP_ARTCNN, up_parse("neural"));
    EXPECT("off", UP_OFF, up_parse("off")); EXPECT("0 is off", UP_OFF, up_parse("0"));
    EXPECT("unset is off", UP_OFF, up_parse(NULL)); EXPECT("empty is off", UP_OFF, up_parse(""));
    EXPECT("anything else is not a mode", -1, up_parse("sharp")); EXPECT("letter case counts, as before", -1, up_parse("MetalFX"));
    EXPECT("auto is not a mode here (no Automatic upscaling)", -1, up_parse("auto"));
    // Sharpening's levels (DM_PRESENT_SHARPEN, the settings row's values), picked through the same helpers on a mode and a pick of its own
    for (int i = 0; i <= SHARP_HIGH; i++) { char v[2] = {(char)('0' + i), 0}; EXPECT("a level", i, sharp_parse(v)); }
    EXPECT("4 is no level", -1, sharp_parse("4")); EXPECT("a label is no level", -1, sharp_parse("Low")); EXPECT("10 is no level", -1, sharp_parse("10"));
    EXPECT("unset is the caller's (the profile's)", -1, sharp_parse(NULL)); EXPECT("empty is the caller's", -1, sharp_parse(""));
    EXPECT("off draws no RCAS", 1, sharp_stops(SHARP_OFF) == 0.0f);
    EXPECT("low, medium, high: 2, 1, 0.5 stops, each stronger", 1, sharp_stops(1) == 2.0f && sharp_stops(2) == 1.0f && sharp_stops(3) == 0.5f);
    // DM_POST_AA (Anti-aliasing): the row's values, 0 for off, ab with or without its phase list, nothing else
    EXPECT("aa off", AA_OFF, aa_parse("off")); EXPECT("aa 0 is off", AA_OFF, aa_parse("0")); EXPECT("aa unset is off for the caller", AA_OFF, aa_parse(NULL)); EXPECT("aa empty", AA_OFF, aa_parse(""));
    EXPECT("aa edge", AA_EDGE, aa_parse("edge")); EXPECT("aa edge-sharp", AA_EDGE_SHARP, aa_parse("edge-sharp"));
    EXPECT("aa ab", AA_AB, aa_parse("ab")); EXPECT("aa ab with phases", AA_AB, aa_parse("ab:1/2"));
    EXPECT("aa abc is no value", -1, aa_parse("abc")); EXPECT("aa a label is no value", -1, aa_parse("Edge smoothing")); EXPECT("aa 1 is no value", -1, aa_parse("1"));
    EXPECT("aa edge1 is no value", -1, aa_parse("edge1")); EXPECT("aa edge-sharper is no value", -1, aa_parse("edge-sharper"));
    // DM_POST_FX (ReShade FX visual filters): off/0/unset, crt, vibrance, deband, cinema, custom; nothing else
    EXPECT("postfx off", POSTFX_OFF, postfx_parse("off")); EXPECT("postfx 0", POSTFX_OFF, postfx_parse("0"));
    EXPECT("postfx unset", POSTFX_OFF, postfx_parse(NULL)); EXPECT("postfx empty", POSTFX_OFF, postfx_parse(""));
    EXPECT("postfx crt", POSTFX_CRT, postfx_parse("crt")); EXPECT("postfx vibrance", POSTFX_VIBRANCE, postfx_parse("vibrance"));
    EXPECT("postfx deband", POSTFX_DEBAND, postfx_parse("deband")); EXPECT("postfx cinema", POSTFX_CINEMA, postfx_parse("cinema"));
    EXPECT("postfx custom", POSTFX_CUSTOM, postfx_parse("custom"));
    EXPECT("postfx unknown", -1, postfx_parse("bloom")); EXPECT("postfx case sensitive", -1, postfx_parse("CRT"));

    env_mode = UP_METALFX;
    EXPECT("the first present decides from the environment", UP_METALFX, present(1));
    EXPECT("the first decision is no change", 0, switches);
    EXPECT("later presents keep the mode", UP_METALFX, present(1));
    up_post(&req, UP_OFF);
    EXPECT("a capture does not take the pick", UP_METALFX, present(0));
    EXPECT("the pick is still waiting", UP_OFF, atomic_load(&req));
    EXPECT("the live present takes it at its next present", UP_OFF, present(1));
    EXPECT("a changed mode is reported", 1, switches);
    EXPECT("the pick is taken once", -1, atomic_load(&req));
    EXPECT("a capture then reads the mode in force", UP_OFF, present(0));
    up_post(&req, UP_OFF);
    EXPECT("a pick of the mode in force", UP_OFF, present(1));
    EXPECT("is no change", 1, switches);
    up_post(&req, UP_METALFX); up_post(&req, UP_OFF); up_post(&req, UP_METALFX);
    EXPECT("of several picks before a present the last counts", UP_METALFX, present(1));
    EXPECT("and is one change", 2, switches);

    // A main thread posting picks while the present thread presents: no race on the pick (TSan), the last pick ends in force, and a change is reported exactly when the mode the
    // present thread runs changes (counted by the thread itself)
    atomic_store(&mode, UP_OFF); atomic_store(&req, -1); switches = 0;
    pthread_t t; if (pthread_create(&t, NULL, present_thread, NULL)) return 2;
    for (int i = 0; i < 20000; i++) up_post(&req, i % 2);
    up_post(&req, UP_METALFX); atomic_store(&done, 1);
    pthread_join(t, NULL);
    EXPECT("the last pick is in force", UP_METALFX, atomic_load(&mode));
    EXPECT("no pick left waiting", -1, atomic_load(&req));
    EXPECT("a change was reported exactly when the mode the present ran changed", changes, switches);
    printf("t_upscale_pick: %d checks, %d failed (%d changes in the threaded run)\n", checks, failed, switches);
    return failed != 0;
}
