// Deferred inline updates (g_ubd) across aliased virtual/physical memory:
// verifies real Metal rendering (direct vertex buffers, direct index buffers, CBUF, sized SSBO)
// across all alias directions (V1<->V2, P->V, V->P) including explicit ordering barriers,
// mid-submission MapVirtual invalidation, multi-run non-contiguous mappings, and deferral
// preservation whenever physical memory genuinely does not overlap.
// Also exercises pend_backing() for virtual-address GPU copies into physical memory and
// unmapped sparse buffer textures (nvn_vpool_unmapped / nvn_vpool_note).
#define nvn_game_fps nvn_game_fps_mtl_default
#include "../nvn/nvn_mtl.m"
#undef nvn_game_fps
#include "t_mtl4.h"
#define g_ft g_ft_hle
#include "../nvn/hle_nvn.c"
#undef g_ft

uint64_t g_t0_ns;
void *front_metal_layer(void) { return NULL; }
module_t *module_of(const void *p) { (void)p; return NULL; }
module_t *g_mod; int g_nmod;
void svc_thread_dump(void) {}
uint64_t now_ns(void) { return bp_now(); }

static int checks, failed;
#define CHECK(c, label) do { checks++; if (!(c)) { failed++; fprintf(stderr, "FAIL line %d: %s\n", __LINE__, label); } } while (0)

typedef struct { float pos[4]; float col[4]; } vtx_t;

static int map(pool_t *virt, pool_t *phys, uint64_t voff, uint64_t poff, uint64_t size) {
    map_req req = {.phys = (NVNmemoryPool *)phys, .voff = (int64_t)voff, .poff = (int64_t)poff, .size = size};
    return h_nvnMemoryPoolMapVirtual((NVNmemoryPool *)virt, 1, (const NVNmappingRequest *)&req);
}

static void set_quad_vtx(vtx_t *v, float r, float g, float b, float a) {
    const float p[3][4] = {{-1.f, -1.f, 0.f, 1.f}, {3.f, -1.f, 0.f, 1.f}, {-1.f, 3.f, 0.f, 1.f}};
    for (int i = 0; i < 3; i++) {
        memcpy(v[i].pos, p[i], sizeof p[i]);
        v[i].col[0] = r; v[i].col[1] = g; v[i].col[2] = b; v[i].col[3] = a;
    }
}

static uint32_t read_pixel(const tex_t *rt) {
    id<MTLBuffer> px = [g_dev newBufferWithLength:256 options:MTLResourceStorageModeShared];
    id<MTL4ComputeCommandEncoder> e = blit();
    enc_b_copy_texture_buffer(e, tex_mtl(rt), 0, 0, MTLOriginMake(0, 0, 0), MTLSizeMake(1, 1, 1), px, 0, 256, 256);
    CHECK(mtl_wait(mtl_sub_commit(), 5000000000ull), "submission completed");
    CHECK(!mtl_last_commit_error(), "no Metal command buffer error");
    mtl_drain();
    return *(const uint32_t *)px.contents;
}

static void bind_vbuf1(int slot, uint64_t addr, uint64_t size) {
    p_bind_vbuf1 b = {.index = (uint32_t)slot, .addr = addr, .size = size};
    state_op(OP_BIND_VBUF1, &b);
}
static void bind_ubo(int st, int idx, uint64_t addr, uint64_t size) {
    p_bind_buf b = {.stage = st, .index = idx, .addr = addr, .size = size};
    state_op(OP_BIND_UBO, &b);
}
static void bind_ssbo(int st, int idx, uint64_t addr, uint64_t size) {
    p_bind_buf b = {.stage = st, .index = idx, .addr = addr, .size = size};
    state_op(OP_BIND_SSBO, &b);
}

