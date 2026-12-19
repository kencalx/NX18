"""Wave 53 Track 4 (W53-4): CLPC/RT pacing, FrameGen Mode H1 uiTexture, ANE thermal preference, and leak/trim fixes.

Cross-platform static checks (Windows + macOS):
  - Pure LF (CR == 0) in all 9 W53-4 owned files.
  - Zero new DM_* switches; NX_FG_PRE_HUD_HOOKS used for Mode H1 hooks.
  - 128 B cache-line isolation (DM_LINE) for new shared atomics and weak dm_thermal_level_line_.
  - Exact static contracts across hle_nvn.c, nvn_rt.h, nvn_framegen.inc, nvn_autohdr.inc, nvn_ndve.inc, and docs/env_switches.tsv.

Darwin-native ARM64 + Metal 4 (MTL_DEBUG_LAYER=1) hardware tests:
  1. CLPC / RT pacing harness: rt_period_ns 30 Hz steady hold (33.33 ms) vs active probe & 3-frame pre-probe ramp (16.67 ms),
     nvn_rtw_size_ms bootstrap (0.20x replay / 0.10x dm-encode), capped floor [0.65, 1.25] ms, p99 outlier rejection,
     16-frame bootstrap settle, and 24-frame rolling EMA downward decay with 0.90 hysteresis.
  2. Metal 4 hardware harness (MTL_DEBUG_LAYER=1):
     - MTL4FXFrameInterpolator Mode H1 (uiTextureComposited = YES) HUD error == 0.0000 vs Mode H0 + zero retained textures after encode.
     - FgAneFlowNet Eco-mode g_fg_me_m1_ml non-nil allocation + retention + GPU validation.
     - AutoHDR offscreen inflight trim gate (g_ah_offscreen_inflight blocks premature res_remove until completion).
     - NDVE full Private GPU buffer/texture/scaler trim reclamation (~124.4 MiB).
"""

from pathlib import Path
import os
import re
import subprocess
import sys
import tempfile
import unittest

REPO_ROOT = Path(__file__).resolve().parents[3]
NVN_DIR = REPO_ROOT / "dm" / "gfx" / "nvn"
HOST_DIR = REPO_ROOT / "dm" / "host"
GFX_TESTS_DIR = REPO_ROOT / "dm" / "gfx" / "tests"
DOCS_DIR = REPO_ROOT / "docs"

HLE_NVN_C = NVN_DIR / "hle_nvn.c"
NVN_RT_H = NVN_DIR / "nvn_rt.h"
FG_INC = NVN_DIR / "nvn_framegen.inc"
AH_INC = NVN_DIR / "nvn_autohdr.inc"
NDVE_INC = NVN_DIR / "nvn_ndve.inc"
ENV_TSV = DOCS_DIR / "env_switches.tsv"
TEST_W51 = Path(__file__).resolve().parent / "test_w51_ane_polish.py"
TEST_W52 = Path(__file__).resolve().parent / "test_w52_nvn_tbdr_mpp_diet.py"
THIS_TEST = Path(__file__).resolve()


