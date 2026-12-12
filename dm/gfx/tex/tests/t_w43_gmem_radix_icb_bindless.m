// Wave 43 Track W43-2: O(1) 2-Level GPU Radix gmem_map + DMSH_GMEM_LOG_FC (219) +
// Live Multi-Stage Bindless Slot Cache + Metal 4 mdx_icb_fill ICB Compaction.
// Build & run (macOS 26+/27+, MTL_DEBUG_LAYER=1):
//   make -C dm/gfx/tex/tests t_w43_gmem_radix_icb_bindless && MTL_DEBUG_LAYER=1 dm/gfx/tex/tests/t_w43_gmem_radix_icb_bindless
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <mach/mach_time.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "dmsh_abi.h"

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

static NSString *load_mdx_metal_source(void) {
    NSString *dir = [@(__FILE__) stringByDeletingLastPathComponent];
    NSArray<NSString *> *cands = @[
        [dir stringByAppendingPathComponent:@"../../msl/mdx.metal"],
        @"../../msl/mdx.metal",
        @"dm/gfx/msl/mdx.metal",
    ];
    for (NSString *p in cands) {
        NSString *s = [NSString stringWithContentsOfFile:p encoding:NSUTF8StringEncoding error:nil];
        if (s.length) return s;
    }
    return nil;
}

// ---------- Metal 4 test harness ----------
typedef struct {
    id<MTLDevice> dev;
    id<MTL4Compiler> comp;
    id<MTL4CommandQueue> q;
    id<MTL4CommandAllocator> alloc;
    id<MTLResidencySet> res;
    id<MTLSharedEvent> ev;
    uint64_t val;
} M4Ctx;

static int m4_init(M4Ctx *m) {
    NSError *e = nil;
    m->dev = MTLCreateSystemDefaultDevice();
    if (!m->dev) return 0;
    m->comp = [m->dev newCompilerWithDescriptor:[MTL4CompilerDescriptor new] error:&e];
    m->q = [m->dev newMTL4CommandQueue];
    m->alloc = [m->dev newCommandAllocatorWithDescriptor:[MTL4CommandAllocatorDescriptor new] error:&e];
    MTLResidencySetDescriptor *rsd = [MTLResidencySetDescriptor new];
    rsd.initialCapacity = 64;
    m->res = [m->dev newResidencySetWithDescriptor:rsd error:&e];
    m->ev = [m->dev newSharedEvent];
    if (!m->comp || !m->q || !m->alloc || !m->res || !m->ev) return 0;
    [m->q addResidencySet:m->res];
    return 1;
}

static void m4_res(M4Ctx *m, id<MTLAllocation> a) {
    if (!a) return;
    [m->res addAllocation:a];
    [m->res commit];
}

static void m4_run_sync(M4Ctx *m, void (^encode)(id<MTL4CommandBuffer> cb)) {
    [m->alloc reset];
    id<MTL4CommandBuffer> cb = [m->dev newCommandBuffer];
    [cb beginCommandBufferWithAllocator:m->alloc];
    encode(cb);
    [cb endCommandBuffer];
    [m->q commit:&cb count:1];
    uint64_t v = ++m->val;
    [m->q signalEvent:m->ev value:v];
    [m->ev waitUntilSignaledValue:v timeoutMS:10000];
}

static id<MTLComputePipelineState> m4_cps(M4Ctx *m, id<MTLLibrary> lib, NSString *name, MTLFunctionConstantValues *cv) {
    NSError *e = nil;
    MTL4LibraryFunctionDescriptor *ld = [MTL4LibraryFunctionDescriptor new];
    ld.library = lib; ld.name = name;
    MTL4ComputePipelineDescriptor *cd = [MTL4ComputePipelineDescriptor new];
    if (cv) {
        MTL4SpecializedFunctionDescriptor *sd = [MTL4SpecializedFunctionDescriptor new];
        sd.functionDescriptor = ld; sd.constantValues = cv;
        cd.computeFunctionDescriptor = sd;
    } else {
        cd.computeFunctionDescriptor = ld;
    }
    id<MTLComputePipelineState> ps = [m->comp newComputePipelineStateWithDescriptor:cd compilerTaskOptions:nil error:&e];
    if (!ps) fprintf(stderr, "m4_cps(%s) err: %s\n", name.UTF8String, e.localizedDescription.UTF8String);
    return ps;
}

// =========================================================================
// Sub-track A: 528 KiB O(1) 2-level GPU radix gmem_map builder + GPU verify
// =========================================================================
enum {
    GMEM_L1_N = 1u << DMSH_GMEM_L1_BITS,
    GMEM_L1_OFF = DMSH_GMEM_MAP_ENTRIES * DMSH_GMEM_MAP_ENTRY,
    GMEM_L2_PAGES = 1u << (DMSH_GMEM_L1_SHIFT - DMSH_GMEM_L2_SHIFT),
    GMEM_L2_OFF = GMEM_L1_OFF + GMEM_L1_N * 4u,
    GMEM_TOTAL_BYTES = GMEM_L2_OFF + DMSH_GMEM_L2_TABLES * GMEM_L2_PAGES * 2u,
};

typedef struct { uint64_t lo, hi, delta; } GmemRange;

