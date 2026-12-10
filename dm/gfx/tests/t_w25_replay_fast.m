// Track 1 / Wave 25 NVN replay hot-path unit test against real dm/gfx/nvn/nvn_mtl.m (Metal 4):
//   1. pass_fmt_of() exact pass-format interning for NvProg::pso_fast[8]
//   2. Stage-1 per-slot RT-match bitmask cache (fb_s1_refresh, args_dirty_pk_ex, image/tex slot 32 alias, rt_gen/fgen invalidation)
//   3. cbsize_table() g_args_ub_szgen fast-return + cbuf_slot() g_ubo_res cache + ubd_pf_hit selective skip_clean with g_nubd > 0
//   4. vbuf_prepare() g_vbuf_misalign & g_vstream_inst_or_zero incremental tracking
//   5. mtl_exec_has_dispatch(0) cs_hoist_try fast-out
#include "../nvn/nvn_mtl.m"
#include "t_mtl4.h"
#include <unistd.h>

void *front_metal_layer(void) { return NULL; }
module_t *module_of(const void *p) { (void)p; return NULL; }
module_t *g_mod; int g_nmod;
void svc_thread_dump(void) {}
uint64_t now_ns(void) { return bp_now(); }

static int g_checks, g_failed;
#define CHECK(c, msg) do { g_checks++; if (!(c)) { g_failed++; fprintf(stderr, "FAIL: %s (line %d)\n", (msg), __LINE__); } } while (0)

static void test_pass_fmt_intern(void) {
    uint32_t cf1[8] = {MTLPixelFormatBGRA8Unorm, 0, 0, 0, 0, 0, 0, 0};
    uint32_t cf2[8] = {MTLPixelFormatBGRA8Unorm, MTLPixelFormatRGBA16Float, 0, 0, 0, 0, 0, 0};
    uint32_t id1 = pass_fmt_of(cf1, MTLPixelFormatDepth32Float_Stencil8, MTLPixelFormatDepth32Float_Stencil8, 1);
    uint32_t id1_again = pass_fmt_of(cf1, MTLPixelFormatDepth32Float_Stencil8, MTLPixelFormatDepth32Float_Stencil8, 1);
    uint32_t id_nod = pass_fmt_of(cf1, 0, 0, 1);
    uint32_t id_msaa = pass_fmt_of(cf1, MTLPixelFormatDepth32Float_Stencil8, MTLPixelFormatDepth32Float_Stencil8, 4);
    uint32_t id_mrt = pass_fmt_of(cf2, MTLPixelFormatDepth32Float_Stencil8, MTLPixelFormatDepth32Float_Stencil8, 1);

    CHECK(id1 > 0 && id1 == id1_again, "pass_fmt_of returns stable non-zero ID for identical pass formats");
    CHECK(id_nod > 0 && id_nod != id1, "pass_fmt_of distinguishes depth/stencil formats");
    CHECK(id_msaa > 0 && id_msaa != id1, "pass_fmt_of distinguishes sample count");
    CHECK(id_mrt > 0 && id_mrt != id1, "pass_fmt_of distinguishes MRT color formats");
    CHECK(pass_fmt_of(cf1, MTLPixelFormatDepth32Float_Stencil8, MTLPixelFormatDepth32Float_Stencil8, 1) == id1,
          "pass_fmt_of finds older entry after intervening formats");
}

static id<MTLTexture> make_test_tex(tex_t *t, uint64_t serial, uint32_t fmt) {
    *t = (tex_t){.magic = MAGIC('T','E','X',0), .serial = serial};
    t->d = (nvn_texdesc){.target = NVN_TEXTURE_TARGET_2D, .format = fmt, .width = 16, .height = 16, .depth = 1, .levels = 1, .samples = 1};
    MTLTextureDescriptor *d = tex_desc(t, 0);
    d.storageMode = MTLStorageModePrivate;
    id<MTLTexture> out = [g_dev newTextureWithDescriptor:d];
    CHECK(out != nil, "allocated test texture");
    if (out) { res_add(out); mtl_tex_init(t); serial_put(t->serial, out); }
    return out;
}

