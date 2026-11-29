// Indirect draw arguments clamped on the GPU (DM_NVN_IND_CLAMP, nvn_mtl.m icl_on / mdx_run, dm/gfx/msl/mdx.metal), adapted from S2Arm ef78c5a0c's t_nvn_icl (Apache-2.0).
// Part 1 runs the kernel mdx_mask alone on the GPU and compares its copies word by word against the rule worked by hand:
//   A the bad record S2Arm met (22,741,334 indices times 22,610,265 instances, past 2^28): its count becomes 0, counted, its job id kept
//   B count 1000 from index 100, an index buffer whose storage holds 600: cut to 500;  C a sane record (612 x 1, storage for 1023): copied as it is, not counted
//   D a first index (700) already past the storage (600): cut to 0;  E negative control: A with no clamp (st null, DM_NVN_IND_CLAMP=0's form) copies the bad record as it is
//   F an indirect-count multi-draw's draw 0 with count 0: zeros (the mask as before), not counted;  G an array draw (4 words, 3 x 1): as it is, the fifth word untouched
//   H an indirect mesh draw (words 0) keeps its {count, 1, 1} and object-function grid
// Part 2 replays NVN command buffers through nvn_mtl.m: plain DrawArraysIndirect / DrawElementsIndirect records the GPU writes earlier in the submission (a buffer copy), drawn after
// a full-screen green draw in the same pass. A sane record draws red; a record of more than 2^28 vertices draws nothing (green stays) and counts one clamp; an indexed record whose
// count runs past the pool's end draws the indices there are (red) and counts one; with DM_NVN_IND_CLAMP off a sane record draws red with no copy made
// Then an indirect-count multi-draw too large for the mask (counted_case): its 4 live draws, replayed as plain indirect draws, are copied together with no pass split
#import <Foundation/Foundation.h>
#define nvn_game_fps nvn_game_fps_mtl_default
#include "../nvn/nvn_mtl.m"
#include "t_mtl4.h"
#undef nvn_game_fps
#define g_ft g_ft_hle
#include "../nvn/hle_nvn.c"
#undef g_ft
uint64_t g_t0_ns;
void *front_metal_layer(void) { return NULL; }
module_t *module_of(const void *p) { (void)p; return NULL; }
module_t *g_mod;
int g_nmod;
void svc_thread_dump(void) {}
uint64_t now_ns(void) { return bp_now(); }

static int bad;
#define CK(c, ...) do { int ok_ = (c); printf("%s ", ok_ ? "ok    " : "FAILED"); printf(__VA_ARGS__); printf("\n"); if (!ok_) bad++; } while (0)

typedef struct { uint64_t rec, cnt, out, st; uint32_t i, words, id, pad; uint64_t lim; } mjob;   // as mdx.metal's struct mjob

