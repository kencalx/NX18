// Wave 34 Track 2: Metal 4 MTLTextureViewPool correctness, fence-safe slab ring, and MTLGPUFamilyApple11 capability test + --bench microbenchmark.
// Build & run (macOS 27.3+): clang -O2 -g -Wall -Wextra -fobjc-arc -o t_w34_view_pool_apple11 t_w34_view_pool_apple11.m -framework Metal -framework Foundation
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <dispatch/dispatch.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

enum { DM_MTLGPUFamilyApple11 = 1011 };
enum { TEST_TVP_SLOTS = 1024 };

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

typedef struct {
    CFTypeRef pool;
    uint64_t fence;
    NSUInteger used;
} test_tvp_slab;

typedef struct {
    test_tvp_slab *slabs;
    size_t n;
    size_t cap;
    MTLTextureViewDescriptor *desc;
} test_tvp_ring;

static int test_tvp_alloc(id<MTLDevice> dev, test_tvp_ring *ring, id<MTLTexture> tex,
                          MTLPixelFormat pf, MTLTextureType tt, NSRange lv, NSRange sl,
                          MTLTextureSwizzleChannels sw, uint64_t cur_fence, uint64_t done,
                          MTLResourceID *out_rid) {
    test_tvp_slab *slab = NULL;
    for (size_t i = 0; i < ring->n; i++) {
        if (ring->slabs[i].used < TEST_TVP_SLOTS) { slab = &ring->slabs[i]; break; }
    }
    if (!slab) {
        for (size_t i = 0; i < ring->n; i++) {
            if (ring->slabs[i].fence <= done) { ring->slabs[i].used = 0; slab = &ring->slabs[i]; break; }
        }
    }
    if (!slab) {
        MTLResourceViewPoolDescriptor *vpd = [MTLResourceViewPoolDescriptor new];
        vpd.resourceViewCount = TEST_TVP_SLOTS;
        vpd.label = [NSString stringWithFormat:@"w34-test-tvp-%zu", ring->n];
        NSError *e = nil;
        id<MTLTextureViewPool> p = [dev newTextureViewPoolWithDescriptor:vpd error:&e];
        if (!p) {
            fprintf(stderr, "FAIL: newTextureViewPoolWithDescriptor failed: %s\n",
                    e ? e.localizedDescription.UTF8String : "nil");
            return 0;
        }
        if (ring->n == ring->cap) {
            ring->cap = ring->cap ? ring->cap * 2 : 4;
            ring->slabs = realloc(ring->slabs, ring->cap * sizeof *ring->slabs);
            if (!ring->slabs) abort();
        }
        slab = &ring->slabs[ring->n++];
        slab->pool = CFBridgingRetain(p);
        slab->fence = 0;
        slab->used = 0;
    }
    if (!ring->desc) ring->desc = [MTLTextureViewDescriptor new];
    ring->desc.pixelFormat = pf;
    ring->desc.textureType = tt;
    ring->desc.levelRange = lv;
    ring->desc.sliceRange = sl;
    ring->desc.swizzle = sw;
    id<MTLTextureViewPool> pool = (__bridge id<MTLTextureViewPool>)slab->pool;
    *out_rid = [pool setTextureView:tex descriptor:ring->desc atIndex:slab->used++];
    if (cur_fence > slab->fence) slab->fence = cur_fence;
    return 1;
}

static void test_tvp_free(test_tvp_ring *ring) {
    for (size_t i = 0; i < ring->n; i++) {
        if (ring->slabs[i].pool) CFRelease(ring->slabs[i].pool);
    }
    free(ring->slabs);
    ring->slabs = NULL;
    ring->n = ring->cap = 0;
    ring->desc = nil;
}

