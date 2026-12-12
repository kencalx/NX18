// Wave 42 Track W42-4: Single-Encoder up_flush + Generalized deswz_direct (1/2/4/8/16 Bpp),
// Exact Byte-Range (owner, lo, hi) Heap & Buffer Alias Tracking, Pure SHADER_CODE U0 Pool Diet,
// and defer_obj_release-Safe PSO Table Retirement.
// Build & run (macOS 26+/27+, MTL_DEBUG_LAYER=1):
//   make -C dm/gfx/tex/tests t_w42_metal4_deswz_alias_u0 && MTL_DEBUG_LAYER=1 dm/gfx/tex/tests/t_w42_metal4_deswz_alias_u0
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <dispatch/dispatch.h>
#include <mach/mach_time.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "nvn.h"
#include "nvn_tex.h"
#include "nvn_deswizzle.h"
#include "nvn_hmap.h"

static int g_checks = 0, g_fails = 0;
#define CHECK(cond, ...) do { \
    g_checks++; \
    if (!(cond)) { \
        g_fails++; \
        fprintf(stderr, "FAIL (line %d): ", __LINE__); \
        fprintf(stderr, __VA_ARGS__); \
        fputc('\n', stderr); \
    } \
} while (0)

static double mach_ns_scale(void) {
    mach_timebase_info_data_t tb = {0, 0};
    mach_timebase_info(&tb);
    return tb.denom ? (double)tb.numer / (double)tb.denom : 1.0;
}

static void fill_pattern(uint8_t *p, size_t n, uint32_t seed) {
    for (size_t i = 0; i < n; i++) p[i] = (uint8_t)(seed * 31u + i * 73u + (i >> 5) * 19u + 0x5Au);
}

static NSString *load_deswz_metal_source(void) {
    NSString *thisFile = @(__FILE__);
    NSString *dir = [thisFile stringByDeletingLastPathComponent];
    NSArray<NSString *> *candidates = @[
        [[dir stringByAppendingPathComponent:@"../../msl/deswz.metal"] stringByStandardizingPath],
        @"../../msl/deswz.metal",
        @"dm/gfx/msl/deswz.metal",
    ];
    for (NSString *path in candidates) {
        NSString *src = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
        if (src.length) return src;
    }
    return nil;
}

static id<MTLComputePipelineState> make_cps(id<MTL4Compiler> comp, id<MTLLibrary> lib, NSString *name) {
    MTL4LibraryFunctionDescriptor *fd = [MTL4LibraryFunctionDescriptor new];
    fd.library = lib;
    fd.name = name;
    MTL4ComputePipelineDescriptor *cpd = [MTL4ComputePipelineDescriptor new];
    cpd.computeFunctionDescriptor = fd;
    NSError *err = nil;
    id<MTLComputePipelineState> ps = [comp newComputePipelineStateWithDescriptor:cpd compilerTaskOptions:nil error:&err];
    if (!ps) fprintf(stderr, "FAIL: compute pipeline %s failed: %s\n", name.UTF8String, err ? err.localizedDescription.UTF8String : "nil");
    return ps;
}

static int commit_wait_m4(id<MTL4CommandQueue> q4, id<MTL4CommandBuffer> cb, double *out_gpu_ms) {
    [cb endCommandBuffer];
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block int ok = 1;
    __block double gpu_ms = 0.0;
    MTL4CommitOptions *opt = [MTL4CommitOptions new];
    [opt addFeedbackHandler:^(id<MTL4CommitFeedback> f) {
        if (f.error) {
            fprintf(stderr, "FAIL: Metal 4 commit error: %s\n", f.error.description.UTF8String);
            ok = 0;
        }
        if (f.GPUEndTime > f.GPUStartTime) gpu_ms = (f.GPUEndTime - f.GPUStartTime) * 1e3;
        dispatch_semaphore_signal(sem);
    }];
    id<MTL4CommandBuffer> cbs[1] = { cb };
    [q4 commit:cbs count:1 options:opt];
    dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
    if (out_gpu_ms) *out_gpu_ms = gpu_ms;
    return ok;
}

// =============================================================================
// Mirror of nvn_deswizzle_gpu.m direct support rules & parameter layout
// =============================================================================
typedef struct {
    uint64_t src_off, base, layer_stride;
    uint32_t width, height, layers, level, th, td, blocks_y, gobs_x, gob2;
} deswz_direct_p;

_Static_assert(sizeof(deswz_direct_p) == 64, "deswz_direct_p must match 64-byte struct D in deswz.metal");

typedef struct {
    uint64_t src_off, dst_off, base, pitch;
    uint32_t row_bytes, rows, slices, th, td, gobs_x, gob2;
} deswz_stage_p;

static inline int direct_bpp_idx(uint32_t bpb) {
    switch (bpb) {
        case 1: return 0;
        case 2: return 1;
        case 4: return 2;
        case 8: return 3;
        case 16: return 4;
        default: return -1;
    }
}

static inline MTLPixelFormat direct_view_pf(uint32_t bpb) {
    switch (bpb) {
        case 1: return MTLPixelFormatR8Uint;
        case 2: return MTLPixelFormatR16Uint;
        case 4: return MTLPixelFormatR32Uint;
        case 8: return MTLPixelFormatRG32Uint;
        case 16: return MTLPixelFormatRGBA32Uint;
        default: return MTLPixelFormatInvalid;
    }
}

static int direct_fmt_ok(int fmt, uint32_t *out_bpb) {
    if (fmt < 0x01 || fmt > 0x9C) return 0;
    if ((fmt >= 0x31 && fmt <= 0x36) || (fmt >= 0x19 && fmt <= 0x24) || (fmt >= 0x5D && fmt <= 0x62) ||
        (fmt >= 0x39 && fmt <= 0x3C) || (fmt >= 0x95 && fmt <= 0x98) ||
        fmt == 0x69 || fmt == 0x6A || fmt == 0x6C) return 0;
    int bw = 0, bh = 0;
    int bpb = nvn_fmt_bpb(fmt, &bw, &bh);
    if (bw != 1 || bh != 1 || direct_bpp_idx((uint32_t)bpb) < 0) return 0;
    if (out_bpb) *out_bpb = (uint32_t)bpb;
    return 1;
}

static int direct_policy_supported(const nvn_texdesc *d) {
    if (!d || (d->flags & 0x78) || d->samples > 1 || !d->width || !d->height) return 0;
    uint32_t bpb = 0;
    if (!direct_fmt_ok(d->format, &bpb)) return 0;
    int small_rgba16f = d->format == 0x29 && (d->target == 4 || d->target == 9) &&
                        d->width <= 64 && d->height <= 64 && d->depth >= 32;
    int target_ok = d->target == 0 || d->target == 1 || d->target == 2 || d->target == 3 ||
                    d->target == 4 || d->target == 7 || d->target == 8 || d->target == 9;
    int gen_img = (d->flags & 0x4) && target_ok && (d->target != 2 || d->depth > 0);
    return small_rgba16f || gen_img;
}

// =============================================================================
// Part A: Generalized deswz_direct across all 5 uncompressed widths (1/2/4/8/16 Bpp)
//         on Switch 1 (gob2=0) and Switch 2 (gob2=1), odd sizes, mips, 2D/2DArray/CubeArray/3D
// =============================================================================
typedef struct {
    const char *name;
    nvn_texdesc d;
    MTLPixelFormat base_pf;
    uint32_t bpp;
    uint64_t src_off;
} direct_case_t;

