// Wave 35 Track 2: Metal 4 MTLTextureViewPool tests for Pass-as-Compute (pcm_try),
// same-pass feedback snapshots (fb_depth_snap / fb_prepare), and per-upload-slot
// direct GPU deswizzle (up_tvp_rid / nvn_deswz_gpu_direct_rid_m4).
// Build & run (macOS 27.3+):
//   clang -O2 -g -Wall -Wextra -fobjc-arc -o t_w35_view_pool_pcm_fb t_w35_view_pool_pcm_fb.m -framework Metal -framework Foundation
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <dispatch/dispatch.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

enum { TEST_UP_SLOTS = 3, TEST_UP_TVP_SLOTS = 256 };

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
    CFTypeRef pools[TEST_UP_SLOTS];
    NSUInteger used[TEST_UP_SLOTS];
    CFTypeRef desc;
} test_up_tvp;

static int test_up_tvp_alloc(id<MTLDevice> dev, test_up_tvp *u, unsigned slot,
                             id<MTLTexture> base, MTLPixelFormat pf, MTLTextureType tt,
                             NSRange lv, NSRange sl, MTLResourceID *out_rid) {
    if (slot >= TEST_UP_SLOTS || u->used[slot] >= TEST_UP_TVP_SLOTS) return 0;
    if (!u->pools[slot]) {
        MTLResourceViewPoolDescriptor *vpd = [MTLResourceViewPoolDescriptor new];
        vpd.resourceViewCount = TEST_UP_TVP_SLOTS;
        vpd.label = [NSString stringWithFormat:@"w35-up-tvp-%u", slot];
        NSError *e = nil;
        id<MTLTextureViewPool> p = [dev newTextureViewPoolWithDescriptor:vpd error:&e];
        if (!p) return 0;
        u->pools[slot] = CFBridgingRetain(p);
    }
    if (!u->desc) u->desc = CFBridgingRetain([MTLTextureViewDescriptor new]);
    MTLTextureViewDescriptor *desc = (__bridge MTLTextureViewDescriptor *)u->desc;
    desc.pixelFormat = pf;
    desc.textureType = tt;
    desc.levelRange = lv;
    desc.sliceRange = sl;
    desc.swizzle = MTLTextureSwizzleChannelsDefault;
    id<MTLTextureViewPool> pool = (__bridge id<MTLTextureViewPool>)u->pools[slot];
    *out_rid = [pool setTextureView:base descriptor:desc atIndex:u->used[slot]++];
    return 1;
}

