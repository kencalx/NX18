"""Wave 50 Track 2 (W50-2): FrameGen dedicated ANE optical flow + fg_mpp_flow_l1 16-row SRAM guard.

Cross-platform static checks (Windows + macOS):
  - Pure LF (CR == 0) in all W50-2 owned files.
  - fg_mpp_flow_l1 16-row h1_tg SRAM guard + fg_ane_pack_l1 & fg_ane_unpack_m1 in dm/gfx/msl/framegen.metal.
  - Embedded FgAneFlowNet w6_pal CoreML bundle in dm/gfx/nvn/nvn_fg_coreai_pkg.h.
  - DM_FRAMEGEN_ANE wiring & fg_link_release cleanup in dm/gfx/nvn/nvn_framegen.inc.

Darwin-native Metal 4.1 + CoreML ANE hardware tests (MTL_DEBUG_LAYER=1):
  1. fg_mpp_flow_l1 executes cleanly on dynamic L1 frames with the 16-row SRAM guard.
  2. FgAneFlowNet (w6_pal) loads & runs on dedicated ANE with zero_copy == 1.
  3. fg_ane_pack_l1 -> ANE -> fg_ane_unpack_m1 reduces warped MSE vs zero-flow by > 50% on translated frames,
     pins crisp static HUD pixels to zero motion, and triggers fg_stat_is_cut on an uncorrelated scene cut.
"""

from pathlib import Path
import os
import subprocess
import sys
import tempfile
import unittest

REPO_ROOT = Path(__file__).resolve().parents[3]
NVN_DIR = REPO_ROOT / "dm" / "gfx" / "nvn"
MSL_DIR = REPO_ROOT / "dm" / "gfx" / "msl"
TOOLS_DIR = REPO_ROOT / "dm" / "gfx" / "tools"
GFX_TESTS_DIR = REPO_ROOT / "dm" / "gfx" / "tests"

