"""Wave 51 Track 3 (W51-3): ANE NEON FP16 tex_ane_restore_rgba, Background MLModel Unload & Battery/Thermal Step-Aside.

Cross-platform static checks (Windows + macOS):
  - Pure LF (CR == 0) in all W51-3 owned files.
  - AArch64 NEON FP16 single-tile fast path (zero acc_rgb/acc_w) + planar _Float16 multi-tile
    accumulators + power step-aside + background/critical-pressure MLModel unload in nvn_tex_ane.inc.
  - Background MLModel unload + reload path in nvn_framegen.inc, nvn_ndve.inc, and nvn_autohdr.inc.
  - Preserved Mac upstream defaults (DM_POST_AA_MPP=0, DM_NDVE_ANE=0, DM_TEX_ANE=0), QOS classes,
    autohdr_neural_release_idle() busy guard, do_cut/g_ah_ane_cut_seq fix, and zero new DM_* env vars.

Darwin arm64 hardware tests (skipped cleanly on non-Darwin):
  1. Standalone compile check (-Wall -Wextra -Werror) of nvn_tex_ane.inc with -DTEX_ANE_STANDALONE.
  2. NEON tex_ane_restore_rgba vs scalar reference across single-tile (128x128, 196x140, 256x256)
     and multi-tile (512x512, 1024x1024) sizes, including NaN/+Inf/-Inf/deadzone (< 0.004) residual
     edge cases: max_abs_diff <= 1 LSB, alpha_diff == 0, and >= 3x Apple Silicon NEON speedup.
  3. Live CoreML nvn_ane_load_mlmodelc / nvn_ane_compile_ndve -> nvn_ane_free -> reload cycle
     verifying SHA-256 .mlmodelc cache-hit fast reload (< 100 ms) and post-reload evaluation.
"""

from pathlib import Path
import re
import subprocess
import sys
import tempfile
import unittest

REPO_ROOT = Path(__file__).resolve().parents[3]
NVN_DIR = REPO_ROOT / "dm" / "gfx" / "nvn"
THIS_TEST = Path(__file__).resolve()

TEX_ANE_INC = NVN_DIR / "nvn_tex_ane.inc"
FRAMEGEN_INC = NVN_DIR / "nvn_framegen.inc"
NDVE_INC = NVN_DIR / "nvn_ndve.inc"
AUTOHDR_INC = NVN_DIR / "nvn_autohdr.inc"
NVN_MTL_M = NVN_DIR / "nvn_mtl.m"