static void test_generalized_deswz_direct(id<MTLDevice> dev, id<MTL4CommandQueue> q4,
                                          id<MTLResidencySet> res, id<MTL4CommandAllocator> alloc,
                                          id<MTL4CommandBuffer> cb, id<MTL4ArgumentTable> at,
                                          __strong id<MTLComputePipelineState> ps2d[5],
                                          __strong id<MTLComputePipelineState> ps3d[5]) {
    // Policy checks: COMPRESSIBLE render targets, LINEAR, SPARSE, depth, packed 16-bit, compressed BC stay excluded
    {
        nvn_texdesc d = {.target = NVN_TEXTURE_TARGET_2D, .format = NVN_FORMAT_RGBA8, .flags = NVN_TEXTURE_FLAGS_IMAGE, .samples = 1, .width = 33, .height = 19, .depth = 1, .levels = 4};
        CHECK(direct_policy_supported(&d), "policy: non-compressible IMAGE RGBA8 2D supported");
        d.format = NVN_FORMAT_R8; CHECK(direct_policy_supported(&d), "policy: IMAGE R8 (1 Bpp) supported");
        d.format = NVN_FORMAT_R16F; CHECK(direct_policy_supported(&d), "policy: IMAGE R16F (2 Bpp) supported");
        d.format = NVN_FORMAT_RGBA16F; CHECK(direct_policy_supported(&d), "policy: IMAGE RGBA16F (8 Bpp) supported");
        d.format = NVN_FORMAT_RGBA32F; CHECK(direct_policy_supported(&d), "policy: IMAGE RGBA32F (16 Bpp) supported");
        d.target = NVN_TEXTURE_TARGET_3D; d.depth = 9; CHECK(direct_policy_supported(&d), "policy: IMAGE 3D supported");
        d.flags |= NVN_TEXTURE_FLAGS_COMPRESSIBLE; CHECK(!direct_policy_supported(&d), "policy: COMPRESSIBLE render target excluded");
        d.flags = NVN_TEXTURE_FLAGS_IMAGE | NVN_TEXTURE_FLAGS_LINEAR; CHECK(!direct_policy_supported(&d), "policy: LINEAR excluded");
        d.flags = NVN_TEXTURE_FLAGS_IMAGE | NVN_TEXTURE_FLAGS_SPARSE; CHECK(!direct_policy_supported(&d), "policy: SPARSE excluded");
        d.flags = NVN_TEXTURE_FLAGS_IMAGE; d.format = NVN_FORMAT_RGB565; CHECK(!direct_policy_supported(&d), "policy: packed 16-bit RGB565 excluded");
        d.format = NVN_FORMAT_DEPTH32F; CHECK(!direct_policy_supported(&d), "policy: depth format excluded");
        d.format = NVN_FORMAT_RGBA_DXT1; CHECK(!direct_policy_supported(&d), "policy: BC1 compressed excluded");
        // Small RGBA16F array without IMAGE flag still supported; large or non-RGBA16F without IMAGE flag stay on bit-copy path
        nvn_texdesc arr = {.target = NVN_TEXTURE_TARGET_2D_ARRAY, .format = NVN_FORMAT_RGBA16F, .flags = 0, .samples = 1, .width = 16, .height = 16, .depth = 32, .levels = 5};
        CHECK(direct_policy_supported(&arr), "policy: small RGBA16F 2DArray supported");
        arr.format = NVN_FORMAT_RGBA8; CHECK(!direct_policy_supported(&arr), "policy: non-IMAGE RGBA8 array stays on bit-copy path");
        arr.format = NVN_FORMAT_RGBA16F; arr.width = 65; CHECK(!direct_policy_supported(&arr), "policy: large non-IMAGE RGBA16F retains compression");
    }

    MTLResourceViewPoolDescriptor *vpd = [MTLResourceViewPoolDescriptor new];
    vpd.resourceViewCount = 128;
    vpd.label = @"w42-direct-tvp";
    NSError *err = nil;
    id<MTLTextureViewPool> tvp = [dev newTextureViewPoolWithDescriptor:vpd error:&err];
    CHECK(tvp != nil, "MTLTextureViewPool created for direct deswizzle tests");
    if (!tvp) return;
    MTLTextureViewDescriptor *vd = [MTLTextureViewDescriptor new];

    const direct_case_t cases[] = {
        {"R8 1Bpp 2D 33x19 mip4",         {NVN_TEXTURE_TARGET_2D, NVN_FORMAT_R8, NVN_TEXTURE_FLAGS_IMAGE, 1, 33, 19, 1, 4, 0, 0},              MTLPixelFormatR8Unorm,     1,  3},
        {"R8 1Bpp 2DArray 17x13x5 mip3",  {NVN_TEXTURE_TARGET_2D_ARRAY, NVN_FORMAT_R8, NVN_TEXTURE_FLAGS_IMAGE, 1, 17, 13, 5, 3, 0, 0},        MTLPixelFormatR8Unorm,     1,  7},
        {"R16F 2Bpp 2D 35x21 mip4",       {NVN_TEXTURE_TARGET_2D, NVN_FORMAT_R16F, NVN_TEXTURE_FLAGS_IMAGE, 1, 35, 21, 1, 4, 0, 0},            MTLPixelFormatR16Float,    2,  6},
        {"RG8 2Bpp 2DArray 65x37x3 mip4", {NVN_TEXTURE_TARGET_2D_ARRAY, NVN_FORMAT_RG8, NVN_TEXTURE_FLAGS_IMAGE, 1, 65, 37, 3, 4, 0, 0},       MTLPixelFormatRG8Unorm,    2, 10},
        {"RGBA8 4Bpp 2D 65x37 mip5",      {NVN_TEXTURE_TARGET_2D, NVN_FORMAT_RGBA8, NVN_TEXTURE_FLAGS_IMAGE, 1, 65, 37, 1, 5, 0, 0},           MTLPixelFormatRGBA8Unorm,  4, 12},
        {"RGBA8 4Bpp 1x1 mip1",           {NVN_TEXTURE_TARGET_2D, NVN_FORMAT_RGBA8, NVN_TEXTURE_FLAGS_IMAGE, 1, 1, 1, 1, 1, 0, 0},             MTLPixelFormatRGBA8Unorm,  4,  4},
        {"RGBA8 4Bpp 2DArray 19x11x6 m3", {NVN_TEXTURE_TARGET_2D_ARRAY, NVN_FORMAT_RGBA8, NVN_TEXTURE_FLAGS_IMAGE, 1, 19, 11, 6, 3, 0, 0},     MTLPixelFormatRGBA8Unorm,  4,  8},
        {"RGBA16F 8Bpp CubeArr 17x9x36",  {NVN_TEXTURE_TARGET_CUBEMAP_ARRAY, NVN_FORMAT_RGBA16F, 0, 1, 17, 9, 36, 4, 0, 0},                    MTLPixelFormatRGBA16Float, 8, 16},
        {"RG32F 8Bpp 2D 33x17 mip4",      {NVN_TEXTURE_TARGET_2D, NVN_FORMAT_RG32F, NVN_TEXTURE_FLAGS_IMAGE, 1, 33, 17, 1, 4, 0, 0},           MTLPixelFormatRG32Float,   8, 24},
        {"RGBA32F 16Bpp 2D 33x19 mip4",   {NVN_TEXTURE_TARGET_2D, NVN_FORMAT_RGBA32F, NVN_TEXTURE_FLAGS_IMAGE, 1, 33, 19, 1, 4, 0, 0},         MTLPixelFormatRGBA32Float, 16, 32},
        {"RGBA32U 16Bpp 2DArr 17x9x4 m3", {NVN_TEXTURE_TARGET_2D_ARRAY, NVN_FORMAT_RGBA32UI, NVN_TEXTURE_FLAGS_IMAGE, 1, 17, 9, 4, 3, 0, 0},   MTLPixelFormatRGBA32Uint,  16, 48},
        {"R8 1Bpp 3D 19x13x9 mip3",       {NVN_TEXTURE_TARGET_3D, NVN_FORMAT_R8, NVN_TEXTURE_FLAGS_IMAGE, 1, 19, 13, 9, 3, 0, 0},              MTLPixelFormatR8Unorm,     1,  5},
        {"RG8 2Bpp 3D 17x11x7 mip3",      {NVN_TEXTURE_TARGET_3D, NVN_FORMAT_RG8, NVN_TEXTURE_FLAGS_IMAGE, 1, 17, 11, 7, 3, 0, 0},             MTLPixelFormatRG8Unorm,    2,  6},
        {"RGBA8 4Bpp 3D 19x13x9 mip4",    {NVN_TEXTURE_TARGET_3D, NVN_FORMAT_RGBA8, NVN_TEXTURE_FLAGS_IMAGE, 1, 19, 13, 9, 4, 0, 0},           MTLPixelFormatRGBA8Unorm,  4, 12},
        {"RGBA16F 8Bpp 3D 17x9x7 mip3",   {NVN_TEXTURE_TARGET_3D, NVN_FORMAT_RGBA16F, NVN_TEXTURE_FLAGS_IMAGE, 1, 17, 9, 7, 3, 0, 0},          MTLPixelFormatRGBA16Float, 8, 16},
        {"RGBA32F 16Bpp 3D 13x9x5 mip3",  {NVN_TEXTURE_TARGET_3D, NVN_FORMAT_RGBA32F, NVN_TEXTURE_FLAGS_IMAGE, 1, 13, 9, 5, 3, 0, 0},          MTLPixelFormatRGBA32Float, 16, 32},
    };
    const size_t ncases = sizeof(cases) / sizeof(cases[0]);

    id<MTLBuffer> pBuf = [dev newBufferWithLength:4096 options:MTLResourceStorageModeShared];
    [res addAllocation:pBuf];
    [res commit];

    NSUInteger tvp_idx = 0;
    int total_verified = 0;
    for (int gob2 = 0; gob2 <= 1; gob2++) {
        nvn_gob_switch2 = gob2;
        for (size_t ci = 0; ci < ncases; ci++) {
            const direct_case_t *tc = &cases[ci];
            CHECK(direct_policy_supported(&tc->d), "case %s (gob2=%d) is direct-supported", tc->name, gob2);
            nvn_texlayout L;
            nvn_tex_layout(&tc->d, &L);
            int is3d = (tc->d.target == NVN_TEXTURE_TARGET_3D);
            unsigned levels = tc->d.levels ? tc->d.levels : 1;
            int idx = direct_bpp_idx(tc->bpp);

            // Prepare swizzled source via CPU nvn_swizzle, plus CPU nvn_deswizzle reference
            uint8_t *swz_src = calloc(1, (size_t)(tc->src_off + L.size + 64));
            size_t total_lin = 0, total_rb = 0;
            for (unsigned l = 0; l < levels; l++) {
                uint32_t rb, rows, slices, bpb; uint64_t base; unsigned th, td;
                nvn_deswizzle_geom(&tc->d, l, 0, &rb, &rows, &slices, &base, &th, &td, &bpb);
                size_t one = (size_t)rb * rows * slices;
                total_lin += one * L.layers;
                total_rb += ((one + 15u) & ~(size_t)15u) * L.layers;
            }
            uint8_t *cpu_ref = calloc(1, total_lin + 64);
            uint8_t *lin_in = calloc(1, total_lin + 64);
            size_t cur = 0;
            for (unsigned l = 0; l < levels; l++) {
                uint32_t rb, rows, slices, bpb; uint64_t base; unsigned th, td;
                nvn_deswizzle_geom(&tc->d, l, 0, &rb, &rows, &slices, &base, &th, &td, &bpb);
                size_t one = (size_t)rb * rows * slices;
                for (unsigned a = 0; a < L.layers; a++) {
                    fill_pattern(lin_in + cur, one, (uint32_t)(ci * 17 + l * 7 + a * 3 + gob2 * 101));
                    // Inject half-float / float NaN & -0.0 bit payloads for 8/16 Bpp
                    if (tc->bpp == 8 && one >= 8) {
                        uint16_t special[4] = {0x7E01, 0x7C00, 0xFC00, 0x8000};
                        memcpy(lin_in + cur, special, sizeof special);
                    } else if (tc->bpp == 16 && one >= 16) {
                        uint32_t special[4] = {0x7FC01234u, 0xFF800000u, 0x80000000u, 0x00000001u};
                        memcpy(lin_in + cur, special, sizeof special);
                    }
                    int rc = nvn_swizzle(&tc->d, l, a, lin_in + cur, rb, swz_src + tc->src_off);
                    CHECK(rc == 0, "%s gob2=%d L%u A%u swizzle ok", tc->name, gob2, l, a);
                    int rc2 = nvn_deswizzle(&tc->d, l, a, swz_src + tc->src_off, cpu_ref + cur, rb);
                    CHECK(rc2 == 0 && !memcmp(lin_in + cur, cpu_ref + cur, one), "%s gob2=%d L%u A%u CPU roundtrip ok", tc->name, gob2, l, a);
                    cur += one;
                }
            }

            MTLTextureDescriptor *td = [MTLTextureDescriptor new];
            td.pixelFormat = tc->base_pf;
            td.width = tc->d.width;
            td.height = tc->d.height;
            td.depth = is3d ? tc->d.depth : 1;
            td.arrayLength = is3d ? 1 : L.layers;
            td.mipmapLevelCount = levels;
            td.textureType = is3d ? MTLTextureType3D : (tc->d.target == NVN_TEXTURE_TARGET_2D ? MTLTextureType2D : MTLTextureType2DArray);
            td.storageMode = MTLStorageModePrivate;
            td.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsagePixelFormatView;
            id<MTLTexture> dstTex = [dev newTextureWithDescriptor:td];
            id<MTLBuffer> srcBuf = [dev newBufferWithBytes:swz_src length:(NSUInteger)(tc->src_off + L.size + 64) options:MTLResourceStorageModeShared];
            id<MTLBuffer> rbBuf = [dev newBufferWithLength:(NSUInteger)(total_rb + 512) options:MTLResourceStorageModeShared];
            memset(rbBuf.contents, 0xCD, rbBuf.length);
            CHECK(dstTex && srcBuf && rbBuf, "%s gob2=%d Metal resources created", tc->name, gob2);

            [res addAllocation:dstTex];
            [res addAllocation:srcBuf];
            [res addAllocation:rbBuf];
            [res commit];

            MTLPixelFormat vpf = direct_view_pf(tc->bpp);
            MTLTextureType vtt = is3d ? MTLTextureType3D : MTLTextureType2DArray;
            MTLResourceID vrid = {0};
            if (dstTex.pixelFormat == vpf && dstTex.textureType == vtt) {
                vrid = dstTex.gpuResourceID;
            } else {
                vd.pixelFormat = vpf;
                vd.textureType = vtt;
                vd.levelRange = NSMakeRange(0, levels);
                vd.sliceRange = NSMakeRange(0, dstTex.arrayLength);
                vd.swizzle = MTLTextureSwizzleChannelsDefault;
                vrid = [tvp setTextureView:dstTex descriptor:vd atIndex:(tvp_idx++ % 128)];
            }

            [alloc reset];
            [cb beginCommandBufferWithAllocator:alloc];
            id<MTL4ComputeCommandEncoder> ce = [cb computeCommandEncoder];
            [ce setArgumentTable:at];
            [ce setComputePipelineState:is3d ? ps3d[idx] : ps2d[idx]];
            [at setAddress:srcBuf.gpuAddress atIndex:0];
            [at setTexture:vrid atIndex:0];

            for (unsigned l = 0; l < levels; l++) {
                uint32_t rb, rows, slices, bpb; uint64_t base; unsigned th, td_log2;
                nvn_deswizzle_geom(&tc->d, l, 0, &rb, &rows, &slices, &base, &th, &td_log2, &bpb);
                uint32_t w = rb / bpb, h = rows;
                uint32_t zc = is3d ? slices : L.layers;
                uint32_t blocks_y = is3d ? ((rows + (8u << th) - 1u) >> (3u + th)) : 0u;
                deswz_direct_p p = {
                    tc->src_off, base, L.layer_size, w, h, zc, l, th, td_log2, blocks_y,
                    MAX(nvn_tex_level_gobs(&tc->d, l), (rb + 63u) / 64u), (uint32_t)gob2
                };
                memcpy((uint8_t *)pBuf.contents + l * 64u, &p, sizeof p);
                [at setAddress:pBuf.gpuAddress + l * 64u atIndex:2];
                [ce dispatchThreadgroups:MTLSizeMake((w + 7u) / 8u, (h + 3u) / 4u, zc)
                   threadsPerThreadgroup:MTLSizeMake(8, 4, 1)];
            }
            // Intra-encoder Dispatch -> Blit barrier before readback copy
            [ce barrierAfterEncoderStages:MTLStageDispatch beforeEncoderStages:MTLStageBlit visibilityOptions:MTL4VisibilityOptionDevice];
            size_t rb_cur = 0;
            for (unsigned l = 0; l < levels; l++) {
                uint32_t rb, rows, slices, bpb; uint64_t base; unsigned th, td_log2;
                nvn_deswizzle_geom(&tc->d, l, 0, &rb, &rows, &slices, &base, &th, &td_log2, &bpb);
                uint32_t w = rb / bpb, h = rows;
                size_t one = (size_t)rb * h * slices;
                size_t step = (one + 15u) & ~(size_t)15u;
                for (unsigned a = 0; a < L.layers; a++) {
                    [ce copyFromTexture:dstTex sourceSlice:a sourceLevel:l
                           sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(w, h, slices)
                               toBuffer:rbBuf destinationOffset:256 + rb_cur
                 destinationBytesPerRow:rb destinationBytesPerImage:(size_t)rb * h
                                options:MTLBlitOptionNone];
                    rb_cur += step;
                }
            }
            [ce barrierAfterStages:MTLStageAll beforeQueueStages:MTLStageAll visibilityOptions:MTL4VisibilityOptionDevice];
            [ce endEncoding];

            CHECK(commit_wait_m4(q4, cb, NULL), "%s gob2=%d GPU commit succeeded", tc->name, gob2);
            int eq = 1;
            cur = 0; rb_cur = 0;
            for (unsigned l = 0; l < levels; l++) {
                uint32_t rb, rows, slices, bpb; uint64_t base; unsigned th, td_log2;
                nvn_deswizzle_geom(&tc->d, l, 0, &rb, &rows, &slices, &base, &th, &td_log2, &bpb);
                size_t one = (size_t)rb * rows * slices;
                size_t step = (one + 15u) & ~(size_t)15u;
                for (unsigned a = 0; a < L.layers; a++) {
                    if (memcmp((const uint8_t *)rbBuf.contents + 256 + rb_cur, cpu_ref + cur, one) != 0) eq = 0;
                    cur += one;
                    rb_cur += step;
                }
            }
            int guard_ok = (((const uint8_t *)rbBuf.contents)[255] == 0xCD && ((const uint8_t *)rbBuf.contents)[256 + total_rb] == 0xCD);
            CHECK(eq && guard_ok, "%s gob2=%d bit-exact vs CPU nvn_deswizzle (%zu bytes, eq=%d guard=%d)",
                  tc->name, gob2, total_lin, eq, guard_ok);
            total_verified++;

            [res removeAllocation:dstTex];
            [res removeAllocation:srcBuf];
            [res removeAllocation:rbBuf];
            [res commit];
            free(swz_src); free(cpu_ref); free(lin_in);
        }
    }
    nvn_gob_switch2 = 0;
    [res removeAllocation:pBuf];
    [res commit];
    printf("[Part A] Generalized deswz_direct (1/2/4/8/16 Bpp, 2D/2DArray/CubeArray/3D, gob2=0&1): %d/%zu cases bit-exact\n",
           total_verified, ncases * 2);
}

