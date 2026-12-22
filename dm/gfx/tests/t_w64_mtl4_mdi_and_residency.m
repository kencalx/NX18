// Wave 64 Track 2 (W64-2) Metal 4 GPU-driven MDI/geometry setup, residency diet,
// in-place +1/+3 8-bit vertex stream bias, wrapped-1D integer buffer pools,
// 3D indirect mesh grid, separated g_prog_ser_gen, per-range O(1) dirty gen,
// NQ_COMMANDS coalescing guard, clean-room pool-tail clamp, and residency getter test.
#include "../nvn/nvn_mtl.m"
#include "t_mtl4.h"
#include <sys/mman.h>

void *front_metal_layer(void) { return NULL; }
module_t *module_of(const void *p) { (void)p; return NULL; }
module_t *g_mod; int g_nmod;
void svc_thread_dump(void) {}
uint64_t now_ns(void) { return bp_now(); }

static int checks, failed;
#define CHECK(c, label) do { checks++; if (!(c)) { failed++; fprintf(stderr, "FAIL: %s (line %d)\n", label, __LINE__); } else { printf("PASS: %s\n", label); } } while (0)

static tex_t make_tbuf(pool_t *pool, uint64_t serial, int64_t off, int fmt, unsigned width) {
    tex_t t = {0};
    t.magic = MAGIC('T', 'E', 'X', 0);
    t.pool = pool;
    t.off = off;
    t.mem = pool->mem + off;
    t.serial = serial;
    t.d.target = NVN_TEXTURE_TARGET_BUFFER;
    t.d.width = width;
    t.d.height = 1;
    t.d.depth = 1;
    t.d.levels = 1;
    t.d.samples = 1;
    t.d.format = fmt;
    int bw, bh, bpb = nvn_fmt_bpb(fmt, &bw, &bh);
    t.L.size = (uint64_t)width * (uint64_t)(bpb > 0 ? bpb : 4);
    return t;
}

static tex_t make_pkg_2d(pool_t *pool, uint64_t serial, int64_t off, int fmt, unsigned w, unsigned h) {
    tex_t t = {0};
    t.magic = MAGIC('T', 'E', 'X', 0);
    t.pool = pool;
    t.off = off;
    t.mem = pool->mem + off;
    t.serial = serial;
    t.d.target = NVN_TEXTURE_TARGET_2D;
    t.d.width = w;
    t.d.height = h;
    t.d.depth = 1;
    t.d.levels = 1;
    t.d.samples = 1;
    t.d.format = fmt;
    t.d.flags = 0;
    nvn_tex_layout(&t.d, &t.L);
    t.has_layout = 1;
    return t;
}

