// Wave 45 Track W45-2: A20 Pro E-Core dm-encode Compute/Copy IMP Table,
// Zero-Mutex RO_NOTE (WFET + os_sync_wait_on_address) & Fused Block Hand-Off.
// Build & run (macOS 26+/27+, MTL_DEBUG_LAYER=1):
//   clang -O2 -g -Wall -Wextra -Wno-unused-function -I../../../host -fobjc-arc \
//     -o t_w45_rec_encode_diet t_w45_rec_encode_diet.m \
//     -framework Metal -framework Foundation -framework QuartzCore -lpthread
// TSan:
//   clang -O1 -g -fsanitize=thread -Wall -Wextra -Wno-unused-function -I../../../host -fobjc-arc \
//     -o t_w45_rec_encode_diet_tsan t_w45_rec_encode_diet.m \
//     -framework Metal -framework Foundation -framework QuartzCore -lpthread
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#include <mach/mach_time.h>
#include <objc/runtime.h>
#include <os/os_sync_wait_on_address.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#include "dm_line.h"
#include "dm_spin.h"

static _Atomic int g_checks = 0, g_fails = 0;
#define CHECK(cond, ...) do { \
    atomic_fetch_add_explicit(&g_checks, 1, memory_order_relaxed); \
    if (!(cond)) { \
        atomic_fetch_add_explicit(&g_fails, 1, memory_order_relaxed); \
        fprintf(stderr, "FAIL (line %d): ", __LINE__); \
        fprintf(stderr, __VA_ARGS__); \
        fputc('\n', stderr); \
    } \
} while (0)

static inline uint64_t now_ns(void) {
    return clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
}

// =============================================================================
// Part 1: Mirror of nvn_rec.h Compute/Copy IMP table + Render RO_BAR_ENCODER
// =============================================================================
static struct {
    Class cls; int ok;
    SEL s_end, s_barQ, s_barA, s_barE;
    void (*end)(id, SEL);
    void (*barQ)(id, SEL, MTLStages, MTLStages, MTL4VisibilityOptions);
    void (*barA)(id, SEL, MTLStages, MTLStages, MTL4VisibilityOptions);
    void (*barE)(id, SEL, MTLStages, MTLStages, MTL4VisibilityOptions);
} g_rx_re_imp;
static int g_rx_is_render;

static inline void rx_re_imp_ensure(id e) {
    if (!e) return;
    Class c = object_getClass(e);
    if (__builtin_expect(c == g_rx_re_imp.cls, 1)) return;
    g_rx_re_imp.cls = c;
    g_rx_re_imp.s_end = @selector(endEncoding);
    g_rx_re_imp.s_barQ = @selector(barrierAfterQueueStages:beforeStages:visibilityOptions:);
    g_rx_re_imp.s_barA = @selector(barrierAfterStages:beforeQueueStages:visibilityOptions:);
    g_rx_re_imp.s_barE = @selector(barrierAfterEncoderStages:beforeEncoderStages:visibilityOptions:);
    #define RX_RIMP(f, sel) (g_rx_re_imp.f = [c instancesRespondToSelector:g_rx_re_imp.sel] ? (__typeof__(g_rx_re_imp.f))class_getMethodImplementation(c, g_rx_re_imp.sel) : NULL)
    int ok = RX_RIMP(end, s_end) && RX_RIMP(barQ, s_barQ) && RX_RIMP(barA, s_barA);
    RX_RIMP(barE, s_barE);
    #undef RX_RIMP
    g_rx_re_imp.ok = ok;
}

static struct {
    Class cls; int ok;
    SEL s_end, s_barQ, s_barA, s_barE, s_tbl, s_pso, s_disp, s_dispInd;
    SEL s_copyBB, s_copyBT, s_copyBTOpt, s_copyTB, s_copyTBOpt, s_copyTT, s_fill;
    void (*end)(id, SEL);
    void (*barQ)(id, SEL, MTLStages, MTLStages, MTL4VisibilityOptions);
    void (*barA)(id, SEL, MTLStages, MTLStages, MTL4VisibilityOptions);
    void (*barE)(id, SEL, MTLStages, MTLStages, MTL4VisibilityOptions);
    void (*tbl)(id, SEL, id);
    void (*pso)(id, SEL, id);
    void (*disp)(id, SEL, MTLSize, MTLSize);
    void (*dispInd)(id, SEL, MTLGPUAddress, MTLSize);
    void (*copyBB)(id, SEL, id, NSUInteger, id, NSUInteger, NSUInteger);
    void (*copyBT)(id, SEL, id, NSUInteger, NSUInteger, NSUInteger, MTLSize, id, NSUInteger, NSUInteger, MTLOrigin);
    void (*copyBTOpt)(id, SEL, id, NSUInteger, NSUInteger, NSUInteger, MTLSize, id, NSUInteger, NSUInteger, MTLOrigin, MTLBlitOption);
    void (*copyTB)(id, SEL, id, NSUInteger, NSUInteger, MTLOrigin, MTLSize, id, NSUInteger, NSUInteger, NSUInteger);
    void (*copyTBOpt)(id, SEL, id, NSUInteger, NSUInteger, MTLOrigin, MTLSize, id, NSUInteger, NSUInteger, NSUInteger, MTLBlitOption);
    void (*copyTT)(id, SEL, id, NSUInteger, NSUInteger, MTLOrigin, MTLSize, id, NSUInteger, NSUInteger, MTLOrigin);
    void (*fill)(id, SEL, id, NSRange, uint8_t);
} g_rx_ce_imp;
static int g_rx_is_compute;

static inline void rx_ce_imp_ensure(id e) {
    if (!e) return;
    Class c = object_getClass(e);
    if (__builtin_expect(c == g_rx_ce_imp.cls, 1)) return;
    g_rx_ce_imp.cls = c;
    g_rx_ce_imp.s_end = @selector(endEncoding);
    g_rx_ce_imp.s_barQ = @selector(barrierAfterQueueStages:beforeStages:visibilityOptions:);
    g_rx_ce_imp.s_barA = @selector(barrierAfterStages:beforeQueueStages:visibilityOptions:);
    g_rx_ce_imp.s_barE = @selector(barrierAfterEncoderStages:beforeEncoderStages:visibilityOptions:);
    g_rx_ce_imp.s_tbl = @selector(setArgumentTable:);
    g_rx_ce_imp.s_pso = @selector(setComputePipelineState:);
    g_rx_ce_imp.s_disp = @selector(dispatchThreadgroups:threadsPerThreadgroup:);
    g_rx_ce_imp.s_dispInd = @selector(dispatchThreadgroupsWithIndirectBuffer:threadsPerThreadgroup:);
    g_rx_ce_imp.s_copyBB = @selector(copyFromBuffer:sourceOffset:toBuffer:destinationOffset:size:);
    g_rx_ce_imp.s_copyBT = @selector(copyFromBuffer:sourceOffset:sourceBytesPerRow:sourceBytesPerImage:sourceSize:toTexture:destinationSlice:destinationLevel:destinationOrigin:);
    g_rx_ce_imp.s_copyBTOpt = @selector(copyFromBuffer:sourceOffset:sourceBytesPerRow:sourceBytesPerImage:sourceSize:toTexture:destinationSlice:destinationLevel:destinationOrigin:options:);
    g_rx_ce_imp.s_copyTB = @selector(copyFromTexture:sourceSlice:sourceLevel:sourceOrigin:sourceSize:toBuffer:destinationOffset:destinationBytesPerRow:destinationBytesPerImage:);
    g_rx_ce_imp.s_copyTBOpt = @selector(copyFromTexture:sourceSlice:sourceLevel:sourceOrigin:sourceSize:toBuffer:destinationOffset:destinationBytesPerRow:destinationBytesPerImage:options:);
    g_rx_ce_imp.s_copyTT = @selector(copyFromTexture:sourceSlice:sourceLevel:sourceOrigin:sourceSize:toTexture:destinationSlice:destinationLevel:destinationOrigin:);
    g_rx_ce_imp.s_fill = @selector(fillBuffer:range:value:);
    #define RX_CIMP(f, sel) (g_rx_ce_imp.f = [c instancesRespondToSelector:g_rx_ce_imp.sel] ? (__typeof__(g_rx_ce_imp.f))class_getMethodImplementation(c, g_rx_ce_imp.sel) : NULL)
    int ok = RX_CIMP(end, s_end) && RX_CIMP(barQ, s_barQ) && RX_CIMP(barA, s_barA) && RX_CIMP(barE, s_barE)
        && RX_CIMP(tbl, s_tbl) && RX_CIMP(pso, s_pso) && RX_CIMP(disp, s_disp) && RX_CIMP(dispInd, s_dispInd)
        && RX_CIMP(copyBB, s_copyBB) && RX_CIMP(copyBT, s_copyBT) && RX_CIMP(copyBTOpt, s_copyBTOpt)
        && RX_CIMP(copyTB, s_copyTB) && RX_CIMP(copyTBOpt, s_copyTBOpt) && RX_CIMP(copyTT, s_copyTT)
        && RX_CIMP(fill, s_fill);
    #undef RX_CIMP
    g_rx_ce_imp.ok = ok;
}

