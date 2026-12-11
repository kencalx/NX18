// Wave 37 Track 2: Inline Metal 4.1 MPPTensorOpsConvolution2d L1 Flow Refiner (fg_mpp_flow_l1)
// & Compressed Core AI (w6_pal) Side-by-Side Parity, Zero-DRAM-Tensor Path, and 60/120 Hz E2E Tests.
// Verified under MTL_DEBUG_LAYER=1 (DM_NVN_ENC_THREAD=0 and 1):
//   1. fg_mpp_init() and fg_ml_init() both succeed; FG_MPP_WEIGHT_HALFS == 3251.
//   2. Direct multi-tile (64x40) + odd-boundary (53x37) fg_mpp_flow_l1 dispatch matches standalone
//      CPU FP32 reference across interior, tile seams, and edges (plus cut/still early exit).
//   3. Side-by-side GPU parity & timing benchmark between default inline MPPTensorOpsConvolution2d
//      (g_fg_force_ml_enc = 0; verifies g_fg_mpp_runs > 0, g_fg_ml_heap == nil, g_fg_ml_in_buf[0] == nil)
//      and compressed w6_pal MTL4MachineLearningCommandEncoder (g_fg_force_ml_enc = 1):
//      verifies < 0.05 L1 px mean EPE agreement.
//   4. End-to-end fg_present_gen 60 Hz & 120 Hz ProMotion generated frames under MTL_DEBUG_LAYER=1
//      for both ENC=0 and ENC=1, plus clean fg_trim(3) teardown.
#include "../nvn/nvn_mtl.m"
#include "../nvn/nvn_fstep.h"
#include "t_mtl4.h"
#include <objc/runtime.h>

int test_focus = 1, test_fullscreen, test_variable_refresh, test_game_fps = 30, test_screen_hz = 120, test_match_fps;
uint64_t test_focus_since;

static uint8_t g_fps_page[4096] __attribute__((aligned(4096)));
uint8_t *dm_fps_state = g_fps_page;   // strong override of hle_nvn.c weak dm_fps_state

static _Atomic int test_thermal, test_low_power;
int dm_thermal_now(void) { return atomic_load(&test_thermal); }
int dm_low_power_now(void) { return atomic_load(&test_low_power); }

@interface FakeLinkUpdateW37 : NSObject
@property id<CAMetalDrawable> drawable;
@property CFTimeInterval targetPresentationTimestamp;
@property CFTimeInterval targetTimestamp;
@end
@implementation FakeLinkUpdateW37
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

static void download_rg16f(id<MTLTexture> t, float *out_xy) {
    NSUInteger w = t.width, h = t.height;
    NSUInteger row = (w * 4 + 255) & ~(NSUInteger)255;
    NSUInteger sz = row * h;
    id<MTLBuffer> b = [g_dev newBufferWithLength:sz options:MTLResourceStorageModeShared];
    T4 *cb = t4_begin(); id<MTL4ComputeCommandEncoder> e = t4_copy(cb); t4_use(cb, t); t4_use(cb, b);
    [e copyFromTexture:t sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(w, h, 1) toBuffer:b destinationOffset:0 destinationBytesPerRow:row destinationBytesPerImage:sz];
    t4_end(cb, e); t4_wait(cb);
    const uint8_t *p = b.contents;
    for (NSUInteger y = 0; y < h; y++) {
        const __fp16 *q = (const __fp16 *)(p + y * row);
        for (NSUInteger x = 0; x < w; x++) {
            out_xy[2 * (y * w + x) + 0] = (float)q[2 * x + 0];
            out_xy[2 * (y * w + x) + 1] = (float)q[2 * x + 1];
        }
    }
}

static inline float fp16_bits_to_f32(uint16_t bits) {
    __fp16 h;
    memcpy(&h, &bits, sizeof(h));
    return (float)h;
}

static inline float cpu_sample_bilinear_u8(const uint8_t *img, int w, int h, float u_norm, float v_norm) {
    float uc = fminf(fmaxf(u_norm, 0.0f), 1.0f);
    float vc = fminf(fmaxf(v_norm, 0.0f), 1.0f);
    float fx = uc * (float)w - 0.5f;
    float fy = vc * (float)h - 0.5f;
    int x0 = (int)floorf(fx);
    int y0 = (int)floorf(fy);
    float wx = fx - (float)x0;
    float wy = fy - (float)y0;
    int x1 = x0 + 1, y1 = y0 + 1;
    if (x0 < 0) x0 = 0; else if (x0 >= w) x0 = w - 1;
    if (x1 < 0) x1 = 0; else if (x1 >= w) x1 = w - 1;
    if (y0 < 0) y0 = 0; else if (y0 >= h) y0 = h - 1;
    if (y1 < 0) y1 = 0; else if (y1 >= h) y1 = h - 1;
    float v00 = (float)img[y0 * w + x0] / 255.0f;
    float v10 = (float)img[y0 * w + x1] / 255.0f;
    float v01 = (float)img[y1 * w + x0] / 255.0f;
    float v11 = (float)img[y1 * w + x1] / 255.0f;
    float top = v00 + (v10 - v00) * wx;
    float bot = v01 + (v11 - v01) * wx;
    return top + (bot - top) * wy;
}

static float cpu_sad3x3_sample(const float r[3][3], const uint8_t *prev, int w, int h, float px, float py) {
    float inv_w = 1.0f / (float)w, inv_h = 1.0f / (float)h;
    float sum = 0.0f;
    for (int dy = -1; dy <= 1; dy++) {
        for (int dx = -1; dx <= 1; dx++) {
            float u = (px + (float)dx + 0.5f) * inv_w;
            float v = (py + (float)dy + 0.5f) * inv_h;
            float pv = cpu_sample_bilinear_u8(prev, w, h, u, v);
            sum += fabsf(r[dy + 1][dx + 1] - pv);
        }
    }
    return sum / 9.0f;
}