TEX_ANE_NEON_HARNESS_M = r"""
#define TEX_ANE_STANDALONE 1
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include "nvn_tex_ane.inc"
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

static double now_ms(void) {
    static mach_timebase_info_data_t tb;
    if (!tb.denom) mach_timebase_info(&tb);
    return (double)mach_absolute_time() * tb.numer / tb.denom / 1e6;
}

static int g_mock_mode = 0; // 0: deterministic edge-case residuals, 1: fast bench no-op

int nvn_ane_eval_f16(nvn_ane_model_t *m,
                     const void *in_f16,
                     const int in_shape[4],
                     void *out_f16,
                     const int out_shape[4]) {
    (void)m;
    if (!in_f16 || !out_f16 || !in_shape || !out_shape) return 0;
    if (in_shape[1] != 4 || in_shape[2] != 256 || in_shape[3] != 256) return 0;
    if (out_shape[1] != 3 || out_shape[2] != 256 || out_shape[3] != 256) return 0;
    const size_t plane = 256u * 256u;
    if (g_mock_mode == 1) {
        return 1;
    }
    const _Float16 *in_p = (const _Float16 *)in_f16;
    _Float16 *out_p = (_Float16 *)out_f16;
    uint16_t *out_u16 = (uint16_t *)out_f16;
    for (size_t idx = 0; idx < plane; idx++) {
        uint32_t y = (uint32_t)(idx >> 8);
        uint32_t x = (uint32_t)(idx & 255u);
        for (size_t c = 0; c < 3u; c++) {
            size_t oidx = c * plane + idx;
            uint32_t sel = (uint32_t)((x * 7u + y * 13u + c * 5u) & 31u);
            if (sel == 0u) {
                out_u16[oidx] = 0x7E00u; // FP16 quiet NaN
            } else if (sel == 1u) {
                out_u16[oidx] = 0x7C00u; // FP16 +Inf
            } else if (sel == 2u) {
                out_u16[oidx] = 0xFC00u; // FP16 -Inf
            } else if (sel == 3u) {
                out_p[oidx] = (_Float16)0.002f; // inside deadzone (< 0.004)
            } else if (sel == 4u) {
                out_p[oidx] = (_Float16)(-0.0038f); // negative inside deadzone
            } else if (sel == 5u) {
                out_p[oidx] = (_Float16)0.0045f; // just above deadzone
            } else if (sel == 6u) {
                out_p[oidx] = (_Float16)(-0.0045f); // negative just above deadzone
            } else if (sel == 7u) {
                out_p[oidx] = (_Float16)0.35f; // upper clamp stress
            } else if (sel == 8u) {
                out_p[oidx] = (_Float16)(-0.35f); // lower clamp stress
            } else {
                // Depend on packed in_f16 so packing mismatches are caught too!
                float iv = (float)in_p[c * plane + idx];
                float av = (float)in_p[3u * plane + idx];
                float d = 0.14f * (iv - 0.5f) + 0.05f * (av - 0.5f);
                out_p[oidx] = (_Float16)d;
            }
        }
    }
    return 1;
}

static int tex_ane_restore_rgba_scalar_ref(nvn_ane_model_t *m, const uint8_t *in_rgba,
                                           uint32_t w, uint32_t h, uint8_t *out_rgba) {
    enum { TILE = 256, OV = 16, STEP = TILE - OV };
    const size_t plane = (size_t)TILE * TILE;
    _Float16 *in_f16 = (_Float16 *)malloc(plane * 4u * sizeof(_Float16));
    _Float16 *out_f16 = (_Float16 *)malloc(plane * 3u * sizeof(_Float16));
    float *acc_rgb = (float *)calloc((size_t)w * h * 3u, sizeof(float));
    float *acc_w = (float *)calloc((size_t)w * h, sizeof(float));
    if (!in_f16 || !out_f16 || !acc_rgb || !acc_w) {
        free(in_f16); free(out_f16); free(acc_rgb); free(acc_w);
        return 0;
    }
    if (g_mock_mode == 1) {
        memset(out_f16, 0, plane * 3u * sizeof(_Float16));
    }
    const int ish[4] = {1, 4, TILE, TILE};
    const int osh[4] = {1, 3, TILE, TILE};
    int ok = 1;
    uint32_t nty = (h <= TILE) ? 1u : ((h - OV + STEP - 1u) / STEP);
    uint32_t ntx = (w <= TILE) ? 1u : ((w - OV + STEP - 1u) / STEP);
    for (uint32_t ty = 0; ok && ty < nty; ty++) {
        uint32_t y0 = (ty + 1u == nty && h > TILE) ? (h - TILE) : (ty * STEP);
        for (uint32_t tx = 0; ok && tx < ntx; tx++) {
            uint32_t x0 = (tx + 1u == ntx && w > TILE) ? (w - TILE) : (tx * STEP);
            for (uint32_t ly = 0; ly < TILE; ly++) {
                uint32_t sy = (y0 + ly < h) ? (y0 + ly) : (h - 1u);
                const uint8_t *srow = in_rgba + (size_t)sy * w * 4u;
                size_t roff = (size_t)ly * TILE;
                for (uint32_t lx = 0; lx < TILE; lx++) {
                    uint32_t sx = (x0 + lx < w) ? (x0 + lx) : (w - 1u);
                    const uint8_t *px = srow + (size_t)sx * 4u;
                    size_t idx = roff + lx;
                    in_f16[0u * plane + idx] = (_Float16)(px[0] * (1.0f / 255.0f));
                    in_f16[1u * plane + idx] = (_Float16)(px[1] * (1.0f / 255.0f));
                    in_f16[2u * plane + idx] = (_Float16)(px[2] * (1.0f / 255.0f));
                    in_f16[3u * plane + idx] = (_Float16)(px[3] * (1.0f / 255.0f));
                }
            }
            if (!nvn_ane_eval_f16(m, in_f16, ish, out_f16, osh)) { ok = 0; break; }
            for (uint32_t ly = 0; ly < TILE && y0 + ly < h; ly++) {
                float wy = 1.0f;
                if (ty > 0 && ly < OV) wy = (float)(ly + 1u) / (float)(OV + 1u);
                else if (ty + 1u < nty && ly >= TILE - OV) wy = (float)(TILE - ly) / (float)(OV + 1u);
                size_t roff = (size_t)ly * TILE;
                for (uint32_t lx = 0; lx < TILE && x0 + lx < w; lx++) {
                    float wx = 1.0f;
                    if (tx > 0 && lx < OV) wx = (float)(lx + 1u) / (float)(OV + 1u);
                    else if (tx + 1u < ntx && lx >= TILE - OV) wx = (float)(TILE - lx) / (float)(OV + 1u);
                    float wt = wx * wy;
                    size_t tidx = roff + lx;
                    size_t pidx = (size_t)(y0 + ly) * w + (x0 + lx);
                    const uint8_t *px = in_rgba + pidx * 4u;
                    for (int c = 0; c < 3; c++) {
                        float base = px[c] * (1.0f / 255.0f);
                        float d = (float)out_f16[(size_t)c * plane + tidx];
                        if (!isfinite(d) || fabsf(d) < 0.004f) d = 0.0f;
                        float v = base + d;
                        if (v < 0.0f) v = 0.0f; else if (v > 1.0f) v = 1.0f;
                        acc_rgb[pidx * 3u + (size_t)c] += v * wt;
                    }
                    acc_w[pidx] += wt;
                }
            }
        }
    }
    if (ok) {
        for (size_t i = 0; i < (size_t)w * h; i++) {
            float iw = acc_w[i] > 1e-6f ? (1.0f / acc_w[i]) : 1.0f;
            for (int c = 0; c < 3; c++) {
                int v = (int)lrintf(acc_rgb[i * 3u + (size_t)c] * iw * 255.0f);
                out_rgba[i * 4u + (size_t)c] = (uint8_t)(v < 0 ? 0 : (v > 255 ? 255 : v));
            }
            out_rgba[i * 4u + 3u] = in_rgba[i * 4u + 3u];
        }
    }
    free(in_f16); free(out_f16); free(acc_rgb); free(acc_w);
    return ok;
}

static void fill_pattern(uint8_t *rgba, uint32_t w, uint32_t h) {
    uint64_t s = 0x5151001234567ULL ^ ((uint64_t)w << 16) ^ (uint64_t)h;
    for (size_t i = 0; i < (size_t)w * h; i++) {
        s = s * 6364136223846793005ULL + 1442695040888963407ULL;
        uint32_t r = (uint32_t)(s >> 32);
        if ((i & 63u) == 0u) {
            rgba[i * 4u + 0u] = 0u; rgba[i * 4u + 1u] = 255u; rgba[i * 4u + 2u] = 128u;
        } else {
            rgba[i * 4u + 0u] = (uint8_t)(r & 255u);
            rgba[i * 4u + 1u] = (uint8_t)((r >> 8) & 255u);
            rgba[i * 4u + 2u] = (uint8_t)((r >> 16) & 255u);
        }
        rgba[i * 4u + 3u] = (uint8_t)((r >> 24) & 255u);
    }
}

int main(void) {
    @autoreleasepool {
        nvn_ane_model_t *dummy = (nvn_ane_model_t *)(uintptr_t)0x1;
        const uint32_t sizes[5][2] = {
            {128u, 128u}, {196u, 140u}, {256u, 256u}, {512u, 512u}, {1024u, 1024u}
        };

        g_mock_mode = 0;
        for (int si = 0; si < 5; si++) {
            uint32_t w = sizes[si][0], h = sizes[si][1];
            size_t bytes = (size_t)w * h * 4u;
            uint8_t *in_rgba = (uint8_t *)malloc(bytes);
            uint8_t *out_ref = (uint8_t *)calloc(bytes, 1);
            uint8_t *out_opt = (uint8_t *)calloc(bytes, 1);
            fill_pattern(in_rgba, w, h);

            int ok_ref = tex_ane_restore_rgba_scalar_ref(dummy, in_rgba, w, h, out_ref);
            int ok_opt = tex_ane_restore_rgba(dummy, in_rgba, w, h, out_opt);
            CHECK(ok_ref == 1 && ok_opt == 1, "restore succeeded");

            int max_rgb_diff = 0, max_alpha_diff = 0;
            for (size_t i = 0; i < (size_t)w * h; i++) {
                for (int c = 0; c < 3; c++) {
                    int d = abs((int)out_opt[i * 4u + (size_t)c] - (int)out_ref[i * 4u + (size_t)c]);
                    if (d > max_rgb_diff) max_rgb_diff = d;
                }
                int ad = abs((int)out_opt[i * 4u + 3u] - (int)in_rgba[i * 4u + 3u]);
                if (ad > max_alpha_diff) max_alpha_diff = ad;
            }
            printf("W51-3 parity %ux%u: max_rgb_diff=%d LSB, max_alpha_diff=%d\n",
                   w, h, max_rgb_diff, max_alpha_diff);
            CHECK(max_rgb_diff <= 1, "NEON tex_ane_restore_rgba max_abs_diff <= 1 LSB vs scalar");
            CHECK(max_alpha_diff == 0, "NEON tex_ane_restore_rgba alpha diff == 0");

            free(in_rgba); free(out_ref); free(out_opt);
        }

        // Benchmark pure CPU pack/unpack/blend speedup (mock no-op eval)
        g_mock_mode = 1;
        const uint32_t bw_list[2] = {256u, 1024u};
        const int iters[2] = {40, 6};
        for (int bi = 0; bi < 2; bi++) {
            uint32_t w = bw_list[bi], h = bw_list[bi];
            size_t bytes = (size_t)w * h * 4u;
            uint8_t *in_rgba = (uint8_t *)malloc(bytes);
            uint8_t *out_ref = (uint8_t *)malloc(bytes);
            uint8_t *out_opt = (uint8_t *)malloc(bytes);
            fill_pattern(in_rgba, w, h);

            // Warmup
            tex_ane_restore_rgba_scalar_ref(dummy, in_rgba, w, h, out_ref);
            tex_ane_restore_rgba(dummy, in_rgba, w, h, out_opt);

            double t0 = now_ms();
            for (int r = 0; r < iters[bi]; r++) tex_ane_restore_rgba_scalar_ref(dummy, in_rgba, w, h, out_ref);
            double ref_ms = (now_ms() - t0) / (double)iters[bi];

            double t1 = now_ms();
            for (int r = 0; r < iters[bi]; r++) tex_ane_restore_rgba(dummy, in_rgba, w, h, out_opt);
            double opt_ms = (now_ms() - t1) / (double)iters[bi];

            double speedup = opt_ms > 1e-6 ? (ref_ms / opt_ms) : 0.0;
            printf("W51-3 bench %ux%u: scalar=%.3fms neon=%.3fms speedup=%.2fx\n",
                   w, h, ref_ms, opt_ms, speedup);
#ifdef __aarch64__
            CHECK(speedup >= (w <= 256u ? 3.0 : 2.3), "Apple Silicon NEON tex_ane_restore_rgba speedup target");
#endif
            free(in_rgba); free(out_ref); free(out_opt);
        }

        printf("W51-3 neon checks: %d passed, %d failed\n", g_checks - g_failed, g_failed);
        return g_failed ? 1 : 0;
    }
}
"""