static void test_fb_s1_bitmasks(void) {
    state_reset();
    tex_t ta, tb, tc, td;
    make_test_tex(&ta, 88001, NVN_FORMAT_RGBA8);
    make_test_tex(&tb, 88002, NVN_FORMAT_DEPTH32F_STENCIL8);
    make_test_tex(&tc, 88003, NVN_FORMAT_RGBA8);
    make_test_tex(&td, 88004, NVN_FORMAT_RGBA8);

    mtl_reg_tex(10, &ta, NULL);
    mtl_reg_tex(11, &tb, NULL);
    mtl_reg_tex(12, &tc, NULL);
    mtl_reg_tex(13, &td, NULL);

    memset(&R, 0, sizeof R);
    R.has_rt = 1;
    R.rt.n = 1;
    R.rt.color[0] = &ta;
    R.rt.depth = &tb;
    g_rt_gen++;

    NvShader *fs = [NvShader new];
    fs->stage = 1;
    fs->rf.nb = 5;
    fs->rf.b[0] = (nvn_rbind){.kind = NVN_RB_TEX, .reg = 0, .aid = 0};
    fs->rf.b[1] = (nvn_rbind){.kind = NVN_RB_TEX, .reg = 1, .aid = 1};
    fs->rf.b[2] = (nvn_rbind){.kind = NVN_RB_TEX, .reg = 32, .aid = 2};   // overlaps S.img[1][0] via tex_slot_h
    fs->rf.b[3] = (nvn_rbind){.kind = NVN_RB_TEX, .reg = 130, .aid = 3};  // upper bank w=2, bit 2
    fs->rf.b[4] = (nvn_rbind){.kind = NVN_RB_IMG, .reg = 2, .aid = 4};    // read-only image slot 2

    S.tex[1][0] = 12;
    S.tex[1][1] = 12;
    S.tex[1][32] = 0;
    S.img[1][0] = 12;   // feeds slot 32
    S.tex[1][130] = 12;
    S.img[1][2] = 12;

    uint64_t fgen = fbc_gen_load(), vg = nvn_sparse_gen();
    uint16_t rt_alias = fb_rt_alias_mask(fgen);
    sh_lists(fs);
    int dhit = -1, chit = -1, dnear = -1, cnear = -1;
    fb_s1_check_depth(fs, fgen, vg, (rt_alias >> 8) & 1, &dhit, &dnear);
    fb_s1_check_color(fs, fgen, vg, rt_alias, &chit, &cnear);
    CHECK(dhit == 0 && chit == 0 && dnear == 0 && cnear == 0, "all non-RT bindings report dhit=0, chit=0");
    CHECK((g_fb_s1_dtvalid[0] & ((1ull << 0) | (1ull << 1) | (1ull << 32))) == ((1ull << 0) | (1ull << 1) | (1ull << 32)),
          "low texture slots marked valid (depth)");
    CHECK((g_fb_s1_ctvalid[0] & ((1ull << 0) | (1ull << 1) | (1ull << 32))) == ((1ull << 0) | (1ull << 1) | (1ull << 32)),
          "low texture slots marked valid (color)");
    CHECK((g_fb_s1_ctvalid[2] & (1ull << 2)) != 0, "slot 130 marked valid in bank 2");
    CHECK((g_fb_s1_icvalid & (1u << 2)) != 0, "image slot 2 marked valid");

    // Rebind ONLY slot 1 to another non-RT texture TD
    S.tex[1][1] = 13;
    args_dirty_pk(1, AW_TEX, PK_TEX, 1ull << 1, 0);
    CHECK((g_fb_s1_ctvalid[0] & (1ull << 0)) != 0 && (g_fb_s1_ctvalid[0] & (1ull << 1)) == 0,
          "args_dirty_pk invalidates only changed texture slot 1");
    fb_s1_check_depth(fs, fgen, vg, (rt_alias >> 8) & 1, &dhit, &dnear);
    fb_s1_check_color(fs, fgen, vg, rt_alias, &chit, &cnear);
    CHECK(dhit == 0 && chit == 0 && (g_fb_s1_ctvalid[0] & (1ull << 1)) != 0, "slot 1 refreshed clean");

    // Bind color target TA to upper-bank slot 130 (bit 130 & 63 = 2)
    S.tex[1][130] = 10;
    args_dirty_pk(1, AW_TEX, PK_TEX, 1ull << (130 & 63), 0);
    fb_s1_check_depth(fs, fgen, vg, (rt_alias >> 8) & 1, &dhit, &dnear);
    fb_s1_check_color(fs, fgen, vg, rt_alias, &chit, &cnear);
    CHECK(dhit == 0 && chit == 1, "upper-bank color RT match detected via bitmask");

    // Restore slot 130 to TC
    S.tex[1][130] = 12;
    args_dirty_pk(1, AW_TEX, PK_TEX, 1ull << (130 & 63), 0);
    fb_s1_check_depth(fs, fgen, vg, (rt_alias >> 8) & 1, &dhit, &dnear);
    fb_s1_check_color(fs, fgen, vg, rt_alias, &chit, &cnear);
    CHECK(dhit == 0 && chit == 0, "upper-bank color RT clears after rebind");

    // Bind depth target TB to S.img[1][0] -> aliases texture slot 32 via tex_slot_h!
    S.img[1][0] = 11;
    args_dirty_pk_ex(1, AW_IMG, PK_IMG, 0, 0, 1u << 0);
    CHECK((g_fb_s1_dtvalid[0] & (1ull << 32)) == 0, "PK_IMG bit 0 invalidates aliased texture slot 32");
    fb_s1_check_depth(fs, fgen, vg, (rt_alias >> 8) & 1, &dhit, &dnear);
    fb_s1_check_color(fs, fgen, vg, rt_alias, &chit, &cnear);
    CHECK(dhit == 1 && chit == 0, "depth RT match via img[0]->tex[32] alias detected");

    // Direct R.rt.color change without g_rt_gen bump resets color mask while preserving depth mask
    S.img[1][0] = 12;
    args_dirty_pk_ex(1, AW_IMG, PK_IMG, 0, 0, 1u << 0);
    fb_s1_check_depth(fs, fgen, vg, (rt_alias >> 8) & 1, &dhit, &dnear);
    R.rt.color[0] = &tc;   // slot 0 binds tid=12 which IS tc!
    fb_s1_check_color(fs, fgen, vg, rt_alias, &chit, &cnear);
    CHECK(dhit == 0 && chit == 1, "direct R.rt.color change invalidates color bitmask without g_rt_gen bump");

    // Fresh NVN_RB_TEXU shader (lists_nb == 0): sh_lists must populate has_texu before s1_ok gate
    NvShader *fsu = [NvShader new];
    fsu->stage = 1;
    fsu->rf.nb = 1;
    fsu->rf.b[0] = (nvn_rbind){.kind = NVN_RB_TEXU, .reg = 2, .aid = 0};
    CHECK(fsu->lists_nb == 0 && fsu->has_texu == 0, "fresh TEXU shader starts unlisted");
    sh_lists(fsu);
    CHECK(fsu->has_texu == 1, "sh_lists populates has_texu on first call");

    // RT change resets all valid bits
    R.rt.color[0] = &ta;
    g_rt_gen++;
    fb_s1_check_depth(fs, fgen, vg, (rt_alias >> 8) & 1, &dhit, &dnear);
    fb_s1_check_color(fs, fgen, vg, rt_alias, &chit, &cnear);
    CHECK(dhit == 0 && chit == 0, "g_rt_gen bump forces fresh evaluation");
}