#define RX_RE_OK(e) (__builtin_expect((e) != nil && g_rx_re_imp.ok && g_rx_is_render && object_getClass(e) == g_rx_re_imp.cls, 1))
#define RX_CE_OK(e) (__builtin_expect((e) != nil && g_rx_ce_imp.ok && g_rx_is_compute && object_getClass(e) == g_rx_ce_imp.cls, 1))

enum {
    RO_END = 1, RO_BAR_QUEUE, RO_BAR_AFTER_STAGES, RO_BAR_ENCODER,
    RO_C_TABLE, RO_C_PSO, RO_C_DISPATCH, RO_C_DISPATCH_IND,
    RO_C_COPY_BB, RO_C_COPY_BT, RO_C_COPY_BT_OPT,
    RO_C_COPY_TB, RO_C_COPY_TB_OPT, RO_C_COPY_TT, RO_C_FILL,
};
typedef struct { uint32_t op, nobj; uint64_t a[15]; } rec_t;

static id g_rx_enc = nil;
static uint64_t g_imp_hits = 0, g_objc_hits = 0;

static inline id rec_id(uint64_t v) { return (__bridge id)(void *)(uintptr_t)v; }
static inline uint64_t rec_ptr(id o) { return (uint64_t)(uintptr_t)(__bridge void *)o; }

static void rec_exec_ce(const rec_t *r) {
    const uint64_t *a = r->a;
    id e = g_rx_enc;
    switch (r->op) {
    case RO_END:
        if (RX_RE_OK(e)) { g_imp_hits++; g_rx_re_imp.end(e, g_rx_re_imp.s_end); }
        else if (RX_CE_OK(e)) { g_imp_hits++; g_rx_ce_imp.end(e, g_rx_ce_imp.s_end); }
        else { g_objc_hits++; [(id<MTL4CommandEncoder>)e endEncoding]; }
        g_rx_enc = nil; g_rx_is_render = 0; g_rx_is_compute = 0;
        break;
    case RO_BAR_QUEUE:
        if (RX_RE_OK(e)) { g_imp_hits++; g_rx_re_imp.barQ(e, g_rx_re_imp.s_barQ, a[0], a[1], a[2]); }
        else if (RX_CE_OK(e)) { g_imp_hits++; g_rx_ce_imp.barQ(e, g_rx_ce_imp.s_barQ, a[0], a[1], a[2]); }
        else { g_objc_hits++; [(id<MTL4CommandEncoder>)e barrierAfterQueueStages:a[0] beforeStages:a[1] visibilityOptions:a[2]]; }
        break;
    case RO_BAR_AFTER_STAGES:
        if (RX_RE_OK(e)) { g_imp_hits++; g_rx_re_imp.barA(e, g_rx_re_imp.s_barA, a[0], a[1], a[2]); }
        else if (RX_CE_OK(e)) { g_imp_hits++; g_rx_ce_imp.barA(e, g_rx_ce_imp.s_barA, a[0], a[1], a[2]); }
        else { g_objc_hits++; [(id<MTL4CommandEncoder>)e barrierAfterStages:a[0] beforeQueueStages:a[1] visibilityOptions:a[2]]; }
        break;
    case RO_BAR_ENCODER:
        if (__builtin_expect(e != nil && !g_rx_is_compute && g_rx_re_imp.barE && object_getClass(e) == g_rx_re_imp.cls, 1)) {
            g_imp_hits++; g_rx_re_imp.barE(e, g_rx_re_imp.s_barE, a[0], a[1], a[2]);
        } else if (RX_CE_OK(e)) {
            g_imp_hits++; g_rx_ce_imp.barE(e, g_rx_ce_imp.s_barE, a[0], a[1], a[2]);
        } else {
            g_objc_hits++; [(id<MTL4CommandEncoder>)e barrierAfterEncoderStages:a[0] beforeEncoderStages:a[1] visibilityOptions:a[2]];
        }
        break;
    case RO_C_TABLE:
        if (RX_CE_OK(e)) { g_imp_hits++; g_rx_ce_imp.tbl(e, g_rx_ce_imp.s_tbl, rec_id(a[0])); }
        else { g_objc_hits++; [(id<MTL4ComputeCommandEncoder>)e setArgumentTable:rec_id(a[0])]; }
        break;
    case RO_C_PSO:
        if (RX_CE_OK(e)) { g_imp_hits++; g_rx_ce_imp.pso(e, g_rx_ce_imp.s_pso, rec_id(a[0])); }
        else { g_objc_hits++; [(id<MTL4ComputeCommandEncoder>)e setComputePipelineState:rec_id(a[0])]; }
        break;
    case RO_C_DISPATCH:
        if (RX_CE_OK(e)) { g_imp_hits++; g_rx_ce_imp.disp(e, g_rx_ce_imp.s_disp, MTLSizeMake(a[0], a[1], a[2]), MTLSizeMake(a[3], a[4], a[5])); }
        else { g_objc_hits++; [(id<MTL4ComputeCommandEncoder>)e dispatchThreadgroups:MTLSizeMake(a[0], a[1], a[2]) threadsPerThreadgroup:MTLSizeMake(a[3], a[4], a[5])]; }
        break;
    case RO_C_DISPATCH_IND:
        if (RX_CE_OK(e)) { g_imp_hits++; g_rx_ce_imp.dispInd(e, g_rx_ce_imp.s_dispInd, a[0], MTLSizeMake(a[1], a[2], a[3])); }
        else { g_objc_hits++; [(id<MTL4ComputeCommandEncoder>)e dispatchThreadgroupsWithIndirectBuffer:a[0] threadsPerThreadgroup:MTLSizeMake(a[1], a[2], a[3])]; }
        break;
    case RO_C_COPY_BB:
        if (RX_CE_OK(e)) { g_imp_hits++; g_rx_ce_imp.copyBB(e, g_rx_ce_imp.s_copyBB, rec_id(a[0]), a[2], rec_id(a[1]), a[3], a[4]); }
        else { g_objc_hits++; [(id<MTL4ComputeCommandEncoder>)e copyFromBuffer:rec_id(a[0]) sourceOffset:a[2] toBuffer:rec_id(a[1]) destinationOffset:a[3] size:a[4]]; }
        break;
    case RO_C_COPY_BT:
        if (RX_CE_OK(e)) { g_imp_hits++; g_rx_ce_imp.copyBT(e, g_rx_ce_imp.s_copyBT, rec_id(a[0]), a[2], a[3], a[4], MTLSizeMake(a[5], a[6], a[7]), rec_id(a[1]), a[8], a[9], MTLOriginMake(a[10], a[11], a[12])); }
        else { g_objc_hits++; [(id<MTL4ComputeCommandEncoder>)e copyFromBuffer:rec_id(a[0]) sourceOffset:a[2] sourceBytesPerRow:a[3] sourceBytesPerImage:a[4] sourceSize:MTLSizeMake(a[5], a[6], a[7]) toTexture:rec_id(a[1]) destinationSlice:a[8] destinationLevel:a[9] destinationOrigin:MTLOriginMake(a[10], a[11], a[12])]; }
        break;
    case RO_C_COPY_BT_OPT:
        if (RX_CE_OK(e)) { g_imp_hits++; g_rx_ce_imp.copyBTOpt(e, g_rx_ce_imp.s_copyBTOpt, rec_id(a[0]), a[2], a[3], a[4], MTLSizeMake(a[5], a[6], a[7]), rec_id(a[1]), a[8], a[9], MTLOriginMake(a[10], a[11], a[12]), (MTLBlitOption)a[13]); }
        else { g_objc_hits++; [(id<MTL4ComputeCommandEncoder>)e copyFromBuffer:rec_id(a[0]) sourceOffset:a[2] sourceBytesPerRow:a[3] sourceBytesPerImage:a[4] sourceSize:MTLSizeMake(a[5], a[6], a[7]) toTexture:rec_id(a[1]) destinationSlice:a[8] destinationLevel:a[9] destinationOrigin:MTLOriginMake(a[10], a[11], a[12]) options:(MTLBlitOption)a[13]]; }
        break;
    case RO_C_COPY_TB:
        if (RX_CE_OK(e)) { g_imp_hits++; g_rx_ce_imp.copyTB(e, g_rx_ce_imp.s_copyTB, rec_id(a[0]), a[2], a[3], MTLOriginMake(a[4], a[5], a[6]), MTLSizeMake(a[7], a[8], a[9]), rec_id(a[1]), a[10], a[11], a[12]); }
        else { g_objc_hits++; [(id<MTL4ComputeCommandEncoder>)e copyFromTexture:rec_id(a[0]) sourceSlice:a[2] sourceLevel:a[3] sourceOrigin:MTLOriginMake(a[4], a[5], a[6]) sourceSize:MTLSizeMake(a[7], a[8], a[9]) toBuffer:rec_id(a[1]) destinationOffset:a[10] destinationBytesPerRow:a[11] destinationBytesPerImage:a[12]]; }
        break;
    case RO_C_COPY_TB_OPT:
        if (RX_CE_OK(e)) { g_imp_hits++; g_rx_ce_imp.copyTBOpt(e, g_rx_ce_imp.s_copyTBOpt, rec_id(a[0]), a[2], a[3], MTLOriginMake(a[4], a[5], a[6]), MTLSizeMake(a[7], a[8], a[9]), rec_id(a[1]), a[10], a[11], a[12], (MTLBlitOption)a[13]); }
        else { g_objc_hits++; [(id<MTL4ComputeCommandEncoder>)e copyFromTexture:rec_id(a[0]) sourceSlice:a[2] sourceLevel:a[3] sourceOrigin:MTLOriginMake(a[4], a[5], a[6]) sourceSize:MTLSizeMake(a[7], a[8], a[9]) toBuffer:rec_id(a[1]) destinationOffset:a[10] destinationBytesPerRow:a[11] destinationBytesPerImage:a[12] options:(MTLBlitOption)a[13]]; }
        break;
    case RO_C_COPY_TT:
        if (RX_CE_OK(e)) { g_imp_hits++; g_rx_ce_imp.copyTT(e, g_rx_ce_imp.s_copyTT, rec_id(a[0]), a[2], a[3], MTLOriginMake(a[4], a[5], a[6]), MTLSizeMake(a[7], a[8], a[9]), rec_id(a[1]), a[10], a[11], MTLOriginMake(a[12], a[13], a[14])); }
        else { g_objc_hits++; [(id<MTL4ComputeCommandEncoder>)e copyFromTexture:rec_id(a[0]) sourceSlice:a[2] sourceLevel:a[3] sourceOrigin:MTLOriginMake(a[4], a[5], a[6]) sourceSize:MTLSizeMake(a[7], a[8], a[9]) toTexture:rec_id(a[1]) destinationSlice:a[10] destinationLevel:a[11] destinationOrigin:MTLOriginMake(a[12], a[13], a[14])]; }
        break;
    case RO_C_FILL:
        if (RX_CE_OK(e)) { g_imp_hits++; g_rx_ce_imp.fill(e, g_rx_ce_imp.s_fill, rec_id(a[0]), NSMakeRange(a[1], a[2]), (uint8_t)a[3]); }
        else { g_objc_hits++; [(id<MTL4ComputeCommandEncoder>)e fillBuffer:rec_id(a[0]) range:NSMakeRange(a[1], a[2]) value:(uint8_t)a[3]]; }
        break;
    default:
        abort();
    }
}