static void begin_pass_state(const tex_t *rt, const prog_t *prog, int has_vattr) {
    state_reset(); memset(&R, 0, sizeof R);
    R.rt.n = 1; R.rt.color[0] = rt; R.has_rt = 1;
    S.has_vp = 1; S.vp[0][2] = 8.f; S.vp[0][3] = 8.f; S.dr[1] = 1.f;
    p_bind_program bp = {prog, 3};
    state_op(OP_BIND_PROGRAM, &bp);
    if (has_vattr) {
        S.nattr = 2;
        S.attr[0] = (va_st){.fmt = NVN_FORMAT_RGBA32F, .offset = 0, .stream = 0};
        S.attr[1] = (va_st){.fmt = NVN_FORMAT_RGBA32F, .offset = 16, .stream = 0};
        S.nstream = 1;
        S.stream[0] = (vs_st){.stride = sizeof(vtx_t), .divisor = 0};
        pso_vert_dirty();
    }
}

static void emit_barrier(void) {
    uint8_t cmd[24];
    op_hdr h = {OP_BARRIER, 16};
    uint32_t bits = NVN_BARRIER_ORDER_PRIMITIVES_BIT | NVN_BARRIER_ORDER_FRAGMENTS_BIT | NVN_BARRIER_ORDER_INDIRECT_DATA_BIT;
    op_hdr end = {OP_END, 8};
    memcpy(cmd, &h, 8); memcpy(cmd + 8, &bits, 4); memset(cmd + 12, 0, 4); memcpy(cmd + 16, &end, 8);
    mtl_exec(cmd);
}

