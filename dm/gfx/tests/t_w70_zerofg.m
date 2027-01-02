// Wave 70: ZeroFG 1.4 (ReallyZero, Apache-2.0) Metal 4.1 Color-Only x2 & x4 Multi C.O.M.B.O. end-to-end test.
// Verified under MTL_DEBUG_LAYER=1 (DM_NVN_ENC_THREAD=0 and 1):
//   1. DM_FRAMEGEN_MODE=zerofg (x2 30->60 Hz) runs purely from presented snapshots with ZERO depth/velocity
//      captures on RGBA8_SRGB, placing the generated midpoint square accurately without sRGB double-gamma washout.
//   2. Hard scene cut sets c_cut != 0 (g_fg_me_cuts++) and outputs crisp post-cut F(n) with zero ghosting.
//   3. DM_FRAMEGEN_MODE=zerofg4x (x4 30->120 Hz Multi C.O.M.B.O.) on RGBA16F HDR promotes fg_keeps_120hz() == 1,
//      emits 4 monotonic frames (G_0.25 -> G_0.50 -> G_0.75 -> F_1.00) per 30 fps game frame on 120 Hz ticks,
//      and records mtl_presented_shift == 3.0 / 120.0 s.
//   4. Background memory trim (fg_trim(3, ...)) releases all ZeroFG working resources cleanly (fg_zfg_link_held() == 0).
#include "../nvn/nvn_mtl.m"
#include "t_mtl4.h"
#include <objc/runtime.h>

int test_focus = 1, test_fullscreen, test_variable_refresh, test_game_fps = 30, test_screen_hz = 120, test_match_fps;
uint64_t test_focus_since;

static _Atomic int test_thermal, test_low_power;
int dm_thermal_now(void) { return atomic_load(&test_thermal); }
int dm_low_power_now(void) { return atomic_load(&test_low_power); }

@interface FakeLinkUpdateW70 : NSObject
@property id<CAMetalDrawable> drawable;
@property CFTimeInterval targetPresentationTimestamp;
@property CFTimeInterval targetTimestamp;
@end
@implementation FakeLinkUpdateW70
@end

static CAMetalLayer *g_test_layer;
void *front_metal_layer(void) { return (__bridge void *)g_test_layer; }
module_t *module_of(const void *p) { (void)p; return NULL; }
module_t *g_mod; int g_nmod;
void svc_thread_dump(void) {}
uint64_t now_ns(void) { return bp_now(); }

static int checks, failed;
#define CHECK(c, label) do { checks++; if (!(c)) { failed++; fprintf(stderr, "FAIL: %s\n", label); } else printf("ok: %s\n", label); } while (0)

enum { OW = 640, OH = 360, SQ = 64, DX = 24, DY = 12 };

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

static int sq_x(int k) { return 120 + k * DX; }
static int sq_y(int k) { return 90 + k * DY; }

static void draw_srgb_scene(int k, id<MTLTexture> win) {
    static uint8_t *buf;
    if (!buf) buf = malloc((size_t)OW * OH * 4);
    int x = sq_x(k), y = sq_y(k);
    for (int j = 0; j < OH; j++) {
        for (int i = 0; i < OW; i++) {
            uint8_t *q = buf + 4 * (j * OW + i);
            if (i >= x && i < x + SQ && j >= y && j < y + SQ) {
                int lx = i - x, ly = j - y;
                uint8_t v = (((lx >> 3) ^ (ly >> 3)) & 1) ? 245 : 190;
                q[0] = v; q[1] = 20; q[2] = 20; q[3] = 255;
            } else {
                uint8_t bg = (uint8_t)(48 + ((i + j) & 15));
                q[0] = bg; q[1] = bg; q[2] = bg; q[3] = 255;
            }
        }
    }
    upload_tex(win, buf, 4);
}