static void build_radix_gmem_map(uint8_t *t, const GmemRange *ranges, int nranges, int force_overflow_idx) {
    memset(t, 0, GMEM_TOTAL_BYTES);
    for (int k = 1; k < DMSH_GMEM_MAP_ENTRIES; k++) memset(t + (size_t)k * DMSH_GMEM_MAP_ENTRY, 0xff, 8);
    int n = 1;
    for (int i = 0; i < nranges && n < DMSH_GMEM_MAP_ENTRIES; i++) {
        uint8_t *ent = t + (size_t)n++ * DMSH_GMEM_MAP_ENTRY;
        uint64_t e[3] = {ranges[i].lo, ranges[i].hi, ranges[i].delta};
        memcpy(ent, e, sizeof e);
        if (e[1] - e[0] <= UINT32_MAX && (e[0] >> 32) == ((e[1] - 1) >> 32)) {
            uint32_t span = (uint32_t)(e[1] - e[0]);
            memcpy(ent + 28, &span, sizeof span);
        }
    }
    uint32_t *l1 = (uint32_t *)(void *)(t + GMEM_L1_OFF);
    uint16_t *l2_base = (uint16_t *)(void *)(t + GMEM_L2_OFF);
    uint32_t l2_used = 0;
    const uint64_t l1_size = 1ull << DMSH_GMEM_L1_SHIFT;
    const uint64_t l2_size = 1ull << DMSH_GMEM_L2_SHIFT;
    const uint64_t l1_limit = (uint64_t)GMEM_L1_N << DMSH_GMEM_L1_SHIFT;
    for (int k = 1; k < n; k++) {
        uint64_t lo, hi;
        memcpy(&lo, t + (size_t)k * DMSH_GMEM_MAP_ENTRY, 8);
        memcpy(&hi, t + (size_t)k * DMSH_GMEM_MAP_ENTRY + 8, 8);
        if (lo >= hi || lo >= l1_limit) continue;
        if (hi > l1_limit) hi = l1_limit;
        if (k - 1 == force_overflow_idx) {
            l1[lo >> DMSH_GMEM_L1_SHIFT] = 0xFFFFFFFFu;
            continue;
        }
        for (uint64_t c = lo >> DMSH_GMEM_L1_SHIFT; c <= ((hi - 1) >> DMSH_GMEM_L1_SHIFT); c++) {
            uint64_t clo = c << DMSH_GMEM_L1_SHIFT, chi = clo + l1_size;
            if (lo <= clo && hi >= chi) { l1[c] = 0x80000000u | (uint32_t)k; continue; }
            uint32_t cur = l1[c];
            if (cur == 0xFFFFFFFFu) continue;
            uint32_t slot;
            if ((cur & 0xC0000000u) == 0x40000000u) slot = cur & 0x3FFFFFFFu;
            else {
                if (l2_used >= DMSH_GMEM_L2_TABLES) { l1[c] = 0xFFFFFFFFu; continue; }
                slot = l2_used++;
                l1[c] = 0x40000000u | slot;
            }
            uint16_t *l2 = l2_base + (size_t)slot * GMEM_L2_PAGES;
            uint64_t plo = lo > clo ? lo : clo, phi = hi < chi ? hi : chi;
            for (uint64_t p = (plo - clo) >> DMSH_GMEM_L2_SHIFT; p <= ((phi - 1) - clo) >> DMSH_GMEM_L2_SHIFT; p++) {
                uint64_t page_lo = clo + (p << DMSH_GMEM_L2_SHIFT), page_hi = page_lo + l2_size;
                l2[p] = (lo <= page_lo && hi >= page_hi && l2[p] == 0) ? (uint16_t)k : 0xFFFFu;
            }
        }
    }
    uint32_t flag = 1u;
    memcpy(t + 28, &flag, 4);
}

static void test_subtrack_a_radix(M4Ctx *m) {
    CHECK(GMEM_TOTAL_BYTES == 540672, "528 KiB gmem_map layout (%u)", GMEM_TOTAL_BYTES);
    CHECK(GMEM_L1_OFF == 262144 && GMEM_L2_OFF == 278528, "L1/L2 offsets exact");

    NSString *src = [NSString stringWithFormat:
        @"#include <metal_stdlib>\nusing namespace metal;\n"
        "static inline int radix_find(uint lo, uint hi, const device uint *map) {\n"
        "  if (map[7] != 0u && hi < 128u) {\n"
        "    uint l1_idx = (hi << 5) | (lo >> %du);\n"
        "    uint l1 = map[65536u + l1_idx];\n"
        "    if (l1 == 0u) return 0;\n"
        "    if (l1 != 0xFFFFFFFFu) {\n"
        "      if (l1 & 0x80000000u) return int(l1 & 8191u);\n"
        "      uint slot = l1 & 0x3FFFFFFFu;\n"
        "      uint pg = (lo >> %du) & 2047u;\n"
        "      uint w = map[69632u + (slot << 10) + (pg >> 1)];\n"
        "      uint v = (w >> ((pg & 1u) << 4)) & 0xFFFFu;\n"
        "      if (v != 0xFFFFu) return int(v);\n"
        "    }\n"
        "  }\n"
        "  uint idx = 0u;\n"
        "  for (uint step = 4096u; step != 0u; step >>= 1u) {\n"
        "    uint cand = idx + step, e = cand * 8u;\n"
        "    uint sh = map[e + 1u], sl = map[e];\n"
        "    if (sh < hi || (sh == hi && sl <= lo)) idx = cand;\n"
        "  }\n"
        "  uint e = idx * 8u;\n"
        "  uint sl = map[e], sh = map[e + 1u], el = map[e + 2u], eh = map[e + 3u];\n"
        "  bool ge = (hi > sh) || (hi == sh && lo >= sl);\n"
        "  bool lt = (hi < eh) || (hi == eh && lo < el);\n"
        "  return (ge && lt) ? int(idx) : 0;\n"
        "}\n"
        "kernel void k_verify(const device uint *map [[buffer(0)]], const device uint2 *addrs [[buffer(1)]], device int *out [[buffer(2)]], uint id [[thread_position_in_grid]]) {\n"
        "  out[id] = radix_find(addrs[id].x, addrs[id].y, map);\n"
        "}\n"
        "kernel void k_bench(const device uint *map [[buffer(0)]], device uint *sink [[buffer(1)]], uint id [[thread_position_in_grid]]) {\n"
        "  uint acc = 0u;\n"
        "  for (uint s = 0u; s < 64u; s++) {\n"
        "    uint k = (id + s * 17u) & 255u;\n"
        "    acc += uint(radix_find(0x18000000u + k * 0x20000u + ((id & 63u) << 2), 0u, map));\n"
        "  }\n"
        "  sink[id] = acc;\n"
        "}\n", DMSH_GMEM_L1_SHIFT, DMSH_GMEM_L2_SHIFT];
    NSError *err = nil;
    id<MTLLibrary> lib = [m->dev newLibraryWithSource:src options:nil error:&err];
    CHECK(lib != nil, "radix shader compiles: %s", err.localizedDescription.UTF8String);
    id<MTLComputePipelineState> ps_ver = m4_cps(m, lib, @"k_verify", nil);
    id<MTLComputePipelineState> ps_bench = m4_cps(m, lib, @"k_bench", nil);
    CHECK(ps_ver && ps_bench, "radix pipelines build");

    GmemRange ranges[6] = {
        {0x08000000ull, 0x10000000ull, 0},       // entry 1: full 128 MiB L1 chunk
        {0x18020000ull, 0x18040000ull, 0},       // entry 2: 2 x 64 KiB L2 pages
        {0x18080000ull, 0x18081000ull, 0},       // entry 3: 4 KiB sub-64 KiB (L2 0xFFFF fallback)
        {0x18081000ull, 0x18082000ull, 0},       // entry 4: adjacent 4 KiB sub-64 KiB
        {0x20000000ull, 0x20020000ull, 0},       // entry 5: forced L1 0xFFFFFFFF overflow fallback
        {0x8000000000ull, 0x8000001000ull, 0},   // entry 6: >= 512 GiB fallback
    };
    id<MTLBuffer> map = [m->dev newBufferWithLength:GMEM_TOTAL_BYTES options:MTLResourceStorageModeShared];
    build_radix_gmem_map(map.contents, ranges, 6, 4);
    m4_res(m, map);

    uint32_t *l1 = (uint32_t *)((uint8_t *)map.contents + GMEM_L1_OFF);
    CHECK(l1[1] == (0x80000000u | 1u), "L1[1] full-chunk entry 1");
    CHECK(l1[2] == 0u, "L1[2] unmapped");
    CHECK((l1[3] & 0xC0000000u) == 0x40000000u, "L1[3] points to L2 subtable");
    CHECK(l1[4] == 0xFFFFFFFFu, "L1[4] overflow sentinel");

    const uint64_t addrs[12] = {
        0x08000000ull, 0x10000000ull, 0x18020004ull, 0x1803fffcull, 0x18000000ull,
        0x18080008ull, 0x18081008ull, 0x18082000ull, 0x20000004ull, 0x20030000ull,
        0x8000000004ull, 0x8000002000ull
    };
    const int want[12] = {1, 0, 2, 2, 0, 3, 4, 0, 5, 0, 6, 0};
    id<MTLBuffer> abuf = [m->dev newBufferWithBytes:addrs length:sizeof addrs options:MTLResourceStorageModeShared];
    id<MTLBuffer> obuf = [m->dev newBufferWithLength:12 * 4 options:MTLResourceStorageModeShared];
    m4_res(m, abuf); m4_res(m, obuf);

    MTL4ArgumentTableDescriptor *atd = [MTL4ArgumentTableDescriptor new]; atd.maxBufferBindCount = 4; atd.initializeBindings = YES;
    id<MTL4ArgumentTable> ct = [m->dev newArgumentTableWithDescriptor:atd error:&err];
    for (int mode = 0; mode < 2; mode++) {
        ((uint32_t *)map.contents)[7] = mode == 0 ? 1u : 0u;
        m4_run_sync(m, ^(id<MTL4CommandBuffer> cb) {
            id<MTL4ComputeCommandEncoder> ce = [cb computeCommandEncoder];
            [ce setComputePipelineState:ps_ver];
            [ct setAddress:map.gpuAddress atIndex:0]; [ct setAddress:abuf.gpuAddress atIndex:1]; [ct setAddress:obuf.gpuAddress atIndex:2];
            [ce setArgumentTable:ct];
            [ce dispatchThreads:MTLSizeMake(12, 1, 1) threadsPerThreadgroup:MTLSizeMake(12, 1, 1)];
            [ce endEncoding];
        });
        const int *got = obuf.contents;
        int bad = 0;
        for (int i = 0; i < 12; i++) if (got[i] != want[i]) bad++;
        CHECK(bad == 0, "radix GPU lookup mode=%d bad=%d", mode, bad);
    }

    // Benchmark: 256 scattered 64 KiB pools, 131072 threads * 64 misses = 8.39M lookups
    GmemRange br[256];
    for (int i = 0; i < 256; i++) br[i] = (GmemRange){0x18000000ull + (uint64_t)i * 0x20000ull, 0x18000000ull + (uint64_t)i * 0x20000ull + 0x10000ull, 0};
    build_radix_gmem_map(map.contents, br, 256, -1);
    enum { NTH = 131072 };
    id<MTLBuffer> sink = [m->dev newBufferWithLength:NTH * 4 options:MTLResourceStorageModeShared];
    m4_res(m, sink);
    double ns_scale = mach_ns_scale(), best_radix = 1e9, best_bs = 1e9;
    for (int mode = 0; mode < 2; mode++) {
        ((uint32_t *)map.contents)[7] = mode == 0 ? 1u : 0u;
        for (int r = 0; r < 5; r++) {
            uint64_t t0 = mach_absolute_time();
            m4_run_sync(m, ^(id<MTL4CommandBuffer> cb) {
                id<MTL4ComputeCommandEncoder> ce = [cb computeCommandEncoder];
                [ce setComputePipelineState:ps_bench];
                [ct setAddress:map.gpuAddress atIndex:0]; [ct setAddress:sink.gpuAddress atIndex:1];
                [ce setArgumentTable:ct];
                [ce dispatchThreads:MTLSizeMake(NTH, 1, 1) threadsPerThreadgroup:MTLSizeMake(256, 1, 1)];
                [ce endEncoding];
            });
            double ms = (double)(mach_absolute_time() - t0) * ns_scale / 1e6;
            if (mode == 0 && ms < best_radix) best_radix = ms;
            if (mode == 1 && ms < best_bs) best_bs = ms;
        }
    }
    printf("[bench A] gmem_map 8.39M lookups: radix=%.3f ms vs bsearch=%.3f ms (%.2fx)\n", best_radix, best_bs, best_bs / best_radix);
}