// Partial mock compute encoder (intentionally omits some selectors so rx_ce_imp_ensure sets ok=0)
@interface W45MockEnc : NSObject {
@public
    int calls_barE, calls_fill, calls_end;
}
@end
@implementation W45MockEnc
- (void)barrierAfterEncoderStages:(MTLStages)a beforeEncoderStages:(MTLStages)b visibilityOptions:(MTL4VisibilityOptions)v { (void)a; (void)b; (void)v; calls_barE++; }
- (void)fillBuffer:(id<MTLBuffer>)b range:(NSRange)r value:(uint8_t)v { (void)b; (void)r; (void)v; calls_fill++; }
- (void)endEncoding { calls_end++; }
@end

static void test_gpu_ce_imp_and_fallbacks(void) {
    id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
    CHECK(dev != nil, "Metal device available");
    if (!dev) return;

    NSError *err = nil;
    id<MTL4CommandQueue> q4 = [dev newMTL4CommandQueue];
    CHECK(q4 != nil, "MTL4CommandQueue created");
    if (!q4) return;

    id<MTL4CommandAllocator> alloc = [dev newCommandAllocator];
    id<MTL4CommandBuffer> cb = [dev newCommandBuffer];
    id<MTLSharedEvent> ev = [dev newSharedEvent];

    // Compile two tiny compute kernels for RO_C_DISPATCH and RO_C_DISPATCH_IND
    NSString *msl =
        @"#include <metal_stdlib>\n"
         "using namespace metal;\n"
         "kernel void w45_add(device const uint *in [[buffer(0)]], device uint *out [[buffer(1)]], uint tid [[thread_position_in_grid]]) {\n"
         "    if (tid < 64) out[tid] = in[tid] + 0x1000u;\n"
         "}\n"
         "kernel void w45_xor(device const uint *in [[buffer(0)]], device uint *out [[buffer(1)]], uint tid [[thread_position_in_grid]]) {\n"
         "    if (tid < 64) out[tid] = in[tid] ^ 0xA5A55A5Au;\n"
         "}\n";
    id<MTLLibrary> lib = [dev newLibraryWithSource:msl options:nil error:&err];
    CHECK(lib != nil && !err, "MSL library compiled: %s", err ? err.localizedDescription.UTF8String : "ok");
    id<MTLFunction> fnAdd = [lib newFunctionWithName:@"w45_add"];
    id<MTLFunction> fnXor = [lib newFunctionWithName:@"w45_xor"];
    id<MTLComputePipelineState> psoAdd = [dev newComputePipelineStateWithFunction:fnAdd error:&err];
    CHECK(psoAdd != nil && !err, "psoAdd created");
    id<MTLComputePipelineState> psoXor = [dev newComputePipelineStateWithFunction:fnXor error:&err];
    CHECK(psoXor != nil && !err, "psoXor created");

    MTL4ArgumentTableDescriptor *atd = [MTL4ArgumentTableDescriptor new];
    atd.maxBufferBindCount = 4;
    id<MTL4ArgumentTable> argTab = [dev newArgumentTableWithDescriptor:atd error:&err];
    CHECK(argTab != nil && !err, "MTL4ArgumentTable created");

    // Allocate buffers & textures
    id<MTLBuffer> bufA = [dev newBufferWithLength:1024 options:MTLResourceStorageModeShared];
    id<MTLBuffer> bufB = [dev newBufferWithLength:1024 options:MTLResourceStorageModeShared];
    id<MTLBuffer> srcTexBuf = [dev newBufferWithLength:256 options:MTLResourceStorageModeShared];
    id<MTLBuffer> dstTexBuf = [dev newBufferWithLength:256 options:MTLResourceStorageModeShared];
    id<MTLBuffer> stSrcBuf = [dev newBufferWithLength:64 options:MTLResourceStorageModeShared];
    id<MTLBuffer> stDstBuf = [dev newBufferWithLength:64 options:MTLResourceStorageModeShared];
    id<MTLBuffer> compIn = [dev newBufferWithLength:256 options:MTLResourceStorageModeShared];
    id<MTLBuffer> compMid = [dev newBufferWithLength:256 options:MTLResourceStorageModeShared];
    id<MTLBuffer> compOut = [dev newBufferWithLength:256 options:MTLResourceStorageModeShared];
    id<MTLBuffer> indBuf = [dev newBufferWithLength:16 options:MTLResourceStorageModeShared];

    memset(bufA.contents, 0, 1024);
    memset(bufB.contents, 0, 1024);
    memset(dstTexBuf.contents, 0, 256);
    memset(stDstBuf.contents, 0, 64);
    memset(compMid.contents, 0, 256);
    memset(compOut.contents, 0, 256);
    uint8_t *sp = (uint8_t *)srcTexBuf.contents;
    for (int i = 0; i < 256; i++) sp[i] = (uint8_t)((i * 37 + 11) & 0xff);
    uint8_t *st = (uint8_t *)stSrcBuf.contents;
    for (int i = 0; i < 64; i++) st[i] = (uint8_t)((i * 13 + 7) & 0xff);
    uint32_t *ci = (uint32_t *)compIn.contents;
    for (uint32_t i = 0; i < 64; i++) ci[i] = 0x20000u + i * 17u;
    MTLDispatchThreadgroupsIndirectArguments *ia = (MTLDispatchThreadgroupsIndirectArguments *)indBuf.contents;
    ia->threadgroupsPerGrid[0] = 2;
    ia->threadgroupsPerGrid[1] = 1;
    ia->threadgroupsPerGrid[2] = 1;

    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:8 height:8 mipmapped:NO];
    td.storageMode = MTLStorageModePrivate;
    td.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
    id<MTLTexture> texA = [dev newTextureWithDescriptor:td];
    id<MTLTexture> texB = [dev newTextureWithDescriptor:td];

    MTLTextureDescriptor *dsd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float_Stencil8 width:8 height:8 mipmapped:NO];
    dsd.storageMode = MTLStorageModePrivate;
    dsd.usage = MTLTextureUsageShaderRead;
    id<MTLTexture> dsTex = [dev newTextureWithDescriptor:dsd];

    // Residency set for MTL_DEBUG_LAYER=1 cleanliness
    MTLResidencySetDescriptor *rsd = [MTLResidencySetDescriptor new];
    rsd.initialCapacity = 16;
    id<MTLResidencySet> rset = [dev newResidencySetWithDescriptor:rsd error:&err];
    CHECK(rset != nil && !err, "MTLResidencySet created");
    [rset addAllocation:bufA]; [rset addAllocation:bufB];
    [rset addAllocation:srcTexBuf]; [rset addAllocation:dstTexBuf];
    [rset addAllocation:stSrcBuf]; [rset addAllocation:stDstBuf];
    [rset addAllocation:compIn]; [rset addAllocation:compMid]; [rset addAllocation:compOut];
    [rset addAllocation:indBuf];
    [rset addAllocation:texA]; [rset addAllocation:texB]; [rset addAllocation:dsTex];
    [rset commit];
    [q4 addResidencySet:rset];

    // Phase 1: Execute all 15 compute/copy/fill/barrier opcodes via g_rx_ce_imp
    [cb beginCommandBufferWithAllocator:alloc];
    id<MTL4ComputeCommandEncoder> ce = [cb computeCommandEncoder];
    g_rx_enc = ce; g_rx_is_render = 0; g_rx_is_compute = 1;
    rx_ce_imp_ensure(ce);
    CHECK(g_rx_ce_imp.ok == 1 && g_rx_ce_imp.cls == object_getClass(ce), "g_rx_ce_imp populated all 15 IMPs on live MTL4ComputeCommandEncoder");

    g_imp_hits = 0; g_objc_hits = 0;
    rec_t r;

    // 1. RO_BAR_QUEUE
    memset(&r, 0, sizeof r); r.op = RO_BAR_QUEUE; r.a[0] = MTLStageAll; r.a[1] = MTLStageBlit | MTLStageDispatch; r.a[2] = MTL4VisibilityOptionDevice;
    rec_exec_ce(&r);

    // 2. RO_C_FILL: bufA[0..1024) = 0x5A
    memset(&r, 0, sizeof r); r.op = RO_C_FILL; r.a[0] = rec_ptr(bufA); r.a[1] = 0; r.a[2] = 1024; r.a[3] = 0x5A;
    rec_exec_ce(&r);

    // 3. RO_BAR_ENCODER
    memset(&r, 0, sizeof r); r.op = RO_BAR_ENCODER; r.a[0] = MTLStageBlit; r.a[1] = MTLStageBlit; r.a[2] = MTL4VisibilityOptionDevice;
    rec_exec_ce(&r);

    // 4. RO_C_COPY_BB: bufA[128..640) -> bufB[256..768)
    memset(&r, 0, sizeof r); r.op = RO_C_COPY_BB; r.a[0] = rec_ptr(bufA); r.a[1] = rec_ptr(bufB); r.a[2] = 128; r.a[3] = 256; r.a[4] = 512;
    rec_exec_ce(&r);

    // 5. RO_C_COPY_BT: srcTexBuf -> texA
    memset(&r, 0, sizeof r); r.op = RO_C_COPY_BT;
    r.a[0] = rec_ptr(srcTexBuf); r.a[1] = rec_ptr(texA); r.a[2] = 0; r.a[3] = 32; r.a[4] = 256;
    r.a[5] = 8; r.a[6] = 8; r.a[7] = 1; r.a[8] = 0; r.a[9] = 0; r.a[10] = 0; r.a[11] = 0; r.a[12] = 0;
    rec_exec_ce(&r);

    // 6. RO_BAR_ENCODER + RO_C_COPY_TT: texA -> texB
    memset(&r, 0, sizeof r); r.op = RO_BAR_ENCODER; r.a[0] = MTLStageBlit; r.a[1] = MTLStageBlit; r.a[2] = MTL4VisibilityOptionDevice;
    rec_exec_ce(&r);
    memset(&r, 0, sizeof r); r.op = RO_C_COPY_TT;
    r.a[0] = rec_ptr(texA); r.a[1] = rec_ptr(texB); r.a[2] = 0; r.a[3] = 0; r.a[4] = 0; r.a[5] = 0; r.a[6] = 0;
    r.a[7] = 8; r.a[8] = 8; r.a[9] = 1; r.a[10] = 0; r.a[11] = 0; r.a[12] = 0; r.a[13] = 0; r.a[14] = 0;
    rec_exec_ce(&r);

    // 7. RO_BAR_ENCODER + RO_C_COPY_TB: texB -> dstTexBuf
    memset(&r, 0, sizeof r); r.op = RO_BAR_ENCODER; r.a[0] = MTLStageBlit; r.a[1] = MTLStageBlit; r.a[2] = MTL4VisibilityOptionDevice;
    rec_exec_ce(&r);
    memset(&r, 0, sizeof r); r.op = RO_C_COPY_TB;
    r.a[0] = rec_ptr(texB); r.a[1] = rec_ptr(dstTexBuf); r.a[2] = 0; r.a[3] = 0; r.a[4] = 0; r.a[5] = 0; r.a[6] = 0;
    r.a[7] = 8; r.a[8] = 8; r.a[9] = 1; r.a[10] = 0; r.a[11] = 32; r.a[12] = 256;
    rec_exec_ce(&r);

    // 8. RO_C_COPY_BT_OPT: stSrcBuf -> dsTex (stencil plane)
    memset(&r, 0, sizeof r); r.op = RO_C_COPY_BT_OPT;
    r.a[0] = rec_ptr(stSrcBuf); r.a[1] = rec_ptr(dsTex); r.a[2] = 0; r.a[3] = 8; r.a[4] = 64;
    r.a[5] = 8; r.a[6] = 8; r.a[7] = 1; r.a[8] = 0; r.a[9] = 0; r.a[10] = 0; r.a[11] = 0; r.a[12] = 0;
    r.a[13] = MTLBlitOptionStencilFromDepthStencil;
    rec_exec_ce(&r);

    // 9. RO_BAR_ENCODER + RO_C_COPY_TB_OPT: dsTex (stencil plane) -> stDstBuf
    memset(&r, 0, sizeof r); r.op = RO_BAR_ENCODER; r.a[0] = MTLStageBlit; r.a[1] = MTLStageBlit; r.a[2] = MTL4VisibilityOptionDevice;
    rec_exec_ce(&r);
    memset(&r, 0, sizeof r); r.op = RO_C_COPY_TB_OPT;
    r.a[0] = rec_ptr(dsTex); r.a[1] = rec_ptr(stDstBuf); r.a[2] = 0; r.a[3] = 0; r.a[4] = 0; r.a[5] = 0; r.a[6] = 0;
    r.a[7] = 8; r.a[8] = 8; r.a[9] = 1; r.a[10] = 0; r.a[11] = 8; r.a[12] = 64;
    r.a[13] = MTLBlitOptionStencilFromDepthStencil;
    rec_exec_ce(&r);

    // 10. RO_C_TABLE + RO_C_PSO + RO_C_DISPATCH: compIn -> compMid
    [argTab setAddress:compIn.gpuAddress atIndex:0];
    [argTab setAddress:compMid.gpuAddress atIndex:1];
    memset(&r, 0, sizeof r); r.op = RO_C_TABLE; r.a[0] = rec_ptr(argTab); rec_exec_ce(&r);
    memset(&r, 0, sizeof r); r.op = RO_C_PSO; r.a[0] = rec_ptr(psoAdd); rec_exec_ce(&r);
    memset(&r, 0, sizeof r); r.op = RO_C_DISPATCH; r.a[0] = 2; r.a[1] = 1; r.a[2] = 1; r.a[3] = 32; r.a[4] = 1; r.a[5] = 1;
    rec_exec_ce(&r);

    // 11. RO_BAR_AFTER_STAGES + RO_END (finish first compute pass so argTab can be updated for indirect pass)
    memset(&r, 0, sizeof r); r.op = RO_BAR_AFTER_STAGES; r.a[0] = MTLStageDispatch | MTLStageBlit; r.a[1] = MTLStageDispatch | MTLStageFragment; r.a[2] = MTL4VisibilityOptionDevice;
    rec_exec_ce(&r);
    memset(&r, 0, sizeof r); r.op = RO_END;
    rec_exec_ce(&r);
    CHECK(g_imp_hits == 17 && g_objc_hits == 0, "all 17 compute/copy/barrier/end records hit direct IMP (imp=%llu objc=%llu)",
          (unsigned long long)g_imp_hits, (unsigned long long)g_objc_hits);

    // Second compute pass: RO_C_DISPATCH_IND (compMid -> compOut)
    id<MTL4ArgumentTable> argTab2 = [dev newArgumentTableWithDescriptor:atd error:&err];
    [argTab2 setAddress:compMid.gpuAddress atIndex:0];
    [argTab2 setAddress:compOut.gpuAddress atIndex:1];
    id<MTL4ComputeCommandEncoder> ce2 = [cb computeCommandEncoder];
    g_rx_enc = ce2; g_rx_is_render = 0; g_rx_is_compute = 1;
    rx_ce_imp_ensure(ce2);
    g_imp_hits = 0; g_objc_hits = 0;
    memset(&r, 0, sizeof r); r.op = RO_BAR_QUEUE; r.a[0] = MTLStageDispatch; r.a[1] = MTLStageDispatch; r.a[2] = MTL4VisibilityOptionDevice; rec_exec_ce(&r);
    memset(&r, 0, sizeof r); r.op = RO_C_TABLE; r.a[0] = rec_ptr(argTab2); rec_exec_ce(&r);
    memset(&r, 0, sizeof r); r.op = RO_C_PSO; r.a[0] = rec_ptr(psoXor); rec_exec_ce(&r);
    memset(&r, 0, sizeof r); r.op = RO_C_DISPATCH_IND; r.a[0] = indBuf.gpuAddress; r.a[1] = 32; r.a[2] = 1; r.a[3] = 1; rec_exec_ce(&r);
    memset(&r, 0, sizeof r); r.op = RO_END; rec_exec_ce(&r);
    CHECK(g_imp_hits == 5 && g_objc_hits == 0, "indirect dispatch pass hit direct IMP (imp=%llu objc=%llu)",
          (unsigned long long)g_imp_hits, (unsigned long long)g_objc_hits);

    // Render pass: verify RO_BAR_ENCODER via g_rx_re_imp.barE
    MTL4RenderPassDescriptor *rpd = [MTL4RenderPassDescriptor new];
    rpd.colorAttachments[0].texture = texA;
    rpd.colorAttachments[0].loadAction = MTLLoadActionLoad;
    rpd.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTL4RenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:rpd];
    g_rx_enc = re; g_rx_is_render = 1; g_rx_is_compute = 0;
    rx_re_imp_ensure(re);
    CHECK(g_rx_re_imp.ok == 1 && g_rx_re_imp.barE != NULL, "g_rx_re_imp populated barE on live MTL4RenderCommandEncoder");
    g_imp_hits = 0; g_objc_hits = 0;
    memset(&r, 0, sizeof r); r.op = RO_BAR_ENCODER; r.a[0] = MTLStageVertex; r.a[1] = MTLStageFragment; r.a[2] = MTL4VisibilityOptionDevice; rec_exec_ce(&r);
    memset(&r, 0, sizeof r); r.op = RO_END; rec_exec_ce(&r);
    CHECK(g_imp_hits == 2 && g_objc_hits == 0, "render RO_BAR_ENCODER + RO_END hit g_rx_re_imp (imp=%llu objc=%llu)",
          (unsigned long long)g_imp_hits, (unsigned long long)g_objc_hits);

    [cb endCommandBuffer];
    id<MTL4CommandBuffer> cbs[1] = { cb };
    [q4 commit:cbs count:1];
    [q4 signalEvent:ev value:1];
    CHECK([ev waitUntilSignaledValue:1 timeoutMS:5000], "Metal 4 GPU commit completed");

    // Bit-exact verification of all GPU outputs
    const uint8_t *ba = (const uint8_t *)bufA.contents;
    const uint8_t *bb = (const uint8_t *)bufB.contents;
    int badA = 0, badB = 0;
    for (int i = 0; i < 1024; i++) if (ba[i] != 0x5A) badA++;
    for (int i = 0; i < 1024; i++) {
        uint8_t want = (i >= 256 && i < 768) ? 0x5A : 0x00;
        if (bb[i] != want) badB++;
    }
    CHECK(badA == 0, "RO_C_FILL bit-exact (%d mismatches)", badA);
    CHECK(badB == 0, "RO_C_COPY_BB bit-exact (%d mismatches)", badB);
    CHECK(memcmp(srcTexBuf.contents, dstTexBuf.contents, 256) == 0, "RO_C_COPY_BT -> RO_C_COPY_TT -> RO_C_COPY_TB bit-exact");
    CHECK(memcmp(stSrcBuf.contents, stDstBuf.contents, 64) == 0, "RO_C_COPY_BT_OPT -> RO_C_COPY_TB_OPT stencil bit-exact");

    const uint32_t *cm = (const uint32_t *)compMid.contents;
    const uint32_t *co = (const uint32_t *)compOut.contents;
    int badAdd = 0, badXor = 0;
    for (uint32_t i = 0; i < 64; i++) {
        uint32_t expMid = (0x20000u + i * 17u) + 0x1000u;
        if (cm[i] != expMid) badAdd++;
        if (co[i] != (expMid ^ 0xA5A55A5Au)) badXor++;
    }
    CHECK(badAdd == 0, "RO_C_DISPATCH bit-exact (%d mismatches)", badAdd);
    CHECK(badXor == 0, "RO_C_DISPATCH_IND bit-exact (%d mismatches)", badXor);

    // Phase 2: e == nil and mock-class fallback safety
    g_rx_enc = nil; g_rx_is_compute = 1; g_rx_is_render = 0;
    g_imp_hits = 0; g_objc_hits = 0;
    uint32_t ops[15] = {
        RO_BAR_QUEUE, RO_BAR_AFTER_STAGES, RO_BAR_ENCODER, RO_C_TABLE, RO_C_PSO,
        RO_C_DISPATCH, RO_C_DISPATCH_IND, RO_C_COPY_BB, RO_C_COPY_BT, RO_C_COPY_BT_OPT,
        RO_C_COPY_TB, RO_C_COPY_TB_OPT, RO_C_COPY_TT, RO_C_FILL, RO_END
    };
    for (int i = 0; i < 15; i++) {
        memset(&r, 0, sizeof r); r.op = ops[i];
        rec_exec_ce(&r);
    }
    CHECK(g_imp_hits == 0 && g_objc_hits == 15, "e == nil fell back cleanly on all 15 opcodes (imp=%llu objc=%llu)",
          (unsigned long long)g_imp_hits, (unsigned long long)g_objc_hits);

    // Mock class substituted directly while g_rx_ce_imp holds Metal class: class guard must fall back!
    W45MockEnc *mock = [W45MockEnc new];
    g_rx_enc = mock; g_rx_is_compute = 1; g_rx_is_render = 0;
    g_imp_hits = 0; g_objc_hits = 0;
    memset(&r, 0, sizeof r); r.op = RO_BAR_ENCODER; rec_exec_ce(&r);
    memset(&r, 0, sizeof r); r.op = RO_C_FILL; rec_exec_ce(&r);
    memset(&r, 0, sizeof r); r.op = RO_END; rec_exec_ce(&r);
    CHECK(g_imp_hits == 0 && g_objc_hits == 3 && mock->calls_barE == 1 && mock->calls_fill == 1 && mock->calls_end == 1,
          "class-mismatch fallback worked for compute mock (imp=%llu objc=%llu calls=%d/%d/%d)",
          (unsigned long long)g_imp_hits, (unsigned long long)g_objc_hits, mock->calls_barE, mock->calls_fill, mock->calls_end);

    // Mock class substituted directly while g_rx_re_imp holds Metal class (RO_BAR_ENCODER render path)
    g_rx_enc = mock; g_rx_is_compute = 0; g_rx_is_render = 1;
    g_imp_hits = 0; g_objc_hits = 0;
    memset(&r, 0, sizeof r); r.op = RO_BAR_ENCODER; rec_exec_ce(&r);
    memset(&r, 0, sizeof r); r.op = RO_END; rec_exec_ce(&r);
    CHECK(g_imp_hits == 0 && g_objc_hits == 2 && mock->calls_barE == 2 && mock->calls_end == 2,
          "class-mismatch fallback worked for render RO_BAR_ENCODER mock");

    // Partial mock passed into rx_ce_imp_ensure must set g_rx_ce_imp.ok = 0
    rx_ce_imp_ensure(mock);
    CHECK(g_rx_ce_imp.ok == 0, "partial mock sets g_rx_ce_imp.ok = 0");
    // Reset cached class so later benchmark re-populates real Metal class
    g_rx_ce_imp.cls = Nil; g_rx_ce_imp.ok = 0;

    // Microbenchmark: Compute IMP dispatch vs ObjC objc_msgSend on live Metal 4 encoder
    enum { BENCH_N = 100000 };
    [alloc reset];
    [cb beginCommandBufferWithAllocator:alloc];
    id<MTL4ComputeCommandEncoder> bce = [cb computeCommandEncoder];
    rx_ce_imp_ensure(bce);
    CHECK(g_rx_ce_imp.ok == 1, "bench ce IMP ready");
    // Warmup
    for (int i = 0; i < 1000; i++) {
        g_rx_ce_imp.barE(bce, g_rx_ce_imp.s_barE, MTLStageBlit, MTLStageBlit, MTL4VisibilityOptionNone);
        [bce barrierAfterEncoderStages:MTLStageBlit beforeEncoderStages:MTLStageBlit visibilityOptions:MTL4VisibilityOptionNone];
    }
    uint64_t t0 = now_ns();
    for (int i = 0; i < BENCH_N; i++) {
        [bce barrierAfterEncoderStages:MTLStageBlit beforeEncoderStages:MTLStageBlit visibilityOptions:MTL4VisibilityOptionNone];
        [bce copyFromBuffer:bufA sourceOffset:0 toBuffer:bufB destinationOffset:0 size:64];
    }
    uint64_t dt_objc = now_ns() - t0;
    t0 = now_ns();
    for (int i = 0; i < BENCH_N; i++) {
        g_rx_ce_imp.barE(bce, g_rx_ce_imp.s_barE, MTLStageBlit, MTLStageBlit, MTL4VisibilityOptionNone);
        g_rx_ce_imp.copyBB(bce, g_rx_ce_imp.s_copyBB, bufA, 0, bufB, 0, 64);
    }
    uint64_t dt_imp = now_ns() - t0;
    [bce endEncoding];
    [cb endCommandBuffer];
    printf("[bench ce-imp] %d x (barE+copyBB): objc_msgSend %.2f ns/call vs direct IMP %.2f ns/call (%.2fx)\n",
           BENCH_N, (double)dt_objc / (2.0 * BENCH_N), (double)dt_imp / (2.0 * BENCH_N),
           dt_imp ? (double)dt_objc / (double)dt_imp : 0.0);

    [q4 removeResidencySet:rset];
}