static void kernel_cases(void) {
    NSError *e = nil;
    id<MTLLibrary> lib = host_msl_lib(g_dev, "mdx", &e);
    id<MTLFunction> f = [lib newFunctionWithName:@"mdx_mask"];
    id<MTLComputePipelineState> ps = f ? [g_dev newComputePipelineStateWithFunction:f error:&e] : nil;
    if (!ps) { CK(0, "mdx_mask pipeline: %s", e.localizedDescription.UTF8String); return; }
    enum { NJ = 8 };
    static const uint32_t rec[NJ][5] = {
        {22741334u, 22610265u, 22544732u, 22937947u, 22610265u},   // A
        {1000u, 1u, 100u, 0u, 0u},                                 // B
        {612u, 1u, 0u, 0u, 0u},                                    // C
        {10u, 1u, 700u, 0u, 0u},                                   // D
        {22741334u, 22610265u, 22544732u, 22937947u, 22610265u},   // E
        {9u, 1u, 0u, 0u, 0u},                                      // F
        {3u, 1u, 0u, 0u, 0u},                                      // G
        {2500u, 7u, 0u, 0u, 0u},                                   // H: {count, first}
    };
    id<MTLBuffer> rb = [g_dev newBufferWithBytes:rec length:sizeof rec options:MTLResourceStorageModeShared];
    id<MTLBuffer> ob = [g_dev newBufferWithLength:NJ * 32 options:MTLResourceStorageModeShared];
    id<MTLBuffer> sb = [g_dev newBufferWithLength:65 * 4 options:MTLResourceStorageModeShared];
    uint32_t zero = 0; id<MTLBuffer> cb = [g_dev newBufferWithBytes:&zero length:4 options:MTLResourceStorageModeShared];
    memset(ob.contents, 0xee, NJ * 32); memset(sb.contents, 0, 65 * 4);
    uint64_t r0 = rb.gpuAddress, o0 = ob.gpuAddress, s0 = sb.gpuAddress;
    mjob j[64] = {{0}};   // one threadgroup of 64, the rest padding (out 0)
    j[0] = (mjob){r0 + 0 * 20, 0, o0 + 0 * 32, s0, 0, 5, 7, 0, 0};
    j[1] = (mjob){r0 + 1 * 20, 0, o0 + 1 * 32, s0, 0, 5, 8, 0, 600};
    j[2] = (mjob){r0 + 2 * 20, 0, o0 + 2 * 32, s0, 0, 5, 9, 0, 1023};
    j[3] = (mjob){r0 + 3 * 20, 0, o0 + 3 * 32, s0, 0, 5, 10, 0, 600};
    j[4] = (mjob){r0 + 4 * 20, 0, o0 + 4 * 32, 0, 0, 5, 11, 0, 0};
    j[5] = (mjob){r0 + 5 * 20, cb.gpuAddress, o0 + 5 * 32, s0, 0, 5, 12, 0, 0};
    j[6] = (mjob){r0 + 6 * 20, 0, o0 + 6 * 32, s0, 0, 4, 13, 0, 0};
    j[7] = (mjob){r0 + 7 * 20, r0 + 7 * 20, o0 + 7 * 32, 0, 1024, 0, 14, 0, 0};
    id<MTLBuffer> jb = [g_dev newBufferWithBytes:j length:sizeof j options:MTLResourceStorageModeShared];
    id<MTLCommandQueue> q = [g_dev newCommandQueue]; id<MTLCommandBuffer> c = [q commandBuffer];
    id<MTLComputeCommandEncoder> ce = [c computeCommandEncoder];
    [ce setComputePipelineState:ps]; [ce setBuffer:jb offset:0 atIndex:0];
    [ce useResource:rb usage:MTLResourceUsageRead]; [ce useResource:cb usage:MTLResourceUsageRead];
    [ce useResource:ob usage:MTLResourceUsageWrite]; [ce useResource:sb usage:MTLResourceUsageRead | MTLResourceUsageWrite];
    [ce dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
    [ce endEncoding]; [c commit]; [c waitUntilCompleted];
    if (c.error) { CK(0, "kernel command buffer: %s", c.error.localizedDescription.UTF8String); return; }
    const uint32_t (*o)[8] = (const uint32_t (*)[8])ob.contents; const uint32_t *st = (const uint32_t *)sb.contents;
    CK(o[0][0] == 0 && o[0][1] == 22610265u && o[0][2] == 22544732u && o[0][3] == 22937947u && o[0][4] == 22610265u, "A bad record past 2^28 vertices: count 0, the rest copied (got %u)", o[0][0]);
    CK(o[1][0] == 500 && o[1][2] == 100, "B first 100, storage for 600: count 1000 cut to 500 (got %u)", o[1][0]);
    CK(!memcmp(o[2], rec[2], 20), "C a sane record copied as it is (got %u x %u)", o[2][0], o[2][1]);
    CK(o[3][0] == 0 && o[3][2] == 700, "D first index 700 past the storage: count 0 (got %u)", o[3][0]);
    CK(o[4][0] == 22741334u && o[4][1] == 22610265u, "E negative control, no clamp: the bad record copied as it is (got %u x %u)", o[4][0], o[4][1]);
    CK(o[5][0] == 0 && o[5][1] == 0 && o[5][4] == 0, "F multi-draw past its count 0: zeros");
    CK(!memcmp(o[6], rec[6], 16) && o[6][4] == 0xeeeeeeeeu, "G an array record's 4 words as they are, the fifth untouched");
    CK(o[7][0] == 2500 && o[7][1] == 1 && o[7][2] == 1 && o[7][4] == 3 && o[7][5] == 1 && o[7][6] == 1, "H indirect mesh draw: {2500, 1, 1}, object grid {3, 1, 1}");
    int seen7 = 0, seen8 = 0, seen10 = 0;
    for (int k = 1; k <= 3; k++) { seen7 |= st[k] == 7; seen8 |= st[k] == 8; seen10 |= st[k] == 10; }
    CK(st[0] == 3 && seen7 && seen8 && seen10, "clamps counted: A, B, D (got %u), their job ids {7, 8, 10} (got %u %u %u)", st[0], st[1], st[2], st[3]);
    // The kernel's cost: one dispatch of n jobs (the copies of n indirect draws) against the same dispatch of padding jobs, GPU time from the command buffer, best of 5 (the Mac this runs on)
    for (int n = 64; n <= 4096; n *= 8) {
        id<MTLBuffer> rbn = [g_dev newBufferWithLength:(NSUInteger)n * 20 options:MTLResourceStorageModeShared], obn = [g_dev newBufferWithLength:(NSUInteger)n * 32 options:MTLResourceStorageModeShared];
        id<MTLBuffer> jbn = [g_dev newBufferWithLength:(NSUInteger)n * sizeof(mjob) options:MTLResourceStorageModeShared];
        uint32_t *rr = rbn.contents; mjob *jj = jbn.contents;
        for (int k = 0; k < n; k++) { rr[5 * k] = 3000; rr[5 * k + 1] = 2; rr[5 * k + 2] = (uint32_t)k; jj[k] = (mjob){rbn.gpuAddress + 20 * (uint64_t)k, 0, obn.gpuAddress + 32 * (uint64_t)k, s0, 0, 5, (uint32_t)k, 0, 1u << 20}; }
        double best = 1e9, empty = 1e9;
        for (int r = 0; r < 10; r++) {   // odd runs: the same dispatch of padding jobs only (out 0), the command buffer's own GPU time
            if (r & 1) memset(jj, 0, (size_t)n * sizeof(mjob));
            else for (int k = 0; k < n; k++) jj[k] = (mjob){rbn.gpuAddress + 20 * (uint64_t)k, 0, obn.gpuAddress + 32 * (uint64_t)k, s0, 0, 5, (uint32_t)k, 0, 1u << 20};
            id<MTLCommandBuffer> cn = [q commandBuffer]; id<MTLComputeCommandEncoder> en = [cn computeCommandEncoder];
            [en setComputePipelineState:ps]; [en setBuffer:jbn offset:0 atIndex:0];
            [en useResource:rbn usage:MTLResourceUsageRead]; [en useResource:obn usage:MTLResourceUsageWrite]; [en useResource:sb usage:MTLResourceUsageRead | MTLResourceUsageWrite];
            [en dispatchThreadgroups:MTLSizeMake((NSUInteger)n / 64, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
            [en endEncoding]; [cn commit]; [cn waitUntilCompleted];
            double us = (cn.GPUEndTime - cn.GPUStartTime) * 1e6; double *m = r & 1 ? &empty : &best; if (us > 0 && us < *m) *m = us;
        }
        printf("info   mdx_mask with the clamp, %4d indirect draws: %.1f us GPU, %.1f us with padding jobs only (one command buffer each, best of 5)\n", n, best, empty);
    }
}

enum { PIXELS = 8, POOL = 64 * 1024 };
static _Alignas(16) uint8_t storage[16 * 1024];
static uint32_t icl_count(void) { return g_icl_st ? ((const uint32_t *)g_icl_st.contents)[0] : 0; }

// One submission: green over the target, then the record at rec_off (written on the GPU from rec_off + 1024 by a copy first) drawn red; indexed with its indices at ib_off
static void draw_case(const char *name, uint8_t *pool, prog_t *green, prog_t *red, int indexed, const uint32_t *rec, uint64_t ib_off, int want_red, uint32_t want_clamps, int want_copy) {
    uint64_t base = (uint64_t)(uintptr_t)pool, rec_off = 256;
    memset(pool + rec_off, 0, 20); memcpy(pool + rec_off + 1024, rec, 20);
    uint32_t *ix = (uint32_t *)(pool + ib_off); ix[0] = 0; ix[1] = 1; ix[2] = 2;
    NVNcommandBuffer cb = {0};
    CB(&cb)->cur = storage; CB(&cb)->end = storage + sizeof storage;
    h_nvnCommandBufferBeginRecording(&cb);
    h_nvnCommandBufferCopyBufferToBuffer(&cb, base + rec_off + 1024, base + rec_off, 20, 0);
    h_nvnCommandBufferBindProgram(&cb, (const NVNprogram *)green, 3);
    h_nvnCommandBufferDrawArrays(&cb, NVN_DRAW_PRIMITIVE_TRIANGLES, 0, 3);
    h_nvnCommandBufferBindProgram(&cb, (const NVNprogram *)red, 3);
    if (indexed) h_nvnCommandBufferDrawElementsIndirect(&cb, NVN_DRAW_PRIMITIVE_TRIANGLES, NVN_INDEX_TYPE_UNSIGNED_INT, base + ib_off, base + rec_off);
    else h_nvnCommandBufferDrawArraysIndirect(&cb, NVN_DRAW_PRIMITIVE_TRIANGLES, base + rec_off);
    uint64_t handle = (uintptr_t)nvn_rec_linear(h_nvnCommandBufferEndRecording(&cb), NULL);

    tex_t rt = {.magic = MAGIC('T', 'E', 'X', 0), .serial = nvn_new_serial()};
    rt.d = (nvn_texdesc){.target = NVN_TEXTURE_TARGET_2D, .format = NVN_FORMAT_RGBA8, .width = PIXELS, .height = PIXELS, .depth = 1, .levels = 1, .samples = 1};
    MTLTextureDescriptor *td = tex_desc(&rt, 0); td.storageMode = MTLStorageModeShared;
    id<MTLTexture> out = [g_dev newTextureWithDescriptor:td];
    res_add(out); mtl_tex_init(&rt); serial_put(rt.serial, out);
    uint8_t pixels[PIXELS * PIXELS * 4] = {0};
    [out replaceRegion:MTLRegionMake2D(0, 0, PIXELS, PIXELS) mipmapLevel:0 withBytes:pixels bytesPerRow:PIXELS * 4];
    state_reset(); memset(&R, 0, sizeof R);
    R.has_rt = 1; R.rt.n = 1; R.rt.color[0] = &rt;
    S.ds.dt = S.ds.dw = S.ds.st = 0; S.poly.cull = 0; S.color.blend_en = 0; S.chmask.mask = 0xffff;
    uint32_t c0 = icl_count(); uint64_t plain = g_icl_plain;
    mtl_sub_begin(); mtl_exec((const uint8_t *)(uintptr_t)handle);
    int done = mtl_wait(mtl_sub_commit(), 10000000000ull) && !mtl_last_commit_error();
    free((void *)(uintptr_t)handle);
    [out getBytes:pixels bytesPerRow:PIXELS * 4 fromRegion:MTLRegionMake2D(0, 0, PIXELS, PIXELS) mipmapLevel:0];
    const uint8_t *c = &pixels[((PIXELS / 2) * PIXELS + PIXELS / 2) * 4];
    int red_px = c[0] == 255 && c[1] == 0, green_px = c[0] == 0 && c[1] == 255;
    uint32_t clamps = icl_count() - c0; int copied = g_icl_plain != plain;
    CK(done && (want_red ? red_px : green_px) && clamps == want_clamps && copied == want_copy, "%-52s pixel=%u,%u clamps=%u copied=%d", name, c[0], c[1], clamps, copied);
    mtl_tex_release(&rt);
}

// An indirect-count multi-draw past the mask table (maximum 20,000 > MDX_SLOTS) replays its live draws as plain indirect draws (draw_multi, the count read once), after a green draw
// in the same pass: their records are copied in one compute pass, before the pass the first of them opens (the count's read drained the green one), not one copy per draw
// and a split of the open pass for each after the first (3 splits here before)
static void counted_case(const char *name, uint8_t *pool, prog_t *green, prog_t *red, uint64_t want_splits, uint64_t want_copies) {
    uint64_t base = (uint64_t)(uintptr_t)pool, cnt_off = 512, rec_off = 1024; enum { LIVE = 4, STRIDE = 16 };
    *(uint32_t *)(pool + cnt_off) = LIVE;
    for (int i = 0; i < LIVE; i++) { uint32_t r[4] = {3, 1, 0, 0}; memcpy(pool + rec_off + STRIDE * i, r, sizeof r); }
    NVNcommandBuffer cb = {0};
    CB(&cb)->cur = storage; CB(&cb)->end = storage + sizeof storage;
    h_nvnCommandBufferBeginRecording(&cb);
    h_nvnCommandBufferBindProgram(&cb, (const NVNprogram *)green, 3);
    h_nvnCommandBufferDrawArrays(&cb, NVN_DRAW_PRIMITIVE_TRIANGLES, 0, 3);
    h_nvnCommandBufferBindProgram(&cb, (const NVNprogram *)red, 3);
    h_nvnCommandBufferMultiDrawArraysIndirectCount(&cb, NVN_DRAW_PRIMITIVE_TRIANGLES, base + rec_off, base + cnt_off, 20000, STRIDE);
    uint64_t handle = (uintptr_t)nvn_rec_linear(h_nvnCommandBufferEndRecording(&cb), NULL);
    tex_t rt = {.magic = MAGIC('T', 'E', 'X', 0), .serial = nvn_new_serial()};
    rt.d = (nvn_texdesc){.target = NVN_TEXTURE_TARGET_2D, .format = NVN_FORMAT_RGBA8, .width = PIXELS, .height = PIXELS, .depth = 1, .levels = 1, .samples = 1};
    MTLTextureDescriptor *td = tex_desc(&rt, 0); td.storageMode = MTLStorageModeShared;
    id<MTLTexture> out = [g_dev newTextureWithDescriptor:td];
    res_add(out); mtl_tex_init(&rt); serial_put(rt.serial, out);
    uint8_t pixels[PIXELS * PIXELS * 4] = {0};
    [out replaceRegion:MTLRegionMake2D(0, 0, PIXELS, PIXELS) mipmapLevel:0 withBytes:pixels bytesPerRow:PIXELS * 4];
    state_reset(); memset(&R, 0, sizeof R);
    R.has_rt = 1; R.rt.n = 1; R.rt.color[0] = &rt;
    S.ds.dt = S.ds.dw = S.ds.st = 0; S.poly.cull = 0; S.color.blend_en = 0; S.chmask.mask = 0xffff;
    uint64_t splits = g_mdx_splits, plain = g_icl_plain, counted = g_md_counted_calls;
    mtl_sub_begin(); mtl_exec((const uint8_t *)(uintptr_t)handle);
    int done = mtl_wait(mtl_sub_commit(), 10000000000ull) && !mtl_last_commit_error();
    free((void *)(uintptr_t)handle);
    [out getBytes:pixels bytesPerRow:PIXELS * 4 fromRegion:MTLRegionMake2D(0, 0, PIXELS, PIXELS) mipmapLevel:0];
    const uint8_t *c = &pixels[((PIXELS / 2) * PIXELS + PIXELS / 2) * 4];
    uint64_t sp = g_mdx_splits - splits, cp = g_icl_plain - plain;
    CK(done && c[0] == 255 && c[1] == 0 && g_md_counted_calls == counted + 1 && sp == want_splits && cp == want_copies, "%-52s pixel=%u,%u splits=%llu copies=%llu",
       name, c[0], c[1], (unsigned long long)sp, (unsigned long long)cp);
    mtl_tex_release(&rt);
}

int main(void) {
    @autoreleasepool {
        mtl_init();
        kernel_cases();
        NSError *err = nil;
        id<MTLLibrary> lib = t4_lib(@"#include <metal_stdlib>\nusing namespace metal;\n"
                                     "vertex float4 v(uint i [[vertex_id]]){const float2 p[3]={float2(-1,-1),float2(3,-1),float2(-1,3)};return float4(p[i%3],0,1);}\n"
                                     "fragment float4 g(){return float4(0,1,0,1);}\nfragment float4 r(){return float4(1,0,0,1);}\n", nil, &err);
        if (!lib) { fprintf(stderr, "%s\n", err.localizedDescription.UTF8String); return 2; }
        uint8_t *pool = mmap(NULL, POOL, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
        if (pool == MAP_FAILED) return 2;
        NVNmemoryPool physical;
        pool_builder_t builder = {.mem = pool, .size = POOL, .flags = 0x24};
        if (!h_nvnMemoryPoolInitialize(&physical, (const NVNmemoryPoolBuilder *)&builder)) return 2;
        prog_t pg[2]; const char *frag[2] = {"g", "r"};
        for (int k = 0; k < 2; k++) {
            NvProg *pr = [NvProg new];
            pr->sh[0] = [NvShader new]; pr->sh[1] = [NvShader new];
            pr->sh[0]->fn = t4_fn(lib, @"v"); pr->sh[1]->fn = t4_fn(lib, @(frag[k]));
            pr->sh[1]->stage = 1; pr->sh[1]->rf.color_known = 1; pr->sh[1]->rf.color_mask = 1;
            pg[k] = (prog_t){.serial = nvn_new_serial()}; serial_put(pg[k].serial, pr);
        }
        const uint32_t sane_arr[5] = {3, 1, 0, 0, 0}, huge_arr[5] = {1u << 15, 1u << 14, 0, 0, 0};   // 2^29 vertices
        const uint32_t sane_idx[5] = {3, 1, 0, 0, 0}, past_idx[5] = {100000, 1, 0, 0, 0};              // 100,000 indices from 3 left at the pool's end
        draw_case("arrays, sane record: red", pool, &pg[0], &pg[1], 0, sane_arr, 4096, 1, 0, 1);
        draw_case("arrays, 2^29 vertices: nothing drawn, one clamp", pool, &pg[0], &pg[1], 0, huge_arr, 4096, 0, 1, 1);
        draw_case("indexed, sane record: red", pool, &pg[0], &pg[1], 1, sane_idx, 4096, 1, 0, 1);
        draw_case("indexed, count past the pool's end: cut, red", pool, &pg[0], &pg[1], 1, past_idx, POOL - 12, 1, 1, 1);
        uint64_t total = g_icl_total; icl_report(1);
        CK(g_icl_total == total + 2, "icl_report: the two clamps reported (%llu in all)", (unsigned long long)g_icl_total);
        counted_case("counted multi-draw, 4 live: one copy, no split", pool, &pg[0], &pg[1], 0, 4);
        g_icl_on = 0;
        counted_case("off: counted multi-draw, 4 live: no copy, no split", pool, &pg[0], &pg[1], 0, 0);
        draw_case("off: arrays, sane record: red, no copy", pool, &pg[0], &pg[1], 0, sane_arr, 4096, 1, 0, 0);
        draw_case("off: indexed, sane record: red, no copy", pool, &pg[0], &pg[1], 1, sane_idx, 4096, 1, 0, 0);
        for (int k = 0; k < 2; k++) serial_del(pg[k].serial);
        h_nvnMemoryPoolFinalize(&physical);
        mtl_drain();
        munmap(pool, POOL);
    }
    printf(bad ? "t_ind_clamp: %d FAILED\n" : "t_ind_clamp: all passed\n", bad);
    return bad != 0;
}
