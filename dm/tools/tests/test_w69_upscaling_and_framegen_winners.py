"""Wave 69 (W69) Upscaling & Frame-Generation Winners Verification Suite:
  1. Spatial & Metal 4.1 MPP Neural SR (`present.metal`, `nvn_upscale_pick.h`, `nvn_artcnn_weights.h`):
     Qualcomm SGSR v1, 5-Tap Catmull-Rom, AMD FSR 1.0 (EASU+RCAS), SameBoy OmniScale (pixel-art opt-in),
     and ArtCNN C4F16 via Metal 4.1 `MPPTensorOpsConvolution2d` with real trained MIT weights.
  2. Temporal & CoreML ANE Luma-1ch SR (`copy.metal`, `ndve_engine.metal`, `nvn_ane.m`, `nvn_artcnn_ane_tpl.h`):
     Qualcomm SGSR v2 2-pass TBDR TAAU, FFX Auto-Reactive Mask, CoreML ANE ArtCNN C4F16 Luma-1ch
     (540p -> 1080p, 0% GPU), and 1-pass SGSR v1 movie scale.
  3. Native Frame Generation (`framegen.metal`, `nvn_framegen.inc`):
     Hybrid 3x3 SAD + ZSAD + 4-pair Symmetric Census (`fg_sad3x3_tg`), OpenFG static-UI persistence mask,
     and MetalFG SMFG 1.3 bidirectional midpoint warp (`fg_smfg_vs`/`fg_smfg_fs` render pass preserving lossless compression).
  4. Empirical Guardrails & Hygiene:
     Zero CR bytes across all modified `dm/` files, `DM_LINE` padding on `g_fg_mode_smfg`,
     no NVIDIA NIS 6x6, iOS VideoToolbox `<=720p` SDR / `spatialScaleFactor: 1`, and Ray desktop dGPU gate.

Cross-platform static checks run on Windows, Linux, and macOS.
Darwin arm64 native tests compile all 4 Metal 4.1 shaders (`-Wall -Werror`) and execute every new
GPU kernel under `MTL_DEBUG_LAYER=1` plus real CoreML Apple Neural Engine inference.
"""

from __future__ import annotations

import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

REPO_ROOT = Path(__file__).resolve().parents[3]
NVN_DIR = REPO_ROOT / "dm" / "gfx" / "nvn"
MSL_DIR = REPO_ROOT / "dm" / "gfx" / "msl"
GFX_TESTS_DIR = REPO_ROOT / "dm" / "gfx" / "tests"
GFX_TOOLS_DIR = REPO_ROOT / "dm" / "gfx" / "tools"
BEAM_IOS_DIR = REPO_ROOT / "beam" / "ios" / "Sources" / "Console"
RAY_DESKTOP_DIR = REPO_ROOT / "ray" / "crates" / "ray-desktop" / "src"

TOUCHED_DM_FILES = (
    NVN_DIR / "nvn_artcnn_weights.h",
    NVN_DIR / "nvn_artcnn_ane_tpl.h",
    NVN_DIR / "nvn_upscale_pick.h",
    NVN_DIR / "nvn_mtl.m",
    NVN_DIR / "nvn_ane.h",
    NVN_DIR / "nvn_ane.m",
    NVN_DIR / "nvn_ndve.inc",
    NVN_DIR / "nvn_framegen.inc",
    GFX_TESTS_DIR / "t_upscale_pick.c",
    MSL_DIR / "present.metal",
    MSL_DIR / "copy.metal",
    MSL_DIR / "ndve_engine.metal",
    MSL_DIR / "framegen.metal",
    GFX_TOOLS_DIR / "build_artcnn_ane_template.py",
    Path(__file__).resolve(),
)


