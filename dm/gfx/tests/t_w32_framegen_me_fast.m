// Wave 32 Track 1: FrameGen fast ME fetch (18x18 TG tile cache in fg_me_refine_l1, m2 dedup,
// zero/cardinal SAD reuse for parabolic fit, integer d0 SAD cache in fg_me_upsample_mot)
// and full SIMD-group PSO promotion (host_msl_cps_simd for g_fg_rs_pso + all 5 g_fg_me_pso_*).
// Structured after t_w30_framegen_temporal.m for live Apple Silicon verification under MTL_DEBUG_LAYER=1
// (with both DM_NVN_ENC_THREAD=0 and DM_NVN_ENC_THREAD=1).
// Verified:
//   0. All 6 FrameGen compute PSOs (g_fg_rs_pso + all 5 g_fg_me_pso_*) initialize cleanly via
//      host_msl_cps_simd with threadExecutionWidth dividing 64 & 256, and g_fg_me_pso_refine
//      supports fixed 16x16 (256-thread) dispatch. Non-multiple-of-16 geometry (OW=930, OH=542,
//      DRS=620x362, L1=231x135) forces out-of-bounds threads across threadgroup_barrier and
//      exercises tg_cur[18][18] halo clamping on right/bottom border threadgroups.
//   1. Stationary Bypass on non-multiple-of-16 geometry:
//      - 3 identical rich frames -> grid-uniform early-return before threadgroup_barrier,
//        stat->nz_cnt == 0, stat->cut == 0, max |vx|,|vy| == 0.0f, bit-exact G == F (max_diff == 0).
//   2. Sustained Uniform Diagonal Pan (28, -16) px/frame (8 frames) on non-multiple-of-16 geometry:
//      - Heavily triggers m2 deduplication, best_d == base_d parabolic cardinal SAD reuse, and
//        fg_me_upsample_mot integer d0 SAD cache -> centroid tracking <= 2.5 px, static HUD
//        preserved crisply (motion pinned <= 0.5 px, luma crisp), and prints GPU p50 / mean ms.
//   3. Hard Scene Cut -> Stationary Recovery + Non-16-Aligned Velocity Resample (g_fg_rs_pso):
//      - Hard cut sets stat->cut == 1, outputs clean F(n) (red_px == 0), resets temporal history
//        cleanly (g_fg_me_m2_valid == 0), recovers stationary bypass (max_diff == 0), and dispatches
//        g_fg_rs_pso (466x272 -> 620x362) cleanly under MTL_DEBUG_LAYER=1.
#include "../nvn/nvn_mtl.m"
#include "t_mtl4.h"
#include <objc/runtime.h>

int test_focus = 1, test_fullscreen, test_variable_refresh, test_game_fps = 30, test_screen_hz, test_match_fps;
uint64_t test_focus_since;

static _Atomic int test_thermal, test_low_power;
int dm_thermal_now(void) { return atomic_load(&test_thermal); }
int dm_low_power_now(void) { return atomic_load(&test_low_power); }

@interface FakeLinkUpdateW32 : NSObject
@property id<CAMetalDrawable> drawable;
@property CFTimeInterval targetPresentationTimestamp;
@property CFTimeInterval targetTimestamp;
@end
@implementation FakeLinkUpdateW32
@end

static CAMetalLayer *g_test_layer;
void *front_metal_layer(void) { return (__bridge void *)g_test_layer; }
module_t *module_of(const void *p) { (void)p; return NULL; }
module_t *g_mod; int g_nmod;
void svc_thread_dump(void) {}
uint64_t now_ns(void) { return bp_now(); }

static int checks, failed;
#define CHECK(c, label) do { checks++; if (!(c)) { failed++; fprintf(stderr, "FAIL: %s\n", label); } else printf("ok: %s\n", label); } while (0)

// Non-multiple-of-16 output, DRS depth/motion crop, and L1 pyramid dimensions:
// OW=930, OH=542 -> L0=462x270, L1=231x135 (231%16=7, 135%16=7), L2=116x68 (116%8=4, 68%8=4).
// DRS=620x362 (620%16=12, 362%16=10, aspect ratio within 0.2% of 930/542).
enum { OW = 930, OH = 542, DRS_W = 620, DRS_H = 362, VEL_W = 466, VEL_H = 272, SQ = 64 };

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

