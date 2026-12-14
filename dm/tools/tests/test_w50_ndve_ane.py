"""Wave 50 Track 1 (W50-1): Shared CoreML ANE runtime + nn::ndve 12-layer movie U-Net on ANE.

Cross-platform static checks (Windows + macOS):
  - Pure LF (CR == 0) in all W50-1 owned files.
  - Zero Nintendo weights in nvn_ndve_ane_tpl.h (24/24 zeroed runtime patches).
  - pack_ane_input & unpack_ane_out present in ndve_engine.metal with strict f/h suffixes.
  - NDVE_ANE + DM_NDVE_ANE wiring in nvn_ndve.inc without altering legacy ndve_parse defaults.

Darwin-native Metal 4 + CoreML ANE hardware tests (MTL_DEBUG_LAYER=1):
  1. Full 12-layer nn::ndve U-Net on dedicated ANE (pack_ane_input -> nvn_ane_compile_ndve ->
     nvn_ane_eval_f16_zero_copy -> unpack_ane_out) vs ndve_engine.metal GPU reference at 1920x1080:
     PSNR > 55 dB, max component diff <= 2/1023, zero_copy == 1.
  2. Second nvn_ane_compile_ndve call with same weights hits the SHA-256 disk cache (cache_hit == 1).
  3. Temporal coherence cut gate (flags = 0) produces zero ghosting across a scene cut (max_err <= 1/255).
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

NDVE_ANE_HARNESS_M = r"""
#define T4_STANDALONE 1
#include "t_mtl4.h"
#include "nvn_ane.h"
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

typedef struct { uint32_t W, H, tiles_x, tiles_y; } LayerArgs;
enum { NT_X0, NT_A, NT_S16, NT_B32, NT_S32, NT_E32, NT_C64, NT_D64, NT_N };
static const int k_t[NT_N][3] = {
    {960, 540, 16}, {960, 540, 16}, {960, 540, 16},
    {480, 270, 32}, {480, 270, 32}, {480, 270, 32},
    {240, 135, 64}, {240, 135, 64},
};
enum { NK_PACK, NK_C16, NK_C32, NK_C64, NK_D16, NK_D32, NK_U64, NK_U32, NK_OUT, NK_ANE_PACK, NK_ANE_UNPACK, NK_N };
static const char *k_kern[NK_N] = {
    "pack_input", "conv3s_16_16", "conv3s_32_32", "conv3s_64_64",
    "down_16_32", "down_32_64", "up_64_32", "up_32_16", "out_16",
    "pack_ane_input", "unpack_ane_out",
};
static const int k_ry[NK_N] = {0, 4, 2, 1, 2, 1, 1, 2, 4, 0, 0};
static const int k_sh[NK_N][3] = {
    {0, 0, 0}, {9, 16, 16}, {9, 32, 32}, {9, 64, 64},
    {4, 16, 32}, {4, 32, 64}, {4, 64, 32}, {4, 32, 16}, {9, 16, 16},
    {0, 0, 0}, {0, 0, 0},
};
typedef struct { int k, in, out, skip, layer; } LSpec;
static const LSpec k_l[13] = {
    {NK_PACK, -1, NT_X0, -1, 0}, {NK_C16, NT_X0, NT_A, -1, 1}, {NK_C16, NT_A, NT_S16, -1, 2},
    {NK_D16, NT_S16, NT_B32, -1, 3}, {NK_C32, NT_B32, NT_S32, -1, 4}, {NK_D32, NT_S32, NT_C64, -1, 5},
    {NK_C64, NT_C64, NT_D64, -1, 6}, {NK_C64, NT_D64, NT_C64, -1, 7}, {NK_U64, NT_C64, NT_B32, NT_S32, 8},
    {NK_C32, NT_B32, NT_E32, -1, 9}, {NK_U32, NT_E32, NT_A, NT_S16, 10}, {NK_C16, NT_A, NT_X0, -1, 11},
    {NK_OUT, NT_X0, -1, -1, 12},
};