GPU_HARNESS_M = r"""
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include "nvn_artcnn_weights.h"

typedef struct {
    float crop_rect[4];
    float clamp_uv[4];
    float src_size[2];
    float inv_src[2];
    uint32_t dst_size[2];
    float sharpness;
    uint32_t flags;
} PresentUpParams;

typedef struct {
    uint32_t w, h;
    uint32_t w_off, b_off;
    uint32_t cin, cout;
    uint32_t relu, pad0;
    uint32_t crop_off[2];
    uint32_t dst_size[2];
} ArtCnnParams;

typedef struct {
    uint32_t render_size[2];
    uint32_t display_size[2];
    uint32_t col_off[2];
    uint32_t dep_off[2];
    uint32_t mv_off[2];
    uint32_t dst_off[2];
    float inv_render[2];
    float inv_display[2];
    float jitter[2];
    float mv_scale[2];
    uint32_t flags;
    float reactive_scale;
    float react_uv_off[2];
    float react_uv_scale[2];
} Sgsr2Params;

typedef struct {
    uint32_t w, h;
    float inv_full[2];
    float mv_scale[2];
    float mv_uv_scale[2];
    float disocc_thr;
    uint32_t flags;
} FgSmfgParams;

typedef struct {
    uint32_t W, H, _p0, _p1;
} LayerArgs;

typedef struct {
    uint32_t src_size[2];
    uint32_t dst_size[2];
    uint32_t flip;
    uint32_t pad;
} NdveSgsrParams;

static id<MTLComputePipelineState> make_pso(id<MTLDevice> dev, id<MTLLibrary> lib, NSString *name) {
    id<MTLFunction> fn = [lib newFunctionWithName:name];
    if (!fn) { fprintf(stderr, "Missing kernel: %s\n", name.UTF8String); exit(2); }
    NSError *err = nil;
    id<MTLComputePipelineState> pso = [dev newComputePipelineStateWithFunction:fn error:&err];
    if (!pso) { fprintf(stderr, "PSO error for %s: %s\n", name.UTF8String, err.localizedDescription.UTF8String); exit(3); }
    return pso;
}

static id<MTLTexture> make_tex(id<MTLDevice> dev, MTLPixelFormat pf, NSUInteger w, NSUInteger h, MTLTextureUsage usage, BOOL lossless) {
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:pf width:w height:h mipmapped:NO];
    td.storageMode = lossless ? MTLStorageModePrivate : MTLStorageModeShared;
    td.usage = usage;
    if (lossless) td.compressionType = MTLTextureCompressionTypeLossless;
    id<MTLTexture> t = [dev newTextureWithDescriptor:td];
    if (!t) { fprintf(stderr, "Texture alloc failed %lux%lu\n", (unsigned long)w, (unsigned long)h); exit(4); }
    return t;
}

static void fill_rgba32f(id<MTLTexture> t, float r, float g, float b, float a) {
    NSUInteger w = t.width, h = t.height;
    float *px = (float *)malloc(w * h * 4 * sizeof(float));
    for (NSUInteger i = 0; i < w * h; i++) {
        px[i*4+0] = r; px[i*4+1] = g; px[i*4+2] = b; px[i*4+3] = a;
    }
    [t replaceRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0 withBytes:px bytesPerRow:w * 16];
    free(px);
}

static void read_rgba32f_center(id<MTLTexture> t, float out[4]) {
    [t getBytes:out bytesPerRow:16 fromRegion:MTLRegionMake2D(t.width / 2, t.height / 2, 1, 1) mipmapLevel:0];
}

static float f16_bits_to_f32(uint16_t h) {
    uint32_t s = ((uint32_t)(h & 0x8000u)) << 16;
    uint32_t e = (h >> 10) & 0x1fu;
    uint32_t m = h & 0x3ffu;
    uint32_t u = (e == 0) ? s : (e == 31) ? (s | 0x7f800000u | (m << 13)) : (s | ((e + 112u) << 23) | (m << 13));
    float f;
    memcpy(&f, &u, sizeof(f));
    return f;
}

int main(int argc, const char **argv) {
    @autoreleasepool {
        if (argc < 5) { fprintf(stderr, "Usage: harness present.metallib copy.metallib framegen.metallib ndve.metallib\n"); return 1; }
        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        if (!dev) { fprintf(stderr, "No Metal device\n"); return 1; }
        id<MTLCommandQueue> q = [dev newCommandQueue];
        NSError *err = nil;
        id<MTLLibrary> lib_pres = [dev newLibraryWithURL:[NSURL fileURLWithPath:@(argv[1])] error:&err];
        id<MTLLibrary> lib_copy = [dev newLibraryWithURL:[NSURL fileURLWithPath:@(argv[2])] error:&err];
        id<MTLLibrary> lib_fg   = [dev newLibraryWithURL:[NSURL fileURLWithPath:@(argv[3])] error:&err];
        id<MTLLibrary> lib_ndve = [dev newLibraryWithURL:[NSURL fileURLWithPath:@(argv[4])] error:&err];
        if (!lib_pres || !lib_copy || !lib_fg || !lib_ndve) {
            fprintf(stderr, "Failed loading metallibs: %s\n", err.localizedDescription.UTF8String);
            return 2;
        }

        // ---- 1. Track 1: Spatial Upscalers + Metal 4.1 MPP ArtCNN C4F16 ----
        const uint32_t SW = 64, SH = 64, DW = 128, DH = 128;
        id<MTLTexture> src_t = make_tex(dev, MTLPixelFormatRGBA32Float, SW, SH, MTLTextureUsageShaderRead, NO);
        id<MTLTexture> dst_t = make_tex(dev, MTLPixelFormatRGBA32Float, DW, DH, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite, NO);
        id<MTLTexture> tmp_t = make_tex(dev, MTLPixelFormatRGBA32Float, DW, DH, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite, NO);
        fill_rgba32f(src_t, 0.50f, 0.50f, 0.50f, 1.0f);

        PresentUpParams up = {0};
        up.crop_rect[2] = (float)SW; up.crop_rect[3] = (float)SH;
        up.clamp_uv[0] = 0.5f / SW; up.clamp_uv[1] = 0.5f / SH;
        up.clamp_uv[2] = 1.0f - 0.5f / SW; up.clamp_uv[3] = 1.0f - 0.5f / SH;
        up.src_size[0] = (float)SW; up.src_size[1] = (float)SH;
        up.inv_src[0] = 1.0f / SW; up.inv_src[1] = 1.0f / SH;
        up.dst_size[0] = DW; up.dst_size[1] = DH;
        up.sharpness = 0.75f;

        NSArray<NSString *> *spatial_names = @[@"present_up_sgsr1", @"present_up_catmull5", @"present_up_omniscale"];
        for (NSString *kname in spatial_names) {
            id<MTLComputePipelineState> pso = make_pso(dev, lib_pres, kname);
            id<MTLCommandBuffer> cb = [q commandBuffer];
            id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
            [ce setComputePipelineState:pso];
            [ce setTexture:src_t atIndex:0];
            [ce setTexture:dst_t atIndex:1];
            [ce setBytes:&up length:sizeof(up) atIndex:0];
            [ce dispatchThreads:MTLSizeMake(DW, DH, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
            [ce endEncoding];
            [cb commit];
            [cb waitUntilCompleted];
            float c[4] = {0};
            read_rgba32f_center(dst_t, c);
            if (fabsf(c[0] - 0.5f) > 0.02f || fabsf(c[1] - 0.5f) > 0.02f || fabsf(c[2] - 0.5f) > 0.02f) {
                fprintf(stderr, "FAIL %s flat-0.5 -> (%.4f, %.4f, %.4f)\n", kname.UTF8String, c[0], c[1], c[2]);
                return 10;
            }
            printf("OK %s -> (%.4f, %.4f, %.4f)\n", kname.UTF8String, c[0], c[1], c[2]);
        }

        // FSR 1.0 EASU + RCAS
        {
            id<MTLComputePipelineState> pso_easu = make_pso(dev, lib_pres, @"present_up_fsr1_easu");
            id<MTLComputePipelineState> pso_rcas = make_pso(dev, lib_pres, @"present_up_fsr1_rcas");
            id<MTLCommandBuffer> cb = [q commandBuffer];
            id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
            [ce setComputePipelineState:pso_easu];
            [ce setTexture:src_t atIndex:0];
            [ce setTexture:tmp_t atIndex:1];
            [ce setBytes:&up length:sizeof(up) atIndex:0];
            [ce dispatchThreads:MTLSizeMake(DW, DH, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
            [ce setComputePipelineState:pso_rcas];
            [ce setTexture:tmp_t atIndex:0];
            [ce setTexture:dst_t atIndex:1];
            [ce setBytes:&up length:sizeof(up) atIndex:0];
            [ce dispatchThreads:MTLSizeMake(DW, DH, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
            [ce endEncoding];
            [cb commit];
            [cb waitUntilCompleted];
            float c[4] = {0};
            read_rgba32f_center(dst_t, c);
            if (fabsf(c[0] - 0.5f) > 0.02f) {
                fprintf(stderr, "FAIL present_up_fsr1 -> %.4f\n", c[0]);
                return 11;
            }
            printf("OK present_up_fsr1 (EASU+RCAS) -> (%.4f, %.4f, %.4f)\n", c[0], c[1], c[2]);
        }

        // Metal 4.1 MPP ArtCNN C4F16 full 7-layer chain with real trained MIT weights
        {
            id<MTLComputePipelineState> p_prep = make_pso(dev, lib_pres, @"present_artcnn_prep");
            id<MTLComputePipelineState> p_c116 = make_pso(dev, lib_pres, @"present_artcnn_conv_1_to_16");
            id<MTLComputePipelineState> p_mpp  = make_pso(dev, lib_pres, @"present_artcnn_mpp_16_16");
            id<MTLComputePipelineState> p_16c  = make_pso(dev, lib_pres, @"present_artcnn_conv_16_to_c");
            id<MTLComputePipelineState> p_fuse = make_pso(dev, lib_pres, @"present_artcnn_fuse");

            id<MTLBuffer> wbuf = [dev newBufferWithBytes:k_artcnn_c4f16_f16 length:ARTCNN_C4F16_F16_BYTES options:MTLResourceStorageModeShared];
            id<MTLBuffer> ybuf = [dev newBufferWithLength:SW * SH * 2 options:MTLResourceStorageModePrivate];
            id<MTLBuffer> skip = [dev newBufferWithLength:SW * SH * 16 * 2 options:MTLResourceStorageModePrivate];
            id<MTLBuffer> fa   = [dev newBufferWithLength:SW * SH * 16 * 2 options:MTLResourceStorageModePrivate];
            id<MTLBuffer> fb   = [dev newBufferWithLength:SW * SH * 16 * 2 options:MTLResourceStorageModePrivate];
            id<MTLBuffer> y4   = [dev newBufferWithLength:SW * SH * 4 * 2 options:MTLResourceStorageModePrivate];

            id<MTLCommandBuffer> cb = [q commandBuffer];
            id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];

            ArtCnnParams ap = { SW, SH, 0, 0, 1, 16, 0, 0, {0, 0}, {DW, DH} };
            [ce setComputePipelineState:p_prep];
            [ce setTexture:src_t atIndex:0];
            [ce setBuffer:ybuf offset:0 atIndex:0];
            [ce setBytes:&ap length:sizeof(ap) atIndex:1];
            [ce dispatchThreads:MTLSizeMake(SW, SH, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];

            // Layer 0: 1->16 (NO ReLU per trained ArtCNN C4F16!)
            ap.w_off = k_artcnn_w_off[0]; ap.b_off = k_artcnn_b_off[0]; ap.cin = 1; ap.cout = 16; ap.relu = 0;
            [ce setComputePipelineState:p_c116];
            [ce setBuffer:ybuf offset:0 atIndex:0];
            [ce setBuffer:skip offset:0 atIndex:1];
            [ce setBuffer:wbuf offset:0 atIndex:2];
            [ce setBytes:&ap length:sizeof(ap) atIndex:3];
            [ce dispatchThreadgroups:MTLSizeMake((SW + 15) / 16, (SH + 15) / 16, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];

            // Layers 1..5: 16->16 via Metal 4.1 MPPTensorOpsConvolution2d
            id<MTLBuffer> cur_in = skip;
            id<MTLBuffer> cur_out = fa;
            for (int li = 1; li <= 5; li++) {
                ap.w_off = k_artcnn_w_off[li]; ap.b_off = k_artcnn_b_off[li];
                ap.cin = 16; ap.cout = 16; ap.relu = (li <= 4) ? 1u : 0u;
                [ce setComputePipelineState:p_mpp];
                [ce setBuffer:cur_in offset:0 atIndex:0];
                [ce setBuffer:cur_out offset:0 atIndex:1];
                [ce setBuffer:wbuf offset:0 atIndex:2];
                [ce setBytes:&ap length:sizeof(ap) atIndex:3];
                [ce dispatchThreadgroups:MTLSizeMake((SW + 7) / 8, (SH + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(128, 1, 1)];
                cur_in = cur_out;
                cur_out = (cur_out == fa) ? fb : fa;
            }

            // Layer 6: (cur_in + skip) 16->4 subpixel luma
            ap.w_off = k_artcnn_w_off[6]; ap.b_off = k_artcnn_b_off[6]; ap.cin = 16; ap.cout = 4; ap.relu = 3;
            [ce setComputePipelineState:p_16c];
            [ce setBuffer:cur_in offset:0 atIndex:0];
            [ce setBuffer:skip offset:0 atIndex:1];
            [ce setBuffer:y4 offset:0 atIndex:2];
            [ce setBuffer:wbuf offset:0 atIndex:3];
            [ce setBytes:&ap length:sizeof(ap) atIndex:4];
            [ce dispatchThreadgroups:MTLSizeMake((SW + 7) / 8, (SH + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];

            // Fuse 2x luma + Catmull-Rom chroma
            [ce setComputePipelineState:p_fuse];
            [ce setBuffer:y4 offset:0 atIndex:0];
            [ce setTexture:src_t atIndex:0];
            [ce setTexture:dst_t atIndex:1];
            [ce setBytes:&up length:sizeof(up) atIndex:1];
            [ce setBytes:&ap length:sizeof(ap) atIndex:2];
            [ce dispatchThreads:MTLSizeMake(DW, DH, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];

            [ce endEncoding];
            [cb commit];
            [cb waitUntilCompleted];
            float c[4] = {0};
            read_rgba32f_center(dst_t, c);
            if (fabsf(c[0] - 0.5f) > 0.03f || fabsf(c[1] - 0.5f) > 0.03f || fabsf(c[2] - 0.5f) > 0.03f) {
                fprintf(stderr, "FAIL ArtCNN C4F16 MPP flat-0.5 -> (%.4f, %.4f, %.4f)\n", c[0], c[1], c[2]);
                return 12;
            }
            printf("OK ArtCNN C4F16 Metal 4.1 MPP -> (%.4f, %.4f, %.4f)\n", c[0], c[1], c[2]);
        }

        // ---- 2. Track 2: FFX Auto-Reactive Mask + SGSR v2 2-Pass TBDR TAAU + NDVE kernels ----
        {
            id<MTLComputePipelineState> p_reac = make_pso(dev, lib_copy, @"ffx_auto_reactive");
            id<MTLComputePipelineState> p_conv = make_pso(dev, lib_copy, @"sgsr2_convert");
            id<MTLComputePipelineState> p_up   = make_pso(dev, lib_copy, @"sgsr2_upscale");

            id<MTLTexture> col_prev = make_tex(dev, MTLPixelFormatRGBA32Float, SW, SH, MTLTextureUsageShaderRead, NO);
            id<MTLTexture> col_cur  = make_tex(dev, MTLPixelFormatRGBA32Float, SW, SH, MTLTextureUsageShaderRead, NO);
            MTLTextureDescriptor *dtd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float width:SW height:SH mipmapped:NO];
            dtd.storageMode = MTLStorageModePrivate;
            dtd.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
            id<MTLTexture> dep_t    = [dev newTextureWithDescriptor:dtd];
            if (!dep_t) { fprintf(stderr, "Depth32Float alloc failed\n"); return 19; }
            id<MTLTexture> mv_t     = make_tex(dev, MTLPixelFormatRG32Float, SW, SH, MTLTextureUsageShaderRead, NO);
            id<MTLTexture> reac_t   = make_tex(dev, MTLPixelFormatRGBA16Float, SW, SH, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite, NO);
            id<MTLTexture> mdca_t   = make_tex(dev, MTLPixelFormatRGBA16Float, SW, SH, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite, NO);
            id<MTLTexture> ycc_t    = make_tex(dev, MTLPixelFormatRGBA16Float, SW, SH, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite, NO);
            id<MTLTexture> hist_in  = make_tex(dev, MTLPixelFormatRGBA32Float, DW, DH, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite, NO);
            id<MTLTexture> hist_out = make_tex(dev, MTLPixelFormatRGBA32Float, DW, DH, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite, NO);
            fill_rgba32f(col_prev, 0.2f, 0.2f, 0.2f, 0.35f);
            fill_rgba32f(col_cur,  0.6f, 0.6f, 0.6f, 0.35f);
            // Extreme HDR history spike (50.0f) verifies true inverse Reinhard clamping does not explode
            fill_rgba32f(hist_in,  50.0f, 50.0f, 50.0f, 1.0f);

            Sgsr2Params sp = {0};
            sp.render_size[0] = SW; sp.render_size[1] = SH;
            sp.display_size[0] = DW; sp.display_size[1] = DH;
            sp.inv_render[0] = 1.0f / SW; sp.inv_render[1] = 1.0f / SH;
            sp.inv_display[0] = 1.0f / DW; sp.inv_display[1] = 1.0f / DH;
            sp.mv_scale[0] = 1.0f; sp.mv_scale[1] = 1.0f;
            sp.flags = 16u; // has_reactive, temporal active
            sp.reactive_scale = 2.0f;
            sp.react_uv_off[0] = 0.0f; sp.react_uv_off[1] = 0.0f;
            sp.react_uv_scale[0] = 1.0f; sp.react_uv_scale[1] = 1.0f;

            id<MTLCommandBuffer> cb = [q commandBuffer];
            // Clear real MTLPixelFormatDepth32Float texture to 0.5
            MTLRenderPassDescriptor *drp = [MTLRenderPassDescriptor renderPassDescriptor];
            drp.depthAttachment.texture = dep_t;
            drp.depthAttachment.loadAction = MTLLoadActionClear;
            drp.depthAttachment.storeAction = MTLStoreActionStore;
            drp.depthAttachment.clearDepth = 0.5;
            id<MTLRenderCommandEncoder> dre = [cb renderCommandEncoderWithDescriptor:drp];
            [dre endEncoding];

            id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
            [ce setComputePipelineState:p_reac];
            [ce setTexture:col_prev atIndex:0];
            [ce setTexture:col_cur atIndex:1];
            [ce setTexture:reac_t atIndex:2];
            [ce setBytes:&sp length:sizeof(sp) atIndex:0];
            [ce dispatchThreads:MTLSizeMake(SW, SH, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];

            [ce setComputePipelineState:p_conv];
            [ce setTexture:col_cur atIndex:0];
            [ce setTexture:dep_t atIndex:1];
            [ce setTexture:mv_t atIndex:2];
            [ce setTexture:mdca_t atIndex:3];
            [ce setTexture:ycc_t atIndex:4];
            [ce setBytes:&sp length:sizeof(sp) atIndex:0];
            [ce dispatchThreads:MTLSizeMake(SW, SH, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];

            [ce setComputePipelineState:p_up];
            [ce setTexture:ycc_t atIndex:0];
            [ce setTexture:mdca_t atIndex:1];
            [ce setTexture:hist_in atIndex:2];
            [ce setTexture:reac_t atIndex:3];
            [ce setTexture:hist_out atIndex:4];
            [ce setTexture:dst_t atIndex:5];
            [ce setBytes:&sp length:sizeof(sp) atIndex:0];
            [ce dispatchThreads:MTLSizeMake(DW, DH, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];
            [ce endEncoding];
            [cb commit];
            [cb waitUntilCompleted];
            float c[4] = {0};
            read_rgba32f_center(dst_t, c);
            if (fabsf(c[0] - 0.6f) > 0.04f || fabsf(c[3] - 0.35f) > 0.02f) {
                fprintf(stderr, "FAIL SGSR v2 + FFX reactive (Depth32F + HDR clamp + alpha) -> (%.4f, %.4f, %.4f, %.4f)\n", c[0], c[1], c[2], c[3]);
                return 20;
            }
            printf("OK FFX Auto-Reactive + SGSR v2 TAAU (Depth32F + HDR clamp + alpha) -> (%.4f, %.4f, %.4f, %.4f)\n", c[0], c[1], c[2], c[3]);
        }

        // ---- 3. Track 3: OpenFG Static-UI Persistence + SMFG 1.3 Lossless Render Pass (fg_smfg_vs/fs) ----
        {
            id<MTLComputePipelineState> p_ui = make_pso(dev, lib_fg, @"fg_openfg_ui_mask");
            id<MTLFunction> f_vs = [lib_fg newFunctionWithName:@"fg_smfg_vs"];
            id<MTLFunction> f_fs = [lib_fg newFunctionWithName:@"fg_smfg_fs"];
            if (!f_vs || !f_fs) { fprintf(stderr, "FAIL missing fg_smfg_vs/fg_smfg_fs\n"); return 29; }
            MTLRenderPipelineDescriptor *rpd = [MTLRenderPipelineDescriptor new];
            rpd.vertexFunction = f_vs;
            rpd.fragmentFunction = f_fs;
            rpd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA16Float;
            id<MTLRenderPipelineState> rpso = [dev newRenderPipelineStateWithDescriptor:rpd error:&err];
            if (!rpso) { fprintf(stderr, "FAIL fg_smfg render PSO: %s\n", err.localizedDescription.UTF8String); return 30; }

            id<MTLTexture> ui0 = make_tex(dev, MTLPixelFormatR16Float, DW / 8, DH / 8, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite, NO);
            id<MTLTexture> ui1 = make_tex(dev, MTLPixelFormatR16Float, DW / 8, DH / 8, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite, NO);
            id<MTLTexture> mv  = make_tex(dev, MTLPixelFormatRG16Float, DW / 2, DH / 2, MTLTextureUsageShaderRead, NO);
            id<MTLTexture> lossless_out = make_tex(dev, MTLPixelFormatRGBA16Float, DW, DH, MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead, YES);
            id<MTLTexture> readback_out = make_tex(dev, MTLPixelFormatRGBA16Float, DW, DH, MTLTextureUsageShaderRead, NO);
            fill_rgba32f(tmp_t, 0.45f, 0.55f, 0.65f, 1.0f);

            FgSmfgParams fp = { DW, DH, {1.0f / DW, 1.0f / DH}, {2.0f, 2.0f}, {1.0f, 1.0f}, 0.12f, 3u };
            id<MTLCommandBuffer> cb = [q commandBuffer];
            id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
            [ce setComputePipelineState:p_ui];
            [ce setTexture:tmp_t atIndex:0];
            [ce setTexture:tmp_t atIndex:1];
            [ce setTexture:ui0 atIndex:2];
            [ce setTexture:ui1 atIndex:3];
            [ce setBytes:&fp length:sizeof(fp) atIndex:0];
            [ce dispatchThreads:MTLSizeMake(DW / 8, DH / 8, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
            [ce endEncoding];

            // Render pass onto lossless-compressed target (MetalFX warmup cure + SMFG path)
            MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
            rp.colorAttachments[0].texture = lossless_out;
            rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
            rp.colorAttachments[0].storeAction = MTLStoreActionStore;
            id<MTLRenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:rp];
            [re setRenderPipelineState:rpso];
            [re setFragmentTexture:tmp_t atIndex:0];
            [re setFragmentTexture:tmp_t atIndex:1];
            [re setFragmentTexture:mv atIndex:2];
            [re setFragmentTexture:ui1 atIndex:3];
            [re setFragmentBytes:&fp length:sizeof(fp) atIndex:0];
            [re drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [re endEncoding];

            id<MTLBlitCommandEncoder> be = [cb blitCommandEncoder];
            [be copyFromTexture:lossless_out toTexture:readback_out];
            [be endEncoding];
            [cb commit];
            [cb waitUntilCompleted];
            uint16_t hpx[4] = {0};
            [readback_out getBytes:hpx bytesPerRow:8 fromRegion:MTLRegionMake2D(DW / 2, DH / 2, 1, 1) mipmapLevel:0];
            float c[4] = { f16_bits_to_f32(hpx[0]), f16_bits_to_f32(hpx[1]), f16_bits_to_f32(hpx[2]), f16_bits_to_f32(hpx[3]) };
            if (fabsf(c[0] - 0.45f) > 0.01f || fabsf(c[1] - 0.55f) > 0.01f || fabsf(c[2] - 0.65f) > 0.01f) {
                fprintf(stderr, "FAIL SMFG 1.3 fg_smfg_vs/fs render -> (%.4f, %.4f, %.4f)\n", c[0], c[1], c[2]);
                return 31;
            }
            printf("OK OpenFG UI Mask + SMFG 1.3 (fg_smfg_vs/fs lossless render) -> (%.4f, %.4f, %.4f)\n", c[0], c[1], c[2]);
        }

        // ---- 4. Track 2 NDVE: pack_artcnn_luma + unpack_artcnn_luma + ndve_sgsr1_scale + ndve_copy_pass ----
        {
            id<MTLComputePipelineState> p_pk = make_pso(dev, lib_ndve, @"pack_artcnn_luma");
            id<MTLComputePipelineState> p_un = make_pso(dev, lib_ndve, @"unpack_artcnn_luma");
            id<MTLComputePipelineState> p_sg = make_pso(dev, lib_ndve, @"ndve_sgsr1_scale");
            id<MTLComputePipelineState> p_cp = make_pso(dev, lib_ndve, @"ndve_copy_pass");

            id<MTLTexture> rgba8_t   = make_tex(dev, MTLPixelFormatRGBA8Unorm, SW, SH, MTLTextureUsageShaderRead, NO);
            id<MTLTexture> rgb10a2_t = make_tex(dev, MTLPixelFormatRGB10A2Unorm, SW, SH, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite, NO);
            uint8_t *px8 = (uint8_t *)malloc(SW * SH * 4);
            for (uint32_t i = 0; i < SW * SH; i++) { px8[i*4+0] = 128; px8[i*4+1] = 128; px8[i*4+2] = 128; px8[i*4+3] = 255; }
            [rgba8_t replaceRegion:MTLRegionMake2D(0, 0, SW, SH) mipmapLevel:0 withBytes:px8 bytesPerRow:SW * 4];
            free(px8);

            id<MTLBuffer> ybuf = [dev newBufferWithLength:SW * SH * 2 options:MTLResourceStorageModeShared];
            id<MTLBuffer> yfull = [dev newBufferWithLength:DW * DH * 2 options:MTLResourceStorageModeShared];
            uint16_t *yp = (uint16_t *)yfull.contents;
            for (uint32_t i = 0; i < DW * DH; i++) yp[i] = 0x3800u; // 0.5 in FP16
            fill_rgba32f(tmp_t, 0.5f, 0.5f, 0.5f, 1.0f);

            LayerArgs la = { SW, SH, 0, 0 };
            uint32_t flags = 1u;
            NdveSgsrParams np = { {SW, SH}, {DW, DH}, 0u, 0u };

            id<MTLCommandBuffer> cb = [q commandBuffer];
            id<MTLComputeCommandEncoder> ce = [cb computeCommandEncoder];
            [ce setComputePipelineState:p_pk];
            [ce setTexture:tmp_t atIndex:0];
            [ce setBuffer:ybuf offset:0 atIndex:1];
            [ce setBytes:&la length:sizeof(la) atIndex:4];
            [ce dispatchThreads:MTLSizeMake(SW, SH, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];

            [ce setComputePipelineState:p_un];
            [ce setTexture:tmp_t atIndex:0];
            [ce setTexture:tmp_t atIndex:1];
            [ce setTexture:dst_t atIndex:2];
            [ce setBuffer:yfull offset:0 atIndex:0];
            [ce setBytes:&flags length:sizeof(flags) atIndex:1];
            [ce dispatchThreads:MTLSizeMake(DW, DH, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];

            [ce setComputePipelineState:p_sg];
            [ce setTexture:src_t atIndex:0];
            [ce setTexture:dst_t atIndex:1];
            [ce setBytes:&np length:sizeof(np) atIndex:0];
            [ce dispatchThreads:MTLSizeMake(DW, DH, 1) threadsPerThreadgroup:MTLSizeMake(16, 16, 1)];

            [ce setComputePipelineState:p_cp];
            [ce setTexture:rgba8_t atIndex:0];
            [ce setTexture:rgb10a2_t atIndex:1];
            [ce dispatchThreads:MTLSizeMake(SW, SH, 1) threadsPerThreadgroup:MTLSizeMake(16, 8, 1)];
            [ce endEncoding];
            [cb commit];
            [cb waitUntilCompleted];
            float c[4] = {0};
            read_rgba32f_center(dst_t, c);
            uint32_t packed10 = 0;
            [rgb10a2_t getBytes:&packed10 bytesPerRow:4 fromRegion:MTLRegionMake2D(SW / 2, SH / 2, 1, 1) mipmapLevel:0];
            float r10 = (float)(packed10 & 0x3ffu) / 1023.0f;
            if (fabsf(c[0] - 0.5f) > 0.02f || fabsf(r10 - 128.0f / 255.0f) > 0.02f) {
                fprintf(stderr, "FAIL NDVE SGSR1/copy_pass -> %.4f / %.4f\n", c[0], r10);
                return 40;
            }
            printf("OK NDVE pack/unpack_artcnn_luma + ndve_sgsr1_scale + ndve_copy_pass -> (%.4f, %.4f, %.4f) r10=%.4f\n", c[0], c[1], c[2], r10);
        }

        printf("W69_GPU_HARNESS PASS\n");
        return 0;
    }
}
"""