static void test_ubo_and_cbsize_fastpaths(void) {
    void *pool_mem = NULL;
    CHECK(posix_memalign(&pool_mem, 4096, 65536) == 0 && pool_mem != NULL, "aligned UBO pool allocated");
    memset(pool_mem, 0x33, 65536);
    mtl_pool_add(pool_mem, 65536);

    mtl_sub_begin();
    state_reset();
    uint64_t base = (uint64_t)(uintptr_t)pool_mem;

    // Bind 256B-aligned UBO at slot 0 and slot 1
    p_bind_buf b0 = {.stage = 0, .index = 0, .addr = base, .size = 256};
    p_bind_buf b1 = {.stage = 0, .index = 1, .addr = base + 4096, .size = 256};
    state_op_ubo(OP_BIND_UBO, &b0);
    state_op_ubo(OP_BIND_UBO, &b1);

    __unsafe_unretained id<MTLBuffer> cb1 = nil, cb2 = nil, cb3 = nil;
    uint64_t g1 = cbsize_table(0, &cb1);
    uint64_t szgen_before = g_args_ub_szgen[0];
    uint64_t reuse_before = g_stat_cbs_reuse;

    // Rebind slot 0 to a different 256B-aligned address with the SAME size -> szgen must NOT move, cbsize_table fast-returns!
    p_bind_buf b0_same_sz = {.stage = 0, .index = 0, .addr = base + 512, .size = 256};
    state_op_ubo(OP_BIND_UBO, &b0_same_sz);
    CHECK(g_args_ub_szgen[0] == szgen_before, "same-size 256B-aligned UBO rebind does not bump g_args_ub_szgen");
    uint64_t g2 = cbsize_table(0, &cb2);
    CHECK(g2 == g1 && g_stat_cbs_reuse == reuse_before + 1, "cbsize_table fast-returns cached GPU address");

    // Change size to 512 -> szgen bumps, new table allocated
    p_bind_buf b0_new_sz = {.stage = 0, .index = 0, .addr = base + 512, .size = 512};
    state_op_ubo(OP_BIND_UBO, &b0_new_sz);
    CHECK(g_args_ub_szgen[0] == szgen_before + 1, "size change bumps g_args_ub_szgen");
    uint64_t g3 = cbsize_table(0, &cb3);
    CHECK(g3 != g1, "cbsize_table emits fresh table after size change");

    // cbuf_slot populates and hits g_ubo_res[0][0]
    NvShader *sh = [NvShader new];
    sh->stage = 0;
    nvn_rbind rb0 = {.kind = NVN_RB_CBUF, .reg = 0, .aid = 0, .fixw = 4};
    __unsafe_unretained id<MTLBuffer> ubuf1 = nil, ubuf2 = nil;
    uint64_t ug1 = cbuf_slot(sh, 0, &rb0, &ubuf1);
    CHECK(g_ubo_res[0][0].addr == base + 512 && g_ubo_res[0][0].size == 512 && g_ubo_res[0][0].sub == g_sub_serial,
          "cbuf_slot populates g_ubo_res");
    uint64_t ug2 = cbuf_slot(sh, 0, &rb0, &ubuf2);
    CHECK(ug2 == ug1 && ubuf2 == ubuf1, "cbuf_slot hits g_ubo_res identically");

    // Deferred update on page of slot 0 (base + 512) hits ubd_pf_hit for slot 0 but NOT slot 1 (base + 4096)
    uint32_t patch_data[4] = {1, 2, 3, 4};
    mtl_sub_update(patch_data, base + 512, sizeof patch_data);
    CHECK(g_nubd > 0, "deferred inline update queued");
    CHECK(ubd_pf_hit(S.ubo[0][0].addr, S.ubo[0][0].addr + ub_bound(S.ubo[0][0].size)) != 0,
          "ubd_pf_hit detects overlap on updated UBO slot 0");
    CHECK(ubd_pf_hit(S.ubo[0][1].addr, S.ubo[0][1].addr + ub_bound(S.ubo[0][1].size)) == 0,
          "ubd_pf_hit leaves clean UBO slot 1 skippable even when g_nubd > 0");

    uint64_t f = mtl_sub_commit();
    mtl_wait(f, UINT64_MAX);
    mtl_pool_del(pool_mem);
    free(pool_mem);
}