static int commit_and_wait(id<MTL4CommandQueue> q4, id<MTL4CommandBuffer> cb,
                           id<MTLSharedEvent> ev, uint64_t signal_val) {
    [cb endCommandBuffer];
    dispatch_semaphore_t fb_sem = dispatch_semaphore_create(0);
    __block int ok = 1;
    MTL4CommitOptions *opt = [MTL4CommitOptions new];
    [opt addFeedbackHandler:^(id<MTL4CommitFeedback> f) {
        if (f.error) {
            fprintf(stderr, "FAIL: GPU commit error: %s\n", f.error.description.UTF8String);
            ok = 0;
        }
        dispatch_semaphore_signal(fb_sem);
    }];
    id<MTL4CommandBuffer> cbs[] = {cb};
    [q4 commit:cbs count:1 options:opt];
    if (ev && signal_val > 0) {
        [q4 signalEvent:ev value:signal_val];
        if (ev.signaledValue < signal_val) {
            dispatch_semaphore_t ev_sem = dispatch_semaphore_create(0);
            dispatch_queue_t eq = dispatch_queue_create("w34.tvp.ev", DISPATCH_QUEUE_SERIAL);
            MTLSharedEventListener *l = [[MTLSharedEventListener alloc] initWithDispatchQueue:eq];
            [ev notifyListener:l atValue:signal_val block:^(id<MTLSharedEvent> e, uint64_t v) {
                (void)e; (void)v;
                dispatch_semaphore_signal(ev_sem);
            }];
            dispatch_semaphore_wait(ev_sem, DISPATCH_TIME_FOREVER);
        }
    }
    dispatch_semaphore_wait(fb_sem, DISPATCH_TIME_FOREVER);
    return ok;
}

static int nearf(float a, float b) { return fabsf(a - b) < 1e-4f; }

static id<MTLComputePipelineState> make_cps(id<MTL4Compiler> comp, id<MTLLibrary> lib, NSString *name) {
    MTL4LibraryFunctionDescriptor *fd = [MTL4LibraryFunctionDescriptor new];
    fd.library = lib;
    fd.name = name;
    MTL4ComputePipelineDescriptor *cpd = [MTL4ComputePipelineDescriptor new];
    cpd.computeFunctionDescriptor = fd;
    NSError *e = nil;
    id<MTLComputePipelineState> ps = [comp newComputePipelineStateWithDescriptor:cpd compilerTaskOptions:nil error:&e];
    if (!ps) fprintf(stderr, "FAIL: pipeline %s: %s\n", name.UTF8String, e ? e.localizedDescription.UTF8String : "nil");
    return ps;
}

static NSString *const kTestMSL =
    @"#include <metal_stdlib>\n"
     "using namespace metal;\n"
     "kernel void read_2d_f4(texture2d<float, access::read> t [[texture(0)]],\n"
     "                       device float4 *out [[buffer(0)]],\n"
     "                       uint2 gid [[thread_position_in_grid]]) {\n"
     "    uint w = t.get_width();\n"
     "    if (gid.x < w && gid.y < t.get_height()) out[gid.y * w + gid.x] = t.read(gid);\n"
     "}\n"
     "kernel void read_stencil(texture2d<uint, access::read> t [[texture(0)]],\n"
     "                         device uint *out [[buffer(0)]],\n"
     "                         uint2 gid [[thread_position_in_grid]]) {\n"
     "    uint w = t.get_width();\n"
     "    if (gid.x < w && gid.y < t.get_height()) out[gid.y * w + gid.x] = t.read(gid).x;\n"
     "}\n"
     "kernel void read_tbuf(texture_buffer<float, access::read> t [[texture(0)]],\n"
     "                      device float4 *out [[buffer(0)]],\n"
     "                      uint gid [[thread_position_in_grid]]) {\n"
     "    if (gid < t.get_width()) out[gid] = t.read(gid);\n"
     "}\n";