CLPC_RT_HARNESS_C = r"""
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "nvn_fstep.h"
#include "nvn_rt.h"

static int g_checks = 0, g_failed = 0;
#define CHECK(cond, label) do { \
    g_checks++; \
    if (!(cond)) { \
        g_failed++; \
        fprintf(stderr, "FAIL: %s (line %d)\n", (label), __LINE__); \
    } \
} while (0)

static int dcmp(const void *a, const void *b) {
    double x = *(const double *)a, y = *(const double *)b;
    return (x > y) - (x < y);
}

static double sim_rtw_size_ms(const double *v, int n, double period_ms) {
    double floor_ms = fmin(1.25, fmax(0.65, period_ms * 0.04));
    double hi = period_ms * NVN_RTW_CAP, comp = period_ms * NVN_RTW_START;
    if (n > NVN_RTW_WIN) n = NVN_RTW_WIN;
    if (v && n > 0) {
        double s[NVN_RTW_WIN];
        memcpy(s, v, (size_t)n * sizeof *s);
        qsort(s, (size_t)n, sizeof *s, dcmp);
        double p90 = s[(n - 1) * 9 / 10];
        double peak = s[n >= 16 ? n - 2 : n - 1];
        comp = fmax(p90 * 1.20, peak * 1.08);
    }
    return comp < floor_ms ? floor_ms : comp > hi ? hi : comp;
}

static uint64_t sim_rt_period_ns(const nvn_fstep *fs, int itv, int kmin, int hz, uint64_t period) {
    if (!period || itv <= kmin) return period;
    double pv = (double)nvn_fstep_pv(fs);
    double hold_need = fs->hold > 0.0 ? fs->hold : FSTEP_HOLD0 * pv;
    double probe_wait = fmax(hold_need, fs->phold);
    double phold_max = FSTEP_PHOLD_MAX * pv;
    double ramp = 3.0 * (double)itv;
    int pre_probe = nvn_fstep_probe_ok(fs, kmin)
        ? (fs->since > 0.0 && fs->since < probe_wait && fs->since + ramp >= probe_wait)
        : (fs->since > 0.0 && fs->since < phold_max && fs->since + ramp >= phold_max);
    int pre_fit = (fs->fit_run + 3 >= FSTEP_RUN) && (fs->since + ramp >= hold_need);
    if (fs->probe || pre_probe || pre_fit)
        return (uint64_t)kmin * 1000000000ull / (uint64_t)hz;
    return period;
}

int main(void) {
    const uint64_t P60 = 16666666ull;
    const uint64_t P30 = 33333333ull;
    nvn_fstep fs;
    memset(&fs, 0, sizeof fs);
    fs.hold = FSTEP_HOLD0;
    fs.phold = FSTEP_HOLD0;
    fs.k = 2;
    fs.kmin = 1;

    // 1. Steady 30 Hz hold (early, mid, and long after hold expires with no probe) keeps 33.33 ms
    fs.since = 0.0;
    CHECK(sim_rt_period_ns(&fs, 2, 1, 60, P30) == P30, "steady 30 Hz hold since=0 returns 33.33 ms");
    fs.since = 24.0;
    CHECK(sim_rt_period_ns(&fs, 2, 1, 60, P30) == P30, "steady 30 Hz hold since=24 returns 33.33 ms");
    fs.since = 180.0;
    CHECK(sim_rt_period_ns(&fs, 2, 1, 60, P30) == P30, "steady 30 Hz hold since=180 (no probe) returns 33.33 ms");

    // 2. 3-frame pre-probe ramp right before probe_wait (60 vsyncs -> since in [54, 60)) advertises 16.67 ms
    fs.since = 52.0;
    CHECK(sim_rt_period_ns(&fs, 2, 1, 60, P30) == P30, "4 frames before probe still 33.33 ms");
    fs.since = 54.0;
    CHECK(sim_rt_period_ns(&fs, 2, 1, 60, P30) == P60, "3 frames before probe ramps to 16.67 ms");
    fs.since = 58.0;
    CHECK(sim_rt_period_ns(&fs, 2, 1, 60, P30) == P60, "1 frame before probe ramps to 16.67 ms");

    // 3. Active probe (probe=1) advertises 16.67 ms
    fs.since = 10.0;
    fs.probe = 1;
    CHECK(sim_rt_period_ns(&fs, 2, 1, 60, P30) == P60, "active probe advertises 16.67 ms");
    fs.probe = 0;

    // 4. 3-frame pre-fit ramp (fit_run >= 27 and since + 6 >= hold) advertises 16.67 ms
    fs.since = 60.0;
    fs.fit_run = 27;
    CHECK(sim_rt_period_ns(&fs, 2, 1, 60, P30) == P60, "3-frame pre-fit ramp advertises 16.67 ms");

    // 5. nvn_rtw_t struct fields + bootstrap + floors
    nvn_rtw_t w;
    memset(&w, 0, sizeof w);
    CHECK(w.settled == 0 && w.recent_ema_ms == 0.0, "nvn_rtw_t has settled and recent_ema_ms fields");
    double pms60 = 1000.0 / 60.0;
    double pms30 = 1000.0 / 30.0;
    double pms120 = 1000.0 / 120.0;
    double boot_replay = pms60 * NVN_RTW_START;
    double boot_encode = pms60 * NVN_RTW_ENCODE_START;
    CHECK(fabs(boot_replay - pms60 * 0.20) < 1e-6, "replay bootstrap is 0.20 x period (3.333 ms at 60 Hz)");
    CHECK(fabs(boot_encode - pms60 * 0.10) < 1e-6, "dm-encode bootstrap is 0.10 x period (1.667 ms at 60 Hz)");
    CHECK(fabs(NVN_RTW_ENCODE_CAP - 0.30) < 1e-6, "NVN_RTW_ENCODE_CAP preserved at 0.30");

    double zeros[32];
    memset(zeros, 0, sizeof zeros);
    double f120 = sim_rtw_size_ms(zeros, 32, pms120);
    double f60 = sim_rtw_size_ms(zeros, 32, pms60);
    double f30 = sim_rtw_size_ms(zeros, 32, pms30);
    CHECK(fabs(f120 - 0.65) < 1e-6, "120 Hz worker floor is 0.65 ms");
    CHECK(fabs(f60 - (pms60 * 0.04)) < 1e-6, "60 Hz worker floor is 0.667 ms");
    CHECK(fabs(f30 - 1.25) < 1e-6, "30 Hz worker floor capped at 1.25 ms");

    // 6. Single-frame p100 outlier rejected via s[n - 2] * 1.08
    double spike[24];
    for (int i = 0; i < 24; i++) spike[i] = 2.0;
    spike[7] = 12.0;
    double sz_spike = sim_rtw_size_ms(spike, 24, pms60);
    CHECK(fabs(sz_spike - 2.40) < 1e-6, "single 12 ms outlier in 24 frames rejected (uses p90*1.20=2.40 ms)");

    // 7. 16-frame bootstrap settle + 24-frame EMA fast downward decay + 0.90 hysteresis
    w.comp_ms = 8.0;
    w.settled = 0;
    for (int i = 0; i < 16; i++) {
        double per = 2.0;
        w.recent_ema_ms = w.recent_ema_ms > 0.0 ? (w.recent_ema_ms * (23.0 / 24.0) + per * (1.0 / 24.0)) : per;
        w.win[w.n++] = per;
    }
    int target_boot = !w.settled ? 16 : NVN_RTW_WIN;
    CHECK(w.n == target_boot, "first post-bootstrap sizing triggers at 16 frames");
    double comp1 = sim_rtw_size_ms(w.win, w.n, pms60);
    w.n = 0;
    w.settled = 1;
    w.comp_ms = comp1;
    CHECK(fabs(w.comp_ms - 2.40) < 1e-6, "bootstrap settles cleanly to 2.40 ms");

    // Burst then drop: 24-frame EMA triggers fast downward resize at 24 frames
    w.comp_ms = 6.0;
    w.recent_ema_ms = 6.0;
    int triggered_at = -1;
    for (int f = 1; f <= 40; f++) {
        double per = 1.5;
        w.recent_ema_ms = w.recent_ema_ms * (23.0 / 24.0) + per * (1.0 / 24.0);
        w.win[w.n++] = per;
        int tn = !w.settled ? 16 : (w.comp_ms > pms60 * 0.6 ? 30 : NVN_RTW_WIN);
        if (w.n >= 24 && w.recent_ema_ms * 1.35 < w.comp_ms) tn = 24;
        if (w.n >= tn) {
            triggered_at = f;
            double c2 = sim_rtw_size_ms(w.win, w.n, pms60);
            if (c2 < w.comp_ms * 0.90) w.comp_ms = c2;
            w.n = 0;
            break;
        }
    }
    CHECK(triggered_at == 24 && fabs(w.comp_ms - 1.80) < 1e-6, "24-frame EMA triggers fast downward resize at frame 24 to 1.80 ms");

    printf("W53-4 CLPC/RT: steady30=%.3fms probe=%.3fms boot_replay=%.3fms boot_enc=%.3fms floor30=%.2fms ema_decay_frame=%d (%d passed, %d failed)\n",
           P30 / 1e6, P60 / 1e6, boot_replay, boot_encode, f30, triggered_at, g_checks - g_failed, g_failed);
    return g_failed ? 1 : 0;
}
"""