static void cpu_fg_cnn_ref(const uint8_t *cur, const uint8_t *prev, const __fp16 *m1_in, int w, int h, float *out_xy) {
    float *w_f = malloc(FG_MPP_WEIGHT_HALFS * sizeof(float));
    for (uint32_t i = 0; i < FG_MPP_WEIGHT_HALFS; i++) w_f[i] = fp16_bits_to_f32(k_fg_mpp_weights_fp16[i]);

    float *x_in = calloc((size_t)w * h * 6, sizeof(float));
    float *h1 = calloc((size_t)w * h * 16, sizeof(float));
    float *h2 = calloc((size_t)w * h * 16, sizeof(float));

    float inv_w = 1.0f / (float)w, inv_h = 1.0f / (float)h;
    for (int y = 0; y < h; y++) {
        int ym = y > 0 ? y - 1 : 0;
        int yp = y + 1 < h ? y + 1 : h - 1;
        for (int x = 0; x < w; x++) {
            int xm = x > 0 ? x - 1 : 0;
            int xp = x + 1 < w ? x + 1 : w - 1;
            float c = (float)cur[y * w + x] / 255.0f;
            float vx = (float)m1_in[2 * (y * w + x) + 0];
            float vy = (float)m1_in[2 * (y * w + x) + 1];
            float wp = cpu_sample_bilinear_u8(prev, w, h, ((float)x + 0.5f + vx) * inv_w, ((float)y + 0.5f + vy) * inv_h);
            float gx = 0.5f * ((float)cur[y * w + xp] - (float)cur[y * w + xm]) / 255.0f;
            float gy = 0.5f * ((float)cur[yp * w + x] - (float)cur[ym * w + x]) / 255.0f;
            size_t b = ((size_t)y * w + x) * 6;
            x_in[b + 0] = c;
            x_in[b + 1] = wp - c;
            x_in[b + 2] = gx;
            x_in[b + 3] = gy;
            x_in[b + 4] = vx / 16.0f;
            x_in[b + 5] = vy / 16.0f;
        }
    }

    // Layer 1: 6 -> 16, 3x3, pad=1, dilation=1, SiLU
    for (int y = 0; y < h; y++) {
        for (int x = 0; x < w; x++) {
            for (int co = 0; co < 16; co++) {
                float acc = w_f[864 + co];
                for (int kh = 0; kh < 3; kh++) {
                    int iy = y + kh - 1;
                    if (iy < 0 || iy >= h) continue;
                    for (int kw = 0; kw < 3; kw++) {
                        int ix = x + kw - 1;
                        if (ix < 0 || ix >= w) continue;
                        const float *xp = &x_in[((size_t)iy * w + ix) * 6];
                        for (int ci = 0; ci < 6; ci++) {
                            size_t wi = (size_t)co + 16u * ((size_t)ci + 6u * ((size_t)kw + 3u * (size_t)kh));
                            acc += xp[ci] * w_f[wi];
                        }
                    }
                }
                h1[((size_t)y * w + x) * 16 + co] = acc / (1.0f + expf(-acc));
            }
        }
    }

    // Layer 2: 16 -> 16, 3x3, pad=2, dilation=2, SiLU
    for (int y = 0; y < h; y++) {
        for (int x = 0; x < w; x++) {
            for (int co = 0; co < 16; co++) {
                float acc = w_f[3184 + co];
                for (int kh = 0; kh < 3; kh++) {
                    int iy = y + (kh - 1) * 2;
                    if (iy < 0 || iy >= h) continue;
                    for (int kw = 0; kw < 3; kw++) {
                        int ix = x + (kw - 1) * 2;
                        if (ix < 0 || ix >= w) continue;
                        const float *hp = &h1[((size_t)iy * w + ix) * 16];
                        for (int ci = 0; ci < 16; ci++) {
                            size_t wi = 880u + (size_t)co + 16u * ((size_t)ci + 16u * ((size_t)kw + 3u * (size_t)kh));
                            acc += hp[ci] * w_f[wi];
                        }
                    }
                }
                h2[((size_t)y * w + x) * 16 + co] = acc / (1.0f + expf(-acc));
            }
        }
    }

    // Layer 3: 16 -> 3 (1x1) + exact fg_ml_apply_l1 validation
    for (int y = 0; y < h; y++) {
        for (int x = 0; x < w; x++) {
            float v_bm_x = (float)m1_in[2 * (y * w + x) + 0];
            float v_bm_y = (float)m1_in[2 * (y * w + x) + 1];
            float r[3][3];
            float rmax = -1.0f, rmin = 2.0f;
            for (int dy = -1; dy <= 1; dy++) {
                int sy = y + dy;
                if (sy < 0) sy = 0; else if (sy >= h) sy = h - 1;
                for (int dx = -1; dx <= 1; dx++) {
                    int sx = x + dx;
                    if (sx < 0) sx = 0; else if (sx >= w) sx = w - 1;
                    float v = (float)cur[sy * w + sx] / 255.0f;
                    r[dy + 1][dx + 1] = v;
                    if (v > rmax) rmax = v;
                    if (v < rmin) rmin = v;
                }
            }
            float pc = (float)prev[y * w + x] / 255.0f;
            float dc0 = fabsf(r[1][1] - pc);
            float contrast = rmax - rmin;
            if (dc0 <= 0.006f && contrast >= 0.18f) {
                out_xy[2 * (y * w + x) + 0] = v_bm_x;
                out_xy[2 * (y * w + x) + 1] = v_bm_y;
                continue;
            }
            const float *hp = &h2[((size_t)y * w + x) * 16];
            float dvx = w_f[3248], dvy = w_f[3249], raw_conf = w_f[3250];
            for (int ci = 0; ci < 16; ci++) {
                dvx += hp[ci] * w_f[3200 + ci];
                dvy += hp[ci] * w_f[3216 + ci];
                raw_conf += hp[ci] * w_f[3232 + ci];
            }
            float rc = fminf(fmaxf(raw_conf, -8.0f), 8.0f);
            float conf = 1.0f / (1.0f + expf(-rc));
            float fx = fminf(fmaxf(dvx, -1.5f), 1.5f) * conf;
            float fy = fminf(fmaxf(dvy, -1.5f), 1.5f) * conf;
            if (fabsf(fx) + fabsf(fy) < 0.03f) {
                out_xy[2 * (y * w + x) + 0] = v_bm_x;
                out_xy[2 * (y * w + x) + 1] = v_bm_y;
                continue;
            }
            float v_ml_x = v_bm_x + fx, v_ml_y = v_bm_y + fy;
            float err_bm = cpu_sad3x3_sample(r, prev, w, h, (float)x + v_bm_x, (float)y + v_bm_y);
            float err_ml = cpu_sad3x3_sample(r, prev, w, h, (float)x + v_ml_x, (float)y + v_ml_y);
            float tol = (contrast < 0.03f) ? 0.004f : 0.0f;
            if (err_ml <= err_bm + tol) {
                out_xy[2 * (y * w + x) + 0] = v_ml_x;
                out_xy[2 * (y * w + x) + 1] = v_ml_y;
            } else {
                out_xy[2 * (y * w + x) + 0] = v_bm_x;
                out_xy[2 * (y * w + x) + 1] = v_bm_y;
            }
        }
    }
    free(w_f); free(x_in); free(h1); free(h2);
}

