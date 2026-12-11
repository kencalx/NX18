// Wave 30 Track 2: FrameGen ping-ponged L2 temporal motion predictor (g_fg_me_m2[2]) and
// stationary-frame GPU short-circuit (fg_stat_is_still + nz_cnt).
// Structured after t_w29_framegen_hud.m for live Apple Silicon verification under MTL_DEBUG_LAYER=1
// (with both DM_NVN_ENC_THREAD=0 and DM_NVN_ENC_THREAD=1).
// Verified:
//   1. Stationary Dialogue/Puzzle Bypass:
//      - 3 identical rich frames with high-contrast texture + static HUD -> stat->cut == 0,
//        stat->nz_cnt == 0, g_fg_me_mot max |vx|, |vy| == 0.0f, and generated G equals real F
//        bit-exact (max_diff == 0), with recorded GPU time reported.
//   2. Sustained Multi-Frame Diagonal Pan with Temporal Predictor:
//      - 4 consecutive frames moving a textured object at off-ring velocity (28, -16) px/frame ->
//        g_fg_me_m2_valid == 1, stat->nz_cnt > 0, stat->cut == 0, and generated G centroid on
//        frames 3 & 4 matches true midpoint within <= 2.5 px.
//   3. Pan -> Hard Scene Cut -> Stationary Recovery:
//      - Hard scene cut sets stat->cut == 1 and outputs clean F(n) (red_px == 0); next frame
//        cleanly resets temporal history (g_fg_me_m2_valid == 0), and the following stationary
//        frame locks stat->nz_cnt == 0 again with bit-exact G == F (max_diff == 0).
#include "../nvn/nvn_mtl.m"
#include "t_mtl4.h"
#include <objc/runtime.h>

int test_focus = 1, test_fullscreen, test_variable_refresh, test_game_fps = 30, test_screen_hz, test_match_fps;
uint64_t test_focus_since;

static _Atomic int test_thermal, test_low_power;
int dm_thermal_now(void) { return atomic_load(&test_thermal); }
int dm_low_power_now(void) { return atomic_load(&test_low_power); }

@interface FakeLinkUpdateW30 : NSObject
@property id<CAMetalDrawable> drawable;
@property CFTimeInterval targetPresentationTimestamp;
@property CFTimeInterval targetTimestamp;
@end
@implementation FakeLinkUpdateW30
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

static int is_hud_pixel(int i, int j) {
    if (i < 80 || i >= 260 || j < 36 || j >= 104) return 0;
    static const int px[4] = { 92, 134, 176, 218 };
    static const int py[2] = { 46, 78 };
    for (int a = 0; a < 4; a++)
        for (int b = 0; b < 2; b++)
            if (i >= px[a] && i < px[a] + 6 && j >= py[b] && j < py[b] + 6) return 1;
    return 0;
}