FG_ANE_HARNESS_M = r"""
#define T4_STANDALONE 1
#include "t_mtl4.h"
#include "nvn_ane.h"
#include "nvn_fg_coreai_pkg.h"
#include <mach/mach_time.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int g_checks = 0, g_failed = 0;
#define CHECK(cond, label) do { \
    g_checks++; \
    if (!(cond)) { \
        g_failed++; \
        fprintf(stderr, "FAIL: %s (line %d)\n", (label), __LINE__); \
    } \
} while (0)

typedef struct {
    uint32_t w0, h0, iw, ih, cw, ch, dox, doy, dep_w, dep_h, rev, has_prev_m2;
    uint32_t ml_in_stride, ml_out_stride, w1, h1;
    float pyr_u0, pyr_v0, pyr_du, pyr_dv, pyr_umin, pyr_vmin, pyr_umax, pyr_vmax;
} FgMeParams;

typedef struct {
    uint32_t sum_sad, hi_cnt, total_cnt, cut, nz_cnt, pad0, pad1, pad2;
} FgMeStat;

static double now_ms(void) {
    static mach_timebase_info_data_t tb;
    if (!tb.denom) mach_timebase_info(&tb);
    return (double)mach_absolute_time() * tb.numer / tb.denom / 1e6;
}

static float scene_luma(float x, float y) {
    float v = 0.42f
        + 0.22f * sinf(x * 0.085f + y * 0.041f)
        + 0.16f * cosf(x * 0.145f - y * 0.113f)
        + 0.10f * sinf(x * 0.27f) * cosf(y * 0.23f);
    return fminf(fmaxf(v, 0.05f), 0.95f);
}

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc < 2) { fprintf(stderr, "usage: harness <framegen.metallib>\n"); return 2; }
        t4_init();
        id<MTLDevice> dev = t4_dev();
        NSError *err = nil;
        id<MTLLibrary> lib = [dev newLibraryWithURL:[NSURL fileURLWithPath:@(argv[1])] error:&err];
        CHECK(lib != nil, "load framegen.metallib");
        if (!lib) return 1;

        MTLComputePipelineDescriptor *dmpp = [MTLComputePipelineDescriptor new];
        dmpp.computeFunction = t4_fn(lib, @"fg_mpp_flow_l1");
        dmpp.threadGroupSizeIsMultipleOfThreadExecutionWidth = YES;
        id<MTLComputePipelineState> ps_mpp = t4_cps_desc(dmpp, &err);
        id<MTLComputePipelineState> ps_pack = t4_cps(t4_fn(lib, @"fg_ane_pack_l1"), &err);
        MTLComputePipelineDescriptor *dunp = [MTLComputePipelineDescriptor new];
        dunp.computeFunction = t4_fn(lib, @"fg_ane_unpack_m1");
        dunp.threadGroupSizeIsMultipleOfThreadExecutionWidth = YES;
        id<MTLComputePipelineState> ps_unpack = t4_cps_desc(dunp, &err);
        CHECK(ps_mpp != nil, "fg_mpp_flow_l1 pipeline");
        CHECK(ps_pack != nil, "fg_ane_pack_l1 pipeline");
        CHECK(ps_unpack != nil, "fg_ane_unpack_m1 pipeline");

        const uint32_t W1 = 240, H1 = 135;
        MTLTextureDescriptor *td1 = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR16Float width:W1 height:H1 mipmapped:NO];
        td1.storageMode = MTLStorageModeShared;
        td1.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        id<MTLTexture> prev_l1 = [dev newTextureWithDescriptor:td1];
        id<MTLTexture> cur_l1  = [dev newTextureWithDescriptor:td1];
        id<MTLTexture> cut_l1  = [dev newTextureWithDescriptor:td1];

        MTLTextureDescriptor *td2 = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRG16Float width:W1 height:H1 mipmapped:NO];
        td2.storageMode = MTLStorageModeShared;
        td2.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        id<MTLTexture> m1_in  = [dev newTextureWithDescriptor:td2];
        id<MTLTexture> m1_mpp = [dev newTextureWithDescriptor:td2];
        id<MTLTexture> m1_ane = [dev newTextureWithDescriptor:td2];

        // Fill prev_l1 and translated cur_l1 (cur(x,y) = prev(x + dx, y + dy), so backward MV = (+2.5, -1.5))
        // Plus a static high-contrast HUD bar at top-left (x in [12..52], y in [10..26])
        const float dx = 2.5f, dy = -1.5f;
        _Float16 *pbuf = (_Float16 *)calloc(W1 * H1, sizeof(_Float16));
        _Float16 *cbuf = (_Float16 *)calloc(W1 * H1, sizeof(_Float16));
        _Float16 *xbuf = (_Float16 *)calloc(W1 * H1, sizeof(_Float16));
        _Float16 *mbuf = (_Float16 *)calloc(W1 * H1 * 2u, sizeof(_Float16));
        for (uint32_t y = 0; y < H1; y++) {
            for (uint32_t x = 0; x < W1; x++) {
                float pv = scene_luma((float)x, (float)y);
                float cv = scene_luma((float)x + dx, (float)y + dy);
                if (x >= 12 && x < 52 && y >= 10 && y < 26) {
                    float hud = ((x & 3u) < 2u) ? 0.96f : 0.08f;
                    pv = hud;
                    cv = hud;
                }
                pbuf[y * W1 + x] = (_Float16)pv;
                cbuf[y * W1 + x] = (_Float16)cv;
                // Uncorrelated high-contrast checkerboard for scene-cut verification
                xbuf[y * W1 + x] = (_Float16)((((x / 4u) ^ (y / 4u)) & 1u) ? 0.95f : 0.05f);
                mbuf[(y * W1 + x) * 2u + 0u] = (_Float16)2.0f;
                mbuf[(y * W1 + x) * 2u + 1u] = (_Float16)(-1.0f);
            }
        }
        [prev_l1 replaceRegion:MTLRegionMake2D(0, 0, W1, H1) mipmapLevel:0 withBytes:pbuf bytesPerRow:W1 * 2];
        [cur_l1  replaceRegion:MTLRegionMake2D(0, 0, W1, H1) mipmapLevel:0 withBytes:cbuf bytesPerRow:W1 * 2];
        [cut_l1  replaceRegion:MTLRegionMake2D(0, 0, W1, H1) mipmapLevel:0 withBytes:xbuf bytesPerRow:W1 * 2];
        [m1_in   replaceRegion:MTLRegionMake2D(0, 0, W1, H1) mipmapLevel:0 withBytes:mbuf bytesPerRow:W1 * 4];

        id<MTLBuffer> wbuf = [dev newBufferWithLength:sizeof(k_fg_mpp_weights_fp16) options:MTLResourceStorageModeShared];
        memcpy(wbuf.contents, k_fg_mpp_weights_fp16, sizeof(k_fg_mpp_weights_fp16));
        id<MTLBuffer> ubuf = [dev newBufferWithLength:256 options:MTLResourceStorageModeShared];
        memset(ubuf.contents, 0, 256);
        FgMeParams *mp = (FgMeParams *)ubuf.contents;
        mp->w1 = W1; mp->h1 = H1; mp->w0 = W1 * 2; mp->h0 = H1 * 2; mp->iw = W1 * 4; mp->ih = H1 * 4; mp->cw = mp->iw; mp->ch = mp->ih;

        id<MTLBuffer> stat_mpp = [dev newBufferWithLength:64 options:MTLResourceStorageModeShared];
        memset(stat_mpp.contents, 0, 64);
        ((FgMeStat *)stat_mpp.contents)->total_cnt = 100u;
        ((FgMeStat *)stat_mpp.contents)->nz_cnt = 50u;
        ((FgMeStat *)stat_mpp.contents)->sum_sad = 20u * 100u;

        id<MTLBuffer> stat_ane = [dev newBufferWithLength:64 options:MTLResourceStorageModeShared];
        id<MTLBuffer> stat_cut = [dev newBufferWithLength:64 options:MTLResourceStorageModeShared];
        memset(stat_ane.contents, 0, 64);
        memset(stat_cut.contents, 0, 64);

        id<MTLBuffer> ane_in  = [dev newBufferWithLength:(size_t)6 * 135 * 240 * 2 options:MTLResourceStorageModeShared];
        id<MTLBuffer> ane_out = [dev newBufferWithLength:(size_t)3 * 135 * 240 * 2 options:MTLResourceStorageModeShared];

        MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new];
        sd.minFilter = sd.magFilter = MTLSamplerMinMagFilterLinear;
        sd.sAddressMode = sd.tAddressMode = MTLSamplerAddressModeClampToEdge;
        sd.supportArgumentBuffers = YES;
        id<MTLSamplerState> samp = [dev newSamplerStateWithDescriptor:sd];

        // 1. Verify fg_mpp_flow_l1 (16-row SRAM guard) + fg_ane_pack_l1
        T4 *cb1 = t4_begin();
        id<MTL4ComputeCommandEncoder> ce = t4_compute(cb1);
        t4_tex(cb1, ce, T4_CS, cur_l1, 0);
        t4_tex(cb1, ce, T4_CS, prev_l1, 1);
        t4_tex(cb1, ce, T4_CS, m1_in, 2);
        t4_tex(cb1, ce, T4_CS, m1_mpp, 3);
        t4_samp(cb1, ce, T4_CS, samp, 0);
        t4_buf(cb1, ce, T4_CS, wbuf, 0, 0);
        t4_buf(cb1, ce, T4_CS, ubuf, 0, 1);
        t4_buf(cb1, ce, T4_CS, stat_mpp, 0, 2);
        [ce setComputePipelineState:ps_mpp];
        [ce dispatchThreadgroups:MTLSizeMake((W1 + 7) / 8, (H1 + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(32, 4, 1)];
        t4_barrier(ce);
        t4_tex(cb1, ce, T4_CS, cur_l1, 0);
        t4_tex(cb1, ce, T4_CS, prev_l1, 1);
        t4_samp(cb1, ce, T4_CS, samp, 0);
        t4_buf(cb1, ce, T4_CS, ane_in, 0, 0);
        [ce setComputePipelineState:ps_pack];
        [ce dispatchThreadgroups:MTLSizeMake((240 + 15) / 16, (135 + 15) / 16, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
        t4_end(cb1, ce);
        CHECK(t4_wait(cb1) == MTLCommandBufferStatusCompleted, "fg_mpp_flow_l1 + fg_ane_pack_l1 completed");

        // 2. Load & run FgAneFlowNet (w6_pal) on dedicated ANE
        nvn_ane_model_t *m = nvn_ane_load_mlmodelc("fg_flow_test", FG_ANE_PKG_HASH, k_fg_ane_files, FG_ANE_PKG_FILE_COUNT);
        CHECK(m != NULL, "nvn_ane_load_mlmodelc FgAneFlowNet");
        const int ish[4] = {1, 6, 135, 240};
        const int osh[4] = {1, 3, 135, 240};
        int zc = 0;
        int ok = nvn_ane_eval_f16_zero_copy(m, ane_in.contents, ish, ane_out.contents, osh, &zc);
        CHECK(ok == 1, "FgAneFlowNet ANE warmup");
        double t0 = now_ms();
        for (int r = 0; r < 10; r++) {
            ok = nvn_ane_eval_f16_zero_copy(m, ane_in.contents, ish, ane_out.contents, osh, &zc);
        }
        double ane_ms = (now_ms() - t0) / 10.0;
        CHECK(ok == 1 && zc == 1, "FgAneFlowNet ANE zero_copy == 1");
        nvn_ane_free(m);

        // 3. Unpack ANE flow on translated pair + on uncorrelated scene cut
        T4 *cb2 = t4_begin();
        ce = t4_compute(cb2);
        t4_tex(cb2, ce, T4_CS, cur_l1, 0);
        t4_tex(cb2, ce, T4_CS, prev_l1, 1);
        t4_tex(cb2, ce, T4_CS, m1_ane, 2);
        t4_samp(cb2, ce, T4_CS, samp, 0);
        t4_buf(cb2, ce, T4_CS, ane_out, 0, 0);
        t4_buf(cb2, ce, T4_CS, ubuf, 0, 1);
        t4_buf(cb2, ce, T4_CS, stat_ane, 0, 2);
        [ce setComputePipelineState:ps_unpack];
        [ce dispatchThreadgroups:MTLSizeMake((W1 + 15) / 16, (H1 + 15) / 16, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
        t4_barrier(ce);
        t4_tex(cb2, ce, T4_CS, cut_l1, 0);
        t4_tex(cb2, ce, T4_CS, prev_l1, 1);
        t4_tex(cb2, ce, T4_CS, m1_mpp, 2);
        t4_buf(cb2, ce, T4_CS, stat_cut, 0, 2);
        [ce dispatchThreadgroups:MTLSizeMake((W1 + 15) / 16, (H1 + 15) / 16, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
        t4_end(cb2, ce);
        CHECK(t4_wait(cb2) == MTLCommandBufferStatusCompleted, "fg_ane_unpack_m1 completed");

        _Float16 *mout = (_Float16 *)calloc(W1 * H1 * 2u, sizeof(_Float16));
        [m1_ane getBytes:mout bytesPerRow:W1 * 4 fromRegion:MTLRegionMake2D(0, 0, W1, H1) mipmapLevel:0];

        double zero_sq = 0.0, pred_sq = 0.0, hud_max = 0.0;
        for (uint32_t y = 32; y < H1 - 12; y++) {
            for (uint32_t x = 60; x < W1 - 12; x++) {
                float vx = (float)mout[(y * W1 + x) * 2u + 0u];
                float vy = (float)mout[(y * W1 + x) * 2u + 1u];
                zero_sq += (double)(dx * dx + dy * dy);
                pred_sq += (double)((vx - dx) * (vx - dx) + (vy - dy) * (vy - dy));
            }
        }
        for (uint32_t y = 13; y < 23; y++) {
            for (uint32_t x = 15; x < 49; x++) {
                double m_mag = fabs((double)mout[(y * W1 + x) * 2u + 0u]) + fabs((double)mout[(y * W1 + x) * 2u + 1u]);
                if (m_mag > hud_max) hud_max = m_mag;
            }
        }
        double mse_drop = 100.0 * (1.0 - pred_sq / zero_sq);

        const FgMeStat *st_n = (const FgMeStat *)stat_ane.contents;
        const FgMeStat *st_c = (const FgMeStat *)stat_cut.contents;
        double cut_mean = st_c->total_cnt ? ((double)st_c->sum_sad / ((double)st_c->total_cnt * 256.0)) : 0.0;
        double cut_hi   = st_c->total_cnt ? ((double)st_c->hi_cnt / (double)st_c->total_cnt) : 0.0;
        int normal_is_cut = st_n->total_cnt && ((double)st_n->sum_sad / ((double)st_n->total_cnt * 256.0) > 0.18) && ((double)st_n->hi_cnt / (double)st_n->total_cnt > 0.55);
        int cut_detected  = (cut_mean > 0.18 && cut_hi > 0.55);

        printf("W50-2 FG ANE: mse_drop=%.2f%% ane=%.3fms zc=%d hud_max=%.4f cut_mean=%.3f cut_hi=%.3f cut_det=%d\n",
               mse_drop, ane_ms, zc, hud_max, cut_mean, cut_hi, cut_detected);
        CHECK(mse_drop > 50.0, "FgAneFlowNet ANE reduces flow MSE by > 50%");
        CHECK(hud_max < 0.01, "static high-contrast HUD motion pinned to 0");
        CHECK(!normal_is_cut, "translated steady frame not flagged as scene cut");
        CHECK(cut_detected, "uncorrelated scene cut flagged by fg_ane_unpack_m1");

        free(pbuf); free(cbuf); free(xbuf); free(mbuf); free(mout);
        printf("W50-2 checks: %d passed, %d failed\n", g_checks - g_failed, g_failed);
        return g_failed ? 1 : 0;
    }
}
"""