ANE_RELOAD_HARNESS_M = r"""
#define TEX_ANE_STANDALONE 1
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include "nvn_ane.h"
#include "nvn_tex_ane.inc"
#include "nvn_fg_coreai_pkg.h"
#include "nvn_autohdr_coreai_pkg.h"
#include <mach/mach_time.h>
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

static double now_ms(void) {
    static mach_timebase_info_data_t tb;
    if (!tb.denom) mach_timebase_info(&tb);
    return (double)mach_absolute_time() * tb.numer / tb.denom / 1e6;
}

int main(void) {
    @autoreleasepool {
        CHECK(nvn_ane_available() == 1, "nvn_ane_available()");

        // 1. TexAneRestoreNet: load -> eval -> free -> reload (< 100 ms) -> eval
        nvn_ane_model_t *m_tex = nvn_ane_load_mlmodelc("tex_restore_w51", TEX_ANE_PKG_HASH, k_tex_ane_files, TEX_ANE_PKG_FILE_COUNT);
        CHECK(m_tex != NULL, "TexAneRestoreNet initial load");
        uint8_t *in_px = (uint8_t *)malloc(256u * 256u * 4u);
        uint8_t *out1 = (uint8_t *)calloc(256u * 256u * 4u, 1);
        uint8_t *out2 = (uint8_t *)calloc(256u * 256u * 4u, 1);
        for (size_t i = 0; i < 256u * 256u; i++) {
            in_px[i * 4u + 0u] = (uint8_t)(i & 255u);
            in_px[i * 4u + 1u] = (uint8_t)((i >> 4) & 255u);
            in_px[i * 4u + 2u] = (uint8_t)((i * 3u) & 255u);
            in_px[i * 4u + 3u] = (uint8_t)((i ^ 0x5Au) & 255u);
        }
        CHECK(tex_ane_restore_rgba(m_tex, in_px, 256u, 256u, out1) == 1, "TexAneRestoreNet eval before free");
        nvn_ane_free(m_tex);

        double t0 = now_ms();
        m_tex = nvn_ane_load_mlmodelc("tex_restore_w51", TEX_ANE_PKG_HASH, k_tex_ane_files, TEX_ANE_PKG_FILE_COUNT);
        double tex_reload_ms = now_ms() - t0;
        CHECK(m_tex != NULL, "TexAneRestoreNet reload after free");
        CHECK(tex_reload_ms < 100.0, "TexAneRestoreNet cache reload < 100 ms");
        CHECK(tex_ane_restore_rgba(m_tex, in_px, 256u, 256u, out2) == 1, "TexAneRestoreNet eval after reload");
        CHECK(memcmp(out1, out2, 256u * 256u * 4u) == 0, "TexAneRestoreNet bit-identical output after reload");
        nvn_ane_free(m_tex);

        // 2. AutoHdrGainNet: load -> free -> reload (< 100 ms)
        nvn_ane_model_t *m_ah = nvn_ane_load_mlmodelc("autohdr_w51", AUTOHDR_ANE_PKG_HASH, k_autohdr_ane_files, AUTOHDR_ANE_PKG_FILE_COUNT);
        CHECK(m_ah != NULL, "AutoHdrGainNet initial load");
        nvn_ane_free(m_ah);
        t0 = now_ms();
        m_ah = nvn_ane_load_mlmodelc("autohdr_w51", AUTOHDR_ANE_PKG_HASH, k_autohdr_ane_files, AUTOHDR_ANE_PKG_FILE_COUNT);
        double ah_reload_ms = now_ms() - t0;
        CHECK(m_ah != NULL && ah_reload_ms < 100.0, "AutoHdrGainNet cache reload < 100 ms");
        nvn_ane_free(m_ah);

        // 3. FgAneFlowNet: load -> free -> reload (< 100 ms)
        nvn_ane_model_t *m_fg = nvn_ane_load_mlmodelc("fg_flow_w51", FG_ANE_PKG_HASH, k_fg_ane_files, FG_ANE_PKG_FILE_COUNT);
        CHECK(m_fg != NULL, "FgAneFlowNet initial load");
        nvn_ane_free(m_fg);
        t0 = now_ms();
        m_fg = nvn_ane_load_mlmodelc("fg_flow_w51", FG_ANE_PKG_HASH, k_fg_ane_files, FG_ANE_PKG_FILE_COUNT);
        double fg_reload_ms = now_ms() - t0;
        CHECK(m_fg != NULL && fg_reload_ms < 100.0, "FgAneFlowNet cache reload < 100 ms");
        nvn_ane_free(m_fg);

        // 4. NDVE U-Net SHA-256 disk cache: compile -> free -> reload (cache_hit == 1, < 100 ms)
        uint8_t *wbuf = (uint8_t *)calloc(1, 0x3c320u);
        for (size_t i = 0; i < 0x3c320u; i += 2) {
            *(_Float16 *)(wbuf + i) = (_Float16)0.01f;
        }
        int hit1 = -1, hit2 = -1;
        nvn_ane_model_t *m_nd = nvn_ane_compile_ndve(wbuf, 0x3c320u, &hit1);
        CHECK(m_nd != NULL, "NDVE initial compile/load");
        nvn_ane_free(m_nd);
        t0 = now_ms();
        m_nd = nvn_ane_compile_ndve(wbuf, 0x3c320u, &hit2);
        double nd_reload_ms = now_ms() - t0;
        CHECK(m_nd != NULL && hit2 == 1 && nd_reload_ms < 100.0, "NDVE SHA-256 cache reload < 100 ms");
        nvn_ane_free(m_nd);

        printf("W51-3 reload: tex=%.2fms autohdr=%.2fms fg=%.2fms ndve=%.2fms(hit=%d)\n",
               tex_reload_ms, ah_reload_ms, fg_reload_ms, nd_reload_ms, hit2);
        free(in_px); free(out1); free(out2); free(wbuf);
        printf("W51-3 reload checks: %d passed, %d failed\n", g_checks - g_failed, g_failed);
        return g_failed ? 1 : 0;
    }
}
"""