// Rich scene: high-contrast textured border + bright white 2D HUD pips in the outer frame,
// clean dark playfield in the center with a textured red foreground square at (x, y).
static void draw_temporal_scene(int x, int y, id<MTLTexture> win, id<MTLTexture> dep) {
    static __fp16 *wbuf; static float *dbuf;
    if (!wbuf) { wbuf = malloc((size_t)OW * OH * 8); dbuf = malloc((size_t)OW * OH * 4); }
    for (int j = 0; j < OH; j++) {
        for (int i = 0; i < OW; i++) {
            int in_sq = i >= x && i < x + SQ && j >= y && j < y + SQ;
            __fp16 *q = wbuf + 4 * (j * OW + i);
            if (is_hud_pixel(i, j)) {
                q[0] = (__fp16)1.0f; q[1] = (__fp16)1.0f; q[2] = (__fp16)1.0f; q[3] = (__fp16)1.0f;
            } else if (in_sq) {
                int lx = i - x, ly = j - y;
                float pat = (((lx >> 3) ^ (ly >> 3)) & 1) ? 1.0f : 0.72f;
                q[0] = (__fp16)pat; q[1] = (__fp16)0.05f; q[2] = (__fp16)0.05f; q[3] = (__fp16)1.0f;
            } else if (j < 120 || j >= 440 || i < 160 || i >= 760) {
                float chk = (((i >> 4) ^ (j >> 4)) & 1) ? 0.54f : 0.06f;
                float wave = 0.06f * sinf((float)i * 0.11f + (float)j * 0.07f);
                float lum = chk + wave;
                if (lum < 0.04f) lum = 0.04f;
                else if (lum > 0.62f) lum = 0.62f;
                q[0] = (__fp16)(lum * 0.45f); q[1] = (__fp16)lum; q[2] = (__fp16)lum; q[3] = (__fp16)1.0f;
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

// High-contrast bright cyan/teal scene with HUD and zero red pixels (hard scene cut target).
static void draw_cut_scene_rich(id<MTLTexture> win, id<MTLTexture> dep) {
    static __fp16 *wbuf; static float *dbuf;
    if (!wbuf) { wbuf = malloc((size_t)OW * OH * 8); dbuf = malloc((size_t)OW * OH * 4); }
    for (int j = 0; j < OH; j++) {
        for (int i = 0; i < OW; i++) {
            __fp16 *q = wbuf + 4 * (j * OW + i);
            if (is_hud_pixel(i, j)) {
                q[0] = (__fp16)1.0f; q[1] = (__fp16)1.0f; q[2] = (__fp16)1.0f; q[3] = (__fp16)1.0f;
            } else {
                float pat = (((i >> 4) ^ (j >> 4)) & 1) ? 0.96f : 0.84f;
                q[0] = (__fp16)0.05f; q[1] = (__fp16)pat; q[2] = (__fp16)pat; q[3] = (__fp16)1.0f;
            }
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
    FakeLinkUpdateW30 *u = [FakeLinkUpdateW30 new];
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

static void measure_drawable(id<MTLTexture> t, double *cx, double *cy, double *nred, double *mean_g) {
    NSUInteger row = (t.width * 4 + 255) & ~(NSUInteger)255;
    NSUInteger sz = row * t.height;
    id<MTLBuffer> b = [g_dev newBufferWithLength:sz options:MTLResourceStorageModeShared];
    T4 *cb = t4_begin(); id<MTL4ComputeCommandEncoder> e = t4_copy(cb); t4_use(cb, t); t4_use(cb, b);
    [e copyFromTexture:t sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(t.width, t.height, 1) toBuffer:b destinationOffset:0 destinationBytesPerRow:row destinationBytesPerImage:sz];
    t4_end(cb, e); t4_wait(cb);
    const uint8_t *p = b.contents;
    double sx = 0, sy = 0, c = 0, sg = 0;
    for (NSUInteger j = 0; j < t.height; j++) {
        const uint8_t *r = p + j * row;
        for (NSUInteger i = 0; i < t.width; i++) {
            const uint8_t *q = r + 4 * i;   // BGRA8
            sg += q[1];
            if (q[2] > 120 && q[1] < 80) { sx += i; sy += j; c++; }
        }
    }
    if (nred) *nred = c;
    if (cx) *cx = c ? sx / c + 0.5 : -1;
    if (cy) *cy = c ? sy / c + 0.5 : -1;
    if (mean_g) *mean_g = sg / (double)(t.width * t.height);
}

static int compare_drawables_max_diff(id<MTLTexture> a, id<MTLTexture> b, uint64_t *diff_px_out) {
    if (!a || !b || a.width != b.width || a.height != b.height) return 255;
    NSUInteger w = a.width, h = a.height;
    NSUInteger row = (w * 4 + 255) & ~(NSUInteger)255;
    NSUInteger sz = row * h;
    id<MTLBuffer> ba = [g_dev newBufferWithLength:sz options:MTLResourceStorageModeShared];
    id<MTLBuffer> bb = [g_dev newBufferWithLength:sz options:MTLResourceStorageModeShared];
    T4 *cb = t4_begin(); id<MTL4ComputeCommandEncoder> e = t4_copy(cb);
    t4_use(cb, a); t4_use(cb, b); t4_use(cb, ba); t4_use(cb, bb);
    [e copyFromTexture:a sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(w, h, 1) toBuffer:ba destinationOffset:0 destinationBytesPerRow:row destinationBytesPerImage:sz];
    [e copyFromTexture:b sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(w, h, 1) toBuffer:bb destinationOffset:0 destinationBytesPerRow:row destinationBytesPerImage:sz];
    t4_end(cb, e); t4_wait(cb);
    const uint8_t *pa = ba.contents, *pb = bb.contents;
    int max_diff = 0;
    uint64_t diff_px = 0;
    for (NSUInteger j = 0; j < h; j++) {
        const uint8_t *ra = pa + j * row;
        const uint8_t *rb = pb + j * row;
        for (NSUInteger i = 0; i < w; i++) {
            int pd = 0;
            for (int c = 0; c < 4; c++) {
                int d = abs((int)ra[4 * i + c] - (int)rb[4 * i + c]);
                if (d > pd) pd = d;
            }
            if (pd > 0) diff_px++;
            if (pd > max_diff) max_diff = pd;
        }
    }
    if (diff_px_out) *diff_px_out = diff_px;
    return max_diff;
}

static float max_abs_rg16f(id<MTLTexture> t) {
    NSUInteger w = t.width, h = t.height;
    NSUInteger row = (w * 4 + 255) & ~(NSUInteger)255;
    NSUInteger sz = row * h;
    id<MTLBuffer> b = [g_dev newBufferWithLength:sz options:MTLResourceStorageModeShared];
    T4 *cb = t4_begin(); id<MTL4ComputeCommandEncoder> e = t4_copy(cb); t4_use(cb, t); t4_use(cb, b);
    [e copyFromTexture:t sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(w, h, 1) toBuffer:b destinationOffset:0 destinationBytesPerRow:row destinationBytesPerImage:sz];
    t4_end(cb, e); t4_wait(cb);
    const uint8_t *p = b.contents;
    float mx = 0.0f;
    for (NSUInteger y = 0; y < h; y++) {
        const __fp16 *q = (const __fp16 *)(p + y * row);
        for (NSUInteger x = 0; x < w; x++) {
            float vx = fabsf((float)q[2 * x]);
            float vy = fabsf((float)q[2 * x + 1]);
            if (vx > mx) mx = vx;
            if (vy > mx) mx = vy;
        }
    }
    return mx;
}

static int gpu_sample_count(void) {
    pthread_mutex_lock(&g_pq_mu);
    int n = g_fg_gpu_n;
    pthread_mutex_unlock(&g_pq_mu);
    return n;
}

static double last_fg_gpu_ms(int count_before) {
    pthread_mutex_lock(&g_pq_mu);
    double ms = (g_fg_gpu_n > count_before) ? g_fg_gpu[(g_fg_gpu_n - 1) % 600] : 0.0;
    pthread_mutex_unlock(&g_pq_mu);
    return ms;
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
        printf("t_w30_framegen_temporal: no Metal 4 MetalFX frame interpolator on %s; skipped\n", g_dev.name.UTF8String);
        return 0;
    }

    g_test_layer = offscreen_layer();
    mtl_present_layer(OW, OH);
    g_dm_present_link = 1; g_link_started = 1; g_link_owns_layer = 1;
    g_delegate = [NvMetalDisplayLinkDelegate new];
    g_ts = CACurrentMediaTime() + 1;

    __block tex_t win = make_tex(99501, OW, OH, NVN_FORMAT_RGBA16F);
    __block tex_t dep = make_tex(99502, OW, OH, NVN_FORMAT_DEPTH32F);
    __block tex_t decoy_dep = make_tex(99503, OW, OH, NVN_FORMAT_DEPTH32F);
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
    int x0 = 260, y0 = 320;

    // Warm-up: 2 frames to trigger Switch 1 capture and create the MetalFX interpolator
    for (int k = 0; k < 2; k++) {
        atomic_fetch_add(&g_cur_frame, 1);
        draw_temporal_scene(x0, y0, tex_mtl(&win), tex_mtl(&dep));
        d0 = submit_frame(&d1);
    }
    for (int i = 0; i < 500 && interp_state() < 2; i++) usleep(10000);
    CHECK(interp_state() == 2, "MetalFX interpolator created for Switch 1 DRS capture key");

    // -------------------------------------------------------------------------
    // Case 1: Stationary Dialogue/Puzzle Bypass (3 identical rich frames + HUD)
    // -------------------------------------------------------------------------
    int still_ai = 0;
    double still_gpu_ms = 0.0;
    for (int k = 0; k < 3; k++) {
        still_ai = (int)(g_fg_n % 3);
        int g0 = gpu_sample_count();
        atomic_fetch_add(&g_cur_frame, 1);
        draw_temporal_scene(x0, y0, tex_mtl(&win), tex_mtl(&dep));
        d0 = submit_frame(&d1);
        still_gpu_ms = last_fg_gpu_ms(g0);
    }
    fg_me_stat st_still = {0};
    if (g_fg_me_stat[still_ai]) memcpy(&st_still, g_fg_me_stat[still_ai].contents, sizeof st_still);
    float still_max_mv = g_fg_me_mot ? max_abs_rg16f(g_fg_me_mot) : 999.0f;
    uint64_t still_diff_px = 0;
    int still_max_diff = compare_drawables_max_diff(d0.texture, d1.texture, &still_diff_px);
    printf("Case 1 (stationary bypass): total=%u sum_sad=%u hi=%u cut=%u nz_cnt=%u max_abs_mv=%.6f G==F max_diff=%d (diff_px=%llu) gpu=%.3f ms\n",
           st_still.total_cnt, st_still.sum_sad, st_still.hi_cnt, st_still.cut, st_still.nz_cnt,
           still_max_mv, still_max_diff, (unsigned long long)still_diff_px, still_gpu_ms);
    CHECK(st_still.total_cnt > 0u && st_still.cut == 0u && st_still.nz_cnt == 0u,
          "Case 1: stationary frame reports total_cnt > 0, stat->cut == 0, stat->nz_cnt == 0");
    CHECK(g_fg_me_mot != nil && still_max_mv == 0.0f,
          "Case 1: stationary frame outputs exact zero motion (max |vx|,|vy| == 0.0f)");
    CHECK(still_max_diff == 0 && still_diff_px == 0,
          "Case 1: stationary bypass outputs bit-exact G == F (max_diff == 0)");

    // -------------------------------------------------------------------------
    // Case 2: Sustained Multi-Frame Diagonal Pan with Temporal Predictor (28, -16)
    // -------------------------------------------------------------------------
    int dx = 28, dy = -16;
    int pan_valid_all = 1, pan_nz_all = 1, pan_nocut_all = 1;
    double err3_x = 999.0, err3_y = 999.0, err4_x = 999.0, err4_y = 999.0;
    double nred3 = 0.0, nred4 = 0.0;
    for (int step = 1; step <= 4; step++) {
        int pan_ai = (int)(g_fg_n % 3);
        int g0 = gpu_sample_count();
        int px = x0 + step * dx;
        int py = y0 + step * dy;
        atomic_fetch_add(&g_cur_frame, 1);
        draw_temporal_scene(px, py, tex_mtl(&win), tex_mtl(&dep));
        d0 = submit_frame(&d1);
        double pan_ms = last_fg_gpu_ms(g0);
        fg_me_stat st = {0};
        if (g_fg_me_stat[pan_ai]) memcpy(&st, g_fg_me_stat[pan_ai].contents, sizeof st);
        pan_valid_all &= (g_fg_me_m2_valid == 1);
        pan_nz_all &= (st.total_cnt > 0u && st.nz_cnt > 0u);
        pan_nocut_all &= (st.cut == 0u);
        double cx = 0, cy = 0, nred = 0, mg = 0;
        measure_drawable(d0.texture, &cx, &cy, &nred, &mg);
        double mx = (double)px - (double)dx / 2.0 + (double)SQ / 2.0;
        double my = (double)py - (double)dy / 2.0 + (double)SQ / 2.0;
        printf("Case 2 (diagonal pan 28,-16) frame %d: gen (%.2f, %.2f) vs mid (%.2f, %.2f), err=(%.2f, %.2f), red=%.0f, m2_valid=%d, nz_cnt=%u, cut=%u, gpu=%.3f ms\n",
               step, cx, cy, mx, my, fabs(cx - mx), fabs(cy - my), nred, g_fg_me_m2_valid, st.nz_cnt, st.cut, pan_ms);
        if (step == 3) { err3_x = fabs(cx - mx); err3_y = fabs(cy - my); nred3 = nred; }
        if (step == 4) { err4_x = fabs(cx - mx); err4_y = fabs(cy - my); nred4 = nred; }
    }
    CHECK(pan_valid_all && pan_nz_all && pan_nocut_all,
          "Case 2: 4-frame diagonal pan maintains g_fg_me_m2_valid == 1, stat->nz_cnt > 0, stat->cut == 0");
    CHECK(err3_x <= 2.5 && err3_y <= 2.5 && nred3 >= SQ * SQ * 0.6,
          "Case 2: frame 3 temporal-predicted midpoint matches true midpoint within <= 2.5 px");
    CHECK(err4_x <= 2.5 && err4_y <= 2.5 && nred4 >= SQ * SQ * 0.6,
          "Case 2: frame 4 temporal-predicted midpoint matches true midpoint within <= 2.5 px");

    // -------------------------------------------------------------------------
    // Case 3: Pan -> Hard Scene Cut -> Stationary Recovery
    // -------------------------------------------------------------------------
    uint64_t cuts0 = atomic_load(&g_fg_me_cuts);
    int cut_ai = (int)(g_fg_n % 3);
    atomic_fetch_add(&g_cur_frame, 1);
    draw_cut_scene_rich(tex_mtl(&win), tex_mtl(&dep));
    d0 = submit_frame(&d1);
    fg_me_stat st_cut = {0};
    if (g_fg_me_stat[cut_ai]) memcpy(&st_cut, g_fg_me_stat[cut_ai].contents, sizeof st_cut);
    double cut_cx = 0, cut_cy = 0, cut_red = 0, cut_mg = 0;
    measure_drawable(d0.texture, &cut_cx, &cut_cy, &cut_red, &cut_mg);
    printf("Case 3a (hard cut): stat->cut=%u nz_cnt=%u red_px=%.0f mean_g=%.1f me_cuts=%llu (was %llu)\n",
           st_cut.cut, st_cut.nz_cnt, cut_red, cut_mg,
           (unsigned long long)atomic_load(&g_fg_me_cuts), (unsigned long long)cuts0);
    CHECK(st_cut.cut == 1u && atomic_load(&g_fg_me_cuts) > cuts0 && cut_red == 0.0 && cut_mg > 160.0,
          "Case 3a: hard scene cut sets stat->cut == 1, increments g_fg_me_cuts, and outputs clean F(n) (red_px == 0)");

    // Stationary recovery frame 1: consumes g_fg_cut_reset, resets MetalFX & ME temporal history cleanly
    atomic_fetch_add(&g_cur_frame, 1);
    draw_cut_scene_rich(tex_mtl(&win), tex_mtl(&dep));
    d0 = submit_frame(&d1);
    int m2_valid_after_reset = g_fg_me_m2_valid;
    double rst_red = 0, rst_mg = 0;
    measure_drawable(d0.texture, NULL, NULL, &rst_red, &rst_mg);
    printf("Case 3b (post-cut reset frame): g_fg_me_m2_valid=%d red_px=%.0f mean_g=%.1f\n",
           m2_valid_after_reset, rst_red, rst_mg);
    CHECK(m2_valid_after_reset == 0 && rst_red == 0.0 && rst_mg > 160.0,
          "Case 3b: post-cut frame resets temporal history cleanly (g_fg_me_m2_valid == 0, red_px == 0)");

    // Stationary recovery frame 2: locks stat->nz_cnt == 0 again with bit-exact G == F
    int rec_ai = (int)(g_fg_n % 3);
    int rec_g0 = gpu_sample_count();
    atomic_fetch_add(&g_cur_frame, 1);
    draw_cut_scene_rich(tex_mtl(&win), tex_mtl(&dep));
    d0 = submit_frame(&d1);
    double rec_gpu_ms = last_fg_gpu_ms(rec_g0);
    fg_me_stat st_rec = {0};
    if (g_fg_me_stat[rec_ai]) memcpy(&st_rec, g_fg_me_stat[rec_ai].contents, sizeof st_rec);
    float rec_max_mv = g_fg_me_mot ? max_abs_rg16f(g_fg_me_mot) : 999.0f;
    uint64_t rec_diff_px = 0;
    int rec_max_diff = compare_drawables_max_diff(d0.texture, d1.texture, &rec_diff_px);
    printf("Case 3c (stationary recovery): total=%u cut=%u nz_cnt=%u m2_valid=%d max_abs_mv=%.6f G==F max_diff=%d (diff_px=%llu) gpu=%.3f ms\n",
           st_rec.total_cnt, st_rec.cut, st_rec.nz_cnt, g_fg_me_m2_valid, rec_max_mv,
           rec_max_diff, (unsigned long long)rec_diff_px, rec_gpu_ms);
    CHECK(st_rec.total_cnt > 0u && st_rec.cut == 0u && st_rec.nz_cnt == 0u && g_fg_me_m2_valid == 1,
          "Case 3c: stationary recovery locks stat->nz_cnt == 0 with stat->cut == 0 and g_fg_me_m2_valid == 1");
    CHECK(rec_max_mv == 0.0f && rec_max_diff == 0 && rec_diff_px == 0,
          "Case 3c: stationary recovery outputs exact zero motion and bit-exact G == F (max_diff == 0)");

    settle(); fg_trim(3, g_fence);
    CHECK(!g_fg_me_m2[0] && !g_fg_me_m2[1] && g_fg_me_m2_valid == 0,
          "background trim releases both ping-ponged g_fg_me_m2 textures and resets g_fg_me_m2_valid");
    printf("t_w30_framegen_temporal (encoding thread %s): %d checks, %d failed\n", rec_on() ? "on" : "off", checks, failed);
    return failed != 0;
}}