static void draw_srgb_cut(id<MTLTexture> win) {
    static uint8_t *buf;
    if (!buf) buf = malloc((size_t)OW * OH * 4);
    for (int j = 0; j < OH; j++) {
        for (int i = 0; i < OW; i++) {
            uint8_t *q = buf + 4 * (j * OW + i);
            int hi = ((i / 24) ^ (j / 24)) & 1;
            q[0] = hi ? 12 : 8;
            q[1] = hi ? 235 : 20;
            q[2] = hi ? 235 : 45;
            q[3] = 255;
        }
    }
    upload_tex(win, buf, 4);
}

static void draw_hdr_scene(int k, id<MTLTexture> win) {
    static __fp16 *buf;
    if (!buf) buf = malloc((size_t)OW * OH * 8);
    int x = sq_x(k), y = sq_y(k);
    for (int j = 0; j < OH; j++) {
        for (int i = 0; i < OW; i++) {
            __fp16 *q = buf + 4 * (j * OW + i);
            if (i >= x && i < x + SQ && j >= y && j < y + SQ) {
                int lx = i - x, ly = j - y;
                float v = (((lx >> 3) ^ (ly >> 3)) & 1) ? 1.40f : 0.90f;   // > 1.0 EDR highlight
                q[0] = (__fp16)v; q[1] = (__fp16)0.04f; q[2] = (__fp16)0.04f; q[3] = (__fp16)1.0f;
            } else {
                float bg = 0.14f + 0.04f * sinf((float)i * 0.05f + (float)j * 0.04f);
                q[0] = (__fp16)bg; q[1] = (__fp16)bg; q[2] = (__fp16)bg; q[3] = (__fp16)1.0f;
            }
        }
    }
    upload_tex(win, buf, 8);
}

static void draw_srgb_midtone(id<MTLTexture> win) {
    NSUInteger w = win.width, h = win.height;
    uint8_t *buf = malloc((size_t)w * h * 4);
    for (NSUInteger i = 0; i < w * h; i++) {
        buf[4 * i + 0] = 128; buf[4 * i + 1] = 128; buf[4 * i + 2] = 128; buf[4 * i + 3] = 255;
    }
    upload_tex(win, buf, 4);
    free(buf);
}

static void draw_srgb_720p_partial(int k, id<MTLTexture> win) {
    const int W = 1280, H = 720;
    static uint8_t *buf;
    if (!buf) buf = malloc((size_t)W * H * 4);
    // Flat static gray background so inactive SIMD-groups stay strictly inactive (_578 == false).
    for (int j = 0; j < H; j++) {
        for (int i = 0; i < W; i++) {
            uint8_t *q = buf + 4 * (j * W + i);
            q[0] = 96; q[1] = 96; q[2] = 96; q[3] = 255;
        }
    }
    // 16px-tall moving high-contrast band at y in [256, 272): 256 % 32 == 0, so in the 32px-tall
    // full-res tile covered by each 64-lane zfg_fine_apple32 threadgroup (g_zfg_finest == 2),
    // SIMD-group 0 (y=256..271) is active while SIMD-group 1 (y=272..287) is inactive!
    int bx = 180 + k * 32;
    for (int j = 256; j < 272; j++) {
        for (int i = bx; i < bx + 160 && i < W; i++) {
            uint8_t *q = buf + 4 * (j * W + i);
            int chk = (((i - bx) >> 2) ^ ((j - 256) >> 2)) & 1;
            q[0] = chk ? 245 : 30; q[1] = chk ? 245 : 30; q[2] = chk ? 245 : 30; q[3] = 255;
        }
    }
    // Also place a 64x64 moving red square at y=416..480 for midpoint verification at 720p.
    int sx = 240 + k * 32, sy = 416;
    for (int j = sy; j < sy + 64; j++) {
        for (int i = sx; i < sx + 64 && i < W; i++) {
            uint8_t *q = buf + 4 * (j * W + i);
            uint8_t v = ((((i - sx) >> 3) ^ ((j - sy) >> 3)) & 1) ? 245 : 190;
            q[0] = v; q[1] = 20; q[2] = 20; q[3] = 255;
        }
    }
    upload_tex(win, buf, 4);
}

