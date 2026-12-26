"""Wave 48 Track 1 (W48-1): 100% Native NDSR Coverage, Structural Auto-Detect,
Dead PSO Skip, Fused Compute Pre/Post, Temporal Scaler, and Neural Auto HDR Hook.

Cross-platform static & invariant checks (runs everywhere including Windows PC):
  - Pure LF line endings (CR == 0) across all 6 owned files.
  - Zero unsuffixed floating-point literals and zero pow() calls in copy.metal.
  - Only DM_NVN_UP_AUTO and DM_NVN_UP_TEMPORAL added as new DM_* switches.
  - UP_COLOR_LIN_TO_SRGB, UP_COLOR_ROOT_TO_SRGB, float-to-float UP_COLOR_SAME HDR,
    structural HMMA auto-detect, deferred dispatch_pso(cs) skip, fused compute
    pre/post/single kernels, default metalfx + up_mfx_trim + DM_NVN_UP_TEMPORAL,
    and clean zero-overlap W48-2 Neural Auto HDR hook contracts.

Darwin-native Metal 4 GPU verification (runs on Apple Silicon under MTL_DEBUG_LAYER=1):
  1. Standalone copy.metal compute kernel accuracy + 1080p GPU timing benchmark:
     - copy_ndsr_pre (flags 0, 1 square w/ sign, 2 srgb_to_linear, FX_PAD edge clamp)
     - copy_ndsr_post (flags 0, 2 srgb_to_linear, 4 linear_to_srgb, non-RenderTarget dst)
     - copy_ndsr_single (bilinear + RCAS across all flag combos, non-RenderTarget dst)
     - 960x540 -> 1920x1080 GPU timing benchmark: old 2-RP + 12-blit pad + mfx_order
       vs fused copy_ndsr_pre + MetalFX + copy_ndsr_post.
  2. Integrated nvn_mtl.m Metal 4 harness:
     - Dead NDSR compute PSO skip in dispatch() (cs->fn == nil intercepted cleanly).
     - Structural auto-detect + fg_capture_ndsr on unmapped NDSR shader key.
     - Opt-in DM_NVN_UP_TEMPORAL=1: temporal scaler with Depth32F + RG16F velocity,
       seamless spatial fallback when absent, and up_mfx_trim retiring both caches.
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
TEX_DIR = REPO_ROOT / "dm" / "gfx" / "tex"
MSL_DIR = REPO_ROOT / "dm" / "gfx" / "msl"
GFX_TESTS_DIR = REPO_ROOT / "dm" / "gfx" / "tests"
HOST_DIR = REPO_ROOT / "dm" / "host"
ZSTD_DIR = REPO_ROOT / "dm" / "third_party" / "zstd"

NVN_MTL_M = NVN_DIR / "nvn_mtl.m"
FRAMEGEN_INC = NVN_DIR / "nvn_framegen.inc"
REPEAT_INC = NVN_DIR / "nvn_present_repeat.inc"
QUEUE_INC = NVN_DIR / "nvn_queue.inc"
DIRTY_C = NVN_DIR / "nvn_dirty.c"
MSL_IMAGE_H = NVN_DIR / "msl_image.h"
ROMFS_IMAGE_H = HOST_DIR / "romfs_image.h"
COPY_METAL = MSL_DIR / "copy.metal"
T_UPSCALER_M = GFX_TESTS_DIR / "t_upscaler_mfx.m"
THIS_TEST = Path(__file__).resolve()
OWNED_FILES = (
    COPY_METAL,
    MSL_IMAGE_H,
    DIRTY_C,
    FRAMEGEN_INC,
    NVN_MTL_M,
    REPEAT_INC,
    QUEUE_INC,
    T_UPSCALER_M,
    ROMFS_IMAGE_H,
    THIS_TEST,
)


def _strip_c_comments(text: str) -> str:
    out, i, n = [], 0, len(text)
    while i < n:
        c = text[i]
        if c == "/" and i + 1 < n and text[i + 1] == "/":
            j = text.find("\n", i)
            i = n if j < 0 else j
        elif c == "/" and i + 1 < n and text[i + 1] == "*":
            j = text.find("*/", i + 2)
            i = n if j < 0 else j + 2
            out.append("\n" * text[i:j].count("\n"))
        else:
            out.append(c)
            i += 1
    return "".join(out)


COPY_GPU_HARNESS_M = r"""
#define T4_STANDALONE 1
#include "t_mtl4.h"
#import <MetalFX/MetalFX.h>
#include <math.h>
#include <stdint.h>
#include <string.h>

static int g_checks = 0, g_failed = 0;
#define CHECK(cond, label) do { \
    g_checks++; \
    if (!(cond)) { \
        g_failed++; \
        fprintf(stderr, "FAIL: %s (line %d)\n", (label), __LINE__); \
    } \
} while (0)

typedef struct { uint32_t src_off[2], content[2], dst_size[2], flags, pad; } NdsrPre;
typedef struct { uint32_t dst_off[2], size[2], flags, pad; } NdsrPost;
typedef struct { float src_step[4], clamp_uv[4], inv_src[2], sharpness; uint32_t flags, dst_off[2], dst_size[2]; } NdsrSingle;

static double srgb_to_lin_ref(double x) {
    if (x < 0.0) x = 0.0;
    return (x <= 0.04045) ? (x / 12.92) : pow((x + 0.055) / 1.055, 2.4);
}
static double lin_to_srgb_ref(double x) {
    if (x < 0.0) x = 0.0;
    return (x <= 0.0031308) ? (x * 12.92) : (1.055 * pow(x, 1.0 / 2.4) - 0.055);
}

static id<MTLTexture> make_tex(MTLPixelFormat pf, NSUInteger w, NSUInteger h, MTLTextureUsage usage, MTLStorageMode sm) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:pf width:w height:h mipmapped:NO];
    d.storageMode = sm;
    d.usage = usage;
    return [t4_dev() newTextureWithDescriptor:d];
}

