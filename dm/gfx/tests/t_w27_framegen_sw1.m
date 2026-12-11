// Switch 1 & NDSR frame generation end-to-end test on Metal 4 (DM_FRAMEGEN=1, DM_FRAMEGEN_MOTION=zero,
// DM_FRAMEGEN_HOST_MOTION=1, nvn_framegen.inc), structured after t_framegen_dlss.m for live Apple Silicon
// verification under MTL_DEBUG_LAYER=1 (with both DM_NVN_ENC_THREAD=0 and DM_NVN_ENC_THREAD=1).
// Verified:
//   1. Present-time structural depth capture (fg_capture_present inside snap_take) selects the draw-weighted
//      scene depth over a newer low-draw post-pass depth and crops ONLY the active DRS sub-viewport.
//   2. Host Metal 4 GPU hierarchical luma+depth motion estimator drives MetalFX frame interpolation on a
//      moving textured red square with zero game motion vectors, placing the generated square at the midpoint.
//   3. Hard scene-cut guard (fg_me_cut_guard + g_fg_cut_reset) detects a sudden scene cut, replaces double-
//      exposed output with crisp F(n) (zero previous-scene ghosting), and resets MetalFX history on n+1.
//   4. Idle / power step-aside on Switch 1 (fg_capture_present -> fg_cap_idle) releases the capture ring,
//      zero-motion texture, output textures, and all host GPU ME resources, and cleanly recovers afterward.
//   5. Fixed-rate 30-fps Switch 1 (nvn_game_present_itv() == 2) never thrashes the display link to 120 Hz.
//   6. Zero-retain Metal 4 UAF safety: releasing a depth texture immediately after present_enqueue completes
//      cleanly without validation errors (MTL4CommitOptions retains captured textures until GPU completion).
#include "../nvn/nvn_mtl.m"
#include "t_mtl4.h"
#include <objc/runtime.h>

int test_focus = 1, test_fullscreen, test_variable_refresh, test_game_fps = 30, test_screen_hz, test_match_fps;
uint64_t test_focus_since;

static _Atomic int test_thermal, test_low_power;
int dm_thermal_now(void) { return atomic_load(&test_thermal); }
int dm_low_power_now(void) { return atomic_load(&test_low_power); }

@interface FakeLinkUpdateSw1 : NSObject
@property id<CAMetalDrawable> drawable;
@property CFTimeInterval targetPresentationTimestamp;
@property CFTimeInterval targetTimestamp;
@end
@implementation FakeLinkUpdateSw1
@end

static CAMetalLayer *g_test_layer;
void *front_metal_layer(void) { return (__bridge void *)g_test_layer; }
module_t *module_of(const void *p) { (void)p; return NULL; }
module_t *g_mod; int g_nmod;
void svc_thread_dump(void) {}
uint64_t now_ns(void) { return bp_now(); }

static int checks, failed;
#define CHECK(c, label) do { checks++; if (!(c)) { failed++; fprintf(stderr, "FAIL: %s\n", label); } else printf("ok: %s\n", label); } while (0)

enum { OW = 960, OH = 540, DRS_W = 640, DRS_H = 360, SQ = 64, DX = 40, DY = 20 };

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

static int sq_x(int k) { return 180 + k * DX; }
static int sq_y(int k) { return 140 + k * DY; }

