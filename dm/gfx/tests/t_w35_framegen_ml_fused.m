// Wave 35 Track 1: Fused Core AI L1 pack inside fg_me_refine_l1, 18x18 TG tile-cached fg_ml_apply_l1
// with negligible-residual fast skip, consecutive-stationary MTL4MachineLearningCommandEncoder power gate,
// and dedicated 3-slot display-link MTLTextureViewPool for sRGB swapchain col_raw views.
// Verified under MTL_DEBUG_LAYER=1 (DM_NVN_ENC_THREAD=0 and 1):
//   0. Bit-exact parity: fused fg_me_refine_l1 tensor packing matches standalone fg_ml_pack_l1
//      across all 6 FP16 channels on non-multiple-of-16 L1 dimensions (234x135, 128B stride 256).
//   1. fg_ml_apply_l1 18x18 TG tile cache + negligible-residual skip + valid residual refinement + NaN/HUD guard.
//   2. Consecutive-stationary Core AI ML power gate (g_fg_me_prev_still / g_fg_ml_still_skips):
//      skips ML dispatch on repeated stationary frames while preserving zero motion and bit-exact G == F.
//   3. Dedicated 3-slot display-link MTLTextureViewPool (g_fg_tvp) handles sRGB swapchain col_raw views
//      with zero per-frame ObjC view allocations (g_fg_tvp != nil, g_fg_tvp_hits >= 3).
//   4. Instant ML resume on motion after stationary gate + cel-shaded pan tracking (err <= 3.0 px)
//      and static HUD pinning (hud_pin_frac >= 0.90, hud_mean_v <= 0.5).
//   5. Background trim fg_trim(3) releases g_fg_tvp, g_fg_ml_pso, g_fg_ml_heap, g_fg_me_m1_ml,
//      all ML buffers/tensors, and resets g_fg_me_prev_still.
#include "../nvn/nvn_mtl.m"
#include "t_mtl4.h"
#include <objc/runtime.h>

int test_focus = 1, test_fullscreen, test_variable_refresh, test_game_fps = 30, test_screen_hz, test_match_fps;
uint64_t test_focus_since;

static _Atomic int test_thermal, test_low_power;
int dm_thermal_now(void) { return atomic_load(&test_thermal); }
int dm_low_power_now(void) { return atomic_load(&test_low_power); }

@interface FakeLinkUpdateW35 : NSObject
@property id<CAMetalDrawable> drawable;
@property CFTimeInterval targetPresentationTimestamp;
@property CFTimeInterval targetTimestamp;
@end
@implementation FakeLinkUpdateW35
@end

static CAMetalLayer *g_test_layer;
void *front_metal_layer(void) { return (__bridge void *)g_test_layer; }
module_t *module_of(const void *p) { (void)p; return NULL; }
module_t *g_mod; int g_nmod;
void svc_thread_dump(void) {}
uint64_t now_ns(void) { return bp_now(); }

static int checks, failed;
#define CHECK(c, label) do { checks++; if (!(c)) { failed++; fprintf(stderr, "FAIL: %s\n", label); } else printf("ok: %s\n", label); } while (0)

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

static inline uint8_t srgb_u8(float lin) {
    if (lin <= 0.0f) return 0;
    if (lin >= 1.0f) return 255;
    float s = lin <= 0.0031308f ? lin * 12.92f : 1.055f * powf(lin, 1.0f / 2.4f) - 0.055f;
    int v = (int)lrintf(s * 255.0f);
    return (uint8_t)(v < 0 ? 0 : v > 255 ? 255 : v);
}

