// Wave 28 Track A: Precompiled FrameGen host MSL (dm/gfx/msl/framegen.metal) & fast Apple Silicon GPU motion estimator.
// Structured after t_w27_framegen_sw1.m for live Apple Silicon verification under MTL_DEBUG_LAYER=1
// (with both DM_NVN_ENC_THREAD=0 and DM_NVN_ENC_THREAD=1).
// Verified:
//   1. Zero runtime shader compiles: swizzles newLibraryWithSource:options:error: on g_dev right after mtl_init()
//      and asserts g_src_compiles == 0 after Switch 1 Frame Gen + Host GPU ME + scene cut + velocity resample.
//   2. Fused single-pass 3-level luma pyramid (fg_me_pyramid): dispatches directly on both odd 480x270 -> 240x135 -> 120x68
//      and small clamped 32x18 -> 16x16 -> 8x8 test patterns and asserts L0, L1, L2 match a CPU reference within <= 2/255
//      across every texel.
//   3. Host Metal 4 GPU ME midpoint accuracy (<= 3.5 px) on both small (12, -8) and large (40, 20) displacements,
//      exact (0, 0) motion on a static frame (me_cuts == 0), hard scene-cut guard (red_px == 0), and mean generated-frame
//      GPU time in ms from g_fg_gpu.
#include "../nvn/nvn_mtl.m"
#include "t_mtl4.h"
#include <objc/runtime.h>

int test_focus = 1, test_fullscreen, test_variable_refresh, test_game_fps = 30, test_screen_hz, test_match_fps;
uint64_t test_focus_since;

static _Atomic int test_thermal, test_low_power;
int dm_thermal_now(void) { return atomic_load(&test_thermal); }
int dm_low_power_now(void) { return atomic_load(&test_low_power); }

@interface FakeLinkUpdateW28 : NSObject
@property id<CAMetalDrawable> drawable;
@property CFTimeInterval targetPresentationTimestamp;
@property CFTimeInterval targetTimestamp;
@end
@implementation FakeLinkUpdateW28
@end

static CAMetalLayer *g_test_layer;
void *front_metal_layer(void) { return (__bridge void *)g_test_layer; }
module_t *module_of(const void *p) { (void)p; return NULL; }
module_t *g_mod; int g_nmod;
void svc_thread_dump(void) {}
uint64_t now_ns(void) { return bp_now(); }

static int g_src_compiles;
static IMP g_old_src;
static id src_hook(id self, SEL s, NSString *src, MTLCompileOptions *o, NSError **e) {
    g_src_compiles++;
    return ((id(*)(id, SEL, NSString *, MTLCompileOptions *, NSError **))g_old_src)(self, s, src, o, e);
}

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

