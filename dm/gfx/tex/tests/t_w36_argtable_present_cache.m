// Wave 36 Track 2: Metal 4 Persistent ArgumentTable Caching (g_ct, g_ot, g_pcm_at,
// g_present_args, g_touch_args), pcm_run __builtin_ctz set-bit scan, and Zero-ARC
// 120 Hz Present Pass (reusable MTL4RenderPassDescriptor + concurrent offscreen isolation).
// Build & run (macOS 26+/27+):
//   clang -O2 -g -Wall -Wextra -fobjc-arc -o t_w36_argtable_present_cache t_w36_argtable_present_cache.m -framework Metal -framework Foundation
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <dispatch/dispatch.h>
#include <mach/mach_time.h>
#include <math.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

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

static int commit_and_wait(id<MTL4CommandQueue> q4, id<MTL4CommandBuffer> cb) {
    [cb endCommandBuffer];
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block int ok = 1;
    MTL4CommitOptions *opt = [MTL4CommitOptions new];
    [opt addFeedbackHandler:^(id<MTL4CommitFeedback> f) {
        if (f.error) {
            fprintf(stderr, "FAIL: GPU commit error: %s\n", f.error.description.UTF8String);
            ok = 0;
        }
        dispatch_semaphore_signal(sem);
    }];
    id<MTL4CommandBuffer> cbs[] = {cb};
    [q4 commit:cbs count:1 options:opt];
    dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
    return ok;
}

static id<MTLComputePipelineState> make_cps(id<MTL4Compiler> comp, id<MTLLibrary> lib, NSString *name) {
    MTL4LibraryFunctionDescriptor *fd = [MTL4LibraryFunctionDescriptor new];
    fd.library = lib;
    fd.name = name;
    MTL4ComputePipelineDescriptor *cpd = [MTL4ComputePipelineDescriptor new];
    cpd.computeFunctionDescriptor = fd;
    NSError *e = nil;
    id<MTLComputePipelineState> ps = [comp newComputePipelineStateWithDescriptor:cpd compilerTaskOptions:nil error:&e];
    if (!ps) fprintf(stderr, "FAIL: compute pipeline %s: %s\n", name.UTF8String, e ? e.localizedDescription.UTF8String : "nil");
    return ps;
}

static id<MTLRenderPipelineState> make_rps(id<MTL4Compiler> comp, id<MTLLibrary> lib,
                                           NSString *vs, NSString *fs, MTLPixelFormat pf, BOOL blend) {
    MTL4LibraryFunctionDescriptor *vfd = [MTL4LibraryFunctionDescriptor new];
    vfd.library = lib; vfd.name = vs;
    MTL4LibraryFunctionDescriptor *ffd = [MTL4LibraryFunctionDescriptor new];
    ffd.library = lib; ffd.name = fs;
    MTL4RenderPipelineDescriptor *rpd = [MTL4RenderPipelineDescriptor new];
    rpd.vertexFunctionDescriptor = vfd;
    rpd.fragmentFunctionDescriptor = ffd;
    rpd.colorAttachments[0].pixelFormat = pf;
    if (blend) {
        rpd.colorAttachments[0].blendingState = MTL4BlendStateEnabled;
        rpd.colorAttachments[0].sourceRGBBlendFactor = MTLBlendFactorOne;
        rpd.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
        rpd.colorAttachments[0].rgbBlendOperation = MTLBlendOperationAdd;
        rpd.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactorOne;
        rpd.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
        rpd.colorAttachments[0].alphaBlendOperation = MTLBlendOperationAdd;
    }
    NSError *e = nil;
    id<MTLRenderPipelineState> ps = [comp newRenderPipelineStateWithDescriptor:rpd compilerTaskOptions:nil error:&e];
    if (!ps) fprintf(stderr, "FAIL: render pipeline %s/%s: %s\n", vs.UTF8String, fs.UTF8String, e ? e.localizedDescription.UTF8String : "nil");
    return ps;
}

static id<MTLRenderPipelineState> make_mesh_rps(id<MTL4Compiler> comp, id<MTLLibrary> lib,
                                                NSString *os, NSString *ms, NSString *fs, MTLPixelFormat pf) {
    MTL4LibraryFunctionDescriptor *ofd = [MTL4LibraryFunctionDescriptor new];
    ofd.library = lib; ofd.name = os;
    MTL4LibraryFunctionDescriptor *mfd = [MTL4LibraryFunctionDescriptor new];
    mfd.library = lib; mfd.name = ms;
    MTL4LibraryFunctionDescriptor *ffd = [MTL4LibraryFunctionDescriptor new];
    ffd.library = lib; ffd.name = fs;
    MTL4MeshRenderPipelineDescriptor *mpd = [MTL4MeshRenderPipelineDescriptor new];
    mpd.objectFunctionDescriptor = ofd;
    mpd.meshFunctionDescriptor = mfd;
    mpd.fragmentFunctionDescriptor = ffd;
    mpd.payloadMemoryLength = 16;
    mpd.maxTotalThreadsPerObjectThreadgroup = 1;
    mpd.maxTotalThreadsPerMeshThreadgroup = 1;
    mpd.colorAttachments[0].pixelFormat = pf;
    NSError *e = nil;
    id<MTLRenderPipelineState> ps = [comp newRenderPipelineStateWithDescriptor:mpd compilerTaskOptions:nil error:&e];
    if (!ps) fprintf(stderr, "FAIL: mesh pipeline %s/%s/%s: %s\n", os.UTF8String, ms.UTF8String, fs.UTF8String, e ? e.localizedDescription.UTF8String : "nil");
    return ps;
}

typedef struct {
    uint64_t addr[31];
    uint32_t valid;
    uint64_t sets;
    uint64_t skips;
    int cache_on;
} addr_cache_t;

static inline void addr_cache_reset(addr_cache_t *c, int cache_on) {
    memset(c, 0, sizeof *c);
    c->cache_on = cache_on;
}

static inline void addr_cache_set(addr_cache_t *c, id<MTL4ArgumentTable> at, uint64_t gpu, NSUInteger i) {
    if (i < 31) {
        uint32_t bit = 1u << i;
        if (c->cache_on && (c->valid & bit) && c->addr[i] == gpu) {
            c->skips++;
            return;
        }
        c->addr[i] = gpu;
        c->valid |= bit;
    }
    [at setAddress:gpu atIndex:i];
    c->sets++;
}

typedef struct {
    uint64_t crid[8];
    uint32_t cvalid;
    uint64_t sets;
    uint64_t skips;
    int cache_on;
} pcm_color_cache_t;

static inline void pcm_color_bind(pcm_color_cache_t *c, id<MTL4ArgumentTable> at,
                                  const MTLResourceID *out_rid, int n) {
    for (int i = 0; i < n; i++) {
        uint64_t crid = out_rid[i]._impl;
        uint32_t cbit = 1u << i;
        if (!c->cache_on || !(c->cvalid & cbit) || c->crid[i] != crid) {
            [at setTexture:out_rid[i] atIndex:(NSUInteger)i];
            [at setTexture:out_rid[i] atIndex:(NSUInteger)(8 + i)];
            c->crid[i] = crid;
            c->cvalid |= cbit;
            c->sets++;
        } else {
            c->skips++;
        }
    }
}