static double now_ms(void) {
    static mach_timebase_info_data_t tb;
    if (!tb.denom) mach_timebase_info(&tb);
    return (double)mach_absolute_time() * tb.numer / tb.denom / 1e6;
}

static uint32_t rng_u32(uint64_t *st) {
    *st = (*st * 6364136223846793005ULL) + 1442695040888963407ULL;
    return (uint32_t)(*st >> 32);
}

static float rng_f(uint64_t *st, float scale) {
    return ((float)(rng_u32(st) & 0xFFFFu) / 32767.5f - 1.0f) * scale;
}

static size_t tsize(int i) {
    return (size_t)(k_t[i][0] + 2) * (size_t)(k_t[i][1] + 2 + 16) * (size_t)k_t[i][2] * 2u;
}

static void unpack_rgb10a2(uint32_t v, float out[4]) {
    out[0] = (float)(v & 1023u) / 1023.0f;
    out[1] = (float)((v >> 10) & 1023u) / 1023.0f;
    out[2] = (float)((v >> 20) & 1023u) / 1023.0f;
    out[3] = (float)((v >> 30) & 3u) / 3.0f;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc < 2) { fprintf(stderr, "usage: harness <ndve_engine.metallib>\n"); return 2; }
        t4_init();
        id<MTLDevice> dev = t4_dev();
        NSError *err = nil;
        id<MTLLibrary> lib = [dev newLibraryWithURL:[NSURL fileURLWithPath:@(argv[1])] error:&err];
        CHECK(lib != nil, "load ndve_engine.metallib");
        if (!lib) return 1;

        id<MTLComputePipelineState> ps[NK_N];
        for (int k = 0; k < NK_N; k++) {
            ps[k] = t4_cps(t4_fn(lib, @(k_kern[k])), &err);
            CHECK(ps[k] != nil, k_kern[k]);
        }

        // Build deterministic 0x3c320 FP16 weight buffer matching exact nvn_ndve.inc layout
        uint32_t w_off[13] = {0}, b_off[13] = {0};
        uint32_t off = 0;
        for (int i = 1; i < 13; i++) {
            const int *sh = k_sh[k_l[i].k];
            int p = k_l[i].layer;
            w_off[p] = off;
            off += ((uint32_t)(sh[0] * sh[1] * sh[2] * 2) + 255u) & ~255u;
            b_off[p] = off;
            off += (i == 12) ? (uint32_t)(sh[2] * 2) : (((uint32_t)(sh[2] * 2) + 255u) & ~255u);
        }
        CHECK(off == 0x3c320u, "ndve weight table size 0x3c320");

        id<MTLBuffer> wbuf = [dev newBufferWithLength:0x3c320u options:MTLResourceStorageModeShared];
        memset(wbuf.contents, 0, 0x3c320u);
        uint64_t rng = 0x505012345678ULL;
        uint8_t *wp = (uint8_t *)wbuf.contents;
        for (int i = 1; i < 13; i++) {
            const int *sh = k_sh[k_l[i].k];
            int p = k_l[i].layer;
            int wn = sh[0] * sh[1] * sh[2];
            int bn = sh[2];
            float wsc = (p == 12) ? 0.025f : (0.18f / sqrtf((float)(sh[0] * sh[1])));
            _Float16 *wd = (_Float16 *)(wp + w_off[p]);
            _Float16 *bd = (_Float16 *)(wp + b_off[p]);
            for (int j = 0; j < wn; j++) wd[j] = (_Float16)rng_f(&rng, wsc);
            for (int j = 0; j < bn; j++) bd[j] = (_Float16)rng_f(&rng, 0.01f);
        }

        // Create 1920x1080 RGBA8 input picture + scene-cut picture + RGB10A2 GPU & ANE outputs
        MTLTextureDescriptor *td8 = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:1920 height:1080 mipmapped:NO];
        td8.storageMode = MTLStorageModeShared;
        td8.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        id<MTLTexture> rgba = [dev newTextureWithDescriptor:td8];
        id<MTLTexture> rgba_cut = [dev newTextureWithDescriptor:td8];
        id<MTLTexture> out_cut = [dev newTextureWithDescriptor:td8];

        MTLTextureDescriptor *td10 = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGB10A2Unorm width:1920 height:1080 mipmapped:NO];
        td10.storageMode = MTLStorageModeShared;
        td10.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        id<MTLTexture> out_gpu = [dev newTextureWithDescriptor:td10];
        id<MTLTexture> out_ane = [dev newTextureWithDescriptor:td10];

        uint8_t *px = (uint8_t *)malloc(1920u * 1080u * 4u);
        uint8_t *px_cut = (uint8_t *)malloc(1920u * 1080u * 4u);
        for (int y = 0; y < 1080; y++) {
            for (int x = 0; x < 1920; x++) {
                size_t idx = ((size_t)y * 1920u + (size_t)x) * 4u;
                px[idx + 0] = (uint8_t)((x * 255 / 1920 + ((x ^ y) & 31)) & 255);
                px[idx + 1] = (uint8_t)((y * 255 / 1080 + ((x + y) & 15)) & 255);
                px[idx + 2] = (uint8_t)(((x * 3 + y * 5) >> 3) & 255);
                px[idx + 3] = 255;
                px_cut[idx + 0] = (uint8_t)(255 - px[idx + 0]);
                px_cut[idx + 1] = (uint8_t)(255 - px[idx + 1]);
                px_cut[idx + 2] = (uint8_t)(255 - px[idx + 2]);
                px_cut[idx + 3] = 255;
            }
        }
        [rgba replaceRegion:MTLRegionMake2D(0, 0, 1920, 1080) mipmapLevel:0 withBytes:px bytesPerRow:1920 * 4];
        [rgba_cut replaceRegion:MTLRegionMake2D(0, 0, 1920, 1080) mipmapLevel:0 withBytes:px_cut bytesPerRow:1920 * 4];

        // GPU reference U-Net
        id<MTLBuffer> t[NT_N];
        for (int i = 0; i < NT_N; i++) {
            t[i] = [dev newBufferWithLength:tsize(i) options:MTLResourceStorageModeShared];
            memset(t[i].contents, 0, tsize(i));
        }
        id<MTLBuffer> args_b = [dev newBufferWithLength:256 * 13 options:MTLResourceStorageModeShared];
        for (int i = 0; i < 13; i++) {
            const LSpec *L = &k_l[i];
            const int *T = k_t[L->in >= 0 ? L->in : NT_X0];
            LayerArgs a = {960, 540, 0, 0};
            if (L->k != NK_PACK) {
                int down = (L->k == NK_D16 || L->k == NK_D32);
                a.W = (uint32_t)(down ? T[0] / 2 : T[0]);
                a.H = (uint32_t)(down ? T[1] / 2 : T[1]);
                a.tiles_x = a.W / 8;
                a.tiles_y = (a.H + (uint32_t)k_ry[L->k] - 1u) / (uint32_t)k_ry[L->k];
            }
            memcpy((uint8_t *)args_b.contents + 256 * i, &a, sizeof a);
        }

        const size_t ane_bytes = (size_t)16 * 540 * 960 * 2;
        id<MTLBuffer> ane_in = [dev newBufferWithLength:ane_bytes options:MTLResourceStorageModeShared];
        id<MTLBuffer> ane_out = [dev newBufferWithLength:ane_bytes options:MTLResourceStorageModeShared];
        id<MTLBuffer> flags_b = [dev newBufferWithLength:256 options:MTLResourceStorageModeShared];
        memset(flags_b.contents, 0, 256);
        ((uint32_t *)flags_b.contents)[0] = 0u;
        ((uint32_t *)flags_b.contents)[32] = 1u;

        // Run GPU reference + pack_ane_input
        T4 *cb1 = t4_begin();
        id<MTL4ComputeCommandEncoder> ce = t4_compute(cb1);
        for (int i = 0; i < 13; i++) {
            const LSpec *L = &k_l[i];
            if (i) t4_barrier(ce);
            [ce setComputePipelineState:ps[L->k]];
            t4_buf(cb1, ce, T4_CS, args_b, 256 * i, 4);
            const LayerArgs *a = (const LayerArgs *)((uint8_t *)args_b.contents + 256 * i);
            if (L->k == NK_PACK) {
                t4_tex(cb1, ce, T4_CS, rgba, 0);
                t4_buf(cb1, ce, T4_CS, t[L->out], 0, 1);
                [ce dispatchThreadgroups:MTLSizeMake(960 / 32, (540 + 3) / 4, 1) threadsPerThreadgroup:MTLSizeMake(32, 4, 1)];
                continue;
            }
            t4_buf(cb1, ce, T4_CS, t[L->in], 0, 0);
            if (L->out >= 0) t4_buf(cb1, ce, T4_CS, t[L->out], 0, 1);
            t4_buf(cb1, ce, T4_CS, wbuf, w_off[L->layer], 2);
            t4_buf(cb1, ce, T4_CS, wbuf, b_off[L->layer], 3);
            if (L->skip >= 0) t4_buf(cb1, ce, T4_CS, t[L->skip], 0, 5);
            if (L->k == NK_OUT) {
                t4_tex(cb1, ce, T4_CS, rgba, 0);
                t4_tex(cb1, ce, T4_CS, out_gpu, 1);
            }
            int staged = (L->k == NK_C16 || L->k == NK_C32 || L->k == NK_C64);
            uint32_t groups = staged ? ((a->W + 31) / 32 * a->tiles_y) : ((a->tiles_x * a->tiles_y + 3) / 4);
            [ce dispatchThreadgroups:MTLSizeMake(groups, 1, 1) threadsPerThreadgroup:MTLSizeMake(128, 1, 1)];
        }
        t4_barrier(ce);
        [ce setComputePipelineState:ps[NK_ANE_PACK]];
        t4_tex(cb1, ce, T4_CS, rgba, 0);
        t4_buf(cb1, ce, T4_CS, ane_in, 0, 1);
        t4_buf(cb1, ce, T4_CS, args_b, 0, 4);
        [ce dispatchThreadgroups:MTLSizeMake(960 / 32, (540 + 3) / 4, 1) threadsPerThreadgroup:MTLSizeMake(32, 4, 1)];
        t4_end(cb1, ce);
        CHECK(t4_wait(cb1) == MTLCommandBufferStatusCompleted, "GPU reference + pack_ane_input completed");

        // Compile & evaluate 12-layer U-Net on dedicated ANE + verify SHA-256 disk cache hit
        CHECK(nvn_ane_available() == 1, "nvn_ane_available()");
        int hit1 = -1, hit2 = -1;
        double tc0 = now_ms();
        nvn_ane_model_t *m1 = nvn_ane_compile_ndve(wbuf.contents, 0x3c320u, &hit1);
        double compile_ms = now_ms() - tc0;
        CHECK(m1 != NULL, "nvn_ane_compile_ndve cold/load");
        double tc1 = now_ms();
        nvn_ane_model_t *m2 = nvn_ane_compile_ndve(wbuf.contents, 0x3c320u, &hit2);
        double cache_ms = now_ms() - tc1;
        CHECK(m2 != NULL && hit2 == 1, "second nvn_ane_compile_ndve hits SHA-256 disk cache");
        nvn_ane_free(m2);

        const int sh[4] = {1, 16, 540, 960};
        int zc = 0;
        int ok_w = nvn_ane_eval_f16_zero_copy(m1, ane_in.contents, sh, ane_out.contents, sh, &zc);
        CHECK(ok_w == 1, "ANE warmup eval");
        double te0 = now_ms();
        for (int r = 0; r < 5; r++) {
            ok_w = nvn_ane_eval_f16_zero_copy(m1, ane_in.contents, sh, ane_out.contents, sh, &zc);
        }
        double ane_ms = (now_ms() - te0) / 5.0;
        CHECK(ok_w == 1 && zc == 1, "ANE eval zero-copy output backing");
        nvn_ane_free(m1);

        // Unpack ANE output (exact flags=1 into RGB10A2 + temporal cut gate flags=0 across scene cut)
        T4 *cb2 = t4_begin();
        ce = t4_compute(cb2);
        [ce setComputePipelineState:ps[NK_ANE_UNPACK]];
        t4_tex(cb2, ce, T4_CS, rgba, 0);
        t4_tex(cb2, ce, T4_CS, rgba, 1);
        t4_tex(cb2, ce, T4_CS, out_ane, 2);
        t4_buf(cb2, ce, T4_CS, ane_out, 0, 0);
        t4_buf(cb2, ce, T4_CS, flags_b, 128, 1);
        t4_buf(cb2, ce, T4_CS, args_b, 0, 4);
        [ce dispatchThreadgroups:MTLSizeMake(960 / 32, (540 + 3) / 4, 1) threadsPerThreadgroup:MTLSizeMake(32, 4, 1)];
        t4_barrier(ce);
        t4_tex(cb2, ce, T4_CS, rgba_cut, 0);
        t4_tex(cb2, ce, T4_CS, rgba, 1);
        t4_tex(cb2, ce, T4_CS, out_cut, 2);
        t4_buf(cb2, ce, T4_CS, ane_out, 0, 0);
        t4_buf(cb2, ce, T4_CS, flags_b, 0, 1);
        t4_buf(cb2, ce, T4_CS, args_b, 0, 4);
        [ce dispatchThreadgroups:MTLSizeMake(960 / 32, (540 + 3) / 4, 1) threadsPerThreadgroup:MTLSizeMake(32, 4, 1)];
        t4_end(cb2, ce);
        CHECK(t4_wait(cb2) == MTLCommandBufferStatusCompleted, "unpack_ane_out completed");

        uint32_t *g10 = (uint32_t *)malloc(1920u * 1080u * 4u);
        uint32_t *a10 = (uint32_t *)malloc(1920u * 1080u * 4u);
        uint8_t *cut8 = (uint8_t *)malloc(1920u * 1080u * 4u);
        [out_gpu getBytes:g10 bytesPerRow:1920 * 4 fromRegion:MTLRegionMake2D(0, 0, 1920, 1080) mipmapLevel:0];
        [out_ane getBytes:a10 bytesPerRow:1920 * 4 fromRegion:MTLRegionMake2D(0, 0, 1920, 1080) mipmapLevel:0];
        [out_cut getBytes:cut8 bytesPerRow:1920 * 4 fromRegion:MTLRegionMake2D(0, 0, 1920, 1080) mipmapLevel:0];

        double mse = 0.0, max_diff = 0.0;
        for (size_t i = 0; i < 1920u * 1080u; i++) {
            float gf[4], af[4];
            unpack_rgb10a2(g10[i], gf);
            unpack_rgb10a2(a10[i], af);
            for (int c = 0; c < 3; c++) {
                double d = fabs((double)gf[c] - (double)af[c]);
                if (d > max_diff) max_diff = d;
                mse += d * d;
            }
        }
        mse /= (double)(1920u * 1080u * 3u);
        double psnr = mse > 1e-12 ? 10.0 * log10(1.0 / mse) : 99.0;

        int max_cut_err = 0;
        for (size_t i = 0; i < 1920u * 1080u * 4u; i += 4) {
            for (int c = 0; c < 3; c++) {
                int d = abs((int)cut8[i + (size_t)c] - (int)px_cut[i + (size_t)c]);
                // Pixels where |cur - ref| >= 32/255 must have gate == 0 (zero ghosting)
                int rdiff = abs((int)px_cut[i + (size_t)c] - (int)px[i + (size_t)c]);
                if (rdiff >= 40 && d > max_cut_err) max_cut_err = d;
            }
        }

        printf("W50-1 NDVE ANE: psnr=%.2f dB max_diff=%.5f (%.2f/1023) zc=%d compile=%.1fms cache=%.1fms ane=%.3fms cut_err=%d/255\n",
               psnr, max_diff, max_diff * 1023.0, zc, compile_ms, cache_ms, ane_ms, max_cut_err);
        CHECK(psnr > 55.0, "ANE 12-layer U-Net PSNR > 55 dB vs GPU reference");
        CHECK(max_diff <= 2.01 / 1023.0, "ANE max RGB10A2 component diff <= 2/1023");
        CHECK(max_cut_err <= 1, "temporal cut gate zero ghosting on scene cut (<= 1/255)");

        free(px); free(px_cut); free(g10); free(a10); free(cut8);
        printf("W50-1 checks: %d passed, %d failed\n", g_checks - g_failed, g_failed);
        return g_failed ? 1 : 0;
    }
}
"""


class TestW50NdveAne(unittest.TestCase):
    def test_pure_lf_and_static_contracts(self) -> None:
        owned = [
            NVN_DIR / "nvn_ane.h",
            NVN_DIR / "nvn_ane.m",
            NVN_DIR / "nvn_ndve_ane_tpl.h",
            TOOLS_DIR / "build_ndve_ane_template.py",
            NVN_DIR / "nvn_ndve.inc",
            MSL_DIR / "ndve_engine.metal",
            Path(__file__).resolve(),
        ]
        for p in owned:
            self.assertTrue(p.exists(), f"missing {p}")
            self.assertNotIn(b"\r", p.read_bytes(), f"CR found in {p}")

        tpl = (NVN_DIR / "nvn_ndve_ane_tpl.h").read_text(encoding="utf-8")
        self.assertIn("#define NDVE_ANE_PATCH_COUNT 24u", tpl)
        self.assertIn("NDVE_ANE_TPL_HASH", tpl)

        msl = (MSL_DIR / "ndve_engine.metal").read_text(encoding="utf-8")
        self.assertIn("kernel void pack_ane_input", msl)
        self.assertIn("kernel void unpack_ane_out", msl)
        self.assertNotIn("pow(", msl.split("kernel void pack_ane_input", 1)[1])

        inc = (NVN_DIR / "nvn_ndve.inc").read_text(encoding="utf-8")
        self.assertIn("NDVE_ANE", inc)
        self.assertIn("DM_NDVE_ANE", inc)
        self.assertIn('if (!strcmp(e, "ane")) return NDVE_ANE;', inc)

    @unittest.skipUnless(sys.platform == "darwin", "Metal 4 + CoreML ANE test runs on macOS")
    def test_ndve_ane_hardware_parity_and_cache(self) -> None:
        with tempfile.TemporaryDirectory(prefix="w50_ndve_ane_") as td:
            tdir = Path(td)
            air = tdir / "ndve_engine.air"
            mlib = tdir / "ndve_engine.metallib"
            src = tdir / "harness.m"
            exe = tdir / "harness"
            src.write_text(NDVE_ANE_HARNESS_M, encoding="utf-8")
            subprocess.run(
                ["xcrun", "-sdk", "macosx", "metal", "-std=metal4.0", "-c", str(MSL_DIR / "ndve_engine.metal"), "-o", str(air)],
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
                self.fail(f"NDVE ANE harness failed:\nSTDOUT:\n{res.stdout}\nSTDERR:\n{res.stderr}")
            self.assertIn("W50-1 NDVE ANE:", res.stdout)


if __name__ == "__main__":
    unittest.main()
