// Wave 34 Track 1: Core AI Metal 4 inline L1 optical-flow refiner (MTL4MachineLearningCommandEncoder,
// 128-byte-strided MTLTensor, MTLStageMachineLearning barriers) and Metal 4.1 MetalPerformancePrimitives
// (mpp::tensor_ops::matmul2d 16x16x16) verification under MTL_DEBUG_LAYER=1 (DM_NVN_ENC_THREAD=0 and 1).
// Verified:
//   0. Core AI embedded .mtlpackage unpacks & loads via [g_dev newLibraryWithURL:error:], builds
//      MTL4MachineLearningPipelineState (g_fg_ml_pso != nil) with 128B-strided MTLTensor (stride%64==0),
//      and compiles fg_ml_pack_l1, fg_ml_apply_l1, and fg_mpp_matmul16x16 cleanly.
//   1. Metal 4.1 MetalPerformancePrimitives fg_mpp_matmul16x16 (16x16x16 execution_simdgroup) executes
//      on a Metal 4 command buffer and matches CPU FP32 reference (max_abs_err < 1e-2).
//   2. Stationary bypass preserves exact zero motion and bit-exact G == F (max_diff == 0).
//   3. Sub-pixel + cel-shaded flat-patch pan tracking runs Core AI ML inline (g_fg_ml_runs > 0,
//      g_fg_me_m1_ml != nil), tracks smoothly (worst_err <= 3.0 px), and keeps static HUD pinned
//      (hud_pin_frac >= 0.90, hud_mean_v <= 0.5).
//   4. Eco-60 low-power mode skips Core AI ML dispatch cleanly while keeping block-match ME active,
//      and resumes ML dispatch when Eco-60 is turned back off.
//   5. Hard scene cut (stat->cut == 1) -> post-cut reset -> stationary recovery (max_diff == 0).
//   6. Background trim fg_trim(3, g_fence) releases g_fg_ml_pso, g_fg_ml_heap, g_fg_me_m1_ml, and all
//      ML buffers/tensors cleanly.
#include "../nvn/nvn_mtl.m"
#include "t_mtl4.h"
#include <objc/runtime.h>

int test_focus = 1, test_fullscreen, test_variable_refresh, test_game_fps = 30, test_screen_hz, test_match_fps;
uint64_t test_focus_since;

static _Atomic int test_thermal, test_low_power;
int dm_thermal_now(void) { return atomic_load(&test_thermal); }
int dm_low_power_now(void) { return atomic_load(&test_low_power); }

@interface FakeLinkUpdateW34 : NSObject
@property id<CAMetalDrawable> drawable;
@property CFTimeInterval targetPresentationTimestamp;
@property CFTimeInterval targetTimestamp;
@end
@implementation FakeLinkUpdateW34
@end

static CAMetalLayer *g_test_layer;
void *front_metal_layer(void) { return (__bridge void *)g_test_layer; }
module_t *module_of(const void *p) { (void)p; return NULL; }
module_t *g_mod; int g_nmod;
void svc_thread_dump(void) {}
uint64_t now_ns(void) { return bp_now(); }

static int checks, failed;
#define CHECK(c, label) do { checks++; if (!(c)) { failed++; fprintf(stderr, "FAIL: %s\n", label); } else printf("ok: %s\n", label); } while (0)

// Non-multiple-of-16 output geometry (L1 = 234x135 -> 128B-strided tensor row stride = 256 FP16 elements)
enum { OW = 934, OH = 538, DRS_W = 622, DRS_H = 358, SQ = 64 };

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

static int hud_kind(int i, int j) {
    if (i < 6 || i >= 132 || j < 42 || j >= 90) return 0;
    static const int px[4] = { 10, 48, 86, 124 };
    static const int py[2] = { 46, 82 };
    for (int a = 0; a < 4; a++) {
        for (int b = 0; b < 2; b++) {
            if (i >= px[a] && i < px[a] + 4 && j >= py[b] && j < py[b] + 4) return 2;
            if (i >= px[a] - 4 && i < px[a] + 8 && j >= py[b] - 4 && j < py[b] + 8) return 1;
        }
    }
    return 0;
}