static void test_up_tvp_free(test_up_tvp *u) {
    for (unsigned i = 0; i < TEST_UP_SLOTS; i++) {
        if (u->pools[i]) { CFRelease(u->pools[i]); u->pools[i] = NULL; }
        u->used[i] = 0;
    }
    if (u->desc) { CFRelease(u->desc); u->desc = NULL; }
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
            dispatch_queue_t eq = dispatch_queue_create("w35.tvp.ev", DISPATCH_QUEUE_SERIAL);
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

static int nearf(float a, float b) { return fabsf(a - b) < 0.005f; }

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

typedef struct {
    uint32_t width, height, layers, level, seed;
} deswz_params_t;

typedef struct {
    uint32_t width, height, layers, level;
} arr_read_params_t;

static NSString *const kTestMSL =
    @"#include <metal_stdlib>\n"
     "using namespace metal;\n"
     "kernel void pcm_blend_depth(texture2d<float, access::write> out_c [[texture(0)]],\n"
     "                            texture2d<float, access::read>  in_c  [[texture(8)]],\n"
     "                            depth2d<float, access::read>    in_z  [[texture(16)]],\n"
     "                            uint2 gid [[thread_position_in_grid]]) {\n"
     "    if (gid.x >= out_c.get_width() || gid.y >= out_c.get_height()) return;\n"
     "    float z_ref = in_z.read(gid);\n"
     "    float z_in  = (gid.x < 2u) ? 0.5f : 0.9f;\n"
     "    if (z_in < z_ref) {\n"
     "        float4 prev = in_c.read(gid);\n"
     "        float4 src  = float4(1.0f, 0.0f, 0.0f, 1.0f);\n"
     "        out_c.write(0.5f * prev + 0.5f * src, gid);\n"
     "    }\n"
     "}\n"
     "kernel void pcm_write_u8(texture2d<uint, access::write> out_u [[texture(0)]],\n"
     "                         uint2 gid [[thread_position_in_grid]]) {\n"
     "    if (gid.x >= out_u.get_width() || gid.y >= out_u.get_height()) return;\n"
     "    out_u.write(uint4(gid.x * 16u + 1u, gid.y * 16u + 2u, 0xA5u, 0xFFu), gid);\n"
     "}\n"
     "kernel void read_2d_f4(texture2d<float, access::read> t [[texture(0)]],\n"
     "                       device float4 *out [[buffer(0)]],\n"
     "                       uint2 gid [[thread_position_in_grid]]) {\n"
     "    uint w = t.get_width();\n"
     "    if (gid.x < w && gid.y < t.get_height()) out[gid.y * w + gid.x] = t.read(gid);\n"
     "}\n"
     "kernel void read_2d_u4(texture2d<uint, access::read> t [[texture(0)]],\n"
     "                       device uint4 *out [[buffer(0)]],\n"
     "                       uint2 gid [[thread_position_in_grid]]) {\n"
     "    uint w = t.get_width();\n"
     "    if (gid.x < w && gid.y < t.get_height()) out[gid.y * w + gid.x] = t.read(gid);\n"
     "}\n"
     "kernel void read_depth_f(depth2d<float, access::read> t [[texture(0)]],\n"
     "                         device float *out [[buffer(0)]],\n"
     "                         uint2 gid [[thread_position_in_grid]]) {\n"
     "    uint w = t.get_width();\n"
     "    if (gid.x < w && gid.y < t.get_height()) out[gid.y * w + gid.x] = t.read(gid);\n"
     "}\n"
     "kernel void read_stencil_u(texture2d<uint, access::read> t [[texture(0)]],\n"
     "                           device uint *out [[buffer(0)]],\n"
     "                           uint2 gid [[thread_position_in_grid]]) {\n"
     "    uint w = t.get_width();\n"
     "    if (gid.x < w && gid.y < t.get_height()) out[gid.y * w + gid.x] = t.read(gid).x;\n"
     "}\n"
     "kernel void sample_cube_faces(texturecube<float, access::sample> t [[texture(0)]],\n"
     "                              sampler s [[sampler(0)]],\n"
     "                              device float4 *out [[buffer(0)]],\n"
     "                              uint gid [[thread_position_in_grid]]) {\n"
     "    if (gid >= 6u) return;\n"
     "    const float3 dirs[6] = {\n"
     "        float3( 1, 0, 0), float3(-1, 0, 0),\n"
     "        float3( 0, 1, 0), float3( 0,-1, 0),\n"
     "        float3( 0, 0, 1), float3( 0, 0,-1)\n"
     "    };\n"
     "    out[gid] = t.sample(s, dirs[gid], level(0));\n"
     "}\n"
     "struct DeswzP { uint width, height, layers, level, seed; };\n"
     "kernel void deswz_direct_write(constant DeswzP &p [[buffer(0)]],\n"
     "                               texture2d_array<uint, access::write> dst [[texture(0)]],\n"
     "                               uint3 gid [[thread_position_in_grid]]) {\n"
     "    if (gid.x >= p.width || gid.y >= p.height || gid.z >= p.layers) return;\n"
     "    const ushort lut[8] = { 0x3400u, 0x3800u, 0x3A00u, 0x3C00u, 0x3D00u, 0x3E00u, 0x3F00u, 0x4000u };\n"
     "    uint h0 = (gid.x + p.seed) & 7u;\n"
     "    uint h1 = (gid.y + p.level) & 7u;\n"
     "    uint h2 = (gid.z + p.seed * 3u) & 7u;\n"
     "    uint h3 = (gid.x + gid.y + gid.z + p.level + p.seed) & 7u;\n"
     "    dst.write(uint4(lut[h0], lut[h1], lut[h2], lut[h3]), gid.xy, gid.z, p.level);\n"
     "}\n"
     "struct ArrReadP { uint width, height, layers, level; };\n"
     "kernel void read_2d_array_f4(texture2d_array<float, access::read> t [[texture(0)]],\n"
     "                             device float4 *out [[buffer(0)]],\n"
     "                             constant ArrReadP &p [[buffer(1)]],\n"
     "                             uint3 gid [[thread_position_in_grid]]) {\n"
     "    if (gid.x >= p.width || gid.y >= p.height || gid.z >= p.layers) return;\n"
     "    out[(gid.z * p.height + gid.y) * p.width + gid.x] = t.read(gid.xy, gid.z, p.level);\n"
     "}\n";

static const float kHalfLut[8] = {0.25f, 0.50f, 0.75f, 1.00f, 1.25f, 1.50f, 1.75f, 2.00f};

int main(void) {
    @autoreleasepool {
        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        if (!dev) {
            printf("t_w35_view_pool_pcm_fb: no Metal device, skipping\n");
            return 0;
        }
        BOOL metal4 = [dev supportsFamily:MTLGPUFamilyMetal4];
        printf("device %s (Metal4=%d)\n", dev.name.UTF8String, (int)metal4);
        if (!metal4) {
            printf("t_w35_view_pool_pcm_fb: no Metal 4 support on %s, skipping\n", dev.name.UTF8String);
            return 0;
        }

        NSError *err = nil;
        id<MTL4Compiler> comp = [dev newCompilerWithDescriptor:[MTL4CompilerDescriptor new] error:&err];
        CHECK(comp != nil, "MTL4Compiler created: %s", err ? err.localizedDescription.UTF8String : "nil");
        if (!comp) return 1;

        MTL4LibraryDescriptor *ld = [MTL4LibraryDescriptor new];
        ld.source = kTestMSL;
        id<MTLLibrary> lib = [comp newLibraryWithDescriptor:ld error:&err];
        CHECK(lib != nil, "MTL4Library compiled: %s", err ? err.localizedDescription.UTF8String : "nil");
        if (!lib) return 1;

        id<MTLComputePipelineState> ps_pcm   = make_cps(comp, lib, @"pcm_blend_depth");
        id<MTLComputePipelineState> ps_pcmu  = make_cps(comp, lib, @"pcm_write_u8");
        id<MTLComputePipelineState> ps_r2f   = make_cps(comp, lib, @"read_2d_f4");
        id<MTLComputePipelineState> ps_r2u   = make_cps(comp, lib, @"read_2d_u4");
        id<MTLComputePipelineState> ps_rdep  = make_cps(comp, lib, @"read_depth_f");
        id<MTLComputePipelineState> ps_rst   = make_cps(comp, lib, @"read_stencil_u");
        id<MTLComputePipelineState> ps_cube  = make_cps(comp, lib, @"sample_cube_faces");
        id<MTLComputePipelineState> ps_deswz = make_cps(comp, lib, @"deswz_direct_write");
        id<MTLComputePipelineState> ps_rarr  = make_cps(comp, lib, @"read_2d_array_f4");
        CHECK(ps_pcm && ps_pcmu && ps_r2f && ps_r2u && ps_rdep && ps_rst && ps_cube && ps_deswz && ps_rarr,
              "all compute pipelines compiled");
        if (!ps_pcm || !ps_pcmu || !ps_r2f || !ps_r2u || !ps_rdep || !ps_rst || !ps_cube || !ps_deswz || !ps_rarr) return 1;

        MTL4CommandQueueDescriptor *qd = [MTL4CommandQueueDescriptor new];
        qd.label = @"w35-tvp-q4";
        id<MTL4CommandQueue> q4 = [dev newMTL4CommandQueueWithDescriptor:qd error:&err];
        MTLResidencySetDescriptor *rd = [MTLResidencySetDescriptor new];
        rd.initialCapacity = 64;
        rd.label = @"w35-tvp-res";
        id<MTLResidencySet> res = [dev newResidencySetWithDescriptor:rd error:&err];
        id<MTL4CommandAllocator> alloc = [dev newCommandAllocator];
        id<MTL4CommandBuffer> cb = [dev newCommandBuffer];
        MTL4ArgumentTableDescriptor *atd = [MTL4ArgumentTableDescriptor new];
        atd.maxTextureBindCount = 17;
        atd.maxBufferBindCount = 4;
        atd.maxSamplerStateBindCount = 1;
        atd.initializeBindings = YES;
        id<MTL4ArgumentTable> at = [dev newArgumentTableWithDescriptor:atd error:&err];
        MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new];
        sd.minFilter = sd.magFilter = MTLSamplerMinMagFilterNearest;
        sd.sAddressMode = sd.tAddressMode = MTLSamplerAddressModeClampToEdge;
        sd.supportArgumentBuffers = YES;
        id<MTLSamplerState> samp = [dev newSamplerStateWithDescriptor:sd];
        CHECK(q4 && res && alloc && cb && at && samp, "Metal 4 queue/residency/allocator/cb/argtable/sampler created");
        if (!q4 || !res || !alloc || !cb || !at || !samp) return 1;
        [res requestResidency];
        [q4 addResidencySet:res];

        MTLResourceViewPoolDescriptor *vpd = [MTLResourceViewPoolDescriptor new];
        vpd.resourceViewCount = 64;
        vpd.label = @"w35-tvp-main";
        id<MTLTextureViewPool> pool = [dev newTextureViewPoolWithDescriptor:vpd error:&err];
        CHECK(pool != nil, "main MTLTextureViewPool created");
        if (!pool) return 1;
        MTLTextureViewDescriptor *vd = [MTLTextureViewDescriptor new];

        // =====================================================================
        // Test 1: Pass-as-Compute (pcm_try) 2D-slice write + read + read-only
        //         depth + format-reinterpreted write via MTLTextureViewPool
        // =====================================================================
        MTLTextureDescriptor *cDesc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                         width:8 height:8 mipmapped:YES];
        cDesc.textureType = MTLTextureType2DArray;
        cDesc.arrayLength = 3;
        cDesc.mipmapLevelCount = 3;
        cDesc.storageMode = MTLStorageModeShared;
        cDesc.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsagePixelFormatView;
        id<MTLTexture> cTex = [dev newTextureWithDescriptor:cDesc];

        MTLTextureDescriptor *dDesc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float
                                                                                         width:8 height:8 mipmapped:NO];
        dDesc.textureType = MTLTextureType2DArray;
        dDesc.arrayLength = 2;
        dDesc.storageMode = MTLStorageModePrivate;
        dDesc.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        id<MTLTexture> dTex = [dev newTextureWithDescriptor:dDesc];

        id<MTLBuffer> outF4 = [dev newBufferWithLength:64 * 16 options:MTLResourceStorageModeShared];
        id<MTLBuffer> outF4Untouched = [dev newBufferWithLength:64 * 16 options:MTLResourceStorageModeShared];
        id<MTLBuffer> outU4 = [dev newBufferWithLength:64 * 16 options:MTLResourceStorageModeShared];
        CHECK(cTex && dTex && outF4 && outF4Untouched && outU4, "Test 1 resources created");
        if (!cTex || !dTex || !outF4 || !outF4Untouched || !outU4) return 1;

        uint8_t s0_m0[8 * 8 * 4], s2_m1[4 * 4 * 4];
        for (int i = 0; i < 8 * 8; i++) {
            s0_m0[4 * i + 0] = 0x10; s0_m0[4 * i + 1] = 0x20; s0_m0[4 * i + 2] = 0x30; s0_m0[4 * i + 3] = 0xFF;
        }
        for (int i = 0; i < 4 * 4; i++) {
            s2_m1[4 * i + 0] = 0x00; s2_m1[4 * i + 1] = 0x80; s2_m1[4 * i + 2] = 0xFF; s2_m1[4 * i + 3] = 0xFF;
        }
        [cTex replaceRegion:MTLRegionMake2D(0, 0, 8, 8) mipmapLevel:0 slice:0 withBytes:s0_m0 bytesPerRow:8 * 4 bytesPerImage:0];
        [cTex replaceRegion:MTLRegionMake2D(0, 0, 4, 4) mipmapLevel:1 slice:2 withBytes:s2_m1 bytesPerRow:4 * 4 bytesPerImage:0];

        [res addAllocation:cTex];
        [res addAllocation:dTex];
        [res addAllocation:outF4];
        [res addAllocation:outF4Untouched];
        [res addAllocation:outU4];
        [res commit];

        // Pool slot 0: color slice 2 mip 1 as 2D RGBA8Unorm (bound to both write slot 0 and read slot 8)
        vd.pixelFormat = MTLPixelFormatRGBA8Unorm;
        vd.textureType = MTLTextureType2D;
        vd.levelRange = NSMakeRange(1, 1);
        vd.sliceRange = NSMakeRange(2, 1);
        vd.swizzle = MTLTextureSwizzleChannelsDefault;
        MTLResourceID pcm_c_rid = [pool setTextureView:cTex descriptor:vd atIndex:0];

        // Pool slot 1: depth slice 1 mip 0 as 2D Depth32Float (bound to read-only depth slot 16)
        vd.pixelFormat = MTLPixelFormatDepth32Float;
        vd.textureType = MTLTextureType2D;
        vd.levelRange = NSMakeRange(0, 1);
        vd.sliceRange = NSMakeRange(1, 1);
        MTLResourceID pcm_z_rid = [pool setTextureView:dTex descriptor:vd atIndex:1];

        // Pool slot 2: color slice 0 mip 0 as 2D RGBA8Unorm (untouched control readback)
        vd.pixelFormat = MTLPixelFormatRGBA8Unorm;
        vd.levelRange = NSMakeRange(0, 1);
        vd.sliceRange = NSMakeRange(0, 1);
        MTLResourceID pcm_s0_rid = [pool setTextureView:cTex descriptor:vd atIndex:2];

        // Pool slot 3: color slice 1 mip 0 reinterpreted as 2D RGBA8Uint (format-reinterpreted write)
        vd.pixelFormat = MTLPixelFormatRGBA8Uint;
        vd.levelRange = NSMakeRange(0, 1);
        vd.sliceRange = NSMakeRange(1, 1);
        MTLResourceID pcm_u8_rid = [pool setTextureView:cTex descriptor:vd atIndex:3];

        [alloc reset];
        [cb beginCommandBufferWithAllocator:alloc];
        for (NSUInteger sl = 0; sl < 2; sl++) {
            MTL4RenderPassDescriptor *rp = [MTL4RenderPassDescriptor new];
            rp.depthAttachment.texture = dTex;
            rp.depthAttachment.level = 0;
            rp.depthAttachment.slice = sl;
            rp.depthAttachment.loadAction = MTLLoadActionClear;
            rp.depthAttachment.clearDepth = sl == 0 ? 0.25 : 0.75;
            rp.depthAttachment.storeAction = MTLStoreActionStore;
            id<MTL4RenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:rp];
            [re barrierAfterStages:MTLStageAll beforeQueueStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice];
            [re endEncoding];
        }
        id<MTL4ComputeCommandEncoder> ce = [cb computeCommandEncoder];
        [ce barrierAfterQueueStages:MTLStageAll beforeStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice];
        [ce setArgumentTable:at];
        [ce setComputePipelineState:ps_pcm];
        [at setTexture:pcm_c_rid atIndex:0];
        [at setTexture:pcm_c_rid atIndex:8];
        [at setTexture:pcm_z_rid atIndex:16];
        [ce dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(4, 4, 1)];
        [ce barrierAfterEncoderStages:MTLStageDispatch beforeEncoderStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice];

        [ce setComputePipelineState:ps_pcmu];
        [at setTexture:pcm_u8_rid atIndex:0];
        [ce dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
        [ce barrierAfterEncoderStages:MTLStageDispatch beforeEncoderStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice];

        [ce setComputePipelineState:ps_r2f];
        [at setTexture:pcm_c_rid atIndex:0];
        [at setAddress:outF4.gpuAddress atIndex:0];
        [ce dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(4, 4, 1)];
        [ce barrierAfterEncoderStages:MTLStageDispatch beforeEncoderStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice];

        [at setTexture:pcm_s0_rid atIndex:0];
        [at setAddress:outF4Untouched.gpuAddress atIndex:0];
        [ce dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
        [ce barrierAfterEncoderStages:MTLStageDispatch beforeEncoderStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice];

        [ce setComputePipelineState:ps_r2u];
        [at setTexture:pcm_u8_rid atIndex:0];
        [at setAddress:outU4.gpuAddress atIndex:0];
        [ce dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
        [ce endEncoding];
        CHECK(commit_and_wait(q4, cb, nil, 0), "Test 1 PCM view pool GPU commit succeeded");

        const float *pout = (const float *)outF4.contents;
        int t1_bad = 0;
        for (int y = 0; y < 4; y++) {
            for (int x = 0; x < 4; x++) {
                int idx = y * 4 + x;
                float want_r = (x < 2) ? 0.5f : 0.0f;
                float want_g = (x < 2) ? (0.5f * (0x80 / 255.0f)) : (0x80 / 255.0f);
                float want_b = (x < 2) ? 0.5f : 1.0f;
                if (!nearf(pout[4 * idx + 0], want_r) || !nearf(pout[4 * idx + 1], want_g) ||
                    !nearf(pout[4 * idx + 2], want_b) || !nearf(pout[4 * idx + 3], 1.0f)) t1_bad++;
            }
        }
        CHECK(t1_bad == 0, "Test 1 PCM slice2 mip1 depth-tested blend matched (%d bad)", t1_bad);

        const float *punt = (const float *)outF4Untouched.contents;
        int t1_unt_bad = 0;
        for (int i = 0; i < 64; i++) {
            if (!nearf(punt[4 * i + 0], 0x10 / 255.0f) || !nearf(punt[4 * i + 1], 0x20 / 255.0f) ||
                !nearf(punt[4 * i + 2], 0x30 / 255.0f) || !nearf(punt[4 * i + 3], 1.0f)) t1_unt_bad++;
        }
        CHECK(t1_unt_bad == 0, "Test 1 PCM untouched slice0 mip0 intact (%d bad)", t1_unt_bad);

        const uint32_t *pu = (const uint32_t *)outU4.contents;
        int t1_u8_bad = 0;
        for (uint32_t y = 0; y < 8; y++) {
            for (uint32_t x = 0; x < 8; x++) {
                uint32_t idx = y * 8 + x;
                if (pu[4 * idx + 0] != x * 16u + 1u || pu[4 * idx + 1] != y * 16u + 2u ||
                    pu[4 * idx + 2] != 0xA5u || pu[4 * idx + 3] != 0xFFu) t1_u8_bad++;
            }
        }
        CHECK(t1_u8_bad == 0, "Test 1 PCM RGBA8Uint format-reinterpreted write matched (%d bad)", t1_u8_bad);

        // =====================================================================
        // Test 2: Same-pass feedback snapshot (fb_depth_snap / fb_prepare)
        //         swizzled, format-reinterpreted, cube type-reinterpreted, and
        //         Depth32Float_Stencil8 depth + stencil views via view pool
        // =====================================================================
        MTLTextureDescriptor *fbColorDesc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                               width:8 height:8 mipmapped:YES];
        fbColorDesc.textureType = MTLTextureType2DArray;
        fbColorDesc.arrayLength = 6;
        fbColorDesc.mipmapLevelCount = 2;
        fbColorDesc.storageMode = MTLStorageModeShared;
        fbColorDesc.usage = MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView;
        id<MTLTexture> fbColor = [dev newTextureWithDescriptor:fbColorDesc];

        MTLTextureDescriptor *fbDsDesc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float_Stencil8
                                                                                            width:8 height:8 mipmapped:NO];
        fbDsDesc.textureType = MTLTextureType2D;
        fbDsDesc.storageMode = MTLStorageModePrivate;
        fbDsDesc.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView;
        id<MTLTexture> fbDs = [dev newTextureWithDescriptor:fbDsDesc];

        id<MTLBuffer> outSwz  = [dev newBufferWithLength:64 * 16 options:MTLResourceStorageModeShared];
        id<MTLBuffer> outSrgb = [dev newBufferWithLength:64 * 16 options:MTLResourceStorageModeShared];
        id<MTLBuffer> outCube = [dev newBufferWithLength:6 * 16  options:MTLResourceStorageModeShared];
        id<MTLBuffer> outDep  = [dev newBufferWithLength:64 * 4  options:MTLResourceStorageModeShared];
        id<MTLBuffer> outDepS = [dev newBufferWithLength:64 * 16 options:MTLResourceStorageModeShared];
        id<MTLBuffer> outSten = [dev newBufferWithLength:64 * 4  options:MTLResourceStorageModeShared];
        CHECK(fbColor && fbDs && outSwz && outSrgb && outCube && outDep && outDepS && outSten, "Test 2 resources created");
        if (!fbColor || !fbDs || !outSwz || !outSrgb || !outCube || !outDep || !outDepS || !outSten) return 1;

        static const uint8_t faceColors[6][4] = {
            {0xCC, 0x80, 0x40, 0xE0},
            {0x20, 0xFF, 0x10, 0xFF},
            {0x10, 0x30, 0xF0, 0xFF},
            {0xFF, 0xFF, 0x00, 0xFF},
            {0x00, 0xFF, 0xFF, 0xFF},
            {0xFF, 0x00, 0xFF, 0xFF},
        };
        for (NSUInteger face = 0; face < 6; face++) {
            uint8_t px[8 * 8 * 4];
            for (int i = 0; i < 8 * 8; i++) memcpy(px + 4 * i, faceColors[face], 4);
            [fbColor replaceRegion:MTLRegionMake2D(0, 0, 8, 8) mipmapLevel:0 slice:face withBytes:px bytesPerRow:8 * 4 bytesPerImage:0];
        }

        [res addAllocation:fbColor];
        [res addAllocation:fbDs];
        [res addAllocation:outSwz];
        [res addAllocation:outSrgb];
        [res addAllocation:outCube];
        [res addAllocation:outDep];
        [res addAllocation:outDepS];
        [res addAllocation:outSten];
        [res commit];

        // Pool slot 10: BGRA swizzled 2D view of face 0
        vd.pixelFormat = MTLPixelFormatRGBA8Unorm;
        vd.textureType = MTLTextureType2D;
        vd.levelRange = NSMakeRange(0, 1);
        vd.sliceRange = NSMakeRange(0, 1);
        vd.swizzle = MTLTextureSwizzleChannelsMake(MTLTextureSwizzleBlue, MTLTextureSwizzleGreen,
                                                   MTLTextureSwizzleRed, MTLTextureSwizzleAlpha);
        MTLResourceID fb_swz_rid = [pool setTextureView:fbColor descriptor:vd atIndex:10];

        // Pool slot 11: sRGB format-reinterpreted 2D view of face 0 (RGBA8Unorm -> RGBA8Unorm_sRGB)
        vd.pixelFormat = MTLPixelFormatRGBA8Unorm_sRGB;
        vd.textureType = MTLTextureType2D;
        vd.levelRange = NSMakeRange(0, 1);
        vd.sliceRange = NSMakeRange(0, 1);
        vd.swizzle = MTLTextureSwizzleChannelsDefault;
        MTLResourceID fb_srgb_rid = [pool setTextureView:fbColor descriptor:vd atIndex:11];

        // Pool slot 12: 2DArray(6) -> Cube type-reinterpreted view
        vd.pixelFormat = MTLPixelFormatRGBA8Unorm;
        vd.textureType = MTLTextureTypeCube;
        vd.levelRange = NSMakeRange(0, 2);
        vd.sliceRange = NSMakeRange(0, 6);
        vd.swizzle = MTLTextureSwizzleChannelsDefault;
        MTLResourceID fb_cube_rid = [pool setTextureView:fbColor descriptor:vd atIndex:12];

        // Pool slot 13: Depth32Float_Stencil8 default depth view
        vd.pixelFormat = MTLPixelFormatDepth32Float_Stencil8;
        vd.textureType = MTLTextureType2D;
        vd.levelRange = NSMakeRange(0, 1);
        vd.sliceRange = NSMakeRange(0, 1);
        vd.swizzle = MTLTextureSwizzleChannelsDefault;
        MTLResourceID fb_dep_rid = [pool setTextureView:fbDs descriptor:vd atIndex:13];

        // Pool slot 14: Depth32Float_Stencil8 swizzled (R,R,R,1) depth view
        vd.swizzle = MTLTextureSwizzleChannelsMake(MTLTextureSwizzleRed, MTLTextureSwizzleRed,
                                                   MTLTextureSwizzleRed, MTLTextureSwizzleOne);
        MTLResourceID fb_depsw_rid = [pool setTextureView:fbDs descriptor:vd atIndex:14];

        // Pool slot 15: Depth32Float_Stencil8 -> X32_Stencil8 stencil plane view
        vd.pixelFormat = MTLPixelFormatX32_Stencil8;
        vd.swizzle = MTLTextureSwizzleChannelsDefault;
        MTLResourceID fb_st_rid = [pool setTextureView:fbDs descriptor:vd atIndex:15];

        [alloc reset];
        [cb beginCommandBufferWithAllocator:alloc];
        {
            MTL4RenderPassDescriptor *rp = [MTL4RenderPassDescriptor new];
            rp.depthAttachment.texture = fbDs;
            rp.depthAttachment.loadAction = MTLLoadActionClear;
            rp.depthAttachment.clearDepth = 0.625;
            rp.depthAttachment.storeAction = MTLStoreActionStore;
            rp.stencilAttachment.texture = fbDs;
            rp.stencilAttachment.loadAction = MTLLoadActionClear;
            rp.stencilAttachment.clearStencil = 0x3Cu;
            rp.stencilAttachment.storeAction = MTLStoreActionStore;
            id<MTL4RenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:rp];
            [re barrierAfterStages:MTLStageAll beforeQueueStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice];
            [re endEncoding];
        }
        ce = [cb computeCommandEncoder];
        [ce barrierAfterQueueStages:MTLStageAll beforeStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice];
        [ce setArgumentTable:at];

        [ce setComputePipelineState:ps_r2f];
        [at setTexture:fb_swz_rid atIndex:0];
        [at setAddress:outSwz.gpuAddress atIndex:0];
        [ce dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
        [ce barrierAfterEncoderStages:MTLStageDispatch beforeEncoderStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice];

        [at setTexture:fb_srgb_rid atIndex:0];
        [at setAddress:outSrgb.gpuAddress atIndex:0];
        [ce dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
        [ce barrierAfterEncoderStages:MTLStageDispatch beforeEncoderStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice];

        [at setTexture:fb_depsw_rid atIndex:0];
        [at setAddress:outDepS.gpuAddress atIndex:0];
        [ce dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
        [ce barrierAfterEncoderStages:MTLStageDispatch beforeEncoderStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice];

        [ce setComputePipelineState:ps_cube];
        [at setTexture:fb_cube_rid atIndex:0];
        [at setSamplerState:samp.gpuResourceID atIndex:0];
        [at setAddress:outCube.gpuAddress atIndex:0];
        [ce dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(6, 1, 1)];
        [ce barrierAfterEncoderStages:MTLStageDispatch beforeEncoderStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice];

        [ce setComputePipelineState:ps_rdep];
        [at setTexture:fb_dep_rid atIndex:0];
        [at setAddress:outDep.gpuAddress atIndex:0];
        [ce dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
        [ce barrierAfterEncoderStages:MTLStageDispatch beforeEncoderStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice];

        [ce setComputePipelineState:ps_rst];
        [at setTexture:fb_st_rid atIndex:0];
        [at setAddress:outSten.gpuAddress atIndex:0];
        [ce dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
        [ce endEncoding];
        CHECK(commit_and_wait(q4, cb, nil, 0), "Test 2 feedback snapshot view pool GPU commit succeeded");

        const float *oswz = (const float *)outSwz.contents;
        int t2_swz_bad = 0;
        for (int i = 0; i < 64; i++) {
            if (!nearf(oswz[4 * i + 0], 0x40 / 255.0f) || !nearf(oswz[4 * i + 1], 0x80 / 255.0f) ||
                !nearf(oswz[4 * i + 2], 0xCC / 255.0f) || !nearf(oswz[4 * i + 3], 0xE0 / 255.0f)) t2_swz_bad++;
        }
        CHECK(t2_swz_bad == 0, "Test 2 BGRA swizzled snapshot matched (%d bad)", t2_swz_bad);

        // sRGB decode check: 0x80/255 (~0.502) decodes to ~0.2159 in linear space (well below 0.502)
        const float *osrgb = (const float *)outSrgb.contents;
        float lin_g = powf((0x80 / 255.0f + 0.055f) / 1.055f, 2.4f);
        int t2_srgb_bad = 0;
        for (int i = 0; i < 64; i++) {
            if (fabsf(osrgb[4 * i + 1] - lin_g) > 0.01f || !nearf(osrgb[4 * i + 3], 0xE0 / 255.0f)) t2_srgb_bad++;
        }
        CHECK(t2_srgb_bad == 0, "Test 2 RGBA8Unorm->sRGB format-reinterpreted snapshot matched (%d bad, got %.4f want %.4f)",
              t2_srgb_bad, osrgb[1], lin_g);

        const float *ocube = (const float *)outCube.contents;
        int t2_cube_bad = 0;
        for (int f = 0; f < 6; f++) {
            if (!nearf(ocube[4 * f + 0], faceColors[f][0] / 255.0f) ||
                !nearf(ocube[4 * f + 1], faceColors[f][1] / 255.0f) ||
                !nearf(ocube[4 * f + 2], faceColors[f][2] / 255.0f) ||
                !nearf(ocube[4 * f + 3], faceColors[f][3] / 255.0f)) t2_cube_bad++;
        }
        CHECK(t2_cube_bad == 0, "Test 2 2DArray->Cube type-reinterpreted snapshot matched all 6 faces (%d bad)", t2_cube_bad);

        const float *odep = (const float *)outDep.contents;
        const float *odeps = (const float *)outDepS.contents;
        const uint32_t *ost = (const uint32_t *)outSten.contents;
        int t2_ds_bad = 0;
        for (int i = 0; i < 64; i++) {
            if (!nearf(odep[i], 0.625f) ||
                !nearf(odeps[4 * i + 0], 0.625f) || !nearf(odeps[4 * i + 1], 0.625f) ||
                !nearf(odeps[4 * i + 2], 0.625f) || !nearf(odeps[4 * i + 3], 1.0f) ||
                ost[i] != 0x3Cu) t2_ds_bad++;
        }
        CHECK(t2_ds_bad == 0, "Test 2 Depth32Float_Stencil8 depth + swizzled RRR1 + X32_Stencil8 matched (%d bad)", t2_ds_bad);

        // =====================================================================
        // Test 3: Direct GPU deswizzle per-upload-slot MTLTextureViewPool
        //         (UP_TVP_SLOTS = 256, fallback when full, reset after slot
        //         completion, pixel-exact RGBA16Float 2DArray write via
        //         RGBA16Uint MTLResourceID across 32 layers x 3 mips)
        // =====================================================================
        enum { DW_W = 16, DW_H = 16, DW_LAYERS = 32, DW_MIPS = 3 };
        MTLTextureDescriptor *dwDesc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float
                                                                                          width:DW_W height:DW_H mipmapped:YES];
        dwDesc.textureType = MTLTextureType2DArray;
        dwDesc.arrayLength = DW_LAYERS;
        dwDesc.mipmapLevelCount = DW_MIPS;
        dwDesc.storageMode = MTLStorageModePrivate;
        dwDesc.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsagePixelFormatView;
        id<MTLTexture> dwTexA = [dev newTextureWithDescriptor:dwDesc];
        id<MTLTexture> dwTexB = [dev newTextureWithDescriptor:dwDesc];
        id<MTLBuffer> pBuf = [dev newBufferWithLength:256 options:MTLResourceStorageModeShared];
        id<MTLBuffer> rbBuf = [dev newBufferWithLength:(size_t)DW_W * DW_H * DW_LAYERS * 16 options:MTLResourceStorageModeShared];
        CHECK(dwTexA && dwTexB && pBuf && rbBuf, "Test 3 direct deswizzle resources created");
        if (!dwTexA || !dwTexB || !pBuf || !rbBuf) return 1;

        [res addAllocation:dwTexA];
        [res addAllocation:dwTexB];
        [res addAllocation:pBuf];
        [res addAllocation:rbBuf];
        [res commit];

        id<MTLSharedEvent> upEv = [dev newSharedEvent];
        test_up_tvp upTvp = {{NULL}, {0}, NULL};

        // Cycle 0 on slot 0: allocate slot 0 for dwTexA, then exhaust remaining 255 slots and verify 257th returns 0 (fallback)
        MTLResourceID dw_rid_a = {0};
        CHECK(test_up_tvp_alloc(dev, &upTvp, 0, dwTexA, MTLPixelFormatRGBA16Uint, MTLTextureType2DArray,
                                NSMakeRange(0, DW_MIPS), NSMakeRange(0, DW_LAYERS), &dw_rid_a),
              "Test 3 slot 0 index 0 allocated for dwTexA");
        int fill_ok = 1;
        for (int i = 1; i < TEST_UP_TVP_SLOTS; i++) {
            MTLResourceID tmp = {0};
            if (!test_up_tvp_alloc(dev, &upTvp, 0, dwTexA, MTLPixelFormatRGBA16Uint, MTLTextureType2DArray,
                                   NSMakeRange(0, DW_MIPS), NSMakeRange(0, DW_LAYERS), &tmp)) {
                fill_ok = 0; break;
            }
        }
        CHECK(fill_ok && upTvp.used[0] == TEST_UP_TVP_SLOTS, "Test 3 slot 0 filled to UP_TVP_SLOTS=%d", TEST_UP_TVP_SLOTS);
        MTLResourceID overflow_rid = {0};
        CHECK(!test_up_tvp_alloc(dev, &upTvp, 0, dwTexA, MTLPixelFormatRGBA16Uint, MTLTextureType2DArray,
                                 NSMakeRange(0, DW_MIPS), NSMakeRange(0, DW_LAYERS), &overflow_rid),
              "Test 3 slot 0 returns 0 (triggers ObjC fallback) when UP_TVP_SLOTS exhausted");

        // Dispatch direct deswizzle across all 3 mips of dwTexA using dw_rid_a
        for (uint32_t lv = 0; lv < DW_MIPS; lv++) {
            deswz_params_t dp = {DW_W >> lv, DW_H >> lv, DW_LAYERS, lv, 1u};
            memcpy((uint8_t *)pBuf.contents + lv * 64, &dp, sizeof dp);
        }
        [alloc reset];
        [cb beginCommandBufferWithAllocator:alloc];
        ce = [cb computeCommandEncoder];
        [ce setArgumentTable:at];
        [ce setComputePipelineState:ps_deswz];
        [at setTexture:dw_rid_a atIndex:0];
        for (uint32_t lv = 0; lv < DW_MIPS; lv++) {
            uint32_t mw = DW_W >> lv, mh = DW_H >> lv;
            [at setAddress:pBuf.gpuAddress + lv * 64 atIndex:0];
            [ce dispatchThreadgroups:MTLSizeMake((mw + 7) / 8, (mh + 3) / 4, DW_LAYERS)
               threadsPerThreadgroup:MTLSizeMake(8, 4, 1)];
        }
        [ce endEncoding];
        CHECK(commit_and_wait(q4, cb, upEv, 1), "Test 3 upload slot 0 batch 1 completed");

        // Simulate up_begin() after waiting for g_up_alloc_busy[0] == 0: reset slot 0 pool cursor to 0 and reuse index 0 for dwTexB!
        upTvp.used[0] = 0;
        MTLResourceID dw_rid_b = {0};
        CHECK(test_up_tvp_alloc(dev, &upTvp, 0, dwTexB, MTLPixelFormatRGBA16Uint, MTLTextureType2DArray,
                                NSMakeRange(0, DW_MIPS), NSMakeRange(0, DW_LAYERS), &dw_rid_b),
              "Test 3 slot 0 index 0 reused for dwTexB after completion");
        CHECK(dw_rid_b._impl == dw_rid_a._impl, "Test 3 reused slot 0 index 0 matches exact baseResourceID+0");

        for (uint32_t lv = 0; lv < DW_MIPS; lv++) {
            deswz_params_t dp = {DW_W >> lv, DW_H >> lv, DW_LAYERS, lv, 5u};
            memcpy((uint8_t *)pBuf.contents + lv * 64, &dp, sizeof dp);
        }
        [alloc reset];
        [cb beginCommandBufferWithAllocator:alloc];
        ce = [cb computeCommandEncoder];
        [ce setArgumentTable:at];
        [ce setComputePipelineState:ps_deswz];
        [at setTexture:dw_rid_b atIndex:0];
        for (uint32_t lv = 0; lv < DW_MIPS; lv++) {
            uint32_t mw = DW_W >> lv, mh = DW_H >> lv;
            [at setAddress:pBuf.gpuAddress + lv * 64 atIndex:0];
            [ce dispatchThreadgroups:MTLSizeMake((mw + 7) / 8, (mh + 3) / 4, DW_LAYERS)
               threadsPerThreadgroup:MTLSizeMake(8, 4, 1)];
        }
        [ce endEncoding];
        CHECK(commit_and_wait(q4, cb, upEv, 2), "Test 3 upload slot 0 batch 2 (reused pool) completed");

        // Verify both dwTexA (seed=1) and dwTexB (seed=5) across all 3 mips and 32 layers!
        id<MTLTexture> checkTexs[2] = {dwTexA, dwTexB};
        uint32_t checkSeeds[2] = {1u, 5u};
        for (int ti = 0; ti < 2; ti++) {
            int bad = 0;
            for (uint32_t lv = 0; lv < DW_MIPS; lv++) {
                uint32_t mw = DW_W >> lv, mh = DW_H >> lv;
                arr_read_params_t rp = {mw, mh, DW_LAYERS, lv};
                memcpy(pBuf.contents, &rp, sizeof rp);
                [alloc reset];
                [cb beginCommandBufferWithAllocator:alloc];
                ce = [cb computeCommandEncoder];
                [ce setArgumentTable:at];
                [ce setComputePipelineState:ps_rarr];
                [at setTexture:checkTexs[ti].gpuResourceID atIndex:0];
                [at setAddress:rbBuf.gpuAddress atIndex:0];
                [at setAddress:pBuf.gpuAddress atIndex:1];
                [ce dispatchThreadgroups:MTLSizeMake((mw + 3) / 4, (mh + 3) / 4, DW_LAYERS)
                   threadsPerThreadgroup:MTLSizeMake(4, 4, 1)];
                [ce endEncoding];
                CHECK(commit_and_wait(q4, cb, nil, 0), "Test 3 readback tex %d mip %u succeeded", ti, lv);
                const float *out = (const float *)rbBuf.contents;
                uint32_t seed = checkSeeds[ti];
                for (uint32_t z = 0; z < DW_LAYERS; z++) {
                    for (uint32_t y = 0; y < mh; y++) {
                        for (uint32_t x = 0; x < mw; x++) {
                            size_t idx = ((size_t)z * mh + y) * mw + x;
                            float w0 = kHalfLut[(x + seed) & 7u];
                            float w1 = kHalfLut[(y + lv) & 7u];
                            float w2 = kHalfLut[(z + seed * 3u) & 7u];
                            float w3 = kHalfLut[(x + y + z + lv + seed) & 7u];
                            if (!nearf(out[4 * idx + 0], w0) || !nearf(out[4 * idx + 1], w1) ||
                                !nearf(out[4 * idx + 2], w2) || !nearf(out[4 * idx + 3], w3)) bad++;
                        }
                    }
                }
            }
            CHECK(bad == 0, "Test 3 direct deswizzle tex %d (seed=%u) all 32 layers x 3 mips matched (%d bad)",
                  ti, checkSeeds[ti], bad);
        }

        // Verify independent slots 1 and 2 work concurrently with their own pools
        MTLResourceID s1_rid = {0}, s2_rid = {0};
        CHECK(test_up_tvp_alloc(dev, &upTvp, 1, dwTexA, MTLPixelFormatRGBA16Uint, MTLTextureType2DArray,
                                NSMakeRange(0, DW_MIPS), NSMakeRange(0, DW_LAYERS), &s1_rid),
              "Test 3 upload slot 1 pool allocated");
        CHECK(test_up_tvp_alloc(dev, &upTvp, 2, dwTexB, MTLPixelFormatRGBA16Uint, MTLTextureType2DArray,
                                NSMakeRange(0, DW_MIPS), NSMakeRange(0, DW_LAYERS), &s2_rid),
              "Test 3 upload slot 2 pool allocated");
        CHECK(s1_rid._impl != 0 && s2_rid._impl != 0 && s1_rid._impl != s2_rid._impl && s1_rid._impl != dw_rid_a._impl,
              "Test 3 per-slot upload pools have distinct resource IDs");
        test_up_tvp_free(&upTvp);

        printf("t_w35_view_pool_pcm_fb: %d checks, %d failed\n", g_checks, g_fails);
        return g_fails != 0;
    }
}