static void upload_f16(id<MTLTexture> t, const __fp16 *px) {
    NSUInteger w = t.width, h = t.height;
    id<MTLBuffer> b = [t4_dev() newBufferWithBytes:px length:w * h * 8 options:MTLResourceStorageModeShared];
    T4 *cb = t4_begin();
    id<MTL4ComputeCommandEncoder> ce = t4_copy(cb);
    t4_use(cb, b); t4_use(cb, t);
    [ce copyFromBuffer:b sourceOffset:0 sourceBytesPerRow:w * 8 sourceBytesPerImage:w * h * 8
            sourceSize:MTLSizeMake(w, h, 1) toTexture:t destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
    t4_end(cb, ce);
    CHECK(t4_wait(cb) == MTLCommandBufferStatusCompleted, "upload_f16 completed");
}

static void readback_f16(id<MTLTexture> t, __fp16 *out) {
    NSUInteger w = t.width, h = t.height;
    id<MTLBuffer> b = [t4_dev() newBufferWithLength:w * h * 8 options:MTLResourceStorageModeShared];
    T4 *cb = t4_begin();
    id<MTL4ComputeCommandEncoder> ce = t4_copy(cb);
    t4_use(cb, t); t4_use(cb, b);
    [ce copyFromTexture:t sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
             sourceSize:MTLSizeMake(w, h, 1) toBuffer:b destinationOffset:0 destinationBytesPerRow:w * 8 destinationBytesPerImage:w * h * 8];
    t4_end(cb, ce);
    CHECK(t4_wait(cb) == MTLCommandBufferStatusCompleted, "readback_f16 completed");
    memcpy(out, b.contents, w * h * 8);
}

static id<MTLComputePipelineState> make_cps(id<MTLLibrary> lib, NSString *name) {
    NSError *e = nil;
    id<MTLComputePipelineState> ps = t4_cps(t4_fn(lib, name), &e);
    if (!ps) {
        fprintf(stderr, "CPS build failed for %s: %s\n", name.UTF8String, e ? e.localizedDescription.UTF8String : "nil");
        abort();
    }
    return ps;
}

static id<MTLRenderPipelineState> make_rps(id<MTLLibrary> lib, NSString *fs_name, MTLPixelFormat pf) {
    NSError *e = nil;
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = t4_fn(lib, @"vs");
    d.fragmentFunction = t4_fn(lib, fs_name);
    d.colorAttachments[0].pixelFormat = pf;
    id<MTLRenderPipelineState> ps = t4_rps(d, &e);
    if (!ps) {
        fprintf(stderr, "RPS build failed for %s: %s\n", fs_name.UTF8String, e ? e.localizedDescription.UTF8String : "nil");
        abort();
    }
    return ps;
}

static double run_gpu_ms(id<MTL4CommandBuffer> cb) {
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block double ms = 0.0;
    __block NSError *err = nil;
    MTL4CommitOptions *opt = [MTL4CommitOptions new];
    [opt addFeedbackHandler:^(id<MTL4CommitFeedback> f) {
        err = f.error;
        ms = (f.GPUEndTime - f.GPUStartTime) * 1e3;
        dispatch_semaphore_signal(sem);
    }];
    id<MTL4CommandBuffer> arr[1] = {cb};
    [g_t4_q commit:arr count:1 options:opt];
    dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
    if (err) { fprintf(stderr, "GPU bench error: %s\n", err.description.UTF8String); abort(); }
    return ms;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc < 2) { fprintf(stderr, "usage: %s <copy.metal> [--bench]\n", argv[0]); return 1; }
        int do_bench = argc >= 3 && !strcmp(argv[2], "--bench");
        id<MTLDevice> dev = t4_dev();
        NSError *e = nil;
        NSString *src = [NSString stringWithContentsOfFile:[NSString stringWithUTF8String:argv[1]] encoding:NSUTF8StringEncoding error:&e];
        if (!src) { fprintf(stderr, "Failed to read %s\n", argv[1]); return 1; }
        MTLCompileOptions *opt = [MTLCompileOptions new];
        opt.languageVersion = MTLLanguageVersion4_0;
        id<MTLLibrary> lib = t4_lib(src, opt, &e);
        if (!lib) { fprintf(stderr, "Metal compile failed: %s\n", e.localizedDescription.UTF8String); return 1; }

        id<MTLComputePipelineState> pre_ps = make_cps(lib, @"copy_ndsr_pre");
        id<MTLComputePipelineState> post_ps = make_cps(lib, @"copy_ndsr_post");
        id<MTLComputePipelineState> single_ps = make_cps(lib, @"copy_ndsr_single");

        if (!do_bench) {
            /* 1. Test copy_ndsr_pre: flags 0, 1 (square w/ sign), 2 (srgb_to_linear), FX_PAD=2 edge clamp */
            const NSUInteger sw = 96, sh = 64, ox = 7, oy = 3, cw = 64, ch = 36, pad = 2, dw = cw + pad, dh = ch + pad;
            id<MTLTexture> src_t = make_tex(MTLPixelFormatRGBA16Float, sw, sh, MTLTextureUsageShaderRead, MTLStorageModePrivate);
            id<MTLTexture> dst_t = make_tex(MTLPixelFormatRGBA16Float, 80, 48, MTLTextureUsageShaderWrite | MTLTextureUsageShaderRead, MTLStorageModePrivate);
            __fp16 *in_px = calloc(sw * sh * 4, sizeof(__fp16));
            __fp16 *out_px = calloc(80 * 48 * 4, sizeof(__fp16));
            for (NSUInteger y = 0; y < sh; y++) {
                for (NSUInteger x = 0; x < sw; x++) {
                    __fp16 *q = in_px + 4 * (y * sw + x);
                    if (x >= ox && x < ox + cw && y >= oy && y < oy + ch) {
                        float rx = (float)(x - ox) / (float)(cw - 1);
                        float ry = (float)(y - oy) / (float)(ch - 1);
                        q[0] = (__fp16)(rx - 0.25f); /* includes negative values to check c * |c| sign preservation */
                        q[1] = (__fp16)(0.1f + 0.8f * ry);
                        q[2] = (__fp16)0.75f;
                        q[3] = (__fp16)1.0f;
                    } else {
                        q[0] = (__fp16)1.0f; q[1] = (__fp16)0.0f; q[2] = (__fp16)1.0f; q[3] = (__fp16)1.0f; /* magenta sentinel */
                    }
                }
            }
            upload_f16(src_t, in_px);

            uint32_t pre_flags[3] = {0u, 1u, 2u};
            for (int fi = 0; fi < 3; fi++) {
                NdsrPre p = {{(uint32_t)ox, (uint32_t)oy}, {(uint32_t)cw, (uint32_t)ch}, {(uint32_t)dw, (uint32_t)dh}, pre_flags[fi], 0u};
                T4 *cb = t4_begin();
                id<MTL4ComputeCommandEncoder> ce = t4_compute(cb);
                [ce setComputePipelineState:t4_keep(cb, pre_ps)];
                t4_tex(cb, ce, T4_CS, src_t, 0);
                t4_tex(cb, ce, T4_CS, dst_t, 1);
                t4_bytes(cb, ce, T4_CS, &p, sizeof p, 0);
                [ce dispatchThreadgroups:MTLSizeMake((dw + 15) / 16, (dh + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(16, 8, 1)];
                t4_end(cb, ce);
                CHECK(t4_wait(cb) == MTLCommandBufferStatusCompleted, "copy_ndsr_pre completed");
                readback_f16(dst_t, out_px);

                double max_err = 0.0;
                for (NSUInteger y = 0; y < dh; y++) {
                    for (NSUInteger x = 0; x < dw; x++) {
                        NSUInteger sx = ox + (x < cw ? x : cw - 1);
                        NSUInteger sy = oy + (y < ch ? y : ch - 1);
                        const __fp16 *sp = in_px + 4 * (sy * sw + sx);
                        const __fp16 *dp = out_px + 4 * (y * 80 + x);
                        for (int c = 0; c < 3; c++) {
                            double v = (double)(float)sp[c];
                            if (pre_flags[fi] == 1u) v = v * fabs(v);
                            else if (pre_flags[fi] == 2u) v = srgb_to_lin_ref(v);
                            double err = fabs((double)(float)dp[c] - v);
                            if (err > max_err) max_err = err;
                        }
                    }
                }
                CHECK(max_err < 2e-3, "copy_ndsr_pre matches FP64 reference with FX_PAD edge clamping");
            }
            free(in_px); free(out_px);

            /* 2. Test copy_ndsr_post: flags 0, 2 (srgb_to_linear), 4 (linear_to_srgb) into non-RenderTarget ShaderWrite-only dst */
            const NSUInteger pw = 128, ph = 72, tw = 160, th = 96, dox = 13, doy = 9;
            id<MTLTexture> psrc = make_tex(MTLPixelFormatRGBA16Float, pw, ph, MTLTextureUsageShaderRead, MTLStorageModePrivate);
            id<MTLTexture> pdst = make_tex(MTLPixelFormatRGBA16Float, tw, th, MTLTextureUsageShaderWrite | MTLTextureUsageShaderRead, MTLStorageModePrivate);
            CHECK((pdst.usage & MTLTextureUsageRenderTarget) == 0, "copy_ndsr_post dst has NO RenderTarget usage");
            __fp16 *pin = calloc(pw * ph * 4, sizeof(__fp16));
            __fp16 *pzero = calloc(tw * th * 4, sizeof(__fp16));
            __fp16 *pout = calloc(tw * th * 4, sizeof(__fp16));
            for (NSUInteger i = 0; i < pw * ph; i++) {
                pin[4 * i + 0] = (__fp16)0.5f; pin[4 * i + 1] = (__fp16)0.25f; pin[4 * i + 2] = (__fp16)0.75f; pin[4 * i + 3] = (__fp16)1.0f;
            }
            upload_f16(psrc, pin);
            uint32_t post_flags[3] = {0u, 2u, 4u};
            for (int fi = 0; fi < 3; fi++) {
                upload_f16(pdst, pzero);
                NdsrPost p = {{(uint32_t)dox, (uint32_t)doy}, {(uint32_t)pw, (uint32_t)ph}, post_flags[fi], 0u};
                T4 *cb = t4_begin();
                id<MTL4ComputeCommandEncoder> ce = t4_compute(cb);
                [ce setComputePipelineState:t4_keep(cb, post_ps)];
                t4_tex(cb, ce, T4_CS, psrc, 0);
                t4_tex(cb, ce, T4_CS, pdst, 1);
                t4_bytes(cb, ce, T4_CS, &p, sizeof p, 0);
                [ce dispatchThreadgroups:MTLSizeMake((pw + 15) / 16, (ph + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(16, 8, 1)];
                t4_end(cb, ce);
                CHECK(t4_wait(cb) == MTLCommandBufferStatusCompleted, "copy_ndsr_post completed");
                readback_f16(pdst, pout);
                double want[3] = {0.5, 0.25, 0.75};
                for (int c = 0; c < 3; c++) {
                    if (post_flags[fi] == 2u) want[c] = srgb_to_lin_ref(want[c]);
                    else if (post_flags[fi] == 4u) want[c] = lin_to_srgb_ref(want[c]);
                }
                double max_in = 0.0, max_out = 0.0;
                for (NSUInteger y = 0; y < th; y++) {
                    for (NSUInteger x = 0; x < tw; x++) {
                        const __fp16 *dp = pout + 4 * (y * tw + x);
                        int inside = (x >= dox && x < dox + pw && y >= doy && y < doy + ph);
                        for (int c = 0; c < 3; c++) {
                            double e_ = fabs((double)(float)dp[c] - (inside ? want[c] : 0.0));
                            if (inside) { if (e_ > max_in) max_in = e_; }
                            else { if (e_ > max_out) max_out = e_; }
                        }
                    }
                }
                CHECK(max_in < 2e-3 && max_out == 0.0, "copy_ndsr_post matches FP64 ref inside dst rect and leaves outside zero");
            }
            free(pin); free(pzero); free(pout);

            /* 3. Test copy_ndsr_single: bilinear + RCAS across all flag combos into non-RenderTarget dst */
            const NSUInteger siw = 64, sih = 36, sow = 128, soh = 72;
            id<MTLTexture> ssrc = make_tex(MTLPixelFormatRGBA16Float, siw, sih, MTLTextureUsageShaderRead, MTLStorageModePrivate);
            id<MTLTexture> sdst = make_tex(MTLPixelFormatRGBA16Float, sow, soh, MTLTextureUsageShaderWrite | MTLTextureUsageShaderRead, MTLStorageModePrivate);
            __fp16 *sin_px = calloc(siw * sih * 4, sizeof(__fp16));
            __fp16 *sout_px = calloc(sow * soh * 4, sizeof(__fp16));
            for (NSUInteger i = 0; i < siw * sih; i++) {
                sin_px[4 * i + 0] = (__fp16)0.5f; sin_px[4 * i + 1] = (__fp16)0.25f; sin_px[4 * i + 2] = (__fp16)0.75f; sin_px[4 * i + 3] = (__fp16)1.0f;
            }
            upload_f16(ssrc, sin_px);
            uint32_t single_flags[] = {0u, 1u, 2u, 4u, 5u, 8u, 9u, 10u, 12u, 13u};
            for (size_t fi = 0; fi < sizeof single_flags / sizeof *single_flags; fi++) {
                uint32_t fl = single_flags[fi];
                NdsrSingle sp = {
                    {0.0f, 0.0f, (float)siw / (float)sow, (float)sih / (float)soh},
                    {0.5f, 0.5f, (float)siw - 0.5f, (float)sih - 0.5f},
                    {1.0f / (float)siw, 1.0f / (float)sih},
                    0.70710678f, fl, {0u, 0u}, {(uint32_t)sow, (uint32_t)soh}
                };
                T4 *cb = t4_begin();
                id<MTL4ComputeCommandEncoder> ce = t4_compute(cb);
                [ce setComputePipelineState:t4_keep(cb, single_ps)];
                t4_tex(cb, ce, T4_CS, ssrc, 0);
                t4_tex(cb, ce, T4_CS, sdst, 1);
                t4_bytes(cb, ce, T4_CS, &sp, sizeof sp, 0);
                [ce dispatchThreadgroups:MTLSizeMake((sow + 15) / 16, (soh + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(16, 8, 1)];
                t4_end(cb, ce);
                CHECK(t4_wait(cb) == MTLCommandBufferStatusCompleted, "copy_ndsr_single completed");
                readback_f16(sdst, sout_px);
                double want[3] = {0.5, 0.25, 0.75};
                for (int c = 0; c < 3; c++) {
                    if (fl & 1u) want[c] = want[c] * fabs(want[c]);
                    if (fl & 2u) want[c] = srgb_to_lin_ref(want[c]);
                    if (fl & 4u) want[c] = lin_to_srgb_ref(want[c]);
                }
                double max_e = 0.0;
                for (NSUInteger i = 0; i < sow * soh; i++) {
                    for (int c = 0; c < 3; c++) {
                        double e_ = fabs((double)(float)sout_px[4 * i + c] - want[c]);
                        if (e_ > max_e) max_e = e_;
                    }
                }
                CHECK(max_e < 2e-3, "copy_ndsr_single matches FP64 reference across bilinear/RCAS + color flags");
            }
            free(sin_px); free(sout_px);
            printf("w48_copy_kernels: %d checks, %d failed\n", g_checks, g_failed);
            return g_failed ? 1 : 0;
        }

        /* Benchmark mode: 960x540 -> 1920x1080 old (2 RP + 12-blit pad + mfx_order) vs fused compute (copy_ndsr_pre + MetalFX + copy_ndsr_post) */
        if (![MTLFXSpatialScalerDescriptor supportsMetal4FX:dev]) {
            printf("SKIP: No Metal 4 MetalFX Spatial Scaler\n");
            return 2;
        }
        const NSUInteger iw = 960, ih = 540, ow = 1920, oh = 1080;
        id<MTL4Compiler> comp = t4_comp();
        MTLFXSpatialScalerDescriptor *sd = [MTLFXSpatialScalerDescriptor new];
        sd.colorTextureFormat = MTLPixelFormatRGBA16Float; sd.outputTextureFormat = MTLPixelFormatRGBA16Float;
        sd.inputWidth = ow; sd.inputHeight = oh; sd.outputWidth = ow; sd.outputHeight = oh;
        sd.colorProcessingMode = MTLFXSpatialScalerColorProcessingModeHDR;
        id<MTL4FXSpatialScaler> sc = [sd newSpatialScalerWithDevice:dev compiler:comp];
        CHECK(sc != nil, "MetalFX spatial scaler created for bench");

        id<MTLTexture> game_in = make_tex(MTLPixelFormatRG11B10Float, iw + 16, ih + 16, MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget, MTLStorageModePrivate);
        id<MTLTexture> fx_in = make_tex(MTLPixelFormatRGBA16Float, ow, oh, sc.colorTextureUsage | MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite, MTLStorageModePrivate);
        id<MTLTexture> fx_out = make_tex(MTLPixelFormatRGBA16Float, ow, oh, sc.outputTextureUsage | MTLTextureUsageShaderRead, MTLStorageModePrivate);
        id<MTLTexture> game_out = make_tex(MTLPixelFormatRG11B10Float, ow, oh, MTLTextureUsageRenderTarget | MTLTextureUsageShaderWrite | MTLTextureUsageShaderRead, MTLStorageModePrivate);
        id<MTLBuffer> order_word = [dev newBufferWithLength:16 options:MTLResourceStorageModePrivate];

        id<MTLRenderPipelineState> fsq_rps = make_rps(lib, @"fsq", MTLPixelFormatRGBA16Float);
        id<MTLRenderPipelineState> fs_rps = make_rps(lib, @"fs", MTLPixelFormatRG11B10Float);
        MTLSamplerDescriptor *smpd = [MTLSamplerDescriptor new];
        smpd.minFilter = smpd.magFilter = MTLSamplerMinMagFilterNearest;
        smpd.sAddressMode = smpd.tAddressMode = MTLSamplerAddressModeClampToEdge;
        smpd.supportArgumentBuffers = YES;
        id<MTLSamplerState> samp = [dev newSamplerStateWithDescriptor:smpd];

        float rp1_p[8] = {0.0f, 0.0f, 1.0f, 1.0f, 0.0f, 0.0f, (float)(iw + 16), (float)(ih + 16)};
        float rp2_p[8] = {0.0f, 0.0f, 1.0f, 1.0f, 0.0f, 0.0f, (float)ow, (float)oh};
        id<MTLBuffer> b_rp1 = [dev newBufferWithBytes:rp1_p length:sizeof rp1_p options:MTLResourceStorageModeShared];
        id<MTLBuffer> b_rp2 = [dev newBufferWithBytes:rp2_p length:sizeof rp2_p options:MTLResourceStorageModeShared];

        NdsrPre pre_p = {{0u, 0u}, {(uint32_t)iw, (uint32_t)ih}, {(uint32_t)(iw + 2), (uint32_t)(ih + 2)}, 1u, 0u};
        NdsrPost post_p = {{0u, 0u}, {(uint32_t)ow, (uint32_t)oh}, 4u, 0u};
        id<MTLBuffer> b_pre = [dev newBufferWithBytes:&pre_p length:sizeof pre_p options:MTLResourceStorageModeShared];
        id<MTLBuffer> b_post = [dev newBufferWithBytes:&post_p length:sizeof post_p options:MTLResourceStorageModeShared];

        t4_init();
        MTL4ArgumentTableDescriptor *atd = [MTL4ArgumentTableDescriptor new];
        atd.maxTextureBindCount = 2; atd.maxSamplerStateBindCount = 1; atd.maxBufferBindCount = 1; atd.initializeBindings = YES;
        id<MTL4ArgumentTable> at = [dev newArgumentTableWithDescriptor:atd error:&e];
        id<MTL4CommandAllocator> alloc = [dev newCommandAllocator];
        id<MTL4CommandBuffer> cb = [dev newCommandBuffer];
        MTLResidencySetDescriptor *rsd = [MTLResidencySetDescriptor new]; rsd.initialCapacity = 16;
        id<MTLResidencySet> rs = [dev newResidencySetWithDescriptor:rsd error:&e];
        [rs addAllocation:game_in]; [rs addAllocation:fx_in]; [rs addAllocation:fx_out]; [rs addAllocation:game_out];
        [rs addAllocation:order_word]; [rs addAllocation:b_rp1]; [rs addAllocation:b_rp2]; [rs addAllocation:b_pre]; [rs addAllocation:b_post];
        [rs commit]; [g_t4_q addResidencySet:rs];

        const int WARMUP = 10, ITERS = 60;
        double old_sum = 0.0, new_sum = 0.0;
        for (int it = 0; it < WARMUP + ITERS; it++) {
            /* Old path: Render Pass #1 (fsq 1920x1080) + mfx_order + 12-blit up_mfx_pad + MetalFX + Render Pass #2 (fs 1920x1080) */
            [alloc reset];
            [cb beginCommandBufferWithAllocator:alloc];
            {
                MTL4RenderPassDescriptor *rp = [MTL4RenderPassDescriptor new];
                rp.colorAttachments[0].texture = fx_in;
                rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
                rp.colorAttachments[0].storeAction = MTLStoreActionStore;
                id<MTL4RenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:rp];
                [re setRenderPipelineState:fsq_rps];
                [re setArgumentTable:at atStages:MTLRenderStageFragment];
                [at setTexture:game_in.gpuResourceID atIndex:0];
                [at setSamplerState:samp.gpuResourceID atIndex:0];
                [at setAddress:b_rp1.gpuAddress atIndex:0];
                [re setViewport:(MTLViewport){0, 0, (double)ow, (double)oh, 0, 1}];
                [re drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                [re endEncoding];
            }
            {
                id<MTL4ComputeCommandEncoder> ce = [cb computeCommandEncoder];
                [ce barrierAfterQueueStages:MTLStageAll beforeStages:MTLStageBlit visibilityOptions:MTL4VisibilityOptionDevice];
                [ce copyFromBuffer:order_word sourceOffset:0 toBuffer:order_word destinationOffset:8 size:4];
                [ce barrierAfterStages:MTLStageBlit beforeQueueStages:MTLStageAll visibilityOptions:MTL4VisibilityOptionDevice];
                [ce endEncoding];
            }
            {
                id<MTL4ComputeCommandEncoder> ce = [cb computeCommandEncoder];
                [ce barrierAfterQueueStages:MTLStageAll beforeStages:MTLStageBlit visibilityOptions:MTL4VisibilityOptionDevice];
                for (NSUInteger k = 0; k < 2; k++) {
                    [ce copyFromTexture:fx_in sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(iw - 1, 0, 0) sourceSize:MTLSizeMake(1, ih, 1) toTexture:fx_in destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(iw + k, 0, 0)];
                    [ce copyFromTexture:fx_in sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, ih - 1, 0) sourceSize:MTLSizeMake(iw, 1, 1) toTexture:fx_in destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, ih + k, 0)];
                    for (NSUInteger j = 0; j < 2; j++)
                        [ce copyFromTexture:fx_in sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(iw - 1, ih - 1, 0) sourceSize:MTLSizeMake(1, 1, 1) toTexture:fx_in destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(iw + j, ih + k, 0)];
                }
                [ce barrierAfterStages:MTLStageBlit beforeQueueStages:MTLStageAll visibilityOptions:MTL4VisibilityOptionDevice];
                [ce endEncoding];
            }
            sc.colorTexture = fx_in; sc.outputTexture = fx_out; sc.inputContentWidth = iw; sc.inputContentHeight = ih;
            [sc encodeToCommandBuffer:cb];
            {
                MTL4RenderPassDescriptor *rp = [MTL4RenderPassDescriptor new];
                rp.colorAttachments[0].texture = game_out;
                rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
                rp.colorAttachments[0].storeAction = MTLStoreActionStore;
                id<MTL4RenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:rp];
                [re barrierAfterQueueStages:MTLStageAll beforeStages:MTLStageFragment visibilityOptions:MTL4VisibilityOptionDevice];
                [re setRenderPipelineState:fs_rps];
                [re setArgumentTable:at atStages:MTLRenderStageFragment];
                [at setTexture:fx_out.gpuResourceID atIndex:0];
                [at setSamplerState:samp.gpuResourceID atIndex:0];
                [at setAddress:b_rp2.gpuAddress atIndex:0];
                [re setViewport:(MTLViewport){0, 0, (double)ow, (double)oh, 0, 1}];
                [re drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                [re endEncoding];
            }
            [cb endCommandBuffer];
            double ms_old = run_gpu_ms(cb);

            /* New fused compute path: copy_ndsr_pre (962x542) + MetalFX + copy_ndsr_post (1920x1080) */
            [alloc reset];
            [cb beginCommandBufferWithAllocator:alloc];
            {
                id<MTL4ComputeCommandEncoder> ce = [cb computeCommandEncoder];
                [ce barrierAfterQueueStages:MTLStageAll beforeStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice];
                [ce setComputePipelineState:pre_ps];
                [ce setArgumentTable:at];
                [at setTexture:game_in.gpuResourceID atIndex:0];
                [at setTexture:fx_in.gpuResourceID atIndex:1];
                [at setAddress:b_pre.gpuAddress atIndex:0];
                [ce dispatchThreadgroups:MTLSizeMake((iw + 2 + 15) / 16, (ih + 2 + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(16, 8, 1)];
                [ce barrierAfterStages:MTLStageDispatch beforeQueueStages:MTLStageAll visibilityOptions:MTL4VisibilityOptionDevice];
                [ce endEncoding];
            }
            sc.colorTexture = fx_in; sc.outputTexture = fx_out; sc.inputContentWidth = iw; sc.inputContentHeight = ih;
            [sc encodeToCommandBuffer:cb];
            {
                id<MTL4ComputeCommandEncoder> ce = [cb computeCommandEncoder];
                [ce barrierAfterQueueStages:MTLStageAll beforeStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice];
                [ce setComputePipelineState:post_ps];
                [ce setArgumentTable:at];
                [at setTexture:fx_out.gpuResourceID atIndex:0];
                [at setTexture:game_out.gpuResourceID atIndex:1];
                [at setAddress:b_post.gpuAddress atIndex:0];
                [ce dispatchThreadgroups:MTLSizeMake((ow + 15) / 16, (oh + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(16, 8, 1)];
                [ce barrierAfterStages:MTLStageDispatch beforeQueueStages:MTLStageAll visibilityOptions:MTL4VisibilityOptionDevice];
                [ce endEncoding];
            }
            [cb endCommandBuffer];
            double ms_new = run_gpu_ms(cb);

            if (it >= WARMUP) { old_sum += ms_old; new_sum += ms_new; }
        }
        double old_avg = old_sum / ITERS, new_avg = new_sum / ITERS;
        printf("w48_ndsr_bench 960x540->1920x1080 (%d iters): old_2rp_pad=%.3f ms, fused_compute=%.3f ms, delta=%.3f ms (%.2fx)\n",
               ITERS, old_avg, new_avg, old_avg - new_avg, new_avg > 0.0 ? old_avg / new_avg : 0.0);
        printf("w48_copy_bench: %d checks, %d failed\n", g_checks, g_failed);
        return g_failed ? 1 : 0;
    }
}
"""


INTEGRATION_HARNESS_M = r"""
#include "../nvn/nvn_mtl.m"
#include "t_mtl4.h"

uint64_t g_t0_ns;
int dm_guest_as_contains(uintptr_t address) { (void)address; return 0; }
void *front_metal_layer(void) { return NULL; }
module_t *module_of(const void *p) { (void)p; return NULL; }
module_t *g_mod; int g_nmod;
void svc_thread_dump(void) {}
uint64_t now_ns(void) { return bp_now(); }

static int g_checks = 0, g_failed = 0;
#define CHECK(cond, label) do { \
    g_checks++; \
    if (!(cond)) { \
        g_failed++; \
        fprintf(stderr, "FAIL: %s (line %d)\n", (label), __LINE__); \
    } \
} while (0)

static tex_t make_nvn_tex(uint64_t serial, unsigned w, unsigned h, int format, int img) {
    tex_t t = {.magic = MAGIC('T', 'E', 'X', 0), .serial = serial, .off = serial << 24};
    t.d = (nvn_texdesc){.target = NVN_TEXTURE_TARGET_2D, .format = format, .width = w, .height = h, .depth = 1, .levels = 1, .samples = 1};
    if (img) t.d.flags |= NVN_TEXTURE_FLAGS_IMAGE;
    nvn_tex_layout(&t.d, &t.L);
    return t;
}

static void fill_tex(id<MTLTexture> t, MTLClearColor c, int depth) {
    T4 *cb = t4_begin();
    MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
    if (depth) {
        rp.depthAttachment.texture = t;
        rp.depthAttachment.loadAction = MTLLoadActionClear;
        rp.depthAttachment.storeAction = MTLStoreActionStore;
        rp.depthAttachment.clearDepth = 0.0;
    } else {
        rp.colorAttachments[0].texture = t;
        rp.colorAttachments[0].loadAction = MTLLoadActionClear;
        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
        rp.colorAttachments[0].clearColor = c;
    }
    t4_end(cb, t4_pass(cb, rp));
    t4_wait(cb);
}

static void read_px_f16(id<MTLTexture> t, NSUInteger x, NSUInteger y, float out[4]) {
    id<MTLBuffer> b = [g_dev newBufferWithLength:16 options:MTLResourceStorageModeShared];
    T4 *cb = t4_begin();
    id<MTL4ComputeCommandEncoder> e = t4_copy(cb);
    t4_use(cb, t); t4_use(cb, b);
    [e copyFromTexture:t sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(x, y, 0)
            sourceSize:MTLSizeMake(1, 1, 1) toBuffer:b destinationOffset:0 destinationBytesPerRow:8 destinationBytesPerImage:8];
    t4_end(cb, e);
    t4_wait(cb);
    const __fp16 *p = (const __fp16 *)b.contents;
    for (int i = 0; i < 4; i++) out[i] = (float)p[i];
}

int main(void) {
    @autoreleasepool {
        unsetenv("DM_UPSCALER");
        setenv("DM_NVN_UP_BILINEAR", "0", 1);
        setenv("DM_NVN_UP_RCAS", "0", 1);
        setenv("DM_NVN_UP_AUTO", "1", 1);
        mtl_init();
        if (![MTLFXSpatialScalerDescriptor supportsMetal4FX:g_dev]) {
            printf("SKIP: No Metal 4 MetalFX\n");
            return 2;
        }
        CHECK(up_mfx_on() == 1 && g_up_mfx_mode == 1, "unset DM_UPSCALER defaults to metalfx (1)");

        /* 1. Dead NDSR compute PSO skip in dispatch(): cs->fn == nil MUST NOT compile or fail when intercepted! */
        tex_t in_t = make_nvn_tex(48001, 256, 144, NVN_FORMAT_RGBA16F, 0);
        tex_t out_t = make_nvn_tex(48002, 512, 288, NVN_FORMAT_RGBA16F, 1);
        mtl_tex_init(&in_t); mtl_tex_init(&out_t);
        mtl_reg_tex(801, &in_t, NULL); mtl_reg_image(802, &out_t, NULL);
        const float col[4] = {0.5f, 0.25f, 0.75f, 1.0f};
        fill_tex(tex_mtl(&in_t), MTLClearColorMake(col[0], col[1], col[2], col[3]), 0);
        fill_tex(tex_mtl(&out_t), MTLClearColorMake(0, 0, 0, 1), 0);

        /* Build synthetic NVN2 HMMA + LIN_TO_SRGB shader code for structural auto-detection on an UNMAPPED key */
        uint8_t ctl[0x100] = {0};
        uint32_t ncode_val = 4096;
        uint8_t code[4096] = {0};
        uint64_t hmma_lo = 0x23c;
        for (int i = 0; i < 12; i++) memcpy(code + 16 * i, &hmma_lo, 8);
        float c_enc[2] = {0.0031308f, 1.0f / 2.4f};
        for (int r = 0, o = 1024; r < 12; r++) {
            memcpy(code + o, &c_enc[0], 4); o += 16;
            memcpy(code + o, &c_enc[1], 4); o += 16;
        }
        /* Synthetic unmapped shader with structural signature (1 tex, 1 img, NVN_RB_PUSH, 0 SSBO) and fn == nil */
        NvShader *auto_cs = [NvShader new];
        snprintf(auto_cs->key, sizeof auto_cs->key, "deadbeefcafe4801_b");
        auto_cs->stage = 5;
        auto_cs->fn = nil; /* would fail dispatch_pso(auto_cs) if not skipped! */
        auto_cs->rf.tg[0] = 16; auto_cs->rf.tg[1] = 16; auto_cs->rf.tg[2] = 1;
        auto_cs->rf.nb = 3;
        auto_cs->rf.b[0] = (nvn_rbind){.kind = NVN_RB_TEX, .dtt = MTLTextureType2D, .dpf = NVN_DPF_FLOAT, .reg = 0};
        auto_cs->rf.b[1] = (nvn_rbind){.kind = NVN_RB_IMG, .dtt = MTLTextureType2D, .dpf = NVN_DPF_FLOAT, .reg = 1, .rw = 1};
        auto_cs->rf.b[2] = (nvn_rbind){.kind = NVN_RB_PUSH, .reg = 0};

        CHECK(up_mfx_is_hmma_net(code, ncode_val), "synthetic 12-HMMA buffer passes up_mfx_is_hmma_net");
        CHECK(up_mfx_structural_ok(auto_cs), "unmapped shader passes up_mfx_structural_ok");
        CHECK(up_mfx_color(code, ncode_val) == UP_COLOR_LIN_TO_SRGB, "synthetic buffer classifies as UP_COLOR_LIN_TO_SRGB");
        auto_cs->up_auto = 1;
        auto_cs->up_color = (uint8_t)up_mfx_color(code, ncode_val);
        CHECK(up_mfx_wanted(auto_cs) == 1 && auto_cs->up_mfx == 1, "unmapped auto-detected NDSR shader is wanted");

        NvProg *prog = [NvProg new];
        prog->sh[5] = auto_cs;
        prog->stages = (uint8_t)(1u << 5);
        prog_t p_guest = {0};
        p_guest.serial = 48999;
        serial_put(p_guest.serial, prog);

        memset(&S, 0, sizeof S);
        S.cprog = &p_guest;
        S.tex[5][0] = 801;
        S.img[5][1] = 802;
        uint32_t rects[8] = {0, 0, 255, 143, 0, 0, 511, 287};
        memcpy(S.push[1], rects, sizeof rects);

        p_dispatch dp = {.x = 32, .y = 18, .z = 1, .ind = 0};
        uint64_t mfx0 = g_up_mfx_n, post0 = g_up_mfx_post_cs_n;
        mtl_sub_begin();
        dispatch(&dp);
        CHECK(mtl_wait(mtl_sub_commit(), 5000000000ull) && !mtl_last_commit_error(), "intercepted dispatch() completes cleanly");
        CHECK(auto_cs->cps_failed == 0 && g_up_mfx_n == mfx0 + 1 && g_up_mfx_post_cs_n == post0 + 1,
              "dispatch() skipped dead NDSR compute PSO compilation and ran fused MetalFX + copy_ndsr_post");
        float px[4];
        read_px_f16(tex_mtl(&out_t), 256, 144, px);
        /* linear_to_srgb(0.5, 0.25, 0.75) = (0.7354, 0.5371, 0.8808) */
        CHECK(fabsf(px[0] - 0.7354f) < 0.02f && fabsf(px[1] - 0.5371f) < 0.02f && fabsf(px[2] - 0.8808f) < 0.02f,
              "intercepted dispatch() wrote exact LIN_TO_SRGB output");

        /* 2. Opt-in DM_NVN_UP_TEMPORAL=1: temporal scaler with matching Depth32F + RG16F velocity, fallback when absent */
        if ([MTLFXTemporalScalerDescriptor supportsMetal4FX:g_dev]) {
            setenv("DM_NVN_UP_TEMPORAL", "1", 1);
            atomic_fetch_add(&g_cur_frame, 1);
            CHECK(up_mfx_temporal_on() == 1, "DM_NVN_UP_TEMPORAL=1 enabled");

            MTLTextureDescriptor *dtd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float width:256 height:144 mipmapped:NO];
            dtd.storageMode = MTLStorageModePrivate; dtd.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
            id<MTLTexture> dep = [g_dev newTextureWithDescriptor:dtd];
            MTLTextureDescriptor *vtd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRG16Float width:256 height:144 mipmapped:NO];
            vtd.storageMode = MTLStorageModePrivate; vtd.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
            id<MTLTexture> vel = [g_dev newTextureWithDescriptor:vtd];
            res_add(dep); res_add(vel); res_commit();
            fill_tex(dep, MTLClearColorMake(0, 0, 0, 0), 1);
            fill_tex(vel, MTLClearColorMake(0, 0, 0, 0), 0);

            fg_depth_seen(dep, 1, 0.0);
            fg_velocity_seen(vel, 1);

            auto_cs->up_color = UP_COLOR_LINEAR;
            fill_tex(tex_mtl(&out_t), MTLClearColorMake(0, 0, 0, 1), 0);
            uint64_t tm0 = g_up_tmfx_n;
            mtl_sub_begin();
            CHECK(up_mfx_encode(auto_cs) == 1, "DM_NVN_UP_TEMPORAL=1 succeeds with depth + RG16F velocity");
            CHECK(mtl_wait(mtl_sub_commit(), 5000000000ull) && !mtl_last_commit_error(), "temporal NDSR submission completes cleanly");
            CHECK(g_up_tmfx_n == tm0 + 1, "MTL4FXTemporalScaler ran for NDSR");
            read_px_f16(tex_mtl(&out_t), 256, 144, px);
            CHECK(fabsf(px[0] - col[0]) < 0.05f && fabsf(px[1] - col[1]) < 0.05f && fabsf(px[2] - col[2]) < 0.05f,
                  "temporal NDSR output matches input color");

            /* Next frame without depth/velocity -> seamless fallback to spatial scaler */
            atomic_fetch_add(&g_cur_frame, 1);
            tm0 = g_up_tmfx_n; mfx0 = g_up_mfx_n;
            mtl_sub_begin();
            CHECK(up_mfx_encode(auto_cs) == 1, "DM_NVN_UP_TEMPORAL=1 falls back to spatial scaler when depth/velocity absent");
            CHECK(mtl_wait(mtl_sub_commit(), 5000000000ull) && !mtl_last_commit_error(), "spatial fallback submission completes cleanly");
            CHECK(g_up_tmfx_n == tm0 && g_up_mfx_n == mfx0 + 1, "fallback used spatial scaler instead of temporal");

            /* up_mfx_trim retires BOTH spatial and temporal caches cleanly */
            CHECK(g_up_tmfx.sc != nil, "temporal scaler cached before up_mfx_trim");
            uint64_t freed = up_mfx_trim(1, g_fence);
            CHECK(g_up_tmfx.sc == nil && g_up_tmfx.in == nil && g_up_tmfx.out == nil, "up_mfx_trim retired temporal scaler cache");
            int sp_left = 0; for (int i = 0; i < UP_MFX_SCALERS; i++) if (g_up_mfx[i].sc) sp_left++;
            CHECK(sp_left == 0 && freed > 0, "up_mfx_trim retired all spatial scalers and scratch textures");
            defer_drain(); res_commit();
            res_remove(dep); res_remove(vel); res_commit();
            unsetenv("DM_NVN_UP_TEMPORAL");
            atomic_fetch_add(&g_cur_frame, 1);
        }

        (void)ctl;
        printf("w48_ndsr_integration: %d checks, %d failed\n", g_checks, g_failed);
        return g_failed ? 1 : 0;
    }
}
"""


class TestW48NdsrFullNativeStatic(unittest.TestCase):
    def test_pure_lf_line_endings(self):
        for p in OWNED_FILES:
            raw = p.read_bytes()
            self.assertEqual(raw.count(b"\r"), 0, f"CR byte found in {p}")

    def test_copy_metal_zero_unsuffixed_floats_and_zero_pow(self):
        src = COPY_METAL.read_text(encoding="utf-8")
        code = _strip_c_comments(src)
        unsuffixed = re.findall(r"\b\d+(?:\.\d+[eE][+-]?\d+|\.\d+|[eE][+-]?\d+)(?![fFhH\w])", code)
        self.assertEqual(unsuffixed, [], f"Unsuffixed float literals in copy.metal: {unsuffixed}")
        pow_calls = re.findall(r"\bpow\s*\(", code)
        self.assertEqual(pow_calls, [], f"Legacy pow() calls remaining in copy.metal: {pow_calls}")

    def test_copy_metal_fused_ndsr_kernels(self):
        src = COPY_METAL.read_text(encoding="utf-8")
        for sym in (
            "ndsr_srgb_to_linear",
            "ndsr_linear_to_srgb",
            "kernel void copy_ndsr_pre(",
            "kernel void copy_ndsr_post(",
            "kernel void copy_ndsr_single(",
            "fragment float4 fs_ndsr(",
        ):
            self.assertIn(sym, src)

    def test_new_dm_switches_strictly_limited(self):
        src = NVN_MTL_M.read_text(encoding="utf-8", errors="replace")
        m_block = re.search(
            r"static int up_mfx_auto_on\(void\)(.+?)// ---------- Sharpening in the present",
            src,
            re.S,
        )
        assert m_block is not None
        found = set(re.findall(r'getenv\("(DM_[^"]+)"\)', m_block.group(1)))
        allowed = {"DM_NVN_UP_AUTO", "DM_NVN_UP_TEMPORAL", "DM_UPSCALER"}
        self.assertTrue(
            found.issubset(allowed),
            f"Unexpected getenv(DM_*) switches in up_mfx block: {found - allowed}",
        )
        self.assertIn("DM_NVN_UP_AUTO", found)
        self.assertIn("DM_NVN_UP_TEMPORAL", found)

    def test_color_variants_and_structural_autodetect(self):
        src = NVN_MTL_M.read_text(encoding="utf-8", errors="replace")
        for sym in (
            "UP_COLOR_LIN_TO_SRGB",
            "UP_COLOR_ROOT_TO_SRGB",
            "static int up_mfx_auto_on(void)",
            "static int up_mfx_is_hmma_net(const void *code, size_t n)",
            "static int up_mfx_structural_ok(NvShader *cs)",
            "uint8_t up_auto;",
            "int same_unorm = same && (pf_unorm_color(in.pixelFormat) || pf_unorm_color(out.pixelFormat));",
        ):
            self.assertIn(sym, src)
        fg_src = FRAMEGEN_INC.read_text(encoding="utf-8", errors="replace")
        self.assertIn("if (!up_mfx_named(cs) && cs->up_mfx != 1) return;", fg_src)

    def test_dead_pso_skip_and_fused_compute_wiring(self):
        src = NVN_MTL_M.read_text(encoding="utf-8", errors="replace")
        self.assertIn("int ndsr = !cs->builtin && !dp->ind && up_mfx_wanted(cs) && sw_on(g_up_mfx_mode);", src)
        self.assertIn("if (ndve < 0 && !ndsr && !(ps = dispatch_pso(cs))) return;", src)
        self.assertIn("MTLTextureUsageShaderWrite", src)
        self.assertIn("static uint64_t up_mfx_trim(int level, uint64_t fence)", src)
        self.assertIn("uint64_t bup_mfx = !foot ? up_mfx_trim(level, fence) : 0;", src)

    def test_neural_autohdr_zero_overlap_hook(self):
        src = NVN_MTL_M.read_text(encoding="utf-8", errors="replace")
        for sym in (
            "g_present_grid",
            "id<MTLRenderPipelineState> neural_pso;",
            "id<MTLRenderPipelineState> rcas_neural_pso;",
            "static int g_present_reuse_gain;",
            '#if __has_include("nvn_autohdr.inc")',
            '#include "nvn_autohdr.inc"',
            "autohdr_neural_wanted",
            "static inline id<MTLTexture> autohdr_neural_encode(id<MTL4CommandBuffer> cb, MTLResourceID src_rid, NSUInteger src_w, NSUInteger src_h, const NSUInteger r[4], int live, int reuse_only, uint64_t *out_slot_seq)",
            "static inline void autohdr_neural_note_done(uint64_t slot_seq)",
            "static inline void autohdr_neural_release_idle(void)",
            "autohdr_neural_reuse_tex",
            "autohdr_neural_trim(trim_is_drained_bg(level));",
            "gain = autohdr_neural_encode(cb, trid, tw, th, r, live, g_present_reuse_gain, &ah_seq);",
            "autohdr_neural_release_idle();",
            "g_present_bvalid &= ~8u;",
            "(void)src; (void)ah_gain;",
            "if (ah_seq) autohdr_neural_note_done(ah_seq);",
            '@"fs_edr_neural"',
            '@"fs_rcas_edr_neural"',
        ):
            self.assertIn(sym, src)
        fg_src = FRAMEGEN_INC.read_text(encoding="utf-8", errors="replace")
        for sym in (
            "autohdr_neural_reuse_tex()",
            "g_present_reuse_gain = 1;",
            "present_encode_m4_ex(",
            "fg_present_direct_crop_m4_ex(",
            "(void)keep_gain;",
            "if (ah_seq) autohdr_neural_note_done(ah_seq);",
        ):
            self.assertIn(sym, fg_src)
        rep_src = REPEAT_INC.read_text(encoding="utf-8", errors="replace")
        for sym in (
            "g_present_reuse_gain = 1;",
            "present_encode_m4_ex(",
            "(void)keep_gain;",
            "if (ah_seq) autohdr_neural_note_done(ah_seq);",
        ):
            self.assertIn(sym, rep_src)

    def test_present_pipeline_multislot_and_offscreen_pool(self):
        src = NVN_MTL_M.read_text(encoding="utf-8", errors="replace")
        for sym in (
            "enum { PRESENT_PSO_SLOTS = 16 };",
            "static present_pso_slot g_present_psos[PRESENT_PSO_SLOTS];",
            "DM_LINE(os_unfair_lock, g_present_pso_lk, OS_UNFAIR_LOCK_INIT);",
            "if (!g_blit_samp) {",
            "typedef struct {\n    id<MTL4CommandAllocator> al;",
            "DM_LINE(_Atomic int, g_present_off_busy);",
            "int pooled = !atomic_exchange_explicit(&g_present_off_busy, 1, memory_order_acq_rel);",
        ):
            self.assertIn(sym, src)

    def test_dispatch_pso_glog_async_and_readback_fixes(self):
        src = NVN_MTL_M.read_text(encoding="utf-8", errors="replace")
        for sym in (
            "DM_LINE(os_unfair_lock, g_pso_lk, OS_UNFAIR_LOCK_INIT);",
            "_Atomic uint8_t cps_glog_bg;",
            "uint32_t base_off = (uint32_t)(off & ~FN_OFF_GMEM_LOG);",
            "dispatch_async(pp_bg_queue(), ^{",
            "ns_tmp = ns_copy_tex(t.pixelFormat, (NSUInteger)c->r.width, (NSUInteger)c->r.height, MTLTextureUsageRenderTarget);",
            "DM_LINE(os_unfair_lock, g_once_t2t_lk, OS_UNFAIR_LOCK_INIT);",
            "once_copy_t2t_slice(cb, mt, ns_tmp, level, layer0 + (unsigned)r->zoffset + sz,",
            "id<MTLTexture> tmp = ns_copy_tex(s.pixelFormat, s.width, s.height, MTLTextureUsageRenderTarget);",
            "a.storeAction = MTLStoreActionMultisampleResolve;",
        ):
            self.assertIn(sym, src)

    def test_ns_img_1x_hdr_gate_shot_and_fx_pf(self):
        src = NVN_MTL_M.read_text(encoding="utf-8", errors="replace")
        for sym in (
            "typedef struct { uint32_t w, h, fmt; } ns_img_1x_ent;",
            "static ns_img_1x_ent g_ns_img_1x_seen[NS_IMG_1X_MAX];",
            "DM_LINE(_Atomic int, g_ns_img_1x_seen_n);",
            "if (fabsf(sc - 1.0f) > 0.01f && (b->rw || b->atom) && !(g_up_mfx_mode >= 2 && sh->up_mfx == 1))",
            '__attribute__((weak)) int dm_vi_hdr_active(void) { return 1; }',
            "if (!dm_vi_hdr_active()) return 0;",
            '@"fs_hdr_to_sdr"',
            '@"fs_rcas_hdr_to_sdr"',
            "uv[11] = hdr_to_sdr ? (src_hdr == 2 ? -1.0f : 1.0f) : present_edr_param(tex_pf, dst_pf);",
            "rpf == MTLPixelFormatRGB10A2Unorm || rpf == MTLPixelFormatBGR10A2Unorm || rpf == MTLPixelFormatBGR10_XR",
            "rpf == MTLPixelFormatRGBA16Float",
            "d.outputTextureFormat = MTLPixelFormatBGRA8Unorm;",
            "fg_vel_scale(&vsx, &vsy);",
            "tsc.motionVectorScaleX = vsx; tsc.motionVectorScaleY = vsy;",
        ):
            self.assertIn(sym, src)

    def test_a20_compute_queue_dirty_and_pslab_fixes(self):
        copy_src = COPY_METAL.read_text(encoding="utf-8")
        self.assertIn("static inline half3 copy_rcas_tm_h(half3 c)", copy_src)
        self.assertIn("half3 mn4_m = min(min(bm, dm), min(fm, hm))", copy_src)

        mtl_src = NVN_MTL_M.read_text(encoding="utf-8", errors="replace")
        self.assertNotIn("threadsPerThreadgroup:MTLSizeMake(16, 16, 1)", mtl_src.split("static int up_mfx_single_pass")[1].split("// ---------- Sharpening")[0])
        self.assertIn("threadsPerThreadgroup:MTLSizeMake(16, 8, 1)", mtl_src)

        q_src = QUEUE_INC.read_text(encoding="utf-8", errors="replace")
        self.assertIn("if (j->objects.cap > 0 && j->objects.cap <= 256)", q_src)
        self.assertIn("nvn_hm_clear(&j->objects, NULL);", q_src)

        dirty_src = DIRTY_C.read_text(encoding="utf-8", errors="replace")
        self.assertIn('__asm__ volatile("mrs %0, S3_3_C14_C0_6" : "=r"(v) : : "memory");', dirty_src)
        self.assertNotIn("vcgtq_s64", dirty_src)

        romfs_src = ROMFS_IMAGE_H.read_text(encoding="utf-8", errors="replace")
        self.assertIn("_Atomic int msl_slab_fd;", romfs_src)

        msl_src = MSL_IMAGE_H.read_text(encoding="utf-8", errors="replace")
        self.assertIn("atomic_compare_exchange_strong_explicit(&m->msl_slab_fd", msl_src)
        m_dir = re.search(r"msl_pslab_cache_dir\([^)]*\)\s*\{(.+?)\n\}", msl_src, re.S)
        assert m_dir is not None
        dir_body = m_dir.group(1)
        self.assertLess(dir_body.find('getenv("HOME")'), dir_body.find('getenv("TMPDIR")'))


@unittest.skipUnless(sys.platform == "darwin", "Metal 4 GPU tests require macOS Apple Silicon")
class TestW48NdsrFullNativeDarwin(unittest.TestCase):
    def test_copy_metal_kernels_and_bench(self):
        with tempfile.TemporaryDirectory(prefix="w48_copy_") as td:
            td_path = Path(td)
            src_m = td_path / "t_w48_copy.m"
            exe = td_path / "t_w48_copy"
            src_m.write_bytes(COPY_GPU_HARNESS_M.encode("utf-8"))
            cmd = [
                "clang", "-O2", "-g", "-Wall", "-Wno-unused-function", "-fobjc-arc",
                f"-I{GFX_TESTS_DIR}",
                "-o", str(exe),
                str(src_m),
                "-framework", "Metal",
                "-framework", "MetalFX",
                "-framework", "Foundation",
            ]
            comp = subprocess.run(cmd, capture_output=True, text=True)
            self.assertEqual(comp.returncode, 0, f"Compile failed:\n{comp.stderr}")

            env_val = dict(os.environ, MTL_DEBUG_LAYER="1")
            res_val = subprocess.run([str(exe), str(COPY_METAL)], capture_output=True, text=True, env=env_val)
            if res_val.returncode == 2:
                self.skipTest(res_val.stdout.strip() or "No Metal 4 device")
            if res_val.stdout:
                sys.stdout.write("\n[copy.metal MTL_DEBUG_LAYER=1]\n" + res_val.stdout)
                sys.stdout.flush()
            self.assertEqual(res_val.returncode, 0, f"Validation failed:\nSTDOUT:\n{res_val.stdout}\nSTDERR:\n{res_val.stderr}")
            self.assertIn("0 failed", res_val.stdout)

            env_bench = dict(os.environ)
            env_bench.pop("MTL_DEBUG_LAYER", None)
            res_bench = subprocess.run([str(exe), str(COPY_METAL), "--bench"], capture_output=True, text=True, env=env_bench)
            if res_bench.returncode == 2:
                self.skipTest(res_bench.stdout.strip() or "No MetalFX spatial scaler")
            if res_bench.stdout:
                sys.stdout.write("\n[copy.metal GPU bench]\n" + res_bench.stdout)
                sys.stdout.flush()
            self.assertEqual(res_bench.returncode, 0, f"Bench failed:\nSTDOUT:\n{res_bench.stdout}\nSTDERR:\n{res_bench.stderr}")
            self.assertIn("0 failed", res_bench.stdout)

    def test_ndsr_integration_metal4(self):
        game = os.environ.get("GAME") or os.environ.get("DM_GAME") or "0400486024DEC000"
        env = dict(os.environ, GAME=game)
        subprocess.run(["make", "-s", "-C", str(HOST_DIR), "game_profile", "host_msl", f"GAME={game}"], check=True, env=env)
        subprocess.run(["make", "-s", "-C", str(GFX_TESTS_DIR), "zstddeclib.o", f"GAME={game}"], check=True, env=env)

        game_h_dir = HOST_DIR / "gen" / game
        msl_h_dir = HOST_DIR / "gen" / "msl-macosx"
        zstd_obj = GFX_TESTS_DIR / "zstddeclib.o"

        gfx_srcs = []
        for pat in ("*.c", "*.m", "*.S"):
            for p in sorted(NVN_DIR.glob(pat)):
                if p.name in ("hle_nvn.c", "nvn_mtl.m"):
                    continue
                gfx_srcs.append(str(p))
            for p in sorted(TEX_DIR.glob(pat)):
                gfx_srcs.append(str(p))

        with tempfile.TemporaryDirectory(prefix="w48_ndsr_") as td:
            td_path = Path(td)
            src_m = td_path / "t_w48_ndsr.m"
            exe = td_path / "t_w48_ndsr"
            src_m.write_bytes(INTEGRATION_HARNESS_M.encode("utf-8"))
            cmd = [
                "clang", "-O2", "-g", "-Wall", "-Wno-unused-function", "-fobjc-arc",
                "-DDM_ZSTD=1",
                f"-I{GFX_TESTS_DIR}",
                f"-I{ZSTD_DIR}",
                f"-I{NVN_DIR / 'include'}",
                f"-I{game_h_dir}",
                f"-I{msl_h_dir}",
                "-o", str(exe),
                str(src_m),
                str(NVN_DIR / "hle_nvn.c"),
                str(HOST_DIR / "crash.c"),
                str(HOST_DIR / "hle_bigstack.c"),
                str(GFX_TESTS_DIR / "t_host_stubs.c"),
                str(zstd_obj),
                *gfx_srcs,
                "-framework", "Metal",
                "-framework", "MetalFX",
                "-framework", "Foundation",
                "-framework", "IOKit",
                "-framework", "QuartzCore",
                "-framework", "ImageIO",
                "-framework", "CoreGraphics",
                "-framework", "UniformTypeIdentifiers",
            ]
            comp = subprocess.run(cmd, capture_output=True, text=True)
            self.assertEqual(comp.returncode, 0, f"Compile failed:\n{comp.stderr}")

            env_val = dict(os.environ, MTL_DEBUG_LAYER="1")
            res = subprocess.run([str(exe)], capture_output=True, text=True, env=env_val)
            if res.returncode == 2:
                self.skipTest(res.stdout.strip() or "No Metal 4 MetalFX")
            if res.stdout:
                sys.stdout.write("\n[w48_ndsr_integration MTL_DEBUG_LAYER=1]\n" + res.stdout)
                sys.stdout.flush()
            self.assertEqual(res.returncode, 0, f"Integration harness failed:\nSTDOUT:\n{res.stdout}\nSTDERR:\n{res.stderr}")
            self.assertIn("0 failed", res.stdout)


if __name__ == "__main__":
    unittest.main()