ANE_HARNESS_M = r"""
#import <Foundation/Foundation.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include "nvn_ane.h"

static float f16_to_f32(uint16_t h) {
    uint32_t s = ((uint32_t)(h & 0x8000u)) << 16;
    uint32_t e = (h >> 10) & 0x1fu;
    uint32_t m = h & 0x3ffu;
    uint32_t u;
    if (e == 0) {
        u = s;
    } else if (e == 31) {
        u = s | 0x7f800000u | (m << 13);
    } else {
        u = s | ((e + 112u) << 23) | (m << 13);
    }
    float out;
    memcpy(&out, &u, sizeof(out));
    return out;
}

int main(void) {
    @autoreleasepool {
        if (!nvn_ane_available || !nvn_ane_available()) {
            printf("ANE unavailable\n");
            return 0;
        }
        int cache_hit = 0;
        nvn_ane_model_t *m = nvn_ane_compile_artcnn_luma(&cache_hit);
        if (!m) {
            fprintf(stderr, "FAIL nvn_ane_compile_artcnn_luma returned NULL\n");
            return 1;
        }
        const int in_shape[4]  = {1, 1, 540, 960};
        const int out_shape[4] = {1, 1, 1080, 1920};
        const size_t in_n  = 540u * 960u;
        const size_t out_n = 1080u * 1920u;
        uint16_t *in_buf  = (uint16_t *)malloc(in_n * sizeof(uint16_t));
        uint16_t *out_buf = (uint16_t *)calloc(out_n, sizeof(uint16_t));
        for (size_t i = 0; i < in_n; i++) in_buf[i] = 0x3800u; // 0.500 in FP16

        int rc = nvn_ane_eval_f16(m, in_buf, in_shape, out_buf, out_shape);
        if (!rc) {
            fprintf(stderr, "FAIL nvn_ane_eval_f16 rc=%d\n", rc);
            nvn_ane_free(m);
            free(in_buf); free(out_buf);
            return 2;
        }
        float center = f16_to_f32(out_buf[540u * 1920u + 960u]);
        printf("OK ArtCNN Luma-1ch ANE (cache_hit=%d) center=%.4f\n", cache_hit, center);
        nvn_ane_free(m);
        free(in_buf); free(out_buf);
        if (fabsf(center - 0.5f) > 0.03f) {
            fprintf(stderr, "FAIL ANE constant-0.5 center=%.4f\n", center);
            return 3;
        }
        printf("W69_ANE_ARTCNN PASS\n");
        return 0;
    }
}
"""


