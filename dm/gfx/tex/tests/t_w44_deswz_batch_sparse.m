// Wave 44 Track 2 (W44-2): Single-Dispatch Multi-Layer 2D_ARRAY/CUBE GPU Deswizzle,
// Batched GPU Sparse-Tile Compute Deswizzle, and Argument-Table Address Deduplication.
// Build & run (macOS 26+/27+, MTL_DEBUG_LAYER=1):
//   make -C dm/gfx/tex/tests t_w44_deswz_batch_sparse && MTL_DEBUG_LAYER=1 dm/gfx/tex/tests/t_w44_deswz_batch_sparse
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
#include "nvn_deswizzle_gpu.h"
#include "host_msl.h"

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
    for (size_t i = 0; i < n; i++) p[i] = (uint8_t)(seed * 37u + i * 73u + (i >> 5) * 19u + (i >> 11) * 53u + 0x5Au);
}

// Minimal host_msl shims so we link and test the production nvn_deswizzle_gpu.m directly against deswz.metal.
id<MTLLibrary> host_msl_lib(id<MTLDevice> dev, const char *name, NSError **e) {
    NSString *thisFile = @(__FILE__);
    NSString *dir = [thisFile stringByDeletingLastPathComponent];
    NSString *exeDir = [NSProcessInfo.processInfo.arguments.firstObject stringByDeletingLastPathComponent];
    NSString *fname = [NSString stringWithFormat:@"%s.metal", name];
    NSArray<NSString *> *candidates = @[
        [[exeDir stringByAppendingPathComponent:[@"../../msl" stringByAppendingPathComponent:fname]] stringByStandardizingPath],
        [[dir stringByAppendingPathComponent:[@"../../msl" stringByAppendingPathComponent:fname]] stringByStandardizingPath],
        [@"../../msl" stringByAppendingPathComponent:fname],
        [@"dm/gfx/msl" stringByAppendingPathComponent:fname],
    ];
    NSString *src = nil;
    for (NSString *path in candidates) {
        src = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
        if (src.length) break;
    }
    if (!src) { fprintf(stderr, "FAIL: could not locate %s.metal\n", name); return nil; }
    MTLCompileOptions *opt = [MTLCompileOptions new];
    NSError *ce = nil;
    id<MTLLibrary> lib = [dev newLibraryWithSource:src options:opt error:&ce];
    if (!lib) fprintf(stderr, "FAIL: compile %s.metal failed: %s\n", name, ce ? ce.localizedDescription.UTF8String : "nil");
    if (e) *e = ce;
    return lib;
}

static id<MTLComputePipelineState> make_cps_impl(id<MTL4Compiler> comp, id<MTLLibrary> lib, NSString *name,
                                                 MTLFunctionConstantValues *cv, BOOL simd, NSError **e) {
    MTL4LibraryFunctionDescriptor *fd = [MTL4LibraryFunctionDescriptor new];
    fd.library = lib;
    fd.name = name;
    MTL4ComputePipelineDescriptor *cpd = [MTL4ComputePipelineDescriptor new];
    if (cv) {
        MTL4SpecializedFunctionDescriptor *sfd = [MTL4SpecializedFunctionDescriptor new];
        sfd.functionDescriptor = fd;
        sfd.constantValues = cv;
        cpd.computeFunctionDescriptor = sfd;
    } else {
        cpd.computeFunctionDescriptor = fd;
    }
    if (simd) cpd.threadGroupSizeIsMultipleOfThreadExecutionWidth = YES;
    NSError *pe = nil;
    id<MTLComputePipelineState> ps = [comp newComputePipelineStateWithDescriptor:cpd compilerTaskOptions:nil error:&pe];
    if (!ps) fprintf(stderr, "FAIL: pipeline %s failed: %s\n", name.UTF8String, pe ? pe.localizedDescription.UTF8String : "nil");
    if (e) *e = pe;
    return ps;
}

id<MTLComputePipelineState> host_msl_cps(id<MTL4Compiler> comp, id<MTLLibrary> lib, NSString *name,
                                         MTLFunctionConstantValues *cv, NSError **e) {
    return make_cps_impl(comp, lib, name, cv, NO, e);
}