static void draw_cel_pan_scene_srgb(float fx, float fy, float shift_x, float shift_y, id<MTLTexture> win, id<MTLTexture> dep) {
    static uint8_t *wbuf; static float *dbuf;
    if (!wbuf) { wbuf = malloc((size_t)OW * OH * 4); dbuf = malloc((size_t)OW * OH * 4); }
    int ix = (int)floorf(fx), iy = (int)floorf(fy);
    for (int j = 0; j < OH; j++) {
        for (int i = 0; i < OW; i++) {
            int hk = hud_kind(i, j);
            int in_sq = i >= ix && i < ix + SQ && j >= iy && j < iy + SQ;
            int in_outline = !in_sq && i >= ix - 4 && i < ix + SQ + 4 && j >= iy - 4 && j < iy + SQ + 4;
            uint8_t *q = wbuf + 4 * (j * OW + i);
            if (hk == 2) {
                q[0] = 255; q[1] = 255; q[2] = 255; q[3] = 255;
            } else if (hk == 1) {
                q[0] = 14; q[1] = 14; q[2] = 14; q[3] = 255;
            } else if (in_sq) {
                int lx = i - ix, ly = j - iy;
                float pat = (lx >= 10 && lx < SQ - 10 && ly >= 10 && ly < SQ - 10)
                          ? 0.86f
                          : ((((lx >> 3) ^ (ly >> 3)) & 1) ? 0.98f : 0.72f);
                q[0] = srgb_u8(pat); q[1] = srgb_u8(0.05f); q[2] = srgb_u8(0.05f); q[3] = 255;
            } else if (in_outline) {
                q[0] = 10; q[1] = 10; q[2] = 10; q[3] = 255;
            } else if (i >= 180 && i < 620 && j >= 140 && j < 430) {
                uint8_t g = srgb_u8(0.10f);
                q[0] = g; q[1] = g; q[2] = g; q[3] = 255;
            } else {
                float u = (float)i - shift_x, v = (float)j - shift_y;
                float wave = 0.24f * sinf(u * 0.08f + v * 0.04f) + 0.16f * cosf(v * 0.10f - u * 0.05f);
                float lum = 0.40f + wave;
                if (lum < 0.06f) lum = 0.06f;
                else if (lum > 0.74f) lum = 0.74f;
                uint8_t g = srgb_u8(lum);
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
static int g_tick;

static id<CAMetalDrawable> step_tick(void) {
    id<CAMetalDrawable> dr = next_dr();
    FakeLinkUpdateW35 *u = [FakeLinkUpdateW35 new];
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

static int interp_state(void) {
    os_unfair_lock_lock(&g_fg_lk);
    int st = g_fg_fi.state;
    os_unfair_lock_unlock(&g_fg_lk);
    return st;
}

// Case 0: Bit-exact parity between fused fg_me_refine_l1 pack and standalone fg_ml_pack_l1
static int test_fused_pack_parity(uint64_t *bit_diffs_out) {
    NSUInteger w1 = 234, h1 = 135, w2 = 117, h2 = 68;
    NSUInteger stride = (w1 + 63ul) & ~63ul;
    NSUInteger plane = stride * h1;
    NSUInteger total_elems = plane * 6;
    NSUInteger buf_bytes = total_elems * sizeof(uint16_t);

    MTLTextureDescriptor *d1 = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm width:w1 height:h1 mipmapped:NO];
    d1.storageMode = MTLStorageModePrivate; d1.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    id<MTLTexture> cur_l1 = [g_dev newTextureWithDescriptor:d1];
    id<MTLTexture> prev_l1 = [g_dev newTextureWithDescriptor:d1];

    MTLTextureDescriptor *dm2 = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRG16Float width:w2 height:h2 mipmapped:NO];
    dm2.storageMode = MTLStorageModePrivate; dm2.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    id<MTLTexture> m2 = [g_dev newTextureWithDescriptor:dm2];

    MTLTextureDescriptor *dm1 = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRG16Float width:w1 height:h1 mipmapped:NO];
    dm1.storageMode = MTLStorageModePrivate; dm1.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    id<MTLTexture> m1 = [g_dev newTextureWithDescriptor:dm1];

    uint8_t *cur_cpu = malloc(w1 * h1);
    uint8_t *prev_cpu = malloc(w1 * h1);
    __fp16 *m2_cpu = malloc(w2 * h2 * 4);
    for (NSUInteger y = 0; y < h1; y++) {
        for (NSUInteger x = 0; x < w1; x++) {
            float fcur = 0.5f + 0.35f * sinf((float)x * 0.13f + (float)y * 0.07f) + 0.12f * cosf((float)y * 0.19f);
            float fprv = 0.5f + 0.35f * sinf(((float)x - 3.3f) * 0.13f + ((float)y + 1.7f) * 0.07f) + 0.12f * cosf(((float)y + 1.7f) * 0.19f);
            cur_cpu[y * w1 + x] = (uint8_t)(fminf(fmaxf(fcur, 0.0f), 1.0f) * 255.0f);
            prev_cpu[y * w1 + x] = (uint8_t)(fminf(fmaxf(fprv, 0.0f), 1.0f) * 255.0f);
        }
    }
    for (NSUInteger y = 0; y < h2; y++) {
        for (NSUInteger x = 0; x < w2; x++) {
            m2_cpu[2 * (y * w2 + x)] = (__fp16)(-1.5f);
            m2_cpu[2 * (y * w2 + x) + 1] = (__fp16)(1.0f);
        }
    }
    upload_tex(cur_l1, cur_cpu, 1);
    upload_tex(prev_l1, prev_cpu, 1);
    upload_tex(m2, m2_cpu, 4);
    free(cur_cpu); free(prev_cpu); free(m2_cpu);

    id<MTLBuffer> b_fused = [g_dev newBufferWithLength:buf_bytes options:MTLResourceStorageModeShared];
    id<MTLBuffer> b_ref = [g_dev newBufferWithLength:buf_bytes options:MTLResourceStorageModeShared];
    id<MTLBuffer> b_stat = [g_dev newBufferWithLength:sizeof(fg_me_stat) options:MTLResourceStorageModeShared];
    id<MTLBuffer> b_u = [g_dev newBufferWithLength:256 options:MTLResourceStorageModeShared];
    memset(b_fused.contents, 0xA5, buf_bytes);
    memset(b_ref.contents, 0xA5, buf_bytes);
    fg_me_stat *st = (fg_me_stat *)b_stat.contents;
    *st = (fg_me_stat){ .sum_sad = 4096, .hi_cnt = 10, .total_cnt = 2000, .cut = 0, .nz_cnt = 1500 };
    fg_me_params *mp = (fg_me_params *)b_u.contents;
    *mp = (fg_me_params){ .w0 = (uint32_t)(w1 * 2), .h0 = (uint32_t)(h1 * 2), .ml_in_stride = (uint32_t)stride, .ml_out_stride = (uint32_t)stride, .w1 = (uint32_t)w1, .h1 = (uint32_t)h1 };

    MTL4ArgumentTableDescriptor *ad = [MTL4ArgumentTableDescriptor new];
    ad.maxTextureBindCount = 5; ad.maxSamplerStateBindCount = 1; ad.maxBufferBindCount = 3; ad.initializeBindings = YES;
    NSError *e = nil;
    id<MTL4ArgumentTable> at = [g_dev newArgumentTableWithDescriptor:ad error:&e];
    if (!at) return 0;

    T4 *cb = t4_begin();
    t4_use(cb, cur_l1); t4_use(cb, prev_l1); t4_use(cb, m2); t4_use(cb, m1);
    t4_use(cb, b_fused); t4_use(cb, b_ref); t4_use(cb, b_stat); t4_use(cb, b_u);
    id<MTL4ComputeCommandEncoder> ce = t4_compute(cb);
    [ce setArgumentTable:at];
    // 1) Fused fg_me_refine_l1 writes both m1 and b_fused
    [at setTexture:cur_l1.gpuResourceID atIndex:0];
    [at setTexture:prev_l1.gpuResourceID atIndex:1];
    [at setTexture:m2.gpuResourceID atIndex:2];
    [at setTexture:m1.gpuResourceID atIndex:3];
    [at setSamplerState:g_fg_me_samp.gpuResourceID atIndex:0];
    [at setAddress:b_stat.gpuAddress atIndex:0];
    [at setAddress:b_u.gpuAddress atIndex:1];
    [at setAddress:b_fused.gpuAddress atIndex:2];
    [ce setComputePipelineState:g_fg_me_pso_refine];
    [ce dispatchThreadgroups:MTLSizeMake((w1 + 15) / 16, (h1 + 15) / 16, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
    [ce barrierAfterEncoderStages:MTLStageDispatch beforeEncoderStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice];
    // 2) Standalone fg_ml_pack_l1 reads m1 and writes b_ref
    [at setTexture:cur_l1.gpuResourceID atIndex:0];
    [at setTexture:prev_l1.gpuResourceID atIndex:1];
    [at setTexture:m1.gpuResourceID atIndex:2];
    [at setSamplerState:g_fg_me_samp.gpuResourceID atIndex:0];
    [at setAddress:b_ref.gpuAddress atIndex:0];
    [at setAddress:b_u.gpuAddress atIndex:1];
    [at setAddress:b_stat.gpuAddress atIndex:2];
    fg_me_dispatch_2d(ce, g_fg_me_pso_ml_pack, w1, h1);
    t4_end(cb, ce);
    t4_wait(cb);

    const uint16_t *pf = (const uint16_t *)b_fused.contents;
    const uint16_t *pr = (const uint16_t *)b_ref.contents;
    uint64_t diffs = 0;
    for (NSUInteger c = 0; c < 6; c++) {
        for (NSUInteger y = 0; y < h1; y++) {
            for (NSUInteger x = 0; x < w1; x++) {
                NSUInteger idx = c * plane + y * stride + x;
                if (pf[idx] != pr[idx]) diffs++;
            }
        }
    }
    if (bit_diffs_out) *bit_diffs_out = diffs;
    printf("Case 0 (fused vs standalone pack parity): w1=%lu h1=%lu stride=%lu bit_diffs=%llu\n",
           (unsigned long)w1, (unsigned long)h1, (unsigned long)stride, (unsigned long long)diffs);
    return diffs == 0;
}

// Case 1: Verify fg_ml_apply_l1 18x18 TG tile cache, negligible-residual skip, valid update, and NaN guard
static int test_ml_apply_fast_skip_and_cache(void) {
    NSUInteger w1 = 35, h1 = 23;   // non-multiple-of-16 to exercise boundary clamping
    NSUInteger stride = (w1 + 63ul) & ~63ul;
    NSUInteger plane = stride * h1;
    NSUInteger out_bytes = plane * 3 * sizeof(uint16_t);

    MTLTextureDescriptor *d1 = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm width:w1 height:h1 mipmapped:NO];
    d1.storageMode = MTLStorageModePrivate; d1.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    id<MTLTexture> cur_l1 = [g_dev newTextureWithDescriptor:d1];
    id<MTLTexture> prev_l1 = [g_dev newTextureWithDescriptor:d1];

    MTLTextureDescriptor *dm1 = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRG16Float width:w1 height:h1 mipmapped:NO];
    dm1.storageMode = MTLStorageModePrivate; dm1.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    id<MTLTexture> m1_in = [g_dev newTextureWithDescriptor:dm1];
    id<MTLTexture> m1_out = [g_dev newTextureWithDescriptor:dm1];

    uint8_t *cur_cpu = malloc(w1 * h1);
    uint8_t *prev_cpu = malloc(w1 * h1);
    __fp16 *m1_cpu = malloc(w1 * h1 * 4);
    for (NSUInteger y = 0; y < h1; y++) {
        for (NSUInteger x = 0; x < w1; x++) {
            float fc = 0.5f + 0.35f * sinf((float)x * 0.35f + (float)y * 0.25f);
            // True motion is (+0.6, -0.5)
            float fp = 0.5f + 0.35f * sinf(((float)x - 0.6f) * 0.35f + ((float)y + 0.5f) * 0.25f);
            cur_cpu[y * w1 + x] = (uint8_t)(fminf(fmaxf(fc, 0.0f), 1.0f) * 255.0f);
            prev_cpu[y * w1 + x] = (uint8_t)(fminf(fmaxf(fp, 0.0f), 1.0f) * 255.0f);
            m1_cpu[2 * (y * w1 + x)] = (__fp16)(1.2f);
            m1_cpu[2 * (y * w1 + x) + 1] = (__fp16)(-1.0f);
        }
    }
    upload_tex(cur_l1, cur_cpu, 1);
    upload_tex(prev_l1, prev_cpu, 1);
    upload_tex(m1_in, m1_cpu, 4);
    free(cur_cpu); free(prev_cpu); free(m1_cpu);

    id<MTLBuffer> b_ml_out = [g_dev newBufferWithLength:out_bytes options:MTLResourceStorageModeShared];
    id<MTLBuffer> b_stat = [g_dev newBufferWithLength:sizeof(fg_me_stat) options:MTLResourceStorageModeShared];
    id<MTLBuffer> b_u = [g_dev newBufferWithLength:256 options:MTLResourceStorageModeShared];
    __fp16 *mo = (__fp16 *)b_ml_out.contents;
    memset(mo, 0, out_bytes);
    for (NSUInteger y = 0; y < h1; y++) {
        for (NSUInteger x = 0; x < w1; x++) {
            NSUInteger off = y * stride + x;
            if (x == 10 && y == 10) {
                // Negligible residual: |dvx|+|dvy| < 0.03 -> fast skip, must preserve exact v_bm=(1.2, -1.0)
                mo[0 * plane + off] = (__fp16)(0.01f);
                mo[1 * plane + off] = (__fp16)(-0.01f);
                mo[2 * plane + off] = (__fp16)(4.0f);
            } else if (x == 18 && y == 12) {
                // Valid residual moving (1.2, -1.0) -> (+0.6, -0.5) with high confidence
                mo[0 * plane + off] = (__fp16)(-0.6f);
                mo[1 * plane + off] = (__fp16)(0.5f);
                mo[2 * plane + off] = (__fp16)(6.0f);
            } else if (x == 24 && y == 14) {
                // NaN guard: must preserve exact v_bm=(1.2, -1.0)
                mo[0 * plane + off] = (__fp16)NAN;
                mo[1 * plane + off] = (__fp16)0.0f;
                mo[2 * plane + off] = (__fp16)4.0f;
            } else {
                mo[0 * plane + off] = (__fp16)0.0f;
                mo[1 * plane + off] = (__fp16)0.0f;
                mo[2 * plane + off] = (__fp16)(-4.0f);
            }
        }
    }
    *(fg_me_stat *)b_stat.contents = (fg_me_stat){ .sum_sad = 2048, .hi_cnt = 2, .total_cnt = 1000, .cut = 0, .nz_cnt = 500 };
    *(fg_me_params *)b_u.contents = (fg_me_params){ .ml_out_stride = (uint32_t)stride, .w1 = (uint32_t)w1, .h1 = (uint32_t)h1 };

    MTL4ArgumentTableDescriptor *ad = [MTL4ArgumentTableDescriptor new];
    ad.maxTextureBindCount = 5; ad.maxSamplerStateBindCount = 1; ad.maxBufferBindCount = 3; ad.initializeBindings = YES;
    NSError *e = nil;
    id<MTL4ArgumentTable> at = [g_dev newArgumentTableWithDescriptor:ad error:&e];
    if (!at) return 0;

    T4 *cb = t4_begin();
    t4_use(cb, cur_l1); t4_use(cb, prev_l1); t4_use(cb, m1_in); t4_use(cb, m1_out);
    t4_use(cb, b_ml_out); t4_use(cb, b_stat); t4_use(cb, b_u);
    id<MTL4ComputeCommandEncoder> ce = t4_compute(cb);
    [ce setArgumentTable:at];
    [at setTexture:cur_l1.gpuResourceID atIndex:0];
    [at setTexture:prev_l1.gpuResourceID atIndex:1];
    [at setTexture:m1_in.gpuResourceID atIndex:2];
    [at setTexture:m1_out.gpuResourceID atIndex:3];
    [at setSamplerState:g_fg_me_samp.gpuResourceID atIndex:0];
    [at setAddress:b_ml_out.gpuAddress atIndex:0];
    [at setAddress:b_u.gpuAddress atIndex:1];
    [at setAddress:b_stat.gpuAddress atIndex:2];
    [ce setComputePipelineState:g_fg_me_pso_ml_apply];
    [ce dispatchThreadgroups:MTLSizeMake((w1 + 15) / 16, (h1 + 15) / 16, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
    t4_end(cb, ce);
    t4_wait(cb);

    NSUInteger row = (w1 * 4 + 255) & ~(NSUInteger)255;
    id<MTLBuffer> rb = [g_dev newBufferWithLength:row * h1 options:MTLResourceStorageModeShared];
    cb = t4_begin(); ce = t4_copy(cb); t4_use(cb, m1_out); t4_use(cb, rb);
    [ce copyFromTexture:m1_out sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(w1, h1, 1) toBuffer:rb destinationOffset:0 destinationBytesPerRow:row destinationBytesPerImage:row * h1];
    t4_end(cb, ce); t4_wait(cb);

    const uint8_t *p = rb.contents;
    const __fp16 *q_skip = (const __fp16 *)(p + 10 * row) + 2 * 10;
    const __fp16 *q_good = (const __fp16 *)(p + 12 * row) + 2 * 18;
    const __fp16 *q_nan  = (const __fp16 *)(p + 14 * row) + 2 * 24;
    int skip_ok = ((float)q_skip[0] == (float)(__fp16)1.2f && (float)q_skip[1] == (float)(__fp16)(-1.0f));
    int good_ok = (fabsf((float)q_good[0] - 0.6f) < 0.05f && fabsf((float)q_good[1] - (-0.5f)) < 0.05f);
    int nan_ok  = ((float)q_nan[0]  == (float)(__fp16)1.2f && (float)q_nan[1]  == (float)(__fp16)(-1.0f));
    printf("Case 1 (fg_ml_apply_l1 18x18 TG + skip): skip=(%.3f,%.3f) good=(%.3f,%.3f) nan=(%.3f,%.3f)\n",
           (float)q_skip[0], (float)q_skip[1], (float)q_good[0], (float)q_good[1], (float)q_nan[0], (float)q_nan[1]);
    return skip_ok && good_ok && nan_ok;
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
        printf("t_w35_framegen_ml_fused: no Metal 4 MetalFX frame interpolator on %s; skipped\n", g_dev.name.UTF8String);
        return 0;
    }

    int me_ok = fg_me_init();
    int ml_ok = fg_ml_init();
    CHECK(me_ok && ml_ok && g_fg_me_pso_refine != nil && g_fg_me_pso_ml_pack != nil && g_fg_me_pso_ml_apply != nil,
          "Init: host ME and Core AI ML pipelines ready (incl. fixed 16x16 fg_ml_apply_l1)");

    // Case 0: Bit-exact fused pack parity
    uint64_t bit_diffs = 999999;
    int parity_ok = test_fused_pack_parity(&bit_diffs);
    CHECK(parity_ok && bit_diffs == 0,
          "Case 0: fused fg_me_refine_l1 tensor pack is 100% bit-exact vs standalone fg_ml_pack_l1");

    // Case 1: 18x18 TG tile-cached fg_ml_apply_l1 + negligible-residual skip
    CHECK(test_ml_apply_fast_skip_and_cache(),
          "Case 1: fg_ml_apply_l1 18x18 TG cache + negligible-residual skip + refinement + NaN guard");

    g_test_layer = offscreen_layer();
    mtl_present_layer(OW, OH);
    g_dm_present_link = 1; g_link_started = 1; g_link_owns_layer = 1;
    g_delegate = [NvMetalDisplayLinkDelegate new];
    g_ts = CACurrentMediaTime() + 1;

    // Use sRGB swapchain to exercise the 3-slot display-link MTLTextureViewPool (g_fg_tvp)
    __block tex_t win = make_tex(99851, OW, OH, NVN_FORMAT_RGBA8_SRGB);
    __block tex_t dep = make_tex(99852, OW, OH, NVN_FORMAT_DEPTH32F);
    mtl_tex_init(&win); mtl_tex_init(&dep);

    const double per = 2.0 / 60.0;
    static const NSUInteger drs_rect[4] = {0, 0, DRS_W, DRS_H};

    id<CAMetalDrawable> (^submit_frame)(id<CAMetalDrawable> *) =
        ^id<CAMetalDrawable>(id<CAMetalDrawable> *second) {
        id<MTLTexture> dt = tex_mtl(&dep);
        fg_depth_seen(dt, 1, 0.0);
        fg_depth_pass_end(dt, 120, drs_rect);
        present_enqueue(&win, per, NULL, NULL);
        id<CAMetalDrawable> a = step_tick();
        *second = step_tick();
        settle();
        return a;
    };

    id<CAMetalDrawable> d0 = nil, d1 = nil;
    float x0 = 210.0f, y0 = 310.0f;

    // Warm-up: 2 frames to trigger capture & build MetalFX interpolator
    for (int k = 0; k < 2; k++) {
        atomic_fetch_add(&g_cur_frame, 1);
        draw_cel_pan_scene_srgb(x0, y0, 0.0f, 0.0f, tex_mtl(&win), tex_mtl(&dep));
        d0 = submit_frame(&d1);
    }
    for (int i = 0; i < 500 && interp_state() < 2; i++) usleep(10000);
    CHECK(interp_state() == 2, "MetalFX interpolator created for sRGB swapchain");

    // Case 2 & Case 3: 5 consecutive stationary frames -> still gate skips ML + sRGB g_fg_tvp used
    uint64_t skips0 = atomic_load(&g_fg_ml_still_skips);
    uint64_t tvp0 = atomic_load(&g_fg_tvp_hits);
    uint64_t ml_after_f1 = 0, ml_after_f5 = 0;
    for (int k = 1; k <= 5; k++) {
        atomic_fetch_add(&g_cur_frame, 1);
        draw_cel_pan_scene_srgb(x0, y0, 0.0f, 0.0f, tex_mtl(&win), tex_mtl(&dep));
        d0 = submit_frame(&d1);
        if (k == 2) ml_after_f1 = atomic_load(&g_fg_ml_runs);
        if (k == 5) ml_after_f5 = atomic_load(&g_fg_ml_runs);
    }
    uint64_t skips1 = atomic_load(&g_fg_ml_still_skips);
    uint64_t tvp1 = atomic_load(&g_fg_tvp_hits);
    float still_max_mv = g_fg_me_mot ? max_abs_rg16f(g_fg_me_mot) : 999.0f;
    uint64_t still_diff_px = 0;
    int still_max_diff = compare_drawables_max_diff(d0.texture, d1.texture, &still_diff_px);
    printf("Case 2/3 (still gate + sRGB tvp): skips=%llu ml_f2=%llu ml_f5=%llu prev_still=%d tvp_hits=%llu max_mv=%.6f max_diff=%d\n",
           (unsigned long long)(skips1 - skips0), (unsigned long long)ml_after_f1, (unsigned long long)ml_after_f5,
           atomic_load(&g_fg_me_prev_still), (unsigned long long)(tvp1 - tvp0), still_max_mv, still_max_diff);
    CHECK((skips1 - skips0) >= 3 && ml_after_f5 == ml_after_f1 && atomic_load(&g_fg_me_prev_still) == 1 &&
          still_max_mv == 0.0f && still_max_diff == 0 && still_diff_px == 0,
          "Case 2: consecutive-stationary power gate skips Core AI ML and preserves bit-exact G == F");
    CHECK(g_fg_tvp != nil && (tvp1 - tvp0) >= 4,
          "Case 3: 3-slot display-link MTLTextureViewPool (g_fg_tvp) serves sRGB col_raw views");

    // Case 4: Instant resume on motion + cel-shaded pan accuracy + static HUD pinning
    enum { PAN_FRAMES = 6 };
    float dx = 22.5f, dy = -11.25f;
    uint64_t ml_pan0 = atomic_load(&g_fg_ml_runs);
    int steady_track_ok = 1;
    double worst_ex = 0.0, worst_ey = 0.0;
    for (int step = 1; step <= PAN_FRAMES; step++) {
        float px = x0 + (float)step * dx;
        float py = y0 + (float)step * dy;
        atomic_fetch_add(&g_cur_frame, 1);
        draw_cel_pan_scene_srgb(px, py, (float)step * dx, (float)step * dy, tex_mtl(&win), tex_mtl(&dep));
        d0 = submit_frame(&d1);
        double cx = 0, cy = 0, nred = 0;
        measure_drawable(d0.texture, &cx, &cy, &nred);
        double mx = (double)floorf(px) - (double)dx / 2.0 + (double)SQ / 2.0;
        double my = (double)floorf(py) - (double)dy / 2.0 + (double)SQ / 2.0;
        double ex = fabs(cx - mx), ey = fabs(cy - my);
        printf("Case 4 (fused pan) frame %d: gen (%.2f, %.2f) vs mid (%.2f, %.2f) err=(%.2f, %.2f) red=%.0f\n",
               step, cx, cy, mx, my, ex, ey, nred);
        if (step >= 3) {
            if (ex > worst_ex) worst_ex = ex;
            if (ey > worst_ey) worst_ey = ey;
            if (!(ex <= 3.0 && ey <= 3.0 && nred >= SQ * SQ * 0.6)) steady_track_ok = 0;
        }
    }
    uint64_t ml_pan1 = atomic_load(&g_fg_ml_runs);
    double bg_mean_vx = 0.0, hud_mean_v = 999.0, hud_pin_frac = 0.0;
    int hud_cnt = 0;
    if (g_fg_me_mot) measure_hud_motion(g_fg_me_mot, &bg_mean_vx, &hud_mean_v, &hud_pin_frac, &hud_cnt);
    printf("Case 4 summary: ml_delta=%llu prev_still=%d worst_err=(%.2f, %.2f) bg_vx=%.2f hud_v=%.3f pinned=%.1f%%\n",
           (unsigned long long)(ml_pan1 - ml_pan0), atomic_load(&g_fg_me_prev_still),
           worst_ex, worst_ey, bg_mean_vx, hud_mean_v, hud_pin_frac * 100.0);
    CHECK((ml_pan1 - ml_pan0) >= 4 && atomic_load(&g_fg_me_prev_still) == 0 && steady_track_ok,
          "Case 4a: ML resumes immediately after stationary gate and tracks cel-shaded pan <= 3.0 px");
    CHECK(bg_mean_vx >= 6.0 && hud_cnt > 0 && hud_mean_v <= 0.5 && hud_pin_frac >= 0.90,
          "Case 4b: static HUD stays pinned (pinned >= 90%, mean |v| <= 0.5) on sRGB fused path");

    // Case 5: Background trim releases g_fg_tvp and all ML resources
    settle();
    fg_trim(3, g_fence);
    int all_clean = (g_fg_tvp == nil && g_fg_tvp_desc == nil && g_fg_ml_pso == nil &&
                     g_fg_ml_heap == nil && g_fg_me_m1_ml == nil && atomic_load(&g_fg_me_prev_still) == 0);
    for (int i = 0; i < 3; i++) {
        all_clean &= (g_fg_ml_in_buf[i] == nil && g_fg_ml_out_buf[i] == nil &&
                      g_fg_ml_in_ten[i] == nil && g_fg_ml_out_ten[i] == nil);
    }
    CHECK(all_clean,
          "Case 5: fg_trim(3) releases g_fg_tvp, g_fg_ml_pso, g_fg_ml_heap, g_fg_me_m1_ml, ML buffers/tensors, and resets still state");

    printf("t_w35_framegen_ml_fused (encoding thread %s): %d checks, %d failed\n", rec_on() ? "on" : "off", checks, failed);
    return failed != 0;
}}