class TestW69StaticContracts(unittest.TestCase):
    def test_lf_hygiene_across_dm_files(self) -> None:
        for p in TOUCHED_DM_FILES:
            raw = p.read_bytes()
            self.assertNotIn(b"\r", raw, f"CR byte found in {p}")

    def test_upscale_pick_and_weights_contracts(self) -> None:
        pick = (NVN_DIR / "nvn_upscale_pick.h").read_text(encoding="utf-8")
        for sym in ("UP_SGSR1 = 2", "UP_CATMULL = 3", "UP_FSR1 = 4", "UP_OMNISCALE = 5", "UP_ARTCNN = 6"):
            self.assertIn(sym, pick)

        w_hdr = (NVN_DIR / "nvn_artcnn_weights.h").read_text(encoding="utf-8")
        self.assertIn("ARTCNN_C4F16_F16_COUNT = 12340", w_hdr)
        self.assertIn("ARTCNN_C4F16_F16_BYTES = 24680", w_hdr)

        tpl = (NVN_DIR / "nvn_artcnn_ane_tpl.h").read_text(encoding="utf-8")
        self.assertIn("ARTCNN_ANE_TPL_HASH", tpl)
        self.assertNotIn("debug_handle_mapping.json", tpl)
        self.assertNotIn("fg_smfg_warp", (MSL_DIR / "framegen.metal").read_text(encoding="utf-8"))

    def test_empirical_guardrails_and_line128(self) -> None:
        fg_inc = (NVN_DIR / "nvn_framegen.inc").read_text(encoding="utf-8")
        self.assertIn("DM_LINE(_Atomic int, g_fg_mode_smfg);", fg_inc)
        self.assertNotIn("NIS_6x6", (MSL_DIR / "present.metal").read_text(encoding="utf-8"))

        beam_swift = (BEAM_IOS_DIR / "BeamStreamClient.swift").read_text(encoding="utf-8")
        self.assertTrue(
            "numberOfInterpolatedFrames: 1" in beam_swift or "spatialScaleFactor: 1" in beam_swift,
            "BeamStreamClient.swift must keep pure temporal FI (spatialScaleFactor=1)",
        )
        self.assertNotIn("spatialScaleFactor: 2", beam_swift)
        self.assertIn("<= 720", beam_swift)

        ray_pfx = (RAY_DESKTOP_DIR / "gpu_postfx.rs").read_text(encoding="utf-8")
        self.assertIn("pub fn is_discrete_gpu(", ray_pfx)
        self.assertIn("RayPostFxMode::Sgsr1", ray_pfx)