int main(void) { @autoreleasepool {
    setenv("DM_NVN_UB_DEFER", "1", 1);
    setenv("DM_NVN_UB_LAZY", "160", 1);
    mtl_init();

    NSError *err = nil;
    id<MTLLibrary> lib = t4_lib(@"#include <metal_stdlib>\nusing namespace metal;\n"
        "struct VIn { float4 pos [[attribute(0)]]; float4 col [[attribute(1)]]; };\n"
        "struct VOut { float4 pos [[position]]; float4 col; };\n"
        "vertex VOut vs_vtx(VIn in [[stage_in]]) { return {in.pos, in.col}; }\n"
        "fragment float4 fs_vtx(VOut in [[stage_in]]) { return in.col; }\n"
        "struct CbArgs { constant float4 *c0 [[id(0)]]; };\n"
        "struct SbArgs { device float4 *s0 [[id(0)]]; };\n"
        "vertex float4 vs_tri(uint vid [[vertex_id]]) {\n"
        "    float2 p[3] = {float2(-1.0, -1.0), float2(3.0, -1.0), float2(-1.0, 3.0)};\n"
        "    return float4(p[vid % 3], 0.0, 1.0);\n"
        "}\n"
        "fragment float4 fs_cb(constant CbArgs &a [[buffer(0)]]) { return a.c0[0]; }\n"
        "fragment float4 fs_sb(constant SbArgs &a [[buffer(0)]]) { return a.s0[0]; }\n", nil, &err);
    CHECK(lib != nil, "test Metal library compiles");
    if (!lib) { fprintf(stderr, "%s\n", err.localizedDescription.UTF8String); return 1; }

    NvProg *pr_vtx = [NvProg new];
    pr_vtx->sh[0] = [NvShader new]; pr_vtx->sh[0]->stage = 0; pr_vtx->sh[0]->fn = t4_fn(lib, @"vs_vtx");
    snprintf(pr_vtx->sh[0]->key, sizeof pr_vtx->sh[0]->key, "ubda000000000001_b");
    pr_vtx->sh[0]->rf.nv = 2;
    pr_vtx->sh[0]->rf.v[0].loc = pr_vtx->sh[0]->rf.v[0].nvn = 0; memset(pr_vtx->sh[0]->rf.v[0].sh, 0xff, 3);
    pr_vtx->sh[0]->rf.v[1].loc = pr_vtx->sh[0]->rf.v[1].nvn = 1; memset(pr_vtx->sh[0]->rf.v[1].sh, 0xff, 3);
    pr_vtx->sh[1] = [NvShader new]; pr_vtx->sh[1]->stage = 1; pr_vtx->sh[1]->fn = t4_fn(lib, @"fs_vtx");
    snprintf(pr_vtx->sh[1]->key, sizeof pr_vtx->sh[1]->key, "ubda000000000002_b");

    NvProg *pr_cb = [NvProg new];
    pr_cb->sh[0] = [NvShader new]; pr_cb->sh[0]->stage = 0; pr_cb->sh[0]->fn = t4_fn(lib, @"vs_tri");
    snprintf(pr_cb->sh[0]->key, sizeof pr_cb->sh[0]->key, "ubda000000000003_b");
    pr_cb->sh[1] = [NvShader new]; pr_cb->sh[1]->stage = 1; pr_cb->sh[1]->fn = t4_fn(lib, @"fs_cb");
    snprintf(pr_cb->sh[1]->key, sizeof pr_cb->sh[1]->key, "ubda000000000004_b");
    pr_cb->sh[1]->arg_len = [pr_cb->sh[1]->fn newArgumentEncoderWithBufferIndex:0].encodedLength;
    pr_cb->sh[1]->rf.nb = 1;
    pr_cb->sh[1]->rf.b[0] = (nvn_rbind){.kind = NVN_RB_CBUF, .reg = 0, .aid = 0};

    NvProg *pr_sb = [NvProg new];
    pr_sb->sh[0] = pr_cb->sh[0];
    pr_sb->sh[1] = [NvShader new]; pr_sb->sh[1]->stage = 1; pr_sb->sh[1]->fn = t4_fn(lib, @"fs_sb");
    snprintf(pr_sb->sh[1]->key, sizeof pr_sb->sh[1]->key, "ubda000000000005_b");
    pr_sb->sh[1]->arg_len = [pr_sb->sh[1]->fn newArgumentEncoderWithBufferIndex:0].encodedLength;
    pr_sb->sh[1]->rf.nb = 1;
    pr_sb->sh[1]->rf.b[0] = (nvn_rbind){.kind = NVN_RB_SBUFP, .reg = 0, .aid = 0};

    prog_t prog_vtx = {.serial = 97001}, prog_cb = {.serial = 97002}, prog_sb = {.serial = 97003};
    serial_put(prog_vtx.serial, pr_vtx); serial_put(prog_cb.serial, pr_cb); serial_put(prog_sb.serial, pr_sb);

    tex_t rt = {.magic = MAGIC('T', 'E', 'X', 0), .serial = 97100};
    rt.d = (nvn_texdesc){.width = 8, .height = 8, .depth = 1, .samples = 1, .levels = 1, .target = NVN_TEXTURE_TARGET_2D, .format = NVN_FORMAT_RGBA8};

    const size_t PSZ = 4u << 20;
    const uint64_t PG = 0x4000;
    uint8_t *pmem = NULL;
    if (posix_memalign((void **)&pmem, PG, PSZ)) abort();
    memset(pmem, 0, PSZ);

    pool_t phys = {0}, virt = {0}, whole = {0};
    pool_builder_t pb = {.mem = pmem, .size = PSZ, .flags = NVN_MEMORY_POOL_FLAGS_CPU_UNCACHED | NVN_MEMORY_POOL_FLAGS_GPU_CACHED | NVN_MEMORY_POOL_FLAGS_PHYSICAL};
    CHECK(h_nvnMemoryPoolInitialize((NVNmemoryPool *)&phys, (NVNmemoryPoolBuilder *)&pb), "physical pool init");

    pb = (pool_builder_t){.size = PSZ, .flags = NVN_MEMORY_POOL_FLAGS_GPU_CACHED | NVN_MEMORY_POOL_FLAGS_VIRTUAL};
    CHECK(h_nvnMemoryPoolInitialize((NVNmemoryPool *)&whole, (NVNmemoryPoolBuilder *)&pb), "whole-aliased virtual pool init");
    CHECK(map(&whole, &phys, 0, 0, PSZ), "whole-aliased pool maps directly onto phys");
    CHECK(whole.mem == pmem && !nvn_sparse_pool(&whole), "whole-aliased pool uses vmode 1 (backing address)");

    pb = (pool_builder_t){.size = DM_GAME_APP_POOL + (1ull << 32), .flags = NVN_MEMORY_POOL_FLAGS_GPU_CACHED | NVN_MEMORY_POOL_FLAGS_VIRTUAL};
    CHECK(h_nvnMemoryPoolInitialize((NVNmemoryPool *)&virt, (NVNmemoryPoolBuilder *)&pb), "sparse virtual pool init");

    const uint64_t P0 = 0x10000, P1 = 0x20000, P2 = 0x30000, P3 = 0x40000;
    const uint64_t VO_A = 0x100000, VO_B = 0x200000, VO_DISJ = 0x300000, VO_SPLIT = 0x400000, VO_REMAP = 0x500000, VO_UNMAP = 0x600000;
    CHECK(map(&virt, &phys, VO_A, P0, PG), "map aliasA -> P0");
    CHECK(map(&virt, &phys, VO_B, P0, PG), "map aliasB -> P0");
    CHECK(map(&virt, &phys, VO_DISJ, P1, PG), "map disjointV -> P1");
    CHECK(map(&virt, &phys, VO_SPLIT, P2, PG), "map splitV page 0 -> P2");
    CHECK(map(&virt, &phys, VO_SPLIT + PG, P0, PG), "map splitV page 1 -> P0");
    CHECK(map(&virt, &phys, VO_REMAP, P3, PG), "map remapV -> P3");

    const uint64_t aliasA = (uint64_t)(uintptr_t)virt.mem + VO_A;
    const uint64_t aliasB = (uint64_t)(uintptr_t)virt.mem + VO_B;
    const uint64_t disjV  = (uint64_t)(uintptr_t)virt.mem + VO_DISJ;
    const uint64_t splitV = (uint64_t)(uintptr_t)virt.mem + VO_SPLIT;
    const uint64_t remapV = (uint64_t)(uintptr_t)virt.mem + VO_REMAP;
    const uint64_t backP0 = (uint64_t)(uintptr_t)whole.mem + P0;
    const uint64_t backP1 = (uint64_t)(uintptr_t)whole.mem + P1;

    const uint32_t RGBA_RED    = 0xff0000ffu;
    const uint32_t RGBA_GREEN  = 0xff00ff00u;
    const uint32_t RGBA_BLUE   = 0xffff0000u;
    const uint32_t RGBA_YELLOW = 0xff00ffffu;
    const uint32_t RGBA_CYAN   = 0xffffff00u;

    // 1. Direct vertex buffer: V1 -> V2 alias with barrier
    {
        vtx_t red_v[3], green_v[3];
        set_quad_vtx(red_v, 1, 0, 0, 1);
        set_quad_vtx(green_v, 0, 1, 0, 1);
        memcpy(pmem + P0, red_v, sizeof red_v);
        memcpy(pmem + P1, red_v, sizeof red_v);
        mtl_sub_begin();
        begin_pass_state(&rt, &prog_vtx, 1);
        bind_vbuf1(0, disjV, sizeof red_v);
        p_draw dw = {.prim = 4, .first = 0, .count = 3, .instances = 1};
        draw(&dw, NULL);
        mtl_sub_update(green_v, aliasA, sizeof green_v);
        CHECK(g_nubd > 0, "V1 vertex update deferred inside open pass");
        emit_barrier();
        bind_vbuf1(0, aliasB, sizeof red_v);
        draw(&dw, NULL);
        CHECK(read_pixel(&rt) == RGBA_GREEN, "aliased direct vertex buffer (V1->V2 + barrier) renders updated GREEN");
    }

    // 2. Direct index buffer: V1->V2, P->V, V->P
    {
        vtx_t pair_v[6];
        set_quad_vtx(pair_v, 1, 0, 0, 1);
        set_quad_vtx(pair_v + 3, 0, 0, 1, 1);
        memcpy(pmem + P1, pair_v, sizeof pair_v);
        const uint16_t idx_red[3] = {0, 1, 2}, idx_blue[3] = {3, 4, 5};
        const struct { uint64_t wr, rd; const char *name; } cases[3] = {
            {aliasA, aliasB, "aliased direct index buffer (V1->V2) renders updated BLUE"},
            {backP0, aliasB, "aliased direct index buffer (P->V) renders updated BLUE"},
            {aliasA, backP0, "aliased direct index buffer (V->P) renders updated BLUE"},
        };
        for (int c = 0; c < 3; c++) {
            memcpy(pmem + P0, idx_red, sizeof idx_red);
            mtl_sub_begin();
            begin_pass_state(&rt, &prog_vtx, 1);
            bind_vbuf1(0, disjV, sizeof pair_v);
            p_draw_idx di0 = {.prim = 4, .itype = 1, .count = 3, .instances = 1, .ibuf = cases[c].rd};
            draw(NULL, &di0);
            mtl_sub_update(idx_blue, cases[c].wr, sizeof idx_blue);
            CHECK(g_nubd > 0, "index update deferred inside open pass");
            emit_barrier();
            draw(NULL, &di0);
            CHECK(read_pixel(&rt) == RGBA_BLUE, cases[c].name);
        }
    }

    // 3. Aliased CBUF (V1->V2, V->P), same-virtual CBUF deferral (V1->V1), and sized SSBO
    {
        const float col_red[4] = {1, 0, 0, 1}, col_yellow[4] = {1, 1, 0, 1}, col_cyan[4] = {0, 1, 1, 1};
        const struct { uint64_t wr, rd; const char *name; } cb_cases[2] = {
            {aliasA, aliasB, "aliased CBUF (V1->V2) renders updated YELLOW"},
            {aliasA, backP0, "aliased CBUF (V->P) renders updated YELLOW"},
        };
        for (int c = 0; c < 2; c++) {
            memcpy(pmem + P0, col_red, sizeof col_red);
            memcpy(pmem + P1, col_red, sizeof col_red);
            mtl_sub_begin();
            begin_pass_state(&rt, &prog_cb, 0);
            bind_ubo(1, 0, cb_cases[c].rd, 256);
            p_draw dw = {.prim = 4, .first = 0, .count = 3, .instances = 1};
            draw(&dw, NULL);
            mtl_sub_update(col_yellow, cb_cases[c].wr, sizeof col_yellow);
            CHECK(g_nubd > 0, "CBUF update deferred inside open pass");
            draw(&dw, NULL);
            CHECK(read_pixel(&rt) == RGBA_YELLOW, cb_cases[c].name);
        }

        memcpy(pmem + P0, col_red, sizeof col_red);
        mtl_sub_begin();
        begin_pass_state(&rt, &prog_cb, 0);
        bind_ubo(1, 0, aliasA, 256);
        p_draw dw = {.prim = 4, .first = 0, .count = 3, .instances = 1};
        draw(&dw, NULL);
        uint64_t c0 = g_ubd_conflicts;
        float full_cb[64] = {0}; memcpy(full_cb, col_cyan, sizeof col_cyan);
        mtl_sub_update(full_cb, aliasA, sizeof full_cb);
        draw(&dw, NULL);
        CHECK(g_nubd > 0 && g_ubd_conflicts == c0, "same-virtual CBUF on sparse pool stays deferred via shadow");
        CHECK(read_pixel(&rt) == RGBA_CYAN, "same-virtual CBUF on sparse pool renders updated CYAN");

        const struct { uint64_t wr, rd; const char *name; } sb_cases[2] = {
            {aliasA, aliasB, "aliased sized SSBO (V1->V2) renders updated YELLOW"},
            {aliasA, backP0, "aliased sized SSBO (V->P) renders updated YELLOW"},
        };
        for (int c = 0; c < 2; c++) {
            memcpy(pmem + P0, col_red, sizeof col_red);
            mtl_sub_begin();
            begin_pass_state(&rt, &prog_sb, 0);
            bind_ssbo(1, 0, sb_cases[c].rd, 256);
            draw(&dw, NULL);
            mtl_sub_update(col_yellow, sb_cases[c].wr, sizeof col_yellow);
            CHECK(g_nubd > 0, "SSBO update deferred inside open pass");
            draw(&dw, NULL);
            CHECK(read_pixel(&rt) == RGBA_YELLOW, sb_cases[c].name);
        }
    }

    // 4. Disjoint sparse memory preserves deferral
    {
        vtx_t red_v[3], green_v[3];
        set_quad_vtx(red_v, 1, 0, 0, 1);
        set_quad_vtx(green_v, 0, 1, 0, 1);
        memcpy(pmem + P1, red_v, sizeof red_v);
        uint16_t idx[3] = {0, 1, 2};
        memcpy(pmem + P1 + 512, idx, sizeof idx);
        mtl_sub_begin();
        begin_pass_state(&rt, &prog_vtx, 1);
        bind_vbuf1(0, disjV, sizeof red_v);
        p_draw_idx di_disj = {.prim = 4, .itype = 1, .count = 3, .instances = 1, .ibuf = disjV + 512};
        draw(NULL, &di_disj);
        uint64_t c0 = g_ubd_conflicts;
        mtl_sub_update(green_v, aliasA, sizeof green_v);
        CHECK(g_nubd > 0, "P0 update deferred");
        draw(NULL, &di_disj);
        CHECK(g_nubd > 0 && g_ubd_conflicts == c0, "disjoint sparse vertex + index draw preserves deferral");
        CHECK(!ubd_sbuf_addr_hit(disjV), "disjoint sparse unsized storage buffer preserves deferral");
        CHECK(!ubd_sbuf_addr_hit(backP1), "disjoint backing-side unsized storage buffer preserves deferral");
        CHECK(ubd_sbuf_addr_hit(aliasB), "aliased sparse unsized storage (V1->V2) conflicts");
        CHECK(ubd_sbuf_addr_hit(backP0), "aliased backing-side unsized storage (V->P) conflicts");
        CHECK(read_pixel(&rt) == RGBA_RED, "disjoint draw still renders its own RED vertices");
    }

    // 5. Multi-run non-contiguous sparse reader and update + pend_backing
    {
        uint32_t val = 0x12345678u;
        mtl_sub_begin();
        state_reset(); memset(&R, 0, sizeof R);
        mtl_sub_update(&val, aliasA + 64, sizeof val);
        CHECK(!ubd_overlaps_phys(splitV, splitV + PG), "multi-run reader page 0 (P2) is disjoint from P0");
        CHECK(ubd_overlaps_phys(splitV, splitV + 2 * PG), "multi-run reader spanning P2+P0 detects overlap on page 1 (P0)");
        CHECK(!ubd_overlaps_phys(aliasB, aliasB + 64), "sub-page byte range before P0+64 is disjoint");
        CHECK(ubd_overlaps_phys(aliasB + 64, aliasB + 68), "sub-page byte range at P0+64 overlaps");
        ubd_land();
        if (g_blit) { enc_b_end(g_blit); g_blit = nil; }

        uint8_t cross[64]; memset(cross, 0x5A, sizeof cross);
        mtl_sub_update(cross, splitV + PG - 32, sizeof cross);
        CHECK(g_nubd > 0, "multi-run sparse update deferred");
        CHECK(ubd_overlaps_phys(aliasB, aliasB + 16), "multi-run deferred update detected via second backing page (P0)");
        CHECK(ubd_overlaps_phys((uint64_t)(uintptr_t)whole.mem + P2 + PG - 16, (uint64_t)(uintptr_t)whole.mem + P2 + PG),
              "multi-run deferred update detected via first backing page (P2)");
        CHECK(!ubd_overlaps_phys(disjV, disjV + 64), "multi-run deferred update preserves deferral on disjoint page (P1)");
        CHECK(!ubd_overlaps_phys(aliasB + 64, aliasB + 128), "multi-run deferred update preserves byte-exact gap on P0");

        // pend_backing records exact physical range of a GPU copy through the virtual address
        mtl_sub_copy(disjV, aliasA + 256, 64);
        CHECK(pend_hits(backP0 + 256, 64), "pend_backing marks physical bytes of a virtual copy");
        CHECK(!pend_hits(backP0 + 512, 64), "pend_backing leaves disjoint bytes in the same page alone");
        mtl_sub_commit(); mtl_drain();
    }

    // 6. Mid-submission MapVirtual invalidation, indirect args, and unmapped sparse buffer textures
    {
        uint32_t word = 0xCAFEBABEu;
        mtl_sub_begin();
        begin_pass_state(&rt, &prog_vtx, 1);
        bind_vbuf1(0, remapV, 256);
        mtl_sub_update(&word, aliasA, sizeof word);
        p_draw dw = {.prim = 4, .first = 0, .count = 3, .instances = 1};
        CHECK(ubd_conflict(pr_vtx, &dw, NULL) == 0, "remapV (P3) does not conflict with P0 before remap");

        p_draw dw_ind_disj = {.prim = 4, .ind = disjV};
        p_draw dw_ind_hit  = {.prim = 4, .ind = aliasB};
        p_draw dw_ind_back = {.prim = 4, .ind = backP0};
        bind_vbuf1(0, disjV, 256);
        CHECK(ubd_conflict(pr_vtx, &dw_ind_disj, NULL) == 0, "disjoint indirect draw args preserve deferral");
        CHECK(ubd_conflict(pr_vtx, &dw_ind_hit, NULL) == 1, "aliased indirect draw args (V1->V2) conflict");
        CHECK(ubd_conflict(pr_vtx, &dw_ind_back, NULL) == 1, "aliased indirect draw args (V->P) conflict");

        NvShader *cs_empty = [NvShader new]; cs_empty->stage = 5;
        CHECK(ubd_conflict_cs(cs_empty, disjV) == 0, "disjoint compute indirect args preserve deferral");
        CHECK(ubd_conflict_cs(cs_empty, aliasB) == 1, "aliased compute indirect args (V1->V2) conflict");
        CHECK(ubd_conflict_cs(cs_empty, backP0) == 1, "aliased compute indirect args (V->P) conflict");

        bind_vbuf1(0, remapV, 256);
        CHECK(ubd_conflict(pr_vtx, &dw, NULL) == 0, "remapV still clean before remap");
        CHECK(map(&virt, &phys, VO_REMAP, P0, PG), "remap remapV -> P0");
        CHECK(g_nubd > 0 && ubd_conflict(pr_vtx, &dw, NULL) == 1, "mid-submission MapVirtual invalidates memo and detects conflict");

        // Unmapped sparse buffer texture returns nil without RED_ONCE(37) and nvn_vpool_note omits stray trailing '0'
        uint64_t unmap_va = (uint64_t)(uintptr_t)virt.mem + VO_UNMAP;
        char note[256] = "";
        nvn_vpool_note(unmap_va, note, sizeof note);
        CHECK(strstr(note, "page not mapped, in no run") != NULL && strstr(note, "page not mapped0") == NULL,
              "nvn_vpool_note formats unmapped page without trailing zero");
        CHECK(nvn_vpool_unmapped(unmap_va) == 1, "unmapped sparse address reported by nvn_vpool_unmapped");
        tex_t t_unmap = {.magic = MAGIC('T', 'E', 'X', 0), .serial = 97300, .pool = &virt, .mem = (uint8_t *)(uintptr_t)unmap_va};
        t_unmap.d = (nvn_texdesc){.target = NVN_TEXTURE_TARGET_BUFFER, .format = NVN_FORMAT_R32UI, .width = 16, .height = 1, .depth = 1, .levels = 1, .samples = 1};
        CHECK(tex_buffer(&t_unmap) == nil && atomic_load(&g_red_once[37]) == 0, "unmapped sparse buffer texture returns nil without RED_ONCE(37)");

        mtl_sub_commit(); mtl_drain();
    }

    h_nvnMemoryPoolFinalize((NVNmemoryPool *)&virt);
    h_nvnMemoryPoolFinalize((NVNmemoryPool *)&whole);
    h_nvnMemoryPoolFinalize((NVNmemoryPool *)&phys);
    free(pmem);

    printf("ubd alias: %d checks, %d failed\n", checks, failed);
    return failed != 0;
} }