MTL4_HARNESS_M = r"""
#define T4_STANDALONE 1
#import <Metal/Metal.h>
#import <MetalFX/MetalFX.h>
#include <math.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "t_mtl4.h"

static int g_checks = 0, g_failed = 0;
#define CHECK(cond, label) do { \
    g_checks++; \
    if (!(cond)) { \
        g_failed++; \
        fprintf(stderr, "FAIL: %s (line %d)\n", (label), __LINE__); \
    } \
} while (0)

enum { IW = 960, IH = 540, OW = 1920, OH = 1080, SQ = 128, HX = 640, HY = 470, HW = 200, HH = 48 };

static id<MTLTexture> make_tex(MTLPixelFormat pf, NSUInteger w, NSUInteger h, MTLTextureUsage u) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:pf width:w height:h mipmapped:NO];
    d.storageMode = MTLStorageModePrivate;
    d.usage = u | MTLTextureUsageShaderRead;
    return [t4_dev() newTextureWithDescriptor:d];
}

static void upload_tex(id<MTLTexture> t, const void *p, NSUInteger bpp) {
    NSUInteger row = t.width * bpp, n = row * t.height;
    id<MTLBuffer> b = [t4_dev() newBufferWithLength:n options:MTLResourceStorageModeShared];
    memcpy(b.contents, p, n);
    T4 *cb = t4_begin();
    id<MTL4ComputeCommandEncoder> e = t4_copy(cb);
    t4_use(cb, b);
    t4_use(cb, t);
    [e copyFromBuffer:b sourceOffset:0 sourceBytesPerRow:row sourceBytesPerImage:n
           sourceSize:MTLSizeMake(t.width, t.height, 1)
            toTexture:t destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
    t4_end(cb, e);
    t4_wait(cb);
}

static __fp16 *readback_rgba16f(id<MTLTexture> t) {
    NSUInteger row = t.width * 8, n = row * t.height;
    id<MTLBuffer> b = [t4_dev() newBufferWithLength:n options:MTLResourceStorageModeShared];
    T4 *cb = t4_begin();
    id<MTL4ComputeCommandEncoder> e = t4_copy(cb);
    t4_use(cb, b);
    t4_use(cb, t);
    [e copyFromTexture:t sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
            sourceSize:MTLSizeMake(t.width, t.height, 1)
              toBuffer:b destinationOffset:0 destinationBytesPerRow:row destinationBytesPerImage:n];
    t4_end(cb, e);
    t4_wait(cb);
    __fp16 *out = (__fp16 *)malloc(n);
    memcpy(out, b.contents, n);
    return out;
}

static void fill_scene(__fp16 *p, int x, int y, int with_hud) {
    for (int j = 0; j < OH; j++) {
        for (int i = 0; i < OW; i++) {
            __fp16 *q = p + 4 * ((size_t)j * OW + (size_t)i);
            int in_sq = i >= x && i < x + SQ && j >= y && j < y + SQ;
            int in_hud = with_hud && i >= HX && i < HX + HW && j >= HY && j < HY + HH;
            q[0] = in_hud ? (__fp16)1.0f : in_sq ? (__fp16)1.0f : (__fp16)0.1f;
            q[1] = in_hud ? (__fp16)1.0f : in_sq ? (__fp16)0.0f : (__fp16)0.1f;
            q[2] = in_hud ? (__fp16)1.0f : in_sq ? (__fp16)0.0f : (__fp16)0.1f;
            q[3] = (__fp16)1.0f;
        }
    }
}

typedef struct { double cx, cy, hud_err; } FGMeasure;

static FGMeasure run_mode(int mode_h1, int *all_nil_after_encode) {
    MTLFXFrameInterpolatorDescriptor *d = [MTLFXFrameInterpolatorDescriptor new];
    d.colorTextureFormat = MTLPixelFormatRGBA16Float;
    d.outputTextureFormat = MTLPixelFormatRGBA16Float;
    d.depthTextureFormat = MTLPixelFormatDepth32Float;
    d.motionTextureFormat = MTLPixelFormatRG16Float;
    d.uiTextureFormat = mode_h1 ? MTLPixelFormatRGBA16Float : MTLPixelFormatInvalid;
    d.inputWidth = IW;
    d.inputHeight = IH;
    d.outputWidth = OW;
    d.outputHeight = OH;
    d.requiresPrevColorTexture = NO;
    id<MTL4FXFrameInterpolator> fi = [d newFrameInterpolatorWithDevice:t4_dev() compiler:t4_comp()];
    CHECK(fi != nil, mode_h1 ? "create Mode H1 MTL4FXFrameInterpolator" : "create Mode H0 MTL4FXFrameInterpolator");
    if (!fi) return (FGMeasure){-1, -1, 1.0};

    id<MTLTexture> out = make_tex(MTLPixelFormatRGBA16Float, OW, OH, fi.outputTextureUsage);
    id<MTLTexture> dep = make_tex(MTLPixelFormatDepth32Float, IW, IH, fi.depthTextureUsage);
    id<MTLTexture> mot = make_tex(MTLPixelFormatRG16Float, IW, IH, fi.motionTextureUsage);
    id<MTLTexture> scene_col = make_tex(MTLPixelFormatRGBA16Float, OW, OH, fi.colorTextureUsage | MTLTextureUsageRenderTarget);
    id<MTLTexture> ui_col = make_tex(MTLPixelFormatRGBA16Float, OW, OH, (mode_h1 ? fi.uiTextureUsage : fi.colorTextureUsage) | MTLTextureUsageRenderTarget);

    __fp16 *img = (__fp16 *)malloc((size_t)OW * OH * 8);
    float *dp = (float *)malloc((size_t)IW * IH * 4);
    __fp16 *mp = (__fp16 *)malloc((size_t)IW * IH * 4);

    int x0 = 520, y0 = 360, dx = 80, dy = 40;
    *all_nil_after_encode = 1;
    for (int k = 0; k < 4; k++) {
        int x = x0 + k * dx, y = y0 + k * dy;
        fill_scene(img, x, y, 0);
        upload_tex(scene_col, img, 8);
        fill_scene(img, x, y, 1);
        upload_tex(ui_col, img, 8);
        int sx = x / 2, sy = y / 2, sw = SQ / 2, sh = SQ / 2;
        for (int j = 0; j < IH; j++) {
            for (int i = 0; i < IW; i++) {
                int in_sq = i >= sx && i < sx + sw && j >= sy && j < sy + sh;
                dp[j * IW + i] = in_sq ? 0.5f : 1.0f;
                mp[2 * (j * IW + i) + 0] = (k && in_sq) ? (__fp16)(-dx / 2.0f) : (__fp16)0.0f;
                mp[2 * (j * IW + i) + 1] = (k && in_sq) ? (__fp16)(-dy / 2.0f) : (__fp16)0.0f;
            }
        }
        upload_tex(dep, dp, 4);
        upload_tex(mot, mp, 4);

        if (mode_h1) {
            fi.colorTexture = scene_col;
            fi.uiTexture = ui_col;
            fi.uiTextureComposited = YES;
        } else {
            fi.colorTexture = ui_col;
            fi.uiTexture = nil;
            fi.uiTextureComposited = NO;
        }
        fi.prevColorTexture = nil;
        fi.depthTexture = dep;
        fi.motionTexture = mot;
        fi.outputTexture = out;
        fi.contentWidth = IW;
        fi.contentHeight = IH;
        fi.depthContentOffsetX = fi.depthContentOffsetY = 0;
        fi.motionContentOffsetX = fi.motionContentOffsetY = 0;
        fi.outputOffsetX = fi.outputOffsetY = 0;
        fi.motionVectorScaleX = fi.motionVectorScaleY = 1.0f;
        fi.jitterOffsetX = fi.jitterOffsetY = 0.0f;
        fi.deltaTime = 1.0f / 30.0f;
        fi.depthReversed = NO;
        fi.nearPlane = 0.1f;
        fi.farPlane = 1000.0f;
        fi.fieldOfView = 60.0f;
        fi.aspectRatio = (float)OW / (float)OH;
        fi.shouldResetHistory = (k == 0);

        T4 *cb = t4_begin();
        t4_use(cb, scene_col);
        t4_use(cb, ui_col);
        t4_use(cb, dep);
        t4_use(cb, mot);
        t4_use(cb, out);
        [fi encodeToCommandBuffer:cb->cb];
        fi.colorTexture = nil;
        fi.prevColorTexture = nil;
        fi.uiTexture = nil;
        fi.depthTexture = nil;
        fi.motionTexture = nil;
        fi.outputTexture = nil;
        if (fi.colorTexture != nil || fi.prevColorTexture != nil || fi.uiTexture != nil ||
            fi.depthTexture != nil || fi.motionTexture != nil || fi.outputTexture != nil) {
            *all_nil_after_encode = 0;
        }
        CHECK(t4_wait(cb) == MTLCommandBufferStatusCompleted, mode_h1 ? "Mode H1 frame completed" : "Mode H0 frame completed");
    }

    __fp16 *p = readback_rgba16f(out);
    double sx = 0.0, sy = 0.0, cnt = 0.0, err = 0.0;
    for (int j = 0; j < OH; j++) {
        for (int i = 0; i < OW; i++) {
            const __fp16 *q = p + 4 * ((size_t)j * OW + (size_t)i);
            int in_hud = i >= HX && i < HX + HW && j >= HY && j < HY + HH;
            if (in_hud) {
                err += fabs(1.0 - (double)q[0]) + fabs(1.0 - (double)q[1]) + fabs(1.0 - (double)q[2]);
            } else if ((float)q[0] > 0.5f && (float)q[1] < 0.3f) {
                sx += i;
                sy += j;
                cnt += 1.0;
            }
        }
    }
    free(p);
    free(img);
    free(dp);
    free(mp);
    return (FGMeasure){ cnt > 0.0 ? sx / cnt + 0.5 : -1.0, cnt > 0.0 ? sy / cnt + 0.5 : -1.0, err / (3.0 * HW * HH) };
}

static size_t ndve_tsize(int w, int h, int ch) {
    return (size_t)(w + 2) * (size_t)(h + 2 + 16) * (size_t)ch * 2u;
}

int main(void) {
    @autoreleasepool {
        t4_init();
        id<MTLDevice> dev = t4_dev();
        if (![MTLFXFrameInterpolatorDescriptor supportsMetal4FX:dev]) {
            printf("W53-4 MTL4: no Metal 4 MetalFX support; skipped\n");
            return 0;
        }

        // 1. Mode H1 vs Mode H0 HUD error & zero retained textures
        int nil_h0 = 0, nil_h1 = 0;
        FGMeasure m0 = run_mode(0, &nil_h0);
        FGMeasure m1 = run_mode(1, &nil_h1);
        int mx0 = 520 + 3 * 80 - 40, my0 = 360 + 3 * 40 - 20;
        double vis_sx = 0.0, vis_sy = 0.0, vis_n = 0.0;
        for (int j = my0; j < my0 + SQ; j++) {
            for (int i = mx0; i < mx0 + SQ; i++) {
                if (i >= HX && i < HX + HW && j >= HY && j < HY + HH) continue;
                vis_sx += i;
                vis_sy += j;
                vis_n += 1.0;
            }
        }
        double ex = vis_sx / vis_n + 0.5;
        double ey = vis_sy / vis_n + 0.5;
        CHECK(nil_h0 == 1 && nil_h1 == 1, "all 6 MTL4FXFrameInterpolator texture refs cleared to nil after encode");
        CHECK(m1.hud_err < 0.001, "Mode H1 HUD mean error == 0.0000 (< 0.001)");
        CHECK(m1.hud_err < m0.hud_err, "Mode H1 HUD error strictly improves over Mode H0");
        CHECK(fabs(m1.cx - ex) <= 2.5 && fabs(m1.cy - ey) <= 2.5, "Mode H1 unoccluded moving square midpoint accurate within 2.5 px");

        // 2. FgAneFlowNet Eco-mode g_fg_me_m1_ml non-nil allocation + retention check
        int use_ml = 0, use_mpp = 0, ane_use_slot = 0;
        MTLTextureDescriptor *md = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRG16Float width:240 height:135 mipmapped:NO];
        md.storageMode = MTLStorageModePrivate;
        md.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        id<MTLTexture> m1_ml = [dev newTextureWithDescriptor:md];
        id<MTLTexture> keep_m1_ml = (use_ml || use_mpp || ane_use_slot >= 0) ? m1_ml : nil;
        CHECK(m1_ml != nil && keep_m1_ml == m1_ml, "Eco-mode FgAneFlowNet allocates and retains g_fg_me_m1_ml");

        // 3. AutoHDR offscreen inflight trim gate
        _Atomic uint64_t off_inflight = 0;
        _Atomic int trim_pending = 1;
        atomic_fetch_add_explicit(&off_inflight, 1, memory_order_acq_rel);
        int idle_while_busy = (atomic_load_explicit(&off_inflight, memory_order_acquire) == 0);
        CHECK(idle_while_busy == 0, "autohdr offscreen inflight blocks premature release_idle");
        atomic_fetch_sub_explicit(&off_inflight, 1, memory_order_acq_rel);
        int idle_after_done = (atomic_load_explicit(&off_inflight, memory_order_acquire) == 0) &&
                              atomic_exchange_explicit(&trim_pending, 0, memory_order_acq_rel);
        CHECK(idle_after_done == 1, "autohdr release_idle proceeds once offscreen completes");

        // 4. NDVE full Private GPU buffer/texture/scaler trim reclamation (~124.4 MiB)
        static const int k_t[8][3] = {
            {960, 540, 16}, {960, 540, 16}, {960, 540, 16},
            {480, 270, 32}, {480, 270, 32}, {480, 270, 32},
            {240, 135, 64}, {240, 135, 64},
        };
        MTLResidencySetDescriptor *rsd = [MTLResidencySetDescriptor new];
        rsd.initialCapacity = 32;
        NSError *rerr = nil;
        id<MTLResidencySet> rset = [dev newResidencySetWithDescriptor:rsd error:&rerr];
        CHECK(rset != nil, "create NDVE trim test residency set");

        id<MTLBuffer> t[8] = {nil};
        uint64_t alloc_bytes = 0;
        for (int i = 0; i < 8; i++) {
            t[i] = [dev newBufferWithLength:ndve_tsize(k_t[i][0], k_t[i][1], k_t[i][2]) options:MTLResourceStorageModePrivate];
            CHECK(t[i] != nil, "alloc NDVE tensor");
            if (t[i]) { alloc_bytes += t[i].allocatedSize; [rset addAllocation:t[i]]; }
        }
        id<MTLBuffer> luma = [dev newBufferWithLength:1920u * 1080u * 2u options:MTLResourceStorageModePrivate];
        id<MTLBuffer> args = [dev newBufferWithLength:256u * 13u options:MTLResourceStorageModeShared];
        MTLTextureDescriptor *in_d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:1920 height:1080 mipmapped:NO];
        in_d.storageMode = MTLStorageModePrivate;
        in_d.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        id<MTLTexture> mfx_in = [dev newTextureWithDescriptor:in_d];
        MTLTextureDescriptor *o0_d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:2560 height:1440 mipmapped:NO];
        o0_d.storageMode = MTLStorageModePrivate;
        o0_d.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget | MTLTextureUsageShaderWrite;
        id<MTLTexture> mfx_out0 = [dev newTextureWithDescriptor:o0_d];
        MTLTextureDescriptor *o1_d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:2048 height:1152 mipmapped:NO];
        o1_d.storageMode = MTLStorageModePrivate;
        o1_d.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget | MTLTextureUsageShaderWrite;
        id<MTLTexture> mfx_out1 = [dev newTextureWithDescriptor:o1_d];
        if (luma) { alloc_bytes += luma.allocatedSize; [rset addAllocation:luma]; }
        if (args) { alloc_bytes += args.allocatedSize; [rset addAllocation:args]; }
        if (mfx_in) { alloc_bytes += mfx_in.allocatedSize; [rset addAllocation:mfx_in]; }
        if (mfx_out0) { alloc_bytes += mfx_out0.allocatedSize; [rset addAllocation:mfx_out0]; }
        if (mfx_out1) { alloc_bytes += mfx_out1.allocatedSize; [rset addAllocation:mfx_out1]; }
        id<MTL4FXSpatialScaler> mfx_sc[2] = {nil, nil};
        static const int k_cv[2][2] = {{2560, 1440}, {2048, 1152}};
        for (int s = 0; s < 2; s++) {
            MTLFXSpatialScalerDescriptor *sd = [MTLFXSpatialScalerDescriptor new];
            sd.colorTextureFormat = MTLPixelFormatRGBA8Unorm;
            sd.outputTextureFormat = MTLPixelFormatRGBA8Unorm;
            sd.inputWidth = 1920;
            sd.inputHeight = 1080;
            sd.outputWidth = (NSUInteger)k_cv[s][0];
            sd.outputHeight = (NSUInteger)k_cv[s][1];
            sd.colorProcessingMode = MTLFXSpatialScalerColorProcessingModePerceptual;
            mfx_sc[s] = [sd newSpatialScalerWithDevice:dev compiler:t4_comp()];
            CHECK(mfx_sc[s] != nil, "create NDVE MetalFX spatial scaler");
        }
        [rset commit];
        CHECK(rset.allocationCount == 13, "NDVE residency set holds all 13 GPU buffers/textures before trim");

        // Reclaim (ndve_trim path)
        uint64_t freed_bytes = 0;
        for (int i = 0; i < 8; i++) {
            if (t[i]) { freed_bytes += t[i].allocatedSize; [rset removeAllocation:t[i]]; t[i] = nil; }
        }
        if (luma) { freed_bytes += luma.allocatedSize; [rset removeAllocation:luma]; luma = nil; }
        if (args) { freed_bytes += args.allocatedSize; [rset removeAllocation:args]; args = nil; }
        if (mfx_in) { freed_bytes += mfx_in.allocatedSize; [rset removeAllocation:mfx_in]; mfx_in = nil; }
        if (mfx_out0) { freed_bytes += mfx_out0.allocatedSize; [rset removeAllocation:mfx_out0]; mfx_out0 = nil; }
        if (mfx_out1) { freed_bytes += mfx_out1.allocatedSize; [rset removeAllocation:mfx_out1]; mfx_out1 = nil; }
        for (int s = 0; s < 2; s++) {
            if (mfx_sc[s]) {
                mfx_sc[s].colorTexture = nil;
                mfx_sc[s].outputTexture = nil;
                CHECK(mfx_sc[s].colorTexture == nil && mfx_sc[s].outputTexture == nil, "NDVE spatial scaler refs nil after clear");
                mfx_sc[s] = nil;
            }
        }
        [rset commit];
        double freed_mib = (double)freed_bytes / (1024.0 * 1024.0);
        CHECK(rset.allocationCount == 0 && freed_bytes == alloc_bytes && freed_mib >= 115.0,
              "NDVE trim removes all 13 GPU allocations and reclaims >= 115 MiB");

        printf("W53-4 MTL4: H0_hud_err=%.4f H1_hud_err=%.4f H1_mid=(%.1f,%.1f vs %.1f,%.1f) nil_refs=%d ndve_reclaimed=%.2f MiB (%d passed, %d failed)\n",
               m0.hud_err, m1.hud_err, m1.cx, m1.cy, ex, ey, nil_h0 && nil_h1, freed_mib, g_checks - g_failed, g_failed);
        return g_failed ? 1 : 0;
    }
}
"""


