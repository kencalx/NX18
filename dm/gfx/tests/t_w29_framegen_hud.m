// Wave 29 Track B: FrameGen static-HUD ghosting guard, FP16 half texture diet, and inline scene-cut verdict
// (eliminating fg_me_finalize_cut dispatch + GPU barrier).
// Structured after t_w28_framegen_perf.m for live Apple Silicon verification under MTL_DEBUG_LAYER=1
// (with both DM_NVN_ENC_THREAD=0 and DM_NVN_ENC_THREAD=1).
// Verified:
//   1. Static HUD over panning textured 3D background (with uniform depth, matching Switch 1 post-3D 2D HUD):
//      - Background motion vectors in g_fg_me_mot track the pan (mean |vx| >= 10.0 px).
//      - Stationary bright white HUD pixels in g_fg_me_mot are pinned to zero (mean |v| <= 0.5 px, >= 90% < 0.25 px).
//      - Generated frame G keeps stationary HUD pixels crisp at their exact coordinates (matching real frame F).
//   2. Moving foreground textured square regression guard (proving HUD guard never falsely pins moving objects):
//      - Midpoint accuracy <= 3.5 px on both small (12, -8) and large (40, 20) displacements.
//   3. Hard scene-cut regression guard without fg_me_finalize_cut dispatch:
//      - Inline fg_stat_is_cut + fg_me_refine_l1 thread (0,0) stat->cut write triggers g_fg_me_cuts++, stat->cut == 1,
//        and fg_me_cut_guard outputs clean F(n) with red_px == 0.
#include "../nvn/nvn_mtl.m"
#include "t_mtl4.h"
#include <objc/runtime.h>

int test_focus = 1, test_fullscreen, test_variable_refresh, test_game_fps = 30, test_screen_hz, test_match_fps;
uint64_t test_focus_since;

static _Atomic int test_thermal, test_low_power;
int dm_thermal_now(void) { return atomic_load(&test_thermal); }
int dm_low_power_now(void) { return atomic_load(&test_low_power); }

@interface FakeLinkUpdateW29 : NSObject
@property id<CAMetalDrawable> drawable;
@property CFTimeInterval targetPresentationTimestamp;
@property CFTimeInterval targetTimestamp;
@end
@implementation FakeLinkUpdateW29
@end

static CAMetalLayer *g_test_layer;
void *front_metal_layer(void) { return (__bridge void *)g_test_layer; }
module_t *module_of(const void *p) { (void)p; return NULL; }
module_t *g_mod; int g_nmod;
void svc_thread_dump(void) {}
uint64_t now_ns(void) { return bp_now(); }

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
    id<MTLBuffer> b = [g_dev newBufferWithLength:n options:MTLResourceStorageModeShared];
    memcpy(b.contents, p, n);
    T4 *cb = t4_begin(); id<MTL4ComputeCommandEncoder> e = t4_copy(cb); t4_use(cb, b); t4_use(cb, t);
    [e copyFromBuffer:b sourceOffset:0 sourceBytesPerRow:row sourceBytesPerImage:n sourceSize:MTLSizeMake(t.width, t.height, 1) toTexture:t destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
    t4_end(cb, e); t4_wait(cb);
}

// Stationary bright white 2D HUD pips inside x=[120..260], y=[60..120], even-aligned to the 480x270 L0 grid
// with 38px horizontal pitch (non-colliding with +24px/frame background pan).
static int is_hud_pixel(int i, int j) {
    if (i < 120 || i >= 260 || j < 60 || j >= 120) return 0;
    static const int px[4] = { 124, 162, 200, 238 };
    static const int py[2] = { 66, 96 };
    for (int a = 0; a < 4; a++)
        for (int b = 0; b < 2; b++)
            if (i >= px[a] && i < px[a] + 4 && j >= py[b] && j < py[b] + 4) return 1;
    return 0;
}