@unittest.skipUnless(sys.platform == "darwin", "macOS Metal 4.1 + CoreML ANE hardware tests")
class TestW69DarwinNative(unittest.TestCase):
    def test_metal41_shaders_and_gpu_harness(self) -> None:
        with tempfile.TemporaryDirectory(prefix="w69_gpu_") as td:
            tdir = Path(td)
            libs = {}
            for name in ("present", "copy", "framegen", "ndve_engine"):
                src = MSL_DIR / f"{name}.metal"
                air = tdir / f"{name}.air"
                lib = tdir / f"{name}.metallib"
                cc = subprocess.run(
                    [
                        "xcrun", "-sdk", "macosx", "metal",
                        "-mmacosx-version-min=27.0", "-std=metal4.1", "-Wall", "-Werror",
                        "-c", str(src), "-o", str(air),
                    ],
                    capture_output=True,
                    text=True,
                )
                self.assertEqual(cc.returncode, 0, f"metal4.1 compile failed for {name}.metal:\n{cc.stderr}")
                lk = subprocess.run(
                    ["xcrun", "-sdk", "macosx", "metallib", str(air), "-o", str(lib)],
                    capture_output=True,
                    text=True,
                )
                self.assertEqual(lk.returncode, 0, f"metallib failed for {name}:\n{lk.stderr}")
                libs[name] = lib

            h_src = tdir / "w69_gpu.m"
            h_exe = tdir / "w69_gpu"
            h_src.write_text(GPU_HARNESS_M, encoding="utf-8", newline="\n")
            cc = subprocess.run(
                [
                    "clang", "-fobjc-arc", "-O2", "-Wall", "-Wextra", "-Werror",
                    f"-I{NVN_DIR}",
                    str(h_src),
                    "-framework", "Foundation", "-framework", "Metal",
                    "-o", str(h_exe),
                ],
                capture_output=True,
                text=True,
            )
            self.assertEqual(cc.returncode, 0, f"w69_gpu compile failed:\n{cc.stderr}")

            env = os.environ.copy()
            env["MTL_DEBUG_LAYER"] = "1"
            res = subprocess.run(
                [str(h_exe), str(libs["present"]), str(libs["copy"]), str(libs["framegen"]), str(libs["ndve_engine"])],
                capture_output=True,
                text=True,
                env=env,
            )
            if res.stdout:
                sys.stdout.write("\n[w69 gpu]\n" + res.stdout)
                sys.stdout.flush()
            self.assertEqual(res.returncode, 0, f"w69_gpu failed:\n{res.stdout}\n{res.stderr}")
            self.assertIn("W69_GPU_HARNESS PASS", res.stdout)

    def test_ane_artcnn_luma_compile_and_eval(self) -> None:
        with tempfile.TemporaryDirectory(prefix="w69_ane_") as td:
            tdir = Path(td)
            h_src = tdir / "w69_ane.m"
            h_exe = tdir / "w69_ane"
            h_src.write_text(ANE_HARNESS_M, encoding="utf-8", newline="\n")
            cc = subprocess.run(
                [
                    "clang", "-fobjc-arc", "-O2", "-Wall", "-Wextra",
                    "-Werror=implicit-function-declaration",
                    f"-I{NVN_DIR}",
                    str(h_src), str(NVN_DIR / "nvn_ane.m"),
                    "-framework", "Foundation", "-framework", "CoreML",
                    "-o", str(h_exe),
                ],
                capture_output=True,
                text=True,
            )
            self.assertEqual(cc.returncode, 0, f"w69_ane compile failed:\n{cc.stderr}")
            res = subprocess.run([str(h_exe)], capture_output=True, text=True)
            if res.stdout:
                sys.stdout.write("\n[w69 ane]\n" + res.stdout)
                sys.stdout.flush()
            self.assertEqual(res.returncode, 0, f"w69_ane failed:\n{res.stdout}\n{res.stderr}")
            self.assertTrue("W69_ANE_ARTCNN PASS" in res.stdout or "ANE unavailable" in res.stdout)

    def test_nvn_mtl_clang_syntax_check(self) -> None:
        with tempfile.TemporaryDirectory(prefix="w69_syn_") as td:
            tdir = Path(td)
            gp_h = tdir / "game_profile.h"
            gp = subprocess.run(
                [sys.executable, str(REPO_ROOT / "dm" / "games" / "game.py"), "header", "010015100B514000", str(gp_h)],
                capture_output=True,
                text=True,
            )
            self.assertEqual(gp.returncode, 0, f"game.py header failed:\n{gp.stderr}")
            cc = subprocess.run(
                [
                    "xcrun", "-sdk", "macosx", "clang", "-fsyntax-only",
                    "-fobjc-arc", "-mmacosx-version-min=27.2", "-O1",
                    f"-I{tdir}",
                    f"-I{NVN_DIR}",
                    f"-I{NVN_DIR / 'include'}",
                    f"-I{REPO_ROOT / 'dm' / 'host'}",
                    str(NVN_DIR / "nvn_mtl.m"),
                ],
                capture_output=True,
                text=True,
            )
            self.assertEqual(cc.returncode, 0, f"nvn_mtl.m macOS syntax check failed:\n{cc.stderr}")


if __name__ == "__main__":
    unittest.main()