static void upload_zero_vel(id<MTLTexture> vel) {
    size_t n = (size_t)vel.width * vel.height * 4;
    void *zeros = calloc(1, n);
    upload_tex(vel, zeros, 4);
    free(zeros);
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
    FakeLinkUpdateW28 *u = [FakeLinkUpdateW28 new];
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

static float readback_r8_max_err(id<MTLTexture> t, const float *ref) {
    NSUInteger w = t.width, h = t.height;
    NSUInteger row = (w + 255) & ~(NSUInteger)255;
    NSUInteger sz = row * h;
    id<MTLBuffer> b = [g_dev newBufferWithLength:sz options:MTLResourceStorageModeShared];
    T4 *cb = t4_begin(); id<MTL4ComputeCommandEncoder> e = t4_copy(cb); t4_use(cb, t); t4_use(cb, b);
    [e copyFromTexture:t sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(w, h, 1) toBuffer:b destinationOffset:0 destinationBytesPerRow:row destinationBytesPerImage:sz];
    t4_end(cb, e); t4_wait(cb);
    const uint8_t *p = b.contents;
    float max_err = 0.0f;
    for (NSUInteger y = 0; y < h; y++) {
        for (NSUInteger x = 0; x < w; x++) {
            float gv = (float)p[y * row + x] / 255.0f;
            float err = fabsf(gv - ref[y * w + x]);
            if (err > max_err) max_err = err;
        }
    }
    return max_err;
}

static void test_pyramid_case(NSUInteger w0, NSUInteger h0, NSUInteger w1, NSUInteger h1, NSUInteger w2, NSUInteger h2, const char *label) {
    CHECK(fg_me_init() && g_fg_me_pso_pyr != nil && g_fg_me_samp != nil, "fg_me_init ready for direct fg_me_pyramid dispatch");
    MTLTextureDescriptor *dc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:w0 height:h0 mipmapped:NO];
    dc.storageMode = MTLStorageModePrivate; dc.usage = MTLTextureUsageShaderRead;
    id<MTLTexture> col = [g_dev newTextureWithDescriptor:dc];

    MTLTextureUsage rw = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    MTLTextureDescriptor *d0 = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm width:w0 height:h0 mipmapped:NO];
    d0.storageMode = MTLStorageModePrivate; d0.usage = rw;
    id<MTLTexture> l0 = [g_dev newTextureWithDescriptor:d0];
    MTLTextureDescriptor *d1 = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm width:w1 height:h1 mipmapped:NO];
    d1.storageMode = MTLStorageModePrivate; d1.usage = rw;
    id<MTLTexture> l1 = [g_dev newTextureWithDescriptor:d1];
    MTLTextureDescriptor *d2 = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm width:w2 height:h2 mipmapped:NO];
    d2.storageMode = MTLStorageModePrivate; d2.usage = rw;
    id<MTLTexture> l2 = [g_dev newTextureWithDescriptor:d2];

    uint8_t *rgba = malloc((size_t)w0 * h0 * 4);
    float *ref0 = malloc((size_t)w0 * h0 * sizeof(float));
    float *ref1 = malloc((size_t)w1 * h1 * sizeof(float));
    float *ref2 = malloc((size_t)w2 * h2 * sizeof(float));

    for (NSUInteger y = 0; y < h0; y++) {
        for (NSUInteger x = 0; x < w0; x++) {
            uint8_t r = (uint8_t)((x * 37 + y * 17 + ((x ^ y) & 15) * 9) & 255);
            uint8_t g = (uint8_t)((x * 13 + y * 53 + ((x + y * 3) & 31) * 5) & 255);
            uint8_t b = (uint8_t)((x * 71 + y * 29 + (y & 7) * 23) & 255);
            uint8_t *q = rgba + 4 * (y * w0 + x);
            q[0] = r; q[1] = g; q[2] = b; q[3] = 255;
            float yv = 0.299f * ((float)r / 255.0f) + 0.587f * ((float)g / 255.0f) + 0.114f * ((float)b / 255.0f);
            if (yv < 0.0f) yv = 0.0f; else if (yv > 1.0f) yv = 1.0f;
            ref0[y * w0 + x] = yv;
        }
    }
    for (NSUInteger y = 0; y < h1; y++) {
        NSUInteger y0 = y * 2 < h0 ? y * 2 : h0 - 1;
        NSUInteger y1 = y * 2 + 1 < h0 ? y * 2 + 1 : h0 - 1;
        for (NSUInteger x = 0; x < w1; x++) {
            NSUInteger x0 = x * 2 < w0 ? x * 2 : w0 - 1;
            NSUInteger x1 = x * 2 + 1 < w0 ? x * 2 + 1 : w0 - 1;
            ref1[y * w1 + x] = 0.25f * (ref0[y0 * w0 + x0] + ref0[y0 * w0 + x1] + ref0[y1 * w0 + x0] + ref0[y1 * w0 + x1]);
        }
    }
    for (NSUInteger y = 0; y < h2; y++) {
        NSUInteger y0 = y * 2 < h1 ? y * 2 : h1 - 1;
        NSUInteger y1 = y * 2 + 1 < h1 ? y * 2 + 1 : h1 - 1;
        for (NSUInteger x = 0; x < w2; x++) {
            NSUInteger x0 = x * 2 < w1 ? x * 2 : w1 - 1;
            NSUInteger x1 = x * 2 + 1 < w1 ? x * 2 + 1 : w1 - 1;
            ref2[y * w2 + x] = 0.25f * (ref1[y0 * w1 + x0] + ref1[y0 * w1 + x1] + ref1[y1 * w1 + x0] + ref1[y1 * w1 + x1]);
        }
    }

    upload_tex(col, rgba, 4);

    fg_me_params mp = { .w0 = (uint32_t)w0, .h0 = (uint32_t)h0 };
    T4 *cb = t4_begin();
    id<MTL4ComputeCommandEncoder> ce = t4_compute(cb);
    t4_keep(cb, g_fg_me_pso_pyr);
    t4_tex(cb, ce, T4_CS, col, 0);
    t4_tex(cb, ce, T4_CS, l0, 1);
    t4_tex(cb, ce, T4_CS, l1, 2);
    t4_tex(cb, ce, T4_CS, l2, 3);
    t4_samp(cb, ce, T4_CS, g_fg_me_samp, 0);
    t4_bytes(cb, ce, T4_CS, &mp, sizeof mp, 0);
    NSUInteger pw = w0, ph = h0;
    if (w1 * 2 > pw) pw = w1 * 2;
    if (w2 * 4 > pw) pw = w2 * 4;
    if (h1 * 2 > ph) ph = h1 * 2;
    if (h2 * 4 > ph) ph = h2 * 4;
    [ce setComputePipelineState:g_fg_me_pso_pyr];
    [ce dispatchThreadgroups:MTLSizeMake((pw + 15) / 16, (ph + 15) / 16, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
    t4_end(cb, ce);
    long st = t4_wait(cb);

    float e0 = readback_r8_max_err(l0, ref0);
    float e1 = readback_r8_max_err(l1, ref1);
    float e2 = readback_r8_max_err(l2, ref2);
    float tol = 2.0f / 255.0f + 1e-6f;
    printf("pyramid %s: max_err L0=%.5f L1=%.5f L2=%.5f (tol=%.5f)\n", label, e0, e1, e2, tol);
    CHECK(st == MTLCommandBufferStatusCompleted && e0 <= tol && e1 <= tol && e2 <= tol, label);

    free(rgba); free(ref0); free(ref1); free(ref2);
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
        printf("t_w28_framegen_perf: no Metal 4 MetalFX frame interpolator on %s; skipped\n", g_dev.name.UTF8String);
        return 0;
    }

    // 1. Swizzle newLibraryWithSource:options:error: right after mtl_init() to guarantee 0 runtime compiles
    Method src_m = class_getInstanceMethod([(id)g_dev class], @selector(newLibraryWithSource:options:error:));
    CHECK(src_m != NULL, "MTLDevice exposes newLibraryWithSource:options:error: for swizzling");
    if (src_m) g_old_src = method_setImplementation(src_m, (IMP)src_hook);

    // 2. Direct fused single-pass fg_me_pyramid accuracy vs CPU reference (odd L1 & small clamped L1)
    test_pyramid_case(480, 270, 240, 135, 120, 68, "fg_me_pyramid 480x270 -> 240x135 -> 120x68 matches CPU <= 2/255");
    test_pyramid_case(32, 18, 16, 16, 8, 8, "fg_me_pyramid 32x18 -> 16x16 -> 8x8 matches CPU <= 2/255");

    // 3. End-to-end Switch 1 Frame Gen + Host GPU ME + static exact (0,0) + scene cut + velocity resample
    g_test_layer = offscreen_layer();
    mtl_present_layer(OW, OH);
    g_dm_present_link = 1; g_link_started = 1; g_link_owns_layer = 1;
    g_delegate = [NvMetalDisplayLinkDelegate new];
    g_ts = CACurrentMediaTime() + 1;

    __block tex_t win = make_tex(98001, OW, OH, NVN_FORMAT_RGBA16F);
    __block tex_t dep = make_tex(98002, OW, OH, NVN_FORMAT_DEPTH32F);
    __block tex_t decoy_dep = make_tex(98003, OW, OH, NVN_FORMAT_DEPTH32F);
    __block tex_t vel = make_tex(98004, 480, 270, NVN_FORMAT_RG16F);
    mtl_tex_init(&win); mtl_tex_init(&dep); mtl_tex_init(&decoy_dep); mtl_tex_init(&vel);
    upload_zero_vel(tex_mtl(&vel));

    const double per = 2.0 / 60.0;
    static const NSUInteger drs_rect[4] = {0, 0, DRS_W, DRS_H};
    static const NSUInteger full_rect[4] = {0, 0, OW, OH};

    id<CAMetalDrawable> (^run_sw1_frame)(int, int, int, int, id<CAMetalDrawable> *) =
        ^id<CAMetalDrawable>(int x, int y, int is_cut, int with_vel_rs, id<CAMetalDrawable> *second) {
        atomic_fetch_add(&g_cur_frame, 1);
        id<MTLTexture> dt = tex_mtl(&dep), ddt = tex_mtl(&decoy_dep), wt = tex_mtl(&win);
        if (is_cut) draw_cut_scene(wt, dt);
        else draw_scene_at(x, y, wt, dt);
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

    // Warm-up + create MetalFX interpolator
    int sx0 = 200, sy0 = 260, sdx = 12, sdy = -8;
    d0 = run_sw1_frame(sx0, sy0, 0, 0, &d1);
    d0 = run_sw1_frame(sx0 + sdx, sy0 + sdy, 0, 0, &d1);
    for (int i = 0; i < 500 && interp_state() < 2; i++) usleep(10000);
    CHECK(interp_state() == 2, "MetalFX interpolator created for Switch 1 DRS capture key");

    // 3a. Small displacement (12, -8)
    int k = 0;
    for (k = 2; k <= 7; k++) d0 = run_sw1_frame(sx0 + k * sdx, sy0 + k * sdy, 0, 0, &d1);
    k--;
    double cx = 0, cy = 0, nred = 0, mg = 0;
    measure_drawable(d0.texture, &cx, &cy, &nred, &mg);
    double mx = (sx0 + k * sdx) - sdx / 2.0 + SQ / 2.0;
    double my = (sy0 + k * sdy) - sdy / 2.0 + SQ / 2.0;
    printf("small disp (12, -8) frame %d: gen (%.1f, %.1f) vs mid (%.1f, %.1f), red=%.0f\n", k, cx, cy, mx, my, nred);
    CHECK(fabs(cx - mx) <= 3.5 && fabs(cy - my) <= 3.5 && nred >= SQ * SQ * 0.6,
          "Host Metal 4 GPU ME midpoint accuracy <= 3.5 px on small (12, -8) displacement");

    // 3b. Large displacement (40, 20)
    int lx0 = 180, ly0 = 140, ldx = 40, ldy = 20;
    for (k = 0; k <= 7; k++) d0 = run_sw1_frame(lx0 + k * ldx, ly0 + k * ldy, 0, 0, &d1);
    k--;
    measure_drawable(d0.texture, &cx, &cy, &nred, &mg);
    mx = (lx0 + k * ldx) - ldx / 2.0 + SQ / 2.0;
    my = (ly0 + k * ldy) - ldy / 2.0 + SQ / 2.0;
    printf("large disp (40, 20) frame %d: gen (%.1f, %.1f) vs mid (%.1f, %.1f), red=%.0f\n", k, cx, cy, mx, my, nred);
    CHECK(fabs(cx - mx) <= 3.5 && fabs(cy - my) <= 3.5 && nred >= SQ * SQ * 0.6,
          "Host Metal 4 GPU ME midpoint accuracy <= 3.5 px on large (40, 20) displacement");

    // 3c. Static frame: exact (0, 0) motion vectors, 0 false scene cuts
    int stx = lx0 + k * ldx, sty = ly0 + k * ldy;
    for (int i = 0; i < 4; i++) d0 = run_sw1_frame(stx, sty, 0, 0, &d1);
    measure_drawable(d0.texture, &cx, &cy, &nred, &mg);
    float max_mv = g_fg_me_mot ? max_abs_rg16f(g_fg_me_mot) : 999.0f;
    printf("static frame: gen (%.1f, %.1f) vs exact (%.1f, %.1f), max_abs_mv=%.6f, me_cuts=%llu\n",
           cx, cy, stx + SQ / 2.0, sty + SQ / 2.0, max_mv, (unsigned long long)atomic_load(&g_fg_me_cuts));
    CHECK(atomic_load(&g_fg_me_cuts) == 0 && max_mv == 0.0f && fabs(cx - (stx + SQ / 2.0)) <= 1.5 && fabs(cy - (sty + SQ / 2.0)) <= 1.5,
          "static frame produces exact (0, 0) motion with me_cuts == 0");

    // 3d. Hard scene-cut guard
    uint64_t cuts0 = atomic_load(&g_fg_me_cuts);
    d0 = run_sw1_frame(stx, sty, 1, 0, &d1);
    measure_drawable(d0.texture, &cx, &cy, &nred, &mg);
    printf("hard scene cut: red_px=%.0f mean_g=%.1f me_cuts=%llu\n", nred, mg, (unsigned long long)atomic_load(&g_fg_me_cuts));
    CHECK(atomic_load(&g_fg_me_cuts) > cuts0 && nred == 0 && mg > 180.0,
          "hard scene-cut guard outputs clean F(n) with red_px == 0");

    // 3e. Velocity resample path (fg_resample_motion via precompiled host MSL)
    d0 = run_sw1_frame(stx, sty, 0, 1, &d1);
    {
        uint64_t cap_v = atomic_load(&g_fg_cap_v);
        fg_cap snap_c = {0};
        os_unfair_lock_lock(&g_fg_lk);
        snap_c = g_fg_cap[cap_v % FG_RING];
        os_unfair_lock_unlock(&g_fg_lk);
        CHECK(g_fg_rs_pso != nil && snap_c.is_zero_mot == 0 && snap_c.iw == DRS_W && snap_c.ih == DRS_H,
              "velocity resample (fg_resample_motion) initialized and ran via precompiled framegen metallib");
    }

    // 4. Verify 0 runtime shader compiles across all framegen paths
    printf("runtime newLibraryWithSource: count = %d\n", g_src_compiles);
    CHECK(g_src_compiles == 0, "0 runtime newLibraryWithSource: compiles across ME + pyramid + scene cut + velocity resample");

    // 5. Report mean generated-frame GPU time from g_fg_gpu
    pthread_mutex_lock(&g_pq_mu);
    int n_gpu = g_fg_gpu_n < 600 ? g_fg_gpu_n : 600;
    double sum_gpu = 0.0;
    for (int i = 0; i < n_gpu; i++) sum_gpu += g_fg_gpu[i];
    pthread_mutex_unlock(&g_pq_mu);
    double mean_gpu = n_gpu > 0 ? sum_gpu / (double)n_gpu : 0.0;
    printf("generated-frame GPU time: mean %.3f ms over %d frames (me_runs=%llu)\n",
           mean_gpu, n_gpu, (unsigned long long)atomic_load(&g_fg_me_runs));
    CHECK(n_gpu > 0 && mean_gpu > 0.0, "recorded generated-frame GPU timing samples in g_fg_gpu");

    settle(); fg_trim(3, g_fence);
    printf("t_w28_framegen_perf (encoding thread %s): %d checks, %d failed\n", rec_on() ? "on" : "off", checks, failed);
    return failed != 0;
}}