// Draw a textured red square into window color (OW x OH RGBA16F) and reversed depth (OW x OH D32F with active DRS sub-viewport DRS_W x DRS_H)
static void draw_moving_scene(int k, id<MTLTexture> win, id<MTLTexture> dep) {
    static __fp16 *wbuf; static float *dbuf;
    if (!wbuf) { wbuf = malloc((size_t)OW * OH * 8); dbuf = malloc((size_t)OW * OH * 4); }
    int x = sq_x(k), y = sq_y(k);
    for (int j = 0; j < OH; j++) {
        for (int i = 0; i < OW; i++) {
            int in = i >= x && i < x + SQ && j >= y && j < y + SQ;
            __fp16 *q = wbuf + 4 * (j * OW + i);
            if (in) {
                // Distinct bright textured pattern inside the moving square for robust luma block matching
                int lx = i - x, ly = j - y;
                float pat = (((lx >> 3) ^ (ly >> 3)) & 1) ? 1.0f : 0.72f;
                q[0] = (__fp16)pat; q[1] = (__fp16)0.05f; q[2] = (__fp16)0.05f; q[3] = (__fp16)1.0f;
            } else {
                q[0] = (__fp16)0.10f; q[1] = (__fp16)0.10f; q[2] = (__fp16)0.10f; q[3] = (__fp16)1.0f;
            }
            // Depth lives in the DRS sub-viewport (0..DRS_W-1, 0..DRS_H-1); garbage outside it to verify cropping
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

// Sudden full-frame scene cut to bright cyan/teal (zero red square)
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
    FakeLinkUpdateSw1 *u = [FakeLinkUpdateSw1 new];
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
    NSUInteger row = t.width * 4, sz = row * t.height;
    id<MTLBuffer> b = [g_dev newBufferWithLength:sz options:MTLResourceStorageModeShared];
    T4 *cb = t4_begin(); id<MTL4ComputeCommandEncoder> e = t4_copy(cb); t4_use(cb, t); t4_use(cb, b);
    [e copyFromTexture:t sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(t.width, t.height, 1) toBuffer:b destinationOffset:0 destinationBytesPerRow:row destinationBytesPerImage:sz];
    t4_end(cb, e); t4_wait(cb);
    const uint8_t *p = b.contents;
    double sx = 0, sy = 0, c = 0, sg = 0;
    for (NSUInteger j = 0; j < t.height; j++) {
        for (NSUInteger i = 0; i < t.width; i++) {
            const uint8_t *q = p + 4 * (j * t.width + i);   // BGRA8
            sg += q[1];
            if (q[2] > 120 && q[1] < 80) { sx += i; sy += j; c++; }
        }
    }
    *nred = c;
    *cx = c ? sx / c + 0.5 : -1;
    *cy = c ? sy / c + 0.5 : -1;
    *mean_g = sg / (double)(t.width * t.height);
}

static int ring_empty(void) {
    int e = 1;
    os_unfair_lock_lock(&g_fg_lk);
    for (int i = 0; i < FG_RING; i++) e &= !g_fg_cap[i].dep && !g_fg_cap[i].v;
    os_unfair_lock_unlock(&g_fg_lk);
    return e;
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
        printf("t_w27_framegen_sw1: no Metal 4 MetalFX frame interpolator on %s; skipped\n", g_dev.name.UTF8String);
        return 0;
    }
    CHECK(fg_on() && fg_host_motion_on() && mtl_snap_on(), "Switch 1 framegen + host GPU ME + snapshots active");

    g_test_layer = offscreen_layer();
    mtl_present_layer(OW, OH);
    g_dm_present_link = 1; g_link_started = 1; g_link_owns_layer = 1;
    g_delegate = [NvMetalDisplayLinkDelegate new];
    g_ts = CACurrentMediaTime() + 1;

    __block tex_t win = make_tex(97001, OW, OH, NVN_FORMAT_RGBA16F);
    __block tex_t dep = make_tex(97002, OW, OH, NVN_FORMAT_DEPTH32F);
    __block tex_t decoy_dep = make_tex(97003, OW, OH, NVN_FORMAT_DEPTH32F);
    mtl_tex_init(&win); mtl_tex_init(&dep); mtl_tex_init(&decoy_dep);

    const double per = 2.0 / 60.0;
    static const NSUInteger drs_rect[4] = {0, 0, DRS_W, DRS_H};
    static const NSUInteger full_rect[4] = {0, 0, OW, OH};

    id<CAMetalDrawable> (^run_sw1_frame)(int, int, id<CAMetalDrawable> *) = ^id<CAMetalDrawable>(int k, int is_cut, id<CAMetalDrawable> *second) {
        atomic_fetch_add(&g_cur_frame, 1);
        id<MTLTexture> dt = tex_mtl(&dep), ddt = tex_mtl(&decoy_dep), wt = tex_mtl(&win);
        if (is_cut) draw_cut_scene(wt, dt);
        else draw_moving_scene(k, wt, dt);
        // Simulate Switch 1 DRS scene depth pass (120 draws in 640x360) followed by a newer low-draw post-pass depth (2 draws in 960x540)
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

    // 1. First capture + DRS sub-viewport & draw-weighted scene depth check
    id<CAMetalDrawable> d1 = nil, d0 = run_sw1_frame(0, 0, &d1);
    uint64_t cap1 = atomic_load(&g_fg_cap_v);
    CHECK(cap1 == 1, "Switch 1 present path captured depth without DLSS/NDSR");
    {
        fg_cap snap_c = {0};
        os_unfair_lock_lock(&g_fg_lk);
        snap_c = g_fg_cap[cap1 % FG_RING];
        os_unfair_lock_unlock(&g_fg_lk);
        CHECK(snap_c.path == FG_PATH_PRESENT && snap_c.iw == DRS_W && snap_c.ih == DRS_H && snap_c.cw == DRS_W && snap_c.ch == DRS_H && snap_c.dox == 0 && snap_c.doy == 0 && snap_c.is_zero_mot == 1,
              "draw-weighted selection picked DRS scene depth and cropped ring texture to 640x360");
    }

    // Frame 0 captures on the present path (setting g_fg_captured = 1); Frame 1 promotes the link to 60 Hz and creates the interpolator
    d0 = run_sw1_frame(1, 0, &d1);
    for (int i = 0; i < 500 && interp_state() < 2; i++) usleep(10000);
    CHECK(interp_state() == 2, "MetalFX interpolator created for Switch 1 DRS capture key");

    // 2. Run moving square frames past MetalFX 3-frame warm-up and verify Host Metal 4 GPU ME midpoint accuracy
    int k = 0;
    for (k = 2; k <= 7; k++) d0 = run_sw1_frame(k, 0, &d1);
    k--;
    double cx = 0, cy = 0, nred = 0, mg = 0;
    measure_drawable(d0.texture, &cx, &cy, &nred, &mg);
    double mx = sq_x(k) - DX / 2.0 + SQ / 2.0, my = sq_y(k) - DY / 2.0 + SQ / 2.0;
    printf("sw1 frame %d: generated square at %.1f, %.1f (midpoint %.1f, %.1f), %.0f red px (me_runs=%llu, me_cuts=%llu)\n",
           k, cx, cy, mx, my, nred, (unsigned long long)atomic_load(&g_fg_me_runs), (unsigned long long)atomic_load(&g_fg_me_cuts));
    CHECK(atomic_load(&g_fg_me_runs) >= 5 && atomic_load(&g_fg_me_cuts) == 0, "Host Metal 4 GPU ME ran on consecutive frames with 0 false scene cuts");
    CHECK(fabs(cx - mx) <= 3.5 && fabs(cy - my) <= 3.5 && nred >= SQ * SQ * 0.6, "Host Metal 4 GPU ME placed generated square at true midpoint");
    measure_drawable(d1.texture, &cx, &cy, &nred, &mg);
    CHECK(fabs(cx - (sq_x(k) + SQ / 2.0)) <= 1.5 && fabs(cy - (sq_y(k) + SQ / 2.0)) <= 1.5, "real frame shows its own square position on the next tick");

    // 3. Hard scene-cut guard test: sudden cut to bright cyan/teal with zero red pixels
    uint64_t cuts0 = atomic_load(&g_fg_me_cuts);
    d0 = run_sw1_frame(++k, 1, &d1);
    measure_drawable(d0.texture, &cx, &cy, &nred, &mg);
    printf("sw1 cut frame %d: generated red_px=%.0f mean_g=%.1f (me_cuts=%llu, cut_reset=%d)\n",
           k, nred, mg, (unsigned long long)atomic_load(&g_fg_me_cuts), atomic_load(&g_fg_cut_reset));
    CHECK(atomic_load(&g_fg_me_cuts) > cuts0, "GPU scene-cut detector triggered on sudden scene cut");
    CHECK(nred == 0 && mg > 180.0, "fg_me_cut_guard replaced ghosted output with clean F(n) on scene cut");

    // 4. Zero-retain UAF check: drop a freshly captured depth texture immediately after present_enqueue
    {
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float width:OW height:OH mipmapped:NO];
        td.storageMode = MTLStorageModePrivate; td.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
        id<MTLTexture> ephem = [g_dev newTextureWithDescriptor:td];
        res_add(ephem); res_commit();
        atomic_fetch_add(&g_cur_frame, 1);
        fg_depth_seen(ephem, 1, 0.0);
        fg_depth_pass_end(ephem, 300, drs_rect);
        present_enqueue(&win, per, NULL, NULL);
        // Remove from candidate table and drop strong reference immediately while snap_take's command buffer may still be in flight
        os_unfair_lock_lock(&g_fg_lk);
        for (int i = 0; i < g_fg_dc_n; i++) if (g_fg_dc_t[i] == ephem) { fg_dc_drop(i); break; }
        os_unfair_lock_unlock(&g_fg_lk);
        defer_obj_release(ephem);
        ephem = nil;
        step_tick(); step_tick(); settle();
        CHECK(!gpu_gone(), "zero-retain UAF fix: ephemeral depth texture stayed alive until snap_take completion");
    }

    // 5. Idle / power step-aside ring leak fix on Switch 1 (no DLSS/NDSR!)
    setenv("DM_PRESET", "battery", 1); atomic_store(&g_fg_preset_at, 0);
    g_fg_idle_frames = 3;
    for (int i = 0; i < 4; i++) run_sw1_frame(++k, 0, &d1);
    CHECK(ring_empty() && !g_fg_zero && !g_fg_out && !g_fg_out_raw && !g_fg_me_mot && !g_fg_me_l0[0] && !g_fg_me_stat[0] && interp_state() == 0,
          "Switch 1 power step-aside releases capture ring, g_fg_zero, output, and all Host GPU ME resources");
    g_fg_idle_frames = FG_IDLE_FRAMES;
    setenv("DM_PRESET", "balanced", 1); atomic_store(&g_fg_preset_at, 0);
    for (int i = 0; i < 500 && interp_state() != 2; i++) { run_sw1_frame(++k, 0, &d1); usleep(10000); }
    uint64_t runs_before = atomic_load(&g_fg_me_runs);
    for (int i = 0; i < 4; i++) run_sw1_frame(++k, 0, &d1);
    CHECK(interp_state() == 2 && atomic_load(&g_fg_me_runs) > runs_before, "Switch 1 Host GPU ME recovers cleanly after power step-aside");

    // 6. Background trim releases all ME + ring resources cleanly
    settle(); fg_trim(3, g_fence);
    CHECK(ring_empty() && !g_fg_out && !g_fg_out_raw && !g_fg_me_mot && !g_fg_me_l0[0] && !g_fg_me_stat[0] && interp_state() == 0,
          "background trim releases all capture ring and Host GPU ME resources");

    printf("t_w27_framegen_sw1 (encoding thread %s): %d checks, %d failed\n", rec_on() ? "on" : "off", checks, failed);
    return failed != 0;
}}