// Scene with cel-shaded flat-interior outlined block + textured panning background + static HUD
static void draw_cel_pan_scene(float fx, float fy, float shift_x, float shift_y, id<MTLTexture> win, id<MTLTexture> dep) {
    static __fp16 *wbuf; static float *dbuf;
    if (!wbuf) { wbuf = malloc((size_t)OW * OH * 8); dbuf = malloc((size_t)OW * OH * 4); }
    int ix = (int)floorf(fx), iy = (int)floorf(fy);
    for (int j = 0; j < OH; j++) {
        for (int i = 0; i < OW; i++) {
            int hk = hud_kind(i, j);
            int in_sq = i >= ix && i < ix + SQ && j >= iy && j < iy + SQ;
            int in_outline = !in_sq && i >= ix - 4 && i < ix + SQ + 4 && j >= iy - 4 && j < iy + SQ + 4;
            __fp16 *q = wbuf + 4 * (j * OW + i);
            if (hk == 2) {
                q[0] = (__fp16)1.0f; q[1] = (__fp16)1.0f; q[2] = (__fp16)1.0f; q[3] = (__fp16)1.0f;
            } else if (hk == 1) {
                q[0] = (__fp16)0.04f; q[1] = (__fp16)0.04f; q[2] = (__fp16)0.04f; q[3] = (__fp16)1.0f;
            } else if (in_sq) {
                // Flat cel-shaded red interior with crisp dark outline
                int lx = i - ix, ly = j - iy;
                float pat = (lx >= 10 && lx < SQ - 10 && ly >= 10 && ly < SQ - 10)
                          ? 0.86f
                          : ((((lx >> 3) ^ (ly >> 3)) & 1) ? 0.98f : 0.72f);
                q[0] = (__fp16)pat; q[1] = (__fp16)0.05f; q[2] = (__fp16)0.05f; q[3] = (__fp16)1.0f;
            } else if (in_outline) {
                q[0] = (__fp16)0.02f; q[1] = (__fp16)0.02f; q[2] = (__fp16)0.02f; q[3] = (__fp16)1.0f;
            } else if (i >= 180 && i < 620 && j >= 140 && j < 430) {
                q[0] = (__fp16)0.10f; q[1] = (__fp16)0.10f; q[2] = (__fp16)0.10f; q[3] = (__fp16)1.0f;
            } else {
                float u = (float)i - shift_x, v = (float)j - shift_y;
                float wave = 0.24f * sinf(u * 0.08f + v * 0.04f) + 0.16f * cosf(v * 0.10f - u * 0.05f);
                float lum = 0.40f + wave;
                if (lum < 0.06f) lum = 0.06f;
                else if (lum > 0.74f) lum = 0.74f;
                q[0] = (__fp16)lum; q[1] = (__fp16)lum; q[2] = (__fp16)lum; q[3] = (__fp16)1.0f;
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
    upload_tex(win, wbuf, 8);
    upload_tex(dep, dbuf, 4);
}

static void draw_cut_scene_bright(id<MTLTexture> win, id<MTLTexture> dep) {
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
    FakeLinkUpdateW34 *u = [FakeLinkUpdateW34 new];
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
            const uint8_t *q = r + 4 * i;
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
            } else if (ox >= 640 && ox < 900 && oy >= 120 && oy < 480) {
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

// Case 1: Verify Metal 4.1 MetalPerformancePrimitives matmul2d (16x16x16) kernel against CPU FP32 reference
static int test_mpp_matmul16x16(double *max_err_out) {
    NSError *e = nil;
    id<MTLLibrary> lib = host_msl_lib(g_dev, "framegen", &e);
    id<MTL4Compiler> comp = mtl_comp4();
    id<MTLComputePipelineState> pso = (lib && comp) ? host_msl_cps(comp, lib, @"fg_mpp_matmul16x16", nil, &e) : nil;
    if (!pso) {
        fprintf(stderr, "fg_mpp_matmul16x16 PSO error: %s\n", e ? e.localizedDescription.UTF8String : "nil");
        return 0;
    }
    id<MTLBuffer> ba = [g_dev newBufferWithLength:16 * 16 * sizeof(__fp16) options:MTLResourceStorageModeShared];
    id<MTLBuffer> bb = [g_dev newBufferWithLength:16 * 16 * sizeof(__fp16) options:MTLResourceStorageModeShared];
    id<MTLBuffer> bc = [g_dev newBufferWithLength:16 * 16 * sizeof(float) options:MTLResourceStorageModeShared];
    __fp16 *a = (__fp16 *)ba.contents;
    __fp16 *b = (__fp16 *)bb.contents;
    float *c = (float *)bc.contents;
    memset(c, 0, 16 * 16 * sizeof(float));
    for (int r = 0; r < 16; r++) {
        for (int k = 0; k < 16; k++) {
            a[r * 16 + k] = (__fp16)(0.25f * sinf((float)(r * 3 + k + 1) * 0.37f));
            b[r * 16 + k] = (__fp16)(0.25f * cosf((float)(r + k * 5 + 2) * 0.29f));
        }
    }
    MTL4ArgumentTableDescriptor *ad = [MTL4ArgumentTableDescriptor new];
    ad.maxBufferBindCount = 3; ad.initializeBindings = YES;
    id<MTL4ArgumentTable> at = [g_dev newArgumentTableWithDescriptor:ad error:&e];
    if (!at) return 0;
    T4 *cb = t4_begin();
    t4_use(cb, ba); t4_use(cb, bb); t4_use(cb, bc);
    id<MTL4ComputeCommandEncoder> ce = t4_compute(cb);
    [ce setComputePipelineState:pso];
    [ce setArgumentTable:at];
    [at setAddress:ba.gpuAddress atIndex:0];
    [at setAddress:bb.gpuAddress atIndex:1];
    [at setAddress:bc.gpuAddress atIndex:2];
    NSUInteger sgw = pso.threadExecutionWidth ? pso.threadExecutionWidth : 32;
    [ce dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(sgw, 1, 1)];
    t4_end(cb, ce);
    t4_wait(cb);

    // Check both row-major C = A * B and column-major convention (dextents<int,2>(16,16) in MPP is col-fastest)
    double max_err_rm = 0.0, max_err_cm = 0.0;
    for (int r = 0; r < 16; r++) {
        for (int col = 0; col < 16; col++) {
            float ref_rm = 0.0f, ref_cm = 0.0f;
            for (int k = 0; k < 16; k++) {
                ref_rm += (float)a[r * 16 + k] * (float)b[k * 16 + col];
                ref_cm += (float)a[k * 16 + r] * (float)b[col * 16 + k];
            }
            double erm = fabs((double)c[r * 16 + col] - (double)ref_rm);
            double ecm = fabs((double)c[col * 16 + r] - (double)ref_cm);
            if (erm > max_err_rm) max_err_rm = erm;
            if (ecm > max_err_cm) max_err_cm = ecm;
        }
    }
    double best = max_err_rm < max_err_cm ? max_err_rm : max_err_cm;
    if (max_err_out) *max_err_out = best;
    printf("Case 1 (MPP matmul2d 16x16x16): max_tg=%lu sgw=%lu err_rm=%.6f err_cm=%.6f best=%.6f\n",
           (unsigned long)pso.maxTotalThreadsPerThreadgroup, (unsigned long)sgw, max_err_rm, max_err_cm, best);
    return best < 1e-2;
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
    unsetenv("DM_FRAMEGEN_ECO");
    unsetenv("DM_FRAMEGEN_MODE");
    unsetenv("DM_PRESET");

    mtl_init();
    if (!fg_supported()) {
        printf("t_w34_framegen_coreai_ml: no Metal 4 MetalFX frame interpolator on %s; skipped\n", g_dev.name.UTF8String);
        return 0;
    }

    // -------------------------------------------------------------------------
    // Case 0: Core AI .mtlpackage + MTL4MachineLearningPipelineState + 128B MTLTensor
    // -------------------------------------------------------------------------
    int me_ok = fg_me_init();
    int ml_ok = fg_ml_init();
    uint64_t me_w[3] = {0}, me_h[3] = {0};
    fg_me_pyramid_dims(OW, OH, me_w, me_h);
    int ml_res_ok = ml_ok && fg_ml_ensure_res((NSUInteger)me_w[1], (NSUInteger)me_h[1], 0);
    res_commit();
    printf("Case 0 (Core AI init): me_ok=%d ml_ok=%d ml_res_ok=%d pkg=%s (%u B) L1=%llux%llu stride=%lu heap=%lu B\n",
           me_ok, ml_ok, ml_res_ok, FG_COREAI_PKG_HASH, FG_COREAI_PKG_TOTAL_BYTES,
           (unsigned long long)me_w[1], (unsigned long long)me_h[1],
           (unsigned long)g_fg_ml_in_stride,
           (unsigned long)(g_fg_ml_heap ? g_fg_ml_heap.size : 0));
    CHECK(me_ok && ml_ok && ml_res_ok && g_fg_ml_lib != nil && g_fg_ml_pso != nil && g_fg_ml_heap != nil &&
          g_fg_me_pso_ml_pack != nil && g_fg_me_pso_ml_apply != nil && g_fg_me_m1_ml != nil &&
          g_fg_ml_in_ten[0] != nil && g_fg_ml_out_ten[0] != nil && (g_fg_ml_in_stride % 64) == 0,
          "Case 0: Core AI .mtlpackage loads, builds MTL4MachineLearningPipelineState and 128B-strided MTLTensor");

    // -------------------------------------------------------------------------
    // Case 1: Metal 4.1 MetalPerformancePrimitives matmul2d 16x16x16
    // -------------------------------------------------------------------------
    double mpp_err = 999.0;
    int mpp_ok = test_mpp_matmul16x16(&mpp_err);
    CHECK(mpp_ok && mpp_err < 1e-2,
          "Case 1: Metal 4.1 MetalPerformancePrimitives fg_mpp_matmul16x16 matches CPU FP32 reference (err < 1e-2)");

    g_test_layer = offscreen_layer();
    mtl_present_layer(OW, OH);
    g_dm_present_link = 1; g_link_started = 1; g_link_owns_layer = 1;
    g_delegate = [NvMetalDisplayLinkDelegate new];
    g_ts = CACurrentMediaTime() + 1;

    __block tex_t win = make_tex(99801, OW, OH, NVN_FORMAT_RGBA16F);
    __block tex_t dep = make_tex(99802, OW, OH, NVN_FORMAT_DEPTH32F);
    __block tex_t decoy_dep = make_tex(99803, OW, OH, NVN_FORMAT_DEPTH32F);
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
    float x0 = 210.0f, y0 = 310.0f;

    // Warm-up: 2 frames to trigger capture & create MetalFX interpolator
    for (int k = 0; k < 2; k++) {
        atomic_fetch_add(&g_cur_frame, 1);
        draw_cel_pan_scene(x0, y0, 0.0f, 0.0f, tex_mtl(&win), tex_mtl(&dep));
        d0 = submit_frame(&d1);
    }
    for (int i = 0; i < 500 && interp_state() < 2; i++) usleep(10000);
    CHECK(interp_state() == 2, "MetalFX interpolator created for Core AI FrameGen test");

    // -------------------------------------------------------------------------
    // Case 2: Stationary Bypass
    // -------------------------------------------------------------------------
    int still_ai = 0;
    for (int k = 0; k < 3; k++) {
        still_ai = (int)(g_fg_n % 3);
        atomic_fetch_add(&g_cur_frame, 1);
        draw_cel_pan_scene(x0, y0, 0.0f, 0.0f, tex_mtl(&win), tex_mtl(&dep));
        d0 = submit_frame(&d1);
    }
    fg_me_stat st_still = {0};
    if (g_fg_me_stat[still_ai]) memcpy(&st_still, g_fg_me_stat[still_ai].contents, sizeof st_still);
    float still_max_mv = g_fg_me_mot ? max_abs_rg16f(g_fg_me_mot) : 999.0f;
    uint64_t still_diff_px = 0;
    int still_max_diff = compare_drawables_max_diff(d0.texture, d1.texture, &still_diff_px);
    printf("Case 2 (stationary bypass): total=%u cut=%u nz=%u max_mv=%.6f G==F max_diff=%d diff_px=%llu\n",
           st_still.total_cnt, st_still.cut, st_still.nz_cnt, still_max_mv, still_max_diff, (unsigned long long)still_diff_px);
    CHECK(st_still.total_cnt > 0u && st_still.cut == 0u && st_still.nz_cnt == 0u &&
          still_max_mv == 0.0f && still_max_diff == 0 && still_diff_px == 0,
          "Case 2: stationary bypass keeps exact zero motion and bit-exact G == F (max_diff == 0)");

    // -------------------------------------------------------------------------
    // Case 3: Sub-Pixel + Cel-Shaded Flat-Patch Pan Tracking with Core AI ML
    // -------------------------------------------------------------------------
    enum { PAN_FRAMES = 6 };
    float dx = 22.5f, dy = -11.25f;
    uint64_t ml_runs_before = atomic_load(&g_fg_ml_runs);
    double worst_err_x = 0.0, worst_err_y = 0.0;
    int steady_track_ok = 1;
    double pan_gpu_samples[PAN_FRAMES];
    int pan_gpu_n = 0;
    for (int step = 1; step <= PAN_FRAMES; step++) {
        int g0 = gpu_sample_count();
        float px = x0 + (float)step * dx;
        float py = y0 + (float)step * dy;
        atomic_fetch_add(&g_cur_frame, 1);
        draw_cel_pan_scene(px, py, (float)step * dx, (float)step * dy, tex_mtl(&win), tex_mtl(&dep));
        d0 = submit_frame(&d1);
        double ms = last_fg_gpu_ms(g0);
        if (ms > 0.0 && pan_gpu_n < PAN_FRAMES) pan_gpu_samples[pan_gpu_n++] = ms;
        double cx = 0, cy = 0, nred = 0;
        measure_drawable(d0.texture, &cx, &cy, &nred, NULL, NULL);
        double mx = (double)floorf(px) - (double)dx / 2.0 + (double)SQ / 2.0;
        double my = (double)floorf(py) - (double)dy / 2.0 + (double)SQ / 2.0;
        double ex = fabs(cx - mx), ey = fabs(cy - my);
        printf("Case 3 (Core AI cel pan) frame %d: gen (%.2f, %.2f) vs mid (%.2f, %.2f) err=(%.2f, %.2f) red=%.0f gpu=%.3f ms\n",
               step, cx, cy, mx, my, ex, ey, nred, ms);
        if (step >= 3) {
            if (ex > worst_err_x) worst_err_x = ex;
            if (ey > worst_err_y) worst_err_y = ey;
            if (!(ex <= 3.0 && ey <= 3.0 && nred >= SQ * SQ * 0.6)) steady_track_ok = 0;
        }
    }
    uint64_t ml_runs_after = atomic_load(&g_fg_ml_runs);
    double bg_mean_vx = 0.0, hud_mean_v = 999.0, hud_pin_frac = 0.0;
    int hud_cnt = 0;
    if (g_fg_me_mot) measure_hud_motion(g_fg_me_mot, &bg_mean_vx, &hud_mean_v, &hud_pin_frac, &hud_cnt);
    double gpu_p50 = 0.0;
    if (pan_gpu_n > 0) {
        qsort(pan_gpu_samples, (size_t)pan_gpu_n, sizeof(double), cmp_double);
        gpu_p50 = pan_gpu_samples[pan_gpu_n / 2];
    }
    printf("Case 3 summary: ml_runs=%llu (delta=%llu) worst_err=(%.2f, %.2f) bg_mean_|vx|=%.2f hud_mean_|v|=%.3f (pinned=%.1f%%, n=%d) gpu_p50=%.3f ms\n",
           (unsigned long long)ml_runs_after, (unsigned long long)(ml_runs_after - ml_runs_before),
           worst_err_x, worst_err_y, bg_mean_vx, hud_mean_v, hud_pin_frac * 100.0, hud_cnt, gpu_p50);
    CHECK(ml_runs_after > ml_runs_before && g_fg_me_m1_ml != nil,
          "Case 3: Core AI MTL4MachineLearningCommandEncoder executed inline during pan (g_fg_ml_runs incremented)");
    CHECK(steady_track_ok,
          "Case 3: sub-pixel cel-shaded pan centroid tracking <= 3.0 px on frames 3..6");
    CHECK(bg_mean_vx >= 6.0 && hud_cnt > 0 && hud_mean_v <= 0.5 && hud_pin_frac >= 0.90,
          "Case 3: static HUD stays pinned (pinned >= 90%, mean |v| <= 0.5) while background pans");

    // -------------------------------------------------------------------------
    // Case 4: Eco-60 Low-Power ML Skip
    // -------------------------------------------------------------------------
    atomic_store_explicit(&g_fg_mode_eco, 1, memory_order_relaxed);
    uint64_t eco_ml0 = atomic_load(&g_fg_ml_runs);
    uint64_t eco_me0 = atomic_load(&g_fg_me_runs);
    for (int step = PAN_FRAMES + 1; step <= PAN_FRAMES + 2; step++) {
        float px = x0 + (float)step * dx;
        float py = y0 + (float)step * dy;
        atomic_fetch_add(&g_cur_frame, 1);
        draw_cel_pan_scene(px, py, (float)step * dx, (float)step * dy, tex_mtl(&win), tex_mtl(&dep));
        d0 = submit_frame(&d1);
    }
    uint64_t eco_ml1 = atomic_load(&g_fg_ml_runs);
    uint64_t eco_me1 = atomic_load(&g_fg_me_runs);
    atomic_store_explicit(&g_fg_mode_eco, 0, memory_order_relaxed);
    atomic_fetch_add(&g_cur_frame, 1);
    draw_cel_pan_scene(x0 + (float)(PAN_FRAMES + 3) * dx, y0 + (float)(PAN_FRAMES + 3) * dy,
                       (float)(PAN_FRAMES + 3) * dx, (float)(PAN_FRAMES + 3) * dy, tex_mtl(&win), tex_mtl(&dep));
    d0 = submit_frame(&d1);
    uint64_t eco_ml2 = atomic_load(&g_fg_ml_runs);
    printf("Case 4 (Eco-60 ML skip): eco_ml_delta=%llu eco_me_delta=%llu resume_ml_delta=%llu\n",
           (unsigned long long)(eco_ml1 - eco_ml0), (unsigned long long)(eco_me1 - eco_me0),
           (unsigned long long)(eco_ml2 - eco_ml1));
    CHECK(eco_ml1 == eco_ml0 && eco_me1 > eco_me0 && eco_ml2 > eco_ml1,
          "Case 4: Eco-60 skips Core AI ML pass while keeping block-match ME active, and resumes ML after Eco-60 off");

    // -------------------------------------------------------------------------
    // Case 5: Hard Scene Cut -> Reset -> Stationary Recovery
    // -------------------------------------------------------------------------
    int cut_ai = (int)(g_fg_n % 3);
    atomic_fetch_add(&g_cur_frame, 1);
    draw_cut_scene_bright(tex_mtl(&win), tex_mtl(&dep));
    d0 = submit_frame(&d1);
    fg_me_stat st_cut = {0};
    if (g_fg_me_stat[cut_ai]) memcpy(&st_cut, g_fg_me_stat[cut_ai].contents, sizeof st_cut);
    double cut_red = 0, cut_mg = 0;
    measure_drawable(d0.texture, NULL, NULL, &cut_red, &cut_mg, NULL);
    CHECK(st_cut.cut == 1u && cut_red == 0.0 && cut_mg > 160.0,
          "Case 5a: hard scene cut sets stat->cut == 1 and outputs clean F(n)");

    // Post-cut reset + stationary recovery
    atomic_fetch_add(&g_cur_frame, 1);
    draw_cut_scene_bright(tex_mtl(&win), tex_mtl(&dep));
    d0 = submit_frame(&d1);

    atomic_fetch_add(&g_cur_frame, 1);
    draw_cut_scene_bright(tex_mtl(&win), tex_mtl(&dep));
    d0 = submit_frame(&d1);
    uint64_t rec_diff_px = 0;
    int rec_max_diff = compare_drawables_max_diff(d0.texture, d1.texture, &rec_diff_px);
    CHECK(rec_max_diff == 0 && rec_diff_px == 0,
          "Case 5b: post-cut stationary recovery produces bit-exact G == F (max_diff == 0)");

    // -------------------------------------------------------------------------
    // Case 6: Background Trim Full Release of All ML Resources
    // -------------------------------------------------------------------------
    settle();
    fg_trim(3, g_fence);
    int all_ml_nil = (g_fg_ml_pso == nil && g_fg_ml_heap == nil && g_fg_me_m1_ml == nil);
    for (int i = 0; i < 3; i++) {
        all_ml_nil &= (g_fg_ml_in_buf[i] == nil && g_fg_ml_out_buf[i] == nil &&
                       g_fg_ml_in_ten[i] == nil && g_fg_ml_out_ten[i] == nil);
    }
    CHECK(all_ml_nil,
          "Case 6: fg_trim(3) releases g_fg_ml_pso, g_fg_ml_heap, g_fg_me_m1_ml, and all ML buffers/tensors");

    printf("t_w34_framegen_coreai_ml (encoding thread %s): %d checks, %d failed\n", rec_on() ? "on" : "off", checks, failed);
    return failed != 0;
}}