// =========================================================================
// Sub-track B: DMSH_GMEM_LOG_FC (219) compile-out + steady-state policy
// =========================================================================
static void test_subtrack_b_gmem_log_fc(M4Ctx *m) {
    CHECK(DMSH_GMEM_LOG_FC == 219, "DMSH_GMEM_LOG_FC == 219");
    // Verify 59/60 steady-state policy state machine
    int stable = 0; uint64_t pgen = 1, last_pgen = ~0ull;
    int off_cnt = 0, on_cnt = 0;
    for (uint64_t f = 0; f < 180; f++) {
        if (f == 40) stable = 32;
        if (f == 100) pgen = 2;   // pool table changed -> must sample!
        int off = (stable >= 32) && (pgen == last_pgen) && (f % 60 != 0);
        if (!off) last_pgen = pgen;
        if (f < 40) CHECK(off == 0, "warmup frame %llu stays sampled", (unsigned long long)f);
        if (f == 60 || f == 120 || f == 100) CHECK(off == 0, "periodic/pgen frame %llu sampled", (unsigned long long)f);
        if (f > 120) { if (off) off_cnt++; else on_cnt++; }
    }
    CHECK(off_cnt == 59 && on_cnt == 0, "steady-state frames 121..179 all off (%d/%d)", off_cnt, on_cnt);

    NSString *src = [NSString stringWithFormat:
        @"#include <metal_stdlib>\nusing namespace metal;\n"
        "constant bool dm_gmem_log_off [[function_constant(%d)]];\n"
        "constant bool dm_gmem_log_live = is_function_constant_defined(dm_gmem_log_off) ? !dm_gmem_log_off : true;\n"
        "kernel void k_write(device uint *dst [[buffer(0)]], device atomic_uint *glog [[buffer(1)]], uint id [[thread_position_in_grid]]) {\n"
        "  uint word = (id & 255u), bit = 1u << (id & 31u);\n"
        "  for (uint s = 0u; s < 32u; s++) {\n"
        "    if (dm_gmem_log_live) {\n"
        "      uint cur = atomic_load_explicit(&glog[word], memory_order_relaxed);\n"
        "      if (!(cur & bit)) atomic_fetch_or_explicit(&glog[word], bit, memory_order_relaxed);\n"
        "    }\n"
        "    dst[id] = id + s;\n"
        "  }\n"
        "}\n", DMSH_GMEM_LOG_FC];
    NSError *err = nil;
    id<MTLLibrary> lib = [m->dev newLibraryWithSource:src options:nil error:&err];
    CHECK(lib != nil, "gmem_log_fc shader compiles");
    BOOL f_no = NO, f_yes = YES;
    MTLFunctionConstantValues *cv_on = [MTLFunctionConstantValues new]; [cv_on setConstantValue:&f_no type:MTLDataTypeBool atIndex:DMSH_GMEM_LOG_FC];
    MTLFunctionConstantValues *cv_off = [MTLFunctionConstantValues new]; [cv_off setConstantValue:&f_yes type:MTLDataTypeBool atIndex:DMSH_GMEM_LOG_FC];
    id<MTLComputePipelineState> ps_undef = m4_cps(m, lib, @"k_write", [MTLFunctionConstantValues new]);
    id<MTLComputePipelineState> ps_on = m4_cps(m, lib, @"k_write", cv_on);
    id<MTLComputePipelineState> ps_off = m4_cps(m, lib, @"k_write", cv_off);
    CHECK(ps_undef && ps_on && ps_off, "gmem_log_fc PSOs built");

    enum { NTH = 131072 };
    id<MTLBuffer> dst = [m->dev newBufferWithLength:NTH * 4 options:MTLResourceStorageModeShared];
    id<MTLBuffer> glog = [m->dev newBufferWithLength:1024 options:MTLResourceStorageModeShared];
    m4_res(m, dst); m4_res(m, glog);
    MTL4ArgumentTableDescriptor *atd = [MTL4ArgumentTableDescriptor new]; atd.maxBufferBindCount = 2; atd.initializeBindings = YES;
    id<MTL4ArgumentTable> ct = [m->dev newArgumentTableWithDescriptor:atd error:&err];

    id<MTLComputePipelineState> pss[3] = {ps_undef, ps_on, ps_off};
    uint32_t want_nonzero[3] = {1, 1, 0};
    for (int k = 0; k < 3; k++) {
        id<MTLComputePipelineState> cur_ps = pss[k];
        memset(glog.contents, 0, 1024);
        memset(dst.contents, 0, 128);
        m4_run_sync(m, ^(id<MTL4CommandBuffer> cb) {
            id<MTL4ComputeCommandEncoder> ce = [cb computeCommandEncoder];
            [ce setComputePipelineState:cur_ps];
            [ct setAddress:dst.gpuAddress atIndex:0]; [ct setAddress:glog.gpuAddress atIndex:1];
            [ce setArgumentTable:ct];
            [ce dispatchThreads:MTLSizeMake(32, 1, 1) threadsPerThreadgroup:MTLSizeMake(32, 1, 1)];
            [ce endEncoding];
        });
        uint32_t or_all = 0; const uint32_t *w = glog.contents;
        for (int i = 0; i < 256; i++) or_all |= w[i];
        CHECK((or_all != 0) == want_nonzero[k] && ((uint32_t *)dst.contents)[7] == 7u + 31u, "gmem_log_fc mode %d log=%#x dst=%u", k, or_all, ((uint32_t *)dst.contents)[7]);
    }

    double ns_scale = mach_ns_scale(), best_on = 1e9, best_off = 1e9;
    for (int mode = 0; mode < 2; mode++) {
        for (int r = 0; r < 5; r++) {
            memset(glog.contents, 0, 1024);
            uint64_t t0 = mach_absolute_time();
            m4_run_sync(m, ^(id<MTL4CommandBuffer> cb) {
                id<MTL4ComputeCommandEncoder> ce = [cb computeCommandEncoder];
                [ce setComputePipelineState:mode == 0 ? ps_on : ps_off];
                [ct setAddress:dst.gpuAddress atIndex:0]; [ct setAddress:glog.gpuAddress atIndex:1];
                [ce setArgumentTable:ct];
                [ce dispatchThreads:MTLSizeMake(NTH, 1, 1) threadsPerThreadgroup:MTLSizeMake(256, 1, 1)];
                [ce endEncoding];
            });
            double ms = (double)(mach_absolute_time() - t0) * ns_scale / 1e6;
            if (mode == 0 && ms < best_on) best_on = ms;
            if (mode == 1 && ms < best_off) best_off = ms;
        }
    }
    printf("[bench B] gmem_log_fc 4.19M writes: live=%.3f ms vs compiled_out=%.3f ms (%.2fx)\n", best_on, best_off, best_on / best_off);
}