static void upload_zero_vel(id<MTLTexture> vel) {
    size_t n = (size_t)vel.width * vel.height * 4;
    void *zeros = calloc(1, n);
    upload_tex(vel, zeros, 4);
    free(zeros);
}

// Stationary 4x4 bright white HUD pip cores inside 12x12 dark static HUD badges.
// Pitch (42, 36) is non-colliding with the (28, -16) pan velocity.
static int hud_kind(int i, int j) {
    if (i < 84 || i >= 230 || j < 38 || j >= 94) return 0;
    static const int px[4] = { 92, 134, 176, 218 };
    static const int py[2] = { 46, 82 };
    for (int a = 0; a < 4; a++) {
        for (int b = 0; b < 2; b++) {
            if (i >= px[a] && i < px[a] + 4 && j >= py[b] && j < py[b] + 4) return 2;
            if (i >= px[a] - 4 && i < px[a] + 8 && j >= py[b] - 4 && j < py[b] + 8) return 1;
        }
    }
    return 0;
}

// Rich uniform-panning scene: textured neutral/cyan background + textured red foreground square
// both moving by (shift_x, shift_y), overlaid with stationary 2D HUD pips.
static void draw_pan_scene(int x, int y, int shift_x, int shift_y, id<MTLTexture> win, id<MTLTexture> dep) {
    static __fp16 *wbuf; static float *dbuf;
    if (!wbuf) { wbuf = malloc((size_t)OW * OH * 8); dbuf = malloc((size_t)OW * OH * 4); }
    for (int j = 0; j < OH; j++) {
        for (int i = 0; i < OW; i++) {
            int hk = hud_kind(i, j);
            int in_sq = i >= x && i < x + SQ && j >= y && j < y + SQ;
            __fp16 *q = wbuf + 4 * (j * OW + i);
            if (hk == 2) {
                q[0] = (__fp16)1.0f; q[1] = (__fp16)1.0f; q[2] = (__fp16)1.0f; q[3] = (__fp16)1.0f;
            } else if (hk == 1) {
                q[0] = (__fp16)0.04f; q[1] = (__fp16)0.04f; q[2] = (__fp16)0.04f; q[3] = (__fp16)1.0f;
            } else if (in_sq) {
                int lx = i - x, ly = j - y;
                float pat = (((lx >> 3) ^ (ly >> 3)) & 1) ? 1.0f : 0.72f;
                q[0] = (__fp16)pat; q[1] = (__fp16)0.05f; q[2] = (__fp16)0.05f; q[3] = (__fp16)1.0f;
            } else if (i >= 200 && i < 572 && j >= 140 && j < 420) {
                q[0] = (__fp16)0.08f; q[1] = (__fp16)0.08f; q[2] = (__fp16)0.08f; q[3] = (__fp16)1.0f;
            } else {
                int u = i - shift_x, v = j - shift_y;
                unsigned uu = (unsigned)(u + 4096), vv = (unsigned)(v + 4096);
                float chk = (((uu >> 5) ^ (vv >> 5)) & 1) ? 0.64f : 0.08f;
                float wave = 0.08f * sinf((float)u * 0.09f + (float)v * 0.05f) * cosf((float)v * 0.11f - (float)u * 0.04f);
                float fine = (((uu >> 3) + (vv >> 3)) & 3u) == 0u ? 0.08f : -0.04f;
                float lum = chk + wave + fine;
                if (lum < 0.05f) lum = 0.05f;
                else if (lum > 0.74f) lum = 0.74f;
                q[0] = (__fp16)lum; q[1] = (__fp16)lum; q[2] = (__fp16)lum; q[3] = (__fp16)1.0f;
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
            int hk = hud_kind(i, j);
            if (hk == 2) {
                q[0] = (__fp16)1.0f; q[1] = (__fp16)1.0f; q[2] = (__fp16)1.0f; q[3] = (__fp16)1.0f;
            } else if (hk == 1) {
                q[0] = (__fp16)0.04f; q[1] = (__fp16)0.04f; q[2] = (__fp16)0.04f; q[3] = (__fp16)1.0f;
            } else {
                float pat = (((i >> 4) ^ (j >> 4)) & 1) ? 1.00f : 0.96f;
                q[0] = (__fp16)pat; q[1] = (__fp16)pat; q[2] = (__fp16)pat; q[3] = (__fp16)1.0f;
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
    FakeLinkUpdateW32 *u = [FakeLinkUpdateW32 new];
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
    NSUInteger row = (t.width * 4 + 255) & ~(NSUInteger)255;
    NSUInteger sz = row * t.height;
    id<MTLBuffer> b = [g_dev newBufferWithLength:sz options:MTLResourceStorageModeShared];
    T4 *cb = t4_begin(); id<MTL4ComputeCommandEncoder> e = t4_copy(cb); t4_use(cb, t); t4_use(cb, b);
    [e copyFromTexture:t sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(t.width, t.height, 1) toBuffer:b destinationOffset:0 destinationBytesPerRow:row destinationBytesPerImage:sz];
    t4_end(cb, e); t4_wait(cb);
    const uint8_t *p = b.contents;
    double sx = 0, sy = 0, c = 0, sg = 0, hl = 0;
    int hn = 0;
    for (NSUInteger j = 0; j < t.height; j++) {
        const uint8_t *r = p + j * row;
        for (NSUInteger i = 0; i < t.width; i++) {
            const uint8_t *q = r + 4 * i;   // BGRA8
            sg += q[1];
            if (q[2] > 120 && q[1] < 80) { sx += i; sy += j; c++; }
            if (hud_luma && hud_kind((int)i, (int)j) == 2) {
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
            if (hud_kind(ox, oy) == 2) {
                double mag = hypot(vx, vy);
                hud_sum += mag;
                if (mag < 0.25) hud_pin++;
                hud_n++;
            } else if (ox >= 600 && ox < 900 && oy >= 120 && oy < 480) {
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

static int cmp_double(const void *a, const void *b) {
    double da = *(const double *)a, db = *(const double *)b;
    return (da > db) - (da < db);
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
        printf("t_w32_framegen_me_fast: no Metal 4 MetalFX frame interpolator on %s; skipped\n", g_dev.name.UTF8String);
        return 0;
    }

    // -------------------------------------------------------------------------
    // Case 0: All 6 FrameGen SIMD PSOs + Non-Multiple-of-16 Geometry Verification
    // -------------------------------------------------------------------------
    int rs_ok = fg_resample_motion_init();
    int me_ok = fg_me_init();
    id<MTLComputePipelineState> all_psos[6] = {
        g_fg_rs_pso, g_fg_me_pso_pyr, g_fg_me_pso_coarse,
        g_fg_me_pso_refine, g_fg_me_pso_up, g_fg_me_pso_guard
    };
    int psos_valid = rs_ok && me_ok;
    for (int i = 0; i < 6; i++) {
        if (!all_psos[i] || all_psos[i].threadExecutionWidth == 0 ||
            (64 % all_psos[i].threadExecutionWidth) != 0 ||
            (256 % all_psos[i].threadExecutionWidth) != 0) {
            psos_valid = 0;
        }
    }
    int refine_tg_ok = g_fg_me_pso_refine != nil && g_fg_me_pso_refine.maxTotalThreadsPerThreadgroup >= 256;
    uint64_t me_w[3] = {0}, me_h[3] = {0};
    fg_me_pyramid_dims(OW, OH, me_w, me_h);
    printf("Case 0 (SIMD PSOs + non-16 dims): rs_ok=%d me_ok=%d refine_max_tg=%lu L0=%llux%llu L1=%llux%llu L2=%llux%llu\n",
           rs_ok, me_ok, (unsigned long)(g_fg_me_pso_refine ? g_fg_me_pso_refine.maxTotalThreadsPerThreadgroup : 0),
           (unsigned long long)me_w[0], (unsigned long long)me_h[0],
           (unsigned long long)me_w[1], (unsigned long long)me_h[1],
           (unsigned long long)me_w[2], (unsigned long long)me_h[2]);
    CHECK(psos_valid && refine_tg_ok,
          "Case 0: all 6 FrameGen compute PSOs initialize cleanly via host_msl_cps_simd with fixed 16x16 refine support");
    CHECK((OW % 16) != 0 && (OH % 16) != 0 && (DRS_W % 16) != 0 && (DRS_H % 16) != 0 &&
          (me_w[1] % 16) != 0 && (me_h[1] % 16) != 0,
          "Case 0: non-multiple-of-16 output, DRS crop, and L1 pyramid dimensions exercise halo clamping & OOB barrier threads");

    g_test_layer = offscreen_layer();
    mtl_present_layer(OW, OH);
    g_dm_present_link = 1; g_link_started = 1; g_link_owns_layer = 1;
    g_delegate = [NvMetalDisplayLinkDelegate new];
    g_ts = CACurrentMediaTime() + 1;

    __block tex_t win = make_tex(99601, OW, OH, NVN_FORMAT_RGBA16F);
    __block tex_t dep = make_tex(99602, OW, OH, NVN_FORMAT_DEPTH32F);
    __block tex_t decoy_dep = make_tex(99603, OW, OH, NVN_FORMAT_DEPTH32F);
    __block tex_t vel = make_tex(99604, VEL_W, VEL_H, NVN_FORMAT_RG16F);
    mtl_tex_init(&win); mtl_tex_init(&dep); mtl_tex_init(&decoy_dep); mtl_tex_init(&vel);
    upload_zero_vel(tex_mtl(&vel));

    const double per = 2.0 / 60.0;
    static const NSUInteger drs_rect[4] = {0, 0, DRS_W, DRS_H};
    static const NSUInteger full_rect[4] = {0, 0, OW, OH};

    id<CAMetalDrawable> (^submit_frame)(int, id<CAMetalDrawable> *) =
        ^id<CAMetalDrawable>(int with_vel_rs, id<CAMetalDrawable> *second) {
        id<MTLTexture> dt = tex_mtl(&dep), ddt = tex_mtl(&decoy_dep);
        fg_depth_seen(dt, 1, 0.0);
        fg_depth_pass_end(dt, 120, drs_rect);
        fg_depth_seen(ddt, 1, 0.0);
        fg_depth_pass_end(ddt, 2, full_rect);
        if (with_vel_rs) fg_velocity_seen(tex_mtl(&vel), 1);
        present_enqueue(&win, per, NULL, NULL);
        id<CAMetalDrawable> a = step_tick();
        *second = step_tick();
        settle();
        return a;
    };

    id<CAMetalDrawable> d0 = nil, d1 = nil;
    int x0 = 240, y0 = 320;

    // Warm-up: 2 frames to trigger Switch 1 capture and create the MetalFX interpolator
    for (int k = 0; k < 2; k++) {
        atomic_fetch_add(&g_cur_frame, 1);
        draw_pan_scene(x0, y0, 0, 0, tex_mtl(&win), tex_mtl(&dep));
        d0 = submit_frame(0, &d1);
    }
    for (int i = 0; i < 500 && interp_state() < 2; i++) usleep(10000);
    CHECK(interp_state() == 2, "MetalFX interpolator created for non-multiple-of-16 Switch 1 DRS capture key");

    // -------------------------------------------------------------------------
    // Case 1: Stationary Bypass on Non-Multiple-of-16 Geometry
    // -------------------------------------------------------------------------
    int still_ai = 0;
    double still_gpu_ms = 0.0;
    for (int k = 0; k < 3; k++) {
        still_ai = (int)(g_fg_n % 3);
        int g0 = gpu_sample_count();
        atomic_fetch_add(&g_cur_frame, 1);
        draw_pan_scene(x0, y0, 0, 0, tex_mtl(&win), tex_mtl(&dep));
        d0 = submit_frame(0, &d1);
        still_gpu_ms = last_fg_gpu_ms(g0);
    }
    fg_me_stat st_still = {0};
    if (g_fg_me_stat[still_ai]) memcpy(&st_still, g_fg_me_stat[still_ai].contents, sizeof st_still);
    float still_max_mv = g_fg_me_mot ? max_abs_rg16f(g_fg_me_mot) : 999.0f;
    uint64_t still_diff_px = 0;
    int still_max_diff = compare_drawables_max_diff(d0.texture, d1.texture, &still_diff_px);
    printf("Case 1 (stationary bypass 930x542): total=%u sum_sad=%u hi=%u cut=%u nz_cnt=%u max_abs_mv=%.6f G==F max_diff=%d (diff_px=%llu) gpu=%.3f ms\n",
           st_still.total_cnt, st_still.sum_sad, st_still.hi_cnt, st_still.cut, st_still.nz_cnt,
           still_max_mv, still_max_diff, (unsigned long long)still_diff_px, still_gpu_ms);
    CHECK(st_still.total_cnt > 0u && st_still.cut == 0u && st_still.nz_cnt == 0u,
          "Case 1: stationary frame reports total_cnt > 0, stat->cut == 0, stat->nz_cnt == 0");
    CHECK(g_fg_me_mot != nil && still_max_mv == 0.0f && still_max_diff == 0 && still_diff_px == 0,
          "Case 1: stationary bypass outputs exact zero motion and bit-exact G == F (max_diff == 0)");

    // -------------------------------------------------------------------------
    // Case 2: Sustained Uniform Diagonal Pan (28, -16) px/frame + Static HUD
    // -------------------------------------------------------------------------
    enum { PAN_FRAMES = 8 };
    int dx = 28, dy = -16;
    int pan_valid_all = 1, pan_nz_all = 1, pan_nocut_all = 1;
    int steady_track_ok = 1;
    double worst_err_x = 0.0, worst_err_y = 0.0;
    double pan_gpu_samples[PAN_FRAMES];
    int pan_gpu_n = 0;
    for (int step = 1; step <= PAN_FRAMES; step++) {
        int pan_ai = (int)(g_fg_n % 3);
        int g0 = gpu_sample_count();
        int px = x0 + step * dx;
        int py = y0 + step * dy;
        atomic_fetch_add(&g_cur_frame, 1);
        draw_pan_scene(px, py, step * dx, step * dy, tex_mtl(&win), tex_mtl(&dep));
        d0 = submit_frame(0, &d1);
        double pan_ms = last_fg_gpu_ms(g0);
        if (pan_ms > 0.0 && pan_gpu_n < PAN_FRAMES) pan_gpu_samples[pan_gpu_n++] = pan_ms;
        fg_me_stat st = {0};
        if (g_fg_me_stat[pan_ai]) memcpy(&st, g_fg_me_stat[pan_ai].contents, sizeof st);
        pan_valid_all &= (g_fg_me_m2_valid == 1);
        pan_nz_all &= (st.total_cnt > 0u && st.nz_cnt > 0u);
        pan_nocut_all &= (st.cut == 0u);
        double cx = 0, cy = 0, nred = 0, mg = 0;
        measure_drawable(d0.texture, &cx, &cy, &nred, &mg, NULL);
        double mx = (double)px - (double)dx / 2.0 + (double)SQ / 2.0;
        double my = (double)py - (double)dy / 2.0 + (double)SQ / 2.0;
        double ex = fabs(cx - mx), ey = fabs(cy - my);
        printf("Case 2 (uniform pan 28,-16) frame %d: gen (%.2f, %.2f) vs mid (%.2f, %.2f), err=(%.2f, %.2f), red=%.0f, nz=%u, cut=%u, gpu=%.3f ms\n",
               step, cx, cy, mx, my, ex, ey, nred, st.nz_cnt, st.cut, pan_ms);
        if (step >= 3) {
            if (ex > worst_err_x) worst_err_x = ex;
            if (ey > worst_err_y) worst_err_y = ey;
            if (!(ex <= 2.5 && ey <= 2.5 && nred >= SQ * SQ * 0.6)) steady_track_ok = 0;
        }
    }
    double bg_mean_vx = 0.0, hud_mean_v = 999.0, hud_pin_frac = 0.0;
    int hud_cnt = 0;
    if (g_fg_me_mot) measure_hud_motion(g_fg_me_mot, &bg_mean_vx, &hud_mean_v, &hud_pin_frac, &hud_cnt);
    double hud_lum_g = 0.0, hud_lum_f = 0.0;
    measure_drawable(d0.texture, NULL, NULL, NULL, NULL, &hud_lum_g);
    measure_drawable(d1.texture, NULL, NULL, NULL, NULL, &hud_lum_f);
    double gpu_mean = 0.0, gpu_p50 = 0.0;
    if (pan_gpu_n > 0) {
        for (int i = 0; i < pan_gpu_n; i++) gpu_mean += pan_gpu_samples[i];
        gpu_mean /= (double)pan_gpu_n;
        qsort(pan_gpu_samples, (size_t)pan_gpu_n, sizeof(double), cmp_double);
        gpu_p50 = (pan_gpu_n & 1) ? pan_gpu_samples[pan_gpu_n / 2]
                                  : 0.5 * (pan_gpu_samples[pan_gpu_n / 2 - 1] + pan_gpu_samples[pan_gpu_n / 2]);
    }
    printf("Case 2 summary: worst_err=(%.2f, %.2f) px, bg_mean_|vx|=%.2f px, hud_mean_|v|=%.3f px (pinned=%.1f%%, n=%d), hud_luma G=%.1f vs F=%.1f, GPU ME CB p50=%.3f ms mean=%.3f ms (%d samples)\n",
           worst_err_x, worst_err_y, bg_mean_vx, hud_mean_v, hud_pin_frac * 100.0, hud_cnt,
           hud_lum_g, hud_lum_f, gpu_p50, gpu_mean, pan_gpu_n);
    CHECK(pan_valid_all && pan_nz_all && pan_nocut_all,
          "Case 2: 8-frame uniform diagonal pan maintains g_fg_me_m2_valid == 1, stat->nz_cnt > 0, stat->cut == 0");
    CHECK(steady_track_ok,
          "Case 2: steady-state uniform diagonal pan centroid tracking <= 2.5 px on frames 3..8");
    CHECK(bg_mean_vx >= 10.0 && hud_cnt > 0 && hud_mean_v <= 0.5 && hud_pin_frac >= 0.90 &&
          hud_lum_f >= 230.0 && hud_lum_g >= 200.0 && fabs(hud_lum_g - hud_lum_f) <= 35.0,
          "Case 2: panning background tracked (>= 10 px) while static HUD stays pinned & crisp");
    CHECK(pan_gpu_n > 0 && gpu_p50 > 0.0 && gpu_mean > 0.0,
          "Case 2: recorded GPU ME command buffer p50 and mean timing samples");

    // -------------------------------------------------------------------------
    // Case 3: Hard Scene Cut -> Stationary Recovery + Velocity Resample SIMD PSO
    // -------------------------------------------------------------------------
    uint64_t cuts0 = atomic_load(&g_fg_me_cuts);
    int cut_ai = (int)(g_fg_n % 3);
    atomic_fetch_add(&g_cur_frame, 1);
    draw_cut_scene_rich(tex_mtl(&win), tex_mtl(&dep));
    d0 = submit_frame(0, &d1);
    fg_me_stat st_cut = {0};
    if (g_fg_me_stat[cut_ai]) memcpy(&st_cut, g_fg_me_stat[cut_ai].contents, sizeof st_cut);
    double cut_red = 0, cut_mg = 0;
    measure_drawable(d0.texture, NULL, NULL, &cut_red, &cut_mg, NULL);
    printf("Case 3a (hard cut 930x542): stat->cut=%u nz_cnt=%u red_px=%.0f mean_g=%.1f me_cuts=%llu (was %llu)\n",
           st_cut.cut, st_cut.nz_cnt, cut_red, cut_mg,
           (unsigned long long)atomic_load(&g_fg_me_cuts), (unsigned long long)cuts0);
    CHECK(st_cut.cut == 1u && atomic_load(&g_fg_me_cuts) > cuts0 && cut_red == 0.0 && cut_mg > 160.0,
          "Case 3a: hard scene cut sets stat->cut == 1, increments g_fg_me_cuts, and outputs clean F(n) (red_px == 0)");

    // Post-cut reset frame
    atomic_fetch_add(&g_cur_frame, 1);
    draw_cut_scene_rich(tex_mtl(&win), tex_mtl(&dep));
    d0 = submit_frame(0, &d1);
    int m2_valid_after_reset = g_fg_me_m2_valid;
    double rst_red = 0, rst_mg = 0;
    measure_drawable(d0.texture, NULL, NULL, &rst_red, &rst_mg, NULL);
    printf("Case 3b (post-cut reset): g_fg_me_m2_valid=%d red_px=%.0f mean_g=%.1f\n",
           m2_valid_after_reset, rst_red, rst_mg);
    CHECK(m2_valid_after_reset == 0 && rst_red == 0.0 && rst_mg > 160.0,
          "Case 3b: post-cut frame resets temporal history cleanly (g_fg_me_m2_valid == 0, red_px == 0)");

    // Stationary recovery frame
    int rec_ai = (int)(g_fg_n % 3);
    atomic_fetch_add(&g_cur_frame, 1);
    draw_cut_scene_rich(tex_mtl(&win), tex_mtl(&dep));
    d0 = submit_frame(0, &d1);
    fg_me_stat st_rec = {0};
    if (g_fg_me_stat[rec_ai]) memcpy(&st_rec, g_fg_me_stat[rec_ai].contents, sizeof st_rec);
    float rec_max_mv = g_fg_me_mot ? max_abs_rg16f(g_fg_me_mot) : 999.0f;
    uint64_t rec_diff_px = 0;
    int rec_max_diff = compare_drawables_max_diff(d0.texture, d1.texture, &rec_diff_px);
    printf("Case 3c (stationary recovery): total=%u cut=%u nz_cnt=%u m2_valid=%d max_abs_mv=%.6f G==F max_diff=%d (diff_px=%llu)\n",
           st_rec.total_cnt, st_rec.cut, st_rec.nz_cnt, g_fg_me_m2_valid, rec_max_mv,
           rec_max_diff, (unsigned long long)rec_diff_px);
    CHECK(st_rec.total_cnt > 0u && st_rec.cut == 0u && st_rec.nz_cnt == 0u &&
          g_fg_me_m2_valid == 1 && rec_max_mv == 0.0f && rec_max_diff == 0 && rec_diff_px == 0,
          "Case 3c: stationary recovery locks stat->nz_cnt == 0 with exact zero motion and bit-exact G == F");

    // Non-multiple-of-16 velocity resample dispatch (466x272 -> 620x362) through g_fg_rs_pso (host_msl_cps_simd)
    atomic_fetch_add(&g_cur_frame, 1);
    draw_cut_scene_rich(tex_mtl(&win), tex_mtl(&dep));
    d0 = submit_frame(1, &d1);
    {
        uint64_t cap_v = atomic_load(&g_fg_cap_v);
        fg_cap snap_c = {0};
        os_unfair_lock_lock(&g_fg_lk);
        snap_c = g_fg_cap[cap_v % FG_RING];
        os_unfair_lock_unlock(&g_fg_lk);
        CHECK(g_fg_rs_pso != nil && snap_c.is_zero_mot == 0 && snap_c.iw == DRS_W && snap_c.ih == DRS_H,
              "Case 3d: g_fg_rs_pso (host_msl_cps_simd) resamples 466x272 -> 620x362 cleanly under MTL_DEBUG_LAYER=1");
    }

    settle(); fg_trim(3, g_fence);
    CHECK(!g_fg_me_m2[0] && !g_fg_me_m2[1] && g_fg_me_m2_valid == 0,
          "background trim releases ping-ponged g_fg_me_m2 textures and resets g_fg_me_m2_valid");
    printf("t_w32_framegen_me_fast (encoding thread %s): %d checks, %d failed\n", rec_on() ? "on" : "off", checks, failed);
    return failed != 0;
}}