typedef struct {
    uint64_t trid;
    uint64_t srid;
    uint64_t uaddr;
    uint32_t bvalid;
    uint64_t sets;
    uint64_t skips;
    int cache_on;
} present_at_cache_t;

static inline void present_at_bind(present_at_cache_t *c, id<MTL4ArgumentTable> at,
                                   MTLResourceID trid, MTLResourceID srid, uint64_t uaddr) {
    if (!c->cache_on || !(c->bvalid & 1u) || c->trid != trid._impl) {
        [at setTexture:trid atIndex:0];
        c->trid = trid._impl;
        c->bvalid |= 1u;
        c->sets++;
    } else {
        c->skips++;
    }
    if (!c->cache_on || !(c->bvalid & 2u) || c->srid != srid._impl) {
        [at setSamplerState:srid atIndex:0];
        c->srid = srid._impl;
        c->bvalid |= 2u;
        c->sets++;
    } else {
        c->skips++;
    }
    if (!c->cache_on || !(c->bvalid & 4u) || c->uaddr != uaddr) {
        [at setAddress:uaddr atIndex:0];
        c->uaddr = uaddr;
        c->bvalid |= 4u;
        c->sets++;
    } else {
        c->skips++;
    }
}

static NSString *const kTestMSL =
    @"#include <metal_stdlib>\n"
     "using namespace metal;\n"
     "kernel void ct_accum(constant uint4 &a [[buffer(0)]],\n"
     "                     constant uint4 &b [[buffer(1)]],\n"
     "                     constant uint4 &c [[buffer(2)]],\n"
     "                     device uint4 *out [[buffer(3)]],\n"
     "                     uint gid [[thread_position_in_grid]]) {\n"
     "    if (gid >= 16u) return;\n"
     "    out[gid] = a + b * 3u + c * 7u + uint4(gid, gid * 2u, gid * 3u, gid * 4u);\n"
     "}\n"
     "kernel void ct_rb_swap(constant uint4 &p [[buffer(0)]],\n"
     "                       device uint4 *out [[buffer(3)]],\n"
     "                       uint gid [[thread_position_in_grid]]) {\n"
     "    if (gid >= 16u) return;\n"
     "    out[gid] = uint4(p.z, p.y, p.x, p.w) ^ uint4(gid);\n"
     "}\n"
     "struct MV { float4 p [[position]]; float4 col; };\n"
     "using Tri = mesh<MV, void, 3, 1, topology::triangle>;\n"
     "struct OtPL { uint4 col; };\n"
     "[[object]] void ot_obj(object_data OtPL &pl [[payload]], mesh_grid_properties g,\n"
     "                       constant uint4 &obj_a [[buffer(0)]],\n"
     "                       constant uint2 &draw_rec [[buffer(29)]]) {\n"
     "    pl.col = uint4((obj_a.x + draw_rec.x) & 0xffu,\n"
     "                   (obj_a.y + draw_rec.y) & 0xffu,\n"
     "                   obj_a.z & 0xffu,\n"
     "                   255u);\n"
     "    g.set_threadgroups_per_grid(uint3(1, 1, 1));\n"
     "}\n"
     "[[mesh]] void ot_mesh(Tri out, const object_data OtPL &pl [[payload]]) {\n"
     "    float4 c = float4(pl.col) / 255.0f;\n"
     "    out.set_primitive_count(1);\n"
     "    out.set_vertex(0, MV{float4(-1, -1, 0.5, 1), c});\n"
     "    out.set_vertex(1, MV{float4( 3, -1, 0.5, 1), c});\n"
     "    out.set_vertex(2, MV{float4(-1,  3, 0.5, 1), c});\n"
     "    out.set_index(0, 0); out.set_index(1, 1); out.set_index(2, 2);\n"
     "}\n"
     "fragment float4 ot_frag(MV in [[stage_in]]) { return in.col; }\n"
     "kernel void pcm_rt1_add(texture2d<float, access::write> out0 [[texture(0)]],\n"
     "                        texture2d<float, access::read>  in0  [[texture(8)]],\n"
     "                        constant float4 &delta [[buffer(12)]],\n"
     "                        uint2 gid [[thread_position_in_grid]]) {\n"
     "    if (gid.x >= out0.get_width() || gid.y >= out0.get_height()) return;\n"
     "    out0.write(saturate(in0.read(gid) + delta), gid);\n"
     "}\n"
     "kernel void pcm_mrt2_add(texture2d<float, access::write> out0 [[texture(0)]],\n"
     "                         texture2d<float, access::write> out1 [[texture(1)]],\n"
     "                         texture2d<float, access::read>  in0  [[texture(8)]],\n"
     "                         texture2d<float, access::read>  in1  [[texture(9)]],\n"
     "                         constant float4 &delta [[buffer(12)]],\n"
     "                         uint2 gid [[thread_position_in_grid]]) {\n"
     "    if (gid.x >= out0.get_width() || gid.y >= out0.get_height()) return;\n"
     "    out0.write(saturate(in0.read(gid) + delta), gid);\n"
     "    out1.write(saturate(in1.read(gid) + delta.gbar), gid);\n"
     "}\n"
     "struct PV { float4 p [[position]]; float2 uv; };\n"
     "vertex PV present_vs(uint id [[vertex_id]]) {\n"
     "    float2 uv = float2((id << 1) & 2, id & 2);\n"
     "    PV o;\n"
     "    o.p = float4(uv * float2(2, -2) + float2(-1, 1), 0, 1);\n"
     "    o.uv = uv;\n"
     "    return o;\n"
     "}\n"
     "struct PresentU { float4 rect; float4 tint; };\n"
     "fragment float4 present_fs(PV in [[stage_in]],\n"
     "                           texture2d<float> t [[texture(0)]],\n"
     "                           sampler s [[sampler(0)]],\n"
     "                           constant PresentU &u [[buffer(0)]]) {\n"
     "    float2 uv = in.uv * u.rect.zw + u.rect.xy;\n"
     "    return saturate(t.sample(s, uv) + u.tint);\n"
     "}\n"
     "struct TouchQ { float4 dst; float4 src; };\n"
     "vertex PV touch_vs(uint id [[vertex_id]], const device TouchQ *q [[buffer(0)]]) {\n"
     "    float2 c = float2(id & 1, id >> 1);\n"
     "    float2 d = q[0].dst.xy + c * q[0].dst.zw;\n"
     "    PV o;\n"
     "    o.p = float4(d.x * 2.0f - 1.0f, 1.0f - d.y * 2.0f, 0.0f, 1.0f);\n"
     "    o.uv = q[0].src.xy + c * q[0].src.zw;\n"
     "    return o;\n"
     "}\n"
     "fragment float4 touch_fs(PV in [[stage_in]],\n"
     "                         texture2d<float> t [[texture(0)]],\n"
     "                         sampler s [[sampler(0)]]) {\n"
     "    return t.sample(s, in.uv);\n"
     "}\n";