int main(int argc, char **argv) {
    int do_bench = 0;
    for (int i = 1; i < argc; i++) {
        if (!strcmp(argv[i], "--bench")) do_bench = 1;
    }
    @autoreleasepool {
        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        if (!dev) {
            printf("t_w34_view_pool_apple11: no Metal device, skipping\n");
            return 0;
        }
        BOOL apple9  = [dev supportsFamily:MTLGPUFamilyApple9];
        BOOL apple10 = [dev supportsFamily:MTLGPUFamilyApple10];
        BOOL apple11 = [dev supportsFamily:(MTLGPUFamily)DM_MTLGPUFamilyApple11];
        BOOL metal4  = [dev supportsFamily:MTLGPUFamilyMetal4];
        printf("device %s (Apple9=%d Apple10=%d Apple11=%d Metal4=%d)\n",
               dev.name.UTF8String, (int)apple9, (int)apple10, (int)apple11, (int)metal4);

        // Test 5 (capability portion): GPU family monotonicity & safe Apple11 (1011) query
        CHECK(!apple11 || apple10, "Apple11 implies Apple10");
        CHECK(!apple10 || apple9, "Apple10 implies Apple9");
        if (!metal4) {
            printf("t_w34_view_pool_apple11: no Metal 4 support on %s, skipping Metal 4 pool checks\n", dev.name.UTF8String);
            return g_fails != 0;
        }

        NSError *err = nil;
        id<MTL4Compiler> comp = [dev newCompilerWithDescriptor:[MTL4CompilerDescriptor new] error:&err];
        CHECK(comp != nil, "MTL4Compiler creation: %s", err ? err.localizedDescription.UTF8String : "nil");
        if (!comp) return 1;

        MTL4LibraryDescriptor *ld = [MTL4LibraryDescriptor new];
        ld.source = kTestMSL;
        id<MTLLibrary> lib = [comp newLibraryWithDescriptor:ld error:&err];
        CHECK(lib != nil, "MTL4Library compilation: %s", err ? err.localizedDescription.UTF8String : "nil");
        if (!lib) return 1;

        id<MTLComputePipelineState> ps_2d = make_cps(comp, lib, @"read_2d_f4");
        id<MTLComputePipelineState> ps_st = make_cps(comp, lib, @"read_stencil");
        id<MTLComputePipelineState> ps_tb = make_cps(comp, lib, @"read_tbuf");
        CHECK(ps_2d && ps_st && ps_tb, "compute pipelines compiled");
        if (!ps_2d || !ps_st || !ps_tb) return 1;

        MTL4CommandQueueDescriptor *qd = [MTL4CommandQueueDescriptor new];
        qd.label = @"w34-tvp-q4";
        id<MTL4CommandQueue> q4 = [dev newMTL4CommandQueueWithDescriptor:qd error:&err];
        MTLResidencySetDescriptor *rd = [MTLResidencySetDescriptor new];
        rd.initialCapacity = 32;
        rd.label = @"w34-tvp-res";
        id<MTLResidencySet> res = [dev newResidencySetWithDescriptor:rd error:&err];
        id<MTL4CommandAllocator> alloc = [dev newCommandAllocator];
        id<MTL4CommandBuffer> cb = [dev newCommandBuffer];
        MTL4ArgumentTableDescriptor *atd = [MTL4ArgumentTableDescriptor new];
        atd.maxTextureBindCount = 2;
        atd.maxBufferBindCount = 2;
        atd.initializeBindings = YES;
        id<MTL4ArgumentTable> at = [dev newArgumentTableWithDescriptor:atd error:&err];
        CHECK(q4 && res && alloc && cb && at, "Metal 4 queue/residency/allocator/buffer/argtable");
        if (!q4 || !res || !alloc || !cb || !at) return 1;
        [res requestResidency];
        [q4 addResidencySet:res];

        // ------------------------------------------------------------------
        // Test 1: MTLTextureViewPool creation, baseResourceID._impl + idx,
        //         2DArray slice + mip + custom swizzle (RGBA -> BGR1)
        // ------------------------------------------------------------------
        MTLResourceViewPoolDescriptor *vpd = [MTLResourceViewPoolDescriptor new];
        vpd.resourceViewCount = 16;
        vpd.label = @"w34-tvp-basic";
        id<MTLTextureViewPool> pool = [dev newTextureViewPoolWithDescriptor:vpd error:&err];
        CHECK(pool != nil, "newTextureViewPoolWithDescriptor: %s", err ? err.localizedDescription.UTF8String : "nil");
        if (!pool) return 1;
        CHECK(pool.resourceViewCount == 16, "resourceViewCount=%lu want 16", (unsigned long)pool.resourceViewCount);

        MTLTextureDescriptor *arrDesc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                           width:8 height:8 mipmapped:YES];
        arrDesc.textureType = MTLTextureType2DArray;
        arrDesc.arrayLength = 3;
        arrDesc.storageMode = MTLStorageModeShared;
        arrDesc.usage = MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView;
        id<MTLTexture> arrTex = [dev newTextureWithDescriptor:arrDesc];
        CHECK(arrTex != nil, "2DArray texture created");

        uint8_t s0_m0[8 * 8 * 4], s1_m0[8 * 8 * 4], s2_m0[8 * 8 * 4], s2_m1[4 * 4 * 4];
        for (int i = 0; i < 8 * 8; i++) {
            s0_m0[4 * i + 0] = 0x10; s0_m0[4 * i + 1] = 0x20; s0_m0[4 * i + 2] = 0x30; s0_m0[4 * i + 3] = 0xFF;
            s1_m0[4 * i + 0] = 0xAA; s1_m0[4 * i + 1] = 0x55; s1_m0[4 * i + 2] = 0x11; s1_m0[4 * i + 3] = 0xCC;
            s2_m0[4 * i + 0] = 0xF0; s2_m0[4 * i + 1] = 0x0F; s2_m0[4 * i + 2] = 0x88; s2_m0[4 * i + 3] = 0x44;
        }
        for (int i = 0; i < 4 * 4; i++) {
            s2_m1[4 * i + 0] = 0x20; s2_m1[4 * i + 1] = 0x40; s2_m1[4 * i + 2] = 0x80; s2_m1[4 * i + 3] = 0x10;
        }
        [arrTex replaceRegion:MTLRegionMake2D(0, 0, 8, 8) mipmapLevel:0 slice:0 withBytes:s0_m0 bytesPerRow:8 * 4 bytesPerImage:0];
        [arrTex replaceRegion:MTLRegionMake2D(0, 0, 8, 8) mipmapLevel:0 slice:1 withBytes:s1_m0 bytesPerRow:8 * 4 bytesPerImage:0];
        [arrTex replaceRegion:MTLRegionMake2D(0, 0, 8, 8) mipmapLevel:0 slice:2 withBytes:s2_m0 bytesPerRow:8 * 4 bytesPerImage:0];
        [arrTex replaceRegion:MTLRegionMake2D(0, 0, 4, 4) mipmapLevel:1 slice:2 withBytes:s2_m1 bytesPerRow:4 * 4 bytesPerImage:0];

        MTLResourceID rid0 = [pool setTextureView:arrTex atIndex:0];
        CHECK(rid0._impl == pool.baseResourceID._impl + 0, "slot 0 contiguous RID");

        MTLTextureViewDescriptor *vd = [MTLTextureViewDescriptor new];
        vd.pixelFormat = MTLPixelFormatRGBA8Unorm;
        vd.textureType = MTLTextureType2D;
        vd.levelRange = NSMakeRange(1, 1);
        vd.sliceRange = NSMakeRange(2, 1);
        vd.swizzle = MTLTextureSwizzleChannelsMake(MTLTextureSwizzleBlue, MTLTextureSwizzleGreen,
                                                   MTLTextureSwizzleRed, MTLTextureSwizzleOne);
        MTLResourceID rid3 = [pool setTextureView:arrTex descriptor:vd atIndex:3];
        CHECK(rid3._impl == pool.baseResourceID._impl + 3, "slot 3 contiguous RID (%llu vs %llu)",
              (unsigned long long)rid3._impl, (unsigned long long)(pool.baseResourceID._impl + 3));

        vd.levelRange = NSMakeRange(0, 1);
        vd.sliceRange = NSMakeRange(1, 1);
        vd.swizzle = MTLTextureSwizzleChannelsDefault;
        MTLResourceID rid7 = [pool setTextureView:arrTex descriptor:vd atIndex:7];
        CHECK(rid7._impl == pool.baseResourceID._impl + 7, "slot 7 contiguous RID");

        id<MTLBuffer> outF4A = [dev newBufferWithLength:64 * 16 options:MTLResourceStorageModeShared];
        id<MTLBuffer> outF4B = [dev newBufferWithLength:64 * 16 options:MTLResourceStorageModeShared];
        [res addAllocation:arrTex];
        [res addAllocation:outF4A];
        [res addAllocation:outF4B];
        [res commit];

        [alloc reset];
        [cb beginCommandBufferWithAllocator:alloc];
        id<MTL4ComputeCommandEncoder> ce = [cb computeCommandEncoder];
        [ce setArgumentTable:at];
        [ce setComputePipelineState:ps_2d];
        [at setTexture:rid3 atIndex:0];
        [at setAddress:outF4A.gpuAddress atIndex:0];
        [ce dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(4, 4, 1)];
        [ce barrierAfterEncoderStages:MTLStageDispatch beforeEncoderStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice];
        [at setTexture:rid7 atIndex:0];
        [at setAddress:outF4B.gpuAddress atIndex:0];
        [ce dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
        [ce endEncoding];
        CHECK(commit_and_wait(q4, cb, nil, 0), "Test 1 GPU commit succeeded");

        const float *oa = (const float *)outF4A.contents;
        int t1_bad = 0;
        for (int i = 0; i < 16; i++) {
            if (!nearf(oa[4 * i + 0], 0x80 / 255.0f) || !nearf(oa[4 * i + 1], 0x40 / 255.0f) ||
                !nearf(oa[4 * i + 2], 0x20 / 255.0f) || !nearf(oa[4 * i + 3], 1.0f)) t1_bad++;
        }
        CHECK(t1_bad == 0, "Test 1 BGR1 swizzled mip1 slice2 texels matched (%d bad)", t1_bad);

        const float *ob = (const float *)outF4B.contents;
        int t1b_bad = 0;
        for (int i = 0; i < 64; i++) {
            if (!nearf(ob[4 * i + 0], 0xAA / 255.0f) || !nearf(ob[4 * i + 1], 0x55 / 255.0f) ||
                !nearf(ob[4 * i + 2], 0x11 / 255.0f) || !nearf(ob[4 * i + 3], 0xCC / 255.0f)) t1b_bad++;
        }
        CHECK(t1b_bad == 0, "Test 1 default swizzle mip0 slice1 texels matched (%d bad)", t1b_bad);

        // ------------------------------------------------------------------
        // Test 2: Depth32Float_Stencil8 -> MTLPixelFormatX32_Stencil8 via pool
        // ------------------------------------------------------------------
        MTLTextureDescriptor *dsDesc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float_Stencil8
                                                                                          width:8 height:8 mipmapped:NO];
        dsDesc.textureType = MTLTextureType2DArray;
        dsDesc.arrayLength = 2;
        dsDesc.storageMode = MTLStorageModePrivate;
        dsDesc.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget | MTLTextureUsagePixelFormatView;
        id<MTLTexture> dsTex = [dev newTextureWithDescriptor:dsDesc];
        id<MTLBuffer> outU0 = [dev newBufferWithLength:64 * 4 options:MTLResourceStorageModeShared];
        id<MTLBuffer> outU1 = [dev newBufferWithLength:64 * 4 options:MTLResourceStorageModeShared];
        CHECK(dsTex && outU0 && outU1, "Test 2 Depth32Float_Stencil8 + readback buffers created");
        [res addAllocation:dsTex];
        [res addAllocation:outU0];
        [res addAllocation:outU1];
        [res commit];

        vd.pixelFormat = MTLPixelFormatX32_Stencil8;
        vd.textureType = MTLTextureType2D;
        vd.levelRange = NSMakeRange(0, 1);
        vd.sliceRange = NSMakeRange(0, 1);
        vd.swizzle = MTLTextureSwizzleChannelsDefault;
        MTLResourceID st_rid0 = [pool setTextureView:dsTex descriptor:vd atIndex:10];
        vd.sliceRange = NSMakeRange(1, 1);
        MTLResourceID st_rid1 = [pool setTextureView:dsTex descriptor:vd atIndex:11];
        CHECK(st_rid0._impl == pool.baseResourceID._impl + 10 && st_rid1._impl == pool.baseResourceID._impl + 11,
              "Test 2 stencil view pool contiguous RIDs");

        [alloc reset];
        [cb beginCommandBufferWithAllocator:alloc];
        for (NSUInteger sl = 0; sl < 2; sl++) {
            MTL4RenderPassDescriptor *rp = [MTL4RenderPassDescriptor new];
            rp.depthAttachment.texture = dsTex;
            rp.depthAttachment.level = 0;
            rp.depthAttachment.slice = sl;
            rp.depthAttachment.loadAction = MTLLoadActionClear;
            rp.depthAttachment.clearDepth = sl == 0 ? 0.25 : 0.75;
            rp.depthAttachment.storeAction = MTLStoreActionStore;
            rp.stencilAttachment.texture = dsTex;
            rp.stencilAttachment.level = 0;
            rp.stencilAttachment.slice = sl;
            rp.stencilAttachment.loadAction = MTLLoadActionClear;
            rp.stencilAttachment.clearStencil = sl == 0 ? 0x5Au : 0xA5u;
            rp.stencilAttachment.storeAction = MTLStoreActionStore;
            id<MTL4RenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:rp];
            [re barrierAfterStages:MTLStageAll beforeQueueStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice];
            [re endEncoding];
        }
        ce = [cb computeCommandEncoder];
        [ce barrierAfterQueueStages:MTLStageAll beforeStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice];
        [ce setArgumentTable:at];
        [ce setComputePipelineState:ps_st];
        [at setTexture:st_rid0 atIndex:0];
        [at setAddress:outU0.gpuAddress atIndex:0];
        [ce dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
        [ce barrierAfterEncoderStages:MTLStageDispatch beforeEncoderStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice];
        [at setTexture:st_rid1 atIndex:0];
        [at setAddress:outU1.gpuAddress atIndex:0];
        [ce dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
        [ce endEncoding];
        CHECK(commit_and_wait(q4, cb, nil, 0), "Test 2 stencil view GPU commit succeeded");

        const uint32_t *su0 = (const uint32_t *)outU0.contents;
        const uint32_t *su1 = (const uint32_t *)outU1.contents;
        int st_bad = 0;
        for (int i = 0; i < 64; i++) {
            if (su0[i] != 0x5Au || su1[i] != 0xA5u) st_bad++;
        }
        CHECK(st_bad == 0, "Test 2 X32_Stencil8 slice 0 (0x5A) and slice 1 (0xA5) matched (%d bad)", st_bad);

        // ------------------------------------------------------------------
        // Test 3: setTextureViewFromBuffer:descriptor:offset:bytesPerRow:atIndex:
        // ------------------------------------------------------------------
        NSUInteger tb_align = [dev minimumLinearTextureAlignmentForPixelFormat:MTLPixelFormatRGBA32Float];
        if (tb_align < 16) tb_align = 16;
        NSUInteger tb_off = tb_align > 256 ? tb_align : 256;
        NSUInteger tb_bpr = ((16 * 16 + tb_align - 1) / tb_align) * tb_align;
        id<MTLBuffer> srcBuf = [dev newBufferWithLength:tb_off + tb_bpr + 256 options:MTLResourceStorageModeShared];
        id<MTLBuffer> outTB = [dev newBufferWithLength:16 * 16 options:MTLResourceStorageModeShared];
        CHECK(srcBuf && outTB, "Test 3 typed buffer view buffers created");
        float *srcF = (float *)((uint8_t *)srcBuf.contents + tb_off);
        for (int i = 0; i < 16; i++) {
            srcF[4 * i + 0] = (float)i + 0.25f;
            srcF[4 * i + 1] = (float)i + 0.50f;
            srcF[4 * i + 2] = (float)i + 0.75f;
            srcF[4 * i + 3] = 1.0f;
        }
        [res addAllocation:srcBuf];
        [res addAllocation:outTB];
        [res commit];

        MTLTextureDescriptor *tbd = [MTLTextureDescriptor textureBufferDescriptorWithPixelFormat:MTLPixelFormatRGBA32Float
                                                                                           width:16
                                                                                 resourceOptions:MTLResourceStorageModeShared
                                                                                           usage:MTLTextureUsageShaderRead];
        MTLResourceID tb_rid = [pool setTextureViewFromBuffer:srcBuf descriptor:tbd offset:tb_off bytesPerRow:tb_bpr atIndex:5];
        CHECK(tb_rid._impl == pool.baseResourceID._impl + 5, "Test 3 buffer view slot 5 contiguous RID");

        [alloc reset];
        [cb beginCommandBufferWithAllocator:alloc];
        ce = [cb computeCommandEncoder];
        [ce setArgumentTable:at];
        [ce setComputePipelineState:ps_tb];
        [at setTexture:tb_rid atIndex:0];
        [at setAddress:outTB.gpuAddress atIndex:0];
        [ce dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(16, 1, 1)];
        [ce endEncoding];
        CHECK(commit_and_wait(q4, cb, nil, 0), "Test 3 typed buffer view GPU commit succeeded");

        const float *otb = (const float *)outTB.contents;
        int tb_bad = 0;
        for (int i = 0; i < 16; i++) {
            if (!nearf(otb[4 * i + 0], (float)i + 0.25f) || !nearf(otb[4 * i + 1], (float)i + 0.50f) ||
                !nearf(otb[4 * i + 2], (float)i + 0.75f) || !nearf(otb[4 * i + 3], 1.0f)) tb_bad++;
        }
        CHECK(tb_bad == 0, "Test 3 setTextureViewFromBuffer texels matched (%d bad)", tb_bad);

        // ------------------------------------------------------------------
        // Test 4: Fence-safe multi-slab overflow (> 1024) & fence recycling
        // ------------------------------------------------------------------
        id<MTLSharedEvent> fenceEv = [dev newSharedEvent];
        CHECK(fenceEv != nil && fenceEv.signaledValue == 0, "Test 4 MTLSharedEvent initialized at 0");
        test_tvp_ring ring = {0};
        MTLResourceID rid_first = {0}, rid_last = {0};
        int alloc_ok = 1;
        for (int i = 0; i < 1500; i++) {
            MTLResourceID r = {0};
            NSUInteger sl = (i & 1) ? 1 : 0;
            if (!test_tvp_alloc(dev, &ring, arrTex, MTLPixelFormatRGBA8Unorm, MTLTextureType2D,
                                NSMakeRange(0, 1), NSMakeRange(sl, 1), MTLTextureSwizzleChannelsDefault,
                                1, fenceEv.signaledValue, &r)) {
                alloc_ok = 0; break;
            }
            if (i == 0) rid_first = r;
            if (i == 1499) rid_last = r;
        }
        CHECK(alloc_ok && ring.n == 2, "Test 4 overflow allocated 2 slabs (got %zu)", ring.n);
        CHECK(ring.n >= 2 && ring.slabs[0].used == TEST_TVP_SLOTS && ring.slabs[0].fence == 1,
              "Test 4 slab 0 full (used=%lu fence=%llu)",
              ring.n ? (unsigned long)ring.slabs[0].used : 0ul,
              ring.n ? (unsigned long long)ring.slabs[0].fence : 0ull);
        CHECK(ring.n >= 2 && ring.slabs[1].used == 1500 - TEST_TVP_SLOTS && ring.slabs[1].fence == 1,
              "Test 4 slab 1 holds overflow (used=%lu fence=%llu)",
              ring.n >= 2 ? (unsigned long)ring.slabs[1].used : 0ul,
              ring.n >= 2 ? (unsigned long long)ring.slabs[1].fence : 0ull);

        memset(outF4A.contents, 0, outF4A.length);
        memset(outF4B.contents, 0, outF4B.length);
        [alloc reset];
        [cb beginCommandBufferWithAllocator:alloc];
        ce = [cb computeCommandEncoder];
        [ce setArgumentTable:at];
        [ce setComputePipelineState:ps_2d];
        [at setTexture:rid_first atIndex:0];
        [at setAddress:outF4A.gpuAddress atIndex:0];
        [ce dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
        [ce barrierAfterEncoderStages:MTLStageDispatch beforeEncoderStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice];
        [at setTexture:rid_last atIndex:0];
        [at setAddress:outF4B.gpuAddress atIndex:0];
        [ce dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
        [ce endEncoding];
        CHECK(commit_and_wait(q4, cb, fenceEv, 1), "Test 4 submission 1 GPU commit + fence signal 1");
        CHECK(fenceEv.signaledValue >= 1, "Test 4 fence reached 1 (%llu)", (unsigned long long)fenceEv.signaledValue);

        int t4_bad = 0;
        for (int i = 0; i < 64; i++) {
            if (!nearf(oa[4 * i + 0], 0x10 / 255.0f) || !nearf(oa[4 * i + 1], 0x20 / 255.0f) ||
                !nearf(oa[4 * i + 2], 0x30 / 255.0f) || !nearf(oa[4 * i + 3], 1.0f)) t4_bad++;
            if (!nearf(ob[4 * i + 0], 0xAA / 255.0f) || !nearf(ob[4 * i + 1], 0x55 / 255.0f) ||
                !nearf(ob[4 * i + 2], 0x11 / 255.0f) || !nearf(ob[4 * i + 3], 0xCC / 255.0f)) t4_bad++;
        }
        CHECK(t4_bad == 0, "Test 4 slab 0 & slab 1 views read intact (%d bad)", t4_bad);

        // Submission 2 (fence 2, done >= 1): 600 more views -> fills remaining 548 slots of slab 1, then recycles slab 0 to used == 52!
        MTLResourceID rid_recycled = {0};
        for (int i = 0; i < 600; i++) {
            MTLResourceID r = {0};
            if (!test_tvp_alloc(dev, &ring, arrTex, MTLPixelFormatRGBA8Unorm, MTLTextureType2D,
                                NSMakeRange(0, 1), NSMakeRange(2, 1), MTLTextureSwizzleChannelsDefault,
                                2, fenceEv.signaledValue, &r)) {
                alloc_ok = 0; break;
            }
            if (i == 599) rid_recycled = r;
        }
        CHECK(alloc_ok && ring.n == 2, "Test 4 slab 0 recycled with no 3rd slab (slabs=%zu)", ring.n);
        CHECK(ring.n == 2 && ring.slabs[0].used == 52 && ring.slabs[0].fence == 2,
              "Test 4 recycled slab 0 state (used=%lu want 52, fence=%llu want 2)",
              ring.n ? (unsigned long)ring.slabs[0].used : 0ul,
              ring.n ? (unsigned long long)ring.slabs[0].fence : 0ull);
        CHECK(ring.n == 2 && ring.slabs[1].used == TEST_TVP_SLOTS && ring.slabs[1].fence == 2,
              "Test 4 slab 1 filled to 1024 at fence 2");

        memset(outF4A.contents, 0, outF4A.length);
        [alloc reset];
        [cb beginCommandBufferWithAllocator:alloc];
        ce = [cb computeCommandEncoder];
        [ce setArgumentTable:at];
        [ce setComputePipelineState:ps_2d];
        [at setTexture:rid_recycled atIndex:0];
        [at setAddress:outF4A.gpuAddress atIndex:0];
        [ce dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
        [ce endEncoding];
        CHECK(commit_and_wait(q4, cb, fenceEv, 2), "Test 4 submission 2 recycled slab GPU commit + fence 2");

        int t4r_bad = 0;
        for (int i = 0; i < 64; i++) {
            if (!nearf(oa[4 * i + 0], 0xF0 / 255.0f) || !nearf(oa[4 * i + 1], 0x0F / 255.0f) ||
                !nearf(oa[4 * i + 2], 0x88 / 255.0f) || !nearf(oa[4 * i + 3], 0x44 / 255.0f)) t4r_bad++;
        }
        CHECK(t4r_bad == 0, "Test 4 recycled slab 0 view sampled slice 2 accurately (%d bad)", t4r_bad);
        test_tvp_free(&ring);

        // ------------------------------------------------------------------
        // Test 5 (--bench): 10,000 MTLTextureViewPool views vs 10,000 ObjC views
        // ------------------------------------------------------------------
        if (do_bench) {
            enum { BENCH_N = 10000 };
            MTLResourceViewPoolDescriptor *bpd = [MTLResourceViewPoolDescriptor new];
            bpd.resourceViewCount = BENCH_N;
            bpd.label = @"w34-tvp-bench";
            id<MTLTextureViewPool> bpool = [dev newTextureViewPoolWithDescriptor:bpd error:&err];
            CHECK(bpool != nil, "bench pool created (%d slots)", BENCH_N);
            if (bpool) {
                MTLTextureViewDescriptor *bvd = [MTLTextureViewDescriptor new];
                bvd.pixelFormat = MTLPixelFormatRGBA8Unorm;
                bvd.textureType = MTLTextureType2D;
                bvd.levelRange = NSMakeRange(0, 1);
                bvd.swizzle = MTLTextureSwizzleChannelsMake(MTLTextureSwizzleBlue, MTLTextureSwizzleGreen,
                                                            MTLTextureSwizzleRed, MTLTextureSwizzleAlpha);
                uint64_t sink_pool = 0, sink_objc = 0;
                uint64_t t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
                for (NSUInteger i = 0; i < BENCH_N; i++) {
                    bvd.sliceRange = NSMakeRange(i % 3, 1);
                    MTLResourceID r = [bpool setTextureView:arrTex descriptor:bvd atIndex:i];
                    sink_pool += r._impl;
                }
                uint64_t dt_pool = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t0;

                MTLTextureSwizzleChannels bsw = bvd.swizzle;
                uint64_t t1 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
                for (NSUInteger i = 0; i < BENCH_N; i++) {
                    @autoreleasepool {
                        id<MTLTexture> v = [arrTex newTextureViewWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                     textureType:MTLTextureType2D
                                                                          levels:NSMakeRange(0, 1)
                                                                          slices:NSMakeRange(i % 3, 1)
                                                                         swizzle:bsw];
                        sink_objc += v.gpuResourceID._impl;
                    }
                }
                uint64_t dt_objc = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t1;
                CHECK(sink_pool != 0 && sink_objc != 0, "bench RIDs non-zero");
                double ns_pool = (double)dt_pool / BENCH_N;
                double ns_objc = (double)dt_objc / BENCH_N;
                printf("bench (%d views): MTLTextureViewPool %.2f ms (%.1f ns/view) vs newTextureView %.2f ms (%.1f ns/view) -> %.2fx speedup\n",
                       BENCH_N, dt_pool / 1e6, ns_pool, dt_objc / 1e6, ns_objc, ns_pool > 0.0 ? ns_objc / ns_pool : 0.0);
            }
        }

        printf("t_w34_view_pool_apple11: %d checks, %d failed\n", g_checks, g_fails);
        return g_fails != 0;
    }
}