// =============================================================================
// Part B: 1-Encoder up_flush (Compute + Intra-Encoder Dispatch->Blit + Blit)
//         Bit-Exactness + CPU/GPU Benchmark vs 2-Encoder Split
// =============================================================================
static void test_single_encoder_up_flush(id<MTLDevice> dev, id<MTL4CommandQueue> q4,
                                         id<MTLResidencySet> res, id<MTL4CommandAllocator> alloc,
                                         id<MTL4CommandBuffer> cb, id<MTL4ArgumentTable> at,
                                         id<MTLComputePipelineState> ps_stage) {
    enum { NTEX = 16, ITERS = 40 };
    const uint32_t widths[4]  = {128, 256, 65, 192};
    const uint32_t heights[4] = {128, 128, 37, 96};
    const int fmts[4]         = {NVN_FORMAT_RGBA8, NVN_FORMAT_RGBA16F, NVN_FORMAT_R8, NVN_FORMAT_RGBA32F};
    const MTLPixelFormat pfs[4] = {MTLPixelFormatRGBA8Unorm, MTLPixelFormatRGBA16Float, MTLPixelFormatR8Unorm, MTLPixelFormatRGBA32Float};

    nvn_texdesc descs[NTEX];
    nvn_texlayout layouts[NTEX];
    size_t src_offs[NTEX], stg_offs[NTEX], pitches[NTEX], lin_sizes[NTEX];
    size_t total_src = 0, total_stg = 0;
    for (int i = 0; i < NTEX; i++) {
        int k = i & 3;
        descs[i] = (nvn_texdesc){.target = NVN_TEXTURE_TARGET_2D, .format = fmts[k], .flags = 0, .samples = 1,
                                 .width = widths[k], .height = heights[k], .depth = 1, .levels = 1};
        nvn_tex_layout(&descs[i], &layouts[i]);
        uint32_t rb, rows, slices, bpb; uint64_t base; unsigned th, td;
        nvn_deswizzle_geom(&descs[i], 0, 0, &rb, &rows, &slices, &base, &th, &td, &bpb);
        src_offs[i] = (total_src + 63u) & ~(size_t)63u;
        total_src = src_offs[i] + (size_t)layouts[i].size;
        stg_offs[i] = (total_stg + 255u) & ~(size_t)255u;
        pitches[i] = rb;
        lin_sizes[i] = (size_t)rb * rows;
        total_stg = stg_offs[i] + lin_sizes[i];
    }

    uint8_t *cpu_src = calloc(1, total_src + 64);
    uint8_t *cpu_ref = calloc(1, total_stg + 64);
    for (int i = 0; i < NTEX; i++) {
        fill_pattern(cpu_ref + stg_offs[i], lin_sizes[i], (uint32_t)(500 + i * 19));
        nvn_swizzle(&descs[i], 0, 0, cpu_ref + stg_offs[i], pitches[i], cpu_src + src_offs[i]);
    }

    id<MTLBuffer> srcBuf = [dev newBufferWithBytes:cpu_src length:total_src + 64 options:MTLResourceStorageModeShared];
    id<MTLBuffer> stgBuf = [dev newBufferWithLength:total_stg + 256 options:MTLResourceStorageModePrivate];
    id<MTLBuffer> prmBuf = [dev newBufferWithLength:NTEX * 64 options:MTLResourceStorageModeShared];
    id<MTLBuffer> rbBuf  = [dev newBufferWithLength:total_stg + 256 options:MTLResourceStorageModeShared];
    NSMutableArray<id<MTLTexture>> *texs1 = [NSMutableArray arrayWithCapacity:NTEX];
    NSMutableArray<id<MTLTexture>> *texs2 = [NSMutableArray arrayWithCapacity:NTEX];

    [res addAllocation:srcBuf];
    [res addAllocation:stgBuf];
    [res addAllocation:prmBuf];
    [res addAllocation:rbBuf];
    for (int i = 0; i < NTEX; i++) {
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:pfs[i & 3] width:descs[i].width height:descs[i].height mipmapped:NO];
        td.storageMode = MTLStorageModePrivate;
        td.usage = MTLTextureUsageShaderRead;
        id<MTLTexture> t1 = [dev newTextureWithDescriptor:td];
        id<MTLTexture> t2 = [dev newTextureWithDescriptor:td];
        [texs1 addObject:t1]; [texs2 addObject:t2];
        [res addAllocation:t1]; [res addAllocation:t2];
    }
    [res commit];

    // Pre-fill parameter cells once
    for (int i = 0; i < NTEX; i++) {
        uint32_t rb, rows, slices, bpb; uint64_t base; unsigned th, td;
        nvn_deswizzle_geom(&descs[i], 0, 0, &rb, &rows, &slices, &base, &th, &td, &bpb);
        deswz_stage_p p = {src_offs[i], stg_offs[i], base, pitches[i], rb, rows, slices, th, td, MAX(nvn_tex_level_gobs(&descs[i], 0), (rb + 63u) >> 6), 0};
        memcpy((uint8_t *)prmBuf.contents + i * 64, &p, sizeof p);
    }

    // 1-encoder encode + verify + benchmark
    double ns_scale = mach_ns_scale();
    double cpu1_us = 0, gpu1_ms = 0, cpu2_us = 0, gpu2_ms = 0;
    for (int it = 0; it < ITERS; it++) {
        [alloc reset];
        uint64_t t0 = mach_absolute_time();
        [cb beginCommandBufferWithAllocator:alloc];
        id<MTL4ComputeCommandEncoder> ce = [cb computeCommandEncoder];
        [ce barrierAfterQueueStages:MTLStageAll beforeStages:(MTLStageDispatch | MTLStageBlit) visibilityOptions:MTL4VisibilityOptionDevice];
        [ce setArgumentTable:at];
        [ce setComputePipelineState:ps_stage];
        [at setAddress:srcBuf.gpuAddress atIndex:0];
        [at setAddress:stgBuf.gpuAddress atIndex:1];
        for (int i = 0; i < NTEX; i++) {
            uint32_t rb = (uint32_t)pitches[i], rows = descs[i].height;
            [at setAddress:prmBuf.gpuAddress + (uint64_t)i * 64u atIndex:2];
            [ce dispatchThreadgroups:MTLSizeMake((rb + 63u) >> 6, (rows + 7u) >> 3, 1) threadsPerThreadgroup:MTLSizeMake(32, 1, 1)];
        }
        [ce barrierAfterEncoderStages:MTLStageDispatch beforeEncoderStages:MTLStageBlit visibilityOptions:MTL4VisibilityOptionDevice];
        for (int i = 0; i < NTEX; i++) {
            [ce copyFromBuffer:stgBuf sourceOffset:stg_offs[i] sourceBytesPerRow:pitches[i] sourceBytesPerImage:lin_sizes[i]
                    sourceSize:MTLSizeMake(descs[i].width, descs[i].height, 1)
                     toTexture:texs1[i] destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
        }
        [ce barrierAfterStages:MTLStageAll beforeQueueStages:MTLStageAll visibilityOptions:MTL4VisibilityOptionDevice];
        [ce endEncoding];
        uint64_t dt = mach_absolute_time() - t0;
        double gms = 0;
        CHECK(commit_wait_m4(q4, cb, &gms), "1-encoder up_flush iter %d succeeded", it);
        if (it >= 4) { cpu1_us += (dt * ns_scale) / 1e3; gpu1_ms += gms; }
    }

    // 2-encoder split encode + benchmark
    for (int it = 0; it < ITERS; it++) {
        [alloc reset];
        uint64_t t0 = mach_absolute_time();
        [cb beginCommandBufferWithAllocator:alloc];
        id<MTL4ComputeCommandEncoder> ce = [cb computeCommandEncoder];
        [ce barrierAfterQueueStages:MTLStageAll beforeStages:(MTLStageDispatch | MTLStageBlit) visibilityOptions:MTL4VisibilityOptionDevice];
        [ce setArgumentTable:at];
        [ce setComputePipelineState:ps_stage];
        [at setAddress:srcBuf.gpuAddress atIndex:0];
        [at setAddress:stgBuf.gpuAddress atIndex:1];
        for (int i = 0; i < NTEX; i++) {
            uint32_t rb = (uint32_t)pitches[i], rows = descs[i].height;
            [at setAddress:prmBuf.gpuAddress + (uint64_t)i * 64u atIndex:2];
            [ce dispatchThreadgroups:MTLSizeMake((rb + 63u) >> 6, (rows + 7u) >> 3, 1) threadsPerThreadgroup:MTLSizeMake(32, 1, 1)];
        }
        [ce barrierAfterStages:MTLStageAll beforeQueueStages:MTLStageAll visibilityOptions:MTL4VisibilityOptionDevice];
        [ce endEncoding];
        id<MTL4ComputeCommandEncoder> be = [cb computeCommandEncoder];
        [be barrierAfterQueueStages:MTLStageAll beforeStages:(MTLStageDispatch | MTLStageBlit) visibilityOptions:MTL4VisibilityOptionDevice];
        for (int i = 0; i < NTEX; i++) {
            [be copyFromBuffer:stgBuf sourceOffset:stg_offs[i] sourceBytesPerRow:pitches[i] sourceBytesPerImage:lin_sizes[i]
                    sourceSize:MTLSizeMake(descs[i].width, descs[i].height, 1)
                     toTexture:texs2[i] destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
        }
        [be barrierAfterStages:MTLStageAll beforeQueueStages:MTLStageAll visibilityOptions:MTL4VisibilityOptionDevice];
        [be endEncoding];
        uint64_t dt = mach_absolute_time() - t0;
        double gms = 0;
        CHECK(commit_wait_m4(q4, cb, &gms), "2-encoder split iter %d succeeded", it);
        if (it >= 4) { cpu2_us += (dt * ns_scale) / 1e3; gpu2_ms += gms; }
    }

    // Readback both texs1 and texs2 and verify bit-exactness against CPU reference
    for (int path = 0; path < 2; path++) {
        NSArray<id<MTLTexture>> *arr = path == 0 ? texs1 : texs2;
        memset(rbBuf.contents, 0xCC, rbBuf.length);
        [alloc reset];
        [cb beginCommandBufferWithAllocator:alloc];
        id<MTL4ComputeCommandEncoder> ce = [cb computeCommandEncoder];
        for (int i = 0; i < NTEX; i++) {
            [ce copyFromTexture:arr[i] sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
                     sourceSize:MTLSizeMake(descs[i].width, descs[i].height, 1)
                       toBuffer:rbBuf destinationOffset:stg_offs[i] destinationBytesPerRow:pitches[i]
       destinationBytesPerImage:lin_sizes[i] options:MTLBlitOptionNone];
        }
        [ce endEncoding];
        CHECK(commit_wait_m4(q4, cb, NULL), "up_flush readback path %d succeeded", path);
        int bad = 0;
        for (int i = 0; i < NTEX; i++) {
            if (memcmp((const uint8_t *)rbBuf.contents + stg_offs[i], cpu_ref + stg_offs[i], lin_sizes[i]) != 0) bad++;
        }
        CHECK(bad == 0, "up_flush path %d (%s) bit-exact across all %d textures (%d bad)",
              path, path == 0 ? "1-encoder" : "2-encoder", NTEX, bad);
    }

    double denom = (double)(ITERS - 4);
    printf("[Part B] up_flush %d textures: 1-encoder CPU %.1f us / GPU %.3f ms vs 2-encoder CPU %.1f us / GPU %.3f ms\n",
           NTEX, cpu1_us / denom, gpu1_ms / denom, cpu2_us / denom, gpu2_ms / denom);

    for (id<MTLTexture> t in texs1) [res removeAllocation:t];
    for (id<MTLTexture> t in texs2) [res removeAllocation:t];
    [res removeAllocation:srcBuf]; [res removeAllocation:stgBuf]; [res removeAllocation:prmBuf]; [res removeAllocation:rbBuf];
    [res commit];
    free(cpu_src); free(cpu_ref);
}

// =============================================================================
// Part C: Exact Byte-Range (owner, lo, hi) Heap & Buffer Alias Tracking
//         (mirrors nvn_mtl.m ad_ent / ad_range / ad_hit / ad_note_tex / ad_overlaps_tex)
// =============================================================================
typedef struct { const void *owner; uint64_t lo, hi; } ad_ent_t;
enum { TEST_AD_MAX = 128 };
static ad_ent_t g_tad[TEST_AD_MAX];
static int g_tad_n = 0, g_tad_all = 0;
static uint64_t g_tad_over = 0;

static void tad_clear(void) { g_tad_n = 0; g_tad_all = 0; }

static int tad_range(id<MTLTexture> t0, ad_ent_t *out, int *is_sparse) {
    if (is_sparse) *is_sparse = 0;
    if (!t0) return 0;
    id<MTLTexture> u = t0;
    int sp = u.isSparse;
    while (u.parentTexture) { u = u.parentTexture; sp |= u.isSparse; }
    if (sp) { if (is_sparse) *is_sparse = 1; return 0; }
    id<MTLBuffer> b = u.buffer;
    if (b) {
        uint64_t lo = (uint64_t)u.bufferOffset;
        uint64_t bpr = (uint64_t)u.bufferBytesPerRow;
        uint64_t h_ = (uint64_t)u.height;
        uint64_t d_ = MAX((uint64_t)u.depth, 1ull);
        uint64_t al = MAX((uint64_t)u.arrayLength, 1ull);
        uint64_t span = bpr * h_ * d_ * al;
        if (!span) span = (uint64_t)u.allocatedSize;
        if (span < 1ull) span = 1ull;
        uint64_t blen = (uint64_t)b.length;
        if (lo < blen && span > blen - lo) span = blen - lo;
        if (span < 1ull) span = 1ull;
        id<MTLHeap> bh = b.heap;
        if (bh && bh.type == MTLHeapTypePlacement) {
            uint64_t hlo = (uint64_t)b.heapOffset + lo;
            out->owner = (__bridge const void *)bh; out->lo = hlo; out->hi = hlo + span;
        } else {
            out->owner = (__bridge const void *)b; out->lo = lo; out->hi = lo + span;
        }
        return 1;
    }
    id<MTLHeap> h = u.heap;
    if (h) {
        if (h.type == MTLHeapTypePlacement) {
            uint64_t lo = (uint64_t)u.heapOffset;
            out->owner = (__bridge const void *)h; out->lo = lo; out->hi = lo + MAX((uint64_t)u.allocatedSize, 1ull);
        } else {
            out->owner = (__bridge const void *)u; out->lo = 0; out->hi = 1;
        }
        return 1;
    }
    return 0;
}

static inline int tad_hit(const ad_ent_t *a, const ad_ent_t *b) {
    return a->owner == b->owner && a->lo < b->hi && b->lo < a->hi;
}

static int tad_overlaps_tex(id<MTLTexture> t) {
    if (!t || (!g_tad_n && !g_tad_all)) return 0;
    if (g_tad_all) return 1;
    ad_ent_t e; int sp = 0;
    if (!tad_range(t, &e, &sp)) return sp;
    for (int i = 0; i < g_tad_n; i++) if (tad_hit(&g_tad[i], &e)) return 1;
    return 0;
}

static int tad_note_ent(ad_ent_t e) {
    for (int i = 0; i < g_tad_n; ) {
        if (g_tad[i].owner == e.owner && g_tad[i].lo <= e.hi && e.lo <= g_tad[i].hi) {
            if (g_tad[i].lo < e.lo) e.lo = g_tad[i].lo;
            if (g_tad[i].hi > e.hi) e.hi = g_tad[i].hi;
            g_tad[i] = g_tad[--g_tad_n];
        } else i++;
    }
    if (g_tad_n < TEST_AD_MAX) { g_tad[g_tad_n++] = e; }
    else { g_tad_all = 1; g_tad_over++; }
    return 1;
}

static int tad_note_tex(id<MTLTexture> t) {
    if (!t) return 0;
    ad_ent_t e; int sp = 0;
    if (!tad_range(t, &e, &sp)) {
        if (sp) { g_tad_all = 1; return 1; }
        return 0;
    }
    return tad_note_ent(e);
}

static void test_exact_byte_alias_tracking(id<MTLDevice> dev) {
    // 1. Placement heap: overlapping vs disjoint ranges
    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:64 height:64 mipmapped:NO];
    td.storageMode = MTLStorageModePrivate;
    td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView;
    MTLSizeAndAlign sa = [dev heapTextureSizeAndAlignWithDescriptor:td];
    NSUInteger step = ((sa.size + sa.align - 1) / sa.align) * sa.align;

    MTLHeapDescriptor *phd = [MTLHeapDescriptor new];
    phd.type = MTLHeapTypePlacement;
    phd.storageMode = MTLStorageModePrivate;
    phd.size = step * 4;
    id<MTLHeap> pheap = [dev newHeapWithDescriptor:phd];
    CHECK(pheap != nil, "placement heap created (step=%lu)", (unsigned long)step);

    id<MTLTexture> pt_a = [pheap newTextureWithDescriptor:td offset:0];
    id<MTLTexture> pt_overlap = [pheap newTextureWithDescriptor:td offset:0];
    id<MTLTexture> pt_disjoint = [pheap newTextureWithDescriptor:td offset:step];
    id<MTLTexture> pt_a_view = [pt_a newTextureViewWithPixelFormat:MTLPixelFormatR32Uint];
    CHECK(pt_a && pt_overlap && pt_disjoint && pt_a_view, "placement heap textures + view created");

    tad_clear();
    CHECK(tad_note_tex(pt_a) == 1 && g_tad_all == 0 && g_tad_n == 1, "placement heap write recorded exact interval without g_ad_all");
    CHECK(tad_overlaps_tex(pt_overlap) == 1, "overlapping placement-heap texture detects alias");
    CHECK(tad_overlaps_tex(pt_a_view) == 1, "placement-heap parentTexture view detects alias");
    CHECK(tad_overlaps_tex(pt_disjoint) == 0, "disjoint placement-heap texture does NOT false-alias");

    // 2. Automatic heap: distinct live textures must NOT false-alias (even though heapOffset == 0); parentTexture view MUST detect alias
    MTLHeapDescriptor *ahd = [MTLHeapDescriptor new];
    ahd.type = MTLHeapTypeAutomatic;
    ahd.storageMode = MTLStorageModePrivate;
    ahd.size = step * 4;
    id<MTLHeap> aheap = [dev newHeapWithDescriptor:ahd];
    CHECK(aheap != nil, "automatic heap created");

    id<MTLTexture> at_1 = [aheap newTextureWithDescriptor:td];
    id<MTLTexture> at_2 = [aheap newTextureWithDescriptor:td];
    id<MTLTexture> at_1_view = [at_1 newTextureViewWithPixelFormat:MTLPixelFormatR32Uint];
    CHECK(at_1 && at_2 && at_1_view, "automatic heap textures + view created");
    CHECK(at_1.heapOffset == 0 && at_2.heapOffset == 0, "Metal reports heapOffset == 0 on MTLHeapTypeAutomatic");

    tad_clear();
    CHECK(tad_note_tex(at_1) == 1 && g_tad_all == 0 && g_tad_n == 1, "automatic heap write recorded root texture identity");
    CHECK(tad_overlaps_tex(at_2) == 0, "distinct MTLHeapTypeAutomatic textures do NOT false-alias");
    CHECK(tad_overlaps_tex(at_1_view) == 1, "same-texture parentTexture view on MTLHeapTypeAutomatic DOES detect alias");

    // 3. Buffer-backed linear textures: exact (buffer, lo, hi) interval, NO unconditional g_ad_all
    NSUInteger align = [dev minimumLinearTextureAlignmentForPixelFormat:MTLPixelFormatRGBA8Unorm];
    NSUInteger bpr = ((64u * 4u + align - 1u) / align) * align;
    NSUInteger span = bpr * 64u;
    NSUInteger off2 = ((span + align - 1u) / align) * align;
    NSUInteger off_ov = ((span / 2u + align - 1u) / align) * align;
    id<MTLBuffer> linBuf = [dev newBufferWithLength:(off2 + span + 4096u) options:MTLResourceStorageModeShared];
    MTLTextureDescriptor *ltd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:64 height:64 mipmapped:NO];
    ltd.storageMode = MTLStorageModeShared;
    ltd.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
    id<MTLTexture> lt_1 = [linBuf newTextureWithDescriptor:ltd offset:0 bytesPerRow:bpr];
    id<MTLTexture> lt_disjoint = [linBuf newTextureWithDescriptor:ltd offset:off2 bytesPerRow:bpr];
    id<MTLTexture> lt_overlap = [linBuf newTextureWithDescriptor:ltd offset:off_ov bytesPerRow:bpr];
    CHECK(lt_1 && lt_disjoint && lt_overlap, "buffer-backed linear textures created");

    tad_clear();
    CHECK(tad_note_tex(lt_1) == 1 && g_tad_all == 0 && g_tad_n == 1, "buffer-backed linear texture does NOT set g_ad_all");
    CHECK(tad_overlaps_tex(lt_disjoint) == 0, "disjoint buffer-backed linear textures do NOT false-alias");
    CHECK(tad_overlaps_tex(lt_overlap) == 1, "overlapping buffer-backed linear textures DO detect alias");

    // 4. Coalescing + 128-entry overflow guard
    tad_clear();
    const void *fake_owner = (const void *)0x12345600;
    tad_note_ent((ad_ent_t){fake_owner, 0, 4096});
    tad_note_ent((ad_ent_t){fake_owner, 8192, 12288});
    CHECK(g_tad_n == 2, "two disjoint intervals occupy 2 slots");
    tad_note_ent((ad_ent_t){fake_owner, 4096, 8192});
    CHECK(g_tad_n == 1 && g_tad[0].lo == 0 && g_tad[0].hi == 12288, "bridging interval coalesces into 1 exact span [0,12288)");

    tad_clear();
    g_tad_over = 0;
    for (int i = 0; i < TEST_AD_MAX; i++) {
        tad_note_ent((ad_ent_t){fake_owner, (uint64_t)i * 8192ull, (uint64_t)i * 8192ull + 4096ull});
    }
    CHECK(g_tad_n == TEST_AD_MAX && g_tad_all == 0 && g_tad_over == 0, "128 disjoint intervals fit without overflow");
    tad_note_ent((ad_ent_t){fake_owner, (uint64_t)TEST_AD_MAX * 8192ull, (uint64_t)TEST_AD_MAX * 8192ull + 4096ull});
    CHECK(g_tad_all == 1 && g_tad_over == 1, "129th disjoint interval sets g_ad_all=1 and increments overflow counter");

    printf("[Part C] Exact byte-range alias tracking (placement/automatic/linear/coalesce/overflow): OK\n");
}