static void fill_solid_rgba8(id<MTLTexture> tex, uint8_t r, uint8_t g, uint8_t b, uint8_t a) {
    NSUInteger w = tex.width, h = tex.height;
    size_t n = (size_t)w * (size_t)h * 4;
    uint8_t *px = malloc(n);
    for (NSUInteger i = 0; i < w * h; i++) {
        px[4 * i + 0] = r; px[4 * i + 1] = g; px[4 * i + 2] = b; px[4 * i + 3] = a;
    }
    [tex replaceRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0 withBytes:px bytesPerRow:w * 4];
    free(px);
}

static void check_pcm_ctz_scan(void) {
    const uint32_t edge_masks[] = {
        0u,
        0x7fffffffu,
        0xffffffffu,
        (1u << 12) | (1u << 13) | (1u << 28),
        (1u << 12) | (1u << 13) | (1u << 28) | (1u << 31),
        1u << 0,
        1u << 30,
        1u << 31,
        0x55555555u,
        0xaaaaaaaau,
        (1u << 0) | (1u << 11) | (1u << 14) | (1u << 27) | (1u << 29) | (1u << 30),
    };
    int bad = 0;
    uint32_t rng = 0x12345678u;
    size_t n_edge = sizeof(edge_masks) / sizeof(edge_masks[0]);
    for (size_t t = 0; t < n_edge + 1024; t++) {
        uint32_t mask;
        if (t < n_edge) {
            mask = edge_masks[t];
        } else {
            rng ^= rng << 13; rng ^= rng >> 17; rng ^= rng << 5;
            mask = rng;
        }
        NSUInteger ref_slots[31], fast_slots[31];
        int ref_n = 0, fast_n = 0;
        for (NSUInteger i = 0; i < 31; i++) {
            if (i != 12 && i != 13 && i != 28 && ((mask >> i) & 1u)) ref_slots[ref_n++] = i;
        }
        for (uint32_t m = mask & ~((1u << 12) | (1u << 13) | (1u << 28)) & 0x7fffffffu; m; m &= m - 1) {
            NSUInteger i = (NSUInteger)__builtin_ctz(m);
            fast_slots[fast_n++] = i;
        }
        if (ref_n != fast_n || (ref_n > 0 && memcmp(ref_slots, fast_slots, (size_t)ref_n * sizeof(NSUInteger)) != 0)) {
            bad++;
        }
    }
    CHECK(bad == 0, "Test 2a pcm_run __builtin_ctz set-bit scan matched 0..30 reference across %zu masks (%d bad)",
          n_edge + 1024, bad);
}