class TestW50FramegenAne(unittest.TestCase):
    def test_pure_lf_and_static_contracts(self) -> None:
        owned = [
            MSL_DIR / "framegen.metal",
            NVN_DIR / "nvn_framegen.inc",
            TOOLS_DIR / "build_fg_coreai.py",
            NVN_DIR / "nvn_fg_coreai_pkg.h",
            Path(__file__).resolve(),
        ]
        for p in owned:
            self.assertTrue(p.exists(), f"missing {p}")
            self.assertNotIn(b"\r", p.read_bytes(), f"CR found in {p}")

        msl = (MSL_DIR / "framegen.metal").read_text(encoding="utf-8")
        self.assertIn("threadgroup half h1_tg[16 * 16 * 16];", msl)
        self.assertIn("kernel void fg_ane_pack_l1(", msl)
        self.assertIn("kernel void fg_ane_unpack_m1(", msl)

        pkg = (NVN_DIR / "nvn_fg_coreai_pkg.h").read_text(encoding="utf-8")
        self.assertIn("FG_ANE_PKG_HASH", pkg)
        self.assertIn("k_fg_ane_files", pkg)

        inc = (NVN_DIR / "nvn_framegen.inc").read_text(encoding="utf-8")
        self.assertIn("DM_FRAMEGEN_ANE", inc)
        self.assertIn("fg_ane_pack_l1", inc)
        self.assertIn("fg_ane_unpack_m1", inc)

    @unittest.skipUnless(sys.platform == "darwin", "Metal 4.1 + CoreML ANE test runs on macOS")
    def test_framegen_ane_and_mpp_guard_hardware(self) -> None:
        with tempfile.TemporaryDirectory(prefix="w50_fg_ane_") as td:
            tdir = Path(td)
            air = tdir / "framegen.air"
            mlib = tdir / "framegen.metallib"
            src = tdir / "harness.m"
            exe = tdir / "harness"
            src.write_text(FG_ANE_HARNESS_M, encoding="utf-8")
            subprocess.run(
                ["xcrun", "-sdk", "macosx", "metal", "-std=metal4.1", "-c", str(MSL_DIR / "framegen.metal"), "-o", str(air)],
                check=True,
            )
            subprocess.run(["xcrun", "-sdk", "macosx", "metallib", str(air), "-o", str(mlib)], check=True)
            subprocess.run(
                [
                    "clang", "-fobjc-arc", "-O2", "-Wall", "-Wextra",
                    f"-I{NVN_DIR}", f"-I{GFX_TESTS_DIR}",
                    str(src), str(NVN_DIR / "nvn_ane.m"),
                    "-framework", "Foundation", "-framework", "Metal",
                    "-framework", "CoreML", "-framework", "IOSurface",
                    "-o", str(exe),
                ],
                check=True,
            )
            env = dict(os.environ, MTL_DEBUG_LAYER="1")
            res = subprocess.run([str(exe), str(mlib)], env=env, capture_output=True, text=True)
            if res.returncode != 0:
                self.fail(f"FrameGen ANE harness failed:\nSTDOUT:\n{res.stdout}\nSTDERR:\n{res.stderr}")
            self.assertIn("W50-2 FG ANE:", res.stdout)


if __name__ == "__main__":
    unittest.main()
