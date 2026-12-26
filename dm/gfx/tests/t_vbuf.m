// Real Metal readback: cached stream bindings survive helper overwrites, encoder/submit changes and pool replacement. The fragment table skips unchanged addresses the same way (g_ft_addr).
// Byte-aligned streams preserve their bytes and GPU write ordering (Arkham Knight's Scaleform streams sit at addresses 2 mod 4).
// A draw that reads past a stream's bound size reads zeros there, not the pool's next bytes (Super Mario Odyssey's 9-vertex draw from a 3-vertex stream).
// A stream in no memory pool skips the draw, and with DM_NVN_DRAW_SKIP_LR its line names the pools around it (ds_note, pool_near_text).
#include "../nvn/nvn_mtl.m"
#include "t_mtl4.h"
uint64_t g_t0_ns;
int dm_guest_as_contains(uintptr_t address) { (void)address; return 0; }   // Tests use host-thread stacks.
void *front_metal_layer(void) { return NULL; }
module_t *module_of(const void *p) { (void)p; return NULL; }
module_t *g_mod; int g_nmod;
void svc_thread_dump(void) {}
uint64_t now_ns(void) { return bp_now(); }
static int checks, failed;
#define EXPECT(name, want, got) do { uint64_t w = (want), g = (got); checks++; if (w != g) { fprintf(stderr, "%s: expected %llu, got %llu\n", name, (unsigned long long)w, (unsigned long long)g); failed++; } } while (0)