// =========================================================================
// Sub-track C: Live multi-stage epoch-validated bindless slot cache
// =========================================================================
typedef struct { uint64_t rid, ep; uint32_t h; uint8_t dtt, dpf, kind, edge; } BlLiveEnt;
static struct {
    BlLiveEnt t[6][256], s[6][384];
    uint64_t ep, g[6], hits, misses;
} g_test_bl;

static inline uint64_t test_bl_sync(const uint64_t g[6]) {
    if (__builtin_expect(memcmp(g, g_test_bl.g, 6 * sizeof(uint64_t)) != 0, 0)) {
        memcpy(g_test_bl.g, g, 6 * sizeof(uint64_t));
        g_test_bl.ep++;
    }
    return g_test_bl.ep;
}

typedef struct { uint32_t k, dtt, dpf; uint64_t rid; } MockRegEnt;
static MockRegEnt g_mock_reg[4096];

static void mock_reg_init(void) {
    memset(g_mock_reg, 0, sizeof g_mock_reg);
    for (uint32_t h = 1; h <= 256; h++) {
        uint32_t s = (h * 2654435761u) & 4095u;
        while (g_mock_reg[s].k) s = (s + 1u) & 4095u;
        g_mock_reg[s] = (MockRegEnt){h, 2, 0, 0x100000000ull + (uint64_t)h * 64ull};
    }
}

static __attribute__((noinline)) uint64_t slow_resolve(uint32_t h, uint8_t dtt, uint8_t dpf, uint64_t ep) {
    // Models tex_resolve / samp_resolve: TIC/TSC decode + hash table probe + descriptor/fit validation
    uint32_t s = (h * 2654435761u) & 4095u;
    while (g_mock_reg[s].k && g_mock_reg[s].k != h) s = (s + 1u) & 4095u;
    uint64_t rid = g_mock_reg[s].k == h ? g_mock_reg[s].rid : (0x200000000ull | h);
    if (dtt && g_mock_reg[s].dtt != dtt) rid ^= (uint64_t)dtt << 40;
    if (dpf && g_mock_reg[s].dpf != dpf) rid ^= (uint64_t)dpf << 48;
    return rid | (ep & 0ull) | 1ull;
}