// =============================================================================
// Part 2: Zero-Mutex RO_NOTE + rec_note_wait_at / rec_note_wait_until Stress
// =============================================================================
enum { REC_NOTE_SPIN = 4096, REC_NOTE_SPIN_NS = 4000, REC_NOTE_SLICE_NS = 50000000ull };
DM_LINE(_Atomic uint32_t, g_t_note_waiting);
#define g_t_note_waiting (g_t_note_waiting_line_.g_t_note_waiting)
static _Atomic int g_t_drain_abort;

static inline void t_note_publish(_Atomic uint64_t *p, uint64_t v) {
    uint64_t cur = atomic_load_explicit(p, memory_order_relaxed);
    if (v > cur) {
        while (v > cur && !atomic_compare_exchange_weak_explicit(p, &cur, v, memory_order_seq_cst, memory_order_relaxed)) {}
    } else {
        atomic_thread_fence(memory_order_seq_cst);
    }
    if (__builtin_expect(atomic_load_explicit(&g_t_note_waiting, memory_order_seq_cst) != 0, 0))
        os_sync_wake_by_address_all((void *)p, sizeof(uint64_t), OS_SYNC_WAKE_BY_ADDRESS_NONE);
}

static inline void t_drain_trip(_Atomic uint64_t *p) {
    atomic_store_explicit(&g_t_drain_abort, 1, memory_order_seq_cst);
    atomic_thread_fence(memory_order_seq_cst);
    if (atomic_load_explicit(&g_t_note_waiting, memory_order_seq_cst) != 0)
        os_sync_wake_by_address_all((void *)p, sizeof(uint64_t), OS_SYNC_WAKE_BY_ADDRESS_NONE);
}