static void draw_panning_hud_scene(int shift_x, id<MTLTexture> win, id<MTLTexture> dep) {
    static __fp16 *wbuf; static float *dbuf;
    if (!wbuf) { wbuf = malloc((size_t)OW * OH * 8); dbuf = malloc((size_t)OW * OH * 4); }
    for (int j = 0; j < OH; j++) {
        for (int i = 0; i < OW; i++) {
            __fp16 *q = wbuf + 4 * (j * OW + i);
            if (is_hud_pixel(i, j)) {
                q[0] = (__fp16)1.0f; q[1] = (__fp16)1.0f; q[2] = (__fp16)1.0f; q[3] = (__fp16)1.0f;
            } else {
                int u = i - shift_x;
                int v = j;
                float chk = (((u >> 5) ^ (v >> 5)) & 1) ? 0.64f : 0.08f;
                float wave = 0.08f * sinf((float)u * 0.09f + (float)v * 0.05f) * cosf((float)v * 0.11f - (float)u * 0.04f);
                float fine = (((u >> 3) + (v >> 3)) & 3) == 0 ? 0.08f : -0.04f;
                float lum = chk + wave + fine;
                if (lum < 0.05f) lum = 0.05f;
                else if (lum > 0.74f) lum = 0.74f;
                q[0] = (__fp16)lum; q[1] = (__fp16)lum; q[2] = (__fp16)lum; q[3] = (__fp16)1.0f;
            }
            // Uniform depth across the entire frame: 2D HUD drawn post-3D without writing depth
            dbuf[j * OW + i] = 0.25f;
        }
    }
    upload_tex(win, wbuf, 8);
    upload_tex(dep, dbuf, 4);
}

static void draw_scene_at(int x, int y, id<MTLTexture> win, id<MTLTexture> dep) {
    static __fp16 *wbuf; static float *dbuf;
    if (!wbuf) { wbuf = malloc((size_t)OW * OH * 8); dbuf = malloc((size_t)OW * OH * 4); }
    for (int j = 0; j < OH; j++) {
        for (int i = 0; i < OW; i++) {
            int in = i >= x && i < x + SQ && j >= y && j < y + SQ;
            __fp16 *q = wbuf + 4 * (j * OW + i);
            if (in) {
                int lx = i - x, ly = j - y;
                float pat = (((lx >> 3) ^ (ly >> 3)) & 1) ? 1.0f : 0.72f;
                q[0] = (__fp16)pat; q[1] = (__fp16)0.05f; q[2] = (__fp16)0.05f; q[3] = (__fp16)1.0f;
            } else {
                q[0] = (__fp16)0.10f; q[1] = (__fp16)0.10f; q[2] = (__fp16)0.10f; q[3] = (__fp16)1.0f;
            }
            if (i < DRS_W && j < DRS_H) {
                int sx = (i * OW) / DRS_W, sy = (j * OH) / DRS_H;
                int din = sx >= x && sx < x + SQ && sy >= y && sy < y + SQ;
                dbuf[j * OW + i] = din ? 0.5f : 0.0f;
            } else {
                dbuf[j * OW + i] = 0.99f;
            }
        }
    }
    upload_tex(win, wbuf, 8);
    upload_tex(dep, dbuf, 4);
}