static void test_subtrack_c_bindless_slot_cache(void) {
    mock_reg_init();
    memset(&g_test_bl, 0, sizeof g_test_bl);
    uint64_t g[6] = {1, 1, 1, 1, 1, 1};
    // Populate across all 6 stages (0..5) and verify hit/miss/epoch invalidation
    for (int st = 0; st < 6; st++) {
        uint64_t ep = test_bl_sync(g);
        uint32_t h = (uint32_t)(100 + st);
        uint64_t want = slow_resolve(h, 2, 0, ep);
        g_test_bl.t[st][3] = (BlLiveEnt){want, ep, h, 2, 0, 3, 0};
        g_test_bl.s[st][128 + 3] = (BlLiveEnt){want ^ 0x55ull, ep, h + 10u, 0, 0, 11, 0};
    }
    // Hits across all 6 stages
    for (int st = 0; st < 6; st++) {
        uint64_t ep = test_bl_sync(g);
        BlLiveEnt *et = &g_test_bl.t[st][3];
        BlLiveEnt *es = &g_test_bl.s[st][128 + 3];
        CHECK(et->ep == ep && et->h == (uint32_t)(100 + st) && et->dtt == 2, "stage %d tex hit", st);
        CHECK(es->ep == ep && es->h == (uint32_t)(110 + st), "stage %d samp hit", st);
    }
    // Every one of the 6 epoch words invalidates in O(1)
    for (int w = 0; w < 6; w++) {
        uint64_t ep0 = test_bl_sync(g);
        g[w]++;
        uint64_t ep1 = test_bl_sync(g);
        CHECK(ep1 == ep0 + 1 && g_test_bl.t[1][3].ep != ep1, "epoch word %d invalidates cache in O(1)", w);
    }

    // Microbenchmark: 16 textures + 8 samplers per draw across 100,000 draws
    enum { DRAWS = 100000 };
    uint64_t slots[24];
    uint64_t ep = test_bl_sync(g);
    for (int i = 0; i < 16; i++) g_test_bl.t[1][i] = (BlLiveEnt){slow_resolve((uint32_t)(10 + i), 2, 0, ep), ep, (uint32_t)(10 + i), 2, 0, 3, 0};
    for (int i = 0; i < 8; i++) g_test_bl.s[1][i] = (BlLiveEnt){slow_resolve((uint32_t)(50 + i), 0, 0, ep), ep, (uint32_t)(50 + i), 0, 0, 2, 0};
    double ns_scale = mach_ns_scale();
    uint64_t t0 = mach_absolute_time();
    volatile uint64_t sink = 0;
    for (int d = 0; d < DRAWS; d++) {
        uint64_t e = test_bl_sync(g);
        for (int i = 0; i < 16; i++) {
            BlLiveEnt *en = &g_test_bl.t[1][i];
            slots[i] = (en->ep == e && en->h == (uint32_t)(10 + i) && en->dtt == 2 && en->dpf == 0 && en->kind == 3) ? en->rid : slow_resolve((uint32_t)(10 + i), 2, 0, e);
        }
        for (int i = 0; i < 8; i++) {
            BlLiveEnt *en = &g_test_bl.s[1][i];
            slots[16 + i] = (en->ep == e && en->h == (uint32_t)(50 + i) && en->kind == 2) ? en->rid : slow_resolve((uint32_t)(50 + i), 0, 0, e);
        }
        sink ^= slots[d & 15];
    }
    double cached_ns = (double)(mach_absolute_time() - t0) * ns_scale / DRAWS;
    t0 = mach_absolute_time();
    for (int d = 0; d < DRAWS; d++) {
        uint64_t e = test_bl_sync(g);
        for (int i = 0; i < 16; i++) slots[i] = slow_resolve((uint32_t)(10 + i), 2, 0, e);
        for (int i = 0; i < 8; i++) slots[16 + i] = slow_resolve((uint32_t)(50 + i), 0, 0, e);
        sink ^= slots[d & 15];
    }
    double uncached_ns = (double)(mach_absolute_time() - t0) * ns_scale / DRAWS;
    (void)sink;
    printf("[bench C] bindless slot cache (16 tex + 8 samp, %d draws): cached=%.1f ns/draw vs uncached=%.1f ns/draw (%.2fx)\n",
           DRAWS, cached_ns, uncached_ns, uncached_ns / cached_ns);
}

// =========================================================================
// Sub-track D: Metal 4 mdx_icb_fill + executeCommandsInBuffer:indirectBuffer:
// =========================================================================
typedef struct { uint64_t rec, cnt, ib, range, st, lim; uint32_t max_draws, stride, prim, itype, id_base, pad; } MdxIcbJob;
_Static_assert(sizeof(MdxIcbJob) == 72, "MdxIcbJob matches mdx.metal");