id<MTLComputePipelineState> host_msl_cps_simd(id<MTL4Compiler> comp, id<MTLLibrary> lib, NSString *name,
                                              MTLFunctionConstantValues *cv, NSError **e) {
    return make_cps_impl(comp, lib, name, cv, YES, e);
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
// Part 1: Multi-Layer Single-Dispatch nvn_deswz_gpu_encode_layers_b_m4 Parity
// =============================================================================
typedef struct {
    const char *name;
    nvn_texdesc d;
    unsigned layer0, nlayers;   // nlayers == 0 means all layers
    uint64_t src_off;
    size_t pitch_pad;
    size_t layer_pad;
} layers_case_t;

static void test_layers_parity(id<MTLDevice> dev, id<MTL4CommandQueue> q4, id<MTLResidencySet> res,
                               id<MTL4CommandAllocator> alloc, id<MTL4CommandBuffer> cb, id<MTL4ArgumentTable> at) {
    const layers_case_t cases[] = {
        {"R8 1Bpp 2DArray 65x37x7 mip4",           {NVN_TEXTURE_TARGET_2D_ARRAY, NVN_FORMAT_R8, 0, 1, 65, 37, 7, 4, 0, 0},              0, 0, 19,  0,   0},
        {"R16F 2Bpp 2DArray 35x21x9 mip3 subrun",  {NVN_TEXTURE_TARGET_2D_ARRAY, NVN_FORMAT_R16F, 0, 1, 35, 21, 9, 3, 0, 0},            2, 5, 14, 16,  64},
        {"RGBA8 4Bpp 2DArray 129x77x8 mip4",       {NVN_TEXTURE_TARGET_2D_ARRAY, NVN_FORMAT_RGBA8, 0, 1, 129, 77, 8, 4, 0, 0},          0, 0, 64,  0,   0},
        {"RGBA8 4Bpp Cube 64x64x6 mip4",           {NVN_TEXTURE_TARGET_CUBEMAP, NVN_FORMAT_RGBA8, 0, 1, 64, 64, 1, 4, 0, 0},            0, 6, 32,  0,   0},
        {"RGBA16F 8Bpp CubeArr 33x33x18 mip3",     {NVN_TEXTURE_TARGET_CUBEMAP_ARRAY, NVN_FORMAT_RGBA16F, 0, 1, 33, 33, 18, 3, 0, 0},   3, 12, 48, 8, 128},
        {"RGBA32F 16Bpp 2DArray 37x19x5 mip3",     {NVN_TEXTURE_TARGET_2D_ARRAY, NVN_FORMAT_RGBA32F, 0, 1, 37, 19, 5, 3, 0, 0},         0, 0, 16,  0,   0},
        {"RGBA8 4Bpp 1DArray 131x11 mip3",         {NVN_TEXTURE_TARGET_1D_ARRAY, NVN_FORMAT_RGBA8, 0, 1, 131, 11, 1, 3, 0, 0},          1, 8, 12,  0,   0},
        {"BC7 2DArray 133x101x11 mip4",            {NVN_TEXTURE_TARGET_2D_ARRAY, NVN_FORMAT_BPTC_UNORM, 0, 1, 133, 101, 11, 4, 0, 0},   0, 0, 64,  0,   0},
        {"ASTC_4x4 2DArray 256x256x121 mip3",      {NVN_TEXTURE_TARGET_2D_ARRAY, NVN_FORMAT_RGBA_ASTC_4x4, 0, 1, 256, 256, 121, 3, 0, 0}, 0, 121, 0, 0, 0},
        {"ASTC_6x6 2DArray 1365x1365x90 mip2",     {NVN_TEXTURE_TARGET_2D_ARRAY, NVN_FORMAT_RGBA_ASTC_6x6, 0, 1, 1365, 1365, 90, 2, 0, 0}, 0, 90, 0, 0, 0},
        {"ASTC_6x6 2DArray 135x97x9 mip3 subrun",  {NVN_TEXTURE_TARGET_2D_ARRAY, NVN_FORMAT_RGBA_ASTC_6x6, 0, 1, 135, 97, 9, 3, 0, 0},  2, 6, 80, 32,  96},
        {"ASTC_8x8 2DArray 200x164x7 mip3",        {NVN_TEXTURE_TARGET_2D_ARRAY, NVN_FORMAT_RGBA_ASTC_8x8, 0, 1, 200, 164, 7, 3, 0, 0}, 0, 0, 16,  0,   0},
    };
    const size_t ncases = sizeof(cases) / sizeof(cases[0]);
    id<MTLBuffer> pBuf = [dev newBufferWithLength:4096 options:MTLResourceStorageModeShared];
    [res addAllocation:pBuf];
    [res commit];

    int verified = 0;
    for (int gob2 = 0; gob2 <= 1; gob2++) {
        nvn_gob_switch2 = gob2;
        for (size_t ci = 0; ci < ncases; ci++) {
            const layers_case_t *tc = &cases[ci];
            nvn_texlayout L; nvn_tex_layout(&tc->d, &L);
            unsigned levels = tc->d.levels ? tc->d.levels : 1;
            unsigned layer0 = tc->layer0;
            unsigned nlayers = tc->nlayers ? tc->nlayers : L.layers;

            // Fill raw swizzled storage directly with deterministic bytes (fast even for 1365x1365x90!)
            size_t src_total = (size_t)(tc->src_off + L.size + 64);
            uint8_t *swz_src = malloc(src_total);
            CHECK(swz_src != NULL, "%s gob2=%d alloc swz_src (%zu bytes)", tc->name, gob2, src_total);
            if (!swz_src) continue;
            fill_pattern(swz_src, src_total, (uint32_t)(ci * 41 + gob2 * 97 + 13));

            size_t dst_total = 0;
            for (unsigned l = 0; l < levels; l++) {
                uint32_t rb, rows, slices, bpb; uint64_t base; unsigned th, td;
                nvn_deswizzle_geom(&tc->d, l, layer0, &rb, &rows, &slices, &base, &th, &td, &bpb);
                size_t pitch = (size_t)rb + tc->pitch_pad;
                size_t lstride = pitch * rows + tc->layer_pad;
                dst_total += lstride * nlayers;
            }
            const size_t guard = 256;
            id<MTLBuffer> srcBuf = [dev newBufferWithBytes:swz_src length:src_total options:MTLResourceStorageModeShared];
            id<MTLBuffer> dstBuf = [dev newBufferWithLength:(dst_total + guard * 2) options:MTLResourceStorageModeShared];
            uint8_t *cpu_ref = malloc(dst_total + guard * 2);
            CHECK(srcBuf && dstBuf && cpu_ref, "%s gob2=%d buffers allocated (dst=%zu)", tc->name, gob2, dst_total);
            if (!srcBuf || !dstBuf || !cpu_ref) { free(swz_src); free(cpu_ref); continue; }
            memset(dstBuf.contents, 0xCD, dst_total + guard * 2);
            memset(cpu_ref, 0xCD, dst_total + guard * 2);

            [res addAllocation:srcBuf];
            [res addAllocation:dstBuf];
            [res commit];

            [alloc reset];
            [cb beginCommandBufferWithAllocator:alloc];
            id<MTL4ComputeCommandEncoder> ce = [cb computeCommandEncoder];
            [ce setArgumentTable:at];
            int bound = NVN_DESWZ_BOUND_NONE;

            size_t off = guard;
            for (unsigned l = 0; l < levels; l++) {
                uint32_t rb, rows, slices, bpb; uint64_t base; unsigned th, td;
                nvn_deswizzle_geom(&tc->d, l, layer0, &rb, &rows, &slices, &base, &th, &td, &bpb);
                size_t pitch = (size_t)rb + tc->pitch_pad;
                size_t lstride = pitch * rows + tc->layer_pad;
                int rc = nvn_deswz_gpu_encode_layers_b_m4(ce, at, &bound, pBuf, l * 64u, srcBuf, tc->src_off,
                                                          &tc->d, l, layer0, nlayers, dstBuf, off, pitch, lstride);
                CHECK(rc == 0, "%s gob2=%d L%u encode_layers rc=%d", tc->name, gob2, l, rc);
                for (unsigned s = 0; s < nlayers; s++) {
                    int crc = nvn_deswizzle(&tc->d, l, layer0 + s, swz_src + tc->src_off, cpu_ref + off + (size_t)s * lstride, pitch);
                    CHECK(crc == 0, "%s gob2=%d L%u layer=%u CPU nvn_deswizzle rc=%d", tc->name, gob2, l, layer0 + s, crc);
                }
                off += lstride * nlayers;
            }
            [ce barrierAfterStages:MTLStageAll beforeQueueStages:MTLStageAll visibilityOptions:MTL4VisibilityOptionDevice];
            [ce endEncoding];

            CHECK(commit_wait_m4(q4, cb, NULL), "%s gob2=%d GPU commit succeeded", tc->name, gob2);
            int eq = (memcmp(dstBuf.contents, cpu_ref, dst_total + guard * 2) == 0);
            CHECK(eq, "%s gob2=%d bit-exact vs CPU nvn_deswizzle (%zu bytes, guard preserved)", tc->name, gob2, dst_total);
            if (eq) verified++;

            [res removeAllocation:srcBuf];
            [res removeAllocation:dstBuf];
            [res commit];
            free(swz_src);
            free(cpu_ref);
        }
    }
    nvn_gob_switch2 = 0;

    // Negative / validation checks
    {
        id<MTLBuffer> tmp = [dev newBufferWithLength:4096 options:MTLResourceStorageModeShared];
        [res addAllocation:tmp]; [res commit];
        [alloc reset]; [cb beginCommandBufferWithAllocator:alloc];
        id<MTL4ComputeCommandEncoder> ce = [cb computeCommandEncoder];
        [ce setArgumentTable:at];
        int bound = NVN_DESWZ_BOUND_NONE;
        nvn_texdesc d3 = {NVN_TEXTURE_TARGET_3D, NVN_FORMAT_RGBA8, 0, 1, 16, 16, 4, 1, 0, 0};
        CHECK(nvn_deswz_gpu_encode_layers_b_m4(ce, at, &bound, pBuf, 0, tmp, 0, &d3, 0, 0, 1, tmp, 0, 64, 1024) == -1, "rejects 3D slices > 1");
        nvn_texdesc da = {NVN_TEXTURE_TARGET_2D_ARRAY, NVN_FORMAT_RGBA8, 0, 1, 16, 16, 4, 1, 0, 0};
        CHECK(nvn_deswz_gpu_encode_layers_b_m4(ce, at, &bound, pBuf, 0, tmp, 0, &da, 0, 0, 0, tmp, 0, 64, 1024) == -1, "rejects nlayers == 0");
        CHECK(nvn_deswz_gpu_encode_layers_b_m4(ce, at, &bound, pBuf, 0, tmp, 0, &da, 0, 2, 3, tmp, 0, 64, 1024) == -1, "rejects layer0+nlayers > layers");
        CHECK(nvn_deswz_gpu_encode_layers_b_m4(ce, at, &bound, pBuf, 0, tmp, 0, &da, 0, 0, 2, tmp, 0, 32, 1024) == -1, "rejects pitch < row_bytes");
        [ce endEncoding];
        CHECK(commit_wait_m4(q4, cb, NULL), "validation empty cb succeeded");
        [res removeAllocation:tmp]; [res commit];
    }

    [res removeAllocation:pBuf];
    [res commit];
    printf("[Part 1] Multi-layer single-dispatch deswz_layers (1/2/4/8/16-bpb, BC7, ASTC_4x4/6x6/8x8, 90x1365^2, 121-layer, gob2=0&1): %d/%zu bit-exact\n",
           verified, ncases * 2);
}

// =============================================================================
// Part 2: Batched GPU Sparse-Tile nvn_deswz_gpu_tiles_b_m4 Parity
// =============================================================================
typedef struct {
    const char *name;
    nvn_texdesc d;
    unsigned level;
    uint32_t tx, ty;
    size_t custom_pitch;   // 0 -> standard 64 KB tile pitch trb
} sparse_case_t;

static void test_sparse_tiles_parity(id<MTLDevice> dev, id<MTL4CommandQueue> q4, id<MTLResidencySet> res,
                                     id<MTL4CommandAllocator> alloc, id<MTL4CommandBuffer> cb, id<MTL4ArgumentTable> at) {
    // Cover th = 1, 2, 3, 4, 5 across BC7, ASTC_4x4, ASTC_8x8, RGBA8, RGBA16F, R8 + interior & partial right/bottom/corner edge tiles
    const sparse_case_t cases[] = {
        // BC7 (16 Bpb, 4x4 blocks): sparse tile 256x256 texels -> 64x64 blocks -> row_bytes=1024, rows=64 -> th=3
        {"BC7 interior (0,0) th=3",            {NVN_TEXTURE_TARGET_2D, NVN_FORMAT_BPTC_UNORM, NVN_TEXTURE_FLAGS_SPARSE, 1, 300, 292, 1, 4, 0, 0},     0, 0, 0, 0},
        {"BC7 right edge (1,0) th=3",          {NVN_TEXTURE_TARGET_2D, NVN_FORMAT_BPTC_UNORM, NVN_TEXTURE_FLAGS_SPARSE, 1, 300, 292, 1, 4, 0, 0},     0, 1, 0, 0},
        {"BC7 bottom edge (0,1) th=3",         {NVN_TEXTURE_TARGET_2D, NVN_FORMAT_BPTC_UNORM, NVN_TEXTURE_FLAGS_SPARSE, 1, 300, 292, 1, 4, 0, 0},     0, 0, 1, 0},
        {"BC7 corner edge (1,1) th=3",         {NVN_TEXTURE_TARGET_2D, NVN_FORMAT_BPTC_UNORM, NVN_TEXTURE_FLAGS_SPARSE, 1, 300, 292, 1, 4, 0, 0},     0, 1, 1, 0},
        // ASTC_4x4 (16 Bpb, 4x4 blocks): odd 307x275
        {"ASTC_4x4 interior (0,0) th=3",       {NVN_TEXTURE_TARGET_2D, NVN_FORMAT_RGBA_ASTC_4x4, NVN_TEXTURE_FLAGS_SPARSE, 1, 307, 275, 1, 4, 0, 0},  0, 0, 0, 0},
        {"ASTC_4x4 corner edge (1,1) th=3",    {NVN_TEXTURE_TARGET_2D, NVN_FORMAT_RGBA_ASTC_4x4, NVN_TEXTURE_FLAGS_SPARSE, 1, 307, 275, 1, 4, 0, 0},  0, 1, 1, 0},
        // ASTC_8x8 (16 Bpb, 8x8 blocks): 600x580
        {"ASTC_8x8 interior (0,0) th=3",       {NVN_TEXTURE_TARGET_2D, NVN_FORMAT_RGBA_ASTC_8x8, NVN_TEXTURE_FLAGS_SPARSE, 1, 600, 580, 1, 4, 0, 0},  0, 0, 0, 0},
        {"ASTC_8x8 corner edge (1,1) th=3",    {NVN_TEXTURE_TARGET_2D, NVN_FORMAT_RGBA_ASTC_8x8, NVN_TEXTURE_FLAGS_SPARSE, 1, 600, 580, 1, 4, 0, 0},  0, 1, 1, 0},
        // RGBA8 (4 Bpb, 1x1): sparse tile 128x128 -> row_bytes=512, rows=128 -> th=4
        {"RGBA8 interior (0,0) th=4",          {NVN_TEXTURE_TARGET_2D, NVN_FORMAT_RGBA8, NVN_TEXTURE_FLAGS_SPARSE, 1, 193, 147, 1, 4, 0, 0},          0, 0, 0, 0},
        {"RGBA8 right edge (1,0) th=4",        {NVN_TEXTURE_TARGET_2D, NVN_FORMAT_RGBA8, NVN_TEXTURE_FLAGS_SPARSE, 1, 193, 147, 1, 4, 0, 0},          0, 1, 0, 0},
        {"RGBA8 bottom edge (0,1) th=4",       {NVN_TEXTURE_TARGET_2D, NVN_FORMAT_RGBA8, NVN_TEXTURE_FLAGS_SPARSE, 1, 193, 147, 1, 4, 0, 0},          0, 0, 1, 0},
        {"RGBA8 corner odd (1,1) th=4",        {NVN_TEXTURE_TARGET_2D, NVN_FORMAT_RGBA8, NVN_TEXTURE_FLAGS_SPARSE, 1, 193, 147, 1, 4, 0, 0},          0, 1, 1, 0},
        // RGBA16F (8 Bpb, 1x1): sparse tile 128x64 -> row_bytes=1024, rows=64 -> th=3
        {"RGBA16F interior (0,0) th=3",        {NVN_TEXTURE_TARGET_2D, NVN_FORMAT_RGBA16F, NVN_TEXTURE_FLAGS_SPARSE, 1, 133, 131, 1, 4, 0, 0},        0, 0, 0, 0},
        {"RGBA16F corner (1,2) th=3",          {NVN_TEXTURE_TARGET_2D, NVN_FORMAT_RGBA16F, NVN_TEXTURE_FLAGS_SPARSE, 1, 133, 131, 1, 4, 0, 0},        0, 1, 2, 0},
        // R8 (1 Bpb, 1x1): odd width 517 -> partial <16B tail (5 bytes!)
        {"R8 right tail 5B (2,0)",             {NVN_TEXTURE_TARGET_2D, NVN_FORMAT_R8, NVN_TEXTURE_FLAGS_SPARSE, 1, 517, 275, 1, 4, 0, 0},             0, 2, 0, 0},
        {"R8 corner tail 5Bx19 (2,1)",         {NVN_TEXTURE_TARGET_2D, NVN_FORMAT_R8, NVN_TEXTURE_FLAGS_SPARSE, 1, 517, 275, 1, 4, 0, 0},             0, 2, 1, 0},
        // Explicit th=1 (height 16 block rows) and th=2 (height 32 block rows) via lower mip levels / small heights
        {"RGBA8 th=2 (height 32, w=2060)",     {NVN_TEXTURE_TARGET_2D, NVN_FORMAT_RGBA8, 0, 1, 515, 29, 1, 1, 0, 0},                                  0, 0, 0, 0},
        {"RGBA8 th=1 (height 16, w=1030)",     {NVN_TEXTURE_TARGET_2D, NVN_FORMAT_RGBA8, 0, 1, 1030, 13, 1, 1, 0, 0},                                 0, 0, 0, 0},
        {"RGBA32F th=2 (16Bpp 256x32)",        {NVN_TEXTURE_TARGET_2D, NVN_FORMAT_RGBA32F, 0, 1, 133, 27, 1, 1, 0, 0},                                0, 0, 0, 0},
        // Odd unaligned custom dst_pitch (e.g. row_bytes = 20 bytes)
        {"RGBA8 odd pitch=20 corner",          {NVN_TEXTURE_TARGET_2D, NVN_FORMAT_RGBA8, NVN_TEXTURE_FLAGS_SPARSE, 1, 133, 135, 1, 4, 0, 0},          0, 1, 1, 20},
    };
    const uint32_t ncases = (uint32_t)(sizeof(cases) / sizeof(cases[0]));
    const size_t tile_bytes = 65536u;
    const size_t guard = 256u;

    id<MTLBuffer> rawBuf = [dev newBufferWithLength:(size_t)ncases * tile_bytes + 4096u options:MTLResourceStorageModeShared];
    id<MTLBuffer> dstBuf = [dev newBufferWithLength:(size_t)ncases * (tile_bytes + guard) + guard options:MTLResourceStorageModeShared];
    id<MTLBuffer> prmBuf = [dev newBufferWithLength:4096 options:MTLResourceStorageModeShared];
    uint8_t *cpu_ref = malloc((size_t)ncases * (tile_bytes + guard) + guard);
    [res addAllocation:rawBuf];
    [res addAllocation:dstBuf];
    [res addAllocation:prmBuf];
    [res commit];

    uint32_t th_mask = 0;
    int total_ok = 0;
    for (int gob2 = 0; gob2 <= 1; gob2++) {
        nvn_gob_switch2 = gob2;
        memset(dstBuf.contents, 0xAB, dstBuf.length);
        memset(cpu_ref, 0xAB, dstBuf.length);
        uint32_t desc_off = (uint32_t)((size_t)ncases * tile_bytes);
        nvn_deswz_sparse_tile *descs = (nvn_deswz_sparse_tile *)((uint8_t *)rawBuf.contents + desc_off);

        for (uint32_t i = 0; i < ncases; i++) {
            const sparse_case_t *tc = &cases[i];
            uint32_t raw_off = i * (uint32_t)tile_bytes;
            uint32_t dst_off = (uint32_t)guard + i * (uint32_t)(tile_bytes + guard);
            fill_pattern((uint8_t *)rawBuf.contents + raw_off, tile_bytes, (uint32_t)(i * 71 + gob2 * 131 + 7));

            uint32_t rb, rows, slices, bpb; uint64_t base; unsigned th, td;
            int grc = nvn_deswizzle_geom(&tc->d, tc->level, 0, &rb, &rows, &slices, &base, &th, &td, &bpb);
            CHECK(grc == 0, "%s geom ok", tc->name);
            th_mask |= (1u << th);
            size_t pitch = tc->custom_pitch ? tc->custom_pitch : (size_t)((128u >> th) * 64u);

            int drc = nvn_deswz_gpu_tile_desc(&tc->d, tc->level, tc->tx, tc->ty, raw_off, dst_off, pitch, &descs[i]);
            CHECK(drc == 1, "%s gob2=%d tile_desc rc=%d (th=%u)", tc->name, gob2, drc, th);

            uint32_t cpu_wb = 0, cpu_rows = 0;
            int crc = nvn_deswizzle_tile(&tc->d, tc->level, tc->tx, tc->ty,
                                         (const uint8_t *)rawBuf.contents + raw_off,
                                         cpu_ref + dst_off, pitch, &cpu_wb, &cpu_rows);
            CHECK(crc == 0 && cpu_wb == descs[i].row_bytes && cpu_rows == descs[i].rows,
                  "%s gob2=%d CPU vs GPU tile geom match (wb %u/%u, rows %u/%u)",
                  tc->name, gob2, cpu_wb, descs[i].row_bytes, cpu_rows, descs[i].rows);
        }

        // Single batched compute dispatch for ALL ncases mixed-format/mixed-th tiles!
        [alloc reset];
        [cb beginCommandBufferWithAllocator:alloc];
        id<MTL4ComputeCommandEncoder> ce = [cb computeCommandEncoder];
        [ce setArgumentTable:at];
        int bound = NVN_DESWZ_BOUND_NONE;
        int rc = nvn_deswz_gpu_tiles_b_m4(ce, at, &bound, prmBuf, 0, rawBuf, 0, dstBuf, 0, rawBuf, desc_off, descs, ncases);
        CHECK(rc == 0 && bound == NVN_DESWZ_BOUND_SPARSE, "gob2=%d batched sparse dispatch rc=%d bound=%d", gob2, rc, bound);
        [ce barrierAfterStages:MTLStageAll beforeQueueStages:MTLStageAll visibilityOptions:MTL4VisibilityOptionDevice];
        [ce endEncoding];
        CHECK(commit_wait_m4(q4, cb, NULL), "gob2=%d batched sparse commit succeeded", gob2);

        for (uint32_t i = 0; i < ncases; i++) {
            uint32_t dst_off = (uint32_t)guard + i * (uint32_t)(tile_bytes + guard);
            int eq = (memcmp((const uint8_t *)dstBuf.contents + dst_off - guard, cpu_ref + dst_off - guard, tile_bytes + guard) == 0);
            CHECK(eq, "%s gob2=%d sparse tile bit-exact vs CPU nvn_deswizzle_tile (including guards)", cases[i].name, gob2);
            if (eq) total_ok++;
        }
        CHECK(memcmp((const uint8_t *)dstBuf.contents + dstBuf.length - guard, cpu_ref + dstBuf.length - guard, guard) == 0,
              "gob2=%d trailing guard intact", gob2);
    }
    nvn_gob_switch2 = 0;

    // Out-of-bounds tile returns 0 (matching nvn_deswizzle_tile)
    {
        nvn_deswz_sparse_tile dummy = {0};
        nvn_texdesc d = {NVN_TEXTURE_TARGET_2D, NVN_FORMAT_BPTC_UNORM, NVN_TEXTURE_FLAGS_SPARSE, 1, 300, 292, 1, 4, 0, 0};
        CHECK(nvn_deswz_gpu_tile_desc(&d, 0, 5, 0, 0, 0, 1024, &dummy) == 0, "out-of-bounds tile returns 0");
    }

    CHECK((th_mask & 0x1Eu) == 0x1Eu, "tested all th=1..4 (th_mask=%#x)", th_mask);
    [res removeAllocation:rawBuf];
    [res removeAllocation:dstBuf];
    [res removeAllocation:prmBuf];
    [res commit];
    free(cpu_ref);
    printf("[Part 2] Batched sparse-tile deswz_sparse_tiles (th_mask=%#x, interior+edge, gob2=0&1): %d/%u tiles bit-exact\n",
           th_mask, total_ok, ncases * 2);
}

// =============================================================================
// Part 3: Address Deduplication & Mixed-Pipeline Encoder Transitions
// =============================================================================
static void test_mixed_bound_dedup(id<MTLDevice> dev, id<MTL4CommandQueue> q4, id<MTLResidencySet> res,
                                   id<MTL4CommandAllocator> alloc, id<MTL4CommandBuffer> cb, id<MTL4ArgumentTable> at) {
    nvn_texdesc dA = {NVN_TEXTURE_TARGET_2D_ARRAY, NVN_FORMAT_RGBA8, 0, 1, 64, 32, 4, 2, 0, 0};
    nvn_texdesc dB = {NVN_TEXTURE_TARGET_2D, NVN_FORMAT_BPTC_UNORM, NVN_TEXTURE_FLAGS_SPARSE, 1, 256, 256, 1, 1, 0, 0};
    nvn_texlayout LA; nvn_tex_layout(&dA, &LA);

    id<MTLBuffer> src1 = [dev newBufferWithLength:(size_t)LA.size + 64 options:MTLResourceStorageModeShared];
    id<MTLBuffer> src2 = [dev newBufferWithLength:65536u + 4096u options:MTLResourceStorageModeShared];
    id<MTLBuffer> dst1 = [dev newBufferWithLength:(size_t)(64 * 32 * 4 * 4 + 32 * 16 * 4 * 4 + 256) options:MTLResourceStorageModeShared];
    id<MTLBuffer> dst2 = [dev newBufferWithLength:65536u + 256u options:MTLResourceStorageModeShared];
    id<MTLBuffer> prm  = [dev newBufferWithLength:4096 options:MTLResourceStorageModeShared];
    fill_pattern(src1.contents, src1.length, 303);
    fill_pattern(src2.contents, 65536u, 404);
    memset(dst1.contents, 0, dst1.length);
    memset(dst2.contents, 0, dst2.length);
    [res addAllocation:src1]; [res addAllocation:src2]; [res addAllocation:dst1]; [res addAllocation:dst2]; [res addAllocation:prm];
    [res commit];

    nvn_deswz_sparse_tile td = {0};
    CHECK(nvn_deswz_gpu_tile_desc(&dB, 0, 0, 0, 0, 0, 1024, &td) == 1, "mixed: sparse tile desc ok");
    memcpy((uint8_t *)src2.contents + 65536u, &td, sizeof td);

    [alloc reset];
    [cb beginCommandBufferWithAllocator:alloc];
    id<MTL4ComputeCommandEncoder> ce = [cb computeCommandEncoder];
    [ce setArgumentTable:at];
    int bound = NVN_DESWZ_BOUND_NONE;

    // 1. deswz_layers on (src1, dst1) level 0
    size_t l0_layer = 64 * 32 * 4;
    size_t l1_off = l0_layer * 4;
    CHECK(nvn_deswz_gpu_encode_layers_b_m4(ce, at, &bound, prm, 0, src1, 0, &dA, 0, 0, 4, dst1, 0, 64 * 4, l0_layer) == 0, "mixed: layers L0");
    // 2. deswz (single-layer) on same (src1, dst1) level 1 layer 0 -> tests src/dst dedup across pipeline switch!
    CHECK(nvn_deswz_gpu_encode_b_m4(ce, at, &bound, prm, 64, src1, 0, &dA, 1, 0, dst1, l1_off, 32 * 4) == 0, "mixed: stage L1 y0");
    // 3. deswz_sparse_tiles on different (src2, dst2) -> tests cache update on buffer switch!
    CHECK(nvn_deswz_gpu_tiles_b_m4(ce, at, &bound, prm, 128, src2, 0, dst2, 0, src2, 65536u, &td, 1) == 0, "mixed: sparse tile");
    // 4. back to deswz_layers on (src1, dst1) level 1 layers 1..3 -> tests cache restore back to (src1, dst1)!
    size_t l1_layer = 32 * 16 * 4;
    CHECK(nvn_deswz_gpu_encode_layers_b_m4(ce, at, &bound, prm, 192, src1, 0, &dA, 1, 1, 3, dst1, l1_off + l1_layer, 32 * 4, l1_layer) == 0, "mixed: layers L1 y1..3");

    [ce barrierAfterStages:MTLStageAll beforeQueueStages:MTLStageAll visibilityOptions:MTL4VisibilityOptionDevice];
    [ce endEncoding];
    CHECK(commit_wait_m4(q4, cb, NULL), "mixed: GPU commit succeeded");

    uint8_t *ref1 = calloc(1, dst1.length);
    uint8_t *ref2 = calloc(1, dst2.length);
    for (unsigned y = 0; y < 4; y++) nvn_deswizzle(&dA, 0, y, src1.contents, ref1 + y * l0_layer, 64 * 4);
    for (unsigned y = 0; y < 4; y++) nvn_deswizzle(&dA, 1, y, src1.contents, ref1 + l1_off + y * l1_layer, 32 * 4);
    uint32_t wb = 0, rows = 0;
    nvn_deswizzle_tile(&dB, 0, 0, 0, src2.contents, ref2, 1024, &wb, &rows);
    CHECK(memcmp(dst1.contents, ref1, l1_off + 4 * l1_layer) == 0, "mixed: dst1 bit-exact across pipeline+buffer switches");
    CHECK(memcmp(dst2.contents, ref2, 65536u) == 0, "mixed: dst2 bit-exact across pipeline+buffer switches");

    [res removeAllocation:src1]; [res removeAllocation:src2]; [res removeAllocation:dst1]; [res removeAllocation:dst2]; [res removeAllocation:prm];
    [res commit];
    free(ref1); free(ref2);
    printf("[Part 3] Mixed pipeline & address-cache transitions (STAGE <-> LAYERS <-> SPARSE): PASS\n");
}

// =============================================================================
// Part 4: Before/After CPU + GPU Microbenchmarks on Apple M4 Max
// =============================================================================
static void bench_array_and_sparse(id<MTLDevice> dev, id<MTL4CommandQueue> q4, id<MTLResidencySet> res,
                                   id<MTL4CommandAllocator> alloc, id<MTL4CommandBuffer> cb, id<MTL4ArgumentTable> at) {
    double ns_scale = mach_ns_scale();

    // --- Bench A: 121-layer ASTC_4x4 2D-array upload (256x256x121, 5 mips) ---
    {
        enum { NLAYERS = 121, NLEVELS = 5, WARMUP = 4, ITERS = 30 };
        nvn_texdesc d = {NVN_TEXTURE_TARGET_2D_ARRAY, NVN_FORMAT_RGBA_ASTC_4x4, 0, 1, 256, 256, NLAYERS, NLEVELS, 0, 0};
        nvn_texlayout L; nvn_tex_layout(&d, &L);
        size_t total_dst = 0, pitches[NLEVELS], lbytes[NLEVELS];
        for (unsigned l = 0; l < NLEVELS; l++) {
            uint32_t rb, rows, slices, bpb; uint64_t base; unsigned th, td;
            nvn_deswizzle_geom(&d, l, 0, &rb, &rows, &slices, &base, &th, &td, &bpb);
            pitches[l] = rb;
            lbytes[l] = (size_t)rb * rows;
            total_dst += lbytes[l] * NLAYERS;
        }
        id<MTLBuffer> srcBuf = [dev newBufferWithLength:(size_t)L.size options:MTLResourceStorageModeShared];
        id<MTLBuffer> dstBuf = [dev newBufferWithLength:total_dst options:MTLResourceStorageModePrivate];
        id<MTLBuffer> prmBuf = [dev newBufferWithLength:(size_t)NLAYERS * NLEVELS * 64u options:MTLResourceStorageModeShared];
        fill_pattern(srcBuf.contents, (size_t)L.size, 777);
        [res addAllocation:srcBuf]; [res addAllocation:dstBuf]; [res addAllocation:prmBuf]; [res commit];

        double old_cpu_us = 0, old_gpu_ms = 0, new_cpu_us = 0, new_gpu_ms = 0;
        for (int it = 0; it < WARMUP + ITERS; it++) {
            // BEFORE: 121 single-layer dispatches per mip (605 dispatches)
            [alloc reset];
            uint64_t t0 = mach_absolute_time();
            [cb beginCommandBufferWithAllocator:alloc];
            id<MTL4ComputeCommandEncoder> ce = [cb computeCommandEncoder];
            [ce setArgumentTable:at];
            int bound = NVN_DESWZ_BOUND_NONE;
            size_t off = 0, pcell = 0;
            for (unsigned l = 0; l < NLEVELS; l++) {
                for (unsigned y = 0; y < NLAYERS; y++) {
                    nvn_deswz_gpu_encode_b_m4(ce, at, &bound, prmBuf, pcell, srcBuf, 0, &d, l, y, dstBuf, off, pitches[l]);
                    pcell += 64u;
                    off += lbytes[l];
                }
            }
            [ce barrierAfterStages:MTLStageAll beforeQueueStages:MTLStageAll visibilityOptions:MTL4VisibilityOptionDevice];
            [ce endEncoding];
            uint64_t dt = mach_absolute_time() - t0;
            double gms = 0;
            CHECK(commit_wait_m4(q4, cb, &gms), "Bench A old iter %d ok", it);
            if (it >= WARMUP) { old_cpu_us += (dt * ns_scale) / 1e3; old_gpu_ms += gms; }

            // AFTER: 1 batched multi-layer dispatch per mip (5 dispatches)
            [alloc reset];
            t0 = mach_absolute_time();
            [cb beginCommandBufferWithAllocator:alloc];
            ce = [cb computeCommandEncoder];
            [ce setArgumentTable:at];
            bound = NVN_DESWZ_BOUND_NONE;
            off = 0; pcell = 0;
            for (unsigned l = 0; l < NLEVELS; l++) {
                nvn_deswz_gpu_encode_layers_b_m4(ce, at, &bound, prmBuf, pcell, srcBuf, 0, &d, l, 0, NLAYERS, dstBuf, off, pitches[l], lbytes[l]);
                pcell += 64u;
                off += lbytes[l] * NLAYERS;
            }
            [ce barrierAfterStages:MTLStageAll beforeQueueStages:MTLStageAll visibilityOptions:MTL4VisibilityOptionDevice];
            [ce endEncoding];
            dt = mach_absolute_time() - t0;
            gms = 0;
            CHECK(commit_wait_m4(q4, cb, &gms), "Bench A new iter %d ok", it);
            if (it >= WARMUP) { new_cpu_us += (dt * ns_scale) / 1e3; new_gpu_ms += gms; }
        }
        old_cpu_us /= ITERS; old_gpu_ms /= ITERS; new_cpu_us /= ITERS; new_gpu_ms /= ITERS;
        printf("[Bench A] 121-layer ASTC_4x4 256x256 (5 mips, %.2f MB):\n"
               "  BEFORE (605 single-layer dispatches): CPU encode %.1f us | GPU %.3f ms\n"
               "  AFTER  (  5 batched-layer dispatches): CPU encode %.1f us | GPU %.3f ms\n"
               "  Speedup: CPU %.2fx | GPU %.2fx\n",
               (double)total_dst / (1024.0 * 1024.0),
               old_cpu_us, old_gpu_ms, new_cpu_us, new_gpu_ms,
               new_cpu_us > 0 ? old_cpu_us / new_cpu_us : 0.0,
               new_gpu_ms > 0 ? old_gpu_ms / new_gpu_ms : 0.0);

        [res removeAllocation:srcBuf]; [res removeAllocation:dstBuf]; [res removeAllocation:prmBuf]; [res commit];
    }

    // --- Bench B: 128-tile 64 KB sparse burst (8 MB, BC7 4096x4096) ---
    {
        enum { NTILES = 128, WARMUP = 4, ITERS = 30 };
        const size_t tile_bytes = 65536u;
        const size_t burst_bytes = (size_t)NTILES * tile_bytes;
        nvn_texdesc d = {NVN_TEXTURE_TARGET_2D, NVN_FORMAT_BPTC_UNORM, NVN_TEXTURE_FLAGS_SPARSE, 1, 4096, 4096, 1, 4, 0, 0};
        uint8_t *guest_mem = malloc(burst_bytes);
        uint8_t *cpu_tmp = malloc(tile_bytes);
        fill_pattern(guest_mem, burst_bytes, 909);

        id<MTLBuffer> rawBuf = [dev newBufferWithLength:burst_bytes + 4096u options:MTLResourceStorageModeShared];
        id<MTLBuffer> stgBuf = [dev newBufferWithLength:burst_bytes options:MTLResourceStorageModeShared];
        id<MTLBuffer> prmBuf = [dev newBufferWithLength:4096 options:MTLResourceStorageModeShared];
        [res addAllocation:rawBuf]; [res addAllocation:stgBuf]; [res addAllocation:prmBuf]; [res commit];

        double cpu_old_us = 0, cpu_lock_new_us = 0, cpu_enc_new_us = 0, gpu_new_ms = 0;
        for (int it = 0; it < WARMUP + ITERS; it++) {
            // BEFORE: copy + CPU nvn_deswizzle_tile under g_sp_mu for 128 tiles
            uint64_t t0 = mach_absolute_time();
            for (uint32_t i = 0; i < NTILES; i++) {
                memcpy(cpu_tmp, guest_mem + (size_t)i * tile_bytes, tile_bytes);
                uint32_t wb = 0, rows = 0;
                nvn_deswizzle_tile(&d, 0, i & 15u, i >> 4, cpu_tmp, (uint8_t *)stgBuf.contents + (size_t)i * tile_bytes, 1024u, &wb, &rows);
            }
            uint64_t dt_old = mach_absolute_time() - t0;

            // AFTER: copy raw tiles into rawBuf + record descriptors under g_sp_mu, then 1 batched GPU dispatch after unlock
            t0 = mach_absolute_time();
            nvn_deswz_sparse_tile *descs = (nvn_deswz_sparse_tile *)((uint8_t *)rawBuf.contents + burst_bytes);
            for (uint32_t i = 0; i < NTILES; i++) {
                uint32_t off = i * (uint32_t)tile_bytes;
                memcpy((uint8_t *)rawBuf.contents + off, guest_mem + off, tile_bytes);
                nvn_deswz_gpu_tile_desc(&d, 0, i & 15u, i >> 4, off, off, 1024u, &descs[i]);
            }
            uint64_t dt_lock = mach_absolute_time() - t0;

            [alloc reset];
            uint64_t te0 = mach_absolute_time();
            [cb beginCommandBufferWithAllocator:alloc];
            id<MTL4ComputeCommandEncoder> ce = [cb computeCommandEncoder];
            [ce setArgumentTable:at];
            int bound = NVN_DESWZ_BOUND_NONE;
            nvn_deswz_gpu_tiles_b_m4(ce, at, &bound, prmBuf, 0, rawBuf, 0, stgBuf, 0, rawBuf, burst_bytes, descs, NTILES);
            [ce barrierAfterStages:MTLStageAll beforeQueueStages:MTLStageAll visibilityOptions:MTL4VisibilityOptionDevice];
            [ce endEncoding];
            uint64_t dt_enc = mach_absolute_time() - te0;
            double gms = 0;
            CHECK(commit_wait_m4(q4, cb, &gms), "Bench B GPU iter %d ok", it);

            if (it >= WARMUP) {
                cpu_old_us += (dt_old * ns_scale) / 1e3;
                cpu_lock_new_us += (dt_lock * ns_scale) / 1e3;
                cpu_enc_new_us += (dt_enc * ns_scale) / 1e3;
                gpu_new_ms += gms;
            }
        }
        cpu_old_us /= ITERS; cpu_lock_new_us /= ITERS; cpu_enc_new_us /= ITERS; gpu_new_ms /= ITERS;
        printf("[Bench B] 128-tile 64 KB sparse burst (8.00 MB, BC7):\n"
               "  BEFORE (CPU nvn_deswizzle_tile under lock): lock/CPU %.1f us\n"
               "  AFTER  (raw copy under lock + 1 GPU dispatch): lock %.1f us | encode %.1f us | total CPU %.1f us | GPU %.3f ms\n"
               "  Speedup: lock-hold %.2fx | total CPU %.2fx\n",
               cpu_old_us, cpu_lock_new_us, cpu_enc_new_us, cpu_lock_new_us + cpu_enc_new_us, gpu_new_ms,
               cpu_lock_new_us > 0 ? cpu_old_us / cpu_lock_new_us : 0.0,
               (cpu_lock_new_us + cpu_enc_new_us) > 0 ? cpu_old_us / (cpu_lock_new_us + cpu_enc_new_us) : 0.0);

        [res removeAllocation:rawBuf]; [res removeAllocation:stgBuf]; [res removeAllocation:prmBuf]; [res commit];
        free(guest_mem); free(cpu_tmp);
    }
}

int main(void) { @autoreleasepool {
    id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
    CHECK(dev != nil, "Metal device available");
    if (!dev) return 1;
    printf("Device: %s\n", dev.name.UTF8String);

    NSError *err = nil;
    id<MTL4CommandQueue> q4 = [dev newMTL4CommandQueue];
    id<MTL4Compiler> comp = [dev newCompilerWithDescriptor:[MTL4CompilerDescriptor new] error:&err];
    id<MTL4CommandAllocator> alloc = [dev newCommandAllocator];
    id<MTL4CommandBuffer> cb = [dev newCommandBuffer];
    MTLResidencySetDescriptor *rsd = [MTLResidencySetDescriptor new];
    rsd.initialCapacity = 64;
    id<MTLResidencySet> res = [dev newResidencySetWithDescriptor:rsd error:&err];
    MTL4ArgumentTableDescriptor *atd = [MTL4ArgumentTableDescriptor new];
    atd.maxBufferBindCount = 8; atd.maxTextureBindCount = 1; atd.initializeBindings = YES;
    id<MTL4ArgumentTable> at = [dev newArgumentTableWithDescriptor:atd error:&err];
    CHECK(q4 && comp && alloc && cb && res && at, "Metal 4 objects created");
    if (!q4 || !comp || !alloc || !cb || !res || !at) return 1;

    [q4 addResidencySet:res];
    [res commit];

    CHECK(nvn_deswz_gpu_init(dev, comp) == 0, "nvn_deswz_gpu_init succeeded");
    CHECK(nvn_deswz_gpu_layers_supported() == 1, "deswz_layers pipeline loaded");
    CHECK(nvn_deswz_gpu_sparse_supported() == 1, "deswz_sparse_tiles pipeline loaded");

    test_layers_parity(dev, q4, res, alloc, cb, at);
    test_sparse_tiles_parity(dev, q4, res, alloc, cb, at);
    test_mixed_bound_dedup(dev, q4, res, alloc, cb, at);
    bench_array_and_sparse(dev, q4, res, alloc, cb, at);

    printf("t_w44_deswz_batch_sparse: %d checks, %d failed\n", g_checks, g_fails);
    return g_fails != 0;
} }