static void t_note_wait(_Atomic uint64_t *p, uint64_t v) {
    if (atomic_load_explicit(p, memory_order_acquire) >= v) return;
    if (dm_spin_ge64(p, v, REC_NOTE_SPIN_NS, REC_NOTE_SPIN)) {
        (void)atomic_load_explicit(p, memory_order_acquire);
        return;
    }
    atomic_fetch_add_explicit(&g_t_note_waiting, 1, memory_order_seq_cst);
    for (;;) {
        uint64_t cur = atomic_load_explicit(p, memory_order_seq_cst);
        if (cur >= v || atomic_load_explicit(&g_t_drain_abort, memory_order_acquire)) break;
        os_sync_wait_on_address_with_timeout((void *)p, cur, sizeof(uint64_t), OS_SYNC_WAIT_ON_ADDRESS_NONE, OS_CLOCK_MACH_ABSOLUTE_TIME, REC_NOTE_SLICE_NS);
        cur = atomic_load_explicit(p, memory_order_acquire);
        if (cur >= v || atomic_load_explicit(&g_t_drain_abort, memory_order_acquire)) break;
    }
    atomic_fetch_sub_explicit(&g_t_note_waiting, 1, memory_order_relaxed);
}

static int t_note_wait_until(_Atomic uint64_t *p, uint64_t v, double deadline) {
    if (!v || atomic_load_explicit(p, memory_order_acquire) >= v) return 1;
    double rem = deadline - CACurrentMediaTime();
    if (rem > 0) {
        uint64_t spin_ns = rem * 1e9 < (double)REC_NOTE_SPIN_NS ? (uint64_t)(rem * 1e9) : (uint64_t)REC_NOTE_SPIN_NS;
        if (!dm_spin_ge64(p, v, spin_ns, REC_NOTE_SPIN)) {
            atomic_fetch_add_explicit(&g_t_note_waiting, 1, memory_order_seq_cst);
            for (;;) {
                uint64_t cur = atomic_load_explicit(p, memory_order_seq_cst);
                if (cur >= v || atomic_load_explicit(&g_t_drain_abort, memory_order_acquire)) break;
                rem = deadline - CACurrentMediaTime();
                if (rem <= 0) break;
                if (rem > 0.01) rem = 0.01;
                uint64_t step_ns = (uint64_t)(rem * 1e9);
                if (step_ns < 1000) step_ns = 1000;
                os_sync_wait_on_address_with_timeout((void *)p, cur, sizeof(uint64_t), OS_SYNC_WAIT_ON_ADDRESS_NONE, OS_CLOCK_MACH_ABSOLUTE_TIME, step_ns);
            }
            atomic_fetch_sub_explicit(&g_t_note_waiting, 1, memory_order_relaxed);
        }
    }
    return atomic_load_explicit(p, memory_order_acquire) >= v;
}