static void center_avg_rgb(id<MTLTexture> t, double *r_out, double *g_out, double *b_out) {
    NSUInteger row = t.width * 4, bytes = row * t.height;
    id<MTLBuffer> b = [g_dev newBufferWithLength:bytes options:MTLResourceStorageModeShared];
    T4 *cb = t4_begin(); id<MTL4ComputeCommandEncoder> e = t4_copy(cb); t4_use(cb, t); t4_use(cb, b);
    [e copyFromTexture:t sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(t.width, t.height, 1)
              toBuffer:b destinationOffset:0 destinationBytesPerRow:row destinationBytesPerImage:bytes];
    t4_end(cb, e); t4_wait(cb);
    const uint8_t *p = b.contents;
    double sr = 0, sg = 0, sb = 0, cnt = 0;
    for (NSUInteger j = t.height / 4; j < 3 * t.height / 4; j++) {
        for (NSUInteger i = t.width / 4; i < 3 * t.width / 4; i++) {
            const uint8_t *q = p + 4 * (j * t.width + i);   // BGRA8
            sb += q[0]; sg += q[1]; sr += q[2]; cnt++;
        }
    }
    *r_out = sr / cnt; *g_out = sg / cnt; *b_out = sb / cnt;
}

static CAMetalLayer *offscreen_layer_sz(NSUInteger w, NSUInteger h) {
    CAMetalLayer *l = [CAMetalLayer layer];
    l.device = g_dev; l.pixelFormat = MTLPixelFormatBGRA8Unorm; l.framebufferOnly = NO; l.drawableSize = CGSizeMake(w, h);
    return l;
}

static CAMetalLayer *offscreen_layer(void) { return offscreen_layer_sz(OW, OH); }

static id<CAMetalDrawable> next_dr_sz(NSUInteger w, NSUInteger h) {
    static CAMetalLayer *ls[6]; static NSUInteger lw[6], lh[6]; static int k;
    int idx = k % 6;
    if (!ls[idx] || lw[idx] != w || lh[idx] != h) {
        ls[idx] = offscreen_layer_sz(w, h); lw[idx] = w; lh[idx] = h;
        [g_q4 addResidencySet:ls[idx].residencySet];
    }
    k++;
    return [ls[idx] nextDrawable];
}

static id<CAMetalDrawable> next_dr(void) { return next_dr_sz(OW, OH); }

static NvMetalDisplayLinkDelegate *g_delegate;
static double g_ts;
static int g_tick;
static double g_tick_hz = 60.0;

static id<CAMetalDrawable> tick_sz(NSUInteger w, NSUInteger h) {
    FakeLinkUpdateW70 *u = [FakeLinkUpdateW70 new];
    u.drawable = next_dr_sz(w, h);
    double t = g_ts + g_tick++ / g_tick_hz;
    u.targetPresentationTimestamp = t;
    u.targetTimestamp = t + 0.008;
    [g_delegate metalDisplayLink:(CAMetalDisplayLink *)(id)u needsUpdate:(CAMetalDisplayLinkUpdate *)u];
    return u.drawable;
}

static id<CAMetalDrawable> tick(void) { return tick_sz(OW, OH); }

static void settle(void) {
    pthread_mutex_lock(&g_pq_mu);
    while (g_pq_inflight > 0) pthread_cond_wait(&g_pq_cv, &g_pq_mu);
    pthread_mutex_unlock(&g_pq_mu);
}