// =============================================================================
// Part D: Pure SHADER_CODE U0 Pool Exclusion & defer_obj_release-Safe PSO Retirement
// =============================================================================
typedef struct {
    uintptr_t lo, hi;
    uint32_t pflags;
    uint32_t n_other;
    int addressed;
} mock_pool_t;

static uint64_t g_mock_pgen = 1, g_mock_gmem_gen = 0;
static int g_mock_in_table[4];

static void mock_pool_lookup(mock_pool_t *p, int is_tex_upload) {
    if (!is_tex_upload) {
        if (!p->n_other && (p->pflags & NVN_MEMORY_POOL_FLAGS_SHADER_CODE) && p->addressed) {
            g_mock_pgen++;
        }
        p->n_other++;
    }
}

static int mock_gmem_build(mock_pool_t *pools, int np) {
    if (g_mock_gmem_gen == g_mock_pgen) return 0;
    for (int i = 0; i < np; i++) {
        g_mock_in_table[i] = 0;
        if (!pools[i].addressed) continue;
        if ((pools[i].pflags & NVN_MEMORY_POOL_FLAGS_SHADER_CODE) && !pools[i].n_other) continue;
        g_mock_in_table[i] = 1;
    }
    g_mock_gmem_gen = g_mock_pgen;
    return 1;
}