static void fill_synth_l1(uint8_t *cur, uint8_t *prev, __fp16 *m1, NSUInteger w, NSUInteger h) {
    for (NSUInteger y = 0; y < h; y++) {
        for (NSUInteger x = 0; x < w; x++) {
            float fx = (float)x, fy = (float)y;
            // Smooth multi-frequency texture with true motion (+1.45, -0.85)
            float tc = 0.50f + 0.25f * sinf(fx * 0.19f + fy * 0.11f) + 0.15f * cosf(fx * 0.31f - fy * 0.23f);
            float tp = 0.50f + 0.25f * sinf((fx - 1.45f) * 0.19f + (fy + 0.85f) * 0.11f) + 0.15f * cosf((fx - 1.45f) * 0.31f - (fy + 0.85f) * 0.23f);
            // Cel-shaded flat interior patch with dark outline
            if (x >= 18 && x < 34 && y >= 10 && y < 24) {
                tc = 0.78f;
            } else if (x >= 16 && x < 36 && y >= 8 && y < 26) {
                tc = 0.06f;
            }
            if (x >= 19 && x < 35 && y >= 9 && y < 23) {
                tp = 0.78f;
            } else if (x >= 17 && x < 37 && y >= 7 && y < 25) {
                tp = 0.06f;
            }
            // High-contrast static HUD badge
            if (x >= 4 && x < 8 && y >= 4 && y < 8) {
                tc = tp = 0.98f;
            } else if (x >= 2 && x < 10 && y >= 2 && y < 10) {
                tc = tp = 0.04f;
            }
            cur[y * w + x] = (uint8_t)(fminf(fmaxf(tc, 0.0f), 1.0f) * 255.0f);
            prev[y * w + x] = (uint8_t)(fminf(fmaxf(tp, 0.0f), 1.0f) * 255.0f);
            // Slightly biased coarse block-match estimate (+1.0, -0.4) to exercise refinement
            m1[2 * (y * w + x) + 0] = (__fp16)1.0f;
            m1[2 * (y * w + x) + 1] = (__fp16)(-0.4f);
        }
    }
}