static void test_vbuf_masks_and_dispatch_hint(void) {
    state_reset();
    CHECK(vbuf_misalign_now() == 0 && vstream_inst_or_zero_now() == 0, "state_reset clears vbuf/vstream state");

    p_bind_vbuf vb = {.first = 0, .n = 3};
    vb.r[0].address = 0x10000; vb.r[0].size = 1024;
    vb.r[1].address = 0x10002; vb.r[1].size = 1024;   // unaligned non-empty
    vb.r[2].address = 0x10002; vb.r[2].size = 0;      // unaligned empty -> ignored
    state_op_vbuf(OP_BIND_VBUF, &vb);
    CHECK(vbuf_misalign_now() != 0, "vbuf_misalign_now detects unaligned non-empty stream");

    vb.first = 1; vb.n = 1; vb.r[0].address = 0x10004; vb.r[0].size = 1024;
    state_op_vbuf(OP_BIND_VBUF, &vb);
    CHECK(vbuf_misalign_now() == 0, "vbuf_misalign_now returns 0 when all streams aligned");

    p_bind_vstream vs = {.n = 3};
    vs.st[0] = (vs_st){.stride = 16, .divisor = 0};
    vs.st[1] = (vs_st){.stride = 32, .divisor = 1};   // instanced
    vs.st[2] = (vs_st){.stride = 0,  .divisor = 0};   // zero stride
    state_op(OP_BIND_VSTREAM, &vs);
    CHECK(vstream_inst_or_zero_now() != 0, "vstream_inst_or_zero_now detects instanced or zero-stride streams");

    vs.st[1].divisor = 0; vs.st[2].stride = 16;
    state_op(OP_BIND_VSTREAM, &vs);
    CHECK(vstream_inst_or_zero_now() == 0, "vstream_inst_or_zero_now returns 0 for normal per-vertex streams");

    mtl_exec_has_dispatch(0);
    CHECK(g_exec_has_dispatch == 0, "mtl_exec_has_dispatch sets 0");
    mtl_exec_has_dispatch(1);
    CHECK(g_exec_has_dispatch == 1, "mtl_exec_has_dispatch sets 1");
    mtl_exec_has_dispatch(-1);
    CHECK(g_exec_has_dispatch == -1, "mtl_exec_has_dispatch resets to -1");
}

int main(void) {
    alarm(30);
    @autoreleasepool {
        mtl_init();
        test_pass_fmt_intern();
        test_fb_s1_bitmasks();
        test_ubo_and_cbsize_fastpaths();
        test_vbuf_masks_and_dispatch_hint();
        printf("t_w25_replay_fast: %d checks, %d failed\n", g_checks, g_failed);
        return g_failed ? 1 : 0;
    }
}
