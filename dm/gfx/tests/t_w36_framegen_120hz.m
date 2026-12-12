// Wave 36 Track 1: 60->120 ProMotion & End-to-End Frame Generation Hardening.
// Verified under MTL_DEBUG_LAYER=1 (DM_NVN_ENC_THREAD=0 and 1):
//   1. FRAME_STEP_120 + nvnWindowInitialize(interval=2) + nvnWindowSetPresentInterval(w, 2) +
//      present_period normalization: nvn_game_present_itv() == 1 at 60 fps cap, 2 at 30 fps.
//   2. End-to-end 60->120 ProMotion WITHOUT DM_FRAMEGEN_MOTION=zero or DM_FRAMEGEN_MODE set:
//      fg_capture_present captures, link_sync() promotes g_link_mode == 2, G + F generated at
//      1/120 s ticks, mtl_presented_shift == 1/120 s, mtl_framegen_why() == DM_FG_WORKING_120,
//      front_setting_framegen_why == "On: 120 pictures a second".
//   3. Live in-game DM_FRAMEGEN_MODE switching (60 -> 120 -> eco -> 120), plus < 120 Hz display
//      (DM_FG_SCREEN_120) and interval drop (DM_FG_UNEVEN_120).
//   4. 120 Hz tight-deadline Core AI ML guard (targetTimestamp +8 ms runs ML -> g_fg_ml_runs++,
//      +0.5 ms skips ML -> g_fg_ml_deadline_skips++ while still generating valid G via fast L1
//      block-match ME) and 120 Hz fg_shown_line / fg_paced_line outlier thresholds (12.5 ms / 4 ms).
#include "../nvn/nvn_mtl.m"
#include "../nvn/nvn_protos.h"
#include "../nvn/nvn_fstep.h"
#include "../../host/front_setting.h"
#include "t_mtl4.h"
#include <mach/mach.h>
#include <mach-o/getsect.h>
#include <mach-o/ldsyms.h>
#include <objc/runtime.h>

static double phys_footprint_mb(void) {
    task_vm_info_data_t info;
    mach_msg_type_number_t cnt = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &cnt) == KERN_SUCCESS)
        return (double)info.phys_footprint / (1024.0 * 1024.0);
    return -1.0;
}

int test_focus = 1, test_fullscreen, test_variable_refresh, test_game_fps = 60, test_screen_hz = 120, test_match_fps;
uint64_t test_focus_since;

static uint8_t g_fps_page[4096] __attribute__((aligned(4096)));
uint8_t *dm_fps_state = g_fps_page;   // strong override of hle_nvn.c weak dm_fps_state

static _Atomic int test_thermal, test_low_power;
int dm_thermal_now(void) { return atomic_load(&test_thermal); }
int dm_low_power_now(void) { return atomic_load(&test_low_power); }

@interface FakeLinkUpdateW36 : NSObject
@property id<CAMetalDrawable> drawable;
@property CFTimeInterval targetPresentationTimestamp;
@property CFTimeInterval targetTimestamp;
@end
@implementation FakeLinkUpdateW36
@end

static CAMetalLayer *g_test_layer;
void *front_metal_layer(void) { return (__bridge void *)g_test_layer; }
module_t *module_of(const void *p) { (void)p; return NULL; }
module_t *g_mod; int g_nmod;
void svc_thread_dump(void) {}
uint64_t now_ns(void) { return bp_now(); }

static void *nvn_entry(const char *name) {
    unsigned long sz;
    const struct { const char *name; void *fn; } *im = (void *)getsectiondata(&_mh_execute_header, "__DATA", "swnvn", &sz);
    for (unsigned long i = 0; im && i < sz / sizeof *im; i++) {
        if (!strcmp(im[i].name, name)) return im[i].fn;
    }
    return NULL;
}
#define P(name) ((NVNT_##name)nvn_entry(#name))

static int checks, failed;
#define CHECK(c, label) do { checks++; if (!(c)) { failed++; fprintf(stderr, "FAIL: %s\n", label); } else printf("ok: %s\n", label); } while (0)

enum { OW = 960, OH = 540, DRS_W = 640, DRS_H = 360, SQ = 64 };

static tex_t make_tex(uint64_t serial, unsigned w, unsigned h, int format) {
    tex_t t = {.magic = MAGIC('T', 'E', 'X', 0), .serial = serial, .off = serial << 24};
    t.d = (nvn_texdesc){.target = NVN_TEXTURE_TARGET_2D, .format = format, .width = w, .height = h, .depth = 1, .levels = 1, .samples = 1, .flags = NVN_TEXTURE_FLAGS_IMAGE};
    nvn_tex_layout(&t.d, &t.L);
    return t;
}