static void red_centre(id<MTLTexture> t, double *cx, double *cy, double *n) {
    NSUInteger row = t.width * 4, bytes = row * t.height;
    id<MTLBuffer> b = [g_dev newBufferWithLength:bytes options:MTLResourceStorageModeShared];
    T4 *cb = t4_begin(); id<MTL4ComputeCommandEncoder> e = t4_copy(cb); t4_use(cb, t); t4_use(cb, b);
    [e copyFromTexture:t sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(t.width, t.height, 1)
              toBuffer:b destinationOffset:0 destinationBytesPerRow:row destinationBytesPerImage:bytes];
    t4_end(cb, e); t4_wait(cb);
    const uint8_t *p = b.contents;
    double sx = 0, sy = 0, c = 0;
    for (NSUInteger j = 0; j < t.height; j++) {
        for (NSUInteger i = 0; i < t.width; i++) {
            const uint8_t *q = p + 4 * (j * t.width + i);   // BGRA8
            if (q[2] > 140 && q[1] < 80 && q[0] < 80) { sx += i; sy += j; c++; }
        }
    }
    *n = c; *cx = c ? sx / c + 0.5 : -1; *cy = c ? sy / c + 0.5 : -1;
}

int main(void) { @autoreleasepool {
    alarm(120); setbuf(stdout, NULL);
    setenv("DM_FRAMEGEN", "1", 1);
    setenv("DM_FRAMEGEN_MODE", "zerofg", 1);
    setenv("DM_FPS", "30", 1);
    setenv("DM_PRESENT_REPEAT", "0", 1);
    setenv("DM_PRESENT_HZ", "0", 1);
    setenv("DM_PRESENT_TRIM", "0", 1);
    setenv("DM_PRESENT_SNAP", "0", 1);
    setenv("DM_PRESENT_SHARPEN", "0", 1);
    setenv("DM_PRESENT_UPSCALE", "off", 1);
    setenv("DM_POST_AA", "off", 1);
    setenv("DM_PSO_PREPARE", "0", 1);
    unsetenv("DM_PRESET");

    mtl_init();
    CHECK(fg_on() && fg_zfg_on() && fg_zfg_mode() == 1, "ZeroFG x2 mode active from DM_FRAMEGEN_MODE=zerofg");
    CHECK(fg_cap_wanted() == 0, "ZeroFG skips submit-thread depth/velocity capture copies");
    CHECK(fg_keeps_60hz() == 1 && atomic_load(&g_fg_captured) == 0, "ZeroFG keeps 60 Hz link without any 3D depth/upscale capture");

    g_test_layer = offscreen_layer();
    mtl_present_layer(OW, OH);
    g_dm_present_link = 1; g_link_mode = 1; g_link_started = 1; g_link_owns_layer = 1;
    g_delegate = [NvMetalDisplayLinkDelegate new];
    g_ts = CACurrentMediaTime() + 1.0;

    // ---- Test 1: ZeroFG x2 (30 -> 60 Hz) on RGBA8_SRGB without any depth/motion ----
    tex_t win_srgb = make_tex(97001, OW, OH, NVN_FORMAT_RGBA8_SRGB);
    mtl_tex_init(&win_srgb);
    const double per60 = 2.0 / 60.0;
    id<CAMetalDrawable> d0 = nil, d1 = nil;
    for (int k = 0; k < 6; k++) {
        atomic_fetch_add(&g_cur_frame, 1);
        draw_srgb_scene(k, tex_mtl(&win_srgb));
        present_enqueue(&win_srgb, per60, NULL, NULL);
        d0 = tick();
        d1 = tick();
        settle();
    }
    double cx0, cy0, n0, cx1, cy1, n1;
    red_centre(d0.texture, &cx0, &cy0, &n0);
    red_centre(d1.texture, &cx1, &cy1, &n1);
    double ex0 = sq_x(5) - DX * 0.5 + SQ * 0.5, ey0 = sq_y(5) - DY * 0.5 + SQ * 0.5;
    double ex1 = sq_x(5) + SQ * 0.5, ey1 = sq_y(5) + SQ * 0.5;
    printf("ZeroFG x2 sRGB k=5: G=(%.1f, %.1f, n=%.0f; exp %.1f, %.1f) F=(%.1f, %.1f, n=%.0f)\n", cx0, cy0, n0, ex0, ey0, cx1, cy1, n1);
    CHECK(atomic_load(&g_fg_zfg_runs) >= 4, "ZeroFG x2 ran on consecutive frames with zero depth captures");
    CHECK(fabs(cx0 - ex0) <= 3.0 && fabs(cy0 - ey0) <= 3.0 && n0 > SQ * SQ * 0.7, "ZeroFG x2 sRGB places moving square at midpoint");
    CHECK(fabs(cx1 - ex1) <= 1.5 && fabs(cy1 - ey1) <= 1.5, "Real frame F(5) shown accurately on following tick");

    // ---- Test 1b: Uniform (128,128,128) RGBA8_SRGB midtone preservation (no sRGB-vs-linear 128 -> 91 drop) ----
    for (int k = 0; k < 4; k++) {
        atomic_fetch_add(&g_cur_frame, 1);
        draw_srgb_midtone(tex_mtl(&win_srgb));
        present_enqueue(&win_srgb, per60, NULL, NULL);
        d0 = tick();
        d1 = tick();
        settle();
    }
    double mr0, mg0, mb0, mr1, mg1, mb1;
    center_avg_rgb(d0.texture, &mr0, &mg0, &mb0);
    center_avg_rgb(d1.texture, &mr1, &mg1, &mb1);
    printf("ZeroFG sRGB midtone (128,128,128): G=(%.1f, %.1f, %.1f) F=(%.1f, %.1f, %.1f)\n", mr0, mg0, mb0, mr1, mg1, mb1);
    CHECK(fabs(mr0 - 128.0) <= 4.0 && fabs(mg0 - 128.0) <= 4.0 && fabs(mb0 - 128.0) <= 4.0,
          "ZeroFG RGBA8_SRGB preserves uniform (128,128,128) midtone within +/-4");

    // ---- Test 2: Hard Scene Cut Detection ----
    uint64_t cuts0 = atomic_load(&g_fg_me_cuts);
    atomic_fetch_add(&g_cur_frame, 1);
    draw_srgb_cut(tex_mtl(&win_srgb));
    present_enqueue(&win_srgb, per60, NULL, NULL);
    d0 = tick(); d1 = tick(); settle();
    red_centre(d0.texture, &cx0, &cy0, &n0);
    printf("ZeroFG cut: cuts %llu -> %llu, red_ghost_px=%.0f\n", (unsigned long long)cuts0, (unsigned long long)atomic_load(&g_fg_me_cuts), n0);
    CHECK(atomic_load(&g_fg_me_cuts) > cuts0 && n0 < 10.0, "ZeroFG detects hard scene cut with zero previous-scene red ghosting");

    // ---- Test 3: ZeroFG x4 Multi C.O.M.B.O. (30 -> 120 Hz) on RGBA16F HDR ----
    setenv("DM_FRAMEGEN_MODE", "zerofg4x", 1);
    atomic_store(&g_fg_preset_at, 0);
    (void)fg_power_why();
    CHECK(fg_zfg_mode() == 2 && fg_zfg_4x_on() && fg_keeps_120hz(), "ZeroFG 4x activates and promotes 120 Hz link on 120 Hz screen");

    g_link_mode = 2;
    g_tick_hz = 120.0;
    g_ts = CACurrentMediaTime() + 10.0;
    g_tick = 0;
    tex_t win_hdr = make_tex(97002, OW, OH, NVN_FORMAT_RGBA16F);
    mtl_tex_init(&win_hdr);
    const double per120_4x = 4.0 / 120.0;
    id<CAMetalDrawable> qd[4] = {nil, nil, nil, nil};
    uint64_t last_tk = 0;
    for (int k = 0; k < 5; k++) {
        atomic_fetch_add(&g_cur_frame, 1);
        draw_hdr_scene(k, tex_mtl(&win_hdr));
        last_tk = present_enqueue(&win_hdr, per120_4x, NULL, NULL);
        for (int s = 0; s < 4; s++) qd[s] = tick();
        settle();
    }
    double qx[4], qy[4], qn[4];
    for (int s = 0; s < 4; s++) red_centre(qd[s].texture, &qx[s], &qy[s], &qn[s]);
    printf("ZeroFG 4x HDR k=4: G25=%.1f G50=%.1f G75=%.1f F100=%.1f | shift=%.6f s (exp %.6f)\n",
           qx[0], qx[1], qx[2], qx[3], mtl_presented_shift(last_tk), 3.0 / 120.0);
    CHECK(atomic_load(&g_fg_zfg_4x_runs) >= 3, "ZeroFG 4x Multi C.O.M.B.O. executed");
    CHECK(qx[0] < qx[1] && qx[1] < qx[2] && qx[2] < qx[3], "ZeroFG 4x emits strictly monotonic G_0.25 < G_0.50 < G_0.75 < F_1.00");
    CHECK(fabs(qx[1] - (sq_x(4) - DX * 0.5 + SQ * 0.5)) <= 3.5, "ZeroFG 4x G_0.50 midpoint matches analytical center");
    CHECK(fabs(mtl_presented_shift(last_tk) - 3.0 / 120.0) < 1e-9, "ZeroFG 4x records exact 3-tick (25 ms) presentation shift for hle_nvn");

    // ---- Test 4: 1280x720 Partial-Row Motion (exercises zfg_fine_apple32 with g_zfg_finest == 2 and asymmetric SIMD-group activity) ----
    setenv("DM_FRAMEGEN_MODE", "zerofg", 1);
    atomic_store(&g_fg_preset_at, 0);
    (void)fg_power_why();
    g_link_mode = 1;
    g_tick_hz = 60.0;
    g_ts = CACurrentMediaTime() + 20.0;
    g_tick = 0;
    g_test_layer = offscreen_layer_sz(1280, 720);
    mtl_present_layer(1280, 720);
    tex_t win_720 = make_tex(97003, 1280, 720, NVN_FORMAT_RGBA8_SRGB);
    mtl_tex_init(&win_720);
    uint64_t runs720_0 = atomic_load(&g_fg_zfg_runs);
    for (int k = 0; k < 5; k++) {
        atomic_fetch_add(&g_cur_frame, 1);
        draw_srgb_720p_partial(k, tex_mtl(&win_720));
        present_enqueue(&win_720, per60, NULL, NULL);
        d0 = tick_sz(1280, 720);
        d1 = tick_sz(1280, 720);
        settle();
    }
    red_centre(d0.texture, &cx0, &cy0, &n0);
    red_centre(d1.texture, &cx1, &cy1, &n1);
    double ex720 = (240 + 4 * 32) - 16.0 + 32.0, ey720 = 416.0 + 32.0;
    printf("ZeroFG 720p fine_apple32 (finest=%u): G=(%.1f, %.1f, n=%.0f; exp %.1f, %.1f) F=(%.1f, %.1f)\n",
           g_zfg_finest, cx0, cy0, n0, ex720, ey720, cx1, cy1);
    CHECK(g_zfg_finest == 2 && atomic_load(&g_fg_zfg_runs) >= runs720_0 + 3,
          "ZeroFG 1280x720 executes zfg_fine_apple32 (g_zfg_finest == 2) cleanly under partial-row SIMD-group divergence");
    CHECK(fabs(cx0 - ex720) <= 4.0 && fabs(cy0 - ey720) <= 4.0 && n0 > 64 * 64 * 0.7,
          "ZeroFG 1280x720 zfg_fine_apple32 places moving square accurately at midpoint");

    // ---- Test 5: Memory Trim Cleanup ----
    fg_trim(3, g_fence);
    CHECK(!fg_zfg_link_held(), "Background memory trim releases all ZeroFG working resources cleanly");

    printf("t_w70_zerofg: %d checks, %d failed\n", checks, failed);
    return failed != 0;
} }