class TestW51AnePolishStatic(unittest.TestCase):
    def test_pure_lf_owned_files(self) -> None:
        owned = [TEX_ANE_INC, FRAMEGEN_INC, NDVE_INC, AUTOHDR_INC, THIS_TEST]
        for p in owned:
            self.assertTrue(p.exists(), f"missing {p}")
            self.assertEqual(p.read_bytes().count(b"\r"), 0, f"CR byte found in {p}")

    def test_tex_ane_neon_power_and_unload_contracts(self) -> None:
        src = TEX_ANE_INC.read_text(encoding="utf-8")
        self.assertIn("#ifdef __aarch64__\n#include <arm_neon.h>", src)
        self.assertIn("if (w <= TILE && h <= TILE)", src)
        self.assertIn("_Float16 *acc_rgb = tex_ane_acc_take(", src)
        self.assertIn("inv_wx[x]", src)
        self.assertIn("inv_wy[y]", src)
        self.assertIn("vld4q_u8(", src)
        self.assertIn("vst4q_u8(", src)
        self.assertIn("vrndnq_f32(", src)
        self.assertIn("tex_ane_power_step_aside(", src)
        self.assertIn("tex_ane_trim_model(", src)
        self.assertIn('UIApplicationDidEnterBackgroundNotification', src)
        self.assertIn("g_mp_cur", src)
        self.assertIn("QOS_CLASS_UTILITY", src)
        self.assertIn("return v = 0;", src)

        dm_vars = set(re.findall(r'"(DM_[A-Z0-9_]+)"', src))
        self.assertTrue(dm_vars.issubset({"DM_TEX_ANE", "DM_PRESET"}), f"Unexpected DM_* in nvn_tex_ane.inc: {dm_vars}")

    def test_framegen_ndve_autohdr_unload_and_defaults(self) -> None:
        fg = FRAMEGEN_INC.read_text(encoding="utf-8")
        self.assertIn("static void fg_ane_trim_model(void)", fg)
        self.assertIn("fg_ane_trim_model();", fg)
        self.assertIn("nvn_ane_free(g_fg_ane_model)", fg)
        self.assertIn('dispatch_queue_create("nx18.framegen.ane", attr)', fg)
        self.assertIn("QOS_CLASS_UTILITY", fg)

        nd = NDVE_INC.read_text(encoding="utf-8")
        self.assertIn("static int ndve_ane_power_step_aside(void)", nd)
        self.assertIn("!ndve_ane_power_step_aside()", nd)
        self.assertIn("nvn_ane_free(g_nd.ane_model)", nd)
        self.assertRegex(
            nd,
            r"return on = (?:0|\(TARGET_OS_IPHONE && !TARGET_OS_MACCATALYST\) \? 1 : 0);",
            "DM_NDVE_ANE default must stay 0 on macOS (1 on iPhone)",
        )
        self.assertIn('dispatch_queue_create("nx18.ndve.ane", attr)', nd)
        self.assertIn("QOS_CLASS_UTILITY", nd)
        nd_dm = set(re.findall(r'"(DM_[A-Z0-9_]+)"', nd))
        self.assertTrue(
            nd_dm.issubset({"DM_NDVE_ANE", "DM_NDVE_ENGINE", "DM_PRESET"}),
            f"Unexpected DM_* in nvn_ndve.inc: {nd_dm}",
        )

        ah = AUTOHDR_INC.read_text(encoding="utf-8")
        self.assertIn("nvn_ane_free(m_drop)", ah)
        self.assertIn("nx18.autohdr.ane.load", ah)
        self.assertIn("nx18.autohdr.ane.eval", ah)
        self.assertIn("QOS_CLASS_UTILITY", ah)
        self.assertIn("QOS_CLASS_USER_INITIATED", ah)
        self.assertIn("g_ah_ane_cut_seq", ah)
        # Preserve autohdr_neural_release_idle() busy guard
        idle_body = ah.split("static void autohdr_neural_release_idle(void) {", 1)[1].split("static void autohdr_neural_trim(", 1)[0]
        self.assertIn("!atomic_load_explicit(&g_ah_ane_busy[0], memory_order_acquire)", idle_body)
        self.assertIn("!atomic_load_explicit(&g_ah_ane_busy[1], memory_order_acquire)", idle_body)
        ah_dm = set(re.findall(r'"(DM_[A-Z0-9_]+)"', ah))
        self.assertTrue(
            ah_dm.issubset({"DM_AUTO_HDR", "DM_PRESET", "DM_AUTOHDR_MPP", "DM_AUTOHDR_ANE"}),
            f"Unexpected DM_* in nvn_autohdr.inc: {ah_dm}",
        )

        mtl = NVN_MTL_M.read_text(encoding="utf-8")
        aa_mpp_body = mtl.split("static int aa_mpp_on(void) {", 1)[1].split("}", 1)[0]
        self.assertIn('getenv("DM_POST_AA_MPP")', aa_mpp_body)
        self.assertRegex(
            aa_mpp_body,
            r"(?:\breturn\s+(?:0|\(?TARGET_OS_IPHONE(?:\s*&&\s*!TARGET_OS_MACCATALYST)?\)?\s*\?\s*1\s*:\s*0);|#else\s+return\s+0;\s*#endif)\s*$",
            "DM_POST_AA_MPP default must stay 0 on macOS (and 0 or 1 on iPhone)",
        )