// 1. 3D Indirect Mesh Grid (mdx_mask words==3) & GPU-Driven Geometry Setup (geo_setup_ind / geo_setup_idx)
static void test_mesh3d_and_gpu_geo_setup(void) {
    printf("--- 1. 3D indirect mesh mdx_mask & GPU-driven geometry setup ---\n");
    state_reset(); memset(&R, 0, sizeof R);
    mtl_sub_begin();

    NSError *err = nil;
    id<MTLLibrary> mdx_lib = host_lib("mdx", &err);
    id<MTLComputePipelineState> mdx_ps = mdx_lib ? host_cps(mdx_lib, @"mdx_mask", nil, &err) : nil;
    CHECK(mdx_ps != nil, "mdx_mask compute PSO compiled");

    MTL4ArgumentTableDescriptor *ad = [MTL4ArgumentTableDescriptor new];
    ad.maxBufferBindCount = 4; ad.initializeBindings = YES;
    id<MTL4ArgumentTable> at = [g_dev newArgumentTableWithDescriptor:ad error:&err];
    CHECK(at != nil, "MTL4ArgumentTable created for mdx_mask");

    typedef struct { uint64_t rec, cnt, out, st; uint32_t i, words, id, pad; uint64_t lim; } mjob;
    _Static_assert(sizeof(mjob) == 56, "mjob layout matches mdx.metal");

    id<MTLBuffer> rec_buf = [g_dev newBufferWithLength:256 options:MTLResourceStorageModeShared];
    id<MTLBuffer> c0_buf  = [g_dev newBufferWithLength:DMSH_DRV_SIZE * 2 options:MTLResourceStorageModeShared];
    id<MTLBuffer> out_buf = [g_dev newBufferWithLength:256 options:MTLResourceStorageModeShared];
    id<MTLBuffer> job_buf = [g_dev newBufferWithLength:sizeof(mjob) * 64 options:MTLResourceStorageModeShared];
    res_add(rec_buf); res_add(c0_buf); res_add(out_buf); res_add(job_buf);

    uint32_t *recs = (uint32_t *)rec_buf.contents;
    memset(recs, 0, 256);
    // Job 0: 3D grid (3, 5, 7) -> count = 105, limit = 32 -> ceil(105/32) = 4
    recs[0] = 3; recs[1] = 5; recs[2] = 7;
    // Job 1: overflowing 3D grid (0x10000, 0x10000, 2) -> clamped to 0
    recs[8] = 0x10000u; recs[9] = 0x10000u; recs[10] = 2u;

    memset(c0_buf.contents, 0x55, DMSH_DRV_SIZE * 2);
    memset(out_buf.contents, 0xaa, 256);
    mjob *jobs = (mjob *)job_buf.contents;
    memset(jobs, 0, sizeof(mjob) * 64);
    jobs[0] = (mjob){rec_buf.gpuAddress, c0_buf.gpuAddress + DMSH_C0_MESH_DIM, out_buf.gpuAddress, 0, 32u, 3u, 0, 0, 0};
    jobs[1] = (mjob){rec_buf.gpuAddress + 32, c0_buf.gpuAddress + DMSH_DRV_SIZE + DMSH_C0_MESH_DIM, out_buf.gpuAddress + 48, 0, 32u, 3u, 1, 0, 0};

    id<MTL4ComputeCommandEncoder> ce = enc_c_begin();
    [ce setArgumentTable:at];
    [at setAddress:job_buf.gpuAddress atIndex:0];
    [ce setComputePipelineState:mdx_ps];
    [ce dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
    enc_c_end(ce);

    // Also test geo_setup_ind & geo_setup_idx on live Metal 4 GPU
    id<MTLLibrary> gp_lib = host_lib("geo_pack", &err);
    id<MTLComputePipelineState> ind_ps = gp_lib ? host_cps(gp_lib, @"geo_setup_ind", nil, &err) : nil;
    id<MTLComputePipelineState> idx_ps = gp_lib ? host_cps(gp_lib, @"geo_setup_idx", nil, &err) : nil;
    CHECK(ind_ps != nil && idx_ps != nil, "geo_setup_ind and geo_setup_idx compute PSOs compiled");

    id<MTLBuffer> gs_ind_rec = [g_dev newBufferWithLength:256 options:MTLResourceStorageModeShared];
    id<MTLBuffer> gs_out0    = [g_dev newBufferWithLength:512 options:MTLResourceStorageModeShared];
    id<MTLBuffer> gs_out1    = [g_dev newBufferWithLength:512 options:MTLResourceStorageModeShared];
    id<MTLBuffer> gs_out2    = [g_dev newBufferWithLength:512 options:MTLResourceStorageModeShared];
    id<MTLBuffer> gs_ib      = [g_dev newBufferWithLength:256 options:MTLResourceStorageModeShared];
    id<MTLBuffer> gs_cfg     = [g_dev newBufferWithLength:sizeof(nvn_geo_setup) * 3 options:MTLResourceStorageModeShared];
    res_add(gs_ind_rec); res_add(gs_out0); res_add(gs_out1); res_add(gs_out2); res_add(gs_ib); res_add(gs_cfg);

    uint32_t *irec = (uint32_t *)gs_ind_rec.contents;
    memset(irec, 0, 256);
    // Draw 0 (non-indexed): vcnt=12, icnt=2, vstart=4, binst=1, width=3 -> np=4, span=12, groups=8
    irec[0] = 12; irec[1] = 2; irec[2] = 4; irec[3] = 1;
    // Draw 1 (non-indexed overflow): vcnt=3000, icnt=10 -> groups=10000 > max_groups=16
    irec[8] = 3000; irec[9] = 10; irec[10] = 0; irec[11] = 0;
    // Draw 2 (indexed): cnt=6, icnt=1, first_ix=1, bvert=2, binst=3 -> indices {10,11,12,20,21,22}, lo=10, hi=22, span=13, blo=12
    irec[16] = 6; irec[17] = 1; irec[18] = 1; irec[19] = 2; irec[20] = 3;

    uint16_t *ib16 = (uint16_t *)gs_ib.contents;
    memset(ib16, 0, 256);
    ib16[0] = 99; ib16[1] = 10; ib16[2] = 11; ib16[3] = 12; ib16[4] = 20; ib16[5] = 21; ib16[6] = 22;

    memset(gs_out0.contents, 0, 512);
    memset(gs_out1.contents, 0, 512);
    memset(gs_out2.contents, 0, 512);
    nvn_geo_setup *cfgs = (nvn_geo_setup *)gs_cfg.contents;
    memset(cfgs, 0, sizeof(nvn_geo_setup) * 3);

    // Layout inside gs_out*: +0 info(32B), +32 cap_info(16B), +48 cap_args(16B), +64 pack_job(32B), +96 disp(32B), +128 stat(16B), +144 map(256B)
    cfgs[0] = (nvn_geo_setup){
        .ind = gs_ind_rec.gpuAddress,
        .info = gs_out0.gpuAddress, .cap_info = gs_out0.gpuAddress + 32, .cap_args = gs_out0.gpuAddress + 48,
        .pack_job = gs_out0.gpuAddress + 64, .disp = gs_out0.gpuAddress + 96, .stat = gs_out0.gpuAddress + 128,
        .width = 3, .inv = 1, .prim_base = 7, .max_verts = 64, .max_groups = 64, .max_words = 64,
    };
    cfgs[1] = (nvn_geo_setup){
        .ind = gs_ind_rec.gpuAddress + 32,
        .info = gs_out1.gpuAddress, .cap_info = gs_out1.gpuAddress + 32, .cap_args = gs_out1.gpuAddress + 48,
        .pack_job = gs_out1.gpuAddress + 64, .disp = gs_out1.gpuAddress + 96, .stat = gs_out1.gpuAddress + 128,
        .width = 3, .inv = 1, .prim_base = 0, .max_verts = 64, .max_groups = 16, .max_words = 64,
    };
    cfgs[2] = (nvn_geo_setup){
        .ind = gs_ind_rec.gpuAddress + 64, .ibuf = gs_ib.gpuAddress, .map = gs_out2.gpuAddress + 144,
        .info = gs_out2.gpuAddress, .cap_info = gs_out2.gpuAddress + 32, .cap_args = gs_out2.gpuAddress + 48,
        .pack_job = gs_out2.gpuAddress + 64, .disp = gs_out2.gpuAddress + 96, .stat = gs_out2.gpuAddress + 128,
        .ib_elems = 128, .width = 3, .inv = 1, .prim_base = 5, .max_verts = 64, .max_groups = 64, .max_words = 64,
        .itype = 1,
    };

    ce = enc_c_begin();
    [ce setArgumentTable:at];
    [ce setComputePipelineState:ind_ps];
    [at setAddress:gs_cfg.gpuAddress atIndex:0];
    [ce dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
    [at setAddress:gs_cfg.gpuAddress + sizeof(nvn_geo_setup) atIndex:0];
    [ce dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(1, 1, 1)];
    [ce setComputePipelineState:idx_ps];
    [at setAddress:gs_cfg.gpuAddress + 2 * sizeof(nvn_geo_setup) atIndex:0];
    [ce dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(256, 1, 1)];
    enc_c_end(ce);

    // Test geo_big_take / geo_big_fits / geo_big_reset reuse
    uint64_t gb0 = geo_big_take(4096);
    CHECK(gb0 != 0 && geo_big_fits(4096), "geo_big_take allocates and geo_big_fits reports room");
    NSUInteger sub_cnt0 = g_gb_sub.count;
    geo_big_reset();
    uint64_t gb1 = geo_big_take(4096);
    CHECK(gb1 == gb0 && g_gb_sub.count == sub_cnt0, "geo_big_reset reuses existing submission block without new allocation");

    CHECK(mtl_wait(mtl_sub_commit(), 5000000000ull) && !mtl_last_commit_error(), "mdx_mask + geo_setup submission completed cleanly");

    const uint32_t *o0 = (const uint32_t *)out_buf.contents;
    const uint32_t *c0_0 = (const uint32_t *)((const uint8_t *)c0_buf.contents + DMSH_C0_MESH_DIM);
    CHECK(o0[0] == 105 && o0[1] == 1 && o0[2] == 1, "mdx_mask 3D mesh linearized threadgroup count {105,1,1}");
    CHECK(o0[4] == 4 && o0[5] == 1 && o0[6] == 1, "mdx_mask 3D mesh object grid {ceil(105/32)=4,1,1}");
    CHECK(o0[8] == 105 && o0[9] == 0, "mdx_mask 3D mesh count record {105,0} at +32");
    CHECK(c0_0[0] == 3 && c0_0[1] == 5 && c0_0[2] == 7, "mdx_mask 3D mesh wrote {3,5,7} to c0 + DMSH_C0_MESH_DIM");

    const uint32_t *o1 = (const uint32_t *)((const uint8_t *)out_buf.contents + 48);
    CHECK(o1[0] == 0 && o1[4] == 0 && o1[8] == 0, "mdx_mask 3D mesh clamps 32-bit product overflow to 0");

    const uint32_t *g0_info = (const uint32_t *)gs_out0.contents;
    const uint32_t *g0_capi = (const uint32_t *)((const uint8_t *)gs_out0.contents + 32);
    const uint32_t *g0_capa = (const uint32_t *)((const uint8_t *)gs_out0.contents + 48);
    const uint32_t *g0_pjob = (const uint32_t *)((const uint8_t *)gs_out0.contents + 64);
    const uint32_t *g0_disp = (const uint32_t *)((const uint8_t *)gs_out0.contents + 96);
    const uint32_t *g0_stat = (const uint32_t *)((const uint8_t *)gs_out0.contents + 128);
    CHECK(g0_info[0] == 12 && g0_info[1] == 2 && g0_info[4] == 4 && g0_info[5] == 7 && g0_pjob[6] == 8,
          "geo_setup_ind filled info {span=12,icnt=2,np=4,prim_base=7} and pack_job.groups=8");
    CHECK(g0_capi[0] == 4 && g0_capi[1] == 12 && g0_capi[2] == 1 && g0_capi[3] == 2 &&
          g0_capa[0] == 12 && g0_capa[1] == 2 && g0_capa[2] == 4 && g0_capa[3] == 1,
          "geo_setup_ind filled cap_info and cap_args");
    CHECK(g0_disp[0] == 1 && g0_disp[1] == 2 && g0_disp[2] == 1 && g0_disp[4] == 1 && g0_stat[0] == 0 && g0_stat[1] == 1,
          "geo_setup_ind filled gs_dispatch/pack_dispatch and stat[ok]=1");

    const uint32_t *g1_disp = (const uint32_t *)((const uint8_t *)gs_out1.contents + 96);
    const uint32_t *g1_stat = (const uint32_t *)((const uint8_t *)gs_out1.contents + 128);
    CHECK(g1_disp[0] == 0 && g1_disp[4] == 0 && g1_stat[0] == 1 && g1_stat[1] == 0,
          "geo_setup_ind flags stat[overflow]=1 and zeroes dispatches when exceeding budget");

    const uint32_t *g2_info = (const uint32_t *)gs_out2.contents;
    const uint32_t *g2_capi = (const uint32_t *)((const uint8_t *)gs_out2.contents + 32);
    const uint32_t *g2_disp = (const uint32_t *)((const uint8_t *)gs_out2.contents + 96);
    const uint32_t *g2_stat = (const uint32_t *)((const uint8_t *)gs_out2.contents + 128);
    const uint32_t *g2_map  = (const uint32_t *)((const uint8_t *)gs_out2.contents + 144);
    CHECK(g2_info[0] == 13 && g2_info[4] == 2 && g2_capi[0] == 12 && g2_capi[2] == 3 && g2_disp[0] == 1 && g2_stat[1] == 1,
          "geo_setup_idx computed span=13, np=2, blo=lo+bvert=12, binst=3");
    CHECK(g2_map[0] == 0 && g2_map[1] == 1 && g2_map[2] == 2 && g2_map[3] == 10 && g2_map[4] == 11 && g2_map[5] == 12,
          "geo_setup_idx emitted exact zero-based vertex map {0,1,2,10,11,12}");
}

// 2. Wrapped-1D integer buffer pools (ubuffers/sbuffers) + pure block-linear gmem_map skip + decoupled g_vbuf_gen
static void test_wrapped1d_and_residency_skip(pool_t *pool) {
    printf("--- 2. Wrapped-1D integer buffer pools, gmem_map skip & g_vbuf_gen ---\n");
    state_reset(); memset(&R, 0, sizeof R);
    mtl_sub_begin();

    tex_t tb_u8   = make_tbuf(pool, 964101, 0x10000, NVN_FORMAT_R8UI,     64);
    tex_t tb_u16  = make_tbuf(pool, 964102, 0x11000, NVN_FORMAT_R16UI,    64);
    tex_t tb_rg16 = make_tbuf(pool, 964103, 0x12000, NVN_FORMAT_RG16UI,   64);
    tex_t tb_a16u = make_tbuf(pool, 964104, 0x13000, NVN_FORMAT_RGBA16UI, 64);
    tex_t tb_s8   = make_tbuf(pool, 964105, 0x14000, NVN_FORMAT_R8I,      64);
    tex_t tb_s16  = make_tbuf(pool, 964106, 0x15000, NVN_FORMAT_R16I,     64);
    tex_t tb_srg  = make_tbuf(pool, 964107, 0x16000, NVN_FORMAT_RG16I,    64);
    tex_t tb_sa16 = make_tbuf(pool, 964108, 0x17000, NVN_FORMAT_RGBA16I,  64);
    tex_t tb_u32  = make_tbuf(pool, 964109, 0x18000, NVN_FORMAT_R32UI,    64);
    tex_t tb_f32  = make_tbuf(pool, 964110, 0x19000, NVN_FORMAT_R32F,     64);

    mtl_reg_tex(101, &tb_u8,   NULL);
    mtl_reg_tex(102, &tb_u16,  NULL);
    mtl_reg_tex(103, &tb_rg16, NULL);
    mtl_reg_tex(104, &tb_a16u, NULL);
    mtl_reg_tex(105, &tb_s8,   NULL);
    mtl_reg_tex(106, &tb_s16,  NULL);
    mtl_reg_tex(107, &tb_srg,  NULL);
    mtl_reg_tex(108, &tb_sa16, NULL);
    mtl_reg_tex(109, &tb_u32,  NULL);
    mtl_reg_tex(110, &tb_f32,  NULL);

    rmu_lock();
    __unsafe_unretained id<MTLBuffer> bf = nil, bu = nil, bs = nil;
    uint64_t gf = pool_gpu(0, MTLTextureTypeTextureBuffer, NVN_DPF_FLOAT, 0, &bf);
    uint64_t gu = pool_gpu(0, MTLTextureTypeTextureBuffer, NVN_DPF_UINT,  0, &bu);
    uint64_t gs = pool_gpu(0, MTLTextureTypeTextureBuffer, NVN_DPF_SINT,  0, &bs);
    CHECK(gf && gu && gs && bf && bu && bs, "float/uint/sint sampled BUFFER pool tables created");

    const uint8_t *cf = (const uint8_t *)bf.contents;
    const uint8_t *cu = (const uint8_t *)bu.contents;
    const uint8_t *cs = (const uint8_t *)bs.contents;
    uint32_t lf = *(const uint32_t *)(cf + DMSH_POOL_BIAS);
    uint32_t lu = *(const uint32_t *)(cu + DMSH_POOL_BIAS);
    uint32_t ls = *(const uint32_t *)(cs + DMSH_POOL_BIAS);
    CHECK(lf > DMSH_POOL_HEAD && lu > DMSH_POOL_HEAD && ls > DMSH_POOL_HEAD, "DMSH_POOL_BIAS lead offset present on all 3 BUFFER tables");

    const uint32_t *ldf = (const uint32_t *)(cf + lf);
    const uint32_t *ldu = (const uint32_t *)(cu + lu);
    const uint32_t *lds = (const uint32_t *)(cs + ls);
    CHECK(ldu[101] == 0 && ldu[102] == 0 && ldu[103] == 0 && ldu[104] == 0,
          "R8/R16/RG16/RGBA16Uint present with valid lead in ubuffers table");
    CHECK(ldf[101] == DMSH_POOL_BUFFER_ABSENT && ldf[102] == DMSH_POOL_BUFFER_ABSENT && lds[102] == DMSH_POOL_BUFFER_ABSENT,
          "sub-32-bit Uint marked DMSH_POOL_BUFFER_ABSENT in float & sint tables");
    CHECK(lds[105] == 0 && lds[106] == 0 && lds[107] == 0 && lds[108] == 0,
          "R8/R16/RG16/RGBA16Sint present with valid lead in sbuffers table");
    CHECK(ldf[105] == DMSH_POOL_BUFFER_ABSENT && ldu[106] == DMSH_POOL_BUFFER_ABSENT,
          "sub-32-bit Sint marked DMSH_POOL_BUFFER_ABSENT in float & uint tables");
    CHECK(ldu[109] == 0 && ldf[109] == 0 && lds[109] == DMSH_POOL_BUFFER_ABSENT,
          "R32Uint present in ubuffers AND float-viewed in buffers via palt_tb");
    CHECK(ldf[110] == 0 && ldu[110] == DMSH_POOL_BUFFER_ABSENT && lds[110] == DMSH_POOL_BUFFER_ABSENT,
          "R32Float present in buffers and absent in ubuffers/sbuffers");
    rmu_unlock();

    // Finalized TARGET_BUFFERs stay in g_alias and do not enter g_ghost (avoiding 512-entry LRU thrashing on thousands of finalized bindless buffer textures)
    tex_t tb_fin = make_tbuf(pool, 964111, 0x1a000, NVN_FORMAT_R32F, 64);
    mtl_reg_tex(111, &tb_fin, NULL);
    mtl_tex_release(&tb_fin);
    smu_lock(); uint64_t gp0 = g_ghost_puts; unsigned gn0 = g_ghost.n; pthread_mutex_unlock(&g_smu);
    rmu_lock();
    __unsafe_unretained id<MTLBuffer> bf2 = nil;
    uint64_t gf2 = pool_gpu(0, MTLTextureTypeTextureBuffer, NVN_DPF_FLOAT, 0, &bf2);
    const uint8_t *cf2 = bf2 ? (const uint8_t *)bf2.contents : NULL;
    uint32_t lf2 = cf2 ? *(const uint32_t *)(cf2 + DMSH_POOL_BIAS) : 0;
    const uint32_t *ldf2 = lf2 ? (const uint32_t *)(cf2 + lf2) : NULL;
    CHECK(gf2 && ldf2 && ldf2[111] == 0, "finalized TARGET_BUFFER resolves into BUFFER pool table with valid lead");
    rmu_unlock();
    smu_lock(); int fin_no_ghost = (g_ghost_puts == gp0 && g_ghost.n == gn0 && !nvn_hm_get(&g_ghost, &tb_fin.serial)); pthread_mutex_unlock(&g_smu);
    CHECK(fin_no_ghost, "finalized TARGET_BUFFER stays in g_alias without entering g_ghost");

    // Verify encode_args_ builds the 5-word DMSH_POOL_ROW_WORDS header when b->f1d == 1
    NvShader *f1d_sh = [NvShader new];
    f1d_sh->stage = 1; f1d_sh->arg_len = 8; f1d_sh->rf.pool = 1; f1d_sh->rf.nb = 1;
    f1d_sh->rf.b[0] = (nvn_rbind){.kind = NVN_RB_TEXP, .aid = 0, .dtt = (uint8_t)MTLTextureType2D, .dpf = NVN_DPF_FLOAT, .f1d = 1};
    id<MTL4ComputeCommandEncoder> ce = enc_c_begin();
    int enc_ok = encode_args_(ce, f1d_sh, 5, 0);
    enc_c_end(ce);
    CHECK(enc_ok && f1d_sh->ab_cpu != NULL, "encode_args_ encoded f1d wrapped-1D pool binding");
    uint64_t hdr_gpu = *(const uint64_t *)f1d_sh->ab_cpu;
    CHECK(hdr_gpu != 0 && hdr_gpu != gf && hdr_gpu != gu && hdr_gpu != gs, "f1d slot points to 5-word arena header");

    // Verify g_vbuf_gen decoupled from g_pool_gen
    uint64_t pgen0 = atomic_load(&g_pool_gen);
    uint64_t vgen0 = atomic_load(&g_vbuf_gen);
    uint8_t dummy_buf_obj[32] = {0};
    mtl_vbuf_add(dummy_buf_obj, pool, pool->mem + 0x20000, 4096);
    CHECK(atomic_load(&g_vbuf_gen) == vgen0 + 1 && atomic_load(&g_pool_gen) == pgen0,
          "mtl_vbuf_add advances g_vbuf_gen without bumping g_pool_gen");
    mtl_vbuf_del(dummy_buf_obj);
    CHECK(atomic_load(&g_vbuf_gen) == vgen0 + 2 && atomic_load(&g_pool_gen) == pgen0,
          "mtl_vbuf_del advances g_vbuf_gen without bumping g_pool_gen");

    // Verify pure block-linear ordinary pool skips gmem_map residency wiring and wakes on buffer add
    size_t bl_sz = 65536;
    void *bl_mem = mmap(NULL, bl_sz, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    CHECK(bl_mem != MAP_FAILED, "allocated 64 KiB block-linear test pool");
    pool_t bl_pool = {0};
    bl_pool.magic = MAGIC('P', 'O', 'O', 'L');
    bl_pool.mem = (uint8_t *)bl_mem;
    bl_pool.size = bl_sz;
    bl_pool.flags = NVN_MEMORY_POOL_FLAGS_CPU_UNCACHED | NVN_MEMORY_POOL_FLAGS_GPU_CACHED;
    mtl_pool_add(bl_mem, bl_sz);

    tex_t bl_tex = make_pkg_2d(&bl_pool, 964120, 0, NVN_FORMAT_RGBA8, 128, 128);
    bl_tex.L.size = bl_sz; // covers entire [lo, hi) of bl_pool
    mtl_tex_init(&bl_tex);
    mtl_pool_addressed(bl_mem, bl_sz);
    id<MTLBuffer> gm = gmem_map();
    CHECK(gm != nil, "gmem_map built with block-linear pool");
    mu_lock();
    int pi = pool_held((uint64_t)(uintptr_t)bl_mem, bl_sz);
    int skipped = pi >= 0 && g_pools[pi].gmem_skip == 1 && g_pools[pi].res == 0;
    pthread_mutex_unlock(&g_mu);
    CHECK(skipped, "pure block-linear ordinary pool skipped gmem_map residency wiring (gmem_skip=1, res=0)");

    // Adding an NVNbuffer over the pool wakes it immediately
    uint8_t wake_buf[32] = {0};
    mtl_vbuf_add(wake_buf, &bl_pool, bl_mem, 4096);
    mu_lock();
    pi = pool_held((uint64_t)(uintptr_t)bl_mem, bl_sz);
    int woke = pi >= 0 && g_pools[pi].gmem_skip == 0;
    pthread_mutex_unlock(&g_mu);
    CHECK(woke, "mtl_vbuf_add clears gmem_skip to re-admit pool into gmem_map");

    CHECK(mtl_wait(mtl_sub_commit(), 5000000000ull) && !mtl_last_commit_error(), "wrapped-1D & residency skip submission completed cleanly");
    mtl_vbuf_del(wake_buf);
    mtl_tex_release(&bl_tex);
    mtl_pool_retire(bl_mem, bl_sz, 0);
    munmap(bl_mem, bl_sz);
    mtl_tex_release(&tb_u8); mtl_tex_release(&tb_u16); mtl_tex_release(&tb_rg16); mtl_tex_release(&tb_a16u);
    mtl_tex_release(&tb_s8); mtl_tex_release(&tb_s16); mtl_tex_release(&tb_srg); mtl_tex_release(&tb_sa16);
    mtl_tex_release(&tb_u32); mtl_tex_release(&tb_f32);
}

// 3. In-place +1/+3 unaligned 8-bit vertex stream bias (002343b)
static void test_vbuf_bias_inplace(pool_t *pool) {
    printf("--- 3. In-place +1/+3 unaligned 8-bit vertex stream bias ---\n");
    state_reset(); memset(&R, 0, sizeof R);
    mtl_sub_begin();

    S.nattr = 2; S.nstream = 2;
    S.stream[0] = (vs_st){.stride = 12, .divisor = 0};
    S.stream[1] = (vs_st){.stride = 8,  .divisor = 0};
    S.attr[0] = (va_st){.fmt = NVN_FORMAT_RGBA8, .offset = 0, .stream = 0};
    S.attr[1] = (va_st){.fmt = NVN_FORMAT_R8,    .offset = 0, .stream = 1};
    S.vbuf[0] = (NVNbufferRange){.address = (uint64_t)(uintptr_t)(pool->mem + 0x40001), .size = 256}; // +1 unaligned
    S.vbuf[1] = (NVNbufferRange){.address = (uint64_t)(uintptr_t)(pool->mem + 0x41003), .size = 256}; // +3 unaligned

    NvShader *vs = [NvShader new];
    vs->rf.nv = 2;
    vs->rf.v[0].nvn = 0; vs->rf.v[1].nvn = 1;
    unsigned vb0 = vbuf_can_bias(&vs->rf, 0), vb1 = vbuf_can_bias(&vs->rf, 1);
    CHECK(vb0 == 1u && vb1 == 3u, "vbuf_can_bias accepts 8-bit attributes on +1 and +3 streams");

    uint64_t vba0 = g_vbuf_unaligned.n;
    p_draw dw = {.prim = NVN_DRAW_PRIMITIVE_TRIANGLES, .count = 3, .first = 0, .instances = 1, .base_instance = 0};
    uint32_t out_bias = vbuf_prepare_draw(&vs->rf, &dw, NULL, 1);
    CHECK(vbuf_bias_of(out_bias, 0) == 1u && vbuf_bias_of(out_bias, 1) == 3u && g_vbuf_unaligned.n == vba0,
          "vbuf_prepare_draw biases +1/+3 streams in place with zero DMC_VBUF staging copies");

    pso_key pk = {0};
    pk.attr[0] = S.attr[0]; pk.attr[1] = S.attr[1];
    pso_key_vbuf_bias(&pk, out_bias);
    CHECK(pk.attr[0].offset == 1 && pk.attr[1].offset == 3, "pso_key_vbuf_bias shifts attribute offsets by +1 and +3");

    // 32-bit attribute on +1 stream must be rejected
    S.attr[0].fmt = NVN_FORMAT_RGB32F;
    CHECK(vbuf_can_bias(&vs->rf, 0) == 0u, "vbuf_can_bias rejects non-8-bit RGB32F attribute on +1 stream");

    // 16-bit attribute on +1 stream must be rejected, and on +2 with odd stride must be rejected
    S.attr[0].fmt = NVN_FORMAT_RG16F;
    CHECK(vbuf_can_bias(&vs->rf, 0) == 0u, "vbuf_can_bias rejects 16-bit RG16F attribute on +1 stream");
    S.vbuf[0].address = (uint64_t)(uintptr_t)(pool->mem + 0x40002);
    S.stream[0].stride = 7;
    CHECK(vbuf_can_bias(&vs->rf, 0) == 0u, "vbuf_can_bias rejects 16-bit RG16F attribute on +2 stream with odd stride");
    S.stream[0].stride = 8;
    CHECK(vbuf_can_bias(&vs->rf, 0) == 2u, "vbuf_can_bias accepts 16-bit RG16F attribute on +2 stream with even stride");

    CHECK(mtl_wait(mtl_sub_commit(), 5000000000ull) && !mtl_last_commit_error(), "vbuf bias submission completed cleanly");
}

// 4. Separated g_prog_ser_gen (29349d1) & per-range O(1) dirty generation (98286e7 / da4f102)
static void test_prog_ser_and_per_range_dirty(void) {
    printf("--- 4. Separated g_prog_ser_gen & per-range O(1) dirty generation ---\n");
    state_reset(); memset(&R, 0, sizeof R);
    mtl_sub_begin();

    uint64_t sg0 = atomic_load(&g_ser_gen);
    uint64_t pg0 = atomic_load(&g_prog_ser_gen);
    NvProg *pr = [NvProg new];
    uint64_t pser = 964401;
    prog_serial_put(pser, pr);
    CHECK(atomic_load(&g_prog_ser_gen) == pg0 + 1 && atomic_load(&g_ser_gen) == sg0,
          "prog_serial_put advances g_prog_ser_gen without bumping texture g_ser_gen");
    prog_serial_del(pser);
    CHECK(atomic_load(&g_prog_ser_gen) == pg0 + 2 && atomic_load(&g_ser_gen) == sg0,
          "prog_serial_del advances g_prog_ser_gen without bumping texture g_ser_gen");

    // Generic serial_put / serial_del still bump both generations
    serial_put(964402, pr);
    CHECK(atomic_load(&g_ser_gen) == sg0 + 1 && atomic_load(&g_prog_ser_gen) == pg0 + 3,
          "generic serial_put bumps both g_ser_gen and g_prog_ser_gen");
    serial_del(964402);
    CHECK(atomic_load(&g_ser_gen) == sg0 + 2 && atomic_load(&g_prog_ser_gen) == pg0 + 4,
          "generic serial_del bumps both g_ser_gen and g_prog_ser_gen");

    // Per-range O(1) dirty generation across two separate tracked pools
    size_t psz = 65536;
    void *m1 = mmap(NULL, psz, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    void *m2 = mmap(NULL, psz, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    CHECK(m1 != MAP_FAILED && m2 != MAP_FAILED, "allocated two separate tracked pools for per-range dirty test");
    memset(m1, 0x11, psz); memset(m2, 0x22, psz);
    nvn_dirty_add_range(m1, psz);
    nvn_dirty_add_range(m2, psz);

    pool_t p1 = {0}, p2 = {0};
    p1.magic = MAGIC('P', 'O', 'O', 'L'); p1.mem = (uint8_t *)m1; p1.size = psz; p1.flags = NVN_MEMORY_POOL_FLAGS_CPU_UNCACHED | NVN_MEMORY_POOL_FLAGS_GPU_CACHED;
    p2.magic = MAGIC('P', 'O', 'O', 'L'); p2.mem = (uint8_t *)m2; p2.size = psz; p2.flags = NVN_MEMORY_POOL_FLAGS_CPU_UNCACHED | NVN_MEMORY_POOL_FLAGS_GPU_CACHED;
    mtl_pool_add(m1, psz);
    mtl_pool_add(m2, psz);

    tex_t t1 = make_pkg_2d(&p1, 964411, 0, NVN_FORMAT_RGBA8, 32, 32);
    tex_t t2 = make_pkg_2d(&p2, 964412, 0, NVN_FORMAT_RGBA8, 32, 32);
    mtl_tex_cpu_written(&t1);
    mtl_tex_cpu_written(&t2);
    mtl_reg_tex(201, &t1, NULL);
    mtl_reg_tex(202, &t2, NULL);

    rmu_lock();
    void *v1 = tex_by_id_ptr(201);
    void *v2 = tex_by_id_ptr(202);
    CHECK(v1 != NULL && v2 != NULL, "both packaged textures uploaded and cached");
    CHECK(g_treg[201].view_pkg == 1 && g_treg[201].view_wp != NULL && g_treg[202].view_pkg == 1 && g_treg[202].view_wp != NULL,
          "treg_pkg_stamp latched view_wp on first resolution");
    rmu_unlock();

    // Write to pool 2's storage (moving global nvn_dirty_now and p2's per-range sequence)
    uint64_t dn0 = nvn_dirty_now();
    nvn_dirty_open(m2, 4096);
    ((uint8_t *)m2)[0] ^= 0xff;
    nvn_dirty_close();
    CHECK(nvn_dirty_now() > dn0, "write to pool 2 advanced global nvn_dirty_now");

    rmu_lock();
    CHECK(treg_view_fresh(&g_treg[201]) == 1, "untouched pool 1 texture stays O(1) fresh via per-range seq");
    CHECK(treg_view_fresh(&g_treg[202]) == 0, "written pool 2 texture invalidated immediately");
    rmu_unlock();

    CHECK(mtl_wait(mtl_sub_commit(), 5000000000ull) && !mtl_last_commit_error(), "prog_ser & per-range dirty submission completed cleanly");
    mtl_tex_release(&t1); mtl_tex_release(&t2);
    mtl_pool_retire(m1, psz, 0); mtl_pool_retire(m2, psz, 0);
    nvn_dirty_remove_range(m1); nvn_dirty_remove_range(m2);
    munmap(m1, psz); munmap(m2, psz);
}

// 5. NQ_COMMANDS coalescing guard (b6840ba)
static void test_coalesce_guard(void) {
    printf("--- 5. NQ_COMMANDS coalescing guard ---\n");
    state_reset(); memset(&R, 0, sizeof R);
    mtl_sub_begin();

    CHECK(mtl_sub_can_coalesce(0) == 1, "clean open submission allows coalescing");
    CHECK(mtl_sub_can_coalesce(1) == 0, "has_write=1 without open render pass blocks coalescing");

    g_pass_swrite = 1;
    CHECK(mtl_sub_can_coalesce(0) == 0, "in-pass shader write blocks coalescing");
    g_pass_swrite = 0;

    S.tf_on = 1;
    CHECK(mtl_sub_can_coalesce(0) == 0, "active transform feedback blocks coalescing");
    S.tf_on = 0;

    id<MTL4ComputeCommandEncoder> b = blit_open();
    CHECK(b != nil && mtl_sub_can_coalesce(0) == 0, "open compute/blit encoder blocks coalescing");
    enc_b_end(g_blit); g_blit = nil;
    CHECK(mtl_sub_can_coalesce(0) == 1, "closing compute/blit encoder restores coalescing");

    uint64_t step0 = g_coal_step_gen;
    mtl_sub_coalesce_step();
    CHECK(g_coal_step_gen == step0 + 1, "mtl_sub_coalesce_step advances g_coal_step_gen for ubp cache isolation");

    CHECK(mtl_wait(mtl_sub_commit(), 5000000000ull) && !mtl_last_commit_error(), "coalesce guard submission completed cleanly");
}

// 6. Clean-room pool-tail texture read clamp ("first reported by the S2Arm project")
static void test_pool_tail_clamp(void) {
    printf("--- 6. Clean-room pool-tail texture read clamp ---\n");
    size_t pgsz = (size_t)getpagesize();
    void *region = mmap(NULL, pgsz * 2, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    CHECK(region != MAP_FAILED, "allocated 2-page guard-page region");
    memset(region, 0xA5, pgsz);
    CHECK(mprotect((uint8_t *)region + pgsz, pgsz, PROT_NONE) == 0, "armed PROT_NONE guard page immediately past pool end");

    pool_t p = {0};
    p.magic = MAGIC('P', 'O', 'O', 'L');
    p.mem = (uint8_t *)region;
    p.size = pgsz;

    tex_t t = {0};
    t.magic = MAGIC('T', 'E', 'X', 0);
    t.pool = &p;
    t.off = (int64_t)(pgsz - 256);
    t.mem = p.mem + t.off;
    t.serial = 964601;
    t.d.target = NVN_TEXTURE_TARGET_2D;
    t.d.width = 64; t.d.height = 64; t.d.depth = 1; t.d.levels = 1; t.d.samples = 1;
    t.d.format = NVN_FORMAT_RGBA8;
    t.L.size = 4096;

    CHECK(tex_pool_tail_avail(&t, 4096) == 256, "tex_pool_tail_avail clamps overhanging read to 256 remaining pool bytes");

    uint8_t *tmp = NULL;
    const uint8_t *src = tex_src(&t, 4096, &tmp);
    CHECK(src != NULL && tmp != NULL, "tex_src clamped overhanging texture into zero-padded buffer without faulting guard page");
    int prefix_ok = 1, tail_ok = 1;
    for (size_t i = 0; i < 256; i++) if (src[i] != 0xA5) { prefix_ok = 0; break; }
    for (size_t i = 256; i < 4096; i++) if (src[i] != 0x00) { tail_ok = 0; break; }
    CHECK(prefix_ok && tail_ok, "clamped prefix holds exact 0xA5 bytes and out-of-pool tail is zero-filled");
    free(tmp);

    // Out-of-bounds offset >= pool->size clamps cleanly to 0 bytes
    t.off = (int64_t)pgsz;
    CHECK(tex_pool_tail_avail(&t, 4096) == 0, "offset at/past pool end clamps to 0 available bytes");

    munmap(region, pgsz * 2);
}

// 7. Bowser Phase 11 zero-lock residency getter
static void test_gov_residency_permille(void) {
    printf("--- 7. Bowser Phase 11 mtl_gov_residency_permille() ---\n");
    uint32_t pm = mtl_gov_residency_permille();
    uint64_t cap = g_dev.recommendedMaxWorkingSetSize;
    uint64_t alloc = g_res.allocatedSize;
    uint64_t expect = cap ? (alloc * 1000ull) / cap : 0ull;
    if (expect > 4095ull) expect = 4095ull;
    CHECK(pm <= 4095u && pm == (uint32_t)expect, "mtl_gov_residency_permille matches allocatedSize*1000/recommendedMaxWorkingSetSize clamped to 0..4095");

    id<MTLResidencySet> saved = g_res;
    g_res = nil;
    CHECK(mtl_gov_residency_permille() == 0u, "mtl_gov_residency_permille returns 0 when g_res is nil");
    g_res = saved;
}

int main(void) {
    @autoreleasepool {
        mtl_init();
        if (!g_dev) { fprintf(stderr, "No Metal device\n"); return 1; }
        size_t psz = 16u << 20;
        void *pmem = mmap(NULL, psz, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
        if (pmem == MAP_FAILED) { fprintf(stderr, "mmap failed\n"); return 1; }
        memset(pmem, 0, psz);
        pool_t pool = {0};
        pool.magic = MAGIC('P', 'O', 'O', 'L');
        pool.mem = (uint8_t *)pmem;
        pool.size = psz;
        pool.flags = NVN_MEMORY_POOL_FLAGS_CPU_UNCACHED | NVN_MEMORY_POOL_FLAGS_GPU_CACHED;
        mtl_pool_add(pmem, psz);

        test_mesh3d_and_gpu_geo_setup();
        test_wrapped1d_and_residency_skip(&pool);
        test_vbuf_bias_inplace(&pool);
        test_prog_ser_and_per_range_dirty();
        test_coalesce_guard();
        test_pool_tail_clamp();
        test_gov_residency_permille();

        mtl_pool_retire(pmem, psz, 0);
        munmap(pmem, psz);
    }
    printf("\nW64-2 test summary: %d/%d passed (%d failed)\n", checks - failed, checks, failed);
    return failed ? 1 : 0;
}