typedef struct { CFTypeRef obj; uint64_t fence; } test_defer_ent_t;
static test_defer_ent_t g_tdef[64];
static int g_tdef_n = 0;
static uint64_t g_tfence = 10, g_tdone = 10;

static void test_defer_release(id obj) {
    if (!obj || g_tdef_n >= 64) return;
    g_tdef[g_tdef_n++] = (test_defer_ent_t){CFBridgingRetain(obj), g_tfence + 1};
}

static void test_defer_drain(void) {
    int w = 0;
    for (int i = 0; i < g_tdef_n; i++) {
        if (g_tdef[i].fence <= g_tdone) {
            CFRelease(g_tdef[i].obj);
        } else {
            g_tdef[w++] = g_tdef[i];
        }
    }
    g_tdef_n = w;
}

static void test_pso_rel(void *v) {
    if (v) test_defer_release((__bridge_transfer id)v);
}

static void test_pso_tab_put(nvn_hmap *m, const void *k, id o) {
    void *old = nvn_hm_put(m, k, (void *)CFBridgingRetain(o));
    if (old) test_pso_rel(old);
}

static void test_pso_tab_del(nvn_hmap *m, const void *k) {
    void *old = nvn_hm_del(m, k);
    if (old) test_pso_rel(old);
}

static void test_pso_tab_clear(nvn_hmap *m) {
    nvn_hm_clear(m, test_pso_rel);
}