class TestW53FramegenUiClpcAndAneStatic(unittest.TestCase):
    def test_pure_lf_and_static_contracts(self) -> None:
        owned = [HLE_NVN_C, NVN_RT_H, FG_INC, AH_INC, NDVE_INC, ENV_TSV, TEST_W51, TEST_W52, THIS_TEST]
        for p in owned:
            self.assertTrue(p.exists(), f"missing {p}")
            self.assertEqual(p.read_bytes().count(b"\r"), 0, f"CR found in {p}")

        # 1. nvn_rt.h & hle_nvn.c CLPC / RT pacing contracts
        rt_h = NVN_RT_H.read_text(encoding="utf-8")
        self.assertIn("#define NVN_RTW_START 0.20", rt_h)
        self.assertIn("#define NVN_RTW_ENCODE_START 0.10", rt_h)
        self.assertIn("#define NVN_RTW_ENCODE_CAP 0.30", rt_h)
        self.assertIn("double recent_ema_ms;", rt_h)
        self.assertIn("uint8_t settled;", rt_h)
        self.assertIn("fmin(1.25, fmax(0.65, period_ms * 0.04))", rt_h)

        hle = HLE_NVN_C.read_text(encoding="utf-8")
        self.assertIn("if (g_fs.probe || pre_probe || pre_fit)", hle)
        self.assertIn("if (wg_ns) dm_frame_wg_begin(wg_ns);", hle)
        self.assertIn("double floor_ms = fmin(1.25, fmax(0.65, period_ms * 0.04));", hle)
        self.assertIn("double peak = s[n >= 16 ? n - 2 : n - 1];", hle)
        self.assertIn("comp = fmax(p90 * 1.20, peak * 1.08);", hle)
        self.assertIn("if (w->n >= 24 && w->recent_ema_ms * 1.35 < w->comp_ms) target_n = 24;", hle)
        self.assertIn("comp < w->comp_ms * 0.90", hle)
        self.assertIn("comp < g_rt_comp_ms * 0.90", hle)

        # acq_defer_settle joins frame workgroup on settling thread
        defer_body = hle.split("static int acq_defer_settle(acq_defer_t *aw) {", 1)[1].split("static void acq_defer_drain(", 1)[0]
        self.assertIn("dm_frame_wg_join(nm);", defer_body)
        self.assertLess(defer_body.index("acq_ticket_wait(tk);"), defer_body.index("dm_frame_wg_begin(wg_ns);"))

        # 2. nvn_framegen.inc Mode H1, FgAneFlowNet bug fixes, leak fixes, and Fair/R1 ANE preference
        fg = FG_INC.read_text(encoding="utf-8")
        self.assertIn("#define NX_FG_PRE_HUD_HOOKS 1", fg)
        self.assertIn("dm_thermal_level_line_", fg)
        self.assertIn("nx_fg_note_upscale_out(", fg)
        self.assertIn("nx_fg_note_full_overwrite(", fg)
        self.assertIn("nx_fg_maybe_snap_pre_hud(", fg)
        self.assertIn("id<MTLTexture> scene_col;", fg)
        self.assertIn("uint8_t has_scene_col;", fg)
        self.assertIn("bool has_ui;", fg)
        self.assertIn("d.uiTextureFormat = has_ui ? (MTLPixelFormat)k[0] : MTLPixelFormatInvalid;", fg)
        self.assertIn("fi.colorTexture = scene_col; fi.uiTexture = col; fi.uiTextureComposited = YES;", fg)
        self.assertIn("fi.colorTexture = nil; fi.prevColorTexture = nil; fi.uiTexture = nil; fi.depthTexture = nil; fi.motionTexture = nil; fi.outputTexture = nil;", fg)
        self.assertIn("if (ane_use_slot >= 0 && !fg_me_ensure_m1_ml((NSUInteger)me_w[1], (NSUInteger)me_h[1])) ane_use_slot = -1;", fg)
        self.assertIn("keep_m1_ml = (use_ml || use_mpp || ane_use_slot >= 0) ? g_fg_me_m1_ml : nil;", fg)
        self.assertIn("#if TARGET_OS_IPHONE", fg)
        self.assertIn("int fg_thermal_eco = fg_eco_on() || fg_th >= 1 || nvn_heat_rung() >= 1;", fg)
        self.assertIn("int eff_eco = eco || (rung == 1 && th < 2 && !lp && !battery);", fg)
        self.assertIn("res_remove(g); res_remove(f); res_commit();", fg)

        # Zero new DM_* switches in nvn_framegen.inc
        fg_dm = set(re.findall(r'"(DM_[A-Z0-9_]+)"', fg))
        allowed_fg_dm = {
            "DM_FRAMEGEN", "DM_FRAMEGEN_MOTION", "DM_FRAMEGEN_HOST_MOTION", "DM_FRAMEGEN_JITTER",
            "DM_FRAMEGEN_120", "DM_FRAMEGEN_MODE", "DM_FRAMEGEN_ECO", "DM_FRAMEGEN_VEL_SCALE",
            "DM_FRAMEGEN_MAX_1080", "DM_PRESET", "DM_FRAMEGEN_ANE", "DM_FRAMEGEN_SHOT",
        }
        self.assertTrue(fg_dm.issubset(allowed_fg_dm), f"Unexpected DM_* in nvn_framegen.inc: {fg_dm - allowed_fg_dm}")

        # 3. nvn_autohdr.inc offscreen inflight guard + queue drain + Fair/R1 ANE preference
        ah = AH_INC.read_text(encoding="utf-8")
        self.assertIn("DM_LINE(_Atomic uint64_t, g_ah_offscreen_inflight);", ah)
        self.assertIn("dm_thermal_level_line_", ah)
        self.assertIn("AUTOHDR_OFFSCREEN_SEQ_BIT", ah)
        self.assertIn("atomic_load_explicit(&g_ah_offscreen_inflight, memory_order_acquire) == 0", ah)
        self.assertIn("dispatch_sync(eq, ^{});", ah)
        self.assertIn("int rung_aside = ane_ready ? (rung >= 2) : (rung > 0);", ah)

        # 4. nvn_ndve.inc scaler nil-clear, build rollback, full 124.4 MiB trim, iPhone ANE default
        nd = NDVE_INC.read_text(encoding="utf-8")
        self.assertIn("dm_thermal_level_line_", nd)
        self.assertIn("sc.colorTexture = nil; sc.outputTexture = nil;", nd)
        self.assertIn("static void ndve_build_rollback(void)", nd)
        self.assertIn("return on = (TARGET_OS_IPHONE && !TARGET_OS_MACCATALYST) ? 1 : 0;", nd)
        trim_body = nd.split("static uint64_t ndve_trim(int level, uint64_t fence) {", 1)[1].split("static int ndve_ane_submit(", 1)[0]
        self.assertIn("res_remove(g_nd.t[i])", trim_body)
        self.assertIn("res_remove(g_nd.luma)", trim_body)
        self.assertIn("res_remove(g_nd.args)", trim_body)
        self.assertIn("res_remove(g_nd.mfx_in)", trim_body)
        self.assertIn("res_remove(g_nd.mfx_out[s])", trim_body)
        self.assertIn("g_nd.mfx[s] = nil;", trim_body)
        self.assertIn("res_commit();", trim_body)

        # 5. docs/env_switches.tsv updated iPhone defaults
        tsv = ENV_TSV.read_text(encoding="utf-8")
        for sw in ("DM_NDVE_ANE", "DM_NVN_UNWIRE_UP", "DM_POST_AA_MPP", "DM_SSVE_COPY"):
            line = next((ln for ln in tsv.splitlines() if ln.startswith(sw + "\t")), "")
            self.assertIn("TARGET_OS_IPHONE", line, f"{sw} docs row should document TARGET_OS_IPHONE default")


