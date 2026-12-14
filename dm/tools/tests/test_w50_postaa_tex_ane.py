"""Wave 50 Track 4 (W50-4): Single-pass MPP Neural Post-AA (cmaa2_mpp_aa) + Async Upload-Time ANE Texture Restoration.

Cross-platform static checks (Windows + macOS):
  - Pure LF (CR == 0) in all W50-4 owned files.
  - cmaa2_mpp_aa with 16-row h1_tg SRAM guard and zero pow() in dm/gfx/msl/cmaa2.metal.
  - PostAaMppNet FP16 weights + TexAneRestoreNet w6_pal bundle in dm/gfx/nvn/nvn_postaa_tex_pkg.h.
  - DM_POST_AA_MPP & nvn_tex_ane.inc hooks in dm/gfx/nvn/nvn_mtl.m.

Darwin-native Metal 4.1 + CoreML ANE hardware tests (MTL_DEBUG_LAYER=1):
  1. cmaa2_mpp_aa reduces MSE vs 8x SSAA ground truth by > 40% on diagonal/shallow edges,
     keeps crisp 1px HUD strokes < 1.5/255 shift, and populates FX_PAD edge/corner texels.
  2. tex_ane_eligible_desc strictly accepts only 2D 1-mip !gpu_written 64..1024 sRGB BC1/BC2/BC3
     (rejecting linear, normal maps, mipmapped, render targets, 3D, > 1024).
  3. Authentic BC1/BC3 decode + TexAneRestoreNet on dedicated ANE improves PSNR > 1.5 dB with
     exact alpha preservation (max_alpha_err == 0).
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

POSTAA_TEX_HARNESS_M = r"""
#define T4_STANDALONE 1
#define TEX_ANE_STANDALONE 1
#include "t_mtl4.h"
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

typedef struct { uint32_t origin[2], size[2], pad[2], reserved[2]; } AaMppParams;

static double now_ms(void) {
    static mach_timebase_info_data_t tb;
    if (!tb.denom) mach_timebase_info(&tb);
    return (double)mach_absolute_time() * tb.numer / tb.denom / 1e6;
}

static void eval_aa_scene(float x, float y, float rgb[3]) {
    // Diagonal + shallow 1:5 Z-edge + curve
    rgb[0] = 0.14f; rgb[1] = 0.22f; rgb[2] = 0.36f;
    if (y > 0.20f * x + 28.0f) { rgb[0] = 0.86f; rgb[1] = 0.78f; rgb[2] = 0.56f; }
    if (y > -0.75f * x + 130.0f && y < -0.75f * x + 152.0f) { rgb[0] = 0.92f; rgb[1] = 0.28f; rgb[2] = 0.24f; }
    float dx = x - 132.0f, dy = y - 82.0f;
    if (dx * dx + dy * dy < 24.0f * 24.0f) { rgb[0] = 0.18f; rgb[1] = 0.78f; rgb[2] = 0.82f; }
}

static uint16_t pack_rgb565(uint8_t r, uint8_t g, uint8_t b) {
    return (uint16_t)(((r * 31u + 127u) / 255u) << 11) |
           (uint16_t)(((g * 63u + 127u) / 255u) << 5) |
           (uint16_t)((b * 31u + 127u) / 255u);
}