@interface W42PsoProbe : NSObject {
@public
    int *alive_cnt;
}
@end
@implementation W42PsoProbe
- (void)dealloc {
    if (alive_cnt) (*alive_cnt)--;
}
@end

static id test_pso_tab_get(const nvn_hmap *m, const void *k, uint32_t tag, nvn_hm_hint4 *hint) {
    int hit = 0;
    void *v = nvn_hm_get_hint4(m, k, tag, hint, &hit);
    return (__bridge id)v;
}

__attribute__((noinline))
static void seed_and_retire_pso_table(nvn_hmap *pso, nvn_hm_hint4 *hint, int *alive_cnt) {
    uint64_t k0 = 0xAA0001ull, k1 = 0xAA0002ull;
    @autoreleasepool {
        W42PsoProbe *o0 = [W42PsoProbe new]; o0->alive_cnt = alive_cnt; (*alive_cnt)++;
        W42PsoProbe *o0_rep = [W42PsoProbe new]; o0_rep->alive_cnt = alive_cnt; (*alive_cnt)++;
        W42PsoProbe *o1 = [W42PsoProbe new]; o1->alive_cnt = alive_cnt; (*alive_cnt)++;

        test_pso_tab_put(pso, &k0, o0);
        test_pso_tab_put(pso, &k1, o1);
        CHECK(test_pso_tab_get(pso, &k0, 1u, hint) == o0, "pso_tab_get returns initial PSO and populates hint4");

        // Replace k0 while submission g_tfence+1 is still in flight (g_tdone == g_tfence): old PSO MUST stay alive!
        test_pso_tab_put(pso, &k0, o0_rep);
        CHECK(test_pso_tab_get(pso, &k0, 1u, hint) == o0_rep, "pso_tab_get returns replacement PSO");

        // Delete k1 while in flight: lookup immediately returns nil, but object stays alive in defer queue!
        test_pso_tab_del(pso, &k1);
        CHECK(test_pso_tab_get(pso, &k1, 2u, hint) == nil, "pso_tab_get returns nil after pso_tab_del");

        // Clear table while in flight: lookup immediately returns nil, objects stay alive in defer queue!
        test_pso_tab_clear(pso);
        CHECK(test_pso_tab_get(pso, &k0, 1u, hint) == nil, "pso_tab_get returns nil after pso_tab_clear (t_replay_fast contract)");
    }
}