static id<MTLRenderPipelineState> pipeline(NSString *fn) {   // v: the first word of streams 0, 14, 15 and the zero buffer; w: words 0, 3, 6 and 8 of stream 0 (vertices 0-2 of 12 bytes)
    NSError *err = nil;
    id<MTLLibrary> lib = t4_lib(@"#include <metal_stdlib>\nusing namespace metal;\n"
        "vertex void v(const device uint *a[[buffer(16)]], const device uint *b[[buffer(14)]],"
        "const device uint *c[[buffer(15)]], const device uint *z[[buffer(30)]], device uint4 *o[[buffer(8)]])"
        "{ *o=uint4(*a,*b,*c,*z); }\n"
        "vertex void w(const device uint *a[[buffer(16)]], device uint4 *o[[buffer(8)]]) { *o=uint4(a[0],a[3],a[6],a[8]); }", nil, &err);
    if (!lib) { fprintf(stderr, "%s\n", err.localizedDescription.UTF8String); abort(); }
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = t4_fn(lib, fn); d.rasterizationEnabled = NO;
    id<MTLRenderPipelineState> ps = t4_rps(d, &err);
    if (!ps) { fprintf(stderr, "%s\n", err.localizedDescription.UTF8String); abort(); }
    return ps;
}
static id<MTLRenderPipelineState> frag_pipeline(void) {   // one point at the 1x1 pass's pixel: its fragment copies the word at fragment slot 3 to fragment slot 8
    NSError *err = nil;
    id<MTLLibrary> lib = t4_lib(@"#include <metal_stdlib>\nusing namespace metal;\n"
        "struct P { float4 p [[position]]; float s [[point_size]]; };\n"
        "vertex P pv() { P o; o.p = float4(0, 0, 0, 1); o.s = 1; return o; }\n"
        "fragment void pf(const device uint *a[[buffer(3)]], device uint4 *o[[buffer(8)]]) { *o = uint4(*a, 0, 0, 0); }", nil, &err);
    if (!lib) { fprintf(stderr, "%s\n", err.localizedDescription.UTF8String); abort(); }
    MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
    d.vertexFunction = t4_fn(lib, @"pv"); d.fragmentFunction = t4_fn(lib, @"pf"); d.rasterSampleCount = 1;
    id<MTLRenderPipelineState> ps = t4_rps(d, &err);
    if (!ps) { fprintf(stderr, "%s\n", err.localizedDescription.UTF8String); abort(); }
    return ps;
}
static id<MTL4RenderCommandEncoder> encoder_prepared(id<MTLRenderPipelineState> ps) {   // after the caller's vbuf_prepare
    ubd_land_compute();
    if (g_blit) { enc_b_end(g_blit); g_blit = nil; }
    MTL4RenderPassDescriptor *d = [MTL4RenderPassDescriptor new];
    d.renderTargetWidth = d.renderTargetHeight = d.defaultRasterSampleCount = 1;
    id<MTL4RenderCommandEncoder> en = enc_r_begin(d); enc_r_pso(en, ps); return en;
}
static id<MTL4RenderCommandEncoder> encoder(id<MTLRenderPipelineState> ps) { vbuf_prepare(NULL, NULL, NULL); return encoder_prepared(ps); }
static void capture(id<MTL4RenderCommandEncoder> en, id<MTLBuffer> out, unsigned row) {
    enc_r_vbuf(en, TF_SLOT, out.gpuAddress + row * 16); enc_r_draw(en, MTLPrimitiveTypePoint, 0, 1);
}
static void finish(void) {
    EXPECT("submission completed", 1, mtl_wait(mtl_sub_commit(), 5000000000ull));
    EXPECT("no GPU error", 0, mtl_last_commit_error());
}
int main(void) { @autoreleasepool {
    mtl_init(); id<MTLRenderPipelineState> ps = pipeline(@"v"), tail = pipeline(@"w");
    size_t size = (size_t)getpagesize(); uint32_t *mem;
    if (posix_memalign((void **)&mem, size, size)) abort();
    memset(mem, 0, size); mem[0] = 11; mem[1] = 22; mem[2] = 33; mem[3] = 99;
    mtl_pool_add(mem, size);
    uint8_t *ub = (uint8_t *)mem + 64; uint32_t want = 0x87654321u; memcpy(ub + 2, &want, 4); ub[0] = 0x11; ub[1] = 0x22; ub[6] = 0x33; ub[7] = 0x44;
    uint8_t *producer = (uint8_t *)mem + 128; uint32_t changed = 0x12345678u; memcpy(producer, ub, 8); memcpy(producer + 2, &changed, 4);
    id<MTLBuffer> out = [g_dev newBufferWithLength:16 * 32 options:MTLResourceStorageModeShared]; res_add(out);
    state_reset();
    // Exercise the compact record through the production dispatcher before the
    // existing shader reads each stream. Its public state remains a full range.
    struct { op_hdr h; p_bind_vbuf1 b; } bindings[4] = {
        {{OP_BIND_VBUF1,24},{0,4,(uint64_t)mem}},
        {{OP_BIND_VBUF1,24},{14,4,(uint64_t)(mem+1)}},
        {{OP_BIND_VBUF1,24},{15,4,(uint64_t)(mem+2)}},
        {{OP_END,8},{0}}
    };
    uint64_t other, off; void *mb; mtl_gpu_addr((uint64_t)(mem + 3), 1, &mb, &off, &other);
    mtl_sub_begin(); mtl_exec((const uint8_t *)bindings);
    EXPECT("compact vertex replay restores first full range",1,S.vbuf[0].address==(uint64_t)mem&&S.vbuf[0].size==4);
    EXPECT("compact vertex replay restores high stream range",1,S.vbuf[15].address==(uint64_t)(mem+2)&&S.vbuf[15].size==4);
    id<MTL4RenderCommandEncoder> en = encoder(ps);
    bind_vbufs(en, NULL, NULL, NULL); capture(en, out, 0);
    uint64_t resolves = g_vbuf_resolve, sets = g_vbuf_set;
    for (int i = 0; i < 1000; i++) bind_vbufs(en, NULL, NULL, NULL);
    EXPECT("unchanged streams avoid lookups", g_vbuf_cache ? 0 : 3000, g_vbuf_resolve - resolves);
    EXPECT("unchanged table avoids writes", g_vbuf_cache ? 0 : 4000, g_vbuf_set - sets);
    capture(en, out, 1);
    // A converted stream changes the real table, even though the guest stream address is unchanged.
    enc_r_vbuf(en, VB_SLOT(0), other); capture(en, out, 2);
    bind_vbufs(en, NULL, NULL, NULL); capture(en, out, 3);
    // All vertex table writers must participate, including argument-buffer writes.
    enc_r_args(en, MTLRenderStageVertex, other, VB_SLOT(14)); bind_vbufs(en, NULL, NULL, NULL); capture(en, out, 4);
    enc_r_end(en);
    en = encoder(ps); bind_vbufs(en, NULL, NULL, NULL); capture(en, out, 5); enc_r_end(en); finish();
    mtl_sub_begin(); en = encoder(ps);
    S.vbuf[0].address = (uint64_t)(mem + 3); g_vbuf_state_gen++; bind_vbufs(en, NULL, NULL, NULL); capture(en, out, 6); enc_r_end(en); finish();
    // The same guest address can acquire a new Metal GPU address. Hold the old buffer to prevent address recycling.
    id<MTLBuffer> old = (__bridge id<MTLBuffer>)mb;
    mtl_pool_del(mem); mtl_pool_add(mem, size);
    uint64_t newgpu; mtl_gpu_addr((uint64_t)(mem + 3), 1, &mb, &off, &newgpu);
    EXPECT("replacement buffer has a different GPU address", 1, old.gpuAddress + 12 != newgpu);
    mtl_sub_begin(); en = encoder(ps); resolves = g_vbuf_resolve;
    bind_vbufs(en, NULL, NULL, NULL); EXPECT("pool replacement resolves all streams", 3, g_vbuf_resolve - resolves);
    EXPECT("replacement address bound", newgpu, g_vt_addr[VB_SLOT(0)]);
    capture(en, out, 7); enc_r_end(en); finish();
    mtl_sub_begin(); S.vbuf[0].address = (uint64_t)(ub + 2); S.vbuf[0].size = 6; g_vbuf_state_gen++;
    uint64_t copies = g_vbuf_copies, copy_bytes = g_vbuf_copy_bytes; en = encoder(ps);
    bind_vbufs(en, NULL, NULL, NULL); bind_vbufs(en, NULL, NULL, NULL); capture(en, out, 8); enc_r_end(en);
    EXPECT("unchanged unaligned binding reuses one copy", 1, g_vbuf_copies - copies);
    EXPECT("unaligned stream copy size", 6, g_vbuf_copy_bytes - copy_bytes);
    mtl_sub_copy((uint64_t)producer, (uint64_t)ub, 8);
    en = encoder(ps); bind_vbufs(en, NULL, NULL, NULL); capture(en, out, 9); enc_r_end(en); finish();
    EXPECT("unaligned stream readback", want, ((const uint32_t *)out.contents)[8 * 4]);
    EXPECT("unaligned stream refreshed after GPU write", changed, ((const uint32_t *)out.contents)[9 * 4]);
    memcpy(producer + 2, &want, 4);
    mtl_sub_begin(); mtl_sub_copy((uint64_t)producer, (uint64_t)ub, 8);
    en = encoder(ps); bind_vbufs(en, NULL, NULL, NULL); capture(en, out, 10); enc_r_end(en); finish();
    EXPECT("unaligned stream reads queued GPU write", want, ((const uint32_t *)out.contents)[10 * 4]);
    // A pool remap at the same guest address invalidates the snapshot even within one submission.
    mtl_sub_begin(); en = encoder(ps); bind_vbufs(en, NULL, NULL, NULL); capture(en, out, 11); enc_r_end(en);
    copies = g_vbuf_copies; mtl_pool_del(mem); mtl_pool_add(mem, size);
    en = encoder(ps); bind_vbufs(en, NULL, NULL, NULL); capture(en, out, 12); enc_r_end(en); finish();
    EXPECT("unaligned pool replacement makes a new copy", 1, g_vbuf_copies - copies);
    EXPECT("unaligned pool replacement readback", want, ((const uint32_t *)out.contents)[12 * 4]);
    // Every nonzero residue, a short odd-sized range, and a source write between two uses of the same binding.
    for (unsigned residue = 1; residue < 4; residue++) {
        uint32_t value = 0x76543210u + residue; memcpy(producer + residue, &value, 4);
        S.vbuf[0].address = (uint64_t)(ub + residue); S.vbuf[0].size = 5; g_vbuf_state_gen++;
        mtl_sub_begin(); mtl_sub_copy((uint64_t)producer, (uint64_t)ub, 8);
        en = encoder(ps); bind_vbufs(en, NULL, NULL, NULL); capture(en, out, 12 + residue); enc_r_end(en); finish();
        EXPECT("byte-aligned GPU copy readback", value, ((const uint32_t *)out.contents)[(12 + residue) * 4]);
    }
    // Inline updates may still be deferred when the next draw needs their bytes as vertices.
    changed = 0xa1b2c3d4u; memcpy(producer + 3, &changed, 4);
    mtl_sub_begin(); mtl_sub_update(producer, (uint64_t)ub, 8);
    en = encoder(ps); bind_vbufs(en, NULL, NULL, NULL); capture(en, out, 16); enc_r_end(en); finish();
    EXPECT("unaligned stream reads deferred update", changed, ((const uint32_t *)out.contents)[16 * 4]);
    mtl_sub_begin(); mtl_sub_fill((uint64_t)ub, 8, 0x6d6d6d6du);
    en = encoder(ps); bind_vbufs(en, NULL, NULL, NULL); capture(en, out, 17); enc_r_end(en); finish();
    EXPECT("unaligned stream reads GPU fill", 0x6d6d6d6du, ((const uint32_t *)out.contents)[17 * 4]);
    // Begin the consumer without a CPU wait for the producer submission.
    mtl_sub_begin(); mtl_sub_copy((uint64_t)producer, (uint64_t)ub, 8); uint64_t prior = mtl_sub_commit();
    mtl_sub_begin(); en = encoder(ps); bind_vbufs(en, NULL, NULL, NULL); capture(en, out, 18); enc_r_end(en); finish();
    EXPECT("producer submission completed", 1, mtl_wait(prior, 5000000000ull));
    EXPECT("unaligned stream reads preceding submission", changed, ((const uint32_t *)out.contents)[18 * 4]);
    // A real vertex shader writes the source; storage writes are tracked separately from copy/update/fill ranges.
    S.vbuf[0].address = (uint64_t)(mem + 3); S.vbuf[0].size = 4; g_vbuf_state_gen++;
    uint64_t ubgpu; mtl_gpu_addr((uint64_t)ub, 16, &mb, &off, &ubgpu);
    mtl_sub_begin(); en = encoder(ps); bind_vbufs(en, NULL, NULL, NULL); enc_r_vbuf(en, TF_SLOT, ubgpu); enc_r_draw(en, MTLPrimitiveTypePoint, 0, 1); enc_r_end(en);
    sbw_note((uint64_t)ub, 16, SBW_GPU);
    S.vbuf[0].address = (uint64_t)(ub + 2); S.vbuf[0].size = 6; g_vbuf_state_gen++;
    en = encoder(ps); bind_vbufs(en, NULL, NULL, NULL); capture(en, out, 19); enc_r_end(en); finish();
    EXPECT("unaligned stream reads shader write", 22u << 16, ((const uint32_t *)out.contents)[19 * 4]);
    mtl_sub_begin(); en = encoder(ps); bind_vbufs(en, NULL, NULL, NULL); capture(en, out, 20); enc_r_end(en); copies = g_vbuf_copies;
    mtl_sub_update(producer, (uint64_t)mem + 256, 8);
    en = encoder(ps); bind_vbufs(en, NULL, NULL, NULL); capture(en, out, 21); enc_r_end(en); finish();
    EXPECT("unrelated uniform update reuses vertex copy", copies, g_vbuf_copies);
    EXPECT("reused unaligned stream readback", 22u << 16, ((const uint32_t *)out.contents)[21 * 4]);
    S.vbuf[0].address = (uint64_t)(mem + 3); S.vbuf[0].size = 4; g_vbuf_state_gen++;
    const uint32_t *pixels = out.contents;
    for (int row = 0; row < 8; row++) {
        EXPECT("stream 0 readback", row == 2 || row >= 6 ? 99 : 11, pixels[row * 4]);
        EXPECT("stream 14 readback", 22, pixels[row * 4 + 1]);
        EXPECT("stream 15 readback", 33, pixels[row * 4 + 2]);
        EXPECT("zero buffer readback", 0, pixels[row * 4 + 3]);
    }
    // A 3-vertex draw of 12-byte RGB32F elements from a stream bound with 12 bytes: vertices 1 and 2 read zeros, though the pool holds other words there,
    // through the vertex table and the pulling layout alike; a draw inside the range binds the stream itself
    uint32_t *tri = mem + 128; for (int i = 0; i < 9; i++) tri[i] = 0x1000u + (uint32_t)i;
    nvn_refl rf; memset(&rf, 0, sizeof rf); rf.nv = 1; rf.v[0].nvn = 0;
    S.nattr = 1; S.attr[0] = (va_st){.fmt = 0x22, .offset = 0, .stream = 0}; S.stream[0].stride = 12; S.stream[0].divisor = 0;
    S.vbuf[0].address = (uint64_t)tri; S.vbuf[0].size = 12; pso_vert_dirty(); g_vbuf_state_gen++;
    p_draw dw = {.prim = 4, .first = 0, .count = 3, .instances = 1};
    uint64_t absent_last = 99;
    EXPECT("stream 16 has no known vertex range", 0, vstream_last(16, &dw, NULL, &absent_last));
    EXPECT("negative stream has no known vertex range", 0, vstream_last(-1, &dw, NULL, &absent_last));
    EXPECT("an absent stream leaves the range unknown", 99, absent_last);
    mtl_sub_begin(); copies = g_vbuf_copies; vbuf_prepare(&rf, &dw, NULL);
    EXPECT("bytes the draw reads past the bound size", 36, g_vbuf_need[0]);
    en = encoder_prepared(tail); bind_vbufs(en, NULL, NULL, NULL); capture(en, out, 22);
    pull_layout L; pull_layout_fill(&L, &rf, &dw, NULL);
    EXPECT("pulling layout reads the padded copy", g_vt_addr[VB_SLOT(0)] & ~3ull, L.s[0].base);
    enc_r_end(en); finish();
    EXPECT("padded stream copied once", 1, g_vbuf_copies - copies);
    EXPECT("vertex 0 inside the bound range", 0x1000u, ((const uint32_t *)out.contents)[22 * 4]);
    EXPECT("vertex 1 past the bound range reads zero", 0, ((const uint32_t *)out.contents)[22 * 4 + 1]);
    EXPECT("vertex 2 past the bound range reads zero", 0, ((const uint32_t *)out.contents)[22 * 4 + 2]);
    EXPECT("vertex 2's last word reads zero", 0, ((const uint32_t *)out.contents)[22 * 4 + 3]);
    dw.count = 1; mtl_sub_begin(); copies = g_vbuf_copies; vbuf_prepare(&rf, &dw, NULL);
    EXPECT("a draw inside the bound range needs no copy", 0, g_vbuf_need[0]);
    en = encoder_prepared(tail); bind_vbufs(en, NULL, NULL, NULL); capture(en, out, 23); enc_r_end(en); finish();
    EXPECT("in-range stream bound as it is", 0, g_vbuf_copies - copies);
    EXPECT("in-range stream reads the pool", 0x1003u, ((const uint32_t *)out.contents)[23 * 4 + 1]);
    S.stream[0].divisor = 1; pso_vert_dirty(); p_draw inst = {.prim = 4, .first = 0, .count = 1, .instances = 2, .base_instance = 1};
    vbuf_prepare(&rf, &inst, NULL); EXPECT("per-instance stream: base instance + last instance", 36, g_vbuf_need[0]);
    p_draw_idx ix = {.prim = 4, .itype = 1, .count = 3, .instances = 2, .base_instance = 0, .ibuf = (uint64_t)mem};
    vbuf_prepare(&rf, NULL, &ix); EXPECT("indexed draw: per-instance stream bounded", 24, g_vbuf_need[0]);
    S.stream[0].divisor = 0; pso_vert_dirty(); vbuf_prepare(&rf, NULL, &ix); EXPECT("indexed draw: per-vertex stream not scanned", 0, g_vbuf_need[0]);
    dw.count = 3; dw.ind = (uint64_t)mem; vbuf_prepare(&rf, &dw, NULL); EXPECT("indirect draw: not known on the CPU", 0, g_vbuf_need[0]);
    S.stream[0].stride = 0; dw.ind = 0; S.vbuf[0].size = 8; pso_vert_dirty(); g_vbuf_state_gen++; vbuf_prepare(&rf, &dw, NULL); EXPECT("stride 0: one element", 12, g_vbuf_need[0]);
    // A stream bound with size 0 at an unaligned address: no bytes to align, so no copy and no red line while nothing reads it; a draw that reads it gets zeros
    S.nattr = 0; S.vbuf[0] = (NVNbufferRange){1, 0}; pso_vert_dirty(); g_vbuf_state_gen++; unsigned reds = g_red_once[120];
    mtl_sub_begin(); copies = g_vbuf_copies; vbuf_prepare(NULL, NULL, NULL);
    en = encoder_prepared(tail); bind_vbufs(en, NULL, NULL, NULL); enc_r_end(en); finish();
    EXPECT("an unread empty stream is not copied", 0, g_vbuf_copies - copies);
    EXPECT("an unread empty stream logs no red line", reds, g_red_once[120]);
    S.nattr = 1; S.stream[0].stride = 12; S.vbuf[0] = (NVNbufferRange){(uint64_t)tri + 1, 0}; pso_vert_dirty(); g_vbuf_state_gen++; dw.count = 3;
    mtl_sub_begin(); copies = g_vbuf_copies; vbuf_prepare(&rf, &dw, NULL);
    EXPECT("a draw reads past an empty stream", 36, g_vbuf_need[0]);
    en = encoder_prepared(tail); bind_vbufs(en, NULL, NULL, NULL); capture(en, out, 24); enc_r_end(en); finish();
    EXPECT("the read empty stream is copied once", 1, g_vbuf_copies - copies);
    for (int i = 0; i < 4; i++) EXPECT("the read empty stream reads zero", 0, ((const uint32_t *)out.contents)[24 * 4 + i]);
    // A stream bound from an offset inside a buffer with the buffer's whole size (Snowdrop; upstream NXNative c96c45e9b, 79555b676): a draw within the mapped prefix binds it, a larger
    // or unknown one does not; a direct indexed draw proves its prefix from its indices and base vertex, not with pending writes over them or a negative index
    uint32_t *pool_tail = (uint32_t *)((uint8_t *)mem + size - 16);
    *pool_tail = 0x5a17c0deu;
    S.nattr = 1; S.attr[0] = (va_st){.fmt = 0x0a, .stream = 0}; S.stream[0].stride = 4;
    S.vbuf[0] = (NVNbufferRange){(uint64_t)pool_tail, 4}; pso_vert_dirty(); g_vbuf_state_gen++;
    p_draw short_draw = {.first = 0, .count = 1, .instances = 1};
    mtl_sub_begin(); vbuf_prepare(&rf, &short_draw, NULL); en = encoder_prepared(ps);
    EXPECT("cache a fully mapped short binding", (uint64_t)-1, (uint64_t)bind_vbufs(en, &rf, &short_draw, NULL));
    S.vbuf[0].size = 32; g_vbuf_state_gen++;
    p_draw_idx indexed = {.prim = 4, .itype = 1, .count = 3, .instances = 1, .base_vertex = 1, .ibuf = (uint64_t)(ub + 16)};
    uint16_t indices[] = {0, 2, 1};
    memcpy((void *)indexed.ibuf, indices, sizeof indices);
    indexed.ind = (uint64_t)mem;
    EXPECT("an indirect draw falls back to the pool's mapped prefix", (uint64_t)-1, (uint64_t)bind_vbufs(en, &rf, NULL, &indexed));
    EXPECT("indirect prefix length is remaining pool tail", 16, g_vbuf_prefix_bytes[0]);
    indexed.ind = 0;
    EXPECT("a direct draw can bind the mapped prefix", (uint64_t)-1, (uint64_t)bind_vbufs(en, &rf, &short_draw, NULL));
    EXPECT("format conversion uses the mapped prefix", 1, g_vbuf_prefix_mask);
    EXPECT("format conversion can read one vertex", 4, g_vbuf_prefix_bytes[0]);
    pull_layout_fill(&L, &rf, &short_draw, NULL);
    EXPECT("pulling can also bind the prefix", g_vt_addr[VB_SLOT(0)], L.s[0].base);
    capture(en, out, 25);
    short_draw.count = 5;
    EXPECT("a draw that reaches beyond the pool is rejected", 0, bind_vbufs(en, &rf, &short_draw, NULL));
    EXPECT("the next draw cannot reuse the mapped prefix", 0, g_vbuf_prefix_mask);
    pull_layout_fill(&L, &rf, &short_draw, NULL);
    EXPECT("pulling also rejects an out-of-pool fetch", 0, L.s[0].base);
    EXPECT("direct indexed draw can bind the mapped prefix", (uint64_t)-1, (uint64_t)bind_vbufs(en, &rf, NULL, &indexed));
    EXPECT("indexed prefix includes the largest index plus base vertex", 16, g_vbuf_prefix_bytes[0]);
    pull_layout_fill(&L, &rf, NULL, &indexed);
    EXPECT("indexed pulling can bind the same prefix", g_vt_addr[VB_SLOT(0)], L.s[0].base);
    indexed.base_vertex = 2;
    EXPECT("indexed draw that reaches beyond the pool is rejected", 0, bind_vbufs(en, &rf, NULL, &indexed));
    indexed.base_vertex = -1;
    EXPECT("negative effective index cannot prove a prefix", 0, bind_vbufs(en, &rf, NULL, &indexed));
    indexed.base_vertex = 1;
    pend_add(indexed.ibuf, sizeof indices, 2);
    EXPECT("pending index copy falls back to the pool's mapped prefix", (uint64_t)-1, (uint64_t)bind_vbufs(en, &rf, NULL, &indexed));
    pull_layout_fill(&L, &rf, NULL, &indexed);
    EXPECT("indexed pulling also binds the pool's mapped prefix under pending indices", g_vt_addr[VB_SLOT(0)], L.s[0].base);
    enc_r_end(en); finish();
    EXPECT("mapped prefix reads its vertex", *pool_tail, ((const uint32_t *)out.contents)[25 * 4]);
    S.vbuf[0] = (NVNbufferRange){(uint64_t)tri, 8};
    S.nattr = 0; S.stream[0].stride = 0; pso_vert_dirty(); g_vbuf_state_gen++; vbuf_prepare(NULL, NULL, NULL);
    // A stream at an address in no memory pool: reported when the vertex shader reads it (the draw is skipped), not when only a stale stream holds it; the other streams the
    // shader reads are still bound
    {
        static uint32_t outside[16];   // never added as a pool
        S.nattr = 2; S.attr[0] = (va_st){.fmt = 1, .offset = 0, .stream = 5}; S.vbuf[5] = (NVNbufferRange){(uint64_t)outside, sizeof outside};
        S.attr[1] = (va_st){.fmt = 0x0a, .offset = 0, .stream = 0}; rf.nv = 2; rf.v[1].nvn = 1; pso_vert_dirty(); g_vbuf_state_gen++;   // a second input, from stream 0
        mtl_sub_begin(); en = encoder_prepared(tail);
        g_vt_valid &= ~(1u << VB_SLOT(0));
        EXPECT("a read stream in no pool is reported", 5, bind_vbufs(en, &rf, NULL, NULL));
        EXPECT("the other streams the shader reads are still bound", 1, (g_vt_valid >> VB_SLOT(0) & 1) && g_vt_addr[VB_SLOT(0)] != 0);
        rf.nv = 1; S.nattr = 1;
        S.attr[0].stream = 0; pso_vert_dirty();
        EXPECT("an unread stream in no pool is not", (uint64_t)-1, (uint64_t)bind_vbufs(en, &rf, NULL, NULL));
        EXPECT("without the shader's inputs nothing is reported", (uint64_t)-1, (uint64_t)bind_vbufs(en, NULL, NULL, NULL));
        // DM_NVN_DRAW_SKIP_LR (ds_note): off by default no line; on, one line with the pools around the address, at most DS_LINES
        unsetenv("DM_NVN_DRAW_SKIP_LR"); g_ds_on = -1; g_ds_lines = 0; ds_note("a vertex stream's buffer", (uint64_t)outside);
        EXPECT("a skipped draw's line: off by default", 0, g_ds_lines);
        setenv("DM_NVN_DRAW_SKIP_LR", "1", 1); g_ds_on = -1;
        for (int i = 0; i < DS_LINES + 4; i++) ds_note("a vertex stream's buffer", (uint64_t)outside);
        EXPECT("a skipped draw's line: on, at most DS_LINES", DS_LINES, g_ds_lines);
        { char pn[192]; pool_near_text((uint64_t)outside, pn, sizeof pn); printf("  pools near a skipped draw's buffer: %s\n", pn);
          EXPECT("the pools around it named", 1, strstr(pn, " pools") && (strstr(pn, "nearest below") || strstr(pn, ", above "))); }
        unsetenv("DM_NVN_DRAW_SKIP_LR"); g_ds_on = -1;
        enc_r_end(en); finish();
        S.vbuf[5] = (NVNbufferRange){0, 0}; S.attr[0] = S.attr[1] = (va_st){0}; S.nattr = 0; pso_vert_dirty(); g_vbuf_state_gen++;
    }
    // Only the streams the vertex shader's inputs read are looked up, bound (bind_vbufs) and laid out (pull_layout_fill): a stream an earlier mesh left bound costs a draw
    // nothing and leaves its table slot alone (Donkey Kong Bananza kept 14 of 16 bound). With no shader given every bound stream is still bound and laid out
    {
        NVNbufferRange keep[16]; memcpy(keep, S.vbuf, sizeof keep); memset(S.vbuf, 0, sizeof S.vbuf);
        uint32_t *read = mem + 256, *stale = mem + 512;   // both in the pool, 4-byte aligned
        S.nattr = 2; S.attr[0] = (va_st){.fmt = 0x0a, .offset = 0, .stream = 0}; S.attr[1] = (va_st){.fmt = 0x0a, .offset = 0, .stream = 3};   // attribute 1 is no input of the shader
        S.stream[0].stride = 4; S.stream[3].stride = 4;
        S.vbuf[0] = (NVNbufferRange){(uint64_t)read, 16}; S.vbuf[3] = (NVNbufferRange){(uint64_t)stale, 16}; pso_vert_dirty(); g_vbuf_state_gen++;
        p_draw one = {.prim = 4, .first = 0, .count = 3, .instances = 1};
        uint64_t read_gpu = 0, stale_gpu = 0, o_; void *b_; mtl_gpu_addr((uint64_t)read, 16, &b_, &o_, &read_gpu); mtl_gpu_addr((uint64_t)stale, 16, &b_, &o_, &stale_gpu);
        mtl_sub_begin(); vbuf_prepare(&rf, &one, NULL); en = encoder_prepared(tail);
        g_vt_valid &= ~((1u << VB_SLOT(0)) | (1u << VB_SLOT(3))); g_vt_addr[VB_SLOT(3)] = 0;
        uint64_t seen = g_vbuf_resolve + g_vbuf_reuse, red = g_red_once[159];
        EXPECT("the draw's streams are bound", (uint64_t)-1, (uint64_t)bind_vbufs(en, &rf, &one, NULL));
        EXPECT("the stream the shader reads is bound", 1, (g_vt_valid >> VB_SLOT(0) & 1) && g_vt_addr[VB_SLOT(0)] == read_gpu);
        EXPECT("a bound stream the shader does not read is not bound", 0, g_vt_valid >> VB_SLOT(3) & 1);
        EXPECT("its table slot is left alone", 0, g_vt_addr[VB_SLOT(3)]);
        EXPECT("only the read stream is looked up", 1, g_vbuf_resolve + g_vbuf_reuse - seen);
        pull_layout L2; pull_layout_fill(&L2, &rf, &one, NULL);
        EXPECT("the pulling layout holds the stream the shader reads", read_gpu, L2.s[0].base);
        EXPECT("and not the one it does not read", 0, L2.s[3].base);
        EXPECT("whose attribute has no state word (it is never fetched)", 0, L2.attr[1]);
        EXPECT("the attribute the shader reads keeps its state word", 1, L2.attr[0] != 0);
        EXPECT("an unread stream left out of the layout is not reported as in no pool", red, g_red_once[159]);
        seen = g_vbuf_resolve + g_vbuf_reuse;
        EXPECT("with no shader given nothing is reported", (uint64_t)-1, (uint64_t)bind_vbufs(en, NULL, NULL, NULL));
        EXPECT("and every bound stream is bound", 1, (g_vt_valid >> VB_SLOT(3) & 1) && g_vt_addr[VB_SLOT(3)] == stale_gpu && g_vt_addr[VB_SLOT(0)] == read_gpu);
        EXPECT("each of them looked up", 2, g_vbuf_resolve + g_vbuf_reuse - seen);
        pull_layout_fill(&L2, NULL, &one, NULL);
        EXPECT("with no shader given the layout holds every bound stream", 1, L2.s[0].base == read_gpu && L2.s[3].base == stale_gpu && L2.attr[1] != 0);
        enc_r_end(en); finish();
        memcpy(S.vbuf, keep, sizeof keep); S.attr[0] = S.attr[1] = (va_st){0}; S.nattr = 0; S.stream[0].stride = 0; S.stream[3].stride = 0; pso_vert_dirty(); g_vbuf_state_gen++; vbuf_prepare(NULL, NULL, NULL);
    }
    // Sparse virtual vertex buffer whose declared size spans unmapped tail pages (RE Engine indirect vertex streams on Monster Hunter Stories 3; upstream 71280998cb):
    // an indirect draw (unknown fetched range) binds the contiguous mapped prefix of a virtual pool, while a direct draw that demonstrably reads
    // past the mapped prefix or an indirect draw on a non-virtual pool still fails.
    {
        size_t pg = (size_t)getpagesize();
        uint8_t *vmem = NULL;
        if (posix_memalign((void **)&vmem, pg, pg)) abort();
        memset(vmem, 0, pg);
        mtl_pool_add_flags(vmem, pg, NVN_MEMORY_POOL_FLAGS_VIRTUAL);
        NVNbufferRange keep[16]; memcpy(keep, S.vbuf, sizeof keep); memset(S.vbuf, 0, sizeof S.vbuf);
        S.nattr = 1; S.attr[0] = (va_st){.fmt = 0x0a, .offset = 0, .stream = 0}; S.stream[0].stride = 4;
        rf.nv = 1; rf.v[0].nvn = 0;
        S.vbuf[0] = (NVNbufferRange){(uint64_t)(uintptr_t)vmem, pg * 4}; pso_vert_dirty(); g_vbuf_state_gen++;
        p_draw ind = {.prim = 4, .ind = (uint64_t)(uintptr_t)mem};
        p_draw over = {.prim = 4, .first = 0, .count = (int)(pg / 4 + 4), .instances = 1};
        uint64_t vgpu = 0, o_ = 0; void *b_ = NULL; mtl_gpu_addr((uint64_t)(uintptr_t)vmem, pg, &b_, &o_, &vgpu);
        mtl_sub_begin(); en = encoder_prepared(tail);
        EXPECT("indirect draw binds sparse virtual prefix", (uint64_t)-1, (uint64_t)bind_vbufs(en, &rf, &ind, NULL));
        EXPECT("sparse prefix mask set", 1, (g_vbuf_prefix_mask >> 0) & 1);
        EXPECT("sparse prefix length matches mapped run", pg, g_vbuf_prefix_bytes[0]);
        EXPECT("sparse prefix bound GPU address matches pool base", vgpu, g_vt_addr[VB_SLOT(0)]);
        pull_layout Lp; pull_layout_fill(&Lp, &rf, &ind, NULL);
        EXPECT("pulling layout binds sparse virtual prefix", vgpu, Lp.s[0].base);
        EXPECT("direct draw past sparse mapped prefix still fails", 0, (uint64_t)bind_vbufs(en, &rf, &over, NULL));
        S.vbuf[0] = (NVNbufferRange){(uint64_t)(uintptr_t)mem, 1024 * 1024}; g_vbuf_state_gen++;
        EXPECT("indirect draw binds non-virtual pool prefix", (uint64_t)-1, (uint64_t)bind_vbufs(en, &rf, &ind, NULL));
        S.vbuf[0] = (NVNbufferRange){(uint64_t)(uintptr_t)mem + size, 1024}; g_vbuf_state_gen++;
        EXPECT("indirect draw outside non-virtual pool still fails", 0, (uint64_t)bind_vbufs(en, &rf, &ind, NULL));
        enc_r_end(en); finish();
        memcpy(S.vbuf, keep, sizeof keep); S.attr[0] = (va_st){0}; S.nattr = 0; S.stream[0].stride = 0; pso_vert_dirty(); g_vbuf_state_gen++;
        mtl_pool_del(vmem); mtl_drain(); free(vmem);
    }
    // The fragment table's address cache (g_ft_addr): an unchanged address is not written again, a changed one and one written back after a change are, the table keeps a
    // skipped address across encoders, and a helper pass's reset (g_ft_valid = 0, clr_tri) writes it again
    {
        id<MTLRenderPipelineState> fp = frag_pipeline();
        id<MTLBuffer> src = [g_dev newBufferWithLength:16 options:MTLResourceStorageModeShared], fo = [g_dev newBufferWithLength:16 * 8 options:MTLResourceStorageModeShared];
        res_add(src); res_add(fo); ((uint32_t *)src.contents)[0] = 0x111; ((uint32_t *)src.contents)[1] = 0x222; memset(fo.contents, 0, 16 * 8);
        #define FRAG(e, word, row) do { enc_r_args(e, MTLRenderStageFragment, src.gpuAddress + 4 * (word), 3); enc_r_args(e, MTLRenderStageFragment, fo.gpuAddress + 16 * (row), 8); \
                                       enc_r_draw(e, MTLPrimitiveTypePoint, 0, 1); } while (0)
        mtl_sub_begin(); en = encoder(fp); FRAG(en, 0, 0);
        uint64_t fs = g_ft_set, fk = g_ft_skip;
        for (int i = 0; i < 1000; i++) enc_r_args(en, MTLRenderStageFragment, src.gpuAddress, 3);
        EXPECT("unchanged fragment table avoids writes", g_ft_cache ? 0 : 1000, g_ft_set - fs);
        EXPECT("the skipped writes are counted", g_ft_cache ? 1000 : 0, g_ft_skip - fk);
        FRAG(en, 1, 1); FRAG(en, 0, 2); enc_r_end(en);
        en = encoder(fp); fs = g_ft_set; FRAG(en, 0, 3);
        EXPECT("a skipped address holds across encoders", g_ft_cache ? 1 : 2, g_ft_set - fs);   // the output slot changed, the source did not
        g_ft_valid = 0; fs = g_ft_set; FRAG(en, 0, 4);
        EXPECT("a reset writes the slots again", 2, g_ft_set - fs);
        enc_r_end(en); finish();
        #undef FRAG
        const uint32_t *r = fo.contents;
        EXPECT("fragment readback, first address", 0x111, r[0]); EXPECT("fragment readback, changed address", 0x222, r[4]);
        EXPECT("fragment readback, changed back", 0x111, r[8]); EXPECT("fragment readback, next encoder", 0x111, r[12]); EXPECT("fragment readback, after a reset", 0x111, r[16]);
    }
    // CPU-only binding microbenchmark, after GPU validation; reports overhead, not game frame time.
    for (int mode = 0; mode < 2; mode++) {
        g_vbuf_cache = mode; bind_vbufs(nil, NULL, NULL, NULL); uint64_t start = bp_now(), r = g_vbuf_resolve, w = g_vbuf_set;
        for (int i = 0; i < 200000; i++) bind_vbufs(nil, NULL, NULL, NULL);
        printf("bindings cache=%d: %.2f ns/draw, lookups=%llu writes=%llu\n", mode, (bp_now() - start) / 200000.0,
            (unsigned long long)(g_vbuf_resolve - r), (unsigned long long)(g_vbuf_set - w));
    }
    mtl_pool_del(mem); mtl_drain(); old = nil; free(mem);
    printf("t_vbuf: %d checks, %d failed\n", checks, failed); return failed != 0;
} }