static int test_mpp_vs_cpu_ref(NSUInteger w1, NSUInteger h1, const char *tag) {
    MTLTextureDescriptor *d1 = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm width:w1 height:h1 mipmapped:NO];
    d1.storageMode = MTLStorageModePrivate; d1.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    id<MTLTexture> cur_l1 = [g_dev newTextureWithDescriptor:d1];
    id<MTLTexture> prev_l1 = [g_dev newTextureWithDescriptor:d1];

    MTLTextureDescriptor *dm = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRG16Float width:w1 height:h1 mipmapped:NO];
    dm.storageMode = MTLStorageModePrivate; dm.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    id<MTLTexture> m1_in = [g_dev newTextureWithDescriptor:dm];
    id<MTLTexture> m1_out = [g_dev newTextureWithDescriptor:dm];

    uint8_t *cur_cpu = malloc(w1 * h1);
    uint8_t *prev_cpu = malloc(w1 * h1);
    __fp16 *m1_cpu = malloc(w1 * h1 * 4);
    fill_synth_l1(cur_cpu, prev_cpu, m1_cpu, w1, h1);
    upload_tex(cur_l1, cur_cpu, 1);
    upload_tex(prev_l1, prev_cpu, 1);
    upload_tex(m1_in, m1_cpu, 4);

    id<MTLBuffer> b_stat = [g_dev newBufferWithLength:sizeof(fg_me_stat) options:MTLResourceStorageModeShared];
    id<MTLBuffer> b_u = [g_dev newBufferWithLength:256 options:MTLResourceStorageModeShared];
    *(fg_me_stat *)b_stat.contents = (fg_me_stat){ .sum_sad = 4096, .hi_cnt = 10, .total_cnt = 2000, .cut = 0, .nz_cnt = 1500 };
    *(fg_me_params *)b_u.contents = (fg_me_params){ .w0 = (uint32_t)(w1 * 2), .h0 = (uint32_t)(h1 * 2), .w1 = (uint32_t)w1, .h1 = (uint32_t)h1 };

    MTL4ArgumentTableDescriptor *ad = [MTL4ArgumentTableDescriptor new];
    ad.maxTextureBindCount = 5; ad.maxSamplerStateBindCount = 1; ad.maxBufferBindCount = 3; ad.initializeBindings = YES;
    NSError *e = nil;
    id<MTL4ArgumentTable> at = [g_dev newArgumentTableWithDescriptor:ad error:&e];
    if (!at) { free(cur_cpu); free(prev_cpu); free(m1_cpu); return 0; }

    T4 *cb = t4_begin();
    t4_use(cb, cur_l1); t4_use(cb, prev_l1); t4_use(cb, m1_in); t4_use(cb, m1_out);
    t4_use(cb, g_fg_mpp_wbuf); t4_use(cb, b_u); t4_use(cb, b_stat);
    id<MTL4ComputeCommandEncoder> ce = t4_compute(cb);
    [ce setArgumentTable:at];
    [at setTexture:cur_l1.gpuResourceID atIndex:0];
    [at setTexture:prev_l1.gpuResourceID atIndex:1];
    [at setTexture:m1_in.gpuResourceID atIndex:2];
    [at setTexture:m1_out.gpuResourceID atIndex:3];
    [at setSamplerState:g_fg_me_samp.gpuResourceID atIndex:0];
    [at setAddress:g_fg_mpp_wbuf.gpuAddress atIndex:0];
    [at setAddress:b_u.gpuAddress atIndex:1];
    [at setAddress:b_stat.gpuAddress atIndex:2];
    [ce setComputePipelineState:g_fg_me_pso_mpp_flow];
    [ce dispatchThreadgroups:MTLSizeMake((w1 + 7) / 8, (h1 + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(32, 4, 1)];
    t4_end(cb, ce);
    t4_wait(cb);

    float *gpu_xy = malloc(w1 * h1 * 2 * sizeof(float));
    float *ref_xy = malloc(w1 * h1 * 2 * sizeof(float));
    download_rg16f(m1_out, gpu_xy);
    cpu_fg_cnn_ref(cur_cpu, prev_cpu, m1_cpu, (int)w1, (int)h1, ref_xy);

    double sum_all = 0.0, sum_int = 0.0, sum_seam = 0.0, sum_edge = 0.0;
    int n_all = 0, n_int = 0, n_seam = 0, n_edge = 0, exact_close = 0, changed = 0;
    for (NSUInteger y = 0; y < h1; y++) {
        for (NSUInteger x = 0; x < w1; x++) {
            size_t idx = y * w1 + x;
            double dx = (double)gpu_xy[2 * idx] - (double)ref_xy[2 * idx];
            double dy = (double)gpu_xy[2 * idx + 1] - (double)ref_xy[2 * idx + 1];
            double epe = hypot(dx, dy);
            sum_all += epe; n_all++;
            if (epe < 0.02) exact_close++;
            if (fabsf(gpu_xy[2 * idx] - (float)m1_cpu[2 * idx]) > 0.01f ||
                fabsf(gpu_xy[2 * idx + 1] - (float)m1_cpu[2 * idx + 1]) > 0.01f) changed++;
            int is_edge = (x < 3 || x + 3 >= w1 || y < 3 || y + 3 >= h1);
            int is_seam = (!is_edge) && ((x % 8 == 0) || (x % 8 == 7) || (y % 8 == 0) || (y % 8 == 7));
            if (is_edge) { sum_edge += epe; n_edge++; }
            else if (is_seam) { sum_seam += epe; n_seam++; }
            else { sum_int += epe; n_int++; }
        }
    }
    double epe_all = sum_all / (double)(n_all ? n_all : 1);
    double epe_int = sum_int / (double)(n_int ? n_int : 1);
    double epe_seam = sum_seam / (double)(n_seam ? n_seam : 1);
    double epe_edge = sum_edge / (double)(n_edge ? n_edge : 1);
    double close_pct = 100.0 * (double)exact_close / (double)(n_all ? n_all : 1);

    // Also verify cut/still early exit zeroes m1_out
    *(fg_me_stat *)b_stat.contents = (fg_me_stat){ .sum_sad = 10, .hi_cnt = 0, .total_cnt = 2000, .cut = 0, .nz_cnt = 0 };
    cb = t4_begin();
    t4_use(cb, cur_l1); t4_use(cb, prev_l1); t4_use(cb, m1_in); t4_use(cb, m1_out);
    t4_use(cb, g_fg_mpp_wbuf); t4_use(cb, b_u); t4_use(cb, b_stat);
    ce = t4_compute(cb);
    [ce setArgumentTable:at];
    [at setTexture:cur_l1.gpuResourceID atIndex:0];
    [at setTexture:prev_l1.gpuResourceID atIndex:1];
    [at setTexture:m1_in.gpuResourceID atIndex:2];
    [at setTexture:m1_out.gpuResourceID atIndex:3];
    [at setSamplerState:g_fg_me_samp.gpuResourceID atIndex:0];
    [at setAddress:g_fg_mpp_wbuf.gpuAddress atIndex:0];
    [at setAddress:b_u.gpuAddress atIndex:1];
    [at setAddress:b_stat.gpuAddress atIndex:2];
    [ce setComputePipelineState:g_fg_me_pso_mpp_flow];
    [ce dispatchThreadgroups:MTLSizeMake((w1 + 7) / 8, (h1 + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(32, 4, 1)];
    t4_end(cb, ce);
    t4_wait(cb);
    download_rg16f(m1_out, gpu_xy);
    float still_max = 0.0f;
    for (NSUInteger i = 0; i < w1 * h1 * 2; i++) {
        float v = fabsf(gpu_xy[i]);
        if (v > still_max) still_max = v;
    }

    printf("Test 2 (%s %lux%lu): mean_epe=%.5f int=%.5f seam=%.5f edge=%.5f close(<0.02)=%.1f%% refined=%d still_max=%.5f\n",
           tag, (unsigned long)w1, (unsigned long)h1, epe_all, epe_int, epe_seam, epe_edge, close_pct, changed, still_max);
    free(cur_cpu); free(prev_cpu); free(m1_cpu); free(gpu_xy); free(ref_xy);
    return epe_all < 0.02 && epe_int < 0.02 && epe_seam < 0.02 && epe_edge < 0.025 &&
           close_pct >= 96.0 && changed > 0 && still_max == 0.0f;
}

// Direct GPU side-by-side parity & timing benchmark: inline fg_mpp_flow_l1 vs Core AI ML encoder (w6_pal)
static int test_mpp_vs_coreai_parity_and_bench(double *mean_epe_out, double *mpp_us_out, double *ml_us_out) {
    NSUInteger w1 = 234, h1 = 135;   // realistic quarter-res L1 size (934x538 / 4)
    NSUInteger s1 = (w1 + 63ul) & ~63ul;

    MTLTextureDescriptor *d1 = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm width:w1 height:h1 mipmapped:NO];
    d1.storageMode = MTLStorageModePrivate; d1.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    id<MTLTexture> cur_l1 = [g_dev newTextureWithDescriptor:d1];
    id<MTLTexture> prev_l1 = [g_dev newTextureWithDescriptor:d1];

    MTLTextureDescriptor *dm = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRG16Float width:w1 height:h1 mipmapped:NO];
    dm.storageMode = MTLStorageModePrivate; dm.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    id<MTLTexture> m1_in = [g_dev newTextureWithDescriptor:dm];
    id<MTLTexture> m1_mpp = [g_dev newTextureWithDescriptor:dm];
    id<MTLTexture> m1_ml = [g_dev newTextureWithDescriptor:dm];

    uint8_t *cur_cpu = malloc(w1 * h1);
    uint8_t *prev_cpu = malloc(w1 * h1);
    __fp16 *m1_cpu = malloc(w1 * h1 * 4);
    fill_synth_l1(cur_cpu, prev_cpu, m1_cpu, w1, h1);
    upload_tex(cur_l1, cur_cpu, 1);
    upload_tex(prev_l1, prev_cpu, 1);
    upload_tex(m1_in, m1_cpu, 4);
    free(cur_cpu); free(prev_cpu); free(m1_cpu);

    // Build a standalone Core AI ML PSO + tensors so we do not touch g_fg_ml_heap before Test 3's zero-alloc check
    NSError *e = nil;
    MTL4LibraryFunctionDescriptor *fn = [MTL4LibraryFunctionDescriptor new];
    fn.library = g_fg_ml_lib; fn.name = @"main";
    MTL4MachineLearningPipelineDescriptor *md = [MTL4MachineLearningPipelineDescriptor new];
    md.machineLearningFunctionDescriptor = fn;
    NSInteger in_dims[4] = {(NSInteger)w1, (NSInteger)h1, 6, 1};
    [md setInputDimensions:[[MTLTensorExtents alloc] initWithRank:4 values:in_dims] atBufferIndex:0];
    id<MTL4Compiler> comp = mtl_comp4();
    id<MTL4MachineLearningPipelineState> ml_pso = [comp newMachineLearningPipelineStateWithDescriptor:md error:&e];
    if (!ml_pso) return 0;

    NSUInteger hsz = ml_pso.intermediatesHeapSize < 16384ul ? 16384ul : ml_pso.intermediatesHeapSize;
    MTLHeapDescriptor *hd = [MTLHeapDescriptor new];
    hd.type = MTLHeapTypePlacement; hd.storageMode = MTLStorageModePrivate; hd.size = hsz;
    id<MTLHeap> ml_heap = [g_dev newHeapWithDescriptor:hd];

    id<MTLBuffer> in_buf = nil, out_buf = nil;
    id<MTLTensor> in_ten = nil, out_ten = nil;
    {
        MTLTensorDescriptor *td = [MTLTensorDescriptor new];
        td.dataType = MTLTensorDataTypeFloat16;
        td.usage = MTLTensorUsageMachineLearning | MTLTensorUsageCompute;
        td.storageMode = MTLStorageModePrivate;
        NSInteger d_in[4] = {(NSInteger)w1, (NSInteger)h1, 6, 1};
        NSInteger st_in[4] = {1, (NSInteger)s1, (NSInteger)(s1 * h1), (NSInteger)(s1 * h1 * 6)};
        td.dimensions = [[MTLTensorExtents alloc] initWithRank:4 values:d_in];
        td.strides = [[MTLTensorExtents alloc] initWithRank:4 values:st_in];
        MTLSizeAndAlign sa = [g_dev tensorSizeAndAlignWithDescriptor:td];
        in_buf = [g_dev newBufferWithLength:(sa.size < 4096 ? 4096 : sa.size) options:MTLResourceStorageModePrivate];
        in_ten = [in_buf newTensorWithDescriptor:td offset:0 error:&e];

        NSInteger d_out[4] = {(NSInteger)w1, (NSInteger)h1, 3, 1};
        NSInteger st_out[4] = {1, (NSInteger)s1, (NSInteger)(s1 * h1), (NSInteger)(s1 * h1 * 3)};
        td.dimensions = [[MTLTensorExtents alloc] initWithRank:4 values:d_out];
        td.strides = [[MTLTensorExtents alloc] initWithRank:4 values:st_out];
        sa = [g_dev tensorSizeAndAlignWithDescriptor:td];
        out_buf = [g_dev newBufferWithLength:(sa.size < 4096 ? 4096 : sa.size) options:MTLResourceStorageModePrivate];
        out_ten = [out_buf newTensorWithDescriptor:td offset:0 error:&e];
    }
    if (!ml_heap || !in_ten || !out_ten) return 0;

    id<MTLBuffer> b_stat = [g_dev newBufferWithLength:sizeof(fg_me_stat) options:MTLResourceStorageModeShared];
    id<MTLBuffer> b_u = [g_dev newBufferWithLength:256 options:MTLResourceStorageModeShared];
    *(fg_me_stat *)b_stat.contents = (fg_me_stat){ .sum_sad = 4096, .hi_cnt = 10, .total_cnt = 2000, .cut = 0, .nz_cnt = 1500 };
    *(fg_me_params *)b_u.contents = (fg_me_params){
        .w0 = (uint32_t)(w1 * 2), .h0 = (uint32_t)(h1 * 2),
        .ml_in_stride = (uint32_t)s1, .ml_out_stride = (uint32_t)s1,
        .w1 = (uint32_t)w1, .h1 = (uint32_t)h1
    };

    MTL4ArgumentTableDescriptor *ad = [MTL4ArgumentTableDescriptor new];
    ad.maxTextureBindCount = 5; ad.maxSamplerStateBindCount = 1; ad.maxBufferBindCount = 3; ad.initializeBindings = YES;
    id<MTL4ArgumentTable> at = [g_dev newArgumentTableWithDescriptor:ad error:&e];
    MTL4ArgumentTableDescriptor *mlad = [MTL4ArgumentTableDescriptor new];
    mlad.maxBufferBindCount = 2; mlad.initializeBindings = YES;
    id<MTL4ArgumentTable> mlat = [g_dev newArgumentTableWithDescriptor:mlad error:&e];
    if (!at || !mlat) return 0;

    enum { WARM = 3, ITERS = 20 };
    uint64_t t_mpp0 = 0, t_mpp1 = 0, t_ml0 = 0, t_ml1 = 0;

    for (int it = 0; it < WARM + ITERS; it++) {
        if (it == WARM) t_mpp0 = now_ns();
        T4 *cb = t4_begin();
        t4_use(cb, cur_l1); t4_use(cb, prev_l1); t4_use(cb, m1_in); t4_use(cb, m1_mpp);
        t4_use(cb, g_fg_mpp_wbuf); t4_use(cb, b_u); t4_use(cb, b_stat);
        id<MTL4ComputeCommandEncoder> ce = t4_compute(cb);
        [ce setArgumentTable:at];
        [at setTexture:cur_l1.gpuResourceID atIndex:0];
        [at setTexture:prev_l1.gpuResourceID atIndex:1];
        [at setTexture:m1_in.gpuResourceID atIndex:2];
        [at setTexture:m1_mpp.gpuResourceID atIndex:3];
        [at setSamplerState:g_fg_me_samp.gpuResourceID atIndex:0];
        [at setAddress:g_fg_mpp_wbuf.gpuAddress atIndex:0];
        [at setAddress:b_u.gpuAddress atIndex:1];
        [at setAddress:b_stat.gpuAddress atIndex:2];
        [ce setComputePipelineState:g_fg_me_pso_mpp_flow];
        [ce dispatchThreadgroups:MTLSizeMake((w1 + 7) / 8, (h1 + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(32, 4, 1)];
        t4_end(cb, ce);
        t4_wait(cb);
    }
    t_mpp1 = now_ns();

    for (int it = 0; it < WARM + ITERS; it++) {
        if (it == WARM) t_ml0 = now_ns();
        T4 *cb = t4_begin();
        t4_use(cb, cur_l1); t4_use(cb, prev_l1); t4_use(cb, m1_in); t4_use(cb, m1_ml);
        t4_use(cb, in_buf); t4_use(cb, out_buf); t4_use(cb, in_ten); t4_use(cb, out_ten);
        t4_use(cb, ml_heap); t4_use(cb, b_u); t4_use(cb, b_stat);
        id<MTL4ComputeCommandEncoder> ce = t4_compute(cb);
        [ce setArgumentTable:at];
        [at setTexture:cur_l1.gpuResourceID atIndex:0];
        [at setTexture:prev_l1.gpuResourceID atIndex:1];
        [at setTexture:m1_in.gpuResourceID atIndex:2];
        [at setSamplerState:g_fg_me_samp.gpuResourceID atIndex:0];
        [at setAddress:in_buf.gpuAddress atIndex:0];
        [at setAddress:b_u.gpuAddress atIndex:1];
        [at setAddress:b_stat.gpuAddress atIndex:2];
        fg_me_dispatch_2d(ce, g_fg_me_pso_ml_pack, w1, h1);
        [ce barrierAfterStages:MTLStageDispatch beforeQueueStages:MTLStageMachineLearning visibilityOptions:MTL4VisibilityOptionDevice];
        [ce endEncoding];

        t4_keep(cb, ml_pso);
        id<MTL4MachineLearningCommandEncoder> mle = [cb->o->cb machineLearningCommandEncoder];
        [mle setPipelineState:ml_pso];
        [mle setArgumentTable:mlat];
        [mlat setResource:in_ten.gpuResourceID atBufferIndex:0];
        [mlat setResource:out_ten.gpuResourceID atBufferIndex:1];
        [mle dispatchNetworkWithIntermediatesHeap:ml_heap];
        [mle barrierAfterStages:MTLStageMachineLearning beforeQueueStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice];
        [mle endEncoding];

        ce = [cb->o->cb computeCommandEncoder];
        [ce setArgumentTable:at];
        [at setTexture:cur_l1.gpuResourceID atIndex:0];
        [at setTexture:prev_l1.gpuResourceID atIndex:1];
        [at setTexture:m1_in.gpuResourceID atIndex:2];
        [at setTexture:m1_ml.gpuResourceID atIndex:3];
        [at setSamplerState:g_fg_me_samp.gpuResourceID atIndex:0];
        [at setAddress:out_buf.gpuAddress atIndex:0];
        [at setAddress:b_u.gpuAddress atIndex:1];
        [at setAddress:b_stat.gpuAddress atIndex:2];
        [ce setComputePipelineState:g_fg_me_pso_ml_apply];
        [ce dispatchThreadgroups:MTLSizeMake((w1 + 15) / 16, (h1 + 15) / 16, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
        t4_end(cb, ce);
        t4_wait(cb);
    }
    t_ml1 = now_ns();

    float *mpp_xy = malloc(w1 * h1 * 2 * sizeof(float));
    float *ml_xy = malloc(w1 * h1 * 2 * sizeof(float));
    download_rg16f(m1_mpp, mpp_xy);
    download_rg16f(m1_ml, ml_xy);

    double sum_epe = 0.0;
    for (NSUInteger i = 0; i < w1 * h1; i++) {
        sum_epe += hypot((double)mpp_xy[2 * i] - (double)ml_xy[2 * i],
                         (double)mpp_xy[2 * i + 1] - (double)ml_xy[2 * i + 1]);
    }
    double mean_epe = sum_epe / (double)(w1 * h1);
    double mpp_us = (double)(t_mpp1 - t_mpp0) / (double)ITERS / 1e3;
    double ml_us = (double)(t_ml1 - t_ml0) / (double)ITERS / 1e3;
    if (mean_epe_out) *mean_epe_out = mean_epe;
    if (mpp_us_out) *mpp_us_out = mpp_us;
    if (ml_us_out) *ml_us_out = ml_us;

    printf("Test 3 (MPP inline vs Core AI %s %lux%lu): mean_epe=%.5f L1 px | mpp=%.1f us/iter vs ml_enc=%.1f us/iter (%.2fx)\n",
           FG_COREAI_COMPRESSION, (unsigned long)w1, (unsigned long)h1, mean_epe, mpp_us, ml_us,
           mpp_us > 0.0 ? ml_us / mpp_us : 0.0);
    free(mpp_xy); free(ml_xy);
    return mean_epe < 0.05;
}

static inline uint8_t srgb_u8(float lin) {
    if (lin <= 0.0f) return 0;
    if (lin >= 1.0f) return 255;
    float s = lin <= 0.0031308f ? lin * 12.92f : 1.055f * powf(lin, 1.0f / 2.4f) - 0.055f;
    int v = (int)lrintf(s * 255.0f);
    return (uint8_t)(v < 0 ? 0 : v > 255 ? 255 : v);
}

static void draw_moving_scene_srgb(float fx, float fy, id<MTLTexture> win, id<MTLTexture> dep) {
    static uint8_t *wbuf; static float *dbuf;
    if (!wbuf) { wbuf = malloc((size_t)OW * OH * 4); dbuf = malloc((size_t)OW * OH * 4); }
    int ix = (int)floorf(fx), iy = (int)floorf(fy);
    for (int j = 0; j < OH; j++) {
        for (int i = 0; i < OW; i++) {
            int in_sq = i >= ix && i < ix + SQ && j >= iy && j < iy + SQ;
            int in_outline = !in_sq && i >= ix - 4 && i < ix + SQ + 4 && j >= iy - 4 && j < iy + SQ + 4;
            uint8_t *q = wbuf + 4 * (j * OW + i);
            if (in_sq) {
                int lx = i - ix, ly = j - iy;
                float pat = ((((lx >> 3) ^ (ly >> 3)) & 1) ? 0.96f : 0.72f);
                q[0] = srgb_u8(pat); q[1] = srgb_u8(0.05f); q[2] = srgb_u8(0.05f); q[3] = 255;
            } else if (in_outline) {
                q[0] = 10; q[1] = 10; q[2] = 10; q[3] = 255;
            } else {
                float wave = 0.18f * sinf((float)i * 0.07f + (float)j * 0.04f);
                uint8_t g = srgb_u8(0.30f + wave);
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

static id<CAMetalDrawable> step_tick_hz(double hz) {
    id<CAMetalDrawable> dr = next_dr();
    FakeLinkUpdateW37 *u = [FakeLinkUpdateW37 new];
    u.drawable = dr;
    g_ts += 1.0 / hz;
    u.targetPresentationTimestamp = g_ts;
    u.targetTimestamp = CACurrentMediaTime() + 0.008;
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
    setenv("DM_FRAMEGEN_HOST_MOTION", "1", 1);
    setenv("DM_FRAMEGEN_MODE", "120", 1);
    setenv("DM_PRESENT_REPEAT", "0", 1);
    unsetenv("DM_FPS");
    setenv("DM_PRESENT_HZ", "0", 1);
    setenv("DM_PRESENT_TRIM", "0", 1);
    setenv("DM_PRESENT_SNAP", "0", 1);
    setenv("DM_PRESENT_SHARPEN", "0", 1);
    setenv("DM_PRESENT_UPSCALE", "off", 1);
    setenv("DM_POST_AA", "off", 1);
    setenv("DM_PSO_PREPARE", "0", 1);
    unsetenv("DM_FRAMEGEN_MOTION");
    unsetenv("DM_FRAMEGEN_ECO");
    unsetenv("DM_PRESET");

    memset(g_fps_page, 0, sizeof g_fps_page);
    *(uint32_t *)(g_fps_page + FSTEP_UNIT_OFF) = 60;
    nvn_fstep_target_put(g_fps_page, 30.0f);

    mtl_init();
    if (!fg_supported()) {
        printf("t_w37_mpp_conv2d_coreai: no Metal 4 MetalFX frame interpolator on %s; skipped\n", g_dev.name.UTF8String);
        return 0;
    }

    // Test 1: Init & embedded artifacts
    int me_ok = fg_me_init();
    int mpp_ok = fg_mpp_init();
    int ml_ok = fg_ml_init();
    printf("Test 1 (init): me=%d mpp=%d ml=%d weights=%u pkg=%s (%s, %u B)\n",
           me_ok, mpp_ok, ml_ok, FG_MPP_WEIGHT_HALFS, FG_COREAI_PKG_HASH, FG_COREAI_COMPRESSION, FG_COREAI_PKG_TOTAL_BYTES);
    CHECK(me_ok && mpp_ok && ml_ok && FG_MPP_WEIGHT_HALFS == 3251u &&
          g_fg_me_pso_mpp_flow != nil && g_fg_mpp_wbuf != nil &&
          g_fg_ml_lib != nil && g_fg_me_pso_ml_pack != nil && g_fg_me_pso_ml_apply != nil,
          "Test 1: fg_mpp_init() and fg_ml_init() succeed with FG_MPP_WEIGHT_HALFS == 3251");

    // Test 2: Multi-tile (64x40) + odd-boundary (53x37) fg_mpp_flow_l1 vs CPU FP32 reference
    CHECK(test_mpp_vs_cpu_ref(64, 40, "multi-tile"),
          "Test 2a: fg_mpp_flow_l1 64x40 multi-tile matches CPU FP32 reference (interior/seams/edges + still exit)");
    CHECK(test_mpp_vs_cpu_ref(53, 37, "odd-boundary"),
          "Test 2b: fg_mpp_flow_l1 53x37 odd-boundary matches CPU FP32 reference (interior/seams/edges + still exit)");

    // Test 3 (part A): Side-by-side GPU parity & timing benchmark (inline MPP vs compressed Core AI ML encoder)
    double parity_epe = 999.0, mpp_us = 0.0, ml_us = 0.0;
    int parity_ok = test_mpp_vs_coreai_parity_and_bench(&parity_epe, &mpp_us, &ml_us);
    CHECK(parity_ok && parity_epe < 0.05,
          "Test 3a: GPU parity between inline MPPTensorOpsConvolution2d and compressed Core AI ML encoder (< 0.05 L1 px mean EPE)");

    // Test 3 (part B) & Test 4: End-to-end fg_present_gen (60 Hz MPP -> 60 Hz ML encoder -> 120 Hz ProMotion MPP)
    g_test_layer = offscreen_layer();
    mtl_present_layer(OW, OH);
    g_dm_present_link = 1; g_link_started = 1; g_link_owns_layer = 1;
    g_delegate = [NvMetalDisplayLinkDelegate new];
    g_ts = CACurrentMediaTime() + 1.0;

    __block tex_t win = make_tex(99971, OW, OH, NVN_FORMAT_RGBA8_SRGB);
    __block tex_t dep = make_tex(99972, OW, OH, NVN_FORMAT_DEPTH32F);
    mtl_tex_init(&win); mtl_tex_init(&dep);
    static const NSUInteger drs_rect[4] = {0, 0, DRS_W, DRS_H};

    id<CAMetalDrawable> (^submit_frame)(double, double, float, float, __strong id<CAMetalDrawable> *) =
        ^id<CAMetalDrawable>(double per, double tick_hz, float sx, float sy, __strong id<CAMetalDrawable> *second) {
        atomic_fetch_add(&g_cur_frame, 1);
        draw_moving_scene_srgb(sx, sy, tex_mtl(&win), tex_mtl(&dep));
        id<MTLTexture> dt = tex_mtl(&dep);
        fg_depth_seen(dt, 1, 0.0);
        fg_depth_pass_end(dt, 140, drs_rect);
        uint64_t copy_ev = 0;
        present_enqueue(&win, per, NULL, &copy_ev);
        if (copy_ev) snap_commit_wait(copy_ev);
        id<CAMetalDrawable> a = step_tick_hz(tick_hz);
        id<CAMetalDrawable> b = step_tick_hz(tick_hz);
        settle();
        if (second) *second = b;
        return a;
    };

    // 4a. 60 Hz default inline MPP path (g_fg_force_ml_enc = 0)
    g_fg_force_ml_enc = 0;
    const double per30 = 2.0 / 60.0;
    id<CAMetalDrawable> d0 = nil, d1 = nil;
    float cx0 = 180.0f, cy0 = 150.0f;
    const float dx = 24.0f, dy = 12.0f;

    // Warm-up captures & build interpolator
    for (int k = 0; k < 2; k++) {
        d0 = submit_frame(per30, 60.0, cx0, cy0, &d1);
    }
    for (int i = 0; i < 500 && interp_state() < 2; i++) usleep(10000);
    CHECK(interp_state() == 2, "Test 4a-init: MetalFX interpolator created for 60 Hz / 120 Hz E2E tests");

    uint64_t mpp_runs0 = atomic_load(&g_fg_mpp_runs);
    uint64_t ml_runs0 = atomic_load(&g_fg_ml_runs);
    float px = cx0, py = cy0;
    double gcx = 0, gcy = 0, gnred = 0;
    for (int step = 1; step <= 6; step++) {
        px += dx; py += dy;
        d0 = submit_frame(per30, 60.0, px, py, &d1);
    }
    measure_drawable(d0.texture, &gcx, &gcy, &gnred);
    double mid_x = (double)px - (double)dx / 2.0 + (double)SQ / 2.0;
    double mid_y = (double)py - (double)dy / 2.0 + (double)SQ / 2.0;
    uint64_t mpp_runs1 = atomic_load(&g_fg_mpp_runs);
    uint64_t ml_runs1 = atomic_load(&g_fg_ml_runs);
    int zero_ml_allocs = (g_fg_ml_heap == nil && g_fg_ml_in_buf[0] == nil && g_fg_ml_in_buf[1] == nil && g_fg_ml_in_buf[2] == nil &&
                          g_fg_ml_out_buf[0] == nil && g_fg_ml_out_buf[1] == nil && g_fg_ml_out_buf[2] == nil);
    printf("Test 3b/4a (60 Hz default MPP): mpp_runs=%llu ml_runs=%llu zero_ml_allocs=%d g=(%.1f,%.1f) mid=(%.1f,%.1f)\n",
           (unsigned long long)(mpp_runs1 - mpp_runs0), (unsigned long long)(ml_runs1 - ml_runs0),
           zero_ml_allocs, gcx, gcy, mid_x, mid_y);
    CHECK((mpp_runs1 - mpp_runs0) >= 4 && (ml_runs1 - ml_runs0) >= 4 && zero_ml_allocs,
          "Test 3b: default inline MPP path runs with g_fg_mpp_runs > 0, g_fg_ml_heap == nil, g_fg_ml_in_buf[0] == nil");
    CHECK(fabs(gcx - mid_x) <= 3.5 && fabs(gcy - mid_y) <= 3.5 && gnred >= SQ * SQ * 0.6,
          "Test 4a: 60 Hz E2E generated frame tracks midpoint via inline MPPTensorOpsConvolution2d");

    // 4b. 60 Hz compressed Core AI ML encoder path (g_fg_force_ml_enc = 1)
    g_fg_force_ml_enc = 1;
    uint64_t mpp_runs_enc0 = atomic_load(&g_fg_mpp_runs);
    uint64_t ml_runs_enc0 = atomic_load(&g_fg_ml_runs);
    for (int step = 1; step <= 4; step++) {
        px += dx; py += dy;
        d0 = submit_frame(per30, 60.0, px, py, &d1);
    }
    measure_drawable(d0.texture, &gcx, &gcy, &gnred);
    mid_x = (double)px - (double)dx / 2.0 + (double)SQ / 2.0;
    mid_y = (double)py - (double)dy / 2.0 + (double)SQ / 2.0;
    uint64_t mpp_runs_enc1 = atomic_load(&g_fg_mpp_runs);
    uint64_t ml_runs_enc1 = atomic_load(&g_fg_ml_runs);
    printf("Test 4b (60 Hz forced ML enc %s): mpp_delta=%llu ml_delta=%llu heap=%s g=(%.1f,%.1f) mid=(%.1f,%.1f)\n",
           FG_COREAI_COMPRESSION, (unsigned long long)(mpp_runs_enc1 - mpp_runs_enc0),
           (unsigned long long)(ml_runs_enc1 - ml_runs_enc0), g_fg_ml_heap ? "live" : "nil", gcx, gcy, mid_x, mid_y);
    CHECK(mpp_runs_enc1 == mpp_runs_enc0 && (ml_runs_enc1 - ml_runs_enc0) >= 3 && g_fg_ml_heap != nil &&
          fabs(gcx - mid_x) <= 3.5 && fabs(gcy - mid_y) <= 3.5 && gnred >= SQ * SQ * 0.6,
          "Test 4b: 60 Hz E2E forced Core AI ML encoder (w6_pal) runs cleanly and tracks midpoint");

    // 4c. 120 Hz ProMotion E2E on default inline MPP path (g_fg_force_ml_enc = 0)
    g_fg_force_ml_enc = 0;
    test_game_fps = 60;
    test_screen_hz = 120;
    nvn_fstep_target_put(g_fps_page, 60.0f);
    g_link_hold_until = 0;
    link_sync();
    const double per60 = 1.0 / 60.0;
    px = 180.0f; py = 140.0f;
    uint64_t mpp_120_0 = atomic_load(&g_fg_mpp_runs);
    uint64_t gen_120_0 = g_fg_gate.gen;
    for (int step = 1; step <= 6; step++) {
        px += dx; py += dy;
        d0 = submit_frame(per60, 120.0, px, py, &d1);
    }
    measure_drawable(d0.texture, &gcx, &gcy, &gnred);
    mid_x = (double)px - (double)dx / 2.0 + (double)SQ / 2.0;
    mid_y = (double)py - (double)dy / 2.0 + (double)SQ / 2.0;
    uint64_t mpp_120_1 = atomic_load(&g_fg_mpp_runs);
    uint64_t gen_120_1 = g_fg_gate.gen;
    printf("Test 4c (120 Hz ProMotion MPP): link_mode=%d gen_delta=%llu mpp_delta=%llu g=(%.1f,%.1f) mid=(%.1f,%.1f)\n",
           g_link_mode, (unsigned long long)(gen_120_1 - gen_120_0), (unsigned long long)(mpp_120_1 - mpp_120_0),
           gcx, gcy, mid_x, mid_y);
    CHECK(g_link_mode == 2 && (gen_120_1 - gen_120_0) >= 4 && (mpp_120_1 - mpp_120_0) >= 4 &&
          fabs(gcx - mid_x) <= 4.0 && fabs(gcy - mid_y) <= 4.0 && gnred >= SQ * SQ * 0.6,
          "Test 4c: 120 Hz ProMotion E2E generated frames track midpoint via inline MPPTensorOpsConvolution2d");

    settle();
    fg_trim(3, g_fence);
    CHECK(g_fg_me_m1_ml == nil && g_fg_ml_heap == nil && g_fg_ml_in_buf[0] == nil && g_fg_mpp_wbuf != nil,
          "Test 4d: fg_trim(3) releases per-session ML/ME resources while keeping resident g_fg_mpp_wbuf");

    printf("t_w37_mpp_conv2d_coreai (encoding thread %s): %d checks, %d failed\n", rec_on() ? "on" : "off", checks, failed);
    return failed != 0;
}}