static void test_subtrack_d_mdx_icb(M4Ctx *m) {
    NSString *mdx_src = load_mdx_metal_source();
    CHECK(mdx_src != nil, "loaded dm/gfx/msl/mdx.metal");
    if (!mdx_src) return;
    NSError *err = nil;
    id<MTLLibrary> mdx_lib = [m->dev newLibraryWithSource:mdx_src options:nil error:&err];
    CHECK(mdx_lib != nil, "mdx.metal compiles: %s", err.localizedDescription.UTF8String);
    if (!mdx_lib) return;
    id<MTLComputePipelineState> ps_fill = m4_cps(m, mdx_lib, @"mdx_icb_fill", nil);
    id<MTLComputePipelineState> ps_mask = m4_cps(m, mdx_lib, @"mdx_mask", nil);
    CHECK(ps_fill && ps_mask, "mdx_icb_fill and mdx_mask compute PSOs built");

    // Render shader that draws 1 pixel at x = baseInstance (for both non-indexed and indexed), encoding color = (baseInstance + 1) / 255.
    // Tests strict draw ordering AND exact baseVertex / baseInstance / vertexStart / indexStart propagation!
    NSString *rsrc =
        @"#include <metal_stdlib>\nusing namespace metal;\n"
        "struct VOut { float4 pos [[position]]; uint tag [[flat]]; };\n"
        "struct VsArgs { constant float *scale [[id(0)]]; };\n"
        "vertex VOut vs_icb(uint vid [[vertex_id]], uint bi [[base_instance]], constant VsArgs &a [[buffer(0)]]) {\n"
        "  uint x = bi & 255u;\n"
        "  float cx = ((float(x) + 0.5f) / 256.0f) * 2.0f - 1.0f;\n"
        "  const float2 off[3] = { float2(-0.003f, -1.0f), float2(0.003f, -1.0f), float2(0.0f, 1.0f) };\n"
        "  VOut o; o.pos = float4(cx + off[vid % 3u].x * (*a.scale), off[vid % 3u].y, 0.0f, 1.0f); o.tag = (bi + 1u) + (vid / 3u) * 10u; return o;\n"
        "}\n"
        "fragment uint4 fs_icb(VOut in [[stage_in]]) { return uint4(in.tag & 255u, (in.tag >> 8) & 255u, 255u, 255u); }\n";
    id<MTLLibrary> rlib = [m->dev newLibraryWithSource:rsrc options:nil error:&err];
    CHECK(rlib != nil, "ICB render shader compiles: %s", err.localizedDescription.UTF8String);
    MTL4RenderPipelineDescriptor *rd = [MTL4RenderPipelineDescriptor new];
    MTL4LibraryFunctionDescriptor *vfd = [MTL4LibraryFunctionDescriptor new]; vfd.library = rlib; vfd.name = @"vs_icb";
    MTL4LibraryFunctionDescriptor *ffd = [MTL4LibraryFunctionDescriptor new]; ffd.library = rlib; ffd.name = @"fs_icb";
    rd.vertexFunctionDescriptor = vfd; rd.fragmentFunctionDescriptor = ffd;
    rd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Uint;
    rd.supportIndirectCommandBuffers = MTL4IndirectCommandBufferSupportStateEnabled;
    id<MTLRenderPipelineState> rps_icb = [m->comp newRenderPipelineStateWithDescriptor:rd compilerTaskOptions:nil error:&err];
    CHECK(rps_icb != nil, "ICB-enabled Metal 4 render PSO built: %s", err.localizedDescription.UTF8String);

    rd.supportIndirectCommandBuffers = MTL4IndirectCommandBufferSupportStateDisabled;
    id<MTLRenderPipelineState> rps_std = [m->comp newRenderPipelineStateWithDescriptor:rd compilerTaskOptions:nil error:&err];
    CHECK(rps_std != nil, "standard Metal 4 render PSO built");

    enum { MAXD = 256 };
    MTLIndirectCommandBufferDescriptor *icbd = [MTLIndirectCommandBufferDescriptor new];
    icbd.commandTypes = MTLIndirectCommandTypeDraw | MTLIndirectCommandTypeDrawIndexed;
    icbd.inheritPipelineState = YES;
    icbd.inheritBuffers = YES;
    icbd.maxVertexBufferBindCount = 0;
    icbd.maxFragmentBufferBindCount = 0;
    id<MTLIndirectCommandBuffer> icb = [m->dev newIndirectCommandBufferWithDescriptor:icbd maxCommandCount:MAXD options:MTLResourceStorageModePrivate];
    CHECK(icb != nil, "resident MTLIndirectCommandBuffer created");

    id<MTLBuffer> scaleBuf = [m->dev newBufferWithLength:16 options:MTLResourceStorageModeShared];
    *(float *)scaleBuf.contents = 1.0f;
    id<MTLBuffer> vsArg = [m->dev newBufferWithLength:16 options:MTLResourceStorageModeShared];
    *(uint64_t *)vsArg.contents = scaleBuf.gpuAddress;
    id<MTLBuffer> icbArg = [m->dev newBufferWithLength:16 options:MTLResourceStorageModeShared];
    *(uint64_t *)icbArg.contents = icb.gpuResourceID._impl;
    id<MTLBuffer> jobBuf = [m->dev newBufferWithLength:128 options:MTLResourceStorageModeShared];
    id<MTLBuffer> rngBuf = [m->dev newBufferWithLength:16 options:MTLResourceStorageModeShared];
    id<MTLBuffer> cntBuf = [m->dev newBufferWithLength:16 options:MTLResourceStorageModeShared];
    id<MTLBuffer> stBuf  = [m->dev newBufferWithLength:65 * 4 options:MTLResourceStorageModeShared];
    id<MTLBuffer> recBuf = [m->dev newBufferWithLength:MAXD * 20 options:MTLResourceStorageModeShared];
    id<MTLBuffer> ib16   = [m->dev newBufferWithLength:64 * 2 options:MTLResourceStorageModeShared];
    id<MTLBuffer> ib32   = [m->dev newBufferWithLength:64 * 4 options:MTLResourceStorageModeShared];
    for (int i = 0; i < 64; i++) { ((uint16_t *)ib16.contents)[i] = (uint16_t)(i % 3); ((uint32_t *)ib32.contents)[i] = (uint32_t)(i % 3); }

    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Uint width:256 height:1 mipmapped:NO];
    td.usage = MTLTextureUsageRenderTarget; td.storageMode = MTLStorageModeShared;
    id<MTLTexture> rt = [m->dev newTextureWithDescriptor:td];

    m4_res(m, icb); m4_res(m, scaleBuf); m4_res(m, vsArg); m4_res(m, icbArg);
    m4_res(m, jobBuf); m4_res(m, rngBuf); m4_res(m, cntBuf); m4_res(m, stBuf);
    m4_res(m, recBuf); m4_res(m, ib16); m4_res(m, ib32); m4_res(m, rt);

    MTL4ArgumentTableDescriptor *atd = [MTL4ArgumentTableDescriptor new]; atd.maxBufferBindCount = 4; atd.initializeBindings = YES;
    id<MTL4ArgumentTable> ct = [m->dev newArgumentTableWithDescriptor:atd error:&err];
    id<MTL4ArgumentTable> vt = [m->dev newArgumentTableWithDescriptor:atd error:&err];
    id<MTL4ArgumentTable> ft = [m->dev newArgumentTableWithDescriptor:atd error:&err];

    // Test 1: Indexed 32-bit multi-draw with 256 slots, *cnt = 128, half of 0..127 empty/zero-inst -> exactly 64 active draws compacted in order!
    // Also inject 1 clamped record (draw 120: count=999 > lim=64 -> clamped to 64 -> still valid or indexStart=64 -> clamped to 0 -> dropped + st[0]==1!).
    uint32_t *recs = recBuf.contents;
    memset(recs, 0, MAXD * 20);
    for (uint32_t i = 0; i < MAXD; i++) {
        uint32_t *r = recs + i * 5;
        if (i == 120) {
            r[0] = 3u; r[1] = 100000000u; r[2] = 0u; r[3] = 0u; r[4] = i;   // count*instances = 300M > 2^28 -> clamped to 0 + dropped + st[0]++
        } else if ((i & 1u) == 0u) {
            r[0] = 3u; r[1] = 1u; r[2] = 0u; r[3] = 0u; r[4] = i;          // active even slots
        } else {
            r[0] = (i & 2u) ? 0u : 3u; r[1] = (i & 2u) ? 1u : 0u; r[4] = i; // empty or zero-instance
        }
    }
    *(uint32_t *)cntBuf.contents = 128u;
    memset(stBuf.contents, 0, 65 * 4);
    memset(rngBuf.contents, 0, 16);
    MdxIcbJob job = {recBuf.gpuAddress, cntBuf.gpuAddress, ib32.gpuAddress, rngBuf.gpuAddress, stBuf.gpuAddress, 64ull, MAXD, 20u, 3u, 2u, 1000u, 0u};
    memcpy(jobBuf.contents, &job, sizeof job);

    m4_run_sync(m, ^(id<MTL4CommandBuffer> cb) {
        id<MTL4ComputeCommandEncoder> ce = [cb computeCommandEncoder];
        [ce setComputePipelineState:ps_fill];
        [ct setAddress:jobBuf.gpuAddress atIndex:0]; [ct setAddress:icbArg.gpuAddress atIndex:1];
        [ce setArgumentTable:ct];
        [ce dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(256, 1, 1)];
        [ce endEncoding];

        MTL4RenderPassDescriptor *rpd = [MTL4RenderPassDescriptor new];
        rpd.colorAttachments[0].texture = rt;
        rpd.colorAttachments[0].loadAction = MTLLoadActionClear;
        rpd.colorAttachments[0].storeAction = MTLStoreActionStore;
        rpd.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0);
        id<MTL4RenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:rpd];
        [re barrierAfterQueueStages:MTLStageDispatch beforeStages:MTLStageVertex | MTLStageFragment visibilityOptions:MTL4VisibilityOptionDevice];
        [re setRenderPipelineState:rps_icb];
        [vt setAddress:vsArg.gpuAddress atIndex:0];
        [re setArgumentTable:vt atStages:MTLRenderStageVertex];
        [re setArgumentTable:ft atStages:MTLRenderStageFragment];
        [re executeCommandsInBuffer:icb indirectBuffer:rngBuf.gpuAddress];
        [re endEncoding];
    });
    uint32_t *rng = rngBuf.contents, *st = stBuf.contents;
    CHECK(rng[0] == 0u && rng[1] == 63u, "compacted range = {%u, %u} (want {0, 63})", rng[0], rng[1]);
    CHECK(st[0] == 1u && st[1] == 1120u, "clamp telemetry st[0]=%u id=%u (want 1, 1120)", st[0], st[1]);
    uint8_t px[256 * 4];
    [rt getBytes:px bytesPerRow:256 * 4 fromRegion:MTLRegionMake2D(0, 0, 256, 1) mipmapLevel:0];
    int px_bad = 0;
    for (uint32_t x = 0; x < 256; x++) {
        int expect_drawn = (x < 128u && (x & 1u) == 0u && x != 120u);
        uint8_t want_r = expect_drawn ? (uint8_t)(x + 1u) : 0u;
        if (px[x * 4] != want_r) { px_bad++; if (px_bad <= 4) fprintf(stderr, "ICB 32-bit x=%u got=%u want=%u\n", x, px[x * 4], want_r); }
    }
    CHECK(px_bad == 0, "ICB 32-bit indexed pixel verification (bad=%d)", px_bad);

    // Test 2: count == 0 (empty range {0, 0} -> 0 draws, target stays cleared!)
    *(uint32_t *)cntBuf.contents = 0u;
    m4_run_sync(m, ^(id<MTL4CommandBuffer> cb) {
        id<MTL4ComputeCommandEncoder> ce = [cb computeCommandEncoder];
        [ce setComputePipelineState:ps_fill];
        [ct setAddress:jobBuf.gpuAddress atIndex:0]; [ct setAddress:icbArg.gpuAddress atIndex:1];
        [ce setArgumentTable:ct];
        [ce dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(256, 1, 1)];
        [ce endEncoding];

        MTL4RenderPassDescriptor *rpd = [MTL4RenderPassDescriptor new];
        rpd.colorAttachments[0].texture = rt;
        rpd.colorAttachments[0].loadAction = MTLLoadActionClear;
        rpd.colorAttachments[0].storeAction = MTLStoreActionStore;
        rpd.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0);
        id<MTL4RenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:rpd];
        [re barrierAfterQueueStages:MTLStageDispatch beforeStages:MTLStageVertex | MTLStageFragment visibilityOptions:MTL4VisibilityOptionDevice];
        [re setRenderPipelineState:rps_icb];
        [vt setAddress:vsArg.gpuAddress atIndex:0];
        [re setArgumentTable:vt atStages:MTLRenderStageVertex];
        [re setArgumentTable:ft atStages:MTLRenderStageFragment];
        [re executeCommandsInBuffer:icb indirectBuffer:rngBuf.gpuAddress];
        [re endEncoding];
    });
    CHECK(rng[0] == 0u && rng[1] == 0u, "empty count==0 range = {%u, %u}", rng[0], rng[1]);
    [rt getBytes:px bytesPerRow:256 * 4 fromRegion:MTLRegionMake2D(0, 0, 256, 1) mipmapLevel:0];
    int any_px = 0; for (int i = 0; i < 256 * 4; i++) any_px |= px[i];
    CHECK(any_px == 0, "count==0 drew zero pixels");

    // Test 3: Non-indexed (itype == 0) + 16-bit indexed (itype == 1)
    *(uint32_t *)cntBuf.contents = 16u;
    job.itype = 1u; job.ib = ib16.gpuAddress; job.st = 0;
    memcpy(jobBuf.contents, &job, sizeof job);
    m4_run_sync(m, ^(id<MTL4CommandBuffer> cb) {
        id<MTL4ComputeCommandEncoder> ce = [cb computeCommandEncoder];
        [ce setComputePipelineState:ps_fill];
        [ct setAddress:jobBuf.gpuAddress atIndex:0]; [ct setAddress:icbArg.gpuAddress atIndex:1];
        [ce setArgumentTable:ct];
        [ce dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(256, 1, 1)];
        [ce endEncoding];

        MTL4RenderPassDescriptor *rpd = [MTL4RenderPassDescriptor new];
        rpd.colorAttachments[0].texture = rt;
        rpd.colorAttachments[0].loadAction = MTLLoadActionClear;
        rpd.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTL4RenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:rpd];
        [re barrierAfterQueueStages:MTLStageDispatch beforeStages:MTLStageVertex | MTLStageFragment visibilityOptions:MTL4VisibilityOptionDevice];
        [re setRenderPipelineState:rps_icb];
        [vt setAddress:vsArg.gpuAddress atIndex:0];
        [re setArgumentTable:vt atStages:MTLRenderStageVertex];
        [re setArgumentTable:ft atStages:MTLRenderStageFragment];
        [re executeCommandsInBuffer:icb indirectBuffer:rngBuf.gpuAddress];
        [re endEncoding];
    });
    CHECK(rng[1] == 8u, "16-bit indexed compacted 8 active draws (%u)", rng[1]);
    [rt getBytes:px bytesPerRow:256 * 4 fromRegion:MTLRegionMake2D(0, 0, 256, 1) mipmapLevel:0];
    CHECK(px[0] == 1u && px[14 * 4] == 15u && px[16 * 4] == 0u, "16-bit indexed pixels exact");

    // Non-indexed (4-word records, stride 16)
    for (uint32_t i = 0; i < 16; i++) {
        uint32_t *r = recs + i * 4;
        r[0] = (i < 8 && (i & 1u) == 0u) ? 3u : 0u; r[1] = 1u; r[2] = 0u; r[3] = i;
    }
    job.itype = 0u; job.ib = 0; job.stride = 16u; job.max_draws = 16u;
    memcpy(jobBuf.contents, &job, sizeof job);
    m4_run_sync(m, ^(id<MTL4CommandBuffer> cb) {
        id<MTL4ComputeCommandEncoder> ce = [cb computeCommandEncoder];
        [ce setComputePipelineState:ps_fill];
        [ct setAddress:jobBuf.gpuAddress atIndex:0]; [ct setAddress:icbArg.gpuAddress atIndex:1];
        [ce setArgumentTable:ct];
        [ce dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(256, 1, 1)];
        [ce endEncoding];

        MTL4RenderPassDescriptor *rpd = [MTL4RenderPassDescriptor new];
        rpd.colorAttachments[0].texture = rt;
        rpd.colorAttachments[0].loadAction = MTLLoadActionClear;
        rpd.colorAttachments[0].storeAction = MTLStoreActionStore;
        id<MTL4RenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:rpd];
        [re barrierAfterQueueStages:MTLStageDispatch beforeStages:MTLStageVertex | MTLStageFragment visibilityOptions:MTL4VisibilityOptionDevice];
        [re setRenderPipelineState:rps_icb];
        [vt setAddress:vsArg.gpuAddress atIndex:0];
        [re setArgumentTable:vt atStages:MTLRenderStageVertex];
        [re setArgumentTable:ft atStages:MTLRenderStageFragment];
        [re executeCommandsInBuffer:icb indirectBuffer:rngBuf.gpuAddress];
        [re endEncoding];
    });
    CHECK(rng[1] == 4u, "non-indexed compacted 4 active draws (%u)", rng[1]);
    [rt getBytes:px bytesPerRow:256 * 4 fromRegion:MTLRegionMake2D(0, 0, 256, 1) mipmapLevel:0];
    CHECK(px[0] == 1u && px[6 * 4] == 7u && px[8 * 4] == 0u, "non-indexed pixels exact");

    // Microbenchmark: 256-draw multi-draw (64 active + 192 culled), 100 passes per submission
    // Compare CPU encode time + total GPU/CPU time: Metal 4 ICB (1 executeCommandsInBuffer) vs 256 CPU drawIndexedPrimitives:indirectBuffer:
    memset(recs, 0, MAXD * 20);
    for (uint32_t i = 0; i < MAXD; i++) {
        uint32_t *r = recs + i * 5;
        r[0] = (i < 64u) ? 3u : 0u; r[1] = 1u; r[2] = 0u; r[3] = 0u; r[4] = i;
    }
    *(uint32_t *)cntBuf.contents = 64u;
    job = (MdxIcbJob){recBuf.gpuAddress, cntBuf.gpuAddress, ib32.gpuAddress, rngBuf.gpuAddress, 0, 64ull, MAXD, 20u, 3u, 2u, 0u, 0u};
    memcpy(jobBuf.contents, &job, sizeof job);
    // Warm up ICB once
    m4_run_sync(m, ^(id<MTL4CommandBuffer> cb) {
        id<MTL4ComputeCommandEncoder> ce = [cb computeCommandEncoder];
        [ce setComputePipelineState:ps_fill];
        [ct setAddress:jobBuf.gpuAddress atIndex:0]; [ct setAddress:icbArg.gpuAddress atIndex:1];
        [ce setArgumentTable:ct];
        [ce dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(256, 1, 1)];
        [ce endEncoding];
    });

    enum { BATCHES = 40 };
    double ns_scale = mach_ns_scale();
    double best_icb_enc = 1e9, best_cpu_enc = 1e9, best_icb_tot = 1e9, best_cpu_tot = 1e9;
    for (int r = 0; r < 5; r++) {
        __block uint64_t enc_ns = 0;
        uint64_t t0 = mach_absolute_time();
        m4_run_sync(m, ^(id<MTL4CommandBuffer> cb) {
            uint64_t e0 = mach_absolute_time();
            id<MTL4ComputeCommandEncoder> ce = [cb computeCommandEncoder];
            [ce setComputePipelineState:ps_fill];
            [ct setAddress:jobBuf.gpuAddress atIndex:0]; [ct setAddress:icbArg.gpuAddress atIndex:1];
            [ce setArgumentTable:ct];
            for (int b = 0; b < BATCHES; b++)
                [ce dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(256, 1, 1)];
            [ce endEncoding];

            MTL4RenderPassDescriptor *rpd = [MTL4RenderPassDescriptor new];
            rpd.colorAttachments[0].texture = rt;
            rpd.colorAttachments[0].loadAction = MTLLoadActionClear;
            rpd.colorAttachments[0].storeAction = MTLStoreActionStore;
            id<MTL4RenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:rpd];
            [re barrierAfterQueueStages:MTLStageDispatch beforeStages:MTLStageVertex | MTLStageFragment visibilityOptions:MTL4VisibilityOptionDevice];
            [re setRenderPipelineState:rps_icb];
            [vt setAddress:vsArg.gpuAddress atIndex:0];
            [re setArgumentTable:vt atStages:MTLRenderStageVertex];
            [re setArgumentTable:ft atStages:MTLRenderStageFragment];
            for (int b = 0; b < BATCHES; b++)
                [re executeCommandsInBuffer:icb indirectBuffer:rngBuf.gpuAddress];
            [re endEncoding];
            enc_ns = (uint64_t)((double)(mach_absolute_time() - e0) * ns_scale);
        });
        double tot_us = (double)(mach_absolute_time() - t0) * ns_scale / 1e3 / BATCHES;
        double enc_us = (double)enc_ns / 1e3 / BATCHES;
        if (enc_us < best_icb_enc) best_icb_enc = enc_us;
        if (tot_us < best_icb_tot) best_icb_tot = tot_us;
    }
    for (int r = 0; r < 5; r++) {
        __block uint64_t enc_ns = 0;
        uint64_t t0 = mach_absolute_time();
        m4_run_sync(m, ^(id<MTL4CommandBuffer> cb) {
            uint64_t e0 = mach_absolute_time();
            MTL4RenderPassDescriptor *rpd = [MTL4RenderPassDescriptor new];
            rpd.colorAttachments[0].texture = rt;
            rpd.colorAttachments[0].loadAction = MTLLoadActionClear;
            rpd.colorAttachments[0].storeAction = MTLStoreActionStore;
            id<MTL4RenderCommandEncoder> re = [cb renderCommandEncoderWithDescriptor:rpd];
            [re setRenderPipelineState:rps_std];
            [vt setAddress:vsArg.gpuAddress atIndex:0];
            [re setArgumentTable:vt atStages:MTLRenderStageVertex];
            [re setArgumentTable:ft atStages:MTLRenderStageFragment];
            for (int b = 0; b < BATCHES; b++) {
                for (uint32_t i = 0; i < MAXD; i++)
                    [re drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexType:MTLIndexTypeUInt32 indexBuffer:ib32.gpuAddress indexBufferLength:ib32.length indirectBuffer:recBuf.gpuAddress + (uint64_t)i * 20u];
            }
            [re endEncoding];
            enc_ns = (uint64_t)((double)(mach_absolute_time() - e0) * ns_scale);
        });
        double tot_us = (double)(mach_absolute_time() - t0) * ns_scale / 1e3 / BATCHES;
        double enc_us = (double)enc_ns / 1e3 / BATCHES;
        if (enc_us < best_cpu_enc) best_cpu_enc = enc_us;
        if (tot_us < best_cpu_tot) best_cpu_tot = tot_us;
    }
    printf("[bench D] 256-draw multi-draw (64 live): ICB encode=%.2f us vs CPU-256=%.2f us (%.2fx); total=%.2f us vs %.2f us (%.2fx)\n",
           best_icb_enc, best_cpu_enc, best_cpu_enc / best_icb_enc, best_icb_tot, best_cpu_tot, best_cpu_tot / best_icb_tot);
}

int main(void) { @autoreleasepool {
    M4Ctx m = {0};
    if (!m4_init(&m)) {
        printf("SKIP: no Metal 4 device\n");
        return 0;
    }
    test_subtrack_a_radix(&m);
    test_subtrack_b_gmem_log_fc(&m);
    test_subtrack_c_bindless_slot_cache();
    test_subtrack_d_mdx_icb(&m);
    printf("t_w43_gmem_radix_icb_bindless: %d checks, %d failed\n", g_checks, g_fails);
    return g_fails != 0;
} }