enum { NOTE_STEPS = 4000, NOTE_WAITERS = 4 };
DM_LINE(_Atomic uint64_t, g_stress_note);
#define g_stress_note (g_stress_note_line_.g_stress_note)
static uint64_t g_stress_payload[NOTE_STEPS + 1];

static void *note_waiter_fn(void *arg) {
    int id = (int)(intptr_t)arg;
    for (uint64_t s = 1; s <= NOTE_STEPS; s++) {
        if ((s & 3u) != (uint64_t)id && (s % 17u) != 0) continue;
        t_note_wait(&g_stress_note, s);
        uint64_t got = g_stress_payload[s];
        uint64_t want = s * 0x9e3779b97f4a7c15ull ^ 0x55aa55aaull;
        if (got != want) {
            CHECK(0, "waiter %d saw corrupted payload at step %llu", id, (unsigned long long)s);
            return NULL;
        }
    }
    return NULL;
}

static void *abort_waiter_fn(void *arg) {
    _Atomic uint64_t *p = (_Atomic uint64_t *)arg;
    t_note_wait(p, 999999);
    return NULL;
}

static void test_zero_mutex_note_stress_and_bench(void) {
    atomic_store(&g_t_drain_abort, 0);
    atomic_store(&g_stress_note, 0);
    atomic_store(&g_t_note_waiting, 0);
    memset(g_stress_payload, 0, sizeof g_stress_payload);

    // 1. Multi-waiter happens-before + lost-wakeup stress (mix of fast, WFET spin, and sleep waits)
    pthread_t th[NOTE_WAITERS];
    for (int i = 0; i < NOTE_WAITERS; i++)
        CHECK(pthread_create(&th[i], NULL, note_waiter_fn, (void *)(intptr_t)i) == 0, "spawn note waiter %d", i);

    for (uint64_t s = 1; s <= NOTE_STEPS; s++) {
        g_stress_payload[s] = s * 0x9e3779b97f4a7c15ull ^ 0x55aa55aaull;
        t_note_publish(&g_stress_note, s);
        // Periodic micro-pauses force waiters through both WFET spin and kernel sleep paths
        if ((s & 63u) == 0) {
            uint64_t dl = now_ns() + 12000;
            while (now_ns() < dl) {}
        } else if ((s & 15u) == 0) {
            uint64_t dl = now_ns() + 1500;
            while (now_ns() < dl) {}
        }
    }
    for (int i = 0; i < NOTE_WAITERS; i++) pthread_join(th[i], NULL);
    CHECK(atomic_load(&g_stress_note) == NOTE_STEPS, "all %d notes published", NOTE_STEPS);
    CHECK(atomic_load(&g_t_note_waiting) == 0, "g_note_waiting returned to 0");

    // 2. drain_trip abort wakeup while waiter is sleeping
    DM_LINE(_Atomic uint64_t, abort_note);
    atomic_store(&abort_note_line_.abort_note, 0);
    pthread_t ath;
    CHECK(pthread_create(&ath, NULL, abort_waiter_fn, &abort_note_line_.abort_note) == 0, "spawn abort waiter");
    // Wait until waiter enters kernel sleep (g_t_note_waiting == 1)
    for (int i = 0; i < 2000 && atomic_load(&g_t_note_waiting) == 0; i++) usleep(50);
    CHECK(atomic_load(&g_t_note_waiting) == 1, "abort waiter entered kernel wait");
    uint64_t a0 = now_ns();
    t_drain_trip(&abort_note_line_.abort_note);
    pthread_join(ath, NULL);
    uint64_t adt = now_ns() - a0;
    CHECK(adt < 15000000ull, "drain_trip woke sleeping waiter promptly (%.2f ms)", adt / 1e6);
    CHECK(atomic_load(&g_t_note_waiting) == 0, "g_note_waiting == 0 after abort wakeup");
    atomic_store(&g_t_drain_abort, 0);

    // 3. rec_note_wait_until deadline timeout and before-deadline wakeup
    _Atomic uint64_t dl_note = 10;
    CHECK(t_note_wait_until(&dl_note, 10, CACurrentMediaTime() + 0.01) == 1, "already satisfied note_wait_until returns 1");
    double c0 = CACurrentMediaTime();
    CHECK(t_note_wait_until(&dl_note, 11, c0 + 0.012) == 0, "unsatisfied note_wait_until times out");
    double cdt = (CACurrentMediaTime() - c0) * 1e3;
    CHECK(cdt >= 8.0 && cdt < 50.0, "note_wait_until elapsed %.2f ms", cdt);

    // 4. RO_NOTE microbenchmark: Baseline mutex+cond_broadcast vs W45-2 lock-free Dekker
    enum { NOTE_BENCH_N = 500000 };
    pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER;
    pthread_cond_t cv = PTHREAD_COND_INITIALIZER;
    _Atomic uint64_t b_note = 0, n_note = 0;
    uint64_t t0 = now_ns();
    for (uint64_t i = 1; i <= NOTE_BENCH_N; i++) {
        pthread_mutex_lock(&mu);
        if (i > atomic_load(&b_note)) atomic_store(&b_note, i);
        pthread_cond_broadcast(&cv);
        pthread_mutex_unlock(&mu);
    }
    uint64_t dt_base = now_ns() - t0;
    t0 = now_ns();
    for (uint64_t i = 1; i <= NOTE_BENCH_N; i++) {
        t_note_publish(&n_note, i);
    }
    uint64_t dt_w45 = now_ns() - t0;
    CHECK(atomic_load(&b_note) == NOTE_BENCH_N && atomic_load(&n_note) == NOTE_BENCH_N, "RO_NOTE bench counts match");
    printf("[bench ro-note] %d notes: baseline mutex+bcast %.2f ns/op vs W45-2 lock-free %.2f ns/op (%.2fx)\n",
           NOTE_BENCH_N, (double)dt_base / NOTE_BENCH_N, (double)dt_w45 / NOTE_BENCH_N,
           dt_w45 ? (double)dt_base / (double)dt_w45 : 0.0);
}