static void upload_tex(id<MTLTexture> t, const void *p, NSUInteger bpp) {
    NSUInteger row = t.width * bpp, n = row * t.height;
    static id<MTLBuffer> sb;
    if (!sb || sb.length < n) {
        if (sb) { res_remove(sb); res_commit(); }
        sb = [g_dev newBufferWithLength:n options:MTLResourceStorageModeShared];
    }
    memcpy(sb.contents, p, n);
    @autoreleasepool {
        T4 *cb = t4_begin(); id<MTL4ComputeCommandEncoder> e = t4_copy(cb); t4_use(cb, sb); t4_use(cb, t);
        [e copyFromBuffer:sb sourceOffset:0 sourceBytesPerRow:row sourceBytesPerImage:n sourceSize:MTLSizeMake(t.width, t.height, 1) toTexture:t destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
        t4_end(cb, e); t4_wait(cb);
    }
}

static inline uint8_t srgb_u8(float lin) {
    if (lin <= 0.0f) return 0;
    if (lin >= 1.0f) return 255;
    float s = lin <= 0.0031308f ? lin * 12.92f : 1.055f * powf(lin, 1.0f / 2.4f) - 0.055f;
    int v = (int)lrintf(s * 255.0f);
    return (uint8_t)(v < 0 ? 0 : v > 255 ? 255 : v);
}

static void draw_moving_scene(float fx, float fy, id<MTLTexture> win, id<MTLTexture> dep) {
    static uint8_t *wbuf; static float *dbuf;
    if (!wbuf) { wbuf = malloc((size_t)OW * OH * 4); dbuf = malloc((size_t)OW * OH * 4); }
    int ix = (int)floorf(fx), iy = (int)floorf(fy);
    for (int j = 0; j < OH; j++) {
        for (int i = 0; i < OW; i++) {
            int in_sq = i >= ix && i < ix + SQ && j >= iy && j < iy + SQ;
            uint8_t *q = wbuf + 4 * (j * OW + i);
            if (in_sq) {
                int lx = i - ix, ly = j - iy;
                float pat = ((((lx >> 3) ^ (ly >> 3)) & 1) ? 0.96f : 0.70f);
                q[0] = srgb_u8(pat); q[1] = srgb_u8(0.05f); q[2] = srgb_u8(0.05f); q[3] = 255;
            } else {
                float wave = 0.16f * sinf((float)i * 0.07f + (float)j * 0.04f);
                uint8_t g = srgb_u8(0.28f + wave);
                q[0] = g; q[1] = g; q[2] = g; q[3] = 255;
            }
            if (i < DRS_W && j < DRS_H) {
                int sx = (i * OW) / DRS_W, sy = (j * OH) / DRS_H;
                int din = sx >= ix && sx < ix + SQ && sy >= iy && sy < iy + SQ;
                dbuf[j * OW + i] = din ? 0.5f : 0.0f;
            } else {
                dbuf[j * OW + i] = 0.99f;
            }
        }
    }
    upload_tex(win, wbuf, 4);
    upload_tex(dep, dbuf, 4);
}

static CAMetalLayer *offscreen_layer(void) {
    CAMetalLayer *l = [CAMetalLayer layer];
    l.device = g_dev; l.pixelFormat = MTLPixelFormatBGRA8Unorm; l.framebufferOnly = NO; l.drawableSize = CGSizeMake(OW, OH);
    return l;
}

static id<CAMetalDrawable> next_dr(void) {
    static CAMetalLayer *ls[4]; static int k;
    CAMetalLayer *l = ls[k % 4];
    if (!l) { l = ls[k % 4] = offscreen_layer(); [g_q4 addResidencySet:l.residencySet]; }
    k++;
    return [l nextDrawable];
}

static NvMetalDisplayLinkDelegate *g_delegate;
static double g_ts;

static id<CAMetalDrawable> step_tick_ex(double hz, double deadline_lead_sec) {
    id<CAMetalDrawable> dr = next_dr();
    FakeLinkUpdateW36 *u = [FakeLinkUpdateW36 new];
    u.drawable = dr;
    g_ts += 1.0 / hz;
    u.targetPresentationTimestamp = g_ts;
    u.targetTimestamp = deadline_lead_sec > 0 ? CACurrentMediaTime() + deadline_lead_sec : 0;
    @autoreleasepool { [g_delegate metalDisplayLink:(CAMetalDisplayLink *)(id)u needsUpdate:(CAMetalDisplayLinkUpdate *)u]; }
    return dr;
}

static void settle(void) {
    pthread_mutex_lock(&g_pq_mu);
    struct timespec ts; clock_gettime(CLOCK_REALTIME, &ts); ts.tv_sec += 5;
    while (g_pq_inflight && pthread_cond_timedwait(&g_pq_cv, &g_pq_mu, &ts) != ETIMEDOUT) {}
    pthread_mutex_unlock(&g_pq_mu);
}

static void measure_drawable(id<MTLTexture> t, double *cx, double *cy, double *nred) {
    NSUInteger row = (t.width * 4 + 255) & ~(NSUInteger)255;
    NSUInteger sz = row * t.height;
    id<MTLBuffer> b = [g_dev newBufferWithLength:sz options:MTLResourceStorageModeShared];
    T4 *cb = t4_begin(); id<MTL4ComputeCommandEncoder> e = t4_copy(cb); t4_use(cb, t); t4_use(cb, b);
    [e copyFromTexture:t sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(t.width, t.height, 1) toBuffer:b destinationOffset:0 destinationBytesPerRow:row destinationBytesPerImage:sz];
    t4_end(cb, e); t4_wait(cb);
    const uint8_t *p = b.contents;
    double sx = 0, sy = 0, c = 0;
    for (NSUInteger j = 0; j < t.height; j++) {
        const uint8_t *r = p + j * row;
        for (NSUInteger i = 0; i < t.width; i++) {
            const uint8_t *q = r + 4 * i;
            if (q[2] > 120 && q[1] < 80) { sx += i; sy += j; c++; }
        }
    }
    if (nred) *nred = c;
    if (cx) *cx = c ? sx / c + 0.5 : -1;
    if (cy) *cy = c ? sy / c + 0.5 : -1;
}

static int interp_state(void) {
    os_unfair_lock_lock(&g_fg_lk);
    int st = g_fg_fi.state;
    os_unfair_lock_unlock(&g_fg_lk);
    return st;
}

int main(void) { @autoreleasepool {
    alarm(180); setbuf(stdout, NULL);
    setenv("DM_FRAMEGEN", "1", 1);
    unsetenv("DM_FRAMEGEN_MOTION");      // Group 2: Host GPU ME + Core AI ML must work without DM_FRAMEGEN_MOTION=zero
    unsetenv("DM_FRAMEGEN_MODE");        // Group 2: unset DM_FRAMEGEN_MODE must default to 120 when profile allows
    unsetenv("DM_FRAMEGEN_120");
    unsetenv("DM_FRAMEGEN_ECO");
    unsetenv("DM_FRAMEGEN_HOST_MOTION"); // defaults to 1
    unsetenv("DM_FPS");                  // let mtl_fps_target() follow hle_nvn.c nvn_game_fps()
    unsetenv("DM_FPS_TARGET");
    unsetenv("DM_PRESENT_HZ");           // let present_cfg() pick fstep_hz() == 120 for FRAME_STEP_120
    unsetenv("DM_PRESENT_INTERVAL");
    unsetenv("DM_PRESENT_LINK");         // keep g_present_link_env == 0 so link_sync() can promote to 120 Hz
    setenv("DM_PRESENT_REPEAT", "0", 1);
    setenv("DM_PRESENT_TRIM", "0", 1);
    setenv("DM_PRESENT_SNAP", "0", 1);
    setenv("DM_PRESENT_SHARPEN", "0", 1);
    setenv("DM_PRESENT_UPSCALE", "off", 1);
    setenv("DM_POST_AA", "off", 1);
    setenv("DM_PSO_PREPARE", "0", 1);
    setenv("DM_RT", "0", 1);
    unsetenv("DM_PRESET");

    mtl_init();
    if (!fg_supported()) {
        printf("t_w36_framegen_120hz: no Metal 4 MetalFX frame interpolator on %s; skipped\n", g_dev.name.UTF8String);
        return 0;
    }

    // ---- Group 1: FRAME_STEP_120 + nvnWindowInitialize / nvnWindowSetPresentInterval / present_period normalization ----
    {
        memset(g_fps_page, 0, sizeof g_fps_page);
        *(uint32_t *)(g_fps_page + FSTEP_UNIT_OFF) = 120;
        nvn_fstep_target_put(g_fps_page, 60.0f);

        NVNwindowBuilder wb; NVNwindow win_nvn;
        memset(&wb, 0, sizeof wb); memset(&win_nvn, 0, sizeof win_nvn);
        P(nvnWindowBuilderSetDefaults)(&wb);
        P(nvnWindowBuilderSetPresentInterval)(&wb, 2);
        NVNboolean ok_init = P(nvnWindowInitialize)(&win_nvn, &wb);   // o->tex[0] == NULL: must not crash or fault
        CHECK(ok_init && nvn_game_present_itv() == 1 && mtl_fps_target() == 60,
              "Group 1a: FRAME_STEP_120 nvnWindowInitialize(interval=2) normalizes nvn_game_present_itv() to 1 at 60 fps cap");

        P(nvnWindowSetPresentInterval)(&win_nvn, 2);
        CHECK(nvn_game_present_itv() == 1,
              "Group 1b: FRAME_STEP_120 nvnWindowSetPresentInterval(w, 2) keeps nvn_game_present_itv() == 1 at 60 fps cap");

        int acq_idx = -1;
        P(nvnWindowAcquireTexture)(&win_nvn, NULL, &acq_idx);   // triggers present_period(o) in hle_nvn.c
        CHECK(nvn_game_present_itv() == 1 && mtl_fps_target() == 60,
              "Group 1c: FRAME_STEP_120 present_period() normalizes 120 Hz tick itv=2 to 60 Hz vsync itv=1 at 60 fps");

        nvn_fstep_target_put(g_fps_page, 30.0f);
        P(nvnWindowSetPresentInterval)(&win_nvn, 2);
        int itv_set_30 = nvn_game_present_itv();
        P(nvnWindowAcquireTexture)(&win_nvn, NULL, &acq_idx);
        int itv_per_30 = nvn_game_present_itv();
        CHECK(itv_set_30 == 2 && itv_per_30 == 2 && mtl_fps_target() == 30,
              "Group 1d: FRAME_STEP_120 reports nvn_game_present_itv() == 2 at 30 fps cap across SetPresentInterval and present_period");

        nvn_fstep_target_put(g_fps_page, 60.0f);
        P(nvnWindowSetPresentInterval)(&win_nvn, 2);
        P(nvnWindowAcquireTexture)(&win_nvn, NULL, &acq_idx);
        CHECK(nvn_game_present_itv() == 1 && mtl_fps_target() == 60,
              "Group 1e: FRAME_STEP_120 returns to nvn_game_present_itv() == 1 when cap returns to 60 fps");
        P(nvnWindowFinalize)(&win_nvn);
    }

    // ---- Group 2: End-to-end 60->120 ProMotion without DM_FRAMEGEN_MOTION=zero or DM_FRAMEGEN_MODE set ----
    test_screen_hz = 120;
    g_test_layer = offscreen_layer();
    mtl_present_layer(OW, OH);
    g_dm_present_link = 1; g_link_started = 1; g_link_owns_layer = 1;
    g_delegate = [NvMetalDisplayLinkDelegate new];
    g_ts = CACurrentMediaTime() + 1.0;

    __block tex_t win = make_tex(99961, OW, OH, NVN_FORMAT_RGBA8_SRGB);
    __block tex_t dep = make_tex(99962, OW, OH, NVN_FORMAT_DEPTH32F);
    mtl_tex_init(&win); mtl_tex_init(&dep);

    static const NSUInteger drs_rect[4] = {0, 0, DRS_W, DRS_H};
    const int expect_default_120 = fg_mode_default_120();
    if (!expect_default_120) {
        CHECK(!fg_120_on(), "Group 2 (30-fps profile): unset DM_FRAMEGEN_MODE defaults to 60 mode");
        setenv("DM_FRAMEGEN_MODE", "120", 1);
        atomic_store(&g_fg_preset_at, 0);
    }
    CHECK(fg_on() && fg_120_on() && fg_host_motion_on() && !fg_motion_zero(),
          "Group 2a: 60->120 ProMotion + Host GPU ME active without DM_FRAMEGEN_MOTION=zero or DM_FRAMEGEN_MODE");

    id<CAMetalDrawable> (^submit_frame)(double, double, double, float, float, uint64_t *, id<CAMetalDrawable> *) =
        ^id<CAMetalDrawable>(double per, double tick_hz, double deadline_lead, float sx, float sy, uint64_t *tk_out, id<CAMetalDrawable> *second) {
        atomic_fetch_add(&g_cur_frame, 1);
        draw_moving_scene(sx, sy, tex_mtl(&win), tex_mtl(&dep));
        id<MTLTexture> dt = tex_mtl(&dep);
        fg_depth_seen(dt, 1, 0.0);
        fg_depth_pass_end(dt, 140, drs_rect);
        uint64_t copy_ev = 0;
        uint64_t tk = present_enqueue(&win, per, NULL, &copy_ev);
        if (copy_ev) snap_commit_wait(copy_ev);
        if (tk_out) *tk_out = tk;
        id<CAMetalDrawable> a = step_tick_ex(tick_hz, deadline_lead);
        id<CAMetalDrawable> b = step_tick_ex(tick_hz, deadline_lead);
        settle();
        if (second) *second = b;
        return a;
    };

    const double per60 = 1.0 / 60.0;
    id<CAMetalDrawable> d0 = nil, d1 = nil;
    uint64_t tk = 0;
    float bx = 180.0f, by = 140.0f;
    const float dx = 28.0f, dy = 14.0f;

    // Frame 0 captures via fg_capture_present (without DM_FRAMEGEN_MOTION=zero); Frame 1's link_sync() promotes g_link_mode -> 2
    d0 = submit_frame(per60, 60.0, 0.008, bx, by, &tk, &d1);
    CHECK(atomic_load(&g_fg_captured) == 1 && atomic_load(&g_fg_cap_v) >= 1,
          "Group 2b: fg_capture_present captures depth without DM_FRAMEGEN_MOTION=zero");

    // Promote link to 120 Hz on frame 1 and build MetalFX interpolator
    g_link_hold_until = 0;
    d0 = submit_frame(per60, 120.0, 0.008, bx + dx, by + dy, &tk, &d1);
    CHECK(g_link_mode == 2, "Group 2c: link_sync() promotes display link to 120 Hz (g_link_mode == 2)");
    for (int i = 0; i < 500 && interp_state() < 2; i++) usleep(10000);
    CHECK(interp_state() == 2, "Group 2d: MetalFX frame interpolator created for 60->120 ProMotion path");

    // Run 6 moving frames at 1/60 s on 120 Hz ticks (past MetalFX 3-frame warm-up)
    uint64_t gen_start = g_fg_gate.gen;
    float cur_x = bx + dx, cur_y = by + dy;
    for (int step = 0; step < 6; step++) {
        cur_x += dx; cur_y += dy;
        if (step == 5) {
            memset(g_fg_now_n, 0, sizeof g_fg_now_n);
            g_fg_now_t = now_ns() - 1000000001ull;
        }
        d0 = submit_frame(per60, 120.0, 0.008, cur_x, cur_y, &tk, &d1);
    }
    double gcx = 0, gcy = 0, gnred = 0, fcx = 0, fcy = 0, fnred = 0;
    measure_drawable(d0.texture, &gcx, &gcy, &gnred);
    measure_drawable(d1.texture, &fcx, &fcy, &fnred);
    double mid_x = (double)cur_x - (double)dx / 2.0 + (double)SQ / 2.0;
    double mid_y = (double)cur_y - (double)dy / 2.0 + (double)SQ / 2.0;
    double shift_sec = mtl_presented_shift(tk);
    int why_120 = mtl_framegen_why();
    const char *why_120_str = front_setting_framegen_why(why_120, 1, "Mac");
    printf("Group 2 (60->120): gen_delta=%llu g=(%.1f,%.1f) mid=(%.1f,%.1f) f=(%.1f,%.1f) shift=%.6f why=%d (%s)\n",
           (unsigned long long)(g_fg_gate.gen - gen_start), gcx, gcy, mid_x, mid_y, fcx, fcy, shift_sec, why_120, why_120_str ? why_120_str : "(null)");
    CHECK(g_fg_gate.gen - gen_start >= 5 && fabs(gcx - mid_x) <= 4.0 && fabs(gcy - mid_y) <= 4.0 && gnred >= SQ * SQ * 0.6 &&
          fabs(fcx - (cur_x + SQ / 2.0)) <= 2.0 && fabs(fcy - (cur_y + SQ / 2.0)) <= 2.0,
          "Group 2e: G + F generated at 1/120 s ticks with midpoint tracking and exact F position");
    CHECK(fabs(shift_sec - (1.0 / 120.0)) < 1e-9,
          "Group 2f: mtl_presented_shift() records 1/120 s shift on 120 Hz ProMotion link");
    CHECK(why_120 == DM_FG_WORKING_120 && why_120_str && !strcmp(why_120_str, "On: 120 pictures a second"),
          "Group 2g: mtl_framegen_why() == DM_FG_WORKING_120 -> \"On: 120 pictures a second\"");

    // ---- Group 3: Live DM_FRAMEGEN_MODE switching (60 -> 120 -> eco -> 120), < 120 Hz screen, interval drop ----
    {
        int fixed_rate = !DM_GAME_FPS_TARGET && !DM_GAME_PRESENT_CHOICE;
        setenv("DM_FRAMEGEN_MODE", "60", 1);
        atomic_store(&g_fg_preset_at, 0);
        link_sync();
        if (fixed_rate) {
            CHECK(fg_120_on() == 1 && !fg_eco_on() && g_link_mode == 2,
                  "Group 3a (fixed-rate profile): live DM_FRAMEGEN_MODE=60 preserves 60->120 ProMotion");
        } else {
            CHECK(fg_120_on() == 0 && !fg_eco_on() && g_link_mode == 1,
                  "Group 3a: live DM_FRAMEGEN_MODE=60 disables 60->120 ProMotion and returns link to 60 Hz");
        }

        setenv("DM_FRAMEGEN_MODE", "120", 1);
        atomic_store(&g_fg_preset_at, 0);
        link_sync();
        CHECK(fg_120_on() == 1 && !fg_eco_on() && g_link_mode == 2,
              "Group 3b: live DM_FRAMEGEN_MODE=120 re-enables 60->120 ProMotion and promotes link to 120 Hz");

        setenv("DM_FRAMEGEN_MODE", "eco", 1);
        atomic_store(&g_fg_preset_at, 0);
        link_sync();
        CHECK(fg_120_on() == 0 && fg_eco_on() == 1 && g_link_mode == 1,
              "Group 3c: live DM_FRAMEGEN_MODE=eco disables 120 Hz, enables Eco-60, and returns link to 60 Hz");

        setenv("DM_FRAMEGEN_MODE", "120", 1);
        atomic_store(&g_fg_preset_at, 0);
        link_sync();
        CHECK(fg_120_on() == 1 && !fg_eco_on() && g_link_mode == 2,
              "Group 3d: live DM_FRAMEGEN_MODE=120 restores 60->120 ProMotion and disables Eco-60");

        // < 120 Hz display -> DM_FG_SCREEN_120
        test_screen_hz = 60;
        link_sync();
        g_link_hold_until = 0;
        memset(g_fg_now_n, 0, sizeof g_fg_now_n);
        g_fg_now_t = now_ns() - 1000000001ull;
        cur_x = 180.0f; cur_y = 140.0f;
        d0 = submit_frame(per60, 60.0, 0.008, cur_x, cur_y, &tk, &d1);
        int why_scr = mtl_framegen_why();
        const char *why_scr_str = front_setting_framegen_why(why_scr, 1, "Mac");
        CHECK(g_link_mode == 1 && why_scr == DM_FG_SCREEN_120 && why_scr_str && !strcmp(why_scr_str, "Waiting: needs a 120 Hz screen"),
              "Group 3e: < 120 Hz display reports DM_FG_SCREEN_120 -> \"Waiting: needs a 120 Hz screen\"");

        // Restore 120 Hz display and trigger uneven period (2/60 s = 4 ticks of 120 Hz -> FG_PERIOD -> DM_FG_UNEVEN_120)
        test_screen_hz = 120;
        link_sync();
        g_link_hold_until = 0;
        memset(g_fg_now_n, 0, sizeof g_fg_now_n);
        g_fg_now_t = now_ns() - 1000000001ull;
        cur_x += dx; cur_y += dy;
        d0 = submit_frame(2.0 / 60.0, 120.0, 0.008, cur_x, cur_y, &tk, &d1);
        int why_un = mtl_framegen_why();
        const char *why_un_str = front_setting_framegen_why(why_un, 1, "Mac");
        CHECK(why_un == DM_FG_UNEVEN_120 && why_un_str && !strcmp(why_un_str, "Waiting: the game isn't steady at 60 fps"),
              "Group 3f: period drop at 60 fps reports DM_FG_UNEVEN_120 -> \"Waiting: the game isn't steady at 60 fps\"");

        // Also check FG_FPS when game interval drops to 2 at 60 fps target -> DM_FG_UNEVEN_120
        atomic_store(&g_fg_now, FG_FPS);
        CHECK(mtl_framegen_why() == DM_FG_UNEVEN_120,
              "Group 3g: FG_FPS with want_120 active reports DM_FG_UNEVEN_120");
    }

    // ---- Group 4: 120 Hz tight-deadline Core AI ML guard & 120 Hz shown/paced outlier thresholds ----
    {
        g_link_hold_until = 0;
        cur_x = 180.0f; cur_y = 140.0f;
        // 2 warm-up moving frames so me_have_prev == 1 and g_fg_me_prev_still == 0
        for (int i = 0; i < 2; i++) {
            cur_x += dx; cur_y += dy;
            d0 = submit_frame(per60, 120.0, 0.008, cur_x, cur_y, &tk, &d1);
        }

        // Comfortable deadline (+8 ms): Core AI ML runs normally
        uint64_t ml0 = atomic_load(&g_fg_ml_runs);
        uint64_t dl0 = atomic_load(&g_fg_ml_deadline_skips);
        uint64_t gen0 = g_fg_gate.gen;
        for (int i = 0; i < 2; i++) {
            cur_x += dx; cur_y += dy;
            d0 = submit_frame(per60, 120.0, 0.008, cur_x, cur_y, &tk, &d1);
        }
        uint64_t ml1 = atomic_load(&g_fg_ml_runs);
        uint64_t dl1 = atomic_load(&g_fg_ml_deadline_skips);
        uint64_t gen1 = g_fg_gate.gen;
        printf("Group 4a (+8 ms deadline): ml_delta=%llu dl_skips=%llu gen_delta=%llu\n",
               (unsigned long long)(ml1 - ml0), (unsigned long long)(dl1 - dl0), (unsigned long long)(gen1 - gen0));
        CHECK((ml1 - ml0) >= 2 && dl1 == dl0 && (gen1 - gen0) >= 2,
              "Group 4a: 120 Hz comfortable deadline (+8 ms) runs Core AI ML (g_fg_ml_runs++, 0 deadline skips)");

        // Tight deadline (+0.5 ms < 2.0 ms): Core AI ML skipped, fast L1 block-match ME still generates valid G
        uint64_t me0 = atomic_load(&g_fg_me_runs);
        for (int i = 0; i < 2; i++) {
            cur_x += dx; cur_y += dy;
            d0 = submit_frame(per60, 120.0, 0.0005, cur_x, cur_y, &tk, &d1);
        }
        uint64_t ml2 = atomic_load(&g_fg_ml_runs);
        uint64_t dl2 = atomic_load(&g_fg_ml_deadline_skips);
        uint64_t me1 = atomic_load(&g_fg_me_runs);
        uint64_t gen2 = g_fg_gate.gen;
        double tcx = 0, tcy = 0, tnred = 0;
        measure_drawable(d0.texture, &tcx, &tcy, &tnred);
        double tmid_x = (double)cur_x - (double)dx / 2.0 + (double)SQ / 2.0;
        double tmid_y = (double)cur_y - (double)dy / 2.0 + (double)SQ / 2.0;
        printf("Group 4b (+0.5 ms deadline): ml_delta=%llu dl_skips=%llu me_delta=%llu gen_delta=%llu g=(%.1f,%.1f) mid=(%.1f,%.1f)\n",
               (unsigned long long)(ml2 - ml1), (unsigned long long)(dl2 - dl1), (unsigned long long)(me1 - me0),
               (unsigned long long)(gen2 - gen1), tcx, tcy, tmid_x, tmid_y);
        CHECK((dl2 - dl1) >= 2 && ml2 == ml1 && (me1 - me0) >= 2 && (gen2 - gen1) >= 2 &&
              fabs(tcx - tmid_x) <= 4.5 && fabs(tcy - tmid_y) <= 4.5 && tnred >= SQ * SQ * 0.6,
              "Group 4b: 120 Hz tight deadline (+0.5 ms) skips Core AI ML (g_fg_ml_deadline_skips++) and generates valid G via fast L1 ME");

        // 120 Hz vs 60 Hz fg_shown_line / fg_paced_line outlier thresholds (12.5 ms / 4 ms vs 25 ms / 8 ms)
        os_unfair_lock_lock(&g_fg_shown_lk);
        g_fg_shown_n = 0; g_fg_paced_n = 0;
        g_fg_shown_lost[0] = g_fg_shown_lost[1] = 0;
        os_unfair_lock_unlock(&g_fg_shown_lk);
        static const double dt_ms[5] = { 8.33, 8.33, 15.0, 6.0, 3.0 };
        double ts = 100.0;
        fg_shown(ts, 0);
        fg_paced(ts, ts - 0.001, 0);
        for (int i = 0; i < 5; i++) {
            ts += dt_ms[i] / 1e3;
            fg_shown(ts, i & 1);
            fg_paced(ts, ts - 0.001, i & 1);
        }
        char shown120[400], paced120[400], shown60[400], paced60[400];
        g_link_mode = 2;
        fg_shown_line(shown120, sizeof shown120);
        fg_paced_line(paced120, sizeof paced120);
        g_link_mode = 1;
        fg_shown_line(shown60, sizeof shown60);
        fg_paced_line(paced60, sizeof paced60);
        printf("Group 4c (120 Hz diag): %s | %s\n", shown120, paced120);
        printf("Group 4c (60 Hz diag):  %s | %s\n", shown60, paced60);
        CHECK(strstr(shown120, "1 over 12.5 ms, 1 under 4 ms") != NULL && strstr(paced120, "1 over 12.5 ms") != NULL,
              "Group 4c: 120 Hz fg_shown_line / fg_paced_line use 12.5 ms / 4 ms outlier thresholds");
        CHECK(strstr(shown60, "0 over 25 ms, 2 under 8 ms") != NULL && strstr(paced60, "0 over 25 ms") != NULL,
              "Group 4d: 60 Hz fg_shown_line / fg_paced_line preserve exact 25 ms / 8 ms outlier thresholds");
    }

    // ---- Group 5: DRS covering interpolator cache, trim/resume cache reuse, and upward DRS staircase cap ----
    {
        g_link_mode = 2;
        g_link_hold_until = 0;

        id<CAMetalDrawable> (^submit_drs)(NSUInteger, NSUInteger, float, float, id<CAMetalDrawable> *) =
            ^id<CAMetalDrawable>(NSUInteger rw, NSUInteger rh, float sx, float sy, id<CAMetalDrawable> *second) {
            id<CAMetalDrawable> a = nil, b = nil;
            @autoreleasepool {
                NSUInteger rect[4] = {0, 0, rw, rh};
                atomic_fetch_add(&g_cur_frame, 1);
                draw_moving_scene(sx, sy, tex_mtl(&win), tex_mtl(&dep));
                mtl_sub_begin();
                mtl_wait(mtl_sub_commit(), 5000000000ull);
                id<MTLTexture> dt = tex_mtl(&dep);
                fg_depth_seen(dt, 1, 0.0);
                fg_depth_pass_end(dt, 140, rect);
                uint64_t copy_ev = 0;
                present_enqueue(&win, per60, NULL, &copy_ev);
                if (copy_ev) snap_commit_wait(copy_ev);
                a = step_tick_ex(120.0, 0.008);
                b = step_tick_ex(120.0, 0.008);
                settle();
            }
            if (second) *second = b;
            return a;
        };

        uint64_t cr0 = atomic_load(&g_fg_fi_created);
        // Step up once from 640x360 -> 704x396 (creates 1 covering interpolator for <= 704x396)
        cur_x = 120.0f; cur_y = 110.0f;
        for (int i = 0; i < 4; i++) {
            cur_x += dx; cur_y += dy;
            d0 = submit_drs(704, 396, cur_x, cur_y, &d1);
            for (int w = 0; w < 200 && interp_state() == 1; w++) usleep(10000);
        }
        uint64_t cr1 = atomic_load(&g_fg_fi_created);
        uint64_t key1 = g_fg_gate.why[FG_KEY];
        uint64_t cov1 = atomic_load(&g_fg_fi_cover_hits);
        uint64_t gen1 = g_fg_gate.gen;
        double fp1 = phys_footprint_mb();

        // Oscillate 24 frames across 6 Bananza-style DRS sizes <= 704x396 without recreating fi or dropping frames
        static const NSUInteger drs_seq[6][2] = {
            {704, 396}, {640, 360}, {576, 324}, {544, 306}, {512, 288}, {480, 270}
        };
        cur_x = 120.0f; cur_y = 100.0f;
        for (int i = 0; i < 24; i++) {
            NSUInteger rw = drs_seq[i % 6][0], rh = drs_seq[i % 6][1];
            cur_x += 12.0f; cur_y += 6.0f;
            if (cur_x > 740.0f) { cur_x = 140.0f; cur_y = 110.0f; }
            d0 = submit_drs(rw, rh, cur_x, cur_y, &d1);
        }
        uint64_t cr2 = atomic_load(&g_fg_fi_created);
        uint64_t key2 = g_fg_gate.why[FG_KEY];
        uint64_t cov2 = atomic_load(&g_fg_fi_cover_hits);
        uint64_t gen2 = g_fg_gate.gen;
        double fp2 = phys_footprint_mb();
        printf("Group 5a (DRS 6-size oscillation x24): created=%llu->%llu->%llu cover_hits=+%llu fg_key=+%llu gen=+%llu phys=%.1f->%.1f MB (delta=%.1f MB)\n",
               (unsigned long long)cr0, (unsigned long long)cr1, (unsigned long long)cr2,
               (unsigned long long)(cov2 - cov1), (unsigned long long)(key2 - key1),
               (unsigned long long)(gen2 - gen1), fp1, fp2, fp2 - fp1);
        CHECK(cr1 == cr0 + 1 && cr2 == cr1 && (cov2 - cov1) >= 18 && key2 == key1 && (gen2 - gen1) >= 22 && (fp2 - fp1) < 32.0,
              "Group 5a: 24-frame 6-size DRS oscillation creates 0 extra interpolators, 0 FG_KEY drops, and flat footprint (< 32 MB)");

        // Trim/resume cycles reuse cached interpolator with 0 creations and flat footprint
        uint64_t hits0 = atomic_load(&g_fg_fi_cache_hits);
        double fp_trim0 = phys_footprint_mb();
        for (int c = 0; c < 3; c++) {
            settle();
            fg_trim(3, g_fence);
            for (int f = 0; f < 3; f++) {
                cur_x += 10.0f; cur_y += 4.0f;
                if (cur_x > 740.0f) { cur_x = 140.0f; cur_y = 110.0f; }
                d0 = submit_drs(576, 324, cur_x, cur_y, &d1);
            }
        }
        uint64_t cr3 = atomic_load(&g_fg_fi_created);
        uint64_t hits1 = atomic_load(&g_fg_fi_cache_hits);
        double fp_trim1 = phys_footprint_mb();
        printf("Group 5b (3x fg_trim(3) + resume): created=+%llu cache_hits=+%llu phys=%.1f->%.1f MB (delta=%.1f MB)\n",
               (unsigned long long)(cr3 - cr2), (unsigned long long)(hits1 - hits0), fp_trim0, fp_trim1, fp_trim1 - fp_trim0);
        CHECK(cr3 == cr2 && (hits1 - hits0) >= 3 && (fp_trim1 - fp_trim0) < 24.0,
              "Group 5b: fg_trim(3) + resume reuses cached interpolator (0 recreations, flat footprint)");

        // Upward DRS staircase cap: 3rd upward DRS step (768x432) caps at output size (960x540) so 832x468 & 960x540 need 0 more builds
        static const NSUInteger ramp[3][2] = { {768, 432}, {832, 468}, {960, 540} };
        for (int r = 0; r < 3; r++) {
            for (int f = 0; f < 3; f++) {
                cur_x += 10.0f; cur_y += 4.0f;
                if (cur_x > 740.0f) { cur_x = 140.0f; cur_y = 110.0f; }
                d0 = submit_drs(ramp[r][0], ramp[r][1], cur_x, cur_y, &d1);
                for (int w = 0; w < 200 && interp_state() == 1; w++) usleep(10000);
            }
        }
        uint64_t cr4 = atomic_load(&g_fg_fi_created);
        os_unfair_lock_lock(&g_fg_lk);
        NSUInteger cap_w = g_fg_fi.key[5], cap_h = g_fg_fi.key[6];
        os_unfair_lock_unlock(&g_fg_lk);
        printf("Group 5c (upward DRS staircase 768->832->960): created=+%llu active_in=%lux%lu\n",
               (unsigned long long)(cr4 - cr3), (unsigned long)cap_w, (unsigned long)cap_h);
        CHECK((cr4 - cr3) == 1 && cap_w == OW && cap_h == OH,
              "Group 5c: 3rd upward DRS step caps descriptor at output size (960x540) with 0 further builds");
    }

    settle();
    fg_trim(3, g_fence);
    printf("t_w36_framegen_120hz (encoding thread %s): %d checks, %d failed\n", rec_on() ? "on" : "off", checks, failed);
    return failed != 0;
}}