static void encode_bc1_fast(const uint8_t *rgba, uint32_t w, uint32_t h, uint8_t *out_bc1) {
    uint32_t bw = w >> 2, bh = h >> 2;
    for (uint32_t by = 0; by < bh; by++) {
        for (uint32_t bx = 0; bx < bw; bx++) {
            uint8_t blk[16][3];
            int imin = 0, imax = 0;
            float lmin = 1e9f, lmax = -1e9f;
            for (uint32_t ty = 0; ty < 4; ty++) {
                for (uint32_t tx = 0; tx < 4; tx++) {
                    const uint8_t *p = rgba + ((size_t)(by * 4u + ty) * w + bx * 4u + tx) * 4u;
                    int idx = (int)(ty * 4u + tx);
                    blk[idx][0] = p[0]; blk[idx][1] = p[1]; blk[idx][2] = p[2];
                    float l = 0.299f * p[0] + 0.587f * p[1] + 0.114f * p[2];
                    if (l < lmin) { lmin = l; imin = idx; }
                    if (l > lmax) { lmax = l; imax = idx; }
                }
            }
            uint16_t c0 = pack_rgb565(blk[imax][0], blk[imax][1], blk[imax][2]);
            uint16_t c1 = pack_rgb565(blk[imin][0], blk[imin][1], blk[imin][2]);
            if (c0 < c1) { uint16_t tmp = c0; c0 = c1; c1 = tmp; }
            if (c0 == c1 && c0 > 0) c1--;
            uint8_t pal[4][3];
            tex_ane_rgb565(c0, pal[0]);
            tex_ane_rgb565(c1, pal[1]);
            for (int c = 0; c < 3; c++) {
                pal[2][c] = (uint8_t)((2u * pal[0][c] + pal[1][c] + 1u) / 3u);
                pal[3][c] = (uint8_t)((pal[0][c] + 2u * pal[1][c] + 1u) / 3u);
            }
            uint32_t bits = 0;
            for (int i = 0; i < 16; i++) {
                int best = 0, bd = 1 << 30;
                for (int k = 0; k < 4; k++) {
                    int dr = (int)blk[i][0] - (int)pal[k][0];
                    int dg = (int)blk[i][1] - (int)pal[k][1];
                    int db = (int)blk[i][2] - (int)pal[k][2];
                    int d = dr * dr + dg * dg + db * db;
                    if (d < bd) { bd = d; best = k; }
                }
                bits |= ((uint32_t)best) << (i * 2);
            }
            uint8_t *dst = out_bc1 + ((size_t)by * bw + bx) * 8u;
            dst[0] = (uint8_t)(c0 & 0xFFu); dst[1] = (uint8_t)(c0 >> 8);
            dst[2] = (uint8_t)(c1 & 0xFFu); dst[3] = (uint8_t)(c1 >> 8);
            dst[4] = (uint8_t)(bits & 0xFFu); dst[5] = (uint8_t)((bits >> 8) & 0xFFu);
            dst[6] = (uint8_t)((bits >> 16) & 0xFFu); dst[7] = (uint8_t)((bits >> 24) & 0xFFu);
        }
    }
}

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc < 2) { fprintf(stderr, "usage: harness <cmaa2.metallib>\n"); return 2; }
        t4_init();
        id<MTLDevice> dev = t4_dev();
        NSError *err = nil;
        id<MTLLibrary> lib = [dev newLibraryWithURL:[NSURL fileURLWithPath:@(argv[1])] error:&err];
        CHECK(lib != nil, "load cmaa2.metallib");
        if (!lib) return 1;

        MTLFunctionConstantValues *cv = [MTLFunctionConstantValues new];
        bool f0 = false, f1 = false;
        [cv setConstantValue:&f0 type:MTLDataTypeBool atIndex:0];
        [cv setConstantValue:&f1 type:MTLDataTypeBool atIndex:1];
        MTL4SpecializedFunctionDescriptor *sfd = [MTL4SpecializedFunctionDescriptor new];
        MTL4LibraryFunctionDescriptor *lfd = [MTL4LibraryFunctionDescriptor new];
        lfd.library = lib; lfd.name = @"cmaa2_mpp_aa";
        sfd.functionDescriptor = lfd;
        sfd.constantValues = cv;
        MTL4ComputePipelineDescriptor *cpd = [MTL4ComputePipelineDescriptor new];
        cpd.computeFunctionDescriptor = sfd;
        cpd.threadGroupSizeIsMultipleOfThreadExecutionWidth = YES;
        id<MTLComputePipelineState> ps_aa = [t4_comp() newComputePipelineStateWithDescriptor:cpd compilerTaskOptions:nil error:&err];
        CHECK(ps_aa != nil, "compile cmaa2_mpp_aa PSO");

        // --- Part 1: Single-pass MPP Post-AA quality, HUD preservation & FX_PAD ---
        const uint32_t TW = 224, TH = 152, CX = 16, CY = 12, CW = 192, CH = 128, PX = 2, PY = 2;
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:TW height:TH mipmapped:NO];
        td.storageMode = MTLStorageModeShared;
        td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        id<MTLTexture> src_tex = [dev newTextureWithDescriptor:td];
        id<MTLTexture> dst_tex = [dev newTextureWithDescriptor:td];

        uint8_t *src_px = (uint8_t *)calloc(TW * TH * 4u, 1);
        float *gt_rgb = (float *)calloc(CW * CH * 3u, sizeof(float));
        float *ali_rgb = (float *)calloc(CW * CH * 3u, sizeof(float));
        for (uint32_t y = 0; y < CH; y++) {
            for (uint32_t x = 0; x < CW; x++) {
                float c1[3]; eval_aa_scene((float)x + 0.5f, (float)y + 0.5f, c1);
                float c8[3] = {0, 0, 0};
                for (int sy = 0; sy < 8; sy++) {
                    for (int sx = 0; sx < 8; sx++) {
                        float cs[3]; eval_aa_scene((float)x + (sx + 0.5f) / 8.0f, (float)y + (sy + 0.5f) / 8.0f, cs);
                        c8[0] += cs[0]; c8[1] += cs[1]; c8[2] += cs[2];
                    }
                }
                c8[0] /= 64.0f; c8[1] /= 64.0f; c8[2] /= 64.0f;
                // Crisp 1px HUD stroke at top-left (x=10..42, y=10..11)
                if (x >= 10 && x < 42 && y == 10) {
                    c1[0] = c1[1] = c1[2] = 0.96f;
                    c8[0] = c8[1] = c8[2] = 0.96f;
                }
                for (int c = 0; c < 3; c++) {
                    ali_rgb[(y * CW + x) * 3u + c] = c1[c];
                    gt_rgb[(y * CW + x) * 3u + c] = c8[c];
                }
                size_t o = ((size_t)(CY + y) * TW + (CX + x)) * 4u;
                src_px[o + 0] = (uint8_t)lrintf(c1[0] * 255.0f);
                src_px[o + 1] = (uint8_t)lrintf(c1[1] * 255.0f);
                src_px[o + 2] = (uint8_t)lrintf(c1[2] * 255.0f);
                src_px[o + 3] = 255;
            }
        }
        [src_tex replaceRegion:MTLRegionMake2D(0, 0, TW, TH) mipmapLevel:0 withBytes:src_px bytesPerRow:TW * 4];

        id<MTLBuffer> wbuf = [dev newBufferWithBytes:k_postaa_mpp_weights_fp16 length:sizeof(k_postaa_mpp_weights_fp16) options:MTLResourceStorageModeShared];
        id<MTLBuffer> pbuf = [dev newBufferWithLength:64 options:MTLResourceStorageModeShared];
        AaMppParams *pp = (AaMppParams *)pbuf.contents;
        pp->origin[0] = CX; pp->origin[1] = CY; pp->size[0] = CW; pp->size[1] = CH; pp->pad[0] = PX; pp->pad[1] = PY;

        T4 *cb = t4_begin();
        id<MTL4ComputeCommandEncoder> ce = t4_compute(cb);
        t4_tex(cb, ce, T4_CS, src_tex, 0);
        t4_tex(cb, ce, T4_CS, dst_tex, 1);
        t4_buf(cb, ce, T4_CS, pbuf, 0, 0);
        t4_buf(cb, ce, T4_CS, wbuf, 0, 1);
        [ce setComputePipelineState:ps_aa];
        [ce dispatchThreadgroups:MTLSizeMake((CW + 7) / 8, (CH + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(32, 4, 1)];
        t4_end(cb, ce);
        CHECK(t4_wait(cb) == MTLCommandBufferStatusCompleted, "cmaa2_mpp_aa completed");

        uint8_t *dst_px = (uint8_t *)calloc(TW * TH * 4u, 1);
        [dst_tex getBytes:dst_px bytesPerRow:TW * 4 fromRegion:MTLRegionMake2D(0, 0, TW, TH) mipmapLevel:0];

        double mse_ali = 0.0, mse_mpp = 0.0, hud_shift = 0.0;
        int n_hud = 0;
        for (uint32_t y = 2; y < CH - 2; y++) {
            for (uint32_t x = 2; x < CW - 2; x++) {
                const uint8_t *dp = dst_px + ((size_t)y * TW + x) * 4u;
                float pr[3] = {dp[0] / 255.0f, dp[1] / 255.0f, dp[2] / 255.0f};
                if (x >= 12 && x < 40 && y == 10) {
                    hud_shift += fabs((double)dp[0] - (double)lrintf(ali_rgb[(y * CW + x) * 3u] * 255.0f));
                    n_hud++;
                } else {
                    for (int c = 0; c < 3; c++) {
                        double da = (double)ali_rgb[(y * CW + x) * 3u + c] - (double)gt_rgb[(y * CW + x) * 3u + c];
                        double dm = (double)pr[c] - (double)gt_rgb[(y * CW + x) * 3u + c];
                        mse_ali += da * da;
                        mse_mpp += dm * dm;
                    }
                }
            }
        }
        double aa_drop = 100.0 * (1.0 - mse_mpp / mse_ali);
        hud_shift /= (double)n_hud;
        int pad_ok = 1;
        for (uint32_t j = 0; j < PX; j++) {
            if (memcmp(dst_px + (64u * TW + (CW - 1u)) * 4u, dst_px + (64u * TW + (CW + j)) * 4u, 4u) != 0) pad_ok = 0;
        }
        for (uint32_t i = 0; i < PY; i++) {
            if (memcmp(dst_px + ((CH - 1u) * TW + 64u) * 4u, dst_px + ((CH + i) * TW + 64u) * 4u, 4u) != 0) pad_ok = 0;
        }
        if (memcmp(dst_px + ((CH - 1u) * TW + (CW - 1u)) * 4u, dst_px + ((CH + 1u) * TW + (CW + 1u)) * 4u, 4u) != 0) pad_ok = 0;

        printf("W50-4b PostAA MPP: ssaa_mse_drop=%.2f%% hud_shift=%.2f/255 pad_ok=%d\n", aa_drop, hud_shift, pad_ok);
        CHECK(aa_drop > 40.0, "cmaa2_mpp_aa reduces MSE vs 8x SSAA by > 40%");
        CHECK(hud_shift < 1.5, "cmaa2_mpp_aa preserves crisp 1px HUD stroke (< 1.5/255 shift)");
        CHECK(pad_ok == 1, "cmaa2_mpp_aa replicates FX_PAD edges and corner");

        // --- Part 2: Strict TexAne eligibility filter + BC1 decode + ANE restoration ---
        CHECK(tex_ane_eligible_desc(MTLTextureType2D, MTLPixelFormatBC1_RGBA_sRGB, 256, 256, 1, 1, 1, 0) == 1, "accept 256x256 BC1_sRGB");
        CHECK(tex_ane_eligible_desc(MTLTextureType2D, MTLPixelFormatBC3_RGBA_sRGB, 512, 512, 1, 1, 1, 0) == 1, "accept 512x512 BC3_sRGB");
        CHECK(tex_ane_eligible_desc(MTLTextureType2D, MTLPixelFormatBC1_RGBA, 256, 256, 1, 1, 1, 0) == 0, "reject linear BC1");
        CHECK(tex_ane_eligible_desc(MTLTextureType2D, MTLPixelFormatBC5_RGUnorm, 256, 256, 1, 1, 1, 0) == 0, "reject BC5 normal map");
        CHECK(tex_ane_eligible_desc(MTLTextureType2D, MTLPixelFormatBC3_RGBA_sRGB, 256, 256, 4, 1, 1, 0) == 0, "reject mipmapped 3D texture");
        CHECK(tex_ane_eligible_desc(MTLTextureType2D, MTLPixelFormatBC3_RGBA_sRGB, 256, 256, 1, 1, 1, 1) == 0, "reject gpu_written render target");
        CHECK(tex_ane_eligible_desc(MTLTextureType2D, MTLPixelFormatBC3_RGBA_sRGB, 2048, 2048, 1, 1, 1, 0) == 0, "reject > 1024 texture");
        CHECK(tex_ane_eligible_desc(MTLTextureType3D, MTLPixelFormatBC3_RGBA_sRGB, 256, 256, 1, 1, 1, 0) == 0, "reject 3D texture");

        const uint32_t SW = 256, SH = 256;
        uint8_t *clean = (uint8_t *)malloc(SW * SH * 4u);
        uint8_t *bc1   = (uint8_t *)malloc((SW >> 2) * (SH >> 2) * 8u);
        uint8_t *dec   = (uint8_t *)malloc(SW * SH * 4u);
        uint8_t *rest  = (uint8_t *)malloc(SW * SH * 4u);
        for (uint32_t y = 0; y < SH; y++) {
            for (uint32_t x = 0; x < SW; x++) {
                float u = (float)x / (float)SW, v = (float)y / (float)SH;
                float r = 0.86f - 0.16f * u, g = 0.72f - 0.12f * v, b = 0.58f - 0.10f * u;
                // Layered cel-shaded character hair/collar/ribbons with crisp 2px dark outlines (authentic 3-color BC1 stress)
                const float shapes[6][7] = {
                    {0.30f, 0.32f, 0.20f, 0.22f, 0.22f, 0.44f, 0.84f},
                    {0.66f, 0.36f, 0.18f, 0.20f, 0.92f, 0.30f, 0.24f},
                    {0.48f, 0.58f, 0.24f, 0.16f, 0.24f, 0.80f, 0.42f},
                    {0.26f, 0.74f, 0.16f, 0.14f, 0.90f, 0.78f, 0.22f},
                    {0.72f, 0.72f, 0.17f, 0.16f, 0.78f, 0.26f, 0.82f},
                    {0.50f, 0.42f, 0.12f, 0.12f, 0.94f, 0.86f, 0.76f},
                };
                for (int s = 0; s < 6; s++) {
                    float d = hypotf((u - shapes[s][0]) / shapes[s][2], (v - shapes[s][1]) / shapes[s][3]);
                    float w_out = 2.2f / (float)SW / fminf(shapes[s][2], shapes[s][3]);
                    if (d < 1.0f) { r = shapes[s][4]; g = shapes[s][5]; b = shapes[s][6]; }
                    else if (d < 1.0f + w_out) { r = 0.06f; g = 0.06f; b = 0.06f; }
                }
                size_t o = ((size_t)y * SW + x) * 4u;
                clean[o + 0] = (uint8_t)lrintf(fminf(fmaxf(r, 0.0f), 1.0f) * 255.0f);
                clean[o + 1] = (uint8_t)lrintf(fminf(fmaxf(g, 0.0f), 1.0f) * 255.0f);
                clean[o + 2] = (uint8_t)lrintf(fminf(fmaxf(b, 0.0f), 1.0f) * 255.0f);
                clean[o + 3] = (uint8_t)((x + y) & 255u);
            }
        }
        encode_bc1_fast(clean, SW, SH, bc1);
        tex_ane_decode_bc(1, bc1, SW, SH, dec);
        // Copy synthetic alpha channel for alpha-preservation check
        for (size_t i = 0; i < (size_t)SW * SH; i++) dec[i * 4u + 3u] = clean[i * 4u + 3u];

        nvn_ane_model_t *tm = nvn_ane_load_mlmodelc("tex_restore_test", TEX_ANE_PKG_HASH, k_tex_ane_files, TEX_ANE_PKG_FILE_COUNT);
        CHECK(tm != NULL, "nvn_ane_load_mlmodelc TexAneRestoreNet");
        int ok_t = tex_ane_restore_rgba(tm, dec, SW, SH, rest);
        double t0 = now_ms();
        for (int r = 0; r < 5; r++) ok_t = tex_ane_restore_rgba(tm, dec, SW, SH, rest);
        double tile_ms = (now_ms() - t0) / 5.0;
        CHECK(ok_t == 1, "tex_ane_restore_rgba ANE eval");
        nvn_ane_free(tm);

        double sq_dxt = 0.0, sq_res = 0.0;
        int max_a_err = 0;
        for (size_t i = 0; i < (size_t)SW * SH; i++) {
            for (int c = 0; c < 3; c++) {
                double dd = ((double)dec[i * 4u + c] - (double)clean[i * 4u + c]) / 255.0;
                double dr = ((double)rest[i * 4u + c] - (double)clean[i * 4u + c]) / 255.0;
                sq_dxt += dd * dd;
                sq_res += dr * dr;
            }
            int ae = abs((int)rest[i * 4u + 3u] - (int)dec[i * 4u + 3u]);
            if (ae > max_a_err) max_a_err = ae;
        }
        double psnr_dxt = 10.0 * log10(1.0 / (sq_dxt / (double)(SW * SH * 3u)));
        double psnr_res = 10.0 * log10(1.0 / (sq_res / (double)(SW * SH * 3u)));
        double gain_db = psnr_res - psnr_dxt;
        printf("W50-4a TexAne: dxt=%.2f dB restored=%.2f dB gain=%+.2f dB tile=%.3fms alpha_err=%d\n",
               psnr_dxt, psnr_res, gain_db, tile_ms, max_a_err);
        CHECK(gain_db > 1.5, "TexAneRestoreNet ANE improves BC1 portrait PSNR by > 1.5 dB");
        CHECK(max_a_err == 0, "TexAneRestoreNet preserves exact alpha channel");

        free(src_px); free(gt_rgb); free(ali_rgb); free(dst_px);
        free(clean); free(bc1); free(dec); free(rest);
        printf("W50-4 checks: %d passed, %d failed\n", g_checks - g_failed, g_failed);
        return g_failed ? 1 : 0;
    }
}
"""


class TestW50PostAaTexAne(unittest.TestCase):
    def test_pure_lf_and_static_contracts(self) -> None:
        owned = [
            MSL_DIR / "cmaa2.metal",
            NVN_DIR / "nvn_tex_ane.inc",
            NVN_DIR / "nvn_postaa_tex_pkg.h",
            TOOLS_DIR / "build_postaa_tex_coreai.py",
            NVN_DIR / "nvn_mtl.m",
            Path(__file__).resolve(),
        ]
        for p in owned:
            self.assertTrue(p.exists(), f"missing {p}")
            self.assertNotIn(b"\r", p.read_bytes(), f"CR found in {p}")

        msl = (MSL_DIR / "cmaa2.metal").read_text(encoding="utf-8")
        self.assertIn("kernel void cmaa2_mpp_aa(", msl)
        self.assertIn("threadgroup half h1_tg[16 * 16 * 16];", msl)
        self.assertNotIn("pow(", msl.split("kernel void cmaa2_mpp_aa(", 1)[1])

        pkg = (NVN_DIR / "nvn_postaa_tex_pkg.h").read_text(encoding="utf-8")
        self.assertIn("#define POSTAA_MPP_WEIGHT_HALFS 3251u", pkg)
        self.assertIn("TEX_ANE_PKG_HASH", pkg)

        mtl = (NVN_DIR / "nvn_mtl.m").read_text(encoding="utf-8")
        self.assertIn("DM_POST_AA_MPP", mtl)
        self.assertIn('#include "nvn_tex_ane.inc"', mtl)
        self.assertIn("tex_ane_maybe_enqueue", mtl)
        self.assertIn("tex_ane_drain_ready", mtl)

    @unittest.skipUnless(sys.platform == "darwin", "Metal 4.1 + CoreML ANE test runs on macOS")
    def test_postaa_mpp_and_tex_ane_hardware(self) -> None:
        with tempfile.TemporaryDirectory(prefix="w50_postaa_tex_") as td:
            tdir = Path(td)
            air = tdir / "cmaa2.air"
            mlib = tdir / "cmaa2.metallib"
            src = tdir / "harness.m"
            exe = tdir / "harness"
            src.write_text(POSTAA_TEX_HARNESS_M, encoding="utf-8")
            subprocess.run(
                ["xcrun", "-sdk", "macosx", "metal", "-std=metal4.1", "-c", str(MSL_DIR / "cmaa2.metal"), "-o", str(air)],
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
                self.fail(f"PostAA/TexANE harness failed:\nSTDOUT:\n{res.stdout}\nSTDERR:\n{res.stderr}")
            self.assertIn("W50-4b PostAA MPP:", res.stdout)
            self.assertIn("W50-4a TexAne:", res.stdout)


if __name__ == "__main__":
    unittest.main()