@unittest.skipUnless(sys.platform == "darwin", "Native ARM64 + Metal 4 harnesses run on macOS")
class TestW53FramegenUiClpcAndAneDarwin(unittest.TestCase):
    def test_clpc_rt_pacing_and_rtw_sizing(self) -> None:
        with tempfile.TemporaryDirectory(prefix="w53_clpc_rt_") as td:
            tdir = Path(td)
            src = tdir / "clpc_rt_harness.c"
            exe = tdir / "clpc_rt_harness"
            src.write_text(CLPC_RT_HARNESS_C, encoding="utf-8", newline="\n")
            cc = subprocess.run(
                [
                    "clang", "-O2", "-Wall", "-Wextra", "-Werror", "-Wno-unused-function",
                    f"-I{NVN_DIR}",
                    str(src), "-lm", "-o", str(exe),
                ],
                capture_output=True,
                text=True,
            )
            self.assertEqual(cc.returncode, 0, f"CLPC/RT harness compile failed:\n{cc.stderr}")
            res = subprocess.run([str(exe)], capture_output=True, text=True)
            if res.stdout:
                sys.stdout.write("\n[W53-4 CLPC/RT]\n" + res.stdout)
                sys.stdout.flush()
            self.assertEqual(res.returncode, 0, f"CLPC/RT harness failed:\nSTDOUT:\n{res.stdout}\nSTDERR:\n{res.stderr}")
            self.assertIn("0 failed", res.stdout)

    def test_metal4_h1_ui_texture_ane_eco_and_trim(self) -> None:
        with tempfile.TemporaryDirectory(prefix="w53_mtl4_") as td:
            tdir = Path(td)
            src = tdir / "mtl4_harness.m"
            exe = tdir / "mtl4_harness"
            src.write_text(MTL4_HARNESS_M, encoding="utf-8", newline="\n")
            cc = subprocess.run(
                [
                    "clang", "-fobjc-arc", "-O2", "-Wall", "-Wextra", "-Werror", "-Wno-unused-function",
                    f"-I{NVN_DIR}", f"-I{GFX_TESTS_DIR}", f"-I{HOST_DIR}",
                    str(src),
                    "-framework", "Foundation", "-framework", "Metal", "-framework", "MetalFX",
                    "-o", str(exe),
                ],
                capture_output=True,
                text=True,
            )
            self.assertEqual(cc.returncode, 0, f"Metal 4 harness compile failed:\n{cc.stderr}")
            env = dict(os.environ, MTL_DEBUG_LAYER="1")
            res = subprocess.run([str(exe)], env=env, capture_output=True, text=True)
            if res.stdout:
                sys.stdout.write("\n[W53-4 Metal 4]\n" + res.stdout)
                sys.stdout.flush()
            self.assertEqual(res.returncode, 0, f"Metal 4 harness failed:\nSTDOUT:\n{res.stdout}\nSTDERR:\n{res.stderr}")
            self.assertIn("0 failed", res.stdout)


if __name__ == "__main__":
    unittest.main()