// =============================================================================
// Part 3: Fused Block Hand-Off, Conditional g_rb_idle & 2 us WFET Burst Poll
// =============================================================================
enum { HB_BLK_N = 1024, HB_REC_ALIGN = 128, HB_POLL = 2000, HB_POLL_NS = 2000 };
typedef struct hb_blk {
    struct hb_blk *next;
    int n;
    _Alignas(HB_REC_ALIGN) rec_t r[HB_BLK_N];
} hb_blk;

static hb_blk *hb_blk_new(void) {
    void *p = NULL;
    if (posix_memalign(&p, HB_REC_ALIGN, sizeof(hb_blk))) abort();
    ((hb_blk *)p)->next = NULL;
    ((hb_blk *)p)->n = 0;
    return (hb_blk *)p;
}

typedef struct {
    int mode; // 0 = baseline, 1 = W45-2
    pthread_mutex_t mu;
    pthread_cond_t work, idle;
    hb_blk *cur, *head, *tail, *free_list;
    int busy, sleeping, stop;
    _Atomic int drain;
    _Atomic uint64_t has_work;
    _Atomic uint64_t wakes, mu_locks_submit, idle_bcasts, poll_hits, exec_recs;
    uint64_t checksum;
} hb_ctx;

static void hb_init(hb_ctx *c, int mode) {
    memset(c, 0, sizeof *c);
    c->mode = mode;
    pthread_mutex_init(&c->mu, NULL);
    pthread_cond_init(&c->work, NULL);
    pthread_cond_init(&c->idle, NULL);
}

static void hb_destroy(hb_ctx *c) {
    hb_blk *b = c->free_list;
    while (b) { hb_blk *nx = b->next; free(b); b = nx; }
    if (c->cur) free(c->cur);
    pthread_cond_destroy(&c->idle);
    pthread_cond_destroy(&c->work);
    pthread_mutex_destroy(&c->mu);
}

static void *hb_worker(void *arg) {
    hb_ctx *c = (hb_ctx *)arg;
    hb_blk *b = NULL;
    for (;;) {
        if (!b) {
            pthread_mutex_lock(&c->mu);
            int polled = 0;
            while (!c->head && !c->stop) {
                if (c->mode == 1 && !polled && !atomic_load_explicit(&c->drain, memory_order_relaxed)) {
                    polled = 1;
                    atomic_store_explicit(&c->has_work, 0, memory_order_relaxed);
                    pthread_mutex_unlock(&c->mu);
                    uint64_t got = dm_spin_ne64(&c->has_work, 0, HB_POLL_NS, HB_POLL);
                    if (got) atomic_fetch_add_explicit(&c->poll_hits, 1, memory_order_relaxed);
                    pthread_mutex_lock(&c->mu);
                    continue;
                }
                c->sleeping = 1;
                pthread_cond_wait(&c->work, &c->mu);
                c->sleeping = 0;
                atomic_fetch_add_explicit(&c->wakes, 1, memory_order_relaxed);
            }
            if (!c->head && c->stop) { pthread_mutex_unlock(&c->mu); break; }
            b = c->head; c->head = b->next; if (!c->head) c->tail = NULL; c->busy = 1;
            pthread_mutex_unlock(&c->mu);
        }
        uint64_t sum = 0;
        for (int i = 0; i < b->n; i++) sum += b->r[i].op + b->r[i].a[0];
        c->checksum += sum;
        atomic_fetch_add_explicit(&c->exec_recs, (uint64_t)b->n, memory_order_relaxed);
        pthread_mutex_lock(&c->mu);
        b->n = 0; b->next = c->free_list; c->free_list = b;
        if (c->mode == 1 && c->head) {
            b = c->head; c->head = b->next; if (!c->head) c->tail = NULL;
        } else {
            b = NULL;
            c->busy = 0;
            if (!c->head) {
                if (c->mode == 0 || atomic_load_explicit(&c->drain, memory_order_relaxed) > 0) {
                    atomic_fetch_add_explicit(&c->idle_bcasts, 1, memory_order_relaxed);
                    pthread_cond_broadcast(&c->idle);
                }
            }
        }
        pthread_mutex_unlock(&c->mu);
    }
    return NULL;
}

static void hb_publish(hb_ctx *c) {
    if (!c->cur || !c->cur->n) return;
    pthread_mutex_lock(&c->mu);
    atomic_fetch_add_explicit(&c->mu_locks_submit, 1, memory_order_relaxed);
    c->cur->next = NULL;
    if (c->tail) c->tail->next = c->cur; else c->head = c->cur;
    c->tail = c->cur; c->cur = NULL;
    if (c->mode == 1) atomic_store_explicit(&c->has_work, 1, memory_order_release);
    if (c->sleeping) pthread_cond_signal(&c->work);
    pthread_mutex_unlock(&c->mu);
}