int main(void) {
    @autoreleasepool {
        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        if (!dev) {
            printf("t_w36_argtable_present_cache: no Metal device, skipping\n");
            return 0;
        }
        BOOL metal4 = [dev supportsFamily:MTLGPUFamilyMetal4];
        printf("device %s (Metal4=%d)\n", dev.name.UTF8String, (int)metal4);
        if (!metal4) {
            printf("t_w36_argtable_present_cache: no Metal 4 support on %s, skipping\n", dev.name.UTF8String);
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

        id<MTLComputePipelineState> ps_accum = make_cps(comp, lib, @"ct_accum");
        id<MTLComputePipelineState> ps_rbsw  = make_cps(comp, lib, @"ct_rb_swap");
        id<MTLComputePipelineState> ps_pcm1  = make_cps(comp, lib, @"pcm_rt1_add");
        id<MTLComputePipelineState> ps_pcm2  = make_cps(comp, lib, @"pcm_mrt2_add");
        id<MTLRenderPipelineState>  ps_ot    = make_mesh_rps(comp, lib, @"ot_obj", @"ot_mesh", @"ot_frag", MTLPixelFormatRGBA8Unorm);
        id<MTLRenderPipelineState>  ps_pres  = make_rps(comp, lib, @"present_vs", @"present_fs", MTLPixelFormatRGBA8Unorm, NO);
        id<MTLRenderPipelineState>  ps_touch = make_rps(comp, lib, @"touch_vs", @"touch_fs", MTLPixelFormatRGBA8Unorm, YES);
        CHECK(ps_accum && ps_rbsw && ps_pcm1 && ps_pcm2 && ps_ot && ps_pres && ps_touch,
              "all Metal 4 compute, mesh/object, and present pipelines compiled");
        if (!ps_accum || !ps_rbsw || !ps_pcm1 || !ps_pcm2 || !ps_ot || !ps_pres || !ps_touch) return 1;

        MTL4CommandQueueDescriptor *qd = [MTL4CommandQueueDescriptor new];
        qd.label = @"w36-argtable-q4";
        id<MTL4CommandQueue> q4 = [dev newMTL4CommandQueueWithDescriptor:qd error:&err];
        MTLResidencySetDescriptor *rd = [MTLResidencySetDescriptor new];
        rd.initialCapacity = 128;
        rd.label = @"w36-argtable-res";
        id<MTLResidencySet> res = [dev newResidencySetWithDescriptor:rd error:&err];
        id<MTL4CommandAllocator> alloc = [dev newCommandAllocator];
        id<MTL4CommandBuffer> cb = [dev newCommandBuffer];
        MTLSamplerDescriptor *sd = [MTLSamplerDescriptor new];
        sd.minFilter = sd.magFilter = MTLSamplerMinMagFilterNearest;
        sd.sAddressMode = sd.tAddressMode = MTLSamplerAddressModeClampToEdge;
        sd.supportArgumentBuffers = YES;
        id<MTLSamplerState> samp = [dev newSamplerStateWithDescriptor:sd];
        CHECK(q4 && res && alloc && cb && samp, "Metal 4 queue/residency/allocator/cb/sampler created");
        if (!q4 || !res || !alloc || !cb || !samp) return 1;
        [res requestResidency];
        [q4 addResidencySet:res];

        // =====================================================================
        // Test 1a: Persistent g_ct Compute MTL4ArgumentTable Address Cache
        //          across multiple encoders & command buffers + slot-0 rb_swap
        // =====================================================================
        MTL4ArgumentTableDescriptor *ctd = [MTL4ArgumentTableDescriptor new];
        ctd.maxBufferBindCount = 31;
        ctd.maxTextureBindCount = 1;
        ctd.initializeBindings = YES;
        id<MTL4ArgumentTable> g_ct = [dev newArgumentTableWithDescriptor:ctd error:&err];
        CHECK(g_ct != nil, "g_ct argument table created");
        if (!g_ct) return 1;

        enum { CT_PASSES = 40, CT_LANES = 16, CT_STRIDE = 16 * 16 };
        id<MTLBuffer> ctConstA0 = [dev newBufferWithLength:64 options:MTLResourceStorageModeShared];
        id<MTLBuffer> ctConstA1 = [dev newBufferWithLength:64 options:MTLResourceStorageModeShared];
        id<MTLBuffer> ctConstB0 = [dev newBufferWithLength:64 options:MTLResourceStorageModeShared];
        id<MTLBuffer> ctConstB1 = [dev newBufferWithLength:64 options:MTLResourceStorageModeShared];
        id<MTLBuffer> ctConstC0 = [dev newBufferWithLength:64 options:MTLResourceStorageModeShared];
        id<MTLBuffer> ctRbSwapP = [dev newBufferWithLength:64 options:MTLResourceStorageModeShared];
        id<MTLBuffer> ctOutRef  = [dev newBufferWithLength:CT_PASSES * CT_STRIDE options:MTLResourceStorageModeShared];
        id<MTLBuffer> ctOutCch  = [dev newBufferWithLength:CT_PASSES * CT_STRIDE options:MTLResourceStorageModeShared];
        uint32_t vA0[4] = {10, 20, 30, 40}, vA1[4] = {101, 202, 303, 404};
        uint32_t vB0[4] = {5, 6, 7, 8},     vB1[4] = {55, 66, 77, 88};
        uint32_t vC0[4] = {1, 2, 3, 4},     vRB[4] = {0x11, 0x22, 0x33, 0x44};
        memcpy(ctConstA0.contents, vA0, sizeof vA0);
        memcpy(ctConstA1.contents, vA1, sizeof vA1);
        memcpy(ctConstB0.contents, vB0, sizeof vB0);
        memcpy(ctConstB1.contents, vB1, sizeof vB1);
        memcpy(ctConstC0.contents, vC0, sizeof vC0);
        memcpy(ctRbSwapP.contents, vRB, sizeof vRB);

        [res addAllocation:ctConstA0]; [res addAllocation:ctConstA1];
        [res addAllocation:ctConstB0]; [res addAllocation:ctConstB1];
        [res addAllocation:ctConstC0]; [res addAllocation:ctRbSwapP];
        [res addAllocation:ctOutRef];  [res addAllocation:ctOutCch];
        [res commit];

        addr_cache_t ct_cache_stats = {0};
        for (int mode = 0; mode < 2; mode++) {
            addr_cache_t cache;
            addr_cache_reset(&cache, mode);
            id<MTLBuffer> dstBuf = mode == 0 ? ctOutRef : ctOutCch;
            memset(dstBuf.contents, 0, dstBuf.length);
            // 4 command buffers x 2 encoders x 5 dispatches = 40 passes
            for (int cbi = 0; cbi < 4; cbi++) {
                [alloc reset];
                [cb beginCommandBufferWithAllocator:alloc];
                for (int eni = 0; eni < 2; eni++) {
                    id<MTL4ComputeCommandEncoder> ce = [cb computeCommandEncoder];
                    [ce setArgumentTable:g_ct];
                    for (int k = 0; k < 5; k++) {
                        int p = (cbi * 2 + eni) * 5 + k;
                        uint64_t out_addr = dstBuf.gpuAddress + (uint64_t)p * CT_STRIDE;
                        if (p == 10) {
                            // Mimic rb_swap_gpu clobbering slot 0 via enc_c_args
                            addr_cache_set(&cache, g_ct, ctRbSwapP.gpuAddress, 0);
                            addr_cache_set(&cache, g_ct, out_addr, 3);
                            [ce setComputePipelineState:ps_rbsw];
                            [ce dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(CT_LANES, 1, 1)];
                        } else {
                            // Pass 11 restores ctConstA0 at slot 0 after pass 10 clobbered it;
                            // passes 20..39 switch slot 1 to ctConstB1 and slot 0 to ctConstA1 at pass 30.
                            uint64_t a_addr = (p >= 30) ? ctConstA1.gpuAddress : ctConstA0.gpuAddress;
                            uint64_t b_addr = (p >= 20) ? ctConstB1.gpuAddress : ctConstB0.gpuAddress;
                            addr_cache_set(&cache, g_ct, a_addr, 0);
                            addr_cache_set(&cache, g_ct, b_addr, 1);
                            addr_cache_set(&cache, g_ct, ctConstC0.gpuAddress, 2);
                            // Also re-bind identical static slot 4 & 5 to exercise high multi-slot reuse
                            addr_cache_set(&cache, g_ct, ctConstA0.gpuAddress, 4);
                            addr_cache_set(&cache, g_ct, ctConstB0.gpuAddress, 5);
                            addr_cache_set(&cache, g_ct, ctConstC0.gpuAddress, 6);
                            addr_cache_set(&cache, g_ct, ctConstA0.gpuAddress, 7);
                            addr_cache_set(&cache, g_ct, ctConstB0.gpuAddress, 8);
                            addr_cache_set(&cache, g_ct, ctConstC0.gpuAddress, 9);
                            addr_cache_set(&cache, g_ct, out_addr, 3);
                            [ce setComputePipelineState:ps_accum];
                            [ce dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(CT_LANES, 1, 1)];
                        }
                        [ce barrierAfterEncoderStages:MTLStageDispatch beforeEncoderStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice];
                    }
                    [ce endEncoding];
                }
                CHECK(commit_and_wait(q4, cb), "Test 1a g_ct mode=%d cb=%d succeeded", mode, cbi);
            }
            if (mode == 1) ct_cache_stats = cache;
        }
        CHECK(memcmp(ctOutRef.contents, ctOutCch.contents, CT_PASSES * CT_STRIDE) == 0,
              "Test 1a g_ct cached vs uncached bit-exact GPU readback parity across 40 passes");
        const uint32_t *p10 = (const uint32_t *)((const uint8_t *)ctOutCch.contents + 10 * CT_STRIDE);
        const uint32_t *p11 = (const uint32_t *)((const uint8_t *)ctOutCch.contents + 11 * CT_STRIDE);
        CHECK(p10[0] == 0x33u && p10[1] == 0x22u && p10[2] == 0x11u && p10[3] == 0x44u,
              "Test 1a pass 10 rb_swap slot-0 clobber produced expected swapped output");
        CHECK(p11[0] == (10u + 5u * 3u + 1u * 7u),
              "Test 1a pass 11 restored slot 0 cleanly after rb_swap (got %u)", p11[0]);
        double ct_skip_pct = 100.0 * (double)ct_cache_stats.skips / (double)(ct_cache_stats.sets + ct_cache_stats.skips);
        printf("Test 1a g_ct cache: sets=%llu skips=%llu (%.1f%% skipped)\n",
               (unsigned long long)ct_cache_stats.sets, (unsigned long long)ct_cache_stats.skips, ct_skip_pct);
        CHECK(ct_skip_pct >= 85.0, "Test 1a g_ct skip ratio >= 85%% (got %.1f%%)", ct_skip_pct);

        // =====================================================================
        // Test 1b: Persistent g_ot Object/Task MTL4ArgumentTable Address Cache
        //          across multiple render passes & command buffers (slots 0 & 29)
        // =====================================================================
        id<MTL4ArgumentTable> g_ot = [dev newArgumentTableWithDescriptor:ctd error:&err];
        CHECK(g_ot != nil, "g_ot argument table created");
        if (!g_ot) return 1;

        id<MTLBuffer> otObjA0 = [dev newBufferWithLength:64 options:MTLResourceStorageModeShared];
        id<MTLBuffer> otObjA1 = [dev newBufferWithLength:64 options:MTLResourceStorageModeShared];
        id<MTLBuffer> otDraw0 = [dev newBufferWithLength:64 options:MTLResourceStorageModeShared];
        id<MTLBuffer> otDraw1 = [dev newBufferWithLength:64 options:MTLResourceStorageModeShared];
        uint32_t oa0[4] = {40, 80, 120, 255}, oa1[4] = {100, 140, 180, 255};
        uint32_t dr0[2] = {10, 20}, dr1[2] = {30, 50};
        memcpy(otObjA0.contents, oa0, sizeof oa0);
        memcpy(otObjA1.contents, oa1, sizeof oa1);
        memcpy(otDraw0.contents, dr0, sizeof dr0);
        memcpy(otDraw1.contents, dr1, sizeof dr1);

        MTLTextureDescriptor *otTd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                        width:4 height:4 mipmapped:NO];
        otTd.storageMode = MTLStorageModeShared;
        otTd.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        id<MTLTexture> otTex = [dev newTextureWithDescriptor:otTd];
        id<MTLBuffer> otOutRef = [dev newBufferWithLength:36 * 16 options:MTLResourceStorageModeShared];
        id<MTLBuffer> otOutCch = [dev newBufferWithLength:36 * 16 options:MTLResourceStorageModeShared];
        [res addAllocation:otObjA0]; [res addAllocation:otObjA1];
        [res addAllocation:otDraw0]; [res addAllocation:otDraw1];
        [res addAllocation:otTex];
        [res addAllocation:otOutRef]; [res addAllocation:otOutCch];
        [res commit];

        enum { OT_PASSES = 36 };
        addr_cache_t ot_cache_stats = {0};
        for (int mode = 0; mode < 2; mode++) {
            addr_cache_t cache;
            addr_cache_reset(&cache, mode);
            id<MTLBuffer> dstBuf = mode == 0 ? otOutRef : otOutCch;
            memset(dstBuf.contents, 0, dstBuf.length);
            // 3 command buffers x 12 render encoders per CB = 36 passes
            for (int cbi = 0; cbi < 3; cbi++) {
                [alloc reset];
                [cb beginCommandBufferWithAllocator:alloc];
                for (int k = 0; k < 12; k++) {
                    int p = cbi * 12 + k;
                    MTL4RenderPassDescriptor *rp = [MTL4RenderPassDescriptor new];
                    rp.colorAttachments[0].texture = otTex;
                    rp.colorAttachments[0].loadAction = MTLLoadActionClear;
                    rp.colorAttachments[0].storeAction = MTLStoreActionStore;
                    rp.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1);
                    id<MTL4RenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:rp];
                    [re barrierAfterQueueStages:MTLStageAll beforeStages:MTLStageAll visibilityOptions:MTL4VisibilityOptionDevice];
                    [re setRenderPipelineState:ps_ot];
                    [re setArgumentTable:g_ot atStages:MTLRenderStageObject];
                    uint64_t obj_addr  = (p >= 18) ? otObjA1.gpuAddress : otObjA0.gpuAddress;
                    uint64_t draw_addr = (p >= 12 && p < 24) ? otDraw1.gpuAddress : otDraw0.gpuAddress;
                    addr_cache_set(&cache, g_ot, obj_addr, 0);
                    addr_cache_set(&cache, g_ot, draw_addr, 29);
                    [re drawMeshThreadgroups:MTLSizeMake(1, 1, 1)
                 threadsPerObjectThreadgroup:MTLSizeMake(1, 1, 1)
                   threadsPerMeshThreadgroup:MTLSizeMake(1, 1, 1)];
                    [re barrierAfterStages:MTLStageAll beforeQueueStages:MTLStageAll visibilityOptions:MTL4VisibilityOptionDevice];
                    [re endEncoding];

                    id<MTL4ComputeCommandEncoder> ce = [cb computeCommandEncoder];
                    [ce barrierAfterQueueStages:MTLStageAll beforeStages:MTLStageAll visibilityOptions:MTL4VisibilityOptionDevice];
                    [ce copyFromTexture:otTex
                            sourceSlice:0
                            sourceLevel:0
                           sourceOrigin:MTLOriginMake(1, 1, 0)
                             sourceSize:MTLSizeMake(1, 1, 1)
                               toBuffer:dstBuf
                      destinationOffset:(NSUInteger)p * 16
                 destinationBytesPerRow:16
               destinationBytesPerImage:16];
                    [ce barrierAfterStages:MTLStageAll beforeQueueStages:MTLStageAll visibilityOptions:MTL4VisibilityOptionDevice];
                    [ce endEncoding];
                }
                CHECK(commit_and_wait(q4, cb), "Test 1b g_ot mode=%d cb=%d succeeded", mode, cbi);
            }
            if (mode == 1) ot_cache_stats = cache;
        }
        const uint8_t *otRefBytes = (const uint8_t *)otOutRef.contents;
        const uint8_t *otCchBytes = (const uint8_t *)otOutCch.contents;
        int ot_diff = 0;
        for (int p = 0; p < OT_PASSES; p++) {
            if (memcmp(otRefBytes + p * 16, otCchBytes + p * 16, 4) != 0) ot_diff++;
        }
        CHECK(ot_diff == 0,
              "Test 1b g_ot cached vs uncached bit-exact pixel parity across %d passes (%d diff)", OT_PASSES, ot_diff);
        const uint8_t *ot0  = otCchBytes + 0 * 16;
        const uint8_t *ot12 = otCchBytes + 12 * 16;
        const uint8_t *ot24 = otCchBytes + 24 * 16;
        CHECK(ot0[0] == 50 && ot0[1] == 100 && ot0[2] == 120,
              "Test 1b g_ot pass 0 expected (50,100,120) got (%u,%u,%u)", ot0[0], ot0[1], ot0[2]);
        CHECK(ot12[0] == 70 && ot12[1] == 130 && ot12[2] == 120,
              "Test 1b g_ot pass 12 draw_rec slot-29 update expected (70,130,120) got (%u,%u,%u)", ot12[0], ot12[1], ot12[2]);
        CHECK(ot24[0] == 110 && ot24[1] == 160 && ot24[2] == 180,
              "Test 1b g_ot pass 24 obj slot-0 update expected (110,160,180) got (%u,%u,%u)", ot24[0], ot24[1], ot24[2]);
        double ot_skip_pct = 100.0 * (double)ot_cache_stats.skips / (double)(ot_cache_stats.sets + ot_cache_stats.skips);
        printf("Test 1b g_ot cache: sets=%llu skips=%llu (%.1f%% skipped)\n",
               (unsigned long long)ot_cache_stats.sets, (unsigned long long)ot_cache_stats.skips, ot_skip_pct);
        CHECK(ot_skip_pct >= 85.0, "Test 1b g_ot skip ratio >= 85%% (got %.1f%%)", ot_skip_pct);

        // =====================================================================
        // Test 2: pcm_run __builtin_ctz Set-Bit Scan & Dual-Slot Color Cache
        // =====================================================================
        check_pcm_ctz_scan();

        MTL4ArgumentTableDescriptor *pcmd = [MTL4ArgumentTableDescriptor new];
        pcmd.maxBufferBindCount = 31;
        pcmd.maxTextureBindCount = 17;
        pcmd.initializeBindings = YES;
        id<MTL4ArgumentTable> g_pcm_at = [dev newArgumentTableWithDescriptor:pcmd error:&err];
        CHECK(g_pcm_at != nil, "g_pcm_at argument table created");
        if (!g_pcm_at) return 1;

        MTLTextureDescriptor *ptd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                       width:4 height:4 mipmapped:NO];
        ptd.storageMode = MTLStorageModeShared;
        ptd.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        id<MTLTexture> pcmRef[4], pcmCch[4];
        for (int i = 0; i < 4; i++) {
            pcmRef[i] = [dev newTextureWithDescriptor:ptd];
            pcmCch[i] = [dev newTextureWithDescriptor:ptd];
            [res addAllocation:pcmRef[i]];
            [res addAllocation:pcmCch[i]];
        }
        id<MTLBuffer> pcmDelta = [dev newBufferWithLength:64 options:MTLResourceStorageModeShared];
        float dv[4] = {16.0f / 255.0f, 32.0f / 255.0f, 8.0f / 255.0f, 0.0f};
        memcpy(pcmDelta.contents, dv, sizeof dv);
        [res addAllocation:pcmDelta];
        [res commit];

        pcm_color_cache_t pcm_c_stats = {0};
        for (int mode = 0; mode < 2; mode++) {
            id<MTLTexture> __strong *ts = mode == 0 ? pcmRef : pcmCch;
            fill_solid_rgba8(ts[0], 10, 20, 30, 255);
            fill_solid_rgba8(ts[1], 40, 50, 60, 255);
            fill_solid_rgba8(ts[2], 70, 80, 90, 255);
            fill_solid_rgba8(ts[3], 100, 110, 120, 255);
            pcm_color_cache_t cc = {0};
            cc.cache_on = mode;

            // Sequence of 6 passes: {0}, {0}, {0,1}, {0,1}, {2,1}, {2,3}
            const int plan_n[6] = {1, 1, 2, 2, 2, 2};
            const int plan_t[6][2] = {{0, -1}, {0, -1}, {0, 1}, {0, 1}, {2, 1}, {2, 3}};
            [alloc reset];
            [cb beginCommandBufferWithAllocator:alloc];
            id<MTL4ComputeCommandEncoder> ce = [cb computeCommandEncoder];
            [ce setArgumentTable:g_pcm_at];
            [g_pcm_at setAddress:pcmDelta.gpuAddress atIndex:12];
            for (int step = 0; step < 6; step++) {
                MTLResourceID rids[2];
                int n = plan_n[step];
                for (int i = 0; i < n; i++) rids[i] = ts[plan_t[step][i]].gpuResourceID;
                pcm_color_bind(&cc, g_pcm_at, rids, n);
                [ce setComputePipelineState:n == 1 ? ps_pcm1 : ps_pcm2];
                [ce dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(4, 4, 1)];
                [ce barrierAfterEncoderStages:MTLStageDispatch beforeEncoderStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice];
            }
            [ce endEncoding];
            CHECK(commit_and_wait(q4, cb), "Test 2b g_pcm_at mode=%d succeeded", mode);
            if (mode == 1) pcm_c_stats = cc;
        }
        int pcm_bad = 0;
        for (int i = 0; i < 4; i++) {
            uint8_t bRef[4 * 4 * 4], bCch[4 * 4 * 4];
            [pcmRef[i] getBytes:bRef bytesPerRow:4 * 4 fromRegion:MTLRegionMake2D(0, 0, 4, 4) mipmapLevel:0];
            [pcmCch[i] getBytes:bCch bytesPerRow:4 * 4 fromRegion:MTLRegionMake2D(0, 0, 4, 4) mipmapLevel:0];
            if (memcmp(bRef, bCch, sizeof bRef) != 0) pcm_bad++;
        }
        CHECK(pcm_bad == 0, "Test 2b g_pcm_at dual-slot color-target cache matched uncached across all 4 targets (%d bad)", pcm_bad);
        // Expected on cached mode: 10 total slot binds -> 4 sets (s0=t0, s1=t1, s0=t2, s1=t3), 6 skips!
        CHECK(pcm_c_stats.sets == 4 && pcm_c_stats.skips == 6,
              "Test 2b g_pcm_at color cache counts exact (sets=%llu skips=%llu, expected 4/6)",
              (unsigned long long)pcm_c_stats.sets, (unsigned long long)pcm_c_stats.skips);
        printf("Test 2b g_pcm_at dual-slot color cache: sets=%llu skips=%llu\n",
               (unsigned long long)pcm_c_stats.sets, (unsigned long long)pcm_c_stats.skips);

        // =====================================================================
        // Test 3: Reusable MTL4RenderPassDescriptor + Cached g_present_args /
        //         g_touch_args + Concurrent Offscreen MTL4ArgumentTable Isolation
        // =====================================================================
        enum { PW = 32, PH = 32, LIVE_FRAMES = 120, OFF_FRAMES = 24 };
        MTLTextureDescriptor *srcTd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                         width:PW height:PH mipmapped:NO];
        srcTd.storageMode = MTLStorageModeShared;
        srcTd.usage = MTLTextureUsageShaderRead;
        MTLTextureDescriptor *dstTd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                         width:PW height:PH mipmapped:NO];
        dstTd.storageMode = MTLStorageModeShared;
        dstTd.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;

        id<MTLTexture> liveSrc[2], liveDst[3], offSrc[2], offDst[OFF_FRAMES], touchTex;
        for (int i = 0; i < 2; i++) {
            liveSrc[i] = [dev newTextureWithDescriptor:srcTd];
            offSrc[i]  = [dev newTextureWithDescriptor:srcTd];
            [res addAllocation:liveSrc[i]];
            [res addAllocation:offSrc[i]];
        }
        fill_solid_rgba8(liveSrc[0], 20, 120, 200, 255);
        fill_solid_rgba8(liveSrc[1], 40, 160, 220, 255);
        fill_solid_rgba8(offSrc[0],  210, 50, 30, 255);
        fill_solid_rgba8(offSrc[1],  190, 90, 20, 255);

        touchTex = [dev newTextureWithDescriptor:srcTd];
        fill_solid_rgba8(touchTex, 255, 255, 0, 255);
        [res addAllocation:touchTex];

        for (int i = 0; i < 3; i++) {
            liveDst[i] = [dev newTextureWithDescriptor:dstTd];
            [res addAllocation:liveDst[i]];
        }
        for (int i = 0; i < OFF_FRAMES; i++) {
            offDst[i] = [dev newTextureWithDescriptor:dstTd];
            [res addAllocation:offDst[i]];
        }

        id<MTLBuffer> liveUv[3], offUv[OFF_FRAMES];
        for (int i = 0; i < 3; i++) {
            liveUv[i] = [dev newBufferWithLength:256 options:MTLResourceStorageModeShared];
            [res addAllocation:liveUv[i]];
        }
        for (int i = 0; i < OFF_FRAMES; i++) {
            offUv[i] = [dev newBufferWithLength:256 options:MTLResourceStorageModeShared];
            [res addAllocation:offUv[i]];
        }
        [res commit];

        MTL4ArgumentTableDescriptor *pad = [MTL4ArgumentTableDescriptor new];
        pad.maxTextureBindCount = 1;
        pad.maxSamplerStateBindCount = 1;
        pad.maxBufferBindCount = 1;
        pad.initializeBindings = YES;
        id<MTL4ArgumentTable> g_present_args = [dev newArgumentTableWithDescriptor:pad error:&err];
        id<MTL4ArgumentTable> g_touch_args   = [dev newArgumentTableWithDescriptor:pad error:&err];
        CHECK(g_present_args && g_touch_args, "Test 3 live g_present_args and g_touch_args created");
        if (!g_present_args || !g_touch_args) return 1;

        MTL4RenderPassDescriptor *g_present_rp = [MTL4RenderPassDescriptor new];
        MTLRenderPassColorAttachmentDescriptor *g_present_ca0 = g_present_rp.colorAttachments[0];
        g_present_ca0.storeAction = MTLStoreActionStore;
        g_present_ca0.clearColor = MTLClearColorMake(0, 0, 0, 1);

        present_at_cache_t p_cache = {0}; p_cache.cache_on = 1;
        present_at_cache_t t_cache = {0}; t_cache.cache_on = 1;

        // Pre-allocate offscreen command allocators/buffers in NSArrays (safe for block capture under ARC)
        NSArray<id<MTLTexture>> *offSrcArr = @[offSrc[0], offSrc[1]];
        NSMutableArray<id<MTLTexture>> *offDstArr = [NSMutableArray arrayWithCapacity:OFF_FRAMES];
        NSMutableArray<id<MTLBuffer>> *offUvArr = [NSMutableArray arrayWithCapacity:OFF_FRAMES];
        NSMutableArray<id<MTL4CommandAllocator>> *offAllocArr = [NSMutableArray arrayWithCapacity:OFF_FRAMES];
        NSMutableArray<id<MTL4CommandBuffer>> *offCbArr = [NSMutableArray arrayWithCapacity:OFF_FRAMES];
        for (int i = 0; i < OFF_FRAMES; i++) {
            [offDstArr addObject:offDst[i]];
            [offUvArr addObject:offUv[i]];
            [offAllocArr addObject:[dev newCommandAllocator]];
            [offCbArr addObject:[dev newCommandBuffer]];
        }

        // Launch concurrent offscreen screenshot thread while main thread runs 120 live ProMotion frames
        dispatch_group_t grp = dispatch_group_create();
        dispatch_queue_t offQ = dispatch_queue_create("w36.offscreen.present", DISPATCH_QUEUE_CONCURRENT);
        _Atomic int off_gpu_fails_val = 0;
        _Atomic int off_px_bad_val = 0;
        _Atomic int *p_off_gpu_fails = &off_gpu_fails_val;
        _Atomic int *p_off_px_bad = &off_px_bad_val;

        dispatch_group_async(grp, offQ, ^{
            for (int f = 0; f < OFF_FRAMES; f++) {
                @autoreleasepool {
                    id<MTLTexture> src = offSrcArr[(NSUInteger)(f & 1)];
                    id<MTLTexture> dst = offDstArr[(NSUInteger)f];
                    id<MTLBuffer> uvb  = offUvArr[(NSUInteger)f];
                    id<MTL4CommandAllocator> oal = offAllocArr[(NSUInteger)f];
                    id<MTL4CommandBuffer> ocb    = offCbArr[(NSUInteger)f];
                    float *uv = (float *)uvb.contents;
                    uv[0] = 0.0f; uv[1] = 0.0f; uv[2] = 1.0f; uv[3] = 1.0f;
                    uv[4] = 0.0f; uv[5] = 0.0f; uv[6] = 0.0f; uv[7] = 0.0f;

                    MTL4RenderPassDescriptor *rp = [MTL4RenderPassDescriptor new];
                    MTLRenderPassColorAttachmentDescriptor *ca0 = rp.colorAttachments[0];
                    ca0.texture = dst;
                    ca0.loadAction = MTLLoadActionDontCare;
                    ca0.storeAction = MTLStoreActionStore;
                    ca0.clearColor = MTLClearColorMake(0, 0, 0, 1);

                    MTL4ArgumentTableDescriptor *opad = [MTL4ArgumentTableDescriptor new];
                    opad.maxTextureBindCount = 1;
                    opad.maxSamplerStateBindCount = 1;
                    opad.maxBufferBindCount = 1;
                    opad.initializeBindings = YES;
                    NSError *oe = nil;
                    id<MTL4ArgumentTable> pat = [dev newArgumentTableWithDescriptor:opad error:&oe];
                    if (!pat) { atomic_fetch_add(p_off_gpu_fails, 1); continue; }

                    [oal reset];
                    [ocb beginCommandBufferWithAllocator:oal];
                    id<MTL4RenderCommandEncoder> en = [ocb renderCommandEncoderWithDescriptor:rp];
                    [en setArgumentTable:pat atStages:MTLRenderStageFragment];
                    [pat setTexture:src.gpuResourceID atIndex:0];
                    [pat setSamplerState:samp.gpuResourceID atIndex:0];
                    [pat setAddress:uvb.gpuAddress atIndex:0];
                    [en setViewport:(MTLViewport){0, 0, PW, PH, 0, 1}];
                    [en setRenderPipelineState:ps_pres];
                    [en drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                    [en endEncoding];
                    if (!commit_and_wait(q4, ocb)) {
                        atomic_fetch_add(p_off_gpu_fails, 1);
                        continue;
                    }
                    uint8_t px[PW * PH * 4];
                    [dst getBytes:px bytesPerRow:PW * 4 fromRegion:MTLRegionMake2D(0, 0, PW, PH) mipmapLevel:0];
                    uint8_t wr = (f & 1) ? 190 : 210, wg = (f & 1) ? 90 : 50, wb = (f & 1) ? 20 : 30;
                    int bad = 0;
                    for (int i = 0; i < PW * PH; i++) {
                        if (abs((int)px[4 * i + 0] - (int)wr) > 1 ||
                            abs((int)px[4 * i + 1] - (int)wg) > 1 ||
                            abs((int)px[4 * i + 2] - (int)wb) > 1) bad++;
                    }
                    if (bad) atomic_fetch_add(p_off_px_bad, bad);
                }
            }
        });

        // Main thread: 120 simulated ProMotion live present frames
        int live_px_bad = 0;
        int live_gpu_fails = 0;
        for (int f = 0; f < LIVE_FRAMES; f++) {
            int slot = f % 3;
            int src_i = (f >= 60) ? 1 : 0;
            int full = (f % 10) != 0;   // every 10th frame is letterboxed (MTLLoadActionClear)
            id<MTLTexture> src = liveSrc[src_i];
            id<MTLTexture> dst = liveDst[slot];
            id<MTLBuffer> uvb  = liveUv[slot];
            float *uv = (float *)uvb.contents;
            uv[0] = 0.0f; uv[1] = 0.0f; uv[2] = 1.0f; uv[3] = 1.0f;
            uv[4] = 0.0f; uv[5] = 0.0f; uv[6] = 0.0f; uv[7] = 0.0f;
            // Touch quad at offset 96 bytes (24 floats, matching TOUCH_UV): top-left 8x8 px
            float *tq = uv + 24;
            tq[0] = 0.0f; tq[1] = 0.0f; tq[2] = 0.25f; tq[3] = 0.25f;
            tq[4] = 0.0f; tq[5] = 0.0f; tq[6] = 1.0f;  tq[7] = 1.0f;

            [alloc reset];
            [cb beginCommandBufferWithAllocator:alloc];
            g_present_ca0.texture = dst;
            g_present_ca0.loadAction = full ? MTLLoadActionDontCare : MTLLoadActionClear;
            id<MTL4RenderCommandEncoder> en = [cb renderCommandEncoderWithDescriptor:g_present_rp];
            g_present_ca0.texture = nil;
            [en setArgumentTable:g_present_args atStages:MTLRenderStageFragment];
            present_at_bind(&p_cache, g_present_args, src.gpuResourceID, samp.gpuResourceID, uvb.gpuAddress);
            MTLViewport vp = full ? (MTLViewport){0, 0, PW, PH, 0, 1} : (MTLViewport){0, 4, PW, PH - 8, 0, 1};
            [en setViewport:vp];
            [en setRenderPipelineState:ps_pres];
            [en drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];

            // Draw touch quad overlay using cached g_touch_args
            [en setViewport:(MTLViewport){0, 0, PW, PH, 0, 1}];
            [en setRenderPipelineState:ps_touch];
            [en setArgumentTable:g_touch_args atStages:MTLRenderStageVertex | MTLRenderStageFragment];
            present_at_bind(&t_cache, g_touch_args, touchTex.gpuResourceID, samp.gpuResourceID,
                            uvb.gpuAddress + 24 * sizeof(float));
            [en drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4 instanceCount:1];
            [en endEncoding];
            if (!commit_and_wait(q4, cb)) { live_gpu_fails++; continue; }

            // Verify pixels on sample frames (first, letterboxed, mid-switch, last)
            if (f == 0 || f == 10 || f == 60 || f == LIVE_FRAMES - 1) {
                uint8_t px[PW * PH * 4];
                [dst getBytes:px bytesPerRow:PW * 4 fromRegion:MTLRegionMake2D(0, 0, PW, PH) mipmapLevel:0];
                uint8_t wr = src_i ? 40 : 20, wg = src_i ? 160 : 120, wb = src_i ? 220 : 200;
                // Center pixel (16, 16) must hold liveSrc color (never offSrc!)
                const uint8_t *ctr = &px[(16 * PW + 16) * 4];
                if (abs((int)ctr[0] - (int)wr) > 1 || abs((int)ctr[1] - (int)wg) > 1 || abs((int)ctr[2] - (int)wb) > 1)
                    live_px_bad++;
                // Touch quad pixel (2, 2) must hold yellow (255, 255, 0)
                const uint8_t *tp = &px[(2 * PW + 2) * 4];
                if (tp[0] < 250 || tp[1] < 250 || tp[2] > 5) live_px_bad++;
                // Letterbox top-right border pixel (30, 1) must be cleared black (0, 0, 0) when !full
                if (!full) {
                    const uint8_t *bp = &px[(1 * PW + 30) * 4];
                    if (bp[0] != 0 || bp[1] != 0 || bp[2] != 0) live_px_bad++;
                }
            }
        }
        dispatch_group_wait(grp, DISPATCH_TIME_FOREVER);

        int off_gpu_fails = atomic_load(&off_gpu_fails_val);
        int off_px_bad = atomic_load(&off_px_bad_val);
        CHECK(live_gpu_fails == 0 && off_gpu_fails == 0,
              "Test 3 concurrent live (%d) + offscreen (%d) GPU commits succeeded (fails=%d/%d)",
              LIVE_FRAMES, OFF_FRAMES, live_gpu_fails, off_gpu_fails);
        CHECK(live_px_bad == 0 && off_px_bad == 0,
              "Test 3 concurrent live + offscreen 0 pixel diffs (live_bad=%d, off_bad=%d)",
              live_px_bad, off_px_bad);
        CHECK(p_cache.skips > 200 && t_cache.skips > 200,
              "Test 3 g_present_args (sets=%llu skips=%llu) and g_touch_args (sets=%llu skips=%llu) cached",
              (unsigned long long)p_cache.sets, (unsigned long long)p_cache.skips,
              (unsigned long long)t_cache.sets, (unsigned long long)t_cache.skips);

        // Encoding timing comparison: 1200 frames uncached fresh RP + writes vs cached reusable RP + argtable
        enum { BENCH_N = 1200 };
        double ns_scale = mach_ns_scale();
        double uncached_us = 0.0, cached_us = 0.0;
        for (int mode = 0; mode < 2; mode++) {
            present_at_cache_t bc = {0};
            bc.cache_on = mode;
            uint64_t t0 = mach_absolute_time();
            for (int f = 0; f < BENCH_N; f++) {
                @autoreleasepool {
                    [alloc reset];
                    [cb beginCommandBufferWithAllocator:alloc];
                    MTL4RenderPassDescriptor *rp;
                    if (mode == 0) {
                        rp = [MTL4RenderPassDescriptor new];
                        rp.colorAttachments[0].texture = liveDst[0];
                        rp.colorAttachments[0].loadAction = MTLLoadActionDontCare;
                        rp.colorAttachments[0].storeAction = MTLStoreActionStore;
                        rp.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1);
                    } else {
                        g_present_ca0.texture = liveDst[0];
                        g_present_ca0.loadAction = MTLLoadActionDontCare;
                        rp = g_present_rp;
                    }
                    id<MTL4RenderCommandEncoder> en = [cb renderCommandEncoderWithDescriptor:rp];
                    if (mode == 1) g_present_ca0.texture = nil;
                    [en setArgumentTable:g_present_args atStages:MTLRenderStageFragment];
                    present_at_bind(&bc, g_present_args, liveSrc[0].gpuResourceID, samp.gpuResourceID, liveUv[0].gpuAddress);
                    [en setViewport:(MTLViewport){0, 0, PW, PH, 0, 1}];
                    [en setRenderPipelineState:ps_pres];
                    [en drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                    [en endEncoding];
                    [cb endCommandBuffer];
                }
            }
            uint64_t dt = mach_absolute_time() - t0;
            double per_frame_us = ((double)dt * ns_scale) / 1000.0 / (double)BENCH_N;
            if (mode == 0) uncached_us = per_frame_us;
            else cached_us = per_frame_us;
        }
        printf("Test 3 present encode (%d frames): uncached=%.2f us/frame, cached=%.2f us/frame (%.2fx)\n",
               BENCH_N, uncached_us, cached_us, cached_us > 0.0 ? uncached_us / cached_us : 0.0);

        printf("t_w36_argtable_present_cache: %d checks, %d failed\n", g_checks, g_fails);
        return g_fails != 0;
    }
}