static void draw_cut_scene(id<MTLTexture> win, id<MTLTexture> dep) {
    static __fp16 *wbuf; static float *dbuf;
    if (!wbuf) { wbuf = malloc((size_t)OW * OH * 8); dbuf = malloc((size_t)OW * OH * 4); }
    for (int j = 0; j < OH; j++) {
        for (int i = 0; i < OW; i++) {
            __fp16 *q = wbuf + 4 * (j * OW + i);
            q[0] = (__fp16)0.05f; q[1] = (__fp16)0.85f; q[2] = (__fp16)0.85f; q[3] = (__fp16)1.0f;
            dbuf[j * OW + i] = 0.25f;
        }
    }
    upload_tex(win, wbuf, 8);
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
static int g_tick;

static id<CAMetalDrawable> step_tick(void) {
    id<CAMetalDrawable> dr = next_dr();
    FakeLinkUpdateW29 *u = [FakeLinkUpdateW29 new];
    u.drawable = dr;
    u.targetPresentationTimestamp = g_ts + g_tick++ / 60.0;
    @autoreleasepool { [g_delegate metalDisplayLink:(CAMetalDisplayLink *)(id)u needsUpdate:(CAMetalDisplayLinkUpdate *)u]; }
    return dr;
}

static void settle(void) {
    pthread_mutex_lock(&g_pq_mu);
    struct timespec ts; clock_gettime(CLOCK_REALTIME, &ts); ts.tv_sec += 5;
    while (g_pq_inflight && pthread_cond_timedwait(&g_pq_cv, &g_pq_mu, &ts) != ETIMEDOUT) {}
    pthread_mutex_unlock(&g_pq_mu);
}

static void measure_drawable(id<MTLTexture> t, double *cx, double *cy, double *nred, double *mean_g, double *hud_luma) {
    NSUInteger row = t.width * 4, sz = row * t.height;
    id<MTLBuffer> b = [g_dev newBufferWithLength:sz options:MTLResourceStorageModeShared];
    T4 *cb = t4_begin(); id<MTL4ComputeCommandEncoder> e = t4_copy(cb); t4_use(cb, t); t4_use(cb, b);
    [e copyFromTexture:t sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(t.width, t.height, 1) toBuffer:b destinationOffset:0 destinationBytesPerRow:row destinationBytesPerImage:sz];
    t4_end(cb, e); t4_wait(cb);
    const uint8_t *p = b.contents;
    double sx = 0, sy = 0, c = 0, sg = 0, hl = 0;
    int hn = 0;
    for (NSUInteger j = 0; j < t.height; j++) {
        for (NSUInteger i = 0; i < t.width; i++) {
            const uint8_t *q = p + 4 * (j * t.width + i);   // BGRA8
            sg += q[1];
            if (q[2] > 120 && q[1] < 80) { sx += i; sy += j; c++; }
            if (hud_luma && is_hud_pixel((int)i, (int)j)) {
                hl += 0.299 * (double)q[2] + 0.587 * (double)q[1] + 0.114 * (double)q[0];
                hn++;
            }
        }
    }
    if (nred) *nred = c;
    if (cx) *cx = c ? sx / c + 0.5 : -1;
    if (cy) *cy = c ? sy / c + 0.5 : -1;
    if (mean_g) *mean_g = sg / (double)(t.width * t.height);
    if (hud_luma) *hud_luma = hn > 0 ? hl / (double)hn : 0.0;
}

static void measure_hud_motion(id<MTLTexture> mot, double *bg_mean_vx, double *hud_mean_v, double *hud_pin_frac, int *hud_cnt) {
    NSUInteger w = mot.width, h = mot.height;
    NSUInteger row = (w * 4 + 255) & ~(NSUInteger)255;
    NSUInteger sz = row * h;
    id<MTLBuffer> b = [g_dev newBufferWithLength:sz options:MTLResourceStorageModeShared];
    T4 *cb = t4_begin(); id<MTL4ComputeCommandEncoder> e = t4_copy(cb); t4_use(cb, mot); t4_use(cb, b);
    [e copyFromTexture:mot sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(w, h, 1) toBuffer:b destinationOffset:0 destinationBytesPerRow:row destinationBytesPerImage:sz];
    t4_end(cb, e); t4_wait(cb);
    const uint8_t *p = b.contents;
    double bg_sum = 0.0, hud_sum = 0.0;
    int bg_n = 0, hud_n = 0, hud_pin = 0;
    for (NSUInteger gy = 0; gy < h; gy++) {
        const __fp16 *q = (const __fp16 *)(p + gy * row);
        int oy = (int)(((double)gy + 0.5) / (double)h * (double)OH);
        if (oy >= OH) oy = OH - 1;
        for (NSUInteger gx = 0; gx < w; gx++) {
            int ox = (int)(((double)gx + 0.5) / (double)w * (double)OW);
            if (ox >= OW) ox = OW - 1;
            double vx = (double)q[2 * gx];
            double vy = (double)q[2 * gx + 1];
            if (is_hud_pixel(ox, oy)) {
                double mag = hypot(vx, vy);
                hud_sum += mag;
                if (mag < 0.25) hud_pin++;
                hud_n++;
            } else if (ox >= 400 && ox < 860 && oy >= 200 && oy < 460) {
                bg_sum += fabs(vx);
                bg_n++;
            }
        }
    }
    *bg_mean_vx = bg_n > 0 ? bg_sum / (double)bg_n : 0.0;
    *hud_mean_v = hud_n > 0 ? hud_sum / (double)hud_n : 999.0;
    *hud_pin_frac = hud_n > 0 ? (double)hud_pin / (double)hud_n : 0.0;
    if (hud_cnt) *hud_cnt = hud_n;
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
    setenv("DM_FRAMEGEN_MOTION", "zero", 1);
    setenv("DM_FRAMEGEN_HOST_MOTION", "1", 1);
    setenv("DM_PRESENT_REPEAT", "0", 1);
    setenv("DM_FPS", "30", 1);
    setenv("DM_PRESENT_HZ", "0", 1);
    setenv("DM_PRESENT_TRIM", "0", 1);
    setenv("DM_PRESENT_SNAP", "0", 1);
    setenv("DM_PRESENT_SHARPEN", "0", 1);
    setenv("DM_PRESENT_UPSCALE", "off", 1);
    setenv("DM_POST_AA", "off", 1);
    setenv("DM_PSO_PREPARE", "0", 1);
    unsetenv("DM_PRESET");

    mtl_init();
    if (!fg_supported()) {
        printf("t_w29_framegen_hud: no Metal 4 MetalFX frame interpolator on %s; skipped\n", g_dev.name.UTF8String);
        return 0;
    }

    g_test_layer = offscreen_layer();
    mtl_present_layer(OW, OH);
    g_dm_present_link = 1; g_link_started = 1; g_link_owns_layer = 1;
    g_delegate = [NvMetalDisplayLinkDelegate new];
    g_ts = CACurrentMediaTime() + 1;

    __block tex_t win = make_tex(99001, OW, OH, NVN_FORMAT_RGBA16F);
    __block tex_t dep = make_tex(99002, OW, OH, NVN_FORMAT_DEPTH32F);
    __block tex_t decoy_dep = make_tex(99003, OW, OH, NVN_FORMAT_DEPTH32F);
    mtl_tex_init(&win); mtl_tex_init(&dep); mtl_tex_init(&decoy_dep);

    const double per = 2.0 / 60.0;
    static const NSUInteger drs_rect[4] = {0, 0, DRS_W, DRS_H};
    static const NSUInteger full_rect[4] = {0, 0, OW, OH};

    id<CAMetalDrawable> (^submit_frame)(id<CAMetalDrawable> *) =
        ^id<CAMetalDrawable>(id<CAMetalDrawable> *second) {
        id<MTLTexture> dt = tex_mtl(&dep), ddt = tex_mtl(&decoy_dep);
        fg_depth_seen(dt, 1, 0.0);
        fg_depth_pass_end(dt, 120, drs_rect);
        fg_depth_seen(ddt, 1, 0.0);
        fg_depth_pass_end(ddt, 2, full_rect);
        present_enqueue(&win, per, NULL, NULL);
        id<CAMetalDrawable> a = step_tick();
        *second = step_tick();
        settle();
        return a;
    };

    id<CAMetalDrawable> d0 = nil, d1 = nil;

    // -------------------------------------------------------------------------
    // Case 1: Static HUD over panning 3D textured background (+24 px/frame X)
    // -------------------------------------------------------------------------
    int pan_step = 24;
    for (int k = 0; k < 2; k++) {
        atomic_fetch_add(&g_cur_frame, 1);
        draw_panning_hud_scene(k * pan_step, tex_mtl(&win), tex_mtl(&dep));
        d0 = submit_frame(&d1);
    }
    for (int i = 0; i < 500 && interp_state() < 2; i++) usleep(10000);
    CHECK(interp_state() == 2, "MetalFX interpolator created for Switch 1 DRS capture key");

    for (int k = 2; k <= 6; k++) {
        atomic_fetch_add(&g_cur_frame, 1);
        draw_panning_hud_scene(k * pan_step, tex_mtl(&win), tex_mtl(&dep));
        d0 = submit_frame(&d1);
    }

    CHECK(g_fg_me_mot != nil, "host GPU ME populated g_fg_me_mot (RG16F)");
    double bg_mean_vx = 0.0, hud_mean_v = 999.0, hud_pin_frac = 0.0;
    int hud_cnt = 0;
    if (g_fg_me_mot) measure_hud_motion(g_fg_me_mot, &bg_mean_vx, &hud_mean_v, &hud_pin_frac, &hud_cnt);
    double hud_lum_g = 0.0, hud_lum_f = 0.0;
    measure_drawable(d0.texture, NULL, NULL, NULL, NULL, &hud_lum_g);
    measure_drawable(d1.texture, NULL, NULL, NULL, NULL, &hud_lum_f);
    printf("Case 1 (static HUD over +%d px pan): bg_mean_|vx|=%.2f px, hud_mean_|v|=%.3f px, hud_pinned=%.1f%% (%d px), hud_luma G=%.1f vs F=%.1f, cuts=%llu\n",
           pan_step, bg_mean_vx, hud_mean_v, hud_pin_frac * 100.0, hud_cnt, hud_lum_g, hud_lum_f,
           (unsigned long long)atomic_load(&g_fg_me_cuts));
    CHECK(bg_mean_vx >= 10.0, "background motion vectors track pan (mean |vx| >= 10.0 px)");
    CHECK(hud_cnt > 0 && hud_mean_v <= 0.5 && hud_pin_frac >= 0.90,
          "static HUD motion vectors pinned to zero (mean <= 0.5 px, >= 90% < 0.25 px)");
    CHECK(hud_lum_f >= 230.0 && hud_lum_g >= 200.0 && fabs(hud_lum_g - hud_lum_f) <= 35.0,
          "generated frame G keeps stationary HUD pixels crisp at exact coordinates");
    CHECK(atomic_load(&g_fg_me_cuts) == 0, "panning background + static HUD triggers 0 false scene cuts");

    // -------------------------------------------------------------------------
    // Case 2: Moving foreground square + hard scene cut without fg_me_finalize_cut
    // -------------------------------------------------------------------------
    int sx0 = 200, sy0 = 260, sdx = 12, sdy = -8;
    int k = 0;
    for (k = 0; k <= 7; k++) {
        atomic_fetch_add(&g_cur_frame, 1);
        draw_scene_at(sx0 + k * sdx, sy0 + k * sdy, tex_mtl(&win), tex_mtl(&dep));
        d0 = submit_frame(&d1);
    }
    k--;
    double cx = 0, cy = 0, nred = 0, mg = 0;
    measure_drawable(d0.texture, &cx, &cy, &nred, &mg, NULL);
    double mx = (sx0 + k * sdx) - sdx / 2.0 + SQ / 2.0;
    double my = (sy0 + k * sdy) - sdy / 2.0 + SQ / 2.0;
    printf("Case 2a small disp (12, -8) frame %d: gen (%.1f, %.1f) vs mid (%.1f, %.1f), red=%.0f\n", k, cx, cy, mx, my, nred);
    CHECK(fabs(cx - mx) <= 3.5 && fabs(cy - my) <= 3.5 && nred >= SQ * SQ * 0.6,
          "moving textured square (12, -8) midpoint accuracy <= 3.5 px (no false HUD pinning)");

    int lx0 = 180, ly0 = 140, ldx = 40, ldy = 20;
    for (k = 0; k <= 7; k++) {
        atomic_fetch_add(&g_cur_frame, 1);
        draw_scene_at(lx0 + k * ldx, ly0 + k * ldy, tex_mtl(&win), tex_mtl(&dep));
        d0 = submit_frame(&d1);
    }
    k--;
    measure_drawable(d0.texture, &cx, &cy, &nred, &mg, NULL);
    mx = (lx0 + k * ldx) - ldx / 2.0 + SQ / 2.0;
    my = (ly0 + k * ldy) - ldy / 2.0 + SQ / 2.0;
    printf("Case 2b large disp (40, 20) frame %d: gen (%.1f, %.1f) vs mid (%.1f, %.1f), red=%.0f\n", k, cx, cy, mx, my, nred);
    CHECK(fabs(cx - mx) <= 3.5 && fabs(cy - my) <= 3.5 && nred >= SQ * SQ * 0.6,
          "moving textured square (40, 20) midpoint accuracy <= 3.5 px (no false HUD pinning)");

    // Hard scene cut (verifies inline fg_stat_is_cut + fg_me_refine_l1 thread (0,0) stat->cut write with 4 ME dispatches)
    uint64_t cuts0 = atomic_load(&g_fg_me_cuts);
    int cut_ai = (int)(g_fg_n % 3);
    atomic_fetch_add(&g_cur_frame, 1);
    draw_cut_scene(tex_mtl(&win), tex_mtl(&dep));
    d0 = submit_frame(&d1);
    uint32_t stat_cut = g_fg_me_stat[cut_ai] ? ((const fg_me_stat *)g_fg_me_stat[cut_ai].contents)->cut : 0u;
    measure_drawable(d0.texture, &cx, &cy, &nred, &mg, NULL);
    printf("Case 2c hard scene cut: stat->cut=%u red_px=%.0f mean_g=%.1f me_cuts=%llu (was %llu)\n",
           stat_cut, nred, mg, (unsigned long long)atomic_load(&g_fg_me_cuts), (unsigned long long)cuts0);
    CHECK(atomic_load(&g_fg_me_cuts) > cuts0 && stat_cut == 1u && nred == 0 && mg > 180.0,
          "hard scene cut sets stat->cut == 1, increments g_fg_me_cuts, and outputs clean F(n) with red_px == 0");

    settle(); fg_trim(3, g_fence);
    printf("t_w29_framegen_hud (encoding thread %s): %d checks, %d failed\n", rec_on() ? "on" : "off", checks, failed);
    return failed != 0;
}}