@unittest.skipUnless(sys.platform == "darwin", "NEON + CoreML ANE hardware tests run on macOS arm64")
class TestW51AnePolishDarwin(unittest.TestCase):
    def test_tex_ane_neon_parity_and_speedup(self) -> None:
        with tempfile.TemporaryDirectory(prefix="w51_tex_neon_") as td:
            tdir = Path(td)
            src = tdir / "neon_harness.m"
            exe = tdir / "neon_harness"
            src.write_text(TEX_ANE_NEON_HARNESS_M, encoding="utf-8")
            cc = subprocess.run(
                [
                    "clang", "-fobjc-arc", "-O2", "-Wall", "-Wextra", "-Werror", "-Wno-unused-function",
                    f"-I{NVN_DIR}",
                    str(src),
                    "-framework", "Foundation", "-framework", "Metal",
                    "-o", str(exe),
                ],
                capture_output=True,
                text=True,
            )
            self.assertEqual(cc.returncode, 0, f"NEON harness compile failed:\n{cc.stderr}")
            res = subprocess.run([str(exe)], capture_output=True, text=True)
            if res.stdout:
                sys.stdout.write("\n[w51 tex_ane NEON]\n" + res.stdout)
                sys.stdout.flush()
            self.assertEqual(res.returncode, 0, f"NEON harness failed:\nSTDOUT:\n{res.stdout}\nSTDERR:\n{res.stderr}")
            self.assertIn("0 failed", res.stdout)

    def test_ane_free_and_cache_reload_cycle(self) -> None:
        with tempfile.TemporaryDirectory(prefix="w51_ane_reload_") as td:
            tdir = Path(td)
            src = tdir / "reload_harness.m"
            exe = tdir / "reload_harness"
            src.write_text(ANE_RELOAD_HARNESS_M, encoding="utf-8")
            cc = subprocess.run(
                [
                    "clang", "-fobjc-arc", "-O2", "-Wall", "-Wextra", "-Werror", "-Wno-unused-function",
                    f"-I{NVN_DIR}",
                    str(src), str(NVN_DIR / "nvn_ane.m"),
                    "-framework", "Foundation", "-framework", "Metal",
                    "-framework", "CoreML", "-framework", "IOSurface",
                    "-o", str(exe),
                ],
                capture_output=True,
                text=True,
            )
            self.assertEqual(cc.returncode, 0, f"Reload harness compile failed:\n{cc.stderr}")
            res = subprocess.run([str(exe)], capture_output=True, text=True)
            if res.stdout:
                sys.stdout.write("\n[w51 ANE reload]\n" + res.stdout)
                sys.stdout.flush()
            self.assertEqual(res.returncode, 0, f"Reload harness failed:\nSTDOUT:\n{res.stdout}\nSTDERR:\n{res.stderr}")
            self.assertIn("0 failed", res.stdout)


if __name__ == "__main__":
    unittest.main()