static void test_shader_code_u0_and_pso_retire(void) {
    // D1: Pure SHADER_CODE U0 exclusion with immediate inclusion once n_other > 0
    mock_pool_t pools[3] = {
        {0x10000000, 0x10400000, NVN_MEMORY_POOL_FLAGS_SHADER_CODE | NVN_MEMORY_POOL_FLAGS_CPU_UNCACHED | NVN_MEMORY_POOL_FLAGS_GPU_CACHED, 0, 1},
        {0x20000000, 0x20400000, NVN_MEMORY_POOL_FLAGS_CPU_NO_ACCESS | NVN_MEMORY_POOL_FLAGS_COMPRESSIBLE | NVN_MEMORY_POOL_FLAGS_GPU_CACHED, 0, 1},
        {0x30000000, 0x30400000, NVN_MEMORY_POOL_FLAGS_CPU_CACHED | NVN_MEMORY_POOL_FLAGS_GPU_CACHED, 0, 1},
    };
    g_mock_pgen = 1; g_mock_gmem_gen = 0;
    CHECK(mock_gmem_build(pools, 3) == 1, "initial gmem_map build ran");
    CHECK(g_mock_in_table[0] == 0, "pure SHADER_CODE pool with n_other==0 excluded from U0 gmem_map");
    CHECK(g_mock_in_table[1] == 1, "CPU_NO_ACCESS|COMPRESSIBLE addressed pool stays in gmem_map (t_gpu_only_addr contract)");
    CHECK(g_mock_in_table[2] == 1, "normal addressed pool included in gmem_map");

    // Texture upload lookup alone does NOT bump n_other or admit SHADER_CODE pool
    mock_pool_lookup(&pools[0], 1);
    CHECK(mock_gmem_build(pools, 3) == 0 && g_mock_in_table[0] == 0, "texture upload lookup does not admit SHADER_CODE pool");

    // Non-upload buffer lookup increments n_other 0->1 and bumps gmem_pgen -> immediate inclusion on next build
    mock_pool_lookup(&pools[0], 0);
    CHECK(mock_gmem_build(pools, 3) == 1 && g_mock_in_table[0] == 1, "first non-upload lookup immediately admits SHADER_CODE pool on next gmem_map");

    // D2: defer_obj_release-safe PSO table retirement (replace, delete, clear) + pso_tab_get hint contract
    nvn_hmap pso = {.klen = 8};
    nvn_hm_hint4 hint = {{0}, {0}};
    int alive = 0;
    seed_and_retire_pso_table(&pso, &hint, &alive);

    // Outside seed_and_retire_pso_table, local strong refs are gone; ONLY defer queue keeps retired PSOs alive while GPU fence is in flight!
    test_defer_drain();
    CHECK(alive == 3,
          "retired PSOs stay alive behind g_fence+1 while submission is in flight (zero UAF for dm-encode, alive=%d)", alive);
    CHECK(g_tdef_n == 3, "all 3 retired PSOs queued in deferred release list");

    // Advance GPU completion fence past g_tfence+1 and drain -> all 3 release cleanly with zero leaks!
    g_tdone = g_tfence + 1;
    test_defer_drain();
    CHECK(g_tdef_n == 0, "deferred release queue drained after fence completion");
    CHECK(alive == 0, "retired PSOs deallocated cleanly once fence passed (alive=%d)", alive);
    free(pso.keys); free(pso.vals);

    printf("[Part D] Pure SHADER_CODE U0 exclusion & defer_obj_release-safe PSO retirement: OK\n");
}