static inline rec_t *hb_put(hb_ctx *c, uint32_t op) {
    if (__builtin_expect(c->cur && c->cur->n < HB_BLK_N, 1)) {
        rec_t *r = &c->cur->r[c->cur->n++]; r->op = op; return r;
    }
    if (c->mode == 0) {
        if (c->cur && c->cur->n >= HB_BLK_N) hb_publish(c);
        if (!c->cur) {
            pthread_mutex_lock(&c->mu);
            atomic_fetch_add_explicit(&c->mu_locks_submit, 1, memory_order_relaxed);
            c->cur = c->free_list; if (c->cur) c->free_list = c->cur->next;
            pthread_mutex_unlock(&c->mu);
            if (!c->cur) c->cur = hb_blk_new();
            c->cur->n = 0;
        }
    } else {
        hb_blk *pub = (c->cur && c->cur->n >= HB_BLK_N) ? c->cur : NULL;
        pthread_mutex_lock(&c->mu);
        atomic_fetch_add_explicit(&c->mu_locks_submit, 1, memory_order_relaxed);
        if (pub) {
            pub->next = NULL;
            if (c->tail) c->tail->next = pub; else c->head = pub;
            c->tail = pub;
            atomic_store_explicit(&c->has_work, 1, memory_order_release);
            if (c->sleeping) pthread_cond_signal(&c->work);
        }
        c->cur = c->free_list; if (c->cur) c->free_list = c->cur->next;
        pthread_mutex_unlock(&c->mu);
        if (!c->cur) c->cur = hb_blk_new();
        c->cur->n = 0;
    }
    rec_t *r = &c->cur->r[c->cur->n++]; r->op = op; return r;
}

static void hb_drain(hb_ctx *c) {
    hb_publish(c);
    pthread_mutex_lock(&c->mu);
    atomic_fetch_add_explicit(&c->drain, 1, memory_order_relaxed);
    if (c->mode == 1) atomic_store_explicit(&c->has_work, 1, memory_order_release);
    if (c->sleeping) pthread_cond_signal(&c->work);
    while (c->head || c->busy) pthread_cond_wait(&c->idle, &c->mu);
    atomic_fetch_sub_explicit(&c->drain, 1, memory_order_relaxed);
    pthread_mutex_unlock(&c->mu);
}

static void hb_stop(hb_ctx *c) {
    hb_drain(c);
    pthread_mutex_lock(&c->mu);
    c->stop = 1;
    atomic_store_explicit(&c->has_work, 1, memory_order_release);
    pthread_cond_signal(&c->work);
    pthread_mutex_unlock(&c->mu);
}

static void run_handoff_bench(int mode, int frames, int recs_per_frame, uint64_t pace_blk_ns,
                              double *out_mrecs_s, double *out_locks_blk, uint64_t *out_bcasts, uint64_t *out_wakes, uint64_t *out_hits) {
    hb_ctx c;
    hb_init(&c, mode);
    pthread_t th;
    CHECK(pthread_create(&th, NULL, hb_worker, &c) == 0, "spawn handoff worker mode=%d", mode);

    // Warmup 2 blocks so free_list is primed
    for (int i = 0; i < HB_BLK_N * 2; i++) hb_put(&c, 1)->a[0] = (uint64_t)i;
    hb_drain(&c);
    atomic_store(&c.wakes, 0);
    atomic_store(&c.mu_locks_submit, 0);
    atomic_store(&c.idle_bcasts, 0);
    atomic_store(&c.poll_hits, 0);
    atomic_store(&c.exec_recs, 0);
    c.checksum = 0;

    uint64_t expect_sum = 0;
    uint64_t total_recs = (uint64_t)frames * (uint64_t)recs_per_frame;
    uint64_t t0 = now_ns();
    for (int f = 0; f < frames; f++) {
        for (int i = 0; i < recs_per_frame; i++) {
            uint64_t v = (uint64_t)(f * recs_per_frame + i);
            rec_t *r = hb_put(&c, 7);
            r->a[0] = v;
            expect_sum += 7 + v;
            if (pace_blk_ns && ((i + 1) % HB_BLK_N == 0)) {
                uint64_t dl = now_ns() + pace_blk_ns;
                while (now_ns() < dl) {}
            }
        }
        hb_drain(&c);
    }
    uint64_t dt = now_ns() - t0;
    hb_stop(&c);
    pthread_join(th, NULL);

    CHECK(atomic_load(&c.exec_recs) == total_recs, "mode=%d executed all %llu recs", mode, (unsigned long long)total_recs);
    CHECK(c.checksum == expect_sum, "mode=%d checksum exact", mode);

    double blocks = (double)total_recs / (double)HB_BLK_N;
    *out_mrecs_s = dt ? ((double)total_recs / ((double)dt / 1e9)) / 1e6 : 0.0;
    *out_locks_blk = blocks ? (double)atomic_load(&c.mu_locks_submit) / blocks : 0.0;
    *out_bcasts = atomic_load(&c.idle_bcasts);
    *out_wakes = atomic_load(&c.wakes);
    *out_hits = atomic_load(&c.poll_hits);
    hb_destroy(&c);
}

static void test_handoff_stress_and_bench(void) {
    // 1. Burst (unpaced): 40 frames x 20480 recs (20 full blocks/frame)
    double base_mr, w45_mr, base_lb, w45_lb;
    uint64_t base_bc, w45_bc, base_wk, w45_wk, base_ph, w45_ph;
    run_handoff_bench(0, 40, 20480, 0, &base_mr, &base_lb, &base_bc, &base_wk, &base_ph);
    run_handoff_bench(1, 40, 20480, 0, &w45_mr, &w45_lb, &w45_bc, &w45_wk, &w45_ph);
    printf("[bench handoff burst] baseline %.1f Mrec/s (locks/blk=%.2f, idle_bcast=%llu, wakes=%llu) vs W45-2 %.1f Mrec/s (locks/blk=%.2f, idle_bcast=%llu, wakes=%llu, poll_hits=%llu)\n",
           base_mr, base_lb, (unsigned long long)base_bc, (unsigned long long)base_wk,
           w45_mr, w45_lb, (unsigned long long)w45_bc, (unsigned long long)w45_wk, (unsigned long long)w45_ph);
    CHECK(w45_lb <= 1.15 && base_lb >= 1.90, "fused rec_put_slow cut submit locks/blk from %.2f to %.2f", base_lb, w45_lb);
    CHECK(w45_bc < base_bc, "conditional g_rb_idle cut broadcasts (%llu -> %llu)", (unsigned long long)base_bc, (unsigned long long)w45_bc);

    // 2. Paced (900 ns inter-block gap, inside 2 us WFET poll window): 25 frames x 20480 recs
    run_handoff_bench(0, 25, 20480, 900, &base_mr, &base_lb, &base_bc, &base_wk, &base_ph);
    run_handoff_bench(1, 25, 20480, 900, &w45_mr, &w45_lb, &w45_bc, &w45_wk, &w45_ph);
    printf("[bench handoff paced-900ns] baseline %.1f Mrec/s (locks/blk=%.2f, idle_bcast=%llu, wakes=%llu) vs W45-2 %.1f Mrec/s (locks/blk=%.2f, idle_bcast=%llu, wakes=%llu, poll_hits=%llu)\n",
           base_mr, base_lb, (unsigned long long)base_bc, (unsigned long long)base_wk,
           w45_mr, w45_lb, (unsigned long long)w45_bc, (unsigned long long)w45_wk, (unsigned long long)w45_ph);
    CHECK(w45_bc <= 25, "conditional g_rb_idle broadcasts bounded by frame drains (%llu <= 25)", (unsigned long long)w45_bc);
    CHECK(w45_wk < base_wk || w45_ph > 0, "2 us WFET burst poll absorbed inter-block gaps (wakes %llu->%llu, poll_hits=%llu)",
          (unsigned long long)base_wk, (unsigned long long)w45_wk, (unsigned long long)w45_ph);
}

int main(void) { @autoreleasepool {
    printf("t_w45_rec_encode_diet: dm_spin_wfet=%d\n", dm_spin_wfet());
    test_gpu_ce_imp_and_fallbacks();
    test_zero_mutex_note_stress_and_bench();
    test_handoff_stress_and_bench();
    int c = atomic_load(&g_checks), f = atomic_load(&g_fails);
    printf("t_w45_rec_encode_diet: %d checks, %d failed\n", c, f);
    return f != 0;
} }