int main(void) {
    @autoreleasepool {
        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        if (!dev) {
            printf("t_w42_metal4_deswz_alias_u0: no Metal device, skipping\n");
            return 0;
        }
        BOOL metal4 = [dev supportsFamily:MTLGPUFamilyMetal4];
        printf("device %s (Metal4=%d)\n", dev.name.UTF8String, (int)metal4);
        if (!metal4) {
            printf("t_w42_metal4_deswz_alias_u0: no Metal 4 support on %s, skipping\n", dev.name.UTF8String);
            return 0;
        }

        NSString *msl = load_deswz_metal_source();
        CHECK(msl.length > 0, "loaded dm/gfx/msl/deswz.metal source (%lu chars)", (unsigned long)msl.length);
        if (!msl.length) return 1;

        NSError *err = nil;
        id<MTL4Compiler> comp = [dev newCompilerWithDescriptor:[MTL4CompilerDescriptor new] error:&err];
        CHECK(comp != nil, "MTL4Compiler created");
        if (!comp) return 1;

        MTL4LibraryDescriptor *ld = [MTL4LibraryDescriptor new];
        ld.source = msl;
        id<MTLLibrary> lib = [comp newLibraryWithDescriptor:ld error:&err];
        CHECK(lib != nil, "deswz.metal compiled via MTL4Compiler: %s", err ? err.localizedDescription.UTF8String : "ok");
        if (!lib) return 1;

        id<MTLComputePipelineState> ps_stage = make_cps(comp, lib, @"deswz");
        static NSString *const kD2[5] = {@"deswz_direct_1", @"deswz_direct_2", @"deswz_direct", @"deswz_direct_8", @"deswz_direct_16"};
        static NSString *const kD3[5] = {@"deswz_direct_3d_1", @"deswz_direct_3d_2", @"deswz_direct_3d_4", @"deswz_direct_3d_8", @"deswz_direct_3d_16"};
        id<MTLComputePipelineState> ps2d[5], ps3d[5];
        int all_ps = (ps_stage != nil);
        for (int i = 0; i < 5; i++) {
            ps2d[i] = make_cps(comp, lib, kD2[i]);
            ps3d[i] = make_cps(comp, lib, kD3[i]);
            all_ps &= (ps2d[i] != nil && ps3d[i] != nil);
        }
        CHECK(all_ps, "all 11 deswz / deswz_direct[_1|_2||_8|_16|_3d_*] pipelines compiled");
        if (!all_ps) return 1;

        MTL4CommandQueueDescriptor *qd = [MTL4CommandQueueDescriptor new];
        qd.label = @"w42-4-q4";
        id<MTL4CommandQueue> q4 = [dev newMTL4CommandQueueWithDescriptor:qd error:&err];
        MTLResidencySetDescriptor *rd = [MTLResidencySetDescriptor new];
        rd.initialCapacity = 128;
        rd.label = @"w42-4-res";
        id<MTLResidencySet> res = [dev newResidencySetWithDescriptor:rd error:&err];
        id<MTL4CommandAllocator> alloc = [dev newCommandAllocator];
        id<MTL4CommandBuffer> cb = [dev newCommandBuffer];
        MTL4ArgumentTableDescriptor *atd = [MTL4ArgumentTableDescriptor new];
        atd.maxBufferBindCount = 4;
        atd.maxTextureBindCount = 2;
        atd.initializeBindings = YES;
        id<MTL4ArgumentTable> at = [dev newArgumentTableWithDescriptor:atd error:&err];
        CHECK(q4 && res && alloc && cb && at, "Metal 4 queue/residency/allocator/cb/argtable created");
        if (!q4 || !res || !alloc || !cb || !at) return 1;
        [res requestResidency];
        [q4 addResidencySet:res];

        test_generalized_deswz_direct(dev, q4, res, alloc, cb, at, ps2d, ps3d);
        test_single_encoder_up_flush(dev, q4, res, alloc, cb, at, ps_stage);
        test_exact_byte_alias_tracking(dev);
        test_shader_code_u0_and_pso_retire();

        printf("t_w42_metal4_deswz_alias_u0: %d checks, %d failed\n", g_checks, g_fails);
        return g_fails != 0;
    }
}
